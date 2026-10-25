// Offline test of runoutPhase and runoutPhaseWord (webui/index.html, production-cycle plan step 4): the zero-theta phase of a nozzle tip from
// the four-point runout test's points {deg, dx, dy} at 0, 90, 180 and 270. The two functions are taken out of the page's one inline script as
// text, the way scripts/test_run_page.mjs takes its blocks, and run in a node vm. Nothing is opened and nothing is sent.
//
//   node scripts/test_runout_phase.mjs [path/to/index.html]
//
// What it proves:
//   1  the page's inline script parses (node --check, on the script read from stdin), and each function is defined once, at the top level;
//   2  a synthetic circle (centre (5, -3) µm, radius 20 µm, phase 40°) gives phase 40.0, and the radius 20;
//   3  the order of the four points does not change it, and scaling every coordinate by 2.5 does not change it; points that are not a
//      circle use the mean of the four as the axis (not the midrange);
//   4  the phase is normalised to (-180, 180] and rounded to 0.1: -170 stays -170.0, 180 and -180 both read 180.0, 40.06 reads 40.1;
//   5  three points, a duplicate angle, an angle that is not one of the four, a point that is missing or not a number, and a NaN coordinate
//      each give phase null with a reason in Persian;
//   6  a runout below 1 µm (an assumption, stated in the function) gives phase null, the radius, and a reason; exactly 1 µm is given a phase;
//   7  runoutPhaseWord writes the figure with the page's own text, or the reason when there is no phase, and never the word undefined;
//   8  the four radii about the axis must agree to a coefficient of variation of 0.25 (an assumption): within it a phase is given, beyond it none.
//
// WARNING Nothing here is a safety function, and a green run is not a machine check. The phase is a camera reading's direction in the camera
// image frame, which is NOT verified against the R axis, and its sign convention is not verified either. It is recorded only: nothing applies
// it to a rotation. The standing residuals are unchanged: a single-channel E-stop that needs a person; no external device monitoring (EDM);
// no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing;
// and the effect of 106r on a Z lift is unproven.
import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const here = dirname(fileURLToPath(import.meta.url));
const pagePath = resolve(process.argv[2] || join(here, '..', 'webui', 'index.html'));

let failures = 0;
let checks = 0;
function report(name, ok, detail) {
  checks++;
  if (ok) console.log(`PASS ${name}`);
  else { console.log(`FAIL ${name}` + (detail ? ` (${detail})` : '')); failures++; }
}
function done() {
  console.log(`checks: ${checks}`);
  console.log(`failures: ${failures}`);
  process.exit(failures ? 1 : 0);
}
const near = (a, b, tol = 1e-9) => typeof a === 'number' && Math.abs(a - b) <= tol;
const PERSIAN = /[؀-ۿ]/;

const html = readFileSync(pagePath, 'utf8');
const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
if (scripts.length !== 1) { report(`the page has exactly one inline script (found ${scripts.length})`, false); done(); }
const code = scripts[0][2];

const syntax = spawnSync(process.execPath, ['--check', '-'], { input: code, encoding: 'utf8' });
report('node --check on the whole inline script', syntax.status === 0, (syntax.stderr || '').trim().split('\n').slice(0, 5).join(' | '));
if (syntax.status !== 0) done();

// A top-level function is taken from its header line to the first line that is exactly "}" (the page indents every inner brace).
function takeFunction(name) {
  const header = new RegExp('^function ' + name + '\\(', 'gm');
  const hits = [...code.matchAll(header)];
  if (hits.length !== 1) return { text: '', count: hits.length };
  const start = hits[0].index;
  const end = code.indexOf('\n}\n', start);
  return { text: end < 0 ? '' : code.slice(start, end + 3), count: 1 };
}
const fnPhase = takeFunction('runoutPhase');
const fnWord = takeFunction('runoutPhaseWord');
report('runoutPhase and runoutPhaseWord are each defined once, at the top level of the page script', fnPhase.count === 1 && fnWord.count === 1,
  `runoutPhase: ${fnPhase.count}, runoutPhaseWord: ${fnWord.count}`);
