// Offline test of the page's REFUSAL_FA entry for the head PLC's software stop (webui/index.html; docs/HEAD-BACKEND.md section 8.3,
// step S6). The entry is the one whose text begins "SOFTWARE STOP (head PLC): ", placed before the vendor's "SOFTWARE STOP: " entry.
// The test reads the page and the server, takes the entry's source text out of the page, evaluates that one entry alone (it needs no
// other part of the page), and runs it on the English text the server writes for each head outcome.
//
//   node scripts/test_head_plc_ui_strings.mjs [path/to/index.html] [path/to/webui-server.ps1]
//
// What it checks: the entry exists and comes before the vendor entry; its pattern does not match the vendor's text; each literal fragment
// of the server's English text that the entry depends on is present in webui-server.ps1 (so the mirror below is the server's text, not a
// guess); for each of the three head outcomes, with and without an unsent gantry frame and with and without the ZMC's two commands, the
// Persian text carries the E-stop sentence and the 106r warning word for word, carries the gantry board's no-acknowledgement sentence, names
// an unsent gantry frame, and never uses the vendor's "no board confirms receipt" wording; the three head outcomes read differently.
//
// It runs no PowerShell and it sends nothing. A green run says that the page shows the words its code intends for the text it is given.
// It says nothing about the machine. An ACKNOWLEDGED head leg is the PLC's latch of STOP_REQ, not a stopped axis (residual 11 of
// docs/HEAD-BACKEND.md). The standing residuals are unchanged: the E-stop is single-channel and needs a person, and it is the only stop known
// to reach all three controllers; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a
// travel limit; Y1/Y2 racking is undetected; the vendor boards acknowledge nothing; under plc-t13 and plc-machine no head stop is fired.
//
// STEP S13 (docs/HEAD-BACKEND.md sections 3.5, 3.6 and 8.3; docs/SAFETY-RESIDUALS.md, step S13; pending decisions 14 and 16): the second part of this
// file boots the whole page script in a node vm (a proxy DOM, a fetch that answers from a table, no socket) and checks, by value:
//   - every Persian text of the S13 list exists, is Persian, and no two share a text; every head_plc_ code the sources name has a text or is on the
//     reviewed list of names that are not refusal answers (stop causes, run-fault classes, a tick fault site);
//   - translateRefusal reads the code first, with the server's English in brackets, and the codeless English of the new refusals reaches the same text;
//   - the plc form of head_rebooted is chosen from the English text, and the vendor form is untouched;
//   - the three ZMC-loss stop texts: under a vendor backend the vendor entry's own text, word for word, whatever the stop legs; under any other backend
//     (the house test: refused counts, and so does a different case of vendor-udp) the head PLC variant, which keeps the vendor entry's opening, its
//     E-Stop clause and its closing instruction word for word, names the head PLC where the vendor text names the head board, says that the gantry
//     board returns no acknowledgement, and carries the head leg's own sentence (an ACKNOWLEDGED leg is a latch read back, not a stopped axis);
//     the poll that showed the disarm is the context of the text, not the previous poll;
//   - the codeless head PLC texts come before the vendor "Head board command not delivered" entry, which names 192.168.2.116;
//   - the automatic lamp-on: api() with a quiet code shows no toast for that code and for no other, lampAutoOn shows its one notice once per page
//     session and only for lamp_no_driver, calls api() with that quiet code, and calls nothing when the upper lamp is already on; the notice is built
//     with textContent and can be closed;
//   - a mutant for each of these: the page text is edited once and the checks must fail.
// PENDING THE OWNER'S NATIVE REVIEW: no native speaker has read any of the S13 Persian. A green run says that the page shows the words its code intends
// for the text it is given. It is a text, not a safety function: the standing residuals above hold, and no stop text is a stopped axis.
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const pagePath = process.argv[2] ? resolve(process.argv[2]) : join(here, '..', 'webui', 'index.html');
const serverPath = process.argv[3] ? resolve(process.argv[3]) : join(here, '..', 'webui-server.ps1');

let failures = 0;
function check(ok, name, detail = '') {
  if (ok) console.log(`PASS ${name}`);
  else { console.log(`FAIL ${name}` + (detail ? ` (${detail})` : '')); failures++; }
}

const html = readFileSync(pagePath, 'utf8');
const server = readFileSync(serverPath, 'utf8');

// The entry's source: from its pattern to the close of its arrow function, "  }]" on a line of its own.
const startToken = '[/^SOFTWARE STOP \\(head PLC\\): /, (msg) => {';
const vendorToken = '[/^SOFTWARE STOP: /, (msg) => ';
const start = html.indexOf(startToken);
const vendorAt = html.indexOf(vendorToken);
check(start >= 0, 'the page has the head PLC entry for "SOFTWARE STOP (head PLC): "');
check(start >= 0 && vendorAt > start, 'the head PLC entry comes before the vendor "SOFTWARE STOP: " entry');
if (start < 0) { console.log(`${failures} check(s) failed`); process.exit(1); }
const endToken = '\n  }]';
const endAt = html.indexOf(endToken, start);
check(endAt > start, 'the entry closes with "  }]" on its own line');
const entrySource = html.slice(start, endAt + endToken.length);
let entry = null;
try { entry = (new Function('return ' + entrySource))(); } catch (e) { entry = null; }
check(Array.isArray(entry) && entry.length === 2 && entry[0] instanceof RegExp && typeof entry[1] === 'function',
  'the entry evaluates to a [pattern, function] pair', entry ? '' : 'it did not evaluate');
if (!Array.isArray(entry) || typeof entry[1] !== 'function') { console.log(`${failures} check(s) failed`); process.exit(1); }
const [pattern, render] = entry;

