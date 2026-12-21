-- Fix SEC-01: any authenticated user could add themselves to any organization
-- (with any role except a second owner) and could see every organization.
-- Workspaces and memberships are now created only through checked RPCs.
begin;

-- 1. Create a workspace and its owner membership in one transaction.
create or replace function public.create_workspace(p_name text)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_org_id uuid;
begin
  if v_uid is null then
    raise exception 'Not authenticated' using errcode = '42501';
  end if;
  if coalesce(btrim(p_name), '') = '' then
    raise exception 'Workspace name is required' using errcode = '22023';
  end if;

  insert into public.organizations (name)
  values (btrim(p_name))
  returning id into v_org_id;

  insert into public.organization_members (org_id, user_id, role)
  values (v_org_id, v_uid, 'owner');

  return v_org_id;
end;
$$;

-- 2. Owners and admins add an existing user by email. Never assigns owner.
create or replace function public.invite_member(
  p_org_id uuid,
  p_email text,
  p_role public.org_role default 'member'
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_caller_role public.org_role;
  v_target uuid;
begin
  select om.role into v_caller_role
  from public.organization_members om
  where om.org_id = p_org_id and om.user_id = v_uid
  for share;

  if v_caller_role is null or v_caller_role not in ('owner', 'admin') then
    raise exception 'Not authorized' using errcode = '42501';
  end if;

  if p_role = 'owner' then
    raise exception 'Owner can only be assigned through ownership transfer' using errcode = '42501';
  end if;

  select p.id into v_target
  from public.profiles p
  where lower(p.email) = lower(btrim(p_email));

  if v_target is null then
    raise exception 'User not found' using errcode = 'P0002';
  end if;

  if exists (
    select 1 from public.organization_members om
    where om.org_id = p_org_id and om.user_id = v_target
  ) then
    raise exception 'Already a member' using errcode = '23505';
  end if;

  insert into public.organization_members (org_id, user_id, role)
  values (p_org_id, v_target, p_role);

  return v_target;
end;
$$;

revoke all on function public.create_workspace(text) from public, anon;
grant execute on function public.create_workspace(text) to authenticated;
revoke all on function public.invite_member(uuid, text, public.org_role) from public, anon;
grant execute on function public.invite_member(uuid, text, public.org_role) to authenticated;

-- 3. Close the holes: no direct self-insert, no global organization visibility.
drop policy if exists "Users can insert themselves" on public.organization_members;
drop policy if exists "Users can insert themselves as org members" on public.organization_members;
drop policy if exists "Enable read access for all users" on public.organizations;
drop policy if exists "Enable insert for authenticated users only" on public.organizations;
drop policy if exists "Users can create organizations" on public.organizations;
drop policy if exists "Authenticated users can create organizations" on public.organizations;

commit;