report('the two functions are found whole (each closes with a line that is exactly "}")', fnPhase.text.length > 200 && fnWord.text.length > 40);
if (fnPhase.count !== 1 || fnWord.count !== 1) done();

// The vm holds only what the two functions use: the standard built-ins. The page's own names are not needed here.
const ctx = vm.createContext({});
const extracted = [fnPhase.text, fnWord.text].join('\n');
const check = spawnSync(process.execPath, ['--check', '-'], { input: extracted, encoding: 'utf8' });
report('the extracted functions parse on their own', check.status === 0, (check.stderr || '').trim().split('\n').slice(0, 3).join(' | '));
vm.runInContext(extracted, ctx, { filename: 'runout-phase-extracted.js' });
const runoutPhase = ctx.runoutPhase;
const runoutPhaseWord = ctx.runoutPhaseWord;

// A circle of radius r about centre (cx, cy), with its tip at phase deg at the 0-degree rotation. The rotation of the nozzle turns the tip
// by 0, 90, 180 and 270 degrees, so the points are the tip's offsets at those angles.
function circle(cx, cy, r, phaseDeg, scale = 1) {
  const pts = [0, 90, 180, 270].map(d => {
    const a = (phaseDeg + d) * Math.PI / 180;
    return { deg: d, dx: (cx + r * Math.cos(a)) * scale, dy: (cy + r * Math.sin(a)) * scale };
  });
  return pts;
}
const shuffle = a => [a[2], a[0], a[3], a[1]];

