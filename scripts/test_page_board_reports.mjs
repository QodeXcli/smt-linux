// Offline test of the page's side of the vendor boards' reports (production-cycle plan step 8):
// the UDP 6666 banner, the board-reports card, the Z log view, and the Persian tables keyed by the
// server's codes (webui/index.html: REFUSAL_CODE_FA, BOARD_FA, BOARD_KIND_FA, BOARD_RX_PROBLEM_FA,
// translateRefusal, renderBoardReports, renderZLog). Moves nothing and opens no socket.
//
//   node scripts/test_page_board_reports.mjs [path/to/index.html] [path/to/webui-server.ps1]
//
// The server's text is English with stable machine codes, and the Persian lives only in the page,
// keyed by code. This test reads every code webui-server.ps1 can answer with (each Send-Refusal's
// code, every `code = "..."`, every kind ConvertFrom-BoardReport decodes and the listener records,
// every problem code Get-BoardRxProblemCode returns) and fails when the page has no Persian for one.
// It then runs the page's inline script unchanged in a node vm, boot() included, against a DOM that
// keeps what is written to it, and checks what the banner, the card and the refusal toast show.
//
// WARNING Nothing here is a safety function, and neither is the page's banner. A green run says the
// page shows what the server said; it says nothing about the machine. The standing residuals are
// unchanged: a single-channel E-stop that needs a person; no external device monitoring (EDM); no
// guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2)
// undetected; the vendor boards acknowledge nothing, so a report is what a board said and never
// proof that anything moved; the effect of 106r on a Z lift is unproven.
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

// ---------------------------------- the server's codes ----------------------------------
const server = readFileSync(serverPath, 'utf8').replace(/^﻿/, '');
const lines = server.split('\n');
// A top-level function's text, from its line to the first line that is a closing brace at column 0.
function fnBody(name) {
  const i = lines.findIndex(l => l.startsWith('function ' + name + ' ') || l.startsWith('function ' + name + '(') || l === 'function ' + name);
  if (i < 0) return '';
  let j = i + 1;
  while (j < lines.length && !lines[j].startsWith('}')) j++;
  return lines.slice(i, j + 1).join('\n');
}
const uniq = a => [...new Set(a)].sort();

// Refusal codes: the second argument of each Send-Refusal call, a quoted constant at the end of the
// call, and every `code = "..."` the server puts in an answer or a result.
const refusalCodes = [];
for (const l of lines) {
  const t = l.trim();
  if (t.startsWith('#') || t.startsWith('function ')) continue;
  if (!/\bSend-Refusal\s/.test(t)) continue;
  const m = /(?:\)|")\s+"([a-z][a-z0-9_]*)"\s*(?:;.*|\}.*)?$/.exec(t);
  if (m) refusalCodes.push(m[1]);
}
for (const m of server.matchAll(/\bcode\s*=\s*"([a-z][a-z0-9_]*)"/g)) refusalCodes.push(m[1]);
// Production-cycle step 12: New-ActuatorRefusal "text" "code" carries its code as the second argument, at the end of
// the call, as Send-Refusal does. A call without a code has none to check.
for (const l of lines) {
  const t = l.trim();
  if (t.startsWith('#') || t.startsWith('function ') || !/\bNew-ActuatorRefusal\s/.test(t)) continue;
  const m = /"([a-z][a-z0-9_]*)"\s*\)\s*(?:\}.*)?$/.exec(t);
  if (m) refusalCodes.push(m[1]);
}
const codes = uniq(refusalCodes);

// Report kinds: what the decoder assigns, and what Update-BoardReports records for the listener.
const decoder = fnBody('ConvertFrom-BoardReport');
const decoderKinds = uniq([...decoder.matchAll(/\bkind\s*=\s*'([a-z_]+)'/g)].map(m => m[1]));
const listenerKinds = uniq([...fnBody('Update-BoardReports').matchAll(/\bkind\s*=\s*"([a-z_]+)"/g)].map(m => m[1]));
const boards = uniq([...decoder.matchAll(/\$board\s*=\s*'([a-z_]+)'/g)].map(m => m[1])
  .concat([...fnBody('Update-BoardReports').matchAll(/\bboard\s*=\s*"([a-z_]+)"/g)].map(m => m[1])));

