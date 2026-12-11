-- ---------------------------------------------------------------- player replacement and season hosts (added 11 Dec 2026)
-- Safe to run more than once. Already part of schema.sql for new projects.
--
-- Player replacement (user request, 11 Dec 2026):
--   * A player who is disqualified (for example for cheating) or withdraws (an emergency) leaves the team
--     from a given round. season_players.left_round, season_players.left_reason.
--   * A host adds a replacement player for the team. The replacement takes the pot of the player who left
--     and plays from season_players.joined_round. Each replacement is recorded in the table replacements.
--   * Past lineups and results stay. Open lineups of that round and later get the replacement on the same board.
--   * Neither player is a free choice outside his rounds: lineups, substitutions and tiebreaks check plays_in().
--   * A replacement does not use a substitution.
--
-- Season hosts (user rule, 11 Dec 2026):
--   * Permanent hosts (hosts.permanent, season_id null) are hosts of every season. They create seasons
--     and add or remove season hosts.
--   * Every other host is the host of one season (hosts.season_id) and has host rights only in that season.
--   * is_admin() = a permanent (all-season) host. is_host(season) = a host of that season.

-- ---- hosts: one row per email and season

alter table hosts add column if not exists season_id uuid references seasons on delete cascade;
alter table hosts drop constraint if exists hosts_pkey;
alter table hosts drop constraint if exists hosts_email_season_key;
alter table hosts add constraint hosts_email_season_key unique nulls not distinct (email, season_id);
alter table hosts drop constraint if exists hosts_scope_check;
alter table hosts add constraint hosts_scope_check check (not permanent or season_id is null);   -- permanent hosts work in every season

create or replace function is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from hosts where email = lower(auth.jwt() ->> 'email') and season_id is null);
$$;

create or replace function is_host(p_season uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from hosts where email = lower(auth.jwt() ->> 'email')
                 and (season_id is null or season_id = p_season));
$$;

create or replace function fixture_season(p_fixture uuid) returns uuid
language sql stable security definer set search_path = public as $$
  select season_id from fixtures where id = p_fixture;
$$;

-- Runs as the caller (not security definer), so current_user is the API role for app users.
create or replace function guard_hosts() returns trigger
language plpgsql set search_path = public as $$
declare
  app boolean := current_user in ('anon', 'authenticated');
begin
  if tg_op = 'INSERT' then
    if new.permanent and app then raise exception 'Only the database owner can add a permanent host.'; end if;
    if new.season_id is null and app then raise exception 'Pick the season for this host. Only permanent hosts work in every season.'; end if;
    return new;
  end if;
  if tg_op = 'UPDATE' then
    if (old.permanent or new.permanent) and app then raise exception '% is a permanent host. Only the database owner can change it.', old.email; end if;
    if new.season_id is null and app then raise exception 'Pick the season for this host. Only permanent hosts work in every season.'; end if;
    return new;
  end if;
  if old.permanent then raise exception '% is a permanent host and cannot be removed.', old.email; end if;
  if old.season_id is null and (select count(*) from hosts where season_id is null) <= 1 then
    raise exception 'Keep at least one host.';
  end if;
  return old;
end $$;
drop trigger if exists guard_hosts on hosts;
create trigger guard_hosts before insert or update or delete on hosts for each row execute function guard_hosts();

-- ---- players who leave, and their replacements

alter table season_players add column if not exists left_round int;
alter table season_players add column if not exists left_reason text;
alter table season_players add column if not exists joined_round int;
alter table season_players drop constraint if exists season_players_left_reason_check;
alter table season_players add constraint season_players_left_reason_check
  check (left_reason is null or left_reason in ('disqualified', 'withdrew'));

create table if not exists replacements (
  id bigint generated always as identity primary key,
  season_id uuid not null references seasons on delete cascade,
  team_id uuid not null references teams on delete cascade,
  out_person uuid not null references people,
  in_person uuid references people,          -- null until the host adds the replacement
  reason text not null check (reason in ('disqualified', 'withdrew')),
  from_round int not null,
  created_at timestamptz not null default now(),
  created_by text,
  unique (season_id, out_person)
);

-- True when the person is on the team and may play in that round (round number as stored: mock < 0, league 0-99, playoffs 100+).
create or replace function plays_in(p_season uuid, p_team uuid, p_person uuid, p_round int) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from season_players
                 where season_id = p_season and team_id = p_team and person_id = p_person
                   and (left_round is null or p_round < left_round)
                   and (joined_round is null or p_round >= joined_round));
$$;

-- ---- row level security: season hosts

alter table replacements enable row level security;

