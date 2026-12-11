// In-app user guide. Static text only. No user data.
const PLAYERS = `
<h3>Sign in</h3>
<ol>
<li>Open https://equibull.github.io/spl-league-desk/.</li>
<li>Type your email. Tap <b>Email me a sign-in link</b>.</li>
<li>Open the email on the same device. Tap the link. Check the spam folder if the email is missing.</li>
<li>If you are new, tap <b>New player? Register</b>. Enter your name, email, Lichess ID and Chess.com ID. The Telegram username is optional.</li>
<li>Open the email link after you register.</li>
</ol>
<h3>Play your game</h3>
<ol>
<li>Open the <b>My games</b> tab.</li>
<li>Find your board, your colour, your opponent and the playing days. Tap the opponent's Lichess link.</li>
<li>Give up to 3 start windows. Each window is 40 minutes. Use either playing day. Each window must start before 23:00 IST.</li>
<li>The app sets the agreed start at the earliest overlap of both players' windows.</li>
<li>Play a rated 10+5 game on Lichess.</li>
<li>Record the result in <b>My games</b>. Choose Won, Draw, Lost or Neither played. Add the game link.</li>
<li>Or post the result in the Telegram group. Example: <code>aarav10 1-0 neha22</code>.</li>
</ol>
<h3>Facts</h3>
<ul>
<li>Results close at 23:00 IST on playing day 2. After that time, ask a host.</li>
<li>A board with no result at round close scores 0 for both players.</li>
<li>Mock rounds are optional practice. They do not count in the league.</li>
<li>Resting players get no reminders.</li>
<li>A host can fix a wrong result at any time.</li>
</ul>`;

const CAPTAINS = `
<h3>Lineup deadline</h3>
<ul>
<li>Send your lineup before 23:30 IST on the day before playing day 1.</li>
<li>Other teams cannot see your lineup before the deadline.</li>
<li>After the deadline, a team sees the other lineups only after it sends its own.</li>
<li>A late lineup costs your team points. The season setting sets the number. The default is 1.</li>
<li>A host can waive the penalty.</li>
</ul>
<h3>Lineup rules</h3>
<ul>
<li>A normal lineup has 2 A/B players and 2 C/D players.</li>
<li>The Joker is a lineup with 3 A/B players and 1 C/D player. Use it once. Use it by the second-last round.</li>
<li>The lineup after the Joker must have 1 A/B player and 3 C/D players.</li>
<li>A lineup with 3 C/D players earns one later lineup with 3 A/B players.</li>
<li>The <b>Captain</b> tab shows your season path and what is left.</li>
</ul>
<h3>Substitutions and games</h3>
<ul>
<li>After the deadline, you can substitute a player. The season limit applies. The default is 2.</li>
<li>The substitute must come from the same pool group. One exception: the lineup becomes 3 A/B + 1 C/D.</li>
<li>You can fill time slots for your players. You can record results.</li>
</ul>
<h3>Board coverage</h3>
<ul>
<li>Every player plays each of the 4 boards a minimum number of times in the league phase. The organizers set the minimum when they create the season (normally once). Check the <b>Board coverage</b> tab.</li>
<li>A replacement takes over the boards that the player he replaced already played. Example: the player played boards 1 and 3, so the replacement still needs boards 2 and 4. Each player keeps his own games.</li>
</ul>
<h3>Playoffs</h3>
<ul>
<li>All players of your team play, one on each board. The number of players per team (6 to 12) is a season setting, so a playoff match has that many boards.</li>
<li>A Destiny Swap swaps the boards of two of your players. Do it within 2 hours after the lineups show.</li>
<li>A tiebreak uses the player with the fewest league games. If several players share that number, you pick one.</li>
</ul>
<h3>If a player leaves</h3>
<ol>
<li>Tell a host if a player is disqualified or leaves for an emergency.</li>
<li>The host adds the replacement.</li>
<li>Pick lineups as usual.</li>
</ol>`;

