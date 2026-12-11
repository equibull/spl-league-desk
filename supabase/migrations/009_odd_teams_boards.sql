-- 009: odd number of teams, 4-player teams and league boards are season settings (user decisions, 12 Dec 2026).
--   * seasons.n_teams     any whole number 4 to 30 (008: even only). With an odd number of teams one team rests (a bye)
--                         in each round: it has no fixture row, scores nothing and sends no lineup. Rounds per leg: n for
--                         odd n, n - 1 for even n. League matches per team stay legs x (n - 1).
--   * seasons.team_size   even, 4 to 12 (008: 6 to 12). With 4 players the Joker, the 3 C/D option and substitutions are off:
--                         every league lineup is 2 A/B + 2 C/D. Replacements still work. Playoffs use 4 boards.
--   * seasons.league_boards  boards in a league match: 4 (default), or team_size - 2 when team_size is 8 or more (6, 8, 10).
--                         seasons.board_points has exactly league_boards values. Fixed once the season starts, like team_size.
--   * Lineup split with B = league_boards and h = B / 2: normal h A/B + h C/D; Joker (h+1) + (h-1), forcing (h-1) + (h+1) in the
--     next match; 3 C/D option (h-1) + (h+1) by choice, earning one (h+1) + (h-1) lineup later. Substitutions may cross the
--     pool groups when the lineup becomes h+1 A/B (Joker or earned lineup). For B = 4 this is the rule of 008.
--   * Default points. League: board k = B - 0.5 (k - 1). Playoffs: board k = team size - 0.5 (k - 1) for every size (6 players 6..3.5);
--     8 or more players n - 0.5 (k - 1). Changing team_size or league_boards in setup resets the points that were not changed.
-- Safe to run more than once.

-- ---- season settings

alter table seasons add column if not exists league_boards int not null default 4;
alter table seasons drop constraint if exists seasons_n_teams_check;
alter table seasons add constraint seasons_n_teams_check check (n_teams is null or n_teams between 4 and 30);
alter table seasons drop constraint if exists seasons_team_size_check;
alter table seasons add constraint seasons_team_size_check check (team_size between 4 and 12 and team_size % 2 = 0);
alter table seasons drop constraint if exists seasons_board_points_check;
alter table seasons drop constraint if exists seasons_league_boards_check;
alter table seasons add constraint seasons_league_boards_check check (
  (league_boards = 4 or (team_size >= 8 and league_boards = team_size - 2))
  and cardinality(board_points) = league_boards);

create or replace function default_league_points(p_boards int) returns numeric[]
language sql immutable set search_path = public as $$
  select array_agg((p_boards - 0.5 * (k - 1))::numeric order by k) from generate_series(1, p_boards) k;
$$;

create or replace function default_playoff_points(p_size int) returns numeric[]
language sql immutable set search_path = public as $$
  select default_league_points(p_size);
$$;

-- Rule of 12 Dec 2026: every team size uses board k = size - 0.5 (k - 1); 6 players = 6, 5.5, 5, 4.5, 4, 3.5.
alter table seasons alter column playoff_board_points set default '{6,5.5,5,4.5,4,3.5}';

-- New season: a team size or league boards other than the defaults, with the default points of the old size, gets the
-- default points of the new one. Setup change: the same for points that the update did not change. A team size that no longer
-- fits the league boards sets the league boards back to 4. Explicit points of the wrong length fail the checks.
create or replace function seasons_playoff_points() returns trigger
language plpgsql set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    if new.team_size <> 6 and new.playoff_board_points = '{6,5.5,5,4.5,4,3.5}'::numeric[] then
      new.playoff_board_points := default_playoff_points(new.team_size);
    end if;
    if new.league_boards <> 4 and new.board_points = '{4,3.5,3,2.5}'::numeric[] then
      new.board_points := default_league_points(new.league_boards);
    end if;
  else
    if new.team_size is distinct from old.team_size then
      if new.league_boards is not distinct from old.league_boards and new.league_boards <> 4
         and not (new.team_size >= 8 and new.league_boards = new.team_size - 2) then
        new.league_boards := 4;
      end if;
      if new.playoff_board_points is not distinct from old.playoff_board_points then
        new.playoff_board_points := default_playoff_points(new.team_size);
      end if;
    end if;
    if new.league_boards is distinct from old.league_boards and new.board_points is not distinct from old.board_points then
      new.board_points := default_league_points(new.league_boards);
    end if;
  end if;
  return new;
