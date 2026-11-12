// Offline test of the page's side of the stable frame identity and the reference check (P1, 2026-11-11: «saved positions stay saved»).
//
//   node scripts/test_frame_page.mjs [path/to/index.html]
//
// Four things, in order:
//   A  the page's ONE comparison of two datums, the DFR block of webui/index.html (datumFrameVerdict, datumSameFrame, the Persian why), run ALONE in an
//      EMPTY vm context (no document, no window, no fetch, no clock) against scripts/fixtures/datum_frame_cases.json, the table the server's
//      Get-DatumFrameVerdict is run against too (scripts/test_frame_identity.ps1): the two cannot drift apart without one of the two tests failing.
//      Plus a scan that no other place of the page compares two datum ids by hand any more;
//   B  the PURE part of the FRM block (the frame label, the repeatability sentence, the table of checks), run alone with only the page's faNum and esc
//      beside the DFR block: Persian for every state, never «measured» unless the server said so, HTML escaped, no «undefined» or «NaN»;
//   C  the card in the whole page, run unchanged in a node vm against a stand-in DOM, a fake clock and a fake server that answers on localhost:8080
//      only: the status line (frame in force, «not measured»), the list read, the button's one POST, the question it asks first, every refusal's
//      Persian (nothing recorded, nothing moved, nothing shifted), a lost or foreign answer, a second press while one is in flight, and that the block
//      names exactly its two routes and no motion;
//   D  the consumers of the verdict in the whole page, each for a point taught in the frame in force, in a changed frame, under a mark and UNSIGNED (a legacy
//      random id): the visit's question, the tip preview, the coverage detail, the run plan's reasons, the vcal confirm is in test_vcal_page.mjs; and the
//      factory-seed answer and the calibration save's list of changed nozzles, with the server's own code lists read from its text so a code added there fails here.
//
// WARNING Nothing here is a safety function. A green run says the page says what the server said, and that the button sends one read-only request: it
// says nothing about where the gantry is or how closely Home repeats (that is NOT MEASURED until the server has five distinct Resets). The standing
// residuals are unchanged: a single-channel E-stop that needs a person, and it is the only stop known to reach all three controllers; no external device
// monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in the PowerShell host); racking (Y1
// against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven. Not verified
// here: a real browser, and anything on the machine.
import { readFileSync } from 'node:fs';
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
function done() {
  console.log(`failures: ${failures}`);
  process.exit(failures ? 1 : 0);
}
const PERSIAN = /[؀-ۿ]/;
const clone = o => (o === undefined ? undefined : JSON.parse(JSON.stringify(o)));
const BAD_WORDS = /undefined|NaN|\[object/;

const html = readFileSync(pagePath, 'utf8').replace(/^﻿/, '');
const fixture = JSON.parse(readFileSync(join(here, 'fixtures', 'datum_frame_cases.json'), 'utf8').replace(/^﻿/, ''));

// ============================== A. the one comparison ==============================
const d0 = html.indexOf('// === DFR BEGIN ===');
const d1 = html.indexOf('// === DFR END ===');
report('A: the DFR block is in the page, once each marker', d0 > 0 && d1 > d0 && html.indexOf('// === DFR BEGIN ===', d0 + 1) < 0 && html.indexOf('// === DFR END ===', d1 + 1) < 0);
const dfr = html.slice(d0, d1 + '// === DFR END ==='.length);
const strip = t => t.split('\n').map(l => l.replace(/\/\/.*$/, '')).join('\n');
const FORBIDDEN = /\b(document|window|globalThis|self|fetch|XMLHttpRequest|localStorage|sessionStorage|indexedDB|setTimeout|setInterval|requestAnimationFrame|Date|performance|require|process|import|eval|Function|console|alert|confirm|prompt|navigator|location|serverFetch|esc|faNum|machineState|FDH|FBK|FRM)\b|Math\.random/;
const hitD = FORBIDDEN.exec(strip(dfr));
report('A: by its text the DFR block names no page global, no network, no clock, no storage, no random', hitD === null, hitD ? hitD[0] : '');
const dfrCtx = vm.createContext({});
let dfrLoaded = true;
try { vm.runInContext(dfr, dfrCtx); } catch (e) { dfrLoaded = false; report('A: the DFR block runs alone in an empty context', false, String(e)); }
const DFR = dfrLoaded ? vm.runInContext('({ datumIdIsStable, datumFrameVerdict, datumSameFrame, datumSourceFa, datumFrameWhyFa, DFR_STOP_NOTE_FA })', dfrCtx) : null;
if (!DFR) done();
report('A: the DFR block runs alone in an empty context and defines the five functions and the stop-position note', Object.values(DFR).every(f => typeof f === 'function' || typeof f === 'string') && typeof DFR.DFR_STOP_NOTE_FA === 'string' && DFR.DFR_STOP_NOTE_FA.length > 40);

const cases = fixture.cases;
report(`A: the shared fixture is read: version 1, ${cases.length} cases`, fixture.version === 1 && cases.length >= 34);
const bad = [];
for (const c of cases) {
  const v = DFR.datumFrameVerdict(c.rec_id, c.rec_source, c.now_id, c.now_source);
  const s = DFR.datumSameFrame(c.rec_id, c.rec_source, c.now_id, c.now_source);
  const ok = v.how === c.how && v.same === c.same && v.other === c.other && v.unsigned === c.unsigned && s === c.same;
  if (!ok) bad.push(`${c.name} (got ${v.how})`);
}
report('A: every case of the shared table is answered as the table says' + (bad.length ? ': ' + bad.join('; ') : ''), bad.length === 0);
const badEmpty = [];
for (const c of cases) {
  const t = v => (v === null ? '' : v);
  const v1 = DFR.datumFrameVerdict(t(c.rec_id), t(c.rec_source), t(c.now_id), t(c.now_source));
  const v2 = DFR.datumFrameVerdict(c.rec_id === null ? undefined : c.rec_id, c.rec_source === null ? undefined : c.rec_source, c.now_id === null ? undefined : c.now_id, c.now_source === null ? undefined : c.now_source);
  if (v1.how !== c.how || v2.how !== c.how) badEmpty.push(c.name);
}
report('A: null, undefined and the empty text are the same thing, in every case' + (badEmpty.length ? ': ' + badEmpty.join('; ') : ''), badEmpty.length === 0);
const hows = [...new Set(cases.map(c => c.how))].sort().join(',');
report('A: the table covers every verdict: ' + hows, hows === 'no_datum,other_event,other_frame_changed,other_source,same_id,same_unsigned');
const v1 = DFR.datumFrameVerdict('0a1b2c3d4e5f', 'switch_home', 'sh-0123456789', 'switch_home');
const v2 = DFR.datumFrameVerdict('0a1b2c3d4e5f', 'switch_home', 'sh-0123456789', 'switch_home');
report('A: the verdict is a fresh object each time (nothing shared to mutate)', v1 !== v2 && JSON.stringify(v1) === JSON.stringify(v2));
report('A: a stable id is one that starts with sh-, exactly (not SH-, not sh without the dash, not empty, not a number)', DFR.datumIdIsStable('sh-0123456789') && !DFR.datumIdIsStable('0a1b2c3d4e5f') && !DFR.datumIdIsStable('SH-0123456789') && !DFR.datumIdIsStable('sh0123456789') && !DFR.datumIdIsStable('') && !DFR.datumIdIsStable(null) && !DFR.datumIdIsStable(12));
const whyBad = [];
for (const c of cases) {
  const v = DFR.datumFrameVerdict(c.rec_id, c.rec_source, c.now_id, c.now_source);
  const w = DFR.datumFrameWhyFa(v, c.rec_source, c.now_source);
  const wantText = c.how === 'same_unsigned' || c.how === 'other_frame_changed' || c.how === 'other_event' || c.how === 'other_source';
  if (wantText ? !(PERSIAN.test(w) && !BAD_WORDS.test(w)) : w !== '') whyBad.push(c.name);
}
report('A: the Persian why exists for every verdict that needs one, and is empty for the same frame and for no datum' + (whyBad.length ? ': ' + whyBad.join('; ') : ''), whyBad.length === 0);
report('A: the unsigned why says «بدون امضا», and the changed-frame why names the homing setup',
  DFR.datumFrameWhyFa({ how: 'same_unsigned' }, 'switch_home', 'switch_home').includes('بدون امضا') && DFR.datumFrameWhyFa({ how: 'other_frame_changed' }, 'switch_home', 'switch_home').includes('تنظیم Home'));
const whyChanged = DFR.datumFrameWhyFa({ how: 'other_frame_changed' }, 'switch_home', 'switch_home');
report('A: the changed-frame why lists the sensor AND its polarity among the inputs, and says the stop position is counted by the owner\'s decision, not by evidence (the page cannot tell which input changed)',
  whyChanged.includes('سنسور و قطبیت آن') && whyChanged.includes('نقطهٔ توقف بعد از Home') && whyChanged.endsWith(DFR.DFR_STOP_NOTE_FA) && DFR.DFR_STOP_NOTE_FA.includes('اندازه‌گیری نشده است') && DFR.DFR_STOP_NOTE_FA.includes('به حکم صاحب دستگاه'));
report('A: no other verdict\'s why carries the stop-position note (it is about a changed homing setup only)',
  ['same_unsigned', 'other_event', 'other_source', 'same_id', 'no_datum'].every(how => !DFR.datumFrameWhyFa({ how }, 'mark', 'mark').includes(DFR.DFR_STOP_NOTE_FA)));
report('A: the source words are Persian and an unknown source says so', DFR.datumSourceFa('switch_home') === 'Home روی سنسورها' && DFR.datumSourceFa('mark') === 'علامت مرجع' && DFR.datumSourceFa('') === 'نامعلوم' && DFR.datumSourceFa(null) === 'نامعلوم' && DFR.datumSourceFa('other') === 'other');
report('A: with nothing in force and no record, the verdict is no_datum: neither same nor other', (v => v.how === 'no_datum' && v.same === false && v.other === false)(DFR.datumFrameVerdict(null, null, null, null)));

// No other place of the page compares two datum ids by hand any more: they ask datumFrameVerdict / datumSameFrame. A comparison of a datum id with the
// empty text or null (is there one?) is not a comparison of two ids and is allowed.
const outside = (html.slice(0, d0) + '\n' + html.slice(d1)).split('\n').map(l => l.replace(/\/\/.*$/, ''));
const idCmpA = /\b(datum_id|datumId)\b\s*[!=]==?\s*(?!''|""|null\b|undefined\b)[A-Za-z_$(]/;
const idCmpB = /[A-Za-z_$)\]]\s*[!=]==?\s*[A-Za-z_$.]*\b(datum_id|datumId)\b/;
const handCompared = outside.map((l, i) => ({ l, i })).filter(x => idCmpA.test(x.l) || idCmpB.test(x.l)).map(x => x.l.trim().slice(0, 90));
report('A: no other code of the page compares two datum ids with === or !== (they ask the DFR block)' + (handCompared.length ? ': ' + handCompared.join(' || ') : ''), handCompared.length === 0);
report('A: the page uses the shared comparison in its consumers (the feeders card, the guide, the reach check, the coverage table, the run plan)', (html.match(/datumFrameVerdict\(|datumSameFrame\(/g) || []).length >= 8, String((html.match(/datumFrameVerdict\(|datumSameFrame\(/g) || []).length));

// ============================== A2. the bottom camera centre's frame (the BCF block, H3, 2026-11-11) ==============================
// The centre is a gantry coordinate taught in a frame. bcfFrame reads the stamp the SERVER wrote, through the ONE comparison above, and is held to the same rows as the server's
// Get-BottomCamFrame (fixture.centre_cases). A centre with NO stamp is UNSIGNED (shown, used as it is), not «other», though the shared verdict says other_source for a record with no id.
// ⚠ Not a safety function. Residuals, restated: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or drive-enforced travel limit; racking
// undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven. «Same frame» is the same Home corner: whether Home's repeatability is measured is the
// Feeders card's to say, and this block neither claims it measured nor claims it not (its note points there; the status line carries the card's own sentence when it has it).
const a2b0 = html.indexOf('// === BCF BEGIN ===');
const a2b1 = html.indexOf('// === BCF END ===');
report('A2: the BCF block is in the page, once each marker, after the DFR block', a2b0 > d1 && a2b1 > a2b0 && html.indexOf('// === BCF BEGIN ===', a2b0 + 1) < 0 && html.indexOf('// === BCF END ===', a2b1 + 1) < 0);
const a2BcfSrc = html.slice(a2b0, a2b1 + '// === BCF END ==='.length);
const a2Hit = FORBIDDEN.exec(strip(a2BcfSrc));
report('A2: by its text the BCF block names no page global, no network, no clock, no storage, no random, no dialog', a2Hit === null, a2Hit ? a2Hit[0] : '');
const a2bcfCtx = vm.createContext({});
let BCF = null;
try {
  vm.runInContext(dfr, a2bcfCtx);
  vm.runInContext(a2BcfSrc, a2bcfCtx);
  BCF = vm.runInContext('({ bcfText, bcfFrame, bcfCentreFa, bcfCentreWithFa, bcfNowFa, bcfStatusFa, bcfStatusOfData, bcfAskFa, BCF_HOME_NOTE_FA, BCF_RETEACH_FA, datumSourceFa })', a2bcfCtx);
} catch (e) { report('A2: the BCF block runs in an empty context together with the DFR block', false, String(e)); }
if (!BCF) done();
report('A2: the BCF block runs in an empty context together with the DFR block (it needs nothing else)', typeof BCF.bcfFrame === 'function' && typeof BCF.bcfAskFa === 'function' && typeof BCF.BCF_HOME_NOTE_FA === 'string');
const a2cc = fixture.centre_cases;
report(`A2: the shared fixture has its centre rows: ${a2cc.length}`, Array.isArray(a2cc) && a2cc.length >= 14);
const a2badC = [];
for (const c of a2cc) {
  for (const variant of ['as is', 'undefined for null']) {
    const u = v => (variant === 'as is' ? v : (v === null ? undefined : v));
    const v = BCF.bcfFrame({ x_mm: 1, y_mm: 2, datum_id: u(c.centre_id), datum_source: u(c.centre_source) }, u(c.now_id), u(c.now_source));
    if (!(v.frame === c.frame && v.how === c.how && v.same === c.same && v.other === c.other && v.unsigned === c.unsigned)) a2badC.push(`${c.name} [${variant}] (got ${v.frame}/${v.how})`);
  }
}
report('A2: bcfFrame answers every centre row of the shared table as the table says (null and undefined are the same thing)' + (a2badC.length ? ': ' + a2badC.join('; ') : ''), a2badC.length === 0);
report('A2: the table covers every centre frame: same, other, unsigned and no_datum', [...new Set(a2cc.map(c => c.frame))].sort().join(',') === 'no_datum,other,same,unsigned');
const a2rawV = DFR.datumFrameVerdict('', '', 'sh-fedcba9876', 'switch_home');
const a2unsV = BCF.bcfFrame({ x_mm: 1, y_mm: 2 }, 'sh-fedcba9876', 'switch_home');
report('A2: a centre with NO stamp: the shared verdict says other_source, the centre\'s own verdict says UNSIGNED (not other, not same): handled explicitly, never refused on .other',
  a2rawV.other === true && a2rawV.how === 'other_source' && a2unsV.frame === 'unsigned' && a2unsV.other === false && a2unsV.same === false && a2unsV.unsigned === true);
report('A2: no centre object at all (null, undefined, a number) is unsigned, never an error', [null, undefined, 7, 'x'].every(c => BCF.bcfFrame(c, 'sh-fedcba9876', 'switch_home').frame === 'unsigned') && BCF.bcfFrame(null, '', '').frame === 'no_datum');
const a2sn = fixture.source_names_fa;
const a2badSn = a2sn.filter(r => BCF.datumSourceFa(r.source) !== r.fa || DFR.datumSourceFa(r.source) !== r.fa).map(r => String(r.source));
report('A2: the page\'s Persian source words are the shared table\'s (the server\'s Get-DatumSourceFa is held to the same rows)', a2sn.length >= 6 && a2badSn.length === 0, a2badSn.join(', '));
const a2stSame = BCF.bcfStatusFa({ x_mm: 1, y_mm: 2, set_by_operator: true, datum_id: 'sh-0123456789', datum_source: 'switch_home' }, 'sh-0123456789', 'switch_home');
const a2stSameMark = BCF.bcfStatusFa({ x_mm: 1, y_mm: 2, set_by_operator: true, datum_id: '0a1b2c3d4e5f', datum_source: 'mark' }, '0a1b2c3d4e5f', 'mark');
const a2stLegacy = BCF.bcfStatusFa({ x_mm: 1, y_mm: 2, set_by_operator: true, datum_id: '0a1b2c3d4e5f', datum_source: 'switch_home' }, 'sh-fedcba9876', 'switch_home');
const a2stOther = BCF.bcfStatusFa({ x_mm: 1, y_mm: 2, set_by_operator: true, datum_id: 'sh-0123456789', datum_source: 'switch_home' }, 'sh-fedcba9876', 'switch_home');
const a2stUns = BCF.bcfStatusFa({ x_mm: 1, y_mm: 2, set_by_operator: true }, 'sh-fedcba9876', 'switch_home');
const a2stNo = BCF.bcfStatusFa({ x_mm: 1, y_mm: 2, set_by_operator: true, datum_id: 'sh-0123456789', datum_source: 'switch_home' }, '', '');
const a2stNotSet = BCF.bcfStatusFa({ x_mm: 210, y_mm: 55, set_by_operator: false }, 'sh-fedcba9876', 'switch_home');
const a2all = [a2stSame, a2stSameMark, a2stLegacy, a2stOther, a2stUns, a2stNo, a2stNotSet];
report('A2: every status line is Persian, with no undefined, NaN or [object]', a2all.every(s => PERSIAN.test(s.text) && !BAD_WORDS.test(s.text)), a2all.map(s => s.text).filter(x => BAD_WORDS.test(x)).join(' | '));
report('A2: the same frame is never said alone: with the home-switch datum the line also says «same frame» is the same Home corner and points to the Feeders card for whether Home\'s repeatability is measured (it claims neither), and the legacy id says «بدون امضا» besides',
  a2stSame.text.includes('تکرارپذیری Home') && a2stSame.text.includes('کارت فیدرها') && a2stSame.text.includes('فرض نمی‌کند') && a2stSame.level === 'ok' && a2stLegacy.text.includes('تکرارپذیری Home') && a2stLegacy.text.includes('بدون امضا') && !a2stSameMark.text.includes('تکرارپذیری Home'));
// the two sentences the server says too are the shared fixture's words
report('A2: the re-teach sentence and the Home note are the shared fixture\'s words (bcf_texts_fa), the same ones the server says', fixture.bcf_texts_fa && BCF.BCF_RETEACH_FA === fixture.bcf_texts_fa.reteach && BCF.BCF_HOME_NOTE_FA === fixture.bcf_texts_fa.home_note && PERSIAN.test(BCF.BCF_RETEACH_FA));
report('A2: the Home note default claims neither measured nor not measured (it points to the Feeders card), and it is in the line only for the home switches', a2stSame.text.includes(BCF.BCF_HOME_NOTE_FA) && !a2stSameMark.text.includes(BCF.BCF_HOME_NOTE_FA) && !BCF.BCF_HOME_NOTE_FA.includes('اندازه‌گیری نشده'));
// with the Feeders card's own state-aware sentence (repeatFa) the line carries THAT, in place of the default note
const a2Rep = 'تکرارپذیری Home اندازه‌گیری شد، روی ۵ ریست جدا: نمونهٔ جملهٔ کارت فیدرها.';
const a2stRep = BCF.bcfStatusFa({ x_mm: 1, y_mm: 2, set_by_operator: true, datum_id: 'sh-0123456789', datum_source: 'switch_home' }, 'sh-0123456789', 'switch_home', a2Rep);
const a2stRepMark = BCF.bcfStatusFa({ x_mm: 1, y_mm: 2, set_by_operator: true, datum_id: '0a1b2c3d4e5f', datum_source: 'mark' }, '0a1b2c3d4e5f', 'mark', a2Rep);
const a2stRepBlank = BCF.bcfStatusFa({ x_mm: 1, y_mm: 2, set_by_operator: true, datum_id: 'sh-0123456789', datum_source: 'switch_home' }, 'sh-0123456789', 'switch_home', '   ');
report('A2: given the Feeders card\'s sentence (repeatFa) the same-frame line under the home switches carries it instead of the default note; a mark never carries it; a blank one falls back to the default',
  a2stRep.text.includes(a2Rep) && !a2stRep.text.includes(BCF.BCF_HOME_NOTE_FA) && !a2stRepMark.text.includes(a2Rep) && a2stRepBlank.text.includes(BCF.BCF_HOME_NOTE_FA));
// the remedy is a RE-TEACH, said in words, in the unsigned line, the other-frame line and the question (every kind)
const a2Re = BCF.BCF_RETEACH_FA;
report('A2: the remedy is a RE-TEACH, not a bare «register again»: it says nozzle 1 must be centred on the image first and that the button REPLACES the saved centre with where the gantry stands, in the unsigned line, the other-frame line and the question of every kind',
  a2Re.includes('نوک نازل ۱') && a2Re.includes('جایگزین می‌کند') && a2Re.includes('⌂ ثبت مرکز دوربین') && a2stUns.text.includes(a2Re) && a2stOther.text.includes(a2Re)
    && ['move', 'wizard', 'offset'].every(k => BCF.bcfAskFa({ x_mm: 1, y_mm: 2, datum_id: 'sh-0123456789', datum_source: 'switch_home' }, 'sh-fedcba9876', 'switch_home', k, 3).includes(a2Re)));
// the grammar: «بدون مهر قاب» already says «without», never «با بدون مهر قاب» and never «با «بدون مهر قاب»» (the guillemet form was left alive by a mutant of the unsigned line: BAD_WITH covers both)
const BAD_WITH = /با\s*«?\s*بدون/;
const a2noDatumUns = BCF.bcfStatusFa({ x_mm: 1, y_mm: 2, set_by_operator: true }, '', '');
const a2noDatumSt = BCF.bcfStatusFa({ x_mm: 1, y_mm: 2, set_by_operator: true, datum_id: 'sh-0123456789', datum_source: 'switch_home' }, '', '');
report('A2: with no datum in force an UNSIGNED centre reads «این مرکز بدون مهر قاب ثبت شده است» (not «با بدون مهر قاب»), a stamped one «با مرجع «id» (source)»; bcfCentreWithFa builds the clause per state',
  a2noDatumUns.text.includes('این مرکز بدون مهر قاب ثبت شده است') && !BAD_WITH.test(a2noDatumUns.text) && a2noDatumSt.text.includes('این مرکز با مرجع «sh-0123456789» (Home روی سنسورها) ثبت شده است')
    && BCF.bcfCentreWithFa({ datum_id: 'x', datum_source: 'mark' }) === 'با مرجع «x» (علامت مرجع)' && BCF.bcfCentreWithFa({}) === 'بدون مهر قاب' && BCF.bcfCentreWithFa(null) === 'بدون مهر قاب'
    && [a2all, [a2noDatumUns, a2noDatumSt]].flat().every(s => !BAD_WITH.test(s.text)));
report('A2: a question about an unsigned centre (never asked by the page, but built safely) has no «با بدون» either', !BAD_WITH.test(BCF.bcfAskFa({ x_mm: 1, y_mm: 2 }, 'sh-fedcba9876', 'switch_home', 'move', 3)));
report('A2: the UNSIGNED status line itself (the one the operator sees on every file taught before H3) says «بدون مهر قاب است» and never puts «با» in front of it', a2stUns.frame === 'unsigned' && a2stUns.text.includes('بدون مهر قاب') && !BAD_WITH.test(a2stUns.text), a2stUns.text.slice(0, 120));
// the calibration not read (or its read refused) is not «not set»
const a2Nl = [null, undefined, {}, { nozzles: null }, { nozzles: 5 }, 'x', 7].map(d => BCF.bcfStatusOfData(d, 'sh-fedcba9876', 'switch_home'));
const a2NlGood = BCF.bcfStatusOfData({ nozzles: { 1: {} }, bottom_camera_center: { x_mm: 1, y_mm: 2, set_by_operator: true, datum_id: 'sh-fedcba9876', datum_source: 'switch_home' } }, 'sh-fedcba9876', 'switch_home');
const a2NlNoCentre = BCF.bcfStatusOfData({ nozzles: { 1: {} } }, 'sh-fedcba9876', 'switch_home');
report('A2: a calibration that has not been read (null, undefined, no nozzles, not an object) is «not_loaded» (dim, says it is not known, and never «ثبت نشده است» alone, never «جای‌نگهدار»); a read file with no centre in it is «not_set»; a read file with a centre is judged',
  a2Nl.every(s => s.frame === 'not_loaded' && s.level === 'dim' && PERSIAN.test(s.text) && !BAD_WORDS.test(s.text) && s.text.includes('خوانده نشده') && !s.text.includes('جای‌نگهدار') && !s.text.includes('هنوز ثبت نشده است'))
    && a2NlNoCentre.frame === 'not_set' && a2NlGood.frame === 'same' && a2NlGood.level === 'ok', a2Nl.map(s => s.frame).join(','));
report('A2: another frame is a warning that names both frames; an unsigned centre is shown as «بدون مهر قاب» and used as it is (a warning level, no «هشدار» of another frame); no datum and a placeholder are dim',
  a2stOther.level === 'warn' && a2stOther.text.includes('هشدار') && a2stOther.text.includes('sh-0123456789') && a2stOther.text.includes('sh-fedcba9876') && a2stUns.level === 'warn' && a2stUns.text.includes('بدون مهر قاب') && a2stUns.text.includes('رد نمی‌شود') && !a2stUns.text.includes('هشدار')
    && a2stNo.level === 'dim' && a2stNotSet.level === 'dim' && a2stNotSet.frame === 'not_set');
const a2askOf = kind => BCF.bcfAskFa({ x_mm: 1, y_mm: 2, datum_id: 'sh-0123456789', datum_source: 'switch_home' }, 'sh-fedcba9876', 'switch_home', kind, 3);
const a2askM = a2askOf('move'), a2askW = a2askOf('wizard'), a2askO = a2askOf('offset');
report('A2: the question names both frames in Persian, says what «yes» does and what «cancel» does, and says nothing is clamped, shifted or refused',
  [a2askM, a2askW, a2askO].every(a => PERSIAN.test(a) && !BAD_WORDS.test(a) && a.includes('sh-0123456789') && a.includes('sh-fedcba9876') && a.includes('اگر «تأیید»') && a.includes('لغو') && a.includes('Home روی سنسورها') && a.includes('⌂ ثبت مرکز دوربین'))
    && a2askM.includes('E-Stop') && a2askW.includes('نازل 3') && a2askW.includes('ذخیره') && a2askO.includes('نازل 3') && a2askO.includes('محدود نمی‌شود') && !a2askO.includes('E-Stop'));
// what «yes» does is SAID PER KIND (the three call sites each pass their own kind, scripts/test_vcal_page.mjs holds them to it): a move says where the gantry goes (centre MINUS the nozzle's
// offset, not «exactly these coordinates») and writes nothing; the wizard says it moves there AND writes the offset; the hand save says it writes and moves nothing
report('A2: the move question says the gantry goes to centre MINUS the nozzle\'s offset (not «exactly these coordinates») and says nothing is written; the wizard says it goes there and then works out and SAVES the offset; the offset question moves nothing',
  a2askM.includes('مرکز منهای آفست نازل 3') && !a2askM.includes('دقیقاً با همین مختصات') && !a2askM.includes('حساب و ذخیره') && a2askM.includes('هیچ حرکتی انجام نمی‌شود')
    && a2askW.includes('مرکز منهای آفست فعلی نازل 3') && a2askW.includes('حساب و ذخیره') && a2askW.includes('E-Stop') && !a2askW.includes('دقیقاً با همین مختصات')
    && a2askO.includes('حساب و ذخیره') && !a2askO.includes('می‌رود') && !a2askO.includes('E-Stop') && a2askO.includes('چیزی ذخیره نمی‌شود'));
report('A2: the three questions are three different texts (a move, a move and a write, a write)', new Set([a2askM, a2askW, a2askO]).size === 3);
report('A2: the verdict and the sentences change nothing they are given and are the same twice', (() => {
  const c = { x_mm: 1, y_mm: 2, datum_id: 'sh-0123456789', datum_source: 'switch_home' }; const before = JSON.stringify(c);
  return JSON.stringify(BCF.bcfFrame(c, 'sh-fedcba9876', 'switch_home')) === JSON.stringify(BCF.bcfFrame(c, 'sh-fedcba9876', 'switch_home')) && BCF.bcfAskFa(c, 'sh-fedcba9876', 'switch_home', 'move', 1) === BCF.bcfAskFa(c, 'sh-fedcba9876', 'switch_home', 'move', 1) && JSON.stringify(c) === before;
})());
// the page code outside the DFR block compares no datum ids by hand (the rule of section A), BCF included: that test above scanned everything outside the DFR block

// ============================== B. the pure part of the FRM block ==============================
const f0 = html.indexOf('// === FRM PURE BEGIN ===');
const f1 = html.indexOf('// === FRM PURE END ===');
const fb0 = html.indexOf('// === FRM BEGIN ===');
const fb1 = html.indexOf('// === FRM END ===');
report('B: the FRM pure region is in the page, once each marker, inside the FRM block, after the DFR block', f0 > fb0 && fb0 > d1 && f1 > f0 && fb1 > f1 && html.indexOf('// === FRM PURE BEGIN ===', f0 + 1) < 0);
const frmPure = html.slice(f0, f1 + '// === FRM PURE END ==='.length);
const FORBIDDEN_B = /\b(document|window|globalThis|self|fetch|XMLHttpRequest|localStorage|sessionStorage|indexedDB|setTimeout|setInterval|requestAnimationFrame|Date|performance|require|process|import|eval|Function|console|alert|confirm|prompt|navigator|location|serverFetch|machineState|FDH|FBK|FRM|translateRefusal|showToast|logAction)\b|Math\.random/;
const hitB = FORBIDDEN_B.exec(strip(frmPure));
report('B: by its text the pure region names no page global but faNum, esc and the DFR block, no network, no clock, no storage', hitB === null, hitB ? hitB[0] : '');
const faNumSrc = (html.match(/^const faNum = .*;$/m) || [''])[0];
const escSrc = (html.match(/^function esc\(s\) \{.*\}$/m) || [''])[0];
report('B: the page\'s faNum and esc are found, one line each', faNumSrc !== '' && escSrc !== '');
const frmCtx = vm.createContext({});
let frmLoaded = true;
try { vm.runInContext([dfr, faNumSrc, escSrc, frmPure.replace(/^const FRM = .*$/m, '')].join('\n'), frmCtx); } catch (e) { frmLoaded = false; report('B: the pure region runs with only faNum, esc and the DFR block beside it', false, String(e)); }
if (!frmLoaded) done();
const FRM = vm.runInContext('({ frmArr, frmNumOk, frmFa, frmFrameLabel, frmRepeatText, frmStatusText, frmChecksHtml, FRM_WHAT_FA, FRM_STABLE_FA })', frmCtx);
report('B: the pure region runs with only faNum, esc and the DFR block beside it', Object.values(FRM).every(f => typeof f === 'function' || typeof f === 'string'));
report('B: frmFa: Persian digits, the Persian decimal point, an explicit sign, the true minus, no sign on zero, a dash for a non-number',
  FRM.frmFa(0.12, 3, true) === '+۰٫۱۲۰' && FRM.frmFa(-0.08, 3, true) === '−۰٫۰۸۰' && FRM.frmFa(-0.0004, 3, true) === '۰٫۰۰۰' && FRM.frmFa(0.144, 3) === '۰٫۱۴۴' && FRM.frmFa(12, 0) === '۱۲'
  && FRM.frmFa(NaN, 3) === '—' && FRM.frmFa('0.1', 3) === '—' && FRM.frmFa(null, 3) === '—' && FRM.frmFa(undefined, 3) === '—' && FRM.frmFa(Infinity, 3) === '—');
report('B: frmArr reads a one-element list written as the element, a list, and nothing', FRM.frmArr({ a: 1 }).length === 1 && FRM.frmArr([1, 2]).length === 2 && FRM.frmArr(null).length === 0 && FRM.frmArr(undefined).length === 0 && FRM.frmArr(5).length === 0);

const LAB = {
  none: FRM.frmFrameLabel({ datum_set: false }),
  noneKind: FRM.frmFrameLabel({ kind: 'none' }),
  stable: FRM.frmFrameLabel({ datum_set: true, datum_stable: true, datum_source: 'switch_home', datum_id: 'sh-0123456789' }),
  stableKind: FRM.frmFrameLabel({ kind: 'home_switch', datum_source: 'switch_home' }),
  mark: FRM.frmFrameLabel({ datum_set: true, datum_stable: false, datum_source: 'mark', datum_id: 'abc' }),
  corner: FRM.frmFrameLabel({ datum_set: true, datum_stable: false, datum_source: 'corner_manual' }),
  oneOffKind: FRM.frmFrameLabel({ kind: 'one_off', datum_source: 'mark' }),
  odd: FRM.frmFrameLabel({ datum_set: true, datum_stable: false, datum_source: 'xyz' }),
  homeButNotStable: FRM.frmFrameLabel({ datum_set: true, datum_stable: false, datum_source: 'switch_home' }),
  garbage: FRM.frmFrameLabel(null),
};
report('B: the frame label: no datum, none', LAB.none.kind === 'none' && LAB.none.stable === false && LAB.none.text.includes('برقرار نیست') && LAB.noneKind.kind === 'none' && LAB.garbage.kind === 'none');
report('B: the frame label: a home-switch datum says exactly «مرجع: سوئیچ‌خانه (پایدار).», from the status and from the answer\'s frame', LAB.stable.text === 'مرجع: سوئیچ‌خانه (پایدار).' && LAB.stable.stable === true && LAB.stable.kind === 'home_switch' && LAB.stableKind.text === LAB.stable.text);
report('B: the frame label: a mark and a hand-pushed corner are one-off, and say each Reset of them is another frame', LAB.mark.kind === 'one_off' && LAB.mark.stable === false && LAB.mark.text.includes('یک‌بارمصرف') && LAB.corner.text.includes('گوشهٔ دستی') && LAB.oneOffKind.kind === 'one_off');
report('B: the frame label: a source it does not know is one-off and named, and a home-switch source that is NOT stable is not called stable', LAB.odd.kind === 'one_off' && LAB.odd.text.includes('xyz') && LAB.homeButNotStable.stable === false && !LAB.homeButNotStable.text.includes('پایدار).'));
report('B: every label is Persian and says neither undefined nor NaN', Object.values(LAB).every(l => PERSIAN.test(l.text) && !BAD_WORDS.test(l.text)));

const notMeasured0 = FRM.frmRepeatText(null);
const notMeasured3 = FRM.frmRepeatText({ checks: 4, resets: 3, min_resets: 5, measured: false, dx: { n: 3, min: 0.08, max: 0.14, mean: 0.1, std: 0.03 }, dy: null, worst_mm: 0.17 });
const measured5 = FRM.frmRepeatText({ checks: 5, resets: 5, min_resets: 5, measured: true, dx: { n: 5, min: 0.08, max: 0.16, mean: 0.12, std: 0.032 }, dy: { n: 5, min: -0.07, max: -0.02, mean: -0.048, std: 0.019 }, worst_mm: 0.171 });
report('B: with no summary the line says Home\'s repeatability is NOT measured and that it does NOT KNOW how many Resets were checked (it never claims none was), and that «stable» is not «the same point»',
  notMeasured0.includes('اندازه‌گیری نشده است') && notMeasured0.includes('نمی‌دانیم چند ریست بررسی شده') && !notMeasured0.includes('هنوز هیچ ریستی') && notMeasured0.includes('پایدار') && notMeasured0.includes('نه این‌که Home'));
const zeroRead = FRM.frmRepeatText({ checks: 0, resets: 0, min_resets: 5, measured: false, dx: null, dy: null, worst_mm: null });
report('B: a summary that WAS read and says zero Resets says none was checked yet, and needs five (the claim only a read summary can make)', zeroRead.includes('هنوز هیچ ریستی بررسی نشده') && zeroRead.includes('۵ ریست') && zeroRead.includes('اندازه‌گیری نشده است') && !zeroRead.includes('نمی‌دانیم'));
const withWhy = FRM.frmRepeatText(null, 'نامعلوم: فایل بررسی‌ها خوانده نشد');
report('B: an unread summary carries the reason it was given, not a claim; a missing or non-text reason falls back to the generic one', withWhy.includes('نامعلوم: فایل بررسی‌ها خوانده نشد') && !withWhy.includes('هنوز هیچ ریستی') && FRM.frmRepeatText(null, 5).includes('نمی‌دانیم چند ریست بررسی شده') && FRM.frmRepeatText(null, '').includes('نمی‌دانیم چند ریست بررسی شده'));
report('B: «stable is not the same point» is in every branch of the line: measured, not measured with Resets, with none read, and unknown', [FRM.frmRepeatText({ measured: true, resets: 5, min_resets: 5 }), notMeasured3, zeroRead, notMeasured0, withWhy].every(t => t.endsWith(FRM.FRM_STABLE_FA)) && FRM.FRM_STABLE_FA.includes('نه این‌که Home هر بار دقیقاً همان نقطه را بدهد'));
report('B: with three of five Resets the line says not measured, the figures are preliminary, and counts 3 and 5 in Persian digits', notMeasured3.includes('اندازه‌گیری نشده است') && notMeasured3.includes('۳ ریست') && notMeasured3.includes('۵ ریست') && notMeasured3.includes('مقدماتی') && !notMeasured3.includes('اندازه‌گیری شد'));
report('B: only when the server says measured does the line say measured, with the range, the spread and the worst Reset, and that the figure is an upper bound (it holds the eye error twice)',
  measured5.includes('اندازه‌گیری شد') && measured5.includes('۵ ریست جدا') && measured5.includes('+۰٫۰۸۰ تا +۰٫۱۶۰') && measured5.includes('انحراف معیار ۰٫۰۳۲') && measured5.includes('−۰٫۰۷۰ تا −۰٫۰۲۰') && measured5.includes('۰٫۱۷۱') && measured5.includes('بالاترین حد'));
const notStrictTrue = [{ measured: 'true' }, { measured: 1 }, { measured: undefined }, { resets: 9, min_resets: 5 }, { measured: false, resets: 9, min_resets: 5 }].map(s => FRM.frmRepeatText(s));
report('B: «measured» is only ever the boolean true of the server: the text, the number 1, a missing flag, and even nine Resets with the flag false all say not measured', notStrictTrue.every(t => t.includes('اندازه‌گیری نشده است') && !t.includes('اندازه‌گیری شد')));
const garbageIn = [null, undefined, 5, 'x', [], [1], { resets: 'a' }, { resets: NaN, min_resets: Infinity }, { measured: true }].map(s => { try { return FRM.frmRepeatText(s); } catch (e) { return 'THREW ' + e; } });
report('B: garbage in never throws and never says undefined or NaN', garbageIn.every(t => !t.startsWith('THREW') && !BAD_WORDS.test(t) && PERSIAN.test(t)));
const st = FRM.frmStatusText({ datum_set: true, datum_stable: true, datum_source: 'switch_home' }, null);
report('B: the status line is the frame label and the repeatability sentence, and says not measured before any list was read, and that it does not know how many Resets', st.text.startsWith('مرجع: سوئیچ‌خانه (پایدار).') && st.text.includes('اندازه‌گیری نشده است') && st.text.includes('فهرست بررسی‌ها هنوز از سرور خوانده نشده') && st.text.includes('نمی‌دانیم چند ریست') && !st.text.includes('هنوز هیچ ریستی') && st.label.stable === true);
const stProblem = FRM.frmStatusText({ datum_set: true, datum_stable: true, datum_source: 'switch_home' }, { problem: 'frame-checks.json is not read', summary: { checks: 0, resets: 0, min_resets: 5, measured: false } });
report('B: with a view whose file could not be read the status line says it does not know how many Resets were checked, never that none was (even when the summary in the answer says zero)', stProblem.text.includes('فایل بررسی‌ها خوانده نشد') && stProblem.text.includes('نمی‌دانیم چند ریست') && !stProblem.text.includes('هنوز هیچ ریستی') && stProblem.text.includes('اندازه‌گیری نشده است'));
const stRead = FRM.frmStatusText({ datum_set: true, datum_stable: true, datum_source: 'switch_home' }, { problem: '', summary: { checks: 0, resets: 0, min_resets: 5, measured: false } });
report('B: with a view that WAS read and holds no check the line says none was checked yet', stRead.text.includes('هنوز هیچ ریستی بررسی نشده') && !stRead.text.includes('نمی‌دانیم'));
const stMeasured = FRM.frmStatusText({ datum_set: true, datum_stable: true, datum_source: 'switch_home' }, { problem: '', summary: { checks: 5, resets: 5, min_resets: 5, measured: true, dx: { n: 5, min: 0.1, max: 0.2, mean: 0.15, std: 0.04 }, dy: null, worst_mm: 0.2 } });
report('B: only a read view with the server\'s measured flag says measured', stMeasured.text.includes('اندازه‌گیری شد') && !FRM.frmStatusText({ datum_set: true }, { problem: 'x', summary: { measured: true, resets: 9, min_resets: 5 } }).text.includes('اندازه‌گیری شد'));

const checkRow = (i, o) => Object.assign({ at: `2026-11-11T10:0${i}:00.0000000Z`, feeder: 5, dx_mm: 0.1 * i, dy_mm: -0.05 * i, r_mm: 0.11 * i, datum_id: 'sh-0123456789', datum_event_id: 'ev' + i, datum_source: 'switch_home', datum_stable: true, frame_verdict: 'same_id' }, o || {});
const empty = FRM.frmChecksHtml({ checks: [] });
report('B: no check: a Persian line and no table', empty.includes('هنوز هیچ بررسی مرجعی ثبت نشده است') && !empty.includes('<table'));
const view3 = { checks: [checkRow(3), checkRow(2, { frame_verdict: 'same_unsigned' }), checkRow(1)], summary: { measured: false, resets: 3, min_resets: 5, dx: { n: 3, min: 0.1, max: 0.3, mean: 0.2, std: 0.1 }, dy: { n: 3, min: -0.15, max: -0.05, mean: -0.1, std: 0.05 } } };
const t3 = FRM.frmChecksHtml(view3);
report('B: three checks: three rows, in the order given (newest first), the sign on every figure, and «بدون امضا» on the unsigned one', (t3.match(/<tr><td><span class="num">2026/g) || []).length === 3 && t3.indexOf('10:03') < t3.indexOf('10:02') && t3.indexOf('10:02') < t3.indexOf('10:01') && t3.includes('+۰٫۳۰۰') && t3.includes('−۰٫۱۵۰') && t3.includes('بدون امضا') && t3.includes('همان قاب'));
report('B: below the minimum the figures are headed «مقدماتی، اندازه‌گیری‌نشده» and above it «اندازه‌گیری‌شده»', t3.includes('مقدماتی، اندازه‌گیری‌نشده') && FRM.frmChecksHtml({ ...view3, summary: { ...view3.summary, measured: true } }).includes('اندازه‌گیری‌شده') && !FRM.frmChecksHtml({ ...view3, summary: { ...view3.summary, measured: true } }).includes('مقدماتی'));
const t1 = FRM.frmChecksHtml({ checks: checkRow(1), summary: { measured: false, resets: 1 } });
report('B: a single check written as the element (not a list) is one row', (t1.match(/<tr><td><span class="num">2026/g) || []).length === 1);
const tx = FRM.frmChecksHtml({ checks: [checkRow(1, { datum_id: '<script>alert(1)</script>', feeder: '"><img>' })], summary: {} });
report('B: a datum id or a feeder with markup in it is escaped, never inserted', !tx.includes('<script>') && !tx.includes('<img>') && tx.includes('&lt;script&gt;'));
const tHole = FRM.frmChecksHtml({ checks: [{ feeder: 5 }, null, 7, 'x'], summary: { dx: { min: 1 } } });
const exView = n => ({ checks: [checkRow(1)], summary: { measured: false, resets: 1, min_resets: 5, excluded: n } });
const exOne = FRM.frmChecksHtml(exView(2));
report('B: a summary that excluded checks says so in Persian digits, once, as a warning, and says what was left out (an unsigned frame, or a datum not from the home switches)', exOne.includes('۲ بررسی در فهرست آمده ولی در اندازه‌گیری حساب نشده است') && exOne.includes('بدون امضا') && (exOne.match(/حساب نشده است/g) || []).length === 1 && exOne.includes('frm-warn'));
report('B: no excluded note when none was excluded, when the count is absent, zero, negative or not a number', [exView(0), exView(undefined), exView(-1), exView('2'), exView(NaN)].every(v => !FRM.frmChecksHtml(v).includes('حساب نشده است')));
report('B: the table says nothing undefined or NaN, even for a check with missing figures; what is not a check is left out, and a missing figure is a dash', !BAD_WORDS.test(tHole) && (tHole.match(/<tr><td>/g) || []).length === 1 && tHole.includes('—'));
report('B: the sentence under the button says what the number is made of, that it only records, and that nothing moves and no point is shifted, re-based or corrected', FRM.FRM_WHAT_FA.includes('حاصل جمع سه چیز') && FRM.FRM_WHAT_FA.includes('هیچ نقطه‌ای با آن جابه‌جا، اصلاح یا دوباره‌مبنا نمی‌شود') && FRM.FRM_WHAT_FA.includes('هیچ چیزی حرکت نمی‌کند'));

// ============================== C. the card, in the whole page ==============================
const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
if (scripts.length !== 1) { report(`C: the page has exactly one inline script (found ${scripts.length})`, false); done(); }
const code = scripts[0][2];
const lineOffset = html.slice(0, scripts[0].index + scripts[0][0].indexOf('>') + 1).split('\n').length - 1;
const syntax = (await import('node:child_process')).spawnSync(process.execPath, ['--check', '-'], { input: code, encoding: 'utf8' });
report('C: node --check on the whole inline script', syntax.status === 0, (syntax.stderr || '').trim().split('\n').slice(0, 3).join(' | '));
if (syntax.status !== 0) done();

const frmBlock = html.slice(fb0, fb1);
const routes = [...new Set([...frmBlock.matchAll(/\/api\/[a-z\-\/]+/g)].map(m => m[0]))].sort();
report('C: the FRM block names exactly two routes, GET /api/frame/checks and POST /api/frame/check, and no motion route: ' + routes.join(', '), routes.join(',') === '/api/frame/check,/api/frame/checks');
report('C: the block has no timer, no storage, no poll of its own, and writes no stored point (no feeder, no cycle, no calibration route)', !/setInterval|setTimeout|localStorage|sessionStorage|\/api\/feeder|\/api\/cycle|\/api\/calibration|\/api\/datum|\/api\/moveto|\/api\/park/.test(strip(frmBlock)));
const btn = (html.match(/<button[^>]*id="frmCheckBtn"[^>]*>/) || [''])[0];
report('C: the button is not a motion button (no data-motion: it is not disabled by the busy or the STOP rules of motion, and it moves nothing)', btn.includes('onclick="frmCheck()"') && !btn.includes('data-motion'));
report('C: the card is in the page once, with its status line, output line, list and sentence', ['frmStatus', 'frmOut', 'frmChecks', 'frmWhat', 'frmCheckBtn'].every(id => (html.match(new RegExp(`id="${id}"`, 'g')) || []).length === 1));

// The two tables are read SEPARATELY, each only between its own opening and its closing line: read from the first one to the end of the file, the
// second (the 0201 card's) would answer for the first, and a code missing from the first would go unnoticed (a mutation run found exactly that).
const tableText = (name) => { const i = html.indexOf('const ' + name + ' = {'); const j = html.indexOf('\n};', i); return i < 0 || j < 0 ? '' : html.slice(i, j); };
const tableEntries = (name) => [...tableText(name).matchAll(/^  (frame_check[a-z_]*|nozzle_measured_to_seed): '(.*)',$/gm)].map(m => [m[1], m[2]]);
const refusalFa = JSON.parse(JSON.stringify(tableEntries('REFUSAL_CODE_FA')));
const vcalFa = JSON.parse(JSON.stringify(tableEntries('VCAL_CODE_FA')));
const FRAME_CODES = ['frame_check_not_home_switch', 'frame_check_other_frame', 'frame_check_unsigned', 'frame_check_no_taught_time', 'frame_check_no_datum_time', 'frame_check_same_reset', 'frame_check_not_centred', 'frame_check_too_far', 'frame_checks_file', 'frame_checks_write'];
// The codes the SERVER can answer a reference check with: read from its text (every New-CycleProblem / New-CycleFailure code of Invoke-FrameCheck), so a code added there without a sentence here fails this test.
const serverText = readFileSync(join(here, '..', 'webui-server.ps1'), 'utf8').replace(/^\uFEFF/, '');
const fcStart = serverText.indexOf('function Invoke-FrameCheck(');
const fcBody = serverText.slice(fcStart, serverText.indexOf('\n}\n', fcStart));
const serverFrameCodes = [...new Set([...fcBody.matchAll(/"(frame_check[a-z_]*|frame_checks_[a-z]+)"\)/g)].map(m => m[1]))].sort();
report('C: the codes Invoke-FrameCheck itself can refuse with are exactly the page\'s frame codes, bar the two file codes it gets from the helpers (' + serverFrameCodes.join(', ') + ')', serverFrameCodes.length >= 8 && serverFrameCodes.every(c => FRAME_CODES.includes(c)) && FRAME_CODES.filter(c => c !== 'frame_checks_file' && c !== 'frame_checks_write').every(c => serverFrameCodes.includes(c)));
report('C: every refusal code of the reference check has a Persian sentence, and each says nothing was recorded and no point shifted', FRAME_CODES.every(c => { const e = refusalFa.find(x => x[0] === c); return e && PERSIAN.test(e[1]) && e[1].includes('چیزی ثبت نشد') && e[1].includes('نقطه‌ای جابه‌جا نشد'); }));
report('C: frame_check_unsigned says why (a random id from before frames were signed, so nothing shows the setup was the same), and what to do (teach again, Reset, check)', (e => !!e && e[1].includes('شناسهٔ پایدار') && e[1].includes('فیدر را دوباره یاد بدهید') && e[1].includes('ریست') && e[1].includes('تنظیم Home موقع یاد دادنش'))(refusalFa.find(x => x[0] === 'frame_check_unsigned')));
report('C: frame_check_not_centred says the counter is where the last move was SENT, that this would read 0.000, and to centre by jog', (e => !!e && e[1].includes('فرستاد') && e[1].includes('۰٫۰۰۰') && e[1].includes('جوگ') && e[1].includes('«برو ببین»'))(refusalFa.find(x => x[0] === 'frame_check_not_centred')));
report('C: frame_check_too_far no longer hard-codes the limit (it comes from the server in the English words below it)', (e => !!e && !/[0-9۰-۹]\s*(mm|میلی)/.test(e[1]) && e[1].includes('حد مجاز'))(refusalFa.find(x => x[0] === 'frame_check_too_far')));
report('C: frame_check_not_home_switch calls the mark «علامت مرجع», the page\'s own word for it', (e => !!e && e[1].includes('علامت مرجع'))(refusalFa.find(x => x[0] === 'frame_check_not_home_switch')));
const datumChanged = (html.match(/^  datum_changed: '(.*)',$/m) || [])[1] || '';
report('C: datum_changed words BOTH causes of the run watch\'s refusal: a datum taken while the run goes (the counter was reset under it, the repeatability not measured) and a frame that changed', datumChanged.includes('دوباره گرفته شده') && datumChanged.includes('قابش عوض شده') && datumChanged.includes('اندازه‌گیری نشده است') && datumChanged.includes('در قاب دیگری حساب شده‌اند') && datumChanged.includes('برنامه را دوباره بسازید'));
report('C: the seed protection\'s refusal (nozzle_measured_to_seed) has Persian that says nothing was written, in the page\'s own table', (e => !!e && PERSIAN.test(e[1]) && e[1].includes('چیزی نوشته نشد'))(refusalFa.find(x => x[0] === 'nozzle_measured_to_seed')));
report('C: ... and in the 0201 card\'s table (VCAL_CODE_FA), which saves the calibration too', (e => !!e && PERSIAN.test(e[1]) && e[1].includes('چیزی نوشته نشد'))(vcalFa.find(x => x[0] === 'nozzle_measured_to_seed')));
report('C: the reference check\'s codes are in the page\'s own table, each exactly once, and the table read is the whole table (the first of the two)', FRAME_CODES.every(c => refusalFa.filter(x => x[0] === c).length === 1) && tableText('REFUSAL_CODE_FA').length > 1000 && !tableText('REFUSAL_CODE_FA').includes('const VCAL_CODE_FA'));

function baseStatus() {
  return {
    armed: true, gantry_enabled: true, datum_set: true, moving: false, x: 100.5, y: 50.25, datum_id: 'sh-0123456789', datum_event_id: 'ev1', datum_stable: true, datum_source: 'switch_home',
    z_homed: true, z_unhomed: [], z_heights: {}, z_belief: { nozzles: [] }, r_steps: {}, rotations: {}, nozzle_count: 8,
    limits: { x_min_safe_mm: 20, x_max_safe_mm: 660, y_min_safe_mm: 20, y_max_safe_mm: 500 }, z_cfg: { z_pulses_per_mm: 100, nozzle_count: 8 }, motion_cfg: { level: 1 }, gantry_cfg: { cam_xx: null, bcam_xx: null }, last: '', valves: {}, lights: {}, server_started: 'boot-1',
  };
}
const escText = v => String(v).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;').replace(/'/g, '&#39;');
const textOf = m => String(m).replace(/<[^>]*>/g, '').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&amp;/g, '&');
async function bootPage() {
  const clock = { now: 9_000_000, timers: new Map(), nextId: 1 };
  const requests = [];
  const errors = [];
  const rules = [];
  const held = [];
  const confirms = [];
  const alerts = [];
  const answer = { value: true };
  const byId = new Map();
  const status = baseStatus();
  const runStatus = { kind: 'run_status', run: null, modes_built: ['air', 'pick_to_reject', 'production'] };
  function makeElement(name, preset) {
    const store = new Map(Object.entries(preset || {}));
    const kids = new Map();
    const attrs = new Map();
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
        if (store.has(p)) return store.get(p);
        if (p === 'value') return '';
        if (p === 'checked' || p === 'disabled' || p === 'hidden') return false;
        if (p === 'length') return 0;
        if (!kids.has(p)) kids.set(p, makeElement(`${name}.${String(p)}`));
        return kids.get(p);
      },
      set(t, p, v) {
        if (p === 'innerHTML') store.set('__markup', v === null || v === undefined ? '' : String(v));
        else if (p === 'textContent' || p === 'innerText') store.set('__markup', escText(v === null || v === undefined ? '' : v));
        else store.set(p, v);
        return true;
      },
      apply() { return makeElement(`${name}()`); },
    });
  }
  const document = makeElement('document');
  document.hidden = false;
  document.getElementById = id => {
    if (!byId.has(id)) byId.set(id, makeElement(`#${id}`));
    return byId.get(id);
  };
  document.querySelectorAll = () => [];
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
  const fetch = (url, opts) => {
    opts = opts || {};
    const u = new URL(String(url), 'http://localhost:8080');
    const r = { method: (opts.method || 'GET').toUpperCase(), origin: u.host, path: u.pathname, search: u.search, query: Object.fromEntries(u.searchParams),
      body: opts.body === undefined ? null : String(opts.body), at: clock.now };
    requests.push(r);
    const i = rules.findIndex(x => x.match(r));
    let out;
    if (i >= 0) { const rule = rules[i]; if (rule.once) rules.splice(i, 1); out = rule.reply(r); }
    else if (r.origin !== 'localhost:8080') out = { throws: true };
    else if (r.path === '/api/run/status' && r.method === 'GET') out = { body: runStatus };
    else out = { body: status };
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
    confirm: m => { confirms.push(String(m)); return answer.value; }, alert: m => { alerts.push(String(m)); }, prompt: () => null,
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
  try { new vm.Script(code, { filename: pagePath, lineOffset }).runInContext(ctx); } catch (e) { errors.push(e); }
  await settle();
  await advance(50);
  return {
    requests, errors, rules, clock, settle, advance, document, confirms, alerts, answer, status,
    page: expr => vm.runInContext(expr, ctx),
    release: () => held.splice(0).forEach(f => f()),
    off: () => process.off('unhandledRejection', onRejection),
    el: id => document.getElementById(id),
    text: id => String(document.getElementById(id).textContent),
    markup: id => String(document.getElementById(id).innerHTML),
    cls: id => String(document.getElementById(id).className || ''),
    posts: from => requests.slice(from || 0).filter(r => r.method === 'POST' && r.origin === 'localhost:8080' && !BACKGROUND.includes(r.path)),
    gets: p => requests.filter(r => r.method === 'GET' && r.path === p),
    on: (match, reply, once) => rules.push({ match, reply, once: once !== false }),
  };
}
// What the page asks on its own, with no card involved: the status, the run status and the production counters (a POST that only reads).
const BACKGROUND = ['/api/status', '/api/run/status', '/api/production/stats'];
const FRAME_VIEW = (over) => Object.assign({
  file: 'frame-checks.json', exists: true, problem: '',
  frame: { kind: 'home_switch', datum_set: true, datum_id: 'sh-0123456789', datum_event_id: 'ev1', datum_source: 'switch_home', datum_stable: true, signature: 'v=1;x_sensor_in=0' },
  limits: { max_mm: 5, keep: 200, list: 20, measured_min_resets: 5 }, count: 2,
  checks: [checkRow(2), checkRow(1)],
  summary: { checks: 2, resets: 2, min_resets: 5, measured: false, dx: { n: 2, min: 0.1, max: 0.2, mean: 0.15, std: 0.071 }, dy: { n: 2, min: -0.1, max: -0.05, mean: -0.075, std: 0.035 }, worst_mm: 0.224 },
  shifts_nothing: true,
}, over || {});

