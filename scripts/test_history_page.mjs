// Offline test of the page's side of the history of the saved position files (P3, 2026-11-11: «a saved position stays until the user changes or recalibrates it»).
//
//   node scripts/test_history_page.mjs [path/to/index.html]
//
// Three things, in order:
//   A  the PURE part of the HIST block of webui/index.html (the Persian names of the files and the reasons, the counts of a version, one change of a difference with the old and the new
//      number, the warnings, the list of versions, the difference, the question asked before a restore, the export's name, text, bytes and hash check), run ALONE in an empty vm context
//      with only the page's faNum and esc beside it: Persian for every state, never undefined or NaN, every server string HTML-escaped;
//   B  the block and the page's markup read as text: the five routes and no other, one POST (the restore), every request through serverFetch with stop = true, no storage, no timer, no
//      motion helper, the ids it draws into, the hooks, and a Persian sentence in the refusal table for every history_ code the SERVER can answer with (read from its text, so a code
//      added there without a sentence fails here), and the failed-copy sentence that is found wherever a write wrapped it;
//   C  the block in the WHOLE page, run unchanged in a node vm against a stand-in DOM and a fake server that keeps four files and their versions: the card is read when the settings view
//      comes into sight (reads only); a version is compared (the old and the new number are in the table); a restore asks its question from a difference read NOW, sends the revision it
//      was shown, writes nothing when declined, and re-reads the cards that show the file; each refusal the server can give is said in Persian with what clears it, and a stale one shows
//      the difference that is true now; job.json is the one file the page also holds (the page's unsaved change is written first, autosave does not start meanwhile, the page's job is
//      replaced by the file, a held autosave or a failed flush refuses); a named job restored by its Persian name; the calibration and the feeders views read again; the export saves the
//      server's bundle byte for byte, checks the hash of each part first when the browser can, and saves nothing from a bundle that does not match its header.
//
// WARNING Nothing here is a safety function, and the history code adds none. A green run says the page lists, compares, restores and exports what the server hands it, and says what would be
// lost before it asks; it cannot say that a number was RIGHT: a position TAUGHT by eye with the top camera, a MEASURED offset and a FACTORY figure are kept alike. The standing residuals are
// unchanged: a single-channel E-stop that needs a person, and it is the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no
// controller- or drive-enforced travel limit (the soft limits live only in the PowerShell host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a
// belief; the effect of 106r on a Z lift is unproven. Not verified here: a real browser, PowerShell 5.1, and anything on the machine.
import { readFileSync } from 'node:fs';
import { createHash, webcrypto } from 'node:crypto';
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
const BAD_WORDS = /undefined|NaN|\[object/;
const clone = o => (o === undefined ? undefined : JSON.parse(JSON.stringify(o)));
const sha = t => createHash('sha256').update(typeof t === 'string' ? Buffer.from(t, 'utf8') : t).digest('hex');
const uniq = a => [...new Set(a)];
const J = o => JSON.stringify(o);

const html = readFileSync(pagePath, 'utf8').replace(/^﻿/, '');
const serverText = readFileSync(join(here, '..', 'webui-server.ps1'), 'utf8').replace(/^﻿/, '');
const noComments = t => t.split('\n').map(l => l.replace(/^\s*\/\/.*$/, '').replace(/\s\/\/\s.*$/, '')).join('\n');

// ============================== the text of the blocks ==============================
const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
if (scripts.length !== 1) { report(`B: the page has exactly one inline script (found ${scripts.length})`, false); done(); }
const code = scripts[0][2];
const lineOffset = html.slice(0, scripts[0].index + scripts[0][0].indexOf('>') + 1).split('\n').length - 1;
const once = (t, s) => t.indexOf(s) >= 0 && t.indexOf(s, t.indexOf(s) + 1) < 0;
const h0 = code.indexOf('// === HIST BEGIN ===');
const h1 = code.indexOf('// === HIST END ===');
const p0 = code.indexOf('// === HIST PURE BEGIN ===');
const p1 = code.indexOf('// === HIST PURE END ===');
const jEnd = code.indexOf('// === JOB END ===');
report('B: the HIST block and its PURE part are in the page, each marker once, the pure part inside the block, the block after the JOB block it uses',
  once(code, '// === HIST BEGIN ===') && once(code, '// === HIST END ===') && once(code, '// === HIST PURE BEGIN ===') && once(code, '// === HIST PURE END ===') && jEnd >= 0 && jEnd < h0 && h0 < p0 && p0 < p1 && p1 < h1);
if (!(h0 >= 0 && p0 > h0 && p1 > p0 && h1 > p1)) done();
const histBlock = code.slice(h0, h1);
const histText = code.slice(h0, p1 + '// === HIST PURE END ==='.length);   // the constants and the pure part
const faNumLine = (code.match(/^const faNum = .*;$/m) || [''])[0];
const escLine = (code.match(/^function esc\(s\) \{.*\}$/m) || [''])[0];
report('B: the page\'s faNum and esc are the one-line definitions this test runs the pure part beside', faNumLine !== '' && escLine !== '');

// ============================== A. the pure part ==============================
const ctxA = vm.createContext({ TextEncoder, atob, Uint8Array });
vm.runInContext([faNumLine, escLine, histText].join('\n'), ctxA);
const F = vm.runInContext('({ HIST_SRC_FA, HIST_FIELD_FA, HIST_SECTION_FA, HIST_GROUP_FA, HIST_REASON_FA, histSrcVal, histBeforeFa, histFileFa, histWhenFa, histStampFa, histSizeFa, histReasonFa, histSummaryFa, histValFa, histChangeRow, histChangeLine, histWarnFa, histCurrentFa, histVersionsHtml, histDiffHtml, histConfirmText, histExportName, histExportText, histExportShape, histPartBytes, histExportVerify, HIST_FIXED, HIST_SHOW_MAX, HIST_ASK_MAX })', ctxA);
const textOf = m => String(m).replace(/<[^>]*>/g, ' ').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&amp;/g, '&').replace(/\s+/g, ' ').trim();

report('A1 the four files and a named job have their Persian names; anything else is shown as it is, never undefined',
  F.histFileFa('feeders.json') === 'فیدرها (feeders.json)' && F.histFileFa('cycle.json') === 'تنظیمات چرخه (cycle.json)' && F.histFileFa('nozzle-calibration.json') === 'آفست نازل‌ها (nozzle-calibration.json)' && F.histFileFa('job.json') === 'کار جاری (job.json)'
  && F.histFileFa('jobs/لوح ۱') === 'کار نام‌دار «لوح ۱»' && F.histFileFa('jobs/') === 'jobs/' && F.histFileFa('') === '—' && F.histFileFa(undefined) === '—' && F.histFileFa('x.json') === 'x.json' && F.histFileFa('constructor') === 'constructor' && F.histFileFa('__proto__') === '__proto__');
report('A2 a UTC time is date and seconds in Persian digits with the zone said; a text that is no time is «نامعلوم»',
  F.histWhenFa('2026-11-11T08:15:30.1230000Z') === '۲۰۲۶-۱۱-۱۱ ۰۸:۱۵:۳۰ UTC' && F.histWhenFa('2026-11-11T08:15:30Z') === '۲۰۲۶-۱۱-۱۱ ۰۸:۱۵:۳۰ UTC' && ['', null, undefined, 5, 'x', '2026-11-11', {}].every(v => F.histWhenFa(v) === 'نامعلوم'));
report('A3 a stamp (upper or lower case, as it is inside a reason) reads the same way; a text that is no stamp is «نامعلوم»',
  F.histStampFa('20261111T081530123Z') === '۲۰۲۶-۱۱-۱۱ ۰۸:۱۵:۳۰ UTC' && F.histStampFa('20261111t081530123z') === '۲۰۲۶-۱۱-۱۱ ۰۸:۱۵:۳۰ UTC' && ['', null, '2026', '20261111T0815Z'].every(v => F.histStampFa(v) === 'نامعلوم'));
report('A4 the reasons the server writes are in Persian, a restore\'s two reasons carry the version\'s time, and an unknown reason (or a name on Object.prototype) is \'\' so the row shows it as it is',
  F.histReasonFa('api-feeder-teach') === 'یاد دادن فیدر' && F.histReasonFa('deleted') === 'حذف کار نام‌دار' && F.histReasonFa('run-first-done') === 'پایان اولین اجرای کار'
  && F.histReasonFa('before-restore-20261111t081530123z') === 'پیش از برگرداندن نسخهٔ ۲۰۲۶-۱۱-۱۱ ۰۸:۱۵:۳۰ UTC' && F.histReasonFa('restore-20261111t081530123z') === 'برگرداندن نسخهٔ ۲۰۲۶-۱۱-۱۱ ۰۸:۱۵:۳۰ UTC'
  && ['zzz', 'constructor', '__proto__', 'toString', '', null, undefined, 5].every(v => F.histReasonFa(v) === ''));
report('A5 sizes: bytes under 1 KB, KB above, «—» for a number that is no size',
  F.histSizeFa(0) === '۰ بایت' && F.histSizeFa(1023) === '۱۰۲۳ بایت' && F.histSizeFa(1024) === '۱ KB' && F.histSizeFa(10240) === '۱۰ KB' && F.histSizeFa(-1) === '—' && F.histSizeFa(NaN) === '—' && F.histSizeFa('7') === '—');

// ---- the counts of a version
const SUM = {
  feeders: { readable: true, feeders: 80, taught: 12, depth_set: 3 },
  calibration: { readable: true, nozzles: 12, measured: 3, factory: 8, other: 1 },
  cycle: { readable: true, board_points: 4, tips: 2, reject_taught: true, z_timing_source: 'assumed' },
  job: { readable: true, parts: 120, origin: true, fiducials: 2, name: 'board-a.csv' },
};
const sf = (k, s) => F.histSummaryFa(k, s);
report('A6 feeders: how many, how many TAUGHT (آموزش‌داده‌شده), how many with a pick depth', sf('feeders', SUM.feeders) === '۸۰ فیدر، ۱۲ آموزش‌داده‌شده، ۳ با عمق برداشت' && sf('feeders', { readable: true, feeders: 0, taught: 0, depth_set: 0 }) === '۰ فیدر، ۰ آموزش‌داده‌شده');
report('A7 calibration: the nozzles, how many MEASURED (اندازه‌گیری‌شده), how many FACTORY (کارخانه), and the ones that are neither said so',
  sf('calibration', SUM.calibration) === '۱۲ نازل: ۳ اندازه‌گیری‌شده، ۸ کارخانه، ۱ نه این و نه آن (دستی یا ناقص)' && sf('calibration', { readable: true, nozzles: 12, measured: 0, factory: 12, other: 0 }) === '۱۲ نازل: ۰ اندازه‌گیری‌شده، ۱۲ کارخانه');
report('A8 cycle: the points, the tips, the reject position taught or not, and the Z timing as assumed or measured',
  sf('cycle', SUM.cycle) === '۴ نقطهٔ برد، ۲ نوک نازل، جای ریجکت آموزش‌داده‌شده، زمان‌بندی Z: فرضی' && sf('cycle', { readable: true, board_points: 0, tips: 0, reject_taught: false, z_timing_source: 'measured' }) === '۰ نقطهٔ برد، ۰ نوک نازل، بدون جای ریجکت، زمان‌بندی Z: اندازه‌گیری‌شده'
  && sf('cycle', { readable: true, board_points: 0, tips: 0, reject_taught: false, z_timing_source: '' }) === '۰ نقطهٔ برد، ۰ نوک نازل، بدون جای ریجکت');
report('A9 job and named job: the parts, the origin taught or not, the marks, the file it came from',
  sf('job', SUM.job) === '۱۲۰ قطعه، مبدأ برد آموزش‌داده‌شده، ۲ مارک، فایل board-a.csv' && sf('named_job', { readable: true, parts: 0, origin: false, fiducials: 0, name: '' }) === '۰ قطعه، مبدأ برد ندارد، ۰ مارک');
report('A10 a version that does not read, a missing summary and missing counts are said, never undefined or NaN',
  sf('feeders', { readable: false }) === 'خوانده نشد (متن JSON درست نیست)' && sf('cycle', null) === 'خوانده نشد (متن JSON درست نیست)' && sf('job', undefined) === 'خوانده نشد (متن JSON درست نیست)'
  && !BAD_WORDS.test(sf('feeders', { readable: true })) && !BAD_WORDS.test(sf('calibration', { readable: true, nozzles: NaN })) && sf('feeders', { readable: true }) === '— فیدر، — آموزش‌داده‌شده');

// ---- one change of a difference
const CH = (group, id, field, kind, current, version, path) => ({ path: path || (id !== '' ? `${group}.${id}${field ? '.' + field : ''}` : group + (field ? '.' + field : '')), group, id, field, kind, current, version });
const cr = c => clone(F.histChangeRow(c));
const r1 = cr(CH('feeders', '12', 'x_mm', 'changed', 106.5, 101.5));
report('A11 a changed coordinate: whose, which field, and the old and the new number exactly as the file holds them (Latin digits)',
  r1.who === 'فیدر ۱۲' && r1.field === 'x_mm' && r1.fieldFa === 'X (mm)' && r1.kind === 'changed' && r1.kindFa === 'تغییر' && r1.cur === '106.5' && r1.ver === '101.5'
  && F.histChangeLine(CH('feeders', '12', 'x_mm', 'changed', 106.5, 101.5)) === 'فیدر ۱۲ — X (mm): 106.5 ← 101.5');
const r2 = cr(CH('feeders', '3', 'y_mm', 'added', null, 40));
const r3 = cr(CH('feeders', '4', 'x_mm', 'removed', 103.5, null));
report('A12 a value only the version has says so on the «now» side; one only the file has says so on the «version» side; neither is shown as a number',
  r2.kind === 'added' && r2.cur === '— (ندارد)' && r2.ver === '40' && r2.kindFa === 'در نسخه هست و افزوده می‌شود' && r3.kind === 'removed' && r3.ver === '— (ندارد)' && r3.cur === '103.5' && r3.kindFa === 'در نسخه نیست و پاک می‌شود');
const r4 = [cr(CH('nozzles', '3', 'calibrated', 'changed', true, false)), cr(CH('nozzles', '3', 'offset_x_mm', 'changed', 1.25, 0)), cr(CH('tips', '4', 'delta_mm', 'changed', 0.5, 0.25)), cr(CH('packages', '0402', 'thickness_mm', 'changed', 0.3, 0.35)),
  cr(CH('components', 'R12', 'x', 'changed', 10, 11)), cr(CH('board', '', 'points[3].x', 'changed', 1, 2, 'board.points[3].x')), cr(CH('z_timing', '', 'base_ms', 'changed', 300, 250, 'z_timing.base_ms')), cr(CH('weird', '', 'a.b', 'changed', 'x', 'y', 'weird.a.b'))];
report('A13 nozzles, tips, packages, components and the sections have their Persian names; a flag is «بله»/«خیر»; a name the page does not know shows its path as it is',
  r4[0].who === 'نازل ۳' && r4[0].fieldFa === 'اندازه‌گیری‌شده' && r4[0].cur === 'بله' && r4[0].ver === 'خیر' && r4[1].fieldFa === 'آفست X (mm)' && r4[2].who === 'نوک نازل ۴' && r4[3].who === 'پکیج 0402' && r4[4].who === 'قطعه R12'
  && r4[5].who === 'نقطه‌های برد' && r4[5].field === 'points[3].x' && r4[6].who === 'زمان‌بندی Z' && r4[7].who === 'weird.a.b' && r4[7].fieldFa === '');
report('A14 values: null is «خالی (null)», a long text is cut, a number that is not finite is «؟»; a change with nothing in it does not throw and says nothing undefined',
  F.histValFa(null) === 'خالی (null)' && F.histValFa(undefined) === 'خالی (null)' && F.histValFa('x'.repeat(100)).length === 78 && F.histValFa(Infinity) === '؟' && F.histValFa(true) === 'بله' && F.histValFa(0) === '0'
  && !BAD_WORDS.test(J(cr(null))) && !BAD_WORDS.test(J(cr({}))) && !BAD_WORDS.test(F.histChangeLine({})));

// ---- the warnings
const wt = w => F.histWarnFa(w);
report('A15 a TAUGHT position lost or moved names the feeder; a MEASURED offset lost names the nozzle and what it becomes (FACTORY figure, something else, or no row)',
  wt({ kind: 'taught_lost', feeder: 4 }) === 'فیدر ۴: موقعیت آموزش‌داده‌شدهٔ فعلی در این نسخه نیست و از فایل می‌رود.' && wt({ kind: 'taught_moved', feeder: 1 }) === 'فیدر ۱: موقعیت آموزش‌داده‌شدهٔ فعلی به جای دیگری برمی‌گردد.'
  && wt({ kind: 'measured_lost', nozzle: 3, becomes: 'factory' }) === 'نازل ۳: آفست اندازه‌گیری‌شدهٔ فعلی از فایل می‌رود و می‌شود: عدد کارخانه.'
  && wt({ kind: 'measured_lost', nozzle: 5, becomes: 'other' }).includes('نه اندازه‌گیری‌شده است و نه کارخانه') && wt({ kind: 'measured_lost', nozzle: 6, becomes: 'missing' }).includes('بدون ردیف'));
report('A16 a warning the page does not know is said, not dropped; a malformed one says nothing undefined', wt({ kind: 'zzz' }) === 'هشدار ناشناخته: zzz' && !BAD_WORDS.test(wt(null)) && !BAD_WORDS.test(wt({ kind: 'taught_lost' })));

