// Offline test of the page's records hub (journal plan step 9): webui/index.html's journal section
// (JOURNAL, faDateTime, the outbox journalPost/journalFlush, the header chips «🛑 N توقف امروز» and
// «⚠ ثبت سوابق», the Persian banners, the events view and the backup and health view), plus the
// markup of tab 9 and the header. Moves nothing and opens no socket to any machine.
//
//   node scripts/test_page_journal.mjs [path/to/index.html]
//
// The page's inline script runs unchanged in node vm contexts, boot() included, against fake
// timers, a fake DOM, a stand-in for the PowerShell server on localhost:8080 (it answers every
// request with a status whose `journal` block a section sets), nothing on localhost:8082, and on
// localhost:8083 either a stub of journal_service.py or, in the last section, the real
// journal_service.py started on 127.0.0.1 with an ephemeral port and a temporary data folder.
// Python (C:\Python314\python.exe, python3 or python; SMT_PYTHON overrides) gives the texts the
// page must match: `journal_store.py --dump-kinds` and journal_service's own tables. Without a
// Python those parts print SKIP, as the PowerShell tests do.
//
// WARNING The journal and this test are a RECORD and its test, not a safety function: the page's
// records stop nothing, prevent nothing and detect nothing in time, and a green run says only that
// the page's code does what its tests intend against stubs and a local service. The standing
// residuals are unchanged: a single-channel E-stop that needs a person; no external device
// monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft
// limits live only in the PowerShell host); racking (Y1 against Y2) undetected; the vendor boards
// acknowledge nothing, so a Z height is a belief; no software stop reaches the head board's Z
// lifts or rotations, and the effect of 106r on a Z lift is unproven.
import { readFileSync, mkdtempSync, mkdirSync, rmSync } from 'node:fs';
import { spawnSync, spawn } from 'node:child_process';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { tmpdir } from 'node:os';
import { webcrypto } from 'node:crypto';
import vm from 'node:vm';

const here = dirname(fileURLToPath(import.meta.url));
const ROOT = resolve(here, '..');
const pagePath = resolve(process.argv[2] || join(ROOT, 'webui', 'index.html'));

let failures = 0;
function report(name, ok, detail) {
  if (ok) console.log(`PASS ${name}`);
  else { console.log(`FAIL ${name}` + (detail ? ` (${detail})` : '')); failures++; }
}
const info = text => console.log(`INFO ${text}`);
const skip = text => console.log(`SKIP ${text}`);
const realSleep = ms => new Promise(r => setTimeout(r, ms));
async function waitFor(fn, ms, every = 25) {
  const end = Date.now() + ms;
  for (;;) {
    let v;
    try { v = await fn(); } catch (e) { v = undefined; }
    if (v) return v;
    if (Date.now() > end) return v;
    await realSleep(every);
  }
}

if (typeof AbortController !== 'function' || typeof fetch !== 'function') {
  console.log(`FAIL this test needs node 18 or newer (AbortController, fetch); this is node ${process.version}`);
  console.log('failures: 1');
  process.exit(1);
}

// ------------------------------------ the page's script ------------------------------------
const html = readFileSync(pagePath, 'utf8');
const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
report('the page has exactly one inline script', scripts.length === 1, `found ${scripts.length}`);
if (scripts.length !== 1) { console.log(`failures: ${failures}`); process.exit(1); }
const code = scripts[0][2];
const markup = html.slice(0, scripts[0].index);
const lineOffset = html.slice(0, scripts[0].index + scripts[0][0].indexOf('>') + 1).split('\n').length - 1;
const check = spawnSync(process.execPath, ['--check', '-'], { input: code, encoding: 'utf8' });
report('node --check on the whole inline script', check.status === 0, (check.stderr || '').trim().split('\n').slice(0, 5).join(' | '));
if (check.status !== 0) { console.log(`failures: ${failures}`); process.exit(1); }

// The journal section: from its banner comment to its journalBoot() call.
const secStart = code.indexOf('// Records hub: the journal\'s page (journal plan step 9)');
const secEnd = code.indexOf('\njournalBoot();', secStart);
const section = secStart >= 0 && secEnd > secStart ? code.slice(secStart, secEnd + '\njournalBoot();'.length) : '';
// The same without its comments, for the rules about what the code does.
const sectionCode = section.split('\n').filter(l => !/^\s*\/\//.test(l)).map(l => l.replace(/\s\/\/\s.*$/, '')).join('\n');
report('the journal section is found, from its banner to journalBoot()', section.length > 20000, `${section.length} characters`);

// ------------------------------------------ Python ------------------------------------------
function findPython() {
  const c = [];
  if (process.env.SMT_PYTHON) c.push(process.env.SMT_PYTHON);
  if (process.platform === 'win32') c.push('C:\\Python314\\python.exe');
  c.push('python3', 'python');
  for (const p of c) {
    const r = spawnSync(p, ['-I', '-c', 'import sys; print("%d.%d" % sys.version_info[:2])'], { encoding: 'utf8' });
    const m = r.status === 0 ? /^3\.(\d+)$/.exec(String(r.stdout).trim()) : null;
    if (m && Number(m[1]) >= 8) return { exe: p, version: String(r.stdout).trim() };
  }
  return null;
}
const py = findPython();
const pyEnv = Object.assign({}, process.env, { PYTHONIOENCODING: 'utf-8' });
let dump = null, pyTables = null;
if (py) {
  info(`Python ${py.version}: ${py.exe}`);
  const d = spawnSync(py.exe, ['-I', join(ROOT, 'journal_store.py'), '--dump-kinds'], { encoding: 'utf8', env: pyEnv, cwd: ROOT });
  try { dump = JSON.parse(d.stdout); } catch (e) { dump = null; }
  report('python journal_store.py --dump-kinds answers its kinds, causes, categories and warnings',
    !!dump && Array.isArray(dump.warnings) && Array.isArray(dump.categories) && Array.isArray(dump.kinds) && typeof dump.note_fa === 'string',
    (d.stderr || '').trim().split('\n').slice(-3).join(' | '));
  // journal_service's own tables, and every warning filled with awkward values the way the
  // service fills it (regex characters, a "$&", a backslash), for the round trip below.
  const PY = [
    'import json, string, sys',
    'sys.path.insert(0, sys.argv[1])',
    'import journal_store as js',
    'import journal_service as jsvc',
    'def names(t):',
    '    return [f for _, f, _, _ in string.Formatter().parse(t) if f]',
    'filled = {}',
    'for table in (js.WARNINGS, jsvc.SERVICE_WARNINGS):',
    '    for code, tpl in table.items():',
    '        vals = dict((n, "V%d $& (x)+[y]? C:\\\\d" % i) for i, n in enumerate(names(tpl)))',
    '        filled[code] = {"fa": jsvc.warning(code, **vals)["fa"], "values": vals}',
    'low = jsvc.warning("disk_low", d="C:")["fa"].replace(jsvc.DISK_FA_DEFAULT, "کمتر از " + jsvc._size_fa(500 * jsvc.MIB), 1)',
    'out = {"warnings": js.WARNINGS, "service_warnings": jsvc.SERVICE_WARNINGS, "refusal_fa": jsvc.REFUSAL_FA,',
    '       "filled": filled, "disk_low_changed": low, "uid_max": jsvc.UID_MAX, "note_max": jsvc.NOTE_MAX_CHARS,',
    '       "subject_ranges": js.SUBJECT_RANGES, "default_shifts": js.DEFAULT_SHIFTS, "tz_offset_min": js.TZ_OFFSET_MIN,',
    '       "allowed_origins": list(jsvc.ALLOWED_ORIGINS)}',
    'sys.stdout.write(json.dumps(out, ensure_ascii=True))',
  ].join('\n');
  const t = spawnSync(py.exe, ['-I', '-c', PY, ROOT], { encoding: 'utf8', env: pyEnv, cwd: ROOT });
  try { pyTables = JSON.parse(t.stdout); } catch (e) { pyTables = null; }
  report('journal_service.py\'s tables are read (SERVICE_WARNINGS, REFUSAL_FA)', !!pyTables && !!pyTables.refusal_fa,
    (t.stderr || '').trim().split('\n').slice(-3).join(' | '));
} else {
  skip('no Python found (C:\\Python314\\python.exe, python3, python): the texts are not compared with journal_store and journal_service');
}

// ------------------------------------- one page, booted -------------------------------------
const BASE_NOW = Date.parse('2026-10-19T08:00:00Z');   // 11:30 in Tehran, 1405/07/27
const TEHRAN = 210 * 60000;
const DAY = 86400000;
const DAY_START = Math.floor((BASE_NOW + TEHRAN) / DAY) * DAY - TEHRAN;   // 2026-10-18T20:30:00Z
const allRequests = [];
const allErrors = [];
let currentErrors = allErrors;
process.on('unhandledRejection', e => { currentErrors.push(e); allErrors.push(e); });

function answerOf(status, body) {
  return {
    status, ok: status >= 200 && status < 300,
    json: async () => { if (body === undefined) throw new SyntaxError('Unexpected end of JSON input'); return JSON.parse(JSON.stringify(body)); },
    text: async () => (body === undefined ? '' : JSON.stringify(body)),
  };
}

// A stand-in for journal_service.py's GET /api/events (journal_store.events_page): filters,
// newest first, keyset paging on (t_ms, id).
function stubEvents(all, q) {
  let list = all.slice();
  const lo = q.get('from_ms'), hi = q.get('to_ms');
  if (lo !== null) list = list.filter(e => e.t_ms >= Number(lo));
  if (hi !== null) list = list.filter(e => e.t_ms < Number(hi));
  const cats = q.getAll('cat');
  if (cats.length) list = list.filter(e => cats.includes(e.category));
  const kinds = q.getAll('kind');
  if (kinds.length) list = list.filter(e => kinds.includes(e.kind));
  const text = q.get('q');
  if (text) list = list.filter(e => [e.kind, e.title_fa, e.cause, e.msg, e.subject].join(' ').includes(text));
  const bt = q.get('before_t'), bi = q.get('before_id');
  if (bt !== null && bi !== null) list = list.filter(e => e.t_ms < Number(bt) || (e.t_ms === Number(bt) && e.id < Number(bi)));
  list.sort((a, b) => (b.t_ms - a.t_ms) || (b.id - a.id));
  const n = Math.min(Number(q.get('limit') || 100), 500);
  const events = list.slice(0, n);
  const next = list.length > n ? { before_t: events[n - 1].t_ms, before_id: events[n - 1].id } : null;
  return { status: 200, body: { events, next, limit: n } };
}

const KIND = {};
for (const k of (dump && dump.kinds) || []) KIND[k.kind] = k;
const CAUSE = {};
for (const c of (dump && dump.causes) || []) CAUSE[c.cause] = c;
function ev(id, t_ms, kind, extra) {
  const k = KIND[kind] || { category: 'system', severity: 'info', title_fa: kind };
  const e = Object.assign({ id, t_ms, kind, category: k.category, severity: k.severity, title_fa: k.title_fa, cause: null,
    cause_fa: null, subject: '', msg: '', src: 'ps', boot: 'B1', seq: id, data: {}, utc: new Date(t_ms).toISOString() }, extra || {});
  if (e.cause && !e.cause_fa && CAUSE[e.cause]) e.cause_fa = CAUSE[e.cause].title_fa;
  return e;
}

function healthOk() {
  return {
    ok: true, db: { state: 'ok', bytes: 1536 }, ingest: { backlog_bytes: 0, pending_files: 0, bad_lines: 0 },
    backup: { last_ok_ms: BASE_NOW - 3600000, file: 'smt-20261019-070000.db', mirror: { dir: null, named: false, there: null, last_ok: null, error: '' } },
    disk_free_mb: 10240, data_root: 'C:\\SMT\\data', warnings: [], tz: { local_offset_min: 210, expected_offset_min: 210 },
  };
}
function newJournal() {
  const J = {
    mode: 'up', hangPaths: new Set(), override: null,
    health: healthOk(),
    kinds: dump ? { categories: dump.categories, kinds: dump.kinds, causes: dump.causes, severities: dump.severities, note_fa: dump.note_fa } : { categories: [], kinds: [], causes: [] },
    events: [], summary: { stops: 3, stops_by_cause: [], stop_requests: 1 },
    shifts: [{ name: 'A', start: '07:00' }, { name: 'B', start: '15:00' }, { name: 'C', start: '23:00' }], shiftsSource: 'setting',
    postAnswers: [],   // one per POST, in order: a status, {status, body}, 'down' or 'hang'; 200 when empty
    posts: [],
    backup: { status: 200, body: { ok: true, file: 'smt-20261019-080000.db', sha256: 'ab'.repeat(32), bytes: 4096, mirror: null, failures: [], warnings: [] } },
    answer(r) {
      if (J.override) { const a = J.override(r); if (a !== undefined) return a; }
      if (J.mode === 'down') return 'down';
      if (J.hangPaths.has(r.pathname)) return 'hang';
      const p = r.pathname;
      if (r.method === 'GET') {
        if (p === '/api/health') return { status: 200, body: J.health };
        if (p === '/api/kinds') return { status: 200, body: J.kinds };
        if (p === '/api/events/summary') return { status: 200, body: J.summary };
        if (p === '/api/events') return stubEvents(J.events, r.query);
        if (p === '/api/production/report') return { status: 200, body: { shifts: J.shifts, shifts_source: J.shiftsSource, rows: [] } };
        return { status: 404, body: { ok: false, reason: 'not_found', error: p } };
      }
      if (p === '/api/backup/now') return J.backup;
      let body = null;
      try { body = JSON.parse(r.body); } catch (e) { body = null; }
      const a = J.postAnswers.length ? J.postAnswers.shift() : 200;
      J.posts.push({ path: p, body, raw: r.body, headers: r.headers, answer: a });
      if (a === 'down' || a === 'hang') return a;
      if (typeof a === 'object') return a;
      if (a === 200) return { status: 200, body: { ok: true, uid: body && body.uid } };
      return { status: a, body: { ok: false, reason: 'internal_error', error: 'HTTP ' + a } };
    },
  };
  return J;
}

// The ids of the page's markup, with what a browser would start them with.
const idInfo = new Map();
for (const m of markup.matchAll(/<([a-zA-Z][a-zA-Z0-9]*)\s([^>]*?)>/g)) {
  const attrs = ' ' + m[2];
  const id = /\sid="([^"]+)"/.exec(attrs);
  if (!id) continue;
  const href = /\shref="([^"]*)"/.exec(attrs);
  idInfo.set(id[1], { tag: m[1], hidden: /\shidden(\s|$|=)/.test(attrs), href: href ? href[1] : undefined, attrs });
}
function segButtons(id, attr) {
  const start = markup.indexOf(`id="${id}"`);
  const end = markup.indexOf('</div>', start);
  return [...markup.slice(start, end).matchAll(new RegExp(`${attr}="([^"]+)"[^>]*>([^<]*)<`, 'g'))].map(m => ({ value: m[1], label: m[2] }));
}
const VIEW_BUTTONS = segButtons('jViews', 'data-jview');
const RANGE_BUTTONS = segButtons('jRanges', 'data-range');

