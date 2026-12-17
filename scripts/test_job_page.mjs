// Offline test of the page's side of the placement job on the server (P2, 2026-11-11: «the board's saved place stays saved»).
//
//   node scripts/test_job_page.mjs [path/to/index.html]
//
// Four things, in order:
//   A  the PURE part of the JOB block of webui/index.html (the origin's frame as a state, the questions asked before a saved job replaces what the page holds, the
//      chip's text, the picker's list), run ALONE in an empty vm context with only the page's faNum and esc and the DFR block (the page's ONE comparison of two datums)
//      beside it, against scripts/fixtures/datum_frame_cases.json (the table the server's comparison is run against too): Persian for every state, never undefined or
//      NaN, HTML escaped, and no datum id compared by hand;
//   B  the block and the page's markup read as text: the seven routes and no other, every request through serverFetch with stop = true (a STOP does not abort a data save),
//      no storage, no motion route, the ids the block draws into, the hooks in the places that must call it, and a Persian sentence in the refusal table for every job_ code
//      the SERVER can answer with (read from its text, so a code added there without a sentence fails here);
//   C  the block in the WHOLE page, run unchanged in a node vm against a stand-in DOM, a fake clock and a fake server that keeps a working copy and named jobs and
//      answers on localhost:8080 only: boot with no file, with a job, with a job in another frame, with an old job that has no frame, with a list or a read that fails, and
//      with work the page was given before the read ended; autosave (debounce, one request in flight, every kind of failure shown and retried, a run in progress, a write
//      from another window, a lost answer that is the page's own, a STOP that must not abort it, a tab sent to the background); every mutation site of the job; teaching the
//      origin (the frame stored with it); the picker (open, save as, overwrite, rename, delete, each with its question); loading never taking a taught origin away unasked;
//      and what the first round of review found missing: a forced replace that keeps what it displaces, the three ways a working copy can be refused (unusable content,
//      too large, locked: what was kept differs and the sentence says which), the frame question at the nine places the origin is USED (asked once per kind, declined sends
//      nothing, never a refusal, never thrown), the words about Home's repeatability on every visible line that says «same frame», a save that waits for a run to END instead
//      of retrying on a timer, a named job the disk no longer holds not made again (boot, load, explicit save), the failure banner (short chip, the line it replaced comes
//      back, once per reason), the start-up retry and the start-up catch, a named half or a working copy that was not written said twice, a job with every field away from its
//      default round-tripping field for field, and the hold guards of the explicit actions;
//   D  everything the page showed in C is Persian and says nothing undefined, and no request of the whole session went anywhere but this server's job routes and the
//      page's own background reads: nothing was sent to a machine address and nothing was moved.
//
// WARNING Nothing here is a safety function, and the job code adds none. A green run says the page saves and loads what it holds, says WHICH gantry frame the origin was
// taught in, and says so when that frame is not the one in force; it says nothing about where the gantry is or how closely Home repeats (NOT MEASURED), and the origin
// itself is TAUGHT by eye with the top camera. The standing residuals are unchanged: a single-channel E-stop that needs a person, and it is the only stop known to reach all
// three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in the PowerShell
// host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven. Not verified here: a
// real browser, PowerShell 5.1, and anything on the machine.
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { isDeepStrictEqual } from 'node:util';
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
const BAD_WORDS = /undefined|NaN|\[object|null/;
const clone = o => (o === undefined ? undefined : JSON.parse(JSON.stringify(o)));
const sha = t => createHash('sha256').update(Buffer.from(t, 'utf8')).digest('hex');
const uniq = a => [...new Set(a)];

const html = readFileSync(pagePath, 'utf8').replace(/^﻿/, '');
const serverText = readFileSync(join(here, '..', 'webui-server.ps1'), 'utf8').replace(/^﻿/, '');
const fixture = JSON.parse(readFileSync(join(here, 'fixtures', 'datum_frame_cases.json'), 'utf8').replace(/^﻿/, ''));
const strip = t => t.split('\n').map(l => l.replace(/\/\/.*$/, '')).join('\n');

// ============================== the text of the blocks ==============================
const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
if (scripts.length !== 1) { report(`B: the page has exactly one inline script (found ${scripts.length})`, false); done(); }
const code = scripts[0][2];
const lineOffset = html.slice(0, scripts[0].index + scripts[0][0].indexOf('>') + 1).split('\n').length - 1;
const once = (t, s) => t.indexOf(s) >= 0 && t.indexOf(s, t.indexOf(s) + 1) < 0;
const j0 = code.indexOf('// === JOB BEGIN ===');
const j1 = code.indexOf('// === JOB END ===');
const p0 = code.indexOf('// === JOB PURE BEGIN ===');
const p1 = code.indexOf('// === JOB PURE END ===');
report('B: the JOB block and its PURE part are in the page, once each marker, the pure part inside the block', once(code, '// === JOB BEGIN ===') && once(code, '// === JOB END ===') && once(code, '// === JOB PURE BEGIN ===') && once(code, '// === JOB PURE END ===') && j0 >= 0 && j0 < p0 && p0 < p1 && p1 < j1);
if (!(j0 >= 0 && p0 > j0 && p1 > p0 && j1 > p1)) done();
const jobBlock = code.slice(j0, j1);
const pureBlock = code.slice(p0, p1 + '// === JOB PURE END ==='.length);
const d0 = code.indexOf('// === DFR BEGIN ===');
const d1 = code.indexOf('// === DFR END ===');
const dfr = code.slice(d0, d1 + '// === DFR END ==='.length);
report('B: the DFR block (the page\'s one comparison of two datums) is in the page', d0 > 0 && d1 > d0);
const faNumLine = (code.match(/^const faNum = .*$/m) || [''])[0];
const escLine = (code.match(/^function esc\(s\) \{.*\}$/m) || [''])[0];
report('B: the page\'s own faNum and esc are found (the pure part is run with exactly those)', faNumLine !== '' && escLine !== '');

// ============================== A. the pure part ==============================
const FORBIDDEN = /\b(document|window|globalThis|self|fetch|XMLHttpRequest|localStorage|sessionStorage|indexedDB|setTimeout|setInterval|requestAnimationFrame|Date|performance|require|process|import|eval|Function|console|alert|confirm|prompt|navigator|location|serverFetch|machineState|boardOrigin|components|JOB|logAction|showToast|translateRefusal)\b|Math\.random/;
const hitP = FORBIDDEN.exec(strip(pureBlock));
report('A: by its text the PURE part names no page global, no network, no clock, no storage, no random (it is given everything it uses)', hitP === null, hitP ? hitP[0] : '');
// the same two patterns as scripts/test_frame_page.mjs (a comparison of a datum id with anything but a literal empty/null, in either order)
const idCmpA = /\b(datum_id|datumId)\b\s*[!=]==?\s*(?!''|""|null\b|undefined\b)[A-Za-z_$(]/;
const idCmpB = /[A-Za-z_$)\]]\s*[!=]==?\s*[A-Za-z_$.]*\b(datum_id|datumId)\b/;
const handLines = strip(pureBlock).split('\n').filter(l => idCmpA.test(l) || idCmpB.test(l));
report('A: the PURE part compares no datum id by hand (it asks the DFR block)', handLines.length === 0, handLines.map(l => l.trim().slice(0, 80)).join(' | '));
const ctx = vm.createContext({});
let P = null;
try {
  vm.runInContext([dfr, faNumLine, escLine, pureBlock].join('\n'), ctx);
  P = ctx;
} catch (e) { report('A: the PURE part runs alone beside the DFR block, faNum and esc, in an empty context', false, String(e)); done(); }
report('A: the PURE part runs alone beside the DFR block, faNum and esc, in an empty context and defines its functions', ['jobNormName', 'jobNormFrame', 'jobNormOrigin', 'jobSameOrigin', 'jobOriginFa', 'jobOriginFrameState', 'jobWhenFa', 'jobSizeFa', 'jobLabelFa', 'jobReplaceAsk', 'jobOpenAsk', 'jobSaveStateText', 'jobPickHtml'].every(n => typeof P[n] === 'function'));
const shown = [];   // every sentence the page showed, for D
const note = (tag, t) => { if (typeof t === 'string' && t !== '') shown.push([tag, t]); };

// ---- names
report('A: a job\'s name is NFC and trimmed; anything that is not text becomes empty', P.jobNormName('  éx  ') === 'éx' && P.jobNormName(null) === '' && P.jobNormName(undefined) === '' && P.jobNormName(42) === '42' && P.jobNormName('   ') === '');
// ---- frames and origins
const F1 = { datum_id: 'sh-0123456789', datum_source: 'switch_home', taught_at: '2026-11-10T09:00:00.000Z' };
report('A: a frame with no datum id is no frame, a non-object is none, and a frame is cleaned to its three fields', P.jobNormFrame(null) === null && P.jobNormFrame({}) === null && P.jobNormFrame({ datum_id: '' }) === null && P.jobNormFrame('x') === null
  && JSON.stringify(P.jobNormFrame({ datum_id: 'a', extra: 1 })) === JSON.stringify({ datum_id: 'a', datum_source: '', taught_at: '' }) && JSON.stringify(P.jobNormFrame(F1)) === JSON.stringify(F1));
report('A: an origin is two finite numbers (and a frame or none); anything else is no origin', P.jobNormOrigin(null) === null && P.jobNormOrigin({ x: 1 }) === null && P.jobNormOrigin({ x: NaN, y: 1 }) === null && P.jobNormOrigin({ x: '1', y: 2 }) === null && P.jobNormOrigin({ x: Infinity, y: 2 }) === null
  && JSON.stringify(P.jobNormOrigin({ x: 1, y: 2 })) === JSON.stringify({ x: 1, y: 2, frame: null }) && JSON.stringify(P.jobNormOrigin({ x: 1, y: 2, frame: F1 })) === JSON.stringify({ x: 1, y: 2, frame: F1 }));
const O1 = { x: 100.5, y: 50.25, frame: F1 };
report('A: two origins are the same when the numbers and the frames are (the frame through the page\'s one comparison), and nothing is the same as an origin', P.jobSameOrigin(null, null) && !P.jobSameOrigin(null, O1) && !P.jobSameOrigin(O1, null) && P.jobSameOrigin(O1, clone(O1))
  && !P.jobSameOrigin(O1, { x: 100.5, y: 50.26, frame: F1 }) && !P.jobSameOrigin(O1, { x: 100.5, y: 50.25, frame: { datum_id: 'sh-ffffffffff', datum_source: 'switch_home' } }) && !P.jobSameOrigin(O1, { x: 100.5, y: 50.25, frame: null })
  && P.jobSameOrigin({ x: 1, y: 2 }, { x: 1, y: 2, frame: null }));
report('A: an origin is written «X=… Y=… mm» in Latin digits (machine coordinates are never Persian-digit, like every other coordinate of the page), and none as «ثبت نشده»', P.jobOriginFa(O1) === 'X=100.50  Y=50.25 mm' && P.jobOriginFa(null) === 'ثبت نشده' && !/[۰-۹]/.test(P.jobOriginFa(O1)));

const LIVE = { id: 'sh-0123456789', source: 'switch_home', set: true };
const st = (o, l) => { try { return P.jobOriginFrameState(o, l); } catch (e) { return { state: 'THREW ' + e.message, short: '', text: '', tone: '' }; } };   // a throwing state function is a failed check, not a dead test
const states = {
  no_origin: st(null, LIVE),
  unknown: st({ x: 1, y: 2, frame: null }, LIVE),
  no_live: st(O1, { id: '', source: '', set: false }),
  same: st(O1, LIVE),
  unsigned: st({ x: 1, y: 2, frame: { datum_id: 'dat-1700000000', datum_source: 'switch_home' } }, LIVE),
  other_changed: st(O1, { id: 'sh-ffffffffff', source: 'switch_home', set: true }),
  other_event: st({ x: 1, y: 2, frame: { datum_id: 'm-1', datum_source: 'mark' } }, { id: 'm-2', source: 'mark', set: true }),
  other_source: st({ x: 1, y: 2, frame: { datum_id: 'm-1', datum_source: 'mark' } }, LIVE),
};
for (const [k, v] of Object.entries(states)) { note('state ' + k + ' short', v.short); note('state ' + k + ' text', v.text); }
report('A: no origin has no frame to ask about (state no_origin, no text)', states.no_origin.state === 'no_origin' && states.no_origin.text === '');
report('A: an origin with no frame says «مرجع نامعلوم», in words: old job, cannot be compared, teach it again', states.unknown.state === 'unknown' && states.unknown.text.startsWith('مرجع نامعلوم') && states.unknown.text.includes('قدیمی') && states.unknown.text.includes('دوباره') && states.unknown.tone === 'warn');
report('A: with no datum in force there is nothing to compare with, and it says so (no verdict is invented)', states.no_live.state === 'no_live' && states.no_live.tone === 'dim' && states.no_live.text.includes('Home نشده') && !states.no_live.text.includes('همان قاب'));
report('A: the same frame is «همان قاب», ok, and says that «the same frame» is the same corner and that Home\'s repeatability is NOT measured', states.same.state === 'same' && states.same.tone === 'ok' && states.same.short === 'همان قاب' && states.same.text.includes('اندازه‌گیری نشده'));
report('A: a frame from before frames were signed is the same frame only «بدون امضا», a warning, and the text says so', states.unsigned.state === 'same' && states.unsigned.tone === 'warn' && states.unsigned.short.includes('بدون امضا'));
report('A: every other frame is «قاب دیگر», bad, with a warning that spells out that nothing was shifted, re-based or refused', ['other_changed', 'other_event', 'other_source'].every(k => states[k].state === 'other' && states[k].short === 'قاب دیگر' && states[k].tone === 'bad' && states[k].text.startsWith('⚠') && states[k].text.includes('جابه‌جا یا اصلاح نشد') && states[k].text.includes('اجرا هم رد نشد')));
report('A: nothing of any state says undefined, NaN, null or [object], and every sentence is Persian', Object.values(states).every(v => !BAD_WORDS.test(v.short + v.text) && (v.state === 'no_origin' || PERSIAN.test(v.short))));
// the shared table: the state must agree with the verdict the page's one comparison gives for every case of it
const badCase = [];
for (const c of fixture.cases) {
  const rid = c.rec_id === null || c.rec_id === undefined ? '' : c.rec_id;
  const nid = c.now_id === null || c.now_id === undefined ? '' : c.now_id;
  const origin = { x: 1, y: 2, frame: { datum_id: c.rec_id, datum_source: c.rec_source } };
  const live = { id: c.now_id, source: c.now_source, set: nid !== '' };
  const got = P.jobOriginFrameState(origin, live);
  // an origin with no datum id has no frame (state unknown, whatever the table's verdict for a record with no id); with no datum in force there is nothing to compare with
  const want = rid === '' ? 'unknown' : nid === '' ? 'no_live' : c.same ? 'same' : 'other';
  const unsignedOk = want !== 'same' || (c.unsigned ? got.tone === 'warn' : got.tone === 'ok');
  if (got.state !== want || !unsignedOk || BAD_WORDS.test(got.short + got.text)) badCase.push(`${c.name} (got ${got.state}/${got.tone}, wanted ${want})`);
}
report(`A: for every one of the ${fixture.cases.length} cases of the shared datum table the origin's state is the table's verdict (same, unsigned, other, nothing in force, no frame)` + (badCase.length ? ': ' + badCase.join('; ') : ''), badCase.length === 0 && fixture.cases.length >= 34);

// ---- the time, the size, the label
report('A: a time written by the server is date and minutes in Persian digits and says UTC; anything else is «نامعلوم»', P.jobWhenFa('2026-11-11T08:15:30Z') === '۲۰۲۶-۱۱-۱۱ ۰۸:۱۵ UTC' && P.jobWhenFa('2026-11-11T08:15:30.123Z').startsWith('۲۰۲۶-۱۱-۱۱ ۰۸:۱۵') && ['', null, undefined, 5, 'garbage', '2026-11-11'].every(v => P.jobWhenFa(v) === 'نامعلوم'));
report('A: a size is whole KB in Persian digits, at least one; no size is a dash', P.jobSizeFa(1) === '۱ KB' && P.jobSizeFa(2048) === '۲ KB' && P.jobSizeFa(0) === '۱ KB' && [NaN, -1, '5', null, undefined, Infinity].every(v => P.jobSizeFa(v) === '—'));
report('A: the job\'s label is the name in «», or the unnamed job with the file it came from', P.jobLabelFa('برد-۱', '') === '«برد-۱»' && P.jobLabelFa('', 'a.csv') === 'کار بی‌نام (فایل a.csv)' && P.jobLabelFa('', '') === 'کار بی‌نام' && P.jobLabelFa(undefined, undefined) === 'کار بی‌نام');

// ---- the questions
const ask = (cur, inc) => P.jobReplaceAsk(cur, inc);
report('A: nothing the page holds, nothing to ask (the job just goes on the page)', ask({ count: 0, origin: null, dirty: false }, { count: 5, origin: O1 }) === '' && P.jobOpenAsk('X', { count: 0, origin: null, dirty: false }) === '');
const a1 = ask({ count: 3, origin: null, dirty: false }, { count: 5, origin: null });
report('A: work on the page and none of it special: one question with both counts and no sentence about an origin or unsaved changes', a1.split('\n').length === 1 && a1.includes('۳ قطعه') && a1.includes('۵ قطعه') && !a1.includes('مبدأ') && !a1.includes('از بین'));
const a2 = ask({ count: 3, origin: O1, dirty: false }, { count: 5, origin: null });
report('A: loading a job that has no origin over a taught origin says the origin will be CLEARED, names it and says it must be taught again (never silent)', a2.includes('پاک می‌شود') && a2.includes(P.jobOriginFa(O1)) && a2.includes('دوباره ثبتش کنید'));
const a3 = ask({ count: 3, origin: O1, dirty: false }, { count: 5, origin: { x: 1, y: 2, frame: F1 } });
report('A: loading a job with another origin says the origin is REPLACED and names both', a3.includes('عوض می‌شود') && a3.includes(P.jobOriginFa(O1)) && a3.includes(P.jobOriginFa({ x: 1, y: 2 })));
report('A: loading the very same origin says nothing about the origin', !ask({ count: 3, origin: O1, dirty: false }, { count: 5, origin: clone(O1) }).includes('مبدأ'));
report('A: a page whose only work is a taught origin is still asked (an origin is work)', ask({ count: 0, origin: O1, dirty: false }, { count: 5, origin: null }) !== '');
report('A: unsaved changes are named: they are lost', ask({ count: 3, origin: null, dirty: true }, { count: 5, origin: null }).includes('از بین می‌روند'));
const o1 = P.jobOpenAsk('برد-۱', { count: 3, origin: O1, dirty: true });
report('A: opening a named job names the job, the origin that would be replaced or cleared, the copy kept in jobs/.kept and the unsaved changes', o1.includes('«برد-۱»') && o1.includes(P.jobOriginFa(O1)) && o1.includes('پاک می‌شود') && o1.includes('jobs/.kept') && o1.includes('از بین می‌روند'));
for (const t of [a1, a2, a3, o1]) note('ask', t);

