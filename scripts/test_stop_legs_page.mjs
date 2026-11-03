// Offline test of the page's last-stop banner and the first line of its Reset confirmation
// (webui/index.html: renderStopLegsBar, stopLegsRowsFa, stopLegsSummaryFa, stopLegsResetLineFa,
// and their calls in updateUI and pressResetRun; docs/HEAD-BACKEND.md section 6.4, step S4).
// It reads the page, runs the page's own banner code in a node vm with a stub document, and checks
// what the banner shows for each kind of stop legs. It opens no socket and sends nothing.
//
//   node scripts/test_stop_legs_page.mjs [path/to/index.html]
//
// What it checks: the banner is hidden when the status has no stop legs and shown when it has one
// row per controller; each row carries the word for its leg; a leg that is not known is shown as
// unknown, not as accepted; the gantry and the vendor head board are never described as
// acknowledging; the summary counts one of three and says the boards acknowledge nothing; the
// unsent frames are named; under a PLC backend the head row says PLC and that its stop leg is not
// wired; the summary ends with the E-stop sentence, taken from the page's own source; the banner
// writes with textContent; the Reset line is empty without a stop record and ends with a newline
// with one.
//
// WARNING A green run says the page's banner shows what its code intends for a status it was given.
// It says nothing about the machine. An acknowledgement here is a controller's return code: it says
// that the ZMC answered, not that an axis stopped. The standing residuals are unchanged: a
// single-channel E-stop that needs a person; no external device monitoring (EDM); no guard
// interlock; no controller- or drive-enforced travel limit; Y1/Y2 racking undetected; the vendor
// boards acknowledge nothing, so a Z height is a belief; no software stop is proven to reach the
// head board's Z lifts (106r's effect is unproven).
import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const here = dirname(fileURLToPath(import.meta.url));
const pagePath = resolve(process.argv[2] || join(here, '..', 'webui', 'index.html'));

let failures = 0;
function report(name, ok, detail) {
  if (ok) console.log(`PASS ${name}`);
  else { console.log(`FAIL ${name}` + (detail ? ` (${detail})` : '')); failures++; }
}

// ------------------------------------ the page's script ------------------------------------
const html = readFileSync(pagePath, 'utf8');
const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
if (scripts.length !== 1) {
  console.log(`FAIL the page has exactly one inline script (found ${scripts.length})`);
  process.exit(1);
}
const code = scripts[0][2];
const syntax = spawnSync(process.execPath, ['--check', '-'], { input: code, encoding: 'utf8' });
report('node --check on the whole inline script', syntax.status === 0, (syntax.stderr || '').trim().split('\n').slice(0, 3).join(' | '));
if (syntax.status !== 0) process.exit(1);

for (const id of ['stopLegsBar', 'stopLegsTitle', 'stopLegsRows', 'stopLegsWhy']) {
  report(`the page has the element ${id}`, html.includes(`id="${id}"`));
}

