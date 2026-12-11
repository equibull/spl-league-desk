-- 007: minimum games per board for every player in the league phase (user rule, 11 Dec 2026).
-- Set when the season is created; fixed once the season starts. 0 = no minimum.
-- A replacement takes over the boards that the player he replaced already played (js/rules.js coverage);
-- lineups and results stay recorded against each player separately.
alter table seasons add column if not exists board_min int not null default 1 check (board_min between 0 and 9);

create or replace function guard_board_min() returns trigger
language plpgsql set search_path = public as $$
begin
  if new.board_min is distinct from old.board_min and old.status <> 'setup' then
    raise exception 'The minimum games per board is fixed once the season starts.';
  end if;
  return new;
end $$;
drop trigger if exists guard_board_min on seasons;
create trigger guard_board_min before update of board_min on seasons for each row execute function guard_board_min();
