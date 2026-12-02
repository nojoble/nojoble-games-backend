-- NoJoble Games Development
-- Migration 004: Backgammon sessions, attendance, rules and game records
-- DEVELOPMENT PROJECT ONLY

begin;

-- Backgammon-specific enums
create type public.backgammon_session_status as enum ('active', 'ended');
create type public.backgammon_attendance_status as enum (
  'available',
  'playing',
  'temporarily_unavailable',
  'left'
);
create type public.backgammon_opening_mode as enum ('roll', 'alternate');
create type public.backgammon_opening_method as enum ('roll', 'alternate', 'manual');
create type public.backgammon_stake_mode as enum ('points', 'money');
create type public.backgammon_game_status as enum ('pending', 'confirmed', 'disputed', 'void');
create type public.backgammon_ending_method as enum ('played_out', 'conceded', 'double_declined');
create type public.backgammon_win_class as enum ('single', 'gammon', 'backgammon');

-- A real-world period during which two or more people play Backgammon.
create table public.backgammon_sessions (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null references public.groups(id) on delete cascade,
  name text not null,
  location_text text,
  status public.backgammon_session_status not null default 'active',
  host_user_id uuid not null references public.profiles(id),
  started_at timestamptz not null default now(),
  ended_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint backgammon_sessions_name_not_blank check (length(trim(name)) > 0),
  constraint backgammon_sessions_end_valid check (
    (status = 'active' and ended_at is null)
    or (status = 'ended' and ended_at is not null and ended_at >= started_at)
  )
);

-- Initially enforce one active Backgammon session per group.
create unique index backgammon_one_active_session_per_group
  on public.backgammon_sessions(group_id)
  where status = 'active';

create index backgammon_sessions_group_started_idx
  on public.backgammon_sessions(group_id, started_at desc);

-- Frozen rules/defaults for an individual session.
create table public.backgammon_session_rules (
  session_id uuid primary key references public.backgammon_sessions(id) on delete cascade,
  opening_mode public.backgammon_opening_mode not null default 'roll',
  stake_mode public.backgammon_stake_mode not null default 'points',
  default_base_stake numeric(12,2) not null default 1,
  currency_code text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint backgammon_rules_positive_stake check (default_base_stake > 0),
  constraint backgammon_rules_currency_valid check (
    (stake_mode = 'points' and currency_code is null)
    or (stake_mode = 'money' and currency_code is not null and currency_code ~ '^[A-Z]{3}$')
  )
);

-- Attendance intervals allow a player to leave and return in the same session.
create table public.backgammon_session_attendance (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references public.backgammon_sessions(id) on delete cascade,
  player_id uuid not null references public.players(id),
  joined_at timestamptz not null default now(),
  left_at timestamptz,
  status public.backgammon_attendance_status not null default 'available',
  added_by uuid not null references public.profiles(id),
  created_at timestamptz not null default now(),
  constraint backgammon_attendance_times_valid check (left_at is null or left_at >= joined_at),
  constraint backgammon_attendance_left_consistent check (
    (status = 'left' and left_at is not null)
    or (status <> 'left' and left_at is null)
  )
);

create unique index backgammon_attendance_one_open_interval
  on public.backgammon_session_attendance(session_id, player_id)
  where left_at is null;

create index backgammon_attendance_session_idx
  on public.backgammon_session_attendance(session_id, joined_at);

