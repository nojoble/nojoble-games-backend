-- NoJoble Games Development
-- Migration 005: controlled Backgammon session and game mutation RPCs
-- DEVELOPMENT PROJECT ONLY

begin;

-- Refine cube consistency so an opening double may be declined while the
-- accepted cube remains at 1, but the first doubler is still recorded.
alter table public.backgammon_games
  drop constraint if exists backgammon_first_double_consistent;

alter table public.backgammon_games
  add constraint backgammon_first_double_consistent check (
    (
      final_cube_value = 1
      and final_cube_owner_id is null
      and (
        first_doubler_id is null
        or ending_method = 'double_declined'
      )
    )
    or (
      final_cube_value > 1
      and first_doubler_id is not null
      and final_cube_owner_id is not null
    )
  );

create or replace function public.start_backgammon_session(
  target_group_id uuid,
  session_name text,
  session_location text,
  initial_player_ids uuid[],
  new_opening_mode public.backgammon_opening_mode,
  new_stake_mode public.backgammon_stake_mode,
  new_default_base_stake numeric,
  new_currency_code text default null
)
returns public.backgammon_sessions
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_name text := trim(session_name);
  v_location text := nullif(trim(coalesce(session_location, '')), '');
  v_currency text := nullif(upper(trim(coalesce(new_currency_code, ''))), '');
  v_unique_count integer;
  v_valid_count integer;
  v_host_player_id uuid;
  v_session public.backgammon_sessions;
begin
  if v_user_id is null then
    raise exception 'Authentication required';
  end if;
  if not public.is_active_group_member(target_group_id) then
    raise exception 'Active group membership required';
  end if;
  if length(v_name) < 1 or length(v_name) > 100 then
    raise exception 'Session name must contain between 1 and 100 characters';
  end if;
  if initial_player_ids is null then
    raise exception 'Select at least two players';
  end if;

  select count(distinct x.player_id)
    into v_unique_count
  from unnest(initial_player_ids) as x(player_id);

  if v_unique_count < 2 then
    raise exception 'Select at least two different players';
  end if;

  select count(*)
    into v_valid_count
  from public.players p
  where p.id = any(initial_player_ids)
    and p.group_id = target_group_id
    and p.is_active;

  if v_valid_count <> v_unique_count then
    raise exception 'Every selected player must be active in the target group';
  end if;

  select p.id
    into v_host_player_id
  from public.players p
  where p.group_id = target_group_id
    and p.auth_user_id = v_user_id
    and p.is_active;

  if v_host_player_id is null or not (v_host_player_id = any(initial_player_ids)) then
    raise exception 'The signed-in host must be one of the selected players';
  end if;

  if new_default_base_stake is null or new_default_base_stake <= 0 then
    raise exception 'Default stake must be greater than zero';
  end if;
  if new_stake_mode = 'points' then
    v_currency := null;
  elsif v_currency is null or v_currency !~ '^[A-Z]{3}$' then
    raise exception 'Money sessions require a three-letter currency code';
  end if;

  insert into public.backgammon_sessions (
    group_id, name, location_text, host_user_id
  ) values (
    target_group_id, v_name, v_location, v_user_id
  ) returning * into v_session;

  insert into public.backgammon_session_rules (
    session_id, opening_mode, stake_mode, default_base_stake, currency_code
  ) values (
    v_session.id, new_opening_mode, new_stake_mode,
    new_default_base_stake, v_currency
  );

  insert into public.backgammon_session_attendance (
    session_id, player_id, status, added_by
  )
  select v_session.id, x.player_id, 'available', v_user_id
  from (
    select distinct unnest(initial_player_ids) as player_id
  ) x;

  return v_session;
end;
$$;

create or replace function public.add_backgammon_session_participant(
  target_session_id uuid,
  target_player_id uuid
)
returns public.backgammon_session_attendance
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_group_id uuid;
  v_status public.backgammon_session_status;
  v_row public.backgammon_session_attendance;
