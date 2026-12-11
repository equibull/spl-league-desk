// Telegram league bot. One invocation = one run. Node 20, no dependencies.
import { pathToFileURL } from 'node:url';
import { agree, homeWhite, defaultLeaguePoints, defaultPlayoffPoints, PLAYOFF_BASE } from '../js/rules.js';
import { parseResults } from './parse.mjs';

const IST_MS = 5.5 * 3600 * 1000;
const SLOT_HOURS = [9, 12, 15, 18, 21]; // scheduled run hours, IST
const REMIND_MIN = 180;
const pts = n => String(+n.toFixed(2)); // board points: up to 2 decimals, like the app (1.25, 6.75)
const WEEKDAYS = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

// ---------- pure logic ----------

export function ist(ms) {
  const d = new Date(ms + IST_MS);
  return { date: d.toISOString().slice(0, 10), min: d.getUTCHours() * 60 + d.getUTCMinutes() };
}

const prettyDate = s => {
  const d = new Date(s + 'T00:00:00Z');
  return `${WEEKDAYS[d.getUTCDay()]} ${d.getUTCDate()} ${MONTHS[d.getUTCMonth()]}`;
};

export const scoreText = o => ({ H: '1–0', A: '0–1', D: '½–½', X: 'void' })[o] || o;

// First open round. A season in progress: any round (mock rounds are closed when it starts).
// An upcoming season ('setup'): mock rounds only (round < 0).
export function activeRound(rounds, status = 'active') {
  return [...rounds].sort((a, b) => a.round - b.round).find(r => !r.closed && (status === 'active' || r.round < 0)) || null;
}

// Mock round m is stored as round m - 101 (Mock round 1 = -100). Playoff stage k (1-based) is round 99 + k.
export const roundName = n => (n < 0 ? `Mock round ${n + 101}` : n >= 100 ? `Playoff stage ${n - 99}` : `Round ${n + 1}`);

export function buildPairings({ fixtures, teams, lineups, people, contacts }) {
  const T = new Map(teams.map(t => [t.id, t]));
  const P = new Map(people.map(p => [p.id, p]));
  const C = new Map((contacts || []).map(c => [c.person_id, c]));
  const L = new Map(lineups.map(l => [l.fixture_id + '|' + l.team_id, l.boards]));
  const who = id => {
    const p = P.get(id);
    return p ? { id, name: p.name, lichess: p.lichess, telegram: C.get(id)?.telegram || null } : null;
  };
  const out = [];
  for (const f of fixtures) {
    const hb = L.get(f.id + '|' + f.home_team), ab = L.get(f.id + '|' + f.away_team);
    if (!hb || !ab) continue;
    for (let b = 0; b < Math.min(hb.length, ab.length); b++) {
      const home = who(hb[b]), away = who(ab[b]);
      if (!home || !away) continue;
      out.push({
        fixtureId: f.id, board: b, home, away,
        homeTeam: T.get(f.home_team)?.name || '?', awayTeam: T.get(f.away_team)?.name || '?',
        homeWhite: homeWhite({ col: f.colour }, b),
      });
    }
  }
  return out;
}

const mention = p => (p.telegram ? '@' + p.telegram : p.name);

function chunk(text, max = 3800) {
  const parts = [];
  let cur = '';
  for (const line of text.split('\n')) {
    if (cur && cur.length + line.length + 1 > max) { parts.push(cur); cur = line; }
    else cur = cur ? cur + '\n' + line : line;
  }
  if (cur) parts.push(cur);
  return parts;
}