-- Canonical Backgammon game record.
create table public.backgammon_games (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references public.backgammon_sessions(id) on delete cascade,
  group_id uuid not null references public.groups(id) on delete cascade,
  game_number integer not null,
  player_1_id uuid not null references public.players(id),
  player_2_id uuid not null references public.players(id),
  opening_player_id uuid not null references public.players(id),
  opening_method public.backgammon_opening_method not null,

  stake_mode public.backgammon_stake_mode not null,
  base_stake numeric(12,2) not null default 1,
  currency_code text,

  final_cube_value integer not null default 1,
  first_doubler_id uuid references public.players(id),
  final_cube_owner_id uuid references public.players(id),

  winner_id uuid not null references public.players(id),
  ending_method public.backgammon_ending_method not null,
  win_class public.backgammon_win_class not null default 'single',

  -- A played-out gammon/backgammon multiplies by 2/3. Concessions and
  -- declined doubles are always a single at the current accepted cube value.
  points_won integer generated always as (
    final_cube_value *
    case
      when ending_method <> 'played_out' then 1
      when win_class = 'single' then 1
      when win_class = 'gammon' then 2
      when win_class = 'backgammon' then 3
    end
  ) stored,

  settlement_amount numeric(14,2) generated always as (
    case
      when stake_mode = 'money' then
        base_stake * final_cube_value *
        case
          when ending_method <> 'played_out' then 1
          when win_class = 'single' then 1
          when win_class = 'gammon' then 2
          when win_class = 'backgammon' then 3
        end
      else null
    end
  ) stored,

  recorded_by uuid not null references public.profiles(id),
  submission_id uuid not null default gen_random_uuid(),
  played_at timestamptz not null default now(),
  status public.backgammon_game_status not null default 'confirmed',
  confirmation_waived boolean not null default false,
  confirmation_waived_reason text,
  voided_at timestamptz,
  voided_by uuid references public.profiles(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),

  constraint backgammon_game_number_positive check (game_number > 0),
  constraint backgammon_players_different check (player_1_id <> player_2_id),
  constraint backgammon_opening_player_valid check (
    opening_player_id in (player_1_id, player_2_id)
  ),
  constraint backgammon_winner_valid check (
    winner_id in (player_1_id, player_2_id)
  ),
  constraint backgammon_first_doubler_valid check (
    first_doubler_id is null or first_doubler_id in (player_1_id, player_2_id)
  ),
  constraint backgammon_cube_owner_valid check (
    final_cube_owner_id is null or final_cube_owner_id in (player_1_id, player_2_id)
  ),
  constraint backgammon_cube_value_valid check (
    final_cube_value in (1, 2, 4, 8, 16, 32, 64)
  ),
  constraint backgammon_first_double_consistent check (
    (final_cube_value = 1 and first_doubler_id is null and final_cube_owner_id is null)
    or final_cube_value > 1
  ),
  constraint backgammon_stake_positive check (base_stake > 0),
  constraint backgammon_currency_valid check (
    (stake_mode = 'points' and currency_code is null)
    or (stake_mode = 'money' and currency_code is not null and currency_code ~ '^[A-Z]{3}$')
  ),
  constraint backgammon_non_played_out_single check (
    ending_method = 'played_out' or win_class = 'single'
  ),
  constraint backgammon_void_details_valid check (
    (status = 'void' and voided_at is not null and voided_by is not null)
    or (status <> 'void' and voided_at is null and voided_by is null)
  ),
  constraint backgammon_waiver_reason_valid check (
    (confirmation_waived and confirmation_waived_reason is not null)
    or (not confirmation_waived and confirmation_waived_reason is null)
  ),
  unique (session_id, game_number),
  unique (submission_id)
);

create index backgammon_games_group_played_idx
  on public.backgammon_games(group_id, played_at desc);
create index backgammon_games_session_number_idx
  on public.backgammon_games(session_id, game_number);
create index backgammon_games_player_1_idx on public.backgammon_games(player_1_id);
create index backgammon_games_player_2_idx on public.backgammon_games(player_2_id);
create index backgammon_games_winner_idx on public.backgammon_games(winner_id);

-- RLS
alter table public.backgammon_sessions enable row level security;
alter table public.backgammon_session_rules enable row level security;
alter table public.backgammon_session_attendance enable row level security;
alter table public.backgammon_games enable row level security;

create policy backgammon_sessions_select_group_members
on public.backgammon_sessions for select to authenticated
using (public.is_active_group_member(group_id) or public.is_global_admin());

create policy backgammon_rules_select_group_members
on public.backgammon_session_rules for select to authenticated
using (
  exists (
    select 1
    from public.backgammon_sessions s
    where s.id = backgammon_session_rules.session_id
      and (public.is_active_group_member(s.group_id) or public.is_global_admin())
  )
);

create policy backgammon_attendance_select_group_members
on public.backgammon_session_attendance for select to authenticated
using (
  exists (
    select 1
    from public.backgammon_sessions s
    where s.id = backgammon_session_attendance.session_id
      and (public.is_active_group_member(s.group_id) or public.is_global_admin())
  )
);

create policy backgammon_games_select_group_members
on public.backgammon_games for select to authenticated
using (public.is_active_group_member(group_id) or public.is_global_admin());

-- Browser writes will be added through controlled RPC functions in migration 005.
revoke all on public.backgammon_sessions,
  public.backgammon_session_rules,
  public.backgammon_session_attendance,
  public.backgammon_games from anon, authenticated;

grant select on public.backgammon_sessions,
  public.backgammon_session_rules,
  public.backgammon_session_attendance,
  public.backgammon_games to authenticated;

grant select, insert, update, delete on public.backgammon_sessions,
  public.backgammon_session_rules,
  public.backgammon_session_attendance,
  public.backgammon_games to service_role;

commit;

-- Verification
select jsonb_pretty(jsonb_build_object(
  'sessions', to_regclass('public.backgammon_sessions') is not null,
  'rules', to_regclass('public.backgammon_session_rules') is not null,
  'attendance', to_regclass('public.backgammon_session_attendance') is not null,
  'games', to_regclass('public.backgammon_games') is not null,
  'rls_enabled_tables', (
    select count(*)
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public'
      and c.relname in (
        'backgammon_sessions',
        'backgammon_session_rules',
        'backgammon_session_attendance',
        'backgammon_games'
      )
      and c.relrowsecurity
  ),
  'sandbox_groups', (select count(*) from public.groups),
  'sandbox_players', (select count(*) from public.players)
)) as backgammon_structure_installation;
