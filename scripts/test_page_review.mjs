// Offline test of the page-side fixes of the independent combined review of steps S1 to S15 of the head-PLC backend, group "page"
// (docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: page" and its addendum). It reads webui/index.html (and, for one title, journal_store.py),
// runs the page's own code in node vm contexts against stubs, and opens no socket to any machine. The one layout check drives a local headless Chromium on a
// page whose network is cut (every request aborted); it runs where the playwright module and a Chromium are found and prints SKIP where they are not.
//
//   node scripts/test_page_review.mjs [path/to/index.html]
//
// What it checks, by report item:
//   r1-15  the literals PRD_WHY_FA, RUN_FA and REFUSAL_CODE_FA have no duplicate key (read with a tokenizer that skips strings and comments, so a later
//          key cannot silently replace an earlier one); PRD_WHY_FA.head_plc_fault keeps every cause the two earlier texts named and the sentence "if something
//          is still moving, press the E-Stop"; every head_plc_* text of PRD_WHY_FA carries that sentence word for word.
//   r1-19  the no-driver lamp notice is not a fixed element and sits inside the sticky header (static check on the code, a vm run with a stub DOM, and, where a
//          browser exists, a real layout at 900, 1100, 1400 and 700 px: the centre of the STOP button is hit by the STOP button, before and after the notice, also
//          after the page is scrolled, and the notice does not overlap it).
//   r1-58  the run-plan text and the journal cause title of nozzle_r8_parked no longer say decision 17 is awaited or unconfirmed (they say what REFUSAL_CODE_FA
//          says: parked under the head PLC until test T15-14, rule R8).
//   r1-65  the Persian text of z_unknown_raise_cap names no number (the configured cap is in the English text that follows it).
//   g1-38  journalIsStop is false for the kind stop.legs and true for the stop kinds.
//   g1-13  prdResetDropsAll (the head PLC's configured valve policy is drop, from the status block, only under a PLC backend) and prdResetHeldConfirm's use of it: under drop the
//          Reset's held-parts confirm does not read head_reset_keeps_held (the behaviour is run in scripts/test_run_page.mjs, which has no mutation harness; the mutants are here).
//   and a typo check of every Persian text the group wrote (no Arabic yeh or kaf, no Arabic-Indic digit, no Latin letter glued to a Persian letter, no double
//   space, no space before a Persian comma or a full stop).
// Every check that a one-line edit of the page can defeat has a mutant: the page is edited once and the checks must fail.
//
// PENDING THE OWNER'S NATIVE REVIEW: no native speaker has read the Persian this group wrote. WARNING A green run says that the page shows the words its code
// intends for the data it is given. It is a text and a layout, not a safety function: a stop text stops nothing, and the head leg of a software stop reaches no
// device today. The standing residuals are unchanged: a single-channel E-stop that needs a person; no external device monitoring (EDM); no guard interlock; no
// controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
import { readFileSync, existsSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import vm from 'node:vm';

const here = dirname(fileURLToPath(import.meta.url));
const ROOT = resolve(here, '..');
const pagePath = resolve(process.argv[2] || join(ROOT, 'webui', 'index.html'));

let failures = 0;
let collecting = null;   // while a mutant runs: an array that receives the failed check names, and nothing is printed
function check(ok, name, detail = '') {
  if (collecting) { if (!ok) collecting.push(name); return; }
  if (ok) console.log(`PASS ${name}`);
  else { console.log(`FAIL ${name}` + (detail ? ` (${detail})` : '')); failures++; }
}
const info = t => { if (!collecting) console.log(`INFO ${t}`); };
const skip = t => { if (!collecting) console.log(`SKIP ${t}`); };

const html0 = readFileSync(pagePath, 'utf8');
const scriptsOf = h => [...h.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
const codeOf = h => { const s = scriptsOf(h); return s.length === 1 ? s[0][2] : ''; };
{
  const s = scriptsOf(html0);
  check(s.length === 1, 'the page has exactly one inline script', `found ${s.length}`);
  if (s.length !== 1) { console.log(`${failures} check(s) failed`); process.exit(1); }
  const syntax = spawnSync(process.execPath, ['--check', '-'], { input: s[0][2], encoding: 'utf8' });
  check(syntax.status === 0, 'node --check on the whole inline script', (syntax.stderr || '').trim().split('\n').slice(0, 3).join(' | '));
  if (syntax.status !== 0) { console.log(`${failures} check(s) failed`); process.exit(1); }
}
const journalStoreText = readFileSync(join(ROOT, 'journal_store.py'), 'utf8');

// ------------------------------------ a tokenizer for the top-level keys of an object literal ------------------------------------
// Reads src from the "{" at openAt to its matching "}". Strings ('', "", ``) and comments (// and /* */) are skipped as units, nesting of { [ ( is tracked, and a
// key is the identifier or the string that stands first after the "{" or after a "," at depth 1. Returns { keys, end } (end: the index of the closing "}").
function readString(src, i) {
  const q = src[i];
  let j = i + 1;
  let value = '';
  while (j < src.length && src[j] !== q) {
    if (src[j] === '\\') { value += src[j + 1]; j += 2; continue; }
    value += src[j];
    j++;
  }
  return { value, end: j + 1 };
}
function topKeys(src, openAt) {
  const keys = [];
  let i = openAt + 1;
  let depth = 1;
  let expectKey = true;
  while (i < src.length && depth > 0) {
    const c = src[i];
    if (c === '/' && src[i + 1] === '/') { const n = src.indexOf('\n', i); i = n < 0 ? src.length : n; continue; }
    if (c === '/' && src[i + 1] === '*') { const n = src.indexOf('*/', i + 2); i = n < 0 ? src.length : n + 2; continue; }
    if (c === "'" || c === '"' || c === '`') {
      const s = readString(src, i);
      if (depth === 1 && expectKey) { keys.push(s.value); expectKey = false; }
      i = s.end;
      continue;
    }
    if (c === '{' || c === '[' || c === '(') { depth++; i++; continue; }
    if (c === '}' || c === ']' || c === ')') { depth--; if (depth === 0) break; i++; continue; }
    if (depth === 1) {
      if (c === ',') { expectKey = true; i++; continue; }
      if (expectKey && /[A-Za-z_$]/.test(c)) {
        let j = i;
        while (j < src.length && /[A-Za-z0-9_$]/.test(src[j])) j++;
        keys.push(src.slice(i, j));
        expectKey = false;
        i = j;
        continue;
      }
    }
    i++;
  }
  return { keys, end: i };
}
// The literal "const NAME = {" of the page code: its keys in order, its source, and the evaluated object.
function literal(code, name) {
  const head = `const ${name} = {`;
  const at = code.indexOf(head);
  if (at < 0) return null;
  const open = at + head.length - 1;
  const t = topKeys(code, open);
  const src = code.slice(open, t.end + 1);
  let obj = null;
  try { obj = (new Function('return ' + src))(); } catch (e) { obj = null; }
  return { keys: t.keys, src, obj };
}
const dupsOf = keys => keys.filter((k, i) => keys.indexOf(k) !== i);

// ------------------------------------ the Persian typo check ------------------------------------
const FA_LETTER = '\\u0621-\\u063A\\u0641-\\u064A\\u067E\\u0686\\u0698\\u06A9\\u06AF\\u06CC\\u200c';
const glued = new RegExp(`[${FA_LETTER}][A-Za-z]|[A-Za-z][${FA_LETTER}]`);
function typoProblems(text) {
  const p = [];
  if (/[يك]/.test(text)) p.push('Arabic yeh or kaf');
  if (/[٠-٩]/.test(text)) p.push('Arabic-Indic digit');
  if (glued.test(text)) p.push('a Latin letter glued to a Persian letter');
  if (/  /.test(text)) p.push('double space');
  if (/ [،.؟؛]/.test(text)) p.push('space before a Persian comma, full stop, question mark or semicolon');
  return p;
}

const E_STOP = 'اگر چیزی هنوز حرکت می‌کند، E-Stop را بزنید.';

// ------------------------------------ the checks that need only the page's code ------------------------------------
function codeChecks(html) {
  const code = codeOf(html);
  const lits = {};
  for (const n of ['PRD_WHY_FA', 'RUN_FA', 'REFUSAL_CODE_FA']) {
    lits[n] = literal(code, n);
    check(lits[n] !== null && lits[n].obj !== null, `(r1-15) the literal ${n} is found and evaluates`);
  }
  // ---- r1-15 ----
  for (const n of ['PRD_WHY_FA', 'RUN_FA', 'REFUSAL_CODE_FA']) {
    const L = lits[n];
    if (!L || !L.obj) continue;
    const d = dupsOf(L.keys);
    check(d.length === 0, `(r1-15) ${n} has no duplicate key (a later key silently replaces an earlier one)`, d.join(', '));
    check(L.keys.length === Object.keys(L.obj).length + d.length, `(r1-15) the tokenizer and the evaluated ${n} agree on the number of keys`, `${L.keys.length} against ${Object.keys(L.obj).length}`);
  }
  const why = lits.PRD_WHY_FA && lits.PRD_WHY_FA.obj ? lits.PRD_WHY_FA.obj : {};
  const hp = Object.keys(why).filter(k => k.startsWith('head_plc_'));
  check(['head_plc_link', 'head_plc_refused', 'head_plc_fault', 'head_plc_link_lost', 'head_plc_watchdog'].every(k => hp.includes(k)), '(r1-15) PRD_WHY_FA holds the five head_plc_ run-stop causes', hp.join(', '));
  for (const k of hp) check(typeof why[k] === 'string' && why[k].includes(E_STOP), `(r1-15) the text of ${k} carries the E-Stop sentence word for word`);
  const f = why.head_plc_fault || '';
  check(f.includes('خطای موتور پالس') && f.includes('وقفهٔ نگهبان'), '(r1-15) head_plc_fault still names the pulse-engine fault and the watchdog trip (the S12 text)');
  check(f.includes('دوباره راه افتاد') && f.includes('ماشین مسلح بود'), '(r1-15) head_plc_fault still names the restart while armed (the S8b text)');
  check(f.includes('توقف نرم‌افزاری') && f.includes('وضعیت PLC هد از این صفحه معلوم نیست') && f.includes('پیش از ادامه آن را بررسی کنید'), '(r1-15) head_plc_fault still says it is a software stop and that the PLC state is not known from the page (the S8b text)');
  check(f.includes('اجرا متوقف شد'), '(r1-15) head_plc_fault still says the run stopped');
  // ---- r1-58 ----
  const run = lits.RUN_FA && lits.RUN_FA.obj ? lits.RUN_FA.obj : {};
  const parked = run.nozzle_r8_parked || { what: '', fix: '' };
  const ref = lits.REFUSAL_CODE_FA && lits.REFUSAL_CODE_FA.obj ? lits.REFUSAL_CODE_FA.obj : {};
  const stale = /هنوز تأیید نشده|تا تصمیم ۱۷|در انتظار تصمیم|تصمیم ۱۷/;
  check(typeof parked.what === 'string' && parked.what.includes('T15-14') && parked.what.includes('R8') && parked.what.includes('{nozzle}'), '(r1-58) RUN_FA.nozzle_r8_parked says parked until test T15-14 (rule R8) and names the nozzle');
  check(!stale.test(parked.what || '') && !stale.test(parked.fix || ''), '(r1-58) RUN_FA.nozzle_r8_parked no longer says decision 17 is unconfirmed or awaited', `${parked.what} | ${parked.fix}`);
  check((parked.what || '').includes('حرکت Z و R ندارد') && (parked.what || '').includes('در برنامهٔ تولید جا ندارد') && (parked.fix || '').includes('به نازل‌های دیگر بدهید'), '(r1-58) ... it says no Z or R motion, no place in a plan, and to give the parts to other nozzles');
  check(typeof ref.nozzle_r8_parked === 'string' && ref.nozzle_r8_parked.includes('T15-14') && !stale.test(ref.nozzle_r8_parked), '(r1-58) REFUSAL_CODE_FA.nozzle_r8_parked, the text the others follow, is as it was');
  const jm = /\("nozzle_r8_parked", "refusal", "warning", "([^"]*)"\)/.exec(journalStoreText);
  check(!!jm, '(r1-58) journal_store.py has the cause nozzle_r8_parked');
  if (jm) check(jm[1].includes('T15-14') && jm[1].includes('R8') && !stale.test(jm[1]), '(r1-58) the journal cause title of nozzle_r8_parked says parked until test T15-14 (rule R8) and does not say awaiting', jm[1]);
  // ---- r1-65 ----
  const cap = ref.z_unknown_raise_cap || '';
  check(cap !== '' && !/[0-9۰-۹٠-٩]/.test(cap), '(r1-65) the Persian text of z_unknown_raise_cap names no number (the configured cap is in the English text that follows it)', cap);
  check(cap.includes('متن انگلیسی'), '(r1-65) ... and points at the English text', cap);
  check(cap.includes('فقط حرکت رو به بالا') && cap.includes('بالاترین نقطه'), '(r1-65) ... and keeps its other sentences (up moves only, declare it at the top in the Reset window)');
  // ---- the typo check of every Persian text this group wrote ----
  const written = [];
  for (const k of hp) written.push([`PRD_WHY_FA.${k}`, why[k]]);
  written.push(['RUN_FA.nozzle_r8_parked.what', parked.what], ['RUN_FA.nozzle_r8_parked.fix', parked.fix], ['REFUSAL_CODE_FA.z_unknown_raise_cap', cap]);
  if (jm) written.push(['journal_store.py nozzle_r8_parked title', jm[1]]);
  for (const [n, t] of written) check(typeof t === 'string' && typoProblems(t).length === 0, `(typo) ${n}`, typeof t === 'string' ? typoProblems(t).join('; ') : 'not a string');
  // ---- g1-38 ----
  const at = code.indexOf('function journalIsStop(ev) {');
  const end = at < 0 ? -1 : code.indexOf('\n}\n', at);
  check(at >= 0 && end > at, '(g1-38) journalIsStop is found');
  if (at >= 0 && end > at) {
    let fn = null;
    try { fn = (new Function(code.slice(at, end + 3) + '\nreturn journalIsStop;'))(); } catch (e) { fn = null; }
    check(typeof fn === 'function', '(g1-38) journalIsStop evaluates alone');
    if (fn) {
      check(fn({ kind: 'stop.legs', category: 'stop', severity: 'info' }) === false, '(g1-38) the kind stop.legs (category stop, severity info) is not a stop row');
      check(fn({ kind: 'safe_state', category: 'stop', severity: 'stop' }) === true, '(g1-38) safe_state is a stop row');
      check(fn({ kind: 'stop.software', category: 'stop', severity: 'stop' }) === true, '(g1-38) stop.software is still a stop row (the store leaves it out of the count, the page keeps its red row)');
      check(fn({ kind: 'x.severe', category: 'system', severity: 'stop' }) === true, '(g1-38) any row of severity stop is a stop row');
      check(fn({ kind: 'arm', category: 'arm', severity: 'info' }) === false, '(g1-38) an arm row is not');
      check(fn({ kind: 'stop.legs', category: 'stop', severity: 'stop' }) === false, '(g1-38) stop.legs is not a stop row even if a store gave it severity stop');
    }
  }
  return code;
}

// ------------------------------------ g1-13: the drop policy and the held-parts confirm ------------------------------------
function dropChecks(html) {
  const code = codeOf(html);
  const at = code.indexOf('function prdResetDropsAll() {');
  const end = at < 0 ? -1 : code.indexOf('\n}\n', at);
  check(at >= 0 && end > at, '(g1-13) prdResetDropsAll is found');
  const hc = code.indexOf('async function prdResetHeldConfirm(kind) {');
  const hcEnd = hc < 0 ? -1 : code.indexOf('\n}\n', hc);
  check(hc >= 0 && hcEnd > hc, '(g1-13) prdResetHeldConfirm is found');
  if (at < 0 || end < at || hc < 0 || hcEnd < hc) return;
  const body = code.slice(hc, hcEnd);
  check(/kind === 'reset' && !prdResetDropsAll\(\)/.test(body), '(g1-13) prdResetHeldConfirm reads cycle.json only when the policy is not drop');
  const run = state => {
    const ctx = vm.createContext({});
    vm.runInContext(code.slice(at, end + 3) + '\nvar machineState = ' + JSON.stringify(state) + ';', ctx);
    return vm.runInContext('prdResetDropsAll()', ctx);
  };
  const blk = vp => ({ valve_policy: vp });
  check(run({ head_backend: { backend: 'plc-sim' }, head_plc: blk({ configured: 'drop' }) }) === true, '(g1-13) plc-sim with the configured policy drop: the Reset drops every part');
  check(run({ head_backend: { backend: 'plc-bench' }, head_plc: blk({ configured: 'drop', state: 'unread' }) }) === true, '(g1-13) plc-bench with the configured policy drop (even unread): the same');
  check(run({ head_backend: { backend: 'plc-sim' }, head_plc: blk({ configured: 'hold' }) }) === false, '(g1-13) the policy hold is not drop');
  check(run({ head_backend: { backend: 'plc-sim' }, head_plc: blk({ configured: '' }) }) === false, '(g1-13) no resolved policy is not drop');
  check(run({ head_backend: { backend: 'plc-sim' }, head_plc: blk({ read_name: 'drop' }) }) === false, '(g1-13) only the configured policy counts, not a read-back name alone');
  check(run({ head_backend: { backend: 'plc-sim' }, head_plc: null }) === false && run({ head_backend: { backend: 'plc-sim' } }) === false, '(g1-13) no head_plc block is not drop');
  check(run({ head_backend: { backend: 'vendor-udp' }, head_plc: blk({ configured: 'drop' }) }) === false, '(g1-13) under vendor-udp a leftover block is not read');
  check(run({ head_plc: blk({ configured: 'drop' }) }) === false && run({}) === false && run(null) === false, '(g1-13) no backend, an empty status and no status are not drop');
}

// ------------------------------------ r1-19: the lamp notice, static and in a stub DOM ------------------------------------
function noticeChecks(html) {
  const code = codeOf(html);
  const a = code.indexOf('const LAMP_NO_DRIVER_NOTICE_FA');
  const z = code.indexOf('async function lampAutoOn()');
  check(a >= 0 && z > a, '(r1-19) the lamp block is found');
  if (!(a >= 0 && z > a)) return;
  const block = code.slice(a, z);
  check(!/position\s*:\s*fixed/.test(block) && !/\btop\s*:\s*0\b/.test(block), '(r1-19) the notice is not a fixed element and is not pinned to top:0 (it covered the header that carries STOP)');
  check(/position\s*:\s*static/.test(block), '(r1-19) the notice is a static block, in the flow');
  check(block.includes("getElementById('pageHeader')"), '(r1-19) the notice is placed in the sticky header, found by its id');
  check(/<header class="top" id="pageHeader">/.test(html), '(r1-19) the page header carries that id');
  const mkRun = withHeader => {
    const registry = [];
    const mk = tag => {
      const e = { tag, id: '', style: { cssText: '', display: '' }, children: [], attrs: {}, textContent: '', onclick: null, type: '', parentNode: null,
        setAttribute(k, v) { this.attrs[k] = v; },
        appendChild(c) { c.parentNode = this; this.children.push(c); registry.push(c); return c; },
        insertBefore(c, ref) { c.parentNode = this; const i = ref ? this.children.indexOf(ref) : -1; if (i < 0) this.children.push(c); else this.children.splice(i, 0, c); registry.push(c); return c; } };
      return e;
    };
    const body = mk('body');
    const header = mk('header');
    header.id = 'pageHeader';
    if (withHeader) registry.push(header);
    body.firstChild = null;
    const documentStub = { createElement: mk, body, getElementById: id => registry.find(e => e.id === id) || null };
    const ctx = vm.createContext({ document: documentStub });
    try { vm.runInContext(block, ctx, { filename: 'lamp-block.js' }); } catch (e) { return { ok: false, why: String(e && e.message) }; }
    return { ok: true, run: x => vm.runInContext(x, ctx), registry, body, header };
  };
  const w = mkRun(true);
  check(w.ok, '(r1-19) the lamp block runs alone in a vm', w.why || '');
  if (w.ok) {
    w.run('showLampNoDriverNotice()');
    const n = w.registry.find(e => e.id === 'lampNoDriverNotice');
    check(!!n && n.parentNode === w.header && w.header.children.includes(n) && !w.body.children.includes(n), '(r1-19) with the header present the notice is a child of the header, not of the body');
    check(!!n && !/position\s*:\s*fixed/.test(n.style.cssText) && /position\s*:\s*static/.test(n.style.cssText), '(r1-19) its style is static, never fixed', n ? n.style.cssText.slice(0, 80) : '');
    check(!!n && n.style.display === 'flex' && n.attrs.role === 'status', '(r1-19) it is shown and is a status bar');
    const x = w.registry.find(e => e.id === 'lampNoDriverNoticeClose');
    if (x && n) { x.onclick(); check(n.style.display === 'none', '(r1-19) the close button hides it'); }
  }
  const wo = mkRun(false);
  if (wo.ok) {
    wo.run('showLampNoDriverNotice()');
    const n = wo.registry.find(e => e.id === 'lampNoDriverNotice');
    check(!!n && wo.body.children.includes(n) && !/position\s*:\s*fixed/.test(n.style.cssText), '(r1-19) with no header the notice goes into the body in the flow, still not fixed');
  }
}

// ------------------------------------ r1-19: a real layout, where a browser exists ------------------------------------
async function loadChromium() {
  const dirs = [process.env.PLAYWRIGHT_MODULE_DIR, '/opt/node22/lib/node_modules', '/usr/lib/node_modules', '/usr/local/lib/node_modules'].filter(Boolean);
  for (const d of dirs) {
    try {
      const req = createRequire(pathToFileURL(join(d, 'noop.js')));
      const pw = req('playwright');
      if (pw && pw.chromium) return pw.chromium;
    } catch (e) { /* not here */ }
  }
  try { const pw = createRequire(import.meta.url)('playwright'); if (pw && pw.chromium) return pw.chromium; } catch (e) { /* none */ }
  return null;
}
let browserHandle = null;   // { chromium, browser } once launched; false when there is no browser
async function getBrowser() {
  if (browserHandle !== null) return browserHandle || null;
  const chromium = await loadChromium();
  if (!chromium) { browserHandle = false; return null; }
  if (!process.env.PLAYWRIGHT_BROWSERS_PATH && existsSync('/opt/pw-browsers')) process.env.PLAYWRIGHT_BROWSERS_PATH = '/opt/pw-browsers';
  try {
    const browser = await chromium.launch();
    browserHandle = { chromium, browser };
    return browserHandle;
  } catch (e) {
    info('the browser did not launch: ' + String(e && e.message).split('\n')[0]);
    browserHandle = false;
    return null;
  }
}
async function layoutChecks(html) {
  const bh = await getBrowser();
  if (!bh) return false;
  for (const width of [900, 1100, 1400, 700]) {
    const page = await bh.browser.newPage({ viewport: { width, height: 800 } });
    try {
      await page.route('**/*', r => r.abort());
      await page.setContent(html, { waitUntil: 'domcontentloaded' });
      const probe = () => page.evaluate(() => {
        const stop = document.querySelector('.btn-stop');
        const r = stop.getBoundingClientRect();
        const hit = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
        const n = document.getElementById('lampNoDriverNotice');
        const nr = n ? n.getBoundingClientRect() : null;
        const overlap = !!nr && nr.width > 0 && nr.height > 0 && !(nr.right <= r.left || nr.left >= r.right || nr.bottom <= r.top || nr.top >= r.bottom);
        const h = document.querySelector('header.top').getBoundingClientRect();
        return { hitIsStop: hit === stop || stop.contains(hit), overlap, noticeH: nr ? Math.round(nr.height) : 0, noticeShown: !!n && getComputedStyle(n).display !== 'none',
          inHeader: !!n && n.closest('header.top') !== null, headerTop: Math.round(h.top), stopW: Math.round(r.width) };
      });
      const before = await probe();
      check(before.hitIsStop && before.stopW > 0, `(r1-19) at ${width} px the STOP button is hit by itself before the notice (the probe works)`, JSON.stringify(before));
      await page.evaluate(() => { showLampNoDriverNotice(); });
      const after = await probe();
      check(after.noticeShown && after.noticeH > 0, `(r1-19) at ${width} px the notice is visible`, JSON.stringify(after));
      check(after.hitIsStop, `(r1-19) at ${width} px the centre of the STOP button is still hit by the STOP button with the notice up`, JSON.stringify(after));
      check(!after.overlap, `(r1-19) at ${width} px the notice does not overlap the STOP button`, JSON.stringify(after));
      check(after.inHeader, `(r1-19) at ${width} px the notice is inside the sticky header`, JSON.stringify(after));
      await page.evaluate(() => { document.body.style.minHeight = '4000px'; window.scrollTo(0, 600); });
      const scrolled = await probe();
      check(scrolled.hitIsStop && scrolled.noticeShown && scrolled.headerTop === 0 && !scrolled.overlap, `(r1-19) at ${width} px, scrolled down, the header with the notice stays at the top and STOP is still hit`, JSON.stringify(scrolled));
      await page.evaluate(() => { document.getElementById('lampNoDriverNoticeClose').click(); });
      const closed = await probe();
      check(!closed.noticeShown && closed.hitIsStop, `(r1-19) at ${width} px the X closes the notice and STOP is still hit`, JSON.stringify(closed));
    } finally { await page.close(); }
  }
  return true;
}

// ------------------------------------ run ------------------------------------
async function allChecks(html, withBrowser) {
  codeChecks(html);
  dropChecks(html);
  noticeChecks(html);
  if (withBrowser) {
    const ran = await layoutChecks(html);
    if (!ran) skip('(r1-19) no playwright module or no Chromium found: the real-layout check at 900, 1100, 1400 and 700 px did not run (the static and stub-DOM checks above did)');
  }
}
await allChecks(html0, true);

// ------------------------------------ mutants ------------------------------------
// Each mutant edits the page once; the checks must fail for it. A from-text that is not found exactly once is a failure of the test.
const WHY_DUP_AT = "  server_error: 'سرور خطای داخلی داد.',";
const mutants = [
  ['duplicate-key-returns-in-prd-why', WHY_DUP_AT, "  head_plc_fault: 'x',\n" + WHY_DUP_AT, false],
  ['duplicate-key-returns-in-run-fa', "  nozzle_not_on_plc: { what: 'نازل {nozzle} روی PLC هد نیست", "  nozzle_r8_parked: { what: 'x', fix: 'y' },\n  nozzle_not_on_plc: { what: 'نازل {nozzle} روی PLC هد نیست", false],
  ['duplicate-key-returns-in-refusal-code-fa', "  head_plc_no_blow: 'PLC هد شیر دمیدن", "  head_plc_window: 'x',\n  head_plc_no_blow: 'PLC هد شیر دمیدن", false],
  ['e-stop-dropped-from-head-plc-fault', null, null, false],
  ['e-stop-dropped-from-link-lost', null, null, false],
  ['e-stop-dropped-from-watchdog', null, null, false],
  ['e-stop-dropped-from-link', null, null, false],
  ['e-stop-dropped-from-refused', null, null, false],
  ['run-fa-awaiting-decision-17', null, null, false],
  ['cap-names-2-mm', null, null, false],
  ['journal-stop-includes-legs', "  if (ev.kind === 'stop.legs') return false;\n", '', false],
  ['drop-test-dropped', "  return !!vp && vp.configured === 'drop';", '  return false;', false],
  ['drop-ignores-backend', "  if (backend !== 'plc-sim' && backend !== 'plc-bench') return false;\n", '', false],
  ['drop-reads-any-name', "  return !!vp && vp.configured === 'drop';", "  return !!vp && (vp.configured === 'drop' || vp.read_name === 'drop');", false],
  ['held-confirm-ignores-drop', "kind === 'reset' && !prdResetDropsAll() && (", "kind === 'reset' && (", false],
  ['notice-fixed-again', null, null, true],
  ['notice-in-body-not-header', null, null, true],
];
const E = E_STOP;
// The edits that need the page's own text are built here from the page.
function mutate(html, name, from, to) {
  if (from !== null) {
    const n = html.split(from).length - 1;
    return n === 1 ? html.replace(from, () => to) : null;
  }
  const code = codeOf(html);
  const why = literal(code, 'PRD_WHY_FA');
  const dropE = key => {
    const m = new RegExp(`(  ${key}: '[^']*?)\\s*${E.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}'`).exec(html);
    if (!m) return null;
    return html.replace(m[0], () => m[1] + "'");
  };
  switch (name) {
    case 'e-stop-dropped-from-head-plc-fault': return why ? dropE('head_plc_fault') : null;
    case 'e-stop-dropped-from-link-lost': return dropE('head_plc_link_lost');
    case 'e-stop-dropped-from-watchdog': return dropE('head_plc_watchdog');
    case 'e-stop-dropped-from-link': return dropE('head_plc_link');
    case 'e-stop-dropped-from-refused': return dropE('head_plc_refused');
    case 'run-fa-awaiting-decision-17': {
      const m = /(  nozzle_r8_parked: \{ what: ')[^']*(', fix: ')[^']*('\s*\},)/.exec(html);
      return m ? html.replace(m[0], () => m[1] + 'نازل {nozzle} روی PLC هد پارک است و حرکت نمی‌کند (تصمیم ۱۷، گزینهٔ الف، هنوز تأیید نشده است).' + m[2] + 'نازل‌های ۵ و ۷ تا تصمیم ۱۷ در برنامه نمی‌آیند؛ قطعه‌ها را به نازل‌های دیگر بدهید.' + m[3]) : null;
    }
    case 'cap-names-2-mm': {
      const m = /(  z_unknown_raise_cap: ')[^']*(',)/.exec(html);
      return m ? html.replace(m[0], () => m[1] + 'ارتفاع این نازل معلوم نیست: فقط حرکت رو به بالا و هر بار حداکثر ۲ میلی‌متر مجاز است. کم‌کم بالا ببرید، نگاه کنید، و سپس در پنجرهٔ ریست اعلام کنید که در بالاترین نقطه است.' + m[2]) : null;
    }
    case 'notice-fixed-again': {
      const m = /n\.style\.cssText = 'position:static;/.exec(html);
      return m ? html.replace(m[0], () => "n.style.cssText = 'position:fixed;top:0;left:0;right:0;z-index:9000;") : null;
    }
    case 'notice-in-body-not-header': {
      const m = /document\.getElementById\('pageHeader'\)/.exec(codeOf(html));
      return m ? html.replace(m[0], () => "document.getElementById('noSuchHeader')") : null;
    }
    default: return null;
  }
}
let killed = 0;
let skippedLayout = 0;
for (const [name, from, to, needsBrowser] of mutants) {
  const mh = mutate(html0, name, from, to);
  if (mh === null) { console.log(`FAIL mutant ${name}: its from-text is not found exactly once (the mutant itself is wrong)`); failures++; continue; }
  collecting = [];
  let threw = null;
  try { await allChecks(mh, needsBrowser); } catch (e) { threw = e; }
  const failed = collecting;
  collecting = null;
  if (needsBrowser && !(await getBrowser())) {
    // Without a browser the static and stub checks still have to kill the two notice mutants.
    skippedLayout++;
  }
  if (failed.length > 0 || threw) { killed++; console.log(`PASS mutant ${name} is killed by ${failed.length ? failed.length + ' check(s), first: ' + failed[0] : 'an error: ' + String(threw && threw.message).slice(0, 80)}`); }
  else { console.log(`FAIL mutant ${name} survived: every check passed on the edited page`); failures++; }
}
console.log(`mutants killed: ${killed} of ${mutants.length}`);
if (skippedLayout) skip(`the layout half of ${skippedLayout} mutant(s) did not run (no browser); the static and stub-DOM checks killed them above`);
if (browserHandle && browserHandle.browser) await browserHandle.browser.close();
console.log(failures ? `${failures} check(s) failed` : 'all checks passed');
process.exit(failures ? 1 : 0);
