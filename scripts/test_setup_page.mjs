// Offline test of the page's startup checklist card «وضعیت راه‌اندازی» (setup stages, step 1; docs/SETUP-STATUS.md). The card
// draws GET /api/setup/status and nothing else. The test opens no socket and sends nothing: the page's inline script is compiled
// whole (the syntax of the page, as node --check would), the card's block is taken from the page between its markers and run in
// a node vm against a stub DOM, and the real serverFetch and jsonOr of the page are run with a fake fetch.
//
//   node scripts/test_setup_page.mjs [path/to/index.html] [path/to/webui-server.ps1]
//
// What it proves:
//   1  the page's inline script compiles; the card's block sits between its markers, outside the RUN block, and the card is the
//      first card of the Production tab (above «اجرای چرخه روی سرور»);
//   2  the card's only control is the refresh button, which calls setupRefresh() and moves nothing (no data-motion, no other
//      control); the block names no route but /api/setup/status, sends only GET, and has no timer, no storage and no poller;
//      the server answers that route as a GET;
//   3  the card's hooks are where the plan says: the Production tab opens with a read; Reset, the sensor check, the Z zero, the head
//      reset, a feeder change, a job save or load, and the board origin each read the checklist again (the Reset, the Z zero and
//      the head reset also when their call fails); the origin is stored with the datum id it was taken against;
//   4  nothing is requested at boot; one GET per refresh; one read at a time, and a request made meanwhile runs once more after;
//   5  every stage is drawn in the server's order, grouped, with its state label and class, detail and next step; a value from
//      the server is escaped (markup in a title, a detail or an action is text); an unknown state reads as unknown; an empty
//      action draws nothing;
//   6  the summary counts the stages by state; a failed read (no JSON, a network error, a problem answer) says so and keeps the
//      last answer drawn; an aborted read (STOP, Disarm) changes nothing and is not an error; the button is disabled while a read
//      is in flight;
//   7  the read time (generated_at, in this browser's clock) is shown under the list, and not shown when the answer has none; a
//      problem answer with no stages keeps the last list and its summary, and shows its text above them (N14, I3).
//
// WARNING Nothing here is a safety function, and neither is the card. A green run says the page reads and draws what the server
// answers; it says nothing about the machine. The standing residuals are unchanged: a single-channel E-stop that needs a person;
// no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against
// Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; air pressure and the vacuum sensor are not
// sensed. Not verified here: a real browser (this is a vm with a stand-in DOM) and anything on the machine.
import { readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const here = dirname(fileURLToPath(import.meta.url));
const pagePath = resolve(process.argv[2] || join(here, '..', 'webui', 'index.html'));
const serverPath = resolve(process.argv[3] || join(here, '..', 'webui-server.ps1'));
const html = readFileSync(pagePath, 'utf8');
const serverText = readFileSync(serverPath, 'utf8');

let failures = 0;
let total = 0;
function report(name, ok, detail) {
  total++;
  if (ok) console.log(`PASS ${name}`);
  else { console.log(`FAIL ${name}` + (detail ? ` (${detail})` : '')); failures++; }
}
function done() {
  console.log(`checks: ${total}`);
  console.log(`failures: ${failures}`);
  process.exit(failures ? 1 : 0);
}
const flush = async () => { for (let i = 0; i < 12; i++) await new Promise(r => setTimeout(r, 0)); };
const clone = o => JSON.parse(JSON.stringify(o));

// ============================== 1. the page compiles; the card is where the plan puts it ==============================
const inlineScripts = [...html.matchAll(/<script(?![^>]*\bsrc=)(?![^>]*type=["']module["'])[^>]*>([\s\S]*?)<\/script>/g)].map(m => m[1]);
let compiles = true;
let compileErr = '';
try { new vm.Script(inlineScripts.join('\n;\n'), { filename: 'index.html' }); } catch (e) { compiles = false; compileErr = String(e && e.message); }
report('1 the page inline script compiles whole (no syntax error)', compiles, compileErr);

const bStart = html.indexOf('// SETUP-STATUS BEGIN');
const bEnd = html.indexOf('// SETUP-STATUS END');
report('1 the card block has its BEGIN and END markers, in order', bStart > 0 && bEnd > bStart);
const runBegin = html.indexOf('// === RUN BEGIN ===');
const runEnd = html.indexOf('// === RUN END ===');
report('1 the card block is outside the RUN block (its markers are not between the RUN markers)',
  !(bStart > runBegin && bStart < runEnd) && !(runBegin > bStart && runBegin < bEnd), `RUN ${runBegin}..${runEnd}, block ${bStart}..${bEnd}`);
const block = bStart > 0 && bEnd > bStart ? html.slice(bStart, bEnd) : '';

const cardIdx = html.indexOf('id="setupCard"');
const prdIdx = html.indexOf('id="prdCard"');
const cardPanel = cardIdx > 0 ? html.lastIndexOf('<div class="view-panel', cardIdx) : -1;
const nextPanel = cardPanel >= 0 ? html.indexOf('<div class="view-panel', cardPanel + 1) : -1;
report('1 the setup card is in the Production tab (tab-runner), above the production card',
  cardIdx > 0 && cardIdx < prdIdx && cardPanel >= 0 && html.slice(cardPanel, cardIdx).startsWith('<div class="view-panel" id="tab-runner"') &&
  (nextPanel === -1 || nextPanel > cardIdx));

// The card's markup: from its id to the gauge card's (the next card of the Production tab; that card has its own checks below).
const gaugeIdx = html.indexOf('id="gaugeCard"');
const cardEnd = gaugeIdx > cardIdx ? html.lastIndexOf('<div class="card"', gaugeIdx) : prdIdx;
const cardMarkup = cardIdx > 0 && cardEnd > cardIdx ? html.slice(html.lastIndexOf('<div class="card"', cardIdx), cardEnd) : '';
const cardButtons = [...cardMarkup.matchAll(/<button\b[^>]*>/g)].map(m => m[0]);
report('2 the card has exactly one button, the refresh button, and it calls setupRefresh()',
  cardButtons.length === 1 && /id="setupRefreshBtn"/.test(cardButtons[0]) && /onclick="setupRefresh\(\)"/.test(cardButtons[0]), `buttons: ${cardButtons.length}`);
report('2 the card has no input, select or textarea, and no data-motion control',
  !/<(input|select|textarea)\b/i.test(cardMarkup) && !/data-motion/.test(cardMarkup));
report('2 the card names no route but the checklist, and no storage', !/\/api\//.test(cardMarkup.replace(/setupRefresh\(\)/g, '')) && !/localStorage|sessionStorage/.test(cardMarkup));

const apiPaths = [...new Set([...block.matchAll(/['"`](\/api\/[^'"`]*)['"`]/g)].map(m => m[1]))];
report('2 the block names exactly one route, /api/setup/status', apiPaths.length === 1 && apiPaths[0] === '/api/setup/status', apiPaths.join(', '));
report('2 the block has no timer, no storage, no socket and no write method',
  !/setInterval|setTimeout|localStorage|sessionStorage|indexedDB|WebSocket|EventSource|method:\s*['"](POST|PUT|DELETE|PATCH)['"]/.test(block));
report('2 the server answers /api/setup/status as a GET only',
  /\$urlPath -eq "\/api\/setup\/status" -and \$method -eq "GET"/.test(serverText));

// ============================== 2b. the gauge card (plan step 5: the hand readings of the air and vacuum gauges) ==============================
// A card of its own, after the checklist and before the production card, with its own marked block. It is the page's one write of
// this card: POST /api/gauges/record, nothing else. Its buttons and boxes are drawn by its block (gaugeDraw), so the static shell
// holds only the two places they go. The runtime behaviour is in test_teach_page.mjs, which runs the whole page.
const gaugeCardMarkup = gaugeIdx > 0 && prdIdx > gaugeIdx ? html.slice(html.lastIndexOf('<div class="card"', gaugeIdx), prdIdx) : '';
report('2b the gauge card sits in the Production tab, after the checklist and before the production card',
  gaugeIdx > cardIdx && gaugeIdx < prdIdx && html.slice(cardPanel, gaugeIdx).startsWith('<div class="view-panel" id="tab-runner"') && gaugeCardMarkup.length > 0,
  `checklist ${cardIdx}, gauge ${gaugeIdx}, production ${prdIdx}`);
report('2b the gauge card\'s static shell has no button, input, select or data-motion control, no route and no storage',
  !/<(button|input|select|textarea)\b/i.test(gaugeCardMarkup) && !/data-motion/.test(gaugeCardMarkup) && !/\/api\//.test(gaugeCardMarkup) &&
  !/localStorage|sessionStorage/.test(gaugeCardMarkup) && /id="gaugeRows"/.test(gaugeCardMarkup) && /id="gaugeMsg"/.test(gaugeCardMarkup));
const gBegin = html.indexOf('// GAUGES BEGIN');
const gEnd = html.indexOf('// GAUGES END');
report('2b the gauge block has its BEGIN and END markers, in order, outside the checklist block and the RUN block',
  gBegin > 0 && gEnd > gBegin && (gEnd < bStart || gBegin > bEnd) && !(gBegin > runBegin && gBegin < runEnd), `gauge ${gBegin}..${gEnd}, checklist ${bStart}..${bEnd}`);
const gaugeBlock = gBegin > 0 && gEnd > gBegin ? html.slice(gBegin, gEnd) : '';
const gaugeRoutes = [...new Set([...gaugeBlock.matchAll(/['"`](\/api\/[a-z\/-]+)/g)].map(m => m[1]))];
report('2b the gauge block names exactly one route, /api/gauges/record, sent as a POST', gaugeRoutes.length === 1 && gaugeRoutes[0] === '/api/gauges/record' && /method:\s*'POST'/.test(gaugeBlock), gaugeRoutes.join(', '));
report('2b the gauge block has no timer, no storage, no socket and no other write method',
  !/setInterval|setTimeout|localStorage|sessionStorage|indexedDB|WebSocket|EventSource|method:\s*['"](PUT|DELETE|PATCH)['"]/.test(gaugeBlock) && !/data-motion/.test(gaugeBlock));
report('2b the gauge block draws both gauges, each with a value box, a unit list and a record button that records only its own kind',
  /kind: 'air'/.test(gaugeBlock) && /kind: 'vacuum'/.test(gaugeBlock) && /<input id="gauge_\$\{k\.kind\}_value"/.test(gaugeBlock) &&
  /<select id="gauge_\$\{k\.kind\}_unit"/.test(gaugeBlock) && /onclick="gaugeRecord\('\$\{k\.kind\}'\)"/.test(gaugeBlock));
report('2b the server answers /api/gauges/record as a POST only',
  /\$urlPath -eq "\/api\/gauges\/record" -and \$method -eq "POST"/.test(serverText));

// ============================== 3. the hooks ==============================
function bodyOf(name) {
  const i = html.indexOf(`function ${name}(`) >= 0 ? html.indexOf(`function ${name}(`) : html.indexOf(`async function ${name}(`);
  if (i < 0) return '';
  const j = html.indexOf('\n}\n', i);
  return j > i ? html.slice(i, j + 3) : '';
}
report('3 the Production tab opens with a read (setTab runner branch calls setupRefresh)',
  /if \(name === 'runner'\)[^\n]*setupRefresh\(\)/.test(html));
report('3 pressResetRun reads the checklist again, whatever the Reset answers (in a finally)',
  /try \{ r = await api\('\/api\/datum\/reset' \+ resetQuery\); \} finally \{ setupRefresh\(\); \}/.test(bodyOf('pressResetRun')));
report('3 sensorCheckAll reads the checklist again in its finally', /finally \{[^}]*setupRefresh\(\);[^}]*\}/.test(bodyOf('sensorCheckAll')));
report('3 zZeroHere reads the checklist again, whatever the call answers',
  /try \{ await api\('\/api\/head\/z-zero-here'\); \} finally \{ setupRefresh\(\); \}/.test(bodyOf('zZeroHere')));
report('3 zHomeBoardRun (the head reset) reads the checklist again in its finally', /\} finally \{ setupRefresh\(\); \}/.test(bodyOf('zHomeBoardRun')));
report('3 fdhCall reads the checklist after a good answer (a feeder teach, a depth or a head change)', /fdhRender\(\);\s*setupRefresh\(\)/.test(bodyOf('fdhCall')));
report('3 saveJob reads the checklist after a saved job', /setupRefresh\(\)/.test(bodyOf('saveJob')));
report('3 loadJob reads the checklist after a loaded job', /setupRefresh\(\)/.test(bodyOf('loadJob')));
report('3 teachBoardOrigin stores the datum id the origin was taken against',
  /boardOrigin = \{ x: \+machineState\.x, y: \+machineState\.y, datum_id: machineState\.datum_id \|\| null \}/.test(bodyOf('teachBoardOrigin')));
// F5: the board origin is read again on its success path: after the origin is stored, not before, and not on the early returns (the
// datum is not set, or the operator cancels the confirm), which take nothing.
{
  const tbo = bodyOf('teachBoardOrigin');
  const stored = tbo.indexOf('boardOrigin = { x:');
  const hook = tbo.indexOf('setupRefresh();');
  const earlyReturns = [...tbo.matchAll(/return;/g)].map(m => m.index);
  report('3 teachBoardOrigin reads the checklist again after it stores the page origin (F5: that read is of the SAVED job file, so it shows the saved origin, not the new one; section F5 below)',
    stored > 0 && hook > stored && earlyReturns.every(r => r < stored), `stored ${stored}, hook ${hook}, returns ${earlyReturns}`);
}

// ============================== 4-6. run the block against a stub DOM and a fake fetch ==============================
function makeDom() {
  const els = {};
  const mk = id => ({
    id, textContent: '', innerHTML: '', style: {}, disabled: false, attrs: {},
    setAttribute(k, v) { this.attrs[k] = String(v); },
    getAttribute(k) { return Object.prototype.hasOwnProperty.call(this.attrs, k) ? this.attrs[k] : null; },
    removeAttribute(k) { delete this.attrs[k]; },
  });
  return { els, getElementById(id) { if (!els[id]) els[id] = mk(id); return els[id]; } };
}

const fetchLog = [];
let responder = () => Promise.reject(new Error('no responder set'));
function fakeFetch(path, opts) {
  fetchLog.push({ path, method: opts && opts.method, hasSignal: !!(opts && opts.signal) });
  return responder(path, opts);
}
const ok = body => () => Promise.resolve({ json: () => Promise.resolve(clone(body)) });
const notJson = () => Promise.resolve({ json: () => Promise.reject(new SyntaxError('Unexpected token <')) });
const aborted = () => Promise.reject(Object.assign(new Error('aborted'), { name: 'AbortError' }));
const netDown = () => Promise.reject(new TypeError('Failed to fetch'));

const dom = makeDom();
const ctx = { document: dom, fetch: fakeFetch, AbortController, console, Set, Promise };
vm.createContext(ctx);
const esc = (html.match(/^function esc\(s\) \{[^\n]*\}$/m) || [''])[0];
const faNum = (html.match(/^const faNum = [^\n]*;$/m) || [''])[0];
const inflight = (html.match(/^const inflightFetches = new Set\(\);[^\n]*$/m) || [''])[0];
const sfStart = html.indexOf('async function serverFetch(');
const serverFetchText = sfStart >= 0 ? html.slice(sfStart, html.indexOf('\n}\n', sfStart) + 3) : '';
const joStart = html.indexOf('const jsonOr = ');
const jsonOrText = joStart >= 0 ? html.slice(joStart, html.indexOf('\n});\n', joStart) + 5) : '';
const helpersOk = esc && faNum && inflight && serverFetchText && jsonOrText;
report('4 the real esc, faNum, inflightFetches, serverFetch and jsonOr are found in the page', !!helpersOk);
vm.runInContext([esc, faNum, inflight, serverFetchText, jsonOrText, block].join('\n'), ctx, { filename: 'setup-block.js' });
const run = src => vm.runInContext(src, ctx);

// 4 nothing at boot
report('4 nothing is requested when the block loads (no request at boot, no poller)', fetchLog.length === 0, `requests: ${fetchLog.length}`);

// Fixture: the five states, a group change, hostile text, an empty action, and one unknown state.
const H = '<img src=x onerror="alert(1)">';
// The server emits the groups in one contiguous run each, so the fixture does too.
const fixture = {
  stages: [
    { id: 'datum', group: 'start', title: 'ارجاع به صفر', state: 'done', detail: 'ثبت شده', action: '' },
    { id: 'head_z', group: 'start', title: 'Z هد ' + H, state: 'partial', detail: '6 از 8', action: 'ریست کنید' },
    { id: 'air_pressure', group: 'start', title: 'فشار', state: 'not_sensed', detail: 'هیچ حسگری نیست', action: '' },
    { id: 'top_link', group: 'nozzle', title: 'imprint', state: 'missing', detail: '"></b><script>x()</script>', action: 'imprint را انجام دهید & <i>' },
    // feeder_window is built since plan step 5 (the ruler check): a stage the server sends as missing until a check is recorded.
    { id: 'feeder_window', group: 'feeder', title: 'پنجرهٔ برداشت', state: 'missing', detail: 'هیچ بررسی پنجره ثبت نشده است', action: 'بررسی پنجره را با خط‌کش ثبت کنید' },
    // The server sends no not_built stage now (every stage is built); this row keeps the page's label for that state tested.
    { id: 'probe_not_built', group: 'feeder', title: 'نمونهٔ ساخته‌نشده', state: 'not_built', detail: 'فقط برای آزمون برچسب این وضعیت', action: '' },
    { id: 'weird', group: 'run', title: 'نامعلوم', state: 'surprise', detail: 'x', action: '' },
  ],
  summary: { total: 6 },
  generated_at: '2026-10-24T00:00:00Z',
};

// 4 one GET per refresh
responder = ok(fixture);
await run('setupRefresh()');
await flush();
report('4 one refresh makes one GET to /api/setup/status', fetchLog.length === 1 && fetchLog[0].path === '/api/setup/status' && fetchLog[0].method === 'GET', JSON.stringify(fetchLog));
report('4 the read carries a signal, so STOP can cancel it as it cancels the page\'s other reads', fetchLog[0] && fetchLog[0].hasSignal);

// 5 drawing
const list = dom.getElementById('setupList').innerHTML;
const summaryText = dom.getElementById('setupSummary').textContent;
report('5 the five state labels and classes are drawn exactly',
  /<span class="tag ok">انجام شد<\/span>/.test(list) && /<span class="tag warn">ناقص<\/span>/.test(list) &&
  /<span class="tag bad">انجام نشده<\/span>/.test(list) && /<span class="tag dim">حسگر ندارد<\/span>/.test(list) &&
  /<span class="tag dim">ساخته نشده<\/span>/.test(list));
report('5 an unknown state reads as unknown, in the bad class', /<span class="tag bad">نامشخص<\/span>/.test(list));
report('5 the groups are drawn in the server\'s order, each once: start before nozzle before run',
  list.indexOf('شروع دستگاه') >= 0 && list.indexOf('شروع دستگاه') < list.indexOf('نازل‌ها') && list.indexOf('نازل‌ها') < list.indexOf('اجرا') &&
  list.split('شروع دستگاه').length === 2);
report('5 markup in a title is text, not a tag (escaped)', !list.includes('<img') && list.includes('&lt;img'));
report('5 markup in a detail is text, not a script (escaped)', !list.includes('<script>') && list.includes('&lt;script&gt;'));
report('5 markup in an action is text, not a tag (escaped)', !list.includes('<i>') && list.includes('&lt;i&gt;'));
// head_z, top_link and feeder_window carry an action; datum, air_pressure, the not_built probe and the unknown row carry none.
report('5 an empty action draws no next-step line (three of the seven stages carry one)', (list.match(/su-action/g) || []).length === 3, `su-action count ${(list.match(/su-action/g) || []).length}`);
report('5 the summary counts the stages by state (7 stages: 1 done, 1 partial, 2 missing, 1 not sensed, 1 not built, 1 unknown)',
  summaryText === '۷ مورد: ۱ انجام شد؛ ۱ ناقص؛ ۲ انجام نشده؛ ۱ حسگر ندارد؛ ۱ ساخته نشده.', summaryText);
report('5 the summary line is shown, and no error line', dom.getElementById('setupErr').style.display === 'none' && dom.getElementById('setupErr').textContent === '');
const atText = dom.getElementById('setupAt').textContent;
report('7 the read time is drawn under the list from generated_at, in this browser clock (N14)',
  /خوانده.شده در ساعت/.test(atText) && atText.endsWith(new Date(Date.parse(fixture.generated_at)).toLocaleTimeString()), atText);

// 6 failures
responder = notJson;
await run('setupRefresh()');
await flush();
const errAfterNoJson = dom.getElementById('setupErr');
report('6 a read that is not JSON says so and keeps the last answer drawn',
  errAfterNoJson.style.display === '' && /پاسخ سرور نرسید/.test(errAfterNoJson.textContent) && /آخرین پاسخ/.test(errAfterNoJson.textContent) &&
  dom.getElementById('setupList').innerHTML === list);

responder = netDown;
await run('setupRefresh()');
await flush();
report('6 a network error says so, and the list is still the last answer', /پاسخ سرور نرسید/.test(dom.getElementById('setupErr').textContent) &&
  dom.getElementById('setupList').innerHTML === list);

const sumBeforeProblem = dom.getElementById('setupSummary').textContent;
responder = ok({ stages: [], summary: {}, problem: 'وضعیت راه‌اندازی خوانده نشد: <b>boom</b>' });
await run('setupRefresh()');
await flush();
const probErr = dom.getElementById('setupErr').textContent;
report('6 a problem answer with no stages shows its text as text, above the last answer (I3)',
  probErr.startsWith('وضعیت راه‌اندازی خوانده نشد: <b>boom</b>') && /فهرست زیر آخرین پاسخ/.test(probErr), probErr);
report('6 a problem answer with no stages keeps the last list and its summary (I3: they are not cleared)',
  dom.getElementById('setupList').innerHTML === list && dom.getElementById('setupSummary').textContent === sumBeforeProblem);

// 6 an aborted read changes nothing and is not an error
responder = ok(fixture);
await run('setupRefresh()');
await flush();
const beforeAbort = dom.getElementById('setupList').innerHTML;
responder = aborted;
await run('setupRefresh()');
await flush();
report('6 an aborted read (STOP, Disarm) is not an error and changes nothing',
  dom.getElementById('setupList').innerHTML === beforeAbort && dom.getElementById('setupErr').style.display === 'none');
responder = ok(fixture);
const callsBeforeNext = fetchLog.length;
await run('setupRefresh()');
await flush();
report('6 after an abort a refresh makes a new request', fetchLog.length === callsBeforeNext + 1);
report('6 the card is not left busy after a read (aria-busy removed, button enabled)',
  dom.getElementById('setupCard').getAttribute('aria-busy') === null && dom.getElementById('setupRefreshBtn').disabled === false);

// 4 one read at a time: a request made while one is in flight runs once more after it, and not twice at once
const fresh = makeDom();
ctx.document = fresh;
let resolveFirst = null;
const callsStart = fetchLog.length;
responder = () => new Promise(res => { resolveFirst = res; });
const p1 = run('setupRefresh()');
const p2 = run('setupRefresh()');
const p3 = run('setupRefresh()');
await flush();
report('4 while one read is in flight, two more requests make no second request yet', fetchLog.length === callsStart + 1, `requests: ${fetchLog.length - callsStart}`);
report('6 the button is disabled and the card is busy while a read is in flight',
  fresh.getElementById('setupRefreshBtn').disabled === true && fresh.getElementById('setupCard').getAttribute('aria-busy') === 'true');
responder = ok(fixture);
resolveFirst({ json: () => Promise.resolve(clone(fixture)) });
await Promise.all([p1, p2, p3]);
await flush();
report('4 the requests made meanwhile run once more after the one in flight (two in all, not three)', fetchLog.length === callsStart + 2, `requests: ${fetchLog.length - callsStart}`);
report('5 the drawn answer is the newer one (the stages are drawn)', fresh.getElementById('setupList').innerHTML.includes('شروع دستگاه'));

// 4 an abort while a second refresh is queued: no read is made after the abort (the page's loads end with a stop)
const stopDom = makeDom();
ctx.document = stopDom;
let rejectFirst = null;
const callsBeforeStop = fetchLog.length;
responder = () => new Promise((_, rej) => { rejectFirst = rej; });
const s1 = run('setupRefresh()');
const s2 = run('setupRefresh()');
await flush();
rejectFirst(Object.assign(new Error('aborted'), { name: 'AbortError' }));
await Promise.all([s1, s2]);
await flush();
report('4 an abort while a refresh is queued makes no read after it (the queued one is dropped)', fetchLog.length === callsBeforeStop + 1, `requests: ${fetchLog.length - callsBeforeStop}`);
report('6 after that abort the card is idle again (button enabled, not busy)', stopDom.getElementById('setupRefreshBtn').disabled === false && stopDom.getElementById('setupCard').getAttribute('aria-busy') === null);

// 5 an unknown group: its name is drawn as the server sent it, escaped
const oddFixture = { stages: [{ id: 'x', group: 'mystery<b>', title: 't', state: 'done', detail: 'd', action: '' }] };
const oddDom = makeDom();
ctx.document = oddDom;
responder = ok(oddFixture);
await run('setupRefresh()');
await flush();
report('5 an unknown group name is drawn escaped, not as markup',
  oddDom.getElementById('setupList').innerHTML.includes('mystery&lt;b&gt;') && !oddDom.getElementById('setupList').innerHTML.includes('mystery<b>'));
report('7 an answer with no generated_at shows no read time', oddDom.getElementById('setupAt').textContent === '');

// a valid empty answer clears the error line
ctx.document = dom;
responder = ok(fixture);
await run('setupRefresh()');
await flush();
report('6 a good answer after a failed one clears the error line', dom.getElementById('setupErr').style.display === 'none' && dom.getElementById('setupErr').textContent === '');

// the state label map is exactly the five states
const map = run('SETUP_STATES');
report('5 the state map has exactly the five states of docs/SETUP-STATUS.md',
  Object.keys(map).sort().join(',') === 'done,missing,not_built,not_sensed,partial');

// ============================== F5. a page origin that is not saved is not what the card reports ==============================
// teachBoardOrigin (the page's own function, run here as it is written) stores the origin in the page's memory and reads the card again.
// The card's board origin stage reads the SAVED job file (the server holds no page origin), so until a job save the card keeps reporting
// the saved origin, with the sentence that says so. Nothing is sent but that GET.
{
  const savedSentence = 'این همان مبدأی است که در فایل کار ذخیره شده؛ مبدأ تازه‌ای که روی صفحه ثبت شود، تا کار ذخیره نشود اینجا دیده نمی‌شود.';
  report('3 the server writes the saved-file sentence the card is checked for (the board origin stage)', serverText.includes(savedSentence));
  run(`let machineState = { datum_set: true, datum_id: 'd2', x: 512, y: 37.5 };
    let boardOrigin = { x: 100.5, y: 200.25, datum_id: 'd2' };
    let components = [];
    function confirm() { return true; }
    function alert() {}
    function logAction() {}
    function clearFidResult() {}
    function refreshPlacement() {}
    function switchHomeOn() { return false; }`);
  vm.runInContext(bodyOf('teachBoardOrigin'), ctx, { filename: 'teach-origin.js' });
  // The server's answer for the saved job: the origin in job.json (100.5, 200.25), with the sentence the server writes for it.
  const savedAnswer = { stages: [{ id: 'board_origin', group: 'board', title: 'مبدأ برد', state: 'done',
    detail: 'مبدأ برد ثبت شده: X ۱۰۰.۵، Y ۲۰۰.۲۵ mm؛ با مرجع فعلی گانتری ثبت شده است. ' + savedSentence, action: '' }],
    summary: { total: 1 }, generated_at: '2026-10-24T00:00:00Z' };
  const teachDom = makeDom();
  ctx.document = teachDom;
  responder = ok(savedAnswer);
  const callsBeforeTeach = fetchLog.length;
  run('teachBoardOrigin()');
  await flush();
  const newOrigin = run('boardOrigin');
  const sinceTeach = fetchLog.slice(callsBeforeTeach);
  report('3 the teach stores the new origin in the page (its own value is not reverted)', newOrigin.x === 512 && newOrigin.y === 37.5, JSON.stringify(newOrigin));
  report('3 the teach reads the checklist once, and saves nothing (no job save request)',
    sinceTeach.length === 1 && sinceTeach[0].path === '/api/setup/status' && sinceTeach[0].method === 'GET', JSON.stringify(sinceTeach));
  const cardList = teachDom.getElementById('setupList').innerHTML;
  report('F5 a changed page origin without a save: the card reports the SAVED origin (X 100.5, Y 200.25), not the new one (512, 37.5)',
    cardList.includes('X ۱۰۰.۵') && cardList.includes('Y ۲۰۰.۲۵') && !cardList.includes('۵۱۲'), cardList.slice(0, 200));
  report('F5 ... and the card says the origin is the one saved in the job file, and that a new one shows only after a job save',
    cardList.includes(savedSentence));
}

done();
