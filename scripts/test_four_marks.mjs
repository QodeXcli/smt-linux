// Offline test of the four-mark fit (docs/FOUR-MARKS-DESIGN.md, sections 1, 2 and 7): the pure function fourMarkFit in the page's one
// inline script. It moves nothing, opens no socket and writes nothing. The function is cut out of the page's source and run in a fresh
// node vm context that holds only the language's own objects, so any read of a page global would throw here, and no test is run
// against the page's DOM or its other functions.
//
//   node scripts/test_four_marks.mjs [path/to/index.html]
//
// What it proves, in order:
//   1  the page's inline script still parses; fourMarkFit is defined once, between rigidFrom and readFiducials, and its text names
//      no DOM, network, timer, storage, console or eval;
//   2  it runs in an empty context, writes no global, and changes neither its options nor its inputs;
//   3  four noiseless marks recover a known rotation (0.37 deg), scale (1.0003) and shift, with the affine equal to scale R; the
//      centroid shift is the record's dx and dy;
//   4  zero, one or two marks, collinear marks (four on a line, three on a line, three almost on a line), coincident marks, non-finite
//      inputs, a length mismatch and a non-array are refused with their reason and no fit;
//   5  one mark moved by 100 um is refused by the residual gate G1: the moved mark carries the largest residual. On the L/R the
//      residual is 40.4 um, only just over the 40 um refuse limit; a L/R mark is best caught by the pair gate G3 (test 9);
//   6  a 1000 ppm scale error is refused by G2 in ppm mode while the residual stays at zero: the similarity fit absorbs the scale, so only
//      G2 sees it; in the default report mode G2 is shown and not gated;
//   7  a skewed board (1 mrad of shear) is flagged by the affine skew gate G5 and passes: the affine gates warn and never refuse (D5);
//   8  noise of 5 um per mark passes with the ppm-mode defaults in 400 seeded trials, and the scatter of scale and rotation agrees with the
//      design's noise table (99 ppm and 0.099 mrad for a 60 x 40 board); the refusals there are G2 (3 sigma) and G14 (about 0.1 %),
//      and a board 330 ppm larger is refused by G2 in most trials;
//   9  a mark pair whose file distance differs from its measured distance is flagged by G3: 30 um warns, 100 um refuses;
//  10  a mirrored board is refused with G6 among the refusals, a 180 deg turn is accepted, a 20 x 10 mm board is refused by G8 and a 20 x 20 mm board is not;
//  11  the options: overrides take effect; a non-finite option keeps its default; scaleMode 'report' (the default), 'ppm' and 'budget'
//      behave as the design says; the defaults are the design's placeholders; and every named threshold is listed in the design doc's section 7.
//  12  the placement gates: a 60 um tangential misread is refused by G13 (one mark left out), a 2 mrad shear by G14 (skew and axis
//      ratio), the axis term of G14 counts (an 800 ppm stretch reads 14.428 um), G13 and G14 refuse in every scale mode, a 1 mrad shear is inside the budget, a 20 um misread is the floor (D16); a collapsed read refuses; the anchors and
//      the sign of the rotation agree with rigidFrom; G15, the corner difference with the mean scale taken out (D19 b), equals the true corner error
//      on noiseless reads, does not see a scale, refuses a 2 mrad shear in every scale mode, and refuses a collapsed read and a mirror.
//
// WARNING Nothing here is a safety function, and neither is the fit: it decides whether one read of the marks is believed, nothing more.
// The standing residuals are unchanged: a single-channel E-stop that needs a person; no external device monitoring (EDM); no guard
// interlock; no controller-side travel limit; Y1 against Y2 racking undetected (it can look like board skew, G5). Not verified here: a real
// top camera, its scale or its noise; the owner's board file; a real board; any threshold, since every default is a placeholder (design
// section 7). A green run says the arithmetic and the gates do what the design says; it says nothing about the machine.
import { readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawnSync } from 'node:child_process';
import vm from 'node:vm';

const here = dirname(fileURLToPath(import.meta.url));
const pagePath = resolve(process.argv[2] || join(here, '..', 'webui', 'index.html'));
const designPath = resolve(join(here, '..', 'docs', 'FOUR-MARKS-DESIGN.md'));

let failures = 0;
function report(name, ok, detail) {
  if (ok) console.log(`PASS ${name}`);
  else { console.log(`FAIL ${name}` + (detail ? ` (${detail})` : '')); failures++; }
}
function done() {
  console.log(`failures: ${failures}`);
  process.exit(failures ? 1 : 0);
}
const near = (a, b, tol) => typeof a === 'number' && Number.isFinite(a) && Math.abs(a - b) <= tol;

// ============================== 1. the page: one script, one definition ==============================
const html = readFileSync(pagePath, 'utf8').replace(/^﻿/, '');
const designDoc = readFileSync(designPath, 'utf8');
const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
report('the page has exactly one inline script', scripts.length === 1, String(scripts.length));
if (scripts.length !== 1) done();
const code = scripts[0][2];
const syntax = spawnSync(process.execPath, ['--check', '-'], { input: code, encoding: 'utf8' });
report('node --check on the whole inline script', syntax.status === 0, (syntax.stderr || '').trim().split('\n').slice(0, 3).join(' | '));
if (syntax.status !== 0) done();

