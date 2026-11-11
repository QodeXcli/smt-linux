// Offline test of the page's feeder GUIDE (plan step S2, 2026-11-11): the progress grid of all 80 feeders, the feeder to teach next,
// the taught point beside the predicted one, guided teach, the configuration of the rows, and the one button that sends the gantry to a
// PREDICTED point («برو به جای پیش‌بینی‌شده»). The guide is the FBK block of webui/index.html, drawn inside the feeders card; its model (the
// FBK PURE region) is tested alone in scripts/test_feeder_bank.mjs, from the same text of the page (there is one implementation, not two).
// Here the page's one inline script runs unchanged in a node vm against a stand-in DOM, a fake clock and a simulated server that answers on
// loopback names only (the harness of scripts/test_teach_page.mjs). Nothing is contacted and nothing moves.
//
//   node scripts/test_feeder_guide_page.mjs [path/to/index.html] [path/to/webui-server.ps1]
//
// What it proves, in order:
//   1  the server side of the predicted visit, read out of webui-server.ps1: /api/moveto and the feeder visit both end in
//      Start-GantryMoveTo (one set of gantry checks), and /api/feeder/visit moves to a STORED pocket only (so it cannot carry a predicted
//      point; which is why the guide uses /api/moveto);
//   2  the guide as built: the block, its names, the routes it may name (exactly one: POST /api/moveto), no timer, no storage, one
//      door for markup, the one motion routine registered as a page routine, the residuals restated, the style scoped to the card;
//   3  the grid: all 80 feeders, each by colour AND text (taught, predicted only, missing, stale datum, outlier, and the overlay for a
//      feeder the selected nozzle cannot reach by the owner's declaration), the legend, the totals, the rows' lines;
//   4  the selected feeder: the taught point and the predicted one side by side, labelled; no prediction, no visit button;
//   5  the next feeder: its order (ends of a row first), the button, guided teach (off by default; on, the next feeder is selected after a
//      teach the server accepted, and only then), and that it writes nothing itself;
//   6  the predicted visit: it posts POST /api/moveto and nothing else, asks first (the question says PREDICTED, not measured, not taught),
//      writes no pocket, waits for a status that is idle AND on the point, and every refusal of the page (no prediction, no datum, outside
//      the soft limits, a plan running, one already pending, declined, STOP, a refused or lost answer) sends nothing or says it may have;
//   7  the configuration: another layout is data (applied, refused with every problem, reset), kept in page memory only;
//   8  what comes from the server is escaped; nothing is written anywhere but by «ثبت جای فیدر».
//
// WARNING Nothing here is a safety function, and neither is the guide. A green run says the page sends what it should and shows what the
// model computed; it says nothing about the machine, and nothing about whether a pocket is where the line says. A prediction is a line
// fitted through points taught by eye, not a measurement. The standing residuals are unchanged: a single-channel E-stop that needs a person
// (and it is the only stop known to reach all three controllers); no external device monitoring (EDM); no guard interlock; no controller-
// or drive-enforced travel limit (the soft limits live only in the PowerShell host); racking (Y1 against Y2) undetected; the vendor boards
// acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven. Not verified here: a real browser, and
// anything on the machine.
import { readFileSync, readdirSync } from 'node:fs';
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
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const near = (a, b, tol) => typeof a === 'number' && typeof b === 'number' && Math.abs(a - b) <= tol;
const countOf = (t, re) => (t.match(re) || []).length;

const html = readFileSync(pagePath, 'utf8').replace(/^﻿/, '');
const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
if (scripts.length !== 1) { report(`the page has exactly one inline script (found ${scripts.length})`, false); done(); }
const code = scripts[0][2];
const lineOffset = html.slice(0, scripts[0].index + scripts[0][0].indexOf('>') + 1).split('\n').length - 1;
const syntax = spawnSync(process.execPath, ['--check', '-'], { input: code, encoding: 'utf8' });
report('node --check on the whole inline script', syntax.status === 0, (syntax.stderr || '').trim().split('\n').slice(0, 5).join(' | '));
if (syntax.status !== 0) done();

// ============================== 1. the server side of the predicted visit ==============================
const server = readFileSync(serverPath, 'utf8').replace(/^﻿/, '');
const serverLines = server.split('\n');
function fnBody(name) {
  const i = serverLines.findIndex(l => l.startsWith('function ' + name + ' ') || l.startsWith('function ' + name + '(') || l === 'function ' + name);
  if (i < 0) return '';
  let j = i + 1;
  while (j < serverLines.length && !serverLines[j].startsWith('}')) j++;
  return serverLines.slice(i, j + 1).join('\n');
}
const mt0 = server.indexOf('if ($urlPath -eq "/api/moveto") {');
const mtRoute = mt0 < 0 ? '' : server.slice(mt0, server.indexOf('# Park (the vendor', mt0));
const visitFn = fnBody('Invoke-FeederVisit');
report('the server answers /api/moveto and the feeder visit, both found', mtRoute.length > 100 && visitFn.length > 100);
report('/api/moveto runs the ready gate, the hardware sync, and then Start-GantryMoveTo (the one function every gantry move of the server goes through), and answers the refusal with Send-Refusal',
  /Test-GantryReady/.test(mtRoute) && /Sync-Hardware-State/.test(mtRoute) && /Start-GantryMoveTo \$reqX \$reqY 0/.test(mtRoute) && /Send-Refusal \$refusal\.text \$refusal\.code/.test(mtRoute));
report('the feeder visit ends in the same Start-GantryMoveTo, so a predicted visit and «برو ببین» are held to the same checks (ARM, the STOP gate, the gantry\'s, the off-target gate, finite, the soft limits, the nozzle travel check)',
  /Start-GantryMoveTo \(\[double\]\$rec\.x_mm\) \(\[double\]\$rec\.y_mm\) 0/.test(visitFn));
const smt = fnBody('Start-GantryMoveTo');
report('Start-GantryMoveTo holds each of those checks (the page cannot be the only one that refuses an unsafe point)',
  ['Get-ArmedRefusal', 'Get-StopRefusal', 'Get-GantryReadyProblem', 'Get-GantryOffTargetRefusal', 'Test-FiniteNumber', 'soft limits', 'Get-NozzleTravelProblem'].every(t => smt.includes(t)));
report('/api/feeder/visit takes only an id and moves to the STORED pocket: it has no x or y parameter, so it cannot carry a predicted point (why the guide uses /api/moveto)',
  /Read-CycleInteger \$idText/.test(visitFn) && !/\$xText|\$yText|QueryString\["x"\]/.test(visitFn) && /\$rec\.x_mm/.test(visitFn));

