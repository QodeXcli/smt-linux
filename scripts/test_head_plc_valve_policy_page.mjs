// Offline test of the page's vacuum-on-stop line under a head PLC (webui/index.html: HEAD_PLC_VALVE_POLICY_FA, headPlcValvePolicyLine, renderHeadValvePolicyBadge, the
// header badge #badgeHeadValvePolicy, the line in the Reset dialog, and the call in updateUI; docs/HEAD-BACKEND.md sections 6.6 and 8.1, step S14b;
// docs/SAFETY-RESIDUALS.md, 2026-11-04, step S14b). It runs the page's own code in a node vm against a recording stub DOM and checks what the line says for each
// /api/status.head_plc.valve_policy object the server can produce. It opens no socket and sends nothing.
//
//   node scripts/test_head_plc_valve_policy_page.mjs [path/to/index.html]
//
// What it checks: the line is built by one pure function over the server's object; there are four variants (HOLD (PLC readback), DROP (PLC readback), the configured
// policy "configured, not read back", and a mismatch that names both); the page says HOLD or DROP (PLC readback) only when the server's state is `readback` AND its own
// read_name agrees with the configured policy, so an object that does not support it is never shown as read back; an object that is not an object gives no line; a
// configured name in another case, or none, is unread; every readback line carries the sentence that the readback is the PLC's word about a configuration word, a HOLD
// readback carries the sentence that a 0 is also the ladder's default (whatever the server's weak flag says), a DROP one says what drop does to a held part; a
// mismatch is the warn level and says that the arm should have been refused. The header badge is hidden under vendor-udp and with no head_backend, shown under plc-sim and
// plc-bench (an unread line when the status carries no head_plc block), gets the sentences as its title, and is hidden again when the backend changes back. The Reset
// dialog shows the line and its sentences after its state line when the status carries the object and shows none when it does not. The Persian texts are Persian, distinct,
// built with textContent only, and marked pending the owner's native review. Every check that a one-line edit of the page can defeat has a mutant: the page is edited
// and the checks must fail.
//
// WARNING A green run says the page shows the words its code intends for the object it is given. It says nothing about the machine, a valve, a held part, the PLC or
// what a stop does. The line is the PLC's word about a configuration word, not the state of a valve, the air or the vacuum, and for HOLD a readback of 0 is also the
// ladder's default, so the line cannot prove HOLD. It is a label, not a safety indication, and it is not a safety function. The Persian text is pending the owner's native
// review. The standing residuals are unchanged: a single-channel E-stop that needs a person; no external device monitoring (EDM); no guard interlock; no controller- or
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

// ------------------------------------ a recording stub DOM ------------------------------------
function makeDoc(ids = {}) {
  const doc = { created: [], body: null, byId: ids };
  const el = tag => {
    const e = {
      tag, id: '', type: '', dir: '', title: '', style: {}, children: [], parentNode: null, _text: '', checked: false, onclick: null, onchange: null, attrs: {},
      appendChild(c) { c.parentNode = this; this.children.push(c); return c; },
      removeChild(c) { const i = this.children.indexOf(c); if (i >= 0) this.children.splice(i, 1); c.parentNode = null; return c; },
      setAttribute(k, v) { this.attrs[k] = v; },
    };
    Object.defineProperty(e, 'textContent', { get() { return this._text; }, set(v) { this._text = String(v); } });
    doc.created.push(e);
    return e;
  };
  doc.createElement = el;
  doc.getElementById = id => (Object.prototype.hasOwnProperty.call(doc.byId, id) ? doc.byId[id] : null);
  doc.body = el('body');
  return doc;
}
function walk(e, f) { f(e); for (const c of e.children) walk(c, f); }
function textOf(e) { const t = []; walk(e, x => { if (x._text) t.push(x._text); }); return t.join('\n'); }