// Listener problems: what Get-BoardRxProblemCode returns, and every bindCode the listener sets.
const problemCodes = uniq([...fnBody('Get-BoardRxProblemCode').matchAll(/return\s+"([a-z_]+)"/g)].map(m => m[1])
  .concat([...server.matchAll(/(?:bindCode|\$bc)\s*=\s*"([a-z_]+)"/g)].map(m => m[1])));

report('found the server\'s refusal codes, among them board_reports_unbound, board_reports_unbound_armed, head_reset_unbound, gantry_not_delivered, head_rebooted and gantry_board_restarted',
  ['board_reports_unbound', 'board_reports_unbound_armed', 'head_reset_unbound', 'gantry_not_delivered', 'head_rebooted', 'gantry_board_restarted'].every(c => codes.includes(c)), codes.join(', '));
report('found the step 12 refusal codes stop_pending and stop_halted, carried by New-ActuatorRefusal',
  ['stop_pending', 'stop_halted'].every(c => codes.includes(c)), codes.join(', '));
const PLAN_KINDS = ['heartbeat', 'gantry_pos', 'z_pos', 'z_home', 'reset_done', 'link_up', 'limit', 'motion_end',
  'feeder_marker', 'start_request', 'widen_request', 'outputs_request', 'word'];
report('found every kind the plan names in ConvertFrom-BoardReport, and no other',
  JSON.stringify(decoderKinds) === JSON.stringify(uniq(PLAN_KINDS)), decoderKinds.join(', '));
report('found the listener\'s own kinds in Update-BoardReports (listener_bound, listener_unbound, foreign)',
  JSON.stringify(listenerKinds) === JSON.stringify(['foreign', 'listener_bound', 'listener_unbound']), listenerKinds.join(', '));
report('found the senders (head, gantry, foreign, listener)',
  JSON.stringify(boards) === JSON.stringify(['foreign', 'gantry', 'head', 'listener']), boards.join(', '));
const PROBLEMS = ['binding', 'bind_failed', 'not_set_up', 'not_started', 'port_denied', 'port_held', 'socket_failing', 'stalled', 'state_unreadable'];
report('found every problem code the listener can have',
  JSON.stringify(problemCodes) === JSON.stringify(uniq(PROBLEMS)), problemCodes.join(', '));

// ---------------------------------- the page's script ----------------------------------
const html = readFileSync(pagePath, 'utf8');
const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
if (scripts.length !== 1) { report(`the page has exactly one inline script (found ${scripts.length})`, false); done(); }
const code = scripts[0][2];
const lineOffset = html.slice(0, scripts[0].index + scripts[0][0].indexOf('>') + 1).split('\n').length - 1;
const syntax = spawnSync(process.execPath, ['--check', '-'], { input: code, encoding: 'utf8' });
report('node --check on the whole inline script', syntax.status === 0, (syntax.stderr || '').trim().split('\n').slice(0, 5).join(' | '));
if (syntax.status !== 0) done();

// Enough of a DOM for the page to boot: every element accepts any property and any call, keeps
// what is written to it, and reads as empty.
function element(name, preset) {
  const store = new Map(Object.entries(preset || {}));
  const kids = new Map();
  return new Proxy(function () {}, {
    get(t, p) {
      if (p === Symbol.toPrimitive) return () => '';
      if (p === Symbol.iterator) return function* () {};
      if (typeof p === 'symbol' || p === 'then') return undefined;
      if (store.has(p)) return store.get(p);
      if (p === 'value' || p === 'textContent' || p === 'innerHTML' || p === 'innerText') return '';
      if (p === 'checked' || p === 'disabled' || p === 'hidden') return false;
      if (p === 'length') return 0;
      if (!kids.has(p)) kids.set(p, element(`${name}.${String(p)}`));
      return kids.get(p);
    },
    set(t, p, v) { store.set(p, v); return true; },
    apply() { return element(`${name}()`); },
  });
}
const byId = new Map();
const el = id => { if (!byId.has(id)) byId.set(id, element(`#${id}`)); return byId.get(id); };
const document = element('document', { hidden: false, visibilityState: 'visible', getElementById: el });