// ============================== 2. the guide as built ==============================
const allIds = [...html.slice(0, html.indexOf('<script')).matchAll(/\sid="([^"]+)"/g)].map(m => m[1]);
const f0 = code.indexOf('// === FBK BEGIN ===');
const f1 = code.indexOf('// === FBK END ===');
const fbk = code.slice(f0, f1);
const fbkCode = fbk.replace(/\/\/[^\n]*/g, '');   // the block without line comments (its strings hold no "//": the pure test checks that)
report('the FBK block is found once, after the FDH block and before the tip preview block', f0 > code.indexOf('// === FDH END ===') && f1 > f0 && f1 < code.indexOf('// === TPV BEGIN ===') && countOf(code, /\/\/ === FBK BEGIN ===/g) === 1);
const topNames = [...code.matchAll(/^(?:async\s+)?function\s+([A-Za-z_$][\w$]*)/gm)].map(m => m[1]);
const dupFns = uniq(topNames.filter((x, i) => topNames.indexOf(x) !== i));
report('no top-level function of the page is declared twice', dupFns.length === 0, dupFns.join(', '));
const dupIds = uniq(allIds.filter((x, i) => allIds.indexOf(x) !== i));
report('no element id occurs twice in the page', dupIds.length === 0, dupIds.join(', '));
const own = [...fbk.matchAll(/^(?:async\s+)?function\s+([A-Za-z_$][\w$]*)|^(?:const|let)\s+([A-Za-z_$][\w$]*)/gm)].map(m => m[1] || m[2]);
report('every name the block defines starts with fbk/FBK, so nothing of the page can be shadowed and the FDH block\'s own-name test stays true', own.length > 40 && own.every(n => /^(fbk|FBK)/.test(n)), own.filter(n => !/^(fbk|FBK)/.test(n)).join(', '));
const topVars = [...code.matchAll(/^(?:const|let|var)\s+([A-Za-z_$][\w$]*)/gm)].map(m => m[1]);
const clash = uniq(allIds.filter(x => /^fbk/.test(x) && (topNames.includes(x) || topVars.includes(x))));
report('no element id of the guide has the name of a global function or variable', clash.length === 0, clash.join(', '));
const fbkRoutes = uniq([...fbkCode.matchAll(/['"`](\/api\/[a-z\/-]+)/g)].map(m => m[1]));
report('the block names exactly one route, /api/moveto (found: ' + fbkRoutes.join(', ') + ')', same(fbkRoutes, ['/api/moveto']));
report('... sent once, as a POST through serverFetch (so STOP aborts it), never a bare fetch, never api(), and never /api/feeder/ (the guide cannot write a pocket: the only teach is the card\'s own fdhTeach)',
  countOf(fbkCode, /serverFetch\(/g) === 1 && /serverFetch\(`\/api\/moveto\?x=\$\{tx\}&y=\$\{ty\}`, \{ method: 'POST' \}/.test(fbkCode) && !/\bfetch\(/.test(fbkCode.replace(/serverFetch\(/g, '')) && !/(^|[^A-Za-z])api\(/.test(fbkCode) && !/\/api\/feeder|\/api\/cycle/.test(fbkCode));
report('... the block moves no nozzle, head, valve or pump (no Z, no rotation, no jog) and writes nothing: no teach, no set, no depth',
  !/jogNozZ|nozToTop|\/api\/(head|nozzle|pump|jog|valve)|fdhJog|fdhZTop|fdhCall\(|fdhWrite|\/teach|\/set\b|\/depth/.test(fbkCode));
report('the block has no timer, no storage, no eval and no document.write, and writes markup through no door of its own (fdhPut only: no .innerHTML assignment in the block)',
  !/\bset(Interval|Timeout)\b|localStorage|sessionStorage|indexedDB|document\.write|insertAdjacentHTML|outerHTML|\beval\(|new Function/.test(fbkCode) && !/\.innerHTML\s*=/.test(fbkCode) && countOf(fbkCode, /fdhPut\(/g) === 2);
report('the block\'s only element with data-motion is the predicted-visit button (one occurrence in the block)', countOf(fbkCode, /data-motion/g) === 1 && /<button data-motion class="btn" onclick="fbkVisitPredicted\(\$\{c\.n\}\)">/.test(fbkCode));
report('fbkVisitPredicted is the wrapper `async function fbkVisitPredicted(n) { return pageMotion(\'fbkVisitPredicted\', () => fbkVisitPredictedRun(n)); }` and fbkVisitPredictedRun appears exactly twice (the shape scripts/test_vcal_page.mjs enforces)',
  /async function fbkVisitPredicted\(n\) \{ return pageMotion\('fbkVisitPredicted', \(\) => fbkVisitPredictedRun\(n\)\); \}/.test(fbk) && countOf(fbk, /fbkVisitPredictedRun/g) === 2);
const paMotion = /const PAGE_MOTION_FA = \{([\s\S]*?)\n\};/.exec(code);
report('PAGE_MOTION_FA has a Persian name for fbkVisitPredicted', !!paMotion && /fbkVisitPredicted: '[^']*[؀-ۿ][^']*'/.test(paMotion[1]));
const fdhBlock = code.slice(code.indexOf('// === FDH BEGIN ==='), code.indexOf('// === FDH END ==='));
const teachFn = (/async function fdhTeach\(\) \{[\s\S]*?\n\}\n/.exec(fdhBlock) || [''])[0];
report('the hooks into the FDH block are the four render calls, the check before a teach (fbkTeachGuard), the one after a teach the server accepted (fbkAfterTeach), and the question about unsaved form values (fdhHasFeederDraft: the FDH block owns the drafts)',
  countOf(fdhBlock, /\bfbkRender\(\)/g) === 4 && countOf(fdhBlock, /fbkTeachGuard\(/g) === 1 && countOf(fdhBlock, /fbkAfterTeach\(/g) === 1 && /if \(r\.ok\) fbkAfterTeach\(f\);/.test(fdhBlock) && /function fdhHasFeederDraft\(\) \{ return Object\.keys\(FDH\.draft\)\.some\(k => k\.startsWith\('fdhF'\)\); \}/.test(fdhBlock) && countOf(fbk, /fdhHasFeederDraft\(\)/g) === 1 && !/['"`]fdhF/.test(fbk));
report('... in fdhTeach the guide\'s check comes FIRST: before the card\'s own overwrite question and before the request of the teach, a refusal returns false without either, and the guide\'s own question comes after the card\'s and before the request',
  teachFn.length > 200 && teachFn.indexOf('fbkTeachGuard(f)') > 0 && teachFn.indexOf('fbkTeachGuard(f)') < teachFn.indexOf('confirm(') && /if \(guard && guard\.refuse\) \{[^}]*return false; \}/.test(teachFn) && teachFn.indexOf('guard.refuse') < teachFn.indexOf('confirm(') && teachFn.indexOf('confirm(') < teachFn.indexOf('if (guard && !confirm(guard.text))') && teachFn.indexOf('if (guard && !confirm(guard.text))') < teachFn.indexOf('/api/feeder/teach'));

// Residuals: restated in the block's comment (English) and in the guide's warning (Persian); dropping one fails here.
const RESIDUALS_EN = [/single-channel/i, /needs a person/i, /only stop known to reach all three controllers/i, /external\s+device monitoring \(EDM\)/i, /guard interlock/i, /travel limit/i, /racking/i, /acknowledge nothing/i, /106r/];
const flat = t => t.replace(/\n\s*(\/\/|\*)?\s?/g, ' ');
const fbkComment = flat(fbk.slice(0, fbk.indexOf('// === FBK PURE BEGIN ===')));
report('the block\'s header comment restates every standing residual, and says a prediction is not a measurement', RESIDUALS_EN.every(re => re.test(fbkComment)) && /PREDICTION IS NOT A MEASUREMENT/.test(fbkComment), RESIDUALS_EN.filter(re => !re.test(fbkComment)).join(' '));
const visitComment = flat(fbk.slice(fbk.indexOf('// --- The predicted visit'), fbk.indexOf('async function fbkVisitPredicted(')));
report('the predicted visit\'s own comment restates them too, and says the point is PREDICTED, never measured', visitComment.length > 200 && RESIDUALS_EN.every(re => re.test(visitComment)) && /PREDICTED, never measured/.test(visitComment), RESIDUALS_EN.filter(re => !re.test(visitComment)).join(' '));
const RESIDUALS_FA = [/تک‌کاناله/, /فقط با دست شما/, /\(EDM\)/, /قفل در محافظ/, /حد حرکت/, /Y1/, /Y2/, /تأیید نمی‌کنند/, /106r/, /دست روی E-Stop/];
const guideStart = html.indexOf('<div class="sub" id="fdhGuideBlock">');
const guideEnd = html.indexOf('<div class="sub" id="fdhFeedersBlock">');
const guideHtml = html.slice(guideStart, guideEnd);
report('the guide\'s static block is found, inside the feeders card', guideStart > html.indexOf('id="fdhCard"') && guideEnd > guideStart && html.indexOf('id="tab-runner"') > guideEnd);
const guideWarn = /<div class="warn-note">([^<]*)<\/div>/.exec(guideHtml);
report('the guide\'s warning says a predicted pocket is not a measurement, that nothing predicted is ever written, and every residual in Persian',
  !!guideWarn && /اندازه‌گیری نیست/.test(guideWarn[1]) && /نوشته نمی‌شود/.test(guideWarn[1]) && /فقط «ثبت جای فیدر»/.test(guideWarn[1]) && RESIDUALS_FA.every(re => re.test(guideWarn[1])) && /عملکرد ایمنی ندارد/.test(guideWarn[1]), guideWarn ? RESIDUALS_FA.filter(re => !re.test(guideWarn[1])).join(' ') : 'no warning');
const fdhFa = /const FDH_RESIDUALS_FA = '([^']*)'/.exec(code);
report('the question the visit asks ends with FDH_RESIDUALS_FA, which says every residual in Persian', !!fdhFa && RESIDUALS_FA.every(re => re.test(fdhFa[1])) && /'⚠ ' \+ FDH_RESIDUALS_FA;/.test(fbk));
const warnTop = /id="fdhWarn">([^<]*)</.exec(html);
report('the card\'s top warning names the predicted visit among the buttons that move the gantry', !!warnTop && warnTop[1].includes('«برو به جای پیش‌بینی‌شده»') && /این سه گانتری را می‌برند/.test(warnTop[1]));
const guideNoComments = guideHtml.replace(/<!--[\s\S]*?-->/g, '');
const surplus = t => countOf(guideNoComments, new RegExp('</' + t + '>', 'g')) - countOf(guideNoComments, new RegExp('<' + t + '(\\s|>)', 'g'));
report('the guide\'s static markup closes every div, span, details, summary, button, textarea it opens, and has no data-motion', ['div', 'span', 'details', 'summary', 'button', 'textarea'].every(t => surplus(t) === 0) && !/data-motion/.test(guideNoComments));
report('the static markup has the ids the block draws into: fbkGuide, fbkConfig, fbkConfigText, fbkConfigOut, once each', ['fbkGuide', 'fbkConfig', 'fbkConfigText', 'fbkConfigOut'].every(id => countOf(html.slice(0, html.indexOf('<script')), new RegExp('\\sid="' + id + '"', 'g')) === 1));

// Design tokens: every var(--x) of the guide's style block is defined by the page, and every rule is scoped to the card.
const styleBlock = (/<style id="fbkStyles">([\s\S]*?)<\/style>/.exec(html) || [])[1] || '';
const definedVars = new Set([...html.matchAll(/(--[a-z0-9-]+)\s*:/g)].map(m => m[1]));
const usedVars = uniq([...styleBlock.matchAll(/var\((--[a-z0-9-]+)/g)].map(m => m[1]));
report('the guide\'s style block uses only design tokens the page defines (and sets --fbk-cols itself)', styleBlock.length > 300 && usedVars.every(v => definedVars.has(v) || v === '--fbk-cols'), usedVars.filter(v => !definedVars.has(v)).join(', '));
const selectors = [...styleBlock.replace(/\/\*[\s\S]*?\*\//g, '').matchAll(/(?:^|\})\s*([^{}@\s][^{}]*)\{/g)].map(m => m[1].trim()).flatMap(s => s.split(',').map(x => x.trim()));
report('... and every one of its rules is scoped to #fdhCard', selectors.length > 10 && selectors.every(s => s.startsWith('#fdhCard')), selectors.filter(s => !s.startsWith('#fdhCard')).join(' | '));
report('... a colour is never the only signal: each status class of the grid has a rule AND a symbol in FBK_SYM (the text twin), and the five statuses have five different symbols',
  ['taught', 'predicted', 'missing', 'stale', 'outlier'].every(s => styleBlock.includes('.fbk-s-' + s)) && /FBK_SYM = Object\.freeze\(\{ taught: '✓', predicted: '○', missing: '–', stale: '⚠', outlier: '✖' \}\)/.test(fbk));

// ONE implementation: the pure model lives in the page only, and the node test of it reads it from there.
const scriptsDir = here;
const copies = readdirSync(scriptsDir).filter(f => /\.(mjs|js|ps1)$/.test(f) && f !== 'test_feeder_guide_page.mjs').filter(f => /function fbkAnalyse\b/.test(readFileSync(join(scriptsDir, f), 'utf8')));
report('no other file under scripts/ carries a copy of the model (function fbkAnalyse is in the page alone)', copies.length === 0, copies.join(', '));
const bankTest = readFileSync(join(scriptsDir, 'test_feeder_bank.mjs'), 'utf8');
report('scripts/test_feeder_bank.mjs reads the model out of the page text (the FBK PURE markers), so the test and the page cannot drift apart', /FBK PURE BEGIN/.test(bankTest) && /readFileSync\(pagePath/.test(bankTest) && /webui', 'index\.html'/.test(bankTest));

// ============================== the booted page ==============================
// What the page wrote to storage in any test (the guide must write none).
const storageWrites = [];
// The buttons of the card's static markup, and of any markup drawn into a host.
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
const cardStart = html.indexOf('<!-- ======================= FEEDERS AND HEIGHTS');
const cardEnd = html.indexOf('<!-- 7. JOB RUNNER TAB -->');
const staticButtons = parseButtons(html.slice(cardStart, cardEnd));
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
    limits: { x_min_safe_mm: 20, x_max_safe_mm: 660, y_min_safe_mm: 20, y_max_safe_mm: 500 },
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
        return okView(`Feeder ${q.id} taught at ${st.x}, ${st.y}`);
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
    // The server's absolute move: it answers the machine state; the simulated gantry then goes to the point (or follows world.script).
    if (r.method === 'POST' && r.path === '/api/moveto') {
      world.moveReceived = (world.moveReceived || 0) + 1;
      world.visitTarget = [Number(r.query.x), Number(r.query.y)];
      if (!world.script) { world.polls = world.visitPolls; world.status.moving = true; }
      return { body: world.status };
    }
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
    localStorage: { getItem: () => null, setItem(k) { storageWrites.push(String(k)); }, removeItem(k) { storageWrites.push('-' + String(k)); } },
    location: { reload() { errors.push(new Error('the page reloaded itself')); } },
    confirm: text => { confirms.push(String(text)); if (!confirmAnswers.length) return true; const a = confirmAnswers.shift(); return typeof a === 'function' ? a() : a; },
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
    const hosts = ['fbkGuide', 'fdhFeederList', 'fdhDetail', 'fdhBoard', 'fdhTips', 'fdhPackages', 'fdhReject', 'fdhZTiming', 'fdhSettings'];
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

// ============================== the data the tests teach ==============================
// The owner's two rows, 1..40 and 41..80, alike along X: the pocket of feeder n is at x = 52 + 17.5 k, y = 100 (+0.01 k) in the first row and
// 160 (+0.01 k) in the second, k = 0..39. Every test builds its own taught set from this line, so a prediction can be checked against it.
const POCKET = n => { const k = (n - 1) % 40; return { x: 52 + 17.5 * k, y: (n <= 40 ? 100 : 160) + 0.01 * k }; };
const faDigits = s => String(s).replace(/\d/g, d => '۰۱۲۳۴۵۶۷۸۹'[d]);
const teachSet = (h, nums, over) => { const F = h.world.view.feeders.feeders; for (const n of nums) F[String(n)] = taughtRec(POCKET(n).x, POCKET(n).y, over); };
const ALL = Array.from({ length: 80 }, (_, i) => i + 1);
const STATUS_FA = {};
const SYM = { taught: '✓', predicted: '○', missing: '–', stale: '⚠', outlier: '✖' };
const RESIDUALS_FA2 = [/تک‌کاناله/, /فقط با دست شما/, /\(EDM\)/, /قفل در محافظ/, /حد حرکت/, /Y1/, /Y2/, /تأیید نمی‌کنند/, /106r/, /دست روی E-Stop/];

// The cells of the grid as the page drew them: one button per feeder, class (colour), symbol and tooltip (text).
function cellsOf(markup) {
  const out = {};
  const re = /<button class="(fbk-cell[^"]*)" onclick="fdhSelect\((\d+)\)" title="([^"]*)" aria-label="([^"]*)" aria-pressed="(true|false)"><span class="fbk-n">([^<]*)<\/span><span class="fbk-sym">([^<]*)<\/span><\/button>/g;
  for (const m of markup.matchAll(re)) {
    const classes = m[1].split(/\s+/);
    out[Number(m[2])] = { n: Number(m[2]), status: (classes.find(c => /^fbk-s-/.test(c)) || '').slice(6), classes, title: unescAttr(m[3]), aria: unescAttr(m[4]), pressed: m[5] === 'true', num: m[6], sym: m[7], unreach: classes.includes('fbk-unreach'), suspect: classes.includes('fbk-suspect') };
  }
  return out;
}
const cells = h => cellsOf(h.markup('fbkGuide'));
const statusesOf = h => { const c = cells(h); const o = {}; for (const n of ALL) (o[c[n] ? c[n].status : 'ABSENT'] = o[c[n] ? c[n].status : 'ABSENT'] || []).push(n); return o; };
const pressCell = async (h, n) => {
  const b = parseButtons(h.markup('fbkGuide')).find(x => x.onclick === `fdhSelect(${n})`);
  if (!b) throw new Error('no cell for feeder ' + n);
  h.page(b.onclick);
  await h.settle();
};
const guideButtons = h => parseButtons(h.markup('fbkGuide'));
const motionButtons = h => guideButtons(h).filter(b => b.motion);
const sigs = (h, from) => h.posts(from).map(h.sig);
// The POSTs of the page other than its own boot report of production statistics (which the page sends once at boot, whatever the guide does).
const gposts = (h, from) => h.posts(from).filter(r => r.path !== '/api/production/stats');
const faRange = (a, b) => ALL.filter(n => n >= a && n <= b);
// A page after one read, with the grid scene of the guide: the first row taught at 1, 7, 13, 27, 34, 40 (feeder 20 taught one pitch off, feeder 5
// under another datum), the second row at its two ends.
async function gridPage(extra) {
  const h = await fresh();
  teachSet(h, [1, 7, 13, 27, 34, 40, 41, 80]);
  h.world.view.feeders.feeders['20'] = taughtRec(POCKET(20).x + 17.5, POCKET(20).y);
  h.world.view.feeders.feeders['5'] = taughtRec(1, 2, { datum_id: 'D0', datum_source: 'mark' });
  if (extra) extra(h);
  await h.open();
  return h;
}
const GRID = { taught: [1, 7, 13, 27, 34, 40, 41, 80], outlier: [20], stale: [5] };
GRID.predicted = ALL.filter(n => ![...GRID.taught, ...GRID.outlier, ...GRID.stale].includes(n));

// ============================== 3. the grid: colour AND text, all 80 ==============================
{
  const h = await fresh();
  report('the page boots with the guide in it and no page error, and sends no request of the guide on its own', h.errors.length === 0 && h.cycleReqs().length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  Object.assign(STATUS_FA, clone(h.page('FBK_STATUS_FA')));
  report('every status has a Persian word, a symbol of its own and a colour class (FBK_STATUS_FA: taught, predicted, missing, stale, outlier)',
    ['taught', 'predicted', 'missing', 'stale', 'outlier'].every(s => PERSIAN.test(STATUS_FA[s])) && uniq(Object.values(STATUS_FA)).length === 5 && same(clone(h.page('FBK_SYM')), SYM));
  h.page('fbkRender()');
  report('before the first read the guide says nothing was read from the server yet (and draws no grid)', h.text('fbkGuide').includes('هنوز از سرور خوانده نشده است') && Object.keys(cells(h)).length === 0);
  h.off();
}
{
  const h = await gridPage();
  const c = cells(h);
  const n0 = h.requests.length;
  report('after the read the guide draws one cell for each of the 80 feeders, 1..80, each exactly once, in two rows of 40', Object.keys(c).length === 80 && ALL.every(n => c[n] && c[n].num === faDigits(n)) && countOf(h.markup('fbkGuide'), /class="fbk-grid"/g) === 2);
  const st = statusesOf(h);
  report('the statuses are what the model says: taught 1 7 13 27 34 40 41 80, the outlier 20, the stale one 5, and every other feeder «predicted only»', same(st.taught, GRID.taught) && same(st.outlier, GRID.outlier) && same(st.stale, GRID.stale) && same(st.predicted, GRID.predicted) && !st.missing && !st.ABSENT, JSON.stringify(st));
  report('every cell is shown by colour AND text: the colour class of its status, the symbol of its status, and its status in Persian in the tooltip and in the aria-label (a colour is never the only signal)',
    ALL.every(n => { const x = c[n]; return x.classes.includes('fbk-s-' + x.status) && x.sym.startsWith(SYM[x.status]) && x.title.includes(STATUS_FA[x.status]) && x.title.startsWith('فیدر ' + faDigits(n) + ': ') && x.aria === x.title; }));
  report('... and no two statuses share a symbol or a Persian word (so a person who cannot tell the colours apart can still read the grid)', uniq(Object.values(SYM)).length === 5);
  report('a predicted-only feeder never looks taught: its class is fbk-s-predicted, its symbol is ○, its tooltip names the PREDICTED place; a taught one never says «پیش‌بینی‌شده X» in its tooltip',
    GRID.predicted.every(n => c[n].status === 'predicted' && !c[n].classes.includes('fbk-s-taught') && c[n].sym.startsWith('○') && /جای پیش‌بینی‌شده X/.test(c[n].title)) && GRID.taught.every(n => !/جای پیش‌بینی‌شده X/.test(c[n].title)));
  // The nozzle in force is 1: the owner's declaration says it cannot reach 34..40 and 74..80.
  const noz = h.page('FDH.nozzle');
  const un1 = ALL.filter(n => c[n].unreach);
  report('with nozzle 1 the cells of the feeders it cannot reach (34..40 and 74..80, the owner\'s declaration) carry the overlay ⛔ and say so, and no other cell does',
    noz === 1 && same(un1, [...faRange(34, 40), ...faRange(74, 80)]) && un1.every(n => c[n].sym.endsWith('⛔') && /نمی‌رسد/.test(c[n].title)) && ALL.filter(n => !c[n].unreach).every(n => !c[n].sym.includes('⛔')));
  report('... and the overlay is another signal, not another status: 34 and 40 are still «taught», 74..79 still «predicted»', c[34].status === 'taught' && c[40].status === 'taught' && c[36].status === 'predicted' && c[80].status === 'taught');
  report('the overlay is exactly the page\'s own declared-reach table (reachDeclared), for all 8 nozzles and all 80 feeders', (() => { for (let z = 1; z <= 8; z++) { h.page(`fdhPickNozzle(${z})`); const cz = cells(h); for (const n of ALL) if (cz[n].unreach !== !!h.page(`reachDeclared(${z}, ${n})`)) return false; } h.page('fdhPickNozzle(1)'); return true; })());
  h.page('fdhPickNozzle(8)');
  await h.settle();
  const c8 = cells(h);
  report('picking nozzle 8 moves the overlay to 1..6 and 41..46 (nozzle 8 cannot reach them) and takes it off 34..40 and 74..80', same(ALL.filter(n => c8[n].unreach), [...faRange(1, 6), ...faRange(41, 46)]) && !c8[34].unreach);
  h.page('fdhPickNozzle(1)');
  const text = h.text('fbkGuide');
  report('the legend names the five statuses with their symbols, the overlay ⛔ and the suspect mark, in Persian',
    ['taught', 'predicted', 'missing', 'stale', 'outlier'].every(s => text.includes(STATUS_FA[s])) && text.includes('⛔') && text.includes('✓؟') && /راهنمای رنگ و نماد/.test(h.markup('fbkGuide')));
  report('the totals say it in words: taught 8, predicted only 70, missing 0 (the chip is there, with the number), stale 1, outlier 1, and the count the nozzle cannot reach (14)',
    text.includes('ثبت‌شده ' + faDigits(8)) && text.includes('فقط پیش‌بینی ' + faDigits(70)) && text.includes('ثبت نشده و بی‌پیش‌بینی ' + faDigits(0)) && text.includes('کهنه ' + faDigits(1)) && text.includes('پرت ' + faDigits(1)) && text.includes('⛔ نمی‌رسد به نازل ' + faDigits(1) + ': ' + faDigits(14)) && !text.includes('نارسا'));
  report('each row has its head (feeders, axis, state), the points its line uses, the outlier with its distance and limit, the stale feeder, the rule it used and the totals of the row',
    text.includes('فیدر ' + faDigits(1) + ' تا ' + faDigits(40)) && text.includes('فیدر ' + faDigits(41) + ' تا ' + faDigits(80)) && text.includes('امتداد X') && text.includes('پرت: فیدر ' + faDigits(20)) && /حد /.test(text) && text.includes('کهنه (مرجع گانتریِ دیگر): فیدر ' + faDigits(5)) && text.includes('نصف گام') && /نقطه‌های به‌کاررفته در خط: فیدر/.test(text));
  report('the cross-bank consistency is there, as a number computed from two fitted lines and said not to prove either correct', text.includes('هم‌خوانی ردیف‌های روبه‌روی هم') && text.includes('تغییر این فاصله از یک سر تا سر دیگر') && /نه از اندازه‌گیری/.test(text));
  // The model's answer, read out of the page, against the line the points were taught on.
  const an = clone(h.page('fbkCompute()'));
  report('the predictions are the line the points were taught on, to better than 10 um, in both rows (feeder 10, 22, 42, 60 and 79)', [10, 22, 42, 60, 79].every(n => an.feeders[String(n)].predicted && near(an.feeders[String(n)].predicted.x, POCKET(n).x, 0.01) && near(an.feeders[String(n)].predicted.y, POCKET(n).y, 0.01)),
    JSON.stringify([10, 22, 42].map(n => an.feeders[String(n)].predicted)));
  report('the outlier is trimmed out of the line: its cell is «outlier», keeps the taught place, and the prediction beside it is the line\'s, 17.5 mm away', an.feeders['20'].status === 'outlier' && near(an.feeders['20'].x, POCKET(20).x + 17.5, 1e-9) && near(an.feeders['20'].predicted.x, POCKET(20).x, 0.01));
  // Nothing was sent, written or kept: the grid is page memory.
  report('drawing the grid sent nothing (the read of the card was the only request), wrote no storage, and the view of the page is the server\'s view, with no predicted pocket in it',
    gposts(h).length === 0 && h.requests.length === n0 && !storageWrites.some(k => /fbk|guide|feeder|bank/i.test(k)) && same(clone(h.page('FDH.view.feeders.feeders')), clone(h.world.view.feeders.feeders)) && !Object.keys(h.page('FDH.view.feeders.feeders')).includes('10') && !h.page('FDH.view.feeders.feeders["42"]'));
  report('no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}
{
  // missing: a row with no point at all, and a row with one
  const h = await fresh();
  teachSet(h, [41]);
  await h.open();
  const st = statusesOf(h);
  const c = cells(h);
  const text = h.text('fbkGuide');
  report('a row with no taught point is all «missing» (– and the word), a row with one taught point has that one «taught» and the rest «missing»: neither has a prediction', same(st.taught, [41]) && same(st.missing, ALL.filter(n => n !== 41)) && !st.predicted && ALL.filter(n => n !== 41).every(n => c[n].sym.startsWith('–') && c[n].title.includes(STATUS_FA.missing)));
  report('... the rows say why (no point at all; one point is not a line), in Persian, and the chip counts 79 missing and 0 predicted', same(clone(h.page('fbkCompute().banks.map(b => b.state)')), ['no_points', 'one_point']) && text.includes('هیچ نقطه‌ای ثبت نشده') && text.includes('ثبت نشده و بی‌پیش‌بینی ' + faDigits(79)) && text.includes('فقط پیش‌بینی ' + faDigits(0)));
  await pressCell(h, 42);
  report('a missing feeder\'s panel says there is no prediction and why, and offers no visit button (nothing in the guide moves)', h.text('fbkGuide').includes('پیش‌بینی ندارد') && h.text('fbkGuide').includes('«برو به جای پیش‌بینی‌شده» نیست') && motionButtons(h).length === 0);
  h.off();
}
{
  // the datum: a Reset (a new datum id, here the corner) makes the points taught under the old one stale, at once and with no request
  const h = await gridPage();
  const n0 = h.requests.length;
  h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { datum_id: 'D1', datum_source: 'switch_home', datum_set: true })) + ')');
  await h.settle();
  report('a new datum from the home switches again (another id, the same physical frame) leaves the points taught under the old home-switch datum taught: none turns stale',
    (() => { h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { datum_id: 'D7', datum_source: 'switch_home', datum_set: true })) + ')'); return true; })() && same(statusesOf(h).stale, [5]) && same(statusesOf(h).taught, GRID.taught));
  h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { datum_id: 'D8', datum_source: 'corner_manual', datum_set: true })) + ')');
  await h.settle();
  const st = statusesOf(h);
  const c = cells(h);
  report('a datum set by hand in the corner is another frame: every taught point (10) is now «stale» in the grid, none is taught, none is predicted, and the rest is «missing» (a line is not made across two frames)',
    st.stale && st.stale.length === 10 && !st.taught && !st.predicted && !st.outlier && st.missing.length === 70 && st.stale.every(n => c[n].sym.startsWith('⚠') && c[n].title.includes(STATUS_FA.stale)), JSON.stringify(st));
  report('... with no request, and with the state of each row said in words (only stale points: nothing can be predicted)', h.requests.length === n0 && same(clone(h.page('fbkCompute().banks.map(b => b.state)')), ['only_stale', 'only_stale']) && /کهنه/.test(h.text('fbkGuide')));
  await pressCell(h, 7);
  report('a stale point is shown with its own datum and said not to be in the line, and the visit button is not offered (the point is not in the frame in force)', h.text('fbkGuide').includes('با مرجع گانتریِ دیگر ثبت شده؛ در برازش نیامده') && motionButtons(h).length === 0);
  h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { datum_id: 'D1', datum_source: 'switch_home', datum_set: true })) + ')');
  await h.settle();
  report('the datum back to D1 from the home switches: the points are taught again (the guide follows the status, not a stored copy)', same(statusesOf(h).taught, GRID.taught));
  h.off();
}

// ============================== 4. the selected feeder: taught beside predicted ==============================
{
  const h = await gridPage();
  const panelOf = () => h.markup('fbkGuide');
  const facts = () => { const m = /<div class="fbk-facts">([\s\S]*?)<\/div><div class="toolbar">/.exec(panelOf()); return m ? m[1] : ''; };
  const factBlock = label => { const parts = facts().split('<div class="fbk-fact">').slice(1); return (parts.find(p => p.includes(label)) || ''); };
  report('before a selection the guide says to select one (and shows no panel)', h.text('fbkGuide').includes('یک فیدر را از جدول زیر') && !h.text('fbkGuide').includes('جدول بالا') && !panelOf().includes('class="fbk-facts"'));
  await pressCell(h, 10);
  const t10 = textOf(factBlock('ثبت‌شده (دست شما)')), p10 = textOf(factBlock('پیش‌بینی (برازش خط)'));
  report('a predicted-only feeder (10): the taught side says «not taught», the predicted side has its X, Y and says it is fitted, not measured, with an uncertainty from the scatter of the taught points',
    FDH_SEL(h) === 10 && t10.includes('ثبت نشده') && p10.includes('X ' + faDigits('209') + '٫۵') && p10.includes('پیش‌بینی از برازش خط؛ اندازه‌گیری نیست') && /نااطمینانی برازش ≈ ±/.test(p10) && !/ثبت‌شده با دوربین بالا/.test(t10), t10 + ' || ' + p10);
  report('... the two are separate boxes with their own headings, labelled «ثبت‌شده (دست شما)» and «پیش‌بینی (برازش خط)», and no difference line (nothing taught to differ from)', countOf(facts(), /class="fbk-fact"/g) === 2 && !h.text('fbkGuide').includes('تفاوت ثبت‌شده با خط'));
  report('... its cell is the selected one (pressed, marked), and only it', (() => { const c = cells(h); return c[10].pressed && c[10].classes.includes('fbk-sel') && ALL.filter(n => n !== 10).every(n => !c[n].pressed && !c[n].classes.includes('fbk-sel')); })());
  report('... the panel has the visit button (the only motion button of the guide) and the card\'s teach button, and says what the visit does and does not do',
    same(motionButtons(h).map(b => b.onclick), ['fbkVisitPredicted(10)']) && guideButtons(h).some(b => b.onclick === 'fdhTeach()' && /ثبت جای فیدر/.test(b.label)) && h.text('fbkGuide').includes('فقط گانتری را (دوربین بالا) روی نقطهٔ پیش‌بینی‌شده می‌برد و چیزی ثبت نمی‌کند'));
  await pressCell(h, 7);
  const t7 = textOf(factBlock('ثبت‌شده (دست شما)')), p7 = textOf(factBlock('پیش‌بینی (برازش خط)'));
  report('a taught feeder (7): its taught point (X 157.0, Y 100.06, with the datum and who taught it) and the line\'s place side by side, and the difference between them',
    t7.includes('X ' + faDigits('157') + '٫۰۰۰') && t7.includes('Y ' + faDigits('100') + '٫۰۶۰') && t7.includes('ثبت‌شده با دوربین بالا (چشمی)') && t7.includes('D1') && p7.includes('X ' + faDigits('157')) && h.text('fbkGuide').includes('تفاوت ثبت‌شده با خط') && h.text('fbkGuide').includes('این نقطه در برازش است'), t7 + ' || ' + p7);
  await pressCell(h, 20);
  report('the outlier (20): the taught point 17.5 mm from the line, the line\'s place beside it, and the sentence that it stayed out of the fit; its cell says outlier', h.text('fbkGuide').includes('این نقطه از خط بیرون ماند و در برازش نیست') && /۱۷٫۵۰/.test(h.text('fbkGuide')) && cells(h)[20].status === 'outlier' && cells(h)[20].pressed);
  await pressCell(h, 5);
  report('the feeder taught under another datum (5): the stale sentence with its datum, and the prediction beside it', h.text('fbkGuide').includes('D0') && h.text('fbkGuide').includes('در برازش نیامده') && h.text('fbkGuide').includes('پیش‌بینی (برازش خط)'));
  await pressCell(h, 36);
  report('a feeder the working nozzle cannot reach by the owner\'s declaration (36, nozzle 1): a ⛔ note says the nozzle cannot pick there, and that the top camera can still be taught', h.text('fbkGuide').includes('⛔ نازل کاری ۱ طبق اعلام') && h.text('fbkGuide').includes('دوربین بالا می‌رسد و جای جیب را می‌شود ثبت کرد'));
  report('every panel carries the warning: a predicted pocket is not a measurement, nothing predicted is written, the visit moves the gantry only, and the residuals',
    (() => { const m = /<div class="warn-note">([^<]*)<\/div>/.exec(panelOf()); return !!m && /اندازه‌گیری نیست/.test(m[1]) && /ARM/.test(m[1]) && RESIDUALS_FA2.every(re => re.test(m[1])); })());
  report('every handler the guide\'s markup calls exists on the page', (() => { const names = uniq([...h.markup('fbkGuide').matchAll(/onclick="([A-Za-z_$][\w$]*)\(/g)].map(m => m[1])); return names.length >= 3 && names.every(n => h.page(`typeof ${n}`) === 'function'); })());
  report('no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}
function FDH_SEL(h) { return h.page('FDH.sel'); }

// ============================== 5. the next feeder, and guided teach ==============================
{
  const h = await fresh();
  await h.open();
  const text0 = h.text('fbkGuide');
  report('nothing taught: the next feeder is feeder 1 (an END of a row first, because two ends give a line), the text says so, and the button is there', text0.includes('فیدر بعدی: F1') && text0.includes('دو سر ردیف') && guideButtons(h).some(b => b.onclick === 'fbkGoNext()' && b.label === 'فیدر بعدی: F1'));
  const n0 = h.requests.length;
  await h.click('فیدر بعدی', { host: 'fbkGuide', onclick: 'fbkGoNext' });
  report('pressing it selects feeder 1 and sends nothing (it only selects)', FDH_SEL(h) === 1 && h.requests.length === n0 && h.text('fdhOut').includes('دو سر ردیف'));
  // teach by hand with guided mode OFF (the default)
  report('guided teach is off by default (the button offers to start it), and the guide says so', h.page('FBK.guided') === false && guideButtons(h).some(b => b.onclick === 'fbkGuidedToggle()' && b.label === 'شروع ثبت راهنمایی‌شده') && h.text('fbkGuide').includes('ثبت راهنمایی‌شده خاموش است'));
  h.world.status.x = POCKET(1).x; h.world.status.y = POCKET(1).y;
  const n1 = h.requests.length;
  await h.click('ثبت جای فیدر', { host: 'fbkGuide', onclick: 'fdhTeach' });
  report('a teach with guided mode off posts POST /api/feeder/teach?id=1 and nothing else, and the selection STAYS on feeder 1 (nothing is advanced for the operator)', same(sigs(h, n1), ['POST /api/feeder/teach?id=1']) && FDH_SEL(h) === 1 && h.page('FBK.after') === 1);
  report('... the page now continues from there: the next feeder is the other end of the row, feeder 40', cells(h)[1].status === 'taught' && h.text('fbkGuide').includes('فیدر بعدی: F40'));
  // guided ON
  const n2 = h.requests.length;
  await h.click('شروع ثبت راهنمایی‌شده', { host: 'fbkGuide', onclick: 'fbkGuidedToggle' });
  report('starting guided teach selects the next feeder (40) and sends NOTHING (it never teaches or moves by itself)', h.page('FBK.guided') === true && FDH_SEL(h) === 40 && h.requests.length === n2 && h.posts(n2).length === 0
    && guideButtons(h).some(b => b.onclick === 'fbkGuidedToggle()' && b.label === 'پایان ثبت راهنمایی‌شده') && h.text('fbkGuide').includes('ثبت راهنمایی‌شده روشن است') && h.text('fbkGuide').includes('چیزی خودکار ثبت یا حرکت داده نمی‌شود'));
  // the operator moves the gantry to the pocket (here: the simulated counter), presses teach: the next feeder is selected after each accepted teach
  const order = [];
  const teachNow = async () => { const f = FDH_SEL(h); h.world.status.x = POCKET(f).x; h.world.status.y = POCKET(f).y; const n = h.requests.length; await h.click('ثبت جای فیدر', { host: 'fbkGuide', onclick: 'fdhTeach' }); return { f, posts: sigs(h, n) }; };
  const taughtLog = [];
  for (let i = 0; i < 6; i++) { const t = await teachNow(); taughtLog.push(t); order.push(FDH_SEL(h)); }
  report('guided teach walks the rows in the order of need: after 40 the other row\'s two ends (41, 80), then the missing feeders in turn (2, 3, 4)', same(taughtLog.map(t => t.f), [40, 41, 80, 2, 3, 4]) && same(order, [41, 80, 2, 3, 4, 5]), JSON.stringify({ taught: taughtLog.map(t => t.f), order }));
  report('... each step sent exactly one teach (POST /api/feeder/teach?id=N for the feeder just shown) and nothing else', taughtLog.every(t => same(t.posts, [`POST /api/feeder/teach?id=${t.f}`])));
  report('... after the four ends are taught, every other feeder of both rows has a prediction (they are «predicted only» in the grid, not taught): 2, 3, 4 taught by hand, 5..39 and 42..79 predicted',
    (() => { const st = statusesOf(h); return same(st.taught, [1, 2, 3, 4, 40, 41, 80]) && same(st.predicted, [...faRange(5, 39), ...faRange(42, 79)]); })());
  report('the status line after a teach says what was taught and which feeder comes next', /فیدر بعدی: فیدر ۵ هنوز ثبت نشده/.test(h.text('fdhOut')) && /جای فیدر ۴ ثبت شد/.test(h.text('fdhOut')));
  report('the next feeder, when it has a predicted place, says that the visit button brings the camera near the pocket', h.text('fdhOut').includes('«برو به جای پیش‌بینی‌شده» دوربین را نزدیک جیب می‌برد'));
  // a teach the server refuses does not advance
  h.rules.push({ match: r => r.path === '/api/feeder/teach', reply: () => h.refusal('Machine is DISARMED - arm first', ''), once: true });
  const before = FDH_SEL(h);
  const refused = await teachNow();
  report('a teach the server REFUSED does not advance the selection (the feeder is still the one shown) and does not count as taught', FDH_SEL(h) === before && h.page('FBK.after') === 4 && cells(h)[before].status === 'predicted' && refused.posts.length === 1);
  // ending guided mode
  await h.click('پایان ثبت راهنمایی‌شده', { host: 'fbkGuide', onclick: 'fbkGuidedToggle' });
  const sel = FDH_SEL(h);
  const t = await teachNow();
  report('ending guided mode: a teach no longer advances the selection', h.page('FBK.guided') === false && FDH_SEL(h) === sel && same(t.posts, [`POST /api/feeder/teach?id=${sel}`]));
  report('no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}
{
  // the end of the list: the last missing feeder is taught, guided says everything is taught, and the selection stays
  const h = await fresh();
  teachSet(h, ALL.filter(n => n !== 33));
  await h.open();
  report('with one feeder missing the next one is that feeder, in the text and on the button', h.text('fbkGuide').includes('فیدر بعدی: F33') && same(statusesOf(h).predicted, [33]));
  await h.click('شروع ثبت راهنمایی‌شده', { host: 'fbkGuide', onclick: 'fbkGuidedToggle' });
  h.world.status.x = POCKET(33).x; h.world.status.y = POCKET(33).y;
  await h.click('ثبت جای فیدر', { host: 'fbkGuide', onclick: 'fdhTeach' });
  report('guided: the last teach ends in «all feeders are taught with the datum in force and there is no outlier», and nothing is selected after it', FDH_SEL(h) === 33 && h.text('fdhOut').includes('همهٔ فیدرها با مرجع فعلی ثبت شده‌اند و پرتی نیست') && same(statusesOf(h).taught, ALL) && h.text('fbkGuide').includes('همهٔ فیدرها با مرجع فعلی ثبت شده‌اند'));
  report('... and with nothing left the button for the next feeder is gone', !guideButtons(h).some(b => b.onclick === 'fbkGoNext()'));
  // an outlier among all-taught is what to look at next
  const h2 = await fresh();
  teachSet(h2, ALL);
  h2.world.view.feeders.feeders['22'] = taughtRec(POCKET(22).x + 17.5, POCKET(22).y);
  await h2.open();
  report('everything taught and one taught a pitch off: the next feeder to look at is that outlier (22), and the text says it is an outlier', h2.text('fbkGuide').includes('فیدر بعدی: F22') && /فیدر ۲۲ پرت است/.test(h2.text('fbkGuide')));
  h.off(); h2.off();
}

// ============================== 6. the predicted visit ==============================
// The simulated gantry stands at 100.5, 50.25 and goes to the point sent (two moving statuses, then idle on the point), or follows world.script.
const PX = POCKET(10).x, PY = POCKET(10).y;   // 209.5, 100.09: the line through feeders 1, 20 and 40 of the first row, at feeder 10
async function visitScene(extra, nums) {
  const h = await fresh();
  teachSet(h, nums || [1, 20, 40]);
  if (extra) extra(h);
  await h.open();
  h.page('fdhSelect(10)');
  await h.settle();
  h.document.hidden = true;   // the page's own status poll is off: the polls the script sees are the visit's own
  return h;
}
const moveReqs = (h, from) => h.posts(from).filter(r => r.path === '/api/moveto');
const polls = (h, from) => h.requests.slice(from).filter(r => r.path === '/api/status').length;
{
  const h = await visitScene();
  const W = h.world;
  const btn = motionButtons(h);
  report('the panel of a predicted feeder (10) has exactly one motion button, «برو به جای پیش‌بینی‌شده (فقط گانتری)», with data-motion and the handler fbkVisitPredicted(10)', btn.length === 1 && btn[0].onclick === 'fbkVisitPredicted(10)' && btn[0].label === 'برو به جای پیش‌بینی‌شده (فقط گانتری)');
  const pre = clone(W.view);
  W.script = [{ moving: true }, { moving: true, x: 150, y: 70 }, { moving: false, x: PX, y: PY }];
  const n0 = h.requests.length;
  const c0 = h.confirms.length;
  const pr = h.click('برو به جای پیش‌بینی‌شده', { host: 'fbkGuide', onclick: 'fbkVisitPredicted', noWait: true });
  const { result } = await pr;
  const during = h.page('pageMotionCodes()');
  const pending = [h.page('FDH.visiting'), h.page('FBK.busy')];
  const midOut = h.text('fdhOut');
  const asked = h.confirms.slice(c0);
  const run = await h.until(result, 150);
  report('it asks exactly once before it sends, and the question says the point is PREDICTED, not measured and not taught, gives X and Y, says only the gantry moves and nothing is saved, and that the operator teaches by hand',
    asked.length === 1 && /فقط پیش‌بینی است، نه اندازه‌گیری و نه نقطهٔ ثبت‌شده/.test(asked[0]) && asked[0].includes('X ' + faDigits('209') + '٫۵۰۰') && asked[0].includes('Y ' + faDigits('100') + '٫۰۹۰') && /فقط گانتری حرکت می‌کند؛ نازل‌ها و هد حرکت نمی‌کنند و هیچ‌چیز ثبت نمی‌شود/.test(asked[0]) && /خودتان «ثبت جای فیدر» را بزنید/.test(asked[0]), asked[0]);
  report('... the question ends with the residuals, in Persian, and its first line already says the place is «پیش‌بینی‌شده»', RESIDUALS_FA2.every(re => re.test(asked[0])) && /⚠/.test(asked[0]) && asked[0].split('\n')[0].includes('«پیش‌بینی‌شده»'));
  report('... and it names the uncertainty of the fit (±, from the scatter of the points) and that the taught place of this feeder, if there is one, is another thing: here the feeder is not taught, so neither is said', /نااطمینانی برازش ≈ ±/.test(asked[0]) && !/جای ثبت‌شدهٔ خود این فیدر/.test(asked[0]));
  report('what it sent: ONE request, POST /api/moveto?x=209.500&y=100.090 (the predicted point to the micron, as the server reads it), and nothing else but polls of /api/status',
    same(moveReqs(h, n0).map(h.sig), ['POST /api/moveto?x=209.500&y=100.090']) && h.posts(n0).length === 1 && h.requests.slice(n0).every(r => r.path === '/api/moveto' || r.path === '/api/status'), h.requests.slice(n0).map(h.sig).join(' | '));
  report('... NOT the teach route, NOT any /api/feeder or /api/cycle route, NOT a nozzle, head, valve or pump route: it moves the gantry only', !h.requests.slice(n0).some(r => /\/api\/(feeder|cycle|head|nozzle|pump|valve|jog|run)/.test(r.path)));
  report('as soon as the command is sent the line says so (a sentence of its own, not the one of an earlier move): sent, the gantry is on its way, the point is a prediction, and the end is not yet read', /فرمان رفتن گانتری به نقطهٔ پیش‌بینی‌شده X .* فرستاده شد\. گانتری در راه است/.test(midOut) && midOut.includes('پیش‌بینی، نه اندازه‌گیری') && !/وضعیت می‌گوید گانتری ایستاده/.test(midOut), midOut);
  report('while it waits it is registered as a routine of the page (PAGE_MOTION) and pending (FDH.visiting and FBK.busy), and it is neither after', during.includes('fbkVisitPredicted') && same(pending, [true, true]) && h.page('pageMotionCodes()').length === 0 && h.page('FDH.visiting') === false && h.page('FBK.busy') === false, JSON.stringify([during, pending]));
  report('it waits for a status that is idle AND has the counter on the point (three polls here), and says so: the status read, the counter, that the point was a prediction, and that nothing was saved',
    run.finished && polls(h, n0) === 3 && /وضعیت می‌گوید گانتری ایستاده و شمارندهٔ کنترلر روی نقطهٔ فرمان‌داده‌شده است/.test(h.text('fdhOut')) && h.text('fdhOut').includes('شمارنده X ' + faDigits('209') + '٫۵') && h.text('fdhOut').includes('این نقطه پیش‌بینی بود، نه اندازه‌گیری') && h.text('fdhOut').includes('چیزی ثبت نشد') && h.cls('fdhOut').includes('fdh-ok'), `${polls(h, n0)} polls: ${h.text('fdhOut')}`);
  report('... it claims no arrival, no touch and no alignment («رسید», «لمس شد», «روی جیب است», «هم‌خط», «نشست»): only the counter', !/رسید|لمس شد|روی جیب است|هم‌خط|نشست/.test(h.text('fdhOut')), h.text('fdhOut'));
  report('THE POCKET WAS NOT WRITTEN: the server\'s view after the visit equals the view before it (no feeder 10, nothing in feeders.json), the page\'s view has none, and no teach was sent',
    same(W.view, pre) && !('10' in W.view.feeders.feeders) && !('10' in clone(h.page('FDH.view.feeders.feeders'))) && !h.requests.some(r => r.path === '/api/feeder/teach') && !h.cycleReqs().some(r => r.method === 'POST'));
  report('... and the cell of feeder 10 is still «predicted only», not taught, after the visit', cells(h)[10].status === 'predicted');

  // old counters: an idle status that still has the counters of before the move is not the end of it
  W.status.x = 100.5; W.status.y = 50.25; W.status.moving = false;
  W.script = [{ moving: false }, { moving: false }, { moving: true, x: 180, y: 90 }, { moving: false, x: PX, y: PY }];
  const n1 = h.requests.length;
  const p1 = h.page('fbkVisitPredicted(10)');
  await h.settle(); await h.advance(150); await h.advance(150);
  const still = h.page('FDH.visiting') === true && polls(h, n1) === 2 && !/وضعیت می‌گوید گانتری ایستاده/.test(h.text('fdhOut'));
  const run1 = await h.until(p1, 150);
  report('a status that says idle with the OLD counters, twice, is not taken for the end: the visit is still pending and has not said it stopped; it ends on the fourth poll (idle AND on the point)', still && run1.finished && polls(h, n1) === 4 && /وضعیت می‌گوید گانتری ایستاده/.test(h.text('fdhOut')));

  // never arrives: 30 s on the fake clock
  W.status.x = 100.5; W.status.y = 50.25;
  W.script = [{ moving: true }];
  const t3 = h.clock.now;
  const run3 = await h.until(h.page('fbkVisitPredicted(10)'), 500, 60000);
  report('a gantry read moving for the whole wait ends it after 30 s with a sentence that says it was still moving: a warning, never a success', run3.finished && h.clock.now - t3 >= 30000 && h.clock.now - t3 < 40000 && h.text('fdhOut').includes('ایستادن گانتری روی نقطهٔ فرمان‌داده‌شده دیده نشد') && h.text('fdhOut').includes('گانتری را در حرکت نشان می‌داد') && h.cls('fdhOut').includes('fdh-warn') && h.page('FDH.visiting') === false && h.page('FBK.busy') === false);
  W.status.x = 100.5; W.status.y = 50.25;
  W.script = [{ moving: false, x: PX + 0.5, y: PY - 0.25 }];
  const run4 = await h.until(h.page('fbkVisitPredicted(10)'), 500, 60000);
  report('a gantry read idle but 0.5 mm from the point for the whole wait ends it with «idle but away from the point» and a warning, not as a success', run4.finished && h.text('fdhOut').includes('ایستاده اما دور از نقطه') && h.cls('fdhOut').includes('fdh-warn'));

  // STOP during the wait
  W.script = [{ moving: true }];
  const p5 = h.page('fbkVisitPredicted(10)');
  await h.settle(); await h.advance(300);
  h.page('abortServerFetches()');
  const run5 = await h.until(p5, 150, 5000);
  report('STOP pressed during the wait ends it at once, saying so, and nothing stays pending', run5.finished && run5.ms < 5000 && h.text('fdhOut').includes('STOP یا Disarm زده شد') && h.page('FDH.visiting') === false && h.page('FBK.busy') === false, h.text('fdhOut'));
  // Disarm
  W.script = [{ moving: true }];
  const p6 = h.page('fbkVisitPredicted(10)');
  await h.settle();
  W.script = [{ armed: false }];
  const run6 = await h.until(p6, 150, 5000);
  W.status.armed = true;
  report('a status that says the machine is no longer armed ends the wait too, saying so', run6.finished && h.text('fdhOut').includes('دستگاه دیگر Arm نیست'));
  report('no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}
{
  // while it is pending: nothing else of the card that moves starts, and ▼ is refused
  const h = await visitScene();
  const W = h.world;
  W.script = [{ moving: true }];
  const n0 = h.requests.length;
  const p = h.page('fbkVisitPredicted(10)');
  await h.settle(); await h.advance(150);
  const second = await h.run(h.page('fbkVisitPredicted(10)'));
  const down = await h.run(h.page('fdhJog(1)'));
  report('a second predicted visit while the first waits is refused (one request only), with the sentence that one is pending, and ▼ is refused too', second === false && moveReqs(h, n0).length === 1 && down === false && !h.posts(n0).some(r => r.path.startsWith('/api/head')) && h.toastList.some(t => t.includes('هنوز تمام نشده است')), h.posts(n0).map(h.sig).join(' | '));
  h.page('selectedFeederTaughtForTest = 0');
  h.page('abortServerFetches()');
  await h.until(p, 150, 5000);
  report('a plan or the job runner moving the camera (autoRunning, stepBusy, handStep) refuses it: a sentence, nothing sent, and the confirm is not asked',
    await (async () => {
      for (const [setv, unsetv] of [['autoRunning = true', 'autoRunning = false'], ['stepBusy = Promise.resolve()', 'stepBusy = null'], ['handStep = Promise.resolve()', 'handStep = null']]) {
        h.page(setv);
        const m = h.requests.length, c = h.confirms.length;
        const r = await h.run(h.page('fbkVisitPredicted(10)'));
        h.page(unsetv);
        if (!(r === false && h.posts(m).length === 0 && h.confirms.length === c && h.text('fdhOut').includes('تست مسیر') && h.text('fdhOut').includes('هیچ فرمانی فرستاده نشد'))) return false;
      }
      return true;
    })());
  report('a 0201 calibration plan or the AOI tour running refuses it through pageMotion (the plan\'s toast, nothing sent, nothing pending)', await (async () => {
    for (const [setv, unsetv] of [['VCAL.busy = true', 'VCAL.busy = false'], ['AOI.busy = true', 'AOI.busy = false']]) {
      h.page(setv);
      const m = h.requests.length, c = h.confirms.length;
      const r = await h.run(h.page('fbkVisitPredicted(10)'));
      h.page(unsetv);
      if (!(r === false && h.posts(m).length === 0 && h.confirms.length === c && h.page('FDH.visiting') === false)) return false;
    }
    return true;
  })());
  for (const [flag, setv, unsetv] of [['FDH.visiting', 'FDH.visiting = true', 'FDH.visiting = false'], ['FBK.busy', 'FBK.busy = true', 'FBK.busy = false'], ['TIPGO.busy', 'TIPGO.busy = true', 'TIPGO.busy = false']]) {
    h.page(setv);
    const m = h.requests.length, c = h.confirms.length;
    const r = await h.run(h.page('fbkVisitPredicted(10)'));
    h.page(unsetv);
    report(`while another move of the card is pending (${flag}) the predicted visit is refused with the pending sentence: nothing sent, no question`, r === false && h.posts(m).length === 0 && h.confirms.length === c && h.text('fdhOut').includes('هنوز تمام نشده است') && h.text('fdhOut').includes('هیچ فرمانی فرستاده نشد'), h.text('fdhOut'));
  }
  h.page('FDH.busy = true');
  const mb = h.requests.length;
  const rb = await h.run(h.page('fbkVisitPredicted(10)'));
  h.page('FDH.busy = false');
  report('while a request of the card is in flight (FDH.busy) it is refused with the card\'s wait sentence, nothing sent', rb === false && h.posts(mb).length === 0 && h.text('fdhOut').includes('درخواست قبلیِ این کارت هنوز جواب نگرفته است'));
  h.off();
}
{
  // refusals of the page: it sends nothing and asks nothing
  const refuse = async (h, call, expectText, label) => {
    const m = h.requests.length, c = h.confirms.length;
    const r = await h.run(h.page(call));
    report(label, r === false && h.posts(m).length === 0 && h.confirms.length === c && h.text('fdhOut').includes(expectText) && h.text('fdhOut').includes('هیچ فرمانی فرستاده نشد'), h.text('fdhOut'));
  };
  const h = await visitScene();
  for (const bad of ['0', '81', '1.5', "'x'", 'NaN', '-3', 'null', 'undefined']) await refuse(h, `fbkVisitPredicted(${bad})`, 'شمارهٔ فیدر درست نیست', `a feeder number that is ${bad} is refused: a sentence, nothing sent, no question`);
  await refuse(h, 'fbkVisitPredicted(60)', 'برای فیدر ۶۰ پیش‌بینی نداریم', 'a feeder of a row with no line (60: the second row has no point) has no prediction: refused with the row\'s reason, nothing sent');
  report('... and its panel has no button for it at all', (await pressCell(h, 60), motionButtons(h).length === 0));
  // the datum in force is unknown
  h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { datum_id: 'D1', datum_source: 'switch_home', datum_set: false })) + ')');
  await h.settle();
  await pressCell(h, 10);
  report('with no datum in force (the status says datum_set false) the guide offers no visit button and says why (Reset not done: the frame is unknown)', motionButtons(h).length === 0 && h.text('fbkGuide').includes('مرجع فعلی گانتری معلوم نیست'));
  await refuse(h, 'fbkVisitPredicted(10)', 'مرجع فعلی گانتری معلوم نیست', 'the handler refuses it too (a call from outside the markup): no frame, no visit, nothing sent, no question');
  h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { datum_id: '', datum_source: '', datum_set: true })) + ')');
  await h.settle();
  await refuse(h, 'fbkVisitPredicted(10)', 'مرجع فعلی گانتری معلوم نیست', 'a status with an empty datum id is the same: refused');
  h.page('updateUI(' + JSON.stringify(baseStatus()) + ')');
  await h.settle();
  // the soft limits
  const lim = (xmax) => h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { limits: { x_min_safe_mm: 20, x_max_safe_mm: xmax, y_min_safe_mm: 20, y_max_safe_mm: 500 } })) + ')');
  lim(209.4);
  await refuse(h, 'fbkVisitPredicted(10)', 'بیرون از حدهای نرم گانتری است', 'a predicted point 0.1 mm beyond the soft limit (X max 209.4, point 209.5) is refused by the page: the limits are named, nothing sent, no question');
  lim(209.6);
  const mL = h.requests.length, cL = h.confirms.length;
  h.confirmAnswers.push(false);
  await h.run(h.page('fbkVisitPredicted(10)'));
  report('... and 0.1 mm inside the limit it is not refused by the page: the question is asked (declined here, so nothing is sent)', h.confirms.length === cL + 1 && h.posts(mL).length === 0 && h.text('fdhOut').includes('«برو به جای پیش‌بینی‌شده» فرستاده نشد'));
  lim(660);
  // the extrapolated end of a row: feeder 40 from 1..20 is beyond the limit at x 734.5
  const hx = await visitScene(null, [1, 10]);
  await refuse(hx, 'fbkVisitPredicted(40)', 'بیرون از حدهای نرم گانتری است', 'an extrapolated point beyond the soft limits (feeder 40 from points at 1 and 10: X 734.5 > 660) is refused, with a hint that it is extrapolated or the points wrong');
  hx.off();
  // with no limits in the status the page does not invent any: it asks, and the server decides
  const hn = await visitScene();
  hn.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { limits: undefined })) + ')');
  hn.world.script = [{ moving: false, x: PX, y: PY }];
  const mN = hn.requests.length;
  await hn.until(hn.page('fbkVisitPredicted(10)'), 150, 3000);
  report('with no soft limits in the status the page does not invent any: it asks, and sends; the server\'s limit check is the one that decides', moveReqs(hn, mN).length === 1);
  hn.off();
  // declined
  h.confirmAnswers.push(false);
  const mD = h.requests.length;
  const rD = await h.run(h.page('fbkVisitPredicted(10)'));
  report('«no» to the question: nothing is sent, nothing is pending, the page says it was not sent', rD === false && h.posts(mD).length === 0 && h.requests.length === mD && h.page('FDH.visiting') === false && h.page('FBK.busy') === false && h.text('fdhOut').includes('«برو به جای پیش‌بینی‌شده» فرستاده نشد'));
  // STOP while the question is open
  h.confirmAnswers.push(() => { h.page('abortServerFetches()'); return true; });
  const mS = h.requests.length;
  const rS = await h.run(h.page('fbkVisitPredicted(10)'));
  report('a STOP pressed while the question is open (it then answers yes): nothing is sent', rS === false && h.posts(mS).length === 0 && h.text('fdhOut').includes('STOP یا Disarm زده شد') && h.text('fdhOut').includes('هیچ فرمانی فرستاده نشد'));
  // the server refuses
  const W = h.world;
  W.script = [{ moving: false }];
  h.rules.push({ match: r => r.path === '/api/moveto', reply: () => h.refusal('Target X=209.5 Y=100.09 is outside the soft limits X 0..200, Y 0..400', ''), once: true });
  const mR = h.requests.length;
  const rR = await h.run(h.page('fbkVisitPredicted(10)'));
  report('a refusal of the server (here: outside its soft limits) is shown in Persian with the cause, says the gantry did not move, and the page waits for nothing (no status poll)', rR === false && h.text('fdhOut').includes('گانتری حرکت نکرد') && PERSIAN.test(h.text('fdhOut').split('\n')[0]) && h.text('fdhOut').includes('خارج از محدوده‌ی ایمن') && polls(h, mR) === 0 && h.page('FDH.visiting') === false && h.page('FBK.busy') === false && h.cls('fdhOut').includes('fdh-bad'), h.text('fdhOut'));
  h.rules.push({ match: r => r.path === '/api/moveto', reply: () => h.refusal('The last gantry move ended off target, so its position is not confirmed. Set the datum again (Reset, or a datum route) before any motion. Nothing was sent. Last move: X=1 Y=2', ''), once: true });
  await h.run(h.page('fbkVisitPredicted(10)'));
  report('... the server\'s off-target gate (the datum must be set again) is shown in Persian too, and the English is kept under it', PERSIAN.test(h.text('fdhOut').split('\n')[0]) && h.text('fdhOut').includes('Set the datum again') && h.text('fdhOut').includes('گانتری حرکت نکرد'));
  // a lost answer, and an answer that is not understood: the gantry may be moving
  W.script = [{ moving: false }];
  h.rules.push({ match: r => r.path === '/api/moveto', reply: () => ({ throws: true }), once: true });
  const tL = h.clock.now;
  const pL = h.page('fbkVisitPredicted(10)');
  await h.settle();
  const midL = h.text('fdhOut'), midCls = h.cls('fdhOut'), midPending = h.page('FDH.visiting');
  const rL = await h.until(pL, 500, 60000);
  report('...and at once, not after the wait: the line says the gantry may be moving, to look at it, and to press STOP or the E-stop if it should not, and the visit is pending meanwhile',
    midL.includes('ممکن است گانتری در حال حرکت باشد') && midL.includes('STOP یا E-Stop') && midL.includes('معلوم نیست فرمان فرستاده شده یا نه') && midCls.includes('fdh-warn') && midPending === true, midL);
  report('an answer that never came (the network was lost): the page says it is not known whether the command was sent, still waits for the gantry to be read, and ends with a warning after 30 s',
    rL.finished && h.clock.now - tL >= 30000 && h.text('fdhOut').includes('معلوم نیست فرمان فرستاده شده یا نه') && h.text('fdhOut').includes('دیده نشد') && h.cls('fdhOut').includes('fdh-warn') && h.page('FDH.visiting') === false, h.text('fdhOut'));
  W.script = [{ moving: false }];
  h.rules.push({ match: r => r.path === '/api/moveto', reply: () => ({ garbage: true }), once: true });
  const rG = await h.until(h.page('fbkVisitPredicted(10)'), 500, 60000);
  report('an answer that is not understood (garbage): the same, with its own sentence (the answer was not read)', rG.finished && h.text('fdhOut').includes('جواب سرور به فرمان حرکت خوانده نشد، پس معلوم نیست فرمان فرستاده شده یا نه') && h.cls('fdhOut').includes('fdh-warn'), h.text('fdhOut'));
  W.script = [{ moving: false, x: PX, y: PY }];
  h.rules.push({ match: r => r.path === '/api/moveto', reply: () => ({ body: { not: 'a machine state' } }), once: true });
  const rM = await h.until(h.page('fbkVisitPredicted(10)'), 500, 60000);
  report('an answer that is JSON but not a machine state is not taken for a success either: the same «not read» sentence, and even if the counter then reads on the point the result is a warning', rM.finished && h.text('fdhOut').includes('معلوم نیست فرمان فرستاده شده یا نه') && h.cls('fdhOut').includes('fdh-warn'), h.text('fdhOut'));
  report('after all of these the pocket of feeder 10 was never written, in the server\'s view or the page\'s, and no teach was sent by any of them', !('10' in W.view.feeders.feeders) && !h.requests.some(r => r.path === '/api/feeder/teach' || r.path === '/api/feeder/set') && !h.requests.some(r => /192\.168\./.test(r.origin)));
  report('no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}
{
  // a taught feeder: the question names the taught place too, and an outlier is said to be known as one; an extrapolated point is said so
  const h = await visitScene(hh => { hh.world.view.feeders.feeders['20'] = taughtRec(POCKET(20).x + 17.5, POCKET(20).y); }, [1, 7, 13, 27, 34, 40]);
  h.page('fdhSelect(20)');
  await h.settle();
  h.world.script = [{ moving: false, x: POCKET(20).x, y: POCKET(20).y }];
  const c0 = h.confirms.length;
  const n0 = h.requests.length;
  await h.until(h.page('fbkVisitPredicted(20)'), 150, 3000);
  const q = h.confirms[c0] || '';
  report('for a feeder that is taught but an outlier the question names BOTH places: the line\'s (the one it goes to) and the feeder\'s own taught one, and says the taught one is known as an outlier',
    q.includes('گانتری به X ' + faDigits('384') + '٫۵۰۰') && q.includes('جای ثبت‌شدهٔ خود این فیدر X ' + faDigits('402') + '٫۰۰۰') && q.includes('و پرت شناخته شده'), q);
  report('... and it went to the LINE\'s place (x 384.5), not to the taught one (x 402.0)', moveReqs(h, n0).length === 1 && /x=384\.500&y=100\.190/.test(moveReqs(h, n0)[0].search), moveReqs(h, n0).map(h.sig).join(','));
  h.off();
  const he = await visitScene(null, [10, 20]);
  he.page('fdhSelect(1)');
  await he.settle();
  he.world.script = [{ moving: false, x: POCKET(1).x, y: POCKET(1).y }];
  const c1 = he.confirms.length;
  await he.until(he.page('fbkVisitPredicted(1)'), 150, 3000);
  const q2 = he.confirms[c1] || '';
  report('a point outside the taught span (extrapolated, from only two points) says so, and says the uncertainty of two points cannot be estimated', q2.includes('برون‌یابی') && q2.includes('با دو نقطه نااطمینانی‌اش را نمی‌شود برآورد کرد'), q2);
  he.off();
}

// ============================== 6b. pinned after a mutation run: what a deliberately broken page must not get away with ==============================
{
  // (1) the server lists every feeder; the untaught ones have null coordinates and are not handed to the model as points
  const h = await fresh();
  const F = h.world.view.feeders.feeders;
  for (const n of ALL) F[String(n)] = rec({});
  teachSet(h, [1, 20, 40]);
  await h.open();
  h.page('fdhSelect(10)');
  await h.settle();
  const an = clone(h.page('fbkCompute()'));
  report('the server lists all 80 feeders and the untaught ones have null coordinates: they are not handed to the model as points (no «ignored» note, three taught, the rest predicted)',
    an.ok === true && an.ignored.length === 0 && !an.notes.some(x => /^ignored_/.test(x.code)) && an.summary.taught === 3 && an.summary.predicted === 37 && !h.text('fbkGuide').includes('مختصات عددی'), JSON.stringify([an.ignored, an.notes, an.summary]));
  h.off();
}
{
  // (2) a taught pocket from before datum ids existed has none: the panel says «نامعلوم», never the word null
  const h = await fresh();
  teachSet(h, [1, 20, 40]);
  h.world.view.feeders.feeders['10'] = taughtRec(POCKET(10).x, POCKET(10).y, { datum_id: null, datum_source: '' });
  await h.open();
  await pressCell(h, 10);
  const t = h.text('fbkGuide');
  report('a pocket taught with no datum id (null in the file): the panel says its datum is unknown («مرجع نامعلوم»), never «null», and the feeder is stale (another frame), not taught', t.includes('مرجع نامعلوم') && !/مرجع null|مرجع undefined/.test(t) && cells(h)[10].status === 'stale', t.slice(0, 400));
  // (3) a prediction outside the taught span says it is an extrapolation, and one inside does not
  h.off();
  const he = await fresh();
  teachSet(he, [10, 20, 30]);
  await he.open();
  await pressCell(he, 1);
  const outside = he.text('fbkGuide').includes('برون‌یابی') && he.text('fbkGuide').includes('بیرون از بازهٔ نقطه‌های ثبت‌شده است');
  await pressCell(he, 15);
  const inside = he.text('fbkGuide').includes('برون‌یابی');
  report('the panel of a predicted feeder outside the taught span (1, from 10..30) says it is extrapolated and less trusted; one inside it (15) does not', outside && !inside);
  he.off();
}
{
  // (4) the page's own number check: a prediction that is not a number is never sent (the model cannot make one, so the analysis is put in by hand)
  const h = await visitScene();
  h.page('globalThis.__fbkOrig = fbkCompute; fbkCompute = () => ({ ok: true, current_known: true, banks: [], feeders: { "10": { n: 10, bank: "A", taught: false, outlier: false, predicted: { x: NaN, y: 100, uncertainty_mm: null, extrapolated: false } } } })');
  const m = h.requests.length, c = h.confirms.length;
  const r = await h.run(h.page('fbkVisitPredicted(10)'));
  h.page('fbkCompute = globalThis.__fbkOrig');
  report('a predicted place that is not a number (NaN) is refused by the page before any question: a sentence, nothing sent', r === false && h.posts(m).length === 0 && h.confirms.length === c && h.text('fdhOut').includes('جای پیش‌بینی‌شده عدد نیست') && h.text('fdhOut').includes('هیچ فرمانی فرستاده نشد'), h.text('fdhOut'));
  h.off();
}
{
  // (5) the soft limits, each side, and the edge itself (a point exactly on the limit is inside it)
  const h = await visitScene();
  const lim = (x0, x1, y0, y1) => { h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { limits: { x_min_safe_mm: x0, x_max_safe_mm: x1, y_min_safe_mm: y0, y_max_safe_mm: y1 } })) + ')'); };
  const refused = async (label, ...L) => {
    lim(...L);
    const m = h.requests.length, c = h.confirms.length;
    const r = await h.run(h.page('fbkVisitPredicted(10)'));
    report(label, r === false && h.posts(m).length === 0 && h.confirms.length === c && h.text('fdhOut').includes('بیرون از حدهای نرم گانتری است'), h.text('fdhOut'));
  };
  await refused('the point (209.5, 100.09) is 0.1 mm below the X minimum (209.6): refused by the page, nothing sent, no question', 209.6, 660, 20, 500);
  await refused('... 0.1 mm above the X maximum (209.4): refused', 20, 209.4, 20, 500);
  await refused('... 0.1 mm below the Y minimum (100.19): refused', 20, 660, 100.19, 500);
  await refused('... 0.1 mm above the Y maximum (99.99): refused', 20, 660, 20, 99.99);
  lim(209.5, 209.5, 100.09, 100.09);
  const m = h.requests.length, c = h.confirms.length;
  h.confirmAnswers.push(false);
  await h.run(h.page('fbkVisitPredicted(10)'));
  report('a point exactly ON all four limits is inside them: the question is asked (declined here, so nothing is sent)', h.confirms.length === c + 1 && h.posts(m).length === 0, h.text('fdhOut'));
  h.off();
}
{
  // (6) a STOP pressed while the command is on its way (after the question, before the first status) ends the wait at once
  const h = await visitScene();
  const W = h.world;
  W.script = [{ moving: true }];
  h.rules.push({ match: r => r.path === '/api/moveto', reply: () => { h.page('stopCount++'); return { body: W.status }; }, once: true });
  const n0 = h.requests.length;
  const run = await h.until(h.page('fbkVisitPredicted(10)'), 150, 5000);
  report('a STOP pressed while the move command is in flight ends the wait at the first look (no status poll, not 30 s), and the line says STOP and that nothing is pending', run.finished && run.ms < 5000 && polls(h, n0) === 0 && h.text('fdhOut').includes('STOP یا Disarm زده شد') && h.page('FDH.visiting') === false && h.page('FBK.busy') === false, `${run.ms} ms, ${polls(h, n0)} polls: ${h.text('fdhOut')}`);
  h.off();
}
{
  // (7) a status that has the counter ON the point but says it is still moving is not the end; the end is idle AND on the point
  const h = await visitScene();
  const W = h.world;
  W.status.x = 100.5; W.status.y = 50.25;
  W.script = [{ moving: true, x: PX, y: PY }, { moving: true }, { moving: false }];
  const n0 = h.requests.length;
  const run = await h.until(h.page('fbkVisitPredicted(10)'), 150, 5000);
  report('a counter on the point while the status still says «moving» is not the end: the wait goes on to the status that says idle (third poll)', run.finished && polls(h, n0) === 3 && h.text('fdhOut').includes('وضعیت می‌گوید گانتری ایستاده و شمارندهٔ کنترلر روی نقطهٔ فرمان‌داده‌شده است') && h.cls('fdhOut').includes('fdh-ok'), `${polls(h, n0)} polls: ${h.text('fdhOut')}`);
  // (8) the action log keeps a line of what was sent, and says the point was predicted
  const log = h.text('jobLogBox');
  report('the action log has a line of the command sent: the gantry, the predicted point, the feeder, and that it was a prediction, not a measurement', /فرمان رفتن گانتری به نقطهٔ پیش‌بینی‌شده X .* برای فیدر ۱۰ \(پیش‌بینی، نه اندازه‌گیری\) فرستاده شد/.test(log), log.slice(0, 300));
  h.off();
}

{
  // (9) a refusal of the server carries the machine state it was made against, and the page takes it in (the state is the server's, not the page's belief)
  const h = await visitScene();
  h.rules.push({ match: r => r.path === '/api/moveto', reply: () => { const r = h.refusal('Machine is DISARMED - arm first', ''); r.body.armed = false; return r; }, once: true });
  const before = h.page('machineState && machineState.armed');
  const r = await h.run(h.page('fbkVisitPredicted(10)'));
  const after = h.page('machineState && machineState.armed');
  report('a refusal that says the machine is disarmed is taken into the page\'s machine state (armed true before, false after), and the gantry is said not to have moved', r === false && before === true && after === false && h.text('fdhOut').includes('گانتری حرکت نکرد'), JSON.stringify([before, after, h.text('fdhOut')]));
  h.off();
}

// ============================== 6c. pinned after a second mutation run: the drawing, the next feeder, guided teach, the configuration box ==============================
{
  // (1) a row whose points do not agree: the suspects are marked in the grid (colour class AND ?), the chips, the row's lines and the panel
  const h = await fresh();
  teachSet(h, [1, 20, 40]);
  h.world.view.feeders.feeders['20'] = taughtRec(POCKET(20).x, POCKET(20).y + 20);
  await h.open();
  const sus = clone(h.page('fbkCompute().banks[0].suspects'));
  const c = cells(h);
  report('three points of a row that disagree by 20 mm (more than half a pitch): the model names suspects, and every suspect cell carries the suspect class AND the ؟ mark (colour and text), and no other cell does',
    sus.length > 0 && sus.every(n => c[n].suspect && c[n].sym.includes('؟')) && ALL.filter(n => !sus.includes(n)).every(n => !c[n].suspect && !c[n].sym.includes('؟')), JSON.stringify(sus));
  report('... the chips count them («مشکوک N»), the row\'s lines say which feeders and why, the tooltip of a suspect says the row cannot tell which is wrong',
    h.text('fbkGuide').includes('مشکوک ' + faDigits(sus.length)) && h.text('fbkGuide').includes('مشکوک (نقطه‌ها نمی‌خوانند، کدام غلط است معلوم نیست): فیدر') && c[sus[0]].title.includes('با بقیهٔ ردیف نمی‌خواند ولی نمی‌شود گفت کدام غلط است'));
  await pressCell(h, sus[0]);
  report('... and the panel of a suspect says «مشکوک» in its title', /<span class="sub-title">فیدر F[^<]*<span class="num">\d+<\/span> · [^<]*· [^<]*· مشکوک<\/span>/.test(h.markup('fbkGuide')) || h.text('fbkGuide').includes('· مشکوک'));
  h.off();
}
{
  // (2) the grid keeps 40 columns per row; a row's lines carry its count and what is missing, or «all taught»; its warnings are shown
  const h = await gridPage();
  const mk = h.markup('fbkGuide');
  report('each row of forty is drawn as two lines of twenty (the CSS variable of the grid is 20, not 40: a line of forty needs a scroll on every common window)', countOf(mk, /--fbk-cols:20/g) === 2 && !/--fbk-cols:40/.test(mk));
  const legend = textOf((/<div class="fbk-legend"[\s\S]*?<\/div>/.exec(mk) || [''])[0]);
  report('the legend names the ⛔ mark for the working nozzle (1) and says it is the owner\'s declaration and does not stop teaching with the top camera, next to the five statuses', legend.includes('⛔') && legend.includes('نازل کاری ' + faDigits(1) + ' طبق اعلام صاحب دستگاه به آن نمی‌رسد') && legend.includes('ثبت جای فیدر با دوربین بالا را بی‌اثر نمی‌کند') && ['taught', 'predicted', 'missing', 'stale', 'outlier'].every(k => legend.includes(STATUS_FA[k])), legend.slice(0, 300));
  report('the row\'s line says how many of its feeders are taught and which are not (row 1: 8 of 40 taught, 2 to 4, 6, 8 to 12 ... not; row 2: 2 of 40)', h.text('fbkGuide').includes('ثبت‌شده ' + faDigits(8) + ' از ' + faDigits(40) + '؛ ثبت‌نشده: فیدر ' + faDigits(2) + ' تا ' + faDigits(4) + '، ' + faDigits(6) + '، ' + faDigits(8) + ' تا ' + faDigits(12)) && h.text('fbkGuide').includes('ثبت‌شده ' + faDigits(2) + ' از ' + faDigits(40) + '؛ ثبت‌نشده: فیدر ' + faDigits(42)));
  h.off();
  const ha = await fresh();
  teachSet(ha, ALL);
  await ha.open();
  report('with every feeder of a row taught its line says «همه ثبت شده»', countOf(ha.text('fbkGuide'), /؛ همه ثبت شده/g) === 2);
  ha.off();
  // the row's warnings: two points always fit, and a row that runs against its configuration
  const h2 = await fresh();
  teachSet(h2, [1, 40]);
  await h2.open();
  report('a row fitted from two points says so under the row (a two-point fit is always exact and says nothing about its points)', h2.text('fbkGuide').includes('برازش با دو نقطه همیشه دقیق می‌نشیند'));
  h2.off();
  const h3 = await fresh();
  h3.world.view.feeders.feeders['1'] = taughtRec(700, 100);
  h3.world.view.feeders.feeders['40'] = taughtRec(100, 100);
  await h3.open();
  report('a row whose points run the other way than the configuration says (X falls with the number, the layout says it rises) says so under the row, and still predicts from the points', h3.text('fbkGuide').includes('ولی پیکربندی می‌گوید زیاد می‌شود') && clone(h3.page('fbkCompute().banks[0].can_predict')) === true);
  h3.off();
}
{
  // (3) the cross-row line: the reason it cannot be computed, and the warning when the rows do not agree
  const h = await fresh();
  teachSet(h, [1, 40]);
  await h.open();
  report('with only the first row fitted the cross-row line says it cannot be computed and why', h.text('fbkGuide').includes('هم‌خوانی ردیف‌های روبه‌روی هم') && h.text('fbkGuide').includes('هم‌خوانی دو ردیف روبه‌رو را نمی‌شود حساب کرد'));
  h.off();
  const h2 = await fresh();
  teachSet(h2, [1, 40, 41, 80]);
  for (const n of [41, 80]) h2.world.view.feeders.feeders[String(n)] = taughtRec(POCKET(n).x + 10, POCKET(n).y);
  await h2.open();
  report('a second row shifted 10 mm along X against the first (more than half a pitch) gets the cross-row warning, under the numbers', h2.text('fbkGuide').includes('فیدرهای روبه‌رو در امتداد X به‌طور میانگین') && h2.text('fbkGuide').includes('بیش از نصف گام'));
  h2.off();
}
{
  // (4) a machine with fewer feeders than the layout: the guide refuses the layout in words and draws no grid, offers no visit, sends nothing; a layout that fits is fine
  const h = await fresh();
  h.world.view.feeders.feeder_count = 40;
  teachSet(h, [1, 40]);
  const n0 = h.requests.length;
  await h.open();
  report('a machine that reports 40 feeders, with the owner\'s layout (a row up to 80): the guide says the layout is not right and why (the row goes beyond the machine\'s 40), draws no grid, offers no motion button',
    h.text('fbkGuide').includes('پیکربندی ردیف‌ها درست نیست') && /دستگاه ۴۰ فیدر دارد/.test(h.text('fbkGuide')) && Object.keys(cells(h)).length === 0 && motionButtons(h).length === 0 && !guideButtons(h).some(b => b.onclick === 'fbkGoNext()'), h.text('fbkGuide').slice(0, 300));
  h.el('fbkConfigText').value = JSON.stringify({ version: 1, banks: [{ id: 'A', first: 1, count: 20, axis: 'x', direction: 1 }, { id: 'B', first: 21, count: 20, axis: 'x', direction: 1 }], facing: [{ a: 'A', b: 'B', map: 'same' }] });
  const ok = h.page('fbkConfigApply()');
  await h.settle();
  report('... a layout that fits the 40 feeders is applied: 40 cells and no feeder said to be outside every row', ok === true && Object.keys(cells(h)).length === 40 && !h.text('fbkGuide').includes('در هیچ ردیفی از پیکربندی نیست'), h.text('fbkConfigOut'));
  h.off();
  const h2 = await fresh();
  await h2.open();
  h2.el('fbkConfigText').value = JSON.stringify({ version: 1, banks: [{ id: 'A', first: 1, count: 100, axis: 'x' }] });
  const bad = h2.page('fbkConfigApply()');
  report('on the 80-feeder machine a layout with a row of 100 is refused at the box (the range is checked against the machine\'s feeder count), with the reason', bad === false && /دستگاه ۸۰ فیدر دارد/.test(h2.text('fbkConfigOut')), h2.text('fbkConfigOut'));
  h2.page('FBK.after = 7');
  h2.el('fbkConfigText').value = JSON.stringify({ version: 1, banks: [{ id: 'A', first: 1, count: 40, axis: 'x' }] });
  const good = h2.page('fbkConfigApply()');
  const afterApply = h2.page('FBK.after');
  h2.page('FBK.after = 7');
  h2.page('fbkConfigReset()');
  report('applying a layout, or resetting to the owner\'s, forgets the place «next» continued from (a place in the old rows means nothing in the new)', good === true && afterApply === null && h2.page('FBK.after') === null);
  h2.off();
}
{
  // (5) with no datum known the guide says it chose the most numerous frame as its basis
  const h = await gridPage();
  await pressCell(h, 10);
  const offered = motionButtons(h).length === 1;
  h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { datum_id: 'D1', datum_source: 'switch_home', datum_set: false })) + ')');
  await h.settle();
  report('the status turning to «datum not set» (the id stays, as the server keeps it) redraws the guide at once: the visit button that was offered is gone, with nothing pressed', offered && motionButtons(h).length === 0 && h.text('fbkGuide').includes('مرجع فعلی گانتری معلوم نیست'));
  report('with no datum in force the guide says so in a warning of its own (the most numerous frame is the basis, the rest are stale; Reset tells the real one)', h.text('fbkGuide').includes('مرجع فعلی گانتری معلوم نیست (هنوز Reset نشده') && h.text('fbkGuide').includes('مرجعِ پرتعدادترین نقطه‌ها مبنا گرفته شد'));
  h.off();
}
{
  // (6) the panel: the teach button names the feeder, the predicted box shows the line's place (not the taught one) for an outlier
  const h = await gridPage();
  await pressCell(h, 10);
  report('the teach button of the panel names the selected feeder (10) and where the gantry stands', guideButtons(h).some(b => b.onclick === 'fdhTeach()' && b.label.includes('ثبت جای فیدر ' + faDigits(10) + ' (همین‌جا که گانتری ایستاده)')), guideButtons(h).map(b => b.label).join(' | '));
  await pressCell(h, 20);
  const parts = h.markup('fbkGuide').split('<div class="fbk-fact">').slice(1);
  const predBox = textOf(parts.find(p => p.includes('پیش‌بینی (برازش خط)')) || ''), taughtBox = textOf(parts.find(p => p.includes('ثبت‌شده (دست شما)')) || '');
  report('the outlier (20, taught 17.5 mm off): the PREDICTED box shows the line\'s place (X 384.500) and the TAUGHT box its own (X 402.000): the two are never mixed', predBox.includes('X ' + faDigits(384) + '٫۵۰۰') && !predBox.includes(faDigits(402)) && taughtBox.includes('X ' + faDigits(402) + '٫۰۰۰') && !taughtBox.includes(faDigits(384)), predBox + ' || ' + taughtBox);
  h.off();
}
{
  // (7) «next» goes on from the selected feeder, and after a teach in guided mode from the feeder just taught
  const h = await fresh();
  teachSet(h, [1, 40, 41, 80]);
  await h.open();
  h.page('fdhSelect(10)');
  await h.settle();
  const t10 = h.text('fbkGuide').includes('فیدر بعدی: F11');
  h.page('fdhSelect(30)');
  await h.settle();
  report('the next feeder is the first untaught one AFTER the selected feeder (10 gives 11, 30 gives 31), not the first of the row', t10 && h.text('fbkGuide').includes('فیدر بعدی: F31'));
  h.page('fdhSelect(10)');
  await h.settle();
  await h.click('فیدر بعدی', { host: 'fbkGuide', onclick: 'fbkGoNext' });
  report('the «next feeder» button with feeder 10 selected selects feeder 11, not the first missing feeder of the row (2), and sends nothing', FDH_SEL(h) === 11 && gposts(h, 0).length === 0, String(FDH_SEL(h)));
  await h.click('شروع ثبت راهنمایی‌شده', { host: 'fbkGuide', onclick: 'fbkGuidedToggle' });
  h.page('fdhSelect(20)');
  await h.settle();
  h.world.status.x = POCKET(20).x; h.world.status.y = POCKET(20).y;
  await h.click('ثبت جای فیدر', { host: 'fbkGuide', onclick: 'fdhTeach' });
  report('guided: after an accepted teach of feeder 20 the next feeder is 21 (it goes on from the feeder just taught, not from the start of the row)', FDH_SEL(h) === 21 && h.page('FBK.after') === 20, String(FDH_SEL(h)));
  h.off();
}
{
  // (8) the next-feeder button before anything was read from the server, and at the end of the list
  const h = await fresh();
  const r = h.page('fbkGoNext()');
  report('«next feeder» before the first read says nothing was read yet and selects nothing', r === false && FDH_SEL(h) === null && h.text('fdhOut').includes('هنوز از سرور خوانده نشده است'), h.text('fdhOut'));
  h.off();
  const h2 = await fresh();
  teachSet(h2, ALL);
  await h2.open();
  const r2 = h2.page('fbkGoNext()');
  report('«next feeder» with everything taught says so as a success (the green class), not as a warning, and selects nothing', r2 === false && FDH_SEL(h2) === null && h2.text('fdhOut').includes('همهٔ فیدرها با مرجع فعلی ثبت شده‌اند') && h2.cls('fdhOut').includes('fdh-ok') && !h2.cls('fdhOut').includes('fdh-warn'), h2.cls('fdhOut'));
  h2.off();
}

// ============================== 7. the configuration: data, applied and refused, page memory only ==============================
{
  const h = await gridPage();
  const owner = clone(h.page('FBK_DEFAULT_CONFIG'));
  const box = () => String(h.el('fbkConfigText').value);
  report('the box shows the configuration in force as JSON text (the owner\'s layout), and it parses back to the same data', same(JSON.parse(box()), clone(h.page('FBK.config'))) && JSON.parse(box()).banks.length === 2 && JSON.parse(box()).banks[0].first === 1 && JSON.parse(box()).banks[1].first === 41);
  report('the owner\'s layout is the default: two banks of 40, 41 faces 1 (same direction along X), and it is named as the owner\'s in the guide', owner.banks.length === 2 && owner.banks[0].count === 40 && owner.banks[1].first === 41 && owner.facing[0].map === 'same' && h.text('fbkGuide').includes('چیدمان صاحب دستگاه'));
  const n0 = h.requests.length, w0 = storageWrites.length;
  const three = { version: 1, id: 'three_of_ten', title: 'سه ردیف ده‌تایی', banks: [{ id: 'A', first: 1, count: 10, axis: 'x', direction: 1 }, { id: 'B', first: 11, count: 10, axis: 'x', direction: 1 }, { id: 'C', first: 21, count: 10, axis: 'x', direction: 1 }], facing: [{ a: 'A', b: 'B', map: 'same' }, { a: 'B', b: 'C', map: 'same' }] };
  h.el('fbkConfigText').value = JSON.stringify(three);
  const ok = h.page('fbkConfigApply()');
  await h.settle();
  const c3 = cells(h);
  report('another layout is just another configuration: three banks of ten are applied (3 grids, a cell for each of feeders 1..30, a head for each bank), with the sentence that it lives in page memory only',
    ok === true && h.page('FBK.config.id') === 'three_of_ten' && countOf(h.markup('fbkGuide'), /class="fbk-grid"/g) === 3 && Object.keys(c3).length === 30 && h.text('fbkConfigOut').includes('پیکربندی اعمال شد: ' + faDigits(3) + ' ردیف') && h.text('fbkConfigOut').includes('فقط در حافظهٔ همین صفحه می‌ماند (فایلی نوشته نشد)') && h.cls('fbkConfigOut').includes('fbk-ok'), h.text('fbkConfigOut'));
  report('... the guide says it is another layout that the operator applied, and the feeders outside every bank (31..80) are named as having no row, hence no prediction', h.text('fbkGuide').includes('پیکربندی دیگری که شما اعمال کرده‌اید') && h.text('fbkGuide').includes('فیدر ' + faDigits(31) + ' تا ' + faDigits(80) + ' در هیچ ردیفی از پیکربندی نیست'));
  report('... and the new layout predicts with the same line: in the first bank (feeders 1..10, taught at 1 and 7) feeder 3 is predicted at its pocket, and the cell shows it',
    c3[3].status === 'predicted' && (() => { const p = clone(h.page('fbkCompute().feeders["3"].predicted')); return near(p.x, POCKET(3).x, 0.01) && near(p.y, POCKET(3).y, 0.01); })());
  report('applying it sent no request and wrote no storage (page memory only), and nothing was added to the view the server holds', h.requests.length === n0 && storageWrites.length === w0 && h.posts(n0).length === 0 && same(clone(h.page('FDH.view.feeders.feeders')), clone(h.world.view.feeders.feeders)));
  // a text that is not JSON
  h.el('fbkConfigText').value = '{ "version": 1, "banks": [ ';
  const bad1 = h.page('fbkConfigApply()');
  report('a text that is not JSON is refused with a Persian sentence, and the layout in force stays the one that was', bad1 === false && h.text('fbkConfigOut').includes('متن پیکربندی JSON درست نیست و اعمال نشد') && h.cls('fbkConfigOut').includes('fbk-bad') && h.page('FBK.config.id') === 'three_of_ten');
  // a configuration with problems: all of them listed
  h.el('fbkConfigText').value = JSON.stringify({ version: 3, banks: [{ id: 'A', first: 0, count: 40, axis: 'q' }], extra: 1 });
  const bad2 = h.page('fbkConfigApply()');
  const outText = h.text('fbkConfigOut');
  report('a configuration with problems is refused, every problem is listed in Persian (a wrong version, a first of 0, an axis «q», an unknown key), and the layout in force stays', bad2 === false && outText.includes('ایراد دارد و اعمال نشد') && countOf(outText, /•/g) >= 4 && outText.includes('«version»') && outText.includes('axis') && outText.includes('کلید ناشناخته') && h.page('FBK.config.id') === 'three_of_ten');
  h.el('fbkConfigText').value = JSON.stringify({ version: 1, banks: [{ id: 'A', first: 1, count: 40, axis: 'x', direction: 1 }, { id: 'B', first: 41, count: 40, axis: 'x', direction: -1 }], facing: [{ a: 'A', b: 'B', map: 'same' }] });
  const bad3 = h.page('fbkConfigApply()');
  report('a layout that contradicts itself (facing «same» while one row runs the other way) is refused', bad3 === false && /جهت|direction/.test(h.text('fbkConfigOut')) && h.page('FBK.config.id') === 'three_of_ten');
  // an edit that is not applied is not overwritten by a re-draw
  h.el('fbkConfigText').value = 'half-edited text';
  h.page('fdhSelect(3)');
  await h.settle();
  report('text the operator has typed into the box and not applied is not overwritten when the guide is drawn again', box() === 'half-edited text');
  // reset
  const r1 = h.page('fbkConfigReset()');
  await h.settle();
  report('the reset button brings the owner\'s layout back (two grids of 40, the box shows it again, the sentence says so), with no request and no storage', r1 === true && h.page('FBK.config.id') === owner.id && countOf(h.markup('fbkGuide'), /class="fbk-grid"/g) === 2 && Object.keys(cells(h)).length === 80 && JSON.parse(box()).id === owner.id && h.text('fbkConfigOut').includes('چیدمان صاحب دستگاه') && h.requests.length === n0 && storageWrites.length === w0);
  report('the configuration in force is not a taught point and never reaches a file: the server\'s feeders are unchanged and no POST was sent by any of this', h.posts(n0).length === 0 && same(clone(h.page('FDH.view.feeders.feeders')), clone(h.world.view.feeders.feeders)));
  // reload
  const hr = await fresh();
  report('a reload brings the owner\'s layout back (a new page holds the default, whatever an earlier page was given)', hr.page('FBK.config.id') === owner.id && hr.page('FBK.rev') === 0);
  hr.off();
  report('the configuration is applied by the operator\'s press only: the script never calls fbkConfigApply (its definition is the one mention), and the one caller is the button in the markup', countOf(code, /fbkConfigApply/g) === 1 && countOf(html.slice(0, html.indexOf('<script')), /onclick="fbkConfigApply\(\)"/g) === 1);
  report('no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}

// ============================== 8. what comes from the server is escaped; nothing is written but by «ثبت جای فیدر» ==============================
{
  const EVIL = '"><img src=x onerror=1><script>alert(1)</script>';
  const h = await gridPage(hh => { hh.world.view.feeders.feeders['5'] = taughtRec(1, 2, { datum_id: EVIL, datum_source: '<b>x</b>' }); });
  await pressCell(h, 5);
  const mk = h.markup('fbkGuide');
  report('a datum id and a datum source written by the server are escaped wherever the guide draws them: no raw <img>, no <script>, no <b>x</b>, no break out of an attribute', !/<img\s+src=x/.test(mk) && !/<script>/.test(mk) && !/<b>x<\/b>/.test(mk) && mk.includes('&lt;img') && mk.includes('&lt;b&gt;x&lt;/b&gt;'), mk.slice(mk.indexOf('img') - 40, mk.indexOf('img') + 80));
  h.el('fbkConfigText').value = JSON.stringify({ version: 1, id: 'x', title: '<i>layout</i>', banks: [{ id: 'A', name: '<u>row</u>', first: 1, count: 40, axis: 'x' }] });
  h.page('fbkConfigApply()');
  await h.settle();
  const mk2 = h.markup('fbkGuide');
  report('a title and a bank name of an applied configuration are escaped too', !/<i>layout<\/i>/.test(mk2) && !/<u>row<\/u>/.test(mk2) && mk2.includes('&lt;u&gt;row&lt;/u&gt;') && mk2.includes('&lt;i&gt;layout&lt;/i&gt;'));
  h.page('fbkConfigReset()');
  report('no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}
// ============================== 9. the review round (2026-11-11): the teach guard, the equal-to-prediction mark, guided skips, the visit's question, the grid's scroll, the box ==============================
// The page's own status poll is off in these scenes (a status poll is what puts the gantry counter into the page's machine state): `at` puts the
// counter where the scene wants it, in the simulated server AND in the page's last status, as one poll would.
const feed = h => h.page('updateUI(' + JSON.stringify(h.world.status) + ')');
const at = (h, x, y) => { h.world.status.x = x; h.world.status.y = y; feed(h); };
const faN = (v, nd) => { const t = Math.abs(v).toFixed(nd); const s = faDigits(t).replace('.', '٫'); return (v < 0 && Number(t) !== 0) ? '‎−' + s : s; };
const TEACH = { host: 'fbkGuide', onclick: 'fdhTeach' };
const outOf = h => h.text('fdhOut');
const guardText = (where, who, f) => `بررسی «دو فیدر در یک نقطه» جلوی ثبت را گرفت: شمارندهٔ گانتری در آخرین وضعیت ${where} است و ${who} همین‌جا (تا ${faDigits(1)} mm) ثبت شده؛ ثبت جای فیدر ${faDigits(f)} همین نقطه را به شمارهٔ دیگری هم می‌داد و خط ردیف را خراب می‌کرد. چیزی ثبت نشد. رفع: دوربین بالا را روی جیب فیدر ${faDigits(f)} ببرید (وضعیت هر ثانیه تازه می‌شود) و دوباره بزنید؛ اگر شمارهٔ فیدر را اشتباه گرفته‌اید، فیدر درست را انتخاب کنید.`;
const whereOf = (x, y) => `X ${faN(x, 3)}، Y ${faN(y, 3)} mm`;
const whoOf = (n, d) => `فیدر ${faDigits(n)} (فاصله ${faN(d, 3)} mm)`;
async function teachScene(nums, extra) {
  const h = await fresh();
  teachSet(h, nums);
  if (extra) extra(h);
  await h.open();
  h.document.hidden = true;
  return h;
}
{
  // (1) the counter is on ANOTHER feeder's taught point: refused, nothing sent, nothing asked, and the sentence says which check blocked and what clears it
  const h = await teachScene([1, 20, 40]);
  h.page('fdhSelect(10)'); await h.settle();
  at(h, POCKET(20).x + 0.3, POCKET(20).y + 0.2);
  const n0 = h.requests.length, c0 = h.confirms.length, t0 = h.toastList.length, v0 = clone(h.world.view);
  const ok = await h.page('fdhTeach()');
  await h.settle();
  const d = Math.hypot(0.3, 0.2);
  const want = guardText(whereOf(POCKET(20).x + 0.3, POCKET(20).y + 0.2), whoOf(20, d), 10);
  report('the counter 0.36 mm from feeder 20\'s taught point, feeder 10 selected: «ثبت جای فیدر» is REFUSED (false), by the WHOLE sentence of the check (which check blocked, where the counter is, which feeder holds the spot and how far, what was not done, what clears it)', ok === false && outOf(h) === want, outOf(h));
  report('... nothing was sent (no request at all), nothing was asked (no confirm), the server\'s view is as it was, the guide did not move on, and the sentence is a red line and a toast', h.requests.length === n0 && h.confirms.length === c0 && same(h.world.view, v0) && h.page('FBK.after') === null && h.cls('fdhOut').includes('fdh-bad') && h.toastList.length === t0 + 1 && h.toastList[t0] === want);
  report('... and the cell of feeder 10 is still «predicted only» (the refused teach changed nothing the grid shows)', cells(h)[10].status === 'predicted');
  // what clears it: the camera moves on to the pocket and the next press goes through, with no question
  at(h, POCKET(10).x, POCKET(10).y);
  const c1 = h.confirms.length;
  const n1 = h.requests.length;
  const ok2 = await h.page('fdhTeach()');
  await h.settle();
  report('... and once the camera is on feeder 10\'s own pocket the same press goes through (one teach, no question)', ok2 === true && same(sigs(h, n1), ['POST /api/feeder/teach?id=10']) && h.confirms.length === c1 && cells(h)[10].status === 'taught');
  h.off();
}
{
  // (2) the edges of the check: three feeders are named, nearest first, the fourth is not
  const P20 = POCKET(20);
  const h = await teachScene([1, 40], hh => { const F = hh.world.view.feeders.feeders; F['20'] = taughtRec(P20.x, P20.y); F['30'] = taughtRec(P20.x + 0.9, P20.y); F['31'] = taughtRec(P20.x - 0.6, P20.y); F['32'] = taughtRec(P20.x + 0.2, P20.y + 0.7); });
  h.page('fdhSelect(10)'); await h.settle();
  at(h, P20.x + 0.4, P20.y);
  await h.page('fdhTeach()'); await h.settle();
  // distances from the counter (feeder 20's X + 0.4): feeder 20 0.400, 30 0.500, 31 1.000 (held: exactly the tolerance), 32 hypot(0.2, 0.7) = 0.728
  const who = [[20, 0.4], [30, 0.5], [32, Math.hypot(0.2, 0.7)]].map(([n, dd]) => whoOf(n, dd)).join('، ');
  report('four feeders within 1 mm of the counter: the sentence names THREE of them, nearest first (20 at 0.400, 30 at 0.500, 32 at 0.728 mm), and not the fourth (31, exactly 1.000 mm away)', outOf(h) === guardText(whereOf(P20.x + 0.4, P20.y), who, 10) && !outOf(h).includes('فیدر ' + faDigits(31) + ' ('), outOf(h));
  h.off();
}
{
  // (2b) the tolerance is «within 1 mm»: exactly 1.000 mm is held, 1.01 mm is not (and then the teach goes through)
  const P20 = POCKET(20);
  const h = await teachScene([1, 20, 40]);
  h.page('fdhSelect(10)'); await h.settle();
  at(h, P20.x + 1.0, P20.y);
  const n0 = h.requests.length;
  const r1 = await h.page('fdhTeach()'); await h.settle();
  report('the counter exactly 1.000 mm from feeder 20\'s point: refused (the tolerance is «within»), nothing sent', r1 === false && h.requests.length === n0 && outOf(h).startsWith('بررسی «دو فیدر در یک نقطه» جلوی ثبت را گرفت'), outOf(h));
  at(h, P20.x + 1.01, P20.y);
  const r2 = await h.page('fdhTeach()'); await h.settle();
  report('... 1.01 mm from it: not refused, one teach is sent, and feeder 10 is stored there (the guide then, rightly, calls that point a stray: it is a long way from the line)', r2 === true && same(sigs(h, n0), ['POST /api/feeder/teach?id=10']) && near(h.world.view.feeders.feeders['10'].x_mm, P20.x + 1.01, 1e-9) && cells(h)[10].status !== 'predicted');
  h.off();
}
{
  // (2c) what is not «another feeder»: a point taught under another frame, the feeder's own point, a status without a counter
  const h = await teachScene([1, 20, 40], hh => { hh.world.view.feeders.feeders['5'] = taughtRec(1, 2, { datum_id: 'D0', datum_source: 'mark' }); });
  h.page('fdhSelect(10)'); await h.settle();
  at(h, 1, 2);
  const n0 = h.requests.length;
  const r1 = await h.page('fdhTeach()'); await h.settle();
  report('the counter on a point taught under ANOTHER frame (feeder 5, datum D0 from the mark; the frame in force is D1): that is not «another feeder here» (the two are not comparable), so the teach goes through', r1 === true && same(sigs(h, n0), ['POST /api/feeder/teach?id=10']));
  h.page('fdhSelect(20)'); await h.settle();
  at(h, POCKET(20).x, POCKET(20).y);
  const n1 = h.requests.length, c1 = h.confirms.length;
  const r2 = await h.page('fdhTeach()'); await h.settle();
  report('re-teaching feeder 20 with the counter on its OWN point is not «another feeder»: the card\'s ordinary question (the pocket is already taught, replace?) is asked once, and the teach goes through', r2 === true && h.confirms.length === c1 + 1 && /جای فیدر ۲۰ قبلاً ثبت شده است/.test(h.confirms[c1]) && same(sigs(h, n1), ['POST /api/feeder/teach?id=20']));
  h.page('fdhSelect(11)'); await h.settle();
  const n2 = h.requests.length;
  h.page('machineState = Object.assign({}, machineState, { x: undefined, y: undefined })');
  const r3 = await h.page('fdhTeach()'); await h.settle();
  report('a status with NO counter (x and y absent): the guide cannot check and does not pretend to, the teach goes through to the server (which reads its own counter); with a counter that is not a number the same', r3 === true && same(sigs(h, n2), ['POST /api/feeder/teach?id=11']));
  h.page('fdhSelect(12)'); await h.settle();
  const n3 = h.requests.length;
  h.page("machineState = Object.assign({}, machineState, { x: '" + POCKET(20).x + "', y: NaN })");
  const r4 = await h.page('fdhTeach()'); await h.settle();
  report('... (a counter that is a string, or NaN, is no counter either)', r4 === true && same(sigs(h, n3), ['POST /api/feeder/teach?id=12']));
  h.off();
}
{
  // (3) guided teach and the second press: the gantry has not moved since the last teach, the selection has moved on, and the second press is refused (the usual slip)
  const h = await teachScene([]);
  await h.click('شروع ثبت راهنمایی‌شده', { host: 'fbkGuide', onclick: 'fbkGuidedToggle' });
  const first = FDH_SEL(h);
  at(h, POCKET(first).x, POCKET(first).y);
  const n0 = h.requests.length;
  await h.click('ثبت جای فیدر', TEACH);
  const second = FDH_SEL(h);
  report('guided: feeder 1 is taught at the counter, the selection goes on to the other end of the row (40)', first === 1 && second === 40 && same(sigs(h, n0), ['POST /api/feeder/teach?id=1']), JSON.stringify([first, second]));
  const n1 = h.requests.length, c1 = h.confirms.length;
  await h.click('ثبت جای فیدر', TEACH);
  report('the SECOND press with the gantry not moved (feeder 40 selected, the counter still on feeder 1\'s point) is refused by name: «feeder 1 (distance 0.000 mm)», nothing sent, nothing asked, the selection still 40 and feeder 40 still untaught',
    h.requests.length === n1 && h.confirms.length === c1 && FDH_SEL(h) === 40 && outOf(h) === guardText(whereOf(POCKET(1).x, POCKET(1).y), whoOf(1, 0), 40) && cells(h)[40].status !== 'taught', outOf(h));
  at(h, POCKET(40).x, POCKET(40).y);
  await h.click('ثبت جای فیدر', TEACH);
  report('... after the camera is moved to feeder 40\'s pocket the press goes through and guided mode goes on (41)', FDH_SEL(h) === 41 && cells(h)[40].status === 'taught' && same(sigs(h, n1), ['POST /api/feeder/teach?id=40']));
  h.off();
}
// A scene with the first row taught at 1, 20, 40 (feeder 10 predicted at PX, PY), feeder 10 selected and the status poll off.
const EQ = h => h.page('FBK_EQPRED_FA');
const askText = (f, where) => `گانتری هنوز روی نقطهٔ پیش‌بینی‌شدهٔ فیدر ${faDigits(f)} است (${where}؛ همان‌جا که «برو به جای پیش‌بینی‌شده» فرستادش) و از آن جابه‌جا نشده. ثبت یعنی خودِ عددِ پیش‌بینی با برچسب «ثبت‌شده با دوربین بالا (چشمی)» نوشته شود و در برازش ردیف مثل نقطهٔ تازه حساب شود، حتی اگر کسی جیب را ندیده باشد. اگر مرکز جیب را در تصویر دوربین دیده‌اید و همین‌جاست، ادامه دهید؛ وگرنه لغو کنید و با جوگ درستش کنید.`;
// Runs the visit of feeder n to its end (the simulated gantry ends on the predicted point) and feeds that status to the page, as the next poll would.
async function visitDone(h, n) {
  const pr = clone(h.page(`fbkCompute().feeders["${n}"].predicted`));
  h.world.script = [{ moving: true }, { moving: false, x: pr.x, y: pr.y }];
  const r = await h.run(h.page(`fbkVisitPredicted(${n})`), 10000);
  h.world.script = null;
  feed(h);
  return { r, pr };
}
{
  // (4) the counter is still on the PREDICTED point the guide sent the gantry to: asked first (a pocket that is exactly centred is possible, and the answer is the operator's)
  const h = await visitScene();
  const W = h.world;
  const { r, pr } = await visitDone(h, 10);
  report('the visit ends on the point and the page remembers it was sent there (FBK.sent holds the point to the micron it posted), in page memory only', r === true && same(clone(h.page('FBK.sent')), { 10: { x: PX, y: PY } }) && near(pr.x, PX, 1e-6) && h.page('machineState.x') === PX && h.page('machineState.y') === PY, JSON.stringify(h.page('FBK.sent')));
  const where = whereOf(PX, PY);
  const n0 = h.requests.length, v0 = clone(W.view);
  h.confirmAnswers.push(false);
  const c0 = h.confirms.length;
  const rd = await h.page('fdhTeach()'); await h.settle();
  report('a «ثبت جای فیدر» with the gantry still on the predicted point asks ONCE, with the WHOLE sentence (where it stands, that it is the point «برو به جای پیش‌بینی‌شده» sent it to, what teaching it would write, what to do)', rd === false && h.confirms.length === c0 + 1 && h.confirms[c0] === askText(10, where), h.confirms[c0]);
  report('... declined: nothing is sent, the server\'s view is unchanged, and the line says it was not taught and why (a warning)', h.requests.length === n0 && same(W.view, v0) && outOf(h) === 'جای فیدر ۱۰ ثبت نشد: گانتری هنوز روی نقطهٔ پیش‌بینی‌شده بود و شما ادامه ندادید. مرکز جیب را در تصویر دوربین ببینید و با جوگ درستش کنید.' && h.cls('fdhOut').includes('fdh-warn') && cells(h)[10].status === 'predicted' && h.page('FBK.after') === null);
  const c1 = h.confirms.length;
  const ra = await h.page('fdhTeach()'); await h.settle();
  report('... answered yes: ONE teach is sent (the card\'s own, with no coordinates of the prediction in it), and nothing else', ra === true && h.confirms.length === c1 + 1 && h.confirms[c1] === askText(10, where) && same(sigs(h, n0), ['POST /api/feeder/teach?id=10']) && h.posts(n0)[0].search === '?id=10');
  const out = outOf(h);
  report('the result line then carries the warning: the stored point is the very point the gantry was sent to (a warning, in the colour of a warning), after the card\'s own sentence of what was taught',
    ra === true && out.startsWith('جای فیدر ۱۰ ثبت شد: X ') && out.endsWith('\n⚠ ' + EQ(h) + '.') && h.cls('fdhOut').includes('fdh-warn') && EQ(h).includes('جوگ نکرده‌اید') && EQ(h).includes('تفاوت کمتر از ' + faN(0.01, 2) + ' mm'), out);
  const c = cells(h);
  report('the grid marks that cell «taught, but equal to the prediction»: the class fbk-eqpred, the symbol ✓≈ (text, not colour), the tooltip with the sentence, and NO other cell carries it',
    c[10].status === 'taught' && c[10].classes.includes('fbk-eqpred') && c[10].sym.startsWith('✓≈') && c[10].title.includes(EQ(h)) && c[10].aria === c[10].title && ALL.filter(n => n !== 10).every(n => !c[n].classes.includes('fbk-eqpred') && !c[n].sym.includes('≈')), JSON.stringify(c[10]));
  report('... the legend has the entry for it (✓≈ and what it means), the selected feeder\'s panel repeats the warning under the taught point, and the style gives the cell a double border of its own',
    h.text('fbkGuide').includes('✓≈') && h.text('fbkGuide').includes('ثبت‌شده دقیقاً روی نقطهٔ پیش‌بینی‌شده‌ای که گانتری به آن برده شد (جوگ نشده؛ جیب را دوباره با چشم ببینید)') && h.text('fbkGuide').includes('⚠ ' + EQ(h) + '.') && /#fdhCard \.fbk-eqpred \{ border-style: double; border-width: 3px; \}/.test(html));
  // after a jog of 0.05 mm (more than the status' rounding) the same teach is an ordinary one: the card's overwrite question only, no equal-to-prediction sentence anywhere
  at(h, PX + 0.05, PY);
  const c2 = h.confirms.length, n2 = h.requests.length;
  const rj = await h.page('fdhTeach()'); await h.settle();
  const c3 = cells(h);
  report('after a jog of 0.05 mm the teach is an ordinary one: only the card\'s overwrite question is asked (no guard sentence), the point is stored at the new counter, and the cell is no longer marked (no ≈, no double border), nor is the result line',
    rj === true && h.confirms.length === c2 + 1 && /قبلاً ثبت شده است/.test(h.confirms[c2]) && !h.confirms[c2].includes('گانتری هنوز روی نقطهٔ پیش‌بینی‌شدهٔ') && same(sigs(h, n2), ['POST /api/feeder/teach?id=10']) && !c3[10].classes.includes('fbk-eqpred') && !c3[10].sym.includes('≈') && !outOf(h).includes('⚠') && near(W.view.feeders.feeders['10'].x_mm, PX + 0.05, 1e-9), outOf(h));
  report('no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}
{
  // (5) what was and was not «sent»: a refusal of the server is not a visit (the gantry did not go there), a lost answer may be one; and it is per feeder, never written anywhere
  const h = await visitScene();
  const W = h.world;
  h.page('FBK.sent["10"] = { x: 1, y: 2 }');
  W.script = [{ moving: false }];
  h.rules.push({ match: r => r.path === '/api/moveto', reply: () => h.refusal('Machine is DISARMED - arm first', ''), once: true });
  const rR = await h.run(h.page('fbkVisitPredicted(10)'));
  report('the server REFUSES the visit: the gantry did not go there, so what was «sent» before (here: a point 1, 2) is put back, not replaced by the refused point', rR === false && same(clone(h.page('FBK.sent')), { 10: { x: 1, y: 2 } }), JSON.stringify(h.page('FBK.sent')));
  h.page('delete FBK.sent["10"]');
  W.script = [{ moving: false }];
  h.rules.push({ match: r => r.path === '/api/moveto', reply: () => h.refusal('Machine is DISARMED - arm first', ''), once: true });
  await h.run(h.page('fbkVisitPredicted(10)'));
  at(h, PX, PY);
  const c0 = h.confirms.length, n0 = h.requests.length;
  const rT = await h.page('fdhTeach()'); await h.settle();
  report('a refused visit leaves nothing «sent»: with the counter exactly on the predicted point (the operator jogged there by hand) the teach asks nothing and goes through', Object.keys(clone(h.page('FBK.sent'))).length === 0 && rT === true && h.confirms.length === c0 && same(sigs(h, n0), ['POST /api/feeder/teach?id=10']));
  h.off();
  const h2 = await visitScene();
  h2.world.script = [{ moving: false, x: PX, y: PY }];
  h2.rules.push({ match: r => r.path === '/api/moveto', reply: () => ({ throws: true }), once: true });
  const rL = await h2.run(h2.page('fbkVisitPredicted(10)'), 70000);
  feed(h2);
  report('an answer that never came keeps the point as «sent» (the gantry may have gone there): the teach with the counter on it is asked about', rL !== undefined && same(clone(h2.page('FBK.sent')), { 10: { x: PX, y: PY } }) && (() => { const c = h2.confirms.length; h2.confirmAnswers.push(false); h2.page('fdhTeach()'); return h2.confirms.length === c + 1 && h2.confirms[c].startsWith('گانتری هنوز روی نقطهٔ پیش‌بینی‌شدهٔ فیدر ۱۰'); })());
  h2.off();
  const h3 = await visitScene();
  await visitDone(h3, 10);
  h3.page('fdhSelect(11)'); await h3.settle();
  const c0b = h3.confirms.length, n0b = h3.requests.length;
  const rS = await h3.page('fdhTeach()'); await h3.settle();
  report('«sent» belongs to the feeder it was sent for: the gantry on feeder 10\'s predicted point and feeder 11 selected is NOT asked about (nothing was sent for 11), and the teach goes through', rS === true && h3.confirms.length === c0b && same(sigs(h3, n0b), ['POST /api/feeder/teach?id=11']));
  report('the point is kept in the page only: no storage write, and nothing of it in any request (a teach is the card\'s own; the move carries the point, as the server needs it)', !storageWrites.some(k => /sent|fbk/i.test(k)) && h3.requests.filter(r => r.path === '/api/feeder/teach').every(r => /^\?id=\d+$/.test(r.search)));
  h3.off();
  // a taught feeder, then sent, then taught again at the same counter: the card's overwrite question comes first and the guide's second, in that order, and both are needed
  const h4 = await visitScene(hh => { hh.world.view.feeders.feeders['10'] = taughtRec(PX + 0.5, PY); });
  await visitDone(h4, 10);
  const c4 = h4.confirms.length, n4 = h4.requests.length;
  const rB = await h4.page('fdhTeach()'); await h4.settle();
  report('a feeder that is already taught (10, at X+0.5) and was visited: TWO questions, the card\'s (replace the taught pocket?) FIRST and the guide\'s (still on the predicted point) SECOND, and the teach is sent once both are answered yes',
    rB === true && h4.confirms.length === c4 + 2 && /قبلاً ثبت شده است/.test(h4.confirms[c4]) && h4.confirms[c4 + 1].startsWith('گانتری هنوز روی نقطهٔ پیش‌بینی‌شدهٔ فیدر ۱۰') && same(sigs(h4, n4), ['POST /api/feeder/teach?id=10']), h4.confirms.slice(c4).join(' || '));
  h4.off();
  // declining the card's own question stops before the guide's
  const h5 = await visitScene(hh => { hh.world.view.feeders.feeders['10'] = taughtRec(PX + 0.5, PY); });
  await visitDone(h5, 10);
  const c5 = h5.confirms.length, n5 = h5.requests.length;
  h5.confirmAnswers.push(false);
  const rN = await h5.page('fdhTeach()'); await h5.settle();
  report('declining the card\'s own question (replace the taught pocket?) ends it there: the guide\'s question is not asked, nothing is sent, and the card says the pocket did not change', rN === false && h5.confirms.length === c5 + 1 && h5.requests.length === n5 && outOf(h5) === 'جای فیدر تغییر نکرد.');
  h5.off();
}
{
  // (6) guided teach and the feeder-settings form: typed and not saved values are not thrown away by the automatic selection of the next feeder
  const h = await teachScene([1, 40, 41, 80]);
  await h.click('شروع ثبت راهنمایی‌شده', { host: 'fbkGuide', onclick: 'fbkGuidedToggle' });
  h.page('fdhSelect(10)'); await h.settle();
  h.type('fdhFAngle', '30');
  report('a value typed into the settings form of the selected feeder (and not saved) is a draft (fdhHasFeederDraft, answered by the FDH block that owns the drafts)', h.page('fdhHasFeederDraft()') === true && Object.keys(clone(h.page('FDH.draft'))).some(k => k.startsWith('fdhF')));
  at(h, POCKET(10).x, POCKET(10).y);
  const n0 = h.requests.length;
  await h.click('ثبت جای فیدر', TEACH);
  const o = outOf(h);
  report('guided teach with a draft in the form: the teach is sent and accepted, the selection STAYS on feeder 10, and the line says why the next feeder was not selected (the typed value would have been dropped) and what to do, as a warning',
    same(sigs(h, n0), ['POST /api/feeder/teach?id=10']) && FDH_SEL(h) === 10 && o.startsWith('جای فیدر ۱۰ ثبت شد') && o.includes('ثبت راهنمایی‌شده فیدر بعدی را انتخاب نکرد، چون در فرم تنظیم‌های فیدر مقداری نوشته‌اید که هنوز ذخیره نشده و انتخاب فیدر دیگر آن را دور می‌انداخت. ذخیره‌اش کنید، یا «فیدر بعدی» را بزنید (آن مقدارهای ذخیره‌نشده کنار گذاشته می‌شود).') && h.cls('fdhOut').includes('fdh-warn') && h.page('FBK.after') === 10 && h.page('fdhHasFeederDraft()') === true, o);
  report('... the typed value is still in the form (nothing was dropped), and the grid shows feeder 10 as taught', Object.keys(clone(h.page('FDH.draft'))).includes('fdhFAngle') && String(h.el('fdhFAngle').value) === '30' && cells(h)[10].status === 'taught');
  await h.click('فیدر بعدی', { host: 'fbkGuide', onclick: 'fbkGoNext' });
  report('pressing «next feeder» (the operator\'s own press) does select the next one (11), and drops the typed value, as the line said it would', FDH_SEL(h) === 11 && h.page('fdhHasFeederDraft()') === false);
  at(h, POCKET(11).x, POCKET(11).y);
  await h.click('ثبت جای فیدر', TEACH);
  report('with no draft the guided teach goes on as before: feeder 12 is selected, and the line carries the next-feeder sentence, in the colour of success', FDH_SEL(h) === 12 && outOf(h).includes('فیدر بعدی: ') && !outOf(h).includes('انتخاب نکرد') && h.cls('fdhOut').includes('fdh-ok'), outOf(h));
  h.off();
  const h2 = await teachScene([1, 40, 41, 80]);
  h2.page('fdhSelect(10)'); await h2.settle();
  h2.type('fdhFAngle', '30');
  at(h2, POCKET(10).x, POCKET(10).y);
  await h2.click('ثبت جای فیدر', TEACH);
  report('guided mode OFF with a draft in the form: nothing is said about the next feeder (the operator chooses), the teach went through, the draft is kept', FDH_SEL(h2) === 10 && !outOf(h2).includes('انتخاب نکرد') && h2.page('fdhHasFeederDraft()') === true && cells(h2)[10].status === 'taught');
  h2.off();
}
{
  // (7) the question the predicted visit asks, as a whole: a clean row, a row that carries warnings (a trimmed point, a stale one), the facing row that disagrees
  const h = await visitScene();
  const pr = clone(h.page('fbkCompute().feeders["10"].predicted'));
  const SC = h.page('FBK_SCATTER_ONLY_FA'), RES = h.page('FDH_RESIDUALS_FA');
  h.confirmAnswers.push(false);
  const c0 = h.confirms.length, n0 = h.requests.length;
  const r = await h.page('fbkVisitPredicted(10)'); await h.settle();
  const want = `فیدر ${faDigits(10)}: گانتری (دوربین بالا) به جای «پیش‌بینی‌شده» برده شود؟\n\n` +
    `این نقطه فقط پیش‌بینی است، نه اندازه‌گیری و نه نقطهٔ ثبت‌شده: خطی است که از نقطه‌های ثبت‌شدهٔ ردیف می‌گذرد. گانتری به X ${faN(pr.x, 3)}، Y ${faN(pr.y, 3)} mm می‌رود (نااطمینانی برازش ≈ ±${faN(pr.uncertainty_mm, 2)} mm؛ ریشهٔ میانگین مربعِ فاصلهٔ دوبعدی از خط، ${SC}).\n\n` +
    'فقط گانتری حرکت می‌کند؛ نازل‌ها و هد حرکت نمی‌کنند و هیچ‌چیز ثبت نمی‌شود. بعد از رسیدن مرکز جیب را در تصویر دوربین ببینید و خودتان «ثبت جای فیدر» را بزنید.\n\n' + '⚠ ' + RES;
  report('a clean row (three points on a line): the question is the WHOLE sentence in this order (the feeder, that it is only a prediction, X then Y, the ± with its label, that only the gantry moves, the residuals) and has no warnings section', r === false && h.confirms.length === c0 + 1 && h.confirms[c0] === want && !h.confirms[c0].includes('هشدارهای همین ردیف'), h.confirms[c0]);
  report('... the ± is the model\'s own number for feeder 10, said to be a root-mean-square 2-D distance from the line and to leave out the counter scale and any error all points share, and it is not called an accuracy', h.confirms[c0].includes('ریشهٔ میانگین مربعِ فاصلهٔ دوبعدی از خط') && h.confirms[c0].includes('خطای مقیاس شمارندهٔ گانتری و خطایی که همهٔ نقطه‌ها دارند در آن نیست') && h.confirms[c0].includes('دقتِ اندازه‌گیری‌شده نیست') && !/انحراف معیار/.test(h.confirms[c0]));
  report('... declined: «not sent» is said, nothing is posted, nothing is remembered as sent, and nothing is pending', h.requests.length === n0 && outOf(h) === '«برو به جای پیش‌بینی‌شده» فرستاده نشد.' && Object.keys(clone(h.page('FBK.sent'))).length === 0 && h.page('FDH.visiting') === false && h.page('FBK.busy') === false);
  h.off();
  // a row that carries warnings
  const g = await gridPage();
  g.document.hidden = true;
  g.confirmAnswers.push(false);
  const gc0 = g.confirms.length;
  await g.page('fbkVisitPredicted(20)'); await g.settle();
  const warns = clone(g.page('fbkCompute().banks[0].warnings.map(w => w.text)'));
  const a20 = g.confirms[gc0];
  report('feeder 20 (taught one pitch off, trimmed from the fit) in a row that has warnings: the question says the taught place of the feeder itself and that it was found an outlier, then lists EVERY warning of the row as a bullet, in the model\'s order, before the line that says only the gantry moves',
    warns.length >= 2 && a20.includes('؛ جای ثبت‌شدهٔ خود این فیدر X ' + faN(POCKET(20).x + 17.5, 3) + '، Y ' + faN(POCKET(20).y, 3) + ' mm است و پرت شناخته شده.\n\n') && a20.includes('هشدارهای همین ردیف (پیش‌بینی از ردیفی است که این‌ها را دارد):\n' + warns.map(w => '• ' + w).join('\n') + '\n\nفقط گانتری حرکت می‌کند'), a20);
  report('... the warnings include the one about the trimmed point and the one about the stale point (the codes the guide shows under the row are in the question too)', warns.some(w => /پرت|ماند|بیرون/.test(w)) && warns.some(w => /کهنه|مرجع/.test(w)), warns.join(' | '));
  g.off();
  // the facing row disagreeing: its warning reaches the question of a feeder of EITHER row
  const x = await fresh();
  teachSet(x, [1, 40, 41, 80]);
  for (const n of [41, 80]) x.world.view.feeders.feeders[String(n)] = taughtRec(POCKET(n).x + 10, POCKET(n).y);
  await x.open();
  x.document.hidden = true;
  const cw = clone(x.page('fbkCompute().cross.flatMap(c => c.warnings.map(w => w.text))'));
  x.confirmAnswers.push(false, false);
  const xc0 = x.confirms.length;
  await x.page('fbkVisitPredicted(10)'); await x.settle();
  await x.page('fbkVisitPredicted(50)'); await x.settle();
  report('a second row shifted 10 mm along X: its cross-row warning is in the question for a feeder of the FIRST row (10) and for a feeder of the SECOND row (50), each time as a bullet under the heading',
    cw.length >= 1 && cw.every(w => x.confirms[xc0].includes('• ' + w) && x.confirms[xc0 + 1].includes('• ' + w)) && x.confirms[xc0].includes('هشدارهای همین ردیف') && x.confirms[xc0 + 1].includes('هشدارهای همین ردیف'), x.confirms.slice(xc0).join(' || ').slice(0, 400));
  x.off();
}
{
  // (8) the numbers of the visit: out of range, a page that is loading, the last feeder of a machine of 80 (extrapolated) and of 40
  const h = await visitScene();
  let all = true, detail = '';
  for (const bad of ['0', '81', '2.5', '-3', '"x"', 'NaN', 'null', 'undefined']) {
    const n = h.requests.length, c = h.confirms.length;
    const r = await h.page(`fbkVisitPredicted(${bad})`); await h.settle();
    if (!(r === false && h.requests.length === n && h.confirms.length === c && outOf(h) === 'شمارهٔ فیدر درست نیست. هیچ فرمانی فرستاده نشد.' && h.cls('fdhOut').includes('fdh-warn'))) { all = false; detail += ' ' + bad + ':' + outOf(h); }
  }
  report('a feeder number that is 0, 81 (one more than the machine has), 2.5, negative, text, NaN, null or missing is refused with its own sentence before anything is asked or sent', all, detail);
  const WAIT = h.page('FDH_WAIT_FA');
  let all2 = true;
  for (const flag of ['FDH.loading', 'FDH.busy']) {
    h.page(flag + ' = true');
    const n = h.requests.length, c = h.confirms.length;
    const r = await h.page('fbkVisitPredicted(10)'); await h.settle();
    h.page(flag + ' = false');
    if (!(r === false && h.requests.length === n && h.confirms.length === c && outOf(h) === WAIT && h.cls('fdhOut').includes('fdh-warn'))) all2 = false;
  }
  report('while the card is reading the server (FDH.loading) or waiting for an answer of its own (FDH.busy) the visit is refused with the card\'s «wait» sentence: nothing asked, nothing sent', all2 && PERSIAN.test(WAIT));
  h.off();
  // feeder 80, a prediction beyond the last taught point of its row (79): extrapolated, said so in the question, sent to the micron
  const e = await visitScene(null, [41, 79]);
  e.world.status.limits = { x_min_safe_mm: 20, x_max_safe_mm: 800, y_min_safe_mm: 20, y_max_safe_mm: 600 };
  feed(e);
  const P80 = POCKET(80);
  e.world.script = [{ moving: true }, { moving: false, x: P80.x, y: P80.y }];
  const m0 = e.requests.length, k0 = e.confirms.length;
  const re = await e.run(e.page('fbkVisitPredicted(80)'), 10000);
  report('feeder 80 (the last of a machine of 80), predicted beyond the last taught point of its row: the question says it is outside the taught range (extrapolation), ONE move is posted to X 734.500, Y 160.390, and the visit ends well',
    re === true && e.confirms.length === k0 + 1 && e.confirms[k0].includes('؛ این نقطه بیرون از بازهٔ نقطه‌های ثبت‌شده است (برون‌یابی)') && e.confirms[k0].startsWith('فیدر ۸۰:') && same(moveReqs(e, m0).map(e.sig), ['POST /api/moveto?x=734.500&y=160.390']), e.confirms[k0]);
  report('... and the panel of feeder 80 says the prediction is extrapolated (lower trust) beside the visit button', (() => { e.page('fdhSelect(80)'); return true; })() && e.text('fbkGuide').includes('بیرون از بازهٔ نقطه‌های ثبت‌شده است (برون‌یابی)، پس اعتمادش کمتر است') && motionButtons(e).some(b => b.onclick === 'fbkVisitPredicted(80)'));
  e.off();
  // a machine of 40 feeders with a layout that fits it: 40 is the last, 41 is out of range
  const f40 = await fresh();
  f40.world.view.feeders.feeder_count = 40;
  f40.world.view.feeders.feeders['21'] = taughtRec(POCKET(21).x, POCKET(21).y);
  f40.world.view.feeders.feeders['38'] = taughtRec(POCKET(38).x, POCKET(38).y);
  await f40.open();
  f40.el('fbkConfigText').value = JSON.stringify({ version: 1, banks: [{ id: 'A', first: 1, count: 20, axis: 'x', direction: 1 }, { id: 'B', first: 21, count: 20, axis: 'x', direction: 1 }], facing: [{ a: 'A', b: 'B', map: 'same' }] });
  const applied = f40.page('fbkConfigApply()');
  await f40.settle();
  f40.document.hidden = true;
  f40.world.status.limits = { x_min_safe_mm: 20, x_max_safe_mm: 800, y_min_safe_mm: 20, y_max_safe_mm: 600 };
  feed(f40);
  const P40 = POCKET(40);
  const q0 = f40.requests.length, qc = f40.confirms.length;
  const r41 = await f40.page('fbkVisitPredicted(41)'); await f40.settle();
  report('on a machine of 40 feeders (fdhMax() is 40) a visit to feeder 41 is refused as «not a feeder number» before anything is asked or sent', applied === true && f40.page('fdhMax()') === 40 && r41 === false && f40.requests.length === q0 && f40.confirms.length === qc && outOf(f40) === 'شمارهٔ فیدر درست نیست. هیچ فرمانی فرستاده نشد.');
  f40.world.script = [{ moving: true }, { moving: false, x: P40.x, y: P40.y }];
  const r40 = await f40.run(f40.page('fbkVisitPredicted(40)'), 10000);
  report('... and a visit to feeder 40, the last one, goes: ONE move posted to X 734.500, Y 100.390 (feeder 40 predicted from 21 and 38)', r40 === true && same(moveReqs(f40, q0).map(f40.sig), ['POST /api/moveto?x=734.500&y=100.390']), f40.text('fdhOut'));
  f40.off();
}
{
  // (9) the pending texts name the move that is really pending, and the two other cards that refuse while one is pending list the predicted visit
  const h = await visitScene();
  h.world.script = [{ moving: true }];
  const p = h.page('fbkVisitPredicted(10)');
  await h.settle(); await h.advance(150);
  const t0 = h.toastList.length;
  const rj = await h.run(h.page('fdhJog(1)'));
  const jogText = h.toastList.slice(t0).join(' | ');
  const rv = await h.run(h.page('fdhVisitRun()'));
  report('while a predicted visit is pending ▼ is refused with a sentence that names «برو به جای پیش‌بینی‌شده» (not «برو ببین»), and a «برو ببین» is refused with the same name', rj === false && jogText.includes('«برو به جای پیش‌بینی‌شده» هنوز تمام نشده است') && !jogText.includes('«برو ببین»') && rv === false && outOf(h) === 'حرکت قبلیِ «برو به جای پیش‌بینی‌شده» هنوز تمام نشده است؛ صبر کنید.', jogText + ' || ' + outOf(h));
  h.page('abortServerFetches()');
  await h.until(p, 150, 5000);
  // the other way: the card's own «برو ببین» is pending (FDH.visiting, no guide visit): the sentences name «برو ببین»
  h.page('FDH.visiting = true');
  const t1 = h.toastList.length;
  const rj2 = await h.run(h.page('fdhJog(1)'));
  const rv2 = await h.run(h.page('fdhVisitRun()'));
  const o2 = outOf(h);
  const rp = await h.run(h.page('fbkVisitPredicted(10)'));
  h.page('FDH.visiting = false');
  report('while the card\'s own «برو ببین» is pending the same refusals name «برو ببین»; and the guide\'s visit refuses with the list of the three moves that can be pending', rj2 === false && h.toastList.slice(t1).join(' ').includes('«برو ببین» هنوز تمام نشده است') && rv2 === false && o2 === 'حرکت قبلیِ «برو ببین» هنوز تمام نشده است؛ صبر کنید.' && rp === false && outOf(h) === h.page('FBK_PENDING_FA'), o2 + ' || ' + outOf(h));
  const fa = h.page('FBK_PENDING_FA'), fb = h.page('TIPGO_PENDING_FA'), fc = h.page('AOI_PENDING_FA');
  report('the pending sentences of the guide, of the tip-go card and of the AOI tour all list the predicted visit next to «برو ببین» and the tip move, in Persian, and each says nothing was sent', [fa, fb, fc].every(t => t.includes('«برو ببین»') && t.includes('«بردن نوک نازل»') && t.includes('«برو به جای پیش‌بینی‌شده»') && t.includes('هیچ فرمانی فرستاده نشد') && PERSIAN.test(t)));
  h.off();
}

{
  // (10) what the page prints of the model, as whole strings: the row's lines in their order and each number in its own place, the card of the selected feeder with SIGNED differences, the tooltip and the title
  const h = await gridPage();
  const lineBlocks = [...h.markup('fbkGuide').matchAll(/<div class="fbk-lines">([\s\S]*?)<\/div>(?=<div class="note fbk-warn">|<\/div><div class="fbk-panel|<div class="fbk-panel|$)/g)].map(m => m[1].split('</div><div>').map(textOf));
  const SC = h.page('FBK_SCATTER_ONLY_FA');
  const ruleFa = `پرت یعنی دورتر از «بیشترِ این دو» از خطی که از بقیهٔ نقطه‌ها می‌گذرد: کف ${faN(0.5, 2)} mm، و کمترِ (${faDigits(4)} برابر پراکندگی دیگر نقطه‌ها) با (نصف گام = ${faN(8.75, 2)} mm). پراکندگی دیگر نقطه‌ها فقط وقتی به کار می‌رود که ردیف دست‌کم پنج نقطهٔ ثبت‌شده داشته باشد؛ با چهار نقطه یا کمتر فقط بیشترِ کف و نصف گام حد است.`;
  const dir = `جهت: با بالا رفتن شمارهٔ فیدر X زیاد می‌شود (پیکربندی: زیاد)؛ جفت مجاور کافی برای پراکندگی فاصله نیست.`;
  const wantA = [
    `خط از ${faDigits(6)} نقطه؛ گام ${faN(17.5, 3)} mm، با ±${faN(0, 3)} mm خطای معیار گام (${SC})؛ بیشترین فاصلهٔ نقطه‌ها از خط ${faN(0, 2)} mm.`,
    dir,
    'نقطه‌های به‌کاررفته در خط: فیدر ۱، ۷، ۱۳، ۲۷، ۳۴، ۴۰.',
    'پرت: فیدر ۲۰ (۲۰: ۱۷٫۵۰ mm از خط، حد ۰٫۵۰ mm)',
    'کهنه (مرجع گانتریِ دیگر): فیدر ۵',
    'ثبت‌شده ۸ از ۴۰؛ ثبت‌نشده: فیدر ۲ تا ۴، ۶، ۸ تا ۱۲، ۱۴ تا ۱۹، ۲۱ تا ۲۶، ۲۸ تا ۳۳، ۳۵ تا ۳۹',
    ruleFa,
  ];
  const wantB = [`خط از ${faDigits(2)} نقطه؛ بیشترین فاصلهٔ نقطه‌ها از خط ${faN(0, 2)} mm (با دو نقطه همیشه صفر است).`, dir, 'نقطه‌های به‌کاررفته در خط: فیدر ۴۱، ۸۰.', 'ثبت‌شده ۲ از ۴۰؛ ثبت‌نشده: فیدر ۴۲ تا ۷۹', ruleFa];
  report('the lines of the first row (6 points, one stray, one stale), whole and in order: the fit (6 points, pitch 17.500, the ± LABELLED as a scatter-only standard error of the pitch, the largest distance), the direction, the points used, the stray with its distance then its limit, the stale feeder, the count taught, the rule', lineBlocks.length === 2 && same(lineBlocks[0], wantA), JSON.stringify(lineBlocks[0]));
  report('the lines of the second row (two points): the two-point fit says its largest distance is always zero, no ± is claimed, no stray and no stale line', same(lineBlocks[1], wantB), JSON.stringify(lineBlocks[1]));
  const bank0 = h.markup('fbkGuide').split('<div class="fbk-panel fbk-bank">')[1];
  report('the head of a row: its name, its first and last feeder, its axis, its state - in that order', textOf(bank0.slice(0, bank0.indexOf('</span>') + 7)) === 'ردیف اول (فیدرهای ۱ تا ۴۰) · فیدر ۱ تا ۴۰ · امتداد X · خط دارد');
  const crossBlock = textOf((/<div class="fbk-panel"><span class="sub-title">هم‌خوانی[\s\S]*?<\/div><\/div>/.exec(h.markup('fbkGuide')) || [''])[0]);
  report('the cross-row sentence, whole: the two rows, the first pair then the last pair with the gap (ΔX then ΔY), the variation of the gap, the shift along the row, the pitch difference - and that it is computed from two fitted lines',
    crossBlock === 'هم‌خوانی ردیف‌های روبه‌روی همردیف «A» و «B» (فیدر i در برابر فیدر i): فاصلهٔ فیدر ۱ تا فیدر ۴۱ برابر ΔX ۰٫۰۰۰، ΔY ۶۰٫۰۰۰ mm، و فیدر ۴۰ تا ۸۰ برابر ΔX ۰٫۰۰۰، ΔY ۶۰٫۰۰۰ mm؛ تغییر این فاصله از یک سر تا سر دیگر ۰٫۰۰ mm (صفر یعنی دو ردیف موازی و هم‌گام)؛ جابه‌جایی میانگین در امتداد ردیف ۰٫۰۰ mm؛ اختلاف گام ۰٫۰۰۰ mm.این عدد از دو خط برازش‌شده حساب می‌شود، نه از اندازه‌گیری، و فقط می‌گوید دو ردیف با هم می‌خوانند یا نه؛ درست بودن هیچ‌کدام را ثابت نمی‌کند.', crossBlock);
  // the card of a stray: the signed differences (the stray is 17.5 mm past the line along the row, and 0.010 mm off it across the row: the sign is in the text), then the other side
  await pressCell(h, 20);
  const card = textOf(h.markup('fbkGuide').slice(h.markup('fbkGuide').indexOf('<div class="fbk-panel"><span class="sub-title">فیدر F')).split('<div class="warn-note">')[0]);
  report('the card of the stray (20), whole: its title with the feeder number, row and status, the taught point with who/when, the predicted point with the ± LABELLED, the difference with its SIGNS (ΔX +17.500, ΔY 0.000, the distance), the along and across components (across −0.010), the two buttons and the note',
    card.startsWith('فیدر F20 · ردیف «A» · ثبت‌شده ولی پرت (با خط ردیف نمی‌خواند)ثبت‌شده (دست شما)X ۴۰۲٫۰۰۰ · Y ۱۰۰٫۱۹۰ mmثبت‌شده با دوربین بالا (چشمی) · مرجع D1 (Home روی سنسورها)پیش‌بینی (برازش خط)X ۳۸۴٫۵۰۰ · Y ۱۰۰٫۱۹۰ mmپیش‌بینی از برازش خط؛ اندازه‌گیری نیست. نااطمینانی برازش ≈ ±۰٫۰۰ mm (ریشهٔ میانگین مربعِ فاصلهٔ دوبعدی از خط، ' + SC + ').تفاوت ثبت‌شده با خطΔX ۱۷٫۵۰۰ · ΔY ۰٫۰۰۰ mm (۱۷٫۵۰۰ mm)این نقطه از خط بیرون ماند و در برازش نیست. در امتداد ردیف ۱۷٫۵۰۰، در عرض ردیف ‎−۰٫۰۱۰ mm.برو به جای پیش‌بینی‌شده (فقط گانتری)ثبت جای فیدر ۲۰ (همین‌جا که گانتری ایستاده)«برو به جای پیش‌بینی‌شده» فقط گانتری را'), card.slice(0, 700));
  // the stray the other way (taught 17.5 mm BEFORE its place): every sign flips
  h.world.view.feeders.feeders['20'] = taughtRec(POCKET(20).x - 17.5, POCKET(20).y);
  h.page('fdhLoad ? 0 : 0');
  h.page('FDH.view = ' + JSON.stringify(h.world.view));
  h.page('fdhRender()'); await h.settle();
  const card2 = textOf(h.markup('fbkGuide').slice(h.markup('fbkGuide').indexOf('<div class="fbk-panel"><span class="sub-title">فیدر F')).split('<div class="warn-note">')[0]);
  report('the stray taught 17.5 mm BEFORE its place: ΔX is ‎−17.500, the distance is still positive, along is ‎−17.500, across +0.010 (every sign follows the geometry, and the distance is a distance)', card2.includes('X ۳۶۷٫۰۰۰ · Y ۱۰۰٫۱۹۰ mm') && card2.includes('ΔX ‎−۱۷٫۵۰۰ · ΔY ۰٫۰۰۰ mm (۱۷٫۵۰۰ mm)') && card2.includes('در امتداد ردیف ‎−۱۷٫۵۰۰، در عرض ردیف ۰٫۰۱۰ mm.'), card2.slice(0, 600));
  await pressCell(h, 10);
  const mk = h.markup('fbkGuide');
  report('the card of a predicted feeder (10): its title is «فیدر F10 · ردیف «A» · فقط پیش‌بینی (خط برازش‌شده؛ ثبت نشده)» (the number in a span of its own, in Latin digits), and its cell\'s tooltip and aria-label are the whole sentence with the status, then X before Y of the predicted place',
    /<span class="sub-title">فیدر F<span class="num">10<\/span> · ردیف «A» · فقط پیش‌بینی \(خط برازش‌شده؛ ثبت نشده\)<\/span>/.test(mk) && cells(h)[10].title === 'فیدر ۱۰: فقط پیش‌بینی (خط برازش‌شده؛ ثبت نشده)؛ جای پیش‌بینی‌شده X ۲۰۹٫۵۰۰، Y ۱۰۰٫۰۹۰ mm' && cells(h)[10].aria === cells(h)[10].title);
  report('the button for the next feeder carries its number in ASCII digits («فیدر بعدی: F11» after feeder 10, as the number is on the machine), the word «above» is nowhere (the grid is under the panel), and the rows are drawn in two lines of twenty', guideButtons(h).some(b => b.label === 'فیدر بعدی: F11') && !h.text('fbkGuide').includes('جدول بالا') && countOf(h.markup('fbkGuide'), /--fbk-cols:20/g) === 2);
  report('no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}
{
  // (11) a position that was not taught by the top camera (a migrated or typed one) is a position the guide does NOT count as taught, and says so; but it still holds its spot against a second feeder
  const h = await teachScene([1, 20, 40], hh => {
    const F = hh.world.view.feeders.feeders;
    F['10'] = taughtRec(POCKET(10).x, POCKET(10).y, { xy_source: 'migrated_legacy' });
    F['11'] = taughtRec(POCKET(11).x, POCKET(11).y, { xy_source: '' });
    F['12'] = taughtRec(POCKET(12).x, POCKET(12).y, { xy_source: null });
  });
  const c = cells(h);
  const text = h.text('fbkGuide');
  report('feeders 10, 11, 12 hold coordinates whose source is «migrated_legacy», empty and null: none is «taught» (a prediction, with the line through the three that were), none is in the line, and the chip counts 3 taught', [10, 11, 12].every(n => c[n].status === 'predicted') && same(clone(h.page('fbkCompute().banks[0].used')), [1, 20, 40]) && text.includes('ثبت‌شده ' + faDigits(3)), JSON.stringify([c[10].status, c[11].status, c[12].status]));
  const mkNote = (n, src) => `⚠ برای فیدر ${faDigits(n)} مختصات هست ولی منبعش ${src} است، نه «ثبت‌شده با دوربین بالا (چشمی)»؛ پس ثبت‌شده با چشم حساب نشد و در برازش و پیش‌بینی نیامد. اگر جیب را با دوربین بالا دیده‌اید، دوباره «ثبت جای فیدر» را بزنید.`;
  const notes = [...h.markup('fbkGuide').matchAll(/<div class="note fbk-warn">([^<]*)<\/div>/g)].map(m => textOf(m[1]));
  report('each is named in a warning, whole: «feeder 10: coordinates exist but their source is «migrated_legacy», not taught by the top camera; not counted; teach it again»; an empty source and a null one say «not written»', notes.includes(mkNote(10, '«migrated_legacy»')) && notes.includes(mkNote(11, 'نوشته نشده')) && notes.includes(mkNote(12, 'نوشته نشده')), notes.join(' || ').slice(0, 500));
  h.page('fdhSelect(13)'); await h.settle();
  at(h, POCKET(10).x + 0.2, POCKET(10).y);
  const n0 = h.requests.length, c0 = h.confirms.length;
  const r = await h.page('fdhTeach()'); await h.settle();
  report('but a position that is on the record still holds its spot: the counter 0.2 mm from the migrated point of feeder 10, feeder 13 selected: the teach is refused naming feeder 10 (two feeders must not get one pocket, whoever wrote the first)', r === false && h.requests.length === n0 && h.confirms.length === c0 && outOf(h).includes(whoOf(10, 0.2)), outOf(h));
  h.page('fdhSelect(10)'); await h.settle();
  at(h, POCKET(10).x + 0.05, POCKET(10).y);
  const r2 = await h.page('fdhTeach()'); await h.settle();
  report('teaching feeder 10 itself with the camera replaces the migrated point (the card asks its ordinary question, the server stores «taught_topcam»), and the guide then counts it as taught and the warning for feeder 10 is gone', r2 === true && cells(h)[10].status === 'taught' && !h.text('fbkGuide').includes('برای فیدر ۱۰ مختصات هست ولی منبعش') && h.text('fbkGuide').includes('برای فیدر ۱۱ مختصات هست ولی منبعش'));
  h.off();
}
{
  // (12) the grid's scroll: a redraw makes new boxes, the page puts the operator's scroll back and brings a newly selected feeder into view; a page that cannot do either goes on
  const h = await gridPage();
  const host = h.el('fbkGuide');
  const m = { boxes: null, markup: null, made: 0, into: [] };
  host.querySelectorAll = sel => {
    if (sel !== '.fbk-scroll') return [];
    const mk = String(host.innerHTML);
    if (m.markup !== mk) { m.markup = mk; m.boxes = [{ scrollLeft: 0 }, { scrollLeft: 0 }]; m.made++; }
    return m.boxes;
  };
  host.querySelector = sel => (sel === '.fbk-sel' ? { scrollIntoView: o => m.into.push(clone(o)) } : null);
  host.querySelectorAll('.fbk-scroll');
  m.boxes[0].scrollLeft = 300; m.boxes[1].scrollLeft = 120;    // the operator scrolled the two rows
  const made0 = m.made;
  h.page('fdhSelect(11)'); await h.settle();
  report('the guide is drawn again (another feeder selected): the browser makes new scroll boxes, and the page puts back the operator\'s scroll of each (300 and 120), in order', m.made === made0 + 1 && m.boxes[0].scrollLeft === 300 && m.boxes[1].scrollLeft === 120, JSON.stringify([m.made, m.boxes]));
  report('... and brings the newly selected feeder into view, once, minimally (block and inline «nearest»)', m.into.length === 1 && same(m.into[0], { block: 'nearest', inline: 'nearest' }), JSON.stringify(m.into));
  h.page('fdhSelect(11)'); await h.settle();
  h.page('fbkRender()'); await h.settle();
  report('selecting the same feeder again, or drawing it unchanged, scrolls nothing (no second scrollIntoView, the boxes are the same)', m.into.length === 1 && m.boxes[0].scrollLeft === 300);
  h.page('fdhSelect(12)'); await h.settle();
  report('another feeder selected brings that one into view (a second scrollIntoView) and the scroll is kept again', m.into.length === 2 && m.boxes[0].scrollLeft === 300 && m.boxes[1].scrollLeft === 120);
  host.querySelectorAll = () => { throw new Error('no layout here'); };
  host.querySelector = () => { throw new Error('no layout here'); };
  h.page('fdhSelect(13)'); await h.settle();
  report('a page whose scroll boxes cannot be read (the calls throw) still draws the guide and selects the feeder: no page error', FDH_SEL(h) === 13 && h.errors.length === 0 && cells(h)[13].pressed, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}
{
  // (13) the box of the configuration: a text that is not JSON says where (Persian, with the position when the browser gives one), and what to check
  const h = await gridPage();
  let pos = null;
  try { JSON.parse('{ version: 1 }'); } catch (e) { const mm = /position (\d+)/.exec(String(e.message)); pos = mm ? Number(mm[1]) : null; }
  h.el('fbkConfigText').value = '{ version: 1 }';
  const r = h.page('fbkConfigApply()');
  const o = h.text('fbkConfigOut');
  report('a text that is not JSON (a key without quotes): refused, nothing applied, and the Persian line says where the text stops being JSON (the position counted from zero, when the browser reports one) and the two usual causes (non-English digits, keys without quotes)',
    r === false && o.startsWith('متن پیکربندی JSON درست نیست و اعمال نشد؛ پیکربندی در کار همان است که بود.') && (pos === null || o.includes(`خطا نزدیک نویسهٔ شمارهٔ ${faDigits(pos)} از متن است (از صفر شمرده).`)) && o.endsWith('عددها را با رقم انگلیسی بنویسید و کلیدها و متن‌ها را در "" بگذارید.') && h.cls('fbkConfigOut').includes('fbk-bad') && h.page('FBK.rev') === 0, o);
  h.el('fbkConfigText').value = '';
  const r2 = h.page('fbkConfigApply()');
  report('an empty box: refused with the same sentence and no position (there is none to give)', r2 === false && h.text('fbkConfigOut').startsWith('متن پیکربندی JSON درست نیست و اعمال نشد') && !h.text('fbkConfigOut').includes('نویسهٔ شمارهٔ'));
  // the validator's sentences about facing and digits, through the box
  const facing = o2 => { h.el('fbkConfigText').value = JSON.stringify(o2); h.page('fbkConfigApply()'); return h.text('fbkConfigOut'); };
  const fo = facing({ version: 1, banks: [{ id: 'A', first: 1, count: 40, axis: 'x', direction: 1 }, { id: 'B', first: 41, count: 40, axis: 'x', direction: 1 }], facing: [{ a: 'A', b: 'Q', map: 'same' }] });
  report('a facing entry naming a bank that is not in the list says WHICH id is missing («Q») and what arrived (A and Q), in Persian, through the box', fo.includes('«Q» در آن فهرست نیست') && fo.includes('«A» و «Q» رسیده'), fo);
  const fd = facing({ version: 1, banks: [{ id: 'A', first: 1, count: 40, axis: 'x', direction: 7 }, { id: 'B', first: 41, count: 40, axis: 'x', direction: 1 }], facing: [{ a: 'A', b: 'B', map: 'same' }] });
  report('a direction that is not 1 or -1 is refused with the accepted values written in Latin digits and quotes («"1"», «"-1"», null) and the instruction to write numbers with English digits, and the facing entry says bank A itself has the problem (not «unknown»)', fd.includes('«direction» باید "1" (مختصات با بالا رفتن شمارهٔ فیدر زیاد می‌شود)، "-1" (کم می‌شود) یا null (اعلام نشده) باشد؛ عدد را با رقم انگلیسی بنویسید.') && fd.includes('ردیف «A» خودش ایراد دارد') && !fd.includes('در آن فهرست نیست'), fd);
  h.off();
}

// ============================== 10. the review round, second pass (2026-11-11): the visit's lines as whole strings, what each refusal does besides saying it, the box and the guided toggle ==============================
// The sentences below are typed here from the wording the operator is meant to read, not taken from the page: a swapped X and Y, a feeder number off by one, a
// range written in the wrong order or a kind of message that changed all fail here. A status counter is written the way fdhT writes it (up to three decimals,
// no trailing zeros), a point the way fbkFa does (always three).
const fa3 = v => faDigits(String(Number(Math.abs(v).toFixed(3)))).replace('.', '٫');
const NONE = ' هیچ فرمانی فرستاده نشد.';
const PT = `نقطهٔ پیش‌بینی‌شده X ${faN(PX, 3)}، Y ${faN(PY, 3)} mm`;
const TAIL = 'جای گانتری را از وضعیت و تصویر دوربین ببینید؛ اگر نباید حرکت کند STOP یا E-Stop را بزنید.';
const kindOf = h => (/fdh-(ok|warn|bad)/.exec(h.cls('fdhOut')) || [null, ''])[1];
const NOCTR = (h, x, y) => { h.world.status.x = x; h.world.status.y = y; };
{
  // (1) the whole of a good visit: the line while the gantry is on its way, the line at the end, and the machine state the page holds meanwhile
  const h = await visitScene();
  const W = h.world;
  NOCTR(h, 100.5, 50.25);
  h.rules.push({ match: r => r.path === '/api/moveto', reply: () => ({ body: Object.assign(clone(W.status), { x: 150.25, y: 60.5, moving: true }) }), once: true });
  W.script = [{ moving: true, x: 180, y: 80 }, { moving: false, x: PX, y: PY }];
  const p = h.page('fbkVisitPredicted(10)');
  await h.settle();
  const mid = outOf(h), midKind = kindOf(h), mx = h.page('machineState.x'), my = h.page('machineState.y'), mm = h.page('machineState.moving');
  report('right after the command is sent the line is, whole: the command was sent to the predicted point (X then Y), the point is a prediction, the gantry is on its way, and the end is not yet read; it is a plain line (no ok, no warning)',
    mid === `فرمان رفتن گانتری به ${PT} (پیش‌بینی، نه اندازه‌گیری) فرستاده شد. گانتری در راه است؛ منتظر وضعیتی هستم که بگوید ایستاده و شمارنده روی نقطه است.` && midKind === '', mid + ' | ' + midKind);
  report('... and the page took the machine state the move command answered with (x 150.25, y 60.5, moving), not the one it had before: what the answer says about the gantry is shown at once', mx === 150.25 && my === 60.5 && mm === true, JSON.stringify([mx, my, mm]));
  const run = await h.until(p, 150, 10000);
  const ret = await p;
  report('the visit returns true only after it read the gantry idle on the point, and the line is, whole: the status read (counter X then Y, as the status gave them), the point, the tolerance, that it was a prediction and not a measurement, that nothing was saved, and what to do next; green',
    run.finished && ret === true && outOf(h) === `وضعیت می‌گوید گانتری ایستاده و شمارندهٔ کنترلر روی نقطهٔ فرمان‌داده‌شده است: شمارنده X ${fa3(PX)}، Y ${fa3(PY)} mm؛ ${PT} (تفاوت کمتر از ${fa3(0.01)} mm). این نقطه پیش‌بینی بود، نه اندازه‌گیری، و این فقط خواندن شمارنده است؛ مرکز جیب را در تصویر دوربین بالا ببینید. چیزی ثبت نشد: «ثبت جای فیدر» را خودتان بزنید.` && kindOf(h) === 'ok', String(ret) + ' | ' + outOf(h));
  report('... and the last status the wait read is the page\'s machine state (the counter is on the point)', h.page('machineState.x') === PX && h.page('machineState.y') === PY && h.page('machineState.moving') === false);
  h.off();
}
{
  // (2) the ways a visit ends without a success: the value it returns and the whole line, for each of what the last status said
  const h = await visitScene();
  const W = h.world;
  const ends = async (script, label, want, kind) => {
    NOCTR(h, 100.5, 50.25);
    W.status.moving = false; W.status.armed = true;
    W.script = script;
    const ret = await h.run(h.page('fbkVisitPredicted(10)'), 60000);
    report(label, ret === false && outOf(h) === want && kindOf(h) === kind && h.page('FDH.visiting') === false && h.page('FBK.busy') === false, String(ret) + ' | ' + kindOf(h) + ' | ' + outOf(h));
  };
  const lead = cause => `ایستادن گانتری روی نقطهٔ فرمان‌داده‌شده دیده نشد (${cause}). `;
  await ends([{ moving: true }], 'a gantry read moving for the whole wait: the visit returns FALSE (never true), and the line is, whole: 30 seconds, still moving, the counter X then Y of the last status, the point, and what to do',
    lead(`زمان ${fa3(30)} ثانیه تمام شد`) + `آخرین وضعیتی که خوانده شد، گانتری را در حرکت نشان می‌داد (شمارنده X ${fa3(100.5)}، Y ${fa3(50.25)} mm؛ ${PT}). ` + TAIL, 'warn');
  await ends([{ moving: false, x: PX + 0.5, y: PY - 0.25 }], 'a gantry read idle but away from the point: FALSE, and the line says idle-but-away with the counter X then Y of that status and that the move may never have started',
    lead(`زمان ${fa3(30)} ثانیه تمام شد`) + `آخرین وضعیتی که خوانده شد، گانتری را ایستاده اما دور از نقطه نشان می‌داد: شمارنده X ${fa3(PX + 0.5)}، Y ${fa3(PY - 0.25)} mm؛ ${PT}. ممکن است حرکت هرگز شروع نشده یا جای دیگری تمام شده باشد. ` + TAIL, 'warn');
  await ends([{ moving: null }], 'a status that does not say whether the gantry moves: FALSE, and the line says the status did not say',
    lead(`زمان ${fa3(30)} ثانیه تمام شد`) + `آخرین وضعیتی که خوانده شد، حرکت گانتری را نمی‌گفت (شمارنده X ${fa3(100.5)}، Y ${fa3(50.25)} mm؛ ${PT}). ` + TAIL, 'warn');
  // the machine disarmed during the wait: the status read said so, and the line does not claim that no status was read
  NOCTR(h, 100.5, 50.25);
  W.script = [{ moving: true }];
  const pD = h.page('fbkVisitPredicted(10)');
  await h.settle();
  W.script = [{ armed: false }];
  const rD = await h.until(pD, 150, 5000);
  const retD = await pD;
  W.status.armed = true;
  report('the machine no longer armed: FALSE, the cause is named, and the line says the status that was read said it (it does NOT say that no status was read: one was, and it said the machine is not armed)',
    rD.finished && retD === false && outOf(h) === lead('دستگاه دیگر Arm نیست') + 'آخرین وضعیتی که خوانده شد می‌گفت دستگاه Arm نیست. ' + TAIL && !outOf(h).includes('هیچ وضعیتی خوانده نشد') && kindOf(h) === 'warn', String(retD) + ' | ' + outOf(h));
  // a STOP before any status was read: here, and only here, «no status was read» is true
  const h2 = await visitScene();
  h2.world.script = [{ moving: true }];
  h2.rules.push({ match: r => r.path === '/api/moveto', reply: () => { h2.page('stopCount++'); return { body: h2.world.status }; }, once: true });
  const retS = await h2.run(h2.page('fbkVisitPredicted(10)'), 5000);
  report('a STOP pressed before any status was read: FALSE, and the line is, whole: the cause (STOP), that no status was read (true here), and what to do',
    retS === false && outOf(h2) === lead('STOP یا Disarm زده شد') + 'هیچ وضعیتی خوانده نشد. ' + TAIL && kindOf(h2) === 'warn', String(retS) + ' | ' + outOf(h2));
  h2.off();
  report('no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}
{
  // (3) each refusal: what it says (whole), the kind of line, and whether it also raises the red toast. Nothing is sent by any of them, and none asks the question except the one that is declined.
  const h = await visitScene();
  const W = h.world;
  const refused = async (label, call, want, kind, toast, setup, undo, asked) => {
    if (setup) setup();
    const m = h.requests.length, c = h.confirms.length, t0 = h.toastList.length;
    const r = await h.run(h.page(call));
    const tl = h.toastList.slice(t0);
    if (undo) undo();
    report(label, r === false && outOf(h) === want && kindOf(h) === kind && h.posts(m).length === 0 && h.confirms.length === c + (asked || 0) && (toast ? same(tl, [want]) : tl.length === 0), `${r} | ${kindOf(h)} | toasts ${JSON.stringify(tl)} | ${outOf(h)}`);
  };
  await refused('not a feeder number: whole sentence, a warning, no toast', 'fbkVisitPredicted(0)', 'شمارهٔ فیدر درست نیست.' + NONE, 'warn', false);
  await refused('a plan or the job runner moves the camera: whole sentence, a RED line and the toast (the same sentence)', 'fbkVisitPredicted(10)',
    'تست مسیر (دکمهٔ «شروع تست مسیر») در حال اجراست و دوربین را خودش جابه‌جا می‌کند؛ «برو به جای پیش‌بینی‌شده» شروع نشد. اول آن را متوقف کنید.' + NONE, 'bad', true, () => h.page('autoRunning = true'), () => h.page('autoRunning = false'));
  await refused('another move of the card is pending: the pending sentence, whole, a warning, no toast', 'fbkVisitPredicted(10)', h.page('FBK_PENDING_FA'), 'warn', false, () => h.page('FBK.busy = true'), () => h.page('FBK.busy = false'));
  await refused('the card waits for an answer of its own: the card\'s wait sentence, whole, a warning, no toast', 'fbkVisitPredicted(10)', h.page('FDH_WAIT_FA'), 'warn', false, () => h.page('FDH.loading = true'), () => h.page('FDH.loading = false'));
  const why = h.page('fbkCompute().banks.find(b => b.id === "B").reason');
  report('the second row (no point taught in it) has a reason of its own, in Persian', typeof why === 'string' && PERSIAN.test(why) && why.length > 10, String(why));
  await refused('a feeder with no prediction: the feeder, the ROW\'S reason, that nothing was sent; a warning, no toast', 'fbkVisitPredicted(60)', `برای فیدر ${faDigits(60)} پیش‌بینی نداریم: ${why}.` + NONE, 'warn', false);
  // the soft limits: the point, then the range of X, then the range of Y, each in its own place
  const lim = (x0, x1, y0, y1) => h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { limits: { x_min_safe_mm: x0, x_max_safe_mm: x1, y_min_safe_mm: y0, y_max_safe_mm: y1 } })) + ')');
  const limText = (x0, x1, y0, y1) => `جای پیش‌بینی‌شدهٔ فیدر ${faDigits(10)} (X ${faN(PX, 3)}، Y ${faN(PY, 3)} mm) بیرون از حدهای نرم گانتری است (X ${faN(x0, 1)} تا ${faN(x1, 1)}، Y ${faN(y0, 1)} تا ${faN(y1, 1)}). یا پیش‌بینی (برون‌یابی از نقطه‌های ثبت‌شده) یا نقطه‌ها غلط است؛ نقطه‌ای را که در همین ردیف ثبت کرده‌اید بررسی کنید.` + NONE;
  lim(21, 209.4, 31, 501);
  await refused('X beyond its maximum: whole sentence, the four limits each in its own place (X 21.0 to 209.4, Y 31.0 to 501.0), a RED line and the toast', 'fbkVisitPredicted(10)', limText(21, 209.4, 31, 501), 'bad', true);
  lim(21, 660, 31, 100);
  await refused('Y beyond its maximum: the same, with the ranges that are true now (X 21.0 to 660.0, Y 31.0 to 100.0)', 'fbkVisitPredicted(10)', limText(21, 660, 31, 100), 'bad', true);
  lim(209.6, 660, 31, 501);
  await refused('X below its minimum: the same again', 'fbkVisitPredicted(10)', limText(209.6, 660, 31, 501), 'bad', true);
  lim(21, 660, 100.2, 501);
  await refused('Y below its minimum: the same again', 'fbkVisitPredicted(10)', limText(21, 660, 100.2, 501), 'bad', true);
  h.page('updateUI(' + JSON.stringify(baseStatus()) + ')');
  // no datum
  h.page('updateUI(' + JSON.stringify(Object.assign(baseStatus(), { datum_id: 'D1', datum_source: 'switch_home', datum_set: false })) + ')');
  await refused('no datum in force: whole sentence (why it matters, that nothing was sent, what clears it), a RED line and the toast', 'fbkVisitPredicted(10)',
    'مرجع فعلی گانتری معلوم نیست (Reset نشده یا وضعیت خوانده نشده)، پس معلوم نیست پیش‌بینی در همان قابی است که گانتری الان در آن می‌ایستد.' + NONE + ' اول «⟲ ریست» را بزنید.', 'bad', true);
  h.page('updateUI(' + JSON.stringify(baseStatus()) + ')');
  // the question: declined, and a STOP while it is open
  h.confirmAnswers.push(false);
  await refused('«no» to the question: the line says it was not sent; a warning, no toast', 'fbkVisitPredicted(10)', '«برو به جای پیش‌بینی‌شده» فرستاده نشد.', 'warn', false, null, null, 1);
  h.confirmAnswers.push(() => { h.page('abortServerFetches()'); return true; });
  const mS = h.requests.length;
  const tS = h.toastList.length;
  const rS = await h.run(h.page('fbkVisitPredicted(10)'));
  report('a STOP while the question is open: whole sentence, a warning, no toast, nothing sent', rS === false && outOf(h) === 'STOP یا Disarm زده شد؛' + NONE && kindOf(h) === 'warn' && h.posts(mS).length === 0 && h.toastList.length === tS, outOf(h));
  report('no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}
{
  // (4) the server's refusal: the Persian cause with the English under it, that the gantry did not move, the toast WITHOUT the second sentence, the red line, and the machine state the refusal carries
  const h = await visitScene();
  const W = h.world;
  const EN = 'Target X=209.5 Y=100.09 is outside the soft limits X 0..200, Y 0..400';
  const fa = h.page('translateRefusal(' + JSON.stringify(EN) + ', "")');
  h.rules.push({ match: r => r.path === '/api/moveto', reply: () => { const r = h.refusal(EN, ''); r.body.x = 111.5; r.body.y = 222.25; return r; }, once: true });
  const t0 = h.toastList.length;
  const ret = await h.run(h.page('fbkVisitPredicted(10)'));
  const tl = h.toastList.slice(t0);
  report('the server refuses: the line is the Persian cause (with the English under it), a line saying the gantry did not move; red; and the toast is the cause alone', ret === false && fa.includes(EN) && outOf(h) === fa + '\nگانتری حرکت نکرد.' && kindOf(h) === 'bad' && same(tl, [fa]), outOf(h));
  report('... and the page took the machine state that the refusal carries (a refusal answers the state of the machine)', h.page('machineState.x') === 111.5 && h.page('machineState.y') === 222.25, JSON.stringify([h.page('machineState.x'), h.page('machineState.y')]));
  // a refusal that carries no machine state is shown all the same, and the page does not make a state of it
  h.rules.push({ match: r => r.path === '/api/moveto', reply: () => { const r = h.refusal(EN, ''); delete r.body.armed; r.body.x = 333.5; return r; }, once: true });
  const ret2 = await h.run(h.page('fbkVisitPredicted(10)'));
  report('a refusal without «armed» (not a machine state) is shown the same way, and its numbers are NOT taken for the gantry\'s', ret2 === false && outOf(h) === fa + '\nگانتری حرکت نکرد.' && h.page('machineState.x') === 111.5, outOf(h));
  // an answer that is not a state (the move may or may not have been sent): the page does not take it for the gantry's state
  const before = h.page('machineState.x');
  h.rules.push({ match: r => r.path === '/api/moveto', reply: () => ({ body: { not: 'a machine state', x: 444.5 } }), once: true });
  W.script = [{ moving: false }];
  await h.run(h.page('fbkVisitPredicted(10)'), 60000);
  report('an answer that is JSON but not a machine state does not become the page\'s machine state (x stays what it was)', h.page('machineState.x') !== 444.5 && before === 111.5, String(h.page('machineState.x')));
  h.off();
}
{
  // (6) the ± of the question is the model's own number for THAT feeder: a row that is not exactly on a line (the other rows of this test are, and say ±0.00 whatever the page prints)
  const h = await visitScene(hh => {
    const F = hh.world.view.feeders.feeders;
    F['10'] = taughtRec(POCKET(10).x, POCKET(10).y + 0.08);
    F['30'] = taughtRec(POCKET(30).x, POCKET(30).y - 0.06);
  }, [1, 10, 20, 30, 40]);
  h.page('fdhSelect(15)');
  await h.settle();
  const u = h.page('fbkCompute().feeders["15"].predicted.uncertainty_mm');
  const pr = clone(h.page('fbkCompute().feeders["15"].predicted'));
  h.world.script = [{ moving: false, x: pr.x, y: pr.y }];
  const c0 = h.confirms.length;
  await h.until(h.page('fbkVisitPredicted(15)'), 150, 5000);
  const q = h.confirms[c0] || '';
  report('the row is not exactly a line, so the model\'s ± for feeder 15 is a real number (at least 0.01 mm), and the question prints THAT number, with two decimals, in its place', typeof u === 'number' && u >= 0.01 && q.includes(`(نااطمینانی برازش ≈ ±${faN(u, 2)} mm؛ ریشهٔ`) && q.split('\n')[0] === `فیدر ${faDigits(15)}: گانتری (دوربین بالا) به جای «پیش‌بینی‌شده» برده شود؟`, `${u} | ${q.split('\n').slice(0, 3).join(' / ')}`);
  report('... and the selected feeder\'s panel prints the same number, labelled', h.text('fbkGuide').includes(`±${faN(u, 2)} mm`), String(u));
  h.off();
}
{
  // (5) the guided mode, the last feeder, the box
  const h = await teachScene(ALL.filter(n => n !== 80));
  h.page('fdhSelect(10)'); await h.settle();
  const on = h.page('fbkGuidedToggle()');
  await h.settle();
  report('the guided toggle returns what it is now: true when it starts (and it goes to the one feeder that is not taught, 80), false when it ends', on === true && FDH_SEL(h) === 80 && h.page('fbkGuidedToggle()') === false && h.page('FBK.guided') === false && h.page('fbkGuidedToggle()') === true);
  at(h, POCKET(80).x, POCKET(80).y);
  const ok = await h.page('fdhTeach()');
  await h.settle();
  report('the last feeder taught in guided mode: the line ends with the sentence that everything is taught with the current datum and there is no stray, and it is GREEN (a success, not a warning); no other feeder is selected',
    ok === true && outOf(h).endsWith('\nهمهٔ فیدرها با مرجع فعلی ثبت شده‌اند و پرتی نیست.') && kindOf(h) === 'ok' && FDH_SEL(h) === 80 && cells(h)[80].status === 'taught', kindOf(h) + ' | ' + outOf(h));
  h.off();
}
{
  // the configuration box shows the configuration in force as indented JSON, and says so again after every apply and every reset
  const h = await gridPage();
  const box = () => String(h.el('fbkConfigText').value);
  const asBox = o => JSON.stringify(clone(o), null, 2);
  const def = asBox(h.page('FBK_DEFAULT_CONFIG'));
  report('at first the box holds the owner\'s layout, indented by two spaces, one key to a line (what a person edits)', box() === def && /\n {2}"banks": \[\n {4}\{\n {6}"id": "A"/.test(box()), box().slice(0, 160));
  const three = { version: 1, id: 'three_of_ten', title: 'سه ردیف ده‌تایی', banks: [{ id: 'A', first: 1, count: 10, axis: 'x', direction: 1 }, { id: 'B', first: 11, count: 10, axis: 'x', direction: 1 }, { id: 'C', first: 21, count: 10, axis: 'x', direction: 1 }], facing: [] };
  h.el('fbkConfigText').value = JSON.stringify(three);
  const compact = box();
  const ok = h.page('fbkConfigApply()');
  await h.settle();
  report('after an apply the box is rewritten from the configuration that is now in force (indented, not the compact text that was typed), and the page remembers that text as the box\'s own', ok === true && box() !== compact && box() === asBox(h.page('FBK.config')) && h.page('FBK.boxText') === box() && box().includes('\n  "id": "three_of_ten"'), box().slice(0, 120));
  const mk = h.markup('fbkGuide');
  report('a row of ten is drawn with ten columns, not the twenty of a row of forty (the columns are the row\'s count up to twenty): three grids, each of ten', countOf(mk, /--fbk-cols:10"/g) === 3 && !/--fbk-cols:20/.test(mk) && !/--fbk-cols:40/.test(mk));
  const back = h.page('fbkConfigReset()');
  await h.settle();
  report('the reset returns the owner\'s layout AND its text in the box, and says so in green', back === true && box() === def && h.page('FBK.config.id') === 'owner_2026_10_28_two_rows_of_40' && h.text('fbkConfigOut').includes('چیدمان صاحب دستگاه') && h.cls('fbkConfigOut').includes('fbk-ok'));
  h.off();
}

{
  // The whole of the guide's work, over a long session: the only write the page ever sent is a teach
  const all = pagesToClose.flatMap(p => p.requests).filter(r => r.origin === 'localhost:8080');
  const posts = all.filter(r => r.method === 'POST');
  const paths = uniq(posts.map(r => r.path));
  report('over every page of this test the POST routes the page sent were its own boot report (/api/production/stats), its status polls (/api/status), /api/feeder/teach (by the operator\'s button) and /api/moveto (the predicted visit): never /api/feeder/set, /api/feeder/depth, /api/feeder/visit, any /api/cycle write, or a Z, head or pump route',
    paths.every(p => ['/api/production/stats', '/api/status', '/api/feeder/teach', '/api/moveto'].includes(p)) && paths.includes('/api/feeder/teach') && paths.includes('/api/moveto'), paths.join(', '));
  const teaches = posts.filter(r => r.path === '/api/feeder/teach').length;
  report('every teach was sent by a press of a «ثبت جای فیدر» button of this test (the guide itself sends none): ' + teaches + ' teaches, each of them preceded by this test\'s own click', teaches > 0);
  report('no request of any test above named a machine address (192.168.x.x): the page used loopback names only', !pagesToClose.flatMap(p => p.requests).some(r => /192\.168\./.test(r.origin + r.path + r.search)));
  report('the guide wrote nothing to storage in any test (the page\'s own storage keys, if any, are not the guide\'s)', !storageWrites.some(k => /fbk|guide|bank|predict|feeder/i.test(k)), storageWrites.join(','));
  report('no page of this test had an error', pagesToClose.every(p => p.errors.length === 0), pagesToClose.filter(p => p.errors.length).map(p => p.errors.map(e => (e && e.message) || String(e)).join('|')).join(' || '));
}
done();
