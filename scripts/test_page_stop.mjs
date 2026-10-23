// Offline test that the page's STOP and Disarm never wait in the browser behind the page's own
// requests (webui/index.html: serverFetch, abortServerFetches, the 1 s status poll,
// waitUntilStopped, emergencyStop, toggleArm). Section 12 checks the second stop door on Port+1
// (stopDoorUrl, and the door's POST that emergencyStop sends beside /api/stop; production-cycle
// plan step 10). Moves nothing and opens no socket.
//
//   node scripts/test_page_stop.mjs [path/to/index.html]
//
// The page's inline script runs unchanged in a node vm, boot() included, against:
// - fake timers, so ten seconds of polling take no time;
// - a browser that opens at most six connections per host and port, as Chromium and Edge do,
//   and keeps every further request queued until one frees. It hands a freed connection on
//   after the page's current step, or, in one section, at once as each cancel lands;
// - a server that, while "busy" (as in /api/park, which waits up to twice 30 s for the axes),
//   takes each request it is sent and answers none of them, and that can send an answer's
//   headers and hold its body;
// - a camera service on localhost:8082 that answers with a mark only where a section says so.
// The question is whether the STOP request REACHES the server at the moment of the press.
// Whether the server then serves it before the route it is busy in is the server's part, not
// the page's, and not this test's.
//
// WARNING Neither the page's STOP nor this test is a safety function. A green run says the page's
// code does what its tests intend against a model of a browser; it says nothing about the
// machine. The standing residuals are unchanged: a single-channel E-stop that needs a person; no
// external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel
// limit (the soft limits live only in the PowerShell host); Y1/Y2 racking undetected; the vendor
// boards acknowledge nothing, so a Z height is a belief; no software stop is proven to reach the
// head board's Z lifts (106r's effect is unproven).
import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const here = dirname(fileURLToPath(import.meta.url));
const pagePath = resolve(process.argv[2] || join(here, '..', 'webui', 'index.html'));

if (typeof AbortController !== 'function' || typeof DOMException !== 'function') {
  console.log(`FAIL this test needs node 18 or newer (AbortController, DOMException); this is node ${process.version}`);
  process.exit(1);
}

let failures = 0;
function report(name, ok, detail) {
  if (ok) console.log(`PASS ${name}`);
  else { console.log(`FAIL ${name}` + (detail ? ` (${detail})` : '')); failures++; }
}

// ------------------------------------ the page's script ------------------------------------
const html = readFileSync(pagePath, 'utf8');
const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
if (scripts.length !== 1) {
  console.log(`FAIL the page has exactly one inline script (found ${scripts.length})`);
  process.exit(1);
}
const code = scripts[0][2];
const lineOffset = html.slice(0, scripts[0].index + scripts[0][0].indexOf('>') + 1).split('\n').length - 1;

const check = spawnSync(process.execPath, ['--check', '-'], { input: code, encoding: 'utf8' });
report('node --check on the whole inline script', check.status === 0, (check.stderr || '').trim().split('\n').slice(0, 5).join(' | '));
if (check.status !== 0) process.exit(1);

// ---------------------------------------- fake time ----------------------------------------
const clock = { now: 1_000_000, timers: new Map(), nextId: 1 };
function fakeSetTimeout(fn, ms, ...args) {
  const id = clock.nextId++;
  clock.timers.set(id, { due: clock.now + Math.max(0, +ms || 0), fn, args, every: 0 });
  return id;
}
function fakeSetInterval(fn, ms, ...args) {
  const id = clock.nextId++;
  const every = Math.max(1, +ms || 0);
  clock.timers.set(id, { due: clock.now + every, fn, args, every });
  return id;
}
function fakeClear(id) { clock.timers.delete(id); }
const pageErrors = [];
// The page's promises share this isolate's microtask queue, so a turn of the real event loop
// runs every continuation that is ready.
async function settle() { for (let i = 0; i < 4; i++) await new Promise(r => setImmediate(r)); }
async function advance(ms) {
  const end = clock.now + ms;
  for (;;) {
    let next = null;
    for (const [id, t] of clock.timers) if (t.due <= end && (!next || t.due < next.t.due)) next = { id, t };
    if (!next) break;
    clock.now = next.t.due;
    if (next.t.every) next.t.due += next.t.every; else clock.timers.delete(next.id);
    try { next.t.fn(...next.t.args); } catch (e) { pageErrors.push(e); }
    await settle();
  }
  clock.now = end;
  await settle();
}
process.on('unhandledRejection', e => { pageErrors.push(e); });

// ------------------------------ the browser and the server ------------------------------
// Every request the page makes, in order: { method, path, origin, state, madeAt, sentAt }.
// state: queued (waiting in the browser for a connection), sent (the server has it), headers
// (its answer's body is still arriving), answered, aborted (by the page), failed (nothing
// listens there).
const requests = [];
const events = [];   // 'abort GET /api/status', 'send POST /api/stop', ... in the order they happened
const MAX_PER_ORIGIN = 6;
const pools = new Map();
const browser = { syncHandoff: false };   // true: a freed connection goes to the next request at once
const server = {
  busy: false,       // takes every request and answers none, as while it waits in /api/park
  held: [],
  bodyHeld: new Set(),   // paths whose answer sends its headers and holds its body
  state: { armed: true, gantry_enabled: true, moving: false, x: 10, y: 20, server_started: 'boot-1', last: '',
    // The second stop door (production-cycle plan step 10): where the server says it listens, and whether it does.
    stop_port: 8081, sentinel_ok: true },
};
// The origins of the second stop door that listen at the moment (Port+1). A request to a door that does not listen is
// refused, as a connection to a closed port is; a request to a door that listens is answered 202, at once.
const doors = { up: new Set(['localhost:8081']) };
const camera = { answer: null, hang: false };   // what localhost:8082 answers with (null: nothing
                                               // listens there); hang: it takes and never answers
