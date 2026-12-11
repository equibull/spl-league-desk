// Season hosts and player replacement (migration 005), in PGlite.
import { PGlite } from '@electric-sql/pglite';
import fs from 'fs';
const db = new PGlite();
let pass = 0, fail = 0;
const ok = (n, c, d = '') => { if (c) { pass++; console.log('PASS ' + n); } else { fail++; console.log('FAIL ' + n + ' ' + d); } };
const q = async (sql, p) => (await db.query(sql, p)).rows;
const su = async () => { await db.exec('reset role'); await db.exec("select set_config('request.jwt.claims','',false)"); };
const as = async (email) => { await db.exec('reset role'); await db.exec('set role authenticated'); await db.query("select set_config('request.jwt.claims',$1,false)", [JSON.stringify({ email })]); };
const err = async (sql, p) => { try { await db.query(sql, p); return null; } catch (e) { return e.message; } };
const expectErr = async (n, sql, p, re) => { const m = await err(sql, p); ok(n, m !== null && (!re || re.test(m)), 'got: ' + m); };
const expectOk = async (n, sql, p) => { const m = await err(sql, p); ok(n, m === null, 'got: ' + m); };

await db.exec(`
create role anon nologin; create role authenticated nologin;
grant usage on schema public to anon, authenticated;
alter default privileges in schema public grant select,insert,update,delete on tables to anon, authenticated;
alter default privileges in schema public grant usage,select on sequences to anon, authenticated;
create schema auth;
create function auth.jwt() returns jsonb language sql stable as $$ select coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb $$;
grant usage on schema auth to anon, authenticated;
grant execute on function auth.jwt() to anon, authenticated;
`);
await db.exec(fs.readFileSync(new URL('../supabase/schema.sql', import.meta.url), 'utf8'));

const PH = 'perm@x.com', SH = 'season2host@x.com';
await db.exec(`insert into hosts (email, permanent) values ('${PH}', true)`);

// Two seasons (board minimum 0: 4 teams give only 3 league matches), 4 teams of 6 each. Captain = player 1. Pots A B A C D C.
const roster = tag => { const rows = []; for (let t = 1; t <= 4; t++) for (let k = 1; k <= 6; k++)
  rows.push({ team: 'Team ' + t, name: `${tag}${t}_${k}`, lichess: `${tag}${t}_${k}`, pot: ['A', 'B', 'A', 'C', 'D', 'C'][k - 1], email: `${tag}${t}_${k}@x.com`, captain: k === 1 }); return rows; };
await as(PH);
await db.exec("insert into seasons (name, slug, board_min) values ('S1','s1',0), ('S2','s2',0)");
const [s1, s2] = [(await q("select id from seasons where slug='s1'"))[0].id, (await q("select id from seasons where slug='s2'"))[0].id];
await expectOk('permanent host imports S1', 'select import_roster($1,$2::jsonb)', [s1, JSON.stringify(roster('a'))]);

// ---- season hosts
await expectOk('permanent host adds a season host for S2', 'insert into hosts (email, season_id) values ($1,$2)', [SH, s2]);
await as(SH);
ok('season host is not an all-season host', (await q('select is_admin() a'))[0].a === false);
ok('season host is host of S2 only', (await q('select is_host($1) a, is_host($2) b', [s2, s1]))[0].a === true && (await q('select is_host($1) b', [s1]))[0].b === false);
ok('whoami lists the host season', JSON.stringify((await q('select whoami() w'))[0].w.host_seasons) === JSON.stringify([s2]));
{ const m = await err("insert into seasons (name, slug) values ('S3','s3')"); ok('season host cannot create a season', m !== null, 'got: ' + m); }
await expectErr('season host cannot import the S1 roster', 'select import_roster($1,$2::jsonb)', [s1, JSON.stringify(roster('b'))], /Only hosts/);
await expectOk('season host imports the S2 roster', 'select import_roster($1,$2::jsonb)', [s2, JSON.stringify(roster('c'))]);
{ const n = (await q("update teams set name = name || 'x' where season_id = $1 returning id", [s1])).length; ok('season host cannot change S1 teams', n === 0); }
{ const n = (await q("update seasons set notes = 'x' where id = $1 returning id", [s2])).length; ok('season host changes S2 settings', n === 1); }
{ const n = (await q("update seasons set notes = 'x' where id = $1 returning id", [s1])).length; ok('season host cannot change S1 settings', n === 0); }
{ const m = await err('insert into hosts (email, season_id) values ($1,$2)', ['other@x.com', s2]); ok('season host cannot add hosts', m !== null, 'got: ' + m); }
ok('season host sees the hosts of S2', (await q('select email from hosts')).map(x => x.email).join() === SH);
ok('season host reads S2 contacts', (await q("select count(*)::int c from person_contacts where email like 'c%'"))[0].c === 24);
ok('season host does not read S1 contacts', (await q("select count(*)::int c from person_contacts where email like 'a%'"))[0].c === 0);