// The function's text, cut out by brace matching. Comments and quoted strings are skipped, so their braces do not count.
function extractFunction(src, name) {
  const start = src.indexOf(`function ${name}(`);
  if (start < 0) return null;
  let depth = 0;
  for (let i = src.indexOf('{', start); i < src.length; i++) {
    const ch = src[i];
    if (ch === '/' && src[i + 1] === '/') { i = src.indexOf('\n', i); continue; }
    if (ch === '/' && src[i + 1] === '*') { i = src.indexOf('*/', i) + 1; continue; }
    if (ch === "'" || ch === '"' || ch === '`') {
      i++;
      while (i < src.length && src[i] !== ch) { if (src[i] === '\\') i++; i++; }
      continue;
    }
    if (ch === '{') depth++;
    else if (ch === '}' && --depth === 0) return src.slice(start, i + 1);
  }
  return null;
}
const fnSrc = extractFunction(code, 'fourMarkFit');
const fnStart = code.indexOf('function fourMarkFit(');
report('fourMarkFit is defined once', fnSrc !== null && code.indexOf('function fourMarkFit(', fnStart + 1) < 0);
const rigidAt = code.indexOf('function rigidFrom(');
const readAt = code.indexOf('async function readFiducials(');
report('it sits between rigidFrom and readFiducials, beside the other fiducial functions', rigidAt > 0 && fnStart > rigidAt && fnStart < readAt);
report('its text is cut out whole and is more than a stub', fnSrc !== null && fnSrc.length > 2000 && fnSrc.endsWith('}'), fnSrc ? String(fnSrc.length) : 'none');
const banned = /\b(document|window|globalThis|fetch|XMLHttpRequest|WebSocket|setTimeout|setInterval|requestAnimationFrame|localStorage|sessionStorage|indexedDB|console|eval|Function|async|await)\b/;
report('its text names no DOM, network, timer, storage, console, eval or async', fnSrc !== null && !banned.test(fnSrc), fnSrc && (fnSrc.match(banned) || [])[0]);
report('the page declares no top-level FID4 constant that the function could read', !/^(const|let|var)\s+FID4/m.test(code));

// ============================== 2. an empty context: no global read, written or kept ==============================
const ctx = vm.createContext({});
const fit = vm.runInContext('(' + fnSrc + ')', ctx);
const globalNames = () => vm.runInContext('Object.getOwnPropertyNames(globalThis).sort()', ctx);
const globalsBefore = JSON.stringify(globalNames());
let throws = 0, mutations = 0;
// Every call goes through run(): a throw (for example a ReferenceError from a read of a page global) is counted, and any change to the
// options or the inputs is counted.
function run(fp, mp, opt) {
  const before = JSON.stringify([fp, mp, opt === undefined ? null : opt]);
  let r;
  try { r = fit(fp, mp, opt); } catch (e) { throws++; return { ok: false, threw: String(e) }; }
  if (JSON.stringify([fp, mp, opt === undefined ? null : opt]) !== before) mutations++;
  return r;
}
// A gate missing from the fit reads as 'missing', so a removed row fails its own check by name and does not stop the suite.
const gateOf = (r, id) => (r.gates || []).find(g => g.id === id) || { id, level: 'missing', value: null, limit: null };

// The board: a 60 x 40 mm panel with the four marks at the midpoints of its sides, L, R, B and T, in board mm.
const N4 = [{ x: 0, y: 20 }, { x: 60, y: 20 }, { x: 30, y: 0 }, { x: 30, y: 40 }];
// A rotation of thDeg (counter-clockwise), a scale s and a shift t, with per-mark errors in um added on top.
function place(N, thDeg, s, t, errUm) {
  const th = thDeg * Math.PI / 180, c = Math.cos(th), sn = Math.sin(th);
  return N.map((p, i) => {
    const e = (errUm && errUm[i]) || [0, 0];
    return { x: s * (c * p.x - sn * p.y) + t.x + e[0] / 1000, y: s * (sn * p.x + c * p.y) + t.y + e[1] / 1000 };
  });
}
const TH = 0.37, S = 1.0003, T = { x: 567.25, y: 132.5 };
const ZERO = { x: 0, y: 0 };

// ============================== 3. recovery from four noiseless marks, and from three ==============================
const P4 = place(N4, TH, S, T);
const r4 = run(N4, P4);
report('four noiseless marks: rotation recovered to 1e-9 deg (0.37)', near(r4.theta_deg, TH, 1e-9), String(r4.theta_deg));
report('four noiseless marks: scale recovered to 1e-12 (1.0003)', near(r4.scale, S, 1e-12), String(r4.scale));
report('four noiseless marks: shift recovered to 1e-9 mm', near(r4.tx, T.x, 1e-9) && near(r4.ty, T.y, 1e-9), `${r4.tx} ${r4.ty}`);
report('four noiseless marks: every residual below 1e-6 um', r4.max_residual_um < 1e-6, String(r4.max_residual_um));
const sR = [S * Math.cos(TH * Math.PI / 180), -S * Math.sin(TH * Math.PI / 180), S * Math.sin(TH * Math.PI / 180), S * Math.cos(TH * Math.PI / 180)];
report('four noiseless marks: the affine is scale R (a, b, c, d) with skew 0',
  near(r4.affine.a, sR[0], 1e-12) && near(r4.affine.b, sR[1], 1e-12) && near(r4.affine.c, sR[2], 1e-12) && near(r4.affine.d, sR[3], 1e-12)
  && near(r4.affine.skew_mrad, 0, 1e-9), JSON.stringify(r4.affine));
const meanOf = pts => ({ x: pts.reduce((s, p) => s + p.x, 0) / pts.length, y: pts.reduce((s, p) => s + p.y, 0) / pts.length });
const mN = meanOf(N4), mP = meanOf(P4);
report('the centroid shift is the record\'s dx, dy (mu_P - mu_N)', near(r4.dx, mP.x - mN.x, 1e-9) && near(r4.dy, mP.y - mN.y, 1e-9), `${r4.dx} ${r4.dy}`);
report('four noiseless marks: the raw pair errors are the scale share (18 um on the 60 mm pair), so G3 is ok',
  gateOf(r4, 'G3').level === 'ok' && near(gateOf(r4, 'G3').value, 18, 1e-6), JSON.stringify(gateOf(r4, 'G3')));
