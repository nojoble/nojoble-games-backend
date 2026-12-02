-- NoJoble Games Development
-- Migration 006: Backgammon result confirmations and disputes
-- DEVELOPMENT PROJECT ONLY

begin;

create type public.backgammon_confirmation_status
  as enum ('awaiting', 'confirmed', 'disputed');

create table public.backgammon_game_confirmations (
  id uuid primary key default gen_random_uuid(),
  game_id uuid not null references public.backgammon_games(id) on delete cascade,
  player_id uuid not null references public.players(id),
  status public.backgammon_confirmation_status not null default 'awaiting',
  responded_at timestamptz,
  created_at timestamptz not null default now(),
  unique (game_id, player_id),
  constraint backgammon_confirmation_response_time check (
    (status = 'awaiting' and responded_at is null)
    or (status <> 'awaiting' and responded_at is not null)
  )
);

create index backgammon_confirmations_game_idx
  on public.backgammon_game_confirmations(game_id);
create index backgammon_confirmations_player_idx
  on public.backgammon_game_confirmations(player_id, status);

create or replace function public.refresh_backgammon_game_status(target_game_id uuid)
returns public.backgammon_game_status
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_current_status public.backgammon_game_status;
  v_confirmation_waived boolean;
  v_total integer;
  v_confirmed integer;
  v_disputed integer;
  v_new_status public.backgammon_game_status;
begin
  select g.status, g.confirmation_waived
    into v_current_status, v_confirmation_waived
  from public.backgammon_games g
  where g.id = target_game_id
  for update;

  if not found then raise exception 'Game not found'; end if;
  if v_current_status = 'void' then return 'void'; end if;
  if v_confirmation_waived then
    update public.backgammon_games g
    set status = 'confirmed', updated_at = now()
    where g.id = target_game_id;
    return 'confirmed';
  end if;

  select
    count(*),
    count(*) filter (where c.status = 'confirmed'),
    count(*) filter (where c.status = 'disputed')
  into v_total, v_confirmed, v_disputed
  from public.backgammon_game_confirmations c
  where c.game_id = target_game_id;

  if v_disputed > 0 then
    v_new_status := 'disputed';
  elsif v_total > 0 and v_confirmed = v_total then
    v_new_status := 'confirmed';
  else
    v_new_status := 'pending';
  end if;

  update public.backgammon_games g
  set status = v_new_status, updated_at = now()
  where g.id = target_game_id;

  return v_new_status;
end;
$$;

create or replace function public.create_backgammon_confirmation_rows()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.confirmation_waived then
    return new;
  end if;

  insert into public.backgammon_game_confirmations (
    game_id, player_id, status, responded_at
  )
  select
    new.id,
    p.id,
    case when p.auth_user_id = new.recorded_by
      then 'confirmed'::public.backgammon_confirmation_status
      else 'awaiting'::public.backgammon_confirmation_status
    end,
    case when p.auth_user_id = new.recorded_by then now() else null end
  from public.players p
  where p.id in (new.player_1_id, new.player_2_id)
    and p.auth_user_id is not null;

  perform public.refresh_backgammon_game_status(new.id);
  return new;
end;
$$;

create trigger backgammon_games_create_confirmation_rows
after insert on public.backgammon_games
for each row execute function public.create_backgammon_confirmation_rows();

create or replace function public.respond_to_backgammon_confirmation(
  target_game_id uuid,
  response text
)
returns public.backgammon_game_status
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_player_id uuid;
  v_response public.backgammon_confirmation_status;
begin
  if v_user_id is null then raise exception 'Authentication required'; end if;
  if response not in ('confirm', 'dispute') then
    raise exception 'Response must be confirm or dispute';
  end if;

  select p.id into v_player_id
  from public.players p
  join public.backgammon_game_confirmations c on c.player_id = p.id
  where c.game_id = target_game_id
    and p.auth_user_id = v_user_id;

  if v_player_id is null then
    raise exception 'You are not a registered participant in this game';
  end if;

  v_response := case response
    when 'confirm' then 'confirmed'::public.backgammon_confirmation_status
    else 'disputed'::public.backgammon_confirmation_status
  end;

  update public.backgammon_game_confirmations c
  set status = v_response, responded_at = now()
  where c.game_id = target_game_id
    and c.player_id = v_player_id;

  return public.refresh_backgammon_game_status(target_game_id);
end;
$$;

create or replace function public.resolve_backgammon_dispute(
  target_game_id uuid,
  resolution text
)
returns public.backgammon_game_status
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_group_id uuid;
  v_status public.backgammon_game_status;
begin
  if v_user_id is null then raise exception 'Authentication required'; end if;
  if resolution not in ('confirm', 'void') then
    raise exception 'Resolution must be confirm or void';
  end if;

  select g.group_id, g.status into v_group_id, v_status
  from public.backgammon_games g
  where g.id = target_game_id
  for update;

  if v_group_id is null then raise exception 'Game not found'; end if;
  if not public.is_group_admin(v_group_id) then
    raise exception 'Group administrator permission required';
  end if;
  if v_status <> 'disputed' then
    raise exception 'Only disputed games can be resolved';
  end if;

  if resolution = 'void' then
    update public.backgammon_games g
    set status = 'void', voided_at = now(), voided_by = v_user_id, updated_at = now()
    where g.id = target_game_id;
    return 'void';
  end if;

  update public.backgammon_game_confirmations c
  set status = 'confirmed', responded_at = coalesce(c.responded_at, now())
  where c.game_id = target_game_id;

  update public.backgammon_games g
  set status = 'confirmed', voided_at = null, voided_by = null, updated_at = now()
  where g.id = target_game_id;

  return 'confirmed';
end;
$$;

alter table public.backgammon_game_confirmations enable row level security;

create policy backgammon_confirmations_select_group_members
on public.backgammon_game_confirmations for select to authenticated
using (
  exists (
    select 1
    from public.backgammon_games g
    where g.id = backgammon_game_confirmations.game_id
      and (public.is_active_group_member(g.group_id) or public.is_global_admin())
  )
);

revoke all on public.backgammon_game_confirmations from anon, authenticated;
grant select on public.backgammon_game_confirmations to authenticated;
grant select, insert, update, delete on public.backgammon_game_confirmations to service_role;

revoke all on function public.refresh_backgammon_game_status(uuid) from public, anon, authenticated;
revoke all on function public.respond_to_backgammon_confirmation(uuid, text) from public, anon;
revoke all on function public.resolve_backgammon_dispute(uuid, text) from public, anon;

grant execute on function public.refresh_backgammon_game_status(uuid) to service_role;
grant execute on function public.respond_to_backgammon_confirmation(uuid, text) to authenticated;
grant execute on function public.resolve_backgammon_dispute(uuid, text) to authenticated;

commit;

select jsonb_pretty(jsonb_build_object(
  'table_exists', to_regclass('public.backgammon_game_confirmations') is not null,
  'rls_enabled', (
    select c.relrowsecurity
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public'
      and c.relname = 'backgammon_game_confirmations'
  ),
  'respond_authenticated', has_function_privilege(
    'authenticated', 'public.respond_to_backgammon_confirmation(uuid,text)', 'EXECUTE'
  ),
  'resolve_authenticated', has_function_privilege(
    'authenticated', 'public.resolve_backgammon_dispute(uuid,text)', 'EXECUTE'
  ),
  'anon_can_respond', has_function_privilege(
    'anon', 'public.respond_to_backgammon_confirmation(uuid,text)', 'EXECUTE'
  )
)) as backgammon_confirmation_installation;
