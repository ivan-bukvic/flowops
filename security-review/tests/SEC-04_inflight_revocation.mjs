// SEC-04: In-flight authorization on the members read contract
//
// Question: if a member is removed while their own read of organization data is in
// progress, can that read still return organization data after the removal committed?
//
// Read variants, tested under identical conditions:
//   V1  Replica of the PREVIOUS get_org_members_with_email (membership check, then read,
//       no lock; migration 20260415125842). A 1 s delay is injected between check and
//       read to open the race window deterministically (stands in for a slow query or
//       a large result set).
//   V2  The same replica with the CURRENT fix (caller's membership row locked FOR SHARE),
//       with the same injected delay.
//   V3  The CURRENT production function public.get_org_members_with_email(), unmodified,
//       called inside an open transaction. Afterwards a fresh call must be denied.
// The revocation is always the real production path: public.remove_member() called by
// the organization owner.
//
// The V1/V2 replicas live in a temporary schema "sec_test" (not exposed through the API)
// and are dropped at the end. Test data is restored to its starting state.
//
// Usage (PowerShell, from the project root):
//   $env:DATABASE_URL = "postgresql://postgres.<project-ref>:<db-password>@<pooler-host>:5432/postgres"
//   node security-review/tests/SEC-04_inflight_revocation.mjs
// Use the Session pooler connection string (port 5432). Do not commit the password.

import pg from "pg";
import { execSync } from "node:child_process";
import { writeFileSync, mkdirSync } from "node:fs";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);

const OWNER = "a2076814-b9d2-47f5-bba1-d95ea39fac74"; // Daniel, owner of the target organization
const MEMBER = "bbbeb84f-b6dd-4875-815a-757b1c47194f"; // Sophia, the member being removed mid-read
const ORG_NAME = "[TEST] Daniel Org";
const RUNS = 5;
const DELAY_S = 1;

const url = process.env.DATABASE_URL;
if (!url) {
  console.error("DATABASE_URL is not set. See the usage notes at the top of this file.");
  process.exit(1);
}

// Supabase's pooler certificate is not in Node's default trust store.
const connect = async () => {
  const c = new pg.Client({ connectionString: url, ssl: { rejectUnauthorized: false } });
  await c.connect();
  return c;
};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const iso = () => new Date().toISOString();

async function actAs(client, uid) {
  await client.query("set role authenticated");
  await client.query("select set_config('request.jwt.claims', $1, false)", [
    JSON.stringify({ sub: uid, role: "authenticated" }),
  ]);
}
async function resetActor(client) {
  await client.query("reset role");
  await client.query("select set_config('request.jwt.claims', '', false)");
}

const SETUP_SQL = `
create schema if not exists sec_test;
revoke all on schema sec_test from public, anon;
grant usage on schema sec_test to authenticated;

create or replace function sec_test.members_unlocked(p_org_id uuid, p_delay float8)
returns table(user_id uuid, email text)
language plpgsql volatile security definer set search_path = public as $f$
begin
  if not exists (
    select 1 from public.organization_members om
    where om.org_id = p_org_id and om.user_id = auth.uid()
  ) then
    raise exception 'Not authorized' using errcode = '42501';
  end if;
  perform pg_sleep(p_delay);
  return query
  select om.user_id, p.email
  from public.organization_members om
  left join public.profiles p on p.id = om.user_id
  where om.org_id = p_org_id;
end $f$;

create or replace function sec_test.members_locked(p_org_id uuid, p_delay float8)
returns table(user_id uuid, email text)
language plpgsql volatile security definer set search_path = public as $f$
begin
  perform 1 from public.organization_members om
  where om.org_id = p_org_id and om.user_id = auth.uid()
  for share;
  if not found then
    raise exception 'Not authorized' using errcode = '42501';
  end if;
  perform pg_sleep(p_delay);
  return query
  select om.user_id, p.email
  from public.organization_members om
  left join public.profiles p on p.id = om.user_id
  where om.org_id = p_org_id;
end $f$;

revoke all on function sec_test.members_unlocked(uuid, float8) from public, anon;
revoke all on function sec_test.members_locked(uuid, float8) from public, anon;
grant execute on function sec_test.members_unlocked(uuid, float8) to authenticated;
grant execute on function sec_test.members_locked(uuid, float8) to authenticated;
`;

