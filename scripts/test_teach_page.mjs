// Offline test of the page's card «فیدرها و ارتفاع‌ها» (production-cycle plan step 16): the card that teaches the
// server's feeder and cycle data (feeders.json, cycle.json; docs/CYCLE-DATA.md) - each feeder's pocket and pick depth, the
// board's touch points, the tips, the packages, the reject bin, the Z timing model and the cycle settings. It moves nothing
// and opens no socket: the page's one inline script runs unchanged in a node vm against a DOM that keeps what is written to
// it, a fake clock, and a small simulated server that answers on loopback names only.
//
//   node scripts/test_teach_page.mjs [path/to/index.html] [path/to/webui-server.ps1]
//
// What it proves, in order:
//   1  every refusal code the server's step-15 section and routes can answer with has a Persian entry in REFUSAL_CODE_FA,
//      including the codes that reach a route through a variable ($cr.code, $gate.code, $h.problem, New-CycleProblem's second
//      argument, `$out.problem = "..."`) - the literal scan of test_page_board_reports.mjs cannot see those; and the gate
//      refusals that carry no code at all (Get-GantryReadyProblem and its siblings) have a Persian rule by their text;
//   2  the card is in the page as the plan lists it, its buttons carry the handlers they should, exactly the buttons that move
//      something carry data-motion, and the card names no route, timer or storage that it should not;
//   3  the card boots with no request and no poller, reads when the tab opens (one read at a time) and after its own writes;
//   4  each button calls its route with the query the server reads, and nothing else;
//   5  a refusal is shown in Persian under its code and changes nothing; an answer that is not understood, a lost one and an
//      aborted one make the card read the files again; one request at a time (a write is not started while a read is in flight,
//      the reload button is refused during a write, a write's answer is never replaced by an older read);
//   6  every value that comes from the server is escaped wherever it is drawn;
//   7  «برو ببین» ends its wait only on a status that is idle AND has the counter on the point sent (a status that says idle with
//      the old counters, as a read from before the move began or a snapshot up to 1 s old does, is not the end of the move), claims
//      no arrival, and is PENDING from the moment its request is sent: ▼ is refused meanwhile (▲ and ▲▲ never are); a visit whose
//      answer is lost or not understood says the gantry may be moving and waits all the same; a record made under another datum
//      is asked about first; the nozzle's ▲ ▼ ▲▲ go by the Z step of the page;
//   8  (sections 7e to 8) the card's number boxes are text boxes (a typo is never taken for an empty box), the Z step chips show
//      the page's step, the Z timing question shows the figures in use and calls out a lower one, the motion routines' own
//      comments restate the residuals, and the feeder panel restates them beside «برو ببین».
//
// WARNING Nothing here is a safety function, and neither is the card. A green run says the page sends what it should and shows
// what the server said; it says nothing about the machine. The standing residuals are unchanged: a single-channel E-stop that
// needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the
// soft limits live only in the PowerShell host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so
// a Z height is a belief and a depth the page shows is the depth the server commanded; the effect of 106r on a Z lift is
// unproven. Not verified here: anything on the machine, and a real browser (this is a vm with a stand-in DOM).
import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const here = dirname(fileURLToPath(import.meta.url));
const pagePath = resolve(process.argv[2] || join(here, '..', 'webui', 'index.html'));
const serverPath = resolve(process.argv[3] || join(here, '..', 'webui-server.ps1'));

let failures = 0;
function report(name, ok, detail) {
  if (ok) console.log(`PASS ${name}`);
  else { console.log(`FAIL ${name}` + (detail ? ` (${detail})` : '')); failures++; }
}
function done() {
  console.log(`failures: ${failures}`);
  process.exit(failures ? 1 : 0);
}
const uniq = a => [...new Set(a)].sort();
const PERSIAN = /[؀-ۿ]/;
const clone = o => (o === undefined ? undefined : JSON.parse(JSON.stringify(o)));

// ============================== 1. the server's codes, and the page's Persian for them ==============================
const server = readFileSync(serverPath, 'utf8').replace(/^﻿/, '');
const serverLines = server.split('\n');
// A top-level function's text, from its line to the first line that is a closing brace at column 0.
function fnBody(name) {
  const i = serverLines.findIndex(l => l.startsWith('function ' + name + ' ') || l.startsWith('function ' + name + '(') || l === 'function ' + name);
  if (i < 0) return '';
  let j = i + 1;
  while (j < serverLines.length && !serverLines[j].startsWith('}')) j++;
  return serverLines.slice(i, j + 1).join('\n');
}
const secOpen = '# ---- Production-cycle data (plan step 15, 2026-10-21)';
const secClose = '\n# Shared Live Machine State\n';
const rtOpen = '# ---- Production-cycle data (plan step 15, docs/CYCLE-DATA.md)';
const rtClose = "            # Z home: the vendor's head reset (parameters + 101w, Invoke-HeadInit).";
const i0 = server.indexOf(secOpen), i1 = server.indexOf(secClose), r0 = server.indexOf(rtOpen), r1 = server.indexOf(rtClose);
report('the step-15 section and its routes are found in the server', i0 >= 0 && i1 > i0 && r0 > i1 && r1 > r0, `${i0} ${i1} ${r0} ${r1}`);
const section = server.slice(i0, i1);
const routes = server.slice(r0, r1);
const scan = section + '\n' + routes;

// Where a code can come from. A route answers `Send-Refusal $cr.text $cr.code`: the code is a variable there, so the literal
// scan of a Send-Refusal call finds none. The codes are written where the failure is made - New-CycleProblem / New-CycleFailure
// (the code is the last argument), `code = "..."` / `problem = "..."` in a helper's result - and they flow through variables.
const stepCodes = [];
for (const m of scan.matchAll(/^.*New-Cycle(?:Problem|Failure)\b.*"([a-z][a-z0-9_]*)"\)/gm)) stepCodes.push(m[1]);
for (const m of scan.matchAll(/\b(?:problem|code)\s*=\s*"([a-z][a-z0-9_]*)"/g)) stepCodes.push(m[1]);
// A call that is split over lines, or one that passes the code in single quotes, would escape the two scans above.
for (const m of scan.matchAll(/New-Cycle(?:Problem|Failure)\b[^\n]*"([a-z][a-z0-9_]*)"\s*\)+\s*(?:\}|;|$)/gm)) stepCodes.push(m[1]);
for (const m of scan.matchAll(/\b(?:problem|code)\s*=\s*'([a-z][a-z0-9_]*)'/g)) stepCodes.push(m[1]);
// The gate texts of the stop (Get-StopRefusal) carry a code too: a feeder visit and a move go through it.
const actuatorCodes = [];
for (const l of serverLines) {
  const t = l.trim();
  if (t.startsWith('#') || t.startsWith('function ') || !/\bNew-ActuatorRefusal\s/.test(t)) continue;
  const m = /"([a-z][a-z0-9_]*)"\s*\)\s*(?:\}.*)?$/.exec(t);
  if (m) actuatorCodes.push(m[1]);
}
const codes = uniq(stepCodes.concat(actuatorCodes));
const MUST_SCAN = ['feeder_id', 'nozzle_id', 'feeder_value', 'request_empty', 'feeders_file', 'feeders_write', 'cycle_file', 'cycle_write',
  'gantry_position_unread', 'outside_soft_limits', 'nozzle_height_unknown', 'depth_not_below_home', 'depth_over_max', 'tip_unknown',
  'feeder_not_taught', 'calibration_unreadable', 'calibration_missing', 'calibration_frame', 'top_link_missing', 'offset_missing',
  'nozzle_not_at_pocket', 'head_rebooted', 'nozzle_busy', 'nozzle_unconfirmed', 'gantry_moving', 'readback_refused', 'board_full',
  'tip_is_reference', 'tip_focus_not_measured', 'tip_touch_pair_missing', 'tip_source', 'package_unknown', 'package_value',
  'reject_station_missing', 'drop_depth', 'z_timing_value', 'cycle_value', 'blow_polarity_unproven',
  'pick_depth_missing', 'board_points_insufficient', 'board_degenerate', 'place_outside_touched_area', 'target_not_number',
  'stop_pending', 'stop_halted', 'nozzle_cannot_reach_feeder'];
const notScanned = MUST_SCAN.filter(c => !codes.includes(c));
report('the scan finds every code docs/CYCLE-DATA.md lists, those written through variables among them (not found: ' + notScanned.join(', ') + ')',
  notScanned.length === 0 && stepCodes.length >= 40, `${stepCodes.length} step-15 codes`);
// The reason a literal scan is not enough, as a fact about the server: every route passes its code in a variable.
const sendRefusals = routes.split('\n').filter(l => /\bSend-Refusal\b/.test(l) && !l.trim().startsWith('#'));
report('every Send-Refusal of the step-15 routes passes the code in a variable ($cr.code), so only the sources above can name them',
  sendRefusals.length >= 12 && sendRefusals.every(l => /Send-Refusal \$cr\.text \$cr\.code/.test(l)), `${sendRefusals.length} calls`);
// The three gates the routes run first do not name a code of their own, except for the STOP: the card translates them by text.
const gateFns = ['Get-GantryReadyProblem', 'Get-GantryOffTargetRefusal', 'Start-GantryMoveTo', 'Get-ArmedRefusal', 'Get-GantrySettledProblem', 'Get-NozzleWorkGate'];
const gateCodes = [];
for (const f of gateFns) for (const m of fnBody(f).matchAll(/"([a-z][a-z0-9_]*)"\s*\)+\s*(?:\}.*)?$/gm)) gateCodes.push(m[1]);
const gateCodeSet = uniq(gateCodes.filter(c => /^[a-z]+(_[a-z0-9]+)+$/.test(c)));

const html = readFileSync(pagePath, 'utf8');
const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
if (scripts.length !== 1) { report(`the page has exactly one inline script (found ${scripts.length})`, false); done(); }
const code = scripts[0][2];
const lineOffset = html.slice(0, scripts[0].index + scripts[0][0].indexOf('>') + 1).split('\n').length - 1;
const syntax = spawnSync(process.execPath, ['--check', '-'], { input: code, encoding: 'utf8' });
report('node --check on the whole inline script', syntax.status === 0, (syntax.stderr || '').trim().split('\n').slice(0, 5).join(' | '));
if (syntax.status !== 0) done();

const fa0 = html.indexOf('const REFUSAL_CODE_FA = {');
const fa1 = html.indexOf('\n};', fa0);
const faTable = html.slice(fa0, fa1);
const faKeys = new Set([...faTable.matchAll(/^  ([a-z][a-z0-9_]*):/gm)].map(m => m[1]));
const noFa = codes.filter(c => !faKeys.has(c));
report('every step-15 refusal code has an entry in the page\'s REFUSAL_CODE_FA (' + codes.length + ' codes; without one: ' + noFa.join(', ') + ')', noFa.length === 0 && fa0 > 0 && fa1 > fa0);
report('... the codes the gates can name (the STOP) are in that list too', gateCodeSet.every(c => codes.includes(c) || faKeys.has(c)), gateCodeSet.join(', '));

// ============================== 2. the page: the card as built ==============================
const cardStart = html.indexOf('<!-- ======================= FEEDERS AND HEIGHTS');
const cardEnd = html.indexOf('<!-- 7. JOB RUNNER TAB -->');
const cardHtml = html.slice(cardStart, cardEnd);
const fdhStart = code.indexOf('// === FDH BEGIN ===');
const fdhEnd = code.indexOf('// === FDH END ===');
const fdh = code.slice(fdhStart, fdhEnd);
report('the card markup and the FDH script block are found', cardStart > 0 && cardEnd > cardStart && fdhStart >= 0 && fdhEnd > fdhStart);
const tabStart = html.indexOf('<div class="view-panel" id="tab-feeders">');
report('the card sits inside the feeders tab', tabStart > 0 && tabStart < cardStart && html.indexOf('id="tab-runner"') > cardEnd);

// Names: no id twice in the page, no element id equal to a global of the script, no function declared twice.
const allIds = [...html.slice(0, html.indexOf('<script')).matchAll(/\sid="([^"]+)"/g)].map(m => m[1]);
const dupIds = uniq(allIds.filter((x, i) => allIds.indexOf(x) !== i));
report('no element id occurs twice in the page', dupIds.length === 0, dupIds.join(', '));
const topNames = [...code.matchAll(/^(?:async\s+)?function\s+([A-Za-z_$][\w$]*)/gm)].map(m => m[1]);
const dupFns = uniq(topNames.filter((x, i) => topNames.indexOf(x) !== i));
report('no top-level function of the page is declared twice (a second declaration would silently replace the first)', dupFns.length === 0, dupFns.join(', '));
const topVars = [...code.matchAll(/^(?:const|let|var)\s+([A-Za-z_$][\w$]*)/gm)].map(m => m[1]);
const clash = uniq(allIds.filter(x => topNames.includes(x) || topVars.includes(x)));
// fidInfo and runClock were ids and globals of the page before this card existed (the runner's); the card adds none.
report('no element id of the card has the name of a global function or variable of the script', clash.filter(x => x.startsWith('fdh')).length === 0, clash.join(', '));
report('... and the page has no id/global clash other than the two it already had (fidInfo, runClock)', clash.filter(x => !x.startsWith('fdh') && !['fidInfo', 'runClock'].includes(x)).length === 0, clash.join(', '));
const fdhNames = topNames.filter(n => n.startsWith('fdh')).concat(topVars.filter(n => n.startsWith('FDH') || n.startsWith('fdh')));
const fdhOutside = (code.slice(0, fdhStart) + code.slice(fdhEnd)).match(/\bfdh[A-Za-z]*|\bFDH[A-Za-z_]*/g) || [];
const fdhUsedOutside = uniq(fdhOutside.filter(n => !fdhNames.includes(n) && !allIds.includes(n)));   // an id in a selector (setZStep) is not a name
report('every fdh/FDH name used outside the block is defined in it', fdhUsedOutside.length === 0, fdhUsedOutside.join(', '));
report('the block defines its names with the prefix fdh/FDH only (no name that the 0201 card, the journal or the runner could own)',
  [...fdh.matchAll(/^(?:async\s+)?function\s+([A-Za-z_$][\w$]*)|^(?:const|let)\s+([A-Za-z_$][\w$]*)/gm)].every(m => /^(fdh|FDH)/.test(m[1] || m[2])));

// What the block may reach. Every route the card names, exactly; nothing that is not in the plan.
const ROUTES_EXPECTED = ['/api/cycle/board-clear', '/api/cycle/board-touch', '/api/cycle/data', '/api/cycle/package', '/api/cycle/reject/drop-depth',
  '/api/cycle/reject/set-here', '/api/cycle/set', '/api/cycle/tip', '/api/cycle/z-timing/set', '/api/feeder/depth', '/api/feeder/set',
  '/api/feeder/teach', '/api/feeder/visit'];