const HOSTS = `
<h3>First sign-in</h3>
<ol>
<li>Sign in with the email in the hosts list. Use <b>Email me a sign-in link</b>.</li>
</ol>
<h3>Organizers and season hosts</h3>
<ul>
<li>The 3 organizers have host rights in every season. The top bar shows <b>· organizer</b>.</li>
<li>Only organizers create or delete a season.</li>
<li>An organizer adds a season host for one season with <b>Add season host</b> on the <b>Seasons</b> tab. The season host has host rights only in that season. The top bar shows <b>· host</b>.</li>
<li>In this guide, "host" means an organizer or a season host.</li>
</ul>
<h3>Start a new season</h3>
<ol>
<li>Open <b>Seasons</b>. Set the number of teams, the players per team (6 to 12) and the league legs (1 = single round robin, 2 = double round robin). Tap <b>Create season</b>. These three settings and the board minimum are fixed once the season starts. The form shows the highest possible board minimum.</li>
<li>Open <b>Setup</b>. Complete <b>Season rules</b>.</li>
<li>Open <b>Roster</b>. Paste the spreadsheet rows. Tap <b>Import roster</b>.</li>
<li>Open <b>Captains</b>. Pick one captain for each team.</li>
<li>Open <b>Fixtures</b>. Tap <b>Generate fixtures</b>. Set the playing days and the colour codes.</li>
<li>Open <b>Mock rounds</b>. Set up the practice rounds.</li>
<li>Tap <b>Start season</b>.</li>
</ol>
<h3>Regular work</h3>
<ul>
<li><b>Fixtures</b>: close each round with <b>Close Round N</b>. Tap <b>Confirm forfeit</b> for a team with no lineup.</li>
<li><b>Fixtures</b>: record late results. Fix a wrong result at any time.</li>
<li><b>Captain</b>: correct any lineup. Tap <b>Save correction (host)</b>. Handle substitutions.</li>
<li><b>League table</b>: tap <b>Waive penalty</b>. Set the team-battle bonus places.</li>
<li><b>Playoffs</b>: tap <b>Create match</b>. Set the days and the colours.</li>
<li><b>Rules</b>: tap <b>Edit rules</b>. Paste the rulebook.</li>
<li><b>Setup</b>: tap <b>Download season backup (JSON)</b> after each round.</li>
</ul>
<h3>Replace a player</h3>
<ol>
<li>Open <b>Setup</b>. Open <b>Replace a player</b>.</li>
<li>Pick the team and the player who leaves.</li>
<li>Pick the reason: Disqualified or Withdrew.</li>
<li>Pick the first round the player misses. The replacement plays from that round.</li>
<li>Enter the replacement's name and Lichess ID. The email is optional.</li>
<li>Tick the check box. Tap <b>Replace player</b>. The app cannot undo a replacement.</li>
</ol>
<ul>
<li>The replacement takes the pot of the player who leaves.</li>
<li>Past games and results stay.</li>
<li>In lineups of that round and later, the replacement takes the board of the leaving player.</li>
<li>A replacement does not use a substitution.</li>
<li>Captains cannot pick the leaving player.</li>
<li>If the leaving player was captain, pick a new captain on <b>Setup</b> then <b>Captains</b>.</li>
<li>The replacement registers with the same Lichess ID to sign in.</li>
<li>If you do not know the replacement yet, leave the replacement fields empty. The player leaves the team. Lineups that are already in keep the player: the captain or a host changes them.</li>
<li>Add the replacement later with the same form.</li>
</ul>
<h3>Playoffs and ties</h3>
<ul>
<li>Captains can use a Destiny Swap within 2 hours after the lineups show.</li>
<li>In a tiebreak, a host can pick the player if several players share the fewest league games.</li>
</ul>`;

export function guideHtml(role) {
  const open = (r) => (role === r || (role !== 'captain' && role !== 'host' && r === 'player') ? ' open' : '');
  return `<p class="sub">SPL League Desk manages lineups, time slots and results for the chess league. Open it at https://equibull.github.io/spl-league-desk/.</p>
<details${open('player')}><summary><b>Players</b></summary>${PLAYERS}</details>
<details${open('captain')}><summary><b>Captains</b></summary>${CAPTAINS}</details>
<details${open('host')}><summary><b>Organizers and hosts</b></summary>${HOSTS}</details>`;
}
