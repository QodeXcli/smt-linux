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
import { readFileSync, mkdtempSync, mkdirSync, rmSync, appendFileSync } from 'node:fs';
import { spawnSync, spawn } from 'node:child_process';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { tmpdir } from 'node:os';
import { webcrypto } from 'node:crypto';
import { inflateRawSync } from 'node:zlib';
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
// The parts of a .zip made by Python's zipfile (local headers, deflate or stored), read as text.
function zipTexts(buf) {
  const out = {};
  let off = 0;
  while (off + 30 <= buf.length && buf.readUInt32LE(off) === 0x04034b50) {
    const method = buf.readUInt16LE(off + 8), csize = buf.readUInt32LE(off + 18);
    const nlen = buf.readUInt16LE(off + 26), xlen = buf.readUInt16LE(off + 28);
    const name = buf.toString('utf8', off + 30, off + 30 + nlen);
    const data = buf.subarray(off + 30 + nlen + xlen, off + 30 + nlen + xlen + csize);
    out[name] = (method === 8 ? inflateRawSync(data) : data).toString('utf8');
    off += 30 + nlen + xlen + csize;
  }
  return out;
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
    // Step 10: the routes the service serves (the page may call no other), and the texts and
    // lists the views print, which the page must carry word for word.
    'out.update({"routes": {"GET": sorted(jsvc.GET_ROUTES), "POST": sorted(jsvc.POST_ROUTES)},',
    '  "run_kind_fa": js.RUN_KIND_FA, "run_status_fa": js.RUN_STATUS_FA,',
    '  "measurement_kind_fa": js.MEASUREMENT_KIND_FA, "measurement_outcome_fa": js.MEASUREMENT_OUTCOME_FA,',
    '  "measurement_kinds": list(js.MEASUREMENT_KINDS), "measurement_outcomes": list(js.MEASUREMENT_OUTCOMES),',
    '  "production_note_fa": js.PRODUCTION_NOTE_FA, "usage_note_fa": js.USAGE_NOTE_FA,',
    '  "since_reset_note_fa": js.SINCE_RESET_NOTE_FA, "config_files": list(js.CONFIG_FILES),',
    '  "page_event_kinds": list(jsvc.PAGE_EVENT_KINDS), "setting_keys": list(jsvc.SETTING_KEYS),',
    '  "uid_max": jsvc.UID_MAX})',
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
    // What the step-10 views read. report: the body of /api/production/report (null: shifts and no rows).
    // usage: the body of /api/usage. measurements: the rows of /api/measurements, newest first, kind-filtered.
    // config: {file: {changes, versions}} for /api/config/history (a file not listed is a 404). vcal: /api/vcal/history.
    report: null, usage: null, measurements: [], config: {}, vcal: { activations: [] },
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
        if (p === '/api/production/report') return { status: 200, body: J.report || { shifts: J.shifts, shifts_source: J.shiftsSource, rows: [] } };
        if (p === '/api/usage') return { status: 200, body: J.usage || { rows: [], note_fa: '', since_reset_note_fa: '' } };
        if (p === '/api/measurements') {
          let list = J.measurements.slice().sort((a, b) => b.t_ms - a.t_ms);
          const kind = r.query.get('kind');
          if (kind) list = list.filter(m => m.kind === kind);
          return { status: 200, body: { measurements: list.slice(0, Number(r.query.get('limit') || 200)) } };
        }
        if (p === '/api/config/history') {
          const file = r.query.get('file');
          const h = Object.prototype.hasOwnProperty.call(J.config, file) ? J.config[file] : null;
          return h ? { status: 200, body: Object.assign({ file }, h) } : { status: 404, body: { ok: false, reason: 'not_found', error: String(file) } };
        }
        if (p === '/api/vcal/history') return { status: 200, body: J.vcal };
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
  return [...markup.slice(start, end).matchAll(new RegExp(`${attr}="([^"]*)"[^>]*>([^<]*)<`, 'g'))].map(m => ({ value: m[1], label: m[2] }));
}
const VIEW_BUTTONS = segButtons('jViews', 'data-jview');
const RANGE_BUTTONS = segButtons('jRanges', 'data-range');
// The segmented bars the page presses, and the attribute that names each button's value.
const SEG_BARS = { jViews: 'data-jview', jRanges: 'data-range', jProdKinds: 'data-pkind', jProdGroups: 'data-pgroup', jMeasKinds: 'data-mkind' };
const escapeRe = s => String(s).replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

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
    if (SEG_BARS[id]) {
      // Each button carries its value as the bar's attribute (and its dataset), with aria-pressed
      // starting as the markup has it; the bar answers querySelectorAll with its buttons.
      const attr = SEG_BARS[id];
      const camel = attr.slice(5).replace(/-(\w)/g, (_, c) => c.toUpperCase());
      const list = segButtons(id, attr).map(b => {
        const btn = element(`#${id} [${b.value}]`, { dataset: { [camel]: b.value }, label: b.label });
        btn.setAttribute(attr, b.value);
        return btn;
      });
      for (const btn of list) {
        const m = new RegExp(`${attr}="${escapeRe(btn.getAttribute(attr))}"[^>]*aria-pressed="(\\w+)"`).exec(markup);
        if (m) btn.setAttribute('aria-pressed', m[1]);
      }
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
  // The same requests, with each body read as JSON: a request keeps its body as the text the page sent.
  P.jbody = (pathname, method) => P.j(pathname, method).map(r => { try { return JSON.parse(r.body); } catch (e) { return null; } });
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
  report('the events view also has «⬇ Excel (.xlsx)» to export.csv with format=xlsx, next to the CSV link',
    /id="jXlsx" href="http:\/\/localhost:8083\/api\/export\.csv\?view=events&amp;format=xlsx"/.test(evView)
      && evView.includes('>⬇ Excel (.xlsx)</a>') && idInfo.get('jXlsx') && idInfo.get('jXlsx').tag === 'a');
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
// 4b. Step 10: the views' texts, lists and markup against journal_store and journal_service
// =========================================================================================
{
  const sameMap = (a, b) => {
    const ka = Object.keys(a || {}).sort(), kb = Object.keys(b || {}).sort();
    return ka.length > 0 && ka.join('|') === kb.join('|') && ka.every(k => a[k] === b[k]);
  };
  const sameList = (a, b) => JSON.stringify(a) === JSON.stringify(b);
  // The markup of the views, by its ids and buttons, read the way a browser would.
  const viewIds = {
    production: ['jProdCsv', 'jProdXlsx', 'jProdKinds', 'jProdGroups', 'jProdFrom', 'jProdTo', 'jProdStatus', 'jProdShifts', 'jProdTable', 'jProdOpen', 'jShiftEdit',
      'jShiftStatus', 'jShift1Name', 'jShift1Start', 'jShift6Name', 'jShift6Start'],
    maintenance: ['jUsageSince', 'jUsageTable', 'jUsageStatus'],
    measurements: ['jMeasKinds', 'jMeasStatus', 'jMeasTrend', 'jMeasTable'],
    settings: ['jNozzleChanges', 'jNozzleVersions', 'jVcalTable', 'jCfgFile', 'jCfgChanges', 'jCfgVersions'],
  };
  const order = ['events', 'production', 'maintenance', 'measurements', 'settings', 'photos', 'health'];
  const inView = (v, id) => {
    const start = markup.indexOf(`id="jView-${v}"`);
    const next = order.slice(order.indexOf(v) + 1).map(w => markup.indexOf(`id="jView-${w}"`)).filter(x => x > start);
    const end = next.length ? Math.min(...next) : markup.length;
    const at = markup.indexOf(`id="${id}"`);
    return at > start && at < end;
  };
  const missing = [];
  for (const [v, ids] of Object.entries(viewIds)) for (const id of ids) if (!inView(v, id)) missing.push(v + '/' + id);
  report('each step-10 view has its controls in its own panel (ids, the shift editor\'s six rows, the trend and table hosts)', missing.length === 0, missing.join(', '));
  const bar = (id, attr) => segButtons(id, attr).map(b => b.value).join('|');
  report('the bars carry their values: kinds production|route_test, groups day|shift, measurement kinds all, then each kind',
    bar('jProdKinds', 'data-pkind') === 'production|route_test' && bar('jProdGroups', 'data-pgroup') === 'day|shift'
      && bar('jMeasKinds', 'data-mkind') === '|repeat_test|wobble|homing', `${bar('jProdKinds', 'data-pkind')} / ${bar('jProdGroups', 'data-pgroup')} / ${bar('jMeasKinds', 'data-mkind')}`);
  const pressed = (id, attr, value) => new RegExp(`${attr}="${escapeRe(value)}" aria-pressed="true"`).test(markup.slice(markup.indexOf(`id="${id}"`), markup.indexOf('</div>', markup.indexOf(`id="${id}"`))));
  report('the default presses are «تست مسیر», «روز» and «همه» (the view\'s start state)',
    pressed('jProdKinds', 'data-pkind', 'route_test') && pressed('jProdGroups', 'data-pgroup', 'day') && pressed('jMeasKinds', 'data-mkind', ''));
  const cfgSel = /<select id="jCfgFile"[\s\S]*?<\/select>/.exec(markup);
  const cfgOpts = cfgSel ? [...cfgSel[0].matchAll(/<option value="([^"]+)"/g)].map(m => m[1]) : [];
  report('the settings view picks between the two files the page is allowed to show (JOURNAL_CONFIG_FILES)',
    sameList(cfgOpts, P0.json('JOURNAL_CONFIG_FILES')) && sameList(cfgOpts, ['machine-state.json', 'job.json']), cfgOpts.join(', '));
  report('the page sends only the events its service knows: run.start, run.end and run.paused, and the setting key shifts',
    sameList([...new Set([...sectionCode.matchAll(/kind: '(run\.\w+)'/g)].map(m => m[1]))].sort(), ['run.end', 'run.paused', 'run.start'])
      && /key: 'shifts'/.test(sectionCode));
  report('the usage reset needs a note of at most 2000 characters, and the page\'s limit is that', P0.page('JOURNAL_NOTE_MAX') === 2000 && P0.page('JOURNAL_UID_MAX') === 128);
  report('the event chips that the views link to exist (maintenance, measurement, config)',
    ['maintenance', 'measurement', 'config'].every(c => P0.json('JOURNAL_CATEGORIES').some(([k]) => k === c)));
  if (pyTables) {
    report('JOURNAL_RUN_KIND_FA equals journal_store.RUN_KIND_FA word for word', sameMap(P0.json('JOURNAL_RUN_KIND_FA'), pyTables.run_kind_fa));
    report('JOURNAL_RUN_STATUS_FA equals journal_store.RUN_STATUS_FA word for word', sameMap(P0.json('JOURNAL_RUN_STATUS_FA'), pyTables.run_status_fa));
    report('JOURNAL_MEAS_KIND_FA equals journal_store.MEASUREMENT_KIND_FA word for word', sameMap(P0.json('JOURNAL_MEAS_KIND_FA'), pyTables.measurement_kind_fa));
    report('JOURNAL_MEAS_OUTCOME_FA equals journal_store.MEASUREMENT_OUTCOME_FA word for word', sameMap(P0.json('JOURNAL_MEAS_OUTCOME_FA'), pyTables.measurement_outcome_fa));
    report('JOURNAL_MEAS_KINDS and the store agree on the measurement kinds', sameList(P0.json('JOURNAL_MEAS_KINDS'), pyTables.measurement_kinds));
    report('the page\'s uid limit is journal_service.UID_MAX', P0.page('JOURNAL_UID_MAX') === pyTables.uid_max);
    report('the production view\'s note is journal_store.PRODUCTION_NOTE_FA, word for word, in the markup',
      markup.includes(pyTables.production_note_fa) && markup.includes('تا وقتی چرخهٔ برداشتن و گذاشتن قطعه ساخته نشده، همهٔ اجراها «تست مسیر» هستند.'));
    report('the maintenance note is journal_store.USAGE_NOTE_FA, word for word, in the markup', markup.includes(pyTables.usage_note_fa));
    report('every config file the page can show is one the store keeps', P0.json('JOURNAL_CONFIG_FILES').every(f => pyTables.config_files.includes(f))
      && pyTables.config_files.includes(P0.page('JOURNAL_NOZZLE_FILE')));
    report('the page\'s events are the service\'s page-event kinds, and the setting is one the service takes',
      pyTables.page_event_kinds.every(k => ['run.start', 'run.end', 'run.paused'].includes(k)) && pyTables.setting_keys.includes('shifts'));
    report('the measurement kinds the page lists are the store\'s, in the store\'s order', sameList(['', ...pyTables.measurement_kinds],
      segButtons('jMeasKinds', 'data-mkind').map(b => b.value)));
  } else {
    skip('step 10 texts and lists against journal_store and journal_service (no Python)');
  }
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
// Combined review fixes, group page (docs/SAFETY-RESIDUALS.md, 2026-11-05, item g1-38): the kind stop.legs has category stop and severity info; the store counts one stop for the
// safe_state row that it follows, so the page draws the legs rows as ordinary rows: no red j-stop class and no «۶۰ ثانیهٔ قبل» button on them. stop.software and safe_state stay stops.
{
  const P = makePage();
  const T = BASE_NOW;
  P.J.events.push(
    ev(301, T - 50_000, 'stop.software', { category: 'stop', severity: 'stop', msg: 'SOFTWARE STOP (head PLC): x' }),
    ev(302, T - 49_000, 'safe_state', { category: 'stop', severity: 'stop', cause: 'software_stop', msg: 'Software STOP' }),
    ev(303, T - 48_900, 'stop.legs', { category: 'stop', severity: 'info', msg: 'legs: zmc ACKNOWLEDGED' }),
    ev(304, T - 48_800, 'stop.legs', { category: 'stop', severity: 'info', msg: 'legs: head NOT SENT' }),
  );
  await P.boot();
  P.el('tabBtnEvidence').click();
  await P.settle();
  const list = P.el('jList').innerHTML;
  const rowOf = id => { const a = list.indexOf(`data-id="${id}"`); const b = list.indexOf('<div class="j-row', a + 1); return list.slice(list.lastIndexOf('<div class="j-row', a), b < 0 ? list.length : b); };
  report('g1-38: the stop.software and safe_state rows are stop rows (red, with «۶۰ ثانیهٔ قبل»)',
    rowOf(301).startsWith('<div class="j-row j-stop"') && rowOf(302).startsWith('<div class="j-row j-stop"') && rowOf(301).includes('journalShowBefore(301)') && rowOf(302).includes('journalShowBefore(302)'));
  report('g1-38: the stop.legs rows are ordinary rows: not red, and no «۶۰ ثانیهٔ قبل» button anchored on them',
    rowOf(303).startsWith('<div class="j-row"') && rowOf(304).startsWith('<div class="j-row"') && !rowOf(303).includes('journalShowBefore(') && !rowOf(304).includes('journalShowBefore('), rowOf(303).slice(0, 120));
  report('g1-38: one STOP shows two stop-styled rows and two buttons, not four', (list.match(/class="j-row j-stop"/g) || []).length === 2 && (list.match(/journalShowBefore\(/g) || []).length === 2, String((list.match(/class="j-row j-stop"/g) || []).length));
}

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
  const xhref = new URL(P.el('jXlsx').href);
  const queryOf = u => [...u.searchParams.entries()].filter(([k]) => k !== 'format').map(([k, v]) => k + '=' + v).join('&');
  report('«⬇ Excel (.xlsx)» is the CSV link\'s query with format=xlsx, and nothing else',
    xhref.origin === 'http://localhost:8083' && xhref.pathname === '/api/export.csv' && xhref.searchParams.get('format') === 'xlsx'
      && queryOf(xhref) === queryOf(href) && JSON.stringify(xhref.searchParams.getAll('cat')) === '["stop","refusal"]',
    P.el('jXlsx').href);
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

// =========================================================================================
// 11. «🏭 تولید»: the report's query, the table, the open lines and the shift editor
// =========================================================================================
{
  const P = makePage();
  await P.boot();
  P.setTab('evidence');
  await P.settle();
  const today = P.page('journalDayName(Date.now())');
  const weekAgo = P.page('journalDayName(Date.now() - 6 * 86400000)');
  const lastGet = path => P.j(path, 'GET').slice(-1)[0];
  const repCount = () => P.j('/api/production/report', 'GET').length;
  P.page("journalSetView('production')");
  await P.settle();
  const q = lastGet('/api/production/report').query;
  report('«🏭 تولید» asks for the last seven Tehran days, by day, of route tests',
    today === '2026-10-19' && weekAgo === '2026-10-13' && q.get('from') === weekAgo && q.get('to') === today
      && q.get('group') === 'day' && q.get('kind') === 'route_test', `${weekAgo}..${today} ${q && q.toString()}`);
  report('...its date boxes hold that range, and the bars show «تست مسیر» and «روز» pressed',
    P.el('jProdFrom').value === weekAgo && P.el('jProdTo').value === today
      && JSON.stringify(P.el('jProdKinds').__buttons.map(b => b.getAttribute('aria-pressed'))) === '["false","true"]'
      && JSON.stringify(P.el('jProdGroups').__buttons.map(b => b.getAttribute('aria-pressed'))) === '["true","false"]');
  const csv = new URL(P.el('jProdCsv').href);
  report('the CSV link is the same report, as the service\'s export of that view',
    csv.origin + csv.pathname === 'http://localhost:8083/api/export.csv' && csv.searchParams.get('view') === 'production'
      && csv.searchParams.get('from') === weekAgo && csv.searchParams.get('to') === today && csv.searchParams.get('kind') === 'route_test'
      && csv.searchParams.get('group') === 'day', P.el('jProdCsv').href);
  const xlsx = new URL(P.el('jProdXlsx').href);
  report('«⬇ Excel (.xlsx)» in the production view is the same report with format=xlsx, and nothing else',
    xlsx.origin + xlsx.pathname === 'http://localhost:8083/api/export.csv' && xlsx.searchParams.get('format') === 'xlsx'
      && xlsx.searchParams.get('view') === 'production' && [...xlsx.searchParams.keys()].sort().join(',') === [...csv.searchParams.keys(), 'format'].sort().join(',')
      && [...xlsx.searchParams.entries()].every(([k, v]) => k === 'format' || csv.searchParams.get(k) === v), P.el('jProdXlsx').href);
  // The production workbook has three notes above its headers, so its title names no row number.
  const prodXlsxTitle = (/id="jProdXlsx"[^>]*\stitle="([^"]*)"/.exec(markup) || [])[1] || '';
  report('the production workbook link\'s title names no row number: its notes come first, and the headers follow them',
    prodXlsxTitle !== '' && !prodXlsxTitle.includes('ردیف') && prodXlsxTitle.includes('سرستون'), prodXlsxTitle);

  // A report with a day, a cancelled run and the default shifts.
  const rowOf = over => Object.assign({ day: '2026-10-19', jalali: '1405/07/27', shift: null, start_local: '07:00', start_ms: 0,
    runs: 2, boards: 3, placements: 14, active_s: 754.5, avg_board_s: 251.5, clean_runs: 1, cancelled: 1, open: 0 }, over || {});
  const totals = { runs: 2, boards: 3, placements: 14, active_s: 754.5, avg_board_s: 251.5, clean_runs: 1, cancelled: 1, open: 0 };
  P.J.report = { group: 'day', kind: 'route_test', from: weekAgo, to: today,
    shifts: [{ name: 'A', start: '07:00' }, { name: 'B', start: '15:00' }, { name: 'C', start: '23:00' }], shifts_source: 'default',
    day_starts_at: '07:00', rows: [rowOf()], totals,
    cancelled_runs: [{ run_uid: 'CX1', job_name: '<img src=x onerror=1>', started_ms: BASE_NOW - 3600000, finished_ms: null, day: today, jalali: '1405/07/27', shift: null }],
    open_runs: [], note_fa: '' };
  P.page('journalProdReload()');
  await P.settle();
  const tbl = P.el('jProdTable').innerHTML;
  const trs = (tbl.match(/<tr/g) || []).length;
  report('the table has ten columns, a row for the day, and the total row', (tbl.match(/<th scope="col">/g) || []).length === 10
    && trs === 3 && tbl.includes('class="j-total"'), `${trs} rows`);
  report('its figures are in Persian digits, its work time is the runner\'s clock, and a missing shift shows «—»',
    tbl.includes(`<td>${P.page('journalNumFa(3)')}</td>`) && tbl.includes(`<td>${P.page('journalDurFa(754.5)')}</td>`)
      && tbl.includes(`<td>${P.page("faNum('1405/07/27')")}</td>`) && tbl.includes('<td>—</td>'));
  const open = P.el('jProdOpen').innerHTML;
  report('a cancelled run is listed apart, with its state, and its job name is escaped',
    open.includes('&lt;img src=x onerror=1&gt;') && !open.includes('<img') && open.includes(P.page('esc(JOURNAL_RUN_STATUS_FA.cancelled)')), open.slice(0, 160));
  report('the shifts line says these are the default shifts, not a saved choice',
    P.el('jProdShifts').textContent.includes(P.page('JOURNAL_VIEW_FA.prod_shifts_default')));
  report('the shift editor shows the report\'s shifts on first load (A 07:00, B 15:00, C 23:00, the rest empty)',
    P.el('jShift1Name').value === 'A' && P.el('jShift1Start').value === '07:00' && P.el('jShift3Start').value === '23:00'
      && P.el('jShift4Name').value === '' && P.el('jShift6Start').value === '');

  P.J.report = Object.assign({}, P.J.report, { group: 'shift', shifts_source: 'setting', rows: [rowOf({ shift: 'A', start_local: '07:00' })] });
  P.page("journalProdGroup('shift')");
  await P.settle();
  report('grouped by shift, a row names its shift and start, and the default note is gone once a setting is kept',
    P.el('jProdTable').innerHTML.includes(`<td>A · ${P.page("faNum('07:00')")}</td>`)
      && !P.el('jProdShifts').textContent.includes(P.page('JOURNAL_VIEW_FA.prod_shifts_default'))
      && lastGet('/api/production/report').query.get('group') === 'shift');

  const n0 = repCount();
  P.page("journalProdKind('production')");
  await P.settle();
  P.page("journalProdKind('bogus')");
  await P.settle();
  report('the kind bar takes «تولید واقعی» and «تست مسیر» only: the unknown kind is not asked for',
    lastGet('/api/production/report').query.get('kind') === 'production' && repCount() === n0 + 1
      && P.el('jProdKinds').__buttons[0].getAttribute('aria-pressed') === 'true');

  // The range: two boxes, checked before anything is asked.
  const setRange = (f, t) => { P.el('jProdFrom').value = f; P.el('jProdTo').value = t; };
  const n1 = repCount();
  setRange('2026-10-20', '2026-10-19');
  P.page('journalProdApply()');
  await P.settle();
  const bad1 = P.el('jProdStatus').textContent === P.page('JOURNAL_MSG_FA.custom_bad');
  setRange('19/10/2026', '2026-10-19');
  P.page('journalProdApply()');
  await P.settle();
  const bad2 = P.el('jProdStatus').textContent === P.page('JOURNAL_MSG_FA.custom_bad');
  report('a range that runs backwards, or is not a date, is refused before it is asked for', bad1 && bad2 && repCount() === n1);
  P.el('jShift1Name').value = 'تایپ‌شده';
  setRange('2026-10-01', '2026-10-03');
  P.page('journalProdApply()');
  await P.settle();
  const qr = lastGet('/api/production/report').query;
  report('a good range is asked for with its dates, and a reload of the range keeps what is typed in the shift editor',
    qr.get('from') === '2026-10-01' && qr.get('to') === '2026-10-03' && qr.get('kind') === 'production' && qr.get('group') === 'shift'
      && P.el('jShift1Name').value === 'تایپ‌شده');

  P.J.override = r => (r.pathname === '/api/production/report' ? { status: 400, body: { ok: false, reason: 'bad_request', error: 'from is needed' } } : undefined);
  P.page('journalProdReload()');
  await P.settle();
  report('a refused report says why, in Persian', P.el('jProdTable').innerHTML.includes(P.page('esc(JOURNAL_REFUSAL_FA.bad_request)')));
  P.J.override = null;
  P.J.mode = 'down';
  P.page('journalProdReload()');
  await P.settle();
  report('a report the service cannot give says the journal is down', P.el('jProdTable').innerHTML.includes(P.page('esc(JOURNAL_WARN_FA.journal_down)')));
  P.J.mode = 'up';
  P.J.report = Object.assign({}, P.J.report, { rows: [], totals: {}, cancelled_runs: [], open_runs: [] });
  P.page('journalProdReload()');
  await P.settle();
  report('a range with no run of the kind says so, and its open lines say none',
    P.el('jProdTable').innerHTML.includes(P.page("esc(journalFill(JOURNAL_VIEW_FA.prod_empty, { 'نوع': JOURNAL_RUN_KIND_FA[jState.prod.kind] }))"))
      && P.el('jProdOpen').innerHTML.includes(P.page('esc(JOURNAL_VIEW_FA.prod_open_none)')));

  // The shift editor: what the service would refuse is not sent; what it takes is, at once.
  const shiftPosts = () => P.j('/api/settings', 'POST').length;
  const fillShifts = list => {
    for (let i = 1; i <= 6; i++) {
      const s = list[i - 1];
      P.el('jShift' + i + 'Name').value = s ? s.name : '';
      P.el('jShift' + i + 'Start').value = s ? s.start : '';
    }
  };
  const trySave = async list => { fillShifts(list); P.page('journalShiftsSave()'); await P.settle(); return P.el('jShiftStatus').textContent; };
  const n2 = shiftPosts();
  const v1 = await trySave([{ name: '', start: '07:00' }]);
  const v2 = await trySave([{ name: 'روز', start: '25:00' }]);
  const v3 = await trySave([{ name: 'ب'.repeat(21), start: '07:00' }]);
  const v4 = await trySave([{ name: 'روز', start: '07:00' }, { name: 'روز', start: '15:00' }]);
  const v5 = await trySave([]);
  report('the shift editor refuses, before it sends, a name or start that is missing, a bad start, a long name, a repeat, or no shift',
    v1 === P.page("journalFill(JOURNAL_VIEW_FA.shift_bad_pair, { n: faNum(1) })")
      && v2 === P.page("journalFill(JOURNAL_VIEW_FA.shift_bad_start, { n: faNum(1) })")
      && v3 === P.page("journalFill(JOURNAL_VIEW_FA.shift_bad_name, { n: faNum(1) })")
      && v4 === P.page('JOURNAL_VIEW_FA.shift_bad_unique') && v5 === P.page('JOURNAL_VIEW_FA.shift_bad_count') && shiftPosts() === n2,
    [v1, v2, v3, v4, v5].join(' | '));
  const g0 = repCount();
  const n3 = shiftPosts();
  const ok = await trySave([{ name: 'روز', start: '06:00' }, { name: 'شب', start: '18:00' }]);
  const sent = P.jbody('/api/settings', 'POST').slice(-1)[0] || {};
  report('a valid set goes to /api/settings at once, with its uid and no t_ms, and the page says it is saved',
    shiftPosts() === n3 + 1 && ok === P.page('JOURNAL_VIEW_FA.shift_saved') && sent.key === 'shifts' && typeof sent.uid === 'string'
      && sent.uid.length > 0 && !('t_ms' in sent)
      && JSON.stringify(sent.value) === JSON.stringify([{ name: 'روز', start: '06:00' }, { name: 'شب', start: '18:00' }]), JSON.stringify(sent));
  await P.advance(400);
  report('...and the production report is read again 400 ms later, to show the new grouping', repCount() === g0 + 1);
  P.J.postAnswers.push({ status: 400, body: { ok: false, reason: 'bad_request', error: 'shift A: start must be HH:MM, got 25:00' } });
  const refused = await trySave([{ name: 'روز', start: '06:00' }]);
  report('a shift the service refuses is shown with its reason, and nothing is queued',
    refused === P.page("journalFill(JOURNAL_VIEW_FA.shift_refused, { 'علت': journalRefusalText('bad_request') + ' (shift A: start must be HH:MM, got 25:00)' })")
      && (P.outbox() === null || P.outbox().items.filter(i => i.path === '/api/settings').length === 0), refused);
  P.J.mode = 'down';
  const queued = await trySave([{ name: 'روز', start: '06:00' }]);
  P.J.mode = 'up';
  const waiting = P.outbox() ? P.outbox().items.filter(i => i.path === '/api/settings') : [];
  report('while the service is down, the shifts wait in the outbox, with no t_ms, and the page says so',
    queued === P.page('JOURNAL_VIEW_FA.shift_queued') && waiting.length === 1 && waiting[0].body.key === 'shifts' && !('t_ms' in waiting[0].body), JSON.stringify(waiting));
  await P.advance(30000);
  report('...and reach the service once it is back', P.outbox().items.filter(i => i.path === '/api/settings').length === 0
    && (P.jbody('/api/settings', 'POST').slice(-1)[0] || {}).key === 'shifts');
  P.J.hangPaths.add('/api/settings');
  fillShifts([{ name: 'روز', start: '06:00' }]);
  P.page('journalShiftsSave()');
  await P.advance(8500);
  P.J.hangPaths.delete('/api/settings');
  report('a save the service does not answer within 8 s is queued, not lost',
    P.el('jShiftStatus').textContent === P.page('JOURNAL_VIEW_FA.shift_queued') && P.outbox().items.filter(i => i.path === '/api/settings').length === 1);
  P.page('journalShiftsDefaults()');
  report('the defaults go into the form, and nothing is sent for them',
    P.el('jShift1Name').value === 'A' && P.el('jShift2Start').value === '15:00' && P.el('jShift3Start').value === '23:00'
      && P.el('jShift4Name').value === '' && P.el('jShiftStatus').textContent === P.page('JOURNAL_VIEW_FA.shift_defaults'));
  // An outbox delivery reads again the view on screen, and only that one: the production report is read
  // again while it is on screen, and not while another view is.
  P.page("journalSetView('production')");
  await P.settle();
  const prodReads = () => P.j('/api/production/report', 'GET').length;
  const pr0 = prodReads();
  P.page('journalAfterDelivery()');
  await P.settle();
  report('after an outbox delivery the production view reads its report again, while it is on screen', prodReads() === pr0 + 1);
  P.page("journalSetView('maintenance')");
  await P.settle();
  const pr1 = prodReads();
  P.page('journalAfterDelivery()');
  await P.settle();
  report('...and does not read it while another view is on screen', prodReads() === pr1);
  report('no error from the production view', P.journalErrors().length === 0, P.journalErrors().map(String).join(' | '));
}

// =========================================================================================
// 12. «🔧 نگهداری»: the counters, and «صفر کن» as a marker with a note
// =========================================================================================
{
  const P = makePage();
  await P.boot();
  P.J.usage = {
    rows: [
      { item: 'nozzle:3', item_fa: 'نازل ۳', metric: 'z_down_cmd', label_fa: 'فرمان پایین‌بردن Z', unit: 'count', unit_fa: 'بار', since_reset: 4, total: 40, last_reset: { jalali: '1405/07/20', time_local: '10:00' } },
      { item: 'gantry', item_fa: 'گانتری', metric: 'enabled_h', label_fa: 'زمان <i>روشن</i> بودن', unit: 'h', unit_fa: 'ساعت', since_reset: 1.5, total: 20, last_reset: null },
    ],
    since_reset_note_fa: 'یک ساعت پیش از صفر کردن هم در شمارش است.',
  };
  P.setTab('evidence');
  P.page("journalSetView('maintenance')");
  await P.settle();
  const u = P.el('jUsageTable').innerHTML;
  report('«🔧 نگهداری» reads the counters, and shows each with its lifetime total and its count since the last reset',
    P.j('/api/usage', 'GET').length === 1 && (u.match(/<tr/g) || []).length === 3
      && u.includes(`<td>${P.page('journalNumFa(1.5, 1) + " ساعت"')}</td>`) && u.includes(`<td>${P.page('journalNumFa(40, 0) + " بار"')}</td>`));
  // A count is whole, as the page's own comment says: 4 and 40, never ۴٫۰ and ۴۰٫۰ (the hours keep one decimal).
  report('a count is shown whole, and hours keep one decimal',
    u.includes(`<td>${P.page('journalNumFa(4, 0) + " بار"')}</td>`) && !u.includes(P.page('journalNumFa(4, 1)')) && !u.includes(P.page('journalNumFa(40, 1)')));
  report('each row has its «صفر کن», and a counter never reset says «هرگز»',
    (u.match(/صفر کن<\/button>/g) || []).length === 2 && u.includes('onclick="journalUsageReset(0)"') && u.includes('onclick="journalUsageReset(1)"')
      && u.includes(P.page('esc(JOURNAL_VIEW_FA.usage_never)')));
  report('a label from the server is escaped', u.includes('زمان &lt;i&gt;روشن&lt;/i&gt; بودن') && !u.includes('<i>روشن'));
  report('the note on what a reset is stays under the table', P.el('jUsageSince').textContent === 'یک ساعت پیش از صفر کردن هم در شمارش است.');

  const resets = () => P.j('/api/usage/reset', 'POST').length;
  let asked = null;
  P.sandbox.prompt = m => { asked = m; return null; };
  P.page('journalUsageReset(0)');
  await P.settle();
  report('«صفر کن» asks what was done, and a cancelled question records nothing',
    asked === P.page('JOURNAL_VIEW_FA.reset_ask') && resets() === 0 && P.el('jUsageStatus').textContent === P.page('JOURNAL_VIEW_FA.reset_cancel'));
  P.sandbox.prompt = () => '   ';
  P.page('journalUsageReset(0)');
  await P.settle();
  report('an empty answer records nothing, and says so', resets() === 0 && P.el('jUsageStatus').textContent === P.page('JOURNAL_VIEW_FA.reset_need'));
  P.sandbox.prompt = () => 'ن'.repeat(2001);
  P.page('journalUsageReset(0)');
  await P.settle();
  report('an answer over 2000 characters records nothing, and says so', resets() === 0 && P.el('jUsageStatus').textContent === P.page('JOURNAL_VIEW_FA.reset_long'));
  P.sandbox.prompt = () => '  نازل را تمیز کردم  ';
  P.page('journalUsageReset(0)');
  await P.settle();
  const r1 = P.jbody('/api/usage/reset', 'POST').slice(-1)[0] || {};
  report('a reset is a marker through the outbox: item, metric, action and the note, trimmed',
    resets() === 1 && r1.item === 'nozzle:3' && r1.metric === 'z_down_cmd' && r1.action === 'reset'
      && r1.note === 'نازل را تمیز کردم' && typeof r1.uid === 'string' && typeof r1.t_ms === 'number', JSON.stringify(r1));
  report('...the page says it is queued, and the outbox is empty once the service has taken it',
    P.el('jUsageStatus').textContent === P.page('JOURNAL_VIEW_FA.reset_queued') && P.outbox().items.length === 0);
  const g0 = P.j('/api/usage', 'GET').length;
  await P.advance(400);
  report('after the marker is taken, the counters are read again, since the view is on screen', P.j('/api/usage', 'GET').length === g0 + 1);
  report('no error from the maintenance view', P.journalErrors().length === 0, P.journalErrors().map(String).join(' | '));
}

// =========================================================================================
// 13. «📏 اندازه‌گیری‌ها»: the table, the trends, the kind bar, escaping
// =========================================================================================
{
  const P = makePage();
  await P.boot();
  const mrow = (o, body) => Object.assign({ event_id: 1, t_ms: BASE_NOW - 7200000, local_day: '2026-10-19', jalali: '1405/07/27', time_local: '08:00:00',
    utc: null, subject: '', verdict: 'خوب', max_um: null, mean_um: null, noise_um: null, um_per_px: 1, cycle_s: null, distance_mm: 210.2,
    profile_key: 'L3', imported_from: null, label: 'سطح ۳', kind: 'repeat_test', outcome: 'done' }, o, { data: body });
  const repeatBody = (o) => Object.assign({ kind: 'repeat_test', outcome: 'done', label: 'سطح ۳', verdict: 'خوب', profile_key: 'L3',
    max_um: 12.5, mean_um: 10, noise_um: 1, um_per_px: 1, cycle_s: 1.2, distance_mm: 210.2,
    data: { errs: [10, 12, 11, 8, 9], times: [1.2, 1.2, 1.2, 1.2, 1.2], far: { x: 290, y: 10 }, home: { x: 0, y: 0 }, profile: { level: 3 }, reason: '', trips: 5 } }, o || {});
  const m1 = mrow({ uid: 'm1', t_ms: BASE_NOW - 7200000, max_um: 12.5, mean_um: 10, noise_um: 1, cycle_s: 1.2 }, repeatBody());
  const m2 = mrow({ uid: 'm2', t_ms: BASE_NOW - 3600000, max_um: 20, mean_um: 15, noise_um: 1, cycle_s: 1.5 },
    repeatBody({ max_um: 20, mean_um: 15, data: { errs: [20, 15], times: [1.5, 1.5], far: { x: 290, y: 10 }, home: { x: 0, y: 0 }, profile: { level: 3 }, reason: '', trips: 2 } }));
  const m3 = mrow({ uid: 'm3', t_ms: BASE_NOW - 1800000, outcome: 'aborted', verdict: '<img src=x onerror=alert(1)>', cycle_s: null },
    repeatBody({ outcome: 'aborted', verdict: '<img src=x onerror=alert(1)>', max_um: undefined, mean_um: undefined, cycle_s: undefined,
      data: { errs: [10, 12], times: [1.2, 1.2, 1.3], far: { x: 290, y: 10 }, home: { x: 0, y: 0 }, profile: { level: 3 }, reason: 'marker_lost_after_trip', trips: 2 } }));
  const m4 = mrow({ uid: 'm4', kind: 'wobble', label: 'نازل ۴', subject: 'nozzle:4', outcome: 'failed', t_ms: BASE_NOW - 1200000, verdict: 'تست ناموفق: فقط ۱ از ۴ نقطه دیده شد', um_per_px: null, distance_mm: null, profile_key: null },
    { kind: 'wobble', outcome: 'failed', label: 'نازل ۴', subject: 'nozzle:4', verdict: 'تست ناموفق: فقط ۱ از ۴ نقطه دیده شد', data: { points: [{ deg: 0, dx: 10, dy: 0 }], seen: 1, nozzle: 4, certified_0201: false, reason: 'points_missing' } });
  const m5 = mrow({ uid: 'm5', kind: 'wobble', label: 'نازل ۳', subject: 'nozzle:3', outcome: 'done', t_ms: BASE_NOW - 600000, verdict: 'لنگی شفت', um_per_px: null, distance_mm: null, profile_key: null },
    { kind: 'wobble', outcome: 'done', label: 'نازل ۳', subject: 'nozzle:3', wobble_um: 14.1, verdict: 'لنگی شفت', data: { points: [{ deg: 0, dx: 10, dy: 0 }, { deg: 90, dx: 0, dy: 10 }, { deg: 180, dx: -10, dy: 0 }, { deg: 270, dx: 0, dy: -10 }], seen: 4, nozzle: 3, certified_0201: false, reason: '' } });
  const m6 = mrow({ uid: 'm6', kind: 'homing', label: 'Home', subject: 'gantry', outcome: 'done', t_ms: BASE_NOW - 300000, cycle_s: 35.2, verdict: null, um_per_px: null, distance_mm: null, profile_key: null, max_um: null, mean_um: null, noise_um: null }, { cycle_s: 35.2 });
  P.J.measurements = [m1, m2, m3, m4, m5, m6];
  P.setTab('evidence');
  P.page("journalSetView('measurements')");
  await P.settle();
  const mq = P.j('/api/measurements', 'GET').slice(-1)[0];
  report('«📏 اندازه‌گیری‌ها» asks for every kind, the newest 200', mq && !mq.query.has('kind') && mq.query.get('limit') === '200', mq && mq.path);
  const tb = P.el('jMeasTable').innerHTML;
  report('the table has a row each, the failed one red and the aborted one amber', (tb.match(/<tr/g) || []).length === 7
    && tb.includes('<tr class="j-bad">') && tb.includes('<tr class="j-warn">'), `${(tb.match(/<tr/g) || []).length} rows`);
  report('each row leads with its own figures: the repeat test\'s maximum, mean and noise, the wobble\'s µm, the homing\'s seconds',
    tb.includes(P.page('esc(journalFill(JOURNAL_VIEW_FA.meas_repeat_main, { max: journalNumFa(12.5), mean: journalNumFa(10), noise: journalNumFa(1) }))'))
      && tb.includes(P.page('esc(journalFill(JOURNAL_VIEW_FA.meas_wobble_main, { w: journalNumFa(14.1, 1) }))'))
      && tb.includes(P.page('esc(journalFill(JOURNAL_VIEW_FA.meas_homing_main, { s: journalNumFa(35.2, 1) }))')));
  report('the detail lists every trip\'s error, and a failed row says it failed',
    tb.includes(P.page("esc(journalFill(JOURNAL_VIEW_FA.meas_trips, { list: [10, 12, 11, 8, 9].map(x => journalNumFa(x)).join('، ') }))"))
      && tb.includes(P.page('esc(JOURNAL_MEAS_OUTCOME_FA.failed)')) && tb.includes(P.page('esc(JOURNAL_MEAS_OUTCOME_FA.aborted)')));
  report('a verdict from a test is escaped, not run', tb.includes('&lt;img src=x onerror=alert(1)&gt;') && !tb.includes('<img src=x'));
  const tr = P.el('jMeasTrend').innerHTML;
  const figs = (tr.match(/<figure/g) || []).length, pts = (tr.match(/<circle/g) || []).length;
  report('the trends are drawn from the completed tests only: four figures and six points', figs === 4 && pts === 6, `${figs} figures, ${pts} points`);
  P.page("journalMeasKind('repeat_test')");
  await P.settle();
  const mq2 = P.j('/api/measurements', 'GET').slice(-1)[0];
  const tr2 = P.el('jMeasTrend').innerHTML;
  report('a kind chosen filters the table and the trends to that kind, and presses its button',
    mq2.query.get('kind') === 'repeat_test' && (tr2.match(/<figure/g) || []).length === 2
      && !tr2.includes(P.page('esc(JOURNAL_VIEW_FA.trend_homing)'))
      && JSON.stringify(P.el('jMeasKinds').__buttons.map(b => b.getAttribute('aria-pressed'))) === '["false","true","false","false"]'
      && (P.el('jMeasTable').innerHTML.match(/<tr/g) || []).length === 4);
  const n5 = P.j('/api/measurements', 'GET').length;
  P.page("journalMeasKind('bogus')");
  await P.settle();
  report('an unknown kind is not asked for', P.j('/api/measurements', 'GET').length === n5);
  P.J.measurements = [m3];
  P.page("journalMeasKind('')");
  await P.settle();
  report('with no completed test to draw, the trends say so, and the table still lists the aborted one',
    P.el('jMeasTrend').innerHTML.includes(P.page('esc(JOURNAL_VIEW_FA.meas_trend_none)')) && P.el('jMeasTable').innerHTML.includes('<tr class="j-warn">'));
  P.J.measurements = [];
  P.page('journalMeasReload()');
  await P.settle();
  report('no measurement at all says so', P.el('jMeasTable').innerHTML.includes(P.page('esc(JOURNAL_VIEW_FA.meas_empty)')));
  P.J.override = r => (r.pathname === '/api/measurements' ? { status: 400, body: { ok: false, reason: 'bad_request', error: 'kind' } } : undefined);
  P.page('journalMeasReload()');
  await P.settle();
  report('a refused list says why, in Persian', P.el('jMeasTable').innerHTML.includes(P.page('esc(JOURNAL_REFUSAL_FA.bad_request)')));
  P.J.override = null;
  report('no error from the measurements view', P.journalErrors().length === 0, P.journalErrors().map(String).join(' | '));
}

// =========================================================================================
// 14. «🎯 تنظیمات و کالیبراسیون»: the nozzle history, the activations, the file picker
// =========================================================================================
{
  const day = Date.parse('2026-10-18T07:30:00Z');
  const P = makePage();
  P.J.config = {
    'nozzle-calibration.json': {
      changes: [
        { jalali: '1405/07/20', time_local: '09:00', path: 'nozzles.3.z_offset', had_old: true, old: 1.5, has_new: true, new: -2 },
        { jalali: '1405/07/20', time_local: '09:01', path: 'nozzles.4.x_offset', had_old: false, old: null, has_new: true, new: 0.25 },
      ],
      versions: [{ sha256: 'ab'.repeat(32), first_ms: day, last_ms: day + 3600000, bytes: 2048, jalali: '1405/07/27', time_local: '03:30' }],
    },
    'machine-state.json': { changes: [], versions: [] },
    'job.json': {
      changes: [{ jalali: '1405/07/26', time_local: '10:00', path: 'name', had_old: true, old: '<b>', has_new: true, new: 'ok' }],
      versions: [{ sha256: 'cd'.repeat(32), first_ms: day, last_ms: day, bytes: 5000, jalali: '1405/07/27', time_local: '03:30' }],
    },
  };
  P.J.vcal = { activations: [
    { jalali: '1405/07/26', time_local: '12:00', kind: 'accept', record_id: 'R-1', previous_id: null, created_utc: '2026-10-17T08:00:00Z', indexed: true, verdict: 'pass', file_sha256: 'ef'.repeat(32), t_ms: day, datum_id: 'D' },
    { jalali: '1405/07/26', time_local: '13:00', kind: 'accept', record_id: 'R-2', previous_id: 'R-1', created_utc: null, indexed: false, verdict: null, file_sha256: null, t_ms: day, datum_id: null },
  ] };
  await P.boot();
  P.setTab('evidence');
  P.page("journalSetView('settings')");
  await P.settle();
  const hist = file => P.j('/api/config/history', 'GET').filter(r => r.query.get('file') === file);
  report('«🎯 تنظیمات» reads the nozzle history, the activations and the history of machine-state.json (the first file it offers)',
    hist('nozzle-calibration.json').length === 1 && hist('machine-state.json').length === 1 && P.j('/api/vcal/history', 'GET').length === 1
      && hist('machine-state.json')[0].query.get('limit') === '200');
  const nz = P.el('jNozzleChanges').innerHTML;
  report('a nozzle change shows its path, the value before and after, and «نبود» where there was none',
    nz.includes('<span class="j-ltr">nozzles.3.z_offset</span>') && nz.includes('>1.5<') && nz.includes('>-2<')
      && nz.includes(P.page('esc(JOURNAL_VIEW_FA.cfg_absent)')), nz.slice(0, 200));
  const nv = P.el('jNozzleVersions').innerHTML;
  const hrefOf = html => { const m = /<a class="btn btn-xs" href="([^"]+)"/.exec(html); return m ? new URL(m[1].replace(/&amp;/g, '&')) : null; };
  const link = hrefOf(nv);
  report('each recorded version has its download link, which gives that content back as the file it was',
    !!link && link.pathname === '/api/config/version' && link.searchParams.get('file') === 'nozzle-calibration.json'
      && link.searchParams.get('sha256') === 'ab'.repeat(32) && nv.includes(P.page('esc(JOURNAL_VIEW_FA.cfg_download)')) && /target="_blank"/.test(nv), nv.slice(0, 200));
  const vc = P.el('jVcalTable').innerHTML;
  report('an activation the vision-cal index does not know says so, and a missing creation time is «—»',
    (vc.match(/<tr/g) || []).length === 3 && vc.includes(P.page('esc(JOURNAL_VIEW_FA.vcal_unindexed)')) && vc.includes('<td>—</td>'));
  const cfgs = P.j('/api/config/history', 'GET').length;
  P.el('jCfgFile').value = 'job.json';
  P.page('journalCfgFileChanged()');
  await P.settle();
  const cfgNow = P.j('/api/config/history', 'GET').slice(-1)[0];
  report('the file picker asks for the file it shows, and the history shows its text escaped',
    cfgNow.query.get('file') === 'job.json' && P.page('jState.cfg.file') === 'job.json' && P.el('jCfgChanges').innerHTML.includes('&quot;&lt;b&gt;&quot;'));
  const jv = P.el('jCfgVersions').innerHTML;
  report('a file version is downloaded as a file of that name', hrefOf(jv) && hrefOf(jv).searchParams.get('file') === 'job.json' && hrefOf(jv).searchParams.get('sha256') === 'cd'.repeat(32));
  P.el('jCfgFile').value = 'nozzle-calibration.json';
  const cfgBefore = P.j('/api/config/history', 'GET').length;
  P.page('journalCfgFileChanged()');
  await P.settle();
  report('a file the page does not offer is not asked for', P.j('/api/config/history', 'GET').length === cfgBefore && P.page('jState.cfg.file') === 'job.json' && cfgs >= 2);
  P.el('jCfgFile').value = 'job.json';
  P.J.config = Object.assign({}, P.J.config);
  delete P.J.config['nozzle-calibration.json'];
  P.page('journalSettingsReload()');
  await P.settle();
  report('a history the service does not give says why, in its own box', P.el('jNozzleChanges').innerHTML.includes(
    P.page("esc(journalFill(JOURNAL_VIEW_FA.cfg_failed, { 'علت': journalGetProblem(jState.nozzle.error) }))")));
  report('no error from the settings view', P.journalErrors().length === 0, P.journalErrors().map(String).join(' | '));
}

// =========================================================================================
// 15. The one-time move of smtRepeatHist into the journal (the uid comes from 'when', not 't')
// =========================================================================================
{
  const HIST = [
    { label: 'سطح ۳', t: 12.34, max: 15.2, mean: 9.1, noise: 1.1, when: '2026-10-18T07:30:00.000Z' },
    { label: 'دلخواه', t: 20, max: 30, mean: 20, noise: 2, when: '2026-10-18T08:00:00.000Z' },
    { label: 'بی‌تاریخ', t: 5, max: 1, mean: 1, noise: 0 },
    null,
    7,
    { label: 'L'.repeat(150), t: 3, max: 2, mean: 2, noise: 0, when: '2026-10-18T09:00:00.000Z' },
  ];
  const storage = new Map([['smtRepeatHist', JSON.stringify(HIST)]]);
  const P = makePage({ storage });
  await P.boot();
  await P.settle();
  const mig = P.J.posts.filter(p => p.path === '/api/measurements');
  report('the four usable entries of the history are posted once each (a null and a number are skipped)', mig.length === 4, `${mig.length} posts`);
  const uidOf = label => (mig.find(p => p.body && p.body.label === label) || {}).body;
  const a = uidOf('سطح ۳');
  report('the uid is repeathist:<when>:<label>, so it is the same however the t value was rounded',
    a && a.uid === 'repeathist:2026-10-18T07:30:00.000Z:سطح ۳' && !a.uid.includes('12.34') && a.t_ms === Date.parse('2026-10-18T07:30:00.000Z'), a && a.uid);
  const c = uidOf('بی‌تاریخ');
  report('an entry with no date has a hash uid and no time (t_ms null), and the store takes the event time',
    c && c.t_ms === null && c.uid === 'repeathist:' + P.page("shortHash(JSON.stringify(JSON.parse(localStorage.getItem('smtRepeatHist'))[2]))"), c && c.uid);
  const long = mig.find(p => p.body && typeof p.body.label === 'string' && p.body.label.startsWith('LLL'));
  report('a uid over 128 characters is replaced by a hash of its date and label, so the service takes it',
    !!long && long.body.uid.length <= 128 && long.body.uid === 'repeathist:' + P.page("shortHash('2026-10-18T09:00:00.000Z|' + 'L'.repeat(150))"),
    long && long.body.uid.length);
  const b = mig[0] && mig[0].body;
  report('each is a done repeat test, with its values, its verdict as migrated, and imported_from smtRepeatHist',
    !!b && b.kind === 'repeat_test' && b.outcome === 'done' && b.cycle_s === 12.34 && b.max_um === 15.2 && b.mean_um === 9.1 && b.noise_um === 1.1
      && b.imported_from === 'smtRepeatHist' && b.verdict === P.page('JOURNAL_VIEW_FA.meas_migrated') && JSON.stringify(b.data) === '{"migrated":true}', JSON.stringify(b));
  report('the flag is set once the rows are queued', storage.get('smtRepeatHistJournaled') === '1');
  const first = mig.map(p => p.body.uid);

  const P2 = makePage({ storage });
  await P2.boot();
  await P2.settle();
  report('a second load posts nothing: the flag stops the move', P2.j('/api/measurements', 'POST').length === 0);

  storage.delete('smtRepeatHistJournaled');
  const P3 = makePage({ storage });
  await P3.boot();
  await P3.settle();
  const again = P3.J.posts.filter(p => p.path === '/api/measurements').map(p => p.body.uid);
  report('without the flag, a load posts the same uids again (the service keeps one row of each)', JSON.stringify(again) === JSON.stringify(first), JSON.stringify(again));

  const P4 = makePage({ storage: new Map([['smtRepeatHist', '{not json']]) });
  await P4.boot();
  await P4.settle();
  report('a history that is not JSON posts nothing, and is not retried', P4.j('/api/measurements', 'POST').length === 0
    && P4.storage.get('smtRepeatHistJournaled') === '1' && P4.journalErrors().length === 0);
  const P5 = makePage({ storage: new Map([['smtRepeatHist', '{"a":1}']]) });
  await P5.boot();
  await P5.settle();
  report('a history that is not a list posts nothing', P5.j('/api/measurements', 'POST').length === 0);
  const P6 = makePage({ storageThrows: true, storage: new Map() });
  await P6.boot();
  await P6.settle();
  report('a browser that refuses its storage: the page still loads, and nothing is posted or raised',
    P6.j('/api/measurements', 'POST').length === 0 && P6.journalErrors().length === 0, P6.journalErrors().map(String).join(' | '));
}

// =========================================================================================
// 16. The repeat test's record: one per confirmed test, with its trips, and the reason it ended
// =========================================================================================
const REPEAT_SETUP = `
  machineState.datum_set = true;
  machineState.gantry_cfg = { mark_x_mm: 100, mark_y_mm: 100, cam_xx: 1000, cam_yy: 1000, cam_xy: 0, cam_yx: 0 };
  machineState.limits = { x_min_safe_mm: 0, x_max_safe_mm: 300, y_min_safe_mm: 0, y_max_safe_mm: 200 };
  machineState.motion_cfg = { level: 3, x_speed: 200, x_accel: 2000, y_speed: 150, y_accel: 1500, sramp_ms: 50 };
  machineState.lights = { upper: true, lower: false };
`;
// The page's motion and vision calls are answered by a rig: each marker reading is the next of
// `marks` ({dx_px, dy_px} or null); every wait takes 600 ms of the fake clock.
async function runRepeatScenario(o) {
  const P = makePage();
  await P.boot();
  P.page(REPEAT_SETUP);
  if (o.lights) P.page(`machineState.lights = ${JSON.stringify(o.lights)}`);
  if (o.datum === false) P.page('machineState.datum_set = false');
  if (o.confirm === false) P.sandbox.confirm = () => false;
  const rig = {
    marks: (o.marks || []).slice(), waits: 0, marksAsked: 0, moves: [],
    api: u => {
      rig.moves.push(u);
      if (o.apiThrows && o.apiThrows(u)) throw new Error('the camera did not answer');
      if (u.startsWith('/api/moveto')) return o.moveReply ? o.moveReply(u) : { ok: true };
      if (u.startsWith('/api/camera/light')) { if (o.onLight) o.onLight(); return {}; }
      return {};
    },
    center: () => (o.center === undefined ? true : o.center),
    wait: () => { rig.waits++; P.clock.now += 600; return o.wait ? o.wait(rig, P) : { x: 0, y: 0 }; },
    // o.stopAtMark = n: the n-th marker reading (0 is the first) is taken while STOP is pressed, so it is null
    // and stopCount has moved, as a real STOP leaves it.
    mark: () => {
      const n = rig.marksAsked++;
      if (o.stopAtMark === n) { P.page('stopCount++'); return null; }
      return rig.marks.length ? rig.marks.shift() : null;
    },
  };
  P.sandbox.__rig = rig;
  P.page(`
    api = async (u) => __rig.api(u);
    centerOnMark = async () => __rig.center();
    waitUntilStopped = async (t) => __rig.wait(t);
    settleMark = async () => __rig.mark();
    __rep = null;
    motionRepeatTest().then(() => { __rep = 'returned'; }, e => { __rep = 'threw: ' + (e && e.message); });
  `);
  for (let i = 0; i < 300 && P.page('__rep') === null; i++) await P.settle();
  return { P, rig, outcome: P.page('__rep') };
}
const mk = (dx, dy) => ({ dx_px: dx, dy_px: dy, r_px: 0 });
{
  // Five round trips, the far corner of the safe area, the errors per trip.
  const { P, outcome } = await runRepeatScenario({ marks: [mk(0, 0), mk(0, 0), mk(10, 0), mk(12, 0), mk(11, 0), mk(8, 0), mk(10.26, 0)] });
  const posts = P.j('/api/measurements', 'POST');
  const b = posts.length === 1 ? P.jbody('/api/measurements', 'POST')[0] : {};
  report('a confirmed repeat test that runs to the end writes one record: done, with every trip\'s error (rounded to 0.1 µm) and time',
    outcome === 'returned' && posts.length === 1 && b.kind === 'repeat_test' && b.outcome === 'done' && b.label === 'سطح ۳'
      && b.t_ms === BASE_NOW && b.profile_key === 'L3' && b.verdict.startsWith('✅')
      && JSON.stringify(b.data.errs) === '[10,12,11,8,10.3]' && JSON.stringify(b.data.times) === '[1.2,1.2,1.2,1.2,1.2]'
      && b.data.trips === 5 && b.data.reason === '' && b.data.far.x === 290 && b.data.far.y === 10 && b.data.home.x === 0 && b.data.home.y === 0,
    JSON.stringify(P.jbody('/api/measurements', 'POST')));
  report('...its maximum, mean, noise, the camera scale and the distance agree with the errors',
    Math.abs(b.max_um - 12) < 1e-9 && Math.abs(b.mean_um - 10.252) < 1e-9 && b.noise_um === 0 && b.um_per_px === 1
      && Math.abs(b.distance_mm - Math.hypot(190, -90)) < 1e-9 && Math.abs(b.cycle_s - 1.2) < 1e-9, JSON.stringify(b));
  report('...and the page\'s own history gets its entry, and the button is enabled again', P.page('repeatHistory.length') === 1 && P.el('repeatBtn').disabled === false);
  report('no error from the repeat test', P.journalErrors().length === 0, P.journalErrors().map(String).join(' | '));
}
{
  // The marker is lost after the third round trip: aborted, with its reason, the trips so far.
  const { P } = await runRepeatScenario({ marks: [mk(0, 0), mk(0, 0), mk(10, 0), mk(12, 0), null] });
  const b = P.jbody('/api/measurements', 'POST')[0] || {};
  report('a test whose marker is lost after a trip is recorded aborted, with the reason and the trips made',
    b.outcome === 'aborted' && b.data.reason === 'marker_lost_after_trip' && JSON.stringify(b.data.errs) === '[10,12]' && b.data.trips === 2
      && b.verdict.includes('بعد از برگشت ' + '۳') && !('max_um' in b), JSON.stringify(b));
}
{
  const { P } = await runRepeatScenario({ moveReply: () => ({ error: 'refused' }) });
  const b = P.jbody('/api/measurements', 'POST')[0] || {};
  report('a move the controller refuses ends the test as move_refused, with no trip',
    b.outcome === 'aborted' && b.data.reason === 'move_refused' && b.data.errs.length === 0 && b.verdict === 'حرکت رد شد؛ علتش در پیغام قرمز است.', JSON.stringify(b));
}
{
  const { P } = await runRepeatScenario({ marks: [mk(0, 0), mk(0, 0)], wait: rig => (rig.waits === 2 ? null : { x: 0, y: 0 }) });
  const b = P.jbody('/api/measurements', 'POST')[0] || {};
  report('a trip the gantry does not stop after is recorded as trip_not_stopped, with its place in the text',
    b.outcome === 'aborted' && b.data.reason === 'trip_not_stopped' && b.verdict.includes('در رفت ' + '۱ متوقف شد'), JSON.stringify(b));
}
{
  const { P, outcome } = await runRepeatScenario({ lights: { upper: false, lower: false }, apiThrows: u => u.startsWith('/api/camera/light') });
  const b = P.jbody('/api/measurements', 'POST')[0] || {};
  report('an exception ends the test as exception, recorded aborted, and the error reaches the caller',
    outcome === 'threw: the camera did not answer' && b.outcome === 'aborted' && b.data.reason === 'exception' && b.verdict === '', `${outcome} ${JSON.stringify(b)}`);
}
{
  // STOP while the light comes on: the test stops before its first move, and records that.
  const P = makePage();
  await P.boot();
  P.page(REPEAT_SETUP);
  P.page('machineState.lights = { upper: false, lower: false }');
  const rig = { moves: [], api: u => { rig.moves.push(u); if (u.startsWith('/api/camera/light')) P.page('stopCount++'); return {}; } };
  P.sandbox.__rig = rig;
  P.page(`api = async (u) => __rig.api(u); __rep = null; motionRepeatTest().then(() => { __rep = 'returned'; }, e => { __rep = 'threw'; });`);
  for (let i = 0; i < 100 && P.page('__rep') === null; i++) await P.settle();
  const b = P.jbody('/api/measurements', 'POST')[0] || {};
  report('a STOP before the first move is recorded as stop_before_start, and no move was asked for',
    b.outcome === 'aborted' && b.data.reason === 'stop_before_start' && rig.moves.every(u => !u.startsWith('/api/moveto')), JSON.stringify(b));
}
{
  const { P } = await runRepeatScenario({ center: false });
  const b = P.jbody('/api/measurements', 'POST')[0] || {};
  report('a marker not seen at the start is recorded as marker_not_seen, with the text the page showed',
    b.outcome === 'aborted' && b.data.reason === 'marker_not_seen' && b.verdict === P.page('MARK_NOT_SEEN'), JSON.stringify(b));
}
{
  const { P } = await runRepeatScenario({ datum: false });
  report('a test refused before it is confirmed (no reset yet) records nothing', P.j('/api/measurements', 'POST').length === 0
    && P.el('repeatInfo').textContent === 'اول «⟲ ریست» را بزنید.');
}
{
  const { P } = await runRepeatScenario({ confirm: false });
  report('a test the operator does not confirm records nothing', P.j('/api/measurements', 'POST').length === 0);
}
{
  // STOP while the marker is settled before the first trip: the test ends there, as stop_during_test, with
  // the page's STOP text. The camera advice is not shown, and no trip is asked for.
  const { P, rig } = await runRepeatScenario({ marks: [], stopAtMark: 0 });
  const b = P.jbody('/api/measurements', 'POST')[0] || {};
  report('a STOP while the marker is settled ends the test as stop_during_test, not as a marker the camera cannot see',
    b.outcome === 'aborted' && b.data.reason === 'stop_during_test' && b.verdict === P.page('STOP_DURING_TEST')
      && P.el('repeatInfo').textContent === P.page('STOP_DURING_TEST') && rig.moves.filter(u => u.startsWith('/api/moveto')).length === 1,
    JSON.stringify(b));
}
{
  // STOP while the marker is settled after the second round trip: the first trip's error stands, and the
  // second is not recorded. Five moves in all (the marker, then out and back twice), none after the stop.
  const { P, rig } = await runRepeatScenario({ marks: [mk(0, 0), mk(0, 0), mk(10, 0)], stopAtMark: 3 });
  const b = P.jbody('/api/measurements', 'POST')[0] || {};
  report('a STOP at the settle after the second round trip keeps the first trip\'s error and ends as stop_during_test',
    b.outcome === 'aborted' && b.data.reason === 'stop_during_test' && JSON.stringify(b.data.errs) === '[10]' && b.data.trips === 1
      && b.verdict === P.page('STOP_DURING_TEST') && rig.moves.filter(u => u.startsWith('/api/moveto')).length === 5, JSON.stringify(b));
}
{
  // STOP while a trip is under way: the trip is not recorded, and the return is not asked for.
  const { P, rig } = await runRepeatScenario({ marks: [mk(0, 0), mk(0, 0)],
    wait: (rig, P) => { if (rig.waits === 2) { P.page('stopCount++'); return null; } return { x: 0, y: 0 }; } });
  const b = P.jbody('/api/measurements', 'POST')[0] || {};
  report('a STOP while a trip is under way ends the test as stop_during_test, and no return move is asked for',
    b.outcome === 'aborted' && b.data.reason === 'stop_during_test' && b.data.errs.length === 0 && b.verdict === P.page('STOP_DURING_TEST')
      && rig.moves.filter(u => u.startsWith('/api/moveto')).length === 2, JSON.stringify(b));
}

// =========================================================================================
// 17. The wobble record: the four points, the failed test's points, the camera's unverified scale
// =========================================================================================
{
  // The camera's answers come from a queue; every other request goes to the page's own stand-ins.
  const cam = { replies: [] };
  const P = makePage();
  await P.boot();
  P.el('calibNozSelect').value = '3';
  // The page's copy of the calibration table, with nozzle 3 measured before (an old phase of 40 that a new test must replace).
  P.page("calibData = { offset_frame: 'nozzle_1', nozzles: { 3: { id: 3, letter: 'C', offset_x_mm: 1.5, wobble_um: null, runout_phase_deg: 40, wobble_phase_deg: 25, certified_0201: false, calibrated: true } } }");
  // A fresh reading unless the test says otherwise: online, 100 ms old (the camera's own stale limit is 1.5 s).
  P.sandbox.__cam = async () => ({ json: async () => ({ online: true, age_ms: 100, ...(cam.replies.shift() || { detected: false }) }) });
  P.page(`
    rotateNozDeg = async () => ({});
    var __origFetch = fetch;
    fetch = (u, o) => (String(u).startsWith('http://localhost:8082/') ? __cam(u) : __origFetch(u, o));
  `);
  // Runs the test with these answers; resolves to how it ended.
  const run = async replies => {
    cam.replies = replies.slice();
    P.page('__wob = null; run4PointRunoutTest().then(() => { __wob = "returned"; }, e => { __wob = "threw: " + e; });');
    for (let i = 0; i < 200 && P.page('__wob') === null; i++) await P.advance(100);
    return P.page('__wob');
  };
  const done = await run([{ detected: true, dx_um: 10, dy_um: 0 }, { detected: true, dx_um: 0, dy_um: 10 },
    { detected: true, dx_um: -10, dy_um: 0 }, { detected: true, dx_um: 0, dy_um: -10 }]);
  const w = P.J.posts.filter(p => p.path === '/api/measurements' && p.body.kind === 'wobble');
  const b = w.length === 1 ? w[0].body : {};
  report('a wobble test with four points writes one done record: the points by angle, the wobble, the subject and the time',
    done === 'returned' && w.length === 1 && b.outcome === 'done' && b.wobble_um === 14.1 && b.subject === 'nozzle:3' && b.label === 'نازل ۳'
      && b.t_ms === BASE_NOW && JSON.stringify(b.data.points.map(p => p.deg)) === '[0,90,180,270]' && b.data.seen === 4
      && b.data.certified_0201 === false && b.data.reason === '' && b.data.nozzle === 3, JSON.stringify(b));
  // The four points are a circle of 10 um about the centre, with the 0-degree point on the +X axis: the phase is 0.0 (step 4).
  report('...its verdict says the camera scale is not verified and gives the phase, and the page shows the same figures',
    b.verdict === 'لنگی شفت: ' + P.page('faNum(14.1)') + ' µm (مقیاس دوربین تأیید نشده) · فاز: ' + P.page("faNum('0.0')") + '° (فریم تصویر دوربین تأیید نشده؛ ثبت‌شده، به چرخش اعمال نمی‌شود)'
      && P.el('wobbleResult').textContent === 'لنگی شفت: 14.1 µm · فاز: 0.0° (فریم تصویر دوربین تأیید نشده؛ ثبت‌شده، به چرخش اعمال نمی‌شود)', JSON.stringify(b.verdict));
  report('the phase is stored in the page\'s table copy next to the wobble, the old phase is replaced, and no other field is set',
    P.page('calibData.nozzles[3].runout_phase_deg') === 0 && P.page('calibData.nozzles[3].wobble_um') === 14.1 && P.page('calibData.nozzles[3].certified_0201') === false
      && P.page('calibData.nozzles[3].offset_x_mm') === 1.5 && P.page('calibData.nozzles[3].calibrated') === true && P.page('calibData.nozzles[3].letter') === 'C'
      && P.page('calibData.nozzles[3].runout_phase_deg') !== 40 && P.page('calibData.nozzles[3].wobble_phase_deg') === 25);
  const f = await run([{ detected: true, dx_um: 10, dy_um: 0 }, { detected: false }, { detected: true, dx_um: -10, dy_um: 0 }, { detected: false }]);
  const wf = P.J.posts.filter(p => p.path === '/api/measurements' && p.body.kind === 'wobble').slice(1);
  const bf = wf.length === 1 ? wf[0].body : {};
  // The on-screen line is the page's own text from before the journal, and it writes the count with Latin digits
  // (`${pts.length}`); the record's verdict uses Persian digits. Both are checked as they are written.
  report('a test with two points seen is recorded failed, with the two points and no wobble',
    f === 'returned' && wf.length === 1 && bf.outcome === 'failed' && bf.data.points.length === 2 && bf.data.seen === 2 && bf.data.reason === 'points_missing'
      && bf.verdict === 'تست ناموفق: فقط ۲ از ۴ نقطه دیده شد'
      && !('wobble_um' in bf) && P.el('wobbleResult').textContent === 'تست ناموفق: فقط 2 از ۴ نقطه دیده شد', JSON.stringify(bf));
  // A four-point test whose points show no runout (every point at one place): the phase is null, the page and the record say why, the figure is
  // written as 0 µm, and the table copy holds null, not the old phase of 40.
  const z = await run([{ detected: true, dx_um: 5, dy_um: 5 }, { detected: true, dx_um: 5, dy_um: 5 }, { detected: true, dx_um: 5, dy_um: 5 }, { detected: true, dx_um: 5, dy_um: 5 }]);
  const wz = P.J.posts.filter(p => p.path === '/api/measurements' && p.body.kind === 'wobble').slice(2);
  const bz = wz.length === 1 ? wz[0].body : {};
  report('a four-point test with no runout gives no phase: the record says why, the page says why, and the table copy holds null',
    z === 'returned' && wz.length === 1 && bz.outcome === 'done' && bz.wobble_um === 0 && bz.verdict.includes('· فاز: نامعلوم، لنگی کمتر از ۱ µm است')
      && P.el('wobbleResult').textContent.startsWith('لنگی شفت: 0 µm · فاز: نامعلوم، ') && P.page('calibData.nozzles[3].runout_phase_deg') === null
      && P.page('calibData.nozzles[3].wobble_phase_deg') === 25,
    JSON.stringify(bz));
  report('no error from the wobble test', P.journalErrors().length === 0, P.journalErrors().map(String).join(' | '));
}
{
  // The four-point test's own checks (production-cycle plan step 4): a reading is a point only when the camera is online and its offset is no older than
  // 1.5 s; a refused turn stops the sequence and reads no camera; a refused return to zero records the test failed and stores nothing; and
  // points that are not on one circle give no phase, and the record and the page say why.
  const cam = { replies: [], calls: 0 };
  const P = makePage();
  await P.boot();
  P.el('calibNozSelect').value = '3';
  const seed = "calibData = { offset_frame: 'nozzle_1', nozzles: { 3: { id: 3, letter: 'C', offset_x_mm: 1.5, wobble_um: null, runout_phase_deg: 40, wobble_phase_deg: 25, certified_0201: false, calibrated: true } } }";
  P.page(seed);
  P.sandbox.__cam = async () => { cam.calls++; return { json: async () => ({ online: true, age_ms: 100, ...(cam.replies.shift() || { detected: false }) }) }; };
  P.sandbox.__rots = [];
  P.page(`
    var __origFetch = fetch;
    fetch = (u, o) => (String(u).startsWith('http://localhost:8082/') ? __cam(u) : __origFetch(u, o));
  `);
  const wobbles = () => P.J.posts.filter(p => p.path === '/api/measurements' && p.body.kind === 'wobble');
  const runWith = async (rotation, replies) => {
    P.page(seed);
    P.sandbox.__rots = [];
    cam.replies = replies.slice();
    cam.calls = 0;
    P.page(`rotateNozDeg = ${rotation}; __wob = null; run4PointRunoutTest().then(() => { __wob = 'returned'; }, e => { __wob = 'threw: ' + e; });`);
    for (let i = 0; i < 200 && P.page('__wob') === null; i++) await P.advance(100);
    await P.settle();
    return P.page('__wob');
  };
  const four = [{ detected: true, dx_um: 10, dy_um: 0 }, { detected: true, dx_um: 0, dy_um: 10 },
    { detected: true, dx_um: -10, dy_um: 0 }, { detected: true, dx_um: 0, dy_um: -10 }];
  const before = wobbles().length;
  const stale = await runWith('async (noz, deg) => { __rots.push(deg); return {}; }', [
    { detected: true, dx_um: 10, dy_um: 0 },
    { detected: true, dx_um: 0, dy_um: 10, age_ms: 2000 },
    { detected: true, dx_um: -10, dy_um: 0 },
    { detected: true, dx_um: 0, dy_um: -10, online: false }]);
  const sb = wobbles().slice(before).map(p => p.body)[0] || {};
  report('a stale reading (2 s old) and an offline reading are not points: the test fails with the two fresh points, and says how many readings were not fresh',
    stale === 'returned' && sb.outcome === 'failed' && sb.data.reason === 'points_missing' && JSON.stringify(sb.data.points.map(p => p.deg)) === '[0,180]'
      && sb.verdict === 'تست ناموفق: فقط ۲ از ۴ نقطه دیده شد (۲ عکس از دوربین تازه نبود)'
      && P.el('wobbleResult').textContent === 'تست ناموفق: فقط 2 از ۴ نقطه دیده شد (2 عکس از دوربین تازه نبود)' && !('wobble_um' in sb)
      && P.page('calibData.nozzles[3].runout_phase_deg') === 40, JSON.stringify(sb));
  const refused = await runWith("async (noz, deg) => { __rots.push(deg); return deg === 90 ? { error: 'refused' } : {}; }", four);
  const rb = wobbles().slice(before + 1).map(p => p.body)[0] || {};
  report('a refused turn to 90 degrees ends the test: no camera read follows it, the record is aborted as rotation_refused, and nothing is stored',
    refused === 'returned' && JSON.stringify(P.page('__rots')) === '[0,90]' && cam.calls === 1 && rb.outcome === 'aborted' && rb.data.reason === 'rotation_refused'
      && rb.verdict.includes('چرخش نازل به ۹۰° رد شد') && !('wobble_um' in rb) && P.page('calibData.nozzles[3].runout_phase_deg') === 40
      && P.page('calibData.nozzles[3].wobble_um') === null && P.el('btnRunoutTest').disabled === false, JSON.stringify(rb));
  const back = await runWith("async (noz, deg) => { __rots.push(deg); return deg === 0 && __rots.length > 1 ? undefined : {}; }", four);
  const bb = wobbles().slice(before + 2).map(p => p.body)[0] || {};
  report('a return to zero that the server does not answer records the test failed, stores no wobble and no phase, and says so',
    back === 'returned' && JSON.stringify(P.page('__rots')) === '[0,90,180,270,0]' && bb.outcome === 'failed' && bb.data.reason === 'rotation_refused'
      && bb.verdict === 'تست ناموفق: برگشت نازل به صفر رد شد؛ هیچ مقداری ذخیره نشد.' && !('wobble_um' in bb)
      && P.page('calibData.nozzles[3].runout_phase_deg') === 40 && P.el('wobbleResult').textContent === 'تست ناموفق: برگشت نازل به صفر رد شد - چیزی ذخیره نشد',
    JSON.stringify(bb));
  // Four points on an ellipse-like spread (radii 10 and 5 about their mean): the wobble is still written, but the phase is null and the
  // reason says the points are not on one circle.
  const off = await runWith('async (noz, deg) => ({})', [
    { detected: true, dx_um: 10, dy_um: 0 }, { detected: true, dx_um: 0, dy_um: 5 },
    { detected: true, dx_um: -10, dy_um: 0 }, { detected: true, dx_um: 0, dy_um: -5 }]);
  const ob = wobbles().slice(before + 3).map(p => p.body)[0] || {};
  report('four points off one circle: the wobble is written, the phase is null with the reason, and the table holds no phase',
    off === 'returned' && ob.outcome === 'done' && ob.wobble_um === 11.2 && ob.verdict.includes('· فاز: نامعلوم، نقطه‌ها روی یک دایره حول محور نیستند')
      && P.page('calibData.nozzles[3].runout_phase_deg') === null && P.el('wobbleResult').textContent.includes('فاز: نامعلوم، نقطه‌ها روی یک دایره'),
    JSON.stringify(ob));
  report('no error from the four-point checks', P.journalErrors().length === 0, P.journalErrors().map(String).join(' | '));
}
{
  // A STOP after the first point: the sequence ends at its next check, the nozzle is not turned on or back
  // to zero after the stop, and the record is aborted with the page's own stop text.
  const P = makePage();
  await P.boot();
  P.el('calibNozSelect').value = '3';
  const cam = { replies: [{ detected: true, dx_um: 10, dy_um: 0, online: true, age_ms: 100 }], calls: 0 };
  P.sandbox.__cam = async () => { cam.calls++; return { json: async () => cam.replies.shift() || { detected: false, online: true, age_ms: 100 } }; };
  P.sandbox.__rots = [];
  P.page(`
    rotateNozDeg = async (noz, deg) => { __rots.push(deg); if (deg === 90) stopCount++; return {}; };
    var __origFetch = fetch;
    fetch = (u, o) => (String(u).startsWith('http://localhost:8082/') ? __cam(u) : __origFetch(u, o));
    __wob = null;
    run4PointRunoutTest().then(() => { __wob = 'returned'; }, e => { __wob = 'threw: ' + e; });
  `);
  for (let i = 0; i < 200 && P.page('__wob') === null; i++) await P.advance(100);
  await P.settle();
  const w = P.J.posts.filter(p => p.path === '/api/measurements' && p.body.kind === 'wobble');
  const b = w.length === 1 ? w[0].body : {};
  report('a STOP during the wobble sequence ends it at the next check: no rotation after the stop, no return to zero, and the record is aborted as stop_during_test',
    P.page('__wob') === 'returned' && JSON.stringify(P.page('__rots')) === '[0,90]' && cam.calls === 1 && w.length === 1 && b.outcome === 'aborted'
      && b.data.reason === 'stop_during_test' && b.data.points.length === 1 && b.verdict === P.page('WOBBLE_STOPPED')
      && P.el('wobbleResult').textContent === P.page('WOBBLE_STOPPED') && P.el('btnRunoutTest').disabled === false && !('wobble_um' in b),
    JSON.stringify(b));
  report('no error from the stopped wobble test', P.journalErrors().length === 0, P.journalErrors().map(String).join(' | '));
}
{
  // A STOP during a camera read: the point that read gave is kept, and the next nozzle is not turned to.
  const P = makePage();
  await P.boot();
  P.el('calibNozSelect').value = '3';
  const cam = { calls: 0 };
  P.sandbox.__cam = async () => { cam.calls++; P.page('stopCount++'); return { json: async () => ({ detected: true, dx_um: 10, dy_um: 0, online: true, age_ms: 100 }) }; };
  P.sandbox.__rots = [];
  P.page(`
    rotateNozDeg = async (noz, deg) => { __rots.push(deg); return {}; };
    var __origFetch = fetch;
    fetch = (u, o) => (String(u).startsWith('http://localhost:8082/') ? __cam(u) : __origFetch(u, o));
    __wob = null;
    run4PointRunoutTest().then(() => { __wob = 'returned'; }, e => { __wob = 'threw: ' + e; });
  `);
  for (let i = 0; i < 200 && P.page('__wob') === null; i++) await P.advance(100);
  await P.settle();
  const w = P.J.posts.filter(p => p.path === '/api/measurements' && p.body.kind === 'wobble');
  const b = w.length === 1 ? w[0].body : {};
  report('a STOP during a camera read ends the sequence before the next nozzle is turned to, and records it as stop_during_test',
    P.page('__wob') === 'returned' && JSON.stringify(P.page('__rots')) === '[0]' && cam.calls === 1 && w.length === 1
      && b.outcome === 'aborted' && b.data.reason === 'stop_during_test', JSON.stringify(b));
}
{
  // An exception in the sequence (none is expected: api() catches its own errors): the button is enabled
  // again, the test is recorded aborted with reason exception, and the error still reaches the caller.
  const P = makePage();
  await P.boot();
  P.el('calibNozSelect').value = '3';
  P.page(`
    rotateNozDeg = async () => { throw new Error('the rotation failed'); };
    __wob = null;
    run4PointRunoutTest().then(() => { __wob = 'returned'; }, e => { __wob = 'threw: ' + e.message; });
  `);
  for (let i = 0; i < 200 && P.page('__wob') === null; i++) await P.advance(100);
  await P.settle();
  const w = P.J.posts.filter(p => p.path === '/api/measurements' && p.body.kind === 'wobble');
  const b = w.length === 1 ? w[0].body : {};
  report('an exception in the wobble sequence re-enables its button, is recorded aborted as exception, and reaches the caller',
    P.page('__wob') === 'threw: the rotation failed' && P.el('btnRunoutTest').disabled === false && w.length === 1
      && b.outcome === 'aborted' && b.data.reason === 'exception' && b.verdict === '', JSON.stringify(b));
}

// =========================================================================================
// 18. The runner's records: run.start, run.end and run.paused, and the production record's run_uid
// =========================================================================================
{
  const P = makePage();
  await P.boot();
  P.page("jobProblems = () => []; jobName = 'Board A';");
  const evs = kind => P.J.posts.filter(p => p.path === '/api/page-event' && p.body && p.body.kind === kind);
  const prodRecs = () => P.requests.filter(r => r.origin === 'localhost:8080' && r.pathname === '/api/production/record');
  // Every start below is made as startAutoJob and handStepOnce make it: runAbort is cleared before prepareRun.
  // journalRunBegin refuses to start a run while runAbort is set, so a start made without the reset would be
  // recorded as nothing, and this section would then fail for the wrong reason.

  const ok1 = await P.page('runAbort = false; prepareRun()');
  const s1 = evs('run.start');
  const uid1 = s1.length === 1 ? s1[0].body.data.run_uid : null;
  report('a run starts its record once its marks are read: run_uid, the job, the panel, the start time and its key',
    ok1 === true && s1.length === 1 && typeof uid1 === 'string' && uid1.length > 0 && s1[0].body.data.kind === 'route_test'
      && s1[0].body.data.job_name === 'Board A' && s1[0].body.data.panel === '1x1' && s1[0].body.data.boards_planned === 0
      && s1[0].body.data.started_ms === s1[0].body.t_ms && s1[0].body.data.job_key === P.page('shortHash(runKey)') && P.page('runJ.uid') === uid1,
    JSON.stringify(s1.map(p => p.body)));

  P.page('runClock.moves = 2; runClock.activeMs = 5000; runClock.distMm = 40; runClock.motionMs = 3000; runClock.dwellMs = 500; runClock.maxMoveMs = 900;');
  await P.page('finishRun()');
  await P.settle();
  const pr = prodRecs().slice(-1)[0];
  const prb = pr ? JSON.parse(pr.body) : {};
  report('the production record of a finished run carries the run_uid of its run.start, and the finished run gets no run.end',
    !!pr && prb.run_uid === uid1 && prb.kind === 'route_test' && prb.job === 'Board A' && prb.placements === 2
      && evs('run.end').length === 0 && P.page('runJ') === null, pr ? pr.body.slice(0, 200) : 'no record');

  P.page("jobName = ''");
  await P.page('runAbort = false; prepareRun()');
  const s2 = evs('run.start').slice(-1)[0];
  report('without a job name the run is called by its parts: «۰ قطعه» with no part on the panel', s2.body.data.job_name === P.page("faNum(0) + ' قطعه'"));
  P.page('stopAutoJob()');
  P.page('stopAutoJob()');
  await P.settle();
  const e1 = evs('run.end');
  report('a stop ends the run as cancelled, with how far it got and why, and a second stop ends nothing more',
    e1.length === 1 && e1[0].body.data.run_uid === s2.body.data.run_uid && e1[0].body.data.end_state === 'cancelled'
      && e1[0].body.data.reached === 0 && e1[0].body.data.why === 'stop' && P.page('runJ') === null, JSON.stringify(e1.map(p => p.body)));

  await P.page('runAbort = false; prepareRun()');
  await P.settle();   // the page posts in the background: the record is read once it has gone
  const s3 = evs('run.start').slice(-1)[0];
  P.page('pauseAutoJob()');
  report('a pause of a run that was not going records nothing, and the run stays open',
    evs('run.paused').length === 0 && P.page('runJ') !== null && P.page('runJ.uid') === s3.body.data.run_uid);
  P.page('autoRunning = true; pauseAutoJob()');
  await P.settle();
  const pz = evs('run.paused');
  report('a pause of a running run is recorded as paused, under the same run_uid, with where it stood',
    pz.length === 1 && pz[0].body.data.run_uid === s3.body.data.run_uid && pz[0].body.data.reached === 0 && P.page('runJ.uid') === s3.body.data.run_uid);
  P.page('runList = [{ k: 0, i: 0 }, { k: 0, i: 1 }]; autoIndex = 1; runKey = runStructureKey();');
  const starts0 = evs('run.start').length, ends0 = evs('run.end').length;
  await P.page('runAbort = false; prepareRun()');
  await P.settle();
  report('resuming past the first placement goes on under the same run_uid: no new run.start and no run.end',
    evs('run.start').length === starts0 && evs('run.end').length === ends0 && P.page('runJ.uid') === s3.body.data.run_uid);
  P.page("runKey = 'a list that was replaced'");
  await P.page('runAbort = false; prepareRun()');
  await P.settle();
  const s4 = evs('run.start').slice(-1)[0];
  const e2 = evs('run.end').slice(-1)[0];
  report('a new list replaces the paused run: it ends as replaced after one placement, and the new run starts',
    e2.body.data.why === 'replaced' && e2.body.data.run_uid === s3.body.data.run_uid && e2.body.data.reached === 1
      && s4.body.data.run_uid !== s3.body.data.run_uid && P.page('runJ.uid') === s4.body.data.run_uid);

  P.page('stopAutoJob()');
  await P.settle();
  const endsBefore = evs('run.end').length;
  P.page('fiducials.marks = [{ x: 1, y: 1 }, null]; readFiducials = async () => false;');
  const startsBefore = evs('run.start').length;
  const pr2 = await P.page('runAbort = false; prepareRun()');
  report('a run whose marks cannot be read starts nothing, so there is nothing to end',
    pr2 === false && evs('run.start').length === startsBefore && evs('run.end').length === endsBefore && P.page('runJ') === null);
  P.page('fiducials.marks = [null, null];');

  await P.page('runAbort = false; prepareRun()');
  await P.settle();
  const s5 = evs('run.start').slice(-1)[0];
  P.page('runClock.moves = 0');
  const recsBefore = prodRecs().length;
  await P.page('finishRun()');
  await P.settle();
  const e3 = evs('run.end').slice(-1)[0];
  report('a run with no moves ends as no_moves, and gives no production record',
    e3.body.data.why === 'no_moves' && e3.body.data.run_uid === s5.body.data.run_uid && prodRecs().length === recsBefore && P.page('runJ') === null);

  // A STOP during the LAST mark's read: readFiducials checks runAbort only before each mark, so the read still
  // returns true. prepareRun must refuse to start the run: there is then no run.start, and nothing to end.
  P.page("fiducials.marks = [{ x: 1, y: 1 }, null]; readFiducials = async () => { stopAutoJob(); return true; };");
  const sbStop = evs('run.start').length, ebStop = evs('run.end').length;
  const prStop = await P.page('runAbort = false; prepareRun()');
  await P.settle();
  report('a STOP during the last fiducial read starts no run: prepareRun refuses, with no run.start and nothing to end',
    prStop === false && evs('run.start').length === sbStop && evs('run.end').length === ebStop && P.page('runJ') === null
      && P.page('autoRunning') === false, JSON.stringify(evs('run.start').slice(-1).map(p => p.body)));
  // The second check, inside journalRunBegin: a run already stopped, paused or cancelled starts nothing.
  P.page('runAbort = true; journalRunBegin(); runAbort = false;');
  await P.settle();
  report('journalRunBegin writes no run.start while the run is stopped, paused or cancelled',
    evs('run.start').length === sbStop && P.page('runJ') === null);
  // A global STOP (the STOP button, which moves stopCount and not runAbort) during the last read is the same.
  P.page("fiducials.marks = [{ x: 1, y: 1 }, null]; readFiducials = async () => { stopCount++; return true; };");
  const prGlobal = await P.page('runAbort = false; prepareRun()');
  await P.settle();
  report('a global STOP during the last fiducial read starts no run either',
    prGlobal === false && evs('run.start').length === sbStop && evs('run.end').length === ebStop && P.page('runJ') === null);
  report('no error from the runner\'s records', P.journalErrors().length === 0, P.journalErrors().map(String).join(' | '));
}
{
  // A global STOP is not the cancel button. The placement step it lands in fails, and the runner pauses the run,
  // which stays open: run.paused is recorded, with no run.end. The cancel button (⏹ لغو) then ends it.
  const P2 = makePage();
  await P2.boot();
  P2.page("jobProblems = () => []; jobName = 'Board G';");
  const ev2 = kind => P2.J.posts.filter(p => p.path === '/api/page-event' && p.body && p.body.kind === kind);
  await P2.page('runAbort = false; prepareRun()');
  await P2.settle();
  const uidG = P2.page('runJ.uid');
  P2.page("runList = [{ k: 0, i: 0 }, { k: 0, i: 1 }]; autoIndex = 0; autoRunning = true;"
    + " executePlacementStep = async () => { emergencyStop(); return false; };");
  await P2.page('runNextStep(++runGen)');
  await P2.settle();
  const paused = ev2('run.paused');
  report('a global STOP during a run is recorded as run.paused, under the run\'s run_uid, with where it stood',
    paused.length === 1 && paused[0].body.data.run_uid === uidG && paused[0].body.data.reached === 0
      && P2.requests.some(r => r.pathname === '/api/stop') && P2.page('autoRunning') === false, JSON.stringify(paused.map(p => p.body)));
  report('...and the run stays open: no run.end, and the run is still the page\'s run', ev2('run.end').length === 0 && P2.page('runJ.uid') === uidG);
  P2.page('stopAutoJob()');
  await P2.settle();
  const ended = ev2('run.end');
  report('the cancel button ends the paused run as cancelled, why stop, with the same run_uid',
    ended.length === 1 && ended[0].body.data.run_uid === uidG && ended[0].body.data.end_state === 'cancelled'
      && ended[0].body.data.why === 'stop' && ended[0].body.data.reached === 0 && P2.page('runJ') === null, JSON.stringify(ended.map(p => p.body)));
  report('no error from the global STOP during a run', P2.journalErrors().length === 0, P2.journalErrors().map(String).join(' | '));
}
{
  // readFiducials itself, not stubbed: locateMark stands in for the camera and counts the marks it is asked for.
  // The read with no STOP is the control: the two STOP cases fail only because of the STOP.
  const P = makePage();
  await P.boot();
  P.page(`
    machineState.datum_set = true;
    machineState.gantry_cfg = { cam_xx: 1000, cam_yy: 1000, cam_xy: 0, cam_yx: 0, mark_x_mm: 0, mark_y_mm: 0 };
    machineState.lights = { upper: true, lower: false };
    boardOrigin = { x: 0, y: 0 };
    fiducials.marks = [{ x: 10, y: 10 }, { x: 200, y: 150 }];
    locateMark = async (N, label) => { __locs++; if (__locs === __stopAt) stopCount++; return { x: N.x, y: N.y, d_mm: 0 }; };
  `);
  P.page('__locs = 0');
  P.sandbox.__stopAt = 0;
  const clean = await P.page('readFiducials({ fromRunner: true })');
  report('the fiducial read with no STOP reads both marks and keeps its result (the control for the two below)',
    clean === true && P.page('__locs') === 2 && P.page('fidResult') !== null, `${clean} ${P.page('__locs')}`);
  P.page('__locs = 0');
  P.sandbox.__stopAt = 1;
  const early = await P.page('readFiducials({ fromRunner: true })');
  report('a STOP during the first mark ends the read before the second mark is moved to, with no result',
    early === false && P.page('__locs') === 1 && P.page('fidResult') === null, `${early} ${P.page('__locs')}`);
  P.page('__locs = 0');
  P.sandbox.__stopAt = 2;
  const late = await P.page('readFiducials({ fromRunner: true })');
  report('a STOP during the last mark\'s read leaves no result, and the read returns false',
    late === false && P.page('__locs') === 2 && P.page('fidResult') === null, `${late} ${P.page('__locs')}`);
  report('no error from the fiducial reads', P.journalErrors().length === 0, P.journalErrors().map(String).join(' | '));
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
        const xlsxUrl = new URL(P.el('jXlsx').href);
        const xl = await fetch(`http://127.0.0.1:${real.port}${xlsxUrl.pathname}${xlsxUrl.search}`, { headers: { Origin: 'http://localhost:8080' } });
        const xlBytes = Buffer.from(await xl.arrayBuffer());
        const parts = zipTexts(xlBytes);
        report('the workbook link\'s query is one the real service exports: an .xlsx zip, right to left, with the same rows as the CSV',
          xl.status === 200 && xl.headers.get('content-type') === 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'
          && /attachment; filename="smt-events-\d{8}-\d{6}Z\.xlsx"/.test(xl.headers.get('content-disposition') || '')
          && xlBytes[0] === 0x50 && xlBytes[1] === 0x4B && Object.keys(parts).length === 7
          && (parts['xl/sharedStrings.xml'] || '').includes('paging 125') && !(parts['xl/sharedStrings.xml'] || '').includes('paging 99')
          && /rightToLeft="1"/.test(parts['xl/worksheets/sheet1.xml'] || ''), `${xl.status} ${xl.headers.get('content-type')} ${Object.keys(parts).join(',')}`);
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

      // Step 10 against the real service: the records the page writes (a repeat test, an aborted one, a
      // wobble test, the one-time move of the browser's history, a run and its production line, the
      // shifts and a reset) are stored under the keys the page sent, and read back the way the page shows them.
      if (dbOk) {
        const dv = (path, qs) => direct(path + (qs || '')).then(r => r.json());
        const at = P.page('Date.now()');
        P.page(`journalRepeatRecord({ t_ms: ${at - 600000}, label: 'دقت واقعی', far: [290, 10], dist: 210.2, profile: { level: 3 }, profileKey: 'L3', outcome: 'done', reason: '', verdict: 'خوب', errs: [10, 12, 11, 8, 9], times: [1.2, 1.25], home: { x: 0, y: 0 }, umPerPx: 1, noise: 0, cycle: 1.22, max: 12, mean: 10.4 })`);
        P.page(`journalRepeatRecord({ t_ms: ${at - 500000}, label: 'دقت واقعی ناتمام', far: [290, 10], dist: 210.2, profile: { level: 3 }, profileKey: 'L3', outcome: 'aborted', reason: 'marker_lost_after_trip', verdict: 'بعد از برگشت ۲ نشانگر دیده نشد', errs: [10, 12], times: [1.2, 1.2], home: null, umPerPx: 1, noise: 0, cycle: undefined, max: undefined, mean: undefined })`);
        P.page(`journalWobbleRecord({ t_ms: ${at - 400000}, label: 'نازل ۳ واقعی', subject: 'nozzle:3', nozzle: 3, points: [{ deg: 0, dx: 10, dy: 0 }, { deg: 90, dx: 0, dy: 10 }, { deg: 180, dx: -10, dy: 0 }, { deg: 270, dx: 0, dy: -10 }], outcome: 'done', wobble: 14.1, reason: '', verdict: 'لنگی شفت' })`);
        const drained = await waitFor(() => P.outbox() && P.outbox().items.length === 0, 10000);
        // The service answers a POST once the event is in its spool; its row reaches the table a moment later.
        const measNow = async () => (await dv('/api/measurements', '?limit=500')).measurements || [];
        await waitFor(async () => { const m = await measNow(); return ['دقت واقعی', 'دقت واقعی ناتمام', 'نازل ۳ واقعی'].every(l => m.some(x => x.label === l)); }, 15000, 150);
        const mrows = await measNow();
        const dRow = mrows.find(m => m.label === 'دقت واقعی');
        const cRow = mrows.find(m => m.label === 'دقت واقعی ناتمام');
        const wRow = mrows.find(m => m.label === 'نازل ۳ واقعی');
        report('the page\'s repeat tests are stored with their trips and maximum, and the aborted one with its reason',
          !!drained && !!dRow && dRow.kind === 'repeat_test' && dRow.outcome === 'done' && dRow.max_um === 12 && dRow.um_per_px === 1
            && JSON.stringify(dRow.data.data.errs) === '[10,12,11,8,9]' && dRow.data.data.trips === 5
            && !!cRow && cRow.outcome === 'aborted' && cRow.data.data.reason === 'marker_lost_after_trip' && cRow.max_um === null,
          JSON.stringify([dRow && dRow.data, cRow && cRow.data]));
        report('the page\'s wobble test is stored with its four points and wobble_um, and says the camera scale is not verified',
          !!wRow && wRow.kind === 'wobble' && wRow.subject === 'nozzle:3' && wRow.data.wobble_um === 14.1
            && wRow.data.data.points.length === 4 && wRow.data.data.certified_0201 === false, JSON.stringify(wRow && wRow.data));
        P.page('journalMeasReload()');
        const shown = await waitFor(() => P.el('jMeasTable').innerHTML.includes('دقت واقعی ناتمام'), 10000, 100);
        report('«📏 اندازه‌گیری‌ها» shows them from the real service, the aborted one amber', !!shown && P.el('jMeasTable').innerHTML.includes('<tr class="j-warn">'));

        // The runner: a run started and stopped, then a finished run whose production line is appended to
        // production-log.jsonl as the server appends it. The service joins the two by run_uid.
        P.page("jobProblems = () => []; jobName = 'تست واقعی مسیر';");
        const runOk = await P.page('runAbort = false; prepareRun()');
        const stoppedUid = P.page('runJ.uid');
        P.page('stopAutoJob()');
        const stoppedRow = await waitFor(async () => (await dv('/api/runs', '?kind=route_test&limit=500')).runs.find(r => r.run_uid === stoppedUid && r.end_state === 'cancelled'), 10000, 100);
        report('a run the page starts and stops is kept by the service under its run_uid, as cancelled', runOk === true && !!stoppedRow && stoppedRow.job_name === 'تست واقعی مسیر',
          JSON.stringify(stoppedRow || null));
        await P.page('runAbort = false; prepareRun()');
        const doneUid = P.page('runJ.uid');
        P.page('runClock.moves = 2; runClock.activeMs = 5000; runClock.distMm = 40; runClock.motionMs = 3000');
        await P.page('finishRun()');
        await P.settle();
        const recReq = P.requests.filter(r => r.origin === 'localhost:8080' && r.pathname === '/api/production/record').slice(-1)[0];
        appendFileSync(join(codeDir, 'production-log.jsonl'), recReq.body + '\n');
        const doneRow = await waitFor(async () => (await dv('/api/runs', '?kind=route_test&limit=500')).runs.find(r => r.run_uid === doneUid && r.end_state === 'completed'), 15000, 150);
        report('the production line the page sends joins its run.start by run_uid: one completed run, with its placements',
          !!doneRow && doneRow.placements === 2 && doneRow.job_name === 'تست واقعی مسیر', JSON.stringify(doneRow || null));
        const yday = P.page('journalDayName(Date.now() - 86400000)'), tday = P.page('journalDayName(Date.now())');
        const rep = await dv('/api/production/report', `?from=${yday}&to=${tday}&group=day&kind=route_test`);
        report('the production report counts that run once, and lists the stopped one apart',
          rep.totals.runs === 1 && rep.totals.placements === 2 && (rep.cancelled_runs || []).some(r => r.run_uid === stoppedUid) && (rep.open_runs || []).length === 0,
          JSON.stringify(rep.totals));

        // The shifts the editor saves, and a reset.
        P.el('jShift1Name').value = 'روز'; P.el('jShift1Start').value = '06:00';
        P.el('jShift2Name').value = 'شب'; P.el('jShift2Start').value = '18:00';
        P.page('journalShiftsSave()');
        const saved = await waitFor(() => P.el('jShiftStatus').textContent === P.page('JOURNAL_VIEW_FA.shift_saved'), 10000, 100);
        // The setting is projected a moment after the service's answer: the report is read until it shows.
        const rep2 = await waitFor(async () => {
          const r = await dv('/api/production/report', `?from=${yday}&to=${tday}&group=shift&kind=route_test`);
          return r.shifts_source === 'setting' ? r : null;
        }, 10000, 150) || { shifts_source: null, shifts: [] };
        report('the shifts the editor saves reach the real service: the report groups by them, and calls them a saved setting',
          !!saved && rep2.shifts_source === 'setting' && rep2.shifts.map(s => s.name).join(',') === 'روز,شب', JSON.stringify(rep2.shifts_source));
        P.page("journalPost('/api/usage/reset', { item: 'nozzle:3', metric: 'z_down_cmd', action: 'reset', note: 'نازل تمیز شد' })");
        await waitFor(() => P.outbox() && P.outbox().items.length === 0, 10000);
        // The marker is a maintenance event; it reaches the events list the same way, a moment later.
        const evs = await waitFor(async () => {
          const e = await dv('/api/events', '?kind=maintenance.action&limit=50');
          return (e.events || []).some(x => x.msg === 'نازل تمیز شد') ? e : null;
        }, 10000, 150) || { events: [] };
        report('a reset is an event in the record, with its note', (evs.events || []).some(e => e.msg === 'نازل تمیز شد'), JSON.stringify((evs.events || []).slice(0, 1)));

        // The one-time move of the browser's repeat history, and the flag that stops a second move.
        const P2 = makePage({ now: Date.now(), real, storage: new Map([['smtRepeatHist', JSON.stringify([{ label: 'مهاجرت واقعی', t: 9.5, max: 11, mean: 8, noise: 1, when: '2026-10-18T07:30:00.000Z' }])]]) });
        await P2.boot();
        const migRow = await waitFor(async () => (await dv('/api/measurements', '?kind=repeat_test&limit=500')).measurements.find(m => m.label === 'مهاجرت واقعی'), 10000, 100);
        report('the one-time move of the browser\'s repeat history reaches the real service, dated by its when, with a uid made from it',
          !!migRow && migRow.imported_from === 'smtRepeatHist' && migRow.t_ms === Date.parse('2026-10-18T07:30:00.000Z')
            && migRow.uid === 'repeathist:2026-10-18T07:30:00.000Z:مهاجرت واقعی' && migRow.outcome === 'done', JSON.stringify(migRow || null));
        const P3 = makePage({ now: Date.now(), real, storage: P2.storage });
        await P3.boot();
        await P3.settle();
        report('a second load of the page posts the move nothing more', P3.j('/api/measurements', 'POST').length === 0);
        report('no error from the step-10 checks against the real service', P.journalErrors().length === 0 && P2.journalErrors().length === 0,
          P.journalErrors().concat(P2.journalErrors()).map(String).join(' | '));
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

// Every request the page made went where the service says: each request to the journal is a route
// the service serves, by the method it serves it with. Every other request went to this page's own
// server or to the camera's, and nothing went to any other address.
{
  const FALLBACK = {
    GET: ['/api/health', '/api/kinds', '/api/events', '/api/events/summary', '/api/runs', '/api/production/report', '/api/usage',
      '/api/measurements', '/api/config/history', '/api/config/version', '/api/vcal/history', '/api/export.csv'],
    POST: ['/api/measurements', '/api/page-event', '/api/note', '/api/usage/reset', '/api/settings', '/api/backup/now'],
  };
  if (!pyTables) skip('the journal\'s routes are read from journal_service.py (no Python): the fixed list of routes is used');
  const routes = pyTables ? pyTables.routes : FALLBACK;
  const elsewhere = allRequests.filter(r => !['localhost:8080', 'localhost:8082', 'localhost:8083'].includes(r.origin));
  report('every request went to localhost (8080, 8082 or 8083), none anywhere else', elsewhere.length === 0, elsewhere.map(r => r.url).slice(0, 3).join(' '));
  const odd = allRequests.filter(r => r.origin === 'localhost:8083' && !(routes[r.method] || []).includes(r.pathname));
  report('the journal\'s requests are the service\'s routes, each with the method the service serves it by', odd.length === 0,
    odd.map(r => r.method + ' ' + r.path).slice(0, 3).join(' '));
  const served = new Set([...routes.GET, ...routes.POST]);
  const onServer = allRequests.filter(r => r.origin === 'localhost:8080' && served.has(r.pathname));
  report('none of the journal\'s requests went to this page\'s server (STOP\'s six connections stay its own)', onServer.length === 0,
    onServer.map(r => r.path).slice(0, 3).join(' '));
  // The paths the journal section names in its code, each one a route of the service.
  const named = [...new Set([...sectionCode.matchAll(/['"`]\/api\/[A-Za-z0-9_./-]+/g)].map(m => m[0].slice(1)))];
  const unknown = named.filter(p => !served.has(p));
  report(`every /api/ path the journal section names (${named.length}) is a route of the service`, named.length >= 10 && unknown.length === 0, unknown.join(', '));
}

console.log(`failures: ${failures}`);
process.exit(failures ? 1 : 0);
