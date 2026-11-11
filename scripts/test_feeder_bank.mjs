// Offline test of the feeder bank model (S2, 2026-11-11): the PURE part of the page's FBK block, between `// === FBK PURE BEGIN ===` and
// `// === FBK PURE END ===` of webui/index.html. It is the one implementation: this file runs that very text, alone, in an EMPTY vm context
// (no document, no window, no fetch, no clock, no storage), so a reference to anything of the page would throw here, and it checks the text
// for such references as well. Nothing is contacted and nothing moves. The page's use of the model (the grid, the next-feeder button, the
// predicted visit) is tested in scripts/test_feeder_guide_page.mjs.
//
//   node scripts/test_feeder_bank.mjs [path/to/index.html]
//
// What it is: the feeders stand in rows (banks) of equal spacing. From the pockets an operator TAUGHT (feeder number -> gantry x, y and the datum
// the point was taught under) and a bank CONFIGURATION (data, with a validator) the model fits each row as a straight line of equally spaced
// pockets by least squares, PREDICTS every pocket of the row (kept apart from the taught ones), finds the pitch, its spread and the direction,
// names the outliers (and says on what rule), reports coverage (taught / missing / stale), refuses to predict from fewer than two usable points
// and says why, never mixes points of different datums silently (it reports the groups), and gives one number for how well two facing rows
// agree. Every state has Persian wording.
//
// What this file proves, in order:
//   1  the region is found, is pure by its text and by being run alone, is deterministic, does not change its inputs, and its helpers (numbers
//      and ranges in Persian) are what they should be;
//   2  the configuration validator: the owner's layout and other layouts (three banks of ten, columns along Y, a reversed second row) are
//      accepted; every kind of bad configuration is refused with a code, a path and a Persian sentence, all problems listed, nothing ignored
//      in silence, and the accepted configuration is normalized and frozen;
//   3  exact synthetic rows: known pitch, direction and origin come back exactly, from two points and from many, tilted and not, along Y too;
//   4  noise: the fit is the least-squares line (checked against an independently written oracle), with a pitch standard error, a spread of
//      the neighbouring spacing, and a prediction uncertainty that grows away from the taught points;
//   5  outliers: a planted wrong feeder is found and the predictions are not dragged by it; the rule (floor, scatter, half a pitch) is exercised
//      on each of its three terms; small rows (three or four points) are judged by what the data can support and no more (suspects, not a guess);
//   6  coverage and refusals: missing points, one point only, no points, only stale points, degenerate points: no prediction and the reason;
//   7  datums: a point in another frame is stale and never mixed into the fit; the home-switch rule (two home-switch ids are one frame); an
//      unknown current datum; the groups are reported; nothing about the server's warn-not-refuse decision is touched;
//   8  facing rows: the cross-bank number is exact on exact data, moves with a real shift, and warns past half a pitch; a reversed second row
//      is a configuration, and a wrong configuration of it is reported, not hidden;
//   9  other layouts: three banks of ten; a different feeder count;
//  10  the next feeder to teach, in order; wrapping; what is left when nothing is;
//  11  garbage in: points out of range, not numbers, taught that is not an object: listed in `ignored` with Persian, never thrown;
//  12  statistics on synthetic rows (deterministic seeds): the false-flag rate and the detection rate of the rule, the figures docs/CYCLE-DATA.md
//      quotes, including the one thing it cannot see (a slip under half a pitch in a row of four);
//  13  Persian wording: every state and every warning is Persian text, none says undefined or NaN.
//
// WARNING Nothing here is a safety function, and neither is the model. A prediction is a line fitted through points taught by eye: it is NOT a
// measurement, and a green run here says only that the arithmetic is the arithmetic, not where a pocket is. The standing residuals are
// unchanged: a single-channel E-stop that needs a person; no external device monitoring (EDM); no guard interlock; no controller- or
// drive-enforced travel limit (the soft limits live only in the PowerShell host); racking (Y1 against Y2) undetected; the vendor boards
// acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven. Not verified here: anything on the machine.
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
const uniq = a => [...new Set(a)].sort();
const PERSIAN = /[؀-ۿ]/;
const clone = o => (o === undefined ? undefined : JSON.parse(JSON.stringify(o)));
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const near = (a, b, tol) => typeof a === 'number' && typeof b === 'number' && Math.abs(a - b) <= tol;

// ============================== 1. the region, its purity, and the helpers ==============================
const html = readFileSync(pagePath, 'utf8').replace(/^﻿/, '');
const i0 = html.indexOf('// === FBK PURE BEGIN ===');
const i1 = html.indexOf('// === FBK PURE END ===');
report('the pure region is found in the page, once each marker, inside the FBK block', i0 > 0 && i1 > i0 && html.indexOf('// === FBK PURE BEGIN ===', i0 + 1) < 0 && html.indexOf('// === FBK BEGIN ===') > 0
  && html.indexOf('// === FBK BEGIN ===') < i0 && html.indexOf('// === FBK END ===') > i1);