const fdhRoutes = uniq([...fdh.matchAll(/['"`](\/api\/[a-z\/-]+)/g)].map(m => m[1]));
report('the block names exactly the thirteen routes of the plan (GET /api/cycle/data and twelve POSTs) and no other', JSON.stringify(fdhRoutes) === JSON.stringify(ROUTES_EXPECTED), fdhRoutes.join(', '));
report('... through serverFetch (so STOP aborts them), never a bare fetch, never api() (its answer is a machine state)',
  !/\bfetch\(/.test(fdh.replace(/serverFetch\(/g, '')) && !/(^|[^A-Za-z])api\(/.test(fdh));
report('... the nozzle goes through the Heads tab\'s own jogNozZ and nozToTop, which are the page\'s only Z routes it calls',
  /await jogNozZ\(FDH\.nozzle, dir\)/.test(fdh) && /await nozToTop\(FDH\.nozzle\)/.test(fdh) && (fdh.match(/\bjogNozZ\(|\bnozToTop\(/g) || []).length === 2);
report('the block has no timer, no storage and no document.write (nothing that reads on its own or keeps state outside the page)',
  !/\bset(Interval|Timeout)\b|localStorage|sessionStorage|document\.write|insertAdjacentHTML|outerHTML|\beval\(|new Function/.test(fdh));
report('the block writes markup in exactly one place (fdhPut), so every drawn string passes the same door',
  (fdh.match(/\.innerHTML\s*=/g) || []).length === 1 && /host\.innerHTML = html;/.test(fdh));
report('the blow valve cannot be switched on from the card (its polarity is unproven): no blow_enabled anywhere in the block or the card',
  !/blow_enabled/.test(fdh) && !/blow_enabled/.test(cardHtml));

// The buttons: static, and (after a render) dynamic. A button is a motion button when its handler is one of these.
const MOTION_HANDLERS = ['fdhVisit', 'tipGoFeeder', 'fdhJog', 'fdhZTop'];
function parseButtons(markup) {
  const out = [];
  for (const m of markup.matchAll(/<button\b([^>]*)>([\s\S]*?)<\/button>/g)) {
    const attrs = m[1];
    const oc = /\sonclick="([^"]*)"/.exec(attrs);
    out.push({
      label: m[2].replace(/<[^>]*>/g, '').trim(),
      onclick: oc ? oc[1].replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&') : '',
      motion: /(^|\s)data-motion(\s|=|$)/.test(attrs),
      id: (/\sid="([^"]*)"/.exec(attrs) || [])[1] || '',
    });
  }
  return out;
}
const staticButtons = parseButtons(cardHtml);
const handlerName = b => (/^\s*([A-Za-z_$][\w$]*)\(/.exec(b.onclick) || [])[1] || '';
const byLabel = (list, label) => list.filter(b => b.label === label);
report('the card\'s static buttons: reload, add, the nozzle\'s three, the board touch and clear, each once, with the handler it should call',
  [['↻ خواندن دوباره از سرور', 'fdhReload()'], ['افزودن', 'fdhAdd()'], ['▲ بالا', 'fdhJog(-1)'], ['▼ پایین', 'fdhJog(1)'], ['▲▲ بالا تا خانه', 'fdhZTop()'],
    ['ثبت نقطهٔ سطح برد', 'fdhBoardTouch()'], ['پاک کردن همهٔ نقطه‌ها', 'fdhBoardClear()']].every(([l, fn]) => byLabel(staticButtons, l).length === 1 && byLabel(staticButtons, l)[0].onclick === fn),
  staticButtons.map(b => b.label + ' -> ' + b.onclick).join(' | '));
const staticMotion = staticButtons.filter(b => b.motion).map(b => b.id || b.label);
report('in the static markup exactly the nozzle\'s ▲ ▼ ▲▲ carry data-motion, and those three call fdhJog or fdhZTop',
  JSON.stringify(staticMotion.sort()) === JSON.stringify(['fdhZDownBtn', 'fdhZTopBtn', 'fdhZUpBtn']) && staticButtons.filter(b => MOTION_HANDLERS.includes(handlerName(b))).every(b => b.motion),
  staticMotion.join(', '));
report('the Z step chips of the card are 1, 0.1 and 0.05 mm and go to the page\'s setZStep; the Heads tab has a 0.05 chip too',
  /id="fdhZChips"[\s\S]*?data-v="1"[\s\S]*?data-v="0.1"[\s\S]*?data-v="0.05"/.test(cardHtml) && /id="zStepChips"[\s\S]{0,900}data-v="0.05"/.test(html)
  && (cardHtml.match(/onclick="setZStep\(/g) || []).length === 3);

// A block of the card with a button that moves something carries a warning of its own (as the 0201 card's blocks do), and the markup is closed.
const subBlocks = cardHtml.split('<div class="sub"').slice(1);
const motionSubs = subBlocks.filter(b => /\sdata-motion(\s|=|>)/.test(b));
report('every static block of the card with a data-motion button holds a warn-note (the nozzle block); the feeder panel\'s is checked after it is drawn',
  motionSubs.length === 1 && motionSubs.every(b => b.includes('class="warn-note"')), `${motionSubs.length} blocks`);
const countOf = (t, re) => (t.match(re) || []).length;
const cardNoComments = cardHtml.replace(/<!--[\s\S]*?-->/g, '');
// The slice ends where the next tab begins, so it holds one more </div> than it opens: the close of the feeders tab panel around the card.
const surplus = t => countOf(cardNoComments, new RegExp('</' + t + '>', 'g')) - countOf(cardNoComments, new RegExp('<' + t + '(\\s|>)', 'g'));
const unbalancedStatic = ['span', 'button', 'label', 'select'].filter(t => surplus(t) !== 0);
report('the card\'s static markup closes every span, button, label and select it opens, and its divs, with the feeders tab\'s own close after them', unbalancedStatic.length === 0 && surplus('div') === 1, unbalancedStatic.join(', ') + ' div surplus ' + surplus('div'));

// pageMotion: fdhVisit is a routine of the page in the 0201 card's sense, with the wrapper shape scripts/test_vcal_page.mjs enforces.
report('fdhVisit is the wrapper `async function fdhVisit() { return pageMotion(\'fdhVisit\', () => fdhVisitRun()); }` and fdhVisitRun appears exactly twice',
  /async function fdhVisit\(\) \{ return pageMotion\('fdhVisit', \(\) => fdhVisitRun\(\)\); \}/.test(fdh) && (fdh.match(/fdhVisitRun/g) || []).length === 2);
const paMotion = /const PAGE_MOTION_FA = \{([\s\S]*?)\n\};/.exec(code);
report('PAGE_MOTION_FA has a Persian name for fdhVisit', !!paMotion && /fdhVisit: '[^']*[؀-ۿ][^']*'/.test(paMotion[1]));

// Residuals: restated in the card (Persian) and in the block's comment (English); they cannot be dropped without this failing.
const RESIDUALS_EN = [/single-channel/i, /external device\s+monitoring \(EDM\)/i, /guard interlock/i, /travel limit/i, /racking/i, /acknowledge nothing|acknowledges nothing/i, /106r/];
const flat = t => t.replace(/\n\s*(\/\/|\*)?\s?/g, ' ');   // a comment block read as one line
const fdhComment = flat(fdh.slice(0, fdh.indexOf('const FDH_Z_STEPS')));
report('the FDH block\'s comment restates every standing residual (single-channel E-stop that needs a person, EDM, guard interlock, travel limit, racking, boards acknowledge nothing, 106r)',
  RESIDUALS_EN.every(re => re.test(fdhComment)) && /needs a person/.test(fdhComment), RESIDUALS_EN.filter(re => !re.test(fdhComment)).join(' '));
const cardComment = flat(cardHtml.slice(0, cardHtml.indexOf('<div class="card" id="fdhCard">')));
report('the card\'s markup comment restates them too', RESIDUALS_EN.every(re => re.test(cardComment)) && /needs a person/.test(cardComment), RESIDUALS_EN.filter(re => !re.test(cardComment)).join(' '));
const RESIDUALS_FA = [/تک‌کاناله/, /فقط با دست شما/, /\(EDM\)/, /قفل در محافظ/, /حد حرکت/, /Y1/, /Y2/, /تأیید نمی‌کنند/, /106r/, /دست روی E-Stop/];
const warnTop = /id="fdhWarn">([^<]*)</.exec(cardHtml);
report('the warning at the top of the card says each residual in Persian, and that nothing here is a safety function',
  !!warnTop && RESIDUALS_FA.every(re => re.test(warnTop[1])) && /عملکرد ایمنی ندارد/.test(warnTop[1]), warnTop ? RESIDUALS_FA.filter(re => !re.test(warnTop[1])).join(' ') : 'no warning');
const warnNoz = cardHtml.slice(cardHtml.indexOf('id="fdhNozBlock"'), cardHtml.indexOf('id="fdhFeedersBlock"'));
report('the nozzle block carries its own warning: the height shown is commanded, not measured; no sensor; every residual',
  /warn-note/.test(warnNoz) && /فرمان‌داده‌شده است، نه اندازه‌گیری/.test(warnNoz) && RESIDUALS_FA.every(re => re.test(warnNoz.slice(warnNoz.indexOf('warn-note')))));

// Design tokens: every var(--x) of the card's style block is defined by the page, and every rule is scoped to the card.
const styleBlock = (/<style id="fdhStyles">([\s\S]*?)<\/style>/.exec(html) || [])[1] || '';
const definedVars = new Set([...html.matchAll(/(--[a-z0-9-]+)\s*:/g)].map(m => m[1]));
const usedVars = uniq([...styleBlock.matchAll(/var\((--[a-z0-9-]+)/g)].map(m => m[1]));
report('the card\'s style block uses only design tokens the page defines', styleBlock.length > 100 && usedVars.every(v => definedVars.has(v)), usedVars.filter(v => !definedVars.has(v)).join(', '));
const selectors = [...styleBlock.replace(/\/\*[\s\S]*?\*\//g, '').matchAll(/(?:^|\})\s*([^{}@\s][^{}]*)\{/g)].map(m => m[1].trim()).flatMap(s => s.split(',').map(x => x.trim()));
report('... and every one of its rules is scoped to #fdhCard', selectors.length > 5 && selectors.every(s => s.startsWith('#fdhCard')), selectors.filter(s => !s.startsWith('#fdhCard')).join(' | '));

// ============================== the booted page ==============================
// Enough of a DOM for the page to boot, in which innerHTML and textContent share one content as in a DOM, and an element written
// into a host by innerHTML exists only while that markup is there (an input a re-render replaced is a new input with its stored
// value, not the one the operator typed into - the property the card's draft handling is for).
const escText = v => String(v).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;').replace(/'/g, '&#39;');
const textOf = m => String(m).replace(/<[^>]*>/g, '').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&amp;/g, '&');
const unescAttr = s => String(s).replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&');
const DYNAMIC_ID = /^fdh(Pkg_|F[A-Z]|S[A-Z]|Drop$|ZBase$|ZPer$)/;   // ids the card draws itself; before they are drawn there is no such element

function baseStatus() {
  return {
    armed: true, gantry_enabled: true, datum_set: true, moving: false, x: 100.5, y: 50.25, datum_id: 'D1', datum_source: 'switch_home',
    z_homed: true, z_unhomed: [], z_heights: { z_1: 520, z_2: 0, z_3: 0, z_4: 0, z_5: 0, z_6: 0, z_7: 0, z_8: 0 },
    z_belief: { nozzles: [{ nozzle: 1, cmd_steps: 520, busy_ms_left: 0, held: false }] },
    r_steps: {}, rotations: {}, nozzle_count: 8, z_cfg: { z_pulses_per_mm: 100, nozzle_count: 8 },
    motion_cfg: { level: 1 }, gantry_cfg: { cam_xx: null, bcam_xx: null }, last: '', valves: {}, lights: {}, server_started: 'boot-1',
  };
}
const FEEDER_DEFAULT = Object.freeze({
  x_mm: null, y_mm: null, xy_source: '', datum_id: '', datum_source: '', taught_at: '', pick_depth_mm: null, depth_source: '', depth_nozzle: null,
  depth_delta_mm: null, depth_at: '', pocket_angle_deg: 0, pocket_angle_source: 'assumed', interval_ms: 50, interval_source: 'legacy',
  tape_settle_ms: 50, tape_settle_source: 'assumed', kind: 'unknown', advance: 'before_pick', advance_source: 'assumed', enabled: true,
});
// The cycle view as GET /api/cycle/data answers it (Get-CycleView), with the defaults of New-CycleDefaults.
function mkView() {
  return {
    file: 'cycle.json', exists: true, problem: '',
    cycle: {
      version: 1, z_timing: { base_ms: 300, ms_per_mm: 100, source: 'assumed' }, r_timing: { base_ms: 300, ms_per_deg: 3, source: 'assumed' }, ref_nozzle: 1, tips: {},
      board: { margin_mm: 3, points: [] },
      packages: { '0201': { thickness_mm: 0.23, source: 'nominal' }, '0402': { thickness_mm: 0.35, source: 'nominal' }, '0603': { thickness_mm: 0.45, source: 'nominal' },
        '0805': { thickness_mm: 0.6, source: 'nominal' }, '1206': { thickness_mm: 0.6, source: 'nominal' } },
      place_press_mm: { mm: 0, source: 'assumed' }, pick_bite_mm: { mm: 0, source: 'assumed' }, hover_mm: { mm: 5, source: 'assumed' },
      dwell: { pick_ms: 0, place_ms: 0, source: 'vendor' }, blow: { enabled: false, ms: 120, source: 'assumed' },
      reject: null, head_reset_keeps_held: false, console_presence_pause: true, first_run_done: { air: false, pick_to_reject: false, production: false },
    },
    board: { points: 0, surface: { problem: '', used: 0, untipped: 0, datum_mismatch: 0 } },
    feeders: { feeder_count: 80, file: 'feeders.json', exists: true, problem: '', feeders: {} },
    datum_id: 'D1', datum_source: 'switch_home',
    z_timing_in_use: { base_ms: 300, ms_per_mm: 100, source: 'assumed' },
    z_max_down_mm: 42, z_pulses_per_mm: 100, nozzle_count: 8,
    park: { note: 'x' }, load_problems: { cycle: '', feeders: '' },
  };
}
const rec = over => Object.assign({}, FEEDER_DEFAULT, over);
const taughtRec = (x, y, over) => rec(Object.assign({ x_mm: x, y_mm: y, xy_source: 'taught_topcam', datum_id: 'D1', datum_source: 'switch_home', taught_at: '2026-10-21T08:15:30.1234567Z' }, over || {}));

// The page in a vm, a simulated server on loopback names, a fake clock. Returns the handle every test below uses.
async function bootPage() {
  const clock = { now: 9_000_000, timers: new Map(), nextId: 1 };
  const requests = [];
  const errors = [];
  const rules = [];                 // { match(r), reply(r), once }: an answer other than the simulated server's
  const held = [];                  // answers left unanswered until release()
  const confirms = [];              // the texts the page asked confirm() with
  const confirmAnswers = [];        // what the next confirm() answers (default true)
  const world = { status: baseStatus(), view: mkView(), visitPolls: 2, visitOffset: [0, 0], visitTarget: null, polls: 0 };
  const byId = new Map();
  const owned = new Map();          // host id -> the ids its markup created
  const chips = new Map();          // selector -> the chip objects
  const staticIds = new Set(allIds);

  function registerMarkup(hostId, markup) {
    for (const id of owned.get(hostId) || []) byId.delete(id);
    const ids = [];
    for (const m of markup.matchAll(/<(input|select)\b([^>]*)>/g)) {
      const attrs = m[2];
      const idm = /\sid="([^"]+)"/.exec(attrs);
      if (!idm) continue;
      const id = unescAttr(idm[1]);
      const preset = { id, type: m[1] === 'select' ? 'select-one' : unescAttr((/\stype="([^"]*)"/.exec(attrs) || [, 'text'])[1]) };
      if (m[1] === 'input') {
        const vm_ = /\svalue="([^"]*)"/.exec(attrs);
        preset.value = vm_ ? unescAttr(vm_[1]) : '';
        preset.checked = /\schecked(\s|$|=)/.test(attrs);
      } else {
        const after = markup.slice(m.index + m[0].length);
        const body = after.slice(0, after.indexOf('</select>'));
        const sel = /<option\b[^>]*\svalue="([^"]*)"[^>]*\sselected/.exec(body) || /<option\b[^>]*value="([^"]*)"/.exec(body);
        preset.value = sel ? unescAttr(sel[1]) : '';
      }
      byId.set(id, makeElement('#' + id, preset));
      ids.push(id);
    }
    owned.set(hostId, ids);
  }
  function makeElement(name, preset) {
    const store = new Map(Object.entries(preset || {}));
    const kids = new Map();
    const attrs = new Map();
    const hostId = name.startsWith('#') ? name.slice(1) : '';
    return new Proxy(function () {}, {
      get(t, p) {
        if (p === Symbol.toPrimitive) return () => '';
        if (p === Symbol.iterator) return function* () {};
        if (typeof p === 'symbol' || p === 'then') return undefined;
        if (p === 'innerHTML') return store.has('__markup') ? store.get('__markup') : '';
        if (p === 'textContent' || p === 'innerText') return store.has('__markup') ? textOf(store.get('__markup')) : '';
        if (p === 'setAttribute') return (k, v) => { attrs.set(k, String(v)); };
        if (p === 'getAttribute') return k => (attrs.has(k) ? attrs.get(k) : null);
        if (p === 'removeAttribute') return k => { attrs.delete(k); };
        if (p === 'attrs') return attrs;
        // A number box of a browser (type="number"): text it cannot read as a number gives value '' and validity.badInput - which is what an
        // empty box gives too, so a card that reads only `.value` takes a typo for an empty field. A text box gives what was typed.
        if (store.get('type') === 'number' && (p === 'value' || p === 'validity')) {
          const raw = String(store.has('value') ? store.get('value') : '');
          const readable = raw.trim() === '' || /^-?(\d+\.?\d*|\.\d+)([eE][-+]?\d+)?$/.test(raw.trim());
          if (p === 'value') return readable ? raw.trim() : '';
          return { badInput: !readable };
        }
        if (store.has(p)) return store.get(p);
        if (p === 'value') return '';
        if (p === 'checked' || p === 'disabled' || p === 'hidden') return false;
        if (p === 'length') return 0;
        if (!kids.has(p)) kids.set(p, makeElement(`${name}.${String(p)}`));
        return kids.get(p);
      },
      set(t, p, v) {
        if (p === 'innerHTML') {
          const s = v === null || v === undefined ? '' : String(v);
          store.set('__markup', s);
          if (hostId) registerMarkup(hostId, s);
        } else if (p === 'textContent' || p === 'innerText') {
          store.set('__markup', escText(v === null || v === undefined ? '' : v));
          if (hostId) registerMarkup(hostId, '');
        } else store.set(p, v);
        return true;
      },
      apply() { return makeElement(`${name}()`); },
    });
  }
  const document = makeElement('document');
  document.hidden = false;
  document.getElementById = id => {
    if (byId.has(id)) return byId.get(id);
    if (DYNAMIC_ID.test(id) && !staticIds.has(id)) return null;
    byId.set(id, makeElement(`#${id}`));
    return byId.get(id);
  };
  // The chips markChips() finds: the buttons with a data-v of the two Z step groups.
  const chipGroup = (groupId) => {
    const m = new RegExp(`id="${groupId}"[^>]*>([\\s\\S]*?)</div>`).exec(html);
    const out = [];
    if (m) for (const b of m[1].matchAll(/<button\b[^>]*data-v="([^"]+)"/g)) out.push({ dataset: { v: b[1] }, pressed: null, setAttribute(k, v) { if (k === 'aria-pressed') this.pressed = v; } });
    return out;
  };
  const chipSel = { '#zStepChips [data-v]': chipGroup('zStepChips'), '#fdhZChips [data-v]': chipGroup('fdhZChips') };
  document.querySelectorAll = sel => chipSel[sel] || [];

  const mkResponse = out => ({
    ok: out.httpOk !== false, status: out.httpOk === false ? 500 : 200,
    json: out.garbage ? async () => { throw new SyntaxError('Unexpected token < in JSON'); } : async () => clone(out.body),
    text: async () => JSON.stringify(out.body),
  });
  const deliver = (out, opts) => new Promise((res, rej) => {
    const sig = opts.signal;
    const abort = () => rej(new DOMException('The operation was aborted.', 'AbortError'));
    if (sig) { if (sig.aborted) return abort(); sig.addEventListener('abort', abort, { once: true }); }
    if (out.throws) return rej(new TypeError('Failed to fetch'));
    if (out.hold) { held.push(() => res(mkResponse(out))); return; }
    res(mkResponse(out));
  });
  const refusal = (text, code) => ({ body: Object.assign(clone(world.status), { error: text, code: code || '' }) });
  // The simulated server: it answers like the real one in shape (the cycle view and success/message for a write, the machine
  // state and error/code for a refusal), applies each write to `world.view` in the simplest way, and checks nothing the real one checks.
  const okView = message => ({ body: Object.assign(clone(world.view), { success: true, message }) });
  function writeReply(r) {
    const v = world.view, c = v.cycle, q = r.query, st = world.status, fd = v.feeders.feeders;
    const n = Number(q.nozzle);
    switch (r.path) {
      case '/api/feeder/teach':
        fd[q.id] = rec(Object.assign({}, fd[q.id] || {}, { x_mm: st.x, y_mm: st.y, xy_source: 'taught_topcam', datum_id: v.datum_id, datum_source: v.datum_source, taught_at: '2026-10-21T09:00:00.0000000Z' }));
        {
          const o = okView(`Feeder ${q.id} taught at ${st.x}, ${st.y}`);
          // H1 (2026-11-12): the real server's answer carries frame_stable (and the English sentence) - set world.teachFrameStable to answer like it; left undefined, like a server from before H1.
          if (world.teachFrameStable !== undefined) { o.body.frame_stable = world.teachFrameStable; o.body.frame_note = world.teachFrameStable ? '' : 'Warning: this point was taught under a datum that cannot recur.'; }
          return o;
        }
      case '/api/feeder/depth':
        fd[q.id] = rec(Object.assign({}, fd[q.id] || {}, { pick_depth_mm: 12.34, depth_source: 'touch', depth_nozzle: n, depth_delta_mm: (c.tips[String(n)] || {}).delta_mm || 0, depth_at: '2026-10-21T09:05:00.0000000Z' }));
        return okView(`Feeder ${q.id} pick depth recorded`);
      case '/api/feeder/set': {
        const f = rec(fd[q.id] || {});
        if (q.angle !== undefined) { f.pocket_angle_deg = Number(q.angle); f.pocket_angle_source = 'operator'; }
        if (q.interval !== undefined) { f.interval_ms = Number(q.interval); f.interval_source = 'operator'; }
        if (q.settle !== undefined) { f.tape_settle_ms = Number(q.settle); f.tape_settle_source = 'operator'; }
        if (q.kind !== undefined) f.kind = q.kind;
        if (q.advance !== undefined) { f.advance = q.advance; f.advance_source = 'operator'; }
        if (q.enabled !== undefined) f.enabled = q.enabled === 'true';
        fd[q.id] = f;
        return okView(`Feeder ${q.id} settings saved`);
      }
      case '/api/feeder/visit': {
        const f = fd[q.id];
        world.visitTarget = f ? [f.x_mm, f.y_mm] : null;
        world.visitReceived = (world.visitReceived || 0) + 1;
        // With world.script set, the statuses that follow are exactly the scripted ones (see statusNow); otherwise the move is
        // `visitPolls` statuses long and ends on the target (plus visitOffset).
        if (!world.script) { world.polls = world.visitPolls; st.moving = true; }
        return okView(`Moving to feeder ${q.id}`);
      }
      case '/api/cycle/board-touch':
        c.board.points.push({ x_mm: st.x + 10, y_mm: st.y + 5, depth_mm: 12.3, nozzle: n, at: '2026-10-21T09:10:00.0000000Z', job: q.job || '', datum_id: v.datum_id, offset_measured: true });
        v.board.points = c.board.points.length;
        v.board.surface = { problem: c.board.points.length < 3 ? 'board_points_insufficient' : '', used: c.board.points.length, untipped: 0, datum_mismatch: 0 };
        return okView('Touch point recorded');
      case '/api/cycle/board-clear':
        c.board.points = []; v.board.points = 0; v.board.surface = { problem: '', used: 0, untipped: 0, datum_mismatch: 0 };
        return okView('Touch points cleared');
      case '/api/cycle/tip':
        c.tips[String(n)] = { delta_mm: -0.35, source: q.source };
        return okView(`Tip of nozzle ${n} set`);
      case '/api/cycle/package':
        c.packages[q.pkg] = { thickness_mm: Number(q.mm), source: 'measured' };
        return okView(`Package ${q.pkg} measured`);
      case '/api/cycle/reject/set-here':
        c.reject = { x_mm: st.x, y_mm: st.y, drop_depth_mm: c.reject ? c.reject.drop_depth_mm : null, datum_id: v.datum_id, datum_source: v.datum_source, at: '2026-10-21T09:15:00.0000000Z' };
        return okView('Reject station recorded');
      case '/api/cycle/reject/drop-depth':
        if (!c.reject) return refusal('Cycle data refused: no reject station is recorded yet. Nothing was written.', 'reject_station_missing');
        c.reject.drop_depth_mm = Number(q.mm);
        return okView('Drop depth recorded');
      case '/api/cycle/z-timing/set':
        c.z_timing = { base_ms: Number(q.base_ms), ms_per_mm: Number(q.ms_per_mm), source: 'measured' };
        v.z_timing_in_use = clone(c.z_timing);
        return okView('Z timing model set');
      case '/api/cycle/set':
        if (q.hover_mm !== undefined) c.hover_mm = { mm: Number(q.hover_mm), source: 'operator' };
        if (q.place_press_mm !== undefined) c.place_press_mm = { mm: Number(q.place_press_mm), source: 'operator' };
        if (q.pick_bite_mm !== undefined) c.pick_bite_mm = { mm: Number(q.pick_bite_mm), source: 'operator' };
        if (q.dwell_pick_ms !== undefined) c.dwell = Object.assign({}, c.dwell, { pick_ms: Number(q.dwell_pick_ms), source: 'operator' });
        if (q.dwell_place_ms !== undefined) c.dwell = Object.assign({}, c.dwell, { place_ms: Number(q.dwell_place_ms), source: 'operator' });
        if (q.blow_ms !== undefined) c.blow = Object.assign({}, c.blow, { ms: Number(q.blow_ms), source: 'operator' });
        if (q.console_presence_pause !== undefined) c.console_presence_pause = q.console_presence_pause === 'true';
        return okView('Cycle settings saved');
      default:
        return refusal('no such route in the simulator: ' + r.path, 'sim_unknown');
    }
  }
  function statusNow() {
    const st = world.status;
    // A scripted gantry: each status poll takes the next entry {moving, x, y, armed} (a field left out keeps its value), and when the
    // script is used up the last state stays. This is how a status that says «idle» with the OLD counters (a read made before the
    // controller began the move, or from a snapshot up to 1 s old) is put in front of the card.
    if (world.script) {
      const e = world.script.shift();
      if (e) {
        if (e.moving !== undefined) st.moving = e.moving;
        if (e.x !== undefined) st.x = e.x;
        if (e.y !== undefined) st.y = e.y;
        if (e.armed !== undefined) st.armed = e.armed;
      }
      return st;
    }
    if (world.polls > 0) { st.moving = true; world.polls--; if (world.polls === 0 && world.visitTarget) { st.x = world.visitTarget[0] + world.visitOffset[0]; st.y = world.visitTarget[1] + world.visitOffset[1]; st.moving = false; } }
    else if (world.polls === 0 && st.moving === true && world.visitTarget) { st.moving = false; }
    return st;
  }
  const defaultReply = r => {
    if (r.origin !== 'localhost:8080') return { throws: true };
    if (r.method === 'GET' && r.path === '/api/cycle/data') return { body: world.view };
    if (r.method === 'POST' && (r.path.startsWith('/api/feeder/') || r.path.startsWith('/api/cycle/'))) return writeReply(r);
    // Only a poll of /api/status moves the simulated gantry on; a Z jog answers the state as it is.
    return { body: r.path === '/api/status' ? statusNow() : world.status };
  };
  const fetch = (url, opts) => {
    url = String(url);
    opts = opts || {};
    const u = new URL(url, 'http://localhost:8080');
    const r = { method: (opts.method || 'GET').toUpperCase(), origin: u.host, path: u.pathname, search: u.search, query: Object.fromEntries(u.searchParams), at: clock.now };
    requests.push(r);
    const i = rules.findIndex(x => x.match(r));
    let out;
    if (i >= 0) { const rule = rules[i]; if (rule.once) rules.splice(i, 1); out = rule.reply(r); } else out = defaultReply(r);
    return deliver(out, opts);
  };
  const sandbox = {
    document, fetch,
    setTimeout: (fn, ms, ...a) => { const id = clock.nextId++; clock.timers.set(id, { due: clock.now + Math.max(0, +ms || 0), fn, a, every: 0 }); return id; },
    setInterval: (fn, ms, ...a) => { const id = clock.nextId++; const every = Math.max(1, +ms || 0); clock.timers.set(id, { due: clock.now + every, fn, a, every }); return id; },
    clearTimeout: id => clock.timers.delete(id), clearInterval: id => clock.timers.delete(id),
    performance: { now: () => clock.now },
    localStorage: { getItem: () => null, setItem() {}, removeItem() {} },
    location: { reload() { errors.push(new Error('the page reloaded itself')); } },
    confirm: text => { confirms.push(String(text)); return confirmAnswers.length ? confirmAnswers.shift() : true; },
    alert: () => {}, prompt: () => null,
    addEventListener() {}, removeEventListener() {},
    console: { log() {}, info() {}, warn() {}, error() {} },
    AbortController, AbortSignal, DOMException, URLSearchParams, queueMicrotask,
  };
  sandbox.window = sandbox;
  const ctx = vm.createContext(sandbox);
  sandbox.__now = () => clock.now;
  vm.runInContext('Date.now = () => __now();', ctx);
  const settle = async () => { for (let i = 0; i < 6; i++) await new Promise(r => setImmediate(r)); };
  const advance = async ms => {
    const end = clock.now + ms;
    for (;;) {
      let next = null;
      for (const [id, t] of clock.timers) if (t.due <= end && (!next || t.due < next.t.due)) next = { id, t };
      if (!next) break;
      clock.now = next.t.due;
      if (next.t.every) next.t.due += next.t.every; else clock.timers.delete(next.id);
      try { next.t.fn(...next.t.a); } catch (e) { errors.push(e); }
      await settle();
    }
    clock.now = end;
    await settle();
  };
  const onRejection = e => errors.push(e);
  process.on('unhandledRejection', onRejection);
  try {
    new vm.Script(code, { filename: pagePath, lineOffset }).runInContext(ctx);
  } catch (e) { errors.push(e); }
  await settle();
  await advance(50);

  const h = {
    requests, errors, world, rules, confirms, confirmAnswers, clock, settle, advance, document, byId,
    page: expr => vm.runInContext(expr, ctx),
    call: (name, ...args) => vm.runInContext(name, ctx)(...args),
    release: () => held.splice(0).forEach(f => f()),
    off: () => process.off('unhandledRejection', onRejection),
    el: id => document.getElementById(id),
    markup: id => String(document.getElementById(id).innerHTML),
    text: id => String(document.getElementById(id).textContent),
    cls: id => String(document.getElementById(id).className || ''),
    chips: sel => chipSel[sel],
    refusal,
    // The requests that wrote or read the cycle data (the card's), and anything else the page sent to its server.
    cycleReqs: from => requests.slice(from || 0).filter(r => r.origin === 'localhost:8080' && (r.path.startsWith('/api/cycle/') || r.path.startsWith('/api/feeder/'))),
    posts: from => requests.slice(from || 0).filter(r => r.method === 'POST' && r.origin === 'localhost:8080' && r.path !== '/api/status'),
    sig: r => r.method + ' ' + r.path + r.search,
  };
  // Every control the card shows: the static buttons and those in the hosts the card draws now.
  h.buttons = () => {
    const hosts = ['fdhFeederList', 'fdhDetail', 'fdhBoard', 'fdhTips', 'fdhPackages', 'fdhReject', 'fdhZTiming', 'fdhSettings'];
    return staticButtons.map(b => Object.assign({ host: '' }, b)).concat(hosts.flatMap(id => parseButtons(h.markup(id)).map(b => Object.assign({ host: id }, b))));
  };
  // A press: the button's own onclick, run on the page; the answer (a promise) is awaited and the page is let to settle.
  h.click = async (label, opts) => {
    const o = opts || {};
    const list = h.buttons().filter(b => b.label.includes(label) && (!o.host || b.host === o.host) && (!o.onclick || b.onclick.includes(o.onclick)));
    if (list.length <= (o.nth || 0)) throw new Error(`no button «${label}»${o.onclick ? ' with ' + o.onclick : ''} (buttons: ${h.buttons().map(b => b.label).join(' | ')})`);
    const b = list[o.nth || 0];
    const result = h.page(b.onclick);
    if (o.noWait) { await settle(); return { button: b, result }; }
    await result;
    await settle();
    return { button: b, result };
  };
  // Typing: a value into an input as the operator would, with the page's own oninput.
  // An input the card did not draw (to see whether a handler guards its own argument): present in the DOM with a value.
  h.plant = (id, value, type) => { byId.set(id, makeElement('#' + id, { id, type: type || 'text', value: String(value) })); };
  h.type = (id, value) => {
    const e = document.getElementById(id);
    if (!e) throw new Error('no input ' + id);
    if (e.type === 'checkbox') e.checked = !!value; else e.value = String(value);
    h.call('fdhDirty', e);
  };
  h.open = async () => {
    h.page("globalThis.event = { target: document.getElementById('fdhTabButton') }");
    h.page("setTab('feeders')");
    await settle();
  };
  // Runs a promise of the page to its end on the fake clock (a wait that sleeps on a timer).
  h.until = async (promise, stepMs, maxMs) => {
    let finished = false;
    promise.then(() => { finished = true; }, () => { finished = true; });
    let t = 0;
    while (!finished && t < (maxMs || 120000)) { await advance(stepMs || 150); t += stepMs || 150; }
    await settle();
    return { finished, ms: t };
  };
  // A promise of the page run on the fake clock to its end, or undefined when it does not end within `ms` of fake time (a test that
  // fails rather than hangs when a guard it checks is gone and the page waits for a gantry that the simulator will not stop).
  h.run = async (promise, ms) => { const r = await h.until(promise, 150, ms || 3000); return r.finished ? await promise : undefined; };
  h.toasts = [];
  h.page('globalThis.__toasts = []; { const f = showToast; showToast = t => { __toasts.push(String(t)); return f(t); }; }');
  Object.defineProperty(h, 'toastList', { get: () => clone(h.page('__toasts')) });
  return h;
}
const pagesToClose = [];
async function fresh() { const h = await bootPage(); pagesToClose.push(h); return h; }
const rows = markup => [...markup.matchAll(/<tr class="[^"]*"><td>F<span class="num">(\d+)<\/span>/g)].map(m => Number(m[1]));
const FA_DIGITS = s => String(s).replace(/\d/g, d => '۰۱۲۳۴۵۶۷۸۹'[d]);

// ---------- 1b. the gate refusals that carry no code: Persian by their text ----------
{
  const h = await fresh();
  // The texts the server writes (copied from the gate functions; the first words of each are checked against the server below).
  const GATES = [
    ['Machine is DISARMED - arm first', 'Get-ArmedRefusal', 'Machine is DISARMED - arm first'],
    ['ZMC not connected', 'Get-GantryReadyProblem', 'ZMC not connected'],
    ['Gantry drives are not enabled (see the message shown when arming)', 'Get-GantryReadyProblem', 'Gantry drives are not enabled'],
    ['No datum set in this session - soft limits would be meaningless. Press Reset: it homes the gantry on its own sensors.', 'Get-GantryReadyProblem', 'No datum set in this session'],
    ['This datum came from the gantry being pushed into the corner by hand, and this machine can now home on its own sensors. Press Reset once before moving.', 'Get-GantryReadyProblem', 'This datum came from the gantry being pushed into the corner by hand'],
    ['Axes still moving - wait for the previous move to finish', 'Get-GantryReadyProblem', 'Axes still moving'],
    ['A gantry move is still being checked - wait for it to finish', 'Get-GantryReadyProblem', 'A gantry move is still being checked'],
    ['The last gantry move ended off target, so its position is not confirmed. Set the datum again (Reset, or a datum route) before any motion. Nothing was sent. Last move: X=1 Y=2', 'Get-GantryOffTargetRefusal', 'The last gantry move ended off target'],
    ['Target X=NaN Y=2 is not a number', 'Start-GantryMoveTo', 'is not a number'],
    ['Target X=9999 Y=2 is outside the soft limits X 0..600, Y 0..400', 'Start-GantryMoveTo', 'is outside the soft limits'],
    ['ZMC not answering: the gantry position (?DPOS) could not be read. Nothing was sent.', 'Start-GantryMoveTo', 'ZMC not answering: the gantry position (?DPOS) could not be read'],
    ['Nozzle down: 1, 2 - raise it before moving the gantry more than 5 mm', 'Get-NozzleTravelProblem', 'Nozzle down: '],
    ['The Y profile was not written: BASE got no return code. No MOVE was sent, and no target was recorded.', 'Set-GantryProfileChecked', ' profile was not written: '],
    ['The Y MOVE was not sent: x. Both axes were cancelled, and CANCEL\'s answer is not read. The X axis may have moved before that CANCEL.', 'Start-GantryMoveTo', 'The Y MOVE was not sent: '],
    ['ZMC refused MOVE (rc 3) on axis 0. CANCEL was sent to both axes, and its answer is not read.', 'Invoke-GantryMoveCommand', 'ZMC refused MOVE (rc '],
    ['ZMC not answering: the MOVE on axis 1 got no return code. CANCEL was sent to both axes, and its answer is not read.', 'Invoke-GantryMoveCommand', 'ZMC not answering: the MOVE on axis'],
    ['A STOP is being carried out - nothing is sent until it has finished', 'Get-StopRefusal', 'A STOP is being carried out'],
    ['A STOP halted the machine - press Reset (or Disarm and ARM) before moving', 'Get-StopRefusal', 'A STOP halted the machine'],
  ];
  for (const [text, fn, needle] of GATES) {
    // The server still writes this text (its first fixed words are in the function named): the sample is not an invention.
    const inServer = (fnBody(fn) || server).includes(needle);
    const fa = h.page(`translateRefusal(${JSON.stringify(text)})`);
    const persian = fa !== text && PERSIAN.test(fa.split('\n(')[0]) && fa.endsWith('(' + text + ')');
    report(`the gate text «${text.slice(0, 64)}${text.length > 64 ? '…' : ''}» (${fn}) has Persian by its text, with the English under it`, persian && inServer, `persian ${persian}, in the server ${inServer}: ${fa.slice(0, 80)}`);
  }
  // A coded refusal reads the code first, and the Persian of every step-15 code is a sentence, not a stub.
  const stub = codes.filter(c => { const fa = h.page(`translateRefusal('x', ${JSON.stringify(c)})`); const head = fa.split('\n(')[0]; return !(PERSIAN.test(head) && head.length >= 25 && !/undefined|\[object/.test(head)); });
  report('translateRefusal gives each of the ' + codes.length + ' codes a Persian sentence of its own, with the server\'s English under it', stub.length === 0, stub.join(', '));
  const sameFa = uniq(codes.map(c => h.page(`translateRefusal('x', ${JSON.stringify(c)})`).split('\n(')[0]));
  report('... and no two step-15 codes share one sentence (each says its own cause)', sameFa.length === codes.length, `${sameFa.length} sentences for ${codes.length} codes`);
  // H2 fix round (2026-11-11): the server's sentence for a MISSING calibration file with something left of it (a .bak or .tmp, a kept .unreadable copy, versions in data-history) reaches translateRefusal WITH its
  // code on the routes that send it (calibration_missing_copy) and WITHOUT one where a route wraps it («Calibration not saved: », «Offsets not applied: ») or the page reads /api/calibration/get itself
  // (translateRefusal(res.error)). The two must give the SAME Persian, the code's. Before, the text rule said «the backup copy exists, rename it back», which is wrong for a file with only its history left, and
  // never named «تاریخچهٔ نسخه‌ها ← برگرداندن».
  const CAL_MISS = [
    'Calibration file missing - not seeded; 1 earlier version is in data-history/nozzle-calibration.json - History -> restore is the way back',
    'Calibration file missing - not seeded; the bytes of an earlier file that could not be read are kept as nozzle-calibration.json.unreadable',
    'Calibration file missing - not seeded; nozzle-calibration.json.bak is there - copy it back to nozzle-calibration.json',
    'Calibration file missing - not seeded; nozzle-calibration.json.bak is there - copy it back to nozzle-calibration.json; the bytes of an earlier file that could not be read are kept as nozzle-calibration.json.unreadable; 3 earlier versions are in data-history/nozzle-calibration.json - History -> restore is the way back',
    'Calibration not saved: Calibration file missing - not seeded; 2 earlier versions are in data-history/nozzle-calibration.json - History -> restore is the way back',
    'Offsets not applied: Calibration file missing - not seeded; the bytes of an earlier file that could not be read are kept as nozzle-calibration.json.unreadable',
  ];
  const calBad = [];
  for (const msg of CAL_MISS) {
    const noCode = h.page(`translateRefusal(${JSON.stringify(msg)})`);
    const withCode = h.page(`translateRefusal(${JSON.stringify(msg)}, 'calibration_missing_copy')`);
    const head = noCode.split('\n(')[0];
    const ok = noCode === withCode && noCode.endsWith('\n(' + msg + ')') && head.includes('«تاریخچهٔ نسخه‌ها ← برگرداندن»') && head.includes('.unreadable') && head.includes('data-history')
      && !head.includes('نسخه‌ی پشتیبانش هست') && !head.includes('آن نسخه را به نام nozzle-calibration.json برگردانید');
    if (!ok) calBad.push(msg.slice(0, 70) + ' => ' + head.slice(0, 80));
  }
  report('a missing calibration file with something left of it is said the same in Persian with the code and without it (a prefixed or page-read message): the code\'s sentence, naming «تاریخچهٔ نسخه‌ها ← برگرداندن», the .unreadable copy and data-history, not the old «rename the backup back»', calBad.length === 0, calBad.join(' | '));
  // The four sentences that send the operator to the history say that the history holds a file as it was BEFORE each change, so the newest save may be missing.
  const CAVEAT_CODES = ['feeders_file', 'cycle_file', 'calibration_missing_copy', 'job_working_missing_copy'];
  const noCaveat = CAVEAT_CODES.filter(c => { const head = h.page(`translateRefusal('x', ${JSON.stringify(c)})`).split('\n(')[0]; return !(head.includes('پیش از هر تغییر بود') && head.includes('آخرین ذخیره ممکن است در آن نباشد') && head.includes('دوباره بررسی کنید')); });
  report('the four sentences that name «برگرداندن» as the way back for a missing file (feeders, cycle, calibration, the working job) say that the history holds the file as it was BEFORE each change, so the newest save may be missing, and to check the latest values after restoring', noCaveat.length === 0, noCaveat.join(', '));
  report('... and the calibration sentence no longer says the restore makes the file «as it was»', !h.page(`REFUSAL_CODE_FA.calibration_missing_copy`).includes('همان‌طور که بود می‌سازد'));
  h.off();
}

// ---------- 2b. fdhParse ----------
{
  const h = await fresh();
  const P = s => h.call('fdhParse', s);
  const CASES = [['1.5', '1.5'], ['۱٫۵', '1.5'], ['٠٫٢٥', '0.25'], ['-0.05', '-0.05'], ['−2', '-2'], ['.5', '.5'], ['5.', '5.'], ['+3', '+3'], ['  12  ', '12'], ['0', '0'],
    ['1,5', null], ['1،5', null], ['1e3', null], ['abc', null], ['', null], ['   ', null], ['1 2', null], ['--1', null], ['Infinity', null], ['NaN', null], ['٫', null], ['.', null], ['1.2.3', null], ['0x10', null]];
  const bad = CASES.filter(([i, o]) => P(i) !== o).map(([i, o]) => `${JSON.stringify(i)} -> ${JSON.stringify(P(i))} (want ${JSON.stringify(o)})`);
  report('fdhParse reads Persian and Arabic digits, «٫» and «−», and refuses a comma, an exponent, a word, a blank and a second point', bad.length === 0, bad.join('; '));
  report('fdhParse on null and undefined is a refusal, not "null"', P(null) === null && P(undefined) === null);
  h.off();
}

// ============================== 3. boot, open, read ==============================
{
  const h = await fresh();
  report('the page boots with the card in it and no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  await h.advance(10000);
  report('boot and ten seconds on the fake clock send no request of the card (nothing reads at boot, no poller)', h.cycleReqs().length === 0, h.cycleReqs().map(h.sig).join(', '));
  report('before the first read the badge in the markup says «هنوز خوانده نشده» and the read time says nothing was read', cardHtml.includes('id="fdhBadge">هنوز خوانده نشده<') && cardHtml.includes('هنوز از سرور خوانده نشده است.'));
  h.page('fdhRender()');
  report('... fdhRender() with no view yet keeps the badge so, and draws no summary tiles', h.text('fdhBadge') === 'هنوز خوانده نشده' && h.markup('fdhSummary') === '');
  report('... fdhRender() with no view yet shows «هنوز از سرور خوانده نشده» in every section and draws no table',
    ['fdhFeederList', 'fdhBoard', 'fdhTips', 'fdhPackages', 'fdhReject', 'fdhZTiming', 'fdhSettings'].every(id => h.text(id).includes('هنوز از سرور خوانده نشده')) && !h.markup('fdhFeederList').includes('<table'));
  h.world.view.feeders.feeders['5'] = taughtRec(10, 20, { pick_depth_mm: 11, depth_source: 'touch', depth_nozzle: 1, depth_delta_mm: 0, depth_at: '2026-10-21T08:20:00.0000000Z', kind: 'pneumatic' });
  const n0 = h.requests.length;
  await h.open();
  const reads = h.cycleReqs(n0);
  report('opening the tab reads GET /api/cycle/data once and sends nothing else of the card', reads.length === 1 && reads[0].method === 'GET' && reads[0].path === '/api/cycle/data' && h.posts(n0).length === 0, reads.map(h.sig).join(', '));
  report('... the badge and the time of the read are shown', h.text('fdhBadge') === 'خوانده شد' && h.text('fdhReadAt').startsWith('آخرین خواندن از سرور'), h.text('fdhBadge') + ' / ' + h.text('fdhReadAt'));
  const n1 = h.requests.length;
  await h.advance(30000);
  report('thirty seconds later the card has sent nothing more (no poller)', h.cycleReqs(n1).length === 0, h.cycleReqs(n1).map(h.sig).join(', '));
  // One read at a time: the second call while the first is unanswered gets the first's promise.
  h.rules.push({ match: r => r.path === '/api/cycle/data', reply: () => ({ hold: true, body: h.world.view }), once: true });
  const n2 = h.requests.length;
  const p1 = h.page('fdhLoad()');
  const p2 = h.page('fdhLoad()');
  await h.settle();
  report('a second read while one is unanswered is not sent (one request in flight)', h.cycleReqs(n2).length === 1 && h.page('FDH.loading !== null'), String(h.cycleReqs(n2).length));
  h.release();
  await p1; await p2; await h.settle();
  report('... and after the answer, the reload button reads again', (await (async () => { const n = h.requests.length; await h.click('خواندن دوباره از سرور'); return h.cycleReqs(n).length === 1; })()));
  // Out of order: a slow read overtaken by a newer one does not overwrite it.
  const old = clone(h.world.view);
  old.cycle.reject = { x_mm: 1, y_mm: 2, drop_depth_mm: null, datum_id: 'D1', datum_source: 'switch_home', at: '2026-10-21T00:00:00.0000000Z' };
  h.rules.push({ match: r => r.path === '/api/cycle/data', reply: () => ({ hold: true, body: old }), once: true });
  const slow = h.page('fdhLoad()');
  await h.settle();
  const fast = h.page('fdhLoad(true)');
  await fast; await h.settle();
  h.release();
  await slow; await h.settle();
  report('a read overtaken by a newer one does not replace the newer view', h.page('FDH.view.cycle.reject') === null || h.page('FDH.view.cycle.reject === null'), h.page('JSON.stringify(FDH.view.cycle.reject)'));
  // Not a view: a machine state, an array, a refusal. The card keeps what it had and says so.
  const keep = h.page('FDH.view');
  h.rules.push({ match: r => r.path === '/api/cycle/data', reply: () => ({ body: baseStatus() }), once: true });
  await h.click('خواندن دوباره از سرور');
  report('an answer to the read that is not the cycle view is said so and the card keeps the view it had',
    h.page('FDH.view') === keep && h.text('fdhOut').includes('جواب سرور برای «داده‌های چرخه» خوانده نشد') && h.cls('fdhOut').includes('fdh-bad'), h.text('fdhOut'));
  h.rules.push({ match: r => r.path === '/api/cycle/data', reply: () => ({ garbage: true, body: null }), once: true });
  await h.click('خواندن دوباره از سرور');
  report('... also when the body is not JSON', h.page('FDH.view') === keep && h.text('fdhOut').includes('خوانده نشد'));
  h.rules.push({ match: r => r.path === '/api/cycle/data', reply: () => ({ throws: true }), once: true });
  await h.click('خواندن دوباره از سرور');
  report('... and when the request fails: the card says the values may be stale', h.page('FDH.view') === keep && h.text('fdhOut').includes('ممکن است کهنه باشند'), h.text('fdhOut'));
  // A STOP pressed during a read aborts it (serverFetch): the same message, no crash, and the read can be repeated.
  h.rules.push({ match: r => r.path === '/api/cycle/data', reply: () => ({ hold: true, body: h.world.view }), once: true });
  const aborted = h.page('fdhLoad(true)');
  await h.settle();
  h.page('abortServerFetches()');
  await aborted; await h.settle();
  report('STOP during a read aborts it; the card says so and keeps the view', h.page('FDH.view') === keep && h.text('fdhOut').includes('توقف') && h.page('FDH.loading') === null, h.text('fdhOut'));
  h.release();
  report('no page error in the reads', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}

// ============================== 3b. what the lists show ==============================
{
  const h = await fresh();
  const W = h.world;
  const fd = W.view.feeders.feeders;
  fd['5'] = taughtRec(10, 20, { pick_depth_mm: 11, depth_source: 'touch', depth_nozzle: 1, depth_delta_mm: 0, depth_at: '2026-10-21T08:20:00.0000000Z', kind: 'pneumatic' });
  fd['7'] = taughtRec(30.5, 40.25);
  fd['12'] = rec({ kind: 'pneumatic', enabled: false });          // a record with nothing taught
  fd['9'] = taughtRec(1, 2, { datum_id: 'sh-0123456789', pick_depth_mm: 3 });  // taught under another home-switch frame (a stable id that is not the one in force)
  fd['03'] = rec({});                                             // a key the server would refuse
  h.page(`components.push({ ref: 'R1', feeder: 3, skip: false }, { ref: 'R2', feeder: '5', skip: false }, { ref: 'R3', feeder: 5 }, { ref: 'R4', feeder: 40, skip: true }, { ref: 'R5', feeder: 999 }, { ref: 'R6' })`);
  await h.open();
  const list = h.markup('fdhFeederList');
  report('the list holds the feeders of the job (3 and 5: a skipped part, an out-of-range feeder and a part without one are not) and every feeder with a record',
    JSON.stringify(rows(list)) === JSON.stringify([3, 5, 7, 9, 12]), rows(list).join(','));
  const rowOf = n => (new RegExp(`<tr class="[^"]*"><td>F<span class="num">${n}</span>[\\s\\S]*?</tr>`).exec(list) || [''])[0];
  const rowText = n => rowOf(n).replace(/<[^>]*>/g, ' ').replace(/\s+/g, ' ');
  report('feeder 3: in the job, not taught, depth unknown, kind unknown - three warning chips, «۱ قطعه»',
    rowOf(3).includes('جایش ثبت نشده') && rowOf(3).includes('عمق نامعلوم') && rowOf(3).includes('نوع نامعلوم') && rowText(3).includes('۱ قطعه') && rowOf(3).includes('fdh-job'), rowOf(3));
  report('feeder 5: taught, depth known, pneumatic; two parts of the job', rowOf(5).includes('جایش ثبت شده') && rowOf(5).includes('عمق معلوم') && rowOf(5).includes('پنوماتیک') && rowText(5).includes('۲ قطعه') && rowOf(5).includes('۱۱'), rowOf(5));
  report('feeder 7: taught, depth unknown; not in the job («—»)', rowOf(7).includes('جایش ثبت شده') && rowOf(7).includes('عمق نامعلوم') && !rowOf(7).includes('fdh-job') && rowOf(7).includes('۳۰٫۵') && rowOf(7).includes('۴۰٫۲۵'), rowOf(7));
  report('feeder 9: taught under another datum - the chip says so', rowOf(9).includes('با مرجع دیگری ثبت شده'), rowOf(9));
  report('feeder 12: a record with nothing taught is «جایش ثبت نشده» and, disabled, «غیرفعال»', rowOf(12).includes('جایش ثبت نشده') && rowOf(12).includes('غیرفعال'), rowOf(12));
  report('a record under a key the server would refuse is not listed, and the card says how many it left out', list.includes('۱ رکورد در فایل فیدرها شمارهٔ نامعتبر دارد'), list.slice(-200));
  const sum = h.markup('fdhSummary');
  report('the summary: two job feeders, one of them with its place and depth known; four taught feeders in all',
    sum.includes('فیدرهای کار فعلی') && /۲<\/span> <\/b>|<b class="fa"><span class="num">۲<\/span><\/b>/.test(sum) && sum.includes('۱</span> از <span class="num">۲') && sum.includes('همهٔ فیدرهای دارای جا'), sum.replace(/<[^>]*>/g, ' ').replace(/\s+/g, ' ').slice(0, 300));
  // A job that changes while the tab is open changes the list, with no request.
  const n0 = h.requests.length;
  h.page(`components.push({ ref: 'R7', feeder: 20, skip: false })`);
  h.page('updateUI(' + JSON.stringify(W.status) + ')');
  await h.settle();
  report('a feeder the job gains while the tab is open appears at the next status, and no request is made for it', rows(h.markup('fdhFeederList')).includes(20) && h.cycleReqs(n0).length === 0, rows(h.markup('fdhFeederList')).join(','));
  // The list is not drawn again when nothing in it changed.
  let draws = 0;
  const host = h.el('fdhFeederList');
  const before = h.markup('fdhFeederList');
  h.page('fdhRenderFeeders()');
  report('drawing the list again with nothing changed leaves the markup as it was', h.markup('fdhFeederList') === before && draws === 0);
  // Empty state.
  const h2 = await fresh();
  await h2.open();
  report('with no feeder anywhere the list says so and shows no table', h2.markup('fdhFeederList').includes('هنوز فیدری در فهرست نیست') && !h2.markup('fdhFeederList').includes('<table'), h2.markup('fdhFeederList').slice(0, 200));
  report('... and the detail asks for a feeder to be selected', h2.markup('fdhDetail').includes('یک فیدر را از فهرست انتخاب کنید'));
  // A PowerShell host writes a one-element array as the element: the board's points and the z_belief nozzles still read.
  h2.world.view.cycle.board.points = { x_mm: 1, y_mm: 2, depth_mm: 3, nozzle: 2, at: '2026-10-21T09:10:00.0000000Z', job: 'J', datum_id: 'D1', offset_measured: false };
  await h2.click('خواندن دوباره از سرور');
  report('a board whose one point arrives as an object (not a one-element array) is drawn as one point', (h2.markup('fdhBoard').match(/<tr><td><span class="num">/g) || []).length === 1 && h2.markup('fdhBoard').includes('آفست اندازه‌گیری نشده'), h2.markup('fdhBoard').slice(0, 200));
  // The offset tag of each touch (S1, 2026-11-11): nozzle 1 is the X/Y reference of the nozzle_1 frame - a state of its own, neither «اندازه‌گیری‌شده» nor
  // «اندازه‌گیری نشده» - whatever offset_measured an earlier record of it carries (that was the calibrated flag, i.e. the bottom-camera focus); a
  // touch of nozzle 2 reads its recorded offset_measured: unmeasured (amber) or measured (green). A nozzle that is not the number 1 is not the reference.
  const pt = (n, m) => ({ x_mm: 1, y_mm: 2, depth_mm: 3, nozzle: n, at: '2026-10-21T09:10:00.0000000Z', job: 'J', datum_id: 'D1', offset_measured: m });
  h2.world.view.cycle.board.points = [pt(1, false), pt(1, true), pt(2, false), pt(2, true), pt('1', false), pt(11, false)];
  await h2.click('خواندن دوباره از سرور');
  const offTags = [...h2.markup('fdhBoard').matchAll(/<span class="tag (\w+)">([^<]*)<\/span><\/td><\/tr>/g)].map(m => [m[1], m[2]]);
  const REF_TAG = ['dim', 'نازل مرجع X/Y'], UNM_TAG = ['warn', 'آفست اندازه‌گیری نشده'], MEAS_TAG = ['ok', 'آفست اندازه‌گیری‌شده'];
  report('board table: six touches, six offset tags', offTags.length === 6, JSON.stringify(offTags));
  report('board table: nozzle 1 reads «نازل مرجع X/Y» (its role, no claim about the stored number), a neutral tag, whether its record says false (an earlier one) or true', JSON.stringify(offTags[0]) === JSON.stringify(REF_TAG) && JSON.stringify(offTags[1]) === JSON.stringify(REF_TAG), JSON.stringify(offTags.slice(0, 2)));
  report('board table: nozzle 2 with false reads «آفست اندازه‌گیری نشده» (amber), with true «آفست اندازه‌گیری‌شده» (green): unchanged', JSON.stringify(offTags[2]) === JSON.stringify(UNM_TAG) && JSON.stringify(offTags[3]) === JSON.stringify(MEAS_TAG), JSON.stringify(offTags.slice(2, 4)));
  report('board table: the reference is the number 1 only: the text "1" and nozzle 11 are read as their record says', JSON.stringify(offTags[4]) === JSON.stringify(UNM_TAG) && JSON.stringify(offTags[5]) === JSON.stringify(UNM_TAG), JSON.stringify(offTags.slice(4)));
  report('board table: the reference is not drawn in the green of a measurement or the amber of an unmeasured offset', REF_TAG[0] === 'dim' && !h2.markup('fdhBoard').slice(0, h2.markup('fdhBoard').indexOf('</tr>', h2.markup('fdhBoard').indexOf('<tbody>'))).includes('class="tag warn"'));
  h.off(); h2.off();
}

// ============================== 4. each button calls its route ==============================
{
  const h = await fresh();
  const W = h.world;
  W.view.feeders.feeders['5'] = taughtRec(10, 20, { pick_depth_mm: 11, depth_source: 'touch', depth_nozzle: 1, depth_delta_mm: 0, depth_at: '2026-10-21T08:20:00.0000000Z' });
  h.page(`components.push({ ref: 'R1', feeder: 3, skip: false })`);
  await h.open();
  const sigs = async (fn) => { const n = h.requests.length; await fn(); return h.posts(n).map(h.sig); };
  const only = async (fn, want, what) => { const got = await sigs(fn); report(what, JSON.stringify(got) === JSON.stringify(want), `${JSON.stringify(got)} want ${JSON.stringify(want)}`); return got; };

  // The list: add by number, select.
  h.type('fdhAddNo', '12');
  const nAdd = h.requests.length;
  await h.click('افزودن');
  report('«افزودن» with 12 lists feeder 12 and selects it, sends nothing, and empties the field', rows(h.markup('fdhFeederList')).includes(12) && h.page('FDH.sel') === 12 && h.requests.slice(nAdd).filter(r => r.origin === 'localhost:8080' && r.path.startsWith('/api/') && r.path !== '/api/status').length === 0 && h.el('fdhAddNo').value === '',
    `${JSON.stringify(rows(h.markup('fdhFeederList')))} sel ${h.page('FDH.sel')} ${h.requests.slice(nAdd).map(h.sig).join(',')} value '${h.el('fdhAddNo').value}'`);
  h.type('fdhAddNo', '۱۴');
  await h.click('افزودن');
  report('... Persian digits are read (۱۴ is feeder 14)', rows(h.markup('fdhFeederList')).includes(14) && h.page('FDH.sel') === 14);
  for (const bad of ['0', '81', '1.5', 'abc', '', '-3', '1e1']) {
    h.type('fdhAddNo', bad);
    const sel0 = h.page('FDH.sel'), extra0 = h.page('FDH.extra.size');
    await h.click('افزودن');
    report(`«افزودن» with «${bad}» refuses with a sentence naming 1 to 80 and changes nothing`, h.page('FDH.sel') === sel0 && h.page('FDH.extra.size') === extra0 && h.text('fdhOut').includes('۱ تا ۸۰') && h.cls('fdhOut').includes('fdh-warn'), h.text('fdhOut'));
  }
  // Without a selected feeder the feeder buttons are not there to press; the handlers refuse if they are called anyway.
  h.page('FDH.sel = null');
  h.page('fdhRenderFeeders(); fdhRenderDetail()');
  for (const fnName of ['fdhTeach', 'fdhDepth', 'fdhVisit', 'fdhFeederSave']) {
    const n = h.requests.length;
    await h.page(fnName + '()');
    await h.settle();
    report(`${fnName}() with no feeder selected sends nothing and says to select one`, h.posts(n).length === 0 && h.text('fdhOut').includes('اول یک فیدر را از فهرست انتخاب کنید'), h.text('fdhOut'));
  }
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(3)' });
  report('«انتخاب» on feeder 3 shows its detail: not taught, depth unknown, the three buttons', h.page('FDH.sel') === 3 && h.markup('fdhDetail').includes('ثبت نشده') && h.markup('fdhDetail').includes('نامعلوم')
    && ['ثبت جای فیدر', 'ثبت عمق برداشت', 'برو ببین', 'ذخیرهٔ تنظیم‌های فیدر'].every(l => h.buttons().some(b => b.label === l && b.host === 'fdhDetail')));
  report('... and the row is marked selected', /class="fdh-sel fdh-job"|class="fdh-sel/.test(h.markup('fdhFeederList')) && h.markup('fdhFeederList').includes('انتخاب‌شده'));

  // Teach.
  await only(() => h.click('ثبت جای فیدر'), ['POST /api/feeder/teach?id=3'], '«ثبت جای فیدر» posts /api/feeder/teach?id=3 and nothing else');
  report('... the answer is taken as the new truth: place X ۱۰۰٫۵ Y ۵۰٫۲۵, «جایش ثبت شده», and the output says it was done',
    h.markup('fdhDetail').includes('۱۰۰٫۵') && h.markup('fdhDetail').includes('۵۰٫۲۵') && h.markup('fdhDetail').includes('جایش ثبت شده') && h.text('fdhOut').startsWith('جای فیدر ۳ ثبت شد') && h.cls('fdhOut').includes('fdh-ok'), h.text('fdhOut'));
  report('... the place is called what it is (gantry coordinates of the top camera) and its source and datum are shown',
    h.markup('fdhDetail').includes('جای فیدر (مرکز دوربین بالا، مختصات گانتری)') && h.markup('fdhDetail').includes('با دوربین بالا') && h.markup('fdhDetail').includes('Home روی سنسورها'), h.markup('fdhDetail').slice(0, 400));
  report('... the server\'s own message is kept under it', h.text('fdhOut').includes('(Feeder 3 taught at 100.5, 50.25)'));
  const c0 = h.confirms.length;
  h.confirmAnswers.push(false);
  await only(() => h.click('ثبت جای فیدر'), [], 'a second «ثبت جای فیدر» on a taught feeder asks first; declined, it sends nothing');
  report('... the question gives the old place, and the output says it did not change', h.confirms.length === c0 + 1 && h.confirms[c0].includes('X ۱۰۰٫۵') && h.confirms[c0].includes('قبلاً ثبت شده') && h.text('fdhOut') === 'جای فیدر تغییر نکرد.');
  await only(() => h.click('ثبت جای فیدر'), ['POST /api/feeder/teach?id=3'], '... and accepted, it posts again');

  // Depth, with the working nozzle.
  await only(() => h.click('ثبت عمق برداشت'), ['POST /api/feeder/depth?id=3&nozzle=1'], '«ثبت عمق برداشت» posts /api/feeder/depth?id=3&nozzle=1 (the working nozzle)');
  report('... the depth is shown as commanded, not measured, for the reference nozzle, with the nozzle it was taken with',
    h.markup('fdhDetail').includes('عمق برداشت (فرمان‌داده‌شده، نه اندازه‌گیری)') && h.markup('fdhDetail').includes('۱۲٫۳۴') && h.markup('fdhDetail').includes('برای نازل مرجع ۱')
    && /ثبت‌شده با نازل <span class="num">۱<\/span>/.test(h.markup('fdhDetail')) && h.text('fdhOut').includes('این عمق فرمان‌داده‌شده است، نه اندازه‌گیری') && h.markup('fdhDetail').includes('عمق معلوم'), h.text('fdhOut'));
  h.page('fdhPickNozzle("3")');
  h.confirmAnswers.push(true);
  await only(() => h.click('ثبت عمق برداشت'), ['POST /api/feeder/depth?id=3&nozzle=3'], '... with nozzle 3 chosen it posts nozzle=3, after asking about the depth it replaces');
  report('... the question gives the old depth and the nozzle', h.confirms[h.confirms.length - 1].includes('۱۲٫۳۴') && h.confirms[h.confirms.length - 1].includes('نازل ۳'));
  h.confirmAnswers.push(false);
  await only(() => h.click('ثبت عمق برداشت'), [], '... declined, it sends nothing');
  h.page('fdhPickNozzle("1")');
  h.page('fdhPickNozzle("99")');
  report('a nozzle number outside the fitted ones is not taken', h.page('FDH.nozzle') === 1);

  // The feeder's settings: only what changed is sent.
  report('the settings form shows the six fields of the plan with the sources of the three that have one',
    ['fdhFAngle', 'fdhFInterval', 'fdhFSettle', 'fdhFKind', 'fdhFAdvance', 'fdhFEnabled'].every(id => h.el(id) !== null) && h.markup('fdhDetail').includes('فرضی، اندازه‌گیری نشده') && h.markup('fdhDetail').includes('از نرم‌افزار قدیمی'));
  await only(() => h.click('ذخیرهٔ تنظیم‌های فیدر'), [], '«ذخیرهٔ تنظیم‌های فیدر» with nothing changed sends nothing and says so');
  report('... its sentence', h.text('fdhOut').includes('چیزی فرستاده نشد') && h.cls('fdhOut').includes('fdh-warn'));
  h.type('fdhFAngle', '۱۲٫۵');
  h.type('fdhFKind', 'pneumatic');
  h.type('fdhFEnabled', false);
  await only(() => h.click('ذخیرهٔ تنظیم‌های فیدر'), ['POST /api/feeder/set?id=3&angle=12.5&kind=pneumatic&enabled=false'], 'the form sends only the three fields changed: angle=12.5 (read from ۱۲٫۵), kind=pneumatic, enabled=false');
  report('... the answer is shown: angle 12.5 «از شما», pneumatic, disabled', h.markup('fdhDetail').includes('از شما') && h.el('fdhFAngle').value === '12.5' && h.el('fdhFKind').value === 'pneumatic' && h.el('fdhFEnabled').checked === false && h.markup('fdhFeederList').includes('غیرفعال'));
  h.type('fdhFInterval', '5');
  await only(() => h.click('ذخیرهٔ تنظیم‌های فیدر'), ['POST /api/feeder/set?id=3&interval=5'], 'a value the server will refuse (5 ms, under 10) is not judged by the page: it is sent, and the server decides');
  h.type('fdhFInterval', '1,5');
  await only(() => h.click('ذخیرهٔ تنظیم‌های فیدر'), [], 'a comma is not a decimal point: nothing is sent');
  report('... the sentence names the field and the comma, and says nothing was sent', h.text('fdhOut').includes('«1,5»') && h.text('fdhOut').includes('فاصلهٔ ضربه') && h.text('fdhOut').includes('ویرگول قبول نیست') && h.text('fdhOut').includes('هیچ فرمانی فرستاده نشد'), h.text('fdhOut'));
  h.type('fdhFInterval', '12.5');
  await only(() => h.click('ذخیرهٔ تنظیم‌های فیدر'), [], 'a whole-number field (interval) given 12.5 sends nothing');
  h.type('fdhFInterval', '');
  h.type('fdhFSettle', '20');
  await only(() => h.click('ذخیرهٔ تنظیم‌های فیدر'), ['POST /api/feeder/set?id=3&settle=20'], 'an empty number field is left out, as the server leaves it out');
  report('no blow checkbox and no blow_enabled in the cycle settings form', !h.markup('fdhSettings').includes('blow_enabled') && ['fdhSHover', 'fdhSPress', 'fdhSBite', 'fdhSDwellPick', 'fdhSDwellPlace', 'fdhSBlow', 'fdhSConsole'].every(id => h.el(id) !== null) && h.markup('fdhSettings').includes('دمیدن (blow) خاموش است و روشن نمی‌شود'));

  // Visit: tested in section 7 with its wait; here only the request.
  await only(async () => { const r = await h.click('برو ببین', { noWait: true }); await h.until(r.result, 150); }, ['POST /api/feeder/visit?id=3'], '«برو ببین» posts /api/feeder/visit?id=3 (its wait is tested below)');

  // The board.
  W.status.moving = false;
  h.page('fdhPickNozzle("2")');
  await only(() => h.click('ثبت نقطهٔ سطح برد'), ['POST /api/cycle/board-touch?nozzle=2'], '«ثبت نقطهٔ سطح برد» posts /api/cycle/board-touch?nozzle=2 (the working nozzle; no job name yet)');
  report('... the point is drawn with its nozzle, place, commanded depth and datum, and the surface says more points are needed',
    h.markup('fdhBoard').includes('سطح ساخته نمی‌شود: دست‌کم سه نقطهٔ لمس') && (h.markup('fdhBoard').match(/<tr><td><span class="num">/g) || []).length === 1 && h.markup('fdhBoard').includes('آفست اندازه‌گیری‌شده') && h.text('fdhOut').includes('نقطهٔ ۱ سطح برد ثبت شد') && h.text('fdhOut').includes('عمق فرمان‌داده‌شدهٔ'), h.text('fdhOut'));
  h.page("jobName = 'PCB-A1 ب'");
  await only(() => h.click('ثبت نقطهٔ سطح برد'), ['POST /api/cycle/board-touch?nozzle=2&job=PCB-A1%20%D8%A8'], '... with a job name it adds &job= (encoded)');
  await h.click('ثبت نقطهٔ سطح برد');
  report('three points: the surface is built («سطح ساخته می‌شود، از ۳ نقطه»)', h.markup('fdhBoard').includes('سطح ساخته می‌شود، از ۳ نقطه'), h.markup('fdhBoard').replace(/<[^>]*>/g, ' ').slice(0, 300));
  h.confirmAnswers.push(false);
  await only(() => h.click('پاک کردن همهٔ نقطه‌ها'), [], '«پاک کردن همهٔ نقطه‌ها» asks first; declined, it sends nothing');
  report('... the question gives the count and says what stays (tips, packages, the reject bin)', h.confirms[h.confirms.length - 1].includes('همهٔ ۳ نقطهٔ لمس') && h.confirms[h.confirms.length - 1].includes('می‌مانند'), h.confirms[h.confirms.length - 1]);
  await only(() => h.click('پاک کردن همهٔ نقطه‌ها'), ['POST /api/cycle/board-clear'], '... accepted, it posts /api/cycle/board-clear');
  report('... and the board is empty again', h.markup('fdhBoard').includes('هنوز نقطه‌ای ثبت نشده است') && !h.markup('fdhBoard').includes('<table'));

  // Tips.
  report('the tip table: nozzle 1 is the reference (zero by definition, no buttons), the others have both buttons',
    h.markup('fdhTips').includes('نازل مرجع') && h.markup('fdhTips').includes('صفر به تعریف') && (h.markup('fdhTips').match(/fdhTip\(\d,'bottom_focus'\)/g) || []).length === 7);
  await only(() => h.click('از فوکوس دوربین پایین', { onclick: "fdhTip(3,'bottom_focus')" }), ['POST /api/cycle/tip?nozzle=3&source=bottom_focus'], '«از فوکوس دوربین پایین» on nozzle 3 posts /api/cycle/tip?nozzle=3&source=bottom_focus');
  report('... the delta is shown with its source', /<td><span class="num">3<\/span><\/td><td><span class="num">‎−۰٫۳۵<\/span> mm<\/td><td>از فوکوس دوربین پایین<\/td>/.test(h.markup('fdhTips')), h.markup('fdhTips').replace(/<[^>]*>/g, ' ').replace(/\s+/g, ' ').slice(0, 300));
  h.confirmAnswers.push(true);
  await only(() => h.click('از لمس برد', { onclick: "fdhTip(3,'touch')" }), ['POST /api/cycle/tip?nozzle=3&source=touch'], '«از لمس برد» posts source=touch, after asking about the tip it replaces');
  h.confirmAnswers.push(false);
  await only(() => h.click('از لمس برد', { onclick: "fdhTip(3,'touch')" }), [], '... declined, nothing is sent');
  await only(() => h.page("fdhTip(3, 'dream')"), [], 'a tip source other than bottom_focus and touch is never posted');
  await only(() => h.click('از لمس برد', { onclick: "fdhTip(4,'touch')" }), ['POST /api/cycle/tip?nozzle=4&source=touch'], 'a nozzle with no tip yet is posted without a question');

  // Packages.
  report('the package table lists the five packages with their thickness and the word «اسمی» (nominal) until measured', ['0201', '0402', '0603', '0805', '1206'].every(p => h.markup('fdhPackages').includes(`<span class="num">${p}</span>`)) && (h.markup('fdhPackages').match(/اسمی/g) || []).length === 5);
  h.type('fdhPkg_0402', '۰٫۴۲');
  await only(() => h.click('ثبت اندازهٔ من', { onclick: "fdhPackageSet('0402')" }), ['POST /api/cycle/package?pkg=0402&mm=0.42'], '«ثبت اندازهٔ من» on 0402 with ۰٫۴۲ posts /api/cycle/package?pkg=0402&mm=0.42');
  report('... 0402 is now «اندازه‌گیری‌شده» (the operator\'s figure) and the others are still nominal', /0402<\/span><\/td><td><span class="num">۰٫۴۲<\/span> mm<\/td><td><span class="tag ok">اندازه‌گیری‌شده/.test(h.markup('fdhPackages')) && (h.markup('fdhPackages').match(/اسمی/g) || []).length === 4);
  h.type('fdhPkg_0603', '0,5');
  await only(() => h.click('ثبت اندازهٔ من', { onclick: "fdhPackageSet('0603')" }), [], 'a comma is refused for a thickness: nothing is sent');
  h.type('fdhPkg_0603', '');
  await only(() => h.click('ثبت اندازهٔ من', { onclick: "fdhPackageSet('0603')" }), [], 'an empty thickness is refused: nothing is sent');
  for (const bad of ['<b>', 'a b', '0402&mm=9', "x'y", '0201/../x', 'abcdefghijklm']) {
    h.plant('fdhPkg_' + bad, '0.3');
    await only(() => h.page(`fdhPackageSet(${JSON.stringify(bad)})`), [], `a package name «${bad}» (not 1 to 12 letters and digits) is never put into a request, even with a value in a field of that name`);
  }

  // Reject bin.
  report('before the bin is taught: «ثبت نشده», and the drop depth is asked for after the place', h.markup('fdhReject').includes('تا ثبت نشود قطعه‌ای را نمی‌شود دور ریخت') && h.markup('fdhReject').includes('فقط بعد از ثبت محل دورریز پذیرفته می‌شود'));
  await only(() => h.click('ثبت عمق رها کردن'), [], '«ثبت عمق رها کردن» with an empty field sends nothing');
  h.type('fdhDrop', '3.5');
  await only(() => h.click('ثبت عمق رها کردن'), ['POST /api/cycle/reject/drop-depth?mm=3.5'], '... with 3.5 it posts /api/cycle/reject/drop-depth?mm=3.5 (the server refuses it before the bin is taught)');
  report('... and that refusal is shown in Persian under its code, with the English under it', h.text('fdhOut').startsWith(h.page('REFUSAL_CODE_FA.reject_station_missing')) && h.text('fdhOut').includes('(Cycle data refused: no reject station') && h.cls('fdhOut').includes('fdh-bad'), h.text('fdhOut'));
  await only(() => h.click('ثبت محل دورریز'), ['POST /api/cycle/reject/set-here'], '«ثبت محل دورریز» posts /api/cycle/reject/set-here');
  report('... the bin is drawn at the gantry counter, «با مرجع» of the datum, the drop depth still not set', h.markup('fdhReject').includes('۱۰۰٫۵') && h.markup('fdhReject').includes('۵۰٫۲۵') && h.text('fdhOut').includes('عمق رها کردنش هنوز ثبت نشده است'), h.text('fdhOut'));
  h.type('fdhDrop', '3.5');
  await only(() => h.click('ثبت عمق رها کردن'), ['POST /api/cycle/reject/drop-depth?mm=3.5'], 'now the drop depth posts, and is shown as below home, commanded');
  report('... «۳٫۵ mm» «زیر خانه (فرمان‌داده‌شده)»', h.markup('fdhReject').includes('زیر خانه (فرمان‌داده‌شده)') && h.markup('fdhReject').includes('۳٫۵'));
  h.confirmAnswers.push(false);
  await only(() => h.click('ثبت محل دورریز'), [], 'a second «ثبت محل دورریز» asks first; declined, nothing is sent');

  // Z timing.
  report('the Z timing model is shown as assumed («فرضی، اندازه‌گیری نشده») with the 300 ms and 100 ms/mm in its fields',
    h.markup('fdhZTiming').includes('فرضی، اندازه‌گیری نشده') && h.el('fdhZBase').value === '300' && h.el('fdhZPer').value === '100');
  h.type('fdhZBase', '320');
  h.type('fdhZPer', '۱۱۰');
  h.confirmAnswers.push(false);
  await only(() => h.click('ثبت عددهای اندازه‌گیری‌شده'), [], '«ثبت عددهای اندازه‌گیری‌شده» asks first; declined, it sends nothing');
  report('... the question says what the numbers change and that neither the server nor the boards can check them',
    /عددی کمتر از واقعیت نازل را زودتر از وقتش بالا حساب می‌کند/.test(h.confirms[h.confirms.length - 1]) && /سرور درستی این عددها را نمی‌سنجد/.test(h.confirms[h.confirms.length - 1]) && h.confirms[h.confirms.length - 1].includes('۳۲۰') && h.confirms[h.confirms.length - 1].includes('۱۱۰'));
  await only(() => h.click('ثبت عددهای اندازه‌گیری‌شده'), ['POST /api/cycle/z-timing/set?base_ms=320&ms_per_mm=110'], '... accepted, it posts /api/cycle/z-timing/set?base_ms=320&ms_per_mm=110');
  report('... the model is now «اندازه‌گیری‌شده (به گفتهٔ شما)»', h.markup('fdhZTiming').includes('اندازه‌گیری‌شده (به گفتهٔ شما)') && h.markup('fdhSummary').includes('اندازه‌گیری‌شده'));
  h.type('fdhZBase', '3,2');
  await only(() => h.click('ثبت عددهای اندازه‌گیری‌شده'), [], 'a comma in the Z timing fields sends nothing (and asks nothing)');

  // Cycle settings.
  h.type('fdhSHover', '6');
  h.type('fdhSDwellPick', '۱۰');
  h.type('fdhSConsole', false);
  await only(() => h.click('ذخیرهٔ ارتفاع‌ها و مکث‌ها'), ['POST /api/cycle/set?hover_mm=6&dwell_pick_ms=10&console_presence_pause=false'], '«ذخیرهٔ ارتفاع‌ها و مکث‌ها» posts only the changed settings: hover_mm=6, dwell_pick_ms=10, console_presence_pause=false');
  await only(() => h.click('ذخیرهٔ ارتفاع‌ها و مکث‌ها'), [], '... and with nothing changed, nothing');
  h.type('fdhSBlow', '-5');
  await only(() => h.click('ذخیرهٔ ارتفاع‌ها و مکث‌ها'), ['POST /api/cycle/set?blow_ms=-5'], 'a negative blow time is the server\'s to refuse, not the page\'s');
  // The two notes that used to say no code reads these values (stale since the run plan and the executor were built, steps 17 to 22) now say which
  // code reads which, and that being read is not being measured. The claim is held to the code: cycle.ps1 really reads each of the six feeder fields.
  const cycleSrc = readFileSync(join(here, '..', 'cycle.ps1'), 'utf8');
  report('the settings block says the executor reads the cycle settings (and not that it is unbuilt or that no code reads them), and that read is not measured',
    cardHtml.includes('اجراکنندهٔ چرخه این عددها را می‌خواند') && cardHtml.includes('خوانده‌شدن یعنی اندازه‌گیری‌شدن نیست') && !cardHtml.includes('هنوز ساخته نشده') && !cardHtml.includes('هیچ کدی'));
  const sixNote = h.markup('fdhDetail');
  report('the feeder panel says the code reads all six feeder fields, names each one, says that read is not measured, and no longer says no code uses them',
    sixNote.includes('هر شش را می‌خواند') && ['زاویهٔ جیب', 'نوع فیدر', 'فیدر فعال است', 'فاصلهٔ ضربه', 'زمان آرام‌گرفتن نوار', 'جلو رفتن نوار'].every(w => sixNote.includes(w))
    && sixNote.includes('خوانده‌شدن یعنی اندازه‌گیری‌شدن نیست') && !sixNote.includes('هیچ کدی') && !sixNote.includes('فقط ذخیره می‌شوند'));
  const reads = {
    'pocket_angle_deg (the R turn)': /\$rec\.pocket_angle_deg\b[\s\S]{0,80}Get-RunAngleDelta|Get-RunAngleDelta[\s\S]{0,200}\$pocket/.test(cycleSrc) && /\[double\]\$rec\.pocket_angle_deg/.test(cycleSrc),
    'kind (pick modes need pneumatic)': /\$pickMode -and \$null -ne \$rec -and \[string\]\$rec\.kind -cne 'pneumatic'/.test(cycleSrc),
    'enabled (a disabled feeder is refused)': /-not \[bool\]\$rec\.enabled\) \{ Add-RunPlanProblem \$rep 'feeder_disabled'/.test(cycleSrc),
    'interval_ms (the executor strokes the feeder)': /interval_ms = \[int\]\$frec\.interval_ms/.test(cycleSrc),
    'tape_settle_ms (the executor waits for rest)': /settle_ms = \[int\]\$frec\.tape_settle_ms/.test(cycleSrc),
    'advance (before or after the pick)': /\[string\]\$frec\.advance -ceq 'after_pick'/.test(cycleSrc),
  };
  report('cycle.ps1 really reads each of the six feeder fields the note names (' + Object.keys(reads).filter(k => !reads[k]).join(', ') + ')', Object.values(reads).every(Boolean));
  report('no page error in the buttons', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}

// ============================== 4b. the nozzle: ▲ ▼ ▲▲ and the Z step ==============================
{
  const h = await fresh();
  await h.open();
  report('the Z step chips: 1 mm is pressed first (the page\'s step); picking 0.05 on the card marks it on both groups',
    (() => { h.page('setZStep(0.05)'); const a = h.chips('#fdhZChips [data-v]'), b = h.chips('#zStepChips [data-v]'); return a.length === 3 && b.length >= 3 && a.find(c => c.dataset.v === '0.05').pressed === 'true' && a.find(c => c.dataset.v === '1').pressed === 'false' && b.find(c => c.dataset.v === '0.05').pressed === 'true'; })());
  const press = async (id) => { const b = h.buttons().find(x => x.id === id); const n = h.requests.length; await h.page(b.onclick); await h.settle(); return h.posts(n).map(h.sig); };
  report('▼ at 0.05 mm posts /api/head/z?nozzle=1&mm=0.05', JSON.stringify(await press('fdhZDownBtn')) === JSON.stringify(['POST /api/head/z?nozzle=1&mm=0.05']));
  report('▲ at 0.05 mm posts mm=-0.05', JSON.stringify(await press('fdhZUpBtn')) === JSON.stringify(['POST /api/head/z?nozzle=1&mm=-0.05']));
  h.page('setZStep(0.1)'); h.page('fdhPickNozzle("4")');
  report('at 0.1 mm and nozzle 4: ▼ posts nozzle=4&mm=0.1', JSON.stringify(await press('fdhZDownBtn')) === JSON.stringify(['POST /api/head/z?nozzle=4&mm=0.1']));
  report('▲▲ posts /api/head/z-to?nozzle=4&mm=0 (the Heads tab\'s «up to home»)', JSON.stringify(await press('fdhZTopBtn')) === JSON.stringify(['POST /api/head/z-to?nozzle=4&mm=0']));
  h.page('setZStep(5)');
  const n = h.requests.length;
  const r = await press('fdhZDownBtn');
  report('with a Z step the card does not jog by (5 mm), ▼ sends nothing and says which steps it takes', r.length === 0 && h.text('fdhOut').includes('۱، ۰٫۱ یا ۰٫۰۵') && h.text('fdhOut').includes('هیچ فرمانی فرستاده نشد') && h.toastList.some(t => t.includes('۱، ۰٫۱ یا ۰٫۰۵')), h.text('fdhOut'));
  report('... and ▲▲ still goes (it has no step), and so does ▲ (UP is the safe direction: the card never holds it back; it goes as the Heads tab\'s own ▲ would, here 5 mm)',
    JSON.stringify(await press('fdhZTopBtn')) === JSON.stringify(['POST /api/head/z-to?nozzle=4&mm=0']) && JSON.stringify(await press('fdhZUpBtn')) === JSON.stringify(['POST /api/head/z?nozzle=4&mm=-5']));
  h.page('setZStep(1)');
  h.page('VCAL.busy = true');
  const rb = [await press('fdhZDownBtn'), await press('fdhZUpBtn'), await press('fdhZTopBtn')];
  report('while a 0201 plan runs ▼ sends nothing, and the toast is the plan\'s sentence; ▲ and ▲▲ still go (the page\'s rule: a single operator command is left out of the plan guard, and UP is never held back)',
    rb[0].length === 0 && h.toastList.some(t => t.includes('برنامه‌ی کالیبراسیون 0201 در حال اجراست')) && JSON.stringify(rb[1]) === JSON.stringify(['POST /api/head/z?nozzle=4&mm=-1']) && JSON.stringify(rb[2]) === JSON.stringify(['POST /api/head/z-to?nozzle=4&mm=0']), JSON.stringify(rb));
  h.page('VCAL.busy = false');
  // A request of the card unanswered (a write in flight): ▼ waits, ▲ and ▲▲ go.
  h.rules.push({ match: r => r.path === '/api/feeder/set', reply: () => ({ hold: true, body: h.world.view }), once: true });
  h.page('FDH.sel = 3; fdhRenderFeeders(); fdhRenderDetail()');
  h.world.view.feeders.feeders['3'] = taughtRec(1, 2);
  await h.call('fdhLoad', true);
  h.type('fdhFAngle', '9');
  const inflight = h.page('fdhFeederSave()');
  await h.settle();
  const busyRes = [h.page('FDH.busy'), await press('fdhZDownBtn'), await press('fdhZUpBtn'), await press('fdhZTopBtn')];
  report('while a write of the card is unanswered ▼ sends nothing and says to wait; ▲ and ▲▲ still go',
    busyRes[0] === true && busyRes[1].length === 0 && h.text('fdhOut').includes('هنوز جواب نگرفته است') && busyRes[2].length === 1 && busyRes[3].length === 1, JSON.stringify(busyRes));
  h.release();
  await inflight; await h.settle();
  // A read in flight (the card's own): ▼ waits too.
  h.rules.push({ match: r => r.path === '/api/cycle/data', reply: () => ({ hold: true, body: h.world.view }), once: true });
  const reading = h.page('fdhLoad(true)');
  await h.settle();
  const readRes = [h.page('FDH.loading !== null'), await press('fdhZDownBtn'), await press('fdhZUpBtn')];
  report('... and while a read of the card is unanswered', readRes[0] === true && readRes[1].length === 0 && readRes[2].length === 1, JSON.stringify(readRes));
  h.release();
  await reading; await h.settle();
  report('... after the answers ▼ goes again', JSON.stringify(await press('fdhZDownBtn')) === JSON.stringify(['POST /api/head/z?nozzle=4&mm=1']));
  // The readouts follow the status.
  h.page('fdhPickNozzle("1")');
  h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { z_belief: { nozzles: [{ nozzle: 1, cmd_steps: 520, busy_ms_left: 0, held: false }] } })) + ')');
  report('the nozzle readout gives the commanded height, «زیر خانه», and says it is not measured', h.text('fdhZRead').includes('نازل ۱: ۵٫۲ mm زیر خانه') && h.text('fdhZRead').includes('نه اندازه‌گیری'), h.text('fdhZRead'));
  // The answer of a Z jog carries z_heights fresh and z_belief from the PREVIOUS status: the height is z_heights', the belief's busy
  // time and held flag are said to be as of the last status.
  h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { z_heights: { z_1: 525 }, z_belief: { nozzles: [{ nozzle: 1, cmd_steps: 520, busy_ms_left: 0, held: false }] } })) + ')');
  report('the height shown is z_heights\' (5.25 mm), not the older z_belief\'s (5.2 mm) that an answer of a jog still carries', h.text('fdhZRead').includes('۵٫۲۵ mm زیر خانه') && !h.text('fdhZRead').includes('۵٫۲ mm'), h.text('fdhZRead'));
  h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { z_heights: {}, z_belief: { nozzles: [{ nozzle: 1, cmd_steps: 520, busy_ms_left: 0, held: false }] } })) + ')');
  report('... and z_belief\'s height is used only when z_heights has none', h.text('fdhZRead').includes('۵٫۲ mm زیر خانه'), h.text('fdhZRead'));
  h.page('updateUI(' + JSON.stringify(baseStatus()) + ')');
  report('... the gantry counter of the last status is shown, and said to be re-read by the teach buttons', h.text('fdhXyRead').includes('X ۱۰۰٫۵') && h.text('fdhXyRead').includes('Y ۵۰٫۲۵') && h.text('fdhXyRead').includes('خودشان دوباره از کنترلر می‌خوانند'));
  report('... the ▲ ▼ labels carry the step', h.text('fdhZUpBtn').includes('▲ بالا ۱ mm') && h.text('fdhZDownBtn').includes('▼ پایین ۱ mm'), h.text('fdhZDownBtn'));
  h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { z_belief: { nozzles: [{ nozzle: 1, cmd_steps: 520, busy_ms_left: 800, held: true }] } })) + ')');
  report('a nozzle still in a Z move and one holding a lift command that did not leave say so, as of the last status', h.text('fdhZRead').includes('در آخرین وضعیت هنوز در حرکت بود') && h.text('fdhZRead').includes('فرمان بالا بردنش به برد نرسیده است') && h.text('fdhZRead').includes('آخرین وضعیت'), h.text('fdhZRead'));
  h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { z_homed: false })) + ')');
  report('with the head not homed the readout says the height is unknown and what to press', h.text('fdhZRead').includes('معلوم نیست') && h.text('fdhZRead').includes('Home نشده'), h.text('fdhZRead'));
  h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { z_unhomed: [1] })) + ')');
  report('... also when only this nozzle is in the unhomed list', h.text('fdhZRead').includes('معلوم نیست'));
  h.page('setZStep(2)');
  h.page('updateUI(' + JSON.stringify(baseStatus()) + ')');
  report('a Z step the card does not take is named on the readout', h.text('fdhZRead').includes('گام Z الان ۲ mm است'), h.text('fdhZRead'));
  h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { x: null })) + ')');
  report('a status with no gantry counter says so', h.text('fdhXyRead').includes('شمارندهٔ گانتری در وضعیت نیست'));
  h.page('fdhRenderLive(null, true); fdhRenderLive(undefined, true); fdhRenderLive(42, true); fdhRenderLive({ z_homed: true, z_belief: 7, z_unhomed: 5 }, true)');
  report('fdhRenderLive on null, undefined, a number and a malformed status throws nothing', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}

