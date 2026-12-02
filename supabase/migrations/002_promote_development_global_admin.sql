-- NoJoble Games Development
-- Migration 002: promote the first sandbox user to Global Admin
-- DEVELOPMENT PROJECT ONLY
--
-- Before running, replace nojoble@hotmail.com below
-- with the exact email address used for the sandbox Auth user.

begin;

do $$
declare
  v_email text := lower(trim('nojoble@hotmail.com'));
  v_user_id uuid;
begin
  if v_email = 'nojoble@hotmail.com' then
    raise exception 'Replace the placeholder email before running this script';
  end if;

  select u.id
    into v_user_id
  from auth.users u
  where lower(u.email) = v_email;

  if v_user_id is null then
    raise exception 'No development Auth user was found for email %', v_email;
  end if;

  if not exists (
    select 1
    from public.profiles p
    where p.id = v_user_id
  ) then
    raise exception 'The public profile trigger has not created a profile for user %', v_user_id;
  end if;

  insert into public.app_user_permissions (
    user_id,
    is_global_admin,
    can_create_groups
  )
  values (
    v_user_id,
    true,
    true
  )
  on conflict (user_id) do update
    set is_global_admin = true,
        can_create_groups = true,
        updated_at = now();
end;
$$;

commit;

-- Verification
select
  p.id as user_id,
  p.display_name,
  permissions.is_global_admin,
  permissions.can_create_groups
from public.profiles p
join public.app_user_permissions permissions
  on permissions.user_id = p.id
where permissions.is_global_admin = true;
