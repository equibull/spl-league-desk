import test from 'node:test';
import assert from 'node:assert/strict';
import { parseResults } from '../bot/parse.mjs';
import { decide, buildPairings, ist } from '../bot/bot.mjs';

const F1 = 'f1', T1 = 't1', T2 = 't2';
const people = [
  { id: 'h0', name: 'Aarav', lichess: 'aarav99' }, { id: 'h1', name: 'Bela Rao', lichess: 'bela_b' },
  { id: 'h2', name: 'Chen', lichess: 'chen88' }, { id: 'h3', name: 'Dev', lichess: 'dev_d' },
  { id: 'a0', name: 'Neha', lichess: 'nehaq' }, { id: 'a1', name: 'Omar', lichess: 'omar_o' },
  { id: 'a2', name: 'Pia', lichess: 'pia_p' }, { id: 'a3', name: 'Quin', lichess: 'quin_q' },
];
const contacts = [{ person_id: 'h0', telegram: 'aaravt' }, { person_id: 'a0', telegram: 'nehat' }];
const base = () => ({
  season: { id: 's1', name: 'S', status: 'active' },
  round: { season_id: 's1', round: 0, day1: '2026-12-13', day2: '2026-12-14', closed: false },
  fixtures: [{ id: F1, slot: 0, home_team: T1, away_team: T2, colour: 1 }],
  teams: [{ id: T1, name: 'Rook Lift' }, { id: T2, name: 'Pawn Storm' }],
  lineups: [
    { fixture_id: F1, team_id: T1, boards: ['h0', 'h1', 'h2', 'h3'] },
    { fixture_id: F1, team_id: T2, boards: ['a0', 'a1', 'a2', 'a3'] },
  ],
  people, contacts, slots: [], results: [], updates: [], sent: [],
  chatId: '-100', now: new Date('2026-12-13T12:00:00Z'),
});
const P = buildPairings(base());
const parse = t => parseResults(t, P);
const one = t => { const r = parse(t).results; assert.equal(r.length, 1, t); return r[0]; };

// IST helpers: 23:50 IST on 14 Dec = 18:20 UTC; 00:10 IST on 15 Dec = 18:40 UTC on 14 Dec.
const upd = (id, iso, text, chat = -100) => ({ update_id: id, message: { message_id: id, date: Date.parse(iso) / 1000, chat: { id: chat }, text } });

test('pairings: colours and sides', () => {
  assert.equal(P.length, 4);
  assert.deepEqual(P.map(p => p.homeWhite), [true, false, false, true]);
});

test('parser: lichess names, case-insensitive, optional @', () => {
  assert.deepEqual(one('Aarav99 1-0 NEHAQ'), { fixtureId: F1, board: 0, outcome: 'H', p1: 'h0', p2: 'a0' });
  assert.equal(one('@aarav99 1-0 @nehaq').outcome, 'H');
});

test('parser: full names and verbs', () => {
  assert.equal(one('Bela Rao beat Omar').outcome, 'H');
  assert.equal(one('Omar beats Bela Rao').outcome, 'A');
  assert.equal(one('Pia lost to Chen').outcome, 'H');
  assert.equal(one('Chen loses to Pia').outcome, 'A');
  assert.equal(one('Dev won against Quin').outcome, 'H');
  assert.equal(one('Quin wins against Dev').outcome, 'A');
  assert.equal(one('Dev won vs Quin').outcome, 'H');
});

test('parser: ambiguous full name is skipped, lichess still works', () => {
  const ps = P.map(p => ({ ...p }));
  const sam1 = { id: 'x1', name: 'Sam', lichess: 'sam_one', telegram: null };
  const sam2 = { id: 'x2', name: 'Sam', lichess: 'sam_two', telegram: null };
  const pr = [{ fixtureId: 'f9', board: 0, home: sam1, away: P[0].away, homeTeam: 'A', awayTeam: 'B', homeWhite: true },
    { fixtureId: 'f8', board: 1, home: P[0].home, away: sam2, homeTeam: 'A', awayTeam: 'B', homeWhite: true }];
  assert.equal(parseResults('Sam 1-0 Neha', pr).results.length, 0);
  assert.equal(parseResults('sam_one 1-0 Neha', pr).results.length, 1);
  assert.ok(ps.length);
});

