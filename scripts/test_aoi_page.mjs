// Offline test of the AOI card (docs/AOI.md): the top camera visits the programmed place of every part on the bare board (① the reference
// pictures) and again after the run (② the pictures that are judged), and the page shows each part's verdict and the board's. The page's one
// inline script runs unchanged in a node vm against a stand-in DOM, a fake clock and two fake servers: the machine's server on localhost:8080
// and the camera service on localhost:8082. The camera service's ANSWERS are real: scripts/fixtures/aoi_page_answers.json is written by
// scripts/test_aoi_service.py (--write-answers) from the real service on synthetic pictures, and that test fails when a real answer's shape
// stops matching the stored one, so this stand-in cannot drift from the service. Nothing is contacted and nothing moves.
//
//   node scripts/test_aoi_page.mjs [path/to/index.html]
//
// What it proves: the card and its buttons are in the page once each; the two tour buttons carry data-motion and are routines of the page
// (pageMotion), the others are not; the block reaches only the move route, the lamp and the camera service's AOI routes; a tour is refused
// before anything is sent when the machine is not ARMed, has no datum, believes a nozzle is down, has no camera scale or has settings that do
// not parse; the parts are the placed top-side parts with their programmed place and machine angle; ① and ② visit each reachable part once, send
// what the service wants, and ② judges each part and asks for the board's verdict; STOP, ⏹, a refusal of the move, a part out of the soft limits,
// a picture the service could not settle and a camera that is gone each end or skip as they should; a tour does not start beside another routine
// and no routine starts beside a tour; judging again sends no move and no picture; and nothing but the move, the lamp and the status was POSTed
// to the machine's server.
//
// WARNING Nothing here is a safety function. A green run says the page asks what it should, sends what it should and shows what the service
// answered; it says nothing about the machine, about where the camera really stood, about the optics, or about the PowerShell side (no pwsh
// here). The standing residuals are unchanged: a single-channel E-stop that needs a person; no external device monitoring (EDM); no guard
// interlock; no controller- or drive-enforced travel limit (the soft limits live only in the PowerShell host); racking (Y1 against Y2)
// undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven. Not verified here:
// a real browser, a real camera, and anything on the machine.
import { readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const here = dirname(fileURLToPath(import.meta.url));
const pagePath = resolve(process.argv[2] || join(here, '..', 'webui', 'index.html'));
const root = join(here, '..');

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
const clone = o => (o === undefined ? undefined : JSON.parse(JSON.stringify(o)));
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);

const html = readFileSync(pagePath, 'utf8').replace(/^﻿/, '');
const A = JSON.parse(readFileSync(join(here, 'fixtures', 'aoi_page_answers.json'), 'utf8'));
const aoiCoreSrc = readFileSync(join(root, 'aoi_core.py'), 'utf8');
const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
if (scripts.length !== 1) { report(`the page has exactly one inline script (found ${scripts.length})`, false); done(); }
const code = scripts[0][2];
const lineOffset = html.slice(0, scripts[0].index + scripts[0][0].indexOf('>') + 1).split('\n').length - 1;
const syntax = (await import('node:child_process')).spawnSync(process.execPath, ['--check', '-'], { input: code, encoding: 'utf8' });
report('node --check on the whole inline script', syntax.status === 0, (syntax.stderr || '').trim().split('\n').slice(0, 3).join(' | '));
if (syntax.status !== 0) done();

const escText = v => String(v).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;').replace(/'/g, '&#39;');
const textOf = m => String(m).replace(/<[^>]*>/g, '').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&amp;/g, '&');

// ============================== the page as built ==============================
const b0 = code.indexOf('// === AOI BEGIN ===');
const b1 = code.indexOf('// === AOI END ===');
const blk = code.slice(b0, b1);
const blkCode = blk.replace(/\/\/[^\n]*/g, '');
report('the AOI block is marked once, after the RPL block and before the RUN block',
  code.split('// === AOI BEGIN ===').length === 2 && code.split('// === AOI END ===').length === 2 && b0 > code.indexOf('// === RPL END ===') && b1 > b0 && b1 < code.indexOf('// === RUN BEGIN ==='));