// ---- the current file, the versions, the difference
const CUR_OK = { exists: true, bytes: 2048, sha256: 'a'.repeat(64), modified: '2026-11-11T09:00:00.0000000Z', readable: true, why: '', summary: SUM.feeders };
report('A17 the file now, in one line: size, last change, counts; a file that is not there, one that does not read, nothing at all',
  F.histCurrentFa('feeders', CUR_OK) === 'فایل فعلی: ۲ KB، آخرین تغییر ۲۰۲۶-۱۱-۱۱ ۰۹:۰۰:۰۰ UTC، ۸۰ فیدر، ۱۲ آموزش‌داده‌شده، ۳ با عمق برداشت' && F.histCurrentFa('feeders', { exists: false }) === 'فایل فعلی: وجود ندارد.'
  && F.histCurrentFa('feeders', Object.assign({}, CUR_OK, { readable: false, why: 'x is not valid JSON' })).endsWith('متن JSON درست نیست (x is not valid JSON)') && F.histCurrentFa('feeders', null) === '' && F.histCurrentFa('feeders', {}) === '');
const VER = (i, over) => Object.assign({ id: `2026111108${String(i).padStart(2, '0')}00000Z-api-feeder-teach`, stamp: `2026111108${String(i).padStart(2, '0')}00000Z`, at: `2026-11-11T08:${String(i).padStart(2, '0')}:00.0000000Z`, reason: 'api-feeder-teach', bytes: 900, sha256: 'b'.repeat(64), readable: true, same_as_current: false, summary: SUM.feeders }, over || {});
const LIST = { ok: true, kind: 'history_list', file: 'feeders.json', file_kind: 'feeders', current: CUR_OK, versions: [VER(2, { reason: "<img src=x onerror=alert(1)>", id: 'v"<b>' }), VER(1, { same_as_current: true }), VER(0, { readable: false, summary: { readable: false } })], count: 3, truncated: false };
const vh = F.histVersionsHtml(LIST, LIST.versions[1].id);
report('A18 each version is a row with its time, the reason in Persian and as it is, its size and its counts; a button per row is an index into the list it was drawn from; the picked one and the one equal to the file now are marked',
  (vh.match(/class="hist-row/g) || []).length === 3 && vh.includes('onclick="histPick(0)"') && vh.includes('onclick="histPick(1)"') && vh.includes('onclick="histPick(2)"') && /hist-row hist-sel hist-same"/.test(vh) && vh.includes('همان فایل فعلی')
  && vh.includes('۲۰۲۶-۱۱-۱۱ ۰۸:۰۱:۰۰ UTC') && vh.includes('یاد دادن فیدر') && vh.includes('خوانده نشد (متن JSON درست نیست)') && vh.includes('۸۰ فیدر'));
report('A19 every string of the server is escaped in the list (a reason or an id with markup is text)', !vh.includes('<img') && !vh.includes('<b>') && vh.includes('&lt;img src=x onerror=alert(1)&gt;') && vh.includes('data-ver="v&quot;&lt;b&gt;"'));
report('A20 no version yet is said and what makes the first one; a cut list says how many of how many; nothing undefined',
  F.histVersionsHtml({ versions: [] }, '').includes('هنوز نسخه‌ای نگه داشته نشده') && F.histVersionsHtml(null, '').includes('هنوز نسخه‌ای نگه داشته نشده') && F.histVersionsHtml(Object.assign({}, LIST, { truncated: true, count: 450 }), '').includes('فقط ۳ نسخهٔ تازه‌تر از ۴۵۰ نسخه')
  && !BAD_WORDS.test(vh) && !BAD_WORDS.test(F.histVersionsHtml({ versions: [null, {}] }, '')));

const DIFF = {
  ok: true, kind: 'history_diff', file: 'feeders.json', file_kind: 'feeders', version: VER(1), current: CUR_OK, expect: 'c'.repeat(64), can_restore: true, restore_problem: '', identical: false, compared: true, too_large: false, total_changes: 3, truncated: false,
  changes: [CH('feeders', '1', 'x_mm', 'changed', 106.5, 100), CH('feeders', '3', 'x_mm', 'added', null, 90), CH('feeders', '4', 'x_mm', 'removed', 103.5, null)],
  warnings: [{ kind: 'taught_moved', feeder: 1 }, { kind: 'taught_lost', feeder: 4 }],
};
const dh = F.histDiffHtml(DIFF, {});
report('A21 the difference: the version\'s time and reason, its counts and the file\'s, the changes as a table with the old and the new number, the warnings, and an enabled restore button',
  dh.includes('۲۰۲۶-۱۱-۱۱ ۰۸:۰۱:۰۰ UTC') && dh.includes('در این نسخه: ۸۰ فیدر') && dh.includes('فایل فعلی: ۲ KB') && (dh.match(/<tr>/g) || []).length === 4 && dh.includes('<td class="hist-num">106.5</td><td class="hist-num">100</td>')
  && dh.includes('<td class="hist-num">— (ندارد)</td><td class="hist-num">90</td>') && dh.includes('<td class="hist-num">103.5</td><td class="hist-num">— (ندارد)</td>') && dh.includes('۳ تغییر؛ «اکنون» مقدار فایل فعلی است')
  && dh.includes('موقعیت آموزش‌داده‌شدهٔ فعلی به جای دیگری برمی‌گردد') && dh.includes('موقعیت آموزش‌داده‌شدهٔ فعلی در این نسخه نیست') && /id="histRestoreBtn" onclick="histRestore\(\)">/.test(dh) && !/disabled/.test(dh));
const textDh = textOf(dh);
report('A22 a version the validators refuse cannot be restored: the reason is shown and the button is disabled; a version equal to the file says so and has nothing to restore',
  /disabled/.test(F.histDiffHtml(Object.assign({}, DIFF, { can_restore: false, restore_problem: 'feeders.json is a version this server does not read' }), {})) && textOf(F.histDiffHtml(Object.assign({}, DIFF, { can_restore: false, restore_problem: 'feeders.json is a version this server does not read' }), {})).includes('این نسخه برگردانده نمی‌شود: امروز به‌عنوان فایل ذخیره‌شده پذیرفته نمی‌شود (feeders.json is a version this server does not read)')
  && /disabled/.test(F.histDiffHtml(Object.assign({}, DIFF, { identical: true, changes: [], total_changes: 0 }), {})) && F.histDiffHtml(Object.assign({}, DIFF, { identical: true, changes: [], total_changes: 0 }), {}).includes('بایت‌به‌بایت همان فایل فعلی است'));
report('A23 a restore in progress disables the button; a difference being read says so and draws no button',
  /disabled/.test(F.histDiffHtml(DIFF, { busy: true })) && F.histDiffHtml(null, {}).includes('در حال خواندن تفاوت') && !F.histDiffHtml(null, {}).includes('histRestoreBtn') && F.histDiffHtml(DIFF, { loading: true }).includes('در حال خواندن تفاوت'));
const odd = F.histDiffHtml(Object.assign({}, DIFF, { too_large: true, changes: [], total_changes: 0, compared: false, warnings: [] }), {});
const same0 = F.histDiffHtml(Object.assign({}, DIFF, { changes: [], total_changes: 0, warnings: [] }), {});
const unread = F.histDiffHtml(Object.assign({}, DIFF, { current: Object.assign({}, CUR_OK, { readable: false, why: 'bad' }), compared: false, changes: [], total_changes: 0, warnings: [] }), {});
const trunc = F.histDiffHtml(Object.assign({}, DIFF, { truncated: true, total_changes: 450 }), {});
report('A24 the odd cases are said: files too big to compare, bytes that differ with no value different, a file now that is not JSON (and that its bytes are kept first), a cut list of changes',
  odd.includes('بزرگ‌ترند؛ تفاوت نشان داده نمی‌شود') && same0.includes('فقط قالب فایل') && unread.includes('فایل فعلی متن JSON درست نیست') && unread.includes('بایت‌های فایل فعلی پیش از آن در تاریخچه نگه داشته می‌شود')
  && trunc.includes('۴۵۰ تغییر (۳ تای اول نشان داده شد)') && trunc.includes('تعداد تغییرها از حد گذشت'));
const many = F.histDiffHtml(Object.assign({}, DIFF, { total_changes: 400, changes: Array.from({ length: 400 }, (_, i) => CH('feeders', String(i + 1), 'x_mm', 'changed', i, i + 1)) }), {});
report('A25 a difference draws at most 200 rows and says how many it did not draw', (many.match(/<tr>/g) || []).length === 201 && many.includes('۴۰۰ تغییر (۲۰۰ تای اول نشان داده شد)') && F.HIST_SHOW_MAX === 200);
const evil = F.histDiffHtml(Object.assign({}, DIFF, { version: VER(1, { reason: '<script>x</script>' }), restore_problem: '<i>', can_restore: false, changes: [CH('weird', '', '<u>', 'changed', '<b>', '</td>', '<p>')], total_changes: 1 }), {});
report('A26 every string of the server is escaped in the difference (a reason, a problem, a path, a value)', !/<script|<i>|<u>|<b>|<p>/.test(evil.replace(/<\/?(div|b|small|bdi|table|thead|tbody|tr|td|th|ul|li|button|span)[^>]*>/g, '')) && evil.includes('&lt;script&gt;') && evil.includes('&lt;/td&gt;') && !BAD_WORDS.test(dh) && !BAD_WORDS.test(evil));
const evilWarn = F.histDiffHtml(Object.assign({}, DIFF, { warnings: [{ kind: '<img src=x onerror=1>' }, { kind: 'measured_lost', nozzle: 3, becomes: '<b>' }] }), {});
report('A26b a warning the page does not know is drawn as text: its name from the server is escaped', !evilWarn.includes('<img') && evilWarn.includes('&lt;img src=x onerror=1&gt;') && !BAD_WORDS.test(evilWarn));

// ---- the question
const ask = F.histConfirmText('feeders.json', DIFF, { slot: '', count: 0 });
report('A27 the question names the version and the file, the number of changes with the first ones (now ← in the version), what TAUGHT value would go, and that the current file is kept first',
  ask.startsWith('«فیدرها (feeders.json)» همان‌طور که پیش از تغییرِ ۲۰۲۶-۱۱-۱۱ ۰۸:۰۱:۰۰ UTC بود برگردانده شود؟') && ask.includes('این نسخه فایل را پیش از آن تغییر نشان می‌دهد، نه بعد از آن؛ تغییری که جایش را گرفت: یاد دادن فیدر') && ask.includes('آنچه عوض می‌شود: ۳ تغییر (اکنون ← در نسخه):')
  && ask.includes('• فیدر ۱ — X (mm): 106.5 ← 100') && ask.includes('• فیدر ۳ — X (mm): — (ندارد) ← 90') && ask.includes('• فیدر ۴ — X (mm): 103.5 ← — (ندارد)')
  && ask.includes('⚠ فیدر ۴: موقعیت آموزش‌داده‌شدهٔ فعلی در این نسخه نیست و از فایل می‌رود.') && ask.includes('⚠ فیدر ۱: موقعیت آموزش‌داده‌شدهٔ فعلی به جای دیگری برمی‌گردد.')
  && ask.includes('فایل فعلی پیش از آن در تاریخچه (data-history) نگه داشته می‌شود') && ask.includes('هیچ چیز را حرکت نمی‌دهد و هیچ عددی را دوباره اندازه نمی‌گیرد') && ask.includes('قاب Home خودش را همراه دارد') && !BAD_WORDS.test(ask));
const askMany = F.histConfirmText('feeders.json', Object.assign({}, DIFF, { total_changes: 400, changes: Array.from({ length: 400 }, (_, i) => CH('feeders', String(i + 1), 'x_mm', 'changed', i, i + 1)), warnings: Array.from({ length: 12 }, (_, i) => ({ kind: 'taught_lost', feeder: i + 1 })) }), {});
report('A28 a long difference names the first 8 changes and warnings and counts the rest (400 changes: 392 more; 12 warnings: 4 more)',
  (askMany.match(/^• /gm) || []).length === 8 && askMany.includes('… و ۳۹۲ تغییر دیگر (در جدول کارت هست)') && (askMany.match(/^⚠ فیدر/gm) || []).length === 8 && askMany.includes('⚠ … و ۴ هشدار دیگر') && F.HIST_ASK_MAX === 8);
const askJob = F.histConfirmText('job.json', Object.assign({}, DIFF, { file: 'job.json' }), { count: 120, slot: '' });
const askCycle = F.histConfirmText('cycle.json', DIFF, {});
const askNamed = F.histConfirmText('jobs/لوح ۱', DIFF, { slot: 'لوح ۱', count: 5 });
const askNamedOther = F.histConfirmText('jobs/لوح ۱', DIFF, { slot: 'لوح ۲', count: 5 });
const askCal = F.histConfirmText('nozzle-calibration.json', Object.assign({}, DIFF, { warnings: [{ kind: 'measured_lost', nozzle: 3, becomes: 'factory' }] }), {});
report('A29 each file adds what is true of it: the job replaces the page\'s job (its parts counted), cycle.json refreshes the Z timing model, a named job is not replaced on the page unless it came from it, the calibration names the MEASURED offset that goes',
  askJob.includes('کار روی این صفحه (۱۲۰ قطعه) با این نسخه جایگزین می‌شود') && askCycle.includes('مدل زمان‌بندی Z که سرور در حافظه دارد') && askNamed.includes('کار روی صفحه از همین کار نام‌دار آمده') && !askNamedOther.includes('از همین کار نام‌دار آمده')
  && askNamed.startsWith('«کار نام‌دار «لوح ۱»» همان‌طور که پیش از تغییرِ ۲۰۲۶-۱۱-۱۱ ۰۸:۰۱:۰۰ UTC بود برگردانده شود؟') && askCal.includes('⚠ نازل ۳: آفست اندازه‌گیری‌شدهٔ فعلی از فایل می‌رود و می‌شود: عدد کارخانه.') && !askCal.includes('قاب Home') && !askJob.includes('مدل زمان‌بندی Z'));
report('A30 the odd cases have their own sentence: too large to compare, not compared, no value different',
  F.histConfirmText('feeders.json', Object.assign({}, DIFF, { too_large: true }), {}).includes('بزرگ‌ترند؛ کل فایل با این نسخه جایگزین می‌شود') && F.histConfirmText('feeders.json', Object.assign({}, DIFF, { compared: false }), {}).includes('تفاوت مقدار به مقدار خوانده نشد')
  && F.histConfirmText('feeders.json', Object.assign({}, DIFF, { total_changes: 0, changes: [], warnings: [] }), {}).includes('هیچ مقداری عوض نمی‌شود؛ فقط قالب فایل فرق دارد') && !BAD_WORDS.test(F.histConfirmText(undefined, undefined, undefined)));

// ---- P3 fix round (2026-11-12): what a row's time and reason are, every warning, every source word, the boundaries
const VERX = (n, over) => Object.assign({ id: `20261111T08${String(10 + n).padStart(2, '0')}00000Z-api-feeder-teach`, stamp: '', at: `2026-11-11T08:${String(10 + n).padStart(2, '0')}:00.0000000Z`, reason: 'api-feeder-teach', bytes: 900, read: true, readable: true, same_as_current: false, summary: SUM.feeders }, over || {});
const listH = F.histVersionsHtml({ file_kind: 'feeders', versions: [VERX(1)], count: 1, truncated: false, unread: 0, limits: { read_max_bytes: 524288 } }, '');
report('A50 a row says it is the file BEFORE a change («پیش از تغییرِ <time>») and names the change that took its place; it never reads as the state after it (findings 4 and 19)',
  textOf(listH).includes('پیش از تغییرِ ۲۰۲۶-۱۱-۱۱ ۰۸:۱۱:۰۰ UTC') && textOf(listH).includes('تغییری که جایش را گرفت: یاد دادن فیدر · api-feeder-teach') && F.histBeforeFa('2026-11-11T08:11:00Z') === 'پیش از تغییرِ ۲۰۲۶-۱۱-۱۱ ۰۸:۱۱:۰۰ UTC' && F.histBeforeFa('x') === 'پیش از تغییرِ نامعلوم');
const diffH = F.histDiffHtml(Object.assign({}, DIFF), {});
report('A51 the difference\'s title says the same: the file before the change at that time, against the file now', textOf(diffH).includes('فایل پیش از تغییرِ ۲۰۲۶-۱۱-۱۱ ۰۸:۰۱:۰۰ UTC در برابر فایل فعلی') && textOf(diffH).includes('تغییری که جایش را گرفت:'));
const listU = F.histVersionsHtml({ file_kind: 'feeders', versions: [VERX(1, { read: false, summary: { readable: false, skipped: true } }), VERX(2, { read: false, bytes: 600000, summary: { readable: false, skipped: true } }), VERX(3)], count: 3, truncated: false, unread: 2, limits: { read_max_bytes: 524288 } }, '');
report('A52 a version that was not read is «شمرده نشد» (never «خوانده نشد» as if its JSON were bad), says why (its turn did not come / it is too large to read value by value), and the list says how many were not counted and that a reload counts more',
  (textOf(listU).match(/شمرده نشد/g) || []).length >= 3 && textOf(listU).includes('در این بار نوبتش نرسید') && textOf(listU).includes('فایل بزرگ است و مقدار به مقدار خوانده نمی‌شود') && textOf(listU).includes('۲ نسخه شمرده نشد') && !textOf(listU).includes('خوانده نشد (متن JSON')
  && sf('feeders', { readable: false, skipped: true }) === 'شمرده نشد' && !BAD_WORDS.test(listU));
report('A53 the file now too large to be read: its size and time are given and «not counted» is said; never «JSON is not valid»',
  F.histCurrentFa('feeders', { exists: true, bytes: 700000, modified: '2026-11-11T09:00:00.0000000Z', readable: false, skipped: true, why: 'the file is larger than history reads value by value', summary: { readable: false, skipped: true } }).includes('شمرده و مقایسه نمی‌شود')
  && !F.histCurrentFa('feeders', { exists: true, bytes: 700000, modified: '2026-11-11T09:00:00.0000000Z', readable: false, skipped: true, summary: { readable: false, skipped: true } }).includes('متن JSON درست نیست'));
const diffBig = F.histDiffHtml(Object.assign({}, DIFF, { validated: false, too_large: true, compared: false, changes: [], total_changes: 0, warnings: [] }), {});
const askBig = F.histConfirmText('feeders.json', Object.assign({}, DIFF, { validated: false, too_large: true, compared: false, changes: [], total_changes: 0, warnings: [] }), {});
report('A54 a version too large to be checked here says so: not validated (the server validates it at the restore), not compared, and no «what would be lost» is claimed',
  textOf(diffBig).includes('پیش از برگرداندن اینجا بررسی نشد') && textOf(diffBig).includes('هشدار «چه چیز از دست می‌رود» هم حساب نشده است') && askBig.includes('پیش از این پرسش بررسی نشد') && askBig.includes('اینکه چه چیز آموزش‌داده‌شده یا اندازه‌گیری‌شده‌ای از دست می‌رود را نمی‌شود نشان داد'));
const diffSeed = F.histDiffHtml(Object.assign({}, DIFF, { can_restore: false, restore_code: 'history_restore_measured_to_seed', restore_problem: 'Restore refused: nozzle 3 holds a measured offset' }), {});
const diffInv = F.histDiffHtml(Object.assign({}, DIFF, { can_restore: false, restore_code: 'history_version_invalid', restore_problem: 'bad' }), {});
report('A55 a version the factory-seed rule refuses says that (P1: the same rule «ذخیرهٔ کالیبراسیون» has), what clears it and that the file is the only way back; an invalid version keeps its own sentence; both disable the button',
  textOf(diffSeed).includes('دقیقاً به عدد کارخانه برمی‌گرداند') && textOf(diffSeed).includes('«ذخیرهٔ کالیبراسیون» هم همین را رد می‌کند') && textOf(diffSeed).includes('فایل را دستی ویرایش کنید') && textOf(diffSeed).includes('nozzle 3 holds a measured offset') && !textOf(diffSeed).includes('به‌عنوان فایل ذخیره‌شده پذیرفته نمی‌شود')
  && textOf(diffInv).includes('به‌عنوان فایل ذخیره‌شده پذیرفته نمی‌شود') && /id="histRestoreBtn"[^>]*disabled/.test(diffSeed) && /id="histRestoreBtn"[^>]*disabled/.test(diffInv));
// every warning kind the server can raise has its own Persian sentence (the kinds are read from the server's text)
const wSrc = serverText.slice(serverText.indexOf('function Get-HistoryWarnings'), serverText.indexOf('# GET /api/history/diff?file='));
const warnKinds = uniq([...wSrc.matchAll(/kind = "([a-z_]+)"/g)].map(m => m[1])).sort();
const WSAMPLE = {
  taught_lost: { feeder: 4 }, taught_moved: { feeder: 1 }, measured_lost: { nozzle: 3, becomes: 'factory', xy_reference: false }, measured_moved: { nozzle: 3, xy_reference: false }, offset_replaced: { nozzle: 5, becomes: 'other' },
  board_points_lost: { lost: 2, now: 4, version: 2 }, reject_lost: {}, reject_moved: {}, tips_lost: { nozzles: [2, 3] }, tips_moved: { nozzles: [4] }, z_timing_lost: { becomes: 'assumed' }, z_timing_moved: {},
  origin_lost: {}, origin_moved: {}, fiducials_lost: { now: 4, version: 2 },
};
const wTexts = warnKinds.map(k => F.histWarnFa(Object.assign({ kind: k }, WSAMPLE[k] || {})));
report('A56 every warning kind the server can raise (' + warnKinds.join(', ') + ') has its own Persian sentence, none is «unknown», none says undefined or NaN, and no two are the same (finding 6: cycle.json and job.json losses are warned, not only listed)',
  warnKinds.length === 15 && warnKinds.every(k => k in WSAMPLE) && wTexts.every(t => PERSIAN.test(t) && !t.startsWith('هشدار ناشناخته') && !BAD_WORDS.test(t)) && uniq(wTexts).length === wTexts.length, warnKinds.filter(k => !(k in WSAMPLE)).join(',') + ' / ' + wTexts.filter(t => t.startsWith('هشدار ناشناخته')).join(' | '));
report('A56b the kinds and their fields in a sentence: a measured offset replaced by another measurement is NOT said to be lost to the factory; the points lost are counted against the points now; the tips are listed; the Z timing says what it becomes',
  F.histWarnFa({ kind: 'measured_moved', nozzle: 3, xy_reference: false }).includes('اندازه‌گیری دیگرِ این نسخه عوض می‌شود') && !F.histWarnFa({ kind: 'measured_moved', nozzle: 3 }).includes('عدد کارخانه')
  && F.histWarnFa({ kind: 'board_points_lost', lost: 2, now: 4, version: 2 }).includes('۲ نقطه از ۴ نقطهٔ ثبت‌شدهٔ فعلی') && F.histWarnFa({ kind: 'tips_lost', nozzles: [2, 3] }).includes('نازل ۲، ۳')
  && F.histWarnFa({ kind: 'z_timing_lost', becomes: 'assumed' }).includes('فرضی، اندازه‌گیری نشده (assumed)') && F.histWarnFa({ kind: 'z_timing_lost', becomes: '' }).includes('بدون زمان‌بندی Z در آن نسخه')
  && F.histWarnFa({ kind: 'offset_replaced', nozzle: 5, becomes: 'missing' }).includes('بدون ردیف') && !BAD_WORDS.test(F.histWarnFa({ kind: 'tips_lost' })) && !BAD_WORDS.test(F.histWarnFa({ kind: 'board_points_lost' })));
report('A57 nozzle 1 is the X/Y REFERENCE (S1): its warning never says its measured OFFSET is lost (the offset is 0, 0 by definition: only the focus was measured); any other nozzle\'s still does',
  !F.histWarnFa({ kind: 'measured_lost', nozzle: 1, becomes: 'factory', xy_reference: true }).includes('آفست اندازه‌گیری‌شدهٔ فعلی از فایل می‌رود') && F.histWarnFa({ kind: 'measured_lost', nozzle: 1, becomes: 'factory', xy_reference: true }).includes('مرجع X/Y؛ آفستش طبق تعریف صفر است')
  && F.histWarnFa({ kind: 'measured_lost', nozzle: 1, becomes: 'factory', xy_reference: true }).includes('فوکوس') && F.histWarnFa({ kind: 'measured_moved', nozzle: 1, xy_reference: true }).includes('مرجع X/Y')
  && F.histWarnFa({ kind: 'measured_lost', nozzle: 3, becomes: 'factory', xy_reference: false }).includes('آفست اندازه‌گیری‌شدهٔ فعلی از فایل می‌رود'));
report('A58 the calibration summary counts nozzle 1 as «نازل مرجع X/Y» when the server does (S1), never as «کارخانه»',
  sf('calibration', { readable: true, nozzles: 8, measured: 2, factory: 5, reference: 1, other: 0 }) === '۸ نازل: ۲ اندازه‌گیری‌شده، ۵ کارخانه، ۱ نازل مرجع X/Y (آفستش طبق تعریف صفر است)' && !sf('calibration', { readable: true, nozzles: 8, measured: 2, factory: 6, reference: 0, other: 0 }).includes('مرجع'));
// the words of a source field and the fields themselves (finding 20)
const rowSrc = F.histChangeRow({ group: 'feeders', id: '5', field: 'xy_source', kind: 'changed', current: 'assumed', version: 'taught_topcam' });
const rowOff = F.histChangeRow({ group: 'nozzles', id: '3', field: 'offset_source', kind: 'changed', current: 'factory file nozzle 3', version: 'bottom camera measurement' });
const rowNest = F.histChangeRow({ group: 'board', id: '', field: 'points[2].x_mm', kind: 'changed', current: 10, version: 11 });
const rowVal = F.histChangeRow({ group: 'components', id: 'R1', field: 'val', kind: 'changed', current: 'assumed', version: 'x' });
report('A59 a provenance field is named in Persian and its value is the Persian words WITH the raw word («آموزش‌داده‌شده با دوربین بالا (taught_topcam)»), a prediction is never turned into a taught word; a text that is not a known word is shown as it is; a field that is not a source is never translated; a nested field is named by its last part',
  rowSrc.fieldFa === 'منبع X و Y' && rowSrc.cur === 'فرضی، اندازه‌گیری نشده (assumed)' && rowSrc.ver === 'آموزش‌داده‌شده با دوربین بالا (taught_topcam)' && rowOff.fieldFa === 'منبع آفست' && rowOff.cur === 'factory file nozzle 3' && rowOff.ver === 'bottom camera measurement'
  && rowVal.cur === 'assumed' && rowNest.fieldFa === 'X (mm)' && rowNest.field === 'points[2].x_mm' && F.HIST_SRC_FA.assumed.includes('اندازه‌گیری نشده') && F.HIST_SRC_FA.nominal.includes('اندازه‌گیری نشده') && !/آموزش|اندازه‌گیری‌شده/.test(F.HIST_SRC_FA.assumed + F.HIST_SRC_FA.nominal + F.HIST_SRC_FA.legacy));
report('A59b the sections that have no field (a single value in cycle.json) have a Persian name too, and a name on Object.prototype is not one',
  F.HIST_SECTION_FA.hover_mm === 'ارتفاع شناور' && F.HIST_SECTION_FA.head_reset_keeps_held.includes('ریست هد') && F.HIST_SECTION_FA.first_run_done.includes('اجرای اول') && F.histChangeRow({ group: 'constructor', id: '', field: 'toString', kind: 'changed', current: 1, version: 2 }).fieldFa === '' && F.histChangeRow({ group: 'hover_mm', id: '', field: 'mm', kind: 'changed', current: 5, version: 6 }).who === 'ارتفاع شناور');
// the boundaries (finding 14)
const mkDiffN = (n, total) => Object.assign({}, DIFF, { total_changes: total === undefined ? n : total, changes: Array.from({ length: n }, (_, i) => CH('feeders', String(i + 1), 'x_mm', 'changed', i, i + 1)), warnings: [] });
const ask8 = F.histConfirmText('feeders.json', mkDiffN(8), {}), ask9 = F.histConfirmText('feeders.json', mkDiffN(9), {}), ask8of20 = F.histConfirmText('feeders.json', mkDiffN(8, 20), {});
report('A60 the question\'s limit is exact: 8 changes are all named and nothing is «and more»; 9 name 8 and say «1 more»; 8 shown of 20 say 12 more (HIST_ASK_MAX = 8)',
  (ask8.match(/^• /gm) || []).length === 8 && !ask8.includes('تغییر دیگر') && (ask9.match(/^• /gm) || []).length === 8 && ask9.includes('… و ۱ تغییر دیگر') && ask8of20.includes('… و ۱۲ تغییر دیگر'));
const askW = n => F.histConfirmText('feeders.json', Object.assign({}, DIFF, { warnings: Array.from({ length: n }, (_, i) => ({ kind: 'taught_lost', feeder: i + 1 })) }), {});
report('A60b the same for the warnings: 8 are all named, 9 say «1 more»', (askW(8).match(/^⚠ فیدر/gm) || []).length === 8 && !askW(8).includes('هشدار دیگر') && askW(9).includes('⚠ … و ۱ هشدار دیگر'));
const v80 = 'ا'.repeat(80), v81 = 'ا'.repeat(81);
report('A61 a value of exactly 80 characters is shown whole; 81 are cut to 77 and «…»', F.histValFa(v80) === v80 && F.histValFa(v81) === 'ا'.repeat(77) + '…' && F.histValFa(v81).length === 78);
report('A62 the named job on the page is matched by its name ignoring case (the server folds case: a name taken in another case is the same job), and only then', F.histConfirmText('jobs/Board', DIFF, { slot: 'board', count: 5 }).includes('از همین کار نام‌دار آمده') && !F.histConfirmText('jobs/Board', DIFF, { slot: 'boards', count: 5 }).includes('از همین کار نام‌دار آمده') && !F.histConfirmText('jobs/Board', DIFF, { slot: '', count: 5 }).includes('از همین کار نام‌دار آمده'));

// ---- the export
const mkPart = (k, bytes) => {
  const b = Buffer.from(bytes);
  const bom = b.length >= 3 && b[0] === 0xEF && b[1] === 0xBB && b[2] === 0xBF;
  let txt = null;
  try { txt = new TextDecoder('utf-8', { fatal: true }).decode(b.subarray(bom ? 3 : 0)); } catch (e) { txt = null; }
  return { meta: { exists: true, bytes: b.length, sha256: sha(b), bom: bom && txt !== null, encoding: txt !== null ? 'utf-8' : 'base64', versions: 2, newest_version: '20261111T080000000Z-x' }, part: { file: k, exists: true, encoding: txt !== null ? 'utf-8' : 'base64', bom: bom && txt !== null, text: txt, base64: txt === null ? b.toString('base64') : null } };
};
const ABSENT = { meta: { exists: false, bytes: 0, sha256: '', bom: false, encoding: '', versions: 0, newest_version: '' }, part: { file: 'x', exists: false, encoding: '', bom: false, text: null, base64: null } };
function mkExport(map, when) {
  const files = {}, parts = {};
  for (const k of F.HIST_FIXED) {
    const x = map[k] === undefined ? ABSENT : mkPart(k, map[k]);
    files[k] = x.meta; parts[k] = Object.assign({}, x.part, { file: k });
  }
  return { ok: true, kind: 'history_export', header: { format: 'smt-position-files', format_version: 1, generated_at_utc: when || '2026-11-11T08:15:30.1230000Z', machine_frame: { id: 'frame-test-1', source: 'home_switch', stable: true }, files, note: 'n' }, parts };
}
const EXP_FILES = {
  'feeders.json': Buffer.from(J({ version: 1, feeders: { 1: { x_mm: 106.5, y_mm: 50.25 } } }, null, 2) + '\n'),
  'cycle.json': Buffer.concat([Buffer.from([0xEF, 0xBB, 0xBF]), Buffer.from(J({ version: 1, note: 'برد ۱' }))]),   // with a byte-order mark and Persian text
  'nozzle-calibration.json': Buffer.from([0x7B, 0x80, 0xFF, 0x7D]),                                                 // not UTF-8: base64
  // job.json absent
};
const EXP = mkExport(EXP_FILES);
const verifyOk = await F.histExportVerify(EXP, webcrypto.subtle);
report('A31 the export\'s name is the time the server generated it, in UTC; without a time it says so', F.histExportName(EXP) === 'smt-position-files-20261111T081530Z.json' && F.histExportName({}) === 'smt-position-files-unknown-time.json' && F.histExportName(null) === 'smt-position-files-unknown-time.json');
const bundleText = F.histExportText(EXP);
const bundle = JSON.parse(bundleText);
report('A32 the bundle\'s text is the server\'s header and parts and nothing else, indented, one newline at the end; read back it is the same', bundleText.endsWith('}\n') && !bundleText.startsWith('﻿') && J(Object.keys(bundle)) === J(['header', 'parts']) && J(bundle.header) === J(EXP.header) && J(bundle.parts) === J(EXP.parts) && bundleText === JSON.stringify({ header: EXP.header, parts: EXP.parts }, null, 2) + '\n');
report('A33 the shape is checked: a good one is \'\', and a missing header, a wrong format, a missing file or a header that disagrees with the part about whether a file exists are each said',
  F.histExportShape(EXP) === '' && F.histExportShape(null) !== '' && F.histExportShape({ header: {}, parts: {} }) !== '' && F.histExportShape(Object.assign({}, EXP, { header: Object.assign({}, EXP.header, { format: 'x' }) })) !== ''
  && F.histExportShape(Object.assign({}, EXP, { header: Object.assign({}, EXP.header, { format_version: 2 }) })) !== '' && F.histExportShape(Object.assign({}, EXP, { parts: Object.assign({}, EXP.parts, { 'job.json': undefined }) })) !== ''
  && F.histExportShape(Object.assign({}, EXP, { parts: Object.assign({}, EXP.parts, { 'feeders.json': Object.assign({}, EXP.parts['feeders.json'], { exists: false }) }) })) !== '' && !BAD_WORDS.test(F.histExportShape({ header: {}, parts: {} })));
const bytesBack = Object.fromEntries(F.HIST_FIXED.map(k => [k, F.histPartBytes(EXP.parts[k])]));
report('A34 the bytes of each part are the file\'s bytes exactly: a byte-order mark put back, Persian text as UTF-8, a file that was not UTF-8 from its base64, an absent file nothing',
  F.HIST_FIXED.every(k => EXP_FILES[k] === undefined ? bytesBack[k] === null : Buffer.compare(Buffer.from(bytesBack[k]), EXP_FILES[k]) === 0) && Buffer.from(bytesBack['cycle.json'])[0] === 0xEF && EXP.parts['cycle.json'].bom === true && EXP.parts['nozzle-calibration.json'].encoding === 'base64');
report('A35 and the hash of each is the one in the header: the check passes on a good bundle', verifyOk === '' && F.HIST_FIXED.every(k => EXP_FILES[k] === undefined || sha(Buffer.from(bytesBack[k])) === EXP.header.files[k].sha256));
const tamper = f => { const e = clone(EXP); f(e); return e; };
const badText = await F.histExportVerify(tamper(e => { e.parts['feeders.json'].text += ' '; }), webcrypto.subtle);
const badSize = await F.histExportVerify(tamper(e => { e.header.files['feeders.json'].bytes += 1; }), webcrypto.subtle);
const badHash = await F.histExportVerify(tamper(e => { e.header.files['cycle.json'].sha256 = '0'.repeat(64); }), webcrypto.subtle);
const badBom = await F.histExportVerify(tamper(e => { e.parts['cycle.json'].bom = false; }), webcrypto.subtle);
const badB64 = await F.histExportVerify(tamper(e => { e.parts['nozzle-calibration.json'].base64 = Buffer.from([0x7B, 0x81, 0xFF, 0x7D]).toString('base64'); }), webcrypto.subtle);
report('A36 a bundle that does not match its header is refused, naming the part: a changed text, a changed size, a changed hash, a lost byte-order mark, a changed base64',
  badText.includes('feeders.json') && badSize.includes('feeders.json') && badHash.includes('cycle.json') && badBom.includes('cycle.json') && badB64.includes('nozzle-calibration.json') && [badText, badSize, badHash, badBom, badB64].every(t => PERSIAN.test(t) && !BAD_WORDS.test(t)));

// ============================== B. the block and the markup as text ==============================
const noC = noComments(histBlock);
const apiStrings = uniq([...noC.matchAll(/'(\/api\/[^']*)'/g)].map(m => m[1])).sort();
report('B1 the block names exactly the five history routes and no other route of the server: ' + apiStrings.join(', '),
  J(apiStrings) === J(['/api/history/diff', '/api/history/export', '/api/history/files', '/api/history/list', '/api/history/restore'].sort()));
report('B2 there is one POST in the block, and it is the restore; every other request is a GET', (noC.match(/method:\s*'POST'/g) || []).length === 1 && /HIST_ROUTES\.restore\}\?[^`]*`, \{ method: 'POST' \}/.test(noC) && !/method:\s*'(PUT|DELETE|PATCH)'/.test(noC));
const hc = (noC.match(/async function histCall\([\s\S]*?\n\}/) || [''])[0];
report('B3 every request of the block goes through histCall, which uses serverFetch with stop = true (a STOP or a Disarm pressed meanwhile does not abort a restore half-way), and fetch is never called directly',
  /serverFetch\(path, opts \|\| \{\}, jsonOr\(\(\) => null\), true\)/.test(hc) && !/\bfetch\(/.test(noC) && (noC.match(/serverFetch\(/g) || []).length === 1 && (noC.match(/histCall\(/g) || []).length >= 7);
report('B4 the block keeps nothing in browser storage, starts no timer and calls no motion helper, no datagram and no teach', !/localStorage|sessionStorage|indexedDB|document\.cookie|setInterval|setTimeout|XMLHttpRequest|WebSocket|sendBeacon/.test(noC) && !/\b(moveCameraTo|gotoBoardOrigin|jog|api|moveTo|prdStartRun|tipGo|doReset|armMachine|disarm|jobTeachFrame|jobUseGate|saveJob|loadJob)\(/.test(noC));
const blockNames = [...histBlock.matchAll(/^(?:async\s+)?function\s+([A-Za-z_$][\w$]*)|^(?:const|let)\s+([A-Za-z_$][\w$]*)/gm)].map(m => m[1] || m[2]);
report('B5 the block defines its names with the prefix hist/HIST and nothing else, and no name of the page is declared twice', blockNames.length > 40 && blockNames.every(n => /^(hist|HIST)/.test(n)) && uniq([...code.matchAll(/^(?:async\s+)?function\s+([A-Za-z_$][\w$]*)/gm)].map(m => m[1]).filter((x, i, a) => a.indexOf(x) !== i)).length === 0, blockNames.filter(n => !/^(hist|HIST)/.test(n)).join(', '));
const ids = ['histCard', 'histExportBtn', 'histFile', 'histCurrent', 'histVersions', 'histDiff', 'histMsg'];
report('B6 every id the block draws into is in the page\'s markup exactly once: ' + ids.join(', '), ids.every(i => (html.match(new RegExp(`\\sid="${i}"`, 'g')) || []).length === 1 && (i === 'histCard' || histBlock.includes(`'${i}'`))));
const topNames = [...code.matchAll(/^(?:async\s+)?function\s+([A-Za-z_$][\w$]*)/gm)].map(m => m[1]);
const topVars = [...code.matchAll(/^(?:const|let|var)\s+([A-Za-z_$][\w$]*)/gm)].map(m => m[1]);
report('B7 no id of the card has the name of a global function or variable of the script (an element with an id would shadow it)', ids.every(i => !topNames.includes(i) && !topVars.includes(i)));
const settingsView = html.slice(html.indexOf('id="jView-settings"'), html.indexOf('id="jView-photos"'));
const cardMarkup = settingsView.slice(settingsView.indexOf('id="histCard"'));
report('B8 the card is in the settings view of the records tab, titled «تاریخچهٔ نسخه‌ها», with the file picker, the export button and no data-motion', settingsView.includes('id="histCard"') && cardMarkup.includes('<h2>🕘 تاریخچهٔ نسخه‌ها</h2>') && /<select id="histFile" class="fi" onchange="histFileChanged\(\)">/.test(cardMarkup) && !/data-motion/.test(cardMarkup));
report('B9 the card\'s own buttons call the block: reload, export, the file picker; the restore and the compare buttons are drawn by the block',
  /onclick="histReload\(\)"/.test(cardMarkup) && /onclick="histExport\(\)"/.test(cardMarkup) && /onclick="histRestore\(\)"/.test(histBlock) && /onclick="histPick\(\$\{i\}\)"/.test(histBlock) && ['histReload', 'histExport', 'histFileChanged', 'histRestore', 'histPick'].every(n => new RegExp(`function ${n}\\(`).test(histBlock)));
report('B10 the four files are listed in the markup as they are in the block, in the same order (the picker works before the server has answered)',
  F.HIST_FIXED.every((k, i) => cardMarkup.indexOf(`<option value="${k}">`) > 0 && (i === 0 || cardMarkup.indexOf(`<option value="${k}">`) > cardMarkup.indexOf(`<option value="${F.HIST_FIXED[i - 1]}">`))));
const cardText = textOf(cardMarkup.slice(0, cardMarkup.indexOf('</div>\n    </div>')));
report('B11 the card says what history cannot do (it cannot say a number was right; TAUGHT, MEASURED and FACTORY are kept alike; a restore re-measures nothing), that it moves nothing and is no safety function, and that import is not built',
  cardText.includes('نمی‌تواند بگوید یک عدد درست بود') && cardText.includes('آموزش‌داده‌شده') && cardText.includes('اندازه‌گیری‌شده') && cardText.includes('عدد کارخانه') && cardText.includes('چیزی را دوباره اندازه نمی‌گیرد') && cardText.includes('ماشین را حرکت نمی‌دهد') && cardText.includes('عملکرد ایمنی نیست') && cardText.includes('وارد کردن (import) ساخته نشده است'));
report('B12 the card says what is kept and what happens when a copy cannot be made (100 newest, the newest and the oldest of each day for 60 days, before-restore and before-delete copies never pruned, the only copy never pruned; the write is refused) and claims no way for an operator to give a version a reason (no route does)',
  cardText.includes('۱۰۰ نسخهٔ آخر') && cardText.includes('۶۰ روز') && cardText.includes('تنها نسخه هرگز پاک نمی‌شود') && cardText.includes('نوشتن انجام نمی‌شود') &&
  cardText.includes('آخرین و اولین نسخهٔ هر یک از ۶۰ روز آخر') && cardText.includes('پیش از برگرداندن') && cardText.includes('پیش از حذف یک کار') && cardText.includes('هرگز پاک نمی‌شوند') &&
  !cardText.includes('کسی نوشته'));
report('B12b the card says what happens when one of the files is GONE and a copy is left here: the server writes no default over it and «برگرداندن» is the way back',
  cardText.includes('ناپدید شود') && cardText.includes('مقدار پیش‌فرض به جایش نمی‌نویسد') && cardText.includes('«برگرداندن» همین کارت راه برگشت است'));
const viewShown = (code.match(/function journalViewShown\(\) \{[\s\S]*?\n\}/) || [''])[0];
report('B13 the settings view calls the card when it comes into sight, guarded and in a try, before the journal\'s own load (a failure of one never reaches the other)', /jState\.view === 'settings'\) \{\s*\n[^\n]*\n\s*try \{ if \(typeof histShown === 'function'\) histShown\(\); \} catch \(e\) \{\}\s*\n\s*journalLoadSettings\(\);/.test(viewShown));
const tableText = name => { const i = html.indexOf('const ' + name + ' = {'); const j = html.indexOf('\n};', i); return i < 0 || j < 0 ? '' : html.slice(i, j); };
const refusal = Object.fromEntries([...tableText('REFUSAL_CODE_FA').matchAll(/^  (history_[a-z0-9_]+): '(.*)',$/gm)].map(m => [m[1], m[2]]));
const serverCodes = uniq([...serverText.matchAll(/\bcode\s*=\s*"(history_[a-z0-9_]+)"/g), ...serverText.matchAll(/Send-Refusal\s+\(.*\)\s+"(history_[a-z0-9_]+)"/g)].map(m => m[1]).filter(c => !/^history_(diff|export|files|list|restore)\b/.test(c) || c === 'history_restore_motion' || c === 'history_restore_run_active' || c === 'history_restore_unreadable' || c === 'history_restore_write_failed')).sort();
report('B14 the server\'s history codes are read from its text and the page has a Persian sentence for each, and for none the server does not use: ' + serverCodes.join(', '),
  serverCodes.length === 14 && serverCodes.every(c => PERSIAN.test(refusal[c] || '')) && Object.keys(refusal).every(c => serverCodes.includes(c)), serverCodes.filter(c => !refusal[c]).join(', ') + ' / ' + Object.keys(refusal).filter(c => !serverCodes.includes(c)).join(', '));
report('B15 no history refusal says undefined, and each says what was refused or left as it was, and what clears it', Object.values(refusal).every(t => !BAD_WORDS.test(t) && t.length > 90) && ['history_copy_failed', 'history_stale', 'history_restore_run_active', 'history_restore_motion', 'history_live_unreadable', 'history_restore_unreadable', 'history_restore_write_failed', 'history_version_invalid'].every(c => /رفع:/.test(refusal[c])));
report('B16 the refusals that stop a write say the file was left as it was or nothing was written', ['history_copy_failed', 'history_restore_write_failed', 'history_version_invalid', 'history_stale', 'history_live_unreadable'].every(c => /همان‌طور که بود ماند|چیزی نوشته نشد|چیزی برنگردانده شد|برنگردانده شد/.test(refusal[c])));
report('B17 the restore\'s two refusals about the machine name the run (running, pausing, paused), say a pause frees nothing, and what to do: the button\'s own name «پایان این اجرا» (not the route name Abandon), STOP', /در حال اجرا، در حال مکث‌شدن یا مکث‌شده/.test(refusal.history_restore_run_active) && /مکث همه‌چیز را آزاد نمی‌کند/.test(refusal.history_restore_run_active) && /پایان این اجرا/.test(refusal.history_restore_run_active) && !/Abandon/.test(refusal.history_restore_run_active) && /ARM/.test(refusal.history_restore_motion) && /STOP/.test(refusal.history_restore_motion));
const tr = (code.match(/function translateRefusal\(msg, code(?:, extra)?\) \{[\s\S]*?\n\}/) || [''])[0];   // H1 (2026-11-12): the third argument is the answer, for the half of a position that is missing
report('B18 translateRefusal finds a failed history copy wherever a route wrapped it (the cycle routes under feeders_write / cycle_write, the calibration routes after «Calibration not saved: »), BEFORE it reads the code',
  /\/History copy failed\/\.test\(msg\)/.test(tr) && tr.indexOf('History copy failed') < tr.indexOf('REFUSAL_CODE_FA, code') && /feeders_write:/.test(html) && /cycle_write:/.test(html));
report('B19 the job block no longer says the history is still to come, and the delete question says where the deleted job can be restored from',
  !html.includes('History comes with P3') && !html.includes('دکمهٔ برگرداندن هنوز نیست') && html.includes('کارت «تاریخچهٔ نسخه‌ها»، فایل «کار نام‌دار «${name}»» را انتخاب کنید'));
report('B20 the standing residuals are restated in the block (single-channel E-stop that needs a person, the only stop known to reach all three controllers, EDM, guard interlock, travel limit, racking, vendor boards, 106r) and it says it is no safety function',
  ['single-channel and needs a person', 'only stop known to reach all three', 'no external device monitoring (EDM)', 'no guard interlock', 'travel limit', 'racking (Y1 against', 'acknowledge nothing', '106r', 'Not a safety function'].every(s => histBlock.includes(s)));
// B24: the reasons the server can write into a copy's name (finding 11), read from its text: a route that calls a writer of a file whose history is kept names the copy after the route, and four
// reasons are given explicitly. The PowerShell test derives the same set from the syntax tree; this one reads the text line by line, so the page is tied to the server from both sides.
const srvLines = serverText.split('\n');
const loopAt = srvLines.findIndex(l => /\$urlPath -eq "\/api\//.test(l));
const writerCalls = ['Write-CalibFile', 'Invoke-FeederTeach', 'Invoke-FeederDepth', 'Invoke-FeederSet', 'Invoke-CycleSet', 'Invoke-BoardTouch', 'Invoke-BoardClear', 'Invoke-TipSet', 'Invoke-PackageSet', 'Invoke-RejectSetHere', 'Invoke-RejectDropDepth', 'Invoke-ZTimingSet', 'Save-JobWorking', 'Save-JobNamed', 'Open-JobNamed'];
const routeToReason = r => r.toLowerCase().replace(/[^a-z0-9_.\-]+/g, '-').replace(/-{2,}/g, '-').replace(/^[-.]+|[-.]+$/g, '');
const derivedReasons = new Set(['api-job-save-auto', 'deleted']);
const routeLines = [];
for (let i = Math.max(loopAt, 0); i < srvLines.length; i++) {
  const ln = srvLines[i];
  if (/^\s*#/.test(ln) || !writerCalls.some(n => new RegExp('(^|[^A-Za-z-])' + n + '(?![A-Za-z-])').test(ln))) continue;
  let j = i;
  while (j >= loopAt && !/\$urlPath -eq "(\/[A-Za-z0-9\/_-]+)"/.test(srvLines[j])) j--;
  const route = j >= loopAt ? /\$urlPath -eq "(\/[A-Za-z0-9\/_-]+)"/.exec(srvLines[j])[1] : '';
  if (route !== '' && route !== '/api/history/restore') { derivedReasons.add(routeToReason(route)); routeLines.push(route); }
}
const cycleText = readFileSync(join(here, '..', 'cycle.ps1'), 'utf8');
for (const [re, r] of [[/"api-job-save-auto"/, 'api-job-save-auto'], [/Add-HistoryCopy \$path "deleted"/, 'deleted']]) if (!re.test(serverText)) derivedReasons.delete(r);
if (/Save-CycleFile \$cycleFile \$cs\.data "run-first-done"/.test(cycleText)) derivedReasons.add('run-first-done');
const reasonList = [...derivedReasons].sort();
report('B24 every reason the server can write into a copy\'s name has a Persian name in HIST_REASON_FA, and the page names none the server cannot write (' + reasonList.length + ': ' + reasonList.join(', ') + ')',
  reasonList.length >= 22 && reasonList.includes('api-job-save-auto') && reasonList.includes('api-calibration-get') && reasonList.includes('run-first-done') && reasonList.every(r => F.histReasonFa(r) !== '' && PERSIAN.test(F.histReasonFa(r)))
  && Object.keys(F.HIST_REASON_FA).every(r => r === 'write' || reasonList.includes(r)), reasonList.filter(r => F.histReasonFa(r) === '').join(',') + ' / ' + Object.keys(F.HIST_REASON_FA).filter(r => r !== 'write' && !reasonList.includes(r)).join(','));
report('B25 the card says a row is the file BEFORE the change at its time, how to pick the file as it was at a given time, and that a paused run also holds the restore («پایان این اجرا»)',
  cardText.includes('پیش از') && cardText.includes('نه بعد از آن') && cardText.includes('اولین تغییرِ بعد از') && cardText.includes('مکث‌شدهٔ یک اجرای تولید رد می‌شود') && cardText.includes('پایان این اجرا'));
const histRestoreFn = (noC.match(/async function histRestore\(\) \{[\s\S]*?\n\}\n/) || [''])[0];
report('B21 the restore\'s order in the source: the job lock and the flush first, then the difference read now, then the question, then the POST with the revision it was shown, then the page and the cards are read again',
  [histRestoreFn.indexOf('JOB.op = true'), histRestoreFn.indexOf('jobAutosave(jobSnapshot())'), histRestoreFn.indexOf('HIST_ROUTES.diff'), histRestoreFn.indexOf('confirm(histConfirmText'), histRestoreFn.indexOf('HIST_ROUTES.restore'), histRestoreFn.indexOf('histApplyJob()'), histRestoreFn.indexOf('loadCalibrationData'), histRestoreFn.indexOf('fdhLoad(true)')].every((v, i, a) => v > 0 && (i === 0 || v > a[i - 1]))
  && /finally \{\s*\n\s*if \(isJob\) \{ JOB\.op = false;/.test(histRestoreFn) && /expect=\$\{encodeURIComponent\(expect\)\}/.test(histRestoreFn));
const exportFn = (noC.match(/async function histExport\(\) \{[\s\S]*?\n\}\n/) || [''])[0];
report('B22 the export checks the shape and the hashes BEFORE it hands anything to the browser, and uses the page\'s one download helper', exportFn.indexOf('histExportShape(d)') > 0 && exportFn.indexOf('histExportVerify(d, subtle)') > exportFn.indexOf('histExportShape(d)') && exportFn.indexOf('covDownload(') > exportFn.indexOf('histExportVerify(d, subtle)') && /function covDownload\(name, text, mime\)/.test(code));
report('B23 .gitignore keeps data-history out of the source and the server\'s history folder is the one the card talks about', (() => { try { return /^\/data-history\/\s*$/m.test(readFileSync(join(here, '..', '.gitignore'), 'utf8')); } catch (e) { return false; } })() && serverText.includes('"data-history"'));

// ============================== C. the block in the whole page ==============================
const syntax = (await import('node:child_process')).spawnSync(process.execPath, ['--check', '-'], { input: code, encoding: 'utf8' });
report('C: node --check on the whole inline script', syntax.status === 0, (syntax.stderr || '').trim().split('\n').slice(0, 3).join(' | '));
if (syntax.status !== 0) done();

function baseStatus() {
  return {
    armed: true, gantry_enabled: true, datum_set: true, moving: false, x: 100.5, y: 50.25, datum_id: 'sh-0123456789', datum_event_id: 'ev1', datum_stable: true, datum_source: 'switch_home',
    z_homed: true, z_unhomed: [], z_heights: {}, z_belief: { nozzles: [] }, r_steps: {}, rotations: {}, nozzle_count: 8,
    limits: { x_min_safe_mm: 20, x_max_safe_mm: 660, y_min_safe_mm: 20, y_max_safe_mm: 500 }, z_cfg: { z_pulses_per_mm: 100, nozzle_count: 8 }, motion_cfg: { level: 1 }, gantry_cfg: { cam_xx: null, bcam_xx: null }, last: '', valves: {}, lights: {}, server_started: 'boot-1',
  };
}
const escText = v => String(v).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;').replace(/'/g, '&#39;');

// ---- a small differ, as the server's: leaves by path; entity = group / id / field. Only what the fake server's answers need.
function leaves(node, path, out) {
  if (node === null || typeof node !== 'object') { out.set(path, node); return out; }
  if (Array.isArray(node)) {
    if (node.length === 0) { out.set(path, '[]'); return out; }
    const key = ['ref', 'id', 'name'].find(k => node.every(x => x && typeof x === 'object' && typeof x[k] === 'string' && x[k] !== '') && new Set(node.map(x => x[k])).size === node.length);
    node.forEach((x, i) => leaves(x, path + '[' + (key ? x[key] : i) + ']', out));
    return out;
  }
  const ks = Object.keys(node);
  if (!ks.length) { out.set(path, '{}'); return out; }
  for (const k of ks) leaves(node[k], path === '' ? k : path + '.' + k, out);
  return out;
}
function entity(path) {
  let m = /^(feeders|nozzles|tips|packages)\.([^.[\]]+)(?:\.(.*))?$/.exec(path);
  if (m) return { group: m[1], id: m[2], field: m[3] || '' };
  m = /^(components)\[([^\]]*)\](?:\.(.*))?$/.exec(path);
  if (m) return { group: m[1], id: m[2], field: m[3] || '' };
  m = /^([^.[]+)(?:\.|(?=\[))?(.*)$/.exec(path);
  return m ? { group: m[1], id: '', field: m[2] } : { group: '', id: '', field: path };
}
function hasChild(map, p) { for (const k of map.keys()) if (k.length > p.length && k.startsWith(p) && (k[p.length] === '.' || k[p.length] === '[')) return true; return false; }
function parseBuf(b) { try { return JSON.parse(Buffer.from(b).toString('utf8').replace(/^﻿/, '')); } catch (e) { return undefined; } }
function summ(kind, b) {
  const o = parseBuf(b);
  if (o === undefined || o === null || typeof o !== 'object') return { readable: false };
  if (kind === 'feeders') { const f = o.feeders || {}; const ks = Object.keys(f); return { readable: true, feeders: ks.length, taught: ks.filter(k => Number.isFinite(f[k].x_mm) && Number.isFinite(f[k].y_mm)).length, depth_set: ks.filter(k => Number.isFinite(f[k].pick_depth_mm)).length }; }
  if (kind === 'calibration') { const n = o.nozzles || {}; const ks = Object.keys(n); const m = ks.filter(k => n[k].calibrated === true).length; return { readable: true, nozzles: ks.length, measured: m, factory: ks.length - m, other: 0, frame: o.offset_frame, top_link: !!o.top_link }; }
  if (kind === 'cycle') return { readable: true, board_points: ((o.board || {}).points || []).length, tips: Object.keys(o.tips || {}).length, reject_taught: !!o.reject, z_timing_source: (o.z_timing || {}).source || '' };
  return { readable: true, parts: (o.components || []).length, origin: !!o.board_origin, fiducials: 0, name: o.name || '' };
}
const KIND = { 'feeders.json': 'feeders', 'cycle.json': 'cycle', 'nozzle-calibration.json': 'calibration', 'job.json': 'job' };
const kindOf = k => KIND[k] || 'named_job';

// ---- the fake server: four files, a named job, their versions, and what the PowerShell server answers, in the shapes it answers them.
function makeHist() {
  const S = { files: new Map(), vers: new Map(), calls: [], now: 0, restoreMode: '', exportMode: '', filesMode: '', listMode: '', diffMode: '', onRestore: null, jobsListHold: false };
  const refuse = (why, c, extra) => ({ body: Object.assign({ error: why, code: c, last: 'REFUSED: ' + why }, extra || {}) });
  S.put = (key, text) => { S.files.set(key, Buffer.isBuffer(text) ? text : Buffer.from(typeof text === 'string' ? text : J(text), 'utf8')); };
  S.addVer = (key, text, reason, at) => {
    const t = at || `2026-11-11T08:${String(10 + (S.vers.get(key) || []).length).padStart(2, '0')}:00.0000000Z`;
    const stamp = t.replace(/[-:]/g, '').replace(/T(\d{6})\.(\d{3})\d*Z$/, 'T$1$2Z');
    const v = { id: stamp + '-' + reason, stamp, at: t, reason, buf: Buffer.isBuffer(text) ? text : Buffer.from(typeof text === 'string' ? text : J(text), 'utf8') };
    S.vers.set(key, [v, ...(S.vers.get(key) || [])]);
    return v;
  };
  S.cur = key => S.files.get(key);
  const live = key => { const b = S.files.get(key); if (!b) return { exists: false, bytes: 0, sha256: '', modified: '', readable: false, why: '', summary: null }; const o = parseBuf(b); return { exists: true, bytes: b.length, sha256: sha(b), modified: '2026-11-11T09:00:00.0000000Z', readable: o !== undefined && o !== null && typeof o === 'object', why: '', summary: summ(kindOf(key), b) }; };
  const row = (key, v) => ({ id: v.id, stamp: v.stamp, at: v.at, reason: v.reason, bytes: v.buf.length, sha256: sha(v.buf), readable: parseBuf(v.buf) !== undefined, same_as_current: !!S.files.get(key) && sha(S.files.get(key)) === sha(v.buf), summary: summ(kindOf(key), v.buf) });
  const keys = () => { const ks = Object.keys(KIND); for (const k of S.vers.keys()) if (!ks.includes(k)) ks.push(k); return ks; };
  const diffOf = (key, v) => {
    const cur = S.files.get(key); const co = cur ? parseBuf(cur) : undefined; const vo = parseBuf(v.buf);
    const a = co && typeof co === 'object' ? leaves(co, '', new Map()) : new Map(); const b = leaves(vo, '', new Map());
    const changes = []; let total = 0;
    for (const p of [...a.keys(), ...[...b.keys()].filter(k => !a.has(k))]) {
      const inA = a.has(p), inB = b.has(p);
      let kind;
      if (inA && inB) { if (a.get(p) === b.get(p)) continue; kind = 'changed'; } else kind = inA ? 'removed' : 'added';
      if (kind !== 'changed') { const val = inA ? a.get(p) : b.get(p); if ((val === '{}' || val === '[]') && hasChild(inA ? b : a, p)) continue; }
      total++;
      changes.push(Object.assign({ path: p }, entity(p), { kind, current: inA ? a.get(p) : null, version: inB ? b.get(p) : null }));
    }
    const warnings = [];
    if (kindOf(key) === 'feeders' && co && vo) {
      for (const [n, rec] of Object.entries(co.feeders || {})) {
        if (!(Number.isFinite(rec.x_mm) && Number.isFinite(rec.y_mm))) continue;
        const vr = (vo.feeders || {})[n];
        if (!vr || !(Number.isFinite(vr.x_mm) && Number.isFinite(vr.y_mm))) warnings.push({ kind: 'taught_lost', feeder: Number(n) });
        else if (vr.x_mm !== rec.x_mm || vr.y_mm !== rec.y_mm) warnings.push({ kind: 'taught_moved', feeder: Number(n) });
      }
    }
    if (kindOf(key) === 'calibration' && co && vo) {
      for (const [n, rec] of Object.entries(co.nozzles || {})) { if (rec.calibrated !== true) continue; const vn = (vo.nozzles || {})[n]; if (!vn || vn.calibrated !== true) warnings.push({ kind: 'measured_lost', nozzle: Number(n), becomes: vn ? 'factory' : 'missing' }); }
    }
    return { ok: true, kind: 'history_diff', file: key, file_kind: kindOf(key), version: row(key, v), current: live(key), expect: cur ? sha(cur) : 'none', can_restore: vo !== undefined && vo !== null && typeof vo === 'object' && !S.invalid, restore_problem: S.invalid ? 'the file is not valid (test)' : '',
      identical: !!cur && sha(cur) === sha(v.buf), compared: true, too_large: false, total_changes: total, truncated: false, changes, warnings };
  };
  S.diffOf = diffOf;
  S.handle = r => {
    const q = r.query || {};
    S.calls.push({ method: r.method, path: r.path, query: q, body: r.body, jobOp: S.probe ? S.probe() : null });
    if (r.path === '/api/history/files') {
      if (S.filesMode === 'refuse') return refuse('Boom', 'run_busy');
      if (S.filesMode === 'garbage') return { body: { nope: 1 } };
      return { body: { ok: true, kind: 'history_files', files: keys().map(k => ({ key: k, kind: kindOf(k), named: !(k in KIND), versions: (S.vers.get(k) || []).length, newest: ((S.vers.get(k) || [])[0] || {}).id || '', current: k in KIND ? live(k) : { exists: S.files.has(k) } })), limits: {}, dir: 'data-history' } };
    }
    if (r.path === '/api/history/list') {
      if (S.listMode === 'refuse') return refuse('There is no such file', 'history_file_unknown', { file: q.file });
      if (S.listMode === 'hold' && q.file === S.holdFile) return { hold: true, body: S.listBody(q.file) };
      return { body: S.listBody(q.file) };
    }
    if (r.path === '/api/history/diff') {
      if (S.diffMode === 'refuse') return refuse('There is no version ' + q.version + ' of ' + q.file, 'history_version_not_found', { file: q.file });
      const v = (S.vers.get(q.file) || []).find(x => x.id === q.version);
      if (!v) return refuse('There is no version ' + q.version + ' of ' + q.file, 'history_version_not_found', { file: q.file, version: q.version });
      if (S.diffMode === 'hold' && q.version === S.holdVersion) return { hold: true, body: diffOf(q.file, v) };
      if (S.diffMode === 'garbage') return { garbage: true };
      return { body: S.diffMode === 'mutate' ? S.diffMutate(diffOf(q.file, v)) : diffOf(q.file, v) };
    }
    if (r.path === '/api/history/restore' && r.method === 'POST') {
      if (S.onRestore) S.onRestore(q);
      const v = (S.vers.get(q.file) || []).find(x => x.id === q.version);
      if (S.restoreMode) { const m = S.restoreMode; return refuse(S.restoreWhy || ('Refused: ' + m), m, { file: q.file, version: q.version }); }
      if (!v) return refuse('There is no version', 'history_version_not_found');
      const cur = S.files.get(q.file); const now = cur ? sha(cur) : 'none';
      if (q.expect !== now) return refuse('Restore refused: the file changed after the difference was shown', 'history_stale', { file: q.file, version: q.version });
      let snapshot = '';
      if (cur && sha(cur) !== sha(v.buf)) { snapshot = S.addVer(q.file, cur, 'before-restore-' + v.stamp.toLowerCase(), `2026-11-11T09:${String(30 + S.calls.length % 20).padStart(2, '0')}:00.0000000Z`).id; }
      const written = !(cur && sha(cur) === sha(v.buf));
      S.files.set(q.file, Buffer.from(v.buf));
      S.restored.push({ file: q.file, version: q.version });
      const okBody = { success: true, kind: 'history_restore', file: q.file, version: q.version, written, snapshot, sha256: sha(v.buf), previous_sha256: cur ? sha(cur) : '', bytes: v.buf.length };
      return { body: S.restoreMutate ? S.restoreMutate(okBody) : okBody };
    }
    if (r.path === '/api/history/export') {
      if (S.exportMode === 'refuse') return refuse('Boom', 'run_busy');
      const map = {}; for (const k of Object.keys(KIND)) if (S.files.has(k)) map[k] = S.files.get(k);
      const e = mkExport(map, '2026-11-11T08:15:30.1230000Z');
      if (S.exportMode === 'tamper') e.parts['feeders.json'].text = e.parts['feeders.json'].text.replace(/\d(?=\D*$)/, d => String((Number(d) + 1) % 10));   // one digit changed: the same size, another hash
      if (S.exportMode === 'tamper_size') e.parts['feeders.json'].text += ' ';                                                                                 // one byte more
      if (S.exportMode === 'shape') delete e.header.format;
      return { body: e };
    }
    // the job bar's own routes, over the same four files (what a boot and an autosave need)
    if (r.path === '/api/jobs/list') {
      const w = S.files.get('job.json');
      return { body: { kind: 'job_list', jobs: [...S.named.keys()].map(n => ({ name: n, bytes: 10, modified: '2026-11-11T08:15:30.0000000Z' })), count: S.named.size, truncated: false, last: null, working: w ? { exists: true, bytes: w.length, modified: '2026-11-11T08:15:30.0000000Z', rev: sha(w), problem: '' } : { exists: false, bytes: 0, modified: '', rev: '', problem: '' }, limits: {} } };
    }
    if (r.path === '/api/job/load') { const w = S.files.get('job.json'); if (!w) return { body: {} }; return { body: parseBuf(w), headers: { 'X-Job-Rev': sha(w) } }; }
    if (r.path === '/api/job/save' && r.method === 'POST') {
      if (S.saveMode === 'refuse') return refuse('A run is in progress', 'run_busy');
      const w = S.files.get('job.json'); const base = q.base || '';
      if (base !== '' && base !== 'none' && q.force !== '1' && (!w || sha(w) !== base)) return refuse('The working job on disk is not the one this page last read or wrote', 'job_changed_elsewhere', { current_rev: w ? sha(w) : '' });
      // the server's history copy before the replace
      if (w) S.addVer('job.json', w, 'api-job-save', `2026-11-11T09:${String(10 + S.calls.length % 20).padStart(2, '0')}:00.0000000Z`);
      S.files.set('job.json', Buffer.from(r.body, 'utf8'));
      return { body: { success: true, kind: 'job_save', rev: sha(r.body), bytes: Buffer.byteLength(r.body), modified: '2026-11-11T09:00:01.0000000Z', kept: '' } };
    }
    if (r.path === '/api/cycle/data') return { body: { file: 'cycle.json', cycle: {}, feeders: { feeders: {}, feeder_count: 80 }, board: {}, nozzle_count: 8 } };
    if (r.path === '/api/calibration/get') return { body: { nozzles: {}, offset_frame: 'nozzle_1' } };
    return null;
  };
  S.listBody = key => {
    const t = key in KIND || S.vers.has(key) ? key : null;
    if (!t) return { error: 'There is no history for ' + key, code: 'history_file_unknown' };
    const vs = S.vers.get(key) || [];
    return { ok: true, kind: 'history_list', file: key, file_kind: kindOf(key), current: live(key), versions: vs.map(v => row(key, v)), count: vs.length, truncated: false, limits: {} };
  };
  S.named = new Map();
  S.restored = [];
  return S;
}

async function bootPage(opts) {
  opts = opts || {};
  const server = opts.server || makeHist();
  const clock = { now: 9_000_000, timers: new Map(), nextId: 1 };
  const requests = [];
  const errors = [];
  const held = [];
  const confirms = [];
  const alerts = [];
  const downloads = [];
  const blobs = new Map();
  const answers = [];
  const answer = { value: true };
  const toasts = [];
  const listeners = { window: [], document: [] };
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
  document.addEventListener = (type, fn) => { listeners.document.push([type, fn]); };
  document.getElementById = id => {
    if (!byId.has(id)) byId.set(id, makeElement(`#${id}`));
    return byId.get(id);
  };
  document.querySelectorAll = () => [];
  document.createElement = tag => { const el = makeElement(`<${tag}>`); el.click = () => { downloads.push({ name: el.download, href: el.href }); }; return el; };
  const mkResponse = out => ({
    ok: out.httpOk !== false, status: out.httpOk === false ? 500 : 200,
    headers: { get: k => { const h = out.headers || {}; const key = Object.keys(h).find(x => x.toLowerCase() === String(k).toLowerCase()); return key === undefined ? null : h[key]; } },
    json: out.garbage ? async () => { throw new SyntaxError('Unexpected token < in JSON'); } : async () => clone(out.body),
    text: async () => J(out.body),
  });
  const deliver = (out, o) => new Promise((res, rej) => {
    const sig = o.signal;
    const abort = () => rej(new DOMException('The operation was aborted.', 'AbortError'));
    if (sig) { if (sig.aborted) return abort(); sig.addEventListener('abort', abort, { once: true }); }
    if (out.throws) return rej(new TypeError('Failed to fetch'));
    if (out.hold) { held.push(() => res(mkResponse(out))); return; }
    res(mkResponse(out));
  });
  const fetch = (url, o) => {
    o = o || {};
    const u = new URL(String(url), 'http://localhost:8080');
    const r = { method: (o.method || 'GET').toUpperCase(), origin: u.host, path: u.pathname, search: u.search, query: Object.fromEntries(u.searchParams),
      body: o.body === undefined ? null : String(o.body), at: clock.now, stop: false };
    requests.push(r);
    let out = r.origin === 'localhost:8080' ? server.handle(r) : null;
    if (out === null || out === undefined) {
      if (r.origin !== 'localhost:8080') out = { throws: true };
      else if (r.path === '/api/run/status' && r.method === 'GET') out = { body: runStatus };
      else out = { body: status };
    }
    return deliver(out, o);
  };
  class FakeBlob { constructor(parts, o) { this.parts = parts; this.type = (o && o.type) || ''; } }
  let blobN = 0;
  const FakeURL = class { static createObjectURL(b) { const u = 'blob:fake/' + (++blobN); blobs.set(u, b); return u; } static revokeObjectURL() {} };
  Object.defineProperty(FakeURL, 'name', { value: 'URL' });
  const sandbox = {
    document, fetch,
    setTimeout: (fn, ms, ...a) => { const id = clock.nextId++; clock.timers.set(id, { due: clock.now + Math.max(0, +ms || 0), fn, a, every: 0 }); return id; },
    setInterval: (fn, ms, ...a) => { const id = clock.nextId++; const every = Math.max(1, +ms || 0); clock.timers.set(id, { due: clock.now + every, fn, a, every }); return id; },
    clearTimeout: id => clock.timers.delete(id), clearInterval: id => clock.timers.delete(id),
    performance: { now: () => clock.now },
    localStorage: { getItem: () => null, setItem() {}, removeItem() {} },
    location: { reload() { errors.push(new Error('the page reloaded itself')); } },
    confirm: m => { confirms.push(String(m)); return answers.length ? answers.shift() : answer.value; },
    alert: m => { alerts.push(String(m)); },
    prompt: () => null,
    addEventListener: (type, fn) => { listeners.window.push([type, fn]); }, removeEventListener() {},
    FileReader: class { readAsText() {} },
    console: { log() {}, info() {}, warn() {}, error() {} },
    AbortController, AbortSignal, DOMException, URLSearchParams, queueMicrotask, Blob: FakeBlob, URL: FakeURL, TextEncoder, TextDecoder, atob, btoa,
  };
  if (!opts.noCrypto) sandbox.crypto = webcrypto;
  sandbox.window = sandbox;
  const vctx = vm.createContext(sandbox);
  sandbox.__now = () => clock.now;
  vm.runInContext('(() => { const RD = Date; class FD extends RD { constructor(...a) { if (a.length === 0) super(__now()); else super(...a); } static now() { return __now(); } } globalThis.Date = FD; })();', vctx);
  const settle = async () => { for (let i = 0; i < 8; i++) await new Promise(r => setImmediate(r)); };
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
  if (opts.beforeBoot) opts.beforeBoot({ server, status, answers, answer });
  try { new vm.Script(code, { filename: pagePath, lineOffset }).runInContext(vctx); } catch (e) { errors.push(e); }
  await settle();
  await advance(50);
  const h = {
    requests, errors, clock, settle, advance, document, confirms, alerts, downloads, blobs, answers, answer, status, server, listeners, toasts,
    page: expr => vm.runInContext(expr, vctx),
    release: () => held.splice(0).forEach(f => f()),
    pendingHeld: () => held.length,
    off: () => process.off('unhandledRejection', onRejection),
    el: id => document.getElementById(id),
    text: id => String(document.getElementById(id).textContent),
    markup: id => String(document.getElementById(id).innerHTML),
    cls: id => String(document.getElementById(id).className || ''),
  };
  server.probe = () => h.page('JOB.op');
  return h;
}

// ---- fixtures
const FEEDERS_NOW = { version: 1, feeders: { 1: { x_mm: 106.5, y_mm: 50.25 }, 2: { x_mm: 101.5, y_mm: 51.25, pick_depth_mm: 13.5 }, 4: { x_mm: 103.5, y_mm: 53.25 }, 5: {} } };
const FEEDERS_OLD = { version: 1, feeders: { 1: { x_mm: 100, y_mm: 50.25 }, 2: { x_mm: 101.5, y_mm: 51.25, pick_depth_mm: 13.5 }, 3: { x_mm: 90, y_mm: 40 } } };
const CAL_NOW = { offset_frame: 'nozzle_1', nozzles: { 1: { offset_x_mm: 0, offset_y_mm: 0, calibrated: true }, 3: { offset_x_mm: 1.25, offset_y_mm: -0.5, calibrated: true } } };
const CAL_OLD = { offset_frame: 'nozzle_1', nozzles: { 1: { offset_x_mm: 0, offset_y_mm: 0, calibrated: true }, 3: { offset_x_mm: 0.9, offset_y_mm: -0.4 } } };
const CYC_NOW = { version: 1, z_timing: { base_ms: 300, ms_per_mm: 100, source: 'assumed' } };
const CYC_OLD = { version: 1, z_timing: { base_ms: 250, ms_per_mm: 90, source: 'measured' } };
const COMP = (ref, i) => ({ ref, val: '10k', pkg: '0603', x: 10 + i, y: 20 + i, rot: 0, side: 'top', feeder: 1, nozzle: 1, verified: false, skip: false });
const JOB_A = over => Object.assign({ saved_at: '2026-11-11T08:15:30.000Z', name: 'board-a.csv', slot: '', board_origin: { x: 100.5, y: 50.25, frame: { datum_id: 'sh-0123456789', datum_source: 'switch_home', taught_at: '2026-11-10T09:00:00.000Z' } },
  flip_x: false, flip_y: true, panel: { cols: 1, rows: 1, pitch_x: 0, pitch_y: 0, skip: [] }, fiducials: { mode: 'panel', tol_mm: 0.3, marks: [null, null] }, components: [COMP('R1', 0), COMP('R2', 1), COMP('C1', 2)] }, over || {});
const JOB_OLD = () => JOB_A({ name: 'board-old.csv', components: [COMP('X1', 0), COMP('X2', 1)], board_origin: null });
const FA_NAME = 'لوح ۱';   // a Persian name with a digit and a space

function seed(S) {
  S.put('feeders.json', FEEDERS_NOW); S.addVer('feeders.json', FEEDERS_OLD, 'api-feeder-teach', '2026-11-11T08:10:00.0000000Z'); S.addVer('feeders.json', FEEDERS_NOW, 'api-feeder-set', '2026-11-11T08:20:00.0000000Z');
  S.put('nozzle-calibration.json', CAL_NOW); S.addVer('nozzle-calibration.json', CAL_OLD, 'api-calibration-save', '2026-11-11T08:11:00.0000000Z');
  S.put('cycle.json', CYC_NOW); S.addVer('cycle.json', CYC_OLD, 'api-cycle-z-timing-set', '2026-11-11T08:12:00.0000000Z');
  S.put('job.json', JOB_A()); S.addVer('job.json', JOB_OLD(), 'api-job-save', '2026-11-11T08:13:00.0000000Z');
  S.put('jobs/' + FA_NAME, JOB_A({ name: 'x' })); S.addVer('jobs/' + FA_NAME, JOB_OLD(), 'deleted', '2026-11-11T08:14:00.0000000Z');
}
const histReqs = (h, from) => h.requests.slice(from || 0).filter(r => r.path.startsWith('/api/history/'));
const posts = (h, from) => h.requests.slice(from || 0).filter(r => r.method === 'POST');
const errText = h => h.errors.map(e => String((e && e.stack) || e)).slice(0, 2).join(' | ');
const compsNow = h => JSON.parse(h.page('JSON.stringify(components)'));
const sessions = [];
const open = async opts => { const h = await bootPage(opts); sessions.push(h); return h; };
const faDigits = s => String(s).replace(/\d/g, d => '۰۱۲۳۴۵۶۷۸۹'[d]);

try {
  // ---------- C1. the card is read when the settings view comes into sight: reads only, in order
  {
    const S = makeHist(); seed(S);
    const h = await open({ server: S });
    report('C1 the page boots with no error and the card has not read anything before it is in sight', h.errors.length === 0 && histReqs(h).length === 0, errText(h));
    const from = h.requests.length;
    h.page('histShown()');
    await h.settle();
    const hr = histReqs(h, from);
    report('C1 histShown reads the list of files, then the versions of the file picked (feeders.json), and sends nothing else: no POST, no other route', hr.length === 2 && hr[0].path === '/api/history/files' && hr[1].path === '/api/history/list' && hr[1].query.file === 'feeders.json' && h.requests.slice(from).every(r => r.method === 'GET' && r.path.startsWith('/api/history/')));
    const opts = h.markup('histFile');
    report('C1 the picker lists the four files and the named job that has a history, each with its number of versions in Persian', ['feeders.json', 'cycle.json', 'nozzle-calibration.json', 'job.json', 'jobs/' + FA_NAME].every(k => opts.includes(`value="${k}"`)) && opts.includes('فیدرها (feeders.json) — ۲ نسخه') && opts.includes('کار نام‌دار «' + FA_NAME + '»') && opts.includes('— ۱ نسخه') && /value="feeders\.json" selected/.test(opts));
    const vers = h.markup('histVersions');
    report('C1 the versions are listed newest first with their counts in Persian; the file now is described above them', (vers.match(/class="hist-row/g) || []).length === 2 && vers.indexOf('۰۸:۲۰:۰۰') < vers.indexOf('۰۸:۱۰:۰۰') && vers.includes('تنظیم فیدر') && vers.includes('یاد دادن فیدر') && vers.includes('۴ فیدر، ۳ آموزش‌داده‌شده') && h.text('histCurrent').startsWith('فایل فعلی:') && h.text('histCurrent').includes('۴ فیدر، ۳ آموزش‌داده‌شده'));
    report('C1 the newest version equals the file now and says so; the older one does not', /hist-row hist-same"[^>]*data-ver="20261111T082000000Z-api-feeder-set"/.test(vers) && !/hist-same"[^>]*data-ver="20261111T081000000Z/.test(vers));
    await h.advance(20000);
    report('C1 the card sends nothing by itself afterwards (no timer): 20 s later no history request was added', histReqs(h, from).length === 2);
    h.off();
  }

  // ---------- C2. pick a version: its difference is read and drawn; the old and the new numbers are in the table
  {
    const S = makeHist(); seed(S);
    const h = await open({ server: S });
    h.page('histShown()'); await h.settle();
    const from = h.requests.length;
    await h.page('histPick(1)');
    const hr = histReqs(h, from);
    const oldId = '20261111T081000000Z-api-feeder-teach';
    report('C2 picking the older version reads its difference (GET /api/history/diff?file=&version=) and nothing else', hr.length === 1 && hr[0].path === '/api/history/diff' && hr[0].query.file === 'feeders.json' && hr[0].query.version === oldId && h.requests.slice(from).every(r => r.method === 'GET'));
    const d = h.markup('histDiff'); const t = textOf(d);
    report('C2 the table has the feeder whose X moved, with the number now and the number in the version (106.5 and 100); a feeder only the version has; one only the file has', d.includes('<td class="hist-num">106.5</td><td class="hist-num">100</td>') && /فیدر ۳ — X \(mm\) <bdi[^>]*>x_mm<\/bdi><\/td><td>در نسخه هست و افزوده می‌شود<\/td><td class="hist-num">— \(ندارد\)<\/td><td class="hist-num">90<\/td>/.test(d) && /فیدر ۴ — X \(mm\) <bdi[^>]*>x_mm<\/bdi><\/td><td>در نسخه نیست و پاک می‌شود<\/td><td class="hist-num">103.5<\/td><td class="hist-num">— \(ندارد\)<\/td>/.test(d));
    report('C2 the warnings say a TAUGHT position moves (feeder 1) and goes (feeder 4), in Persian', t.includes('فیدر ۱: موقعیت آموزش‌داده‌شدهٔ فعلی به جای دیگری برمی‌گردد') && t.includes('فیدر ۴: موقعیت آموزش‌داده‌شدهٔ فعلی در این نسخه نیست'));
    report('C2 the restore button is drawn and enabled; the picked row is marked', /id="histRestoreBtn" onclick="histRestore\(\)">/.test(d) && /hist-row hist-sel"[^>]*data-ver="20261111T081000000Z/.test(h.markup('histVersions')));
    report('C2 nothing in the card says undefined or NaN', !BAD_WORDS.test(d + h.markup('histVersions') + h.markup('histFile') + h.text('histCurrent') + h.text('histMsg')));
    // a second pick replaces the difference; the same version again is read again
    const newest = '20261111T082000000Z-api-feeder-set';
    await h.page('histPick(0)');
    report('C2 picking the newest (equal to the file) says so and draws a disabled button', h.markup('histDiff').includes('بایت‌به‌بایت همان فایل فعلی است') && /id="histRestoreBtn"[^>]*disabled/.test(h.markup('histDiff')) && h.page('HIST.sel') === newest);
    // a picked version the server no longer has: the selection goes and the reason is said
    S.diffMode = 'refuse';
    await h.page('histPick(1)');
    report('C2 a version the server no longer has: the difference is cleared and the reason is said in Persian', h.markup('histDiff') === '' && h.text('histMsg').includes('این نسخه در تاریخچه نیست') && h.page("HIST.sel") === '');
    S.diffMode = '';
    h.off();
  }

  // ---------- C3. the restore of feeders.json: the question from a fresh difference, the revision sent back, the cards read again
  {
    const S = makeHist(); seed(S);
    const h = await open({ server: S });
    h.page('histShown()'); await h.settle();
    await h.page('histPick(1)');
    const from = h.requests.length;
    const before = sha(S.cur('feeders.json'));
    const ok = await h.page('histRestore()');
    const rq = h.requests.slice(from);
    const oldId = '20261111T081000000Z-api-feeder-teach';
    report('C3 the restore returns true; it read the difference AGAIN before it asked, then sent one POST, then read the files, the versions and the feeders card', ok === true && rq[0].path === '/api/history/diff' && rq[1].path === '/api/history/restore' && rq[1].method === 'POST' && posts(h, from).length === 1 && rq.some(r => r.path === '/api/cycle/data') && rq.slice(2).every(r => r.method === 'GET'));
    report('C3 the POST names the file, the version and the revision the question was about (the SHA-256 of the file as it was, not a revision read earlier)', rq[1].query.file === 'feeders.json' && rq[1].query.version === oldId && rq[1].query.expect === before && /^[0-9a-f]{64}$/.test(rq[1].query.expect));
    report('C3 one question was asked and it carried the changes (the old and the new number) and the warnings', h.confirms.length === 1 && h.confirms[0].includes('• فیدر ۱ — X (mm): 106.5 ← 100') && h.confirms[0].includes('⚠ فیدر ۴: موقعیت آموزش‌داده‌شدهٔ فعلی در این نسخه نیست') && h.confirms[0].includes('«فیدرها (feeders.json)» همان‌طور که پیش از تغییرِ ۲۰۲۶-۱۱-۱۱ ۰۸:۱۰:۰۰ UTC بود برگردانده شود؟'));
    report('C3 the file is the version, byte for byte; the file it replaced was kept as a version first; the selection is gone', Buffer.compare(S.cur('feeders.json'), Buffer.from(J(FEEDERS_OLD))) === 0 && S.vers.get('feeders.json').some(v => /^20261111T09\d{4}000Z-before-restore-20261111t081000000z$/.test(v.id) && v.buf.equals(Buffer.from(J(FEEDERS_NOW)))) && h.page('HIST.sel') === '' && h.markup('histDiff') === '');
    report('C3 the line says it is done, names the version and the file that was kept (the snapshot), and the log has it', h.text('histMsg').includes('«فیدرها (feeders.json)» همان‌طور که پیش از تغییرِ ۲۰۲۶-۱۱-۱۱ ۰۸:۱۰:۰۰ UTC بود برگردانده شد') && h.text('histMsg').includes('در تاریخچه ماند (') && h.cls('histMsg').includes('job-ok'));
    report('C3 the picker shows the new number of versions and the list has the snapshot on top', h.markup('histFile').includes('فیدرها (feeders.json) — ۳ نسخه') && h.markup('histVersions').includes('پیش از برگرداندن نسخهٔ ۲۰۲۶-۱۱-۱۱ ۰۸:۱۰:۰۰ UTC') && !h.page('HIST.busy'));
    // the restore is journalled by the server (config.changed), not by the page: the page posts to no journal route for it
    report('C3 the page asked the server for nothing but history routes, the feeders card and the list (no job, no calibration, no motion route)', rq.every(r => r.path.startsWith('/api/history/') || r.path === '/api/cycle/data'));
    // the version equal to the file now: nothing to restore, nothing written
    const f2 = h.requests.length;
    const sameIdx = await h.page("HIST.list.versions.findIndex(v => v.same_as_current)");
    await h.page('histPick(' + sameIdx + ')');
    const r2 = await h.page('histRestore()');
    report('C3 a version equal to the file now is not restored: no question, no POST, and the line says so', sameIdx >= 0 && r2 === false && posts(h, f2).length === 0 && h.confirms.length === 1 && h.text('histMsg').includes('همان فایل فعلی است'));
    h.off();
  }

  // ---------- C4. declined: nothing is written and the line says so
  {
    const S = makeHist(); seed(S);
    const h = await open({ server: S });
    h.page('histShown()'); await h.settle();
    await h.page('histPick(1)');
    const from = h.requests.length;
    const bytes = Buffer.from(S.cur('feeders.json'));
    h.answer.value = false;
    const ok = await h.page('histRestore()');
    report('C4 declining the question: false, one question, no POST, the file untouched, and the line says nothing was changed', ok === false && h.confirms.length === 1 && posts(h, from).length === 0 && S.cur('feeders.json').equals(bytes) && h.text('histMsg').includes('برگردانده نشد؛ چیزی عوض نشد') && !h.page('HIST.busy'));
    report('C4 the difference stays drawn with an enabled button (the operator can decide again)', /id="histRestoreBtn" onclick="histRestore\(\)">/.test(h.markup('histDiff')));
    h.off();
  }

  // ---------- C5. each refusal of the server is said in Persian with what clears it
  {
    const REF = ['history_copy_failed', 'history_file_unknown', 'history_version_not_found', 'history_version_unreadable', 'history_version_invalid', 'history_expect_invalid', 'history_stale', 'history_live_unreadable', 'history_restore_run_active', 'history_restore_motion', 'history_restore_write_failed', 'history_restore_unreadable', 'run_busy', 'job_exists', 'job_too_many'];
    for (const code0 of REF) {
      const S = makeHist(); seed(S);
      const h = await open({ server: S });
      h.page('histShown()'); await h.settle();
      await h.page('histPick(1)');
      S.restoreMode = code0; S.restoreWhy = 'English reason of ' + code0;
      const bytes = Buffer.from(S.cur('feeders.json'));
      const ok = await h.page('histRestore()');
      const msg = h.text('histMsg');
      const table = code0 === 'history_stale' ? null : refusal[code0];
      report(`C5 ${code0}: the restore is false, the file is untouched, the line is the Persian sentence of the table with the server's own words after it, and it is red`,
        ok === false && S.cur('feeders.json').equals(bytes) && PERSIAN.test(msg) && msg.includes('English reason of ' + code0) && (table === null || table === undefined || msg.includes(table.slice(0, 40))) && h.cls('histMsg').includes('job-bad') && !BAD_WORDS.test(msg) && !h.page('HIST.busy'), msg.slice(0, 120));
      h.off();
    }
    // the refusals the server answers by another code than the table (a wrapped failed copy)
    const S = makeHist(); seed(S);
    const h = await open({ server: S });
    h.page('histShown()'); await h.settle();
    await h.page('histPick(1)');
    S.restoreMode = 'cycle_write'; S.restoreWhy = 'History copy failed: the previous cycle.json could not be kept in data-history (disk full) - nothing was written';
    await h.page('histRestore()');
    report('C5 a failed copy wrapped under another code (cycle_write) still says the copy failed, not only that the file was not written', h.text('histMsg').includes('نسخهٔ فایلِ قبلی در پوشهٔ data-history نگه داشته نشد') && h.text('histMsg').includes('disk full'));
    h.off();
  }

  // ---------- C6. a stale restore shows the difference that is true now
  {
    const S = makeHist(); seed(S);
    const h = await open({ server: S });
    h.page('histShown()'); await h.settle();
    await h.page('histPick(1)');
    S.onRestore = () => { S.put('feeders.json', { version: 1, feeders: { 9: { x_mm: 1, y_mm: 2 } } }); S.onRestore = null; };   // another window saved between the question and the POST
    const from = h.requests.length;
    const ok = await h.page('histRestore()');
    const rq = h.requests.slice(from);
    report('C6 a file that changed after the question is refused by the server (stale), nothing is written, and the card reads the difference again and draws the one that is true now', ok === false && h.text('histMsg').includes('فایل فعلی بعد از نشان دادن تفاوت عوض شده است') && rq[rq.length - 1].path === '/api/history/diff' && h.markup('histDiff').includes('فیدر ۹') && JSON.stringify(parseBuf(S.cur('feeders.json'))).includes('"9"'));
    h.off();
  }

  // ---------- C7. a version the validators refuse, and a difference that cannot be read: no question, no POST
  {
    const S = makeHist(); seed(S);
    S.invalid = true;
    const h = await open({ server: S });
    h.page('histShown()'); await h.settle();
    await h.page('histPick(1)');
    const from = h.requests.length;
    const ok = await h.page('histRestore()');
    report('C7 a version the server would not accept as a saved file: no question, no POST, the reason is said in Persian with the server\'s words, the button is disabled', ok === false && h.confirms.length === 0 && posts(h, from).length === 0 && h.text('histMsg').includes('پذیرفته نمی‌شود') && h.text('histMsg').includes('the file is not valid (test)') && /id="histRestoreBtn"[^>]*disabled/.test(h.markup('histDiff')));
    S.invalid = false;
    S.diffMode = 'garbage';
    const f2 = h.requests.length;
    const ok2 = await h.page('histRestore()');
    report('C7 a difference that cannot be read (garbage answer): no question, no POST, and the line says nothing was restored', ok2 === false && h.confirms.length === 0 && posts(h, f2).length === 0 && h.text('histMsg').includes('تفاوت خوانده نشد، پس چیزی برنگردانده شد'));
    S.diffMode = 'mutate'; S.diffMutate = d => Object.assign(d, { expect: 'nonsense' });
    const f3 = h.requests.length;
    const ok3 = await h.page('histRestore()');
    report('C7 an answer without a revision it can send back: refused before the question', ok3 === false && h.confirms.length === 0 && posts(h, f3).length === 0 && h.text('histMsg').includes('شمارهٔ نسخهٔ فایل فعلی را نداشت'));
    h.off();
  }

  // ---------- C8. the calibration: the offsets view is read again; a MEASURED offset that goes is named in the question
  {
    const S = makeHist(); seed(S);
    const h = await open({ server: S });
    h.page('histFileChanged = histFileChanged; document.getElementById("histFile").value = "nozzle-calibration.json"; histFileChanged()'); await h.settle();
    await h.page('histPick(0)');
    const from = h.requests.length;
    const ok = await h.page('histRestore()');
    const rq = h.requests.slice(from);
    report('C8 the calibration restore: the question names the MEASURED offset of nozzle 3 that goes, then the POST, then the calibration is read again', ok === true && h.confirms[0].includes('⚠ نازل ۳: آفست اندازه‌گیری‌شدهٔ فعلی از فایل می‌رود و می‌شود: عدد کارخانه.') && rq.some(r => r.path === '/api/calibration/get') && posts(h, from).filter(r => r.path === '/api/history/restore').length === 1 && !h.confirms[0].includes('قاب Home'));
    report('C8 the file is the older calibration byte for byte', S.cur('nozzle-calibration.json').equals(Buffer.from(J(CAL_OLD))));
    h.off();
  }

  // ---------- C9. cycle.json: the feeders card is read again and the question says the Z model is refreshed
  {
    const S = makeHist(); seed(S);
    const h = await open({ server: S });
    h.page('document.getElementById("histFile").value = "cycle.json"; histFileChanged()'); await h.settle();
    await h.page('histPick(0)');
    const from = h.requests.length;
    const ok = await h.page('histRestore()');
    report('C9 the cycle restore: the question says the Z model is read from the restored file and that a position carries its own frame, the POST goes, the cycle view is read again', ok === true && h.confirms[0].includes('مدل زمان‌بندی Z') && h.confirms[0].includes('قاب Home') && h.requests.slice(from).some(r => r.path === '/api/cycle/data') && S.cur('cycle.json').equals(Buffer.from(J(CYC_OLD))));
    h.off();
  }

  // ---------- C10. job.json: the page holds this file too
  {
    // C10a. the page has an unsaved change: it is written FIRST, the difference is read after it, the revision sent is the file after it; the page's job is then the version
    const S = makeHist(); seed(S);
    S.put('job.json', JOB_A());
    const h = await open({ server: S });
    report('C10 the page boots with the job from the disk (3 parts)', compsNow(h).length === 3 && h.page('JOB.booted') === true && h.page('JOB.hold') === '', errText(h));
    h.page('document.getElementById("histFile").value = "job.json"; histFileChanged()'); await h.settle();
    h.page("components.push(" + J(COMP('R9', 9)) + "); refreshPlacement();");
    await h.advance(600);   // less than the 1.5 s debounce: the change is not saved yet
    report('C10 the page holds a change the disk does not (dirty) and no autosave has gone yet', h.page('jobDirtyNow()') === true && S.calls.filter(c => c.path === '/api/job/save').length === 0);
    await h.page('histPick(0)');
    const from = h.requests.length;
    S.probe = () => h.page('JOB.op');
    const callsBefore = S.calls.length;   // the difference read by the pick above was sent before the restore took the lock
    const ok = await h.page('histRestore()');
    const rq = h.requests.slice(from);
    const paths = rq.map(r => r.method + ' ' + r.path);
    report('C10 the order of requests: the page\'s change is saved first (POST /api/job/save), then the difference is read, then the POST restore, then the job is read back', ok === true && paths[0] === 'POST /api/job/save' && paths[1] === 'GET /api/history/diff' && paths[2] === 'POST /api/history/restore' && paths.includes('GET /api/job/load'), paths.join(' | '));
    const restorePost = S.calls.filter(c => c.path === '/api/history/restore')[0];
    report('C10 the job bar\'s lock (JOB.op) was held while the flush, the difference and the restore were sent, so no autosave could start in between', S.calls.slice(callsBefore).filter(c => c.path === '/api/job/save' || c.path === '/api/history/restore' || c.path === '/api/history/diff').length === 3 && S.calls.slice(callsBefore).filter(c => c.path === '/api/job/save' || c.path === '/api/history/restore' || c.path === '/api/history/diff').every(c => c.jobOp === true) && h.page('JOB.op') === false);
    report('C10 the file the server kept first holds the page\'s change (4 parts including R9): restoring did not cost the operator what they had just done', S.vers.get('job.json').some(v => /before-restore/.test(v.id) && JSON.parse(v.buf.toString('utf8')).components.some(c => c.ref === 'R9')));
    report('C10 the page\'s job is the restored version (2 parts X1, X2, no origin), clean (matches the disk), autosave on, and the revision is the file\'s', compsNow(h).map(c => c.ref).join() === 'X1,X2' && h.page('boardOrigin') === null && h.page('jobDirtyNow()') === false && h.page('JOB.hold') === '' && h.page('JOB.rev') === sha(S.cur('job.json')));
    report('C10 the line says the page\'s job was replaced (2 parts) and the question said how many parts were on the page before it', h.text('histMsg').includes('کار روی صفحه با ۲ قطعه جایگزین شد') && h.confirms[0].includes('کار روی این صفحه (۴ قطعه) با این نسخه جایگزین می‌شود'));
    await h.advance(8000);
    report('C10 no autosave went afterwards: the restored file is not overwritten by the page\'s old job', S.calls.filter(c => c.path === '/api/job/save').length === 1 && S.cur('job.json').equals(Buffer.from(J(JOB_OLD()))));
    h.off();
  }
  {
    // C10b. nothing unsaved: no flush at all
    const S = makeHist(); seed(S);
    const h = await open({ server: S });
    h.page('document.getElementById("histFile").value = "job.json"; histFileChanged()'); await h.settle();
    await h.page('histPick(0)');
    const from = h.requests.length;
    const ok = await h.page('histRestore()');
    report('C10 a page with nothing unsaved writes nothing first: the difference, the restore, the read back', ok === true && h.requests.slice(from).filter(r => r.method === 'POST').map(r => r.path).join() === '/api/history/restore' && compsNow(h).length === 2);
    h.off();
  }
  {
    // C10c. the flush fails: nothing is restored and the line says what clears it
    const S = makeHist(); seed(S);
    const h = await open({ server: S });
    h.page('document.getElementById("histFile").value = "job.json"; histFileChanged()'); await h.settle();
    await h.page('histPick(0)');
    h.page("components.push(" + J(COMP('R9', 9)) + "); refreshPlacement();");
    S.saveMode = 'refuse';
    const from = h.requests.length;
    const bytes = Buffer.from(S.cur('job.json'));
    const ok = await h.page('histRestore()');
    report('C10 a change of the page that cannot be written first stops the restore: no difference, no question, no POST to history, the file untouched, the page still holds its job, and the line says what clears it',
      ok === false && h.requests.slice(from).every(r => r.path === '/api/job/save') && h.confirms.length === 0 && S.cur('job.json').equals(bytes) && compsNow(h).length === 4 && h.text('histMsg').includes('رفع: اول مشکل ذخیره را رفع کنید') && h.page('JOB.op') === false && !h.page('HIST.busy'));
    h.off();
  }
  {
    // C10d. autosave is held for a reason and the page holds work the disk does not have
    const S = makeHist(); seed(S);
    const h = await open({ server: S });
    h.page('document.getElementById("histFile").value = "job.json"; histFileChanged()'); await h.settle();
    await h.page('histPick(0)');
    h.page("JOB.hold = 'conflict'");
    const from = h.requests.length;
    const ok = await h.page('histRestore()');
    report('C10 autosave held (a conflict) with work on the page: refused before any request, the line names what clears it (the banner\'s choices, or save as)', ok === false && h.requests.length === from && h.confirms.length === 0 && h.text('histMsg').includes('ذخیرهٔ خودکار خاموش است') && h.text('histMsg').includes('رفع:') && h.page('JOB.op') === false);
    h.page("JOB.hold = ''; JOB.op = true");
    const ok2 = await h.page('histRestore()');
    report('C10 another job action running (JOB.op): refused before any request; and the lock is not released by the refusal', ok2 === false && h.requests.length === from && h.text('histMsg').includes('تمام شود، بعد برگردانید') && h.page('JOB.op') === true);
    h.page('JOB.op = false; JOB.booted = false');
    const ok3 = await h.page('histRestore()');
    report('C10 the start-up read of the job not over: refused before any request', ok3 === false && h.requests.length === from && h.text('histMsg').includes('هنوز از سرور خوانده نمی‌شود'));
    h.off();
  }
  {
    // C10e. held with NOTHING on the page (the unreadable-file recovery): the restore is allowed
    const S = makeHist(); seed(S);
    S.files.delete('job.json');
    const h = await open({ server: S });
    h.page('document.getElementById("histFile").value = "job.json"; histFileChanged()'); await h.settle();
    h.page("components = []; boardOrigin = null; JOB.hold = 'unread'");
    await h.page('histPick(0)');
    const ok = await h.page('histRestore()');
    report('C10 autosave held but nothing on the page and no file (the recovery case): the version is restored and the page shows it; the hold is gone', ok === true && compsNow(h).length === 2 && h.page('JOB.hold') === '' && S.cur('job.json').equals(Buffer.from(J(JOB_OLD()))) && S.calls.filter(c => c.path === '/api/history/restore')[0].query.expect === 'none');
    h.off();
  }
  {
    // C10f. a restored job without a component list cannot be shown: the page keeps its job and says so, and nothing overwrites the disk without asking
    const S = makeHist(); seed(S);
    S.addVer('job.json', Buffer.from('{"name":"empty"}'), 'api-job-save', '2026-11-11T08:40:00.0000000Z');
    const h = await open({ server: S });
    h.page('document.getElementById("histFile").value = "job.json"; histFileChanged()'); await h.settle();
    await h.page('histPick(0)');
    const revBefore = h.page('JOB.rev');
    const ok = await h.page('histRestore()');
    report('C10 a version with no component list: restored on the disk, the page keeps its own job (3 parts) and says so, and the page\'s revision is left stale so its next save asks instead of overwriting', ok === true && compsNow(h).length === 3 && h.text('histMsg').includes('فهرست قطعه‌ها (components) ندارد') && h.page('JOB.rev') === revBefore && h.page('JOB.rev') !== sha(S.cur('job.json')));
    h.off();
  }

  // ---------- C11. a named job restored by its Persian name
  {
    const S = makeHist(); seed(S);
    S.named.set(FA_NAME, 1);
    const h = await open({ server: S });
    h.page('JOB.pickerOpen = true');
    h.page('histShown()'); await h.settle();
    h.page(`document.getElementById("histFile").value = ${J('jobs/' + FA_NAME)}; histFileChanged()`); await h.settle();
    await h.page('histPick(0)');
    const from = h.requests.length;
    S.files.delete('jobs/' + FA_NAME);   // the job was deleted: the history is what is left of it
    const ok = await h.page('histRestore()');
    const post = h.requests.slice(from).filter(r => r.method === 'POST')[0];
    report('C11 a deleted named job is restored by its name: the name crosses the wire as UTF-8 (percent-encoded) and arrives intact, the file is made again, the question names «کار نام‌دار» and says the revision was «none»',
      ok === true && post.query.file === 'jobs/' + FA_NAME && post.query.expect === 'none' && /file=jobs%2F%D9%84%D9%88%D8%AD/.test(post.search) && S.cur('jobs/' + FA_NAME).equals(Buffer.from(J(JOB_OLD()))) && h.confirms[0].includes('«کار نام‌دار «' + FA_NAME + '»»'));
    report('C11 the job picker was read again (it was open), and the page\'s own job was not replaced', h.requests.slice(from).some(r => r.path === '/api/jobs/list') && compsNow(h).length === 3);
    h.off();
  }

  // ---------- C12. a race: a slow answer for a file no longer picked is not drawn
  {
    const S = makeHist(); seed(S);
    const h = await open({ server: S });
    S.listMode = 'hold'; S.holdFile = 'feeders.json';
    h.page('histShown()'); await h.settle();   // files answered, the list for feeders.json is held
    S.listMode = '';
    h.page('document.getElementById("histFile").value = "cycle.json"; histFileChanged()'); await h.settle();
    const shownNow = h.markup('histVersions');
    h.release(); await h.settle();
    report('C12 a late answer for the file that was picked before is dropped: the card shows the file picked now (cycle.json, 1 version)', h.page('HIST.file') === 'cycle.json' && h.markup('histVersions') === shownNow && h.markup('histVersions').includes('۲۰۲۶-۱۱-۱۱ ۰۸:۱۲:۰۰ UTC') && h.page('HIST.list.file') === 'cycle.json');
    // and the same for a difference
    await h.page('histPick(0)');
    h.off();
  }

  // ---------- C13. reads that fail say so in Persian and leave the card usable
  {
    const S = makeHist(); seed(S);
    S.filesMode = 'refuse';
    const h = await open({ server: S });
    h.page('histShown()'); await h.settle();
    report('C13 the list of files refused (a run holds the server: run_busy): the line says so in Persian and the card still reads the versions of the file picked', h.text('histMsg').includes('فهرست فایل‌هایی که تاریخچه دارند خوانده نشد') && h.text('histMsg').includes('اجرای چرخه در جریان است') && h.markup('histVersions').includes('class="hist-row'));
    S.filesMode = 'garbage';
    h.page('histShown()'); await h.settle();
    report('C13 a list of files that is not a list: said, nothing thrown', h.text('histMsg').includes('خوانده نشد') && h.errors.length === 0, errText(h));
    S.listMode = 'refuse';
    h.page('histFileChanged()'); await h.settle();
    report('C13 a file with no history: the line says so and the card is empty, not stale', h.markup('histVersions') === '' && h.text('histMsg').includes('نسخه‌های این فایل خوانده نشد') && h.page('HIST.list') === null);
    h.off();
  }

  // ---------- C14. the export
  {
    const S = makeHist(); seed(S);
    S.put('cycle.json', Buffer.concat([Buffer.from([0xEF, 0xBB, 0xBF]), Buffer.from(J({ version: 1, note: 'برد ۱' }))]));
    S.put('nozzle-calibration.json', Buffer.from([0x7B, 0x80, 0xFF, 0x7D]));
    S.files.delete('job.json');
    const h = await open({ server: S });
    const from = h.requests.length;
    const ok = await h.page('histExport()');
    const rq = h.requests.slice(from);
    report('C14 the export reads the bundle (one GET) and sends nothing else, and hands the browser one file', ok === true && rq.length === 1 && rq[0].method === 'GET' && rq[0].path === '/api/history/export' && h.downloads.length === 1);
    const dl = h.downloads[0]; const blob = h.blobs.get(dl.href);
    report('C14 the file is named from the server\'s time and is JSON', dl.name === 'smt-position-files-20261111T081530Z.json' && blob && /^application\/json/.test(blob.type));
    const bytes = Buffer.from(blob.parts.join(''), 'utf8');   // what a Blob of one string holds: its UTF-8
    const got = JSON.parse(bytes.toString('utf8'));
    const want = JSON.parse(F.histExportText(mkExport({ 'feeders.json': S.cur('feeders.json'), 'cycle.json': S.cur('cycle.json'), 'nozzle-calibration.json': S.cur('nozzle-calibration.json') }, '2026-11-11T08:15:30.1230000Z')));
    report('C14 the saved bytes are UTF-8 with no byte-order mark, and they ARE the bundle (header and parts as the server sent them, indented)', bytes[0] !== 0xEF && bytes.toString('utf8') === F.histExportText(want) && J(got) === J(want));
    report('C14 each part, rebuilt from the saved file (its byte-order mark put back, the base64 decoded), is the file on the disk byte for byte and hashes to the header: feeders, cycle (with a mark, Persian text), the calibration (not UTF-8), job.json (absent)',
      ['feeders.json', 'cycle.json', 'nozzle-calibration.json'].every(k => { const b = Buffer.from(F.histPartBytes(got.parts[k])); return b.equals(S.cur(k)) && sha(b) === got.header.files[k].sha256 && got.header.files[k].bytes === b.length; }) && got.parts['job.json'].exists === false && got.header.files['job.json'].exists === false);
    report('C14 the header carries the frame in force and the format; the line says what was saved, that the hashes were compared, that a number in it is as right as in its file, and that import is not built',
      got.header.machine_frame.id === 'frame-test-1' && got.header.format === 'smt-position-files' && h.text('histMsg').includes('smt-position-files-20261111T081530Z.json') && h.text('histMsg').includes('هش هر بخش پیش از ذخیره با سربرگ مقایسه شد') && h.text('histMsg').includes('آموزش‌داده‌شده، اندازه‌گیری‌شده یا کارخانه') && h.text('histMsg').includes('وارد کردن (import) ساخته نشده است') && h.cls('histMsg').includes('job-ok') && !h.page('HIST.busy'));
    h.off();
  }
  {
    // a bundle that does not match its header is not saved; one of the wrong shape is not saved; no crypto: saved, and the line says the hashes were not compared; a refusal: nothing saved
    for (const [mode, why] of [['tamper', 'هش SHA-256 بخش feeders.json با سربرگ نمی‌خواند'], ['tamper_size', 'اندازهٔ بخش feeders.json با سربرگ نمی‌خواند'], ['shape', 'شکل بستهٔ صادرات را نداشت'], ['refuse', 'اجرای چرخه در جریان است']]) {
      const S = makeHist(); seed(S); S.exportMode = mode;
      const h = await open({ server: S });
      const ok = await h.page('histExport()');
      report(`C14 export ${mode}: nothing is saved, the line says why in Persian, and the button is free again`, ok === false && h.downloads.length === 0 && h.text('histMsg').includes(why) && h.cls('histMsg').includes('job-bad') && !h.page('HIST.busy') && h.page("document.getElementById('histExportBtn').disabled") === false, h.text('histMsg').slice(0, 100));
      h.off();
    }
    const S = makeHist(); seed(S);
    const h = await open({ server: S, noCrypto: true });
    const ok = await h.page('histExport()');
    report('C14 a browser with no crypto.subtle (a plain-http address on another machine): the bundle is saved anyway and the line says the hashes were not compared here', ok === true && h.downloads.length === 1 && h.text('histMsg').includes('این مرورگر هش را حساب نمی‌کند') && !h.text('histMsg').includes('پیش از ذخیره با سربرگ مقایسه شد'));
    h.off();
  }
  {
    // the export is not started while a restore runs, and a second press while it runs sends nothing
    const S = makeHist(); seed(S);
    const h = await open({ server: S });
    h.page('HIST.busy = true');
    const from = h.requests.length;
    const ok = await h.page('histExport()');
    report('C14 an export pressed while another card action runs is ignored: no request', ok === false && h.requests.length === from);
    h.off();
  }

  // ---------- C15. a late answer for a version no longer picked is not drawn (the stale-answer guard of histShowDiff)
  {
    const S = makeHist(); seed(S);
    const h = await open({ server: S });
    h.page('histShown()'); await h.settle();
    const oldId = '20261111T081000000Z-api-feeder-teach';
    S.diffMode = 'hold'; S.holdVersion = oldId;
    h.page('histPick(1)'); await h.settle();   // the older version's difference is held
    S.diffMode = '';
    await h.page('histPick(0)');                // the newest (equal to the file now) is answered at once
    h.release(); await h.settle();
    report('C15 the answer of the version picked first arrives late and is dropped: the card still shows the version picked last (equal to the file now), not the older one\'s table',
      h.page('HIST.sel') === '20261111T082000000Z-api-feeder-set' && h.markup('histDiff').includes('بایت‌به‌بایت همان فایل فعلی است') && !h.markup('histDiff').includes('106.5') && h.page('HIST.diff.version.id') === '20261111T082000000Z-api-feeder-set', errText(h));
    // a diff answered for a file that is no longer the one picked
    S.diffMode = 'hold'; S.holdVersion = oldId;
    h.page('histPick(1)'); await h.settle();
    S.diffMode = '';
    h.page('document.getElementById("histFile").value = "cycle.json"; histFileChanged()'); await h.settle();
    h.release(); await h.settle();
    report('C15 a difference that arrives after another file was picked is dropped: no selection, no table, the card shows cycle.json', h.page('HIST.file') === 'cycle.json' && h.page('HIST.sel') === '' && h.markup('histDiff') === '');
    // a refused difference is said as a failure (the line is the red one), not as success
    S.diffMode = 'refuse';
    await h.page('histPick(0)');
    report('C15 a refused difference is shown as a failure (job-bad), with the sentence of its code', h.cls('histMsg').includes('job-bad') && !h.cls('histMsg').includes('job-ok') && h.text('histMsg').includes('این نسخه در تاریخچه نیست'));
    h.off();
  }

  // ---------- C16. the busy guards: while a restore or an export runs, nothing else of the card starts
  {
    const S = makeHist(); seed(S);
    const h = await open({ server: S });
    h.page('histShown()'); await h.settle();
    await h.page('histPick(1)');
    h.page('HIST.busy = true');
    const from = h.requests.length; const nConfirm = h.confirms.length;
    const r1 = await h.page('histRestore()');
    h.page('document.getElementById("histFile").value = "cycle.json"; histFileChanged()');
    h.page('histReload()'); h.page('histShown()');
    await h.settle();
    report('C16 while busy: a restore returns false and asks nothing, another file cannot be picked (the picker goes back), reload and shown send nothing, and the selection stays', r1 === false && h.confirms.length === nConfirm && h.page('HIST.file') === 'feeders.json' && h.requests.length === from && h.page('HIST.sel') !== '' && posts(h, from).length === 0, errText(h));
    h.page('HIST.busy = false');
    // two presses of «برگرداندن» one after the other: the second is ignored, one POST goes
    const from2 = h.requests.length;
    const p1 = h.page('histRestore()'); const p2 = h.page('histRestore()');
    const [a, b] = await Promise.all([p1, p2]);
    report('C16 a second press while the first runs is ignored: one restore, one POST, and the second returns false', a === true && b === false && posts(h, from2).length === 1 && S.restored.length === 1, errText(h));
    h.off();
  }

  // ---------- C17. a picked row that is not in the list (a stale button) does nothing
  {
    const S = makeHist(); seed(S);
    const h = await open({ server: S });
    h.page('histShown()'); await h.settle();
    const from = h.requests.length;
    const rs = [await h.page('histPick(99)'), await h.page('histPick(-1)'), await h.page('histPick(1.5)'), await h.page('histPick(undefined)')];
    report('C17 a row number outside the list (or not a number) is ignored: false, no request, no error, nothing selected', rs.every(r => r === false) && h.requests.length === from && h.page('HIST.sel') === '' && h.errors.length === 0, errText(h) + ' ' + J(rs));
    h.off();
  }

  // ---------- C18. a restore of a job waits for an autosave that is in flight before it reads or writes anything
  {
    const S = makeHist(); seed(S);
    const h = await open({ server: S });
    h.page('document.getElementById("histFile").value = "job.json"; histFileChanged()'); await h.settle();
    await h.page('histPick(0)');
    const nDiff = S.calls.filter(c => c.path === '/api/history/diff').length;
    h.page('JOB.inflight = true; JOB.pending = new Promise(r => { globalThis.__relIdle = r; }); 0');
    const pr = h.page('histRestore()');
    await h.settle();
    const during = S.calls.filter(c => c.path === '/api/history/diff').length;
    const duringRestore = S.calls.filter(c => c.path === '/api/history/restore').length;
    h.page('JOB.inflight = false; globalThis.__relIdle(); 0');
    const ok = await pr;
    report('C18 a job restore waits for the autosave in flight: no difference is read and nothing is posted until it is over; then it goes on and restores', during === nDiff && duringRestore === 0 && ok === true && S.calls.filter(c => c.path === '/api/history/restore').length === 1, errText(h));
    h.off();
  }

  // ---------- C19. a restored job that came from a named job that is gone says so; one that exists does not
  {
    for (const [slotExists, label] of [[false, 'gone'], [true, 'present']]) {
      const S = makeHist(); seed(S);
      S.addVer('job.json', JOB_A({ name: 'from-slot', slot: 'slot-x', components: [COMP('Z1', 0)], board_origin: null }), 'api-job-save', '2026-11-11T08:41:00.0000000Z');
      if (slotExists) S.named.set('slot-x', true);
      const h = await open({ server: S });
      h.page('document.getElementById("histFile").value = "job.json"; histFileChanged()'); await h.settle();
      await h.page('histPick(0)');
      const ok = await h.page('histRestore()');
      const extra = String(h.page('(JOB.banner && JOB.banner.extra) || ""'));
      report(`C19 the restored job's named job is ${label}: ` + (slotExists ? 'the banner has no «gone» sentence and the slot stays' : 'the banner says the named job is no longer on the disk and the slot is cleared'),
        ok === true && (slotExists ? (extra === '' && h.page('JOB.slot') === 'slot-x') : (extra.includes('دیگر روی دیسک نیست') && h.page('JOB.slot') === '')), errText(h) + ' ' + extra);
      h.off();
    }
  }

  // ---------- C20. the server's answer to a restore must be a restore: a success without its kind is not taken for one; a refusal is toasted and logged
  {
    const S = makeHist(); seed(S);
    S.restoreMutate = b => { const c = Object.assign({}, b); delete c.kind; return c; };
    const h = await open({ server: S });
    h.page('histShown()'); await h.settle();
    await h.page('histPick(1)');
    const ok = await h.page('histRestore()');
    report('C20 an answer that says success but is not a restore (no kind) is a failure: false, the line is the red one and does not say «برگردانده شد»', ok === false && h.cls('histMsg').includes('job-bad') && !h.text('histMsg').includes('برگردانده شد') && h.text('histMsg').includes('برگردانده نشد'), errText(h) + ' ' + h.text('histMsg'));
    h.off();
  }
  {
    const S = makeHist(); seed(S); S.restoreMode = 'history_restore_run_active'; S.restoreWhy = 'Restore refused: a production run holds the machine';
    const h = await open({ server: S });
    h.page('histShown()'); await h.settle();
    await h.page('histPick(1)');
    const ok = await h.page('histRestore()');
    report('C20 a refused restore is also shown as a toast (the same sentence in a red box) with the sentence of its code (the button\'s own name «پایان این اجرا»)',
      ok === false && h.text('refusalToast').includes('پایان این اجرا') && h.text('refusalToast').includes('⛔'), errText(h));
    h.off();
  }

  // ---------- C21. a factory-seed refusal known from the difference is said BEFORE any question is asked
  {
    const S = makeHist(); seed(S);
    S.diffMode = 'mutate'; S.diffMutate = d => Object.assign(d, { can_restore: false, restore_code: 'history_restore_measured_to_seed', restore_problem: 'Restore refused: nozzle 3 holds a measured offset (test)' });
    const h = await open({ server: S });
    h.page('document.getElementById("histFile").value = "nozzle-calibration.json"; histFileChanged()'); await h.settle();
    await h.page('histPick(0)');
    const nConfirm = h.confirms.length; const from = h.requests.length;
    const ok = await h.page('histRestore()');
    report('C21 the factory-seed refusal (P1) is said from the difference: no question, no POST, the line has the Persian sentence of that code (not the «not accepted as a saved file» one), and the file is untouched',
      ok === false && h.confirms.length === nConfirm && posts(h, from).length === 0 && h.text('histMsg').includes('دقیقاً به عدد کارخانه برمی‌گرداند') && !h.text('histMsg').includes('به‌عنوان فایل ذخیره‌شده پذیرفته نمی‌شود') && h.cls('histMsg').includes('job-bad') && S.cur('nozzle-calibration.json').equals(Buffer.from(J(CAL_NOW))), errText(h) + ' ' + h.text('histMsg'));
    h.off();
  }

  // ---------- D. everything the card showed is Persian and said nothing undefined, and nothing went anywhere but this server's data routes
  {
    const allowed = p => p.startsWith('/api/history/') || ['/api/job/save', '/api/job/load', '/api/jobs/list', '/api/cycle/data', '/api/calibration/get'].includes(p);
    const motion = /\/api\/(jog|moveto|park|arm|disarm|stop|reset|head|feeder\/advance|nozzle|gantry|home|valve|pump|conveyor|run\/(start|resume|pause))/;
    // The page's own background reads (the journal's health on :8083, the vision service's active calibration on :8082, the production counters) are not the card's: the card's
    // routes are all pinned by B to the HIST_ROUTES and serverFetch, and everything here after boot is checked per scenario above.
    const pageOwn = r => (r.origin === 'localhost:8083' && r.path === '/api/health') || (r.origin === 'localhost:8082' && r.path === '/api/v2/cal/active') || (r.origin === 'localhost:8080' && r.path === '/api/production/stats');
    let bad = [], hostile = [], moved = [];
    for (const h of sessions) {
      for (const r of h.requests) {
        if (pageOwn(r)) continue;
        if (r.origin !== 'localhost:8080') hostile.push(r.origin + r.path);
        if (motion.test(r.path) && !allowed(r.path)) moved.push(r.method + ' ' + r.path);
      }
      for (const id of ['histMsg', 'histCurrent', 'histVersions', 'histDiff', 'histFile']) if (BAD_WORDS.test(h.markup(id))) bad.push(id);
    }
    report('D no request of the whole session went to any address but this server\'s, and none to a route that moves the machine, sends a datagram or arms it (the page\'s own status poll is not one of them)', hostile.length === 0 && moved.length === 0, [...hostile, ...moved].slice(0, 5).join(' | '));
    report('D every request the card made was to a history route or to the job, feeders and calibration reads it refreshes', sessions.every(h => h.requests.every(r => pageOwn(r) || allowed(r.path) || /^\/api\/(status|run\/status)/.test(r.path))), uniq(sessions.flatMap(h => h.requests.filter(r => !pageOwn(r)).map(r => r.path)).filter(p => !allowed(p) && !/^\/api\/(status|run\/status)/.test(p))).slice(0, 6).join(' | '));
    report('D nothing the card drew says undefined, NaN or [object Object]', bad.length === 0, bad.join(','));
    report('D no page error and no unhandled rejection in any session', sessions.every(h => h.errors.length === 0), sessions.map(h => errText(h)).filter(Boolean).slice(0, 2).join(' || '));
  }
} catch (e) {
  report('the test itself did not throw: ' + String((e && e.stack) || e).split('\n').slice(0, 4).join(' | '), false);
}
for (const h of sessions) h.off();
done();