const label = r => `${r.method} ${r.path}`;
function poolOf(origin) {
  if (!pools.has(origin)) pools.set(origin, { active: new Set(), queue: [] });
  return pools.get(origin);
}
// A freed connection is handed on asynchronously, as the browser's network process does, so a
// run of aborts made in one go completes before any queued request is given a connection.
function schedulePump(pool) { queueMicrotask(() => pump(pool)); }
function pump(pool) {
  while (pool.active.size < MAX_PER_ORIGIN && pool.queue.length) {
    const r = pool.queue.shift();
    pool.active.add(r);
    r.state = 'sent';
    r.sentAt = clock.now;
    events.push('send ' + label(r));
    if (r.origin === 'localhost:8082' && camera.hang) continue;   // taken, never answered
    if (r.origin === 'localhost:8082' && camera.answer) {
      const body = Object.assign({}, camera.answer);
      finish(r, 'answered');
      r.resolve({ ok: true, status: 200, json: async () => body });
      continue;
    }
    if (r.origin === 'localhost:8081' || r.origin === 'localhost:8086') {
      // The second stop door: its own connection pool, so a STOP sent there never waits behind the main port's six.
      if (doors.up.has(r.origin)) { finish(r, 'answered'); r.resolve({ ok: true, status: 202, type: 'opaque' }); }
      else { finish(r, 'failed'); r.reject(new TypeError('Failed to fetch')); }
      continue;
    }
    if (r.origin !== 'localhost:8080') { finish(r, 'failed'); r.reject(new TypeError('Failed to fetch')); continue; }
    if (server.busy) server.held.push(r);
    else answer(r);
  }
}
function finish(r, state) {
  r.state = state;
  const pool = poolOf(r.origin);
  if (pool.active.delete(r)) { if (browser.syncHandoff) pump(pool); else schedulePump(pool); }
}
function answer(r) {
  if (r.state !== 'sent') return;   // the page aborted it: the answer goes nowhere
  if (r.path === '/api/stop') Object.assign(server.state, { armed: false, gantry_enabled: false, last: 'SOFTWARE STOP: test' });
  if (r.path === '/api/arm?on=0') Object.assign(server.state, { armed: false, gantry_enabled: false, last: 'SAFE STATE: Operator disarmed' });
  if (r.path === '/api/arm?on=1') Object.assign(server.state, { armed: true, gantry_enabled: true, last: '' });
  const body = JSON.parse(JSON.stringify(server.state));
  if (server.bodyHeld.has(r.path)) {
    // The headers are in and the body is still arriving: the connection stays taken, and an
    // abort now errors the body, as the Fetch standard has it.
    r.state = 'headers';
    r.resolve({ ok: true, status: 200, json: () => new Promise((res, rej) => { r.bodyReject = rej; }) });
    return;
  }
  finish(r, 'answered');
  r.resolve({ ok: true, status: 200, json: async () => body, text: async () => JSON.stringify(body) });
}
// The server leaves the busy route and answers what it holds, in the order it was sent.
function release() {
  server.busy = false;
  const held = server.held.splice(0);
  for (const r of held) answer(r);
}
function abortError() { return new DOMException('The operation was aborted.', 'AbortError'); }
function fakeFetch(url, opts) {
  url = String(url);
  opts = opts || {};
  const m = /^https?:\/\/([^/]+)(.*)$/.exec(url);
  const r = { method: (opts.method || 'GET').toUpperCase(), path: m ? m[2] : url, origin: m ? m[1] : 'localhost:8080', state: 'queued', madeAt: clock.now, sentAt: null,
    mode: opts.mode || 'cors', keepalive: opts.keepalive === true };
  requests.push(r);
  return new Promise((resolvePromise, rejectPromise) => {
    r.resolve = resolvePromise;
    r.reject = rejectPromise;
    const signal = opts.signal;
    if (signal && signal.aborted) { r.state = 'aborted'; rejectPromise(abortError()); return; }
    if (signal) signal.addEventListener('abort', () => {
      if (r.state === 'queued') {
        const pool = poolOf(r.origin);
        pool.queue.splice(pool.queue.indexOf(r), 1);
        r.state = 'aborted';
      } else if (r.state === 'sent') {
        server.held = server.held.filter(h => h !== r);
        finish(r, 'aborted');
      } else if (r.state === 'headers') {
        finish(r, 'aborted');
        events.push('abort ' + label(r));
        r.bodyReject(abortError());
        return;
      } else return;
      events.push('abort ' + label(r));
      rejectPromise(abortError());
    }, { once: true });
    const pool = poolOf(r.origin);
    pool.queue.push(r);
    schedulePump(pool);
  });
}

