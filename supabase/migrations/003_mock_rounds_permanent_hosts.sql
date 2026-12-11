-- ---------------------------------------------------------------- mock rounds and permanent hosts (added 11 Dec 2026)
-- Safe to run more than once. Already part of schema.sql for new projects.
--
-- Mock rounds: practice rounds that the hosts organize before the league starts (normally 2).
--   * Stored as rounds with a negative number: mock round m (1-based) = round m - 101,
--     so Mock round 1 = -100 and Mock round 2 = -99. They sort before league round 0.
--   * Taking part is optional for teams and players. A mock lineup has 1 to 4 players, any pots.
--     An empty board (null) means no game on that board.
--   * Captains and players can use mock rounds while the season is upcoming ('setup') or in progress.
--   * Mock rounds do not count: no standings, board coverage, Joker or 3 C/D sequence,
--     late penalty, or substitution limit. Substitutions in a mock round may cross pool groups.
--   * The same deadline, reveal, results cutoff and round close apply, so the process can be rehearsed.
--   * start_season() closes all mock rounds of the season.
--
-- Permanent hosts: hosts.permanent = true. Nobody can remove them in the app.
--   Only the database owner (Supabase SQL Editor) can add, change or remove a permanent host.
--   Add one in the SQL Editor:
--     insert into hosts (email, permanent) values ('name@example.com', true)
--       on conflict (email) do update set permanent = true;
--   Remove one: update hosts set permanent = false where email = '...'; then delete it.

-- ---- mock rounds

alter table rounds drop constraint if exists rounds_round_check;
alter table rounds add constraint rounds_round_check check (round >= -100);
alter table fixtures drop constraint if exists fixtures_round_check;
alter table fixtures add constraint fixtures_round_check check (round >= -100);
alter table substitutions alter column out_person drop not null;   -- null = a mock substitution that fills an empty board

create or replace function is_mock(p_fixture uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select round < 0 from fixtures where id = p_fixture), false);
$$;