end $$;
drop trigger if exists seasons_playoff_points on seasons;
create trigger seasons_playoff_points before insert or update on seasons for each row execute function seasons_playoff_points();

create or replace function guard_season_shape() returns trigger
language plpgsql set search_path = public as $$
begin
  if old.status <> 'setup' and (new.n_teams is distinct from old.n_teams
      or new.team_size is distinct from old.team_size or new.legs is distinct from old.legs
      or new.league_boards is distinct from old.league_boards) then
    raise exception 'The number of teams, the players per team, the league boards and the league legs are fixed once the season starts.';
  end if;
  return new;
end $$;
drop trigger if exists guard_season_shape on seasons;
create trigger guard_season_shape before update of n_teams, team_size, legs, league_boards on seasons for each row execute function guard_season_shape();

-- ---- boards: league lineups have league_boards boards (4 to 10), playoff lineups team_size boards (4 to 12)

alter table lineups drop constraint if exists lineups_boards_check;
alter table lineups add constraint lineups_boards_check check (cardinality(boards) between 4 and 12);
alter table substitutions drop constraint if exists substitutions_board_check;
alter table substitutions add constraint substitutions_board_check check (board between 0 and 9);

-- ---- roster check: any number of teams from 4

create or replace function roster_error(p_season uuid) returns text
language plpgsql stable security definer set search_path = public as $$
declare
  s seasons;
  n int;
begin
  select * into s from seasons where id = p_season;
  select count(*) into n from teams where season_id = p_season;
  if n < 4 then return 'You need at least 4 teams.'; end if;
  if s.n_teams is not null and n <> s.n_teams then
    return format('This season has %s teams, but the roster has %s.', s.n_teams, n);
  end if;
  if exists (select 1 from teams t where t.season_id = p_season and (
      (select count(*) from season_players sp where sp.team_id = t.id) <> s.team_size or
      (select count(*) from season_players sp where sp.team_id = t.id and sp.pot in ('A', 'B')) <> s.team_size / 2)) then
    return format('Each team needs exactly %s players: %s A/B and %s C/D.', s.team_size, s.team_size / 2, s.team_size / 2);
  end if;
  return null;
end $$;

-- ---- lineup sequence: h = league_boards / 2; byes carry what is owed; no Joker or 3 C/D option with 4 players

create or replace function lineup_sequence_error(p_team uuid) returns text
language plpgsql stable security definer set search_path = public as $$
declare
  s seasons;
  n int;
  m int;
  h int;
  ord int;
  rec record;
  ab int;
  jk int := 0;
  cd int := 0;
  credit int := 0;
  forced boolean := false;
begin
  select se.* into s from seasons se join teams t on t.season_id = se.id where t.id = p_team;
  select count(*) into n from teams where season_id = s.id;
  m := s.legs * (n - 1);           -- league matches per team
  h := s.league_boards / 2;
  for rec in select f.round, l.boards from lineups l join fixtures f on f.id = l.fixture_id
             where l.team_id = p_team and f.round between 0 and 99 order by f.round loop
    select count(*) into ab from season_players
      where season_id = s.id and pot in ('A', 'B') and person_id = any (rec.boards);
    if s.team_size = 4 then
      if ab <> h then
        return format('Round %s: a 4-player team fields all 4 players: 2 A/B + 2 C/D. This season has no Joker and no 3 C/D option.', rec.round + 1);
      end if;
      continue;
    end if;
    -- 0-based number of this match among the team's league matches (a round with a bye is not a match)
    select count(*) into ord from fixtures x
      where x.season_id = s.id and x.round between 0 and rec.round - 1 and p_team in (x.home_team, x.away_team);
    if forced then
      if ab <> h - 1 then
        return format('Round %s: the Joker was used in the previous match, so this lineup must be %s A/B + %s C/D.', rec.round + 1, h - 1, h + 1);
      end if;
      forced := false;
    elsif ab = h then
      null;
    elsif ab = h - 1 then
      if cd >= s.cd_swaps then return format('Round %s: the 3 C/D option is used up, so field %s A/B players.', rec.round + 1, h); end if;
      cd := cd + 1;
      credit := credit + 1;
    elsif ab = h + 1 then
      if credit > 0 then
        credit := credit - 1;
      else
        if jk >= s.jokers then return format('Round %s: no Joker left, so at most %s A/B players.', rec.round + 1, h); end if;
        if ord > m - 2 then
          if n % 2 = 0 then
            return format('Round %s: the Joker must be used by round %s (second-last).', rec.round + 1, m - 1);
          end if;
          return format('Round %s: the Joker must be used by match %s of %s (the team''s second-last match).', rec.round + 1, m - 1, m);
        end if;
        jk := jk + 1;
        forced := true;
      end if;
    else
      return format('Round %s: a lineup needs %s A/B + %s C/D players, unless the Joker or the 3 C/D option applies.', rec.round + 1, h, h);
    end if;
  end loop;
  return null;