// ------------------------------------ the banner's code ------------------------------------
const startAt = code.indexOf('const STOP_LEG_FA = ');
const endAt = code.indexOf('function renderPowerOnBar(st) {');
report('the banner code sits between STOP_LEG_FA and renderPowerOnBar', startAt > 0 && endAt > startAt);
const block = startAt > 0 && endAt > startAt ? code.slice(startAt, endAt) : '';
const faNumLine = code.match(/^const faNum = .*;$/m);
report('faNum, the page\'s digit helper, is found', faNumLine !== null);
const eStopSentence = (block.match(/اگر چیزی[^'"]*E-Stop را بزنید\./) || [null])[0];
report('the summary code holds the E-stop sentence', eStopSentence !== null);
report('the banner writes its text with textContent, never innerHTML', block.includes('.textContent = ') && !block.includes('innerHTML'));

const els = new Map();
for (const id of ['stopLegsBar', 'stopLegsTitle', 'stopLegsRows', 'stopLegsWhy']) {
  els.set(id, { id, style: {}, textContent: '' });
}
const ctx = { document: { getElementById: id => els.get(id) || null }, machineState: {} };
vm.createContext(ctx);
let loaded = true;
try {
  vm.runInContext(`${faNumLine ? faNumLine[0] : ''}\n${block}`, ctx, { filename: 'stop-legs-block.js' });
} catch (e) {
  loaded = false;
  report('the banner code runs in a node vm', false, String(e && e.message));
}
report('the banner code runs in a node vm', loaded);
if (!loaded) {
  console.log(`${failures} check(s) failed`);
  process.exit(1);
}

// Renders the banner for a status and reads back what it shows.
function show(status) {
  ctx.__status = status;
  vm.runInContext('renderStopLegsBar(__status)', ctx);
  // Padded to one entry per controller, so a banner that shows fewer rows is a failed check, not a crash.
  const rows = String(els.get('stopLegsRows').textContent || '').split('\n');
  while (rows.length < 3) rows.push('');
  return {
    hidden: els.get('stopLegsBar').style.display === 'none',
    title: String(els.get('stopLegsTitle').textContent || ''),
    rows,
    why: String(els.get('stopLegsWhy').textContent || ''),
  };
}

// The stop legs the server reports for a vendor stop with every answer good: the ZMC acknowledged, the boards not.
const vendorAll = {
  zmc: { st: 'ACKNOWLEDGED', why: 'RAPIDSTOP(2) and WDOG=0 both returned 0' },
  gantry: { st: 'SENT NOT CONFIRMED', why: 'all 3 gantry board frames left this PC', unsent: [] },
  head: { st: 'SENT NOT CONFIRMED', why: 'all 1 head board frames left this PC', unsent: [], verdict_ms: null, coalesced: false },
  acknowledged: 1,
  total: 3,
  backend: 'vendor-udp',
};

// 1. Hidden without a stop record.
const none1 = show({});
const none2 = show({ stop_legs: null });
report('the banner is hidden when the status has no stop legs', none1.hidden && none2.hidden);

// 2. A vendor stop.
const v = show({ stop_legs: vendorAll });
report('the banner is shown for a vendor stop', !v.hidden);
report('the banner has one row per controller', v.rows.length === 3, `rows ${v.rows.length}`);
report('the ZMC row says accepted', v.rows[0].includes('پذیرفته شد'));
report('the gantry and head rows say sent, not confirmed, and never accepted', v.rows[1].includes('فرستاده شد') && v.rows[2].includes('فرستاده شد') && !v.rows[1].includes('پذیرفته') && !v.rows[2].includes('پذیرفته'));
report('the summary counts one of three and says the vendor head board acknowledges nothing', v.why.includes('۱ از ۳') && v.why.includes('برد هد هیچ'));
report('the summary says an acknowledgement does not show that anything stopped', v.why.includes('چیزی ایستاده'));
report('the summary keeps the 106r residual', v.why.includes('اثر 106r روی Z'));
report('the summary ends with the E-stop sentence, word for word from the page source', eStopSentence !== null && v.why.endsWith(eStopSentence));
report('the banner title is set', v.title.length > 0);

// 3. A frame that did not leave is named.
const u = show({ stop_legs: { ...vendorAll, gantry: { st: 'NOT SENT', why: '1 of 3 gantry board frames did not leave this PC', unsent: ['101n gantry'] } } });
report('a gantry row that lost a frame says not sent and names the frame', u.rows[1].includes('فرستاده نشد') && u.rows[1].includes('101n gantry'));

// 4. A PLC backend: the head leg is not wired, and the summary does not speak of the vendor head board.
const p = show({ stop_legs: { ...vendorAll, head: { st: 'NOT SENT', why: 'the head PLC stop leg is not wired yet', unsent: [] }, backend: 'plc-sim' } });
report('under a PLC backend the head row says PLC, that its stop leg is not wired, and not sent', p.rows[2].includes('PLC هد') && p.rows[2].includes('توقف PLC') && p.rows[2].includes('فرستاده نشد'));
report('under a PLC backend the summary speaks of the gantry board, not the vendor head board', p.why.includes('برد گانتری هیچ') && !p.why.includes('برد هد هیچ'));

// 5. A leg status the page does not know is shown as unknown, not as accepted.
const y = show({ stop_legs: { ...vendorAll, zmc: { st: 'SOMETHING ELSE', why: '' } } });
report('an unknown leg status is shown as unknown, not as accepted', y.rows[0].includes('وضعیت نامعلوم') && !y.rows[0].includes('پذیرفته'));

// 6. The Reset confirmation's first line.
ctx.machineState = { stop_legs: null };
const resetNone = vm.runInContext('stopLegsResetLineFa()', ctx);
ctx.machineState = { stop_legs: vendorAll };
const resetSome = vm.runInContext('stopLegsResetLineFa()', ctx);
report('the Reset line is empty when the server has no stop record', resetNone === '');
report('the Reset line starts with the last-stop words, has the count, and ends with a newline', typeof resetSome === 'string' && resetSome.startsWith('آخرین توقف: ') && resetSome.includes('۱ از ۳') && resetSome.endsWith('\n'));

// 7. The wiring in the page: the banner is drawn from updateUI after the power-on bar, guarded, and the Reset confirmation starts with its line.
const upd = code.indexOf('function updateUI(s) {');
const wiredAt = upd > 0 ? code.indexOf('try { renderStopLegsBar(s); } catch (e) {}', upd) : -1;
const powerAt = upd > 0 ? code.indexOf('renderPowerOnBar(s);', upd) : -1;
report('updateUI draws the banner, guarded, after the power-on bar', wiredAt > 0 && powerAt > 0 && wiredAt > powerAt);
report('pressResetRun puts the last-stop line first in its confirmation', code.includes('confirm(stopLegsResetLineFa() + "'));

console.log(failures ? `${failures} check(s) failed` : 'all checks passed');
process.exit(failures ? 1 : 0);
