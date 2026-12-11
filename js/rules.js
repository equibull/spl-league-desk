// League rules. Pure functions, no DOM, no network.
// All functions read a season state S built by buildState() in data.js:
//   S.season  {id,name,slug,status,cfg:{jokers,cdSwaps,subs},latePenalty,bp:[4,3.5,3,2.5],bonusPlaces:[4,4,2,2,1,1,0,0]}
//   S.submitted, S.late  Sets of "t|r": lineups that are in / that were sent after the deadline
//   S.teams   [{id,name,captainId,players:[{id,name,li,pot}]}]
//   S.pm      {personId: {...player, t: teamIndex}}
//   S.fixtures [round][slot] = {id,h,a,col,date}   (h,a = team index)
//   S.lineups {"t|r": {b:[pid x4], subs:[{b,out,in}]}}
//   S.results {"r|i": ['H'|'D'|'A'|'X'|'' x4]}
//   S.slots   {"r|i|b": {h:['','',''], a:['','','']}}
//   S.bonus   {teamIndex: [place1, place2]}
//   S.mock    the mock rounds, in the same shape with S.mock.isMock = true (see buildState).
//             Mock rounds are practice: they never count in standings, coverage, the lineup sequence,
//             late penalties or the substitution limit. Those functions read the league state only.

export const POTS = 'ABCD';
export const grp = p => (p && (p.pot === 'A' || p.pot === 'B') ? 'AB' : 'CD');

// Circle-method round robin. Returns rounds of {h,a} team indexes. n must be even.
export function roundRobin(n) {
  const ids = [...Array(n).keys()], out = [];
  for (let r = 0; r < n - 1; r++) {
    const m = [];
    for (let i = 0; i < n / 2; i++) {
      let h = ids[i], a = ids[n - 1 - i];
      if (i === 0 && r % 2) [h, a] = [a, h];
      m.push({ h, a });
    }
    out.push(m);
    ids.splice(1, 0, ids.pop());
  }
  return out;
}

export const bonusPts = (S, place) => (place ? S.season.bonusPlaces[place - 1] ?? 0 : 0);

// Colour code 1: home team is White on boards 1 and 4, Black on 2 and 3. Code 2: reverse.
export const homeWhite = (f, b) => (f.col === 1) === (b === 0 || b === 3);

export const fixIdx = (S, t, r) => S.fixtures[r].findIndex(f => f.h === t || f.a === t);
export const abCount = (S, b) => b.filter(x => x && grp(S.pm[x]) === 'AB').length;
export const subsUsed = (S, t) =>
  Object.entries(S.lineups).reduce((a, [k, L]) => a + (+k.split('|')[0] === t ? (L.subs || []).length : 0), 0);

// Lineup kinds: normal 2+2, joker 3+1, comp 1+3 owed in the match after a joker, cdfirst 1+3 by choice,
// reward 3+1 paid for by an earlier cdfirst (any later match), bad = breaks the rules.
// Rule (confirmed 11 Dec 2026): strong first (Joker) forces weak in the very next match;
// weak first (3 C/D) earns one 3 A/B lineup in any later match of the team's choice.
export function classify(abCnt, st) {
  if (st.forced) return abCnt === 1 ? 'comp' : 'bad';
  if (abCnt === 2) return 'normal';
  if (abCnt === 1) return 'cdfirst';
  if (abCnt === 3) return st.credit > 0 ? 'reward' : 'joker';
  return 'bad';
}

