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
//   rank 11 (regression review 2026-11-06, docs/SAFETY-RESIDUALS.md, "regression review fixes: page"): every PLC-derived run-stop code carries the E-Stop sentence on the run card, not only the
//          keys of PRD_WHY_FA that start with head_plc_. The codes are read from the sources (cycle.ps1: Get-RunFaultForRefusalCode, Get-RunFaultForResetCause, Get-RunFaultCodes; headplc.ps1:
//          Get-HeadPlcStepCause, Step-HeadPlcLink) and from PRD_WHY_FA; for each, under plc-sim and under plc-bench, prdWhyFa must give a Persian text with the sentence. head_rebooted under a
//          PLC backend is PRD_WHY_PLC_FA.head_rebooted, made only of sentences the page already had, and the vendor text still shows under every other backend. gantry_token was the one named
//          exemption of that item (its Persian line awaits the owner); after the re-review of fix chain 2 (item 4, below) the codes that await the owner are the list HEAD_PLC_AWAITING_OWNER_TEXT, and the
//          claim "every PLC-derived code carries the sentence except gantry_token" is false (two latch causes lack it too). Mutants of the page AND of the server sources kill the walk.
//   re-review of fix chain 2, item 4 (server-page-01; docs/SAFETY-RESIDUALS.md, 2026-11-06, "re-review of fix chain 2: fixes, page"): the walk also reads the causes of Invoke-HeadBackendLatch (headplc.ps1,
//          webui-server.ps1, cycle.ps1) and of the Enter-SafeState / Invoke-Stop calls that stand in headplc.ps1 or in Enter-HeadPlcSafeState (or carry a head_plc_, head_backend_ or plc_ name), which put a cause on
//          a run as why.code. It fails on a call whose cause it cannot read, and on a code that has neither a Persian text with the E-Stop sentence nor an entry in HEAD_PLC_AWAITING_OWNER_TEXT. That list (gantry_token,
//          head_backend_t13_expired, head_backend_evidence) is the codes that await the owner's Persian: every run prints one AWAITING-OWNER line per code and a summary, an entry whose text has been written
//          fails (stale list), and a text that shows under plc-sim and plc-bench but not under refused (where the latch codes occur) fails (wrong table). The test writes no Persian and the page is unchanged.
//          Mutants of the sources and of the page kill each of these; two controls (a call written only in a comment) must leave every check passing.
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
const SRC0 = { cycle: readFileSync(join(ROOT, 'cycle.ps1'), 'utf8'), headplc: readFileSync(join(ROOT, 'headplc.ps1'), 'utf8'), server: readFileSync(join(ROOT, 'webui-server.ps1'), 'utf8') };
const SRC_FILE = { cycle: 'cycle.ps1', headplc: 'headplc.ps1', server: 'webui-server.ps1' };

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