const h = await bootPage();
try {
  report('C: the page boots with no error', h.errors.length === 0, h.errors.map(e => String(e && e.stack || e)).slice(0, 2).join(' | '));
  const reqs0 = h.requests.length;
  // --- the status line
  h.status.datum_set = true; h.status.datum_stable = true; h.status.datum_source = 'switch_home'; h.status.datum_id = 'sh-0123456789';
  await h.advance(2500);
  let line = h.text('frmStatus');
  report('C: the status line says «مرجع: سوئیچ‌خانه (پایدار)» and that Home\'s repeatability is NOT measured, from the status alone, and that it does not know how many Resets were checked (the list was not read yet)', line.startsWith('مرجع: سوئیچ‌خانه (پایدار).') && line.includes('اندازه‌گیری نشده است') && line.includes('نمی‌دانیم چند ریست') && !line.includes('هنوز هیچ ریستی'), line);
  report('C: a stable frame\'s line is not drawn as a warning', !h.cls('frmStatus').includes('frm-warn'));
  h.status.datum_stable = false; h.status.datum_source = 'mark'; h.status.datum_id = 'ab12cd34ef56';
  await h.advance(2500);
  line = h.text('frmStatus');
  report('C: after a mark the line says one-off, and is drawn as a warning', line.startsWith('مرجع: علامت مرجع') && line.includes('یک‌بارمصرف') && h.cls('frmStatus').includes('frm-warn'), line);
  h.status.datum_set = false;
  await h.advance(2500);
  report('C: with no datum the line says the frame is not in force', h.text('frmStatus').includes('برقرار نیست'));
  h.status.datum_set = true; h.status.datum_stable = true; h.status.datum_source = 'switch_home'; h.status.datum_id = 'sh-0123456789';
  await h.advance(2500);
  report('C: the status line is drawn by the poll alone: it sent no request of its own', h.requests.slice(reqs0).every(r => r.path === '/api/status' || r.path === '/api/run/status' || r.method === 'GET'), h.requests.slice(reqs0).map(r => r.method + ' ' + r.path).join(' '));
  report('C: and no POST at all', h.posts().length === 0, JSON.stringify(h.posts().map(r => r.method + ' ' + r.path)));

  // --- the list read
  const gTab = h.gets('/api/frame/checks').length;
  h.on(r => r.path === '/api/frame/checks' && r.method === 'GET', () => ({ body: FRAME_VIEW() }));
  await h.page('fdhShown()'); await h.settle();
  report('C: opening the feeders tab (fdhShown) reads the list of checks once, with one GET and no POST (the status line then counts the Resets)', h.gets('/api/frame/checks').length === gTab + 1 && h.posts().length === 0 && h.text('frmStatus').includes('۲ ریست'), h.gets('/api/frame/checks').length + ' ' + gTab);
  h.on(r => r.path === '/api/frame/checks' && r.method === 'GET', () => ({ body: FRAME_VIEW() }));
  const gRead = h.gets('/api/frame/checks').length;
  await h.page('frmLoad()'); await h.settle();
  report('C: reading the list is one GET /api/frame/checks', h.gets('/api/frame/checks').length === gRead + 1 && h.posts().length === 0, (h.gets('/api/frame/checks').length - gRead) + ' gets ' + JSON.stringify(h.posts().map(r => r.method + ' ' + r.path)));
  report('C: the list is drawn: two rows, newest first, with the preliminary heading', (h.markup('frmChecks').match(/<tr><td><span class="num">2026/g) || []).length === 2 && h.markup('frmChecks').includes('مقدماتی، اندازه‌گیری‌نشده'));
  line = h.text('frmStatus');
  report('C: the status line now counts the two Resets checked and still says not measured', line.includes('۲ ریست') && line.includes('اندازه‌گیری نشده است') && !line.includes('اندازه‌گیری شد'), line);
  report('C: the sentence under the button is the page\'s own fixed sentence, drawn', h.text('frmWhat') === FRM.FRM_WHAT_FA);
  h.on(r => r.path === '/api/frame/checks' && r.method === 'GET', () => ({ body: FRAME_VIEW({ problem: 'frame-checks.json is not read: check 1 is null - not replaced', checks: [], count: 0, summary: { checks: 0, resets: 0, min_resets: 5, measured: false, dx: null, dy: null, worst_mm: null } }) }));
  await h.page('frmLoad()'); await h.settle();
  report('C: a file the server cannot read is said so, in Persian, with the server\'s own words, and the page replaces nothing', h.text('frmOut').includes('خوانده نمی‌شود') && h.text('frmOut').includes('not replaced') && h.cls('frmOut').includes('frm-bad'));
  h.on(r => r.path === '/api/frame/checks' && r.method === 'GET', () => ({ body: { error: 'Machine busy', code: 'run_busy' } }));
  await h.page('frmLoad()'); await h.settle();
  report('C: a refusal of the read is shown in Persian, not as a table', PERSIAN.test(h.text('frmOut')) && h.cls('frmOut').includes('frm-bad'));
  h.on(r => r.path === '/api/frame/checks' && r.method === 'GET', () => ({ throws: true }));
  await h.page('frmLoad()'); await h.settle();
  report('C: a lost read says so and asks to press again', h.text('frmOut').includes('خوانده نشد') && h.errors.length === 0);

  // --- the button
  await h.page('FDH.sel = null');
  const p0 = h.requests.length;
  await h.page('frmCheck()'); await h.settle();
  report('C: with no feeder selected the button asks for one and sends nothing, not even a question', h.requests.length === p0 && h.confirms.length === 0 && h.text('frmOut').includes('اول یک فیدر را') && h.text('frmOut').includes('از فهرست فیدرها (پایین‌تر در همین کارت)'));
  await h.page('FDH.sel = 5');
  h.answer.value = false;
  await h.page('frmCheck()'); await h.settle();
  report('C: it asks first, naming the feeder, that only the counter is read, and that nothing moves and no point shifts; a «no» sends nothing', h.confirms.length === 1 && h.confirms[0].includes('فیدر ۵') && h.confirms[0].includes('چیزی حرکت نمی‌کند') && h.confirms[0].includes('جابه‌جا نمی‌شود') && h.confirms[0].includes('بعد از «برو ببین» هم باید جوگ بزنید') && h.posts().length === 0 && h.text('frmOut').includes('ثبت نشد'), JSON.stringify({ c: h.confirms, p: h.posts().map(r => r.path), o: h.text('frmOut') }));
  h.answer.value = true;
  const view3b = FRAME_VIEW({ count: 3, checks: [checkRow(3), checkRow(2), checkRow(1)], summary: { checks: 3, resets: 3, min_resets: 5, measured: false, dx: { n: 3, min: 0.1, max: 0.3, mean: 0.2, std: 0.1 }, dy: { n: 3, min: -0.15, max: -0.05, mean: -0.1, std: 0.05 }, worst_mm: 0.33 } });
  h.on(r => r.path === '/api/frame/check' && r.method === 'POST', () => ({ body: Object.assign({}, clone(view3b), { success: true, message: 'Reference check, feeder 5: the counter reads dx +0.300, dy -0.150 mm', check: checkRow(3) }) }));
  const before = h.requests.length;
  await h.page('frmCheck()'); await h.settle();
  const posts = h.posts(before);
  report('C: «yes» sends exactly one POST /api/frame/check?feeder=5, with no body', posts.length === 1 && posts[0].path === '/api/frame/check' && posts[0].query.feeder === '5' && posts[0].body === null && posts[0].origin === 'localhost:8080');
  report('C: nothing else is sent: no GET of the datum, no move, no feeder write', h.requests.slice(before).every(r => r.path === '/api/frame/check' || BACKGROUND.includes(r.path)), h.requests.slice(before).map(r => r.method + ' ' + r.path).join(' '));
  report('C: the answer is drawn: three rows, the figures, three Resets and still NOT measured, and that no point was shifted', (h.markup('frmChecks').match(/<tr><td><span class="num">2026/g) || []).length === 3 && h.text('frmOut').includes('بررسی مرجع فیدر ۵ ثبت شد') && h.text('frmOut').includes('+۰٫۳۰۰') && h.text('frmOut').includes('۳ ریست') && h.text('frmOut').includes('اندازه‌گیری نشده است') && h.text('frmOut').includes('هیچ نقطه‌ای جابه‌جا نشد') && h.cls('frmOut').includes('frm-ok'), h.text('frmOut'));
  report('C: the operator\'s line is Persian alone on success: the server\'s English message is not appended (it is in the journal)', !h.text('frmOut').includes('Reference check, feeder 5') && !/[A-Za-z]{4,} [A-Za-z]{4,}/.test(h.text('frmOut').replace(/frame-checks\.json|dx|dy|mm|UTC|Home/g, '')), h.text('frmOut'));
  report('C: the button is free again', h.page('FRM.busy') === false);
  // measured: only when the server says so
  const measuredView = FRAME_VIEW({ count: 5, checks: [checkRow(5)], summary: { checks: 5, resets: 5, min_resets: 5, measured: true, dx: { n: 5, min: 0.08, max: 0.16, mean: 0.12, std: 0.032 }, dy: { n: 5, min: -0.07, max: -0.02, mean: -0.048, std: 0.019 }, worst_mm: 0.171 } });
  h.on(r => r.path === '/api/frame/check' && r.method === 'POST', () => ({ body: Object.assign({}, clone(measuredView), { success: true, message: 'm', check: checkRow(5) }) }));
  await h.page('frmCheck()'); await h.settle();
  report('C: when the server says measured the card says measured, on five separate Resets, and the heading of the figures follows', h.text('frmOut').includes('اندازه‌گیری شد') && h.text('frmOut').includes('۵ ریست جدا') && h.markup('frmChecks').includes('اندازه‌گیری‌شده'));
  const sevenButNot = FRAME_VIEW({ count: 7, checks: [checkRow(7)], summary: { checks: 7, resets: 7, min_resets: 5, measured: false, dx: { n: 7, min: 0, max: 1, mean: 0.5, std: 0.3 }, dy: null, worst_mm: 1 } });
  h.on(r => r.path === '/api/frame/check' && r.method === 'POST', () => ({ body: Object.assign({}, clone(sevenButNot), { success: true, message: 'm', check: checkRow(7) }) }));
  await h.page('frmCheck()'); await h.settle();
  report('C: the page never decides «measured» itself: seven Resets with the server\'s flag false still say not measured', h.text('frmOut').includes('اندازه‌گیری نشده است') && !h.text('frmOut').includes('اندازه‌گیری شد'));

  // --- refusals, one by one: the server's code gives the Persian, nothing is drawn as recorded
  const viewBefore = h.markup('frmChecks');
  for (const code of FRAME_CODES) {
    h.on(r => r.path === '/api/frame/check' && r.method === 'POST', () => ({ body: { error: 'Cycle data refused: ' + code + '. Nothing was written.', code } }));
    await h.page('frmCheck()'); await h.settle();
    const out = h.text('frmOut');
    report(`C: refusal ${code}: Persian from the code, the server's words beside it, nothing recorded and no point shifted, the list untouched`, PERSIAN.test(out) && out.includes('چیزی ثبت نشد') && out.includes('نقطه‌ای جابه‌جا نشد') && out.includes('Cycle data refused: ' + code) && h.cls('frmOut').includes('frm-bad') && h.markup('frmChecks') === viewBefore);
  }
  h.on(r => r.path === '/api/frame/check' && r.method === 'POST', () => ({ body: { error: 'Machine is DISARMED - arm first', code: 'not_armed', armed: false } }));
  await h.page('frmCheck()'); await h.settle();
  report('C: a refusal from a gate outside the check (disarmed) is shown too, and the list is untouched', h.text('frmOut').includes('Machine is DISARMED') && h.markup('frmChecks') === viewBefore && h.errors.length === 0);

  // --- a second press while one is in flight
  h.on(r => r.path === '/api/frame/check' && r.method === 'POST', () => ({ hold: true, body: Object.assign({}, clone(view3b), { success: true, message: 'm', check: checkRow(3) }) }));
  const b2 = h.requests.length;
  const first = h.page('frmCheck()'); await h.settle();
  const secondOk = await h.page('frmCheck()'); await h.settle();
  report('C: a second press while the first is in flight is refused in words and sends nothing', secondOk === false && h.posts(b2).length === 1 && h.text('frmOut').includes('هنوز جواب نگرفته') && h.page('FRM.busy') === true);
  h.release(); await first; await h.settle();
  report('C: when the held answer arrives it is taken, and the button is free again', h.page('FRM.busy') === false && h.text('frmOut').includes('ثبت شد'));

  // --- a lost answer, and an answer that is not the view
  h.on(r => r.path === '/api/frame/check' && r.method === 'POST', () => ({ throws: true }));
  h.on(r => r.path === '/api/frame/checks' && r.method === 'GET', () => ({ body: FRAME_VIEW() }));
  const g0 = h.gets('/api/frame/checks').length;
  await h.page('frmCheck()'); await h.settle();
  report('C: a lost answer says the check MAY have been recorded, reads the list again, and shows what the server holds', h.text('frmOut').includes('ممکن است بررسی ثبت شده باشد') && h.gets('/api/frame/checks').length === g0 + 1 && h.page('FRM.busy') === false);
  h.on(r => r.path === '/api/frame/check' && r.method === 'POST', () => ({ body: { success: true, message: 'something else entirely' } }));
  h.on(r => r.path === '/api/frame/checks' && r.method === 'GET', () => ({ body: FRAME_VIEW() }));
  const g1 = h.gets('/api/frame/checks').length;
  await h.page('frmCheck()'); await h.settle();
  report('C: a success that is not the frame view is not taken for a recorded check: the page says it does not know, and reads the list again', h.text('frmOut').includes('نمی‌دانیم بررسی ثبت شد یا نه') && h.gets('/api/frame/checks').length === g1 + 1 && h.cls('frmOut').includes('frm-bad'));
  h.on(r => r.path === '/api/frame/check' && r.method === 'POST', () => ({ garbage: true, body: null }));
  const g2 = h.gets('/api/frame/checks').length;
  await h.page('frmCheck()'); await h.settle();
  report('C: an answer that is not JSON is not taken for a check either', h.gets('/api/frame/checks').length === g2 + 1 && h.page('FRM.busy') === false && h.errors.length === 0);
  report('C: every POST the card ever sent went to /api/frame/check on this server, and to no other route', h.requests.filter(r => r.method === 'POST' && !BACKGROUND.includes(r.path)).every(r => r.path === '/api/frame/check' && r.origin === 'localhost:8080'));
  // ============================== D. the consumers: a point in the frame in force, in ANOTHER frame, and an UNSIGNED one (a legacy random id) ==============================
  // The page SHOWS a stale point and never refuses it, and a legacy record is «the same frame, unsigned»: every consumer says so in its own words. Each is run here in the
  // whole page, with the datum in force a stable home-switch frame (sh-fedcba9876) and the record taught under: that same frame, a changed one, a legacy id, and a mark.
  const NOWD = 'sh-fedcba9876';
  const REC = { same: { id: NOWD, source: 'switch_home' }, changed: { id: 'sh-0123456789', source: 'switch_home' }, legacy: { id: '0a1b2c3d4e5f', source: 'switch_home' }, mark: { id: 'ab12cd34ef56', source: 'mark' } };
  const STOP_NOTE = DFR.DFR_STOP_NOTE_FA;
  const UNS = 'بدون امضا';
  await h.page(`FDH.liveDatum = { id: '${NOWD}', source: 'switch_home', set: true }`);
  // --- the visit's question, and the predicate behind it
  const needs = Object.fromEntries(Object.entries(REC).map(([k, r]) => [k, h.page(`fdhVisitNeedsConfirm({ datum_id: '${r.id}', datum_source: '${r.source}' })`)]));
  report('D visit: «برو ببین» asks first for a point taught in another frame or under a mark, never for the same frame and never for an unsigned (legacy) one', needs.same === false && needs.changed === true && needs.legacy === false && needs.mark === true, JSON.stringify(needs));
  report('D visit: with no datum in force (set false) nothing is asked (the server refuses the move)', h.page(`(FDH.liveDatum = { id: '${NOWD}', source: 'switch_home', set: false }, fdhVisitNeedsConfirm({ datum_id: 'sh-0123456789', datum_source: 'switch_home' }))`) === false);
  await h.page(`FDH.liveDatum = { id: '${NOWD}', source: 'switch_home', set: true }`);
  report('D visit: fdhOtherDatum is the same shared verdict (changed and mark are other, legacy and same are not)', h.page("fdhOtherDatum('sh-0123456789', 'switch_home')") === true && h.page("fdhOtherDatum('0a1b2c3d4e5f', 'switch_home')") === false && h.page(`fdhOtherDatum('${NOWD}', 'switch_home')`) === false && h.page("fdhOtherDatum('ab12cd34ef56', 'mark')") === true);
  const feederView = rec => `FDH.view = { datum_id: '${NOWD}', datum_source: 'switch_home', feeders: { feeders: { '5': { x_mm: 300, y_mm: 50, datum_id: '${rec.id}', datum_source: '${rec.source}' } } } }; FDH.sel = 5; FDH.visiting = false;`;
  h.answer.value = false;
  const c0 = h.confirms.length, q0 = h.requests.length;
  await h.page(feederView(REC.changed)); const vOk = await h.page('fdhVisitRun()'); await h.settle();
  const askText = h.confirms[h.confirms.length - 1] || '';
  report('D visit: for a point taught in a changed frame the question names both ids and says why (the homing setup changed, with the stop-position note), and a «no» sends nothing', vOk === false && h.confirms.length === c0 + 1 && askText.includes('sh-0123456789') && askText.includes(NOWD) && askText.includes('تنظیم Home') && askText.includes(STOP_NOTE) && !h.requests.slice(q0).some(r => r.path === '/api/feeder/visit'), askText.slice(0, 300));
  const c1 = h.confirms.length;
  h.on(r => r.path === '/api/feeder/visit', () => ({ body: { error: 'Machine is DISARMED - arm first', code: 'not_armed' } }), false);
  await h.page(feederView(REC.legacy)); await h.page('fdhVisitRun()'); await h.settle();
  report('D visit: for a legacy (unsigned) point nothing is asked: the request goes to the server (which says what it says)', h.confirms.length === c1 && h.requests.some(r => r.path === '/api/feeder/visit' && r.method === 'POST'));
  h.rules.splice(0, h.rules.length);
  await h.page(feederView(REC.same)); await h.page('FDH.visiting = false');

  // --- the tip preview's sentence
  const prev = o => Object.assign({ ok: true, gantry_target: { x: 100, y: 50 }, point: { x: 101, y: 51 }, nozzle: 2, offset_measured: true, datum_current: true, frame_verdict: 'same_id', feeder_datum_source: 'switch_home', datum_source: 'switch_home' }, o || {});
  const tip = o => h.page(`tpvSuccessText(${JSON.stringify(prev(o))}, 'فیدر ۵')`);
  const tipSame = tip(), tipUns = tip({ frame_verdict: 'same_unsigned' }), tipChg = tip({ datum_current: false, frame_verdict: 'other_frame_changed' }), tipMark = tip({ datum_current: false, frame_verdict: 'other_source', feeder_datum_source: 'mark' }), tipOld = tip({ datum_current: false, frame_verdict: undefined });
  report('D tip: the same frame says nothing about the frame', !tipSame.includes(UNS) && !tipSame.includes('تنظیم Home') && !tipSame.includes('⚠') && !tipSame.includes('ℹ'));
  report('D tip: an unsigned (legacy) point is called «بدون امضا» on an ℹ line, not a warning, and the sentence still answers', tipUns.includes('ℹ') && tipUns.includes(UNS) && !tipUns.includes('⚠') && tipUns.includes('گانتری باید به X'));
  report('D tip: a changed frame is a warning with why (and the stop-position note); a mark names the other source; an answer with no verdict (an older server) warns without a reason', tipChg.includes('⚠') && tipChg.includes('تنظیم Home') && tipChg.includes(STOP_NOTE) && tipMark.includes('⚠') && tipMark.includes('مرجعی از نوع دیگر') && tipOld.includes('⚠') && !tipOld.includes('تنظیم Home') && !tipOld.includes(UNS));
  report('D tip: no answer carries undefined or NaN', [tipSame, tipUns, tipChg, tipMark, tipOld].every(t => !BAD_WORDS.test(t)));

  // --- the coverage table's cell detail
  const covSetup = rec => `COV.answer = { datum: { id: '${NOWD}', source: 'switch_home' }, calibration: {}, nozzles: [{ nozzle: 1, letter: 'A', offset_x_mm: 0, offset_y_mm: 0, offset_state: 'reference' }], feeders: [{ feeder: 5, taught: true, x_mm: 300, y_mm: 50, xy_source: 'taught_topcam', datum_id: '${rec.id}', datum_source: '${rec.source}', datum_state: 'current', taught_old_datum: ${rec.stale} }] }; COV.index = new Map([['5:1', { state: 'ok' }]]);`;
  const covText = rec => { h.page(covSetup(rec)); return h.page('covDetailLines(5, 1)').join('\n'); };
  const covSame = covText({ id: NOWD, source: 'switch_home', stale: false });
  const covUns = covText({ id: '0a1b2c3d4e5f', source: 'switch_home', stale: false });
  const covChg = covText({ id: 'sh-0123456789', source: 'switch_home', stale: true });
  report('D coverage: the same frame has no frame line; an unsigned (legacy) pocket has one ℹ line («بدون امضا») and no warning', !covSame.includes('⚠ این جیب') && !covSame.includes(UNS) && covUns.includes('ℹ') && covUns.includes(UNS) && !covUns.includes('⚠ این جیب'), covUns.slice(0, 300));
  report('D coverage: a pocket the server calls taught in another datum is a warning with why (the homing setup changed, with the stop-position note)', covChg.includes('⚠ این جیب با دیتوم دیگری آموزش داده شده') && covChg.includes('چرا:') && covChg.includes('تنظیم Home') && covChg.includes(STOP_NOTE) && !BAD_WORDS.test(covChg.split('\n').filter(l => l.startsWith('⚠ این جیب')).join('')), covChg.slice(0, 600));

  // --- the run plan's reasons: the page words what the server's `stale_why` carries
  const plStale = h.page('RPL_STALE_FA');
  const cyclePs1 = readFileSync(join(here, '..', 'cycle.ps1'), 'utf8').replace(/^\uFEFF/, '');
  const orderLine = (cyclePs1.match(/function Format-RunStaleWhy[\s\S]*?\$order = @\(([^)]*)\)/) || [])[1] || '';
  const serverHows = [...orderLine.matchAll(/'([a-z_]+)'/g)].map(m => m[1]);
  report('D plan: the page has a sentence for every reason cycle.ps1\'s Format-RunStaleWhy can list (' + serverHows.join(', ') + ')', serverHows.length === 3 && serverHows.every(k => typeof plStale[k] === 'string' && PERSIAN.test(plStale[k])));
  const inputsOf = t => (/\(([^)]*قطبیت[^)]*)\)/.exec(t) || [])[1] || '';
  report('D plan: «the homing setup changed» lists the same inputs (the sensor and its polarity, the gap, the stroke, x_sign, the scale, the stop position, the creep speed) and ends with the same stop-position note in the plan\'s table and in the page\'s datumFrameWhyFa', plStale.other_frame_changed.endsWith(STOP_NOTE) && whyChanged.endsWith(STOP_NOTE) && inputsOf(plStale.other_frame_changed) !== '' && inputsOf(plStale.other_frame_changed) === inputsOf(whyChanged) && inputsOf(whyChanged).includes('سنسور و قطبیت آن'), plStale.other_frame_changed.slice(0, 120));
  report('D plan: the source reason names no direction (it fires for a changed source either way round)', !plStale.other_source.includes('قبلاً') && plStale.other_source.includes('با نوع مرجع فعلی یکی نیست'));
  const rpl = (k, v) => h.page(`rplArg(${JSON.stringify(k)}, ${JSON.stringify(v)})`);
  report('D plan: rplArg words a list of reasons in the server\'s order, joined by «؛», and a reason it does not know is shown as it is, never dropped', rpl('stale_why', 'other_frame_changed,other_source') === plStale.other_frame_changed + '؛ ' + plStale.other_source && rpl('stale_why', 'other_event') === plStale.other_event && rpl('stale_why', 'brand_new_reason') === 'brand_new_reason' && rpl('stale_why', '') === 'نامعلوم' && rpl('stale_why', null) === 'نامعلوم');
  const plan = (code, args) => textOf(h.page(`rplFindingHtml(${JSON.stringify({ code, args })}, 'warn')`));
  const planTaught = plan('taught_old_datum', { what: 'feeder', count: 2, stale_why: 'other_frame_changed,other_source' });
  const planFid = plan('fiducial_old_datum', { fiducial_datum: 'sh-0123456789', datum: 'sh-fedcba9876', stale_why: 'other_frame_changed' });
  report('D plan: the stale-taught finding names what, how many and WHY (the reasons in the server\'s order, joined), and says two Resets of one setup do not fire it and that the repeatability is not measured',
    planTaught.includes('جای فیدر') && planTaught.includes('۲ مورد') && planTaught.includes(plStale.other_frame_changed + '؛ ' + plStale.other_source) && planTaught.includes('دو ریست پشت‌سرهم') && planTaught.includes('اندازه‌گیری نشده است') && !BAD_WORDS.test(planTaught), planTaught.slice(0, 300));
  report('D plan: the fiducial finding names both datums and why, and says two Resets of one setup are one frame (a «frame» being a corner to a tolerance nobody has measured)',
    planFid.includes('sh-0123456789') && planFid.includes('sh-fedcba9876') && planFid.includes(plStale.other_frame_changed) && planFid.includes('یک قاب‌اند') && planFid.includes('اندازه‌گیری نشده است') && !BAD_WORDS.test(planFid), planFid.slice(0, 300));
  report('D plan: a finding with no reason (an older server) says «نامعلوم», never undefined', (t => t.includes('چرا: نامعلوم') && !BAD_WORDS.test(t))(plan('taught_old_datum', { what: 'feeder', count: 1 })));

  // --- the factory seed: every state the server can name has its sentence
  const seedFn = Object.keys(h.page('SEED_KEPT_FA')).sort();
  const seedBody = serverText.slice(serverText.indexOf('function Get-FactorySeedState('), serverText.indexOf('function Test-NozzleOffsetIsKept('));
  const serverStates = [...new Set([...seedBody.matchAll(/\$out\.state = "([a-z_]+)"/g)].map(m => m[1]))].sort();
  report('D seed: the page words exactly the reasons the server can give a kept nozzle (' + serverStates.join(', ') + ')', serverStates.length === 7 && JSON.stringify(serverStates) === JSON.stringify(seedFn), JSON.stringify(seedFn));
  const seedT = d => h.page(`seedAnswerText(${JSON.stringify(d)})`);
  const s1 = seedT({ seeded: [1, 2], written: true, kept: [{ nozzle: 3, code: 'calibrated' }, { nozzle: 4, code: 'other_source' }, { nozzle: 5, code: 'edited' }, { nozzle: 6, code: 'no_entry' }, { nozzle: 7, code: 'mystery', reason: 'a reason the page does not know' }] });
  report('D seed: the answer names the nozzles re-seeded, each kept nozzle with its own reason (an unknown code falls back to the server\'s reason), and that a factory figure is not a measurement',
    s1.includes('نازل‌های ۱، ۲ هنوز دقیقاً عدد کارخانه بودند') && s1.includes('۵ نازل دست‌نخورده ماند') && s1.includes('نازل ۳: کالیبره‌شده') && s1.includes('نازل ۴: منبع آفستش فایل کارخانه نیست') && s1.includes('نازل ۵: عددش با جدول کارخانه فرق دارد') && s1.includes('نازل ۷: a reason the page does not know') && s1.includes('اندازه‌گیری‌شده نیست') && !BAD_WORDS.test(s1), s1);
  const s2 = seedT({ seeded: [], kept: { nozzle: 3, code: 'calibrated' } });
  report('D seed: nothing seeded says nothing was written; a single kept nozzle (PowerShell writes a one-element list as the element) is still listed', s2.includes('هیچ نازلی نبود') && s2.includes('چیزی نوشته نشد') && s2.includes('۱ نازل دست‌نخورده ماند') && s2.includes('نازل ۳'));
  const s3 = seedT({ seeded: 4, written: false });
  report('D seed: a re-seed that changed nothing says the file was not written again', s3.includes('نازل‌های ۴') && s3.includes('چیزی عوض نشد؛ فایل دوباره نوشته نشد'));
  report('D seed: garbage in (no answer, a list of junk) never throws and never says undefined', [null, undefined, {}, { seeded: ['x', 1.5, null], kept: [null, 5, 'x'] }].every(a => { try { const t = seedT(a); return typeof t === 'string' && !BAD_WORDS.test(t) && t.includes('اندازه‌گیری‌شده نیست'); } catch (e) { return false; } }));

  // --- the calibration save names the measured nozzles it changed, and a refusal writes nothing
  h.on(r => r.path === '/api/calibration/save', () => ({ body: { success: true, changed: [{ nozzle: 2, old_x_mm: 1, new_x_mm: 2 }, { nozzle: 5 }] } }));
  const sv1 = await h.page("saveCalib({ offset_frame: 'nozzle_1', nozzles: {} })"); await h.settle();
  const logTxt = () => h.text('jobLogBox');
  report('D save: a save that changed measured or hand-set nozzles logs which (their numbers in Persian), and still succeeds', sv1 === true && logTxt().includes('کالیبراسیون ذخیره شد') && logTxt().includes('نازل ۲، نازل ۵'), logTxt().slice(0, 200));
  h.on(r => r.path === '/api/calibration/save', () => ({ body: { success: true, changed: { nozzle: 3 } } }));
  await h.page("saveCalib({ offset_frame: 'nozzle_1', nozzles: {} })"); await h.settle();
  report('D save: one changed nozzle written as a single object is named too', logTxt().includes('نازل ۳'));
  const logBefore = logTxt();
  h.on(r => r.path === '/api/calibration/save', () => ({ body: { success: true } }));
  await h.page("saveCalib({ offset_frame: 'nozzle_1', nozzles: {} })"); await h.settle();
  report('D save: nothing changed, nothing extra logged', logTxt() === logBefore);
  h.on(r => r.path === '/api/calibration/save', () => ({ body: { error: 'Calibration not saved: nozzle 2 is measured', code: 'nozzle_measured_to_seed' } }));
  const sv4 = await h.page("saveCalib({ offset_frame: 'nozzle_1', nozzles: {} })"); await h.settle();
  report('D save: the seed protection\'s refusal returns false, logs no success and reloads the file from the server', sv4 === false && logTxt() === logBefore && h.gets('/api/calibration/get').length + h.requests.filter(r => /calibration/.test(r.path) && r.method === 'GET').length >= 1);

  report('C: the page threw nothing and left no unhandled rejection through all of it', h.errors.length === 0, h.errors.map(e => String(e && e.stack || e)).slice(0, 2).join(' | '));
} finally {
  h.off();
}
done();