// 1.0003 is exactly the G2 refuse line of 300 ppm, so its level is not pinned here: G2 levels are checked at 200 and 400 ppm in test 6.
const g2at = gateOf(r4, 'G2');
report('the scale 1.0003 gives G2 the value 300 ppm (the level on the line is not asserted)', near(g2at.value, 300, 1e-6), `${g2at.value} ppm, ${g2at.level}`);
report('the design defaults show as the gate limits in a clean run (G1 15, G2 100 in ppm mode, G3 20, G4 600, G5 0.6, G8 10, COLL 0.01, G6 0, G13 20, G14 20); the default scale mode is report, so G2 has no limit',
  gateOf(r4, 'G1').limit === 15 && gateOf(run(N4, P4, { scaleMode: 'ppm' }), 'G2').limit === 100 && gateOf(r4, 'G2').level === 'report'
  && gateOf(r4, 'G2').limit === null && gateOf(r4, 'G3').limit === 20 && gateOf(r4, 'G4').limit === 600
  && gateOf(r4, 'G5').limit === 0.6 && gateOf(r4, 'G8').limit === 10 && gateOf(r4, 'COLL').limit === 0.01 && gateOf(r4, 'G6').limit === 0
  && gateOf(r4, 'G13').limit === 20 && gateOf(r4, 'G14').limit === 20);
report('the fit lists exactly G7 and G9 to G12 as not checked', JSON.stringify(r4.not_checked) === JSON.stringify(['G7', 'G9', 'G10', 'G11', 'G12']),
  JSON.stringify(r4.not_checked));

const N3 = N4.slice(0, 3);
const r3 = run(N3, place(N3, TH, S, T));
report('three noiseless marks recover the same rotation, scale and shift', near(r3.theta_deg, TH, 1e-9) && near(r3.scale, S, 1e-12)
  && near(r3.tx, T.x, 1e-9) && near(r3.ty, T.y, 1e-9), JSON.stringify([r3.theta_deg, r3.scale, r3.tx, r3.ty]));
report('three marks: the affine is exact (no check, as the design says) and its skew is 0', r3.ok === true && near(r3.affine.skew_mrad, 0, 1e-9));

// The page's two-mark rigid fit (rigidFrom) and the four-mark fit turn the same noiseless rotation the same way, and the anchors the fit
// returns (design section 3.3) reproduce the applied map, P = R (N - n) + p.
const rigidSrc = extractFunction(code, 'rigidFrom');
const rigidFrom = vm.runInContext('(' + rigidSrc + ')', ctx);
const rig = rigidFrom(N4[0], N4[1], P4[0], P4[1]);
report('rigidFrom and fourMarkFit agree on the sign of a CCW 0.37 deg rotation (same marks, same convention)',
  rigidSrc !== null && near(rig.theta_deg, r4.theta_deg, 1e-9), `${rig.theta_deg} ${r4.theta_deg}`);
const Prot = place(N4, TH, 1, T);
const rotFit = run(N4, Prot);
const applied = N4.map(q => ({ x: rotFit.px + rotFit.cos * (q.x - rotFit.nx) - rotFit.sin * (q.y - rotFit.ny),
  y: rotFit.py + rotFit.sin * (q.x - rotFit.nx) + rotFit.cos * (q.y - rotFit.ny) }));
report('the anchors (nx, ny, px, py, cos, sin) reproduce the measured marks for a noiseless rotation and shift',
  applied.every((p, i) => near(p.x, Prot[i].x, 1e-9) && near(p.y, Prot[i].y, 1e-9)), JSON.stringify(applied));

// ============================== 4. refusals, each with its reason and no fit ==============================
const expectRefused = (label, r, reason) => {
  const good = r.ok === false && r.reason === reason && r.theta_deg === null && r.affine === null && Array.isArray(r.gates);
  report(label, good, `${r.ok} ${r.reason}`);
};
expectRefused('zero marks refused (too_few_marks)', run([], []), 'too_few_marks');
expectRefused('one mark refused (too_few_marks)', run([N4[0]], [P4[0]]), 'too_few_marks');
expectRefused('two marks refused (too_few_marks); the old two-mark read is not this fit', run(N4.slice(0, 2), P4.slice(0, 2)), 'too_few_marks');
const line4 = [{ x: 0, y: 0 }, { x: 20, y: 0 }, { x: 40, y: 0 }, { x: 60, y: 0 }];
expectRefused('four marks on a line refused (collinear)', run(line4, place(line4, TH, 1, ZERO)), 'collinear');
const line3 = [{ x: 0, y: 0 }, { x: 30, y: 0 }, { x: 60, y: 0 }];
expectRefused('three marks on a line refused (collinear)', run(line3, place(line3, TH, 1, ZERO)), 'collinear');
const nearLine = [{ x: 0, y: 0 }, { x: 30, y: 0.05 }, { x: 60, y: 0 }];
const rNear = run(nearLine, place(nearLine, 0, 1, ZERO));
// Hand value: the scatter has n_xx = 1800 and n_yy = 1/600 (two thirds of 0.05^2), no cross term, so 4 det / tr^2 = 12 / (1800 + 1/600)^2.
const collHand = 12 / ((1800 + 1 / 600) ** 2);
report('three marks 50 um off a 60 mm line refused (collinear), with the fraction at its hand value (3.70e-6)',
  rNear.reason === 'collinear' && near(gateOf(rNear, 'COLL').value, collHand, 1e-12), `${rNear.reason} ${gateOf(rNear, 'COLL').value} vs ${collHand}`);