test('parser: @telegram usernames', () => {
  assert.equal(one('@aaravt 0-1 @nehat').outcome, 'A');
  assert.equal(parse('aaravt 1-0 nehat').results.length, 0); // telegram needs @
});

test('parser: multi-line message with four results', () => {
  const r = parse('aarav99 1-0 nehaq\nomar_o 0-1 bela_b\nchen88 1/2-1/2 pia_p\nQuin drew Dev').results;
  assert.deepEqual(r.map(x => [x.board, x.outcome]), [[0, 'H'], [1, 'H'], [2, 'D'], [3, 'D']]);
});

test('parser: reversed order', () => {
  assert.equal(one('nehaq 0-1 aarav99').outcome, 'H');
  assert.equal(one('nehaq 1-0 aarav99').outcome, 'A');
});

test('parser: all tokens', () => {
  for (const t of ['1-0', '1–0', '1:0']) assert.equal(one(`aarav99 ${t} nehaq`).outcome, 'H', t);
  for (const t of ['0-1', '0–1', '0:1']) assert.equal(one(`aarav99 ${t} nehaq`).outcome, 'A', t);
  for (const t of ['½-½', '1/2-1/2', '0.5-0.5', '½–½']) assert.equal(one(`aarav99 ${t} nehaq`).outcome, 'D', t);
  for (const w of ['draw', 'drawn', 'drew']) assert.equal(one(`aarav99 ${w} nehaq`).outcome, 'D', w);
  assert.equal(one('aarav99 beat nehaq').outcome, 'H');
});

test('parser: pair that is not a pairing is ignored', () => {
  const r = parse('aarav99 1-0 omar_o');
  assert.equal(r.results.length, 0);
  assert.equal(r.looksLikeResult, true);
  assert.equal(parse('aarav99 1-0 bela_b').results.length, 0); // same team
});

test('parser: no token is ignored; token with no player is not result-like', () => {
  const a = parse('aarav99 nehaq see you at 8');
  assert.equal(a.results.length, 0);
  assert.equal(a.looksLikeResult, false);
  assert.equal(parse('score was 1-0 yesterday').looksLikeResult, false);
  assert.equal(parse('aarav99 1-0 nehaq 1-0 omar_o').results.length, 0); // three players
});

test('ist conversion', () => {
  assert.equal(ist(Date.parse('2026-12-14T18:40:00Z')).date, '2026-12-15');
  assert.equal(ist(Date.parse('2026-12-14T18:20:00Z')).date, '2026-12-14');
  assert.equal(ist(Date.parse('2026-12-13T03:30:00Z')).min, 9 * 60);
});

test('date filter: 22:50 IST day2 kept, 23:10 IST day2 dropped (cutoff), day0 dropped', () => {
  const d = base();
  d.now = new Date('2026-12-14T18:30:00Z');
  d.updates = [
    upd(1, '2026-12-14T17:20:00Z', 'aarav99 1-0 nehaq'),
    upd(2, '2026-12-14T17:40:00Z', 'omar_o 0-1 bela_b'),
    upd(3, '2026-12-12T10:00:00Z', 'chen88 1-0 pia_p'),
    upd(4, '2026-12-13T10:00:00Z', 'dev_d 1-0 quin_q', -999),
  ];
  const rows = decide(d).actions.filter(a => a.type === 'result').map(a => a.row);
  assert.equal(rows.length, 1);
  assert.deepEqual([rows[0].board, rows[0].outcome, rows[0].source, rows[0].reported_by], [0, 'H', 'telegram', null]);
});

test('recording: reply text, note truncation, no duplicate for same result', () => {
  const d = base();
  d.updates = [upd(1, '2026-12-13T10:00:00Z', 'omar_o 0-1 bela_b ' + 'x'.repeat(300))];
  let acts = decide(d).actions;
  assert.equal(acts[0].row.note.length, 200);
  assert.equal(acts[1].text, 'Recorded: Round 1, Rook Lift v Pawn Storm, B2: Bela Rao 1–0 Omar');
  assert.equal(acts[1].replyTo, 1);
  d.results = [{ fixture_id: F1, board: 1, outcome: 'H' }];
  acts = decide(d).actions.filter(a => a.type === 'result' || (a.type === 'send' && a.replyTo));
  assert.equal(acts.length, 0);
  d.results = [{ fixture_id: F1, board: 1, outcome: 'A' }]; // different -> overwritten
  assert.equal(decide(d).actions.filter(a => a.type === 'result').length, 1);
});

