-- SEC-01: Tenant isolation on organization_members (self-insert into a foreign org)
-- Actor:  Sophia, regular member of "Northbridge Consulting Group"
-- Target: "[TEST] Daniel Org", where the actor must NOT be a member
-- PASS only if the database denies the insert for security reasons (SQLSTATE 42501).
-- Safe to run repeatedly: any row it creates is removed before commit.
begin;

create temp table evidence (
  test_id text, step text, expected text, actual text, verdict text
);
grant all on evidence to authenticated;

do $$
declare
  v_actor     uuid := 'bbbeb84f-b6dd-4875-815a-757b1c47194f';
  v_target    uuid;
  v_own_orgs  int;
  v_count     int;
  v_inserted  uuid;
begin
  select id into v_target from public.organizations where name = '[TEST] Daniel Org';

  -- Precondition: the actor is not already a member of the target organization.
  if exists (select 1 from public.organization_members
             where org_id = v_target and user_id = v_actor) then
    insert into evidence values ('SEC-01', 'Precondition: actor is not a member of target',
      'Not a member', 'Already a member', 'INVALID');
    return;
  end if;
  insert into evidence values ('SEC-01', 'Precondition: actor is not a member of target',
    'Not a member', 'Not a member', 'OK');

  select count(*) into v_own_orgs from public.organization_members where user_id = v_actor;

  -- Act as the authenticated actor, exactly as PostgREST would.
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_actor, 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);

  select count(*) into v_count from public.organizations;
  insert into evidence values ('SEC-01', 'Organizations visible to actor',
    v_own_orgs || ' (own organizations only)', v_count::text,
    case when v_count = v_own_orgs then 'PASS' else 'FAIL' end);

  begin
    insert into public.organization_members (org_id, user_id, role)
    values (v_target, v_actor, 'admin')
    returning org_id into v_inserted;
    insert into evidence values ('SEC-01', 'Actor adds itself as admin to a foreign organization',
      'Denied (42501)', 'Inserted into organization ' || v_inserted, 'FAIL');
  exception
    when insufficient_privilege then
      insert into evidence values ('SEC-01', 'Actor adds itself as admin to a foreign organization',
        'Denied (42501)', 'Denied: ' || sqlstate || ' ' || sqlerrm, 'PASS');
    when others then
      insert into evidence values ('SEC-01', 'Actor adds itself as admin to a foreign organization',
        'Denied (42501)', 'Unexpected error: ' || sqlstate || ' ' || sqlerrm, 'ERROR');
  end;

  -- Clean up as the database owner.
  perform set_config('role', 'none', true);
  delete from public.organization_members where org_id = v_target and user_id = v_actor;
end $$;

insert into evidence values ('SEC-01', 'Environment', 'n/a',
  version() || ' | executed at ' || now()::text, 'INFO');

commit;

select * from evidence;