// Every request the page makes, answered at once with what `answers` holds for its path.
const requests = [];
const answers = new Map();
const statusBase = { armed: false, gantry_enabled: false, datum_set: true, server_started: 'boot-1', last: '' };
function fakeFetch(url, opts) {
  const path = String(url).replace(/^https?:\/\/[^/]+/, '');
  const method = ((opts && opts.method) || 'GET').toUpperCase();
  requests.push({ method, path });
  const body = answers.has(path) ? answers.get(path) : statusBase;
  if (String(url).startsWith('http://localhost:8082')) return Promise.reject(new TypeError('Failed to fetch'));
  return Promise.resolve({ ok: true, status: 200, json: async () => JSON.parse(JSON.stringify(body)), text: async () => JSON.stringify(body) });
}
const noop = () => 0;
const sandbox = {
  document, fetch: fakeFetch,
  setTimeout: noop, setInterval: noop, clearTimeout: noop, clearInterval: noop,
  performance: { now: () => 0 },
  localStorage: { getItem: () => null, setItem() {}, removeItem() {} },
  location: { reload() {} },
  confirm: () => true, alert: () => {}, prompt: () => null,
  addEventListener() {}, removeEventListener() {},
  console: { log() {}, info() {}, warn() {}, error() {} },
  AbortController, AbortSignal, DOMException, URLSearchParams, queueMicrotask,
};
sandbox.window = sandbox;
const ctx = vm.createContext(sandbox);
const page = expr => vm.runInContext(expr, ctx);
const pageErrors = [];
process.on('unhandledRejection', e => { pageErrors.push(e); });
try {
  new vm.Script(code, { filename: pagePath, lineOffset }).runInContext(ctx);
} catch (e) { pageErrors.push(e); }
async function settle() { for (let i = 0; i < 6; i++) await new Promise(r => setImmediate(r)); }
await settle();
report('the page boots in the vm', pageErrors.length === 0, pageErrors.map(e => (e && e.message) || String(e)).join(' | '));

// ------------------------------- every code has its Persian -------------------------------
const PERSIAN = /[؀-ۿ]/;
const table = name => page(`(typeof ${name} === 'object' && ${name}) ? JSON.parse(JSON.stringify(${name})) : null`);
const refusalFa = table('REFUSAL_CODE_FA') || {};
const boardFa = table('BOARD_FA') || {};
const kindFa = table('BOARD_KIND_FA') || {};
const problemFa = table('BOARD_RX_PROBLEM_FA') || {};
const missing = (keys, t) => keys.filter(k => typeof t[k] !== 'string' || !PERSIAN.test(t[k]));
report('every refusal code the server answers with has a Persian entry in REFUSAL_CODE_FA', missing(codes, refusalFa).length === 0, missing(codes, refusalFa).join(', '));
report('every report kind (decoder and listener) has a Persian entry in BOARD_KIND_FA',
  missing(decoderKinds.concat(listenerKinds), kindFa).length === 0, missing(decoderKinds.concat(listenerKinds), kindFa).join(', '));
report('every sender has a Persian entry in BOARD_FA', missing(boards, boardFa).length === 0, missing(boards, boardFa).join(', '));
report('every listener problem has a Persian entry in BOARD_RX_PROBLEM_FA', missing(problemCodes, problemFa).length === 0, missing(problemCodes, problemFa).join(', '));
const PLAN_FA = 'پورت 6666 در دست برنامهٔ دیگری است؛ نرم‌افزار کارخانه را ببندید';
report('port_held is the plan\'s sentence, word for word', (problemFa.port_held || '').includes(PLAN_FA), problemFa.port_held);
report('board_reports_unbound says nothing was sent, names port 6666 and the vendor\'s software',
  /هیچ فرمانی فرستاده نشد/.test(refusalFa.board_reports_unbound || '') && (refusalFa.board_reports_unbound || '').includes(PLAN_FA));