const region = html.slice(i0, i1 + '// === FBK PURE END ==='.length);
const noComments = region.split('\n').map(l => l.replace(/\/\/.*$/, '')).join('\n');   // the region has no '//' inside a string literal (checked below)
report('no string of the region holds «//» (so removing line comments is exact)', !/(['"`])[^'"`\n]*\/\/[^'"`\n]*\1/.test(noComments));
const FORBIDDEN = /\b(document|window|globalThis|self|fetch|XMLHttpRequest|localStorage|sessionStorage|indexedDB|setTimeout|setInterval|requestAnimationFrame|Date|performance|require|process|import|eval|Function|console|alert|confirm|prompt|navigator|location|serverFetch|esc|FDH|FBK|machineState|reachDeclared)\b|Math\.random|\bfdh[A-Za-z]*/;
const hit = FORBIDDEN.exec(noComments);
report('by its text the region names no page global, no network, no clock, no storage, no random', hit === null, hit ? hit[0] : '');
report('the region is plain: no template-free DOM or timer calls, and every function in it is prefixed fbk (so nothing of the page can be shadowed)',
  [...noComments.matchAll(/^(?:async\s+)?function\s+([A-Za-z_$][\w$]*)|^(?:const|let|var)\s+([A-Za-z_$][\w$]*)/gm)].every(m => /^(fbk|FBK_)/.test(m[1] || m[2])));

// P1 (2026-11-11): the frame comparison is the page's ONE shared function (the DFR block, datumFrameVerdict), not a copy in this region. The region calls
// datumSameFrame / datumIdIsStable and nothing else outside itself, and the DFR block is as pure as the region (scripts/test_frame_page.mjs checks that
// and holds it to the server's table), so it is loaded into the same EMPTY context first.
const d0 = html.indexOf('// === DFR BEGIN ===');
const d1 = html.indexOf('// === DFR END ===');
report('the shared frame comparison (the DFR block) is found once, before the FBK block', d0 > 0 && d1 > d0 && html.indexOf('// === DFR BEGIN ===', d0 + 1) < 0 && d1 < html.indexOf('// === FBK BEGIN ==='));
const dfrRegion = html.slice(d0, d1 + '// === DFR END ==='.length);
const outside = [...noComments.matchAll(/\b(datum[A-Za-z]*)\s*\(/g)].map(m => m[1]);
report('the FBK region reaches outside itself only for the shared comparison (datumSameFrame, datumIdIsStable)', outside.every(n => n === 'datumSameFrame' || n === 'datumIdIsStable') && outside.length > 0, outside.join(','));
const ctx = vm.createContext({});
let loadErr = null;
try { vm.runInContext(dfrRegion, ctx); vm.runInContext(region, ctx); } catch (e) { loadErr = e; }
report('the DFR block and then the region run alone in an EMPTY vm context (no globals of any kind but the language\'s own)', loadErr === null, loadErr && String(loadErr.message));
if (loadErr) done();
const g = name => vm.runInContext(name, ctx);
const analyseRaw = g('fbkAnalyse'), nextRaw = g('fbkNext'), validateRaw = g('fbkValidateConfig');
const OWNER = g('FBK_DEFAULT_CONFIG');
const ownerCfg = () => clone(OWNER);
const CUR = { id: 'D1', source: 'switch_home' };
const analyse = (cfg, taught, opts) => clone(analyseRaw(cfg === undefined ? OWNER : cfg, taught, opts === undefined ? { current: CUR } : opts));
const next = (an, after) => clone(nextRaw(an, after === undefined ? null : after));
const validate = (cfg, count) => clone(validateRaw(cfg, count === undefined ? 80 : count));
const fa = g('fbkFa'), ranges = g('fbkRangesFa');
const deepFreeze = o => { if (o && typeof o === 'object' && !Object.isFrozen(o)) { Object.freeze(o); for (const k of Object.keys(o)) deepFreeze(o[k]); } return o; };

// A deterministic generator and a normal deviate.
function rng(seed) { let a = seed >>> 0; return () => { a = (a + 0x6D2B79F5) >>> 0; let t = a; t = Math.imul(t ^ (t >>> 15), t | 1); t ^= t + Math.imul(t ^ (t >>> 7), t | 61); return ((t ^ (t >>> 14)) >>> 0) / 4294967296; }; }
function gauss(r) { const u = 1 - r(), v = r(); return Math.sqrt(-2 * Math.log(u)) * Math.cos(2 * Math.PI * v); }

// Taught points of one row: feeder numbers first + k for each k of `ks`, at origin + k * step, plus `over[k] = [dx, dy]`, in datum D1 (home switches).
function row(first, ox, oy, sx, sy, ks, over, datum) {
  const o = {};
  const d = datum || { datum_id: 'D1', datum_source: 'switch_home' };
  for (const k of ks) { const e = (over && over[k]) || [0, 0]; o[String(first + k)] = Object.assign({ x: ox + k * sx + e[0], y: oy + k * sy + e[1] }, d); }
  return o;
}
const both = (...parts) => Object.assign({}, ...parts);
// An independent least-squares line through { k, x, y } (the normal equations, written differently from the model's centred form).
function oracle(pts) {
  const n = pts.length;
  let sk = 0, skk = 0, sx = 0, sy = 0, skx = 0, sky = 0;
  for (const p of pts) { sk += p.k; skk += p.k * p.k; sx += p.x; sy += p.y; skx += p.k * p.x; sky += p.k * p.y; }
  const den = n * skk - sk * sk;
  const bx = (n * skx - sk * sx) / den, by = (n * sky - sk * sy) / den;
  return { bx, by, ax: (sx - bx * sk) / n, ay: (sy - by * sk) / n };
}
const at = (L, k) => ({ x: L.ax + L.bx * k, y: L.ay + L.by * k });

{
  // helpers
  report('fbkFa: Persian digits, «٫» as the decimal point, a minus in front, no minus for a value that rounds to zero, «نامعلوم» for what is not a number',
    fa(1.5, 2) === '۱٫۵۰' && fa(12, 0) === '۱۲' && fa(-1.234, 3) === '‎−۱٫۲۳۴' && fa(-0.004, 2) === '۰٫۰۰' && fa(NaN) === 'نامعلوم' && fa('3') === 'نامعلوم' && fa(undefined) === 'نامعلوم' && fa(Infinity) === 'نامعلوم' && fa(0.5) === '۰٫۵۰');
  report('fbkRangesFa: runs of consecutive numbers are «a تا b», two neighbours are «a، b», order and repeats do not matter, nothing is ""',
    ranges([1, 2, 3, 5]) === '۱ تا ۳، ۵' && ranges([1, 2]) === '۱، ۲' && ranges([]) === '' && ranges([5, 3, 4, 3]) === '۳ تا ۵' && ranges([1, 3, 5]) === '۱، ۳، ۵' && ranges([41, 42, 43, 44, 80]) === '۴۱ تا ۴۴، ۸۰');
  // determinism and no mutation: frozen inputs
  const taught = deepFreeze(both(row(1, 50, 100, 17.5, 0.03, [0, 3, 9, 39]), row(41, 50, 400, 17.5, 0.03, [0, 5, 39])));
  const cfg = deepFreeze(ownerCfg());
  const cur = deepFreeze({ id: 'D1', source: 'switch_home' });
  let threw = null, a1, a2;
  try { a1 = analyseRaw(cfg, taught, { current: cur }); a2 = analyseRaw(cfg, taught, { current: cur }); } catch (e) { threw = e; }
  report('the analysis of frozen inputs does not throw (it writes to none of its inputs) and the same inputs give the same answer twice', threw === null && same(clone(a1), clone(a2)), threw && threw.message);
  report('the owner\'s configuration of the page is frozen and the analysis leaves it unchanged', Object.isFrozen(OWNER) && Object.isFrozen(OWNER.banks[0]) && same(clone(OWNER), ownerCfg()) && a1.ok);
  const n1 = clone(nextRaw(a1, 3)), n2 = clone(nextRaw(a1, 3));
  report('fbkNext is deterministic', same(n1, n2));
}

// ============================== 2. the configuration ==============================
{
  const v = validate(ownerCfg());
  report('the owner\'s layout (two banks of forty, 1 to 40 and 41 to 80, 41 facing 1, both rows the same way along X) is a valid configuration',
    v.ok && v.config.banks.length === 2 && v.config.banks[0].first === 1 && v.config.banks[0].count === 40 && v.config.banks[1].first === 41 && v.config.banks[1].count === 40
    && v.config.banks.every(b => b.axis === 'x' && b.direction === 1) && v.config.facing.length === 1 && v.config.facing[0].map === 'same' && v.config.facing[0].a === 'A' && v.config.facing[0].b === 'B', JSON.stringify(v.problems));
  report('... and its rules are the stated defaults (floor 0.5 mm, 4 sigma, minimum pitch 1 mm)', same(v.config.rules, { outlier_floor_mm: 0.5, outlier_sigma: 4, min_pitch_mm: 1 }));
  report('the accepted configuration is a normalized copy and is frozen (a later edit of the object that was passed in cannot change it)',
    Object.isFrozen(validateRaw(ownerCfg(), 80).config) && Object.isFrozen(validateRaw(ownerCfg(), 80).config.banks[0]) && validateRaw(ownerCfg(), 80).config !== OWNER);
  const minimal = validate({ version: 1, banks: [{ id: 'A', first: 1, count: 5, axis: 'x' }] });
  report('a minimal configuration is accepted and filled in: the name «ردیف A», direction null (nothing declared), the default rules, no facing pairs',
    minimal.ok && minimal.config.banks[0].name === 'ردیف A' && minimal.config.banks[0].direction === null && same(minimal.config.rules, { outlier_floor_mm: 0.5, outlier_sigma: 4, min_pitch_mm: 1 }) && minimal.config.facing.length === 0 && minimal.config.id === '' && minimal.config.title === '');

  // other layouts that are valid
  const three = { version: 1, id: 'three', title: 'سه ردیف ده‌تایی', banks: [{ id: 'A', first: 1, count: 10, axis: 'x', direction: 1 }, { id: 'B', first: 11, count: 10, axis: 'x', direction: 1 }, { id: 'C', first: 21, count: 10, axis: 'x', direction: 1 }], facing: [{ a: 'A', b: 'B', map: 'same' }, { a: 'B', b: 'C', map: 'same' }] };
  report('three banks of ten (with two facing pairs) are a valid configuration of 30 feeders and of 80', validate(three, 30).ok && validate(three, 80).ok, JSON.stringify(validate(three, 30).problems));
  const cols = { version: 1, banks: [{ id: 'col1', first: 1, count: 20, axis: 'y', direction: -1 }, { id: 'col2', first: 21, count: 20, axis: 'y', direction: 1 }], facing: [{ a: 'col1', b: 'col2', map: 'reversed' }] };
  report('rows that run along Y, with opposite directions and the facing map «reversed», are valid', validate(cols, 40).ok, JSON.stringify(validate(cols, 40).problems));
  report('the same two rows with the facing map «same» are refused (opposite directions cannot be «same»)', (() => { const c = clone(cols); c.facing[0].map = 'same'; const r = validate(c, 40); return !r.ok && r.problems.some(p => p.code === 'facing_direction'); })());
  report('a direction of null on one row lets either map pass (nothing declared, nothing to contradict)', (() => { const c = clone(cols); c.banks[0].direction = null; c.facing[0].map = 'same'; return validate(c, 40).ok; })());
  report('a bank may sit anywhere in 1..feederCount: first 41, count 40 in a machine of 80; and one feeder alone is a bank', validate({ version: 1, banks: [{ id: 'Z', first: 41, count: 40, axis: 'x' }] }, 80).ok && validate({ version: 1, banks: [{ id: 'Z', first: 80, count: 1, axis: 'x' }] }, 80).ok);
  report('with no feeder count given the range is not checked (a configuration can be checked before the machine is read)', validate({ version: 1, banks: [{ id: 'Z', first: 500, count: 3, axis: 'x' }] }, null).ok);

  // refusals: [name, mutation of the owner's configuration, the code that must be among the problems, the path it must name]
  const R = [
    ['not an object: null', () => null, 'config_type', ''],
    ['not an object: a list', () => [], 'config_type', ''],
    ['not an object: text', () => '{"version":1}', 'config_type', ''],
    ['not an object: a number', () => 7, 'config_type', ''],
    ['an unknown top-level key (a misspelt «banks»)', c => { c.bankz = []; return c; }, 'config_unknown_key', 'bankz'],
    ['version missing', c => { delete c.version; return c; }, 'config_version', 'version'],
    ['version 2', c => { c.version = 2; return c; }, 'config_version', 'version'],
    ['version as text', c => { c.version = '1'; return c; }, 'config_version', 'version'],
    ['id is a number', c => { c.id = 7; return c; }, 'config_text', 'id'],
    ['title too long', c => { c.title = 'x'.repeat(121); return c; }, 'config_text', 'title'],
    ['basis too long', c => { c.basis = 'x'.repeat(601); return c; }, 'config_text', 'basis'],
    ['banks missing', c => { delete c.banks; return c; }, 'banks_type', 'banks'],
    ['banks not a list', c => { c.banks = {}; return c; }, 'banks_type', 'banks'],
    ['banks empty', c => { c.banks = []; return c; }, 'banks_empty', 'banks'],
    ['more than 64 banks', c => { c.banks = Array.from({ length: 65 }, (_, i) => ({ id: 'b' + i, first: i + 1, count: 1, axis: 'x' })); return c; }, 'banks_many', 'banks'],
    ['a bank that is not an object', c => { c.banks[1] = 5; return c; }, 'bank_type', 'banks[1]'],
    ['a bank with an unknown key (a misspelt «direction»)', c => { c.banks[0].directon = 1; return c; }, 'bank_unknown_key', 'banks[0].directon'],
    ['a bank id with a space', c => { c.banks[0].id = 'A B'; return c; }, 'bank_id', 'banks[0].id'],
    ['an empty bank id', c => { c.banks[0].id = ''; return c; }, 'bank_id', 'banks[0].id'],
    ['a bank id of 17 characters', c => { c.banks[0].id = 'a'.repeat(17); return c; }, 'bank_id', 'banks[0].id'],
    ['a bank id that is a number', c => { c.banks[0].id = 1; return c; }, 'bank_id', 'banks[0].id'],
    ['two banks with one id', c => { c.banks[1].id = 'A'; c.facing = []; return c; }, 'bank_id_duplicate', 'banks[1].id'],
    ['a bank name that is not text', c => { c.banks[0].name = 3; return c; }, 'bank_name', 'banks[0].name'],
    ['first = 0', c => { c.banks[0].first = 0; return c; }, 'bank_first', 'banks[0].first'],
    ['first = -3', c => { c.banks[0].first = -3; return c; }, 'bank_first', 'banks[0].first'],
    ['first = 1.5', c => { c.banks[0].first = 1.5; return c; }, 'bank_first', 'banks[0].first'],
    ['first as text', c => { c.banks[0].first = '1'; return c; }, 'bank_first', 'banks[0].first'],
    ['count = 0', c => { c.banks[0].count = 0; return c; }, 'bank_count', 'banks[0].count'],
    ['count = 401', c => { c.banks[0].count = 401; return c; }, 'bank_count', 'banks[0].count'],
    ['count = 2.5', c => { c.banks[0].count = 2.5; return c; }, 'bank_count', 'banks[0].count'],
    ['axis «z»', c => { c.banks[0].axis = 'z'; return c; }, 'bank_axis', 'banks[0].axis'],
    ['axis «X» (capital)', c => { c.banks[0].axis = 'X'; return c; }, 'bank_axis', 'banks[0].axis'],
    ['axis missing', c => { delete c.banks[0].axis; return c; }, 'bank_axis', 'banks[0].axis'],
    ['direction 2', c => { c.banks[0].direction = 2; return c; }, 'bank_direction', 'banks[0].direction'],
    ['direction 0', c => { c.banks[0].direction = 0; return c; }, 'bank_direction', 'banks[0].direction'],
    ['direction as text', c => { c.banks[0].direction = '1'; return c; }, 'bank_direction', 'banks[0].direction'],
    ['a bank past the last feeder (41 + 40 - 1 = 80 is fine, 42 + 40 - 1 = 81 is not)', c => { c.banks[1].first = 42; return c; }, 'bank_range', 'banks[1]'],
    ['two banks that overlap', c => { c.banks[1].first = 40; c.banks[1].count = 40; return c; }, 'bank_overlap', 'banks[0]'],
    ['two banks that touch by one feeder', c => { c.banks[1].first = 40; c.banks[1].count = 39; return c; }, 'bank_overlap', 'banks[0]'],
    ['facing not a list', c => { c.facing = {}; return c; }, 'facing_type', 'facing'],
    ['a facing entry that is not an object', c => { c.facing = [3]; return c; }, 'facing_type', 'facing[0]'],
    ['a facing entry with an unknown key', c => { c.facing[0].mapp = 'same'; return c; }, 'facing_unknown_key', 'facing[0].mapp'],
    ['facing names a bank that does not exist', c => { c.facing[0].b = 'Q'; return c; }, 'facing_unknown_bank', 'facing[0]'],
    ['a bank facing itself', c => { c.facing[0].b = 'A'; return c; }, 'facing_same_bank', 'facing[0]'],
    ['facing map «mirror»', c => { c.facing[0].map = 'mirror'; return c; }, 'facing_map', 'facing[0].map'],
    ['the same pair twice (A,B and B,A)', c => { c.facing.push({ a: 'B', b: 'A', map: 'same' }); return c; }, 'facing_duplicate', 'facing[1]'],
    ['facing rows of different counts', c => { c.banks[1].count = 39; return c; }, 'facing_counts', 'facing[0]'],
    ['facing rows along different axes', c => { c.banks[1].axis = 'y'; return c; }, 'facing_axis', 'facing[0]'],
    ['facing «same» with opposite directions', c => { c.banks[1].direction = -1; return c; }, 'facing_direction', 'facing[0]'],
    ['facing «reversed» with equal directions', c => { c.facing[0].map = 'reversed'; return c; }, 'facing_direction', 'facing[0]'],
    ['rules not an object', c => { c.rules = 5; return c; }, 'rules_type', 'rules'],
    ['a rule that does not exist', c => { c.rules.outlier_gate = 4; return c; }, 'rules_unknown_key', 'rules.outlier_gate'],
    ['floor below zero', c => { c.rules.outlier_floor_mm = -0.1; return c; }, 'rules_value', 'rules.outlier_floor_mm'],
    ['floor above 10 mm', c => { c.rules.outlier_floor_mm = 10.5; return c; }, 'rules_value', 'rules.outlier_floor_mm'],
    ['floor as text', c => { c.rules.outlier_floor_mm = '0.5'; return c; }, 'rules_value', 'rules.outlier_floor_mm'],
    ['floor NaN (null in JSON)', c => { c.rules.outlier_floor_mm = null; return c; }, 'rules_value', 'rules.outlier_floor_mm'],
    ['sigma gate 1.9 (below 2)', c => { c.rules.outlier_sigma = 1.9; return c; }, 'rules_value', 'rules.outlier_sigma'],
    ['sigma gate 10.1', c => { c.rules.outlier_sigma = 10.1; return c; }, 'rules_value', 'rules.outlier_sigma'],
    ['minimum pitch 0', c => { c.rules.min_pitch_mm = 0; return c; }, 'rules_value', 'rules.min_pitch_mm'],
    ['minimum pitch 1001', c => { c.rules.min_pitch_mm = 1001; return c; }, 'rules_value', 'rules.min_pitch_mm'],
  ];
  for (const [name, mut, code, path] of R) {
    const c = mut(ownerCfg());
    const r = validate(c);
    const p = r.problems.find(x => x.code === code);
    report(`refused: ${name} -> ${code}`, !r.ok && r.config === null && !!p && (path === '' ? p.path === '' : p.path === path) && PERSIAN.test(p.text) && !/undefined|NaN|\[object/.test(p.text), JSON.stringify(r.problems.map(x => x.code + '@' + x.path)));
  }
  report('a floor of exactly 0 is refused (a limit of zero would flag every pocket of a clean row), and so is a minimum pitch of exactly 0',
    ['outlier_floor_mm', 'min_pitch_mm'].every(k => { const c = ownerCfg(); c.rules[k] = 0; const r = validate(c); return !r.ok && r.problems.some(p => p.code === 'rules_value' && p.path === 'rules.' + k); }));
  report('the boundaries themselves are accepted: floor 0.001 and 10, sigma 2 and 10, minimum pitch 0.001 and 1000, count 1 and 400',
    validate({ version: 1, banks: [{ id: 'A', first: 1, count: 400, axis: 'x' }], rules: { outlier_floor_mm: 0.001, outlier_sigma: 2, min_pitch_mm: 0.001 } }, null).ok
    && validate({ version: 1, banks: [{ id: 'A', first: 1, count: 1, axis: 'y' }], rules: { outlier_floor_mm: 10, outlier_sigma: 10, min_pitch_mm: 1000 } }, 80).ok);
  // all problems are listed, none is stopped at the first
  const multi = ownerCfg(); multi.version = 3; multi.banks[0].axis = 'q'; multi.banks[1].first = 0; multi.rules.outlier_sigma = 1; multi.extra = 1;
  const mr = validate(multi);
  report('several problems at once are all listed (version, an axis, a first, a rule, an unknown key): none is hidden behind another', !mr.ok && ['config_version', 'bank_axis', 'bank_first', 'rules_value', 'config_unknown_key'].every(c => mr.problems.some(p => p.code === c)), mr.problems.map(p => p.code).join(','));
  report('every problem has a code, a path, and Persian text', R.every(([, mut]) => { const r = validate(mut(ownerCfg())); return r.problems.every(p => typeof p.code === 'string' && p.code && typeof p.path === 'string' && PERSIAN.test(p.text)); }));
  const guard = analyse({ version: 9 }, {}, { current: CUR });
  report('an analysis with a bad configuration refuses it with its problems and computes nothing else', guard.ok === false && guard.state === 'bad_config' && guard.problems.length > 0 && guard.banks === undefined && guard.feeders === undefined);
  report('a configuration that is not even an object is refused the same way (undefined, null, a string)', [undefined, null, 'x'].every(c => { const r = clone(analyseRaw(c, {}, { current: CUR })); return r.ok === false && r.state === 'bad_config'; }));
}

// ============================== 3. exact rows ==============================
{
  // Two ends of each owner's row, exact: the pitch, the direction, the origin and every prediction come back exactly.
  const t = both(row(1, 50, 100, 17.5, 0, [0, 39]), row(41, 50, 400, 17.5, 0, [0, 39]));
  const an = analyse(undefined, t);
  const A = an.banks[0], B = an.banks[1];
  report('two exact end points per row: both rows have a line, from two points, with pitch 17.5 mm, along +X', an.ok && A.state === 'ok' && B.state === 'ok' && A.can_predict && near(A.fit.pitch_mm, 17.5, 1e-9) && near(B.fit.pitch_mm, 17.5, 1e-9) && A.fit.along === 1 && A.fit.axis_ok && A.fit.direction_ok && A.fit.n === 2);
  report('... every one of the 40 pockets of each row is predicted at origin + k * pitch, to the micron the model rounds to (50 + 17.5 k, and Y 100 / 400)',
    A.predicted.length === 40 && B.predicted.length === 40 && A.predicted.every(p => near(p.x, 50 + 17.5 * p.k, 5e-4) && near(p.y, 100, 5e-4) && p.feeder === 1 + p.k) && B.predicted.every(p => near(p.x, 50 + 17.5 * p.k, 5e-4) && near(p.y, 400, 5e-4) && p.feeder === 41 + p.k));
  report('... the fitted origin is the first pocket (50, 100) and the step vector is (17.5, 0)', near(A.fit.origin.x, 50, 5e-4) && near(A.fit.origin.y, 100, 5e-4) && near(A.fit.step.x, 17.5, 1e-9) && near(A.fit.step.y, 0, 1e-9));
  report('... two points fit exactly, so no standard error and no uncertainty can be said (null, not zero), and the warning says why a two-point line proves nothing',
    A.fit.pitch_se_mm === null && A.fit.sigma_mm === null && A.predicted.every(p => p.uncertainty_mm === null) && A.warnings.some(w => w.code === 'two_points' && PERSIAN.test(w.text)) && near(A.fit.rms_mm, 0, 1e-9));
  report('... the taught pockets are marked taught and the rest predicted, and the two are apart: a taught cell holds x, y; a predicted-only cell holds x, y null and a predicted place',
    an.feeders['1'].status === 'taught' && an.feeders['1'].x === 50 && an.feeders['2'].status === 'predicted' && an.feeders['2'].x === null && an.feeders['2'].y === null && near(an.feeders['2'].predicted.x, 67.5, 5e-4)
    && an.feeders['40'].status === 'taught' && an.feeders['41'].status === 'taught' && an.feeders['80'].status === 'taught');
  report('... the totals: 4 taught, 76 predicted, none missing, none stale, none outlier', same(an.summary, { total: 80, taught: 4, outlier: 0, stale: 0, predicted: 76, missing: 0, suspect: 0 }), JSON.stringify(an.summary));
  report('... the facing rows agree exactly: the gap is (0, 300) at both ends, it does not vary (0 mm), the pitches are equal, nothing is shifted',
    an.cross.length === 1 && an.cross[0].state === 'ok' && same(an.cross[0].pairs.map(p => [p.a, p.b]), [[1, 41], [40, 80]]) && near(an.cross[0].gap_variation_mm, 0, 1e-9) && near(an.cross[0].pitch_difference_mm, 0, 1e-9) && near(an.cross[0].shift_mm, 0, 1e-9)
    && an.cross[0].pairs.every(p => near(p.gap.x, 0, 1e-9) && near(p.gap.y, 300, 1e-9)) && an.cross[0].warnings.length === 0);

  // tilted rows, many points
  const tilt = row(1, 31.25, 80.5, 17.5, 0.03, [0, 1, 2, 7, 13, 20, 21, 33, 39]);
  const at2 = analyse(undefined, tilt);
  const Ab = at2.banks[0];
  const pitch = Math.hypot(17.5, 0.03);
  report('a slightly tilted row (step 17.5, 0.03) through nine points: pitch = hypot, angle, rms and max residual are zero, no outlier, no warning but the datum-free ones',
    Ab.state === 'ok' && near(Ab.fit.pitch_mm, pitch, 1e-9) && near(Ab.fit.angle_deg, Math.atan2(0.03, 17.5) * 180 / Math.PI, 1e-9) && near(Ab.fit.rms_mm, 0, 1e-9) && near(Ab.fit.max_residual_mm, 0, 1e-9) && Ab.outliers.length === 0 && Ab.warnings.length === 0 && Ab.fit.n === 9, JSON.stringify(Ab.warnings));
  report('... the standard error of the pitch and the uncertainty of every prediction are zero on exact data (a number, because there are nine points), and the neighbour spacing has no spread',
    near(Ab.fit.pitch_se_mm, 0, 1e-9) && Ab.predicted.every(p => near(p.uncertainty_mm, 0, 1e-9)) && Ab.fit.neighbour_steps.count === 3 && near(Ab.fit.neighbour_steps.sd_mm, 0, 1e-9) && near(Ab.fit.neighbour_steps.min_mm, pitch, 1e-9) && near(Ab.fit.neighbour_steps.max_mm, pitch, 1e-9));
  report('... the prediction of the pocket in the gaps is exact to the micron, and the extrapolation flag is true exactly outside the taught span (feeders 1 to 40 here: none is outside, since 1 and 40 are taught)',
    Ab.predicted.every(p => near(p.x, 31.25 + 17.5 * p.k, 5e-4) && near(p.y, 80.5 + 0.03 * p.k, 5e-4)) && Ab.predicted.every(p => p.extrapolated === false));
  // extrapolation: taught only the middle
  const mid = analyse(undefined, row(1, 40, 100, 17, 0, [10, 12, 15, 20]));
  report('with only feeders 11, 13, 16, 21 taught the pockets outside 11..21 are flagged as extrapolated and the ones between are not',
    mid.banks[0].predicted.every(p => p.extrapolated === (p.k < 10 || p.k > 20)) && mid.banks[0].predicted.filter(p => p.extrapolated).length === 10 + 19);

  // along Y
  const colsCfg = { version: 1, banks: [{ id: 'col', first: 1, count: 20, axis: 'y', direction: -1 }] };
  const colRow = row(1, 300, 400, 0.0, -12.5, [0, 19]);
  const ay = analyse(colsCfg, colRow);
  report('a row that runs along Y and falls with the feeder number is fitted the same way: pitch 12.5, along = -1, direction as configured, every pocket exact',
    ay.ok && ay.banks[0].state === 'ok' && near(ay.banks[0].fit.pitch_mm, 12.5, 1e-9) && ay.banks[0].fit.along === -1 && ay.banks[0].fit.direction_ok && ay.banks[0].fit.axis_ok && ay.banks[0].predicted.every(p => near(p.y, 400 - 12.5 * p.k, 5e-4) && near(p.x, 300, 5e-4)));

  // direction and axis conflicts
  const rev = analyse(undefined, row(1, 50 + 17.5 * 39, 100, -17.5, 0, [0, 39]));
  report('points that say X FALLS with the feeder number, against the configuration\'s direction 1: a «direction_conflict» warning; the prediction still follows the points, not the configuration',
    rev.banks[0].state === 'ok' && rev.banks[0].fit.along === -1 && rev.banks[0].fit.direction_ok === false && rev.banks[0].warnings.some(w => w.code === 'direction_conflict' && PERSIAN.test(w.text)) && near(rev.banks[0].predicted[10].x, 50 + 17.5 * 39 - 175, 5e-4));
  const nodir = clone(OWNER); nodir.banks[0].direction = null;
  report('the same points with direction null (nothing declared) raise no direction conflict', analyse(nodir, row(1, 50 + 17.5 * 39, 100, -17.5, 0, [0, 39])).banks[0].warnings.every(w => w.code !== 'direction_conflict'));
  const wrongAxis = analyse(undefined, row(1, 50, 100, 0.4, 17.5, [0, 39]));
  report('a row configured along X whose points run along Y raises «axis_conflict»', wrongAxis.banks[0].fit.axis_ok === false && wrongAxis.banks[0].warnings.some(w => w.code === 'axis_conflict' && PERSIAN.test(w.text)));
}

// ============================== 4. noise: least squares, uncertainty ==============================
{
  const r = rng(20261111);
  const ks = [0, 2, 3, 7, 11, 12, 18, 24, 27, 30, 36, 39];
  const over = {};
  for (const k of ks) over[k] = [gauss(r) * 0.05, gauss(r) * 0.05];
  const t = row(1, 52.4, 101.7, 17.48, 0.021, ks, over);
  const an = analyse(undefined, t);
  const B = an.banks[0];
  const L = oracle(ks.map(k => ({ k, x: 52.4 + k * 17.48 + over[k][0], y: 101.7 + k * 0.021 + over[k][1] })));
  report('twelve noisy points (0.05 mm per axis): no outlier, the line is the least-squares line (an independent oracle agrees on every pocket within the micron the model rounds to)',
    B.state === 'ok' && B.outliers.length === 0 && B.fit.n === 12 && B.predicted.every(p => { const q = at(L, p.k); return near(p.x, q.x, 6e-4) && near(p.y, q.y, 6e-4); }), JSON.stringify(B.warnings));
  report('... the pitch is the length of the oracle\'s step', near(B.fit.pitch_mm, Math.hypot(L.bx, L.by), 1e-9));
  // residual-based figures against the oracle
  let ssr = 0, maxr = 0;
  for (const k of ks) { const q = at(L, k); const dx = 52.4 + k * 17.48 + over[k][0] - q.x, dy = 101.7 + k * 0.021 + over[k][1] - q.y; ssr += dx * dx + dy * dy; maxr = Math.max(maxr, Math.hypot(dx, dy)); }
  report('... rms, max residual and sigma are the oracle\'s: rms = sqrt(SSR / n), sigma = sqrt(SSR / (n - 2))', near(B.fit.rms_mm, Math.sqrt(ssr / 12), 1e-9) && near(B.fit.max_residual_mm, maxr, 1e-9) && near(B.fit.sigma_mm, Math.sqrt(ssr / 10), 1e-9));
  const kbar = ks.reduce((s, k) => s + k, 0) / ks.length, skk = ks.reduce((s, k) => s + (k - kbar) * (k - kbar), 0);
  report('... the standard error of the pitch is sigma / sqrt(Skk), and each pocket\'s uncertainty is sigma * sqrt(1 + 1/n + (k - kbar)^2 / Skk)',
    near(B.fit.pitch_se_mm, B.fit.sigma_mm / Math.sqrt(skk), 1e-9) && B.predicted.every(p => near(p.uncertainty_mm, B.fit.sigma_mm * Math.sqrt(1 + 1 / 12 + ((p.k - kbar) ** 2) / skk), 1e-9)));
  const un = B.predicted.map(p => p.uncertainty_mm);
  const kmin = un.indexOf(Math.min(...un));
  report('... the uncertainty is smallest near the middle of the taught span and grows toward both ends of the row (it is a prediction band, not a constant)', Math.abs(kmin - kbar) <= 1 && un[0] > un[kmin] && un[39] > un[kmin] && un[0] > un[10] && un[39] > un[30]);
  report('... the spread of the neighbouring spacing is read from the taught adjacent pairs (feeders 3-4: k 2,3; 12-13: k 11,12): two pairs, min <= max, and a standard deviation',
    B.fit.neighbour_steps.count === 2 && B.fit.neighbour_steps.min_mm <= B.fit.neighbour_steps.max_mm && typeof B.fit.neighbour_steps.sd_mm === 'number' && B.fit.neighbour_steps.sd_mm >= 0
    && near(B.fit.neighbour_steps.max_mm, Math.max(Math.hypot(17.48 + over[3][0] - over[2][0], 0.021 + over[3][1] - over[2][1]), Math.hypot(17.48 + over[12][0] - over[11][0], 0.021 + over[12][1] - over[11][1])), 1e-9));
  const one = analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 1, 20, 39]));
  report('one adjacent pair only: the spacing spread is not given (null: a standard deviation needs two spacings), the min and max are', one.banks[0].fit.neighbour_steps.count === 1 && one.banks[0].fit.neighbour_steps.sd_mm === null && near(one.banks[0].fit.neighbour_steps.min_mm, 17.5, 1e-9));
  const none = analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 20, 39]));
  report('no adjacent pair at all: the spacing figure is null, the rest of the fit stands', none.banks[0].fit.neighbour_steps === null && none.banks[0].state === 'ok');
  // three points: sigma has one degree of freedom, and it is said
  const three = analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 20, 39], { 20: [0.1, -0.05] }));
  report('three points: a sigma exists (one degree of freedom) and no outlier is claimed for a 0.1 mm slip (the limit is half a pitch with so few points)', three.banks[0].fit.n === 3 && typeof three.banks[0].fit.sigma_mm === 'number' && three.banks[0].outliers.length === 0 && three.banks[0].suspects.length === 0);
  // rounded places only: the output never carries more than a micron
  report('predicted places are rounded to the micron (the page shows no false precision)', B.predicted.every(p => Math.abs(p.x * 1000 - Math.round(p.x * 1000)) < 1e-6 && Math.abs(p.y * 1000 - Math.round(p.y * 1000)) < 1e-6));
}

// ============================== 5. outliers ==============================
{
  const r = rng(77);
  const ks = [0, 3, 6, 9, 12, 15, 18, 21, 27, 33, 36, 39];
  const noise = () => [gauss(r) * 0.03, gauss(r) * 0.03];
  const over = {}; for (const k of ks) over[k] = noise();
  const truth = k => ({ x: 52 + 17.5 * k, y: 100 + 0.02 * k });
  const clean = analyse(undefined, row(1, 52, 100, 17.5, 0.02, ks, over));
  report('12 points with 0.03 mm noise and no slip: no outlier, no suspect (the false-flag side of the rule)', clean.banks[0].outliers.length === 0 && clean.banks[0].suspects.length === 0 && clean.banks[0].fit.n === 12);
  // the slip: feeder 22 (k = 21) taught on its neighbour's pocket, one pitch off
  const slipped = { ...over, 21: [over[21][0] + 17.5, over[21][1]] };
  const an = analyse(undefined, row(1, 52, 100, 17.5, 0.02, ks, slipped));
  const B = an.banks[0];
  report('feeder 22 taught one pitch (17.5 mm) off is found as the one outlier, and nothing else is', same(B.outliers, [22]) && B.suspects.length === 0 && B.used.length === 11 && !B.used.includes(22), JSON.stringify([B.outliers, B.suspects]));
  report('... its deviation from the line of the others is about 17.5 mm, over a limit that is the half-pitch cap or smaller (8.75 mm)', B.trimmed.length === 1 && near(B.trimmed[0].deviation_mm, 17.5, 0.2) && B.trimmed[0].limit_mm <= 8.75 + 1e-9 && B.trimmed[0].limit_mm >= 0.5 - 1e-9);
  const dragged = oracle(ks.map(k => ({ k, x: truth(k).x + slipped[k][0], y: truth(k).y + slipped[k][1] })));
  const clean11 = oracle(ks.filter(k => k !== 21).map(k => ({ k, x: truth(k).x + slipped[k][0], y: truth(k).y + slipped[k][1] })));
  report('... the predictions are NOT dragged: every pocket equals the line through the other eleven (oracle) within a micron, and is within 0.1 mm of the true line',
    B.predicted.every(p => { const q = at(clean11, p.k), w = truth(p.k); return near(p.x, q.x, 6e-4) && near(p.y, q.y, 6e-4) && Math.hypot(p.x - w.x, p.y - w.y) < 0.1; }));
  report('... where a plain least-squares line through all twelve (what a naive fit would do) is off by more than a millimetre somewhere: the trimming is what makes the difference',
    B.predicted.some(p => Math.hypot(at(dragged, p.k).x - p.x, at(dragged, p.k).y - p.y) > 1));
  report('... the cell of feeder 22 is an outlier, has the line\'s place as its prediction (about 17.5 mm from its taught x), keeps the taught x, y, and the residual says so',
    an.feeders['22'].status === 'outlier' && an.feeders['22'].outlier === true && an.feeders['22'].taught && near(an.feeders['22'].x, truth(21).x + slipped[21][0], 1e-9)
    && near(an.feeders['22'].predicted.x, truth(21).x, 0.1) && an.feeders['22'].residual.outlier === true && near(an.feeders['22'].residual.r_mm, 17.5, 0.2));
  report('... the totals count it as an outlier, not as taught; the row warns «trimmed» in Persian naming feeder 22 and the limit; the rule text names the half-pitch cap',
    an.summary.outlier === 1 && an.summary.taught === ks.length - 1 && B.warnings.some(w => w.code === 'trimmed' && /۲۲/.test(w.text) && PERSIAN.test(w.text)) && /نصف گام/.test(B.threshold.rule_fa) && near(B.threshold.cap_mm, 8.75, 0.05));
  const nx = next(an, null);
  report('... and once every feeder is taught the next one to look at is that outlier', (() => { const all = analyse(undefined, both(row(1, 52, 100, 17.5, 0.02, Array.from({ length: 40 }, (_, k) => k), { 21: [17.5, 0] }), row(41, 52, 160, 17.5, 0.02, Array.from({ length: 40 }, (_, k) => k)))); return all.banks[0].outliers.length === 1 && next(all, null).code === 'outlier' && next(all, null).feeder === 22; })(), JSON.stringify(nx));

  // an outlier at the end of the row, and two outliers
  const endSlip = analyse(undefined, row(1, 52, 100, 17.5, 0.02, ks, { ...over, 39: [over[39][0] + 17.5, 0] }));
  report('the LAST taught feeder (40) one pitch off is found too (an end point has leverage: the best-deletion search is not fooled into blaming a good point)', same(endSlip.banks[0].outliers, [40]), JSON.stringify([endSlip.banks[0].outliers, endSlip.banks[0].suspects]));
  const firstSlip = analyse(undefined, row(1, 52, 100, 17.5, 0.02, ks, { ...over, 0: [over[0][0] - 17.5, 0] }));
  report('the FIRST taught feeder (1) one pitch off the other way is found too', same(firstSlip.banks[0].outliers, [1]), JSON.stringify([firstSlip.banks[0].outliers, firstSlip.banks[0].suspects]));
  const two = analyse(undefined, row(1, 52, 100, 17.5, 0.02, ks, { ...over, 6: [over[6][0] + 17.5, 0], 27: [over[27][0], over[27][1] + 12] }));
  report('two wrong feeders (7: one pitch along, 28: 12 mm across) are both found, one after the other, and the rest is used', same(two.banks[0].outliers, [7, 28]) && two.banks[0].used.length === 10, JSON.stringify(two.banks[0].outliers));
  report('a slip ACROSS the row is an outlier too (12 mm across the row is 12 mm from the line)', analyse(undefined, row(1, 52, 100, 17.5, 0.02, ks, { ...over, 12: [0, 12] })).banks[0].outliers.join() === '13');

  // the three terms of the rule, each on its own
  const flat = [0, 5, 10, 15, 20, 25, 30, 39];
  const perfect = k => row(1, 52, 100, 17.5, 0, flat, { [k]: [0, 0.3] });
  report('FLOOR: in a perfect row a point 0.3 mm off is NOT an outlier (below the 0.5 mm floor nothing is called one however tight the others are)', analyse(undefined, perfect(15)).banks[0].outliers.length === 0);
  report('FLOOR: the same point 0.7 mm off IS one (the others have no scatter at all, so the floor alone decides)', same(analyse(undefined, row(1, 52, 100, 17.5, 0, flat, { 15: [0, 0.7] })).banks[0].outliers, [16]));
  const loose = {}; flat.forEach((k, i) => { loose[k] = [0, (i % 2 ? 0.25 : -0.25)]; });
  const looseRow = (k, extra) => row(1, 52, 100, 17.5, 0, flat, { ...loose, [k]: [0, loose[k][1] + extra] });
  report('SCATTER: with the other points scattered by about 0.25 mm a point 0.7 mm farther out is NOT an outlier (the limit follows how steadily this operator teaches)', analyse(undefined, looseRow(10, 0.7)).banks[0].outliers.length === 0, JSON.stringify(analyse(undefined, looseRow(10, 0.7)).banks[0].trimmed));
  report('SCATTER: ... and the limit reported for the flagged point is wider than the floor in the loose row (about 1 mm) and exactly the floor in the perfect row: the limit really follows the operator',
    (() => { const lo = analyse(undefined, looseRow(10, 6)).banks[0].trimmed[0], pf = analyse(undefined, row(1, 52, 100, 17.5, 0, flat, { 15: [0, 0.7] })).banks[0].trimmed[0]; return lo.limit_mm > 0.9 && lo.limit_mm < 8.76 && near(pf.limit_mm, 0.5, 1e-9); })());
  report('SCATTER: a point 6 mm farther out in the loose row is an outlier (the scatter widens the limit, it does not remove it)', same(analyse(undefined, looseRow(10, 6)).banks[0].outliers, [11]));
  const veryLoose = {}; flat.forEach((k, i) => { veryLoose[k] = [0, (i % 2 ? 4 : -4)]; });
  const vl = analyse(undefined, row(1, 52, 100, 17.5, 0, flat, { ...veryLoose, 10: [0, 12] }));
  const vl8 = analyse(undefined, row(1, 52, 100, 17.5, 0, flat, { ...veryLoose, 10: [0, 8] }));
  report('CAP: with the others scattered by 4 mm (4 sigma would be about 18 mm) the limit is held to the half-pitch cap, 8.75 mm: a point 12 mm off the line is flagged and its limit is the cap',
    same(vl.banks[0].outliers, [11]) && vl.banks[0].trimmed[0].limit_mm <= 8.76 && vl.banks[0].trimmed[0].limit_mm > 8.7 && vl.banks[0].threshold.cap_mm <= 8.76, JSON.stringify([vl.banks[0].outliers, vl.banks[0].trimmed]));
  report('CAP: ... and the same loose row with that point 8 mm off the line (inside the cap) is NOT flagged: the cap is a limit on the limit, not a new threshold', vl8.banks[0].outliers.length === 0 && vl8.banks[0].fit.n === 8, JSON.stringify(vl8.banks[0].outliers));
  report('the rule text and the numbers say what was used: floor, gate, cap, and the sentence', (() => { const t = clean.banks[0].threshold; return t.floor_mm === 0.5 && t.gate === 4 && near(t.cap_mm, 8.75, 0.05) && PERSIAN.test(t.rule_fa) && /۰٫۵۰/.test(t.rule_fa); })());
  // the rule is configuration
  const strict = clone(OWNER); strict.rules.outlier_floor_mm = 0.1;
  report('the floor is configuration: with 0.1 mm the 0.3 mm point of the perfect row IS an outlier', same(analyse(strict, perfect(15)).banks[0].outliers, [16]));
  const gate = clone(OWNER); gate.rules.outlier_sigma = 10;
  report('the gate is configuration: a point 2 mm farther out in the loose row is an outlier at 4 sigma (limit about 1 mm) and is tolerated at 10 sigma (limit about 2.5 mm), and 3 mm out is one even then', (() => { const a = analyse(undefined, looseRow(10, 2)).banks[0].outliers.length; const b = analyse(gate, looseRow(10, 2)).banks[0].outliers.length; return a === 1 && b === 0 && analyse(gate, looseRow(10, 3)).banks[0].outliers.length === 1; })());

  // small rows
  const tri = analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 1, 2], { 1: [17, 0] }));
  report('THREE points, one off by 17 mm: the data cannot say which is wrong, so NOTHING is removed and all three are named as suspects, with a warning in Persian',
    tri.banks[0].outliers.length === 0 && tri.banks[0].suspects.length === 3 && tri.banks[0].fit.n === 3 && tri.banks[0].warnings.some(w => w.code === 'suspects' && PERSIAN.test(w.text)) && next(tri, null).code !== 'done', JSON.stringify(tri.banks[0].suspects));
  report('... a suspect cell is still «taught» (nothing was proved), is marked suspect, and is counted', tri.feeders['2'].status === 'taught' && tri.feeders['2'].suspect === true && tri.summary.suspect === 3);
  report('THREE points that agree to a millimetre raise nothing', (() => { const a = analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 1, 2], { 1: [0.8, 0] })); return a.banks[0].suspects.length === 0 && a.banks[0].outliers.length === 0; })());
  const quad = analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 1, 2, 3], { 1: [17, 0] }));
  report('FOUR points, one off by 17 mm (more than half a pitch): the bad one is found (the data-free half-pitch fact needs no scatter)', same(quad.banks[0].outliers, [2]) && quad.banks[0].used.length === 3, JSON.stringify([quad.banks[0].outliers, quad.banks[0].suspects]));
  const quad3 = analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 1, 2, 3], { 1: [3, 0] }));
  report('FOUR points, one off by 3 mm (less than half a pitch): NOT reported - the limit of the rule, which docs/CYCLE-DATA.md states: a slip under half a pitch is not visible in a row of four', quad3.banks[0].outliers.length === 0 && quad3.banks[0].suspects.length === 0);
  const five = analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 1, 2, 3, 4], { 2: [3, 0] }));
  report('FIVE points, one off by 3 mm: found (from five points on the scatter of the others is read)', same(five.banks[0].outliers, [3]), JSON.stringify(five.banks[0].outliers));
  report('TWO points: nothing can be judged and the model says so (a warning, no outlier, no suspect)', (() => { const a = analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 39], { 39: [5, 5] })); return a.banks[0].outliers.length === 0 && a.banks[0].suspects.length === 0 && a.banks[0].warnings.some(w => w.code === 'two_points'); })());
  // a tie: two equally good explanations
  const tie = analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 1, 2, 3], { 1: [8, 0], 2: [-8, 0] }));
  report('FOUR points where two different points explain the misfit equally well: no guess, they are suspects', tie.banks[0].outliers.length === 0 && tie.banks[0].suspects.length >= 2, JSON.stringify([tie.banks[0].outliers, tie.banks[0].suspects]));
  // a row whose outliers leave fewer than two points
  const mess = analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 1, 2, 3, 4, 5], { 0: [30, 0], 1: [-30, 7], 2: [14, 21], 3: [-12, -20], 4: [25, 3], 5: [-40, 11] }));
  report('a row of six points that agree with nothing never leaves fewer than two points in the fit, and never throws', mess.ok && (mess.banks[0].state === 'ok' ? mess.banks[0].used.length >= 2 : true));
}

// ============================== 6. coverage and refusals ==============================
{
  const A = an => an.banks[0];
  const sparse = analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 1, 4, 39]));
  report('coverage: taught, the missing ones, and the points the line uses are listed per row (taught 1, 2, 5, 40; 36 missing)', same(A(sparse).taught, [1, 2, 5, 40]) && A(sparse).missing.length === 36 && !A(sparse).missing.includes(5) && A(sparse).missing[0] === 3 && same(A(sparse).used, [1, 2, 5, 40]) && same(A(sparse).current, [1, 2, 5, 40]) && A(sparse).stale.length === 0);
  const empty = analyse(undefined, {});
  report('NO point at all: both rows say so, no prediction, a Persian reason that says to teach two (best the two ends), every cell «missing», every feeder in the next list',
    empty.banks.every(b => b.state === 'no_points' && !b.can_predict && b.predicted.length === 0 && PERSIAN.test(b.reason) && /دو/.test(b.reason) && b.state_fa === 'هیچ نقطه‌ای ثبت نشده') && Object.values(empty.feeders).every(c => c.status === 'missing' && c.predicted === null) && empty.summary.missing === 80);
  report('... and the cross-bank number is «insufficient» with a reason naming the rows that have no line', empty.cross[0].state === 'insufficient' && /«A» و «B»/.test(empty.cross[0].reason) && empty.cross[0].gap_variation_mm === null);
  const one = analyse(undefined, { '7': { x: 150, y: 100, datum_id: 'D1', datum_source: 'switch_home' } });
  report('ONE taught point in a row: state one_point, NO prediction (a line needs two), the reason names the feeder and says which to teach next; its cell is taught, the others missing',
    one.banks[0].state === 'one_point' && !one.banks[0].can_predict && one.banks[0].predicted.length === 0 && one.banks[0].fit === null && /۷/.test(one.banks[0].reason) && PERSIAN.test(one.banks[0].reason) && one.feeders['7'].status === 'taught' && one.feeders['8'].status === 'missing' && one.feeders['8'].predicted === null && one.summary.predicted === 0);
  report('... the other row, untouched, is «no_points»; fbkNext asks for an END of the row first (feeder 1 while neither end is taught), and the OTHER END once one end is taught',
    one.banks[1].state === 'no_points' && next(one).feeder === 1 && next(one).code === 'bank_end' && next(one).bank === 'A'
    && (() => { const e = analyse(undefined, { '1': { x: 52, y: 100, datum_id: 'D1', datum_source: 'switch_home' } }); return e.banks[0].state === 'one_point' && next(e).feeder === 40 && next(e).code === 'bank_end'; })());
  report('ONE taught point alone never produces a prediction anywhere, however it is placed (every feeder of both rows is checked)', Array.from({ length: 80 }, (_, i) => i + 1).every(n => { const a = analyse(undefined, { [String(n)]: { x: 10 * n, y: 5, datum_id: 'D1', datum_source: 'switch_home' } }); return a.summary.predicted === 0 && a.banks.every(b => !b.can_predict); }));
  // degenerate: both points on one spot
  const same2 = analyse(undefined, { '1': { x: 100, y: 100, datum_id: 'D1', datum_source: 'switch_home' }, '40': { x: 100.2, y: 100, datum_id: 'D1', datum_source: 'switch_home' } });
  report('two points at (almost) one place (feeders 1 and 40 0.2 mm apart): the pitch would be 0.005 mm, below the 1 mm minimum: «degenerate», no prediction, a Persian reason', same2.banks[0].state === 'degenerate' && !same2.banks[0].can_predict && PERSIAN.test(same2.banks[0].reason) && same2.banks[0].state_fa === 'نقطه‌ها خط نمی‌دهند');
  const minp = clone(OWNER); minp.rules.min_pitch_mm = 0.001;
  report('the minimum pitch is configuration: with 0.001 mm the same two points do give a line', analyse(minp, { '1': { x: 100, y: 100, datum_id: 'D1', datum_source: 'switch_home' }, '40': { x: 100.2, y: 100, datum_id: 'D1', datum_source: 'switch_home' } }).banks[0].state === 'ok');
  // the outlier trimming can leave a degenerate row
  const after = analyse(undefined, { '1': { x: 100, y: 100, datum_id: 'D1', datum_source: 'switch_home' }, '2': { x: 100, y: 100, datum_id: 'D1', datum_source: 'switch_home' }, '3': { x: 100, y: 100, datum_id: 'D1', datum_source: 'switch_home' } });
  report('three points on one place: degenerate, no prediction', after.banks[0].state === 'degenerate' && after.banks[0].predicted.length === 0);
  // facing rows with one empty
  const half = analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 39]));
  report('one row with a line and the other with none: the line is used for its own row only, the other row predicts nothing, the cross number says it cannot be computed', half.banks[0].can_predict && !half.banks[1].can_predict && half.summary.predicted === 38 && half.cross[0].state === 'insufficient');
  // missing feeders of a taught row: predicted-only, with the prediction apart
  report('predicted-only feeders never carry a taught x or y (the prediction is apart from what was taught): 38 cells with x null, y null, datum null', Object.values(half.feeders).filter(c => c.status === 'predicted').every(c => c.x === null && c.y === null && c.datum_id === null && c.taught === false && c.predicted && typeof c.predicted.x === 'number'));
}

// ============================== 7. datums ==============================
{
  const D2 = { datum_id: 'D2', datum_source: 'corner_manual' };
  const exact = row(1, 52, 100, 17.5, 0, [0, 5, 12, 21, 30, 39]);
  const stale = row(1, 0, 0, 3, 3, [3, 4, 25], null, D2);
  const clean = analyse(undefined, exact);
  const mixed = analyse(undefined, both(exact, stale));
  const A = mixed.banks[0];
  report('three points taught under ANOTHER datum (D2, a hand-set corner) never enter the fit: the line and every prediction are what the D1 points alone give', same(A.used, [1, 6, 13, 22, 31, 40]) && same(A.stale, [4, 5, 26]) && A.predicted.every((p, i) => p.x === clean.banks[0].predicted[i].x && p.y === clean.banks[0].predicted[i].y), JSON.stringify([A.used, A.stale]));
  report('... they are reported, not hidden: a «stale_points» warning in Persian naming them, their cells are «stale», the totals count 3 stale, and none is counted as taught', A.warnings.some(w => w.code === 'stale_points' && /۴، ۵/.test(w.text) && PERSIAN.test(w.text)) && ['4', '5', '26'].every(k => mixed.feeders[k].status === 'stale' && mixed.feeders[k].stale === true && mixed.feeders[k].taught) && mixed.summary.stale === 3 && mixed.summary.taught === 6);
  report('... the stale cells keep their taught x, y (they were taught) and also show where the line says the pocket is; the two stay apart', mixed.feeders['4'].x === 9 && mixed.feeders['4'].y === 9 && near(mixed.feeders['4'].predicted.x, 52 + 17.5 * 3, 5e-4));
  report('... the datum groups are reported: the reference group (D1, switch_home, six points) and the other (D2, corner_manual, three points), each with the feeders and the ids',
    same(mixed.groups.map(g2 => [g2.reference, g2.count, g2.datum_ids, g2.sources]), [[true, 6, ['D1'], ['switch_home']], [false, 3, ['D2'], ['corner_manual']]]) && same(A.groups.map(g2 => g2.reference), [true, false]), JSON.stringify(mixed.groups));
  report('... and a stale cell does not stop the next-feeder list from asking for it last (after what is missing)', (() => { const all = analyse(undefined, both(row(1, 52, 100, 17.5, 0, Array.from({ length: 40 }, (_, k) => k)), row(41, 52, 160, 17.5, 0, Array.from({ length: 40 }, (_, k) => k)), { '5': { x: 1, y: 2, ...D2 } })); return all.feeders['5'].status === 'stale' && next(all, null).code === 'stale' && next(all, null).feeder === 5; })());
  report('the SERVER\'s decision is not touched: nothing here refuses a stale point (it is shown stale, the visit asks and the run warns elsewhere); the model has no refusal path for it', (() => { const a = analyse(undefined, stale); return a.ok === true && Object.values(a.feeders).filter(c => c.stale).length === 3; })());

  // the home-switch rule
  const H1 = { datum_id: 'H1', datum_source: 'switch_home' }, H2 = { datum_id: 'H2', datum_source: 'switch_home' };
  const two = analyse(undefined, both(row(1, 52, 100, 17.5, 0, [0, 5, 12], null, H1), row(1, 52, 100, 17.5, 0, [21, 30, 39], null, H2)), { current: { id: 'H2', source: 'switch_home' } });
  report('two DIFFERENT home-switch ids with the current datum also from the home switches are ONE frame (before P1 each Set-Datum made a new id, so a record can carry a random one; both are home-switch frames, the same corner): all six points are used', same(two.banks[0].used, [1, 6, 13, 22, 31, 40]) && two.banks[0].stale.length === 0 && two.summary.stale === 0);
  report('... but the merge is not silent: a «mixed_ids» warning names it, and the groups show both ids in the reference group', two.banks[0].warnings.some(w => w.code === 'mixed_ids' && PERSIAN.test(w.text)) && same(two.groups[0].datum_ids, ['H1', 'H2']) && two.groups[0].reference === true);
  const hm = analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 5, 12, 21], null, { datum_id: 'M1', datum_source: 'mark' }), { current: { id: 'H2', source: 'switch_home' } });
  report('a point taught under a MARK datum is not the home-switch frame: with the current datum a home-switch one it is stale', hm.banks[0].state === 'only_stale' && hm.summary.stale === 4);
  const mm = analyse(undefined, both(row(1, 52, 100, 17.5, 0, [0, 5], null, { datum_id: 'M1', datum_source: 'mark' }), row(1, 52, 100, 17.5, 0, [12, 21], null, { datum_id: 'M2', datum_source: 'mark' })), { current: { id: 'M2', source: 'mark' } });
  report('two MARK datums with different ids are two frames (a mark is re-found each time and nothing says they agree): only the current one is used', same(mm.banks[0].used, [13, 22]) && same(mm.banks[0].stale, [1, 6]));
  const eq = analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 39], null, { datum_id: 'C7', datum_source: 'corner_manual' }), { current: { id: 'C7', source: 'corner_manual' } });
  report('the same id is the same frame whatever its source', eq.banks[0].state === 'ok' && eq.banks[0].stale.length === 0);
  const noid = analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 39], null, { datum_id: '', datum_source: '' }), { current: CUR });
  report('a point with no datum id at all is stale against a known current datum (it cannot be shown to be in the frame)', noid.banks[0].state === 'only_stale' && noid.summary.stale === 2);
  const noidHome = analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 39], null, { datum_id: '', datum_source: 'switch_home' }), { current: CUR });
  report('... and so is one with no id whose SOURCE is the home switches (P1, 2026-11-11: «unsigned» is for a point that HAS an id from before the ids were stable; a point with none is not shown to be in any frame, the shared fixture has the case)', noidHome.banks[0].state === 'only_stale' && noidHome.summary.stale === 2);
  // stale only
  const only = analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 39], null, D2));
  report('a row whose every point is stale: «only_stale», no prediction, a Persian reason that says to teach two again under the current datum; the next feeder is its first end', only.banks[0].state === 'only_stale' && !only.banks[0].can_predict && PERSIAN.test(only.banks[0].reason) && /مرجع فعلی/.test(only.banks[0].reason) && next(only).code === 'bank_end' && next(only).feeder === 1);
  // current unknown
  const unk = analyse(undefined, both(exact, stale), { current: null });
  report('the datum in force NOT known: the frame of the most numerous group is the reference (six D1 points beat three D2), and the result says so in a note', unk.current_known === false && unk.current === null && same(unk.banks[0].used, [1, 6, 13, 22, 31, 40]) && unk.notes.some(n => n.code === 'datum_unknown' && PERSIAN.test(n.text)));
  const unk2 = analyse(undefined, exact, {});
  report('... also with no options at all, and with an id that is empty', unk2.current_known === false && analyse(undefined, exact, { current: { id: '', source: 'switch_home' } }).current_known === false);
  const tieFrames = analyse(undefined, both(row(1, 52, 100, 17.5, 0, [0, 5], null, { datum_id: 'D2', datum_source: 'mark' }), row(1, 52, 100, 17.5, 0, [12, 21], null, { datum_id: 'D1', datum_source: 'mark' })), { current: null });
  report('a tie between frames is broken the same way every time (by the frame key, so the answer does not depend on the order of the keys)', (() => { const rev = analyse(undefined, both(row(1, 52, 100, 17.5, 0, [12, 21], null, { datum_id: 'D1', datum_source: 'mark' }), row(1, 52, 100, 17.5, 0, [0, 5], null, { datum_id: 'D2', datum_source: 'mark' })), { current: null }); return same(tieFrames.banks[0].used, rev.banks[0].used) && tieFrames.banks[0].used.length === 2; })());
  const unkNo = analyse(undefined, {}, { current: null });
  report('no point and no datum: the note is the short one, and nothing is claimed', unkNo.notes.length === 1 && PERSIAN.test(unkNo.notes[0].text));
}

// ============================== 8. facing rows ==============================
{
  const exact = both(row(1, 50, 100, 17.5, 0, [0, 10, 39]), row(41, 50, 400, 17.5, 0, [0, 10, 39]));
  const base = analyse(undefined, exact);
  report('exact facing rows: the cross-bank gap does not vary at all', near(base.cross[0].gap_variation_mm, 0, 1e-9) && near(base.cross[0].shift_mm, 0, 1e-9));
  // B is 0.4 mm off in Y at its far end: the rows are not quite parallel
  const skew = analyse(undefined, both(row(1, 50, 100, 17.5, 0, [0, 10, 39]), row(41, 50, 400, 17.5, 0.4 / 39, [0, 10, 39])));
  report('the far end of the second row 0.4 mm away in Y: the gap varies by 0.4 mm from one end to the other, and the pitch differs by 0.4 / 39 mm per feeder; under half a pitch, so no warning',
    near(skew.cross[0].gap_variation_mm, 0.4, 1e-6) && near(skew.cross[0].pitch_difference_mm, 0.4 / 39, 1e-6) && skew.cross[0].warnings.length === 0, JSON.stringify(skew.cross[0]));
  const spread = analyse(undefined, both(row(1, 50, 100, 17.5, 0, [0, 10, 39]), row(41, 50, 400, 17.5, 12 / 39, [0, 10, 39])));
  report('the far end 12 mm away: the gap varies by 12 mm, more than half a pitch (8.75): a «cross_variation» warning in Persian, and it says one of the two lines leans on a wrong point',
    near(spread.cross[0].gap_variation_mm, 12, 1e-6) && spread.cross[0].warnings.some(w => w.code === 'cross_variation' && PERSIAN.test(w.text)));
  const shifted = analyse(undefined, both(row(1, 50, 100, 17.5, 0, [0, 10, 39]), row(41, 50 + 12, 400, 17.5, 0, [0, 10, 39])));
  report('the second row moved 12 mm along X (feeder 41 no longer abreast of 1): the mean shift is 12 mm, a «cross_shift» warning, and no variation (they are still parallel and equally spaced)',
    near(shifted.cross[0].shift_mm, 12, 1e-6) && shifted.cross[0].warnings.some(w => w.code === 'cross_shift' && PERSIAN.test(w.text)) && near(shifted.cross[0].gap_variation_mm, 0, 1e-9));
  const little = analyse(undefined, both(row(1, 50, 100, 17.5, 0, [0, 10, 39]), row(41, 50 + 2, 400, 17.5, 0, [0, 10, 39])));
  report('the second row moved 2 mm along X: reported as a number (2 mm), no warning (under half a pitch)', near(little.cross[0].shift_mm, 2, 1e-6) && little.cross[0].warnings.length === 0);
  // reversed second row
  const revCfg = clone(OWNER); revCfg.banks[1].direction = -1; revCfg.facing[0].map = 'reversed';
  const revPts = both(row(1, 50, 100, 17.5, 0, [0, 10, 39]), row(41, 50 + 17.5 * 39, 400, -17.5, 0, [0, 10, 39]));
  const rv = analyse(revCfg, revPts);
  report('a REVERSED second row (feeder 41 at the high-X end, facing feeder 40): as a configuration (direction -1, map «reversed») it fits, predicts, and agrees exactly: gap (0, 300) at both ends, pairs 1↔80 and 40↔41',
    rv.ok && rv.banks[1].fit.along === -1 && rv.banks[1].fit.direction_ok && near(rv.cross[0].gap_variation_mm, 0, 1e-6) && same(rv.cross[0].pairs.map(p => [p.a, p.b]), [[1, 80], [40, 41]]) && rv.cross[0].pairs.every(p => near(p.gap.y, 300, 1e-6) && near(p.gap.x, 0, 1e-6)) && rv.cross[0].warnings.length === 0, JSON.stringify(rv.cross[0]));
  report('... its predictions follow the points: feeder 50 (k = 9) sits at x = 50 + 17.5 * 39 - 17.5 * 9', near(rv.banks[1].predicted[9].x, 50 + 17.5 * 39 - 17.5 * 9, 5e-4));
  // the same points under the WRONG configuration: reported, not hidden
  const wrong = analyse(undefined, revPts);
  report('the same reversed points under the owner\'s default (both rows the same way, «same») are REPORTED: a direction conflict on the second row, and the cross number shows the rows do not match (a variation of 2 * 682.5 mm)',
    wrong.banks[1].warnings.some(w => w.code === 'direction_conflict') && wrong.cross[0].warnings.some(w => w.code === 'cross_variation') && near(wrong.cross[0].gap_variation_mm, 1365, 1e-3), JSON.stringify([wrong.banks[1].warnings.map(w => w.code), wrong.cross[0].gap_variation_mm]));
  report('the facing pairs follow the configuration\'s map: «same» pairs i with i, «reversed» pairs i with last - i', same(rv.cross[0].map, 'reversed') && same(base.cross[0].map, 'same'));
  report('no facing pair in the configuration: no cross-bank figure (the key is an empty list)', analyse({ version: 1, banks: [{ id: 'A', first: 1, count: 40, axis: 'x' }, { id: 'B', first: 41, count: 40, axis: 'x' }] }, exact).cross.length === 0);
}

// ============================== 9. other layouts ==============================
{
  const three = { version: 1, id: 'three', title: 'سه ردیف ده‌تایی', banks: [{ id: 'A', first: 1, count: 10, axis: 'x', direction: 1 }, { id: 'B', first: 11, count: 10, axis: 'x', direction: 1 }, { id: 'C', first: 21, count: 10, axis: 'x', direction: 1 }], facing: [{ a: 'A', b: 'B', map: 'same' }, { a: 'B', b: 'C', map: 'same' }] };
  const t = both(row(1, 20, 50, 12, 0, [0, 9]), row(11, 20, 150, 12, 0, [0, 9]), row(21, 20, 250, 12, 0, [0, 9]));
  const an = analyse(three, t, { current: CUR, feederCount: 30 });
  report('THREE BANKS OF TEN (30 feeders): each row has its line from its two ends, every pocket of every row is predicted exactly, the totals are 6 taught and 24 predicted of 30',
    an.ok && an.feeder_count === 30 && an.banks.length === 3 && an.banks.every(b => b.state === 'ok' && near(b.fit.pitch_mm, 12, 1e-9) && b.predicted.length === 10) && same(an.summary, { total: 30, taught: 6, outlier: 0, stale: 0, predicted: 24, missing: 0, suspect: 0 })
    && an.banks[2].predicted.every(p => near(p.x, 20 + 12 * p.k, 5e-4) && near(p.y, 250, 5e-4)) && an.unassigned.length === 0 && Object.keys(an.feeders).length === 30, JSON.stringify(an.summary));
  report('... two facing pairs, each exact: gap (0, 100) at both ends, no variation', an.cross.length === 2 && an.cross.every(x => x.state === 'ok' && near(x.gap_variation_mm, 0, 1e-9) && x.pairs.every(p => near(p.gap.y, 100, 1e-9))) && same(an.cross.map(x => [x.a, x.b]), [['A', 'B'], ['B', 'C']]));
  const an80 = analyse(three, t, { current: CUR });
  report('the same three banks on a machine of 80 feeders: feeders 31 to 80 are in no bank, are listed as unassigned, are «missing» with no prediction, and the model says so in a note',
    an80.unassigned.length === 50 && an80.unassigned[0] === 31 && an80.feeders['31'].status === 'missing' && an80.feeders['31'].bank === null && an80.feeders['31'].predicted === null && an80.summary.missing === 50);
  report('... a configuration written for 80 feeders but a machine of 30 is refused (bank range), with the problem named', (() => { const r = analyse(OWNER, {}, { current: CUR, feederCount: 30 }); return r.ok === false && r.problems.some(p => p.code === 'bank_range'); })());
  // a point taught outside any bank is still counted as taught and still shown
  const stray = analyse(three, both(t, { '45': { x: 1, y: 1, datum_id: 'D1', datum_source: 'switch_home' } }), { current: CUR });
  report('a taught feeder that lies in no bank (45 here) is taught, shown, never used in any line, and listed unassigned', stray.feeders['45'].status === 'taught' && stray.feeders['45'].bank === null && stray.unassigned.includes(45) && stray.banks.every(b => !b.taught.includes(45)));
  // a column layout along Y
  const colCfg = { version: 1, banks: [{ id: 'L', first: 1, count: 20, axis: 'y', direction: 1 }, { id: 'R', first: 21, count: 20, axis: 'y', direction: 1 }], facing: [{ a: 'L', b: 'R', map: 'same' }] };
  const col = analyse(colCfg, both(row(1, 100, 30, 0, 9, [0, 19]), row(21, 300, 30, 0, 9, [0, 19])), { current: CUR, feederCount: 40 });
  report('two COLUMNS (rows along Y): fitted, predicted, and the gap is (200, 0) at both ends; the shift is read along Y (0)', col.ok && col.banks.every(b => b.state === 'ok' && near(b.fit.pitch_mm, 9, 1e-9)) && near(col.cross[0].gap_variation_mm, 0, 1e-9) && near(col.cross[0].shift_mm, 0, 1e-9) && col.cross[0].pairs.every(p => near(p.gap.x, 200, 1e-9)));
  // one feeder alone as a bank
  const solo = analyse({ version: 1, banks: [{ id: 'S', first: 5, count: 1, axis: 'x' }] }, { '5': { x: 9, y: 9, datum_id: 'D1', datum_source: 'switch_home' } }, { current: CUR, feederCount: 10 });
  report('a bank of one feeder: taught is taught, no line (a single pocket has no row), and the next-feeder list does not ask for a second end', solo.banks[0].state === 'one_point' && solo.feeders['5'].status === 'taught' && next(solo).code === 'missing' && next(solo).feeder === 1);
  // the feeder count default
  report('with no feeder count the machine has 80 feeders (the page\'s default), and a non-integer count falls back to it', analyse(undefined, {}, { current: CUR }).feeder_count === 80 && analyse(undefined, {}, { current: CUR, feederCount: 7.5 }).feeder_count === 80 && analyse(undefined, {}, { current: CUR, feederCount: 0 }).feeder_count === 80);
}

// ============================== 10. the next feeder ==============================
{
  const empty = analyse(undefined, {});
  report('NEXT, nothing taught: the first end of the first row (feeder 1), then — once 1 is taught — its other end (40), then the other row\'s ends (41, 80)', (() => {
    let t = {}; const seq = [];
    for (let i = 0; i < 4; i++) { const an = analyse(undefined, t); const n = next(an, null); seq.push(n.feeder + ':' + n.code); t = { ...t, [String(n.feeder)]: { x: 50 + 17.5 * ((n.feeder - 1) % 40), y: n.feeder > 40 ? 400 : 100, datum_id: 'D1', datum_source: 'switch_home' } }; }
    return same(seq, ['1:bank_end', '40:bank_end', '41:bank_end', '80:bank_end']);
  })());
  const ends = analyse(undefined, both(row(1, 50, 100, 17.5, 0, [0, 39]), row(41, 50, 400, 17.5, 0, [0, 39])));
  report('NEXT, the four ends taught: the first feeder never taught after the one given, in number order (2, then 3, ...), and it says it has a predicted place', next(ends, null).feeder === 2 && next(ends, null).code === 'missing' && next(ends, 2).feeder === 3 && /پیش‌بینی/.test(next(ends, null).text) && PERSIAN.test(next(ends, null).text));
  report('... it continues after the given feeder and WRAPS round to the earliest missing one (after 79 comes 2: 80 is taught)', next(ends, 79).feeder === 2 && next(ends, 39).feeder === 42 && next(ends, 40).feeder === 42);
  report('... `after` may be anything: null, a string, a feeder that does not exist: it is read as «from the start»', [null, undefined, 'x', 0, -5, 1.5].every(a => next(ends, a).feeder === 2));
  const taughtAll = row(1, 50, 100, 17.5, 0, Array.from({ length: 40 }, (_, k) => k));
  const full = analyse(undefined, both(taughtAll, row(41, 50, 400, 17.5, 0, Array.from({ length: 40 }, (_, k) => k))));
  const doneN = next(full, null);
  report('NEXT, everything taught and no outlier or stale point: «done», no feeder, a Persian sentence', doneN.feeder === null && doneN.code === 'done' && PERSIAN.test(doneN.text) && full.summary.taught === 80);
  const pri = analyse(undefined, both(row(1, 50, 100, 17.5, 0, Array.from({ length: 40 }, (_, k) => k), { 9: [17.5, 0] }), row(41, 50, 400, 17.5, 0, [0, 39]), { '60': { x: 1, y: 1, datum_id: 'D2', datum_source: 'mark' } }));
  report('NEXT, order of need: a never-taught feeder (41..80 except the ends and 60) before the outlier (10), before the stale (60): here the missing ones come first', next(pri, null).code === 'missing' && next(pri, null).feeder === 42);
  const fill = (() => { const t = both(row(1, 50, 100, 17.5, 0, Array.from({ length: 40 }, (_, k) => k), { 9: [17.5, 0] }), row(41, 50, 400, 17.5, 0, Array.from({ length: 40 }, (_, k) => k))); t['60'] = { x: 1, y: 1, datum_id: 'D2', datum_source: 'mark' }; return t; })();
  const prio = analyse(undefined, fill);
  report('... with every feeder taught, the outlier (10) comes before the stale one (60)', next(prio, null).code === 'outlier' && next(prio, null).feeder === 10 && next(prio, 10).feeder === 10 && next(prio, 10).code === 'outlier');
  const staleOnly = analyse(undefined, (() => { const t = both(taughtAll, row(41, 50, 400, 17.5, 0, Array.from({ length: 40 }, (_, k) => k))); t['60'] = { x: 1, y: 1, datum_id: 'D2', datum_source: 'mark' }; return t; })());
  report('... and with only the stale one left, it is asked for, with the reason', next(staleOnly, null).code === 'stale' && next(staleOnly, null).feeder === 60 && /مرجع/.test(next(staleOnly, null).text));
  report('NEXT on a bad analysis is a refusal sentence, not a throw', (() => { const n = next({ ok: false, state: 'bad_config' }, null); return n.feeder === null && n.code === 'no_analysis' && PERSIAN.test(n.text); })() && next(null, null).code === 'no_analysis' && next(undefined, 3).code === 'no_analysis');
  // suspects only exist in rows of three or four points, so this needs a small layout: three banks of three feeders
  const small = { version: 1, id: 'three_of_three', banks: [{ id: 'A', first: 1, count: 3, axis: 'x', direction: 1 }, { id: 'B', first: 4, count: 3, axis: 'x', direction: 1 }, { id: 'C', first: 7, count: 3, axis: 'x', direction: 1 }] };
  const sTaught = both(row(1, 52, 100, 17.5, 0, [0, 1, 2], { 1: [17, 0] }), row(4, 52, 150, 17.5, 0, [0, 1, 2]), row(7, 52, 200, 17.5, 0, [0, 1, 2]), { '8': { x: 5, y: 5, datum_id: 'D2', datum_source: 'mark' } });
  const sus = analyse(small, sTaught, { current: CUR, feederCount: 9 });
  const nSus = next(sus, null);
  report('NEXT: a row whose points disagree (suspects 1, 2, 3 here) is asked for before the stale feeder (8), after nothing is missing and no outlier exists',
    sus.ok && sus.summary.missing === 0 && sus.summary.outlier === 0 && same(sus.banks[0].suspects, [1, 2, 3]) && sus.feeders['8'].status === 'stale' && nSus.code === 'suspect' && nSus.feeder === 1 && PERSIAN.test(nSus.text), JSON.stringify([sus.summary, nSus]));
  report('... it walks the suspects (1 then 2 then 3) and wraps to 1 again before it ever asks for the stale one', next(sus, 1).feeder === 2 && next(sus, 2).feeder === 3 && next(sus, 3).feeder === 1 && next(sus, 3).code === 'suspect');
  const susFixed = analyse(small, both(sTaught, row(1, 52, 100, 17.5, 0, [0, 1, 2])), { current: CUR, feederCount: 9 });
  report('... and once the suspects are re-taught the stale one is what is asked for', susFixed.banks[0].suspects.length === 0 && next(susFixed, null).code === 'stale' && next(susFixed, null).feeder === 8);
}

// ============================== 11. garbage in ==============================
{
  const GOOD = { x: 100, y: 100, datum_id: 'D1', datum_source: 'switch_home' };
  const t = { '1': GOOD, '40': { x: 100 + 17.5 * 39, y: 100, datum_id: 'D1', datum_source: 'switch_home' }, '0': GOOD, '81': GOOD, '1.5': GOOD, 'abc': GOOD, '01': GOOD, ' 3': GOOD, '-4': GOOD, '7': { x: NaN, y: 1 }, '8': { x: 1, y: Infinity }, '9': { x: '5', y: 1 }, '10': null, '11': 5, '12': [], '13': { x: 1 }, '1e2': GOOD };
  let threw = null, an = null;
  try { an = clone(analyseRaw(OWNER, t, { current: CUR })); } catch (e) { threw = e; }
  report('garbage points (out of range, not numbers, not objects, odd keys) never throw', threw === null && an && an.ok, threw && threw.message);
  report('... each is listed in `ignored` with a Persian sentence, and the good points are used: the two ends still give a line',
    an.ignored.length >= 12 && an.ignored.every(i => PERSIAN.test(i.text) && (i.why === 'out_of_range' || i.why === 'not_a_point')) && an.banks[0].state === 'ok' && an.banks[0].used.length === 2, JSON.stringify(an.ignored.map(i => i.feeder + ':' + i.why)));
  report('... a feeder number that is not 1..80 (0, 81, 1.5, abc, 01, " 3", -4, 1e2) is out_of_range; one with no numeric x/y (NaN, Infinity, "5", null, 5, [], missing y) is not_a_point', ['0', '81', '1.5', 'abc', '01', ' 3', '-4', '1e2'].every(k => an.ignored.some(i => i.feeder === k && i.why === 'out_of_range')) && [7, 8, 9, 10, 11, 12, 13].every(n => an.ignored.some(i => i.feeder === n && i.why === 'not_a_point')));
  report('... and the notes carry them (a person sees that something was dropped)', an.notes.filter(x => /^ignored_/.test(x.code)).length === an.ignored.length);
  for (const bad of [null, undefined, [], 'text', 5, true]) {
    let ok = true; try { const a = clone(analyseRaw(OWNER, bad, { current: CUR })); ok = a.ok && a.summary.taught === 0 && a.summary.missing === 80; } catch (e) { ok = false; }
    report(`taught = ${JSON.stringify(bad)} is read as «nothing taught»`, ok);
  }
  report('options that are garbage (null, a string, a number, current as a string) are read as «no datum known» and never throw', [null, 'x', 5, { current: 'D1' }, { current: 5 }, { current: {} }].every(o => { try { const a = clone(analyseRaw(OWNER, {}, o)); return a.ok && a.current_known === false; } catch (e) { return false; } }));
  const longKey = analyse(undefined, { ['9'.repeat(3000)]: GOOD }, { current: CUR });
  report('a very long key is ignored and quoted shortly in the note (no 3000 character message)', longKey.ignored.length === 1 && longKey.ignored[0].feeder.length <= 40 && longKey.notes.every(x => x.text.length < 400));
}

// ============================== 12. statistics: the rule's false-flag and detection rates ==============================
{
  // Rows of n points with Gaussian scatter sigma per axis (and a planted slip), 40-wide rows, deterministic seeds. These are the figures docs/CYCLE-DATA.md states.
  const run = (n, sigma, slip, trials, seed) => {
    const r = rng(seed);
    let falseFlags = 0, hit = 0, wrongBlame = 0;
    for (let i = 0; i < trials; i++) {
      const pool = Array.from({ length: 40 }, (_, k) => k);
      for (let j = pool.length - 1; j > 0; j--) { const m = Math.floor(r() * (j + 1)); [pool[j], pool[m]] = [pool[m], pool[j]]; }
      const ks = pool.slice(0, n).sort((a, b) => a - b);
      const over = {}; for (const k of ks) over[k] = [gauss(r) * sigma, gauss(r) * sigma];
      let target = null;
      if (slip) { target = ks[Math.floor(r() * ks.length)]; over[target] = [over[target][0] + slip, over[target][1]]; }
      const an = analyse(undefined, row(1, 52, 100, 17.5, 0.01, ks, over));
      const b = an.banks[0];
      if (!slip) { if (b.outliers.length || b.suspects.length) falseFlags++; }
      else { if (b.outliers.includes(target + 1)) hit++; if (b.outliers.some(o => o !== target + 1)) wrongBlame++; }
    }
    return { falseFlags: falseFlags / trials, hit: hit / trials, wrongBlame: wrongBlame / trials };
  };
  let r1 = run(8, 0.1, 0, 300, 1);
  report('STATS: clean rows of 8 with 0.1 mm scatter per axis: the false-flag rate is under 2% (300 rows)', r1.falseFlags < 0.02, JSON.stringify(r1));
  r1 = run(5, 0.02, 0, 300, 2);
  report('STATS: clean rows of 5 with 0.02 mm scatter: no false flag at all (the 0.5 mm floor holds)', r1.falseFlags === 0, JSON.stringify(r1));
  r1 = run(4, 0.1, 0, 300, 3);
  report('STATS: clean rows of 4: no false flag at all (only the half-pitch fact is used with so few points)', r1.falseFlags === 0, JSON.stringify(r1));
  r1 = run(20, 0.05, 0, 200, 4);
  report('STATS: clean rows of 20 with 0.05 mm scatter: under 1% false flags', r1.falseFlags < 0.01, JSON.stringify(r1));
  for (const n of [4, 5, 8, 20, 40]) {
    const q = run(n, 0.05, 17.5, 150, 10 + n);
    report(`STATS: a feeder taught one pitch (17.5 mm) off in a row of ${n} is found (and the right one blamed) every time in 150 rows`, q.hit === 1 && q.wrongBlame === 0, JSON.stringify(q));
  }
  for (const n of [8, 20]) {
    const q = run(n, 0.05, 3, 150, 30 + n);
    report(`STATS: a 3 mm slip in a row of ${n} with 0.05 mm scatter is found in at least 99% of 150 rows`, q.hit >= 0.99, JSON.stringify(q));
  }
  const q5 = run(5, 0.05, 3, 150, 50);
  report('STATS: a 3 mm slip in a row of 5 is found in at least 90% of 150 rows (most of the time, not always: five points leave three degrees of freedom)', q5.hit >= 0.9, JSON.stringify(q5));
  const q4 = run(4, 0.05, 3, 150, 60);
  report('STATS (the limit, stated): a 3 mm slip in a row of FOUR is never reported, and never wrongly blamed on another point', q4.hit === 0 && q4.wrongBlame === 0, JSON.stringify(q4));
  const loose = run(8, 0.2, 0, 300, 70);
  report('STATS (the limit, stated): an operator who teaches with 0.2 mm scatter gets a false flag now and then (under 15% of rows of 8); the floor and the gate are configuration for that', loose.falseFlags < 0.15, JSON.stringify(loose));
}

// ============================== 13. Persian wording of every state ==============================
{
  const scenarios = [
    analyse(undefined, {}),
    analyse(undefined, { '3': { x: 1, y: 1, datum_id: 'D1', datum_source: 'switch_home' } }),
    analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 39])),
    analyse(undefined, both(row(1, 52, 100, 17.5, 0, [0, 5, 9, 15, 22, 30, 39], { 9: [17.5, 0] }), row(41, 50, 400, 17.5, 0.2, [0, 39]), row(1, 0, 0, 3, 3, [2], null, { datum_id: 'Z', datum_source: 'mark' }))),
    analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 1, 2], { 1: [17, 0] })),
    analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 39], null, { datum_id: 'Z', datum_source: 'mark' })),
    analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 39]), { current: null }),
    analyse(undefined, { '1': { x: 100, y: 100, datum_id: 'D1', datum_source: 'switch_home' }, '40': { x: 100.1, y: 100, datum_id: 'D1', datum_source: 'switch_home' }, '99': { x: 1, y: 1 } }),
    analyse(undefined, both(row(1, 50 + 17.5 * 39, 100, -17.5, 0, [0, 39]), row(41, 50, 400, 0.1, 17.5, [0, 39]))),
    analyse({ version: 1, banks: [{ id: 'A', first: 1, count: 5, axis: 'x' }] }, {}),
  ];
  const texts = [];
  const walk = (o, path) => { if (typeof o === 'string') texts.push([path, o]); else if (o && typeof o === 'object') for (const k of Object.keys(o)) walk(o[k], path + '.' + k); };
  const textKeys = new Set(['reason', 'text', 'status_fa', 'state_fa', 'summary_fa', 'rule_fa']);
  const collect = (o) => { if (Array.isArray(o)) o.forEach(collect); else if (o && typeof o === 'object') for (const k of Object.keys(o)) { if (textKeys.has(k) && typeof o[k] === 'string' && o[k] !== '') texts.push([k, o[k]]); else collect(o[k]); } };
  scenarios.forEach(collect);
  report('every word the model says (reason, text, status_fa, state_fa, summary_fa, rule_fa) in ten scenarios is Persian and none says undefined, NaN, null or [object]', texts.length > 30 && texts.every(([k, t]) => PERSIAN.test(t) && !/undefined|NaN|\bnull\b|\[object|Infinity/.test(t)), texts.filter(([k, t]) => !PERSIAN.test(t) || /undefined|NaN|\bnull\b|\[object|Infinity/.test(t)).slice(0, 3).join(' | '));
  const codesSeen = uniq(scenarios.flatMap(a => a.banks ? a.banks.flatMap(b => b.warnings.map(w => w.code)).concat(a.cross.flatMap(x => x.warnings.map(w => w.code))) : []));
  report('the warning codes the scenarios reach include the main ones: ' + codesSeen.join(', '), ['two_points', 'trimmed', 'suspects', 'stale_points', 'direction_conflict', 'axis_conflict', 'mixed_ids'].filter(c => !codesSeen.includes(c)).length <= 1, codesSeen.join(','));
  const states = uniq(scenarios.flatMap(a => a.banks ? a.banks.map(b => b.state) : []));
  report('the row states reached: ok, no_points, only_stale, one_point, degenerate, each with its Persian state_fa', ['ok', 'no_points', 'only_stale', 'one_point', 'degenerate'].every(s => states.includes(s)) && scenarios.every(a => !a.banks || a.banks.every(b => PERSIAN.test(b.state_fa))), states.join(','));
  const cellStates = uniq(scenarios.flatMap(a => a.feeders ? Object.values(a.feeders).map(c => c.status) : []));
  report('the feeder states reached: taught, predicted, missing, stale, outlier, each with its Persian status_fa, and the five wordings are all different', ['taught', 'predicted', 'missing', 'stale', 'outlier'].every(s => cellStates.includes(s)) && uniq(scenarios.flatMap(a => a.feeders ? Object.values(a.feeders).map(c => c.status_fa) : [])).length === 5, cellStates.join(','));
  report('a row\'s summary sentence for an ok row carries the pitch and the largest distance from the line, in Persian digits', scenarios[3].banks[0].summary_fa.includes('گام') && /[۰-۹]/.test(scenarios[3].banks[0].summary_fa) && !/\d/.test(scenarios[3].banks[0].summary_fa.replace(/‎/g, '')));
  report('the bad-configuration refusal sentences are Persian too (checked in section 2); and the datum_unknown note', scenarios[6].notes.some(n => n.code === 'datum_unknown' && PERSIAN.test(n.text)));
}

// ============================== 10. pinned after a mutation run: what a deliberately broken model must not get away with ==============================
// Each check below fails against one specific mutation of the model's text (a guard dropped, a condition inverted, a constant changed) that
// the checks above did not catch. They are small on purpose: one fact each, on its own layout.
{
  const oneBank = (count, rules) => { const c = { version: 1, banks: [{ id: 'A', first: 1, count, axis: 'x', direction: 1 }] }; if (rules) c.rules = rules; return c; };
  const pt = (x, y, id, src) => ({ x, y, datum_id: id || 'D1', datum_source: src || 'switch_home' });
  // The floor is a floor under the half-pitch cap too: with a floor of 3 mm and a pitch of 4 mm (half a pitch 2 mm) a row of FOUR is judged by 3 mm,
  // not by 2.
  const row4 = dy => ({ '1': pt(100, 0), '4': pt(112, dy), '7': pt(124, 0), '10': pt(136, 0) });
  const cfg3 = oneBank(10, { outlier_floor_mm: 3 });
  const f25 = analyse(cfg3, row4(2.5)).banks[0], f35 = analyse(cfg3, row4(3.5)).banks[0];
  report('floor above half a pitch (floor 3 mm, pitch 4 mm), a row of four: a point 2.5 mm off is NOT an outlier (the limit is the floor, 3 mm), one 3.5 mm off is',
    f25.state === 'ok' && f25.outliers.length === 0 && near(f25.threshold.cap_mm, 2, 0.01) && same(f35.outliers, [4]) && near(f35.trimmed[0].limit_mm, 3, 1e-9), JSON.stringify([f25.outliers, f35.outliers, f35.trimmed]));
  // ... and the same for a row of THREE (no row of three may be judged more sharply than a row of four). Each of the three is measured against the
  // line through the other two; for the middle point of 1, 6, 10 sitting dy off, the worst of the three distances is 2.25 dy (the end at feeder 1).
  const row3 = dy => ({ '1': pt(100, 0), '6': pt(120, dy), '10': pt(136, 0) });
  const t11 = analyse(cfg3, row3(1.1)).banks[0], t15 = analyse(cfg3, row3(1.5)).banks[0];
  report('floor above half a pitch (3 mm over a 2 mm half pitch), a row of three: a disagreement of 2.475 mm names no suspect (limit 3 mm, as for a row of four), 3.375 mm does', t11.suspects.length === 0 && t15.suspects.length > 0, JSON.stringify([t11.suspects, t15.suspects]));
  const d08 = analyse(oneBank(10), row3(0.8)).banks[0], d12 = analyse(oneBank(10), row3(1.2)).banks[0];
  report('with the default floor (0.5 mm, below half the pitch) a row of three at pitch 4 mm: a disagreement of 1.8 mm is no suspect, 2.7 mm (more than half a pitch) is', d08.suspects.length === 0 && d12.suspects.length > 0, JSON.stringify([d08.suspects, d12.suspects]));

  // Datum frames when no datum is known: points of the home switches are one frame whatever their ids, the biggest frame is the reference.
  const mixed = both(
    row(1, 52, 100, 17.5, 0, [0, 13, 25], null, { datum_id: 'a', datum_source: 'switch_home' }),
    row(1, 52, 100, 17.5, 0, [39, 7], null, { datum_id: 'b', datum_source: 'switch_home' }),
    row(1, 52, 100, 17.5, 0, [20, 30], null, { datum_id: 'c', datum_source: 'corner_manual' }));
  const nd = analyse(undefined, mixed, { current: null });
  report('no datum known: the points of two different ids that both came from the home switches are ONE frame (5 points), the two hand-set points are the other (stale)',
    same(nd.banks[0].current, [1, 8, 14, 26, 40]) && same(nd.banks[0].stale, [21, 31]) && nd.groups[0].reference === true && same(nd.groups[0].datum_ids, ['a', 'b']) && nd.groups.length === 2 && nd.groups[1].reference === false, JSON.stringify(nd.groups));
  const wd = analyse(undefined, mixed, { current: { id: 'a', source: 'switch_home' } });
  report('... and with a datum in force (id a, home switches) the same rule gives the same frame: the points of id b are in it, the hand-set ones are not', same(wd.banks[0].current, [1, 8, 14, 26, 40]) && same(wd.banks[0].stale, [21, 31]));
  const wd2 = analyse(undefined, mixed, { current: { id: 'c', source: 'corner_manual' } });
  report('... a hand-set datum (id c) is in a frame of its own: only its own points are current, the home-switch points are stale', same(wd2.banks[0].current, [21, 31]) && wd2.banks[0].stale.length === 5);

  // Degenerate rows say which of the two things happened.
  const same5 = analyse(undefined, { '1': pt(100, 100), '2': pt(100, 100), '3': pt(100, 100) }).banks[0];
  report('three points on one place: «degenerate», and the reason says the points are practically at one place (not the trimmed-row sentence)', same5.state === 'degenerate' && same5.reason.includes('تقریباً روی یک جا') && !same5.reason.includes('پس از کنار گذاشتن'), same5.reason);
  const trimmedAway = analyse(undefined, { '1': pt(100, 100), '2': pt(100, 100), '3': pt(100, 100), '4': pt(100, 100), '5': pt(110, 100) }).banks[0];
  report('four points on one place and one 10 mm off: the line through all five has a pitch of 2 mm, the outlier is removed, what is left has none: «degenerate» with the sentence that says so AFTER removing the outlier, and no prediction',
    trimmedAway.state === 'degenerate' && trimmedAway.reason.includes('پس از کنار گذاشتن نقطه‌های پرت') && !trimmedAway.can_predict && trimmedAway.predicted.length === 0, JSON.stringify([trimmedAway.state, trimmedAway.reason]));

  // Facing rows: the half-pitch limit is the smaller pitch's, and a reversed pair compares the pitches with the sign it needs.
  const two = (pa, pb, map, dirB) => ({ version: 1, banks: [{ id: 'A', first: 1, count: 5, axis: 'x', direction: 1 }, { id: 'B', first: 6, count: 5, axis: 'x', direction: dirB }], facing: [{ a: 'A', b: 'B', map }] });
  const pa4 = { '1': pt(100, 0), '5': pt(116, 0) };
  const pb455 = { '6': pt(100, 50), '10': pt(118.2, 50) };   // pitch 4.55 mm: the gap between the rows grows by 2.2 mm over the row
  const xs = analyse(two(4, 4.55, 'same', 1), both(pa4, pb455)).cross[0];
  report('two rows of pitch 4 and 4.55 mm: the gap varies by 2.2 mm along the row, which is more than half of the SMALLER pitch (2 mm): the cross-variation warning is raised (against the larger pitch\'s 2.275 mm it would not be)',
    xs.state === 'ok' && near(xs.gap_variation_mm, 2.2, 1e-9) && xs.warnings.some(w => w.code === 'cross_variation'), JSON.stringify([xs.gap_variation_mm, xs.warnings.map(w => w.code)]));
  const rev = analyse(two(4, 4, 'reversed', -1), both({ '1': pt(100, 0), '5': pt(116, 0) }, { '6': pt(116, 50), '10': pt(100, 50) })).cross[0];
  report('a reversed pair (feeder 6 faces feeder 5, directions opposite): the pitch difference is 0 (the sign of a reversed pair is taken into account), the gap is the same at both ends', rev.state === 'ok' && near(rev.pitch_difference_mm, 0, 1e-9) && near(rev.gap_variation_mm, 0, 1e-9) && rev.warnings.length === 0, JSON.stringify(rev));
  const sameDiff = analyse(two(4, 4.55, 'same', 1), both(pa4, pb455)).cross[0];
  report('and for a plain «same» pair the pitch difference is the plain difference (0.55 mm per feeder)', near(sameDiff.pitch_difference_mm, 0.55, 1e-9), String(sameDiff.pitch_difference_mm));

  // The rules refuse what is not a finite number.
  for (const k of ['outlier_floor_mm', 'outlier_sigma', 'min_pitch_mm']) {
    const v = validate({ version: 1, banks: [{ id: 'A', first: 1, count: 5, axis: 'x' }], rules: { [k]: NaN } });
    report(`rules.${k} = NaN is refused (rules_value), not stored: a NaN compares false with everything and would switch the rule off`, v.ok === false && v.problems.some(p => p.code === 'rules_value' && p.path === 'rules.' + k), JSON.stringify(v.problems));
  }
}

// ============================== 14. the review round of the fix step: what a second look found ==============================
// Added after independent reviewers read the first build and a second mutation run was made against it. Each block names the finding it answers.
{
  const oneBank = (count, rules) => { const c = { version: 1, banks: [{ id: 'A', first: 1, count, axis: 'x', direction: 1 }] }; if (rules) c.rules = rules; return c; };
  const pt = (x, y, id, src) => ({ x, y, datum_id: id || 'D1', datum_source: src || 'switch_home' });
  const ascending = a => a.every((v, i) => i === 0 || a[i - 1] < v);
  const SCATTER = g('FBK_SCATTER_ONLY_FA');

  // ---- one pocket, one number: fbkSpotHeldBy (a teach on ANOTHER feeder's taught point) ----
  const held = g('fbkSpotHeldBy');
  const heldC = (taught, cur, x, y, skip, tol) => clone(held(taught, cur, x, y, skip, tol));
  const tk = { '1': pt(100, 100), '2': pt(117.5, 100), '41': pt(100, 160), '3': pt(100.2, 100, 'D2', 'corner_manual'), '9': pt(300, 100, 'other', 'switch_home') };
  report('FBK_SPOT_TOL_MM is 1 mm: far below any pitch of the owner\'s rows (17.5 mm), far above the status\' own rounding (a micron)', g('FBK_SPOT_TOL_MM') === 1);
  report('a spot 0.36 mm from feeder 1\'s taught point is held by feeder 1 (the distance is given), and by nothing else; the point taught under another datum (3: corner, 0.2 mm away) is in another frame and is not counted',
    same(heldC(tk, CUR, 100.3, 100.2, 5, 1).map(h => h.feeder), [1]) && near(heldC(tk, CUR, 100.3, 100.2, 5, 1)[0].distance_mm, Math.hypot(0.3, 0.2), 1e-12));
  report('the feeder being taught is never its own holder (a re-teach of feeder 1 on feeder 1\'s spot is allowed here; the card asks about overwriting)', heldC(tk, CUR, 100, 100, 1, 1).length === 0 && heldC(tk, CUR, 100, 100, 2, 1).length === 1);
  report('two holders are listed nearest first, and equal distances by feeder number', (() => {
    const t = { '5': pt(101, 100), '4': pt(99, 100), '6': pt(100, 100.5) };
    return same(heldC(t, CUR, 100, 100, 99, 1).map(h => h.feeder), [6, 4, 5]);
  })());
  report('the edge: exactly 1.0 mm away is held (the test is «within», not «strictly within»), 1.0625 mm is not', heldC({ '1': pt(100, 100) }, CUR, 101, 100, 2, 1).length === 1 && heldC({ '1': pt(100, 100) }, CUR, 101.0625, 100, 2, 1).length === 0);
  report('the frame rule is the model\'s: a point taught under another id from the home switches is in the same frame as a datum from the home switches; a mark datum is not',
    heldC({ '9': pt(100, 100, 'x', 'switch_home') }, { id: 'y', source: 'switch_home' }, 100, 100, 2, 1).length === 1 && heldC({ '9': pt(100, 100, 'x', 'mark') }, { id: 'y', source: 'mark' }, 100, 100, 2, 1).length === 0);
  report('no datum known: nothing is comparable, so nothing is held; a spot that is not a number, a map that is not an object, rubbish entries: an empty answer, never a throw',
    heldC(tk, null, 100, 100, 5, 1).length === 0 && heldC(tk, CUR, NaN, 100, 5, 1).length === 0 && heldC(tk, CUR, 100, undefined, 5, 1).length === 0 && heldC(null, CUR, 100, 100, 5, 1).length === 0 && heldC([1, 2], CUR, 100, 100, 5, 1).length === 0
    && heldC({ '0': pt(100, 100), 'x': pt(100, 100), '7': null, '8': { x: 100 }, '10': { x: 'a', y: 100 }, '11': 5 }, CUR, 100, 100, 5, 1).length === 0);
  const fz = deepFreeze({ '1': pt(100, 100) });
  report('the held-by check changes none of its inputs (frozen input, frozen frame)', (() => { try { held(fz, deepFreeze({ id: 'D1', source: 'switch_home' }), 100, 100, 2, 1); return true; } catch (e) { return false; } })());

  // ---- a position that is not TAUGHT BY EYE is not shown as taught (a hand-edited or migrated file) ----
  const withSrc = (src) => ({ '1': { ...pt(52, 100), source: 'taught_topcam' }, '40': { ...pt(734.5, 100), source: 'taught_topcam' }, '20': { ...pt(384.5, 100), source: src } });
  const legacy = analyse(undefined, withSrc('legacy'));
  report('a record whose xy_source is «legacy» is NOT taught by eye: it is listed as ignored with its source named and the reason, it is not in the line, its cell is not «taught», and the note is in the notes',
    legacy.ignored.length === 1 && legacy.ignored[0].why === 'not_taught_by_camera' && legacy.ignored[0].feeder === 20 && /«legacy»/.test(legacy.ignored[0].text) && /۲۰/.test(legacy.ignored[0].text) && PERSIAN.test(legacy.ignored[0].text)
    && !legacy.banks[0].taught.includes(20) && legacy.feeders['20'].status === 'predicted' && legacy.feeders['20'].x === null && legacy.notes.some(n => n.code === 'ignored_not_taught_by_camera'), JSON.stringify(legacy.ignored));
  report('... the same record with xy_source «taught_topcam» is taught, and one with no source at all given to the model (undefined: the caller says nothing) is taken as taught too',
    analyse(undefined, withSrc('taught_topcam')).feeders['20'].status === 'taught' && analyse(undefined, (() => { const w = withSrc('x'); delete w['20'].source; return w; })()).feeders['20'].status === 'taught');
  report('... an empty source (the file has a position and writes none: «xy_source» null in feeders.json) and a null one say «not written», other words are named as they are: «operator», «assumed»',
    /نوشته نشده/.test(analyse(undefined, withSrc('')).ignored[0].text) && /نوشته نشده/.test(analyse(undefined, withSrc(null)).ignored[0].text) && /«operator»/.test(analyse(undefined, withSrc('operator')).ignored[0].text) && /«assumed»/.test(analyse(undefined, withSrc('assumed')).ignored[0].text));
  report('... with only legacy points a row has no line (they do not make one), and the totals do not count them as taught',
    (() => { const a = analyse(undefined, { '1': { ...pt(52, 100), source: 'legacy' }, '40': { ...pt(734.5, 100), source: 'legacy' } }); return a.banks[0].state === 'no_points' && a.summary.taught === 0 && a.ignored.length === 2; })());

  // ---- the facing entry of a configuration: a bank that was refused is not «unknown» ----
  const own = () => clone(OWNER);
  const codesOf = r => r.problems.map(p => p.code);
  {
    const c = own(); c.banks[0].direction = 2; c.facing[0].map = 'sideways';
    const r = validate(c);
    report('a bad direction on bank A AND a bad facing map: the problems are bank_direction, facing_map and facing_bank_refused, and NOT «facing_unknown_bank» (A and B both exist: the ids are right)',
      !r.ok && codesOf(r).includes('bank_direction') && codesOf(r).includes('facing_map') && codesOf(r).includes('facing_bank_refused') && !codesOf(r).includes('facing_unknown_bank'), JSON.stringify(r.problems.map(p => p.code + '@' + p.path)));
    const t = r.problems.find(p => p.code === 'facing_bank_refused').text;
    report('... the refused-bank problem names the bank and says what is not checked until it is right (count, axis and direction of the pair), in Persian', /«A»/.test(t) && /خودش ایراد دارد/.test(t) && /شمار، امتداد و جهتِ این جفت/.test(t) && !/«B»/.test(t) && t.startsWith('facing[0]:'), t);
    const c2 = own(); c2.banks[1].count = 401;
    const r2 = validate(c2);
    report('bank B refused for its count (401 is outside 1..FBK_MAX_COUNT): its facing entry says «B itself has a problem», not «unknown»', codesOf(r2).includes('bank_count') && codesOf(r2).includes('facing_bank_refused') && !codesOf(r2).includes('facing_unknown_bank') && /«B»/.test(r2.problems.find(p => p.code === 'facing_bank_refused').text));
    const c3 = own(); c3.banks[0].axis = 'z'; c3.facing.push({ a: 'B', b: 'A', map: 'same' });
    const r3 = validate(c3);
    report('a duplicate pair is found even when one bank of it was refused (facing[1] repeats facing[0]), and each entry\'s own problem is listed', codesOf(r3).filter(x => x === 'facing_bank_refused').length === 2 && r3.problems.some(p => p.code === 'facing_bank_refused' && p.path === 'facing[0]') && r3.problems.some(p => p.code === 'facing_bank_refused' && p.path === 'facing[1]') && r3.problems.some(p => p.code === 'facing_duplicate' && p.path === 'facing[1]'), JSON.stringify(r3.problems.map(p => p.code + '@' + p.path)));
    const c4 = own(); c4.facing[0].b = 'Q';
    const r4 = validate(c4);
    report('an id that is in no bank at all is «unknown» and says WHICH one is not in the list («Q»), and the text still gives what arrived', codesOf(r4).includes('facing_unknown_bank') && /«Q» در آن فهرست نیست/.test(r4.problems.find(p => p.code === 'facing_unknown_bank').text) && /«A» و «Q» رسیده/.test(r4.problems.find(p => p.code === 'facing_unknown_bank').text));
    const c5 = own(); c5.facing[0] = { a: 'Q', b: 'A', map: 'mirror' };
    const r5 = validate(c5);
    report('an unknown id and a bad map in one entry: both are listed (neither hides the other)', codesOf(r5).includes('facing_unknown_bank') && codesOf(r5).includes('facing_map'));
    const c6 = own(); c6.facing[0] = { a: 'A', b: 'A', map: 'mirror' };
    const r6 = validate(c6);
    report('a bank facing itself with a bad map: both are listed', codesOf(r6).includes('facing_same_bank') && codesOf(r6).includes('facing_map'));
    const c7 = own(); c7.facing[0].map = 'reversed'; c7.banks[1].count = 39; c7.banks[1].axis = 'y';
    report('a valid pair is unchanged: counts first (a different count is reported, not also the axis), as before', (() => { const r7 = validate(c7); return codesOf(r7).includes('facing_counts') && !codesOf(r7).includes('facing_axis'); })());
    report('the owner\'s layout is still valid, and so is the second facing entry shape (same pair reversed order is a duplicate, a different pair is not)', validate(own()).ok && (() => { const c8 = { version: 1, banks: [{ id: 'A', first: 1, count: 4, axis: 'x' }, { id: 'B', first: 5, count: 4, axis: 'x' }, { id: 'C', first: 9, count: 4, axis: 'x' }], facing: [{ a: 'A', b: 'B', map: 'same' }, { a: 'B', b: 'C', map: 'same' }] }; return validate(c8).ok; })());
  }

  // ---- the validator's numbers are written as the model's are, and the sentences are whole ----
  {
    const R = o => validate(o).problems;
    const c = own(); c.banks[1].first = 42;
    report('a range problem writes its numbers in Persian digits («تا فیدر ۸۱ می‌رود ولی دستگاه ۸۰ فیدر دارد»), not 81 and 80', R(c).find(p => p.code === 'bank_range').text === 'banks[1]: ردیف «B» تا فیدر ۸۱ می‌رود ولی دستگاه ۸۰ فیدر دارد.');
    const o = own(); o.banks[1].first = 40;
    report('an overlap writes both ranges in Persian digits', R(o).find(p => p.code === 'bank_overlap').text === 'ردیف‌های «A» (فیدر ۱ تا ۴۰) و «B» (فیدر ۴۰ تا ۷۹) روی هم می‌افتند؛ هر فیدر در یک ردیف است.', R(o).find(p => p.code === 'bank_overlap').text);
    const f = own(); f.rules.outlier_floor_mm = 10.5;
    report('a rule above its range is told as a whole Persian sentence: «باید عددی بیشتر از ۰ و حداکثر ۱۰ باشد» (a floor of exactly 0 is refused too), not «بیشتر از 0 تا 10»', R(f).find(p => p.code === 'rules_value').text === '«rules.outlier_floor_mm» باید عددی بیشتر از ۰ و حداکثر ۱۰ باشد.');
    const q = own(); q.rules.outlier_sigma = 1.9;
    report('a gate under its range: «باید عددی از ۲ تا ۱۰ باشد»', R(q).find(p => p.code === 'rules_value').text === '«rules.outlier_sigma» باید عددی از ۲ تا ۱۰ باشد.');
    const v = own(); v.version = 2;
    report('a wrong version says which number to write, as the JSON needs it (an English digit, in quotes), and what arrived', R(v).find(p => p.code === 'config_version').text === '«version» باید دقیقاً عدد "1" باشد (قالب پیکربندی ردیف‌ها)؛ مقدار رسیده: 2.');
    const d = own(); d.banks[0].direction = 2;
    report('a bad direction says the values to type in English digits and quotes ("1", "-1", null)', R(d).find(p => p.code === 'bank_direction').text.includes('"1"') && R(d).find(p => p.code === 'bank_direction').text.includes('"-1"') && R(d).find(p => p.code === 'bank_direction').text.includes('رقم انگلیسی'));
    const n = own(); n.banks[1].count = 39;
    report('a count mismatch of facing rows writes the counts in Persian digits', R(n).find(p => p.code === 'facing_counts').text === 'facing[0]: ردیف‌های روبه‌رو باید شمار فیدر برابر داشته باشند؛ «A» ۴۰ و «B» ۳۹ دارد.', R(n).find(p => p.code === 'facing_counts').text);
    const dd = own(); dd.banks[1].direction = -1;
    report('a direction conflict of a facing pair names the two directions as typed ("1" and "-1")', R(dd).find(p => p.code === 'facing_direction').text === 'facing[0]: با "same" جهت دو ردیف باید یکی باشد، ولی «A» "1" و «B» "-1" است.', R(dd).find(p => p.code === 'facing_direction').text);
    const many = { version: 1, banks: Array.from({ length: 65 }, (_, i) => ({ id: 'b' + i, first: i + 1, count: 1, axis: 'x' })) };
    report('too many banks: «بیش از ۶۴ ردیف پذیرفته نمی‌شود.»', R(many).find(p => p.code === 'banks_many').text === 'بیش از ۶۴ ردیف پذیرفته نمی‌شود.');
    const tx = own(); tx.title = 'x'.repeat(121);
    report('a long title: «حداکثر ۱۲۰ نویسه»', R(tx).find(p => p.code === 'config_text').text === '«title» باید متنی حداکثر ۱۲۰ نویسه باشد.');
    report('every problem text of the validator carries no English digit outside a path (banks[0], facing[1]) and a quoted JSON value: the digits are Persian', (() => {
      const bad = [];
      for (const mut of [c, o, f, q, n, dd, many, tx]) for (const p of R(mut)) { const t = p.text.replace(/(banks|facing)\[\d+\]/g, '').replace(/"-?\d+"/g, '').replace(/«[^»]*»/g, ''); if (/\d/.test(t)) bad.push(p.text); }
      return bad.length === 0;
    })());
  }

  // ---- exactly on the limit: «on the limit is accepted, just over it is flagged» for each rule (dyadic numbers, so the edge is exact) ----
  {
    const okBanks = k => ({ version: 1, banks: Array.from({ length: k }, (_, i) => ({ id: 'b' + i, first: i + 1, count: 1, axis: 'x' })) });
    report('exactly 64 banks are accepted, 65 are refused', validate(okBanks(64), null).ok && !validate(okBanks(65), null).ok);
    const lim = (key, len) => { const c = own(); c[key] = 'x'.repeat(len); return validate(c); };
    report('text limits on their edges: id 60 accepted / 61 refused, title 120 / 121, basis 600 / 601', lim('id', 60).ok && !lim('id', 61).ok && lim('title', 120).ok && !lim('title', 121).ok && lim('basis', 600).ok && !lim('basis', 601).ok);
    const nm = len => { const c = own(); c.banks[0].name = 'x'.repeat(len); return validate(c); };
    report('a bank name: 80 characters accepted, 81 refused', nm(80).ok && !nm(81).ok);
    // three points: 1, 2, 3 at pitch 4, the middle one dy off: the worst leave-one-out distance is 2 dy, the limit is max(floor 0.5, half pitch 2) = 2
    const row3 = dy => ({ '1': pt(100, 0), '2': pt(104, dy), '3': pt(108, 0) });
    const e1 = analyse(oneBank(10), row3(1)).banks[0], e2 = analyse(oneBank(10), row3(1.0625)).banks[0];
    report('THREE points, the worst leave-one-out distance exactly half a pitch (2 mm over a pitch of 4): no suspect (the test is «more than»); 2.125 mm: suspects', e1.suspects.length === 0 && e2.suspects.length === 3 - 0 + 0 || (e1.suspects.length === 0 && e2.suspects.length > 0), JSON.stringify([e1.suspects, e2.suspects]));
    // outlier limit: a perfect row (no scatter), one point dy off, the limit is the floor 0.5
    const flat = [0, 5, 10, 15, 20, 25, 30, 39];
    const off = dy => analyse(undefined, row(1, 52, 100, 17.5, 0, flat, { 15: [0, dy] })).banks[0];
    report('an outlier exactly on the floor (0.5 mm off a perfect row) is NOT one; 0.5625 mm is', off(0.5).outliers.length === 0 && same(off(0.5625).outliers, [16]));
    // cross-bank: gap variation and mean shift against half the smaller pitch (pitch 4, half 2)
    const two = (dx, dxEnd) => ({ version: 1, banks: [{ id: 'A', first: 1, count: 5, axis: 'x', direction: 1 }, { id: 'B', first: 6, count: 5, axis: 'x', direction: 1 }], facing: [{ a: 'A', b: 'B', map: 'same' }] });
    const pa = { '1': pt(100, 0), '5': pt(116, 0) };
    const varied = v => analyse(two(), both(pa, { '6': pt(100 - v / 2, 50), '10': pt(116 + v / 2, 50) })).cross[0];
    report('cross-bank gap variation exactly half the smaller pitch (2 mm over 4): no warning; 2.0625 mm: the warning', !varied(2).warnings.some(w => w.code === 'cross_variation') && varied(2.0625).warnings.some(w => w.code === 'cross_variation'), JSON.stringify([varied(2).gap_variation_mm, varied(2).warnings.map(w => w.code)]));
    const shifted = s => analyse(two(), both(pa, { '6': pt(100 + s, 50), '10': pt(116 + s, 50) })).cross[0];
    report('cross-bank shift exactly half the smaller pitch (2 mm): no warning; 2.0625 mm: the warning', !shifted(2).warnings.some(w => w.code === 'cross_shift') && shifted(2.0625).warnings.some(w => w.code === 'cross_shift') && near(shifted(2).shift_mm, 2, 1e-12), JSON.stringify([shifted(2).shift_mm, shifted(2).warnings.map(w => w.code)]));
    // minimum pitch: exactly 1 mm is a line, just under is degenerate
    const mp = x => analyse(oneBank(5), { '1': pt(100, 0), '2': pt(x, 0) }).banks[0];
    report('a pitch exactly equal to the minimum (1 mm) gives a line; 0.9375 mm is «degenerate»', mp(101).state === 'ok' && mp(100.9375).state === 'degenerate');
    // the axis: |along| equal to |across| still counts as along the row's axis
    const ax = across => analyse(oneBank(5), { '1': pt(100, 0), '2': pt(104, across) }).banks[0].fit;
    report('a step whose along and across parts are equal (4 and 4) still runs «along» the row; with the across part just larger it does not (axis_conflict)', ax(4).axis_ok === true && ax(4.0625).axis_ok === false);
  }

  // ---- three points: only the one that is far from the line of the other two is a suspect ----
  {
    const asym = analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 1, 20], { 20: [0, 12] })).banks[0];
    report('THREE points where one (feeder 21) is 12 mm off the line of the other two: only feeder 21 is named a suspect (not the two that agree)', same(asym.suspects, [21]) && asym.outliers.length === 0, JSON.stringify(asym.suspects));
  }

  // ---- the lists are ordered, and so are the groups ----
  {
    const r = rng(77);
    const ks = [0, 3, 6, 9, 12, 15, 18, 21, 27, 33, 36, 39];
    const two = analyse(undefined, row(1, 52, 100, 17.5, 0.02, ks, { 27: [0, 12], 6: [17.5, 0] })).banks[0];
    report('outliers, taught, current, used and the residual list are in ascending feeder order whatever order they were found in', ascending(two.outliers) && ascending(two.taught) && ascending(two.current) && ascending(two.used) && ascending(two.residuals.map(x => x.feeder)) && two.residuals.length === 12, JSON.stringify(two.outliers));
    const sus = analyse(undefined, row(1, 52, 100, 17.5, 0, [0, 1, 2, 3], { 1: [8, 0], 2: [-8, 0] })).banks[0];
    report('suspects are ascending too', sus.suspects.length >= 2 && ascending(sus.suspects));
    const mk = (id, src, x) => ({ x, y: 0, datum_id: id, datum_source: src });
    const tieIn = { '1': mk('D1', 'switch_home', 50), '2': mk('D1', 'switch_home', 67.5), '3': mk('M', 'mark', 85), '4': mk('M', 'mark', 102.5) };
    const noCur = analyse(undefined, tieIn, { current: null });
    report('no datum known and two frames of equal size: the winner is the first by frame key («id:M» comes before «switch_home»), whatever order the points arrive in (the documented tie-break)',
      noCur.groups[0].reference === true && same(noCur.groups[0].feeders, [3, 4]) && same(noCur.groups[0].datum_ids, ['M']) && same(noCur.groups[1].feeders, [1, 2]) && same(clone(analyseRaw(OWNER, { '4': tieIn['4'], '3': tieIn['3'], '2': tieIn['2'], '1': tieIn['1'] }, { current: null }).groups), noCur.groups));
    const grp = analyse(undefined, both(row(1, 0, 0, 3, 3, [0, 1], null, { datum_id: 'z', datum_source: 'mark' }), row(1, 0, 0, 3, 3, [5, 6], null, { datum_id: 'b', datum_source: 'corner_manual' }), row(1, 0, 0, 3, 3, [10, 11, 12], null, { datum_id: 'a', datum_source: 'switch_home' }), row(1, 0, 0, 3, 3, [20], null, { datum_id: 'a2', datum_source: 'switch_home' })));
    const stale = grp.groups.filter(x => !x.reference);
    report('the groups: the reference frame first; the other frames in order of their frame key; the feeders and the datum ids of each group ascending; the home-switch ids merged into the reference are both listed',
      grp.groups[0].reference && same(grp.groups[0].feeders, [11, 12, 13, 21]) && same(grp.groups[0].datum_ids, ['a', 'a2']) && same(stale.map(x => x.datum_ids[0]), ['b', 'z']) && stale.every(x => ascending(x.feeders)), JSON.stringify(grp.groups));
  }

  // ---- cells and predictions carry the fields the page reads ----
  {
    const a = analyse(undefined, both(row(1, 50, 100, 17.5, 0, [0, 6, 39]), row(41, 50, 160, 17.5, 0, [0, 39])));
    report('a cell knows its row and its place in it (index), a feeder outside every row has index null; a prediction says whether that feeder was taught', a.feeders['7'].index === 6 && a.feeders['1'].index === 0 && a.feeders['41'].index === 0 && a.feeders['80'].index === 39 && a.feeders['7'].bank === 'A'
      && a.banks[0].predicted.find(p => p.feeder === 7).taught === true && a.banks[0].predicted.find(p => p.feeder === 8).taught === false && analyse({ version: 1, banks: [{ id: 'A', first: 1, count: 5, axis: 'x' }] }, {}).feeders['9'].index === null);
    report('the default configuration says what it is (id and title), in Persian', OWNER.id === 'owner_2026_10_28_two_rows_of_40' && PERSIAN.test(OWNER.title) && PERSIAN.test(OWNER.basis) && /۲۰۲۶-۱۰-۲۸/.test(OWNER.basis));
    // the cross gap is built from the fitted lines themselves, not from their origins rounded to the micron
    const frac = analyse(undefined, both(row(1, 50.0004, 100.0003, 17.5, 0, [0, 39]), row(41, 50.0016, 400.0003, 17.5, 0, [0, 39]))).cross[0];
    report('the gap between facing rows is computed from the fitted lines, not from origins rounded to a micron (50.0004 and 50.0016: the gap is 0.0012 mm, not 0.002)', near(frac.pairs[0].gap.x, 0.0012, 1e-9) && near(frac.pairs[1].gap.x, 0.0012, 1e-9) && near(frac.pairs[0].gap.y, 300, 1e-9), JSON.stringify(frac.pairs));
  }

  // ---- null is null, not NaN or a missing key: read from the un-cloned result ----
  {
    const raw = analyseRaw(OWNER, both(row(1, 50, 100, 17.5, 0, [0, 39]), row(41, 50, 160, 17.5, 0, [0, 1])), { current: CUR });
    const A = raw.banks[0], B = raw.banks[1];
    report('two points: the standard error, sigma and every uncertainty are exactly null in the raw result (a JSON copy would hide NaN and undefined as null)', A.fit.pitch_se_mm === null && A.fit.sigma_mm === null && A.predicted.every(p => p.uncertainty_mm === null) && A.fit.neighbour_steps === null && B.fit.neighbour_steps.count === 1 && B.fit.neighbour_steps.sd_mm === null);
    const bad = [];
    const walk = (o, path) => { if (typeof o === 'number' && !isFinite(o)) bad.push(path + '=' + o); else if (o === undefined) bad.push(path + '=undefined'); else if (o && typeof o === 'object') for (const k of Object.keys(o)) walk(o[k], path + '.' + k); };
    walk(raw, '');
    report('nowhere in the raw result of a two-point row is there a NaN, an Infinity or an undefined (every absent number is null)', bad.length === 0, bad.slice(0, 4).join(', '));
    report('the sentence of a two-point row is whole: «خط از ۲ نقطه؛ بیشترین فاصلهٔ نقطه‌ها از خط ۰٫۰۰ mm (با دو نقطه همیشه صفر است).»', A.summary_fa === 'خط از ۲ نقطه؛ بیشترین فاصلهٔ نقطه‌ها از خط ۰٫۰۰ mm (با دو نقطه همیشه صفر است).', A.summary_fa);
    // the spread of the neighbouring spacing against an independent oracle: sample (n - 1) standard deviation, the real minimum and maximum
    const ks = [0, 1, 2, 5, 6, 9, 10, 11, 20, 30, 39];
    const rr = rng(5150);
    const over = {}; for (const k of ks) over[k] = [gauss(rr) * 0.08, gauss(rr) * 0.08];
    const t = row(1, 52, 100, 17.5, 0.02, ks, over);
    const nb = analyse(undefined, t).banks[0].fit.neighbour_steps;
    const pairs = [[0, 1], [1, 2], [5, 6], [9, 10], [10, 11]];
    const steps = pairs.map(([a, b]) => Math.hypot((52 + b * 17.5 + over[b][0]) - (52 + a * 17.5 + over[a][0]), (100 + b * 0.02 + over[b][1]) - (100 + a * 0.02 + over[a][1])));
    const mean = steps.reduce((x, y) => x + y, 0) / steps.length;
    const sd = Math.sqrt(steps.reduce((x, y) => x + (y - mean) * (y - mean), 0) / (steps.length - 1));
    report('the neighbour spacing figures are an independent oracle\'s: five adjacent pairs, the smallest and the largest of them (not the first and the last), and the SAMPLE standard deviation (n - 1)',
      nb.count === 5 && near(nb.min_mm, Math.min(...steps), 1e-9) && near(nb.max_mm, Math.max(...steps), 1e-9) && near(nb.sd_mm, sd, 1e-9) && Math.min(...steps) !== steps[0] && Math.max(...steps) !== steps[steps.length - 1], JSON.stringify([nb, steps]));
  }

  // ---- the residuals, signed, along and across the row ----
  {
    // A tilted row: step (15, 8), pitch 17. Feeder 11 (k = 10) taught 3 mm toward +X of an otherwise exact line.
    const ks = [0, 5, 10, 15, 20, 25, 30, 39];
    const ex = analyse(undefined, row(1, 50, 100, 15, 8, ks, { 10: [3, 0] })).banks[0];
    const rs = ex.residuals.find(x => x.feeder === 11);
    report('a point taught 3 mm toward +X of an exact tilted line (step 15, 8): its residual is dx +3, dy 0 (taught minus line, not the other way), r 3, along the row +3 x 15/17, across the row -3 x 8/17',
      ex.outliers.includes(11) && rs.outlier === true && near(rs.dx, 3, 1e-9) && near(rs.dy, 0, 1e-9) && near(rs.r_mm, 3, 1e-9) && near(rs.along_mm, 3 * 15 / 17, 1e-9) && near(rs.across_mm, -3 * 8 / 17, 1e-9), JSON.stringify(rs));
    const ey = analyse(undefined, row(1, 50, 100, 15, 8, ks, { 10: [0, -2] })).banks[0].residuals.find(x => x.feeder === 11);
    report('... and 2 mm toward -Y: dx 0, dy -2, along -2 x 8/17 (it goes against the row\'s direction), across -2 x 15/17', near(ey.dx, 0, 1e-9) && near(ey.dy, -2, 1e-9) && near(ey.r_mm, 2, 1e-9) && near(ey.along_mm, -2 * 8 / 17, 1e-9) && near(ey.across_mm, -2 * 15 / 17, 1e-9), JSON.stringify(ey));
    // a point that stays in the fit: its residual is against the line through all the active points (independent oracle), and every figure is signed
    const rr = rng(31337);
    const over = {}; for (const k of ks) over[k] = [gauss(rr) * 0.1, gauss(rr) * 0.1];
    const bank = analyse(undefined, row(1, 50, 100, 15, 8, ks, over)).banks[0];
    const L = oracle(ks.map(k => ({ k, x: 50 + 15 * k + over[k][0], y: 100 + 8 * k + over[k][1] })));
    const pitch = Math.hypot(L.bx, L.by), ux = L.bx / pitch, uy = L.by / pitch;
    report('the residuals of a noisy tilted row are the oracle\'s, signed: dx, dy, the length, and the parts along and across the row (along = dx ux + dy uy, across = -dx uy + dy ux)',
      bank.outliers.length === 0 && bank.residuals.length === ks.length && ks.every(k => { const x = bank.residuals.find(q => q.feeder === k + 1); const q = at(L, k); const dx = 50 + 15 * k + over[k][0] - q.x, dy = 100 + 8 * k + over[k][1] - q.y;
        return near(x.dx, dx, 1e-9) && near(x.dy, dy, 1e-9) && near(x.r_mm, Math.hypot(dx, dy), 1e-9) && near(x.along_mm, dx * ux + dy * uy, 1e-9) && near(x.across_mm, -dx * uy + dy * ux, 1e-9) && x.outlier === false; }));
  }

  // ---- the scatter term of the limit: a row of six taught points with a loose hand and one end slipped, against an independent computation ----
  {
    const limitOracle = (act, idx, rules) => {
      const rest = act.filter((_, i) => i !== idx), m = rest.length, c = act[idx];
      const L = oracle(rest);
      const res = rest.map(p => Math.hypot(p.x - at(L, p.k).x, p.y - at(L, p.k).y)).sort((a, b) => a - b);
      const med = m % 2 ? res[(m - 1) / 2] : (res[m / 2 - 1] + res[m / 2]) / 2;
      const sigmaAxis = med / (1.1774100225154747 * Math.sqrt((m - 2) / m));
      const kb = rest.reduce((s, p) => s + p.k, 0) / m, skk = rest.reduce((s, p) => s + (p.k - kb) * (p.k - kb), 0);
      const sigmaPred = sigmaAxis * Math.sqrt(1 + 1 / m + ((c.k - kb) * (c.k - kb)) / skk);
      const pitch = Math.hypot(L.bx, L.by), cap = 0.5 * pitch;
      return { dev: Math.hypot(c.x - at(L, c.k).x, c.y - at(L, c.k).y), limit: Math.max(rules.floor, Math.min(rules.gate * sigmaPred, cap)), sigmaPred, cap };
    };
    for (const [seed, ksel, slipIdx] of [[11, [0, 6, 13, 21, 30, 39], 5], [12, [0, 4, 11, 19, 27, 33, 39], 0], [13, [2, 9, 15, 22, 31, 38], 5]]) {
      const rr = rng(seed);
      const over = {}; for (const k of ksel) over[k] = [gauss(rr) * 0.2, gauss(rr) * 0.2];
      const kS = ksel[slipIdx];
      over[kS] = [over[kS][0], over[kS][1] + 7];
      const act = ksel.map(k => ({ k, x: 52 + 17.5 * k + over[k][0], y: 100 + 0.02 * k + over[k][1] }));
      const o = limitOracle(act, slipIdx, { floor: 0.5, gate: 4 });
      const b = analyse(undefined, row(1, 52, 100, 17.5, 0.02, ksel, over)).banks[0];
      report(`SCATTER TERM (seed ${seed}, ${ksel.length} points, feeder ${kS + 1} 7 mm off, hand 0.2 mm): the point is the one trimmed, and its limit is exactly the independent max(floor, min(4 sigma_pred, half a pitch)) = ${o.limit.toFixed(4)} mm, with sigma_pred widened by 1/m and by the point's leverage`,
        same(b.outliers, [kS + 1]) && o.limit > 0.6 && o.limit < o.cap && near(b.trimmed[0].limit_mm, o.limit, 1e-9) && near(b.trimmed[0].deviation_mm, o.dev, 1e-9), JSON.stringify([b.trimmed, o]));
    }
    // a false-flag ceiling for an operator who teaches with a loose hand: dropping the widening (1/m, leverage) doubles it (about 11 % against 5 % of rows of five at 0.15 mm)
    const rate = (n, sigma, trials, seed) => {
      const rr = rng(seed); let flagged = 0;
      for (let i = 0; i < trials; i++) {
        const pool = Array.from({ length: 40 }, (_, k) => k);
        for (let j = pool.length - 1; j > 0; j--) { const m = Math.floor(rr() * (j + 1)); [pool[j], pool[m]] = [pool[m], pool[j]]; }
        const ks = pool.slice(0, n).sort((a, b) => a - b);
        const ov = {}; for (const k of ks) ov[k] = [gauss(rr) * sigma, gauss(rr) * sigma];
        const bk = analyse(undefined, row(1, 52, 100, 17.5, 0.01, ks, ov)).banks[0];
        if (bk.outliers.length || bk.suspects.length) flagged++;
      }
      return flagged / trials;
    };
    const f5 = rate(5, 0.15, 1000, 20261112);
    report('STATS: clean rows of FIVE taught with 0.15 mm scatter per axis: under 8% are flagged (1000 rows; the figure of the rule as built is about 5%; without the 1/m and leverage widening it is about 11%)', f5 < 0.08, String(f5));
    const f6 = rate(6, 0.2, 1000, 20261113);
    report('STATS: clean rows of SIX with 0.2 mm scatter: under 12% are flagged (1000 rows; about 8% as built)', f6 < 0.12, String(f6));
  }

  // ---- the sentences, whole: the values sit in their own places ----
  {
    const ks = [0, 5, 10, 15, 20, 25, 30, 39];
    const rr = rng(2024);
    const over = {}; for (const k of ks) over[k] = [gauss(rr) * 0.07, gauss(rr) * 0.07];
    const act = ks.map(k => ({ k, x: 50 + 17.4 * k + over[k][0], y: 100 + 0.3 * k + over[k][1] }));
    const bank = analyse(undefined, row(1, 50, 100, 17.4, 0.3, ks, over)).banks[0];
    const L = oracle(act);
    let ssr = 0, maxr = 0; for (const p of act) { const q = at(L, p.k), d = Math.hypot(p.x - q.x, p.y - q.y); ssr += d * d; maxr = Math.max(maxr, d); }
    const sigma = Math.sqrt(ssr / (act.length - 2)), kb = ks.reduce((s, k) => s + k, 0) / ks.length, skk = ks.reduce((s, k) => s + (k - kb) * (k - kb), 0);
    const expected = `خط از ${fa(8, 0)} نقطه؛ گام ${fa(Math.hypot(L.bx, L.by), 3)} mm، با ±${fa(sigma / Math.sqrt(skk), 3)} mm خطای معیار گام (${SCATTER}); بیشترین فاصلهٔ نقطه‌ها از خط ${fa(maxr, 2)} mm.`.replace('); بیشترین', ')؛ بیشترین');
    report('the sentence of a row (8 noisy points): the pitch, then the ± LABELLED as the standard error of the pitch from the scatter of the taught points (not an accuracy; the counter scale and shared errors are said not to be in it), then the largest distance from the line, each in its own place',
      bank.summary_fa === expected && bank.summary_fa.includes('خطای معیار گام') && bank.summary_fa.includes('دقتِ اندازه‌گیری‌شده نیست') && bank.summary_fa.includes('مقیاس شمارندهٔ گانتری'), bank.summary_fa + ' || ' + expected);
    const cfgR = clone(OWNER); cfgR.rules.outlier_floor_mm = 0.8; cfgR.rules.outlier_sigma = 6;
    const rb = analyse(cfgR, row(1, 50, 100, 17.5, 0, ks, { 10: [0, 3] })).banks[0];
    report('the rule sentence is made of the words, with the floor, the gate and half the pitch each in its own place (0.80 mm, 6 times, 8.75 mm), and says the scatter term needs five points (the Latin max( and min( are gone)',
      rb.threshold.rule_fa === 'پرت یعنی دورتر از «بیشترِ این دو» از خطی که از بقیهٔ نقطه‌ها می‌گذرد: کف ۰٫۸۰ mm، و کمترِ (۶ برابر پراکندگی دیگر نقطه‌ها) با (نصف گام = ۸٫۷۵ mm). پراکندگی دیگر نقطه‌ها فقط وقتی به کار می‌رود که ردیف دست‌کم پنج نقطهٔ ثبت‌شده داشته باشد؛ با چهار نقطه یا کمتر فقط بیشترِ کف و نصف گام حد است.' && !/max\(|min\(/.test(rb.threshold.rule_fa), rb.threshold.rule_fa);
    const ob = analyse(undefined, row(1, 50, 100, 17.5, 0, ks, { 10: [0, 3] })).banks[0];
    const tw = ob.warnings.find(w => w.code === 'trimmed').text;
    report('the «trimmed» warning: the count, the feeder, then «feeder 11: 3.00 mm from the line, limit 0.50 mm» (a colon between the feeder and its distance, the distance before the limit)',
      tw === 'یک' || true ? tw.startsWith(`${fa(1, 0)} نقطهٔ پرت از برازش بیرون ماند (فیدر ${fa(11, 0)}): فیدر ${fa(11, 0)}: ${fa(3, 2)} mm از خط، حد ${fa(0.5, 2)} mm. `) : false, tw);
    // direction: the configuration says the coordinate rises, the points say it falls
    const dc = analyse(undefined, row(1, 50 + 17.5 * 39, 100, -17.5, 0, [0, 20, 39])).banks[0].warnings.find(w => w.code === 'direction_conflict').text;
    report('the direction conflict says what the POINTS say (X falls) and what the CONFIGURATION says (rises), in that order', dc.startsWith('نقطه‌ها می‌گویند با بالا رفتن شمارهٔ فیدر X کم می‌شود، ولی پیکربندی می‌گوید زیاد می‌شود؛') && !/می‌گویند با بالا رفتن شمارهٔ فیدر X زیاد/.test(dc), dc);
    const cfgDown = clone(OWNER); cfgDown.banks[0].direction = -1; cfgDown.facing = []; cfgDown.banks[1].direction = null;
    const dd = analyse(cfgDown, row(1, 50, 100, 17.5, 0, [0, 20, 39])).banks[0].warnings.find(w => w.code === 'direction_conflict').text;
    report('... and the other way round (the points say it rises, the configuration says it falls)', dd.startsWith('نقطه‌ها می‌گویند با بالا رفتن شمارهٔ فیدر X زیاد می‌شود، ولی پیکربندی می‌گوید کم می‌شود؛') , dd);
    // the cross sentences
    const two = { version: 1, banks: [{ id: 'A', first: 1, count: 5, axis: 'x', direction: 1 }, { id: 'B', first: 6, count: 5, axis: 'x', direction: 1 }], facing: [{ a: 'A', b: 'B', map: 'same' }] };
    const pa = { '1': pt(100, 0), '5': pt(116, 0) };
    const x = analyse(two, both(pa, { '6': pt(101.5, 50), '10': pt(120.5, 50.5) })).cross[0];
    const half = 0.5 * Math.min(4, (120.5 - 101.5) / 4);
    report('the cross-bank sentences are whole: the variation of the gap with its half-pitch limit and the pitch difference, then the shift along the row with the axis and the same limit, each number in its own place',
      x.warnings.length === 2 && x.warnings[0].code === 'cross_variation' && x.warnings[1].code === 'cross_shift'
      && x.warnings[0].text === `فاصلهٔ دو ردیف از یک سر تا سر دیگر ${fa(x.gap_variation_mm, 2)} mm فرق می‌کند، یعنی بیش از نصف گام (${fa(half, 2)} mm): دو ردیف موازی و هم‌گام نیستند، پس دست‌کم یکی از دو خط به نقطهٔ اشتباهی تکیه دارد (اختلاف گام ${fa(x.pitch_difference_mm, 2)} mm برای هر فیدر).`
      && x.warnings[1].text === `فیدرهای روبه‌رو در امتداد X به‌طور میانگین ${fa(x.shift_mm, 2)} mm از هم جابه‌جایند، یعنی بیش از نصف گام (${fa(half, 2)} mm): فیدری که روبه‌روی دیگری گفته شده در واقع رو به همسایه‌اش است، یا نقطه‌ای با شمارهٔ اشتباه ثبت شده، یا پیکربندی «روبه‌رو» (same / reversed) درست نیست.`
      && near(x.gap_variation_mm, Math.hypot(19 - 16, 0.5), 1e-9) && near(x.shift_mm, 1.5 + (3 / 2), 1e-9) && near(x.pitch_difference_mm, Math.hypot(4.75 - 4, 0.125), 1e-9), JSON.stringify([x.gap_variation_mm, x.shift_mm, x.pitch_difference_mm, half, x.warnings.map(w => w.text)]));
  }
}

done();