// ------------------------------------ the page's code, cut out of one source ------------------------------------
function cut(src) {
  const a = src.indexOf('// ---- Step S14b (docs/HEAD-BACKEND.md section 6.6;');
  const b = src.indexOf('// ---- end of Step S14b');
  const d0 = src.indexOf('// ---- Step S11d (docs/HEAD-BACKEND.md section 4.3;');
  const d1 = src.indexOf('// The sensor check, as one press.');
  const f = (src.match(/^const faNum = .*;$/m) || [''])[0];
  const u0 = src.indexOf('function updateUI(s) {');
  const u1 = u0 > 0 ? src.indexOf('\n}\n', u0) : -1;
  return {
    ok: a > 0 && b > a && d0 > 0 && d1 > d0 && f !== '' && u0 > 0 && u1 > u0,
    s14b: a > 0 && b > a ? src.slice(a, b) : '',
    dialog: d0 > 0 && d1 > d0 ? src.slice(d0, d1) : '',
    faNum: f,
    updateUI: u0 > 0 && u1 > u0 ? src.slice(u0, u1 + 3) : '',
  };
}
const SRC = cut(code);
check(SRC.ok, 'the S14b block, the S11d dialog block, faNum and updateUI are found');
if (!SRC.ok) { console.log(`${failures} check(s) failed`); process.exit(1); }

// A context with the S14b block (and, when withDialog, the dialog block as well) and a document that holds the badge's two elements.
function load(parts, withDialog) {
  const box = { id: 'badgeHeadValvePolicy', style: { display: 'none', color: '' }, title: '' };
  const span = { id: 'headValvePolicyText', _text: '', style: {} };
  Object.defineProperty(span, 'textContent', { get() { return this._text; }, set(v) { this._text = String(v); } });
  const doc = makeDoc({ badgeHeadValvePolicy: box, headValvePolicyText: span });
  const ctx = { document: doc, console, JSON, Number, String, Array, Object, Promise, Math, machineState: {}, stopLegsResetLineFa: () => '' };
  vm.createContext(ctx);
  vm.runInContext(`${parts.faNum}\n${parts.s14b}\n${withDialog ? parts.dialog : ''}`, ctx, { filename: 'valve-policy-block.js' });
  return { ctx, doc, box, span, ev: e => vm.runInContext(e, ctx) };
}
const clone = o => JSON.parse(JSON.stringify(o));

// The objects the server's Get-HeadPlcValvePolicyStatus produces (docs/HEAD-BACKEND.md section 8.1, step S14b).
const VP = {
  holdRead: { configured: 'hold', state: 'readback', read: 0, read_name: 'hold', weak: true, why: '' },
  dropRead: { configured: 'drop', state: 'readback', read: 1, read_name: 'drop', weak: false, why: '' },
  holdUnread: { configured: 'hold', state: 'unread', read: -1, read_name: '', weak: false, why: 'the PLC reports state IDLE, not ARMED' },
  dropUnread: { configured: 'drop', state: 'unread', read: -1, read_name: '', weak: false, why: 'the newest status line is stale' },
  holdSeesDrop: { configured: 'hold', state: 'mismatch', read: 1, read_name: 'drop', weak: false, why: 'ACTIVE_VALVE_POLICY reads 1' },
  dropSeesHold: { configured: 'drop', state: 'mismatch', read: 0, read_name: 'hold', weak: false, why: 'ACTIVE_VALVE_POLICY reads 0' },
  odd: { configured: 'hold', state: 'mismatch', read: 7, read_name: '', weak: false, why: 'ACTIVE_VALVE_POLICY reads 7' },
};
const hasPersian = s => /[؀-ۿ]/.test(s);