// Review of step 8: Reset that armed the machine before it found the port lost must not say that nothing was
// sent, and the head reset's own button must name itself, not Reset.
const armedFa = refusalFa.board_reports_unbound_armed || '';
report('board_reports_unbound_armed says the machine was armed and stays armed, and never that nothing was sent',
  /ARM کرد/.test(armedFa) && /ARM مانده است/.test(armedFa) && /Disarm کنید/.test(armedFa) && !/هیچ فرمانی فرستاده نشد/.test(armedFa)
  && /هیچ چیزی حرکت نکرد/.test(armedFa) && armedFa.includes(PLAN_FA) && armedFa.includes('«⟲ ریست»'), armedFa);
const headFa = refusalFa.head_reset_unbound || '';
report('head_reset_unbound names the head reset\'s own button, not Reset\'s, and says nothing went to the head board',
  headFa.includes('«⌂ ریست هد»') && !headFa.includes('«⟲ ریست»') && /هیچ فرمانی به برد هد فرستاده نشد/.test(headFa) && headFa.includes(PLAN_FA), headFa);
report('... and that is the label of the button that sends the head reset',
  /<button data-motion[^>]*onclick="zHomeBoard\(\)"[^>]*>⌂ ریست هد<\/button>/.test(html));
report('KK, by and bc are each said to be never acted on',
  ['start_request', 'widen_request', 'outputs_request'].every(k => /هرگز به آن عمل نمی‌کند/.test(kindFa[k] || '')));
report('the gantry board\'s own counters are never shown as the gantry\'s position', /مکان گانتری نیست/.test(kindFa.gantry_pos || ''));
report('z,<pulses>,s is said to carry no nozzle number', /شمارهٔ نازل در این گزارش نیست/.test(kindFa.z_pos || ''));

// ------------------------------------ translateRefusal ------------------------------------
const msgUnbound = "The head reset cannot hear the boards' reports: UDP 6666 is not bound on this PC (Address already in use). Nothing was sent to the head board.";
const byCode = page(`translateRefusal(${JSON.stringify(msgUnbound)}, 'board_reports_unbound')`);
report('translateRefusal reads the code first: the Persian, then the English in brackets',
  byCode.startsWith(refusalFa.board_reports_unbound) && byCode.endsWith('(' + msgUnbound + ')'), byCode);
const byText = page(`translateRefusal(${JSON.stringify("Reset stopped before anything moved, and the nozzles were not raised: the head reset cannot hear the boards' reports, because UDP 6666 is not bound on this PC (x).")})`);
report('... and an answer without its code still gets the same Persian from its text', byText.startsWith(refusalFa.board_reports_unbound), byText);
const gnd = page(`translateRefusal('Gantry board command not delivered: x. Nothing was sent.', 'gantry_not_delivered')`) ===
  page(`translateRefusal('Gantry board command not delivered: x. Nothing was sent.')`);
report('gantry_not_delivered reads the same by its code as by its text', gnd);
// The same three, from their text alone (an answer without its code), each to its own Persian.
const armedMsg = "Reset armed the machine, then stopped before anything moved, and the nozzles were not raised: the head reset cannot hear the boards' reports, because UDP 6666 is not bound on this PC (x). The machine stays armed with the gantry drives enabled; press Disarm if it is not to stay so.";
const headMsg = "The head reset cannot hear the boards' reports: UDP 6666 is not bound on this PC (x). Nothing was sent to the head board. Then try again.";
const thirdMsg = "Reset stopped before anything moved, and the nozzles were not raised. The gantry's datum was cleared; a completed Reset sets it again. The head reset cannot hear the boards' reports: UDP 6666 is not bound on this PC (x).";
report('without its code, Reset\'s armed refusal, the head reset\'s and Reset\'s own each get their own Persian from the text',
  page(`translateRefusal(${JSON.stringify(armedMsg)})`).startsWith(armedFa)
  && page(`translateRefusal(${JSON.stringify(headMsg)})`).startsWith(headFa)
  && page(`translateRefusal(${JSON.stringify(thirdMsg)})`).startsWith(refusalFa.board_reports_unbound)
  && page(`translateRefusal(${JSON.stringify(armedMsg)}, 'board_reports_unbound_armed')`).startsWith(armedFa));