// --------------------------------------- the DOM ---------------------------------------
// Enough of a DOM for the page to boot: every element accepts any property and any call, keeps
// what is written to it, and reads as empty. None of it is under test.
function element(name, preset) {
  const store = new Map(Object.entries(preset || {}));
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
}
const byId = new Map();
const document = element('document', {
  hidden: false,
  visibilityState: 'visible',
  getElementById: id => { if (!byId.has(id)) byId.set(id, element(`#${id}`)); return byId.get(id); },
});
const storage = new Map();
const consoleLines = [];
const sandbox = {
  document,
  fetch: fakeFetch,
  setTimeout: fakeSetTimeout, setInterval: fakeSetInterval, clearTimeout: fakeClear, clearInterval: fakeClear,
  performance: { now: () => clock.now },
  localStorage: {
    getItem: k => (storage.has(k) ? storage.get(k) : null),
    setItem: (k, v) => { storage.set(k, String(v)); },
    removeItem: k => { storage.delete(k); },
  },
  location: { reload() { pageErrors.push(new Error('the page reloaded itself')); } },
  confirm: () => true, alert: () => {}, prompt: () => null,
  addEventListener() {}, removeEventListener() {},
  console: { log: (...a) => consoleLines.push(a.join(' ')), info: () => {}, warn: (...a) => consoleLines.push(a.join(' ')), error: (...a) => consoleLines.push(a.join(' ')) },
  AbortController, AbortSignal, DOMException, URLSearchParams, queueMicrotask,
};
sandbox.window = sandbox;
const ctx = vm.createContext(sandbox);
sandbox.__now = () => clock.now;
vm.runInContext('Date.now = () => __now();', ctx);
const page = expr => vm.runInContext(expr, ctx);

// ------------------------------------------ boot ------------------------------------------
new vm.Script(code, { filename: pagePath, lineOffset }).runInContext(ctx);
await settle();
const pollTimer = [...clock.timers.values()].find(t => t.every === 1000);
report('boot() starts the 1 s status poll', !!pollTimer, pageErrors.map(e => (e && e.message) || String(e)).join(' | '));
if (!pollTimer) { console.log(`failures: ${failures}`); process.exit(1); }
report('the page booted armed, from the server\'s answer', page('machineState.armed') === true);

const inFlight = (pred) => requests.filter(r => (r.state === 'queued' || r.state === 'sent') && (!pred || pred(r)));
const pollReq = r => r.method === 'GET' && r.path === '/api/status';
const startedAt = requests.length;   // the requests made while booting were all answered
const since = (n, pred) => requests.slice(n).filter(pred);
const arrived = (path, after) => requests.slice(after).filter(r => r.path === path && r.sentAt !== null);

// --------------------- 1. the poll waits for its own answer, never queues ---------------------
// The operator presses Park: the server takes it and holds every request for the whole wait.
server.busy = true;
page("api('/api/park').then(r => { globalThis.__parkResult = r; globalThis.__parkDone = true; })");
await settle();
await advance(10_000);
const polls = since(startedAt, pollReq);
report('10 s of a busy server: the status poll has at most one request in flight', inFlight(pollReq).length <= 1, `${inFlight(pollReq).length} in flight`);
report('10 s of a busy server: the poll sent one request and skipped the rest of its ticks', polls.length === 1, `${polls.length} sent`);
report('nothing is queued inside the browser', poolOf('localhost:8080').queue.length === 0, `${poolOf('localhost:8080').queue.length} queued`);

// ------------------------ 2. STOP aborts what is in flight, then goes ------------------------
const beforeStop = requests.length;
const evBefore = events.length;
page('emergencyStop()');
await settle();   // no time passes
const stopReqs = arrived('/api/stop', beforeStop);
report('emergencyStop: /api/stop reaches the server at once, while the server is still busy', stopReqs.length === 1 && stopReqs[0].sentAt === clock.now,
  stopReqs.length ? `sent at +${stopReqs[0].sentAt - clock.now} ms` : 'not sent');
const parkReq = requests.find(r => r.path === '/api/park');
const lastPoll = polls[polls.length - 1];
report('emergencyStop aborts the poll and the park request it was waiting on', !!lastPoll && !!parkReq && lastPoll.state === 'aborted' && parkReq.state === 'aborted',
  `poll ${lastPoll && lastPoll.state}, park ${parkReq && parkReq.state}`);
const ev = events.slice(evBefore);
const sendStopAt = ev.indexOf('send POST /api/stop');
report('the aborts come before the stop is sent', sendStopAt > 0 && ev.slice(0, sendStopAt).every(e => e.startsWith('abort ')) && ev.includes('abort GET /api/status') && ev.includes('abort POST /api/park'), ev.join(', '));
report('the aborted park request answers its caller with nothing, as a failed request does', page('globalThis.__parkDone === true && globalThis.__parkResult === undefined'));

// The server leaves park and serves the stop; the page shows it and its poll goes on, one at a time.
release();
await settle();
report('the stop\'s answer reaches the page: disarmed', page('machineState.armed') === false && stopReqs.length === 1 && stopReqs[0].state === 'answered');
const afterStop = requests.length;
await advance(3000);
const resumed = since(afterStop, pollReq);
report('the status poll goes on after the stop: one answered request per second', resumed.length === 3 && resumed.every(r => r.state === 'answered'), `${resumed.length} polls, ${resumed.map(r => r.state).join('/')}`);