// d = {season, round, fixtures, teams, lineups, people, contacts, slots, results, updates, now(Date), chatId, sent(Set|array of log keys)}
// Returns {actions:[{type:'result',row} | {type:'send',text,replyTo?,logKeys?}]}
export function decide(d) {
  const actions = [];
  const { season, round } = d;
  if (!season || !round || round.closed) return { actions };
  if (!(season.status === 'active' || (season.status === 'setup' && round.round < 0))) return { actions };
  const sent = new Set(d.sent || []);
  const rn = roundName(round.round);
  const pairings = buildPairings(d);
  const results = new Map((d.results || []).map(r => [r.fixture_id + '|' + r.board, r.outcome]));
  const pk = p => p.fixtureId + '|' + p.board;

  // 1. messages -> results
  for (const u of d.updates || []) {
    const m = u.message || u.edited_message;
    if (!m || typeof m.text !== 'string') continue;
    if (String(m.chat?.id) !== String(d.chatId)) continue;
    const day = ist(m.date * 1000).date;
    if (day !== round.day1 && day !== round.day2) continue;
    // Results close at 23:00 IST (17:30 UTC) on playing day 2, as results_close_at() in the database.
    if (m.date * 1000 >= Date.parse(round.day2 + 'T17:30:00Z')) continue;
    const parsed = parseResults(m.text, pairings);
    const lines = [];
    for (const r of parsed.results) {
      const key = r.fixtureId + '|' + r.board;
      if (results.get(key) === r.outcome) continue;
      results.set(key, r.outcome);
      const p = pairings.find(x => pk(x) === key);
      actions.push({
        type: 'result',
        row: { fixture_id: r.fixtureId, board: r.board, outcome: r.outcome, game_url: null, source: 'telegram', note: m.text.slice(0, 200), reported_by: null },
      });
      lines.push(`Recorded: ${rn}, ${p.homeTeam} v ${p.awayTeam}, B${r.board + 1}: ${p.home.name} ${scoreText(r.outcome)} ${p.away.name}`);
    }
    if (lines.length) actions.push({ type: 'send', text: lines.join('\n'), replyTo: m.message_id });
    else if (!parsed.results.length && parsed.looksLikeResult)
      actions.push({
        type: 'send', replyTo: m.message_id,
        text: `I could not match this to a ${rn} pairing. Post: <your lichess name> 1-0 <opponent lichess name> (or 0-1, ½-½).`,
      });
  }

  // 2. scorecard and reminders. Playing days, plus the morning after day 2 (scorecard only, when this run recorded results).
  const now = ist(d.now.getTime());
  const dayNum = now.date === round.day1 ? 1 : now.date === round.day2 ? 2 : 0;
  const dayAfter = now.date === ist(Date.parse(round.day2 + 'T00:00:00Z') + 24 * 3600 * 1000).date;
  const recorded = actions.some(a => a.type === 'result');
  if (!dayNum && !(dayAfter && recorded)) return { actions };
  const slotMap = new Map();
  for (const s of d.slots || []) {
    const k = s.fixture_id + '|' + s.board;
    if (!slotMap.has(k)) slotMap.set(k, { h: [], a: [] });
    slotMap.get(k)[s.side] = s.times || [];
  }
  const agreed = p => {
    const a = agree(slotMap.get(pk(p)) || { h: [], a: [] });
    return a.ok ? a : null;
  };

  // Scorecard slot = latest scheduled hour (09, 12, 15, 18, 21 IST) that has started.
  const slotHour = [...SLOT_HOURS].reverse().find(h => now.min >= h * 60);
  const sumKey = slotHour === undefined ? null : `summary:${season.id}:${round.round}:${now.date}:${String(slotHour).padStart(2, '0')}`;
  if (sumKey && !sent.has(sumKey)) {
    const out = [dayNum
      ? `${rn} scorecard, day ${dayNum} of 2 (${prettyDate(now.date)}, ${String(slotHour).padStart(2, '0')}:00 IST)`
      : `${rn} scorecard, results recorded after day 2 (${prettyDate(now.date)})`];
    // Board points of this round: playoffs use seasons.playoff_board_points, league and mock rounds seasons.board_points.
    const bp = round.round >= PLAYOFF_BASE
      ? (season.playoff_board_points || defaultPlayoffPoints(Number(season.team_size ?? 6)))
      : (season.board_points || defaultLeaguePoints(Number(season.league_boards ?? 4)));
    for (const f of [...d.fixtures].sort((a, b) => (a.slot ?? 0) - (b.slot ?? 0))) {
      const ps = pairings.filter(p => p.fixtureId === f.id);
      const hn = d.teams.find(t => t.id === f.home_team)?.name || '?';
      const an = d.teams.find(t => t.id === f.away_team)?.name || '?';
      const both = [f.home_team, f.away_team].every(t => (d.lineups || []).some(l => l.fixture_id === f.id && l.team_id === t));
      if (!both || !ps.length) { out.push('', `${hn} v ${an}: ${round.round < 0 && both ? 'no games' : 'lineups pending'}`); continue; }
      // Match score in board points, as in the app: a win earns the board's points, a draw half.
      let hs = 0, as = 0;
      for (const p of ps) {
        const res = results.get(pk(p)), v = Number(bp[p.board] ?? 0);
        if (res === 'H') hs += v; else if (res === 'A') as += v; else if (res === 'D') { hs += v / 2; as += v / 2; }
      }
      out.push('', `${hn} ${pts(hs)}–${pts(as)} ${an}`);
      for (const p of ps) {
        const res = results.get(pk(p));
        let st;
        if (res) st = `played: ${scoreText(res)}`;
        else {
          const a = agreed(p);
          st = !a ? 'no agreed time yet' : a.day === dayNum ? `${a.at} today` : `day ${a.day} at ${a.at}`;
        }
        const w = p.homeWhite ? ['W', 'B'] : ['B', 'W'];
        out.push(`B${p.board + 1} ${mention(p.home)} (${w[0]}) v ${mention(p.away)} (${w[1]}) · ${st}`);
      }
    }
    // An odd number of teams: the team with no match in this round rests (a bye). d.allTeams = every team of the season.
    const playing = new Set(d.fixtures.flatMap(f => [f.home_team, f.away_team]));
    const rests = (d.allTeams || []).filter(t => !playing.has(t.id)).map(t => t.name);
    if (rests.length && d.fixtures.length) out.push('', `Rests: ${rests.join(', ')}`);
    if (dayNum) out.push('', 'Post results here as: lichessname 1-0 lichessname');
    const parts = chunk(out.join('\n'));
    parts.forEach((text, i) => actions.push({ type: 'send', text, logKeys: i === parts.length - 1 ? [sumKey] : undefined }));
  }

  // Reminders: agreed start within the next 3 hours, no result yet, once per game.
  if (!dayNum) return { actions };
  const soon = [], keys = [];
  for (const p of pairings) {
    const key = `remind:${p.fixtureId}:${p.board}`;
    if (sent.has(key) || results.get(pk(p))) continue;
    const a = agreed(p);
    if (!a || a.day !== dayNum) continue;
    const [h, mi] = a.at.split(':').map(Number);
    const diff = h * 60 + mi - now.min;
    if (diff < 0 || diff > REMIND_MIN) continue;
    soon.push(`B${p.board + 1} ${mention(p.home)} v ${mention(p.away)} (${p.homeTeam} v ${p.awayTeam}) · ${a.at} IST`);
    keys.push(key);
  }
  if (soon.length) actions.push({ type: 'send', text: 'Starting within 3 hours:\n' + soon.join('\n'), logKeys: keys });
  return { actions };
}