// Walks a team's lineups in round order and records the kind and rule error of each.
// over = {r, b} puts boards b in round r instead of the stored lineup. Stops before round upto.
// Same walk as lineup_sequence_error() in supabase/schema.sql.
export function walk(S, t, over = null, upto = S.fixtures.length) {
  const N = S.teams.length, cfg = S.season.cfg;
  const st = { jk: 0, cd: 0, credit: 0, forced: false, kinds: [], errs: [] };
  for (let r = 0; r < upto; r++) {
    const b = over && over.r === r ? over.b : S.lineups[t + '|' + r]?.b;
    if (!b) { st.kinds.push(null); st.errs.push(null); continue; } // a missing lineup does not clear what is owed
    const kind = classify(abCount(S, b), st);
    let err = null;
    if (kind === 'bad')
      err = st.forced
        ? 'The Joker was used in the previous match, so this lineup must be 1 A/B + 3 C/D.'
        : 'A lineup needs 2 A/B + 2 C/D players, unless the Joker or the 3 C/D option applies.';
    if (kind === 'joker') {
      if (st.jk >= cfg.jokers) err = 'No Joker left, so at most 2 A/B players.';
      else if (r > N - 3) err = `The Joker must be used by round ${N - 2} (second-last) so the 1 A/B + 3 C/D match fits.`;
      st.jk++; st.forced = true;
    }
    if (kind === 'comp') st.forced = false;
    if (kind === 'cdfirst') {
      if (st.cd >= cfg.cdSwaps) err = 'The 3 C/D option is used up, so field 2 A/B players.';
      st.cd++; st.credit++;
    }
    if (kind === 'reward') st.credit--;
    st.kinds.push(kind); st.errs.push(err);
  }
  return st;
}

export const history = (S, t, upto) => walk(S, t, null, upto);

// Mock round lineup: 1 to 4 players of the team, any pots. An empty board means no game on it.
function validateMock(S, t, b) {
  const e = [], f = b.filter(Boolean);
  if (!f.length) e.push('Pick at least one player.');
  if (new Set(f).size !== f.length) e.push('The same player is on two boards.');
  if (f.some(id => S.pm[id]?.t !== t)) e.push('A player on this lineup is not on the team.');
  const n = e.length ? [] : [`Mock round: ${f.length} of 4 boards filled, any pots. It does not count in the league.`];
  return { ok: !e.length, e, n, kind: 'mock' };
}

export function validateLineup(S, t, r, b) {
  if (S.isMock) return validateMock(S, t, b);
  const e = [], n = [], f = b.filter(Boolean), cfg = S.season.cfg;
  if (f.length < 4) e.push('Pick a player for all 4 boards.');
  if (new Set(f).size !== f.length) e.push('The same player is on two boards.');
  if (f.some(id => S.pm[id]?.t !== t)) e.push('A player on this lineup is not on the team.');
  if (e.length) return { ok: false, e, n };
  const pre = walk(S, t, null, r), w = walk(S, t, { r, b }), kind = w.kinds[r];
  if (w.errs[r]) e.push(w.errs[r]);
  // A change here can break a lineup already sent for a later round.
  w.errs.forEach((x, k) => { if (k > r && x) e.push(`Round ${k + 1} lineup would then break the rules: ${x}`); });
  if (kind === 'joker' && !w.errs[r]) n.push(`Uses Joker ${pre.jk + 1} of ${cfg.jokers}. The next match must be 1 A/B + 3 C/D.`);
  if (kind === 'cdfirst' && !w.errs[r]) n.push('Fields 3 C/D. One later match of your choice may field 3 A/B without using the Joker.');
  if (kind === 'comp') n.push('Joker compensation: 1 A/B + 3 C/D, as required.');
  if (kind === 'reward') n.push('Uses the 3 A/B option earned by an earlier 3 C/D lineup.');
  if (kind === 'normal') n.push('2 A/B + 2 C/D. Valid.' + (pre.credit > 0 ? ' You still have an earned 3 A/B option for a later match.' : ''));
  return { ok: !e.length, e, n, kind };
}

// Checks a substitution against the rules. Returns an error string or null.
export function checkSubstitution(S, t, r, board, inId) {
  const L = S.lineups[t + '|' + r];
  if (!L) return 'There is no lineup to change.';
  if (S.isMock) { // no limit, no pool rule
    if (board == null || board < 0 || board > 3) return 'Pick a board.';
    if (!inId || S.pm[inId]?.t !== t) return 'Pick a replacement from your team.';
    return L.b.includes(inId) ? 'That player is already in the lineup.' : null;
  }
  if (subsUsed(S, t) >= S.season.cfg.subs) return 'No substitutions left in the league phase.';
  if (board == null || board < 0 || board > 3) return 'Pick a board.';
  if (!inId || S.pm[inId]?.t !== t) return 'Pick a replacement from your team.';
  if (L.b.includes(inId)) return 'That player is already in the lineup.';
  const nb = [...L.b], out = nb[board];
  nb[board] = inId;
  const v = validateLineup(S, t, r, nb);
  if (!v.ok) return v.e[0];
  if (grp(S.pm[out]) !== grp(S.pm[inId]) && v.kind !== 'joker')
    return 'A substitute must come from the same pool group (A/B or C/D) unless the Joker is used.';
  return null;
}