// ---- the chip
const S0 = { booted: true, hold: '', inflight: false, op: false, failed: '', busy: false, dirty: false, savedAtFa: '' };
const ss = over => P.jobSaveStateText(Object.assign({}, S0, over));
const chips = {
  unbooted: ss({ booted: false }), failed: ss({ failed: 'سرور جواب نداد: x', dirty: true }), unread: ss({ hold: 'unread' }), decide: ss({ hold: 'decide' }), conflict: ss({ hold: 'conflict' }),
  op: ss({ op: true }), inflight: ss({ inflight: true }), busy: ss({ busy: true, dirty: true }), dirty: ss({ dirty: true }), clean: ss({ savedAtFa: '۰۸:۱۵' }), cleanNoTime: ss({}),
};
for (const [k, v] of Object.entries(chips)) note('chip ' + k, v.text);
report('A: the chip: not read yet is dim; a failed save is RED, is short (the whole reason is in its title and in the banner), says it is tried again and the page must not be closed', chips.unbooted.tone === 'dim' && chips.failed.tone === 'bad' && chips.failed.title === 'سرور جواب نداد: x' && !chips.failed.text.includes('سرور جواب نداد') && chips.failed.text.length < 90 && chips.failed.text.includes('دوباره تلاش می‌شود') && chips.failed.text.includes('صفحه را نبندید'));
report('A: the chip: each hold is RED and says autosave is OFF and that nothing is written until the operator decides', ['unread', 'decide', 'conflict'].every(k => chips[k].tone === 'bad' && chips[k].text.includes('خاموش') && chips[k].text.includes('چیزی روی دیسک نوشته نمی‌شود')));
report('A: the chip: an action running, a save out, a run in progress (waiting, not a failure), a change waiting, and clean (with and without the time) each say their own thing', chips.op.tone === 'dim' && chips.inflight.text.includes('در حال ذخیره') && chips.busy.tone === 'warn' && chips.busy.text.includes('اجرا') && chips.dirty.tone === 'warn' && chips.dirty.text.includes('خودکار ذخیره می‌شود') && chips.clean.tone === 'ok' && chips.clean.text.includes('۰۸:۱۵') && chips.cleanNoTime.tone === 'ok');
report('A: a failure outranks a hold which outranks a save out, and a run in progress says nothing when nothing changed', ss({ failed: 'x', hold: 'conflict', inflight: true }).text.includes('انجام نشد') && ss({ hold: 'unread', inflight: true, op: true }).text.includes('خاموش') && ss({ busy: true, dirty: false }).tone === 'ok');
report('A: no chip says undefined, NaN or null, and every one is Persian', Object.values(chips).every(v => !BAD_WORDS.test(v.text) && PERSIAN.test(v.text)));
// ---- the questions at the points of use, the words about Home's repeatability, the list lookup, and the cases a tidy test would skip
const RPT = vm.runInContext('JOB_REPEAT_DEFAULT', ctx);
const Oother = P.jobOriginFrameState(O1, { id: 'sh-ffffffffff', source: 'switch_home', set: true });
const Ounk = P.jobOriginFrameState({ x: 1, y: 2, frame: null }, LIVE);
const useQ = {
  otherMove: P.jobUseAsk(Oother, 'move', 'رفتن به مبدأ برد'), otherWrite: P.jobUseAsk(Oother, 'write', 'ثبت گام پنل'), unkWrite: P.jobUseAsk(Ounk, 'write', 'تأیید موقعیت R1'),
  unkMove: P.jobUseAsk(Ounk, 'move', 'x'), same: P.jobUseAsk(states.same, 'write', 'x'), unsigned: P.jobUseAsk(states.unsigned, 'move', 'x'), noLive: P.jobUseAsk(states.no_live, 'move', 'x'),
  noOrigin: P.jobUseAsk(states.no_origin, 'write', 'x'), junk: P.jobUseAsk(null, 'move', 'x'), junk2: P.jobUseAsk('x', 'write', 'x'),
};
for (const [k, v] of Object.entries(useQ)) note('use ask ' + k, v);
report('A: the page defines the question at the point of use, the words for Home\'s repeatability and the list lookup in its pure part', ['jobUseAsk', 'jobRepeatClean', 'jobListHas'].every(n => typeof P[n] === 'function') && typeof RPT === 'object');
report('A: an origin taught in another frame is asked about before a MOVE (names the frame, the action and the E-Stop) and before a WRITE (says the shift stays in the number it stores); both are questions, ending in «ادامه می‌دهید؟», and neither says anything was refused', useQ.otherMove.includes('قابی غیر از قاب فعلی') && useQ.otherMove.includes('رفتن به مبدأ برد') && useQ.otherMove.includes('E-Stop') && useQ.otherMove.trim().endsWith('دست روی E-Stop باشد.') && useQ.otherMove.includes('ادامه می‌دهید؟') && useQ.otherWrite.includes('ثبت گام پنل') && useQ.otherWrite.includes('جابه‌جایی در عدد ثبت‌شده') && !useQ.otherWrite.includes('E-Stop') && useQ.otherWrite.trim().endsWith('ادامه می‌دهید؟') && useQ.otherWrite.includes('ادامه می‌دهید؟'));
report('A: an origin with no frame (every job from before P2) is asked about before a WRITE only: the question says the frame is unknown and how to fix it; a MOVE only goes where the origin says and asks nothing', useQ.unkWrite.includes('نامعلوم') && useQ.unkWrite.includes('ثبت مبدأ') && useQ.unkWrite.includes('تأیید موقعیت R1') && useQ.unkMove === '');
report('A: nothing is asked when the frame is the same (signed or not), when no datum is in force to compare with, when there is no origin, or for a state that is not a state', ['same', 'unsigned', 'noLive', 'noOrigin', 'junk', 'junk2'].every(k => useQ[k] === ''));
const sameWords = P.jobOriginFrameState(O1, LIVE, { short: 'تکرارپذیری Home اندازه‌گیری شده (عدد در کارت فیدرها)', full: 'تکرارپذیری Home اندازه‌گیری شد.' });
const sameDefault = P.jobOriginFrameState(O1, LIVE);
report('A: «the same frame» carries the words about how closely Home repeats: «NOT measured» by default, the page\'s own words when it passes them, the default again for anything malformed, and only «same» carries them', sameDefault.caveat === RPT.short && sameDefault.caveat.includes('اندازه‌گیری نشده') && sameWords.caveat.includes('اندازه‌گیری شده') && !sameWords.caveat.includes('نشده') && ['', null, 5, [], {}, { short: '', full: 'x' }, { short: 'x' }, { short: 1, full: 'x' }].every(r => P.jobRepeatClean(r) === RPT) && states.unsigned.caveat === RPT.short && ['no_origin', 'unknown', 'no_live', 'other_changed', 'other_event', 'other_source'].every(k => states[k].caveat === ''));
report('A: a job is found in the list case-insensitively, as the server compares names; a name that is not text, an empty name and a view that is not a list find nothing', P.jobListHas({ jobs: [{ name: 'Board-A' }] }, 'board-a') && !P.jobListHas({ jobs: [{ name: 'Board-A' }] }, 'board-b') && !P.jobListHas({ jobs: [] }, 'x') && !P.jobListHas(null, 'x') && !P.jobListHas({ jobs: 'x' }, 'x') && !P.jobListHas({ jobs: [null, {}, { name: 5 }] }, 'x') && !P.jobListHas({ jobs: [{ name: 'a' }] }, '') && !P.jobListHas({ jobs: [{ name: 'a' }] }, 5));
report('A: two origins that differ only in x are different; an origin alone (no parts, nothing unsaved) is work, so it is asked before a saved job is opened and it is named; nothing at all asks nothing', !P.jobSameOrigin(O1, { x: 100.51, y: 50.25, frame: F1 }) && P.jobOpenAsk('B', { count: 0, origin: O1, dirty: false }).includes(P.jobOriginFa(O1)) && P.jobOpenAsk('B', { count: 0, origin: null, dirty: false }) === '' && P.jobReplaceAsk({ count: 0, origin: null, dirty: false }, { count: 3, origin: null }) === '');

// ---- the picker
const view = { jobs: [{ name: '<img src=x onerror=1>', bytes: 2048, modified: '2026-11-11T08:15:30Z' }, { name: 'برد-۱', bytes: 1, modified: '' }, { name: 'Last-One', bytes: 5000, modified: '2026-11-10T01:02:03Z' }], last: { exists: true, name: 'last-one' }, truncated: true };
const ph = P.jobPickHtml(view, 'BRD'.length ? 'برد-۱' : '');
report('A: the picker lists every job, with the name HTML-escaped (a name is text, never markup)', !ph.includes('<img') && ph.includes('&lt;img src=x onerror=1&gt;') && ph.includes('برد-۱') && ph.includes('Last-One'));
report('A: each button names its row by index and never by the name (a name is not code)', ['jobOpen(0)', 'jobRename(1)', 'jobDelete(2)'].every(s => ph.includes(`onclick="${s}"`)) && !/onclick="[^"]*(برد|Last|img)/.test(ph));
report('A: the current job and the last opened one are marked (case-insensitively), the size and time are Persian, and a truncated list says so', ph.includes('کار فعلی') && ph.includes('آخرین بازشده') && ph.includes('۲ KB') && ph.includes('۲۰۲۶-۱۱-۱۱ ۰۸:۱۵ UTC') && ph.includes('نامعلوم') && ph.includes('فقط بخشی از کارها'));
const emptyPick = P.jobPickHtml({ jobs: [] }, '');
report('A: an empty list says no job is saved yet and how to save one; garbage in never throws and never says undefined', emptyPick.includes('ذخیره نشده') && emptyPick.includes('ذخیره با این نام') && [null, undefined, {}, { jobs: 'x' }, { jobs: [null, {}, { name: 5 }] }].every(v => { const t = P.jobPickHtml(v, undefined); return typeof t === 'string' && !BAD_WORDS.test(t); }));
note('picker', ph.replace(/<[^>]*>/g, ' '));

