// Writes the comparison table into public/index.html, between the "compare" comments, and the report cards between the "reports" comments: node packages/website/compare.mjs
// Every fact was read on 26 December 2026. The source stands beside it; change a cell only with a new source.
import fs from 'node:fs';
const F = new URL('public/index.html', import.meta.url), GH = 'https://github.com/';
const MK = { y: '<svg class="mk y" viewBox="0 0 16 16" role="img" aria-label="Yes"><path d="M3.5 8.5 6.5 11.5 12.5 4.5"/></svg>', n: '<svg class="mk n" viewBox="0 0 16 16" role="img" aria-label="No"><path d="m4.5 4.5 7 7M11.5 4.5l-7 7"/></svg>' };
const y = (t) => ['y', t], n = (t) => ['n', t], NL = ['nl', 'Not listed'];
const size = (mb, t) => ['', `<b class="cx-v">${mb} MB</b><small>${t}</small>`];
// A short value in the cell. The words that name the reports open a card (reports.js); the reports themselves stay out of the table.
const rep = (value, words, id) => ['', `${value} · <a class="rp-t" href="#rp-${id}" role="button" aria-haspopup="dialog" aria-expanded="false" aria-controls="rp-${id}">${words}</a>`];
const CB = 'steipete/CodexBar', CC = 'XueshiQiao/CCSwitcher';

