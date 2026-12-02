-- NoJoble Games Development
-- Migration 003: create the initial Backgammon sandbox group
-- DEVELOPMENT PROJECT ONLY
--
-- Replace YOUR-DEVELOPMENT-EMAIL@example.com with the exact email address
-- used for your development Supabase Auth user.

begin;

do $$
declare
  v_email text := lower(trim('nojoble@hotmail.com'));
  v_user_id uuid;
  v_display_name text;
  v_group_id uuid;
begin
  if v_email = 'your-development-email@example.com' then
    raise exception 'Replace the placeholder email before running this script';
  end if;

  select u.id
    into v_user_id
  from auth.users u
  where lower(u.email) = v_email;

  if v_user_id is null then
    raise exception 'No development Auth user was found for email %', v_email;
  end if;

  select p.display_name
    into v_display_name
  from public.profiles p
  where p.id = v_user_id;

  if v_display_name is null then
    raise exception 'No public profile exists for development user %', v_user_id;
  end if;

  select g.id
    into v_group_id
  from public.groups g
  where lower(g.name) = lower('Backgammon Sandbox')
  limit 1;

  if v_group_id is null then
    insert into public.groups (name, created_by)
    values ('Backgammon Sandbox', v_user_id)
    returning id into v_group_id;
  end if;

  insert into public.group_members (group_id, profile_id, role, status)
  values (v_group_id, v_user_id, 'admin', 'active')
  on conflict (group_id, profile_id) do update
    set role = 'admin',
        status = 'active';

  insert into public.players (
    group_id,
    display_name,
    auth_user_id,
    player_type,
    is_active,
    created_by
  )
  values (
    v_group_id,
    v_display_name,
    v_user_id,
    'registered',
    true,
    v_user_id
  )
  on conflict (group_id, auth_user_id) where auth_user_id is not null
  do update
    set display_name = excluded.display_name,
        is_active = true,
        updated_at = now();

  if not exists (
    select 1 from public.players p
    where p.group_id = v_group_id
      and lower(p.display_name) = lower('Test Alice')
  ) then
    insert into public.players (
      group_id, display_name, player_type, is_active, created_by
    ) values (
      v_group_id, 'Test Alice', 'guest', true, v_user_id
    );
  end if;

  if not exists (
    select 1 from public.players p
    where p.group_id = v_group_id
      and lower(p.display_name) = lower('Test Bob')
  ) then
    insert into public.players (
      group_id, display_name, player_type, is_active, created_by
    ) values (
      v_group_id, 'Test Bob', 'guest', true, v_user_id
    );
  end if;
end;
$$;

commit;

-- Verification
select jsonb_pretty(jsonb_build_object(
  'group', (
    select jsonb_build_object('id', g.id, 'name', g.name)
    from public.groups g
    where lower(g.name) = lower('Backgammon Sandbox')
    limit 1
  ),
  'members', (
    select count(*)
    from public.group_members gm
    join public.groups g on g.id = gm.group_id
    where lower(g.name) = lower('Backgammon Sandbox')
  ),
  'players', (
    select jsonb_agg(
      jsonb_build_object(
        'display_name', p.display_name,
        'player_type', p.player_type,
        'is_active', p.is_active
      ) order by p.display_name
    )
    from public.players p
    join public.groups g on g.id = p.group_id
    where lower(g.name) = lower('Backgammon Sandbox')
  )
)) as backgammon_sandbox_setup;