function makePage(opts) {
  opts = opts || {};
  const clock = { now: opts.now === undefined ? BASE_NOW : opts.now, timers: new Map(), nextId: 1 };
  const errors = [];
  const requests = [];
  const J = opts.journal || newJournal();
  const server = { state: { armed: false, gantry_enabled: false, moving: false, x: 10, y: 20, server_started: 'boot-1', last: '',
    journal: { state: 'ok', error: '', queued: 0, dropped: 0, written: 12, spool: 'ps-20261019T070000Z-B1.jsonl', boot: 'B1' } } };
  const storage = opts.storage || new Map();
  const flags = { storageThrows: !!opts.storageThrows };
  const P = { clock, errors, requests, J, server, storage, flags, onStep: null, real: opts.real || null };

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

  function fakeFetch(url, o) {
    url = String(url);
    o = o || {};
    const m = /^https?:\/\/([^/]+)(\/[\s\S]*)?$/.exec(url);
    const r = { method: String(o.method || 'GET').toUpperCase(), url, origin: m ? m[1] : 'localhost:8080', path: m ? (m[2] || '/') : url,
      headers: o.headers || {}, body: o.body, madeAt: clock.now, state: 'sent', status: null };
    const qi = r.path.indexOf('?');
    r.pathname = qi < 0 ? r.path : r.path.slice(0, qi);
    r.query = new URLSearchParams(qi < 0 ? '' : r.path.slice(qi + 1));
    requests.push(r);
    allRequests.push(r);
    return new Promise((resolveP, rejectP) => {
      const signal = o.signal;
      if (signal) {
        if (signal.aborted) { r.state = 'aborted'; rejectP(new DOMException('The operation was aborted.', 'AbortError')); return; }
        signal.addEventListener('abort', () => {
          if (r.state !== 'sent') return;
          r.state = 'aborted';
          r.endedAt = clock.now;
          rejectP(new DOMException('The operation was aborted.', 'AbortError'));
        }, { once: true });
      }
      const fail = () => { if (r.state !== 'sent') return; r.state = 'failed'; r.endedAt = clock.now; rejectP(new TypeError('Failed to fetch')); };
      if (r.origin === 'localhost:8080') {
        const body = JSON.parse(JSON.stringify(server.state));
        Promise.resolve().then(() => { if (r.state !== 'sent') return; r.state = 'answered'; r.status = 200; resolveP(answerOf(200, body)); });
        return;
      }
      if (r.origin === 'localhost:8083' && P.real) {
        // The real service: the browser's Origin header, the page's own body, headers and signal.
        const headers = Object.assign({}, o.headers || {}, { Origin: 'http://localhost:8080' });
        fetch(`http://127.0.0.1:${P.real.port}${r.path}`, { method: r.method, headers, body: o.body, signal: o.signal })
          .then(res => { if (r.state !== 'sent') return; r.state = 'answered'; r.status = res.status; resolveP(res); },
            e => { if (r.state !== 'sent') return; r.state = 'failed'; rejectP(e); });
        return;
      }
      if (r.origin === 'localhost:8083') {
        Promise.resolve().then(() => {
          const a = J.answer(r);
          if (a === 'hang') return;
          if (a === 'down') { fail(); return; }
          if (r.state !== 'sent') return;
          r.state = 'answered';
          r.endedAt = clock.now;
          r.status = a.status;
          resolveP(answerOf(a.status, a.body));
        });
        return;
      }
      Promise.resolve().then(fail);   // nothing listens on the camera's port, nor anywhere else
    });
  }

  // Enough of a DOM: every element accepts any property and call and keeps what is written to it.
  function element(name, preset) {
    const store = new Map(Object.entries(preset || {}));
    const kids = new Map();
    const attrs = new Map();
    const listeners = [];
    return new Proxy(function () {}, {
      get(t, p) {
        if (p === Symbol.toPrimitive) return () => '';
        if (p === Symbol.iterator) return function* () {};
        if (typeof p === 'symbol' || p === 'then') return undefined;
        if (store.has(p)) return store.get(p);
        switch (p) {
          case 'setAttribute': return (k, v) => { attrs.set(String(k), String(v)); };
          case 'getAttribute': return k => (attrs.has(k) ? attrs.get(k) : null);
          case 'removeAttribute': return k => { attrs.delete(k); };
          case 'hasAttribute': return k => attrs.has(k);
          case 'addEventListener': return (type, fn) => { listeners.push([type, fn]); };
          case '__attrs': return attrs;
          case '__listeners': return listeners;
          case 'value': case 'textContent': case 'innerHTML': case 'innerText': case 'title': return '';
          case 'checked': case 'disabled': case 'hidden': return false;
          case 'length': return 0;
          default: break;
        }
        if (!kids.has(p)) kids.set(p, element(`${name}.${String(p)}`));
        return kids.get(p);
      },
      set(t, p, v) { store.set(p, v); return true; },
      apply() { return element(`${name}()`); },
    });
  }
  const byId = new Map();
  const docListeners = [];
  function makeById(id) {
    const i = idInfo.get(id) || {};
    const preset = {};
    if (i.hidden) preset.hidden = true;
    if (i.href !== undefined) preset.href = i.href;
    const el = element(`#${id}`, preset);
    if (id === 'jViews' || id === 'jRanges') {
      const list = (id === 'jViews' ? VIEW_BUTTONS : RANGE_BUTTONS).map(b => {
        const btn = element(`#${id} [${b.value}]`, { dataset: id === 'jViews' ? { jview: b.value } : { range: b.value }, label: b.label });
        return btn;
      });
      el.querySelectorAll = () => list;
      el.__buttons = list;
    }
    if (id === 'tabBtnEvidence') {
      el.click = () => { sandbox.event = { target: element('click target') }; vm.runInContext("setTab('evidence')", ctx); };
    }
    return el;
  }
  const document = element('document', {
    hidden: false,
    visibilityState: 'visible',
    getElementById: id => { if (!byId.has(id)) byId.set(id, makeById(id)); return byId.get(id); },
    addEventListener: (type, fn) => { docListeners.push([type, fn]); },
  });
  const localStorage = {
    getItem: k => { if (flags.storageThrows) throw new DOMException('The operation is insecure.', 'SecurityError'); return storage.has(k) ? storage.get(k) : null; },
    setItem: (k, v) => { if (flags.storageThrows) throw new DOMException('The operation is insecure.', 'SecurityError'); storage.set(k, String(v)); },
    removeItem: k => { if (flags.storageThrows) throw new DOMException('The operation is insecure.', 'SecurityError'); storage.delete(k); },
  };
  const consoleLines = [];
  const sandbox = {
    document, fetch: fakeFetch, localStorage,
    setTimeout: fakeSetTimeout, setInterval: fakeSetInterval, clearTimeout: fakeClear, clearInterval: fakeClear,
    performance: { now: () => clock.now },
    location: { href: 'http://localhost:8080/', reload() { errors.push(new Error('the page reloaded itself')); } },
    confirm: () => true, alert: () => {}, prompt: () => null,
    addEventListener() {}, removeEventListener() {},
    console: { log: (...a) => consoleLines.push(a.join(' ')), info: () => {}, warn: (...a) => consoleLines.push(a.join(' ')), error: (...a) => consoleLines.push(a.join(' ')) },
    AbortController, AbortSignal, DOMException, URLSearchParams, URL, queueMicrotask, TextEncoder, TextDecoder,
  };
  if (opts.crypto !== false) sandbox.crypto = webcrypto;
  sandbox.window = sandbox;
  const ctx = vm.createContext(sandbox);
  sandbox.__now = () => clock.now;
  vm.runInContext('Date.now = () => __now();', ctx);

  P.ctx = ctx;
  P.sandbox = sandbox;
  P.document = document;
  P.docListeners = docListeners;
  P.page = expr => vm.runInContext(expr, ctx);
  P.json = expr => JSON.parse(vm.runInContext(`JSON.stringify(${expr})`, ctx));
  P.el = id => document.getElementById(id);
  P.settle = async () => { for (let i = 0; i < 8; i++) await new Promise(r => setImmediate(r)); };
  P.advance = async ms => {
    const end = clock.now + ms;
    for (;;) {
      let next = null;
      for (const [id, t] of clock.timers) if (t.due <= end && (!next || t.due < next.t.due)) next = { id, t };
      if (!next) break;
      clock.now = next.t.due;
      if (next.t.every) next.t.due += next.t.every; else clock.timers.delete(next.id);
      try { next.t.fn(...next.t.args); } catch (e) { errors.push(e); }
      await P.settle();
      if (P.onStep) P.onStep();
    }
    clock.now = end;
    await P.settle();
  };
  P.setTab = name => { sandbox.event = { target: element('tab target') }; P.page(`setTab(${JSON.stringify(name)})`); };
  P.visible = async on => {
    document.hidden = !on;
    document.visibilityState = on ? 'visible' : 'hidden';
    for (const [type, fn] of docListeners) if (type === 'visibilitychange') fn();
    await P.settle();
  };
  P.j = (pathname, method) => requests.filter(r => r.origin === 'localhost:8083' && r.pathname === pathname && (!method || r.method === method));
  P.outbox = () => { const raw = storage.get('smtJournalOutbox'); return raw ? JSON.parse(raw) : null; };
  P.warnCodes = () => P.json('jState.warnings.map(w => w.code)');
  P.boot = async () => {
    currentErrors = errors;
    new vm.Script(code, { filename: pagePath, lineOffset }).runInContext(ctx);
    await P.settle();
  };
  // Errors raised inside the journal section's functions.
  P.journalErrors = () => errors.filter(e => /\bjournal[A-Z]\w*|\bfaDate(Time)?\b/.test(String((e && e.stack) || e)));
  return P;
}