// A board without a result when the round is closed is discarded: 0 points for both players.
export const roundClosed = (S, r) => S.season.status === 'completed' || !!S.rounds?.[r]?.closed;

export function matchScore(S, r, i) {
  const f = S.fixtures[r]?.[i], sub = S.submitted;
  const both = !!f && (sub ? sub.has(f.h + '|' + r) && sub.has(f.a + '|' + r) : !!(S.lineups[f.h + '|' + r] && S.lineups[f.a + '|' + r]));
  const bp = S.season.bp, closed = roundClosed(S, r) && both;
  // Mock rounds: a board with an empty side has no game and is left out.
  const Lh = f && S.lineups[f.h + '|' + r], La = f && S.lineups[f.a + '|' + r];
  const noGame = b => !!(S.isMock && Lh && La && (!Lh.b[b] || !La.b[b]));
  const games = [0, 1, 2, 3].filter(b => !noGame(b)).length;
  const res = [0, 1, 2, 3].map(b => (noGame(b) ? '' : (S.results[r + '|' + i] || [])[b] || (closed ? 'X' : '')));
  let h = 0, a = 0, n = 0;
  res.forEach((x, b) => {
    if (!x) return;
    n++;
    if (x === 'H') h += bp[b];
    else if (x === 'A') a += bp[b];
    else if (x === 'D') { h += bp[b] / 2; a += bp[b] / 2; }
  });
  return { h, a, done: games > 0 && n === games };
}

// live = true (mock table): board points of matches still in play count too; W/D/L only when a match is finished.
export function standings(S, live = false) {
  const rows = S.teams.map((t, i) => {
    const bn = S.bonus[i] || [];
    return { i, name: t.name, P: 0, W: 0, D: 0, L: 0, BP: 0, bonus: bonusPts(S, +bn[0]) + bonusPts(S, +bn[1]), late: lateCount(S, i) };
  });
  S.fixtures.forEach((m, r) => m.forEach((f, i) => {
    const s = matchScore(S, r, i);
    if (!s.done) { if (live) { rows[f.h].BP += s.h; rows[f.a].BP += s.a; rows[f.h].live = rows[f.a].live = true; } return; }
    const H = rows[f.h], A = rows[f.a];
    H.P++; A.P++; H.BP += s.h; A.BP += s.a;
    if (s.h > s.a) { H.W++; A.L++; } else if (s.h < s.a) { A.W++; H.L++; } else { H.D++; A.D++; }
  }));
  const pen = S.season.latePenalty ?? 1;
  rows.forEach(x => { x.pen = x.late * pen; x.Pts = 2 * x.W + x.D + x.bonus - x.pen; });
  // Head-to-head: negative when x beat y, so x sorts first.
  const h2h = (x, y) => {
    for (let r = 0; r < S.fixtures.length; r++) {
      const i = S.fixtures[r].findIndex(f => (f.h === x.i && f.a === y.i) || (f.h === y.i && f.a === x.i));
      if (i < 0) continue;
      const s = matchScore(S, r, i);
      if (!s.done) return 0;
      const f = S.fixtures[r][i];
      return f.h === x.i ? s.a - s.h : s.h - s.a;
    }
    return 0;
  };
  rows.sort((x, y) => y.Pts - x.Pts || y.W - x.W || y.D - x.D || y.BP - x.BP || h2h(x, y));
  rows.forEach((x, k) => {
    const y = rows[k + 1];
    if (y && x.P && x.Pts === y.Pts && x.W === y.W && x.D === y.D && x.BP === y.BP && !h2h(x, y)) x.tie = y.tie = true;
  });
  return rows;
}