// ------------------------------------ rank 11: every PLC-derived run-stop code on the run card ------------------------------------
const PERSIAN = /[؀-ۿ]/;
// The PLC-derived run-stop codes whose Persian run-card text WITH the E-Stop sentence is awaited from the owner (docs/SAFETY-RESIDUALS.md, 2026-11-06, "re-review of fix chain 2: fixes, page"). Every
// other PLC-derived code must show such a text on the card; these three do not, today, and the test says so on every run (AWAITING-OWNER lines) instead of passing silently. The list is checked from both
// sides below: an entry must be a code the sources produce, and an entry whose text has since been written fails ("remove it from the list"), so a fixed code cannot hide here. This test writes no Persian
// and changes nothing the page shows: until the owner decides, the card shows what it shows.
//   gantry_token: PRD_WHY_FA.gantry_token is the line the server group of the regression review chain recorded as awaiting the owner (it states the gantry-move side only and is shown for a Z-down timeout too).
//   head_backend_t13_expired, head_backend_evidence: the causes Invoke-HeadBackendLatch puts on a run through Enter-SafeState -> Invoke-Stop -> Stop-ActiveRun. Neither is in PRD_WHY_FA, PRD_WHY_PLC_FA or
//     REFUSAL_CODE_FA, so the card shows the unknown-code line. They occur only after the latch, which sets the backend to "refused" first, and prdWhyFa reads PRD_WHY_PLC_FA only for plc-sim and plc-bench:
//     the owner's text must be readable under "refused" too (a key of PRD_WHY_FA, or a change of prdWhyFa), and the checks below look at it under plc-sim, plc-bench and refused for these two.
// Recommended to the owner: the PLC sentence of the head_plc_* codes with the E-Stop sentence (not the restart sentence of head_rebooted, which would be false for a latch).
const HEAD_PLC_AWAITING_OWNER_TEXT = {
  gantry_token: 'its Persian line awaits the owner (server group, rank 14); the text states that nothing was sent',
  head_backend_t13_expired: 'the Persian run-card text with the E-Stop sentence awaits the owner (re-review of fix chain 2, item 4); the card shows the unknown-code line',
  head_backend_evidence: 'the Persian run-card text with the E-Stop sentence awaits the owner (re-review of fix chain 2, item 4); the card shows the unknown-code line',
};
const AWAITING_PINNED = 'gantry_token,head_backend_evidence,head_backend_t13_expired';
// The authored token "Zها" (the Latin letter and the Persian plural, joined) is in three authored sentences of the page; the glued-letter check flags it. The check below allows it only in a
// string that is built from the authored sentence which has it (see rebootedExact), replacing it by a Persian letter first, and nowhere else.
const AUTHORED_JOIN = 'Zها';
function typoProblemsAllowing(text, token) { return typoProblems(String(text).split(token).join('ز')); }
// The body of a PowerShell function: from "function NAME" to the next "}" at the start of a line (the house style closes a function that way).
function psBody(text, name) {
  const at = text.search(new RegExp(`function ${name}\\b`));
  if (at < 0) return null;
  const end = text.indexOf('\n}', at);
  return end < 0 ? null : text.slice(at, end + 2);
}
const returnedCodes = body => [...body.matchAll(/return\s+'([a-z][a-z0-9_]*)'/g)].map(m => m[1]);
// ---- a small reader for the calls of the PowerShell sources (re-review of fix chain 2, item 4) ----
// The line without its comment: the text before the first "#" that stands outside quotes at the start of the line or after a space. Quotes are tracked per line ('' and "" stay inside the string; a backtick escapes
// in a double-quoted string); a here-string or a block comment is not understood, and no call that the walk looks for stands in one today.
function psStripComment(line) {
  let q = '';
  for (let i = 0; i < line.length; i++) {
    const c = line[i];
    if (q) { if (q === '"' && c === '`') { i++; continue; } if (c === q) q = ''; continue; }
    if (c === "'" || c === '"') { q = c; continue; }
    if (c === '#' && (i === 0 || /\s/.test(line[i - 1]))) return line.slice(0, i);
  }
  return line;
}
const psClean = text => String(text).split('\n').map(psStripComment).join('\n');
// The range [start, end) of the function NAME in clean text: from "function NAME" to the next "}" at the start of a line (the house style), or null.
function psRange(clean, name) {
  const at = clean.search(new RegExp(`function ${name}\\b`));
  if (at < 0) return null;
  const end = clean.indexOf('\n}', at);
  return end < 0 ? null : [at, end + 2];
}
// Every call of the command NAME in clean text: { at, tokens }. A call starts where NAME stands as a word followed by a space or a tab (not "function NAME(", not "${function:NAME}", not "Other-NAME") and runs to the
// first ";", "|", line end, or unmatched closing bracket outside quotes and brackets; tokens are its words, with a quoted string or a bracketed group kept whole.
function psCalls(clean, name) {
  const out = [];
  const re = new RegExp(`(?<![\\w:.$-])${name.replace(/-/g, '\\-')}(?=[ \\t])`, 'g');
  let m;
  while ((m = re.exec(clean)) !== null) {
    const tokens = [];
    let cur = '';
    let q = '';
    let depth = 0;
    for (let i = m.index + name.length; i < clean.length; i++) {
      const c = clean[i];
      if (q) { cur += c; if (q === '"' && c === '`') { cur += clean[i + 1] || ''; i++; continue; } if (c === q) q = ''; continue; }
      if (c === "'" || c === '"') { q = c; cur += c; continue; }
      if (c === '(' || c === '{' || c === '[') { depth++; cur += c; continue; }
      if (c === ')' || c === '}' || c === ']') { if (depth === 0) break; depth--; cur += c; continue; }
      if (depth === 0 && (c === ';' || c === '|' || c === '\n' || c === '\r')) break;
      if (depth === 0 && (c === ' ' || c === '\t')) { if (cur) tokens.push(cur); cur = ''; continue; }
      cur += c;
    }
    if (cur) tokens.push(cur);
    out.push({ at: m.index, tokens });
  }
  return out;
}
// The cause a token names when it is a quoted literal ('x' or "x", a plain identifier); null for anything else (a variable, a bracketed expression, a named parameter, a missing argument).
const psLiteralCause = tok => { const m = typeof tok === 'string' ? /^(['"])([A-Za-z][A-Za-z0-9_]*)\1$/.exec(tok) : null; return m ? m[2] : null; };
// Where the cause stands in a call: Invoke-HeadBackendLatch <cause> <why>; Enter-SafeState <reason> <cause>; Invoke-Stop <reason> <cause> [<via>].
const PS_CAUSE_ARG = { 'Invoke-HeadBackendLatch': 0, 'Enter-SafeState': 1, 'Invoke-Stop': 1 };
// A name that is a head-PLC cause wherever it is passed from.
const PLC_CAUSE_NAME = /^(head_plc_|head_backend_|plc_)/;
// The codes that a run can be stopped with because of the head PLC, read from the sources. { codes: Set, found: [function names found], missing: [names not found], origin: Map(code -> [where]),
// latch: Set (the causes of Invoke-HeadBackendLatch), unreadable: [calls whose cause the walk cannot read], latchCalls, otherLiterals: Set, otherNonLiteral: number }.
function plcDerivedStopCodes(srcs, whyKeys) {
  const out = { codes: new Set(), found: [], missing: [], origin: new Map(), latch: new Set(), unreadable: [], latchCalls: 0, otherLiterals: new Set(), otherNonLiteral: 0 };
  const add = (code, where) => { out.codes.add(code); if (!out.origin.has(code)) out.origin.set(code, []); if (!out.origin.get(code).includes(where)) out.origin.get(code).push(where); };
  const fns = [['cycle', 'Get-RunFaultForRefusalCode'], ['cycle', 'Get-RunFaultForResetCause'], ['headplc', 'Get-HeadPlcStepCause'], ['headplc', 'Step-HeadPlcLink']];
  for (const [file, name] of fns) {
    const b = psBody(srcs[file], name);
    if (b === null) { out.missing.push(name); continue; }
    out.found.push(name);
    for (const c of returnedCodes(b)) add(c, `${name} (${SRC_FILE[file]})`);
  }
  const gfc = psBody(srcs.cycle, 'Get-RunFaultCodes');
  if (gfc === null) out.missing.push('Get-RunFaultCodes');
  else {
    out.found.push('Get-RunFaultCodes');
    const m = gfc.match(/\bfaults\s*=\s*@\(([^)]*)\)/);
    for (const x of m ? [...m[1].matchAll(/'([a-z0-9_]+)'/g)].map(y => y[1]) : []) if (x.startsWith('head_plc_')) add(x, 'Get-RunFaultCodes (cycle.ps1)');
  }
  for (const k of whyKeys) if (/^(head_plc_|head_backend_)/.test(k)) add(k, 'PRD_WHY_FA');
  // The causes of the head-backend latch and of the head-PLC safe states.
  const clean = {};
  for (const k of ['cycle', 'headplc', 'server']) clean[k] = typeof srcs[k] === 'string' ? psClean(srcs[k]) : '';
  const latchBody = psRange(clean.headplc, 'Invoke-HeadBackendLatch');
  if (latchBody === null) out.missing.push('Invoke-HeadBackendLatch'); else out.found.push('Invoke-HeadBackendLatch');
  const safeBody = psRange(clean.server, 'Enter-HeadPlcSafeState');
  if (safeBody === null) out.missing.push('Enter-HeadPlcSafeState'); else out.found.push('Enter-HeadPlcSafeState');
  const within = (r, at) => r !== null && at >= r[0] && at < r[1];
  for (const file of ['cycle', 'headplc', 'server']) {
    const text = clean[file];
    for (const call of psCalls(text, 'Invoke-HeadBackendLatch')) {
      out.latchCalls++;
      const lit = psLiteralCause(call.tokens[PS_CAUSE_ARG['Invoke-HeadBackendLatch']]);
      if (lit === null) { out.unreadable.push(`Invoke-HeadBackendLatch in ${SRC_FILE[file]}: the cause is not a quoted literal (${String(call.tokens[0])})`); continue; }
      out.latch.add(lit);
      add(lit, `Invoke-HeadBackendLatch (${SRC_FILE[file]})`);
    }
    for (const fn of ['Enter-SafeState', 'Invoke-Stop']) {
      for (const call of psCalls(text, fn)) {
        // The latch's own call of Enter-SafeState passes the latch's parameter; its causes are the ones read at the latch's callers.
        if (file === 'headplc' && within(latchBody, call.at)) continue;
        const lit = psLiteralCause(call.tokens[PS_CAUSE_ARG[fn]]);
        const byPlace = file === 'headplc' || (file === 'server' && within(safeBody, call.at));
        const where = file === 'headplc' ? `${fn} in headplc.ps1` : `${fn} in Enter-HeadPlcSafeState (webui-server.ps1)`;
        if (byPlace) {
          if (lit === null) out.unreadable.push(`${where}: the cause is not a quoted literal (${String(call.tokens[PS_CAUSE_ARG[fn]])})`);
          else add(lit, where);
        } else if (lit !== null && PLC_CAUSE_NAME.test(lit)) add(lit, `${fn} (${SRC_FILE[file]})`);
        else if (lit !== null) out.otherLiterals.add(lit);
        else out.otherNonLiteral++;
      }
    }
  }
  return out;
}
const PLC_STOP_FLOOR = ['head_rebooted', 'head_plc_link', 'head_plc_fault', 'head_plc_refused', 'head_plc_link_lost', 'head_plc_watchdog', 'gantry_token', 'head_backend_t13_expired', 'head_backend_evidence'];
// prdWhyFa and the tables it reads, run alone in a vm. Returns (statusObjectOrNull, code, state, pausedFor) => text, or null when the page lacks a part of it.
function runCardOf(html) {
  const code = codeOf(html);
  const lit = n => { const L = literal(code, n); return L && L.obj ? `const ${n} = ${L.src};\n` : ''; };
  const fnSrc = n => { const at = code.indexOf(`function ${n}(`); if (at < 0) return ''; const end = code.indexOf('\n}\n', at); return end < 0 ? '' : code.slice(at, end + 3) + '\n'; };
  const lineSrc = n => { const at = code.indexOf(`const ${n} = `); if (at < 0) return ''; const end = code.indexOf('\n', at); return code.slice(at, end) + '\n'; };
  const src = lit('REFUSAL_CODE_FA') + lit('PRD_WHY_FA') + lit('PRD_WHY_PLC_FA') + lineSrc('PRD_CONSOLE_LOST_PAUSING_FA') + lineSrc('PRD_CONSOLE_LOST_FA') + fnSrc('prdHeadBackendIsPlc') + fnSrc('prdWhyFa');
  if (!/function prdWhyFa\(/.test(src) || !/const REFUSAL_CODE_FA = /.test(src) || !/const PRD_WHY_FA = /.test(src)) return null;
  const ctx = vm.createContext({});
  try { vm.runInContext(src, ctx, { filename: 'run-card.js' }); } catch (e) { return null; }
  return (status, c, state = 'stopped', pausedFor = '') => {
    try { return vm.runInContext(`var machineState = ${status === undefined ? 'undefined' : JSON.stringify(status)}; prdWhyFa(${JSON.stringify(c)}, ${JSON.stringify(state)}, ${JSON.stringify(pausedFor)})`, ctx); } catch (e) { return null; }
  };
}
function runCardChecks(html, srcs) {
  const code = codeOf(html);
  const card = runCardOf(html);
  check(card !== null, '(rank 11) prdWhyFa and the tables it reads run alone in a vm');
  const why = (literal(code, 'PRD_WHY_FA') || {}).obj || {};
  const ref = (literal(code, 'REFUSAL_CODE_FA') || {}).obj || {};
  const plcLit = literal(code, 'PRD_WHY_PLC_FA');
  const plcWhy = plcLit && plcLit.obj ? plcLit.obj : {};
  const derived = plcDerivedStopCodes(srcs, Object.keys(why));
  check(derived.missing.length === 0, '(rank 11) the sources of the PLC-derived stop codes are found (Get-RunFaultForRefusalCode, Get-RunFaultForResetCause, Get-HeadPlcStepCause, Step-HeadPlcLink, Get-RunFaultCodes, Invoke-HeadBackendLatch, Enter-HeadPlcSafeState)', derived.missing.join(', '));
  info(`the walk reads ${derived.codes.size} PLC-derived run-stop codes from the sources: ${[...derived.codes].sort().join(', ')}`);
  for (const c of [...derived.codes].sort()) info(`  ${c} <- ${derived.origin.get(c).join('; ')}`);
  info(`the walk read ${derived.latchCalls} call(s) of Invoke-HeadBackendLatch (causes: ${[...derived.latch].sort().join(', ')}); other stop causes seen, not head-PLC by name or place: ${[...derived.otherLiterals].sort().join(', ')}; ${derived.otherNonLiteral} Enter-SafeState / Invoke-Stop call(s) elsewhere have a cause that is a variable and are NOT walked (Invoke-SoftwareStop, the body of Enter-SafeState)`);
  const lacking = PLC_STOP_FLOOR.filter(c => !derived.codes.has(c));
  check(lacking.length === 0, `(rank 11) the walk reads at least the ${PLC_STOP_FLOOR.length} PLC-derived run-stop codes known today from the sources (a refactor cannot empty it)`, `missing: ${lacking.join(', ')}; read: ${[...derived.codes].join(', ')}`);
  // Re-review of fix chain 2, item 4: the causes of the head-backend latch and of the head-PLC safe states are PLC-derived run-stop codes too, and a call the walk cannot read is a failure, not a gap.
  check(derived.unreadable.length === 0, '(re-review 4) every Invoke-HeadBackendLatch call, and every Enter-SafeState / Invoke-Stop call in headplc.ps1 or in Enter-HeadPlcSafeState, names its cause as a quoted literal the walk can read', derived.unreadable.join(' | '));
  check(derived.latchCalls >= 3 && derived.latch.has('head_backend_t13_expired') && derived.latch.has('head_backend_evidence'), '(re-review 4) the walk found the calls of Invoke-HeadBackendLatch in headplc.ps1 and webui-server.ps1 and read both latch causes', `calls: ${derived.latchCalls}; causes: ${[...derived.latch].join(', ')}`);
  // The list of codes that await the owner's Persian: checked against the sources, against the card, and pinned.
  const awaiting = Object.keys(HEAD_PLC_AWAITING_OWNER_TEXT).sort();
  check(awaiting.join(',') === AWAITING_PINNED, '(re-review 4) the codes that await the owner are exactly gantry_token, head_backend_evidence and head_backend_t13_expired (adding one is a deliberate edit of this test)', awaiting.join(','));
  const notDerived = awaiting.filter(c => !derived.codes.has(c));
  check(notDerived.length === 0, '(re-review 4) every code on the awaiting-owner list is a PLC-derived run-stop code the sources produce', notDerived.join(', '));
  if (card === null) return;
  // The backends the page can read while the code is on a run: the PLC ones, and, for a cause that only the latch puts there, refused (the latch sets it before the safe state is entered).
  const sentences = ['plc-sim', 'plc-bench'];
  const backendsOf = c => (derived.latch.has(c) ? [...sentences, 'refused'] : sentences);
  const hasText = t => typeof t === 'string' && PERSIAN.test(t) && !/کد ناشناخته/.test(t) && t.includes(E_STOP);
  const showsOf = (c, backend) => { const t = card({ head_backend: { backend } }, c); return hasText(t) ? 'a Persian text with the E-Stop sentence' : (typeof t === 'string' && /کد ناشناخته/.test(t)) ? 'the unknown-code line' : 'a Persian line without the E-Stop sentence'; };
  const stillAwaiting = [];
  for (const code1 of [...derived.codes].sort()) {
    const bs = backendsOf(code1);
    if (code1 in HEAD_PLC_AWAITING_OWNER_TEXT) {
      const ok = bs.filter(b => hasText(card({ head_backend: { backend: b } }, code1)));
      // A text that shows under some of the backends and not under all is a text in the wrong table (PRD_WHY_PLC_FA only, for a code that occurs under refused).
      check(ok.length === 0 || ok.length === bs.length, `(re-review 4) ${code1}: a text with the E-Stop sentence shows under every backend the page can read for it or under none (shows under ${ok.join(', ') || 'none'}; needed: ${bs.join(', ')})`);
      // A text that shows under all of them means the owner's text was written: the entry must come off the list.
      check(ok.length < bs.length, `(re-review 4) ${code1} is on the awaiting-owner list and its text with the E-Stop sentence does not yet show under ${bs.join(', ')} (once it does, remove the code from HEAD_PLC_AWAITING_OWNER_TEXT; a stale entry fails here)`, `the text shows under ${ok.join(', ')}`);
      if (ok.length === 0) stillAwaiting.push(code1);
      continue;
    }
    for (const backend of bs) {
      const t = card({ head_backend: { backend } }, code1);
      check(hasText(t), `(rank 11) the run card under ${backend} shows a Persian text with the E-Stop sentence for the PLC-derived stop code ${code1}`, typeof t === 'string' ? t.slice(0, 90) : String(t));
    }
  }
  // Said plainly on every run, and not counted as a pass: which codes still have no Persian text with the E-Stop sentence, and what the card shows for each.
  if (!collecting) {
    for (const c of stillAwaiting) console.log(`AWAITING-OWNER ${c}: no Persian run-card text with the E-Stop sentence; under ${backendsOf(c).join(', ')} the card shows ${[...new Set(backendsOf(c).map(b => showsOf(c, b)))].join(' / ')} [${derived.origin.get(c) ? derived.origin.get(c).join('; ') : 'not read from the sources'}] (${HEAD_PLC_AWAITING_OWNER_TEXT[c]})`);
    console.log(`AWAITING-OWNER ${stillAwaiting.length} of ${derived.codes.size} PLC-derived run-stop codes have no Persian run-card text with the E-Stop sentence: ${stillAwaiting.join(', ')}. The page is unchanged for them until the owner decides (docs/SAFETY-RESIDUALS.md, 2026-11-06, "re-review of fix chain 2: fixes, page").`);
  }
  // ---- head_rebooted under a PLC backend: the PLC sentence, made of authored sentences only ----
  const rs = ref.head_plc_restart_unacknowledged || '';
  const cut = 'فرض می‌شوند.';
  const ci = rs.indexOf(cut);
  const first = ci < 0 ? '' : rs.slice(0, ci + cut.length);
  const second = ci < 0 ? '' : rs.slice(ci + cut.length).trim();
  const f = why.head_plc_fault || '';
  const a = f.indexOf('اجرا متوقف شد.');
  const b = f.indexOf(E_STOP);
  const mid = a < 0 || b < 0 ? '' : f.slice(a, b).trim();
  check(first !== '' && second !== '' && mid.startsWith('اجرا متوقف شد.') && mid.includes('توقف نرم‌افزاری') && mid.endsWith('بررسی کنید.'), '(rank 11) the authored pieces are found: the two sentences of the restart refusal and the stopped / software-stop sentences of head_plc_fault');
  const exact = [first, mid, second, E_STOP].join(' ');
  for (const backend of sentences) {
    const t = card({ head_backend: { backend } }, 'head_rebooted');
    check(t === exact, `(rank 11) under ${backend} the run card's head_rebooted is the authored restart sentence, "run stopped / software stop", the Reset-window sentence and the E-Stop sentence, in that order and nothing else`, String(t).slice(0, 120));
    check(typeof t === 'string' && t !== ref.head_rebooted && !t.includes('برد هد') && !t.includes('⌂ ریست هد'), `(rank 11) under ${backend} it does not name the head board or the vendor's head-reset button`);
    check(typeof t === 'string' && t.includes('PLC هد') && t.includes('پنجرهٔ آن') && t.endsWith(E_STOP), `(rank 11) under ${backend} it names the PLC, points at the Reset dialog's window and ends with the E-Stop sentence`);
  }
  check(plcWhy.head_rebooted === exact, '(rank 11) PRD_WHY_PLC_FA.head_rebooted is that sentence', String(plcWhy.head_rebooted).slice(0, 80));
  check(Object.keys(plcWhy).join(',') === 'head_rebooted', '(rank 11) PRD_WHY_PLC_FA holds head_rebooted and nothing else', Object.keys(plcWhy).join(', '));
  // ---- the vendor text is untouched everywhere else ----
  const noPlc = [['vendor-udp', { head_backend: { backend: 'vendor-udp' } }], ['refused', { head_backend: { backend: 'refused' } }], ['no backend', {}], ['no status', null], ['status undefined', undefined],
    ['backend not an object', { head_backend: 'plc-sim' }], ['backend name not a string', { head_backend: { backend: 7 } }], ['upper case', { head_backend: { backend: 'PLC-SIM' } }]];
  for (const [label, st] of noPlc) {
    const t = card(st, 'head_rebooted');
    check(t === ref.head_rebooted && typeof t === 'string' && t.includes('⌂ ریست هد'), `(rank 11) with ${label} the run card still shows the vendor head_rebooted text`, String(t).slice(0, 80));
  }
  const keys = [...new Set([...Object.keys(why), ...Object.keys(plcWhy)])];
  const changed = keys.filter(k => card({ head_backend: { backend: 'vendor-udp' } }, k) !== (k in why ? why[k] : ref[k]));
  check(changed.length === 0, '(rank 11) under vendor-udp every text of PRD_WHY_FA (and the vendor head_rebooted) is what it was', changed.join(', '));
  const changedPlc = Object.keys(why).filter(k => card({ head_backend: { backend: 'plc-sim' } }, k) !== why[k]);
  check(changedPlc.length === 0, '(rank 11) under plc-sim no entry of PRD_WHY_FA is replaced (only head_rebooted, which PRD_WHY_FA does not hold)', changedPlc.join(', '));
  check(card({ head_backend: { backend: 'plc-sim' } }, 'console_lost', 'paused') === card({ head_backend: { backend: 'vendor-udp' } }, 'console_lost', 'paused')
    && card({ head_backend: { backend: 'plc-sim' } }, '', 'paused', 'each') === card({ head_backend: { backend: 'vendor-udp' } }, '', 'paused', 'each'), '(rank 11) the console_lost and paused texts do not depend on the backend');
  // ---- typo check ----
  check(rs.includes(AUTHORED_JOIN) && exact.split(AUTHORED_JOIN).length === 2, '(rank 11) the one "Zها" join of the new text is the one of the authored restart refusal (allowed only there)');
  const tp = typoProblemsAllowing(exact, AUTHORED_JOIN);
  check(tp.length === 0, '(typo) PRD_WHY_PLC_FA.head_rebooted', tp.join('; '));
  check(typeof plcWhy.head_rebooted === 'string' && typoProblemsAllowing(plcWhy.head_rebooted, AUTHORED_JOIN).length === 0, '(typo) the text as the page holds it');
  check(typoProblems(exact).join('; ') === 'a Latin letter glued to a Persian letter', '(typo) without the allowance the check flags exactly the authored join and nothing else');
  // ---- the code of the page: the reader is the one the Reset dialog uses, and the table is read after console_lost and the paused case ----
  const rd = code.indexOf('function prdHeadBackendIsPlc() {');
  const rdEnd = rd < 0 ? -1 : code.indexOf('\n}\n', rd);
  check(rd >= 0 && rdEnd > rd && /backend === 'plc-sim' \|\| backend === 'plc-bench'/.test(code.slice(rd, rdEnd)), '(rank 11) prdHeadBackendIsPlc is true for plc-sim and plc-bench only (the two names of the Reset dialog and of cycle.ps1)');
  const wf = code.indexOf('function prdWhyFa(');
  const wfEnd = wf < 0 ? -1 : code.indexOf('\n}\n', wf);
  const wb = wf < 0 ? '' : code.slice(wf, wfEnd);
  const iPlc = wb.indexOf('PRD_WHY_PLC_FA');
  check(iPlc > wb.indexOf("c === 'console_lost'") && iPlc > wb.indexOf("c === '' && state === 'paused'") && iPlc < wb.indexOf('PRD_WHY_FA, c') && /prdHeadBackendIsPlc\(\) && /.test(wb), '(rank 11) prdWhyFa reads PRD_WHY_PLC_FA only when the backend is a PLC one, after console_lost and the paused case, before PRD_WHY_FA');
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
async function allChecks(html, withBrowser, srcs = SRC0) {
  codeChecks(html);
  runCardChecks(html, srcs);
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
  // rank 11: the run card's PLC sentence for head_rebooted, the reader that chooses it, and the walk over every PLC-derived stop code
  ['plc-table-not-consulted', "  if (prdHeadBackendIsPlc() && Object.prototype.hasOwnProperty.call(PRD_WHY_PLC_FA, c)) return", "  if (false && Object.prototype.hasOwnProperty.call(PRD_WHY_PLC_FA, c)) return", false],
  ['plc-table-for-every-backend', "  if (prdHeadBackendIsPlc() && Object.prototype.hasOwnProperty.call(PRD_WHY_PLC_FA, c)) return", "  if (Object.prototype.hasOwnProperty.call(PRD_WHY_PLC_FA, c)) return", false],
  ['plc-reader-accepts-refused', "  return backend === 'plc-sim' || backend === 'plc-bench';", "  return backend !== '' && backend !== 'vendor-udp';", false],
  ['plc-reader-only-sim', "  return backend === 'plc-sim' || backend === 'plc-bench';", "  return backend === 'plc-sim';", false],
  ['plc-reader-ignores-status', "  return backend === 'plc-sim' || backend === 'plc-bench';", "  return true;", false],
  ['plc-rebooted-e-stop-dropped', null, null, false],
  ['plc-rebooted-vendor-text-back', null, null, false],
  ['plc-rebooted-vendor-button-added', "در پنجرهٔ آن تأیید کنید. اگر چیزی هنوز", "در پنجرهٔ آن تأیید کنید. «⌂ ریست هد» را بزنید. اگر چیزی هنوز", false],
  ['plc-rebooted-software-stop-sentence-dropped', "اجرا متوقف شد. این یک توقف نرم‌افزاری است؛ وضعیت PLC هد از این صفحه معلوم نیست، پس پیش از ادامه آن را بررسی کنید. ریست را بزنید", "اجرا متوقف شد. ریست را بزنید", false],
  ['plc-rebooted-restart-sentence-dropped', "PLC هد از نو راه‌اندازی شد (شمارندهٔ BOOT_COUNT عوض شده است): شمارش همهٔ Zها نامعلوم است و قطعه‌های روی نازل افتاده فرض می‌شوند. اجرا متوقف شد.", "اجرا متوقف شد.", false],
  ['plc-rebooted-extra-clause', "قطعه‌های روی نازل افتاده فرض می‌شوند. اجرا متوقف شد.", "قطعه‌های روی نازل افتاده فرض می‌شوند. همهٔ نازل‌ها را با چشم ببینید. اجرا متوقف شد.", false],
  ['plc-rebooted-glued-latin-letter', "PLC هد از نو راه‌اندازی شد (شمارندهٔ BOOT_COUNT عوض شده است): شمارش همهٔ Zها نامعلوم است و قطعه‌های روی نازل افتاده فرض می‌شوند. اجرا", "PLCهد از نو راه‌اندازی شد (شمارندهٔ BOOT_COUNT عوض شده است): شمارش همهٔ Zها نامعلوم است و قطعه‌های روی نازل افتاده فرض می‌شوند. اجرا", false],
  // re-review of fix chain 2, item 4: the awaiting-owner list is checked against the card from both sides. A text for an awaiting code appears in the page (built from an authored entry that carries the E-Stop
  // sentence, so no Persian is written here): in PRD_WHY_FA, where it shows under every backend (the list is then stale and must fail), and in PRD_WHY_PLC_FA only, where it shows under plc-sim and plc-bench and not under refused.
  ['awaiting-code-text-in-prd-why-fa', null, null, false],
  ['awaiting-code-text-in-plc-table-only', null, null, false],
  ['notice-fixed-again', null, null, true],
  ['notice-in-body-not-header', null, null, true],
];
// Mutants of the two server sources the walk reads (cycle.ps1, headplc.ps1): the page is the original, and the sources gain a PLC-derived stop code that the page has no words for, or lose the function
// that names one. The old test (the head_plc_ keys of PRD_WHY_FA) could not see any of the first three, because it never read the sources.
const sourceMutants = [
  ['source-reset-cause-gains-an-unworded-head-plc-code', 'cycle', "if ($cause -ceq 'contract') { return 'head_plc_link' }", "if ($cause -ceq 'x') { return 'head_plc_unworded' }; if ($cause -ceq 'contract') { return 'head_plc_link' }"],
  ['source-reset-cause-gains-an-unworded-unprefixed-code', 'cycle', "if ($cause -ceq 'contract') { return 'head_plc_link' }", "if ($cause -ceq 'x') { return 'plc_unworded' }; if ($cause -ceq 'contract') { return 'head_plc_link' }"],
  ['source-step-cause-gains-an-unworded-code', 'headplc', "if ($fault -ne 0) { return 'head_plc_fault' }", "if ($fault -ne 0) { return 'head_plc_fault' }; if ($fault -eq 99) { return 'plc_unworded_too' }"],
  ['source-reset-cause-function-renamed', 'cycle', 'function Get-RunFaultForResetCause(', 'function Get-RunFaultForResetCauseRenamed('],
  // re-review of fix chain 2, item 4: the causes of the head-backend latch and of the head-PLC safe states. The first one is "a new cause string that is added to the server and to no table".
  ['source-latch-gains-a-call-with-a-cause-no-table-has', 'headplc', "Invoke-HeadBackendLatch 'head_backend_t13_expired'", "Invoke-HeadBackendLatch 'head_backend_unworded' 'x'; Invoke-HeadBackendLatch 'head_backend_t13_expired'"],
  ['source-server-latch-call-gets-a-new-cause', 'server', "Invoke-HeadBackendLatch 'head_backend_evidence' ('the evidence check threw: '", "Invoke-HeadBackendLatch 'head_backend_check_threw' ('the evidence check threw: '"],
  ['source-latch-cause-is-a-variable', 'headplc', "Invoke-HeadBackendLatch 'head_backend_evidence' ('machine evidence under '", 'Invoke-HeadBackendLatch $evCause (\'machine evidence under \''],
  ['source-server-latch-call-commented-out', 'server', "catch { Invoke-HeadBackendLatch 'head_backend_evidence' ('the evidence check threw: '", "catch { # Invoke-HeadBackendLatch 'head_backend_evidence' ('the evidence check threw: '"],
  ['source-latch-definition-renamed', 'headplc', 'function Invoke-HeadBackendLatch(', 'function Invoke-HeadBackendLatchRenamed('],
  ['source-safe-state-body-gains-a-cause-no-table-has', 'server', 'Enter-SafeState $text "head_plc_fault"', 'Enter-SafeState $text "unworded_safe_cause"'],
  ['source-headplc-gains-a-stop-call-with-a-literal-cause', 'headplc', 'function Invoke-HeadBackendLatch(', "function Invoke-HeadPlcNewStop() { Enter-SafeState 'x' 'unworded_in_headplc' }\nfunction Invoke-HeadBackendLatch("],
  ['source-headplc-gains-a-stop-call-with-a-variable-cause', 'headplc', 'function Invoke-HeadBackendLatch(', "function Invoke-HeadPlcNewStop($c) { Invoke-Stop 'x' $c }\nfunction Invoke-HeadBackendLatch("],
  ['source-server-stop-call-with-a-head-backend-name', 'server', 'Enter-SafeState "Operator disarmed" "operator_disarm"', 'Enter-SafeState "Operator disarmed" "head_backend_zzz"'],
];
// Controls: source edits that must leave every check passing (a call written only in a comment is not a call). They show that the reader skips comments, so that its failures on the mutants above are not
// failures on any mention of a name.
const sourceControls = [
  ['control-full-line-comment-with-a-latch-call', 'headplc', 'function Invoke-HeadBackendLatch(', "# Invoke-HeadBackendLatch 'head_backend_commented' 'x'\nfunction Invoke-HeadBackendLatch("],
  ['control-trailing-comment-with-a-stop-call', 'headplc', "\n$script:headBackendPre = ''\n", "\n$script:headBackendPre = '' # Enter-SafeState 'x' 'commented_cause'; Invoke-Stop 'x' $c\n"],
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
    case 'plc-rebooted-e-stop-dropped': {
      const m = new RegExp(`(  head_rebooted: 'PLC هد[^']*?)\\s*${E.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}'`).exec(html);
      return m ? html.replace(m[0], () => m[1] + "'") : null;
    }
    case 'plc-rebooted-vendor-text-back': {
      const ref = literal(code, 'REFUSAL_CODE_FA');
      const m = /(  head_rebooted: )'PLC هد[^']*'(,\n\};)/.exec(html);
      return m && ref && ref.obj ? html.replace(m[0], () => m[1] + "'" + ref.obj.head_rebooted + "'" + m[2]) : null;
    }
    case 'run-fa-awaiting-decision-17': {
      const m = /(  nozzle_r8_parked: \{ what: ')[^']*(', fix: ')[^']*('\s*\},)/.exec(html);
      return m ? html.replace(m[0], () => m[1] + 'نازل {nozzle} روی PLC هد پارک است و حرکت نمی‌کند (تصمیم ۱۷، گزینهٔ الف، هنوز تأیید نشده است).' + m[2] + 'نازل‌های ۵ و ۷ تا تصمیم ۱۷ در برنامه نمی‌آیند؛ قطعه‌ها را به نازل‌های دیگر بدهید.' + m[3]) : null;
    }
    case 'cap-names-2-mm': {
      const m = /(  z_unknown_raise_cap: ')[^']*(',)/.exec(html);
      return m ? html.replace(m[0], () => m[1] + 'ارتفاع این نازل معلوم نیست: فقط حرکت رو به بالا و هر بار حداکثر ۲ میلی‌متر مجاز است. کم‌کم بالا ببرید، نگاه کنید، و سپس در پنجرهٔ ریست اعلام کنید که در بالاترین نقطه است.' + m[2]) : null;
    }
    case 'awaiting-code-text-in-prd-why-fa':
    case 'awaiting-code-text-in-plc-table-only': {
      const authored = why && why.obj ? why.obj.head_plc_refused : null;
      const anchor = name === 'awaiting-code-text-in-prd-why-fa' ? 'const PRD_WHY_FA = {\n' : 'const PRD_WHY_PLC_FA = {\n';
      if (typeof authored !== 'string' || html.split(anchor).length !== 2) return null;
      return html.replace(anchor, () => anchor + `  head_backend_evidence: ${JSON.stringify(authored)},\n`);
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
  if (failed.length > 0 || threw) { killed++; console.log(`PASS mutant ${name} is killed by ${failed.length ? failed.length + ' check(s), first: ' + failed[0] : 'an error: ' + String(threw && threw.message).slice(0, 80)}`); if (process.env.MUTANT_DETAIL) for (const f of failed) console.log(`     killed-by: ${f}`); }
  else { console.log(`FAIL mutant ${name} survived: every check passed on the edited page`); failures++; }
}
for (const [name, file, from, to] of sourceMutants) {
  const n = SRC0[file].split(from).length - 1;
  if (n !== 1) { console.log(`FAIL source mutant ${name}: its from-text is found ${n} times in ${SRC_FILE[file]}, not once (the mutant itself is wrong)`); failures++; continue; }
  const srcs = { ...SRC0, [file]: SRC0[file].replace(from, () => to) };
  collecting = [];
  let threw = null;
  try { await allChecks(html0, false, srcs); } catch (e) { threw = e; }
  const failed = collecting;
  collecting = null;
  if (failed.length > 0 || threw) { killed++; console.log(`PASS mutant ${name} is killed by ${failed.length ? failed.length + ' check(s), first: ' + failed[0] : 'an error: ' + String(threw && threw.message).slice(0, 80)}`); if (process.env.MUTANT_DETAIL) for (const f of failed) console.log(`     killed-by: ${f}`); }
  else { console.log(`FAIL mutant ${name} survived: every check passed with the edited source`); failures++; }
}
console.log(`mutants killed: ${killed} of ${mutants.length + sourceMutants.length}`);
let controlsHeld = 0;
for (const [name, file, from, to] of sourceControls) {
  const n = SRC0[file].split(from).length - 1;
  if (n !== 1) { console.log(`FAIL control ${name}: its from-text is found ${n} times in ${SRC_FILE[file]}, not once (the control itself is wrong)`); failures++; continue; }
  const srcs = { ...SRC0, [file]: SRC0[file].replace(from, () => to) };
  collecting = [];
  let threw = null;
  try { await allChecks(html0, false, srcs); } catch (e) { threw = e; }
  const failed = collecting;
  collecting = null;
  if (failed.length === 0 && !threw) { controlsHeld++; console.log(`PASS control ${name}: every check still passes (a name that stands only in a comment is not read)`); }
  else { console.log(`FAIL control ${name}: ${failed.length} check(s) failed, first: ${failed[0]}${threw ? '; threw ' + String(threw.message).slice(0, 80) : ''}`); failures++; }
}
console.log(`controls held: ${controlsHeld} of ${sourceControls.length}`);
if (skippedLayout) skip(`the layout half of ${skippedLayout} mutant(s) did not run (no browser); the static and stub-DOM checks killed them above`);
if (browserHandle && browserHandle.browser) await browserHandle.browser.close();
console.log(failures ? `${failures} check(s) failed` : 'all checks passed');
process.exit(failures ? 1 : 0);