// =========================================================================================
// 1. The markup: the hub, the events view, the header chips, the photos view
// =========================================================================================
{
  const camAt = code.indexOf("const CAM = 'http://localhost:8082';");
  const jAt = code.indexOf("const JOURNAL = 'http://localhost:8083';");
  report('const JOURNAL = \'http://localhost:8083\' sits next to CAM',
    camAt >= 0 && jAt > camAt && code.slice(camAt, jAt).split('\n').length <= 6, `CAM at ${camAt}, JOURNAL at ${jAt}`);

  const labels = ['📒 رویدادها', '🏭 تولید', '🔧 نگهداری', '📏 اندازه‌گیری‌ها', '🎯 تنظیمات و کالیبراسیون', '📸 عکس قطعه‌ها', '💾 پشتیبان و سلامت سوابق'];
  const views = ['events', 'production', 'maintenance', 'measurements', 'settings', 'photos', 'health'];
  report('tab 9 has the segmented bar with the plan\'s seven views, in order',
    JSON.stringify(VIEW_BUTTONS.map(b => b.value)) === JSON.stringify(views) && JSON.stringify(VIEW_BUTTONS.map(b => b.label)) === JSON.stringify(labels),
    JSON.stringify(VIEW_BUTTONS));
  const tabStart = markup.indexOf('<div class="view-panel" id="tab-evidence">');
  const tabEnd = markup.indexOf('\n<script>', tabStart) >= 0 ? markup.length : markup.length;
  const tab = markup.slice(tabStart, tabEnd);
  report('every view has its panel, and only «📒 رویدادها» is shown at first',
    views.every(v => idInfo.has('jView-' + v)) && views.every(v => idInfo.get('jView-' + v).hidden === (v !== 'events')));
  const evStart = tab.indexOf('id="jView-events"');
  const evEnd = tab.indexOf('id="jView-production"');
  const evView = tab.slice(evStart, evEnd);
  if (dump) {
    report('the not-a-safety-function note (journal_store.NOTE_FA) is shown verbatim in the events view of tab-evidence',
      evView.includes(`id="jSafetyNote">${dump.note_fa}</div>`), 'not found');
  } else {
    report('the not-a-safety-function note is in the events view of tab-evidence', evView.includes('این فهرست سابقه است، نه سامانهٔ ایمنی'));
  }
  report('the quick ranges are «این شیفت»، «امروز»، «دیروز»، «۷ روز»، «بازه…», «امروز» pressed',
    JSON.stringify(RANGE_BUTTONS.map(b => b.label)) === JSON.stringify(['این شیفت', 'امروز', 'دیروز', '۷ روز', 'بازه…'])
      && /data-range="today" aria-pressed="true"/.test(evView), JSON.stringify(RANGE_BUTTONS));
  report('the events view has the search, «⬇ خروجی Excel (CSV)» to export.csv, «✍ یادداشت» and «بیشتر…»',
    evView.includes('placeholder="جستجو (فارسی یا انگلیسی)"') && /id="jCsv" href="http:\/\/localhost:8083\/api\/export\.csv\?view=events"/.test(evView)
      && evView.includes('>⬇ خروجی Excel (CSV)</a>') && evView.includes('>✍ یادداشت</button>') && evView.includes('>بیشتر…</button>')
      && evView.includes('maxlength="4000"'));
  // The header: the two chips, hidden until the journal says something.
  const badges = markup.slice(markup.indexOf('<div class="badges">'), markup.indexOf('<!-- Right Controls -->'));
  report('the header has «🛑 N توقف امروز» and «⚠ ثبت سوابق», both hidden until there is something to show',
    /id="jStopChip" hidden onclick="journalOpenStops\(\)"/.test(badges) && badges.includes('توقف امروز</button>')
      && /id="jWarnChip" hidden onclick="journalToggleBanners\(\)"/.test(badges) && badges.includes('⚠ ثبت سوابق'),
    badges.length ? '' : 'no .badges');
  report('a [hidden] chip, banner or view is not displayed whatever its class says (.badge is display:inline-flex)',
    /\.j-badge\[hidden\][^{]*\{\s*display:\s*none\s*!important/.test(html) && /\.j-view\[hidden\]/.test(html) && /\.j-banners\[hidden\]/.test(html));
  report('the banners say that none of them disables a button or stops the machine',
    idInfo.has('jBanners') && idInfo.get('jBanners').hidden && markup.includes('هیچ‌کدام دکمه‌ای را غیرفعال نمی‌کند و هیچ‌کدام دستگاه را متوقف نمی‌کند'));
  report('tab-evidence and the chips carry no motion button (no data-motion), and no button there moves anything',
    !/data-motion/.test(tab) && !/data-motion/.test(badges)
      && [...tab.matchAll(/onclick="([^"]*)"/g)].every(m => /^(journal\w+|evidence\w+|loadEvidence)\(/.test(m[1]) || /^if \(event\.key/.test(m[1])),
    [...tab.matchAll(/onclick="([^"]*)"/g)].map(m => m[1]).filter(s => !/^(journal\w+|evidence\w+|loadEvidence)\(/.test(s)).join(' | '));
  // The photos view is the old evidence card, plus the calibration kind and outcome.
  const photos = tab.slice(tab.indexOf('id="jView-photos"'), tab.indexOf('id="jView-health"'));
  report('«📸 عکس قطعه‌ها» holds the evidence grid with its controls',
    ['evGrid', 'evKind', 'evOutcome', 'evRefdes', 'evNozzle', 'evLimit', 'evStats', 'evEmpty'].every(id => photos.includes(`id="${id}"`))
      && photos.includes("evidenceCapture('bottom')") && photos.includes("evidenceCapture('top')") && photos.includes('evidencePrune()'));
  const kindSel = photos.slice(photos.indexOf('id="evKind"'), photos.indexOf('</select>', photos.indexOf('id="evKind"')));
  const outSel = photos.slice(photos.indexOf('id="evOutcome"'), photos.indexOf('</select>', photos.indexOf('id="evOutcome"')));
  report('the kind and outcome filters offer «کالیبراسیون» (calibration)',
    kindSel.includes('<option value="calibration">کالیبراسیون</option>') && outSel.includes('<option value="calibration">کالیبراسیون</option>'));
  // "Moved unchanged": the photos view's card is the step-8 evidence card line for line, except for
  // the two calibration options. The baseline is scripts/fixtures/evidence_card_step8.html, the tab's
  // inner markup at HEAD before step 9 (a change to the card belongs in that fixture, with a reason).
  {
    const CAL_OPTION = '<option value="calibration">کالیبراسیون</option>';
    const healthCmt = tab.indexOf('<!-- «💾 پشتیبان و سلامت سوابق»');
    const block = tab.slice(tab.indexOf('id="jView-photos"'), healthCmt);
    const inner = block.slice(block.indexOf('>') + 1, block.lastIndexOf('</div>'));
    const lines = s => s.split('\n').map(l => l.replace(/\s+$/, '')).filter(l => l.trim() !== '');
    const baseline = lines(readFileSync(join(ROOT, 'scripts', 'fixtures', 'evidence_card_step8.html'), 'utf8'));
    const got = lines(inner);
    const calLines = got.filter(l => l.trim() === CAL_OPTION);
    const withoutCal = got.filter(l => l.trim() !== CAL_OPTION);
    let firstDiff = '';
    for (let i = 0; i < Math.max(baseline.length, withoutCal.length) && !firstDiff; i++) {
      if (baseline[i] !== withoutCal[i]) firstDiff = `line ${i + 1}: ${JSON.stringify(baseline[i] || '')} vs ${JSON.stringify(withoutCal[i] || '')}`;
    }
    report('«📸 عکس قطعه‌ها» is the step-8 evidence card line for line, with only the two calibration options added',
      calLines.length === 2 && baseline.length > 40 && firstDiff === '' && withoutCal.length === baseline.length, firstDiff || `${calLines.length} calibration options, ${baseline.length} lines`);
  }
  const health = tab.slice(tab.indexOf('id="jView-health"'));
  report('«💾 پشتیبان و سلامت سوابق» has «💾 پشتیبان‌گیری الان», the backup folder and the restore steps',
    health.includes('>💾 پشتیبان‌گیری الان</button>') && health.includes('id="jBackupDir"') && health.includes('بازگرداندن سوابق با دست')
      && (health.match(/<li>/g) || []).length === 4 && health.includes('--rebuild') && health.includes('data\\spool'));
  // The residuals are restated over the chips, over the tab and over the script section.
  const residualWords = ['single-channel E-stop that needs a person', 'EDM', 'guard interlock', 'travel limit', 'racking', 'acknowledge nothing', '106r'];
  const chipAt = badges.indexOf('id="jStopChip"');
  const commentOverChips = badges.slice(badges.lastIndexOf('<!--', chipAt), chipAt);
  const commentOverTab = markup.slice(markup.lastIndexOf('<!--', tabStart), tabStart);
  const sectionHead = section.slice(0, section.indexOf('const JOURNAL_OUTBOX_KEY'));
  const missing = [['chips', commentOverChips], ['tab', commentOverTab], ['script', sectionHead]]
    .map(([n, t]) => [n, residualWords.filter(w => !t.replace(/\n\s*\/\/ ?/g, ' ').replace(/\s+/g, ' ').includes(w))]).filter(x => x[1].length);
  report('the comments over the chips, tab-evidence and the script section restate the standing residuals',
    missing.length === 0, JSON.stringify(missing));
}

// =========================================================================================
// 2. The script section's own rules
// =========================================================================================
{
  // Every value put into HTML goes through esc(): each ${...} is esc(...), JOURNAL, or a name
  // ending in Html that was built that way. The one other is the request path in journalFetch.
  const bad = [];
  for (const m of sectionCode.matchAll(/\$\{([^{}]*(?:\{[^{}]*\}[^{}]*)*)\}/g)) {
    const x = m[1].trim();
    if (/^esc\(/.test(x) && x.endsWith(')')) continue;
    if (x === 'JOURNAL' || /^[A-Za-z_]\w*Html$/.test(x)) continue;
    if (x === 'path' && sectionCode.slice(m.index - 10, m.index) === '${JOURNAL}') continue;
    bad.push(x);
  }
  report('every ${...} in the journal section is esc(...), JOURNAL or an ...Html value built with esc()', bad.length === 0, bad.join(' | '));
  // The section makes no fetch() of its own. Its one request path is journalFetch, which goes through
  // serverFetch into the journal's own registry (journalInflight), always to `${JOURNAL}`: the funnel
  // every request of the page takes, with STOP's registry left out.
  const fetches = [...sectionCode.matchAll(/\bfetch\(/g)].length;
  const sfCalls = [...sectionCode.matchAll(/\bserverFetch\(/g)].length;
  report('the section makes its requests only in journalFetch: serverFetch into journalInflight, always to `${JOURNAL}`',
    fetches === 0 && sfCalls === 1 && /async function journalFetch[\s\S]*?return await serverFetch\(`\$\{JOURNAL\}\$\{path\}`[\s\S]*?\{ registry: journalInflight, signal: timeout\.signal \}/.test(sectionCode)
      && !/inflightFetches/.test(sectionCode),
    `${fetches} fetch(), ${sfCalls} serverFetch()`);
  report('the section disables nothing and touches no motion, ARM or STOP control, and no request of its goes to the server\'s registry',
    !/\.disabled\b|['"]disabled['"]|toggleAttribute|data-motion|btnArm|btn-stop|emergencyStop|toggleArm|abortServerFetches|\bapi\(/.test(sectionCode)
      && !/serverFetch\((?!`\$\{JOURNAL\})/.test(sectionCode),
    (sectionCode.match(/\.disabled\b|['"]disabled['"]|toggleAttribute|data-motion|btnArm|btn-stop|emergencyStop|toggleArm|abortServerFetches|\bapi\(|serverFetch\((?!`\$\{JOURNAL\})/) || [''])[0]);
  report('the section names no machine address and no port of this page\'s server',
    !/192\.168\.|:8080|:1000\b|:2000\b|:6666/.test(sectionCode));
  report('setTab hands the records tab to journalViewShown (the old loadEvidence call now sits in the photos view)',
    /if \(name === 'evidence'\) journalViewShown\(\);/.test(code) && !/if \(name === 'evidence'\) loadEvidence\(\);/.test(code)
      && /jState\.view === 'photos'\) \{\s*loadEvidence\(\);/.test(section));
  report('EV_KIND_FA and EV_OUTCOME_FA have «کالیبراسیون» for calibration',
    /const EV_KIND_FA = \{[\s\S]*?calibration: 'کالیبراسیون'[\s\S]*?\};/.test(code) && /const EV_OUTCOME_FA = \{[^}]*calibration: 'کالیبراسیون'[^}]*\};/.test(code));
}

// =========================================================================================
// 3. Jalali dates (faDateTime)
// =========================================================================================
const P0 = makePage();
await P0.boot();
{
  const t = Date.parse('2026-10-19T00:07:31Z');
  report('faDateTime renders 2026-10-19T00:07:31Z as 1405/07/27 03:37 (Tehran)', P0.page(`faDateTime(${t})`) === '1405/07/27 03:37', P0.page(`faDateTime(${t})`));
  report('...and 1405/07/27 03:37:31 with seconds', P0.page(`faDateTime(${t}, true)`) === '1405/07/27 03:37:31', P0.page(`faDateTime(${t}, true)`));
  report('...and the same by the arithmetic a browser without the Persian calendar uses', P0.page(`faDateTime(${t}, true, true)`) === '1405/07/27 03:37:31', P0.page(`faDateTime(${t}, true, true)`));
  report('this node has the Persian calendar, so the page uses Intl (fa-IR-u-ca-persian, Asia/Tehran)', P0.page('JOURNAL_DTF !== null'));
  const edges = [
    ['2026-10-18T20:30:00Z', '1405/07/27 00:00:00'], ['2026-10-18T20:29:59Z', '1405/07/26 23:59:59'],
    ['2026-03-20T20:29:59Z', '1404/12/29 23:59:59'], ['2026-03-20T20:30:00Z', '1405/01/01 00:00:00'],
    ['2025-03-20T20:30:00Z', '1404/01/01 00:00:00'], ['2024-12-31T23:59:59Z', '1403/10/12 03:29:59'],
  ];
  const got = edges.map(([u]) => [P0.page(`faDateTime(${Date.parse(u)}, true)`), P0.page(`faDateTime(${Date.parse(u)}, true, true)`)]);
  report('Tehran midnight is 00:00 (h23, never 24:00), Nowruz turns the year, both ways',
    edges.every(([, want], i) => got[i][0] === want && got[i][1] === want), JSON.stringify(got));
  report('a value that is no instant shows «—»', P0.page("[faDateTime(null), faDateTime(undefined), faDateTime(''), faDateTime('x'), faDate(NaN)].every(s => s === '—')"));
  const fx = JSON.parse(readFileSync(join(ROOT, 'scripts', 'fixtures', 'jalali.json'), 'utf8'));
  const bad = P0.json(`(${JSON.stringify(fx.dates)}).filter(([g, j]) => { const t = Date.parse(g + 'T08:30:00Z'); return faDate(t) !== j || faDate(t, true) !== j; })`);
  report(`every day of scripts/fixtures/jalali.json (${fx.dates.length}, the fixture journal_store.g2j is tested against) by Intl and by the arithmetic`,
    fx.dates.length > 1000 && bad.length === 0, JSON.stringify(bad.slice(0, 5)));
  report('the day the journal counts in starts at Tehran midnight', P0.page(`journalDayStart(${BASE_NOW})`) === DAY_START
    && P0.page(`journalDayName(${BASE_NOW})`) === '2026-10-19' && P0.page(`journalDayName(${DAY_START - 1})`) === '2026-10-18');
}

// =========================================================================================
// 4. Every Persian text the page needs, against journal_store and journal_service
// =========================================================================================
{
  const pageWarn = P0.json('JOURNAL_WARN_FA');
  const pageRef = P0.json('JOURNAL_REFUSAL_FA');
  if (dump) {
    const codes = dump.warnings.map(w => w.code);
    const lacking = codes.filter(c => typeof pageWarn[c] !== 'string' || !pageWarn[c]);
    report(`every health warning code from journal_store.py --dump-kinds (${codes.length}) has Persian text in the page`, codes.length >= 18 && lacking.length === 0, lacking.join(', '));
    const differ = dump.warnings.filter(w => pageWarn[w.code] !== w.fa).map(w => w.code);
    report('...word for word the store\'s text', differ.length === 0, differ.join(', '));
    const chips = P0.json('JOURNAL_CATEGORIES');
    report(`every event category (${dump.categories.length}) has a chip, with the store\'s text and in its order`,
      JSON.stringify(chips) === JSON.stringify(dump.categories.map(c => [c.category, c.chip_fa])), JSON.stringify(chips.map(c => c[0])));
    const rendered = P0.el('jCats').innerHTML;
    report('the chips are drawn at load, one button per category', dump.categories.every(c => rendered.includes(`data-cat="${c.category}"`) && rendered.includes(c.chip_fa)));
  } else {
    skip('warning codes and categories against --dump-kinds (no Python)');
  }
  if (pyTables) {
    const svc = Object.keys(pyTables.service_warnings);
    report(`journal_service.SERVICE_WARNINGS (${svc.length}) have the page's Persian, word for word`,
      svc.length >= 4 && svc.every(c => pageWarn[c] === pyTables.service_warnings[c]), svc.filter(c => pageWarn[c] !== pyTables.service_warnings[c]).join(', '));
    const reasons = Object.keys(pyTables.refusal_fa);
    report(`journal_service.REFUSAL_FA (${reasons.length} reasons) has the page's Persian, word for word, and nothing more`,
      reasons.length >= 15 && JSON.stringify(Object.keys(pageRef).sort()) === JSON.stringify(reasons.slice().sort())
        && reasons.every(r => pageRef[r] === pyTables.refusal_fa[r]), reasons.filter(r => pageRef[r] !== pyTables.refusal_fa[r]).join(', '));
    // The round trip: the service fills its copy of the text; the page reads the values back.
    const wrong = [];
    for (const [c, f] of Object.entries(pyTables.filled)) {
      const got = P0.page(`journalWarnText(${JSON.stringify({ code: c, fa: f.fa })})`);
      if (got !== f.fa) wrong.push(c);
    }
    report('every service warning, filled with awkward values ($&, brackets, a backslash), reads back to the service\'s text',
      Object.keys(pyTables.filled).length >= 22 && wrong.length === 0, wrong.join(', '));
    report('mirror_missing with reason "unset" shows the mirror_unset text', P0.page(`journalWarnText({ code: 'mirror_missing', reason: 'unset', fa: ${JSON.stringify(pyTables.warnings.mirror_unset)} })`) === pyTables.warnings.mirror_unset);
    report('a text that is not the template (a disk threshold set through the environment) is shown as the service sent it',
      P0.page(`journalWarnText({ code: 'disk_low', fa: ${JSON.stringify(pyTables.disk_low_changed)} })`) === pyTables.disk_low_changed
        && pyTables.disk_low_changed !== pyTables.filled.disk_low.fa);
    report('the page\'s note limits match the service: 4000 characters, nozzle 1..12, feeder 1..80, shifts and +3:30',
      pyTables.note_max === 4000 && P0.page('JOURNAL_SUBJECT_RANGES.nozzle.join()') === pyTables.subject_ranges.nozzle.join()
        && P0.page('JOURNAL_SUBJECT_RANGES.feeder.join()') === pyTables.subject_ranges.feeder.join()
        && JSON.stringify(P0.json('JOURNAL_DEFAULT_SHIFTS.map(s => [s.name, s.start])')) === JSON.stringify(pyTables.default_shifts)
        && P0.page('JOURNAL_TZ_MIN') === pyTables.tz_offset_min,
      JSON.stringify([pyTables.subject_ranges, pyTables.default_shifts, pyTables.tz_offset_min]));
    report('this page\'s origin, http://localhost:8080, is one the service answers', pyTables.allowed_origins.includes('http://localhost:8080'));
  } else {
    skip('SERVICE_WARNINGS, REFUSAL_FA and the round trip (no Python)');
  }
  // A chip's handler gets its code as a JSON string through esc(), so a quote in a code cannot end
  // the JavaScript string inside the attribute (the code is checked against the list when pressed).
  report('a chip\'s onclick passes its code as an escaped JSON string, so a quote in it cannot break the handler',
    P0.page("journalCatHtml(['x\\'y', 'l'])").includes('onclick="journalToggleCat(&quot;x&#39;y&quot;)"')
      && P0.page('journalCatHtml([\'x"y\', \'l\'])').includes('onclick="journalToggleCat(&quot;x\\&quot;y&quot;)"')
      && P0.page("journalCatHtml(['stop', 'l'])").includes('onclick="journalToggleCat(&quot;stop&quot;)"'),
    P0.page("journalCatHtml(['x\\'y', 'l'])"));
  const pageOnly = P0.json('JOURNAL_PAGE_WARNINGS');
  report('every warning only the page raises has Persian that says what clears it («رفع:»)',
    pageOnly.length === 9 && pageOnly.every(c => typeof pageWarn[c] === 'string' && pageWarn[c].includes('رفع:') || c === 'spool_error' || c === 'dropped'),
    pageOnly.filter(c => !(pageWarn[c] || '').includes('رفع:')).join(', '));
  // The disk texts send the operator to a button. It must exist, in the photos view, under the label
  // the text quotes (the first version quoted «پاک‌سازی تصاویر», which no control carries).
  const diskLabel = '🧹 آزادسازی فضا';
  const photosAt = markup.indexOf('id="jView-photos"'), healthAt = markup.indexOf('id="jView-health"');
  const labelAt = markup.indexOf('>' + diskLabel + '</button>');
  report('the disk texts quote the photos view\'s «🧹 آزادسازی فضا» button, which the markup has there',
    pageWarn.disk_low.includes('«' + diskLabel + '»') && pageWarn.disk_critical.includes('«' + diskLabel + '»')
      && labelAt > photosAt && labelAt < healthAt && !markup.includes('پاک‌سازی تصاویر'),
    `label at ${labelAt}, photos ${photosAt}, health ${healthAt}`);
  report('a code the page has no text for is shown as warning_unknown, with the code',
    P0.page("journalWarnText({ code: 'new_code_x' })") === P0.page("journalFill(JOURNAL_WARN_FA.warning_unknown, { 'کد': 'new_code_x' })"));
  report('journalFill puts «نامعلوم» where a value is missing, and takes "$&" literally',
    P0.page("journalFill('a {x} b {y}', { x: '$&$1' })") === 'a $&$1 b نامعلوم');
  // The one banner about the drives says it is the record's, not the drives', whatever the store's
  // text becomes: the parity check above would follow a store that dropped the clause.
  report('previous_session_armed says it is a hint from the record, not a measurement of drive state, and to DISARM before going near',
    typeof pageWarn.previous_session_armed === 'string' && pageWarn.previous_session_armed.includes('نه اندازه‌گیری وضعیت درایو')
      && pageWarn.previous_session_armed.includes('DISARM') && P0.json('JOURNAL_URGENT').includes('previous_session_armed'),
    pageWarn.previous_session_armed);
}

// =========================================================================================
// 5. translateRefusal: how many of the server's literal refusal messages it covers (INFO)
// =========================================================================================
const refusalMessages = (() => {
  const server = readFileSync(join(ROOT, 'webui-server.ps1'), 'utf8').replace(/^\uFEFF/, '');
  const STR0 = /^"((?:[^"`]|`.)*)"/;
  const STRG = /"((?:[^"`]|`.)*)"/g;
  const subst = s => s.replace(/\$\((?:[^()]|\([^()]*\))*\)/g, '1').replace(/\$\{[^}]*\}/g, '1')
    .replace(/\$[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*(?:\[[^\]]*\])?/g, '1').replace(/`"/g, '"').replace(/``/g, '`');
  // scripts/test_journal_store.py's arg_text: the message an argument builds, its other operands as '1'.
  function argText(text) {
    const s = text.replace(/^\s+/, '');
    if (s.startsWith('"')) { const m = STR0.exec(s); return m ? { form: 'literal', text: subst(m[1]) } : null; }
    if (!s.startsWith('(')) return null;
    let depth = 0, i = 0, instr = false;
    for (; i < s.length; i++) {
      const ch = s[i];
      if (instr) { if (ch === '`') i++; else if (ch === '"') instr = false; }
      else if (ch === '"') instr = true;
      else if (ch === '(') depth++;
      else if (ch === ')') { depth--; if (depth === 0) break; }
    }
    const expr = s.slice(1, i);
    const out = [];
    let pos = 0;
    for (const m of expr.matchAll(STRG)) {
      if (expr.slice(pos, m.index).replace(/[ +]/g, '')) out.push('1');
      out.push(subst(m[1]));
      pos = m.index + m[0].length;
    }
    if (!out.length) return null;
    if (expr.slice(pos).replace(/[ +)]/g, '')) out.push('1');
    return { form: 'built', text: out.join('') };
  }
  const out = [];
  for (const line of server.split('\n')) {
    const t = line.replace(/^\s+/, '');
    if (t.startsWith('function ') || t.startsWith('#')) continue;
    for (const m of line.matchAll(/Send-Refusal\s+/g)) {
      const a = argText(line.slice(m.index + m[0].length));
      if (a) out.push(a);
    }
  }
  return out;
})();
{
  const msgs = refusalMessages.map(m => m.text);
  const covered = P0.json(`(${JSON.stringify(msgs)}).map(m => translateRefusal(m) !== m)`);
  const lit = refusalMessages.filter(m => m.form === 'literal');
  const litCovered = refusalMessages.filter((m, i) => m.form === 'literal' && covered[i]).length;
  const n = covered.filter(Boolean).length;
  info(`translateRefusal covers ${n} of ${msgs.length} literal Send-Refusal messages in webui-server.ps1 (${litCovered} of ${lit.length} "..." and ${n - litCovered} of ${msgs.length - lit.length} ("..." + ...) forms; the plan counted 61 of 86 then). The rest show the server's English, with the cause's Persian title above it.`);
  report('the Send-Refusal messages are found (at least 86)', msgs.length >= 86, String(msgs.length));
}

