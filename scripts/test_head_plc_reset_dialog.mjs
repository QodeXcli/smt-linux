// Offline test of the Reset dialog of the main page under a head PLC (webui/index.html: HEAD_PLC_RESET_DLG_FA, headPlcResetModel, headPlcResetQuery,
// headPlcResetBuild, headPlcResetDialog and their call in pressResetRun; docs/HEAD-BACKEND.md sections 4.2 and 4.3, step S11d; docs/SAFETY-RESIDUALS.md,
// 2026-11-04, step S11d). It runs the page's own dialog code in a node vm against a recording stub DOM and checks what the dialog shows, what a tick
// turns into on the Reset request, and what a closed dialog sends. It opens no socket and sends nothing: api() is a function of this test.
//
//   node scripts/test_head_plc_reset_dialog.mjs [path/to/index.html]
//
// What it checks: the model reads /api/status.head_plc (a vendor backend or a missing block is not a PLC dialog; a nozzle row is homed, raised by count, asked
// or other, never two; the parked pair is never asked); the query carries a confirmation only when the model has a line for it, never for an unconfirmable
// command, and a nozzle only when the model lists it as unknown (declared=2:3, ascending); r8_look only while the parked pair is not declared; the dialog's
// boxes start unticked, the "all" box ticks the nozzle boxes, its text is built with textContent, it shows the latched fault and the unresolved command,
// says that an unticked nozzle stops the Reset before the gantry moves, and says a tick is the operator's word; Reset resolves with the query, Cancel with
// null, a second open answers null; pressResetRun sends nothing when the dialog is cancelled, sends the query when it is not, and under vendor-udp asks the
// question it asked before and sends the bare route. Every check that a one-line edit of the page can defeat has a mutant: the page is edited and the checks
// must fail.
//
// Step S11e (docs/HEAD-BACKEND.md section 4.1): a nozzle row the server marks suspect is asked (it gets a box and a line with the server's reason as data) whatever
// else the row says (a valid count, homed, raised by count), and a parked nozzle is not asked even when its row says suspect.
//
// WARNING A green run says the page's dialog turns the answers it is given into the request its code intends. It says nothing about the machine, and a tick
// is the operator's word: nothing measures that a nozzle is at its top (residual 13), and the PLC takes SET_COUNT 0 as the zero. The dialog is a form: it stops
// nothing and is not a safety function, and the server enforces what it enforced before. The Persian labels are pending the owner's native review. The
// standing residuals are unchanged: a single-channel E-stop that needs a person; no external device monitoring (EDM); no guard interlock; no controller- or
// drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const here = dirname(fileURLToPath(import.meta.url));
const pagePath = resolve(process.argv[2] || join(here, '..', 'webui', 'index.html'));

let failures = 0;
let collecting = null;   // while a mutant runs: an array that receives the failed check names, and nothing is printed
function check(ok, name, detail = '') {
  if (collecting) { if (!ok) collecting.push(name); return; }
  if (ok) console.log(`PASS ${name}`);
  else { console.log(`FAIL ${name}` + (detail ? ` (${detail})` : '')); failures++; }
}

const html = readFileSync(pagePath, 'utf8');
const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
if (scripts.length !== 1) { console.log(`FAIL the page has exactly one inline script (found ${scripts.length})`); process.exit(1); }
const code = scripts[0][2];
const syntax = spawnSync(process.execPath, ['--check', '-'], { input: code, encoding: 'utf8' });
check(syntax.status === 0, 'node --check on the whole inline script', (syntax.stderr || '').trim().split('\n').slice(0, 3).join(' | '));
if (syntax.status !== 0) process.exit(1);

// The dialog's code, between its header and the sensor check; the digit helper; pressResetRun.
const startAt = code.indexOf('// ---- Step S11d (docs/HEAD-BACKEND.md section 4.3;');
const endAt = code.indexOf('// The sensor check, as one press.');
check(startAt > 0 && endAt > startAt, 'the dialog code sits between its S11d header and the sensor check');
const BLOCK = startAt > 0 && endAt > startAt ? code.slice(startAt, endAt) : '';
const faNumLine = (code.match(/^const faNum = .*;$/m) || [''])[0];
check(faNumLine !== '', "faNum, the page's digit helper, is found");
const pStart = code.indexOf('async function pressResetRun() {');
const pEnd = pStart > 0 ? code.indexOf('\n}\n', pStart) : -1;
check(pStart > 0 && pEnd > pStart, 'pressResetRun is found');
const PRESS = pStart > 0 && pEnd > pStart ? code.slice(pStart, pEnd + 3) : '';
if (!BLOCK || !PRESS || !faNumLine) { console.log(`${failures} check(s) failed`); process.exit(1); }