do $$
declare t text;
begin
  foreach t in array array['teams', 'season_players', 'rounds', 'fixtures', 'bonus', 'replacements'] loop
    execute format('drop policy if exists admin_all on %I', t);
    execute format('drop policy if exists host_all on %I', t);
    execute format('create policy host_all on %I for all to authenticated using (is_host(season_id)) with check (is_host(season_id))', t);
  end loop;
  foreach t in array array['lineups', 'substitutions', 'slots', 'results', 'tiebreaks', 'destiny_swaps'] loop
    execute format('drop policy if exists admin_all on %I', t);
    execute format('drop policy if exists host_all on %I', t);
    execute format('create policy host_all on %I for all to authenticated using (is_host(fixture_season(fixture_id))) with check (is_host(fixture_season(fixture_id)))', t);
  end loop;
end $$;

drop policy if exists public_read on replacements;
create policy public_read on replacements for select using (true);

-- seasons: permanent hosts create and delete (admin_all stays); a season host changes his own season.
drop policy if exists host_update on seasons;
create policy host_update on seasons for update to authenticated using (is_host(id)) with check (is_host(id));

-- A season host sees the contacts of the season's players and the hosts of the season.
drop policy if exists host_read on person_contacts;
create policy host_read on person_contacts for select to authenticated
  using (exists (select 1 from season_players sp where sp.person_id = person_contacts.person_id and is_host(sp.season_id)));
drop policy if exists host_read on hosts;
create policy host_read on hosts for select to authenticated using (season_id is not null and is_host(season_id));

drop trigger if exists lock_replacements on replacements;

-- ---- helpers that know the season