// =========================================================================================
// 6. The outbox: journalPost and journalFlush
// =========================================================================================
{
  const P = makePage();
  P.J.mode = 'down';
  await P.boot();
  report('booting with the service down raises no error in the journal section', P.journalErrors().length === 0, P.journalErrors().map(String).join(' | '));
  report('booting with an empty outbox posts nothing', P.j('/api/note', 'POST').length === 0);

  // «✍ یادداشت» with the service down: kept, with its uid and its time.
  P.el('jNoteText').value = '  نوار فیدر ۱۷ عوض شد  ';
  P.el('jNoteSubject').value = 'feeder:17';
  const uid = P.page('journalNoteSend()');
  await P.settle();
  const ob = P.outbox();
  const item = ob && ob.items[0];
  const posts = P.j('/api/note', 'POST');
  report('a note goes into localStorage smtJournalOutbox with a uid minted once, its text, subject and time',
    !!item && ob.items.length === 1 && item.uid === uid && /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(uid)
      && item.path === '/api/note' && JSON.stringify(item.body) === JSON.stringify({ text: 'نوار فیدر ۱۷ عوض شد', subject: 'feeder:17', uid, t_ms: BASE_NOW }),
    JSON.stringify(ob));
  report('...is posted at once, as JSON, to the journal service and nowhere else',
    posts.length === 1 && posts[0].url === 'http://localhost:8083/api/note' && posts[0].headers['Content-Type'] === 'application/json'
      && posts[0].body === JSON.stringify(item.body), JSON.stringify(posts.map(p => [p.url, p.headers, p.body])));
  report('...and kept after a failed post, with the try counted and why', item && item.tries === 1 && item.last_error === 'Failed to fetch', JSON.stringify(item));
  report('the form is emptied and says the note is queued', P.el('jNoteText').value === '' && P.el('jNoteStatus').textContent === P.page('JOURNAL_MSG_FA.note_queued'));

  // Retried every 30 s with the same uid and the same body.
  const n0 = P.j('/api/note', 'POST').length;
  await P.advance(90_000);
  const retries = P.j('/api/note', 'POST').slice(n0);
  report('the outbox is retried every 30 s while the service is down (3 tries in 90 s), each with the same uid and body',
    retries.length === 3 && retries.every(r => r.body === posts[0].body), `${retries.length} tries`);
  report('...and the item is kept, with its tries counted', P.outbox().items.length === 1 && P.outbox().items[0].tries === 4, JSON.stringify(P.outbox().items[0]));

  // The service comes back: a 503 keeps it, the next 200 removes it.
  P.J.mode = 'up';
  P.J.postAnswers.push({ status: 503, body: { ok: false, reason: 'spool_error', error: 'disk full' } });
  await P.advance(10_000);   // the 10 s poll reads /api/health, then flushes what waits
  report('a 503 keeps the item, with "HTTP 503 spool_error" as its last error',
    P.outbox().items.length === 1 && P.outbox().items[0].last_error === 'HTTP 503 spool_error', JSON.stringify(P.outbox().items));
  await P.advance(10_000);
  const all = P.J.posts.filter(p => p.path === '/api/note');
  report('the outbox retries until 200, then removes the item', P.outbox().items.length === 0 && all.length === 2 && all[1].answer === 200
    && all.every(p => p.raw === posts[0].body), JSON.stringify(all.map(p => p.answer)));

  // A permanent 4xx: set aside and counted, never retried.
  P.J.postAnswers.push({ status: 400, body: { ok: false, reason: 'bad_request', fa: 'x', error: 'text must be 1..4000 characters' } });
  const badUid = P.page("journalPost('/api/note', { text: '' })");
  await P.settle();
  let o = P.outbox();
  report('a 400 bad_request drops the item and counts it, with its reason',
    o.items.length === 0 && o.dropped.refused === 1 && o.dropped.last_refused.reason === 'bad_request' && o.dropped.last_refused.status === 400
      && o.dropped.last_refused.uid === badUid && o.dropped.last_refused.error === 'text must be 1..4000 characters', JSON.stringify(o.dropped));
  const nb = P.J.posts.length;
  await P.advance(60_000);
  report('...and it is never posted again', P.J.posts.length === nb, `${P.J.posts.length - nb} more`);
  report('...and «⚠ ثبت سوابق» shows it, with why and what clears it',
    P.warnCodes().includes('outbox_refused') && P.el('jWarnChip').hidden === false
      && P.el('jBannerList').innerHTML.includes(P.page("esc(journalFill(JOURNAL_WARN_FA.outbox_refused, { n: '1', 'علت': 'bad_request: text must be 1..4000 characters' }))")),
    JSON.stringify(P.warnCodes()));
  for (const [st, permanent] of [[409, true], [404, true], [413, true], [408, false], [429, false], [500, false], [503, false]]) {
    P.J.postAnswers.push({ status: st, body: { ok: false, reason: 'x', error: 'e' } });
    const before = P.outbox();
    P.page(`journalPost('/api/note', { uid: 'st-${st}', text: 'n' })`);
    await P.settle();
    const after = P.outbox();
    const kept = after.items.some(i => i.uid === `st-${st}`);
    report(`HTTP ${st} is ${permanent ? 'permanent: dropped and counted' : 'not permanent: kept for the next try'}`,
      permanent ? (!kept && after.dropped.refused === before.dropped.refused + 1) : (kept && after.dropped.refused === before.dropped.refused));
    if (!permanent) {   // let it go, so the next case starts empty
      await P.page('journalFlush()');
      await P.settle();
    }
  }
  P.page('journalOutboxClearCounts()');
  await P.settle();
  report('«صفر کردن شمارش» clears the counts, and their warning goes', P.outbox().dropped.refused === 0 && !P.warnCodes().includes('outbox_refused'));

  // One uid is one item: queued twice, it is one item; delivered twice, the service makes it one row.
  P.J.mode = 'down';
  P.page("journalPost('/api/note', { uid: 'same-uid', text: 'یک' }); journalPost('/api/note', { uid: 'same-uid', text: 'یک' })");
  await P.settle();
  report('a uid already waiting is not queued twice', P.outbox().items.filter(i => i.uid === 'same-uid').length === 1);
  const u1 = P.page("journalPost('/api/note', { text: 'a' })"), u2 = P.page("journalPost('/api/note', { text: 'b' })");
  report('every event gets a uid of its own', u1 !== u2 && u1.length === 36 && u2.length === 36);

  // A single 5xx moves on to the next item; three in a row end the pass.
  P.storage.delete('smtJournalOutbox');
  P.page("for (const u of ['a1', 'a2', 'a3', 'a4', 'a5']) journalPost('/api/note', { uid: u, text: u })");
  await P.settle();
  P.J.mode = 'up';
  P.J.postAnswers.push(500, 500, 500, 500, 500);
  const pn = P.J.posts.length;
  await P.page('journalFlush()');
  await P.settle();
  report('three 5xx answers in a row end a pass (the service is struggling): 3 of 5 tried',
    P.J.posts.length - pn === 3 && JSON.stringify(P.outbox().items.map(i => i.tries)) === '[2,1,1,0,0]', `${P.J.posts.length - pn} tried, tries ${JSON.stringify(P.outbox().items.map(i => i.tries))}`);
  P.J.postAnswers.length = 0;
  P.J.postAnswers.push(503, 200, 200, 200, 200);
  await P.page('journalFlush()');
  await P.settle();
  report('one 5xx does not hold the others back: the rest go in the same pass, the failed one stays',
    P.outbox().items.length === 1 && P.outbox().items[0].uid === 'a1', JSON.stringify(P.outbox().items.map(i => i.uid)));
  await P.page('journalFlush()');
  await P.settle();

  // Only one flush at a time.
  P.J.hangPaths.add('/api/note');
  P.page("journalPost('/api/note', { uid: 'h1', text: 'x' })");
  await P.settle();
  const sameFlush = P.page('journalFlush() === journalFlush()');
  P.page('journalFlush(); journalFlush()');
  await P.settle();
  const inFlight = P.requests.filter(r => r.pathname === '/api/note' && r.state === 'sent').length;
  report('only one flush runs at a time: a second call gets the running one, one POST in flight', sameFlush === true && inFlight === 1, `${inFlight} in flight`);
  await P.advance(8000);
  report('a POST that hangs is given up after 8 s, and the item kept', P.requests.filter(r => r.pathname === '/api/note' && r.state === 'aborted').length === 1
    && P.outbox().items.some(i => i.uid === 'h1' && /abort/i.test(i.last_error)), JSON.stringify(P.outbox().items));
  P.J.hangPaths.clear();

  // The cap: 500, the oldest dropped and counted.
  P.storage.delete('smtJournalOutbox');
  P.J.mode = 'down';
  P.page("for (let i = 0; i < 510; i++) journalPost('/api/note', { uid: 'cap-' + i, text: 'n' + i })");
  await P.settle();
  o = P.outbox();
  report('the outbox keeps at most 500 items: the 10 oldest are dropped and counted',
    o.items.length === 500 && o.dropped.cap === 10 && o.items[0].uid === 'cap-10' && o.items[499].uid === 'cap-509', `${o.items.length} items, ${o.dropped.cap} dropped`);
  report('...and the banner says so, in red', P.warnCodes().includes('outbox_dropped')
    && P.el('jBannerList').innerHTML.includes('class="j-banner j-urgent" data-code="outbox_dropped"')
    && P.el('jBannerList').innerHTML.includes(P.page("esc(journalFill(JOURNAL_WARN_FA.outbox_dropped, { n: '10' }))")));

  // Retried on load: another page (a reload) with the same storage posts them at once.
  const stored = P.outbox();
  const Q = makePage({ storage: P.storage });
  await Q.boot();
  const qPosts = Q.J.posts.filter(p => p.path === '/api/note');
  report('the outbox is retried on load: a reloaded page posts what waits at once, oldest first, with the stored uid and body',
    qPosts.length === 500 && qPosts[0].raw === JSON.stringify(stored.items[0].body) && qPosts[499].body.uid === 'cap-509' && Q.outbox().items.length === 0,
    `${qPosts.length} posted, ${Q.outbox().items.length} left`);
  report('...and the dropped count survives the reload until it is cleared', Q.outbox().dropped.cap === 10 && Q.warnCodes().includes('outbox_dropped'));

  // Storage that throws: the outbox lives in memory, and the page says so.
  const S = makePage({ storageThrows: true });
  S.J.mode = 'down';
  await S.boot();
  S.el('jNoteText').value = 'یادداشت بی حافظه';
  const su = S.page('journalNoteSend()');
  await S.settle();
  report('without localStorage a note is still kept (in memory), and storage_unavailable is shown',
    typeof su === 'string' && S.page('jState.outboxMem.items.length') === 1 && S.warnCodes().includes('storage_unavailable')
      && S.el('jWarnChip').hidden === false, JSON.stringify(S.warnCodes()));
  S.J.mode = 'up';
  await S.advance(10_000);
  report('...and delivered when the service answers', S.J.posts.some(p => p.body && p.body.uid === su) && S.page('jState.outboxMem.items.length') === 0);
  report('no error from the journal section when storage throws', S.journalErrors().length === 0, S.journalErrors().map(String).join(' | '));

  // An outbox that is not JSON is kept aside, never thrown away.
  const U = makePage({ storage: new Map([['smtJournalOutbox', '{"v":1,"items":[{"uid":']]) });
  await U.boot();
  report('an outbox that is not JSON is kept aside under smtJournalOutbox.unreadable', U.storage.get('smtJournalOutbox.unreadable') === '{"v":1,"items":[{"uid":');

  // A uid without crypto.randomUUID.
  const N = makePage({ crypto: false });
  await N.boot();
  const nu = N.json("[journalUid(), journalUid()]");
  report('without crypto a uid is still unique and short enough for the service', nu[0] !== nu[1] && nu.every(u => u.length >= 20 && u.length <= 128), JSON.stringify(nu));

  // The note form's own checks.
  P.el('jNoteText').value = '   ';
  report('an empty note is refused by the form, and nothing is queued', P.page('journalNoteSend()') === null && P.el('jNoteStatus').textContent === P.page('JOURNAL_MSG_FA.note_empty'));
  P.el('jNoteText').value = 'x'.repeat(4001);
  report('a note over 4000 characters is refused by the form', P.page('journalNoteSend()') === null && P.el('jNoteStatus').textContent === P.page('JOURNAL_MSG_FA.note_long'));
  const subjects = { 'nozzle:3': true, 'nozzle:12': true, 'nozzle:13': false, 'nozzle:0': false, 'feeder:80': true, 'feeder:81': false, 'feeder:x': false, machine: true, 'Nozzle:3': false, 'nozzle:': false };
  const subjGot = Object.fromEntries(Object.keys(subjects).map(s => [s, P.page(`journalSubjectOk(${JSON.stringify(s)})`)]));
  report('«دربارهٔ» takes nozzle:1..12, feeder:1..80 or a plain name, as the service does', JSON.stringify(subjGot) === JSON.stringify(subjects), JSON.stringify(subjGot));
  P.el('jNoteText').value = 'x';
  P.el('jNoteSubject').value = 'nozzle:13';
  report('...and a bad one is refused before anything is queued', P.page('journalNoteSend()') === null && P.el('jNoteStatus').textContent === P.page('JOURNAL_MSG_FA.note_subject'));
  report('no error from the journal section in the outbox tests', P.journalErrors().length === 0 && Q.journalErrors().length === 0, P.journalErrors().concat(Q.journalErrors()).map(String).join(' | '));
}