check(BLOCK.includes('.textContent = ') && !BLOCK.includes('innerHTML'), 'the dialog writes its text with textContent, never innerHTML');
check(/PENDING THE OWNER'S NATIVE REVIEW/.test(BLOCK), "the dialog's Persian is marked pending the owner's native review");
check(/not a safety function/.test(BLOCK) && /residual 13/.test(BLOCK) && /single-channel/.test(BLOCK) && /no external device monitoring/.test(BLOCK) && /racking/.test(BLOCK), "the dialog's header keeps the warning and the standing residuals");
check(!/innerHTML|eval\(|new Function|document\.write/.test(BLOCK), 'the dialog uses no innerHTML, eval, Function or document.write');

// ------------------------------------ a recording stub DOM ------------------------------------
function makeDoc() {
  const doc = { created: [], body: null, openCount: 0 };
  const el = tag => {
    const e = {
      tag, id: '', type: '', dir: '', style: {}, children: [], parentNode: null, _text: '', checked: false, onclick: null, onchange: null, attrs: {},
      appendChild(c) { c.parentNode = this; this.children.push(c); if (this === doc.body) doc.openCount++; return c; },
      removeChild(c) { const i = this.children.indexOf(c); if (i >= 0) this.children.splice(i, 1); c.parentNode = null; return c; },
      setAttribute(k, v) { this.attrs[k] = v; },
    };
    Object.defineProperty(e, 'textContent', { get() { return this._text; }, set(v) { this._text = String(v); } });
    doc.created.push(e);
    return e;
  };
  doc.createElement = el;
  doc.body = el('body');
  doc.body.appendChild = function (c) { c.parentNode = this; this.children.push(c); doc.openCount++; return c; };
  return doc;
}
function walk(e, f) { f(e); for (const c of e.children) walk(c, f); }
function textOf(e) { const t = []; walk(e, x => { if (x._text) t.push(x._text); }); return t.join('\n'); }
function byId(root, id) { let r = null; walk(root, x => { if (x.id === id) r = x; }); return r; }
function allBoxes(root) { const r = []; walk(root, x => { if (x.tag === 'input' && x.type === 'checkbox') r.push(x); }); return r; }

// ------------------------------------ a context for one run ------------------------------------
function load(block, press) {
  const doc = makeDoc();
  const log = { api: [], logs: [], confirms: [], toasts: [], refresh: 0, held: 0 };
  const ctx = {
    document: doc, console, JSON, Number, String, Array, Object, Promise, Math,
    machineState: {},
    stopLegsResetLineFa: () => 'آخرین توقف: لغو آزمایشی\n',
    prdResetHeldConfirm: async () => { log.held++; return true; },
    logAction: m => log.logs.push(String(m)),
    confirm: t => { log.confirms.push(String(t)); return log.confirmAnswer !== false; },
    api: async u => { log.api.push(String(u)); return { last: 'reset done' }; },
    setupRefresh: () => { log.refresh++; },
    showToast: m => log.toasts.push(String(m)),
    headResetFa: m => String(m),
  };
  vm.createContext(ctx);
  vm.runInContext(`${faNumLine}\n${block}\n${press}`, ctx, { filename: 'reset-dialog-block.js' });
  return { ctx, doc, log, ev: e => vm.runInContext(e, ctx) };
}
const clone = o => JSON.parse(JSON.stringify(o));
// Waits for a promise by letting the event loop turn, with no timer: a promise that is still pending after that is a page that waits for an answer nobody
// gives (a dialog that never closes). Returns its value, { rejected } for a rejection, and HANG for a promise still pending.
const HANG = { hang: true };
async function settle(p) {
  let done = false;
  let val;
  Promise.resolve(p).then(v => { done = true; val = v; }, e => { done = true; val = { rejected: e }; });
  for (let i = 0; i < 25 && !done; i++) await new Promise(r => setImmediate(r));
  return done ? val : HANG;
}

// A status the way the server's Get-HeadPlcStatusBlock states it: nozzle 1 homed, 2 and 3 with COUNT_VALID clear (asked), 4 raised by count, 5 and 7
// parked, 6 valid but not homed with no raise (other), 8 homed.
function row(n, o = {}) { return { n, parked: false, cv: true, count: 0, homed: false, raise: false, reason: '', ...o }; }
const BASE_BLOCK = {
  active: true, backend: 'plc-sim', st_fresh: true, link_up: true, state: 'ARMED', boot: 3, boot_ack: 3, restart: false, epoch: 7, fault: null, unresolved: null,
  nozzles: [row(1, { homed: true }), row(2, { cv: false, reason: 'COUNT_VALID clear' }), row(3, { cv: false, reason: 'COUNT_VALID clear' }), row(4, { count: -120, raise: true }),
    row(5, { parked: true, cv: false }), row(6, { count: -40, reason: 'count below zero and no raise offered' }), row(7, { parked: true, cv: false }), row(8, { homed: true })],
  raise: [4], unknown: [2, 3], undeclared: [2, 3, 6], parked: [5, 7], r8_declared: false, assisted: { offered: false, margin_mm: null }, window_open: false, effective_nozzles: 8,
};
function status(over = {}, hb = 'plc-sim') {
  const s = { armed: false, gantry_enabled: false, head_backend: { backend: hb }, head_plc: { ...clone(BASE_BLOCK), ...over } };
  if (hb === null) delete s.head_backend;
  return s;
}

// ------------------------------------ the checks, for one source ------------------------------------
async function checks(block, press) {
  // 1. the model
  {
    const { ev, ctx } = load(block, press);
    const mod = s => { ctx.__s = s; return JSON.parse(ev('JSON.stringify(headPlcResetModel(__s))')); };
    const v1 = mod({ head_backend: { backend: 'vendor-udp' }, head_plc: clone(BASE_BLOCK) });
    check(v1.plc === false && v1.shown === false, '(1) under vendor-udp the model is not a PLC dialog, even when a head_plc block is there');
    const v2 = mod({});
    check(v2.plc === false, '(1) a status with no head_backend is not a PLC dialog');
    const v3 = mod({ head_backend: { backend: 'plc-bench' } });
    check(v3.plc === true && v3.shown === false, '(1) plc-bench with no head_plc block is a PLC dialog with nothing to show');
    const m = mod(status());
    check(m.plc && m.shown && m.state === 'ARMED' && m.boot === 3 && m.bootAck === 3, '(1) the model reads the PLC state, BOOT_COUNT and the acknowledged one');
    check(JSON.stringify(m.homed.map(r => r.n)) === '[1,8]', '(1) nozzles 1 and 8 are homed');
    check(JSON.stringify(m.raise.map(r => r.n)) === '[4]', '(1) nozzle 4 is raised by count');
    check(JSON.stringify(m.ask.map(r => r.n)) === '[2,3]', '(1) nozzles 2 and 3 (COUNT_VALID clear) are asked');
    check(JSON.stringify(m.other.map(r => r.n)) === '[6]' && m.other[0].reason.includes('no raise'), '(1) nozzle 6 (valid, below zero, no raise offered) is other, with the server reason');
    check(!m.ask.some(r => r.n === 5 || r.n === 7) && JSON.stringify(m.parked) === '[5,7]', '(1) the parked pair is never asked and is listed as parked');
    check(m.restart === null && m.unresolved === null && m.fault === null && m.r8Declared === false && m.assisted.offered === false, '(1) a quiet status has no restart, unresolved command, fault, declaration or assisted raise');
    const m2 = mod(status({ restart: true, boot: 4, boot_ack: 3, unresolved: { seq: '1234', op: 'MOVE_REL', consumed: false, unknown: false }, fault: { code: 12, text: 'axis fault' }, r8_declared: true, assisted: { offered: true, margin_mm: 1.5 } }));
    check(m2.restart && m2.restart.boot === 4 && m2.restart.ack === 3, '(1) a restart carries the new and the acknowledged BOOT_COUNT');
    check(m2.unresolved && m2.unresolved.seq === '1234' && m2.unresolved.op === 'MOVE_REL' && m2.unresolved.unknown === false, '(1) an unresolved command carries its sequence and operation');
    check(m2.fault && m2.fault.code === 12 && m2.fault.text === 'axis fault', '(1) a latched fault carries its code and words');
    check(m2.r8Declared === true && m2.assisted.offered === true && m2.assisted.margin === 1.5, '(1) the parked declaration and the assisted raise margin are read');
    const m3 = mod(status({ unresolved: { seq: '', op: 'MOVE_REL', unknown: true } }));
    check(m3.unresolved && m3.unresolved.unknown === true, '(1) an unresolved command without a sequence is unknown');
    const m4 = mod(status({ boot: 'x', nozzles: [null, 5, { n: 'a' }, row(2, { cv: false })] }));
    check(m4.boot === -1 && JSON.stringify(m4.ask.map(r => r.n)) === '[2]', '(1) a value that is not a whole number reads as missing and a nozzle row that is not an object is skipped');
    // Step S11e: suspect rows.
    const ms = mod(status({ nozzles: [row(1, { homed: true }), row(2, { suspect: true, suspect_cause: 'abort', reason: 'it is suspect (an abort)' }), row(3, { suspect: true, homed: true }),
      row(4, { suspect: true, raise: true, count: -5 }), row(5, { parked: true, cv: false, suspect: true }), row(6, { count: -40, reason: 'count below zero and no raise offered' }), row(8, { homed: true })] }));
    check(JSON.stringify(ms.suspect.map(r => r.n)) === '[2,3,4]' && JSON.stringify(ms.ask.map(r => r.n)) === '[2,3,4]', '(1) a suspect nozzle with a valid count is asked, even when its row says homed or raise', JSON.stringify(ms.ask.map(r => r.n)));
    check(JSON.stringify(ms.homed.map(r => r.n)) === '[1,8]' && ms.raise.length === 0 && JSON.stringify(ms.other.map(r => r.n)) === '[6]', '(1) ... and the others stay where they were (homed 1 and 8, no raise, nozzle 6 other)');
    check(!ms.ask.some(r => r.n === 5) && !ms.suspect.some(r => r.n === 5), '(1) a parked nozzle is not asked even when its row says suspect');
    check(ms.suspect[0].reason === 'it is suspect (an abort)', '(1) the suspect row carries the server reason');
    check(m.suspect.length === 0, '(1) a quiet status has no suspect nozzle');
  }

  // 2. the query
  {
    const { ev, ctx } = load(block, press);
    const q = (s, t) => {
      ctx.__m = JSON.parse(ev(`JSON.stringify(headPlcResetModel(${JSON.stringify(s)}))`)); ctx.__t = t;
      try { return ev('headPlcResetQuery(__m, __t)'); } catch (e) { return 'THROWS: ' + String(e && e.message); }
    };
    const full = status({ restart: true, boot: 4, boot_ack: 3, unresolved: { seq: '1234', op: 'MOVE_REL', unknown: false }, fault: { code: 12, text: 'axis fault' } });
    check(q(full, {}) === '', '(2) no tick gives no query');
    check(q(full, null) === '', '(2) a missing tick object gives no query');
    check(q(full, { restart: true }) === '?restart_ack=4', '(2) the restart tick sends the new BOOT_COUNT');
    check(q(full, { unresolved: true }) === '?stale_ack=1234', '(2) the unresolved tick sends the sequence');
    check(q(full, { fault: true }) === '?fault_seen=12', '(2) the fault tick sends the code');
    check(q(full, { nozzles: { 3: true, 2: true } }) === '?declared=2:3', '(2) the ticked nozzles go as declared, ascending, joined by :');
    check(q(full, { nozzles: { 2: true } }) === '?declared=2', '(2) a single ticked nozzle goes alone');
    check(q(full, { nozzles: { 2: false, 3: true } }) === '?declared=3', '(2) a nozzle ticked false is not declared');
    check(q(full, { nozzles: { 1: true, 4: true, 5: true, 6: true, 7: true, 8: true } }) === '', '(2) a tick for a nozzle the model does not list as unknown (homed, raised, parked, other) sends nothing');
    check(q(full, { r8: true }) === '?r8_look=1', '(2) the parked look sends r8_look=1');
    check(q(full, { restart: true, unresolved: true, fault: true, r8: true, nozzles: { 2: true, 3: true } }) === '?restart_ack=4&stale_ack=1234&fault_seen=12&declared=2:3&r8_look=1', '(2) every answer together, in a fixed order');
    const quiet = status();
    check(q(quiet, { restart: true, unresolved: true, fault: true }) === '', '(2) a confirmation the model has no line for sends nothing');
    const swapped = status({ nozzles: [row(3, { cv: false }), row(2, { cv: false })] });
    check(q(swapped, { nozzles: { 3: true, 2: true } }) === '?declared=2:3', '(2) ascending order does not depend on the order of the server rows');
    const unk = status({ unresolved: { seq: '', op: 'MOVE_REL', unknown: true } });
    check(q(unk, { unresolved: true }) === '', '(2) an unresolved command with no sequence cannot be confirmed: a tick sends nothing');
    const decl = status({ r8_declared: true });
    check(q(decl, { r8: true }) === '', '(2) the parked look is not sent once the pair is declared in this boot');
    const nopark = status({ parked: [] });
    check(q(nopark, { r8: true }) === '', '(2) the parked look is not sent when no nozzle is parked');
    // Step S11e: a suspect nozzle is declared by its tick, like an invalid one, and by nothing else.
    const susp = status({ nozzles: [row(1, { homed: true }), row(2, { suspect: true }), row(3, { suspect: true, homed: true }), row(6, { count: -40 })] });
    check(q(susp, { nozzles: { 2: true } }) === '?declared=2', '(2) the tick of a suspect nozzle goes as declared');
    check(q(susp, { nozzles: { 3: true, 2: true } }) === '?declared=2:3', '(2) ticks of two suspect nozzles go ascending');
    check(q(susp, { nozzles: { 1: true, 6: true } }) === '', '(2) a tick for a nozzle that is neither suspect nor unknown sends nothing');
    check(q(susp, {}) === '', '(2) a suspect nozzle that is not ticked is not declared');
  }

  // 3. the dialog's DOM
  {
    const t = load(block, press);
    const build = (s, arm) => { t.ctx.__m = JSON.parse(t.ev(`JSON.stringify(headPlcResetModel(${JSON.stringify(s)}))`)); t.ctx.__arm = arm; return t.ev('headPlcResetBuild(__m, document, __arm)'); };
    const d = build(status(), '');
    const txt = textOf(d.root);
    check(d.root.id === 'headPlcResetDlg' && d.root.attrs.role === 'dialog' && d.root.attrs['aria-modal'] === 'true', '(3) the root is a modal dialog');
    check(txt.includes('ریست با PLC هد'), '(3) the dialog has its title');
    check(txt.includes('گفتهٔ'), '(3) the dialog says a tick is the operator\'s word');
    check(txt.includes('آخرین توقف: لغو آزمایشی'), '(3) the dialog shows the last stop\'s line first');
    check(txt.includes('ARMED') && txt.includes('۳'), '(3) the dialog shows the PLC state and BOOT_COUNT');
    const ids = allBoxes(d.root).map(b => b.id).sort();
    check(JSON.stringify(ids) === JSON.stringify(['hprd_all', 'hprd_n2', 'hprd_n3', 'hprd_r8'].sort()), '(3) a quiet status asks for nozzles 2 and 3 (and an all box) and the parked look, and nothing else', ids.join(','));
    check(allBoxes(d.root).every(b => b.checked === false), '(3) every box starts unticked');
    check(txt.includes('ریست پیش از حرکت گانتری می‌ایستد'), '(3) the dialog says an unticked nozzle stops the Reset before the gantry moves');
    check(txt.includes('نازل ۶'), '(3) the other nozzle (6) is named, without a box');
    check(byId(d.root, 'hprd_go') && byId(d.root, 'hprd_cancel') && byId(d.root, 'hprd_go').type === 'button', '(3) the dialog has a Reset button and a Cancel button, both type=button');
    const tk0 = d.ticks();
    check(tk0.restart === false && tk0.unresolved === false && tk0.fault === false && tk0.r8 === false && Object.keys(tk0.nozzles).length === 0, '(3) ticks() of an untouched dialog is empty');
    byId(d.root, 'hprd_n3').checked = true;
    byId(d.root, 'hprd_r8').checked = true;
    const tk1 = d.ticks();
    check(tk1.nozzles[3] === true && tk1.nozzles[2] === undefined && tk1.r8 === true, '(3) ticks() reads the boxes that were ticked');
    const all = byId(d.root, 'hprd_all');
    all.checked = true;
    all.onchange();
    check(byId(d.root, 'hprd_n2').checked && byId(d.root, 'hprd_n3').checked, '(3) the all box ticks every asked nozzle');
    const dArm = build(status(), 'ARM-WARN');
    check(textOf(dArm.root).includes('ARM-WARN'), '(3) the arm warning given by the caller is shown');
    const dNo = build({ head_backend: { backend: 'plc-sim' } }, '');
    check(textOf(dNo.root).includes('در دسترس نیست') && !byId(dNo.root, 'hprd_n2') && byId(dNo.root, 'hprd_go'), '(3) with no head_plc block the dialog says the PLC state is unavailable, asks for no tick, and still offers Reset');

    const full = build(status({ restart: true, boot: 4, boot_ack: 3, unresolved: { seq: '1234', op: 'MOVE_REL', unknown: false }, fault: { code: 12, text: 'axis fault' }, r8_declared: true, assisted: { offered: true, margin_mm: 1.5 } }), '');
    const ftxt = textOf(full.root);
    const fids = allBoxes(full.root).map(b => b.id).sort();
    check(JSON.stringify(fids) === JSON.stringify(['hprd_all', 'hprd_fault', 'hprd_n2', 'hprd_n3', 'hprd_restart', 'hprd_unresolved'].sort()), '(3) a restart, an unresolved command and a fault each get a box, and the declared parked pair none', fids.join(','));
    check(ftxt.includes('axis fault') && ftxt.includes('۱۲'), '(3) the latched fault is shown with its code and words');
    check(ftxt.includes('MOVE_REL') && ftxt.includes('۱۲۳۴'), '(3) the unresolved command is shown with its operation and sequence');
    check(ftxt.includes('بالا بردن کمکی روشن است') && ftxt.includes('۱.۵'), '(3) the assisted raise is announced when offered, with its margin');
    check(!txt.includes('بالا بردن کمکی'), '(3) ... and not announced when it is not offered');
    check(ftxt.includes('در همین راه‌اندازی اعلام شده‌اند'), '(3) a declared parked pair is stated as declared, with no box');
    const unk = build(status({ unresolved: { seq: '', op: 'MOVE_REL', unknown: true } }), '');
    const uids = allBoxes(unk.root).map(b => b.id);
    check(!uids.includes('hprd_unresolved') && textOf(unk.root).includes('Disarm'), '(3) an unresolved command with no sequence has no box and says to Disarm');
    // Step S11e: a suspect nozzle gets its line, the server's reason as data and a box.
    const sd = build(status({ nozzles: [row(1, { homed: true }), row(2, { suspect: true, suspect_cause: 'abort', reason: 'it is suspect (an abort)' }), row(3, { cv: false })] }), '');
    const sdTxt = textOf(sd.root);
    const sids = allBoxes(sd.root).map(b => b.id).sort();
    check(sdTxt.includes('رویدادی دیده شده') && sdTxt.includes('نازل‌های ۲:'), '(3) a suspect nozzle is named in the suspect line', sdTxt.slice(0, 80));
    check(sdTxt.includes('it is suspect (an abort)'), '(3) ... with the server reason shown as data');
    let rsn = null; walk(sd.root, x => { if (x._text === 'نازل ۲: it is suspect (an abort)') rsn = x; });
    check(rsn !== null && rsn.dir === 'ltr', '(3) ... in a left-to-right line');
    check(JSON.stringify(sids) === JSON.stringify(['hprd_all', 'hprd_n2', 'hprd_n3', 'hprd_r8'].sort()), '(3) ... and it gets a box, with the invalid-count nozzle, the all box and the parked look', sids.join(','));
    check(!txt.includes('رویدادی دیده شده'), '(3) a quiet status shows no suspect line');
    byId(sd.root, 'hprd_n2').checked = true;
    check(sd.ticks().nozzles[2] === true, '(3) ticks() reads the box of a suspect nozzle');
  }

  // 4. the dialog's flow
  {
    const t = load(block, press);
    t.ctx.machineState = status();
    const p = t.ev('headPlcResetDialog(machineState)');
    const root = t.doc.body.children.find(c => c.id === 'headPlcResetDlg');
    check(!!root, '(4) the dialog is added to the page');
    const second = await settle(t.ev('headPlcResetDialog(machineState)'));
    check(second === null, '(4) a second dialog while one is open answers null and adds nothing');
    check(t.doc.body.children.filter(c => c.id === 'headPlcResetDlg').length === 1, '(4) ... and there is still one dialog');
    byId(root, 'hprd_n2').checked = true;
    byId(root, 'hprd_go').onclick();
    const a = await settle(p);
    check(a && a.query === '?declared=2', '(4) Reset resolves with the query of the ticks', JSON.stringify(a));
    check(!t.doc.body.children.some(c => c.id === 'headPlcResetDlg'), '(4) the dialog is removed on Reset');
    const p2 = t.ev('headPlcResetDialog(machineState)');
    const root2 = t.doc.body.children.find(c => c.id === 'headPlcResetDlg');
    check(!!root2, '(4) a new dialog can be opened after the first closed');
    byId(root2, 'hprd_n2').checked = true;
    byId(root2, 'hprd_cancel').onclick();
    const b = await settle(p2);
    check(b === null, '(4) Cancel resolves with null, whatever was ticked');
    check(!t.doc.body.children.some(c => c.id === 'headPlcResetDlg'), '(4) the dialog is removed on Cancel');
    // a build that throws closes cleanly
    t.ctx.document.createElement = () => { throw new Error('no dom'); };
    const c = await settle(t.ev('headPlcResetDialog(machineState)'));
    check(c === null, '(4) a dialog that cannot be built answers null and does not reject');
    t.ctx.document.createElement = makeDoc().createElement;
    const p3 = t.ev('headPlcResetDialog(machineState)');
    check(p3 && typeof p3.then === 'function', '(4) after a failed build the dialog can open again');
  }

  // 5. pressResetRun
  {
    const t = load(block, press);
    // PLC, cancelled
    t.ctx.machineState = status();
    let pr = t.ev('pressResetRun()');
    let root = t.doc.body.children.find(c => c.id === 'headPlcResetDlg');
    await new Promise(r => setImmediate(r));
    root = t.doc.body.children.find(c => c.id === 'headPlcResetDlg');
    check(!!root, '(5) under a PLC backend the Reset press opens the dialog');
    if (!root) return;
    check(t.log.confirms.length === 0, '(5) ... and does not ask the arm question (the dialog carries the arm warning)');
    check(t.log.api.length === 0, '(5) ... and sends nothing while the dialog is open');
    byId(root, 'hprd_cancel').onclick();
    await settle(pr);
    check(t.log.api.length === 0, '(5) a cancelled dialog sends nothing');
    check(t.log.logs.some(l => l.includes('ریست فرستاده نشد')), '(5) ... and the press says nothing was sent');
    check(t.log.refresh === 0, '(5) ... and reads no checklist (nothing was asked)');
    // PLC, Reset with a tick
    pr = t.ev('pressResetRun()');
    await new Promise(r => setImmediate(r));
    root = t.doc.body.children.find(c => c.id === 'headPlcResetDlg');
    byId(root, 'hprd_n3').checked = true;
    byId(root, 'hprd_n2').checked = true;
    byId(root, 'hprd_go').onclick();
    await settle(pr);
    check(t.log.api.length === 1 && t.log.api[0] === '/api/datum/reset?declared=2:3', '(5) Reset sends the route with the ticked nozzles', t.log.api.join(' | '));
    check(t.log.refresh === 1, '(5) the checklist is read again after the Reset');
    check(t.log.confirms.length === 0, '(5) ... with no confirm() on the way');
    // PLC, Reset with no tick
    pr = t.ev('pressResetRun()');
    await new Promise(r => setImmediate(r));
    root = t.doc.body.children.find(c => c.id === 'headPlcResetDlg');
    byId(root, 'hprd_go').onclick();
    await settle(pr);
    check(t.log.api[1] === '/api/datum/reset', '(5) Reset with nothing ticked sends the bare route (the server then declares nothing and stops before the gantry moves)', t.log.api.join(' | '));
    // vendor-udp, disarmed: the question it always asked, then the bare route
    const v = load(block, press);
    v.ctx.machineState = { armed: false, gantry_enabled: false, head_backend: { backend: 'vendor-udp' } };
    await settle(v.ev('pressResetRun()'));
    check(v.log.confirms.length === 1 && v.log.confirms[0].includes('دست روی E-Stop باشد') && v.log.confirms[0].includes('لغو آزمایشی'), '(5) under vendor-udp, disarmed, the Reset asks the arm question as before, with the last stop first');
    check(v.log.api.length === 1 && v.log.api[0] === '/api/datum/reset', '(5) ... and then sends the bare route');
    check(!v.doc.body.children.some(c => c.id === 'headPlcResetDlg'), '(5) ... and opens no dialog');
    const v2 = load(block, press);
    v2.log.confirmAnswer = false;
    v2.ctx.machineState = { armed: false, gantry_enabled: false };
    await settle(v2.ev('pressResetRun()'));
    check(v2.log.api.length === 0, '(5) under vendor-udp a declined question sends nothing');
    const v3 = load(block, press);
    v3.ctx.machineState = { armed: true, gantry_enabled: true, head_backend: { backend: 'vendor-udp' } };
    await settle(v3.ev('pressResetRun()'));
    check(v3.log.confirms.length === 0 && v3.log.api.length === 1, '(5) under vendor-udp, armed, the Reset asks nothing and sends the route');
  }
}

// ------------------------------------ run ------------------------------------
await checks(BLOCK, PRESS);

// ------------------------------------ mutants ------------------------------------
// Each mutant edits the page's code in one place; the checks must fail for it. A from-text that is not found exactly once is a failure of the test.
const mutants = [
  ['declared-dropped', 'b', "  if (dec.length) p.push('declared=' + dec.join(':'));", '  if (false) p.push(0);'],
  ['declared-from-all-ticks', 'b', "for (const r of m.ask) if (tk.nozzles && tk.nozzles[r.n] === true && !dec.includes(r.n)) dec.push(r.n);", "for (const k of Object.keys(tk.nozzles || {})) if (tk.nozzles[k] === true) dec.push(Number(k));"],
  ['declared-unsorted', 'b', "  dec.sort((a, b) => a - b);\n", ''],
  ['boxes-start-ticked', 'b', "cb.type = 'checkbox';", "cb.type = 'checkbox'; cb.checked = true;"],
  ['unknown-command-confirmable', 'b', "if (tk.unresolved && m.unresolved && !m.unresolved.unknown)", "if (tk.unresolved && m.unresolved)"],
  ['parked-look-after-declared', 'b', "if (tk.r8 && m.parked.length && !m.r8Declared)", "if (tk.r8 && m.parked.length)"],
  ['parked-look-without-parked', 'b', "if (tk.r8 && m.parked.length && !m.r8Declared)", "if (tk.r8 && !m.r8Declared)"],
  ['restart-ack-constant', 'b', "p.push('restart_ack=' + m.restart.boot)", "p.push('restart_ack=0')"],
  ['restart-without-line', 'b', "if (tk.restart && m.restart && m.restart.boot >= 0)", "if (tk.restart)"],
  ['cancel-sends', 'b', "dlg.cancel.onclick = () => close(null);", "dlg.cancel.onclick = () => close({ query: '' });"],
  ['go-drops-query', 'b', "dlg.go.onclick = () => close({ query: headPlcResetQuery(m, dlg.ticks()) });", "dlg.go.onclick = () => close({ query: '' });"],
  ['text-as-html', 'b', "if (text !== undefined && text !== null) e.textContent = text;", "if (text !== undefined && text !== null) e.innerHTML = text;"],
  ['all-box-inert', 'b', "all.onchange = () => { for (const r of m.ask) boxes['n' + r.n].checked = all.checked === true; };", "all.onchange = () => {};"],
  ['parked-asked', 'b', "    if (r.parked === true) continue;\n", ''],
  ['parked-always-boxed', 'b', "      if (m.r8Declared) line(D.parkedDone);\n      else tick('r8', D.parkedTick);", "      tick('r8', D.parkedTick);"],
  ['other-nozzle-ticked', 'b', "    else if (!row.cv) m.ask.push(row);\n    else m.other.push(row);", "    else m.ask.push(row);"],
  ['suspect-not-asked', 'b', "if (row.suspect) { m.ask.push(row); m.suspect.push(row); }", "if (false) { m.suspect.push(row); }"],
  ['suspect-after-homed', 'b', "    if (row.suspect) { m.ask.push(row); m.suspect.push(row); }\n    else if (r.homed === true) m.homed.push(row);", "    if (r.homed === true) m.homed.push(row);\n    else if (row.suspect) { m.ask.push(row); m.suspect.push(row); }"],
  ['suspect-from-count-valid', 'b', "suspect: r.suspect === true, reason", "suspect: r.suspect === true && r.cv !== true, reason"],
  ['suspect-line-dropped', 'b', "    if (m.suspect.length) {\n", "    if (false) {\n"],
  ['suspect-reason-dropped', 'b', "for (const r of m.suspect) { const e = line(", "for (const r of []) { const e = line("],
  ['one-dialog-only-dropped', 'b', "    if (headPlcResetDlgOpen) { resolve(null); return; }\n", ''],
  ['build-failure-rejects', 'b', "      headPlcResetDlgOpen = false;\n      resolve(null);\n    }\n  });", "      headPlcResetDlgOpen = false;\n      throw e;\n    }\n  });"],
  ['press-bare-route', 'p', "api('/api/datum/reset' + resetQuery)", "api('/api/datum/reset')"],
  ['press-ignores-cancel', 'p', "if (!dlg) { logAction('ریست فرستاده نشد: پنجرهٔ ریست را بستید.'); return; }", "if (!dlg) { logAction('x'); }"],
  ['press-always-dialog', 'p', "if (headPlcResetModel(machineState).plc) {", "if (true) {"],
  ['press-never-dialog', 'p', "if (headPlcResetModel(machineState).plc) {", "if (false) {"],
  ['press-confirm-and-dialog', 'p', "  else if ((!machineState.armed || !machineState.gantry_enabled)", "  if ((!machineState.armed || !machineState.gantry_enabled)"],
  ['press-no-refresh', 'p', "finally { setupRefresh(); }", "finally { }"],
];
let killed = 0;
const survivors = [];
for (const [name, where, from, to] of mutants) {
  const src = where === 'p' ? PRESS : BLOCK;
  const n = src.split(from).length - 1;
  if (n !== 1) { console.log(`FAIL mutant ${name}: its from-text occurs ${n} times, not once`); failures++; continue; }
  const mb = where === 'b' ? BLOCK.replace(from, () => to) : BLOCK;
  const mp = where === 'p' ? PRESS.replace(from, () => to) : PRESS;
  collecting = [];
  let threw = null;
  try { await checks(mb, mp); } catch (e) { threw = e; }
  const failed = collecting;
  collecting = null;
  // A mutant is killed by a failed check, or by a page that no longer runs (a throw while the checks ran).
  if (threw instanceof SyntaxError) { console.log(`FAIL mutant ${name} is not valid JavaScript (${threw.message}): the mutant itself is wrong`); failures++; continue; }
  if (failed.length > 0 || threw) { killed++; console.log(`PASS mutant ${name} is killed by ${failed.length ? failed.length + ' check(s), first: ' + failed[0] : 'an error: ' + String(threw && threw.message).slice(0, 80)}`); }
  else { survivors.push(name); console.log(`FAIL mutant ${name} survived: every check passed on the edited page`); failures++; }
}
console.log(`mutants killed: ${killed} of ${mutants.length}`);
console.log(failures ? `${failures} check(s) failed` : 'all checks passed');
process.exit(failures ? 1 : 0);