// ============================== B. the block and the page read as text ==============================
const routes = uniq([...jobBlock.matchAll(/\/api\/[a-z\/-]+/g)].map(m => m[0])).sort();
const WANT_ROUTES = ['/api/job/load', '/api/job/save', '/api/jobs/delete', '/api/jobs/list', '/api/jobs/load', '/api/jobs/rename', '/api/jobs/save'];
report('B: the block names exactly seven routes and no other, none of them a motion route: ' + routes.join(', '), JSON.stringify(routes) === JSON.stringify(WANT_ROUTES));
const noComments = strip(jobBlock);
report('B: no request of the block is a bare fetch() or an api() call (api() answers with a machine state and paints it); every one goes through serverFetch', !/(^|[^A-Za-z.])fetch\(/.test(noComments.replace(/serverFetch\(/g, '')) && !/(^|[^A-Za-z])api\(/.test(noComments) && (noComments.match(/serverFetch\(/g) || []).length === 2);
const jc = (noComments.match(/async function jobCall[\s\S]*?\n\}/) || [''])[0];
const jf = (noComments.match(/async function jobFetchWorking[\s\S]*?\n\}/) || [''])[0];
report('B: both serverFetch calls pass stop = true, so a STOP or a Disarm pressed meanwhile does not abort a data save or a read (an aborted save is a half-sent body)', /jsonOr\(\(\) => null\), true\)/.test(jc) && /\}, true\);/.test(jf));
report('B: the block keeps nothing in browser storage and has one timer, the clock of autosave, started in jobStart', !/localStorage|sessionStorage|indexedDB|document\.cookie/.test(noComments) && (noComments.match(/setInterval\(/g) || []).length === 1 && /function jobStart\(\)[\s\S]*?setInterval\(jobTick, JOB_TICK_MS\)/.test(noComments) && !/setTimeout\(/.test(noComments));
report('B: the block never writes into a datum or a gantry setting (no teach of Home, no move) and calls no motion helper', !/\b(moveCameraTo|gotoBoardOrigin|jog|api|moveTo|prdStartRun|tipGo|doReset|armMachine|disarm)\(/.test(noComments));
const ids = ['jobBar', 'jobBarName', 'jobSaveState', 'jobBanner', 'jobPicker', 'jobPickList', 'jobNameInput', 'jobPickMsg', 'originFrame', 'originFrameNote', 'jobRunFrameLine'];
report('B: every id the block draws into is in the page\'s markup exactly once (and jobBar, the card around them, is styled only): ' + ids.join(', '), ids.every(i => (html.match(new RegExp(`\\sid="${i}"`, 'g')) || []).length === 1 && (i === 'jobBar' || jobBlock.includes(`'${i}'`))));
const topNames = [...code.matchAll(/^(?:async\s+)?function\s+([A-Za-z_$][\w$]*)/gm)].map(m => m[1]);
const topVars = [...code.matchAll(/^(?:const|let|var)\s+([A-Za-z_$][\w$]*)/gm)].map(m => m[1]);
report('B: no id of the block\'s markup has the name of a global function or variable of the script, and no function of the page is declared twice', ids.every(i => !topNames.includes(i) && !topVars.includes(i)) && uniq(topNames.filter((x, i) => topNames.indexOf(x) !== i)).length === 0, uniq(topNames.filter((x, i) => topNames.indexOf(x) !== i)).join(', '));
const blockNames = [...jobBlock.matchAll(/^(?:async\s+)?function\s+([A-Za-z_$][\w$]*)|^(?:const|let)\s+([A-Za-z_$][\w$]*)/gm)].map(m => m[1] || m[2]);
report('B: the block defines its names with the prefix job/JOB and nothing else but the two names the page\'s buttons always called (saveJob, loadJob)', blockNames.length > 40 && blockNames.every(n => /^(job|JOB)/.test(n) || n === 'saveJob' || n === 'loadJob'), blockNames.filter(n => !/^(job|JOB)/.test(n)).join(', '));
// The HIST block (P3, 2026-11-11: the history card) is the job block's second consumer and is pinned on its own just below: its names are the ones the card needs to replace the page's job
// after a restore of job.json, and it is read from the HIST markers, not from here.
const h0 = code.indexOf('// === HIST BEGIN ===');
const h1 = code.indexOf('// === HIST END ===');
const histBlockText = (h0 >= 0 && h1 > h0) ? code.slice(h0, h1) : '';
// The IMP block (S4, 2026-11-11: the placement-file import) is the job block's third consumer: it replaces the page's list through the job's own dirty mark and autosave, and it is
// pinned on its own just below, read from the IMP markers.
const i0 = code.indexOf('// === IMP BEGIN ===');
const i1 = code.indexOf('// === IMP END ===');
const impBlockText = (i0 >= 0 && i1 > i0) ? code.slice(i0, i1) : '';
const outsideJob = (code.slice(0, j0) + code.slice(j1)).replace(histBlockText, '').replace(impBlockText, '').replace(/\/\/[^\n]*/g, '');
const jobCalledOutside = uniq([...outsideJob.matchAll(/\b(job[A-Z][A-Za-z]*|JOB)\b/g)].map(m => m[1]).filter(n => blockNames.includes(n))).sort();
// (Before S4 `JOB` was an eighth name here: the old import cleared JOB.slot from outside. That now happens in impReplace, which the IMP block's own pin below holds to its names.)
// H3 (2026-11-11): jobRepeatNow is the eighth, deliberately: the bottom camera's status line (the BCF block, renderBcfStatus) says about Home's repeatability exactly what the Feeders card's
// origin chip says (measured or not, and on how many Resets), by calling this ONE read-only function instead of keeping a second copy of the sentence that could drift from the first.
// It reads FRM.view and changes nothing; the BCF block calls it behind a typeof test and a try, so the line still draws if the name is ever gone.
report('B: the only names of the block that code outside it uses are the eight the hooks need (jobRepeatNow is the bottom camera line\'s, read-only): ' + jobCalledOutside.join(', '),
  JSON.stringify(jobCalledOutside) === JSON.stringify(['jobFrameStateNow', 'jobOnFrameChecks', 'jobOnStatus', 'jobRenderFrame', 'jobRepeatNow', 'jobStart', 'jobTeachFrame', 'jobUseGate'].sort()));
const histUses = uniq([...histBlockText.replace(/\/\/[^\n]*/g, '').matchAll(/\b(job[A-Z][A-Za-z]*|JOB)\b/g)].map(m => m[1]).filter(n => blockNames.includes(n))).sort();
report('B: the HIST block (the history card) uses only these names of the JOB block, all of them the ones that put a saved job on the page the way «بارگذاری کار ذخیره‌شده» does and take the job bar\'s own lock: ' + histUses.join(', '),
  histBlockText !== '' && JSON.stringify(histUses) === JSON.stringify(['JOB', 'jobApply', 'jobAutosave', 'jobBannerSet', 'jobDirtyNow', 'jobFetchWorking', 'jobIdle', 'jobLabelFa', 'jobListHas', 'jobPageHasWork', 'jobPickerRefresh', 'jobReadList', 'jobRenderState', 'jobRevFromList', 'jobSnapshot', 'jobWhenFa'].sort()));
const impUses = uniq([...impBlockText.replace(/\/\/[^\n]*/g, '').matchAll(/\b(job[A-Z][A-Za-z]*|JOB)\b/g)].map(m => m[1]).filter(n => blockNames.includes(n))).sort();
report('B: the IMP block (the placement-file import) uses only these names of the JOB block: the job state, the page\'s own dirty test, the autosave\'s «send it now» and its wait, and the chip redraw: ' + impUses.join(', '),
  impBlockText !== '' && JSON.stringify(impUses) === JSON.stringify(['JOB', 'jobDirtyNow', 'jobFlushSoon', 'jobIdle', 'jobPageHasWork', 'jobRenderState', 'jobRunLiveNow'].sort()));
const fn = name => (code.match(new RegExp(`(?:async )?function ${name}\\([^)]*\\) \\{[\\s\\S]*?\\n\\}`)) || [''])[0];
const teach = fn('teachBoardOrigin');
report('B: teachBoardOrigin keeps its confirm (before anything is changed) and stores the frame beside the origin', teach.indexOf('confirm(') > 0 && teach.indexOf('confirm(') < teach.indexOf('boardOrigin = {') && /boardOrigin = \{ x: \+machineState\.x, y: \+machineState\.y, frame: jobTeachFrame\(\) \}/.test(teach));
const gateBefore = (name, gate, later) => { const t = fn(name); const a = t.indexOf(gate), b = t.indexOf(later); return a > 0 && b > a; };
report('B: the origin is asked about where it is USED: jobUseGate is called at five places that move the gantry from it and eight that store a number worked out from it (original four + bmApply, confirmSelectedWithNozzle, shiftBoardFromSelected, boardScanRun)', (outsideJob.match(/jobUseGate\('move'/g) || []).length === 5 && (outsideJob.match(/jobUseGate\('write'/g) || []).length === 8 && /!fromRunner && !jobUseGate\('move'/.test(outsideJob));
report('B: at the call sites the question comes BEFORE the request or the stored number: go to the origin, move the camera to a part, confirm a position, teach the pitch, and the four new scan/match/nozzle writes', gateBefore('gotoBoardOrigin', "jobUseGate('move'", 'api(') && gateBefore('moveCameraToComponent', "jobUseGate('move'", 'moveCameraTo(') && gateBefore('confirmSelectedPosition', "jobUseGate('write'", 'machineToBoard(') && gateBefore('teachPitch', "jobUseGate('write'", 'machineToBoard(') && gateBefore('bmApply', "jobUseGate('write'", 'machineToBoard(') && gateBefore('confirmSelectedWithNozzle', "jobUseGate('write'", 'machineToBoard(') && gateBefore('shiftBoardFromSelected', "jobUseGate('write'", 'machineToBoard(') && gateBefore('boardScanRun', "jobUseGate('write'", 'machineToBoard('));
report('B: updateUI tells the block when the status says the datum changed, in a try (a failure there never stops the status)', /machineState = s;\s*\n\s*try \{ jobOnStatus\(s\); \} catch \(e\) \{\}/.test(code));
report('B: refreshPlacement redraws the frame chip; boot starts the block after the first status answer, inside a try, not awaited', /function refreshPlacement\(\) \{[\s\S]*?jobRenderFrame\(\);\s*\n\}/.test(code) && /prdReadModes\(\);[^\n]*\n[^\n]*\n[^\n]*\n\s*try \{ jobStart\(\); \} catch \(e\) \{ console\.warn\('jobStart', e\); \}/.test(fn('boot')));
// S4: the import is a preview first. Reading the file changes nothing (the job open stays the job open if the operator cancels); the name and the slot change WHEN THE LIST DOES, in impReplace.
report('B: importing a CSV forgets which named job the page had open, when the import is applied (impReplace), and not when the file is merely read (processCSVFile)',
  /components = parsed;[\s\S]*?jobName = IMP\.name;\s*\n\s*JOB\.slot = '';/.test(fn('impReplace')) && fn('processCSVFile').length > 50 && !/jobName\s*=|JOB\.slot\s*=/.test(fn('processCSVFile')));
report('B: the run question names a frame that is not the one in force (state «other» only, in a try, never a refusal)', /function prdConfirmText[\s\S]*?const fs = jobFrameStateNow\(\); if \(fs\.state === 'other'\) lines\.push\('', fs\.text\);[\s\S]*?\n\}/.test(code));
report('B: the old save/load code is gone: there is one saveJob and one loadJob, both in the block', (code.match(/async function saveJob\(/g) || []).length === 1 && (code.match(/async function loadJob\(/g) || []).length === 1 && jobBlock.includes('async function saveJob(') && jobBlock.includes('async function loadJob('));
report('B: the buttons of the page still call saveJob() and loadJob(), and the picker button and the save-as button call the block', ['onclick="saveJob()"', 'onclick="loadJob()"', 'onclick="jobPickerToggle()"', 'onclick="jobSaveAs()"'].every(s => html.includes(s)));

// every job_ code the SERVER can answer with has a Persian sentence in the page's REFUSAL_CODE_FA (read as the first of the two tables)
const tableText = name => { const i = html.indexOf('const ' + name + ' = {'); const j = html.indexOf('\n};', i); return i < 0 || j < 0 ? '' : html.slice(i, j); };
const refusal = Object.fromEntries([...tableText('REFUSAL_CODE_FA').matchAll(/^  (job_[a-z0-9_]+): '(.*)',$/gm)].map(m => [m[1], m[2]]));
// the codes of a refusal: `code = "job_x"` (a result's code) or `.code = "job_x"` in the store, as the job functions set them (the answers' `kind = "job_list"` and the like are not codes)
const serverCodes = uniq([...serverText.matchAll(/\bcode\s*=\s*"(job_[a-z0-9_]+)"/g)].map(m => m[1])).sort();
report('B: the server\'s job codes are read from its text and the page has a Persian sentence for each, and for none the server does not use: ' + serverCodes.join(', '),
  serverCodes.length >= 13 && serverCodes.every(c => PERSIAN.test(refusal[c] || '')) && Object.keys(refusal).every(c => serverCodes.includes(c)), serverCodes.filter(c => !refusal[c]).join(', '));
// H2 fix round (2026-11-11): the same codes, read from the server, are the ones docs/CYCLE-DATA.md lists under «Refusal codes» of the placement job routes. A new code (job_working_missing_copy, which H2 added) that
// the document does not name is a statement wider than the document: a reader who trusts «no file is {}» or the list does not expect the refusal. Both directions.
const cycleDataDoc = readFileSync(join(here, '..', 'docs', 'CYCLE-DATA.md'), 'utf8').replace(/^\uFEFF/, '');
const docJobPara = cycleDataDoc.split(/\n\s*\n/).find(par => par.startsWith('**Refusal codes**') && par.includes('`job_name_invalid`')) || '';
const docJobCodes = uniq([...docJobPara.matchAll(/`(job_[a-z0-9_]+)`/g)].map(m => m[1])).sort();
report('B: docs/CYCLE-DATA.md lists, under the job routes\' «Refusal codes», every job_ code the server answers with and none it does not: ' + docJobCodes.join(', '),
  docJobCodes.length > 0 && isDeepStrictEqual(docJobCodes, serverCodes), 'server only: ' + serverCodes.filter(c => !docJobCodes.includes(c)).join(', ') + '; document only: ' + docJobCodes.filter(c => !serverCodes.includes(c)).join(', '));
const docLoadRow = cycleDataDoc.split('\n').find(l => l.startsWith('| `GET /api/job/load`')) || '';
report('B: the document\'s row for GET /api/job/load names the missing-with-a-copy refusal (job_working_missing_copy) and no longer says a missing file is `{}` «as it always was» without it', docLoadRow.includes('job_working_missing_copy') && !/no file is `\{\}` as it always was/.test(docLoadRow));
report('B: no job refusal sentence says undefined, and each says what was left as it was or what to do next', Object.values(refusal).every(t => !BAD_WORDS.test(t) && t.length > 60));
report('B: the refusals that stop a write say the file on disk was left as it was, and the two that are about a name say what a name may hold', ['job_not_json', 'job_not_object', 'job_changed_elsewhere', 'job_write_failed'].every(c => /همان‌طور که بود|دست نخورد|تغییر نکرد|چیزی نوشته نشد|جای|نوشته نشد/.test(refusal[c])) && refusal.job_name_invalid.includes('۶۰') && refusal.job_name_invalid.includes('نیم‌فاصله'));
report('B: job_changed_elsewhere names both ways out (load the disk\'s copy, or write this page\'s after the disk\'s is kept in jobs/.kept, and not at all when it cannot be kept) and that autosave stopped', ['بارگذاری نسخهٔ دیسک', 'جایگزینی با نسخهٔ این صفحه', 'jobs/.kept', 'چیزی نوشته نمی‌شود', 'ذخیرهٔ خودکار خاموش'].every(s => refusal.job_changed_elsewhere.includes(s)));
for (const [c, t] of Object.entries(refusal)) note('refusal ' + c, t);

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
const textOf = m => String(m).replace(/<[^>]*>/g, '').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&amp;/g, '&');

// ---- the fake server's job store: the working copy (job.json), the named jobs, the last one opened. It models what the PowerShell store answers, in the shapes it answers them.
function makeServer() {
  const S = { work: null, jobs: new Map(), last: null, calls: [], saveQueue: [], saveDefault: 'ok', listMode: 'ok', loadMode: 'ok', listHoldOnce: false, kept: [], conflicts: 0 };
  const lc = n => String(n).toLowerCase();
  const refuse = (why, c, extra) => ({ body: Object.assign({ error: why, code: c, last: 'REFUSED: ' + why }, extra || {}) });
  const validName = n => typeof n === 'string' && /^[\p{L}\p{Nd}][\p{L}\p{M}\p{Nd}‌ _.()\-]{0,59}$/u.test(n) && !n.includes('..') && !/[ .]$/.test(n);
  const text = o => (typeof o === 'string' ? o : JSON.stringify(o));
  S.putWork = o => { const t = text(o); S.work = { text: t, rev: sha(t) }; return S.work.rev; };
  S.putJob = (name, o) => { S.jobs.set(lc(name), { name, text: text(o) }); };
  S.workObj = () => (S.work ? JSON.parse(S.work.text) : null);
  S.held = t => [...S.jobs.values()].some(j => j.text === t);
  S.saves = () => S.calls.filter(c => c.path === '/api/job/save');
  S.handle = r => {
    S.calls.push({ method: r.method, path: r.path, query: r.query, body: r.body });
    const q = r.query || {};
    if (r.path === '/api/jobs/list') {
      if (S.listMode === 'throw') return { throws: true };
      if (S.listMode === 'garbage') return { garbage: true };
      if (S.listMode === 'refuse') return refuse('The jobs folder cannot be read', 'job_unreadable');
      const jobs = [...S.jobs.values()].map(j => ({ name: j.name, bytes: Buffer.byteLength(j.text), modified: '2026-11-11T08:15:30.0000000Z' }));
      const w = S.work ? { exists: true, bytes: Buffer.byteLength(S.work.text), modified: '2026-11-11T08:15:30.0000000Z', rev: S.work.rev, problem: '' } : { exists: false, bytes: 0, modified: '', rev: '', problem: '' };
      const out = { body: { kind: 'job_list', jobs, count: jobs.length, truncated: false, last: S.last ? { name: S.last, at: '2026-11-11T08:15:30.0000000Z', how: 'open', exists: S.jobs.has(lc(S.last)) } : null, working: w, limits: { max_bytes: 8388608, max_jobs: 200, name_max: 60 }, dir: 'jobs', kept_dir: 'jobs/.kept' } };
      if (S.listHoldOnce) { out.hold = true; S.listHoldOnce = false; }
      return out;
    }
    if (r.path === '/api/job/load') {
      if (S.loadMode === 'throw') return { throws: true };
      if (S.loadMode === 'refuse') return refuse('The working job (job.json) cannot be used: Job is not valid JSON', 'job_working_unusable');
      if (S.loadMode === 'locked') return refuse('The working job (job.json) could not be read: the file is locked', 'job_unreadable');
      // H2 (2026-11-11): no working slot, but a copy of it beside where it was (job.json.bak, a kept job.json.unreadable-*, or versions in data-history/job.json): refused, not answered {}.
      if (S.loadMode === 'missing_copy') return refuse('The working job (job.json) is missing, but job.json.bak and 2 earlier versions in data-history/job.json are there. It was not answered as an empty job and nothing was written. History -> restore is the way back, or open a saved job', 'job_working_missing_copy');
      if (!S.work) return { body: {} };
      return { body: JSON.parse(S.work.text), headers: { 'X-Job-Rev': S.work.rev } };
    }
    if (r.path === '/api/job/save' && r.method === 'POST') {
      const next = S.saveQueue.length ? S.saveQueue.shift() : S.saveDefault;
      if (next === 'throw') return { throws: true };
      if (next === 'garbage') return { garbage: true };
      if (next && typeof next === 'object' && next.refuse) return refuse(next.why || 'refused', next.refuse, next.extra);
      let parsed = null;
      try { parsed = JSON.parse(r.body); } catch (e) { return refuse('Job is not valid JSON', 'job_not_json'); }
      if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) return refuse('The job is not a JSON object', 'job_not_object');
      const base = q.base || '';
      if (base !== '' && base !== 'none' && !/^[0-9a-f]{64}$/.test(base)) return refuse('The base revision is not a SHA-256', 'job_base_invalid');
      if (base !== '' && q.force !== '1') {
        const same = base === 'none' ? !S.work : (!S.work || S.work.rev === base);
        if (!same) { S.conflicts++; return refuse('The working job on disk is not the one this page last read or wrote: another window saved it', 'job_changed_elsewhere', { current_rev: S.work ? S.work.rev : '' }); }
      }
      // a forced replace keeps what it displaces first (the server's keepDisplaced): not for an empty job or one a named job holds, and when the copy cannot be made nothing is written
      let kept = '';
      if (q.force === '1' && S.work && S.work.text.length > 2 && !S.held(S.work.text)) {
        if (S.keepFails) return refuse('The disk\'s working job could not be kept first (jobs/.kept)', 'job_keep_failed');
        S.kept.push(S.work.text); kept = 'jobs/.kept/working.forced-over-' + S.kept.length + '.json';
      }
      S.putWork(r.body);
      const out = { body: { success: true, kind: 'job_save', rev: S.work.rev, bytes: Buffer.byteLength(r.body), modified: '2026-11-11T08:15:31.0000000Z', kept } };
      if (next === 'storeThenThrow') return { throws: true };
      if (next === 'hold') out.hold = true;
      return out;
    }
    if (r.path === '/api/jobs/save' && r.method === 'POST') {
      if (!validName(q.name)) return refuse('The job name may hold only letters, digits, space, - _ . ( ) and the Persian half-space', 'job_name_invalid', { name: q.name || '' });
      const hit = S.jobs.get(lc(q.name));
      if (hit && q.overwrite !== '1') return refuse('A job named ' + hit.name + ' already exists', 'job_exists', { name: hit.name });
      if (S.saveAsMode === 'refuse') return refuse('The job could not be written: disk full', 'job_write_failed');
      const nm = hit ? hit.name : q.name;
      S.jobs.set(lc(nm), { name: nm, text: r.body });
      // saveAsMode 'working_fail': the named file is written and the working slot is not (the server's working_ok = false)
      const wf = S.saveAsMode === 'working_fail';
      if (!wf) S.putWork(r.body);
      S.last = nm;
      return { body: { success: true, kind: 'job_save_named', name: nm, rev: sha(r.body), bytes: Buffer.byteLength(r.body), modified: '2026-11-11T08:15:31.0000000Z', working_ok: !wf, working_why: wf ? 'The working job could not be written: the file is locked' : '' } };
    }
    if (r.path === '/api/jobs/load' && r.method === 'POST') {
      const hit = S.jobs.get(lc(q.name || ''));
      if (!hit) return refuse('There is no job named ' + (q.name || ''), 'job_not_found', { name: q.name || '' });
      let kept = '';
      if (S.work && S.work.text.length > 2 && !S.held(S.work.text)) { S.kept.push(S.work.text); kept = 'jobs/.kept/working.replaced-' + S.kept.length + '.json'; }
      S.putWork(hit.text);
      S.last = hit.name;
      return { body: { success: true, kind: 'job_load', name: hit.name, rev: S.work.rev, bytes: Buffer.byteLength(hit.text), kept, job: JSON.parse(hit.text) } };
    }
    if (r.path === '/api/jobs/rename' && r.method === 'POST') {
      if (!validName(q.from) || !validName(q.to)) return refuse('The job name may hold only letters, digits, space, - _ . ( ) and the Persian half-space', 'job_name_invalid', { name: q.to || '', from: q.from || '' });
      const src = S.jobs.get(lc(q.from));
      if (!src) return refuse('There is no job named ' + q.from, 'job_not_found', { name: q.to, from: q.from });
      const dst = S.jobs.get(lc(q.to));
      if (dst && dst !== src) return refuse('A job named ' + dst.name + ' already exists', 'job_exists', { name: q.to, from: q.from });
      S.jobs.delete(lc(src.name));
      S.jobs.set(lc(q.to), { name: q.to, text: src.text });
      if (S.last && lc(S.last) === lc(src.name)) S.last = q.to;
      return { body: { success: true, kind: 'job_rename', name: q.to, from: src.name } };
    }
    if (r.path === '/api/jobs/delete' && r.method === 'POST') {
      const hit = S.jobs.get(lc(q.name || ''));
      if (!hit) return refuse('There is no job named ' + (q.name || ''), 'job_not_found', { name: q.name || '' });
      S.kept.push(hit.text);
      S.jobs.delete(lc(hit.name));
      if (S.last && lc(S.last) === lc(hit.name)) S.last = null;
      return { body: { success: true, kind: 'job_delete', name: hit.name, kept: 'jobs/.kept/' + hit.name + '.deleted-1.json', kept_bak: '' } };
    }
    return refuse('Unknown job route', 'job_not_found');
  };
  return S;
}

async function bootPage(opts) {
  opts = opts || {};
  const server = opts.server || makeServer();
  const clock = { now: 9_000_000, timers: new Map(), nextId: 1 };
  const requests = [];
  const errors = [];
  const rules = [];
  const held = [];
  const confirms = [];
  const alerts = [];
  const prompts = [];
  const answers = [];
  const answer = { value: true };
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
  const mkResponse = out => ({
    ok: out.httpOk !== false, status: out.httpOk === false ? 500 : 200,
    headers: { get: k => { const h = out.headers || {}; const key = Object.keys(h).find(x => x.toLowerCase() === String(k).toLowerCase()); return key === undefined ? null : h[key]; } },
    json: out.garbage ? async () => { throw new SyntaxError('Unexpected token < in JSON'); } : async () => clone(out.body),
    text: async () => JSON.stringify(out.body),
  });
  const deliver = (out, o) => new Promise((res, rej) => {
    const sig = o.signal;
    const abort = () => rej(new DOMException('The operation was aborted.', 'AbortError'));
    if (sig) { if (sig.aborted) return abort(); sig.addEventListener('abort', abort, { once: true }); }
    if (out.throws) return rej(new TypeError('Failed to fetch'));
    if (out.hold) { held.push(() => res(mkResponse(out))); return; }
    res(mkResponse(out));
  });
  rules.push({ match: r => r.path.startsWith('/api/job'), reply: r => server.handle(r), once: false });
  const fetch = (url, o) => {
    o = o || {};
    const u = new URL(String(url), 'http://localhost:8080');
    const r = { method: (o.method || 'GET').toUpperCase(), origin: u.host, path: u.pathname, search: u.search, query: Object.fromEntries(u.searchParams),
      body: o.body === undefined ? null : String(o.body), at: clock.now };
    requests.push(r);
    const i = rules.findIndex(x => x.match(r));
    let out;
    if (i >= 0) { const rule = rules[i]; if (rule.once) rules.splice(i, 1); out = rule.reply(r); }
    else if (r.origin !== 'localhost:8080') out = { throws: true };
    else if (r.path === '/api/run/status' && r.method === 'GET') out = { body: runStatus };
    else out = { body: status };
    return deliver(out, o);
  };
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
    prompt: (m, d) => { prompts.push([String(m), d]); return prompts.queue && prompts.queue.length ? prompts.queue.shift() : null; },
    addEventListener: (type, fn) => { listeners.window.push([type, fn]); }, removeEventListener() {},
    FileReader: class { readAsText() {} },
    console: { log() {}, info() {}, warn() {}, error() {} },
    AbortController, AbortSignal, DOMException, URLSearchParams, queueMicrotask,
  };
  prompts.queue = [];
  sandbox.window = sandbox;
  const vctx = vm.createContext(sandbox);
  sandbox.__now = () => clock.now;
  // the page's clock is the fake one for `new Date()` too (saved_at, taught_at), not only for Date.now()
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
  return {
    requests, errors, rules, clock, settle, advance, document, confirms, alerts, prompts, answers, answer, status, server, listeners,
    page: expr => vm.runInContext(expr, vctx),
    release: () => held.splice(0).forEach(f => f()),
    pendingHeld: () => held.length,
    off: () => process.off('unhandledRejection', onRejection),
    el: id => document.getElementById(id),
    text: id => String(document.getElementById(id).textContent),
    markup: id => String(document.getElementById(id).innerHTML),
    cls: id => String(document.getElementById(id).className || ''),
    display: id => document.getElementById(id).style.display,
  };
}

const COMP = (ref, i) => ({ ref, val: '10k', pkg: '0603', x: 10 + i, y: 20 + i, rot: 0, side: 'top', feeder: 1, nozzle: 1, verified: false, skip: false });
const JOB_A = over => Object.assign({
  saved_at: '2026-11-11T08:15:30.000Z', name: 'board-a.csv', slot: '',
  board_origin: { x: 100.5, y: 50.25, frame: { datum_id: 'sh-0123456789', datum_source: 'switch_home', taught_at: '2026-11-10T09:00:00.000Z' } },
  flip_x: false, flip_y: true, panel: { cols: 1, rows: 1, pitch_x: 0, pitch_y: 0, skip: [] }, fiducials: { mode: 'panel', tol_mm: 0.3, marks: [null, null] },
  components: [COMP('R1', 0), COMP('R2', 1), COMP('C1', 2)],
}, over || {});
const saves = (h, from) => h.requests.slice(from || 0).filter(r => r.method === 'POST' && r.path === '/api/job/save');
const jobReqs = (h, from) => h.requests.slice(from || 0).filter(r => r.path.startsWith('/api/job'));
const jobPosts = (h, from) => jobReqs(h, from).filter(r => r.method === 'POST');
const snapShown = (h, tag) => { for (const id of ['jobSaveState', 'jobBanner', 'jobPickMsg', 'originFrame', 'originFrameNote', 'jobRunFrameLine', 'jobBarName']) note(`${tag} #${id}`, h.text(id)); };
const compsNow = h => JSON.parse(h.page('JSON.stringify(components)'));
const originNow = h => JSON.parse(h.page('JSON.stringify(boardOrigin)'));
const bodyOf = r => JSON.parse(r.body);
const errText = h => h.errors.map(e => String((e && e.stack) || e)).slice(0, 2).join(' | ');
const mutate = (h, js) => h.page(js);
const LIVE_FRAME = { datum_id: 'sh-0123456789', datum_source: 'switch_home' };
const allSessions = [];
const open = async opts => { const h = await bootPage(opts); allSessions.push(h); return h; };

try {
  // ---------- C1. boot with no file anywhere
  {
    const h = await open();
    report('C1 boot with no job on the server: the page boots with no error', h.errors.length === 0, errText(h));
    const rq = jobReqs(h);
    report('C1 ... the page read the list, then the working copy, and sent no write', rq.length === 2 && rq[0].path === '/api/jobs/list' && rq[1].path === '/api/job/load' && rq.every(r => r.method === 'GET'), rq.map(r => r.method + ' ' + r.path).join(' '));
    report('C1 ... autosave is on after the read (booted, no hold) and the page says it matches the disk', h.page('JOB.booted') === true && h.page('JOB.hold') === '' && h.text('jobSaveState').includes('مطابق دیسک') && h.cls('jobSaveState').includes('job-ok'));
    report('C1 ... the page knows the disk holds no working file (base would be «none»)', h.page('JOB.rev') === 'none');
    snapShown(h, 'C1');
    await h.advance(12000);
    report('C1 ... an empty page sends no save in 12 s (it can never overwrite a saved job with nothing)', saves(h).length === 0 && jobPosts(h).length === 0);
    mutate(h, "components.push(" + JSON.stringify(COMP('R9', 9)) + "); refreshPlacement();");
    await h.advance(3500);
    report('C1 ... the first change is saved, with base=none (the page saw no file), kind=auto, and the body holds the job', saves(h).length === 1 && saves(h)[0].query.base === 'none' && saves(h)[0].query.kind === 'auto' && bodyOf(saves(h)[0]).components.length === 1 && bodyOf(saves(h)[0]).components[0].ref === 'R9');
    report('C1 ... after it the page says saved and holds the revision the server gave', h.text('jobSaveState').includes('ذخیره‌شده') && h.page('JOB.rev') === h.server.work.rev);
    h.off();
  }

  // ---------- C2. boot with a working job
  {
    const srv = makeServer();
    srv.putWork(JOB_A());
    const h = await open({ server: srv });
    report('C2 boot with a working job: it is put back (the components, the name, the origin with its frame, the flips)', h.errors.length === 0 && compsNow(h).length === 3 && compsNow(h)[0].ref === 'R1' && h.page('jobName') === 'board-a.csv' && JSON.stringify(originNow(h)) === JSON.stringify(JOB_A().board_origin) && h.page("document.getElementById('flipY').checked") === true, errText(h));
    const ban = h.text('jobBanner');
    report('C2 ... the banner says it was loaded by itself, whose job, when it was saved and the frame state, in Persian', ban.includes('آخرین کار بارگذاری شد') && ban.includes('board-a.csv') && ban.includes('۲۰۲۶-۱۱-۱۱ ۰۸:۱۵') && ban.includes('مرجع: همان قاب') && h.display('jobBanner') === '' && h.cls('jobBanner').includes('job-ok'), ban);
    report('C2 ... the origin card says «مرجع: همان قاب» (the frame in force is the frame it was taught in)', h.text('originFrame') === 'مرجع: همان قاب' && h.cls('originFrame').includes('job-ok'));
    report('C2 ... the page asks nothing and sends nothing but two reads; a job read is not a change, so nothing is saved in 12 s', jobReqs(h).length === 2 && h.confirms.length === 0 && (await h.advance(12000), saves(h).length === 0));
    const revRead = srv.work.rev;
    report('C2 ... the page knows the revision it read (from the X-Job-Rev header: the SHA-256 of the file)', h.page('JOB.rev') === revRead && revRead === sha(JSON.stringify(JOB_A())));
    mutate(h, 'components[0].feeder = 7; refreshPlacement();');
    await h.advance(3500);
    report('C2 ... and the next save carries exactly that revision as its base (it can only overwrite what it read)', saves(h).length === 1 && saves(h)[0].query.base === revRead);
    snapShown(h, 'C2');
    h.off();
  }

  // ---------- C3. the origin was taught in another frame
  {
    const srv = makeServer();
    srv.putWork(JOB_A({ board_origin: { x: 100.5, y: 50.25, frame: { datum_id: 'sh-aaaaaaaaaa', datum_source: 'switch_home', taught_at: '2026-11-09T09:00:00.000Z' } } }));
    const h = await open({ server: srv });
    const ban = h.text('jobBanner');
    report('C3 an origin taught in ANOTHER frame: the job loads (never refused), the origin is kept as it was (not shifted, not cleared), and it is shown in red', h.errors.length === 0 && compsNow(h).length === 3 && originNow(h).x === 100.5 && originNow(h).y === 50.25 && h.cls('jobBanner').includes('job-bad') && ban.includes('قاب دیگر') && ban.includes('⚠') && ban.includes('جابه‌جا یا اصلاح نشد'), ban);
    report('C3 ... the origin card has the red chip and the sentence, and the run card has its line (the run plan has no field for it, so the page says it)', h.text('originFrame') === 'مرجع: قاب دیگر' && h.cls('originFrame').includes('job-bad') && h.text('originFrameNote').includes('قابی غیر از قاب فعلی') && h.text('jobRunFrameLine').includes('مرجع مبدأ برد: قاب دیگر') && h.cls('jobRunFrameLine').includes('job-bad'));
    const confirmText = h.page("prdConfirmText({ mode: 'air', placements: [], batches: [], skipped: [] }, { warnings: [] })");
    report('C3 ... the start question of a run carries the warning, as a line and not as a refusal', confirmText.includes('قابی غیر از قاب فعلی') && confirmText.includes('اجرا هم رد نشد'));
    report('C3 ... and nothing was sent but the two reads', jobReqs(h).length === 2 && jobPosts(h).length === 0);
    snapShown(h, 'C3');
    // the frame in force changes under the page (a Reset into the frame the origin was taught in): the chip follows, with no request of its own
    h.status.datum_id = 'sh-aaaaaaaaaa';
    await h.advance(2500);
    report('C3 ... when the frame in force becomes the one the origin was taught in, the chip, the banner and the run line follow by themselves, and the start question loses the warning', h.text('originFrame') === 'مرجع: همان قاب' && h.cls('originFrame').includes('job-ok') && h.text('jobBanner').includes('مرجع: همان قاب') && !h.page("prdConfirmText({ mode: 'air', placements: [], batches: [], skipped: [] }, { warnings: [] })").includes('قابی غیر از قاب فعلی'));
    h.status.datum_set = false; h.status.datum_id = '';
    await h.advance(2500);
    report('C3 ... with no datum in force the BANNER is neutral (grey, «Home نشده؛ قابل مقایسه نیست»): not the green of «all is well» and not the red of «another frame»', h.cls('jobBanner').includes('job-dim') && !h.cls('jobBanner').includes('job-ok') && !h.cls('jobBanner').includes('job-bad') && h.text('jobBanner').includes('Home نشده'));
    report('C3 ... with no datum in force the chip says nothing can be compared (Home not done), and does not say «another frame»', h.text('originFrame').includes('Home نشده') && h.cls('originFrame').includes('job-dim') && !h.text('jobBanner').includes('قاب دیگر') && !h.page("prdConfirmText({ mode: 'air', placements: [], batches: [], skipped: [] }, { warnings: [] })").includes('قابی غیر از قاب فعلی'));
    snapShown(h, 'C3b');
    h.off();
  }

  // ---------- C4. an old job with no frame in its origin, and one with no origin
  {
    const srv = makeServer();
    srv.putWork(JOB_A({ board_origin: { x: 100.5, y: 50.25 } }));
    const h = await open({ server: srv });
    report('C4 an old job (origin with no frame): it loads, and the origin card and the banner say «مرجع نامعلوم»', h.errors.length === 0 && originNow(h).x === 100.5 && h.text('originFrame') === 'مرجع نامعلوم' && h.cls('originFrame').includes('job-warn') && h.text('jobBanner').includes('مرجع: نامعلوم') && h.text('originFrameNote').startsWith('مرجع نامعلوم'), h.text('jobBanner'));
    report('C4 ... the page did not invent a frame for it: the origin it holds still has none, and nothing was saved', originNow(h).frame === null && saves(h).length === 0);
    snapShown(h, 'C4');
    h.off();
    const srv2 = makeServer();
    srv2.putWork(JOB_A({ board_origin: null }));
    const h2 = await open({ server: srv2 });
    report('C4 a job with no origin: no chip, no frame sentence, and the banner says there is no origin', h2.errors.length === 0 && h2.page('boardOrigin') === null && h2.text('originFrame') === '' && h2.text('originFrameNote') === '' && h2.text('jobRunFrameLine') === '' && h2.text('jobBanner').includes('مبدأ ندارد'));
    h2.off();
    const srv3 = makeServer();
    const legacy = JOB_A(); delete legacy.slot; delete legacy.panel; delete legacy.fiducials; delete legacy.board_origin.frame;
    srv3.putWork(legacy);
    const h3 = await open({ server: srv3 });
    report('C4 a job from before panels, fiducials and slots (those fields absent): one board, no marks, no slot, and it loads', h3.errors.length === 0 && compsNow(h3).length === 3 && h3.page('panel.cols') === 1 && h3.page('fiducials.marks.length') === 2 && h3.page('JOB.slot') === '', errText(h3));
    h3.off();
  }

  // ---------- C5. autosave: debounce, one in flight, failures
  {
    const srv = makeServer();
    srv.putWork(JOB_A());
    const h = await open({ server: srv });
    const n0 = saves(h).length;
    mutate(h, 'components[0].feeder = 5; refreshPlacement();');
    await h.advance(1000);
    report('C5 autosave: a change is NOT sent before it has been still for 1.5 s', saves(h, 0).length === n0);
    mutate(h, 'components[1].feeder = 6; refreshPlacement();');
    await h.advance(1000);
    report('C5 ... a second change resets the wait: still nothing 1 s after it', saves(h).length === n0);
    await h.advance(2500);
    report('C5 ... after the quiet time ONE request goes, carrying both changes, as kind=auto', saves(h).length === n0 + 1 && bodyOf(saves(h)[0]).components[0].feeder === 5 && bodyOf(saves(h)[0]).components[1].feeder === 6 && saves(h)[0].query.kind === 'auto');
    report('C5 ... and the disk has it, the page says saved, and no more is sent while nothing changes', JSON.parse(srv.work.text).components[1].feeder === 6 && h.text('jobSaveState').includes('ذخیره‌شده') && (await h.advance(10000), saves(h).length === n0 + 1));
    // one request in flight
    srv.saveQueue.push('hold');
    mutate(h, 'components[0].feeder = 8; refreshPlacement();');
    await h.advance(3000);
    const sent = saves(h).length;
    report('C5 one in flight: while a save is out the chip says «در حال ذخیره»', sent === n0 + 2 && h.text('jobSaveState').includes('در حال ذخیره') && h.page('JOB.inflight') === true);
    mutate(h, 'components[0].feeder = 9; refreshPlacement();');
    await h.advance(20000);
    report('C5 ... and no second request goes on top of it, however long the answer takes', saves(h).length === sent);
    h.release();
    await h.advance(200);
    report('C5 ... when the answer comes the page is NOT yet clean (a change was made meanwhile): nothing is sent at once, the chip does not say saved', h.page('JOB.inflight') === false && saves(h).length === sent && !h.cls('jobSaveState').includes('job-ok'));
    await h.advance(3000);
    report('C5 ... the next request goes after its own quiet time, carries the change, and its base is the revision of the PREVIOUS request\'s body (the page chains its own writes), and the page ends clean', saves(h).length === sent + 1 && bodyOf(saves(h)[sent]).components[0].feeder === 9 && saves(h)[sent].query.base === sha(saves(h)[sent - 1].body) && JSON.parse(srv.work.text).components[0].feeder === 9 && h.cls('jobSaveState').includes('job-ok'));
    snapShown(h, 'C5');
    h.off();
  }

  // ---------- C6. every kind of failure is shown, retried with a longer wait, and ends
  {
    const srv = makeServer();
    srv.putWork(JOB_A());
    const h = await open({ server: srv });
    const n0 = saves(h).length;
    srv.saveDefault = { refuse: 'job_write_failed', why: 'The working job could not be written: disk full' };
    mutate(h, 'components[0].feeder = 5; refreshPlacement();');
    await h.advance(3000);
    const chip = h.text('jobSaveState');
    report('C6 a save the server refuses is SHOWN: the chip is red, short, says it is tried again; the reason is in the chip\'s title and in the banner under the bar; the page is NOT clean', saves(h).length === n0 + 1 && h.cls('jobSaveState').includes('job-bad') && chip.includes('ذخیرهٔ خودکار انجام نشد') && chip.includes('دوباره تلاش می‌شود') && !chip.includes('disk full') && String(h.el('jobSaveState').title).includes('disk full') && h.cls('jobBanner').includes('job-bad') && h.text('jobBanner').includes('disk full') && h.display('jobBanner') === '' && h.page('JOB.failed') !== '' && h.page('JOB.hold') === '');
    report('C6 ... it is not silent: a line in the action log and a toast (the page\'s own refusal toast), both with the reason', h.text('jobLogBox').includes('ذخیرهٔ خودکار انجام نشد') && h.text('jobLogBox').includes('disk full') && h.text('refusalToast').includes('disk full') && h.page('JOB.failCount') === 1);
    h.el('refusalToast').textContent = '';
    await h.advance(3500);
    report('C6 ... it waits (5 s) before the second try, not a loop', saves(h).length === n0 + 1);
    await h.advance(3000);
    report('C6 ... then tries again at +5 s, and the wait doubles (10 s): nothing 8.5 s after that try, the third at 10 s', saves(h).length === n0 + 2 && (await h.advance(6000), saves(h).length === n0 + 2) && (await h.advance(3000), saves(h).length === n0 + 3));
    report('C6 ... the same failure is not announced again and again (three attempts: one line in the log, no new toast; the chip stays red)', h.page('JOB.failCount') === 3 && h.page('JOB.retryMs') === 40000 && (h.text('jobLogBox').match(/ذخیرهٔ خودکار انجام نشد/g) || []).length === 1 && h.text('refusalToast') === '' && h.cls('jobSaveState').includes('job-bad'));
    srv.saveDefault = 'ok';
    await h.advance(41000);
    report('C6 ... when the server works again the save goes through, the chip is green, the failure state is cleared, and the log says autosave works again', JSON.parse(srv.work.text).components[0].feeder === 5 && h.cls('jobSaveState').includes('job-ok') && h.page('JOB.failed') === '' && h.page('JOB.failCount') === 0 && h.page('JOB.retryMs') === 5000 && h.text('jobLogBox').includes('دوباره کار کرد'));
    report('C6 ... and the failure banner goes with the failure: the line it had replaced (the one of the boot read) is back, never a blank banner and never the failure left standing', h.page('JOB.banner && JOB.banner.type') === 'loaded' && !h.page('!!(JOB.banner && JOB.banner.failure)') && h.text('jobBanner').includes('board-a.csv') && !h.text('jobBanner').includes('disk full') && h.page('JOB.underFail') === null);
    snapShown(h, 'C6a');
    // the server is not reachable at all
    srv.saveDefault = 'throw';
    mutate(h, 'components[0].feeder = 3; refreshPlacement();');
    await h.advance(3000);
    report('C6 a server that does not answer is shown too (red; the reason «سرور جواب نداد» in the banner and the chip\'s title), and the page keeps the body it sent', h.cls('jobSaveState').includes('job-bad') && h.text('jobBanner').includes('سرور جواب نداد') && String(h.el('jobSaveState').title).includes('سرور جواب نداد') && h.page('JOB.unsure.length') === 1);
    srv.saveDefault = 'garbage';
    await h.advance(70000);
    report('C6 an answer that is not JSON is shown as such, and the page never gives up (still trying, wait capped at 60 s)', h.cls('jobSaveState').includes('job-bad') && h.page('JOB.retryMs') === 60000 && h.page('JOB.failCode') === 'no_answer');
    srv.saveDefault = 'ok';
    await h.advance(70000);
    report('C6 ... and when it is back the change goes through', JSON.parse(srv.work.text).components[0].feeder === 3 && h.page('JOB.failed') === '');
    snapShown(h, 'C6b');
    report('C6 the page threw nothing and left no unhandled rejection', h.errors.length === 0, errText(h));
    h.off();
  }

  // ---------- C6b. a failure banner the operator closed does not come back at every retry
  {
    const srv = makeServer();
    srv.putWork(JOB_A());
    const h = await open({ server: srv });
    const n0 = saves(h).length;
    srv.saveDefault = { refuse: 'job_write_failed', why: 'The working job could not be written: disk full' };
    mutate(h, 'components[0].feeder = 5; refreshPlacement();');
    await h.advance(3000);
    report('C6b the failure is on the page (banner under the bar, red)', saves(h).length === n0 + 1 && h.display('jobBanner') === '' && h.cls('jobBanner').includes('job-bad') && h.text('jobBanner').includes('disk full'));
    h.page('jobBannerClose()');
    await h.advance(6000);
    report('C6b the operator closes it: the same failure does not bring it back at the next try (shown once per reason); the chip stays red and the retry goes on', saves(h).length === n0 + 2 && h.page('JOB.failCount') === 2 && h.display('jobBanner') === 'none' && h.cls('jobSaveState').includes('job-bad'));
    srv.saveDefault = { refuse: 'job_write_failed', why: 'The working job could not be written: access denied' };
    await h.advance(11000);
    report('C6b ... a DIFFERENT reason is shown again (it is a new thing to know)', h.display('jobBanner') === '' && h.text('jobBanner').includes('access denied'));
    srv.saveDefault = 'ok';
    await h.advance(21000);
    report('C6b ... when it works again the failure banner is gone and the page is clean', JSON.parse(srv.work.text).components[0].feeder === 5 && h.cls('jobSaveState').includes('job-ok') && !h.page('!!(JOB.banner && JOB.banner.failure)'));
    h.off();
  }

  // ---------- C7. a run is going: not a failure
  {
    const srv = makeServer();
    srv.putWork(JOB_A());
    const h = await open({ server: srv });
    const n0 = saves(h).length;
    srv.saveDefault = { refuse: 'run_busy', why: 'A run is in progress' };
    mutate(h, 'components[0].feeder = 5; refreshPlacement();');
    await h.advance(3000);
    report('C7 a save refused because a run is going is NOT a failure: the chip is amber and says the change waits for the end of the run; nothing is red, nothing is toasted', saves(h).length === n0 + 1 && h.cls('jobSaveState').includes('job-warn') && h.text('jobSaveState').includes('در حین اجرا') && h.page('JOB.failed') === '' && h.page('JOB.busy') === true && h.page('JOB.hold') === '');
    srv.saveDefault = 'ok';
    await h.advance(6500);
    report('C7 ... when the run is over the change is saved by itself', JSON.parse(srv.work.text).components[0].feeder === 5 && h.cls('jobSaveState').includes('job-ok') && h.page('JOB.busy') === false);
    snapShown(h, 'C7');
    h.off();
  }

  // ---------- C8. another window saved: hold, nothing written, two ways out
  {
    const srv = makeServer();
    srv.putWork(JOB_A());
    const h = await open({ server: srv });
    const n0 = saves(h).length;
    srv.putWork(JOB_A({ name: 'from-the-other-window.csv', components: [COMP('X1', 0)] }));   // somebody else saved
    const diskBefore = srv.work.text;
    mutate(h, 'components[0].feeder = 5; refreshPlacement();');
    await h.advance(3500);
    report('C8 a save over a disk that is no longer what the page read is REFUSED by the server; the page goes into a hold: red chip, autosave off, a banner with both ways out, nothing written', saves(h).length === n0 + 1 && h.page("JOB.hold") === 'conflict' && h.cls('jobSaveState').includes('job-bad') && h.text('jobSaveState').includes('خاموش') && srv.work.text === diskBefore);
    const ban = h.text('jobBanner');
    report('C8 ... the banner is the Persian sentence of job_changed_elsewhere and offers «بارگذاری نسخهٔ دیسک» and «جایگزینی با نسخهٔ این صفحه»', ban.includes('نسخهٔ دیسک') && ban.includes('جایگزینی با نسخهٔ این صفحه') && h.markup('jobBanner').includes('jobBannerAct(0)') && h.markup('jobBanner').includes('jobBannerAct(1)') && h.cls('jobBanner').includes('job-bad'));
    mutate(h, 'components[1].feeder = 6; refreshPlacement();');
    await h.advance(90000);
    report('C8 ... and nothing more is sent however long it waits and however much is changed: the other window\'s work cannot be overwritten by waiting', saves(h).length === n0 + 1 && srv.work.text === diskBefore);
    // way out 1: decline the replace question
    h.answers.push(false);
    await h.page('jobBannerAct(1)');
    await h.advance(100);
    report('C8 way out «replace with this page»: it asks first (saying the disk\'s version is kept in jobs/.kept first, and that nothing is written when it cannot be), and declined it sends nothing and keeps nothing', h.confirms.length === 1 && h.confirms[0].includes('jobs/.kept') && h.confirms[0].includes('چیزی نوشته نمی‌شود') && saves(h).length === n0 + 1 && h.page('JOB.hold') === 'conflict' && srv.kept.length === 0);
    // way out 2: load the disk's copy
    h.answers.push(true);
    await h.page('jobBannerAct(0)');
    await h.advance(200);
    report('C8 way out «load the disk\'s version»: it asks (this page has unsaved changes), and then the other window\'s job is on the page, the hold is gone and autosave is on again', h.confirms.length === 2 && h.confirms[1].includes('از بین می‌روند') && compsNow(h).length === 1 && compsNow(h)[0].ref === 'X1' && h.page('JOB.hold') === '' && h.page('JOB.rev') === srv.work.rev);
    mutate(h, 'components[0].feeder = 4; refreshPlacement();');
    await h.advance(3500);
    report('C8 ... and the next change is saved over that revision, with no new conflict', saves(h).length === n0 + 2 && saves(h)[n0 + 1].query.base === sha(diskBefore) && JSON.parse(srv.work.text).components[0].feeder === 4);
    snapShown(h, 'C8a');
    // the other way: replace
    srv.putWork(JOB_A({ name: 'third-window.csv', components: [COMP('Y1', 0), COMP('Y2', 1)] }));
    mutate(h, 'components[0].feeder = 2; refreshPlacement();');
    await h.advance(3500);
    report('C8 a second conflict holds again', h.page('JOB.hold') === 'conflict');
    const nBefore = saves(h).length;
    const thirdText = srv.work.text;
    h.answers.push(true);
    await h.page('jobBannerAct(1)');
    await h.advance(200);
    const forced = saves(h)[nBefore];
    const okBan = h.text('jobBanner');
    report('C8 «replace with this page», confirmed: ONE request, force=1, kind=manual, and the disk now holds this page\'s job; the hold is gone', saves(h).length === nBefore + 1 && forced.query.force === '1' && forced.query.kind === 'manual' && JSON.parse(srv.work.text).components[0].feeder === 2 && h.page('JOB.hold') === '');
    report('C8 ... what it displaced (the third window\'s job) was KEPT first, byte for byte, and the banner says where: the success line is exactly the one the page writes and names the kept copy', srv.kept.length === 1 && srv.kept[0] === thirdText && okBan.startsWith('کار این صفحه روی دیسک نوشته شد.') && okBan.includes('jobs/.kept/working.forced-over-1.json') && okBan.includes('ذخیرهٔ خودکار دوباره روشن است') && h.cls('jobBanner').includes('job-ok'), okBan);
    mutate(h, 'components[0].feeder = 1; refreshPlacement();');
    await h.advance(3500);
    report('C8 ... autosave is on again after it', saves(h).length === nBefore + 2 && JSON.parse(srv.work.text).components[0].feeder === 1);
    snapShown(h, 'C8b');
    h.off();
  }

  // ---------- C9. the page's own lost write is not «another window»
  {
    const srv = makeServer();
    srv.putWork(JOB_A());
    const h = await open({ server: srv });
    const n0 = saves(h).length;
    srv.saveQueue.push('storeThenThrow');
    mutate(h, 'components[0].feeder = 5; refreshPlacement();');
    await h.advance(3000);
    report('C9 a write whose answer is lost (the disk has it, the page was never told) is shown as a failure', saves(h).length === n0 + 1 && h.cls('jobSaveState').includes('job-bad') && JSON.parse(srv.work.text).components[0].feeder === 5);
    await h.advance(6000);
    const lost = saves(h)[n0].body;
    report('C9 ... the retry (still with the OLD base, since the page never heard the answer) is refused by the server as «changed elsewhere» exactly once, and the page does NOT go into a hold: it saw that the disk holds exactly the body it sent (its own SHA-256 against the server\'s)', srv.conflicts === 1 && saves(h)[n0 + 1].query.base !== sha(lost) && h.page('JOB.hold') === '' && h.page('JOB.banner.type') === 'loaded' && !h.text('jobBanner').includes('جای دیگری'));
    await h.advance(8000);
    report('C9 ... it adopts that revision as its base, sends again at once, and ends clean on the right revision with no conflict banner (the banner is still the one of the load at boot)', saves(h).length === n0 + 3 && saves(h)[n0 + 2].query.base === sha(lost) && h.page('JOB.hold') === '' && h.page('JOB.failed') === '' && h.page('JOB.rev') === srv.work.rev && h.cls('jobSaveState').includes('job-ok') && h.page('JOB.banner.type') === 'loaded' && srv.conflicts === 1);
    snapShown(h, 'C9');
    h.off();
  }

  // ---------- C10. STOP must not abort a data save
  {
    const srv = makeServer();
    srv.putWork(JOB_A());
    const h = await open({ server: srv });
    const n0 = saves(h).length;
    srv.saveQueue.push('hold');
    mutate(h, 'components[0].feeder = 5; refreshPlacement();');
    await h.advance(3000);
    report('C10 a save is out', saves(h).length === n0 + 1 && h.page('JOB.inflight') === true);
    h.page('abortServerFetches()');   // what STOP and Disarm do first
    h.release();
    await h.advance(300);
    report('C10 a STOP pressed while a save is out does NOT abort it (a half-sent body would be refused, and the page would then be wrong about the disk): the save completes, the page is clean and nothing is shown as failed', h.page('JOB.inflight') === false && h.page('JOB.failed') === '' && h.page('JOB.rev') === srv.work.rev && h.cls('jobSaveState').includes('job-ok') && h.errors.length === 0, errText(h));
    h.off();
  }

  // ---------- C11. the tab goes to the background / closes
  {
    const srv = makeServer();
    srv.putWork(JOB_A());
    const h = await open({ server: srv });
    const n0 = saves(h).length;
    // the page has other listeners for these two events (the journal, the status poll): the browser calls them all, and so does this
    const fire = (list, type, e) => { for (const [t, fn] of list) if (t === type) fn(e); };
    const vis = [h.listeners.document.some(x => x[0] === 'visibilitychange'), (e) => fire(h.listeners.document, 'visibilitychange', e)];
    const unload = [h.listeners.window.some(x => x[0] === 'beforeunload'), (e) => fire(h.listeners.window, 'beforeunload', e)];
    report('C11 the block listens for the tab going to the background and for the page closing', vis[0] && unload[0]);
    const ev = () => { const e = { prevented: false, returnValue: undefined, preventDefault() { this.prevented = true; } }; return e; };
    const e0 = ev(); unload[1](e0);
    report('C11 closing a page that is clean asks nothing', !e0.prevented && e0.returnValue === undefined);
    mutate(h, 'components[0].feeder = 5; refreshPlacement();');
    await h.advance(600);
    const e1 = ev(); unload[1](e1);
    report('C11 closing a page with a change that is not on the disk makes the browser ask first', e1.prevented && e1.returnValue === '');
    h.page('document.hidden = true');
    vis[1]({});
    await h.advance(50);
    report('C11 a tab sent to the background sends its waiting change AT ONCE (timers slow down there), not after the quiet time', saves(h).length === n0 + 1 && JSON.parse(srv.work.text).components[0].feeder === 5);
    const e2 = ev(); unload[1](e2);
    report('C11 and then closing is clean again', !e2.prevented);
    h.page('document.hidden = false');
    h.off();
  }

  // ---------- C12. boot: the read of the list fails / the working copy cannot be read -> hold, nothing written
  {
    const srv = makeServer();
    srv.putWork(JOB_A());
    srv.listMode = 'throw';
    const h = await open({ server: srv });
    report('C12 the list cannot be read at boot: autosave is OFF (hold unread), the banner and the chip are red, and the saved job on the disk is NOT replaced by the empty page', h.page('JOB.hold') === 'unread' && h.cls('jobBanner').includes('job-bad') && h.text('jobBanner').includes('ذخیرهٔ خودکار خاموش') && h.cls('jobSaveState').includes('job-bad') && compsNow(h).length === 0, h.text('jobBanner'));
    await h.advance(15000);
    mutate(h, 'components.push(' + JSON.stringify(COMP('N1', 0)) + '); refreshPlacement();');
    await h.advance(90000);
    report('C12 ... and not by anything the operator then types: no save in 105 s, the disk is as it was', saves(h).length === 0 && srv.work.text === JSON.stringify(JOB_A()));
    snapShown(h, 'C12a');
    h.off();
    const srv2 = makeServer();
    srv2.putWork(JOB_A());
    srv2.loadMode = 'refuse';
    const h2 = await open({ server: srv2 });
    report('C12 the working copy is refused at boot (job_working_unusable: its content is bad): hold, red, the true Persian reason (the content is unusable and a copy is beside job.json), two buttons, nothing written', h2.page('JOB.hold') === 'unread' && h2.cls('jobBanner').includes('job-bad') && h2.text('jobBanner').includes('قابل استفاده نیست') && h2.text('jobBanner').includes('job.json.unreadable') && !h2.text('jobBanner').includes('قفل') && h2.markup('jobBanner').includes('jobBannerAct(0)') && h2.markup('jobBanner').includes('jobBannerAct(1)') && h2.markup('jobBanner').includes('jobBannerAct(2)') && saves(h2).length === 0, h2.text('jobBanner'));
    mutate(h2, 'components.push(' + JSON.stringify(COMP('N1', 0)) + '); refreshPlacement();');
    await h2.advance(30000);
    report('C12 ... typing changes nothing on the disk', saves(h2).length === 0 && h2.page('JOB.hold') === 'unread');
    h2.answers.push(true);
    srv2.loadMode = 'ok';
    await h2.page('jobBannerAct(2)');
    await h2.advance(200);
    const f = saves(h2)[0];
    report('C12 ... the operator\'s explicit «replace with this page» (confirmed) is the only thing that writes, with force=1 (there is nothing to base on), and autosave is on again', saves(h2).length === 1 && f && f.query.force === '1' && h2.page('JOB.hold') === '' && JSON.parse(srv2.work.text).components.length === 1);
    report('C12 ... and the file it replaced was kept first (the server\'s copy in jobs/.kept holds the old bytes), and the banner names the kept copy', srv2.kept.length === 1 && srv2.kept[0] === JSON.stringify(JOB_A()) && h2.text('jobBanner').includes('jobs/.kept/working.forced-over-1.json'), h2.text('jobBanner'));
    snapShown(h2, 'C12b');
    h2.off();
    // a file that is locked (job_unreadable): the reason says so and that NO copy was made; the retry button reads again, exactly as at start-up, and writes nothing
    const srv5 = makeServer();
    srv5.putWork(JOB_A());
    srv5.loadMode = 'locked';
    const h5 = await open({ server: srv5 });
    const ban5 = h5.text('jobBanner');
    report('C12 a locked working file (job_unreadable) is a hold too, and says the truth: locked, no copy was made, the file itself is untouched', h5.page('JOB.hold') === 'unread' && ban5.includes('قفل') && ban5.includes('هیچ کپی ساخته نشد') && !ban5.includes('job.json.unreadable') && saves(h5).length === 0, ban5);
    srv5.loadMode = 'ok';
    await h5.page('jobBannerAct(0)');
    await h5.advance(300);
    report('C12 ... «خواندن دوباره» reads again as at start-up: the job is put back, autosave is on, nothing was written, and the page says it was loaded', h5.page('JOB.hold') === '' && h5.page('JOB.booted') === true && compsNow(h5).length === 3 && saves(h5).length === 0 && h5.page('JOB.banner.type') === 'loaded' && h5.page('JOB.rev') === srv5.work.rev && h5.errors.length === 0, errText(h5));
    mutate(h5, 'components[0].feeder = 4; refreshPlacement();');
    await h5.advance(3500);
    report('C12 ... and the next change is saved over the revision it read', saves(h5).length === 1 && saves(h5)[0].query.base === sha(JSON.stringify(JOB_A())) && JSON.parse(srv5.work.text).components[0].feeder === 4);
    h5.off();
    // H2 (2026-11-11): the working slot is GONE but a copy of it is beside where it was (job_working_missing_copy): a hold too, with the true reason - not «a locked file», not «bad content», not an empty job
    const srv6 = makeServer();
    srv6.putWork(JOB_A());
    srv6.loadMode = 'missing_copy';
    const h6 = await open({ server: srv6 });
    const ban6 = h6.text('jobBanner');
    report('C12 a working slot that is missing with a copy beside it (job_working_missing_copy) is a hold, red, saying the file is gone but a copy is there, that nothing was written, and that «تاریخچهٔ نسخه‌ها ← برگرداندن» is the way back; not the locked-file or bad-content reasons', h6.page('JOB.hold') === 'unread' && h6.cls('jobBanner').includes('job-bad') && ban6.includes('نیست، ولی نسخه‌ای از آن مانده') && ban6.includes('تاریخچهٔ نسخه‌ها ← برگرداندن') && ban6.includes('چیزی ننوشت') && !ban6.includes('قفل') && !ban6.includes('قابل استفاده نیست') && saves(h6).length === 0, ban6);
    mutate(h6, 'components.push(' + JSON.stringify(COMP('N1', 0)) + '); refreshPlacement();');
    await h6.advance(60000);
    report('C12 ... typing changes nothing on the disk: no save in 60 s (an autosave there would make a fresh working slot over the memory of the old one)', saves(h6).length === 0 && h6.page('JOB.hold') === 'unread');
    srv6.loadMode = 'ok';
    await h6.page('jobBannerAct(0)');
    await h6.advance(300);
    report('C12 ... «خواندن دوباره» after the slot is back (restored by History) reads the disk again: the page has typed meanwhile, so it asks which to keep (hold decide), autosave stays off and the page writes nothing over the restored slot', h6.page('JOB.hold') === 'decide' && h6.page('JOB.booted') === true && saves(h6).length === 0 && h6.errors.length === 0 && srv6.work.text === JSON.stringify(JOB_A()), errText(h6) + ' hold=' + h6.page('JOB.hold') + ' saves=' + saves(h6).length);
    h6.off();
    const srv3 = makeServer();
    srv3.putWork(JOB_A());
    srv3.listMode = 'garbage';
    const h3 = await open({ server: srv3 });
    report('C12 a list answer that is not JSON is a hold too (the page does not guess)', h3.page('JOB.hold') === 'unread' && h3.errors.length === 0, errText(h3));
    h3.off();
    const srv4 = makeServer();
    srv4.putWork(JOB_A());
    srv4.listMode = 'refuse';
    const h4 = await open({ server: srv4 });
    report('C12 a list the server refuses is a hold too, and its Persian sentence is shown', h4.page('JOB.hold') === 'unread' && PERSIAN.test(h4.text('jobBanner')));
    snapShown(h4, 'C12c');
    h4.off();
  }

  // ---------- C13. boot: the page was given work before the read ended
  {
    const srv = makeServer();
    srv.putWork(JOB_A());
    srv.listHoldOnce = true;
    const h = await open({ server: srv });
    report('C13 the boot read is slow (held): the page is usable meanwhile, and autosave is off (the chip of the markup says the saved job is being read)', h.page('JOB.booted') === false && h.page('JOB.hold') === '' && /id="jobSaveState"[^>]*>در حال خواندن کار ذخیره‌شده…</.test(html));
    mutate(h, 'components.push(' + JSON.stringify(COMP('MINE', 0)) + '); refreshPlacement();');
    await h.advance(10000);
    report('C13 ... a change made before the read ends is NOT sent (an empty or half-loaded page must not overwrite the disk)', saves(h).length === 0);
    h.release();
    await h.advance(300);
    report('C13 ... when the read ends the page has work AND the disk has a job: neither is thrown away. The page keeps its own, autosave stays OFF (decide), and the banner says so with both buttons', h.page('JOB.hold') === 'decide' && compsNow(h).length === 1 && compsNow(h)[0].ref === 'MINE' && h.text('jobBanner').includes('بارگذاری نشد') && h.markup('jobBanner').includes('jobBannerAct(0)') && h.cls('jobSaveState').includes('job-bad'), h.text('jobBanner'));
    await h.advance(60000);
    report('C13 ... and nothing is written however long it waits', saves(h).length === 0 && srv.work.text === JSON.stringify(JOB_A()));
    h.answers.push(true);
    await h.page('jobBannerAct(0)');
    await h.advance(200);
    report('C13 «load the disk\'s version» (asked first, since this page holds work) puts the disk\'s job on the page and turns autosave on', h.confirms.length === 1 && compsNow(h).length === 3 && h.page('JOB.hold') === '' && h.page('JOB.rev') === srv.work.rev);
    snapShown(h, 'C13');
    h.off();
  }

  // ---------- C14. boot with no working copy but a last-opened named job
  {
    const srv = makeServer();
    srv.putJob('Board-A', JOB_A({ name: 'a.csv', slot: 'Board-A' }));
    srv.last = 'Board-A';
    const h = await open({ server: srv });
    const posts = jobPosts(h);
    report('C14 no working copy but a job opened last: the page opens it by itself (one POST /api/jobs/load?name=Board-A) and it is the working copy and the page\'s job, with its name', h.errors.length === 0 && posts.length === 1 && posts[0].path === '/api/jobs/load' && posts[0].query.name === 'Board-A' && compsNow(h).length === 3 && h.page('JOB.slot') === 'Board-A' && h.text('jobBarName') === '«Board-A»', errText(h));
    report('C14 ... the banner says «آخرین کار بارگذاری شد: «Board-A»»', h.text('jobBanner').includes('آخرین کار بارگذاری شد') && h.text('jobBanner').includes('«Board-A»') && h.text('jobBanner').includes('ذخیره‌شده'), h.text('jobBanner'));
    await h.advance(12000);
    report('C14 ... it is clean after that: nothing is saved by itself', saves(h).length === 0 && h.page('JOB.rev') === srv.work.rev);
    snapShown(h, 'C14');
    h.off();
    // the page already holds work when the read ends: the last job is NOT opened over it
    const srv2 = makeServer();
    srv2.putJob('Board-A', JOB_A({ slot: 'Board-A' }));
    srv2.last = 'Board-A';
    srv2.listHoldOnce = true;
    const h2 = await open({ server: srv2 });
    mutate(h2, 'components.push(' + JSON.stringify(COMP('MINE', 0)) + '); refreshPlacement();');
    h2.release();
    await h2.advance(300);
    report('C14 a page that already holds work does not have the last job opened over it', jobPosts(h2).length === 0 && compsNow(h2).length === 1 && compsNow(h2)[0].ref === 'MINE');
    h2.off();
    // the last job is gone from the disk / cannot be opened: said, never silent
    const srv3 = makeServer();
    srv3.putJob('Board-A', JOB_A({ slot: 'Board-A' }));
    srv3.last = 'Board-A';
    const realHandle = srv3.handle;
    srv3.handle = r => (r.path === '/api/jobs/load' ? { body: { error: 'The job Board-A cannot be used: Job is not valid JSON', code: 'job_not_json', last: 'REFUSED' } } : realHandle(r));
    const h3 = await open({ server: srv3 });
    report('C14 a last job that cannot be opened is said in the banner (amber, with the reason and a button to the picker), the page stays empty and autosave is on', h3.cls('jobBanner').includes('job-warn') && h3.text('jobBanner').includes('بارگذاری نشد') && h3.text('jobBanner').includes('Board-A') && compsNow(h3).length === 0 && h3.page('JOB.hold') === '' && h3.page('JOB.booted') === true, h3.text('jobBanner'));
    snapShown(h3, 'C14c');
    h3.off();
  }

  // ---------- C15. every mutation site of the job reaches the disk by itself
  {
    const srv = makeServer();
    srv.putWork(JOB_A());
    const h = await open({ server: srv });
    const sites = [
      ['the origin is taught', async () => { h.answer.value = true; h.page('teachBoardOrigin()'); }, b => b.board_origin && b.board_origin.x === 100.5 && b.board_origin.frame && b.board_origin.frame.datum_id === 'sh-0123456789'],
      ['a flip', async () => { h.page("document.getElementById('flipX').checked = true; onFlipChange()"); }, b => b.flip_x === true],
      ['a position is edited', async () => { h.page("editComponent(0, 'x', '55.5')"); }, b => b.components[0].x === 55.5],
      ['a component is skipped', async () => { h.page('toggleComponentSkip(1, true)'); }, b => b.components[1].skip === true],
      ['a nozzle is assigned', async () => { await h.page("assignFeederNozzle(2, 'nozzle', '3')"); }, b => b.components[2].nozzle === 3],
      ['a feeder is assigned', async () => { await h.page("assignFeederNozzle(2, 'feeder', '4')"); }, b => b.components[2].feeder === 4],
      ['a component is added by hand', async () => { h.page("document.getElementById('mRef').value = 'ZZ1'; document.getElementById('mX').value = '5'; document.getElementById('mY').value = '6'; addManualComponent(false)"); }, b => b.components.some(c => c.ref === 'ZZ1')],
      ['a component is deleted', async () => { h.answer.value = true; h.page('deleteComponent(0)'); }, b => !b.components.some(c => c.ref === 'R1')],
      ['the panel is changed', async () => { h.page('setPanel(2, 1, 30, 0)'); }, b => b.panel.cols === 2 && b.panel.pitch_x === 30],
      ['a fiducial is set', async () => { h.page("setFidMark(0, { x: 1, y: 2, ref: 'F1' }, 'test')"); }, b => b.fiducials.marks[0] && b.fiducials.marks[0].ref === 'F1'],
      ['the fiducial mode is changed', async () => { h.page("setFidMode('each')"); }, b => b.fiducials.mode === 'each'],
    ];
    for (const [name, act, check] of sites) {
      const n = saves(h).length;
      let threw = '';
      try { await act(); } catch (e) { threw = String(e); }
      await h.advance(3600);
      const body = srv.workObj();
      report(`C15 ${name}: it reaches the disk by itself, in one request`, threw === '' && saves(h).length === n + 1 && !!body && !!check(body), threw || `${saves(h).length - n} saves; ` + (srv.work ? srv.work.text.slice(0, 200) : ''));
    }
    const last = bodyOf(saves(h)[saves(h).length - 1]);
    report('C15 the saved body is the whole job (name, slot, origin with its frame, flips, panel, fiducials, components, time) and carries nothing of the camera\'s last reading', ['saved_at', 'name', 'slot', 'board_origin', 'flip_x', 'flip_y', 'panel', 'fiducials', 'components'].every(k => k in last) && !('fidResult' in last) && /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/.test(last.board_origin.frame.taught_at));
    report('C15 none of the sites sent a second request or an error', h.errors.length === 0, errText(h));
    snapShown(h, 'C15');
    h.off();
  }

  // ---------- C16. teaching the origin: the frame goes with it, the confirm stays, declined changes nothing
  {
    const srv = makeServer();
    const h = await open({ server: srv });
    h.status.datum_id = 'sh-bbbbbbbbbb';
    await h.advance(2500);
    h.answer.value = false;
    h.page('teachBoardOrigin()');
    report('C16 teaching the origin asks first (once), and declined it changes nothing and stores no frame', h.confirms.length === 1 && h.confirms[0].includes('مرکز دوربین بالا') && h.page('boardOrigin') === null);
    h.answer.value = true;
    h.page('teachBoardOrigin()');
    const o = originNow(h);
    report('C16 confirmed, the origin is the camera\'s position AND the frame in force now (the datum id and source of the last status) and when it was taught', h.confirms.length === 2 && o.x === 100.5 && o.y === 50.25 && o.frame.datum_id === 'sh-bbbbbbbbbb' && o.frame.datum_source === 'switch_home' && /^\d{4}-\d\d-\d\dT/.test(o.frame.taught_at));
    report('C16 ... and the chip says «همان قاب» at once (it was taught in the frame in force)', h.text('originFrame') === 'مرجع: همان قاب' && h.cls('originFrame').includes('job-ok'));
    await h.advance(3600);
    report('C16 ... and the origin with its frame is on the disk by itself', srv.workObj() && srv.workObj().board_origin.frame.datum_id === 'sh-bbbbbbbbbb');
    // a Reset into another frame: the origin taught before is now in another frame; shown, not changed
    h.status.datum_id = 'sh-cccccccccc';
    await h.advance(2500);
    report('C16 a Reset into another frame afterwards: the chip turns red («قاب دیگر») and the origin is NOT touched', h.text('originFrame') === 'مرجع: قاب دیگر' && originNow(h).frame.datum_id === 'sh-bbbbbbbbbb' && originNow(h).x === 100.5);
    h.answer.value = true;
    h.page('teachBoardOrigin()');
    report('C16 teaching again (the existing question, once more) re-stamps it in the frame now in force', h.confirms.length === 3 && originNow(h).frame.datum_id === 'sh-cccccccccc' && h.text('originFrame') === 'مرجع: همان قاب');
    // no datum in force: the page refuses to teach at all (unchanged)
    h.status.datum_set = false;
    await h.advance(2500);
    const before = h.confirms.length;
    h.page('teachBoardOrigin()');
    report('C16 with no datum in force the page still refuses to teach (an alert, no question, the origin unchanged)', h.confirms.length === before && h.alerts.length >= 1 && originNow(h).frame.datum_id === 'sh-cccccccccc');
    snapShown(h, 'C16');
    h.off();
  }

  // ---------- C17. explicit save, load: what they ask, what they keep
  {
    const srv = makeServer();
    srv.putWork(JOB_A());
    const h = await open({ server: srv });
    mutate(h, 'components[0].feeder = 5; refreshPlacement();');
    await h.advance(600);
    const ok = await h.page('saveJob()');
    report('C17 «ذخیره‌ی کار»: writes now (one request, kind=manual, with base), without waiting for the quiet time, and the page is clean', ok === true && saves(h).length === 1 && saves(h)[0].query.kind === 'manual' && saves(h)[0].query.base === sha(JSON.stringify(JOB_A())) && h.page('JOB.rev') === srv.work.rev);
    h.page("document.getElementById('flipX').checked = true; onFlipChange()");
    await h.advance(100);
    // the working copy has a taught origin; the disk has a job with none: loading it must say that it clears the origin
    srv.putWork(JOB_A({ board_origin: null, components: [COMP('Q1', 0), COMP('Q2', 1)] }));
    h.answers.push(false);
    const r1 = await h.page('loadJob()');
    report('C17 «بارگذاری»: a job with NO origin over a taught origin is asked about by name: the origin would be CLEARED, and the unsaved changes lost; declined, nothing changes (the origin is still taught)', r1 === false && h.confirms.length === 1 && h.confirms[0].includes('پاک می‌شود') && h.confirms[0].includes('X=100.50') && h.confirms[0].includes('از بین می‌روند') && originNow(h).x === 100.5 && compsNow(h).length === 3);
    h.answers.push(true);
    const r2 = await h.page('loadJob()');
    report('C17 ... confirmed, the job is on the page, the origin is cleared and the log says why (not silently), and the page is clean', r2 === true && originNow(h) === null && compsNow(h).length === 2 && h.page('JOB.hold') === '' && h.text('originFrame') === '');
    const n = saves(h).length;
    await h.advance(12000);
    report('C17 ... a load is not a change: nothing is saved afterwards', saves(h).length === n);
    // a load that fails says why and changes nothing
    srv.loadMode = 'refuse';
    const a0 = h.alerts.length;
    const r3 = await h.page('loadJob()');
    report('C17 a load the server refuses alerts the Persian reason and changes nothing', r3 === false && h.alerts.length === a0 + 1 && h.alerts[a0].includes('قابل استفاده نیست') && compsNow(h).length === 2);
    srv.loadMode = 'ok';
    srv.work = null;
    const a1 = h.alerts.length;
    const r4 = await h.page('loadJob()');
    report('C17 with no saved job the page says so and changes nothing', r4 === false && h.alerts.length === a1 + 1 && h.alerts[a1].includes('پیدا نشد') && compsNow(h).length === 2);
    snapShown(h, 'C17');
    h.off();
  }

  // ---------- C17b. an explicit save the server refuses is not a save
  {
    const srv = makeServer();
    srv.putWork(JOB_A());
    const h = await open({ server: srv });
    mutate(h, 'components[0].feeder = 6; refreshPlacement();');
    srv.saveQueue.push({ refuse: 'job_write_failed', why: 'The working job could not be written: disk full' });
    const a0 = h.alerts.length;
    const logBefore = h.text('jobLogBox');
    const ok = await h.page('saveJob()');
    report('C17b «ذخیره‌ی کار» the server refuses: it returns false, alerts the reason, and the page is NOT clean (nothing is claimed saved; the revision it holds is the one it read)', ok === false && h.alerts.length === a0 + 1 && h.alerts[a0].includes('disk full') && h.page('jobDirtyNow()') === true && h.page('JOB.rev') === srv.work.rev && JSON.parse(srv.work.text).components[0].feeder !== 6, JSON.stringify({ ok, alerts: h.alerts.slice(a0), dirty: h.page('jobDirtyNow()') }));
    report('C17b ... and the log does not say it was saved', !h.text('jobLogBox').slice(logBefore.length).includes('ذخیره شد'));
    srv.saveDefault = 'ok';
    await h.advance(70000);
    report('C17b ... the page then saves itself when the disk works again (the change was not lost, not forgotten)', JSON.parse(srv.work.text).components[0].feeder === 6 && h.page('jobDirtyNow()') === false);
    h.off();
  }

  // ---------- C18. the picker
  {
    const srv = makeServer();
    srv.putJob('Board-A', JOB_A({ name: 'a.csv', slot: 'Board-A' }));
    srv.putJob('برد-۲', JOB_A({ name: 'b.csv', slot: 'برد-۲', components: [COMP('B1', 0)], board_origin: null }));
    srv.putWork(JOB_A());
    const h = await open({ server: srv });
    const L0 = h.requests.length;
    h.page('jobPickerToggle()');
    await h.advance(100);
    report('C18 the picker opens and lists the jobs the server has (one GET of the list, nothing else)', h.display('jobPicker') === '' && jobReqs(h, L0).length === 1 && jobReqs(h, L0)[0].path === '/api/jobs/list' && h.markup('jobPickList').includes('Board-A') && h.markup('jobPickList').includes('برد-۲'));
    h.page('jobPickerToggle()');
    report('C18 and closes again', h.display('jobPicker') === 'none');
    h.page('jobPickerToggle(true)');
    await h.advance(100);
    // ---- open: with work on the page it asks, naming the origin
    h.answers.push(false);
    const idxB = srv.jobs.size && [...srv.jobs.values()].findIndex(j => j.name === 'برد-۲');
    const nPost = jobPosts(h).length;
    const o0 = await h.page(`jobOpen(${idxB})`);
    report('C18 open: asks first (naming the job, the origin that would be cleared, the copy kept); declined it sends nothing', o0 === false && h.confirms.length === 1 && h.confirms[0].includes('«برد-۲»') && h.confirms[0].includes('jobs/.kept') && jobPosts(h).length === nPost);
    h.answers.push(true);
    mutate(h, 'components[0].feeder = 9; refreshPlacement();');
    await h.advance(600);
    const o1b = await h.page(`jobOpen(${idxB})`);
    await h.advance(200);
    report('C18 ... confirmed: POST /api/jobs/load?name=برد-۲ (UTF-8 survived the query), the page holds that job, the slot is its name, the origin is cleared (that job has none) and the banner says so', o1b === true && jobPosts(h, L0).some(r => r.path === '/api/jobs/load' && r.query.name === 'برد-۲') && compsNow(h).length === 1 && h.page('JOB.slot') === 'برد-۲' && originNow(h) === null && h.text('jobBarName') === '«برد-۲»' && h.text('jobBanner').includes('کار باز شد') && h.text('jobBanner').includes('مبدأ برد قبلی پاک شد'), h.text('jobBanner'));
    report('C18 ... the unsaved change of the previous page went to jobs/.kept (the server says where, the banner repeats it)', h.text('jobBanner').includes('jobs/.kept') && srv.kept.length === 1);
    const ns = saves(h).length;
    await h.advance(12000);
    report('C18 ... and the page is clean: opening is not a change', saves(h).length === ns && h.cls('jobSaveState').includes('job-ok'));
    // ---- save as
    h.page("document.getElementById('jobNameInput').value = '  Board-B  '");
    h.page('components.push(' + JSON.stringify(COMP('NEW', 5)) + '); refreshPlacement();');
    await h.advance(100);
    const sa = await h.page('jobSaveAs()');
    await h.advance(100);
    const lastNamed = jobPosts(h).filter(r => r.path === '/api/jobs/save').pop();
    report('C18 save as: the name is trimmed, one POST /api/jobs/save?name=Board-B whose body carries that name as its slot; the page\'s slot becomes it, the name box is emptied', sa === true && lastNamed.query.name === 'Board-B' && bodyOf(lastNamed).slot === 'Board-B' && h.page('JOB.slot') === 'Board-B' && h.markup('jobPickList').includes('Board-B') && h.page("document.getElementById('jobNameInput').value") === '');
    const ns2 = saves(h).length;
    await h.advance(12000);
    report('C18 ... and the page is clean after it: the working copy the server wrote carries the new name, so no autosave follows', saves(h).length === ns2 && h.page('JOB.hold') === '' && JSON.parse(srv.work.text).slot === 'Board-B' && h.text('jobBarName') === '«Board-B»');
    // ---- save as over a name that is taken
    h.page("document.getElementById('jobNameInput').value = 'board-a'");
    h.answers.push(false);
    const c0 = h.confirms.length;
    const sb = await h.page('jobSaveAs()');
    report('C18 save as over a name that is taken (the server compares case-insensitively): the page asks, naming the job that stands; declined, nothing is overwritten', sb === false && h.confirms.length === c0 + 1 && h.confirms[c0].includes('«Board-A»') && h.confirms[c0].includes('.bak') && srv.jobs.get('board-a').text.includes('"slot":"Board-A"'));
    h.page("document.getElementById('jobNameInput').value = 'board-a'");
    h.answers.push(true);
    const sc = await h.page('jobSaveAs()');
    const ow = jobPosts(h).filter(r => r.path === '/api/jobs/save').pop();
    report('C18 ... confirmed, a second POST with overwrite=1 replaces it (the server keeps the old one as .bak), and the slot is the name as the SERVER spells it', sc === true && ow.query.overwrite === '1' && h.page('JOB.slot') === 'Board-A');
    // ---- save as with a refused name
    const p0 = h.alerts.length;
    h.page("document.getElementById('jobNameInput').value = 'a/b'");
    const sd = await h.page('jobSaveAs()');
    report('C18 a refused name is shown in the picker and as an alert in Persian (what a name may hold), nothing is saved, and the slot does not change', sd === false && h.alerts.length === p0 + 1 && h.text('jobPickMsg').includes('نام') && h.cls('jobPickMsg').includes('job-bad') && h.page('JOB.slot') === 'Board-A' && h.text('jobPickMsg').includes('ذخیره نشد'));
    h.page("document.getElementById('jobNameInput').value = ''");
    const se = await h.page('jobSaveAs()');
    report('C18 no name typed and none given at the prompt: nothing is sent', se === false && h.text('jobPickMsg').includes('نامی داده نشد'));
    // ---- rename
    const idxs = () => [...srv.jobs.values()].map(j => j.name);
    const iBoardB = idxs().indexOf('Board-B');
    await h.page('jobPickerRefresh()');
    h.prompts.queue.push('Board-C');
    const idxBnow = (srv.jobs.size, [...srv.jobs.values()].findIndex(j => j.name === 'Board-B'));
    const rn = await h.page(`jobRename(${idxBnow})`);
    report('C18 rename: the new name is asked for; one POST /api/jobs/rename?from=Board-B&to=Board-C; the list shows the new name; the page\'s own slot is NOT changed (it is another job)', iBoardB >= 0 && rn === true && jobPosts(h).filter(r => r.path === '/api/jobs/rename').length === 1 && srv.jobs.has('board-c') && !srv.jobs.has('board-b') && h.markup('jobPickList').includes('Board-C'));
    const iA = [...srv.jobs.values()].findIndex(j => j.name === 'Board-A');
    h.prompts.queue.push('Board-D');
    await h.page('jobPickerRefresh()');
    const rn2 = await h.page(`jobRename(${iA})`);
    report('C18 ... renaming the job the page has open moves the page\'s slot with it, and the page then saves itself once under the new name (its slot is part of the job)', rn2 === true && h.page('JOB.slot') === 'Board-D' && (await h.advance(3600), JSON.parse(srv.work.text).slot === 'Board-D'));
    h.prompts.queue.push('Board-C');
    await h.page('jobPickerRefresh()');
    const iD = [...srv.jobs.values()].findIndex(j => j.name === 'Board-D');
    const rn3 = await h.page(`jobRename(${iD})`);
    report('C18 a rename onto a name that exists is refused in Persian, shown, and changes nothing', rn3 === false && srv.jobs.has('board-d') && h.cls('jobPickMsg').includes('job-bad') && PERSIAN.test(h.text('jobPickMsg')));
    h.prompts.queue.push(null);
    const rn4 = await h.page(`jobRename(${iD})`);
    report('C18 a rename the operator cancels at the prompt sends nothing', rn4 === false && h.text('jobPickMsg').includes('نام عوض نشد'));
    // ---- delete
    await h.page('jobPickerRefresh()');
    const iC = [...srv.jobs.values()].findIndex(j => j.name === 'Board-C');
    h.answers.push(false);
    const nd = jobPosts(h).filter(r => r.path === '/api/jobs/delete').length;
    const dl0 = await h.page(`jobDelete(${iC})`);
    report('C18 delete: asked first, saying the file is not erased but kept in jobs/.kept; declined it sends nothing', dl0 === false && h.confirms[h.confirms.length - 1].includes('jobs/.kept') && h.confirms[h.confirms.length - 1].includes('«Board-C»') && jobPosts(h).filter(r => r.path === '/api/jobs/delete').length === nd && srv.jobs.has('board-c'));
    h.answers.push(true);
    const keptBefore = srv.kept.length;
    const dl1 = await h.page(`jobDelete(${iC})`);
    report('C18 ... confirmed: one POST /api/jobs/delete?name=Board-C, the list no longer has it, the server kept a copy, and the picker says where', dl1 === true && !srv.jobs.has('board-c') && srv.kept.length === keptBefore + 1 && h.text('jobPickMsg').includes('jobs/.kept') && h.cls('jobPickMsg').includes('job-ok'));
    await h.advance(3600);
    // delete the job the page has open: the slot is forgotten (the page saves itself once more with no slot)
    await h.page('jobPickerRefresh()');
    const iOpen = [...srv.jobs.values()].findIndex(j => j.name === 'Board-D');
    h.answers.push(true);
    await h.page(`jobDelete(${iOpen})`);
    report('C18 deleting the job the page has open forgets the slot (the page keeps its content: only the file went to .kept)', h.page('JOB.slot') === '' && compsNow(h).length >= 1 && !srv.jobs.has('board-d'));
    await h.advance(3600);
    report('C18 ... and the working copy is saved once more by itself without that name', JSON.parse(srv.work.text).slot === '');
    // an unknown row index never sends anything
    const npost = jobPosts(h).length;
    await h.page('jobOpen(99)'); await h.page('jobRename(99)'); await h.page('jobDelete(99)');
    report('C18 a row that is not in the list (an old button after a refresh) sends nothing', jobPosts(h).length === npost);
    report('C18 the page threw nothing and left no unhandled rejection through the whole picker', h.errors.length === 0, errText(h));
    snapShown(h, 'C18');
    h.off();
  }

  // ---------- C19. an explicit save while a named job is open writes both; an action running blocks autosave
  {
    const srv = makeServer();
    srv.putJob('Board-A', JOB_A({ slot: 'Board-A' }));
    srv.putWork(JOB_A({ slot: 'Board-A' }));
    const h = await open({ server: srv });
    report('C19 a working copy that came from a named job keeps its slot across a restart', h.page('JOB.slot') === 'Board-A' && h.text('jobBarName') === '«Board-A»');
    mutate(h, 'components[0].feeder = 5; refreshPlacement();');
    await h.advance(600);
    const ok = await h.page('saveJob()');
    const named = jobPosts(h).filter(r => r.path === '/api/jobs/save');
    report('C19 «ذخیره‌ی کار» with a named job open writes the working copy AND that named job (overwrite=1), and tells the operator', ok === true && saves(h).length === 1 && named.length === 1 && named[0].query.name === 'Board-A' && named[0].query.overwrite === '1' && JSON.parse(srv.jobs.get('board-a').text).components[0].feeder === 5 && h.page('JOB.rev') === srv.work.rev);
    // autosave writes the working copy ONLY
    mutate(h, 'components[0].feeder = 6; refreshPlacement();');
    await h.advance(3600);
    report('C19 autosave writes the working copy ONLY: the named job still holds the explicit save (an autosave can never overwrite a job somebody named)', saves(h).length === 2 && JSON.parse(srv.jobs.get('board-a').text).components[0].feeder === 5 && JSON.parse(srv.work.text).components[0].feeder === 6 && jobPosts(h).filter(r => r.path === '/api/jobs/save').length === 1);
    // an explicit action blocks autosave
    h.page("document.getElementById('jobNameInput').value = 'Board-Z'");
    srv.saveDefault = 'ok';
    const origHandle = srv.handle;
    let holdNamed = true;
    srv.handle = r => { const o = origHandle(r); if (r.path === '/api/jobs/save' && holdNamed) o.hold = true; return o; };
    const pending = h.page('jobSaveAs()');
    await h.advance(100);
    mutate(h, 'components[0].feeder = 7; refreshPlacement();');
    const nSaves = saves(h).length;
    await h.advance(20000);
    report('C19 while an explicit action (save as) is out, autosave sends nothing on top of it', saves(h).length === nSaves && h.page('JOB.op') === true);
    holdNamed = false; h.release();
    await pending;
    await h.advance(4000);
    report('C19 ... and when it is over the change made meanwhile is saved', saves(h).length === nSaves + 1 && JSON.parse(srv.work.text).components[0].feeder === 7 && h.page('JOB.op') === false);
    h.off();
  }

  // ---------- C21. an explicit action waits for an autosave that is out, and reads the revision that autosave leaves behind
  {
    const srv = makeServer();
    srv.putWork(JOB_A());
    const h = await open({ server: srv });
    const n0 = saves(h).length;
    srv.saveQueue.push('hold');
    mutate(h, 'components[0].feeder = 5; refreshPlacement();');
    await h.advance(3000);
    report('C21 an autosave is out (held)', saves(h).length === n0 + 1 && h.page('JOB.inflight') === true);
    const firstBody = saves(h)[n0].body;
    const pending = h.page('saveJob()');
    await h.advance(2000);
    report('C21 «ذخیره‌ی کار» pressed meanwhile sends NOTHING on top of it (two writes in flight would make the second one a false «changed elsewhere»)', saves(h).length === n0 + 1 && h.page('JOB.op') === true);
    h.release();
    const ok = await pending;
    await h.advance(200);
    report('C21 ... when the autosave has answered the explicit save goes, with the revision that autosave left behind as its base, and no conflict was ever raised', ok === true && saves(h).length === n0 + 2 && saves(h)[n0 + 1].query.base === sha(firstBody) && saves(h)[n0 + 1].query.kind === 'manual' && srv.conflicts === 0 && h.page('JOB.hold') === '');
    // the same for a load: a load must not start while an autosave of the OLD page is still out
    srv.saveQueue.push('hold');
    mutate(h, 'components[0].feeder = 6; refreshPlacement();');
    await h.advance(3000);
    const nIn = saves(h).length;
    h.answers.push(true);
    const loadP = h.page('loadJob()');
    await h.advance(500);
    const loadsDuring = h.requests.filter(r => r.path === '/api/job/load').length;
    report('C21 a load pressed while an autosave is out does not read the disk until that autosave has answered (its answer could not land on a page that was already replaced)', h.page('JOB.inflight') === true && loadsDuring === 1);
    h.release();
    await loadP;
    await h.advance(200);
    report('C21 ... then the disk\'s job (the one that autosave just wrote) is on the page, and the page is clean', h.requests.filter(r => r.path === '/api/job/load').length === 2 && compsNow(h)[0].feeder === 6 && h.page('JOB.rev') === srv.work.rev && h.cls('jobSaveState').includes('job-ok') && saves(h).length === nIn);
    h.off();
  }

  // ---------- C22. closing a page that holds nothing it could lose asks nothing
  {
    const srv = makeServer();
    srv.putWork(JOB_A());
    srv.listMode = 'throw';
    const h = await open({ server: srv });
    const fire = e => { for (const [t, fn] of h.listeners.window) if (t === 'beforeunload') fn(e); };
    const ev = () => ({ prevented: false, returnValue: undefined, preventDefault() { this.prevented = true; } });
    const e0 = ev(); fire(e0);
    report('C22 a page in a hold (the list was never read) that holds nothing: closing it asks nothing', h.page('JOB.hold') === 'unread' && !e0.prevented);
    mutate(h, 'components.push(' + JSON.stringify(COMP('N1', 0)) + '); refreshPlacement();');
    const e1 = ev(); fire(e1);
    report('C22 ... and once it holds work that autosave will not save (a hold), closing makes the browser ask first', e1.prevented && e1.returnValue === '');
    h.off();
  }

  // ---------- C23. a row's button acts on the list the picker SHOWS, not on one read since
  {
    const srv = makeServer();
    srv.putJob('Alpha', JOB_A({ slot: 'Alpha' }));
    srv.putJob('Beta', JOB_A({ slot: 'Beta', components: [COMP('B1', 0)] }));
    const h = await open({ server: srv });
    h.page('jobPickerToggle(true)');
    await h.advance(100);
    srv.jobs.delete('alpha');                 // somebody removes Alpha; another read of the list (not a redraw) sees only Beta
    await h.page('jobReadList()');
    h.answer.value = true;
    const before = jobPosts(h).length;
    await h.page('jobOpen(0)');
    const p = jobPosts(h).slice(before);
    report('C23 the picker still shows Alpha as row 0: its button opens ALPHA (asked of the server, which answers not found), and never Beta, which a list read since would have put at index 0', p.length === 1 && p[0].path === '/api/jobs/load' && p[0].query.name === 'Alpha' && compsNow(h).length !== 1);
    report('C23 ... and the refusal is shown in Persian in the picker', PERSIAN.test(h.text('jobPickMsg')) && h.cls('jobPickMsg').includes('job-bad'));
    snapShown(h, 'C23');
    h.off();
  }

  // ---------- C20. a CSV import forgets the slot when it is applied (S4: after the preview), never when the file is only read; the page never throws
  {
    const srv = makeServer();
    srv.putJob('Board-A', JOB_A({ slot: 'Board-A' }));
    srv.putWork(JOB_A({ slot: 'Board-A' }));
    const h = await open({ server: srv });
    h.page("processCSVFile({ name: 'new-board.csv' })");
    report('C20 reading a file changes nothing of the job: the named job stays open, the name stays, the list stays (the preview is only a preview)', h.page('JOB.slot') === 'Board-A' && h.page('jobName') === 'board-a.csv' && compsNow(h).length === 3);
    h.page("impLoadText('new-board.csv', 'Ref,Val,Package,PosX,PosY,Rot,Side\\nR9,10k,0603,5,6,0,top\\n')");
    report('C20 ... and a preview of it changes nothing either', h.page('JOB.slot') === 'Board-A' && h.page('jobName') === 'board-a.csv' && compsNow(h).length === 3);
    await h.page('impApply()');
    report('C20 importing a CSV forgets the named job the page had open (it is a new job now), and the next autosave carries the new file name and no slot', h.page('JOB.slot') === '' && h.page('jobName') === 'new-board.csv' && compsNow(h).length === 1 && compsNow(h)[0].ref === 'R9');
    await h.advance(3600);
    report('C20 ... and that is what the disk gets', saves(h).length === 1 && bodyOf(saves(h)[0]).slot === '' && bodyOf(saves(h)[0]).name === 'new-board.csv');
    h.off();
  }
  // ---------- C24. a job with every field away from its default is the same job after boot, after an edit and after the autosave
  {
    const fx = () => ({
      saved_at: '2026-11-10T07:00:00.000Z', name: 'big-panel.csv', slot: '',
      board_origin: { x: 12.34, y: 56.78, frame: { datum_id: 'sh-0123456789', datum_source: 'switch_home', taught_at: '2026-11-10T06:00:00.000Z' } },
      flip_x: true, flip_y: false,
      panel: { cols: 3, rows: 2, pitch_x: 40.5, pitch_y: 30.25, skip: [2, 4] },
      fiducials: { mode: 'each', tol_mm: 0.45, marks: [{ x: 1.5, y: 2.5, ref: 'M1' }, { x: 90, y: 60.25, ref: 'M2' }] },
      components: [Object.assign(COMP('U1', 0), { rot: 90, side: 'bottom', feeder: 7, nozzle: 3, verified: true, skip: true }), COMP('R9', 4)],
    });
    const noTime = o => { const c = clone(o); delete c.saved_at; return c; };
    const srv = makeServer();
    srv.putWork(fx());
    const h = await open({ server: srv });
    const pageBody = () => noTime(JSON.parse(h.page('jobBodyText()')));
    report('C24 a job with every field away from its default (flips x=true y=false, a 3x2 panel with pitches and skips, two marks, mode «each», a tolerance, a verified skipped part on the bottom, a taught origin) is on the page as it was written: what the page would write back equals it, field for field', isDeepStrictEqual(pageBody(), noTime(fx())), JSON.stringify(pageBody()).slice(0, 400));
    mutate(h, 'components[1].feeder = 11; refreshPlacement();');
    await h.advance(3500);
    const want = fx(); want.components[1].feeder = 11;
    const sent = saves(h);
    report('C24 ... after one edit the autosave writes exactly that job and nothing else changed (no default crept in: flips, panel, marks, tolerance, mode, origin and its frame, name), and the disk holds the same', sent.length === 1 && isDeepStrictEqual(noTime(bodyOf(sent[0])), noTime(want)) && isDeepStrictEqual(noTime(JSON.parse(srv.work.text)), noTime(want)));
    report('C24 ... saved_at is the time of the save (the page\'s clock at that request): not the time of the load, not blank, not a constant', sent.length === 1 && bodyOf(sent[0]).saved_at === new Date(sent[0].at).toISOString() && bodyOf(sent[0]).saved_at !== fx().saved_at);
    const h2 = await open({ server: srv });
    const whenFa = P.jobWhenFa(bodyOf(sent[0]).saved_at);
    report('C24 ... and the next boot says that time in the banner (Persian digits, UTC), and the job is the same one again', whenFa !== 'نامعلوم' && h2.text('jobBanner').includes(whenFa) && isDeepStrictEqual(noTime(JSON.parse(h2.page('jobBodyText()'))), noTime(want)));
    h.off(); h2.off();
  }

  // ---------- C25. a hold stops the explicit writes too: «ذخیره‌ی کار» and «ذخیره با این نام» ask the hold question first, and declined write nothing
  {
    for (const how of ['unread', 'decide', 'conflict']) {
      const srv = makeServer();
      srv.putWork(JOB_A());
      if (how === 'unread') srv.listMode = 'throw';
      if (how === 'decide') srv.listHoldOnce = true;
      const h = await open({ server: srv });
      if (how === 'decide') { mutate(h, 'components.push(' + JSON.stringify(COMP('MINE', 0)) + '); refreshPlacement();'); h.release(); await h.advance(300); }
      if (how === 'conflict') { srv.putWork(JOB_A({ name: 'other-window.csv' })); mutate(h, 'components[0].feeder = 5; refreshPlacement();'); await h.advance(3500); }
      const before = srv.work.text;
      const nW = saves(h).length, nP = jobPosts(h).length;
      report(`C25 (${how}) the page is in that hold`, h.page('JOB.hold') === how);
      h.answers.push(false);
      const r1 = await h.page('saveJob()');
      report(`C25 (${how}) «ذخیره‌ی کار» under the hold asks the hold question first (the disk\'s version is kept in jobs/.kept before it is replaced) and, declined, writes nothing and keeps the hold`, r1 === false && h.confirms.length === 1 && h.confirms[0].includes('jobs/.kept') && saves(h).length === nW && srv.work.text === before && h.page('JOB.hold') === how);
      h.page("document.getElementById('jobNameInput').value = 'Hold-Test'");
      h.answers.push(false);
      const r2 = await h.page('jobSaveAs()');
      report(`C25 (${how}) «ذخیره با این نام» under the hold asks the same question and, declined, sends no request at all and makes no named job`, r2 === false && h.confirms.length === 2 && jobPosts(h).length === nP && srv.jobs.size === 0 && srv.work.text === before && h.page('JOB.hold') === how);
      await h.advance(60000);
      report(`C25 (${how}) ... and nothing is written however long it waits`, saves(h).length === nW && srv.work.text === before);
      h.off();
    }
  }

  // ---------- C26. a working job the page cannot put on the page is a hold, not a blank page that autosave then writes over it
  {
    const srv = makeServer();
    srv.putWork({ saved_at: '2026-11-11T08:15:30.000Z', name: 'broken.csv', slot: '', components: [null] });
    const before = srv.work.text;
    const h = await open({ server: srv });
    report('C26 a working job that makes the page throw while it is put back (jobApply fails) says so in Persian, on the page: hold «unread» (autosave off), the banner red, the chip red, and the page is booted so it is not stuck', h.page('JOB.hold') === 'unread' && h.page('JOB.booted') === true && h.cls('jobBanner').includes('job-bad') && h.text('jobBanner').includes('ناتمام ماند') && h.text('jobBanner').includes('ذخیرهٔ خودکار خاموش') && h.cls('jobSaveState').includes('job-bad') && saves(h).length === 0, h.text('jobBanner'));
    await h.advance(60000);
    report('C26 ... and nothing is written, however long it waits: the broken job on the disk is as it was', saves(h).length === 0 && srv.work.text === before && h.errors.length === 0, errText(h));
    h.off();
  }

  // ---------- C27. the page was given work before the read ended and the disk holds nothing: that work is saved by the first autosave
  {
    const srv = makeServer();
    srv.listHoldOnce = true;
    const h = await open({ server: srv });
    mutate(h, 'components.push(' + JSON.stringify(COMP('MINE', 0)) + '); refreshPlacement();');
    await h.advance(10000);
    report('C27 before the read ends nothing is sent', saves(h).length === 0);
    h.release();
    await h.advance(300);
    report('C27 the read ends: nothing on the disk, work on the page, no hold, and the page does NOT say «matches the disk» (it does not)', h.page('JOB.hold') === '' && h.page('JOB.booted') === true && !h.text('jobSaveState').includes('مطابق دیسک') && !h.cls('jobSaveState').includes('job-ok'));
    await h.advance(3500);
    report('C27 ... the first autosave writes it, with base=none (the page saw no file), and the disk has it', saves(h).length === 1 && saves(h)[0].query.base === 'none' && JSON.parse(srv.work.text).components.length === 1 && JSON.parse(srv.work.text).components[0].ref === 'MINE' && h.cls('jobSaveState').includes('job-ok'));
    h.off();
  }

  // ---------- C28. the frame is asked about WHERE the origin is used, once per state; a declined question sends and changes nothing
  {
    const OTHER = { x: 100.5, y: 50.25, frame: { datum_id: 'sh-aaaaaaaaaa', datum_source: 'switch_home', taught_at: '2026-11-09T09:00:00.000Z' } };
    const srv = makeServer();
    srv.putWork(JOB_A({ board_origin: OTHER }));
    const h = await open({ server: srv });
    const nReq = h.requests.length;
    h.answers.push(false);
    await h.page('gotoBoardOrigin()');
    report('C28 «رفتن به مبدأ» with an origin taught in another frame asks first (a question that names the frame, the action and the E-Stop) and, declined, sends NOTHING (no moveto, no request at all) and says so in the log', h.confirms.length === 1 && h.confirms[0].includes('قابی غیر از قاب فعلی') && h.confirms[0].includes('رفتن به مبدأ برد') && h.confirms[0].includes('E-Stop') && h.requests.length === nReq && h.text('jobLogBox').includes('انجام نشد'));
    h.answers.push(false);
    await h.page('gotoBoardOrigin()');
    report('C28 ... a declined question is asked again at the next press (only «go on» is remembered)', h.confirms.length === 2 && h.requests.length === nReq);
    h.page('selectedIdx = 0');
    const c0 = JSON.stringify(compsNow(h)[0]);
    h.answers.push(false);
    h.page('confirmSelectedPosition()');
    report('C28 «موقعیت درست است» (a WRITE worked out from the origin) asks too, says the shift stays in the number it stores, and, declined, changes nothing: the part is not marked verified and its position is as it was', h.confirms.length === 3 && h.confirms[2].includes('جابه‌جایی در عدد ثبت‌شده') && JSON.stringify(compsNow(h)[0]) === c0 && h.requests.length === nReq);
    h.answers.push(false);
    h.page("teachPitch('x')");
    report('C28 the panel pitch (a write) asks too and, declined, leaves the panel as it was', h.confirms.length === 4 && h.page('JSON.stringify(panel)') === JSON.stringify({ cols: 1, rows: 1, pitch_x: 0, pitch_y: 0, skip: [] }) && h.requests.length === nReq);
    h.answers.push(true);
    const g1 = h.page("jobUseGate('write', 'a')");
    const g2 = h.page("jobUseGate('write', 'b')");
    const nAfterWrite = h.confirms.length;
    h.answers.push(true);
    const g3 = h.page("jobUseGate('move', 'c')");
    const g4 = h.page("jobUseGate('move', 'd')");
    report('C28 «go on» is asked once per KIND of use: after it, more writes and more moves in the same state ask nothing (a loop over forty parts asks once)', g1 === true && g2 === true && g3 === true && g4 === true && nAfterWrite === 5 && h.confirms.length === 6);
    h.status.datum_id = 'sh-bbbbbbbbbb';
    await h.advance(2500);
    h.answers.push(true);
    const g5 = h.page("jobUseGate('write', 'e')");
    report('C28 ... and it is asked again when the frame in force changes (the remembered answer was about another state)', g5 === true && h.confirms.length === 7);
    h.status.datum_id = 'sh-aaaaaaaaaa';
    await h.advance(2500);
    const nSame = h.confirms.length;
    report('C28 in the frame the origin was taught in nothing is asked, for a move or a write', h.page("jobUseGate('write', 'f')") === true && h.page("jobUseGate('move', 'g')") === true && h.confirms.length === nSame);
    h.status.datum_set = false; h.status.datum_id = '';
    await h.advance(2500);
    report('C28 with no datum in force there is nothing to compare with, and nothing is asked here', h.page("jobUseGate('move', 'h')") === true && h.page("jobUseGate('write', 'i')") === true && h.confirms.length === nSame);
    h.off();
    const srv2 = makeServer();
    srv2.putWork(JOB_A({ board_origin: { x: 100.5, y: 50.25 } }));
    const h2 = await open({ server: srv2 });
    h2.answers.push(false);
    const u1 = h2.page("jobUseGate('write', 'تأیید موقعیت R1')");
    const u2 = h2.page("jobUseGate('move', 'x')");
    report('C28 an origin with no frame (every job from before P2): a WRITE asks (the question says the frame is unknown and how to fix it) and, declined, is not done; a MOVE asks nothing', u1 === false && h2.confirms.length === 1 && h2.confirms[0].includes('نامعلوم') && h2.confirms[0].includes('ثبت مبدأ') && u2 === true && h2.confirms.length === 1);
    h2.off();
  }

  // ---------- C29. «the same frame» never stands alone: every visible line carries what is known about how closely Home repeats
  {
    const srv = makeServer();
    srv.putWork(JOB_A());
    const h = await open({ server: srv });
    const NOTM = 'تکرارپذیری Home اندازه‌گیری نشده است';
    const lines = () => [h.text('jobBanner'), h.text('originFrameNote'), h.text('jobRunFrameLine')];
    report('C29 same frame: the banner, the note under the origin and the run card each say that Home\'s repeatability is NOT measured (the chip\'s tooltip is not enough: a touch screen never shows it)', lines().every(t => t.includes(NOTM)), lines().join(' | '));
    h.page("FRM.view = { summary: { measured: true, resets: 6, min_resets: 5, dx: { min: -0.01, max: 0.02, std: 0.01 }, dy: { min: 0, max: 0.02, std: 0.01 }, worst_mm: 0.03 } }; jobOnFrameChecks();");
    report('C29 ... when the reference check\'s summary says measured, the same lines say so (the words follow the measurement; they are not a constant that goes stale) and no longer say NOT measured', lines().every(t => t.includes('اندازه‌گیری شده') && !t.includes(NOTM)), lines().join(' | '));
    h.page('FRM.view = null; jobOnFrameChecks();');
    report('C29 ... when that answer is gone (the list was not read) they say NOT measured again', lines().every(t => t.includes(NOTM)));
    h.page("FRM.view = { problem: 'unreadable', summary: { measured: true } }; jobOnFrameChecks();");
    report('C29 ... a list that came with a problem is never taken as a measurement', lines().every(t => t.includes(NOTM)));
    h.page("FRM.view = { summary: { measured: false, resets: 2, min_resets: 5 } }; jobOnFrameChecks();");
    report('C29 ... a summary that says «not measured» is not measured, whatever else it holds', lines().every(t => t.includes(NOTM)));
    h.page("FRM.view = { get summary() { throw new Error('boom'); } }; jobOnFrameChecks();");
    report('C29 ... an answer that throws when it is read is never taken as a measurement either: the default words (NOT measured) stand and the page does not throw', h.page('jobRepeatNow()') === null && lines().every(t => t.includes(NOTM)) && h.errors.length === 0, errText(h));
    h.page('FRM.view = null');
    h.off();
  }

  // ---------- C30. a named job that is gone from the disk is not made again by an explicit save
  {
    const srv = makeServer();
    srv.putWork(JOB_A({ slot: 'Gone-1' }));
    const h = await open({ server: srv });
    report('C30 a working copy that says it came from a named job that is no longer on the disk is put back WITHOUT that name (an explicit save would otherwise make the job again), and the banner says so', h.page('JOB.slot') === '' && h.text('jobBanner').includes('دیگر روی دیسک نیست') && compsNow(h).length === 3);
    h.off();
    const srv2 = makeServer();
    srv2.putJob('Board-A', JOB_A({ slot: 'Board-A' }));
    srv2.putWork(JOB_A({ slot: 'Board-A' }));
    const h2 = await open({ server: srv2 });
    const slotAtBoot = h2.page('JOB.slot');
    srv2.jobs.delete('board-a');
    mutate(h2, 'components[0].feeder = 5; refreshPlacement();');
    const a0 = h2.alerts.length;
    const ok = await h2.page('saveJob()');
    report('C30 an explicit save after the named job was deleted from another window writes the working copy, sends NO named save (the job is not made again), drops the slot, and tells the operator twice (an alert and the log)', slotAtBoot === 'Board-A' && ok === true && saves(h2).length === 1 && saves(h2)[0].query.kind === 'manual' && JSON.parse(srv2.work.text).slot === '' && jobPosts(h2).filter(r => r.path === '/api/jobs/save').length === 0 && !srv2.jobs.has('board-a') && h2.page('JOB.slot') === '' && h2.alerts.length === a0 + 1 && h2.alerts[a0].includes('دیگر روی دیسک نیست') && h2.text('jobLogBox').includes('دیگر روی دیسک نیست'));
    h2.off();
  }

  // ---------- C31. a save refused because a run is going waits for the run to END; it is not retried every five seconds
  {
    const srv = makeServer();
    srv.putWork(JOB_A());
    const h = await open({ server: srv });
    const n0 = saves(h).length;
    h.page("PRD.view = { state: 'running' }");
    srv.saveDefault = { refuse: 'run_busy', why: 'A run is in progress' };
    mutate(h, 'components[0].feeder = 5; refreshPlacement();');
    await h.advance(3000);
    const n1 = saves(h).length;
    await h.advance(120000);
    report('C31 a save refused because a run is going is sent ONCE and then waits for the run to end: two minutes later still no second request (every refusal is a row in the journal), and the chip says it waits', n1 === n0 + 1 && saves(h).length === n1 && h.page('JOB.busy') === true && h.text('jobSaveState').includes('در حین اجرا') && h.page('JOB.failed') === '');
    h.page('PRD.view = null');
    srv.saveDefault = 'ok';
    await h.advance(7000);
    report('C31 ... the first request after the run ends goes by itself, and the change is on the disk', saves(h).length === n1 + 1 && JSON.parse(srv.work.text).components[0].feeder === 5 && h.cls('jobSaveState').includes('job-ok') && h.page('JOB.busy') === false);
    h.off();
  }

  // ---------- C32. the named half of a save failing is shown, and a save-as whose working copy was not written does not say «saved»
  {
    const srv = makeServer();
    srv.putJob('Board-A', JOB_A({ slot: 'Board-A' }));
    srv.putWork(JOB_A({ slot: 'Board-A' }));
    const h = await open({ server: srv });
    srv.saveAsMode = 'refuse';
    mutate(h, 'components[0].feeder = 5; refreshPlacement();');
    const a0 = h.alerts.length;
    const ok = await h.page('saveJob()');
    report('C32 an explicit save whose NAMED half the server refuses says so twice (an alert now and a line in the log that stays): the working copy is on the disk, the named job is not changed, and the reason is shown', ok === true && JSON.parse(srv.work.text).components[0].feeder === 5 && JSON.parse(srv.jobs.get('board-a').text).components[0].feeder === 1 && h.alerts.length === a0 + 1 && h.alerts[a0].includes('در کار «Board-A» نوشته نشد') && h.alerts[a0].includes('disk full') && h.text('jobLogBox').includes('در کار «Board-A» نوشته نشد'));
    srv.saveAsMode = 'working_fail';
    h.page("document.getElementById('jobNameInput').value = 'Board-W'");
    const workBefore = srv.work.text;
    const r = await h.page('jobSaveAs()');
    const msg = h.text('jobPickMsg');
    report('C32 a save-as where the named file is written and the working copy is NOT (working_ok false) says so instead of «saved»: an amber picker line with the reason, a line in the log, the slot is the new name, and the page stays unsaved so autosave tries again', r === true && srv.jobs.has('board-w') && srv.work.text === workBefore && h.cls('jobPickMsg').includes('job-warn') && msg.includes('نوشته نشد') && msg.includes('locked') && !msg.startsWith('ذخیره شد') && h.text('jobLogBox').includes('کار جاری (job.json) نوشته نشد') && h.page('JOB.slot') === 'Board-W' && h.page('jobDirtyNow()') === true, msg);
    srv.saveAsMode = 'ok';
    await h.advance(3600);
    report('C32 ... and the autosave then writes the working copy (with the new slot) by itself, and the page ends clean', JSON.parse(srv.work.text).slot === 'Board-W' && h.page('jobDirtyNow()') === false && h.cls('jobSaveState').includes('job-ok'));
    h.off();
  }

  // ---------- C33. a name is text: it goes through the query encoded, comes back as the server spells it, and is drawn escaped
  {
    const srv = makeServer();
    const h = await open({ server: srv });
    mutate(h, 'components.push(' + JSON.stringify(COMP('N1', 0)) + '); refreshPlacement();');
    for (const bad of ['a&b #1+2 %20', 'x<b>y</b>']) {
      const p0 = h.alerts.length;
      h.page(`document.getElementById('jobNameInput').value = ${JSON.stringify(bad)}`);
      const r = await h.page('jobSaveAs()');
      const sent = jobPosts(h).filter(q => q.path === '/api/jobs/save').pop();
      report(`C33 a name with characters the server refuses (${JSON.stringify(bad)}) reaches the server exactly as typed (encoded: & # + % do not split the query), is refused in Persian, and nothing is made`, r === false && sent && sent.query.name === bad && h.alerts.length === p0 + 1 && PERSIAN.test(h.alerts[p0]) && srv.jobs.size === 0 && !h.markup('jobPickMsg').includes('<b>'));
    }
    const nice = 'برد‌اول (۱).v2';
    h.page(`document.getElementById('jobNameInput').value = ${JSON.stringify(nice)}`);
    const r2 = await h.page('jobSaveAs()');
    const sent2 = jobPosts(h).filter(q => q.path === '/api/jobs/save').pop();
    report('C33 a Persian name with a half-space, digits, parentheses and a dot goes through as it is, becomes the page\'s slot, and the job bar shows it in «»', r2 === true && sent2.query.name === nice && h.page('JOB.slot') === nice && h.text('jobBarName') === '«' + nice + '»');
    const nfd = 'école';
    h.page(`document.getElementById('jobNameInput').value = ${JSON.stringify(nfd)}`);
    await h.page('jobSaveAs()');
    const sent3 = jobPosts(h).filter(q => q.path === '/api/jobs/save').pop();
    report('C33 a name typed in decomposed Unicode is sent in composed form (one name however it was typed)', sent3.query.name === 'école' && sent3.query.name === nfd.normalize('NFC') && sent3.query.name !== nfd);
    srv.putJob('<b>x</b>', JOB_A());
    await h.page('jobPickerRefresh()');
    const mk = h.markup('jobPickList');
    report('C33 a job whose name is markup is drawn as text in the picker (escaped), and its buttons name the row by index, not by the name', mk.includes('&lt;b&gt;x&lt;/b&gt;') && !mk.includes('<b>x') && /onclick="jobOpen\(\d+\)"/.test(mk) && !mk.includes("jobOpen('"));
    h.off();
    const h2 = await open({ server: srv });
    report('C33 and the next boot puts the job back under the name the last save-as gave it (the name survives the disk and the query)', h2.errors.length === 0 && h2.page('JOB.slot') === 'école' && h2.text('jobBarName') === '«école»' && compsNow(h2).length === 1);
    h2.off();
  }

  // ---------- C34. an emptied page is written like any other change (the behaviour as it is, not a guarantee)
  {
    const srv = makeServer();
    srv.putWork(JOB_A());
    const h = await open({ server: srv });
    mutate(h, 'components = []; boardOrigin = null; refreshPlacement();');
    await h.advance(3500);
    report('C34 a page the operator has emptied on purpose (every part removed, the origin cleared) is written as an empty job by the autosave, like any other change: the DISK\'S previous version is only in job.json.bak until the next write (one generation) and in jobs/ if it was saved under a name. This is the documented behaviour, there is no guard against an emptied page', saves(h).length === 1 && bodyOf(saves(h)[0]).components.length === 0 && bodyOf(saves(h)[0]).board_origin === null);
    h.off();
  }

  // ---------- C35. the edges the first rounds of checks left standing: a load that meets a vanished name, a retry that is not for this hold, a list that cannot be read at an explicit save, and a question that cannot be worked out
  {
    // a LOAD (not only the boot) puts the job back without a named-job name the disk no longer holds
    const srv = makeServer();
    srv.putWork(JOB_A());
    const h = await open({ server: srv });
    srv.putWork(JOB_A({ slot: 'Gone-2' }));
    h.answers.push(true);
    const okL = await h.page('loadJob()');
    report('C35 «بارگذاری کار ذخیره‌شده» of a working copy that says it came from a named job that is gone from the disk puts the job back WITHOUT that name (an explicit save would otherwise make the job again), and the banner says so', okL === true && h.page('JOB.slot') === '' && h.text('jobBanner').includes('دیگر روی دیسک نیست') && compsNow(h).length === 3 && saves(h).length === 0, h.text('jobBanner'));
    // the retry button is for a hold that is a failed READ, and for nothing else
    h.page("JOB.hold = 'conflict'");
    const nReq = h.requests.length;
    const rr = await h.page('jobRetryBoot()');
    report('C35 «خواندن دوباره» does nothing under any hold but a failed read: no request is made, the hold stays, the page stays booted', rr === false && h.requests.length === nReq && h.page('JOB.hold') === 'conflict' && h.page('JOB.booted') === true);
    h.page("JOB.hold = ''");
    // a question that cannot be worked out does not stop the page: it is not asked and nothing is refused
    const nConf = h.confirms.length;
    const g = h.page("(() => { const keep = boardOrigin; boardOrigin = { x: 1, y: 2, get frame() { throw new Error('boom'); } }; try { return jobUseGate('move', 'x'); } finally { boardOrigin = keep; } })()");
    report('C35 a frame question that cannot be worked out (the origin cannot be read) is not asked and does not stop the move: the page was never able to refuse on its own (the question is a belief-check, not a stop), and nothing throws', g === true && h.confirms.length === nConf && h.errors.length === 0, errText(h));
    h.off();
    // an explicit save whose LIST of named jobs cannot be read
    const srv2 = makeServer();
    srv2.putJob('Board-A', JOB_A({ slot: 'Board-A' }));
    srv2.putWork(JOB_A({ slot: 'Board-A' }));
    const h2 = await open({ server: srv2 });
    srv2.listMode = 'throw';
    mutate(h2, 'components[0].feeder = 5; refreshPlacement();');
    const a0 = h2.alerts.length;
    const okS = await h2.page('saveJob()');
    report('C35 an explicit save whose list of named jobs cannot be read writes the working copy, makes NO named save (it is not known whether that job is still there), and says so twice: an alert now and a line in the log that stays', okS === true && saves(h2).length === 1 && JSON.parse(srv2.work.text).components[0].feeder === 5 && jobPosts(h2).filter(r => r.path === '/api/jobs/save').length === 0 && JSON.parse(srv2.jobs.get('board-a').text).components[0].feeder === 1 && h2.alerts.length === a0 + 1 && h2.alerts[a0].includes('فهرست کارها خوانده نشد') && h2.text('jobLogBox').includes('فهرست کارها خوانده نشد'));
    h2.off();
  }

  // ---------- C36. the small things a cosmetic-looking breakage would take away
  {
    // a conflict is announced, not only held
    const srv = makeServer();
    srv.putWork(JOB_A());
    const h = await open({ server: srv });
    srv.putWork(JOB_A({ name: 'other.csv', components: [COMP('X1', 0)] }));
    mutate(h, 'components[0].feeder = 5; refreshPlacement();');
    await h.advance(3500);
    report('C36 a conflict is announced, not only held: a line in the action log and a toast, in Persian', h.page('JOB.hold') === 'conflict' && h.text('jobLogBox').includes('ذخیرهٔ خودکار متوقف شد') && h.text('refusalToast') !== '' && PERSIAN.test(h.text('refusalToast')), h.text('refusalToast'));
    h.off();
    // a file name that is markup is text in the banner
    const srvE = makeServer();
    srvE.putWork(JOB_A({ name: '<img src=x onerror=1>.csv' }));
    const hE = await open({ server: srvE });
    report('C36 a file name that is markup is drawn as text in the banner (escaped), never as an element', hE.markup('jobBanner').includes('&lt;img') && !hE.markup('jobBanner').includes('<img'), hE.markup('jobBanner').slice(0, 200));
    hE.off();
    // rename: the same name sends nothing, a decomposed name is sent composed; an open waits for another action
    const srvR = makeServer();
    srvR.putJob('Board-A', JOB_A({ slot: 'Board-A' }));
    const hR = await open({ server: srvR });
    await hR.page('jobPickerRefresh()');
    const renames = () => jobPosts(hR).filter(r => r.path === '/api/jobs/rename');
    const nR0 = renames().length;
    hR.prompts.queue.push('Board-A');
    const rS = await hR.page('jobRename(0)');
    report('C36 a rename to the name the job already has sends nothing and says the name did not change', rS === false && renames().length === nR0 && hR.text('jobPickMsg').includes('نام عوض نشد'));
    hR.prompts.queue.push('e\u0301cole');
    await hR.page('jobRename(0)');
    const rq = renames().pop();
    report('C36 a new name typed in decomposed Unicode is sent in composed form (one name however it was typed)', !!rq && rq.query.to === 'école' && rq.query.to !== 'e\u0301cole');
    const loads = () => jobPosts(hR).filter(r => r.path === '/api/jobs/load');
    await hR.page('jobPickerRefresh()');
    hR.page('JOB.op = true');
    const nL0 = loads().length;
    const oG = await hR.page('jobOpen(0)');
    hR.page('JOB.op = false');
    report('C36 an open pressed while another action is running does nothing: no request is made', oG === false && loads().length === nL0);
    hR.off();
    // answers that never came: the list of what the page sent is capped
    const srvU = makeServer();
    srvU.putWork(JOB_A());
    const hU = await open({ server: srvU });
    srvU.saveDefault = 'throw';
    mutate(hU, 'components[0].feeder = 5; refreshPlacement();');
    await hU.advance(90000);
    report('C36 the page remembers at most three of its own writes whose answer never came (five were lost)', hU.page('JOB.failCount') >= 5 && hU.page('JOB.unsure.length') === 3, String(hU.page('JOB.failCount')) + ' / ' + String(hU.page('JOB.unsure.length')));
    hU.off();
    // putting the disk's job on the page ends an autosave failure
    const srvF = makeServer();
    srvF.putWork(JOB_A());
    const hF = await open({ server: srvF });
    srvF.saveDefault = { refuse: 'job_write_failed', why: 'The working job could not be written: disk full' };
    mutate(hF, 'components[0].feeder = 5; refreshPlacement();');
    await hF.advance(3000);
    const redBefore = hF.cls('jobSaveState').includes('job-bad');
    srvF.saveDefault = 'ok';
    hF.answers.push(true);
    const okF = await hF.page('loadJob()');
    report('C36 putting the disk\'s job on the page ends an autosave failure: no red chip, no failure state, nothing left to retry', redBefore && okF === true && hF.page('JOB.failed') === '' && hF.page('JOB.failCount') === 0 && !hF.cls('jobSaveState').includes('job-bad'));
    hF.off();
  }
} catch (e) {
  report('C: the test itself did not throw', false, String((e && e.stack) || e));
}

// ============================== D. what the page showed, and where the requests went ==============================
const sessions = allSessions;
report(`D: ${sessions.length} page sessions were run, and the page threw nothing in any of them`, sessions.length >= 18 && sessions.every(h => h.errors.length === 0), sessions.map((h, i) => h.errors.length ? `#${i}: ${errText(h)}` : '').filter(Boolean).join(' | '));
const badShown = shown.filter(([tag, t]) => BAD_WORDS.test(t.replace(/«[^»]*»/g, '')));
report(`D: none of the ${shown.length} sentences the page showed (chips, banners, notes, questions, refusals) says undefined, NaN, null or [object]` + (badShown.length ? ': ' + badShown.slice(0, 3).map(([k, t]) => `${k}: ${t.slice(0, 60)}`).join(' | ') : ''), badShown.length === 0);
const notPersian = shown.filter(([tag, t]) => !PERSIAN.test(t) && !/^[\s\d.:\-/X=Y]+$/.test(t) && !/^«[^»]*»$/.test(t));   // a job named in Latin letters is shown as «name»
report('D: every sentence the page showed is Persian' + (notPersian.length ? ': ' + notPersian.slice(0, 3).map(([k, t]) => `${k}: ${t.slice(0, 60)}`).join(' | ') : ''), notPersian.length === 0);
const allReqs = sessions.flatMap(h => h.requests);
report('D: every request of every session went to this PC (the page\'s own server and its two local helper services), and not one to a machine address (192.168.x.x)', allReqs.length > 100 && allReqs.every(r => /^localhost:\d+$/.test(r.origin)) && allReqs.filter(r => r.path.startsWith('/api/job')).every(r => r.origin === 'localhost:8080'));
const jobRoutesSent = uniq(allReqs.filter(r => r.path.startsWith('/api/job')).map(r => r.method + ' ' + r.path)).sort();
report('D: the job routes the page used are exactly its seven: ' + jobRoutesSent.join(', '), jobRoutesSent.join(',') === ['GET /api/job/load', 'GET /api/jobs/list', 'POST /api/job/save', 'POST /api/jobs/delete', 'POST /api/jobs/load', 'POST /api/jobs/rename', 'POST /api/jobs/save'].join(','));
const posts = allReqs.filter(r => r.method === 'POST' && !r.path.startsWith('/api/job'));
const MOTION = /\/api\/(move|moveto|jog|home|reset|arm|disarm|stop|valve|head|feeder|conveyor|pump|clamp|z\/|run\/start|tip|goto)/;
report('D: no request of any session moved anything: no POST outside the job routes was a motion, valve, feeder, conveyor, head or run-start route' + (posts.filter(r => MOTION.test(r.path)).length ? ': ' + uniq(posts.filter(r => MOTION.test(r.path)).map(r => r.path)).join(', ') : ''), posts.filter(r => MOTION.test(r.path)).length === 0);
report('D: no job request carried the work of another job route\'s kind: every GET of a job route has no body and every POST to a save has a JSON object body', allReqs.filter(r => r.path.startsWith('/api/job') && r.method === 'GET').every(r => r.body === null) && allReqs.filter(r => r.path === '/api/job/save' || r.path === '/api/jobs/save').every(r => { try { const b = JSON.parse(r.body); return b && typeof b === 'object' && !Array.isArray(b); } catch (e) { return false; } }));
report('D: no save of any session was sent without a reason: every /api/job/save carried kind=auto or kind=manual', allReqs.filter(r => r.path === '/api/job/save').every(r => r.query.kind === 'auto' || r.query.kind === 'manual'));
for (const h of sessions) h.off();
done();