create or replace function lineup_visible(p_fixture uuid, p_team uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select is_host(fixture_season(p_fixture)) or is_member(p_team) or is_captain(p_team)
      or (lineup_revealed(p_fixture)
          and (round_lineups_complete(p_fixture)
               or (my_team_submitted(p_fixture)
                   and (select count(*) from lineups where fixture_id = p_fixture) = 2)));
$$;

create or replace function whoami() returns json
language sql stable security definer set search_path = public as $$
  select json_build_object(
    'email', lower(auth.jwt() ->> 'email'),
    'person_id', my_person_id(),
    'name', (select name from people where id = my_person_id()),
    'is_admin', is_admin(),
    'host_seasons', coalesce((select json_agg(season_id) from hosts
                              where email = lower(auth.jwt() ->> 'email') and season_id is not null), '[]'::json),
    'captain_of', coalesce((select json_agg(id) from teams where captain_id = my_person_id()), '[]'::json)
  );
$$;

-- Non-hosts of the season cannot change a completed season, or a closed round.
create or replace function guard_locked() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  r record;
  sid uuid;
  rnd int;
begin
  if tg_op = 'DELETE' then r := old; else r := new; end if;
  if tg_table_name in ('teams', 'season_players', 'fixtures', 'bonus', 'rounds') then
    sid := r.season_id;
  else
    select season_id, round into sid, rnd from fixtures where id = r.fixture_id;
  end if;
  if is_host(sid) then
    if tg_op = 'DELETE' then return old; end if;
    return new;
  end if;
  if exists (select 1 from seasons where id = sid and status = 'completed') then
    raise exception 'This season is completed. Only a host can change it.';
  end if;
  if rnd is not null and exists (select 1 from rounds where season_id = sid and round = rnd and closed) then
    raise exception 'Round % is completed. Only a host can change it.', rnd + 1;
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end $$;

-- start_season() completes the season in progress; spl.starting lets it do so for a season host.
create or replace function guard_season() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'DELETE' then
    if old.status = 'completed' then raise exception 'A completed season cannot be deleted. Its record is kept.'; end if;
    return old;
  end if;
  if new.status is distinct from old.status and not is_host(old.id)
     and coalesce(current_setting('spl.starting', true), '') <> 'on' then
    raise exception 'Only a host can change the season status.';
  end if;
  return new;
end $$;

create or replace function start_season(p_season uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_host(p_season) then raise exception 'Only a host of this season can start it.'; end if;
  if (select status from seasons where id = p_season) <> 'setup' then raise exception 'Only a season in setup can be started.'; end if;
  if not exists (select 1 from fixtures where season_id = p_season and round between 0 and 99) then raise exception 'Generate the fixtures first.'; end if;
  if exists (select 1 from rounds where season_id = p_season and round between 0 and 99 and (day1 is null or day2 is null)) then
    raise exception 'Set both playing days of every round first.';
  end if;
  perform set_config('spl.starting', 'on', true);
  update seasons set status = 'completed' where status = 'active' and id <> p_season;
  update seasons set status = 'active' where id = p_season;
  perform set_config('spl.starting', '', true);
  update rounds set closed = true where season_id = p_season and round < 0;   -- mock rounds end when the league starts
end $$;

-- Same as before; the check is now "a host of this season".
create or replace function import_roster(p_season uuid, p_rows jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare
  r record;
  pid uuid;
  tid uuid;
  n_teams int;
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
  select count(*) into n_teams from teams where season_id = p_season;
  if n_teams < 4 or n_teams % 2 = 1 then raise exception 'You need an even number of teams (4 or more).'; end if;
  if exists (select 1 from teams t where t.season_id = p_season and (
      (select count(*) from season_players sp where sp.team_id = t.id) <> 6 or
      (select count(*) from season_players sp where sp.team_id = t.id and sp.pot in ('A', 'B')) <> 3)) then
    raise exception 'Each team needs exactly 6 players: 3 A/B and 3 C/D.';
  end if;
end $$;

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
  nb := case when po then 6 else 4 end;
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
  if f.round >= 100 then raise exception 'All 6 players play in a playoff match. Use a Destiny Swap to change boards.'; end if;
  mock := f.round < 0;
  admin := is_host(f.season_id);
  select * into s from seasons where id = f.season_id;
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
  if not (is_host(f.season_id) or is_captain(p_team) or l.boards[p_board + 1] = my_person_id()) then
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
  admin boolean;
begin
  select * into f from fixtures where id = p_fixture;
  if not found then raise exception 'Match not found.'; end if;
  admin := is_host(f.season_id);
  if p_board < 0 or p_board > (case when f.round >= 100 then 5 else 3 end) then raise exception 'Pick a board.'; end if;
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

create or replace function add_playoff_match(p_season uuid, p_stage int, p_slot int, p_home uuid, p_away uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_host(p_season) then raise exception 'Only a host can add playoff matches.'; end if;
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
  if p_a = p_b or p_a not between 0 and 5 or p_b not between 0 and 5 then raise exception 'Pick two different boards.'; end if;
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

-- Players who left the team never play a tiebreak game.
create or replace function tiebreak_candidates(p_fixture uuid, p_team uuid, p_game int) returns uuid[]
language sql stable security definer set search_path = public as $$
  with f as (select * from fixtures where id = p_fixture),
  used as (select case when p_team = f.home_team then t.home_person else t.away_person end as pid
           from tiebreaks t, f where t.fixture_id = p_fixture and t.game < p_game),
  c as (select sp.person_id, league_games(f.season_id, sp.person_id) as g from season_players sp, f
        where sp.team_id = p_team and plays_in(f.season_id, p_team, sp.person_id, f.round)
          and sp.person_id not in (select pid from used where pid is not null))
  select coalesce(array_agg(person_id order by person_id), '{}') from c where g = (select min(g) from c);
$$;

create or replace function set_tiebreak_player(p_fixture uuid, p_team uuid, p_game int, p_person uuid) returns void
language plpgsql security definer set search_path = public as $$
declare
  f fixtures;
  admin boolean;
begin
  select * into f from fixtures where id = p_fixture;
  if not found then raise exception 'Match not found.'; end if;
  admin := is_host(f.season_id);
  if not (admin or is_captain(p_team)) then raise exception 'Only the team captain or a host can pick the tiebreak player.'; end if;
  if p_team not in (f.home_team, f.away_team) then raise exception 'That team does not play this match.'; end if;
  if not admin and not season_open_for(p_fixture) then raise exception 'The season is not being played.'; end if;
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

create or replace function report_tiebreak(p_fixture uuid, p_game int, p_outcome text) returns void
language plpgsql security definer set search_path = public as $$
declare
  f fixtures;
  t tiebreaks;
  c uuid[];
  admin boolean;
begin
  select * into f from fixtures where id = p_fixture;
  if not found then raise exception 'Match not found.'; end if;
  admin := is_host(f.season_id);
  if not admin and not season_open_for(p_fixture) then raise exception 'The season is not being played.'; end if;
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
  if not (admin or is_captain(f.home_team) or is_captain(f.away_team) or my_person_id() in (t.home_person, t.away_person)) then
    raise exception 'Only the two players, their captains or a host can record this result.';
  end if;
  update tiebreaks set outcome = nullif(p_outcome, ''), reported_at = now() where fixture_id = p_fixture and game = p_game;
end $$;

-- ---- replace a player

-- A host of the season takes a player off the team from round p_from (as stored: mock < 0, league 0-99,
-- playoffs 100+) and, when p_lichess is given, adds the replacement with the same pot.
-- With no replacement yet, the player only leaves; call again later with the replacement.
-- Open lineups of round p_from and later get the replacement on the leaver's board.
-- Returns the replacement's person id, or null.
create or replace function replace_player(p_season uuid, p_out uuid, p_reason text, p_from int,
  p_name text default null, p_lichess text default null, p_email text default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  s seasons;
  sp season_players;
  rp replacements;
  li text := lower(trim(coalesce(p_lichess, '')));
  em text := nullif(lower(trim(coalesce(p_email, ''))), '');
  v_from int;
  pid uuid;
  bad record;
  l record;
  b int;
begin
  if not is_host(p_season) then raise exception 'Only a host of this season can replace a player.'; end if;
  select * into s from seasons where id = p_season;
  if not found then raise exception 'Season not found.'; end if;
  if s.status = 'completed' then raise exception 'This season is completed.'; end if;
  select * into sp from season_players where season_id = p_season and person_id = p_out;
  if not found then raise exception 'That player is not in this season.'; end if;
  if coalesce(p_reason, '') not in ('disqualified', 'withdrew') then raise exception 'Pick a reason: disqualified or withdrew.'; end if;
  select * into rp from replacements where season_id = p_season and out_person = p_out;
  if rp.in_person is not null then raise exception 'This player already has a replacement.'; end if;
  v_from := coalesce(sp.left_round, p_from);
  if v_from is null or v_from < -100 then raise exception 'Pick the first round the player misses.'; end if;
  if sp.left_round is null and exists (select 1 from rounds where season_id = p_season and round >= v_from and closed) then
    raise exception 'A round from that round on is closed. Pick the first round that is not closed.';
  end if;
  -- The leaver's games from that round on must not have results yet.
  select f.round, l2.boards into bad from lineups l2 join fixtures f on f.id = l2.fixture_id
    join results r on r.fixture_id = f.id and l2.boards[r.board + 1] = p_out
    where f.season_id = p_season and l2.team_id = sp.team_id and f.round >= v_from limit 1;
  if found then raise exception 'The player has a result in a round from that round on. Clear it first, or pick a later round.'; end if;

  if li <> '' then
    if li !~ '^[a-z0-9_-]{2,30}$' then raise exception 'Enter a valid Lichess ID for the replacement.'; end if;
    if trim(coalesce(p_name, '')) = '' then raise exception 'Enter the replacement''s name.'; end if;
    select id into pid from people where lichess = li;
    if pid is null then
      insert into people (name, lichess) values (trim(p_name), li) returning id into pid;
    end if;
    if exists (select 1 from season_players where season_id = p_season and person_id = pid) then
      raise exception 'The replacement already plays in this season.';
    end if;
    if em is not null then
      if exists (select 1 from person_contacts where email = em and person_id <> pid) then
        raise exception 'That email address belongs to another player.';
      end if;
      insert into person_contacts (person_id, email) values (pid, em)
        on conflict (person_id) do update set email = coalesce(person_contacts.email, excluded.email);
    end if;
  end if;

  update season_players set left_round = v_from, left_reason = p_reason where season_id = p_season and person_id = p_out;
  update teams set captain_id = null where id = sp.team_id and captain_id = p_out;

  if pid is not null then
    insert into season_players (season_id, person_id, team_id, pot, joined_round) values (p_season, pid, sp.team_id, sp.pot, v_from);
    for l in select l2.fixture_id, l2.boards, f.home_team from lineups l2 join fixtures f on f.id = l2.fixture_id
             where f.season_id = p_season and l2.team_id = sp.team_id and f.round >= v_from and p_out = any (l2.boards) loop
      b := array_position(l.boards, p_out) - 1;
      update lineups set boards[b + 1] = pid where fixture_id = l.fixture_id and team_id = sp.team_id;
      delete from slots where fixture_id = l.fixture_id and board = b
        and side = case when sp.team_id = l.home_team then 'h' else 'a' end;
    end loop;
  end if;

  insert into replacements (season_id, team_id, out_person, in_person, reason, from_round, created_by)
  values (p_season, sp.team_id, p_out, pid, p_reason, v_from, lower(auth.jwt() ->> 'email'))
  on conflict (season_id, out_person) do update set in_person = excluded.in_person, created_at = now(), created_by = excluded.created_by;
  return pid;
end $$;

revoke execute on function replace_player from public, anon;
grant execute on function replace_player to authenticated;
grant execute on function is_host, fixture_season, plays_in to anon, authenticated;
