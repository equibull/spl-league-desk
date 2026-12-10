// Pure result parser for Telegram messages. No I/O.
// pairing = {fixtureId, board, home:{id,name,lichess,telegram}, away:{...}, ...}

const esc = s => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
const NOT_WORD = '[\\p{L}\\p{N}_]';
const SEP = '\\s*[-\u2013\u2014:]\\s*';
const HALF = '(?:\u00bd|1\\/2|0\\.5)';

// Result tokens. kind: 'first' | 'second' | 'draw'.
const TOKENS = [
  { kind: 'first', re: new RegExp(`(?<![\\d./])1${SEP}0(?![\\d./])`, 'iu') },
  { kind: 'second', re: new RegExp(`(?<![\\d./])0${SEP}1(?![\\d./])`, 'iu') },
  { kind: 'draw', re: new RegExp(`(?<![\\d./])${HALF}${SEP}${HALF}(?![\\d/])`, 'iu') },
  { kind: 'draw', re: /\b(?:draw|drawn|drew)\b/iu },
  { kind: 'first', re: /\b(?:beat|beats|(?:won|wins) (?:against|vs\.?))(?![\p{L}\p{N}_])/iu },
  { kind: 'second', re: /\b(?:lost to|loses to)\b/iu },
];

export function findToken(line) {
  let best = null;
  for (const t of TOKENS) {
    const m = t.re.exec(line);
    if (m && (!best || m.index < best.index)) best = { kind: t.kind, index: m.index };
  }
  return best;
}

// Unique players of the round, with the aliases that may be used to mention them.
export function playersOf(pairings) {
  const byId = new Map();
  for (const p of pairings) for (const x of [p.home, p.away]) if (!byId.has(x.id)) byId.set(x.id, x);
  const nameCount = new Map();
  for (const x of byId.values()) {
    const n = (x.name || '').trim().toLowerCase();
    if (n) nameCount.set(n, (nameCount.get(n) || 0) + 1);
  }
  const list = [];
  for (const x of byId.values()) {
    const pats = [];
    if (x.lichess) pats.push(`(?<!${NOT_WORD}|-)@?${esc(x.lichess)}(?!${NOT_WORD}|-)`);
    if (x.telegram) pats.push(`(?<!${NOT_WORD})@${esc(x.telegram)}(?!${NOT_WORD})`);
    const n = (x.name || '').trim();
    if (n && nameCount.get(n.toLowerCase()) === 1) pats.push(`(?<!${NOT_WORD})${esc(n)}(?!${NOT_WORD})`);
    list.push({ player: x, res: pats.map(s => new RegExp(s, 'giu')) });
  }
  return list;
}

// Players mentioned in a line, ordered by first position.
export function mentions(line, plist) {
  const spans = [];
  for (const { player, res } of plist)
    for (const re of res) {
      re.lastIndex = 0;
      let m;
      while ((m = re.exec(line))) {
        spans.push({ id: player.id, start: m.index, end: m.index + m[0].length });
        if (!m[0].length) re.lastIndex++;
      }
    }
  const kept = spans.filter(s => !spans.some(o => o.id !== s.id && o.start <= s.start && o.end >= s.end && (o.end - o.start) > (s.end - s.start)));
  const first = new Map();
  for (const s of kept) if (!first.has(s.id) || s.start < first.get(s.id)) first.set(s.id, s.start);
  return [...first.entries()].sort((a, b) => a[1] - b[1]).map(([id]) => id);
}

export function parseResults(text, pairings) {
  const plist = playersOf(pairings);
  const results = [];
  let looksLikeResult = false;
  for (const line of String(text || '').split(/\r?\n/)) {
    const tok = findToken(line);
    if (!tok) continue;
    const ids = mentions(line, plist);
    if (ids.length >= 1) looksLikeResult = true;
    if (ids.length !== 2) continue;
    const [p1, p2] = ids;
    const pr = pairings.find(p => (p.home.id === p1 && p.away.id === p2) || (p.home.id === p2 && p.away.id === p1));
    if (!pr) continue;
    let outcome;
    if (tok.kind === 'draw') outcome = 'D';
    else {
      const winner = tok.kind === 'first' ? p1 : p2;
      outcome = winner === pr.home.id ? 'H' : 'A';
    }
    results.push({ fixtureId: pr.fixtureId, board: pr.board, outcome, p1, p2 });
  }
  return { results, looksLikeResult };
}