// S1 in progress (permanent host); S2 fixtures by the season host: 3 rounds, all deadlines in the future.
const fixtures = async (sid) => {
  const t = (await q('select id from teams where season_id=$1 order by name', [sid])).map(x => x.id);
  const pairs = [[[0, 3], [1, 2]], [[0, 2], [3, 1]], [[0, 1], [2, 3]]];
  for (let r = 0; r < 3; r++) {
    await db.query('insert into rounds (season_id, round, day1, day2) values ($1,$2,current_date + $3::int,current_date + $4::int)', [sid, r, 10 + 2 * r, 11 + 2 * r]);
    for (let i = 0; i < 2; i++) await db.query('insert into fixtures (season_id,round,slot,home_team,away_team) values ($1,$2,$3,$4,$5)', [sid, r, i, t[pairs[r][i][0]], t[pairs[r][i][1]]]);
  }
  return t;
};
await as(PH);
await fixtures(s1);
await expectOk('permanent host starts S1', 'select start_season($1)', [s1]);
await as(SH);
const T = await fixtures(s2);
const fx1 = (await q('select id from fixtures where season_id=$1 and round=0 and slot=0', [s1]))[0].id;
await expectErr('season host cannot send an S1 lineup', 'select submit_lineup($1,(select home_team from fixtures where id=$1),$2::uuid[])', [fx1, '{}'], /captain or a host/);
await expectOk('season host starts S2 (completes S1)', 'select start_season($1)', [s2]);
await su();
ok('S1 completed, S2 in progress', (await q('select status from seasons where id=$1', [s1]))[0].status === 'completed' && (await q('select status from seasons where id=$1', [s2]))[0].status === 'active');

// ---- replacement in S2: Team 1 player c1_2 (pot B) leaves.
const pid = async li => (await q('select id from people where lichess=$1', [li]))[0]?.id;
const P = {}; for (let t = 1; t <= 4; t++) for (let k = 1; k <= 6; k++) P[`${t}_${k}`] = await pid(`c${t}_${k}`);
const fx = async (r, team) => (await q('select id, home_team h from fixtures where season_id=$1 and round=$2 and $3 in (home_team, away_team)', [s2, r, team]))[0];
const X = P['1_2'];
await as(SH);
// Team 1 lineups for rounds 1 and 2 (0-based 0 and 1), X on board 2. Opponent lineups for round 1.
const f0 = await fx(0, T[0]), f1 = await fx(1, T[0]), f2 = await fx(2, T[0]);
const opp0 = f0.h === T[0] ? (await q('select away_team a from fixtures where id=$1', [f0.id]))[0].a : f0.h;
const oppN = (await q('select name from teams where id=$1', [opp0]))[0].name.split(' ')[1];
await expectOk('host sends Team 1 R1 lineup', 'select submit_lineup($1,$2,$3::uuid[])', [f0.id, T[0], `{${P['1_1']},${X},${P['1_4']},${P['1_5']}}`]);
await expectOk('host sends opponent R1 lineup', 'select submit_lineup($1,$2,$3::uuid[])', [f0.id, opp0, `{${P[oppN + '_1']},${P[oppN + '_2']},${P[oppN + '_4']},${P[oppN + '_5']}}`]);
await expectOk('host sends Team 1 R2 lineup', 'select submit_lineup($1,$2,$3::uuid[])', [f1.id, T[0], `{${P['1_3']},${X},${P['1_6']},${P['1_4']}}`]);
await expectOk('R1 board 2 result', "select report_result($1,1,'H')", [f0.id]);
await db.query("insert into slots (fixture_id, board, side, times) values ($1,1,$2,'{\"1 19:00\"}')", [f1.id, f1.h === T[0] ? 'h' : 'a']);