// The mark in compare-marks/ (transparent, without the app tile), the name and the kind of tool.
const APPS = [
  ['codexbar.svg', 'CodexBar', 'Menu bar app'],               // github.com/steipete/CodexBar, v0.88.3
  ['claude-swap.svg', 'claude-swap', 'Command line tool'],    // github.com/realiti4/claude-swap, v1.8.0
  ['ccswitcher.svg', 'CCSwitcher', 'Menu bar app'],           // github.com/XueshiQiao/CCSwitcher, v2.3.1
  ['ccusage.svg', 'ccusage', 'Command line tool'],            // github.com/ccusage/ccusage (was ryoppippi/ccusage), v20.1.4
  ['browser.svg', 'Browser dashboards', "Each provider's website"],
  ['status.svg', 'Status commands', 'Built into each tool'],
];
const ROWS = [
  // Release files in decimal MB: Switch .zip 28,776,272 bytes, CodexBar .zip 89,724,896, CCSwitcher.dmg 7,902,234, claude_swap wheel 546,283,
  // ccusage npm tarballs 36,971 + 3,423,935.
  ['Download size', size(28.8, 'Version 3.16.0'), size(89.7, 'Version 0.88.3, 3.1 times the size of Switch'), size(0.5, 'Also needs Python 3.12 or later'), size(7.9, 'Version 2.3.1, for Claude Code only'), size(3.5, 'npm package for Apple silicon'), ['', 'Nothing to download'], ['', 'Included in each tool']],
  // #5795 is CodexBar's own before and after test of the change that shipped in 0.88.2. #5582 was reported on 0.86.0 and 0.87.0; 0.88.0 changed the web view
  // cleanup, and its developer could not repeat the spike. #5907 (open) measures the Antigravity command that CodexBar starts. CCSwitcher #59 was fixed in 2.1.5.
  ['Memory and CPU', ['', 'About 68 MB when idle, 0.6% CPU over a day'], rep('46 to 142 MB', 'high CPU reports', 'codexbar'), NL, rep('5 GB at launch', '1 fixed report', 'ccswitcher'), ['', 'Used only while a command runs'], ['', 'Depends on the browser'], ['', 'Used only while a command runs']],
  // CodexBar docs/configuration.md: cookieSource auto (browser import), manual or off. The other three have no cookie code in their source.
  ['Browser cookies', y('Never read'), n('Read from your browser for many providers, unless you turn it off'), y('Not read'), y('Not read'), y('Not read'), n('Needed to stay signed in'), ['', 'Not needed']],
  // CodexBar docs/codex.md: "OpenAI web dashboard (optional, off by default)", "in a hidden WebView".
  ['Web views', y('None, built with Swift and SwiftUI'), n('Hidden WebKit page for optional OpenAI dashboard data'), y('None, built with Python'), y('None, built with Swift and SwiftUI'), y('None, built with Rust'), n('Runs in a browser'), ['', 'Depends on the tool']],
  ['Where you see usage', ['', 'Menu bar, app window and terminal'], ['', 'Menu bar, widgets and terminal'], ['', 'Terminal, with an optional menu bar app'], ['', 'Menu bar and desktop widgets'], ['', 'Terminal'], ['', 'A browser tab for each tool'], ['', 'A command in each tool']],
  ['Tools and providers', ['', '78'], ['', '120'], ['', 'Claude Code'], ['', 'Claude Code'], ['', '20'], ['', 'One on each website'], ['', 'One for each command']],
  // CodexBar docs/codex.md (promote) and docs/claude.md ("claude-swap accounts (opt-in)", runs cswap --switch-to).
  ['Switches the login', y('For 17 coding tools'), y('For Codex, and for Claude Code if you also install claude-swap'), y('For Claude Code'), y('For Claude Code'), n('Reports usage only'), n('Sign out, then sign in again'), n('Reports the active login only')],
  ['Logins side by side', y('Work and personal accounts'), y('For Codex and some other providers'), y('For Claude Code'), y('For Claude Code'), n('No list of accounts'), n('One sign-in at a time'), n('The active login only')],
  // CCSwitcher release 2.3.1: "If the current account's sign-in cannot be saved first, the switch stops".
  ['Backs up the old login', y('Before every switch'), y('For Codex'), y('When you add an account'), y('Before every switch'), ['', 'No switching'], ['', 'No switching'], ['', 'No switching']],
  ['Reset times', y('Countdowns in the menu bar'), y('Countdowns'), y('5-hour and 7-day'), y('Session and weekly'), y('Claude 5-hour block'), ['', 'One website at a time'], ['', 'One tool at a time']],
  // claude-swap menubar.py: notifications for an automatic switch, a quarantined account and all accounts exhausted. CCSwitcher: no notification code.
  ['Usage alerts', y('When little is left, and at reset'), y('Optional notifications'), ['', 'After an automatic switch, or when every account is used up'], n('No Mac notifications'), ['', 'Warnings in the report'], n('No Mac notifications'), n('Only if you script them')],
  ['Token history', y('By account, model and project'), y('By model, if the provider has it'), ['', 'By account and prompt'], ['', 'Daily cost, with the models used'], y('By model and project'), ['', 'Separate on each website'], n('Not combined')],
  // claude-swap list_view.py prints the address, also beside an alias. CCSwitcher Account.swift masks unless "showFullEmail" is on.
  ['Hides your email', y('Aliases for every account'), y('Numbered labels'), n('Shows the address'), y('Masked until you turn it off'), ['', 'Shows no accounts'], n('Shows the real address'), n('Prints the account')],
  ['Runs on', ['', 'macOS 14 or later, Apple silicon'], ['', 'macOS 14 or later, Linux'], ['', 'macOS, Linux, Windows'], ['', 'macOS 14 or later'], ['', 'macOS, Linux, Windows'], ['', 'Any browser'], ['', 'Where the tool runs']],
  ['Source code', ...Array(5).fill(y('Open, MIT license')), ['', 'Depends on the provider'], ['', 'Depends on the tool']],
];
// The card behind each rep(): the tool, its picture, then one row for each report: the value, what was measured, and the source on GitHub.
const REPORTS = {
  codexbar: ['CodexBar', 'codexbar.webp', [
    ['46 to 142 MB of memory', "The developer's own test for version 0.88.2: 46 MB at rest and up to 142 MB at launch.", CB, 'pull', 5795],
    ['45 to 69% CPU', 'One user report on versions 0.86 and 0.87, in the hidden web page. Version 0.88 changed that code, and the developer could not repeat the spike.', CB, 'issues', 5582],
    ['100 MB of disk reads', 'One user report on version 0.88.3, for each Antigravity check. The report is still open.', CB, 'issues', 5907],
  ]],
  ccswitcher: ['CCSwitcher', 'ccswitcher.webp', [
    ['5 GB more memory at launch', 'One user report on version 2.1.4. Fixed in version 2.1.5.', CC, 'issues', 59],
  ]],
};
const card = ([id, [name, pic, rows]]) => `<div class="rp" id="rp-${id}" role="dialog" aria-labelledby="rp-${id}-t" tabindex="-1"><div class="rp-h"><img src="assets/compare/${pic}" width="28" height="28" alt=""><p id="rp-${id}-t"><b>${name}</b><span>Memory and CPU reports</span></p><button type="button" class="rp-x" aria-label="Close"><svg aria-hidden="true"><use href="#i-x"/></svg></button></div><ul>${rows.map(([v, t, repo, kind, n]) => `<li><b>${v}</b><p>${t}</p><a href="${GH}${repo}/${kind}/${n}" target="_blank" rel="noopener">${kind === 'pull' ? 'Pull request' : 'Issue'} ${n} on GitHub<svg aria-hidden="true"><use href="#i-right"/></svg></a></li>`).join('')}</ul></div>`;
const td = ([k, t], i) => `<td class="${i ? '' : 'us'}${k === 'nl' ? ' nl' : ''}"><span>${MK[k] || ''}<span>${t}</span></span></td>`;
// switch.webp is the app icon without its empty border, so it can touch an edge.
const ci = (pic) => `<span class="ci" aria-hidden="true">${pic}</span>`;
// The other marks are inline, so comphead.css can set their tones.
const mark = (f) => fs.readFileSync(new URL('compare-marks/' + f, import.meta.url), 'utf8').trim().replace('<svg xmlns="http://www.w3.org/2000/svg"', '<svg class="cm"');
const head = `<thead><tr><td></td><th scope="col" class="us">${ci('<img src="assets/compare/switch.webp" width="84" height="84" alt="">')}<span class="cp-n"><b>Switch</b><small>Mac app and terminal</small></span></th>${APPS.map(([f, name, sub]) => `<th scope="col" class="cp">${ci(mark(f))}<span class="cp-n"><b>${name}</b><small>${sub}</small></span></th>`).join('')}</tr></thead>`;
for (const r of ROWS) if (r.length !== APPS.length + 2) throw Error('wrong number of cells: ' + r[0]);
const body = ROWS.map(([h, ...c]) => `        <tr><th scope="row">${h}</th>${c.map(td).join('')}</tr>`).join('\n');
const html = fs.readFileSync(F, 'utf8'), re = /(<!-- compare:start[^>]*-->)[\s\S]*?(<!-- compare:end -->)/, re2 = /(<!-- reports:start[^>]*-->)[\s\S]*?(<!-- reports:end -->)/;
if (!re.test(html) || !re2.test(html)) throw Error('compare or reports comments are missing in index.html');
if (/#\d{3,}/.test(body.replace(/href="[^"]*"/g, ''))) throw Error('an issue number is in a table cell: it belongs in REPORTS');
fs.writeFileSync(F, html.replace(re, (_, a, b) => `${a}\n      ${head}\n      <tbody>\n${body}\n      </tbody>\n      ${b}`).replace(re2, (_, a, b) => `${a}\n${Object.entries(REPORTS).map(card).join('\n')}\n${b}`));
console.log(ROWS.length, 'rows,', APPS.length + 1, 'columns,', Object.keys(REPORTS).length, 'report cards');