// ------------------------------------ the checks, for one source ------------------------------------
function checks(parts) {
  const S = parts.s14b;
  // 0. the block's own text
  check(S.includes('.textContent = ') && !/innerHTML|eval\(|new Function|document\.write/.test(S), 'the block writes with textContent and uses no innerHTML, eval, Function or document.write');
  check(/PENDING THE OWNER'S NATIVE REVIEW/.test(S), "the block's Persian is marked pending the owner's native review");
  check(/not a safety indication/.test(S) && /single-channel/.test(S) && /no external device monitoring/.test(S) && /racking/.test(S) && /106r/.test(S), "the block's header keeps the warning and the standing residuals");
  check(/drop is refused unless gate G3 is recorded/.test(S), "the block's header says that drop is refused unless gate G3 is recorded");

  const { ctx, ev } = load(parts, false);
  const L = vp => { ctx.__v = vp; return JSON.parse(ev('JSON.stringify(headPlcValvePolicyLine(__v))')); };

  // 1. the four variants
  const hr = L(VP.holdRead);
  check(hr && hr.key === 'readback_hold' && hr.level === 'info', '(1) HOLD, read back: the key readback_hold at the info level');
  check(hr && hr.text.includes('وکیوم هنگام توقف') && hr.text.includes('HOLD') && hr.text.includes('بازخوانی PLC') && !hr.text.includes('DROP'), '(1) ... the line says vacuum on stop, HOLD, and (PLC readback)');
  check(hr && hr.notes.length === 2 && hr.notes[0].includes('گفتهٔ PLC') && hr.notes[0].includes('پیکربندی'), '(1) ... the first sentence says the readback is the PLC\'s word about a configuration word, not a valve');
  check(hr && hr.notes[1].includes('۰') && hr.notes[1].includes('پیش') && hr.notes[1].includes('HOLD'), '(1) ... the second says that a 0 is also the default, so it does not prove HOLD');
  const dr = L(VP.dropRead);
  check(dr && dr.key === 'readback_drop' && dr.level === 'info' && dr.text.includes('DROP') && dr.text.includes('بازخوانی PLC') && !dr.text.includes('HOLD'), '(1) DROP, read back: the key readback_drop, the line says DROP and (PLC readback)');
  check(dr && dr.notes.length === 2 && dr.notes[0] === hr.notes[0] && dr.notes[1].includes('DROP') && dr.notes[1].includes('VALVE_STATE'), '(1) ... the sentences are the readback caveat and what drop does to a held part (belief cleared on VALVE_STATE)');
  const hu = L(VP.holdUnread);
  check(hu && hu.key === 'unread' && hu.level === 'info' && hu.text.includes('HOLD') && hu.text.includes('تنظیم') && hu.text.includes('بازخوانی نشده') && !hu.text.includes('بازخوانی PLC'), '(1) HOLD configured and not read back: the key unread, and the line does not say PLC readback');
  const du = L(VP.dropUnread);
  check(du && du.key === 'unread' && du.text.includes('DROP') && du.text.includes('بازخوانی نشده') && !du.text.includes('بازخوانی PLC'), '(1) DROP configured and not read back: the key unread');
  check(hu && hu.notes.length === 2 && hu.notes[0].includes('ARM') && hu.notes[0].includes('HOLD') && hu.notes[1] === hr.notes[0], '(1) ... the unread sentences say that the policy takes effect when an ARM latches it, and the readback caveat');
  const ms = L(VP.holdSeesDrop);
  check(ms && ms.key === 'mismatch' && ms.level === 'warn' && ms.text.includes('ناهمخوان') && ms.text.includes('HOLD') && ms.text.includes('DROP'), '(1) a mismatch (hold configured, the PLC reads drop): the key mismatch at the warn level, naming both');
  check(ms && ms.text.indexOf('HOLD') < ms.text.indexOf('DROP'), '(1) ... the configured policy is named first and the one read second');
  const ms2 = L(VP.dropSeesHold);
  check(ms2 && ms2.key === 'mismatch' && ms2.text.indexOf('DROP') < ms2.text.indexOf('HOLD') && ms2.level === 'warn', '(1) a mismatch the other way (drop configured, the PLC reads hold) names drop first');
  check(ms && ms.notes.length === 2 && ms.notes[0].includes('مسلح') && ms.notes[0].includes('رد شود') && ms.notes[1] === hr.notes[0], '(1) ... and says that the arm should have been refused, with the readback caveat');
  const od = L(VP.odd);
  check(od && od.key === 'mismatch' && od.text.includes('۷') && !od.text.includes('7'), '(1) a value that is no policy (7) is a mismatch that names it in Persian digits');
  check(new Set([hr.text, dr.text, hu.text, du.text, ms.text, ms2.text]).size === 6, '(1) the six lines differ from one another');

  // 2. the page trusts only a readback whose own words agree
  const dis = L({ configured: 'hold', state: 'readback', read: 1, read_name: 'drop', weak: true });
  check(dis && dis.key === 'mismatch' && dis.level === 'warn', '(2) a state "readback" whose read_name is not the configured policy is shown as a mismatch, not as a readback');
  const noName = L({ configured: 'hold', state: 'readback', read: 0, read_name: '', weak: true });
  check(noName && noName.key === 'unread', '(2) a state "readback" with no read_name is unread');
  const noRead = L({ configured: 'hold', state: 'readback', read: -1, read_name: 'hold', weak: true });
  check(noRead && noRead.key === 'readback_hold', '(2) a state "readback" with a matching read_name is a readback (the value is the server\'s to check)');
  const noCfg = L({ configured: '', state: 'readback', read: 0, read_name: 'hold' });
  check(noCfg && noCfg.key === 'unread' && !noCfg.text.includes('بازخوانی PLC') && noCfg.text.includes('؟'), '(2) a state "readback" with no configured policy is unread, and the policy is shown as unknown');
  const upper = L({ configured: 'HOLD', state: 'readback', read: 0, read_name: 'hold' });
  check(upper && upper.key === 'unread', '(2) a configured name in another case is unread (the server only says hold or drop)');
  const unk = L({ configured: 'hold', state: 'mysterious', read: 0, read_name: 'hold' });
  check(unk && unk.key === 'unread', '(2) a state the page does not know is unread');
  const mmNoCfg = L({ configured: '', state: 'mismatch', read: 1, read_name: 'drop' });
  check(mmNoCfg && mmNoCfg.key === 'unread', '(2) a mismatch with no configured policy is unread');
  const mmNoRead = L({ configured: 'hold', state: 'mismatch', read: -1, read_name: '' });
  check(mmNoRead && mmNoRead.key === 'unread', '(2) a mismatch with no value read is unread');
  check(JSON.stringify(L(null)) === 'null' && JSON.stringify(L(undefined)) === 'null' && JSON.stringify(L('hold')) === 'null' && JSON.stringify(L(7)) === 'null', '(2) a value that is not an object gives no line');
  const bare = L({});
  check(bare && bare.key === 'unread', '(2) an empty object is unread');
  const weakFalse = L({ configured: 'hold', state: 'readback', read: 0, read_name: 'hold', weak: false });
  check(weakFalse && weakFalse.notes.length === 2 && weakFalse.notes[1].includes('پیش'), '(2) a HOLD readback carries the default-is-0 sentence whatever the server\'s weak flag says');
  // an object whose number and name disagree contradicts itself: not a readback and not a mismatch, an unread line
  const clash1 = L({ configured: 'hold', state: 'readback', read: 1, read_name: 'hold', weak: true });
  check(clash1 && clash1.key === 'unread' && !clash1.text.includes('بازخوانی PLC'), '(2) a readback whose number (1) contradicts its name (hold) is unread, not a readback');
  const clash2 = L({ configured: 'drop', state: 'mismatch', read: 1, read_name: 'hold' });
  check(clash2 && clash2.key === 'unread', '(2) a mismatch whose number (1) contradicts its name (hold) is unread');
  const bigRead = L({ configured: 'hold', state: 'mismatch', read: 99999999999, read_name: '' });
  check(bigRead && bigRead.key === 'mismatch', '(2) a value above 32 bits is still a mismatch');

  // 3. the texts
  const D = JSON.parse(ev('JSON.stringify(HEAD_PLC_VALVE_POLICY_FA)'));
  const vals = Object.values(D);
  check(vals.every(v => typeof v === 'string' && v.length > 0), '(3) every text is a non-empty string');
  check(vals.filter(v => v !== D.unknown && v !== D.readNumber).every(hasPersian), '(3) every text carries Persian letters');
  check(vals.every(v => !/[يك]/.test(v)), '(3) no text uses the Arabic yeh or kaf (the Persian letters are used)');
  check(vals.every(v => !/[\u0600-\u06FF\u200c][A-Za-z]|[A-Za-z][\u0600-\u06FF\u200c]/.test(v)), '(3) no Latin letter is glued to a Persian letter or a half-space (a Latin word stands apart, in spaces or brackets)');
  check(new Set(vals).size === vals.length, '(3) no two texts are the same');
  check(D.hold.includes('HOLD') && D.drop.includes('DROP') && D.fromPlc.includes('PLC'), '(3) the words carry the Latin names HOLD, DROP and PLC');
  check(D.mismatch.includes('{cfg}') && D.mismatch.includes('{read}') && D.readNumber.includes('{n}'), '(3) the mismatch and number templates carry their placeholders');
  check(!/\{(cfg|read|n)\}/.test(hr.text + dr.text + hu.text + ms.text + od.text), '(3) no line shows a placeholder');

  // 4. the header badge
  const badge = (s) => {
    const w = load(parts, false);
    w.ctx.__s = s;
    w.ev('renderHeadValvePolicyBadge(__s)');
    return w;
  };
  const sPlc = (vpObj, backend = 'plc-sim') => ({ head_backend: { backend }, head_plc: { active: true, valve_policy: vpObj } });
  let w = badge({ head_backend: { backend: 'vendor-udp' }, head_plc: { valve_policy: VP.holdRead } });
  check(w.box.style.display === 'none' && w.span._text === '', '(4) under vendor-udp the badge is hidden and empty, even when a head_plc block is there');
  w = badge({});
  check(w.box.style.display === 'none' && w.span._text === '', '(4) a status with no head_backend leaves the badge hidden');
  w = badge(null);
  check(w.box.style.display === 'none', '(4) no status leaves the badge hidden');
  w = badge(sPlc(VP.holdRead));
  check(w.box.style.display === '' && w.span._text === hr.text, '(4) under plc-sim the badge shows the HOLD line');
  check(w.box.title === hr.notes.join('\n'), '(4) ... and its title holds the sentences');
  check(w.box.style.color === '', '(4) ... in the normal colour');
  w = badge(sPlc(VP.dropRead, 'plc-bench'));
  check(w.box.style.display === '' && w.span._text === dr.text, '(4) under plc-bench the badge shows the DROP line');
  w = badge(sPlc(VP.holdSeesDrop));
  check(w.box.style.display === '' && w.span._text === ms.text && w.box.style.color === 'var(--warn)', '(4) a mismatch is shown in the warning colour');
  w = badge({ head_backend: { backend: 'plc-sim' } });
  check(w.box.style.display === '' && w.span._text.includes('بازخوانی نشده') && !w.span._text.includes('بازخوانی PLC'), '(4) a PLC backend with no head_plc block shows an unread line, not a readback');
  w = badge(sPlc('hold'));
  check(w.box.style.display === '' && w.span._text.includes('بازخوانی نشده'), '(4) a valve_policy that is not an object is an unread line');
  {
    const w2 = load(parts, false);
    w2.ctx.__s = sPlc(VP.holdSeesDrop); w2.ev('renderHeadValvePolicyBadge(__s)');
    w2.ctx.__s = { head_backend: { backend: 'vendor-udp' } }; w2.ev('renderHeadValvePolicyBadge(__s)');
    check(w2.box.style.display === 'none' && w2.span._text === '' && w2.box.title === '', '(4) when the backend changes back to vendor-udp the badge is hidden, emptied and loses its title');
    w2.ctx.__s = sPlc(VP.holdRead); w2.ev('renderHeadValvePolicyBadge(__s)');
    check(w2.box.style.color === '', '(4) the warning colour does not stay after a mismatch is gone');
  }
  {
    const w3 = load(parts, false);
    w3.ctx.document = makeDoc({});
    let threw = false;
    try { w3.ctx.__s = sPlc(VP.holdRead); w3.ev('renderHeadValvePolicyBadge(__s)'); } catch (e) { threw = true; }
    check(!threw, '(4) a page without the badge elements does not throw');
  }

  // 5. the Reset dialog
  const dlgModel = (s) => {
    const w4 = load(parts, true);
    w4.ctx.__s = s;
    w4.ctx.__d = w4.doc;
    const m = w4.ev('headPlcResetModel(__s)');
    const dlg = w4.ev('headPlcResetBuild(headPlcResetModel(__s), __d, "")');
    return { m, text: textOf(dlg.root), w: w4 };
  };
  const full = (vpObj) => ({ armed: false, head_backend: { backend: 'plc-sim' }, head_plc: { active: true, backend: 'plc-sim', st_fresh: true, link_up: true, state: 'ARMED', boot: 3, boot_ack: 3, restart: false, fault: null, unresolved: null, nozzles: [], parked: [], r8_declared: false, assisted: { offered: false, margin_mm: null }, valve_policy: vpObj } });
  let dm = dlgModel(full(VP.holdRead));
  check(dm.m.valvePolicy && dm.m.valvePolicy.configured === 'hold', '(5) the model carries the valve_policy object');
  check(dm.text.includes(hr.text) && dm.text.includes(hr.notes[0]) && dm.text.includes(hr.notes[1]), '(5) the dialog shows the HOLD line and both sentences');
  const iState = dm.text.indexOf('PLC هد:');
  check(iState >= 0 && dm.text.indexOf(hr.text) > iState, '(5) ... after its state line');
  dm = dlgModel(full(VP.dropRead));
  check(dm.text.includes(dr.text) && dm.text.includes(dr.notes[1]), '(5) the dialog shows the DROP line and what drop does');
  dm = dlgModel(full(VP.holdSeesDrop));
  check(dm.text.includes(ms.text) && dm.text.includes(ms.notes[0]), '(5) the dialog shows a mismatch and its sentence');
  let colored = false;
  { const w5 = load(parts, true); w5.ctx.__s = full(VP.holdSeesDrop); w5.ctx.__d = w5.doc; const dlg = w5.ev('headPlcResetBuild(headPlcResetModel(__s), __d, "")'); walk(dlg.root, x => { if (x._text === ms.text && x.style.cssText && x.style.cssText.includes('#ff7b72')) colored = true; }); }
  check(colored, '(5) ... the mismatch line is in the alert colour');
  dm = dlgModel(full(undefined));
  check(dm.m.valvePolicy === null && !dm.text.includes('وکیوم هنگام توقف'), '(5) a status with no valve_policy shows no vacuum line in the dialog');
  dm = dlgModel(full('hold'));
  check(dm.m.valvePolicy === null && !dm.text.includes('وکیوم هنگام توقف'), '(5) a valve_policy that is not an object shows no vacuum line');
  {
    const w6 = load({ ...parts, s14b: '' }, true);
    w6.ctx.__s = full(VP.holdRead); w6.ctx.__d = w6.doc;
    const dlg = w6.ev('headPlcResetBuild(headPlcResetModel(__s), __d, "")');
    check(!textOf(dlg.root).includes('وکیوم هنگام توقف'), '(5) where the S14b block is not defined (the dialog\'s own page test) the dialog shows no vacuum line and does not throw');
  }

  // 6. updateUI calls the badge, in a try of its own
  const U = parts.updateUI;
  const iChip = U.indexOf('renderHeadBackendChip(s);');
  const iBadge = U.indexOf('try { renderHeadValvePolicyBadge(s); } catch (e) {}');
  check(iChip > 0 && iBadge > iChip, '(6) updateUI renders the vacuum badge after the backend chip, in a try of its own');
  const iHb = html.indexOf('id="badgeHeadBackend"');
  const iVb = html.indexOf('id="badgeHeadValvePolicy"');
  check(iHb > 0 && iVb > iHb && /id="badgeHeadValvePolicy" style="display:none"/.test(html), '(6) the page has the badge, hidden by default, after the head backend chip');
  check(/id="headValvePolicyText"/.test(html), '(6) ... with the span the line is written into');
}

checks(SRC);

// ------------------------------------ mutants: the page is edited, the checks must fail ------------------------------------
const mutants = [
  ['M1 the page trusts the state without the agreement of read_name', "if (vp.state === 'readback' && cfg && readName === cfg && consistent) {", "if (vp.state === 'readback' && cfg && consistent) {"],
  ['M2 the HOLD sentence about the default is dropped', "if (cfg === 'hold') notes.push(D.weakHold); else notes.push(D.dropNote);", "if (cfg === 'hold') {} else notes.push(D.dropNote);"],
  ['M3 the DROP sentence is dropped', "if (cfg === 'hold') notes.push(D.weakHold); else notes.push(D.dropNote);", "if (cfg === 'hold') notes.push(D.weakHold);"],
  ['M4 a mismatch is only at the info level', "notes: [D.mismatchNote, D.caveat], level: 'warn' }", "notes: [D.mismatchNote, D.caveat], level: 'info' }"],
  ['M5 an unread line claims the PLC readback', "(cfg ? D[cfg] : D.unknown) + ' (' + D.notRead + ')'", "(cfg ? D[cfg] : D.unknown) + ' (' + D.fromPlc + ')'"],
  ['M6 the badge is not hidden under vendor-udp', "if (!plc) { box.style.display = 'none'; el.textContent = ''; box.title = ''; return; }", "if (false) { box.style.display = 'none'; el.textContent = ''; box.title = ''; return; }"],
  ['M7 the badge has no title', "box.title = line.notes.join('\\n');", "box.title = '';"],
  ['M8 the dialog line is removed', "if (vpl) {\n      line(vpl.text,", "if (false) {\n      line(vpl.text,"],
  ['M9 the HOLD word says DROP', "hold: 'نگه‌داشتن (HOLD)'", "hold: 'نگه‌داشتن (DROP)'"],
  ['M10 the model does not carry the object', "m.valvePolicy = (blk.valve_policy && typeof blk.valve_policy === 'object') ? blk.valve_policy : null;", "m.valvePolicy = null;"],
  ['M11 the call in updateUI is removed', "try { renderHeadValvePolicyBadge(s); } catch (e) {}", ""],
  ['M12 the mismatch also needs a value that is not a state', "if ((vp.state === 'mismatch' || vp.state === 'readback') && cfg && read >= 0 && consistent) {", "if (vp.state === 'mismatch' && cfg && read >= 0 && consistent) {"],
  ['M13 the configured name is taken in any case', "const cfg = (vp.configured === 'hold' || vp.configured === 'drop') ? vp.configured : '';", "const cfg = String(vp.configured || '').toLowerCase();"],
  ['M14 a value that is not an object is a line', "if (!vp || typeof vp !== 'object') return null;", "if (!vp) return null;"],
  ['M15 the badge shows the status of the other backend', "const plc = backend === 'plc-sim' || backend === 'plc-bench';\n  if (!plc) { box.style.display", "const plc = backend !== '';\n  if (!plc) { box.style.display"],
  ['M16 the mismatch names the value instead of the policy', "const what = readName ? D[readName] : D.readNumber.split('{n}').join(faNum(read));", "const what = D.readNumber.split('{n}').join(faNum(read));"],
  ['M17 the line is written with innerHTML', "el.textContent = line.text;", "el.innerHTML = line.text;"],
  ['M18 a readback whose number contradicts its name is shown as a readback', "if (vp.state === 'readback' && cfg && readName === cfg && consistent) {", "if (vp.state === 'readback' && cfg && readName === cfg) {"],
  ['M19 a mismatch is shown for a number that is the configured policy', "&& cfg && read >= 0 && consistent) {", "&& cfg && read >= 0) {"],
  ['M21 a Latin letter inside a Persian word of a sentence', "جور نیست و مسلح\u200c\u0633ازی باید رد شود", "جور نیست و مسلح\u200csازی باید رد شود"],
  ['M20 the number 1 is taken for hold', "const impliedName = read === 0 ? 'hold' : (read === 1 ? 'drop' : '');", "const impliedName = read === 0 ? 'hold' : (read === 1 ? 'hold' : '');"],
];
let killed = 0;
for (const [name, from, to] of mutants) {
  const n = code.split(from).length - 1;
  if (n !== 1) { console.log(`FAIL mutant ${name}: its source text occurs ${n} times`); failures++; continue; }
  const parts = cut(code.replace(from, to));
  collecting = [];
  let threw = '';
  try { if (parts.ok) checks(parts); else collecting.push('the blocks are not found'); } catch (e) { threw = String(e && e.message || e).slice(0, 80); collecting.push('threw'); }
  const failed = collecting;
  collecting = null;
  if (failed.length > 0) { killed++; console.log(`PASS mutant killed: ${name} (${failed.length} check(s) fail${threw ? ', one by a throw: ' + threw : ''})`); }
  else { console.log(`FAIL mutant survives: ${name}`); failures++; }
}
console.log(`mutants: ${killed} killed of ${mutants.length}`);

// the unmutated page passes again after the mutants (the source was never changed, only copies)
check(cut(code).s14b === SRC.s14b, 'the page source is the same after the mutants');
console.log(failures === 0 ? 'ALL PASS' : `${failures} check(s) failed`);
process.exit(failures === 0 ? 0 : 1);