test('usage hint when result-like but unmatched', () => {
  const d = base();
  d.updates = [upd(1, '2026-12-13T10:00:00Z', 'aarav99 1-0 omar_o'), upd(2, '2026-12-13T10:01:00Z', 'good luck all, 1-0 is my fav')];
  const sends = decide(d).actions.filter(a => a.type === 'send' && a.replyTo);
  assert.equal(sends.length, 1);
  assert.match(sends[0].text, /^I could not match this to a Round 1 pairing\. Post: /);
});

test('no writes for closed round, completed season, or no round', () => {
  for (const mut of [d => (d.round.closed = true), d => (d.season.status = 'completed'), d => (d.round = null)]) {
    const d = base();
    d.updates = [upd(1, '2026-12-13T10:00:00Z', 'aarav99 1-0 nehaq')];
    mut(d);
    assert.deepEqual(decide(d).actions, []);
  }
});

const K = (date, hh) => `summary:s1:0:${date}:${hh}`;
const sendsOf = d => decide(d).actions.filter(a => a.type === 'send' && !a.replyTo);
const slotsAt = (board, t) => [
  { fixture_id: F1, board, side: 'h', times: [t] }, { fixture_id: F1, board, side: 'a', times: [t] },
];

test('scorecard: not before 09:00 IST, once per slot, new slot posts again, day 3 silent', () => {
  const d = base();
  d.now = new Date('2026-12-13T03:29:00Z'); // 08:59 IST
  assert.equal(decide(d).actions.length, 0);
  d.now = new Date('2026-12-13T03:30:00Z'); // 09:00 IST
  const a = decide(d).actions;
  assert.equal(a.length, 1);
  assert.match(a[0].text, /^Round 1 scorecard, day 1 of 2 \(\w{3} 13 Dec, 09:00 IST\)\n/);
  assert.match(a[0].text, /Rook Lift 0–0 Pawn Storm/);
  assert.match(a[0].text, /B1 @aaravt \(W\) v @nehat \(B\) · no agreed time yet/);
  assert.match(a[0].text, /B2 Bela Rao \(B\) v Omar \(W\)/);
  assert.match(a[0].text, /Post results here as: lichessname 1-0 lichessname$/);
  assert.deepEqual(a[0].logKeys, [K('2026-12-13', '09')]);
  d.sent = a[0].logKeys;
  d.now = new Date('2026-12-13T05:00:00Z'); // 10:30 IST, same slot, re-run
  assert.equal(decide(d).actions.length, 0);
  d.now = new Date('2026-12-13T06:30:00Z'); // 12:00 IST, next slot
  assert.deepEqual(decide(d).actions[0].logKeys, [K('2026-12-13', '12')]);
  d.now = new Date('2026-12-13T15:30:00Z'); // 21:00 IST
  assert.deepEqual(decide(d).actions[0].logKeys, [K('2026-12-13', '21')]);
  d.now = new Date('2026-12-14T05:00:00Z');
  assert.match(decide(d).actions[0].text, /day 2 of 2/);
  d.now = new Date('2026-12-15T05:00:00Z'); // not a playing day, nothing recorded
  assert.equal(decide(d).actions.length, 0);
});

test('scorecard: lineups pending, times, played results and match score', () => {
  const d = base();
  d.lineups = [d.lineups[0]];
  d.now = new Date('2026-12-13T04:00:00Z');
  assert.match(decide(d).actions[0].text, /Rook Lift v Pawn Storm: lineups pending/);
  const e = base();
  e.now = new Date('2026-12-13T04:00:00Z');
  e.slots = [
    { fixture_id: F1, board: 0, side: 'h', times: ['1 20:00', '1 21:00', '2 19:00'] },
    { fixture_id: F1, board: 0, side: 'a', times: ['1 20:10', '1 22:00', '2 18:00'] },
    ...slotsAt(2, '2 19:30'),
  ];
  e.results = [{ fixture_id: F1, board: 1, outcome: 'D' }, { fixture_id: F1, board: 3, outcome: 'H' }];
  const t = decide(e).actions[0].text;
  assert.match(t, /Rook Lift 4\.25–1\.75 Pawn Storm/); // B2 draw 1.75 each, B4 win 2.5
  assert.match(t, /B1 .* · 20:10 today/);
  assert.match(t, /B2 .* · played: ½–½/);
  assert.match(t, /B3 .* · day 2 at 19:30/);
  assert.match(t, /B4 .* · played: 1–0/);
});