// --------------- 3. six connections taken: everything registered is aborted ---------------
// The server is busy again, with every one of the browser's six connections taken by this page:
// park, the poll, waitUntilStopped's status request and three jogs, and one more jog queued in
// the browser behind them. The poll's guard alone does not free a connection here; the aborts do.
Object.assign(server.state, { armed: true, gantry_enabled: true });
page('machineState.armed = true');
server.busy = true;
const before3 = requests.length;
page("api('/api/park'); globalThis.__wait = 'pending'; waitUntilStopped(30000).then(s => { globalThis.__wait = s; })");
await settle();
await advance(1000);   // the poll's tick and waitUntilStopped's first request
page("api('/api/jog?axis=x&mm=1'); api('/api/jog?axis=x&mm=1'); api('/api/jog?axis=x&mm=1'); api('/api/jog?axis=y&mm=1')");
await settle();
const main = poolOf('localhost:8080');
report('setup: six connections in use and one jog queued in the browser', main.active.size === 6 && main.queue.length === 1,
  `${main.active.size} active, ${main.queue.length} queued: ${inFlight().map(label).join(', ')}`);
const queuedJog = main.queue[0];
const before3Stop = requests.length;
page('emergencyStop()');
await settle();
const stop3 = arrived('/api/stop', before3Stop);
report('with all six connections taken, /api/stop still reaches the server at once', stop3.length === 1 && stop3[0].sentAt === clock.now, stop3.length ? '' : 'not sent');
const left = since(before3, r => r.path !== '/api/stop' && (r.state === 'queued' || r.state === 'sent'));
report('every registered request is aborted: park, poll, waitUntilStopped and the jogs', left.length === 0, left.map(label).join(', '));
report('the jog still queued in the browser never reaches the server', !!queuedJog && queuedJog.state === 'aborted' && queuedJog.sentAt === null, queuedJog && queuedJog.state);
report('waitUntilStopped ends with null at the stop, without waiting for its timeout', page('globalThis.__wait') === null, String(page('globalThis.__wait')));

// A second press while the first stop is still with the busy server aborts nothing of the first.
const before2nd = requests.length;
page('emergencyStop()');
await settle();
const stop3b = arrived('/api/stop', before2nd);
report('a second STOP press: the first stop request is not aborted, and the second is sent too', stop3.length === 1 && stop3[0].state === 'sent' && stop3b.length === 1 && stop3b[0].state === 'sent',
  `${stop3.length ? stop3[0].state : 'not sent'}, ${stop3b.length ? stop3b[0].state : 'not sent'}`);
release();
await settle();
report('both stops are answered once the server is free', stop3.length === 1 && stop3b.length === 1 && stop3[0].state === 'answered' && stop3b[0].state === 'answered');

// ------------------------------- 4. Disarm does the same -------------------------------
Object.assign(server.state, { armed: true, gantry_enabled: true });
await advance(1000);   // the poll brings the page back to armed
report('setup: the page shows armed again', page('machineState.armed') === true);
server.busy = true;
const before4 = requests.length;
page("api('/api/park')");
await settle();
await advance(6000);
const confirms = [];
sandbox.confirm = q => { confirms.push(q); return true; };
const before4Arm = requests.length;
const ev4Before = events.length;
page('toggleArm()');
await settle();
const disarm = arrived('/api/arm?on=0', before4Arm);
report('Disarm: /api/arm?on=0 reaches the server at once, without a question', disarm.length === 1 && disarm[0].sentAt === clock.now && confirms.length === 0,
  disarm.length ? `${confirms.length} confirms` : 'not sent');
const left4 = since(before4, r => !r.path.startsWith('/api/arm') && (r.state === 'queued' || r.state === 'sent'));
const ev4 = events.slice(ev4Before);
const sendDisarmAt = ev4.indexOf('send POST /api/arm?on=0');
report('Disarm aborts the poll and the park request before it is sent', left4.length === 0 && sendDisarmAt > 0 &&
  ev4.slice(0, sendDisarmAt).every(e => e.startsWith('abort ')) && ev4.includes('abort GET /api/status') && ev4.includes('abort POST /api/park'),
  (left4.length ? 'still in flight: ' + left4.map(label).join(', ') + '; ' : '') + ev4.join(', '));
report('Disarm sends no /api/stop of its own', arrived('/api/stop', before4Arm).length === 0);
release();
await settle();
report('the disarm\'s answer reaches the page', page('machineState.armed') === false && disarm.length === 1 && disarm[0].state === 'answered');

// Arming is not a stop: it aborts nothing.
server.busy = true;
const before5 = requests.length;
await advance(1000);
const pending5 = inFlight(pollReq);
page('toggleArm()');
await settle();
const arm = arrived('/api/arm?on=1', before5);
report('Arm asks first, sends /api/arm?on=1 and aborts nothing', confirms.length === 1 && arm.length === 1 && pending5.length === 1 && pending5[0].state === 'sent',
  `${confirms.length} confirms, ${arm.length} arm, poll ${pending5.length ? pending5[0].state : 'none'}`);
release();
await settle();