// =========================================================================================
// 7. The header: «🛑 N توقف امروز», «⚠ ثبت سوابق» and the banners
// =========================================================================================
{
  const P = makePage();
  await P.boot();
  report('all well: «⚠ ثبت سوابق» and its banners stay hidden', P.el('jWarnChip').hidden === true && P.el('jBanners').hidden === true, JSON.stringify(P.warnCodes()));
  report('«🛑 N توقف امروز» shows the summary\'s stops', P.el('jStopChip').hidden === false && P.el('jStopN').textContent === '3'
    && P.el('jStopChip').title === P.page("journalFill(JOURNAL_MSG_FA.stop_title, { n: '3' })"));
  report('the journal reads /api/health, /api/kinds and /api/events/summary at load, from localhost:8083',
    P.j('/api/health').length === 1 && P.j('/api/kinds').length === 1 && P.j('/api/events/summary').length === 1);

  // The server's journal block reports an error.
  P.server.state.journal = { state: 'error', error: 'the spool file could not be written: disk full', queued: 3, dropped: 0, written: 12, spool: '', boot: 'B1' };
  await P.advance(10_000);
  const spoolText = P.page("esc(journalFill(JOURNAL_WARN_FA.spool_error, { 'علت': 'the spool file could not be written: disk full' }))");
  report('a journal error in the server\'s status shows «⚠ ثبت سوابق» and opens the banners with why and what clears it',
    P.el('jWarnChip').hidden === false && P.el('jWarnN').textContent === '(1)' && P.el('jBanners').hidden === false
      && P.el('jBannerList').innerHTML.includes(spoolText) && P.el('jBannerList').innerHTML.includes('j-urgent'));
  report('...read from the status this page already polls: no journal request goes to this page\'s server',
    P.requests.filter(r => r.origin === 'localhost:8080' && /^\/api\/(health|kinds|events|note|backup|export|page-event|measurements)/.test(r.pathname)).length === 0);
  P.page('journalCloseBanners()');
  await P.settle();
  report('«بستن» closes the banners and keeps the chip', P.el('jBanners').hidden === true && P.el('jWarnChip').hidden === false
    && JSON.parse(P.storage.get('smtJournalBannersClosed')).includes('spool_error'));
  await P.advance(10_000);
  report('...and the same warning does not open them again', P.el('jBanners').hidden === true);
  P.J.health.warnings = [{ code: 'previous_session_armed', fa: P.page('JOURNAL_WARN_FA.previous_session_armed') }];
  await P.advance(10_000);
  report('a new warning opens them again, previous_session_armed in red',
    P.el('jBanners').hidden === false && P.el('jWarnN').textContent === '(2)'
      && P.el('jBannerList').innerHTML.includes('class="j-banner j-urgent" data-code="previous_session_armed"'));
  P.page('journalToggleBanners()');
  await P.settle();
  report('the chip toggles the banners', P.el('jBanners').hidden === true && P.el('jWarnChip').getAttribute('aria-expanded') === 'false');
  P.page('journalToggleBanners()');
  await P.settle();
  report('...both ways', P.el('jBanners').hidden === false && P.el('jWarnChip').getAttribute('aria-expanded') === 'true');
  P.page('journalCloseBanners()');
  P.server.state.journal = { state: 'ok', error: '', queued: 0, dropped: 0, written: 20, spool: 'x', boot: 'B1' };
  await P.advance(10_000);
  report('a closed warning that clears is forgotten', !JSON.parse(P.storage.get('smtJournalBannersClosed')).includes('spool_error'));
  P.server.state.journal = { state: 'error', error: 'again', queued: 0, dropped: 0, written: 20, spool: 'x', boot: 'B1' };
  await P.advance(10_000);
  report('...so that it opens the banners when it comes back', P.el('jBanners').hidden === false);
  P.page('journalCloseBanners()');
  P.server.state.journal = { state: 'ok', error: '', queued: 0, dropped: 0, written: 20, spool: 'x', boot: 'B1' };
  P.J.health.warnings = [];
  await P.advance(10_000);
  report('everything well again: the chip goes', P.el('jWarnChip').hidden === true && P.el('jBanners').hidden === true);
  // A journal that was never set up (state off) has its own warning. It is NOT spool_error: that text
  // promises up to 20,000 events kept in memory, and with the journal off nothing is kept at all.
  P.server.state.journal = { state: 'off', error: 'the journal was not set up', queued: 0, dropped: 0, written: 0, spool: '', boot: '' };
  await P.advance(10_000);
  report('a journal never set up (state off) shows «⚠ ثبت سوابق» as journal_not_set_up, urgent, and not as spool_error',
    P.warnCodes().join() === 'journal_not_set_up' && P.el('jWarnChip').hidden === false
      && P.el('jBannerList').innerHTML.includes(P.page('esc(JOURNAL_WARN_FA.journal_not_set_up)'))
      && P.el('jBannerList').innerHTML.includes('class="j-banner j-urgent" data-code="journal_not_set_up"'),
    JSON.stringify(P.warnCodes()));
  report('...its text says events, stops included, are not recorded, and promises no memory it does not keep',
    P.page('JOURNAL_WARN_FA.journal_not_set_up').includes('توقف‌ها، ثبت نمی‌شوند') && !P.page('JOURNAL_WARN_FA.journal_not_set_up').includes('۲۰٬۰۰۰')
      && !P.page('JOURNAL_WARN_FA.journal_not_set_up').includes('حافظه'));
  P.server.state.journal = { state: 'ok', error: '', queued: 0, dropped: 0, written: 20, spool: 'x', boot: 'B1' };
  await P.advance(10_000);
  report('...and it goes when the journal is set up', !P.warnCodes().includes('journal_not_set_up') && !P.warnCodes().includes('spool_error'));
  // The stop chip shows only what the summary gave: zero is a count, a failed read hides it.
  P.J.summary = { stops: 0, stops_by_cause: [], stop_requests: 0 };
  await P.advance(10_000);
  report('«🛑 N توقف امروز» shows 0 when today has no stops (a count, not a missing summary)',
    P.el('jStopChip').hidden === false && P.el('jStopN').textContent === '0');
  P.J.override = r => (r.pathname === '/api/events/summary' ? { status: 500, body: { ok: false, reason: 'internal_error', error: 'boom' } } : undefined);
  await P.advance(10_000);
  report('a failed summary read hides the stop chip, and the health reading is unaffected',
    P.el('jStopChip').hidden === true && P.warnCodes().length === 0);
  P.J.override = null;
  P.J.summary = { stops: 3, stops_by_cause: [], stop_requests: 1 };
  await P.advance(10_000);
  report('...and it comes back with the count when the summary reads again', P.el('jStopChip').hidden === false && P.el('jStopN').textContent === '3');
  report('the stop chip\'s click opens today\'s stops (journalOpenStops), as its markup says',
    /id="jStopChip"[^>]*onclick="journalOpenStops\(\)"/.test(markup) || /onclick="journalOpenStops\(\)"[^>]*id="jStopChip"/.test(markup));

  // Drops, dated from the server's log.gap lines.
  const gapFrom = BASE_NOW - 600000, gapTo = BASE_NOW - 540000;
  P.J.events.push(ev(500, gapTo, 'log.gap', { boot: 'B1', src: 'ps', data: { dropped: 7, from_ms: gapFrom, to_ms: gapTo } }));
  P.server.state.journal = { state: 'ok', error: '', queued: 0, dropped: 7, written: 20, spool: 'x', boot: 'B1' };
  const g0 = P.requests.filter(r => r.pathname === '/api/events' && r.query.get('kind') === 'log.gap').length;
  await P.advance(10_000);
  const dropText = P.page(`esc(journalFill(JOURNAL_WARN_FA.dropped, { n: '7', 'از': faDateTime(${gapFrom}, true), 'تا': faDateTime(${gapTo}, true) }))`);
  report('dropped events show with their count and the dates of the server\'s log.gap lines',
    P.el('jBannerList').innerHTML.includes(dropText), P.el('jBannerList').innerHTML.slice(0, 300));
  await P.advance(10_000);
  report('...asked once, not at every poll', P.requests.filter(r => r.pathname === '/api/events' && r.query.get('kind') === 'log.gap').length - g0 === 1);
  P.server.state.journal = { state: 'ok', error: '', queued: 0, dropped: 9, written: 20, spool: 'x', boot: 'B2' };
  await P.advance(10_000);
  report('drops of a session with no log.gap line yet show «نامعلوم» for the dates',
    P.el('jBannerList').innerHTML.includes(P.page("esc(journalFill(JOURNAL_WARN_FA.dropped, { n: '9' }))")));
  P.server.state.journal = { state: 'ok', error: '', queued: 0, dropped: 0, written: 20, spool: 'x', boot: 'B2' };

  // The service down, or answering something that is not its health.
  P.J.mode = 'down';
  await P.advance(10_000);
  report('a health request that fails shows journal_down, and the stop chip goes (no summary)',
    P.warnCodes().join() === 'journal_down' && P.el('jStopChip').hidden === true && P.el('jBanners').hidden === false
      && P.el('jBannerList').innerHTML.includes(P.page('esc(JOURNAL_WARN_FA.journal_down)')));
  P.J.mode = 'up';
  P.J.override = r => (r.pathname === '/api/health' ? { status: 500, body: { ok: false, reason: 'internal_error', error: 'boom' } } : undefined);
  await P.advance(10_000);
  report('a health answer that is not the report shows health_refused with its status and reason',
    P.warnCodes().join() === 'health_refused' && P.el('jBannerList').innerHTML.includes(P.page("esc(journalFill(JOURNAL_WARN_FA.health_refused, { 'علت': 'HTTP 500 internal_error' }))")));
  P.J.override = null;
  P.J.health.warnings = [{ code: 'mirror_missing', reason: 'unset', fa: P.page('JOURNAL_WARN_FA.mirror_unset') }, { code: 'brand_new', fa: 'x' }];
  await P.advance(10_000);
  report('a health warning shows its Persian; one the page has no text for shows its code',
    JSON.stringify(P.warnCodes()) === JSON.stringify(['mirror_missing', 'brand_new']) && P.el('jBannerList').innerHTML.includes(P.page('esc(JOURNAL_WARN_FA.mirror_unset)'))
      && P.el('jBannerList').innerHTML.includes(P.page("esc(journalFill(JOURNAL_WARN_FA.warning_unknown, { 'کد': 'brand_new' }))")));
  P.J.health.warnings = [{ code: '<img src=x onerror=alert(1)>', fa: '<b>x</b>' }];
  await P.advance(10_000);
  report('a warning code with markup in it is shown escaped', !P.el('jBannerList').innerHTML.includes('<img') && P.el('jBannerList').innerHTML.includes('&lt;img src=x onerror=alert(1)&gt;'));
  P.J.health.warnings = [];
  await P.advance(10_000);

  // Every 10 s while visible, never while hidden.
  const h0 = P.j('/api/health').length;
  await P.advance(30_000);
  const h1 = P.j('/api/health').length;
  await P.visible(false);
  await P.advance(30_000);
  const h2 = P.j('/api/health').length;
  await P.visible(true);
  const h3 = P.j('/api/health').length;
  report('the header reads /api/health every 10 s while the page is visible (3 in 30 s), none while hidden, and at once when shown again',
    h1 - h0 === 3 && h2 === h1 && h3 === h2 + 1, `${h1 - h0}, ${h2 - h1}, ${h3 - h2}`);
  P.J.hangPaths.add('/api/health');
  let maxHealth = 0;
  P.onStep = () => { maxHealth = Math.max(maxHealth, P.j('/api/health').filter(r => r.state === 'sent').length); };
  await P.advance(40_000);
  P.onStep = null;
  P.J.hangPaths.clear();
  report('a health request that hangs is given up after 8 s and never has a second beside it', maxHealth === 1
    && P.j('/api/health').filter(r => r.state === 'aborted').length >= 3, `max ${maxHealth} in flight`);
  await P.advance(10_000);

  // The stop chip opens today's stops.
  const e0 = P.j('/api/events').length;
  P.page('journalOpenStops()');
  await P.settle();
  const opened = P.j('/api/events').slice(e0).filter(r => !r.query.get('kind'));
  report('«🛑 N توقف امروز» opens tab 9 on «📒 رویدادها» with the stop chip and today, in one request',
    P.page('currentActiveTab') === 'evidence' && P.page('jState.view') === 'events' && JSON.stringify(P.json('[...jState.cats]')) === '["stop"]'
      && P.page('jState.range') === 'today' && opened.length === 1 && JSON.stringify(opened[0].query.getAll('cat')) === '["stop"]'
      && opened[0].query.get('from_ms') === String(DAY_START) && opened[0].query.get('to_ms') === null,
    `${opened.length} requests: ${opened.map(r => r.path).join(' ')}`);
  report('...the events panel shown and its button pressed', P.el('jView-events').hidden === false && P.el('jView-health').hidden === true
    && P.el('jViews').__buttons.every(b => b.getAttribute('aria-pressed') === String(b.dataset.jview === 'events')));
  report('no error from the journal section in the header tests', P.journalErrors().length === 0, P.journalErrors().map(String).join(' | '));
}