report('the COLL gate is at refuse for the set 50 um off a line', gateOf(rNear, 'COLL').level === 'refuse', gateOf(rNear, 'COLL').level);
expectRefused('coincident marks refused (collinear)', run([{ x: 5, y: 5 }, { x: 5, y: 5 }, { x: 5, y: 5 }], [{ x: 1, y: 1 }, { x: 1, y: 1 }, { x: 1, y: 1 }]), 'collinear');
const nanMeas = P4.slice(); nanMeas[2] = { x: NaN, y: 0 };
expectRefused('a NaN measured mark refused (non_finite)', run(N4, nanMeas), 'non_finite');
const infFile = N4.slice(); infFile[1] = { x: Infinity, y: 20 };
expectRefused('an infinite file mark refused (non_finite)', run(infFile, P4), 'non_finite');
expectRefused('four file marks against three measured refused (length_mismatch)', run(N4, P4.slice(0, 3)), 'length_mismatch');
expectRefused('a measured set that is not an array refused (bad_input)', run(N4, null), 'bad_input');
expectRefused('a mark that is not a point refused (bad_input)', run(N4, [P4[0], P4[1], 7, P4[3]]), 'bad_input');
expectRefused('a file set that is an array-like object, not an array, refused (bad_input)', run({ length: 4, 0: N4[0], 1: N4[1], 2: N4[2], 3: N4[3] }, P4), 'bad_input');
expectRefused('a read that overflows to a non-finite result is refused as non_finite_result, with its gates listed', run(N4, N4.map(p => ({ x: p.x * 1e306, y: p.y * 1e306 }))), 'non_finite_result');

// ============================== 5. one mark moved 100 um: the residual gate ==============================
const rL = run(N4, place(N4, 0, 1, ZERO, [[100, 0], [0, 0], [0, 0], [0, 0]]));
const resL = rL.residual_um;
report('one mark (L) moved 100 um: the residual gate G1 refuses', gateOf(rL, 'G1').level === 'refuse' && rL.ok === false && rL.reason === 'G1',
  `${gateOf(rL, 'G1').level} ${rL.reason}`);
report('... the moved mark carries the largest residual, and it is 40.4 um on the L/R (just over the 40 um limit)',
  resL.indexOf(Math.max(...resL)) === 0 && near(rL.max_residual_um, 40.4, 0.1), `${resL.map(v => v.toFixed(2))} max ${rL.max_residual_um}`);
const rB = run(N4, place(N4, 0, 1, ZERO, [[0, 0], [0, 0], [100, 0], [0, 0]]));
report('one mark (B) moved 100 um: G1 refuses with a clear margin (about 60 um)', gateOf(rB, 'G1').level === 'refuse' && rB.residual_um.indexOf(Math.max(...rB.residual_um)) === 2
  && near(rB.max_residual_um, 59.6, 0.5), `${rB.max_residual_um}`);
report('... and the pair gate G3 refuses the same 100 um, the L/R case by its distance (100 um)',
  gateOf(rL, 'G3').level === 'refuse' && near(gateOf(rL, 'G3').value, 100, 0.01), JSON.stringify(gateOf(rL, 'G3')));

// ============================== 6. a 1000 ppm scale error: G2 alone sees it ==============================
const rS = run(N4, place(N4, 0, 1.001, ZERO), { scaleMode: 'ppm' });
report('a 1000 ppm scale error: the fitted scale is 1.001', near(rS.scale, 1.001, 1e-12), String(rS.scale));
report('... G2 refuses it at 1000 ppm, and the reason is G2', gateOf(rS, 'G2').level === 'refuse' && near(gateOf(rS, 'G2').value, 1000, 1e-6) && rS.reason === 'G2',
  JSON.stringify(gateOf(rS, 'G2')));
report('... while the residual stays at zero (the similarity fit absorbs the scale)', rS.max_residual_um < 1e-6, String(rS.max_residual_um));
// G2 levels away from the line: 200 ppm warns and the read is still accepted; 400 ppm refuses, and the reason is G2.
const rW2 = run(N4, place(N4, 0, 1.0002, ZERO), { scaleMode: 'ppm' });
report('a 200 ppm scale is G2 warn, and the read is still accepted', gateOf(rW2, 'G2').level === 'warn' && near(gateOf(rW2, 'G2').value, 200, 1e-6)
  && rW2.ok === true && rW2.warned.includes('G2'), `${gateOf(rW2, 'G2').level} ${rW2.ok}`);
const rR4 = run(N4, place(N4, 0, 1.0004, ZERO), { scaleMode: 'ppm' });
report('a 400 ppm scale is G2 refuse, and the reason is G2', gateOf(rR4, 'G2').level === 'refuse' && rR4.reason === 'G2', `${gateOf(rR4, 'G2').level} ${rR4.reason}`);
const rSDef = run(N4, place(N4, 0, 1.001, ZERO));
report('the default report mode shows the 1000 ppm scale as G2 report, not refused by G2 (the pair gate G3 refuses the read instead)',
  gateOf(rSDef, 'G2').level === 'report' && near(gateOf(rSDef, 'G2').value, 1000, 1e-6) && !rSDef.refused.includes('G2') && rSDef.reason === 'G3',
  `${gateOf(rSDef, 'G2').level} ${rSDef.reason}`);

// ============================== 7. skew, axis ratio, and the placement gates G13 and G14 ==============================
const skewed = N4.map(p => ({ x: p.x + 0.001 * p.y, y: p.y }));   // x' = x + 0.001 y: 1 mrad of shear
const rK = run(N4, skewed);
report('a 1 mrad skew: G5 flags it (warn, value about 1.0 mrad)', gateOf(rK, 'G5').level === 'warn' && near(gateOf(rK, 'G5').value, 1.0, 0.001),
  JSON.stringify(gateOf(rK, 'G5')));
report('... the axis ratio G4 does not (the shear keeps the axis lengths)', gateOf(rK, 'G4').level === 'ok', JSON.stringify(gateOf(rK, 'G4')));
report('... G14 puts the rigid fit\'s error at 18 um, (skew + axis) x r / 2 with r = 36.06 mm: inside the 20 um budget, so accepted',
  rK.ok === true && rK.warned.includes('G5') && near(gateOf(rK, 'G14').value, 18.03, 0.05), `${rK.ok} ${gateOf(rK, 'G14').value}`);
const rKb = run(N4, skewed, { budgetUm: 1000 });
report('... with the placement budget relaxed to 1000 um the affine gates only warn: G5 warns and nothing is refused (D5)',
  rKb.ok === true && rKb.warned.includes('G5') && rKb.refused.length === 0, `${rKb.ok} ${rKb.refused}`);
