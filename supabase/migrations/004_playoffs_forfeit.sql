-- ---------------------------------------------------------------- playoffs and decisions of 11 Dec 2026
-- Safe to run more than once. Already part of schema.sql for new projects.
--
-- Forfeit: a team that never sends its lineup forfeits the match once a host confirms it.
--   fixtures.forfeit = the side that forfeits: 'h', 'a' or 'both'. Only hosts write fixtures.
--   The app scores it (js/rules.js forfeit()): the opponent wins every board; 'both' = a loss for both.
-- Cross-group substitution with an earned 3 A/B option: make_substitution() already allows it
--   (the lineup becomes 3 A/B + 1 C/D). The app now agrees.
--
-- Playoffs:
--   * Played after every league round is closed and both team battles have a place for every team.
--   * Format and number of teams per season: seasons.playoff_format, seasons.playoff_teams (set by the host).
--   * Playoff stage k = round 100 + k. League rounds are 0 to 99, mock rounds below 0.
--   * All 6 players of a team play: lineups of 6 boards, board points seasons.playoff_board_points.
--   * No substitutions. A Destiny Swap swaps the boards of two own players within 2 hours after the
--     lineups are shown; seasons.destiny_swaps per team per season.
--   * A level match goes to tiebreak games (table tiebreaks): the player with the fewest league games plays;
--     after a drawn tiebreak game the next fewest. When players share the fewest, the captain picks one.

-- ---- forfeit confirmed by a host

alter table fixtures add column if not exists forfeit text check (forfeit in ('h', 'a', 'both'));

-- ---- seasons: playoff settings

alter table seasons add column if not exists playoff_format text not null default 'page';
alter table seasons add column if not exists playoff_teams int not null default 4;
alter table seasons add column if not exists destiny_swaps int not null default 2;
alter table seasons add column if not exists playoff_board_points numeric[] not null default '{4,3.5,3,2.5,2,2}';
alter table seasons drop constraint if exists seasons_playoff_check;
alter table seasons add constraint seasons_playoff_check check (
  playoff_format in ('none', 'knockout', 'stepladder', 'page')
  and destiny_swaps between 0 and 5
  and cardinality(playoff_board_points) = 6
  and case playoff_format when 'none' then true when 'knockout' then playoff_teams in (2, 4, 8)
       when 'stepladder' then playoff_teams between 2 and 8 else playoff_teams = 4 end);

-- ---- 6 boards in playoff matches

alter table lineups drop constraint if exists lineups_boards_check;
alter table lineups add constraint lineups_boards_check check (cardinality(boards) in (4, 6));
alter table substitutions drop constraint if exists substitutions_board_check;
alter table substitutions add constraint substitutions_board_check check (board between 0 and 3);
alter table slots drop constraint if exists slots_board_check;
alter table slots add constraint slots_board_check check (board between 0 and 5);
alter table results drop constraint if exists results_board_check;
alter table results add constraint results_board_check check (board between 0 and 5);

create or replace function is_playoff(p_fixture uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select round >= 100 from fixtures where id = p_fixture), false);
$$;

-- ---- tiebreak games and Destiny Swaps

create table if not exists tiebreaks (
  fixture_id uuid not null references fixtures on delete cascade,
  game int not null check (game between 0 and 5),     -- 0 = first tiebreak game
  home_person uuid references people,
  away_person uuid references people,
  outcome char(1) check (outcome in ('H', 'D', 'A')),
  reported_at timestamptz,
  primary key (fixture_id, game)
);

create table if not exists destiny_swaps (
  id bigint generated always as identity primary key,
  fixture_id uuid not null references fixtures on delete cascade,
  team_id uuid not null references teams on delete cascade,
  board_a int not null check (board_a between 0 and 5),
  board_b int not null check (board_b between 0 and 5),
  created_at timestamptz not null default now(),
  created_by uuid references people
);

alter table tiebreaks enable row level security;
alter table destiny_swaps enable row level security;
drop policy if exists admin_all on tiebreaks;
create policy admin_all on tiebreaks for all to authenticated using (is_admin()) with check (is_admin());
drop policy if exists public_read on tiebreaks;
create policy public_read on tiebreaks for select using (true);
drop policy if exists admin_all on destiny_swaps;
create policy admin_all on destiny_swaps for all to authenticated using (is_admin()) with check (is_admin());
drop policy if exists visible_read on destiny_swaps;
create policy visible_read on destiny_swaps for select using (lineup_visible(fixture_id, team_id));
drop trigger if exists lock_tiebreaks on tiebreaks;
create trigger lock_tiebreaks before insert or update or delete on tiebreaks for each row execute function guard_locked();
drop trigger if exists lock_destiny_swaps on destiny_swaps;
create trigger lock_destiny_swaps before insert or update or delete on destiny_swaps for each row execute function guard_locked();