async function ensureMember(admin, orgId) {
  await admin.query(
    `insert into public.organization_members (org_id, user_id, role)
     select $1, $2, 'member'
     where not exists (select 1 from public.organization_members where org_id = $1 and user_id = $2)`,
    [orgId, MEMBER]
  );
}
async function isMember(admin, orgId) {
  const r = await admin.query(
    "select exists (select 1 from public.organization_members where org_id = $1 and user_id = $2) as m",
    [orgId, MEMBER]
  );
  return r.rows[0].m;
}
async function lockWaitInfo(admin, pid) {
  const r = await admin.query(
    "select wait_event_type, pg_blocking_pids(pid) as blockers from pg_stat_activity where pid = $1",
    [pid]
  );
  return r.rows[0] ?? { wait_event_type: null, blockers: [] };
}

async function runDelayed(variant, fn, admin, reader, revoker, orgId, readerPid, revokerPid, run) {
  await ensureMember(admin, orgId);
  await actAs(reader, MEMBER);
  await actAs(revoker, OWNER);
  await revoker.query("set lock_timeout = '15s'");

  await reader.query("begin");
  const tReadStart = iso();
  const readP = reader
    .query(`select count(*)::int as n from ${fn}($1, $2)`, [orgId, DELAY_S])
    .then((r) => ({ n: r.rows[0].n, t: iso(), err: null }))
    .catch((e) => ({ n: null, t: iso(), err: `${e.code} ${e.message}` }));

  await sleep(250); // the reader has passed its membership check and is inside the delay
  const tRevokeStart = iso();
  const revokeP = revoker
    .query("select public.remove_member($1, $2)", [orgId, MEMBER])
    .then(() => ({ t: iso(), err: null }))
    .catch((e) => ({ t: iso(), err: `${e.code} ${e.message}` }));

  await sleep(300);
  const wait = await lockWaitInfo(admin, revokerPid);
  const blockedByReader = wait.wait_event_type === "Lock" && (wait.blockers ?? []).includes(readerPid);

  const read = await readP;
  await reader.query("commit");
  const tReaderCommit = iso();
  const revoke = await revokeP;

  await resetActor(reader);
  await resetActor(revoker);

  const revokedBeforeReadReturned = revoke.err === null && revoke.t < read.t;
  const leaked = revokedBeforeReadReturned && read.n !== null && read.n > 0;
  return {
    test_id: "SEC-04",
    variant,
    run,
    read_started: tReadStart,
    read_returned: read.t,
    rows_returned: read.err ? `error: ${read.err}` : String(read.n),
    removal_started: tRevokeStart,
    removal_committed: revoke.err ? `error: ${revoke.err}` : revoke.t,
    reader_committed: tReaderCommit,
    removal_waited_for_reader: blockedByReader ? `yes (blocked by reader pid ${readerPid})` : "no",
    expected: "No rows returned after the removal committed",
    verdict: revoke.err ? "ERROR" : leaked ? "FAIL" : "PASS",
  };
}