begin
  if v_user_id is null then raise exception 'Authentication required'; end if;

  select s.group_id, s.status
    into v_group_id, v_status
  from public.backgammon_sessions s
  where s.id = target_session_id;

  if v_group_id is null then raise exception 'Session not found'; end if;
  if v_status <> 'active' then raise exception 'Session has ended'; end if;
  if not public.is_active_group_member(v_group_id) then
    raise exception 'Active group membership required';
  end if;
  if not exists (
    select 1 from public.players p
    where p.id = target_player_id
      and p.group_id = v_group_id
      and p.is_active
  ) then
    raise exception 'Player is not active in this group';
  end if;

  select * into v_row
  from public.backgammon_session_attendance a
  where a.session_id = target_session_id
    and a.player_id = target_player_id
    and a.left_at is null;

  if found then
    update public.backgammon_session_attendance a
    set status = 'available'
    where a.id = v_row.id
    returning * into v_row;
    return v_row;
  end if;

  insert into public.backgammon_session_attendance (
    session_id, player_id, status, added_by
  ) values (
    target_session_id, target_player_id, 'available', v_user_id
  ) returning * into v_row;

  return v_row;
end;
$$;

create or replace function public.set_backgammon_participant_status(
  target_session_id uuid,
  target_player_id uuid,
  new_status public.backgammon_attendance_status
)
returns public.backgammon_session_attendance
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_group_id uuid;
  v_session_status public.backgammon_session_status;
  v_row public.backgammon_session_attendance;
begin
  if v_user_id is null then raise exception 'Authentication required'; end if;

  select s.group_id, s.status
    into v_group_id, v_session_status
  from public.backgammon_sessions s
  where s.id = target_session_id;

  if v_group_id is null then raise exception 'Session not found'; end if;
  if v_session_status <> 'active' then raise exception 'Session has ended'; end if;
  if not public.is_active_group_member(v_group_id) then
    raise exception 'Active group membership required';
  end if;

  select * into v_row
  from public.backgammon_session_attendance a
  where a.session_id = target_session_id
    and a.player_id = target_player_id
    and a.left_at is null;

  if not found then raise exception 'Player is not currently in the session'; end if;
  if new_status = 'left' and exists (
    select 1
    from public.players p
    where p.id = target_player_id
      and p.auth_user_id = v_user_id
  ) then
    raise exception 'The responsible signed-in user cannot leave their own active session';
  end if;

  update public.backgammon_session_attendance a
  set status = new_status,
      left_at = case when new_status = 'left' then now() else null end
  where a.id = v_row.id
  returning * into v_row;

  return v_row;
end;
$$;

create or replace function public.set_backgammon_session_rules(
  target_session_id uuid,
  new_opening_mode public.backgammon_opening_mode,
  new_stake_mode public.backgammon_stake_mode,
  new_default_base_stake numeric,
  new_currency_code text default null
)
returns public.backgammon_session_rules
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_session public.backgammon_sessions;
  v_currency text := nullif(upper(trim(coalesce(new_currency_code, ''))), '');
  v_rules public.backgammon_session_rules;
begin
  if v_user_id is null then raise exception 'Authentication required'; end if;

  select * into v_session
  from public.backgammon_sessions s
  where s.id = target_session_id;

  if not found then raise exception 'Session not found'; end if;
  if v_session.status <> 'active' then raise exception 'Session has ended'; end if;
  if v_session.host_user_id <> v_user_id
     and not public.is_group_admin(v_session.group_id) then
    raise exception 'Only the session host or a group administrator can change session rules';
  end if;
  if new_default_base_stake is null or new_default_base_stake <= 0 then
    raise exception 'Default stake must be greater than zero';
  end if;
  if new_stake_mode = 'points' then
    v_currency := null;
  elsif v_currency is null or v_currency !~ '^[A-Z]{3}$' then
    raise exception 'Money sessions require a three-letter currency code';
  end if;

  update public.backgammon_session_rules r
  set opening_mode = new_opening_mode,
      stake_mode = new_stake_mode,
      default_base_stake = new_default_base_stake,
      currency_code = v_currency,
      updated_at = now()
  where r.session_id = target_session_id
  returning * into v_rules;

  return v_rules;