// The server's English text, as webui-server.ps1 writes it. Each fragment the entry depends on must be in the server source.
const fragments = [
  "'SOFTWARE STOP (head PLC): the head PLC leg is '",
  "'NOT SENT (this PC could not send them): '",
  "'no gantry board frame was left unsent, and the gantry board acknowledges nothing. '",
  "'The ZMC is not connected, so nothing was sent to it. '",
  "'RAPIDSTOP(2) and WDOG=0 went to the ZMC. '",
  '"WARNING: 106r is inferred, not proven - use the E-stop if anything keeps moving."',
];
for (const f of fragments) check(server.includes(f), 'the server writes this fragment: ' + f.slice(0, 60));

function serverText(head, unsent, zmcSent) {
  let t = 'SOFTWARE STOP (head PLC): the head PLC leg is ' + head + '. ';
  t += unsent.length ? 'NOT SENT (this PC could not send them): ' + unsent.join(', ') + '. '
    : 'no gantry board frame was left unsent, and the gantry board acknowledges nothing. ';
  t += zmcSent ? 'RAPIDSTOP(2) and WDOG=0 went to the ZMC. ' : 'The ZMC is not connected, so nothing was sent to it. ';
  t += 'WARNING: 106r is inferred, not proven - use the E-stop if anything keeps moving.';
  return t;
}

const vendorText = 'SOFTWARE STOP: stop frames to the vendor boards (106r head; 101n, 102n, 106r gantry), then RAPIDSTOP(2) and WDOG=0 to the ZMC. WARNING: 106r is inferred, not proven - use the E-stop if anything keeps moving.';
check(!pattern.test(vendorText), 'the entry does not match the vendor text');

const eStop = 'اگر چیزی هنوز حرکت می‌کند، E-Stop را بزنید.';
const warn106 = 'اثر 106r روی Z نازل‌ها ثابت نشده';
const gantryNoAck = 'برد گانتری هیچ تأییدی برنمی‌گرداند';
const vendorWording = 'هیچ بردی رسیدن فرمان را تأیید نمی‌کند';
const heads = ['ACKNOWLEDGED', 'SENT NOT CONFIRMED', 'NOT SENT'];
const unsentSets = [[], ['013k gantry', '101n gantry']];
const headWords = new Set();
for (const head of heads) {
  for (const unsent of unsentSets) {
    for (const zmcSent of [true, false]) {
      const msg = serverText(head, unsent, zmcSent);
      const out = String(render(msg, null));
      const label = `${head}, ${unsent.length ? 'unsent gantry frames' : 'none unsent'}, ${zmcSent ? 'ZMC sent' : 'ZMC not connected'}`;
      check(pattern.test(msg), `the pattern matches the server's text (${label})`);
      check(out.includes(eStop), `the E-stop sentence is kept word for word (${label})`);
      check(out.includes(warn106), `the 106r warning is kept (${label})`);
      check(out.includes(gantryNoAck), `the gantry board's no-acknowledgement sentence is shown (${label})`);
      check(!out.includes(vendorWording), `the vendor's "no board confirms receipt" wording is not used (${label})`);
      if (unsent.length) check(out.includes('013k gantry') && out.includes('101n gantry'), `the unsent gantry frames are named (${label})`);
      if (!unsent.length) check(!out.includes('جز این‌ها'), `no unsent-frame clause without unsent frames (${label})`);
      if (head === 'ACKNOWLEDGED') check(out.includes('نمی‌دهد که محورها ایستادند'), `an acknowledgement is not described as a stopped axis (${label})`);
      headWords.add(out.slice(0, out.indexOf('.') + 1));
    }
  }
}
check(headWords.size >= 3, 'the three head outcomes read differently', `distinct leading sentences: ${headWords.size}`);

// =====================================================================================================================================
// STEP S13: the whole page in a vm.
// =====================================================================================================================================
const otherSources = ['headplc.ps1', 'webui-server.ps1', 'cycle.ps1'].map(f => readFileSync(join(dirname(serverPath), f), 'utf8'));
const scriptTags = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
check(scriptTags.length === 1, 'S13: the page has exactly one inline script', `found ${scriptTags.length}`);
if (scriptTags.length !== 1) { console.log(`${failures} check(s) failed`); process.exit(1); }
const pageCode = scriptTags[0][2];
const unhandled = [];
process.on('unhandledRejection', e => { unhandled.push(e); });

const FA_RE = /[؀-ۿ]/;

// The Persian texts S13 adds to REFUSAL_CODE_FA (37 codes). 33 are refusal codes that the head-PLC backend emits or that a step before S13 left without
// a text; the four stop_leg_head_plc_* are the head leg's sentences of a stop.
const S13_CODES = [
  'head_backend_refused', 'head_plc_link_down', 'head_plc_contract', 'head_plc_stop_leg_down', 'head_plc_reconnect_busy', 'head_plc_hb_not_reaching',
  'head_plc_restart_unacknowledged', 'head_plc_unresolved_command', 'head_scale_unset', 'head_plc_window', 'head_plc_busy_after_abort',
  'z_unknown_raise_cap', 'gantry_token', 'nozzle_not_declared', 'nozzle_not_on_plc', 'nozzle_r8_parked', 'head_plc_no_blow', 'lamp_no_driver',
  'valve_policy_mismatch', 'head_plc_config_mismatch', 'head_plc_stop_no_blow_close', 'head_plc_threw', 'head_plc_bad_op', 'head_plc_bad_axis',
  'head_plc_valve_mask', 'head_plc_ticket_refused', 'head_plc_ticket_expired', 'head_plc_ticket_lost', 'head_plc_ticket_dropped',
  'head_plc_ticket_unreadable', 'head_plc_reconnect_failed', 'z_down_r_busy', 'z_down_unhomed',
  'stop_leg_head_plc_acknowledged', 'stop_leg_head_plc_sent_not_confirmed', 'stop_leg_head_plc_not_sent', 'stop_leg_head_plc_unknown',
];
// head_plc_ names that the sources contain and that are not refusal answers: the stop causes the tick and the safe state pass on
// (head_plc_link_lost, head_plc_watchdog, head_plc_fault), the run-fault classes the run page words in its own table (head_plc_link, head_plc_refused),
// and the name of a tick fault site (head_plc_verdict). A new head_plc_ name must have a text in REFUSAL_CODE_FA or be added here with its reason.
const HEAD_PLC_NOT_REFUSAL = ['head_plc_fault', 'head_plc_link', 'head_plc_link_lost', 'head_plc_refused', 'head_plc_verdict', 'head_plc_watchdog'];
// Regression review fix (new-gates-02, English half): refusal codes the server emits that have NO Persian text yet, because the text is a safety wording that waits for the owner's native
// review (recommended content: ARM was sent, the PLC may be ARMED, use the E-stop). Until it is written the page shows its generic arm text and the English; the test below checks exactly
// that, and that none of the three codes whose Persian says "not armed / nothing sent" is borrowed. A name leaves this list when REFUSAL_CODE_FA gets its text (the stale check fails then).
const HEAD_PLC_AWAITING_OWNER_TEXT = ['head_plc_arm_unconfirmed'];

