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
// P1 (2026-11-11): the block asks the page's ONE comparison of two datums (the DFR block, datumFrameVerdict) whether the datum moved since a measurement, so
// that block is loaded beside it, as the page has it (its own test is scripts/test_frame_page.mjs).
const dfrAt = code.indexOf('// === DFR BEGIN ==='), dfrEnd = code.indexOf('// === DFR END ===');
report('the DFR block (the one comparison of two datums) is marked once and is found', dfrAt > 0 && dfrEnd > dfrAt && code.indexOf('// === DFR BEGIN ===', dfrAt + 1) < 0);
if (!(dfrAt > 0 && dfrEnd > dfrAt)) done();
const dfrSrc = code.slice(dfrAt, dfrEnd + '// === DFR END ==='.length);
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
// The history routes (/api/history/*, P3) answer their own codes (history_internal_error is the one a handler's catch gives as a literal); the vision card never calls them, and the history
// card's sentence for each is pinned by scripts/test_history_page.mjs (B14), so they are not required of VCAL_CODE_FA.
const PS_CODES = [...new Set([...psText.matchAll(/Send-Refusal\s+(?:\([^\n]*?\)|"[^"\n]*")\s+"([a-z_]+)"/g)].map(m => m[1]))].filter(c => !/^history_/.test(c));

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
    r_steps: {}, rotations: {}, limits: clone(LIMITS), nozzle_count: 8, z_cfg: { z_pulses_per_mm: 100, nozzle_count: 8 },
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
  const inputs = Object.assign({ vcalPitch: '3.0', vcalPlateMm: '36', vcalPitchTol: '2', vcalHalf: '2', vcalZMsPerMm: '100', vcalFocusWin: '0.5', vcalRMsPerStep: '0.3' }, cfg.inputs || {});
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
    if (p.startsWith('/dots') || p.startsWith('/tip')) return cfg.look ? cfg.look(p, h) : { ok: true, n: 81, um_per_px: 16.0, rot_deg: 0.4, rms_um: 0.8, hull_frac: 0.5, seq: 1234, u: 640.2, v: 511.8, r_px: 22.1, sharpness: 41.5 };
    return { ok: false, reason: 'not_found', detail: { path: p } };
  }
  const ctx = vm.createContext(sandbox);
  vm.runInContext('Date.now = () => __now();', ctx);
  const prelude = `${camSrc}
${escSrc}
${faNumSrc}
${camFaSrc}
${dfrSrc}
let autoRunning = false, stepBusy = null, handStep = null, stopCount = 0;
// A run the SERVER holds (production-cycle plan step 19): the page's prdRunHeld() reads its own status view; here a flag stands in for it.
let prdServerRun = false;
function prdRunHeld() { return prdServerRun; }
// The question the page asks before a command lets a part go that the server's run holds on a nozzle (plan step 21 review: prdValveHeldConfirm in the
// RUN block, which this test does not load). Here it records what it was asked and answers what the test sets; the real one is in test_run_page.mjs.
let prdHeldAsk = [], prdHeldAnswer = true;
async function prdValveHeldConfirm(n, kind) { prdHeldAsk.push([n, kind]); return prdHeldAnswer; }
// The AOI tour (AOI block, which this test does not load) is one of the page's routines too: pageMotion refuses every other routine while it
// runs. Here a flag stands in for it, never set; the real one is in test_aoi_page.mjs.
const AOI = { busy: false };
const AOI_ROUTINES = new Set(['aoiScanRef', 'aoiScanPost']);
const AOI_RUNNING_FA = 'AOI-RUNNING';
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
{
  const hang = { on: false };
  const h = harness({ look: () => (hang.on ? 'hang' : { ok: true, sharpness: 33.3, r_px: 21, u: 600, v: 500, seq: 7 }) });
  const looks = () => h.camCalls(/^\/tip/).length;
  h.page('vcalSharpToggle()');
  report('the sharpness monitor: on, pressed, a 700 ms timer', h.els.get('vcalSharpLive').attrs['aria-pressed'] === 'true' && [...h.clock.timers.values()].some(t => t.every === 700));
  await h.advance(2100);
  report('... looks every 0.7 s while on the calibration tab', looks() === 3 && plain(h.out('vcalSharpOut')).includes('۳۳٫۳'), `${looks()}`);
  h.page('VCAL.busy = true');
  await h.advance(2100);
  report('... and not while a plan runs', looks() === 3, `${looks()}`);
  h.page('VCAL.busy = false; currentActiveTab = "motion"');
  await h.advance(2100);
  report('... nor on another tab', looks() === 3, `${looks()}`);
  h.page('currentActiveTab = "calib"');
  h.document.hidden = true;
  await h.advance(2100);
  report('... nor while the page is hidden', looks() === 3, `${looks()}`);
  h.document.hidden = false;
  hang.on = true;
  await h.advance(7000);
  report('... and never two looks in flight', looks() === 4, `${looks()}`);
  h.page('vcalSharpToggle()');
  report('... off: its timer is gone', ![...h.clock.timers.values()].some(t => t.every === 700) && h.els.get('vcalSharpLive').attrs['aria-pressed'] === 'false');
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
// ---- P1 fix round: the write names the nozzles whose earlier MEASURED or hand-set figures it replaced (the answer's `replaced`), never silently ----
for (const [what, replaced, want, notWant] of [
  ['one nozzle replaced (a single object, as PowerShell writes a one-element list)', { nozzle: 3, old_x_mm: -40.1, old_y_mm: 0.2, new_x_mm: -40.2, new_y_mm: 0.1 }, ['جایگزین شد', 'پیشین نازل‌های ۳ با'], []],
  ['two nozzles replaced, out of order', [{ nozzle: 4 }, { nozzle: 1 }], ['جایگزین شد', 'پیشین نازل‌های ۱، ۴ با'], []],
  ['nothing replaced (an empty list)', [], [], ['جایگزین شد']],
  ['no `replaced` in the answer (an older server)', undefined, [], ['جایگزین شد']],
  ['entries that are not nozzles are left out', [null, 7, { nozzle: 'x' }, { nozzle: 3 }], ['پیشین نازل‌های ۳ با'], ['پیشین نازل‌های ۳،']],
]) {
  const { h } = axesRig({ h: { server: async (path, body) => (path === '/api/calibration/apply-offsets'
    ? Object.assign({ success: true, nozzles: Object.keys(body.nozzles).map(Number), record_id: body.record_id, message: 'Offsets applied' }, replaced === undefined ? {} : { replaced })
    : 'default') } });
  await h.run('vcalAxes()');
  const t = plain(h.out(B3));
  report(`apply-offsets answer with ${what}: the ✓ line ${want.length ? 'warns ' + want.join(' / ') : 'carries no replaced-warning'}, and the write itself is unchanged (one POST, the file read back)`,
    t.includes('✓ آفست نازل‌های') && want.every(w => t.includes(w)) && notWant.every(w => !t.includes(w)) && axOffsetPosts(h).length === 1 && h.ofKind('loadCalib').length === 1 && !/undefined|NaN/.test(t), t.slice(-300));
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
    'prdStart()',
    // Added by the AOI card: its two tours move the camera over every part's place (pageMotion, like the 0201 plan's own moves).
    'aoiScanRef()', 'aoiScanPost()',
    // Added by the S4 nozzle route test (NRT block): its per-part move goes through the placement tab's go-tip route and is a routine of this page too.
    'nrtGo(0)'];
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
  // H3 (2026-11-11): the move-to-bottom-cam and save answers can be set by the tests below (the server's verdict, and the stamp it stored); null = the state, as before.
  let moveAnswer = null, saveAnswer = null, getAnswer = null;   // getAnswer: what /api/calibration/get answers instead of the file (a refusal, for the not-read tests); null = the file
  const p = await bootPage({ cam_xx: 50, cam_xy: 0, cam_yx: 0, cam_yy: 50, bcam_xx: 20, bcam_xy: 0, bcam_yx: 0, bcam_yy: 20 }, activeAnswer([]),
    { answer: r => (r.path === '/api/calibration/get' ? (getAnswer ? clone(getAnswer) : clone(file))
      : (r.path.startsWith('/api/calibration/move-to-bottom-cam') && moveAnswer ? clone(moveAnswer)
      : (r.path === '/api/calibration/save' && saveAnswer ? clone(saveAnswer) : undefined))) });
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
  // ---- H3: the bottom camera's centre carries the frame it was taught in; ONE question before the gantry moves, or an offset is written, for a centre of ANOTHER frame ----
  // «A position he saved stays until he changes or recalibrates it»: the centre is a gantry coordinate that belongs to its frame (the datum). The page reads the stamp the SERVER wrote
  // (it never writes one: the pinned bodies above carry no stamp), and asks ONE question when the frame differs (naming both frames, saying what «yes» does), never refuses, never
  // re-bases. An unsigned centre (no stamp) and the same frame ask nothing. ⚠ Not a safety function. Residuals, restated: the E-stop is single-channel and needs a person; no EDM; no guard
  // interlock; no controller- or drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
  const setNow = (id, source, set = true) => { p.state.datum_id = id; p.state.datum_source = source; p.state.datum_set = set; p.page('updateUI(' + JSON.stringify(p.state) + ')'); };
  const stampFile = (id, source) => { file.bottom_camera_center = { x_mm: 120, y_mm: 60, set_by_operator: true }; if (id !== null) { file.bottom_camera_center.datum_id = id; file.bottom_camera_center.datum_source = source; } };
  const ask = answer => p.page(`globalThis.__asked = []; globalThis.__ans = ${answer}; globalThis.confirm = t => { __asked.push(String(t)); return __ans; }`);
  const asked = () => JSON.parse(p.page('JSON.stringify(__asked)'));
  const reqsSince = (n, pred) => p.requests.slice(n).filter(pred);
  const moveReq = r => r.path.startsWith('/api/calibration/move-to-bottom-cam');
  const logText = () => String(p.page("document.getElementById('jobLogBox').textContent"));
  const SHA = 'sh-0123456789', SHB = 'sh-fedcba9876';
  p.page('centerWith = async () => true');
  p.page("document.getElementById('calibNozSelect').value = '2'");
  // 1. another frame, moveToBottomCam («cancel»): nothing is sent
  stampFile(SHA, 'switch_home'); setNow(SHB, 'switch_home'); ask(false);
  let n0 = p.requests.length;
  await run('moveToBottomCam()');
  let q = asked();
  report('H3: a centre of ANOTHER frame, «go to the bottom camera», the operator cancels: ONE question, no request to move, and the log says why',
    q.length === 1 && reqsSince(n0, moveReq).length === 0 && q[0].includes(SHA) && q[0].includes(SHB) && q[0].includes('Home روی سنسورها') && q[0].includes('اگر «تأیید»') && q[0].includes('لغو') && q[0].includes('E-Stop')
      && logText().includes('فرستاده نشد') && logText().includes('تأیید نشد'), q.join(' | ').slice(0, 300));
  // 2. ...and says yes: it moves exactly as before, and the server's Persian sentence is logged
  moveAnswer = Object.assign(clone(p.state), { last: 'Positioned Nozzle 2 (B) above Bottom Camera', bottom_cam_frame: { frame: 'other', how: 'other_frame_changed', other: true, same: false, unsigned: false, frame_fa: 'جملهٔ سرور برای قاب دیگر' } });
  ask(true); n0 = p.requests.length;
  await run('moveToBottomCam()');
  q = asked();
  report('H3: ...and says yes: the route is called once, exactly as before (nozzle 2, nothing added), after ONE question; bottomCamNozzle is set',
    q.length === 1 && reqsSince(n0, moveReq).length === 1 && reqsSince(n0, moveReq)[0].path === '/api/calibration/move-to-bottom-cam?nozzle=2' && p.page('bottomCamNozzle') === 2
      && logText().includes('جملهٔ سرور برای قاب دیگر'), JSON.stringify(reqsSince(n0, moveReq).map(r => r.path)));
  moveAnswer = null;
  // 3. an UNSIGNED centre (no stamp), the same frame, and no datum in force: no question at all, and the route is called
  for (const [name, id, source, nowId, nowSrc, nowSet] of [['an UNSIGNED centre (no stamp)', null, null, SHB, 'switch_home', true], ['the same frame', SHA, 'switch_home', SHA, 'switch_home', true],
    ['a legacy home-switch id (same frame, unsigned)', '0a1b2c3d4e5f', 'switch_home', SHB, 'switch_home', true], ['no datum in force (datum_set false)', SHA, 'switch_home', SHB, 'switch_home', false]]) {
    stampFile(id, source); setNow(nowId, nowSrc, nowSet); ask(true); n0 = p.requests.length;
    await run('moveToBottomCam()');
    report(`H3: ${name}: NO question is asked and the route is called (shown, never refused)`, asked().length === 0 && reqsSince(n0, moveReq).length === 1, JSON.stringify(asked()));
  }
  setNow(SHB, 'switch_home', true);
  // 4. the wizard, nozzle 2, another frame: ONE question before the rough start; «cancel» moves and writes nothing
  stampFile(SHA, 'switch_home'); ask(false);
  n0 = p.requests.length;
  p.state.x = 140.25; p.state.y = 59.8;
  await run('wizNozzleOverBottom(2)');
  q = asked();
  report('H3: wizard step 3 (nozzle 2), the centre of ANOTHER frame, «cancel»: ONE question naming both frames, no move, no save',
    q.length === 1 && q[0].includes(SHA) && q[0].includes(SHB) && q[0].includes('نازل 2') && reqsSince(n0, r => r.path.startsWith('/api/moveto')).length === 0 && reqsSince(n0, r => r.path === '/api/calibration/save').length === 0, q.join(' | ').slice(0, 300));
  ask(true); n0 = p.requests.length;
  await run('wizNozzleOverBottom(2)');
  const sv = reqsSince(n0, r => r.path === '/api/calibration/save').map(r => JSON.parse(r.body));
  report('H3: ...«yes»: the same move and the same save as before (the offset is the centre minus where it is centred), after ONE question',
    asked().length === 1 && reqsSince(n0, r => r.path === '/api/moveto?x=140.000&y=59.900').length === 1 && sv.length === 1 && sv[0].nozzles['2'].offset_x_mm === -20.25 && sv[0].nozzles['2'].offset_y_mm === 0.2, canon(sv));
  // ...an unsigned centre and the same frame ask nothing in the wizard either
  for (const [name, id] of [['an unsigned centre', null], ['the same frame', SHB]]) {
    stampFile(id, 'switch_home'); ask(true);
    await run('wizNozzleOverBottom(2)');
    report(`H3: wizard step 3, ${name}: no question`, asked().length === 0);
  }
  // 5. the wizard, NOZZLE 1: the centre is being replaced (re-taught): no question, and the page sends NO stamp (the server stamps it)
  stampFile(SHA, 'switch_home'); ask(true); n0 = p.requests.length;
  p.state.x = 120.4; p.state.y = 59.7;
  await run('wizNozzleOverBottom(1)');
  const sv1 = reqsSince(n0, r => r.path === '/api/calibration/save').map(r => JSON.parse(r.body));
  report('H3: wizard step 2b (nozzle 1) with a centre of another frame: no question (it is being re-taught), and the saved centre carries NO stamp from the page (the server stamps it)',
    asked().length === 0 && sv1.length === 1 && canon(sv1[0].bottom_camera_center) === canon({ x_mm: 120.4, y_mm: 59.7, set_by_operator: true }), canon(sv1));
  // 6. the hand calibration, nozzle 2, another frame: the warning is folded into the ONE existing question
  stampFile(SHA, 'switch_home'); p.page("document.getElementById('calibNozSelect').value = '2'; bottomCamNozzle = 2"); ask(false); n0 = p.requests.length;
  p.state.x = 140.5; p.state.y = 59.95;
  await run('saveCurrentCalibration()');
  q = asked();
  report('H3: hand calibration, nozzle 2, a centre of ANOTHER frame, «cancel»: ONE question that holds both the frame warning AND the offset question; nothing saved',
    q.length === 1 && q[0].includes(SHA) && q[0].includes(SHB) && q[0].includes('آفست نازل 2') && q[0].includes('ذخیره شود؟') && reqsSince(n0, r => r.path === '/api/calibration/save').length === 0, q.join(' | ').slice(0, 400));
  ask(true); n0 = p.requests.length;
  await run('saveCurrentCalibration()');
  const sv2 = reqsSince(n0, r => r.path === '/api/calibration/save').map(r => JSON.parse(r.body));
  report('H3: ...«yes»: the same save as before (offset = centre - gantry, nothing clamped or shifted), after ONE question',
    asked().length === 1 && sv2.length === 1 && sv2[0].nozzles['2'].offset_x_mm === -20.5 && sv2[0].nozzles['2'].offset_y_mm === 0.05, canon(sv2));
  // ...and with nothing to say the question is the old one, exactly (the same frame, an unsigned centre)
  for (const [name, id] of [['the same frame', SHB], ['an unsigned centre', null]]) {
    stampFile(id, 'switch_home'); p.page("bottomCamNozzle = 2"); ask(true);
    await run('saveCurrentCalibration()');
    q = asked();
    report(`H3: hand calibration, nozzle 2, ${name}: the old question only (no frame warning)`, q.length === 1 && q[0].startsWith('آفست نازل 2:') && !q[0].includes('مرجع'), q.join(' | ').slice(0, 200));
  }
  // 6b. EVERY nozzle is asked, not only nozzle 2: the move for nozzles 1, 2, 3 and the last one (the move for nozzle 1 drives to the stored centre ITSELF, offset 0), the wizard and the
  // hand save for nozzles 2, 3 and the last one. «cancel» sends nothing and writes nothing; «yes» does exactly what it did. Each call site passes ITS OWN kind, so what «yes» does is
  // said where it is true: the move says where the gantry goes and writes nothing; the wizard moves AND saves; the hand save saves and moves nothing.
  const NZ = Number(p.page('NOZZLE_COUNT'));
  for (const k of [3, NZ]) file.nozzles[k] = { id: k, offset_x_mm: -20 - k, offset_y_mm: 0.1, calibrated: true };
  const sel = k => p.page(`document.getElementById('calibNozSelect').value = '${k}'`);
  setNow(SHB, 'switch_home', true);
  const moveSet = [1, 2, 3, NZ];
  const wizSet = [2, 3, NZ];
  for (const k of moveSet) {
    stampFile(SHA, 'switch_home'); sel(k); ask(false);
    n0 = p.requests.length;
    await run('moveToBottomCam()');
    q = asked();
    const t0 = q[0] || '';
    report(`H3: «go to the bottom camera», nozzle ${k}, a centre of ANOTHER frame, «cancel»: ONE question, no request; it is the MOVE wording (the gantry goes to centre MINUS the nozzle ${k} offset, E-Stop, nothing written)`,
      q.length === 1 && reqsSince(n0, moveReq).length === 0 && t0.includes(SHA) && t0.includes(SHB) && t0.includes('مرکز منهای آفست نازل ' + k) && t0.includes('E-Stop') && !t0.includes('حساب و ذخیره') && !t0.includes('دقیقاً با همین مختصات'), t0.slice(0, 260));
    ask(true); n0 = p.requests.length;
    await run('moveToBottomCam()');
    report(`H3: ...nozzle ${k}, «yes»: ONE question and the route called once with nozzle=${k}`, asked().length === 1 && reqsSince(n0, moveReq).length === 1 && reqsSince(n0, moveReq)[0].path === `/api/calibration/move-to-bottom-cam?nozzle=${k}`, JSON.stringify(reqsSince(n0, moveReq).map(r => r.path)));
  }
  for (const k of wizSet) {
    stampFile(SHA, 'switch_home'); ask(false);
    n0 = p.requests.length;
    p.state.x = 140.25; p.state.y = 59.8;
    await run(`wizNozzleOverBottom(${k})`);
    q = asked();
    const t0 = q[0] || '';
    report(`H3: wizard step 3, nozzle ${k}, a centre of ANOTHER frame, «cancel»: ONE question, no move, no save; it is the WIZARD wording (goes there, then works out and SAVES the offset of nozzle ${k})`,
      q.length === 1 && reqsSince(n0, r => r.path.startsWith('/api/moveto')).length === 0 && reqsSince(n0, r => r.path === '/api/calibration/save').length === 0 && t0.includes(SHA) && t0.includes(SHB)
        && t0.includes('حساب و ذخیره') && t0.includes('مرکز منهای آفست فعلی نازل ' + k) && t0.includes('E-Stop'), t0.slice(0, 260));
    ask(true); n0 = p.requests.length;
    await run(`wizNozzleOverBottom(${k})`);
    report(`H3: ...nozzle ${k}, «yes»: ONE question, the rough-start move and the save, as before`, asked().length === 1 && reqsSince(n0, r => r.path.startsWith('/api/moveto')).length === 1 && reqsSince(n0, r => r.path === '/api/calibration/save').length === 1);
  }
  for (const k of wizSet) {
    stampFile(SHA, 'switch_home'); sel(k); p.page(`bottomCamNozzle = ${k}`); ask(false);
    n0 = p.requests.length;
    p.state.x = 140.5; p.state.y = 59.95;
    await run('saveCurrentCalibration()');
    q = asked();
    const t0 = q[0] || '';
    report(`H3: hand calibration, nozzle ${k}, a centre of ANOTHER frame, «cancel»: ONE question (frame warning + the offset question), nothing saved; it is the OFFSET wording (saves, moves nothing, no E-Stop line)`,
      q.length === 1 && reqsSince(n0, r => r.path === '/api/calibration/save').length === 0 && t0.includes(SHA) && t0.includes(SHB) && t0.includes('حساب و ذخیره') && !t0.includes('E-Stop') && !t0.includes('می‌رود') && t0.includes(`آفست نازل ${k}:`) && t0.includes('ذخیره شود؟'), t0.slice(0, 260));
    ask(true); n0 = p.requests.length;
    await run('saveCurrentCalibration()');
    report(`H3: ...nozzle ${k}, «yes»: ONE question and the one save, as before`, asked().length === 1 && reqsSince(n0, r => r.path === '/api/calibration/save').length === 1);
  }
  // nozzle 1's hand save is the RE-TEACH of the centre itself: its own question only, with no frame warning, and no stamp sent by the page
  stampFile(SHA, 'switch_home'); sel(1); p.page('bottomCamNozzle = 1'); ask(true);
  n0 = p.requests.length;
  p.state.x = 120.4; p.state.y = 59.7;
  await run('saveCurrentCalibration()');
  q = asked();
  const sv1h = reqsSince(n0, r => r.path === '/api/calibration/save').map(r => JSON.parse(r.body));
  report('H3: hand calibration, NOZZLE 1 (the centre is re-taught): its own question only, no frame warning; the saved centre carries no stamp from the page', q.length === 1 && q[0].startsWith('نازل ۱ مرجع است') && !q[0].includes(SHA) && sv1h.length === 1 && canon(sv1h[0].bottom_camera_center) === canon({ x_mm: 120.4, y_mm: 59.7, set_by_operator: true }), q.join(' | ').slice(0, 200));
  sel(2);
  // the file read can fail: the question falls back to the page's own copy of the calibration, and a centre of another frame is still asked about
  stampFile(SHA, 'switch_home'); setNow(SHB, 'switch_home', true); ask(false);
  p.page(`calibData = ${JSON.stringify({ nozzles: file.nozzles, bottom_camera_center: file.bottom_camera_center })}`);
  getAnswer = { error: 'Calibration file cannot be read', code: 'calibration_unreadable' };
  n0 = p.requests.length;
  await run('moveToBottomCam()');
  q = asked();
  report('H3: when the file read is REFUSED the move still asks, from the page\'s own copy of the centre (one question, nothing sent on «cancel»)', q.length === 1 && q[0].includes(SHA) && q[0].includes(SHB) && reqsSince(n0, moveReq).length === 0, q.join(' | ').slice(0, 200));
  getAnswer = null;
  // the button that REPLACES the saved centre says so, and what has to be true; «cancel» sends nothing
  ask(false); n0 = p.requests.length;
  await run('setBottomCamCenter()');
  q = asked();
  report('H3: «⌂ ثبت مرکز دوربین» asks whether the gantry\'s PRESENT position replaces the saved centre, and says nozzle 1 must be on the image centre first; «cancel» sends nothing',
    q.length === 1 && q[0].includes('جایگزین می‌کند') && q[0].includes('نوک نازل ۱') && q[0].includes('دقیقاً وسط تصویر') && reqsSince(n0, r => r.path === '/api/calibration/set-cam-center').length === 0, q.join(' | ').slice(0, 260));
  ask(true); n0 = p.requests.length;
  await run('setBottomCamCenter()');
  report('H3: ...«yes» sends the one request, as before', asked().length === 1 && reqsSince(n0, r => r.path === '/api/calibration/set-cam-center').length === 1);
  setNow(SHB, 'switch_home', true);

  // 7. the page adopts the stamp the server stored (and never writes one). Through saveCalib itself, on a copy of its own: the reads that follow a hand save would replace the page's copy.
  saveAnswer = { success: true, message: 'Calibration saved successfully', changed: [], centre_stamp: { action: 'stamped', datum_id: SHB, datum_source: 'switch_home', why: '' } };
  p.page("globalThis.__c = { nozzles: { 1: { offset_x_mm: 0, offset_y_mm: 0 } }, bottom_camera_center: { x_mm: 5, y_mm: 6, set_by_operator: true } }");
  await p.page('saveCalib(__c)');
  const adopted = JSON.parse(p.page('JSON.stringify(__c.bottom_camera_center)'));
  report('H3: after a save the page copy of the centre holds what the SERVER stamped (its answer), nothing the page made up', adopted.datum_id === SHB && adopted.datum_source === 'switch_home' && adopted.x_mm === 5 && adopted.y_mm === 6, canon(adopted));
  saveAnswer = { success: true, message: 'Calibration saved successfully', changed: [], centre_stamp: { action: 'none', datum_id: null, datum_source: null, why: '' } };
  p.page("globalThis.__c2 = { nozzles: { 1: { offset_x_mm: 0, offset_y_mm: 0 } }, bottom_camera_center: { x_mm: 5, y_mm: 6, set_by_operator: true, datum_id: 'keep-me', datum_source: 'mark' } }");
  await p.page('saveCalib(__c2)');
  report('H3: an answer that says the server stamped nothing (action none) leaves the page copy as it is', p.page('__c2.bottom_camera_center.datum_id') === 'keep-me');
  saveAnswer = { success: true, message: 'Calibration saved successfully', changed: [], centre_stamp: { action: 'cleared', datum_id: null, datum_source: null, why: 'stale' } };
  p.page("globalThis.__c3 = { nozzles: { 1: { offset_x_mm: 0, offset_y_mm: 0 } }, bottom_camera_center: { x_mm: 5, y_mm: 6, set_by_operator: true, datum_id: 'forged', datum_source: 'mark' } }");
  await p.page('saveCalib(__c3)');
  report('H3: an answer that says the centre was stored UNSIGNED (cleared) makes the page copy unsigned too: a forged stamp is not kept', p.page('__c3.bottom_camera_center.datum_id') === null && p.page('__c3.bottom_camera_center.datum_source') === null);
  saveAnswer = null;
  // 8. the status line under the centre's buttons says which frame, in Persian, and never says «same frame» alone
  const line = (c, nowId, nowSrc) => { p.page(`calibData = ${JSON.stringify({ nozzles: file.nozzles, bottom_camera_center: c })}; machineState = Object.assign({}, machineState, { datum_id: ${JSON.stringify(nowId)}, datum_source: ${JSON.stringify(nowSrc)}, datum_set: true }); bcfShown = null; renderBcfStatus()`); return String(p.page("document.getElementById('bcfStatus').textContent")); };
  const lOther = line({ x_mm: 1, y_mm: 2, set_by_operator: true, datum_id: SHA, datum_source: 'switch_home' }, SHB, 'switch_home');
  const lUns = line({ x_mm: 1, y_mm: 2, set_by_operator: true }, SHB, 'switch_home');
  const lSame = line({ x_mm: 1, y_mm: 2, set_by_operator: true, datum_id: SHB, datum_source: 'switch_home' }, SHB, 'switch_home');
  const lNo = line({ x_mm: 1, y_mm: 2, set_by_operator: false }, SHB, 'switch_home');
  report('H3: the card line for a centre of another frame is a warning naming both frames; an unsigned centre says «بدون مهر قاب» and that it is used as it is; a placeholder says it is not set',
    lOther.includes('هشدار') && lOther.includes(SHA) && lOther.includes(SHB) && lUns.includes('بدون مهر قاب') && lUns.includes('رد نمی‌شود') && !lUns.includes('هشدار') && lNo.includes('ثبت نشده'), [lOther, lUns, lNo].join(' | ').slice(0, 400));
  report('H3: the card line for the same frame also says Home\'s repeatability is NOT measured (it is never said alone)', lSame.includes('تکرارپذیری Home') && lSame.includes('نشده') && !/undefined|NaN|\[object/.test(lSame), lSame);
  // The line is redrawn by the two things that can make it stale, and each is checked ALONE (a mutation that removes one must not hide behind the other): a calibration read
  // (renderCalibTable draws it from the data it was given) and a status poll (updateUI: the datum in force changed, e.g. a Reset, so a centre that was «same» is now «another frame»).
  const statusEl = () => String(p.page("document.getElementById('bcfStatus').textContent"));
  p.page(`machineState = Object.assign({}, machineState, { datum_id: ${JSON.stringify(SHB)}, datum_source: 'switch_home', datum_set: true }); bcfShown = null; document.getElementById('bcfStatus').textContent = ''`);
  p.page(`renderCalibTable(${JSON.stringify({ nozzles: file.nozzles, bottom_camera_center: { x_mm: 1, y_mm: 2, set_by_operator: true, datum_id: SHA, datum_source: 'switch_home' } })})`);
  const viaTable = statusEl();
  report('H3: renderCalibTable ALONE draws the centre\'s frame line (a centre of another frame is a warning naming both)', viaTable.includes('هشدار') && viaTable.includes(SHA) && viaTable.includes(SHB), viaTable.slice(0, 200));
  p.page(`calibData = ${JSON.stringify({ nozzles: file.nozzles, bottom_camera_center: { x_mm: 1, y_mm: 2, set_by_operator: true, datum_id: SHA, datum_source: 'switch_home' } })}; machineState = Object.assign({}, machineState, { datum_id: ${JSON.stringify(SHA)}, datum_source: 'switch_home', datum_set: true }); bcfShown = null; renderBcfStatus()`);
  const beforePoll = statusEl();
  p.page(`updateUI(Object.assign({}, machineState, { datum_id: ${JSON.stringify(SHB)}, datum_source: 'switch_home', datum_set: true }))`);
  const afterPoll = statusEl();
  report('H3: a status poll ALONE redraws the line when the datum in force changes: the same frame (with the Home caveat), then, after the datum changes, a warning naming both frames',
    beforePoll.includes('تکرارپذیری Home') && !beforePoll.includes('هشدار') && afterPoll.includes('هشدار') && afterPoll.includes(SHA) && afterPoll.includes(SHB), [beforePoll, afterPoll].join(' | ').slice(0, 300));
  // The line redraws when its TEXT changes, not only when its level does: a Reset into a THIRD frame leaves the level at «warn» but the warning must name the new frame. bcfShown is NOT
  // reset between the two draws, which is what the dedupe key is for.
  const SHC = 'sh-aaaabbbbcc';
  p.page(`calibData = ${JSON.stringify({ nozzles: file.nozzles, bottom_camera_center: { x_mm: 1, y_mm: 2, set_by_operator: true, datum_id: SHA, datum_source: 'switch_home' } })}; machineState = Object.assign({}, machineState, { datum_id: ${JSON.stringify(SHB)}, datum_source: 'switch_home', datum_set: true }); bcfShown = null; bcfReadRefused = false; renderBcfStatus()`);
  const lineB = statusEl();
  p.page(`updateUI(Object.assign({}, machineState, { datum_id: ${JSON.stringify(SHC)}, datum_source: 'switch_home', datum_set: true }))`);
  const lineC = statusEl();
  report('H3: after a Reset into a THIRD frame the warning (still level warn) names the NEW frame: the redraw key is the text, not the level', lineB.includes('هشدار') && lineB.includes(SHB) && !lineB.includes(SHC) && lineC.includes('هشدار') && lineC.includes(SHC) && !lineC.includes(SHB), [lineB, lineC].join(' | ').slice(0, 300));
  // not read: the calibration was never read, or its read was refused: nothing is known, and the line says so (never «not set», never «placeholder»)
  p.page('calibData = null; bcfShown = null; bcfReadRefused = false; renderBcfStatus()');
  const lineNull = statusEl();
  report('H3: with the calibration not read yet the line says it is NOT KNOWN (not «ثبت نشده است», not «جای‌نگهدار»)', lineNull.includes('خوانده نشده') && !lineNull.includes('جای‌نگهدار') && !lineNull.includes('هنوز ثبت نشده است'), lineNull.slice(0, 200));
  stampFile(SHA, 'switch_home'); setNow(SHA, 'switch_home', true);
  await run('loadCalibrationData()');
  const lineRead = statusEl();
  getAnswer = { error: 'Calibration file cannot be read', code: 'calibration_unreadable' };
  await run('loadCalibrationData()');
  const lineRefused = statusEl();
  getAnswer = null;
  await run('loadCalibrationData()');
  const lineAgain = statusEl();
  report('H3: a calibration read that is REFUSED turns the line to «not read» even though the page holds an older copy, and the next good read brings the centre\'s own line back',
    lineRead.includes('همین مرجع فعلی') && lineRefused.includes('خوانده نشده') && lineRefused.includes('رد شد') && !lineRefused.includes('همین مرجع فعلی') && !lineRefused.includes('جای‌نگهدار') && lineAgain.includes('همین مرجع فعلی') && !lineAgain.includes('فایل کالیبراسیون هنوز'), [lineRead, lineRefused, lineAgain].join(' | ').slice(0, 360));
  // under the home switches the line carries the Feeders card's own sentence about Home's repeatability: «not measured» until the check measured it, and then it says so
  p.page('FRM.view = null; bcfShown = null; renderBcfStatus()');
  const lineUnread = statusEl();
  p.page("FRM.view = { problem: '', checks: [], summary: { checks: 5, excluded: 0, resets: 5, min_resets: 5, measured: true, dx: { min: -0.04, max: 0.05, std: 0.02 }, dy: { min: -0.03, max: 0.04, std: 0.02 }, worst_mm: 0.06 } }; renderBcfStatus()");
  const lineMeasured = statusEl();
  p.page("FRM.view = { problem: '', checks: [], summary: { checks: 2, excluded: 0, resets: 2, min_resets: 5, measured: false } }; renderBcfStatus()");
  const linePrelim = statusEl();
  p.page('FRM.view = null; renderBcfStatus()');
  report('H3: under the home switches the centre\'s line says what the Feeders card says about Home\'s repeatability: not measured while nothing was read or too few Resets, MEASURED once the check measured it',
    lineUnread.includes('اندازه‌گیری نشده') && lineMeasured.includes('اندازه‌گیری شد') && !lineMeasured.includes('اندازه‌گیری نشده') && lineMeasured.includes('۵ ریست') && linePrelim.includes('اندازه‌گیری نشده') && linePrelim.includes('۲ ریست'), [lineUnread, lineMeasured, linePrelim].join(' | ').slice(0, 500));
  report('H3: no page error through the frame checks', p.errors.length === 0, p.errors.map(e => (e && e.message) || String(e)).join(' | '));
  p.page('globalThis.confirm = () => true');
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

// ---- P1 fix round: the confirm of «ثبت آفست‌ها در فایل نازل‌ها» says what the frame can and cannot vouch for, and never refuses for it ----
// The record's proposal carries the datum id the measurement was taken under, its provenance the datum SOURCE, and status_at_begin the datum EVENT.
// A legacy record (a random id, source switch_home) is «the same frame, unsigned»: the confirm says so (a page that said nothing would read as «fine»).
{
  const STOP_NOTE = 'نقطهٔ توقف بعد از Home به حکم صاحب دستگاه';
  const MOVED = 'مرجع دستگاه از زمان این اندازه‌گیری عوض شده';
  const REHOMED = 'بعد از این اندازه‌گیری دوباره Home شده';
  const UNSIGNED = 'بدون امضا';
  const cases = [
    ['a legacy record (random id, source switch_home) under a stable frame', { datum_id: 'sh-fedcba9876', datum_source: 'switch_home', datum_event_id: 'ev2' }, '0a1b2c3d4e5f', { datum_source: 'switch_home' },
      [UNSIGNED, 'فقط نشان داده می‌شود'], [MOVED, REHOMED]],
    ['a stable id that is not the one in force (the homing setup changed)', { datum_id: 'sh-fedcba9876', datum_source: 'switch_home', datum_event_id: 'ev2' }, 'sh-0123456789', { datum_source: 'switch_home' },
      [MOVED, 'تنظیم Home', STOP_NOTE], [UNSIGNED, REHOMED]],
    ['a measurement under a mark, a Reset since', { datum_id: 'sh-fedcba9876', datum_source: 'switch_home', datum_event_id: 'ev2' }, 'ab12cd34ef56', { datum_source: 'mark' },
      [MOVED, 'مرجعی از نوع دیگر'], [UNSIGNED, REHOMED]],
    ['the same stable frame, another Reset since (the event differs)', { datum_id: 'sh-fedcba9876', datum_source: 'switch_home', datum_event_id: 'ev2' }, 'sh-fedcba9876', { datum_source: 'switch_home', status_at_begin: { datum_event_id: 'ev1' } },
      [REHOMED, 'اندازه‌گیری نشده'], [MOVED, UNSIGNED]],
    ['the same stable frame, the same Reset', { datum_id: 'sh-fedcba9876', datum_source: 'switch_home', datum_event_id: 'ev1' }, 'sh-fedcba9876', { datum_source: 'switch_home', status_at_begin: { datum_event_id: 'ev1' } },
      [], [MOVED, UNSIGNED, REHOMED]],
    ['no datum in force', { datum_id: '', datum_source: '', datum_event_id: '' }, 'sh-fedcba9876', { datum_source: 'switch_home' },
      [], [MOVED, UNSIGNED, REHOMED]],
  ];
  for (const [what, status, datum, prov, must, mustNot] of cases) {
    const h = harness({ confirm: false, activateKind: 'nozzle_axes', status });
    const result = axesResult();
    result.proposal.datum_id = datum;
    h.records[RID_AX] = { id: RID_AX, kind: 'nozzle_axes', result, verdict: { level: 'ok', checks: [] }, provenance: prov };
    const r = await h.run(`vcalAxesAccept('${RID_AX}', 'vcalHistOut')`);
    const ct = h.confirms[h.confirms.length - 1] || '';
    report(`vcalAxesAccept confirm, ${what}: asked once; says ${must.length ? must.map(m => '«' + m.slice(0, 18) + '…»').join(' and ') : 'nothing about the frame'}${mustNot.length ? '; not the others' : ''}; nothing written, nothing activated`,
      r === false && h.confirms.length === 1 && has(ct, RID_AX) && must.every(m => ct.includes(m)) && mustNot.every(m => !ct.includes(m)) && axOffsetPosts(h).length === 0 && h.camCalls(/^\/cal\/activate/).length === 0 && !/undefined|NaN/.test(ct), ct.slice(0, 400));
  }
  // The same legacy record, the confirm accepted: the offsets ARE written (a note is not a refusal).
  const hy = harness({ confirm: true, activateKind: 'nozzle_axes', status: { datum_id: 'sh-fedcba9876', datum_source: 'switch_home', datum_event_id: 'ev2' } });
  const resultY = axesResult(); resultY.proposal.datum_id = '0a1b2c3d4e5f';
  hy.records[RID_AX] = { id: RID_AX, kind: 'nozzle_axes', result: resultY, verdict: { level: 'ok', checks: [] }, provenance: { datum_source: 'switch_home' } };
  const ry = await hy.run(`vcalAxesAccept('${RID_AX}', 'vcalHistOut')`);
  report('vcalAxesAccept, a legacy (unsigned) record and the confirm accepted: the offsets are written once; the unsigned note is a note, not a refusal', ry === true && axOffsetPosts(hy).length === 1);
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
  pm.page(`renderCalibTable({ nozzles: { 1: { letter: '<i>L</i>', wobble_phase_deg: '<b>p</b>', focus_z_steps: '<u>z</u>', calibrated: true, last_cal: '<s>d</s>' } } })`);
  const tb = String(pm.page("document.getElementById('calibTableBody').innerHTML"));
  report('C8 matrix: a hostile letter, phase, focus depth and last-cal date are escaped in their cells',
    tb.includes('&lt;i&gt;L&lt;/i&gt;') && tb.includes('&lt;b&gt;p&lt;/b&gt;') && tb.includes('&lt;u&gt;z&lt;/u&gt;') && tb.includes('&lt;s&gt;d&lt;/s&gt;')
    && !tb.includes('<i>L</i>') && !tb.includes('<b>p</b>') && !tb.includes('<u>z</u>') && !tb.includes('<s>d</s>'), tb.slice(0, 200));
  pm.off();
}
// ---- S1 (2026-11-11): the matrix shows nozzle 1 as the X/Y reference, and a placeholder is not shown as if it were a value ----
// The server seeds focus_z_steps 600 and no phase (null) for a nozzle nobody measured. A focus is shown only for a nozzle whose calibrated flag is set (the
// server reads it for no other), a phase only when the file holds one; otherwise «اندازه‌گیری نشده». Nozzle 1 in the nozzle_1 frame at 0, 0 gets a «نازل مرجع» tag
// beside its name; the status column (calibrated: the bottom-camera focus and the operator's centring) is not changed.
{
  const pm = await bootPage({ cam_xx: null, bcam_xx: null }, null);
  const cellsOf = (tb, n) => {
    const row = tb.split('</tr>').find(r => r.includes(`<b>نازل ${n}</b>`)) || '';
    return [...row.matchAll(/<td[^>]*>([\s\S]*?)<\/td>/g)].map(m => m[1]);
  };
  const plain = s => String(s).replace(/<[^>]*>/g, '').trim();
  const draw = cal => { pm.page(`renderCalibTable(${JSON.stringify(cal)})`); return String(pm.page("document.getElementById('calibTableBody').innerHTML")); };
  const NOZ = (extra = {}) => Object.assign({ letter: 'A', tip_type: 'unknown', offset_x_mm: 0, offset_y_mm: 0, wobble_um: null, wobble_phase_deg: null, focus_z_steps: 600, calibrated: false, last_cal: null }, extra);
  const cal = {
    offset_frame: 'nozzle_1',
    nozzles: {
      1: NOZ(),                                                                                        // the reference, nothing measured: seeded placeholders
      2: NOZ({ letter: 'B', offset_x_mm: 22.25, offset_y_mm: -0.05, calibrated: true, focus_z_steps: 1030, wobble_um: 12, wobble_phase_deg: 12.5 }),   // measured
      3: NOZ({ letter: 'C', offset_x_mm: 44.2, offset_y_mm: 0.2 }),                                   // a factory seed
      4: NOZ({ letter: 'D', offset_x_mm: 66.1, calibrated: true, wobble_um: 3, wobble_phase_deg: 0 }),   // a measured phase that is really 0, focus 600 set with the flag
    },
  };
  const tb = draw(cal);
  const c1 = cellsOf(tb, 1), c2 = cellsOf(tb, 2), c3 = cellsOf(tb, 3), c4 = cellsOf(tb, 4);
  report('S1 matrix: nozzle 1 (reference, nothing measured) carries the «نازل مرجع X/Y» tag beside its name; nozzles 2 to 4 do not', c1[0].includes('نازل مرجع X/Y') && c1[0].includes('class="tag dim"') && [c2, c3, c4].every(c => !c[0].includes('نازل مرجع')), c1[0]);
  report('S1 matrix: the reference\'s offsets are shown as the stored 0.000, 0.000 (no value changes)', plain(c1[3]) === '0.000' && plain(c1[4]) === '0.000' && plain(c2[3]) === '22.250' && plain(c2[4]) === '-0.050', [c1[3], c1[4], c2[3], c2[4]].join(' '));
  report('S1 matrix: a nozzle nobody measured (1 and 3) shows its focus and its phase as «اندازه‌گیری نشده», not as 600 and 0°',
    plain(c1[6]) === 'اندازه‌گیری نشده' && plain(c1[7]) === 'اندازه‌گیری نشده' && plain(c3[6]) === 'اندازه‌گیری نشده' && plain(c3[7]) === 'اندازه‌گیری نشده' && !/600|0°/.test(plain(c1[6] + c1[7] + c3[6] + c3[7])), [c1[6], c1[7], c3[6], c3[7]].join(' | '));
  report('S1 matrix: a measured nozzle (2) shows its phase and focus as numbers', plain(c2[6]) === '12.5°' && plain(c2[7]) === '1030', [c2[6], c2[7]].join(' | '));
  report('S1 matrix: a phase that really is 0 (a number in the file) is shown as 0°, not as unmeasured; the focus of a calibrated nozzle is shown (nozzle 4)', plain(c4[6]) === '0°' && plain(c4[7]) === '600', [c4[6], c4[7]].join(' | '));
  report('S1 matrix: the unmeasured words are the dim colour, not a tag, and the status column of a nozzle that is not the reference still reports the calibrated flag (calibrated: «تنظیم‌شده توسط اپراتور»; not calibrated: «اندازه‌گیری نشده»)',
    c1[6].includes('var(--dim)') && plain(c2[8]) === 'تنظیم‌شده توسط اپراتور' && plain(c3[8]) === 'اندازه‌گیری نشده' && plain(c4[8]) === 'تنظیم‌شده توسط اپراتور', [c1[8], c2[8], c3[8], c4[8]].map(plain).join(' | '));
  // The status cell of the REFERENCE row (not calibrated): it must not say the bare «اندازه‌گیری نشده» beside «نازل مرجع X/Y», which reads as an unmeasured offset. For
  // that nozzle the unset flag can only be the bottom-camera focus, and the cell says so; the flag's own value and the tag's class are unchanged (still the warn tag).
  const REF_FOCUS = 'فوکوس دوربین پایین اندازه‌گیری نشده';
  report('S1 matrix: the reference row with calibrated false says «' + REF_FOCUS + '» in its status cell, not the bare «اندازه‌گیری نشده», and the cell is still the warn tag (the flag is not set)',
    plain(c1[8]) === REF_FOCUS && c1[8].includes('class="tag warn"') && plain(c1[8]) !== 'اندازه‌گیری نشده' && !plain(c1[0] + c1[8]).replace(REF_FOCUS, '').includes('اندازه‌گیری نشده'), c1[8]);
  const refCal = draw({ offset_frame: 'nozzle_1', nozzles: { 1: NOZ({ calibrated: true, focus_z_steps: 612 }) } });
  report('S1 matrix: the reference row with calibrated true says «تنظیم‌شده توسط اپراتور» as any nozzle does, and keeps the tag', plain(cellsOf(refCal, 1)[8]) === 'تنظیم‌شده توسط اپراتور' && cellsOf(refCal, 1)[0].includes('نازل مرجع X/Y') && plain(cellsOf(refCal, 1)[7]) === '612', [cellsOf(refCal, 1)[0], cellsOf(refCal, 1)[8]].map(plain).join(' | '));
  // the reference is a state of the file's frame and of the stored offset
  const legacy = draw({ offset_frame: 'top_camera_legacy', nozzles: { 1: NOZ() } });
  const nonZero = draw({ offset_frame: 'nozzle_1', nozzles: { 1: NOZ({ offset_x_mm: 0.4 }) } });
  const noFrame = draw({ nozzles: { 1: NOZ() } });
  const textZero = draw({ offset_frame: 'nozzle_1', nozzles: { 1: NOZ({ offset_x_mm: '0' }) } });
  report('S1 matrix: not the reference in the legacy frame, with a stored offset that is not 0, 0, or with a text offset; with offset_frame absent it is (as the reach card reads a file)',
    !cellsOf(legacy, 1)[0].includes('نازل مرجع') && !cellsOf(nonZero, 1)[0].includes('نازل مرجع') && !cellsOf(textZero, 1)[0].includes('نازل مرجع') && cellsOf(noFrame, 1)[0].includes('نازل مرجع X/Y'),
    [legacy, nonZero, textZero, noFrame].map(t => plain(cellsOf(t, 1)[0])).join(' | '));
  report('S1 matrix: a nozzle 1 that is NOT the reference (legacy frame, non-zero offset, text offset) keeps the bare «اندازه‌گیری نشده» in its status cell; the focus wording is the reference\'s alone',
    [legacy, nonZero, textZero].every(t => plain(cellsOf(t, 1)[8]) === 'اندازه‌گیری نشده') && plain(cellsOf(noFrame, 1)[8]) === REF_FOCUS, [legacy, nonZero, textZero, noFrame].map(t => plain(cellsOf(t, 1)[8])).join(' | '));
  const bare = draw({ nozzles: { 1: { letter: 'A' }, 2: { letter: 'B', calibrated: true } } });
  report('S1 matrix: a row with nothing in it (no phase, no focus, no calibrated flag) shows both as «اندازه‌گیری نشده», and a calibrated row with no focus does too',
    plain(cellsOf(bare, 1)[6]) === 'اندازه‌گیری نشده' && plain(cellsOf(bare, 1)[7]) === 'اندازه‌گیری نشده' && plain(cellsOf(bare, 2)[7]) === 'اندازه‌گیری نشده', [cellsOf(bare, 1)[6], cellsOf(bare, 1)[7], cellsOf(bare, 2)[7]].map(plain).join(' | '));
  // A file written by hand may hold an empty string where the server writes null or a number: it is no more a value than null is. Each of the three
  // empty forms of the phase and of the focus (undefined, null, '') is shown as «اندازه‌گیری نشده», never as a lone «°» or an empty cell.
  const empt = draw({ nozzles: { 1: { letter: 'A', wobble_phase_deg: '', focus_z_steps: '' }, 2: { letter: 'B', calibrated: true, wobble_phase_deg: '', focus_z_steps: '' }, 3: { letter: 'C', wobble_phase_deg: null, focus_z_steps: null, calibrated: true } } });
  report('S1 matrix: an empty-string phase and focus (hand-edited file) read as «اندازه‌گیری نشده», for a nozzle not calibrated and for one calibrated; a null focus of a calibrated nozzle too',
    [1, 2].every(k => plain(cellsOf(empt, k)[6]) === 'اندازه‌گیری نشده' && plain(cellsOf(empt, k)[7]) === 'اندازه‌گیری نشده') && plain(cellsOf(empt, 3)[6]) === 'اندازه‌گیری نشده' && plain(cellsOf(empt, 3)[7]) === 'اندازه‌گیری نشده' && !plain(cellsOf(empt, 1)[6]).includes('°'),
    [1, 2, 3].map(k => plain(cellsOf(empt, k)[6]) + ' / ' + plain(cellsOf(empt, k)[7])).join(' | '));
  report('S1 matrix: no page error', pm.errors.length === 0, pm.errors.map(e => (e && e.message) || String(e)).join(' | '));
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

done();
