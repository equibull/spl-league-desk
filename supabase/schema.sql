-- SPL League Desk: database schema for Supabase (Postgres 15+).
-- Run once in Supabase > SQL Editor on an empty project.
-- Then add the first host:
--   insert into hosts (email) values ('hosts-email@example.com');
--
-- Design:
--   * people      = one row per human, kept across all seasons (name, Lichess username).
--   * seasons     = one row per tournament season, with its own rule settings.
--                   Status: 'setup' (being prepared) -> 'active' (being played) -> 'completed'.
--                   At most one season is active. start_season() completes the previous one.
--   * rounds      = the two playing days of each round, and whether the host has closed it.
--   * Everything else (teams, roster, fixtures, lineups, slots, results, bonus) belongs to one season.
--   * Only hosts can change a completed season or a closed round. Triggers enforce this.
--   * Lineups: due by 23:30 IST on the day before the round's first playing day. Until then a lineup
--     is visible only to its own team and the hosts. At 23:30 every lineup of the round is revealed
--     to every team that has sent its own lineup for the round, for matches where both lineups are in.
--     A team without a lineup at 23:30 sees no other lineup of the round until it sends one, and its
--     opponent's lineup stays hidden from all other teams until then. Once every lineup of the round is in,
--     or the round is closed, everyone sees them. Changes after 23:30 go through substitutions.
--   * A lineup sent after 23:30 is late. Each late lineup costs the team seasons.late_penalty team points.
--     A host can clear the late flag (lineups.late) for a genuine reason.
--   * Lineup sequence (Joker and 3 C/D option) is checked for captains: lineup_sequence_error().
--   * Results close at 23:00 IST on playing day 2. After that only a host records a result.
--     A board without a result when the host closes the round counts as discarded (0 for both).
--   * Only the team's own captain (who must be on that team) or a host can change a team's lineup.
--   * Captains and players write only through the functions at the bottom (submit_lineup,
--     make_substitution, set_slots, report_result). Hosts can also write tables directly.
--   * The Telegram bot uses the service role key. It is not a host, so the same locks apply to it.
--   * Mock rounds (practice, before the league starts) have negative round numbers. See the last section.
--   * Permanent hosts (hosts.permanent) cannot be removed in the app. See the last section.

-- ---------------------------------------------------------------- tables

create table hosts (
  email text primary key check (email = lower(email))
);

create table people (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  lichess text not null unique check (lichess = lower(lichess)),
  created_at timestamptz not null default now()
);

-- Private contact data. Only hosts and the person can read it.
create table person_contacts (
  person_id uuid primary key references people on delete cascade,
  email text unique check (email = lower(email)),
  telegram text check (telegram is null or telegram ~ '^[A-Za-z0-9_]{3,32}$')
);

create table seasons (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  slug text not null unique check (slug ~ '^[a-z0-9-]+$'),
  status text not null default 'setup' check (status in ('setup', 'active', 'completed')),
  jokers int not null default 1 check (jokers between 0 and 5),
  cd_swaps int not null default 1 check (cd_swaps between 0 and 5),
  subs int not null default 2 check (subs between 0 and 10),
  board_points numeric[] not null default '{4,3.5,3,2.5}' check (cardinality(board_points) = 4),
  bonus_places int[] not null default '{4,4,2,2,1,1,0,0}',
  late_penalty numeric not null default 1 check (late_penalty >= 0),   -- team points lost per late lineup
  rules text,                                  -- rules written by the hosts (HTML, cleaned by js/sanitize.js; older rows: plain text); null = the app's standard rules
  notes text,
  created_at timestamptz not null default now()
);
-- Only one season is played at a time.
create unique index one_active_season on seasons ((true)) where status = 'active';

create table teams (
  id uuid primary key default gen_random_uuid(),
  season_id uuid not null references seasons on delete cascade,
  name text not null,
  captain_id uuid references people,
  unique (season_id, name)
);