const unknown = page(`translateRefusal('Machine is DISARMED - arm first', 'a_code_nobody_wrote')`);
report('an unknown code falls back to the text rules', unknown === page(`translateRefusal('Machine is DISARMED - arm first')`), unknown);

// The page's api() hands the answer's code to translateRefusal, so the toast shows the code's Persian.
answers.set('/api/head/z-home', Object.assign({}, statusBase, { error: msgUnbound, code: 'head_reset_unbound' }));
await page("api('/api/head/z-home')");
await settle();
const toast = String(el('refusalToast').textContent || '');
report('a refused head reset shows its code\'s Persian in the toast, naming its own button', toast.includes(refusalFa.head_reset_unbound) && toast.includes('«⌂ ریست هد»') && toast.includes(msgUnbound), toast);

// Plan step 8, review 3: a head reset whose 101w did not leave this PC has its own Persian, by code and by text, and
// that Persian names this PC's link, not a board that was silent (the head board was never asked).
const notSentMsg = "Head reset NOT done. The reset command 101w did not leave this PC (no reason was given), so the head board was not asked to reset. Nothing the head board reported in this wait is taken for that reset's answer.";
const notSentFa = refusalFa.head_reset_not_sent || '';
report('head_reset_not_sent says the reset did not leave this PC, that the nozzles\' heights are unchanged, and does not blame the board\'s silence',
  /101w/.test(notSentFa) && /ریست هد انجام نشد/.test(notSentFa) && /تغییر نکرد/.test(notSentFa) && /192\.168\.2\.116/.test(notSentFa) && !/گزارش نکرد/.test(notSentFa), notSentFa);
report('a 101w that did not leave is given its own Persian by its code, and by its text alone',
  page(`translateRefusal(${JSON.stringify(notSentMsg)}, 'head_reset_not_sent')`).startsWith(notSentFa)
  && page(`translateRefusal(${JSON.stringify(notSentMsg)})`).startsWith(notSentFa));
answers.set('/api/head/z-home', Object.assign({}, statusBase, { error: notSentMsg, code: 'head_reset_not_sent' }));
await page("api('/api/head/z-home')");
await settle();
const toastNotSent = String(el('refusalToast').textContent || '');
report('a head reset whose 101w did not leave shows that Persian in the toast, with the English in brackets', toastNotSent.includes(notSentFa) && toastNotSent.includes(notSentMsg), toastNotSent);

// ------------------------------------ the banner ------------------------------------
const HOSTILE = '<img src=x onerror="alert(1)">&\'';
const bar = el('boardRxBar');
const barTxt = el('boardRxBarTxt');
function boardsWith(over) {
  return Object.assign({
    bound: true, listening: true, port: 6666, problem: '', problem_code: '', bind_error: '', dropped: 0,
    head: { ip: '192.168.2.116', count: 12, age_ms: 300, rate_hz: 1.5, last_word: 'OK', last_kind: 'link_up', word_age_ms: 4000, restarted_at: '2026-10-20T05:00:00.000Z', link_ups: 1, dropped: 0 },
    gantry: { ip: '192.168.1.116', count: 900, age_ms: 20, rate_hz: 46.2, last_word: 'ok', last_kind: 'link_up', word_age_ms: 9000, restarted_at: null, link_ups: 0, dropped: 0,
              position: { x: 1200, y: -40, age_ms: 20, note: 'x' } },
    foreign: { count: 0, age_ms: null, last_ip: '', last_port: 0, last_text: '' },
    motion_tokens: { count: 0, KK: 0, by: 0, bc: 0, acted_on: false, last: null },
  }, over || {});
}
page(`updateUI(${JSON.stringify(Object.assign({}, statusBase, { boards: boardsWith({ bound: false, listening: false, problem: 'Address already in use', problem_code: 'port_held', bind_error: 'Address already in use' }) }))})`);
report('with UDP 6666 held by another program, the banner shows, with the plan\'s sentence',
  bar.style.display === '' && String(barTxt.innerHTML).includes(PLAN_FA), `display '${bar.style.display}'`);