const ZMC_LOSS = [
  { name: 'connection lost', msg: 'ZMC connection lost - machine disarmed (x)', vendorFragment: 'فرمان توقف به برد هد و برد گانتری فرستاده شد، ولی هیچ‌کدام رسیدن آن را تأیید نمی‌کنند' },
  { name: 'stopped answering', msg: 'ZMC stopped answering - machine disarmed (x)', vendorFragment: 'فرمان توقف به برد هد و برد گانتری و بعد به خود ZMC فرستاده شد، ولی هیچ‌کدام رسیدن آن را تأیید نمی‌کنند و شاید به ZMC نرسیده باشد' },
  { name: 'program restarted', msg: 'ZMC program restarted (controller reboot?) - machine disarmed (x)', vendorFragment: 'فرمان توقف را به برد هد، برد گانتری و ZMC فرستاد؛ هیچ‌کدام رسیدن آن را تأیید نمی‌کنند' },
];
const LEG_KEYS = [
  ['ACKNOWLEDGED', 'stop_leg_head_plc_acknowledged'], ['SENT NOT CONFIRMED', 'stop_leg_head_plc_sent_not_confirmed'],
  ['NOT SENT', 'stop_leg_head_plc_not_sent'], [null, 'stop_leg_head_plc_unknown'],
];
const NOT_VENDOR_BACKENDS = ['plc-sim', 'plc-bench', 'plc-t13', 'plc-machine', 'refused', 'serial', 'Vendor-UDP'];

// A page boot: a proxy DOM, a fetch that answers from a table, timers that never fire, and no socket.
function bootPage(codeText) {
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
  const answers = new Map();
  const requests = [];
  const statusBase = { armed: false, gantry_enabled: false, datum_set: true, server_started: 'boot-1', last: '' };
  function fakeFetch(url, opts) {
    const path = String(url).replace(/^https?:\/\/[^/]+/, '');
    requests.push({ method: ((opts && opts.method) || 'GET').toUpperCase(), path });
    const body = answers.has(path) ? answers.get(path) : statusBase;
    if (String(url).startsWith('http://localhost:8082')) return Promise.reject(new TypeError('Failed to fetch'));
    return Promise.resolve({ ok: true, status: 200, json: async () => JSON.parse(JSON.stringify(body)), text: async () => JSON.stringify(body) });
  }
  const noop = () => 0;
  const sandbox = {
    document, fetch: fakeFetch, setTimeout: noop, setInterval: noop, clearTimeout: noop, clearInterval: noop,
    performance: { now: () => 0 }, localStorage: { getItem: () => null, setItem() {}, removeItem() {} }, location: { reload() {} },
    confirm: () => true, alert: () => {}, prompt: () => null, addEventListener() {}, removeEventListener() {},
    console: { log() {}, info() {}, warn() {}, error() {} }, AbortController, AbortSignal, DOMException, URLSearchParams, queueMicrotask,
  };
  sandbox.window = sandbox;
  const ctx = vm.createContext(sandbox);
  let err = null;
  try { new vm.Script(codeText, { filename: pagePath }).runInContext(ctx); } catch (e) { err = e; }
  return { page: expr => vm.runInContext(expr, ctx), el, answers, requests, err };
}
async function settle() { for (let i = 0; i < 6; i++) await new Promise(r => setImmediate(r)); }

// The lamp block alone, in a small vm with a DOM that records what is built, so the notice's construction is run and not guessed.
function runLampBlock(codeText) {
  const a = codeText.indexOf('const LAMP_NO_DRIVER_NOTICE_FA');
  const z = codeText.indexOf('async function lampAutoOn()');
  if (a < 0 || z < a) return { ok: false, why: 'the lamp block is not found' };
  const registry = [];
  const mk = (tag) => ({
    tag, id: '', style: { cssText: '', display: '' }, children: [], attrs: {}, textContent: '', onclick: null, type: '',
    setAttribute(k, v) { this.attrs[k] = v; }, appendChild(c) { this.children.push(c); registry.push(c); return c; },
    insertBefore(c, ref) { const i = ref ? this.children.indexOf(ref) : -1; if (i < 0) this.children.push(c); else this.children.splice(i, 0, c); registry.push(c); return c; },
  });
  const body = mk('body');
  // Combined review fixes, group page (item r1-19): the notice is placed inside the sticky header, found by the id pageHeader.
  const header = mk('header');
  header.id = 'pageHeader';
  registry.push(header);
  const documentStub = {
    createElement: mk, body,
    getElementById: id => registry.find(e => e.id === id) || null,
  };
  const ctx = vm.createContext({ document: documentStub });
  try { vm.runInContext(codeText.slice(a, z), ctx, { filename: 'lamp-block.js' }); } catch (e) { return { ok: false, why: String(e && e.message) }; }
  return { ok: true, run: expr => vm.runInContext(expr, ctx), registry, body, header };
}