const skew2 = N4.map(p => ({ x: p.x + 0.002 * p.y, y: p.y }));
const rK2 = run(N4, skew2);
report('a 2 mrad skew is refused by G14 (36 um at the corners): the budget refuses it, not the affine warning',
  gateOf(rK2, 'G14').level === 'refuse' && rK2.refused.includes('G14') && rK2.ok === false && near(gateOf(rK2, 'G14').value, 36.09, 0.05),
  `${gateOf(rK2, 'G14').value} ${rK2.refused}`);
const stretched = N4.map(p => ({ x: p.x * (1 + 4e-4), y: p.y * (1 - 4e-4) }));   // diag(1 + e, 1 - e), e = 4e-4
const rA = run(N4, stretched);
report('an axis stretch of 4e-4 (diag 1 + e, 1 - e): G4 reads 800.32 ppm and warns; G4 is not refused',
  gateOf(rA, 'G4').level === 'warn' && near(gateOf(rA, 'G4').value, 800.32, 0.01) && !rA.refused.includes('G4'), JSON.stringify(gateOf(rA, 'G4')));
const rDeg = run(N4, N4.map(p => ({ x: 0, y: p.y })));   // every measured x equal: the marks collapse onto one line
report('marks collapsed on one measured line (all x equal): G4, G5 and G14 refuse, because the affine is undefined',
  ['G4', 'G5', 'G14'].every(id => gateOf(rDeg, id).level === 'refuse') && rDeg.ok === false, `${gateOf(rDeg, 'G4').level} ${gateOf(rDeg, 'G5').level}`);

// The placement gates. A 60 um tangential misread of the L/R mark: the fit spreads it, so the affine skew (G14) reads 18 um and
// passes, and the leave-one-out gate G13 sees the misread itself. A 20 um misread of the B/T mark passes every default gate:
// that is the floor (design D16).
const rTan = run(N4, place(N4, 0, 1, ZERO, [[0, 60], [0, 0], [0, 0], [0, 0]]));
report('a 60 um tangential misread of the L/R mark is refused by G13 at 38.4 um, and G14 alone would not refuse it',
  gateOf(rTan, 'G13').level === 'refuse' && near(gateOf(rTan, 'G13').value, 38.36, 0.05) && rTan.refused.includes('G13')
  && rTan.ok === false && gateOf(rTan, 'G14').level !== 'refuse', `${gateOf(rTan, 'G13').value} ${gateOf(rTan, 'G14').value}`);
const tanFix = () => place(N4, 0, 1, ZERO, [[0, 60], [0, 0], [0, 0], [0, 0]]);
const rTanRep = run(N4, tanFix(), { scaleMode: 'report' }), rTanBud = run(N4, tanFix(), { scaleMode: 'budget', rMaxMm: 36 }),
  rTanPpm = run(N4, tanFix(), { scaleMode: 'ppm' });
report('G13 refuses the 60 um misread in every scale mode (report, budget and ppm), not only the default',
  [rTanRep, rTanBud, rTanPpm].every(r => gateOf(r, 'G13').level === 'refuse' && r.refused.includes('G13')),
  [rTanRep, rTanBud, rTanPpm].map(r => gateOf(r, 'G13').level).join(' '));
report('G14 refuses the 2 mrad shear in every scale mode (report, budget and ppm), not only the default',
  ['report', 'budget', 'ppm'].every(m => gateOf(run(N4, skew2, { scaleMode: m }), 'G14').level === 'refuse'),
  ['report', 'budget', 'ppm'].map(m => gateOf(run(N4, skew2, { scaleMode: m }), 'G14').level).join(' '));
// The axis term of G14 (design section 2): an axis stretch of 4e-4 in x and -4e-4 in y is an axis ratio of 800.32 ppm. Hand value:
// 0.80032 x (36.0555 / 2) = 14.428 um, the same as the independent least-squares check.
const axisFix = N4.map(p => ({ x: p.x * (1 + 4e-4), y: p.y * (1 - 4e-4) }));
const rAx = run(N4, axisFix);
report('G14 counts the axis ratio: an 800 ppm axis stretch reads 14.428 um (hand value 0.80032 x 36.0555 / 2), and G4 warns on it',
  near(gateOf(rAx, 'G14').value, 14.428, 0.01) && gateOf(rAx, 'G4').level === 'warn', `${gateOf(rAx, 'G14').value} ${gateOf(rAx, 'G4').level}`);
const rTanC = run(N4, place(N4, 0, 1, ZERO, [[0, 60], [0, 0], [0, 0], [0, 0]]), { checkPts: [{ x: 30, y: 20 }] });
report('checkPts is honoured: at the centroid alone the same misread reads 15 um, not the corners\' 38 um',
  near(gateOf(rTanC, 'G13').value, 15, 0.01), String(gateOf(rTanC, 'G13').value));
const rFloor = run(N4, place(N4, 0, 1, ZERO, [[0, 0], [0, 0], [20, 0], [0, 0]]));
report('the floor (D16): a 20 um misread of the B/T mark B passes every default gate (G13 reads 9.3 um)',
  rFloor.ok === true && rFloor.warned.length === 0 && near(gateOf(rFloor, 'G13').value, 9.30, 0.05), `${rFloor.ok} ${rFloor.warned} ${gateOf(rFloor, 'G13').value}`);