create table season_players (
  season_id uuid not null references seasons on delete cascade,
  person_id uuid not null references people,
  team_id uuid not null references teams on delete cascade,
  pot char(1) not null check (pot in ('A', 'B', 'C', 'D')),
  primary key (season_id, person_id)
);
create index on season_players (team_id);

create table rounds (
  season_id uuid not null references seasons on delete cascade,
  round int not null check (round >= 0),       -- 0-based
  day1 date,                                   -- first playing day
  day2 date,                                   -- second playing day
  closed boolean not null default false,       -- set by the host when the round is over
  primary key (season_id, round),
  check (day2 is null or day1 is null or day2 >= day1)
);

create table fixtures (
  id uuid primary key default gen_random_uuid(),
  season_id uuid not null references seasons on delete cascade,
  round int not null check (round >= 0),       -- 0-based
  slot int not null check (slot >= 0),         -- match number inside the round, 0-based
  home_team uuid not null references teams on delete cascade,
  away_team uuid not null references teams on delete cascade,
  colour smallint not null default 1 check (colour in (1, 2)),
  unique (season_id, round, slot)
);

create table lineups (
  fixture_id uuid not null references fixtures on delete cascade,
  team_id uuid not null references teams on delete cascade,
  boards uuid[] not null check (cardinality(boards) = 4),   -- person ids, board 1..4
  submitted_at timestamptz not null default now(),
  submitted_by uuid references people,
  late boolean not null default false,   -- first sent after the deadline; a host can clear it
  primary key (fixture_id, team_id)
);

create table substitutions (
  id bigint generated always as identity primary key,
  fixture_id uuid not null references fixtures on delete cascade,
  team_id uuid not null references teams on delete cascade,
  board int not null check (board between 0 and 3),
  out_person uuid not null references people,
  in_person uuid not null references people,
  created_at timestamptz not null default now(),
  created_by uuid references people
);

-- times: up to 3 entries "D HH:MM", D = playing day 1 or 2.
create table slots (
  fixture_id uuid not null references fixtures on delete cascade,
  board int not null check (board between 0 and 3),
  side char(1) not null check (side in ('h', 'a')),
  times text[] not null default '{}' check (cardinality(times) <= 3),
  updated_at timestamptz not null default now(),
  primary key (fixture_id, board, side)
);

create table results (
  fixture_id uuid not null references fixtures on delete cascade,
  board int not null check (board between 0 and 3),
  outcome char(1) not null check (outcome in ('H', 'D', 'A', 'X')),   -- home win, draw, away win, both absent
  game_url text check (game_url is null or game_url ~ '^https://lichess\.org/'),
  reported_by uuid references people,
  reported_at timestamptz not null default now(),
  source text not null default 'app' check (source in ('app', 'telegram')),
  note text,                                    -- Telegram message text, for checking
  primary key (fixture_id, board)
);

create table bonus (
  season_id uuid not null references seasons on delete cascade,
  team_id uuid not null references teams on delete cascade,
  battle int not null check (battle in (1, 2)),
  place int not null check (place >= 1),
  primary key (team_id, battle)
);

-- Telegram bot memory: last update read, reminders already sent.
create table bot_state (key text primary key, value jsonb not null);
create table bot_log (key text primary key, at timestamptz not null default now());

-- ---------------------------------------------------------------- helpers

create function is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from hosts where email = lower(auth.jwt() ->> 'email'));
$$;

create function my_person_id() returns uuid
language sql stable security definer set search_path = public as $$
  select person_id from person_contacts where email = lower(auth.jwt() ->> 'email');
$$;

-- Captain of this team AND a player on it.
create function is_captain(p_team uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from teams t join season_players sp on sp.team_id = t.id and sp.person_id = t.captain_id
                 where t.id = p_team and t.captain_id = my_person_id());
$$;

create function is_member(p_team uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from season_players where team_id = p_team and person_id = my_person_id());
$$;

