-- 008: number of teams, players per team and league legs are season settings (user decisions, 12 Dec 2026).
--   * seasons.n_teams    number of teams, even, 4 to 30. null = count the roster (older seasons).
--   * seasons.team_size  players per team, even, 6 to 12. Half come from pots A/B, half from C/D. Default 6.
--   * seasons.legs       1 = single round robin, 2 = double round robin (leg 2 repeats leg 1 with home and away swapped).
--   All three change only while the season is in setup (trigger guard_season_shape, like guard_board_min).
--   * League matches stay on 4 boards. Playoff matches have one board per player (team_size boards);
--     seasons.playoff_board_points has exactly team_size values.
--   * League matches per team: M = legs x (teams - 1). start_season() refuses a board minimum above floor(M / team_size).
-- Safe to run more than once.

-- ---- season settings

alter table seasons add column if not exists n_teams int;
alter table seasons add column if not exists team_size int not null default 6;
alter table seasons add column if not exists legs int not null default 1;
alter table seasons drop constraint if exists seasons_n_teams_check;
alter table seasons add constraint seasons_n_teams_check check (n_teams is null or (n_teams between 4 and 30 and n_teams % 2 = 0));
alter table seasons drop constraint if exists seasons_team_size_check;
alter table seasons add constraint seasons_team_size_check check (team_size between 6 and 12 and team_size % 2 = 0);
alter table seasons drop constraint if exists seasons_legs_check;
alter table seasons add constraint seasons_legs_check check (legs in (1, 2));

-- Playoff board points: 4,3.5,3,2.5,2,2 for 6 players, then 1.5,1.5,1,1,0.5,0.5 for larger teams.
create or replace function default_playoff_points(p_size int) returns numeric[]
language sql immutable set search_path = public as $$
  select (array[4, 3.5, 3, 2.5, 2, 2, 1.5, 1.5, 1, 1, 0.5, 0.5]::numeric[])[1:p_size];
$$;

alter table seasons drop constraint if exists seasons_playoff_check;
alter table seasons add constraint seasons_playoff_check check (
  playoff_format in ('none', 'knockout', 'stepladder', 'page')
  and destiny_swaps between 0 and 5
  and cardinality(playoff_board_points) = team_size
  and case playoff_format when 'none' then true when 'knockout' then playoff_teams in (2, 4, 8)
       when 'stepladder' then playoff_teams between 2 and 8 else playoff_teams = 4 end);

-- A new season with a larger team and no board points of its own gets the default points for that size.
-- Changing team_size without changing the points does the same. Explicit points of the wrong length fail the check.
create or replace function seasons_playoff_points() returns trigger
language plpgsql set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    if new.team_size <> 6 and new.playoff_board_points = '{4,3.5,3,2.5,2,2}'::numeric[] then
      new.playoff_board_points := default_playoff_points(new.team_size);
    end if;
  elsif new.team_size is distinct from old.team_size and new.playoff_board_points is not distinct from old.playoff_board_points then
    new.playoff_board_points := default_playoff_points(new.team_size);
  end if;
  return new;
end $$;
drop trigger if exists seasons_playoff_points on seasons;
create trigger seasons_playoff_points before insert or update on seasons for each row execute function seasons_playoff_points();

create or replace function guard_season_shape() returns trigger
language plpgsql set search_path = public as $$
begin
  if old.status <> 'setup' and (new.n_teams is distinct from old.n_teams
      or new.team_size is distinct from old.team_size or new.legs is distinct from old.legs) then
    raise exception 'The number of teams, the players per team and the league legs are fixed once the season starts.';
  end if;
  return new;
end $$;
drop trigger if exists guard_season_shape on seasons;
create trigger guard_season_shape before update of n_teams, team_size, legs on seasons for each row execute function guard_season_shape();

-- ---- boards: league lineups have 4 boards, playoff lineups team_size boards (6 to 12)

alter table lineups drop constraint if exists lineups_boards_check;
alter table lineups add constraint lineups_boards_check check (cardinality(boards) between 4 and 12);
alter table slots drop constraint if exists slots_board_check;
alter table slots add constraint slots_board_check check (board between 0 and 11);
alter table results drop constraint if exists results_board_check;
alter table results add constraint results_board_check check (board between 0 and 11);
alter table destiny_swaps drop constraint if exists destiny_swaps_board_a_check;
alter table destiny_swaps add constraint destiny_swaps_board_a_check check (board_a between 0 and 11);
alter table destiny_swaps drop constraint if exists destiny_swaps_board_b_check;
alter table destiny_swaps add constraint destiny_swaps_board_b_check check (board_b between 0 and 11);