// G15, the corner difference between the applied rigid map and the affine map with its scale taken out (design D19 b). On a noiseless
// read it is the true corner error of the applied correction, so the test takes the error from the known truth, not from the fit.
// The truth is a rotation of the board's affine map A q + t, A = [[1 + ax, sh], [0, 1 - ax]]; the corners are the box of N4.
const BOX = [{ x: 0, y: 0 }, { x: 60, y: 0 }, { x: 60, y: 40 }, { x: 0, y: 40 }];
const truthAff = (thDeg, sh, ax, t) => {
  const c = Math.cos(thDeg * Math.PI / 180), s = Math.sin(thDeg * Math.PI / 180);
  return q => { const x = (1 + ax) * q.x + sh * q.y, y = (1 - ax) * q.y; return { x: c * x - s * y + t.x, y: s * x + c * y + t.y }; };
};
const placeAff = (N, T2) => N.map(q => T2(q));
// G15 takes the mean scale sqrt(det A) = sqrt(1 - ax^2) out of the affine, so the truth it is compared with has the same scale taken out,
// about the truth's image of the file centroid: T'(q) = T(c) + (T(q) - T(c)) / sqrt(det A). The truth is affine, so this is exact.
const scaledOutTruth = (T2, detA, cen) => q => {
  const c0 = T2(cen), v = T2(q), k = 1 / Math.sqrt(detA);
  return { x: c0.x + k * (v.x - c0.x), y: c0.y + k * (v.y - c0.y) };
};
const trueCornerUm = (r, T2) => Math.max(...BOX.map(q => {
  const u = { x: r.px + r.cos * (q.x - r.nx) - r.sin * (q.y - r.ny), y: r.py + r.sin * (q.x - r.nx) + r.cos * (q.y - r.ny) };
  const v = T2(q);
  return 1000 * Math.hypot(u.x - v.x, u.y - v.y);
}));
const affCases = [[0.37, 1e-3, 0, T], [0.5, 0.53e-3, 4.8e-4, T], [-0.7, -2e-3, 8e-4, T]];
for (const [thDeg, sh, ax, t] of affCases) {
  const rA2 = run(N4, placeAff(N4, truthAff(thDeg, sh, ax, t)));
  const scaledOut = scaledOutTruth(truthAff(thDeg, sh, ax, t), 1 - ax * ax, { x: 30, y: 20 });
  const want = trueCornerUm(rA2, scaledOut);
  report(`G15 equals the true corner error, with the mean scale taken out, on a noiseless read (rotation ${thDeg} deg, shear ${sh * 1e3} mrad, axis ${ax * 1e6} ppm)`,
    Math.abs(gateOf(rA2, 'G15').value - want) < 1e-6, `${gateOf(rA2, 'G15').value} vs ${want}`);
}
report('G15 reads 16.643 um for 1 mrad of shear, the true corner error of the rigid fit (G14 reads 18.03 for the same read)',
  near(gateOf(rK, 'G15').value, 16.643, 0.01) && near(gateOf(rK, 'G14').value, 18.03, 0.01), `${gateOf(rK, 'G15').value} ${gateOf(rK, 'G14').value}`);
const rS8 = run(N4, place(N4, 0, 1.0008, ZERO));
report('G15 does not see the scale: an 800 ppm scale reads 0 um in G15 (G2 shows it in report mode)',
  gateOf(rS8, 'G15').value < 1e-6 && gateOf(rS8, 'G2').level === 'report', `${gateOf(rS8, 'G15').value} ${gateOf(rS8, 'G2').level}`);
report('G15 refuses a 2 mrad shear in every scale mode (report, budget and ppm)',
  ['report', 'budget', 'ppm'].every(m => gateOf(run(N4, skew2, { scaleMode: m }), 'G15').level === 'refuse'),
  ['report', 'budget', 'ppm'].map(m => gateOf(run(N4, skew2, { scaleMode: m }), 'G15').level).join(' '));
report('G15 reads the 800 ppm axis stretch at 14.423 um, and is refused (undefined) on a collapsed read',
  near(gateOf(rAx, 'G15').value, 14.423, 0.01) && gateOf(rDeg, 'G15').level === 'refuse',
  `${gateOf(rAx, 'G15').value} ${gateOf(rDeg, 'G15').level}`);

// ============================== 8. noise of 5 um per mark: the defaults, in 400 seeded trials ==============================
function rng(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6D2B79F5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}
function gauss(r) {
  let u = 0;
  while (u === 0) u = r();
  return Math.sqrt(-2 * Math.log(u)) * Math.cos(2 * Math.PI * r());
}
const TRIALS = 400, SIGMA_UM = 5;
// One set of trials: each mark is read with its own 5 um error per axis, on a board whose true scale is scaleTrue. Returns the counts.
// Ppm mode, the mode that gates the scale (D4 a): the design's noise table and refusal rates are for this mode.
function noiseSet(seed, scaleTrue) {
  const rand = rng(seed);
  const out = { passes: 0, warnTrials: 0, refusedTrials: 0, refusedBy: {}, warnedBy: {}, scaleP: [], rotM: [], foreign: 0 };
  for (let t = 0; t < TRIALS; t++) {
    const errs = N4.map(() => [SIGMA_UM * gauss(rand), SIGMA_UM * gauss(rand)]);
    const r = run(N4, place(N4, TH, scaleTrue, T, errs), { scaleMode: 'ppm' });
    if (r.ok) out.passes++; else out.refusedTrials++;
    if (r.warned && r.warned.length) out.warnTrials++;
    for (const id of r.warned || []) out.warnedBy[id] = (out.warnedBy[id] || 0) + 1;
    for (const id of r.refused || []) { out.refusedBy[id] = (out.refusedBy[id] || 0) + 1; if (id !== 'G2') out.foreign++; }
    out.scaleP.push((r.scale - scaleTrue) * 1e6);
    out.rotM.push((r.theta_deg - TH) * Math.PI / 180 * 1000);
  }
  return out;
}
const sd = a => { const m = a.reduce((s, v) => s + v, 0) / a.length; return Math.sqrt(a.reduce((s, v) => s + (v - m) ** 2, 0) / (a.length - 1)); };
const clean = noiseSet(20261026, 1);
const sdScale = sd(clean.scaleP), sdRot = sd(clean.rotM);
console.log(`      noise ${SIGMA_UM} um per mark, ${TRIALS} trials: pass ${clean.passes}, warned ${clean.warnTrials} (by gate ${JSON.stringify(clean.warnedBy)}), `
  + `refused by ${JSON.stringify(clean.refusedBy)}; sd of scale ${sdScale.toFixed(1)} ppm (design 99), sd of rotation ${sdRot.toFixed(4)} mrad (design 0.099)`);