-- Captains and players may write while the season is in progress, and in mock rounds also while it is upcoming.
create or replace function season_open_for(p_fixture uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select s.status = 'active' or (f.round < 0 and s.status = 'setup')
  from fixtures f join seasons s on s.id = f.season_id where f.id = p_fixture;
$$;

-- League rounds only: mock rounds are not part of the Joker and 3 C/D sequence.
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
             where l.team_id = p_team and f.round >= 0 order by f.round loop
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
  if not exists (select 1 from fixtures where season_id = p_season and round >= 0) then raise exception 'Generate the fixtures first.'; end if;
  if exists (select 1 from rounds where season_id = p_season and round >= 0 and (day1 is null or day2 is null)) then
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
  err text;
begin
  select * into f from fixtures where id = p_fixture;
  if not found then raise exception 'Match not found.'; end if;
  mock := f.round < 0;
  if p_team not in (f.home_team, f.away_team) then raise exception 'That team does not play this match.'; end if;
  if not (admin or is_captain(p_team)) then raise exception 'Only the team captain or a host can submit this lineup.'; end if;
  if not admin and not season_open_for(p_fixture) then raise exception 'The season is not being played.'; end if;
  if cardinality(p_boards) <> 4 then raise exception 'Pick a player for all 4 boards.'; end if;
  if mock then
    if (select count(x) from unnest(p_boards) x) = 0 then raise exception 'Pick at least one player.'; end if;
  elsif array_position(p_boards, null) is not null then
    raise exception 'Pick a player for all 4 boards.';
  end if;
  if (select count(distinct x) from unnest(p_boards) x) <> (select count(x) from unnest(p_boards) x) then
    raise exception 'The same player is on two boards.';
  end if;
  if exists (select 1 from unnest(p_boards) x
             where x is not null and not exists (select 1 from season_players sp
                               where sp.season_id = f.season_id and sp.person_id = x and sp.team_id = p_team)) then
    raise exception 'A player on this lineup is not on the team.';
  end if;
  -- After the deadline a captain may still send a missing lineup, but not change one: that is a substitution.
  if not admin and lineup_revealed(p_fixture)
     and exists (select 1 from lineups where fixture_id = p_fixture and team_id = p_team) then
    raise exception 'The lineup deadline has passed. Use a substitution instead.';
  end if;
  -- The first send after the deadline marks the lineup late. A later host correction keeps the flag.
  -- Mock lineups are never late.
  insert into lineups (fixture_id, team_id, boards, submitted_by, late)
  values (p_fixture, p_team, p_boards, my_person_id(), lineup_revealed(p_fixture) and not mock)
  on conflict (fixture_id, team_id) do update
    set boards = excluded.boards, submitted_at = now(), submitted_by = excluded.submitted_by;
  -- Joker and 3 C/D sequence over the whole season. Hosts may override it to correct mistakes.
  if not admin and not mock then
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
  v_out uuid;
  pot_out char(1);
  pot_in char(1);
  ab int;
  err text;
begin
  select * into f from fixtures where id = p_fixture;
  if not found then raise exception 'Match not found.'; end if;
  mock := f.round < 0;
  select * into s from seasons where id = f.season_id;
  if not (is_admin() or is_captain(p_team)) then raise exception 'Only the team captain or a host can substitute.'; end if;
  if not is_admin() and not season_open_for(p_fixture) then raise exception 'The season is not being played.'; end if;
  if not is_admin() and not lineup_revealed(p_fixture) then raise exception 'Before the deadline, change the lineup itself. Substitutions start at 23:30 on the deadline day.'; end if;
  if not exists (select 1 from lineups where fixture_id = p_fixture and team_id = p_team) then raise exception 'There is no lineup to change.'; end if;
  if p_board not between 0 and 3 then raise exception 'Pick a board.'; end if;
  select * into l from lineups where fixture_id = p_fixture and team_id = p_team;
  -- Only league substitutions count against the limit.
  if not mock and (select count(*) from substitutions x join fixtures fx on fx.id = x.fixture_id
                   where x.team_id = p_team and fx.round >= 0) >= s.subs then
    raise exception 'No substitutions left in the league phase.';
  end if;
  select pot into pot_in from season_players where season_id = f.season_id and person_id = p_in and team_id = p_team;
  if pot_in is null then raise exception 'The replacement is not on the team.'; end if;
  if p_in = any (l.boards) then raise exception 'That player is already in the lineup.'; end if;
  v_out := l.boards[p_board + 1];
  if not mock then
    select pot into pot_out from season_players where season_id = f.season_id and person_id = v_out;
    if (pot_out in ('A', 'B')) <> (pot_in in ('A', 'B')) then
      -- Cross-group substitution is allowed only when the lineup becomes a Joker (3 A/B + 1 C/D).
      select count(*) into ab from season_players
        where season_id = f.season_id and pot in ('A', 'B')
          and person_id = any (array_replace(l.boards, v_out, p_in));
      if ab <> 3 then raise exception 'A substitute must come from the same pool group (A/B or C/D) unless the Joker is used.'; end if;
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

create or replace function set_slots(p_fixture uuid, p_team uuid, p_board int, p_times text[]) returns void
language plpgsql security definer set search_path = public as $$
declare
  f fixtures;
  l lineups;
  t text;
begin
  select * into f from fixtures where id = p_fixture;
  if not found then raise exception 'Match not found.'; end if;
  if p_team not in (f.home_team, f.away_team) then raise exception 'That team does not play this match.'; end if;
  if not season_open_for(p_fixture) then raise exception 'The season is not being played.'; end if;
  select * into l from lineups where fixture_id = p_fixture and team_id = p_team;
  if not found then raise exception 'The lineup is not in yet.'; end if;
  if l.boards[p_board + 1] is null then raise exception 'Nobody plays on this board.'; end if;
  if not (is_admin() or is_captain(p_team) or l.boards[p_board + 1] = my_person_id()) then
    raise exception 'Only the player on this board, the captain or a host can set these slots.';
  end if;
  if cardinality(p_times) > 3 then raise exception 'At most 3 slots.'; end if;
  foreach t in array p_times loop
    if t !~ '^[12] ([01][0-9]|2[0-2]):[0-5][0-9]$' then raise exception 'Each slot needs a playing day (1 or 2) and a time before 23:00.'; end if;
  end loop;
  insert into slots (fixture_id, board, side, times)
  values (p_fixture, p_board, case when p_team = f.home_team then 'h' else 'a' end, p_times)
  on conflict (fixture_id, board, side) do update set times = excluded.times, updated_at = now();
end $$;

create or replace function report_result(p_fixture uuid, p_board int, p_outcome text, p_url text default null) returns void
language plpgsql security definer set search_path = public as $$
declare
  f fixtures;
  me uuid := my_person_id();
begin
  select * into f from fixtures where id = p_fixture;
  if not found then raise exception 'Match not found.'; end if;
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

grant execute on function is_mock, season_open_for to anon, authenticated;

-- ---- permanent hosts

alter table hosts add column if not exists permanent boolean not null default false;

-- Runs as the caller (not security definer), so current_user is the API role for app users.
-- anon and authenticated are the roles of app requests; the SQL Editor runs as the database owner.
create or replace function guard_hosts() returns trigger
language plpgsql set search_path = public as $$
declare
  app boolean := current_user in ('anon', 'authenticated');
begin
  if tg_op = 'INSERT' then
    if new.permanent and app then raise exception 'Only the database owner can add a permanent host.'; end if;
    return new;
  end if;
  if tg_op = 'UPDATE' then
    if (old.permanent or new.permanent) and app then raise exception '% is a permanent host. Only the database owner can change it.', old.email; end if;
    return new;
  end if;
  if old.permanent then raise exception '% is a permanent host and cannot be removed.', old.email; end if;
  if (select count(*) from hosts) <= 1 then raise exception 'Keep at least one host.'; end if;
  return old;
end $$;
drop trigger if exists guard_hosts on hosts;
create trigger guard_hosts before insert or update or delete on hosts for each row execute function guard_hosts();
