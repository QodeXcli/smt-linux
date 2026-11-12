// Offline test of the page's side of the «two feeders on one spot» rule (H1, 2026-11-12): fbkSpotHeldBy and the number FBK_SPOT_TOL_MM, from the PURE part
// of the FBK block of webui/index.html, run alone in an EMPTY vm context (no document, no window, no fetch, no clock), against the SAME table the server's
// twin is run against: scripts/fixtures/feeder_spot_cases.json (scripts/test_feeder_spot_parity.ps1 runs Get-RunSpotHeldBy, cycle.ps1, against it and holds
// Get-RunSpotTolMm to the table's tolerance_mm and to this page's constant). So the page's refusal of a second press on a feeder's point (fbkTeachGuard) and the
// run check's WARNING feeder_spot_shared (Test-RunPlanAgainst) cannot drift apart without a test failing - the pattern of scripts/fixtures/datum_frame_cases.json.
//
//   node scripts/test_feeder_spot_page.mjs [path/to/index.html]
//
// What it proves, in order:
//   1  the page's number is the table's: FBK_SPOT_TOL_MM equals tolerance_mm, is defined once, and the guard asks the constant (no number written at the call);
//   2  every case of the table gives the table's answer from fbkSpotHeldBy, in the table's order, to 1e-9 mm on the distance; the table holds both answers, the
//      boundary on both sides, every frame verdict, no datum, a record with half a position and a key that is not a plain number;
//   3  the relation is symmetric, and an input that is not a map of records finds nothing and never throws;
//   4  the page's twin asks the ONE frame comparison (fbkSameFrame -> datumSameFrame) and holds no hand comparison of two datum ids.
//
// WARNING Nothing here is a safety function. A green run says the two comparisons give one answer for the cases of the table; it says nothing about where a
// pocket is. The standing residuals are unchanged: a single-channel E-stop that needs a person; no external device monitoring (EDM); no guard interlock; no
// controller- or drive-enforced travel limit (the soft limits live only in the PowerShell host); racking (Y1 against Y2) undetected; the vendor boards
// acknowledge nothing; the effect of 106r on a Z lift is unproven. Not verified here: anything on the machine, and a real browser.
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
const clone = o => (o === undefined ? undefined : JSON.parse(JSON.stringify(o)));

const html = readFileSync(pagePath, 'utf8').replace(/^﻿/, '');
const fixture = JSON.parse(readFileSync(join(here, 'fixtures', 'feeder_spot_cases.json'), 'utf8').replace(/^﻿/, ''));

// ---- the page's text: the DFR block (the one frame comparison) and the FBK PURE region ----
const d0 = html.indexOf('// === DFR BEGIN ===');
const d1 = html.indexOf('// === DFR END ===');
const f0 = html.indexOf('// === FBK PURE BEGIN ===');
const f1 = html.indexOf('// === FBK PURE END ===');
report('the DFR block and the FBK PURE region are found in the page, once each', d0 > 0 && d1 > d0 && f0 > d1 && f1 > f0 && html.indexOf('// === FBK PURE BEGIN ===', f0 + 1) < 0 && html.indexOf('// === DFR BEGIN ===', d0 + 1) < 0);
const dfr = html.slice(d0, d1 + '// === DFR END ==='.length);
const region = html.slice(f0, f1 + '// === FBK PURE END ==='.length);
const strip = t => t.split('\n').map(l => l.replace(/\/\/.*$/, '')).join('\n');
const ctx = vm.createContext({});
let loadErr = null;
try { vm.runInContext(dfr, ctx); vm.runInContext(region, ctx); } catch (e) { loadErr = e; }
report('the two run alone in an EMPTY vm context', loadErr === null, loadErr && String(loadErr.message));
if (loadErr) done();
const held = (taught, cur, x, y, skip, tol) => clone(vm.runInContext('fbkSpotHeldBy', ctx)(taught, cur, x, y, skip, tol));
const PAGE_TOL = vm.runInContext('FBK_SPOT_TOL_MM', ctx);