report('noise of 5 um per mark passes with the defaults (at least 99 % of trials; the design expects about 99.7 %)', clean.passes >= TRIALS * 0.99,
  `${clean.passes}/${TRIALS}`);
report('in the clean set the refusals other than G2 come to at most 1 % of trials (G14 is the placement term, about 0.1 %)',
  clean.foreign <= TRIALS * 0.01, JSON.stringify(clean.refusedBy));
// The same noise on a board 330 ppm larger than taught: the scale gate G2 is the one that should refuse, and it refuses most trials.
const biased = noiseSet(20261027, 1.00033);
console.log(`      noise ${SIGMA_UM} um, true scale 330 ppm: refused in ${biased.refusedTrials} of ${TRIALS} trials (by gate ${JSON.stringify(biased.refusedBy)})`);
report('a 330 ppm scale is refused by G2 in most trials (the line is 300 ppm, the noise 99 ppm), and the other gates in at most 1 %',
  biased.refusedBy.G2 > TRIALS * 0.3 && biased.foreign <= TRIALS * 0.01, JSON.stringify(biased.refusedBy));
report('the scatter of the scale agrees with the design\'s noise table (85 to 115 ppm around 99)', sdScale > 85 && sdScale < 115, sdScale.toFixed(1));
report('the scatter of the rotation agrees with the design\'s noise table (0.085 to 0.115 mrad around 0.099)', sdRot > 0.085 && sdRot < 0.115, sdRot.toFixed(4));

// ============================== 9. a pair whose file distance differs from its measured distance ==============================
const rP30 = run(N4, place(N4, 0, 1, ZERO, [[0, 0], [30, 0], [0, 0], [0, 0]]));
const d01 = rP30.dist.find(p => p.i === 0 && p.j === 1);
report('six pairs are reported, each with its file and measured distance', rP30.dist.length === 6 && near(d01.file_mm, 60, 1e-9)
  && near(d01.meas_mm, 60.03, 1e-9), JSON.stringify(d01));
report('a 30 um pair error on the L-R pair warns in G3', gateOf(rP30, 'G3').level === 'warn' && near(d01.err_um, 30, 1e-6)
  && near(gateOf(rP30, 'G3').value, 30, 1e-6), JSON.stringify(gateOf(rP30, 'G3')));
const rP100 = run(N4, place(N4, 0, 1, ZERO, [[0, 0], [100, 0], [0, 0], [0, 0]]));
report('a 100 um pair error refuses in G3', gateOf(rP100, 'G3').level === 'refuse' && rP100.ok === false
  && near(rP100.dist.find(p => p.i === 0 && p.j === 1).err_um, 100, 1e-6));

// ============================== 10. mirror, turn, and the spread of the marks ==============================
const mirrored = N4.map(p => ({ x: -p.x, y: p.y }));
const rM = run(N4, mirrored);
report('a mirrored board is refused with G6 among the refusals and a negative det; for this layout G1 refuses first (the mirror leaves a residual here)',
  gateOf(rM, 'G6').level === 'refuse' && gateOf(rM, 'G6').value < 0 && rM.refused.includes('G6') && rM.ok === false && rM.reason === 'G1',
  `${gateOf(rM, 'G6').value} ${rM.refused}`);
report('G15 is refused for a mirror too (no affine scale can be taken out of a negative determinant)', gateOf(rM, 'G15').level === 'refuse'
  && gateOf(rM, 'G15').value === null, `${gateOf(rM, 'G15').level} ${gateOf(rM, 'G15').value}`);
const turned = N4.map(p => ({ x: -p.x, y: -p.y }));
const rT = run(N4, turned);
report('a 180 deg turn is not a mirror: accepted by this fit, with the rotation at plus or minus 180, and G7 listed as not checked here',
  rT.ok === true && near(Math.abs(rT.theta_deg), 180, 1e-9) && near(rT.scale, 1, 1e-12) && rT.not_checked.includes('G7'), `${rT.ok} ${rT.theta_deg}`);
const small = [{ x: 0, y: 5 }, { x: 20, y: 5 }, { x: 10, y: 0 }, { x: 10, y: 10 }];
const rSm = run(small, small);
report('a 20 x 10 mm board is refused by G8: its marks spread 7.07 mm, below 10', rSm.reason === 'G8' && near(gateOf(rSm, 'G8').value, Math.sqrt(50), 1e-9),
  `${rSm.reason} ${gateOf(rSm, 'G8') && gateOf(rSm, 'G8').value}`);
const square = [{ x: 0, y: 10 }, { x: 20, y: 10 }, { x: 10, y: 0 }, { x: 10, y: 20 }];
const rSq = run(square, square);
report('a 20 x 20 mm board is not refused (its spread is 14.1 mm)', rSq.ok === true && near(gateOf(rSq, 'G8').value, Math.sqrt(200), 1e-9),
  `${rSq.ok} ${gateOf(rSq, 'G8') && gateOf(rSq, 'G8').value}`);

// ============================== 11. the options, the design's defaults and the design doc ==============================
const rLo = run(N4, place(N4, 0, 1, ZERO, [[100, 0], [0, 0], [0, 0], [0, 0]]), { residualRefuseUm: 60 });
report('an option overrides a default: with residualRefuseUm 60 the 40.4 um mark is only a warning in G1', gateOf(rLo, 'G1').level === 'warn'
  && gateOf(rLo, 'G1').limit === 15, JSON.stringify(gateOf(rLo, 'G1')));