async function main() {
  const admin = await connect();
  const reader = await connect();
  const revoker = await connect();
  const readerPid = (await reader.query("select pg_backend_pid() as p")).rows[0].p;
  const revokerPid = (await revoker.query("select pg_backend_pid() as p")).rows[0].p;
  const orgRow = await admin.query("select id from public.organizations where name = $1", [ORG_NAME]);
  if (orgRow.rowCount !== 1) throw new Error(`Expected exactly one organization named ${ORG_NAME}`);
  const orgId = orgRow.rows[0].id;
  const startedAsMember = await isMember(admin, orgId);

  const results = [];
  try {
    await admin.query(SETUP_SQL);

    for (let run = 1; run <= RUNS; run++) {
      results.push(await runDelayed("V1 previous version (no lock)", "sec_test.members_unlocked", admin, reader, revoker, orgId, readerPid, revokerPid, run));
    }
    for (let run = 1; run <= RUNS; run++) {
      results.push(await runDelayed("V2 fixed version (FOR SHARE)", "sec_test.members_locked", admin, reader, revoker, orgId, readerPid, revokerPid, run));
    }

    // V3: the unmodified production function inside an open transaction.
    for (let run = 1; run <= RUNS; run++) {
      await ensureMember(admin, orgId);
      await actAs(reader, MEMBER);
      await actAs(revoker, OWNER);
      await revoker.query("set lock_timeout = '15s'");

      await reader.query("begin");
      const tReadStart = iso();
      const r = await reader.query("select count(*)::int as n from public.get_org_members_with_email($1)", [orgId]);
      const tReadReturned = iso();

      const tRevokeStart = iso();
      const revokeP = revoker
        .query("select public.remove_member($1, $2)", [orgId, MEMBER])
        .then(() => ({ t: iso(), err: null }))
        .catch((e) => ({ t: iso(), err: `${e.code} ${e.message}` }));

      await sleep(500);
      const wait = await lockWaitInfo(admin, revokerPid);
      const blockedByReader = wait.wait_event_type === "Lock" && (wait.blockers ?? []).includes(readerPid);

      await sleep(500);
      await reader.query("commit");
      const tReaderCommit = iso();
      const revoke = await revokeP;

      // A fresh read after the removal must be denied.
      let after = "";
      let afterOk = false;
      try {
        await reader.query("select count(*) from public.get_org_members_with_email($1)", [orgId]);
        after = "rows returned";
      } catch (e) {
        after = `denied: ${e.code} ${e.message}`;
        afterOk = e.code === "42501";
      }
      await resetActor(reader);
      await resetActor(revoker);

      const ok = revoke.err === null && blockedByReader && revoke.t >= tReaderCommit && afterOk;
      results.push({
        test_id: "SEC-04",
        variant: "V3 production get_org_members_with_email()",
        run,
        read_started: tReadStart,
        read_returned: tReadReturned,
        rows_returned: String(r.rows[0].n),
        removal_started: tRevokeStart,
        removal_committed: revoke.err ? `error: ${revoke.err}` : revoke.t,
        reader_committed: tReaderCommit,
        removal_waited_for_reader: blockedByReader ? `yes (blocked by reader pid ${readerPid})` : "no",
        expected: "Removal waits for the in-flight read; the next read is denied (42501)",
        verdict: revoke.err ? "ERROR" : ok ? "PASS" : "FAIL",
        next_read_after_removal: after,
      });
    }
  } finally {
    await resetActor(reader).catch(() => {});
    await resetActor(revoker).catch(() => {});
    await admin.query("drop schema if exists sec_test cascade").catch(() => {});
    // Restore the starting membership state.
    if (startedAsMember) await ensureMember(admin, orgId);
    else await admin.query("delete from public.organization_members where org_id = $1 and user_id = $2", [orgId, MEMBER]);
    const env = {
      server: (await admin.query("select version() as v")).rows[0].v,
      node: process.version,
      pg_driver: (() => { try { return require("pg/package.json").version; } catch { return "unknown"; } })(),
      commit: (() => { try { return execSync("git rev-parse --short HEAD").toString().trim(); } catch { return "unknown"; } })(),
      executed_at: iso(),
      runs_per_variant: RUNS,
      injected_delay_seconds_v1_v2: DELAY_S,
    };
    await admin.end();
    await reader.end();
    await revoker.end();

    const cols = [
      "test_id", "variant", "run", "rows_returned", "read_started", "read_returned",
      "removal_started", "removal_committed", "reader_committed",
      "removal_waited_for_reader", "next_read_after_removal", "expected", "verdict",
    ];
    const esc = (v) => `"${String(v ?? "").replace(/"/g, '""')}"`;
    const csv = [cols.join(","), ...results.map((r) => cols.map((c) => esc(r[c])).join(","))].join("\n");
    mkdirSync("security-review/evidence", { recursive: true });
    writeFileSync("security-review/evidence/SEC-04_results.csv", csv + "\n");
    writeFileSync("security-review/evidence/SEC-04_environment.json", JSON.stringify(env, null, 2) + "\n");

    console.table(results.map((r) => ({
      variant: r.variant, run: r.run, rows: r.rows_returned,
      removal_waited: r.removal_waited_for_reader, verdict: r.verdict,
    })));
    console.log(env);
    console.log("Written: security-review/evidence/SEC-04_results.csv and SEC-04_environment.json");
  }
}

main().catch((e) => {
  console.error("Test aborted:", e.message);
  process.exit(1);
});
