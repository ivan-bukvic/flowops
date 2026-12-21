-- Fix: owners/admins could not remove members, because RLS only lets a user
-- see their own membership row, and DELETE only affects rows the caller can see.
-- Removal now goes through a checked SECURITY DEFINER function.
create or replace function public.remove_member(p_org_id uuid, p_user_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_caller_role public.org_role;
  v_target_role public.org_role;
begin
  if v_uid is null then
    raise exception 'Not authenticated' using errcode = '42501';
  end if;

  -- Lock the caller's membership so it cannot be revoked while this call runs.
  select role into v_caller_role
  from public.organization_members
  where org_id = p_org_id and user_id = v_uid
  for share;

  if v_caller_role is null or v_caller_role not in ('owner', 'admin') then
    raise exception 'Not authorized' using errcode = '42501';
  end if;

  select role into v_target_role
  from public.organization_members
  where org_id = p_org_id and user_id = p_user_id
  for update;

  if v_target_role is null then
    raise exception 'Member not found' using errcode = 'P0002';
  end if;

  if v_target_role = 'owner' then
    raise exception 'The owner cannot be removed; transfer ownership first' using errcode = '42501';
  end if;

  if v_target_role = 'admin' and v_caller_role <> 'owner' then
    raise exception 'Only the owner can remove an admin' using errcode = '42501';
  end if;

  delete from public.organization_members
  where org_id = p_org_id and user_id = p_user_id;
end;
$$;

revoke all on function public.remove_member(uuid, uuid) from public, anon;
grant execute on function public.remove_member(uuid, uuid) to authenticated;

-- The direct DELETE policy never worked (see above). Removal goes through remove_member().
drop policy if exists "Owners and admins can delete members" on public.organization_members;