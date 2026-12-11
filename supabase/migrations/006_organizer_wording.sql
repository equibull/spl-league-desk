-- 006: the 3 permanent hosts are now called "organizers" (user decision, 11 Dec 2026).
-- Only the messages change. The column stays hosts.permanent; is_admin() is still "organizer".
create or replace function guard_hosts() returns trigger
language plpgsql set search_path = public as $$
declare
  app boolean := current_user in ('anon', 'authenticated');
begin
  if tg_op = 'INSERT' then
    if new.permanent and app then raise exception 'Only the database owner can add an organizer.'; end if;
    if new.season_id is null and app then raise exception 'Pick the season for this host. Only organizers work in every season.'; end if;
    return new;
  end if;
  if tg_op = 'UPDATE' then
    if (old.permanent or new.permanent) and app then raise exception '% is an organizer. Only the database owner can change it.', old.email; end if;
    if new.season_id is null and app then raise exception 'Pick the season for this host. Only organizers work in every season.'; end if;
    return new;
  end if;
  if old.permanent then raise exception '% is an organizer and cannot be removed.', old.email; end if;
  if old.season_id is null and (select count(*) from hosts where season_id is null) <= 1 then
    raise exception 'Keep at least one organizer.';
  end if;
  return old;
end $$;

-- A player who left the team cannot be its captain (Test Season 3 finding, 11 Dec 2026).
create or replace function guard_captain() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.captain_id is not null and not exists (
       select 1 from season_players where team_id = new.id and person_id = new.captain_id and left_round is null) then
    raise exception 'The captain must be a player on the team. A player who left cannot be captain.';
  end if;
  return new;
end $$;

-- A replacement added after the leaver left plays from the first round that is not closed; closed rounds stay as played.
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
  v_join int;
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
  -- A replacement added after the leaver left plays from the first round that is not closed.
  v_join := coalesce((select min(round) from rounds where season_id = p_season and round >= v_from and not closed),
                     (select max(round) + 1 from rounds where season_id = p_season and round >= v_from), v_from);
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
    insert into season_players (season_id, person_id, team_id, pot, joined_round) values (p_season, pid, sp.team_id, sp.pot, v_join);
    for l in select l2.fixture_id, l2.boards, f.home_team from lineups l2 join fixtures f on f.id = l2.fixture_id
             where f.season_id = p_season and l2.team_id = sp.team_id and f.round >= v_join and p_out = any (l2.boards) loop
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