-- The time each lineup was sent: the Destiny Swap window starts when both lineups are shown.
drop function if exists submitted_lineups(uuid);
create function submitted_lineups(p_season uuid)
returns table (fixture_id uuid, team_id uuid, late boolean, submitted_at timestamptz)
language sql stable security definer set search_path = public as $$
  select l.fixture_id, l.team_id, l.late, l.submitted_at from lineups l join fixtures f on f.id = l.fixture_id where f.season_id = p_season;
$$;
grant execute on function submitted_lineups(uuid) to anon, authenticated;

-- ---- league functions: league rounds are 0 to 99

create or replace function lineup_sequence_error(p_team uuid) returns text
language plpgsql stable security definer set search_path = public as $$
declare
  s seasons;
  n int;
  rec record;
  ab int;
  jk int := 0;
  cd int := 0;
  credit int := 0;
  forced boolean := false;
begin
  select se.* into s from seasons se join teams t on t.season_id = se.id where t.id = p_team;
  select count(*) into n from teams where season_id = s.id;
  for rec in select f.round, l.boards from lineups l join fixtures f on f.id = l.fixture_id
             where l.team_id = p_team and f.round between 0 and 99 order by f.round loop
    select count(*) into ab from season_players
      where season_id = s.id and pot in ('A', 'B') and person_id = any (rec.boards);
    if forced then
      if ab <> 1 then
        return format('Round %s: the Joker was used in the previous match, so this lineup must be 1 A/B + 3 C/D.', rec.round + 1);
      end if;
      forced := false;
    elsif ab = 2 then
      null;
    elsif ab = 1 then
      if cd >= s.cd_swaps then return format('Round %s: the 3 C/D option is used up, so field 2 A/B players.', rec.round + 1); end if;
      cd := cd + 1;
      credit := credit + 1;
    elsif ab = 3 then
      if credit > 0 then
        credit := credit - 1;
      else
        if jk >= s.jokers then return format('Round %s: no Joker left, so at most 2 A/B players.', rec.round + 1); end if;
        if rec.round > n - 3 then
          return format('Round %s: the Joker must be used by round %s (second-last).', rec.round + 1, n - 2);
        end if;
        jk := jk + 1;
        forced := true;
      end if;
    else
      return format('Round %s: a lineup needs 2 A/B + 2 C/D players, unless the Joker or the 3 C/D option applies.', rec.round + 1);
    end if;
  end loop;
  return null;
end $$;