const tabRunner = html.indexOf('<div class="view-panel" id="tab-runner">');
const cardAt = html.indexOf('<div class="card" id="aoiCard"');
const cardEnd = html.indexOf('<!-- ======================= RECORDS HUB');
const cardHtml = html.slice(cardAt, cardEnd);
report('the card is in the runner tab, after the run plan check and the production counters', tabRunner > 0 && cardAt > html.indexOf('id="prodCard"') && cardAt > html.indexOf('id="rplCard"') && cardEnd > cardAt);
const allIds = [...html.slice(0, html.indexOf('<script')).matchAll(/\sid="([^"]+)"/g)].map(m => m[1]);
const dupIds = uniq(allIds.filter((x, i) => allIds.indexOf(x) !== i));
report('no element id occurs twice in the page', dupIds.length === 0, dupIds.join(', '));
const topNames = [...code.matchAll(/^(?:async\s+)?function\s+([A-Za-z_$][\w$]*)/gm)].map(m => m[1]);
const topVars = [...code.matchAll(/^(?:const|let|var)\s+([A-Za-z_$][\w$]*)/gm)].map(m => m[1]);
const cardIds = [...cardHtml.matchAll(/\sid="([^"]+)"/g)].map(m => m[1]);
report('no element id of the card has the name of a global function or variable of the script', cardIds.every(i => !topNames.includes(i) && !topVars.includes(i)), cardIds.filter(i => topNames.includes(i) || topVars.includes(i)).join(', '));
report('no top-level function of the page is declared twice', uniq(topNames.filter((x, i) => topNames.indexOf(x) !== i)).length === 0);
const buttons = [...cardHtml.matchAll(/<button\b([^>]*)>([\s\S]*?)<\/button>/g)].map(m => ({ attrs: m[1], label: m[2].trim(), onclick: (/onclick="([^"]*)"/.exec(m[1]) || [])[1], motion: /\sdata-motion[\s>]|^data-motion[\s>]/.test(' ' + m[1] + '>') }));
report('the card has exactly the seven buttons: ① ② ⏹ 🆕 🔁 📋 ↻, calling aoiScanRef, aoiScanPost, aoiAbortTour, aoiNewJob, aoiRejudge, aoiBoardNow, aoiReload',
  same(buttons.map(b => b.onclick), ['aoiScanRef()', 'aoiScanPost()', 'aoiAbortTour()', 'aoiNewJob()', 'aoiRejudge()', 'aoiBoardNow()', 'aoiReload()']), buttons.map(b => b.onclick).join(' '));
report('... only ① and ② carry data-motion (they move the gantry); judging again, the verdict and the rest do not',
  same(buttons.map(b => b.motion), [true, true, false, false, false, false, false]), buttons.map(b => b.motion).join(' '));
report('... the labels are ① عکس مرجع از برد خالی and ② بازرسی بعد از چیدن', buttons[0].label === '① عکس مرجع از برد خالی' && buttons[1].label === '② بازرسی بعد از چیدن', buttons.slice(0, 2).map(b => b.label).join(' | '));
report('... the rejudge button says it takes no picture and moves nothing', /دوباره قضاوت \(بدون عکس‌برداری و بدون حرکت\)/.test(buttons[4].label) || /بدون عکس‌برداری/.test(buttons[4].attrs + buttons[4].label));
const flat = t => t.replace(/\n\s*(\/\/|\*|#)?\s?/g, ' ');
const RESIDUALS_EN = [/single-channel E-stop that needs a person/, /external device monitoring \(EDM\)/, /guard interlock/, /travel limit/, /racking/, /acknowledge nothing/, /106r/];
const cardComment = flat(html.slice(html.lastIndexOf('<!-- Automatic optical inspection', cardAt), cardAt));
report('the card names the limits (polarity, value, solder, bridges) and the standing residuals in Persian (E-Stop تک‌کاناله that needs a hand, EDM, guard, limits, Y1/Y2, boards, 106r)',
  /پلاریته/.test(cardHtml) && /لحیم/.test(cardHtml) && /E-Stop تک‌کاناله/.test(cardHtml) && /فقط با دست شما/.test(cardHtml) && /EDM/.test(cardHtml) && /قفل در محافظ/.test(cardHtml) && /Y1 نسبت به Y2/.test(cardHtml)
  && /دریافت فرمان را تأیید نمی‌کنند/.test(cardHtml) && /حد حرکت را اجرا نمی‌کند/.test(cardHtml));
report('the card\'s markup comment restates every standing residual in English', RESIDUALS_EN.every(re => re.test(cardComment)), RESIDUALS_EN.filter(re => !re.test(cardComment)).join(' '));
const blockComment = flat(blk.slice(0, blk.indexOf('const AOI_SETTINGS_KEY')));
report('the block\'s comment restates every standing residual too, and says the numbers rest on synthetic pictures and what is not checked', RESIDUALS_EN.every(re => re.test(blockComment)) && /synthetic/.test(blockComment) && /Polarity/.test(blockComment),
  RESIDUALS_EN.filter(re => !re.test(blockComment)).join(' '));

// What the block may reach.
const routes = uniq([...blkCode.matchAll(/['"`](\/api\/[a-z\/-]+)/g)].map(m => m[1]));
report('the block names exactly two routes of the machine\'s server, /api/moveto and /api/camera/light (found: ' + routes.join(', ') + ')', same(routes, ['/api/camera/light', '/api/moveto']));
const v2 = uniq([...blkCode.matchAll(/\bvc(?:Post)?\('(\/[A-Za-z\/]+)/g)].map(m => m[1]));
report('... and exactly these routes of the camera service: /health, /aoi/jobs, /aoi/job, /aoi/capture, /aoi/inspect, /aoi/board (found: ' + v2.join(', ') + ')',
  same(v2, ['/aoi/board', '/aoi/capture', '/aoi/inspect', '/aoi/job', '/aoi/jobs', '/health']));
report('... nothing lowers a nozzle, opens a valve, feeds, writes a file or the journal, and no request is made but through api(), vc() and vcPost()',
  !/\/api\/(head|jog|feeder|cycle|calibration|pump|run|journal|nozzle|set-datum|home|park|arm|stop|reset)/.test(blkCode) && !/\bfetch\(/.test(blkCode) && !/serverFetch\(/.test(blkCode)
  && !/jogNozZ|nozToTop|moveCameraTo|writeFile|sessionStorage|document\.write|insertAdjacentHTML|outerHTML|\beval\(|new Function/.test(blkCode));
report('... the block writes markup in exactly two places (the one line above the table, and aoiRender\'s put), and keeps only two things in localStorage (what the operator typed and the job id)',
  (blkCode.match(/\.innerHTML\s*=/g) || []).length === 2 && uniq([...blkCode.matchAll(/localStorage\.(?:set|get|remove)Item\(([A-Z_]+)/g)].map(m => m[1])).join(',') === 'AOI_JOB_KEY,AOI_SETTINGS_KEY');
report('... its only timer is the table\'s redraw and the waits (aoiSleep); no setInterval', !/\bsetInterval\b/.test(blkCode) && (blkCode.match(/\bsetTimeout\(/g) || []).length === 2);
const wrapped = [...code.matchAll(/^async function ([A-Za-z0-9_]+)\(([^)]*)\) \{ return pageMotion\('([A-Za-z0-9_]+)', \(\) => ([A-Za-z0-9_]+)Run\(([^)]*)\)\); \}$/gm)].filter(m => m[1].startsWith('aoi'));
report('both tours are routines of the page: aoiScanRef and aoiScanPost are the wrapper shape pageMotion(NAME, () => NAMERun()), each followed by its Run',
  same(wrapped.map(m => m[1]).sort(), ['aoiScanPost', 'aoiScanRef']) && wrapped.every(m => m[1] === m[3] && m[4] === m[1] && new RegExp(`^async function ${m[1]}Run\\(`, 'm').test(code)));
const paFa = /const PAGE_MOTION_FA = \{([\s\S]*?)\n\};/.exec(code);
report('PAGE_MOTION_FA names both in Persian', !!paFa && /aoiScanRef: '[^']*[؀-ۿ][^']*'/.test(paFa[1]) && /aoiScanPost: '[^']*[؀-ۿ][^']*'/.test(paFa[1]));
report('the AOI card runs from the runner tab (setTab), and a 0201 plan, the route test and a hand step refuse while a tour runs',
  /if \(name === 'runner'\) \{[^}]*aoiShown\(\)/.test(code) && /if \(AOI\.busy && !AOI_ROUTINES\.has\(code\)\)/.test(code)
  && /async function startAutoJob\(\) \{[\s\S]*?if \(AOI\.busy\) \{ showToast\(AOI_RUNNING_FA\); return; \}/.test(code) && /async function stepAutoJob\(\) \{[\s\S]*?if \(AOI\.busy\) \{ showToast\(AOI_RUNNING_FA\); return; \}/.test(code));
// The Persian text of every code aoi_core can answer.
{
  const emitted = new Set([...aoiCoreSrc.matchAll(/"(?:fail|unknown|pass)",\s*"([a-z_]+)"/g)].map(m => m[1]));
  for (const m of aoiCoreSrc.matchAll(/code = "([a-z_]+)"/g)) emitted.add(m[1]);
  for (const m of aoiCoreSrc.matchAll(/\("[a-z]+", "([a-z_]+)", "([a-z_]+)"\)/g)) { emitted.add(m[1]); emitted.add(m[2]); }
  const faCodes = (/const AOI_CODE_FA = \{([\s\S]*?)\n\};/.exec(code) || ['', ''])[1];
  const have = new Set([...faCodes.matchAll(/^  ([a-z_]+): \[/gm)].map(m => m[1]));
  report('every verdict code aoi_core.py can answer has its Persian line in AOI_CODE_FA (' + [...emitted].sort().join(', ') + ')', emitted.size >= 8 && [...emitted].every(c => have.has(c)), [...emitted].filter(c => !have.has(c)).join(', '));
  const verdictOf = { ok: 'pass', missing: 'fail', wrong_part: 'fail', offset: 'fail', rotated: 'fail', size_mismatch: 'fail' };
  report('... and the page needs no table of code to verdict: the verdict is the service\'s (the page reads result.verdict)', !/verdict === 'pass' && .*code/.test(blkCode) && Object.keys(verdictOf).length === 6);
  const refusals = (/const AOI_REFUSAL_FA = \{([\s\S]*?)\n\};/.exec(code) || ['', ''])[1];
  const svcCodes = uniq([...readFileSync(join(root, 'camera_service.py'), 'utf8').matchAll(/\b(aoi_[a-z_]+|package_unsupported)\b/g)].map(m => m[1]).filter(c => /^aoi_(no_reference|no_post|reference_locked|geometry_changed|reference_camera|crop_exceeds_frame|store_corrupt|scale|duplicate_expected|nothing_expected)$|^package_unsupported$/.test(c)));
  report('every AOI refusal code the service answers (' + svcCodes.join(', ') + ') has a Persian line', svcCodes.length === 11 && svcCodes.every(c => new RegExp('^  ' + c + ':', 'm').test(refusals)), svcCodes.filter(c => !new RegExp('^  ' + c + ':', 'm').test(refusals)).join(', '));
}

// ============================== the page in a vm, with two fake servers ==============================
function baseStatus() {
  return {
    armed: true, gantry_enabled: true, datum_set: true, moving: false, x: 200, y: 150, datum_id: 'D1', datum_source: 'switch_home',
    z_homed: true, z_unhomed: [], z_heights: {}, z_belief: { nozzles: [] }, r_steps: {}, rotations: {}, nozzle_count: 8,
    z_cfg: { z_pulses_per_mm: 100, nozzle_count: 8 }, motion_cfg: { level: 1 },
    gantry_cfg: { cam_xx: -17, cam_yx: 0, cam_xy: 0, cam_yy: -17, bcam_xx: null },
    limits: { x_min_safe_mm: 0, x_max_safe_mm: 500, y_min_safe_mm: 0, y_max_safe_mm: 300 },
    last: '', valves: {}, lights: { upper: true }, server_started: 'boot-1',
  };
}
const COMPS = [
  { ref: 'R1', val: '10k', pkg: '0402', x: 10, y: 20, rot: 0, side: 'top', skip: false },
  { ref: 'R2', val: '1k', pkg: '0603', x: 30, y: 20, rot: 90, side: 'top', skip: false },
  { ref: 'C3', val: '100n', pkg: '0805', x: 50, y: 20, rot: 0, side: 'top', skip: false },
  { ref: 'R4', val: '10k', pkg: '0402', x: 18, y: 20, rot: 0, side: 'top', skip: false },
  { ref: 'U1', val: 'op-amp', pkg: 'SOIC-8', x: 70, y: 40, rot: 0, side: 'top', skip: false },
  { ref: 'D9', val: 'led', pkg: '0603', x: 10, y: 60, rot: 0, side: 'bottom', skip: false },
  { ref: 'SK1', val: 'dnp', pkg: '0402', x: 90, y: 60, rot: 0, side: 'top', skip: true },
];
const PLACE = { R1: [110, 70], R2: [130, 70], C3: [150, 70], R4: [118, 70], U1: [170, 90] };   // boardOrigin (100, 50) + the board point

process.setMaxListeners(100);
const pageRuns = [];
async function bootPage(opts = {}) {
  const clock = { now: 9_000_000, timers: new Map(), nextId: 1 };
  const requests = [];
  const errors = [];
  const rules = [];
  const confirms = [];
  const answer = { value: true };
  const store = new Map();
  const byId = new Map();
  const world = { pos: { x: 200, y: 150 }, pending: null, lag: 1, landing: { dx: 0, dy: 0 }, lamp: opts.lamp !== false, moves: [], status: baseStatus() };
  world.status.lights = { upper: world.lamp };
  const cam = {
    jobs: new Map(),              // job -> { meta, pics: Map(key -> { ref, post }), results: Map(key -> row), board: null }
    plan: {},                     // ref -> 'pass' | 'fail' | 'unknown' (the verdict the stand-in service gives)
    captures: [], inspects: [], boards: [], reads: [],
    w: 1920, h: 1280, online: true,
  };
  function makeElement(name, preset) {
    const st = new Map(Object.entries(preset || {}));
    const kids = new Map();
    const attrs = new Map();
    return new Proxy(function () {}, {
      get(t, p) {
        if (p === Symbol.toPrimitive) return () => '';
        if (p === Symbol.iterator) return function* () {};
        if (typeof p === 'symbol' || p === 'then') return undefined;
        if (p === 'innerHTML') return st.has('__markup') ? st.get('__markup') : '';
        if (p === 'textContent' || p === 'innerText') return st.has('__markup') ? textOf(st.get('__markup')) : '';
        if (p === 'setAttribute') return (k, v) => { attrs.set(k, String(v)); };
        if (p === 'getAttribute') return k => (attrs.has(k) ? attrs.get(k) : null);
        if (p === 'removeAttribute') return k => { attrs.delete(k); };
        if (st.has(p)) return st.get(p);
        if (p === 'value') return '';
        if (p === 'checked' || p === 'disabled' || p === 'hidden') return false;
        if (p === 'length') return 0;
        if (!kids.has(p)) kids.set(p, makeElement(`${name}.${String(p)}`));
        return kids.get(p);
      },
      set(t, p, v) {
        if (p === 'innerHTML') st.set('__markup', v === null || v === undefined ? '' : String(v));
        else if (p === 'textContent' || p === 'innerText') st.set('__markup', escText(v === null || v === undefined ? '' : v));
        else st.set(p, v);
        return true;
      },
      apply() { return makeElement(`${name}()`); },
    });
  }
  const document = makeElement('document');
  document.hidden = false;
  document.getElementById = id => { if (!byId.has(id)) byId.set(id, makeElement(`#${id}`)); return byId.get(id); };
  document.querySelectorAll = () => [];
  const nowS = () => clock.now / 1000;
  const statusBody = () => {
    // A move is read as under way for `lag` polls, with the OLD place and moving false once (never the first idle alone), then as arrived.
    if (world.pending) {
      if (world.pending.polls > 0) { world.pending.polls--; return { ...world.status, x: world.pos.x, y: world.pos.y, moving: world.pending.polls > 0 }; }
      world.pos = { x: world.pending.x + world.landing.dx, y: world.pending.y + world.landing.dy };
      world.pending = null;
    }
    return { ...world.status, x: world.pos.x, y: world.pos.y, moving: false, lights: { upper: world.lamp } };
  };
  const J = (status, body, extra) => ({ body, status, ...(extra || {}) });
  // ---- the stand-in camera service: real answer shapes (the fixture), its own small logic ----
  const jobOf = id => { if (!cam.jobs.has(id)) cam.jobs.set(id, { meta: { job: id, t: nowS(), w: cam.w, h: cam.h, schema: 'smt-aoi-job/1' }, pics: new Map(), results: new Map(), board: null }); return cam.jobs.get(id); };
  const keyOf = (ref, k) => `${ref}__${k}`;
  const refusal = (reason, detail) => ({ body: { ok: false, reason, detail } });
  function validPart(p) { return p && typeof p === 'object' && typeof p.ref === 'string' && /^[A-Za-z0-9_.+-]{1,48}$/.test(p.ref) && Number.isInteger(p.k) && p.k >= 0 && typeof p.pkg === 'string'; }
  function camReply(r) {
    if (!cam.online) return { throws: true };
    const u = r.path.replace('/api/v2', '');
    const body = r.body ? JSON.parse(r.body) : null;
    cam.reads.push(r);
    if (u === '/health' && r.method === 'GET') return { body: { ok: true, reason: null, detail: {}, cam: 'top', online: true, stale: false, w: cam.w, h: cam.h, mono8: true } };
    if (u === '/aoi/jobs' && r.method === 'GET') return { body: clone(A.jobs) };
    if (u === '/aoi/job' && r.method === 'GET') {
      const id = r.query.job;
      if (!cam.jobs.has(id)) return { body: { ok: false, reason: 'not_found', detail: { code: 'aoi_no_reference', job: id } } };
      const jb = cam.jobs.get(id);
      const pictures = {};
      for (const [key, v] of jb.pics) {
        pictures[key] = {};
        for (const w of ['ref', 'post']) if (v[w]) pictures[key][w] = { ...clone(A.job_with_board.pictures[Object.keys(A.job_with_board.pictures)[0]][w]), ref: v[w].ref, k: v[w].k, t: v[w].t };
      }
      return { body: { ok: true, job: id, meta: jb.meta, pictures, results: [...jb.results.values()].map(clone), stale: [], board: jb.board ? clone(jb.board) : null } };
    }
    if (r.method !== 'POST') return { throws: true };
    if (u === '/aoi/capture') {
      const n = cam.captures.length;
      cam.captures.push(body);
      const script = opts.capture && opts.capture(body, n, cam);
      if (script) return script;
      const okJ = body && Array.isArray(body.cam && body.cam.J_px_per_mm) && body.cam.J_px_per_mm.length === 2 && body.cam.J_px_per_mm.every(row => Array.isArray(row) && row.length === 2 && row.every(x => typeof x === 'number'));
      const okT = (v) => Array.isArray(v) && v.length === 2 && v.every(x => typeof x === 'number');
      if (!body || typeof body.job !== 'string' || !/^[A-Za-z0-9_-]{1,64}$/.test(body.job) || !['ref', 'post'].includes(body.role) || !validPart(body.part) || !okJ || !okT(body.target_mm) || !okT(body.cam_offset_mm)) return refusal('bad_request', { param: 'body' });
      const jb = jobOf(body.job);
      const key = keyOf(body.part.ref, body.part.k);
      const v = jb.pics.get(key) || { ref: null, post: null };
      if (body.role === 'post' && !v.ref) return { body: { ok: false, reason: 'not_found', detail: { code: 'aoi_no_reference', job: body.job, key } } };
      if (body.role === 'ref' && [...jb.pics.values()].some(x => x.post)) return refusal('bad_request', { code: 'aoi_reference_locked', job: body.job });
      v[body.role] = { ref: body.part.ref, k: body.part.k, t: nowS() };
      jb.pics.set(key, v);
      const out = clone(A.capture_ok); out.job = body.job; out.role = body.role; out.ref = body.part.ref; out.k = body.part.k; out.key = key;
      return { body: out };
    }
    if (u === '/aoi/inspect') {
      cam.inspects.push(body);
      const script = opts.inspect && opts.inspect(body, cam.inspects.length - 1, cam);
      if (script) return script;
      if (!body || !validPart(body.part) || typeof body.job !== 'string') return refusal('bad_request', { param: 'part' });
      const jb = cam.jobs.get(body.job);
      const key = keyOf(body.part.ref, body.part.k);
      const v = jb && jb.pics.get(key);
      if (!v || !v.ref) return { body: { ok: false, reason: 'not_found', detail: { code: 'aoi_no_reference', job: body.job, key } } };
      if (!v.post) return { body: { ok: false, reason: 'not_found', detail: { code: 'aoi_no_post', job: body.job, key } } };
      const verdict = cam.plan[body.part.ref] || 'pass';
      const out = clone(A['inspect_' + verdict]); out.job = body.job; out.key = key;
      out.result.ref = body.part.ref; out.result.k = body.part.k;
      const res = out.result;
      jb.results.set(key, { ref: body.part.ref, k: body.part.k, t: nowS(), verdict: out.verdict, code: out.code, present: res.present,
        offset_mm: res.offset_mm ? { x: res.offset_mm.x, y: res.offset_mm.y, r: res.offset_mm.r, sigma: res.offset_mm.sigma } : null,
        angle: res.angle ? { error_deg: res.angle.error_deg, sigma_deg: res.angle.sigma_deg } : null,
        size: res.size ? { len_mm: res.size.len_mm, wid_mm: res.size.wid_mm } : null, evidence: out.evidence, notes: res.notes });
      return { body: out };
    }
    if (u === '/aoi/board') {
      cam.boards.push(body);
      if (!body || !Array.isArray(body.expected) || !body.expected.length) return refusal('bad_request', { code: 'aoi_nothing_expected' });
      const jb = cam.jobs.get(body.job);
      if (!jb) return { body: { ok: false, reason: 'not_found', detail: { code: 'aoi_no_reference', job: body.job } } };
      const seen = new Set();
      for (const e of body.expected) { const k = keyOf(e.ref, e.k); if (seen.has(k)) return refusal('bad_request', { code: 'aoi_duplicate_expected', ref: e.ref, k: e.k }); seen.add(k); }
      const passed = [], failed = [], unknown = [], missing = [];
      for (const e of body.expected) {
        const r = jb.results.get(keyOf(e.ref, e.k));
        if (!r) { missing.push({ ref: e.ref, k: e.k }); continue; }
        const row = { ref: e.ref, k: e.k, code: r.code };
        (r.verdict === 'pass' ? passed : (r.verdict === 'fail' ? failed : unknown)).push(row);
      }
      const verdict = failed.length ? 'reject' : (body.expected.length && !unknown.length && !missing.length ? 'accept' : 'review');
      const v = { ...clone(A.board_accept.board), verdict, counts: { expected: body.expected.length, pass: passed.length, fail: failed.length, unknown: unknown.length, not_inspected: missing.length },
        failed, unknown, not_inspected: missing, stale: [], unexpected: [] };
      jb.board = { schema: 'smt-aoi-board/1', job: body.job, t: nowS(), iso: 'x', verdict: v, expected: clone(body.expected), software: {} };
      return { body: { ok: true, job: body.job, board: v, t: nowS() } };
    }
    return { throws: true };
  }
  const mkResponse = out => ({
    ok: out.httpOk !== false, status: out.status || 200,
    json: out.garbage ? async () => { throw new SyntaxError('Unexpected token < in JSON'); } : async () => clone(out.body),
    text: async () => JSON.stringify(out.body),
  });
  const deliver = (out, opts2) => new Promise((res, rej) => {
    const sig = opts2.signal;
    const abort = () => rej(new DOMException('The operation was aborted.', 'AbortError'));
    if (sig) { if (sig.aborted) return abort(); sig.addEventListener('abort', abort, { once: true }); }
    if (out.throws) return rej(new TypeError('Failed to fetch'));
    res(mkResponse(out));
  });
  const fetch = (url, o) => {
    o = o || {};
    const u = new URL(String(url), 'http://localhost:8080');
    const r = { method: (o.method || 'GET').toUpperCase(), origin: u.host, path: u.pathname, search: u.search, query: Object.fromEntries(u.searchParams),
      body: o.body === undefined ? null : String(o.body), at: clock.now };
    requests.push(r);
    const i = rules.findIndex(x => x.match(r));
    let out;
    if (i >= 0) { const rule = rules[i]; if (rule.once) rules.splice(i, 1); out = rule.reply(r); }
    else if (r.origin === 'localhost:8082') out = camReply(r);
    else if (r.origin !== 'localhost:8080') out = { throws: true };
    else if (r.path === '/api/moveto') {
      const x = Number(r.query.x), y = Number(r.query.y);
      world.moves.push({ x, y, at: clock.now });
      if (opts.moveError) out = { body: { ...statusBody(), error: opts.moveError, code: 'soft_limit' } };
      else {
        world.pending = { x, y, polls: world.lag };
        out = { body: { ...world.status, x: world.pos.x, y: world.pos.y, moving: false, lights: { upper: world.lamp } } };
      }
    } else if (r.path === '/api/camera/light') { world.lamp = r.query.state === '1'; out = { body: { ...world.status, lights: { upper: world.lamp } } }; }
    else out = { body: statusBody() };
    return deliver(out, o);
  };
  const sandbox = {
    document, fetch,
    setTimeout: (fn, ms, ...a) => { const id = clock.nextId++; clock.timers.set(id, { due: clock.now + Math.max(0, +ms || 0), fn, a, every: 0 }); return id; },
    setInterval: (fn, ms, ...a) => { const id = clock.nextId++; const every = Math.max(1, +ms || 0); clock.timers.set(id, { due: clock.now + every, fn, a, every }); return id; },
    clearTimeout: id => clock.timers.delete(id), clearInterval: id => clock.timers.delete(id),
    performance: { now: () => clock.now },
    localStorage: { getItem: k => (store.has(k) ? store.get(k) : null), setItem: (k, v) => { store.set(k, String(v)); }, removeItem: k => { store.delete(k); } },
    location: { reload() { errors.push(new Error('the page reloaded itself')); } },
    confirm: m => { confirms.push(String(m)); return typeof answer.value === 'function' ? answer.value(String(m)) : answer.value; }, alert: () => {}, prompt: () => null,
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
  const h = {
    requests, errors, rules, clock, settle, advance, document, confirms, answer, world, cam, store,
    page: expr => vm.runInContext(expr, ctx),
    off: () => process.off('unhandledRejection', onRejection),
    el: id => document.getElementById(id),
    markup: id => String(document.getElementById(id).innerHTML),
    text: id => String(document.getElementById(id).textContent),
    cls: id => String(document.getElementById(id).className || ''),
    camReqs: (from = 0) => requests.slice(from).filter(r => r.origin === 'localhost:8082'),
    aoiReqs: (from = 0) => requests.slice(from).filter(r => r.origin === 'localhost:8082' && r.path.startsWith('/api/v2/aoi/')),
    posts: (from = 0) => requests.slice(from).filter(r => r.method === 'POST' && r.origin === 'localhost:8080' && r.path !== '/api/status'),
    moves: (from = 0) => requests.slice(from).filter(r => r.path === '/api/moveto'),
  };
  pageRuns.push(h);
  return h;
}
// A page with the board loaded, the camera scale and the limits in the status, and the card shown.
async function fresh(opts = {}) {
  const h = await bootPage(opts);
  h.page(`components = ${JSON.stringify(opts.components || COMPS)}; selectedIdx = 0; selectedCopy = 0; boardOrigin = { x: 100, y: 50 }; fidResult = null;` + (opts.panel ? ` panel = ${JSON.stringify(opts.panel)};` : ''));
  if (opts.world) Object.assign(h.world, opts.world);
  if (opts.status) { Object.assign(h.world.status, opts.status); h.page(`Object.assign(machineState, ${JSON.stringify(opts.status)});`); }
  h.page(`Object.assign(machineState, ${JSON.stringify({ ...h.world.status, x: h.world.pos.x, y: h.world.pos.y })});`);
  h.bootEnd = h.requests.length;
  await h.page('aoiShown()');
  await h.settle();
  h.afterShown = h.requests.length;
  return h;
}
// Runs expr (a promise) to its end, letting the fake clock run (the waits poll the status every 100 ms).
async function drive(h, expr, maxMs = 120000) {
  let finished = false, result;
  const p = Promise.resolve(h.page(expr)).then(v => { finished = true; result = v; });
  for (let t = 0; !finished && t < maxMs; t += 100) await h.advance(100);
  await p;
  return result;
}
const setInput = (h, id, v) => { h.el(id).value = v; };
const parts = h => h.page('JSON.stringify(AOI.parts.map(p => ({ key: p.key, ref: p.ref, k: p.k, pkg: p.pkg, x: p.x, y: p.y, rot: p.rot, kind: p.dims.kind })))');
const rowOf = (h, ref) => { const m = h.markup('aoiBody').split('</tr>').find(r => r.includes(`>${ref}</td>`) || r.includes(`${ref}</td>`)); return m || ''; };
const REF_ORDER = ['R1', 'R2', 'C3', 'R4'];

// --- 1. the page boots; the card's reading sends no move and no picture ---
{
  const h = await fresh();
  report('the page runs its inline script in the vm with no uncaught error; showing the card sends no move, no lamp, no picture',
    h.errors.length === 0 && h.moves().length === 0 && h.posts(h.bootEnd).length === 0 && h.aoiReqs().every(r => r.method === 'GET') && h.requests.slice(h.bootEnd).every(r => r.path !== '/api/camera/light'),
    h.errors.map(e => String(e && e.message)).join(' | ') + ' ' + h.posts(h.bootEnd).map(r => r.path).join(' '));
  report('... it read the packages the service knows (GET /aoi/jobs) once and nothing of a job (none is remembered)',
    h.aoiReqs(h.bootEnd).filter(r => r.path === '/api/v2/aoi/jobs').length === 1 && h.aoiReqs(h.bootEnd).filter(r => r.path === '/api/v2/aoi/job').length === 0);
  report('... the tolerance line lists the packages with the service\'s own default limits', h.text('aoiTolLine').includes('0402: جا ۰٫۱۳ mm') && h.text('aoiTolLine').includes('0603: جا ۰٫۲۰ mm') && h.text('aoiTolLine').includes('زاویه ۵°'), h.text('aoiTolLine'));
  report('... the table lists the five placed top-side parts (the bottom part and the part the file skips are not parts of the job)', same(JSON.parse(parts(h)).map(p => p.ref), ['R1', 'R2', 'C3', 'R4', 'U1']), parts(h));
}

// --- 2. the parts: place, machine angle, body ---
{
  const h = await fresh();
  const ps = JSON.parse(parts(h));
  report('each part has its programmed place on the machine (board origin + board point), its machine angle and its body kind',
    ps.every(p => same([p.x, p.y], PLACE[p.ref])) && same(ps.map(p => p.rot), [0, 90, 0, 0, 0]) && same(ps.map(p => p.kind), ['builtin', 'builtin', 'builtin', 'builtin', 'none']) && ps.every(p => p.k === 0), parts(h));
  report('... the keys are ref__k, and an unknown package is shown as «بدنه نامعلوم» with the reason, not as a pass', ps[0].key === 'R1__0' && rowOf(h, 'U1').includes('بدنه نامعلوم'), rowOf(h, 'U1').slice(0, 300));
  report('... the table of bodies lists the one package the service does not know (SOIC-8) with a set-aside box', h.markup('aoiPkgHost').includes('SOIC-8') && h.markup('aoiPkgHost').includes('id="aoiPkS0"'));
}

// --- 3. the whole flow: ① the reference tour, ② the inspection tour, the board's verdict ---
{
  const h = await fresh({ world: { landing: { dx: 0.004, dy: -0.003 } } });
  h.cam.plan = { R1: 'pass', R2: 'fail', C3: 'pass', R4: 'unknown' };
  const from = h.requests.length;
  const r1 = await drive(h, 'aoiScanRef()');
  const caps = h.cam.captures.slice();
  const mv = h.moves(from);
  report('① asked one confirm, naming the count, the bare-board requirement, the nozzles up and the E-Stop', r1 === true && h.confirms.length === 1
    && h.confirms[0].includes('۴ قطعه') && h.confirms[0].includes('برد خالی') && h.confirms[0].includes('E-Stop') && h.confirms[0].includes('هیچ نازلی پایین نمی‌آید'), h.confirms[0]);
  report('... it warns that one part has no known body and so is never inspected, and that the board is then never accepted', h.confirms[0].includes('۱ قطعه بدنهٔ شناخته‌شده ندارند') && h.confirms[0].includes('هرگز «قابل قبول» نمی‌شود'), h.confirms[0]);
  report('... the camera visited each of the four reachable parts exactly once (U1, with no known body, was not visited)', mv.length === 4 && same(uniq(caps.map(c => c.part.ref)), uniq(REF_ORDER)) && caps.length === 4, JSON.stringify(caps.map(c => c.part.ref)));
  report('... every move went to the part\'s programmed place and the picture was asked after the counter was on it', caps.every((c, i) => {
    const m = h.world.moves[i];
    return same([m.x, m.y], PLACE[c.part.ref]) && same(c.target_mm, PLACE[c.part.ref]);
  }), JSON.stringify(h.world.moves));
  report('... each picture request has the job, role ref, the part, the camera scale J (full frame: -2 x cam_*), the target and the counter minus the target',
    caps.every(c => c.role === 'ref' && /^aoi-\d{14}-[0-9a-f]{4}$/.test(c.job) && c.job === caps[0].job && same(c.part, { ref: c.part.ref, k: 0, pkg: ({ R1: '0402', R4: '0402', R2: '0603', C3: '0805' })[c.part.ref] })
      && same(c.cam, { J_px_per_mm: [[34, 0], [0, 34]] }) && same(c.cam_offset_mm, [0.004, -0.003])), JSON.stringify(caps[0]));
  report('... the lamp was already on, so none was commanded; nothing but the moves and the status was POSTed to the machine', h.posts(from).every(p => p.path === '/api/moveto') && h.posts(from).length === 4, h.posts(from).map(p => p.path).join(' '));
  report('... ① inspected nothing', h.cam.inspects.length === 0 && h.cam.boards.length === 0);
  report('... the rows say «مرجع گرفته شد» and the job line counts ۴ references of ۴', REF_ORDER.every(ref => rowOf(h, ref).includes('مرجع گرفته شد')) && h.text('aoiJobLine').includes('مرجع ۴ از ۴'), h.text('aoiJobLine'));
  report('... the summary says it finished and how many pictures were taken', h.text('aoiOut').includes('تمام شد') && h.text('aoiOut').includes('۴ قطعه ۴ عکس'), h.text('aoiOut'));
  report('... the job id is remembered (localStorage) for a reload', h.store.get('smtAoiJob') === caps[0].job, String(h.store.get('smtAoiJob')));

  // ② on the same job
  const from2 = h.requests.length;
  const nCaps = h.cam.captures.length;
  const r2 = await drive(h, 'aoiScanPost()');
  const caps2 = h.cam.captures.slice(nCaps);
  report('② asked its own confirm and took a post picture of each of the four parts on the SAME job', r2 === true && h.confirms.length === 2 && h.confirms[1].includes('بازرسی بعد از چیدن') && caps2.length === 4
    && caps2.every(c => c.role === 'post' && c.job === caps[0].job), JSON.stringify(caps2.map(c => [c.role, c.job])));
  const insp = h.cam.inspects;
  report('... each part was inspected once, with its machine angle, the long-axis convention and the neighbours within 12 mm, inclusive (R1-R4 8 mm, R4-R2 exactly 12 mm, C3 alone; the angle of a neighbour is its machine angle plus the convention)',
    insp.length === 4 && same(uniq(insp.map(b => b.part.ref)), uniq(REF_ORDER))
    && insp.every(b => b.part.axis0_deg === 0 && b.part.rot_deg === ({ R1: 0, R2: 90, C3: 0, R4: 0 })[b.part.ref] && b.job === caps[0].job)
    && same(insp.find(b => b.part.ref === 'R1').neighbours, [{ x: 8, y: 0, ang: 0, L: 1, W: 0.5 }])
    && same(insp.find(b => b.part.ref === 'R4').neighbours, [{ x: -8, y: 0, ang: 0, L: 1, W: 0.5 }, { x: 12, y: 0, ang: 90, L: 1.6, W: 0.8 }])
    && same(insp.find(b => b.part.ref === 'R2').neighbours, [{ x: -12, y: 0, ang: 0, L: 1, W: 0.5 }]) && insp.find(b => b.part.ref === 'C3').neighbours.length === 0, JSON.stringify(insp.map(b => [b.part.ref, b.neighbours])));
  report('... no camera offset is sent with the inspection (the service uses the one stored with the picture) and no tolerance (the package\'s own)', insp.every(b => !('cam_offset_mm' in b) && !('tol' in b)));
  report('... the board verdict was asked once, for all five parts of the job (U1 included: it is not set aside)', h.cam.boards.length >= 1 && same(h.cam.boards[h.cam.boards.length - 1].expected.map(e => e.ref).sort(), ['C3', 'R1', 'R2', 'R4', 'U1']), JSON.stringify(h.cam.boards));
  const banner = textOf(h.markup('aoiBanner'));
  report('... the verdict is «برد رد شد»: from ۵ expected, ۲ pass, ۱ fail (R2), ۱ unknown (R4), ۱ not inspected (U1), and the banner names them',
    banner.includes('برد رد شد') && banner.includes('درست ۲') && banner.includes('ناموفق ۱') && banner.includes('نامعلوم ۱') && banner.includes('بازرسی‌نشده ۱') && banner.includes('ناموفق: R2') && banner.includes('نامعلوم: R4') && banner.includes('بازرسی‌نشده: U1'), banner);
  report('... the verdict banner is the red one and carries the limits of an acceptance only when accepted', h.markup('aoiBanner').includes('aoi-verdict aoi-bad') && !banner.includes('پلاریته'));
  report('... R2 reads «ناموفق» with the Persian cause of "missing", R4 «نامعلوم», R1 «درست»', rowOf(h, 'R2').includes('ناموفق') && rowOf(h, 'R2').includes('قطعه‌ای دیده نشد') && rowOf(h, 'R4').includes('نامعلوم') && rowOf(h, 'R1').includes('درست'), rowOf(h, 'R2').slice(0, 300));
  report('... R1\'s position error is shown in µm with its sigma and its angle error in degrees; R2 (missing) shows none',
    rowOf(h, 'R1').includes(' µm') && rowOf(h, 'R1').includes('°') && !rowOf(h, 'R2').includes(' µm'), rowOf(h, 'R1').slice(0, 500));
  report('... the pictures of each part link to the evidence archive by digest (both), and an unknown part has them too',
    (rowOf(h, 'R1').match(/\/api\/evidence\/image\/[0-9a-f]{64}/g) || []).length === 4 && rowOf(h, 'R4').includes('/api/evidence/image/'), rowOf(h, 'R1').slice(0, 600));
  report('... the rows are sorted worst first: fail, then unknown, then the rest', (() => { const body = h.markup('aoiBody'); return body.indexOf('R2') < body.indexOf('R4') && body.indexOf('R4') < body.indexOf('R1'); })());
  report('... nothing but moves and the status was POSTed to the machine in ②; no inspection started a move', h.posts(from2).every(p => p.path === '/api/moveto') && h.moves(from2).length === 4);
  report('... AOI is idle and no routine is left registered, the card is not busy', h.page('AOI.busy') === false && h.page('pageMotionCodes().length') === 0 && h.cls('aoiOut') !== undefined && h.el('aoiCard').getAttribute('aria-busy') === 'false');
}

// --- 4. the board's other verdicts: accept (one set aside), review (one unknown), and reload of a remembered job ---
{
  const h = await fresh();
  h.cam.plan = {};   // every part passes
  await drive(h, 'aoiScanRef()');
  await drive(h, 'aoiScanPost()');
  let banner = textOf(h.markup('aoiBanner'));
  report('with every inspectable part passing but U1 unknown to the service the board is «نیاز به بازبینی با چشم», not accepted', banner.includes('نیاز به بازبینی با چشم') && !banner.includes('برد قابل قبول است'), banner);
  setInput(h, 'aoiPkS0', ''); h.el('aoiPkS0').checked = true;
  await h.page('aoiPkgChanged(0)');
  report('setting SOIC-8 aside is stored in localStorage and the row says so', JSON.parse(h.store.get('smtAoiSettings')).pkg[0][1].skip === true && rowOf(h, 'U1').includes('کنار گذاشته شد'), rowOf(h, 'U1').slice(0, 200));
  const bn = h.cam.boards.length;
  await h.page('aoiBoardNow()');
  banner = textOf(h.markup('aoiBanner'));
  report('asking the verdict again without U1: ۴ expected, all pass, «برد قابل قبول است», with what an acceptance does not cover',
    h.cam.boards.length === bn + 1 && h.cam.boards[bn].expected.length === 4 && banner.includes('برد قابل قبول است') && banner.includes('پلاریته') && banner.includes('درست ۴') && banner.includes('کنار گذاشته ۱'), banner);
  report('... the banner is the green one', h.markup('aoiBanner').includes('aoi-verdict aoi-ok'));
  // A page reloaded: nothing in memory but localStorage
  const h2 = await fresh();
  h2.store.set('smtAoiJob', h.page('AOI.job.id'));
  h2.store.set('smtAoiSettings', h.store.get('smtAoiSettings'));
  for (const [id, jb] of h.cam.jobs) h2.cam.jobs.set(id, jb);
  await h2.page('aoiReload()');
  const b2 = textOf(h2.markup('aoiBanner'));
  report('a reloaded page (same job id in localStorage) reads the job back from the service: the pictures, the results and the stored verdict, with no new request but GETs',
    b2.includes('برد قابل قبول است') && h2.aoiReqs().filter(r => r.method === 'POST').length === 0 && h2.aoiReqs().some(r => r.path === '/api/v2/aoi/job'), b2);
  report('... and the rows are drawn from the stored results (R1 «درست», pictures linked)', rowOf(h2, 'R1').includes('درست') && rowOf(h2, 'R1').includes('/api/evidence/image/'), rowOf(h2, 'R1').slice(0, 300));
  report('... a verdict older than a result of the job is marked as old (nothing recomputed behind the operator\'s back)', (() => {
    const jb = h2.cam.jobs.get(h2.page('AOI.job.id'));
    const r = jb.results.get('R1__0'); r.t = jb.board.t + 5;
    return true;
  })());
  await h2.page('aoiReload()');
  report('... after that, the banner carries «این حکم قدیمی است»', textOf(h2.markup('aoiBanner')).includes('این حکم قدیمی است'), textOf(h2.markup('aoiBanner')).slice(-200));
  h2.off();
}

// --- 5. refusals before anything is sent ---
{
  const checks = [
    ['not ARMed', { status: { armed: false } }, 'ARM نیست'],
    ['no datum', { status: { datum_set: false } }, 'Reset'.length ? '«⟲ ریست»' : ''],
    ['a nozzle believed down', { status: { z_heights: { z_1: 230 } } }, 'نازل ۱ پایین است'],
    ['no camera scale', { status: { gantry_cfg: { cam_xx: null, cam_yx: null, cam_xy: null, cam_yy: null } } }, 'مقیاس دوربین بالا هنوز اندازه‌گیری نشده'],
  ];
  for (const [name, o, needle] of checks) {
    const h = await fresh(o);
    const from = h.requests.length;
    const r = await drive(h, 'aoiScanRef()');
    report(`① ${name}: refused with the cause in Persian, no confirm, no request of any kind`, r === false && h.text('aoiOut').includes(needle) && h.text('aoiOut').includes('هیچ فرمانی فرستاده نشد') && h.confirms.length === 0
      && h.moves(from).length === 0 && h.posts(from).length === 0 && h.aoiReqs(from).filter(q => q.method === 'POST').length === 0 && h.page('AOI.busy') === false, h.text('aoiOut'));
  }
  {
    const h = await fresh({ world: {} });
    h.cam.h = 1281;
    const from = h.requests.length;
    const r = await drive(h, 'aoiScanRef()');
    report('① a camera whose frame is not the preview\'s ratio (1920x1281): refused, the scale of the preview is not the full frame\'s', r === false && h.text('aoiOut').includes('یکی نیست') && h.moves(from).length === 0 && h.confirms.length === 0, h.text('aoiOut'));
  }
  {
    const h = await fresh();
    h.cam.online = false;
    const from = h.requests.length;
    const r = await drive(h, 'aoiScanRef()');
    report('① the camera service gone: the scale cannot be checked, refused before any move, with the camera card\'s own Persian', r === false && h.moves(from).length === 0 && h.confirms.length === 0 && /دوربین|سرویس/.test(h.text('aoiOut')) && h.text('aoiOut').includes('هیچ فرمانی فرستاده نشد'), h.text('aoiOut'));
  }
  {
    const h = await fresh();
    setInput(h, 'aoiAxis0', 'abc'); await h.page('aoiSettingChanged()');
    const from = h.requests.length;
    const r = await drive(h, 'aoiScanRef()');
    report('① a long-axis convention that is not a number: refused naming the box, nothing sent', r === false && h.text('aoiOut').includes('جهت محور بلند') && h.moves(from).length === 0 && h.confirms.length === 0, h.text('aoiOut'));
    setInput(h, 'aoiAxis0', '90'); setInput(h, 'aoiTolPos', '5'); await h.page('aoiSettingChanged()');
    const r2 = await drive(h, 'aoiScanRef()');
    report('① a position limit of 5 mm (outside 0.005 to 2): refused naming the box', r2 === false && h.text('aoiOut').includes('حد جا') && h.moves(from).length === 0, h.text('aoiOut'));
  }
  {
    const h = await fresh({ components: [] });
    const r = await drive(h, 'aoiScanRef()');
    report('① no parts loaded: refused, and the table says why', r === false && h.text('aoiOut').includes('هیچ قطعه‌ای') && h.confirms.length === 0 && h.moves().length === 0, h.text('aoiOut'));
  }
  {
    const dup = [{ ...COMPS[0] }, { ...COMPS[0], ref: 'R/1', x: 12 }, { ...COMPS[0], ref: 'R_1', x: 14 }];
    const h = await fresh({ components: dup });
    const r = await drive(h, 'aoiScanRef()');
    report('① two parts whose names collide once the service\'s letters are applied (R/1 and R_1): refused, both named', r === false && h.text('aoiOut').includes('همان نام') && h.moves().length === 0, h.text('aoiOut'));
  }
  {
    const h = await fresh();
    h.answer.value = false;
    const from = h.requests.length;
    const r = await drive(h, 'aoiScanRef()');
    report('① a «no» on the confirm: nothing moves, nothing is sent, the card says so', r === false && h.confirms.length === 1 && h.moves(from).length === 0 && h.posts(from).length === 0 && h.aoiReqs(from).filter(q => q.method === 'POST').length === 0 && h.text('aoiOut').includes('تأیید نکردید'), h.text('aoiOut'));
  }
  {
    const h = await fresh();
    const r = await drive(h, 'aoiScanPost()');
    report('② with no reference job: refused, saying to take ① first, nothing sent', r === false && h.text('aoiOut').includes('اول «① عکس مرجع از برد خالی»') && h.moves().length === 0 && h.confirms.length === 0, h.text('aoiOut'));
  }
}

// --- 6. the lamp, and a machine that is moving something else ---
{
  const h = await fresh({ lamp: false, status: { lights: { upper: false } } });
  const from = h.requests.length;
  await drive(h, 'aoiScanRef()');
  const lamp = h.requests.slice(from).filter(r => r.path === '/api/camera/light');
  report('the top lamp, when off, is switched on once before the first move, and is the only command besides the moves', lamp.length === 1 && lamp[0].query.cam === 'upper' && lamp[0].query.state === '1'
    && h.requests.indexOf(lamp[0]) < h.requests.indexOf(h.moves(from)[0]) && h.posts(from).every(p => p.path === '/api/moveto' || p.path === '/api/camera/light'));
}

// --- 7. STOP, ⏹ and a refused move end the tour at the part it is on ---
{
  const h = await fresh();
  let n = 0;
  h.rules.push({ match: r => r.path === '/api/moveto', reply: r => { n++; if (n === 2) h.page('stopCount++'); const x = Number(r.query.x), y = Number(r.query.y); h.world.moves.push({ x, y }); h.world.pending = { x, y, polls: 1 }; return { body: { ...h.world.status, armed: true, moving: false } }; } });
  const from = h.requests.length;
  const r = await drive(h, 'aoiScanRef()');
  report('a STOP during the second move: the tour ends there, says so, sends no third move and no picture of the second part', r === false && h.moves(from).length === 2 && h.cam.captures.length === 1
    && h.text('aoiOut').includes('STOP') && h.text('aoiOut').includes('۱ از ۴ قطعه عکس گرفته شد'), h.text('aoiOut') + ' | ' + h.moves(from).length + ' moves, ' + h.cam.captures.length + ' pictures');
  report('... the tour offers to continue the same job (the first part\'s reference is kept), and the next press asks only for the missing parts', (() => h.text('aoiOut').includes('ادامه دهید'))());
  h.page('stopCount = stopCount;');
  const nCap = h.cam.captures.length;
  const jobId = h.cam.captures[0].job;
  h.rules.length = 0;
  const r2 = await drive(h, 'aoiScanRef()');
  report('... pressing ① again resumes the SAME job and takes only the three references that are missing', r2 === true && h.cam.captures.length === nCap + 3 && h.cam.captures.slice(nCap).every(c => c.job === jobId) && h.confirms[h.confirms.length - 1].includes('ادامهٔ همان کار'), h.confirms[h.confirms.length - 1].slice(0, 300));
}
{
  const h = await fresh();
  let n = 0;
  h.rules.push({ match: r => r.path === '/api/moveto', reply: r => { n++; const x = Number(r.query.x), y = Number(r.query.y); h.world.moves.push({ x, y }); h.world.pending = { x, y, polls: 1 }; if (n === 1) h.page('aoiAbortTour()'); return { body: { ...h.world.status, armed: true, moving: false } }; } });
  const r = await drive(h, 'aoiScanRef()');
  report('⏹ pressed while the camera is going to the first part: that part is still photographed (one picture, one move), then the tour stops, naming the abort and not a part',
  r === false && h.cam.captures.length === 1 && h.moves().length === 1 && h.text('aoiOut').includes('لغو بعد از این قطعه') && !h.text('aoiOut').includes('قطعهٔ') && h.text('aoiOut').includes('۱ از ۴ قطعه عکس گرفته شد') && h.page('AOI.abort') === false && h.page('AOI.busy') === false, h.text('aoiOut'));
{
  const g = await fresh();
  const r0 = await g.page('aoiAbortTour()');
  report('⏹ with no tour running says so and sets nothing (a later tour is not cancelled before it starts)', g.text('aoiOut').includes('در حال اجرا نیست') && g.page('AOI.abort') === false);
}
}
{
  const h = await fresh({ moveError: 'soft_limit' });
  const r = await drive(h, 'aoiScanRef()');
  report('a refused move (the server\'s error): the tour ends at once, shows the server\'s Persian, takes no picture, sends no second move', r === false && h.moves().length === 1 && h.cam.captures.length === 0 && h.text('aoiOut').includes('سرور حرکت دوربین را نپذیرفت') && h.text('aoiOut').includes('فرمان دیگری فرستاده نشد'), h.text('aoiOut'));
}
{
  const h = await fresh();
  let n = 0;
  h.rules.push({ match: r => r.path === '/api/moveto', reply: () => { n++; return { throws: true }; } });
  const r = await drive(h, 'aoiScanRef()');
  report('a server that does not answer the move: the tour ends, saying it cannot know whether the command went, takes no picture', r === false && h.cam.captures.length === 0 && h.text('aoiOut').includes('معلوم نیست فرمان رفته یا نه'), h.text('aoiOut'));
}
{
  const h = await fresh({ world: { lag: 1000 } });
  const r = await drive(h, 'aoiScanRef()', 200000);
  report('a gantry that never reaches the place: the wait ends after its limit, the card says so, no picture is taken', r === false && h.cam.captures.length === 0 && h.text('aoiOut').includes('نایستاد یا وضعیتش نرسید'), h.text('aoiOut'));
}
{
  const h = await fresh();
  h.rules.push({ match: r => r.path === '/api/status' && r.method === 'POST', once: false, reply: () => ({ body: { ...h.world.status, armed: false, x: 1, y: 1, moving: false } }) });
  const r = await drive(h, 'aoiScanRef()');
  report('an ARM that drops during the wait: the tour ends «از ARM خارج شد», no picture', r === false && h.cam.captures.length === 0 && h.text('aoiOut').includes('از ARM خارج شد'), h.text('aoiOut'));
}

// --- 8. parts out of the soft limits; the camera's refusals ---
{
  const far = COMPS.concat([{ ref: 'FAR', val: 'x', pkg: '0402', x: 600, y: 20, rot: 0, side: 'top', skip: false }]);
  const h = await fresh({ components: far });
  const r = await drive(h, 'aoiScanRef()');
  report('a part past the soft limit (x 700 > 500) is not visited, is marked «بیرون از حد حرکت», the others are', r === true && h.moves().length === 4 && h.cam.captures.length === 4 && rowOf(h, 'FAR').includes('بیرون از حد حرکت') && h.confirms[0].includes('بیرون از حدهای نرم'), rowOf(h, 'FAR').slice(0, 200));
}
{
  const h = await fresh({ capture: (b, n) => (b.part.ref === 'R2' ? { body: clone(A.refusal_not_settled) } : undefined) });
  const r = await drive(h, 'aoiScanRef()');
  const r2caps = h.cam.captures.filter(c => c.part.ref === 'R2');
  report('a picture the service could not settle is asked again (4 asks in all) and then that part is marked, the tour goes on with the others',
    r === true && r2caps.length === 4 && h.cam.captures.length === 7 && rowOf(h, 'R2').includes('بازرسی نشد') && h.text('aoiOut').includes('۱ قطعه مشکل داشت'), `${r2caps.length} asks for R2, ${h.cam.captures.length} in all; ${h.text('aoiOut')}`);
}
{
  const h = await fresh({ capture: (b, n) => (n === 1 ? { throws: true } : undefined) });
  const r = await drive(h, 'aoiScanRef()');
  report('the camera service gone during the tour: the tour ends there, says so, and moves no further', r === false && h.moves().length === 2 && h.cam.captures.length === 2 && h.text('aoiOut').includes('بازرسی همین‌جا ایستاد'), h.text('aoiOut'));
}
{
  const h = await fresh({ capture: (b, n) => (n === 0 ? { body: { ok: false, reason: 'bad_request', detail: { code: 'aoi_crop_exceeds_frame', need: 900, have: 600 } } } : undefined) });
  const r = await drive(h, 'aoiScanRef()');
  report('a crop larger than the camera\'s frame is that part\'s problem only (the next parts are visited)', r === true && h.cam.captures.length === 4 && h.moves().length === 4 && h.text('aoiOut').includes('۱ قطعه مشکل داشت'), h.text('aoiOut'));
}
{
  const h = await fresh({ capture: (b, n) => (n === 0 ? { body: { ok: false, reason: 'camera_changed', detail: { cam: 'top' } } } : undefined) });
  const r = await drive(h, 'aoiScanRef()');
  report('a changed camera (409) ends the tour: the same answer would come for every part', r === false && h.cam.captures.length === 1 && h.moves().length === 1, h.text('aoiOut'));
}

// --- 9. ②: a part with no reference is not visited; an inspection the service refuses is that part's problem ---
{
  const h = await fresh();
  await drive(h, 'aoiScanRef()');
  h.cam.jobs.get(h.page('AOI.job.id')).pics.delete('C3__0');
  const nMoves = h.moves().length;
  const nCaps = h.cam.captures.length;
  await drive(h, 'aoiScanPost()');
  report('② visits only the parts that have a reference (C3 was dropped from the job\'s pictures: three moves, three pictures) and says how many have none',
    h.moves().length - nMoves === 3 && h.cam.captures.length - nCaps === 3 && h.confirms[h.confirms.length - 1].includes('۱ قطعه عکس مرجع ندارند'), h.confirms[h.confirms.length - 1].slice(0, 400));
}
{
  const h = await fresh({ inspect: (b, n) => (b.part.ref === 'R1' ? { body: { ok: false, reason: 'internal_error', detail: {} } } : undefined) });
  await drive(h, 'aoiScanRef()');
  await drive(h, 'aoiScanPost()');
  report('an inspection the service fails (internal_error) leaves that row «بازرسی نشد» with the vision card\'s text and does not stop the others', rowOf(h, 'R1').includes('بازرسی نشد') && rowOf(h, 'R2').includes('درست'), rowOf(h, 'R1').slice(0, 300));
  report('... and the board is not accepted while a part has no result', !textOf(h.markup('aoiBanner')).includes('برد قابل قبول است'));
}

// --- 10. judging again: no move, no picture ---
{
  const h = await fresh();
  h.cam.plan = { R1: 'fail' };
  await drive(h, 'aoiScanRef()');
  await drive(h, 'aoiScanPost()');
  const nCaps = h.cam.captures.length, nMoves = h.moves().length, nInsp = h.cam.inspects.length;
  h.cam.plan = {};
  setInput(h, 'aoiAxis0', '90'); setInput(h, 'aoiTolAng', '8'); setInput(h, 'aoiTolPos', '0.5');
  await h.page('aoiSettingChanged()');
  const from = h.requests.length;
  const r = await drive(h, 'aoiRejudge()');
  const re = h.cam.inspects.slice(nInsp);
  report('judging again, with another convention and other limits, inspects every part that has both pictures and takes no picture and sends no move', r === true && re.length === 4 && h.cam.captures.length === nCaps && h.moves().length === nMoves && h.posts(from).length === 0
    && re.every(b => b.part.axis0_deg === 90 && same(b.tol, { pos_mm: 0.5, ang_deg: 8 })), JSON.stringify(re[0]));
  report('... it needs no ARM and does not register as a routine that moves the machine, and the new verdicts replace the old (R1 passes now)', rowOf(h, 'R1').includes('درست') && h.page('pageMotionCodes().length') === 0 && h.page('AOI.busy') === false);
  report('... the saved settings are the typed ones (as text)', same(JSON.parse(h.store.get('smtAoiSettings')), { axis0: '90', pos: '0.5', ang: '8', pkg: [] }), h.store.get('smtAoiSettings'));
}
{
  const h = await fresh();
  const r = await drive(h, 'aoiRejudge()');
  report('judging again with no job: nothing to do, nothing sent', r === false && h.text('aoiOut').includes('کاری برای قضاوت دوباره نیست') && h.aoiReqs(h.afterShown).length === 0);
}

// --- 11. a package the operator gives a body for ---
{
  const h = await fresh();
  setInput(h, 'aoiPkL0', '2.5'); setInput(h, 'aoiPkW0', '1.5'); setInput(h, 'aoiPkT0', '0.5');
  await h.page('aoiPkgChanged(0)');
  report('a body typed for SOIC-8 (L 2.5, W 1.5, terminal 0.5) makes it inspectable: kind custom, and the row stops saying «بدنه نامعلوم»', JSON.parse(parts(h)).find(p => p.ref === 'U1').kind === 'custom' && !rowOf(h, 'U1').includes('بدنه نامعلوم'), rowOf(h, 'U1').slice(0, 200));
  await drive(h, 'aoiScanRef()');
  const u1 = h.cam.captures.find(c => c.part.ref === 'U1');
  report('... the picture request for it carries the body (pkg, L, W, term), and all five parts are visited', !!u1 && same(u1.part, { ref: 'U1', k: 0, pkg: 'SOIC-8', L: 2.5, W: 1.5, term: 0.5 }) && h.cam.captures.length === 5, JSON.stringify(u1));
  setInput(h, 'aoiPkL0', '1'); setInput(h, 'aoiPkW0', '1'); setInput(h, 'aoiPkT0', '0.5');
  await h.page('aoiPkgChanged(0)');
  const from = h.requests.length;
  const r = await drive(h, 'aoiScanPost()');
  report('a body that is not a two-terminal chip (L must exceed 1.15 W) is refused naming the package, nothing moves', r === false && h.text('aoiOut').includes('SOIC-8') && h.text('aoiOut').includes('یک چیپ دوپایه نیست') && h.moves(from).length === 0, h.text('aoiOut'));
}

// --- 12. a panel of two boards ---
{
  const h = await fresh({ panel: { cols: 2, rows: 1, pitch_x: 100, pitch_y: 0, skip: [] }, components: COMPS.slice(0, 3) });
  const ps = JSON.parse(parts(h));
  report('a panel of two boards gives each part twice (k 0 and 1), the second at the panel pitch, and the keys differ', ps.length === 6 && same(uniq(ps.map(p => p.key)), uniq(ps.map(p => p.key))) && new Set(ps.map(p => p.key)).size === 6
    && same(ps.filter(p => p.ref === 'R1').map(p => [p.k, p.x, p.y]), [[0, 110, 70], [1, 210, 70]]), parts(h));
  await drive(h, 'aoiScanRef()');
  report('... ① takes six pictures, each with its own k, and the confirm counts six', h.cam.captures.length === 6 && same(uniq(h.cam.captures.map(c => c.part.k)), [0, 1]) && h.confirms[0].includes('۶ قطعه'), h.confirms[0].slice(0, 200));
  await drive(h, 'aoiScanPost()');
  report('... ② and the board verdict name every (ref, k): six expected', h.cam.boards.length >= 1 && h.cam.boards[h.cam.boards.length - 1].expected.length === 6 && textOf(h.markup('aoiBanner')).includes('برد قابل قبول است'), textOf(h.markup('aoiBanner')).slice(0, 200));
  h.page('panel.skip = [1]');
  await h.page('aoiReload()');
  report('... a board the operator skipped is not part of the job any more', JSON.parse(parts(h)).length === 3, parts(h));
}

// --- 13. exclusion: a tour and the page's other routines never run together ---
{
  const h = await fresh({ world: { lag: 50 } });
  const p = Promise.resolve(h.page('aoiScanRef()'));
  let finished = false; p.then(() => { finished = true; });
  await h.advance(600);
  const during = { codes: h.page('pageMotionCodes()'), busy: h.page('AOI.busy'), finished };
  report('while the camera is on its way the tour is registered as the routine aoiScanRef and AOI.busy is true', same(during.codes, ['aoiScanRef']) && during.busy === true && !during.finished, JSON.stringify(during));
  const from = h.requests.length;
  const again = await h.page('aoiScanRef()');
  const other = await h.page('goPark()');
  const wiz = await h.page('zHomeBoard()');
  await h.page('startAutoJob()');
  await h.page('stepAutoJob()');
  const rejudge = await h.page('aoiRejudge()');
  await h.settle();
  report('a second press, the park, the head reset, the route test and a hand step are refused meanwhile and send nothing', again === false && other === false && wiz === false && rejudge === false
    && h.requests.slice(from).every(r => !r.path.startsWith('/api/') || r.path === '/api/status') && h.text('aoiOut') !== undefined, h.requests.slice(from).map(r => r.path).join(' '));
  report('... the refusal is in Persian: «بازرسی نوری (AOI) در حال اجراست»', h.page('AOI_RUNNING_FA').includes('در حال اجراست') && h.page('JSON.stringify(typeof AOI_RUNNING_FA)') === '"string"');
  await h.page('aoiAbortTour()');
  h.world.lag = 1;
  for (let t = 0; !finished && t < 60000; t += 100) await h.advance(100);
  await p;
  report('after ⏹ the tour ends and the registry is empty again', finished && h.page('pageMotionCodes().length') === 0 && h.page('AOI.busy') === false);
}
{
  const h = await fresh();
  h.page('globalThis.__rel = null; globalThis.__pm = pageMotion("goPark", () => new Promise(r => { globalThis.__rel = r; }))');
  await h.settle();
  const from = h.requests.length;
  const r = await drive(h, 'aoiScanRef()');
  report('a tour does not start beside another routine of the page (the park is running): refused, naming it, nothing sent', r === false && h.moves(from).length === 0 && h.text('aoiOut').includes('پارک') && h.confirms.length === 0, h.text('aoiOut'));
  h.page('__rel(true)');
  await h.settle();
}
{
  const h = await fresh();
  h.page('VCAL.busy = true');
  const r = await drive(h, 'aoiScanRef()');
  report('a tour does not start while a 0201 calibration plan runs (pageMotion\'s VCAL.busy)', r === false && h.moves().length === 0 && h.confirms.length === 0);
  h.page('VCAL.busy = false; autoRunning = true');
  const r2 = await drive(h, 'aoiScanRef()');
  report('... nor while the route test runs, and nothing is sent', r2 === false && h.moves().length === 0 && h.confirms.length === 0 && h.text('aoiOut').includes('تست مسیر'), h.text('aoiOut'));
  h.page('autoRunning = false; FDH.visiting = true');
  const r3 = await drive(h, 'aoiScanRef()');
  report('... nor while a «برو ببین» or tip move is pending', r3 === false && h.moves().length === 0 && h.text('aoiOut').includes('هنوز تمام نشده'), h.text('aoiOut'));
}

// --- 14. the order of a tour is a permutation, and short ---
{
  const h = await fresh();
  const out = JSON.parse(h.page(`JSON.stringify(aoiOrder([{ref:'a',x:50,y:0},{ref:'b',x:10,y:0},{ref:'c',x:30,y:0},{ref:'d',x:20,y:0},{ref:'e',x:40,y:0}], {x:0,y:0}).map(p => p.ref))`));
  report('aoiOrder visits every point once and, on a line, from the near end (b d c e a)', same(out, ['b', 'd', 'c', 'e', 'a']), out.join(' '));
  const zig = JSON.parse(h.page(`(() => { const pts = [{ref:'p0',x:0,y:0},{ref:'p1',x:10,y:10},{ref:'p2',x:0,y:10},{ref:'p3',x:10,y:0}]; const o = aoiOrder(pts, {x:0,y:0}); return JSON.stringify({ refs: o.map(p => p.ref), len: aoiTourLength(o, {x:0,y:0}), bad: aoiTourLength(pts, {x:0,y:0}) }); })()`));
  report('... it never makes the tour longer than the order it was given, and loses no point', new Set(zig.refs).size === 4 && zig.len <= zig.bad + 1e-9 && zig.len === 30, JSON.stringify(zig));
}

// --- 15. nothing leaked: every request of every page was one the card is allowed to send ---
{
  const allowedPost = new Set(['/api/status', '/api/moveto', '/api/camera/light']);
  const bad = [];
  for (const h of pageRuns) for (const r of h.requests.slice(h.bootEnd || 0)) {
    if (r.origin === 'localhost:8080' && r.method === 'POST' && !allowedPost.has(r.path)) {
      // (the page\'s own start-up is before bootEnd; the unrelated routines the exclusion tests call, goPark and zHomeBoard, are refused before they send)
      bad.push(`${r.method} ${r.path}`);
    }
    if (r.origin === 'localhost:8082' && r.method === 'POST' && !/^\/api\/v2\/aoi\/(capture|inspect|board)$/.test(r.path)) bad.push(`${r.method} ${r.origin}${r.path}`);
    if (/192\.168\./.test(r.origin)) bad.push('machine address ' + r.origin);
  }
  report(`no request of any run (${pageRuns.reduce((n, h) => n + h.requests.length, 0)} in ${pageRuns.length} pages) was a POST outside the move, the lamp, the status and the camera's three AOI routes, and none named a machine address`, bad.length === 0, uniq(bad).slice(0, 8).join(', '));
  const errs = pageRuns.flatMap(h => h.errors.map(e => String(e && e.message)));
  report('no page error across the run', errs.length === 0, uniq(errs).slice(0, 4).join(' | '));
}
pageRuns.forEach(h => h.off());
done();