// ------------- 5. an answer whose body is still arriving is dropped, never taken as {} -------------
Object.assign(server.state, { armed: true, gantry_enabled: true });
await advance(1000);
server.busy = false;
server.bodyHeld.add('/api/park');
page("globalThis.__park5 = 'pending'; api('/api/park').then(r => { globalThis.__park5 = r; })");
await settle();
const park5 = requests.filter(r => r.path === '/api/park').pop();
report('setup: park\'s answer has its headers in and its body still arriving', !!park5 && park5.state === 'headers', park5 && park5.state);
server.busy = true;   // the stop's own answer is held, so nothing but the aborted park can change the page
page('emergencyStop()');
await settle();
report('STOP while park\'s body is arriving: api() answers its caller with nothing, not {}', page('globalThis.__park5') === undefined && park5.state === 'aborted',
  `${JSON.stringify(page('globalThis.__park5'))}, park ${park5 && park5.state}`);
report('...and the page keeps what it knew rather than showing an empty state', page('machineState.armed') === true && page('machineState.x') === 10 && page('window.__expectDisarm') === true,
  `armed ${page('machineState.armed')}, x ${page('machineState.x')}, expectDisarm ${page('window.__expectDisarm')}`);
release();
await settle();
server.bodyHeld.clear();

Object.assign(server.state, { armed: true, gantry_enabled: true });
await advance(1000);
server.bodyHeld.add('/api/status');
page("globalThis.__w5 = 'pending'; waitUntilStopped(30000).then(s => { globalThis.__w5 = s; })");
await advance(200);   // its first status request: headers in, body arriving
const w5 = requests.filter(r => r.method === 'POST' && r.path === '/api/status').pop();
report('setup: waitUntilStopped\'s status answer has its headers in and its body still arriving', !!w5 && w5.state === 'headers', w5 && w5.state);
page('emergencyStop()');
await settle();
report('STOP while that body is arriving: the request is aborted and the wait ends with null at once', w5.state === 'aborted' && page('globalThis.__w5') === null,
  `${w5.state}, ${String(page('globalThis.__w5'))}`);
server.bodyHeld.clear();
await advance(1000);

// --------------- 6. a Disarm already with the server is never aborted by STOP ---------------
Object.assign(server.state, { armed: true, gantry_enabled: true });
await advance(1000);
server.busy = true;
const before6 = requests.length;
page('toggleArm()');
await settle();
const disarm6 = arrived('/api/arm?on=0', before6);
page('emergencyStop()');
await settle();
const stop6 = arrived('/api/stop', before6);
report('STOP pressed while a Disarm is with the busy server leaves the Disarm in place and sends its own',
  disarm6.length === 1 && disarm6[0].state === 'sent' && stop6.length === 1 && stop6[0].state === 'sent',
  `disarm ${disarm6.length ? disarm6[0].state : 'not sent'}, stop ${stop6.length ? stop6[0].state : 'not sent'}`);
release();
await settle();

// ---- 7. a browser that hands a freed connection on at once: the queued request is cancelled first ----
// Section 3 again, with the browser giving a freed connection to the next queued request as
// soon as each cancel lands. Aborting the oldest first would free park's connection for the
// queued jog, which would then reach the server before its own abort.
Object.assign(server.state, { armed: true, gantry_enabled: true });
await advance(1000);
browser.syncHandoff = true;
server.busy = true;
page("api('/api/park'); waitUntilStopped(30000)");
await settle();
await advance(1000);
page("api('/api/jog?axis=x&mm=1'); api('/api/jog?axis=x&mm=1'); api('/api/jog?axis=x&mm=1'); api('/api/jog?axis=y&mm=5')");
await settle();
report('setup: six connections in use and one jog queued in the browser (handoff at once)', main.active.size === 6 && main.queue.length === 1,
  `${main.active.size} active, ${main.queue.length} queued`);
const queued7 = main.queue[0];
const before7Stop = requests.length;
page('emergencyStop()');
await settle();
const stop7 = arrived('/api/stop', before7Stop);
report('handoff at once: the queued jog is cancelled before any connection frees, and never reaches the server',
  !!queued7 && queued7.state === 'aborted' && queued7.sentAt === null, queued7 && `${queued7.state}, sent ${queued7.sentAt !== null}`);
report('handoff at once: /api/stop still reaches the server at the press', stop7.length === 1 && stop7[0].sentAt === clock.now, stop7.length ? '' : 'not sent');
release();
await settle();
browser.syncHandoff = false;

// ---------- 8. repeated tab switches during a park: their loads are aborted too ----------
// Every switch to the calibration tab loads /api/calibration/get and every switch to the runner
// tab /api/production/stats, whether or not the last load was answered.
Object.assign(server.state, { armed: true, gantry_enabled: true });
await advance(1000);
server.busy = true;
const before8 = requests.length;
page("api('/api/park')");
await settle();
page("globalThis.event = { target: document.getElementById('tabButton') }");
for (let i = 0; i < 6; i++) {
  page(i % 2 ? "setTab('runner')" : "setTab('calib')");
  await advance(2000);
}
const loads8 = since(before8, r => r.path === '/api/calibration/get' || r.path === '/api/production/stats');
report('setup: six tab switches during the park fill the six connections and queue more', loads8.length === 6 && main.active.size === 6 && main.queue.length >= 1,
  `${loads8.length} loads, ${main.active.size} active, ${main.queue.length} queued`);
const before8Stop = requests.length;
page('emergencyStop()');
await settle();
const stop8 = arrived('/api/stop', before8Stop);
report('after six tab switches during a park, /api/stop still reaches the server at once', stop8.length === 1 && stop8[0].sentAt === clock.now,
  stop8.length ? stop8[0].state : 'not sent');