create or replace function start_season(p_season uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Only a host can start a season.'; end if;
  if (select status from seasons where id = p_season) <> 'setup' then raise exception 'Only a season in setup can be started.'; end if;
  if not exists (select 1 from fixtures where season_id = p_season and round between 0 and 99) then raise exception 'Generate the fixtures first.'; end if;
  if exists (select 1 from rounds where season_id = p_season and round between 0 and 99 and (day1 is null or day2 is null)) then
    raise exception 'Set both playing days of every round first.';
  end if;
  update seasons set status = 'completed' where status = 'active' and id <> p_season;
  update seasons set status = 'active' where id = p_season;
  update rounds set closed = true where season_id = p_season and round < 0;   -- mock rounds end when the league starts
end $$;

create or replace function submit_lineup(p_fixture uuid, p_team uuid, p_boards uuid[]) returns void
language plpgsql security definer set search_path = public as $$
declare
  f fixtures;
  admin boolean := is_admin();
  mock boolean;
  po boolean;
  nb int;
  err text;
begin
  select * into f from fixtures where id = p_fixture;
  if not found then raise exception 'Match not found.'; end if;
  mock := f.round < 0;
  po := f.round >= 100;
  nb := case when po then 6 else 4 end;
  if p_team not in (f.home_team, f.away_team) then raise exception 'That team does not play this match.'; end if;
  if not (admin or is_captain(p_team)) then raise exception 'Only the team captain or a host can submit this lineup.'; end if;
  if not admin and not season_open_for(p_fixture) then raise exception 'The season is not being played.'; end if;
  if cardinality(p_boards) <> nb then raise exception 'Pick a player for all % boards.', nb; end if;
  if mock then
    if (select count(x) from unnest(p_boards) x) = 0 then raise exception 'Pick at least one player.'; end if;
  elsif array_position(p_boards, null) is not null then
    raise exception 'Pick a player for all % boards.', nb;
  end if;
  if (select count(distinct x) from unnest(p_boards) x) <> (select count(x) from unnest(p_boards) x) then
    raise exception 'The same player is on two boards.';
  end if;
  if exists (select 1 from unnest(p_boards) x
             where x is not null and not exists (select 1 from season_players sp
                               where sp.season_id = f.season_id and sp.person_id = x and sp.team_id = p_team)) then
    raise exception 'A player on this lineup is not on the team.';
  end if;
  -- After the deadline a captain may still send a missing lineup, but not change one: that is a substitution
  -- (league) or a Destiny Swap (playoffs).
  if not admin and lineup_revealed(p_fixture)
     and exists (select 1 from lineups where fixture_id = p_fixture and team_id = p_team) then
    raise exception 'The lineup deadline has passed. Use a % instead.', case when po then 'Destiny Swap' else 'substitution' end;
  end if;
  -- The first send after the deadline marks a league lineup late. Mock and playoff lineups are never late
  -- (late penalties are league team points).
  insert into lineups (fixture_id, team_id, boards, submitted_by, late)
  values (p_fixture, p_team, p_boards, my_person_id(), lineup_revealed(p_fixture) and not mock and not po)
  on conflict (fixture_id, team_id) do update
    set boards = excluded.boards, submitted_at = now(), submitted_by = excluded.submitted_by;
  -- Joker and 3 C/D sequence over the league. Hosts may override it to correct mistakes.
  if not admin and not mock and not po then
    err := lineup_sequence_error(p_team);
    if err is not null then raise exception '%', err; end if;
  end if;
end $$;

-- Same as migration 003, plus: no substitutions in the playoffs; the limit counts league rounds only.
-- Cross-group is allowed when the lineup becomes 3 A/B + 1 C/D (a Joker or an earned 3 A/B option).
create or replace function make_substitution(p_fixture uuid, p_team uuid, p_board int, p_in uuid) returns void
language plpgsql security definer set search_path = public as $$
declare
  f fixtures;
  s seasons;
  l lineups;
  mock boolean;
  v_out uuid;
  pot_out char(1);
  pot_in char(1);
  ab int;
  err text;
begin
  select * into f from fixtures where id = p_fixture;
  if not found then raise exception 'Match not found.'; end if;
  if f.round >= 100 then raise exception 'All 6 players play in a playoff match. Use a Destiny Swap to change boards.'; end if;
  mock := f.round < 0;
  select * into s from seasons where id = f.season_id;
  if not (is_admin() or is_captain(p_team)) then raise exception 'Only the team captain or a host can substitute.'; end if;
  if not is_admin() and not season_open_for(p_fixture) then raise exception 'The season is not being played.'; end if;
  if not is_admin() and not lineup_revealed(p_fixture) then raise exception 'Before the deadline, change the lineup itself. Substitutions start at 23:30 on the deadline day.'; end if;
  if not exists (select 1 from lineups where fixture_id = p_fixture and team_id = p_team) then raise exception 'There is no lineup to change.'; end if;
  if p_board not between 0 and 3 then raise exception 'Pick a board.'; end if;
  select * into l from lineups where fixture_id = p_fixture and team_id = p_team;
  if not mock and (select count(*) from substitutions x join fixtures fx on fx.id = x.fixture_id
                   where x.team_id = p_team and fx.round between 0 and 99) >= s.subs then
    raise exception 'No substitutions left in the league phase.';
  end if;
  select pot into pot_in from season_players where season_id = f.season_id and person_id = p_in and team_id = p_team;
  if pot_in is null then raise exception 'The replacement is not on the team.'; end if;
  if p_in = any (l.boards) then raise exception 'That player is already in the lineup.'; end if;
  v_out := l.boards[p_board + 1];
  if not mock then
    select pot into pot_out from season_players where season_id = f.season_id and person_id = v_out;
    if (pot_out in ('A', 'B')) <> (pot_in in ('A', 'B')) then
      select count(*) into ab from season_players
        where season_id = f.season_id and pot in ('A', 'B')
          and person_id = any (array_replace(l.boards, v_out, p_in));
      if ab <> 3 then raise exception 'A substitute must come from the same pool group (A/B or C/D) unless the Joker or an earned 3 A/B option is used.'; end if;
    end if;
  end if;
  update lineups set boards[p_board + 1] = p_in where fixture_id = p_fixture and team_id = p_team;
  if not is_admin() and not mock then
    err := lineup_sequence_error(p_team);
    if err is not null then raise exception '%', err; end if;
  end if;
  insert into substitutions (fixture_id, team_id, board, out_person, in_person, created_by)
  values (p_fixture, p_team, p_board, v_out, p_in, my_person_id());
  delete from slots where fixture_id = p_fixture and board = p_board
    and side = case when p_team = f.home_team then 'h' else 'a' end;
end $$;

-- Boards 0 to 5 in playoff matches.
create or replace function report_result(p_fixture uuid, p_board int, p_outcome text, p_url text default null) returns void
language plpgsql security definer set search_path = public as $$
declare
  f fixtures;
  me uuid := my_person_id();
begin
  select * into f from fixtures where id = p_fixture;
  if not found then raise exception 'Match not found.'; end if;
  if p_board < 0 or p_board > (case when f.round >= 100 then 5 else 3 end) then raise exception 'Pick a board.'; end if;
  if not is_admin() and not season_open_for(p_fixture) then raise exception 'The season is not being played.'; end if;
  if (select count(*) from lineups where fixture_id = p_fixture) <> 2 then raise exception 'Both lineups must be in first.'; end if;
  if exists (select 1 from lineups where fixture_id = p_fixture and boards[p_board + 1] is null) then
    raise exception 'There is no game on this board.';
  end if;
  if not is_admin() and now() >= coalesce(results_close_at(p_fixture), 'infinity') then
    raise exception 'Results closed at 23:00 on the second playing day. Ask a host to record this result.';
  end if;
  if not (is_admin() or is_captain(f.home_team) or is_captain(f.away_team)
          or exists (select 1 from lineups where fixture_id = p_fixture and boards[p_board + 1] = me)) then
    raise exception 'Only the two players, their captains or a host can record this result.';
  end if;
  if coalesce(p_outcome, '') = '' then
    delete from results where fixture_id = p_fixture and board = p_board;
  else
    insert into results (fixture_id, board, outcome, game_url, reported_by, source)
    values (p_fixture, p_board, p_outcome, nullif(p_url, ''), me, 'app')
    on conflict (fixture_id, board) do update
      set outcome = excluded.outcome, game_url = coalesce(excluded.game_url, results.game_url),
          reported_by = excluded.reported_by, reported_at = now(), source = 'app', note = null;
  end if;
end $$;

-- ---- playoff functions

-- True when every league round is closed and both team battles have a place for every team.
create or replace function league_finished(p_season uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from rounds where season_id = p_season and round between 0 and 99)
     and not exists (select 1 from rounds where season_id = p_season and round between 0 and 99 and not closed)
     and (select count(*) from bonus where season_id = p_season and battle in (1, 2))
         = 2 * (select count(*) from teams where season_id = p_season);
$$;

-- Host adds one playoff match. Its stage round is created when it is new.
create or replace function add_playoff_match(p_season uuid, p_stage int, p_slot int, p_home uuid, p_away uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Only a host can add playoff matches.'; end if;
  if (select status from seasons where id = p_season) <> 'active' then raise exception 'Playoffs are played while the season is in progress.'; end if;
  if not league_finished(p_season) then
    raise exception 'Playoffs start after every league round is closed and both team-battle places are in for every team.';
  end if;
  if p_stage not between 0 and 50 or p_slot < 0 or p_home = p_away then raise exception 'Bad playoff match.'; end if;
  if exists (select 1 from fixtures where season_id = p_season and round = 100 + p_stage and slot = p_slot) then
    raise exception 'That playoff match already exists.';
  end if;
  insert into rounds (season_id, round) values (p_season, 100 + p_stage) on conflict do nothing;
  insert into fixtures (season_id, round, slot, home_team, away_team) values (p_season, 100 + p_stage, p_slot, p_home, p_away);
end $$;

-- Destiny Swap: swaps the boards of two players of the team, within 2 hours after the lineups are shown
-- (the later of the deadline and the second lineup). Hosts may use it at any time to correct mistakes.
create or replace function destiny_swap(p_fixture uuid, p_team uuid, p_a int, p_b int) returns void
language plpgsql security definer set search_path = public as $$
declare
  f fixtures;
  s seasons;
  start_at timestamptz;
begin
  select * into f from fixtures where id = p_fixture;
  if not found then raise exception 'Match not found.'; end if;
  if f.round < 100 then raise exception 'A Destiny Swap is for playoff matches only.'; end if;
  select * into s from seasons where id = f.season_id;
  if not (is_admin() or is_captain(p_team)) then raise exception 'Only the team captain or a host can use a Destiny Swap.'; end if;
  if p_team not in (f.home_team, f.away_team) then raise exception 'That team does not play this match.'; end if;
  if not is_admin() and not season_open_for(p_fixture) then raise exception 'The season is not being played.'; end if;
  if p_a = p_b or p_a not between 0 and 5 or p_b not between 0 and 5 then raise exception 'Pick two different boards.'; end if;
  if (select count(*) from destiny_swaps d join fixtures x on x.id = d.fixture_id
      where d.team_id = p_team and x.season_id = s.id) >= s.destiny_swaps then
    raise exception 'No Destiny Swaps left this season.';
  end if;
  if (select count(*) from lineups where fixture_id = p_fixture) <> 2 then raise exception 'Both lineups must be in and shown first.'; end if;
  select greatest(lineup_reveal_at(p_fixture), max(submitted_at)) into start_at from lineups where fixture_id = p_fixture;
  if not is_admin() then
    if start_at is null or now() < start_at then raise exception 'The lineups are not shown yet.'; end if;
    if now() >= start_at + interval '2 hours' then raise exception 'The 2 hours for a Destiny Swap have passed.'; end if;
  end if;
  update lineups set boards[p_a + 1] = boards[p_b + 1], boards[p_b + 1] = boards[p_a + 1]
    where fixture_id = p_fixture and team_id = p_team;
  insert into destiny_swaps (fixture_id, team_id, board_a, board_b, created_by) values (p_fixture, p_team, p_a, p_b, my_person_id());
  delete from slots where fixture_id = p_fixture and board in (p_a, p_b)
    and side = case when p_team = f.home_team then 'h' else 'a' end;
end $$;

-- League games of a player: league lineups (after substitutions) of the season that include the player.
create or replace function league_games(p_season uuid, p_person uuid) returns int
language sql stable security definer set search_path = public as $$
  select count(*)::int from lineups l join fixtures f on f.id = l.fixture_id
  where f.season_id = p_season and f.round between 0 and 99 and p_person = any (l.boards);
$$;

-- Board points of a playoff match: {home, away, number of boards with a result}.
create or replace function playoff_score(p_fixture uuid) returns numeric[]
language sql stable security definer set search_path = public as $$
  select array[coalesce(sum(case r.outcome when 'H' then s.playoff_board_points[r.board + 1]
                                          when 'D' then s.playoff_board_points[r.board + 1] / 2 else 0 end), 0),
               coalesce(sum(case r.outcome when 'A' then s.playoff_board_points[r.board + 1]
                                          when 'D' then s.playoff_board_points[r.board + 1] / 2 else 0 end), 0),
               count(r.board)]
  from fixtures f join seasons s on s.id = f.season_id left join results r on r.fixture_id = f.id
  where f.id = p_fixture;
$$;

-- Players of the team who may play tiebreak game p_game: not used in an earlier tiebreak game of the match,
-- with the fewest league games.
create or replace function tiebreak_candidates(p_fixture uuid, p_team uuid, p_game int) returns uuid[]
language sql stable security definer set search_path = public as $$
  with f as (select * from fixtures where id = p_fixture),
  used as (select case when p_team = f.home_team then t.home_person else t.away_person end as pid
           from tiebreaks t, f where t.fixture_id = p_fixture and t.game < p_game),
  c as (select sp.person_id, league_games(f.season_id, sp.person_id) as g from season_players sp, f
        where sp.team_id = p_team and sp.person_id not in (select pid from used where pid is not null))
  select coalesce(array_agg(person_id order by person_id), '{}') from c where g = (select min(g) from c);
$$;

-- A tiebreak game may be played: all 6 results in, board points level, all earlier tiebreak games drawn.
create or replace function tiebreak_open(p_fixture uuid, p_game int) returns boolean
language sql stable security definer set search_path = public as $$
  select (select round >= 100 from fixtures where id = p_fixture)
     and (playoff_score(p_fixture))[3] = 6 and (playoff_score(p_fixture))[1] = (playoff_score(p_fixture))[2]
     and (select count(*) from tiebreaks where fixture_id = p_fixture and game < p_game and outcome = 'D') = p_game;
$$;

create or replace function set_tiebreak_player(p_fixture uuid, p_team uuid, p_game int, p_person uuid) returns void
language plpgsql security definer set search_path = public as $$
declare
  f fixtures;
begin
  select * into f from fixtures where id = p_fixture;
  if not found then raise exception 'Match not found.'; end if;
  if not (is_admin() or is_captain(p_team)) then raise exception 'Only the team captain or a host can pick the tiebreak player.'; end if;
  if p_team not in (f.home_team, f.away_team) then raise exception 'That team does not play this match.'; end if;
  if not is_admin() and not season_open_for(p_fixture) then raise exception 'The season is not being played.'; end if;
  if not tiebreak_open(p_fixture, p_game) then raise exception 'A tiebreak game is played only when a playoff match ends level and every earlier tiebreak game is drawn.'; end if;
  if p_person is null or not p_person = any (tiebreak_candidates(p_fixture, p_team, p_game)) then
    raise exception 'That player is not one of the players with the fewest league games left.';
  end if;
  if exists (select 1 from tiebreaks where fixture_id = p_fixture and game = p_game and outcome is not null) then
    raise exception 'This tiebreak game has a result already.';
  end if;
  insert into tiebreaks (fixture_id, game) values (p_fixture, p_game) on conflict do nothing;
  if p_team = f.home_team then update tiebreaks set home_person = p_person where fixture_id = p_fixture and game = p_game;
  else update tiebreaks set away_person = p_person where fixture_id = p_fixture and game = p_game; end if;
end $$;

-- Records a tiebreak game. A side with only one candidate gets that player without a pick.
create or replace function report_tiebreak(p_fixture uuid, p_game int, p_outcome text) returns void
language plpgsql security definer set search_path = public as $$
declare
  f fixtures;
  t tiebreaks;
  c uuid[];
begin
  select * into f from fixtures where id = p_fixture;
  if not found then raise exception 'Match not found.'; end if;
  if not is_admin() and not season_open_for(p_fixture) then raise exception 'The season is not being played.'; end if;
  if not tiebreak_open(p_fixture, p_game) then raise exception 'A tiebreak game is played only when a playoff match ends level and every earlier tiebreak game is drawn.'; end if;
  if coalesce(p_outcome, '') not in ('', 'H', 'D', 'A') then raise exception 'Unknown result.'; end if;
  insert into tiebreaks (fixture_id, game) values (p_fixture, p_game) on conflict do nothing;
  select * into t from tiebreaks where fixture_id = p_fixture and game = p_game;
  if t.home_person is null then
    c := tiebreak_candidates(p_fixture, f.home_team, p_game);
    if cardinality(c) = 1 then t.home_person := c[1]; end if;
  end if;
  if t.away_person is null then
    c := tiebreak_candidates(p_fixture, f.away_team, p_game);
    if cardinality(c) = 1 then t.away_person := c[1]; end if;
  end if;
  update tiebreaks set home_person = t.home_person, away_person = t.away_person where fixture_id = p_fixture and game = p_game;
  if t.home_person is null or t.away_person is null then
    raise exception 'A captain must pick the tiebreak player first: two or more players share the fewest league games.';
  end if;
  if not (is_admin() or is_captain(f.home_team) or is_captain(f.away_team) or my_person_id() in (t.home_person, t.away_person)) then
    raise exception 'Only the two players, their captains or a host can record this result.';
  end if;
  update tiebreaks set outcome = nullif(p_outcome, ''), reported_at = now() where fixture_id = p_fixture and game = p_game;
end $$;

grant execute on function is_playoff, league_finished, add_playoff_match, destiny_swap, league_games, playoff_score,
  tiebreak_candidates, tiebreak_open, set_tiebreak_player, report_tiebreak to anon, authenticated;