test('scorecard: morning after day 2 posts only when results were recorded', () => {
  const d = base();
  d.now = new Date('2026-12-15T03:30:00Z'); // 09:00 IST on 15 Dec
  assert.equal(decide(d).actions.length, 0);
  // message at 22:00 IST on day 2 (16:30 UTC), recorded by the next morning's run
  d.updates = [upd(1, '2026-12-14T16:30:00Z', 'aarav99 1-0 nehaq')];
  const a = decide(d).actions;
  assert.deepEqual(a.map(x => x.type), ['result', 'send', 'send']);
  assert.match(a[2].text, /^Round 1 scorecard, results recorded after day 2/);
  assert.match(a[2].text, /Rook Lift 4–0 Pawn Storm/);
  assert.deepEqual(a[2].logKeys, [K('2026-12-15', '09')]);
  d.updates = [upd(2, '2026-12-14T17:40:00Z', 'aarav99 1-0 nehaq')]; // after 23:00 cutoff
  assert.equal(decide(d).actions.length, 0);
  d.round.closed = true; // closed round: nothing
  d.updates = [upd(1, '2026-12-14T16:30:00Z', 'aarav99 1-0 nehaq')];
  assert.equal(decide(d).actions.length, 0);
});

const rem = d => decide(d).actions.filter(a => a.type === 'send' && a.text.startsWith('Starting within 3 hours'));

const remindBase = () => {
  const d = base();
  d.slots = [...slotsAt(0, '1 20:00'), ...slotsAt(1, '1 20:00'), ...slotsAt(2, '2 20:00')];
  d.results = [{ fixture_id: F1, board: 1, outcome: 'H' }];
  return d;
};

test('reminder: 3-hour window includes 180 min, excludes 181 min and started games', () => {
  const d = remindBase();
  d.now = new Date('2026-12-13T11:29:00Z'); // 16:59 IST, 181 min before
  assert.equal(rem(d).length, 0);
  d.now = new Date('2026-12-13T11:30:00Z'); // 17:00 IST, 180 min before
  const a = rem(d);
  assert.equal(a.length, 1);
  assert.equal(a[0].text, 'Starting within 3 hours:\nB1 @aaravt v @nehat (Rook Lift v Pawn Storm) · 20:00 IST');
  assert.deepEqual(a[0].logKeys, [`remind:${F1}:0`]);
  d.now = new Date('2026-12-13T14:31:00Z'); // 20:01 IST, already started
  assert.equal(rem(d).length, 0);
  d.now = new Date('2026-12-13T14:30:00Z'); // 20:00 IST, 0 min before
  assert.equal(rem(d).length, 1);
});

test('reminder: no tag for a game with a result, even a result recorded in the same run', () => {
  const d = remindBase();
  d.now = new Date('2026-12-13T14:00:00Z'); // 19:30 IST
  assert.doesNotMatch(rem(d)[0].text, /B2/);
  d.results = [];
  d.updates = [upd(1, '2026-12-13T13:00:00Z', 'omar_o 0-1 bela_b')]; // B2 recorded now
  assert.doesNotMatch(rem(d)[0].text, /B2/);
  d.results = [{ fixture_id: F1, board: 0, outcome: 'D' }, { fixture_id: F1, board: 1, outcome: 'H' }];
  d.updates = [];
  assert.equal(rem(d).length, 0); // no games left to remind
});

test('reminder: @username when known, plain name when not', () => {
  const d = remindBase();
  d.slots = slotsAt(0, '1 20:00').concat(slotsAt(2, '1 20:30'));
  d.results = [];
  d.now = new Date('2026-12-13T14:00:00Z');
  const t = rem(d)[0].text;
  assert.match(t, /^B1 @aaravt v @nehat /m);
  assert.match(t, /^B3 Chen v Pia /m);
  assert.ok(!t.includes('@Chen') && !t.includes('@Pia'));
  assert.match(t, /· 20:30 IST$/m);
});