const rBad = run(N4, place(N4, 0, 1.001, ZERO), { scaleMode: 'ppm', scaleRefusePpm: 'x', scaleWarnPpm: NaN, pairRefuseUm: null });
report('a non-number or non-finite option keeps its default (G2 refuses at 300 ppm, G3 at 50 um)', gateOf(rBad, 'G2').limit === 300
  && gateOf(rBad, 'G3').limit === 50 && gateOf(rBad, 'G2').level === 'refuse', JSON.stringify([gateOf(rBad, 'G2'), gateOf(rBad, 'G3')]));
const rNanW = run(N4, place(N4, 0, 1.0002, ZERO), { scaleMode: 'ppm', scaleWarnPpm: NaN });
report('a NaN warn limit keeps its default: 200 ppm warns at 100 ppm, as with no option', gateOf(rNanW, 'G2').level === 'warn'
  && gateOf(rNanW, 'G2').limit === 100, `${gateOf(rNanW, 'G2').level} ${gateOf(rNanW, 'G2').limit}`);
const rRep = run(N4, place(N4, 0, 1.001, ZERO), { scaleMode: 'report' });
report('scaleMode report: G2 is shown, not gated, and the reason is the pair gate G3', gateOf(rRep, 'G2').level === 'report' && rRep.reason === 'G3'
  && !rRep.refused.includes('G2'), `${gateOf(rRep, 'G2').level} ${rRep.reason}`);
const rBud = run(N4, place(N4, 0, 1.0003, ZERO), { scaleMode: 'budget', rMaxMm: 67 });
const rBudOk = run(N4, place(N4, 0, 1.0003, ZERO), { scaleMode: 'budget', rMaxMm: 50 });
report('scaleMode budget: |scale - 1| x rMaxMm against 20 um (67 mm refuses at 20.1 um, 50 mm passes at 15 um)',
  gateOf(rBud, 'G2').level === 'refuse' && near(gateOf(rBud, 'G2').value, 20.1, 0.01) && gateOf(rBudOk, 'G2').level === 'ok'
  && near(gateOf(rBudOk, 'G2').value, 15, 0.01), `${gateOf(rBud, 'G2').value} ${gateOf(rBudOk, 'G2').value}`);
const rBudDef = run(N4, place(N4, 0, 1.0003, ZERO), { scaleMode: 'budget' });
report('scaleMode budget without rMaxMm uses the farthest check point, a board corner at 36.06 mm: 0.0003 x 36.06 mm = 10.82 um',
  near(gateOf(rBudDef, 'G2').value, 10.82, 0.01), String(gateOf(rBudDef, 'G2').value));
const rRep8 = run(N4, place(N4, 0, 1.0008, ZERO), { scaleMode: 'report' });
report('scaleMode report keeps its meaning: 800 ppm is shown, not refused, and G13 and G14 do not gate the scale',
  gateOf(rRep8, 'G2').level === 'report' && rRep8.ok === true && rRep8.warned.includes('G3'), `${rRep8.ok} ${rRep8.warned}`);
const rBadPts = run(N4, place(N4, 0, 1, ZERO, [[0, 60], [0, 0], [0, 0], [0, 0]]), { checkPts: [{ x: NaN, y: 0 }] });
report('an invalid checkPts list keeps the default corners (G13 reads 38.4 um)', near(gateOf(rBadPts, 'G13').value, 38.36, 0.05),
  String(gateOf(rBadPts, 'G13').value));

// The defaults of the code are the design doc's placeholders, and every named threshold is listed in its section 7.
const named = [
  ['residualWarnUm', 'FID4_RESIDUAL_WARN_UM', 15], ['residualRefuseUm', 'FID4_RESIDUAL_REFUSE_UM', 40],
  ['pairWarnUm', 'FID4_PAIR_WARN_UM', 20], ['pairRefuseUm', 'FID4_PAIR_REFUSE_UM', 50],
  ['scaleWarnPpm', 'FID4_SCALE_WARN_PPM', 100], ['scaleRefusePpm', 'FID4_SCALE_REFUSE_PPM', 300], ['budgetUm', 'FID4_BUDGET_UM', 20],
  ['axisWarnPpm', 'FID4_AXIS_WARN_PPM', 600], ['skewWarnMrad', 'FID4_SKEW_WARN_MRAD', 0.6],
  ['minSpreadMm', 'FID4_MIN_SPREAD_MM', 10], ['collinearFrac', 'FID4_COLLINEAR_FRAC', 0.01],
];
const sec7 = designDoc.slice(designDoc.indexOf('## 7.'), designDoc.indexOf('## 8.'));
const sec7Missing = named.filter(([, name]) => !sec7.includes(name)).map(([, name]) => name);
report('every named threshold of the fit is listed as an owner decision in design doc section 7', sec7Missing.length === 0 && sec7.length > 1000,
  sec7Missing.join(', ') || String(sec7.length));
const valueMissing = named.filter(([, name, v]) => !designDoc.includes(`${name} = ${v}`)).map(([, name]) => name);
report('the design doc gives each threshold the same default value as the code', valueMissing.length === 0, valueMissing.join(', '));
report('the design doc lists the scale mode and the budget\'s r_max as an owner decision (D14)', sec7.includes('scaleMode') && sec7.includes('rMaxMm'));
const codeDefaults = named.filter(([key, , v]) => new RegExp(`\\b${key}: ${String(v).replace('.', '\\.')}\\b`).test(fnSrc)).length;
report('the code\'s defaults match the table above (every name appears with its value in the function)', codeDefaults === named.length,
  `${codeDefaults}/${named.length}`);

// ============================== 12. no side effects: the global names, the options, the inputs ==============================
const again = run(N4, P4);
report('a second run gives the same answer (no state carried between calls)', JSON.stringify(again) === JSON.stringify(r4));
report('no global was written by any call above', JSON.stringify(globalNames()) === globalsBefore);
report('no call changed its options or its inputs', mutations === 0, String(mutations));
report('no call read a global: every call returned (no ReferenceError, no TypeError)', throws === 0, String(throws));

console.log('WARNING Offline arithmetic only. Every threshold is a placeholder for the owner (design section 7). Nothing moved, nothing was sent.');
done();