-- Lineup deadline and reveal time of a match's round: 23:30 IST on the day before playing day 1.
-- 23:30 IST = 18:00 UTC. Null while the host has not set playing day 1.
create function lineup_reveal_at(p_fixture uuid) returns timestamptz
language sql stable security definer set search_path = public as $$
  select ((r.day1 - 1) + time '18:00') at time zone 'UTC'
  from fixtures f join rounds r on r.season_id = f.season_id and r.round = f.round
  where f.id = p_fixture;
$$;

create function lineup_revealed(p_fixture uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(now() >= lineup_reveal_at(p_fixture), false);
$$;

-- True when the reader is on a team of this season whose lineup for this match's round is in.
create function my_team_submitted(p_fixture uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from fixtures f
    join season_players sp on sp.season_id = f.season_id and sp.person_id = my_person_id()
    join fixtures f2 on f2.season_id = f.season_id and f2.round = f.round and sp.team_id in (f2.home_team, f2.away_team)
    join lineups l on l.fixture_id = f2.id and l.team_id = sp.team_id
    where f.id = p_fixture);
$$;

-- True when every lineup of this match's round is in, or the host has closed the round.
create function round_lineups_complete(p_fixture uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(r.closed, false) or s.status = 'completed'
         or (select count(*) from lineups l join fixtures f2 on f2.id = l.fixture_id
             where f2.season_id = f.season_id and f2.round = f.round)
            = 2 * (select count(*) from fixtures f2 where f2.season_id = f.season_id and f2.round = f.round)
  from fixtures f join seasons s on s.id = f.season_id
  left join rounds r on r.season_id = f.season_id and r.round = f.round
  where f.id = p_fixture;
$$;

-- Before the deadline a lineup is visible only to its own team and the hosts.
-- After the deadline: to teams that have sent their own lineup for the round, and only when both
-- lineups of this match are in. So a team with a late opponent stays hidden from every other team
-- until the opponent sends its lineup: nobody can pass it on to the late team.
-- Once all lineups of the round are in (or the round is closed): to everyone.
create function lineup_visible(p_fixture uuid, p_team uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select is_admin() or is_member(p_team) or is_captain(p_team)
      or (lineup_revealed(p_fixture)
          and (round_lineups_complete(p_fixture)
               or (my_team_submitted(p_fixture)
                   and (select count(*) from lineups where fixture_id = p_fixture) = 2)));
$$;

-- Results close at 23:00 IST on playing day 2 (= day 2, 17:30 UTC). Null while day 2 is not set.
create function results_close_at(p_fixture uuid) returns timestamptz
language sql stable security definer set search_path = public as $$
  select (r.day2 + time '17:30') at time zone 'UTC'
  from fixtures f join rounds r on r.season_id = f.season_id and r.round = f.round
  where f.id = p_fixture;
$$;

-- Walks a team's lineups in round order (Joker and 3 C/D option rules) and returns the first error, or null.
--   2 A/B: normal.  1 A/B: 3 C/D option, earns one 3 A/B lineup in any later match.
--   3 A/B: uses an earned option if there is one, else the Joker. After a Joker the next lineup must be 1 A/B.
-- Same walk as walk() in js/rules.js.
create function lineup_sequence_error(p_team uuid) returns text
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
             where l.team_id = p_team order by f.round loop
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

create function whoami() returns json
language sql stable security definer set search_path = public as $$
  select json_build_object(
    'email', lower(auth.jwt() ->> 'email'),
    'person_id', my_person_id(),
    'name', (select name from people where id = my_person_id()),
    'is_admin', is_admin(),
    'captain_of', coalesce((select json_agg(id) from teams where captain_id = my_person_id()), '[]'::json)
  );
$$;

-- Which lineups are in, and which were late, without showing who is on them.
create function submitted_lineups(p_season uuid) returns table (fixture_id uuid, team_id uuid, late boolean)
language sql stable security definer set search_path = public as $$
  select l.fixture_id, l.team_id, l.late from lineups l join fixtures f on f.id = l.fixture_id where f.season_id = p_season;
$$;

-- ---------------------------------------------------------------- locks

-- Non-hosts cannot change a completed season, or a closed round of the active season.
create function guard_locked() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  r record;
  sid uuid;
  rnd int;
begin
  if is_admin() then
    if tg_op = 'DELETE' then return old; end if;
    return new;
  end if;
  if tg_op = 'DELETE' then r := old; else r := new; end if;
  if tg_table_name in ('teams', 'season_players', 'fixtures', 'bonus', 'rounds') then
    sid := r.season_id;
  else
    select season_id, round into sid, rnd from fixtures where id = r.fixture_id;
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

do $$
declare t text;
begin
  foreach t in array array['teams', 'season_players', 'fixtures', 'bonus', 'rounds', 'lineups', 'substitutions', 'slots', 'results'] loop
    execute format('create trigger %I before insert or update or delete on %I for each row execute function guard_locked()', 'lock_' || t, t);
  end loop;
end $$;

-- A captain must be a player on the team.
create function guard_captain() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.captain_id is not null and not exists (
       select 1 from season_players where team_id = new.id and person_id = new.captain_id) then
    raise exception 'The captain must be a player on the team.';
  end if;
  return new;
end $$;
create trigger guard_captain before insert or update of captain_id on teams for each row execute function guard_captain();

-- Season status changes only through the host; a completed season is never deleted.
create function guard_season() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'DELETE' then
    if old.status = 'completed' then raise exception 'A completed season cannot be deleted. Its record is kept.'; end if;
    return old;
  end if;
  if new.status is distinct from old.status and not is_admin() then
    raise exception 'Only a host can change the season status.';
  end if;
  return new;
end $$;
create trigger guard_season before update or delete on seasons for each row execute function guard_season();

-- ---------------------------------------------------------------- row level security

do $$
declare t text;
begin
  foreach t in array array['hosts', 'people', 'person_contacts', 'seasons', 'teams', 'season_players', 'rounds',
                           'fixtures', 'lineups', 'substitutions', 'slots', 'results', 'bonus', 'bot_state', 'bot_log'] loop
    execute format('alter table %I enable row level security', t);
    execute format('create policy admin_all on %I for all to authenticated using (is_admin()) with check (is_admin())', t);
  end loop;
  foreach t in array array['people', 'seasons', 'teams', 'season_players', 'rounds', 'fixtures', 'results', 'bonus'] loop
    execute format('create policy public_read on %I for select using (true)', t);
  end loop;
end $$;

create policy self_read on person_contacts for select to authenticated using (person_id = my_person_id());
create policy visible_read on lineups for select using (lineup_visible(fixture_id, team_id));
create policy visible_read on substitutions for select using (lineup_visible(fixture_id, team_id));
create policy member_read on slots for select to authenticated using (true);

-- ---------------------------------------------------------------- host functions

-- Starts a season. Any other active season is completed first, so one season is played at a time.
create function start_season(p_season uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Only a host can start a season.'; end if;
  if (select status from seasons where id = p_season) <> 'setup' then raise exception 'Only a season in setup can be started.'; end if;
  if not exists (select 1 from fixtures where season_id = p_season) then raise exception 'Generate the fixtures first.'; end if;
  if exists (select 1 from rounds where season_id = p_season and (day1 is null or day2 is null)) then
    raise exception 'Set both playing days of every round first.';
  end if;
  update seasons set status = 'completed' where status = 'active' and id <> p_season;
  update seasons set status = 'active' where id = p_season;
end $$;

-- Replaces the roster of a season that is still in 'setup'. Runs as one transaction:
-- any error leaves the old roster in place.
-- p_rows: [{"team","name","lichess","pot","email","captain","telegram"}]
create function import_roster(p_season uuid, p_rows jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare
  r record;
  pid uuid;
  tid uuid;
  n_teams int;
begin
  if not is_admin() then raise exception 'Only hosts can import a roster.'; end if;
  if (select status from seasons where id = p_season) <> 'setup' then
    raise exception 'The roster can only be replaced while the season is in setup.';
  end if;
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

-- ---------------------------------------------------------------- captain and player functions
-- Season and round locks for non-hosts come from the guard_locked trigger.

create function submit_lineup(p_fixture uuid, p_team uuid, p_boards uuid[]) returns void
language plpgsql security definer set search_path = public as $$
declare
  f fixtures;
  admin boolean := is_admin();
  err text;
begin
  select * into f from fixtures where id = p_fixture;
  if not found then raise exception 'Match not found.'; end if;
  if p_team not in (f.home_team, f.away_team) then raise exception 'That team does not play this match.'; end if;
  if not (admin or is_captain(p_team)) then raise exception 'Only the team captain or a host can submit this lineup.'; end if;
  if not admin and (select status from seasons where id = f.season_id) <> 'active' then raise exception 'The season is not being played.'; end if;
  if cardinality(p_boards) <> 4 or array_position(p_boards, null) is not null then raise exception 'Pick a player for all 4 boards.'; end if;
  if (select count(distinct x) from unnest(p_boards) x) <> 4 then raise exception 'The same player is on two boards.'; end if;
  if exists (select 1 from unnest(p_boards) x
             where not exists (select 1 from season_players sp
                               where sp.season_id = f.season_id and sp.person_id = x and sp.team_id = p_team)) then
    raise exception 'A player on this lineup is not on the team.';
  end if;
  -- After the deadline a captain may still send a missing lineup, but not change one: that is a substitution.
  if not admin and lineup_revealed(p_fixture)
     and exists (select 1 from lineups where fixture_id = p_fixture and team_id = p_team) then
    raise exception 'The lineup deadline has passed. Use a substitution instead.';
  end if;
  -- The first send after the deadline marks the lineup late. A later host correction keeps the flag.
  insert into lineups (fixture_id, team_id, boards, submitted_by, late)
  values (p_fixture, p_team, p_boards, my_person_id(), lineup_revealed(p_fixture))
  on conflict (fixture_id, team_id) do update
    set boards = excluded.boards, submitted_at = now(), submitted_by = excluded.submitted_by;
  -- Joker and 3 C/D sequence over the whole season. Hosts may override it to correct mistakes.
  if not admin then
    err := lineup_sequence_error(p_team);
    if err is not null then raise exception '%', err; end if;
  end if;
end $$;

create function make_substitution(p_fixture uuid, p_team uuid, p_board int, p_in uuid) returns void
language plpgsql security definer set search_path = public as $$
declare
  f fixtures;
  s seasons;
  l lineups;
  v_out uuid;
  pot_out char(1);
  pot_in char(1);
  ab int;
  err text;
begin
  select * into f from fixtures where id = p_fixture;
  if not found then raise exception 'Match not found.'; end if;
  select * into s from seasons where id = f.season_id;
  if not (is_admin() or is_captain(p_team)) then raise exception 'Only the team captain or a host can substitute.'; end if;
  if not is_admin() and s.status <> 'active' then raise exception 'The season is not being played.'; end if;
  if not is_admin() and not lineup_revealed(p_fixture) then raise exception 'Before the deadline, change the lineup itself. Substitutions start at 23:30 on the deadline day.'; end if;
  if not exists (select 1 from lineups where fixture_id = p_fixture and team_id = p_team) then raise exception 'There is no lineup to change.'; end if;
  if p_board not between 0 and 3 then raise exception 'Pick a board.'; end if;
  select * into l from lineups where fixture_id = p_fixture and team_id = p_team;
  if (select count(*) from substitutions where team_id = p_team) >= s.subs then raise exception 'No substitutions left in the league phase.'; end if;
  select pot into pot_in from season_players where season_id = f.season_id and person_id = p_in and team_id = p_team;
  if pot_in is null then raise exception 'The replacement is not on the team.'; end if;
  if p_in = any (l.boards) then raise exception 'That player is already in the lineup.'; end if;
  v_out := l.boards[p_board + 1];
  select pot into pot_out from season_players where season_id = f.season_id and person_id = v_out;
  if (pot_out in ('A', 'B')) <> (pot_in in ('A', 'B')) then
    -- Cross-group substitution is allowed only when the lineup becomes a Joker (3 A/B + 1 C/D).
    select count(*) into ab from season_players
      where season_id = f.season_id and pot in ('A', 'B')
        and person_id = any (array_replace(l.boards, v_out, p_in));
    if ab <> 3 then raise exception 'A substitute must come from the same pool group (A/B or C/D) unless the Joker is used.'; end if;
  end if;
  update lineups set boards[p_board + 1] = p_in where fixture_id = p_fixture and team_id = p_team;
  if not is_admin() then
    err := lineup_sequence_error(p_team);
    if err is not null then raise exception '%', err; end if;
  end if;
  insert into substitutions (fixture_id, team_id, board, out_person, in_person, created_by)
  values (p_fixture, p_team, p_board, v_out, p_in, my_person_id());
  delete from slots where fixture_id = p_fixture and board = p_board
    and side = case when p_team = f.home_team then 'h' else 'a' end;
end $$;

create function set_slots(p_fixture uuid, p_team uuid, p_board int, p_times text[]) returns void
language plpgsql security definer set search_path = public as $$
declare
  f fixtures;
  l lineups;
  t text;
begin
  select * into f from fixtures where id = p_fixture;
  if not found then raise exception 'Match not found.'; end if;
  if p_team not in (f.home_team, f.away_team) then raise exception 'That team does not play this match.'; end if;
  if (select status from seasons where id = f.season_id) <> 'active' then raise exception 'The season is not being played.'; end if;
  select * into l from lineups where fixture_id = p_fixture and team_id = p_team;
  if not found then raise exception 'The lineup is not in yet.'; end if;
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

create function report_result(p_fixture uuid, p_board int, p_outcome text, p_url text default null) returns void
language plpgsql security definer set search_path = public as $$
declare
  f fixtures;
  me uuid := my_person_id();
begin
  select * into f from fixtures where id = p_fixture;
  if not found then raise exception 'Match not found.'; end if;
  if not is_admin() and (select status from seasons where id = f.season_id) <> 'active' then raise exception 'The season is not being played.'; end if;
  if (select count(*) from lineups where fixture_id = p_fixture) <> 2 then raise exception 'Both lineups must be in first.'; end if;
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

revoke execute on function submit_lineup, make_substitution, set_slots, report_result, import_roster, start_season from public, anon;
grant execute on function submit_lineup, make_substitution, set_slots, report_result, import_roster, start_season to authenticated;
grant execute on function is_admin, my_person_id, whoami, submitted_lineups to anon, authenticated;
revoke execute on function lineup_sequence_error from public, anon;
grant execute on function lineup_sequence_error to authenticated;

-- ---------------------------------------------------------------- registration and hosts (added 11 Dec 2026)
-- Safe to run more than once. Already part of schema.sql for new projects.
--   * A player registers with name, email, Lichess ID and Chess.com ID (Telegram username optional).
--   * One Lichess ID and one Chess.com ID map to at most one email address.
--     registration_conflicts() names precisely which ID is already registered.
--   * Hosts add and remove hosts. At least one host always remains.

alter table people add column if not exists chesscom text check (chesscom is null or chesscom = lower(chesscom));
create unique index if not exists people_chesscom_key on people (chesscom) where chesscom is not null;

-- Messages for each ID that is already registered with another email address. Empty = free to register.
-- Shows no email addresses. A roster entry without an email can be claimed by its player.
create or replace function registration_conflicts(p_email text, p_lichess text, p_chesscom text) returns text[]
language plpgsql stable security definer set search_path = public as $$
declare
  em text := lower(trim(coalesce(p_email, '')));
  li text := lower(trim(coalesce(p_lichess, '')));
  cc text := lower(trim(coalesce(p_chesscom, '')));
  pl uuid; pc uuid; owner_l text; owner_c text;
  msgs text[] := '{}';
begin
  select p.id, c.email into pl, owner_l from people p left join person_contacts c on c.person_id = p.id where p.lichess = li;
  select p.id, c.email into pc, owner_c from people p left join person_contacts c on c.person_id = p.id where p.chesscom = cc;
  if owner_l is not null and owner_l <> em then
    msgs := msgs || format('The Lichess ID "%s" is already registered with another email address.', li);
  end if;
  if owner_c is not null and owner_c <> em then
    msgs := msgs || format('The Chess.com ID "%s" is already registered with another email address.', cc);
  end if;
  if cardinality(msgs) = 0 and pl is not null and pc is not null and pl <> pc then
    msgs := msgs || format('The Chess.com ID "%s" is already registered to a different player than the Lichess ID "%s".', cc, li);
  end if;
  if exists (select 1 from person_contacts c join people p on p.id = c.person_id
             where c.email = em and (p.lichess <> li or (p.chesscom is not null and p.chesscom <> cc))) then
    msgs := msgs || 'This email address is already registered with a different Lichess or Chess.com ID.'::text;
  end if;
  return msgs;
end $$;

-- Registers the signed-in email as a player, or completes a roster entry that has no email yet.
create or replace function register_me(p_name text, p_lichess text, p_chesscom text, p_telegram text default null) returns uuid
language plpgsql volatile security definer set search_path = public as $$
declare
  em text := lower(auth.jwt() ->> 'email');
  li text := lower(trim(coalesce(p_lichess, '')));
  cc text := lower(trim(coalesce(p_chesscom, '')));
  tg text := nullif(ltrim(trim(coalesce(p_telegram, '')), '@'), '');
  msgs text[];
  pid uuid;
begin
  if em is null then raise exception 'Sign in first.'; end if;
  if trim(coalesce(p_name, '')) = '' then raise exception 'Enter your name.'; end if;
  if li !~ '^[a-z0-9_-]{2,30}$' then raise exception 'Enter a valid Lichess ID.'; end if;
  if cc !~ '^[a-z0-9_-]{3,25}$' then raise exception 'Enter a valid Chess.com ID.'; end if;
  if tg is not null and tg !~ '^[A-Za-z0-9_]{3,32}$' then raise exception 'Enter a valid Telegram username, or leave it empty.'; end if;
  msgs := registration_conflicts(em, li, cc);
  if cardinality(msgs) > 0 then raise exception '%', array_to_string(msgs, ' '); end if;
  select person_id into pid from person_contacts where email = em;
  if pid is null then select id into pid from people where lichess = li; end if;
  if pid is null then select id into pid from people where chesscom = cc; end if;
  if pid is null then
    insert into people (name, lichess, chesscom) values (trim(p_name), li, cc) returning id into pid;
  else
    update people set name = trim(p_name), lichess = li, chesscom = cc where id = pid;
  end if;
  insert into person_contacts (person_id, email, telegram) values (pid, em, tg)
  on conflict (person_id) do update set email = excluded.email, telegram = coalesce(excluded.telegram, person_contacts.telegram);
  return pid;
end $$;

-- At least one host must remain.
create or replace function guard_hosts() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if (select count(*) from hosts) <= 1 then raise exception 'Keep at least one host.'; end if;
  return old;
end $$;
drop trigger if exists guard_hosts on hosts;
create trigger guard_hosts before delete on hosts for each row execute function guard_hosts();

revoke execute on function register_me from public, anon;
grant execute on function register_me to authenticated;
grant execute on function registration_conflicts to anon, authenticated;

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