// All the S13 checks against one text of the page. Returns [{ name, ok, detail }]. The mutants below run it on an edited text.
async function s13Checks(codeText) {
  const out = [];
  const rep = (name, ok, detail = '') => out.push({ name, ok: !!ok, detail });
  const b = bootPage(codeText);
  await settle();
  rep('the page script runs in a vm', b.err === null, b.err ? String(b.err.message) : '');
  if (b.err) return out;
  const P = e => b.page(e);
  const J = e => JSON.parse(P('JSON.stringify(' + e + ')'));
  P('globalThis.__toasts = []; globalThis.__logs = []; showToast = (t) => { __toasts.push(String(t)); }; logAction = (t) => { __logs.push(String(t)); };');
  const arg = v => (v === undefined ? 'undefined' : JSON.stringify(v));
  const TR = (msg, code, ctx) => P(`translateRefusal(${arg(msg)}, ${arg(code)}, ${arg(ctx)})`);
  const strip = t => t.slice(0, t.indexOf('\n('));
  const fa = J('REFUSAL_CODE_FA');

  // ---- the texts ----
  const missing = S13_CODES.filter(c => typeof fa[c] !== 'string' || !FA_RE.test(fa[c]));
  rep('every S13 code has a Persian text in REFUSAL_CODE_FA', missing.length === 0, missing.join(', '));
  const texts = S13_CODES.map(c => fa[c]);
  rep('no two S13 codes share a text', new Set(texts).size === texts.length);
  const seen = new Set();
  for (const t of otherSources) for (const m of t.matchAll(/["'](head_plc_[a-z0-9_]+)["']/g)) seen.add(m[1]);
  const unexplained = [...seen].filter(c => typeof fa[c] !== 'string' && !HEAD_PLC_NOT_REFUSAL.includes(c) && !HEAD_PLC_AWAITING_OWNER_TEXT.includes(c));
  rep('every head_plc_ name in the sources has a text or is on the reviewed list of names that are not refusal answers (or the list of texts that await the owner)', unexplained.length === 0, unexplained.join(', '));
  const stale = HEAD_PLC_NOT_REFUSAL.filter(c => !seen.has(c));
  rep('the reviewed list names only names that the sources contain', stale.length === 0, stale.join(', '));
  const staleAwait = HEAD_PLC_AWAITING_OWNER_TEXT.filter(c => !seen.has(c) || typeof fa[c] === 'string');
  rep('the list of texts that await the owner names only codes that the sources emit and that have no text yet (a code leaves the list when its text is added)', staleAwait.length === 0, staleAwait.join(', '));
  // What the page shows for a code with no Persian entry: the generic arm text of REFUSAL_FA, then the server's English in brackets. The three codes that this one replaced have Persian
  // that says "not armed / nothing sent"; none of it may appear, because ARM was sent and the PLC may be ARMED.
  const armSentArm = 'Arm did not take. ARM was sent to the head PLC and the PLC may be ARMED: head_plc_arm_unconfirmed: the head PLC link was lost while waiting for ARMED. The stop did NOT leave this PC: the PLC may still be armed, and the E-stop is the stop that is known to work. Nothing was enabled on the host side. Keep a hand on the E-stop: it is the only stop known to reach all three controllers.';
  const armSentReset = 'Arm did not take. Reset stopped before anything moved: ARM was sent to the head PLC and the PLC may be ARMED: head_plc_arm_unconfirmed: x. Nothing was enabled on the host side. Keep a hand on the E-stop: it is the only stop known to reach all three controllers.';
  const reused = ['head_plc_not_armed', 'head_plc_link_down', 'head_plc_stop_leg_down'];
  const armSentBad = [];
  for (const m of [armSentArm, armSentReset]) {
    const t = TR(m, 'head_plc_arm_unconfirmed');
    if (!t.endsWith('\n(' + m + ')')) armSentBad.push('English not kept: ' + t.slice(0, 80));
    if (!FA_RE.test(t.slice(0, t.indexOf('\n(')))) armSentBad.push('no Persian line: ' + t.slice(0, 80));
    for (const r of reused) if (typeof fa[r] === 'string' && t.includes(fa[r])) armSentBad.push('shows the Persian of ' + r);
  }
  rep('head_plc_arm_unconfirmed (no Persian text yet): the page shows its generic arm line and the English, and none of the Persian of head_plc_not_armed, head_plc_link_down or head_plc_stop_leg_down', armSentBad.length === 0, armSentBad.join(' | '));
  rep('... and that generic line is the one for "Arm did not take", which says the reason is in the English text',
    TR(armSentArm, 'head_plc_arm_unconfirmed').startsWith(TR('Arm did not take.').slice(0, TR('Arm did not take.').indexOf('\n('))));
  rep('the run page words the two run-fault classes the reviewed list leaves out',
    /\n  head_plc_link: '/.test(codeText) && /\n  head_plc_refused: '/.test(codeText));
  const badByCode = S13_CODES.filter(c => TR('x', c) !== fa[c] + '\n(x)');
  rep('translateRefusal reads each S13 code first, with the English in brackets', badByCode.length === 0, badByCode.join(', '));
  rep('no S13 text names the vendor head board by its address',
    S13_CODES.every(c => !fa[c].includes('192.168.2.116')) && !HEAD_REBOOTED_PLC_FA_OF(P).includes('192.168.2.116'));

  // ---- codeless English of the new refusals ----
  const lampMsg = 'Upper lamp has no driver: the vendor head board is out and the head PLC has no lamp output. The lamp was not switched.';
  const blowMsg = 'Head PLC: no blow-off valve is fitted; the blow was not sent. Turn off "blow" for this run.';
  const linkMsg = 'Head board command not delivered: head_plc_link_down: the head PLC link is down (no fresh status). Nothing was sent.';
  const byText = [
    [lampMsg, 'lamp_no_driver'], [lampMsg + " The lower lamp's command was sent.", 'lamp_no_driver'],
    [blowMsg, 'head_plc_no_blow'], [linkMsg, 'head_plc_link_down'],
  ];
  const badText = byText.filter(([m, c]) => TR(m) !== fa[c] + '\n(' + m + ')').map(([m]) => m.slice(0, 40));
  rep('the codeless English of the lamp, blow and link-down refusals reaches the same text as its code', badText.length === 0, badText.join(' | '));
  rep('the link-down text wins over the vendor head entry whatever code the caller passed', TR(linkMsg, 'head_plc_link_down') === TR(linkMsg) && TR(linkMsg, 'other_code') === TR(linkMsg));
  const vendorHeadMsg = 'Head board command not delivered: x. Nothing was sent.';
  const vendorHead = TR(vendorHeadMsg);
  rep('the vendor head entry is still chosen for the vendor text, and names the vendor board', vendorHead.includes('192.168.2.116') && !vendorHead.includes('PLC هد'), vendorHead.slice(0, 80));
  const plcCodeless = [
    ['Head PLC command not queued: the link is down', 'فرمان به PLC هد داده نشد'], ['Head PLC command not sent: x', 'فرمان به PLC هد داده نشد'],
    ['Head PLC refused the Z move (head_plc_window, x)', 'PLC هد حرکت را نپذیرفت'], ['Head PLC refused the R move (x)', 'PLC هد حرکت را نپذیرفت'],
  ];
  const badPlcCodeless = plcCodeless.filter(([m, w]) => !TR(m).startsWith(w) || !TR(m).endsWith('\n(' + m + ')')).map(([m]) => m);
  rep('the codeless head PLC texts (not queued, not sent, refused the move) are worded and carry the English', badPlcCodeless.length === 0, badPlcCodeless.join(' | '));

  // ---- the plc form of head_rebooted ----
  const plcRebootMsg = 'The head PLC is not ready for head motion: the link is down. Nothing was sent.';
  const vendorRebootMsg = 'The head board restarted after this session\'s init of it, so head motion is refused until its init succeeds. Nothing was sent.';
  const plcReboot = HEAD_REBOOTED_PLC_FA_OF(P);
  rep('the plc head_rebooted text is chosen from the English text, with and without the code',
    TR(plcRebootMsg, 'head_rebooted') === plcReboot + '\n(' + plcRebootMsg + ')' && TR(plcRebootMsg) === plcReboot + '\n(' + plcRebootMsg + ')');
  rep('the plc head_rebooted text does not name the vendor head board, its address or its reset button',
    plcReboot.includes('PLC هد') && !plcReboot.includes('برد هد') && !plcReboot.includes('192.168.2.116') && !plcReboot.includes('ریست هد'));
  rep('the vendor head_rebooted is untouched: its code and its own English still give the vendor sentence',
    TR(vendorRebootMsg, 'head_rebooted') === fa.head_rebooted + '\n(' + vendorRebootMsg + ')' && fa.head_rebooted.includes('برد هد') && fa.head_rebooted.includes('«⌂ ریست هد»'));
  rep('the server writes the plc head_rebooted English the page matches',
    otherSources.some(t => t.includes('The head PLC is not ready for head motion: ')));

  // ---- the three ZMC-loss stop texts ----
  const eStopWord = 'E-Stop';
  const gantryNoAck = 'برد گانتری هیچ تأییدی برنمی‌گرداند';
  P('machineState = {}');
  for (const z of ZMC_LOSS) {
    const base = strip(TR(z.msg, undefined, { stop_legs: { backend: 'vendor-udp', head: { st: 'ACKNOWLEDGED' } } }));
    const vendorOk = [
      strip(TR(z.msg)), strip(TR(z.msg, undefined, { head_backend: { backend: 'vendor-udp' } })), strip(TR(z.msg, undefined, { stop_legs: null })),
      strip(TR(z.msg, undefined, { stop_legs: { backend: 'vendor-udp', head: { st: 'NOT SENT' } } })),
    ].every(t => t === base);
    rep(`${z.name}: under vendor-udp, or when nothing says otherwise, the vendor entry's text, whatever the stop legs`, vendorOk);
    rep(`${z.name}: the vendor entry is not edited (its head-board sentence is word for word)`, base.includes(z.vendorFragment) && base.includes('برد هد') && !base.includes('PLC هد'), base.slice(0, 120));
    const head = base.slice(0, base.indexOf('فرمان توقف'));
    const tail = base.slice(base.lastIndexOf('اگر '));
    rep(`${z.name}: the vendor entry has an opening and an E-Stop closing to keep`, head.includes('ZMC') && tail.includes(eStopWord) && tail.includes('ARM'), tail.slice(0, 60));
    const bad = [];
    const leads = new Set();
    for (const be of NOT_VENDOR_BACKENDS) {
      for (const [leg, key] of LEG_KEYS) {
        const ctx = { stop_legs: leg ? { backend: be, head: { st: leg } } : { backend: be } };
        const t = strip(TR(z.msg, undefined, ctx));
        const why = [];
        if (!t.includes(head)) why.push('opening');
        if (!t.includes(tail)) why.push('E-Stop closing');
        if (!t.includes(fa[key])) why.push('head leg sentence');
        if (!t.includes(gantryNoAck)) why.push('gantry no-ack');
        if (!t.includes('PLC هد') || t.includes('برد هد') || t.includes('هیچ‌کدام') || t.includes('192.168.2.116')) why.push('vendor wording');
        if (leg === 'ACKNOWLEDGED' && !t.includes('نه اینکه حرکت ایستاد')) why.push('latch is not a stopped axis');
        if (why.length) bad.push(`${be}/${leg}: ${why.join(', ')}`);
        if (be === 'plc-sim') leads.add(t);
      }
      const viaHeadBackend = strip(TR(z.msg, undefined, { stop_legs: null, head_backend: { backend: be } }));
      if (!viaHeadBackend.includes(fa.stop_leg_head_plc_unknown) || viaHeadBackend.includes('برد هد')) bad.push(`${be}: backend from head_backend, legs not held`);
    }
    rep(`${z.name}: under every other backend the head PLC variant, with its opening, E-Stop closing, leg sentence and the gantry no-acknowledgement`, bad.length === 0, bad.slice(0, 3).join(' | '));
    rep(`${z.name}: the four head legs read differently`, leads.size === 4, `distinct: ${leads.size}`);
    // The context: the poll's status, not the previous poll's.
    P(`machineState = { stop_legs: { backend: 'plc-sim', head: { st: 'NOT SENT' } } }`);
    const ctxWins = strip(TR(z.msg, undefined, { stop_legs: { backend: 'vendor-udp' } })) === base;
    const fallback = strip(TR(z.msg)).includes(fa.stop_leg_head_plc_not_sent);
    P(`machineState = { stop_legs: { backend: 'vendor-udp' } }`);
    const ctxWinsOther = strip(TR(z.msg, undefined, { stop_legs: { backend: 'plc-bench', head: { st: 'NOT SENT' } } })).includes(fa.stop_leg_head_plc_not_sent);
    P('machineState = {}');
    rep(`${z.name}: a given status is the context, and without one the last status the page read`, ctxWins && fallback && ctxWinsOther);
  }
  rep('the four head leg sentences differ, and the ACKNOWLEDGED one says a latch, not a stopped axis',
    new Set(LEG_KEYS.map(([, k]) => fa[k])).size === 4 && fa.stop_leg_head_plc_acknowledged.includes('نه اینکه حرکت ایستاد'));
  const rfA = codeText.indexOf('const REFUSAL_FA = [');
  const rfZ = codeText.indexOf('function translateRefusal(');
  const rfBlock = rfA >= 0 && rfZ > rfA ? codeText.slice(rfA, rfZ) : '';
  rep('exactly the three head PLC stop variants decline (return null) in REFUSAL_FA', (rfBlock.match(/return null;/g) || []).length === 3);
  const before = (x, y) => { const i = rfBlock.indexOf(x); const j = rfBlock.indexOf(y); return i >= 0 && j > i; };
  rep('each variant comes before its vendor entry, and the plc texts come before the vendor head entry',
    before("[/ZMC connection lost - machine disarmed/, (msg, ctx) => {", "[/ZMC connection lost - machine disarmed/, 'ارتباط")
    && before("[/ZMC stopped answering - machine disarmed/, (msg, ctx) => {", "[/ZMC stopped answering - machine disarmed/, 'کنترلر")
    && before("[/ZMC program restarted \\(controller reboot\\?\\) - machine disarmed/, (msg, ctx) => {", "[/ZMC program restarted \\(controller reboot\\?\\) - machine disarmed/, 'برنام")
    && before('[/Head board command not delivered: head_plc_/', '[/Head board command not delivered/,')
    && before('[/^Head PLC command not (?:queued|sent)/', '[/Head board command not delivered/,')
    && before('[/^Upper lamp has no driver/', '[/Head board command not delivered/,'));

  // ---- updateUI hands the poll to the text ----
  P(`machineState = { armed: true, stop_legs: { backend: 'plc-bench', head: { st: 'NOT SENT' } }, lights: {} }`);
  P('__toasts.length = 0');
  let threw = '';
  try { P(`updateUI({ armed: false, last: ${arg(ZMC_LOSS[0].msg)}, stop_legs: { backend: 'vendor-udp', head: { st: 'NOT SENT' } }, lights: {} })`); } catch (e) { threw = String(e && e.message); }
  const t1 = J('__toasts')[0] || '';
  P(`machineState = { armed: true, stop_legs: null, lights: {} }`);
  P('__toasts.length = 0');
  try { P(`updateUI({ armed: false, last: ${arg(ZMC_LOSS[0].msg)}, stop_legs: { backend: 'plc-bench', head: { st: 'NOT SENT' } }, lights: {} })`); } catch (e) { threw += String(e && e.message); }
  const t2 = J('__toasts')[0] || '';
  rep('updateUI shows the disarm with the poll that showed it: a vendor poll after a plc one reads vendor, a plc poll after a vendor one reads plc',
    threw === '' && t1.includes('برد هد') && !t1.includes('PLC هد') && t2.includes('PLC هد') && t2.includes(fa.stop_leg_head_plc_not_sent), threw || (t1 + ' | ' + t2).slice(0, 160));

  // ---- the lamp ----
  const upperPath = '/api/camera/light?cam=upper&state=1';
  const lampAnswer = { success: false, ok: false, code: 'lamp_no_driver', error: lampMsg, target: 'upper', state: true };
  b.answers.set(upperPath, lampAnswer);
  P('globalThis.__realApi = api');
  P('__toasts.length = 0; __logs.length = 0; machineState = { lights: { upper: false } }');
  await P(`api(${arg(upperPath)}, false, 'lamp_no_driver')`);
  const quietToasts = J('__toasts').length;
  const quietLogs = J('__logs').length;
  await P(`api(${arg(upperPath)})`);
  const loudToasts = J('__toasts');
  P('__toasts.length = 0');
  await P(`api(${arg(upperPath)}, false, 'some_other_code')`);
  const otherToasts = J('__toasts').length;
  rep('api() with a quiet code logs that refusal and shows no toast for it, and shows its toast without the quiet code or for another code',
    quietToasts === 0 && quietLogs === 1 && loudToasts.length === 1 && loudToasts[0].startsWith(fa.lamp_no_driver) && otherToasts === 1,
    `quiet toasts ${quietToasts}, logs ${quietLogs}, loud ${loudToasts.length}, other ${otherToasts}`);
  P('globalThis.__calls = []; globalThis.__reply = null; api = async (...a) => { __calls.push(a); return __reply; }');
  const lampRun = async (upperOn, reply) => {
    P(`machineState = { lights: { upper: ${upperOn ? 'true' : 'false'} } }; __calls.length = 0; __reply = ${arg(reply)}`);
    const r = await P('lampAutoOn()');
    return { r, calls: J('__calls') };
  };
  const on = await lampRun(true, lampAnswer);
  rep('lampAutoOn calls nothing when the upper lamp is already on', on.r === undefined && on.calls.length === 0 && P('lampNoDriverNoticeShown') === false);
  const ok = await lampRun(false, { success: true, target: 'upper', state: true });
  const oth = await lampRun(false, { error: 'x', code: 'some_other_code' });
  rep('lampAutoOn shows no notice for a success or for another code, and returns the answer',
    P('lampNoDriverNoticeShown') === false && ok.calls.length === 1 && oth.calls.length === 1 && ok.r && ok.r.success === true && oth.r && oth.r.code === 'some_other_code');
  const nd = await lampRun(false, lampAnswer);
  rep('lampAutoOn calls api() with the upper lamp path and the quiet code lamp_no_driver, and shows the notice for that code',
    nd.calls.length === 1 && JSON.stringify(nd.calls[0]) === JSON.stringify([upperPath, false, 'lamp_no_driver'])
    && P('lampNoDriverNoticeShown') === true && String(b.el('lampNoDriverNotice').style.display) === 'flex' && nd.r && nd.r.code === 'lamp_no_driver');
  b.el('lampNoDriverNotice').style.display = 'none';
  await lampRun(false, lampAnswer);
  rep('the notice is shown once per page session: a second automatic lamp-on does not show it again after it was closed', String(b.el('lampNoDriverNotice').style.display) === 'none');
  P('api = __realApi');

  const lampBlock = runLampBlock(codeText);
  rep('the lamp block runs alone in a vm', lampBlock.ok, lampBlock.why || '');
  if (lampBlock.ok) {
    lampBlock.run('showLampNoDriverNotice()');
    const note = lampBlock.registry.find(e => e.id === 'lampNoDriverNotice');
    const textEl = lampBlock.registry.find(e => e.id === 'lampNoDriverNoticeText');
    const closeEl = lampBlock.registry.find(e => e.id === 'lampNoDriverNoticeClose');
    rep('the notice is one status bar inside the sticky header (not in the body, and not a fixed element) with the Persian text set by textContent and a close button that has a label',
      !!note && !!textEl && !!closeEl && note.attrs.role === 'status' && textEl.textContent === lampBlock.run('LAMP_NO_DRIVER_NOTICE_FA') && FA_RE.test(textEl.textContent)
      && textEl.textContent.includes('چراغ بالا') && closeEl.attrs['aria-label'] === 'بستن' && lampBlock.header.children.includes(note) && !lampBlock.body.children.includes(note)
      && !/position\s*:\s*fixed/.test(note.style.cssText) && /position\s*:\s*static/.test(note.style.cssText) && note.style.display === 'flex');
    if (closeEl && note) {
      closeEl.onclick();
      const closed = note.style.display === 'none';
      lampBlock.run('showLampNoDriverNotice()');
      rep('the close button hides the notice and it does not come back in the same page session', closed && note.style.display === 'none' && lampBlock.registry.filter(e => e.id === 'lampNoDriverNotice').length === 1);
    }
  }
  const blockText = codeText.slice(codeText.indexOf('const LAMP_NO_DRIVER_NOTICE_FA'), codeText.indexOf('async function lampAutoOn()'));
  rep('the notice is built with textContent and never innerHTML', blockText.includes('.textContent = ') && !blockText.includes('innerHTML'));
  const autoSites = (codeText.match(/await lampAutoOn\(\);/g) || []).length;
  const rawSites = (codeText.match(/api\('\/api\/camera\/light\?cam=upper&state=1'/g) || []).length;
  rep('the four automatic lamp-ons call lampAutoOn and nothing else in the page switches the upper lamp that way', autoSites === 4 && rawSites === 1, `lampAutoOn sites ${autoSites}, raw api calls ${rawSites}`);
  const tg = codeText.indexOf('async function toggleCameraLight(');
  const tgText = tg >= 0 ? codeText.slice(tg, codeText.indexOf('\n}\n', tg)) : '';
  rep('the manual lamp toggle is not given the quiet code, so it shows the refusal', tgText !== '' && !tgText.includes('lampAutoOn') && !tgText.includes("'lamp_no_driver'"));
  return out;
}
function HEAD_REBOOTED_PLC_FA_OF(P) { return String(P('HEAD_REBOOTED_PLC_FA')); }

const base = await s13Checks(pageCode);
for (const r of base) check(r.ok, 'S13: ' + r.name, r.detail);
check(unhandled.length === 0, 'S13: the page raised no unhandled rejection', unhandled.map(e => (e && e.message) || String(e)).join(' | '));
const baseFailed = base.filter(r => !r.ok).length;

// ---- mutants: the page text is edited once, and the checks must fail ----
const lostIdx = pageCode.indexOf("[/ZMC connection lost - machine disarmed/, (msg, ctx) => {");
const eStopFrom = "h.sentence + '، و به خود ZMC هیچ فرمانی نرسید: اگر گانتری هنوز حرکت می‌کند، E-Stop را بزنید.";
const variantGuard = (re) => ({ from: `[/${re}/, (msg, ctx) => {\n    const h = headStopFa(ctx);\n    if (!h.plc) return null;`, to: `[/${re}/, (msg, ctx) => {\n    const h = headStopFa(ctx);` });
const MUTANTS = [
  { n: 'the house test only names plc-sim', from: "const plc = backend !== '' && backend !== 'vendor-udp';", to: "const plc = backend === 'plc-sim';" },
  { n: 'the stop legs are not read for the backend', from: 'backend = legs.backend;', to: "backend = '';" },
  { n: 'an entry that declines is not skipped', from: '    if (t === null) continue;\n', to: '' },
  { n: 'the connection-lost variant never declines', ...variantGuard('ZMC connection lost - machine disarmed') },
  { n: 'the stopped-answering variant never declines', ...variantGuard('ZMC stopped answering - machine disarmed') },
  { n: 'the program-restarted variant never declines', ...variantGuard('ZMC program restarted \\(controller reboot\\?\\) - machine disarmed') },
  { n: 'the connection-lost variant loses its gantry sentence', from: 'فرمان توقف به برد گانتری فرستاده شد و برد گانتری هیچ تأییدی برنمی‌گرداند. ', to: 'فرمان توقف به برد گانتری فرستاده شد. ' },
  { n: 'the connection-lost variant loses the E-Stop word', from: eStopFrom, to: eStopFrom.replace('، E-Stop را بزنید.', '، را بزنید.') },
  { n: 'the acknowledged sentence loses its clarification', from: ' (این یعنی قفل گرفته شد، نه اینکه حرکت ایستاد)', to: '' },
  { n: 'updateUI does not hand over the poll', from: 'showToast(translateRefusal(s.last, undefined, s));', to: 'showToast(translateRefusal(s.last));' },
  { n: 'the plc head_rebooted is not chosen from the text', from: "  if (typeof msg === 'string' && msg.indexOf('The head PLC is not ready for head motion: ') >= 0) return HEAD_REBOOTED_PLC_FA + '\\n(' + msg + ')';\n", to: '' },
  { n: 'the link-down entry is dropped', from: '  [/Head board command not delivered: head_plc_/, () => REFUSAL_CODE_FA.head_plc_link_down],\n', to: '' },
  { n: 'the lamp entry is dropped', from: '  [/^Upper lamp has no driver/, () => REFUSAL_CODE_FA.lamp_no_driver],\n', to: '' },
  { n: 'the blow entry is dropped', from: '  [/^Head PLC: no blow-off valve is fitted/, () => REFUSAL_CODE_FA.head_plc_no_blow],\n', to: '' },
  { n: 'the lamp code has no text', from: "\n  lamp_no_driver: '", to: "\n  lamp_no_driver_x: '" },
  { n: 'api() always shows the toast', from: 'if (!(quietCode && data.code === quietCode)) showToast(', to: 'if (true) showToast(' },
  { n: 'lampAutoOn is not given the quiet code', from: "await api('/api/camera/light?cam=upper&state=1', false, 'lamp_no_driver');", to: "await api('/api/camera/light?cam=upper&state=1');" },
  { n: 'lampAutoOn never shows the notice', from: "if (d && d.code === 'lamp_no_driver') showLampNoDriverNotice();", to: '' },
  { n: 'lampAutoOn shows the notice for any answer', from: "if (d && d.code === 'lamp_no_driver') showLampNoDriverNotice();", to: 'if (d) showLampNoDriverNotice();' },
  { n: 'lampAutoOn does not look at the lamp state', from: "  if ((machineState.lights || {}).upper) return undefined;\n  const d = await api('/api/camera/light?cam=upper&state=1', false, 'lamp_no_driver');", to: "  const d = await api('/api/camera/light?cam=upper&state=1', false, 'lamp_no_driver');" },
  { n: 'the notice is shown every time', from: '  if (lampNoDriverNoticeShown) return;\n  lampNoDriverNoticeShown = true;\n', to: '' },
  { n: 'the notice is fixed at the top again, over the header', from: "n.style.cssText = 'position:static;", to: "n.style.cssText = 'position:fixed;top:0;left:0;right:0;z-index:9000;" },
  { n: 'the notice is not placed in the header', from: 'if (hdr) hdr.appendChild(n);', to: 'if (false) hdr.appendChild(n);' },
  { n: 'the notice is written with innerHTML', from: 't.textContent = LAMP_NO_DRIVER_NOTICE_FA;', to: 't.innerHTML = LAMP_NO_DRIVER_NOTICE_FA;' },
  { n: 'the notice has no close button label', from: "x.setAttribute('aria-label', 'بستن');", to: '' },
  { n: 'a lamp-on site switches the lamp by itself', from: 'async function goToMarkerRun() {\n  if (!machineState.datum_set) { vInfo(\'اول «⟲ ریست» را بزنید تا گانتری Home شود.\'); return; }\n  const stops = stopCount;\n  await lampAutoOn();', to: 'async function goToMarkerRun() {\n  if (!machineState.datum_set) { vInfo(\'اول «⟲ ریست» را بزنید تا گانتری Home شود.\'); return; }\n  const stops = stopCount;\n  await api(\'/api/camera/light?cam=upper&state=1\');' },
];
check(baseFailed === 0, 'S13: the unmutated page passes every S13 check before the mutants run', `${baseFailed} failed`);
if (baseFailed === 0) {
  for (const m of MUTANTS) {
    const hits = pageCode.split(m.from).length - 1;
    check(hits === 1, `S13 mutant "${m.n}" applies to exactly one place`, `found ${hits}`);
    if (hits !== 1) continue;
    let res;
    try { res = await s13Checks(pageCode.replace(m.from, () => m.to)); } catch (e) { res = [{ name: 'threw', ok: false, detail: String(e && e.message) }]; }
    const failed = res.filter(r => !r.ok);
    check(failed.length > 0, `S13 mutant "${m.n}" is caught`, 'every S13 check still passed');
  }
}

console.log(failures === 0 ? 'all checks passed' : `${failures} check(s) failed`);
process.exit(failures === 0 ? 0 : 1);
