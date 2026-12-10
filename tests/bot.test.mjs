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

test('summary: not before 09:00 IST, once per date, again on next playing day', () => {
  const d = base();
  d.now = new Date('2026-12-13T03:29:00Z'); // 08:59 IST
  assert.equal(decide(d).actions.length, 0);
  d.now = new Date('2026-12-13T03:30:00Z'); // 09:00 IST
  const a = decide(d).actions;
  assert.equal(a.length, 1);
  assert.match(a[0].text, /^Round 1, day 1 of 2 \(\w{3} 13 Dec\)\n/);
  assert.match(a[0].text, /B1 @aaravt \(W\) v @nehat \(B\) · no agreed time yet/);
  assert.match(a[0].text, /B2 Bela Rao \(B\) v Omar \(W\)/);
  assert.match(a[0].text, /Post results here as: lichessname 1-0 lichessname$/);
  assert.deepEqual(a[0].logKeys, ['summary:s1:0:2026-12-13']);
  d.sent = a[0].logKeys;
  d.now = new Date('2026-12-13T12:00:00Z');
  assert.equal(decide(d).actions.length, 0);
  d.now = new Date('2026-12-14T05:00:00Z');
  assert.match(decide(d).actions[0].text, /day 2 of 2/);
  d.now = new Date('2026-12-15T05:00:00Z'); // not a playing day
  assert.equal(decide(d).actions.length, 0);
});

test('summary: lineups pending, times and played results', () => {
  const d = base();
  d.lineups = [d.lineups[0]];
  d.now = new Date('2026-12-13T04:00:00Z');
  assert.match(decide(d).actions[0].text, /Rook Lift v Pawn Storm: lineups pending/);
  const e = base();
  e.now = new Date('2026-12-13T04:00:00Z');
  e.slots = [
    { fixture_id: F1, board: 0, side: 'h', times: ['1 20:00', '1 21:00', '2 19:00'] },
    { fixture_id: F1, board: 0, side: 'a', times: ['1 20:10', '1 22:00', '2 18:00'] },
    { fixture_id: F1, board: 2, side: 'h', times: ['2 19:30'] },
    { fixture_id: F1, board: 2, side: 'a', times: ['2 19:30'] },
  ];
  e.results = [{ fixture_id: F1, board: 1, outcome: 'D' }];
  const t = decide(e).actions[0].text;
  assert.match(t, /B1 .* · 20:10 today/);
  assert.match(t, /B2 .* · played: ½–½/);
  assert.match(t, /B3 .* · day 2 at 19:30/);
  assert.match(t, /B4 .* · no agreed time yet/);
});

test('starting soon: 70 minute window, once, skips played games', () => {
  const d = base();
  d.sent = ['summary:s1:0:2026-12-13']; // isolate the reminder
  d.slots = [
    { fixture_id: F1, board: 0, side: 'h', times: ['1 20:00'] }, { fixture_id: F1, board: 0, side: 'a', times: ['1 20:00'] },
    { fixture_id: F1, board: 1, side: 'h', times: ['1 20:00'] }, { fixture_id: F1, board: 1, side: 'a', times: ['1 20:00'] },
    { fixture_id: F1, board: 2, side: 'h', times: ['2 20:00'] }, { fixture_id: F1, board: 2, side: 'a', times: ['2 20:00'] },
  ];
  d.results = [{ fixture_id: F1, board: 1, outcome: 'H' }];
  d.now = new Date('2026-12-13T13:19:00Z'); // 18:49 IST, 71 min before
  assert.equal(decide(d).actions.length, 0);
  d.now = new Date('2026-12-13T13:20:00Z'); // 18:50 IST, 70 min before
  const a = decide(d).actions;
  assert.equal(a.length, 1);
  assert.match(a[0].text, /^Starting within the hour:\nB1 @aaravt v @nehat \(Rook Lift v Pawn Storm\) · 20:00$/);
  assert.deepEqual(a[0].logKeys, [`soon:${F1}:0`]);
  d.sent = [...d.sent, ...a[0].logKeys];
  assert.equal(decide(d).actions.length, 0);
  d.now = new Date('2026-12-13T14:31:00Z'); // 20:01 IST, already started
  d.sent = ['summary:s1:0:2026-12-13'];
  assert.equal(decide(d).actions.length, 0);
});