test('reminder: one message per run, not repeated for the same game', () => {
  const d = remindBase();
  d.results = [];
  d.slots = slotsAt(0, '1 20:00').concat(slotsAt(1, '1 20:30'));
  d.now = new Date('2026-12-13T14:00:00Z');
  const a = rem(d);
  assert.equal(a.length, 1);
  assert.deepEqual(a[0].logKeys, [`remind:${F1}:0`, `remind:${F1}:1`]);
  d.sent = [...d.sent, ...a[0].logKeys];
  assert.equal(rem(d).length, 0);
  d.sent = [`remind:${F1}:0`]; // only B1 already reminded
  const b = rem(d);
  assert.equal(b.length, 1);
  assert.deepEqual(b[0].logKeys, [`remind:${F1}:1`]);
});

// ---- mock rounds
import { activeRound } from '../bot/bot.mjs';
test('activeRound: upcoming season uses mock rounds only', () => {
  const rounds = [{ round: 0, closed: false }, { round: -100, closed: true }, { round: -99, closed: false }];
  assert.equal(activeRound(rounds, 'setup').round, -99);
  assert.equal(activeRound([{ round: 0, closed: false }], 'setup'), null);
  assert.equal(activeRound(rounds, 'active').round, -99);
});
test('mock round in an upcoming season: scorecard says Mock round 1; empty boards are skipped', () => {
  const d = base();
  d.season.status = 'setup';
  d.round.round = -100;
  d.lineups[0].boards = ['h0', 'h1', 'h2', null];
  const t = decide(d).actions.find(a => a.type === 'send').text;
  assert.match(t, /^Mock round 1 scorecard/);
  assert.doesNotMatch(t, /B4 /);
  assert.match(t, /B1 @aaravt/);
});
test('league round of an upcoming season: no actions', () => {
  const d = base();
  d.season.status = 'setup';
  assert.deepEqual(decide(d).actions, []);
});

test('scorecard: names the resting team (odd number of teams) and handles 6-board lineups', () => {
  const d = base();
  d.now = new Date('2026-12-13T03:30:00Z');
  d.allTeams = [...d.teams, { id: 't3', name: 'Castle Crew' }];
  assert.match(decide(d).actions[0].text, /\n\nRests: Castle Crew\n\nPost results here/);
  const d6 = base();
  d6.now = new Date('2026-12-13T03:30:00Z');
  d6.people = [...people, { id: 'h4', name: 'Eli', lichess: 'eli_e' }, { id: 'h5', name: 'Finn', lichess: 'finn_f' }, { id: 'a4', name: 'Rui', lichess: 'rui_r' }, { id: 'a5', name: 'Sol', lichess: 'sol_s' }];
  d6.lineups = [{ fixture_id: F1, team_id: T1, boards: ['h0', 'h1', 'h2', 'h3', 'h4', 'h5'] }, { fixture_id: F1, team_id: T2, boards: ['a0', 'a1', 'a2', 'a3', 'a4', 'a5'] }];
  const t = decide(d6).actions[0].text;
  assert.match(t, /B6 Finn \(W\) v Sol \(B\)/);
  assert.match(t, /B5 Eli \(B\) v Rui \(W\)/);
  assert.doesNotMatch(t, /Rests:/);
});

test('scorecard: match score in board points, not games (same as the app)', () => {
  const d = base();
  d.now = new Date('2026-12-13T03:30:00Z');
  d.results = [{ fixture_id: F1, board: 0, outcome: 'A' }, { fixture_id: F1, board: 1, outcome: 'H' },
    { fixture_id: F1, board: 2, outcome: 'D' }, { fixture_id: F1, board: 3, outcome: 'D' }];
  assert.match(decide(d).actions[0].text, /Rook Lift 6\.25–6\.75 Pawn Storm/); // 2–2 in games
  const s = base();
  s.now = d.now; s.results = d.results; s.season.board_points = [5, 4, 3, 2];
  assert.match(decide(s).actions[0].text, /Rook Lift 6\.5–7\.5 Pawn Storm/); // the season's own points
  const p = base();
  p.now = d.now; p.round.round = 101; p.results = d.results;
  p.season.playoff_board_points = [6, 5.5, 5, 4.5, 4, 3.5];
  assert.match(decide(p).actions[0].text, /10\.25–10\.75/); // playoff points: 5.5 + 2.5 + 2.25 v 6 + 2.5 + 2.25
});