// ---------- I/O shell ----------

async function main() {
  const env = process.env;
  const need = ['SUPABASE_URL', 'SUPABASE_SERVICE_ROLE_KEY', 'TELEGRAM_BOT_TOKEN', 'TELEGRAM_CHAT_ID'];
  const missing = need.filter(k => !env[k]);
  if (missing.length) throw new Error('Missing env: ' + missing.join(', '));
  const dry = ['1', 'true'].includes(String(env.DRY_RUN || '').toLowerCase());
  const now = env.NOW ? new Date(env.NOW) : new Date();
  if (isNaN(now)) throw new Error('Bad NOW');
  const base = env.SUPABASE_URL.replace(/\/+$/, '') + '/rest/v1/';
  let failed = false;

  const rest = async (path, { method = 'GET', body, prefer } = {}) => {
    const res = await fetch(base + path, {
      method,
      headers: {
        apikey: env.SUPABASE_SERVICE_ROLE_KEY, Authorization: `Bearer ${env.SUPABASE_SERVICE_ROLE_KEY}`,
        'Content-Type': 'application/json', ...(prefer ? { Prefer: prefer } : {}),
      },
      body: body === undefined ? undefined : JSON.stringify(body),
    });
    if (!res.ok) throw new Error(`Supabase ${method} ${path} -> ${res.status} ${await res.text()}`);
    const t = await res.text();
    return t ? JSON.parse(t) : null;
  };
  const tg = async (method, body) => {
    const res = await fetch(`https://api.telegram.org/bot${env.TELEGRAM_BOT_TOKEN}/${method}`, {
      method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body),
    });
    const j = await res.json().catch(() => ({}));
    if (!res.ok || !j.ok) throw new Error(`Telegram ${method} -> ${res.status} ${j.description || ''}`);
    return j.result;
  };
  const inList = ids => `in.(${ids.join(',')})`;

  const stored = (await rest('bot_state?key=eq.telegram_offset&select=value'))[0]?.value?.offset;
  const updates = await tg('getUpdates', { offset: stored, timeout: 0, allowed_updates: ['message', 'edited_message'] });
  const newOffset = updates.length ? Math.max(...updates.map(u => u.update_id)) + 1 : stored;
  const saveOffset = async () => {
    if (dry || newOffset === undefined || newOffset === stored) return;
    await rest('bot_state?on_conflict=key', { method: 'POST', prefer: 'resolution=merge-duplicates', body: { key: 'telegram_offset', value: { offset: newOffset } } });
  };

  // The season in progress first; otherwise an upcoming season that is playing a mock round.
  let season = null, round = null;
  for (const s of await rest('seasons?status=in.(active,setup)&select=id,name,status,board_points,playoff_board_points,league_boards,team_size&order=status.asc,created_at.desc')) {
    const r = activeRound(await rest(`rounds?season_id=eq.${s.id}&select=*&order=round.asc`), s.status);
    if (r) { season = s; round = r; break; }
  }
  if (!season || !round) { await saveOffset(); console.log('No active round.'); return; }

  const fixtures = await rest(`fixtures?season_id=eq.${season.id}&round=eq.${round.round}&select=*&order=slot.asc`);
  const fids = fixtures.map(f => f.id);
  const tids = [...new Set(fixtures.flatMap(f => [f.home_team, f.away_team]))];
  let teams = [], lineups = [], people = [], contacts = [], slots = [], results = [];
  const allTeams = await rest(`teams?season_id=eq.${season.id}&select=id,name`);
  if (fids.length) {
    [teams, lineups, slots, results] = await Promise.all([
      rest(`teams?id=${inList(tids)}&select=id,name`),
      rest(`lineups?fixture_id=${inList(fids)}&select=fixture_id,team_id,boards`),
      rest(`slots?fixture_id=${inList(fids)}&select=fixture_id,board,side,times`),
      rest(`results?fixture_id=${inList(fids)}&select=fixture_id,board,outcome`),
    ]);
    const pids = [...new Set(lineups.flatMap(l => l.boards || []).filter(Boolean))];
    if (pids.length)
      [people, contacts] = await Promise.all([
        rest(`people?id=${inList(pids)}&select=id,name,lichess`),
        rest(`person_contacts?person_id=${inList(pids)}&select=person_id,telegram`),
      ]);
  }
  const logRows = [
    ...(await rest(`bot_log?key=like.${encodeURIComponent(`summary:${season.id}:${round.round}:`)}*&select=key`)),
    ...(await rest(`bot_log?key=like.${encodeURIComponent(`remind:`)}*&select=key`)),
  ];

  const { actions } = decide({
    season, round, fixtures, teams, allTeams, lineups, people, contacts, slots, results, updates, now,
    chatId: env.TELEGRAM_CHAT_ID, sent: logRows.map(r => r.key),
  });

  for (const a of actions) {
    try {
      if (a.type === 'result') {
        if (dry) console.log('[dry] upsert result', JSON.stringify(a.row));
        else await rest('results?on_conflict=fixture_id,board', { method: 'POST', prefer: 'resolution=merge-duplicates', body: a.row });
      } else if (a.type === 'send') {
        if (dry) console.log('[dry] send' + (a.replyTo ? ` (reply to ${a.replyTo})` : '') + ':\n' + a.text + '\n');
        else {
          await tg('sendMessage', {
            chat_id: env.TELEGRAM_CHAT_ID, text: a.text,
            ...(a.replyTo ? { reply_to_message_id: a.replyTo, allow_sending_without_reply: true } : {}),
          });
          if (a.logKeys) await rest('bot_log?on_conflict=key', { method: 'POST', prefer: 'resolution=ignore-duplicates', body: a.logKeys.map(key => ({ key })) });
        }
      }
    } catch (e) {
      failed = true;
      console.error(e.message);
      if (a.type === 'result') break; // keep order: do not reply about unsaved results
    }
  }
  await saveOffset();
  console.log(`Done. ${actions.length} action(s), ${updates.length} update(s).`);
  if (failed) process.exitCode = 1;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href)
  main().catch(e => { console.error(e); process.exit(1); });