end $$;

-- ---- league lineups: league_boards boards. Playoff lineups: team_size boards.

create or replace function submit_lineup(p_fixture uuid, p_team uuid, p_boards uuid[]) returns void
language plpgsql security definer set search_path = public as $$
declare
  f fixtures;
  admin boolean;
  mock boolean;
  po boolean;
  nb int;
  err text;
  pl uuid;
begin
  select * into f from fixtures where id = p_fixture;
  if not found then raise exception 'Match not found.'; end if;
  admin := is_host(f.season_id);
  mock := f.round < 0;
  po := f.round >= 100;
  nb := case when po then (select team_size from seasons where id = f.season_id)
             else (select league_boards from seasons where id = f.season_id) end;
  if p_team not in (f.home_team, f.away_team) then raise exception 'That team does not play this match.'; end if;
  if not (admin or is_captain(p_team)) then raise exception 'Only the team captain or a host can submit this lineup.'; end if;
  if not admin and not season_open_for(p_fixture) then raise exception 'The season is not being played.'; end if;
  if cardinality(p_boards) <> nb then raise exception 'Pick a player for all % boards.', nb; end if;
  if mock then
    if (select count(y) from unnest(p_boards) y) = 0 then raise exception 'Pick at least one player.'; end if;
  elsif array_position(p_boards, null) is not null then
    raise exception 'Pick a player for all % boards.', nb;
  end if;
  if (select count(distinct y) from unnest(p_boards) y) <> (select count(y) from unnest(p_boards) y) then
    raise exception 'The same player is on two boards.';
  end if;
  foreach pl in array p_boards loop
    continue when pl is null;
    if not exists (select 1 from season_players sp where sp.season_id = f.season_id and sp.person_id = pl and sp.team_id = p_team) then
      raise exception 'A player on this lineup is not on the team.';
    end if;
    if not plays_in(f.season_id, p_team, pl, f.round) then
      raise exception '% does not play for the team in this round (left the team, or a replacement from a later round).',
        (select name from people where id = pl);
    end if;
  end loop;
  -- After the deadline a captain may still send a missing lineup, but not change one: that is a substitution
  -- (league) or a Destiny Swap (playoffs).
  if not admin and lineup_revealed(p_fixture)
     and exists (select 1 from lineups where fixture_id = p_fixture and team_id = p_team) then
    raise exception 'The lineup deadline has passed. Use a % instead.', case when po then 'Destiny Swap' else 'substitution' end;
  end if;
  insert into lineups (fixture_id, team_id, boards, submitted_by, late)
  values (p_fixture, p_team, p_boards, my_person_id(), lineup_revealed(p_fixture) and not mock and not po)
  on conflict (fixture_id, team_id) do update
    set boards = excluded.boards, submitted_at = now(), submitted_by = excluded.submitted_by;
  if not admin and not mock and not po then
    err := lineup_sequence_error(p_team);
    if err is not null then raise exception '%', err; end if;
  end if;
end $$;

create or replace function make_substitution(p_fixture uuid, p_team uuid, p_board int, p_in uuid) returns void
language plpgsql security definer set search_path = public as $$
declare
  f fixtures;
  s seasons;
  l lineups;
  mock boolean;
  admin boolean;
  v_out uuid;
  pot_out char(1);
  pot_in char(1);
  ab int;
  err text;
