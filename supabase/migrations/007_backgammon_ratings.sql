-- NoJoble Games Development
-- Migration 007: simple Backgammon ratings and seeding
-- DEVELOPMENT PROJECT ONLY
--
-- Confirmed win:  +10
-- Confirmed loss: -10
-- Pending, disputed and void games do not count.

begin;

create table public.backgammon_player_ratings (
  group_id uuid not null references public.groups(id) on delete cascade,
  player_id uuid not null references public.players(id) on delete cascade,
  rating integer not null default 1000,
  rated_games integer not null default 0,
  wins integer not null default 0,
  losses integer not null default 0,
  updated_at timestamptz not null default now(),
  primary key (group_id, player_id),
  constraint backgammon_rating_games_nonnegative check (rated_games >= 0),
  constraint backgammon_rating_wins_nonnegative check (wins >= 0),
  constraint backgammon_rating_losses_nonnegative check (losses >= 0),
  constraint backgammon_rating_totals_match check (rated_games = wins + losses)
);

create table public.backgammon_rating_movements (
  game_id uuid not null references public.backgammon_games(id) on delete cascade,
  player_id uuid not null references public.players(id) on delete cascade,
  group_id uuid not null references public.groups(id) on delete cascade,
  rating_before integer not null,
  rating_change integer not null,
  rating_after integer not null,
  created_at timestamptz not null default now(),
  primary key (game_id, player_id),
  constraint backgammon_rating_change_valid check (rating_change in (-10, 10)),
  constraint backgammon_rating_math_valid check (
    rating_after = rating_before + rating_change
  )
);

create index backgammon_ratings_group_rating_idx
  on public.backgammon_player_ratings(group_id, rating desc);
create index backgammon_rating_movements_player_idx
  on public.backgammon_rating_movements(player_id, created_at desc);

