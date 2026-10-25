// Offline test of the 0201 calibration card's plan executor (webui/index.html, the block between
// "// === VCAL BEGIN ===" and "// === VCAL END ===": vcalRun and what it calls), its Persian
// tables, its card markup, and its hooks into the rest of the page (boot, the nozzle-centre poll,
// the runner). Moves nothing and opens no socket.
//
//   node scripts/test_vcal_page.mjs [path/to/index.html]
//
// Part 1 reads the page's text: the one inline script parses (node --check, from a scratch file),
// the block uses CAM and never a hard-coded camera address, every reason vision_session.REASONS
// lists has Persian (parsed from the .py text), every code this page's server refuses with has
// Persian, every verdict check has a name, and in #vcalCard every button that leads to vcalRun
// carries data-motion and sits in a .sub with a .warn-note.
// Part 2 runs the VCAL block alone in a node vm against stubs that record every call: api(),
// waitUntilStopped(), serverFetch(), a scripted camera service behind fetch(), confirm() and a
// small DOM, on fake timers. It drives whole plans through the executor: a clean plate run and a
// tip-grid run with an ask step, and every way a run can end early - each must cancel the session
// and send nothing more to the machine.
// Part 3 boots the whole page (as scripts/test_page_stop.mjs does) to check the bridges posted at
// boot, the nozzle-centre poll's pause while a plan runs, and the runner's refusal meanwhile.
//
// WARNING Neither the executor nor this test is a safety function. A green run says the page's
// code does what these tests intend against stubs; it says nothing about the machine. The standing
// residuals are unchanged: a single-channel E-stop that needs a person; no external device
// monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft
// limits live only in the PowerShell host); Y1/Y2 racking undetected; the vendor boards acknowledge
// nothing, so a Z height is a belief; no software stop is proven to reach the head board's Z lifts
// (106r's effect is unproven).
import { readFileSync, writeFileSync, mkdtempSync, rmSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const here = dirname(fileURLToPath(import.meta.url));
const root = resolve(here, '..');
const pagePath = resolve(process.argv[2] || join(root, 'webui', 'index.html'));

let failures = 0;
function report(name, ok, detail) {
  if (ok) console.log(`PASS ${name}`);
  else { console.log(`FAIL ${name}` + (detail ? ` (${detail})` : '')); failures++; }
}
function done() {
  console.log(`failures: ${failures}`);
  process.exit(failures ? 1 : 0);
}
if (typeof AbortController !== 'function') {
  console.log(`FAIL this test needs node 18 or newer; this is node ${process.version}`);
  failures++;
  done();
}

// ======================================= part 1: the text =======================================
const html = readFileSync(pagePath, 'utf8');
const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
report('the page has exactly one inline script', scripts.length === 1, `found ${scripts.length}`);
if (scripts.length !== 1) done();
const code = scripts[0][2];
const lineOffset = html.slice(0, scripts[0].index + scripts[0][0].indexOf('>') + 1).split('\n').length - 1;
{
  const dir = mkdtempSync(join(tmpdir(), 'vcal-page-'));
  const file = join(dir, 'inline.js');
  writeFileSync(file, code);
  const r = spawnSync(process.execPath, ['--check', file], { encoding: 'utf8' });
  rmSync(dir, { recursive: true, force: true });
  report('node --check on the whole inline script (extracted to a scratch file)', r.status === 0, (r.stderr || '').trim().split('\n').slice(0, 5).join(' | '));
  if (r.status !== 0) done();
}
const begins = code.split('// === VCAL BEGIN ===').length - 1, ends = code.split('// === VCAL END ===').length - 1;
const bAt = code.indexOf('// === VCAL BEGIN ==='), eAt = code.indexOf('// === VCAL END ===');
report('the VCAL block is marked once, BEGIN before END', begins === 1 && ends === 1 && bAt < eAt, `${begins} BEGIN, ${ends} END`);
if (!(begins === 1 && ends === 1 && bAt < eAt)) done();
const block = code.slice(bAt, eAt + '// === VCAL END ==='.length);
const blockLine = lineOffset + code.slice(0, bAt).split('\n').length - 1;
report('the VCAL block comes right after renderWizButtons()', /function renderWizButtons\(\)[\s\S]*?\n}\n\n\/\/ === VCAL BEGIN ===/.test(code));
report('no hard-coded \'http://localhost:8082\' in the VCAL block (CAM is used)', !block.includes('http://localhost:8082'));
{
  const bad = [...block.matchAll(/\bfetch\(([^\n]{0,40})/g)].filter(m => !/^`\$\{CAM\}/.test(m[1])).map(m => m[0]);
  report('every fetch() in the VCAL block goes to `${CAM}/...` (test_page_stop section 9)', bad.length === 0, bad.join(' | '));
}
// C7: the valve-off command of vcalRelease (no motion) is the one route outside the plan's four, and only that function sends it.
const relBody = (/^async function vcalRelease\(\)[\s\S]*?^}/m.exec(block) || [''])[0];
const outsideRelease = block.replace(relBody, '');
report('the block calls no api() of a route outside the plan\'s four (moveto, z-to, r, light); the valve route only in vcalRelease, vacuum off only',
  [...outsideRelease.matchAll(/\bapi\(`([^`?]*)/g)].every(m => ['/api/moveto', '/api/head/z-to', '/api/head/r', '/api/camera/light'].includes(m[1]))
  && /\bapi\(/.test(block) && relBody.includes('api(`/api/head/valve?nozzle=${n}&type=vacuum&state=0`)') && !outsideRelease.includes('/api/head/valve'),
  [...block.matchAll(/\bapi\(`([^`?]*)/g)].map(m => m[1]).join(', '));
report('the executor\'s header comment states every standing residual',
  ['single-channel and needs a person', 'external device monitoring (EDM)', 'no guard interlock', 'no controller- or drive-enforced travel limit',
    'racking (Y1 against Y2) is undetected', 'acknowledge nothing', '106r'].every(s => block.includes(s)));
// C6 (block 3): each comment that sits directly above a function which moves the machine, or writes the nozzle file,
// states every standing residual (plan0201 section 8; the same words as the executor's header). A comment is the run
// of // lines immediately above `function name(`. A function with no comment above it, or one that lacks a word, fails.
const RESIDUAL_WORDS_C6 = ['single-channel', 'needs a person', 'EDM', 'guard interlock', 'racking', 'travel limit', 'acknowledge', '106r'];
const B3_RESIDUAL_FNS = ['vcalEnvelope', 'vcalCheckEnvelope', 'vcalAxesMoveCheck', 'vcalAxesAfterFinish', 'vcalAxesWrite',
  'vcalApplyOffsets', 'vcalAxesAccept'];
const commentAbove = name => {
  const at = block.indexOf(`function ${name}(`);
  if (at < 0) return null;
  const lines = block.slice(0, at).split('\n');     // the last element is the function's own line's prefix ('' or 'async ')
  const out = [];
  for (let j = lines.length - 2; j >= 0 && lines[j].startsWith('//'); j--) out.unshift(lines[j].replace(/^\/\/ ?/, ''));
  return out.length ? out.join(' ').replace(/\s+/g, ' ') : null;      // the // prefixes are not text: a phrase wrapped over two lines is one
};
// The same, for a function outside the VCAL block (the whole inline script is searched).
const commentAboveIn = (src, name) => {
  const at = src.indexOf(`function ${name}(`);
  if (at < 0) return null;
  const lines = src.slice(0, at).split('\n');
  const out = [];
  for (let j = lines.length - 2; j >= 0 && lines[j].startsWith('//'); j--) out.unshift(lines[j].replace(/^\/\/ ?/, ''));
  return out.length ? out.join(' ').replace(/\s+/g, ' ') : null;
};
const commentFor = name => (block.indexOf(`function ${name}(`) >= 0 ? commentAbove(name) : commentAboveIn(code, name));
const b3Lacking = B3_RESIDUAL_FNS.map(name => {
  const c = commentAbove(name);
  if (c === null) return `${name}: no comment`;
  const miss = RESIDUAL_WORDS_C6.filter(w => !c.includes(w));
  return miss.length ? `${name}: ${miss.join('/')}` : null;
}).filter(Boolean);
report('every block-3 comment above a function that moves the machine or writes the nozzle file states every standing residual',
  b3Lacking.length === 0, b3Lacking.join(' | '));
// C7 (block 4 and R): the same for the four functions that move the machine (plan0201 section 8).
const C7_RESIDUAL_FNS = ['vcalPart', 'vcalPartRotate', 'vcalPartXY', 'vcalRCheck'];
const c7Lacking = C7_RESIDUAL_FNS.map(name => {
  const c = commentAbove(name);
  if (c === null) return `${name}: no comment`;
  const miss = RESIDUAL_WORDS_C6.filter(w => !c.includes(w));
  return miss.length ? `${name}: ${miss.join('/')}` : null;
}).filter(Boolean);
report('every block-4 and R comment above a function that moves the machine states every standing residual', c7Lacking.length === 0, c7Lacking.join(' | '));

// What the Python services say the page must word.
const pyText = readFileSync(join(root, 'vision_session.py'), 'utf8');
const csText = readFileSync(join(root, 'camera_service.py'), 'utf8');
const psText = readFileSync(join(root, 'webui-server.ps1'), 'utf8');
const tupleIds = (text, name) => {
  const m = new RegExp(`^${name} = \\(([\\s\\S]*?)^\\)`, 'm').exec(text);
  return m ? [...m[1].replace(/#[^\n]*/g, '').matchAll(/"([a-z_]+)"/g)].map(x => x[1]) : [];
};
const REASONS = tupleIds(pyText, 'REASONS');
const V2_REASONS = tupleIds(csText, 'V2_REASONS');
report('REASONS parsed from vision_session.py (at least the 45 of commit C4)', REASONS.length >= 45, `${REASONS.length}`);
report('camera_service.V2_REASONS parsed, and every one is in REASONS', V2_REASONS.length >= 18 && V2_REASONS.every(r => REASONS.includes(r)),
  V2_REASONS.filter(r => !REASONS.includes(r)).join(', '));
const checksBlock = /^_CHECKS = \{([\s\S]*?)^\}/m.exec(pyText);
const CHECK_IDS = checksBlock ? [...checksBlock[1].matchAll(/\(\s*"([a-z_]+)",\s*"(?:le|ge)"/g)].map(m => m[1]) : [];
const verdictLiterals = [...pyText.matchAll(/_check\("([a-z_]+)"/g)].map(m => m[1]);
report('the verdict checks parsed from vision_session.py', CHECK_IDS.length >= 10 && verdictLiterals.length >= 5, `${CHECK_IDS.length} + ${verdictLiterals.length}`);
const PS_CODES = [...new Set([...psText.matchAll(/Send-Refusal\s+(?:\([^\n]*?\)|"[^"\n]*")\s+"([a-z_]+)"/g)].map(m => m[1]))];

// ================================== part 2: the block, on stubs ==================================
const pick = (re, what) => {
  const m = re.exec(code);
  if (!m) { report(`the page defines ${what}`, false); done(); }
  return m[0];
};
const escSrc = pick(/^function esc\(s\) \{[^\n]*\}$/m, 'esc()');
const faNumSrc = pick(/^const faNum = [^\n]*;$/m, 'faNum');
const camFaSrc = pick(/^const CAM_FA = \{[^\n]*\};$/m, 'CAM_FA');
const camSrc = pick(/^const CAM = '[^']*';$/m, 'CAM');
const CAM = /'([^']*)'/.exec(camSrc)[1];

const TOKENS = { '--accent': '#388bfd', '--ok': '#3fb950', '--bad': '#f85149', '--warn': '#d29922', '--dim': '#8b949e', '--hair': '#1e2634' };
const clone = o => (o === undefined ? undefined : JSON.parse(JSON.stringify(o)));
// The wire contract of the nozzle-tip autofocus (kind 'focus'), shared with the camera service's own test: EXAMPLES, every figure SIMULATED.
const FXC = JSON.parse(readFileSync(join(root, 'scripts', 'fixtures', 'focus_session_contract.json'), 'utf8'));
const round4 = v => Math.round(v * 1e4) / 1e4;
function serpentine(half, n) {
  const vals = Array.from({ length: n }, (_, k) => -half + 2 * half * k / (n - 1));
  const pts = [];
  vals.forEach((y, j) => (j % 2 === 0 ? vals : [...vals].reverse()).forEach(x => pts.push([x, y])));
  return pts;
}
const number = ops => ops.map((o, i) => Object.assign({}, o, { i, why_fa: 'متن سرور' }));
// A plate plan as vision_session.plan_plate lays it out (no move to the start; the measure there first).
function platePoses(H = 11.52, p = 3, n = 5) {
  return [[0, 0], [0.3 * p, 0], [0, 0.3 * p], [2, 0], [0, 2], ...serpentine(H, n), [0, 0]];
}
function stopsOps(sx, sy, poses, what, cam, extra) {
  const ops = [];
  poses.forEach(([dx, dy], k) => {
    if (k > 0) ops.push({ op: 'moveto', x: round4(sx + dx), y: round4(sy + dy) });
    ops.push(Object.assign({ op: 'measure', what, cam, frames: cam === 'top' ? 2 : 3, pose: k }, extra || {}));
  });
  return ops;
}
function platePlan(sx, sy, raise = []) {
  const ops = [{ op: 'light', cam: 'upper', state: 1 }];
  raise.forEach(n => ops.push({ op: 'z', nozzle: n, mm: 0 }));
  if (raise.length) ops.push({ op: 'wait', ms: 530 });
  return number(ops.concat(stopsOps(sx, sy, platePoses(), 'dots', 'top')));
}
const tipPoses = H => [[0, 0], [0.1, 0], [0, 0.1], ...serpentine(H, 5)];
function tipPlan(sx, sy, raise = [], H = 2) {
  const ops = [{ op: 'light', cam: 'lower', state: 1 }];
  raise.forEach(n => ops.push({ op: 'z', nozzle: n, mm: 0 }));
  if (raise.length) ops.push({ op: 'wait', ms: 400 });
  return number(ops.concat(stopsOps(sx, sy, tipPoses(H), 'tip', 'bottom', { nozzle: 1 }), [{ op: 'moveto', x: round4(sx), y: round4(sy) }]));
}
// The tip grid's session as vision_session.TipGridSession answers a sample, for the ask step: a tip
// not found at the first stop (notFound(i, body) true) is on_measure_failure's ask + the first
// measurement again (rejog) + the rest of the plan AS IT STANDS - laid out from the session's start,
// which does not move on a failure; a rejog measure that finds the tip where the operator jogged to
// is on_sample + _accept: the start moves there, live.start_moved says so, and the rest of the plan
// is laid out again from it (plan_tip_grid[1:]). Every other sample: ok, no re-plan.
function tipSession(sx, sy, notFound) {
  const s = { start: [sx, sy], steps: tipPlan(sx, sy), asks: 0, moved: [] };
  s.sample = (i, body) => {
    const op = s.steps[i];
    if (notFound(i, body, s)) {
      s.asks++;
      const again = Object.assign({}, op, { rejog: true, pose: 0 });
      delete again.i;
      const full = number(s.steps.slice(0, i + 1).concat([{ op: 'ask', fa: 'متن سرور', reason: 'tip_not_found', detail: { n: 1 } }, again], s.steps.slice(i + 1).map(o => Object.assign({}, o))));
      s.steps = full;
      return { ok: true, replace_remaining: full.slice(i + 1),
        live: { stage: 'ask', asked: s.asks, max_asks: 3, pose: 1, poses: 28, done: false, not_found: { n: 1 } } };
    }
    const g = [body.status.x, body.status.y];
    const out = { ok: true, live: { stage: 'grid', pose: (op.pose || 0) + 1, poses: 28, done: false, u: 640.1, v: 512.3, r_px: 22, sharpness: 40 } };
    if (op.rejog && (g[0] !== s.start[0] || g[1] !== s.start[1])) {
      const from = s.start.slice();
      s.start = g.slice();
      s.moved.push({ i, from, to: g.slice() });
      const rest = stopsOps(g[0], g[1], tipPoses(2), 'tip', 'bottom', { nozzle: 1 }).slice(1).concat([{ op: 'moveto', x: round4(g[0]), y: round4(g[1]) }]);
      const full = number(s.steps.slice(0, i + 1).concat(rest));
      s.steps = full;
      out.replace_remaining = full.slice(i + 1);
      out.live.start_moved = { i, from, to: g.slice() };
    }
    return out;
  };
  return s;
}
const LIMITS = { x_min_safe_mm: 0, x_max_safe_mm: 300, y_min_safe_mm: 0, y_max_safe_mm: 250, pulses_per_mm_x: 500, pulses_per_mm_y: 500 };
function baseStatus() {
  return {
    armed: true, gantry_enabled: true, datum_set: true, moving: false, x: 100, y: 80, datum_id: 'd1', datum_source: 'switch',
    z_homed: true, z_unhomed: [], z_heights: { z_1: 0, z_2: 0, z_3: 0, z_4: 0, z_5: 0, z_6: 0, z_7: 0, z_8: 0 },
    r_steps: {}, rotations: {}, limits: clone(LIMITS), nozzle_count: 8, z_cfg: { z_pulses_per_mm: 100, nozzle_count: 8, z_max_down_mm: 42 },
    motion_cfg: { level: 1 }, gantry_cfg: { cam_xx: null, bcam_xx: null }, last: '', valves: {}, lights: {},
  };
}
const CAM_PREVIEW = { xx: -5.01, xy: 0.12, yx: -0.11, yy: -4.99 };
const BCAM_PREVIEW = { xx: 17.1, xy: 0.2, yx: -0.2, yy: 17.0 };
const RID_TOP = 'top_plate-0123456789abcdef', RID_BOT = 'bottom_map-fedcba9876543210';
function finishAnswer(kind, level, activated) {
  const top = kind === 'top_plate';
  const result = top
    ? { camera: { um_per_px: 16.031, rot_deg: 0.42, mirrored: false }, pitch_tol_um: 2, n_poses: 31, dots_per_pose_min: 52, hull_frac: 0.87, deg: 3, repeat_um: 1.4,
      gantry: { scale_x: 0.99874, scale_y: 1.00041, sigma_claimed_x: 2.1e-5, sigma_claimed_y: 2.3e-5, nonortho_mrad: 0.35, ppm_now: [500, 500], ppm_suggested: [500.63, 499.8] },
      cam_preview: CAM_PREVIEW }
    : { nozzle: 1, um_per_px: 29.18, rot_deg: -0.6, mirrored: false, rms_px: 0.12, max_px: 0.4, n: 28, n_distinct: 28, half_mm: 1.95,
      g_tip_on_centre: [101.234, 79.876], um_per_px_true: null, um_per_px_true_why: 'no_top_plate', bcam_preview: BCAM_PREVIEW };
  const checks = top
    ? [{ id: 'intrinsic_rms_um', level: 'ok', value: 1.1, limit: 2, unit: 'um' }, { id: 'hull_frac', level, value: 0.87, limit: 0.4, unit: 'ratio' },
      { id: 'n_poses', level: 'ok', value: 31, limit: 20, unit: 'count' }]
    : [{ id: 'rms_px', level, value: 0.12, limit: 0.3, unit: 'px' }, { id: 'n_distinct', level: 'ok', value: 28, limit: 20, unit: 'count' }];
  const out = {
    ok: true, session_id: 's1', record_id: top ? RID_TOP : RID_BOT, kind, result, verdict: { level, checks }, activated, active: {},
    images: ['0123456789abcdef0123'], evidence: [{ image: '0123456789abcdef0123', which: 'first' }, { image: 'fedcba98765432100123', which: 'last' }],
  };
  if (level !== 'ok') out.reason = 'fit_residual', out.detail = { check: top ? 'hull_frac' : 'rms_px', level, value: 0.5, limit: 0.3, unit: top ? 'ratio' : 'px', x: top ? null : 14.6, lim: top ? null : 8.76, id: out.record_id };
  return out;
}
function activeAnswer(kinds) {
  const a = { ok: true, top_plate: null, bottom_map: null, nozzle_axes: null, r_cal: null, bridges: { cam_preview: null, bcam_preview: null } };
  if (kinds.includes('top_plate')) {
    a.top_plate = { id: RID_TOP, kind: 'top_plate', created_utc: '2026-10-20T09:00:00Z', verdict: 'ok', key_fa: 'متن سرور', result: finishAnswer('top_plate', 'ok', true).result, verified: true, why: null };
    a.bridges.cam_preview = CAM_PREVIEW;
  }
  if (kinds.includes('bottom_map')) {
    a.bottom_map = { id: RID_BOT, kind: 'bottom_map', created_utc: '2026-10-20T09:10:00Z', verdict: 'ok', key_fa: 'متن سرور', result: finishAnswer('bottom_map', 'ok', true).result, verified: true, why: null };
    a.bridges.bcam_preview = BCAM_PREVIEW;
  }
  if (kinds.includes('nozzle_axes')) {
    a.nozzle_axes = { id: RID_AX, kind: 'nozzle_axes', created_utc: '2026-10-20T09:20:00Z', verdict: 'ok', key_fa: 'متن سرور', result: axesResult(), verified: true, why: null };
  }
  return a;
}
// ------------------------- block 3 (axes): the camera service's AxesSession, as data -------------------------
// The twin of vision_session.plan_axes / _axes_tail / axes_nozzle_ops / propose_offsets, with the
// figures the page sees (ops and their fields). Checked against this checkout's Python below when an
// interpreter is at hand, so a change to the plan that this twin has not followed fails there.
const AXW = (mm, zms = 100) => Math.round(300 + zms * Math.abs(mm));              // _wait_ms
const AXR = (steps, rms = 0.3) => Math.round(300 + rms * Math.abs(steps));        // _r_wait_ms
function axSweep(zRef, win = [-1.0, 0.5]) {
  const k0 = Math.ceil(win[0] / 0.25 - 1e-9), k1 = Math.floor(win[1] / 0.25 + 1e-9);
  const pts = [];
  for (let k = k0; k <= k1; k++) pts.push(round4(zRef + k * 0.25));
  return pts.filter(z => z > 0);
}
const axTip = (n, stage, extra) => Object.assign({ op: 'measure', what: 'tip', cam: 'bottom', frames: 3, nozzle: n, stage }, extra || {});
function axHead(n, station, zRef, sweep, move) {
  const ops = [];
  if (move) ops.push({ op: 'moveto', x: round4(station[0]), y: round4(station[1]) }, { op: 'z', nozzle: n, mm: round4(zRef) }, { op: 'wait', ms: AXW(zRef) });
  ops.push(axTip(n, 'locate'));
  let prev = zRef;
  for (const z of sweep) {
    ops.push({ op: 'z', nozzle: n, mm: round4(z) }, { op: 'wait', ms: AXW(z - prev) },
      { op: 'measure', what: 'sharpness', cam: 'bottom', frames: 3, nozzle: n, stage: 'sweep', z_mm: round4(z) });
    prev = z;
  }
  return ops;
}
function axTail(n, peak, prev) {
  const ops = [{ op: 'z', nozzle: n, mm: round4(peak) }, { op: 'wait', ms: AXW(peak - prev) }, axTip(n, 'angle', { j: 0 })];
  for (let j = 1; j <= 7; j++) ops.push({ op: 'r', nozzle: n, steps: 800 }, { op: 'wait', ms: AXR(800) }, axTip(n, 'angle', { j }));
  ops.push({ op: 'r', nozzle: n, steps: -5600 }, { op: 'wait', ms: AXR(-5600) }, axTip(n, 'closure'), { op: 'z', nozzle: n, mm: 0 }, { op: 'wait', ms: AXW(peak) });
  return ops;
}
// _raise_ops: every nozzle believed down (but nozzle 1 when it is measured) to 0, one wait for the deepest.
function axRaise(list) {
  if (!list.length) return [];
  return list.map(([n]) => ({ op: 'z', nozzle: n, mm: 0 })).concat([{ op: 'wait', ms: AXW(Math.max(...list.map(([, mm]) => mm))) }]);
}
// The session: o = {sx, sy, zRef, nozzles, seeds: {n: [dx, dy]} (seed_n - seed_1), raise: [[n, mm]],
// peaks: {n: focus mm | 'edge' (focus_not_found) | 'flat' (z_not_moved)}, axis1 (g_1*), skipped
// (the envelope's), notFound(i, s, body) (the ask), mutate(tail, why, s) / mutatePlan(ops) (a faulty
// session), forceRecentre (one that follows nozzle 1's axis beyond 2 mm)}.
function axesSession(o) {
  const sweep = axSweep(o.zRef);
  const last = sweep[sweep.length - 1];
  const s = { G: [o.sx, o.sy], asks: {}, focus: {}, skipped: {}, recentred: null, steps: null, o };
  const station = n => (n === 1 ? [o.sx, o.sy] : [round4(s.G[0] - o.seeds[n][0]), round4(s.G[1] - o.seeds[n][1])]);
  const nozOps = (n, move) => axHead(n, station(n), o.zRef, sweep, move).concat(axTail(n, o.zRef, last));
  const rest = n => o.nozzles.slice(o.nozzles.indexOf(n) + 1).reduce((a, m) => a.concat(nozOps(m, true)), []);
  let ops = [{ op: 'light', cam: 'lower', state: 1 }].concat(axRaise(o.raise || []));
  o.nozzles.forEach(n => { ops = ops.concat(nozOps(n, n !== 1)); });
  s.steps = number(o.mutatePlan ? o.mutatePlan(ops) : ops);
  const replace = (i, tail, why) => {
    const t = o.mutate ? o.mutate(tail, why, s) : tail;
    s.steps = number(s.steps.slice(0, i + 1).concat(t));
    return s.steps.slice(i + 1);
  };
  s.sample = (i, body) => {
    const op = s.steps[i];
    const n = op.nozzle;
    const live = { stage: op.stage, nozzle: n };
    if (op.stage === 'locate' && o.notFound && o.notFound(i, s, body)) {
      s.asks[n] = (s.asks[n] || 0) + 1;
      const again = Object.assign({}, op, { rejog: true });
      delete again.i;
      const tail = [{ op: 'ask', reason: 'tip_not_found', detail: { n }, fa: 'متن سرور' }, again].concat(s.steps.slice(i + 1).map(x => Object.assign({}, x)));
      return { ok: true, replace_remaining: replace(i, tail, 'ask'), live: { stage: 'ask', nozzle: n, asked: s.asks[n], max_asks: 3, done: false, not_found: { n } } };
    }
    if (op.stage === 'sweep') {
      const k = sweep.indexOf(op.z_mm);
      Object.assign(live, { z_mm: op.z_mm, sharpness: 30 + k, sweep: k + 1, sweeps: sweep.length });
      if (k < sweep.length - 1) return { ok: true, live };
      const pk = o.peaks[n];
      if (pk === 'flat') {
        return { ok: false, reason: 'z_not_moved', abort: true, detail: { n, k: 9, i, rel: 0.01, lim: 0.05, z_mm: sweep, sharpness: sweep.map(() => 40) } };
      }
      if (pk === 'edge') {
        s.skipped[n] = 'focus_not_found';
        Object.assign(live, { skipped: 'focus_not_found', a: sweep[0], b: last });
        return { ok: true, live, replace_remaining: replace(i, [{ op: 'z', nozzle: n, mm: 0 }, { op: 'wait', ms: AXW(last) }].concat(rest(n)), 'edge') };
      }
      s.focus[n] = pk;
      Object.assign(live, { focus_mm: pk, focus_z_steps: Math.round(pk * 100) });
      return { ok: true, live, replace_remaining: replace(i, axTail(n, pk, last).concat(rest(n)), 'peak') };
    }
    Object.assign(live, { u: 640.2, v: 511.8, r_px: 22.1, sharpness: 41.5 });
    if (op.stage === 'closure') {
      Object.assign(live, { runout_um: 12.3, rms_um: 0.8 });
      if (n === 1 && o.axis1 && rest(1).length) {
        const shift = [round4(o.axis1[0] - s.G[0]), round4(o.axis1[1] - s.G[1])];
        if (o.forceRecentre || (Math.abs(shift[0]) <= 2 && Math.abs(shift[1]) <= 2)) {
          s.G = o.axis1.slice();
          s.recentred = shift;
          Object.assign(live, { recentre: 'applied', shift_mm: shift });
          return { ok: true, live, replace_remaining: replace(i, [{ op: 'z', nozzle: 1, mm: 0 }, { op: 'wait', ms: AXW(s.focus[1]) }].concat(rest(1)), 'recentre') };
        }
        Object.assign(live, { recentre: 'beyond_limit', shift_mm: shift, limit_mm: 2 });
      }
    }
    return { ok: true, live };
  };
  // AxesSession.envelope at begin (Session.envelope plus B3's figures).
  s.envelope = () => {
    const zmax = {};
    s.steps.filter(x => x.op === 'z').forEach(x => { zmax[x.nozzle] = Math.max(zmax[x.nozzle] || 0, x.mm); });
    const mv = s.steps.filter(x => x.op === 'moveto');
    return { moves: mv.length, measures: s.steps.filter(x => x.op === 'measure').length,
      half_x_mm: Math.max(0, ...mv.map(x => Math.abs(x.x - o.sx))), half_y_mm: Math.max(0, ...mv.map(x => Math.abs(x.y - o.sy))),
      z: s.steps.filter(x => x.op === 'z').map(x => ({ nozzle: x.nozzle, mm: x.mm })), r: s.steps.filter(x => x.op === 'r').map(x => ({ nozzle: x.nozzle, steps: x.steps })),
      nozzle_down: null, z_known: !(o.unhomed || []).length, z_unknown: (o.unhomed || []).slice(),
      z_max: Object.keys(zmax).map(Number).sort((a, b) => a - b).map(n => ({ nozzle: n, mm: zmax[n] })), recentre_mm: o.recentre_mm === undefined ? 2.0 : o.recentre_mm,
      sweep_mm: [sweep[0], last], z_ref_mm: o.zRef, nozzles: o.nozzles.slice(), skipped: (o.skipped || []).map(x => Object.assign({}, x)) };
  };
  return s;
}
const RID_AX = 'nozzle_axes-0a1b2c3d4e5f6789';
const G1 = [150.3, 79.85];                              // g_1*: nozzle 1's axis, 0.3 / -0.15 mm from where it stood
const AX_AXIS = { 1: G1, 3: [190.35, 79.71], 4: [210.28, 79.97], 6: [250.1, 80.0] };
const AX_SEEDS = { 1: [0, 0], 3: [-40.1, 0.2], 4: [-60.0, -0.1], 6: [-100, 0] };
// The nozzle file the page sent (in the nozzle_1 frame): the stations come from these offsets.
const AX_CALIB = { offset_frame: 'nozzle_1', bottom_camera_center: { x_mm: 149.9, y_mm: 80.1, set_by_operator: true },
  nozzles: { 1: { offset_x_mm: 0, offset_y_mm: 0, focus_z_steps: 600 }, 3: { offset_x_mm: -40.1, offset_y_mm: 0.2, focus_z_steps: 600 },
    4: { offset_x_mm: -60.0, offset_y_mm: -0.1 }, 6: { offset_x_mm: -100, offset_y_mm: 0 } } };
const round2 = v => Math.round(v * 100) / 100;
// propose_offsets's twin: the nozzle_1 frame, off_1 = 0, off_n = g_1* - g_n*, the centre g_1*.
function axesProposal(r, datum = 'd1') {
  const one = r.nozzles['1'];
  if (!one || one.skipped || !Array.isArray(one.axis_pose)) return null;
  const g1 = one.axis_pose;
  const out = { offset_frame: 'nozzle_1', datum_id: datum, bottom_camera_center: { x_mm: g1[0], y_mm: g1[1] }, nozzles: {} };
  for (const k of Object.keys(r.nozzles).sort((a, b) => a - b)) {
    const v = r.nozzles[k];
    if (!v || v.skipped || !Array.isArray(v.axis_pose)) continue;
    const e = k === '1' ? { offset_x_mm: 0, offset_y_mm: 0 } : { offset_x_mm: g1[0] - v.axis_pose[0], offset_y_mm: g1[1] - v.axis_pose[1] };
    e.focus_z_steps = v.focus_z_steps;
    e.wobble_um = round2(v.runout_um);
    e.wobble_phase_deg = round2(v.phase_deg);
    out.nozzles[k] = e;
  }
  return out;
}
// AxesSession._finish's result, for the nozzles measured (and those it skipped).
function axesResult(nozzles = [1, 3, 4], skipped = {}) {
  const nz = {};
  for (const n of nozzles.slice().sort((a, b) => a - b)) {
    nz[String(n)] = { axis_pose: AX_AXIS[n], axis_px: [640, 512], pose: AX_AXIS[n], runout_um: 10 + n + 0.123, rms_um: 0.5 + n / 10, fit: 'circle', phase_deg: 30.456 + n,
      phase_r_steps: 0, n_angles: 8, step_deg: 45, closure_um: 1.2, focus_z_steps: 240 + n, focus_mm: (240 + n) / 100, asks: 0 };
  }
  Object.assign(nz, clone(skipped));
  const has1 = nozzles.includes(1);
  const r = { nozzles: nz, reference_nozzle: 1, g_1_star: has1 ? G1 : null, z_ref_mm: 2.3, z_ref_steps: 230, z_ppm: 100,
    focus_window_mm: [-1, 0.5], sweep_mm: axSweep(2.3), steps: 800, seed_frame: 'nozzle_1',
    stations_followed_axis: has1 ? { applied: true, shift_mm: [0.3, -0.15], limit_mm: 2, why: null } : { applied: false, shift_mm: null, limit_mm: 2, why: null },
    jogs: [], bottom_map_id: RID_BOT, k_r_assumed: false };
  r.proposal = axesProposal(r);
  r.proposal_reason = r.proposal ? null : 'reference_nozzle_missing';
  return r;
}
function axesFinish(level, activated, o = {}) {
  const result = o.result || axesResult(o.nozzles, o.skipped);
  const checks = [{ id: 'axis_rms_um_1', level: 'ok', value: 0.6, limit: 3, unit: 'um' }, { id: 'axis_rms_um_3', level, value: level === 'ok' ? 0.8 : 4.2, limit: 3, unit: 'um' }];
  const out = { ok: true, session_id: 's1', record_id: o.rid || RID_AX, kind: 'nozzle_axes', result, verdict: { level, checks }, activated, active: {},
    images: ['0123456789abcdef0123'], evidence: [{ image: '0123456789abcdef0123', which: 'first' }, { image: 'aaaabbbbccccdddd0001', which: 'nozzle_1' }, { image: 'aaaabbbbccccdddd0003', which: 'nozzle_3' }] };
  if (level !== 'ok') out.reason = 'fit_residual', out.detail = { check: 'axis_rms_um_3', level, value: 4.2, limit: 3, unit: 'um', id: out.record_id };
  return out;
}

// The text of a markup string as a DOM's textContent reads it (tags dropped, the entities decoded), and the markup of a
// text as a DOM's innerHTML holds it. The ampersand is decoded last, so &amp;lt; reads as &lt;, not as <.
const textOf = s => String(s).replace(/<[^>]*>/g, '').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&amp;/g, '&');
const escText = s => String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
// One vm with the VCAL block and stubs. cfg: status overrides, the plan, and hooks for each kind of
// call. Every call lands in h.calls in order: {kind: api|server|wait|cam|confirm, ...}.
function harness(cfg = {}) {
  const h = { calls: [], toasts: [], logs: [], confirms: [], els: new Map(), draws: [], errors: [], cfg, records: {}, activeIds: {} };
  const clock = { now: 5_000_000, timers: new Map(), nextId: 1 };
  h.clock = clock;
  const status = Object.assign(baseStatus(), cfg.status || {});
  h.status = status;
  const cam = h.cam = { cancelled: new Set(), began: 0, sid: 's1' };
  const el = id => {
    if (!h.els.has(id)) {
      // One content per element, as in a DOM: innerHTML is the markup and textContent is its text, and a write through
      // either one replaces the whole content. A test therefore sees an overwrite the way the browser shows it.
      let markup = '';
      const e = {
        id, value: '', disabled: false, style: {}, attrs: {}, width: 180, height: 180,
        get innerHTML() { return markup; },
        set innerHTML(v) { markup = v === null || v === undefined ? '' : String(v); },
        get textContent() { return textOf(markup); },
        set textContent(v) { markup = escText(v === null || v === undefined ? '' : v); },
        setAttribute(k, v) { this.attrs[k] = String(v); }, getAttribute(k) { return k in this.attrs ? this.attrs[k] : null; },
        getContext() {
          return new Proxy({}, {
            get(t, p) { return (...a) => { h.draws.push({ call: String(p), args: a }); }; },
            set(t, p, v) { h.draws.push({ set: String(p), value: v }); return true; },
          });
        },
      };
      h.els.set(id, e);
    }
    return h.els.get(id);
  };
  const inputs = Object.assign({ vcalPitch: '3.0', vcalPlateMm: '36', vcalPitchTol: '2', vcalHalf: '2', vcalZMsPerMm: '100', vcalFocusWin: '0.5', vcalRMsPerStep: '0.3', vcalFocusNoz: '1' }, cfg.inputs || {});
  for (const [k, v] of Object.entries(inputs)) el(k).value = v;
  h.buttons = [{ sel: 'data-vcal-run', disabled: false }, { sel: 'data-vcal-run', disabled: false }, { sel: 'data-vcal-check', disabled: false }];
  h.disabledSeen = false;
  const document = {
    hidden: false, documentElement: {}, getElementById: el,
    querySelectorAll: sel => h.buttons.filter(b => sel.includes(b.sel)).map(b => new Proxy(b, {
      set(t, p, v) { t[p] = v; if (p === 'disabled' && v) h.disabledSeen = true; return true; },
    })),
  };
  h.document = document;
  const sandbox = {
    document, console: { log() {}, warn() {}, error() {}, info() {} },
    setTimeout: (fn, ms) => { const id = clock.nextId++; clock.timers.set(id, { due: clock.now + Math.max(0, +ms || 0), fn, every: 0 }); return id; },
    setInterval: (fn, ms) => { const id = clock.nextId++; const every = Math.max(1, +ms || 0); clock.timers.set(id, { due: clock.now + every, fn, every }); return id; },
    clearTimeout: id => clock.timers.delete(id), clearInterval: id => clock.timers.delete(id),
    AbortController, URLSearchParams, queueMicrotask, JSON, Math, Promise,
    confirm: text => { h.confirms.push(text); h.calls.push({ kind: 'confirm', text }); return cfg.confirm === undefined ? true : (typeof cfg.confirm === 'function' ? cfg.confirm(text) : cfg.confirm); },
    alert: () => {},
    getComputedStyle: cfg.noComputedStyle ? undefined : () => ({ getPropertyValue: n => TOKENS[n] || '' }),
  };
  if (cfg.noComputedStyle) delete sandbox.getComputedStyle;
  sandbox.__now = () => clock.now;
  sandbox.__hooks = {
    toast: t => h.toasts.push(t),
    log: t => h.logs.push(t),
    api: async path => {
      h.calls.push({ kind: 'api', path, at: clock.now });
      if (cfg.api) { const r = await cfg.api(path, h); if (r !== 'default') return r; }
      const m = /^\/api\/moveto\?x=([^&]+)&y=(.+)$/.exec(path);
      if (m) { status.x = Number(m[1]); status.y = Number(m[2]); }
      const z = /^\/api\/head\/z-to\?nozzle=(\d+)&mm=(.+)$/.exec(path);
      if (z) status.z_heights['z_' + z[1]] = Math.round(Number(z[2]) * 100);
      return clone(status);
    },
    server: async (path, opts) => {
      const body = opts && opts.body ? JSON.parse(opts.body) : undefined;
      h.calls.push({ kind: 'server', path, method: (opts && opts.method) || 'GET', body });
      if (cfg.server) { const r = await cfg.server(path, body, h); if (r !== 'default') return r; }
      // webui-server.ps1's answer to a merge it wrote (section 23b): not the state object.
      if (path === '/api/calibration/apply-offsets') {
        return { success: true, nozzles: Object.keys((body && body.nozzles) || {}).map(Number), bottom_camera_center: !!(body && body.bottom_camera_center),
          top_link: !!(body && body.top_link), record_id: (body && body.record_id) || null, message: 'Offsets applied' };
      }
      return clone(status);
    },
    loadCalib: () => { h.calls.push({ kind: 'loadCalib', at: clock.now }); },
    renderCalib: () => { h.calls.push({ kind: 'renderCalib' }); },
    wait: async ms => {
      h.calls.push({ kind: 'wait', ms });
      if (cfg.wait) { const r = await cfg.wait(h); if (r !== 'default') return r; }
      return clone(status);
    },
  };
  // The camera service: a scripted /api/v2.
  sandbox.fetch = async (url, opts) => {
    url = String(url);
    opts = opts || {};
    const method = (opts.method || 'GET').toUpperCase();
    const body = opts.body ? JSON.parse(opts.body) : undefined;
    const rec = { kind: 'cam', method, url, path: url.startsWith(CAM + '/api/v2') ? url.slice((CAM + '/api/v2').length) : url, body };
    h.calls.push(rec);
    if (!url.startsWith(CAM + '/api/v2/')) throw new TypeError('Failed to fetch');
    if (cfg.offline) throw new TypeError('Failed to fetch');
    const ans = await camAnswer(rec);
    if (ans === 'hang') return new Promise(() => {});
    // A request that never answers but, as a browser's fetch does, rejects when its signal aborts.
    if (ans === 'hang_abortable') {
      return new Promise((res, rej) => {
        const sig = opts.signal;
        if (sig) sig.addEventListener('abort', () => rej(new DOMException('The operation was aborted.', 'AbortError')));
      });
    }
    return { ok: true, status: 200, json: async () => clone(ans) };
  };
  async function camAnswer(rec) {
    const p = rec.path;
    if (cfg.camHook) { const r = await cfg.camHook(rec, h); if (r !== undefined) return r; }
    if (p === '/session/begin' && rec.method === 'POST') {
      cam.began++;
      if (cfg.begin) return cfg.begin(rec.body, h);
      const steps = typeof cfg.plan === 'function' ? cfg.plan(h) : (cfg.plan || platePlan(status.x, status.y));
      return { ok: true, session_id: cam.sid, kind: rec.body.kind, record_kind: rec.body.kind === 'plate' ? 'top_plate' : 'bottom_map', cam: 'top', stage: 'bootstrap',
        steps: clone(steps), next_i: steps.findIndex(o => o.op === 'measure'), envelope: cfg.envelope || { nozzle_down: null, z_unknown: [], z_known: true } };
    }
    let m = /^\/session\/([^/?]+)$/.exec(p);
    if (m && rec.method === 'GET') {
      if (cfg.sessionGet) { const r = cfg.sessionGet(h); if (r) return r; }
      return cam.cancelled.has(decodeURIComponent(m[1])) ? { ok: false, reason: 'not_found', abort: true, detail: { session_id: m[1], why: 'no_such_session' } } : { ok: true, session_id: m[1], busy: false };
    }
    m = /^\/session\/([^/?]+)\/(sample|finish|cancel)$/.exec(p);
    if (m && rec.method === 'POST') {
      const sid = decodeURIComponent(m[1]);
      if (m[2] === 'cancel') { const was = !cam.cancelled.has(sid); cam.cancelled.add(sid); return { ok: true, session_id: sid, cancelled: was }; }
      if (cam.cancelled.has(sid)) return { ok: false, reason: 'not_found', abort: true, detail: { why: 'no_such_session' } };
      if (m[2] === 'sample') {
        if (cfg.sample) { const r = cfg.sample(rec.body.i, rec.body, h); if (r) return r; }
        return { ok: true, live: { stage: 'grid', pose: 1, poses: 31, done: false, n_dots: 60, um_per_px: 16.03 } };
      }
      const fin = cfg.finish ? cfg.finish(h) : finishAnswer('top_plate', 'ok', true);
      if (fin && fin.activated) { h.activeKinds = [fin.kind]; h.activeIds = { [fin.kind]: fin.record_id }; }
      // The record as the camera service stores it, for cal/record/<id>.
      if (fin && fin.ok && typeof fin.record_id === 'string') h.records[fin.record_id] = { id: fin.record_id, kind: fin.kind, result: clone(fin.result), verdict: clone(fin.verdict) };
      return fin;
    }
    if (p === '/cal/active') return cfg.active ? cfg.active(h) : activeAnswer(h.activeKinds || []);
    // C8: the history (camera_service._v2_cal_history's answer shape); cfg.history(p, h) may answer anything.
    if (p.startsWith('/cal/history')) return cfg.history ? cfg.history(p, h) : { ok: true, kind: null, rows: h.historyRows || [] };
    if (p.startsWith('/cal/activate?id=')) {
      const k = cfg.activateKind || 'top_plate', id = decodeURIComponent(p.slice(17));
      h.activeKinds = [k];
      h.activeIds = { [k]: id };
      return { ok: true, id, activated: true };
    }
    // camera_service._v2_cal_record: the record, whether it still hashes to its id, and whether it is active.
    m = /^\/cal\/record\/([^/?]+)$/.exec(p);
    if (m && rec.method === 'GET') {
      const id = decodeURIComponent(m[1]);
      if (cfg.record) { const r = cfg.record(id, h); if (r !== undefined) return r; }
      const r = h.records[id];
      if (!r) return { ok: false, reason: 'not_found', detail: { id } };
      return { ok: true, id, verified: true, why: null, active: h.activeIds[r.kind] === id, record: clone(r) };
    }
    // GET /api/v2/focus (the monitor): the contract's example unless the test answers.
    if (p.startsWith('/focus')) return cfg.focus ? cfg.focus(p, h) : clone(FXC.focus_route.response_example);
    if (p.startsWith('/dots') || p.startsWith('/tip')) return cfg.look ? cfg.look(p, h) : { ok: true, n: 81, um_per_px: 16.0, rot_deg: 0.4, rms_um: 0.8, hull_frac: 0.5, seq: 1234, u: 640.2, v: 511.8, r_px: 22.1, sharpness: 41.5 };
    return { ok: false, reason: 'not_found', detail: { path: p } };
  }
  const ctx = vm.createContext(sandbox);
  vm.runInContext('Date.now = () => __now();', ctx);
  const prelude = `${camSrc}
${escSrc}
${faNumSrc}
${camFaSrc}
let autoRunning = false, stepBusy = null, handStep = null, stopCount = 0;
// A run the SERVER holds (production-cycle plan step 19): the page's prdRunHeld() reads its own status view; here a flag stands in for it.
let prdServerRun = false;
function prdRunHeld() { return prdServerRun; }
// The question the page asks before a command lets a part go that the server's run holds on a nozzle (plan step 21 review: prdValveHeldConfirm in the
// RUN block, which this test does not load). Here it records what it was asked and answers what the test sets; the real one is in test_run_page.mjs.
let prdHeldAsk = [], prdHeldAnswer = true;
async function prdValveHeldConfirm(n, kind) { prdHeldAsk.push([n, kind]); return prdHeldAnswer; }
const stoppedSince = since => stopCount !== since;
let machineState = {};
let calibData = { offset_frame: 'nozzle_1', nozzles: {} };
let currentActiveTab = 'calib';
function updateUI(s) { if (s && typeof s === 'object') Object.assign(machineState, s); }
function translateRefusal(msg) { return 'TR[' + msg + ']'; }
function showToast(t) { __hooks.toast(t); }
function logAction(t) { __hooks.log(t); }
async function api(path, stop = false) { const d = await __hooks.api(path); if (d) updateUI(d); return d; }
async function serverFetch(path, opts) { return __hooks.server(path, opts); }
async function waitUntilStopped(ms, every) { const s = await __hooks.wait(ms); if (s) updateUI(s); return s; }
async function loadCalibrationData() { __hooks.loadCalib(); }
function renderCalibTable(d) { __hooks.renderCalib(d); }
`;
  new vm.Script(prelude, { filename: 'prelude.js' }).runInContext(ctx);
  new vm.Script(block, { filename: pagePath, lineOffset: blockLine }).runInContext(ctx);
  h.page = expr => vm.runInContext(expr, ctx);
  h.page('machineState = ' + JSON.stringify(status));
  if (cfg.calib !== undefined) h.page('calibData = ' + JSON.stringify(cfg.calib));
  h.settle = async () => { for (let i = 0; i < 6; i++) await new Promise(r => setImmediate(r)); };
  h.advance = async ms => {
    const end = clock.now + ms;
    for (;;) {
      let next = null;
      for (const [id, t] of clock.timers) if (t.due <= end && (!next || t.due < next.t.due)) next = { id, t };
      if (!next) break;
      clock.now = next.t.due;
      if (next.t.every) next.t.due += next.t.every; else clock.timers.delete(next.id);
      try { next.t.fn(); } catch (e) { h.errors.push(e); }
      await h.settle();
    }
    clock.now = end;
    await h.settle();
  };
  // Runs expr (a promise in the page) to its end, advancing fake time; tick(h) acts between steps.
  h.run = async (expr, tick) => {
    let fin = false, value, error;
    Promise.resolve(h.page(expr)).then(v => { fin = true; value = v; }, e => { fin = true; error = e; });
    for (let n = 0; n < 4000 && !fin; n++) {
      await h.settle();
      if (fin) break;
      if (tick) await tick(h);
      await h.advance(100);
    }
    if (!fin) h.errors.push(new Error('the run did not end'));
    if (error) h.errors.push(error);
    return value;
  };
  h.out = id => el(id).innerHTML;
  h.ofKind = k => h.calls.filter(c => c.kind === k);
  h.camCalls = re => h.calls.filter(c => c.kind === 'cam' && re.test(c.path));
  // After the session's cancel, nothing at all went to the machine's server as a command.
  h.nothingAfterCancel = () => {
    const at = h.calls.findIndex(c => c.kind === 'cam' && /\/cancel$/.test(c.path));
    return at >= 0 && h.calls.slice(at + 1).every(c => c.kind !== 'api' && c.kind !== 'wait');
  };
  return h;
}
const B1 = 'vcalB1Out', B2 = 'vcalB2Out';
const plain = s => String(s).replace(/<[^>]*>/g, '');

// ---------------------------------- the Persian tables ----------------------------------
{
  const h = harness();
  const keys = h.page('Object.keys(VISION_FA)');
  const missing = REASONS.filter(r => !keys.includes(r));
  report('VISION_FA has an entry for every id in vision_session.REASONS', missing.length === 0, missing.join(', '));
  const pageOnly = ['stop_pressed', 'cancelled', 'declined', 'not_ready', 'server_silent', 'move_timeout', 'disarmed', 'refused', 'bad_plan',
    'plan_outside_envelope', 'bad_input', 'ask_generic', 'offsets_unusable', 'offsets_refused', 'offsets_silent', 'move_not_reached'];
  report('VISION_FA has an entry for every reason the page makes itself', pageOnly.every(r => keys.includes(r)), pageOnly.filter(r => !keys.includes(r)).join(', '));
  const codes = PS_CODES.concat(['run_busy']);
  const codeKeys = h.page('Object.keys(VCAL_CODE_FA)');
  report('VCAL_CODE_FA has Persian for run_busy and every code webui-server.ps1 refuses with', codes.every(c => codeKeys.includes(c)) && PS_CODES.length >= 1,
    `missing ${codes.filter(c => !codeKeys.includes(c)).join(', ')}; codes found ${PS_CODES.join(', ')}`);
  const ids = [...new Set(CHECK_IDS.concat(verdictLiterals))];
  const unnamed = ids.filter(id => !h.page(`vcalCheckEntry(${JSON.stringify(id)}) !== null`));
  report('every verdict check of vision_session has a Persian name and remedy here', unnamed.length === 0, unnamed.join(', '));
  report('the per-nozzle checks are named by pattern (axis_rms_um_N, angles_N)',
    plain(h.page('vcalCheckName("axis_rms_um_3")')).includes('نازل ۳') && plain(h.page('vcalCheckName("angles_12")')).includes('نازل ۱۲'));
  // Every message, with nothing in its detail and in each context: words, never "undefined".
  const bad = [];
  for (const k of keys) for (const ctx of [undefined, 'ask', 'mid', 'check']) {
    const s = h.page(`VISION_FA[${JSON.stringify(k)}]({}, ${JSON.stringify(ctx)})`);
    if (typeof s !== 'string' || s.length < 10 || /undefined|NaN|\[object|null/.test(s)) bad.push(`${k}/${ctx}: ${String(s).slice(0, 60)}`);
  }
  report('every VISION_FA message with an empty detail reads as words: no undefined, NaN, null or [object', bad.length === 0, bad.slice(0, 4).join(' | '));
  // Every detail value from outside is escaped: a hostile string in every field never becomes markup,
  // and a string where a number belongs is «نامعلوم», not printed.
  const evil = '<img src=x onerror=alert(1)>';
  const fields = ['cam', 'serial', 'cal_serial', 'fmt', 'param', 'path', 'id', 'kind', 'pkg', 'error', 'why', 'k', 'n', 'x', 'y', 'd', 'age', 't', 'spread',
    'w', 'h', 'cw', 'ch', 'min', 'max', 'e', 'a', 'b', 'L', 'W', 'pL', 'pW', 'lim', 'value', 'limit', 'unit', 'check', 'level', 'session_id', 'field',
    'scale_x', 'scale_y', 'pitch_mm', 'u', 'v', 'half_mm', 'min_half_mm', 'px', 'py', 'tol_mm', 'done', 'total', 'rms_um', 'lim_um', 'off_plate', 'dx', 'dy', 'hx', 'hy', 'code',
    // block 3's details
    'what', 'tol', 'z_mm', 'r_px', 'r0_px', 'moved_px', 'rel', 'got', 'want', 'waited', 'owed', 'net', 'slack', 'nozzles', 'frame', 'calib', 'nozzle', 'stage',
    // detect_tip_why's codes and settle_cause (vision_core)
    'cause', 'frames', 'best', 'sat_frac', 'range_dn', 'r_in', 'r_out', 'edge_w_px', 'dr_rel', 'soft_rel'];
  const hostile = Object.fromEntries(fields.map(f => [f, evil]));
  const leaks = [];
  for (const k of keys) for (const ctx of [undefined, 'ask', 'mid']) {
    const s = h.page(`VISION_FA[${JSON.stringify(k)}](${JSON.stringify(hostile)}, ${JSON.stringify(ctx)})`);
    if (s.includes('<img') || /undefined|NaN/.test(s)) leaks.push(`${k}/${ctx}`);
  }
  report('a hostile string in every detail field is escaped in every VISION_FA message', leaks.length === 0, leaks.slice(0, 6).join(', '));
  report('a reason the page has no text for is still worded (escaped), never dropped',
    !h.page(`visionFa({ reason: ${JSON.stringify(evil)}, detail: {} })`).includes('<img') && h.page('visionFa({ reason: "zzz_new", detail: {} })').includes('zzz_new'));
  // Numbers: Persian digits in .num, the decimal point '٫', and a minus that stays in front.
  report('numbers are Persian digits in .num, with ٫ and a leading minus',
    h.page('vcalN(-12.345, 2)') === '<span class="num">‎−۱۲٫۳۵</span>' && h.page('vcalN(null)') === 'نامعلوم' && h.page('vcalN("3")') === 'نامعلوم'
      && h.page('vcalN(true)') === 'نامعلوم' && h.page('vcalN(7)') === '<span class="num">۷</span>');
  report('camera_stale with no frame since start says so instead of «null ثانیه»', plain(h.page('VISION_FA.camera_stale({ cam: "bottom", age: null })')).includes('هیچ تصویری'));
  report('not_settled with spread null words it as unknown', plain(h.page('VISION_FA.not_settled({ t: 2.5, spread: null })')).includes('نامعلوم'));
  report('plan_outside_limits names the step, the target and the shift', (() => {
    const s = plain(h.page('VISION_FA.plan_outside_limits({ k: 17, x: 301.25, y: 40, d: 1.3 })'));
    return s.includes('۱۷') && s.includes('۳۰۱٫۲۵۰') && s.includes('۱٫۳') && s.includes('هیچ حرکتی شروع نشد');
  })());
  report('fit_residual: the residual template for a residual, the check\'s own name for anything else, and «فعال کن» only for warn', (() => {
    const a = plain(h.page('VISION_FA.fit_residual({ check: "intrinsic_rms_um", level: "fail", x: 3.2, lim: 2 })'));
    const b = plain(h.page('VISION_FA.fit_residual({ check: "n_poses", level: "warn", value: 12, limit: 20, unit: "count" })'));
    return a.includes('خطای برازش') && a.includes('۳٫۲۰') && !a.includes('فعال کن') && b.includes('تعداد توقف‌های اندازه‌گیری‌شده') && b.includes('فعال کن') && !b.includes('خطای برازش');
  })());
  report('the tip_not_found ask text asks for «ادامه»; its abort text does not', plain(h.page('VISION_FA.tip_not_found({ n: 1 }, "ask")')).includes('«ادامه»')
    && !plain(h.page('VISION_FA.tip_not_found({ n: 1, k: 4, why: "did_not_follow", moved_px: 0.3 })')).includes('«ادامه»'));
  // detect_tip_why's codes (vision_core) and settle_cause's causes: the words say which check found nothing, or why the frames
  // disagree, with the figures the service gave, and the remedy fits the cause. A spread that is the detector changing its mind
  // must not be called a vibration.
  report('tip_not_found: each why code of detect_tip_why is worded with its own figures, and saturated / unfocused / ambiguous have their own remedy', (() => {
    const t = (d) => plain(h.page(`VISION_FA.tip_not_found(${JSON.stringify(Object.assign({ n: 1 }, d))})`));
    const generic = 'نوک را وسط تصویر بیاورید، چراغ پایین را روشن کنید';
    const sat = t({ why: 'saturated', sat_frac: 0.83 }), flat = t({ why: 'flat', range_dn: 10 }), edge = t({ why: 'touches_edge' });
    const noc = t({ why: 'no_circle' }), noe = t({ why: 'no_edge' }), nr = t({ why: 'not_round', best: { rel: 0.081 } });
    const amb = t({ why: 'ambiguous', r_in: 59, r_out: 161.1 }), con = t({ why: 'contrast' }), none = t({});
    return sat.includes('اشباع') && sat.includes('۸۳٪') && !sat.includes(generic) && sat.includes('نور چراغ پایین را کم کنید')
      && flat.includes('یکنواخت') && flat.includes('۱۰') && flat.includes(generic) && edge.includes('بریده') && noc.includes('شکل گردی')
      && noe.includes('لبه') && noe.includes('Z') && !noe.includes(generic) && nr.includes('۸٫۱٪') && nr.includes('حد ۳٪') && nr.includes('Z') && !nr.includes(generic)
      && amb.includes('۵۹٫۰') && amb.includes('۱۶۱٫۱') && amb.includes('معلوم نیست کدام نوک') && !amb.includes(generic)
      && con.includes('نویز') && none.includes(generic) && !none.includes('اشباع');
  })());
  report('not_settled: candidate says it is not vibration and names the radii; soft_edge says the edge is soft; moving keeps the vibration advice; no cause keeps the old text', (() => {
    const t = (d) => plain(h.page(`VISION_FA.not_settled(${JSON.stringify(Object.assign({ t: 2.6, spread: 14.8, tol: 0.15 }, d))})`));
    const cand = t({ cause: 'candidate', frames: [{ r_px: 19.2 }, { r_px: 125.4 }, { r_px: 125.9 }] });
    const soft = t({ cause: 'soft_edge', spread: 0.4, frames: [{ edge_w_px: 20 }, { edge_w_px: 21 }, { edge_w_px: 22 }] });
    const mov = t({ cause: 'moving', spread: 0.6 }), und = t({ cause: 'undecided', spread: 0.2 }), old = t({});
    const shake = 'چیزی روی دستگاه می‌لرزد';
    return cand.includes('۱۴٫۸۰ px') && cand.includes('این لرزش نیست') && cand.includes('۱۹٫۲') && cand.includes('۱۲۵٫۹') && !cand.includes(shake) && cand.includes('Z')
      && soft.includes('لبه‌ی نوک نرم است') && soft.includes('۲۱٫۰') && soft.includes('اگر با لبه‌ی تیز هم ثابت نشد') && soft.includes('Z')
      && mov.includes('لبه‌ی تیز') && mov.includes(shake) && mov.includes('سطح ۱') && !mov.includes('این لرزش نیست')
      && und.includes('نویز است یا حرکتی کوچک') && und.includes('Z')
      && old.includes(shake) && old.includes('سطح ۱') && !old.includes('این لرزش نیست');
  })());
  // The Studio's CV badge: with the live check blind (threshold 45), tip_seen says why - or that the tip IS in view.
  report('vcalCvBadgeFa: no tip_seen keeps the old words; a tip in view says so with its radius and that this check sees only dark tips; each why code has its own words', (() => {
    const b = (o) => h.page(`vcalCvBadgeFa(${JSON.stringify(o)})`);
    const old = 'CV: در جستجوی دایره نوک نازل...';
    return b({}) === old && b(null) === old && b({ tip_seen: null }) === old && b({ tip_seen: 'x' }) === old
      && b({ tip_seen: { found: true, r_px: 58.7 } }).includes('شعاع ۵۹ px') && b({ tip_seen: { found: true, r_px: 58.7 } }).includes('فقط نوک تیره‌تر از ۴۵')
      && b({ tip_seen: { found: true } }).includes('نوک در تصویر هست') && !b({ tip_seen: { found: true } }).includes('شعاع')
      && b({ tip_seen: { found: false, why: 'saturated' } }).includes('اشباع') && b({ tip_seen: { found: false, why: 'flat' } }).includes('یکنواخت')
      && b({ tip_seen: { found: false, why: 'touches_edge' } }).includes('لبه') && b({ tip_seen: { found: false, why: 'no_circle' } }).includes('شکل گردی')
      && ['no_edge', 'not_round', 'contrast', 'ambiguous'].every(w => b({ tip_seen: { found: false, why: w } }).includes('بیرون از فوکوس'))
      && b({ tip_seen: { found: false, why: '<img src=x>' } }) === old && !b({ tip_seen: { found: true, r_px: '<b>' } }).includes('<b>');
  })());
  report('a refusal with code run_busy is worded by its code; one without, by translateRefusal', (() => {
    const a = h.page('VISION_FA.refused({ error: "Production run in progress", code: "run_busy" })');
    const b = h.page('VISION_FA.refused({ error: "Target X=1 Y=2 is outside the soft limits" })');
    return a.startsWith(h.page('VCAL_CODE_FA.run_busy')) && b.includes('TR[Target X=1 Y=2 is outside the soft limits]');
  })());
  // Merge with the production-cycle track: the server's actuator refusals now carry a code (stop_pending, stop_halted, z_down_*,
  // nozzle_down_board, ...) that this block's table does not word, and the page's translateRefusal(msg, code) words by the code
  // first. The block's fallback hands it the code; before, only the text, which some of those refusals have no Persian rule for.
  report('a refusal with a code VCAL_CODE_FA does not word (stop_halted) goes to translateRefusal with its code', (() => {
    h.page('globalThis.__trKeep = translateRefusal; translateRefusal = (m, c) => "TR[" + m + "|" + c + "]";');
    const a = h.page('VISION_FA.refused({ error: "A STOP halted the machine until ARM", code: "stop_halted" })');
    h.page('translateRefusal = globalThis.__trKeep;');
    return !h.page('Object.keys(VCAL_CODE_FA)').includes('stop_halted') && a.includes('TR[A STOP halted the machine until ARM|stop_halted]');
  })());
  // Python's round(x, 3) for the plan_outside_limits detail, ties to even.
  report('vcalRound is Python\'s round(): an exact tie goes to even',
    h.page('[vcalRound(300.0625, 3), vcalRound(300.1875, 3), vcalRound(0.0625, 3), vcalRound(-2.5, 0), vcalRound(1.0005, 3), vcalRound(12.34567, 3)].join()') === '300.062,300.188,0.062,-2,1,12.346');
}

// C6 review: the Z-scale refusal, a tip that does not turn (B3's words, and the old R text where B3's fields are absent),
// and the nozzle_no_offset remedy, which points at the nozzle wizard and never at a factory value.
{
  const hz = harness();
  const z = plain(hz.page('VISION_FA.z_scale_unknown({ n: 1, why: "no_z_cfg" })'));
  const rb = plain(hz.page('VISION_FA.r_not_turned({ n: 1, fit: "mean", tip_spread_um: 1.25, floor_um: 3 })'));
  const r3 = plain(hz.page('VISION_FA.r_not_turned({ n: 3, fit: "mean", tip_spread_um: 1.25, floor_um: 3 })'));
  const old = plain(hz.page('VISION_FA.r_not_turned({ n: 2, d: 0.4, e: 60 })'));
  const nz = plain(hz.page('VISION_FA.nozzle_no_offset({ n: 4, calib: true, frame: "nozzle_1" })'));
  report('z_scale_unknown says the server sent no Z scale, that the depths are unknown and no move started, with what to check',
    z.includes('مقیاس Z') && z.includes('هیچ حرکتی شروع نشد') && !/undefined|NaN|null|\[object/.test(z), z);
  report('r_not_turned for nozzle 1 says the tip moved too little or made no circle, gives the floor, and that nozzle 1 stops the run while it is down',
    rb.includes('نوک نازل ۱ در هشت زاویه') && rb.includes('۱٫۲۵') && rb.includes('۳٫۰') && rb.includes('نازل ۱ مرجع است') && rb.includes('نازل هنوز پایین است')
      && !/undefined|NaN|null|\[object/.test(rb), rb);
  report('r_not_turned for a nozzle other than 1 says it is set aside and the run goes on, and never calls it the reference',
    r3.includes('نوک نازل ۳') && r3.includes('کنار گذاشته می‌شود') && !r3.includes('مرجع') && !/undefined|NaN|null|\[object/.test(r3), r3);
  report('r_not_turned without B3\'s fields keeps the old R text (nozzle 2 did not turn)', old.includes('نازل ۲ نچرخید') && !/undefined|NaN|null|\[object/.test(old), old);
  report('nozzle_no_offset points at the nozzle wizard (nozzle 1 centred first), and says the factory value is not measured and not used',
    nz.includes('مرکز کردن نازل ۱') && nz.includes('مقدار کارخانه') && !/مقدار کارخانه را|از مقدار کارخانه استفاده/.test(nz), nz);
}

// --------------------------- vcalCheckLimits: the twin of check_plan_limits ---------------------------
// Fixtures computed by vision_session.check_plan_limits (python3 -I, numpy and cv2 stubbed), 2026-10-20.
const LIMIT_FIXTURES = JSON.parse(String.raw`[{"name": "all inside", "steps": [{"op": "moveto", "x": 10, "y": 10, "i": 0}, {"op": "measure", "i": 1}, {"op": "moveto", "x": 290, "y": 240, "i": 2}], "limits": {"x_min_safe_mm": 0, "x_max_safe_mm": 300, "y_min_safe_mm": 0, "y_max_safe_mm": 250}, "start": [100, 80], "from": 0, "expect": null}, {"name": "one outside x max", "steps": [{"op": "moveto", "x": 10, "y": 10, "i": 0}, {"op": "moveto", "x": 301.25, "y": 40, "i": 1}], "limits": {"x_min_safe_mm": 0, "x_max_safe_mm": 300, "y_min_safe_mm": 0, "y_max_safe_mm": 250}, "start": [100, 80], "from": 0, "expect": {"reason": "plan_outside_limits", "detail": {"k": 2, "x": 301.25, "y": 40.0, "d": 1.3, "start": [100.0, 80.0]}}}, {"name": "worst decides d", "steps": [{"op": "moveto", "x": -0.4, "y": 10, "i": 0}, {"op": "moveto", "x": 10, "y": 252.33, "i": 1}, {"op": "moveto", "x": 305.01, "y": 10, "i": 2}], "limits": {"x_min_safe_mm": 0, "x_max_safe_mm": 300, "y_min_safe_mm": 0, "y_max_safe_mm": 250}, "start": [100, 80], "from": 0, "expect": {"reason": "plan_outside_limits", "detail": {"k": 1, "x": -0.4, "y": 10.0, "d": 5.1, "start": [100.0, 80.0]}}}, {"name": "negative y", "steps": [{"op": "moveto", "x": 10, "y": -3.2, "i": 0}], "limits": {"x_min_safe_mm": 0, "x_max_safe_mm": 300, "y_min_safe_mm": 0, "y_max_safe_mm": 250}, "start": [100, 80], "from": 0, "expect": {"reason": "plan_outside_limits", "detail": {"k": 1, "x": 10.0, "y": -3.2, "d": 3.2, "start": [100.0, 80.0]}}}, {"name": "from_index skips earlier", "steps": [{"op": "moveto", "x": 400, "y": 10, "i": 0}, {"op": "moveto", "x": 10, "y": 10, "i": 1}, {"op": "moveto", "x": 10, "y": 260, "i": 2}], "limits": {"x_min_safe_mm": 0, "x_max_safe_mm": 300, "y_min_safe_mm": 0, "y_max_safe_mm": 250}, "start": [100, 80], "from": 1, "expect": {"reason": "plan_outside_limits", "detail": {"k": 3, "x": 10.0, "y": 260.0, "d": 10.0, "start": [100.0, 80.0]}}}, {"name": "string x", "steps": [{"op": "moveto", "x": "12", "y": 10, "i": 0}], "limits": {"x_min_safe_mm": 0, "x_max_safe_mm": 300, "y_min_safe_mm": 0, "y_max_safe_mm": 250}, "start": [100, 80], "from": 0, "expect": {"reason": "plan_outside_limits", "detail": {"k": 1, "x": "12", "y": 10, "d": null, "start": [100.0, 80.0], "why": "not_a_number"}}}, {"name": "boolean y", "steps": [{"op": "moveto", "x": 12, "y": true, "i": 0}], "limits": {"x_min_safe_mm": 0, "x_max_safe_mm": 300, "y_min_safe_mm": 0, "y_max_safe_mm": 250}, "start": [100, 80], "from": 0, "expect": {"reason": "plan_outside_limits", "detail": {"k": 1, "x": 12, "y": true, "d": null, "start": [100.0, 80.0], "why": "not_a_number"}}}, {"name": "null x", "steps": [{"op": "moveto", "x": null, "y": 10, "i": 0}], "limits": {"x_min_safe_mm": 0, "x_max_safe_mm": 300, "y_min_safe_mm": 0, "y_max_safe_mm": 250}, "start": [100, 80], "from": 0, "expect": {"reason": "plan_outside_limits", "detail": {"k": 1, "x": null, "y": 10, "d": null, "start": [100.0, 80.0], "why": "not_a_number"}}}, {"name": "missing limits", "steps": [{"op": "moveto", "x": 10, "y": 10, "i": 0}], "limits": null, "start": [100, 80], "from": 0, "expect": {"reason": "plan_outside_limits", "detail": {"k": null, "x": null, "y": null, "d": null, "start": [100.0, 80.0], "why": "no_limits"}}}, {"name": "inverted limits", "steps": [{"op": "moveto", "x": 10, "y": 10, "i": 0}], "limits": {"x_min_safe_mm": 300, "x_max_safe_mm": 0, "y_min_safe_mm": 0, "y_max_safe_mm": 250}, "start": [100, 80], "from": 0, "expect": {"reason": "plan_outside_limits", "detail": {"k": null, "x": null, "y": null, "d": null, "start": [100.0, 80.0], "why": "no_limits"}}}, {"name": "string limit", "steps": [{"op": "moveto", "x": 10, "y": 10, "i": 0}], "limits": {"x_min_safe_mm": "0", "x_max_safe_mm": 300, "y_min_safe_mm": 0, "y_max_safe_mm": 250}, "start": [100, 80], "from": 0, "expect": {"reason": "plan_outside_limits", "detail": {"k": null, "x": null, "y": null, "d": null, "start": [100.0, 80.0], "why": "no_limits"}}}, {"name": "no start", "steps": [{"op": "moveto", "x": 10, "y": 10, "i": 0}], "limits": {"x_min_safe_mm": 0, "x_max_safe_mm": 300, "y_min_safe_mm": 0, "y_max_safe_mm": 250}, "start": null, "from": 0, "expect": {"reason": "plan_outside_limits", "detail": {"k": null, "x": null, "y": null, "d": null, "start": null, "why": "no_start"}}}, {"name": "op without i uses its place", "steps": [{"op": "wait", "ms": 5, "i": 0}, {"op": "moveto", "x": 10, "y": 10}, {"op": "moveto", "x": 10, "y": 251}], "limits": {"x_min_safe_mm": 0, "x_max_safe_mm": 300, "y_min_safe_mm": 0, "y_max_safe_mm": 250}, "start": [100, 80], "from": 0, "expect": {"reason": "plan_outside_limits", "detail": {"k": 3, "x": 10.0, "y": 251.0, "d": 1.0, "start": [100.0, 80.0]}}}, {"name": "exact tie rounds to even", "steps": [{"op": "moveto", "x": 300.0625, "y": 10, "i": 0}], "limits": {"x_min_safe_mm": 0, "x_max_safe_mm": 300, "y_min_safe_mm": 0, "y_max_safe_mm": 250}, "start": [100, 80], "from": 0, "expect": {"reason": "plan_outside_limits", "detail": {"k": 1, "x": 300.062, "y": 10.0, "d": 0.1, "start": [100.0, 80.0]}}}, {"name": "exact tie rounds to even, odd case", "steps": [{"op": "moveto", "x": 300.1875, "y": 249.0, "i": 0}], "limits": {"x_min_safe_mm": 0, "x_max_safe_mm": 300, "y_min_safe_mm": 0, "y_max_safe_mm": 250}, "start": [100, 80], "from": 0, "expect": {"reason": "plan_outside_limits", "detail": {"k": 1, "x": 300.188, "y": 249.0, "d": 0.2, "start": [100.0, 80.0]}}}, {"name": "0.1 over is d 0.1", "steps": [{"op": "moveto", "x": 300.1, "y": 10, "i": 0}], "limits": {"x_min_safe_mm": 0, "x_max_safe_mm": 300, "y_min_safe_mm": 0, "y_max_safe_mm": 250}, "start": [100, 80], "from": 0, "expect": {"reason": "plan_outside_limits", "detail": {"k": 1, "x": 300.1, "y": 10.0, "d": 0.1, "start": [100.0, 80.0]}}}, {"name": "non-dict ops skipped", "steps": [7, "x", null, {"op": "moveto", "x": 10, "y": 10, "i": 3}, {"op": "z", "mm": 9, "i": 4}], "limits": {"x_min_safe_mm": 0, "x_max_safe_mm": 300, "y_min_safe_mm": 0, "y_max_safe_mm": 250}, "start": [100, 80], "from": 0, "expect": null}, {"name": "empty plan", "steps": [], "limits": {"x_min_safe_mm": 0, "x_max_safe_mm": 300, "y_min_safe_mm": 0, "y_max_safe_mm": 250}, "start": [100, 80], "from": 0, "expect": null}, {"name": "float limits", "steps": [{"op": "moveto", "x": 12.34567, "y": 99.99999, "i": 0}], "limits": {"x_min_safe_mm": 12.5, "x_max_safe_mm": 150.25, "y_min_safe_mm": -5.5, "y_max_safe_mm": 99.75}, "start": [50, 50], "from": 0, "expect": {"reason": "plan_outside_limits", "detail": {"k": 1, "x": 12.346, "y": 100.0, "d": 0.3, "start": [50.0, 50.0]}}}]`);
{
  const h = harness();
  const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
  const diffs = LIMIT_FIXTURES.filter(f => !same(h.page(`vcalCheckLimits(${JSON.stringify(f.steps)}, ${JSON.stringify(f.limits)}, ${JSON.stringify(f.start)}, ${f.from})`), f.expect))
    .map(f => `${f.name}: ${JSON.stringify(h.page(`vcalCheckLimits(${JSON.stringify(f.steps)}, ${JSON.stringify(f.limits)}, ${JSON.stringify(f.start)}, ${f.from})`))}`);
  report(`vcalCheckLimits gives what vision_session.check_plan_limits gives, on ${LIMIT_FIXTURES.length} fixtures`, diffs.length === 0, diffs.slice(0, 3).join(' | '));
  // The fixtures again, from the Python of this checkout when an interpreter is at hand: a change to
  // check_plan_limits that the page has not followed fails here.
  const script = 'import sys, types, json; sys.path.insert(0, sys.argv[1]); sys.modules["numpy"] = types.ModuleType("numpy"); '
    + 'sys.modules["cv2"] = types.ModuleType("cv2"); import vision_session as v; fx = json.load(sys.stdin); '
    + 'print(json.dumps([v.check_plan_limits(f["steps"], f["limits"], f["start"], f["from"]) for f in fx]))';
  let live = null, tried = [];
  for (const [exe, pre] of [['python3', []], ['python', []], ['py', ['-3']]]) {
    const r = spawnSync(exe, [...pre, '-I', '-c', script, root], { input: JSON.stringify(LIMIT_FIXTURES), encoding: 'utf8', timeout: 60000 });
    tried.push(exe);
    if (r.status === 0 && r.stdout.trim().startsWith('[')) { live = JSON.parse(r.stdout); break; }
  }
  if (live) {
    const stale = LIMIT_FIXTURES.filter((f, i) => !same(live[i], f.expect)).map(f => f.name);
    report('the fixtures are what this checkout\'s check_plan_limits gives (run live)', stale.length === 0, stale.join(', '));
  } else {
    console.log(`    (no Python could import vision_session here (${tried.join(', ')}): the fixtures were checked, not recomputed)`);
  }
}

// ------------------------------- the status sent with every call -------------------------------
{
  const h = harness();
  const s = h.page(`vcalStatusSubset(${JSON.stringify(Object.assign(baseStatus(), { z_unhomed: 3, secret: 1 }))})`);
  report('the status subset is plan0201 5.1\'s keys and z_cfg.z_pulses_per_mm, nothing else',
    JSON.stringify(Object.keys(s).sort()) === JSON.stringify(['armed', 'datum_id', 'datum_source', 'limits', 'nozzle_count', 'r_steps', 'rotations', 'x', 'y', 'z_cfg', 'z_heights', 'z_homed', 'z_unhomed'].sort())
      && JSON.stringify(s.z_cfg) === '{"z_pulses_per_mm":100}', JSON.stringify(Object.keys(s)));
  report('a z_unhomed that PowerShell wrote as one number goes as a list', JSON.stringify(s.z_unhomed) === '[3]', JSON.stringify(s.z_unhomed));
  // The deepest Z the server will send goes to the camera service for the automatic focus ONLY (it cuts the window's bottom at it): the status the real
  // server sends has z_max_down_mm, and no other kind's call, and no sample's, carries it.
  const zl = x => JSON.stringify(h.page(`vcalStatusSubset(${JSON.stringify(Object.assign(baseStatus(), x))}, true).z_cfg`));
  report('z_cfg.z_max_down_mm goes with a focus begin only: with the flag it is a number in z_cfg beside the scale; without it (every other kind, every sample) it is not sent; text, 0, negative and missing are not sent',
    zl({}) === '{"z_pulses_per_mm":100,"z_max_down_mm":42}' && zl({ z_cfg: { z_pulses_per_mm: 100, z_max_down_mm: 'x' } }) === '{"z_pulses_per_mm":100}' && zl({ z_cfg: { z_pulses_per_mm: 100, z_max_down_mm: 0 } }) === '{"z_pulses_per_mm":100}'
      && zl({ z_cfg: { z_pulses_per_mm: 100, z_max_down_mm: -3 } }) === '{"z_pulses_per_mm":100}' && zl({ z_cfg: { z_pulses_per_mm: 100 } }) === '{"z_pulses_per_mm":100}'
      && JSON.stringify(s.z_cfg) === '{"z_pulses_per_mm":100}' && JSON.stringify(h.page(`vcalStatusSubset(${JSON.stringify(baseStatus())}, false).z_cfg`)) === '{"z_pulses_per_mm":100}', zl({}));
}

// --------------------------------- a clean plate run (block 1) ---------------------------------
{
  // The bootstrap's last measure re-plans the grid (replace_remaining), square on a slightly turned
  // plate and inside the confirmed ±H, as plan_plate does with A_est.
  const plan = platePlan(100, 80, [3]);
  const bootLast = plan.filter(o => o.op === 'measure')[4].i;
  const H = 11.52, a = 2 * Math.PI / 180;
  const grid = serpentine(1, 5).map(([x, y]) => [x * Math.cos(a) - y * Math.sin(a), x * Math.sin(a) + y * Math.cos(a)]);
  const m = Math.max(...grid.flat().map(Math.abs));
  const replan = number(plan.slice(0, bootLast + 1).concat(stopsOps(100, 80, [[0, 0], ...grid.map(([x, y]) => [x * H / m, y * H / m]), [0, 0]], 'dots', 'top').slice(1)))
    .slice(bootLast + 1);
  const h = harness({
    status: { z_heights: Object.assign(baseStatus().z_heights, { z_3: 150 }) },
    plan, sample: i => (i === bootLast ? { ok: true, replace_remaining: replan, live: { stage: 'grid', pose: 5, poses: 31, done: false, n_dots: 61 } } : null),
  });
  const result = await h.run('vcalPlate()');
  const apis = h.ofKind('api').map(c => c.path);
  const begin = h.camCalls(/^\/session\/begin$/)[0];
  report('plate run: it ends stored and the executor is free again', result === true && h.page('VCAL.busy') === false && h.page('VCAL.sessionId') === null, `${result}, ${h.errors.map(e => e.message).join(' | ')}`);
  report('plate run: begin carries kind, the form\'s params, the status subset and calib',
    begin && begin.body.kind === 'plate' && JSON.stringify(begin.body.params) === '{"pitch_mm":3,"plate_mm":36,"pitch_tol_um":2,"grid_n":5,"z_ms_per_mm":100}'
      && begin.body.status.x === 100 && begin.body.status.z_cfg.z_pulses_per_mm === 100 && !('gantry_cfg' in begin.body.status) && begin.body.calib.offset_frame === 'nozzle_1',
    begin && JSON.stringify(begin.body.params));
  const confirmAt = h.calls.findIndex(c => c.kind === 'confirm');
  report('plate run: one confirm, before any command to the machine', h.confirms.length === 1 && h.calls.slice(0, confirmAt).every(c => c.kind !== 'api'));
  const ct = h.confirms[0] || '';
  report('plate run: the confirm states moves, span, the Z raise, R, the lamp, the measurements, the speed and the residuals, and ends «دست روی E-Stop؟»',
    ct.endsWith('دست روی E-Stop؟') && ct.includes('۳۰ بار') && ct.includes('±۱۱٫۵۲') && ct.includes('نازل‌های ۳') && ct.includes('هیچ نازلی نمی‌چرخد')
      && ct.includes('چراغ بالا') && ct.includes('۳۱ اندازه‌گیری') && ct.includes('سطح ۱') && ct.includes('EDM') && ct.includes('Y1/Y2') && !/undefined|NaN/.test(ct), ct.slice(0, 200));
  const expected = h.page('VCAL.log.length') >= 0 ? (() => {
    const ops = plan.slice(0, bootLast + 1).concat(replan);
    return ops.filter(o => ['moveto', 'z', 'light'].includes(o.op)).map(o => o.op === 'moveto' ? `/api/moveto?x=${o.x.toFixed(4)}&y=${o.y.toFixed(4)}`
      : o.op === 'z' ? `/api/head/z-to?nozzle=${o.nozzle}&mm=${o.mm.toFixed(4)}` : `/api/camera/light?cam=${o.cam}&state=${o.state}`);
  })() : [];
  report('plate run: the commands are exactly the plan\'s, re-plan included, in order', JSON.stringify(apis) === JSON.stringify(expected), `${apis.length} vs ${expected.length}: ${apis.slice(0, 3).join(', ')}`);
  const idx = h.calls.map((c, i) => [c, i]);
  const motionOk = idx.filter(([c]) => c.kind === 'api' && /moveto|z-to|head\/r/.test(c.path)).every(([c, i]) => {
    const prev = h.calls.slice(0, i).reverse().find(x => x.kind === 'cam');
    return prev && prev.method === 'GET' && prev.path === '/session/s1';
  });
  report('plate run: GET session/<id> right before every motion command', motionOk);
  report('plate run: every move is followed by waitUntilStopped before anything else', idx.filter(([c]) => c.kind === 'api' && c.path.startsWith('/api/moveto'))
    .every(([, i]) => h.calls[i + 1] && h.calls[i + 1].kind === 'wait'));
  const samples = h.camCalls(/\/sample$/);
  report('plate run: every sample follows a fresh /api/status and names its op', samples.length === 31 && samples.every(s => {
    const i = h.calls.indexOf(s);
    return h.calls[i - 1].kind === 'server' && h.calls[i - 1].path === '/api/status' && Number.isInteger(s.body.i) && s.body.status && s.body.status.datum_id === 'd1';
  }), `${samples.length} samples`);
  const posted = h.ofKind('server').filter(c => c.path.startsWith('/api/topcam/cal'));
  report('plate run: activated, so the top camera\'s bridge is posted once, from cal/active', posted.length === 1 && posted[0].path === '/api/topcam/cal'
    && JSON.stringify(posted[0].body) === JSON.stringify(CAM_PREVIEW), JSON.stringify(posted));
  const out = h.out(B1);
  report('plate run: the result shows the verdict, the key figures, the record, the report-only pulses/mm and the evidence links',
    out.includes('tag ok') && out.includes(RID_TOP) && plain(out).includes('۱۶٫۰۳') && plain(out).includes('فقط گزارش') && out.includes(`${CAM}/api/evidence/image/0123456789abcdef0123`)
      && plain(out).includes('هیچ نازلی پایین نیست') && !plain(out).includes('ممکن است پایین باشد'), plain(out).slice(0, 300));
  report('plate run: the summary tile shows the new top camera record', plain(h.out('vcalSumTop')).includes('µm/px') && h.out('vcalSumBottom') === 'انجام نشده');
  report('plate run: the run and check buttons were disabled during it and enabled after', h.disabledSeen && h.buttons.every(b => b.disabled === false));
  report('plate run: no page error', h.errors.length === 0, h.errors.map(e => e.stack || e.message).join(' | '));
  const fills = h.draws.filter(d => d.set === 'fillStyle' || d.set === 'strokeStyle').map(d => d.value);
  report('plate run: the canvas is drawn in the page\'s tokens, read through getComputedStyle', fills.length > 10 && fills.every(v => Object.values(TOKENS).includes(v)),
    [...new Set(fills)].join(', '));
}
// The plate plan's raise of nozzle 3 put it at 0 in the commands; the run's last line said so.
{
  const h = harness({ noComputedStyle: true });
  await h.run('vcalPlate()');
  report('without getComputedStyle nothing is drawn (no colour is made up)', h.draws.length === 0, `${h.draws.length} draw calls`);
  report('a run ends with the nozzles\' Z beliefs', plain(h.out(B1)).includes('هیچ نازلی پایین نیست'));
}

// ------------------------- the tip grid run (block 2), with its ask step -------------------------
// The camera service is tipSession: what TipGridSession answers, so the jog at the ask moves the
// session's start and its re-plan is laid out from there - the case the page's envelope must follow.
{
  const first = tipPlan(100, 80).find(o => o.op === 'measure');
  const sess = tipSession(100, 80, i => i === first.i && sess.asks === 0);
  const h = harness({
    status: { z_heights: Object.assign(baseStatus().z_heights, { z_1: 230 }) },
    plan: () => sess.steps, envelope: { nozzle_down: { nozzle: 1, z_steps: 230, z_mm: 2.3, set_by: 'hand' }, z_unknown: [], z_known: true },
    sample: (i, body) => sess.sample(i, body),
    finish: () => finishAnswer('bottom_map', 'ok', true),
  });
  let askSeen = '', askLog = '', jogged = false;
  const result = await h.run('vcalTipGrid()', async hh => {
    if (hh.page('VCAL.askResolve !== null')) {
      askSeen = hh.out(B2);
      askLog = plain(hh.page('VCAL.log.join("\\n")'));
      if (!jogged) { jogged = true; hh.status.x = 100.5; hh.status.y = 79.75; }   // the operator's jog at the ask
      hh.page('vcalAnswer(true)');
    }
  });
  const ct = h.confirms[0] || '';
  report('tip grid: the confirm says nozzle 1 stays down at its hand-set depth while the gantry moves, and R is not commanded',
    ct.includes('نازل ۱ عمداً پایین می‌ماند') && ct.includes('۲٫۳۰') && ct.includes('هیچ نازلی نمی‌چرخد') && ct.endsWith('دست روی E-Stop؟'));
  report('tip grid: the ask step shows its Persian with «ادامه» (data-motion) and «لغو»', askSeen.includes('«ادامه»') && askSeen.includes('data-motion onclick="vcalAnswer(true)"')
    && askSeen.includes('onclick="vcalAnswer(false)"') && !askSeen.includes('متن سرور'), plain(askSeen).slice(0, 120));
  report('tip grid: at the ask the live line says the tip was NOT found at that stop (not «measured»)',
    askLog.includes('نوک در توقف ۱ پیدا نشد') && askLog.includes('پرسش ۱ از ۳') && !askLog.includes('اندازه‌گیری شد'), askLog.slice(0, 160));
  const moves = h.ofKind('api').filter(c => c.path.startsWith('/api/moveto'));
  report('tip grid: the session moved its start to the jog, and the page followed it: the rest of the plan runs from the new start, as re-planned',
    result === true && sess.moved.length === 1 && moves.length === 28 && moves[0].path === '/api/moveto?x=100.6000&y=79.7500'
      && moves[moves.length - 1].path === '/api/moveto?x=100.5000&y=79.7500',
    `${result}, ${sess.moved.length} start moves, ${moves.length} moves, first ${moves[0] && moves[0].path}: ${plain(h.out(B2)).slice(0, 160)}`);
  report('tip grid: every move after the jog is within the confirmed ±2 mm of the new start', moves.every(c => {
    const m = /x=([^&]+)&y=(.+)$/.exec(c.path);
    return Math.abs(+m[1] - 100.5) <= 2 + 1e-9 && Math.abs(+m[2] - 79.75) <= 2 + 1e-9;
  }));
  const posted = h.ofKind('server').filter(c => c.path.startsWith('/api/topcam/cal'));
  report('tip grid: activated, so the bottom camera\'s bridge goes to ?cam=bottom', posted.length === 1 && posted[0].path === '/api/topcam/cal?cam=bottom'
    && JSON.stringify(posted[0].body) === JSON.stringify(BCAM_PREVIEW), JSON.stringify(posted));
  report('tip grid: the last line says nozzle 1 may still be down, from the commands', plain(h.out(B2)).includes('نازل ۱ ممکن است پایین باشد') && plain(h.out(B2)).includes('۲٫۳۰'));
  report('tip grid: no page error', h.errors.length === 0, h.errors.map(e => e.message).join(' | '));
}
{
  // Two asks, the operator jogging before each: the rejog measure after the first jog does not find
  // the tip either, so the session asks again with the rest of its plan still laid out from its OLD
  // start (on_measure_failure never moves the start). The page must not re-centre on that jog - with
  // it, the old-start plan fell outside the re-centred envelope and the run ended blaming the camera
  // service. After the second jog the tip is found: the start moves there, and the run completes.
  const first = tipPlan(100, 80).find(o => o.op === 'measure');
  const sess = tipSession(100, 80, (i, body, s) => s.asks < 2 && (i === first.i || (s.steps[i] && s.steps[i].rejog)));
  const h = harness({
    status: { z_heights: Object.assign(baseStatus().z_heights, { z_1: 230 }) },
    plan: () => sess.steps, envelope: { nozzle_down: { nozzle: 1, z_steps: 230, z_mm: 2.3, set_by: 'hand' }, z_unknown: [], z_known: true },
    sample: (i, body) => sess.sample(i, body),
    finish: () => finishAnswer('bottom_map', 'ok', true),
  });
  let asks = 0;
  const result = await h.run('vcalTipGrid()', async hh => {
    if (hh.page('VCAL.askResolve !== null')) {
      asks++;
      hh.status.x = round4(hh.status.x + 0.5);   // the operator jogs 0.5 mm in X, as the ask asked him to
      hh.page('vcalAnswer(true)');
    }
  });
  const moves = h.ofKind('api').filter(c => c.path.startsWith('/api/moveto'));
  report('two asks with a jog before each: no wrong abort; the run follows the start only when the session moved it, and completes',
    result === true && asks === 2 && sess.asks === 2 && sess.moved.length === 1 && sess.moved[0].to[0] === 101
      && moves.length === 28 && moves[0].path === '/api/moveto?x=101.1000&y=80.0000' && h.camCalls(/\/cancel$/).length === 0,
    `${result}, ${asks} asks, start moves ${JSON.stringify(sess.moved)}, ${moves.length} moves, first ${moves[0] && moves[0].path}: ${plain(h.out(B2)).slice(0, 200)}`);
}
{
  // live.start_moved that the page cannot vouch for ends the run before anything of the re-plan runs.
  const first = tipPlan(100, 80).find(o => o.op === 'measure');
  for (const [what, mutate, rejogIt] of [
    ['a start_moved to somewhere other than the position the page sent', a => { a.live.start_moved.to = [104, 79.75]; return a; }, true],
    ['a start_moved without its to', a => { delete a.live.start_moved.to; return a; }, true],
    ['a start_moved on a measure that was not a rejog', a => a, false],
  ]) {
    const sess = tipSession(100, 80, i => i === first.i && sess.asks === 0);
    const h = harness({
      status: { z_heights: Object.assign(baseStatus().z_heights, { z_1: 230 }) }, start: 'vcalTipGrid()',
      plan: () => sess.steps, envelope: { nozzle_down: { nozzle: 1, z_steps: 230, z_mm: 2.3, set_by: 'hand' }, z_unknown: [], z_known: true },
      sample: (i, body) => {
        if (!rejogIt && i === first.i + 4) {
          // a plain measure answered as if the start had moved
          return { ok: true, live: { stage: 'grid', pose: 3, poses: 28, start_moved: { i, from: [100, 80], to: [body.status.x, body.status.y] } } };
        }
        const a = sess.sample(i, body);
        return a.live && a.live.start_moved ? mutate(a) : a;
      },
    });
    const r = await h.run('vcalTipGrid()', async hh => {
      if (hh.page('VCAL.askResolve !== null')) { hh.status.x = 100.5; hh.status.y = 79.75; hh.page('vcalAnswer(true)'); }
    });
    const s = plain(h.out(B2));
    const at = h.calls.findIndex(c => c.kind === 'cam' && /\/cancel$/.test(c.path));
    report(`${what}: bad_plan (start_moved), the session cancelled, nothing after`, r === false && h.nothingAfterCancel() && at > 0
      && s.includes('start_moved') && s.includes('هیچ حرکتی از برنامه‌ی تازه انجام نشد'), `${r}: ${s.slice(0, 160)}`);
  }
}

// ---------------------------------- refused before anything moves ----------------------------------
{
  const plan = platePlan(100, 80);
  report('setup: op 16 of the plate plan is a move', plan[16].op === 'moveto');
  plan[16].x = 312.5;
  const h = harness({ plan });
  const r = await h.run('vcalPlate()');
  report('a move outside the limits at step 17: refused, no command, no confirm, the session cancelled',
    r === false && h.ofKind('api').length === 0 && h.confirms.length === 0 && h.camCalls(/\/cancel$/).length === 1);
  const s = plain(h.out(B1));
  report('... and the Persian names step ۱۷, the target and the shift', s.includes('نقطه‌ی ۱۷') && s.includes('۳۱۲٫۵۰۰') && s.includes('۱۲٫۵') && s.includes('هیچ حرکتی شروع نشد'), s.slice(0, 160));
}
for (const [what, cfg, reason, look] of [
  ['an op the page cannot execute (unknown op)', { plan: number([{ op: 'measure', what: 'dots', cam: 'top', pose: 0 }, { op: 'teleport', x: 1 }]) }, 'bad_plan', 'unknown_op'],
  ['a z op for a nozzle that does not exist', { plan: number([{ op: 'z', nozzle: 13, mm: 0 }, { op: 'measure', what: 'dots', cam: 'top', pose: 0 }]) }, 'bad_plan', 'z_fields'],
  ['ops numbered out of order', { plan: number([{ op: 'measure', what: 'dots', cam: 'top', pose: 0 }, { op: 'moveto', x: 1, y: 1 }]).map((o, k) => Object.assign(o, { i: k ? 5 : 0 })) }, 'bad_plan', 'numbering'],
]) {
  const h = harness(cfg);
  await h.run('vcalPlate()');
  report(`${what}: refused before the confirm, nothing sent`, h.ofKind('api').length === 0 && h.confirms.length === 0 && h.camCalls(/\/cancel$/).length === 1
    && h.out(B1).includes(look), plain(h.out(B1)).slice(0, 120));
}
{
  const h = harness();
  h.page('autoRunning = true');
  await h.run('vcalPlate()');
  report('autoRunning: runner_active, and no begin is sent', h.cam.began === 0 && h.calls.length === 0 && plain(h.out(B1)).includes('اجرای خودکار'));
  h.page('autoRunning = false; stepBusy = Promise.resolve()');
  await h.run('vcalTipGrid()');
  report('a runner step in flight (stepBusy): runner_active too', h.cam.began === 0 && plain(h.out(B2)).includes('اجرای خودکار'));
  h.page('stepBusy = null; handStep = Promise.resolve()');
  await h.run('vcalPlate()');
  report('a hand step in flight (handStep): runner_active too', h.cam.began === 0);
}
{
  // Production-cycle plan step 19: a run the SERVER holds (running, pausing or paused) is the runner too. The plan is refused before it
  // begins, so that nothing is begun on the camera service for a plan whose every motion the server would answer with run_busy.
  const h = harness();
  h.page('prdServerRun = true');
  await h.run('vcalPlate()');
  report('a run the server holds: runner_active, and no begin is sent', h.cam.began === 0 && h.calls.length === 0 && plain(h.out(B1)).includes('اجرای خودکار'),
    plain(h.out(B1)).slice(0, 120));
  await h.run('vcalTipGrid()');
  report('... the tip grid too', h.cam.began === 0 && h.calls.length === 0 && plain(h.out(B2)).includes('اجرای خودکار'));
  h.page('prdServerRun = false');
  await h.run('vcalPlate()');
  report('positive control: the server run over, the plate plan begins again', h.cam.began === 1, `${h.cam.began} begins`);
}
{
  const h = harness();
  h.page('VCAL.busy = true');
  await h.run('vcalTipGrid()');
  report('a plan of this page already running: session_busy, no begin', h.cam.began === 0 && h.calls.length === 0 && plain(h.out(B2)).includes('همین صفحه'));
}
{
  const h = harness({ status: { armed: false } });
  await h.run('vcalPlate()');
  report('not armed: not_ready, no begin, nothing sent', h.cam.began === 0 && h.ofKind('api').length === 0 && plain(h.out(B1)).includes('ARM نیست'));
}
for (const [what, st, word] of [['gantry not enabled', { gantry_enabled: false }, 'گانتری فعال نیست'], ['no datum', { datum_set: false }, 'مرجع (Home) ندارد']]) {
  const h = harness({ status: st });
  await h.run('vcalPlate()');
  const s = plain(h.out(B1));
  report(`${what}: not_ready, no begin, nothing sent, and the line names it`, h.cam.began === 0 && h.ofKind('api').length === 0 && h.calls.filter(c => c.kind === 'cam').length === 0
    && s.includes(word) && !s.includes('ARM نیست'), s.slice(0, 120));
}
{
  // Nozzles of unknown height: those the last head reset did not home (status) and those the
  // session's envelope names. The confirm must say so before anything moves.
  const h = harness({ status: { z_unhomed: [6] }, envelope: { nozzle_down: null, z_unknown: [7], z_known: false }, confirm: false });
  await h.run('vcalPlate()');
  const ct = h.confirms[0] || '';
  report('the confirm names the nozzles of unknown height (status and envelope): «ارتفاع نازل‌های ۶، ۷ معلوم نیست»', ct.includes('ارتفاع نازل‌های ۶، ۷ معلوم نیست') && ct.includes('با چشم ببینید'),
    ct.split('\n').filter(l => l.includes('معلوم نیست')).join(' | '));
  const h2 = harness({ status: { z_homed: false }, confirm: false });
  await h2.run('vcalPlate()');
  report('with no head reset since power-up every nozzle\'s height is unknown, and the confirm says so', (h2.confirms[0] || '').includes('ارتفاع نازل‌های ۱، ۲، ۳، ۴، ۵، ۶، ۷، ۸ معلوم نیست'));
}
{
  const h = harness({ plan: number([{ op: 'z', nozzle: 2, mm: -1 }, { op: 'measure', what: 'dots', cam: 'top', pose: 0 }]) });
  await h.run('vcalPlate()');
  report('a z op with a negative depth: bad_plan (z_fields) before the confirm, nothing sent', h.ofKind('api').length === 0 && h.confirms.length === 0
    && h.out(B1).includes('z_fields') && h.camCalls(/\/cancel$/).length === 1);
}
{
  const h = harness({ confirm: false });
  await h.run('vcalPlate()');
  report('the confirm declined: the session is cancelled and nothing is sent', h.ofKind('api').length === 0 && h.camCalls(/\/cancel$/).length === 1 && plain(h.out(B1)).includes('تأیید نکردید'));
}
{
  const h = harness({ offline: true });
  await h.run('vcalPlate()');
  report('camera service offline at begin: camera_offline, no confirm, nothing sent', h.ofKind('api').length === 0 && h.confirms.length === 0
    && plain(h.out(B1)).includes('سرویس دوربین جواب نمی‌دهد'));
}
{
  const h = harness({ inputs: { vcalZMsPerMm: '50' } });
  await h.run('vcalPlate()');
  report('a Z wait under 100 ms/mm is refused by the form, before any begin', h.cam.began === 0 && plain(h.out(B1)).includes('۱۰۰'));
  const h2 = harness({ inputs: { vcalPitch: '3', vcalPlateMm: '6' } });
  await h2.run('vcalPlate()');
  report('a plate too small for its pitch is refused by the form, before any begin', h2.cam.began === 0 && plain(h2.out(B1)).includes('کوچک است'));
  const h3 = harness();
  h3.page('vcalB1Envelope()');
  report('the run button states the plan: «حدود ۳۱ توقف، تا ±۱۱٫۵ mm» for the 36 mm plate', h3.els.get('vcalB1Env').textContent === 'حدود ۳۱ توقف، تا ±۱۱٫۵ mm', h3.els.get('vcalB1Env').textContent);
  // Block 2: the run button and the warn-note follow the half-span in the form (up to 5 mm), not a
  // fixed «±2 mm» that a raised field would make an understatement.
  const b2 = [];
  for (const [v, btn, note] of [['2', '۲۸ توقف کوچک، تا ±۲ mm', '±۲ mm'], ['3.5', '۲۸ توقف کوچک، تا ±۳٫۵ mm', '±۳٫۵ mm'], ['5', '۲۸ توقف کوچک، تا ±۵ mm', '±۵ mm'],
    ['1.25', '۲۸ توقف کوچک، تا ±۱٫۲۵ mm', '±۱٫۲۵ mm'], ['7', 'نیم‌دامنه را درست کنید', 'نیم‌دامنه‌ای که وارد می‌کنید (حداکثر ±۵ mm)'], ['', 'نیم‌دامنه را درست کنید', 'نیم‌دامنه‌ای که وارد می‌کنید (حداکثر ±۵ mm)']]) {
    const hb = harness({ inputs: { vcalHalf: v } });
    hb.page('vcalB2Envelope()');
    const got = [hb.els.get('vcalB2Env').textContent, hb.els.get('vcalB2Span').textContent];
    if (got[0] !== btn || got[1] !== note) b2.push(`${v}: ${got.join(' / ')}`);
  }
  report('block 2\'s run button and warn-note state the half-span from the form, and ask for a valid one', b2.length === 0, b2.join(' | '));
}
{
  // Another window's session: begin is refused naming it; ⏹ offers to cancel it.
  const h = harness({ begin: () => ({ ok: false, reason: 'session_busy', detail: { session_id: 'other7', kind: 'plate', why: 'another_session', idle_s: 300 } }) });
  await h.run('vcalPlate()');
  report('begin refused (another session): its id is kept for ⏹', h.page('VCAL.foreign && VCAL.foreign.session_id') === 'other7' && h.ofKind('api').length === 0);
  await h.run('vcalAbortClick()');
  report('⏹ with no run of this page: after a confirm, cancels the other session by its id', h.camCalls(/^\/session\/other7\/cancel$/).length === 1 && h.confirms.length === 1
    && h.page('VCAL.foreign') === null);
}

// --------------------------------- ended part-way: nothing more sent ---------------------------------
async function midRun(name, cfg, expectText, more) {
  const h = harness(cfg);
  const r = await h.run(cfg.start || 'vcalPlate()', cfg.tick);
  const s = plain(h.out(cfg.out || B1));
  const ok = r === false && h.nothingAfterCancel() && h.camCalls(/\/cancel$/).length === 1 && s.includes(expectText) && h.page('VCAL.busy') === false && h.errors.length === 0;
  report(name, ok && (!more || more(h, s)), `${r}, cancel ${h.camCalls(/\/cancel$/).length}, after ${h.nothingAfterCancel()}, ${h.errors.map(e => e.message).join('|')}: ${s.slice(0, 160)}`);
  return h;
}
let nWait = 0;
await midRun('waitUntilStopped null mid-plan (no STOP, still armed): move_timeout, cancel, nothing after', {
  wait: async () => (++nWait === 3 ? null : 'default'),
}, 'نایستاد', (h, s) => s.includes('مرحله‌ی') && h.ofKind('wait').length === 3);
nWait = 0;
await midRun('waitUntilStopped null with the machine disarmed: disarmed, cancel, nothing after', {
  wait: async hh => { if (++nWait === 2) { hh.page('machineState.armed = false'); return null; } return 'default'; },
}, 'از ARM خارج شد');
nWait = 0;
await midRun('STOP during a move: stop_pressed, cancel, nothing after', {
  wait: async hh => { if (++nWait === 4) { hh.page('stopCount++'); return null; } return 'default'; },
}, 'STOP', (h, s) => s.includes('متوقف شد'));
await midRun('STOP between two ops (an answer that came back after it): nothing after', {
  api: async (path, hh) => { if (path.startsWith('/api/moveto') && hh.ofKind('api').length === 3) hh.page('stopCount++'); return 'default'; },
}, 'STOP', h => h.ofKind('api').length === 3 && h.ofKind('wait').length === 1);
{
  let n = 0;
  await midRun('⏹ pressed during a move: the run ends after it, cancel, nothing after', {
    wait: async hh => { if (++n === 2) hh.page('vcalAbortClick()'); return 'default'; },
  }, 'لغو برنامه بعد از این حرکت', h => h.ofKind('wait').length === 2 && plain(h.out('vcalAbortOut')).includes('بعد از حرکتی'));
}
{
  // A move is done when its status says stopped AT the point it was sent to. A status read before the controller
  // started the move says stopped at the old point: the run ends there, and nothing after it is sent.
  let n = 0;
  await midRun('a move whose status reads stopped at the old point: move_not_reached, cancel, nothing after', {
    wait: async hh => (++n === 2 ? Object.assign(clone(hh.status), { x: hh.status.x - 1 }) : 'default'),
  }, 'نرسید', h => h.ofKind('api').filter(c => c.path.startsWith('/api/moveto')).length === 2 && h.ofKind('api').filter(c => c.path.startsWith('/api/head')).length === 0);
  // The case in review: the first poll reads stopped at the old point, and the Z lower that follows is never sent.
  n = 0;
  await midRun('the first poll reads the old point and a Z lower follows the move: the Z lower is not sent', {
    plan: number([{ op: 'moveto', x: 101, y: 80 }, { op: 'z', nozzle: 1, mm: 2 }, { op: 'measure', what: 'dots', cam: 'top', frames: 2, pose: 0 }]),
    wait: async hh => (++n === 1 ? Object.assign(clone(hh.status), { x: hh.status.x - 1 }) : 'default'),
  }, 'نرسید', h => h.ofKind('api').filter(c => c.path.startsWith('/api/head')).length === 0 && h.ofKind('api').filter(c => c.path.startsWith('/api/moveto')).length === 1);
  n = 0;
  await midRun('a move whose status has no position: move_not_reached as well, never taken for a reached move', {
    wait: async hh => { if (++n !== 1) return 'default'; const s = clone(hh.status); delete s.x; delete s.y; return s; },
  }, 'نرسید', h => h.ofKind('api').filter(c => c.path.startsWith('/api/moveto')).length === 1);
  {
    // Inside the tolerance (10 um; the status rounds to 1 um): a move that ends 4 um from its point is reached.
    const h = harness({ wait: async hh => Object.assign(clone(hh.status), { x: hh.status.x + 0.004, y: hh.status.y - 0.004 }) });
    const r = await h.run('vcalPlate()');
    report('a move that ends 4 um from its point is reached (inside the 10 um tolerance): the run completes', r === true && h.errors.length === 0, `${r} ${plain(h.out(B1)).slice(0, 120)}`);
  }
  {
    // A wait op holds the plan for its whole length and sends nothing while it holds: the gap between the lamp's
    // command and the move after the wait is measured on the fake clock, and only the session's read comes between.
    const plan = number([{ op: 'light', cam: 'upper', state: 1 }, { op: 'wait', ms: 1000 }, { op: 'moveto', x: 101, y: 80 },
      { op: 'measure', what: 'dots', cam: 'top', frames: 2, pose: 1 }]);
    const at = {};
    const h = harness({ plan, api: (path, hh) => {
      if (path.startsWith('/api/camera/light')) at.light = hh.page('Date.now()');
      if (path.startsWith('/api/moveto')) at.move = hh.page('Date.now()');
      return 'default';
    } });
    const r = await h.run('vcalPlate()');
    const iL = h.calls.findIndex(c => c.kind === 'api' && c.path.startsWith('/api/camera/light'));
    const iM = h.calls.findIndex(c => c.kind === 'api' && c.path.startsWith('/api/moveto'));
    const between = iL >= 0 && iM > iL ? h.calls.slice(iL + 1, iM).map(c => (c.kind === 'cam' ? `cam ${c.method}` : c.kind)) : null;
    report('a wait op of 1000 ms holds the plan 1000 ms on the fake clock, and only the session\'s read is sent during it',
      r === true && at.move - at.light >= 1000 && JSON.stringify(between) === JSON.stringify(['cam GET']), `${r}, gap ${at.move - at.light} ms, between ${JSON.stringify(between)}`);
  }
  {
    // STOP during a 2 s wait ends it within one poll (100 ms of fake time), not when the wait would have ended: the run
    // stops with stop_pressed, one cancel, and no move sent.
    const plan = number([{ op: 'light', cam: 'upper', state: 1 }, { op: 'wait', ms: 2000 }, { op: 'moveto', x: 101, y: 80 },
      { op: 'measure', what: 'dots', cam: 'top', frames: 2, pose: 1 }]);
    const at = {};
    const h = harness({ plan, api: (path, hh) => { if (path.startsWith('/api/camera/light') && at.light === undefined) at.light = hh.page('Date.now()'); return 'default'; } });
    const r = await h.run('vcalPlate()', hh => {
      if (at.light !== undefined && at.stop === undefined && hh.page('Date.now()') - at.light >= 300) { at.stop = hh.page('Date.now()'); hh.page('stopCount++'); }
    });
    const end = h.page('Date.now()');
    const moves = h.ofKind('api').filter(c => c.path.startsWith('/api/moveto')).length;
    report('STOP during a 2 s wait: the run ends within 150 ms of it, with stop_pressed, one cancel, and no move sent',
      r === false && at.stop !== undefined && end - at.stop <= 150 && moves === 0 && h.nothingAfterCancel() && h.camCalls(/\/cancel$/).length === 1 && plain(h.out(B1)).includes('STOP'),
      `${r}, stop at ${at.stop}, end ${end}, moves ${moves}`);
  }
  {
    // A re-plan that switches on a lamp the confirm did not list is refused before any of it runs; one that switches
    // the confirmed lamp off is inside the envelope.
    const plan = platePlan(100, 80);
    const m4 = plan.filter(o => o.op === 'measure')[4].i;
    const replan = extra => number(plan.slice(0, m4 + 1).concat(extra, plan.slice(m4 + 1).map(o => Object.assign({}, o)))).slice(m4 + 1);
    await midRun('a re-plan that switches on a lamp the confirm did not list (lower): refused (unconfirmed_light), no lamp command sent', {
      plan, sample: i => (i === m4 ? { ok: true, replace_remaining: replan([{ op: 'light', cam: 'lower', state: 1 }]) } : null),
    }, 'unconfirmed_light', h => h.ofKind('api').filter(c => c.path.startsWith('/api/camera/light')).length === 1);
    const h = harness({ plan, sample: i => (i === m4 ? { ok: true, replace_remaining: replan([{ op: 'light', cam: 'upper', state: 0 }]) } : null) });
    const r = await h.run('vcalPlate()');
    report('a re-plan that switches the confirmed upper lamp off is inside the envelope, and the run completes',
      r === true && h.ofKind('api').filter(c => c.path === '/api/camera/light?cam=upper&state=0').length === 1, `${r} ${h.errors.map(e => e.message).join(' | ')}`);
  }
  for (const tab of ['placement', 'calib']) {
    // An ask step waits for the operator on the calibration tab. Off that tab the page says once that the plan waits.
    const want = tab !== 'calib';
    const plan = number([{ op: 'ask', reason: 'tip_not_found', detail: { n: 1 } }, { op: 'light', cam: 'upper', state: 0 }]);
    const h = harness({ plan });
    h.page(`currentActiveTab = ${JSON.stringify(tab)}`);
    const r = await h.run('vcalPlate()', hh => { if (hh.page('VCAL.askResolve !== null')) hh.page('vcalAnswer(false)'); });
    const notice = h.toasts.some(t => t.includes('منتظر جواب شماست'));
    report(`an ask with the calibration tab ${want ? 'not open' : 'open'}: ${want ? 'the page says once that the plan waits' : 'no notice, the question is on screen'}; «لغو» cancels, nothing sent`,
      r === false && notice === want && h.ofKind('api').length === 0 && h.nothingAfterCancel(), `${r}, notice ${notice}, toasts ${h.toasts.length}`);
  }
}
{
  const plan = tipPlan(100, 80);
  const first = plan.find(o => o.op === 'measure');
  const askPlan = (i) => number(plan.slice(0, first.i + 1).concat([{ op: 'ask', reason: 'tip_not_found', detail: { n: 1 } }, Object.assign({}, first, { rejog: true, i: undefined })], plan.slice(first.i + 1))).slice(first.i + 1);
  await midRun('an ask cancelled by the operator («لغو»): cancelled, cancel, nothing after', {
    start: 'vcalTipGrid()', out: B2, plan, sample: i => (i === first.i ? { ok: true, replace_remaining: askPlan(i), live: { stage: 'ask' } } : null),
    tick: hh => { if (hh.page('VCAL.askResolve !== null')) hh.page('vcalAnswer(false)'); },
  }, 'در مرحله‌ی پرسش لغو شد');
  await midRun('STOP while an ask waits: it ends as a STOP, nothing after', {
    start: 'vcalTipGrid()', out: B2, plan, sample: i => (i === first.i ? { ok: true, replace_remaining: askPlan(i), live: { stage: 'ask' } } : null),
    tick: hh => { if (hh.page('VCAL.askResolve !== null')) hh.page('stopCount++'); },
  }, 'STOP');
}
await midRun('a server refusal (data.error): aborted, worded by translateRefusal, nothing after', {
  status: { z_heights: Object.assign(baseStatus().z_heights, { z_2: 120 }) }, plan: platePlan(100, 80, [2]),
  api: async path => (path.startsWith('/api/head/z-to') ? Object.assign(baseStatus(), { error: 'Z position unknown - press Reset (or the head reset) first' }) : 'default'),
}, 'TR[Z position unknown - press Reset (or the head reset) first]', h => h.ofKind('api').length === 2);
await midRun('a refusal with code run_busy: aborted with its Persian, nothing after', {
  api: async (path, hh) => (path.startsWith('/api/moveto') ? Object.assign(baseStatus(), { error: 'Production run in progress', code: 'run_busy' }) : 'default'),
}, 'چرخه‌ی تولید روی سرور در حال اجراست', h => h.ofKind('api').length === 2 && h.ofKind('wait').length === 0);
await midRun('a lamp refusal: aborted too (any refusal ends the run), nothing after', {
  api: async path => (path.startsWith('/api/camera/light') ? Object.assign(baseStatus(), { error: 'Camera lamp command not delivered: port 2000 unreachable.' }) : 'default'),
}, 'TR[Camera lamp command not delivered', h => h.ofKind('api').length === 1);
await midRun('a silent server (api() answered nothing): server_silent, nothing after', {
  api: async (path, hh) => (path.startsWith('/api/moveto') && hh.ofKind('api').length === 4 ? undefined : 'default'),
}, 'سرور دستگاه جواب نداد');
// api() reads a body that is not JSON - the server's plain-text "Server Error: ..." (500), "Not Found"
// (404) or "Forbidden" (403) - as {}. That is not the server's state, so it is no accepted command.
await midRun('a Z raise answered with {} (a plain-text 500): server_silent (not_state), and no gantry move after it', {
  status: { z_heights: Object.assign(baseStatus().z_heights, { z_3: 150 }) }, plan: platePlan(100, 80, [3]),
  api: async path => (path.startsWith('/api/head/z-to') ? {} : 'default'),
}, 'وضعیت دستگاه نیست', h => h.ofKind('api').length === 2 && h.ofKind('api').filter(c => c.path.startsWith('/api/moveto')).length === 0);
await midRun('a move answered with {}: not taken as accepted, no wait for it, nothing after', {
  api: async (path, hh) => (path.startsWith('/api/moveto') && hh.ofKind('api').filter(c => c.path.startsWith('/api/moveto')).length === 3 ? {} : 'default'),
}, 'وضعیت دستگاه نیست', h => h.ofKind('wait').length === 2 && h.ofKind('api').filter(c => c.path.startsWith('/api/moveto')).length === 3);
await midRun('a lamp command answered with {}: the same', {
  api: async path => (path.startsWith('/api/camera/light') ? {} : 'default'),
}, 'وضعیت دستگاه نیست', h => h.ofKind('api').length === 1);
await midRun('an answer with an error but no state (armed missing): not taken as a state either', {
  api: async (path, hh) => (path.startsWith('/api/moveto') ? { error: 'x' } : 'default'),
}, 'وضعیت دستگاه نیست', h => h.ofKind('api').length === 2);
await midRun('the status read before a sample is not the server\'s state: server_silent, no sample sent', {
  server: async (path, body, hh) => (path === '/api/status' && hh.camCalls(/\/sample$/).length === 3 ? {} : 'default'),
}, 'وضعیت دستگاه نیست', h => h.camCalls(/\/sample$/).length === 3);
await midRun('the status read before a sample says disarmed (a lost ZMC, no press here): disarmed, no sample sent', {
  server: async (path, body, hh) => (path === '/api/status' && hh.camCalls(/\/sample$/).length === 3 ? Object.assign(baseStatus(), { armed: false }) : 'default'),
}, 'از ARM خارج شد', h => h.camCalls(/\/sample$/).length === 3);
await midRun('GET session/<id> answers not_found before a move: the move is not sent', {
  sessionGet: hh => (hh.camCalls(/^\/session\/s1$/).length === 3 ? { ok: false, reason: 'not_found', abort: true, detail: { session_id: 's1', why: 'no_such_session' } } : null),
}, 'دیگر در سرویس دوربین باز نیست', h => h.ofKind('api').length === 3);
await midRun('a sample answered ok:false (camera_stale, abort false): the run stops all the same', {
  sample: i => (i === 9 ? { ok: false, reason: 'camera_stale', abort: false, detail: { cam: 'top', age: 2.4 } } : null),
}, 'تصویر تازه از دوربین بالا نرسید');
await midRun('the camera service gone mid-run: camera_offline, nothing after', {
  camHook: (rec, hh) => (rec.path.endsWith('/sample') && hh.camCalls(/\/sample$/).length === 6 ? { notV2: true } : undefined),
}, 'سرویس دوربین جواب نمی‌دهد');
{
  const plan = platePlan(100, 80);
  const m4 = plan.filter(o => o.op === 'measure')[4].i;
  const tail = (mut) => number(plan.slice(0, m4 + 1).concat(plan.slice(m4 + 1).map(o => Object.assign({}, o)))).slice(m4 + 1).map(mut);
  await midRun('replace_remaining that crosses the limits: refused before any of it runs', {
    plan, sample: i => (i === m4 ? { ok: true, replace_remaining: tail((o, k) => (o.op === 'moveto' && k === 6 ? Object.assign(o, { x: 299.0, y: 251.5 }) : o)) } : null),
  }, 'بیرون از محدوده‌ی ایمن', (h, s) => s.includes('از برنامه‌ی تازه') && h.ofKind('api').filter(c => c.path.startsWith('/api/moveto')).length === 4);
  await midRun('replace_remaining inside the limits but beyond the confirmed span: refused before any of it runs', {
    plan, sample: i => (i === m4 ? { ok: true, replace_remaining: tail((o, k) => (o.op === 'moveto' && k === 2 ? Object.assign(o, { x: 100 + 11.6 }) : o)) } : null),
  }, 'بیشتر از آنچه تأیید کردید', h => h.ofKind('api').filter(c => c.path.startsWith('/api/moveto')).length === 4);
  await midRun('replace_remaining with an R command the confirm did not list: refused (unconfirmed_r), no R sent', {
    plan, sample: i => (i === m4 ? { ok: true, replace_remaining: number(plan.slice(0, m4 + 1).concat([{ op: 'r', nozzle: 1, steps: 800 }], plan.slice(m4 + 1).map(o => Object.assign({}, o)))).slice(m4 + 1) } : null),
  }, 'unconfirmed_r', h => h.ofKind('api').filter(c => c.path.startsWith('/api/head')).length === 0);
  await midRun('replace_remaining with a Z command the confirm did not list: refused', {
    plan, sample: i => (i === m4 ? { ok: true, replace_remaining: number(plan.slice(0, m4 + 1).concat([{ op: 'z', nozzle: 1, mm: 3 }], plan.slice(m4 + 1).map(o => Object.assign({}, o)))).slice(m4 + 1) } : null),
  }, 'unconfirmed_z', h => h.ofKind('api').filter(c => c.path.startsWith('/api/head')).length === 0);
  await midRun('an insert that crosses the limits: refused before any of it runs', {
    plan, sample: i => (i === m4 ? { ok: true, insert: number(plan.slice(0, m4 + 1).concat([{ op: 'moveto', x: -1, y: 80 }])).slice(m4 + 1),
      replace_remaining: number(plan.slice(0, m4 + 2).concat(plan.slice(m4 + 1).map(o => Object.assign({}, o)))).slice(m4 + 2) } : null),
  }, 'بیرون از محدوده‌ی ایمن');
  // An insert inside everything runs right after the op that measured, before the rest.
  const h = harness({
    plan, sample: i => (i === m4 ? { ok: true, insert: number(plan.slice(0, m4 + 1).concat([{ op: 'wait', ms: 250 }])).slice(m4 + 1),
      replace_remaining: number(plan.slice(0, m4 + 2).concat(plan.slice(m4 + 1).map(o => Object.assign({}, o)))).slice(m4 + 2) } : null),
  });
  const r = await h.run('vcalPlate()');
  report('an insert inside the envelope runs after the op that measured, then the rest', r === true && h.ofKind('api').filter(c => c.path.startsWith('/api/moveto')).length === 30,
    `${r} ${plain(h.out(B1)).slice(0, 100)}`);
  // An insert alone leaves the old steps' numbers behind it stale: the page refuses rather than
  // renumber a plan the camera service did not send.
  await midRun('an insert without a renumbered rest: refused (numbering), nothing of it runs', {
    plan, sample: i => (i === m4 ? { ok: true, insert: number(plan.slice(0, m4 + 1).concat([{ op: 'wait', ms: 250 }])).slice(m4 + 1) } : null),
  }, 'numbering', h => h.ofKind('api').filter(c => c.path.startsWith('/api/moveto')).length === 4);
}
{
  // A run whose code throws: the session is still cancelled, the page is free again.
  const h = harness({ api: async path => { if (path.startsWith('/api/moveto')) throw new Error('boom'); return 'default'; } });
  await h.run('vcalPlate()');
  report('a fault in the run (a throw): internal_error, the session cancelled, the executor free', h.camCalls(/\/cancel$/).length === 1 && h.nothingAfterCancel()
    && h.page('VCAL.busy') === false && plain(h.out(B1)).includes('خطای پیش‌بینی‌نشده'));
}
{
  // The stopped line: the step, and what the commands say of each nozzle's height.
  const h = harness({
    status: { z_heights: Object.assign(baseStatus().z_heights, { z_1: 230 }), z_unhomed: 6 },
    plan: tipPlan(100, 80), start: 'vcalTipGrid()',
    wait: async () => null,
  });
  await h.run('vcalTipGrid()');
  const s = plain(h.out(B2));
  report('the stopped line names the step and the Z beliefs: nozzle 1 maybe down 2.30 mm (commands only), nozzle 6 unknown',
    /متوقف شد/.test(s) && s.includes('مرحله‌ی ۳') && s.includes('نازل ۱ ممکن است پایین باشد') && s.includes('۲٫۳۰') && s.includes('فقط فرمان') && s.includes('نازل‌های ۶'), s.slice(0, 300));
}

// ----------------------------------------- warn and fail -----------------------------------------
{
  const h = harness({ finish: () => finishAnswer('top_plate', 'warn', false) });
  await h.run('vcalPlate()');
  const out = h.out(B1);
  report('a warn verdict: stored, not activated, no bridge posted, «فعال کن» offered with its level', h.ofKind('server').filter(c => c.path.startsWith('/api/topcam/cal')).length === 0
    && out.includes(`vcalActivate('${RID_TOP}', 'top_plate', 'warn')`) && out.includes('tag warn'));
  await h.run(`vcalActivate('${RID_TOP}', 'top_plate', 'warn')`);
  const act = h.camCalls(/^\/cal\/activate\?id=/);
  const posted = h.ofKind('server').filter(c => c.path.startsWith('/api/topcam/cal'));
  report('«فعال کن»: after a confirm, cal/activate, then the bridge from cal/active', act.length === 1 && act[0].path === `/cal/activate?id=${RID_TOP}` && h.confirms.length === 2
    && posted.length === 1 && JSON.stringify(posted[0].body) === JSON.stringify(CAM_PREVIEW));
  const h2 = harness({ finish: () => finishAnswer('bottom_map', 'fail', false), plan: tipPlan(100, 80), status: { z_heights: Object.assign(baseStatus().z_heights, { z_1: 230 }) },
    envelope: { nozzle_down: { nozzle: 1, z_steps: 230, z_mm: 2.3, set_by: 'hand' }, z_unknown: [] } });
  const r2 = await h2.run('vcalTipGrid()');
  const out2 = plain(h2.out(B2));
  report('a fail verdict: stored, never activated, no bridge, no «فعال کن», its residual worded', r2 === true && h2.ofKind('server').filter(c => c.path.startsWith('/api/topcam/cal')).length === 0
    && !h2.out(B2).includes('vcalActivate') && out2.includes('هرگز فعال نمی‌شود') && out2.includes('خطای برازش') && out2.includes('۱۴٫۶۰'), out2.slice(0, 200));
  const h3 = harness();
  h3.page('VCAL.busy = true');
  await h3.run(`vcalActivate('${RID_TOP}', 'top_plate')`);
  report('«فعال کن» while a plan runs: refused, nothing activated', h3.camCalls(/activate/).length === 0);
  const h4 = harness();
  await h4.run(`vcalActivate('../../x', 'top_plate')`);
  report('«فعال کن» with an id that is not a record id: nothing sent', h4.calls.length === 0);
}

{
  // The bridge's answer must be the server's state too: a plain-text 500 read as {} is no accepted scale.
  const h = harness({ server: async path => (path.startsWith('/api/topcam/cal') ? {} : 'default') });
  await h.run('vcalPlate()');
  const s = plain(h.out(B1));
  report('a bridge answered with something that is not the server\'s state: said so, never «✓ ... داده شد»', s.includes('پاسخش وضعیت دستگاه نبود') && !s.includes('✓ مقیاس پیش‌نمایش'), s.slice(-200));
}

// ----------------------- this page's own motion routines, and a plan: one at a time -----------------------
{
  const h = harness();
  h.page('globalThis.__rel = null; globalThis.__pm = pageMotion("goPark", () => new Promise(r => { globalThis.__rel = r; }))');
  await h.settle();
  report('a motion routine of this page is registered while it runs', h.page('PAGE_MOTION.size') === 1 && h.page('__rel !== null'));
  const r = await h.run('vcalPlate()');
  const s = plain(h.out(B1));
  report('a plan does not begin beside it: page_motion names it, no begin, nothing sent', r === false && h.cam.began === 0 && h.calls.length === 0
    && s.includes('پارک') && s.includes('برنامه شروع نشد'), s.slice(0, 160));
  await h.run(`vcalActivate('${RID_TOP}', 'top_plate')`);
  report('«فعال کن» is refused beside it too (the camera scale it moves by is not changed under it), with no confirm', h.camCalls(/activate/).length === 0 && h.confirms.length === 0
    && plain(h.out(B1)).includes('کالیبراسیون فعال نشد'));
  h.page('__rel(true)');
  await h.settle();
  const pm = await h.page('__pm');
  report('... it is unregistered when it ends, and answers what the routine answered', h.page('PAGE_MOTION.size') === 0 && pm === true);
  const r2 = await h.run('vcalPlate()');
  report('... after which the plan runs', r2 === true && h.cam.began === 1);
}
{
  const h = harness();
  h.page('VCAL.busy = true; globalThis.__ran = false');
  const v = await h.run('pageMotion("motionRepeatTest", async () => { __ran = true; return true; })');
  report('a motion routine of this page does not start while a plan runs: false, nothing of it runs, a toast and the log say why',
    v === false && h.page('__ran') === false && h.page('PAGE_MOTION.size') === 0 && h.toasts.some(t => t.includes('برنامه‌ی کالیبراسیون 0201 در حال اجراست'))
      && h.logs.some(l => l.includes('تست دقت تکرار')));
  h.page('VCAL.busy = false');
  const e = await h.run('pageMotion("goPark", async () => { throw new Error("x"); }).then(() => "no", () => "threw")');
  report('a motion routine that throws is unregistered all the same', e === 'threw' && h.page('PAGE_MOTION.size') === 0);
  report('page_motion with a code the page has no name for words it escaped', !h.page('VISION_FA.page_motion({ codes: ["<b>x"] })').includes('<b>')
    && plain(h.page('VISION_FA.page_motion({ codes: [] })')).includes('کار دیگری از همین صفحه'));
}
{
  // «فعال کن» is written into an onclick attribute: only a kind that is one of VCAL_BRIDGE's own
  // keys is ever put there, never the answer's text.
  const h = harness({ finish: () => Object.assign(finishAnswer('top_plate', 'warn', false), { kind: "top_plate'); alert(1); ('" }) });
  await h.run('vcalPlate()');
  report('a warn record whose kind is not one this page knows: no «فعال کن», nothing of the kind in an onclick', !h.out(B1).includes('vcalActivate(') && !h.out(B1).includes('alert(1)'));
  const h2 = harness({ finish: () => finishAnswer('bottom_map', 'warn', false), plan: tipPlan(100, 80), status: { z_heights: Object.assign(baseStatus().z_heights, { z_1: 230 }) },
    envelope: { nozzle_down: { nozzle: 1, z_steps: 230, z_mm: 2.3, set_by: 'hand' }, z_unknown: [] } });
  await h2.run('vcalTipGrid()');
  report('a warn bottom_map record: «فعال کن» with its id, the literal kind and the warn level', h2.out(B2).includes(`vcalActivate('${RID_BOT}', 'bottom_map', 'warn')`));
}
{
  // A finish this page gives up on (no answer in 120 s) still runs in the camera service, whose cancel
  // does not wait for it: the page re-reads cal/active and says whether a record became active, and
  // leaves the scale to the operator's click.
  const fin = (active, after) => harness({
    camHook: rec => (rec.path.endsWith('/finish') ? 'hang_abortable' : undefined),
    active: hh => (hh.camCalls(/\/cancel$/).length ? after(hh) : activeAnswer(active)),
  });
  const h = fin([], () => activeAnswer(['top_plate']));
  const r = await h.run('vcalPlate()');
  const out = h.out(B1), s = plain(out);
  report('finish timed out, and the record became active meanwhile: the run is reported stopped, the record named, and no scale posted',
    r === false && h.camCalls(/\/cancel$/).length === 1 && h.nothingAfterCancel() && s.includes('در زمان مقرر جواب نداد') && s.includes(RID_TOP)
      && s.includes('به سرور داده نشد') && out.includes(`vcalBridgeClick('top_plate')`) && h.ofKind('server').filter(c => c.path.startsWith('/api/topcam/cal')).length === 0,
    s.slice(-300));
  await h.run(`vcalBridgeClick('top_plate')`);
  const posted = h.ofKind('server').filter(c => c.path.startsWith('/api/topcam/cal'));
  report('... and the operator\'s click posts it after a confirm', h.confirms.length === 2 && posted.length === 1 && JSON.stringify(posted[0].body) === JSON.stringify(CAM_PREVIEW));
  const h2 = fin(['top_plate'], () => activeAnswer(['top_plate']));
  await h2.run('vcalPlate()');
  report('finish timed out, nothing new active yet: it says so, and that it may still be saving; no button, no scale',
    plain(h2.out(B1)).includes('تا این لحظه کالیبراسیون تازه‌ای') && !h2.out(B1).includes('vcalBridgeClick') && h2.ofKind('server').filter(c => c.path.startsWith('/api/topcam/cal')).length === 0);
  const h3 = fin([], () => ({ notV2: true }));
  await h3.run('vcalPlate()');
  report('finish timed out and cal/active unreadable after: it says it cannot tell', plain(h3.out(B1)).includes('معلوم نیست سرویس دوربین بعد از این'));
  const h4 = harness();
  h4.page('VCAL.busy = true');
  await h4.run(`vcalBridgeClick('top_plate')`);
  h4.page('VCAL.busy = false');
  await h4.run(`vcalBridgeClick('__proto__')`);
  report('the bridge click is refused while a plan runs, and for a kind that is not a bridge', h4.confirms.length === 0 && h4.ofKind('server').length === 0);
}

// ------------------------------------- 🔍 and the sharpness monitor -------------------------------------
{
  const h = harness();
  await h.run('vcalPlateCheck()');
  report('🔍 plate: one /dots look with the pitch from the form, no command, the figures shown', h.camCalls(/^\/dots\?cam=top&pitch_mm=3$/).length === 1 && h.ofKind('api').length === 0
    && plain(h.out(B1)).includes('۸۱ نقطه'));
  await h.run('vcalTipCheck()');
  report('🔍 tip: one /tip look, no command', h.camCalls(/^\/tip\?cam=bottom$/).length === 1 && h.ofKind('api').length === 0 && plain(h.out(B2)).includes('شعاع'));
  h.page('VCAL.busy = true');
  const n0 = h.calls.length;
  await h.run('vcalTipCheck()');
  report('🔍 while a plan runs: refused, no look', h.calls.length === n0);
  h.page('VCAL.busy = false');
}
// The sharpness monitor (R2): GET /focus (the median score of three fresh frames, no tip detection, no refusal for «not settled»), about once
// a second, with the running maximum since it was switched on. It was /tip with a 0.7 s timer; every guard it had is kept.
const FOCUS_NOW = n => Object.assign(clone(FXC.focus_route.response_example), n);
{
  const hang = { on: false };
  const h = harness({ focus: () => (hang.on ? 'hang' : FOCUS_NOW({ score: 0.000395, seq: 7 })) });
  const looks = () => h.camCalls(/^\/focus\?cam=bottom&frames=3$/).length;
  h.page('vcalSharpToggle()');
  report('the sharpness monitor: on, pressed, a 1 s timer', h.els.get('vcalSharpLive').attrs['aria-pressed'] === 'true' && [...h.clock.timers.values()].some(t => t.every === 1000));
  await h.advance(3100);
  report('... looks every second while on the calibration tab, at /focus?cam=bottom&frames=3, with the score ×10000 in Persian digits', looks() === 3 && plain(h.out('vcalSharpOut')).includes('۳٫۹۵'), `${looks()}`);
  report('... and never at /tip: no tip detection is asked for', h.camCalls(/^\/tip/).length === 0 && h.camCalls(/^\/focus/).length === 3);
  h.page('VCAL.busy = true');
  await h.advance(3100);
  report('... and not while a plan runs', looks() === 3, `${looks()}`);
  h.page('VCAL.busy = false; currentActiveTab = "motion"');
  await h.advance(3100);
  report('... nor on another tab', looks() === 3, `${looks()}`);
  h.page('currentActiveTab = "calib"');
  h.document.hidden = true;
  await h.advance(3100);
  report('... nor while the page is hidden', looks() === 3, `${looks()}`);
  h.document.hidden = false;
  hang.on = true;
  await h.advance(9000);
  report('... and never two looks in flight', looks() === 4, `${looks()}`);
  h.page('vcalSharpToggle()');
  report('... off: its timer is gone and the line is empty', ![...h.clock.timers.values()].some(t => t.every === 1000) && h.els.get('vcalSharpLive').attrs['aria-pressed'] === 'false'
    && h.out('vcalSharpOut') === '');
}
{
  // The running maximum: the largest score since the monitor was switched on, the share of it the reading is now, reset by switching off and on.
  const seq = [1e-4, 4e-4, 2e-4];
  let k = 0;
  const h = harness({ focus: () => FOCUS_NOW({ score: seq[Math.min(k++, seq.length - 1)], seq: 100 + k }) });
  h.page('vcalSharpToggle()');
  const lines = [];
  for (let n = 0; n < 3; n++) { await h.advance(1000); lines.push(plain(h.out('vcalSharpOut'))); }
  report('the monitor shows the running maximum next to the score: the first reading is its own maximum (100٪)', lines[0].includes('تیزی ۱٫۰۰') && lines[0].includes('بیشترین تا حالا ۱٫۰۰') && lines[0].includes('۱۰۰٪'), lines[0]);
  report('... a larger score raises it; a smaller one shows its share of it (2e-4 of 4e-4 is ۵۰٪)', lines[1].includes('بیشترین تا حالا ۴٫۰۰') && lines[1].includes('۱۰۰٪')
    && lines[2].includes('تیزی ۲٫۰۰') && lines[2].includes('بیشترین تا حالا ۴٫۰۰') && lines[2].includes('۵۰٪'), lines.slice(1).join(' | '));
  h.page('vcalSharpToggle()');
  report('... switching the monitor off clears the maximum', h.page('VCAL.sharpMax') === null);
  k = 0;
  h.page('vcalSharpToggle()');
  await h.advance(1000);
  report('... and on again starts it from the first reading', plain(h.out('vcalSharpOut')).includes('بیشترین تا حالا ۱٫۰۰') && plain(h.out('vcalSharpOut')).includes('۱۰۰٪'), plain(h.out('vcalSharpOut')));
  h.page('vcalSharpToggle()');
  report('... a toggle leaves no timer behind', h.clock.timers.size === 0, `${h.clock.timers.size} timers`);
}
{
  const reading = { v: FOCUS_NOW({}) };
  const h = harness({ focus: () => clone(reading.v) });
  const one = async r => { reading.v = r; h.page('vcalSharpToggle()'); await h.advance(1000); const t = plain(h.out('vcalSharpOut')); h.page('vcalSharpToggle()'); return t; };
  const settledNo = await one(FOCUS_NOW({ settled: false, spread: 0.2, tol: 0.03 }));
  report('a reading that is not settled still shows its number, and says it has not settled', settledNo.includes('تیزی ۳٫۹۵') && settledNo.includes('هنوز جا نیفتاده') && !settledNo.includes('عدد جا افتاده'), settledNo);
  const settledYes = await one(FOCUS_NOW({ settled: true }));
  report('... a settled one says so', settledYes.includes('عدد جا افتاده') && !settledYes.includes('هنوز جا نیفتاده'), settledYes);
  const sat = await one(FOCUS_NOW({ sat: 0.034 }));
  report('saturated pixels from 1 % are a warning with the share (۳٫۴٪)', sat.includes('⚠') && sat.includes('۳٫۴٪') && sat.includes('اشباع'), sat);
  const nosat = await one(FOCUS_NOW({ sat: 0.0099 }));
  report('... below 1 % there is none', !nosat.includes('اشباع'), nosat);
  const bright = await one(FOCUS_NOW({ mean: 77.7, seq: 4321 }));
  report('the brightness (۷۷٫۷ of ۲۵۵) and the frame number are shown', bright.includes('۷۷٫۷') && bright.includes('۲۵۵') && bright.includes('#۴۳۲۱'), bright);
  const rel = await one(FOCUS_NOW({}));
  report('the line says the number is relative: ×10000 and meaningful only against the same monitor session', rel.includes('۱۰۰۰۰') && rel.includes('فقط نسبت به'), rel);
  const dark = await one({ ok: false, reason: 'focus_dark', detail: { cam: 'bottom', mean: 3.1, min: 8 } });
  report('a dark frame (focus_dark) is worded with its mean and minimum and what clears it, not shown as a score', dark.includes('۳٫۱') && dark.includes('۸') && dark.includes('رفع:') && !dark.includes('بیشترین تا حالا') && !/undefined|NaN|\[object/.test(dark), dark);
  const offline = await one({ ok: false, reason: 'camera_stale', detail: { cam: 'bottom', age: 5 } });
  report('a stale camera is worded by the existing text', offline.includes('تصویر تازه از دوربین') && offline.includes('رفع:'), offline);
  const evil = '<img src=x onerror=alert(1)>';
  const hostile = await (async () => {
    reading.v = FOCUS_NOW({ score: evil, mean: evil, seq: evil, sat: evil, settled: evil });
    h.page('vcalSharpToggle()'); await h.advance(1000); const m = h.out('vcalSharpOut'); h.page('vcalSharpToggle()'); return m;
  })();
  report('a hostile value in any field of the reading is not markup, and a non-number reads «نامعلوم»', !hostile.includes('<img') && !/undefined|NaN/.test(hostile) && plain(hostile).includes('نامعلوم'), hostile);
  // A failed reading does not touch the maximum.
  reading.v = FOCUS_NOW({ score: 3e-4 });
  h.page('vcalSharpToggle()'); await h.advance(1000);
  reading.v = { ok: false, reason: 'camera_stale', detail: { cam: 'bottom', age: 5 }, score: 9e-4 };
  await h.advance(1000);
  reading.v = FOCUS_NOW({ score: 1.5e-4 });
  await h.advance(1000);
  report('a refused reading between two good ones leaves the running maximum alone (۳٫۰۰, and ۵۰٪ after)', plain(h.out('vcalSharpOut')).includes('بیشترین تا حالا ۳٫۰۰') && plain(h.out('vcalSharpOut')).includes('۵۰٪'), plain(h.out('vcalSharpOut')));
  h.page('vcalSharpToggle()');
}

// ======================================= block 3: the nozzles' axes =======================================
// The twin, against this checkout's Python: plan_axes, the tail a sweep re-plans, a later nozzle's
// ops at a followed station, axes_params of what this page sends, and propose_offsets.
const AX_PARAMS = { nozzles: [1, 3, 4], focus_window_mm: [-1, 0.5], steps: 800, r_ms_per_step: 0.3, z_ms_per_mm: 100, recentre_mm: 2 };
const AX_STATUS = { x: 150, y: 80, z_heights: Object.assign(baseStatus().z_heights, { z_1: 230, z_3: 120 }) };
const AX_KEYS = ['op', 'x', 'y', 'nozzle', 'mm', 'ms', 'steps', 'cam', 'state', 'what', 'stage', 'frames', 'j', 'z_mm', 'rejog'];
const axPick = ops => ops.map(o => Object.fromEntries(AX_KEYS.filter(k => k in o).map(k => [k, o[k]])));
const canon = v => JSON.stringify(v, (k, x) => (x && typeof x === 'object' && !Array.isArray(x) ? Object.fromEntries(Object.keys(x).sort().map(q => [q, x[q]])) : x));
function axesSessionFor(o) {
  return axesSession(Object.assign({ sx: 150, sy: 80, zRef: 2.3, nozzles: [1, 3, 4], seeds: AX_SEEDS, raise: [[3, 1.2]], peaks: { 1: 2.42, 3: 2.36, 4: 2.48 }, axis1: G1 }, o || {}));
}
{
  const sess = axesSessionFor();
  const twin = {
    plan: axPick(sess.steps), tail: axPick(axTail(1, 2.42, 2.8)),
    noz3: axPick(axHead(3, [190.4, 79.65], 2.3, axSweep(2.3), true).concat(axTail(3, 2.3, 2.8))), sweep: axSweep(2.3), proposal: axesProposal(axesResult()),
  };
  report('setup: the twin plans nozzle 1 where it stands, then 3 and 4 at their seeds\' stations, each with 7 depths, 8 angles and the turn back',
    twin.plan.filter(o => o.op === 'moveto').map(o => `${o.x},${o.y}`).join(' ') === '190.1,79.8 210,80.1' && twin.sweep.join() === '1.3,1.55,1.8,2.05,2.3,2.55,2.8'
      && twin.plan.filter(o => o.op === 'measure').length === 51 && twin.plan.filter(o => o.op === 'r').length === 24);
  const script = 'import sys, types, json; sys.path.insert(0, sys.argv[1]); sys.modules["numpy"] = types.ModuleType("numpy"); '
    + 'sys.modules["cv2"] = types.ModuleType("cv2"); import vision_session as v; fx = json.load(sys.stdin); keep = fx["keys"]; '
    + 'pick = lambda ops: [{k: o[k] for k in keep if k in o} for o in ops]; '
    + 'ops, info = v.plan_axes(fx["status"], fx["calib"], fx["params"]); p = v.axes_params(fx["params"]); '
    + 'print(json.dumps({"plan": pick(ops), "params": p, "tail": pick(v._axes_tail(1, 2.42, 2.8, p)), '
    + '"noz3": pick(v.axes_nozzle_ops(3, (190.4, 79.65), 2.3, info["sweep"], p, True)), "sweep": info["sweep"], '
    + '"proposal": v.propose_offsets(fx["result"], "d1")}))';
  const input = JSON.stringify({ keys: AX_KEYS, status: Object.assign(baseStatus(), AX_STATUS), calib: AX_CALIB, params: AX_PARAMS, result: axesResult() });
  let live = null;
  const tried = [];
  for (const [exe, pre] of [['python3', []], ['python', []], ['py', ['-3']]]) {
    const r = spawnSync(exe, [...pre, '-I', '-c', script, root], { input, encoding: 'utf8', timeout: 60000 });
    tried.push(exe);
    if (r.status === 0 && r.stdout.trim().startsWith('{')) { live = JSON.parse(r.stdout); break; }
  }
  if (live) {
    const same = k => canon(live[k]) === canon(twin[k]);
    const first = (a, b) => { for (let i = 0; i < Math.max(a.length, b.length); i++) if (canon(a[i]) !== canon(b[i])) return `${i}: ${canon(a[i])} vs ${canon(b[i])}`; return ''; };
    report('the twin\'s plan is this checkout\'s plan_axes, op for op (run live)', same('plan'), first(live.plan, twin.plan));
    report('the twin\'s re-planned tail and a followed station\'s ops are _axes_tail\'s and axes_nozzle_ops\'s (run live)', same('tail') && same('noz3') && same('sweep'),
      first(live.tail, twin.tail) || first(live.noz3, twin.noz3));
    report('the twin\'s proposal is propose_offsets\'s (run live)', same('proposal'), `${canon(live.proposal)} vs ${canon(twin.proposal)}`);
    report('axes_params takes the page\'s params as they are (nothing clamped, nothing defaulted)', canon(live.params) === canon(AX_PARAMS), canon(live.params));
  } else {
    console.log(`    (no Python could import vision_session here (${tried.join(', ')}): block 3's twin was not checked against it)`);
  }
}

// One run of block 3 on the twin. o.sess: the session's options; o.h: the harness's.
function axesRig(o = {}) {
  const sess = axesSessionFor(o.sess);
  const h = harness(Object.assign({
    status: clone(AX_STATUS), calib: clone(AX_CALIB), activateKind: 'nozzle_axes', start: 'vcalAxes()', out: 'vcalB3Out',
    plan: () => sess.steps, envelope: sess.envelope(), sample: (i, body) => sess.sample(i, body),
    finish: () => axesFinish('ok', true),
  }, o.h || {}));
  h.page(`VCAL.b3Ticks = new Set(${JSON.stringify(o.ticks || [1, 3, 4])})`);
  return { h, sess };
}
const B3 = 'vcalB3Out';
const axPath = op => (op.op === 'moveto' ? `/api/moveto?x=${op.x.toFixed(4)}&y=${op.y.toFixed(4)}` : op.op === 'z' ? `/api/head/z-to?nozzle=${op.nozzle}&mm=${op.mm.toFixed(4)}`
  : op.op === 'r' ? `/api/head/r?nozzle=${op.nozzle}&steps=${op.steps}` : `/api/camera/light?cam=${op.cam}&state=${op.state}`);
const axOffsetPosts = h => h.ofKind('server').filter(c => c.path === '/api/calibration/apply-offsets');
// What the commands did, nozzle by nozzle: heights from the z-to commands (from the status at the
// start), and at each gantry move which nozzles were down and how long since the last raise.
function axReplay(h, z0) {
  const z = Object.assign({}, z0);
  let pos = [h.status0x, h.status0y], owedUntil = 0;
  const bad = [], turns = {}, downAt = {}, rWhileNotAtFocus = [];
  for (const c of h.ofKind('api')) {
    let m = /^\/api\/head\/z-to\?nozzle=(\d+)&mm=(.+)$/.exec(c.path);
    if (m) {
      const n = +m[1], mm = +m[2];
      if (mm === 0 && z[n] > 0) owedUntil = Math.max(owedUntil, c.at + 300 + 100 * z[n]);
      if (mm > 0 && !(z[n] > 0)) (downAt[n] = downAt[n] || []).push(pos.slice());
      z[n] = mm;
      continue;
    }
    m = /^\/api\/moveto\?x=([^&]+)&y=(.+)$/.exec(c.path);
    if (m) {
      const down = Object.keys(z).filter(n => z[n] > 0);
      if (down.length) bad.push(`down ${down} at ${c.path}`);
      if (c.at + 1 < owedUntil) bad.push(`raise not waited before ${c.path}: ${owedUntil - c.at} ms short`);
      pos = [+m[1], +m[2]];
      continue;
    }
    m = /^\/api\/head\/r\?nozzle=(\d+)&steps=(.+)$/.exec(c.path);
    if (m) {
      (turns[m[1]] = turns[m[1]] || []).push(+m[2]);
      if (!(z[m[1]] > 0)) rWhileNotAtFocus.push(c.path);
    }
  }
  return { z, bad, turns, downAt, rWhileNotAtFocus };
}
// ---------------------------------- a clean ok run: the offsets are written ----------------------------------
{
  const { h, sess } = axesRig();
  h.status0x = 150; h.status0y = 80;
  const result = await h.run('vcalAxes()');
  const begin = h.camCalls(/^\/session\/begin$/)[0];
  report('B3 ok run: it ends stored and the executor is free again', result === true && h.page('VCAL.busy') === false && h.errors.length === 0,
    `${result} ${h.errors.map(e => e.stack || e.message).join(' | ')} ${plain(h.out(B3)).slice(0, 200)}`);
  report('B3 ok run: begin carries kind axes, the ticked nozzles, the 0.5 mm window, 800 steps, the waits, recentre 2 mm and the nozzle file',
    begin && begin.body.kind === 'axes' && canon(begin.body.params) === canon(AX_PARAMS) && canon(begin.body.calib) === canon(AX_CALIB), begin && JSON.stringify(begin.body.params));
  const ct = h.confirms[0] || '';
  report('B3 ok run: one confirm, before any command', h.confirms.length === 1 && h.calls.slice(0, h.calls.findIndex(c => c.kind === 'confirm')).every(c => c.kind !== 'api'));
  const confirmWants = ['محور چرخش نازل‌ها و آفست‌ها (مرحله‌ی ۳)', 'گانتری ۲ بار حرکت می‌کند', 'دنبال محور اندازه‌گیری‌شده‌ی نازل ۱', 'پیش از هر حرکت گانتری همه‌ی نازل‌ها',
    'نازل‌های ۳ طبق فرمان‌های قبلی پایین‌اند و اول بالا برده می‌شوند', 'نازل ۱ همین‌جا و در عمقی که با دست تنظیم کردید (۲٫۳۰ mm)',
    'نازل ۱ بین ۱٫۳۰ و ۲٫۸۰ mm', 'نازل ۳ بین ۱٫۳۰ و ۲٫۸۰ mm', 'نازل ۴ بین ۱٫۳۰ و ۲٫۸۰ mm', 'نازل ۱: ۷ × ۸۰۰، سپس', 'چراغ پایین روشن می‌شود', '۵۱ اندازه‌گیری',
    'با جوگ', 'پیش از آن‌که نوکش دیده شود', 'کنار دوربین پایین می‌رود', 'خودکار در فایل نازل‌ها نوشته می‌شوند', 'بدون این‌که ارتفاعش اندازه گرفته شود', 'EDM', 'Y1/Y2', 'حد حرکت'];
  report('B3 ok run: the confirm states the stations\' ±2 mm, all-up-before-every-move, the raise, nozzle 1 at its hand depth, that a later nozzle goes down at its file offset before its tip is seen, the Z range and the turns per nozzle, the ask\'s jog, the auto-write and the residuals',
    confirmWants.every(w => ct.includes(w)) && ct.split('(جمع ۰)').length === 4 && ct.endsWith('دست روی E-Stop؟') && !/undefined|NaN|null/.test(ct),
    confirmWants.filter(w => !ct.includes(w)).join(' | '));
  const apis = h.ofKind('api').map(c => c.path);
  const expected = sess.steps.filter(o => ['moveto', 'z', 'r', 'light'].includes(o.op)).map(axPath);
  report('B3 ok run: the commands are exactly the session\'s, its three re-plans included (two foci and the stations following nozzle 1), in order',
    sess.recentred && sess.recentred.join() === '0.3,-0.15' && JSON.stringify(apis) === JSON.stringify(expected), `${apis.length} vs ${expected.length}`);
  const rp = axReplay(h, { 1: 2.3, 3: 1.2 });
  report('B3 ok run: at every gantry move every nozzle was up, and the raise had been waited for (300 ms + 100 ms/mm)', rp.bad.length === 0 && apis.filter(p => p.startsWith('/api/moveto')).length === 2,
    rp.bad.join(' | '));
  report('B3 ok run: each nozzle went down only at its station - nozzle 1 where it stood, 3 and 4 at g_1* - seed (the followed stations)',
    canon(rp.downAt) === canon({ 3: [[190.4, 79.65]], 4: [[210.3, 79.95]] }), canon(rp.downAt));
  report('B3 ok run: every nozzle turned 7 x 800 then -5600 (net 0), and only while down at its focus', ['1', '3', '4'].every(n => (rp.turns[n] || []).join() === '800,800,800,800,800,800,800,-5600')
    && rp.rWhileNotAtFocus.length === 0 && Object.values(rp.z).every(v => v === 0), canon(rp.turns));
  report('B3 ok run: every nozzle went to its re-planned focus (2.42, 2.36, 2.48 mm), never deeper than the sweep', ['1:2.4200', '3:2.3600', '4:2.4800'].every(f => {
    const [n, mm] = f.split(':');
    return apis.includes(`/api/head/z-to?nozzle=${n}&mm=${mm}`);
  }) && apis.filter(p => p.startsWith('/api/head/z-to')).every(p => +/mm=(.+)$/.exec(p)[1] <= 2.8));
  const posts = axOffsetPosts(h);
  const rec = h.calls.findIndex(c => c.kind === 'cam' && c.path === `/cal/record/${RID_AX}`);
  const post = h.calls.findIndex(c => c.kind === 'server' && c.path === '/api/calibration/apply-offsets');
  const fin = h.calls.findIndex(c => c.kind === 'cam' && /\/finish$/.test(c.path));
  const load = h.calls.findIndex(c => c.kind === 'loadCalib');
  const want = { record_id: RID_AX, offset_frame: 'nozzle_1', datum_id: 'd1', bottom_camera_center: { x_mm: G1[0], y_mm: G1[1] }, nozzles: axesProposal(axesResult()).nozzles };
  report('B3 ok run: apply-offsets is POSTed exactly once, after the finish and the record read back from the camera service', posts.length === 1 && fin < rec && rec < post, `${posts.length} posts; finish ${fin}, record ${rec}, post ${post}`);
  report('B3 ok run: its body is the record\'s proposal in the nozzle_1 frame: nozzle 1 at 0, 0, the centre g_1*, each nozzle\'s offset, focus and runout - nothing else',
    posts.length === 1 && canon(posts[0].body) === canon(want) && posts[0].body.nozzles['1'].offset_x_mm === 0 && posts[0].body.nozzles['1'].offset_y_mm === 0,
    posts.length && canon(posts[0].body));
  report('B3 ok run: the file is read back after the write (loadCalibrationData), and the line says what was written and that those nozzles now lower on their own',
    load > post && h.ofKind('loadCalib').length === 1 && plain(h.out(B3)).includes('✓ آفست نازل‌های ۱، ۳، ۴') && plain(h.out(B3)).includes('خودش تا همان عمق پایین می‌برد'),
    plain(h.out(B3)).slice(-300));
  report('B3 ok run: no camera bridge is posted (a nozzle_axes record has none)', h.ofKind('server').filter(c => c.path.startsWith('/api/topcam/cal')).length === 0);
  const tb = plain(h.out('vcalB3Table'));
  report('B3 ok run: the table shows old -> new per nozzle against the file the run began with, and the centre',
    tb.includes('خودکار در فایل نازل‌ها نوشته می‌شود') && tb.includes('۶۰۰ → ۲۴۳') && tb.includes('۱۴۹٫۹۰۰ → ۱۵۰٫۳۰۰') && tb.includes('‎−۴۰٫۱۰۰ → ‎−۴۰٫۰۵۰') && !/undefined|NaN/.test(tb), tb.slice(0, 400));
  const out = plain(h.out(B3));
  report('B3 ok run: the result names g_1*, the stations that followed it and each nozzle\'s picture', out.includes('X=۱۵۰٫۳۰۰') && out.includes('دنبال محور نازل ۱ جابه‌جا شد')
    && h.out(B3).includes(`${CAM}/api/evidence/image/aaaabbbbccccdddd0003`) && out.includes('تصویر نازل ۳'), out.slice(0, 300));
  report('B3 ok run: the log names the kind (محور نازل‌ها) at start and store, and the write', h.logs.some(l => l.startsWith('کالیبراسیون محور نازل‌ها: شروع'))
    && h.logs.some(l => l.startsWith('کالیبراسیون محور نازل‌ها: ذخیره شد')) && h.logs.some(l => l.includes(`آفست نازل‌ها از رکورد ${RID_AX}`)), h.logs.join(' | '));
}
// ------------------------------- warn: nothing is written until the click -------------------------------
{
  let allow = false;
  const { h } = axesRig({ h: { finish: () => axesFinish('warn', false), confirm: t => !t.includes('در فایل نازل‌ها نوشته شود') || allow } });
  const r = await h.run('vcalAxes()');
  const out = h.out(B3);
  report('B3 warn: stored, nothing written, nothing read back, the record not fetched', r === true && axOffsetPosts(h).length === 0 && h.ofKind('loadCalib').length === 0
    && h.camCalls(/^\/cal\/record\//).length === 0);
  report('B3 warn: «ثبت آفست‌ها در فایل نازل‌ها» offered with the record id (no «فعال کن»), the warn line says the click does both, the table is a proposal',
    out.includes(`onclick="vcalAxesAccept('${RID_AX}')"`) && !out.includes('vcalActivate(') && plain(out).includes('با «ثبت آفست‌ها در فایل نازل‌ها» هر دو انجام می‌شود')
      && plain(h.out('vcalB3Table')).includes('تا «ثبت آفست‌ها در فایل نازل‌ها» را نزنید'), plain(out).slice(0, 300));
  report('B3 warn: the button moves nothing, so it carries no data-motion', !/data-motion[^>]*vcalAxesAccept/.test(out));
  await h.run(`vcalAxesAccept('${RID_AX}')`);
  const ct = h.confirms[h.confirms.length - 1] || '';
  report('B3 warn, the click declined at its confirm: the record was read, nothing activated, nothing written',
    h.confirms.length === 2 && h.camCalls(/^\/cal\/record\//).length === 1 && h.camCalls(/^\/cal\/activate/).length === 0 && axOffsetPosts(h).length === 0);
  report('B3 warn: the click\'s confirm names the nozzles, the record, the centre and that those nozzles will lower on their own',
    ct.includes('آفست نازل‌های ۱، ۳، ۴') && ct.includes(RID_AX) && ct.includes('X=۱۵۰٫۳۰۰') && ct.includes('عمق فوکوس نازل‌های ۱، ۳، ۴') && !/undefined|NaN/.test(ct), ct);
  allow = true;
  const n0 = h.calls.length;
  const v = await h.run(`vcalAxesAccept('${RID_AX}')`);
  const after = h.calls.slice(n0);
  const at = re => after.findIndex(c => (c.kind === 'cam' || c.kind === 'server') && re.test(c.path));
  const iRec = at(/^\/cal\/record\//), iConf = after.findIndex(c => c.kind === 'confirm'), iAct = at(/^\/cal\/activate\?id=/), iPost = at(/^\/api\/calibration\/apply-offsets$/);
  report('B3 warn, the click: record read, confirm, cal/activate, then exactly one apply-offsets, in that order', v === true && iRec >= 0 && iRec < iConf && iConf < iAct && iAct < iPost
    && axOffsetPosts(h).length === 1 && after.filter(c => c.kind === 'cam' && c.path === `/cal/activate?id=${RID_AX}`).length === 1, `${v} ${iRec} ${iConf} ${iAct} ${iPost}`);
  const body = axOffsetPosts(h)[0] ? axOffsetPosts(h)[0].body : {};
  report('B3 warn, the click: the same body an ok verdict writes (nozzle_1 frame, nozzle 1 at 0, 0), then the file and the summary are read back',
    body.offset_frame === 'nozzle_1' && body.nozzles['1'].offset_x_mm === 0 && body.nozzles['1'].offset_y_mm === 0 && body.record_id === RID_AX
      && h.ofKind('loadCalib').length === 1 && after.some(c => c.kind === 'cam' && c.path === '/cal/active') && plain(h.out(B3)).includes('✓ آفست نازل‌های'));
  const h2 = harness();
  h2.page('VCAL.busy = true');
  await h2.run(`vcalAxesAccept('${RID_AX}')`);
  h2.page('VCAL.busy = false; PAGE_MOTION.set(99, "goPark")');
  await h2.run(`vcalAxesAccept('${RID_AX}')`);
  const pm = plain(h2.out(B3));
  h2.page('PAGE_MOTION.clear()');
  await h2.run("vcalAxesAccept('../../x')");
  await h2.run(`vcalAxesAccept('${RID_TOP}')`);
  report('the click is refused while a plan runs, beside a motion routine of this page (named), and for an id that is not a nozzle_axes record: nothing sent, no confirm',
    h2.calls.length === 0 && h2.confirms.length === 0 && pm.includes('پارک') && pm.includes('آفست‌ها در فایل نازل‌ها نوشته نشد'), pm.slice(0, 200));
}
// ------------------------- no nozzle 1, fail, ok but not activated: nothing written -------------------------
{
  const { h } = axesRig({ ticks: [3], sess: { nozzles: [3], raise: [[1, 2.3], [3, 1.2]] }, h: { finish: () => axesFinish('ok', true, { nozzles: [3] }) } });
  const r = await h.run('vcalAxes()');
  const ct = h.confirms[0] || '';
  report('B3 without nozzle 1: the confirm says nothing is written, and that nozzle 1 is raised first', ct.includes('نازل ۱ در این اجرا نیست') && ct.includes('نازل‌های ۱، ۳ طبق فرمان‌های قبلی')
    && !ct.includes('خودکار در فایل نازل‌ها') && !ct.includes('دنبال محور'), ct.slice(0, 300));
  report('B3 without nozzle 1: reference_nozzle_missing, nothing fetched, nothing written', r === true && axOffsetPosts(h).length === 0 && h.camCalls(/^\/cal\/record\//).length === 0
    && h.out(B3).includes(h.page('VISION_FA.reference_nozzle_missing({})')) && !h.out(B3).includes('vcalAxesAccept'));
}
for (const [what, fin, words] of [
  ['B3 fail', () => axesFinish('fail', false), 'هرگز فعال نمی‌شود'],
  ['B3 ok but not activated by the camera service', () => axesFinish('ok', false), 'سرویس دوربین آن را فعال نکرد'],
  ['B3 ok with a record id that is not a nozzle_axes one', () => axesFinish('ok', true, { rid: 'bottom_map-0a1b2c3d4e5f6789' }), 'این رکورد اندازه‌گیری محور نازل‌ها نیست'],
]) {
  const { h } = axesRig({ h: { finish: fin } });
  const r = await h.run('vcalAxes()');
  report(`${what}: nothing written, no button, and the line says why`, r === true && axOffsetPosts(h).length === 0 && !h.out(B3).includes('vcalAxesAccept') && plain(h.out(B3)).includes(words)
    && plain(h.out('vcalB3Table')).includes('چیزی در فایل نازل‌ها نوشته نمی‌شود'), plain(h.out(B3)).slice(0, 300));
}
// ------------------------------ the write refused, silent, or not vouched for ------------------------------
{
  let refuse = 'error';
  const { h } = axesRig({ h: { server: async path => {
    if (path !== '/api/calibration/apply-offsets') return 'default';
    if (refuse === 'error') return Object.assign(baseStatus(), { error: 'Offsets not applied: nozzle 4 is not fitted' });
    if (refuse === 'empty') return {};
    if (refuse === 'throw') throw new TypeError('Failed to fetch');
    return 'default';
  } } });
  await h.run('vcalAxes()');
  report('apply-offsets refused: its reason through translateRefusal, the file untouched, nothing read back, and a retry button', plain(h.out(B3)).includes('TR[Offsets not applied: nozzle 4 is not fitted]')
    && plain(h.out(B3)).includes('فایل دست نخورد') && h.ofKind('loadCalib').length === 0 && h.out(B3).includes(`vcalAxesAccept('${RID_AX}')`), plain(h.out(B3)).slice(-300));
  refuse = 'ok';
  const n0 = h.calls.length;
  const v = await h.run(`vcalAxesAccept('${RID_AX}')`);
  report('... the retry: the record is already active, so no cal/activate; one more apply-offsets, then the file read back', v === true && h.calls.slice(n0).filter(c => c.kind === 'cam' && /activate/.test(c.path)).length === 0
    && axOffsetPosts(h).length === 2 && h.ofKind('loadCalib').length === 1);
  for (const [mode, label] of [['empty', 'an answer that is not the server\'s'], ['throw', 'no answer at all']]) {
    refuse = mode;
    const { h: h2 } = axesRig({ h: { server: h.cfg.server } });
    await h2.run('vcalAxes()');
    report(`apply-offsets with ${label}: offsets_silent (unknown whether written), nothing read back, a retry button`, plain(h2.out(B3)).includes('معلوم نیست فایل نازل‌ها عوض شد یا نه')
      && h2.ofKind('loadCalib').length === 0 && h2.out(B3).includes(`vcalAxesAccept('${RID_AX}')`) && !plain(h2.out(B3)).includes('✓ آفست'));
  }
}
for (const [what, record, words, retry] of [
  ['a record that no longer hashes to its id (verified false)', (id, h) => ({ ok: true, id, verified: false, why: 'hash_mismatch', active: true, record: h.records[id] }), 'با پرونده‌اش نمی‌خواند', false],
  ['a record whose id is not the one asked for', (id, h) => ({ ok: true, id, verified: true, why: null, active: true, record: Object.assign(clone(h.records[id]), { id: 'nozzle_axes-ffffffffffffffff' }) }), 'با پرونده‌اش نمی‌خواند', false],
  ['the camera service gone when the record is read', () => ({ notV2: true }), 'سرویس دوربین جواب نمی‌دهد', true],
  ['a record whose proposal puts nozzle 1 off 0, 0', (id, h) => {
    const rec = clone(h.records[id]);
    rec.result.proposal.nozzles['1'].offset_x_mm = 0.002;
    return { ok: true, id, verified: true, why: null, active: true, record: rec };
  }, 'آفست نازل ۱ در پیشنهاد صفر نیست', false],
]) {
  const { h } = axesRig({ h: { record } });
  await h.run('vcalAxes()');
  const s = plain(h.out(B3));
  report(`the ok write with ${what}: nothing written${retry ? ', a retry button' : ''}`, axOffsetPosts(h).length === 0 && s.includes(words) && h.out(B3).includes('vcalAxesAccept') === retry, s.slice(-240));
}
// ------------------------------------ vcalOffsetsBody, field by field ------------------------------------
{
  const h = harness();
  const base = { id: RID_AX, kind: 'nozzle_axes', result: axesResult() };
  const body = rec => h.page(`vcalOffsetsBody(${JSON.stringify(rec)})`);
  const why = rec => { const b = body(rec); return b.bad ? b.bad.why + (b.bad.n ? ':' + b.bad.n : '') : 'ok'; };
  const mut = f => { const r = clone(base); f(r, r.result.proposal); return r; };
  const extra = mut((r, p) => { p.nozzles['3'].offset_source = 'x'; p.nozzles['3'].axis_pose = [1, 2]; p.nozzles['3'].skipped = null; p.extra = 1; });
  const b = body(extra).body;
  report('vcalOffsetsBody sends only what apply-offsets knows: record_id, frame, datum, centre, and per nozzle offset, focus, runout and phase',
    canon(b) === canon({ record_id: RID_AX, offset_frame: 'nozzle_1', datum_id: 'd1', bottom_camera_center: { x_mm: G1[0], y_mm: G1[1] }, nozzles: axesProposal(axesResult()).nozzles }), canon(b));
  const cases = [
    ['a record of another kind', mut(r => { r.kind = 'bottom_map'; }), 'not_axes'],
    ['an id that is not a record id', mut(r => { r.id = "nozzle_axes-x'); alert(1); ('"; }), 'not_axes'],
    ['no proposal (reference_nozzle_missing)', mut(r => { r.result.proposal = null; }), 'no_proposal'],
    ['a proposal whose nozzles is a list', mut((r, p) => { p.nozzles = [1]; }), 'no_proposal'],
    ['another frame', mut((r, p) => { p.offset_frame = 'top_camera_legacy'; }), 'frame'],
    ['no centre', mut((r, p) => { delete p.bottom_camera_center; }), 'centre'],
    ['a centre as text', mut((r, p) => { p.bottom_camera_center.x_mm = '150.3'; }), 'centre'],
    ['a centre beyond 1000 mm', mut((r, p) => { p.bottom_camera_center.y_mm = 1000.5; }), 'centre'],
    ['nozzle 13', mut((r, p) => { p.nozzles['13'] = { offset_x_mm: 0, offset_y_mm: 0 }; }), 'nozzle_key'],
    ['nozzle "01"', mut((r, p) => { p.nozzles['01'] = { offset_x_mm: 0, offset_y_mm: 0 }; }), 'nozzle_key'],
    ['nozzle "0"', mut((r, p) => { p.nozzles['0'] = { offset_x_mm: 0, offset_y_mm: 0 }; }), 'nozzle_key'],
    ['an offset as text', mut((r, p) => { p.nozzles['3'].offset_y_mm = '0.14'; }), 'nozzle:3'],
    ['an offset of null', mut((r, p) => { p.nozzles['4'].offset_x_mm = null; }), 'nozzle:4'],
    ['a fractional focus', mut((r, p) => { p.nozzles['3'].focus_z_steps = 243.5; }), 'nozzle:3'],
    ['a negative focus', mut((r, p) => { p.nozzles['3'].focus_z_steps = -1; }), 'nozzle:3'],
    ['a negative runout', mut((r, p) => { p.nozzles['4'].wobble_um = -0.1; }), 'nozzle:4'],
    ['a runout over 1000 um', mut((r, p) => { p.nozzles['4'].wobble_um = 1000.5; }), 'nozzle:4'],
    ['a phase beyond 360', mut((r, p) => { p.nozzles['1'].wobble_phase_deg = 361; }), 'nozzle:1'],
    ['nozzle 1 off 0', mut((r, p) => { p.nozzles['1'].offset_y_mm = -0.001; }), 'nozzle_1'],
    ['no nozzle 1', mut((r, p) => { delete p.nozzles['1']; }), 'nozzle_1'],
  ];
  const wrong = cases.filter(([, rec, w]) => why(rec) !== w).map(([n, rec, w]) => `${n}: ${why(rec)} (want ${w})`);
  report(`vcalOffsetsBody refuses ${cases.length} malformed proposals, each with its reason`, wrong.length === 0, wrong.join(' | '));
  const lax = body(mut((r, p) => { p.datum_id = 7; delete p.nozzles['3'].focus_z_steps; p.nozzles['4'].wobble_um = null; delete p.nozzles['4'].wobble_phase_deg; })).body;
  report('vcalOffsetsBody: a datum that is not text goes as null; a missing focus or runout is left out, never sent as null',
    lax && lax.datum_id === null && !('focus_z_steps' in lax.nozzles['3']) && !('wobble_um' in lax.nozzles['4']) && !('wobble_phase_deg' in lax.nozzles['4']) && lax.nozzles['4'].focus_z_steps === 244);
  report('every reason vcalOffsetsBody gives has its Persian', ['not_axes', 'unverified', 'no_proposal', 'frame', 'centre', 'nozzle_1', 'nozzle', 'nozzle_key']
    .every(k => h.page(`Object.prototype.hasOwnProperty.call(VCAL_OFFSETS_WHY_FA, ${JSON.stringify(k)})`)));
}
// ------------------------------- the plan's own checks, as functions -------------------------------
{
  const h = harness({ status: clone(AX_STATUS) });
  const st = Object.assign(baseStatus(), AX_STATUS);
  const chk = (steps, from = 0, s = st) => h.page(`vcalAxesMoveCheck(${JSON.stringify(steps)}, ${from}, ${JSON.stringify(s)})`);
  const plan = axesSessionFor().steps;
  report('vcalAxesMoveCheck passes the session\'s plan', chk(plan) === null, canon(chk(plan)));
  const noRaise1 = plan.filter((o, k) => !(o.op === 'z' && o.nozzle === 1 && o.mm === 0 && k < plan.findIndex(x => x.op === 'moveto')));
  const r1 = chk(number(noRaise1));
  report('... a move with nozzle 1 still down (its raise left out): down_at_move, naming nozzle 1 and the move', r1 && r1.detail.why === 'down_at_move' && canon(r1.detail.nozzles) === '[1]'
    && number(noRaise1)[r1.detail.k - 1].op === 'moveto', canon(r1));
  const noRaise3 = number(plan.filter((o, k) => !(k < 3 && o.op === 'z' && o.nozzle === 3)));
  const r3 = chk(noRaise3);
  report('... nozzle 3 believed down at the start and never raised: down_at_move [3]', r3 && r3.detail.why === 'down_at_move' && canon(r3.detail.nozzles) === '[3]', canon(r3));
  const short = number(plan.map((o, k) => (o.op === 'wait' && plan[k - 1] && plan[k - 1].op === 'z' && plan[k - 1].nozzle === 1 && plan[k - 1].mm === 0 ? Object.assign({}, o, { ms: 500 }) : o)));
  const r4 = chk(short);
  report('... a raise followed by too short a wait: raise_not_waited (500 of 530 ms)', r4 && r4.detail.why === 'raise_not_waited' && r4.detail.waited === 500 && r4.detail.owed === 530, canon(r4));
  report('... with no head reset, or no Z scale: z_unknown (nothing can be vouched for)', chk(plan, 0, Object.assign({}, st, { z_homed: false })).detail.why === 'z_unknown'
    && chk(plan, 0, Object.assign({}, st, { z_cfg: {} })).detail.why === 'z_unknown');
  report('... a nozzle the reset did not home is not counted down (its height is unknown; the confirm says so)', chk(noRaise3, 0, Object.assign({}, st, { z_unhomed: [3] })) === null);
  report('vcalRNet passes 7 x 800 and back; refuses a nozzle whose turns do not add up to 0', h.page(`vcalRNet(${JSON.stringify(plan)})`) === null
    && canon(h.page(`vcalRNet(${JSON.stringify(plan.filter(o => !(o.op === 'r' && o.nozzle === 4 && o.steps < 0)))})`)) === canon({ reason: 'bad_plan', detail: { k: null, why: 'r_net', n: 4, net: 5600 } }));
  const env = `vcalEnvelope(${JSON.stringify(plan)}, [150, 80], ${JSON.stringify(axesSessionFor().envelope())}, ${JSON.stringify(st)}, 'axes')`;
  const ce = (steps, from) => h.page(`vcalCheckEnvelope(${JSON.stringify(steps)}, ${from}, ${env})`);
  const mv = (x, y) => [{ op: 'moveto', x, y, i: 0 }];
  const cw = steps => { const r = ce(steps, 0); return r ? r.detail.why : null; };
  report('vcalCheckEnvelope (axes): a stop within 2 mm per axis of a confirmed station passes; 2.01 mm off is plan_outside_envelope (station)',
    cw(mv(192.1, 77.8)) === null && cw(mv(212, 82.1)) === null && cw(mv(192.11, 79.8)) === 'station' && cw(mv(150, 82.01)) === 'station',
    [mv(192.1, 77.8), mv(212, 82.1), mv(192.11, 79.8), mv(150, 82.01)].map(cw).join());
  const zs = [[3, 2.6123], [3, 2.8002], [6, 1], [3, -0.1]].map(([n, mm]) => cw([{ op: 'z', nozzle: n, mm, i: 0 }]));
  report('vcalCheckEnvelope (axes): a Z between 0 and the deepest the confirm sent that nozzle passes; deeper, or for a nozzle it never sent, is unconfirmed_z',
    zs.join() === ',unconfirmed_z,unconfirmed_z,unconfirmed_z', zs.join());
  const rs = [[3, 800], [3, 801], [6, 800]].map(([n, steps]) => cw([{ op: 'r', nozzle: n, steps, i: 0 }]));
  report('vcalCheckEnvelope (axes): R stays exact (an R the confirm did not list is unconfirmed_r)', rs.join() === ',unconfirmed_r,unconfirmed_r', rs.join());
  report('vcalCheckEnvelope for blocks 1 and 2 is unchanged: a Z the confirm did not list is refused even when shallower', h.page(`vcalCheckEnvelope([{ op: 'z', nozzle: 3, mm: 1.0, i: 0 }], 0, vcalEnvelope(${JSON.stringify(plan)}, [150, 80], null, ${JSON.stringify(st)}, 'tipgrid'))`).detail.why === 'unconfirmed_z');
  report('every bad_plan why block 3 adds has its Persian', ['down_at_move', 'raise_not_waited', 'r_net', 'recentre_mm', 'z_unknown', 'unconfirmed_z', 'unconfirmed_r']
    .every(k => h.page(`Object.prototype.hasOwnProperty.call(VCAL_PLAN_WHY_FA, ${JSON.stringify(k)})`)));
}
// ---------------------------------- refused before anything moves ----------------------------------
for (const [what, o, look] of [
  ['the plan leaves nozzle 1 down at its first move', { sess: { mutatePlan: ops => ops.filter((x, k) => !(x.op === 'z' && x.nozzle === 1 && x.mm === 0 && k < ops.findIndex(y => y.op === 'moveto'))) } }, 'down_at_move'],
  ['the plan never raises nozzle 3 (down at the start)', { sess: { mutatePlan: ops => ops.filter((x, k) => !(k < 3 && (x.op === 'z' || x.op === 'wait'))) } }, 'down_at_move'],
  ['the plan does not wait for nozzle 1\'s raise before the first move', { sess: { mutatePlan: ops => ops.map((x, k) => (ops[k + 1] && ops[k + 1].op === 'moveto' && x.op === 'wait' && k < ops.findIndex(y => y.op === 'moveto') ? Object.assign({}, x, { ms: 300 }) : x)) } }, 'raise_not_waited'],
  ['nozzle 4\'s turns do not add up to 0', { sess: { mutatePlan: ops => ops.filter(x => !(x.op === 'r' && x.nozzle === 4 && x.steps < 0)) } }, 'r_net'],
  ['the session allows the stations 3 mm (the page asked for 2)', { sess: { recentre_mm: 3 } }, 'recentre_mm'],
  ['the session does not say how far the stations may follow', { sess: { recentre_mm: null } }, 'recentre_mm'],
]) {
  const { h } = axesRig(o);
  const r = await h.run('vcalAxes()');
  report(`B3, ${what}: bad_plan (${look}) before the confirm, nothing sent, the session cancelled`, r === false && h.ofKind('api').length === 0 && h.confirms.length === 0
    && h.camCalls(/\/cancel$/).length === 1 && h.out(B3).includes(look) && plain(h.out(B3)).includes('هیچ حرکتی شروع نشد'), plain(h.out(B3)).slice(0, 200));
}
{
  // The form: nothing begins without a nozzle, or with a window, a Z wait or an R wait out of range.
  for (const [what, ticks, inputs, word] of [
    ['no nozzle ticked', [], {}, 'هیچ نازلی برای اندازه‌گیری تیک نخورده'],
    ['a focus window of 1.25 mm', [1, 3], { vcalFocusWin: '1.25' }, 'بازه‌ی جستجوی فوکوس'],
    ['an empty focus window', [1, 3], { vcalFocusWin: '' }, 'بازه‌ی جستجوی فوکوس'],
    ['an R wait of 11 ms per step', [1, 3], { vcalRMsPerStep: '11' }, 'انتظار برای هر گام چرخش R'],
    ['a Z wait of 50 ms per mm', [1, 3], { vcalZMsPerMm: '50' }, 'انتظار برای هر میلی‌متر بالا رفتن Z'],
  ]) {
    const h = harness({ inputs });
    h.page(`VCAL.b3Ticks = new Set(${JSON.stringify(ticks)})`);
    const r = await h.run('vcalAxes()');
    report(`B3 form, ${what}: refused before any begin, nothing sent`, r === false && h.cam.began === 0 && h.calls.length === 0 && plain(h.out(B3)).includes(word), plain(h.out(B3)).slice(0, 160));
  }
  // A ticked nozzle the last head reset did not home goes in the request; the session skips it, and
  // the confirm says so.
  const { h } = axesRig({ ticks: [1, 2, 3, 4], sess: { skipped: [{ nozzle: 2, reason: 'nozzle_unhomed' }], unhomed: [2] }, h: { status: Object.assign(clone(AX_STATUS), { z_unhomed: [2] }), confirm: false } });
  await h.run('vcalAxes()');
  const ct = h.confirms[0] || '';
  report('B3: a ticked unhomed nozzle is asked for, and the confirm says the session sets it aside and that its height is unknown',
    canon(h.camCalls(/^\/session\/begin$/)[0].body.params.nozzles) === '[1,2,3,4]' && ct.includes('نازل ۲ کنار گذاشته می‌شود: در آخرین ریست هد به سنسور بالا نرسید') && ct.includes('ارتفاع نازل‌های ۲ معلوم نیست'),
    ct.split('\n').filter(l => l.includes('۲')).join(' | '));
}
// ------------------------------- ended part-way: nothing more sent -------------------------------
async function axesMid(name, o, expectText, more) {
  const { h, sess } = axesRig(o);
  const r = await h.run('vcalAxes()', o.tick);
  const s = plain(h.out(B3));
  const ok = r === false && h.nothingAfterCancel() && h.camCalls(/\/cancel$/).length === 1 && s.includes(expectText) && h.page('VCAL.busy') === false && h.errors.length === 0
    && axOffsetPosts(h).length === 0;
  report(name, ok && (!more || more(h, s, sess)), `${r}, cancel ${h.camCalls(/\/cancel$/).length}, after ${h.nothingAfterCancel()}, ${h.errors.map(e => e.message).join('|')}: ${s.slice(0, 200)}`);
  return h;
}
const zTo = (h, n, mm) => h.ofKind('api').filter(c => c.path === `/api/head/z-to?nozzle=${n}&mm=${mm.toFixed(4)}`).length;
await axesMid('B3 re-plan: a focus deeper than the sweep went (2.85 > 2.80 mm): unconfirmed_z, none of it sent', { sess: { peaks: { 1: 2.85, 3: 2.36, 4: 2.48 } } },
  'unconfirmed_z', (h, s) => zTo(h, 1, 2.85) === 0 && s.includes('هیچ حرکتی از برنامه‌ی تازه انجام نشد'));
await axesMid('B3 re-plan: a Z for a nozzle the confirm never sent down (6): unconfirmed_z', { sess: { mutate: (t, why) => (why === 'peak' ? [{ op: 'z', nozzle: 6, mm: 1 }].concat(t) : t) } },
  'unconfirmed_z', h => h.ofKind('api').filter(c => /nozzle=6/.test(c.path)).length === 0);
await axesMid('B3 re-plan: stations following nozzle 1\'s axis by 2.5 mm (a session past its own limit): plan_outside_envelope (station), no move sent',
  { sess: { axis1: [152.5, 79.85], forceRecentre: true } }, 'هر جای تأییدشده‌ی نازل‌ها', h => h.ofKind('api').filter(c => c.path.startsWith('/api/moveto')).length === 0);
await axesMid('B3 re-plan: a move with nozzle 1 left down (the raise dropped): down_at_move, the move not sent', { sess: { mutate: (t, why) => (why === 'recentre' ? t.slice(2) : t) } },
  'down_at_move', h => h.ofKind('api').filter(c => c.path.startsWith('/api/moveto')).length === 0);
await axesMid('B3 re-plan: a raise not waited for before the move: raise_not_waited', { sess: { mutate: (t, why) => (why === 'recentre' ? [t[0], Object.assign({}, t[1], { ms: 120 })].concat(t.slice(2)) : t) } },
  'raise_not_waited', h => h.ofKind('api').filter(c => c.path.startsWith('/api/moveto')).length === 0);
await axesMid('B3 re-plan: turns that no longer add up to 0 (the turn back dropped): r_net, no turn sent', { sess: { mutate: (t, why) => (why === 'peak' ? t.filter(x => !(x.op === 'r' && x.steps < 0)) : t) } },
  'r_net', h => h.ofKind('api').filter(c => c.path.startsWith('/api/head/r')).length === 0);
await axesMid('B3: a sweep that did not change the image (z_not_moved): the run ends there, nozzle 3 named as maybe down at the sweep\'s last depth', { sess: { peaks: { 1: 2.42, 3: 'flat', 4: 2.48 } } },
  'تصویر با تغییر عمق نازل ۳ عوض نشد', (h, s) => s.includes('نازل ۳ ممکن است پایین باشد') && s.includes('۲٫۸۰') && h.ofKind('api').filter(c => /nozzle=4/.test(c.path)).length === 0);
await axesMid('B3: «لغو» at the ask: cancelled with nozzle 3 down, nothing after', {
  sess: { notFound: (i, s) => s.steps[i].nozzle === 3 && !s.steps[i].rejog }, tick: hh => { if (hh.page('VCAL.askResolve !== null')) hh.page('vcalAnswer(false)'); },
}, 'در مرحله‌ی پرسش لغو شد', (h, s) => s.includes('نازل ۳ ممکن است پایین باشد'));
// ------------------------------- the ask, a skipped nozzle, the live lines -------------------------------
{
  let askHtml = '', askLog = '';
  const { h, sess } = axesRig({ sess: { notFound: (i, s) => s.steps[i].nozzle === 3 && !s.steps[i].rejog && !s.asks[3] } });
  h.status0x = 150; h.status0y = 80;
  const r = await h.run('vcalAxes()', async hh => {
    if (hh.page('VCAL.askResolve !== null')) {
      askHtml = hh.out(B3);
      askLog = plain(hh.page('VCAL.log.join("\\n")'));
      hh.status.x = round4(hh.status.x + 0.4);    // the operator's jog, with nozzle 3 down
      hh.page('vcalAnswer(true)');
    }
  });
  const moves = h.ofKind('api').filter(c => c.path.startsWith('/api/moveto')).map(c => c.path);
  report('B3 ask: «ادامه» (data-motion) and «لغو», the text asks for a jog of nozzle 3, and the live line says its tip was not found',
    askHtml.includes('data-motion onclick="vcalAnswer(true)"') && askHtml.includes('onclick="vcalAnswer(false)"') && plain(askHtml).includes('نوک نازل ۳ در تصویر دوربین پایین نیست')
      && askLog.includes('نوک نازل ۳ در تصویر پیدا نشد (پرسش ۱ از ۳)') && !askHtml.includes('متن سرور'), plain(askHtml).slice(0, 200));
  report('B3 ask: after the jog the run goes on and completes; the next station is the planned one (the jog moves no station), and the offsets are written',
    r === true && sess.asks[3] === 1 && moves.join(' ') === '/api/moveto?x=190.4000&y=79.6500 /api/moveto?x=210.3000&y=79.9500' && axOffsetPosts(h).length === 1, `${r} ${moves.join(' ')}`);
  report('B3 ask: no nozzle was down at any gantry move all the same', axReplay(h, { 1: 2.3, 3: 1.2 }).bad.length === 0);
}
{
  const lines = new Set();
  const { h } = axesRig({ sess: { peaks: { 1: 2.42, 3: 'edge', 4: 2.48 } },
    h: { finish: () => axesFinish('ok', true, { nozzles: [1, 4], skipped: { 3: { skipped: 'focus_not_found', a: 1.3, b: 2.8 } } }) } });
  const r = await h.run('vcalAxes()', hh => { lines.add(plain(hh.page('VCAL.log.join("\\n")'))); });
  const apis = h.ofKind('api').map(c => c.path);
  const lastSweep3 = apis.indexOf('/api/head/z-to?nozzle=3&mm=2.8000');
  report('B3 focus_not_found: nozzle 3 is raised right after its sweep, never turned, and the run goes on to nozzle 4', r === true && lastSweep3 > 0
    && apis[lastSweep3 + 1] === '/api/head/z-to?nozzle=3&mm=0.0000' && !apis.some(p => p.startsWith('/api/head/r?nozzle=3')) && apis.some(p => p.startsWith('/api/head/r?nozzle=4')));
  report('B3 focus_not_found: the live line said so, and the table names nozzle 3 as set aside', [...lines].some(l => l.includes('تیز نشد؛ این نازل بالا برده و کنار گذاشته می‌شود'))
    && plain(h.out('vcalB3Table')).includes('کنار گذاشته شد: بین ۱٫۳۰ و ۲٫۸۰ mm تیز نشد'));
  const body = axOffsetPosts(h)[0] ? axOffsetPosts(h)[0].body : null;
  report('B3 focus_not_found: the offsets written are nozzle 1\'s and 4\'s only', body && Object.keys(body.nozzles).join() === '1,4');
  const seen = [...lines].join('\n');
  report('B3 live lines: the tip found, each depth of the sweep, the focus found, the angles, and the stations following nozzle 1',
    seen.includes('نازل ۱ پیدا شد') && seen.includes('جستجوی فوکوس نازل ۱: عمق ۱٫۳۰ mm (۱ از ۷)') && seen.includes('تیزترین تصویر در ۲٫۴۲ mm (۲۴۲ گام)')
      && seen.includes('نازل ۱ در یکی از ۸ زاویه دیده شد') && seen.includes('دنبال محور نازل ۱ جابه‌جا شد'), seen.slice(0, 300));
}
{
  const { h } = axesRig({ sess: { peaks: { 1: 2.42, 3: 'edge', 4: 2.48 } },
    h: { finish: () => axesFinish('ok', true, { nozzles: [1, 4], skipped: { 3: { skipped: 'r_not_turned', n: 3, fit: 'mean', tip_spread_um: 0.4, floor_um: 3 } } }) } });
  const r = await h.run('vcalAxes()');
  const tb = plain(h.out('vcalB3Table'));
  report('B3 r_not_turned: nozzle 3 is set aside in the table with its tip movement and the floor, and no offset is written for it',
    r === true && tb.includes('کنار گذاشته شد: نوکش در هشت زاویه ۰٫۴۰ µm جابه‌جا شد (حد ۳٫۰ µm)') && axOffsetPosts(h).length === 1
      && Object.keys(axOffsetPosts(h)[0].body.nozzles).join() === '1,4', tb.slice(0, 300));
  const fin = plain(h.out(B3));
  report('B3 r_not_turned: the finish summary says R did not turn nozzle 3, that it was set aside, and that no offset is written for it',
    fin.includes('R نازل‌های ۳ را نچرخاند') && fin.includes('برایشان آفستی نوشته'), fin.slice(-400));
}
{
  // Two presses at once: the second is told the first is not done, and only the first asks and writes.
  let allowed = true;
  const { h } = axesRig({ h: { finish: () => axesFinish('warn', false), confirm: () => allowed } });
  await h.run('vcalAxes()');
  const c0 = h.confirms.length;                       // the run's own start confirm is not the click's
  const twice = await h.run(`Promise.all([vcalAxesAccept('${RID_AX}'), vcalAxesAccept('${RID_AX}')])`);
  report('B3 «ثبت آفست‌ها» pressed twice at once: one confirm and one apply-offsets write; the second press says the first is not done',
    Array.isArray(twice) && twice[0] === true && twice[1] === false && h.confirms.length - c0 === 1 && axOffsetPosts(h).length === 1
      && plain(h.out(B3)).includes('هنوز تمام نشده است'), `${JSON.stringify(twice)}; confirms ${h.confirms.length}, posts ${axOffsetPosts(h).length}`);
  report('B3 «ثبت آفست‌ها»: the busy flag is clear once the write is done', h.page('VCAL.offsetsBusy') === false);
  allowed = false;
  const declined = await h.run(`vcalAxesAccept('${RID_AX}')`);
  report('B3 «ثبت آفست‌ها» declined at its confirm: nothing more written, and the flag is clear so the next press asks again',
    declined === false && h.confirms.length - c0 === 2 && axOffsetPosts(h).length === 1 && h.page('VCAL.offsetsBusy') === false);
}
{
  // An id that is not a nozzle_axes record is said so in the B3 block, not dropped without a word.
  const { h } = axesRig({ h: { finish: () => axesFinish('warn', false) } });
  await h.run('vcalAxes()');
  const n0 = h.calls.length;
  const v = await h.run("vcalAxesAccept('../../x')");
  report('B3 «ثبت آفست‌ها» with an id that is not a nozzle_axes record: says nothing was written, and sends nothing',
    v === false && h.calls.length === n0 && axOffsetPosts(h).length === 0 && plain(h.out(B3)).includes('این شناسه رکورد محور نازل‌ها نیست')
      && plain(h.out(B3)).includes('چیزی در فایل نازل‌ها نوشته نشد'), plain(h.out(B3)).slice(-200));
}
{
  const h = harness();
  const evil = '<img src=x onerror=alert(1)>';
  const bad = [];
  for (const stage of ['ask', 'locate', 'sweep', 'angle', 'closure', 'zzz', evil]) {
    for (const l of [{ stage }, { stage, nozzle: evil, u: evil, v: evil, r_px: evil, z_mm: evil, sweep: evil, sweeps: evil, sharpness: evil, skipped: 'focus_not_found', a: evil, b: evil, focus_mm: evil,
      runout_um: evil, rms_um: evil, recentre: 'beyond_limit', shift_mm: evil, limit_mm: evil, asked: evil, max_asks: evil }, { stage, recentre: 'applied', shift_mm: [evil, evil] }]) {
      const s = h.page(`vcalLiveFa('axes', ${JSON.stringify(l)})`);
      if (typeof s !== 'string' || s.includes('<img') || /undefined|NaN|\[object/.test(s)) bad.push(`${stage}: ${String(s).slice(0, 80)}`);
    }
  }
  report('B3 live lines with nothing, or hostile strings, in every field: words, escaped, never undefined', bad.length === 0, bad.slice(0, 3).join(' | '));
  const t = h.page(`vcalAxesTable(${JSON.stringify({ nozzles: { 3: { skipped: evil }, [evil]: {}, 4: { runout_um: evil, focus_z_steps: evil } }, proposal: { bottom_camera_center: evil, nozzles: { 4: { offset_x_mm: evil } } } })}, ${JSON.stringify({ offset_frame: 'nozzle_1', nozzles: { 4: { offset_x_mm: evil } } })}, 'none')`);
  report('the B3 table with hostile values: escaped, a key that is not a nozzle number left out', !t.includes('<img') && !/undefined|NaN/.test(t) && plain(t).includes('نامعلوم'), plain(t).slice(0, 200));
  const t2 = plain(h.page(`vcalAxesTable(${JSON.stringify(axesResult())}, ${JSON.stringify({ offset_frame: 'top_camera_legacy', nozzles: { 3: { offset_x_mm: 20 } } })}, 'proposed')`));
  report('the B3 table does not show a file in the old frame as «قبل» (it would read as a change it is not)', t2.includes('عددهای «قبل» نامعلوم‌اند') && !t2.includes('۲۰٫۰۰۰'), t2.slice(0, 200));
  const ns = plain(h.page('VISION_FA.not_settled({ what: "sharpness", t: 2.5, spread: 0.042, tol: 0.03 })'));
  report('not_settled for a sharpness words its spread as a percentage of the mean, not as px', ns.includes('۴٫۲٪') && ns.includes('۳٫۰٪') && !ns.includes('px'), ns);
  report('the run kinds in the log are Persian: صفحه، دوربین پایین، محور نازل‌ها', h.page('[VCAL_KIND_FA.plate, VCAL_KIND_FA.tipgrid, VCAL_KIND_FA.axes].join("|")') === 'صفحه|دوربین پایین|محور نازل‌ها');
}
// ------------------------------------- the nozzle list -------------------------------------
{
  const h = harness({ status: { z_unhomed: [2] } });
  h.page('vcalB3Render()');
  const box = h.out('vcalNozList');
  const boxes = [...box.matchAll(/<input type="checkbox" id="vcalNoz(\d+)"( checked)?/g)];
  report('the nozzle list: one checkbox per fitted nozzle, 1, 3, 4 and 6 ticked by default, nozzle 2 marked as not homed (and only it)',
    boxes.length === 8 && boxes.filter(m => m[2]).map(m => m[1]).join() === '1,3,4,6' && (box.match(/ریست هد بالا رفتنش را ندید/g) || []).length === 1
      && /id="vcalNoz2"[^<]*<\/label>|id="vcalNoz2"[\s\S]*?ریست هد بالا رفتنش را ندید[\s\S]*?<\/label>/.test(box) && box.includes('onchange="vcalB3Tick(2, this.checked)"'));
  h.page('vcalB3Tick(2, true); vcalB3Tick(6, false); vcalB3Tick("x", true); vcalB3Tick(13, true); vcalB3Tick(0, true); vcalB3Tick(4, "yes")');
  report('vcalB3Tick: a tick adds, an untick (or anything not true) removes, and nothing outside 1..12 is taken', h.page('Array.from(VCAL.b3Ticks).sort((a, b) => a - b).join()') === '1,2,3');
  h.page('machineState.nozzle_count = 3; machineState.z_cfg = { z_pulses_per_mm: 100, nozzle_count: 3 }; VCAL.b3Ticks = new Set([1, 3, 4, 6])');
  report('vcalAxesParams sends only the ticked nozzles that are fitted', canon(h.page('vcalAxesParams()').params.nozzles) === '[1,3]', canon(h.page('vcalAxesParams()')));
}

// ================================== block 2-a: the automatic focus of one nozzle's tip ==================================
// The camera service's FocusSession as data - scripts/fixtures/focus_session_contract.json is the wire contract both sides test against - and
// fed to the REAL page code. EVERY NUMBER HERE IS SIMULATED: no frame of this machine's bottom camera has been scored and no nozzle has moved.
// The twin below is checked against the fixture's own examples first, so a twin that drifts from the contract fails there, not silently.
const FB = FXC.begin.response_example, FSAMP = FXC.sample, FFIN = FXC.finish;
const FOCUS_STATUS = (o = {}) => ({ z_heights: Object.assign(baseStatus().z_heights, { z_1: 600, z_2: 600, z_3: 400 }, o.z || {}) });
const fstrip = ops => ops.map(o => { const c = Object.assign({}, o); delete c.i; delete c.why_fa; return c; });
const FW = mm => Math.round(300 + 100 * Math.abs(mm));                 // vision_session._wait_ms at the form's 100 ms/mm
const fz = (n, mm) => ({ op: 'z', nozzle: n, mm });
const fmeas = (n, stage, z) => ({ op: 'measure', what: 'focus', cam: 'bottom', frames: 3, nozzle: n, stage, z_mm: z });
const fPath = op => (op.op === 'z' ? `/api/head/z-to?nozzle=${op.nozzle}&mm=${op.mm.toFixed(4)}` : op.op === 'moveto' ? `/api/moveto?x=${op.x.toFixed(4)}&y=${op.y.toFixed(4)}`
  : op.op === 'r' ? `/api/head/r?nozzle=${op.nozzle}&steps=${op.steps}` : `/api/camera/light?cam=${op.cam}&state=${op.state}`);
const FOK = FFIN.response_ok_example.result;
// o: nozzle, zRef, rel, raise [[nozzle, mm]], maxMoves, score(z, s), estimate (mm), stopFail (a reason that ends the scan), failAt (depth index that ends it with a reason),
// verifyScore, envDepths (the envelope's depth budget), mutatePlan(ops), mutateTail(tail, kind, s) (a faulty session), sampleHook(i, op, s, body) (an answer of its own),
// zLimit (the deepest Z the host will send, as the service gets it from the status: the bottom is cut at it, as vision_session.focus_envelope does).
// fitMeans is vision_core._mean_fit: the least-squares trend and the residual jitter of the depths' mean brightness.
function fitMeans(m) {
  if (!m || m.length < 2 || !m.every(v => Number.isFinite(v) && v > 0)) return null;
  const n = m.length, avg = m.reduce((a, c) => a + c, 0) / n, xs = m.map((_, i) => i - (n - 1) / 2), sxx = xs.reduce((a, x) => a + x * x, 0);
  const slope = xs.reduce((a, x, i) => a + x * (m[i] - avg), 0) / sxx, res = m.map((v, i) => v - (avg + slope * xs[i]));
  return { trend: Math.abs(slope) * (n - 1) / avg, jitter: (Math.max(...res) - Math.min(...res)) / avg };
}
function focusSession(o = {}) {
  const N = o.nozzle === undefined ? 1 : o.nozzle;
  const zRef = o.zRef === undefined ? 6.0 : o.zRef;
  const rel = o.rel || [-2.0, 0.5], step = 0.25;
  const zLimit = o.zLimit === undefined ? null : o.zLimit;
  const top = round4(Math.max(zRef + rel[0], step)), bottomWanted = round4(zRef + rel[1]);
  const clamped = zLimit !== null && bottomWanted > zLimit + 1e-9, bottom = clamped ? round4(zLimit) : bottomWanted;
  const maxDepths = 1 + Math.floor((bottom - top) / step + 1e-9);
  const raise = o.raise === undefined ? [[2, 6.0], [3, 4.0]] : o.raise;
  const s = { N, zRef, top, bottom, maxDepths, maxMoves: o.maxMoves === undefined ? maxDepths + 2 : o.maxMoves, rows: [], posted: [], steps: null, falls: 0, verdict: null,
    reason: null, detail: {}, verify: null, estimate: null, sent: top, raise };
  const ops = [{ op: 'light', cam: 'lower', state: 1 }];
  raise.forEach(([n]) => ops.push(fz(n, 0)));
  if (raise.length) ops.push({ op: 'wait', ms: FW(Math.max(...raise.map(r => r[1]))) });
  ops.push(fz(N, top), { op: 'wait', ms: FW(zRef - top) }, Object.assign(fmeas(N, 'scan', top), { pose: 0 }));
  s.steps = number(o.mutatePlan ? o.mutatePlan(ops) : ops);
  s.envelope = () => ({ moves: 0, measures: 1, half_x_mm: 0, half_y_mm: 0,
    z: s.steps.filter(x => x.op === 'z').map(x => ({ nozzle: x.nozzle, mm: x.mm })), r: [], nozzle_down: N, z_known: true, z_unknown: [],
    z_max: [{ nozzle: N, mm: o.zMax === undefined ? bottom : o.zMax }],
    focus: { nozzle: N, z_ref_mm: zRef, z_ref_steps: Math.round(zRef * 100), window_rel_mm: rel.slice(), window_abs_mm: [top, bottom], step_mm: step, max_depths: o.envDepths === undefined ? maxDepths : o.envDepths,
      max_z_moves: s.maxMoves, raised: raise.map(r => r[0]), left_at: FB.envelope.focus.left_at, z_max_mm: zLimit, bottom_clamped: clamped } });
  s.begin = () => ({ ok: true, session_id: 's1', kind: 'focus', record_kind: null, disposition: 'report', executor: null, cam: 'bottom', stage: 'bootstrap', next_i: 0,
    steps: clone(s.steps), envelope: s.envelope() });
  const scoreAt = z => {
    if (o.score) return o.score(z, s);
    const k = FOK.depths_mm.findIndex(d => Math.abs(d - z) < 1e-6);
    return k >= 0 ? FOK.scores[k] : FOK.scores[FOK.scores.length - 1] * 0.5;
  };
  const bestRow = () => s.rows.reduce((b, r) => (b === null || r.score > b.score ? r : b), null);
  const replace = (i, tail, kind) => {
    const t = o.mutateTail ? o.mutateTail(tail, kind, s) : tail;
    s.steps = number(s.steps.slice(0, i + 1).concat(t));
    return s.steps.slice(i + 1);
  };
  const move = (to, from) => [fz(N, to), { op: 'wait', ms: FW(to - from) }];
  const fail = (i, reason, extra, live) => {
    s.verdict = 'fail'; s.reason = reason;
    const b = bestRow();
    s.detail = Object.assign({ nozzle: N, direction: reason === 'focus_peak_above_window' ? 'up' : reason === 'focus_peak_below_window' ? 'down' : null, z_ref_mm: zRef,
      left_at_mm: zRef, window_abs_mm: [top, bottom], best_mm: b ? b.z : null }, extra || {});
    const tail = replace(i, move(zRef, s.sent), 'restore');
    s.sent = zRef;
    return { ok: true, live: Object.assign(live, { failed: reason, failed_detail: clone(s.detail) }), replace_remaining: tail };
  };
  s.sample = (i, body) => {
    const op = s.steps[i];
    s.posted.push({ i, status: body.status });
    const hooked = o.sampleHook ? o.sampleHook(i, op, s, body) : undefined;
    if (hooked) return hooked;
    const k0 = FOK.depths_mm.findIndex(d => Math.abs(d - op.z_mm) < 1e-6);
    const z = op.z_mm, sc = scoreAt(z), sigma = 1.2e-6, mean = o.mean ? o.mean(z) : (k0 >= 0 && !o.score ? FOK.means[k0] : 118.4), sat = o.sat ? o.sat(z) : 0;
    const live = { stage: op.stage, nozzle: N, z_mm: z, rel_mm: round4(z - zRef), score: sc, sigma, mean, sat, spread: 0.004, tol: 0.03, pose: 1, poses: 1, done: false };
    if (op.stage === 'verify') {
      const need = FOK.verify.need, got = o.verifyScore === undefined ? FOK.verify.score : o.verifyScore;
      Object.assign(live, { score: got, depth_k: s.rows.length, depth_max: maxDepths, best_mm: bestRow().z, falls: s.falls, need });
      s.verify = { depth_mm: z, score: got, need, ok: got >= need };
      if (got >= need) { s.verdict = 'ok'; return { ok: true, live: Object.assign(live, { verify_ok: true }) }; }
      return fail(i, 'focus_verify_failed', { need, got, depth_mm: z }, live);
    }
    const prevBest = bestRow();
    s.falls = prevBest && sc < prevBest.score * 0.9 ? s.falls + 1 : 0;
    s.rows.push({ z, score: sc, sigma, mean, sat });
    Object.assign(live, { depth_k: s.rows.length, depth_max: maxDepths, best_mm: bestRow().z, falls: s.falls });
    const ending = o.stopFail && (o.failAt === undefined ? s.falls >= 2 || z + step > bottom + 1e-9 : s.rows.length - 1 === o.failAt);
    if (ending) return fail(i, o.stopFail, o.failExtra || {}, live);
    if (s.falls >= 2) {
      const deepest = Math.max(...s.rows.map(r => r.z));
      s.estimate = round4(Math.min(o.estimate !== undefined ? o.estimate : o.score ? bestRow().z : FOK.peak_mm, deepest));
      s.stopped = 'fell';
      const tail = replace(i, move(s.estimate, s.sent).concat([fmeas(N, 'verify', s.estimate)]), 'estimate');
      s.sent = s.estimate;
      return { ok: true, live, replace_remaining: tail };
    }
    if (z + step > bottom + 1e-9) return fail(i, 'focus_peak_below_window', { bottom_mm: bottom }, live);
    const nz = round4(z + step);
    const tail = replace(i, move(nz, s.sent).concat([fmeas(N, 'scan', nz)]), 'scan');
    s.sent = nz;
    return { ok: true, live, replace_remaining: tail };
  };
  s.finish = () => {
    const ok = s.verdict === 'ok';
    const r = clone(FOK);
    const z = s.steps.filter(x => x.op === 'z' && x.nozzle === N);
    Object.assign(r, { nozzle: N, z_ref_mm: zRef, z_ref_steps: Math.round(zRef * 100), window_abs_mm: [top, bottom], depths_mm: s.rows.map(x => x.z), scores: s.rows.map(x => x.score),
      sigmas: s.rows.map(x => x.sigma), means: s.rows.map(x => x.mean), sats: s.rows.map(x => x.sat), best_mm: bestRow() ? bestRow().z : null, moves: z.length,
      deepest_mm: s.rows.length ? Math.max(...s.rows.map(x => x.z)) : null, max_depth_allowed_mm: bottom, raised: raise.map(x => x[0]), reason: ok ? null : s.reason });
    const fit = fitMeans(s.rows.map(x => x.mean));
    r.mean_drift_rel = fit ? fit.trend : null;
    r.mean_jitter_rel = fit ? fit.jitter : null;
    if (ok) Object.assign(r, { peak_mm: s.estimate, peak_steps: Math.round(s.estimate * 100), left_at_mm: s.estimate, verify: clone(s.verify) });
    else Object.assign(r, { peak_mm: null, peak_steps: null, method: null, verify: s.verify ? clone(s.verify) : null, left_at_mm: zRef });
    return { ok: true, session_id: 's1', kind: 'focus', disposition: 'report', verdict: s.verdict, reason: ok ? null : s.reason, detail: ok ? {} : clone(s.detail), result: r };
  };
  return s;
}
// A run of the page's vcalFocus() on the twin. o.sess: the session's options; o.h: the harness's.
function focusRig(o = {}) {
  const sess = focusSession(o.sess);
  // o.finishMut(answer, sess): a finish answer of its own (a service that left a series out, or sent another count).
  const h = harness(Object.assign({ status: o.status || FOCUS_STATUS(), begin: () => sess.begin(), sample: (i, body) => sess.sample(i, body),
    finish: () => (o.finishMut ? o.finishMut(sess.finish(), sess) : sess.finish()) }, o.h || {}));
  return { h, sess };
}
const FOUT = 'vcalFocusOut', FCURVE = 'vcalFocusCurve', FSTATS = 'vcalFocusStats', FTIP = 'vcalFocusTipOut';
const ftext = h => plain(h.out(FOUT));
const noJunk = t => !/undefined|NaN|\[object|null/.test(t);
// The twin, driven alone to the end of its scan, is the contract's examples.
function driveTwin(sess) {
  const tails = [];
  let i = sess.steps.findIndex(x => x.op === 'measure');
  for (let guard = 0; i !== -1 && guard < 40; guard++) {
    const a = sess.sample(i, { status: {} });
    if (!a.replace_remaining) break;
    tails.push(fstrip(a.replace_remaining));
    i = sess.steps.findIndex((x, k) => k > i && x.op === 'measure');
  }
  return tails;
}
{
  const sess = focusSession();
  report('setup (the twin against the fixture): the twin\'s plan is the contract\'s plan, op for op, and its envelope is the contract\'s envelope',
    canon(fstrip(sess.steps)) === canon(fstrip(FB.steps)) && canon(sess.envelope()) === canon(FB.envelope), `${canon(fstrip(sess.steps)).slice(0, 120)}`);
  const tails = driveTwin(sess);
  const R = FSAMP.replace_remaining_examples;
  report('setup (the twin against the fixture): the tail after the sample at 5.25 is the contract\'s scan_move, the one after the deepest is scan_done_go_to_estimate',
    canon(tails[5]) === canon(fstrip(R.scan_move)) && canon(tails[7]) === canon(fstrip(R.scan_done_go_to_estimate)), `${canon(tails[5])} | ${canon(tails[7])}`);
  const f = sess.finish();
  report('setup (the twin against the fixture): the scan of the fixture\'s scores ends in the fixture\'s series and verdict (depths, scores, best, peak, verify)',
    canon(f.result.depths_mm) === canon(FOK.depths_mm) && canon(f.result.scores) === canon(FOK.scores) && f.result.best_mm === FOK.best_mm && f.result.peak_mm === FOK.peak_mm
      && canon(f.result.verify) === canon(FOK.verify) && f.verdict === 'ok' && canon(Object.keys(f.result).sort()) === canon(Object.keys(FOK).sort()), `${f.verdict}`);
  const fl = focusSession({ stopFail: 'focus_peak_above_window', failAt: 4 });
  const tl = driveTwin(fl);
  report('setup (the twin against the fixture): a failure at 5.0 ends in the contract\'s restore shape (z to z_ref, its wait, nothing else; the wait is 300 + 100 ms per mm)',
    canon(tl[tl.length - 1]) === canon([{ op: 'z', nozzle: 1, mm: 6.0 }, { op: 'wait', ms: 400 }]) && canon(fstrip(R.scan_failed_or_verify_failed_restore).map(o => o.op)) === canon(['z', 'wait'])
      && R.scan_failed_or_verify_failed_restore[1].ms === FW(0.75), canon(tl[tl.length - 1]));
  const fx = fl.finish();
  report('setup (the twin against the fixture): a failed run\'s finish has the fixture\'s keys, peak and verify null, left at the hand-set depth, and the detail\'s contract keys',
    fx.verdict === 'fail' && fx.result.peak_mm === null && fx.result.verify === null && fx.result.left_at_mm === 6.0 && canon(Object.keys(fx.result).sort()) === canon(Object.keys(FOK).sort())
      && ['nozzle', 'direction', 'z_ref_mm', 'left_at_mm', 'window_abs_mm', 'best_mm'].every(k => k in fx.detail) && fx.detail.direction === 'up', canon(fx.detail));
}

// ---------------- the page's own rules for the plan: the fixture's plan is accepted, each mutated plan is refused ----------------
// A refused begin: no confirm, no command, the session cancelled, Persian that names the check and its figures, and where the nozzle is
// (never sent a Z, so at the depth it was: a belief).
const FREFUSE_WORDS = ['هیچ حرکتی شروع نشد', 'فرمان Z فرستاده نشد'];
async function focusRefused(name, o, words, not = []) {
  const { h, sess } = focusRig(o);
  const r = await h.run('vcalFocus()');
  const t = ftext(h);
  const cancel = h.camCalls(/\/cancel$/).length;
  const bad = [];
  if (r !== false) bad.push(`result ${r}`);
  if (h.ofKind('api').length) bad.push(`${h.ofKind('api').length} commands`);
  if (h.confirms.length) bad.push('a confirm');
  if (cancel !== 1) bad.push(`${cancel} cancels`);
  for (const w of [...FREFUSE_WORDS, ...words]) if (!t.includes(w)) bad.push(`missing «${w}»`);
  for (const w of not) if (t.includes(w)) bad.push(`has «${w}»`);
  if (!noJunk(t)) bad.push('junk');
  if (/focus_[a-z_]+/.test(t)) bad.push('an id in the text');
  if (h.errors.length) bad.push(h.errors.map(e => e.message).join('|'));
  report(`focus plan refused before anything moves: ${name}`, bad.length === 0, `${bad.join('; ')} :: ${t.slice(0, 260)}`);
  return { h, sess, text: t };
}
{
  // The fixture's plan, through the page's own validators (no run): accepted.
  const h = harness({ status: FOCUS_STATUS() });
  const st = clone(h.status);
  const direct = (steps, env, nozzle = 1) => h.page(`(() => {
    const st = ${JSON.stringify(st)}; const f = vcalFocusInit({ nozzle: ${nozzle}, window_mm: [-2, 0.5] }); vcalFocusStart(f, st);
    const e = vcalFocusSetup(f, ${JSON.stringify(env)}, st);
    return e ? { setup: e } : { plan: vcalValidatePlan(${JSON.stringify(steps)}, 0, st, f) };
  })()`);
  const ok = direct(FB.steps, FB.envelope);
  report('the fixture\'s own plan and envelope pass the page\'s setup and plan validator (the window 4.00 to 6.50, 13 moves, nozzles 2 and 3 raised first)',
    ok.setup === undefined && ok.plan === null, canon(ok));
  const env = clone(FB.envelope);
  const tighter = direct(FB.steps, Object.assign(clone(env), { focus: Object.assign(clone(env.focus), { max_depths: 4, max_z_moves: 5 }) }));
  report('a service that is STRICTER than the page (4 depths, 5 Z moves) is accepted: the page may be stricter than the service, never the other way round', tighter.setup === undefined && tighter.plan === null, canon(tighter));
  const E = (mut) => { const e = clone(env); mut(e); return e; };
  const SETUP = [
    ['no envelope.focus', E(e => { delete e.focus; }), 'missing', 'حدود فوکوس (envelope.focus) را نفرستاده'],
    ['another nozzle than the one asked', E(e => { e.focus.nozzle = 2; }), 'nozzle', 'نمی‌خواند'],
    ['z_ref_mm 5.5 where the status says 6.0', E(e => { e.focus.z_ref_mm = 5.5; }), 'z_ref', 'عمق مرجع'],
    ['a window [-1.5, 0.5] where [-2, 0.5] was asked', E(e => { e.focus.window_rel_mm = [-1.5, 0.5]; }), 'window_rel', 'بازه‌ی نسبی'],
    ['a step of 0.5', E(e => { e.focus.step_mm = 0.5; }), 'step', 'گام'],
    ['an absolute top of 3.0 (higher than 2 mm above the depth)', E(e => { e.focus.window_abs_mm = [3.0, 6.5]; }), 'window_abs', 'بازه‌ی مطلق'],
    ['an absolute bottom of 7.5 (deeper than 0.5 below)', E(e => { e.focus.window_abs_mm = [4.0, 7.5]; }), 'window_abs', 'بازه‌ی مطلق'],
    ['an absolute window that is not two numbers', E(e => { e.focus.window_abs_mm = [4.0]; }), 'window_abs', 'بازه‌ی مطلق'],
    ['14 Z moves where 13 are the most', E(e => { e.focus.max_z_moves = 14; }), 'budget', 'شمار عمق‌ها یا فرمان‌های Z'],
    ['12 depths where 11 are the most', E(e => { e.focus.max_depths = 12; }), 'budget', 'شمار عمق‌ها یا فرمان‌های Z'],
    ['a budget that is not a number', E(e => { e.focus.max_z_moves = '13'; }), 'budget', 'شمار عمق‌ها یا فرمان‌های Z'],
    ['no z_max', E(e => { e.z_max = []; }), 'z_max', 'حداکثر عمق'],
    ['a z_max deeper than the window (7.0)', E(e => { e.z_max = [{ nozzle: 1, mm: 7.0 }]; }), 'z_max', 'حداکثر عمق'],
    ['a z_max of another nozzle only', E(e => { e.z_max = [{ nozzle: 2, mm: 6.5 }]; }), 'z_max', 'حداکثر عمق'],
    ['a z_max above the window\'s top (3.0)', E(e => { e.z_max = [{ nozzle: 1, mm: 3.0 }]; }), 'z_max', 'حداکثر عمق'],
  ];
  const bad = [];
  for (const [name, e, what, words] of SETUP) {
    const r = direct(FB.steps, e);
    const detail = r.setup && r.setup.detail;
    const text = r.setup ? plain(h.page(`visionFa(${JSON.stringify(r.setup)}, undefined, undefined)`)) : '';
    if (!(r.setup && r.setup.reason === 'bad_plan' && detail.why === 'focus_envelope' && detail.what === what && text.includes(words) && noJunk(text) && !/focus_/.test(text))) {
      bad.push(`${name}: ${canon(r).slice(0, 160)}`);
    }
  }
  report('each way the camera service\'s window can differ from the page\'s own (nozzle, depth, window, step, absolute window, budget, z_max) is refused in Persian that names the check', bad.length === 0, bad.join(' || '));
}
{
  // A page that has not got the beliefs the window is built from refuses the same plan, whatever the service said.
  const cases = [
    ['nozzle 1 believed up (z = 0): no hand-set depth to build the window around', { status: FOCUS_STATUS({ z: { z_1: 0 } }) }],
    ['heads never homed (z_homed false)', { status: { z_homed: false, z_heights: FOCUS_STATUS().z_heights } }],
    ['nozzle 1 not homed at the last head reset', { status: Object.assign(FOCUS_STATUS(), { z_unhomed: [1] }) }],
    ['no Z scale in the status', { status: Object.assign(FOCUS_STATUS(), { z_cfg: {} }) }],
  ];
  for (const [name, o] of cases) await focusRefused(`the service accepted what the page's own beliefs forbid: ${name}`, o, ['برنامه‌ای که سرویس دوربین فرستاد قابل اجرا نیست']);
}

{
  // Each rule of R7 for the first plan, by mutating the fixture's plan: a moveto, an r, a z below the bottom, a first move down (or not to the top),
  // a z off the Z grid, another nozzle's z deeper than 0 (or a nozzle that is not down, or late), a measure of another nozzle, a missing raise,
  // a lamp that is not the lower one, an ask, waits that are too short.
  const lastMeasure = ops => ops.map(o => o.op).lastIndexOf('measure');
  const CASES = [
    ['a moveto', ops => { ops.splice(1, 0, { op: 'moveto', x: 100, y: 80 }); return ops; }, ['گانتری را حرکت می‌دهد']],
    ['an r command', ops => { ops.splice(1, 0, { op: 'r', nozzle: 1, steps: 100 }); return ops; }, ['R را نمی‌چرخاند']],
    ['an ask step', ops => { ops.splice(1, 0, { op: 'ask', reason: 'tip_not_found', detail: { n: 1 } }); return ops; }, ['پرسشی ندارد']],
    ['a z below the bottom of the window (6.75 where 6.50 is the bottom)', ops => ops.concat([fz(1, 6.75), { op: 'wait', ms: 325 }, fmeas(1, 'scan', 6.75)]), ['بیرون از بازه', '۶٫۷۵ mm', '۴٫۰۰ mm تا ۶٫۵۰ mm']],
    ['a first move DOWN (6.25 where the depth is 6.00)', ops => { ops[ops.findIndex(o => o.op === 'z' && o.nozzle === 1)].mm = 6.25; ops[lastMeasure(ops)].z_mm = 6.25; return ops; }, ['اولین حرکت نازل فوکوس', '۶٫۲۵ mm', '۴٫۰۰ mm', '۶٫۰۰ mm']],
    ['a first move that stays at the hand-set depth (6.00)', ops => { ops[ops.findIndex(o => o.op === 'z' && o.nozzle === 1)].mm = 6.0; ops[lastMeasure(ops)].z_mm = 6.0; return ops; }, ['اولین حرکت نازل فوکوس', '۶٫۰۰ mm']],
    ['a first move up that is not to the top (4.50)', ops => { ops[ops.findIndex(o => o.op === 'z' && o.nozzle === 1)].mm = 4.5; ops[lastMeasure(ops)].z_mm = 4.5; return ops; }, ['اولین حرکت نازل فوکوس', '۴٫۵۰ mm']],
    ['a z that is not a multiple of one Z step (4.003)', ops => { ops[ops.findIndex(o => o.op === 'z' && o.nozzle === 1)].mm = 4.003; ops[lastMeasure(ops)].z_mm = 4.003; return ops; }, ['شبکه‌ی گام‌های Z', '۰٫۰۱۰۰ mm']],
    ['another nozzle sent DOWN (nozzle 2 to 1.00)', ops => { ops.find(o => o.op === 'z' && o.nozzle === 2).mm = 1.0; return ops; }, ['نازل ۲', 'فقط تا ۰ mm', '۱٫۰۰ mm']],
    ['a raise of a nozzle that is not believed down (nozzle 4)', ops => { ops.splice(1, 0, fz(4, 0)); return ops; }, ['نازل ۴', 'اگر طبق فرمان‌ها پایین باشند']],
    ['a raise of the same nozzle twice', ops => { ops.splice(1, 0, fz(2, 0)); return ops; }, ['نازل ۲']],
    ['a raise AFTER the focused nozzle moved', ops => ops.concat([fz(3, 0)]), ['نازل ۳', 'وسط کار فوکوس']],
    ['a nozzle believed down that is not raised first (nozzle 3 left out)', ops => ops.filter(o => !(o.op === 'z' && o.nozzle === 3)), ['نازل ۳', 'پیش از حرکت نازل فوکوس بالا برده نمی‌شود']],
    ['a measure of another nozzle (2)', ops => { ops[lastMeasure(ops)].nozzle = 2; return ops; }, ['اندازه‌گیری‌ای دارد', 'نازل ۲']],
    ['a measure of the tip, not of the score', ops => { ops[lastMeasure(ops)].what = 'tip'; return ops; }, ['اندازه‌گیری‌ای دارد'], ['tip']],
    ['a measure with the top camera', ops => { ops[lastMeasure(ops)].cam = 'top'; return ops; }, ['اندازه‌گیری‌ای دارد']],
    ['a measure that no Z move came before', ops => ops.concat([fmeas(1, 'scan', 4.0)]), ['اندازه‌گیری‌ای دارد']],
    ['the upper lamp', ops => { ops[0].cam = 'upper'; return ops; }, ['چراغ', 'فقط روشن‌کردن چراغ پایین']],
    ['a lamp after the focused nozzle moved', ops => ops.concat([{ op: 'light', cam: 'lower', state: 1 }]), ['فقط روشن‌کردن چراغ پایین']],
    ['a wait before the first move that is too short (800 ms where 900 are owed)', ops => { ops.find(o => o.op === 'wait').ms = 800; return ops; }, ['صبر نمی‌شود', '۸۰۰ از ۹۰۰ ms']],
    ['a wait after the first move that is too short (400 ms where 500 are owed)', ops => { ops.filter(o => o.op === 'wait')[1].ms = 400; return ops; }, ['صبر نمی‌شود', '۴۰۰ از ۵۰۰ ms']],
    ['no wait at all after the raises', ops => ops.filter(o => o.op !== 'wait'), ['صبر نمی‌شود']],
    ['an op the plan has no business with', ops => { ops.splice(1, 0, { op: 'beep' }); return ops; }, []],
  ];
  for (const [name, mut, words, not] of CASES) await focusRefused(name, { sess: { mutatePlan: mut } }, words, not || []);
}

// ---------------- a re-plan that breaks the rules ends the run where it stands: nothing of it is sent, and the text says where the nozzle is ----------------
const fdig = (v, nd = 2) => Math.abs(v).toFixed(nd).replace(/\d/g, d => '۰۱۲۳۴۵۶۷۸۹'[d]).replace('.', '٫');
const fwhere = z => `نازل ۱ اکنون روی عمق ${fdig(z)} میلی‌متر است (دستور داده‌شده، نه اندازه‌گیری‌شده)`;
async function focusReplanRefused(name, sessOpts, words, o = {}) {
  const { h, sess } = focusRig(Object.assign({ sess: sessOpts }, o.rig || {}));
  const r = await h.run('vcalFocus()');
  const t = ftext(h);
  const lastI = sess.posted.length ? sess.posted[sess.posted.length - 1].i : -1;
  const prefix = sess.steps.slice(0, lastI + 1);
  const expected = prefix.filter(x => ['z', 'light', 'moveto', 'r'].includes(x.op)).map(fPath);
  const sentZ = prefix.filter(x => x.op === 'z' && x.nozzle === 1).map(x => x.mm);
  const got = h.ofKind('api').map(c => c.path);
  const bad = [];
  if (r !== false) bad.push(`result ${r}`);
  if (canon(got) !== canon(expected)) bad.push(`commands ${got.length} vs the prefix's ${expected.length}`);
  if (h.camCalls(/\/cancel$/).length !== 1 || !h.nothingAfterCancel()) bad.push('cancel');
  if (h.camCalls(/\/finish$/).length) bad.push('finish was called');
  for (const w of [...words, 'برنامه همین‌جا ایستاد', fwhere(sentZ[sentZ.length - 1])]) if (!t.includes(w)) bad.push(`missing «${w}»`);
  for (const w of o.not || []) if (t.includes(w)) bad.push(`has «${w}»`);
  if (!noJunk(t)) bad.push('junk');
  if (/focus_[a-z_]+/.test(t)) bad.push('an id in the text');
  if (h.errors.length) bad.push(h.errors.map(e => e.message).join('|'));
  report(`focus re-plan refused mid-run, nothing of it sent: ${name}`, bad.length === 0, `${bad.join('; ')} :: ${t.slice(0, 300)}`);
  return { h, sess, text: t };
}
{
  const at = (n, f) => (tail, kind, s) => (kind === 'scan' && s.rows.length === n ? f(tail, s) : tail);
  const up = score => ({ score: z => score * z });
  const TAILS = [
    ['a depth two steps deeper than the last (5.00 after 4.50)', { mutateTail: at(3, t => { t[0].mm = 5.0; t[1].ms = FW(0.5); t[2].z_mm = 5.0; return t; }) }, ['یک گام', '۵٫۰۰ mm', '۴٫۷۵ mm']],
    ['a depth that goes back UP (4.25 after 4.50)', { mutateTail: at(3, t => { t[0].mm = 4.25; t[2].z_mm = 4.25; return t; }) }, ['یک گام', '۴٫۲۵ mm', '۴٫۷۵ mm']],
    ['a depth that is not on the Z grid (4.753)', { mutateTail: at(3, t => { t[0].mm = 4.753; t[2].z_mm = 4.753; return t; }) }, ['شبکه‌ی گام‌های Z']],
    ['a wait too short for the move (100 ms where 325 are owed)', { mutateTail: at(3, t => { t[1].ms = 100; return t; }) }, ['صبر نمی‌شود', '۱۰۰ از ۳۲۵ ms']],
    ['another nozzle sent down (nozzle 2 to 1.00)', { mutateTail: at(3, t => { t.unshift(fz(2, 1.0)); return t; }) }, ['نازل ۲', 'وسط کار فوکوس']],
    ['a raise of another nozzle in the middle of the scan', { mutateTail: at(3, t => { t.unshift(fz(3, 0)); return t; }) }, ['نازل ۳', 'وسط کار فوکوس']],
    ['a gantry move', { mutateTail: at(3, t => { t.unshift({ op: 'moveto', x: 100, y: 80 }); return t; }) }, ['گانتری را حرکت می‌دهد']],
    ['an R command', { mutateTail: at(3, t => { t.unshift({ op: 'r', nozzle: 1, steps: 100 }); return t; }) }, ['R را نمی‌چرخاند']],
    ['a lamp command', { mutateTail: at(3, t => { t.unshift({ op: 'light', cam: 'lower', state: 1 }); return t; }) }, ['فقط روشن‌کردن چراغ پایین']],
    ['an ask step', { mutateTail: at(3, t => { t.unshift({ op: 'ask', reason: 'tip_not_found', detail: { n: 1 } }); return t; }) }, ['پرسشی ندارد']],
    ['a measure of another nozzle', { mutateTail: at(3, t => { t[2].nozzle = 2; return t; }) }, ['اندازه‌گیری‌ای دارد', 'نازل ۲']],
    ['a measure of the tip, not the score', { mutateTail: at(3, t => { t[2].what = 'tip'; return t; }) }, ['اندازه‌گیری‌ای دارد'], { not: ['tip'] }],
    ['a measure that says another depth than the nozzle was sent to', { mutateTail: at(3, t => { t[2].z_mm = 4.0; return t; }) }, ['اندازه‌گیری برای عمق', '۴٫۰۰ mm', '۴٫۷۵ mm']],
    ['a depth beyond the bottom of the window (6.75)', { score: z => 1e-5 * z, mutateTail: at(10, t => { t[0].mm = 6.75; t[2].z_mm = 6.75; return t; }) }, ['بیرون از بازه', '۶٫۷۵ mm', '۴٫۰۰ mm تا ۶٫۵۰ mm']],
    ['a depth deeper than the service\'s own z_max (5.25 where z_max is 5.00)', { score: z => 1e-5 * z, zMax: 5.0 }, ['از حداکثر عمق تأییدشده', '۵٫۲۵ mm', '۵٫۰۰ mm']],
    ['an estimate deeper than the deepest depth scanned (6.00 where 5.75 is the deepest)', { mutateTail: (t, k) => (k === 'estimate' ? [fz(1, 6.0), { op: 'wait', ms: 400 }, fmeas(1, 'verify', 6.0)] : t) }, ['بازگشت به برآورد', '۶٫۰۰ mm', '۵٫۷۵ mm']],
    ['a second estimate', { mutateTail: (t, k) => (k === 'estimate' ? t.concat(clone(t)) : t) }, ['بازگشت به برآورد']],
    ['a restore to a depth that is not the one the operator set (5.90)', { stopFail: 'focus_flat', failAt: 4, mutateTail: (t, k) => { if (k === 'restore') t[0].mm = 5.9; return t; } }, ['به ۵٫۹۰ mm', '۶٫۰۰ mm']],
    ['a command after the restore', { stopFail: 'focus_flat', failAt: 4, mutateTail: (t, k) => (k === 'restore' ? t.concat([fz(1, 5.0)]) : t) }, ['بعد از بازگرداندن نازل']],
    ['a restore with no wait after it (the plan ends on the Z: 0 ms where 400 are owed)', { stopFail: 'focus_flat', failAt: 4, mutateTail: (t, k) => (k === 'restore' ? [t[0]] : t) }, ['صبر نمی‌شود', '۰ از ۴۰۰ ms']],
    ['an estimate above the window (3.75)', { mutateTail: (t, k) => (k === 'estimate' ? [fz(1, 3.75), { op: 'wait', ms: 400 }, fmeas(1, 'verify', 3.75)] : t) }, ['بیرون از بازه', '۳٫۷۵ mm']],
  ];
  for (const [name, so, words, o] of TAILS) await focusReplanRefused(name, so, words, o);
  // The budget: a service whose envelope allows 3 Z moves is held to it by the page - the 4th is not sent.
  const b = await focusReplanRefused('a plan that would pass the Z-move budget the service itself declared (3): the 4th move is refused before it is sent',
    { maxMoves: 3 }, ['۴ از حداکثر ۳', 'خطای برنامه‌ی سرویس دوربین']);
  report('... and it is the budget\'s own refusal (focus_move_budget), with the figures, not a rule of the plan', /۴ از حداکثر ۳/.test(b.text) && !b.text.includes('قابل اجرا نیست'), b.text.slice(0, 200));
}
{
  // The sample says it scored another depth, or another nozzle: the curve would be false, so the run ends and the sample is not filed.
  for (const [name, mk, words] of [
    ['a sample that says it scored depth 5.25 when the nozzle was sent to 4.50', op => ({ ok: true, live: { stage: 'scan', nozzle: 1, z_mm: op.z_mm + 0.75, score: 1e-4 } }), ['امتیاز را برای عمق', '۵٫۲۵ mm', '۴٫۵۰ mm']],
    ['a sample that says it scored nozzle 2', op => ({ ok: true, live: { stage: 'scan', nozzle: 2, z_mm: op.z_mm, score: 1e-4 } }), ['امتیاز نازل ۲']],
  ]) {
    let n = 0;
    const rig = focusRig({ sess: { sampleHook: (i, op) => (++n === 3 ? mk(op) : undefined) } });
    const r = await rig.h.run('vcalFocus()');
    const t = ftext(rig.h);
    const sent = rig.sess.steps.slice(0, rig.sess.posted[rig.sess.posted.length - 1].i + 1).filter(x => x.op === 'z' && x.nozzle === 1).map(x => x.mm);
    report(`focus sample refused: ${name}`, r === false && words.every(w => t.includes(w)) && t.includes(fwhere(sent[sent.length - 1])) && noJunk(t) && rig.h.camCalls(/\/cancel$/).length === 1
      && !rig.h.camCalls(/\/finish$/).length && !/focus_/.test(t), t.slice(0, 260));
    const dots = (rig.h.out(FCURVE).match(/r="2\.5"/g) || []).length;
    report('... and the sample that was refused is not on the curve (the two depths before it are)', dots === 2, `${dots} dots`);
  }
}

// ---------------- a clean run on the fixture's examples: whole page, from the button to the tip check ----------------
{
  const { h, sess } = focusRig({ h: { look: () => ({ ok: true, sharpness: 33.3, r_px: 21, u: 600, v: 500, seq: 7 }) } });
  const snaps = new Map();
  h.page('globalThis.__conf = null');
  // what the page said it was doing at every op, and what it drew after every sample (wrapped around the page's own functions, which still run)
  h.page(`globalThis.__prog = []; globalThis.__shows = [];
    { const o = vcalProgress; vcalProgress = function (t) { __prog.push(String(t)); return o.apply(this, arguments); }; }
    { const o = vcalFocusShow; vcalFocusShow = function (run, fin) { const r = o.apply(this, arguments); __shows.push({ n: run.focus.points.length, fin: !!fin, curve: document.getElementById('vcalFocusCurve').innerHTML, log: VCAL.log.join(' ') }); return r; }; }`);
  const result = await h.run('vcalFocus()', hh => {
    const n = hh.camCalls(/\/sample$/).length;
    snaps.set(n, { log: plain(hh.page('VCAL.log.join("\\n")')), curve: hh.out(FCURVE), stats: plain(hh.out(FSTATS)), progress: plain(hh.page('VCAL.progress')) });
  });
  const begin = h.camCalls(/^\/session\/begin$/)[0];
  const apis = h.ofKind('api');
  const lastSample = h.calls.findLastIndex ? h.calls.findLastIndex(c => c.kind === 'cam' && /\/sample$/.test(c.path)) : -1;
  report('focus run: it ends ok and the executor is free again, no page error', result === true && h.page('VCAL.busy') === false && h.page('VCAL.sessionId') === null && h.errors.length === 0,
    `${result}, ${h.errors.map(e => e.message).join(' | ')} :: ${ftext(h).slice(0, 200)}`);
  report('focus run: begin carries kind focus, the nozzle and the fixed window, the Z wait of the form, the status subset, and NO calibration (a report stores nothing)',
    begin && begin.body.kind === 'focus' && canon(begin.body.params) === canon({ nozzle: 1, window_mm: [-2, 0.5], z_ms_per_mm: 100 }) && begin.body.calib === null
      && begin.body.status.z_cfg.z_pulses_per_mm === 100 && begin.body.status.z_heights.z_1 === 600, begin && canon(begin.body));
  const confirmAt = h.calls.findIndex(c => c.kind === 'confirm');
  report('focus run: exactly one confirm, before any command to the machine', h.confirms.length === 1 && confirmAt > 0 && h.calls.slice(0, confirmAt).every(c => c.kind !== 'api'));
  const expected = sess.steps.filter(x => ['z', 'light', 'moveto', 'r'].includes(x.op)).map(fPath);
  report('focus run: the commands are exactly the plan\'s, re-plans included, in order: the lamp, the two raises, up to 4.00, seven steps down, up to the estimate 5.24',
    canon(apis.map(c => c.path)) === canon(expected) && expected.length === 12 && expected[0] === '/api/camera/light?cam=lower&state=1' && expected[1] === '/api/head/z-to?nozzle=2&mm=0.0000'
      && expected[2] === '/api/head/z-to?nozzle=3&mm=0.0000' && expected[3] === '/api/head/z-to?nozzle=1&mm=4.0000' && expected[10] === '/api/head/z-to?nozzle=1&mm=5.7500'
      && expected[11] === '/api/head/z-to?nozzle=1&mm=5.2400', `${apis.length}: ${apis.map(c => c.path.replace('/api/head/z-to?', '')).join(' ')}`);
  report('focus run: no gantry move, no R, no valve, no wait for the gantry (the gantry does not move in this kind)',
    apis.every(c => /^\/api\/(head\/z-to|camera\/light)\?/.test(c.path)) && h.ofKind('wait').length === 0 && !apis.some(c => /moveto|head\/r|valve/.test(c.path)));
  // time: a Z waits for the previous move (300 ms + 100 ms/mm), a sample for its own
  const zAt = apis.filter(c => c.path.includes('z-to')).map(c => ({ n: +/nozzle=(\d+)/.exec(c.path)[1], mm: +/mm=(.+)$/.exec(c.path)[1], at: c.at }));
  const own = zAt.filter(z => z.n === 1), gaps = [];
  for (let k = 1; k < own.length; k++) gaps.push([own[k].at - own[k - 1].at, FW(own[k - 1].mm - (k === 1 ? 6.0 : own[k - 2].mm))]);
  report('focus run: the first move of nozzle 1 comes after the raises had their 900 ms, and every later move after the wait the plan asked for the move before it (to the millisecond)',
    zAt[2].at - zAt[0].at >= 900 - 1 && gaps.length === 8 && gaps.every(([got, want]) => got >= want - 1), `${zAt[2].at - zAt[0].at} ms; ${gaps.map(g => g.join('/')).join(' ')}`);
  const samples = h.camCalls(/\/sample$/);
  report('focus run: 8 depths and the verify are sampled, each after a fresh /api/status and naming its op',
    samples.length === 9 && samples.every(smp => { const i = h.calls.indexOf(smp); return h.calls[i - 1].kind === 'server' && h.calls[i - 1].path === '/api/status' && Number.isInteger(smp.body.i) && smp.body.status.z_cfg; })
      && canon(sess.posted.map(x => sess.steps[x.i].stage)) === canon(['scan', 'scan', 'scan', 'scan', 'scan', 'scan', 'scan', 'scan', 'verify']));
  report('focus run: GET session/<id> before every Z command (another window cancelling it would end this run before its next move)', h.calls.every((c, i) => {
    if (c.kind !== 'api' || !c.path.includes('z-to')) return true;
    const prev = h.calls.slice(0, i).reverse().find(x => x.kind === 'cam');
    return prev && prev.method === 'GET' && prev.path === '/session/s1';
  }));
  // live progress: after k samples the log line has the depth k of the maximum, the depth SENT, the score and the best so far; the curve has k points
  const snapAt = k => snaps.get(k) || { log: '', curve: '', stats: '', progress: '' };      // a run that ended early has fewer snapshots: its checks FAIL, they do not throw
  const s3 = snapAt(3), s6 = snapAt(6), s8 = snapAt(8);
  report('focus live: after the 3rd sample the line says depth 3 of 11, the depth sent (4.50 mm, a command), the score ×10000 (0.80) and the best so far',
    s3 && s3.log.includes('عمق ۳ از حداکثر ۱۱') && s3.log.includes('۴٫۵۰ mm (فرمان)') && s3.log.includes('امتیاز ۰٫۸۰') && s3.log.includes('بهترین تا حالا در ۴٫۵۰ mm') && s3.log.includes('جستجوی فوکوس') && s3.log.includes('نازل ۱ روی عمق ۴٫۵۰ mm (فرمان)'), s3 && s3.log);
  report('focus live: at 5.5 and 5.75 (score falling) the line counts the falls (۱ then ۲) and still names the best, 5.25', snapAt(7).log.includes('افت پشت‌سرهم ۱') && s8.log.includes('افت پشت‌سرهم ۲')
    && s8.log.includes('بهترین تا حالا در ۵٫۲۵ mm') && !s6.log.includes('افت پشت‌سرهم'), `${snapAt(7).log} | ${s8.log}`);
  const dots = k => (snapAt(k).curve.match(/r="2\.5"/g) || []).length;
  report('focus live: the curve has one dot per depth scored so far (1, 2, 3, ... 8), a line from the second, and a ring on the best',
    [1, 2, 3, 5, 8].every(k => dots(k) === k) && !snapAt(1).curve.includes('<polyline') && snapAt(2).curve.includes('<polyline') && snapAt(6).curve.includes('r="6"'),
    [1, 2, 3, 5, 8].map(k => dots(k)).join());
  const shows = h.page('__shows'), nine = shows.find(x => x.n === 9 && !x.fin);
  report('focus live: the 9th sample is the check at the estimate: the line says so, and the curve then has the 8 dots of the scan and a ring for the check (not a 9th dot)',
    nine && plain(nine.log).includes('بازبینی در عمق برآورد') && (nine.curve.match(/r="2\.5"/g) || []).length === 8 && nine.curve.includes('r="4"'), nine && plain(nine.log));
  const prog = h.page('__prog').map(plain).join(' | ');
  report('focus progress: a move up says "up" (to 4.00 from 6.00, and back to the estimate 5.24 from 5.75) and a move down says "down" (4.25 from 4.00), from the depth the page last sent',
    prog.includes('بالا بردن نازل ۱ تا ۴٫۰۰ mm') && prog.includes('پایین بردن نازل ۱ تا ۴٫۲۵ mm') && prog.includes('بالا بردن نازل ۱ تا ۵٫۲۴ mm') && prog.includes('بالا بردن نازل ۲') && !prog.includes('پایین بردن نازل ۱ تا ۴٫۰۰ mm'), prog.slice(0, 400));
  report('focus live: the tiles of the 6th sample: the depth now 5.25 (command), the last score 3.95, the best 3.95 at 5.25, 6 depths of at most 11',
    s6.stats.includes('۵٫۲۵ mm') && s6.stats.includes('۳٫۹۵') && s6.stats.includes('۶ از حداکثر ۱۱'), s6.stats);
  // the confirm
  const ct = h.confirms[0] || '';
  report('focus confirm: the nozzle, its depth as a COMMANDED belief (6.00), the window 4.00 to 6.50 and the step, 13 Z commands (11 depths), the raised nozzles 2 and 3, the gantry that does not move, the lamp, the question',
    ct.startsWith('فوکوس خودکار نوک نازل (مرحله‌ی ۲-الف): این برنامه') && ct.includes('• گانتری حرکت نمی‌کند.') && ct.includes('R نمی‌چرخد و از Z ها فقط Z نازل ۱ جابه‌جا می‌شود') && ct.includes('۶٫۰۰ mm است (فرمان‌داده‌شده، نه اندازه‌گیری‌شده')
      && ct.includes('از ۴٫۰۰ تا ۶٫۵۰ mm') && ct.includes('به بالا تا ۴٫۰۰ mm') && ct.includes('۲٫۰۰ mm بالاتر و ۰٫۵۰ mm پایین‌تر') && ct.includes('گام ۰٫۲۵ mm') && ct.includes('حداکثر ۱۳ فرمان Z') && ct.includes('۱۱ عمق')
      && ct.includes('نازل‌های ۲، ۳ طبق فرمان‌های قبلی پایین‌اند') && ct.includes('چراغ پایین روشن می‌شود') && ct.endsWith('دست روی E-Stop؟'), ct.slice(0, 400));
  report('focus confirm: where the nozzle ends - on success at the sharpest depth (a command, not a measurement) and the tip check that follows; on failure at the depth the operator set; if stopped, where the last command left it',
    ct.includes('نازل ۱ روی تیزترین عمق می‌ماند (فقط فرمان، نه اندازه)') && ct.includes('«نوک دیده می‌شود؟» خودکار زده می‌شود') && ct.includes('اگر همه‌ی عمق‌ها سنجیده شود و فوکوس پیدا نشود، به عمق شما (۶٫۰۰ mm) برمی‌گردد')
      && ct.includes('فرمان بازگرداندن فرستاده نمی‌شود و نازل همان‌جا می‌ماند که آخرین فرمان فرستاده‌شده گذاشت: تا ۰٫۵۰ mm پایین‌تر از عمق شما')
      && ct.indexOf('فوکوس پیدا نشود') < ct.indexOf('فرمان بازگرداندن فرستاده نمی‌شود'), ct);
  report('focus confirm: the measurement line says how many follow the first (they depend on the scores), bounded by the Z budget, with the bottom camera; the standing residuals are all there',
    ct.includes('اندازه‌گیری با دوربین پایین: بعد از هر عمق یک اندازه‌گیری') && ct.includes('با ۱۳ فرمان Z بالا محدود است') && !/۱ اندازه‌گیری با دوربین/.test(ct)
      && ['E-Stop تک‌کاناله', 'EDM', 'قفل در محافظ', 'Y1/Y2', 'حد حرکت', 'تأیید نمی‌کنند', 'فرمان توقفی'].every(w => ct.includes(w))
      && !ct.includes('سرعت گانتری') && !ct.includes('سطح ۱') && noJunk(ct), ct);        // the gantry does not move: a speed level of it is not this run's business
  // the report
  const out = h.out(FOUT), t = plain(out);
  report('focus report: the verdict tag, the estimate (5.24) and the best measured depth (5.25), that the nozzle stays there as a command, and where it is',
    out.includes('tag ok') && t.includes('تیزترین عمق نازل ۱ پیدا شد: ۵٫۲۴ mm') && t.includes('بهترین عمق اندازه‌گرفته‌شده ۵٫۲۵ mm') && t.includes('نازل همان‌جا مانده') && t.includes('مرحله‌ی ۲ و ۳')
      && t.includes('نازل ۱ اکنون روی عمق ۵٫۲۴ میلی‌متر است (دستور داده‌شده، نه اندازه‌گیری‌شده)'), t.slice(0, 300));
  report('focus report: the depths scanned (8, down to 5.75), the Z commands sent (9 of 13), the verify (3.93 against at least 3.52) and the brightness trend (0.1 % of at most 15 %) and jitter (0.3 % of at most 50 %), that scores are relative',
    t.includes('۸ عمق بررسی شد (تا ۵٫۷۵ mm)') && t.includes('۹ فرمان Z از حداکثر ۱۳') && t.includes('بازبینی: امتیاز ۳٫۹۳ در برابر حداقل ۳٫۵۲') && t.includes('روند روشنایی بین عمق‌ها ۰٫۱٪ (حد ۱۵٪) و نوسانش ۰٫۳٪ (حد ۵۰٪)')
      && t.includes('۱۰۰۰۰ ضرب شده‌اند'), t);
  report('focus report: it says the peak does not prove it is the tip, and that the method was tried on simulated frames only', t.includes('قله‌ی امتیاز ثابت نمی‌کند که نوک است') && t.includes('شبیه‌سازی‌شده') && t.includes('نه روی تصویر واقعی این دستگاه'));
  report('focus report: the machine\'s Z beliefs close it (nozzle 1 may be down at 5.24, from the commands), and no count-mismatch warning when the service\'s count is the page\'s',
    t.includes('نازل ۱ ممکن است پایین باشد (۵٫۲۴ mm، فقط فرمان)') && !t.includes('شمرده'), t);
  report('focus report: the stats show the estimate, the verify, the brightness trend and jitter and the move count; the curve has 8 dots, a ring on the best, the verify ring and the estimate line',
    plain(h.out(FSTATS)).includes('قله‌ی برآوردشده') && plain(h.out(FSTATS)).includes('۵٫۲۴ mm') && plain(h.out(FSTATS)).includes('۹ از ۱۳') && (h.out(FCURVE).match(/r="2\.5"/g) || []).length === 8
      && plain(h.out(FSTATS)).includes('بهترین تا حالا۳٫۹۵ در ۵٫۲۵ mm') && plain(h.out(FSTATS)).includes('بازبینی (امتیاز / حداقل)۳٫۹۳ / ۳٫۵۲') && plain(h.out(FSTATS)).includes('روند روشنایی۰٫۱٪') && plain(h.out(FSTATS)).includes('نوسان روشنایی۰٫۳٪')
      && h.out(FCURVE).includes('r="6"') && h.out(FCURVE).includes('r="4"') && h.out(FCURVE).includes('stroke-dasharray="4 3"'));
  report('focus: the machine\'s own record is what the run left: nozzle 1 at 5.24 mm (524 steps) and 2 and 3 up', h.status.z_heights.z_1 === 524 && h.status.z_heights.z_2 === 0 && h.status.z_heights.z_3 === 0);
  // nothing stored
  const serverPaths = h.ofKind('server').map(c => c.path);
  report('focus run: a report stores nothing - no cal/active, no cal/record, no bridge, no offsets write, no nozzle file, no activation; the only server calls are /api/status',
    serverPaths.every(p => p === '/api/status') && h.camCalls(/\/cal\//).length === 0 && h.ofKind('loadCalib').length === 0, `${serverPaths.join(',')}`);
  // the tip check that follows
  const tips = h.camCalls(/^\/tip/);
  const finishAt = h.calls.findIndex(c => c.kind === 'cam' && /\/finish$/.test(c.path)), tipAt = h.calls.findIndex(c => c.kind === 'cam' && /^\/tip/.test(c.path));
  report('focus tip check: after a success, one GET /tip?cam=bottom, after the finish and after the last command, and nothing after it',
    tips.length === 1 && tips[0].path === '/tip?cam=bottom' && tipAt > finishAt && finishAt > h.calls.map(c => c.kind).lastIndexOf('api') && h.calls.slice(tipAt + 1).every(c => c.kind !== 'api' && c.kind !== 'server'), `${tips.length} looks`);
  const tt = plain(h.out(FTIP));
  report('focus tip check: its answer is shown under the report with a line saying it only informs, in the focus block\'s own output (block 2\'s is untouched); the report above it is still there',
    tt.includes('بررسی خودکار بعد از فوکوس') && tt.includes('چیزی را جابه‌جا یا متوقف نمی‌کند') && tt.includes('نوک دیده می‌شود: u ۶۰۰٫۰، v ۵۰۰٫۰ px') && h.out(B2) === '' && plain(h.out(FOUT)).includes('تیزترین عمق نازل ۱ پیدا شد'), tt);
  report('focus run: the run and check buttons were disabled during it and enabled after', h.disabledSeen && h.buttons.every(b => b.disabled === false));
  report('focus run: the job log has this kind\'s two lines - the start (the 7 steps of the first plan) and the end: the sharpest depth (5.24) and that nothing was stored',
    h.logs.filter(l => l.includes('فوکوس نوک')).join('|') === 'کالیبراسیون فوکوس نوک: شروع (۷ مرحله).|کالیبراسیون فوکوس نوک: تیزترین عمق ۵٫۲۴ mm (گزارش، چیزی ذخیره نشد).', h.logs.join(' | '));
}

// ---------------- a scan that finds no focus: each of the nine fail reasons (and a dark frame), end to end ----------------
// The nozzle is sent back to the depth the operator set (the restore), the report names the check that blocked with the figures, what clears
// it, and where the nozzle is (a COMMANDED belief). Scores are SIMULATED. Nothing is stored; no tip check follows a failure.
// Units and the names the page's older texts already use for a program or a button (MVS, STOP, ARM, camera_service, Home) are not English words in the sense of the rule.
const FNOT_ENGLISH = t => (t.replace(/\bmm\b|\bms\b|MVS|\bZ\b|E-Stop|\bSTOP\b|\bARM\b|\bHome\b|camera_service/g, '').match(/[A-Za-z_]{3,}/g) || []);
async function focusFails(name, sessOpts, words, o = {}) {
  const { h, sess } = focusRig(Object.assign({ sess: sessOpts }, o.rig || {}));
  const r = await h.run('vcalFocus()');
  const out = h.out(FOUT), t = plain(out);
  const zs = h.ofKind('api').map(c => /^\/api\/head\/z-to\?nozzle=1&mm=(.+)$/.exec(c.path)).filter(Boolean).map(m => +m[1]);
  const bad = [];
  if (r !== false) bad.push(`result ${r}`);
  if (!out.includes('⛔ رد') || out.includes('tag ok')) bad.push('not the fail tag');
  if ((t.match(/⛔/g) || []).length !== 1) bad.push(`${(t.match(/⛔/g) || []).length} marks «⛔» in the report, not the one of its tag`);
  for (const w of [...words, 'رفع:', 'به عمقی که خودتان گذاشته بودید (۶٫۰۰ میلی‌متر) برگردانده شد', fwhere(6.0), `${fdig(sess.rows.length, 0)} عمق بررسی شد`,
    `${fdig(zs.length, 0)} فرمان Z از حداکثر ${fdig(sess.maxMoves, 0)}`]) if (!t.includes(w)) bad.push(`missing «${w}»`);
  for (const w of [...(o.not || []), 'لرز', 'فرمان برگرداندن نازل به عمق شما فرستاده نشد']) if (t.includes(w)) bad.push(`has «${w}»`);
  if (zs.length < 2 || zs[zs.length - 1] !== 6) bad.push(`the last Z is ${zs[zs.length - 1]}, not the depth the operator set`);
  if (o.zOk && !zs.every(o.zOk)) bad.push(`a Z outside what ${name} allows: ${zs.join(' ')}`);
  if (h.status.z_heights.z_1 !== 600) bad.push(`the machine's record says ${h.status.z_heights.z_1} steps`);
  if (h.camCalls(/^\/tip/).length) bad.push('a tip check after a failure');
  if (h.camCalls(/\/finish$/).length !== 1 || h.camCalls(/\/cancel$/).length) bad.push('finish/cancel');
  if (h.ofKind('server').some(c => c.path !== '/api/status') || h.camCalls(/\/cal\//).length) bad.push('something was stored or read from the records');
  if (!noJunk(t)) bad.push('junk');
  if (FNOT_ENGLISH(t).length) bad.push(`English: ${FNOT_ENGLISH(t).join(',')}`);
  if (h.errors.length) bad.push(h.errors.map(e => e.message).join('|'));
  report(`focus fail verdict: ${name}`, bad.length === 0, `${bad.join('; ')} :: ${t.slice(0, 380)}`);
  return { h, sess, text: t, out };
}
{
  const hump = (peak, hi, lo) => z => (z === peak ? hi : lo);
  const FAILS = [
    ['focus_no_signal: the best score 0.0003 against a noise of 0.0120 (x 10000)', { stopFail: 'focus_no_signal', failAt: 10, score: () => 3e-8,
      failExtra: { range: 0, max_score: 3e-8, sigma: 1.2e-6, need_k: 10, need: 1.2e-5 } }, ['هیچ عمقی', 'بیشترین امتیاز ۰٫۰۰۰۳۰۰', 'نویز امتیاز ۰٫۰۱۲۰', 'چیز تیزی جلوی دوربین نبود', 'چراغ پایین روشن است']],
    ['focus_flat: a range of 0.0300 is 2.5 times the noise where 10 are needed', { stopFail: 'focus_flat', failAt: 10, score: z => (z === 5.0 ? 1e-4 + 3e-6 : 1e-4),
      failExtra: { range: 3e-6, max_score: 1.03e-4, sigma: 1.2e-6, need_k: 10, need: 1.2e-5 } }, ['تقریباً ثابت', 'فاصله‌ی بیشترین و کمترین امتیاز ۰٫۰۳۰۰', '۲٫۵ برابر نویز (۰٫۰۱۲۰)', 'دست‌کم ۱۰ برابر', 'نوک بیرون از بازه است']],
    ['focus_peak_above_window: the best at the top (4.00); nothing was sent above it', { stopFail: 'focus_peak_above_window', score: z => 1e-3 * (7 - z), failExtra: { top_mm: 4.0 } },
      ['بالاترین عمق بازه (۴٫۰۰ mm)', 'قله بالاتر از بازه است', 'فقط یک راهنمایی است، نه اندازه‌گیری', 'هیچ آزمونی ثابت نمی‌کند', 'هیچ نازلی بر پایه‌ی آن حرکت نکرد', 'دست‌کم ۱ mm بالاتر'],
      { zOk: z => z >= 4.0 - 1e-9, not: ['۶ مورد', 'از ۶۰'] }],       // the count of the pre-repo study that no test here reproduces is not repeated as a figure
    ['focus_peak_below_window: the best at the bottom (6.50); nothing was sent below it', { stopFail: 'focus_peak_below_window', score: z => 1e-5 * z, failExtra: { bottom_mm: 6.5 } },
      ['پایین‌ترین عمق بازه (۶٫۵۰ mm)', 'قله پایین‌تر از بازه است', 'فقط یک راهنمایی است، نه اندازه‌گیری', 'هرگز بیش از ۱٫۰ mm پایین‌تر از عمق شما نمی‌رود', 'آرام و از کنار نگاه کنید'],
      { zOk: z => z <= 6.5 + 1e-9 }],
    ['focus_low_prominence: 1.10 times the first depth where 1.15 are needed, 8.3 noises where 8 are needed', { stopFail: 'focus_low_prominence', score: hump(5.0, 1.1e-4, 1e-4),
      failExtra: { ratio: 1.1, need_ratio: 1.15, sigma_units: 8.33, need_sigma: 8 } },
      ['بهترین امتیاز ۱٫۱۰ است در برابر ۱٫۰۰ در اولین عمق', '۱٫۱۰ برابر (دست‌کم ۱٫۱۵ لازم است) ← همین رد کرد', '۸٫۳ برابر نویز (دست‌کم ۸ لازم است).', 'قله‌ی روشنی',
        'منحنی تقریباً تخت است'], { not: ['۸ لازم است) ← همین', 'منحنی پرنویز است'] }],
    ['focus_saturated: 99.9 % of the middle of the picture is white where 99.5 % is the limit', { stopFail: 'focus_saturated', sat: () => 0.999, failExtra: { sat: 0.999, max: 0.995 } },
      ['۹۹٫۹٪ از پیکسل‌های وسط تصویر سفید کامل', 'حد ۹۹٫۵٪', 'نور چراغ پایین را کم کنید']],
    ['focus_exposure_unstable: the brightness went from 100 to 140 (33.3 % of the mean) where 15 % is the limit', { stopFail: 'focus_exposure_unstable', mean: z => 100 + (z - 4.0) * 16,
      failExtra: { drift: 1 / 3, max: 0.15, jitter: 0, jitter_max: 0.5, which: 'trend' } }, ['روندی یک‌طرفه داشت', '۳۳٫۳٪ از میانگین از اولین عمق تا آخرین (حد ۱۵٪)', 'نوردهی خودکار دوربین را خاموش کنید'],
      { not: ['بی‌قاعده'] }],
    ['focus_verify_failed: 2.00 at the estimate (5.24) where the scan promised at least 3.52', { stopFail: undefined, verifyScore: 2e-4 },
      ['بعد از برگشت به عمق برآوردشده (۵٫۲۴ mm) امتیاز ۲٫۰۰ بود', 'دست‌کم ۳٫۵۲', 'لقی در Z']],
    ['focus_dark: a middle of the picture of 4.0 grey levels where 8 are the least, at the first depth', { stopFail: 'focus_dark', failAt: 0, mean: () => 4,
      failExtra: { mean: 4, min: 8, z_mm: 4.0 } }, ['در عمق ۴٫۰۰ mm', 'خیلی تاریک است', 'میانگین روشنایی وسط تصویر ۴٫۰ از ۲۵۵', 'دست‌کم ۸ لازم است', 'چراغ پایین را روشن کنید']],
  ];
  for (const [name, so, words, o] of FAILS) await focusFails(name, so, words, o || {});

  // The numbers come from the result's series when it has them; with the series absent (a service that sent none) from the detail, and when neither has
  // them the text says «نامعلوم» - never undefined, NaN or a number made up.
  const stripped = (sessOpts, mut) => focusRig({ sess: sessOpts, finishMut: f => mut(f) });
  for (const [name, so, mut, words, not] of [
    ['focus_no_signal from the detail alone (max_score 0.0003, sigma 0.0120)', { stopFail: 'focus_no_signal', failAt: 10, score: () => 3e-8, failExtra: { max_score: 3e-8, sigma: 1.2e-6 } },
      f => { f.result.scores = []; f.result.sigmas = []; return f; }, ['بیشترین امتیاز ۰٫۰۰۰۳۰۰', 'نویز امتیاز ۰٫۰۱۲۰']],
    ['focus_flat from the detail alone (range 0.0300 over a sigma of 0.0120: 2.5)', { stopFail: 'focus_flat', failAt: 10, score: z => (z === 5.0 ? 1e-4 + 3e-6 : 1e-4), failExtra: { range: 3e-6, sigma: 1.2e-6 } },
      f => { f.result.scores = []; f.result.sigmas = []; return f; }, ['۰٫۰۳۰۰', '۲٫۵ برابر نویز (۰٫۰۱۲۰)']],
    ['focus_low_prominence from the detail alone (ratio 1.10, 8.3 sigma units)', { stopFail: 'focus_low_prominence', score: hump(5.0, 1.1e-4, 1e-4), failExtra: { ratio: 1.1, sigma_units: 8.33 } },
      f => { f.result.scores = []; f.result.sigmas = []; return f; }, ['۱٫۱۰ برابر', '۸٫۳ برابر نویز']],
    ['focus_saturated with no figure anywhere', { stopFail: 'focus_saturated', sat: () => 0.999, failExtra: { sat: null } },
      f => { f.result.sats = []; f.detail.sat = undefined; return f; }, ['نامعلوم٪ از پیکسل‌های وسط تصویر']],
    ['focus_exposure_unstable from the detail alone (drift 33.3 %)', { stopFail: 'focus_exposure_unstable', mean: z => 100 + (z - 4.0) * 16, failExtra: { drift: 1 / 3 } },
      f => { f.result.means = []; delete f.result.mean_drift_rel; delete f.result.mean_jitter_rel; return f; }, ['۳۳٫۳٪ از میانگین از اولین عمق تا آخرین (حد ۱۵٪)']],
    ['focus_verify_failed from the detail alone (2.00 against 3.52 at 5.24)', { verifyScore: 2e-4 }, f => { f.result.verify = null; return f; }, ['امتیاز ۲٫۰۰ بود', 'دست‌کم ۳٫۵۲', '(۵٫۲۴ mm)']],
  ]) {
    const rig = stripped(so, mut);
    const r = await rig.h.run('vcalFocus()');
    const t = ftext(rig.h);
    const bad = [];
    if (r !== false) bad.push(`result ${r}`);
    for (const w of [...words, 'رفع:']) if (!t.includes(w)) bad.push(`missing «${w}»`);
    if (!noJunk(t)) bad.push('junk');
    if (rig.h.errors.length) bad.push(rig.h.errors.map(e => e.message).join('|'));
    report(`focus fail text, the series absent from the result: ${name}`, bad.length === 0, `${bad.join('; ')} :: ${t.slice(0, 300)}`);
  }
  {
    // An «ok» whose own figures contradict it is NOT shown as a result: the page holds it to its own limits (the confirmed window, the verify minimum,
    // the two brightness limits, three scan depths) and says which figure disagrees. The nozzle was left at the estimate (a command): the text says where.
    const INC = 'سرویس دوربین «قبول» گفت، ولی عددهای خودش آن را تأیید نمی‌کنند';
    const OKBAD = [
      ['the peak depth is absent', f => { delete f.result.peak_mm; return f; }, 'قله بیرون از بازه‌ی تأییدشده است یا عدد نیست'],
      ['the peak depth (9.00) is outside the confirmed window (4.00 to 6.50)', f => { f.result.peak_mm = 9.0; return f; }, 'قله بیرون از بازه‌ی تأییدشده است یا عدد نیست'],
      ['the peak depth (3.50) is above the top of the window', f => { f.result.peak_mm = 3.5; return f; }, 'قله بیرون از بازه‌ی تأییدشده است یا عدد نیست'],
      ['the verify score (2.00) is under its minimum (3.52)', f => { f.result.verify = Object.assign({}, f.result.verify, { score: 2e-4 }); return f; }, 'امتیاز بازبینی از حداقل لازم کمتر است یا عدد نیست'],
      ['the verify is missing', f => { f.result.verify = null; return f; }, 'امتیاز بازبینی از حداقل لازم کمتر است یا عدد نیست'],
      ['the brightness trend (40 %) is over its limit (15 %)', f => { f.result.mean_drift_rel = 0.4; return f; }, 'روند روشنایی از حد بیشتر است یا عدد نیست'],
      ['the brightness trend is absent', f => { delete f.result.mean_drift_rel; return f; }, 'روند روشنایی از حد بیشتر است یا عدد نیست'],
      ['the brightness jitter (70 %) is over its limit (50 %)', f => { f.result.mean_jitter_rel = 0.7; return f; }, 'نوسان روشنایی از حد بیشتر است یا عدد نیست'],
      ['the brightness jitter is absent', f => { delete f.result.mean_jitter_rel; return f; }, 'نوسان روشنایی از حد بیشتر است یا عدد نیست'],
      ['two scan depths only (and the verify point makes three points)', f => { f.result.depths_mm = f.result.depths_mm.slice(0, 2); f.result.scores = f.result.scores.slice(0, 2); return f; }, 'کمتر از سه عمق‌اند'],
      ['depths and scores of different lengths', f => { f.result.scores = f.result.scores.slice(0, 5); return f; }, 'هم‌اندازه نیستند'],
      ['no result at all', f => { f.result = null; return f; }, 'هم‌اندازه نیستند'],
    ];
    const okBad = [];
    for (const [what, mut, phrase] of OKBAD) {
      const rig = stripped({}, mut);
      const r = await rig.h.run('vcalFocus()');
      const t = ftext(rig.h);
      const bad = [];
      if (r !== false) bad.push(`result ${r}`);
      for (const w of [INC, phrase, 'به این نتیجه اعتماد نمی‌شود', 'رفع:', fwhere(5.24)]) if (!t.includes(w)) bad.push(`missing «${w}»`);
      if (rig.h.out(FOUT).includes('tag ok') || t.includes('پیدا شد')) bad.push('shown as a result');
      if (rig.h.camCalls(/^\/tip/).length) bad.push('a tip check after an answer that is not trusted');
      if (rig.h.logs.some(l => l.includes('تیزترین عمق'))) bad.push('the job log names a sharpest depth');
      if (!noJunk(t) || FNOT_ENGLISH(t).length || /focus_[a-z_]+/.test(t)) bad.push('junk, English or an id');
      if (rig.h.errors.length) bad.push(rig.h.errors.map(e => e.message).join('|'));
      okBad.push(bad.length ? `${what}: ${bad.join('; ')} :: ${t.slice(0, 200)}` : null);
    }
    report(`focus: an ok verdict that its own figures contradict is refused as a result - ${OKBAD.length} ways (peak absent or outside the window, verify under its minimum or missing, trend or jitter over their limits or absent, fewer than three depths, unpaired series, no result): which figure disagrees is said, no sharpest depth is reported or logged, no tip check follows, and where the nozzle is`,
      okBad.every(x => x === null), okBad.filter(Boolean).slice(0, 2).join(' || '));
    // the nozzle was left at the estimate, so a second run starts from there and its confirm says so
    const second = stripped({}, f => { delete f.result.peak_mm; return f; });
    await second.h.run('vcalFocus()');
    const left = second.h.page('VCAL.focusLeft');
    report('... and the next run is told the nozzle was left at the estimate (5.24), below the hand-set depth (6.00), by the remembered state', left && left.nozzle === 1 && Math.abs(left.z - 5.24) < 1e-9 && Math.abs(left.zRef - 6.0) < 1e-9, canon(left));
    // the good answer is not caught by the same check
    const good = stripped({}, f => f);
    report('... while the unmodified ok answer passes every one of those checks', (await good.h.run('vcalFocus()')) === true);
  }
  {
    // nothing at all (no series, no detail figures): every number reads «نامعلوم», in words, and the words still say what clears it
    const rig = stripped({ stopFail: 'focus_low_prominence', score: hump(5.0, 1.1e-4, 1e-4) }, f => { f.result.scores = []; f.result.sigmas = []; f.detail = {}; return f; });
    const r = await rig.h.run('vcalFocus()');
    const t = ftext(rig.h);
    report('focus fail text with neither series nor detail figures: «نامعلوم» in place of every number, never undefined/NaN, and still «رفع:»', r === false && t.includes('نامعلوم برابر') && t.includes('رفع:') && noJunk(t), t.slice(0, 300));
  }
}

// ---------------- a begin the camera service refuses: nothing moves, nothing is confirmed, no session is left open ----------------
// The details are the ones vision_session.plan_focus raises (its Refusal(...) keywords): z_scale_unknown {n, why: no_z_cfg}, ref_focus_not_set
// {n, z_mm, why?}, nozzle_unhomed {n, why: reference}, focus_window_too_short {n, room_mm, need_mm, z_ref_mm, top_mm}.
const FWHERE_KEPT = z => `به نازل ۱ فرمان Z فرستاده نشد و روی همان عمق قبلی‌اش ${fdig(z)} میلی‌متر است (دستور داده‌شده، نه اندازه‌گیری‌شده).`;
const FWHERE_UNKNOWN = 'به نازل ۱ فرمان Z فرستاده نشد؛ ارتفاعش از پیش هم معلوم نبود.';
async function focusBeginRefused(name, refusal, words, o = {}) {
  const { h } = focusRig({ status: o.status, h: { begin: () => refusal } });
  const r = await h.run('vcalFocus()');
  const t = ftext(h);
  const bad = [];
  if (r !== false) bad.push(`result ${r}`);
  if (h.confirms.length || h.ofKind('api').length) bad.push('a confirm or a command');
  if (h.camCalls(/\/cancel$|\/sample$|\/finish$/).length) bad.push('a session call after a refused begin');
  if (h.ofKind('server').some(c => c.path !== '/api/status')) bad.push('a server call beyond /api/status');
  // a refusal that is the camera service's or the page's in general (not the focus's own) has its own words for «nothing moved»
  for (const w of [...words, ...(o.generic ? [] : ['هیچ حرکتی شروع نشد']), o.where || FWHERE_KEPT(6.0)]) if (!t.includes(w)) bad.push(`missing «${w}»`);
  for (const w of o.not || []) if (t.includes(w)) bad.push(`has «${w}»`);
  if (!/رفع:/.test(t)) bad.push('no «رفع:»');
  if (!noJunk(t)) bad.push('junk');
  if (/focus_[a-z_]+/.test(t)) bad.push('an id in the text');
  if (o.english !== false && FNOT_ENGLISH(t).length) bad.push(`English: ${FNOT_ENGLISH(t).join(',')}`);
  if (h.errors.length) bad.push(h.errors.map(e => e.message).join('|'));
  report(`focus begin refused by the camera service: ${name}`, bad.length === 0, `${bad.join('; ')} :: ${t.slice(0, 300)}`);
}
{
  const R = (reason, detail, status = 409) => ({ ok: false, reason, status, detail });
  await focusBeginRefused('z_scale_unknown - the status has no Z scale: nothing known about where nozzle 1 is', R('z_scale_unknown', { n: 1, why: 'no_z_cfg' }),
    ['مقیاس Z', 'پالس بر میلی‌متر'], { status: Object.assign(FOCUS_STATUS(), { z_cfg: {} }), where: FWHERE_UNKNOWN });
  await focusBeginRefused('ref_focus_not_set, the heads never homed', R('ref_focus_not_set', { n: 1, z_mm: null, why: 'not_homed' }),
    ['ارتفاع نازل‌ها معلوم نیست', 'نازل ۱', '«⌂ ریست هد»', 'جوگ'], { status: { z_homed: false, z_heights: FOCUS_STATUS().z_heights }, where: FWHERE_UNKNOWN, not: ['⟲ ریست'] });
  await focusBeginRefused('ref_focus_not_set, nozzle 1 at 0.00 mm (believed up): no hand-set depth', R('ref_focus_not_set', { n: 1, z_mm: 0 }),
    ['نازل ۱ طبق فرمان‌ها بالاست (عمق ۰٫۰۰ mm)', 'عمقی که با دست برایش تنظیم کرده باشید نداریم', 'با دکمه‌های Z تا جایی پایین بیاورید'],
    { status: FOCUS_STATUS({ z: { z_1: 0 } }), where: FWHERE_KEPT(0) });
  await focusBeginRefused('ref_focus_not_set with no depth in the detail: the words do not invent one', R('ref_focus_not_set', { n: 1, z_mm: null }),
    ['نازل ۱ طبق فرمان‌ها بالاست، پس'], { status: FOCUS_STATUS({ z: { z_1: 0 } }), where: FWHERE_KEPT(0), not: ['(عمق'] });
  await focusBeginRefused('nozzle_unhomed - nozzle 1 did not reach its top sensor at the last head reset', R('nozzle_unhomed', { n: 1, why: 'reference' }),
    ['نازل ۱ در آخرین ریست هد به سنسور بالا نرسید', 'فوکوس خودکار آن را حرکت نمی‌دهد', 'نازل دیگری را انتخاب کنید'],
    { status: Object.assign(FOCUS_STATUS(), { z_unhomed: [1] }), where: FWHERE_UNKNOWN, not: ['مرحله‌ی ۳ شروع نشد'] });
  await focusBeginRefused('focus_window_too_short - 0.15 mm of room above 0.40 mm where 0.50 mm (two steps) are needed',
    R('focus_window_too_short', { n: 1, room_mm: 0.15, need_mm: 0.5, z_ref_mm: 0.4, top_mm: 0.25 }),
    ['برای نازل ۱ تنظیم کرده‌اید (۰٫۴۰ mm) فقط ۰٫۱۵ mm جا تا خانه می‌ماند', 'دست‌کم ۰٫۵۰ mm (دو گام) لازم دارد', 'کمی پایین‌تر بیاورید', 'یا نازل دیگری را انتخاب کنید'],
    { status: FOCUS_STATUS({ z: { z_1: 40 } }), where: FWHERE_KEPT(0.4), not: ['بالاتر ببرید'] });
  await focusBeginRefused('focus_window_too_short with no figures in the detail: «نامعلوم», and the least room stays the page\'s own 0.50 mm', R('focus_window_too_short', { n: 1 }),
    ['فقط نامعلوم جا', 'دست‌کم ۰٫۵۰ mm']);
  await focusBeginRefused('the camera service is off', { ok: false, reason: 'camera_offline', detail: { why: 'timeout' } }, ['سرویس دوربین', 'جواب نداد', 'هیچ حرکتِ این بخش شروع نمی‌شود'], { generic: true, english: false });
  await focusBeginRefused('another plan is open in the camera service', { ok: false, reason: 'session_busy', detail: { session_id: 'other7', kind: 'plate', why: 'another_session', idle_s: 300 } }, ['برنامه‌ی دیگری در سرویس دوربین باز است'], { generic: true });
}

// ---------------- the run ends in the middle: the sample is refused, or the operator stops it, or a command gets no answer ----------------
// The commands that went out are exactly the plan's prefix, the session is cancelled once, nothing more is sent, and the text says where the
// nozzle was left - the LAST DEPTH SENT, as a command - and never blames vibration.
async function focusMid(name, rigOpts, words, o = {}) {
  const rig = focusRig(rigOpts);
  const { h, sess } = rig;
  const r = await h.run('vcalFocus()', o.tick);
  const t = ftext(h), raw = h.out(FOUT);
  const lastI = sess.posted.length ? sess.posted[sess.posted.length - 1].i : -1;
  const prefix = sess.steps.slice(0, lastI + 1);
  const expected = prefix.filter(x => ['z', 'light', 'moveto', 'r'].includes(x.op)).map(fPath);
  const got = h.ofKind('api').map(c => c.path);
  const sentZ = got.map(p => /^\/api\/head\/z-to\?nozzle=1&mm=(.+)$/.exec(p)).filter(Boolean).map(m => +m[1]);
  // where the text says the nozzle is: the last depth the page SENT (a command), or the depth it was at when none was sent
  const where = o.where || (sentZ.length ? fwhere(sentZ[sentZ.length - 1]) : FWHERE_KEPT(6.0));
  const bad = [];
  // the depth the nozzle was last sent to is what the plan (not the text) says it is
  if (rigOpts.expectLastZ !== undefined && ![].concat(rigOpts.expectLastZ).includes(sentZ[sentZ.length - 1])) bad.push(`the last depth sent was ${sentZ[sentZ.length - 1]}, not ${rigOpts.expectLastZ}`);
  if (r !== false) bad.push(`result ${r}`);
  // the commands that went out are the plan's prefix, and at most the one Z that was already on its way when the operator stopped it
  if (o.exact !== false && !(canon(got.slice(0, expected.length)) === canon(expected) && got.length - expected.length <= (o.extra || 0))) bad.push(`commands ${got.length} vs the prefix's ${expected.length}`);
  if (h.camCalls(/\/cancel$/).length !== 1 || !h.nothingAfterCancel()) bad.push('cancel');
  if (h.camCalls(/\/finish$/).length || h.camCalls(/^\/tip/).length) bad.push('finish or a tip check');
  for (const w of [...words, where, 'متوقف شد', 'فرمان دیگری فرستاده نشد']) if (!t.includes(w)) bad.push(`missing «${w}»`);
  for (const w of [...(o.not || []), 'لرز', 'ارتعاش', 'vibrat']) if (t.includes(w)) bad.push(`has «${w}»`);
  for (const w of o.notRaw || []) if (raw.includes(w)) bad.push(`the markup has «${w}»`);
  if (!noJunk(t)) bad.push('junk');
  if (/focus_[a-z_]+/.test(t)) bad.push('an id in the text');
  if (o.english !== false && FNOT_ENGLISH(t).length) bad.push(`English: ${FNOT_ENGLISH(t).join(',')}`);
  if (h.errors.length) bad.push(h.errors.map(e => e.message).join('|'));
  if (o.dots !== undefined) { const d = (h.out(FCURVE).match(/r="2\.5"/g) || []).length; if (d !== o.dots) bad.push(`${d} dots on the curve, not ${o.dots}`); }
  report(`focus run ends mid-way: ${name}`, bad.length === 0, `${bad.join('; ')} :: ${t.slice(0, 340)}`);
  return rig;
}
{
  const at = (n, mk) => ({ expectLastZ: 4.5, sess: (() => { let c = 0; return { sampleHook: (i, op) => (++c === n ? mk(op) : undefined) }; })() });
  const R = (reason, detail, extra) => Object.assign({ ok: false, reason, detail }, extra || {});
  await focusMid('not_settled (frames of one depth disagree): says the figures, does NOT say vibration', at(3, () => R('not_settled', { what: 'focus', t: 2.5, spread: 0.082, tol: 0.03 })),
    ['فریم‌های یک عمق به هم نخواندند', 'بعد از ۲٫۵ ثانیه امتیاز فریم‌ها ۸٫۲٪', 'حد این عمق ۳٫۰٪', 'از روی این عدد علتش معلوم نمی‌شود', 'انتظار برای هر میلی‌متر بالا رفتن Z'], { dots: 2 });
  await focusMid('focus_dark in the middle of a scan (3.2 grey levels where 8 are the least)', at(3, () => R('focus_dark', { cam: 'bottom', mean: 3.2, min: 8 })),
    ['خیلی تاریک است', 'میانگین روشنایی وسط تصویر ۳٫۲ از ۲۵۵', 'دست‌کم ۸ لازم است', 'چراغ پایین را روشن کنید'], { dots: 2 });
  await focusMid('camera_stale (says the focus does not score an old picture; the older kinds\' sentence about a gantry taken to a wrong place is not in it)', at(3, () => R('camera_stale', { cam: 'bottom', age: 4.2 })),
    ['تصویر تازه از دوربین', 'نرسید', 'روی عکس کهنه فوکوس را نمی‌سنجیم'], { not: ['گانتری را جای اشتباه می‌برد'] });
  await focusMid('pose_mismatch (why xy, as the service sends it: the gantry was moved by someone else; the focus moves none)', at(3, () => R('pose_mismatch', { k: 9, i: 20, why: 'xy', x: 101.2, y: 80, px: 100, py: 80, tol_mm: 0.05 })),
    ['گانتری وسط فوکوس از جایی که برنامه شروع شد', 'X=۱۰۱٫۲۰۰', 'فوکوس خودکار گانتری را حرکت نمی‌دهد'], { not: ['در توقف ۹'] });
  await focusMid('pose_mismatch (the datum changed: a reset in the middle)', at(3, () => R('pose_mismatch', { k: 9, why: 'datum' })), ['مرجع دستگاه وسط فوکوس عوض شد', 'فوکوس خودکار گانتری را حرکت نمی‌دهد', 'امتیازهای بعدی به نوک ربطی نداشتند'], { not: ['در توقف ۹'] });
  await focusMid('focus_no_signal for a frame the metric cannot score at all (no figures, no service text)', at(3, () => R('focus_no_signal', { n: 1, why: 'unusable_frame', error: '<img src=x onerror=alert(1)> window too small' })),
    ['نتوانست از تصویر دوربین پایین امتیاز تیزی بسازد', 'نازل دیگری حرکت نکرد'], { not: ['<img', 'onerror', 'window too small'], notRaw: ['<img', 'onerror', 'window too small'], dots: 2 });
  await focusMid('focus_no_signal for a score that was not a finite number', at(3, () => R('focus_no_signal', { n: 1, why: 'not_finite', mean: 41.26, z_mm: 4.5 })),
    ['در عمق ۴٫۵۰ mm امتیاز تیزی عدد درستی نشد', 'میانگین روشنایی وسط تصویر ۴۱٫۳ از ۲۵۵'], { not: ['هیچ عمقی'] });
  await focusMid('camera_offline in the middle of a scan', at(3, () => R('camera_offline', { why: 'timeout' })), ['سرویس دوربین', 'جواب نداد'], { english: false });
  await focusMid('an internal error with a hostile message: escaped, never markup', at(3, () => R('internal_error', { error: '<img src=x onerror=alert(1)>' })), ['خطای پیش‌بینی‌نشده', '&lt;img'], { notRaw: ['<img', 'onerror=alert(1)>'], english: false });
  await focusMid('a reason the page has no text for: said so, escaped', at(3, () => R('<b>never_heard_of_it', {})), ['پاسخی آمد که این صفحه متنش را ندارد', '&lt;b&gt;never'], { notRaw: ['<b>never'], english: false });
  // focus_move_budget from the camera service's own guard: each why has words of its own, with the figures (mm from the steps and the Z scale of 100/mm)
  const MB = [
    ['moves', { why: 'moves', moves: 14, max: 13, i: 20 }, ['۱۴ از حداکثر ۱۳']],
    ['op', { why: 'op', op: 'moveto', i: 20 }, ['کاری داشت که فوکوس خودکار انجام نمی‌دهد']],
    ['nozzle', { why: 'nozzle', op: 'z', nozzle: 2, i: 20 }, ['نازل ۲ داشت که نازل فوکوس نیست']],
    ['measure', { why: 'measure', what: 'tip', i: 20 }, ['اندازه‌گیری‌ای داشت که امتیاز تیزی با دوربین پایین نیست']],
    ['not_a_whole_step', { why: 'not_a_whole_step', mm: 4.003, i: 20 }, ['عمق ۴٫۰۰۳۰ mm', 'روی شبکه‌ی گام‌های Z نمی‌افتد']],
    ['scan', { why: 'scan', z_steps: 500, sent: 450, top: 400, bottom: 650, i: 20 }, ['عمق بعدی (۵٫۰۰ mm)', 'آخرین عمق فرستاده‌شده (۴٫۵۰ mm)', 'بازه‌ی ۴٫۰۰ mm تا ۶٫۵۰ mm']],
    ['estimate', { why: 'estimate', z_steps: 600, sent: 575, top: 400, bottom: 650, i: 20 }, ['برگشت به برآورد (۶٫۰۰ mm)', '(۵٫۷۵ mm)', 'یا داخل بازه‌ی ۴٫۰۰ mm تا ۶٫۵۰ mm نبود']],
    ['restore', { why: 'restore', z_steps: 590, sent: 575, top: 400, bottom: 650, i: 20 }, ['بازگرداندن نازل (۵٫۹۰ mm)']],
    ['scan_disagrees', { why: 'scan_disagrees', asked: -1.5, z_steps: 475, i: 20 }, ['دو حساب سرویس دوربین از عمق بعدی با هم نخواندند', '۱٫۵۰۰۰ mm', '۴٫۷۵ mm']],
  ];
  for (const [w, d, words] of MB) {
    await focusMid(`focus_move_budget from the service (${w}): its own words with the figures, and that the move was not sent`, at(3, () => R('focus_move_budget', d, { abort: true })),
      [...words, 'آن فرمان فرستاده نشد', 'خطای برنامه‌ی سرویس دوربین، نه مشکل نازل'.replace('خطای برنامه‌ی سرویس دوربین، نه', 'این خطای برنامه‌ی سرویس دوربین است، نه')], { not: ['نامعلوم از حداکثر نامعلوم'] });
  }
  // STOP and ⏹ in the middle: between two commands, and inside a wait
  const stopAfter = (n, what) => hh => { if (!hh.__done && hh.camCalls(/\/sample$/).length === n) { hh.__done = true; hh.page(what); } };
  await focusMid('STOP (stopCount) after the 2nd sample: at most the one Z already on its way is sent, never the next depth', { expectLastZ: [4.25, 4.5] }, ['STOP', 'برنامه همین‌جا ایستاد'], { tick: stopAfter(2, 'stopCount++'), extra: 1 });
  await focusMid('⏹ (the page\'s cancel) after the 2nd sample', { expectLastZ: [4.25, 4.5] }, ['لغو برنامه بعد از این حرکت'], { tick: stopAfter(2, 'VCAL.abort = true'), extra: 1 });
  {
    // STOP while a wait is running (the 300 + 100 ms/mm wait after a Z): the wait is left within one tick and nothing else goes out
    let seen = false;
    const rig = await focusMid('STOP in the middle of the wait after the first move up to 4.00', { expectLastZ: 4.0 }, ['STOP'], {
      tick: hh => { if (!seen && hh.ofKind('api').some(c => c.path.includes('nozzle=1&mm=4.0000'))) { seen = true; hh.page('stopCount++'); } },
      exact: false });
    const paths = rig.h.ofKind('api').map(c => c.path);
    report('... and the tiles then show the depth the run stopped at (4.00, a command), though no sample was taken', plain(rig.h.out(FSTATS)).includes('۴٫۰۰ mm') && plain(rig.h.out(FSTATS)).includes('نامعلوم'), plain(rig.h.out(FSTATS)));
    report('... and nothing but the lamp, the two raises and the first move had gone out, no sample was taken', paths.length === 4 && paths[3] === '/api/head/z-to?nozzle=1&mm=4.0000' && rig.sess.posted.length === 0, paths.join(' '));
  }
  {
    // another window cancelled the session: the GET before the next Z says so, and that Z is never sent
    const rig = await focusMid('the session was cancelled from another window before the first move of nozzle 1', { h: { sessionGet: hh => (hh.ofKind('api').length >= 3 ? { ok: false, reason: 'not_found', abort: true, detail: { why: 'no_such_session' } } : null) } },
      ['از پنجره‌ی دیگری لغو شد'], { exact: false, where: FWHERE_KEPT(6.0) });
    const paths = rig.h.ofKind('api').map(c => c.path);
    report('... only the lamp and the two raises went out, and no cancel was needed twice', paths.length === 3 && !paths.some(p => p.includes('nozzle=1')), paths.join(' '));
  }
  // A Z command that gets no answer, or is refused
  const noAnswer = await focusMid('the Z command to 4.50 gets no answer: the text says the lift may or may not have taken it', { expectLastZ: 4.5, h: { api: async p => (p.includes('nozzle=1&mm=4.5000') ? null : 'default') } },
    ['سرور دستگاه جواب نداد', 'آخرین فرمان Z نازل ۱ (رفتن به ۴٫۵۰ میلی‌متر) تأیید نشد', 'یا روی ۴٫۲۵ میلی‌متر مانده یا به ۴٫۵۰ میلی‌متر رفته است', 'فقط فرمان، نه اندازه‌گیری'],
    { exact: false, where: 'آخرین فرمان Z نازل ۱', not: ['نازل ۱ اکنون روی عمق ۴٫۵۰'] });
  report('... and the unanswered command was the last one sent: no sample, no later command', noAnswer.h.ofKind('api').pop().path === '/api/head/z-to?nozzle=1&mm=4.5000' && noAnswer.sess.posted.length === 2);
  const refused = await focusMid('the Z command to 4.50 is refused by the server (a run holds the machine): nothing was sent for it, so the nozzle stays at 4.25',
    { expectLastZ: 4.5, h: { api: async p => (p.includes('nozzle=1&mm=4.5000') ? { armed: true, error: 'run active', code: 'run_busy' } : 'default') } },
    ['چرخه‌ی تولید روی سرور در حال اجراست'], { exact: false, where: fwhere(4.25), not: ['تأیید نشد'], english: false });
  report('... and its refusal is the last thing that went out, with the 4.25 as the last depth sent', refused.h.ofKind('api').pop().path === '/api/head/z-to?nozzle=1&mm=4.5000' && refused.sess.posted.length === 2);
}

// ---------------- the other ends: a confirm declined, a finish that does not come, a verdict the page cannot read, a count that differs ----------------
{
  // a declined confirm: nothing moved, the session is cancelled, and the words say where the nozzle is (where it was)
  const { h } = focusRig({ h: { confirm: false } });
  const r = await h.run('vcalFocus()');
  const t = ftext(h);
  report('focus: a declined confirm: nothing is sent, the session is cancelled once, and the nozzle is said to be where it was (a belief)',
    r === false && h.confirms.length === 1 && h.ofKind('api').length === 0 && h.camCalls(/\/cancel$/).length === 1 && h.camCalls(/\/sample$|\/finish$/).length === 0
    && t.includes('تأیید نکردید') && t.includes('هیچ حرکتی انجام نشد') && t.includes(FWHERE_KEPT(6.0)) && noJunk(t), t.slice(0, 200));
}
{
  // the finish never comes: the scan was done, the nozzle is at the estimate, and the text says exactly that
  const { h } = focusRig({ finishMut: () => ({ ok: false, reason: 'camera_offline', detail: { why: 'timeout' } }) });
  const r = await h.run('vcalFocus()');
  const t = ftext(h);
  report('focus: the finish does not answer: the run is not called ok, no tip check, the nozzle is said to be at the last depth sent (5.24, a command), the session is cancelled',
    r === false && t.includes('سرویس دوربین') && t.includes(fwhere(5.24)) && h.camCalls(/^\/tip/).length === 0 && h.camCalls(/\/cancel$/).length === 1 && h.camCalls(/\/cal\//).length === 0 && noJunk(t), t.slice(0, 260));
}
{
  const { h } = focusRig({ finishMut: f => Object.assign(f, { verdict: 'maybe' }) });
  const r = await h.run('vcalFocus()');
  const t = ftext(h);
  report('focus: a verdict that is neither ok nor fail is refused in words, with where the nozzle is; nothing is called ok', r === false && t.includes('نه «قبول» بود و نه «رد»') && t.includes(fwhere(5.24)) && h.camCalls(/^\/tip/).length === 0 && noJunk(t), t.slice(0, 260));
}
{
  // the fixture's literal finish answer: it counts 10 Z moves where the fixture's own plan sends 9 for nozzle 1 - the page says its own count and warns
  const { h } = focusRig({ finishMut: () => clone(FFIN.response_ok_example) });
  const r = await h.run('vcalFocus()');
  const t = ftext(h);
  report('focus: the fixture\'s own finish says 10 Z moves where 9 were sent: the page reports 9 (its own) and says the service counted 10; left_at agrees, so it does not warn about that',
    r === true && t.includes('۹ فرمان Z از حداکثر ۱۳') && t.includes('سرویس دوربین ۱۰ فرمان Z شمرده، ولی این صفحه ۹ فرمان فرستاد') && !t.includes('می‌گوید نازل روی'), t.slice(-420));
  const h2 = focusRig({ finishMut: f => Object.assign(f, { result: Object.assign(f.result, { left_at_mm: 5.0 }) }) }).h;
  const r2 = await h2.run('vcalFocus()');
  const t2 = ftext(h2);
  report('focus: a service that says the nozzle was left at 5.00 where the last command was to 5.24: the page says its own and keeps it a belief',
    r2 === true && t2.includes('سرویس دوربین می‌گوید نازل روی ۵٫۰۰ mm مانده، ولی این صفحه آخرین فرمان را به ۵٫۲۴ mm فرستاد') && t2.includes(fwhere(5.24)) && noJunk(t2), t2.slice(-420));
}
{
  // a plan whose restore never comes (the service forgot it): the scan failed, no Z followed, so the text says the nozzle was NOT sent back
  const { h } = focusRig({ sess: { stopFail: 'focus_flat', failAt: 4, score: () => 1e-4, mutateTail: (t, k) => (k === 'restore' ? [] : t) } });
  const r = await h.run('vcalFocus()');
  const t = ftext(h);
  report('focus: a failed scan\'s job log line has the kind and the reason id, and says nothing was stored',
    h.logs.filter(l => l.includes('فوکوس نوک') && !l.includes('شروع')).join('|') === 'کالیبراسیون فوکوس نوک: پیدا نشد: امتیاز تخت (focus_flat) (گزارش، چیزی ذخیره نشد).', h.logs.join(' | '));
  report('focus: a failed scan whose restore was not in the plan: the text says the return was NOT sent and that the nozzle is at the last depth (5.00), and it does not say it was brought back',
    r === false && t.includes('فرمان برگرداندن نازل به عمق شما فرستاده نشد؛ نازل ۱ همان‌جایی است که آخرین فرمان گذاشت') && t.includes(fwhere(5.0)) && !t.includes('برگردانده شد') && t.includes('سرویس دوربین می‌گوید نازل روی ۶٫۰۰ mm مانده') && noJunk(t), t.slice(0, 500));
}
{
  // exclusion: the focus button refuses beside the runner, a hand step, a step of a run, a run the server holds, another plan of this page and a routine of this page
  for (const [what, set, words] of [['the runner', 'autoRunning = true', 'اجرای خودکار'], ['a hand step', 'handStep = true', 'اجرای خودکار'], ['a step of a run', 'stepBusy = {}', 'اجرای خودکار'],
    ['a run the server holds', 'prdServerRun = true', 'اجرای خودکار'], ['another plan of this page', 'VCAL.busy = true', 'همین صفحه'], ['a routine of this page', 'PAGE_MOTION.set(99, "goPark")', 'پارک هنوز در جریان است']]) {
    const { h } = focusRig();
    h.page(set);
    const r = await h.run('vcalFocus()');
    report(`focus: while ${what} is running the button refuses in words, before any begin, confirm or command`, r === false && h.calls.length === 0 && h.cam.began === 0 && plain(h.out(FOUT)).includes(words) && noJunk(plain(h.out(FOUT))), plain(h.out(FOUT)).slice(0, 120));
  }
  // the form: the nozzle list follows the fitted count; a nozzle that is not fitted, and a Z wait the form does not allow, are refused in words
  {
    const { h } = focusRig({ status: Object.assign(FOCUS_STATUS(), { nozzle_count: 3 }) });
    h.page('vcalFocusRender()');
    const opts = [...h.out('vcalFocusNoz').matchAll(/<option value="(\d+)">/g)].map(m => +m[1]);
    h.els.get('vcalFocusNoz').value = '5';
    const p5 = h.page('vcalFocusParams()');
    h.els.get('vcalFocusNoz').value = '2';
    const p2 = h.page('vcalFocusParams()');
    h.page('vcalFocusRender()');
    report('focus form: the nozzle list has one option per fitted nozzle (3); nozzle 5 is refused as input (1 to 3), nozzle 2 sends the fixed window; a render keeps a valid choice',
      canon(opts) === canon([1, 2, 3]) && p5.bad && p5.bad.min === 1 && p5.bad.max === 3 && p2.params && p2.params.nozzle === 2 && canon(p2.params.window_mm) === canon([-2, 0.5])
      && h.els.get('vcalFocusNoz').value === '2', canon([opts, p5, p2]));
    const fa = plain(h.page('VISION_FA.bad_input(vcalFocusParams.call(null).bad || { field: "نازل", min: 1, max: 3 })'));
    report('... and the refusal for it is in words, naming the field and the range', fa.includes('نازل') && noJunk(fa) && /۱/.test(fa) && /۳/.test(fa), fa);
  }
  for (const [name, inputs] of [['a Z wait of 10 ms per mm (below the least the form allows)', { vcalZMsPerMm: '10' }], ['a Z wait of 5000 ms per mm (above the most the form allows)', { vcalZMsPerMm: '5000' }],
    ['a Z wait that is not a number', { vcalZMsPerMm: 'abc' }]]) {
    const { h } = focusRig({ h: { inputs } });
    const r = await h.run('vcalFocus()');
    const t = ftext(h);
    report(`focus form: ${name}: refused in words, nothing sent, no begin`, r === false && h.calls.length === 0 && h.cam.began === 0 && t.includes('انتظار برای هر میلی‌متر') && noJunk(t), t.slice(0, 200));
  }
}

// ---------------- the score-versus-depth curve: 0, 1 and 2 points, values that are not numbers, a window with no width ----------------
{
  const h = harness();
  const svg = (arg) => h.page(`vcalFocusCurveSvg(${arg})`);
  const dots = s => (s.match(/r="2\.5"/g) || []).length;
  const noBad = s => !/undefined|NaN|Infinity|\[object|null/.test(s);
  const e0 = svg('{ pts: [], top: 4, bottom: 6.5, zRef: 6 }');
  report('curve: no points draws the frame and the axis and says there is no sample; no dot, no line, no ring, nothing undefined',
    e0.startsWith('<svg') && e0.includes('هنوز نمونه‌ای نیست') && dots(e0) === 0 && !e0.includes('<polyline') && !e0.includes('r="6"') && noBad(e0), e0.slice(0, 200));
  const e1 = svg('{ pts: [{ z: 5, score: 2e-4, stage: "scan" }], top: 4, bottom: 6.5, zRef: 6 }');
  report('curve: one point is one dot with the ring on it, and no line', dots(e1) === 1 && e1.includes('r="6"') && !e1.includes('<polyline') && !e1.includes('هنوز نمونه‌ای نیست') && noBad(e1));
  const e2 = svg('{ pts: [{ z: 5.25, score: 3e-4, stage: "scan" }, { z: 5, score: 2e-4, stage: "scan" }], top: 4, bottom: 6.5, zRef: 6 }');
  const xs = (/<polyline points="([^"]*)"/.exec(e2) || ['', ''])[1].split(' ').map(p => +p.split(',')[0]);
  report('curve: two points are two dots and a line, drawn in order of depth (the points given in the other order), the ring on the higher score',
    dots(e2) === 2 && xs.length === 2 && xs[0] < xs[1] && (e2.match(/r="6"/g) || []).length === 1 && noBad(e2), `${xs}`);
  const bad = svg('{ pts: [{ z: 4, score: NaN }, { z: Infinity, score: 1e-4 }, { z: 4.5, score: -Infinity }, null, undefined, 7, "x", { z: "x", score: 1 }, { z: 5, score: 2e-4 }, { z: 5.25, score: null }], top: 4, bottom: 6.5, zRef: 6 }');
  report('curve: entries that are NaN, infinite, null, text, or not objects are left out; the one good point stays; nothing in the markup is NaN/undefined', dots(bad) === 1 && !bad.includes('<polyline') && noBad(bad), bad.slice(0, 160));
  const zero = svg('{ pts: [{ z: 4, score: 0 }, { z: 4.25, score: 0 }, { z: 4.5, score: 0 }], top: 4, bottom: 6.5 }');
  report('curve: all scores 0 do not divide by zero (no NaN, no Infinity; the dots sit on the base line)', dots(zero) === 3 && noBad(zero), zero.slice(0, 120));
  const narrow = svg('{ pts: [{ z: 5, score: 1e-4 }], top: 5, bottom: 5, zRef: 5 }');
  const nowin = svg('{ pts: [{ z: 5, score: 1e-4 }, { z: 5.5, score: 2e-4 }] }');
  report('curve: a window with no width, or none given, is taken from the points (or made 1 mm wide): no NaN, the dots inside the frame',
    dots(narrow) === 1 && noBad(narrow) && dots(nowin) === 2 && noBad(nowin) && [...nowin.matchAll(/<circle cx="([\d.]+)"/g)].every(m => +m[1] >= 36 && +m[1] <= 310), `${narrow.slice(0, 80)}`);
  const out = svg('{ pts: [{ z: 3, score: 1e-4 }, { z: 9, score: 2e-4 }], top: 4, bottom: 6.5 }');
  report('curve: a point outside the window is held to the frame (no dot drawn outside it)', [...out.matchAll(/<circle cx="([\d.]+)"/g)].every(m => +m[1] >= 36 && +m[1] <= 310), out.slice(0, 120));
  const full = svg('{ pts: [{ z: 4, score: 1e-4 }, { z: 5, score: 4e-4 }], top: 4, bottom: 6.5, zRef: 6, peak: 5.24 }');
  const outside = svg('{ pts: [{ z: 4, score: 1e-4 }], top: 4, bottom: 6.5, zRef: 9, peak: 2 }');
  report('curve: the estimate is a dashed line and the depth the operator set a dotted one, each only when inside the window',
    full.includes('stroke-dasharray="4 3"') && full.includes('stroke-dasharray="1 3"') && !outside.includes('stroke-dasharray'));
  const texts = [...full.matchAll(/<text[^>]*>([^<]*)<\/text>/g)].map(m => m[1]);
  report('curve: every label is Persian text with Persian digits (4, 6.5, the top of the score axis, 0), none in ASCII digits', texts.length >= 5 && texts.every(t => !/[0-9]/.test(t))
    && texts.some(t => t.includes('۴٫۰۰')) && texts.some(t => t.includes('۶٫۵۰')) && texts.includes('۰') && texts.some(t => t.includes('عمق (mm)')), texts.join(' | '));
  const varNames = [...new Set([...full.matchAll(/var\((--[a-z-]+)\)/g)].map(m => m[1]))];
  report('curve: colours are the page\'s tokens only (var(--...) that the page defines), no hex, no rgb(), no named colour attribute',
    varNames.length >= 5 && varNames.every(v => html.includes(`${v}:`)) && !/#[0-9a-fA-F]{3,8}\b/.test(full) && !/rgb\(|hsl\(/.test(full) && !/\s(?:fill|stroke)="/.test(full.replace(/stroke-dasharray/g, '')), varNames.join(','));
  report('curve: it is an image with a label in Persian, left to right whatever the page direction', full.includes('role="img"') && full.includes('aria-label="امتیاز تیزی بر حسب عمق نازل"') && full.includes('direction:ltr'));
  // the series of a finished result
  const ser = x => h.page(`vcalFocusSeries(${x})`);
  report('series: the result\'s depths and scores pair up; the verify is added as its own point; unequal lengths or none give nothing',
    ser('{ depths_mm: [4, 4.25], scores: [1e-4, 2e-4], verify: { depth_mm: 4.2, score: 3e-4 } }').length === 3 && ser('{ depths_mm: [4, 4.25], scores: [1e-4], verify: {} }').length === 0
    && ser('{}').length === 0 && ser('{ depths_mm: [], scores: [] }').length === 0 && ser('{ depths_mm: [4], scores: [1e-4], verify: { depth_mm: "x", score: 1 } }').length === 1
    && ser('{ depths_mm: [4, 4.25], scores: [1e-4, 2e-4], verify: { depth_mm: 4.2, score: 3e-4 } }')[2].stage === 'verify');
}

// ---------------- what the page holds the camera service's contract to: the ids, the constants, the comments ----------------
{
  const h = harness();
  const keys = new Set(h.page('Object.keys(VISION_FA)'));
  const planWhy = new Set(h.page('Object.keys(VCAL_PLAN_WHY_FA)'));
  const ownWhy = new Set(h.page('Object.keys(VCAL_FOCUS_OWN_FA)'));      // the two ends that are this page's own verdict, not a rule of the plan
  const FIN = FXC.finish.fail_reasons, BEG = FXC.page_must_have_text_for.begin_refusals;
  const MID = FXC.page_must_have_text_for.mid_run.map(x => x.replace(/ \(.*\)$/, ''));
  report('the contract\'s lists are what this test pins (9 fail reasons, 4 begin refusals, 6 mid-run ones): a longer list in the fixture fails here until the page has text for the new id',
    FIN.length === 9 && BEG.length === 4 && MID.length === 6, `${FIN.length} ${BEG.length} ${MID.length}`);
  const all = [...new Set([...FIN, ...BEG, ...MID, 'focus_move_budget'])];
  report('every fail reason, begin refusal, mid-run reason and the budget guard of the contract has a Persian text in VISION_FA', all.every(r => keys.has(r)), all.filter(r => !keys.has(r)).join(', '));
  const camIds = all.filter(r => !['stop_pressed', 'cancelled'].includes(r));
  report('... and every one but the two the page makes itself (stop_pressed, cancelled) is an id in vision_session.REASONS', camIds.every(r => REASONS.includes(r)), camIds.filter(r => !REASONS.includes(r)).join(', '));
  const pyFocus = REASONS.filter(r => r.startsWith('focus_'));
  report('every focus_* id vision_session.REASONS has (the 11 of the automatic focus, and block 3\'s focus_not_found) is in VISION_FA',
    pyFocus.filter(r => r !== 'focus_not_found').length === 11 && pyFocus.every(r => keys.has(r)), pyFocus.join(','));
  const fx = 'Object.assign(vcalFocusInit({ nozzle: 1 }), { z: 6, zRef: 6, z0: 6, ppm: 100, moves: 0 })';
  const bare = all.map(r => [r, plain(h.page(`visionFa({ reason: "${r}", detail: {} }, undefined, ${fx})`))]);
  report('each of them, with no detail at all, still gives Persian that ends in a way out («رفع:» or the stop text), says where the nozzle is, and has no undefined/NaN/object',
    bare.every(([r, t]) => t.length > 40 && noJunk(t) && (/رفع:/.test(t) || ['stop_pressed', 'cancelled'].includes(r)) && t.includes('نازل ۱')), bare.filter(([r, t]) => !(t.length > 40 && noJunk(t))).map(([r]) => r).join(','));
  // every why the page itself sends in a bad_plan for the focus has its words
  const whys = new Set([...(block.slice(block.indexOf('function vcalFocusSetup('), block.indexOf('// The series of a finished run')).matchAll(/'(focus_[a-z_]+)'/g))].map(m => m[1]));
  for (const w of [...block.matchAll(/why: '(focus_[a-z_]+)'/g)].map(m => m[1])) whys.add(w);
  const pageWhys = [...whys].filter(w => !['focus_move_budget', 'focus_dark', 'focus_no_signal', 'focus_flat', 'focus_window_too_short', 'focus_peak_above_window', 'focus_peak_below_window',
    'focus_low_prominence', 'focus_saturated', 'focus_exposure_unstable', 'focus_verify_failed'].includes(w));
  report('every focus_* why the page\'s own rules send in a bad_plan (parsed from the code, at least 20) has its words in VCAL_PLAN_WHY_FA',
    pageWhys.length >= 20 && pageWhys.every(w => planWhy.has(w) || ownWhy.has(w)), pageWhys.filter(w => !planWhy.has(w) && !ownWhy.has(w)).join(', ') + ` of ${pageWhys.length}`);
  report('the page\'s own verdicts (VCAL_FOCUS_OWN_FA) are exactly focus_server_z and focus_ok_inconsistent, are sent by the page, and are not also a rule of the plan',
    canon([...ownWhy].sort()) === canon(['focus_ok_inconsistent', 'focus_server_z']) && [...ownWhy].every(w => pageWhys.includes(w) && !planWhy.has(w)), [...ownWhy].join(','));
  const pw = pageWhys.map(w => [w, plain(h.page(`VISION_FA.bad_plan({ k: 3, why: "${w}" }, undefined, ${fx})`))]);
  report('... and each, with no figures, still reads as Persian with a way out and no id in it', pw.every(([w, t]) => noJunk(t) && t.includes('رفع:') && !/focus_[a-z_]+/.test(t)), pw.filter(([w, t]) => !(noJunk(t) && !/focus_[a-z_]+/.test(t))).map(([w]) => w).join(','));
  // The figures of the rule texts. A figure dropped from a sentence still leaves Persian that reads well and ends in a way out, so each is pinned by value.
  const camTop = h.page('CAM_FA.top'), camBottom = h.page('CAM_FA.bottom');
  const bp = (why, d) => plain(h.page(`VISION_FA.bad_plan(${JSON.stringify(Object.assign({ k: 3, why }, d))}, undefined)`));
  const FIGS = [
    ['focus_envelope', { what: 'step', got: 0.5, want: 0.25 }, ['(۰٫۵۰۰ به‌جای ۰٫۲۵۰)']],
    ['focus_light', { cam: 'top' }, [`چراغ ${camTop} را فرمان می‌دهد`]],
    ['focus_light', { cam: 'bottom' }, [`چراغ ${camBottom} را فرمان می‌دهد`]],
    ['focus_z_range', { nozzle: 7, mm: 3.5, top: 4, bottom: 6.5 }, ['Z نازل ۷ را به ۳٫۵۰ mm می‌برد', '(۴٫۰۰ mm تا ۶٫۵۰ mm)']],
    ['focus_z_grid', { mm: 4.003, ppm: 100 }, ['عمق ۴٫۰۰۳۰ mm', '(هر ۰٫۰۱۰۰ mm)']],
    ['focus_z_max', { mm: 6.75, z_max: 6.5 }, ['عمق ۶٫۷۵ mm از حداکثر', '(۶٫۵۰ mm)']],
    ['focus_first_up', { mm: 5.5, top: 4, z_ref: 6 }, ['به ۵٫۵۰ mm است', '(۴٫۰۰ mm)', 'عمق شما (۶٫۰۰ mm)']],
    ['focus_measure_z', { got: 4.5, want: 4.25 }, ['برای عمق ۴٫۵۰ mm', 'روی ۴٫۲۵ mm است']],
    ['focus_live_z', { got: 4.5, want: 4.25 }, ['برای عمق ۴٫۵۰ mm گزارش کرد', 'روی ۴٫۲۵ mm بود']],
    ['focus_live_nozzle', { got: 2, want: 1 }, ['نازل ۲ را گزارش کرد', 'می‌شود (۱)']],
    ['focus_scan_step', { mm: 4.75, want: 4.5 }, ['عمق بعدی ۴٫۷۵ mm است', 'یک گام (۰٫۲۵ mm) پایین‌تر', 'یعنی ۴٫۵۰ mm']],
    ['focus_estimate', { mm: 5.5, deepest: 5.25 }, ['برآورد (۵٫۵۰ mm)', 'اندازه گرفته شد (۵٫۲۵ mm)']],
    ['focus_restore', { mm: 5.9, z_ref: 6 }, ['به ۵٫۹۰ mm می‌رود', 'گذاشتید (۶٫۰۰ mm)']],
    ['focus_wait', { waited: 300, owed: 400 }, ['(۳۰۰ از ۴۰۰ ms)']],
    ['focus_other_z', { nozzle: 2, mm: 3, late: true }, ['نازل ۲', 'وسط کار فوکوس', 'به ۳٫۰۰ mm می‌برد']],
    ['focus_raise', { nozzle: 3 }, ['نازل ۳ طبق فرمان‌ها پایین است']],
    ['focus_measure', { nozzle: 2 }, ['(نازل ۲)']],
  ];
  const figBad = FIGS.filter(([why, d, ws]) => { const t = bp(why, d); return !ws.every(w => t.includes(w)); }).map(([why, d, ws]) => `${why}: ${ws.filter(w => !bp(why, d).includes(w)).join(' | ')} :: ${bp(why, d).slice(0, 160)}`);
  report(`each figure of the focus rule texts is in the words: ${FIGS.length} sentences with distinct values, found one by one`, figBad.length === 0, figBad.slice(0, 3).join(' || '));
  // the begin refusals speak of the nozzle the operator chose, wherever they name it: from the detail, and (without one) from the run
  const fx3 = 'Object.assign(vcalFocusInit({ nozzle: 3 }), { z: 6, zRef: 6, z0: 6, ppm: 100, moves: 0 })';
  const bf = (reason, d) => plain(h.page(`VISION_FA.${reason}(${JSON.stringify(d)}, undefined, ${fx3})`));
  const times = (t, w) => t.split(w).length - 1;
  const NAMED = [['ref_focus_not_set (heads never homed)', 'ref_focus_not_set', { why: 'not_homed' }], ['ref_focus_not_set (believed up)', 'ref_focus_not_set', { z_mm: 0 }],
    ['nozzle_unhomed', 'nozzle_unhomed', { why: 'reference' }], ['focus_window_too_short', 'focus_window_too_short', { room_mm: 0.15, need_mm: 0.5, z_ref_mm: 0.4 }]];
  const namedBad = [];
  for (const [name, reason, d] of NAMED) {
    for (const [how, dd] of [['from the run', d], ['from the detail', Object.assign({ n: 3 }, d)]]) {
      const t = bf(reason, dd);
      if (times(t, 'نازل ۳') !== 2 || /نازل ۱|نازل نامعلوم/.test(t)) namedBad.push(`${name} ${how}: ${times(t, 'نازل ۳')} times`);
    }
  }
  report('the begin refusals name nozzle 3 twice each (once where they say what is wrong, once where they say what clears it), from the run and from the detail, and never nozzle 1', namedBad.length === 0, namedBad.join(' || '));
  // the shared (not-focus) texts of the same two reasons that block 3 already had: their figures, pinned here because the focus branches sit beside them
  const old1 = plain(h.page('VISION_FA.ref_focus_not_set({ why: "sweep_too_short", z_mm: 0.4 }, undefined)')), old2 = plain(h.page('VISION_FA.nozzle_unhomed({ n: 5 }, undefined)'));
  report('the shared texts beside the focus branches keep their figures: «sweep_too_short» says the depth (0.40 mm), a non-reference unhomed nozzle says its number (5) twice',
    old1.includes('نازل ۱ فقط ۰٫۴۰ mm پایین است') && times(old2, 'نازل ۵') === 2, `${old1.slice(0, 90)} | ${old2.slice(0, 90)}`);
  const darkTop = bf('focus_dark', { cam: 'top', mean: 3, min: 8 }), darkBottom = bf('focus_dark', { cam: 'bottom', mean: 3, min: 8 }), darkUpper = bf('focus_dark', { cam: 'upper', mean: 3, min: 8 });
  report('focus_dark names the camera that was too dark: the top camera, the bottom camera, and «upper» as the top one', darkTop.includes(`تصویر دوربین ${camTop}`) && darkBottom.includes(`تصویر دوربین ${camBottom}`) && darkUpper.includes(`تصویر دوربین ${camTop}`)
    && camTop !== camBottom, `${camTop} | ${camBottom}`);
  // the constants are the camera service's
  const coreText = readFileSync(join(root, 'vision_core.py'), 'utf8');
  const num = (text, name) => { const m = new RegExp(`^${name}\\s*=\\s*(-?[0-9.]+)`, 'm').exec(text); return m ? Number(m[1]) : null; };
  const dflt = k => { const m = new RegExp(`_DEFAULTS = dict\\([^)]*?\\b${k}=(-?[0-9.]+)`).exec(coreText); return m ? Number(m[1]) : null; };
  const win = /^FOCUS_WINDOW_MM = \((-?[0-9.]+), (-?[0-9.]+)\)/m.exec(pyText);
  const P = e => h.page(e);
  report('the page\'s window constants are vision_session\'s: 2.0 mm up, 1.0 mm down, step 0.25, the default window (-2.0, 0.5), two steps of room, 3 frames a depth',
    P('VCAL_FOCUS_UP_MAX_MM') === num(pyText, 'AXES_WINDOW_UP_MAX_MM') && P('VCAL_FOCUS_DOWN_MAX_MM') === num(pyText, 'AXES_WINDOW_DOWN_MAX_MM') && P('VCAL_FOCUS_STEP_MM') === num(pyText, 'AXES_SWEEP_STEP_MM')
    && win && canon(P('VCAL_FOCUS_WINDOW_MM')) === canon([+win[1], +win[2]]) && P('VCAL_FOCUS_MIN_ROOM_MM') === num(pyText, 'FOCUS_ROOM_STEPS') * num(pyText, 'AXES_SWEEP_STEP_MM')
    && P('VCAL_FOCUS_FRAMES') === 3 && /^FOCUS_FRAMES = SETTLE_FRAMES\["bottom"\]/m.test(pyText) && /SETTLE_FRAMES = \{"top": 2, "bottom": 3\}/.test(pyText),
    canon([P('VCAL_FOCUS_UP_MAX_MM'), P('VCAL_FOCUS_DOWN_MAX_MM'), P('VCAL_FOCUS_STEP_MM'), P('VCAL_FOCUS_WINDOW_MM'), P('VCAL_FOCUS_MIN_ROOM_MM')]));
  report('the limits the texts quote are vision_core\'s decisions: 99.5 % saturated, a mean of 8, a drift of 15 %, 1.15 times and 8 sigma of prominence, 10 sigma of range',
    P('VCAL_FOCUS_LIM.sat_max') === num(coreText, 'FOCUS_SAT_MAX') && P('VCAL_FOCUS_LIM.mean_min') === num(coreText, 'FOCUS_MEAN_MIN') && P('VCAL_FOCUS_LIM.drift_max') === num(coreText, 'FOCUS_MEAN_DRIFT_MAX')
    && P('VCAL_FOCUS_LIM.prom_rel') === dflt('prom_rel') && P('VCAL_FOCUS_LIM.prom_k') === dflt('prom_k') && P('VCAL_FOCUS_LIM.flat_k') === dflt('flat_k'),
    canon([P('VCAL_FOCUS_LIM'), num(coreText, 'FOCUS_SAT_MAX'), num(coreText, 'FOCUS_MEAN_MIN'), num(coreText, 'FOCUS_MEAN_DRIFT_MAX'), dflt('prom_rel'), dflt('prom_k'), dflt('flat_k')]));
  report('the fixture agrees with both: its window, its step, its 11 depths and 13 Z moves', canon(FXC.params.window_mm || FXC.begin.request.params.window_mm) === canon(P('VCAL_FOCUS_WINDOW_MM'))
    && FXC.begin.response_example.envelope.focus.step_mm === P('VCAL_FOCUS_STEP_MM') && FXC.begin.response_example.envelope.focus.max_depths === 11 && FXC.begin.response_example.envelope.focus.max_z_moves === 13);
  // the comments above the functions that plan, check or send a Z
  const FOCUS_RESIDUAL_FNS = ['vcalFocusStart', 'vcalFocusSetup', 'vcalFocusBudget', 'vcalFocusPlanCheck', 'vcalFocusConfirmLines', 'vcalFocusSample', 'vcalFocusFinish', 'vcalFocus',
    'vcalFocusServerZ', 'vcalFocusOkCheck', 'vcalFocusRemember', 'vcalValidatePlan', 'vcalStep', 'vcalMeasure'];
  // The vcalFocus* functions that plan, check, send or decide nothing about a Z (they build text, a figure, a drawing or a form): judged, by name.
  const FOCUS_PLANS_NOTHING = ['vcalFocusNozzle', 'vcalFocusFig', 'vcalFocusWhere', 'vcalFocusInit', 'vcalFocusLiveFa', 'vcalFocusSeries', 'vcalFocusCurveSvg', 'vcalFocusIsRestore',
    'vcalFocusShow', 'vcalFocusParams', 'vcalFocusRender'];
  const lacking = FOCUS_RESIDUAL_FNS.map(name => {
    const c = commentAbove(name);
    if (c === null) return `${name}: no comment`;
    const miss = RESIDUAL_WORDS_C6.filter(w => !c.includes(w));
    return miss.length ? `${name}: ${miss.join('/')}` : null;
  }).filter(Boolean);
  report('every comment above a function that plans, checks or sends a Z for the focus states every standing residual (single-channel, needs a person, EDM, guard interlock, racking, travel limit, acknowledge, 106r)',
    lacking.length === 0, lacking.join(' | '));
  const fnComments = [...block.matchAll(/^(?:async )?function (vcalFocus\w*)\(/gm)].map(m => m[1]);
  const classified = new Set([...FOCUS_RESIDUAL_FNS.filter(n => n.startsWith('vcalFocus')), ...FOCUS_PLANS_NOTHING]);
  const unclassified = fnComments.filter(n => !classified.has(n)), vanished = [...classified].filter(n => !fnComments.includes(n));
  report('every vcalFocus* function in the page is either listed above as one whose comment states the residuals or judged by name to plan, check, send and decide nothing about a Z - a NEW one fails here until it is one or the other (no count to bump), and no listed name is gone',
    unclassified.length === 0 && vanished.length === 0 && fnComments.length > 0 && FOCUS_RESIDUAL_FNS.filter(n => n.startsWith('vcalFocus')).every(n => !FOCUS_PLANS_NOTHING.includes(n))
      && ['vcalFocusSetup', 'vcalFocusBudget', 'vcalFocusPlanCheck', 'vcalFocusSample', 'vcalFocusFinish', 'vcalFocus', 'vcalFocusConfirmLines', 'vcalFocusStart', 'vcalFocusServerZ'].every(n => FOCUS_RESIDUAL_FNS.includes(n)),
    `unclassified: ${unclassified.join(',')}; gone: ${vanished.join(',')}; ${fnComments.length} found`);
}

// ---------------- where each figure of a verdict text comes from: the run's series first, the detail's figure when the series has none ----------------
// Every case gives the series and the detail DIFFERENT numbers, so a text that reads the wrong source is told apart. All numbers are SIMULATED.
{
  const h = harness();
  const fxr = (res, o = {}) => `Object.assign(vcalFocusInit({ nozzle: 1 }), { z: 6, zRef: 6, z0: 6, ppm: ${o.ppm === undefined ? 100 : o.ppm}, moves: 0, result: ${JSON.stringify(res || {})} })`;
  const T = (reason, d, res, o) => plain(h.page(`VISION_FA.${reason}(${JSON.stringify(d || {})}, 'finish', ${fxr(res, o)})`));
  const cases = (name, list) => {
    const bad = [];
    for (const [what, text, has, not] of list) {
      for (const w of has) if (!text.includes(w)) bad.push(`${what}: missing «${w}» in ${text.slice(0, 200)}`);
      for (const w of not || []) if (text.includes(w)) bad.push(`${what}: has «${w}»`);
      if (!noJunk(text)) bad.push(`${what}: junk`);
    }
    report(`figures, ${name}: ${list.length} cases`, bad.length === 0, bad.slice(0, 3).join(' || '));
  };
  // the score and its decimals (vcalSc: by size, x 10000) and the depth (vcalMm)
  const sc = v => h.page(`plain1(vcalSc(${v}))`);
  h.page('globalThis.plain1 = s => String(s).replace(/<[^>]*>/g, "")');
  const SC = [[1e-2, '۱۰۰'], [0.009999, '۹۹٫۹۹'], [1e-4, '۱٫۰۰'], [0.5e-4, '۰٫۵۰۰۰'], [1e-6, '۰٫۰۱۰۰'], [5e-9, '۰٫۰۰۰۰۵۰'], [0, '۰٫۰۰۰۰۰۰'], [3e-2, '۳۰۰'], [-1e-4, '‎−۱٫۰۰']];
  const scBad = SC.filter(([v, want]) => sc(v) !== want).map(([v, want]) => `${v}: ${sc(v)} not ${want}`);
  report('vcalSc: a score is x 10000 with 0 decimals from 100, 2 from 1, 4 from 0.01, else 6 - at the exact boundaries too; none or NaN is «نامعلوم»; vcalMm has 2 decimals and the unit',
    scBad.length === 0 && sc('null') === 'نامعلوم' && sc('NaN') === 'نامعلوم' && h.page('plain1(vcalMm(4.5))') === '۴٫۵۰ mm' && h.page('plain1(vcalMm(null))') === 'نامعلوم' && h.page('plain1(vcalMm(4.5, 4))') === '۴٫۵۰۰۰ mm', scBad.join(' | '));
  // vcalS: a value from an answer, escaped, or «نامعلوم»
  const S = v => h.page(`vcalS(${v})`);
  report('vcalS: null, undefined, empty, an object, an array, NaN and Infinity are «نامعلوم»; 0, a string and a finite number print, escaped',
    ['null', 'undefined', '""', '({})', '([])', 'NaN', 'Infinity', '-Infinity'].every(v => S(v) === 'نامعلوم') && S('0') === '0' && S('"ab"') === 'ab' && S('7.5') === '7.5' && S('"<b>"') === '&lt;b&gt;' && S('false') === 'false',
    ['null', 'undefined', '""', '({})', '([])', 'NaN', 'Infinity', '0', '"<b>"'].map(v => `${v}=${S(v)}`).join(' '));
  const camNames = { top: h.page('CAM_FA.top'), bottom: h.page('CAM_FA.bottom') };
  const C = v => h.page(`vcalCam(${v})`);
  report('vcalCam: top and upper are the top camera, bottom and lower the bottom one; anything else (a number, an object, a name the table inherits) is «نامعلوم»',
    C('"top"') === camNames.top && C('"upper"') === camNames.top && C('"bottom"') === camNames.bottom && C('"lower"') === camNames.bottom && ['"constructor"', '"toString"', '"x"', '7', 'null', '({})', 'undefined'].every(v => C(v) === 'نامعلوم'),
    ['"top"', '"lower"', '"constructor"', '7'].map(v => `${v}=${C(v)}`).join(' '));
  // vcalFocusFig: the figures of a finished scan
  const FIG = r => canon(h.page(`vcalFocusFig(${r === undefined ? 'undefined' : `{ result: ${JSON.stringify(r)} }`})`));
  const empty = { n: 0, max: null, min: null, first: null, sigMax: null, sigFirst: null, sigBest: null, satBest: null, bestIdx: -1, drift: null, jitter: null, verify: {}, win: [] };
  report('vcalFocusFig: no run, no result, or a result that is not an object: every figure empty; the verify is {} and the window []', FIG(undefined) === canon(empty) && FIG({}) === canon(empty)
    && canon(h.page('vcalFocusFig({ result: 5 })')) === canon(empty) && canon(h.page('vcalFocusFig({ result: null })')) === canon(empty), FIG({}));
  report('vcalFocusFig: a verify that is null, text, a number or true is {} (a failed run\'s null never reaches a score read), and one that is an object is kept as it is',
    ['null', '"x"', '7', 'true'].every(v => canon(h.page(`vcalFocusFig({ result: { verify: ${v} } }).verify`)) === canon({})) && canon(h.page('vcalFocusFig({ result: { verify: { score: 3 } } }).verify')) === canon({ score: 3 }));
  const r1 = { scores: [1e-4, null, 3e-4, 3e-4], sigmas: [1e-6, 5e-6, 2e-6, 4e-6], means: [100, 140, 120, 120], sats: [0.1, 0.2, 0.3, 0.4], verify: { depth_mm: 5.2 }, window_abs_mm: [4, 6.5] };
  report('vcalFocusFig: of 1e-4, a missing score, 3e-4 and 3e-4 the best is the first of the equal maxima (index 2); n counts the scores that are numbers; the noise is the largest sigma, the first and the best one apart; the saturation is the best depth\'s; the page derives no brightness figure from the means (they are the service\'s)',
    FIG(r1) === canon({ n: 3, max: 3e-4, min: 1e-4, first: 1e-4, sigMax: 5e-6, sigFirst: 1e-6, sigBest: 2e-6, satBest: 0.3, bestIdx: 2, drift: null, jitter: null, verify: { depth_mm: 5.2 }, win: [4, 6.5] }), FIG(r1));
  report('vcalFocusFig: a first depth that is the best stays the best (index 0); a missing first score has no «first»',
    canon(JSON.parse(FIG({ scores: [5e-4, 1e-4, 2e-4] })).bestIdx) === '0' && JSON.parse(FIG({ scores: [null, 1e-4] })).first === null && JSON.parse(FIG({ scores: [null, 1e-4] })).bestIdx === 1);
  report('vcalFocusFig: a series shorter than the scores leaves the sigma and saturation of the best depth unknown, the first sigma known',
    canon([JSON.parse(FIG({ scores: [1e-4, 2e-4, 3e-4], sigmas: [1e-6], sats: [0.2] }))].map(f => [f.sigBest, f.sigFirst, f.satBest, f.sigMax])) === canon([[null, 1e-6, null, 1e-6]]));
  const BR = r => JSON.parse(FIG(r));
  report('vcalFocusFig: the brightness trend and jitter are the service\'s own figures (even 0), and none when it sent none or not a number - the page never derives one from the means (the old (max - min) / mean was another quantity than the limit it was held to: a ramp and a flicker of the same range read alike)',
    BR({ means: [100, 140, 120] }).drift === null && BR({ means: [100, 140, 120] }).jitter === null && BR({ mean_drift_rel: 0, mean_jitter_rel: 0 }).drift === 0 && BR({ mean_drift_rel: 0, mean_jitter_rel: 0 }).jitter === 0
      && BR({ means: [100, 140], mean_drift_rel: 0.07, mean_jitter_rel: 0.2 }).drift === 0.07 && BR({ means: [100, 140], mean_drift_rel: 0.07, mean_jitter_rel: 0.2 }).jitter === 0.2
      && BR({ mean_drift_rel: 'x', mean_jitter_rel: null }).drift === null && BR({ mean_drift_rel: 'x', mean_jitter_rel: null }).jitter === null);
  // focus_flat
  const FLAT = { scores: [1e-4, 1.03e-4, 1e-4], sigmas: [1.2e-6, 1.5e-6, 1e-6] };
  cases('focus_flat', [
    ['series wins over a detail that says otherwise', T('focus_flat', { range: 9e-6, sigma: 7e-6 }, FLAT), ['ثابت ماند: فاصله‌ی بیشترین و کمترین امتیاز ۰٫۰۳۰۰ است، یعنی ۲٫۰ برابر نویز (۰٫۰۱۵۰)، و برای قبول دست‌کم ۱۰ برابر لازم است']],
    ['one depth only: a range of nothing', T('focus_flat', {}, { scores: [1e-4], sigmas: [1e-6] }), ['امتیاز ۰٫۰۰۰۰۰۰ است، یعنی ۰٫۰ برابر نویز (۰٫۰۱۰۰)']],
    ['a noise of 0: no ratio', T('focus_flat', {}, { scores: [1e-4, 1.03e-4], sigmas: [0, 0] }), ['نامعلوم برابر نویز (۰٫۰۰۰۰۰۰)']],
    ['no scores, only a sigma: no range, no ratio, the noise is shown', T('focus_flat', {}, { sigmas: [1.2e-6] }), ['ثابت ماند: فاصله‌ی بیشترین و کمترین امتیاز نامعلوم است، یعنی نامعلوم برابر نویز (۰٫۰۱۲۰)']],
    ['scores but no sigmas: the detail\'s noise with the series\' range', T('focus_flat', { sigma: 1.5e-6 }, { scores: [1e-4, 1.03e-4] }), ['۰٫۰۳۰۰ است، یعنی ۲٫۰ برابر نویز (۰٫۰۱۵۰)']],
    ['nothing anywhere', T('focus_flat', {}, {}), ['ثابت ماند: فاصله‌ی بیشترین و کمترین امتیاز نامعلوم است، یعنی نامعلوم برابر نویز (نامعلوم)']],
  ]);
  // the window's top and bottom
  const WIN = { window_abs_mm: [4.0, 6.5] };
  cases('focus_peak_above_window: the top comes from top_mm, else the detail\'s window, else the result\'s', [
    ['top_mm', T('focus_peak_above_window', { top_mm: 4.5, window_abs_mm: [4.25, 6.5] }, WIN), ['بالاترین عمق بازه (۴٫۵۰ mm)']],
    ['top_mm of 0 is a number', T('focus_peak_above_window', { top_mm: 0, window_abs_mm: [4.25, 6.5] }, WIN), ['بازه (۰٫۰۰ mm)']],
    ['the detail\'s window', T('focus_peak_above_window', { window_abs_mm: [4.25, 6.5] }, WIN), ['بازه (۴٫۲۵ mm)']],
    ['the result\'s window', T('focus_peak_above_window', {}, WIN), ['بازه (۴٫۰۰ mm)']],
    ['a detail window that is not a list falls through to the result\'s', T('focus_peak_above_window', { window_abs_mm: 'x' }, WIN), ['بازه (۴٫۰۰ mm)']],
    ['a detail window with a non-number does not fall through', T('focus_peak_above_window', { window_abs_mm: ['x', 6.5] }, WIN), ['بازه (نامعلوم)']],
    ['nothing', T('focus_peak_above_window', {}, {}), ['بازه (نامعلوم)']],
  ]);
  cases('focus_peak_below_window: the bottom comes from bottom_mm, else the detail\'s window, else the result\'s', [
    ['bottom_mm', T('focus_peak_below_window', { bottom_mm: 6.25, window_abs_mm: [4.25, 6.75] }, WIN), ['پایین‌ترین عمق بازه (۶٫۲۵ mm)']],
    ['bottom_mm of 0 is a number', T('focus_peak_below_window', { bottom_mm: 0, window_abs_mm: [4.25, 6.75] }, WIN), ['بازه (۰٫۰۰ mm)']],
    ['the detail\'s window', T('focus_peak_below_window', { window_abs_mm: [4.25, 6.75] }, WIN), ['بازه (۶٫۷۵ mm)']],
    ['the result\'s window', T('focus_peak_below_window', {}, WIN), ['بازه (۶٫۵۰ mm)']],
    ['a detail window that is not a list falls through to the result\'s', T('focus_peak_below_window', { window_abs_mm: 'x' }, WIN), ['بازه (۶٫۵۰ mm)']],
    ['a detail window with a non-number does not fall through', T('focus_peak_below_window', { window_abs_mm: [4, 'x'] }, WIN), ['بازه (نامعلوم)']],
    ['nothing', T('focus_peak_below_window', {}, {}), ['بازه (نامعلوم)']],
  ]);
  // focus_low_prominence: the ratio and the number of noises, from the series; the detail only when the series cannot give them
  const LP = (extra) => Object.assign({ scores: [1e-4, 1.1e-4, 1.05e-4], sigmas: [1e-6, 1.2e-6, 0.5e-6] }, extra || {});
  cases('focus_low_prominence', [
    ['series wins; the noise is the larger of the first depth\'s and the best depth\'s (1.2: 8.3 noises)', T('focus_low_prominence', { ratio: 9.9, sigma_units: 9.9 }, LP()),
      ['بهترین امتیاز ۱٫۱۰ است در برابر ۱٫۰۰ در اولین عمق، یعنی ۱٫۱۰ برابر (دست‌کم ۱٫۱۵ لازم است) ← همین رد کرد و ۸٫۳ برابر نویز (دست‌کم ۸ لازم است).'], ['۸ لازم است) ← همین']],
    ['only the noise limit refused it (1.50 times where 1.15 are needed, 5.0 noises where 8): the mark is on the noise and the fix is about the noise', T('focus_low_prominence', {}, { scores: [1e-4, 1.5e-4, 1.2e-4], sigmas: [1e-5, 1e-5, 1e-5] }),
      ['۱٫۵۰ برابر (دست‌کم ۱٫۱۵ لازم است) و ۵٫۰ برابر نویز (دست‌کم ۸ لازم است) ← همین رد کرد', 'منحنی پرنویز است'], ['۱۵ لازم است) ← همین', 'منحنی تقریباً تخت است']],
    ['both limits refused it (1.05 times, 0.5 noises): both marked, and the fix says flat and noisy', T('focus_low_prominence', {}, { scores: [1e-4, 1.05e-4, 1e-4], sigmas: [1e-5, 1e-5, 1e-5] }),
      ['۱٫۰۵ برابر (دست‌کم ۱٫۱۵ لازم است) ← همین رد کرد و ۰٫۵ برابر نویز (دست‌کم ۸ لازم است) ← همین رد کرد', 'هم تخت است و هم پرنویز']],
    ['neither limit refused it (2.00 times, 100 noises): no mark, and the text says the three points around the best depth built no peak', T('focus_low_prominence', {}, { scores: [1e-4, 2e-4, 1.5e-4], sigmas: [1e-6, 1e-6, 1e-6] }),
      ['هیچ‌کدام از این دو حد رد نکرد'], ['← همین رد کرد']],
    ['the first depth\'s noise is the larger (2 against 1.2: 5.0 noises)', T('focus_low_prominence', {}, LP({ sigmas: [2e-6, 1.2e-6, 0.5e-6] })), ['۱٫۱۰ برابر', '۵٫۰ برابر نویز']],
    ['no sigmas: the noises are the detail\'s, the ratio is still the series\'', T('focus_low_prominence', { ratio: 9.9, sigma_units: 7.7 }, { scores: [1e-4, 1.1e-4] }), ['۱٫۱۰ برابر', '۷٫۷ برابر نویز']],
    ['only the best depth has a sigma (the first is missing)', T('focus_low_prominence', {}, { scores: [1e-4, 1.1e-4], sigmas: [null, 1.2e-6] }), ['۸٫۳ برابر نویز']],
    ['only the first depth has a sigma (the best one is beyond the list)', T('focus_low_prominence', {}, { scores: [1e-4, 1.1e-4], sigmas: [2e-6] }), ['۵٫۰ برابر نویز']],
    ['sigmas of 0: the detail\'s noises', T('focus_low_prominence', { sigma_units: 6.6 }, { scores: [1e-4, 1.1e-4], sigmas: [0, 0] }), ['۶٫۶ برابر نویز']],
    ['a first score of 0: no ratio from the series (the detail\'s), the noises still from it', T('focus_low_prominence', { ratio: 3.3 }, { scores: [0, 1e-4], sigmas: [1e-6, 1e-6] }),
      ['در برابر ۰٫۰۰۰۰۰۰ در اولین عمق، یعنی ۳٫۳۰ برابر', '۱۰۰٫۰ برابر نویز']],
    ['no scores: both from the detail', T('focus_low_prominence', { ratio: 1.1, sigma_units: 8.33 }, {}), ['بهترین امتیاز نامعلوم است در برابر نامعلوم در اولین عمق، یعنی ۱٫۱۰ برابر', '۸٫۳ برابر نویز']],
    ['no scores and no detail: «نامعلوم» for both', T('focus_low_prominence', {}, {}), ['یعنی نامعلوم برابر (دست‌کم ۱٫۱۵ لازم است) و نامعلوم برابر نویز']],
  ]);
  // focus_saturated and focus_exposure_unstable: the detail's own figure first, then the series'
  const SAT = { scores: [1e-4, 3e-4, 2e-4], sats: [0.1, 0.97, 0.3] };
  cases('focus_saturated', [
    ['sat wins', T('focus_saturated', { sat: 0.5, sat_frac: 0.6 }, SAT), ['۵۰٫۰٪ از پیکسل‌های وسط تصویر سفید کامل بودند (حد ۹۹٫۵٪)']],
    ['sat_frac when there is no sat', T('focus_saturated', { sat_frac: 0.6 }, SAT), ['۶۰٫۰٪ از']],
    ['a sat of 0 is a number, not a missing one', T('focus_saturated', { sat: 0 }, SAT), ['۰٫۰٪ از']],
    ['the best depth\'s saturation from the series', T('focus_saturated', {}, SAT), ['۹۷٫۰٪ از']],
    ['nothing', T('focus_saturated', {}, {}), ['نامعلوم٪ از']],
  ]);
  cases('focus_exposure_unstable', [
    ['the trend: the detail\'s drift wins over the result\'s mean_drift_rel', T('focus_exposure_unstable', { drift: 0.5, mean_drift_rel: 0.4 }, { mean_drift_rel: 0.3 }), ['۵۰٫۰٪ از میانگین از اولین عمق تا آخرین (حد ۱۵٪)', 'روندی یک‌طرفه'], ['بی‌قاعده']],
    ['mean_drift_rel when there is no drift', T('focus_exposure_unstable', { mean_drift_rel: 0.4 }, { mean_drift_rel: 0.3 }), ['۴۰٫۰٪ از میانگین از اولین عمق تا آخرین']],
    ['a drift of 0 is a number', T('focus_exposure_unstable', { drift: 0 }, { mean_drift_rel: 0.3 }), ['۰٫۰٪ از میانگین از اولین عمق تا آخرین']],
    ['the result\'s own trend', T('focus_exposure_unstable', {}, { mean_drift_rel: 0.3 }), ['۳۰٫۰٪ از میانگین از اولین عمق تا آخرین']],
    ['the means are not turned into a figure by the page (they are the service\'s to fit): «نامعلوم»', T('focus_exposure_unstable', {}, { means: [100, 140, 120] }), ['نامعلوم٪ از میانگین از اولین عمق تا آخرین']],
    ['nothing', T('focus_exposure_unstable', {}, {}), ['نامعلوم٪ از میانگین از اولین عمق تا آخرین']],
    ['which: jitter - the scatter round the trend (the detail), its own limit 50 %, and the fix is the lamp\'s flicker and the exposure', T('focus_exposure_unstable', { which: 'jitter', jitter: 0.62, drift: 0.01 }, { mean_jitter_rel: 0.3 }),
      ['بی‌قاعده بالا و پایین پرید', '۶۲٫۰٪ از میانگین پراکندگی ماند (حد ۵۰٪)', 'چشمک‌زدن'], ['روندی یک‌طرفه']],
    ['which: jitter, the figure from the result\'s mean_jitter_rel when the detail has none', T('focus_exposure_unstable', { which: 'jitter' }, { mean_jitter_rel: 0.7 }), ['۷۰٫۰٪ از میانگین پراکندگی ماند']],
    ['no which: the trend over its limit is the cause when it is over 15 %', T('focus_exposure_unstable', { drift: 0.2, jitter: 0.9 }, {}), ['روندی یک‌طرفه', '۲۰٫۰٪'], ['بی‌قاعده']],
    ['no which: the jitter over its limit is the cause when the trend is inside', T('focus_exposure_unstable', { drift: 0.02, jitter: 0.9 }, {}), ['بی‌قاعده بالا و پایین پرید', '۹۰٫۰٪'], ['روندی یک‌طرفه']],
  ]);
  // focus_verify_failed: the detail first, then the result's verify
  const VF = { verify: { depth_mm: 5.24, score: 2.5e-4, need: 3.6e-4 } };
  cases('focus_verify_failed', [
    ['the detail wins (depth, got, need)', T('focus_verify_failed', { depth_mm: 5.3, got: 2e-4, need: 3.5e-4 }, VF), ['(۵٫۳۰ mm) امتیاز ۲٫۰۰ بود', '(دست‌کم ۳٫۵۰)']],
    ['score when there is no got; got before score', T('focus_verify_failed', { score: 2e-4 }, VF), ['امتیاز ۲٫۰۰ بود']],
    ['got before score', T('focus_verify_failed', { got: 2e-4, score: 9e-4 }, VF), ['امتیاز ۲٫۰۰ بود']],
    ['the result\'s verify when the detail has nothing', T('focus_verify_failed', {}, VF), ['(۵٫۲۴ mm) امتیاز ۲٫۵۰ بود', '(دست‌کم ۳٫۶۰)']],
    ['nothing', T('focus_verify_failed', {}, {}), ['(نامعلوم) امتیاز نامعلوم بود', '(دست‌کم نامعلوم)']],
  ]);
  // focus_move_budget: steps to mm by the Z scale; no scale or no step is «نامعلوم»
  const MBT = (d, o) => T('focus_move_budget', d, {}, o);
  cases('focus_move_budget', [
    ['a scale of 100/mm', MBT({ why: 'scan', z_steps: 500, sent: 450, top: 400, bottom: 650 }), ['عمق بعدی (۵٫۰۰ mm)', '(۴٫۵۰ mm)', '۴٫۰۰ mm تا ۶٫۵۰ mm']],
    ['a scale of 1/mm is a scale', MBT({ why: 'scan', z_steps: 5, sent: 4, top: 4, bottom: 6 }, { ppm: 1 }), ['عمق بعدی (۵٫۰۰ mm)', '(۴٫۰۰ mm)', '۴٫۰۰ mm تا ۶٫۰۰ mm']],
    ['no scale: every depth unknown', MBT({ why: 'scan', z_steps: 500, sent: 450, top: 400, bottom: 650 }, { ppm: 0 }), ['عمق بعدی (نامعلوم)', '(نامعلوم) یا داخل بازه‌ی نامعلوم تا نامعلوم']],
    ['a scale but no step: unknown, not 0.00 mm', MBT({ why: 'restore' }), ['بازگرداندن نازل (نامعلوم)'], ['۰٫۰۰']],
    ['the budget (default): moves and maximum', MBT({ why: 'moves', moves: 14, max: 13 }), ['۱۴ از حداکثر ۱۳']],
    ['an unknown why is the budget', MBT({ why: 'other', moves: 14, max: 13 }), ['۱۴ از حداکثر ۱۳']],
  ]);
  // the plan rules with one of two figures missing, and the Z grid
  const BP = (why, d) => plain(h.page(`VISION_FA.bad_plan(${JSON.stringify(Object.assign({ k: 3, why }, d))}, undefined)`));
  cases('focus_envelope and focus_z_grid', [
    ['envelope: both figures', BP('focus_envelope', { what: 'step', got: 0.5, want: 0.25 }), ['(۰٫۵۰۰ به‌جای ۰٫۲۵۰)']],
    ['envelope: only what the service gave', BP('focus_envelope', { what: 'step', got: 0.5 }), ['(۰٫۵۰۰ به‌جای نامعلوم)']],
    ['envelope: only what the page wanted', BP('focus_envelope', { what: 'step', want: 0.25 }), ['(نامعلوم به‌جای ۰٫۲۵۰)']],
    ['envelope: neither: no brackets of figures', BP('focus_envelope', { what: 'step' }), ['گام جواب سرویس دوربین با گام این صفحه نمی‌خواند'], ['به‌جای']],
    ['envelope: a what the page does not know', BP('focus_envelope', { what: 'zzz' }), ['حدود فوکوس قابل بررسی نیست']],
    ['z grid: a scale of 100', BP('focus_z_grid', { mm: 4.003, ppm: 100 }), ['(هر ۰٫۰۱۰۰ mm)']],
    ['z grid: a scale of 1 is a scale', BP('focus_z_grid', { mm: 4.5, ppm: 1 }), ['(هر ۱٫۰۰۰۰ mm)']],
    ['z grid: a negative scale is unknown', BP('focus_z_grid', { mm: 4.5, ppm: -5 }), ['(هر نامعلوم mm)']],
    ['z grid: a scale of 0 is unknown', BP('focus_z_grid', { mm: 4.5, ppm: 0 }), ['(هر نامعلوم mm)']],
    ['z grid: no scale is unknown', BP('focus_z_grid', { mm: 4.5 }), ['(هر نامعلوم mm)']],
  ]);
  // ---- round 2: more of where a figure comes from ----
  cases('focus_window_too_short: the hand-set depth is the detail\'s (z_ref_mm, else z_mm) when it has one, else the run\'s (6.00)', [
    ['z_ref_mm wins over z_mm and the run', T('focus_window_too_short', { z_ref_mm: 5.5, z_mm: 5.4, room_mm: 0.15, need_mm: 0.5 }, {}), ['(۵٫۵۰ mm) فقط ۰٫۱۵ mm جا']],
    ['z_mm when there is no z_ref_mm', T('focus_window_too_short', { z_mm: 5.4, room_mm: 0.15 }, {}), ['(۵٫۴۰ mm) فقط ۰٫۱۵ mm جا']],
    ['a z_ref_mm of 0 is a number', T('focus_window_too_short', { z_ref_mm: 0 }, {}), ['(۰٫۰۰ mm) فقط']],
    ['the run\'s own belief when the detail has none', T('focus_window_too_short', {}, {}), ['(۶٫۰۰ mm) فقط']],
  ]);
  cases('focus_window_too_short: the nozzle named is the detail\'s (nozzle, else n) and only then the run\'s (1)', [
    ['nozzle wins over n', T('focus_window_too_short', { nozzle: 4, n: 3 }, {}), ['برای نازل ۴ تنظیم کرده‌اید', 'نازل ۴ را با دکمه‌های Z']],
    ['n when there is no nozzle', T('focus_window_too_short', { n: 3 }, {}), ['برای نازل ۳ تنظیم کرده‌اید']],
    ['the run\'s nozzle when the detail names none', T('focus_window_too_short', {}, {}), ['برای نازل ۱ تنظیم کرده‌اید']],
  ]);
  const DK = d => plain(h.page(`VISION_FA.focus_dark(${JSON.stringify(d)})`));
  cases('focus_dark: the least brightness is the detail\'s when it has one (a 0 included), else the limit, 8', [
    ['a minimum of 12', DK({ cam: 'bottom', mean: 3.1, min: 12 }), ['میانگین روشنایی وسط تصویر ۳٫۱ از ۲۵۵ است و دست‌کم ۱۲ لازم است']],
    ['a minimum of 0 is a number', DK({ cam: 'bottom', mean: 3.1, min: 0 }), ['دست‌کم ۰ لازم است']],
    ['no minimum: the limit', DK({ cam: 'bottom', mean: 3.1 }), ['دست‌کم ۸ لازم است']],
  ]);
  cases('not_settled for the focus: the spread and the tolerance of the depth are percentages with one decimal', [
    ['spread 21.37 %, tolerance 3.73 %', plain(h.page(`VISION_FA.not_settled({ what: 'focus', t: 1.5, spread: 0.2137, tol: 0.0373 })`)), ['بعد از ۱٫۵ ثانیه امتیاز فریم‌ها ۲۱٫۴٪ از میانگین فرق داشت و حد این عمق ۳٫۷٪ است']],
    ['neither figure', plain(h.page(`VISION_FA.not_settled({ what: 'focus' })`)), ['امتیاز فریم‌ها نامعلوم از میانگین فرق داشت و حد این عمق نامعلوم است']],
  ]);
  cases('focus_move_budget: a step that is null is unknown, never 0.00 mm', [
    ['a null step with a scale', MBT({ why: 'restore', z_steps: null }), ['بازگرداندن نازل (نامعلوم)'], ['۰٫۰۰']],
    ['a null sent depth', MBT({ why: 'scan', z_steps: 500, sent: null, top: 400, bottom: 650 }), ['عمق بعدی (۵٫۰۰ mm)', 'آخرین عمق فرستاده‌شده (نامعلوم)', 'بازه‌ی ۴٫۰۰ mm تا ۶٫۵۰ mm'], ['۰٫۰۰']],
  ]);
}
// ---------------- a hostile camera service or machine: every figure of every focus text, and every field of a live answer and a result ----------------
{
  const h = harness();
  const KEYS = ['range', 'max_score', 'sigma', 'sigma_units', 'need_ratio', 'need_sigma', 'need_k', 'top_mm', 'bottom_mm', 'depth_mm', 'room_mm', 'room', 'need_mm', 'needed_mm', 'min_mm', 'z_ref_mm', 'z_mm',
    'left_at_mm', 'best_mm', 'direction', 'ratio', 'drift', 'mean_drift_rel', 'got', 'need', 'score', 'sat', 'sat_frac', 'moves', 'max', 'mean', 'min', 'cam', 'nozzle', 'n', 'why', 'mm', 'z_steps', 'sent', 'top',
    'bottom', 'asked', 'op', 'what', 'error', 'depth_k', 'depth_max', 'k', 't', 'spread', 'tol', 'room_steps'];
  const VALUES = ['"<img src=x onerror=alert(1)>"', 'null', 'true', '({})', '([])', 'Infinity', '-Infinity', 'NaN', '"NaN"', '-0', '1e308', '"\\u202e"'];
  const reasons = ['focus_window_too_short', 'focus_dark', 'focus_no_signal', 'focus_flat', 'focus_peak_above_window', 'focus_peak_below_window', 'focus_low_prominence', 'focus_saturated',
    'focus_exposure_unstable', 'focus_verify_failed', 'focus_move_budget', 'ref_focus_not_set', 'nozzle_unhomed', 'not_settled', 'z_scale_unknown', 'camera_stale', 'pose_mismatch'];
  const evilArr = '["<img src=x onerror=alert(1)>", "<img src=x onerror=alert(1)>", NaN]';
  const fxExpr = `Object.assign(vcalFocusInit({ nozzle: 1 }), { nozzle: "<img src=x onerror=alert(1)>", z: "<img src=x onerror=alert(1)>", zRef: NaN, z0: Infinity, ppm: "<img>", moves: "<img>", restored: "<img>", sending: "<img>",
    result: { scores: ${evilArr}, sigmas: ${evilArr}, means: ${evilArr}, sats: ${evilArr}, window_abs_mm: ${evilArr}, mean_drift_rel: "<img>", verify: { score: "<img>", need: "<img>", depth_mm: "<img>" } } })`;
  const bad = [];
  for (const r of reasons) {
    for (const v of VALUES) {
      for (const withFx of [false, true]) {
        const t = h.page(`visionFa({ reason: "${r}", detail: Object.assign(Object.fromEntries(${JSON.stringify(KEYS)}.map(k => [k, ${v}])), { window_abs_mm: ${evilArr} }) }, undefined, ${withFx ? fxExpr : 'undefined'})`);
        if (typeof t !== 'string' || t.includes('<img') || t.includes('‮') || /undefined|NaN|\[object|Infinity/.test(plain(t).replace(/NaN(?=")/g, ''))) bad.push(`${r}/${v}/${withFx}: ${String(t).slice(0, 80)}`);
      }
    }
  }
  report(`all ${reasons.length} focus-related texts with every figure set to ${VALUES.length} hostile or absurd values, with and without a run: always a string, never markup, never undefined/NaN/Infinity/object`, bad.length === 0, bad.slice(0, 3).join(' || '));
  const lv = ['stage', 'nozzle', 'z_mm', 'score', 'sigma', 'mean', 'sat', 'depth_k', 'depth_max', 'best_mm', 'falls', 'failed', 'rel_mm', 'spread', 'tol'];
  const badLive = [];
  for (const v of VALUES) {
    const t = h.page(`vcalFocusLiveFa(Object.fromEntries(${JSON.stringify(lv)}.map(k => [k, ${v}])))`);
    const t2 = h.page(`vcalLiveFa("focus", Object.fromEntries(${JSON.stringify(lv)}.map(k => [k, ${v}])))`);
    for (const s of [t, t2]) if (typeof s !== 'string' || s.includes('<img') || /undefined|NaN|\[object|Infinity/.test(plain(s))) badLive.push(`${v}: ${String(s).slice(0, 80)}`);
  }
  report('the live line with every field hostile or absurd: a string, no markup, no undefined/NaN', badLive.length === 0, badLive.slice(0, 3).join(' || '));
  // a whole run in which the camera service sends hostile figures in a live answer and in the result
  const EV = '<img src=x onerror=alert(1)>';
  const rig = focusRig({ finishMut: f => {
    const r = f.result;
    Object.assign(r, { peak_mm: EV, best_mm: EV, deepest_mm: EV, moves: EV, left_at_mm: EV, mean_drift_rel: EV, depths_mm: [EV, 4.25, NaN], scores: [EV, 1e-4, 2e-4], sigmas: [EV], means: [EV], sats: [EV],
      window_abs_mm: [EV, EV], verify: { depth_mm: EV, score: EV, need: EV, ok: EV } });
    return f;
  } });
  const orig = rig.h.cfg.sample;
  rig.h.cfg.sample = (i, body) => { const a = orig(i, body); if (a && a.live && a.live.depth_k === 2) Object.assign(a.live, { score: EV, sigma: EV, mean: EV, sat: EV, best_mm: EV, depth_k: EV, depth_max: EV, falls: EV, spread: EV, tol: EV, stage: EV }); return a; };
  const r = await rig.h.run('vcalFocus()');
  const raw = rig.h.out(FOUT) + rig.h.out(FSTATS) + rig.h.out(FCURVE) + rig.h.out(FTIP);
  report('a run in which the live answer and the result carry hostile figures: it ends without a page error, nothing is markup, nothing reads undefined/NaN',
    rig.h.errors.length === 0 && !raw.includes('<img') && !/undefined|NaN|\[object/.test(plain(raw)) && typeof r === 'boolean', `${r} ${rig.h.errors.map(e => e.message).join('|')} :: ${plain(raw).slice(0, 200)}`);
}

// ---------------- the card: block 2-a's markup, and where the page draws it ----------------
{
  const start = html.indexOf('<div class="sub" id="vcalFocusBlock">');
  const b2 = html.indexOf('<div class="sub" id="vcalB2">', start);
  const card0 = html.indexOf('<div class="card" id="vcalCard">');
  const sub = start >= 0 && b2 > start ? html.slice(start, b2) : '';
  const ids = [...sub.matchAll(/\sid="([^"]+)"/g)].map(m => m[1]);
  const fnNames = new Set([...block.matchAll(/^(?:async )?function (\w+)\(/gm)].map(m => m[1]));
  report('no element id of block 2-a is also the name of a function (an id is a window global, and vcalFocus() is one: the sub is #vcalFocusBlock)', ids.length >= 6 && ids.every(i => !fnNames.has(i)) && sub.includes('id="vcalFocusBlock"'), ids.join(','));
  report('block 2-a is a .sub of #vcalCard, right before block 2 (#vcalB2), titled «۲-الف»', sub.length > 0 && start > card0 && sub.includes('<span class="sub-title">۲-الف) فوکوس خودکار نوک نازل</span>'));
  const buttons = [...sub.matchAll(/<button\b([^>]*)>/g)].map(m => m[1]);
  report('it has exactly one button: a primary motion button (data-motion, data-vcal-run) whose handler is vcalFocus(), inside a .toolbar; vcalFocus is what calls vcalRun',
    buttons.length === 1 && /\sdata-motion\b/.test(' ' + buttons[0]) && /data-vcal-run/.test(buttons[0]) && /class="btn btn-primary"/.test(buttons[0]) && /onclick="vcalFocus\(\)"/.test(buttons[0])
    && /<div class="toolbar">\s*<button data-motion[^>]*onclick="vcalFocus\(\)"/.test(sub) && /await vcalRun\('focus', p\.params, VCAL_UI\.focus\)/.test(block));
  const note = (/<div class="warn-note">([\s\S]*?)<\/div>/.exec(sub) || ['', ''])[1];
  const words = ['E-Stop تک‌کاناله', 'EDM', 'قفل در محافظ', 'Y1/Y2', 'حد حرکت', 'تأیید نمی‌کنند', 'فرمان توقفی'];
  report('its .warn-note states every residual, says the nozzle goes back to the operator\'s depth on a failure and stays where the last command left it on a stop, and that the limits are decisions',
    words.every(w => note.includes(w)) && note.includes('به عمق خودتان برمی‌گردد') && note.includes('همان‌جایی می‌ماند که آخرین فرمان فرستاده‌شده گذاشت') && note.includes('تصمیم‌اند، نه اندازه‌گیری') && note.includes('سطح ۱'),
    words.filter(w => !note.includes(w)).join('/'));
  const constNote = ['۲ mm بالاتر', '۰٫۲۵ mm زیر خانه', 'گام‌به‌گام ۰٫۲۵ mm', '۰٫۵ mm پایین‌تر', 'بیش از ۱ mm'];
  report('... and its numbers are the constants\' (2 mm up, one step 0.25, 0.5 mm down, 1 mm at the most)', constNote.every(w => note.includes(w)), constNote.filter(w => !note.includes(w)).join('/'));
  const fields = [...sub.matchAll(/<label class="field">([\s\S]*?)<\/label>/g)].map(m => m[1]);
  report('the one field (the nozzle) is a .field in a .row with its one-line note, and is a select the page fills', fields.length === 1 && fields[0].includes('class="note"') && /<div class="row">\s*<label class="field">/.test(sub) && fields[0].includes('<select id="vcalFocusNoz" class="fi"'));
  report('the four outputs are there: tiles, curve, the report (pre-line) and the tip check\'s own line (not block 2\'s)',
    ['id="vcalFocusStats"', 'id="vcalFocusCurve"', 'id="vcalFocusOut" style="white-space:pre-line"', 'id="vcalFocusTipOut" style="white-space:pre-line"', 'id="vcalFocusEnv"'].every(s => sub.includes(s)) && !sub.includes('vcalB2Out'));
  report('block 2-a uses tokens and the page\'s classes only: no raw colour, no inline colour, no <font>, no onclick but the one', !/#[0-9a-fA-F]{3,8}\b/.test(sub.replace(/&#\d+;/g, '')) && !/color\s*:/.test(sub) && !/<font\b/.test(sub) && (sub.match(/onclick=/g) || []).length === 1);
  const h = harness({ status: Object.assign(FOCUS_STATUS(), { z_unhomed: [2], z_homed: true, nozzle_count: 4 }) });
  h.page('vcalFocusRender()');
  const sel = h.out('vcalFocusNoz');
  report('vcalFocusRender: one option per fitted nozzle (4), nozzle 2 marked as not homed (only it), the button\'s window text is the constants\'',
    (sel.match(/<option value="\d+">/g) || []).length === 4 && (sel.match(/ریست هد بالا رفتنش را ندید/g) || []).length === 1 && /<option value="2">۲ \(ریست هد/.test(sel)
      && h.els.get('vcalFocusEnv').textContent === 'تا ۲ mm بالاتر و ۰٫۵ mm پایین‌تر از عمق شما', sel);
  report('the calibration tab redraws block 2-a\'s list when it opens, and boot draws it too', /if \(name === 'calib'\) \{[^\n]*vcalFocusRender\(\);/.test(code) && /async function vcalBoot\(\) \{[\s\S]{0,200}vcalFocusRender\(\);/.test(block));
  const lead = /^async function vcalFocus\(\) \{([\s\S]*?)^\}/m.exec(block);
  report('vcalFocus: the form is read before anything is sent, an input that is not valid is refused, and the tip check follows only a true result (never a failed or stopped run)',
    lead && /const p = vcalFocusParams\(\);\s*\n\s*if \(p\.bad\)/.test(lead[1]) && /if \(ok === true\) await vcalTipCheck\(VCAL_UI\.focus_tip/.test(lead[1]));
}

// ---------------- three more rules of the focus: the restore flag, a plan with no Z of the nozzle, the bounds of the window the page accepts ----------------
{
  // A failed scan whose restore the service left out (a faulty service). The last depth scanned, 6.00, IS the depth the operator set, but a measure
  // followed that Z, so it is a scan depth and not the restore (vcalFocusIsRestore): the text must not claim the nozzle was sent back, it must warn.
  const rig = focusRig({ sess: { stopFail: 'focus_flat', failAt: 8, score: () => 1e-4, failExtra: { range: 0, max_score: 1e-4, sigma: 1.2e-6, need_k: 10, need: 1.2e-5 },
    mutateTail: (t, k) => (k === 'restore' ? [] : t) } });
  const r = await rig.h.run('vcalFocus()');
  const t = ftext(rig.h);
  const zs = rig.h.ofKind('api').map(c => /^\/api\/head\/z-to\?nozzle=1&mm=(.+)$/.exec(c.path)).filter(Boolean).map(m => +m[1]);
  report('a failed scan whose service sent NO restore, the last depth scanned equal to the hand-set one (6.00): the page does not say it sent the nozzle back; it warns that the command was not sent',
    r === false && zs.length === 9 && zs[8] === 6 && t.includes('فرمان برگرداندن نازل به عمق شما فرستاده نشد') && !t.includes('برگردانده شد') && t.includes(fwhere(6.0)) && noJunk(t) && rig.h.errors.length === 0,
    `${r} ${zs.join(' ')} :: ${t.slice(0, 300)}`);
  report('... and the last Z really is the depth the operator set (so the flag follows the plan, not the number), and the report still names the check that blocked', zs[8] === 6 && t.includes('رفع:') && t.includes('تقریباً ثابت'), t.slice(0, 120));
}
{
  // A plan in which the focused nozzle never moves: only the lamp, the lamp and the raises, or nothing at all. Each ends in the first-move rule,
  // naming the step it ended at.
  for (const [name, mut, k] of [
    ['a plan that is only the lamp', ops => ops.filter(o => o.op === 'light'), 'مرحله‌ی ۱'],
    ['a plan that is the lamp, the raises and their wait but never moves the focused nozzle', ops => ops.slice(0, 4), 'مرحله‌ی ۴'],
  ]) await focusRefused(`${name}`, { sess: { mutatePlan: mut } }, ['اولین حرکت نازل فوکوس', 'نامعلوم', k]);
}
{
  // A plan that is malformed rather than one that breaks a rule of the focus (the shared checks of vcalValidatePlan and of the runner): in a focus
  // run the text has Persian words of its own and no id in brackets; the older kinds keep their id (pinned by the older tests, and again here).
  const h = harness({ status: FOCUS_STATUS() });
  const st = clone(h.status);
  const lamp = { op: 'light', cam: 'lower', state: 1, i: 0 };
  const fx = 'Object.assign(vcalFocusInit({ nozzle: 1 }), { z: 6, zRef: 6, z0: 6, ppm: 100, moves: 0 })';
  const GEN = [
    ['no_steps', [], 'برنامه هیچ مرحله‌ای ندارد', null],
    ['unknown_op', [lamp, { op: 'beep', i: 1 }], 'فرمانی دارد که این صفحه نمی‌شناسد', 2],
    ['numbering', [lamp, { op: 'wait', ms: 100, i: 7 }], 'شماره‌ی مرحله‌ها پشت‌سرهم نیست', 2],
    ['not_an_op', [lamp, null], 'این مرحله فرمان نیست', 2],
    ['moveto_fields', [lamp, { op: 'moveto', x: 'a', y: 1, i: 1 }], 'عدد فرمان حرکت گانتری درست نیست', 2],
    ['z_fields', [lamp, { op: 'z', nozzle: 13, mm: 1, i: 1 }], 'فرمان Z نازل یا عمق درستی ندارد', 2],
    ['r_fields', [lamp, { op: 'r', nozzle: 1, steps: 1.5, i: 1 }], 'فرمان R نازل یا گام درستی ندارد', 2],
    ['wait_fields', [lamp, { op: 'wait', ms: -1, i: 1 }], 'زمان صبر درست نیست', 2],
    ['light_fields', [lamp, { op: 'light', cam: 'side', state: 1, i: 1 }], 'فرمان چراغ دوربین یا حالت درستی ندارد', 2],
    ['ask_fields', [lamp, { op: 'ask', detail: 5, i: 1 }], 'پرسش آن درست نیست', 2],
    ['measure_fields', [lamp, { op: 'measure', cam: 'left', what: 'focus', i: 1 }], 'اندازه‌گیری آن دوربین یا نوع درستی ندارد', 2],
  ];
  const bad = [];
  for (const [why, steps, words, k] of GEN) {
    const r = h.page(`(() => { const st = ${JSON.stringify(st)}; const f = vcalFocusInit({ nozzle: 1 }); vcalFocusStart(f, st); return vcalValidatePlan(${JSON.stringify(steps)}, 0, st, f); })()`);
    const t = r ? plain(h.page(`visionFa(${JSON.stringify(r)}, undefined, ${fx})`)) : '';
    const old = r ? plain(h.page(`visionFa(${JSON.stringify(r)}, undefined, undefined)`)) : '';
    const lead = k === null ? 'برنامه‌ای که سرویس دوربین فرستاد قابل اجرا نیست' : `مرحله‌ی ${fdig(k, 0)} برنامه‌ای که سرویس دوربین فرستاد قابل اجرا نیست`;
    if (!(r && r.detail.why === why && t.includes(lead) && t.includes(`: ${words}.`) && !/[a-z]+_[a-z_]+/.test(t) && !t.includes('نامعلوم برنامه') && !t.includes('مرحله‌ی نامعلوم') && t.includes('هیچ حرکتی شروع نشد')
      && t.includes('نازل ۱') && noJunk(t) && old.includes(`(${why})`) && !old.includes(words))) bad.push(`${why}: ${t.slice(0, 160)} || ${old.slice(0, 80)}`);
  }
  report('a malformed plan in a focus run (11 shared checks: no steps, unknown op, numbering, not an op, and the fields of a move, z, r, wait, light, ask and measure): Persian that names the check, no id, no «step unknown»; the older kinds still print the id',
    bad.length === 0, bad.join(' | '));
  // the same three from the runner itself: an empty plan, a begin with no session id, a re-plan that is not a list, a start that moved
  for (const [name, mk, words, start] of [
    ['an empty plan from the service', { sess: { mutatePlan: () => [] } }, ['برنامه هیچ مرحله‌ای ندارد'], true],
    ['a begin answer with no session id', { h: { begin: () => Object.assign(focusSession().begin(), { session_id: '' }) } }, ['شناسه‌ی برنامه را نفرستاده'], true],
    ['a re-plan that is not a list', { sess: { sampleHook: (i, op) => ({ ok: true, live: { stage: 'scan', nozzle: 1, z_mm: op.z_mm, score: 1e-4 }, replace_remaining: 'x' }) } }, ['برنامه‌ی تازه‌ای که بعد از اندازه‌گیری فرستاد فهرست نبود', 'هیچ حرکتی از برنامه‌ی تازه انجام نشد'], false],
    ['a start that moved', { sess: { sampleHook: (i, op) => ({ ok: true, live: { stage: 'scan', nozzle: 1, z_mm: op.z_mm, score: 1e-4, start_moved: { to: [1, 2] } } }) } }, ['نقطه‌ی شروع وسط کار عوض شد', 'گانتری را حرکت نمی‌دهد'], false],
  ]) {
    const rig = focusRig(mk);
    const r = await rig.h.run('vcalFocus()');
    const t = ftext(rig.h);
    report(`focus run, ${name}: it ends there with Persian words and no id, and the nozzle is where the last command left it`,
      r === false && words.every(w => t.includes(w)) && !/[a-z]+_[a-z_]+/.test(t) && !t.includes('مرحله‌ی نامعلوم') && t.includes('قابل اجرا نیست') && t.includes('نازل ۱') && noJunk(t) && rig.h.errors.length === 0, t.slice(0, 300));
  }
}
{
  // The window the page accepts, at its edges: up to 2 mm above and 1 mm below the hand-set depth, at least one step either side. The camera
  // service may ask for less, never for more; each bound is tried one hair outside and exactly on it.
  const h = harness({ status: FOCUS_STATUS() });
  const st = clone(h.status);
  const setupRel = rel => {
    const top = Math.max(6 + rel[0], 0.25), bottom = 6 + rel[1];
    const n = 1 + Math.floor((bottom - top) / 0.25 + 1e-6);
    const env = { z_max: [{ nozzle: 1, mm: bottom }], focus: { nozzle: 1, z_ref_mm: 6, window_rel_mm: rel.slice(), window_abs_mm: [top, bottom], step_mm: 0.25, max_depths: n, max_z_moves: n + 2 } };
    return h.page(`(() => { const st = ${JSON.stringify(st)}; const f = vcalFocusInit({ nozzle: 1, window_mm: ${JSON.stringify(rel)} }); vcalFocusStart(f, st);
      const e = vcalFocusSetup(f, ${JSON.stringify(env)}, st); return e ? { what: e.detail.what } : { ok: true, top: f.top, bottom: f.bottom, depths: f.maxDepths }; })()`);
  };
  const accepted = [[-2, 0.5], [-2, 1.0], [-0.25, 0.25], [-1, 0.5], [-0.5, 0.25], [-0.25, 1.0]];
  const refused = [[-2.001, 0.5], [-2.5, 0.5], [-3, 0.5], [-2, 1.001], [-2, 1.25], [-2, 1.5], [-0.2, 0.5], [-0.1, 0.5], [-2, 0.2], [-2, 0.1], [0.5, 1], [-2, -0.5], [-0.25, 0.2]];
  const badA = accepted.filter(w => setupRel(w).ok !== true).map(w => `${w} ${canon(setupRel(w))}`);
  const badR = refused.filter(w => setupRel(w).what !== 'window_rel').map(w => `${w} ${canon(setupRel(w))}`);
  report('the window the page accepts: [-2, 0.5], [-2, 1], [-0.25, 0.25], [-1, 0.5], [-0.5, 0.25] and [-0.25, 1] are taken (the edges included)', badA.length === 0, badA.join(' | '));
  report('... and a window more than 2 mm above, more than 1 mm below, less than a step above or less than a step below the hand-set depth, or one that starts below it, is refused by name (13 windows)',
    badR.length === 0, badR.join(' | '));
  const a = setupRel([-2, 1.0]), b = setupRel([-0.25, 0.25]);
  report('... and the accepted window is the one used: top 4.00 and bottom 7.00 give 13 depths; top 5.75 and bottom 6.25 give 3', a.top === 4 && a.bottom === 7 && a.depths === 13 && b.top === 5.75 && b.bottom === 6.25 && b.depths === 3, canon([a, b]));
}

// ---------------- the edges of the window the page accepts, field by field (each survivor of the first mutation round is a case here) ----------------
{
  const h = harness({ status: FOCUS_STATUS() });
  // o: z1 (the status's steps for nozzle 1), zref (the service's z_ref_mm), rel (asked and answered), cfg (z_cfg), mut(env) (the service's answer, changed), post(f) (read back)
  const trySetup = (o = {}) => {
    const z1 = o.z1 === undefined ? 600 : o.z1, rel = o.rel || [-2, 0.5], zr = z1 / 100;
    const top = Math.max(zr + rel[0], 0.25), bottom = zr + rel[1];
    const n = 1 + Math.floor((bottom - top) / 0.25 + 1e-6);
    const env = { z_max: [{ nozzle: 1, mm: bottom }], focus: { nozzle: 1, z_ref_mm: o.zref === undefined ? zr : o.zref, window_rel_mm: rel.slice(), window_abs_mm: [top, bottom], step_mm: 0.25, max_depths: n, max_z_moves: n + 2 } };
    if (o.mut) o.mut(env);
    const st = clone(h.status);
    st.z_heights.z_1 = z1;
    if (o.cfg) st.z_cfg = o.cfg;
    return h.page(`(() => { const st = ${JSON.stringify(st)}; const f = vcalFocusInit({ nozzle: 1, window_mm: ${JSON.stringify(rel)} }); vcalFocusStart(f, st);
      const e = vcalFocusSetup(f, ${JSON.stringify(env)}, st);
      return e ? { what: e.detail.what, got: e.detail.got, want: e.detail.want } : { ok: true, top: f.top, bottom: f.bottom, depths: f.maxDepths, moves: f.maxMoves, zRef: f.zRef, zMax: f.zMax }; })()`);
  };
  const REF = [
    ['a Z scale of 0 pulses per mm', { cfg: { z_pulses_per_mm: 0 } }, 'z_scale'],
    ['a negative Z scale', { cfg: { z_pulses_per_mm: -100 } }, 'z_scale'],
    ['no Z scale (named as such, not as a depth that does not agree)', { cfg: {} }, 'z_scale'],
    ['a hand-set depth of 0 that the service agrees with (z_ref_mm 0)', { z1: 0, zref: 0, rel: [-2, 0.5] }, 'z_ref'],
    ['a window_rel_mm of three numbers', { mut: e => { e.focus.window_rel_mm = [-2, 0.5, 9]; } }, 'window_rel'],
    ['a window_rel_mm whose bottom is 0.75 where 0.5 was asked', { mut: e => { e.focus.window_rel_mm = [-2, 0.75]; } }, 'window_rel'],
    ['a window_abs_mm of three numbers', { mut: e => { e.focus.window_abs_mm = [4, 6.5, 9]; } }, 'window_abs'],
    ['an absolute top that is text ("4.0")', { mut: e => { e.focus.window_abs_mm = ['4.0', 6.5]; } }, 'window_abs'],
    ['an absolute bottom that is text ("6.5")', { mut: e => { e.focus.window_abs_mm = [4.0, '6.5']; } }, 'window_abs'],
    ['an absolute top of 4.50 (inside what is allowed, but not the page\'s own 4.00)', { mut: e => { e.focus.window_abs_mm = [4.5, 6.5]; } }, 'window_abs'],
    ['an absolute top of 4.05 (more than one Z pulse from the page\'s own)', { mut: e => { e.focus.window_abs_mm = [4.05, 6.5]; } }, 'window_abs'],
    ['an absolute bottom of 6.25 (inside what is allowed, but not the page\'s own 6.50)', { mut: e => { e.focus.window_abs_mm = [4.0, 6.25]; } }, 'window_abs'],
    ['an absolute top 0.005 mm under the 0.25 mm floor (hand-set depth 1.5: the top is held at one step below home)', { z1: 150, mut: e => { e.focus.window_abs_mm = [0.245, 2.0]; } }, 'window_abs'],
    ['an absolute top 0.005 mm above the 2 mm limit (3.995 where 4.0 is the least)', { mut: e => { e.focus.window_abs_mm = [3.995, 6.5]; } }, 'window_abs'],
    ['an absolute bottom 0.005 mm under the 1 mm limit (7.005 where 7.0 is the most)', { rel: [-2, 1.0], mut: e => { e.focus.window_abs_mm = [4, 7.005]; e.z_max = [{ nozzle: 1, mm: 7.0 }]; } }, 'window_abs'],
    ['a window one hair narrower than two steps (0.49 mm)', { rel: [-0.25, 0.25], mut: e => { e.focus.window_abs_mm = [5.755, 6.245]; e.z_max = [{ nozzle: 1, mm: 6.245 }]; } }, 'window_abs'],
    ['a depth budget of 4.5 (not a whole number)', { mut: e => { e.focus.max_depths = 4.5; } }, 'budget'],
    ['a depth budget of 0', { mut: e => { e.focus.max_depths = 0; } }, 'budget'],
    ['a move budget of 0', { mut: e => { e.focus.max_z_moves = 0; } }, 'budget'],
    ['a z_max that is text ("6.5")', { mut: e => { e.z_max = [{ nozzle: 1, mm: '6.5' }]; } }, 'z_max'],
    ['an envelope.focus that is an array', { mut: e => { e.focus = []; } }, 'missing'],
  ];
  const badR = REF.filter(([n, o, what]) => trySetup(o).what !== what).map(([n, o, what]) => `${n}: ${canon(trySetup(o))}`);
  report(`${REF.length} answers of the camera service that differ from the page's own window by one field are each refused, by the name of that field`, badR.length === 0, badR.join(' | '));
  const top1 = trySetup({ z1: 150 });
  report('a hand-set depth of 1.50 mm gives the window 0.25 to 2.00 mm: the top is held at one step below home, never at it', top1.ok === true && top1.top === 0.25 && top1.bottom === 2 && top1.depths === 8, canon(top1));
  const pulse = trySetup({ mut: e => { e.focus.window_abs_mm = [4.01, 6.49]; e.z_max = [{ nozzle: 1, mm: 6.49 }]; } });
  report('a service whose window is one Z pulse off the page\'s (4.01 to 6.49 on a 0.01 mm grid) is taken, and the run then uses the service\'s window, not the page\'s', pulse.ok === true && pulse.top === 4.01 && pulse.bottom === 6.49 && pulse.zMax === 6.49, canon(pulse));
  const near = trySetup({ mut: e => { e.focus.z_ref_mm = 6.00005; } });
  report('a z_ref_mm 0.00005 mm off the status is taken as the status\'s (6.00), and the run keeps the page\'s own belief', near.ok === true && near.zRef === 6, canon(near));
  const strict = trySetup({ mut: e => { e.focus.max_depths = 6; e.focus.max_z_moves = 7; e.z_max = [{ nozzle: 1, mm: 5.0 }]; } });
  report('a stricter service (6 depths, 7 moves, z_max 5.00) is held to: the run takes its budget and its z_max, not the page\'s larger ones', strict.ok === true && strict.depths === 6 && strict.moves === 7 && strict.zMax === 5, canon(strict));
  // ---- round 2: the figures a refusal carries, and the edges the table above leaves open. Every expectation is worked out from the window's
  // arithmetic (a hand-set depth z0, the asked window [a, b], one step 0.25 mm, one Z pulse 0.01 mm), not read from a run. ----
  const REF2 = [
    // [name, options, what, got, want]
    ['another nozzle (2) than the one asked (1)', { mut: e => { e.focus.nozzle = 2; } }, 'nozzle', 2, 1],
    ['a z_ref_mm of 5.5 where the status says 6.0', { zref: 5.5 }, 'z_ref', 5.5, 6],
    ['a window_rel_mm top of -1.5 where -2 was asked', { mut: e => { e.focus.window_rel_mm = [-1.5, 0.5]; } }, 'window_rel', -1.5, -2],
    ['a window_rel_mm bottom of 0.75 where 0.5 was asked (the figure named is the top one, and the tops agree at -2)', { mut: e => { e.focus.window_rel_mm = [-2, 0.75]; } }, 'window_rel', -2, -2],
    ['a window of [-2.5, 0.5] asked and answered (more than the 2 mm above the page allows)', { rel: [-2.5, 0.5] }, 'window_rel', -2.5, -2],
    ['an absolute top of 4.5 where the page computes 4.0', { mut: e => { e.focus.window_abs_mm = [4.5, 6.5]; } }, 'window_abs', 4.5, 4],
    ['an absolute top two pulses (0.02 mm) from the page\'s own 4.0', { mut: e => { e.focus.window_abs_mm = [4.02, 6.5]; } }, 'window_abs', 4.02, 4],
    ['14 Z moves where 13 are the most (11 depths + 2)', { mut: e => { e.focus.max_z_moves = 14; } }, 'budget', 14, 13],
    ['a z_max of 7.0, deeper than the window bottom 6.5', { mut: e => { e.z_max = [{ nozzle: 1, mm: 7.0 }]; } }, 'z_max', 7, 6.5],
    ['a z_max for another nozzle only', { mut: e => { e.z_max = [{ nozzle: 2, mm: 6.5 }]; } }, 'z_max', null, 6.5],
    ['a z_max of 3.9, above the window top 4.0', { mut: e => { e.z_max = [{ nozzle: 1, mm: 3.9 }]; } }, 'z_max', 3.9, 6.5],
    ['a hand-set depth of 0.2 mm: the top is held 0.25 mm under home, which is BELOW the hand-set depth', { z1: 20, rel: [-0.25, 1.0] }, 'window_abs', 0.25, 0.25],
  ];
  const bad2 = REF2.filter(([n, o, what, got, want]) => canon((r => [r.what, r.got, r.want])(trySetup(o))) !== canon([what, got, want])).map(([n, o]) => `${n}: ${canon(trySetup(o))}`);
  report(`${REF2.length} refusals carry the figures of the field they name (what the service gave, what the page computed): the nozzle, the depth, the top of the window, the budget, z_max`, bad2.length === 0, bad2.join(' | '));
  const OK2 = [
    ['a depth budget of 1 (a stricter service)', { mut: e => { e.focus.max_depths = 1; } }, r => r.depths === 1],
    ['a move budget of 1 (a stricter service)', { mut: e => { e.focus.max_z_moves = 1; } }, r => r.moves === 1],
    ['a z_max exactly at the window top (4.0): only the top itself is reachable', { mut: e => { e.z_max = [{ nozzle: 1, mm: 4.0 }]; } }, r => r.zMax === 4],
    ['a hand-set depth of 0.25 mm with the window [-0.25, 0.5]: the top (0.25, one step under home) IS the hand-set depth', { z1: 25, rel: [-0.25, 0.5] }, r => r.top === 0.25 && r.bottom === 0.75 && r.depths === 3],
    ['a z_ref_mm 0.0001 mm off the status (the 0.1 um the plan is rounded to)', { mut: e => { e.focus.z_ref_mm = 6.0001; } }, r => r.zRef === 6],
  ];
  const bad3 = OK2.filter(([n, o, f]) => { const r = trySetup(o); return !(r.ok === true && f(r)); }).map(([n, o]) => `${n}: ${canon(trySetup(o))}`);
  report(`${OK2.length} answers at the edge of what is allowed are taken, and the run uses their figures`, bad3.length === 0, bad3.join(' | '));
}
{
  // the budget counts the focused nozzle's Z only, and a stricter depth budget from the service is what the tiles show
  await focusReplanRefused('a service that declares 2 Z moves is held to it: the raises of the other nozzles do not count, the 3rd Z of nozzle 1 is not sent',
    { maxMoves: 2 }, ['۳ از حداکثر ۲', 'خطای برنامه‌ی سرویس دوربین'], { not: ['هیچ حرکتی شروع نشد'] });
  const rig = focusRig({ sess: { envDepths: 6 } });
  const r = await rig.h.run('vcalFocus()');
  const stats = plain(rig.h.out(FSTATS));
  report('the tiles show the depth budget the service declared (6), not the largest the window could hold (11)', r === true && stats.includes('۸ از حداکثر ۶') && !stats.includes('از حداکثر ۱۱'), stats);
}
{
  // the plan's own rules, one at a time, on the page's real checker (vcalFocusPlanCheck / vcalValidatePlan / vcalCheckEnvelope), with the run in a given state
  const h = harness({ status: FOCUS_STATUS() });
  const st = clone(h.status);
  const lampRaises = [{ op: 'light', cam: 'lower', state: 1 }, fz(2, 0), fz(3, 0), { op: 'wait', ms: 900 }];
  const num = ops => ops.map((o, i) => Object.assign({}, o, { i }));
  const check = (steps, state = '', fn = 'vcalFocusPlanCheck') => h.page(`(() => { const st = ${JSON.stringify(st)}; const f = vcalFocusInit({ nozzle: 1, window_mm: [-2, 0.5] }); vcalFocusStart(f, st);
    vcalFocusSetup(f, ${JSON.stringify(FB.envelope)}, st); ${state}; return ${fn === 'vcalValidatePlan' ? `vcalValidatePlan(${JSON.stringify(num(steps))}, 0, st, f)` : `vcalFocusPlanCheck(${JSON.stringify(num(steps))}, 0, st, f)`}; })()`);
  const why = r => (r ? r.detail.why : null);
  const first = [fz(1, 4.0), { op: 'wait', ms: 500 }, fmeas(1, 'scan', 4.0)];
  report('the fixture\'s own first plan passes the plan checker alone (the base of the cases below)', check(lampRaises.concat(first)) === null, canon(check(lampRaises.concat(first))));
  // more than one scan depth in a tail: each is held to one step from the one before (the last depth is carried along inside the check)
  const more = lampRaises.concat(first, [fz(1, 4.25), { op: 'wait', ms: 325 }, fmeas(1, 'scan', 4.25), fz(1, 4.5), { op: 'wait', ms: 325 }, fmeas(1, 'scan', 4.5)]);
  report('a plan with three scan depths in a row (4.00, 4.25, 4.50) is accepted: each is one step from the one before', check(more) === null, canon(check(more)));
  const skip = lampRaises.concat(first, [fz(1, 4.25), { op: 'wait', ms: 325 }, fmeas(1, 'scan', 4.25), fz(1, 4.75), { op: 'wait', ms: 325 }, fmeas(1, 'scan', 4.75)]);
  report('... and 4.75 after 4.25 is refused (not one step), at the right step', why(check(skip)) === 'focus_scan_step' && check(skip).detail.k === 11, canon(check(skip)));
  const est = (mm) => more.concat([fz(1, mm), { op: 'wait', ms: 325 }, fmeas(1, 'verify', mm)]);
  report('an estimate at the deepest of them (4.50) is accepted, one deeper (4.75) and one above the window (3.75) are not (the latter as outside the window)',
    check(est(4.5)) === null && why(check(est(4.75))) === 'focus_estimate' && why(check(est(3.75))) === 'focus_z_range', `${canon(check(est(4.5)))} ${why(check(est(4.75)))} ${why(check(est(3.75)))}`);
  const estEarly = check(lampRaises.concat([fz(1, 4.0), { op: 'wait', ms: 500 }, fmeas(1, 'verify', 4.0)]));
  report('an estimate before any depth was scanned is refused, as an estimate, at its Z (step 5), with the depth and no deepest', why(estEarly) === 'focus_estimate' && estEarly.detail.k === 5 && estEarly.detail.mm === 4 && estEarly.detail.deepest === null, canon(estEarly));
  report('a measure whose stage is neither scan nor verify is refused at the Z before it (step 5), by the measure rule',
    (r => why(r) === 'focus_measure' && r.detail.k === 5)(check(lampRaises.concat([fz(1, 4.0), { op: 'wait', ms: 500 }, Object.assign(fmeas(1, 'scan', 4.0), { stage: 'tip' })]))));
  for (const [n, frames] of [['2.5 frames', 2.5], ['0 frames', 0], ['11 frames', 11], ['"3" frames', '3']]) {
    const r = check(lampRaises.concat([fz(1, 4.0), { op: 'wait', ms: 500 }, Object.assign(fmeas(1, 'scan', 4.0), { frames })]));
    report(`a measure of ${n}: refused by the measure rule`, why(r) === 'focus_measure' && r.detail.k === 7, canon(r));
  }
  for (const [n, frames] of [['1 frame', 1], ['10 frames', 10]]) {
    report(`a measure of ${n}: accepted`, check(lampRaises.concat([fz(1, 4.0), { op: 'wait', ms: 500 }, Object.assign(fmeas(1, 'scan', 4.0), { frames })])) === null);
  }
  // a measure that comes before its wait is over is refused AT THE MEASURE, however long a wait comes after it
  const early = lampRaises.concat([fz(1, 4.0), { op: 'wait', ms: 400 }, fmeas(1, 'scan', 4.0), { op: 'wait', ms: 5000 }]);
  const ek = check(early);
  report('a measure 100 ms before its wait is over is refused at the measure (step 7) even when a long wait follows it', why(ek) === 'focus_wait' && ek.detail.k === 7 && ek.detail.waited === 400 && ek.detail.owed === 500, canon(ek));
  const early2 = lampRaises.concat([fz(1, 4.0), { op: 'wait', ms: 400 }, { op: 'wait', ms: 100 }, fmeas(1, 'scan', 4.0)]);
  report('... and the same two waits in a row (400, then 100) make the 500 owed: accepted', check(early2) === null, canon(check(early2)));
  // a plan that ends before its last wait is over
  const noWait = lampRaises.concat([fz(1, 4.0)]);
  const nw = check(noWait);
  report('a plan that ends on a Z with no wait after it is refused (the Z is not given time), at its last step', why(nw) === 'focus_wait' || why(nw) === 'focus_restore', canon(nw));
  // the checker's state at the start of a re-plan
  const afterSample = state => `${state}`;
  const nextScan = [fz(1, 4.25), { op: 'wait', ms: 325 }, fmeas(1, 'scan', 4.25)];
  const r1 = check(nextScan, 'f.sending = 4.0');
  report('a Z command of nozzle 1 whose answer is missing (sending) counts as a move that may have happened: the next depth is then a scan step from the top, not a first move',
    why(r1) === 'focus_scan_step', canon(r1));
  const r2 = check([fz(1, 5.0), { op: 'wait', ms: 325 }, fmeas(1, 'verify', 5.0)], 'f.moves = 8; f.z = 5.0; f.lastScan = 5.0; f.deepest = 5.0; f.verified = true');
  report('after an estimate was already measured (verified), another estimate is refused', why(r2) === 'focus_estimate', canon(r2));
  const r3 = check([{ op: 'wait', ms: 100 }, fmeas(1, 'scan', 5.0)], 'f.moves = 9; f.z = 6.0; f.restored = true');
  report('after the restore was already sent, a wait is allowed and a measure is not (after_restore)', why(r3) === 'focus_after_restore', canon(r3));
  report('... and a wait alone is accepted', check([{ op: 'wait', ms: 100 }], 'f.moves = 9; f.z = 6.0; f.restored = true') === null);
  const r4 = check([{ op: 'beep' }]);
  report('an op the checker has no rule for (it cannot come through vcalValidatePlan, but the checker does not assume that) is refused as such', why(r4) === 'focus_op', canon(r4));
  const r5 = check(lampRaises.concat([fz(1, 4.0), { op: 'wait', ms: 500 }, fmeas(1, 'scan', 4.0)]), 'f.moves = 1; f.z = 4.0; f.lastScan = null');
  const r9 = check([fz(1, 6.0)], 'f.moves = 9; f.z = 5.0; f.lastScan = 5.0; f.deepest = 5.0');
  report('a restore alone, with no wait after it, is refused at its step with the wait it is owed (400 ms for 1 mm)', why(r9) === 'focus_wait' && r9.detail.k === 1 && r9.detail.waited === 0 && r9.detail.owed === 400, canon(r9));
  report('a re-plan carries the depth the nozzle is at: a move from 4.00 to 4.25 owes 325 ms and a move from 6.00 to 4.00 owes 500 (the wait before the 2nd depth is judged from where it was)',
    why(check([fz(1, 4.25), { op: 'wait', ms: 325 }, fmeas(1, 'scan', 4.25)], 'f.moves = 1; f.z = 4.0; f.lastScan = 4.0; f.deepest = 4.0')) === null
    && why(check([fz(1, 4.25), { op: 'wait', ms: 300 }, fmeas(1, 'scan', 4.25)], 'f.moves = 1; f.z = 4.0; f.lastScan = 4.0; f.deepest = 4.0')) === 'focus_wait', canon(r5));
  const r6 = check([fz(1, 4.5), { op: 'wait', ms: 325 }, fmeas(1, 'scan', 4.5)], 'f.moves = 2; f.z = 4.25; f.lastScan = 4.25; f.deepest = 4.25');
  report('a re-plan carries the last depth scanned: after 4.25 the next is 4.50', r6 === null && why(check([fz(1, 4.25), { op: 'wait', ms: 325 }, fmeas(1, 'scan', 4.25)], 'f.moves = 2; f.z = 4.25; f.lastScan = 4.25; f.deepest = 4.25')) === 'focus_scan_step', canon(r6));
  const r7 = check([fz(1, 5.0), { op: 'wait', ms: 325 }, fmeas(1, 'verify', 5.0)], 'f.moves = 3; f.z = 4.5; f.lastScan = 4.5; f.deepest = 4.5');
  report('a re-plan carries the deepest depth scanned: an estimate at 5.00 after the deepest was 4.50 is refused', why(r7) === 'focus_estimate', canon(r7));
  const r8 = check([fz(1, 4.5), { op: 'wait', ms: 325 }, fmeas(1, 'verify', 4.5)], 'f.moves = 3; f.z = 4.5; f.lastScan = 4.5; f.deepest = 4.75');
  report('... and one at the deepest or above it is accepted (4.50 when 4.75 was the deepest)', r8 === null, canon(r8));
  report('a run that has sent the restore refuses a Z too', why(check([fz(1, 5.0), { op: 'wait', ms: 325 }], 'f.moves = 9; f.z = 6.0; f.restored = true')) === 'focus_after_restore');
  // the envelope the confirm described: a re-plan Z that the confirm did not list is held to the window and z_max
  const env5 = Object.assign(clone(FB.envelope), { z_max: [{ nozzle: 1, mm: 5.0 }] });
  const envCheck = (cand, e = env5) => h.page(`(() => { const st = ${JSON.stringify(st)}; const f = vcalFocusInit({ nozzle: 1, window_mm: [-2, 0.5] }); vcalFocusStart(f, st);
    const bad = vcalFocusSetup(f, ${JSON.stringify(e)}, st); if (bad) return { setup: bad };
    const env = vcalEnvelope(${JSON.stringify(num(lampRaises.concat(first)))}, [0, 0], ${JSON.stringify(e)}, st, 'focus', f);
    return vcalCheckEnvelope(${JSON.stringify(num(cand))}, 0, env); })()`);
  const ewhy = r => (r ? (r.setup ? 'setup' : r.detail.why) : null);
  report('the confirmed envelope: a Z of nozzle 1 inside the window and not deeper than z_max (4.25, and 5.00) is not an unconfirmed Z',
    ewhy(envCheck([fz(1, 4.25)])) === null && ewhy(envCheck([fz(1, 5.0)])) === null && ewhy(envCheck([fz(1, 4.0)])) === null, canon([envCheck([fz(1, 4.25)]), envCheck([fz(1, 5.0)])]));
  report('... and a Z above the window (3.75), deeper than z_max (5.25, which is inside the window), below the window (6.75) or of another nozzle (2 at 4.50) is an unconfirmed Z',
    [3.75, 5.25, 6.75].every(mm => ewhy(envCheck([fz(1, mm)])) === 'unconfirmed_z') && ewhy(envCheck([fz(2, 4.5)])) === 'unconfirmed_z', [3.75, 5.25, 6.75].map(mm => ewhy(envCheck([fz(1, mm)]))).join());
  report('... and the window\'s z_max, not the larger window bottom, is the limit of what the confirm covers (z_max 6.50 allows 6.25)',
    ewhy(envCheck([fz(1, 6.25)], FB.envelope)) === null && ewhy(envCheck([fz(1, 6.75)], FB.envelope)) === 'unconfirmed_z');
  report('... a lamp the confirm did not list, and an R turn, are refused too', ewhy(envCheck([{ op: 'light', cam: 'upper', state: 1 }])) === 'unconfirmed_light' && ewhy(envCheck([{ op: 'r', nozzle: 1, steps: 100 }])) === 'unconfirmed_r');
  // ---- round 2: the clock, the grid, the carried state and the tolerances, at their edges. Times are ms and depths mm, all worked out from the model:
  // a Z owes 300 + 100 per mm it moves, counted from the moment it was sent; the raises (nozzle 2 from 6.00 mm, nozzle 3 from 4.00 mm) are sent together at T = 0
  // and owe 300 + 600 = 900; the first Z of nozzle 1 (6.00 to 4.00 mm, 2 mm) owes 300 + 200 = 500. One millisecond of slack is allowed. ----
  const timed = (w1, w2) => [{ op: 'light', cam: 'lower', state: 1 }, fz(2, 0), fz(3, 0), { op: 'wait', ms: w1 }, fz(1, 4.0), { op: 'wait', ms: w2 }, fmeas(1, 'scan', 4.0)];
  const det = r => (r ? r.detail : null);
  report('the raises owe 900 ms: a first Z after 899 ms is taken (one millisecond of slack), after 898 it is refused AT that Z (step 5) with the figures 898 of 900',
    check(timed(899, 500)) === null && (d => d && d.why === 'focus_wait' && d.k === 5 && d.waited === 898 && d.owed === 900)(det(check(timed(898, 500)))), canon(check(timed(898, 500))));
  report('the first Z (2 mm) owes 500 ms before its measure: 499 is taken, 498 is refused AT the measure (step 7) with 498 of 500',
    check(timed(900, 499)) === null && (d => d && d.why === 'focus_wait' && d.k === 7 && d.waited === 498 && d.owed === 500)(det(check(timed(900, 498)))), canon(check(timed(900, 498))));
  const nw0 = check(lampRaises.concat([fz(1, 4.0), fmeas(1, 'scan', 4.0)]));
  report('a measure straight after its Z, with no wait between them, is refused as a wait not given (step 6, 0 of 500), not as a Z with no measure',
    (d => d && d.why === 'focus_wait' && d.k === 6 && d.waited === 0 && d.owed === 500)(det(nw0)), canon(nw0));
  // the clock of a raise starts when the raise is SENT: nozzle 2 sent at T = 100 owes until 100 + 300 + 600 = 1000, and 300 ms later (T = 400) the first Z has waited 300 of 900
  const lateRaise = w => check([{ op: 'light', cam: 'lower', state: 1 }, { op: 'wait', ms: 100 }, fz(2, 0), { op: 'wait', ms: w }, fz(1, 4.0), { op: 'wait', ms: 500 }, fmeas(1, 'scan', 4.0)],
    'f.raise = [2]; f.raiseMm = { 2: 6 }');
  report('a raise sent after 100 ms owes until 1000: 899 ms after it the first Z is taken; 300 ms after it is refused with 300 of 900 (counted from the raise, not from the start)',
    lateRaise(899) === null && (d => d && d.why === 'focus_wait' && d.k === 5 && d.waited === 300 && d.owed === 900)(det(lateRaise(300))), canon(lateRaise(300)));
  // the end of the plan: the restore (a Z with no measure after it) from 5.00 to 6.00 owes 300 + 100 = 400
  const RS = 'f.moves = 9; f.z = 5.0; f.lastScan = 5.0; f.deepest = 5.0';
  const rest = w => check([fz(1, 6.0), { op: 'wait', ms: w }], RS);
  report('a plan that ends on the restore (5.00 to 6.00 owes 400 ms) is taken with 399 ms after it and refused with 398, at its LAST step (step 2), with 398 of 400',
    rest(399) === null && (d => d && d.why === 'focus_wait' && d.k === 2 && d.waited === 398 && d.owed === 400)(det(rest(398))), canon(rest(398)));
  // the Z grid: a depth must be a whole number of pulses (0.01 mm) up to the 0.1 um the plan is rounded to, which is 0.005 of a pulse
  const grid = mm => check(lampRaises.concat([fz(1, mm), { op: 'wait', ms: 500 }, fmeas(1, 'scan', 4.0)]));
  const g6 = grid(4.00006);
  report('the Z grid: 4.00004 mm (0.004 of a pulse off) is taken, 4.00006 mm (0.006 of a pulse) is refused at the Z (step 5) as off the grid, with the depth and the scale',
    grid(4.00004) === null && (d => d && d.why === 'focus_z_grid' && d.k === 5 && d.mm === 4.00006 && d.ppm === 100)(det(g6)), canon(g6));
  report('... and the slack is the whole half of the 0.1 um rounding: 4.00005 mm (0.005 of a pulse) is still taken', grid(4.00005) === null, canon(grid(4.00005)));
  // a measure that comes early is refused AT the measure even when nothing after it is short (the end-of-plan check alone would not name it)
  const tailWait = check(timed(900, 498).concat([{ op: 'wait', ms: 5000 }]));
  report('a measure 2 ms short (498 of 500) with 5 s of waiting after it is refused at the measure (step 7), not let through to the end of the plan',
    (d => d && d.why === 'focus_wait' && d.k === 7 && d.waited === 498 && d.owed === 500)(det(tailWait)), canon(tailWait));
  // the measure's own depth is compared with the depth sent, to the 0.1 um (and the float arithmetic of the difference must not tip it over)
  const mz = z => check(lampRaises.concat([fz(1, 4.0), { op: 'wait', ms: 500 }, fmeas(1, 'scan', z)]));
  const mz2 = mz(4.00011);
  report('a measure stamped 0.0001 mm off the depth sent (either way) is the same depth; 0.00011 mm off is refused (step 7) with both depths',
    mz(4.0001) === null && mz(3.9999) === null && (d => d && d.why === 'focus_measure_z' && d.k === 7 && d.got === 4.00011 && d.want === 4)(det(mz2)), canon(mz2));
  // a measure needs a Z of its own right before it
  const m0 = check([fmeas(1, 'scan', 4.0)], 'f.moves = 1; f.z = 4.0');
  const m2 = check(lampRaises.concat(first, [fmeas(1, 'scan', 4.0)]));
  report('a measure with no Z before it in the plan is refused (step 1), and so is a second measure after one Z (step 8): each depth is measured once',
    (d => d && d.why === 'focus_measure' && d.k === 1)(det(m0)) && (d => d && d.why === 'focus_measure' && d.k === 8)(det(m2)), `${canon(m0)} ${canon(m2)}`);
  // an estimate at the top of the window (the only depth scanned was the top) is a legal estimate: the lower bound of the estimate is the top
  const topEst = lampRaises.concat(first, [fz(1, 4.0), { op: 'wait', ms: 300 }, fmeas(1, 'verify', 4.0)]);
  report('an estimate at the top of the window (4.00, after only 4.00 was scanned; no movement, so it owes 300 ms) is accepted', check(topEst) === null, canon(check(topEst)));
  // the deepest depth carried never moves back up when a shallower one is scanned (state a re-plan can be in: deepest 5.00 known, nothing scanned in this plan yet)
  const deep = check([fz(1, 4.0), { op: 'wait', ms: 350 }, fmeas(1, 'scan', 4.0), fz(1, 5.0), { op: 'wait', ms: 400 }, fmeas(1, 'verify', 5.0)],
    'f.moves = 3; f.z = 4.5; f.lastScan = null; f.deepest = 5.0');
  report('the deepest depth is the largest ever scanned: with 5.00 known, scanning 4.00 does not lower it, so an estimate at 5.00 after it is still allowed', deep === null, canon(deep));
  // the budget on its own, with the numbers worked out: a plan of 3 Z for nozzle 1 and 1 for nozzle 2
  const budget = (moves, max, steps, from) => h.page(`(() => { const f = vcalFocusInit({ nozzle: 1 }); f.moves = ${moves}; f.maxMoves = ${max}; return vcalFocusBudget(f, ${JSON.stringify(steps)}, ${from}); })()`);
  const bs = [fz(1, 4.0), fz(2, 0), fmeas(1, 'scan', 4.0), fz(1, 4.25), { op: 'wait', ms: 5 }, fz(1, 4.5)];
  const b1 = budget(2, 4, bs, 0), b2 = budget(2, 2, bs, 5), b0 = budget(0, 2, bs, 0);
  report('the move budget counts the focused nozzle\'s Z only and only from the step given: 2 sent + 3 in the plan = 5 against 4 is refused with exactly those figures, against 5 it is taken; from step 1 it is 2 + 2 = 4 (taken against 4); from step 5 it is 3 (2 against 3 is refused with 3 of 2)',
    b1 && b1.reason === 'focus_move_budget' && b1.detail.moves === 5 && b1.detail.max === 4 && budget(2, 5, bs, 0) === null && budget(2, 4, bs, 1) === null && budget(2, 4, bs, 3) === null
    && budget(2, 3, bs, 5) === null && b2 && b2.detail.moves === 3 && b2.detail.max === 2 && b0 && b0.detail.moves === 3, canon([b1, b2, b0]));
  const isR = (steps, j) => h.page(`vcalFocusIsRestore(${JSON.stringify(steps)}, ${j})`);
  const wt = { op: 'wait', ms: 5 };
  report('vcalFocusIsRestore: a Z is the restore when the next op after the waits is not a measure (or there is none); a measure straight after it, or after waits, means a scan or estimate Z',
    isR([fz(1, 6)], 0) === true && isR([fz(1, 6), wt], 0) === true && isR([fz(1, 4), fmeas(1, 'scan', 4)], 0) === false && isR([fz(1, 4), wt, wt, fmeas(1, 'scan', 4)], 0) === false
    && isR([fz(1, 4), wt, fz(1, 6)], 0) === true && isR([fz(1, 4), fmeas(1, 'scan', 4), fz(1, 6), wt], 2) === true && isR([fz(1, 4), fmeas(1, 'scan', 4), fz(1, 6), wt], 0) === false);
  // the envelope the confirm covered, to the 0.1 um: a Z 0.05 um above the top is the top; 0.2 um above it is not
  report('the confirmed envelope has the 0.1 um of the plan\'s rounding at the top: 3.99995 is inside, 3.9998 is an unconfirmed Z',
    ewhy(envCheck([fz(1, 3.99995)])) === null && ewhy(envCheck([fz(1, 3.9998)])) === 'unconfirmed_z', `${ewhy(envCheck([fz(1, 3.99995)]))} ${ewhy(envCheck([fz(1, 3.9998)]))}`);
  // ---- round 3: the first move must be UP. With the hand-set depth at 0.25 mm and the window [-0.25, 0.5] the top (0.25 mm, one step under home) IS the
  // hand-set depth; the service's window check accepts that window and the page's setup does too (above), so only the plan checker can refuse a "first move up" that
  // does not move up. The same plan from 0.26 mm is up by one pulse and is taken. ----
  const lowFirst = (z1, mm) => {
    const rel = [-0.25, 0.5], zr = z1 / 100, top = Math.max(zr + rel[0], 0.25), bottom = zr + rel[1];
    const env = { z_max: [{ nozzle: 1, mm: bottom }], focus: { nozzle: 1, z_ref_mm: zr, window_rel_mm: rel, window_abs_mm: [top, bottom], step_mm: 0.25, max_depths: 1 + Math.floor((bottom - top) / 0.25 + 1e-6), max_z_moves: 5 } };
    const s2 = clone(st); s2.z_heights.z_1 = z1;
    return h.page(`(() => { const st = ${JSON.stringify(s2)}; const f = vcalFocusInit({ nozzle: 1, window_mm: [-0.25, 0.5] }); vcalFocusStart(f, st);
      const e = vcalFocusSetup(f, ${JSON.stringify(env)}, st); if (e) return { setup: e };
      return vcalFocusPlanCheck(${JSON.stringify(num(lampRaises.concat([fz(1, mm), { op: 'wait', ms: 305 }, fmeas(1, 'scan', mm)])))}, 0, st, f); })()`);
  };
  const up25 = lowFirst(25, 0.25), up26 = lowFirst(26, 0.25);
  report('a first move to the top of the window when that top is the depth the nozzle is already at (0.25 mm) is not "up": refused at the Z (step 5) as the first move, with the figures (to 0.25, top 0.25, hand-set 0.25)',
    up25 !== null && !up25.setup && (d => d && d.why === 'focus_first_up' && d.k === 5 && d.mm === 0.25 && d.top === 0.25 && d.z_ref === 0.25)(det(up25)), canon(up25));
  report('... and the same first move from 0.26 mm (one pulse up) is taken', up26 === null, canon(up26));
}

// ---------------- what the confirm says when there is nobody to raise, nozzles of unknown height, the verify and the saturation in the live line ----------------
{
  const { h } = focusRig({ status: FOCUS_STATUS({ z: { z_2: 0, z_3: 0 } }), sess: { raise: [] } });
  const r = await h.run('vcalFocus()');
  const ct = h.confirms[0] || '';
  report('confirm with no other nozzle down: it says so and that no other nozzle moves; no list of raised nozzles', r === true && ct.includes('طبق فرمان‌ها هیچ نازل دیگری پایین نیست و Z نازل دیگری حرکت نمی‌کند') && !ct.includes('اول بالا برده می‌شوند'), ct.slice(0, 500));
  const u = focusRig({ status: Object.assign(FOCUS_STATUS(), { z_unhomed: [4, 5] }) });
  await u.h.run('vcalFocus()');
  const cu = u.h.confirms[0] || '';
  report('confirm with nozzles 4 and 5 not homed at the last head reset: it warns that their height is unknown, by number, and that the program cannot raise them',
    cu.includes('⚠ ارتفاع نازل‌های ۴، ۵ معلوم نیست') && cu.includes('برنامه نمی‌تواند بالایشان ببرد') && cu.includes('پیش از تأیید با چشم ببینید'), cu.slice(0, 600));
  const ok = focusRig();
  await ok.h.run('vcalFocus()');
  const c1 = ok.h.confirms[0] || '';
  report('confirm: the limit below the hand-set depth is the constant (1.0 mm), and nozzles of unknown height are not warned about when all are homed',
    c1.includes('فرمانی عمیق‌تر از ۱٫۰ mm زیر عمق شما فرستاده نمی‌شود') && !c1.includes('ارتفاع نازل‌های') && !c1.includes('⚠ ارتفاع'), c1.slice(0, 400));
}
{
  const h = harness();
  const live = x => plain(h.page(`vcalFocusLiveFa(${JSON.stringify(x)})`));
  const base = { stage: 'scan', nozzle: 1, z_mm: 4.5, score: 1e-4, depth_k: 3, depth_max: 11, best_mm: 4.5 };
  report('live line: a verify sample reads as the check at the estimate; a scan sample as the search', live(Object.assign({}, base, { stage: 'verify' })).startsWith('بازبینی در عمق برآورد') && live(base).startsWith('جستجوی فوکوس'));
  report('live line: saturation is warned about from 1 % (2.5 % is shown as ۲٫۵٪; 1 % warns; 0.5 % does not)', live(Object.assign({}, base, { sat: 0.025 })).includes('⚠ ۲٫۵٪ پیکسل‌ها اشباع‌اند')
    && live(Object.assign({}, base, { sat: 0.01 })).includes('⚠ ۱٫۰٪') && !live(Object.assign({}, base, { sat: 0.005 })).includes('اشباع') && !live(base).includes('اشباع'));
  report('live line: the depth is marked as a command, the count of depths, the best so far and the falls are there when given and absent when not',
    live(base).includes('روی عمق ۴٫۵۰ mm (فرمان)') && live(base).includes('عمق ۳ از حداکثر ۱۱') && live(base).includes('بهترین تا حالا در ۴٫۵۰ mm') && !live(base).includes('افت') && live(Object.assign({}, base, { falls: 2 })).includes('افت پشت‌سرهم ۲')
    && !live({ stage: 'scan', nozzle: 1, z_mm: 4.5, score: 1e-4 }).includes('از حداکثر') && !live({ stage: 'scan', nozzle: 1, z_mm: 4.5, score: 1e-4 }).includes('بهترین'));
  // vcalFocusSample, on its own
  const run = h.page(`(() => { const f = vcalFocusInit({ nozzle: 1 }); const run = { focus: f }; const out = [];
    f.z = 5.0; out.push(vcalFocusSample(run, { stage: 'scan' }, 3, { nozzle: 1, z_mm: 5.0, score: 1e-4 }));
    f.z = 4.5; out.push(vcalFocusSample(run, { stage: 'scan' }, 4, { nozzle: 1, z_mm: 4.5, score: 2e-4 }));
    f.z = 4.75; out.push(vcalFocusSample(run, { stage: 'verify' }, 5, { nozzle: 1, z_mm: 4.75, score: 3e-4 }));
    return { out, deepest: f.deepest, lastScan: f.lastScan, verified: f.verified, pts: f.points }; })()`);
  report('vcalFocusSample: the deepest depth is the deepest, not the latest (5.00 after 4.50), the last scan depth is the latest, an estimate sample is marked verified, and each score is filed under the depth sent',
    run.out.every(x => x === null) && run.deepest === 5 && run.lastScan === 4.5 && run.verified === true && canon(run.pts) === canon([{ stage: 'scan', z: 5, score: 1e-4 }, { stage: 'scan', z: 4.5, score: 2e-4 }, { stage: 'verify', z: 4.75, score: 3e-4 }]), canon(run));
  const run2 = h.page(`(() => { const f = vcalFocusInit({ nozzle: 1 }); f.z = 5.0; const run = { focus: f };
    const a = vcalFocusSample(run, { stage: 'scan' }, 3, { nozzle: 1, z_mm: 5.0005, score: 1e-4 });
    const b = vcalFocusSample(run, { stage: 'scan' }, 3, { nozzle: 1, z_mm: 5.0 + 0.00005, score: 1e-4 });
    const c = vcalFocusSample(run, { stage: 'scan' }, 3, { nozzle: 1, score: 1e-4 });
    return { a: a && a.detail.why, b, c, n: f.points.length }; })()`);
  report('vcalFocusSample: a depth the service reports 0.0005 mm off the one sent is refused, 0.00005 mm off is taken, and one it does not report is taken (the score is the page\'s own depth)',
    run2.a === 'focus_live_z' && run2.b === null && run2.c === null && run2.n === 2, canon(run2));
}
{
  // the list of nozzles, when the heads never homed: the list of nozzles that missed their sensor is no list of anything
  const h = harness({ status: Object.assign(FOCUS_STATUS(), { z_homed: false, z_unhomed: [2] }) });
  h.page('vcalFocusRender()');
  const sel = h.out('vcalFocusNoz');
  report('the nozzle list when the heads never homed: no nozzle is marked as "missed its sensor" (the list means nothing before a head reset)', (sel.match(/<option value="\d+">/g) || []).length >= 1 && !sel.includes('ریست هد بالا رفتنش را ندید'), sel);
}

// ---------------- round 2: the small functions of block 2-a on their own, with every expectation worked out by hand from the code's arithmetic ----------------
{
  const h = harness({ status: FOCUS_STATUS() });
  const full = clone(h.status);
  const withZ = (o, extra = {}) => Object.assign(clone(full), extra, { z_heights: Object.assign(clone(full.z_heights), o) });
  // a function under test that throws is a failed check (not the end of the whole file, which would hide every test after it)
  const safe = fn => { try { return fn(); } catch (e) { return { threw: String(e && e.message) }; } };
  const start = (nozzle, st, st2) => safe(() => h.page(`(() => { const f = vcalFocusInit({ nozzle: ${nozzle} }); vcalFocusStart(f, ${JSON.stringify(st)});${st2 ? ` vcalFocusStart(f, ${JSON.stringify(st2)});` : ''}
    return { ppm: f.ppm, z0: f.z0, z: f.z, raise: f.raise, raiseMm: f.raiseMm }; })()`));
  // vcalFocusStart: z_1 = 600, z_2 = 600, z_3 = 400 steps at 100 per mm, the other five at 0
  const a = start(1, full);
  report('start, nozzle 1: Z scale 100, hand-set depth 6 (600 steps), the depth last sent is that depth; nozzles 2 (6 mm) and 3 (4 mm) are the ones to raise',
    canon(a) === canon({ ppm: 100, z0: 6, z: 6, raise: [2, 3], raiseMm: { 2: 6, 3: 4 } }), canon(a));
  const b = start(2, full);
  report('... for nozzle 2 the first nozzle (6 mm) is raised too: the list does not start at 2', canon(b) === canon({ ppm: 100, z0: 6, z: 6, raise: [1, 3], raiseMm: { 1: 6, 3: 4 } }), canon(b));
  const c = start(1, withZ({ z_8: 250, z_4: 50 }));
  report('... the last of the 8 fitted nozzles (2.5 mm) and a nozzle only half a millimetre down (0.5 mm) are raised as well', canon(c.raise) === canon([2, 3, 4, 8]) && c.raiseMm[8] === 2.5 && c.raiseMm[4] === 0.5, canon(c));
  const d = start(1, withZ({ z_0: 300, z_9: 300 }));
  report('... a z_0 or a z_9 in the status is no nozzle (8 are fitted): neither is raised', canon(d.raise) === canon([2, 3]), canon(d));
  const e = start(1, full, withZ({ z_2: 0 }));
  report('... called again with a later status it starts over: nozzle 2 is up now, so only nozzle 3 is raised, and nothing of the first call is left over', canon(e.raise) === canon([3]) && canon(e.raiseMm) === canon({ 3: 4 }), canon(e));
  const g = start(1, withZ({ z_1: 6, z_2: 0, z_3: 0 }, { z_cfg: { z_pulses_per_mm: 1, nozzle_count: 8 } }));
  report('... a Z scale of 1 pulse per mm is a scale (depth 6 mm); it is 0, negative or missing that is none', g.ppm === 1 && g.z0 === 6, canon(g));
  const u2 = start(1, withZ({}, { z_unhomed: [2] }));
  report('... a nozzle the last head reset did not home is not raised (its height is not known): only 3', canon(u2.raise) === canon([3]), canon(u2));
  for (const [name, st, exp] of [
    ['no status at all', null, { ppm: null, z0: null, z: null, raise: [], raiseMm: {} }],
    ['a status with a scale and no heights', { z_homed: true, z_cfg: { z_pulses_per_mm: 100 } }, { ppm: 100, z0: null, z: null, raise: [], raiseMm: {} }],
    ['a head that is not homed', withZ({}, { z_homed: false }), { ppm: 100, z0: null, z: null, raise: [], raiseMm: {} }],
    ['nozzle 1 listed as not homed', withZ({}, { z_unhomed: [1] }), { ppm: 100, z0: null, z: null, raise: [2, 3], raiseMm: { 2: 6, 3: 4 } }],
    ['heights that are text', withZ({ z_1: '600' }), { ppm: 100, z0: null, z: null, raise: [2, 3], raiseMm: { 2: 6, 3: 4 } }],
  ]) {
    const r = start(1, st);
    report(`start with ${name}: nothing is invented (no hand-set depth where there is no belief; the same for the nozzles to raise)`, canon(r) === canon(exp), canon(r));
  }
  // vcalFocusInit
  const init = arg => safe(() => h.page(`(() => { const f = vcalFocusInit(${arg}); return { nozzle: f.nozzle === undefined ? 'u' : f.nozzle, rel: f.rel, step: f.step, moves: f.moves, points: f.points, raise: f.raise, restored: f.restored, verified: f.verified, sending: f.sending }; })()`));
  const base = { rel: [-2, 0.5], step: 0.25, moves: 0, points: [], raise: [], restored: false, verified: false, sending: null };
  report('init: with no parameters, text, or null it is the default window (2 mm up, 0.5 mm down) and no nozzle; with a window and a nozzle it is theirs',
    ['null', 'undefined', '"abc"', '{ window_mm: "x" }'].every(x => canon(init(x)) === canon(Object.assign({ nozzle: 'u' }, base))) && canon(init('{ nozzle: 3, window_mm: [-1, 0.25] }')) === canon(Object.assign({}, base, { nozzle: 3, rel: [-1, 0.25] })),
    canon(init('null')));
  report('... and the window is a copy: changing one run\'s window leaves the default alone', h.page('(() => { const a = vcalFocusInit({}); a.rel[0] = 99; return [vcalFocusInit({}).rel[0], VCAL_FOCUS_WINDOW_MM[0]]; })()').join() === '-2,-2');
  // vcalPick / vcalFocusFig / vcalFocusWhere on values that are not what they should be
  const pick = (d, keys) => h.page(`vcalPick(${d}, ${JSON.stringify(keys)})`);
  report('vcalPick: the first key that holds a finite number, 0 included; null, text, numbers and arrays of numbers give null (a string has a .length that is not a figure of the detail)',
    pick('null', ['a']) === null && pick('undefined', ['a']) === null && pick('5', ['a']) === null && pick('"str"', ['length']) === null && pick('{ a: "x", b: 3, c: 4 }', ['a', 'b', 'c']) === 3
    && pick('{ a: 0 }', ['a']) === 0 && pick('{ a: NaN, b: Infinity }', ['a', 'b']) === null && pick('{ a: 1 }', []) === null && pick('{ b: 2 }', ['a']) === null);
  const drift = r => h.page(`vcalFocusFig({ result: ${r} }).drift`);
  report('vcalFocusFig: the brightness trend is the service\'s figure and nothing else - means of 12 and 10 (a max-min spread of 0.18) give none, a figure of 0 is 0 - so the page never holds a number up against a limit it was not computed for',
    drift('{ mean_drift_rel: 0.07, means: [100, 120] }') === 0.07 && drift('{ means: [10, 12] }') === null && drift('{ mean_drift_rel: 0, means: [10, 12] }') === 0
    && drift('{ means: [0, 10] }') === null && drift('{}') === null && drift('{ means: [] }') === null);
  report('vcalFocusWhere: no run, or one that is not an object, gives no sentence at all (never a sentence about nozzle «نامعلوم»)', h.page('vcalFocusWhere(null)') === '' && h.page('vcalFocusWhere("abc")') === '' && h.page('vcalFocusWhere(5)') === '' && h.page('vcalFocusWhere(undefined)') === '');
  // vcalFocusSample: the bookkeeping of one sample
  const smp = (live, op = { stage: 'scan' }, state = '') => h.page(`(() => { const f = vcalFocusInit({ nozzle: 1 }); f.z = 4.5; ${state}; const run = { focus: f };
    const r = vcalFocusSample(run, ${JSON.stringify(op)}, 7, ${JSON.stringify(live)}); return { r, points: f.points, lastScan: f.lastScan, deepest: f.deepest, verified: f.verified }; })()`);
  const sn = smp({ nozzle: 2, z_mm: 4.5, score: 1e-4 });
  report('a sample of another nozzle (2 where 1 is focused) is refused at step 8 with both numbers, and is not filed',
    sn.r && sn.r.reason === 'bad_plan' && canon(sn.r.detail) === canon({ k: 8, why: 'focus_live_nozzle', got: 2, want: 1 }) && sn.points.length === 0, canon(sn));
  const sz = smp({ nozzle: 1, z_mm: 4.6, score: 1e-4 });
  report('a sample the service took at 4.60 when this page sent the nozzle to 4.50 is refused at step 8 with both depths, and is not filed',
    sz.r && canon(sz.r.detail) === canon({ k: 8, why: 'focus_live_z', got: 4.6, want: 4.5 }) && sz.points.length === 0, canon(sz));
  const sok = smp({ nozzle: 1, z_mm: 4.5001, score: 2e-4 });
  report('a sample 0.0001 mm off the depth sent is the same depth: it is filed under the depth SENT (4.50) as a scan point; the last scan and the deepest become 4.50',
    sok.r === null && canon(sok.points) === canon([{ stage: 'scan', z: 4.5, score: 2e-4 }]) && sok.lastScan === 4.5 && sok.deepest === 4.5 && sok.verified === false, canon(sok));
  report('... 0.0002 mm off is not', (x => x.r && x.r.detail.why === 'focus_live_z')(smp({ nozzle: 1, z_mm: 4.5002, score: 2e-4 })));
  const sd = smp({ score: 3e-4 }, { stage: 'scan' }, 'f.deepest = 5.0; f.lastScan = 4.25');
  report('a sample that names no nozzle and no depth is taken as the page\'s own; the deepest scanned stays 5.00 (it never moves up to a shallower sample), the last scan is 4.50',
    sd.r === null && sd.deepest === 5 && sd.lastScan === 4.5, canon(sd));
  const sv = smp({ score: 3e-4 }, { stage: 'verify' });
  report('a verify sample is filed as the verify point, marks the estimate as measured, and does not touch the last scan or the deepest', sv.r === null && canon(sv.points) === canon([{ stage: 'verify', z: 4.5, score: 3e-4 }]) && sv.verified === true && sv.lastScan === null && sv.deepest === null, canon(sv));
  const sx = smp({ score: 'x' }, { stage: 'tip' });
  report('a stage that is neither is filed as a scan; a score that is text is filed as no score (null), never as a number', sx.r === null && canon(sx.points) === canon([{ stage: 'scan', z: 4.5, score: null }]), canon(sx));
  const snz = smp({ nozzle: 1, z_mm: 9, score: 1e-4 }, { stage: 'scan' }, 'f.z = null');
  report('with no depth sent yet (the page has no belief to compare with) a depth in the sample is not judged', snz.r === null, canon(snz));
}

// ---------------- round 2: the score-versus-depth curve, drawn exactly (a figure moved by one pixel, a label or a ring in the wrong place fails here) ----------------
{
  const h = harness();
  const svg = arg => { try { return h.page(`vcalFocusCurveSvg(${arg})`); } catch (e) { return 'threw: ' + String(e && e.message); } };
  // The frame: 320 x 150, plot area x 36 to 310 (274 wide), y 12 to 122 (110 high). A depth z maps to x = 36 + (z - lo) / (hi - lo) x 274; a score v to
  // y = 12 + (1 - v / yTop) x 110 with yTop = 1.1 x the largest score (1 when there is none); one decimal.
  const HEAD = '<svg viewBox="0 0 320 150" width="100%" style="max-width:320px;direction:ltr" role="img" aria-label="امتیاز تیزی بر حسب عمق نازل">';
  const RECT = '<rect x="36" y="12" width="274" height="110" style="fill:var(--accent-soft);stroke:var(--hair)"/>';
  const T = (x, y, txt, anchor) => `<text x="${x}" y="${y}" font-size="10" text-anchor="${anchor}" style="fill:var(--dim)">${txt}</text>`;
  const LINE = (x, dash, tok) => `<line x1="${x}" y1="12" x2="${x}" y2="122" stroke-dasharray="${dash}" style="stroke:var(--${tok})"/>`;
  const DOT = (x, y) => `<circle cx="${x}" cy="${y}" r="2.5" style="fill:var(--accent)"/>`;
  const RING = (x, y) => `<circle cx="${x}" cy="${y}" r="6" style="fill:none;stroke:var(--ok);stroke-width:1.5"/>`;
  const VER = (x, y) => `<circle cx="${x}" cy="${y}" r="4" style="fill:none;stroke:var(--warn);stroke-width:1.5"/>`;
  const CAP = T(173, 148, 'عمق (mm)، به سمت راست پایین‌تر', 'middle');
  const ZERO = T(33, 122, '۰', 'end');
  const POLY = pts => `<polyline points="${pts}" style="fill:none;stroke:var(--accent);stroke-width:1.5"/>`;
  // scores 1, 3, 2 (x1e-4) at 4, 5, 6 mm, an estimate point 2.5 at 5, window 4 to 6, hand-set depth 6, estimate 5: yTop = 3.3e-4;
  // y(1) = 12 + (1 - 1/3.3) x 110 = 88.67, y(3) = 12 + (1 - 3/3.3) x 110 = 22.0, y(2) = 55.33, y(2.5) = 38.67
  const main = svg('{ pts: [{ stage: "scan", z: 4, score: 1e-4 }, { stage: "scan", z: 5, score: 3e-4 }, { stage: "scan", z: 6, score: 2e-4 }, { stage: "verify", z: 5, score: 2.5e-4 }], top: 4, bottom: 6, zRef: 6, peak: 5 }');
  const mainWant = HEAD + RECT + LINE('310.0', '1 3', 'dim') + LINE('173.0', '4 3', 'ok') + POLY('36.0,88.7 173.0,22.0 310.0,55.3') + DOT('36.0', '88.7') + DOT('173.0', '22.0') + DOT('310.0', '55.3')
    + RING('173.0', '22.0') + VER('173.0', '38.7') + T(36, 136, '۴٫۰۰', 'start') + T(310, 136, '۶٫۰۰', 'end') + CAP + T(33, 20, '۳٫۳۰', 'end') + ZERO + '</svg>';
  report('curve, exact: three scan points, an estimate point, the dotted hand-set depth (x 310.0), the dashed estimate (x 173.0), the line through the scan points only, a ring on the best, a smaller ring on the estimate, and the labels',
    main === mainWant, main === mainWant ? '' : `\n${main}\n${mainWant}`);
  // no points, no window: 0 to 1 mm, score axis 0 to 1 (x10000 = 10000)
  const none = svg('{ pts: [] }');
  report('curve, exact: no points and no window draws the frame, 0.00 and 1.00 mm, a score axis topped at ۱۰۰۰۰, and says there is no sample in the middle (x 173, y 67)',
    none === HEAD + RECT + T(36, 136, '۰٫۰۰', 'start') + T(310, 136, '۱٫۰۰', 'end') + CAP + T(33, 20, '۱۰۰۰۰', 'end') + ZERO + T(173, 67, 'هنوز نمونه‌ای نیست', 'middle') + '</svg>', none.slice(0, 400));
  report('curve, exact: points that are null, text or a number draw the same empty frame as no points', [svg('{ pts: null }'), svg('{ pts: "abc" }'), svg('{ pts: 5 }'), svg('{}')].every(x => x === none));
  // one point, no window: the window is made 1 mm wide around it (4.5 to 5.5); yTop = 2.2e-4, y(2) = 12 + (1 - 2/2.2) x 110 = 22.0
  const one = svg('{ pts: [{ z: 5, score: 2e-4 }] }');
  report('curve, exact: one point and no window: the point sits in the middle (x 173.0), the window is made 4.50 to 5.50, no line, the ring is on it, the score axis tops at ۲٫۲۰',
    one === HEAD + RECT + DOT('173.0', '22.0') + RING('173.0', '22.0') + T(36, 136, '۴٫۵۰', 'start') + T(310, 136, '۵٫۵۰', 'end') + CAP + T(33, 20, '۲٫۲۰', 'end') + ZERO + '</svg>', one.slice(0, 500));
  // a window that is unusable falls back to the points\' own range, however it is unusable: one end missing, upside down, or no width
  const two = '[{ z: 4, score: 1e-4 }, { z: 6, score: 3e-4 }]';
  const fb = ['top: null, bottom: 6', 'top: 4, bottom: null', 'top: 6, bottom: 4', 'top: 5, bottom: 5'].map(w => svg(`{ pts: ${two}, ${w} }`));
  report('curve: a window missing an end, upside down, or without width is replaced by the points\' own range (4.00 to 6.00 here), not drawn from nothing',
    fb.every(s => s.includes(T(36, 136, '۴٫۰۰', 'start')) && s.includes(T(310, 136, '۶٫۰۰', 'end')) && s.includes(DOT('36.0', '88.7')) && s.includes(DOT('310.0', '22.0'))), fb.map(s => s.slice(0, 40)).join('|'));
  // depths outside the window are held to its frame; a score under 0 sits on the base line (y 122.0)
  const clamp = svg('{ pts: [{ z: 3, score: 1e-4 }, { z: 7, score: 2e-4 }, { z: 5, score: -1e-5 }], top: 4, bottom: 6 }');
  // sorted by depth: 3 (x 36.0, y 72.0), 5 (x 173.0, y 122.0), 7 (x 310.0, y 22.0); yTop = 2.2e-4, y(1) = 12 + (1 - 1/2.2) x 110 = 72.0
  report('curve, exact: depths 3 and 7 outside the window 4 to 6 are drawn on its left and right edge, a negative score on the base line, and the line goes through them in order of depth',
    clamp.includes(POLY('36.0,72.0 173.0,122.0 310.0,22.0')) && clamp.includes(DOT('36.0', '72.0')) && clamp.includes(DOT('173.0', '122.0')) && clamp.includes(DOT('310.0', '22.0')) && clamp.includes(RING('310.0', '22.0')), clamp.slice(0, 500));
  const tie = svg('{ pts: [{ z: 5, score: 3e-4 }, { z: 4, score: 3e-4 }], top: 4, bottom: 6 }');
  report('curve: two points with the same best score: the ring is on the shallower one (x 36.0), not the last', tie.includes(RING('36.0', '22.0')) && !tie.includes(RING('173.0', '22.0')), tie.slice(0, 300));
  const edge = svg('{ pts: [{ z: 4, score: 1e-4 }, { z: 6, score: 2e-4 }], top: 4, bottom: 6, zRef: 4, peak: 6 }');
  const out2 = svg('{ pts: [{ z: 4, score: 1e-4 }, { z: 6, score: 2e-4 }], top: 4, bottom: 6, zRef: 3.99, peak: 6.01 }');
  report('curve: the hand-set depth and the estimate are drawn when exactly on the edge of the window (x 36.0 dotted, x 310.0 dashed) and not when 0.01 mm outside it',
    edge.includes(LINE('36.0', '1 3', 'dim')) && edge.includes(LINE('310.0', '4 3', 'ok')) && !out2.includes('stroke-dasharray'), edge.slice(0, 300));
  const edge2 = svg('{ pts: [{ z: 4, score: 1e-4 }, { z: 6, score: 2e-4 }], top: 4, bottom: 6, zRef: 6, peak: 4 }');
  report('curve: the estimate exactly on the top edge of the window (x 36.0, dashed) is drawn as well, with the hand-set depth on the bottom edge (x 310.0, dotted)', edge2.includes(LINE('36.0', '4 3', 'ok')) && edge2.includes(LINE('310.0', '1 3', 'dim')), edge2.slice(0, 300));
  const zeros = svg('{ pts: [{ z: 4, score: 0 }, { z: 5, score: 0 }], top: 4, bottom: 6 }');
  report('curve, exact: scores of 0 put the dots on the base line (y 122.0) and the score axis tops at ۱۰۰۰۰ (yTop 1), not at 2 or at 0', zeros.includes(DOT('36.0', '122.0')) && zeros.includes(DOT('173.0', '122.0')) && zeros.includes(T(33, 20, '۱۰۰۰۰', 'end')), zeros.slice(0, 300));
  const dots = s => (s.match(/r="2\.5"/g) || []).length;
  report('curve: a scan point is r 2.5, the best a ring r 6, the estimate a ring r 4 - one of each, never more', dots(main) === 3 && (main.match(/r="6"/g) || []).length === 1 && (main.match(/r="4"/g) || []).length === 1);
}

// ---------------- round 2: the tiles and the finish ----------------
{
  const h = harness({ status: FOCUS_STATUS() });
  const tile = (l, v) => `<div class="stat"><span class="fl">${l}</span><b class="fa">${v}</b></div>`;
  const n = s => `<span class="num">${s}</span>`;
  const show = (pts, extra, fin) => {
    h.page(`(() => { const f = vcalFocusInit({ nozzle: 1 }); f.z = 4.5; f.top = 4; f.bottom = 6.5; f.zRef = 6; f.maxDepths = 11; f.maxMoves = 13; f.moves = 3; f.points = ${JSON.stringify(pts)}; ${extra};
      vcalFocusShow({ focus: f, ui: VCAL_UI.focus }, ${fin}); })()`);
    return h.out(FSTATS);
  };
  const P = [{ stage: 'scan', z: 4, score: 1e-4 }, { stage: 'scan', z: 4.25, score: 3e-4 }, { stage: 'scan', z: 4.5, score: 3e-4 }, { stage: 'scan', z: 4.75, score: 2e-4 }];
  const T1 = tile('عمق فعلی (فرمان)', `${n('۴٫۵۰')} mm`);
  const run4 = show(P, '', 'null');
  report('tiles while running: the depth last sent (4.50), the last score (2.00, the fourth), the best (3.00 at 4.25 - the first of two equal bests), 4 depths of at most 11',
    run4 === T1 + tile('آخرین امتیاز', n('۲٫۰۰')) + tile('بهترین تا حالا', `${n('۳٫۰۰')} در ${n('۴٫۲۵')} mm`) + tile('عمق‌های بررسی‌شده', `${n('۴')} از حداکثر ${n('۱۱')}`), run4);
  // the curve of the same run: the window 4.00 to 6.50 (not the points' own range 4.00 to 4.75), the hand-set depth 6 dotted at x = 36 + 2 / 2.5 x 274 = 255.2
  const curveNow = h.out(FCURVE);
  report('the curve of the run so far is drawn on the confirmed window (labels 4.00 and 6.50) with the hand-set depth dotted at x 255.2',
    curveNow.includes('>۶٫۵۰</text>') && curveNow.includes('x1="255.2" y1="12" x2="255.2" y2="122" stroke-dasharray="1 3"'), curveNow.slice(0, 200));
  const noScore = show([{ stage: 'scan', z: 4, score: null }], '', 'null');
  report('a point with no score is not a depth that was examined, nor the best: 0 depths, best «نامعلوم»',
    noScore.includes(tile('بهترین تا حالا', 'نامعلوم')) && noScore.includes(tile('عمق‌های بررسی‌شده', `${n('۰')} از حداکثر ${n('۱۱')}`)), noScore);
  const withVer = show(P.concat([{ stage: 'verify', z: 4.5, score: 9e-4 }]), '', 'null');
  report('... the estimate point counts as the last score (9.00) but not as a depth or as the best', withVer === T1 + tile('آخرین امتیاز', n('۹٫۰۰')) + tile('بهترین تا حالا', `${n('۳٫۰۰')} در ${n('۴٫۲۵')} mm`) + tile('عمق‌های بررسی‌شده', `${n('۴')} از حداکثر ${n('۱۱')}`), withVer);
  const empty = show([], 'f.maxDepths = null', 'null');
  report('... nothing yet: last and best are «نامعلوم», 0 depths and no «از حداکثر» when the budget is not known',
    empty === T1 + tile('آخرین امتیاز', 'نامعلوم') + tile('بهترین تا حالا', 'نامعلوم') + tile('عمق‌های بررسی‌شده', n('۰')), empty);
  const fin = '{ result: { depths_mm: [4, 4.25], scores: [1e-4, 3e-4], peak_mm: 4.2, verify: { depth_mm: 4.2, score: 2.5e-4, need: 1e-4 }, mean_drift_rel: 0.0373, mean_jitter_rel: 0.12 } }';
  const done = show(P, '', fin);
  report('tiles at the end: the result\'s series replaces the points (2 depths, the best 3.00 at 4.25), and the estimate 4.20, the check 2.50 against 1.00, the brightness trend 3.7 % and jitter 12.0 %, 3 of 13 Z commands are added',
    done === T1 + tile('آخرین امتیاز', n('۲٫۰۰')) + tile('بهترین تا حالا', `${n('۳٫۰۰')} در ${n('۴٫۲۵')} mm`) + tile('عمق‌های بررسی‌شده', `${n('۲')} از حداکثر ${n('۱۱')}`)
      + tile('قله‌ی برآوردشده', `${n('۴٫۲۰')} mm`) + tile('بازبینی (امتیاز / حداقل)', `${n('۲٫۵۰')} / ${n('۱٫۰۰')}`) + tile('روند روشنایی', `${n('۳٫۷')}٪`) + tile('نوسان روشنایی', `${n('۱۲٫۰')}٪`) + tile('فرمان‌های Z', `${n('۳')} از ${n('۱۳')}`), done);
  report('... a result with no jitter figure shows «نامعلوم» for it and still the trend', show(P, '', '{ result: { depths_mm: [4, 4.25], scores: [1e-4, 3e-4], peak_mm: 4.2, mean_drift_rel: 0.0373 } }').includes(tile('نوسان روشنایی', 'نامعلوم')));
  const noRun = h.page(`(() => { try { vcalFocusShow({ focus: null, ui: VCAL_UI.focus }, null); vcalFocusShow({ focus: vcalFocusInit({}), ui: null }, null); vcalFocusShow({ focus: vcalFocusInit({}) }, null); return 'ok'; } catch (e) { return 'threw ' + e.message; } })()`);
  report('vcalFocusShow with no run state, or no place to draw, does nothing and does not throw', noRun === 'ok', noRun);
  // vcalEnvelope: the focus window is only for the focus kind with a window
  const envHas = (kind, f) => { try { return h.page(`(() => { const st = ${JSON.stringify(clone(h.status))}; const e = vcalEnvelope([], [0, 0], ${JSON.stringify(FB.envelope)}, st, ${JSON.stringify(kind)}, ${f}); return 'focus' in e; })()`); } catch (e) { return 'threw: ' + String(e && e.message); } };
  const stray = h.page(`(() => { const st = ${JSON.stringify(clone(h.status))}; const e = vcalEnvelope([{ op: 'light', cam: 'upper', state: 1 }], [0, 0], ${JSON.stringify(FB.envelope)}, st, 'plate', null);
    const plain = vcalConfirmText('t', e, st); e.focus = { maxMoves: 7, nozzle: 1 }; return [plain, vcalConfirmText('t', e, st)]; })()`);
  report('another kind\'s confirm says how many measures it has, and the focus wording («محدود است» by a Z budget) is only for the focus kind: a focus window found on an envelope of another kind changes nothing in it',
    stray[0] === stray[1] && stray[0].includes('اندازه‌گیری با دوربین') && !stray[0].includes('فرمان Z بالا محدود است'), stray[0].slice(0, 300));
  report('the envelope carries the focus window only for the focus kind WITH a window (a focus run without one, or another kind handed one, does not)', envHas('focus', 'null') === false && envHas('plate', '{ nozzle: 1, top: 4, bottom: 6, zMax: 6 }') === false && envHas('focus', '{ nozzle: 1, top: 4, bottom: 6, zMax: 6 }') === true);
}

// ---------------- round 2: the finish with figures the service gave oddly, the form's edges, the monitor ----------------
{
  const runFin = async finishMut => {
    const { h, sess } = focusRig({ finishMut });
    const r = await h.run('vcalFocus()');
    return { h, sess, r, t: ftext(h), tiles: plain(h.out(FSTATS)) };
  };
  const drift = await runFin(a => { a.result.mean_drift_rel = 0.0373; return a; });
  report('finish: a brightness trend of 0.0373 reads ۳٫۷٪ against the limit ۱۵٪ in the report line and in the tile', drift.r === true && drift.t.includes('روند روشنایی بین عمق‌ها ۳٫۷٪ (حد ۱۵٪)') && drift.tiles.includes('روند روشنایی۳٫۷٪'), drift.t.slice(-400));
  const nores = await runFin(a => { a.result = null; return a; });
  report('finish: an ok verdict whose result is null is NOT reported as ok (its own figures cannot confirm it): the inconsistent-answer end, no depth said, no page error, nothing made up',
    nores.r === false && nores.h.errors.length === 0 && nores.t.includes('«قبول» گفت، ولی عددهای خودش آن را تأیید نمی‌کنند') && !nores.t.includes('پیدا شد') && !nores.t.includes('تیزترین عمق نازل ۱ پیدا') && noJunk(nores.t),
    `${nores.r} ${nores.h.errors.map(e => e.message).join('|')} ${nores.t.slice(0, 300)}`);
  const fail0 = await runFin(a => Object.assign(a, { ok: true, verdict: 'fail', reason: 'focus_flat', detail: {}, result: null }));
  report('finish: a fail verdict whose result is null is reported as the failure with every figure «نامعلوم», no page error', fail0.r === false && fail0.h.errors.length === 0 && fail0.t.includes('ثابت ماند') && noJunk(fail0.t), `${fail0.r} ${fail0.t.slice(0, 300)}`);
  const leftSame = await runFin(a => { a.result.left_at_mm += 0.0001; return a; });
  const leftOff = await runFin(a => { a.result.left_at_mm += 0.0002; return a; });
  report('finish: a left_at_mm 0.0001 mm from the depth this page sent (5.24) is the same depth; 0.0002 mm away is said (and this page\'s number is the one reported)',
    leftSame.r === true && !leftSame.t.includes('می‌گوید نازل روی') && leftOff.r === true && leftOff.t.includes('می‌گوید نازل روی') && leftOff.t.includes('عدد این صفحه درست است'), leftOff.t.slice(-500));
  const clean = await runFin(a => a);
  report('finish: the progress line is gone when the report is shown (nothing says a step is still running)', clean.r === true && clean.h.page('VCAL.progress') === '', clean.h.page('VCAL.progress'));
  report('finish, a clean run: 8 depths down to 5.75, 9 Z commands of at most 13 (1 up, 7 down, 1 back to the estimate), the check; no warning that the restore was not sent (the nozzle stays at the estimate on purpose)',
    clean.t.includes('۸ عمق بررسی شد (تا ۵٫۷۵ mm)، ۹ فرمان Z از حداکثر ۱۳؛ بازبینی: امتیاز') && !clean.t.includes('فرمان برگرداندن نازل به عمق شما فرستاده نشد'), clean.t.slice(0, 700));
  const failed = await (async () => { const { h } = focusRig({ sess: { stopFail: 'focus_peak_above_window', failAt: 4 } }); const r = await h.run('vcalFocus()'); return { r, t: ftext(h) }; })();
  report('finish, a failed run: the reason with where the nozzle is, the depths examined and the Z count, WITHOUT the check and brightness part (that is for a success), and the restore was sent so there is no warning about it',
    failed.r === false && failed.t.includes('عمق بررسی شد') && failed.t.includes('فرمان Z از حداکثر ۱۳') && !failed.t.includes('؛ بازبینی') && !failed.t.includes('تغییر روشنایی بین عمق‌ها') && !failed.t.includes('فرمان برگرداندن نازل به عمق شما فرستاده نشد'), failed.t.slice(0, 700));
  report('finish, a failed run at 5.00: 5 depths examined down to 5.00 (the deepest this run reached, not the 5.75 of the fixture\'s success), 6 Z commands of 13 (1 up, 4 down, 1 back to the hand-set depth)',
    failed.t.includes('۵ عمق بررسی شد (تا ۵٫۰۰ mm)، ۶ فرمان Z از حداکثر ۱۳.'), failed.t.slice(0, 900));
  // the form
  const formWith = (status, inputs) => { const { h } = focusRig({ status, h: { inputs: inputs || {} } }); h.page('vcalFocusRender()'); return h; };
  const prm = (h, v) => { h.els.get('vcalFocusNoz').value = v; return h.page('vcalFocusParams()'); };
  const h3 = formWith(Object.assign(FOCUS_STATUS(), { nozzle_count: 3 }));
  const okN = ['1', '3'].map(v => prm(h3, v)), badN = ['0', '4', '-1', '2.5', '', 'abc'].map(v => [v, prm(h3, v)]);
  report('form: of 3 fitted nozzles 1 and 3 are taken, and 0, 4, -1, 2.5, nothing and text are refused with the range 1 to 3',
    okN.every((p, i) => p.params && p.params.nozzle === [1, 3][i]) && badN.every(([v, p]) => p.params === undefined && p.bad && p.bad.min === 1 && p.bad.max === 3), canon([okN, badN]));
  const zw = v => { const h = formWith(FOCUS_STATUS(), { vcalZMsPerMm: v }); return h.page('vcalFocusParams()'); };
  report('form: a Z wait of 100 and of 2000 ms per mm is taken (the least and the most), 99 and 2001 are refused',
    zw('100').params && zw('100').params.z_ms_per_mm === 100 && zw('2000').params && zw('2000').params.z_ms_per_mm === 2000 && !zw('99').params && zw('99').bad && !zw('2001').params && zw('2001').bad, canon([zw('100'), zw('2000'), zw('99'), zw('2001')]));
  const hk = formWith(FOCUS_STATUS());
  const keepBad = [];
  for (const [initial, want] of [['5', '5'], ['8', '8'], ['1', '1'], ['9', '1'], ['0', '1'], ['2.5', '1'], ['abc', '1'], ['', '1'], ['-3', '1']]) {
    hk.els.get('vcalFocusNoz').value = initial;
    hk.page('vcalFocusRender()');
    const got = hk.els.get('vcalFocusNoz').value;
    if (got !== want) keepBad.push(`${JSON.stringify(initial)} -> ${JSON.stringify(got)} (want ${want})`);
  }
  report('form: a render keeps a choice that is a fitted nozzle (5 and 8 of 8) and puts anything else back to nozzle 1 (9, 0, 2.5, text, nothing, -3)', keepBad.length === 0, keepBad.join(' | '));
}
{
  // the monitor
  const h = harness({ focus: () => FOCUS_NOW({ score: 1e-4, seq: 3 }) });
  h.page('vcalSharpToggle()');
  const on = h.els.get('vcalSharpLive').textContent;
  h.page('vcalSharpToggle()');
  const off = h.els.get('vcalSharpLive').textContent;
  report('monitor: the button says «روشن» when on and «خاموش» when off', on === 'پایش تیزی: روشن' && off === 'پایش تیزی: خاموش', `${on} | ${off}`);
  h.page('VCAL.sharpOn = false; VCAL.sharpTimer = setInterval(() => {}, 5000)');
  h.page('vcalSharpToggle()');
  const mine = [...h.clock.timers.values()].filter(t => t.every === 1000).length;
  h.page('vcalSharpToggle()');
  report('monitor: switched on while a timer of it is already running it does not start a second one (never two timers), and off clears that one',
    mine === 0 && h.clock.timers.size === 0, `${mine} ${h.clock.timers.size}`);
  // a tick that finds the monitor off looks at nothing; an answer that arrives after it was switched off is not shown and does not become the maximum
  const ho = harness({ focus: () => FOCUS_NOW({ score: 5e-4, seq: 1 }) });
  await ho.run('vcalSharpTick()');
  report('monitor: a tick while it is off makes no look', ho.camCalls(/^\/focus/).length === 0, `${ho.camCalls(/^\/focus/).length}`);
  let release;
  const gate = new Promise(r => { release = r; });
  const hl = harness({ focus: async () => { await gate; return FOCUS_NOW({ score: 4e-4, seq: 9 }); } });
  hl.page('vcalSharpToggle()');
  await hl.advance(1000);
  hl.page('vcalSharpToggle()');
  release();
  await hl.advance(10);
  report('monitor: the answer of a look that was out when it was switched off is dropped (nothing shown, no maximum kept)', hl.camCalls(/^\/focus/).length === 1 && hl.out('vcalSharpOut') === '' && hl.page('VCAL.sharpMax') === null,
    `${hl.camCalls(/^\/focus/).length} [${hl.out('vcalSharpOut')}] ${hl.page('VCAL.sharpMax')}`);
  // a look that never answers is given up after 5 s, not before and not later
  const hh = harness({ camHook: rec => (rec.path.startsWith('/focus') ? 'hang_abortable' : undefined) });
  hh.page('vcalSharpToggle()');
  await hh.advance(1000);
  const started = hh.camCalls(/^\/focus/).length;
  await hh.advance(4999);
  const early = hh.out('vcalSharpOut');
  await hh.advance(1);
  const late = plain(hh.out('vcalSharpOut'));
  report('monitor: a look that never answers is given up 5000 ms after it started (nothing shown at 4999 ms, the camera-timeout words at 5000 ms)', started === 1 && early === '' && late.includes('جواب نداد'), `${started} [${early}] [${late.slice(0, 80)}]`);
  hh.page('vcalSharpToggle()');
  // the line, from a reading worked out by hand: 1 x 10000 = 1.00, the largest 2.00, 100 x 1e-4 / 2e-4 = 50 %, 77.76 -> 77.8, the frame 12, 3.73 % saturated -> 3.7
  const line = (r, max) => plain(h.page(`vcalSharpFa(${JSON.stringify(r)}, ${max})`));
  const R = Object.assign(clone(FXC.focus_route.response_example), { score: 1e-4, settled: true, mean: 77.76, seq: 12, sat: 0.0373 });
  report('monitor line, exact: score, running maximum, share, settled, brightness, frame and the saturation warning (3.7 %) with its closing sentence',
    line(R, 2e-4) === 'تیزی ۱٫۰۰ · بیشترین تا حالا ۲٫۰۰ (الان ۵۰٪ آن) · عدد جا افتاده · روشنایی ۷۷٫۸ از ۲۵۵ · فریم #۱۲ · ⚠ ۳٫۷٪ پیکسل‌ها اشباع‌اند (نور را کم کنید). امتیاز در ۱۰۰۰۰ ضرب شده و فقط نسبت به بقیه‌ی همین پایش معنی دارد.', line(R, 2e-4));
  const R2 = Object.assign({}, R, { sat: 0.01 }), R3 = Object.assign({}, R, { sat: 0.0099 });
  report('monitor: a saturated share of exactly 1 % is already a warning (۱٫۰٪), 0.99 % is not', line(R2, 2e-4).includes('⚠ ۱٫۰٪ پیکسل‌ها اشباع‌اند') && !line(R3, 2e-4).includes('اشباع'));
  const unknownShare = [line(R, 'null'), line(R, 0), line(R, -1), line(Object.assign({}, R, { score: 'x' }), 2e-4), line(Object.assign({}, R, { score: 0 }), 0)];
  report('monitor: the share of the maximum is «نامعلوم» (never a number, never a ٪) with no maximum, a maximum of 0 or below, a score that is not a number, or a score of 0 against a maximum of 0',
    unknownShare.every(t => t.includes('(الان نامعلوم آن)')), unknownShare.map(t => t.slice(0, 60)).join(' | '));
  report('monitor: a reading that has not settled and one with no «settled» say so in their own words',
    line(Object.assign({}, R, { settled: false }), 2e-4).includes('عدد هنوز جا نیفتاده (تصویر یا Z در حال تغییر است)') && line(Object.assign({}, R, { settled: 'x' }), 2e-4).includes('جا افتادن نامعلوم'));
  // the live line of a run
  const live = x => plain(h.page(`vcalFocusLiveFa(${JSON.stringify(x)})`));
  const L1 = live({ stage: 'scan', nozzle: 1, z_mm: 4.5, score: 1e-4, sat: 0.0373 }), L2 = live({ stage: 'scan', nozzle: 1, z_mm: 4.5, score: 1e-4, sat: 0.0099 });
  report('live line: a saturated share of 3.73 % is warned as ۳٫۷٪, 0.99 % is not', L1.includes('⚠ ۳٫۷٪ پیکسل‌ها اشباع‌اند') && !L2.includes('اشباع'), L1);
}

// ---------------- round 2: whole runs on the twin at the edges of the window ----------------
{
  // A nozzle hand-set 1.5 mm under home: the window cannot go 2 mm up (that is above home), so its top is one step under home, 0.25 mm.
  // Hand-derived: top = max(1.5 - 2, 0.25) = 0.25, bottom = 1.5 + 0.5 = 2.0, 8 depths, 10 Z moves. The score is a tent with its peak at 1.0 mm:
  // 2.5, 3.0, 3.5, 4.0, 3.5, 3.0 (x 1e-4) at 0.25, 0.50, 0.75, 1.00, 1.25, 1.50, so the two falls under 90 % of the best (3.6) come at 1.25 and 1.50.
  const peakAt1 = z => (4e-4 - 2e-4 * Math.abs(z - 1.0));
  const { h, sess } = focusRig({ status: FOCUS_STATUS({ z: { z_1: 150, z_2: 0, z_3: 0 } }), sess: { zRef: 1.5, raise: [], score: peakAt1, verifyScore: 4e-4 } });
  const r = await h.run('vcalFocus()');
  const zs = h.ofKind('api').map(c => c.path).filter(p => p.includes('nozzle=1'));
  const want = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.0].map(mm => `/api/head/z-to?nozzle=1&mm=${mm.toFixed(4)}`);
  report('a nozzle hand-set 1.5 mm under home: the first move is up to 0.25 mm (never above home), then 0.5, 0.75, 1.0, 1.25, 1.5, and back to the peak 1.0; the run ends ok',
    r === true && canon(zs) === canon(want) && h.errors.length === 0, `${r} ${zs.map(x => x.replace('/api/head/z-to?nozzle=1&mm=', '')).join(' ')} :: ${ftext(h).slice(0, 200)}`);
  report('... its confirm says the window is 0.25 to 2.00 mm under home, 1.25 mm above the hand-set depth and 0.50 below it',
    (h.confirms[0] || '').includes('از ۰٫۲۵ تا ۲٫۰۰ mm زیر خانه (۱٫۲۵ mm بالاتر و ۰٫۵۰ mm پایین‌تر از عمق شما'), (h.confirms[0] || '').slice(0, 400));
}
{
  // an estimate asked deeper than anything scanned is held to the deepest depth: 5.75, and the page takes a return to exactly that
  const { h, sess } = focusRig({ sess: { estimate: 7.0 } });
  const r = await h.run('vcalFocus()');
  const zs = h.ofKind('api').map(c => c.path).filter(p => p.includes('nozzle=1'));
  report('an estimate at exactly the deepest depth scanned (5.75, the service held 7.00 to it) is a legal return: the last Z is 5.75 and the run ends ok', r === true && zs[zs.length - 1] === '/api/head/z-to?nozzle=1&mm=5.7500', `${r} ${zs[zs.length - 1]}`);
}

// ======================================= the card's markup =======================================
{
  const start = html.indexOf('<div class="card" id="vcalCard">');
  const stop = html.indexOf('<!-- Left: Calibration Live Stream', start);
  const card = start >= 0 && stop > start ? html.slice(start, stop) : '';
  report('#vcalCard sits right after #nozWizard, before the studio\'s .grid-2', card.length > 0 && html.indexOf('id="nozWizard"') < start
    && /<\/div>\s*(<!--[\s\S]*?-->\s*)?<div class="card" id="vcalCard">/.test(html.slice(html.indexOf('id="nozWizard"'), start + 40)));
  // Which handlers lead to vcalRun: the block's functions, closed over the calls between them.
  const fns = new Map([...block.matchAll(/^(?:async\s+)?function\s+(\w+)\s*\([^)]*\)\s*\{([\s\S]*?)^\}/gm)].map(m => [m[1], m[2]]));
  const leads = new Set(['vcalRun']);
  for (let changed = true; changed;) {
    changed = false;
    for (const [n, body] of fns) if (!leads.has(n) && [...leads].some(l => new RegExp(`\\b${l}\\(`).test(body))) { leads.add(n); changed = true; }
  }
  report('setup: vcalPlate and vcalTipGrid lead to vcalRun; the 🔍 checks, ⏹ and the monitor do not',
    leads.has('vcalPlate') && leads.has('vcalTipGrid') && !leads.has('vcalPlateCheck') && !leads.has('vcalTipCheck') && !leads.has('vcalAbortClick') && !leads.has('vcalSharpToggle'));
  const buttons = [...card.matchAll(/<button\b([^>]*)>/g)].map(m => ({ attrs: m[1], fn: (/onclick="(\w+)\(/.exec(m[1]) || [])[1], motion: /\sdata-motion(\s|=|$)/.test(' ' + m[1]) }));
  const wrong = buttons.filter(b => (b.fn && leads.has(b.fn)) !== b.motion).map(b => b.fn);
  report('in #vcalCard every button that leads to vcalRun carries data-motion, and no other does', buttons.length >= 6 && wrong.length === 0, `${buttons.length} buttons; wrong: ${wrong.join(', ')}`);
  const subs = card.split('<div class="sub"').slice(1);
  const lacking = subs.filter(s => /<button\b[^>]*\sdata-motion/.test(s) && !s.includes('class="warn-note"'));
  report('every .sub with a motion button contains a .warn-note', subs.length >= 2 && lacking.length === 0, `${lacking.length} without`);
  const notes = [...card.matchAll(/<div class="warn-note">([\s\S]*?)<\/div>/g)].map(m => m[1]);
  const words = ['E-Stop تک‌کاناله', 'EDM', 'قفل در محافظ', 'Y1/Y2', 'حد حرکت', 'تأیید نمی‌کنند', 'فرمان توقفی'];
  report('every .warn-note of the card states every residual', notes.length >= 3 && notes.every(n => words.every(w => n.includes(w))),
    notes.map(n => words.filter(w => !n.includes(w)).join('/')).join(' | '));
  report('the ask step\'s «ادامه» (it leads to motion) carries data-motion; «لغو» does not', block.includes('data-motion onclick="vcalAnswer(true)"') && !/data-motion onclick="vcalAnswer\(false\)"/.test(block));
  report('the Z wait cannot be set under 100 ms/mm in the form', /id="vcalZMsPerMm"[^>]*\smin="100"/.test(card));
  report('#vcalAbort is not a motion button and says it stops nothing that moves', /<button class="btn" id="vcalAbort" onclick="vcalAbortClick\(\)">/.test(card) && card.includes('حرکتی که فرستاده شده را متوقف نمی‌کند'));
  const fieldNotes = [...card.matchAll(/<label class="field">([\s\S]*?)<\/label>/g)].filter(m => !m[1].includes('class="note"'));
  report('every field of the card has its one-line note', fieldNotes.length === 0);
  report('setup: vcalAxes leads to vcalRun; «ثبت آفست‌ها در فایل نازل‌ها» (vcalAxesAccept) and the nozzle list do not',
    leads.has('vcalAxes') && !leads.has('vcalAxesAccept') && !leads.has('vcalB3Render') && !leads.has('vcalB3Tick') && !leads.has('vcalApplyOffsets'));
  const b3 = (/<div class="sub" id="vcalB3">([\s\S]*?)<div class="stack">/.exec(card) || ['', ''])[1];
  report('block 3\'s markup: the nozzle list, the focus window (0.25 to 1 mm, 0.5 by default), one motion button for vcalAxes, its warn-note, the output and the table',
    b3.includes('<span class="row" id="vcalNozList"></span>') && /<input id="vcalFocusWin" type="number" min="0.25" max="1" step="0.25" value="0.5"/.test(b3)
      && (b3.match(/<button\b/g) || []).length === 1 && /<button data-motion data-vcal-run class="btn btn-primary" onclick="vcalAxes\(\)">/.test(b3)
      && b3.includes('class="warn-note"') && b3.includes('id="vcalB3Out"') && b3.includes('<table id="vcalB3Table"></table>'));
  const b3note = (/<div class="warn-note">([\s\S]*?)<\/div>/.exec(b3) || ['', ''])[1];
  report('block 3\'s warn-note says a later nozzle is lowered from the file\'s offset before its tip is seen, that the jog is made with a nozzle down, and that an ok result is written and lowers those nozzles on its own',
    ['پیش از آن‌که نوکش دیده شود', 'کنار دوربین پایین می‌رود', 'در حالی که آن نازل پایین است با جوگ', 'خودکار در فایل نازل‌ها نوشته می‌شوند', 'خودش تا همان عمق پایین می‌برد'].every(w => b3note.includes(w)));
  report('the R wait sits with the Z wait (0 to 10 ms per step, 0.3 by default)', /<input id="vcalRMsPerStep" type="number" min="0" max="10" step="0.05" value="0.3"/.test(card));
  report('the calibration tab redraws the nozzle list when it opens; boot draws it too', /if \(name === 'calib'\) \{[^\n]*vcalB3Render\(\);/.test(code)
    && /async function vcalBoot\(\) \{\n\s+vcalB1Envelope\(\);\n\s+vcalB2Envelope\(\);\n\s+vcalB3Render\(\);/.test(block));
  report('the card\'s comment states the residuals', /<!--[\s\S]*?single-channel E-stop that needs a person[\s\S]*?EDM[\s\S]*?guard[\s\S]*?travel limit[\s\S]*?racking undetected[\s\S]*?106r[\s\S]*?-->\s*<div class="card" id="vcalCard">/.test(html));
}

// ================================== part 3: the whole page boots ==================================
// The page's one inline script, unchanged, in a vm (as in test_page_stop.mjs), with a server and a
// camera service that answer at once.
// boot.hold(r): a request of this page's server left unanswered until release() - a routine in flight.
async function bootPage(gantryCfg, camera, boot = {}) {
  const held = [];
  const clock = { now: 9_000_000, timers: new Map(), nextId: 1 };
  const requests = [];
  const errors = [];
  const element = name => {
    const store = new Map();
    const kids = new Map();
    // innerHTML and textContent share one content, as in a DOM: a write through either replaces it (see harness()).
    return new Proxy(function () {}, {
      get(t, p) {
        if (p === Symbol.toPrimitive) return () => '';
        if (p === Symbol.iterator) return function* () {};
        if (typeof p === 'symbol' || p === 'then') return undefined;
        if (p === 'innerHTML') return store.has('__markup') ? store.get('__markup') : '';
        if (p === 'textContent' || p === 'innerText') return store.has('__markup') ? textOf(store.get('__markup')) : '';
        if (store.has(p)) return store.get(p);
        if (p === 'value') return '';
        if (p === 'checked' || p === 'disabled' || p === 'hidden') return false;
        if (p === 'length') return 0;
        if (!kids.has(p)) kids.set(p, element(`${name}.${String(p)}`));
        return kids.get(p);
      },
      set(t, p, v) {
        if (p === 'innerHTML') store.set('__markup', v === null || v === undefined ? '' : String(v));
        else if (p === 'textContent' || p === 'innerText') store.set('__markup', escText(v === null || v === undefined ? '' : v));
        else store.set(p, v);
        return true;
      },
      apply() { return element(`${name}()`); },
    });
  };
  const byId = new Map();
  const document = element('document');
  document.hidden = false;
  document.getElementById = id => { if (!byId.has(id)) byId.set(id, element(`#${id}`)); return byId.get(id); };
  const state = Object.assign(baseStatus(), { gantry_cfg: gantryCfg, server_started: 'boot-1' });
  const fetch = async (url, opts) => {
    url = String(url);
    opts = opts || {};
    const m = /^https?:\/\/([^/]+)(.*)$/.exec(url);
    const r = { method: (opts.method || 'GET').toUpperCase(), origin: m ? m[1] : 'localhost:8080', path: m ? m[2] : url, body: opts.body, at: clock.now };
    requests.push(r);
    if (r.origin === 'localhost:8082') {
      if (r.path === '/api/v2/cal/active' && camera) return { ok: true, status: 200, json: async () => clone(camera) };
      // C8: boot.history (rows, or a function of the request) answers the history; boot.nozzleCenter the badge's poll.
      if (r.path.startsWith('/api/v2/cal/history') && camera) {
        const rows = typeof boot.history === 'function' ? boot.history(r) : (boot.history || []);
        return { ok: true, status: 200, json: async () => ({ ok: true, kind: null, rows: clone(rows) }) };
      }
      if (r.path === '/api/vision/nozzle-center') {
        const nc = boot.nozzleCenter === undefined ? { detected: false } : (typeof boot.nozzleCenter === 'function' ? boot.nozzleCenter(r) : boot.nozzleCenter);
        return { ok: true, status: 200, json: async () => clone(nc) };
      }
      throw new TypeError('Failed to fetch');
    }
    // boot.answer(r): a body for this request instead of the state (the calibration file, say).
    if (boot.answer) { const a = boot.answer(r); if (a !== undefined) return { ok: true, status: 200, json: async () => clone(a), text: async () => JSON.stringify(a) }; }
    const answer = () => ({ ok: true, status: 200, json: async () => clone(state), text: async () => JSON.stringify(state) });
    if (boot.hold && boot.hold(r)) return new Promise(res => held.push(() => res(answer())));
    return answer();
  };
  const sandbox = {
    document, fetch,
    setTimeout: (fn, ms, ...a) => { const id = clock.nextId++; clock.timers.set(id, { due: clock.now + Math.max(0, +ms || 0), fn, a, every: 0 }); return id; },
    setInterval: (fn, ms, ...a) => { const id = clock.nextId++; const every = Math.max(1, +ms || 0); clock.timers.set(id, { due: clock.now + every, fn, a, every }); return id; },
    clearTimeout: id => clock.timers.delete(id), clearInterval: id => clock.timers.delete(id),
    performance: { now: () => clock.now },
    localStorage: { getItem: () => null, setItem() {}, removeItem() {} },
    location: { reload() { errors.push(new Error('the page reloaded itself')); } },
    confirm: () => true, alert: () => {}, prompt: () => null,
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
  try {
    new vm.Script(code, { filename: pagePath, lineOffset }).runInContext(ctx);
  } catch (e) { errors.push(e); }
  await settle();
  await advance(50);
  return { requests, errors, page: expr => vm.runInContext(expr, ctx), advance, settle, state, release: () => held.splice(0).forEach(f => f()), off: () => process.off('unhandledRejection', onRejection) };
}
const bridgePosts = p => p.requests.filter(r => r.method === 'POST' && r.path.startsWith('/api/topcam/cal')).map(r => `${r.path} ${r.body}`);
{
  const both = activeAnswer(['top_plate', 'bottom_map']);
  const p1 = await bootPage({ cam_xx: null, bcam_xx: null }, both);
  report('boot, the server has neither camera scale: both bridges are posted from cal/active',
    JSON.stringify(bridgePosts(p1)) === JSON.stringify([`/api/topcam/cal ${JSON.stringify(CAM_PREVIEW)}`, `/api/topcam/cal?cam=bottom ${JSON.stringify(BCAM_PREVIEW)}`]),
    JSON.stringify(bridgePosts(p1)));
  report('boot: no page error', p1.errors.length === 0, p1.errors.map(e => (e && e.message) || String(e)).join(' | '));
  p1.off();
  const p2 = await bootPage({ cam_xx: 50, cam_xy: 0, cam_yx: 0, cam_yy: 50, bcam_xx: null }, both);
  report('boot, the server has the top scale already: only the bottom bridge is posted', JSON.stringify(bridgePosts(p2)) === JSON.stringify([`/api/topcam/cal?cam=bottom ${JSON.stringify(BCAM_PREVIEW)}`]),
    JSON.stringify(bridgePosts(p2)));
  p2.off();
  const p3 = await bootPage({ cam_xx: 50, bcam_xx: 20 }, both);
  report('boot, the server has both scales: no bridge is posted (never overwritten at boot)', bridgePosts(p3).length === 0, JSON.stringify(bridgePosts(p3)));
  p3.off();
  const p4 = await bootPage({ cam_xx: null, bcam_xx: null }, null);
  report('boot, camera service offline: nothing posted, no page error', bridgePosts(p4).length === 0 && p4.errors.length === 0, p4.errors.map(e => e.message).join(' | '));
  // The nozzle-centre poll pauses while a plan runs.
  p4.page("globalThis.event = { target: document.getElementById('tabButton') }");
  p4.page("setTab('calib')");
  await p4.advance(2000);
  const nc = () => p4.requests.filter(r => r.path === '/api/vision/nozzle-center').length;
  const before = nc();
  p4.page('VCAL.busy = true');
  await p4.advance(4000);
  const during = nc() - before;
  p4.page('VCAL.busy = false');
  await p4.advance(2000);
  report('the nozzle-centre poll sends nothing while a plan runs, and goes on after', before >= 3 && during === 0 && nc() - before >= 3, `${before} before, ${during} during, ${nc() - before} after`);
  // Switching to the calibration tab reads cal/active; not while a plan runs.
  const ca = () => p4.requests.filter(r => r.path === '/api/v2/cal/active').length;
  const c0 = ca();
  p4.page("setTab('calib')");
  await p4.settle();
  const c1 = ca();
  p4.page("VCAL.busy = true; setTab('calib')");
  await p4.settle();
  report('the calibration tab reads cal/active when opened, but not while a plan runs', c1 === c0 + 1 && ca() === c1, `${c0} -> ${c1} -> ${ca()}`);
  // The runner and the older wizards do not start beside a plan. Their guards' own effect is what is
  // checked: the toast, prepareRun / handStepOnce never entered, and no request to the server - a
  // runner that started and then failed in prepareRun (as it does in this booted page) would leave
  // autoRunning false too.
  p4.page('components.push({ ref: "R1", x: 10, y: 10, rot: 0, pkg: "0603", status: "pending" })');
  p4.page(`globalThis.__toasts = []; globalThis.__entered = [];
    { const f = showToast; showToast = t => { __toasts.push(String(t)); return f(t); }; }
    { const f = prepareRun; prepareRun = (...a) => { __entered.push('prepareRun'); return f(...a); }; }
    { const f = handStepOnce; handStepOnce = (...a) => { __entered.push('handStepOnce'); return f(...a); }; }`);
  const toServer = n => p4.requests.slice(n).filter(r => r.origin === 'localhost:8080' && r.path.startsWith('/api/'));
  const VBUSY = 'برنامه‌ی کالیبراسیون 0201 در حال اجراست';
  let n0 = p4.requests.length;
  await p4.page('startAutoJob()');
  await p4.settle();
  report('the runner does not start while a plan runs: its toast, prepareRun never entered, nothing sent', p4.page('autoRunning') === false
    && p4.page('__entered.length') === 0 && p4.page('__toasts.some(t => t.includes(' + JSON.stringify(VBUSY) + '))') && toServer(n0).length === 0,
    `${p4.page('JSON.stringify(__entered)')}, ${toServer(n0).length} requests`);
  p4.page('__toasts.length = 0');
  n0 = p4.requests.length;
  await p4.page('stepAutoJob()');
  await p4.settle();
  report('a hand step does not start while a plan runs: its toast, handStepOnce never entered, nothing sent', p4.page('handStep') === null
    && p4.page('__entered.length') === 0 && p4.page('__toasts.some(t => t.includes(' + JSON.stringify(VBUSY) + '))') && toServer(n0).length === 0,
    `${p4.page('JSON.stringify(__entered)')}, ${toServer(n0).length} requests`);
  report('the older wizards refuse while a plan runs', p4.page('wizReady()') === false);
  // Every routine of this page that moves the machine by itself goes through pageMotion, so none of
  // them starts beside a plan: nothing reaches the server or the camera service, and a toast says why.
  const ROUTINES = ['motionRepeatTest', 'run4PointRunoutTest', 'goToMarker', 'calibrateTopCam', 'centerOnMark', 'recoverDatumFromMark', 'findFid(0)',
    'readFiducials()', 'gotoSelected', 'goPark', 'pressReset', 'homeOnSwitches', 'moveToBottomCam', 'autoCenterAi', 'wizBottomCal', 'wizImprint', 'wizNozzleOverBottom(2)',
    'zHomeBoard()', 'allZUpMaster()',
    // Added by the merge with the production-cycle track: its Z timing measurement (a Z lift down and up, run by the server as a
    // sequence) is a routine of this page in the same sense as the head reset, so it goes through pageMotion too.
    'zTimingMeasure()',
    // Added by production-cycle plan step 19: the production card's start (a self-moving routine of this page, run by the server).
    'prdStart()'];
  const leaked = [];
  for (const call of ROUTINES) {
    const expr = call.includes('(') ? call : call + '()';
    p4.page('__toasts.length = 0');
    const n1 = p4.requests.length;
    // Not awaited: a routine that did start may wait on time this test does not advance, and is then
    // reported as still running rather than hanging the test.
    let v = 'still running';
    try { Promise.resolve(p4.page(expr)).then(x => { v = x; }, e => { v = e; }); } catch (e) { v = e; }
    await p4.settle();
    const sent = p4.requests.slice(n1).filter(r => r.path.startsWith('/api/'));
    if (v !== false || sent.length || !p4.page('__toasts.some(t => t.includes(' + JSON.stringify(VBUSY) + '))')) leaked.push(`${call}: ${String(v)}, ${sent.map(r => r.path).join(' ')}`);
  }
  report(`none of the page's ${ROUTINES.length} self-moving routines starts while a plan runs (pageMotion): false, nothing sent, a toast`, leaked.length === 0, leaked.join(' | '));
  p4.page('VCAL.busy = false');
  const n2 = p4.requests.length;
  await p4.page('startAutoJob()');
  await p4.page('stepAutoJob()');
  await p4.settle();
  report('positive control: with no plan running the runner and a hand step do enter prepareRun / handStepOnce', p4.page('__entered.includes("prepareRun") && __entered.includes("handStepOnce")'),
    `${p4.page('JSON.stringify(__entered)')}, ${p4.requests.length - n2} requests`);
  p4.page('stopAutoJob()');
  p4.off();
}
{
  // A routine in flight in the booted page (a park the server has not answered yet): a plan does not
  // begin beside it, and does once it has ended.
  const p5 = await bootPage({ cam_xx: 50, bcam_xx: 20 }, activeAnswer([]), { hold: r => r.path === '/api/park' });
  p5.page("document.getElementById('vcalHalf').value = '2'; document.getElementById('vcalZMsPerMm').value = '100'");
  p5.page('globalThis.__park = goPark()');
  await p5.settle();
  report('setup: the park is in flight and registered', p5.requests.some(r => r.path === '/api/park') && p5.page('PAGE_MOTION.size') === 1);
  const n0 = p5.requests.length;
  const r = await p5.page('vcalTipGrid()');
  await p5.settle();
  const out = String(p5.page("document.getElementById('vcalB2Out').innerHTML"));
  report('booted page: a plan clicked during a park is refused, naming the park, with nothing sent', r === false && p5.requests.slice(n0).length === 0
    && out.includes('پارک') && out.includes('برنامه شروع نشد'), out.slice(0, 160));
  p5.release();
  await p5.settle();
  await p5.page('__park');
  report('booted page: the park ended, the routine is unregistered', p5.page('PAGE_MOTION.size') === 0);
  report('booted page: no page error', p5.errors.length === 0, p5.errors.map(e => (e && e.message) || String(e)).join(' | '));
  p5.off();
}
{
  // The older wizard and the hand calibration, in the nozzle_1 frame (plan0201 section 2; the page
  // code is e19cbcf's): the imprint is top_link, never nozzle 1's offset; with nozzle 1 centred over
  // the bottom camera the centre is where the gantry stands and nozzle 1 stays at 0, 0; nozzle n's
  // offset is the centre minus where the gantry stands with n centred. The centring loop itself
  // (centerWith) is test_page_stop.mjs's; here it reports centred at once.
  const file = { offset_frame: 'nozzle_1', bottom_camera_center: { x_mm: 120, y_mm: 60, set_by_operator: true },
    nozzles: { 1: { id: 1, offset_x_mm: 0, offset_y_mm: 0, calibrated: true, focus_z_steps: 230 }, 2: { id: 2, offset_x_mm: -20, offset_y_mm: 0.1, calibrated: true } } };
  const p = await bootPage({ cam_xx: 50, cam_xy: 0, cam_yx: 0, cam_yy: 50, bcam_xx: 20, bcam_xy: 0, bcam_yx: 0, bcam_yy: 20 }, activeAnswer([]),
    { answer: r => (r.path === '/api/calibration/get' ? clone(file) : undefined) });
  const posts = path => p.requests.filter(r => r.method === 'POST' && r.path === path).map(r => JSON.parse(r.body));
  const run = async expr => {
    let fin = false;
    Promise.resolve(p.page(expr)).then(() => { fin = true; }, e => { fin = true; p.errors.push(e); });
    for (let k = 0; k < 40 && !fin; k++) await p.advance(250);
    return fin;
  };
  p.page('centerWith = async () => true');
  p.state.x = 130.5; p.state.y = 70.25;
  p.page('wiz.press = { x: 100, y: 50 }; wiz.off1 = null');
  const f1 = await run('wizImprint()');
  const imp = posts('/api/calibration/apply-offsets');
  report('old wizard, step 1 (the imprint): one apply-offsets with the frame and top_link only (gantry - press point); no nozzle offset, nothing saved whole',
    f1 && imp.length === 1 && canon(Object.keys(imp[0]).sort()) === '["offset_frame","top_link"]' && imp[0].offset_frame === 'nozzle_1' && imp[0].top_link.x_mm === 30.5
      && imp[0].top_link.y_mm === 20.25 && posts('/api/calibration/save').length === 0, canon(imp));
  p.state.x = 120.4; p.state.y = 59.7;
  const f2 = await run('wizNozzleOverBottom(1)');
  const s1 = posts('/api/calibration/save');
  report('old wizard, step 2b (nozzle 1 over the bottom camera): the centre is where the gantry stands; nozzle 1 stays 0, 0 and nozzle 2 as it was',
    f2 && s1.length === 1 && canon(s1[0].bottom_camera_center) === canon({ x_mm: 120.4, y_mm: 59.7, set_by_operator: true }) && s1[0].offset_frame === 'nozzle_1'
      && s1[0].nozzles['1'].offset_x_mm === 0 && s1[0].nozzles['1'].offset_y_mm === 0 && s1[0].nozzles['2'].offset_x_mm === -20 && s1[0].nozzles['2'].offset_y_mm === 0.1, canon(s1));
  p.state.x = 140.25; p.state.y = 59.8;
  const f3 = await run('wizNozzleOverBottom(2)');
  const s2 = posts('/api/calibration/save');
  report('old wizard, step 3 (nozzle 2): it starts at the centre - its offset, and its offset is the centre - where it is centred; the centre and nozzle 1 unchanged',
    f3 && p.requests.some(r => r.path === '/api/moveto?x=140.000&y=59.900') && s2.length === 2 && s2[1].nozzles['2'].offset_x_mm === -20.25 && s2[1].nozzles['2'].offset_y_mm === 0.2
      && canon(s2[1].bottom_camera_center) === canon(file.bottom_camera_center) && s2[1].nozzles['1'].offset_x_mm === 0 && s2[1].nozzles['1'].offset_y_mm === 0, canon(s2[1]));
  p.page("document.getElementById('calibNozSelect').value = '1'; bottomCamNozzle = 1");
  p.state.x = 121.111; p.state.y = 58.888;
  const f4 = await run('saveCurrentCalibration()');
  const s3 = posts('/api/calibration/save');
  report('hand calibration, nozzle 1 («ذخیره»): the centre moves to where the gantry stands; nozzle 1 stays 0, 0 and nozzle 2 as it was',
    f4 && s3.length === 3 && canon(s3[2].bottom_camera_center) === canon({ x_mm: 121.111, y_mm: 58.888, set_by_operator: true }) && s3[2].nozzles['1'].offset_x_mm === 0
      && s3[2].nozzles['1'].offset_y_mm === 0 && s3[2].nozzles['2'].offset_x_mm === -20 && s3[2].nozzles['2'].offset_y_mm === 0.1, canon(s3[2]));
  p.page("document.getElementById('calibNozSelect').value = '2'; bottomCamNozzle = 2");
  p.state.x = 140.5; p.state.y = 59.95;
  const f5 = await run('saveCurrentCalibration()');
  const s4 = posts('/api/calibration/save');
  report('hand calibration, nozzle 2: its offset is the centre - where the gantry stands; the centre and nozzle 1 unchanged',
    f5 && s4.length === 4 && s4[3].nozzles['2'].offset_x_mm === -20.5 && s4[3].nozzles['2'].offset_y_mm === 0.05 && canon(s4[3].bottom_camera_center) === canon(file.bottom_camera_center)
      && s4[3].nozzles['1'].offset_x_mm === 0 && s4[3].nozzles['1'].offset_y_mm === 0, canon(s4[3]));
  // The four-point phase (production-cycle plan step 4) travels with the save, for the selected nozzle only: the page's table copy holds it,
  // and the body posts it beside wobble_um. A null is posted as null, so a test that found no direction clears the file's old phase. A nozzle
  // with no phase field on the page posts none. The save still refuses unless the selected nozzle is the one on the bottom camera.
  // The B3 axis session's angle, which the file holds for nozzle 2: a save carries it back unchanged, and the four-point phase is a separate field.
  file.nozzles[2].wobble_phase_deg = 25;
  p.page("calibData = { offset_frame: 'nozzle_1', nozzles: { 2: { id: 2, wobble_um: 14.1, runout_phase_deg: 40 } } }");
  p.page("document.getElementById('calibNozSelect').value = '2'; bottomCamNozzle = 2");
  p.state.x = 140.5; p.state.y = 59.95;
  const f6 = await run('saveCurrentCalibration()');
  await p.settle();   // the table reload that the save starts must finish before the page's copy is set again
  const s5 = posts('/api/calibration/save');
  report('the four-point phase of the selected nozzle is saved with its wobble: the posted nozzle 2 carries runout_phase_deg 40 and wobble_um 14.1, and the file\'s B3 angle (wobble_phase_deg 25) comes back unchanged',
    f6 && s5.length === 5 && s5[4].nozzles['2'].runout_phase_deg === 40 && s5[4].nozzles['2'].wobble_um === 14.1 && s5[4].nozzles['2'].wobble_phase_deg === 25,
    canon(s5[4] && s5[4].nozzles));
  p.page("calibData = { offset_frame: 'nozzle_1', nozzles: { 2: { id: 2, wobble_um: null, runout_phase_deg: null } } }");
  p.page("document.getElementById('calibNozSelect').value = '2'; bottomCamNozzle = 2");
  p.state.x = 140.5; p.state.y = 59.95;
  const f7 = await run('saveCurrentCalibration()');
  await p.settle();
  const s6 = posts('/api/calibration/save');
  report('a null phase on the page is posted as null: a test that found no direction clears the file\'s old phase',
    f7 && s6.length === 6 && s6[5].nozzles['2'].runout_phase_deg === null, canon(s6[5] && s6[5].nozzles));
  p.page("calibData = { offset_frame: 'nozzle_1', nozzles: { 2: { id: 2, wobble_um: 14.1 } } }");
  p.page("document.getElementById('calibNozSelect').value = '2'; bottomCamNozzle = 2");
  p.state.x = 140.5; p.state.y = 59.95;
  const f8 = await run('saveCurrentCalibration()');
  await p.settle();
  const s7 = posts('/api/calibration/save');
  report('a page with no phase field for the nozzle posts no runout phase, and the file\'s B3 angle is posted as the file has it',
    f8 && s7.length === 7 && !('runout_phase_deg' in s7[6].nozzles['2']) && s7[6].nozzles['2'].wobble_phase_deg === 25 && s7[6].nozzles['2'].wobble_um === 14.1, canon(s7[6] && s7[6].nozzles));
  // The page's copy holds a B3 angle for nozzle 2 (99) and a phase for nozzle 4 (77). Neither belongs to this save: the file's own B3 angle (25)
  // comes back for nozzle 2, and nozzle 4 takes no phase from the page.
  p.page("calibData = { offset_frame: 'nozzle_1', nozzles: { 2: { id: 2, wobble_um: 14.1, runout_phase_deg: 40, wobble_phase_deg: 99 }, 4: { id: 4, runout_phase_deg: 77 } } }");
  p.page("document.getElementById('calibNozSelect').value = '2'; bottomCamNozzle = 2");
  p.state.x = 140.5; p.state.y = 59.95;
  const fB = await run('saveCurrentCalibration()');
  await p.settle();
  const sB = posts('/api/calibration/save');
  // The file holds nozzles 1 and 2 only, so the save must not add a nozzle 4 from the page's copy (its phase 77).
  report('a save writes the file\'s B3 angle for nozzle 2 (25), not the page\'s copy (99), and takes no phase from the page for nozzle 4 (77), which the file does not hold',
    fB && sB.length === 8 && sB[7].nozzles['2'].wobble_phase_deg === 25 && sB[7].nozzles['2'].runout_phase_deg === 40
      && !('4' in sB[7].nozzles), canon(sB[7] && sB[7].nozzles));
  // The result line when a nozzle is selected: a stored phase is shown with the caveat of a test's result line; none is said when there is none.
  p.page("calibData = { nozzles: { 3: { wobble_um: 14.1, runout_phase_deg: 40 }, 4: { wobble_um: 9, runout_phase_deg: null }, 5: { wobble_um: null, runout_phase_deg: 12 }, 6: { wobble_um: 9, wobble_phase_deg: 70 } } }");
  p.page("document.getElementById('calibNozSelect').value = '3'; onCalibNozzleChange()");
  const sel3 = String(p.page("document.getElementById('wobbleResult').textContent"));
  p.page("document.getElementById('calibNozSelect').value = '4'; onCalibNozzleChange()");
  const sel4 = String(p.page("document.getElementById('wobbleResult').textContent"));
  p.page("document.getElementById('calibNozSelect').value = '5'; onCalibNozzleChange()");
  const sel5 = String(p.page("document.getElementById('wobbleResult').textContent"));
  report('selecting a nozzle shows its stored phase with the caveat of a test result, and says nothing of a phase when none is stored',
    sel3 === 'لنگی شفت: 14.1 µm · فاز: 40.0° (فریم تصویر دوربین تأیید نشده؛ ثبت‌شده، به چرخش اعمال نمی‌شود)' && sel4 === 'لنگی شفت: 9 µm'
    && sel5 === 'لنگی شفت: اندازه‌گیری نشده', JSON.stringify([sel3, sel4, sel5]));
  p.page("document.getElementById('calibNozSelect').value = '6'; onCalibNozzleChange()");
  const sel6 = String(p.page("document.getElementById('wobbleResult').textContent"));
  report('a B3 angle (wobble_phase_deg) is not shown as the zero-theta phase: a nozzle that holds only that field shows its wobble alone',
    sel6 === 'لنگی شفت: 9 µm', sel6);
  const fnBody = name => (new RegExp(`^async function ${name}\\(([^)]*)\\) \\{([\\s\\S]*?)^\\}`, 'm').exec(code) || ['', '', ''])[2];
  report('nothing after step 1 needs its imprint (wiz.off1), and step 1 sends no nozzle offset', fnBody('wizImprintRun').length > 100 && !/nozzles/.test(fnBody('wizImprintRun'))
    && !fnBody('wizNozzleOverBottomRun').includes('off1') && !fnBody('saveCurrentCalibration').includes('off1') && fnBody('saveCurrentCalibration').length > 100);
  p.page("document.getElementById('vcalNozList').innerHTML = ''; globalThis.event = { target: document.getElementById('tabButton') }; setTab('calib')");
  await p.settle();
  report('opening the calibration tab draws block 3\'s nozzle list', String(p.page("document.getElementById('vcalNozList').innerHTML")).includes('id="vcalNoz1" checked'));
  report('the old wizard and the hand calibration: no page error', p.errors.length === 0, p.errors.map(e => (e && e.message) || String(e)).join(' | '));
  p.off();
}
{
  // The routines' wrappers, read from the text: each is `async function NAME(...) { return
  // pageMotion('NAME', ...) }`, and every code pageMotion is given has its Persian name.
  const codes = [...code.matchAll(/\bpageMotion\('([A-Za-z0-9_]+)'/g)].map(m => m[1]);
  const fa = new Set([...(/const PAGE_MOTION_FA = \{([\s\S]*?)\n\};/.exec(block) || ['', ''])[1].matchAll(/^\s+([A-Za-z0-9_]+):/gm)].map(m => m[1]));
  report('every code given to pageMotion has a Persian name in PAGE_MOTION_FA', codes.length >= 17 && codes.every(c => fa.has(c)), codes.filter(c => !fa.has(c)).join(', '));
  const wrapped = [...code.matchAll(/^async function ([A-Za-z0-9_]+)\(([^)]*)\) \{ return pageMotion\('([A-Za-z0-9_]+)', \(\) => ([A-Za-z0-9_]+)Run\(([^)]*)\)\); \}$/gm)];
  report('each wrapper names itself, calls its own Run with its own arguments, and is followed by that Run', wrapped.length === codes.length && wrapped.every(m => m[1] === m[3] && m[4] === m[1]
    && m[2].replace(/\s/g, '') === m[5].replace(/\s/g, '') && new RegExp(`^async function ${m[1]}Run\\(`, 'm').test(code)), `${wrapped.length} wrappers for ${codes.length} codes`);
  report('nothing in the page calls a Run directly (every way in goes through pageMotion)',
    codes.every(c => [...code.matchAll(new RegExp(`\\b${c}Run\\(`, 'g'))].length === 2), codes.filter(c => [...code.matchAll(new RegExp(`\\b${c}Run\\(`, 'g'))].length !== 2).join(', '));
  report('vcalRun refuses while PAGE_MOTION holds a routine, before session_busy and before anything is sent',
    /if \(autoRunning \|\| stepBusy \|\| handStep\)[^\n]*\n\s+if \(PAGE_MOTION\.size\) \{ vcalReport\(ui, \[visionFa\(\{ reason: 'page_motion'/.test(block));
  report('block 2\'s markup: the half-span field updates the button and the warn-note, whose span is computed', /id="vcalHalf"[^>]*oninput="vcalB2Envelope\(\)"/.test(html)
    && /<span id="vcalB2Env">/.test(html) && /<div class="warn-note">[^<]*<span id="vcalB2Span">/.test(html) && /async function vcalBoot\(\) \{\n\s+vcalB1Envelope\(\);\n\s+vcalB2Envelope\(\);/.test(block));
}
{
  // vcalLoadActive: a caller that arrives while a request is in flight gets that request's answer, and only one
  // request goes out. A fresh request goes out on its own.
  let k = 0, release = null;
  const gate = new Promise(r => { release = r; });
  const h = harness({ active: async () => { const n = ++k; if (n === 1) await gate; return n === 1 ? activeAnswer([]) : activeAnswer(['top_plate']); } });
  const p1 = h.page('vcalLoadActive()');
  const p2 = h.page('vcalLoadActive()');
  await h.settle();
  const requestsWhileHeld = k;
  release();
  const a1 = await p1, a2 = await p2;
  report('two overlapping loads share one request, and the second caller gets the first one\'s answer', requestsWhileHeld === 1 && k === 1 && a1 === a2 && a1.top_plate === null,
    `k ${k}, same ${a1 === a2}`);
  const a3 = await h.page('vcalLoadActive(true)');
  report('a fresh load goes to the camera service on its own, and its answer is the one VCAL.active keeps',
    k === 2 && a3.top_plate !== null && h.page('VCAL.active !== null && VCAL.active.top_plate !== null'), `k ${k}`);
}
{
  // A slower answer to an older request does not replace a newer one: VCAL.active keeps the fresh answer, and the
  // older caller still receives its own.
  let k = 0, release = null;
  const gate = new Promise(r => { release = r; });
  const h = harness({ active: async () => { const n = ++k; if (n === 1) await gate; return n === 1 ? activeAnswer([]) : activeAnswer(['top_plate']); } });
  const older = h.page('vcalLoadActive()');
  await h.settle();
  const newer = await h.page('vcalLoadActive(true)');
  release();
  const olderAnswer = await older;
  report('a slower answer to an older request does not replace a newer one in VCAL.active',
    newer.top_plate !== null && olderAnswer.top_plate === null && h.page('VCAL.active !== null && VCAL.active.top_plate !== null'), `k ${k}`);
}
{
  // A load in flight before a run's finish answers without the record that finish stores (held here for 5 s of fake
  // time). The bridge the finish posts comes from a request made after the finish: the scale posted is the new
  // record's, not the stale answer's.
  let kk = 0;
  const h = harness({
    active: async hh => { kk++; if (kk === 1) { await hh.page('new Promise(r => setTimeout(r, 5000))'); return activeAnswer([]); } return activeAnswer(hh.activeKinds || []); },
  });
  h.page('vcalLoadActive()');
  const r = await h.run('vcalPlate()');
  const posted = h.ofKind('server').filter(c => c.path.startsWith('/api/topcam/cal'));
  report('a load in flight before the finish does not decide the bridge: the scale posted is the new record\'s',
    r === true && posted.length === 1 && JSON.stringify(posted[0].body) === JSON.stringify(CAM_PREVIEW), `${r}, ${posted.length} posted: ${plain(h.out(B1)).slice(0, 160)}`);
}
{
  // The bridge rule is the server's: |det| at least 1, its sign free (a mirrored camera is allowed), and a missing entry refused.
  const hm = harness();
  report('the bridge rule is the server\'s: |det| of the matrix at least 1, sign free (a mirrored camera passes), a missing entry refused',
    hm.page('vcalMatrixOk({ xx: 17.1, xy: 0.2, yx: -0.2, yy: 17.0 })') === true && hm.page('vcalMatrixOk({ xx: 1, xy: 0, yx: 0, yy: -2 })') === true
    && hm.page('vcalMatrixOk({ xx: 1, xy: 0, yx: 0, yy: 0.5 })') === false && hm.page('vcalMatrixOk({ xx: 1, xy: 0, yx: 0, yy: -0.99 })') === false
    && hm.page('vcalMatrixOk({ xx: 1, xy: 0, yx: 0, yy: null })') === false && hm.page('vcalMatrixOk(null)') === false);
}
{
  // An R command of 100000 steps passes the field check; 100001 is refused as r_fields, in either direction.
  const hv = harness();
  const check = steps => hv.page(`vcalValidatePlan(${JSON.stringify(number(steps))}, 0, machineState)`);
  const ok = check([{ op: 'r', nozzle: 1, steps: 100000 }]);
  const over = check([{ op: 'r', nozzle: 1, steps: 100001 }]);
  const under = check([{ op: 'r', nozzle: 1, steps: -100001 }]);
  report('an R command of 100000 steps passes the field check; 100001 either way is refused as r_fields before any confirm',
    ok === null && over !== null && over.reason === 'bad_plan' && over.detail.why === 'r_fields' && under !== null && under.detail.why === 'r_fields',
    `${JSON.stringify(ok)} ${JSON.stringify(over)} ${JSON.stringify(under)}`);
}
{
  // A refusal's text from the server is escaped where it is shown.
  const h = harness({ api: async () => ({ armed: true, error: '<img src=x onerror=alert(1)>', code: 'run_busy' }) });
  const r = await h.run('vcalPlate()');
  const out = h.out(B1);
  report('a refusal\'s text from the server is escaped where it is shown: no tag comes through', r === false && !out.includes('<img') && out.includes('&lt;img src=x onerror=alert(1)&gt;'),
    out.slice(0, 160));
}
{
  // With no gantry configuration the page cannot tell whether the server has a scale, so it posts none at boot.
  const pNo = await bootPage(undefined, activeAnswer(['top_plate', 'bottom_map']));
  report('boot with no gantry configuration: no bridge is posted (the page cannot tell which scales the server has)', bridgePosts(pNo).length === 0,
    JSON.stringify(bridgePosts(pNo)));
  pNo.off();
}
report('the all-Z-up button carries data-motion and calls allZUpMaster, a routine of this page', /<button data-motion class="btn btn-primary" onclick="allZUpMaster\(\)">/.test(html)
  && /<button data-motion class="btn" onclick="zHomeBoard\(\)"/.test(html));

// ============ block 4 and block R (C7): a part on the nozzle, as this page runs it, against a stub camera service ============
// The camera service plans and judges the three part kinds (vision_session.py, camera_service.py). The stub answers them
// the way they do: a plan per kind, a live answer per measure, a finish by disposition. What is tested here is the page's
// share: its form, the R-first order of ⟳, what a reject sends, the release, the target from a component, the live lines,
// the canvas, and the valve call. Persian is compared by vcalN() and by ASCII-safe fragments, never retyped.
const C7_RID = 'r_cal-0123456789abcdef';
const C7_IMAGES = ['0123456789abcdef0123', 'fedcba987654321001ab', '00112233445566778899'];
function c7PartOps(n) {
  const ops = [{ op: 'light', cam: 'lower', state: 1 }, { op: 'moveto', x: 102, y: 80 }, { op: 'z', nozzle: n, mm: 0.25 }, { op: 'wait', ms: 400 }];
  for (let k = 0; k < 3; k++) {
    if (k) ops.push({ op: 'r', nozzle: n, steps: 800 }, { op: 'wait', ms: 540 });
    ops.push({ op: 'measure', what: 'part', cam: 'bottom', frames: 3, nozzle: n, stage: 'view', k });
  }
  return number(ops);
}
function c7TurnsOps(n, s) {
  const ops = [{ op: 'light', cam: 'lower', state: 1 }, { op: 'moveto', x: 102, y: 80 }, { op: 'z', nozzle: n, mm: 0.25 }, { op: 'wait', ms: 400 },
    { op: 'measure', what: 'part', cam: 'bottom', frames: 3, nozzle: n, stage: 'angle', j: 0, cum: 0 }];
  for (let j = 1; j <= 7; j++) {
    ops.push({ op: 'r', nozzle: n, steps: s }, { op: 'wait', ms: 300 + Math.round(0.3 * s) },
      { op: 'measure', what: 'part', cam: 'bottom', frames: 3, nozzle: n, stage: 'angle', j, cum: j * s });
  }
  ops.push({ op: 'r', nozzle: n, steps: -7 * s }, { op: 'wait', ms: 300 + Math.round(0.3 * 7 * s) },
    { op: 'measure', what: 'part', cam: 'bottom', frames: 3, nozzle: n, stage: 'closure', j: null, cum: 0 });
  return number(ops);
}
function c7VerifyOps(part) {
  const ops = [];
  if (part.r_steps) ops.push({ op: 'r', nozzle: part.nozzle, steps: part.r_steps }, { op: 'wait', ms: 300 + Math.round(0.3 * Math.abs(part.r_steps)) });
  ops.push({ op: 'measure', what: 'part', cam: 'bottom', frames: 3, nozzle: part.nozzle, stage: 'verify_rot' });
  const [gx, gy] = part.g0, [ax, ay] = part.gantry_add_mm;
  ops.push({ op: 'moveto', x: round4(gx + ax), y: round4(gy + ay) }, { op: 'wait', ms: 300 },
    { op: 'measure', what: 'part', cam: 'bottom', frames: 3, nozzle: part.nozzle, stage: 'verify_xy' }, { op: 'moveto', x: round4(gx), y: round4(gy) });
  return number(ops);
}
// vision_session's part answer, as camera_service's finish sends it (disposition evidence). A reject carries no correction
// (null), unless the test passes top: a server that sent one anyway, which the page must not show.
function c7Result(o) {
  return Object.assign({
    nozzle: 1, pkg: '0201', r_cal_id: null, k_r: -17.81, k_r_assumed: false, s90_steps: 800, scale_source: 'gantry_commanded',
    r_steps_at_check: 0, rotate_deg_actual: 4.0,
    theta_meas_deg: 3.2, target_deg: 30, v_mm: [0.0021, -0.0008], len_mm: 0.6, wid_mm: 0.3, centre_px: [640.1, 512.0],
    J: [[16.0, 0], [0, 16.0]], g0: [102, 80], gantry_add_mm: [0.00018, -0.00009], r_steps: 180,
    views: [0, 1, 2].map(k => ({ u: 640 + k, v: 512, crop: { x0: 600, y0: 472, w: 80, h: 80 }, frame: { frame_num: 1200 + k, age_ms: 210 } })),
  }, o || {});
}
function c7PartFin(verdict, o, rcal) {
  const ok = verdict === 'ok';
  const result = c7Result(Object.assign({ r_cal_id: rcal ? C7_RID : null }, o.result || {}));
  return Object.assign({
    ok: true, session_id: 's1', kind: 'part', disposition: 'evidence', verdict,
    reason: ok ? null : 'off_axis', detail: ok ? {} : { d: 0.3, lim: 0.25 },
    r_steps: ok ? 180 : null, gantry_add_mm: ok ? [0.00018, -0.00009] : null, rotate_deg_actual: ok ? 4.0 : null, sigma_um: 1.4,
    evidence_ids: { record: ok ? 'pick_verify-0123456789abcdef' : 'pick_reject-0123456789abcdef', images: C7_IMAGES },
    result,
  }, o.top || {});
}
function c7TurnsFin(level) {
  const lv = level || 'ok';
  return { ok: true, session_id: 's1', kind: 'r_cal', record_id: C7_RID, verdict: { level: lv, checks: [] }, activated: lv === 'ok', active: {},
    result: { nozzle: 1, pkg: '0201', k_r: -17.81, angle_rms_deg: 0.04, closure_deg: 0.02, backlash_steps: 3, centre_repeat_um: 0.8, n_turns: 8 },
    images: [], evidence: [] };
}
function c7VerifyFin() {
  return { ok: true, session_id: 's1', kind: 'part_verify', disposition: 'report', verdict: 'report', reason: null, detail: {},
    result: { nozzle: 1, rotate_residual_deg: 0.21, centre_residual_um: 2.4, xy_residual_um: 3.1 } };
}
// The three part kinds for harness(). st.kind, st.ops and st.begins say what was begun. o.rcal: an R record is active from
// the start; o.verdict: the part check's verdict; o.top: extra fields of its answer; o.failAt(op, st): a sample ends the run;
// o.finish(kind, h): an override of a finish that returns something other than undefined.
function c7Stub(o) {
  o = o || {};
  const st = { kind: null, ops: null, begins: [], rcal: !!o.rcal, samples: [] };
  const cfg = {
    inputs: Object.assign({ vcalANoz: '1', vcalATarget: '30', vcalADmax: '0.25', vcalRSteps: '800' }, o.inputs || {}),
    calib: o.calib,
    active: () => Object.assign(activeAnswer([]), { r_cal: st.rcal ? { id: C7_RID, kind: 'r_cal', verified: true, why: null, active: true, verdict: 'ok', result: c7TurnsFin().result } : null }),
    begin: body => {
      st.kind = body.kind;
      st.begins.push(body);
      st.ops = body.kind === 'part' ? c7PartOps(body.params.nozzle)
        : body.kind === 'part_turns' ? c7TurnsOps(body.params.nozzle, body.params.steps) : c7VerifyOps(body.params.part);
      return { ok: true, session_id: 's1', kind: body.kind, cam: 'bottom', stage: 'bootstrap', steps: clone(st.ops),
        next_i: st.ops.findIndex(x => x.op === 'measure'), envelope: { nozzle_down: null, z_unknown: [], z_known: true } };
    },
    sample: i => {
      const op = st.ops[i];
      st.samples.push(i);
      if (o.failAt && o.failAt(op, st)) return { ok: false, reason: 'camera_stale', abort: true, detail: { cam: 'bottom', age: null } };
      return { ok: true, live: { stage: op.stage, k: op.k, j: op.j, u: 640.2, v: 511.8, theta_img_deg: 12.34 } };
    },
    finish: h => {
      if (o.finish) { const r = o.finish(st.kind, h); if (r !== undefined) return r; }
      if (st.kind === 'part_turns') { const lv = o.rcalVerdict || 'ok'; if (lv === 'ok') st.rcal = true; return c7TurnsFin(lv); }
      if (st.kind === 'part') return c7PartFin(o.verdict || 'ok', o, st.rcal);
      return c7VerifyFin();
    },
  };
  return { cfg, st };
}
const C7_KINDS = st => st.begins.map(b => b.kind);

// ---- the form, the nozzle list and the package buttons ----
{
  const h = harness({ calib: { offset_frame: 'nozzle_1', nozzles: { 1: { calibrated: true, focus_z_steps: 1200 }, 2: { calibrated: true },
    3: { calibrated: false, focus_z_steps: 1000 }, 4: { calibrated: true, focus_z_steps: 1100 } } } });
  h.page('vcalPartRender()');
  const sel = h.out('vcalANoz');
  report('block 4: the nozzle list has only the nozzles block 3 calibrated with a focus depth (1 and 4 here)',
    sel.includes('value="1"') && sel.includes('value="4"') && !sel.includes('value="2"') && !sel.includes('value="3"'), sel.slice(0, 200));
  h.page("vcalSetPkg('0402')");
  const dmax = h.page("document.getElementById('vcalADmax').value");
  h.page("vcalSetPkg('9999')");
  report('block 4: a package sets its limit from the axis (0402: 0.35 mm) and an unknown package is ignored',
    h.page('VCAL.partPkg') === '0402' && dmax === '0.35', `${h.page('VCAL.partPkg')} ${dmax}`);
}
{
  // The form is checked here before anything is sent: a target outside ±180, a limit outside 0.01–2 mm, no nozzle.
  const bad = [{ vcalATarget: '200' }, { vcalADmax: '3' }, { vcalANoz: '' }, { vcalATarget: '' }];
  const seen = [];
  for (const inputs of bad) {
    const c = c7Stub({ inputs });
    const h = harness(c.cfg);
    const r = await h.run('vcalPart()');
    seen.push(r === false && h.calls.length === 0 && c.st.begins.length === 0 && h.out('vcalAOut').length > 0);
  }
  report('block 4: a form outside its limits is refused before anything is sent (no begin, no call)', seen.every(Boolean), JSON.stringify(seen));
}
{
  // The R steps must be a whole number from 400 to 1000. A refusal of ⟳ before its R test sends nothing but the active read.
  const c = c7Stub({ inputs: { vcalRSteps: '300' } });
  const h = harness(c.cfg);
  const r = await h.run('vcalPartRotate()');
  const cc = c7Stub({ inputs: { vcalRSteps: '800.5' } });
  const hc = harness(cc.cfg);
  const rc = await hc.run('vcalRCheck()');
  report('block R: a step outside 400–1000 (or not whole) is refused before any move; ⟳ with no verified R scale begins nothing',
    r === false && c.st.begins.length === 0 && h.ofKind('api').length === 0 && rc === false && cc.st.begins.length === 0 && hc.calls.length === 0,
    `${r} ${rc} ${h.ofKind('api').length} ${hc.calls.length}`);
}
{
  // A refused begin (the camera service's own refusal) shows its Persian text, and nothing is sent to the machine.
  for (const b of [{ reason: 'r_cal_missing', detail: { n: 1, why: 'server' } }, { reason: 'part_move_too_large', detail: { why: 'rotation', r_steps: 2000, r_lim: 1700 } }]) {
    const body = Object.assign({ ok: false }, b);
    const h = harness({ inputs: { vcalANoz: '1', vcalATarget: '30', vcalADmax: '0.25' }, begin: () => clone(body) });
    const r = await h.run('vcalPart()');
    report(`block 4: a begin refused with ${b.reason} shows its Persian text, and nothing is sent to the machine`,
      r === false && h.out('vcalAOut') === h.page(`visionFa(${JSON.stringify(body)})`) && h.ofKind('api').length === 0 && h.ofKind('wait').length === 0,
      h.out('vcalAOut').slice(0, 160));
  }
}
// ---- the release, the target from a component, the live line, the canvas ----
{
  // 💨 sends one command, the vacuum of the chosen nozzle off, and nothing else.
  const h = harness({ inputs: { vcalANoz: '1' } });
  const r = await h.run('vcalRelease()');
  const apis = h.ofKind('api').map(c => c.path);
  report('💨: one call, the vacuum of nozzle 1 off, and nothing else is sent (no move, no wait, no camera)',
    r === true && JSON.stringify(apis) === '["/api/head/valve?nozzle=1&type=vacuum&state=0"]' && h.calls.length === 1, `${r} ${JSON.stringify(h.calls.map(c => c.kind))}`);
}
{
  // A silent server is unknown, never done; a refusal is shown escaped; no nozzle chosen sends nothing.
  const hs = harness({ inputs: { vcalANoz: '1' }, api: async () => undefined });
  const rs = await hs.run('vcalRelease()');
  const hr = harness({ inputs: { vcalANoz: '1' }, api: async () => ({ armed: true, error: '<b>x</b>', code: 'run_busy' }) });
  const rr = await hr.run('vcalRelease()');
  const hn = harness({ inputs: { vcalANoz: '' } });
  const rn = await hn.run('vcalRelease()');
  report('💨: a silent answer is said to be unknown (false); a refusal is shown escaped; no nozzle sends nothing',
    rs === false && hs.out('vcalAOut').includes('معلوم نیست') && rr === false && hr.out('vcalAOut').includes('&lt;b&gt;x&lt;/b&gt;') && !hr.out('vcalAOut').includes('<b>')
    && rn === false && hn.calls.length === 0, `${rs} ${rr} ${rn} ${hs.out('vcalAOut').slice(0, 80)}`);
}
{
  // While a plan of this page runs, 💨 is refused: a part let go in the middle of its moves would drop.
  const h = harness({ inputs: { vcalANoz: '1' } });
  h.page('VCAL.busy = true');
  const r = await h.run('vcalRelease()');
  report('💨 while a plan of this page runs: refused, and no valve command is sent', r === false && h.calls.length === 0 && h.out('vcalAOut').includes('در حال اجراست'), h.out('vcalAOut').slice(0, 120));
}
{
  // 💨 asks the held-part confirm for its nozzle first (plan step 21 review): a refused confirm sends no valve command and says the vacuum was not closed.
  const hk = harness({ inputs: { vcalANoz: '1' } });
  hk.page('prdHeldAnswer = false');
  const rk = await hk.run('vcalRelease()');
  const hy = harness({ inputs: { vcalANoz: '1' } });
  const ry = await hy.run('vcalRelease()');
  const askK = hk.page('JSON.stringify(prdHeldAsk)'), askY = hy.page('JSON.stringify(prdHeldAsk)');
  report('💨 asks the held-part confirm for its nozzle (vacuum_off) before it sends; a refused confirm sends no valve command and says the vacuum was not closed',
    rk === false && hk.ofKind('api').length === 0 && hk.calls.length === 0 && hk.out('vcalAOut').includes('بسته نشد') && askK === '[[1,"vacuum_off"]]'
    && ry === true && askY === '[[1,"vacuum_off"]]' && hy.ofKind('api').length === 1, `${rk} ${ry} ${askK} ${askY} ${hk.out('vcalAOut').slice(0, 100)}`);
}
{
  // The target from the selected component: the board angle through the flips, plus the fiducial's rotation, wrapped to ±180.
  const target = (comp, idx, sx, sy, fid) => {
    const hh = harness();
    hh.page(`components = ${JSON.stringify(comp)}; selectedIdx = ${idx}; selectedCopy = 0; flipSx = () => ${sx}; flipSy = () => ${sy}; fidFor = () => (${fid})`);
    const ok = hh.page('vcalTargetFromComponent()');
    return { ok, value: hh.page("document.getElementById('vcalATarget').value"), out: plain(hh.out('vcalAOut')) };
  };
  const a = target([{ ref: 'R1', rot: 30 }], 0, 1, 1, 'null');
  const b = target([{ ref: 'R1', rot: 30 }], 0, -1, 1, 'null');
  const c = target([{ ref: 'R1', rot: 30 }], 0, 1, -1, 'null');
  const d = target([{ ref: 'R1', rot: 30 }], 0, 1, 1, '({ theta_deg: 10 })');
  const e = target([{ ref: 'R1', rot: 170 }], 0, 1, 1, '({ theta_deg: 20 })');
  const f = target([{ ref: 'R1', rot: 30 }], -1, 1, 1, 'null');
  const g = target([{ ref: 'R1', rot: '' }], 0, 1, 1, 'null');
  report('vcalTargetFromComponent: the board angle through the flips (30, mirrored 150, flipped -30), plus the fiducial (40), wrapped to ±180 (-170)',
    a.ok && a.value === '30' && b.value === '150' && c.value === '-30' && d.value === '40' && e.value === '-170',
    JSON.stringify([a, b, c, d, e].map(x => x.value)));
  report('vcalTargetFromComponent: nothing selected, or no angle: refused, the target left as it was', f.ok === false && g.ok === false && f.value === '' && g.value === ''
    && f.out.includes('اول قطعه') && g.out.includes('اول قطعه'), `${f.value}|${g.value}`);
}
{
  // The live line of the part kinds: the view number of three, the turn's angle of eight, the closure, the two verify stages.
  const h = harness();
  const line = h.page(`vcalLiveFa('part', ${JSON.stringify({ stage: 'view', k: 1, u: 640.2, v: 511.8, theta_img_deg: 12.34 })})`);
  const turn = h.page(`vcalLiveFa('part_turns', ${JSON.stringify({ stage: 'angle', j: 2 })})`);
  const clos = h.page(`vcalLiveFa('part_turns', ${JSON.stringify({ stage: 'closure', j: null })})`);
  const rot = h.page(`vcalLiveFa('part_verify', ${JSON.stringify({ stage: 'verify_rot' })})`);
  const xy = h.page(`vcalLiveFa('part_verify', ${JSON.stringify({ stage: 'verify_xy' })})`);
  report('the part live lines: view 2 of 3 with the pixel and the image angle; turn angle 3 of 8; the closure; the two verify stages',
    line.includes(`نمای ${h.page('vcalN(2)')} از ۳`) && line.includes(h.page('vcalN(640.2, 1)')) && line.includes(h.page('vcalN(12.34, 2, true)'))
    && turn.includes(`${h.page('vcalN(3)')} از ۸`) && clos.includes('بستن حلقه') && rot.includes('بعد از چرخش اصلاح') && xy.includes('بعد از حرکت گانتری'),
    [line, turn, clos, rot, xy].join(' | '));
}
{
  // The canvas: drawn from the stored crop, once, in the page's tokens; no tokens, nothing drawn and nothing fetched.
  const IMAGE_STUB = `Image = function () { var self = this; self.onload = null; Object.defineProperty(self, 'src', {
    set: function (v) { __imgs.push(v); Promise.resolve().then(function () { if (self.onload) self.onload(); }); }, get: function () { return ''; } }); };`;
  const draw = async (h, verdict) => {
    h.page(IMAGE_STUB);
    h.page('__imgs = []');
    h.page(`vcalPartDraw(${JSON.stringify(c7Result())}, ${JSON.stringify({ verdict, evidence_ids: { images: C7_IMAGES } })})`);
    await h.settle();
    return h.draws.filter(d => d.set === 'strokeStyle').map(d => d.value);
  };
  const h1 = harness();
  const okStyles = await draw(h1, 'ok');
  report('the canvas: the crop of the middle view, drawn once from this page\'s camera service, in the ok, target (warn) and accent tokens',
    h1.page('__imgs.length') === 1 && h1.page('__imgs[0]') === `${CAM}/api/evidence/image/${C7_IMAGES[1]}`
    && h1.draws.some(d => d.call === 'drawImage') && okStyles.includes(TOKENS['--ok']) && okStyles.includes(TOKENS['--warn']) && okStyles.includes(TOKENS['--accent']),
    JSON.stringify(okStyles));
  const h2 = harness();
  const badStyles = await draw(h2, 'reject');
  report('the canvas outlines a rejected part in the bad token, never the ok one', badStyles.includes(TOKENS['--bad']) && !badStyles.includes(TOKENS['--ok']), JSON.stringify(badStyles));
  const h3 = harness({ noComputedStyle: true });
  await draw(h3, 'ok');
  report('the canvas with no page tokens: nothing drawn and no image fetched', h3.draws.length === 0 && h3.page('__imgs.length') === 0, `${h3.draws.length}`);
}
// ---- the part check, ⟳ and ↔ ----
{
  // ⟳ with no verified R scale: the R test first, then a fresh part check (which carries the new record), then part_verify.
  const c = c7Stub({});
  const h = harness(c.cfg);
  const r = await h.run('vcalPartRotate()');
  const order = C7_KINDS(c.st);
  report('⟳ with no verified R scale begins part_turns, then a fresh part check, then part_verify, in that order',
    r === true && JSON.stringify(order) === '["part_turns","part","part_verify"]', `${r} ${order.join(',')} ${h.errors.map(e => e.message).join(' | ')}`);
  report('⟳: the part check begins with the form (nozzle, package, target, limit, executor page), after the R test',
    JSON.stringify(c.st.begins[1].params) === '{"nozzle":1,"pkg":"0201","target_deg":30,"d_max_mm":0.25,"executor":"page"}', JSON.stringify(c.st.begins[1].params));
  const pv = c.st.begins[2] && c.st.begins[2].params.part;
  report('⟳: part_verify gets the part the check measured: its R steps, its gantry add, and the R record it was measured with',
    !!pv && pv.r_steps === 180 && JSON.stringify(pv.gantry_add_mm) === '[0.00018,-0.00009]' && pv.r_cal_id === C7_RID, JSON.stringify(pv));
}
{
  // A part check that says ok: its correction is shown, and the part is kept for the next turn (lastPart). A factory R figure is named.
  const c = c7Stub({ rcal: true, result: { k_r_assumed: true } });
  const h = harness(c.cfg);
  const r = await h.run('vcalPart()');
  const out = plain(h.out('vcalAOut'));
  report('an ok part check shows its correction and keeps the part for the next turn; a factory R figure is named as such',
    r === true && out.includes('اصلاح:') && out.includes('عدد کارخانه') && h.page('VCAL.lastPart.nozzle') === 1 && h.page('VCAL.lastPart.result.r_steps') === 180,
    out.slice(0, 220));
}
{
  // ⟳ with a verified R scale: no R test; one part check; then part_verify.
  const c = c7Stub({ rcal: true });
  const h = harness(c.cfg);
  const r = await h.run('vcalPartRotate()');
  const order = C7_KINDS(c.st);
  report('⟳ with a verified R scale begins no R test: one part check, then part_verify', r === true && JSON.stringify(order) === '["part","part_verify"]', `${r} ${order.join(',')}`);
}
{
  // A part check that says reject: no part_verify, no correction shown, and no part kept, even if the answer carried numbers.
  const c = c7Stub({ rcal: true, verdict: 'reject', top: { r_steps: 180, gantry_add_mm: [0.00018, -0.00009], rotate_deg_actual: 4.0 } });
  const h = harness(c.cfg);
  const r = await h.run('vcalPartRotate()');
  const out = plain(h.out('vcalAOut'));
  report('a reject: ⟳ sends no part_verify and returns false; the page shows the reason and no correction; no part is kept',
    r === false && JSON.stringify(C7_KINDS(c.st)) === '["part"]' && out.includes('رد شد') && !out.includes('اصلاح:') && !out.includes('گانتری X')
    && h.page('VCAL.lastPart') === null, out.slice(0, 200));
}
{
  // A part check that a camera refusal ends at view 2: the second turn is not sent, the session is cancelled, nothing after it.
  const c = c7Stub({ rcal: true, failAt: (op) => op.stage === 'view' && op.k === 1 });
  const h = harness(c.cfg);
  const r = await h.run('vcalPart()');
  const turns = h.ofKind('api').filter(x => /^\/api\/head\/r\?/.test(x.path)).length;
  report('a part check ended by the camera at view 2: one turn sent, not two; the session cancelled; nothing after it; no part kept',
    r === false && turns === 1 && h.nothingAfterCancel() && h.page('VCAL.lastPart') === null, `${r} turns=${turns}`);
}
{
  // ↔: the XY test needs a turn of this nozzle first; after one, it repeats the gantry move with no rotation.
  const c = c7Stub({ rcal: true });
  const h = harness(c.cfg);
  const early = await h.run('vcalPartXY()');
  report('↔ before any turn of this nozzle: refused with the reason, nothing sent', early === false && c.st.begins.length === 0 && plain(h.out('vcalAOut')).includes('آزمون XY بعد از یک چرخش'),
    plain(h.out('vcalAOut')).slice(0, 120));
  await h.run('vcalPartRotate()');
  const xy = await h.run('vcalPartXY()');
  const last = c.st.begins[c.st.begins.length - 1];
  // C7 review: the angle is the turn's own (4 deg here), not 0: the server predicts the centre from the angle the part is at.
  report('↔ after a turn: part_verify again, with 0 R steps and the turn\'s own angle (4 deg), and the same gantry add',
    xy === true && last.kind === 'part_verify' && last.params.part.r_steps === 0 && last.params.part.rotate_deg_actual === 4
    && JSON.stringify(last.params.part.gantry_add_mm) === '[0.00018,-0.00009]', JSON.stringify(last && last.params.part));
}
{
  // The page's own report of part_verify: the residuals against the page's tolerances, and that nothing was stored.
  const c = c7Stub({ rcal: true });
  const h = harness(c.cfg);
  await h.run('vcalPartRotate()');
  const out = plain(h.out('vcalAOut'));
  report('part_verify is a report: the page says so, stores nothing (no calibration or apply call), and keeps the turn for ↔',
    out.includes('گزارش است') && h.ofKind('server').every(x => !/apply|calibration/.test(x.path)) && h.page('VCAL.lastVerify') !== null,
    out.slice(0, 200));
}
// ---- C7 review: the ⟳ order, the R test that did not activate, the factory figure, the release, the 20 deg ↔, the R note ----
{
  // Two ⟳ in a row: the first turn uses its check up, so the second measures the part again before it turns it.
  const c = c7Stub({ rcal: true });
  const h = harness(c.cfg);
  const r1 = await h.run('vcalPartRotate()');
  const r2 = await h.run('vcalPartRotate()');
  const order = C7_KINDS(c.st);
  report('⟳ twice with a verified R scale: the second press measures the part again before it turns it (part, part_verify, part, part_verify)',
    r1 === true && r2 === true && JSON.stringify(order) === '["part","part_verify","part","part_verify"]', `${r1} ${r2} ${order.join(',')} ${h.errors.map(e => e.message).join(' | ')}`);
}
for (const lv of ['warn', 'fail']) {
  // An R test stored but not activated (a warn or a fail): ⟳ begins only that test, returns false, sends no turn and no
  // part_verify, says the record did not activate, and keeps no part.
  const c = c7Stub({ rcalVerdict: lv });
  const h = harness(c.cfg);
  const r = await h.run('vcalPartRotate()');
  const out = plain(h.out('vcalAOut'));
  report(`an R test that says ${lv} (stored, not active): ⟳ begins only that test, returns false, sends no turn, and says so; no part kept`,
    r === false && JSON.stringify(C7_KINDS(c.st)) === '["part_turns"]' && out.includes('فعال نشد') && h.page('VCAL.lastPart') === null,
    `${r} ${C7_KINDS(c.st).join(',')} ${out.slice(0, 120)}`);
}
{
  // A factory-figure check (k_r_assumed, no R measured) then ⟳ with the R test failing to activate: the R test runs first, and
  // the check is not turned.
  const c = c7Stub({ result: { k_r_assumed: true }, rcalVerdict: 'warn' });
  const h = harness(c.cfg);
  const p = await h.run('vcalPart()');
  const r = await h.run('vcalPartRotate()');
  report('a factory-figure check, then ⟳ with a warn R test: the R test begins, nothing is turned, and the check is not used',
    p === true && r === false && JSON.stringify(C7_KINDS(c.st)) === '["part","part_turns"]' && h.page('VCAL.lastPart') === null,
    `${p} ${r} ${C7_KINDS(c.st).join(',')}`);
}
{
  // A factory-figure check kept while R is verified: ⟳ still measures again, because that check's R direction is not measured.
  const c = c7Stub({ rcal: true, result: { k_r_assumed: true } });
  const h = harness(c.cfg);
  await h.run('vcalPart()');
  const r = await h.run('vcalPartRotate()');
  report('a factory-figure check kept with a verified R: ⟳ measures the part again before it turns it',
    r === true && JSON.stringify(C7_KINDS(c.st)) === '["part","part","part_verify"]', `${r} ${C7_KINDS(c.st).join(',')}`);
}
{
  // 💨 after a check: the part may be off the nozzle, so the next ⟳ measures it again and turns nothing on the old check.
  const c = c7Stub({ rcal: true });
  const h = harness(c.cfg);
  await h.run('vcalPart()');
  const rel = await h.run('vcalRelease()');
  const r = await h.run('vcalPartRotate()');
  const order = C7_KINDS(c.st);
  report('💨 after a check: the next ⟳ measures the part again first (part, part, part_verify)',
    rel === true && r === true && JSON.stringify(order) === '["part","part","part_verify"]', `${rel} ${r} ${order.join(',')}`);
}
{
  // ↔ after a 20 deg turn: the XY test repeats with that turn's own angle (20 deg), no R steps, and the turn's gantry add.
  const c = c7Stub({ rcal: true, result: { r_steps: 356, rotate_deg_actual: 20 } });
  const h = harness(c.cfg);
  await h.run('vcalPartRotate()');
  const xy = await h.run('vcalPartXY()');
  const last = c.st.begins[c.st.begins.length - 1];
  report('↔ after a 20 deg turn: part_verify with 20 deg, 0 R steps and the same gantry add',
    xy === true && last.kind === 'part_verify' && last.params.part.rotate_deg_actual === 20 && last.params.part.r_steps === 0
    && JSON.stringify(last.params.part.gantry_add_mm) === '[0.00018,-0.00009]', JSON.stringify(last && last.params.part));
}
{
  // The R note's two figures follow the steps field: the steps, and seven moves of them back. An unreadable field shows a dash.
  const c = c7Stub({});
  const h = harness(c.cfg);
  h.page("document.getElementById('vcalRSteps').value = '500'");
  h.page('vcalRNoteRender()');
  const s500 = h.page("document.getElementById('vcalRNoteSteps').textContent");
  const b500 = h.page("document.getElementById('vcalRNoteBack').textContent");
  report('block R note at 500 steps: 500, and 3500 back, in Persian digits',
    s500 === h.page("faNum('500')") && b500 === h.page("faNum('3500')") && s500 !== '500', `${s500} ${b500}`);
  h.page("document.getElementById('vcalRSteps').value = 'x'");
  h.page('vcalRNoteRender()');
  report('block R note with an unreadable step count: a dash in both figures, not a number',
    h.page("document.getElementById('vcalRNoteSteps').textContent") === '—' && h.page("document.getElementById('vcalRNoteBack').textContent") === '—');
}
{
  // The C7 refusals and reject texts, by their ASCII-safe fragments and the figures from vcalN.
  const c = c7Stub({});
  const h = harness(c.cfg);
  const num = s => plain(h.page(`vcalN(${s})`));
  const rPose = plain(h.page(`VISION_FA.pose_mismatch({ why: 'r', n: 1, r_now: 5200, r_at_check: 4400 })`));
  report('pose_mismatch why r: names the R angle now and at the check, and says nothing turned',
    rPose.includes('چیزی نچرخید') && rPose.includes(num(5200)) && rPose.includes(num(4400)), rPose.slice(0, 160));
  const rPoseNull = plain(h.page(`VISION_FA.pose_mismatch({ why: 'r', n: 1, r_now: null, r_at_check: 4400 })`));
  report('pose_mismatch why r with no R angle read: the angle is unknown, not printed as null', rPoseNull.includes('نامعلوم') && !/null/.test(rPoseNull), rPoseNull.slice(0, 160));
  const turnTxt = plain(h.page(`VISION_FA.r_cal_missing({ n: 1, why: 'turn' })`));
  const srvTxt = plain(h.page(`VISION_FA.r_cal_missing({ n: 1, why: 'server' })`));
  report('r_cal_missing why turn: the R record is not active, and nothing moved; why server: the R test has not run',
    turnTxt.includes('فعال نیست') && turnTxt.includes('هیچ حرکتی') && !turnTxt.includes('آزمون R هنوز')
    && srvTxt.includes('آزمون R هنوز') && !srvTxt.includes('فعال نیست'), `${turnTxt.slice(0, 80)} | ${srvTxt.slice(0, 80)}`);
  const inCheck = plain(h.page(`VISION_FA.part_move_too_large({ why: 'rotation', r_steps: 2000, r_lim: 1700, in_check: true })`));
  const refused = plain(h.page(`VISION_FA.part_move_too_large({ why: 'rotation', r_steps: 2000, r_lim: 1700 })`));
  report('part_move_too_large in the check: the part is rejected and no correction shown, with the figures',
    inCheck.includes('پس قطعه رد شد') && !inCheck.includes('هیچ حرکتی شروع نشد') && inCheck.includes(num(2000)) && inCheck.includes(num(1700)), inCheck.slice(0, 160));
  report('part_move_too_large as a refusal of part_verify: no motion started, and the part is not called rejected',
    refused.includes('هیچ حرکتی شروع نشد') && !refused.includes('پس قطعه رد شد') && refused.includes(num(2000)), refused.slice(0, 160));
}
// ---- the markup of blocks 4 and R ----
{
  const a0 = html.indexOf('<div class="sub" id="vcalA">'), r0 = html.indexOf('<div class="sub" id="vcalR">');
  const adv = html.indexOf('<details class="adv">', r0);
  const markup = a0 >= 0 && r0 > a0 && adv > r0 ? html.slice(a0, adv) : '';
  const btns = [...markup.matchAll(/<button\b([^>]*)>/g)].map(m => ({ fn: (/onclick="(\w+)\(/.exec(m[1]) || [])[1], motion: /\sdata-motion(\s|=|$)/.test(' ' + m[1]) }));
  const runs = ['vcalPart', 'vcalPartRotate', 'vcalPartXY', 'vcalRCheck'];
  const free = ['vcalRelease', 'vcalTargetFromComponent', 'vcalSetPkg'];
  report('blocks 4 and R: the four run buttons carry data-motion; 💨, «از قطعه‌ی انتخاب‌شده» and the package buttons do not',
    markup.length > 0 && runs.every(f => btns.some(b => b.fn === f && b.motion))
    && free.every(f => btns.some(b => b.fn === f) && btns.filter(b => b.fn === f).every(b => !b.motion)), JSON.stringify(btns));
  const rNote = /<div class="warn-note">([\s\S]*?)<\/div>/.exec(html.slice(r0));
  report('block R: its warn-note carries the racking (Y1/Y2), EDM and E-Stop residuals',
    !!rNote && rNote[1].includes('Y1/Y2') && rNote[1].includes('EDM') && rNote[1].includes('E-Stop'), rNote ? rNote[1].slice(0, 80) : 'no note');
}

// =========================== C8 (0201 plan): the history, the rollback, the honesty fixes ===========================
// Persian text is compared with the ZWNJ marks dropped on both sides, so a page written with or without them matches.
const txt = s => String(s).replace(/<[^>]*>/g, '').replace(/‌/g, '');
const nzw = s => String(s).replace(/‌/g, '');
const has = (s, want) => txt(s).includes(txt(want));
const histRow = (id, kind, verdict, active, key = 'KEY') => ({ id, kind, verdict, created_utc: '2026-10-20T09:00:00Z', key_fa: key, active });
// ---- the text: the labels, the motion markers, the card, the docs and the comments ----
{
  report('C8: the reticle says 1.6x magnification (640 / 400) and the assumed 3.75 µm/px; the page no longer says 2.5x or زوم دیجیتال',
    !html.includes('2.5x') && !html.includes('زوم دیجیتال') && nzw(html).includes('بزرگنمایی ۱٫۶× + رتیکل') && nzw(html).includes('(مقیاس فرضی ۳٫۷۵)'));
  const named = ['Micro Tip', 'Precision Tip', 'Multi-Cup'].filter(s => html.includes(s));
  report('C8: no tip type the server did not send is named in the page (no Micro Tip, Precision Tip or Multi-Cup)', named.length === 0, named.join(', '));
  const motionButtons = [
    ['wizImprint', /<button data-motion class="btn" onclick="wizImprint\(\)">/],
    ['wizBottomCal', /<button data-motion class="btn" onclick="wizBottomCal\(\)">/],
    ['AI Center', /<button data-motion class="btn" onclick="autoCenterAi\(\)"/],
    ['the matrix\'s «کالیبره»', /<button data-motion class="btn btn-xs" onclick="selectNozzleForCalib\(\$\{i\}\)">/],
  ];
  report('C8: the four buttons that start a routine of this page (wizImprint, wizBottomCal, AI Center, the matrix\'s «کالیبره») carry data-motion',
    motionButtons.every(([, re]) => re.test(html)), motionButtons.filter(([, re]) => !re.test(html)).map(([n]) => n).join(', '));
  report('C8: the nozzle-centre badge names its figures\' scale as assumed (3.75 µm/px) in both of its labels, and «تایید شده» is gone',
    nzw(html).includes("'زیر ۱۵ µm (مقیاس فرضی ۳٫۷۵)'") && nzw(html).includes('`انحراف بالا (${drFa}µm، مقیاس فرضی ۳٫۷۵)`') && !html.includes('تایید شده (< 15'));
  report('C8: the badge\'s under-15 label is neutral (var(--dim)), not green, and its high figure is written in Persian digits (faNum)',
    /زیر ۱۵ µm \(مقیاس فرضی ۳٫۷۵\)';\s*badge\.style\.borderColor = 'var\(--dim\)';\s*badge\.style\.color = 'var\(--dim\)';/.test(html)
    && /const drFa = faNum\(dr\)\.replace\('\.', '٫'\);/.test(html));
  // The history card: a closed details inside #vcalCard, read when it is opened, with one button that only reads.
  const cardAt = html.indexOf('<div class="card" id="vcalCard">');
  const cardHtml = cardAt >= 0 ? html.slice(cardAt, html.indexOf('<!-- Left: Calibration Live Stream', cardAt)) : '';
  const hAt = cardHtml.indexOf('<details class="adv" id="vcalHistDet"');
  const hEnd = hAt >= 0 ? cardHtml.indexOf('</details>', hAt) : -1;
  const histMarkup = hAt >= 0 && hEnd > hAt ? cardHtml.slice(hAt, hEnd) : '';
  const histBtns = [...histMarkup.matchAll(/<button\b([^>]*)>/g)].map(m => m[1]);
  report('C8: the history is a closed details in #vcalCard, read when it is opened (ontoggle), with one button that only reads: no data-motion',
    histMarkup.length > 0 && /^<details class="adv" id="vcalHistDet" ontoggle="if \(this\.open\) vcalHistLoad\(\);">/.test(histMarkup)
    && histBtns.length === 1 && histBtns[0].includes('onclick="vcalHistLoad()"') && !histBtns[0].includes('data-motion'), JSON.stringify(histBtns));
  const doc = readFileSync(join(root, 'docs', 'camera-integration.md'), 'utf8');
  report('C8 docs: the .tup scales are 16.1, 29.2 and 36.3 µm/px with their rotations; no 0.036 or 0.016 mm/px figure is left',
    doc.includes('16.1 µm/px for Mark (proper rotation)') && doc.includes('29.2 µm/px for xz (proper rotation)') && doc.includes('36.3 µm/px for xz0 (mirrored, det < 0)')
    && !/0\.0(16|36) mm\/px/.test(doc) && !doc.includes('≈ 0.036'));
  const docFlat = doc.replace(/\s+/g, ' ');
  report('C8 docs: the .tup scales are described as computed from the matrix entries tup.rs asserts, not as checked against them',
    docFlat.includes('computed from the matrix entries that the tests in `smt-migration/src/tup.rs` assert') && !doc.includes('checked against the values in'));
  report('C8 docs: the history is described as the 500 newest records (what the camera service answers in one request), not as every record',
    docFlat.includes('lists the 500 newest records, newest first') && !docFlat.includes('lists every record'));
  report('C8 docs: the journal is said to have no event for an activation, and the page log is said to record it',
    docFlat.includes('the journal has no event for an activation') && docFlat.includes('The page\'s job log records each activation'));
  report('C8 docs: the calibration-records section is there under its heading, before the dependencies',
    /^## Vision-calibration records, the nozzle frame, and the routine order \(0201 plan, C8\)$/m.test(doc)
    && doc.indexOf('## Vision-calibration records') < doc.indexOf('## Dependencies / order of work'));
  report('C8: camera_service.py says the crop is shown at a 1.6x magnification (640 / 400), and no line of it says 2.5x',
    csText.includes('a 1.6x magnification (640 / 400).') && !csText.includes('2.5x'));
  // Every block the change adds or edits that moves the machine or changes what a move uses restates the standing
  // residuals: the activation and bridge paths, the offsets write, the history's actions and loader, the confirm texts,
  // and AI Center's jog (which moves at the assumed scale).
  const c8Blocks = ['vcalActivate', 'vcalBridgeClick', 'vcalChangeRefusal', 'vcalActivateText', 'vcalActivateNote',
    'vcalAxesAccept', 'vcalHistOpen', 'vcalHistHtml', 'vcalHistLoad', 'autoCenterAiRun'];
  const c8Lacking = c8Blocks.map(name => {
    const c = commentFor(name);
    if (c === null) return `${name}: no comment`;
    const miss = RESIDUAL_WORDS_C6.filter(w => !c.includes(w));
    return miss.length ? `${name}: ${miss.join('/')}` : null;
  }).filter(Boolean);
  report('C8: the comments above the C8 blocks and the activation, offsets, history and AI Center paths state every standing residual', c8Lacking.length === 0, c8Lacking.join(' | '));
  const aiC = commentFor('autoCenterAiRun') || '';
  report('C8: AI Center\'s comment says its jog is at the assumed 3.75 µm/px scale, which is not measured on this machine',
    /3\.75 µm\/px/.test(aiC) && /never been measured/.test(aiC));
  const SAFE = readFileSync(join(root, 'docs', 'SAFETY-RESIDUALS.md'), 'utf8');
  const sAt = SAFE.indexOf('## 2026-10-21 (0201 plan, commit C8)');
  const sRest = sAt >= 0 ? SAFE.slice(sAt + 5) : '';
  const sNext = sRest.search(/\n## /);
  const entry8 = sAt >= 0 ? (sNext < 0 ? sRest : sRest.slice(0, sNext)) : '';
  const entryWords = ['single-channel', 'needs a person', 'EDM', 'guard interlock', 'travel limit', 'racking', 'acknowledge', '106r'];
  report('C8: SAFETY-RESIDUALS.md has its dated entry for commit C8, with the standing residuals, what was not verified, and the plan\'s no-entry note as a deviation',
    sAt >= 0 && ['**What changed.**', '**Residuals, as built.**', '**What this is not.**', '**Tests:**', '**Not verified.**'].every(s => entry8.includes(s))
    && entryWords.every(w => entry8.includes(w)) && entry8.includes('no entry'), entryWords.filter(w => !entry8.includes(w)).join('/'));
  // What the entry must say about this change's own moves, its limits and its gaps.
  const entryClaims = ['AI Center', '3.75 µm/px', 'refused after its own activation', 'leaves the record active', 'job log',
    'no journal event', 'another window of this page', 'the 500 newest', 'owner decision', 'Activation is recorded in the page'];
  const missingClaims = entryClaims.filter(w => !entry8.includes(w));
  report('C8: the entry states the AI Center jog at the assumed scale, the partial state, the job-log line, the journal gap and the window limit',
    missingClaims.length === 0, missingClaims.join(' / '));
  report('C8: the entry names no local lock path or other machine-local path', !/\/tmp\/|ps-suite\.lock/.test(entry8), (entry8.match(/\/tmp\/\S*/) || [''])[0]);
  report('C8: the entry\'s bridge deviation says only the runner check is new, and its fail-record deviation says «↩» had no verdict check',
    entry8.includes('the runner check is new to it') && entry8.includes('«↩» had no verdict check before this commit'));
}
// ---- the date of a stored record: Persian, and the Gregorian date in Persian digits where the browser has no Persian calendar ----
{
  const h = harness();
  const d = h.page(`vcalDateFa('2026-10-20T12:00:00Z')`);
  report('C8: a stored time reads as a Persian date with the month name and the time (۱۴۰۵, مهر)', typeof d === 'string' && d.includes('۱۴۰۵') && has(d, 'مهر') && /[۰-۹]{2}:[۰-۹]{2}/.test(d), String(d));
  report('C8: vcalDateFa is null for text that is no time, and for nothing', h.page(`vcalDateFa('nope') === null && vcalDateFa(null) === null && vcalDateFa(undefined) === null`));
  h.page('Intl.DateTimeFormat = function () { throw new RangeError("no persian calendar"); }');
  const g = new Date(Date.parse('2026-10-20T12:00:00Z'));
  const pd = s => s.replace(/\d/g, x => '۰۱۲۳۴۵۶۷۸۹'[+x]);
  const want = pd(`${g.getFullYear()}-${String(g.getMonth() + 1).padStart(2, '0')}-${String(g.getDate()).padStart(2, '0')}`);
  const got = h.page(`vcalDateFa('2026-10-20T12:00:00Z')`);
  report('C8: the defensive fallback, where Intl throws, is the Gregorian date in Persian digits (no throw out of vcalDateFa)', got === want, `${got} vs ${want}`);
}
// ---- the history's table: every field of an answer is escaped; only a record that may be activated gets «فعال کن» ----
{
  const h = harness();
  const hostile = { id: '<img src=x onerror=alert(1)>', kind: '<script>alert(1)</script>', verdict: '<i>warn</i>', created_utc: '<b onmouseover=alert(1)>', key_fa: '<img src=x>', active: false };
  const t = h.page(`vcalHistHtml(${JSON.stringify([hostile])})`);
  report('C8 history: a hostile field of an answer is escaped in every column, and an unknown verdict reads as unknown, not as rejected',
    !/<(img|script|i|b)[\s>]/.test(t) && t.includes('&lt;img') && t.includes('&lt;script&gt;') && has(t, 'نامعلوم') && !t.includes('⛔') && !t.includes('onclick'), t.slice(-240));
  const shape = r => {
    const t = h.page(`vcalHistHtml(${JSON.stringify([r])})`);
    return { t, act: (t.match(/vcalActivate\(/g) || []).length, axes: (t.match(/vcalAxesAccept\(/g) || []).length, never: has(t, 'هرگز فعال نمی‌شود'), active: t.includes('● فعال') };
  };
  const cases = [
    ['top ok, not active', histRow(RID_TOP, 'top_plate', 'ok', false), { act: 1, axes: 0, never: false, active: false }],
    ['bottom warn, not active', histRow(RID_BOT, 'bottom_map', 'warn', false), { act: 1, axes: 0, never: false, active: false }],
    ['top ok, active', histRow(RID_TOP, 'top_plate', 'ok', true), { act: 0, axes: 0, never: false, active: true }],
    ['top fail', histRow(RID_TOP, 'top_plate', 'fail', false), { act: 0, axes: 0, never: true, active: false }],
    ['nozzle_axes ok, not active', histRow(RID_AX, 'nozzle_axes', 'ok', false), { act: 1, axes: 1, never: false, active: false }],
    ['nozzle_axes warn, active', histRow(RID_AX, 'nozzle_axes', 'warn', true), { act: 0, axes: 1, never: false, active: true }],
    ['nozzle_axes fail', histRow(RID_AX, 'nozzle_axes', 'fail', false), { act: 0, axes: 0, never: true, active: false }],
    ['r_cal ok', histRow('r_cal-0123456789abcdef', 'r_cal', 'ok', false), { act: 1, axes: 0, never: false, active: false }],
    ['no verdict', histRow(RID_TOP, 'top_plate', null, false), { act: 0, axes: 0, never: false, active: false, unknown: true }],
    ['a kind this page does not know', histRow('zz_kind-0123456789abcdef', 'zz_kind', 'ok', false), { act: 0, axes: 0, never: false, active: false }],
    ['a record id that is not one', histRow('../../x', 'top_plate', 'ok', false), { act: 0, axes: 0, never: false, active: false }],
  ];
  const badRows = cases.filter(([, r, want]) => {
    const s = shape(r);
    return s.act !== want.act || s.axes !== want.axes || s.never !== want.never || s.active !== want.active || (want.unknown && !has(s.t, 'نامعلوم'));
  }).map(([name]) => name);
  report('C8 history: per row, «فعال کن» only for an ok or warn record not active; «↩» for a nozzle_axes ok or warn record; nothing for a fail; ● فعال on the active one',
    badRows.length === 0, badRows.join(' | '));
  report('C8 history: «فعال کن» names the record id, its kind and its level, and the history\'s own result line',
    shape(histRow(RID_BOT, 'bottom_map', 'warn', false)).t.includes(`onclick="vcalActivate('${RID_BOT}', 'bottom_map', 'warn', 'vcalHistOut')"`));
  report('C8 history: «↩» names the nozzle_axes record and the history\'s own result line',
    shape(histRow(RID_AX, 'nozzle_axes', 'ok', false)).t.includes(`onclick="vcalAxesAccept('${RID_AX}', 'vcalHistOut')"`));
}
// ---- the history's load: the rows, the count, the empty, offline and older-camera answers, and a stale answer ----
{
  const rows = [histRow(RID_TOP, 'top_plate', 'ok', true, 'FIRST-KEY'), histRow(RID_BOT, 'bottom_map', 'warn', false, 'SECOND-KEY')];
  const h = harness({ history: () => ({ ok: true, kind: null, rows }) });
  await h.run('vcalHistLoad()');
  const tbl = h.out('vcalHistTable');
  report('C8 history: one body row per record in the order the camera service sends them, the active one marked, the count in Persian',
    (tbl.match(/<tr>/g) || []).length === 3 && tbl.includes('<thead>') && tbl.indexOf('FIRST-KEY') < tbl.indexOf('SECOND-KEY') && tbl.includes('● فعال')
    && has(h.page("document.getElementById('vcalHistStatus').textContent"), '۲ رکورد.') && h.camCalls(/^\/cal\/history\?limit=500$/).length === 1, tbl.slice(0, 200));
  report('C8 history: the load writes its count to its own status line, and leaves the action result line (vcalHistOut) empty',
    h.out('vcalHistOut') === '' && has(h.page("document.getElementById('vcalHistStatus').textContent"), '۲ رکورد.'));
  const dateCell = (tbl.match(/<td class="num">([^<]*)<\/td>/) || [])[1] || '';
  report('C8 history: each row\'s date cell is the stored time as a Persian date with the month name (۱۴۰۵, مهر)',
    dateCell.includes('۱۴۰۵') && has(dateCell, 'مهر') && !dateCell.includes('2026'), dateCell);
  const many = Array.from({ length: 500 }, (_, k) => histRow(`top_plate-${(k + 1).toString(16).padStart(16, '0')}`, 'top_plate', 'ok', false));
  const h2 = harness({ history: () => ({ ok: true, kind: null, rows: many }) });
  await h2.run('vcalHistLoad()');
  report('C8 history: when 500 come back, the count says that only the 500 newest are shown, and that older ones may exist',
    has(h2.page("document.getElementById('vcalHistStatus').textContent"), '(فقط ۵۰۰ تای جدیدتر؛ ممکن است قدیمی‌تری هم باشد)')
    && (h2.out('vcalHistTable').match(/<tr>/g) || []).length === 501);
  const few = Array.from({ length: 499 }, (_, k) => histRow(`top_plate-${(k + 1).toString(16).padStart(16, '0')}`, 'top_plate', 'ok', false));
  const h2b = harness({ history: () => ({ ok: true, kind: null, rows: few }) });
  await h2b.run('vcalHistLoad()');
  report('C8 history: 499 come back: the count is plain, with no note about older records',
    has(h2b.page("document.getElementById('vcalHistStatus').textContent"), '۴۹۹ رکورد.') && !has(h2b.page("document.getElementById('vcalHistStatus').textContent"), 'قدیمی'));
  const h3 = harness({ history: () => ({ ok: true, kind: null, rows: [] }) });
  await h3.run('vcalHistLoad()');
  report('C8 history: no record yet says so, and the table is left empty',
    has(h3.page("document.getElementById('vcalHistStatus').textContent"), 'هنوز هیچ رکوردی ذخیره نشده است.') && h3.out('vcalHistTable') === '');
  const h4 = harness({ offline: true });
  await h4.run('vcalHistLoad()');
  report('C8 history: a camera service that does not answer is said so, with no table', has(h4.out('vcalHistStatus'), 'سرویس دوربین جواب نمی‌دهد') && h4.out('vcalHistTable') === '');
  const h5 = harness({ history: () => ({ hello: 1 }) });
  await h5.run('vcalHistLoad()');
  report('C8 history: an older camera service with no /api/v2 answer is said so', has(h5.out('vcalHistStatus'), 'قدیمی است'));
  let gateOld = null, calls = 0;
  const hS = harness({ history: () => { calls++; if (calls === 1) return new Promise(res => { gateOld = res; }); return { ok: true, kind: null, rows: [histRow(RID_BOT, 'bottom_map', 'ok', false, 'NEW-KEY')] }; } });
  hS.page('globalThis.__older = vcalHistLoad()');
  await hS.run('vcalHistLoad()');
  gateOld({ ok: true, kind: null, rows: [histRow(RID_TOP, 'top_plate', 'ok', false, 'OLD-KEY')] });
  await hS.settle();
  await hS.settle();
  const tS = hS.out('vcalHistTable');
  report('C8 history: an answer to an older request does not replace a newer one', tS.includes('NEW-KEY') && !tS.includes('OLD-KEY'), tS.slice(0, 120));
  // Read again with each read of the active record, but only while the history is open.
  const hR = harness({ active: () => activeAnswer(['top_plate']), history: () => ({ ok: true, kind: null, rows: [] }) });
  await hR.run('vcalLoadActive(true)');
  const closedN = hR.camCalls(/^\/cal\/history/).length;
  hR.page("document.getElementById('vcalHistDet').open = true");
  await hR.run('vcalLoadActive(true)');
  const openN = hR.camCalls(/^\/cal\/history\?limit=500$/).length;
  report('C8 history: it is read again with each read of the active record, and only while it is open', closedN === 0 && openN === 1, `${closedN} while closed, ${openN} while open`);
}
// ---- activation: a boundary record, a rollback from the history, a fail, an id, and each kind's own words ----
{
  const RID_R = 'r_cal-0123456789abcdef';
  const h = harness({ activateKind: 'top_plate' });
  const r = await h.run(`vcalActivate('${RID_TOP}', 'top_plate', 'warn')`);
  const c = h.confirms[0] || '';
  const act = h.camCalls(/^\/cal\/activate\?id=/);
  const posted = h.ofKind('server').filter(x => x.path.startsWith('/api/topcam/cal'));
  report('C8 activate a boundary top_plate: the confirm says so and what scale changes; one activation; then the scale from cal/active, and the line says so',
    r === true && h.confirms.length === 1 && has(c, 'این کالیبراسیون مرزی است (⚠). فعالش کنیم؟') && has(c, 'دوربین بالا') && act.length === 1 && act[0].path === `/cal/activate?id=${RID_TOP}`
    && posted.length === 1 && JSON.stringify(posted[0].body) === JSON.stringify(CAM_PREVIEW) && has(h.out(B1), '✓ فعال شد.'), c.slice(0, 120));
  const hb = harness({ activateKind: 'bottom_map' });
  const rb = await hb.run(`vcalActivate('${RID_BOT}', 'bottom_map', 'ok', 'vcalHistOut')`);
  const cb = hb.confirms[0] || '';
  const pb = hb.ofKind('server').filter(x => x.path.startsWith('/api/topcam/cal'));
  report('C8 roll back to an ok bottom_map from the history: no boundary words; its bottom scale posted; the line is the history\'s, not block 2\'s',
    rb === true && hb.confirms.length === 1 && has(cb, 'این کالیبراسیون را فعال کنیم؟') && !has(cb, 'مرزی') && hb.camCalls(/^\/cal\/activate/).length === 1
    && pb.length === 1 && pb[0].path === '/api/topcam/cal?cam=bottom' && JSON.stringify(pb[0].body) === JSON.stringify(BCAM_PREVIEW)
    && has(hb.out('vcalHistOut'), '✓ فعال شد.') && hb.out(B2) === '', cb.slice(0, 120));
  const hf = harness();
  const rf = await hf.run(`vcalActivate('${RID_TOP}', 'top_plate', 'fail', 'vcalHistOut')`);
  report('C8 a fail record is never activated: refused before any confirm or request, in words', rf === false && hf.calls.length === 0 && has(hf.out('vcalHistOut'), 'هرگز فعال نمی‌شود'));
  const hi = harness();
  const ri = await hi.run(`vcalActivate('../../x', 'top_plate', 'ok', 'vcalHistOut')`);
  report('C8 an id that is not a record id: said so, nothing sent', ri === false && hi.calls.length === 0 && has(hi.out('vcalHistOut'), 'این شناسه‌ی رکورد درست نیست؛ چیزی فعال نشد.'));
  const hx = harness({ activateKind: 'nozzle_axes' });
  const rx = await hx.run(`vcalActivate('${RID_AX}', 'nozzle_axes', 'ok', 'vcalHistOut')`);
  const cx = hx.confirms[0] || '';
  report('C8 activate an ok nozzle_axes record: only its record changes; no scale, no nozzle file; said so',
    rx === true && hx.confirms.length === 1 && has(cx, 'فقط رکورد فعال محور نازل‌ها عوض می‌شود') && !has(cx, 'مرزی') && hx.ofKind('server').length === 0
    && axOffsetPosts(hx).length === 0 && hx.camCalls(/^\/cal\/activate\?id=/).length === 1 && has(hx.out('vcalHistOut'), 'آفست‌های فایل نازل‌ها دست‌نخورده ماند'), cx.slice(0, 120));
  const hr = harness({ activateKind: 'r_cal' });
  const rr = await hr.run(`vcalActivate('${RID_R}', 'r_cal', 'ok', 'vcalHistOut')`);
  const cr = hr.confirms[0] || '';
  report('C8 activate an ok r_cal record: the R scale the part check and ⟳ turn by changes, and the confirm and line say so; no server call',
    rr === true && has(cr, 'چرخش R که آزمون قطعه و «⟳» با آن حساب می‌کنند') && hr.ofKind('server').length === 0
    && has(hr.out('vcalHistOut'), 'از این به بعد آزمون قطعه و «⟳» با این چرخش R حساب می‌کنند'), cr.slice(0, 120));
  const hd = harness({ confirm: false });
  const rd = await hd.run(`vcalActivate('${RID_TOP}', 'top_plate', 'warn')`);
  report('C8 a declined activation sends nothing', rd === false && hd.confirms.length === 1 && hd.calls.filter(x => x.kind !== 'confirm').length === 0);
}
// ---- refusals: a run, a hand step, a step of a run, a plan of this page, a routine of this page: each refuses all three actions ----
for (const [what, set] of [['the runner', 'autoRunning = true'], ['a hand step', 'handStep = true'], ['a step of a run', 'stepBusy = {}'],
  ['a run the server holds', 'prdServerRun = true'],
  ['a plan of this page', 'VCAL.busy = true'], ['a routine of this page', 'PAGE_MOTION.set(99, "goPark")']]) {
  const h = harness({ activateKind: 'nozzle_axes' });
  h.records[RID_AX] = { id: RID_AX, kind: 'nozzle_axes', result: axesResult(), verdict: { level: 'ok', checks: [] } };
  h.page(set);
  const a = await h.run(`vcalActivate('${RID_TOP}', 'top_plate', 'warn', 'vcalHistOut')`);
  const outA = txt(h.out('vcalHistOut'));
  const b = await h.run(`vcalBridgeClick('top_plate')`);
  const outB = txt(h.out(B1));
  const c = await h.run(`vcalAxesAccept('${RID_AX}', 'vcalHistOut')`);
  const outC = txt(h.out('vcalHistOut'));
  report(`C8: while ${what} is running, activation, the bridge click and «↩» are each refused with a line of their own, and nothing is sent or confirmed`,
    a === false && b === false && c === false && h.calls.length === 0 && [outA, outB, outC].every(s => s.length > 10 && !/undefined|NaN|\[object/.test(s)),
    `${a} ${b} ${c} ${h.calls.length} ${outA.slice(0, 60)}`);
}
// ---- «↩» on an older nozzle_axes record: confirmed, activated if it is not active, then its offsets written once ----
{
  const rec = () => ({ id: RID_AX, kind: 'nozzle_axes', result: axesResult(), verdict: { level: 'ok', checks: [] } });
  const h = harness({ activateKind: 'nozzle_axes' });
  h.records[RID_AX] = rec();
  const r = await h.run(`vcalAxesAccept('${RID_AX}', 'vcalHistOut')`);
  const act = h.camCalls(/^\/cal\/activate\?id=/);
  const posts = axOffsetPosts(h);
  const iAct = h.calls.findIndex(x => x.kind === 'cam' && /^\/cal\/activate/.test(x.path));
  const iPost = h.calls.findIndex(x => x.kind === 'server' && x.path === '/api/calibration/apply-offsets');
  report('C8 «↩» on an older nozzle_axes record that is not active: one confirm, the record activated, then its offsets written once, with the line',
    r === true && h.confirms.length === 1 && has(h.confirms[0], RID_AX) && act.length === 1 && posts.length === 1 && iAct >= 0 && iAct < iPost
    && has(h.out('vcalHistOut'), '✓ آفست نازل‌های'), `${r} ${act.length} ${posts.length}`);
  const body = posts[0] ? posts[0].body : {};
  report('C8 «↩» writes the record\'s own proposal: the nozzle_1 frame, its record id, nozzle 1 at 0',
    body.offset_frame === 'nozzle_1' && body.record_id === RID_AX && body.nozzles && body.nozzles['1'] && body.nozzles['1'].offset_x_mm === 0, JSON.stringify(body).slice(0, 120));
  const ha = harness({ activateKind: 'nozzle_axes' });
  ha.records[RID_AX] = rec();
  ha.activeIds = { nozzle_axes: RID_AX };
  ha.activeKinds = ['nozzle_axes'];
  const ra = await ha.run(`vcalAxesAccept('${RID_AX}', 'vcalHistOut')`);
  report('C8 «↩» on the record that is already active: no second activation; the offsets written once', ra === true && ha.camCalls(/^\/cal\/activate/).length === 0 && axOffsetPosts(ha).length === 1);
  const hf = harness();
  hf.records[RID_AX] = Object.assign(rec(), { verdict: { level: 'fail', checks: [] } });
  const rf = await hf.run(`vcalAxesAccept('${RID_AX}', 'vcalHistOut')`);
  report('C8 «↩» on a fail record: refused before the confirm; nothing written, nothing activated',
    rf === false && hf.confirms.length === 0 && axOffsetPosts(hf).length === 0 && hf.camCalls(/^\/cal\/activate/).length === 0 && has(hf.out('vcalHistOut'), 'هرگز در فایل نازل‌ها نوشته نمی‌شود'));
}

// ---- a slow history answer must not erase an action's result: each action's line survives the refresh it triggers ----
{
  const settleN = async n => { for (let i = 0; i < n; i++) await new Promise(r => setImmediate(r)); };
  const slowHist = rows => async () => { await settleN(40); return { ok: true, kind: null, rows }; };
  const okAx = { id: RID_AX, kind: 'nozzle_axes', result: axesResult(), verdict: { level: 'ok', checks: [] } };
  {
    const h = harness({ activateKind: 'nozzle_axes', history: slowHist([histRow(RID_AX, 'nozzle_axes', 'ok', true, 'AX-KEY')]) });
    h.records[RID_AX] = okAx;
    h.page("document.getElementById('vcalHistDet').open = true");
    const r = await h.run(`vcalActivate('${RID_AX}', 'nozzle_axes', 'ok', 'vcalHistOut')`);
    await settleN(200);
    const out = txt(h.out('vcalHistOut'));
    report('C8 race: a rollback of a nozzle_axes record from the open history keeps its result line after the refresh', r === true && has(out, 'فعال شد') && has(out, 'آفست‌های فایل نازل‌ها دست‌نخورده ماند'), out.slice(0, 160));
    report('C8 race: the refresh writes only its own status line, with the count', txt(h.out('vcalHistStatus')).includes('۱ رکورد'), txt(h.out('vcalHistStatus')).slice(0, 80));
  }
  {
    const h = harness({ activateKind: 'nozzle_axes', history: slowHist([histRow(RID_AX, 'nozzle_axes', 'ok', true, 'AX-KEY')]) });
    h.records[RID_AX] = okAx;
    h.page("document.getElementById('vcalHistDet').open = true");
    const r = await h.run(`vcalAxesAccept('${RID_AX}', 'vcalHistOut')`);
    await settleN(200);
    report('C8 race: «↩» with the history open keeps the offsets-written line after the refresh', r === true && has(h.out('vcalHistOut'), 'در فایل نازل‌ها نوشته شد'), txt(h.out('vcalHistOut')).slice(0, 160));
  }
  {
    const h = harness({ activateKind: 'nozzle_axes', history: slowHist([histRow(RID_AX, 'nozzle_axes', 'ok', true, 'AX-KEY')]),
      server: async path => (path === '/api/calibration/apply-offsets' ? { error: 'Offsets not applied: test refusal' } : 'default') });
    h.records[RID_AX] = okAx;
    h.page("document.getElementById('vcalHistDet').open = true");
    const r = await h.run(`vcalAxesAccept('${RID_AX}', 'vcalHistOut')`);
    await settleN(200);
    report('C8 race: a refused «↩» with the history open still says it was refused', r === false && has(h.out('vcalHistOut'), 'نوشته نشد'), txt(h.out('vcalHistOut')).slice(0, 160));
  }
  {
    const h = harness({ activateKind: 'top_plate', history: slowHist([histRow(RID_TOP, 'top_plate', 'ok', true, 'TOP-KEY')]),
      server: async path => (path === '/api/topcam/cal' ? { armed: false, error: 'bridge refused' } : 'default') });
    h.page("document.getElementById('vcalHistDet').open = true");
    const r = await h.run(`vcalActivate('${RID_TOP}', 'top_plate', 'ok', 'vcalHistOut')`);
    await settleN(200);
    report('C8 race: a refused bridge after a rollback with the history open is still said', r === true && has(h.out('vcalHistOut'), 'سرور مقیاس پیش‌نمایش دوربین بالا را نپذیرفت'), txt(h.out('vcalHistOut')).slice(0, 200));
  }
  {
    const h = harness({ activateKind: 'top_plate', history: slowHist([histRow(RID_TOP, 'top_plate', 'ok', true, 'TOP-KEY')]),
      server: async path => (path === '/api/topcam/cal' ? { error: 'no answer' } : 'default') });
    h.page("document.getElementById('vcalHistDet').open = true");
    const r = await h.run(`vcalActivate('${RID_TOP}', 'top_plate', 'ok', 'vcalHistOut')`);
    await settleN(200);
    report('C8 race: a bridge that did not answer after a rollback with the history open is still said, and the rollback itself too',
      r === true && has(h.out('vcalHistOut'), 'فعال شد') && has(h.out('vcalHistOut'), 'به سرور نرسید'), txt(h.out('vcalHistOut')).slice(0, 200));
  }
}
// ---- «↩» and «ثبت آفست‌ها» write only a record whose verdict is ok or warn: an allowlist, as for activation ----
{
  for (const [what, verdict] of [['no verdict', undefined], ['an empty verdict', {}], ['an unknown level', { level: 'bogus', checks: [] }]]) {
    const h = harness({ activateKind: 'nozzle_axes' });
    h.records[RID_AX] = { id: RID_AX, kind: 'nozzle_axes', result: axesResult(), verdict };
    const r = await h.run(`vcalAxesAccept('${RID_AX}', 'vcalHistOut')`);
    report(`C8 «↩» on a record with ${what}: refused, nothing written, nothing activated, nothing confirmed`,
      r === false && axOffsetPosts(h).length === 0 && h.camCalls(/^\/cal\/activate/).length === 0 && h.confirms.length === 0 && has(h.out('vcalHistOut'), 'حکم این رکورد معلوم نیست'),
      `${r} ${axOffsetPosts(h).length} ${h.confirms.length}`);
  }
  const hb = harness({ activateKind: 'nozzle_axes' });
  hb.records[RID_AX] = { id: RID_AX, kind: 'nozzle_axes', result: axesResult(), verdict: {} };
  const rb = await hb.run(`vcalAxesAccept('${RID_AX}')`);
  report('C8 block 3\'s «ثبت آفست‌ها» on a record with an empty verdict: refused the same way, in block 3\'s table', rb === false && axOffsetPosts(hb).length === 0 && has(hb.out('vcalB3Out'), 'حکم این رکورد معلوم نیست'), txt(hb.out('vcalB3Out')).slice(0, 80));
}
// ---- activation with no level, or an unknown one, is refused before any confirm or request: the page has no default ----
{
  const h = harness({ activateKind: 'top_plate' });
  const r = await h.run(`vcalActivate('${RID_TOP}', 'top_plate')`);
  report('C8 activation with no level is refused before any confirm or request, in words', r === false && h.calls.length === 0 && has(h.out(B1), 'حکم این رکورد معلوم نیست'), txt(h.out(B1)).slice(0, 80));
  const h2 = harness({ activateKind: 'top_plate' });
  const r2 = await h2.run(`vcalActivate('${RID_TOP}', 'top_plate', 'bogus', 'vcalHistOut')`);
  report('C8 activation with an unknown level is refused, nothing sent', r2 === false && h2.calls.length === 0 && has(h2.out('vcalHistOut'), 'حکم این رکورد معلوم نیست'));
}
// ---- the page's job log keeps each activation: the kind, the record id, and the boundary word for a warn record ----
{
  const h = harness({ activateKind: 'top_plate' });
  await h.run(`vcalActivate('${RID_TOP}', 'top_plate', 'warn')`);
  report('C8 an activation is written to the job log: the kind, the record id and the boundary word', h.logs.some(s => has(s, 'کالیبراسیون فعال شد') && s.includes(RID_TOP) && has(s, '(مرزی)')), JSON.stringify(h.logs.slice(0, 3)));
  const h2 = harness({ activateKind: 'bottom_map' });
  await h2.run(`vcalActivate('${RID_BOT}', 'bottom_map', 'ok', 'vcalHistOut')`);
  report('C8 a rollback of an ok record is logged, without the boundary word', h2.logs.some(s => has(s, 'کالیبراسیون فعال شد') && s.includes(RID_BOT) && !has(s, '(مرزی)')), JSON.stringify(h2.logs.slice(0, 3)));
  const h3 = harness({ activateKind: 'nozzle_axes' });
  h3.records[RID_AX] = { id: RID_AX, kind: 'nozzle_axes', result: axesResult(), verdict: { level: 'ok', checks: [] } };
  await h3.run(`vcalAxesAccept('${RID_AX}', 'vcalHistOut')`);
  report('C8 «↩» that activates the record first logs the activation too', h3.logs.some(s => s.includes(RID_AX) && has(s, 'کالیبراسیون فعال شد: محور نازل‌ها')), JSON.stringify(h3.logs.slice(0, 3)));
}
// ---- a refused bridge click says the bridge was not given, not that an activation failed ----
{
  const h = harness();
  h.page('PAGE_MOTION.set(99, "goPark")');
  const r = await h.run(`vcalBridgeClick('top_plate')`);
  const out = txt(h.out(B1));
  report('C8 a bridge click refused by a running routine says the bridge was not given, and not that nothing was activated',
    r === false && h.calls.length === 0 && has(out, 'پس مقیاس پیش‌نمایش به سرور داده نشد') && !has(out, 'کالیبراسیون فعال نشد'), out.slice(0, 160));
}
// ---- the partial state: an activation here and then a refused write leaves the record active, and the file unchanged ----
{
  const h = harness({ activateKind: 'nozzle_axes', server: async path => (path === '/api/calibration/apply-offsets' ? { error: 'Offsets not applied: test refusal' } : 'default') });
  h.records[RID_AX] = { id: RID_AX, kind: 'nozzle_axes', result: axesResult(), verdict: { level: 'warn', checks: [] } };
  const r = await h.run(`vcalAxesAccept('${RID_AX}', 'vcalHistOut')`);
  const out = txt(h.out('vcalHistOut'));
  report('C8 «↩» refused after its own activation says the record stays active and the file is unchanged',
    r === false && h.camCalls(/^\/cal\/activate/).length === 1 && has(out, 'رکورد فعال شد، ولی فایل نازل‌ها نوشته نشد') && has(out, 'فایل نازل‌ها دست‌نخورده است'), out.slice(0, 200));
  const hk = harness({ activateKind: 'nozzle_axes', server: async path => (path === '/api/calibration/apply-offsets' ? { error: 'x' } : 'default') });
  hk.records[RID_AX] = { id: RID_AX, kind: 'nozzle_axes', result: axesResult(), verdict: { level: 'ok', checks: [] } };
  hk.activeIds = { nozzle_axes: RID_AX };
  hk.activeKinds = ['nozzle_axes'];
  await hk.run(`vcalAxesAccept('${RID_AX}', 'vcalHistOut')`);
  report('C8 «↩» refused on a record that was already active claims no activation', hk.camCalls(/^\/cal\/activate/).length === 0 && !txt(hk.out('vcalHistOut')).includes('رکورد فعال شد، ولی'));
}
// ---- the «↩» confirm names a boundary result, and an ok record's confirm does not ----
{
  const hw = harness({ activateKind: 'nozzle_axes' });
  hw.records[RID_AX] = { id: RID_AX, kind: 'nozzle_axes', result: axesResult(), verdict: { level: 'warn', checks: [] } };
  await hw.run(`vcalAxesAccept('${RID_AX}', 'vcalHistOut')`);
  report('C8 «↩» on a warn record: its confirm says the result is boundary (⚠)', hw.confirms.length === 1 && has(hw.confirms[0], 'این نتیجه مرزی است'), (hw.confirms[0] || '').slice(0, 80));
  const hk = harness({ activateKind: 'nozzle_axes' });
  hk.records[RID_AX] = { id: RID_AX, kind: 'nozzle_axes', result: axesResult(), verdict: { level: 'ok', checks: [] } };
  await hk.run(`vcalAxesAccept('${RID_AX}', 'vcalHistOut')`);
  report('C8 «↩» on an ok record: its confirm does not call it boundary', hk.confirms.length === 1 && !has(hk.confirms[0], 'مرزی'));
}
// ---- the matrix's own fields: a hostile letter, phase, focus depth or last-cal date is escaped, not written as markup ----
{
  const pm = await bootPage({ cam_xx: null, bcam_xx: null }, null);
  pm.page(`renderCalibTable({ nozzles: { 1: { letter: '<i>L</i>', runout_phase_deg: '<b>p</b>', focus_z_steps: '<u>z</u>', last_cal: '<s>d</s>' } } })`);
  const tb = String(pm.page("document.getElementById('calibTableBody').innerHTML"));
  // The phase cell (step 4) is written only from a finite number, so a hostile string there is not written at all: it reads as a dash.
  report('C8 matrix: a hostile letter, focus depth and last-cal date are escaped in their cells; a phase that is not a number is a dash, not text',
    tb.includes('&lt;i&gt;L&lt;/i&gt;') && tb.includes('&lt;u&gt;z&lt;/u&gt;') && tb.includes('&lt;s&gt;d&lt;/s&gt;')
    && !tb.includes('<i>L</i>') && !tb.includes('<u>z</u>') && !tb.includes('<s>d</s>') && !tb.includes('<b>p</b>') && !tb.includes('&lt;b&gt;p'), tb.slice(0, 200));
  // The phase column: a finite phase is shown to one decimal with the degree sign; a missing one (null, or no field) is a dash, never 0.
  pm.page(`renderCalibTable({ nozzles: { 1: { runout_phase_deg: 40 }, 2: { runout_phase_deg: null }, 3: { runout_phase_deg: -170.04 }, 4: {}, 5: { wobble_phase_deg: 25 } } })`);
  const tbp = String(pm.page("document.getElementById('calibTableBody').innerHTML"));
  const phaseCells = [...tbp.matchAll(/<td class="mono">([^<]*)<\/td>/g)].map(m => m[1]).filter(t => /°$|^—$/.test(t)).slice(0, 5);
  report('C8 matrix: the phase cell shows 40.0°, -170.0° for finite runout phases, and a dash for null, missing, or a B3 angle alone, never 0°',
    phaseCells.length === 5 && phaseCells[0] === '40.0°' && phaseCells[1] === '—' && phaseCells[2] === '-170.0°' && phaseCells[3] === '—' && phaseCells[4] === '—', JSON.stringify(phaseCells));
  pm.off();
}

// ---- boot: the badge's wording, the matrix's tip column, and the history read only while it is open ----
{
  const badge = async (gantryCfg, camera, nc) => {
    const p = await bootPage(gantryCfg, camera, { nozzleCenter: nc });
    p.page("globalThis.event = { target: document.getElementById('tabButton') }");
    p.page("setTab('calib')");
    await p.advance(2000);
    const t = p.page("document.getElementById('calib0201Badge').textContent");
    const errs = p.errors.length;
    p.off();
    return { t: String(t), errs };
  };
  const sc = { cam_xx: 50, cam_xy: 0, cam_yx: 0, cam_yy: 50, bcam_xx: 20 };
  const near = await badge(sc, activeAnswer(['bottom_map']), { detected: true, dx_um: 3, dy_um: 4 });
  report('C8 badge: a bottom map active and the tip 5 µm off: the label says it is under 15 µm at the assumed 3.75 µm/px, not verified',
    has(near.t, 'زیر ۱۵ µm (مقیاس فرضی ۳٫۷۵)') && near.errs === 0, JSON.stringify(near));
  const none = await badge({ cam_xx: null, bcam_xx: null }, activeAnswer([]), { detected: true, dx_um: 3, dy_um: 4 });
  report('C8 badge: no bottom map: the same label, the same assumed scale', has(none.t, 'زیر ۱۵ µm (مقیاس فرضی ۳٫۷۵)'), JSON.stringify(none));
  const far = await badge({ cam_xx: null, bcam_xx: null }, activeAnswer([]), { detected: true, dx_um: 15.6, dy_um: 0 });
  report('C8 badge: 15.6 µm off says so, at the assumed scale, in Persian digits', has(far.t, 'انحراف بالا (۱۵٫۶µm، مقیاس فرضی ۳٫۷۵)'), far.t);
  const unseen = await badge({ cam_xx: null, bcam_xx: null }, activeAnswer([]), { detected: false, dx_um: 0, dy_um: 0 });
  report('C8 badge: with no tip in view it says none is seen; 0 / 0 is not called verified', has(unseen.t, 'نوک نازل دیده نمی‌شود') && !has(unseen.t, 'زیر ۱۵'), unseen.t);
  const pt = await bootPage({ cam_xx: null, bcam_xx: null }, null);
  pt.page("renderCalibTable({ nozzles: { 1: { tip_type: 'unknown' }, 2: { tip_type: '<b>x</b>' }, 3: {} } })");
  const tb = String(pt.page("document.getElementById('calibTableBody').innerHTML"));
  report('C8 matrix: a tip type the server did not give (unknown, or none) reads «نامعلوم»; a string is escaped; no name is invented',
    (tb.match(/نامعلوم/g) || []).length >= 2 && tb.includes('&lt;b&gt;x&lt;/b&gt;') && !tb.includes('<b>x</b>') && !/Micro Tip|Precision Tip|Multi-Cup/.test(tb));
  report('C8 matrix: each row\'s «کالیبره» carries data-motion (it starts the move to the bottom camera)',
    tb.includes('<button data-motion class="btn btn-xs" onclick="selectNozzleForCalib(1)">'));
  pt.off();
  const hb = await bootPage({ cam_xx: null, bcam_xx: null }, activeAnswer(['top_plate']), { history: [histRow(RID_TOP, 'top_plate', 'ok', true, 'BOOT-KEY')] });
  const histReqs = () => hb.requests.filter(r => r.path.startsWith('/api/v2/cal/history')).length;
  const closedAtBoot = histReqs();
  hb.page("document.getElementById('vcalHistDet').open = true");
  hb.page('vcalLoadActive(true)');
  await hb.settle();
  const openedN = histReqs();
  report('C8 history at boot: none is read while it is closed; once it is open, the active record\'s read brings one and the rows',
    closedAtBoot === 0 && openedN === 1 && String(hb.page("document.getElementById('vcalHistTable').innerHTML")).includes('BOOT-KEY'), `${closedAtBoot} closed, ${openedN} open`);
  hb.off();
}

// ================================== review round: the page's own checks and wording, each with the defect it was written for ==================================
// EVERY NUMBER HERE IS SIMULATED. Each test below fails when the code it guards is broken (the mutation was tried and is named in the commit).
{
  // vcalFocusServerZ, end to end: the server's own record of the focused nozzle (status.z_heights) is compared with the depth the page last SENT before
  // each sample. A Z moved by another window (or a record that is missing) ends the run BEFORE the sample, so the next score is never filed under a false depth.
  const SZ = [
    ['the server says 4.80 where 4.50 was sent (another window moved Z)', st => { st.z_heights.z_1 = 480; }, ['سرور می‌گوید نازل ۱ روی ۴٫۸۰ mm است', 'آخرین فرمان را به ۴٫۵۰ mm فرستاد']],
    ['the server is ONE step off (4.51 where 4.50 was sent)', st => { st.z_heights.z_1 = 451; }, ['سرور می‌گوید نازل ۱ روی ۴٫۵۱ mm است']],
    ['the status has no height for nozzle 1', st => { delete st.z_heights.z_1; }, ['سرور ارتفاع نازل ۱ را در وضعیت نمی‌دهد']],
    ['the status has no z_heights at all', st => { delete st.z_heights; }, ['سرور ارتفاع نازل ۱ را در وضعیت نمی‌دهد']],
  ];
  for (const [name, mut, words] of SZ) {
    let rig = null;
    rig = focusRig({ h: { server: async (path, body, hh) => {
      if (path === '/api/status' && rig && rig.sess.posted.length === 2 && !hh.__hit) { hh.__hit = true; const st = clone(hh.status); mut(st); return st; }
      return 'default';
    } } });
    const r = await rig.h.run('vcalFocus()');
    const t = ftext(rig.h);
    const zs = rig.h.ofKind('api').map(c => /^\/api\/head\/z-to\?nozzle=1&mm=(.+)$/.exec(c.path)).filter(Boolean).map(m => +m[1]);
    const bad = [];
    if (r !== false) bad.push(`result ${r}`);
    if (rig.sess.posted.length !== 2) bad.push(`${rig.sess.posted.length} samples posted, not 2`);
    if (canon(zs) !== canon([4.0, 4.25, 4.5])) bad.push(`Z sent: ${zs.join(' ')}`);
    if (rig.h.camCalls(/\/cancel$/).length !== 1 || !rig.h.nothingAfterCancel()) bad.push('cancel');
    if (rig.h.camCalls(/\/finish$/).length || rig.h.camCalls(/^\/tip/).length) bad.push('finish or a tip check');
    for (const w of [...words, 'رفع:', 'فرمان دیگری فرستاده نشد', fwhere(4.5)]) if (!t.includes(w)) bad.push(`missing «${w}»`);
    if (!noJunk(t) || /focus_[a-z_]+/.test(t) || FNOT_ENGLISH(t).length) bad.push('junk, an id or English');
    if (rig.h.errors.length) bad.push(rig.h.errors.map(e => e.message).join('|'));
    report(`focus: the server's own record disagrees with the last command - ${name}: the run ends BEFORE the sample, nothing more is sent`, bad.length === 0, `${bad.join('; ')} :: ${t.slice(0, 300)}`);
  }
  // ... and the rounding the server does is NOT a disagreement: it holds whole steps, the page sends millimetres (a Z scale of 50 pulses per mm, 4.51 mm -> 226 steps)
  const h = harness({ status: FOCUS_STATUS() });
  const sz = (f, st) => h.page(`vcalFocusServerZ(${JSON.stringify(f)}, ${JSON.stringify(st)}, 5)`);
  report('vcalFocusServerZ: the server rounds to whole steps - at 50 steps per mm 4.51 mm is 225.5 steps, so 226 (4.52) and 225 (4.50), the two ways it can round, are taken; 224 and 227 are not',
    [225, 226].every(k => sz({ nozzle: 1, ppm: 50, z: 4.51 }, { z_heights: { z_1: k } }) === null) && [224, 227].every(k => sz({ nozzle: 1, ppm: 50, z: 4.51 }, { z_heights: { z_1: k } }) !== null),
    canon([224, 225, 226, 227].map(k => sz({ nozzle: 1, ppm: 50, z: 4.51 }, { z_heights: { z_1: k } }) === null)));
  report('... a record that is text, null or missing, or a page with no depth sent yet, is a disagreement too, with the step number',
    [{ z_1: 'x' }, { z_1: null }, {}].every(zh => { const r = sz({ nozzle: 1, ppm: 100, z: 4.5 }, { z_heights: zh }); return r && r.reason === 'bad_plan' && r.detail.why === 'focus_server_z' && r.detail.k === 6 && r.detail.got === null; })
    && sz({ nozzle: 1, ppm: 100, z: null }, { z_heights: { z_1: 450 } }) !== null);
}
{
  // focus_after_verify: after the estimate has been measured nothing may step DOWN again (a plan that did would walk the nozzle from the depth just found to
  // the bottom of the window); the end, or the restore to the depth the operator set, is all that is allowed.
  const h = harness({ status: FOCUS_STATUS() });
  const st = clone(h.status);
  const lampRaises = [{ op: 'light', cam: 'lower', state: 1 }, fz(2, 0), fz(3, 0), { op: 'wait', ms: 900 }];
  const num = ops => ops.map((o, i) => Object.assign({}, o, { i }));
  const check = (steps, state = '') => h.page(`(() => { const st = ${JSON.stringify(st)}; const f = vcalFocusInit({ nozzle: 1, window_mm: [-2, 0.5] }); vcalFocusStart(f, st);
    vcalFocusSetup(f, ${JSON.stringify(FB.envelope)}, st); ${state}; return vcalFocusPlanCheck(${JSON.stringify(num(steps))}, 0, st, f); })()`);
  const why = r => (r ? r.detail.why : null);
  const AT = 'f.moves = 4; f.z = 4.5; f.lastScan = 4.5; f.deepest = 4.5; f.verified = true';
  const down = [fz(1, 4.75), { op: 'wait', ms: 325 }, fmeas(1, 'scan', 4.75)];
  report('after the estimate was verified, a scan step one depth deeper is refused as focus_after_verify (not as a wrong step: 4.75 IS one step after 4.50)', why(check(down, AT)) === 'focus_after_verify', canon(check(down, AT)));
  report('... also when the whole plan is one tail (an estimate at 4.50, then a scan at 4.75), at the Z of that scan',
    (r => why(r) === 'focus_after_verify' && r.detail.k === 17)(check(lampRaises.concat([fz(1, 4.0), { op: 'wait', ms: 500 }, fmeas(1, 'scan', 4.0), fz(1, 4.25), { op: 'wait', ms: 325 }, fmeas(1, 'scan', 4.25),
      fz(1, 4.5), { op: 'wait', ms: 325 }, fmeas(1, 'scan', 4.5), fz(1, 4.5), { op: 'wait', ms: 300 }, fmeas(1, 'verify', 4.5)], down))), canon(check(down, AT)));
  report('... while the restore to the depth the operator set (6.00, 450 ms for 1.5 mm) is still accepted after the verify, and so is the end of the plan',
    check([fz(1, 6.0), { op: 'wait', ms: 450 }], AT) === null && check([{ op: 'wait', ms: 100 }], AT) === null);
  // end to end: a service whose re-plan after the verify sample steps down to 6.00 (scan) ends the run there, and what it sent is not sent
  const R = await focusReplanRefused('a scan step after the verified estimate: the 6.00 step is never sent', {
    sampleHook: (i, op, s) => {
      if (op.stage !== 'verify') return undefined;
      s.steps = number(s.steps.slice(0, i + 1).concat([fz(1, 6.0), { op: 'wait', ms: 300 + Math.round(100 * (6.0 - op.z_mm)) }, fmeas(1, 'scan', 6.0)]));
      return { ok: true, live: { stage: 'verify', nozzle: 1, z_mm: op.z_mm, score: FOK.verify.score, verify_ok: true }, replace_remaining: s.steps.slice(i + 1) };
    } }, ['یک گام پایین‌تر می‌رود', 'فقط پایان یا بازگرداندن نازل به عمق شما مجاز است']);
  report('... and the nozzle stays at the estimate the run was left at (5.24), nothing sent after it', !R.h.ofKind('api').some(c => c.path.endsWith('mm=6.0000')) && R.text.includes(fwhere(5.24)), R.text.slice(0, 200));
}
{
  // The camera service had failed the scan (its verdict came with the sample, and the restore to the depth the operator set followed). When the SERVER then
  // refuses that restore, the run ends with the refusal - and the reason the search failed is still said first, then the refusal, then where the nozzle is.
  const rig = focusRig({ sess: { stopFail: 'focus_flat', failAt: 4, score: z => (z === 5.0 ? 1e-4 + 3e-6 : 1e-4), failExtra: { range: 3e-6, max_score: 1.03e-4, sigma: 1.2e-6, need_k: 10, need: 1.2e-5 } },
    h: { api: async p => (p.includes('nozzle=1&mm=6.0000') ? { armed: true, error: 'run active', code: 'run_busy' } : 'default') } });
  const r = await rig.h.run('vcalFocus()');
  const t = ftext(rig.h);
  const flat = t.indexOf('تقریباً ثابت'), refused = t.indexOf('چرخه‌ی تولید روی سرور در حال اجراست');
  const bad = [];
  if (r !== false) bad.push(`result ${r}`);
  if (flat < 0 || refused < 0 || !(flat < refused)) bad.push(`the order: flat at ${flat}, refusal at ${refused}`);
  if (!t.includes(fwhere(5.0))) bad.push('where: not 5.00');
  if (t.includes('به عمقی که خودتان گذاشته بودید (۶٫۰۰ میلی‌متر) برگردانده شد')) bad.push('it says the nozzle was brought back');
  if (rig.h.camCalls(/\/finish$/).length || rig.h.camCalls(/\/cancel$/).length !== 1) bad.push('finish or cancel');
  if (!noJunk(t) || /focus_[a-z_]+/.test(t)) bad.push('junk or an id');
  report('focus: the service failed the scan (flat) and the SERVER refuses the restore to 6.00: the failed verdict is said first, then the refusal, and the nozzle is said to be at 5.00 (a belief)', bad.length === 0, `${bad.join('; ')} :: ${t.slice(0, 360)}`);
  // ... and a restore that gets no answer: the verdict first, then the unanswered command (it may or may not have been taken)
  const rig2 = focusRig({ sess: { stopFail: 'focus_flat', failAt: 4, score: z => (z === 5.0 ? 1e-4 + 3e-6 : 1e-4), failExtra: { range: 3e-6, sigma: 1.2e-6 } },
    h: { api: async p => (p.includes('nozzle=1&mm=6.0000') ? null : 'default') } });
  await rig2.h.run('vcalFocus()');
  const t2 = ftext(rig2.h);
  report('... and when that restore gets NO answer: the flat verdict first, then that the command was not confirmed (the lift may be at 5.00 or at 6.00)',
    t2.indexOf('تقریباً ثابت') >= 0 && t2.indexOf('تقریباً ثابت') < t2.indexOf('تأیید نشد') && t2.includes('یا روی ۵٫۰۰ میلی‌متر مانده یا به ۶٫۰۰ میلی‌متر رفته است'), t2.slice(0, 360));
}
{
  // #vcalFocusTipOut belongs to ONE run: the tip check's line of a success is gone when the next click starts, whatever that run ends with.
  let cur = focusSession(), refuseBegin = false;
  const h = harness({ status: FOCUS_STATUS(), begin: () => (refuseBegin ? { ok: false, reason: 'camera_offline', detail: { why: 'timeout' } } : cur.begin()), sample: (i, b) => cur.sample(i, b), finish: () => cur.finish() });
  const fresh = () => { h.status.z_heights.z_1 = 600; h.status.z_heights.z_2 = 600; h.status.z_heights.z_3 = 400; };
  const r1 = await h.run('vcalFocus()');
  const tip1 = plain(h.out(FTIP));
  report('the tip line after a success has the check\'s answer', r1 === true && tip1.includes('نوک دیده می‌شود'), tip1);
  fresh();
  cur = focusSession({ stopFail: 'focus_flat', failAt: 4 });
  const r2 = await h.run('vcalFocus()');
  report('... the next click, which ends in a FAIL verdict, finds it empty (no number of the last run under this run\'s verdict)', r2 === false && h.out(FTIP) === '', `[${h.out(FTIP)}]`);
  fresh();
  cur = focusSession();
  const r3 = await h.run('vcalFocus()');
  report('... a success writes it again', r3 === true && plain(h.out(FTIP)).includes('نوک دیده می‌شود'), plain(h.out(FTIP)));
  fresh();
  refuseBegin = true;
  const r4 = await h.run('vcalFocus()');
  report('... and a click whose begin the service REFUSES empties it as well', r4 === false && h.out(FTIP) === '', `[${h.out(FTIP)}]`);
  refuseBegin = false;
  fresh();
  cur = focusSession();
  const r5 = await h.run('vcalFocus()');
  const filled = plain(h.out(FTIP)).includes('نوک دیده می‌شود');
  fresh();
  h.page('document.getElementById("vcalFocusNoz").value = "9"');
  const r6 = await h.run('vcalFocus()');
  report('... and so does a click with a nozzle that is refused as input (it never reaches the service)', r5 === true && filled && r6 === false && h.out(FTIP) === '', `[${h.out(FTIP)}]`);
}
{
  // The success text for a nozzle other than 1: blocks 2 and 3 measure nozzle 1, so the depth is not theirs; and the tip check reads whatever is under the camera.
  const mk = (n, raise) => focusRig({ sess: { nozzle: n, raise }, status: FOCUS_STATUS({ z: { z_1: 600, z_2: 600, z_3: 600 } }), h: { inputs: { vcalFocusNoz: String(n) } } });
  const r3 = mk(3, [[1, 6.0], [2, 6.0]]);
  const ok3 = await r3.h.run('vcalFocus()');
  const t3 = ftext(r3.h);
  report('focus ok for nozzle 3: «مرحله‌ی ۲ و ۳» are said to measure nozzle 1 (they do NOT take this depth), the tip check is said to need nozzle 3 under the camera, and the depth is nozzle 3\'s',
    ok3 === true && t3.includes('ولی مرحله‌ی ۲ و ۳ نازل ۱ را می‌سنجند') && t3.includes('این عمق فقط برای نازل ۳ است') && t3.includes('باید نازل ۳ باشد') && !t3.includes('پس مرحله‌ی ۲ و ۳ آن را عمقِ دست‌تنظیم می‌گیرند')
      && t3.includes('تیزترین عمق نازل ۳ پیدا شد') && noJunk(t3), t3.slice(0, 400));
  const r1 = focusRig({});
  await r1.h.run('vcalFocus()');
  const t1 = ftext(r1.h);
  report('... and for nozzle 1 it is the other way round: blocks 2 and 3 take the depth, and the tip check is the one for nozzle 1',
    t1.includes('پس مرحله‌ی ۲ و ۳ آن را عمقِ دست‌تنظیم می‌گیرند') && !t1.includes('ولی مرحله‌ی ۲ و ۳ نازل ۱ را می‌سنجند') && t1.includes('باید نازل ۱ باشد'), t1.slice(0, 400));
}

{
  // The words of the camera_stale and pose_mismatch refusals depend on WHAT is being run: the automatic focus moves no gantry and its picture is not
  // what a gantry move waits for, so the older kinds' sentences (which blame a gantry taken to the wrong place) must not appear in it - and must
  // still appear in the older kinds.
  const h = harness({ status: FOCUS_STATUS() });
  const fa = (reason, detail, ctx, fx) => plain(h.page(`visionFa(${JSON.stringify({ reason, detail })}, ${JSON.stringify(ctx)}, ${fx ? JSON.stringify(fx) : 'null'})`));
  const FX = { nozzle: 1, moves: 3, z: 4.5, zRef: 6.0, restored: false, sending: null };
  const stale = { cam: 'bottom', age: 4.2 };
  report('camera_stale in the focus: says it does not score an old picture (the score would be filed under a wrong depth), and not that a gantry is taken to a wrong place',
    fa('camera_stale', stale, 'mid', FX).includes('روی عکس کهنه فوکوس را نمی‌سنجیم چون امتیاز به عمق اشتباهی نسبت داده می‌شود') && !fa('camera_stale', stale, 'mid', FX).includes('گانتری را جای اشتباه می‌برد'));
  report('... in the older kinds (no focus run) the old sentence stays: it does not measure on an old picture because the gantry would be taken to a wrong place',
    fa('camera_stale', stale, 'mid', null).includes('روی عکس کهنه اندازه نمی‌گیریم چون گانتری را جای اشتباه می‌برد') && !fa('camera_stale', stale, 'mid', null).includes('فوکوس'));
  report('... and in the sharpness monitor it says the monitor shows no number until a fresh picture comes',
    fa('camera_stale', stale, 'sharp', null).includes('تا تصویر تازه نرسد پایش عددی نشان نمی‌دهد') && !fa('camera_stale', stale, 'sharp', null).includes('اندازه نمی‌گیریم'));
  const xy = { k: 9, i: 20, why: 'xy', x: 101.2, y: 80, px: 100, py: 80, tol_mm: 0.05 };
  const fxy = fa('pose_mismatch', xy, 'mid', FX);
  report('pose_mismatch (why xy, the service\'s own detail) in the focus: the gantry moved by someone else - the focus moves none, so the nozzle may no longer be over the camera, and no stop number is invented',
    fxy.includes('فوکوس خودکار گانتری را حرکت نمی‌دهد') && fxy.includes('X=۱۰۰٫۰۰۰') && fxy.includes('X=۱۰۱٫۲۰۰') && fxy.includes('نازل دیگر معلوم نیست روی دوربین پایین باشد') && !fxy.includes('در توقف ۹'), fxy);
  const oxy = fa('pose_mismatch', xy, 'mid', null);
  report('... in the older kinds the old sentence stays: «در توقف ۹ گانتری جایی نبود که برنامه گذاشته بود» and the plan stopped there',
    oxy.includes('در توقف ۹ گانتری جایی نبود که برنامه گذاشته بود') && oxy.includes('برنامه همان‌جا ایستاد') && !oxy.includes('فوکوس'), oxy);
}
{
  // The monitor reads nothing off the calibration tab and a maximum is only comparable within one scene.
  const h = harness({ status: FOCUS_STATUS() });
  h.page('VCAL.sharpMax = 7.5; vcalSetHtml("vcalSharpOut", "x")');
  h.page('vcalSharpReset()');
  report('vcalSharpReset: the running maximum and the monitor\'s line are both emptied (the switch itself is not touched)', h.page('VCAL.sharpMax') === null && h.out('vcalSharpOut') === '' && h.page('VCAL.sharpOn') === false);
  h.page('VCAL.sharpOn = true; VCAL.sharpMax = 7.5; vcalSetHtml("vcalSharpOut", "x")');
  h.page('vcalSharpReset()');
  report('... also while it is switched on: it stays on, with no maximum', h.page('VCAL.sharpOn') === true && h.page('VCAL.sharpMax') === null);
  report('leaving the calibration tab resets the monitor (setTab calls vcalSharpReset for every tab but «calib»)', /if \(name !== 'calib'\) vcalSharpReset\(\);/.test(code));
  // starting a run that moves a nozzle: a maximum and a line from before are gone before the first command
  const rig = focusRig({ h: { begin: () => ({ ok: false, reason: 'camera_offline', detail: { why: 'timeout' } }) } });
  rig.h.page('VCAL.sharpMax = 9; vcalSetHtml("vcalSharpOut", "old line")');
  await rig.h.run('vcalFocus()');
  report('starting a focus run empties the monitor\'s maximum and its line (a number of the old scene is not compared with the new one)', rig.h.page('VCAL.sharpMax') === null && rig.h.out('vcalSharpOut') === '', `${rig.h.page('VCAL.sharpMax')} [${rig.h.out('vcalSharpOut')}]`);
  // the route's own refusals, worded for a monitor (not for a plan: no «دوباره بزنید», no tip-check button, no «program stopped»)
  const fa = (reason, detail) => plain(h.page(`visionFa(${JSON.stringify({ reason, detail })}, 'sharp', null)`));
  const ROUTE = [
    ['camera_stale', { cam: 'bottom', age: 4.2 }], ['camera_reconnected', { cam: 'bottom' }], ['focus_dark', { cam: 'bottom', mean: 3.2, min: 8 }],
    ['focus_no_signal', { cam: 'bottom', why: 'unusable_frame', error: 'window too small' }], ['focus_no_signal', { cam: 'bottom', why: 'not_finite', mean: 41.3 }],
    ['camera_offline', { why: 'timeout' }], ['camera_offline', { why: 'not_v2' }], ['pixel_format', { cam: 'bottom', fmt: 'YUV' }], ['image_size_changed', { cam: 'bottom' }],
    ['bad_request', { param: 'frames', value: 99 }], ['internal_error', { error: 'x' }],
  ];
  const badRoute = ROUTE.map(([r, d]) => [r, fa(r, d)]).filter(([r, t]) => typeof t !== 'string' || !t.length || /دوباره بزنید|🔍|برنامه همین‌جا ایستاد|فرمان دیگری/.test(t) || !noJunk(t)).map(([r, t]) => `${r}: ${t.slice(0, 120)}`);
  report(`the monitor's refusals (${ROUTE.length} answers of GET /focus) are worded for a monitor: no «دوباره بزنید», no «🔍», nothing about a program that stopped, never undefined/NaN`, badRoute.length === 0, badRoute.join(' || '));
  report('... and the ones that say it will read again by itself say so: «پایش خودش هر ثانیه دوباره می‌خواند»',
    ['camera_reconnected', 'focus_dark'].every(r => fa(r, { cam: 'bottom', mean: 3, min: 8 }).includes('پایش خودش هر ثانیه دوباره می‌خواند')) && fa('focus_no_signal', { why: 'not_finite' }).includes('پایش خودش هر ثانیه دوباره می‌خواند'));
}
{
  // The progress line of a focus run: the plan is re-made after every sample, so its length is not a total ("step 4 of 7" would be false after the
  // first sample); the budget of Z commands is. The older kinds keep "step j of n".
  const { h } = focusRig({});
  h.page(`globalThis.__prog = []; { const o = vcalProgress; vcalProgress = function (t) { __prog.push(String(t)); return o.apply(this, arguments); }; }`);
  await h.run('vcalFocus()');
  const prog = h.page('__prog').map(plain);
  const steps = prog.filter(p => p.startsWith('مرحله‌ی'));
  report('focus progress: every step line gives the budget of Z commands (13) and says the number of steps depends on the scores - never «از <number of steps in the first plan>»',
    steps.length >= 10 && steps.every(p => /^مرحله‌ی [۰-۹]+ \(حداکثر ۱۳ فرمان Z؛ شمار مرحله‌ها به امتیازها بستگی دارد\): /.test(p)) && !steps.some(p => / از [۰-۹]+:/.test(p)), steps.slice(0, 3).join(' | '));
  const old = plain(h.page('vcalOpFa({ op: "wait", ms: 500 }, 2, 9, null, null)'));
  report('... and a kind with a fixed plan still says «مرحله‌ی ۳ از ۹»', old.startsWith('مرحله‌ی ۳ از ۹: ') && !old.includes('حداکثر'), old);
}
{
  // vcalFocusWhere, the hand-set depth: said in every branch that has both numbers, with the distance and the direction, or that it is the same depth.
  const h = harness({ status: FOCUS_STATUS() });
  const W = o => plain(h.page(`vcalFocusWhere(${JSON.stringify(Object.assign({ nozzle: 1, moves: 3, z: 4.5, zRef: 6.0, restored: false, sending: null }, o))})`));
  const base = z => `نازل ۱ اکنون روی عمق ${fdig(z)} میلی‌متر است (دستور داده‌شده، نه اندازه‌گیری‌شده).`;
  report('vcalFocusWhere: 1.50 mm above the depth the operator set (4.50 against 6.00): says so, in words, as a command',
    W({}) === `${base(4.5)} عمقی که خودتان تنظیم کرده بودید ${fdig(6)} میلی‌متر بود؛ نازل ${fdig(1.5)} میلی‌متر بالاتر از آن است (فرمان‌داده‌شده، نه اندازه‌گیری‌شده).`, W({}));
  report('... 0.25 mm BELOW it (6.25 against 6.00): «پایین‌تر»',
    W({ z: 6.25 }) === `${base(6.25)} عمقی که خودتان تنظیم کرده بودید ${fdig(6)} میلی‌متر بود؛ نازل ${fdig(0.25)} میلی‌متر پایین‌تر از آن است (فرمان‌داده‌شده، نه اندازه‌گیری‌شده).`, W({ z: 6.25 }));
  report('... the same depth (within a Z pulse): «همان عمقی است که خودتان تنظیم کرده بودید», no distance',
    W({ z: 6.0 }) === `${base(6)} همان عمقی است که خودتان تنظیم کرده بودید (${fdig(6)} میلی‌متر).` && W({ z: 6.00005 }).includes('همان عمقی است'), W({ z: 6.0 }));
  report('... a Z command with no answer: the depth is not claimed to be anywhere in particular, and the hand-set depth is named without a distance',
    W({ sending: 4.75 }) === `آخرین فرمان Z نازل ۱ (رفتن به ${fdig(4.75)} میلی‌متر) تأیید نشد، پس نازل یا روی ${fdig(4.5)} میلی‌متر مانده یا به ${fdig(4.75)} میلی‌متر رفته است (فقط فرمان، نه اندازه‌گیری). عمقی که خودتان تنظیم کرده بودید ${fdig(6)} میلی‌متر بود.`, W({ sending: 4.75 }));
  report('... after the restore: «برگردانده شد» and nothing about a distance (the nozzle is at the depth the operator set)',
    W({ restored: true, z: 6.0 }) === `به عمقی که خودتان گذاشته بودید (${fdig(6)} میلی‌متر) برگردانده شد. ${base(6)}`, W({ restored: true, z: 6.0 }));
  report('... no Z was sent: only where it was, with no second sentence about the hand-set depth',
    W({ moves: 0, z: 6.0 }) === 'به نازل ۱ فرمان Z فرستاده نشد و روی همان عمق قبلی‌اش ۶٫۰۰ میلی‌متر است (دستور داده‌شده، نه اندازه‌گیری‌شده).', W({ moves: 0, z: 6.0 }));
}
{
  // The confirm of the focus: the figures it states are derived from the run, not constants - the worst case of one lost datagram, the first move,
  // the wait of the form, and that a bad scene is only refused after the last depth.
  const { h } = focusRig({ h: { inputs: { vcalZMsPerMm: '250' } } });
  await h.run('vcalFocus()');
  const ct = h.confirms[0] || '';
  report('focus confirm: the first move (2.00 mm up, to 4.00) is the biggest, and the worst case of that one datagram being lost is 8.50 mm under home, 2.50 mm under the hand-set depth',
    ct.includes('اول یک بار ۲٫۰۰ mm به بالا تا ۴٫۰۰ mm (بزرگ‌ترین فرمان همین است)') && ct.includes('اگر همان فرمان اولِ بالا (۲٫۰۰ mm) گم شود') && ct.includes('نازل واقعی می‌تواند تا ۸٫۵۰ mm زیر خانه (۲٫۵۰ mm پایین‌تر از عمق شما) برود')
      && ct.includes('حد بالا روی فرمان‌های فرستاده‌شده است، نه روی خود بالابر'), ct);
  report('... the wait after every Z is the form\'s (250 ms per mm here) with the 300 ms base, and says the board does not report the end of a move',
    ct.includes('بعد از هر فرمان Z صبر می‌شود: ۳۰۰ ms به‌اضافه‌ی ۲۵۰ ms برای هر mm (عددی که در کادر ۲ نوشته‌اید)') && ct.includes('برد هد پایان حرکت را خبر نمی‌دهد'), ct);
  report('... a picture with no signal, a white one or an unstable brightness is only refused after the LAST depth, so the window is walked to its bottom (at most 13 Z commands) and the nozzle then goes back',
    ct.includes('فقط بعد از آخرین عمق رد می‌شود') && ct.includes('پس بازه تا ته پیموده می‌شود (حداکثر ۱۳ فرمان Z) و بعد نازل برمی‌گردد'), ct);
  report('... the confirm of a first run has no warning about an earlier run, and states the gantry and R do not move (once, by the confirm; the focus line says R and the other Z lifts)',
    !ct.includes('فوکوس خودکار قبلی این نازل وسط کار تمام شد') && (ct.match(/گانتری حرکت نمی‌کند/g) || []).length === 1 && ct.includes('R نمی‌چرخد و از Z ها فقط Z نازل ۱ جابه‌جا می‌شود'), ct);
  // a nozzle hand-set 1.5 mm under home: the first move is 1.25 mm, so the worst case is 3.25 mm under home (1.75 mm under the hand-set depth)
  const low = focusRig({ status: FOCUS_STATUS({ z: { z_1: 150, z_2: 0, z_3: 0 } }), sess: { zRef: 1.5, raise: [] } });
  await low.h.run('vcalFocus()');
  const lt = low.h.confirms[0] || '';
  report('... derived, not constant: at a hand-set depth of 1.50 mm the first move is 1.25 mm (to 0.25) and the worst case 3.25 mm under home, 1.75 mm under the hand-set depth',
    lt.includes('اول یک بار ۱٫۲۵ mm به بالا تا ۰٫۲۵ mm') && lt.includes('اگر همان فرمان اولِ بالا (۱٫۲۵ mm) گم شود') && lt.includes('نازل واقعی می‌تواند تا ۳٫۲۵ mm زیر خانه (۱٫۷۵ mm پایین‌تر از عمق شما) برود') && !lt.includes('۸٫۵۰'), lt);
}
{
  // A run that ended in the middle leaves the nozzle at the last depth sent; the status then believes it, the next run takes it as the hand-set depth - and
  // its confirm says so. Two runs on one page, the first ended by a picture that was too old.
  for (const [name, rigOpts, z, zRef2, dir, mm] of [
    ['4.50 (1.50 mm above the depth the operator set)', { n: 3 }, 4.5, 4.5, 'بالاتر', '۱٫۵۰'],
    ['6.25 (0.25 mm below it)', { n: 10, score: z => 1e-5 * z }, 6.25, 6.25, 'پایین‌تر', '۰٫۲۵'],
  ]) {
    let cur = focusSession({ sampleHook: (() => { let c = 0; return () => (++c === rigOpts.n ? { ok: false, reason: 'camera_stale', detail: { cam: 'bottom', age: 4.2 } } : undefined); })(), score: rigOpts.score });
    let asked = 0;
    const h = harness({ status: FOCUS_STATUS(), begin: () => cur.begin(), sample: (i, b) => cur.sample(i, b), finish: () => cur.finish(), confirm: () => ++asked === 1 });
    const r1 = await h.run('vcalFocus()');
    const left = h.page('VCAL.focusLeft');
    cur = focusSession({ zRef: zRef2, raise: [] });
    const r2 = await h.run('vcalFocus()');
    const c2 = h.confirms[1] || '';
    const bad = [];
    if (r1 !== false || h.status.z_heights.z_1 !== Math.round(z * 100)) bad.push(`first run: ${r1}, the status says ${h.status.z_heights.z_1}`);
    if (!left || left.nozzle !== 1 || Math.abs(left.z - z) > 1e-9 || Math.abs(left.zRef - 6.0) > 1e-9) bad.push(`remembered ${canon(left)}`);
    if (r2 !== false || h.confirms.length !== 2) bad.push(`second run: ${r2}, ${h.confirms.length} confirms`);
    for (const w of [`⚠ فوکوس خودکار قبلی این نازل وسط کار تمام شد و آن را روی ${fdig(z)} mm گذاشت، نه روی ${fdig(6)} mm که خودتان گذاشته بودید (${mm} mm ${dir}؛ فقط فرمان)`,
      `این اجرا همین ${fdig(z)} mm را «عمق شما» می‌گیرد`, 'اگر نمی‌خواهید، لغو کنید و نازل را با دکمه‌های Z به عمق خودتان برگردانید']) if (!c2.includes(w)) bad.push(`missing «${w}»`);
    // a declined confirm moved nothing, so it keeps what was remembered for the next one
    const keep = h.page('VCAL.focusLeft');
    if (!keep || Math.abs(keep.z - z) > 1e-9) bad.push(`after the declined run: ${canon(keep)}`);
    report(`focus: a run that ended in the middle at ${name}: the page remembers it, and the next run's confirm warns that the nozzle was left there and that this depth is now «your depth»`, bad.length === 0, `${bad.join('; ')} :: ${c2.slice(0, 300)}`);
  }
  // a successful run forgets it; a run that ends after the restore (a fail verdict) leaves nothing to warn about
  let cur = focusSession({ sampleHook: (() => { let c = 0; return () => (++c === 3 ? { ok: false, reason: 'camera_stale', detail: { cam: 'bottom', age: 4.2 } } : undefined); })() });
  const h = harness({ status: FOCUS_STATUS(), begin: () => cur.begin(), sample: (i, b) => cur.sample(i, b), finish: () => cur.finish() });
  await h.run('vcalFocus()');
  const had = h.page('VCAL.focusLeft') !== null;
  h.cam.cancelled.clear();      // the twin\'s session id is always s1, and the first run cancelled it
  cur = focusSession({ zRef: 4.5, raise: [], stopFail: 'focus_flat', failAt: 4 });
  await h.run('vcalFocus()');
  report('focus: after a run that ended in the middle, a run that FAILS its scan (the service sends the restore) leaves nothing remembered - the nozzle is at the depth that run took as its own', had && h.page('VCAL.focusLeft') === null, canon(h.page('VCAL.focusLeft')));
  // (a mid-way end again, then a success: the success forgets it)
  h.status.z_heights.z_1 = 450;
  let c = 0;
  cur = focusSession({ zRef: 4.5, raise: [], sampleHook: () => (++c === 3 ? { ok: false, reason: 'camera_stale', detail: { cam: 'bottom', age: 4.2 } } : undefined) });
  h.cam.cancelled.clear();
  await h.run('vcalFocus()');
  const had2 = h.page('VCAL.focusLeft') !== null;
  h.cam.cancelled.clear();
  const zr = cur.sent;       // where the mid-way end left the nozzle: the status believes it, the next run takes it as its own depth; the peak is 1 mm above it
  h.status.z_heights.z_1 = Math.round(zr * 100);
  cur = focusSession({ zRef: zr, raise: [], score: z => 4e-4 - 1.5e-4 * Math.abs(z - (zr - 1.0)) });
  const rOk = await h.run('vcalFocus()');
  report('... and a successful one leaves nothing remembered either', had2 && rOk === true && h.page('VCAL.focusLeft') === null, `${had2} ${rOk} ${canon(h.page('VCAL.focusLeft'))} :: ${ftext(h).slice(0, 200)}`);
}
{
  // The nozzle list says which nozzle the last head reset did not see go up, and the line under it says what that means for the button.
  const h = harness({ status: FOCUS_STATUS() });
  h.page('machineState.z_homed = true; machineState.z_unhomed = [2]');
  h.els.get('vcalFocusNoz').value = '2';
  h.page('vcalFocusRender()');
  const note2 = h.els.get('vcalFocusNozNote').textContent;
  h.els.get('vcalFocusNoz').value = '1';
  h.page('vcalFocusRender()');
  const note1 = h.els.get('vcalFocusNozNote').textContent;
  report('the nozzle line: for a nozzle the head reset did not see go up it says that its height is unknown and the focus will not start for it; for another nozzle it does not',
    note2.includes('⚠ ریست هد بالا رفتن این نازل را ندید، پس ارتفاعش معلوم نیست و فوکوس خودکار برایش شروع نمی‌شود') && !note1.includes('⚠') && note1.includes('نازلی که با دست روی دوربین پایین گذاشته‌اید'), `${note2} | ${note1}`);
  h.page('machineState.z_homed = false');
  h.els.get('vcalFocusNoz').value = '2';
  h.page('vcalFocusRender()');
  report('... and before the heads were ever homed it says nothing about a nozzle that missed its sensor (the list means nothing before a head reset)', !h.els.get('vcalFocusNozNote').textContent.includes('⚠'));
}
{
  // The job log keeps its own line for the one-sentence warning that the peak is not proof of the tip; a failed run has none; an unknown reason is named as unknown.
  const ok = focusRig({});
  await ok.h.run('vcalFocus()');
  const logOk = ok.h.page('VCAL.log');
  report('the report of a success has the warning as a line of its own («⚠ قله‌ی امتیاز ثابت نمی‌کند که نوک است...») in the page\'s log', logOk.filter(l => l.startsWith('⚠ قله‌ی امتیاز ثابت نمی‌کند که نوک است')).length === 1, canon(logOk.map(l => plain(l).slice(0, 40))));
  const bad = focusRig({ sess: { stopFail: 'focus_flat', failAt: 10, score: z => (z === 5.0 ? 1e-4 + 3e-6 : 1e-4), failExtra: { range: 3e-6, sigma: 1.2e-6 } } });
  await bad.h.run('vcalFocus()');
  report('... and a failed run has none', !bad.h.page('VCAL.log').some(l => plain(l).includes('قله‌ی امتیاز ثابت نمی‌کند')));
  const unk = focusRig({ sess: { stopFail: 'focus_from_the_future', failAt: 4 } });
  await unk.h.run('vcalFocus()');
  const line = unk.h.logs.filter(l => l.includes('فوکوس نوک')).pop() || '';
  const flat = bad.h.logs.filter(l => l.includes('فوکوس نوک')).pop() || '';
  report('the job log line of a failed run names the reason in a few words and keeps its id; a reason the page has no short text for is «دلیل ناشناخته (<id>)», never undefined',
    line.includes('پیدا نشد: دلیل ناشناخته (focus_from_the_future) (گزارش، چیزی ذخیره نشد)') && flat.includes('پیدا نشد: امتیاز تخت (focus_flat) (گزارش، چیزی ذخیره نشد)') && noJunk(line), `${line} | ${flat}`);
}
{
  // The warn-note of the block: what it says the focus moves and does not, and where a lost first datagram takes the nozzle.
  const start = html.indexOf('<div class="sub" id="vcalFocusBlock">');
  const b2 = html.indexOf('<div class="sub" id="vcalB2">', start);
  const sub = html.slice(start, b2);
  const note = (/<div class="warn-note">([\s\S]*?)<\/div>/.exec(sub) || ['', ''])[1];
  const head = (/<span class="note">([\s\S]*?)<\/span>/.exec(sub) || ['', ''])[1];
  report('the warn-note says that the gantry and R do not move and that of the Z lifts only ONE nozzle\'s is moved, the 1 mm limit is per command, the server\'s Z limit also holds, and the first-datagram worst case (2.5 mm under the hand-set depth)',
    ['فوکوس خودکار گانتری و R را حرکت نمی‌دهد و از Z ها فقط Z یک نازل را می‌برد', 'در هیچ فرمانی بیش از ۱ mm پایین‌تر از آن', 'هرگز از حداکثر عمق Z سرور هم بیشتر', 'تا ۲٫۵ mm پایین‌تر از عمق شما', 'بردها دریافت فرمان را تأیید نمی‌کنند'].every(w => note.includes(w)), note.slice(0, 200));
  report('... and it no longer says the whole program moves Z of «nozzle 1» (that was the block 3 sentence): it names no single nozzle number', !note.includes('نازل ۱'), note.slice(0, 120));
  report('the block\'s lead-in points at the monitor in block 2 by its button\'s name, which exists there', head.includes('«پایش تیزی»') && head.includes('کادر ۲') && html.includes('id="vcalSharpLive"') && html.indexOf('id="vcalSharpLive"') > b2, head);
}
{
  // The server's own Z limit (status.z_cfg.z_max_down_mm) cuts the bottom of the window; the page forwards it to the service only for a focus.
  const mk = (limit, zref, sessOpts) => focusRig({ status: Object.assign(FOCUS_STATUS({ z: { z_1: Math.round(zref * 100) } }), { z_cfg: { z_pulses_per_mm: 100, nozzle_count: 8, z_max_down_mm: limit } }), sess: Object.assign({ zRef: zref }, sessOpts || {}) });
  const c = mk(6.2, 6.0, { zLimit: 6.2 });
  const r = await c.h.run('vcalFocus()');
  const begin = c.h.camCalls(/^\/session\/begin$/)[0];
  const ct = c.h.confirms[0] || '';
  const zs = c.h.ofKind('api').map(x => /^\/api\/head\/z-to\?nozzle=1&mm=(.+)$/.exec(x.path)).filter(Boolean).map(m => +m[1]);
  report('z_max_down_mm 6.2: the begin carries the limit, the window is cut at it (4.00 to 6.20, not 6.50), the confirm says the server\'s limit cut it, and no Z is deeper than 6.20',
    r === true && begin.body.status.z_cfg.z_max_down_mm === 6.2 && ct.includes('از ۴٫۰۰ تا ۶٫۲۰ mm') && ct.includes('ته بازه را حداکثر عمق Z سرور (۶٫۲۰ mm) بریده است') && zs.every(z => z <= 6.2 + 1e-9) && zs.includes(4) && c.sess.maxDepths === 9,
    `${r} ${zs.join(' ')} :: ${ct.slice(0, 200)}`);
  // the limit goes with a focus BEGIN only: not with its samples, and not with the begin of any other kind (their contract has no such field)
  const smp = c.h.camCalls(/\/sample$/);
  const pl = harness({});
  await pl.run('vcalPlate()');
  const pb = pl.camCalls(/^\/session\/begin$/)[0];
  report('... the samples of that run and the begin of another kind (a plate) do NOT carry it (z_cfg has the scale and nothing about a limit)',
    smp.length >= 5 && smp.every(x => !('z_max_down_mm' in (x.body.status.z_cfg || {}))) && pb && pb.body.status.z_cfg && !('z_max_down_mm' in pb.body.status.z_cfg) && pb.body.status.z_cfg.z_pulses_per_mm === 100,
    `${smp.length} samples; plate z_cfg ${pb && canon(pb.body.status.z_cfg)}`);
  report('... and the unclamped window of the same run does not say it (limit 42: the window is 4.00 to 6.50)', await (async () => {
    const u = mk(42, 6.0, { zLimit: 42 }); await u.h.run('vcalFocus()'); const t = u.h.confirms[0] || '';
    return t.includes('از ۴٫۰۰ تا ۶٫۵۰ mm') && !t.includes('بریده است');
  })());
  // a hand-set depth deeper than the limit: the page refuses on its own account (the service, handed the limit, refuses first with focus_window_too_short + z_max_mm)
  const d = await focusRefused('a hand-set depth of 6.50 where the server\'s Z limit is 6.20: refused by the page as the limit, before any command (a service that did not honour the limit)',
    { status: Object.assign(FOCUS_STATUS({ z: { z_1: 650 } }), { z_cfg: { z_pulses_per_mm: 100, nozzle_count: 8, z_max_down_mm: 6.2 } }), sess: { zRef: 6.5 } },
    ['عمقی که برای نازل تنظیم کرده‌اید از حداکثر عمقی که سرور برای Z می‌فرستد بیشتر است', 'بازگرداندن نازل هم رد می‌شد']);
  report('... nothing was sent to the machine for it', d.h.ofKind('api').length === 0);
  // a service that ignores the limit: the window it plans reaches 6.50, the page cuts at 6.20 and refuses the disagreement by name
  await focusRefused('the server\'s limit is 6.20 and the camera service planned a window down to 6.50 (it ignored the limit): refused as the absolute window',
    { status: Object.assign(FOCUS_STATUS(), { z_cfg: { z_pulses_per_mm: 100, nozzle_count: 8, z_max_down_mm: 6.2 } }), sess: { zLimit: null } }, ['بازه‌ی مطلق جواب سرویس دوربین']);
  // a service that cuts the window where the page did not: the same
  await focusRefused('the server\'s limit is 42 (nothing to cut) and the camera service cut the window at 6.20 anyway: refused as the absolute window',
    { sess: { zLimit: 6.2 } }, ['بازه‌ی مطلق جواب سرویس دوربین']);
}

{
  // focus_window_too_short with the server's Z limit as the cause (vision_session.focus_envelope: z_max_mm in the detail): two sentences of their own.
  const R = (reason, detail, status = 409) => ({ ok: false, reason, status, detail });
  await focusBeginRefused('focus_window_too_short, the server\'s Z limit (0.40 mm) cuts the window to 0.25 .. 0.40 mm, less than two steps',
    R('focus_window_too_short', { n: 1, room_mm: 0.15, need_mm: 0.5, z_ref_mm: 0.4, top_mm: 0.25, bottom_mm: 0.4, z_max_mm: 0.4 }),
    ['ته آن را حداکثر عمق Z سرور (۰٫۴۰ mm) بریده است', 'از ۰٫۲۵ mm تا ۰٫۴۰ mm', 'کمتر از دو گام (۰٫۵۰ mm)', 'کمی بالاتر بیاورید'], { status: FOCUS_STATUS({ z: { z_1: 40 } }), where: FWHERE_KEPT(0.4) });
  await focusBeginRefused('focus_window_too_short, the hand-set depth (6.50) is past the server\'s Z limit (6.20): the restore could not be sent',
    R('focus_window_too_short', { n: 1, room_mm: 2.0, need_mm: 0.5, z_ref_mm: 6.5, top_mm: 4.5, bottom_mm: 6.2, z_max_mm: 6.2 }),
    ['عمقی که برای نازل ۱ تنظیم کرده‌اید (۶٫۵۰ mm) از حداکثر عمقی که سرور برای Z می‌فرستد (۶٫۲۰ mm) بیشتر است', 'بازگرداندن نازل بعد از یک شکست رد می‌شد', 'بالاتر بیاورید'],
    { status: FOCUS_STATUS({ z: { z_1: 650 } }), where: FWHERE_KEPT(6.5) });
}

// ================================== the camera service's REAL answers, through the real page ==================================
// scripts/fixtures/focus_service_answers.json holds what camera_service.v2_dispatch (vision_session.FocusSession) ANSWERED to the requests this page
// sends: whole runs (the begin, every sample with its re-plan, the finish), the refusals at begin and in the middle of a run, and the live route's
// answers. NOTHING IN IT IS TYPED BY HAND: scripts/test_camera_v2.py (section 9) records it from FakeRig runs and fails when the file is out of date
// (FOCUS_REGEN_WIRE=1 rewrites it). The twin above is a model of the service; this is the service. They are fed to the REAL page code, and the machine
// server's guards (a model of webui-server.ps1, which is only READ here) answer the page's commands. What is proven: every op the service plans is
// executed by the page with exactly its fields; every sample is asked at the index the service planned, with the status keys the service was found
// to read; every answer reads as Persian with its own figures; and every Z command passes the server's guards (or is refused with a code the page words).
// EVERY NUMBER IS SIMULATED: no frame of this machine's camera has been scored and no nozzle has moved. FOCUS_WIRE_FILE points the test at another file
// (used to check that the test fails when the service's answers change).
const WIRE_PATH = process.env.FOCUS_WIRE_FILE ? resolve(process.env.FOCUS_WIRE_FILE) : join(root, 'scripts', 'fixtures', 'focus_service_answers.json');
const WIRE = JSON.parse(readFileSync(WIRE_PATH, 'utf8'));

// ---------------- the machine server's guards for a focus plan's ops: a model, read from webui-server.ps1 ----------------
// Each line below is quoted from the server; the model is only valid while the server still says this, so a change to any of them fails here and the
// model must be read again. /api/head/z-to: Test-Armed, the head, z_homed, a nozzle the last head reset did not home, the step count from the
// believed height, Get-NozzleZMoveRefusal (a STOP in both directions, then - for a move DOWN only - no ZMC, a moving gantry, a feeder stroke), and
// Move-NozzleZ's limits (below z_max_down_mm, above home). /api/camera/light: Set-Lamp (ON is refused under a STOP). A wait is the page's own.
const PS_ANCHORS = [
  '$steps = [int][Math]::Round($mmTarget * $headCfg.z_pulses_per_mm) - [int]$machineState.z_heights["z_$noz"]',
  'if (-not $machineState.z_homed) { Send-Refusal "Z position unknown - press Reset (or the head reset) first"; continue }',
  'if ($machineState.z_unhomed -and ($machineState.z_unhomed -contains $noz)) { Send-Refusal "Nozzle $noz did not reach its home sensor',
  'if ($steps -le 0) { return $null }',
  'if (-not $controllerConnected) { return (New-ActuatorRefusal "ZMC not connected - Z down waits',
  'if (-not (Test-AxesIdle)) { return (New-ActuatorRefusal "Gantry moving - Z down waits',
  'if ($feederBusy) { return (New-ActuatorRefusal "Feeder stroke still running - Z down waits',
  'if ($steps -eq 0) { return $null }\n    $sr = Get-StopRefusal',
  'if ($target -gt $maxSteps) {',
  'if ($target -lt 0) { return ("Nozzle $noz would go above Z home (top)',
  '$wantGantry = ($cam -eq "lower" -or $cam -eq "bottom" -or $cam -eq "both")',
  '$cmd = $(if ($on) { "10190q" } else { "10190k" })',
  'if ($on) {\n        $r = Get-StopRefusal',
  'if (Test-StopFlag) { return (New-ActuatorRefusal "A STOP is being carried out - nothing was sent." "stop_pending") }',
  'if (Test-ActuatorsHalted) { return (New-ActuatorRefusal "A STOP halted the machine - arm again before anything is switched on or moved. Nothing was sent." "stop_halted") }',
];
const psNorm = psText.replace(/\r\n/g, '\n');
const PS_HEAD = (() => {
  const seg = psNorm.slice(psNorm.indexOf('$headCfg = @{'));
  const num = k => Number(new RegExp(`${k} = (-?[0-9.]+)`).exec(seg)[1]);
  return { nozzleCount: num('nozzle_count'), ppm: num('z_pulses_per_mm'), zMaxDown: num('z_max_down_mm') };
})();
const PS_TIMING = (() => {
  const m = /\$zTimingCfg = @\{ base_ms = ([0-9.]+); ms_per_mm = ([0-9.]+);/.exec(psNorm);
  return m ? { base: Number(m[1]), perMm: Number(m[2]) } : null;
})();
report('the machine-server model is the server\'s: every guard line it models is still in webui-server.ps1, and its constants (nozzle count, pulses per mm, deepest Z, timing model) parse',
  PS_ANCHORS.every(a => psNorm.includes(a)) && PS_HEAD.ppm > 0 && PS_HEAD.zMaxDown > 0 && PS_HEAD.nozzleCount >= 1 && PS_TIMING && PS_TIMING.base > 0,
  `${PS_ANCHORS.filter(a => !psNorm.includes(a)).map(a => a.slice(0, 60)).join(' | ')} ${canon(PS_HEAD)} ${canon(PS_TIMING)}`);
// .NET's Math.Round is half-to-even; the model uses the same so a half-way product could not hide a difference.
const roundEven = x => { const f = Math.floor(x), d = x - f; return d > 0.5 ? f + 1 : d < 0.5 ? f : (f % 2 === 0 ? f : f + 1); };
// o: zmc (connected, default true), idle (gantry idle), feeder (a stroke queued), stop ('pending' | 'halted'), armed, zmcLostAfterZ (n: the ZMC is lost after the n-th Z command that was sent)
function psServer(status, o = {}) {
  const z = Object.assign({}, status.z_heights);
  const m = { z, o: Object.assign({ zmc: true, idle: true, feeder: false, stop: null, armed: true }, o), log: [], refused: [], sent: 0, downs: 0, minSteps: Infinity, maxSteps: -Infinity };
  const refuse = (text, code) => { m.refused.push({ text, code: code || null }); return { text, code: code || null }; };
  const stopRefusal = () => (m.o.stop === 'pending' ? refuse('A STOP is being carried out - nothing was sent.', 'stop_pending')
    : m.o.stop === 'halted' ? refuse('A STOP halted the machine - arm again before anything is switched on or moved. Nothing was sent.', 'stop_halted') : null);
  m.handle = path => {
    const u = new URL(path, 'http://machine');
    if (u.pathname === '/api/head/z-to') {
      if (!m.o.armed) return refuse('Not armed');
      const noz = parseInt(u.searchParams.get('nozzle'), 10), mm = Number(u.searchParams.get('mm'));
      if (!Number.isFinite(mm) || !Number.isInteger(noz)) return refuse(`the server cannot read this request: ${path}`);
      if (!status.z_homed) return refuse('Z position unknown - press Reset (or the head reset) first');
      if (Array.isArray(status.z_unhomed) && status.z_unhomed.includes(noz)) return refuse(`Nozzle ${noz} did not reach its home sensor in the last head reset, so its height is unknown - only up moves until it homes`);
      const cur = z['z_' + noz] === undefined ? 0 : z['z_' + noz];
      const steps = roundEven(mm * PS_HEAD.ppm) - cur;
      if (steps !== 0) {
        const sr = stopRefusal();
        if (sr) return sr;
        if (steps > 0) {
          if (!m.o.zmc) return refuse("ZMC not connected - Z down waits until the gantry's state can be read. Nothing was sent.", 'z_down_no_gantry_state');
          if (!m.o.idle) return refuse('Gantry moving - Z down waits for it to stop. Nothing was sent.', 'z_down_gantry_moving');
          if (m.o.feeder) return refuse('Feeder stroke still running - Z down waits until it has finished. Nothing was sent.', 'z_down_feeder_stroke');
        }
      }
      if (noz < 1 || noz > PS_HEAD.nozzleCount) return refuse(`Nozzle ${noz} is not fitted`);
      if (steps === 0) { m.log.push({ path, noz, from: cur, to: cur, mm: 0 }); return null; }
      const target = cur + steps, maxSteps = Math.round(PS_HEAD.zMaxDown * PS_HEAD.ppm);
      if (target > maxSteps) return refuse(`Nozzle ${noz} Z limit: ${target / PS_HEAD.ppm} mm requested, max ${PS_HEAD.zMaxDown} mm down`);
      if (target < 0) return refuse(`Nozzle ${noz} would go above Z home (top)`);
      z['z_' + noz] = target;
      m.minSteps = Math.min(m.minSteps, target);
      m.maxSteps = Math.max(m.maxSteps, target);
      if (steps > 0) m.downs++;
      m.log.push({ path, noz, from: cur, to: target, mm: Math.abs(steps) / PS_HEAD.ppm });
      m.sent++;
      if (m.o.zmcLostAfterZ !== undefined && m.sent >= m.o.zmcLostAfterZ) m.o.zmc = false;
      return null;
    }
    if (u.pathname === '/api/camera/light') {
      const cam = String(u.searchParams.get('cam') || '').toLowerCase();
      if (Number(u.searchParams.get('state')) === 1) { const sr = stopRefusal(); if (sr) return sr; }
      m.log.push({ path, lamp: cam, on: Number(u.searchParams.get('state')) === 1 });
      return null;
    }
    return refuse(`a route a focus plan may not use: ${u.pathname}`);
  };
  return m;
}
// The ops of a recorded run, as the page and the service's own play() execute them: the begin's plan, spliced at each measure by that sample's
// replace_remaining; it ends at a refused sample.
function execOps(T) {
  let steps = clone(T.begin.answer.steps);
  const out = [];
  let k = 0;
  for (let j = 0; j < steps.length; j++) {
    const op = steps[j];
    out.push(op);
    if (op.op !== 'measure') continue;
    const s = (T.samples || [])[k++];
    if (!s || s.answer.ok === false) break;
    if (Array.isArray(s.answer.replace_remaining)) steps = steps.slice(0, j + 1).concat(s.answer.replace_remaining);
  }
  return out;
}
const opPath = op => (op.op === 'z' ? `/api/head/z-to?nozzle=${op.nozzle}&mm=${Number.isFinite(op.mm) ? op.mm.toFixed(4) : 'missing'}` : op.op === 'light' ? `/api/camera/light?cam=${encodeURIComponent(op.cam)}&state=${op.state}` : null);
// The fields of each op kind the page's executor reads (and the ones that only ride along): a field the service adds that is not here is for a person to read first.
const OP_FIELDS = {
  light: { need: ['op', 'i', 'cam', 'state'], extra: ['why_fa'] },
  z: { need: ['op', 'i', 'nozzle', 'mm'], extra: ['why_fa'] },
  wait: { need: ['op', 'i', 'ms'], extra: ['why_fa'] },
  measure: { need: ['op', 'i', 'what', 'cam', 'frames', 'nozzle', 'stage', 'z_mm'], extra: ['why_fa', 'pose'] },
};
function opFieldProblems(op, where) {
  const spec = OP_FIELDS[op.op];
  if (!spec) return [`${where}: an op the page cannot execute: ${op.op}`];
  const bad = [];
  for (const k of spec.need) if (!(k in op)) bad.push(`${where}: ${op.op} lacks ${k}`);
  for (const k of Object.keys(op)) if (!spec.need.includes(k) && !spec.extra.includes(k)) bad.push(`${where}: ${op.op} has a field the page does not read: ${k}`);
  const fin = v => typeof v === 'number' && Number.isFinite(v);
  if (op.op === 'z' && !(Number.isInteger(op.nozzle) && fin(op.mm) && op.mm >= 0)) bad.push(`${where}: z with nozzle ${op.nozzle}, mm ${op.mm}`);
  if (op.op === 'wait' && !(fin(op.ms) && op.ms >= 0)) bad.push(`${where}: wait ${op.ms}`);
  if (op.op === 'light' && !(typeof op.cam === 'string' && (op.state === 0 || op.state === 1))) bad.push(`${where}: light ${op.cam} ${op.state}`);
  if (op.op === 'measure' && !(op.what === 'focus' && op.cam === 'bottom' && Number.isInteger(op.nozzle) && fin(op.z_mm) && (op.stage === 'scan' || op.stage === 'verify'))) bad.push(`${where}: measure ${canon(op)}`);
  return bad;
}
// One recorded run (or a run that ends at a refused sample) through vcalFocus() on the real page. o.ps: the server model's state; o.h: the harness's.
async function replayRun(T, o = {}) {
  const status = Object.assign(clone(T.begin.request.status), { gantry_enabled: true, datum_set: true, moving: false });
  const server = psServer(status, o.ps || {});
  const asked = [], mism = [];
  let k = 0;
  const h = harness(Object.assign({
    status,
    inputs: { vcalFocusNoz: String(T.begin.request.params.nozzle), vcalZMsPerMm: String(T.begin.request.params.z_ms_per_mm) },
    begin: body => { asked.push('begin'); return clone(T.begin.answer); },
    sample: (i, body) => {
      const want = (T.samples || [])[k++];
      asked.push('sample');
      if (!want || want.request.i !== i) { mism.push(`sample #${k}: the page asked for i=${i}; the service's run has ${want ? 'i=' + want.request.i : 'no such sample'}`); return { ok: false, reason: 'internal_error', abort: true, detail: { why: 'replay' } }; }
      return clone(want.answer);
    },
    finish: () => clone(T.finish.answer),
    api: path => { const r = server.handle(path); return r ? { armed: true, error: r.text, code: r.code } : 'default'; },
    camHook: (rec, hh) => { rec.at = hh.clock.now; return undefined; },
    look: () => ({ ok: true, sharpness: 33.3, r_px: 21, u: 600, v: 500, seq: 7 }),
  }, o.h || {}));
  const result = await h.run('vcalFocus()');
  return { h, result, asked, mism, server, status, text: ftext(h) };
}
// Everything a run of the real service must satisfy on the page; [] when it does.
function runProblems(T, R, expectOk) {
  const bad = [];
  const { h, server } = R;
  const N = T.begin.request.params.nozzle, ppm = PS_HEAD.ppm;
  if (R.result !== expectOk) bad.push(`the run ended ${R.result}, not ${expectOk}`);
  if (R.mism.length) bad.push(R.mism.join('; '));
  if (h.errors.length) bad.push('page errors: ' + h.errors.map(e => e.message).join('|'));
  // the begin request: kind, params, calib null, and the status the page read, key for key as the service was sent it
  const begins = h.camCalls(/^\/session\/begin$/);
  if (begins.length !== 1) bad.push(`${begins.length} begins`);
  else {
    const b = begins[0].body;
    if (canon(Object.keys(b).sort()) !== canon(['calib', 'kind', 'params', 'status'])) bad.push(`begin keys ${Object.keys(b)}`);
    if (b.kind !== 'focus') bad.push(`kind ${b.kind}`);
    if (canon(b.params) !== canon(T.begin.request.params)) bad.push(`begin params ${canon(b.params)} != ${canon(T.begin.request.params)}`);
    if (b.calib !== null) bad.push('the focus sends calib: ' + canon(b.calib));
    for (const key of WIRE.status_keys_read.begin) if (!(key in b.status)) bad.push(`the begin status lacks ${key}, which the service reads`);
    if (canon(b.status) !== canon(T.begin.request.status)) bad.push(`the begin status is not the one the service was recorded with: ${canon(b.status).slice(0, 160)}`);
  }
  // every sample: at the index the service planned, with the keys it reads
  const sreq = h.camCalls(/\/sample$/);
  if (sreq.length !== (T.samples || []).length) bad.push(`${sreq.length} samples asked, ${(T.samples || []).length} in the service's run`);
  sreq.forEach((c, n) => {
    const want = (T.samples || [])[n];
    if (!want) return;
    if (canon(Object.keys(c.body).sort()) !== canon(['i', 'status'])) bad.push(`sample #${n + 1} body keys ${Object.keys(c.body)}`);
    if (c.body.i !== want.request.i) bad.push(`sample #${n + 1} asked i=${c.body.i}, the service planned ${want.request.i}`);
    for (const key of WIRE.status_keys_read.sample) if (!(key in c.body.status)) bad.push(`sample #${n + 1} status lacks ${key}`);
    if (canon(Object.keys(c.body.status).sort()) !== canon(want.request.status_keys)) bad.push(`sample #${n + 1} status keys ${Object.keys(c.body.status).sort()} != ${want.request.status_keys}`);
  });
  // every op the service planned is executed, with exactly its fields: the commands the page sent are the plan's, in order
  const ops = execOps(T);
  ops.forEach((op, j) => bad.push(...opFieldProblems(op, `op ${j}`)));
  const want = ops.map(opPath).filter(Boolean), got = h.ofKind('api').map(c => c.path);
  if (canon(want) !== canon(got)) bad.push(`commands sent ${canon(got).slice(0, 220)} != the plan's ${canon(want).slice(0, 220)}`);
  // the page's waits and the server's timing model: the sample comes after both
  const waitBefore = [];
  let acc = 0;
  ops.forEach(op => { if (op.op === 'wait') acc += op.ms; else if (op.op === 'z' && op.nozzle === N) acc = 0; else if (op.op === 'measure') waitBefore.push(acc); });
  const zlog = server.log.filter(l => l.noz !== undefined && !l.refused);
  let zi = 0, raiseDone = 0, last = null, first = true, sn = 0;
  for (const c of h.calls) {
    if (c.kind === 'api') {
      const m = /z-to\?nozzle=(\d+)/.exec(c.path);
      if (!m) continue;
      const l = zlog[zi++];
      if (!l) continue;                                     // a refused command is not in the log
      const busy = PS_TIMING.base + PS_TIMING.perMm * l.mm;
      if (+m[1] !== N) raiseDone = Math.max(raiseDone, c.at + busy);
      else {
        if (first && c.at < raiseDone) bad.push(`nozzle ${N} moved ${raiseDone - c.at} ms before the other nozzles' raise was done (the server's timing model)`);
        first = false;
        last = { at: c.at, busy };
      }
    } else if (c.kind === 'cam' && /\/sample$/.test(c.path)) {
      const need = waitBefore[sn++];
      if (!last) { bad.push('a sample before any Z of the nozzle'); continue; }
      const gap = c.at - last.at;
      if (gap < last.busy) bad.push(`sample #${sn} came ${Math.round(gap)} ms after the Z, before the server's timing model (${last.busy} ms) says it is done`);
      if (need !== undefined && (gap < need || gap > need + 600)) bad.push(`sample #${sn}: ${Math.round(gap)} ms after the Z, the plan's waits are ${need} ms`);
    }
  }
  // the server's guards: nothing refused, nothing outside 0 .. the deepest allowed, the chosen nozzle never below the window's bottom, the end where the service says
  if (server.refused.length) bad.push('the server would have refused: ' + server.refused.map(r => `${r.code || r.text}`).join(', '));
  const env = T.begin.answer.envelope.focus;
  const chosen = server.log.filter(l => l.noz === N);
  if (chosen.some(l => l.to > Math.round(env.window_abs_mm[1] * ppm) || l.to < 0)) bad.push('the nozzle went outside the window the service confirmed');
  if (server.maxSteps > Math.round(PS_HEAD.zMaxDown * ppm) || server.minSteps < 0) bad.push('a Z step outside 0 .. the deepest the server allows');
  if (canon(server.z) !== canon(h.status.z_heights)) bad.push(`the server model's heights ${canon(server.z)} are not the page's ${canon(h.status.z_heights)}`);
  const fin = T.finish && T.finish.answer;
  if (fin && fin.ok) {
    const endSteps = fin.verdict === 'ok' ? fin.result.peak_steps : fin.result.z_ref_steps;
    if (server.z['z_' + N] !== endSteps) bad.push(`the nozzle ends at ${server.z['z_' + N]} steps, the service says ${endSteps}`);
    if (h.camCalls(/\/finish$/).length !== 1) bad.push('finish not asked once');
  }
  if (h.camCalls(/\/cancel$/).length && expectOk !== false) bad.push('a cancel in a finished run');
  return bad;
}
const wireRunNames = Object.keys(WIRE.runs);
report('the recorded answers: the ok run, the eight fail reasons, the refusals at begin and in the middle of a run, and the live route, each present',
  canon([...wireRunNames].sort()) === canon(['focus_dark', 'focus_exposure_unstable', 'focus_flat', 'focus_low_prominence', 'focus_peak_above_window', 'focus_peak_below_window', 'focus_saturated', 'focus_verify_failed', 'ok_clamped', 'ok_peak'].sort())
  && canon(Object.keys(WIRE.begin_refusals).sort()) === canon(['bad_request:nozzle', 'focus_window_too_short', 'focus_window_too_short:z_max', 'nozzle_unhomed', 'ref_focus_not_set:nozzle_up', 'ref_focus_not_set:not_homed', 'session_busy', 'z_scale_unknown'].sort())
  && canon(Object.keys(WIRE.sample_refusals).sort()) === canon(['camera_stale', 'focus_no_signal', 'not_found', 'not_settled', 'pose_mismatch'].sort())
  && canon(Object.keys(WIRE.route).sort()) === canon(['camera_stale', 'focus_dark', 'focus_no_signal', 'not_settled', 'ok', 'unresolved'].sort()), wireRunNames.join(','));
const REPLAYS = {};
for (const name of wireRunNames) REPLAYS[name] = await replayRun(WIRE.runs[name]);
// ---- every field the page reads from the service's answers is in the REAL answers (the lists are kept here and each name is found in the page's focus code, so a list cannot rot)
{
  const fnSrc = name => { const a = html.indexOf(`function ${name}(`); const b = html.indexOf('\nfunction ', a + 1), c = html.indexOf('\nasync function ', a + 1); return a < 0 ? '' : html.slice(a, Math.min(...[b, c].filter(x => x > 0))); };
  const SRC = ['vcalFocusFig', 'vcalFocusLiveFa', 'vcalFocusSample', 'vcalFocusSetup', 'vcalFocusFinish', 'vcalFocusShow', 'vcalFocusSeries', 'vcalFocusStart'].map(fnSrc).join('\n');
  const ENV_READ = ['nozzle', 'z_ref_mm', 'window_rel_mm', 'window_abs_mm', 'step_mm', 'max_depths', 'max_z_moves'];
  const LIVE_ALWAYS = ['stage', 'nozzle', 'z_mm', 'depth_k', 'depth_max', 'best_mm', 'falls'], LIVE_SCORED = ['score', 'sat'];
  const FIN_TOP = ['verdict', 'reason', 'detail', 'result'];
  const FIN_READ = ['peak_mm', 'best_mm', 'deepest_mm', 'depths_mm', 'scores', 'sigmas', 'means', 'sats', 'mean_drift_rel', 'verify', 'window_abs_mm', 'moves', 'left_at_mm'];
  const unread = [...ENV_READ, 'z_max', ...LIVE_ALWAYS, ...LIVE_SCORED, ...FIN_TOP, ...FIN_READ].filter(k => !SRC.includes(k));
  report('the fields this test lists as read by the page are the ones its focus code names (the lists cannot rot)', SRC.length > 8000 && SRC.length < 40000 && unread.length === 0, unread.join(', ') || `${SRC.length} chars`);
  const fin = v => typeof v === 'number' && Number.isFinite(v);
  const lacks = [];
  for (const [name, T] of Object.entries(WIRE.runs)) {
    const e = T.begin.answer.envelope;
    for (const k of ENV_READ) if (!(e.focus && k in e.focus)) lacks.push(`${name}: envelope.focus.${k}`);
    if (!(Array.isArray(e.z_max) && e.z_max.some(o => o && o.nozzle === e.focus.nozzle && fin(o.mm)))) lacks.push(`${name}: envelope.z_max for the nozzle`);
    T.samples.forEach((s, n) => {
      const l = s.answer.live;
      if (!l || typeof l !== 'object') { lacks.push(`${name} sample ${n}: no live`); return; }
      for (const k of LIVE_ALWAYS) if (!(k in l)) lacks.push(`${name} sample ${n}: live.${k}`);
      if (name !== 'focus_dark') for (const k of LIVE_SCORED) if (!(k in l)) lacks.push(`${name} sample ${n}: live.${k}`);
    });
    const fa = T.finish.answer, r = fa.result || {};
    for (const k of FIN_TOP) if (!(k in fa)) lacks.push(`${name}: finish.${k}`);
    for (const k of FIN_READ) if (!(k in r)) lacks.push(`${name}: finish.result.${k}`);
  }
  report('REAL answers, every run: every field the page reads is in the begin envelope, in each sample\'s live and in the finish (a scored frame also has score and sat)', lacks.length === 0, lacks.slice(0, 6).join(' | '));
  const T = WIRE.runs.ok_peak, r = T.finish.answer.result, v = r.verify || {};
  const num = [];
  T.samples.forEach((s, n) => { for (const k of ['z_mm', 'score', 'depth_k', 'depth_max', 'best_mm', 'falls', 'sat']) if (!fin(s.answer.live[k])) num.push(`sample ${n} live.${k}=${s.answer.live[k]}`); });
  for (const k of ['peak_mm', 'best_mm', 'deepest_mm', 'mean_drift_rel', 'moves', 'left_at_mm']) if (!fin(r[k])) num.push(`result.${k}=${r[k]}`);
  const series = ['depths_mm', 'scores', 'sigmas', 'means', 'sats'];
  for (const k of series) if (!(Array.isArray(r[k]) && r[k].length > 0 && r[k].every(fin))) num.push(`result.${k} is no list of numbers`);
  if (series.some(k => Array.isArray(r[k]) && r[k].length !== r.depths_mm.length)) num.push('the series differ in length');
  for (const k of ['score', 'need', 'depth_mm']) if (!fin(v[k])) num.push(`result.verify.${k}=${v[k]}`);
  if (!(Array.isArray(r.window_abs_mm) && r.window_abs_mm.length === 2 && r.window_abs_mm.every(fin))) num.push('result.window_abs_mm');
  report('REAL answers, the ok run: the fields the page reads are numbers (a finite number where it prints one, lists of one length for the curve)', num.length === 0, num.slice(0, 6).join(' | '));
  const dflt = /id="vcalZMsPerMm"[^>]*\svalue="([0-9.]+)"/.exec(html), pp = WIRE.page_params;
  const win = REPLAYS.ok_peak.h.page('VCAL_FOCUS_WINDOW_MM'), sel = /id="vcalFocusNoz"[^>]*>\s*<option value="(\d+)" selected/.exec(html);
  report('the page\'s own defaults (the Z wait input, the window, the nozzle) are the params the recorded runs were made with (page_params of the file)',
    !!dflt && +dflt[1] === pp.z_ms_per_mm && canon(win) === canon(pp.window_mm) && !!sel && +sel[1] === pp.nozzle, `${dflt && dflt[1]} / ${canon(win)} / ${sel && sel[1]} vs ${canon(pp)}`);
}
{
  const T = WIRE.runs.ok_peak, R = REPLAYS.ok_peak;
  const bad = runProblems(T, R, true);
  report('REAL answers, the ok run: the page sends the begin the service was recorded with, asks every sample at the index the service planned, sends exactly the plan\'s Z and lamp commands, waits as the plan says, and ends ok with the nozzle where the service says', bad.length === 0, bad.join(' | '));
  const fin = T.finish.answer.result, t = R.text;
  const mm = x => plain(R.h.page(`vcalMm(${x})`)), sc = x => plain(R.h.page(`vcalSc(${x})`)), nn = (x, d) => plain(R.h.page(`vcalN(${x}, ${d})`));
  const tt = txt(t);
  const want = [mm(fin.peak_mm), mm(fin.best_mm), `${nn(fin.depths_mm.length, 0)} عمق بررسی شد`, mm(fin.deepest_mm), sc(fin.verify.score), sc(fin.verify.need), `${nn(fin.moves, 0)} فرمان Z از حداکثر ${nn(T.begin.answer.envelope.focus.max_z_moves, 0)}`];
  const miss = want.filter(w => !tt.includes(txt(w)));
  report('REAL answers, the ok run: the report names the peak, the best depth, the number of depths and Z commands, the deepest depth and the verify score against its need - all from the service\'s own numbers, in Persian digits', miss.length === 0 && noJunk(t) && !/focus_[a-z_]+/.test(t), `${miss.join(' | ')} :: ${t.slice(0, 300)}`);
  report('REAL answers, the ok run: the page and the service agree on the count of Z commands and on where the nozzle was left - neither of the two disagreement warnings is shown', !t.includes('شمرده') && !t.includes('می‌گوید نازل روی'), t.slice(0, 300));
  report('REAL answers, the ok run: the monitor-free tip check that follows an ok run was asked once, as a look (no command)', R.h.camCalls(/^\/tip\?cam=bottom$/).length === 1, `${R.h.camCalls(/^\/tip/).length}`);
}
for (const name of wireRunNames.filter(n => !n.startsWith('ok_'))) {
  const T = WIRE.runs[name], R = REPLAYS[name];
  const bad = runProblems(T, R, false);
  const d = T.finish.answer.detail, t = R.text, tt = txt(t);
  const mm = x => plain(R.h.page(`vcalMm(${x})`)), sc = x => plain(R.h.page(`vcalSc(${x})`)), nn = (x, dg) => plain(R.h.page(`vcalN(${x}, ${dg})`));
  // the figures the service put in the detail: each is in the page's words, written by the page's own formatters
  const FIGS = {
    focus_dark: () => [mm(d.z_mm), nn(d.mean, 1), nn(d.min, 0)],
    focus_flat: () => [sc(d.range), sc(d.sigma)],
    focus_peak_above_window: () => [mm(d.top_mm)],
    focus_peak_below_window: () => [mm(d.bottom_mm)],
    focus_low_prominence: () => [nn(d.ratio, 2), nn(d.sigma_units, 1), nn(d.need_ratio, 2), nn(d.need_sigma, 0)],
    focus_saturated: () => [nn(d.sat * 100, 1), nn(d.max * 100, 1)],
    focus_exposure_unstable: () => [nn(d.drift * 100, 1), nn(d.max * 100, 0)],
    focus_verify_failed: () => [mm(d.depth_mm), sc(d.got), sc(d.need)],
  };
  const miss = (FIGS[name] ? FIGS[name]() : []).filter(w => !tt.includes(txt(w)));
  const lacks = [];
  if (!tt.includes(txt('رفع:'))) lacks.push('no way out («رفع:»)');
  if (!tt.includes(txt(mm(T.begin.request.status.z_heights.z_1 / PS_HEAD.ppm)))) lacks.push('does not say where the nozzle was left (the hand-set depth)');
  if (!tt.includes('نازل ۱')) lacks.push('does not name the nozzle');
  if (t.includes('برگرداندن نازل به عمق شما فرستاده نشد')) lacks.push('says the restore was not sent');
  if (t.includes('شمرده') || t.includes('می‌گوید نازل روی')) lacks.push('a disagreement warning');
  if (!noJunk(t) || /focus_[a-z_]+/.test(t)) lacks.push('junk or an id in the words');
  report(`REAL answers, fail reason ${name}: the page runs the plan as the service planned it (every command, every sample), restores the nozzle to the hand-set depth through the server's guards, and its words carry the service's figures and a way out`,
    bad.length === 0 && miss.length === 0 && lacks.length === 0, `${bad.join(' | ')} || missing ${miss.join(' | ')} || ${lacks.join(', ')} :: ${t.slice(0, 260)}`);
}
// A run needs a Z-down for every deeper step and for the restore: what the server would refuse in each state, and what the page then does
{
  const T = WIRE.runs.ok_peak;
  const Tf = WIRE.runs.focus_peak_above_window;
  const states = [
    ['the ZMC is not connected', { zmc: false }, 'z_down_no_gantry_state'],
    ['the gantry is moving', { idle: false }, 'z_down_gantry_moving'],
    ['a feeder stroke is queued', { feeder: true }, 'z_down_feeder_stroke'],
  ];
  for (const [what, ps, code] of states) {
    const R = await replayRun(T, { ps });
    const t = R.text, tt = txt(t);
    const downs = R.h.ofKind('api').filter(c => /z-to/.test(c.path)).length;
    const lastSent = R.server.z.z_1 / PS_HEAD.ppm;
    const firstDown = execOps(T).filter(o => o.op === 'z' && o.nozzle === 1)[1];
    const bad = [];
    if (R.result !== false) bad.push(`ended ${R.result}`);
    if (R.server.refused.length !== 1 || R.server.refused[0].code !== code) bad.push(`refusals ${canon(R.server.refused)}`);
    if (R.server.log.some(l => l.noz === 1 && l.to > l.from)) bad.push('a Z-down was sent');
    if (R.h.camCalls(/\/cancel$/).length !== 1) bad.push(`${R.h.camCalls(/\/cancel$/).length} cancels`);
    if (R.h.ofKind('api').length !== R.server.log.length + 1) bad.push('a command after the refusal');
    if (!tt.includes(txt(((R.server.refused[0] || {}).text || 'no refusal').slice(0, 25)))) bad.push('the server\'s refusal text is not shown');
    if (!tt.includes(txt(plain(R.h.page(`vcalMm(${lastSent})`))))) bad.push(`does not say where the nozzle was left (${lastSent} mm)`);
    if (!noJunk(t)) bad.push('junk');
    report(`the server's Z-down gate, ${what}: the first deeper step of the REAL plan is refused with ${code}, no Z-down is sent, nothing is sent after the refusal, the session is cancelled, and the page says where the nozzle is (the top of the window, a belief)`, bad.length === 0, `${bad.join(' | ')} :: ${t.slice(0, 260)} (${downs} z-to sent, first deeper ${canon(firstDown)})`);
  }
  // the ZMC is lost during the run: the restore after a failure is a move DOWN, so the same gate can refuse the very move that puts the nozzle back
  const Rl = await replayRun(Tf, { ps: { zmcLostAfterZ: 3 } });
  const badl = [];
  const zsent = Rl.server.log.filter(l => l.noz === 1).map(l => l.to / PS_HEAD.ppm);
  if (Rl.result !== false) badl.push(`ended ${Rl.result}`);
  if (Rl.server.refused.length !== 1 || Rl.server.refused[0].code !== 'z_down_no_gantry_state') badl.push(`refusals ${canon(Rl.server.refused)}`);
  if (canon(zsent) !== canon([4, 4.25, 4.5])) badl.push(`Z sent ${canon(zsent)}`);
  if (!txt(Rl.text).includes(txt(plain(Rl.h.page('vcalMm(4.5)'))))) badl.push('does not say the nozzle stays at the last depth sent (4.50 mm)');
  if (!noJunk(Rl.text)) badl.push('junk');
  report('the server\'s Z-down gate, the ZMC lost before the RESTORE: the restore (a move down to the hand-set depth) is refused, the run ends there, and the page says the nozzle is where the last command left it (4.50 mm, a belief) - not at the depth the operator set',
    badl.length === 0, `${badl.join(' | ')} :: ${Rl.text.slice(0, 260)}`);
  // the page words every code the model can refuse with (REFUSAL_CODE_FA, outside the card's block; the harness stubs translateRefusal)
  const codeTable = /const REFUSAL_CODE_FA = \{([\s\S]*?)\n\};/.exec(code);
  const needCodes = ['z_down_no_gantry_state', 'z_down_gantry_moving', 'z_down_feeder_stroke', 'stop_pending', 'stop_halted'];
  report('the page has Persian (REFUSAL_CODE_FA) for every code the server model can refuse a focus plan\'s command with', !!codeTable && needCodes.every(c => new RegExp(`\\b${c}:`).test(codeTable[1])),
    needCodes.filter(c => !codeTable || !new RegExp(`\\b${c}:`).test(codeTable[1])).join(','));
  // a STOP: the lamp's ON is the first command and is refused; Z UP is refused too (a decision of the server, docs/SAFETY-RESIDUALS.md 2026-10-21 step 13)
  for (const stop of ['pending', 'halted']) {
    const R = await replayRun(T, { ps: { stop } });
    const bad = [];
    if (R.result !== false) bad.push(`ended ${R.result}`);
    if (R.h.ofKind('api').length !== 1 || !/camera\/light/.test(R.h.ofKind('api')[0].path)) bad.push(`commands ${canon(R.h.ofKind('api').map(c => c.path))}`);
    if (R.server.log.length) bad.push('something was sent');
    if (R.h.camCalls(/\/sample$/).length) bad.push('a sample');
    if (!noJunk(R.text)) bad.push('junk');
    report(`the server under a STOP (${stop}): the lamp's ON is the first command and is refused, nothing else is sent and no sample is asked`, bad.length === 0, `${bad.join(' | ')} :: ${R.text.slice(0, 200)}`);
  }
  // the server's model itself: an up move is never refused by the gantry rules, a Z that would pass the deepest allowed or the top is refused
  const st = { z_homed: true, z_unhomed: [], z_heights: { z_1: 600, z_2: 0 } };
  const m1 = psServer(st, { zmc: false });
  report('the server model: with no ZMC an UP move and a no-op pass, a DOWN move is refused z_down_no_gantry_state; 42.01 mm is refused, above home is refused, an unhomed nozzle is refused whatever the direction',
    m1.handle('/api/head/z-to?nozzle=1&mm=4.0000') === null && m1.handle('/api/head/z-to?nozzle=1&mm=4.0000') === null && m1.handle('/api/head/z-to?nozzle=1&mm=4.2500').code === 'z_down_no_gantry_state'
    && psServer(st).handle('/api/head/z-to?nozzle=1&mm=42.0100').text.includes('Z limit') && psServer(st).handle('/api/head/z-to?nozzle=1&mm=-0.0100') !== null
    && psServer({ z_homed: true, z_unhomed: [1], z_heights: { z_1: 600 } }).handle('/api/head/z-to?nozzle=1&mm=0.0000') !== null, canon(m1.refused));
}
// ---- the refusals the service gave in the middle of a run: the page shows them in its words, with their figures, and stops sending ----
for (const [name, T] of Object.entries(WIRE.sample_refusals)) {
  const R = await replayRun({ begin: T.begin, samples: [T.sample], finish: null });
  const ans = T.sample.answer, d = ans.detail || {};
  const t = R.text, tt = txt(t);
  const nn = (x, dg) => plain(R.h.page(`vcalN(${x}, ${dg})`));
  const sec = x => plain(R.h.page(`VCAL_SEC(${x})`));
  const FIGS = {
    not_settled: () => [sec(d.t), nn(d.spread * 100, 1), nn(d.tol * 100, 1)],
    pose_mismatch: () => [nn(d.k, 0), nn(d.x, 3), nn(d.y, 3), nn(d.px, 3), nn(d.py, 3), nn(d.tol_mm, 3)],
    camera_stale: () => [sec(d.age)],
    not_found: () => [],
    focus_no_signal: () => [],
  };
  const miss = (FIGS[name] ? FIGS[name]() : []).filter(w => !tt.includes(txt(w)));
  const bad = [];
  const opsBefore = execOps({ begin: T.begin, samples: [] }).filter(o => o.op !== 'measure');
  const wantCmds = opsBefore.map(opPath).filter(Boolean);
  if (R.result !== false) bad.push(`ended ${R.result}`);
  if (canon(R.h.ofKind('api').map(c => c.path)) !== canon(wantCmds)) bad.push(`commands ${canon(R.h.ofKind('api').map(c => c.path))}`);
  if (R.mism.length) bad.push(R.mism.join('; '));
  if (R.h.camCalls(/\/sample$/).length !== 1 || R.h.camCalls(/\/sample$/)[0].body.i !== T.sample.request.i) bad.push('the one sample was not asked at the planned index');
  if (R.h.camCalls(/\/finish$/).length) bad.push('a finish after a refused sample');
  if (R.h.camCalls(/\/cancel$/).length !== 1) bad.push(`${R.h.camCalls(/\/cancel$/).length} cancels`);
  if (R.h.errors.length) bad.push(R.h.errors.map(e => e.message).join('|'));
  if (!noJunk(t) || REASONS.some(r => new RegExp(`\\b${r}\\b`).test(t))) bad.push('junk or a reason id in the words');
  if (!tt.includes(txt(plain(R.h.page('vcalMm(4)'))))) bad.push('does not say where the nozzle is (the top of the window, 4.00 mm)');
  report(`REAL answers, a sample refused in the middle of a run (${name}): the page sends the plan's commands up to it, then no more, cancels the session, and says it in Persian with the service's figures and where the nozzle is`,
    bad.length === 0 && miss.length === 0, `${bad.join(' | ')} || missing ${miss.join(' | ')} :: ${t.slice(0, 300)}`);
}
// ---- the refusals at begin: the page's words for the service's real detail ----
for (const [name, T] of Object.entries(WIRE.begin_refusals)) {
  const ans = T.answer, d = ans.detail || {};
  const status = Object.assign(clone(T.request.status), { gantry_enabled: true, datum_set: true, moving: false });
  const h = harness({ status, begin: () => clone(ans), inputs: { vcalFocusNoz: String(T.request.params.nozzle) } });
  const r = await h.run('vcalFocus()');
  const t = ftext(h), tt = txt(t);
  const bad = [];
  const sent = h.camCalls(/^\/session\/begin$/).length;
  if (r !== false) bad.push(`ended ${r}`);
  if (h.ofKind('api').length || h.confirms.length) bad.push('a command or a confirm after a refused begin');
  if (h.errors.length) bad.push(h.errors.map(e => e.message).join('|'));
  if (!noJunk(t) || REASONS.some(r => new RegExp(`\\b${r}\\b`).test(t))) bad.push('junk or a reason id in the words');
  if (!/هیچ (حرکتی|برنامه‌ای) شروع نشد/.test(t) && ans.reason !== 'session_busy') bad.push('does not say that nothing moved');
  // the words the service's own refusal gets when it reaches the page (the page may have refused first with its own check, which the twin above covers)
  const direct = plain(h.page(`visionFa(${JSON.stringify({ reason: ans.reason, detail: ans.detail })}, undefined, Object.assign(vcalFocusInit({ nozzle: ${T.request.params.nozzle} }), { z: 0, zRef: ${(T.request.status.z_heights.z_1 || 0) / 100}, z0: ${(T.request.status.z_heights.z_1 || 0) / 100}, ppm: 100, moves: 0 }))`));
  const dd = txt(direct);
  if (!noJunk(direct) || direct.length < 40) bad.push('the service\'s own answer, worded directly, is junk');
  if (!dd.includes(txt('رفع:')) && ans.reason !== 'session_busy') bad.push('the service\'s answer has no way out in its words');
  // the z_max variant (the hand-set depth is past the host's deepest Z) speaks of those two depths; the room variant of the room and the least room
  const fx2 = { focus_window_too_short: () => (typeof d.z_max_mm === 'number' && d.z_ref_mm > d.z_max_mm ? [plain(h.page(`vcalMm(${d.z_ref_mm})`)), plain(h.page(`vcalMm(${d.z_max_mm})`))]
    : [plain(h.page(`vcalMm(${d.room_mm})`)), plain(h.page(`vcalMm(${d.need_mm})`))]) };
  const miss = (fx2[ans.reason] ? fx2[ans.reason]() : []).filter(w => !dd.includes(txt(w)));
  report(`REAL answers, a begin refused (${name}): ${sent ? 'the page sends the begin, ' : 'the page\'s own check refuses first, '}shows Persian and no id, moves nothing, asks nothing, and the service's own answer is worded with its figures`,
    bad.length === 0 && miss.length === 0, `${bad.join(' | ')} || missing ${miss.join(' | ')} :: ${t.slice(0, 200)} || ${direct.slice(0, 200)}`);
}
// ---- the live route (the monitor): the page asks for exactly this, and words every answer ----
for (const [name, T] of Object.entries(WIRE.route)) {
  const h = harness({ focus: () => clone(T.answer) });
  h.page('vcalSharpToggle()');
  await h.advance(1100);
  const calls = h.camCalls(/^\/focus/);
  const out = plain(h.out('vcalSharpOut'));
  const want = `/focus?${Object.entries(T.request.query).map(([k, v]) => `${k}=${v}`).join('&')}`;
  const a = T.answer;
  const nn = (x, dg) => plain(h.page(`vcalN(${x}, ${dg})`)), sc = x => plain(h.page(`vcalSc(${x})`));
  const bad = [];
  if (calls.length < 1 || calls[0].path !== want) bad.push(`the page asked ${calls.map(c => c.path)}; the service's recorded request is ${want}`);
  if (h.errors.length) bad.push(h.errors.map(e => e.message).join('|'));
  if (!noJunk(out) || out.length < 20) bad.push('junk or empty');
  const must = a.ok ? [`تیزی ${sc(a.score)}`, a.resolved === false ? 'پس جا افتادنش معنی ندارد' : a.settled ? 'عدد جا افتاده' : 'عدد هنوز جا نیفتاده', `روشنایی ${nn(a.mean, 1)}`, `فریم #${nn(a.seq, 0)}`]
    : a.reason === 'focus_dark' ? [nn(a.detail.mean, 1)] : a.reason === 'camera_stale' ? [nn(a.detail.age, 1)] : [];
  const miss = must.filter(w => !txt(out).includes(txt(w)));
  // a reading whose score is not above its own noise is NOT called settled or unsettled: neither of those sentences is said for it
  if (a.ok && a.resolved === false && (out.includes('عدد جا افتاده') || out.includes('عدد هنوز جا نیفتاده'))) miss.push('a settled/unsettled sentence for an unresolved reading');
  report(`REAL answers, the live route (${name}): the page asks ${want}, and its line carries the answer's own figures in Persian digits (${a.ok ? 'a reading' : 'a refusal: ' + a.reason})`,
    bad.length === 0 && miss.length === 0, `${bad.join(' | ')} || missing ${miss.join(' | ')} :: ${out.slice(0, 260)}`);
  h.page('vcalSharpToggle()');
}
// ---- every reason the service answered on the focus path, as the page words it ----
{
  const seen = new Set();
  const take = a => { if (a && a.reason) seen.add(a.reason); };
  for (const T of Object.values(WIRE.runs)) { take(T.begin.answer); T.samples.forEach(s => take(s.answer)); take(T.finish.answer); }
  for (const T of Object.values(WIRE.begin_refusals)) take(T.answer);
  for (const T of Object.values(WIRE.sample_refusals)) take(T.sample.answer);
  for (const T of Object.values(WIRE.route)) take(T.answer);
  const h = harness();
  const keys = new Set(h.page('Object.keys(VISION_FA)'));
  const lack = [...seen].filter(r => !keys.has(r) || !REASONS.includes(r));
  const bare = [...seen].map(r => [r, plain(h.page(`visionFa({ reason: ${JSON.stringify(r)}, detail: {} })`))]);
  report(`every reason the service answered in the recorded runs (${seen.size}: ${[...seen].sort().join(', ')}) is in vision_session.REASONS and has Persian on the page`,
    seen.size >= 15 && lack.length === 0 && bare.every(([r, t]) => t.length > 30 && noJunk(t)), `${lack.join(',')} ${bare.filter(([r, t]) => !(t.length > 30 && noJunk(t))).map(([r]) => r)}`);
}

done();