report('... it says the head reset and Reset are refused and nothing is sent, and gives the English reason',
  /ریست هد و «⟲ ریست» رد می‌شوند و هیچ فرمانی نمی‌فرستند/.test(String(barTxt.innerHTML)) && String(barTxt.innerHTML).includes('(Address already in use)'));
page(`updateUI(${JSON.stringify(Object.assign({}, statusBase, { boards: boardsWith({ bound: false, problem: HOSTILE, problem_code: 'port_denied' }) }))})`);
const barHtml = String(barTxt.innerHTML);
report('a hostile reason in the banner is escaped, never markup',
  !barHtml.includes('<img') && barHtml.includes('&lt;img src=x onerror=&quot;alert(1)&quot;&gt;&amp;&#39;') && barHtml.includes(problemFa.port_denied), barHtml);
page(`updateUI(${JSON.stringify(Object.assign({}, statusBase, { boards: boardsWith({ problem_code: 'a_code_nobody_wrote', bound: false, problem: 'x' }) }))})`);
report('an unknown problem code still shows the banner, naming the code', bar.style.display === '' && String(barTxt.innerHTML).includes('a_code_nobody_wrote'));
page(`updateUI(${JSON.stringify(Object.assign({}, statusBase, { boards: boardsWith() }))})`);
report('with the reports heard, the banner is hidden', bar.style.display === 'none', `display '${bar.style.display}'`);
page(`updateUI(${JSON.stringify(statusBase)})`);
report('a status without boards (an older server) hides the banner and throws nothing', bar.style.display === 'none' && pageErrors.length === 0);

// ------------------------------------ the board alerts ------------------------------------
// Production-cycle plan step 9: the chips of board_alerts (the head or gantry board restarted, the gantry's
// position stream silent, the listener's port). Keyed by code, as the banner is; never the server's English.
const alertCodes = uniq([...fnBody('Update-BoardLiveness').matchAll(/code\s*=\s*'([a-z_]+)'/g)].map(m => m[1]));
report('found the board-alert codes Update-BoardLiveness sets: head_restarted, gantry_restarted, gantry_silent and port_unbound',
  JSON.stringify(alertCodes) === JSON.stringify(['gantry_restarted', 'gantry_silent', 'head_restarted', 'port_unbound']), alertCodes.join(', '));
const alertFa = table('BOARD_ALERT_FA') || {};
report('every board-alert code has a Persian line in BOARD_ALERT_FA', missing(alertCodes, alertFa).length === 0, missing(alertCodes, alertFa).join(', '));
const alertBar = el('boardAlertBar');
const alertChips = el('boardAlertChips');
page(`updateUI(${JSON.stringify(Object.assign({}, statusBase, { board_alerts: [
  { code: 'head_restarted', detail: '2026-10-21T05:00:00.000Z' },
  { code: 'port_unbound', detail: 'port_held' },
  { code: 'gantry_silent', detail: '1500' },
  { code: 'x<b>', detail: '' },
] }))})`);
const chipsA = String(alertChips.innerHTML);
report('a board alert shows its chip, with the Persian line for its code',
  alertBar.style.display === '' && chipsA.includes(alertFa.head_restarted) && chipsA.includes('data-alert="head_restarted"'), `display '${alertBar.style.display}'`);
report('port_unbound adds the listener\'s reason in Persian, and gantry_silent its age',
  chipsA.includes(alertFa.port_unbound + ' ' + problemFa.port_held) && chipsA.includes(alertFa.gantry_silent + ' (1500 ms)'), chipsA.slice(0, 300));
report('a code the page does not know is shown as unknown, its text escaped',
  chipsA.includes('نشانهٔ ناشناختهٔ برد: x&lt;b&gt;.') && !chipsA.includes('<b>'), chipsA.slice(-200));