-- Internal rebuild. It replays confirmed games in chronological order so
-- changing, disputing or voiding an older result remains deterministic.
create or replace function public.rebuild_backgammon_group_ratings(
  target_group_id uuid
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_game record;
  v_loser_id uuid;
  v_winner_before integer;
  v_loser_before integer;
begin
  if target_group_id is null then return; end if;

  delete from public.backgammon_rating_movements m
  where m.group_id = target_group_id;

  delete from public.backgammon_player_ratings r
  where r.group_id = target_group_id;

  insert into public.backgammon_player_ratings (
    group_id, player_id, rating, rated_games, wins, losses
  )
  select p.group_id, p.id, 1000, 0, 0, 0
  from public.players p
  where p.group_id = target_group_id;

  for v_game in
    select
      g.id,
      g.group_id,
      g.player_1_id,
      g.player_2_id,
      g.winner_id,
      g.played_at,
      g.game_number
    from public.backgammon_games g
    where g.group_id = target_group_id
      and g.status = 'confirmed'
    order by g.played_at, g.game_number, g.id
  loop
    v_loser_id := case
      when v_game.winner_id = v_game.player_1_id then v_game.player_2_id
      else v_game.player_1_id
    end;

    select r.rating into v_winner_before
    from public.backgammon_player_ratings r
    where r.group_id = target_group_id
      and r.player_id = v_game.winner_id;

    select r.rating into v_loser_before
    from public.backgammon_player_ratings r
    where r.group_id = target_group_id
      and r.player_id = v_loser_id;

    if v_winner_before is null or v_loser_before is null then
      raise exception 'A confirmed Backgammon game refers to a player without a rating row';
    end if;

    insert into public.backgammon_rating_movements (
      game_id, player_id, group_id,
      rating_before, rating_change, rating_after,
      created_at
    ) values
      (
        v_game.id, v_game.winner_id, target_group_id,
        v_winner_before, 10, v_winner_before + 10,
        v_game.played_at
      ),
      (
        v_game.id, v_loser_id, target_group_id,
        v_loser_before, -10, v_loser_before - 10,
        v_game.played_at
      );

    update public.backgammon_player_ratings r
    set rating = v_winner_before + 10,
        rated_games = rated_games + 1,
        wins = wins + 1,
        updated_at = now()
    where r.group_id = target_group_id
      and r.player_id = v_game.winner_id;

    update public.backgammon_player_ratings r
    set rating = v_loser_before - 10,
        rated_games = rated_games + 1,
        losses = losses + 1,
        updated_at = now()
    where r.group_id = target_group_id
      and r.player_id = v_loser_id;
  end loop;
end;
$$;

create or replace function public.refresh_backgammon_ratings_after_game_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'DELETE' then
    perform public.rebuild_backgammon_group_ratings(old.group_id);
    return old;
  end if;

  perform public.rebuild_backgammon_group_ratings(new.group_id);

  if tg_op = 'UPDATE' and old.group_id is distinct from new.group_id then
    perform public.rebuild_backgammon_group_ratings(old.group_id);
  end if;

  return new;
end;
$$;

create trigger backgammon_games_refresh_ratings
after insert or delete or update of
  status, winner_id, player_1_id, player_2_id, played_at, group_id
on public.backgammon_games
for each row execute function public.refresh_backgammon_ratings_after_game_change();

create or replace function public.add_backgammon_rating_for_new_player()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.backgammon_player_ratings (
    group_id, player_id, rating, rated_games, wins, losses
  ) values (
    new.group_id, new.id, 1000, 0, 0, 0
  ) on conflict (group_id, player_id) do nothing;

  return new;
end;
$$;

create trigger players_add_backgammon_rating
after insert on public.players
for each row execute function public.add_backgammon_rating_for_new_player();

-- Seed all existing sandbox players and replay any existing confirmed games.
insert into public.backgammon_player_ratings (
  group_id, player_id, rating, rated_games, wins, losses
)
select p.group_id, p.id, 1000, 0, 0, 0
from public.players p
on conflict (group_id, player_id) do nothing;

do $$
declare
  v_group record;
begin
  for v_group in select g.id from public.groups g loop
    perform public.rebuild_backgammon_group_ratings(v_group.id);
  end loop;
end;
$$;

-- A straightforward seeding view.
create or replace view public.backgammon_seedings
with (security_invoker = true)
as
select
  r.group_id,
  row_number() over (
    partition by r.group_id
    order by
      r.rating desc,
      r.wins desc,
      case when r.rated_games = 0 then 0::numeric
           else r.wins::numeric / r.rated_games end desc,
      p.display_name,
      p.id
  )::integer as seed,
  r.player_id,
  p.display_name,
  p.player_type,
  p.is_active,
  r.rating,
  r.rated_games,
  r.wins,
  r.losses
from public.backgammon_player_ratings r
join public.players p on p.id = r.player_id;

alter table public.backgammon_player_ratings enable row level security;
alter table public.backgammon_rating_movements enable row level security;

create policy backgammon_ratings_select_group_members
on public.backgammon_player_ratings for select to authenticated
using (public.is_active_group_member(group_id) or public.is_global_admin());

create policy backgammon_movements_select_group_members
on public.backgammon_rating_movements for select to authenticated
using (public.is_active_group_member(group_id) or public.is_global_admin());

revoke all on public.backgammon_player_ratings,
  public.backgammon_rating_movements from anon, authenticated;

grant select on public.backgammon_player_ratings,
  public.backgammon_rating_movements to authenticated;

grant select on public.backgammon_seedings to authenticated;

grant select, insert, update, delete on public.backgammon_player_ratings,
  public.backgammon_rating_movements to service_role;

-- Internal rebuild functions are not callable from the browser.
revoke all on function public.rebuild_backgammon_group_ratings(uuid)
  from public, anon, authenticated;
revoke all on function public.refresh_backgammon_ratings_after_game_change()
  from public, anon, authenticated;
revoke all on function public.add_backgammon_rating_for_new_player()
  from public, anon, authenticated;

grant execute on function public.rebuild_backgammon_group_ratings(uuid)
  to service_role;

commit;

-- Verification and current sandbox seedings
select
  s.group_id,
  s.seed,
  s.display_name,
  s.player_type,
  s.rating,
  s.rated_games,
  s.wins,
  s.losses
from public.backgammon_seedings s
order by s.group_id, s.seed;
