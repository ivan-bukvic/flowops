-- SEC-02: Member removal actually revokes membership
-- Actor:  Daniel, owner of "[TEST] Daniel Org"
-- Target: Sophia's membership in that organization
-- Before the fix the app used a plain DELETE (see SEC-02_before.csv);
-- after the fix the app calls public.remove_member(), which is what this test exercises.
-- PASS only if the call succeeds and the membership no longer exists.
begin;

create temp table evidence (
  test_id text, step text, expected text, actual text, verdict text
);
grant all on evidence to authenticated;

do $$
declare
  v_owner   uuid := 'a2076814-b9d2-47f5-bba1-d95ea39fac74';
  v_member  uuid := 'bbbeb84f-b6dd-4875-815a-757b1c47194f';
  v_org     uuid;
  v_result  text;
  v_exists  boolean;
begin
  select id into v_org from public.organizations where name = '[TEST] Daniel Org';

  -- Setup: make sure the member exists in the organization.
  if not exists (select 1 from public.organization_members
                 where org_id = v_org and user_id = v_member) then
    insert into public.organization_members (org_id, user_id, role)
    values (v_org, v_member, 'member');
  end if;
  insert into evidence values ('SEC-02', 'Setup: member present in organization',
    'Present', 'Present', 'OK');

  -- Act as the organization owner, exactly as PostgREST would.
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner, 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);

  begin
    perform public.remove_member(v_org, v_member);
    v_result := 'Completed';
  exception when others then
    v_result := 'Error: ' || sqlstate || ' ' || sqlerrm;
  end;

  -- Verify as the database owner.
  perform set_config('role', 'none', true);
  select exists (select 1 from public.organization_members
                 where org_id = v_org and user_id = v_member) into v_exists;

  insert into evidence values ('SEC-02', 'Owner removes member via remove_member()',
    'Completed', v_result, case when v_result = 'Completed' then 'PASS' else 'FAIL' end);
  insert into evidence values ('SEC-02', 'Membership after removal', 'Absent',
    case when v_exists then 'Still present' else 'Absent' end,
    case when v_exists then 'FAIL' else 'PASS' end);
end $$;

insert into evidence values ('SEC-02', 'Environment', 'n/a',
  version() || ' | executed at ' || now()::text, 'INFO');

commit;

select * from evidence;