page(`updateUI(${JSON.stringify(Object.assign({}, statusBase, { board_alerts: [{ code: 'gantry_silent', detail: HOSTILE }] }))})`);
const chipsB = String(alertChips.innerHTML);
report('a hostile detail in a board alert is escaped, never markup',
  !chipsB.includes('<img') && chipsB.includes('&lt;img src=x onerror=&quot;alert(1)&quot;&gt;'), chipsB.slice(0, 300));
page(`updateUI(${JSON.stringify(Object.assign({}, statusBase, { board_alerts: [] }))})`);
report('with no board alerts the bar is hidden and its chips are cleared',
  alertBar.style.display === 'none' && String(alertChips.innerHTML) === '', `display '${alertBar.style.display}'`);
page(`updateUI(${JSON.stringify(statusBase)})`);
report('a status without board_alerts (an older server) hides the bar and throws nothing', alertBar.style.display === 'none' && pageErrors.length === 0);

// ------------------------------------ the card ------------------------------------
page(`updateUI(${JSON.stringify(Object.assign({}, statusBase, { boards: boardsWith({
  head: { ip: '192.168.2.116', count: 3, age_ms: 1500, rate_hz: null, last_word: HOSTILE, last_kind: 'word', word_age_ms: 1500, restarted_at: null, link_ups: 0, dropped: 0 },
  foreign: { count: 2, age_ms: 900, last_ip: '<b>10.0.0.9</b>', last_port: 1, last_text: '<script>x</script>' },
  motion_tokens: { count: 3, KK: 2, by: 1, bc: 0, acted_on: false, last: null },
  dropped: 7,
}) }))})`);
const card = String(el('boardRxTable').innerHTML);
const more = String(el('boardRxMore').innerHTML);
report('the card shows each sender with its count and last word, every interpolation escaped',
  card.includes('برد هد') && card.includes('برد گانتری') && card.includes(boardFa.foreign) && !card.includes('<img') && !card.includes('<script>') && !card.includes('<b>10.0.0.9')
  && card.includes('&lt;img src=x') && card.includes('&lt;script&gt;x&lt;/script&gt;') && card.includes('&lt;b&gt;10.0.0.9&lt;/b&gt;'), card.slice(0, 400));
report('... the last word\'s kind in Persian, and the gantry\'s rate',
  card.includes(kindFa.word) && card.includes(kindFa.link_up) && card.includes('۴۶.۲'));
report('... the motion tokens counted and said to be never acted on, the drops, and the board\'s own counters not as the position',
  more.includes('KK ۲') && more.includes('by ۱') && /هرگز به هیچ‌کدام عمل نمی‌کند/.test(more) && more.includes('۷ گزارش دورریخته شد') && more.includes('مکان گانتری نیست'), more);