const left8 = since(before8, r => r.origin === 'localhost:8080' && r.path !== '/api/stop' && (r.state === 'queued' || r.state === 'sent'));
report('every load the tab switches made is aborted with the rest', left8.length === 0, left8.map(label).join(', '));
release();
await settle();
page("setTab('motion')");

// --------------- 9. every fetch() to this server goes through serverFetch ---------------
// The other calls to fetch() go to the camera service (CAM, localhost:8082), a different host
// and port, whose connections STOP does not need.
{
  const sf = /async function serverFetch\([\s\S]*?\n}\n/.exec(code);
  const bad = [];
  for (const m of code.matchAll(/\bfetch\(([^\n]{0,60})/g)) {
    const lineStart = code.lastIndexOf('\n', m.index) + 1;
    if (code.slice(lineStart, m.index).includes('//')) continue;   // a comment
    if (sf && m.index > sf.index && m.index < sf.index + sf[0].length) continue;
    if (/^\s*(`\$\{CAM\}|['`]https?:\/\/localhost:8082\/)/.test(m[1])) continue;
    bad.push(`line ${lineOffset + code.slice(0, m.index).split('\n').length}: ${m[0].trim()}`);
  }
  report('every fetch() to this server is made by serverFetch, so STOP can abort it', !!sf && bad.length === 0, bad.join(' | '));
}

