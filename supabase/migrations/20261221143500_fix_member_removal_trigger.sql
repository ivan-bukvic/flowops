-- Fix: the BEFORE DELETE trigger on organization_members returned NEW,
-- which is NULL on DELETE. Postgres treats that as "skip this row",
-- so every member removal was silently cancelled and removed members kept access.
-- The last-owner protection is unchanged.
create or replace function public.prevent_invalid_owner_modification()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  -- Ownership transfer bypasses the last-owner check.
  if current_setting('app.transfer_in_progress', true) = 'true' then
    if tg_op = 'DELETE' then
      return old;
    end if;
    return new;
  end if;

  if old.role = 'owner' and (tg_op = 'DELETE' or new.role <> 'owner') then
    if not exists (
      select 1
      from public.organization_members
      where org_id = old.org_id
        and role = 'owner'
        and user_id <> old.user_id
    ) then
      raise exception 'Cannot remove the last owner of the organization';
    end if;
  end if;

  if tg_op = 'DELETE' then
    return old;
  end if;
  return new;
end;
$$;