// ============================== 5. refusals, lost answers, one request at a time ==============================
{
  const h = await fresh();
  const W = h.world;
  W.view.feeders.feeders['3'] = taughtRec(10, 20);
  await h.open();
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(3)' });
  const viewBefore = h.page('FDH.view');
  const htmlBefore = h.markup('fdhDetail');
  // Every code in the table, answered by the depth route: the Persian under the code, the English under it, nothing changed, no re-read.
  const CODES = ['feeder_not_taught', 'nozzle_not_at_pocket', 'head_rebooted', 'nozzle_busy', 'gantry_moving', 'depth_over_max', 'tip_unknown', 'calibration_missing', 'cycle_write', 'readback_refused', 'stop_pending', 'stop_halted'];
  let allOk = true; const wrong = [];
  for (const c of codes) {
    const text = `Cycle data refused: reason ${c}. Nothing was written.`;
    h.rules.push({ match: r => r.path === '/api/feeder/depth', reply: () => h.refusal(text, c), once: true });
    const n = h.requests.length;
    await h.click('ثبت عمق برداشت');
    const fa = h.page(`REFUSAL_CODE_FA[${JSON.stringify(c)}]`);
    const ok = h.text('fdhOut') === fa + '\n(' + text + ')' && h.cls('fdhOut').includes('fdh-bad') && h.cycleReqs(n).length === 1 && h.page('FDH.view') === viewBefore && !h.page('FDH.busy');
    if (!ok) { allOk = false; wrong.push(c); }
  }
  report(`each of the ${codes.length} step-15 codes, answered by a route, is shown as its Persian sentence with the English under it; the view is unchanged and nothing is read again`, allOk, wrong.join(', '));
  report('... the same sentence goes to the page\'s toast', h.toastList.length >= codes.length && h.toastList.some(t => t.includes(h.page(`REFUSAL_CODE_FA[${JSON.stringify(codes[codes.length - 1])}]`))) && h.toastList.some(t => t.includes(h.page('REFUSAL_CODE_FA.stop_halted'))));
  report('... and the detail is as it was (no half-applied state)', h.markup('fdhDetail') === htmlBefore);
  // The gate refusal that carries no code: by its text.
  const gate = 'Axes still moving - wait for the previous move to finish';
  h.rules.push({ match: r => r.path === '/api/feeder/teach', reply: () => h.refusal(gate, ''), once: true });
  h.confirmAnswers.push(true);
  await h.click('ثبت جای فیدر');
  report('a refusal with no code (a gate of the gantry) is translated by its text, with the English under it', h.text('fdhOut') === h.page(`translateRefusal(${JSON.stringify(gate)})`) && h.text('fdhOut').startsWith('گانتری هنوز در حال حرکت است'), h.text('fdhOut'));
  // An unknown code and an unknown text show the server's English as it is.
  h.rules.push({ match: r => r.path === '/api/feeder/teach', reply: () => h.refusal('Something new the page has no sentence for', 'a_code_nobody_wrote'), once: true });
  h.confirmAnswers.push(true);
  await h.click('ثبت جای فیدر');
  report('a code and a text the page does not know are shown as the server wrote them, never hidden', h.text('fdhOut') === 'Something new the page has no sentence for' && h.cls('fdhOut').includes('fdh-bad'), h.text('fdhOut'));
  // A refusal answers the machine state: the page takes it.
  h.rules.push({ match: r => r.path === '/api/feeder/teach', reply: () => ({ body: Object.assign(baseStatus(), { armed: false, error: 'Machine is DISARMED - arm first', code: '' }) }), once: true });
  h.confirmAnswers.push(true);
  await h.click('ثبت جای فیدر');
  report('... and its machine state is taken by the page (the machine is shown disarmed)', h.page('machineState.armed') === false && h.text('fdhOut').startsWith('دستگاه Disarm است'), h.text('fdhOut'));

  // Answers that are not understood, lost or aborted: the files are read again.
  const reread = async (reply, what) => {
    const n = h.requests.length;
    h.rules.push({ match: r => r.path === '/api/feeder/teach', reply, once: true });
    h.confirmAnswers.push(true);
    await h.click('ثبت جای فیدر');
    const reads = h.cycleReqs(n).filter(r => r.method === 'GET');
    report(`${what}: the card says it does not know whether the write was made, and reads the files again`, reads.length === 1 && !h.page('FDH.busy') && /نمی‌دانیم درخواست انجام شده یا نه|ممکن است درخواست انجام شده باشد/.test(h.text('fdhOut')), h.text('fdhOut') + ' / ' + h.cycleReqs(n).map(h.sig).join(','));
  };
  await reread(() => ({ garbage: true, body: null }), 'an answer that is not JSON');
  await reread(() => ({ body: baseStatus() }), 'a machine state with no error and no view (an answer of another kind)');
  await reread(() => ({ body: [1, 2] }), 'an array');
  await reread(() => ({ body: null }), 'null');
  await reread(() => ({ body: Object.assign(clone(W.view), { success: false }) }), 'a view without success');
  await reread(() => ({ body: { success: true, message: 'ok' } }), 'success without the cycle view');
  await reread(() => ({ throws: true }), 'a request that fails');
  // Aborted by STOP while in flight.
  h.rules.push({ match: r => r.path === '/api/feeder/teach', reply: () => ({ hold: true, body: W.view }), once: true });
  h.confirmAnswers.push(true);
  const n = h.requests.length;
  const pr = h.page('fdhTeach()');
  await h.settle();
  const busyDuring = h.page('FDH.busy') && h.el('fdhCard').attrs.get('aria-busy') === 'true';
  h.page('abortServerFetches()');
  await pr; await h.settle();
  report('STOP while a write is in flight aborts it; the card says the answer did not come, reads the files, and is free again', busyDuring && !h.page('FDH.busy') && h.el('fdhCard').attrs.get('aria-busy') === 'false' && h.cycleReqs(n).filter(r => r.method === 'GET').length === 1 && /جواب سرور نرسید/.test(h.text('fdhOut') + ' ' + h.text('jobLogBox')), h.text('fdhOut'));
  // One request at a time.
  h.rules.push({ match: r => r.path === '/api/feeder/depth', reply: () => ({ hold: true, body: W.view }), once: true });
  const n2 = h.requests.length;
  const first = h.page('fdhDepth()');
  await h.settle();
  const second = h.page('fdhDepth()');
  const third = h.page('fdhFeederSave()');
  const fourth = h.page('fdhBoardTouch()');
  await h.settle();
  report('while one request of the card is unanswered, no second is sent, and the card says to wait', h.posts(n2).length === 1 && h.text('fdhOut').includes('هنوز جواب نگرفته است'), h.posts(n2).map(h.sig).join(','));
  h.release();
  await first; await second; await third; await fourth; await h.settle();
  report('... and after the answer the card takes requests again', !h.page('FDH.busy'));
  report('no page error in the refusals', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}

// ============================== 5b. typed values survive a re-draw ==============================
{
  const h = await fresh();
  const W = h.world;
  W.view.feeders.feeders['3'] = taughtRec(10, 20);
  W.view.feeders.feeders['6'] = taughtRec(11, 21);
  await h.open();
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(3)' });
  h.type('fdhFAngle', '33');
  h.type('fdhPkg_0402', '0.41');
  h.type('fdhZBase', '777');
  h.type('fdhSDwellPick', '30');
  h.type('fdhSHover', '7');
  // A re-draw of each section with the same stored values under the typed ones (the stored text of a neighbouring field changes, so the
  // markup is not the same as before and is really drawn again): what was typed stays. An input drawn again is a new input in this DOM.
  const before = ['fdhDetail', 'fdhPackages', 'fdhZTiming', 'fdhSettings'].map(id => h.markup(id));
  const oldAngle = h.el('fdhFAngle');
  W.view.feeders.feeders['3'].interval_ms = 77; W.view.feeders.feeders['3'].interval_source = 'operator';
  W.view.cycle.packages['0603'] = { thickness_mm: 0.5, source: 'measured' };
  W.view.z_timing_in_use.source = 'measured';
  W.view.cycle.dwell.place_ms = 9;
  await h.click('خواندن دوباره از سرور');
  const after = ['fdhDetail', 'fdhPackages', 'fdhZTiming', 'fdhSettings'].map(id => h.markup(id));
  report('(setup) each of the four sections was really drawn again, and its typed input is a new element', before.every((m, i) => m !== after[i]) && h.el('fdhFAngle') !== oldAngle, before.map((m, i) => m !== after[i]).join(','));
  report('a number typed and not saved stays in its field when its section is drawn again (angle, a package, Z timing, dwell, hover)',
    h.el('fdhFAngle').value === '33' && h.el('fdhPkg_0402').value === '0.41' && h.el('fdhZBase').value === '777' && h.el('fdhSDwellPick').value === '30' && h.el('fdhSHover').value === '7',
    [h.el('fdhFAngle').value, h.el('fdhPkg_0402').value, h.el('fdhZBase').value, h.el('fdhSDwellPick').value, h.el('fdhSHover').value].join(' '));
  report('... and a field nobody typed in shows the new stored value (interval 77, 0603 at 0.5, dwell after 9)', h.el('fdhFInterval').value === '77' && h.el('fdhPkg_0603').value === '0.5' && h.el('fdhSDwellPlace').value === '9');
  // The stored value changed under it: the stored value wins, the typed one is dropped.
  W.view.feeders.feeders['3'].pocket_angle_deg = 5;
  W.view.feeders.feeders['3'].pocket_angle_source = 'operator';
  await h.click('خواندن دوباره از سرور');
  report('when the stored value changes under a typed one (a read shows a new angle), the stored value is shown', h.el('fdhFAngle').value === '5' && !('fdhFAngle' in h.page('FDH.draft')), h.el('fdhFAngle').value);
  report('... and the other typed values are still there', h.el('fdhPkg_0402').value === '0.41' && h.el('fdhSHover').value === '7' && h.el('fdhZBase').value === '777');
  // Typing back the stored value is no longer a draft.
  h.type('fdhSHover', '5');
  report('typing the stored value back removes the draft', !('fdhSHover' in h.page('FDH.draft')));
  // Selecting another feeder drops the first one's drafts.
  h.type('fdhFAngle', '44');
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(6)' });
  report('selecting another feeder shows that feeder\'s stored values, not the first one\'s typed ones', h.el('fdhFAngle').value === '0' && h.page('FDH.sel') === 6, h.el('fdhFAngle').value);
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(3)' });
  report('... and coming back does not bring the typed 44 back', h.el('fdhFAngle').value === '5');
  // Two feeders with the same stored value: what was typed for one is not carried to the other.
  W.view.feeders.feeders['8'] = taughtRec(12, 22);
  W.view.feeders.feeders['9'] = taughtRec(13, 23);
  await h.click('خواندن دوباره از سرور');
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(8)' });
  h.type('fdhFAngle', '44');
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(9)' });
  report('what was typed for feeder 8 is not carried to feeder 9 when both store the same angle', h.el('fdhFAngle').value === '0' && h.page('FDH.sel') === 9, h.el('fdhFAngle').value);
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(3)' });
  // A status poll (the live readouts) touches no field.
  h.type('fdhFAngle', '9');
  for (let i = 0; i < 5; i++) h.page('updateUI(' + JSON.stringify(W.status) + ')');
  report('five status updates leave a typed value alone', h.el('fdhFAngle').value === '9');
  // A saved form: after the answer the field shows what the server stored.
  await h.click('ذخیرهٔ تنظیم‌های فیدر');
  report('after the save the field shows the stored value, and the draft is gone', h.el('fdhFAngle').value === '9' && !('fdhFAngle' in h.page('FDH.draft')) && h.markup('fdhDetail').includes('از شما'));
  h.off();
}

// ============================== 6. every string from the server is escaped ==============================
{
  const h = await fresh();
  const W = h.world;
  const X = '<img src=x onerror="alert(1)">&\'';
  const Q = '" autofocus onfocus="alert(2)';
  const v = W.view;
  v.problem = X; v.feeders.problem = Q; v.load_problems = { cycle: X, feeders: Q, machine_state: X, machine_state_kept: true };
  v.datum_id = X; v.datum_source = X;
  v.z_timing_in_use = { base_ms: 300, ms_per_mm: 100, source: X };
  v.cycle.tips = { '2': { delta_mm: -0.3, source: X }, '3': { delta_mm: 0.2, source: Q } };
  v.cycle.packages = { '0201': { thickness_mm: 0.2, source: X }, '<img src=x>': { thickness_mm: 0.3, source: X }, '0402': { thickness_mm: '<b>', source: Q } };
  v.cycle.place_press_mm = { mm: 1, source: X }; v.cycle.pick_bite_mm = { mm: 1, source: Q }; v.cycle.hover_mm = { mm: 5, source: X };
  v.cycle.dwell = { pick_ms: 1, place_ms: 2, source: X }; v.cycle.blow = { enabled: false, ms: 120, source: Q };
  v.cycle.reject = { x_mm: 1, y_mm: 2, drop_depth_mm: 3, datum_id: X, datum_source: Q, at: X };
  v.cycle.board.points = [{ x_mm: 1, y_mm: 2, depth_mm: 3, nozzle: 1, at: X, job: X, datum_id: Q, offset_measured: false }, { x_mm: '<b>', y_mm: {}, depth_mm: null, nozzle: '<i>', at: 5, job: null, datum_id: null }];
  v.board.points = 2; v.board.surface = { problem: X, used: 1, untipped: 1, datum_mismatch: 1 };
  v.feeders.feeders = {
    '3': rec({ x_mm: 1, y_mm: 2, xy_source: X, datum_id: X, datum_source: Q, taught_at: X, pick_depth_mm: 4, depth_source: Q, depth_nozzle: 1, depth_delta_mm: 0, depth_at: X, kind: X, advance: Q, pocket_angle_source: X, interval_source: Q, tape_settle_source: X, advance_source: Q }),
    '<b>': rec({}), '4"': rec({}),
  };
  v.nozzle_count = '<b>';
  h.page(`components.push({ ref: 'R1', feeder: 3 })`);
  h.rules.push({ match: r => r.path === '/api/feeder/teach', reply: () => ({ body: Object.assign(clone(v), { success: true, message: X }) }), once: true });
  await h.open();
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(3)' });
  const hosts = ['fdhSummary', 'fdhFiles', 'fdhFeederList', 'fdhDetail', 'fdhBoard', 'fdhTips', 'fdhPackages', 'fdhReject', 'fdhZTiming', 'fdhSettings', 'fdhNozzle'];
  const all = hosts.map(id => h.markup(id)).join('\n');
  report('hostile strings in every field of the view are drawn as text: no raw <img, no raw <script, no attribute broken out of',
    !/<img/i.test(all) && !/<script/i.test(all) && !/" autofocus/.test(all) && !/' autofocus/.test(all), all.match(/<img[^>]*>/i) ? all.match(/<img[^>]*>/i)[0] : '');
  const bal = tag => (all.match(new RegExp('<' + tag + '(\\s|>)', 'g')) || []).length - (all.match(new RegExp('</' + tag + '>', 'g')) || []).length;
  const unbalanced = ['div', 'table', 'thead', 'tbody', 'tr', 'td', 'th', 'span', 'b', 'button', 'label', 'select', 'option'].filter(t => bal(t) !== 0);
  report('every tag the card draws is closed, hostile data included (an unescaped < would unbalance them)', unbalanced.length === 0, unbalanced.map(t => t + ':' + bal(t)).join(' '));
  const escX = '&lt;img src=x onerror=&quot;alert(1)&quot;&gt;&amp;&#39;';
  const shown = (all.split(escX).length - 1);
  report('... and they are shown (escaped) in many places - ' + shown + ' times - so the check above is not passing on empty output', shown >= 15, String(shown));
  report('... in the attributes too (the select that keeps an unknown stored word as its own choice)', all.includes(`<option value="${escX}" selected>`) , all.match(/<option value="[^"]*" selected>/g) ? all.match(/<option value="[^"]*" selected>/g).join(' ') : 'no such option');
  report('a hostile key under feeders and a hostile package name are not drawn as controls (the key is not a feeder number, the name not letters and digits)',
    !h.markup('fdhFeederList').includes('&lt;b&gt;') && !/fdhPackageSet\('/.test(h.markup('fdhPackages').replace(/fdhPackageSet\('(0201|0402)'\)/g, '')) && h.markup('fdhFeederList').includes('۲ رکورد در فایل فیدرها شمارهٔ نامعتبر دارد'), h.markup('fdhFeederList').slice(-200));
  report('a nozzle count that is not a number falls back to the page\'s own (8 rows in the tip table, 8 options)', (h.markup('fdhTips').match(/<tr><td><span class="num">\d+<\/span><\/td>/g) || []).length === 8 && (h.markup('fdhNozzle').match(/<option/g) || []).length === 8);
  report('numbers that are strings, objects or null are «نامعلوم», never printed (not even escaped)', !all.includes('&lt;b&gt;') && !all.includes('&lt;i&gt;') && !all.includes('[object') && h.markup('fdhBoard').includes('نامعلوم'));
  // The text paths (textContent): a hostile message of a write, a hostile refusal.
  await h.click('ثبت جای فیدر');
  report('a hostile message of the server is shown as text in the output (textContent)', h.text('fdhOut').includes(X) && !/<img/.test(h.markup('fdhOut')) && h.markup('fdhOut').includes(escX), h.markup('fdhOut').slice(0, 200));
  h.rules.push({ match: r => r.path === '/api/feeder/depth', reply: () => h.refusal(X, 'a_code_nobody_wrote'), once: true });
  await h.click('ثبت عمق برداشت');
  report('a hostile refusal text is shown as text, in the output and in the toast', h.text('fdhOut') === X && !/<img/.test(h.markup('fdhOut')) && h.toastList[h.toastList.length - 1] === X);
  h.rules.push({ match: r => r.path === '/api/feeder/depth', reply: () => h.refusal('x', X), once: true });
  await h.click('ثبت عمق برداشت');
  report('a hostile code is not looked up as anything: the text is shown, nothing throws', h.text('fdhOut') === 'x' && h.errors.length === 0);
  const proto = ['__proto__', 'constructor', 'toString', 'hasOwnProperty'];
  const protoOk = proto.every(c => { const t = h.page(`translateRefusal('x', ${JSON.stringify(c)})`); return t === 'x'; });
  report('a code named like an object property (__proto__, constructor, toString) is not taken for a table entry', protoOk);
  const pv = ['__proto__', 'constructor', 'toString'].map(s => h.call('fdhSrc', s));
  report('a source word named like an object property is shown as an unknown source', pv.every(t => t.startsWith('منبع ناشناخته')), pv.join(' | '));
  report('no page error while drawing hostile data', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}

// ============================== 6b. files that cannot be read, board verdicts, units ==============================
{
  const h = await fresh();
  const W = h.world;
  W.view.problem = 'cycle.json is unreadable - not replaced';
  W.view.feeders.problem = 'feeders.json is unreadable - not replaced';
  W.view.load_problems = { cycle: 'cycle.json: x', feeders: 'feeders.json: y' };
  await h.open();
  report('an unreadable cycle.json and feeders.json are said so in red; the badge says a file cannot be read; the lists are said to be defaults, not the files',
    h.text('fdhBadge') === 'فایلی خوانده نمی‌شود' && h.markup('fdhFiles').includes('خوانده نمی‌شود و این سرور آن را جایگزین نمی‌کند') && h.markup('fdhFiles').includes('فهرست خالی یعنی فایل خوانده نشد') && h.markup('fdhFiles').includes('هنگام روشن شدن سرور فایل چرخه خوانده نشد'), h.markup('fdhFiles').replace(/<[^>]*>/g, ' ').slice(0, 300));
  // H2 (2026-11-11): machine-state.json (the calibration and the gantry, homing and head settings) that the server could not read at start-up, or found missing with a .bak beside it. The
  // banner line is the server's own sentence, drawn as text, in two variants: its bytes are KEPT (amber) or the copy could NOT be made and nothing is written to the file (red).
  const msKept = 'machine-state.json: unreadable: Unexpected character - the original bytes are kept as machine-state.json.unreadable-0123456789ab and machine-state.json.bak.unreadable-fedcba987654';
  W.view.load_problems = { cycle: '', feeders: '', machine_state: msKept, machine_state_kept: true };
  await h.click('خواندن دوباره از سرور');
  const msA = h.markup('fdhFiles');
  report('a machine-state.json that was not read, its bytes kept: an amber line naming the file, saying what was left of it (the file and/or the .bak beside it) is kept, that there is NO restore button for it, that it is put back by hand with the SERVER STOPPED first (the server rewrites the file every 30 s at the latest and would overwrite a copy put there while it runs), and the server sentence with both copy names',
    msA.includes('fdh-warn') && msA.includes('machine-state.json') && msA.includes('نگه داشته شد') && msA.includes('دکمهٔ برگرداندن نیست') && msA.includes('اول سرور را ببندید') && msA.includes('سرور را دوباره روشن کنید') && msA.includes('رونویسی می‌شود') && msA.includes('machine-state.json.unreadable-0123456789ab') && msA.includes('machine-state.json.bak.unreadable-fedcba987654') && !msA.includes('ساخته نشد؛ پس سرور'), msA);
  W.view.load_problems = { cycle: '', feeders: '', machine_state: 'machine-state.json: unreadable: x - NOT kept (machine-state.json could not be copied aside); nothing is written to machine-state.json until the copy can be made', machine_state_kept: false };
  await h.click('خواندن دوباره از سرور');
  const msB = h.markup('fdhFiles');
  report('... and when the copy could NOT be made: a red line saying nothing is written to the file until it can be, and to check the free space and the folder',
    /fdh-bad[^>]*>[^<]*تنظیمات ماشین/.test(msB) && msB.includes('ساخته نشد؛ پس سرور تا ساخته شدن کپی چیزی در آن نمی‌نویسد') && msB.includes('NOT kept'), msB);
  W.view.load_problems = { cycle: '', feeders: '', machine_state: '', machine_state_kept: true };
  await h.click('خواندن دوباره از سرور');
  report('... and with nothing to say (the file was read) there is no machine-state line', !h.markup('fdhFiles').includes('تنظیمات ماشین'));
  W.view.load_problems = { cycle: '', feeders: '' };
  await h.click('خواندن دوباره از سرور');
  report('... and an older server that sends no machine_state at all draws no line and no error', !h.markup('fdhFiles').includes('تنظیمات ماشین') && h.errors.length === 0);
  W.view.problem = ''; W.view.feeders.problem = ''; W.view.load_problems = { cycle: '', feeders: '' }; W.view.exists = false; W.view.feeders.exists = false;
  await h.click('خواندن دوباره از سرور');
  report('files that do not exist yet are said to be made by the first write', h.markup('fdhFiles').includes('هنوز ساخته نشده است') && h.text('fdhBadge') === 'خوانده شد');
  W.view.exists = true; W.view.feeders.exists = true;
  const verdict = async (points, surface) => { W.view.cycle.board.points = points; W.view.board.surface = surface; await h.click('خواندن دوباره از سرور'); return h.markup('fdhBoard').replace(/<[^>]*>/g, ' ').replace(/\s+/g, ' '); };
  const pt = n => ({ x_mm: n, y_mm: n * 2, depth_mm: 10, nozzle: 1, at: '2026-10-21T09:10:00.0000000Z', job: '', datum_id: 'D1', offset_measured: true });
  report('the surface verdicts: none yet', (await verdict([], { problem: '', used: 0, untipped: 0, datum_mismatch: 0 })).includes('هنوز نقطه‌ای ثبت نشده است'));
  report('... too few usable points (board_points_insufficient)', (await verdict([pt(1), pt(2)], { problem: 'board_points_insufficient', used: 2, untipped: 0, datum_mismatch: 0 })).includes('سطح ساخته نمی‌شود: دست‌کم سه نقطهٔ لمس با نوک معلوم لازم است و ۲ نقطه دارد'));
  report('... collinear points (board_degenerate)', (await verdict([pt(1), pt(2), pt(3)], { problem: 'board_degenerate', used: 3, untipped: 0, datum_mismatch: 0 })).includes('روی یک خط‌اند'));
  report('... a problem code the page does not know is shown with the code', (await verdict([pt(1)], { problem: 'new_problem', used: 1, untipped: 0, datum_mismatch: 0 })).includes('کد new_problem'));
  const withNotes = await verdict([pt(1), pt(2), pt(3), pt(4)], { problem: '', used: 3, untipped: 1, datum_mismatch: 2 });
  report('... a good surface from three of four points, with the points left out for a tip and those under another datum said', withNotes.includes('سطح ساخته می‌شود، از ۳ نقطه') && withNotes.includes('۱ نقطه کنار گذاشته شد') && withNotes.includes('۲ نقطه با مرجع گانتری دیگری'), withNotes.slice(0, 400));
  W.view.cycle.board.points = [Object.assign(pt(1), { datum_id: 'OTHER' })];
  await h.click('خواندن دوباره از سرور');
  report('a point touched under another datum is marked «مرجع دیگر»', h.markup('fdhBoard').includes('مرجع دیگر'));
  // Units and honesty in the wording: with a feeder selected, a depth, the bin and a drop depth drawn.
  W.view.feeders.feeders['3'] = taughtRec(1, 2, { pick_depth_mm: 7, depth_source: 'touch', depth_nozzle: 1, depth_delta_mm: 0, depth_at: '2026-10-21T09:05:00.0000000Z' });
  W.view.cycle.reject = { x_mm: 5, y_mm: 6, drop_depth_mm: 2, datum_id: 'D1', datum_source: 'switch_home', at: '2026-10-21T09:15:00.0000000Z' };
  await h.click('خواندن دوباره از سرور');
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(3)' });
  const said = (re, where) => re.test(where);
  report('the nozzle block says the height is commanded, not measured; the board block that no sensor sees a touch; the feeder panel that its depth is commanded, not measured; the reject bin that nothing sees a bin',
    said(/فرمان‌داده‌شده است، نه اندازه‌گیری/, cardHtml) && said(/هیچ سنسوری لمس را نمی‌بیند/, cardHtml) && said(/عمق برداشت \(فرمان‌داده‌شده، نه اندازه‌گیری\)/, h.markup('fdhDetail'))
    && said(/نمی‌بیند که ظرفی/, cardHtml + h.markup('fdhReject')) && said(/زیر خانه \(فرمان‌داده‌شده\)/, h.markup('fdhReject')));
  report('the tip delta\'s sign convention is stated: a longer tip reaches sooner, so its delta is negative', /نوک بلندتر زودتر می‌رسد، پس اختلافش منفی است/.test(cardHtml));
  report('the Z timing section says the model is a belief, that a smaller figure counts a nozzle up too early, and that the server cannot check the operator\'s figures',
    h.markup('fdhZTiming').includes('خودِ مدل یک باور است') && h.markup('fdhZTiming').includes('عددی کمتر از واقعیت نازلی را زودتر از وقتش بالا حساب می‌کند') && /بدون اینکه بتواند درستی‌شان را بسنجد/.test(h.markup('fdhZTiming')));
  h.off();
}

// ============================== 7. «برو ببین» ==============================
// The simulated gantry is scripted here (world.script): each status poll takes the next entry. The feeder's pocket is at 110.5, 60.25;
// the gantry's counters start at 100.5, 50.25, so a status with the old counters is a status from before the move.
const VISIT_TX = 110.5, VISIT_TY = 60.25;
async function visitPage(extra) {
  const h = await fresh();
  h.world.view.feeders.feeders['3'] = taughtRec(VISIT_TX, VISIT_TY);
  if (extra) extra(h);
  await h.open();
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(3)' });
  // The page polls /api/status itself once a second, unless it is hidden; hidden, the polls the script sees are the card's own.
  h.document.hidden = true;
  return h;
}
{
  const h = await visitPage();
  const W = h.world;
  const visitReqs = from => h.posts(from).filter(r => r.path === '/api/feeder/visit');
  const statusPolls = from => h.requests.slice(from).filter(r => r.path === '/api/status').length;
  // ---- reached: moving, moving, then idle with the counter on the point sent
  W.script = [{ moving: true }, { moving: true, x: 105 }, { moving: false, x: VISIT_TX, y: VISIT_TY }];
  const n0 = h.requests.length;
  const p = h.page('fdhVisit()');
  await h.settle();
  const during = h.page('pageMotionCodes()');
  const pendingDuring = h.page('FDH.visiting');
  const run = await h.until(p, 150);
  const out = h.text('fdhOut');
  report('«برو ببین» posts /api/feeder/visit?id=3, then polls /api/status until a status says idle with the counter on the point sent (three polls here)',
    visitReqs(n0).length === 1 && visitReqs(n0)[0].search === '?id=3' && statusPolls(n0) === 3 && run.finished, `${statusPolls(n0)} polls`);
  report('... while it waits it is registered as a routine of the page (PAGE_MOTION) and pending (FDH.visiting), and it is neither after', during.includes('fdhVisit') && pendingDuring === true && h.page('pageMotionCodes()').length === 0 && h.page('FDH.visiting') === false, JSON.stringify(during));
  report('... what it says: the status reads the gantry idle and the counter on the point sent; it is a read of the counter only; the centre of the pocket is for the camera image',
    out.includes('وضعیت می‌گوید گانتری ایستاده') && out.includes('شمارنده X ۱۱۰٫۵') && out.includes('Y ۶۰٫۲۵') && out.includes('تفاوت کمتر از ۰٫۰۱ mm') && out.includes('این فقط خواندن شمارنده است؛ مرکز جیب را در تصویر دوربین بالا ببینید') && h.cls('fdhOut').includes('fdh-ok'), out);
  report('... and it claims no arrival, no touch and no alignment («رسید», «لمس شد», «روی جیب است»)', !/رسید|لمس شد|روی جیب است|هم‌خط|نشست/.test(out), out);

  // ---- THE FINDING: a status that says idle with the OLD counters (a read from before the move began, or a snapshot up to 1 s old)
  // is not the end of the move. The card keeps waiting, says nothing of a stop, and ends only on idle AND the point.
  W.status.x = 100.5; W.status.y = 50.25; W.status.moving = false;
  W.script = [{ moving: false }, { moving: false }, { moving: true, x: 104, y: 55 }, { moving: false, x: VISIT_TX, y: VISIT_TY }];
  const n1 = h.requests.length;
  const p1 = h.page('fdhVisit()');
  await h.settle();
  await h.advance(150); await h.advance(150);
  const early = h.text('fdhOut');
  const stillWaiting = h.page('FDH.visiting') === true && statusPolls(n1) === 2;
  report('a status that says idle with the OLD counters, twice, is not taken for the end of the move: the card is still waiting and has not said the gantry stopped',
    stillWaiting && !early.includes('وضعیت می‌گوید گانتری ایستاده') && !early.includes('دیده نشد') && early.includes('گانتری در راه است'), `${statusPolls(n1)} polls, pending ${h.page('FDH.visiting')}: ${early}`);
  const run1 = await h.until(p1, 150);
  report('... it ends on the status that is idle with the counter on the point sent (the fourth poll), and only then says so', run1.finished && statusPolls(n1) === 4 && h.text('fdhOut').includes('وضعیت می‌گوید گانتری ایستاده') && h.cls('fdhOut').includes('fdh-ok'), `${statusPolls(n1)} polls: ${h.text('fdhOut')}`);
  // The same with a counter that is idle and one pulse-rounding from the point (0.004 mm): within the tolerance of the status's rounding.
  W.status.x = 100.5; W.status.y = 50.25;
  W.script = [{ moving: false }, { moving: false, x: VISIT_TX + 0.004, y: VISIT_TY - 0.004 }];
  const p1b = h.page('fdhVisit()');
  await h.until(p1b, 150);
  report('... a counter 0.004 mm from the point (the rounding of the status) counts as on it; one at 0.5 mm does not (next test)', h.text('fdhOut').includes('وضعیت می‌گوید گانتری ایستاده') && h.cls('fdhOut').includes('fdh-ok'), h.text('fdhOut'));

  // The counter on the point while the status still says moving (the gantry already there, or passing it) is not the end either: both are needed.
  W.status.x = VISIT_TX; W.status.y = VISIT_TY; W.status.moving = true;
  W.script = [{ moving: true }, { moving: true }, { moving: false }];
  const n1c = h.requests.length;
  const p1c = h.page('fdhVisit()');
  const run1c = await h.until(p1c, 150);
  report('a status with the counter on the point but still moving does not end the wait: it ends on the first one that is idle as well (the third poll here)', run1c.finished && statusPolls(n1c) === 3 && h.cls('fdhOut').includes('fdh-ok'), `${statusPolls(n1c)} polls: ${h.text('fdhOut')}`);

  // ---- idle for good, away from the point: after the 30 s the card says so and calls it a warning, with the difference
  W.status.x = 100.5; W.status.y = 50.25;
  W.script = [{ moving: false, x: VISIT_TX + 0.5, y: VISIT_TY - 0.25 }];
  const t2 = h.clock.now;
  const p2 = h.page('fdhVisit()');
  const run2 = await h.until(p2, 500, 60000);
  const out2 = h.text('fdhOut');
  report('a gantry read idle away from the point for the whole wait ends it after 30 s with the difference and a warning, never with «ایستاد» as a success',
    run2.finished && h.clock.now - t2 >= 30000 && h.clock.now - t2 < 40000 && out2.includes('ایستادن گانتری روی نقطهٔ فرمان‌داده‌شده دیده نشد') && out2.includes('زمان ۳۰ ثانیه') && out2.includes('ایستاده اما دور از نقطه') && out2.includes('تفاوت X ۰٫۵') && out2.includes('Y ‎−۰٫۲۵') && h.cls('fdhOut').includes('fdh-warn') && !h.cls('fdhOut').includes('fdh-ok') && !out2.includes('وضعیت می‌گوید گانتری ایستاده'),
    `${h.clock.now - t2} ms: ${out2}`);
  // ---- it never stops: thirty seconds on the fake clock
  W.status.x = 100.5; W.status.y = 50.25;
  W.script = [{ moving: true }];
  const t3 = h.clock.now;
  const p3 = h.page('fdhVisit()');
  const run3 = await h.until(p3, 500, 60000);
  report('a gantry read moving for the whole wait ends it after 30 s with a sentence that says it was still moving, not a success',
    run3.finished && h.clock.now - t3 >= 30000 && h.clock.now - t3 < 40000 && h.text('fdhOut').includes('ایستادن گانتری روی نقطهٔ فرمان‌داده‌شده دیده نشد') && h.text('fdhOut').includes('گانتری را در حرکت نشان می‌داد') && h.cls('fdhOut').includes('fdh-warn'), `${h.clock.now - t3} ms: ${h.text('fdhOut')}`);
  report('... and the card can visit again after it', h.page('FDH.visiting') === false && h.page('pageMotionCodes()').length === 0);
  // ---- STOP during the wait
  W.script = [{ moving: true }];
  const p4 = h.page('fdhVisit()');
  await h.settle();
  await h.advance(300);
  h.page('abortServerFetches()');
  const run4 = await h.until(p4, 150, 5000);
  report('STOP pressed during the wait ends it at once, saying so, whatever the clock says', run4.finished && run4.ms < 5000 && h.text('fdhOut').includes('دیده نشد') && h.text('fdhOut').includes('STOP یا Disarm زده شد'), `${run4.ms} ms: ${h.text('fdhOut')}`);
  // ---- Disarm during the wait
  W.script = [{ moving: true }];
  const p5 = h.page('fdhVisit()');
  await h.settle();
  W.script = [{ armed: false }];
  const run5 = await h.until(p5, 150, 5000);
  W.status.armed = true;
  report('a status that says the machine is no longer armed ends the wait too, saying so', run5.finished && h.text('fdhOut').includes('دیده نشد') && h.text('fdhOut').includes('دستگاه دیگر Arm نیست'), h.text('fdhOut'));
  // ---- a refusal of the visit: no wait, nothing pending
  W.script = [{ moving: false }];
  h.rules.push({ match: r => r.path === '/api/feeder/visit', reply: () => h.refusal('Axes still moving - wait for the previous move to finish', ''), once: true });
  const n1r = h.requests.length;
  const p6 = h.page('fdhVisit()');
  const run6 = await h.until(p6, 150, 3000);
  report('a refused visit is shown in Persian (by the gate\'s text), the card waits for nothing, and nothing stays pending', run6.finished && h.text('fdhOut').startsWith('گانتری هنوز در حال حرکت است') && statusPolls(n1r) === 0 && h.page('FDH.visiting') === false, h.text('fdhOut'));
  h.rules.push({ match: r => r.path === '/api/feeder/visit', reply: () => h.refusal('Cycle data refused: feeder 3 has no taught position. Nothing was written.', 'feeder_not_taught'), once: true });
  const p7 = h.page('fdhVisit()');
  await h.until(p7, 150, 3000);
  report('... and the code feeder_not_taught is read from the answer', h.text('fdhOut').startsWith(h.page('REFUSAL_CODE_FA.feeder_not_taught')) && h.page('FDH.visiting') === false);
  // ---- a plan of the 0201 card, or the runner, is running: the visit does not start, and nothing is sent
  h.page('VCAL.busy = true');
  const n2 = h.requests.length;
  const r8 = await h.run(h.page('fdhVisit()'));
  h.page('VCAL.busy = false');
  report('while a 0201 plan runs «برو ببین» does not start: the plan\'s toast, nothing sent, false, nothing pending', r8 === false && h.posts(n2).length === 0 && h.page('FDH.visiting') === false && h.toastList.some(t => t.includes('برنامه‌ی کالیبراسیون 0201 در حال اجراست')));
  for (const [flag, setv, unsetv] of [['autoRunning', 'autoRunning = true', 'autoRunning = false'], ['stepBusy', 'stepBusy = Promise.resolve()', 'stepBusy = null'], ['handStep', 'handStep = Promise.resolve()', 'handStep = null']]) {
    h.page(setv);
    const n3 = h.requests.length;
    const r9 = await h.run(h.page('fdhVisit()'));
    h.page(unsetv);
    report(`while the job runner moves the camera (${flag}) «برو ببین» does not start: a sentence, nothing sent`, r9 === false && h.posts(n3).length === 0 && h.text('fdhOut').includes('تست مسیر') && h.text('fdhOut').includes('هیچ فرمانی فرستاده نشد'), h.text('fdhOut'));
  }
  // ---- two visits at once: the second is refused while the first waits
  W.script = [{ moving: true }];
  const n4 = h.requests.length;
  const first = h.page('fdhVisit()');
  await h.settle();
  const secondRes = await h.run(h.page('fdhVisit()'));
  report('a second «برو ببین» while the first still waits is refused, and only one visit is sent', secondRes === false && visitReqs(n4).length === 1 && h.text('fdhOut').includes('هنوز تمام نشده است'), `${visitReqs(n4).length}`);
  h.page('abortServerFetches()');
  await h.until(first, 150, 5000);
  report('no page error in the visits', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}

// ============================== 7b. a visit pending holds ▼ back, and only ▼ ==============================
{
  const h = await visitPage();
  const W = h.world;
  const press = async id => { const b = h.buttons().find(x => x.id === id); const n = h.requests.length; await h.page(b.onclick); await h.settle(); return h.posts(n).map(h.sig); };
  // The Z step is 1 mm, nozzle 1. During the wait of a visit:
  W.script = [{ moving: false }];
  const p = h.page('fdhVisit()');
  await h.settle();
  await h.advance(150);
  const pending = h.page('FDH.visiting');
  const down = await press('fdhZDownBtn');
  const out = h.text('fdhOut');
  const up = await press('fdhZUpBtn');
  const top = await press('fdhZTopBtn');
  report('while a visit is pending ▼ sends nothing, says why (the visit is not over, the gantry may be moving or about to) and raises a toast; ▲ and ▲▲ still go',
    pending === true && down.length === 0 && out.includes('«برو ببین» هنوز تمام نشده است') && out.includes('هیچ فرمانی فرستاده نشد') && h.toastList.some(t => t.includes('«برو ببین» هنوز تمام نشده است'))
    && JSON.stringify(up) === JSON.stringify(['POST /api/head/z?nozzle=1&mm=-1']) && JSON.stringify(top) === JSON.stringify(['POST /api/head/z-to?nozzle=1&mm=0']), JSON.stringify({ pending, down, up, top }));
  // The wait ends (30 s of idle at the old counters): ▼ goes again.
  const run = await h.until(p, 500, 60000);
  const after = await press('fdhZDownBtn');
  report('... when the wait is over ▼ goes again', run.finished && h.page('FDH.visiting') === false && JSON.stringify(after) === JSON.stringify(['POST /api/head/z?nozzle=1&mm=1']), JSON.stringify(after));
  // During the request's own flight (the POST of the visit unanswered): pending already.
  W.script = [{ moving: true }];
  h.rules.push({ match: r => r.path === '/api/feeder/visit', reply: () => ({ hold: true, body: Object.assign(clone(W.view), { success: true, message: 'x' }) }), once: true });
  const p2 = h.page('fdhVisit()');
  await h.settle();
  const flight = [h.page('FDH.visiting'), h.page('FDH.busy'), await press('fdhZDownBtn')];
  report('while the visit\'s request is still unanswered the visit is already pending, and ▼ sends nothing', flight[0] === true && flight[1] === true && flight[2].length === 0, JSON.stringify(flight));
  h.release();
  h.page('abortServerFetches()');
  await h.until(p2, 150, 5000);
  // The visit is refused (the server sent nothing): ▼ is not held back after it.
  h.rules.push({ match: r => r.path === '/api/feeder/visit', reply: () => h.refusal('Axes still moving - wait for the previous move to finish', ''), once: true });
  await h.until(h.page('fdhVisit()'), 150, 3000);
  report('after a refused visit nothing is pending and ▼ goes', h.page('FDH.visiting') === false && JSON.stringify(await press('fdhZDownBtn')) === JSON.stringify(['POST /api/head/z?nozzle=1&mm=1']));
  report('no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}

// ============================== 7c. a visit whose answer is lost or not understood: the gantry may be moving ==============================
{
  const h = await visitPage();
  const W = h.world;
  const press = async id => { const b = h.buttons().find(x => x.id === id); const n = h.requests.length; await h.page(b.onclick); await h.settle(); return h.posts(n).map(h.sig); };
  const polls = from => h.requests.slice(from).filter(r => r.path === '/api/status').length;
  for (const [what, reply, firstText] of [
    ['a request whose answer never came (the network, the browser)', () => ({ throws: true }), 'جواب سرور به «برو ببین» نیامد'],
    ['an answer that is not JSON', () => ({ garbage: true, body: null }), 'جواب سرور به «برو ببین» خوانده نشد'],
    ['an answer of another kind (a machine state with no error)', () => ({ body: baseStatus() }), 'جواب سرور به «برو ببین» خوانده نشد'],
  ]) {
    W.status.x = 100.5; W.status.y = 50.25; W.status.moving = false;
    // The gantry did move (the request had reached the server): idle with the old counters, moving, then idle on the point.
    W.script = [{ moving: false }, { moving: true, x: 105, y: 55 }, { moving: false, x: VISIT_TX, y: VISIT_TY }];
    h.rules.push({ match: r => r.path === '/api/feeder/visit', reply, once: true });
    const n = h.requests.length;
    const p = h.page('fdhVisit()');
    await h.settle();
    const sentence = h.text('fdhOut');
    const sentenceClass = h.cls('fdhOut');
    const pending = [h.page('FDH.visiting'), h.page('pageMotionCodes()').includes('fdhVisit')];
    const down = await press('fdhZDownBtn');
    report(`${what}: the card says the move may have been sent and the gantry may be moving, to watch it and press STOP or the E-stop if it must not; it does not speak of files`,
      sentence.includes(firstText) && sentence.includes('معلوم نیست فرمان حرکت فرستاده شده یا نه') && sentence.includes('ممکن است گانتری در حال حرکت باشد') && sentence.includes('STOP یا E-Stop') && !sentence.includes('فایل') && sentenceClass.includes('fdh-bad'), sentence + ' | class ' + sentenceClass);
    report('... it stays pending and registered as a motion routine, ▼ sends nothing, and the card reads the files once', pending[0] === true && pending[1] === true && down.length === 0 && h.cycleReqs(n).filter(r => r.method === 'GET').length === 1, JSON.stringify({ pending, down }));
    const run = await h.until(p, 150, 60000);
    const end = h.text('fdhOut');
    report('... it waits for the gantry as for any visit (polls the status) and, on idle at the point, says so with the doubt in front and as a warning, not a success',
      run.finished && polls(n) === 3 && end.startsWith('جواب سرور به «برو ببین» نیامد یا خوانده نشد، پس معلوم نیست فرمان فرستاده شده بود.') && end.includes('وضعیت می‌گوید گانتری ایستاده') && h.cls('fdhOut').includes('fdh-warn') && !h.cls('fdhOut').includes('fdh-ok') && h.page('FDH.visiting') === false, `${polls(n)} polls: ${end}`);
  }
  // A request that never reached the server: the gantry never moves. After the 30 s the card says what it last read and what to do.
  W.status.x = 100.5; W.status.y = 50.25; W.status.moving = false;
  W.script = [{ moving: false }];
  h.rules.push({ match: r => r.path === '/api/feeder/visit', reply: () => ({ throws: true }), once: true });
  const t0 = h.clock.now;
  const pn = h.page('fdhVisit()');
  const runn = await h.until(pn, 500, 60000);
  const outn = h.text('fdhOut');
  report('a lost request that never moved the gantry: after 30 s the card says the stop was not seen, what the last status read (idle, away from the point), and what to do', runn.finished && h.clock.now - t0 >= 30000 && outn.startsWith('جواب سرور به «برو ببین» نیامد یا خوانده نشد') && outn.includes('ایستاده اما دور از نقطه') && outn.includes('STOP یا E-Stop را بزنید') && h.page('FDH.visiting') === false, outn);
  report('... and ▼ goes once the wait is over', JSON.stringify(await press('fdhZDownBtn')) === JSON.stringify(['POST /api/head/z?nozzle=1&mm=1']));
  // STOP pressed while the request is in flight: the request is aborted (lost), and the wait ends at its first look, saying STOP.
  W.script = [{ moving: true }];
  h.rules.push({ match: r => r.path === '/api/feeder/visit', reply: () => ({ hold: true, body: W.view }), once: true });
  const ps = h.page('fdhVisit()');
  await h.settle();
  h.page('abortServerFetches()');
  const runs = await h.until(ps, 150, 5000);
  report('STOP pressed while the visit\'s request is in flight: the wait ends at once, saying STOP, and nothing stays pending', runs.finished && runs.ms < 5000 && h.text('fdhOut').includes('STOP یا Disarm زده شد') && h.page('FDH.visiting') === false, `${runs.ms} ms: ${h.text('fdhOut')}`);
  report('no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}

// ============================== 7d. a record made under another datum is asked about before the gantry is sent ==============================
const NOW_ID = 'sh-0000000001', NEXT_ID = 'sh-0000000002';
{
  const h = await visitPage(hh => {
    const fd = hh.world.view.feeders.feeders;
    fd['4'] = taughtRec(VISIT_TX, VISIT_TY, { datum_id: 'D0', datum_source: 'corner_manual' });
    fd['5'] = taughtRec(VISIT_TX, VISIT_TY, { datum_id: 'D0', datum_source: 'switch_home' });   // legacy random id, from the home switches: «unsigned», the same frame (P1)
    fd['6'] = taughtRec(VISIT_TX, VISIT_TY, { datum_id: NOW_ID, datum_source: 'switch_home' });
    fd['7'] = taughtRec(VISIT_TX, VISIT_TY, { datum_id: '', datum_source: '' });
  });
  const W = h.world;
  W.status.datum_id = NOW_ID;   // the stand-in server's own status (the visit reads it) carries the same frame as the page's
  const visits = from => h.posts(from).filter(r => r.path === '/api/feeder/visit').length;
  const go = async n => { await h.click('انتخاب', { host: 'fdhFeederList', onclick: `fdhSelect(${n})` }); W.script = [{ moving: false, x: VISIT_TX, y: VISIT_TY }]; const c0 = h.confirms.length; const n0 = h.requests.length; await h.until(h.page('fdhVisit()'), 150, 5000); return { asked: h.confirms.slice(c0), sent: visits(n0) }; };
  // The status in force: a home-switch datum with a stable id (P1: «sh-» and ten hex digits).
  h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { datum_id: NOW_ID, datum_source: 'switch_home', datum_set: true })) + ')');
  h.confirmAnswers.push(false);
  let r = await go(4);
  report('a feeder taught under D0 (by hand, in the corner) while the home-switch frame is in force: the card asks first, names both datums and their sources and says to keep a hand on the E-stop; declined, nothing is sent and nothing is pending',
    r.asked.length === 1 && r.sent === 0 && r.asked[0].includes('«D0»') && r.asked[0].includes('«' + NOW_ID + '»') && r.asked[0].includes('گوشهٔ دستی') && r.asked[0].includes('Home روی سنسورها') && r.asked[0].includes('دست روی E-Stop') && h.page('FDH.visiting') === false && h.text('fdhOut') === '«برو ببین» فرستاده نشد.', JSON.stringify(r) + ' / ' + h.text('fdhOut'));
  h.confirmAnswers.push(true);
  r = await go(4);
  report('... accepted, the visit is sent', r.asked.length === 1 && r.sent === 1);
  r = await go(5);
  report('a feeder taught under another datum id that also came from the home switches (the same physical frame) is not asked about', r.asked.length === 0 && r.sent === 1, JSON.stringify(r));
  r = await go(6);
  report('a feeder taught under the datum in force is not asked about', r.asked.length === 0 && r.sent === 1, JSON.stringify(r));
  h.confirmAnswers.push(false);
  r = await go(7);
  report('a record that names no datum is asked about (it cannot be said to be in this frame)', r.asked.length === 1 && r.sent === 0 && r.asked[0].includes('نامعلوم'), JSON.stringify(r));
  // No datum in force (the server keeps the old id and says datum_set false): it refuses the move itself, so nothing is asked.
  h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { datum_id: NOW_ID, datum_source: 'switch_home', datum_set: false })) + ')');
  r = await go(4);
  report('with no datum in force (datum_set false) the card does not ask: the server refuses the move', r.asked.length === 0 && r.sent === 1, JSON.stringify(r));
  // The live datum, not the view: a Reset while the tab stays open (a new datum id in the status) changes the chips with no read.
  h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { datum_id: NOW_ID, datum_source: 'switch_home', datum_set: true })) + ')');
  await h.click('خواندن دوباره از سرور');
  const chipsBefore = h.markup('fdhFeederList');
  const n0 = h.requests.length;
  h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { datum_id: NEXT_ID, datum_source: 'switch_home', datum_set: true })) + ')');
  await h.settle();
  const row = n => (new RegExp(`<tr class="[^"]*"><td>F<span class="num">${n}</span>[\\s\\S]*?</tr>`).exec(h.markup('fdhFeederList')) || [''])[0];
  report('a new datum in the status (a Reset with the tab open) moves the chips at once, with no request: feeder 6 (taught under the old frame) is now «taught under another datum»; it was not before',
    !/با مرجع دیگری ثبت شده/.test((new RegExp(`<tr class="[^"]*"><td>F<span class="num">6</span>[\\s\\S]*?</tr>`).exec(chipsBefore) || [''])[0]) && row(6).includes('با مرجع دیگری ثبت شده') && h.cycleReqs(n0).length === 0, row(6));
  report('... and the summary tile shows the datum in force', h.markup('fdhSummary').includes(NEXT_ID));
  report('no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}

// ============================== 7e. number boxes: a typo is never taken for an empty box ==============================
{
  const h = await fresh();
  const W = h.world;
  W.view.feeders.feeders['3'] = taughtRec(10, 20);
  await h.open();
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(3)' });
  const allHtml = ['fdhFeederList', 'fdhDetail', 'fdhBoard', 'fdhTips', 'fdhPackages', 'fdhReject', 'fdhZTiming', 'fdhSettings'].map(id => h.markup(id)).join('\n') + cardHtml;
  const inputs = [...allHtml.matchAll(/<input\b([^>]*)>/g)].map(m => m[1]);
  const numeric = inputs.filter(a => /class="fi num"/.test(a));
  report('the card draws no number box of the browser (type="number"): every numeric field is a text box with the decimal keypad, so what was typed reaches fdhParse', inputs.length > 10 && numeric.length >= 12 && !inputs.some(a => /type="number"/.test(a)) && numeric.every(a => /type="text"/.test(a) && /inputmode="(decimal|numeric)"/.test(a) && /dir="ltr"/.test(a)), `${numeric.length} numeric of ${inputs.length}: ` + inputs.filter(a => /type="number"/.test(a)).join(' | '));
  // The stand-in models the browser's number box: text it cannot read gives value '' and validity.badInput. Pin that model first.
  h.plant('probe', '5,5', 'number');
  report('(setup) the stand-in number box gives \'\' and badInput for «5,5» and for Persian digits, and the number for «5.5»', h.el('probe').value === '' && h.el('probe').validity.badInput === true
    && (h.plant('probe', '۵٫۵', 'number'), h.el('probe').value === '' && h.el('probe').validity.badInput === true) && (h.plant('probe', '5.5', 'number'), h.el('probe').value === '5.5' && h.el('probe').validity.badInput === false));
  // The finding's trace: a bad entry in the angle field and the kind changed in the same form. The card must refuse, not save the kind alone.
  for (const bad of ['۵٫۵', '5,5', '5..5', 'abc']) {
    h.type('fdhFAngle', bad);
    h.type('fdhFKind', 'pneumatic');
    const n = h.requests.length;
    await h.click('ذخیرهٔ تنظیم‌های فیدر');
    const refused = h.posts(n).length === 0 && h.cls('fdhOut').includes('fdh-warn') && h.text('fdhOut').includes('زاویهٔ جیب') && h.text('fdhOut').includes('هیچ فرمانی فرستاده نشد');
    // «۵٫۵» is a number: fdhParse reads Persian digits and «٫», so it is sent as 5.5 together with the kind.
    if (bad === '۵٫۵') report('a Persian «۵٫۵» in the angle field with the kind changed is read (5.5) and sent with the kind', h.posts(n).length === 1 && h.posts(n)[0].search === '?id=3&angle=5.5&kind=pneumatic', h.posts(n).map(h.sig).join(','));
    else report(`«${bad}» in the angle field with the kind changed in the same form: nothing is sent, and the sentence names the field`, refused, h.text('fdhOut'));
    h.type('fdhFKind', 'unknown');
    h.type('fdhFAngle', '0');
    await h.click('خواندن دوباره از سرور');
  }
  // The second door: a number box (type="number") that the browser reports unreadable (validity.badInput) is a refusal, not an empty field.
  h.plant('fdhSHover', '5,5', 'number');
  const n = h.requests.length;
  h.type('fdhSDwellPick', '30');
  await h.click('ذخیرهٔ ارتفاع‌ها و مکث‌ها');
  report('a box the browser itself reports unreadable (type="number" with «5,5») refuses the save with a sentence, and the dwell typed beside it is not sent alone', h.posts(n).length === 0 && h.text('fdhOut').includes('ارتفاع شناور') && h.text('fdhOut').includes('مرورگر آن را نمی‌خواند'), h.text('fdhOut'));
  // The other number fields refuse a blank and a typo with a sentence (package, drop depth, Z timing): unchanged.
  h.plant('fdhSHover', '5', 'text');
  report('no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}

// ============================== 7f. one request at a time, and a late older read does not replace a newer view ==============================
{
  const h = await fresh();
  const W = h.world;
  W.view.feeders.feeders['3'] = taughtRec(10, 20);
  await h.open();
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(3)' });
  // A write is not started while a read is in flight.
  h.rules.push({ match: r => r.path === '/api/cycle/data', reply: () => ({ hold: true, body: W.view }), once: true });
  const reading = h.page('fdhLoad(true)');
  await h.settle();
  const n0 = h.requests.length;
  await h.click('ثبت جای فیدر', { noWait: true });
  report('a write is refused (nothing sent, «wait») while a read of the card is in flight', h.posts(n0).length === 0 && h.text('fdhOut').includes('هنوز جواب نگرفته است') && h.page('FDH.loading !== null'), h.text('fdhOut'));
  h.release();
  await reading; await h.settle();
  // The reload button is refused while a write is in flight.
  h.confirmAnswers.push(true);
  h.rules.push({ match: r => r.path === '/api/feeder/teach', reply: () => ({ hold: true, body: Object.assign(clone(W.view), { success: true, message: 'x' }) }), once: true });
  const writing = h.page('fdhTeach()');
  await h.settle();
  const n1 = h.requests.length;
  await h.click('خواندن دوباره از سرور');
  report('the reload button sends nothing while a write is in flight, and says to wait', h.requests.slice(n1).filter(r => r.method === 'GET').length === 0 && h.text('fdhOut').includes('هنوز جواب نگرفته است'));
  h.release();
  await writing; await h.settle();
  // An older read (held) overtaken by a write: when it answers it does not replace the write's view.
  const old = clone(W.view);
  old.cycle.reject = { x_mm: 1, y_mm: 2, drop_depth_mm: null, datum_id: 'D1', datum_source: 'switch_home', at: '2026-10-21T00:00:00.0000000Z' };
  h.rules.push({ match: r => r.path === '/api/cycle/data', reply: () => ({ hold: true, body: old }), once: true });
  const slow = h.page('fdhReload()');
  await h.settle();
  // (a write cannot start while the read is in flight; the way a read comes to be older than a view is the reload button\'s newer read, and a view
  // installed by the write that came before it - here the forced read is issued, a second forced read overtakes it)
  const fast = h.page('fdhLoad(true)');
  await fast; await h.settle();
  h.release();
  await slow; await h.settle();
  report('a read overtaken by a newer one does not replace it', h.page('FDH.view.cycle.reject') === null, h.page('JSON.stringify(FDH.view.cycle.reject)'));
  // A write\'s answer advances the sequence, so a read already in flight is dropped (its answer is older than the write\'s).
  const seq0 = h.page('FDH.seq');
  h.confirmAnswers.push(true);
  await h.click('ثبت جای فیدر');
  report('a write\'s answer advances the read sequence (FDH.seq), so a read issued before it can no longer replace its view', h.page('FDH.seq') > seq0, `${seq0} -> ${h.page('FDH.seq')}`);
  report('no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}

// ============================== 7g. the Z step chips, the Z timing question, the motion routines\' comments ==============================
{
  const h = await fresh();
  await h.open();
  const a = h.chips('#fdhZChips [data-v]'), b = h.chips('#zStepChips [data-v]');
  report('when the tab opens the page\'s Z step (1 mm) is marked on the card\'s chips and on the Heads tab\'s, and nothing else is',
    a.length === 3 && a.find(c => c.dataset.v === '1').pressed === 'true' && a.filter(c => c.pressed === 'true').length === 1 && b.find(c => c.dataset.v === '1').pressed === 'true' && b.filter(c => c.pressed === 'true').length === 1, a.map(c => c.dataset.v + ':' + c.pressed).join(' '));
  report('... the markup itself has the 1 mm chip pressed before any script has run', /id="fdhZChips"[\s\S]*?data-v="1" aria-pressed="true"[\s\S]*?data-v="0.1" aria-pressed="false"[\s\S]*?data-v="0.05" aria-pressed="false"/.test(cardHtml));
  h.page('setZStep(0.5)');
  await h.open();
  report('a Z step the card does not offer (0.5, set on the Heads tab) leaves none of the card\'s chips marked, and the Heads tab\'s 0.5 marked', h.chips('#fdhZChips [data-v]').every(c => c.pressed === 'false') && h.chips('#zStepChips [data-v]').find(c => c.dataset.v === '0.5').pressed === 'true');
  h.page('setZStep(1)');
  // The Z timing confirm: the figures in use beside the new ones, and a lower figure called out.
  await h.open();
  const ask = async (base, per) => { h.type('fdhZBase', base); h.type('fdhZPer', per); h.confirmAnswers.push(false); const c0 = h.confirms.length; await h.click('ثبت عددهای اندازه‌گیری‌شده'); return h.confirms.slice(c0)[0] || ''; };
  let q = await ask('320', '110');
  report('the Z timing question shows the figures in use (300 ms and 100 ms/mm, assumed) beside the new ones; higher figures carry no ⚠ line',
    q.includes('الان در حال استفاده: ۳۰۰ ms ثابت و ۱۰۰ ms برای هر میلی‌متر (فرضی، اندازه‌گیری نشده)') && q.includes('۳۲۰ ms ثابت و ۱۱۰ ms برای هر میلی‌متر') && !q.includes('⚠'), q);
  q = await ask('300', '10');
  report('ten typed for a hundred (a lower ms per mm) is called out: nozzles count as up sooner and the gantry-travel and Z-down gates open sooner; cancel if it is a slip',
    q.includes('⚠') && q.includes('کمتر از عدد در حال استفاده') && q.includes('زودتر داده می‌شود') && q.includes('لغو کنید'), q);
  q = await ask('100', '100');
  report('a lower fixed time alone is called out too', q.includes('⚠'), q);
  h.world.view.z_timing_in_use = { base_ms: 300, ms_per_mm: 100, source: 'measured' };
  await h.click('خواندن دوباره از سرور');
  q = await ask('300', '100');
  report('equal figures are not called lower; a measured source in use is named', !q.includes('⚠') && q.includes('اندازه‌گیری‌شده'), q);
  // The page's waitUntilStopped is shared with the 0201 card and the runner: called as they call it (no third argument) it still ends on
  // the first status that says the gantry is not moving, and it ends on a STOP and on a disarm as before.
  h.document.hidden = true;
  h.world.script = [{ moving: true }, { moving: false, x: 1, y: 2 }, { moving: true }];
  const nw = h.requests.length;
  const wres = await h.run(h.page('waitUntilStopped(5000)'), 5000);
  report('waitUntilStopped(timeout) without options is unchanged: it answers with the first status that says not moving (the second poll here)',
    !!wres && wres.moving === false && wres.x === 1 && h.requests.slice(nw).filter(r => r.path === '/api/status').length === 2, JSON.stringify(wres));
  h.world.script = [{ moving: true }];
  const wst = h.page('waitUntilStopped(5000)');
  await h.settle(); await h.advance(300);
  h.page('abortServerFetches()');
  report('... and a STOP ends it with null', (await h.run(wst, 5000)) === null);
  h.world.script = [{ moving: true, armed: false }];
  h.world.status.armed = true;
  report('... and a status of a machine no longer armed ends it with null', (await h.run(h.page('waitUntilStopped(5000)'), 5000)) === null);
  h.world.status.armed = true; h.world.script = null;
  // The comment blocks of the controls that move the machine restate the residuals (they were once only at the head of the block).
  const blockBefore = name => { const i = fdh.indexOf(name); const j = fdh.lastIndexOf('\n\n', i); const seg = fdh.slice(j < 0 ? 0 : j, i); return flat(seg.split('\n').filter(l => l.trim().startsWith('//')).join('\n')); };
  for (const fn of ['async function fdhJog(', 'async function fdhZTop(', 'async function fdhVisit()']) {
    const c = blockBefore(fn);
    report(`the comment block directly above ${fn.replace('async function ', '')} restates every standing residual (single-channel E-stop that needs a person, EDM, guard interlock, travel limit, racking, boards acknowledge nothing, 106r)`,
      RESIDUALS_EN.every(re => re.test(c)) && /needs a person/.test(c), RESIDUALS_EN.filter(re => !re.test(c)).join(' ') + ' | ' + c.slice(0, 80));
  }
  report('no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}

// ============================== 7h. H1 (2026-11-12): one rule for «taught», the refusal that names the missing half, the warning on a teach under a datum that cannot recur ==============================
// The rule is the server's (Test-FeederTaught): x_mm AND y_mm both finite numbers. Half a position is not a position: the card says so before it asks, the server refuses it by name, and the card
// shows which half is missing. A teach under a mark or a hand-pushed corner (a datum no Reset reproduces) is WARNED about - in the question the teach already asks, and in the status after it - and never refused.
const taughtFix = JSON.parse(readFileSync(join(here, 'fixtures', 'feeder_taught_cases.json'), 'utf8').replace(/^﻿/, ''));
const hasMissing = t => /ندارد؛ نصف یک موقعیت هرگز به کار نمی‌رود/.test(t);
{
  const h = await fresh();
  // (a) the rule on the shared table, and the frame predicate on the shared table: the server's twins are run against the same file (scripts/test_cycle_data.ps1)
  const bad = [];
  for (const c of taughtFix.cases) {
    const m = h.page(`fdhTaughtMissing(${JSON.stringify(c.rec)})`);
    const t = h.page(`fdhTaught(${JSON.stringify(c.rec)})`);
    if (m !== c.missing || t !== (c.missing === '')) bad.push(`${c.name} (got '${m}')`);
  }
  report('the page\'s rule gives the shared table\'s answer for every record (' + taughtFix.cases.length + ')' + (bad.length ? ': ' + bad.join(' | ') : ''), taughtFix.version === 1 && taughtFix.cases.length >= 20 && bad.length === 0);
  report('the table has taught, missing X, missing Y and neither', uniq(taughtFix.cases.map(c => c.missing)).join(',') === ',both,x,y');
  const badF = taughtFix.frame_cases.filter(c => h.page(`fdhTeachFrameStable(${JSON.stringify(c.datum_source)}, ${JSON.stringify(c.datum_id)})`) !== c.stable).map(c => c.why);
  report('the page\'s frame predicate gives the shared table\'s answer for every datum (' + taughtFix.frame_cases.length + ')' + (badF.length ? ': ' + badF.join(' | ') : ''), taughtFix.frame_cases.length >= 8 && badF.length === 0);
  report('fdhTaughtMissing(undefined) and (a non-object) say «both»: no record is not a position', h.page('fdhTaughtMissing(undefined)') === 'both' && h.page('fdhTaughtMissing("x")') === 'both' && h.page('fdhTaught(null)') === false);
  // The rule is the one place: nothing else of the page tests a record's x_mm or y_mm for being a number by hand.
  const strippedCode = code.split('\n').map(l => l.replace(/\/\/.*$/, '')).join('\n');
  const handTests = [...strippedCode.matchAll(/fdhNum\(\s*[A-Za-z_.]*\b[xy]_mm\s*\)\s*(?:!==|===)\s*null/g)].map(m => m[0]);
  report('no other line of the page tests a feeder record\'s x_mm / y_mm against null by hand (the rule is fdhTaughtMissing, once)', handTests.length === 0 && (strippedCode.match(/function fdhTaughtMissing\(/g) || []).length === 1, handTests.join(' | '));
  const ruleAt = code.indexOf('function fdhTaughtMissing(');
  const ruleHead = code.slice(Math.max(0, ruleAt - 2300), ruleAt);
  report('the rule\'s comment says it is the server\'s twin, that xy_source is not part of it, that half a position is refused at use and never on load, and restates the residuals',
    /Test-FeederTaught/.test(ruleHead) && /xy_source is not/.test(ruleHead) && /refused AT USE/.test(ruleHead) && /never refused on load/.test(ruleHead) && /single-channel/.test(ruleHead) && /EDM/.test(ruleHead) && /racking/.test(ruleHead) && /Not a safety function/.test(ruleHead));
  report('the Persian sentences name the missing half: Y missing says «فقط X دارد و Y ندارد», X missing says «فقط Y دارد و X ندارد», both says the place is not recorded yet, and none says undefined',
    hasMissing(h.page('fdhNotTaughtFa("y", 7)')) && h.page('fdhNotTaughtFa("y", 7)').includes('فقط X دارد و Y ندارد') && h.page('fdhNotTaughtFa("y", 7)').includes('فیدر ۷')
    && h.page('fdhNotTaughtFa("x", null)').includes('فقط Y دارد و X ندارد') && h.page('fdhNotTaughtFa("x", null)').includes('این فیدر') && h.page('fdhNotTaughtFa("both", 7)').includes('هنوز ثبت نشده')
    && !hasMissing(h.page('fdhNotTaughtFa("both", 7)')) && ['x', 'y', 'both'].every(m => !/undefined|NaN|\[object/.test(h.page(`fdhNotTaughtFa(${JSON.stringify(m)}, 3)`))));
  h.off();
}
{
  // (b) the card's visit: a feeder that is not taught is said before the server is asked, with the half that is missing; nothing is sent
  const h = await fresh();
  const W = h.world;
  W.view.feeders.feeders['7'] = rec({ x_mm: 120.5, y_mm: null, xy_source: 'taught_topcam', datum_id: 'D1', datum_source: 'switch_home' });
  W.view.feeders.feeders['8'] = rec({ x_mm: null, y_mm: 44.25, xy_source: 'taught_topcam', datum_id: 'D1', datum_source: 'switch_home' });
  W.view.feeders.feeders['9'] = taughtRec(VISIT_TX, VISIT_TY);
  await h.open();
  h.document.hidden = true;
  const visitsSince = n0 => h.posts(n0).filter(r => r.path === '/api/feeder/visit').length;
  const CASES = [[7, 'فقط X دارد و Y ندارد'], [8, 'فقط Y دارد و X ندارد'], [4, 'هنوز ثبت نشده']];
  for (const [n, want] of CASES) {
    h.page(`fdhSelect(${n})`);   // feeder 4 has no record, so it is not in the list: the page's own selection is used
    const n0 = h.requests.length, t0 = h.toastList.length;
    const res = await h.run(h.page('fdhVisit()'));
    report(`«برو ببین» on feeder ${n} (${want.startsWith('هنوز') ? 'no record' : 'half a position'}) says «${want}» and that nothing was sent, as an error, with a toast; no request of any kind reaches the server and nothing is pending`,
      res === false && h.text('fdhOut').includes(want) && h.text('fdhOut').includes('هیچ فرمانی فرستاده نشد') && h.cls('fdhOut').includes('fdh-bad') && h.toastList.length === t0 + 1 && h.requests.slice(n0).filter(r => r.origin === 'localhost:8080' && r.method === 'POST').length === 0
        && visitsSince(n0) === 0 && h.page('FDH.visiting') === false && h.page('pageMotionCodes()').length === 0, h.text('fdhOut'));
  }
  // The control: a feeder with both numbers is visited (so the refusals above were the rule and nothing else), and a record under another datum is still asked about.
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(9)' });
  W.script = [{ moving: false, x: VISIT_TX, y: VISIT_TY }];
  const n1 = h.requests.length;
  await h.until(h.page('fdhVisit()'), 150, 5000);
  report('the control: feeder 9 (both numbers) is visited as before: one POST /api/feeder/visit', visitsSince(n1) === 1);
  // (c) the detail panel names the half that is missing, and the list shows neither number for a half record
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(7)' });
  const d7 = h.markup('fdhDetail');
  report('the detail of a feeder with only an X says so under «ثبت نشده», with the numbers that are in the file, and its chip says «جایش ثبت نشده»',
    d7.includes('ثبت نشده') && d7.includes('فقط X دارد و Y ندارد') && d7.includes('در فایل: X ۱۲۰٫۵') && d7.includes('Y نامعلوم') && d7.includes('جایش ثبت نشده') && !d7.includes('جایش ثبت شده'), d7.slice(0, 400));
  const row7 = (new RegExp('<tr class="[^"]*"><td>F<span class="num">7</span>[\\s\\S]*?</tr>').exec(h.markup('fdhFeederList')) || [''])[0];
  report('... and the list row shows neither number (a position is both or nothing)', row7.includes('جایش ثبت نشده') && !row7.includes('۱۲۰٫۵'), row7);
  report('no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}
{
  // (d) a refusal from the server: the half that is missing in Persian, the server's English under it; 'both' is the sentence the code always had; another code is untouched
  const h = await fresh();
  const W = h.world;
  W.view.feeders.feeders['5'] = taughtRec(10, 20);
  await h.open();
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(5)' });
  const EN = {
    y: 'Cycle data refused: feeder 5 has a taught X but no taught Y, so it is not taught (half a position is never used) - teach it again, so that the nozzle can be checked over its pocket. Nothing was written.',
    x: 'Cycle data refused: feeder 5 has a taught Y but no taught X, so it is not taught (half a position is never used) - teach it again, so that the nozzle can be checked over its pocket. Nothing was written.',
    both: 'Cycle data refused: feeder 5 has no taught position yet - teach it first, so that the nozzle can be checked over its pocket. Nothing was written.',
  };
  for (const missing of ['y', 'x', 'both']) {
    h.rules.length = 0;
    h.rules.push({ match: r => r.path === '/api/feeder/depth', reply: () => { const o = h.refusal(EN[missing], 'feeder_not_taught'); o.body.missing = missing; return o; } });
    const n0 = h.requests.length;
    await h.click('ثبت عمق برداشت');
    const t = h.text('fdhOut');
    const first = t.split('\n(')[0];
    const ok = t.endsWith('(' + EN[missing] + ')') && h.cls('fdhOut').includes('fdh-bad')
      && (missing === 'both' ? first === h.page('REFUSAL_CODE_FA.feeder_not_taught') : (hasMissing(first) && first.includes(missing === 'y' ? 'فقط X دارد و Y ندارد' : 'فقط Y دارد و X ندارد')));
    report(`the server's feeder_not_taught with missing «${missing}» is shown ${missing === 'both' ? 'with the code\'s own sentence' : 'as the half-position sentence'}, the server's English under it, and one POST was made`, ok && h.posts(n0).length === 1, t.slice(0, 200));
  }
  // translateRefusal's third argument: only feeder_not_taught reads it
  report('translateRefusal reads `missing` only for feeder_not_taught: another code with the same field, a missing «both», no extra and a non-object extra give the old sentences',
    h.page(`translateRefusal('E', 'feeder_id', { missing: 'y' })`) === h.page(`translateRefusal('E', 'feeder_id')`) && h.page(`translateRefusal('E', 'feeder_not_taught', { missing: 'both' })`) === h.page(`translateRefusal('E', 'feeder_not_taught')`)
    && h.page(`translateRefusal('E', 'feeder_not_taught', null)`) === h.page(`translateRefusal('E', 'feeder_not_taught')`) && h.page(`translateRefusal('E', 'feeder_not_taught', 'y')`) === h.page(`translateRefusal('E', 'feeder_not_taught')`)
    && h.page(`translateRefusal('E', 'feeder_not_taught', { missing: 'z' })`) === h.page(`translateRefusal('E', 'feeder_not_taught')`));
  // The half-position sentence says «هیچ حرکتی انجام نشد» like the code's own sentence does (the five sites that pass it are visit, depth, check and two tip moves: none moved anything when refused)
  const halfY = h.page(`translateRefusal('E-y', 'feeder_not_taught', { missing: 'y' })`), halfX = h.page(`translateRefusal('E-x', 'feeder_not_taught', { missing: 'x' })`);
  report('the half-position sentences end with «هیچ حرکتی انجام نشد.» and then the server\'s English in brackets, exactly once, for X and for Y; the «both» sentence is the code\'s own and says it too',
    halfY.endsWith(' هیچ حرکتی انجام نشد.\n(E-y)') && halfX.endsWith(' هیچ حرکتی انجام نشد.\n(E-x)') && (halfY.match(/هیچ حرکتی انجام نشد/g) || []).length === 1 && (halfX.match(/هیچ حرکتی انجام نشد/g) || []).length === 1
    && h.page(`translateRefusal('E', 'feeder_not_taught')`).includes('هیچ حرکتی انجام نشد'), halfY + ' || ' + halfX);
  report('the History-copy refusal still wins over the code (the order B18 of scripts/test_history_page.mjs pins)', h.page(`translateRefusal('History copy failed: x', 'feeder_not_taught', { missing: 'y' })`).startsWith(h.page('REFUSAL_CODE_FA.history_copy_failed')));
  // The five sites that can receive the refusal pass the whole answer: the card's call (fdhCall), the reference check, the tip preview (card and move) and the move of a nozzle's tip to a feeder.
  const passed = (strippedCode0 => [...strippedCode0.matchAll(/translateRefusal\(\s*([a-z]+)\.error,\s*\1\.code,\s*\1\)/g)].map(m => m[0]))(code.split('\n').map(l => l.replace(/\/\/.*$/, '')).join('\n'));
  report('exactly five call sites pass the whole answer to translateRefusal (fdhCall, the reference check, tpvAsk, the tip move\'s preview and its move)', passed.length === 5, JSON.stringify(passed));
  h.off();
}
{
  // (e) the teach under a datum that cannot recur: a line in the question the teach already asks, a warning in the status after it, never a refusal
  const MARK = { datum_id: 'd0000000001', datum_source: 'mark', datum_set: true };
  const HOME = { datum_id: 'sh-0123456789', datum_source: 'switch_home', datum_set: true };
  const status = (datum, switchHome) => 'updateUI(' + JSON.stringify(Object.assign(baseStatus(), datum, { switch_home_available: switchHome })) + ')';
  const setup = async (datum, switchHome, opts) => {
    const h = await fresh();
    const W = h.world;
    W.view.feeders.feeders['3'] = taughtRec(10, 20, { datum_id: datum.datum_id, datum_source: datum.datum_source });
    W.view.datum_id = datum.datum_id; W.view.datum_source = datum.datum_source;
    if (opts && opts.frame !== undefined) W.teachFrameStable = opts.frame;
    await h.open();
    h.document.hidden = true;
    h.page(status(datum, switchHome));
    return h;
  };
  const teaches = (h, n0) => h.posts(n0).filter(r => r.path === '/api/feeder/teach');
  const LINE = 'دوباره پیدا نمی‌شود';
  // the replace question carries the line when the datum is a mark and the home switches are available; declined, nothing is sent; accepted, it is saved
  let h = await setup(MARK, true, { frame: false });
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(3)' });
  h.confirmAnswers.push(false);
  let n0 = h.requests.length, c0 = h.confirms.length;
  await h.click('ثبت جای فیدر');
  report('a re-teach under a MARK datum with the home switches available asks the replace question with ONE added line: the datum is named, the next Reset is named, and the advice is to press Reset first; declined, nothing is sent',
    h.confirms.length === c0 + 1 && h.confirms[c0].includes('قبلاً ثبت شده') && h.confirms[c0].includes(LINE) && h.confirms[c0].includes('«علامت مرجع»') && h.confirms[c0].includes('بعد از ریست بعدی') && h.confirms[c0].includes('اول «⟲ ریست» را بزنید')
      && h.confirms[c0].includes('فقط هشدار است') && (h.confirms[c0].match(new RegExp(LINE, 'g')) || []).length === 1 && teaches(h, n0).length === 0, h.confirms[c0]);
  h.confirmAnswers.push(true);
  n0 = h.requests.length;
  await h.click('ثبت جای فیدر');
  report('... accepted, the teach is sent and saved (the line is a warning: no refusal, no new gate), and the status after it is a WARNING that names the datum, the next Reset, and says nothing was refused or shifted',
    teaches(h, n0).length === 1 && h.cls('fdhOut').includes('fdh-warn') && !h.cls('fdhOut').includes('fdh-ok') && h.text('fdhOut').startsWith('جای فیدر ۳ ثبت شد') && h.text('fdhOut').includes('هشدار: جای فیدر ۳ با مرجعی ثبت شد که دوباره پیدا نمی‌شود («علامت مرجع»، شناسه d0000000001)')
      && h.text('fdhOut').includes('بعد از ریست بعدی (از سنسورهای Home)') && h.text('fdhOut').includes('چیزی رد نشد و هیچ نقطه‌ای جابه‌جا نشد'), h.text('fdhOut'));
  h.off();
  // a first teach has no question of its own, so no question is added: the warning is in the status only
  h = await setup(MARK, true, { frame: false });
  h.page('fdhSelect(4)');   // no record: not in the list, so the page's own selection is used
  n0 = h.requests.length; c0 = h.confirms.length;
  await h.click('ثبت جای فیدر');
  report('a FIRST teach under a mark asks nothing new (no confirm is added where the card asked none), is sent, and the status carries the warning',
    h.confirms.length === c0 && teaches(h, n0).length === 1 && h.cls('fdhOut').includes('fdh-warn') && h.text('fdhOut').includes('هشدار: جای فیدر ۴'), h.text('fdhOut'));
  h.off();
  // the guide's question (the counter still on the predicted point) takes the line when the replace question is not asked
  h = await setup(MARK, true, { frame: false });
  h.page('fdhSelect(4)');   // no record: not in the list, so the page's own selection is used
  h.page('FBK.sent["4"] = { x: machineState.x, y: machineState.y }');
  n0 = h.requests.length; c0 = h.confirms.length;
  await h.click('ثبت جای فیدر');
  report('on the predicted point the guide\'s own question is asked, with the line added once; accepted, it is sent',
    h.confirms.length === c0 + 1 && h.confirms[c0].includes('پیش‌بینی') && h.confirms[c0].includes(LINE) && teaches(h, n0).length === 1, h.confirms[c0]);
  h.off();
  // both questions: the line goes in the first only
  h = await setup(MARK, true, { frame: false });
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(3)' });
  h.page('FBK.sent["3"] = { x: machineState.x, y: machineState.y }');
  c0 = h.confirms.length;
  await h.click('ثبت جای فیدر');
  report('when both questions are asked the line is in ONE of them (the replace question), not both',
    h.confirms.length === c0 + 2 && h.confirms[c0].includes(LINE) && !h.confirms[c0 + 1].includes(LINE) && h.confirms[c0 + 1].includes('پیش‌بینی'), JSON.stringify(h.confirms.slice(c0)));
  h.off();
  // a corner reference, and a home-switch datum with the home switches not available
  h = await setup({ datum_id: 'c0000000002', datum_source: 'corner_manual', datum_set: true }, true, { frame: false });
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(3)' });
  c0 = h.confirms.length;
  await h.click('ثبت جای فیدر');
  report('a hand-pushed corner is named as such in the line', h.confirms[c0].includes('«گوشهٔ دستی»') && h.confirms[c0].includes(LINE), h.confirms[c0]);
  h.off();
  h = await setup(MARK, false, { frame: false });
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(3)' });
  c0 = h.confirms.length; n0 = h.requests.length;
  await h.click('ثبت جای فیدر');
  report('with NO home-switch Reset available the question has no line (nothing to advise: a mark may be the only datum there is), the teach is sent, and the status still warns without advising a Reset',
    h.confirms.length === c0 + 1 && !h.confirms[c0].includes(LINE) && teaches(h, n0).length === 1 && h.cls('fdhOut').includes('fdh-warn') && !h.text('fdhOut').includes('اول «⟲ ریست» را بزنید') && h.text('fdhOut').includes('تا مرجع گانتری عوض نشود'), h.text('fdhOut'));
  h.off();
  // a datum that recurs: no line, no warning, the status is the plain «done»
  h = await setup(HOME, true, { frame: true });
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(3)' });
  c0 = h.confirms.length; n0 = h.requests.length;
  await h.click('ثبت جای فیدر');
  report('under a home-switch datum with a stable id the question has no line, the teach is sent, and the status is «done», not a warning',
    h.confirms.length === c0 + 1 && !h.confirms[c0].includes(LINE) && teaches(h, n0).length === 1 && h.cls('fdhOut').includes('fdh-ok') && !h.text('fdhOut').includes('هشدار'), h.text('fdhOut'));
  h.off();
  // an older server (no frame_stable in the answer) says nothing, and so does the card; only an explicit false warns
  h = await setup(MARK, true, {});
  h.page('fdhSelect(4)');   // no record: not in the list, so the page's own selection is used
  await h.click('ثبت جای فیدر');
  report('an answer with no frame_stable (a server from before H1) is not a warning: the status is «done»', h.cls('fdhOut').includes('fdh-ok') && !h.text('fdhOut').includes('هشدار'), h.text('fdhOut'));
  h.off();
  // GUIDED mode (the FBK guide): fbkAfterTeach says the status again with «فیدر بعدی» added. A warning the teach's answer asked for must survive that (it used to be repainted as done),
  // in both ways out of it: the next feeder is selected, and nothing is left to teach.
  h = await setup(MARK, true, { frame: false });
  h.page('FBK.guided = true');
  h.page('fdhSelect(4)');   // no record: not in the list, so the page's own selection is used
  n0 = h.requests.length;
  await h.click('ثبت جای فیدر');
  report('guided mode, a teach under a MARK datum: the status goes on to «فیدر بعدی» and STAYS a warning (fdh-warn, never fdh-ok), with the teach\'s own warning first and the level kept in FDH.outKind',
    teaches(h, n0).length === 1 && h.cls('fdhOut').includes('fdh-warn') && !h.cls('fdhOut').includes('fdh-ok') && h.text('fdhOut').startsWith('جای فیدر ۴ ثبت شد') && h.text('fdhOut').includes('هشدار: جای فیدر ۴') && h.text('fdhOut').includes('فیدر بعدی:') && h.page('FDH.outKind') === 'warn' && h.page('FDH.sel') !== 4, h.text('fdhOut'));
  h.off();
  h = await setup(HOME, true, { frame: true });
  h.page('FBK.guided = true');
  h.page('fdhSelect(4)');
  n0 = h.requests.length;
  await h.click('ثبت جای فیدر');
  report('the control: guided mode under a home-switch datum with a stable id says «فیدر بعدی» as done (fdh-ok), no warning',
    teaches(h, n0).length === 1 && h.cls('fdhOut').includes('fdh-ok') && !h.cls('fdhOut').includes('fdh-warn') && h.text('fdhOut').includes('فیدر بعدی:') && !h.text('fdhOut').includes('هشدار') && h.page('FDH.outKind') === 'ok', h.text('fdhOut'));
  h.off();
  // nothing left to teach: the guide's «done» is an ok line, unless the teach just warned; the guide is stood in for here (the model's own «done» is pinned by scripts/test_feeder_guide_page.mjs)
  const DONE = `fbkNext = () => ({ feeder: null, code: 'done', bank: null, text: 'همهٔ فیدرها با مرجع فعلی ثبت شده‌اند و پرتی نیست.' })`;
  h = await setup(MARK, true, { frame: false });
  h.page('FBK.guided = true');
  h.page(DONE);
  h.page('fdhSelect(4)');
  n0 = h.requests.length;
  await h.click('ثبت جای فیدر');
  report('guided mode, nothing left to teach, but the teach was under a MARK datum: the status is still a WARNING (the «done» line must not repaint it as ok), and both sentences are there',
    teaches(h, n0).length === 1 && h.cls('fdhOut').includes('fdh-warn') && !h.cls('fdhOut').includes('fdh-ok') && h.text('fdhOut').includes('هشدار: جای فیدر ۴') && h.text('fdhOut').includes('همهٔ فیدرها با مرجع فعلی ثبت شده‌اند'), h.text('fdhOut'));
  h.off();
  h = await setup(HOME, true, { frame: true });
  h.page('FBK.guided = true');
  h.page(DONE);
  h.page('fdhSelect(4)');
  n0 = h.requests.length;
  await h.click('ثبت جای فیدر');
  report('the control: the same «done» after a teach that recurs is ok (fdh-ok)', teaches(h, n0).length === 1 && h.cls('fdhOut').includes('fdh-ok') && !h.cls('fdhOut').includes('fdh-warn') && h.text('fdhOut').includes('همهٔ فیدرها با مرجع فعلی ثبت شده‌اند'), h.text('fdhOut'));
  h.off();
  // not guided, a teach that was not on the predicted point: the guide adds nothing, so the status is exactly what the teach said
  h = await setup(MARK, true, { frame: false });
  h.page('fdhSelect(4)');
  n0 = h.requests.length;
  await h.click('ثبت جای فیدر');
  report('not guided: the guide adds nothing to the status and the warning stands as the teach said it (no «فیدر بعدی»)', teaches(h, n0).length === 1 && h.cls('fdhOut').includes('fdh-warn') && !h.text('fdhOut').includes('فیدر بعدی'), h.text('fdhOut'));
  h.off();
  h = await fresh();
  // a home-switch datum whose id is the OLD random kind (a record from before the stable «sh-» id): taken as the same frame and shown unsigned (Get-DatumFrameVerdict, same_unsigned), so no
  // sentence may say it will be shown as stale after a Reset; what is wrong is the id, and one Reset gives a stable one
  const OLD = { datum_id: 'd0000000009', datum_source: 'switch_home' };
  const oldAsk = h.page(`fdhTeachFrameAskFa({ id: 'd0000000009', source: 'switch_home', set: true }, true)`);
  const oldAns = h.page(`fdhTeachFrameAnswerFa(5, ${JSON.stringify(OLD)}, true)`);
  const oldAnsNo = h.page(`fdhTeachFrameAnswerFa(5, ${JSON.stringify(OLD)}, false)`);
  report('a home-switch datum with an old-style id: the question and the status say the ID is the problem (old kind, no Reset confirms it), that the point is taken as the same frame but «بدون امضا», and advise one Reset; neither says the point will be shown as stale or as taught under another reference',
    [oldAsk, oldAns, oldAnsNo].every(s => s.includes('از نوع قدیمی') && s.includes('بدون امضا') && s.includes('⟲ ریست') && !s.includes('با مرجع دیگری ثبت شده') && !s.includes('کهنه') && !s.includes('دوباره پیدا نمی‌شود')) && oldAns.includes('d0000000009') && oldAns.includes('چیزی رد نشد و هیچ نقطه‌ای جابه‌جا نشد'), [oldAsk, oldAns, oldAnsNo].join(' || '));
  const markNo = h.page(`fdhTeachFrameAnswerFa(5, { datum_id: 'd1', datum_source: 'mark' }, false)`);
  const markYes = h.page(`fdhTeachFrameAnswerFa(5, { datum_id: 'd1', datum_source: 'mark' }, true)`);
  report('the tail for a datum that cannot recur: without a Reset to advise it says the datum in force is the one this point was recorded under and that any new reference makes it stale; with one it advises the Reset first; the two differ and neither is the old-id text',
    markNo.includes('تا مرجع گانتری عوض نشود، همین مرجع برای این نقطه ثبت شده است') && !markNo.includes('اول «⟲ ریست» را بزنید') && markYes.includes('اول «⟲ ریست» را بزنید') && markNo !== markYes && !markNo.includes('بدون امضا') && !markYes.includes('بدون امضا'), markNo + ' || ' + markYes);
  h.off();
  // the page's own question and the server's answer cannot disagree: the helper the question uses is the predicate the table pins
  h = await fresh();
  report('the question helper is silent for a datum that recurs, with no datum, and with no home-switch Reset available; it speaks for a mark and a corner',
    h.page(`fdhTeachFrameAskFa({ id: 'sh-0123456789', source: 'switch_home', set: true }, true)`) === '' && h.page(`fdhTeachFrameAskFa({ id: '', source: '', set: true }, true)`) === '' && h.page(`fdhTeachFrameAskFa({ id: 'd1', source: 'mark', set: false }, true)`) === ''
    && h.page(`fdhTeachFrameAskFa({ id: 'd1', source: 'mark', set: true }, false)`) === '' && h.page(`fdhTeachFrameAskFa({ id: 'd1', source: 'mark', set: true }, true)`).includes('«علامت مرجع»') && h.page(`fdhTeachFrameAskFa({ id: 'c1', source: 'corner_manual', set: true }, true)`).includes('«گوشهٔ دستی»'));
  report('no teach text of the page says undefined, NaN or [object]', ['fdhTeachFrameAskFa({ id: "d1", source: "mark", set: true }, true)', 'fdhTeachFrameAnswerFa(5, { datum_id: "d1", datum_source: "mark" }, true)', 'fdhTeachFrameAnswerFa(5, {}, false)', 'fdhTeachFrameAnswerFa(5, null, true)'].every(e => !/undefined|NaN|\[object/.test(h.page(e))));
  const askAt = code.indexOf('function fdhTeachFrameStable(');
  const askHead = code.slice(Math.max(0, askAt - 2300), askAt);
  report('the warning\'s comment says it is a warning and never a refusal, says what it twins on the server, and restates the residuals (including that the repeatability of the home switches is not measured)',
    /WARNING, never a refusal/.test(askHead) && /Test-FeederTeachFrameStable/.test(askHead) && /single-channel/.test(askHead) && /EDM/.test(askHead) && /racking/.test(askHead) && /NOBODY HAS MEASURED/.test(askHead));
  const teachFnText = (/async function fdhTeach\(\) \{[\s\S]*?\n\}\n/.exec(code) || [''])[0];
  report('fdhTeach never returns early because of the frame: the only `return false` paths are the card\'s own (no feeder, the guide\'s refusal, a declined question, a refused or lost answer), and the line is added to a question that exists',
    teachFnText.length > 300 && !/frameLine[^\n]*return false/.test(teachFnText) && /replaceAsk/.test(teachFnText) && (teachFnText.match(/fdhTeachFrameAskFa\(/g) || []).length === 1 && /v\.frame_stable === false/.test(teachFnText));
  h.off();
}

// ============================== 8. the detail panel restates the residuals beside the motion button ==============================
{
  const h = await fresh();
  h.world.view.feeders.feeders['3'] = taughtRec(1, 2);
  await h.open();
  await h.click('انتخاب', { host: 'fdhFeederList', onclick: 'fdhSelect(3)' });
  const d = h.markup('fdhDetail');
  const fa = h.page('FDH_RESIDUALS_FA');
  report('the feeder panel puts the residuals (in full) in a warning right beside «برو ببین», and says the visit moves the gantry with the gates of any other move',
    d.includes('warn-note') && d.includes(fa.replace(/&/g, '&amp;')) && d.includes('گانتری را حرکت می‌دهد، با همان بررسی‌های هر حرکت دیگر گانتری') && RESIDUALS_FA.every(re => re.test(fa)), RESIDUALS_FA.filter(re => !re.test(fa)).join(' '));
  report('... «ثبت جای فیدر» is said to move nothing, and «ثبت عمق برداشت» to write the depth the server commanded and to see nothing of the tip',
    d.includes('چیزی را حرکت نمی‌دهد') && d.includes('نمی‌بیند که نوک روی قطعه است') && d.includes('نزدیک‌تر از یک میلی‌متر'));
  // The motion buttons of the rendered panels: exactly «برو ببین», and the buttons that write carry no data-motion.
  const all = h.buttons();
  const motionLabels = all.filter(b => b.motion).map(b => b.label).sort();
  report('of every button the card shows, exactly «برو ببین», «بردن نوک نازل کاری روی جیب» (tipGoFeeder, the TIPGO block, tested in scripts/test_tip_go_page.mjs) and the nozzle\'s ▲ ▼ ▲▲ carry data-motion',
    JSON.stringify(motionLabels) === JSON.stringify(['برو ببین', 'بردن نوک نازل کاری روی جیب', '▲ بالا', '▲▲ بالا تا خانه', '▼ پایین'].sort()), motionLabels.join(' | '));
  report('... and every button whose handler moves something (fdhVisit, tipGoFeeder, fdhJog, fdhZTop) is one of them', all.filter(b => MOTION_HANDLERS.includes(handlerName(b))).every(b => b.motion) && all.filter(b => !MOTION_HANDLERS.includes(handlerName(b))).every(b => !b.motion));
  report('the page\'s rule paints data-motion buttons with a warning mark (so the operator sees which buttons move something)', /\.btn\[data-motion\]::before/.test(html));
  report('every button of the card has a handler that exists on the page', all.every(b => { const n = handlerName(b); return n && h.page(`typeof ${n}`) === 'function'; }), all.filter(b => !handlerName(b) || h.page(`typeof ${handlerName(b)}`) !== 'function').map(b => b.label).join(' | '));
  report('no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  // Nothing in the whole run reached a machine address.
  const machineHits = pagesToClose.flatMap(p => p.requests).filter(r => /192\.168\./.test(r.origin + r.path + r.search));
  report('no request of any test above named a machine address (192.168.x.x): the page used loopback names only', machineHits.length === 0, machineHits.slice(0, 3).map(r => r.origin + r.path).join(', '));
  report('and the page\'s only origins were the page\'s own server and the camera service on loopback', uniq(pagesToClose.flatMap(p => p.requests).map(r => r.origin)).every(o => /^localhost:80(80|82|83)$/.test(o)), uniq(pagesToClose.flatMap(p => p.requests).map(r => r.origin)).join(', '));
  h.off();
}
done();