report('the card has no button that moves anything (no data-motion is needed, and no motion call is in it)',
  !/onclick="(?!loadZLog\(\))/.test(html.slice(html.indexOf('id="boardReportsCard"'), html.indexOf('id="zLogBox"'))));

// ------------------------------------ the Z log ------------------------------------
answers.set('/api/head/z-log', {
  commands: [
    { nozzle: 3, steps: 200, target: 200, cmd: '00200C', at: '2026-10-20T05:00:01.000Z', seq: 4, extra: 2,
      reports: [{ seq: 5, kind: 'z_pos', text: 'z,800,s', pulses: 800, at: 'x', after_ms: 12.5 }, { seq: 6, kind: 'word', text: HOSTILE, at: 'x', after_ms: 30 }] },
    { nozzle: null, steps: null, target: null, cmd: '101w', at: '2026-10-20T05:00:00.000Z', seq: 1, extra: 0, reports: [] },
  ], unpaired: 4, max: 64, note: 'x',
});
const before = requests.length;
await page('loadZLog()');
await settle();
const zReq = requests.slice(before).filter(r => r.path === '/api/head/z-log');
const zl = String(el('zLogBox').innerHTML);
report('loadZLog reads GET /api/head/z-log and sends nothing else', zReq.length === 1 && zReq[0].method === 'GET' && requests.slice(before).length === 1,
  requests.slice(before).map(r => r.method + ' ' + r.path).join(', '));
report('the Z log shows each command with the reports paired to it, the extra and the unpaired counts',
  zl.includes('00200C') && zl.includes('z,800,s') && zl.includes('101w') && zl.includes('گزارشی نرسید') && zl.includes('و ۲ گزارش دیگر') && zl.includes('۴ گزارش پیش از هر فرمان Z'), zl.slice(0, 300));
report('... says the pairing is by time only and nothing is decided from it, and escapes every report',
  /فقط از روی زمان/.test(zl) && /هیچ تصمیمی از روی آن گرفته نمی‌شود/.test(zl) && !zl.includes('<img') && zl.includes('&lt;img'));

// The card restates the EDM residual faithfully: external device monitoring, not "drive monitoring".
const cardHtml = html.slice(html.indexOf('id="boardReportsCard"'), html.indexOf('id="zLogBox"'));
report('the card\'s residual note names EDM as the monitoring of external switching devices, and nothing on the page calls it drive monitoring',
  cardHtml.includes('پایش وسیله‌های قطع بیرونی (EDM)') && !html.includes('پایش درایو'));

// The head reset button is still a motion button.
report('the head reset and Reset buttons still carry data-motion',
  /<button data-motion[^>]*onclick="zHomeBoard\(\)"/.test(html) && /<button data-motion[^>]*onclick="pressReset\(\)"/.test(html));
// Plan step 9: the two board-restart refusals, translated by their code and by their text alone (the text is
// all an older page would get). Each names the button that cures it, and that button's label must be on the page.
const headRestartMsg = "The head board restarted (it announced itself on UDP 6666 at 2026-10-21T05:00:00.000Z, after this session's head reset), and its lifts ignore motion until the head reset has run again. Press Reset first. Nothing was sent.";
const gantryRestartMsg = "The gantry board restarted (it announced itself on UDP 6666 at 2026-10-21T05:00:00.000Z, after this session's gantry-board init), and its parameters are lost. Run the gantry-board init first. Nothing was sent.";
const headByCode = page(`translateRefusal(${JSON.stringify(headRestartMsg)}, 'head_rebooted')`);
const gantryByCode = page(`translateRefusal(${JSON.stringify(gantryRestartMsg)}, 'gantry_board_restarted')`);
const headByText = page(`translateRefusal(${JSON.stringify(headRestartMsg)})`);
const gantryByText = page(`translateRefusal(${JSON.stringify(gantryRestartMsg)})`);
report('the head restart refusal is translated by its code, and by its text when the code is missing',
  headByCode.startsWith(refusalFa.head_rebooted) && headByText.startsWith(refusalFa.head_rebooted) && PERSIAN.test(refusalFa.head_rebooted), headByText.slice(0, 120));
report('the gantry restart refusal is translated by its code, and by its text when the code is missing',
  gantryByCode.startsWith(refusalFa.gantry_board_restarted) && gantryByText.startsWith(refusalFa.gantry_board_restarted) && PERSIAN.test(refusalFa.gantry_board_restarted), gantryByText.slice(0, 120));
report('... the head one names the head reset button, and the gantry one the gantry init button, and both labels are on the page',
  (refusalFa.head_rebooted || '').includes('«⌂ ریست هد»') && (refusalFa.gantry_board_restarted || '').includes('«🔌 راه‌اندازی برد گانتری (ارسال پارامترها)»')
  && html.includes('⌂ ریست هد</button>') && html.includes('🔌 راه‌اندازی برد گانتری (ارسال پارامترها)</button>'));
report('... and both say that nothing was sent', /هیچ فرمانی فرستاده نشد/.test(refusalFa.head_rebooted || '') && /هیچ فرمانی فرستاده نشد/.test(refusalFa.gantry_board_restarted || ''));
report('no page error while rendering', pageErrors.length === 0, pageErrors.map(e => (e && e.message) || String(e)).join(' | '));
done();