// ---- 1. the number ----
report('the table is read: version 1, a tolerance of 1 mm', fixture.version === 1 && fixture.tolerance_mm === 1 && Array.isArray(fixture.cases) && fixture.cases.length >= 20, `${fixture.version} ${fixture.tolerance_mm} ${(fixture.cases || []).length}`);
report('FBK_SPOT_TOL_MM is the table\'s tolerance_mm', typeof PAGE_TOL === 'number' && PAGE_TOL === fixture.tolerance_mm, String(PAGE_TOL));
report('... defined once in the page', (html.match(/const FBK_SPOT_TOL_MM = /g) || []).length === 1);
const guardAt = html.indexOf('function fbkTeachGuard(');
const guardText = strip(html.slice(guardAt, html.indexOf('\n}\n', guardAt)));
report('the teach guard asks the constant: it passes FBK_SPOT_TOL_MM to fbkSpotHeldBy and writes no number there', /fbkSpotHeldBy\([^)]*FBK_SPOT_TOL_MM\)/.test(guardText) && !/fbkSpotHeldBy\([^)]*,\s*[0-9.]+\)/.test(guardText));
const nearHome = html.indexOf('const FBK_SPOT_TOL_MM');
const comment = html.slice(Math.max(0, nearHome - 1100), nearHome);
report('the constant\'s comment says where the other copy is, which table holds them equal, and that it is no measurement',
  /ONE NUMBER IN TWO PLACES/.test(comment) && /Get-RunSpotTolMm/.test(comment) && /feeder_spot_cases\.json/.test(comment) && /never a measurement/.test(comment) && /NOT a config key/.test(comment));

// ---- 2. the table ----
const toTaught = obj => { const o = {}; for (const [k, t] of Object.entries(obj)) o[k] = { x: t.x, y: t.y, datum_id: t.datum_id, datum_source: t.datum_source }; return o; };
const bad = [];
let heldCases = 0, notHeld = 0;
for (const c of fixture.cases) {
  const got = held(toTaught(c.taught), { id: c.now_id, source: c.now_source }, c.query.x, c.query.y, c.query.skip, PAGE_TOL);
  const want = c.held_by;
  let ok = got.length === want.length;
  for (let i = 0; ok && i < want.length; i++) if (got[i].feeder !== want[i].feeder || Math.abs(got[i].distance_mm - want[i].distance_mm) > 1e-9) ok = false;
  if (!ok) bad.push(`${c.name} (got ${JSON.stringify(got)})`);
  if (want.length) heldCases++; else notHeld++;
}
report('every case of the table gives the table\'s answer from fbkSpotHeldBy, in its order' + (bad.length ? ': ' + bad.join(' | ') : ''), bad.length === 0);
report(`the table holds both answers (${heldCases} with a neighbour, ${notHeld} with none)`, heldCases >= 8 && notHeld >= 8);
const find = like => fixture.cases.filter(c => c.name.startsWith(like));
report('the boundary is in the table on both sides: exactly on it (along X and along Y), a micron inside, a micron past',
  find('exactly on the tolerance').length >= 2 && find('a micron past').length === 1 && find('a micron inside').length === 1);
report('a record with half a position and a key that is not a plain number are in the table', find('a record with no X').length === 1 && find('a record with no Y').length === 1 && find('a feeder key that is not').length === 1);
// The frame verdicts the table's records take against the datum in force: every one the shared comparison has.
const how = new Set();
for (const c of fixture.cases) for (const t of Object.values(c.taught)) how.add(vm.runInContext('datumFrameVerdict', ctx)(t.datum_id, t.datum_source, c.now_id, c.now_source).how);
report('the table has a record of every frame verdict: ' + [...how].sort().join(', '), ['same_id', 'same_unsigned', 'other_frame_changed', 'other_event', 'other_source', 'no_datum'].every(h => how.has(h)));

// ---- 3. symmetric, and garbage in ----
const sym = { 3: { x: 200, y: 40, datum_id: 'sh-0123456789', datum_source: 'switch_home' }, 5: { x: 200.6, y: 40.3, datum_id: 'sh-0123456789', datum_source: 'switch_home' } };
const ab = held(sym, { id: 'sh-0123456789', source: 'switch_home' }, 200, 40, 3, PAGE_TOL);
const ba = held(sym, { id: 'sh-0123456789', source: 'switch_home' }, 200.6, 40.3, 5, PAGE_TOL);
report('the relation is symmetric: 3 holds 5\'s spot and 5 holds 3\'s, at one distance', ab.length === 1 && ba.length === 1 && ab[0].feeder === 5 && ba[0].feeder === 3 && Math.abs(ab[0].distance_mm - ba[0].distance_mm) < 1e-12);
const cur = { id: 'sh-0123456789', source: 'switch_home' };
report('no map, an array, an empty map and a null record find nothing and never throw',
  held(null, cur, 1, 1, 0, PAGE_TOL).length === 0 && held([], cur, 1, 1, 0, PAGE_TOL).length === 0 && held({}, cur, 1, 1, 0, PAGE_TOL).length === 0 && held({ 3: null }, cur, 1, 1, 0, PAGE_TOL).length === 0 && held({ 3: sym[3] }, null, 200, 40, 0, PAGE_TOL).length === 0);