begin
  select * into f from fixtures where id = p_fixture;
  if not found then raise exception 'Match not found.'; end if;
  select * into s from seasons where id = f.season_id;
  if f.round >= 100 then raise exception 'All % players play in a playoff match. Use a Destiny Swap to change boards.', s.team_size; end if;
  if s.team_size = 4 then raise exception 'Substitutions are not used in 4-player seasons: every lineup is 2 A/B + 2 C/D.'; end if;
  mock := f.round < 0;
  admin := is_host(f.season_id);
  if not (admin or is_captain(p_team)) then raise exception 'Only the team captain or a host can substitute.'; end if;
  if not admin and not season_open_for(p_fixture) then raise exception 'The season is not being played.'; end if;
  if not admin and not lineup_revealed(p_fixture) then raise exception 'Before the deadline, change the lineup itself. Substitutions start at 23:30 on the deadline day.'; end if;
  if not exists (select 1 from lineups where fixture_id = p_fixture and team_id = p_team) then raise exception 'There is no lineup to change.'; end if;
  if p_board not between 0 and s.league_boards - 1 then raise exception 'Pick a board.'; end if;
  select * into l from lineups where fixture_id = p_fixture and team_id = p_team;
  if not mock and (select count(*) from substitutions x join fixtures fx on fx.id = x.fixture_id
                   where x.team_id = p_team and fx.round between 0 and 99) >= s.subs then
    raise exception 'No substitutions left in the league phase.';
  end if;
  select pot into pot_in from season_players where season_id = f.season_id and person_id = p_in and team_id = p_team;
  if pot_in is null then raise exception 'The replacement is not on the team.'; end if;
  if not plays_in(f.season_id, p_team, p_in, f.round) then raise exception 'That player does not play for the team in this round.'; end if;
  if p_in = any (l.boards) then raise exception 'That player is already in the lineup.'; end if;
  v_out := l.boards[p_board + 1];
  if not mock then
    select pot into pot_out from season_players where season_id = f.season_id and person_id = v_out;
    if (pot_out in ('A', 'B')) <> (pot_in in ('A', 'B')) then
      select count(*) into ab from season_players
        where season_id = f.season_id and pot in ('A', 'B')
          and person_id = any (array_replace(l.boards, v_out, p_in));
      if ab <> s.league_boards / 2 + 1 then
        raise exception 'A substitute must come from the same pool group (A/B or C/D) unless the Joker or an earned % A/B option is used.', s.league_boards / 2 + 1;
      end if;
    end if;
  end if;
  update lineups set boards[p_board + 1] = p_in where fixture_id = p_fixture and team_id = p_team;
  if not admin and not mock then
    err := lineup_sequence_error(p_team);
    if err is not null then raise exception '%', err; end if;
  end if;
  insert into substitutions (fixture_id, team_id, board, out_person, in_person, created_by)
  values (p_fixture, p_team, p_board, v_out, p_in, my_person_id());
  delete from slots where fixture_id = p_fixture and board = p_board
    and side = case when p_team = f.home_team then 'h' else 'a' end;
end $$;

create or replace function report_result(p_fixture uuid, p_board int, p_outcome text, p_url text default null) returns void
language plpgsql security definer set search_path = public as $$
declare
  f fixtures;
  me uuid := my_person_id();
  admin boolean;
begin
  select * into f from fixtures where id = p_fixture;
  if not found then raise exception 'Match not found.'; end if;
  admin := is_host(f.season_id);
  if p_board < 0 or p_board > (case when f.round >= 100 then (select team_size from seasons where id = f.season_id)
                                    else (select league_boards from seasons where id = f.season_id) end) - 1 then
    raise exception 'Pick a board.';
  end if;
  if not admin and not season_open_for(p_fixture) then raise exception 'The season is not being played.'; end if;
  if (select count(*) from lineups where fixture_id = p_fixture) <> 2 then raise exception 'Both lineups must be in first.'; end if;
  if exists (select 1 from lineups where fixture_id = p_fixture and boards[p_board + 1] is null) then
    raise exception 'There is no game on this board.';
  end if;
  if not admin and now() >= coalesce(results_close_at(p_fixture), 'infinity') then
    raise exception 'Results closed at 23:00 on the second playing day. Ask a host to record this result.';
  end if;
  if not (admin or is_captain(f.home_team) or is_captain(f.away_team)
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

-- Upcoming 6-player seasons that still hold the old playoff default get the new one. Started seasons keep their points.
update seasons set playoff_board_points = default_playoff_points(6)
  where status = 'setup' and team_size = 6 and playoff_board_points = '{4,3.5,3,2.5,2,2}'::numeric[];
