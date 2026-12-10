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