end;
$$;

create or replace function public.record_backgammon_game(
  target_session_id uuid,
  first_player_id uuid,
  second_player_id uuid,
  actual_opening_player_id uuid,
  actual_opening_method public.backgammon_opening_method,
  game_stake_mode public.backgammon_stake_mode,
  game_base_stake numeric,
  game_currency_code text,
  accepted_cube_value integer,
  first_double_player_id uuid,
  accepted_cube_owner_id uuid,
  winning_player_id uuid,
  game_ending_method public.backgammon_ending_method,
  game_win_class public.backgammon_win_class,
  client_submission_id uuid
)
returns public.backgammon_games
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_session public.backgammon_sessions;
  v_recorder_player_id uuid;
  v_first_registered boolean;
  v_second_registered boolean;
  v_status public.backgammon_game_status;
  v_waived boolean;
  v_waiver_reason text;
  v_currency text := nullif(upper(trim(coalesce(game_currency_code, ''))), '');
  v_next_number integer;
  v_existing public.backgammon_games;
  v_game public.backgammon_games;
begin
  if v_user_id is null then raise exception 'Authentication required'; end if;
  if client_submission_id is null then raise exception 'Submission ID is required'; end if;

  select * into v_existing
  from public.backgammon_games g
  where g.submission_id = client_submission_id;
  if found then return v_existing; end if;

  -- Lock the session row so two devices cannot allocate the same game number.
  select * into v_session
  from public.backgammon_sessions s
  where s.id = target_session_id
  for update;

  if not found then raise exception 'Session not found'; end if;
  if v_session.status <> 'active' then raise exception 'Session has ended'; end if;
  if not public.is_active_group_member(v_session.group_id) then
    raise exception 'Active group membership required';
  end if;

  select p.id into v_recorder_player_id
  from public.players p
  join public.backgammon_session_attendance a
    on a.player_id = p.id
   and a.session_id = target_session_id
   and a.left_at is null
   and a.status in ('available', 'playing')
  where p.group_id = v_session.group_id
    and p.auth_user_id = v_user_id
    and p.is_active;

  if v_recorder_player_id is null then
    raise exception 'A signed-in available session participant must record the game';
  end if;
  if first_player_id = second_player_id then
    raise exception 'The two players must be different';
  end if;
  if actual_opening_player_id not in (first_player_id, second_player_id) then
    raise exception 'Opening player must be one of the two players';
  end if;
  if winning_player_id not in (first_player_id, second_player_id) then
    raise exception 'Winner must be one of the two players';
  end if;

  if not exists (
    select 1 from public.backgammon_session_attendance a
    where a.session_id = target_session_id
      and a.player_id = first_player_id
      and a.left_at is null
      and a.status in ('available', 'playing')
  ) or not exists (
    select 1 from public.backgammon_session_attendance a
    where a.session_id = target_session_id
      and a.player_id = second_player_id
      and a.left_at is null
      and a.status in ('available', 'playing')
  ) then
    raise exception 'Both players must currently be available in the session';
  end if;

  if not exists (
    select 1 from public.players p
    where p.id = first_player_id and p.group_id = v_session.group_id and p.is_active
  ) or not exists (
    select 1 from public.players p
    where p.id = second_player_id and p.group_id = v_session.group_id and p.is_active
  ) then
    raise exception 'Both players must be active members of this group player directory';
  end if;

  if accepted_cube_value not in (1, 2, 4, 8, 16, 32, 64) then
    raise exception 'Cube value must be 1, 2, 4, 8, 16, 32 or 64';
  end if;
  if first_double_player_id is not null
     and first_double_player_id not in (first_player_id, second_player_id) then
    raise exception 'First doubler must be one of the two players';
  end if;
  if accepted_cube_owner_id is not null
     and accepted_cube_owner_id not in (first_player_id, second_player_id) then
    raise exception 'Cube owner must be one of the two players';
  end if;
  if accepted_cube_value = 1 then
    if accepted_cube_owner_id is not null then
      raise exception 'A centred cube at value 1 has no owner';
    end if;
    if first_double_player_id is not null and game_ending_method <> 'double_declined' then
      raise exception 'A first doubler at cube value 1 is valid only when that double was declined';
    end if;
  else
    if first_double_player_id is null or accepted_cube_owner_id is null then
      raise exception 'A cube above 1 requires the first doubler and final cube owner';
    end if;
  end if;

  if game_ending_method <> 'played_out' and game_win_class <> 'single' then
    raise exception 'Conceded and declined-double endings must be single wins';
  end if;
  if game_ending_method = 'double_declined'
     and first_double_player_id is null then
    raise exception 'A declined double requires a recorded first doubler';
  end if;

  if game_base_stake is null or game_base_stake <= 0 then
    raise exception 'Base stake must be greater than zero';
  end if;
  if game_stake_mode = 'points' then
    v_currency := null;
  elsif v_currency is null or v_currency !~ '^[A-Z]{3}$' then
    raise exception 'Money games require a three-letter currency code';
  end if;

  select p.player_type = 'registered'
    into v_first_registered
  from public.players p where p.id = first_player_id;
  select p.player_type = 'registered'
    into v_second_registered
  from public.players p where p.id = second_player_id;

  if v_first_registered and v_second_registered then
    v_status := 'pending';
    v_waived := false;
    v_waiver_reason := null;
  else
    v_status := 'confirmed';
    v_waived := true;
    v_waiver_reason := 'At least one participant is a guest without a login';
  end if;

  select coalesce(max(g.game_number), 0) + 1
    into v_next_number
  from public.backgammon_games g
  where g.session_id = target_session_id;

  insert into public.backgammon_games (
    session_id, group_id, game_number,
    player_1_id, player_2_id, opening_player_id, opening_method,
    stake_mode, base_stake, currency_code,
    final_cube_value, first_doubler_id, final_cube_owner_id,
    winner_id, ending_method, win_class,
    recorded_by, submission_id, status,
    confirmation_waived, confirmation_waived_reason
  ) values (
    target_session_id, v_session.group_id, v_next_number,
    first_player_id, second_player_id, actual_opening_player_id, actual_opening_method,
    game_stake_mode, game_base_stake, v_currency,
    accepted_cube_value, first_double_player_id, accepted_cube_owner_id,
    winning_player_id, game_ending_method, game_win_class,
    v_user_id, client_submission_id, v_status,
    v_waived, v_waiver_reason
  ) returning * into v_game;

  return v_game;
