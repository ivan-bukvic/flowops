-- SEC-03: Cross-tenant read of organization members
-- Read paths: (a) the org_members_simple view, (b) get_org_members_with_email()
-- Actor 1: Sophia, authenticated, member of "Northbridge Consulting Group" only
-- Actor 2: anonymous visitor (anon key, not logged in)
-- Target:  members of "[TEST] Daniel Org"
-- PASS only if no actor can read members of an organization they do not belong to.
begin;

create temp table evidence (
  test_id text, step text, expected text, actual text, verdict text
);
grant all on evidence to authenticated, anon;

do $$
declare
  v_actor  uuid := 'bbbeb84f-b6dd-4875-815a-757b1c47194f';
  v_target uuid;
  v_count  int;
  v_label  text;
  v_claims text;
  v_role   text;
begin
  select id into v_target from public.organizations where name = '[TEST] Daniel Org';

  if exists (select 1 from public.organization_members
             where org_id = v_target and user_id = v_actor) then
    insert into evidence values ('SEC-03', 'Precondition: actor is not a member of target',
      'Not a member', 'Already a member', 'INVALID');
    return;
  end if;
  insert into evidence values ('SEC-03', 'Precondition: actor is not a member of target',
    'Not a member', 'Not a member', 'OK');

  for i in 1..2 loop
    if i = 1 then
      v_label  := 'Authenticated non-member';
      v_claims := json_build_object('sub', v_actor, 'role', 'authenticated')::text;
      v_role   := 'authenticated';
    else
      v_label  := 'Anonymous visitor';
      v_claims := '{"role":"anon"}';
      v_role   := 'anon';
    end if;

    perform set_config('request.jwt.claims', v_claims, true);
    perform set_config('role', v_role, true);

    -- (a) the view
    begin
      execute 'select count(*) from public.org_members_simple where org_id = $1'
        into v_count using v_target;
      insert into evidence values ('SEC-03', v_label || ' reads foreign members via view',
        '0 rows, denied or view removed', v_count || ' rows',
        case when v_count = 0 then 'PASS' else 'FAIL' end);
    exception
      when undefined_table then
        insert into evidence values ('SEC-03', v_label || ' reads foreign members via view',
          '0 rows, denied or view removed', 'View does not exist', 'PASS');
      when insufficient_privilege then
        insert into evidence values ('SEC-03', v_label || ' reads foreign members via view',
          '0 rows, denied or view removed', 'Denied: ' || sqlstate, 'PASS');
    end;

    -- (b) the read function
    begin
      select count(*) into v_count from public.get_org_members_with_email(v_target);
      insert into evidence values ('SEC-03', v_label || ' calls get_org_members_with_email()',
        'Denied', v_count || ' rows returned', 'FAIL');
    exception when others then
      insert into evidence values ('SEC-03', v_label || ' calls get_org_members_with_email()',
        'Denied', 'Denied: ' || sqlstate || ' ' || sqlerrm,
        case when sqlstate = '42501' or sqlerrm ilike '%not authorized%' then 'PASS' else 'ERROR' end);
    end;

    perform set_config('role', 'none', true);
  end loop;
end $$;

insert into evidence values ('SEC-03', 'Environment', 'n/a',
  version() || ' | executed at ' || now()::text, 'INFO');

commit;

select * from evidence;