report('a coordinate that is a text is not a number and is skipped', held({ 3: { x: '200', y: 40, datum_id: 'sh-0123456789', datum_source: 'switch_home' } }, cur, 200, 40, 0, PAGE_TOL).length === 0);
report('the point asked about must be two numbers', held(sym, cur, '200', 40, 0, PAGE_TOL).length === 0 && held(sym, cur, 200, NaN, 0, PAGE_TOL).length === 0);
// A coordinate beyond +-1e6 mm is not a coordinate, and neither is an infinite or NaN one: skipped, as the server's Get-RunSpotComparable skips them (the table holds +-1e6 itself and one past it,
// both signs on X and the positive side on Y; JSON cannot carry an infinity or a NaN, so those are here). The vm's JSON round trip turns them into null, so they are written in the call.
const nonFinite = vm.runInContext('fbkSpotHeldBy', ctx)({
  3: { x: Infinity, y: 40, datum_id: 'sh-0123456789', datum_source: 'switch_home' }, 4: { x: 200, y: NaN, datum_id: 'sh-0123456789', datum_source: 'switch_home' },
  6: { x: -Infinity, y: 40, datum_id: 'sh-0123456789', datum_source: 'switch_home' }, 7: { x: 1e300, y: 40, datum_id: 'sh-0123456789', datum_source: 'switch_home' },
}, cur, 200, 40, 5, PAGE_TOL);
report('an infinite, NaN or absurd (1e300 mm) coordinate is skipped, and the page\'s bound is the rule\'s: FBK_SPOT_COORD_MAX_MM is 1e6, defined once, and equals FDH_TAUGHT_MAX_MM (the bound of «taught»)',
  nonFinite.length === 0 && vm.runInContext('FBK_SPOT_COORD_MAX_MM', ctx) === 1e6 && (html.match(/const FBK_SPOT_COORD_MAX_MM = /g) || []).length === 1
  && /const FDH_TAUGHT_MAX_MM = 1e6;/.test(html));
// The second sort key (the lower number first at one distance) cannot be pinned on this side: a JavaScript object enumerates integer-like keys in ascending order whatever the sort does, so a map entered
// 9, 4, 7 reaches the sort as 4, 7, 9 either way. The server's twin is tested with an ordered map that DOES hand the sort the higher number first (scripts/test_feeder_spot_parity.ps1); here the table's tie
// case and the comparator's text are what is pinned.
report('the sort says «nearest first, then by number» in its comparator (the one thing this side can show for the tie)', /\(a\.distance_mm - b\.distance_mm\) \|\| \(a\.feeder - b\.feeder\)/.test(region));

// ---- 4. one comparison ----
const fnAt = region.indexOf('function fbkSpotHeldBy(');
const fnText = strip(region.slice(fnAt, region.indexOf('\n}\n', fnAt)));
report('the twin asks the one frame comparison (fbkSameFrame) and holds no hand comparison of two datum ids and no copy of the stable-id prefix test', /fbkSameFrame\(/.test(fnText) && !/datum_id\s*===\s*[A-Za-z_]/.test(fnText) && !/startsWith\(/.test(fnText) && !/'sh-'/.test(fnText));
const sameFrameAt = region.indexOf('function fbkSameFrame(');
const sameFrameText = strip(region.slice(sameFrameAt, region.indexOf('\n}\n', sameFrameAt)));
report('... and fbkSameFrame is datumSameFrame (the DFR block) and nothing else', sameFrameAt > 0 && /datumSameFrame\(/.test(sameFrameText) && !/startsWith\(/.test(sameFrameText));

done();