end;
$$;

create or replace function public.end_backgammon_session(target_session_id uuid)
returns public.backgammon_sessions
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_session public.backgammon_sessions;
begin
  if v_user_id is null then raise exception 'Authentication required'; end if;

  select * into v_session
  from public.backgammon_sessions s
  where s.id = target_session_id
  for update;

  if not found then raise exception 'Session not found'; end if;
  if v_session.status = 'ended' then return v_session; end if;
  if v_session.host_user_id <> v_user_id
     and not public.is_group_admin(v_session.group_id) then
    raise exception 'Only the session host or a group administrator can end the session';
  end if;

  update public.backgammon_session_attendance a
  set status = 'left', left_at = now()
  where a.session_id = target_session_id
    and a.left_at is null;

  update public.backgammon_sessions s
  set status = 'ended', ended_at = now(), updated_at = now()
  where s.id = target_session_id
  returning * into v_session;

  return v_session;
end;
$$;

create or replace function public.void_backgammon_game(target_game_id uuid)
returns public.backgammon_games
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_game public.backgammon_games;
begin
  if v_user_id is null then raise exception 'Authentication required'; end if;

  select * into v_game
  from public.backgammon_games g
  where g.id = target_game_id
  for update;

  if not found then raise exception 'Game not found'; end if;
  if not public.is_group_admin(v_game.group_id) then
    raise exception 'Group administrator permission required';
  end if;
  if v_game.status = 'void' then return v_game; end if;

  update public.backgammon_games g
  set status = 'void', voided_at = now(), voided_by = v_user_id, updated_at = now()
  where g.id = target_game_id
  returning * into v_game;

  return v_game;