export function coverage(S, t) {
  const T = S.teams[t], N = S.teams.length, c = {};
  T.players.forEach(p => (c[p.id] = [0, 0, 0, 0]));
  let done = 0;
  for (let r = 0; r < N - 1; r++) {
    const L = S.lineups[t + '|' + r];
    if (!L) continue;
    done++;
    L.b.forEach((pid, i) => { if (c[pid]) c[pid][i]++; });
  }
  const R = N - 1 - done, warn = [];
  for (let i = 0; i < 4; i++) {
    const miss = T.players.filter(p => !c[p.id][i]).length;
    if (miss > R) warn.push(`Board ${i + 1}: ${miss} players still need it, but only ${R} match${R === 1 ? '' : 'es'} left.`);
  }
  T.players.forEach(p => {
    const miss = c[p.id].filter(x => !x).length;
    if (miss > R) warn.push(`${p.name} still needs ${miss} boards, but only ${R} match${R === 1 ? '' : 'es'} left.`);
  });
  return { c, R, warn };
}

const hhmm = m => `${String(Math.floor(m / 60)).padStart(2, '0')}:${String(m % 60).padStart(2, '0')}`;

// Slot text: "D HH:MM", D = playing day 1 or 2 of the round. Plain "HH:MM" counts as day 1.
export function parseSlot(v) {
  const m = /^(?:([12]) )?(\d{2}):(\d{2})$/.exec(v || '');
  return m ? { day: +(m[1] || 1), min: +m[2] * 60 + +m[3] } : null;
}
export const slotText = (day, time) => (time ? `${day} ${time}` : '');

// Each slot is a 40-minute start window on one playing day.
// Agreed time = earliest overlapping start (day 1 before day 2) before 23:00.
export function agree(sl) {
  const H = sl.h.map(parseSlot).filter(Boolean), A = sl.a.map(parseSlot).filter(Boolean);
  if (!H.length || !A.length) return { ok: false, t: `Waiting for slots (${H.length}/3 and ${A.length}/3)` };
  let best = null;
  H.forEach(x => A.forEach(y => {
    if (x.day !== y.day || Math.abs(x.min - y.min) >= 40) return;
    const s = { day: x.day, min: Math.max(x.min, y.min) };
    if (s.min < 23 * 60 && (!best || s.day < best.day || (s.day === best.day && s.min < best.min))) best = s;
  }));
  const few = H.length < 3 || A.length < 3 ? ' Each player should give 3 slots.' : '';
  return best == null
    ? { ok: false, t: 'No overlap yet. Add more slots.' + few }
    : { ok: true, day: best.day, at: hhmm(best.min), t: `Agreed start: day ${best.day} at ${hhmm(best.min)}.` };
}

// Lineup deadline = reveal time: 23:30 IST (18:00 UTC) on the day before playing day 1.
// Same rule as lineup_reveal_at() in supabase/schema.sql. Null while day 1 is not set.
export function revealAt(S, r) {
  const d = S.rounds[r]?.day1;
  if (!d) return null;
  const [y, m, day] = d.split('-').map(Number);
  return new Date(Date.UTC(y, m - 1, day - 1, 18, 0));
}
export const revealed = (S, r, now = Date.now()) => { const t = revealAt(S, r); return !!t && now >= t.getTime(); };

// Late lineups: sent after the deadline. Each costs the team S.season.latePenalty team points.
// S.late = Set of "t|r" (from submitted_lineups(), so every reader sees it).
export const lateCount = (S, t) => [...(S.late || [])].filter(k => +k.split('|')[0] === t).length;

// Results close at 23:00 IST on playing day 2 (= day 2, 17:30 UTC). After that only a host records a result.
// Same rule as results_close_at() in supabase/schema.sql.
export function resultsCloseAt(S, r) {
  const d = S.rounds[r]?.day2;
  if (!d) return null;
  const [y, m, day] = d.split('-').map(Number);
  return new Date(Date.UTC(y, m - 1, day, 17, 30));
}
export const resultsOpen = (S, r, now = Date.now()) => { const t = resultsCloseAt(S, r); return !t || now < t.getTime(); };