// 2 the synthetic circle
{
  const ph = runoutPhase(circle(5, -3, 20, 40));
  report('a circle of radius 20 µm, centre (5, -3), phase 40°, gives phase 40.0', ph.phase_deg === 40 && ph.reason === '' && near(ph.radius_um, 20, 1e-9),
    JSON.stringify(ph));
}
// 3 order and scale
{
  const ph = runoutPhase(shuffle(circle(5, -3, 20, 40)));
  report('the same circle with the four points shuffled still gives 40.0', ph.phase_deg === 40, JSON.stringify(ph));
  const big = runoutPhase(circle(5, -3, 20, 40, 2.5));
  report('the same circle with every coordinate scaled by 2.5 gives 40.0 (the scale does not change the direction)', big.phase_deg === 40 && near(big.radius_um, 50, 1e-9), JSON.stringify(big));
  const both = runoutPhase(shuffle(circle(-7, 11, 3.5, 210, 0.4)));
  report('a shuffled, scaled circle at phase 210° gives -150.0 (normalised into (-180, 180])', both.phase_deg === -150, JSON.stringify(both));
  // Not a circle, but within the spread the function allows (the radii about the axis agree to a coefficient of variation of 0.2045): the mean
  // is the axis, and the midpoint of the extremes is not. The points (10, 0), (0, 10), (-4, 0), (0, -4) have mean (1.5, 1.5); the 0-degree
  // point's offset from it is (8.5, -1.5), phase atan2(-1.5, 8.5) = -10.03 -> -10.0, radius sqrt(74.5). The midrange axis (3, 3) would give -23.2.
  const skew = [{ deg: 0, dx: 10, dy: 0 }, { deg: 90, dx: 0, dy: 10 }, { deg: 180, dx: -4, dy: 0 }, { deg: 270, dx: 0, dy: -4 }];
  const sk = runoutPhase(skew);
  report('four points not on one circle, within the allowed spread, use the mean as the axis: phase -10.0 and radius sqrt(74.5) (not the midrange, -23.2)',
    sk.phase_deg === -10 && near(sk.radius_um, Math.sqrt(74.5), 1e-9), JSON.stringify(sk));
  const skSh = runoutPhase(shuffle(skew));
  report('the same points in another order give the same phase, -10.0', skSh.phase_deg === -10 && near(skSh.radius_um, Math.sqrt(74.5), 1e-9), JSON.stringify(skSh));
  // The spread check (ASSUMPTION: a coefficient of variation of the radii about the axis of 0.25). Points (10, 0), (0, s), (-10, 0), (0, -s) have
  // the centre as their axis. With s = 7 the radii are 10, 7, 10, 7: CV 1.5 / 8.5 = 0.176, given. With s = 5 they are 10, 5, 10, 5: CV
  // 2.5 / 7.5 = 0.333, not given.
  const under = runoutPhase([{ deg: 0, dx: 10, dy: 0 }, { deg: 90, dx: 0, dy: 7 }, { deg: 180, dx: -10, dy: 0 }, { deg: 270, dx: 0, dy: -7 }]);
  report('radii 10, 7, 10, 7 about the axis (coefficient of variation 0.18) are within the spread: phase 0.0', under.phase_deg === 0 && under.reason === '', JSON.stringify(under));
  const over = runoutPhase([{ deg: 0, dx: 10, dy: 0 }, { deg: 90, dx: 0, dy: 5 }, { deg: 180, dx: -10, dy: 0 }, { deg: 270, dx: 0, dy: -5 }]);
  report('radii 10, 5, 10, 5 about the axis (coefficient of variation 0.33) are not one circle: phase null, with a reason in Persian, and the radius 10',
    over.phase_deg === null && PERSIAN.test(over.reason) && near(over.radius_um, 10, 1e-9), JSON.stringify(over));
  const shOver = runoutPhase(shuffle([{ deg: 0, dx: 10, dy: 0 }, { deg: 90, dx: 0, dy: 5 }, { deg: 180, dx: -10, dy: 0 }, { deg: 270, dx: 0, dy: -5 }]));
  report('the same spread in another order is also not given a phase', shOver.phase_deg === null && shOver.reason !== '', JSON.stringify(shOver));
}
// 4 normalisation and rounding
{
  const neg = runoutPhase(circle(5, -3, 20, -170));
  report('phase -170° on the circle gives -170.0 (the range keeps negative phases)', neg.phase_deg === -170, JSON.stringify(neg));
  const top = runoutPhase(circle(0, 0, 20, 180));
  const bottom = runoutPhase(circle(0, 0, 20, -180));
  report('phase 180° and phase -180° both give 180.0: the range is (-180, 180]', top.phase_deg === 180 && bottom.phase_deg === 180, `${top.phase_deg} and ${bottom.phase_deg}`);
  const r = runoutPhase(circle(0, 0, 20, 40.06));
  report('phase 40.06° is rounded to 40.1 (to 0.1°)', r.phase_deg === 40.1, String(r.phase_deg));
  const r2 = runoutPhase(circle(0, 0, 20, 179.96));
  report('phase 179.96° is rounded to 180.0 and stays in the range', r2.phase_deg === 180, String(r2.phase_deg));
}
// 5 invalid input
{
  const three = runoutPhase(circle(5, -3, 20, 40).slice(0, 3));
  report('three points give phase null, and a reason in Persian', three.phase_deg === null && PERSIAN.test(three.reason), JSON.stringify(three));
  const five = runoutPhase(circle(5, -3, 20, 40).concat([{ deg: 0, dx: 1, dy: 1 }]));
  report('five points give phase null with a reason', five.phase_deg === null && five.reason !== '', JSON.stringify(five));
  const pts = circle(5, -3, 20, 40);
  const dup = runoutPhase([pts[0], pts[1], pts[2], { deg: 180, dx: pts[3].dx, dy: pts[3].dy }]);
  report('a duplicate angle (180 twice, 270 missing) gives phase null, with a reason', dup.phase_deg === null && PERSIAN.test(dup.reason), JSON.stringify(dup));
  const odd = runoutPhase([pts[0], pts[1], pts[2], { deg: 45, dx: pts[3].dx, dy: pts[3].dy }]);
  report('an angle that is not 0, 90, 180 or 270 gives phase null', odd.phase_deg === null && odd.reason !== '', JSON.stringify(odd));
  const nan = circle(5, -3, 20, 40);
  nan[1].dx = NaN;
  const n1 = runoutPhase(nan);
  report('a NaN coordinate gives phase null, with a reason', n1.phase_deg === null && n1.reason !== '', JSON.stringify(n1));
  const inf = circle(5, -3, 20, 40);
  inf[3].dy = Infinity;
  const i1 = runoutPhase(inf);
  report('an infinite coordinate gives phase null, with a reason', i1.phase_deg === null && i1.reason !== '', JSON.stringify(i1));
  const text = circle(5, -3, 20, 40);
  text[0].dx = '12';
  const t1 = runoutPhase(text);
  report('a coordinate that is text (not a number) gives phase null, with a reason', t1.phase_deg === null && t1.reason !== '', JSON.stringify(t1));
  const none = runoutPhase(null);
  report('no points at all (null) gives phase null, with a reason, and does not throw', none.phase_deg === null && none.reason !== '', JSON.stringify(none));
}
// 6 a runout below 1 µm
{
  const small = runoutPhase(circle(5, -3, 0.5, 40));
  report('a runout of 0.5 µm gives phase null, the radius, and a reason that says it is too small', small.phase_deg === null && near(small.radius_um, 0.5, 1e-9)
    && small.reason.includes('۱ µm') && PERSIAN.test(small.reason), JSON.stringify(small));
  const edge = runoutPhase(circle(0, 0, 1.0 + 1e-6, 40));
  report('a runout just over 1 µm is given a phase', edge.phase_deg === 40, JSON.stringify(edge));
  // Exactly 1 µm: the four points (1, 0), (0, 1), (-1, 0), (0, -1) have no mean offset, so the radius is exactly 1 and the phase is 0.0.
  // The rule is radius below 1 gives none, so exactly 1 is given (a "<= 1" mutation fails here).
  const unit = runoutPhase([{ deg: 0, dx: 1, dy: 0 }, { deg: 90, dx: 0, dy: 1 }, { deg: 180, dx: -1, dy: 0 }, { deg: 270, dx: 0, dy: -1 }]);
  report('a runout of exactly 1 µm is given a phase (the limit is below 1, not at 1): radius 1, phase 0.0',
    unit.phase_deg === 0 && unit.radius_um === 1 && unit.reason === '', JSON.stringify(unit));
  const under = runoutPhase([{ deg: 0, dx: 0.999, dy: 0 }, { deg: 90, dx: 0, dy: 0.999 }, { deg: 180, dx: -0.999, dy: 0 }, { deg: 270, dx: 0, dy: -0.999 }]);
  report('a runout of 0.999 µm gives phase null, with the reason', under.phase_deg === null && under.reason !== '' && near(under.radius_um, 0.999, 1e-12),
    JSON.stringify(under));
  const zero = runoutPhase(circle(5, -3, 0, 40));
  report('no runout at all (every point at one place) gives phase null, with a reason', zero.phase_deg === null && zero.radius_um === 0 && zero.reason !== '', JSON.stringify(zero));
}
// 7 the page text
{
  const figure = runoutPhaseWord({ phase_deg: 40, radius_um: 20, reason: '' }, x => x);
  report('runoutPhaseWord writes the figure with its unverified frame and the note that it is not applied to a rotation',
    figure === 'فاز: 40.0° (فریم تصویر دوربین تأیید نشده؛ ثبت‌شده، به چرخش اعمال نمی‌شود)', figure);
  const fa = runoutPhaseWord({ phase_deg: -0.5, radius_um: 5, reason: '' }, s => s.replace(/\d/g, d => '۰۱۲۳۴۵۶۷۸۹'[d]));
  report('runoutPhaseWord uses the digits it is given (Persian digits for the journal verdict)', fa.startsWith('فاز: -۰.۵°'), fa);
  const none = runoutPhaseWord({ phase_deg: null, radius_um: 0.5, reason: 'لنگی کمتر از ۱ µm است؛ جهت آن از این چهار نقطه معلوم نیست.' }, x => x);
  report('runoutPhaseWord with no phase says it is unknown, and gives the reason', none.startsWith('فاز: نامعلوم، لنگی کمتر از ۱ µm است') && !none.includes('undefined'), none);
  const real = runoutPhase(circle(5, -3, 20, 40));
  report('the words of a real phase reading say the same as the figure', runoutPhaseWord(real, x => x).includes('40.0°'), runoutPhaseWord(real, x => x));
}

done();