end;
$$;

-- Only authenticated users may call the controlled mutation RPCs.
revoke all on function public.start_backgammon_session(
  uuid, text, text, uuid[], public.backgammon_opening_mode,
  public.backgammon_stake_mode, numeric, text
) from public, anon;
revoke all on function public.add_backgammon_session_participant(uuid, uuid) from public, anon;
revoke all on function public.set_backgammon_participant_status(
  uuid, uuid, public.backgammon_attendance_status
) from public, anon;
revoke all on function public.set_backgammon_session_rules(
  uuid, public.backgammon_opening_mode,
  public.backgammon_stake_mode, numeric, text
) from public, anon;
revoke all on function public.record_backgammon_game(
  uuid, uuid, uuid, uuid, public.backgammon_opening_method,
  public.backgammon_stake_mode, numeric, text, integer,
  uuid, uuid, uuid, public.backgammon_ending_method,
  public.backgammon_win_class, uuid
) from public, anon;
revoke all on function public.end_backgammon_session(uuid) from public, anon;
revoke all on function public.void_backgammon_game(uuid) from public, anon;

grant execute on function public.start_backgammon_session(
  uuid, text, text, uuid[], public.backgammon_opening_mode,
  public.backgammon_stake_mode, numeric, text
) to authenticated;
grant execute on function public.add_backgammon_session_participant(uuid, uuid) to authenticated;
grant execute on function public.set_backgammon_participant_status(
  uuid, uuid, public.backgammon_attendance_status
) to authenticated;
grant execute on function public.set_backgammon_session_rules(
  uuid, public.backgammon_opening_mode,
  public.backgammon_stake_mode, numeric, text
) to authenticated;
grant execute on function public.record_backgammon_game(
  uuid, uuid, uuid, uuid, public.backgammon_opening_method,
  public.backgammon_stake_mode, numeric, text, integer,
  uuid, uuid, uuid, public.backgammon_ending_method,
  public.backgammon_win_class, uuid
) to authenticated;
grant execute on function public.end_backgammon_session(uuid) to authenticated;
grant execute on function public.void_backgammon_game(uuid) to authenticated;

commit;

-- Verification
select jsonb_pretty(jsonb_build_object(
  'installed_function_count', (
    select count(*)
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.proname in (
        'start_backgammon_session',
        'add_backgammon_session_participant',
        'set_backgammon_participant_status',
        'set_backgammon_session_rules',
        'record_backgammon_game',
        'end_backgammon_session',
        'void_backgammon_game'
      )
  ),
  'security_definer_count', (
    select count(*)
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.proname in (
        'start_backgammon_session',
        'add_backgammon_session_participant',
        'set_backgammon_participant_status',
        'set_backgammon_session_rules',
        'record_backgammon_game',
        'end_backgammon_session',
        'void_backgammon_game'
      )
      and p.prosecdef
  ),
  'authenticated_execute_count', (
    select count(*)
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.proname in (
        'start_backgammon_session',
        'add_backgammon_session_participant',
        'set_backgammon_participant_status',
        'set_backgammon_session_rules',
        'record_backgammon_game',
        'end_backgammon_session',
        'void_backgammon_game'
      )
      and has_function_privilege('authenticated', p.oid, 'EXECUTE')
  ),
  'anon_execute_count', (
    select count(*)
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.proname in (
        'start_backgammon_session',
        'add_backgammon_session_participant',
        'set_backgammon_participant_status',
        'set_backgammon_session_rules',
        'record_backgammon_game',
        'end_backgammon_session',
        'void_backgammon_game'
      )
      and has_function_privilege('anon', p.oid, 'EXECUTE')
  )
)) as backgammon_rpc_installation;