await as('c1_1@x.com');
await expectErr('a captain cannot replace a player', "select replace_player($1,$2,'withdrew',1,'New','newguy')", [s2, X], /Only a host/);
await as(SH);
await expectErr('replacement from a round where the leaver has a result is refused', "select replace_player($1,$2,'disqualified',0,'New','newguy')", [s2, X], /has a result/);
await expectErr('a reason is required', "select replace_player($1,$2,'bored',1,'New','newguy')", [s2, X], /reason/);
await expectErr('replacement already in the season is refused', "select replace_player($1,$2,'disqualified',1,'Dup',$3)", [s2, X, 'c2_2'], /already plays/);
await expectOk('season host replaces X from R2 (disqualified)', "select replace_player($1,$2,'disqualified',1,'New Guy','NewGuy','newguy@x.com')", [s2, X]);
const Y = await pid('newguy');
await su();
ok('replacement is on Team 1 with pot B from R2', JSON.stringify((await q('select team_id, pot, joined_round from season_players where season_id=$1 and person_id=$2', [s2, Y]))[0]) === JSON.stringify({ team_id: T[0], pot: 'B', joined_round: 1 }));
ok('X left from R2, disqualified', JSON.stringify((await q('select left_round, left_reason from season_players where season_id=$1 and person_id=$2', [s2, X]))[0]) === JSON.stringify({ left_round: 1, left_reason: 'disqualified' }));
ok('R1 lineup and result keep X', (await q('select boards[2] b from lineups where fixture_id=$1 and team_id=$2', [f0.id, T[0]]))[0].b === X && (await q('select outcome from results where fixture_id=$1 and board=1', [f0.id]))[0].outcome === 'H');
ok('R2 lineup has Y on board 2', (await q('select boards[2] b from lineups where fixture_id=$1 and team_id=$2', [f1.id, T[0]]))[0].b === Y);
ok("X's R2 time slots are cleared", (await q('select count(*)::int c from slots where fixture_id=$1 and board=1', [f1.id]))[0].c === 0);
ok('replacement is recorded', (await q('select count(*)::int c from replacements where season_id=$1 and out_person=$2 and in_person=$3', [s2, X, Y]))[0].c === 1);
ok('replacement email stored', (await q('select email from person_contacts where person_id=$1', [Y]))[0].email === 'newguy@x.com');
ok('no substitution used', (await q('select count(*)::int c from substitutions'))[0].c === 0);
await as('c1_1@x.com');
await expectErr('captain cannot pick X in R3', 'select submit_lineup($1,$2,$3::uuid[])', [f2.id, T[0], `{${P['1_1']},${X},${P['1_4']},${P['1_5']}}`], /does not play for the team/);
await expectOk('captain picks Y in R3', 'select submit_lineup($1,$2,$3::uuid[])', [f2.id, T[0], `{${P['1_1']},${Y},${P['1_4']},${P['1_5']}}`]);
await as(SH);
await expectErr('X cannot be replaced twice', "select replace_player($1,$2,'disqualified',1,'Other','other1')", [s2, X], /already has a replacement/);

// ---- captain withdraws without a replacement; replacement added later.
const C = P['1_1'];
await expectOk('captain withdraws (no replacement yet)', "select replace_player($1,$2,'withdrew',2)", [s2, C]);
await su();
ok('team has no captain now', (await q('select captain_id from teams where id=$1', [T[0]]))[0].captain_id === null);
ok('R3 lineup still lists the leaver until the replacement comes', (await q('select boards[1] b from lineups where fixture_id=$1 and team_id=$2', [f2.id, T[0]]))[0].b === C);
await as(SH);
await expectOk('replacement added later', "select replace_player($1,$2,'withdrew',null,'Late Sub','latesub')", [s2, C]);
const Z = await pid('latesub');
await su();
ok('late replacement plays from R3 with pot A', JSON.stringify((await q('select pot, joined_round from season_players where person_id=$1', [Z]))[0]) === JSON.stringify({ pot: 'A', joined_round: 2 }));
ok('R3 lineup has the late replacement on board 1', (await q('select boards[1] b from lineups where fixture_id=$1 and team_id=$2', [f2.id, T[0]]))[0].b === Z);
ok('one replacement row per leaver', (await q('select count(*)::int c from replacements where season_id=$1', [s2]))[0].c === 2);
await as(SH);
await expectErr('Z cannot play R2 (joined in R3)', 'select submit_lineup($1,$2,$3::uuid[])', [f1.id, T[0], `{${Z},${Y},${P['1_6']},${P['1_4']}}`], /does not play for the team/);

// ---- anyone reads replacements; another season's host cannot replace.
await as('a1_1@x.com');
ok('a player reads the replacements', (await q('select count(*)::int c from replacements'))[0].c === 2);
await su(); await db.query("insert into hosts (email, season_id) values ('s1host@x.com', $1)", [s1]);
await as('s1host@x.com');
await expectErr('S1 host cannot replace in S2', "select replace_player($1,$2,'withdrew',2,'A','aaa1')", [s2, P['2_3']], /Only a host of this season/);

console.log(`\nTOTAL ${pass + fail}  PASS ${pass}  FAIL ${fail}`);
if (fail) process.exit(1);
