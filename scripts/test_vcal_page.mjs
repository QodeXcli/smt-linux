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
report('the block calls no api() of a route outside the plan\'s four (moveto, z-to, r, light)',
  [...block.matchAll(/\bapi\(`([^`?]*)/g)].every(m => ['/api/moveto', '/api/head/z-to', '/api/head/r', '/api/camera/light'].includes(m[1]))
  && /\bapi\(/.test(block), [...block.matchAll(/\bapi\(`([^`?]*)/g)].map(m => m[1]).join(', '));
report('the executor\'s header comment states every standing residual',
  ['single-channel and needs a person', 'external device monitoring (EDM)', 'no guard interlock', 'no controller- or drive-enforced travel limit',
    'racking (Y1 against Y2) is undetected', 'acknowledge nothing', '106r'].every(s => block.includes(s)));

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
  return a;
}

// One vm with the VCAL block and stubs. cfg: status overrides, the plan, and hooks for each kind of
// call. Every call lands in h.calls in order: {kind: api|server|wait|cam|confirm, ...}.
function harness(cfg = {}) {
  const h = { calls: [], toasts: [], logs: [], confirms: [], els: new Map(), draws: [], errors: [], cfg };
  const clock = { now: 5_000_000, timers: new Map(), nextId: 1 };
  h.clock = clock;
  const status = Object.assign(baseStatus(), cfg.status || {});
  h.status = status;
  const cam = h.cam = { cancelled: new Set(), began: 0, sid: 's1' };
  const el = id => {
    if (!h.els.has(id)) {
      const e = {
        id, innerHTML: '', textContent: '', value: '', disabled: false, style: {}, attrs: {}, width: 180, height: 180,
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
  const inputs = Object.assign({ vcalPitch: '3.0', vcalPlateMm: '36', vcalPitchTol: '2', vcalHalf: '2', vcalZMsPerMm: '100' }, cfg.inputs || {});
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
      h.calls.push({ kind: 'api', path });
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
      return clone(status);
    },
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
      if (fin && fin.activated) h.activeKinds = [fin.kind];
      return fin;
    }
    if (p === '/cal/active') return cfg.active ? cfg.active(h) : activeAnswer(h.activeKinds || []);
    if (p.startsWith('/cal/activate?id=')) { const k = cfg.activateKind || 'top_plate'; h.activeKinds = [k]; return { ok: true, id: decodeURIComponent(p.slice(17)), activated: true }; }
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
`;
  new vm.Script(prelude, { filename: 'prelude.js' }).runInContext(ctx);
  new vm.Script(block, { filename: pagePath, lineOffset: blockLine }).runInContext(ctx);
  h.page = expr => vm.runInContext(expr, ctx);
  h.page('machineState = ' + JSON.stringify(status));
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
    'plan_outside_envelope', 'bad_input', 'ask_generic', 'move_not_reached'];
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
    'scale_x', 'scale_y', 'pitch_mm', 'u', 'v', 'half_mm', 'min_half_mm', 'px', 'py', 'tol_mm', 'done', 'total', 'rms_um', 'lim_um', 'off_plate', 'dx', 'dy', 'hx', 'hy', 'code'];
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
  report('a refusal with code run_busy is worded by its code; one without, by translateRefusal', (() => {
    const a = h.page('VISION_FA.refused({ error: "Production run in progress", code: "run_busy" })');
    const b = h.page('VISION_FA.refused({ error: "Target X=1 Y=2 is outside the soft limits" })');
    return a.startsWith(h.page('VCAL_CODE_FA.run_busy')) && b.includes('TR[Target X=1 Y=2 is outside the soft limits]');
  })());
  // Python's round(x, 3) for the plan_outside_limits detail, ties to even.
  report('vcalRound is Python\'s round(): an exact tie goes to even',
    h.page('[vcalRound(300.0625, 3), vcalRound(300.1875, 3), vcalRound(0.0625, 3), vcalRound(-2.5, 0), vcalRound(1.0005, 3), vcalRound(12.34567, 3)].join()') === '300.062,300.188,0.062,-2,1,12.346');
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
  report('a warn verdict: stored, not activated, no bridge posted, «فعال کن» offered', h.ofKind('server').filter(c => c.path.startsWith('/api/topcam/cal')).length === 0
    && out.includes(`vcalActivate('${RID_TOP}', 'top_plate')`) && out.includes('tag warn'));
  await h.run(`vcalActivate('${RID_TOP}', 'top_plate')`);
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
  report('a warn bottom_map record: «فعال کن» with its id and the literal kind', h2.out(B2).includes(`vcalActivate('${RID_BOT}', 'bottom_map')`));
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
    return new Proxy(function () {}, {
      get(t, p) {
        if (p === Symbol.toPrimitive) return () => '';
        if (p === Symbol.iterator) return function* () {};
        if (typeof p === 'symbol' || p === 'then') return undefined;
        if (store.has(p)) return store.get(p);
        if (p === 'value' || p === 'textContent' || p === 'innerHTML' || p === 'innerText') return '';
        if (p === 'checked' || p === 'disabled' || p === 'hidden') return false;
        if (p === 'length') return 0;
        if (!kids.has(p)) kids.set(p, element(`${name}.${String(p)}`));
        return kids.get(p);
      },
      set(t, p, v) { store.set(p, v); return true; },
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
      if (r.path === '/api/vision/nozzle-center') return { ok: true, status: 200, json: async () => ({ detected: false }) };
      throw new TypeError('Failed to fetch');
    }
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
    'zHomeBoard()', 'allZUpMaster()'];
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

done();
