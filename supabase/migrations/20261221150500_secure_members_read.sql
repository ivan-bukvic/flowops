-- Fix SEC-03: the org_members_simple view had no security_invoker option, so it ran with
-- the owner's privileges and bypassed RLS. Anyone holding the public anon key could read
-- members, roles and names of every organization.
-- The members list now reads through get_org_members_with_email(), which checks membership.
--
-- In-flight authorization: the caller's own membership row is locked FOR SHARE for the
-- duration of the call (until the end of the transaction). A concurrent removal of the
-- caller needs a row lock on that row, so it waits until this read has finished.
-- A removal that committed before the call makes the membership check fail.
begin;

drop view if exists public.org_members_simple;

drop function if exists public.get_org_members_with_email(uuid);

create function public.get_org_members_with_email(p_org_id uuid)
returns table(user_id uuid, email text, full_name text, role public.org_role)
language plpgsql
volatile
security definer
set search_path = public
as $$
begin
  perform 1
  from public.organization_members om
  where om.org_id = p_org_id
    and om.user_id = auth.uid()
  for share;

  if not found then
    raise exception 'Not authorized' using errcode = '42501';
  end if;

  return query
  select om.user_id, p.email, p.full_name, om.role
  from public.organization_members om
  left join public.profiles p on p.id = om.user_id
  where om.org_id = p_org_id
  order by om.role, p.email;
end;
$$;

revoke all on function public.get_org_members_with_email(uuid) from public, anon;
grant execute on function public.get_org_members_with_email(uuid) to authenticated;

-- Same pattern for the role-only variant.
create or replace function public.get_org_members(p_org_id uuid)
returns table(user_id uuid, role text)
language plpgsql
volatile
security definer
set search_path = public
as $$
begin
  perform 1
  from public.organization_members om
  where om.org_id = p_org_id
    and om.user_id = auth.uid()
  for share;

  if not found then
    raise exception 'Not authorized' using errcode = '42501';
  end if;

  return query
  select om.user_id, om.role::text
  from public.organization_members om
  where om.org_id = p_org_id;
end;
$$;

revoke all on function public.get_org_members(uuid) from public, anon;
grant execute on function public.get_org_members(uuid) to authenticated;

commit;