-- ---- roster check, shared by import_roster() and start_season()

-- Returns the first problem of the season's roster, or null. Number of teams must equal n_teams when it is set;
-- each team has exactly team_size players, half from pots A/B.
create or replace function roster_error(p_season uuid) returns text
language plpgsql stable security definer set search_path = public as $$
declare
  s seasons;
  n int;
begin
  select * into s from seasons where id = p_season;
  select count(*) into n from teams where season_id = p_season;
  if n < 4 or n % 2 = 1 then return 'You need an even number of teams (4 or more).'; end if;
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

create or replace function import_roster(p_season uuid, p_rows jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare
  r record;
  pid uuid;
  tid uuid;
  e text;
begin
  if not is_host(p_season) then raise exception 'Only hosts can import a roster.'; end if;
  if (select status from seasons where id = p_season) <> 'setup' then
    raise exception 'The roster can only be replaced while the season is in setup.';
  end if;
  delete from replacements where season_id = p_season;
  delete from rounds where season_id = p_season;
  delete from fixtures where season_id = p_season;
  delete from teams where season_id = p_season;
  for r in select * from jsonb_to_recordset(p_rows)
           as x(team text, name text, lichess text, pot text, email text, captain boolean, telegram text) loop
    insert into people (name, lichess) values (trim(r.name), lower(trim(r.lichess)))
      on conflict (lichess) do update set name = excluded.name
      returning id into pid;
    if coalesce(trim(r.email), '') <> '' or coalesce(trim(r.telegram), '') <> '' then
      insert into person_contacts (person_id, email, telegram)
        values (pid, nullif(lower(trim(r.email)), ''), nullif(ltrim(trim(r.telegram), '@'), ''))
        on conflict (person_id) do update
          set email = coalesce(excluded.email, person_contacts.email),
              telegram = coalesce(excluded.telegram, person_contacts.telegram);
    end if;
    insert into teams (season_id, name) values (p_season, trim(r.team)) on conflict (season_id, name) do nothing;
    select id into tid from teams where season_id = p_season and name = trim(r.team);
    insert into season_players (season_id, person_id, team_id, pot) values (p_season, pid, tid, upper(r.pot));
    if coalesce(r.captain, false) then update teams set captain_id = pid where id = tid; end if;
  end loop;
  e := roster_error(p_season);
  if e is not null then raise exception '%', e; end if;
end $$;

-- ---- start_season: the roster fits the season, and the board minimum is possible

create or replace function start_season(p_season uuid) returns void
language plpgsql security definer set search_path = public as $$
declare
  s seasons;
  n int;
  m int;
  e text;
begin
  if not is_host(p_season) then raise exception 'Only a host of this season can start it.'; end if;
  select * into s from seasons where id = p_season;
  if s.status <> 'setup' then raise exception 'Only a season in setup can be started.'; end if;
  if not exists (select 1 from fixtures where season_id = p_season and round between 0 and 99) then raise exception 'Generate the fixtures first.'; end if;
  if exists (select 1 from rounds where season_id = p_season and round between 0 and 99 and (day1 is null or day2 is null)) then
    raise exception 'Set both playing days of every round first.';
  end if;
  e := roster_error(p_season);
  if e is not null then raise exception '%', e; end if;
  select count(*) into n from teams where season_id = p_season;
  m := s.legs * (n - 1);   -- league matches per team
  if s.board_min * s.team_size > m then
    raise exception 'A minimum of % games per board is not possible: each team plays % league matches with % players. The highest possible minimum is %.',
      s.board_min, m, s.team_size, m / s.team_size;
  end if;
  perform set_config('spl.starting', 'on', true);
  update seasons set status = 'completed' where status = 'active' and id <> p_season;
  update seasons set status = 'active' where id = p_season;
  perform set_config('spl.starting', '', true);
  update rounds set closed = true where season_id = p_season and round < 0;   -- mock rounds end when the league starts
end $$;

-- ---- Joker deadline: second-last league round, M = legs x (teams - 1) rounds

create or replace function lineup_sequence_error(p_team uuid) returns text
language plpgsql stable security definer set search_path = public as $$
declare
  s seasons;
  m int;
  rec record;
  ab int;
  jk int := 0;
  cd int := 0;
  credit int := 0;
  forced boolean := false;
begin
  select se.* into s from seasons se join teams t on t.season_id = se.id where t.id = p_team;
  select s.legs * (count(*) - 1) into m from teams where season_id = s.id;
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
        if rec.round > m - 2 then
          return format('Round %s: the Joker must be used by round %s (second-last).', rec.round + 1, m - 1);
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

-- ---- playoff matches: one board per player (team_size)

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
  nb := case when po then (select team_size from seasons where id = f.season_id) else 4 end;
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
  mock := f.round < 0;
  admin := is_host(f.season_id);
  if not (admin or is_captain(p_team)) then raise exception 'Only the team captain or a host can substitute.'; end if;
  if not admin and not season_open_for(p_fixture) then raise exception 'The season is not being played.'; end if;
  if not admin and not lineup_revealed(p_fixture) then raise exception 'Before the deadline, change the lineup itself. Substitutions start at 23:30 on the deadline day.'; end if;
  if not exists (select 1 from lineups where fixture_id = p_fixture and team_id = p_team) then raise exception 'There is no lineup to change.'; end if;
  if p_board not between 0 and 3 then raise exception 'Pick a board.'; end if;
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
      if ab <> 3 then raise exception 'A substitute must come from the same pool group (A/B or C/D) unless the Joker or an earned 3 A/B option is used.'; end if;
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
  if p_board < 0 or p_board > (case when f.round >= 100 then (select team_size from seasons where id = f.season_id) - 1 else 3 end) then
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

create or replace function destiny_swap(p_fixture uuid, p_team uuid, p_a int, p_b int) returns void
language plpgsql security definer set search_path = public as $$
declare
  f fixtures;
  s seasons;
  start_at timestamptz;
  admin boolean;
begin
  select * into f from fixtures where id = p_fixture;
  if not found then raise exception 'Match not found.'; end if;
  if f.round < 100 then raise exception 'A Destiny Swap is for playoff matches only.'; end if;
  admin := is_host(f.season_id);
  select * into s from seasons where id = f.season_id;
  if not (admin or is_captain(p_team)) then raise exception 'Only the team captain or a host can use a Destiny Swap.'; end if;
  if p_team not in (f.home_team, f.away_team) then raise exception 'That team does not play this match.'; end if;
  if not admin and not season_open_for(p_fixture) then raise exception 'The season is not being played.'; end if;
  if p_a = p_b or p_a not between 0 and s.team_size - 1 or p_b not between 0 and s.team_size - 1 then raise exception 'Pick two different boards.'; end if;
  if (select count(*) from destiny_swaps d join fixtures x on x.id = d.fixture_id
      where d.team_id = p_team and x.season_id = s.id) >= s.destiny_swaps then
    raise exception 'No Destiny Swaps left this season.';
  end if;
  if (select count(*) from lineups where fixture_id = p_fixture) <> 2 then raise exception 'Both lineups must be in and shown first.'; end if;
  select greatest(lineup_reveal_at(p_fixture), max(submitted_at)) into start_at from lineups where fixture_id = p_fixture;
  if not admin then
    if start_at is null or now() < start_at then raise exception 'The lineups are not shown yet.'; end if;
    if now() >= start_at + interval '2 hours' then raise exception 'The 2 hours for a Destiny Swap have passed.'; end if;
  end if;
  update lineups set boards[p_a + 1] = boards[p_b + 1], boards[p_b + 1] = boards[p_a + 1]
    where fixture_id = p_fixture and team_id = p_team;
  insert into destiny_swaps (fixture_id, team_id, board_a, board_b, created_by) values (p_fixture, p_team, p_a, p_b, my_person_id());
  delete from slots where fixture_id = p_fixture and board in (p_a, p_b)
    and side = case when p_team = f.home_team then 'h' else 'a' end;
end $$;

-- A tiebreak game may be played: all team_size results in, board points level, all earlier tiebreak games drawn.
create or replace function tiebreak_open(p_fixture uuid, p_game int) returns boolean
language sql stable security definer set search_path = public as $$
  select (select round >= 100 from fixtures where id = p_fixture)
     and (playoff_score(p_fixture))[3] = (select s.team_size from fixtures f join seasons s on s.id = f.season_id where f.id = p_fixture)
     and (playoff_score(p_fixture))[1] = (playoff_score(p_fixture))[2]
     and (select count(*) from tiebreaks where fixture_id = p_fixture and game < p_game and outcome = 'D') = p_game;
$$;

-- Tiebreak games: a team can field up to team_size players in a tiebreak, so allow up to 12 games.
alter table tiebreaks drop constraint if exists tiebreaks_game_check;
alter table tiebreaks add constraint tiebreaks_game_check check (game between 0 and 11);