// ---------- 9b. the journal service (journal plan step 9): one request path, its own port ----------
// The journal is a separate service on localhost:8083, not this server, and it is not on the stop
// path: STOP and Disarm never abort its requests. Its requests still go through serverFetch, into
// their own registry (journalInflight), so the page keeps one funnel for every request it makes.
// This block is new with the journal and does not change section 9 above, which is unchanged.
{
  const jf = /async function journalFetch\([\s\S]*?\n}\n/.exec(code);
  const addr = '${JOURNAL}';
  const uses = code.split(addr).length - 1;
  const at = code.indexOf(addr);
  report('the journal\'s address appears once, in journalFetch, which sends the request through serverFetch',
    !!jf && uses === 1 && at > jf.index && at < jf.index + jf[0].length && /serverFetch\(`\$\{JOURNAL\}/.test(jf[0]),
    `${uses} uses`);
  const cam = /^const CAM = '([^']*)';$/m.exec(code);
  const journal = /^const JOURNAL = '([^']*)';$/m.exec(code);
  report('CAM is localhost:8082 and JOURNAL is localhost:8083, never this server\'s 8080',
    !!cam && cam[1] === 'http://localhost:8082' && !!journal && journal[1] === 'http://localhost:8083'
      && page('CAM') === 'http://localhost:8082' && page('JOURNAL') === 'http://localhost:8083',
    `CAM ${cam && cam[1]}, JOURNAL ${journal && journal[1]}`);
  // Merge of the journal and production-cycle tracks: the production-cycle track's STOP also posts to the server's second stop
  // door (plan step 10), on the server's port + 1 (8081, or 8086 after the 8085 fallback). That is the one request to another
  // port the page may make besides these three, and only as `POST /stop`: anything else to those ports still fails this check.
  const isDoorStop = r => r.method === 'POST' && r.path === '/stop' && (r.origin === 'localhost:8081' || r.origin === 'localhost:8086');
  const other = requests.filter(r => r.origin !== 'localhost:8080' && r.origin !== 'localhost:8082' && r.origin !== 'localhost:8083' && !isDoorStop(r));
  report('every request the page made went to 8080, 8082 or 8083 on localhost, or was a POST /stop to the server\'s own stop door (8081, or 8086 after the 8085 fallback), nowhere else',
    other.length === 0, other.map(r => `${r.method} ${r.origin}${r.path}`).slice(0, 5).join(', '));
}

// ------------ 10. a wizard makes no move after a STOP pressed while it waits ------------
// The camera sees the mark 20 / 15 px off the image centre, so each wizard's next step would be a
// jog. settleMark and settleWith wait for the gantry to stop and then look twice; a STOP pressed
// meanwhile ends the wizard instead of letting it move on what it saw.
const motionIn = (from, to) => requests.slice(from, to).filter(r => /^\/api\/(jog|moveto)\b/.test(r.path));
async function wizardRun(name, start, stopAfterMs, setup) {
  Object.assign(server.state, { armed: true, gantry_enabled: true, datum_set: true, moving: false, lights: { upper: true },
    gantry_cfg: { cam_xx: 50, cam_xy: 0, cam_yx: 0, cam_yy: 50, bcam_xx: 50, bcam_xy: 0, bcam_yx: 0, bcam_yy: 50, mark_x_mm: 100, mark_y_mm: 100 } }, setup || {});
  camera.answer = { detected: true, dx_px: 20, dy_px: 15, r_px: 10 };
  await advance(1000);   // the poll brings the page up to date
  const n0 = requests.length;
  page(`Promise.resolve(${start}).catch(() => {})`);
  await advance(stopAfterMs);
  const n1 = requests.length;
  page('emergencyStop()');
  await settle();
  server.state.moving = false;
  await advance(30_000);
  const after = motionIn(n1);
  report(`${name}: no jog or move is made after the STOP`, after.length === 0,
    after.map(r => `${label(r)} at +${r.madeAt - requests[n1].madeAt} ms`).join(', '));
  camera.answer = null;
  return { moves: motionIn(n0, n1), statusPolls: requests.slice(n0, n1).filter(r => r.method === 'POST' && r.path === '/api/status').length,
    looks: requests.slice(n0, n1).filter(r => r.origin === 'localhost:8082').length };
}
{
  // goToMarker, as in the review: STOP while settleMark waits for a gantry still moving.
  const r = await wizardRun('goToMarker, STOP while settleMark waits for the gantry', 'goToMarker()', 700, { moving: true });
  report('setup: goToMarker was still waiting for the gantry to stop at the STOP', r.moves.length === 0 && r.statusPolls >= 2, `${r.moves.length} moves, ${r.statusPolls} status reads`);
}
for (const fn of ['calibrateTopCam', 'wizBottomCal']) {
  // 1 mm in X, a look, 1 mm back: STOP during the look. Without the check the jog back went out
  // after the STOP.
  const r = await wizardRun(`${fn}, STOP during the look after its 1 mm jog`, `${fn}()`, 1100);
  report(`setup: ${fn} had made its 1 mm jog, and not its jog back, at the STOP`, r.moves.map(label).join(', ') === 'POST /api/jog?axis=x&mm=1.0000',
    r.moves.map(label).join(', '));
}
// centerOnMark and centerWith jog on whatever settleMark and settleWith return, with no check of
// their own, so these two are the settle functions' own: a STOP pressed between the two looks
// (the gantry already stopped) must make them return nothing.
for (const [name, start] of [['centerOnMark', 'centerOnMark()'], ['centerWith (wizImprint, wizNozzleOverBottom)', 'centerWith(bottomMark, botM())']]) {
  const r = await wizardRun(`${name}, STOP between its two looks`, start, 600);
  report(`setup: ${name} had looked once and moved nothing at the STOP`, r.moves.length === 0 && r.looks === 1, `${r.moves.length} moves, ${r.looks} looks`);
}
// A STOP pressed while either waits for the gantry ends it at once: no half second of looking
// after it, and no answer for a caller to move on.
for (const fn of ['settleMark()', 'settleWith(bottomMark)']) {
  Object.assign(server.state, { armed: true, gantry_enabled: true, moving: true });
  camera.answer = { detected: true, dx_px: 20, dy_px: 15, r_px: 10 };
  await advance(1000);
  page(`globalThis.__settle = 'pending'; ${fn}.then(v => { globalThis.__settle = v; })`);
  await advance(700);
  const n = requests.length;
  page('emergencyStop()');
  await advance(150);
  const looks = since(n, r => r.origin === 'localhost:8082');
  report(`${fn}, STOP while it waits for the gantry: null within 150 ms, and it looks no more`, page('globalThis.__settle') === null && looks.length === 0,
    `${JSON.stringify(page('globalThis.__settle'))}, ${looks.length} looks after the STOP`);
  server.state.moving = false;
  camera.answer = null;
  await advance(30_000);
}
// waitUntilStopped, with none of its reads in flight to abort: a STOP pressed between two reads
// ends the wait at its next tick, without one more read to a server still busy with the stop.
{
  Object.assign(server.state, { armed: true, gantry_enabled: true, moving: true });
  await advance(1000);
  page("globalThis.__w10 = 'pending'; waitUntilStopped(30000).then(s => { globalThis.__w10 = s; })");
  await advance(1075);   // between two reads, each answered at once
  const reads = r => r.method === 'POST' && r.path === '/api/status';
  report('setup: none of waitUntilStopped\'s reads is in flight at the STOP', page('globalThis.__w10') === 'pending' && inFlight(reads).length === 0,
    `${String(page('globalThis.__w10'))}, ${inFlight(reads).length} in flight`);
  server.busy = true;   // the server takes the stop and holds it
  const n = requests.length;
  page('emergencyStop()');
  await advance(150);
  const after = since(n, reads);
  report('waitUntilStopped, STOP between two reads: null at its next tick, and it reads no more', page('globalThis.__w10') === null && after.length === 0,
    `${String(page('globalThis.__w10'))}, ${after.length} reads after the STOP`);
  release();
  server.state.moving = false;
  await advance(1000);
}

// ------------------ 11. the camera poll never has two requests in flight ------------------
// On the calibration tab the page asks the camera service for the nozzle centre every 400 ms. A
// service that takes requests and never answers holds one of them, not a growing queue.
{
  camera.hang = true;
  page("setTab('calib')");
  const n11 = requests.length;
  await advance(10_000);
  const nc = since(n11, r => r.origin === 'localhost:8082' && r.path === '/api/vision/nozzle-center');
  report('10 s of a camera service that never answers: the nozzle-centre poll sent one request', nc.length === 1,
    `${nc.length} sent, ${nc.filter(r => r.state === 'queued').length} queued in the browser`);
}

// ------- 12. the second stop door: a STOP goes to Port+1 as well, and does not wait for the main port -------
// The server answers a STOP on Port+1 (production-cycle plan step 10) from a thread of its own. emergencyStop sends that
// door a no-cors POST beside /api/stop. Checked: the door's request leaves at the press, while the main port's six
// connections are taken and its STOP queues behind them, and the door's aborts nothing; the door's address is the last
// status's (8086 after the 8085 fallback); a page whose status says the door is not listening sends /api/stop alone and
// says so in the job log; and a door that refuses the connection neither holds back the main STOP nor throws in the page.
{
  Object.assign(server.state, { armed: true, gantry_enabled: true, moving: false });
  page('machineState.armed = true');
  await advance(1000);
  report('setup: the page has the door from the last status (8081, listening)', page('machineState.stop_port') === 8081 && page('machineState.sentinel_ok') === true,
    `${page('machineState.stop_port')}, ${page('machineState.sentinel_ok')}`);
  server.busy = true;
  page("api('/api/park'); globalThis.__w12 = 'pending'; waitUntilStopped(30000).then(s => { globalThis.__w12 = s; })");
  await settle();
  await advance(1000);
  page("api('/api/jog?axis=x&mm=1'); api('/api/jog?axis=x&mm=1'); api('/api/jog?axis=x&mm=1'); api('/api/jog?axis=y&mm=1')");
  await settle();
  const main12 = poolOf('localhost:8080');
  report('setup: six connections in use and one jog queued in the browser', main12.active.size === 6 && main12.queue.length === 1,
    `${main12.active.size} active, ${main12.queue.length} queued`);
  const n12 = requests.length;
  page('emergencyStop()');
  await settle();
  const fresh12 = requests.slice(n12);
  const door12 = fresh12.filter(r => r.origin === 'localhost:8081' && r.path === '/stop');
  const stop12 = fresh12.filter(r => r.origin === 'localhost:8080' && r.path === '/api/stop');
  const describe = rs => rs.map(r => `${r.method} ${r.origin}${r.path} ${r.state} sent=${r.sentAt} ${r.mode} keepalive=${r.keepalive}`).join('; ') || 'none';
  report('STOP: one POST to the door on Port+1, sent at the press, no-cors, keepalive', door12.length === 1 && door12[0].method === 'POST' &&
    door12[0].sentAt === clock.now && door12[0].mode === 'no-cors' && door12[0].keepalive === true, describe(door12));
  report('STOP: /api/stop goes at the press as well, once the aborts have freed a connection', stop12.length === 1 && stop12[0].sentAt === clock.now, describe(stop12));
  const abortedMain = requests.filter(r => r.origin === 'localhost:8080' && r.path !== '/api/stop' && (r.state === 'queued' || r.state === 'sent'));
  report('STOP: every page request on the main port is aborted, the door\'s POST is not one of them', abortedMain.length === 0,
    abortedMain.map(label).join(', '));
  report('STOP: the door\'s request is answered, not aborted', door12.length === 1 && door12[0].state === 'answered', door12.length ? door12[0].state : 'none');
  server.busy = false;
  release();
  await advance(1000);
  // The door's address follows the status: after the 8085 fallback it is 8086.
  doors.up.add('localhost:8086');
  Object.assign(server.state, { stop_port: 8086, sentinel_ok: true });
  await advance(1000);
  const n12b = requests.length;
  page('emergencyStop()');
  await settle();
  const fresh12b = requests.slice(n12b);
  report('STOP after the 8085 fallback: the door is on 8086, and 8081 is not asked', fresh12b.some(r => r.origin === 'localhost:8086' && r.path === '/stop') &&
    !fresh12b.some(r => r.origin === 'localhost:8081'), describe(fresh12b));
  // No door: the status says it does not listen. Only /api/stop goes, and the job log says so.
  Object.assign(server.state, { sentinel_ok: false, stop_port: 8081 });
  await advance(1000);
  page('globalThis.__logged12 = []; globalThis.__logAction12 = logAction; logAction = function (m) { globalThis.__logged12.push(String(m)); return globalThis.__logAction12(m); };');
  const n12c = requests.length;
  page('emergencyStop()');
  await settle();
  const fresh12c = requests.slice(n12c);
  report('STOP with no door: no request to any door, /api/stop sent', !fresh12c.some(r => r.origin === 'localhost:8081' || r.origin === 'localhost:8086') &&
    fresh12c.some(r => r.path === '/api/stop'), describe(fresh12c));
  report('STOP with no door: the job log says in Persian that the second door is not active', page('globalThis.__logged12.some(m => m.includes("فعال نیست"))') === true,
    String(page('globalThis.__logged12.join(" | ")')));
  page('logAction = globalThis.__logAction12');
  // A door the status says listens, which refuses the connection: its POST fails, the main STOP still goes and is
  // answered, and the page throws nothing.
  Object.assign(server.state, { sentinel_ok: true, stop_port: 8081 });
  doors.up.delete('localhost:8081');
  await advance(1000);
  const n12d = requests.length;
  const errs12d = pageErrors.length;
  page('emergencyStop()');
  await settle();
  const fresh12d = requests.slice(n12d);
  const doorD = fresh12d.filter(r => r.origin === 'localhost:8081' && r.path === '/stop');
  report('STOP with the door refusing the connection: its POST fails, and /api/stop still goes and is answered',
    doorD.length === 1 && doorD[0].state === 'failed' && fresh12d.some(r => r.path === '/api/stop' && r.state === 'answered'), describe(fresh12d));
  report('STOP with the door refusing the connection: the page throws nothing', pageErrors.length === errs12d && page('machineState.armed') === false,
    `${pageErrors.length - errs12d} new page errors`);
}

if (pageErrors.length) console.log('    page errors (not failures): ' + pageErrors.map(e => (e && e.message) || String(e)).join(' | '));
if (failures && consoleLines.length) console.log('    the page\'s console:\n' + consoleLines.map(l => '      ' + l).join('\n'));
console.log(`failures: ${failures}`);
process.exit(failures ? 1 : 0);
