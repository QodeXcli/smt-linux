// Offline test of the head caps of the operator console (webui/operator-console.html; docs/HEAD-BACKEND.md section 8.2, row 9, step S13;
// docs/SAFETY-RESIDUALS.md, step S13). It runs the console's own script in a node vm against a stub DOM and a scripted fetch, and checks what the
// page draws and what it asks the server for under the answers /api/machine can give: no head_backend field, vendor-udp, a head-PLC backend and
// refused.
//
//   node scripts/test_head_plc_console.mjs [path/to/operator-console.html] [path/to/index.html]
//
// What it checks: without the field, and under vendor-udp whatever nozzles_effective says, the console draws twelve nozzles, twelve chips and
// twelve valves, leaves the headings and the purge and blow buttons as they were, and ALL Z UP asks for nozzles 1 to 12 in order with the
// unchanged confirmation text. Under a head PLC (plc-sim, plc-bench, plc-t13, plc-machine and refused) it draws the effective count capped at
// eight, names the head PLC and its address, disables the purge buttons and ALL BLOW OFF with the Persian tooltips of head_plc_no_purge and
// head_plc_no_blow (equal to the main page's), and ALL Z UP skips the parked nozzles 5 and 7 and reports the server's refusals in the status line.
// Every check that a one-line edit of the console can defeat has a mutant: the console is edited and the checks must fail.
//
// It sends nothing to any machine address: fetch is a function of this test. A green run says that the page does what its code intends with the
// answers it is given. The caps are a convenience of the page: the server enforces what it enforced before, and a page that is wrong, stale or
// bypassed enforces nothing, and nothing on the head PLC, the ZMC or a drive enforces them. It says nothing about the machine. The standing
// residuals are unchanged: a single-channel E-stop that needs a person; no external device monitoring (EDM); no guard interlock; no controller- or
// drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
import { readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const here = dirname(fileURLToPath(import.meta.url));
const consolePath = process.argv[2] ? resolve(process.argv[2]) : join(here, '..', 'webui', 'operator-console.html');
const pagePath = process.argv[3] ? resolve(process.argv[3]) : join(here, '..', 'webui', 'index.html');
const consoleHtml = readFileSync(consolePath, 'utf8');
const mainHtml = readFileSync(pagePath, 'utf8');

let failures = 0;
let collecting = null;   // while a mutant runs: an array that receives the failed check names, and nothing is printed
function check(ok, name, detail = '') {
  if (collecting) { if (!ok) collecting.push(name); return; }
  if (ok) console.log(`PASS ${name}`);
  else { console.log(`FAIL ${name}` + (detail ? ` (${detail})` : '')); failures++; }
}

// The script of the page, and the ids its HTML has (a getElementById of any other id answers null, as the browser does).
const scriptMatch = /<script>([\s\S]*)<\/script>\s*<\/body>/.exec(consoleHtml);
check(!!scriptMatch, 'the console has one script, the last element of its body');
if (!scriptMatch) { console.log(`${failures} check(s) failed`); process.exit(1); }
const ids = new Set([...consoleHtml.slice(0, scriptMatch.index).matchAll(/\bid="([^"]+)"/g)].map(m => m[1]));

// The main page's Persian texts for the two refusals the console words as tooltips.
function mainPageText(code) {
  const m = new RegExp("\\n  " + code + ": '([^']*)',").exec(mainHtml);
  return m ? m[1] : null;
}
const noPurgeFa = mainPageText('head_plc_no_purge');
const noBlowFa = mainPageText('head_plc_no_blow');
check(noPurgeFa !== null && noBlowFa !== null, 'the main page has the Persian texts of head_plc_no_purge and head_plc_no_blow');

// A stub element: enough of the DOM for this script.
function makeEl(id) {
  const el = {
    id, textContent: '', innerHTML: '', value: '1', checked: false, disabled: false, title: '', children: [], style: {},
    classList: { toggle() {}, add() {}, remove() {} },
    appendChild(c) { this.children.push(c); return c; },
    setAttribute() {}, scrollIntoView() {}, animate() {},
  };
  return el;
}

// Runs the console's script with a machine that answers as `scenario` says. Returns the context and what was asked.
async function run(source, scenario) {
  const els = new Map();
  const getEl = id => { if (!ids.has(id)) return null; if (!els.has(id)) els.set(id, makeEl(id)); return els.get(id); };
  const sel = new Map();
  const calls = [];
  const confirms = [];
  let bootError = null;
  const document = {
    hidden: false,
    getElementById: getEl,
    querySelector: s => { if (!sel.has(s)) sel.set(s, makeEl(s)); return sel.get(s); },
    createElement: () => makeEl(''),
  };
  // The selNoz select starts as the static page has it: twelve options. Its value is the first.
  const selNoz = getEl('selNoz');
  selNoz.innerHTML = [...consoleHtml.matchAll(/<option value="(\d+)">[^<]*<\/option>/g)].map(m => m[0]).join('');
  const respond = (url, opts) => {
    calls.push({ url, method: opts && opts.method ? opts.method : 'GET' });
    const body = scenario.answer(url);
    return Promise.resolve({ json: async () => { if (body === undefined) throw new Error('not json'); return body; } });
  };
  const ctx = vm.createContext({
    document, fetch: respond, confirm: t => { confirms.push(String(t)); return true; }, setInterval: () => 0, console,
    window: {}, encodeURIComponent, Number, Math, Array, Object, JSON, String, parseInt, parseFloat, Promise, Date,
  });
  const onRejection = e => { bootError = e; };
  process.on('unhandledRejection', onRejection);
  vm.runInContext(source, ctx);
  for (let i = 0; i < 50; i++) await new Promise(r => setImmediate(r));
  process.off('unhandledRejection', onRejection);
  return { ctx, els, getEl, calls, confirms, bootError, ev: expr => vm.runInContext(expr, ctx) };
}

const STATUS = { armed: false, armed_by: '-', x: 0, y: 0, board_x: null, board_y: null, valves: {}, words: [], signals: [], z_zeroed: [], link_up: [], reset_ok_ms: null, start_req_ms: null, limit_ms: null, watching_ms: null, last: 'status' };
function machine(hb, extra = {}) {
  const m = { controller: 'ZMotion ZMC', gantry_controller: '192.168.1.116:1000', head_controller: 'x', nozzles: 12, feeders: 80, ...extra };
  if (hb !== undefined) m.head_backend = hb;
  return m;
}
function scenario(hb, extra) {
  return {
    answer: url => {
      if (url === '/api/machine') return machine(hb, extra);
      if (url === '/api/status') return STATUS;
      if (url.startsWith('/api/head/z?')) return { error: 'Nozzle height is unknown: only up moves are allowed, at most 2 mm each. Nothing was sent.', code: 'z_unknown_raise_cap' };
      return {};
    },
  };
}
const count = (s, needle) => s.split(needle).length - 1;

// The checks, for one console source. `tag` names the run in the output.
async function checks(source) {
  // 1. no head_backend field (an older server): twelve nozzles, as before.
  {
    const w = await run(source, scenario(undefined));
    w.ev('paint(' + JSON.stringify(STATUS) + ')');
    const grid = w.getEl('nozzlesGrid').innerHTML;
    check(count(grid, '<b>Nozzle ') === 12, 'no head_backend field: the nozzle grid has twelve nozzles', String(count(grid, '<b>Nozzle ')));
    check(count(w.getEl('valvesGrid').innerHTML, "toggleValve(") === 12, 'no head_backend field: the valve grid has twelve valves');
    check(count(w.getEl('zgrid').innerHTML, 'Z') >= 12 && count(w.getEl('zgrid').innerHTML, '<span') === 12, 'no head_backend field: twelve Z chips');
    check(!grid.includes(' disabled'), 'no head_backend field: the purge buttons are enabled');
    check(w.getEl('btnAllBlowOff').disabled === false && w.getEl('headTitle').textContent === '', 'no head_backend field: ALL BLOW OFF is enabled and the heading is untouched');
    w.confirms.length = 0;
    w.calls.length = 0;
    await w.ev('allZUp()');
    const zs = w.calls.filter(c => c.url.startsWith('/api/head/z?')).map(c => c.url);
    check(JSON.stringify(zs) === JSON.stringify([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12].map(n => `/api/head/z?nozzle=${n}&steps=-2000`)),
      'no head_backend field: ALL Z UP asks for nozzles 1 to 12 in order, steps -2000', zs.join(' '));
    check(w.confirms[0] === 'Confirm ALL 12 Z axes UP (-2000 steps)?', 'no head_backend field: the confirmation text is unchanged', w.confirms[0]);
  }
  // 2. vendor-udp, with nozzles_effective 8 (a configured count of eight): the console still draws twelve (departure 3 of the S13 entry).
  {
    const w = await run(source, scenario({ kind: 'vendor-udp', host: '192.168.2.116', port: 2000, nozzles_effective: 8, parked: [] }));
    w.ev('paint(' + JSON.stringify(STATUS) + ')');
    check(count(w.getEl('nozzlesGrid').innerHTML, '<b>Nozzle ') === 12, 'vendor-udp: twelve nozzles whatever nozzles_effective says');
    check(w.getEl('btnAllBlowOff').disabled === false, 'vendor-udp: ALL BLOW OFF stays enabled');
  }
  // 3. head-PLC backends and refused: eight nozzles, caps, tooltips.
  for (const kind of ['plc-sim', 'plc-bench', 'plc-t13', 'plc-machine', 'refused']) {
    const w = await run(source, scenario({ kind, host: '127.0.0.1', port: 5020, nozzles_effective: 8, parked: [5, 7] }));
    w.ev('paint(' + JSON.stringify(STATUS) + ')');
    const grid = w.getEl('nozzlesGrid').innerHTML;
    check(count(grid, '<b>Nozzle ') === 8, `${kind}: the nozzle grid has eight nozzles`, String(count(grid, '<b>Nozzle ')));
    check(count(w.getEl('valvesGrid').innerHTML, 'toggleValve(') === 8, `${kind}: the valve grid has eight valves`);
    check(count(w.getEl('zgrid').innerHTML, '<span') === 8, `${kind}: eight Z chips`);
    check(count(w.getEl('selNoz').innerHTML, '<option') === 8, `${kind}: the nozzle select has eight options`, w.getEl('selNoz').innerHTML);
    check(w.getEl('headTitle').textContent.includes('Head PLC') && w.getEl('headTitle').textContent.includes('8-Nozzle'), `${kind}: the head heading names the head PLC and eight nozzles`, w.getEl('headTitle').textContent);
    check(w.getEl('nozLabel').textContent.includes('1..8') && w.getEl('btnAllVacOn').textContent.includes('1..8'), `${kind}: the select label and All Vacuum ON name the count`);
    check(w.getEl('valvesTitle').textContent.includes('no blow-off valve'), `${kind}: the valves heading says there is no blow-off valve`, w.getEl('valvesTitle').textContent);
    check(count(grid, ' disabled title=') === 8 && noPurgeFa !== null && count(grid, noPurgeFa) === 8, `${kind}: all eight purge buttons are disabled with the Persian tooltip of head_plc_no_purge`, String(count(grid, ' disabled title=')));
    check(w.getEl('btnAllBlowOff').disabled === true && w.getEl('btnAllBlowOff').title === noBlowFa, `${kind}: ALL BLOW OFF is disabled with the Persian tooltip of head_plc_no_blow`, w.getEl('btnAllBlowOff').title);
    check(count(grid, 'Nozzle 5 (E) - parked') === 1 && count(grid, 'Nozzle 7 (G) - parked') === 1 && count(grid, '- parked') === 2, `${kind}: nozzles 5 and 7 are marked parked and no other`);
    const pills = w.getEl('boards').innerHTML;
    check(pills.includes('Head PLC') && pills.includes('127.0.0.1:5020') && !pills.includes('192.168.2.116'), `${kind}: the board list names the head PLC and its address, not the vendor head board`, pills);
    w.confirms.length = 0;
    w.calls.length = 0;
    await w.ev('allZUp()');
    const zs = w.calls.filter(c => c.url.startsWith('/api/head/z?')).map(c => c.url);
    check(JSON.stringify(zs) === JSON.stringify([1, 2, 3, 4, 6, 8].map(n => `/api/head/z?nozzle=${n}&steps=-2000`)), `${kind}: ALL Z UP asks for nozzles 1, 2, 3, 4, 6 and 8 only`, zs.join(' '));
    check(w.confirms[0].includes('ALL 6 Z axes') && w.confirms[0].includes('5 and 7') && w.confirms[0].includes('parked'), `${kind}: the confirmation names six axes and the parked pair`, w.confirms[0]);
    const line = w.getEl('last').textContent;
    check(line.includes('0 of 6 commands accepted') && line.includes('z_unknown_raise_cap') && line.includes('Z1:') && line.includes('Z8:'), `${kind}: the server's refusals are reported in the status line`, line);
  }
  // 4. a PLC answer that overstates the count is capped at eight by the page, and one that understates it is followed.
  {
    const w = await run(source, scenario({ kind: 'plc-sim', host: '127.0.0.1', port: 5020, nozzles_effective: 12, parked: [5, 7] }));
    w.ev('paint(' + JSON.stringify(STATUS) + ')');
    check(count(w.getEl('nozzlesGrid').innerHTML, '<b>Nozzle ') === 8, 'plc-sim: a count above eight is capped at eight');
    const v = await run(source, scenario({ kind: 'plc-sim', host: '127.0.0.1', port: 5020, nozzles_effective: 6, parked: [5, 7] }));
    v.ev('paint(' + JSON.stringify(STATUS) + ')');
    check(count(v.getEl('nozzlesGrid').innerHTML, '<b>Nozzle ') === 6, 'plc-sim: a configured count of six gives six nozzles');
    const n = await run(source, scenario({ kind: 'plc-sim' }));
    n.ev('paint(' + JSON.stringify(STATUS) + ')');
    check(count(n.getEl('nozzlesGrid').innerHTML, '<b>Nozzle ') === 8 && n.ev('headCaps.parked.join()') === '5,7', 'plc-sim: a field without a count or a parked list gives eight nozzles with 5 and 7 parked');
    check(n.getEl('boards').innerHTML.includes('no address'), 'plc-sim: a field without an address says so and shows no vendor address');
  }
  // 4b. combined review fix (g1 item 27): a refused backend carries the server's recorded cause, shown with the missing address; markup in it is blanked.
  {
    const r = await run(source, scenario({ kind: 'refused', host: '', port: 0, nozzles_effective: 8, parked: [5, 7], why: 'plc.port is not a port number from 1 to 65535 <b>x</b>' }));
    const html = r.getEl('boards').innerHTML;
    check(html.includes('no address (head backend refused: plc.port is not a port number from 1 to 65535') && !html.includes('<b>x</b>'), 'refused: the board list shows the recorded cause, with its markup blanked', html);
    const q = await run(source, scenario({ kind: 'plc-sim', host: '', port: 0, nozzles_effective: 8, parked: [5, 7], why: 'not for a backend that is not refused' }));
    check(!q.getEl('boards').innerHTML.includes('not for a backend'), 'plc-sim: a cause is shown for a refused backend only', q.getEl('boards').innerHTML);
  }
  // 5. the board list: a server list has its vendor head entry replaced under a PLC, and is untouched under vendor-udp.
  {
    const list = [{ vendor: 'ZMotion ZMC303X', addr: '192.168.0.11:502' }, { vendor: 'Vendor Gantry Board', addr: '192.168.1.116:1000' }, { vendor: 'Vendor Head Controller', addr: '192.168.2.116:2000' }];
    const p = await run(source, scenario({ kind: 'plc-sim', host: '127.0.0.1', port: 5020, nozzles_effective: 8, parked: [5, 7] }, { boards: list }));
    const pp = p.getEl('boards').innerHTML;
    check(pp.includes('ZMotion') && pp.includes('Vendor Gantry Board') && pp.includes('Head PLC') && !pp.includes('Vendor Head Controller') && !pp.includes('192.168.2.116'),
      'plc-sim: a server list keeps the ZMC and the gantry board and swaps the vendor head board for the head PLC', pp);
    const v = await run(source, scenario({ kind: 'vendor-udp', host: '192.168.2.116', port: 2000, nozzles_effective: 12, parked: [] }, { boards: list }));
    const vv = v.getEl('boards').innerHTML;
    check(vv.includes('Vendor Head Controller') && vv.includes('192.168.2.116:2000') && !vv.includes('Head PLC'), 'vendor-udp: a server list is shown as it came', vv);
  }
}

// The checks on the console as it is.
await checks(scriptMatch[1]);

// Mutants: the console's script is edited in one place and the checks above must fail.
const mutants = [
  ['the count cap of eight is dropped', 'Math.min(8, hb.nozzles_effective)', 'Math.min(12, hb.nozzles_effective)'],
  ['the head-PLC test counts vendor-udp as a PLC', "const plc = kind !== '' && kind !== 'vendor-udp';", "const plc = kind !== '';"],
  ['the head-PLC test counts only plc-sim', "const plc = kind !== '' && kind !== 'vendor-udp';", "const plc = kind === 'plc-sim';"],
  ['ALL Z UP does not skip the parked nozzles', 'const targets = all.filter(n => !headCaps.parked.includes(n));', 'const targets = all;'],
  ['the purge buttons stay enabled under a PLC', 'const noPurge = headCaps.plc ?', 'const noPurge = false ?'],
  ['ALL BLOW OFF stays enabled under a PLC', 'blow.disabled = true;', 'blow.disabled = false;'],
  ['the refusals of ALL Z UP are discarded again', "if (j && j.error) refused.push(", "if (false) refused.push("],
  ['the Z chips ignore the count', 'Array.from({length:headCaps.count}, (_, i) => {', 'Array.from({length:12}, (_, i) => {'],
  ['the valve grid ignores the count', "for (const i of headNozzles()) {\n    const isVac = !!v[`v_${i}`];\n    html += `\n      <button", "for (let i = 1; i <= 12; i++) {\n    const isVac = !!v[`v_${i}`];\n    html += `\n      <button"],
  ['the board list keeps the vendor head board', 'if (/head/i.test(String(b.vendor)) || /:2000$/.test(String(b.addr))) { swapped = true; return row; }', 'if (false) { swapped = true; return row; }'],
  ['the cause of a refused backend is not shown', "(headCaps.why ? ': ' + headCaps.why : '')", "''"],
  ['the cause is not blanked of markup', ".replace(/[<>&\"']/g, ' ')", ""],
  ['the caps are applied from the answer after the heading is drawn from nothing', 'setHeadCaps(m.head_backend);\n  applyHeadCaps();', 'applyHeadCaps();'],
];
const scriptText = scriptMatch[1];
for (const [name, from, to] of mutants) {
  const n = scriptText.split(from).length - 1;
  check(n === 1, `mutant "${name}" applies to exactly one place of the console`, String(n));
  if (n !== 1) continue;
  const caught = [];
  collecting = caught;
  try { await checks(scriptText.replace(from, to)); } catch (e) { caught.push('threw: ' + (e && e.message)); }
  collecting = null;
  check(caught.length > 0, `mutant "${name}" is caught by the checks`, caught.length ? '' : 'every check still passed');
}

console.log(failures === 0 ? 'all checks passed' : `${failures} check(s) failed`);
process.exit(failures === 0 ? 0 : 1);