// Round status: 'done' (host closed it, or the season is completed), 'active' (first open round), 'upcoming'.
// Mock rounds run while the season is upcoming; start_season() closes them.
export function roundStatus(S, r) {
  if (S.season.status === 'completed') return 'done';
  if (S.isMock) {
    if (S.rounds[r]?.closed) return 'done';
    return r === S.fixtures.findIndex((_, k) => !S.rounds[k]?.closed) ? 'active' : 'upcoming';
  }
  if (S.season.status === 'setup') return 'upcoming';
  if (S.rounds[r]?.closed) return 'done';
  const first = S.fixtures.findIndex((_, k) => !S.rounds[k]?.closed);
  return r === first ? 'active' : 'upcoming';
}
export const activeRound = S => {
  const k = S.fixtures.findIndex((_, r) => roundStatus(S, r) === 'active');
  return k < 0 ? Math.max(0, S.fixtures.length - 1) : k;
};

// Roster text: one player per line: team, player, lichess, pot[, email[, captain[, telegram]]]
// Columns are separated by commas, or by tabs (rows copied from Google Sheets or Excel).
// The captain column is "c", "y", "yes", "captain" or "true". Telegram is the @username, with or without "@".
export function parseRoster(text) {
  const rows = [];
  for (const line of text.split(/\r?\n/)) {
    // Commas, or tabs when the rows are pasted from a spreadsheet.
    const c = line.split(line.includes('\t') ? '\t' : ',').map(x => x.trim());
    if (c.length < 4 || !c[0] || c[3].toLowerCase() === 'pot') continue;
    const pot = c[3].toUpperCase();
    if (!/^[ABCD]$/.test(pot)) return { error: 'Unknown pot on line: ' + line };
    if (!/^[A-Za-z0-9_-]{2,30}$/.test(c[2])) return { error: 'Bad Lichess username on line: ' + line };
    rows.push({ team: c[0], name: c[1], lichess: c[2], pot, email: c[4] || '', captain: /^(c|y|yes|captain|true)$/i.test(c[5] || ''),
      telegram: (c[6] || '').replace(/^@/, '') });
  }
  if (!rows.length) return { error: 'Paste the roster first.' };
  return { rows, error: validateRoster(rows) };
}

export function validateRoster(rows) {
  const teams = new Map(), seen = new Set();
  for (const r of rows) {
    const k = r.lichess.toLowerCase();
    if (seen.has(k)) return `${r.lichess} appears twice.`;
    seen.add(k);
    if (!teams.has(r.team)) teams.set(r.team, []);
    teams.get(r.team).push(r);
  }
  if (teams.size < 4 || teams.size % 2) return 'You need an even number of teams (4 or more).';
  for (const [name, ps] of teams) {
    if (ps.length !== 6 || ps.filter(p => grp(p) === 'AB').length !== 3) return `${name} needs exactly 6 players: 3 A/B and 3 C/D.`;
    if (ps.filter(p => p.captain).length > 1) return `${name} has more than one captain.`;
  }
  return null;
}

// Mock round m (0-based) is stored as round m - 100 in the database, so it sorts before league round 0.
export const MOCK_BASE = -100;
export const dbRound = (S, r) => (S.isMock ? r + MOCK_BASE : r);
export const roundLabel = (S, r) => (S.isMock ? `Mock round ${r + 1}` : `Round ${r + 1}`);
export const roundShort = (S, r) => (S.isMock ? `M${r + 1}` : `R${r + 1}`);

// Pairs teams for a mock round: a shuffled order, then 1 v 2, 3 v 4, ... rnd = random function.
export function mockPairs(n, rnd = Math.random) {
  const o = [...Array(n).keys()];
  for (let k = n - 1; k > 0; k--) { const j = Math.floor(rnd() * (k + 1)); [o[k], o[j]] = [o[j], o[k]]; }
  const out = [];
  for (let k = 0; k + 1 < n; k += 2) out.push({ h: o[k], a: o[k + 1] });
  return out;
}

export const fmt = x => (x % 1 ? x.toFixed(1) : String(x));