// =========================================================================================
// 8. «📒 رویدادها»
// =========================================================================================
// A refusal the page translates, from the server's own messages.
const translatedRefusal = (() => {
  for (const m of refusalMessages) {
    const t = P0.page(`translateRefusal(${JSON.stringify(m.text)})`);
    if (t !== m.text && t.endsWith('\n(' + m.text + ')') && m.text.length > 20) return m.text;
  }
  return null;
})();
{
  const P = makePage();
  const T = BASE_NOW;
  P.J.events.push(
    ev(101, T - 50_000, 'stop.software', { msg: 'SOFTWARE STOP: operator' }),
    ev(102, T - 49_000, 'safe_state', { cause: 'software_stop', msg: 'Software STOP' }),
    ev(103, T - 120_000, 'refusal', { cause: 'soft_limit', msg: translatedRefusal || 'x' }),
    ev(104, T - 30_000, 'note', { title_fa: undefined, src: 'page', boot: 'u-104', msg: '<img src=x onerror=alert(1)> نوار', subject: 'feeder:17', data: { k: '<script>' } }),
    ev(105, T - 10_000, 'zmc.connect_failed', { msg: 'No connection to the ZMC' }),
    ev(106, T - 5_000, 'x.unknown', { category: 'system', severity: 'info', title_fa: 'عنوان ناشناس' }),
    ev(107, T - 4_000, 'y.unknown', { category: 'system', severity: 'info', title_fa: null }),
    ev(90, T - 105_000, 'arm', { msg: 'Armed' }),
    ev(91, DAY_START - 1000, 'note', { msg: 'yesterday' }),
  );
  await P.boot();
  const e0 = P.j('/api/events').length;
  P.el('tabBtnEvidence').click();
  await P.settle();
  const first = P.j('/api/events').slice(e0);
  report('opening tab 9 loads today\'s events once: from Tehran midnight, no end, 100 a page',
    first.length === 1 && first[0].query.get('from_ms') === String(DAY_START) && first[0].query.get('to_ms') === null && first[0].query.get('limit') === '100'
      && first[0].query.getAll('cat').length === 0, first.map(r => r.path).join(' '));
  const list = P.el('jList').innerHTML;
  const order = [107, 106, 105, 104, 102, 101, 90, 103].map(id => list.indexOf(`data-id="${id}"`));
  report('rows are newest first, today only', order.every((x, i) => x >= 0 && (i === 0 || x > order[i - 1])) && !list.includes('data-id="91"'), JSON.stringify(order));
  report('each row shows its Jalali date and Tehran time', [101, 102, 103, 104, 105].every(id => list.includes(P.page(`esc(faDateTime(${P.J.events.find(e => e.id === id).t_ms}, true))`))));
  if (dump) {
    report('titles come from GET /api/kinds; causes have their Persian title', list.includes(`<b>${P.page(`esc(${JSON.stringify(KIND.note.title_fa)})`)}</b>`)
      && list.includes(P.page(`esc(${JSON.stringify(CAUSE.software_stop.title_fa)})`)) && list.includes('<b>عنوان ناشناس</b>') && list.includes('<b>y.unknown</b>'));
  }
  const rowOf = id => { const a = list.indexOf(`data-id="${id}"`); const b = list.indexOf('<div class="j-row', a + 1); return list.slice(list.lastIndexOf('<div class="j-row', a), b < 0 ? list.length : b); };
  report('stops are red (j-stop) and have «۶۰ ثانیهٔ قبل»; refusals are amber (j-refusal); warnings are marked',
    rowOf(101).startsWith('<div class="j-row j-stop"') && rowOf(102).startsWith('<div class="j-row j-stop"') && rowOf(103).startsWith('<div class="j-row j-refusal"')
      && rowOf(105).startsWith('<div class="j-row j-warning"') && (list.match(/journalShowBefore\(/g) || []).length === 2
      && rowOf(101).includes('>۶۰ ثانیهٔ قبل</button>') && !rowOf(103).includes('journalShowBefore('));
  if (translatedRefusal) {
    const fa = P.page(`translateRefusal(${JSON.stringify(translatedRefusal)})`).slice(0, -('\n(' + translatedRefusal + ')').length);
    report('a refusal shows translateRefusal\'s Persian, with the server\'s text small underneath',
      rowOf(103).includes(`<div class="j-fa">${P.page(`esc(${JSON.stringify(fa)})`)}</div>`) && rowOf(103).includes(`<span class="j-srv">${P.page(`esc(${JSON.stringify(translatedRefusal)})`)}</span>`),
      rowOf(103).slice(0, 400));
  } else {
    report('a translated refusal message was found among the server\'s', false);
  }
  report('a message with markup is shown escaped, never as markup', !list.includes('<img') && list.includes('&lt;img src=x onerror=alert(1)&gt; نوار') && list.includes('feeder:17'));
  report('the status line counts what is shown', P.el('jStatus').textContent === P.page("journalFill(JOURNAL_MSG_FA.all, { n: '8' })"), P.el('jStatus').textContent);
  report('the range is spelled out in Tehran time', P.el('jRangeText').textContent === P.page(`journalFill(JOURNAL_MSG_FA.range_from, { 'از': faDateTime(${DAY_START}) })`), P.el('jRangeText').textContent);

  P.page('journalToggleDetails(104)');
  let row = P.el('jList').innerHTML;
  report('«جزئیات» opens the row\'s data, escaped', row.includes('<pre>') && row.includes('&lt;script&gt;') && !row.includes('<script>'));
  P.page('journalToggleDetails(104)');
  report('...and closes it', !P.el('jList').innerHTML.includes('<pre>'));

  // «۶۰ ثانیهٔ قبل»: everything of the minute up to the stop, whatever the filters.
  P.page("journalToggleCat('stop')");
  await P.settle();
  const b0 = P.j('/api/events').length;
  P.page('journalShowBefore(102)');
  await P.settle();
  const bReq = P.j('/api/events').slice(b0);
  const t102 = T - 49_000;
  report('«۶۰ ثانیهٔ قبل» asks for the 60 s up to and including the stop, every category, 500 at most',
    bReq.length === 1 && bReq[0].query.get('from_ms') === String(t102 - 60000) && bReq[0].query.get('to_ms') === String(t102 + 1)
      && bReq[0].query.get('limit') === '500' && bReq[0].query.getAll('cat').length === 0 && bReq[0].query.get('q') === null, bReq.map(r => r.path).join(' '));
  row = P.el('jList').innerHTML;
  const bef = row.slice(row.indexOf('<div class="j-before">'));
  const at = t => bef.indexOf(P.page(`esc(faDateTime(${t}, true))`));
  report('...and lists them oldest first, from every category, the stop itself marked',
    at(T - 105_000) >= 0 && at(T - 105_000) < at(T - 50_000) && at(T - 50_000) < at(T - 49_000) && at(T - 120_000) < 0
      && bef.includes('<div class="j-before-row j-self">'), bef.slice(0, 300));
  P.page('journalShowBefore(102)');
  await P.settle();
  report('...and closes again without a request', P.j('/api/events').length === b0 + 1 && !P.el('jList').innerHTML.includes('j-before'));

  // Chips: repeated cat parameters, in the list and in the CSV link.
  const c0 = P.j('/api/events').length;
  P.page("journalToggleCat('refusal')");
  await P.settle();
  const cReq = P.j('/api/events').slice(c0);
  report('two chips ask for both categories (cat repeated)', cReq.length === 1 && JSON.stringify(cReq[0].query.getAll('cat')) === '["stop","refusal"]',
    cReq.map(r => r.path).join(' '));
  const href = new URL(P.el('jCsv').href);
  report('«⬇ خروجی Excel (CSV)» links export.csv with the same range and filters',
    href.origin === 'http://localhost:8083' && href.pathname === '/api/export.csv' && href.searchParams.get('view') === 'events'
      && href.searchParams.get('from_ms') === String(DAY_START) && JSON.stringify(href.searchParams.getAll('cat')) === '["stop","refusal"]'
      && !href.searchParams.has('limit'), P.el('jCsv').href);
  const chipsHtml = P.el('jCats').innerHTML;
  report('the pressed chips show as pressed', chipsHtml.includes('data-cat="stop" aria-pressed="true"') && chipsHtml.includes('data-cat="refusal" aria-pressed="true"')
    && chipsHtml.includes('data-cat="note" aria-pressed="false"'));
  const u0 = P.j('/api/events').length;
  P.page("journalToggleCat('nonsense')");
  await P.settle();
  report('a category the journal does not have is ignored', P.j('/api/events').length === u0);
  P.page("journalToggleCat('stop'); journalToggleCat('refusal')");
  await P.settle();

  // Search, debounced.
  const s0 = P.j('/api/events').length;
  P.el('jQ').value = 'نازل ۳';
  P.page('journalSearchChanged()');
  await P.advance(100);
  P.page('journalSearchChanged()');
  await P.advance(100);
  P.page('journalSearchChanged()');
  await P.advance(300);
  const withQ = () => P.j('/api/events').slice(s0).filter(r => r.query.get('q') !== null);
  const sMid = withQ().length;
  await P.advance(200);
  const sReq = withQ();
  report('typing in «جستجو» asks once, 400 ms after the last key', sMid === 0 && sReq.length === 1 && sReq[0].query.get('q') === 'نازل ۳', `${sMid}, ${sReq.length} requests`);
  P.el('jQ').value = 'y'.repeat(300);
  P.page('journalSearchNow()');
  await P.settle();
  report('the search is cut to 200 characters, as the service allows', P.j('/api/events').slice(-1)[0].query.get('q').length === 200);
  P.el('jQ').value = '';
  P.page('journalSearchNow()');
  await P.settle();

  // Quick ranges.
  const lastQ = () => P.j('/api/events').slice(-1)[0].query;
  P.page("journalSetRange('yesterday')");
  await P.settle();
  report('«دیروز» is yesterday, Tehran midnight to midnight', lastQ().get('from_ms') === String(DAY_START - DAY) && lastQ().get('to_ms') === String(DAY_START));
  P.page("journalSetRange('7d')");
  await P.settle();
  report('«۷ روز» is today and the six days before', lastQ().get('from_ms') === String(DAY_START - 6 * DAY) && lastQ().get('to_ms') === null);
  P.page("journalSetRange('shift')");
  await P.settle();
  await P.settle();
  report('«این شیفت» is the shift now (the service\'s shifts: A from 07:00 at 11:30)', lastQ().get('from_ms') === String(DAY_START + 7 * 3600000)
    && lastQ().get('to_ms') === null && P.el('jRangeText').textContent.startsWith(P.page("journalFill(JOURNAL_MSG_FA.shift, { 'نام': 'A', 'ساعت': '07:00' })")),
    `${lastQ().get('from_ms')} ${P.el('jRangeText').textContent}`);
  report('...and the night shift holds 02:00, from 23:00 the day before',
    JSON.stringify(P.json(`journalShiftAt(${DAY_START + 2 * 3600000}, null)`)) === JSON.stringify({ name: 'C', start: '23:00', from_ms: DAY_START - DAY + 23 * 3600000 }));
  const r0 = P.j('/api/events').length;
  P.page("journalSetRange('custom')");
  await P.settle();
  report('«بازه…» opens the two day fields, filled with today, and asks nothing yet',
    P.el('jCustom').hidden === false && P.el('jFrom').value === '2026-10-19' && P.el('jTo').value === '2026-10-19' && P.j('/api/events').length === r0);
  P.el('jFrom').value = '2026-10-12';
  P.el('jTo').value = '2026-10-10';
  P.page('journalApplyCustom()');
  await P.settle();
  report('a start after the end is refused with a sentence, and asks nothing', P.j('/api/events').length === r0 && P.el('jStatus').textContent === P.page('JOURNAL_MSG_FA.custom_bad'));
  P.el('jFrom').value = '2026-10-10';
  P.el('jTo').value = '2026-10-12';
  P.page('journalApplyCustom()');
  await P.settle();
  report('...and a good one asks from the first day\'s Tehran midnight to the end of the last day',
    lastQ().get('from_ms') === String(Date.parse('2026-10-10T00:00:00Z') - TEHRAN) && lastQ().get('to_ms') === String(Date.parse('2026-10-13T00:00:00Z') - TEHRAN));
  report('the pressed range button follows', P.el('jRanges').__buttons.every(b => b.getAttribute('aria-pressed') === String(b.dataset.range === 'custom')));
  P.page("journalSetRange('today')");
  await P.settle();
  report('...and the day fields hide again', P.el('jCustom').hidden === true);

  // «بیشتر…»: keyset paging.
  for (let i = 0; i < 230; i++) P.J.events.push(ev(1000 + i, T - 200_000 - Math.floor(i / 2) * 1000, 'arm', { msg: 'bulk ' + i }));
  P.page('journalReload()');
  await P.settle();
  const total = P.J.events.filter(e => e.t_ms >= DAY_START).length;
  report('a long day shows 100 rows and «بیشتر…»', P.page('jState.events.length') === 100 && P.el('jMore').hidden === false
    && P.el('jStatus').textContent === P.page("journalFill(JOURNAL_MSG_FA.shown, { n: '100' })"));
  const m0 = P.j('/api/events').length;
  const next = P.json('jState.next');
  P.page('journalMore()');
  await P.settle();
  const mReq = P.j('/api/events').slice(m0);
  report('«بیشتر…» asks for the page before the last row, on (t_ms, id)', mReq.length === 1 && mReq[0].query.get('before_t') === String(next.before_t)
    && mReq[0].query.get('before_id') === String(next.before_id) && mReq[0].query.get('from_ms') === String(DAY_START));
  P.page('journalMore()');
  await P.settle();
  const ids = P.json('jState.events.map(e => e.id)');
  const sorted = P.json('jState.events.every((e, i, a) => i === 0 || a[i - 1].t_ms > e.t_ms || (a[i - 1].t_ms === e.t_ms && a[i - 1].id > e.id))');
  report(`...until all ${total} are shown, each once, newest first, and «بیشتر…» goes`,
    ids.length === total && new Set(ids).size === total && sorted && P.el('jMore').hidden === true, `${ids.length} of ${total}`);

  // Every 5 s while the view is in sight.
  P.J.events.push(ev(2000, T + 2000, 'note', { msg: 'تازه' }));
  const f0 = P.j('/api/events').length;
  await P.advance(5000);
  const fReq = P.j('/api/events').slice(f0);
  report('the list asks again every 5 s while it is in sight, for the newest page', fReq.length === 1 && fReq[0].query.get('before_t') === null);
  report('...and a new event appears at the top, the rest kept', P.page('jState.events[0].id') === 2000 && P.page('jState.events.length') === total + 1
    && P.el('jList').innerHTML.indexOf('data-id="2000"') < P.el('jList').innerHTML.indexOf('data-id="107"'));
  await P.visible(false);
  const f1 = P.j('/api/events').length;
  await P.advance(20_000);
  report('...never while the page is hidden', P.j('/api/events').length === f1);
  await P.visible(true);
  await P.settle();
  P.setTab('motion');
  const f2 = P.j('/api/events').length;
  await P.advance(20_000);
  report('...nor while another tab is open', P.j('/api/events').length === f2);
  P.el('tabBtnEvidence').click();
  await P.settle();
  P.page("journalSetView('maintenance')");
  const f3 = P.j('/api/events').length;
  await P.advance(20_000);
  report('...nor while another view of tab 9 is open', P.j('/api/events').length === f3);
  P.page("journalSetView('events')");
  await P.settle();
  P.J.hangPaths.add('/api/events');
  let maxEv = 0;
  P.onStep = () => { maxEv = Math.max(maxEv, P.j('/api/events').filter(r => r.state === 'sent').length); };
  await P.advance(30_000);
  P.onStep = null;
  report('a list request that hangs never has a second beside it, and is given up after 8 s', maxEv === 1
    && P.j('/api/events').filter(r => r.state === 'aborted').length >= 2, `max ${maxEv}`);
  P.J.hangPaths.clear();
  report('...and the list says the service does not answer', P.el('jList').innerHTML.includes(P.page('esc(JOURNAL_WARN_FA.journal_down)')));
  await P.advance(10_000);
  report('...until it answers again', P.page('jState.listError') === null && P.page('jState.events.length') > 0);
  P.J.override = r => (r.pathname === '/api/events' ? { status: 400, body: { ok: false, reason: 'bad_request', fa: '', error: 'unknown category' } } : undefined);
  P.page('journalReload()');
  await P.settle();
  report('a refused list shows the service\'s reason in Persian', P.el('jList').innerHTML.includes(P.page('esc(JOURNAL_REFUSAL_FA.bad_request)')));
  P.J.override = null;
  P.page('journalReload()');
  await P.settle();

  // A delivered note refreshes the list.
  P.page("journalPost('/api/note', { text: 'تحویل شد' })");
  await P.settle();
  const tDelivered = P.clock.now;
  await P.advance(400);
  report('a note the service accepted shows in the list 400 ms later (it ingests within 250 ms)',
    P.j('/api/events').some(r => r.madeAt === tDelivered + 400 && r.query.get('before_t') === null));

  // The four views step 10 builds each send to the events view with their chip.
  P.page("journalSetView('production')");
  P.page("journalShowCategory('run')");
  await P.settle();
  report('«🏭 تولید» shows runs in «📒 رویدادها» with the run chip', P.page('jState.view') === 'events' && JSON.stringify(P.json('[...jState.cats]')) === '["run"]'
    && JSON.stringify(P.j('/api/events').slice(-1)[0].query.getAll('cat')) === '["run"]');
  report('no error from the journal section in the events tests', P.journalErrors().length === 0, P.journalErrors().map(String).join(' | '));
}
{
  // The chips' labels come from /api/kinds when it answers.
  const J = newJournal();
  J.kinds = JSON.parse(JSON.stringify(J.kinds));
  const noteCat = (J.kinds.categories || []).find(c => c.category === 'note');
  if (noteCat) noteCat.chip_fa = '✍ یادداشت‌ها (از سرویس)';
  const P = makePage({ journal: J });
  await P.boot();
  report('the chips take their labels from GET /api/kinds', !!noteCat && P.el('jCats').innerHTML.includes('✍ یادداشت‌ها (از سرویس)'));
}

// =========================================================================================
// 8b. The events view's guards: a stale reload, a repeated row, a forced poll, the badge colours
// =========================================================================================
{
  // (a) A reload overtaken by a newer one: the older request hangs, the newer answers. When the older
  // one gives up (8 s), its failure must not replace the newer list.
  const P = makePage();
  for (let i = 0; i < 6; i++) P.J.events.push(ev(200 + i, BASE_NOW - (i + 1) * 60000, 'note', { msg: 'n' + i, src: 'page', boot: 'u-200' }));
  await P.boot();
  P.page("jState.range = '7d'");
  let hungOnce = false;
  P.J.override = r => {
    if (r.pathname === '/api/events' && !hungOnce) { hungOnce = true; return 'hang'; }
    return undefined;
  };
  P.page('journalReload()');   // the first: it hangs
  await P.settle();
  P.page('journalReload()');   // the second: answered
  await P.settle();
  const idsNow = P.json('jState.events.map(e => e.id)');
  P.J.override = null;
  await P.advance(8_500);      // the first one gives up at 8 s
  const idsLater = P.json('jState.events.map(e => e.id)');
  report('a reload overtaken by a newer one never replaces the newer list, even when the older one fails later',
    idsNow.length === 6 && JSON.stringify(idsLater) === JSON.stringify(idsNow) && P.json('jState.listError') === null,
    `${JSON.stringify(idsNow)} then ${JSON.stringify(idsLater)}`);
  report('...and the older request was given up, not answered', P.j('/api/events').filter(r => r.state === 'aborted').length === 1);

  // (b) «بیشتر…»: the next page repeats the last row of the page before, and brings two new ones.
  const Q = makePage();
  for (let i = 0; i < 150; i++) Q.J.events.push(ev(1000 + i, BASE_NOW - (i + 1) * 1000, 'note', { msg: 'm' + i, src: 'page', boot: 'u-1000' }));
  await Q.boot();
  Q.page("jState.range = '7d'");
  Q.page('journalReload()');
  await Q.settle();
  const page1 = Q.json('jState.events.map(e => e.id)');
  const lastId = page1[page1.length - 1];
  const repeated = Q.J.events.find(e => e.id === lastId);
  Q.J.override = r => (r.pathname === '/api/events' && r.query.get('before_t') !== null
    ? { status: 200, body: { events: [repeated, ev(1100, BASE_NOW - 1101000, 'note', { msg: 'm100', src: 'page', boot: 'u-1000' }),
        ev(1101, BASE_NOW - 1102000, 'note', { msg: 'm101', src: 'page', boot: 'u-1000' })], next: null } }
    : undefined);
  Q.page('journalMore()');
  await Q.settle();
  const ids2 = Q.json('jState.events.map(e => e.id)');
  report('«بیشتر…» shows a row once even when the next page repeats it, and still takes the new rows',
    page1.length === 100 && new Set(ids2).size === ids2.length && ids2.length === 102 && ids2.includes(1101) && Q.json('jState.next') === null,
    `${page1.length} then ${ids2.length} rows, ${new Set(ids2).size} distinct`);

  // (c) A forced poll (↻) while a health request is in flight starts no second one, and the journal's
  // request is registered in journalInflight, never in the server's inflightFetches.
  const H = makePage();
  await H.boot();
  H.J.hangPaths.add('/api/health');
  const hb = H.j('/api/health').length;
  H.page('journalPollTick(true)');
  H.page('journalPollTick(true)');
  await H.settle();
  const started = H.j('/api/health').length - hb;
  report('a forced poll while a health request is in flight starts no second one, and that request is in journalInflight',
    started === 1 && H.page('journalInflight.size') === 1 && H.page('inflightFetches.size') === 0, `${started} started`);
  H.J.hangPaths.clear();
  await H.advance(8_500);      // the hung one gives up at 8 s
  const hb2 = H.j('/api/health').length;
  H.page('journalPollTick(true)');
  await H.settle();
  report('...and once it has given up, the next forced poll is sent', H.j('/api/health').length - hb2 === 1 && H.page('journalInflight.size') === 0);

  // (d) The evidence badge: ok green, calibration neutral (it is not a failure), every other outcome
  // red, including one the table does not have and an inherited property name.
  const G = makePage();
  await G.boot();
  report('the evidence badge: ok green, calibration neutral, any other outcome red, an unknown one included',
    G.page("evOutcomeBg('ok')") === '#14532d' && G.page("evOutcomeBg('calibration')") !== G.page("evOutcomeBg('reject')")
      && G.page("evOutcomeBg('reject')") === '#7f1d1d' && G.page("evOutcomeBg('abort')") === '#7f1d1d'
      && G.page("evOutcomeBg('constructor')") === '#7f1d1d' && G.page("evOutcomeBg('__proto__')") === '#7f1d1d'
      && /background:\$\{evOutcomeBg\(r\.outcome\)\}/.test(code),
    G.page("evOutcomeBg('calibration')"));
  report('no error from the journal section in the events guard tests', P.journalErrors().length + Q.journalErrors().length + H.journalErrors().length + G.journalErrors().length === 0);
}

// =========================================================================================
// 9. «💾 پشتیبان و سلامت سوابق» and «📸 عکس قطعه‌ها»
// =========================================================================================
{
  const P = makePage();
  await P.boot();
  P.el('tabBtnEvidence').click();
  await P.settle();
  const h0 = P.j('/api/health').length;
  P.page("journalSetView('health')");
  await P.settle();
  report('the health view reads /api/health at once', P.j('/api/health').length === h0 + 1);
  const stats = P.el('jHealthStats').innerHTML;
  const labels = ['آخرین پشتیبان سالم', 'پشتیبان دوم', 'فضای آزاد', 'اندازهٔ بانک', 'در صف ورود به بانک', 'خطوط خوانده‌نشده'];
  report('it shows the plan\'s six figures', labels.every(l => stats.includes(`<span class="fl">${l}</span>`)), stats.slice(0, 200));
  report('...with their values in Persian', stats.includes(P.page(`esc(faDateTime(${BASE_NOW - 3600000}) + ' (smt-20261019-070000.db)')`))
    && stats.includes('تعیین نشده') && stats.includes('10.00 گیگابایت') && stats.includes('1.5 کیلوبایت')
    && stats.includes(P.page("esc(journalFill(JOURNAL_MSG_FA.ps_written, { w: '12', q: '0', d: '0' }))")));
  report('the backup folder is the data folder\'s backup', P.el('jBackupDir').textContent === 'C:\\SMT\\data\\backup', P.el('jBackupDir').textContent);
  report('no warning: it says so', P.el('jHealthWarnings').innerHTML.includes(P.page('esc(JOURNAL_MSG_FA.no_warnings)')));
  report('the outbox is described', P.el('jOutboxInfo').innerHTML.includes(P.page('esc(JOURNAL_MSG_FA.outbox_empty)')));

  // «💾 پشتیبان‌گیری الان».
  P.J.backup = { status: 200, body: { ok: true, file: 'smt-20261019-080000.db', mirror: { ok: true, error: '' }, failures: [], warnings: [] } };
  P.page('journalBackupNow()');
  await P.settle();
  const bp = P.j('/api/backup/now', 'POST');
  report('«💾 پشتیبان‌گیری الان» posts /api/backup/now once, straight to the service (not through the outbox)',
    bp.length === 1 && bp[0].body === '{}' && bp[0].headers['Content-Type'] === 'application/json' && (P.outbox() === null || P.outbox().items.length === 0));
  const res = P.el('jBackupResult').innerHTML;
  report('...and says the backup was taken and checked, and its second copy', res.includes(P.page("esc(journalFill(JOURNAL_MSG_FA.backup_ok, { file: 'smt-20261019-080000.db' }))"))
    && res.includes(P.page('esc(JOURNAL_MSG_FA.backup_mirror_ok)')));
  P.J.backup = { status: 409, body: { ok: false, reason: 'backup_busy', error: 'a backup is running' } };
  P.page('journalBackupNow()');
  await P.settle();
  report('a 409 backup_busy says so in Persian', P.el('jBackupResult').innerHTML.includes(P.page('esc(JOURNAL_REFUSAL_FA.backup_busy)')));
  P.J.backup = { status: 503, body: { ok: false, reason: 'backup_failed', failures: [{ stage: 'copy', error: 'disk full' }], mirror: { ok: false, error: 'E: not there' } } };
  P.page('journalBackupNow()');
  await P.settle();
  const fail = P.el('jBackupResult').innerHTML;
  report('a failed backup gives the reason, the stages that failed and the second copy\'s error',
    fail.includes(P.page('esc(JOURNAL_REFUSAL_FA.backup_failed)')) && fail.includes(P.page("esc(journalFill(JOURNAL_MSG_FA.backup_failures, { list: 'copy: disk full' }))"))
      && fail.includes(P.page("esc(journalFill(JOURNAL_MSG_FA.backup_mirror_failed, { 'علت': 'E: not there' }))")));
  P.J.hangPaths.add('/api/backup/now');
  const n0 = P.j('/api/backup/now').length;
  P.page('journalBackupNow(); journalBackupNow()');
  await P.settle();
  report('a second press while one runs posts nothing more', P.j('/api/backup/now').length === n0 + 1
    && P.el('jBackupResult').innerHTML.includes(P.page('esc(JOURNAL_MSG_FA.backup_running)')));
  P.J.hangPaths.clear();
  P.J.mode = 'down';
  await P.advance(180_000);
  report('...given up after 180 s, it says the service does not answer', P.el('jBackupResult').innerHTML.includes(P.page('esc(JOURNAL_WARN_FA.journal_down)')));
  P.J.mode = 'up';
  P.J.health.backup.mirror = { dir: 'E:\\SMT-backup', named: true, there: false, last_ok: null, error: '' };
  P.J.health.warnings = [{ code: 'disk_low', fa: P.page("journalFill(JOURNAL_WARN_FA.disk_low, { d: 'C:' })") }];
  await P.advance(10_000);
  report('the view follows the 10 s reading: a second folder that is not there, and the warnings',
    P.el('jHealthStats').innerHTML.includes('E:\\SMT-backup: ' + P.page('JOURNAL_MSG_FA.mirror_not_there'))
      && P.el('jHealthWarnings').innerHTML.includes('data-code="disk_low"'));

  // «📸 عکس قطعه‌ها»: the camera service's archive, as before.
  const c0 = P.requests.filter(r => r.origin === 'localhost:8082').length;
  P.page("journalSetView('photos')");
  await P.settle();
  report('«📸 عکس قطعه‌ها» loads the evidence archive from the camera service, as tab 9 did', P.requests.filter(r => r.origin === 'localhost:8082').length > c0
    && P.el('jView-photos').hidden === false && P.el('jView-events').hidden === true);
  P.setTab('motion');
  P.el('tabBtnEvidence').click();
  await P.settle();
  report('coming back to tab 9 shows the view last open', P.page('jState.view') === 'photos' && P.el('jView-photos').hidden === false);
  report('no error from the journal section in the health tests', P.journalErrors().length === 0, P.journalErrors().map(String).join(' | '));
}

// STOP and DISARM while the journal service hangs or is down. The journal's requests go to their own
// port, so in a browser they never share STOP's connections; here the check is that the page makes
// STOP's and DISARM's requests to its own server at once, that they are answered, that STOP leaves
// the journal's requests alone, and that the journal_down that follows disables neither button.
// WARNING STOP here is a request, not a safety function: the standing residuals are those over the
// chips (a single-channel E-stop that needs a person, no EDM, no guard interlock, no controller- or
// drive-enforced travel limit, racking undetected, the vendor boards acknowledge nothing, and the
// effect of 106r on a Z lift is unproven).
for (const mode of ['hang', 'down']) {
  const P = makePage();
  if (mode === 'hang') P.J.override = () => 'hang'; else P.J.mode = 'down';
  await P.boot();
  P.setTab('evidence');
  await P.settle();
  P.el('jNoteText').value = 'یادداشت پیش از STOP';
  P.page('journalNoteSend()');
  await P.settle();
  const inFlight = P.requests.filter(r => r.origin === 'localhost:8083' && r.state === 'sent');
  const t0 = P.clock.now;
  const s0 = P.requests.length;
  P.page('emergencyStop()');
  await P.settle();
  const stop = P.requests.slice(s0).filter(r => r.origin === 'localhost:8080' && r.pathname === '/api/stop');
  report(`with the journal service ${mode === 'hang' ? `hanging (${inFlight.length} of its requests in flight, a note among them)` : 'down'}, STOP is posted to this page's server at once and answered`,
    (mode === 'down' || (inFlight.length >= 3 && inFlight.some(r => r.pathname === '/api/note')))
      && stop.length === 1 && stop[0].method === 'POST' && stop[0].madeAt === t0 && stop[0].state === 'answered',
    JSON.stringify(stop.map(r => [r.method, r.madeAt - t0, r.state])));
  if (mode === 'hang') {
    report('...and leaves the journal\'s requests alone (they are not this server\'s to abort)', inFlight.every(r => r.state === 'sent'),
      inFlight.filter(r => r.state !== 'sent').map(r => `${r.pathname} ${r.state}`).join(', '));
  }
  P.page('machineState.armed = true');
  const d0 = P.requests.length;
  P.page('toggleArm()');
  await P.settle();
  const disarm = P.requests.slice(d0).filter(r => r.origin === 'localhost:8080' && r.pathname === '/api/arm');
  report(`...and so is DISARM (${mode})`, disarm.length === 1 && disarm[0].query.get('on') === '0' && disarm[0].madeAt === P.clock.now && disarm[0].state === 'answered',
    JSON.stringify(disarm.map(r => [r.path, r.state])));
  await P.advance(20_000);
  report(`...and the journal_down that follows (${mode}) shows its banner and disables neither ARM nor the journal's own chips`,
    P.warnCodes().includes('journal_down') && P.el('jBanners').hidden === false && P.el('btnArm').disabled !== true
      && P.el('jWarnChip').disabled !== true && P.el('jStopChip').disabled !== true,
    JSON.stringify(P.warnCodes()));
  report(`no error from the journal section with the service ${mode}`, P.journalErrors().length === 0, P.journalErrors().map(String).join(' | '));
}

// Every request any page made in the sections above went to a known place.
{
  const journalPaths = new Set(['/api/health', '/api/kinds', '/api/events', '/api/events/summary', '/api/production/report', '/api/note', '/api/backup/now']);
  const elsewhere = allRequests.filter(r => !['localhost:8080', 'localhost:8082', 'localhost:8083'].includes(r.origin));
  report('every request went to localhost (8080, 8082 or 8083), none anywhere else', elsewhere.length === 0, elsewhere.map(r => r.url).slice(0, 3).join(' '));
  const odd = allRequests.filter(r => r.origin === 'localhost:8083' && !journalPaths.has(r.pathname));
  report('the journal\'s requests are the service\'s routes only', odd.length === 0, odd.map(r => r.path).slice(0, 3).join(' '));
  const onServer = allRequests.filter(r => r.origin === 'localhost:8080' && journalPaths.has(r.pathname));
  report('none of the journal\'s requests went to this page\'s server (STOP\'s six connections stay its own)', onServer.length === 0, onServer.map(r => r.path).slice(0, 3).join(' '));
}

// =========================================================================================
// 10. Against the real journal_service.py on 127.0.0.1
// =========================================================================================
async function startService(data, codeDir, tmp) {
  const env = Object.assign({}, pyEnv);
  delete env.SMT_DATA_ROOT;
  delete env.SMT_JOURNAL_DISK_LOW_MB;
  delete env.SMT_JOURNAL_DISK_CRITICAL_MB;
  const child = spawn(py.exe, ['-I', join(ROOT, 'journal_service.py'), '--data-root', data, '--code-root', codeDir, '--port', '0'],
    { cwd: tmp, env, stdio: ['ignore', 'pipe', 'pipe'] });
  const svc = { child, out: '', err: '', exited: false };
  child.stdout.on('data', d => { svc.out += d; });
  child.stderr.on('data', d => { svc.err += d; });
  child.on('exit', () => { svc.exited = true; });
  svc.port = await waitFor(() => {
    for (const line of svc.out.split('\n')) {
      try { const o = JSON.parse(line); if (o && o.listening) return Number(String(o.listening).split(':').pop()); } catch (e) { /* not JSON */ }
    }
    return svc.exited ? -1 : null;
  }, 30000, 50);
  return svc;
}
async function stopService(svc) {
  if (!svc || svc.exited) return;
  svc.child.kill('SIGTERM');
  if (!(await waitFor(() => svc.exited, 15000, 50))) { svc.child.kill('SIGKILL'); await waitFor(() => svc.exited, 5000, 50); }
}
if (!py) {
  skip('the real journal_service.py (no Python)');
} else {
  const tmp = mkdtempSync(join(tmpdir(), 'smt-page-journal-'));
  const data = join(tmp, 'data'), codeDir = join(tmp, 'code');
  mkdirSync(data);
  mkdirSync(codeDir);
  let svc = null;
  try {
    svc = await startService(data, codeDir, tmp);
    report('journal_service.py starts on 127.0.0.1 with an ephemeral port and a temporary data folder', svc.port > 0, svc.err.split('\n').slice(-3).join(' | '));
    if (svc.port > 0) {
      const real = { port: svc.port };
      const direct = (path, init) => fetch(`http://127.0.0.1:${real.port}${path}`, Object.assign({ headers: { Origin: 'http://localhost:8080' } }, init || {}));
      const P = makePage({ now: Date.now(), real });
      await P.boot();
      const healthy = await waitFor(() => P.page('jState.health !== null && jState.summary !== null && jState.kinds !== null'), 15000);
      report('the page reads the real service\'s health, kinds and summary at load', !!healthy);
      const h = P.json('jState.health');
      const dbOk = h && h.db && h.db.state === 'ok';
      if (!dbOk) skip(`the real service's database is not usable here (${h && h.db && h.db.state}): the checks that need it are not run`);
      const ws = (h && h.warnings) || [];
      const unknownText = P.page("journalFill(JOURNAL_WARN_FA.warning_unknown, { 'کد': '' })").slice(0, 20);
      report(`every warning the real service gives now (${ws.map(w => w.code + (w.reason ? ':' + w.reason : '')).join(', ')}) has the page's Persian, equal to the service's text`,
        ws.length >= 1 && ws.every(w => { const t = P.page(`journalWarnText(${JSON.stringify(w)})`); return t === w.fa && !t.startsWith(unknownText); }),
        JSON.stringify(ws.map(w => [w.code, P.page(`journalWarnText(${JSON.stringify(w)})`) === w.fa])));
      report('...so «⚠ ثبت سوابق» shows (no second backup folder is named in a new data folder)', P.el('jWarnChip').hidden === false && ws.some(w => w.code === 'mirror_missing' && w.reason === 'unset'));
      if (dump) report('the real /api/kinds gives the page every kind and category', P.page('Object.keys(jState.kinds).length') === dump.kinds.length && P.page('jState.categories.length') === dump.categories.length);
      report('the real summary drives «🛑 N توقف امروز» (no stop in a new journal: 0)', P.el('jStopChip').hidden === false && P.el('jStopN').textContent === '0');

      // CORS: what the browser asks before the page's JSON POST, and what it reads.
      const pre = await fetch(`http://127.0.0.1:${real.port}/api/note`, { method: 'OPTIONS', headers: { Origin: 'http://localhost:8080', 'Access-Control-Request-Method': 'POST', 'Access-Control-Request-Headers': 'content-type' } });
      report('the service answers the browser\'s preflight for the page\'s POST from http://localhost:8080',
        pre.status === 204 && pre.headers.get('access-control-allow-origin') === 'http://localhost:8080' && /content-type/i.test(pre.headers.get('access-control-allow-headers') || '')
          && /POST/.test(pre.headers.get('access-control-allow-methods') || ''), `${pre.status} ${pre.headers.get('access-control-allow-origin')}`);
      const g = await direct('/api/health');
      report('...and lets the page read its answers', g.headers.get('access-control-allow-origin') === 'http://localhost:8080');

      if (dbOk) {
        // A note through the form, the outbox and the real service.
        P.el('jNoteText').value = 'نوار فیدر ۱۷ عوض شد <b>x</b>';
        P.el('jNoteSubject').value = 'feeder:17';
        const uid = P.page('journalNoteSend()');
        const sent = await waitFor(() => P.outbox() && P.outbox().items.length === 0, 10000);
        const notePost = P.j('/api/note', 'POST').find(r => r.body && r.body.includes(uid));
        report('a note is accepted by the real service (200) and leaves the outbox', !!sent && !!notePost && notePost.status === 200, notePost && String(notePost.status));
        P.el('tabBtnEvidence').click();
        P.page("journalShowCategory('note', '7d')");
        const seen = await waitFor(async () => { P.page('journalReload()'); await realSleep(150); return P.page(`jState.events.some(e => e.boot === ${JSON.stringify(uid)})`); }, 10000, 100);
        const row = P.json(`jState.events.find(e => e.boot === ${JSON.stringify(uid)})`);
        report('...and comes back in «📒 رویدادها» as a note, with its time, text and subject', !!seen && row.kind === 'note' && row.t_ms === JSON.parse(notePost.body).t_ms
          && row.msg === 'نوار فیدر ۱۷ عوض شد <b>x</b>' && row.subject === 'feeder:17', JSON.stringify(row));
        const lst = P.el('jList').innerHTML;
        report('...shown escaped, with its Jalali time and the kind\'s Persian title', lst.includes('نوار فیدر ۱۷ عوض شد &lt;b&gt;x&lt;/b&gt;') && !lst.includes('<b>x</b>')
          && lst.includes(P.page(`esc(faDateTime(${row.t_ms}, true))`)) && (!dump || lst.includes(P.page(`esc(${JSON.stringify(KIND.note.title_fa)})`))));
        // The same uid posted again (a retry, or a second tab): one row.
        const again = await direct('/api/note', { method: 'POST', headers: { Origin: 'http://localhost:8080', 'Content-Type': 'application/json' }, body: notePost.body });
        await realSleep(800);
        const count = await (await direct('/api/events?cat=note&limit=500')).json();
        report('the same uid posted again is accepted and stays one row', again.status === 200 && count.events.filter(e => e.boot === uid).length === 1);
        // The same uid with another text: 409 uid_conflict, set aside by the outbox.
        P.page(`journalPost('/api/note', { uid: ${JSON.stringify(uid)}, text: 'متن دیگر' })`);
        await waitFor(() => P.outbox().items.length === 0, 10000);
        let o = P.outbox();
        report('the same uid with another text is refused 409 uid_conflict and set aside, counted', o.dropped.refused === 1 && o.dropped.last_refused.reason === 'uid_conflict'
          && o.dropped.last_refused.status === 409, JSON.stringify(o.dropped));
        P.page("journalPost('/api/note', { text: '   ' })");
        await waitFor(() => P.outbox().items.length === 0, 10000);
        o = P.outbox();
        report('an empty note sent past the form is refused 400 bad_request and set aside', o.dropped.refused === 2 && o.dropped.last_refused.reason === 'bad_request');
        report('...and the banner says so in Persian', P.warnCodes().includes('outbox_refused'));
        const r400 = await P.page("journalGet('/api/events?cat=nonsense')");
        report('a GET the service refuses gives its reason, which the page has Persian for', r400.refused === true && r400.status === 400 && r400.reason === 'bad_request'
          && P.page(`journalGetProblem(${JSON.stringify(r400)})`) === P.page('JOURNAL_REFUSAL_FA.bad_request'), JSON.stringify(r400));
        P.page('journalOutboxClearCounts()');

        // Paging against the real service: 130 more notes.
        P.page("for (let i = 0; i < 130; i++) journalPost('/api/note', { text: 'paging ' + i, t_ms: Date.now() - 130000 + i * 1000 })");
        const drained = await waitFor(() => P.outbox().items.length === 0, 60000, 50);
        const ingested = await waitFor(async () => ((await (await direct('/api/events?cat=note&limit=500')).json()).events || []).length >= 131, 15000, 100);
        report('130 notes go through the outbox and into the journal', !!drained && !!ingested);
        const full = (await (await direct(`/api/events?cat=note&from_ms=${P.page('jState.window.from')}&limit=500`)).json()).events.map(e => e.id);
        P.page('journalReload()');
        await waitFor(() => !P.page('jState.loading'), 10000);
        const firstPage = P.page('jState.events.length');
        P.page('journalMore()');
        await waitFor(() => P.page('jState.events.length') > firstPage || !P.page('jState.next'), 10000);
        const ids = P.json('jState.events.map(e => e.id)');
        report(`«بیشتر…» pages the real service on (t_ms, id): 100, then the other ${full.length - 100}, each once`, firstPage === 100 && ids.length === full.length
          && new Set(ids).size === ids.length && JSON.stringify(ids.slice().sort((a, b) => a - b)) === JSON.stringify(full.slice().sort((a, b) => a - b))
          && P.page('jState.next') === null && P.el('jMore').hidden === true, `${firstPage} + ${ids.length - firstPage} of ${full.length}`);
        P.el('jQ').value = 'paging 12';
        P.page('journalSearchNow()');
        await waitFor(() => !P.page('jState.loading') && P.page('jState.q') === 'paging 12', 10000);
        await realSleep(200);
        const found = P.json('jState.events.map(e => e.msg)');
        report('the search reaches the real service: «paging 12» finds paging 12 and 120..129', found.length === 11 && found.every(m => m.startsWith('paging 12')), JSON.stringify(found));
        const csvUrl = new URL(P.el('jCsv').href);
        const csv = await fetch(`http://127.0.0.1:${real.port}${csvUrl.pathname}${csvUrl.search}`, { headers: { Origin: 'http://localhost:8080' } });
        const csvBytes = Buffer.from(await csv.arrayBuffer());
        const csvText = csvBytes.toString('utf8');
        report('the CSV link\'s query is one the real service exports: CSV, with its BOM and the same rows', csv.status === 200 && /text\/csv/.test(csv.headers.get('content-type') || '')
          && csvBytes[0] === 0xEF && csvBytes[1] === 0xBB && csvBytes[2] === 0xBF && csvText.includes('paging 125') && !csvText.includes('paging 99'), `${csv.status} ${csv.headers.get('content-type')}`);
        P.el('jQ').value = '';
        P.page('journalSearchNow()');
        await waitFor(() => !P.page('jState.loading'), 10000);
        const someId = P.page('jState.events[0].id');
        P.page(`journalShowBefore(${someId})`);
        await waitFor(() => P.page(`jState.before.get(${someId}) && !jState.before.get(${someId}).loading`), 10000);
        report('«۶۰ ثانیهٔ قبل»\'s query is one the real service answers', P.page(`!!jState.before.get(${someId}).events && jState.before.get(${someId}).events.length >= 1`));

        // «💾 پشتیبان‌گیری الان» against the real service.
        P.page("journalSetView('health')");
        P.page('journalBackupNow()');
        const done = await waitFor(() => !P.page('jState.backupBusy'), 120000, 100);
        const out = P.el('jBackupResult').innerHTML;
        report('«💾 پشتیبان‌گیری الان» takes a verified backup on the real service and says so', !!done && out.includes(P.page("esc(JOURNAL_MSG_FA.backup_ok.split('{file}')[0])"))
          && /smt-\d{8}-\d{6}\.db/.test(out), out.slice(0, 300));
        await waitFor(() => P.page('jState.health && jState.health.backup && jState.health.backup.last_ok_ms !== null'), 10000);
        P.page('journalRenderHealth()');
        const stats = P.el('jHealthStats').innerHTML;
        report('...and the health view then shows it as the last good backup, and where the backups are', ['آخرین پشتیبان سالم', 'پشتیبان دوم', 'فضای آزاد', 'اندازهٔ بانک', 'در صف ورود به بانک', 'خطوط خوانده‌نشده'].every(l => stats.includes(l))
          && !stats.includes(`<span class="fl">آخرین پشتیبان سالم</span><b class="fa">${P.page('JOURNAL_MSG_FA.none')}</b>`)
          && P.el('jBackupDir').textContent.replace(/\\/g, '/') === (data.replace(/\\/g, '/').replace(/\/+$/, '') + '/backup'), P.el('jBackupDir').textContent);
      }

      // The service stops: the page says so and keeps what it writes; it comes back: delivered.
      await stopService(svc);
      await P.page('journalPollTick(true)');
      report('with the service stopped the page shows journal_down', P.warnCodes().includes('journal_down'));
      const keptUid = P.page("journalPost('/api/note', { text: 'نوشته وقتی سرویس بسته بود' })");
      await waitFor(() => P.outbox().items.length === 1 && P.outbox().items[0].tries >= 1, 10000);
      report('...and keeps a note written meanwhile', P.outbox().items.length === 1 && P.outbox().items[0].uid === keptUid);
      svc = await startService(data, codeDir, tmp);
      real.port = svc.port;
      await P.advance(30_000);
      const delivered = await waitFor(() => P.outbox().items.length === 0, 15000);
      report('...and delivers it once the service is back, at the next 30 s retry', !!delivered && svc.port > 0);
      if (dbOk) {
        const back = await waitFor(async () => ((await (await direct('/api/events?cat=note&limit=500')).json()).events || []).some(e => e.boot === keptUid), 10000, 100);
        report('...where it is one row with the time it was written', !!back);
      }
      report('no error from the journal section against the real service', P.journalErrors().length === 0, P.journalErrors().map(String).join(' | '));
    }
  } finally {
    await stopService(svc);
    try { rmSync(tmp, { recursive: true, force: true }); } catch (e) { /* a file still held on Windows */ }
  }
}

console.log(`failures: ${failures}`);
process.exit(failures ? 1 : 0);
