// Offline test of the page's placement-file import (S4, 2026-11-11): the hardened reader that replaced a naive split on commas, its preview, and the way a
// file the operator accepts reaches the job.
//
//   node scripts/test_placement_import.mjs [path/to/index.html]
//
// Four things, in order:
//   A  the PURE part of the IMP block of webui/index.html (impParse and what it uses), run ALONE in an empty vm context against the fixtures of scripts/fixtures/placement/
//      (KiCad .pos and CSV, Altium with its preface and mils, EasyEDA / JLC with a BOM and unit suffixes, semicolons with decimal commas, tabs, quoted cells with commas, quotes
//      and line breaks in them, a file with a bad row of every kind, a quote left open) and against inline cases: the delimiter, RFC-4180 quoting, the header words of each CAD
//      tool, the unit (header, comment, cell suffix, the operator's choice, a conflict), the decimal mark, every refusal with its line number (a number that is not a number is
//      REFUSED, never 0), the side words EXACTLY (not a part of a word), duplicates, fiducial rows (the same two tests as the page's isFiducialLike), the plan's own limits, the
//      operator's column mapping, and a parser that never throws and never changes what it was given;
//   B  the block and the page's markup read as text: the preview card, the picker and the drop target still there, the block names no route and no request function, the names
//      it uses of the rest of the page pinned (no board origin, no feeder, no calibration, no motion), the replacement holding the job's own lock;
//   C  the block in the WHOLE page, run unchanged in a node vm against a stand-in DOM, a fake clock, a FileReader that hands over the file's text and a fake server that keeps
//      the job and every version it replaced: reading a file changes nothing; the preview says «جایگزین چیدمان فعلی می‌شود؛ نسخهٔ قبلی در تاریخچه می‌ماند» when that is TRUE and
//      says what is not true when it is not; «وارد کردن» goes through the job's own dirty mark and its one autosave (a change the autosave had not yet written is written first,
//      so the previous version really is kept; one write, never a second writer); the board origin, the flips, the panel, the marks and every feeder and nozzle stay unless the
//      operator ticks the box that takes them; rows with errors need an «I know»; a column or a unit the operator corrects is used; and every request of the whole session
//      was one of the job's own routes or a background read: nothing was sent to a machine;
//   D  everything the page showed is Persian and says nothing undefined.
//
// WARNING Nothing here is a safety function, and the import adds none. A green run says the page reads a placement file the way its preview says, refuses what it cannot read
// instead of guessing, and puts the result in the job the way the job's own autosave does; it says nothing about whether a position in a CAD file is where the board really is
// (an imported position is a number until the camera has looked at it), and it sends nothing to a machine. The standing residuals are unchanged: a single-channel E-stop that
// needs a person, and it is the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel
// limit (the soft limits live only in the PowerShell host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of
// 106r on a Z lift is unproven. Not verified here: a real browser (its FileReader, its drag-and-drop), PowerShell 5.1, and anything on the machine.
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const here = dirname(fileURLToPath(import.meta.url));
const pagePath = resolve(process.argv[2] || join(here, '..', 'webui', 'index.html'));

let failures = 0;
function report(name, ok, detail) {
  if (ok) console.log(`PASS ${name}`);
  else { console.log(`FAIL ${name}` + (detail ? ` (${detail})` : '')); failures++; }
}
function done() {
  console.log(`failures: ${failures}`);
  process.exit(failures ? 1 : 0);
}
const PERSIAN = /[؀-ۿ]/;
const BAD_WORDS = /undefined|NaN|\[object|null/;
const clone = o => (o === undefined ? undefined : JSON.parse(JSON.stringify(o)));
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const sha = t => createHash('sha256').update(Buffer.from(t, 'utf8')).digest('hex');
const uniq = a => [...new Set(a)];
const fa = n => String(n).replace(/\d/g, d => '۰۱۲۳۴۵۶۷۸۹'[d]);
const strip = t => t.split('\n').map(l => l.replace(/\/\/.*$/, '')).join('\n');
const fixture = n => readFileSync(join(here, 'fixtures', 'placement', n), 'utf8');

const html = readFileSync(pagePath, 'utf8').replace(/^﻿/, '');
const serverText = readFileSync(join(here, '..', 'webui-server.ps1'), 'utf8').replace(/^﻿/, '');
const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
if (scripts.length !== 1) { report(`B: the page has exactly one inline script (found ${scripts.length})`, false); done(); }
const code = scripts[0][2];
const lineOffset = html.slice(0, scripts[0].index + scripts[0][0].indexOf('>') + 1).split('\n').length - 1;
const once = (t, s) => t.indexOf(s) >= 0 && t.indexOf(s, t.indexOf(s) + 1) < 0;

// ============================== the text of the block ==============================
const i0 = code.indexOf('// === IMP BEGIN ===');
const i1 = code.indexOf('// === IMP END ===');
const p0 = code.indexOf('// === IMP PURE BEGIN ===');
const p1 = code.indexOf('// === IMP PURE END ===');
report('B: the IMP block and its PURE part are in the page, once each marker, the pure part inside the block, after the job block and the history block', once(code, '// === IMP BEGIN ===') && once(code, '// === IMP END ===') && once(code, '// === IMP PURE BEGIN ===') && once(code, '// === IMP PURE END ===')
  && i0 >= 0 && i0 < p0 && p0 < p1 && p1 < i1 && i0 > code.indexOf('// === JOB END ===') && i0 > code.indexOf('// === HIST END ==='));
if (!(i0 >= 0 && p0 > i0 && p1 > p0 && i1 > p1)) done();
const impBlock = code.slice(i0, i1);
const pureBlock = code.slice(p0, p1 + '// === IMP PURE END ==='.length);
const pageBlock = code.slice(p1 + '// === IMP PURE END ==='.length, i1);
const syntax = (await import('node:child_process')).spawnSync(process.execPath, ['--check', '-'], { input: code, encoding: 'utf8' });
report('B: node --check on the whole inline script', syntax.status === 0, (syntax.stderr || '').trim().split('\n').slice(0, 3).join(' | '));
if (syntax.status !== 0) done();

// ============================== A. the pure part ==============================
const FORBIDDEN = /(?<![.\w$])(document|window|globalThis|self|fetch|serverFetch|api|XMLHttpRequest|localStorage|sessionStorage|indexedDB|setTimeout|setInterval|requestAnimationFrame|Date|performance|require|process|eval|Function|console|alert|confirm|prompt|navigator|location|FileReader|JOB|components|boardOrigin|panel|fiducials|logAction|showToast|esc|faNum|tpvFa|machineState|REACH)(?![\w$])(?!\s*:)|Math\.random/;
const hitP = FORBIDDEN.exec(strip(pureBlock));
report('A: by its text the PURE part names no page global, no network, no clock, no storage, no random (it is given everything it uses)', hitP === null, hitP ? hitP[0] : '');
const ctx = vm.createContext({});
try { vm.runInContext(pureBlock, ctx); } catch (e) { report('A: the PURE part runs alone in an empty context', false, String(e)); done(); }
const G = n => vm.runInContext(n, ctx);   // a const of the block is not a property of its context: ask the context
const NAMES = ['impTokenize', 'impHeaderInfo', 'impMapHeader', 'impHeaderCells', 'impTry', 'impNumber', 'impInferDecimal', 'impSide', 'impCommentUnit', 'impParse', 'impIsFiducial', 'impFa', 'impFaNum'];
report('A: the PURE part runs alone in an empty context and defines its functions', NAMES.every(n => G(`typeof ${n}`) === 'function'), NAMES.filter(n => G(`typeof ${n}`) !== 'function').join(','));
const P = (text, opts) => ctx.impParse(text, opts);
const shown = [];   // every sentence the pure part produced, for D
const note = (tag, t) => { if (typeof t === 'string' && t !== '') shown.push([tag, t]); };
const noteRes = (tag, r) => { r.errors.forEach(e => note(tag + ' error', e.text)); r.warnings.forEach(w => note(tag + ' warning', w.text)); note(tag + ' fatal', r.fatal); note(tag + ' unit note', r.unitNote); };
const rowsOf = r => r.rows.map(x => [x.ref, x.x, x.y, x.rot, x.side, x.fiducial]);

// ---- the fixtures, each as the tool that wrote it writes it
{
  const t = (name, expect) => {
    const r = P(fixture(name));
    noteRes(name, r);
    const got = { ok: r.ok, delimiter: r.delimiter, headerLine: r.headerLine, unit: r.unit + '/' + r.unitSource, decimal: r.decimal + '/' + r.decimalSource, counts: r.counts, map: r.map, errors: r.errors.map(e => e.line), warnings: r.warnings.map(w => w.code), dups: r.duplicates, rows: rowsOf(r) };
    report(`A: fixture ${name}: delimiter, header line, unit and its source, decimal mark, counts, column map, error lines, warnings, duplicates and every row`, same(got, expect), same(got, expect) ? '' : JSON.stringify(got));
    return r;
  };
  const C = (o) => Object.assign({ data: 0, ok: 0, bad: 0, top: 0, bottom: 0, fiducials: 0, pkgDefaulted: 0, comments: 0, ignoredBefore: 0 }, o);
  const M7 = { ref: 0, val: 1, pkg: 2, x: 3, y: 4, rot: 5, side: 6 };
  t('kicad.pos', { ok: true, delimiter: ' ', headerLine: 5, unit: 'mm/comment', decimal: 'dot/file', counts: C({ data: 6, ok: 6, top: 5, bottom: 1, fiducials: 2, comments: 1, ignoredBefore: 4 }), map: M7, errors: [], warnings: [], dups: [],
    rows: [['C1', 45.2, -31.75, 90, 'top', false], ['C2', 52.1, -31.75, 0, 'top', false], ['FID1', 5, -5, 0, 'top', true], ['FID2', 95, -75, 0, 'top', true], ['R1', 60.3, -40, 180, 'top', false], ['U1', 70, -50, 270, 'bottom', false]] });
  t('kicad.csv', { ok: true, delimiter: ',', headerLine: 1, unit: 'mm/default', decimal: 'dot/file', counts: C({ data: 6, ok: 6, top: 5, bottom: 1, fiducials: 2 }), map: M7, errors: [], warnings: ['unit_default'], dups: [],
    rows: [['C1', 45.2, -31.75, 90, 'top', false], ['C2', 52.1, -31.75, 0, 'top', false], ['FID1', 5, -5, 0, 'top', true], ['FID2', 95, -75, 0, 'top', true], ['R1', 60.3, -40, 180, 'top', false], ['U1', 70, -50, 270, 'bottom', false]] });
  t('altium.csv', { ok: true, delimiter: ',', headerLine: 4, unit: 'mil/header', decimal: 'dot/file', counts: C({ data: 3, ok: 3, top: 2, bottom: 1, ignoredBefore: 3 }), map: { ref: 0, val: 1, pkg: 3, x: 4, y: 5, rot: 6, side: 2 }, errors: [], warnings: [], dups: [],
    rows: [['C1', 45.72, -31.75, 90, 'top', false], ['R1', 60.96, -40.64, 180, 'top', false], ['U1', 71.12, -50.8, 270, 'bottom', false]] });
  t('jlc.csv', { ok: true, delimiter: ',', headerLine: 1, unit: 'mm/default', decimal: 'dot/file', counts: C({ data: 3, ok: 3, top: 2, bottom: 1 }), map: { ref: 0, val: 10, pkg: 1, x: 2, y: 3, rot: 9, side: 8 }, errors: [], warnings: ['unit_default'], dups: [],
    rows: [['C1', 45.2, 31.75, 90, 'top', false], ['R1', 60.3, 40, 180, 'top', false], ['U1', 70, 50, 270, 'bottom', false]] });
  t('semicolon-comma-decimal.csv', { ok: true, delimiter: ';', headerLine: 1, unit: 'mm/default', decimal: 'comma/file', counts: C({ data: 3, ok: 3, top: 2, bottom: 1 }), map: M7, errors: [], warnings: ['unit_default'], dups: [],
    rows: [['C1', 45.2, -31.75, 90, 'top', false], ['R1', 60.3, -40, 180, 'top', false], ['U1', 70.125, -50.5, 270, 'bottom', false]] });
  t('tab.tsv', { ok: true, delimiter: '\t', headerLine: 1, unit: 'mm/default', decimal: 'dot/file', counts: C({ data: 3, ok: 3, top: 2, bottom: 1 }), map: M7, errors: [], warnings: ['unit_default'], dups: [],
    rows: [['C1', 45.2, -31.75, 90, 'top', false], ['R1', 60.3, -40, 180, 'top', false], ['U1', 70, -50, 270, 'bottom', false]] });
  const q = t('quotes.csv', { ok: true, delimiter: ',', headerLine: 1, unit: 'mm/default', decimal: 'none/none', counts: C({ data: 4, ok: 4, top: 4 }), map: M7, errors: [], warnings: ['unit_default'], dups: [],
    rows: [['R1', 10, 20, 0, 'top', false], ['R2', 11, 21, 0, 'top', false], ['R3', 12, 22, 0, 'top', false], ['R4', 13, 23, 0, 'top', false]] });
  report('A: fixture quotes.csv: a quoted cell keeps its comma, its doubled quote and its line break, and the row after the cell with the line break is on the line the FILE says (line 6, not 5)',
    q.rows[0].val === '10k, 1%' && q.rows[1].val === 'say "hi"' && q.rows[2].val === 'multi\nline' && q.rows[3].pkg === 'R_0603, hand' && q.rows.map(x => x.line).join() === '2,3,4,6');
  t('mils.csv', { ok: true, delimiter: ',', headerLine: 1, unit: 'mil/header', decimal: 'dot/file', counts: C({ data: 2, ok: 2, top: 1, bottom: 1 }), map: M7, errors: [], warnings: [], dups: [],
    rows: [['R1', 25.4, 50.8, 0, 'top', false], ['R2', 38.1, 63.5127, 90, 'bottom', false]] });
  const b = t('broken.csv', { ok: true, delimiter: ',', headerLine: 1, unit: 'mm/default', decimal: 'none/none', counts: C({ data: 11, ok: 4, bad: 7, top: 3, bottom: 1 }), map: M7, errors: [3, 4, 5, 6, 9, 10, 11], warnings: ['unit_default'], dups: [{ ref: 'R6', lines: [7, 8] }],
    rows: [['R1', 10, 20, 0, 'top', false], ['R6', 10, 20, 0, 'top', false], ['R6', 11, 21, 0, 'top', false], ['R10', 30, 40, 0, 'bottom', false]] });
  report('A: fixture broken.csv: each bad row is refused with its own reason: a word where X should be, an empty Y, «Bottom Silk» as a side, a row that stops short, a word as the angle, an extra column (a comma in a value that is not quoted), a coordinate far outside the plan\'s limit',
    same(b.errors.map(e => e.codes), [['num_bad'], ['num_bad'], ['side_unknown'], ['short_row'], ['num_bad'], ['col_count'], ['coord_range']]) && b.errors[0].problems[0].field === 'x' && b.errors[1].problems[0].field === 'y' && b.errors[1].problems[0].why === 'empty' && b.errors[4].problems[0].field === 'rot');
  report('A: ... and each error names its line in Persian digits and the part (خط ۳ (R2): ...), and says «به‌جای صفر گذاشته نمی‌شود» for a number that is not a number; the refused parts are NOT in the rows and nothing was made into a 0',
    b.errors.every(e => e.text.startsWith('خط ' + fa(e.line))) && b.errors[0].text.includes('(R2)') && b.errors[0].text.includes('«abc»') && b.errors[0].text.includes('به‌جای صفر گذاشته نمی‌شود') && b.errors[1].text.includes('خالی است')
    && !b.rows.some(x => ['R2', 'R3', 'R4', 'R5', 'R7', 'R8', 'R9'].includes(x.ref)) && b.rows.every(x => !(x.x === 0 && x.y === 0)));
  report('A: ... the same name twice is reported with both lines (R6 on lines 7 and 8) and both rows are kept (the report is for the operator, the run plan refuses it)', same(b.duplicates, [{ ref: 'R6', lines: [7, 8] }]) && b.rows.filter(x => x.ref === 'R6').length === 2);
  const u = t('unterminated.csv', { ok: true, delimiter: ',', headerLine: 1, unit: 'mm/default', decimal: 'none/none', counts: C({ data: 2, ok: 1, bad: 1, top: 1 }), map: M7, errors: [3], warnings: ['unit_default'], dups: [],
    rows: [['R1', 10, 20, 0, 'top', false]] });
  report('A: fixture unterminated.csv: a quote that is never closed refuses the row it opens on (line 3), says so in Persian, and the rest of the file is not quietly read as other rows', u.errors[0].codes[0] === 'quote_open' && u.errors[0].text.includes('کوتیشن') && !u.rows.some(x => x.ref === 'R2' || x.ref === 'R3'));
  report('A: ... and the sentence says how many lines went into the open quote (this one and 1 more: R3 is swallowed too), so that the operator can see what was not read', u.errors[0].text.includes('این خط و ۱ خط بعدی تا انتهای فایل') && u.errors[0].text.includes('هیچ‌کدامشان خوانده نشد'), u.errors[0].text);
  const every = ['kicad.pos', 'kicad.csv', 'altium.csv', 'jlc.csv', 'semicolon-comma-decimal.csv', 'tab.tsv', 'quotes.csv', 'mils.csv', 'broken.csv', 'unterminated.csv'].map(n => P(fixture(n)));
  report('A: in every fixture every kept row has finite numbers for X, Y and the angle, a name of 1 to 64 characters, a package, a side that is top or bottom, and a line number', every.every(r => r.rows.every(x => Number.isFinite(x.x) && Number.isFinite(x.y) && Number.isFinite(x.rot) && x.ref.length >= 1 && x.ref.length <= 64 && x.pkg.length >= 1 && (x.side === 'top' || x.side === 'bottom') && x.line >= 1)));
}

// ---- the tokenizer: RFC 4180
{
  const tk = (s, d) => ctx.impTokenize(s, d || ',').map(r => ({ line: r.line, cells: r.cells, quoted: r.quoted, unterminated: r.unterminated }));
  report('A: a quote opens a quoted cell only at the START of a cell: a comma inside it stays in the cell, and a quote in the middle of a cell is an ordinary character', same(tk('a,"b,c",d\n').map(r => r.cells), [['a', 'b,c', 'd']]) && same(tk('a,"b,c",d\n')[0].quoted, [false, true, false]) && same(tk('ab"c,d\n')[0].cells, ['ab"c', 'd']));
  report('A: a doubled quote inside a quoted cell is one quote; a quoted cell may be empty and a quoted cell is still a cell', same(tk('"x ""y"" z",""\n')[0].cells, ['x "y" z', '']) && tk('"x ""y"" z",""\n')[0].quoted.every(Boolean));
  const nl = tk('a,"two\nlines",b\nc,d,e\n');
  report('A: a line break inside quotes stays in the cell, and the next record carries the line the FILE has it on (the record after a two-line cell starts on line 3)', nl.length === 2 && nl[0].cells[1] === 'two\nlines' && nl[0].line === 1 && nl[1].line === 3);
  report('A: CRLF, LF and a lone CR all end a record (and CRLF only once); the last line needs no line break; a trailing line break makes no empty record', tk('a,b\r\nc,d\r\n').length === 2 && tk('a,b\nc,d').length === 2 && tk('a,b\rc,d\r').length === 2 && same(tk('a,b\rc,d\r').map(r => r.line), [1, 2]) && tk('a,b\n').length === 1);
  report('A: a quote left open is marked, with the line it opened on', tk('a,"b,c\nd,e\n')[0].unterminated === true && tk('a,"b,c\nd,e\n')[0].line === 1 && tk('a,b\n')[0].unterminated === false);
  const ws = tk('R1   10k\t "a b"  1.5\n', ' ');
  report('A: with white space as the delimiter a run of spaces and tabs is ONE separator (no empty cells), and a quoted cell keeps the spaces inside it', same(ws[0].cells, ['R1', '10k', 'a b', '1.5']));
  report('A: a trailing delimiter is an empty last cell, which is not a column (the length counted without it); an empty quoted cell at the end IS a cell', ctx.impTrimLen(['a', 'b', ''], [false, false, false]) === 2 && ctx.impTrimLen(['a', 'b', ''], [false, false, true]) === 3);
}

// ---- header words, by tool
{
  const hm = cells => same(ctx.impMapHeader(cells).map, cells.expect);
  const H = (cells, expect) => { const m = ctx.impMapHeader(cells).map; return same(m, expect) ? true : JSON.stringify(m); };
  const E = (o) => Object.assign({ ref: -1, val: -1, pkg: -1, x: -1, y: -1, rot: -1, side: -1 }, o);
  const cases = [
    ['KiCad (.pos and CSV): Ref Val Package PosX PosY Rot Side', ['Ref', 'Val', 'Package', 'PosX', 'PosY', 'Rot', 'Side'], E({ ref: 0, val: 1, pkg: 2, x: 3, y: 4, rot: 5, side: 6 })],
    ['Altium: Designator Comment Layer Footprint Center-X(mil) Center-Y(mil) Rotation Description', ['Designator', 'Comment', 'Layer', 'Footprint', 'Center-X(mil)', 'Center-Y(mil)', 'Rotation', 'Description'], E({ ref: 0, val: 1, side: 2, pkg: 3, x: 4, y: 5, rot: 6 })],
    ['Altium with the other X columns beside it: Center-X wins over Ref-X and Pad-X', ['Designator', 'Layer', 'Ref-X(mm)', 'Ref-Y(mm)', 'Center-X(mm)', 'Center-Y(mm)', 'Pad-X(mm)', 'Pad-Y(mm)', 'Rotation'], E({ ref: 0, side: 1, x: 4, y: 5, rot: 8 })],
    ['EasyEDA / JLC: Designator Footprint Mid X Mid Y Ref X Ref Y Pad X Pad Y Layer Rotation Comment', ['Designator', 'Footprint', 'Mid X', 'Mid Y', 'Ref X', 'Ref Y', 'Pad X', 'Pad Y', 'Layer', 'Rotation', 'Comment'], E({ ref: 0, pkg: 1, x: 2, y: 3, side: 8, rot: 9, val: 10 })],
    ['JLC short form: Designator, Mid X, Mid Y, Layer, Rotation', ['Designator', 'Mid X', 'Mid Y', 'Layer', 'Rotation'], E({ ref: 0, x: 1, y: 2, side: 3, rot: 4 })],
    ['generic: RefDes X Y Rotation Side', ['RefDes', 'X', 'Y', 'Rotation', 'Side'], E({ ref: 0, x: 1, y: 2, rot: 3, side: 4 })],
    ['generic: Reference Value Footprint X Y Angle Top/Bottom', ['Reference', 'Value', 'Footprint', 'X', 'Y', 'Angle', 'Top/Bottom'], E({ ref: 0, val: 1, pkg: 2, x: 3, y: 4, rot: 5, side: 6 })],
    ['case, spaces, underscores and hyphens do not matter: DESIGNATOR, mid_x, MID-Y, " Layer "', ['DESIGNATOR', 'mid_x', 'MID-Y', ' Layer '], E({ ref: 0, x: 1, y: 2, side: 3 })],
    ['the unit and the brackets are not part of the word: X (mil), Y [mm], Pos X mm', ['Ref', 'X (mil)', 'Y [mm]'], E({ ref: 0, x: 1, y: 2 })],
    ['whole words only: «Ref X» is a coordinate, «Refresh» and «Value2» are nothing, and «Ref» alone is the reference', ['Refresh', 'Value2', 'Ref', 'Ref X', 'Ref Y'], E({ ref: 2, x: 3, y: 4 })],
    ['when two columns could be the side, «Side» is chosen before «Layer»', ['Ref', 'Layer', 'Side', 'X', 'Y'], E({ ref: 0, side: 2, x: 3, y: 4 })],
    ['when two columns could be the package, «Package» is chosen before «Footprint»; when two could be the value, «Value» before «Comment»', ['Ref', 'Footprint', 'Package', 'Comment', 'Value', 'X', 'Y'], E({ ref: 0, pkg: 2, val: 4, x: 5, y: 6 })],
    ['the first of two columns with the same name is the one used', ['Ref', 'X', 'Y', 'X'], E({ ref: 0, x: 1, y: 2 })],
    ['nothing is guessed from the place of a column: A B C D E names nothing', ['A', 'B', 'C', 'D', 'E'], E({})],
    ['«Name» is not a reference (it could be anything)', ['Name', 'X', 'Y'], E({ x: 1, y: 2 })],
  ];
  for (const [name, cells, expect] of cases) { const g = H(cells, expect); report('A: header words: ' + name, g === true, g === true ? '' : g); }
  const kicadHash = ctx.impMapHeader(ctx.impHeaderCells({ cells: ['#', 'Ref', 'Val', 'Package', 'PosX', 'PosY', 'Rot', 'Side'], quoted: [false, false, false, false, false, false, false, false] })).map;
  const kicadStuck = ctx.impMapHeader(ctx.impHeaderCells({ cells: ['#Ref', 'Val', 'Package', 'PosX', 'PosY', 'Rot', 'Side'], quoted: new Array(7).fill(false) })).map;
  report('A: KiCad\'s header is a comment: the # alone or stuck to the first word is taken off, and the columns are the same', same(kicadHash, E({ ref: 0, val: 1, pkg: 2, x: 3, y: 4, rot: 5, side: 6 })) && same(kicadStuck, E({ ref: 0, val: 1, pkg: 2, x: 3, y: 4, rot: 5, side: 6 })), JSON.stringify([kicadHash, kicadStuck]));
  const hi = c => ctx.impHeaderInfo(c);
  report('A: the unit a header names: (mil) [mm] (in) (thou) (inch) and a trailing « mm»; none when it names none', hi('Center-X(mil)').unit === 'mil' && hi('X [mm]').unit === 'mm' && hi('X (in)').unit === 'inch' && hi('X (thou)').unit === 'mil' && hi('X (inch)').unit === 'inch' && hi('Pos X mm').unit === 'mm' && hi('PosX').unit === '' && hi('Pos X mm').key === 'posx' && hi('Center-X(mil)').key === 'centerx');
}

// ---- reading a number: what it is and what it is not
{
  const N = (c, dec) => ctx.impNumber(c, dec || { mode: 'auto', file: null });
  const ok = (c, v, dec, unit) => { const r = N(c, dec); return r.ok === true && r.v === v && (unit === undefined || r.unit === unit); };
  report('A: ordinary numbers: 12.5, -3, +4, .5, 5., 1e3, -1.5E-2, with white space around', ok('12.5', 12.5) && ok('-3', -3) && ok('+4', 4) && ok('.5', 0.5) && ok('5.', 5) && ok('1e3', 1000) && ok('-1.5E-2', -0.015) && ok('  7  ', 7));
  report('A: Persian and Arabic-Indic digits, the Arabic decimal mark and the typographic minus are read as the numbers they are', ok('۱۲٫۵', 12.5) && ok('٣٫٥', 3.5) && ok('−3', -3) && ok('–2.5', -2.5) && ok('۴۵', 45));
  report('A: a unit written on the number is read and returned: 3mm, 10 mil, 1", 2in, 5inch', ok('3mm', 3, undefined, 'mm') && ok('10 mil', 10, undefined, 'mil') && ok('1"', 1, undefined, 'inch') && ok('2in', 2, undefined, 'inch') && ok('5inch', 5, undefined, 'inch') && ok('45.2mm', 45.2, undefined, 'mm') && ok('12', 12, undefined, ''));
  const why = (c, dec) => { const r = N(c, dec); return r.ok ? 'OK:' + r.v : r.why; };
  const refused = ['', '   ', 'abc', 'NaN', 'Infinity', '-Infinity', '1e999', '0x10', '1..2', '--1', '1 2', '12abc', '+-3', 'mm', '1e', '.', ',', '٫'];
  report('A: everything that is not a number is REFUSED (never a 0): ' + refused.map(s => JSON.stringify(s)).join(' '), refused.every(c => !N(c).ok), refused.filter(c => N(c).ok).join('|'));
  report('A: an empty cell says «empty», a word says «nan»', why('') === 'empty' && why('   ') === 'empty' && why('abc') === 'nan' && why('1e999') === 'nan');
  report('A: 1,5 with nothing else to go by is a decimal comma (1.5); 1,234 is AMBIGUOUS (one thousand two hundred and thirty-four, or 1.234) and is refused as such; 1.234,5 and 1,2,3 are «mixed»', ok('1,5', 1.5) && why('1,234') === 'ambiguous' && why('1.234,5') === 'mixed' && why('1,234.5') === 'mixed' && why('1,2,3') === 'mixed' && ok('12,50', 12.5));
  report('A: when the FILE\'s numbers say dot (or the operator does) a comma number is refused, not read as a decimal; when they say comma (or the operator does) a dot number is refused, and 1,234 is 1.234', why('1,5', { mode: 'auto', file: 'dot' }) === 'comma_in_dot' && why('1,5', { mode: 'dot', file: null }) === 'comma_in_dot' && why('1.5', { mode: 'comma', file: null }) === 'dot_in_comma'
    && ok('1,234', 1.234, { mode: 'comma', file: null }) && ok('1,234', 1.234, { mode: 'auto', file: 'comma' }) && ok('1.5', 1.5, { mode: 'dot', file: null }) && ok('1,5', 1.5, { mode: 'comma', file: null }) && ok('۱٫۵', 1.5, { mode: 'comma', file: null }));
  const inf = c => ctx.impInferDecimal(c);
  report('A: the file\'s own decimal mark: dots in the X and Y cells and no decimal comma -> dot; a comma that cannot be a thousands mark and no dot -> comma; both, or neither, or only 1,234 -> none (each cell is judged alone)', inf(['1.5', '2.25']) === 'dot' && inf(['1,5', '2,25']) === 'comma' && inf(['1.5', '2,25']) === null && inf(['3', '4']) === null && inf(['1,234', '2,345']) === null && inf(['1,234', '2,5']) === 'comma' && inf([]) === null);
}

// ---- the angle, the number shown to the operator, and what an open quote swallows
{
  const A = c => ctx.impNumber(c, { mode: 'auto', file: null }, true);
  const okA = (c, v) => { const r = A(c); return r.ok === true && r.v === v && r.unit === ''; };
  report('A: an angle may carry its degree sign or word and is read as the number it is: 90°, 90 °, -45º, 270deg, 90 degrees, 12.5 Deg, 3˚ (an angle has no length unit)',
    okA('90\u00B0', 90) && okA('90 \u00B0', 90) && okA('-45\u00BA', -45) && okA('270deg', 270) && okA('90 degrees', 90) && okA('12.5 Deg', 12.5) && okA('3\u02DA', 3) && okA('45', 45));
  const badA = ['90mm', '\u00B0', 'deg', '90\u00B0\u00B0', '9 0\u00B0', 'abc\u00B0', '90 rad', '', '   '];
  report('A: ... and nothing else is accepted as an angle: a length unit (90mm), the sign alone, a word, two signs, a space inside the number are REFUSED (never 0): ' + badA.map(x => JSON.stringify(x)).join(' '), badA.every(c => !A(c).ok), badA.filter(c => A(c).ok).join('|'));
  report('A: a length is not an angle and an angle is not a length: «90°» in X is refused (no unit named ° exists for a length), and «3mm» as an angle is refused', !ctx.impNumber('90\u00B0', { mode: 'auto', file: null }).ok && !A('3mm').ok);
  const rr = P('Ref,PosX,PosY,Rot\nR1,1,2,90\u00B0\nR2,1,2,-45 deg\nR3,1,2,90mm\nR4,1,2,\u00B0\n');
  noteRes('rotation suffix', rr);
  report('A: in a file, a rotation cell «90°» and «-45 deg» are read as 90 and -45; «90mm» and the sign alone are refused as a rotation that is not a number (the part is not imported, nothing is made 0)',
    same(rr.rows.map(x => [x.ref, x.rot]), [['R1', 90], ['R2', -45]]) && same(rr.errors.map(e => [e.line, e.problems[0].field, e.problems[0].why]), [[4, 'rot', 'nan'], [5, 'rot', 'nan']]), JSON.stringify(rr.errors.map(e => e.problems)));
  const F = G('impFaNum');
  report('A: a number as the preview writes it: Persian digits, a Persian decimal mark, at most three decimals; a value that is not a finite number is «نامعلوم», never NaN, undefined or null',
    F(0) === '۰' && F(1.5) === '۱٫۵' && F(1234.5678) === '۱۲۳۴٫۵۶۸' && F(10) === '۱۰' && [NaN, Infinity, -Infinity, undefined, null, '5', {}].every(v => F(v) === 'نامعلوم'), JSON.stringify([F(0), F(1.5), F(1234.5678)]));
  report('A: a negative number is written with the real minus (U+2212) after a left-to-right mark, so the sign stays on its digits in a right-to-left line (a plain hyphen is drawn at the far end: «۳۷٫۶-»); a value that rounds to zero gets no minus; and a sign is never a hyphen',
    F(-31.75) === '\u200E\u2212۳۱٫۷۵' && F(-0.0004) === '۰' && F(-0) === '۰' && !F(-3).includes('-') && F(-0.0006) === '\u200E\u2212۰٫۰۰۱' && F(-1000) === '\u200E\u2212۱۰۰۰', JSON.stringify([F(-31.75), F(-0.0004), F(-0.0006)]));
  const sw = P('Ref,X,Y\nR1,1,2\nR2,"3,4\nR3,5,6\n\nR4,7,8\n');
  noteRes('swallow', sw);
  report('A: a quote left open says how many lines went into it: the line it opened on and every non-empty line after it to the end of the file (here this one and 2 more); none of them is read as a part and the good row before it is kept',
    sw.errors.length === 1 && sw.errors[0].line === 3 && sw.errors[0].codes[0] === 'quote_open' && sw.errors[0].text.includes('این خط و ۲ خط بعدی تا انتهای فایل') && same(sw.rows.map(x => x.ref), ['R1']), sw.errors[0] && sw.errors[0].text);
  const sw1 = P('Ref,X,Y\nR1,1,2\n"R2,3,4');
  noteRes('swallow last', sw1);
  report('A: ... and when the open quote is on the LAST line nothing was swallowed, so the sentence does not claim it (no «خط بعدی») but still says the quote was left open',
    sw1.errors.length === 1 && sw1.errors[0].codes[0] === 'quote_open' && !sw1.errors[0].text.includes('خط بعدی') && sw1.errors[0].text.includes('کوتیشن'), sw1.errors[0] && sw1.errors[0].text);
}

// ---- sides, exactly
{
  const S = c => ctx.impSide(c);
  const bottoms = ['Bottom', 'bottom', 'BOTTOM', 'Bot', 'B', 'b', 'B.Cu', 'b.cu', 'Back', 'back', 'BottomLayer', 'Bottom Layer', 'bottom_layer', ' Bottom '];
  const tops = ['Top', 'top', 'T', 't', 'F.Cu', 'f.cu', 'Front', 'TopLayer', 'Top Layer', ' top '];
  const notSides = ['Bottom Silk', 'Rebot', 'bot2', 'Both', 'Subbottom', 'Tops', 'Top Overlay', 'Bottom Overlay', 'BotMask', 'Bottomside', 'abbott', 'Rob', 'In1.Cu', '', 'x', 'Top,Bottom', 'Bot/Top'];
  report('A: the bottom side is exactly Bottom / Bot / B / B.Cu / Back / BottomLayer (any case, spaces and underscores ignored): ' + bottoms.join(' | '), bottoms.every(s => S(s) === 'bottom'), bottoms.filter(s => S(s) !== 'bottom').join('|'));
  report('A: the top side is exactly Top / T / F.Cu / Front / TopLayer: ' + tops.join(' | '), tops.every(s => S(s) === 'top'), tops.filter(s => S(s) !== 'top').join('|'));
  report('A: and NOTHING else is a side (not «contains bot», not a part of a word): ' + notSides.map(s => JSON.stringify(s)).join(' '), notSides.every(s => S(s) === null), notSides.filter(s => S(s) !== null).join('|'));
  const r = P('Ref,PosX,PosY,Side\nR1,1,2,Bottom Silk\nR2,1,2,Rebot\nR3,1,2,\nR4,1,2,B\nR5,1,2,Top\n');
  noteRes('sides', r);
  report('A: a row whose side is not a side is refused with the word named (never top, never bottom); an empty side cell is refused too; B and Top are read', same(r.errors.map(e => e.line), [2, 3, 4]) && r.errors.every(e => e.codes[0] === 'side_unknown') && r.errors[0].text.includes('«Bottom Silk»') && same(r.rows.map(x => [x.ref, x.side]), [['R4', 'bottom'], ['R5', 'top']]));
}

// ---- units
{
  const u = (text, o) => { const r = P(text, o); noteRes('unit', r); return r; };
  const k = u(fixture('kicad.csv'), { unit: 'mil' });
  report('A: the operator\'s unit is used whatever the file says: kicad.csv read as mil gives 45.2 mil = 1.1481 mm (rounded to 0.1 µm), the source is «operator»', k.unit === 'mil' && k.unitSource === 'operator' && k.rows[0].x === 1.1481 && Math.abs(k.rows[0].y + 0.80645) <= 0.00005 + 1e-9 && k.rows[0].y === -0.8065 && k.warnings.every(w => w.code !== 'unit_default'));
  const a = u(fixture('altium.csv'), { unit: 'mm' });
  report('A: a unit that disagrees with the file\'s own (Altium says mil, the operator chose mm) is used, the numbers are NOT converted, and a note says the file named another unit', a.unit === 'mm' && a.unitSource === 'operator' && a.rows[0].x === 1800 && a.unitNote.includes('میل') && a.warnings.some(w => w.code === 'unit_note'));
  const inch = u('Ref,X (in),Y (in)\nR1,1,2\nR2,0.5,0.25\n');
  report('A: inches from the header: 1 in = 25.4 mm, 0.5 in = 12.7 mm', inch.unit === 'inch' && inch.unitSource === 'header' && same(rowsOf(inch).map(x => [x[1], x[2]]), [[25.4, 50.8], [12.7, 6.35]]));
  const thou = u('Ref,X (thou),Y (thou)\nR1,1000,2000\n');
  report('A: «thou» is mil', thou.unit === 'mil' && thou.rows[0].x === 25.4);
  const cmt = u('## Unit = inch, Angle = deg.\nRef,PosX,PosY\nR1,1,2\n');
  report('A: the unit from the file\'s own comment («## Unit = inch») when the header names none; the source says so', cmt.unit === 'inch' && cmt.unitSource === 'comment' && cmt.rows[0].x === 25.4);
  const cmt2 = u('Units used: mil\nRef,PosX,PosY\nR1,1000,2000\n');
  report('A: «Units used: mil» on a line of its own is read too', cmt2.unit === 'mil' && cmt2.unitSource === 'comment');
  const conf = u('## Unit = mm\nRef,PosX(mil),PosY(mil)\nR1,1,2\n');
  report('A: a header that says mil and a comment that says mm is a CONFLICT: nothing is read until the operator picks, and the answer names both units', conf.ok === false && conf.fatalCode === 'unit_conflict' && conf.fatal.includes('میل') && conf.fatal.includes('میلی‌متر') && conf.rows.length === 0);
  const conf2 = u('## Unit = mm\nRef,PosX(mil),PosY(mil)\nR1,1,2\n', { unit: 'mil' });
  report('A: ... and once the operator picks, the file is read in that unit', conf2.ok === true && conf2.unit === 'mil' && conf2.rows[0].x === 0.0254);
  const dflt = u('Ref,PosX,PosY\nR1,1,2\n');
  report('A: with no unit anywhere the unit is mm AND the answer says it assumed so (a warning, source «default»)', dflt.unit === 'mm' && dflt.unitSource === 'default' && dflt.warnings.some(w => w.code === 'unit_default') && dflt.rows[0].x === 1);
  const cell = u('Ref,X (mil),Y (mil)\nR1,1000,2mm\n');
  report('A: a unit written on a cell is that cell\'s own (2mm in a mil file is 2 mm, not 0.0508)', cell.rows[0].x === 25.4 && cell.rows[0].y === 2);
  const cu = u('Ref,X,Y\nR1,10mil,2\nR2,3,4mm\nR3,1,2\nR4,1in,3mil\n');
  const cuw = cu.warnings.find(w => w.code === 'cell_unit');
  report('A: a cell that names a unit of its own other than the unit taken for the file is read in its OWN unit and the answer SAYS so, with the lines (a warning); a cell whose own unit is the file\'s is not mentioned (R1 and R4 here, not R2 or R3)',
    !!cuw && same(cuw.lines, [2, 5]) && cuw.text.includes('خط ۲، ۵') && cu.rows[0].x === 0.254 && cu.rows[1].y === 4 && cu.rows[3].x === 25.4 && cu.rows[3].y === 0.0762, cuw ? cuw.text : 'no warning');
  const cu2 = u('Ref,X,Y\nR1,10mil,2\n', { unit: 'mil' });
  const cu3 = u('Ref,X (mm),Y (mm)\nR1,1mm,2mm\n');
  report('A: ... no such warning when every cell\'s own unit is the unit taken for the file (the operator chose mil and the cell says mil; a mm header and mm cells)', !cu2.warnings.some(w => w.code === 'cell_unit') && !cu3.warnings.some(w => w.code === 'cell_unit'));
  const cu4 = u('Ref,X,Y\n' + Array.from({ length: 10 }, (_, i) => `R${i + 1},1mil,2`).join('\n') + '\n');
  const cw4 = cu4.warnings.find(w => w.code === 'cell_unit');
  report('A: ... the warning lists the first 8 lines and says there are more (…), and counts all 10', !!cw4 && cw4.lines.length === 10 && cw4.text.includes('۱۰ سطر') && cw4.text.includes('…') && !cw4.text.includes('خط ۲، ۳، ۴، ۵، ۶، ۷، ۸، ۹، ۱۰'), cw4 && cw4.text);
  const xy = u('Ref,X (mm),Y (mil)\nR1,1,2\n');
  report('A: a header that gives X in mm and Y in mil is a CONFLICT too (an X and a Y in different units is not a board): nothing is read until the operator picks, and the answer names both units', xy.ok === false && xy.fatalCode === 'unit_conflict' && xy.rows.length === 0 && xy.fatal.includes('میل') && xy.fatal.includes('میلی‌متر'));
  const xy2 = u('Ref,X (mm),Y (mil)\nR1,1,2\n', { unit: 'mm' });
  report('A: ... and once the operator picks mm both are read as mm (Y = 2, not converted) with a note that the file named another unit as well', xy2.ok === true && xy2.unit === 'mm' && xy2.rows[0].x === 1 && xy2.rows[0].y === 2 && xy2.warnings.some(w => w.code === 'unit_note'));
  const exact = P('Ref,X,Y\nR1,10.5,-3.25\n');
  report('A: millimetres are not rounded or touched (10.5 stays 10.5 exactly)', exact.rows[0].x === 10.5 && exact.rows[0].y === -3.25);
}

// ---- delimiter and decimal, chosen by the operator
{
  const sc = fixture('semicolon-comma-decimal.csv');
  const onComma = P(sc, { delimiter: ',' });
  report('A: a delimiter the operator forces is used, and the file is not made to fit: the semicolon file read with commas finds no usable table (nothing imported)', onComma.ok === false && onComma.rows.length === 0 && onComma.delimiterAuto === false && onComma.delimiter === ',');
  const kc = fixture('kicad.csv');
  report('A: a comma file read with a semicolon, a tab or white space finds no header (no_header), not a table of one column', [';', '\t', ' '].every(d => { const r = P(kc, { delimiter: d }); return r.ok === false && r.rows.length === 0 && r.fatalCode === 'no_header'; }));
  const dotted = P(sc, { decimal: 'dot' });
  noteRes('decimal dot', dotted);
  report('A: the semicolon file with the decimal mark forced to DOT refuses every number that has a comma (it is not read as thousands): no row, each error names «ممیز اعشار»', dotted.ok === false && dotted.rows.length === 0 && dotted.errors.length === 3 && dotted.errors.every(e => e.codes[0] === 'num_bad' && e.problems[0].why === 'comma_in_dot'));
  const commad = P(sc, { decimal: 'comma' });
  report('A: ... and forced to COMMA it reads what auto read (45,2 = 45.2), source «operator»', commad.ok && commad.decimalSource === 'operator' && same(rowsOf(commad), rowsOf(P(sc))));
  const amb = P('Ref;PosX;PosY\nR1;1,234;2,345\n');
  noteRes('ambiguous', amb);
  report('A: a file whose only decimals are 1,234 and 2,345 is AMBIGUOUS: the row is refused and the message says to choose the decimal mark; choosing comma reads 1.234 and 2.345', amb.ok === false && amb.errors[0].problems[0].why === 'ambiguous' && amb.errors[0].text.includes('ممیز اعشار')
    && same(rowsOf(P('Ref;PosX;PosY\nR1;1,234;2,345\n', { decimal: 'comma' })).map(x => [x[1], x[2]]), [[1.234, 2.345]]));
  const quotedDec = P('Ref,PosX,PosY\nR1,"3,5",4\n');
  report('A: a quoted decimal comma in a comma file ("3,5") is 3.5, because the file\'s own numbers say comma', quotedDec.ok && quotedDec.rows[0].x === 3.5 && quotedDec.decimal === 'comma');
  const tsvc = P('Ref\tPosX\tPosY\nR1\t3,5\t4,25\n');
  report('A: a tab file with decimal commas is read as such', tsvc.ok && tsvc.rows[0].x === 3.5 && tsvc.rows[0].y === 4.25);
}

// ---- the operator's columns
{
  const odd = 'A,B,C,D,E\nR1,x,1,2,3\nR2,y,4,5,6\n';
  const r0 = P(odd);
  noteRes('odd', r0);
  report('A: columns no header names are NOT guessed by position: the answer is «map_missing» for the reference, X and Y, in Persian, with the columns listed so that the operator can choose', r0.ok === false && r0.fatalCode === 'map_missing' && r0.fatal.includes('نام قطعه (Ref)') && r0.fatal.includes('X') && r0.fatal.includes('Y') && r0.headerGuess === true && r0.columns.length === 5 && r0.rows.length === 0);
  const r1 = P(odd, { mapping: { ref: 0, x: 2, y: 3 } });
  noteRes('odd mapped', r1);
  report('A: with the operator\'s mapping the rows are read from those columns, the first line stays the header, the missing optional columns say so (no angle: 0, no side: top, no package: SMD)',
    r1.ok && same(rowsOf(r1), [['R1', 1, 2, 0, 'top', false], ['R2', 4, 5, 0, 'top', false]]) && r1.rows[0].line === 2 && r1.rows[0].pkg === 'SMD' && ['header_guess', 'no_rot', 'no_side', 'no_pkg'].every(c => r1.warnings.some(w => w.code === c)) && r1.warnings.find(w => w.code === 'header_guess').text.includes('خط ۱'));
  report('A: the mapping overrides a header that was recognised (the operator says X is column 4)', same(P(fixture('kicad.csv'), { mapping: { x: 4, y: 3 } }).rows[0].x, -31.75) && P(fixture('kicad.csv'), { mapping: { x: 4, y: 3 } }).rows[0].y === 45.2);
  const dup = P(odd, { mapping: { ref: 0, x: 0, y: 1 } });
  report('A: one column for two things is refused (map_dup), naming the column and both things', dup.ok === false && dup.fatalCode === 'map_dup' && dup.fatal.includes('ستون ۱'));
  const oor = P(odd, { mapping: { ref: 0, x: 9, y: 3 } });
  report('A: a column number that is not in the file is no column: X stays missing', oor.ok === false && oor.fatalCode === 'map_missing');
  const nomap = P(fixture('kicad.csv'), { mapping: { side: -1, rot: -1 } });
  report('A: the operator can switch an optional column off (-1): every part is then top with angle 0, with a warning for each', nomap.ok && nomap.rows.every(x => x.side === 'top' && x.rot === 0) && nomap.warnings.some(w => w.code === 'no_side') && nomap.warnings.some(w => w.code === 'no_rot'));
  const bad = P(fixture('kicad.csv'), { mapping: { ref: -1 } });
  report('A: switching a required column off (-1) is the same as having none', bad.ok === false && bad.fatalCode === 'map_missing');
  report('A: only the first of the first 80 non-blank records can be the header, the lines before it are counted and not read (Altium\'s three preface lines)', P(fixture('altium.csv')).counts.ignoredBefore === 3 && P(fixture('altium.csv')).headerLine === 4);
}

// ---- limits, defaults, blanks and the things that must never throw
{
  const L = G('IMP_LIMITS');
  report('A: the limits are the run plan\'s own: 64 characters for a name and a package, ±10000 mm, ±360 degrees', L.ref === 64 && L.pkg === 64 && L.coord === 10000 && L.rot === 360);
  const longRef = 'R'.repeat(65), okRef = 'R'.repeat(64);
  const r = P(`Ref,Package,PosX,PosY,Rot\n${okRef},0603,1,2,0\n${longRef},0603,1,2,0\nR3,${'P'.repeat(65)},1,2,0\nR4,0603,10000,-10000,360\nR5,0603,10000.001,2,0\nR6,0603,1,2,360.5\nR7,0603,1,2,-360\n,0603,1,2,0\n`);
  noteRes('limits', r);
  report('A: a name of 64 characters is kept and 65 is refused; a package of 65 is refused; 10000 mm and 360° are kept (and -10000, -360), 10000.001 mm and 360.5° are refused; an empty name is refused (no name is made up)',
    same(r.rows.map(x => x.ref), [okRef, 'R4', 'R7']) && same(r.errors.map(e => e.codes[0]), ['ref_long', 'pkg_long', 'coord_range', 'rot_range', 'ref_empty']) && r.errors.map(e => e.line).join() === '3,4,6,7,9');
  const nr = P('Ref,PosX,PosY,Rot\nR1,-10001,2,0\nR2,10000.5,2,0\nR3,1,2,-361\nR4,1,2,360.25\n');
  noteRes('range numbers', nr);
  report('A: the numbers in the out-of-range sentences are written like every other number of the preview (Persian digits and decimal mark, a negative one with the real minus after a left-to-right mark, never a hyphen): -10001 mm, 10000.5 mm, -361°, 360.25°',
    nr.errors.length === 4 && nr.errors[0].text.includes('(\u200E\u2212۱۰۰۰۱ میلی‌متر)') && nr.errors[1].text.includes('(۱۰۰۰۰٫۵ میلی‌متر)') && nr.errors[2].text.includes('زاویه \u200E\u2212۳۶۱ از') && nr.errors[3].text.includes('زاویه ۳۶۰٫۲۵ از') && !nr.errors.some(e => /-\d/.test(e.text)), nr.errors.map(e => e.text).join(' | '));
  const pk = P(`Ref,Package,PosX,PosY\nR1,${'P'.repeat(64)},1,2\nR2,${'P'.repeat(65)},1,2\n`);
  report('A: a package of exactly 64 characters is kept, 65 is refused (pkg_long), by itself and not only inside a row that has other faults', same(pk.rows.map(x => x.ref), ['R1']) && pk.errors.length === 1 && pk.errors[0].codes.join() === 'pkg_long' && pk.errors[0].line === 3);
  const sp = P('Ref,Val,Package,PosX,PosY\n R1 , 10k ,  0603 ,1,2\nR2,,,3,4\n');
  report('A: names, values and packages are trimmed; an empty package becomes «SMD» and is counted and said (a package is not made up silently)', sp.rows[0].ref === 'R1' && sp.rows[0].val === '10k' && sp.rows[0].pkg === '0603' && sp.rows[1].pkg === 'SMD' && sp.rows[1].val === '' && sp.counts.pkgDefaulted === 1 && sp.warnings.some(w => w.code === 'pkg_defaulted'));
  const fid = P('Ref,Package,PosX,PosY,Rot\nFID1,Fid,5,5,n/a\nFID2,Fid,50,5,999\nR1,0603,1,2,n/a\n');
  noteRes('fid rot', fid);
  report('A: a fiducial\'s angle is not read (it has none): an unreadable or out-of-range angle never makes the mark go missing; a real part with the same angle IS refused', fid.rows.map(x => x.ref).join() === 'FID1,FID2' && fid.rows.every(x => x.rot === 0 && x.fiducial) && fid.errors.length === 1 && fid.errors[0].ref === 'R1');
  const bomText = '"Ref","Package","PosX","PosY","Rot"\n"R1","0603",1,2,90\nR2,0603,3,4,0\n';   // quoted: a mark in front of the first quote would keep that cell from being read as quoted
  const withBom = P('\uFEFF' + bomText), noBom = P(bomText);
  report('A: a byte-order mark at the start of the file (Excel «CSV UTF-8», many Windows tools) is not part of the first header: the file reads exactly as the same file without it, the header is found and not guessed',
    withBom.ok && !withBom.headerGuess && withBom.map.ref === 0 && same(rowsOf(withBom), rowsOf(noBom)) && withBom.fatal === '' && same(withBom.errors, noBom.errors), JSON.stringify([withBom.fatal, withBom.headerGuess, withBom.map]));
  const blank = P('\n\nRef,PosX,PosY\n\nR1,1,2\n   \n,,\nR2,3,4\n');
  report('A: blank lines before the header, between rows and after are skipped and every row still has the line the file has it on (R1 on 5, R2 on 8)', blank.headerLine === 3 && same(blank.rows.map(x => [x.ref, x.line]), [['R1', 5], ['R2', 8]]) && blank.errors.length === 0);
  const com = P('Ref,PosX,PosY\n# a note\nR1,1,2\n"#odd",3,4\n');
  report('A: a line whose first cell starts with # (not quoted) is a comment: skipped and COUNTED (the preview shows the count); a quoted #odd is a part', com.counts.comments === 1 && same(com.rows.map(x => x.ref), ['R1', '#odd']));
  const bom = P('﻿Ref,PosX,PosY\nR1,1,2\n');
  report('A: a byte-order mark at the start is not part of the first name', bom.ok && bom.map.ref === 0 && bom.rows[0].ref === 'R1');
  const nothrow = [null, undefined, '', '   \n  \n', 123, {}, [], 'a', 'a,b', 'a,b,c', '\0\0\0', '"', '","', 'Ref,PosX,PosY', 'Ref,PosX,PosY\n', '\ufffd\ufffd,\ufffd,\ufffd\n\ufffd,\ufffd,\ufffd', 'Ref;X;Y\n"a;1;2'];
  let threw = '';
  const out = nothrow.map((t, i) => { try { return P(t); } catch (e) { threw += i + ':' + e + ' '; return null; } });
  report('A: it never throws, whatever it is given (nothing, a number, an object, binary, a lone quote, a header with no rows)', threw === '', threw);
  report('A: and what it answers for nothing useful is a refusal in Persian with a code, never ok: nothing, undefined, an empty or blank text are «empty»; a header and no row is «no_rows»; the rest is one of no_header, map_missing, no_rows',
    out.every(r => r && r.ok === false && PERSIAN.test(r.fatal) && r.rows.length === 0 && ['empty', 'no_header', 'map_missing', 'no_rows'].includes(r.fatalCode)) && [0, 1, 2, 3, 6].every(i => out[i].fatalCode === 'empty') && out[13].fatalCode === 'no_rows' && out[14].fatalCode === 'no_rows');
  out.forEach((r, i) => r && note('nothing useful ' + i, r.fatal));
  const hdr = P('Ref,PosX,PosY\n');
  report('A: a header and no rows is «no_rows» with its own sentence', hdr.ok === false && hdr.fatalCode === 'no_rows' && hdr.fatal.includes('هیچ ردیف داده‌ای نیست'));
  const allBad = P('Ref,PosX,PosY\nR1,a,b\nR2,c,d\n');
  report('A: when every row is refused the answer is not ok and says so (the list is below it), never an import of nothing as if it worked', allBad.ok === false && allBad.fatalCode === 'no_rows' && allBad.errors.length === 2 && allBad.fatal.includes('همهٔ ردیف‌ها خطا داشتند'));
  const opts = { mapping: { ref: 0 }, unit: 'mil', delimiter: ',', decimal: 'auto' };
  const optsCopy = JSON.stringify(opts);
  const text = fixture('kicad.csv');
  const a1 = JSON.stringify(P(text, opts)), a2 = JSON.stringify(P(text, opts));
  report('A: it is pure: the same text and options give the same answer twice, and the options it was given are not changed', a1 === a2 && JSON.stringify(opts) === optsCopy);
  const big = 'Ref,Package,PosX,PosY,Rot,Side\n' + Array.from({ length: 6000 }, (_, i) => `R${i + 1},0603,${(i % 100) + 0.5},${Math.floor(i / 100) + 0.25},${(i * 15) % 360},${i % 7 === 0 ? 'B' : 'T'}`).join('\r\n');
  const bg = P(big);
  report('A: a file of 6000 rows is read in full with the right line numbers (the run plan\'s 5000 limit is the plan\'s to enforce, not hidden here)', bg.ok && bg.rows.length === 6000 && bg.rows[5999].line === 6001 && bg.counts.bottom === Math.ceil(6000 / 7));
  const ties = P('Ref,Val,PosX,PosY\r\nR1,"a;b;c",1,2\r\n');
  report('A: a comma file whose values hold semicolons is still read with commas (the delimiter is the one under which the header and the rows fit)', ties.delimiter === ',' && ties.rows[0].val === 'a;b;c');
}

// ---- fiducials: the page's own two tests
{
  const m = /function isFiducialLike\(c\) \{[^\n]*\}/.exec(code);
  report('A: the page\'s isFiducialLike is found in its text (the parser\'s copy is held to it below)', !!m);
  const pageFn = vm.runInContext('(' + m[0].replace('function isFiducialLike', 'function') + ')', vm.createContext({}));
  const refs = ['FID1', 'fid2', 'Fiducial_3', 'FIDUCIAL', 'Mark1', 'MARK', 'marker', 'R1', 'C_fid', 'XFID', 'F1', 'Fi', '', 'fi d', 'M1', 'Mar'];
  const pkgs = ['', 'Fiducial_1mm', 'fid', 'FID_Round', '0603', 'My Fiducial', 'xfid', 'nofiducialhere', 'SMD', 'Mark'];
  const bad = [];
  for (const ref of refs) for (const pkg of pkgs) if (pageFn({ ref, pkg }) !== G('impIsFiducial')(ref, pkg)) bad.push(`${ref}|${pkg}`);
  report(`A: impIsFiducial agrees with the page's isFiducialLike on all ${refs.length * pkgs.length} pairs of name and package (a fiducial is copper, not a part, by one rule)`, bad.length === 0, bad.slice(0, 5).join(', '));
  const f = P(fixture('kicad.csv'));
  report('A: a fiducial row is read like any other (its position is kept) and marked as one, for the page to take off the placement list', f.rows.filter(x => x.fiducial).map(x => x.ref).join() === 'FID1,FID2' && f.counts.fiducials === 2);
}

// ---- Persian
{
  const bad = shown.filter(([, t]) => BAD_WORDS.test(t) || !PERSIAN.test(t));
  report(`A: every sentence the parser produced in this test (${shown.length} of them: refusals, warnings, notes) is Persian and says nothing undefined, NaN, null or [object]`, shown.length > 30 && bad.length === 0, bad.slice(0, 3).map(([k, t]) => k + ': ' + t.slice(0, 60)).join(' | '));
}

// ============================== B. the block and the page's markup, read as text ==============================
{
  const imp = strip(impBlock);
  const pageCode = strip(pageBlock);
  report('B: the card exists once with its body, the file picker (accepts .csv .pos .txt .tsv), the drop target and the label that opens the picker are still there',
    once(html, 'id="impCard"') && once(html, 'id="impBody"') && once(html, 'id="impStyles"') && /<input type="file" id="csvFileInput" accept="[^"]*\.csv[^"]*\.pos[^"]*\.tsv[^"]*" style="display:none" onchange="handleFileUpload\(event\)">/.test(html)
    && html.includes('ondrop="handleDropFile(event)"') && html.includes('ondragover="event.preventDefault()"') && html.includes('<label for="csvFileInput"'));
  report('B: the preview card comes after the job bar and before the steps card, hidden until a file is read, and is labelled «هنوز چیزی وارد نشده»', html.indexOf('id="jobBar"') < html.indexOf('id="impCard"') && html.indexOf('id="impCard"') < html.indexOf('مراحل رفتن روی برد و قطعه') && /id="impCard" style="display:none/.test(html) && html.includes('هنوز چیزی وارد نشده'));
  report('B: the card has no button of its own in the static page (its buttons are drawn by the block, and each calls an imp... function)', (html.slice(html.indexOf('id="impCard"'), html.indexOf('id="impBody"') + 20).match(/<button/g) || []).length === 0);
  report('B: the old naive reader is gone: no parseCSV, no split(\',\') of a line, no «includes(\'bot\')» for the side', !/\bparseCSV\b/.test(code) && !/split\(','\)/.test(code.slice(i0 - 4000, i1 + 4000)) && !/includes\('bot'\)/.test(code));
  // (d) by reading: no route, no request, no motion in the block
  report('B: (d) the block names NO route and calls no request function: no /api/, no fetch, no serverFetch, no api(), no pageMotion, no XMLHttpRequest, no sendBeacon, no WebSocket, no timer of its own, no eval',
    !/\/api\//.test(imp) && !/(^|[^A-Za-z_])(fetch|serverFetch|api|pageMotion|jobCall|XMLHttpRequest|sendBeacon|WebSocket|EventSource|setTimeout|setInterval|eval)\s*\(/.test(imp) && !/new Function|document\.write|insertAdjacentHTML|outerHTML/.test(imp));
  const declared = new Set([...(code.slice(0, i0) + code.slice(i1)).matchAll(/^(?:async\s+)?(?:function\s+([A-Za-z_$][\w$]*)|(?:const|let|var)\s+([A-Za-z_$][\w$]*))/gm)].map(x => x[1] || x[2]));
  const used = uniq([...pageCode.matchAll(/[A-Za-z_$][\w$]*/g)].map(x => x[0]).filter(n => declared.has(n))).sort();
  const want = ['JOB', 'components', 'esc', 'faNum', 'fidDefined', 'fidResult', 'fiducials', 'isFiducialLike', 'jobDirtyNow', 'jobFlushSoon', 'jobIdle', 'jobName', 'jobPageHasWork', 'jobRenderState', 'jobRunLiveNow', 'logAction', 'reachLimits', 'refreshPlacement', 'selectedCopy', 'selectedIdx', 'tpvFa'].sort();
  report('B: (b)(d) the page part of the block uses only these names of the rest of the page: ' + used.join(', ') + ' (not boardOrigin, not panel, not a feeder or a calibration, not machineState, not any request or motion function)', same(used, want), same(used, want) ? '' : 'added: ' + used.filter(n => !want.includes(n)).join(',') + ' removed: ' + want.filter(n => !used.includes(n)).join(','));
  report('B: it writes to the page only the placement list, the selection, the job\'s name and its slot, and (the box ticked) the marks and the last mark reading: the names of the rest of the page that impReplace assigns to are exactly those',
    (() => {
      const f = strip((pageBlock.match(/function impReplace\(r\) \{[\s\S]*?\n\}\n/) || [''])[0]);
      const ass = uniq([...f.matchAll(/(?<![\w$.])(const |let )?([A-Za-z_$][\w$]*(?:\.[A-Za-z_$][\w$]*)*)\s*=(?![=>])/g)].filter(m => !m[1]).map(m => m[2])).filter(n => declared.has(n.split('.')[0])).sort();
      return f !== '' && same(ass, ['JOB.slot', 'components', 'fidResult', 'fiducials.marks', 'jobName', 'selectedCopy', 'selectedIdx'].sort()) ? true : ass.join(',');
    })() === true);
  report('B: «import» holds the job\'s own lock while it replaces the list (JOB.op), refuses to start while another job action holds it, and the replacement itself is synchronous (no await inside impReplace)',
    /if \(JOB\.op\) \{ impSay\(IMP_JOB_BUSY_FA\); return false; \}/.test(pageBlock) && /JOB\.op = true;\s*\n\s*try \{ impReplace\(r\); \} finally \{ JOB\.op = false; jobRenderState\(JOB\.seen\); \}/.test(pageBlock) && !/await/.test((pageBlock.match(/function impReplace\(r\) \{[\s\S]*?\n\}\n/) || [''])[0]));
  report('B: it writes no job file itself: the version the page holds is handed to the job\'s own autosave (jobFlushSoon, then jobIdle) and the new list is left to it (the ordinary dirty mark); no saveJob, no jobAutosave, no jobCall',
    /jobFlushSoon\(\)/.test(pageCode) && /await jobIdle\(\)/.test(pageCode) && !/\b(saveJob|jobAutosave|jobCall|jobHoldReplace|jobApply|jobSaveAs|loadJob)\b/.test(pageCode));
  report('B: the sentence is in the page once, word for word: جایگزین چیدمان فعلی می‌شود؛ نسخهٔ قبلی در تاریخچه می‌ماند', once(code, "const IMP_HISTORY_OK_FA = 'جایگزین چیدمان فعلی می‌شود؛ نسخهٔ قبلی در تاریخچه می‌ماند';"));
report('B: ... and a page with nothing in it gets its own sentence instead (once, word for word), so that «the previous version stays» is never said of a version that does not exist', once(code, "const IMP_HISTORY_EMPTY_FA = 'چیدمان فعلی خالی است؛ چیزی جایگزین نمی‌شود و نسخهٔ قبلی‌ای هم نیست.';") && /!jobPageHasWork\(\) \? `<div class="note imp-hist" id="impHist">\$\{esc\(IMP_HISTORY_EMPTY_FA\)\}/.test(code));
  report('B: the block restates the residuals (single-channel E-stop and the only stop to reach all three controllers, EDM, guard interlock, racking, vendor boards acknowledge nothing, 106r) and says it is not a safety function and sends nothing',
    /not a safety function/i.test(impBlock) && /single-channel/.test(impBlock) && /only stop known to reach all three controllers/.test(impBlock) && /EDM/.test(impBlock) && /guard\s+\/\/ interlock|guard interlock/.test(impBlock.replace(/\n\/\/ /g, ' ')) && /racking/.test(impBlock) && /acknowledge nothing/.test(impBlock) && /106r/.test(impBlock) && /sends nothing/.test(impBlock));
  report('B: the handlers wired to the picker and the drop only read the file: processCSVFile reads it with a FileReader and parses it (no change to the job before the preview), and the picker is reset so the same file can be chosen again',
    /function handleDropFile\(ev\) \{\s*\n\s*ev\.preventDefault\(\);[\s\S]*?processCSVFile\(ev\.dataTransfer\.files\[0\]\);/.test(code) && /function handleFileUpload\(ev\) \{[\s\S]*?ev\.target\.value = ''[\s\S]*?processCSVFile\(file\);/.test(code)
    && (() => { const f = (code.match(/function processCSVFile\(file\) \{[\s\S]*?\n\}\n/) || [''])[0]; return f.includes('new FileReader()') && f.includes('impLoadText(') && !/components\s*=|jobName\s*=|JOB\./.test(f.replace(/IMP\./g, '')); })());
}

// ============================== C. the block in the whole page ==============================
function baseStatus() {
  return {
    armed: true, gantry_enabled: true, datum_set: true, moving: false, x: 100.5, y: 50.25, datum_id: 'sh-0123456789', datum_event_id: 'ev1', datum_stable: true, datum_source: 'switch_home',
    z_homed: true, z_unhomed: [], z_heights: {}, z_belief: { nozzles: [] }, r_steps: {}, rotations: {}, nozzle_count: 8,
    limits: { x_min_safe_mm: 20, x_max_safe_mm: 660, y_min_safe_mm: 20, y_max_safe_mm: 500 }, z_cfg: { z_pulses_per_mm: 100, nozzle_count: 8 }, motion_cfg: { level: 1 }, gantry_cfg: { cam_xx: null, bcam_xx: null }, last: '', valves: {}, lights: {}, server_started: 'boot-1',
  };
}
const escText = v => String(v).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;').replace(/'/g, '&#39;');
const textOf = m => String(m).replace(/<[^>]*>/g, '').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&amp;/g, '&');

// ---- the fake server: the working job (job.json) and EVERY version it has held (the server copies the bytes a write replaces into data-history, so a version that was once on the disk stays)
function makeServer() {
  const S = { work: null, calls: [], history: [], saveQueue: [], saveDefault: 'ok' };
  const refuse = (why, c, extra) => ({ body: Object.assign({ error: why, code: c, last: 'REFUSED: ' + why }, extra || {}) });
  S.putWork = o => { const t = typeof o === 'string' ? o : JSON.stringify(o); if (S.work) S.history.push(S.work.text); S.work = { text: t, rev: sha(t) }; return S.work.rev; };
  S.saves = () => S.calls.filter(c => c.path === '/api/job/save');
  S.handle = r => {
    S.calls.push({ method: r.method, path: r.path, query: r.query, body: r.body });
    const q = r.query || {};
    if (r.path === '/api/jobs/list') {
      const w = S.work ? { exists: true, bytes: Buffer.byteLength(S.work.text), modified: '2026-11-11T08:15:30.0000000Z', rev: S.work.rev, problem: '' } : { exists: false, bytes: 0, modified: '', rev: '', problem: '' };
      return { body: { kind: 'job_list', jobs: [], count: 0, truncated: false, last: null, working: w, limits: { max_bytes: 8388608, max_jobs: 200, name_max: 60 }, dir: 'jobs', kept_dir: 'jobs/.kept' } };
    }
    if (r.path === '/api/job/load') {
      if (!S.work) return { body: {} };
      return { body: JSON.parse(S.work.text), headers: { 'X-Job-Rev': S.work.rev } };
    }
    if (r.path === '/api/job/save' && r.method === 'POST') {
      const next = S.saveQueue.length ? S.saveQueue.shift() : S.saveDefault;
      if (next === 'throw') return { throws: true };
      if (next === 'hold') { /* answered below, after the write */ }
      const base = q.base || '';
      if (base !== '' && base !== 'none' && q.force !== '1') {
        const sameRev = !S.work || S.work.rev === base;
        if (!sameRev) return refuse('The working job on disk is not the one this page last read or wrote: another window saved it', 'job_changed_elsewhere', { current_rev: S.work ? S.work.rev : '' });
      }
      S.putWork(r.body);
      const out = { body: { success: true, kind: 'job_save', rev: S.work.rev, bytes: Buffer.byteLength(r.body), modified: '2026-11-11T08:15:31.0000000Z', kept: '' } };
      if (next === 'hold') out.hold = true;
      return out;
    }
    return refuse('Unknown job route', 'job_not_found');
  };
  return S;
}

async function bootPage(opts) {
  opts = opts || {};
  const server = opts.server || makeServer();
  const clock = { now: 9_000_000, timers: new Map(), nextId: 1 };
  const requests = [];
  const errors = [];
  const held = [];
  const confirms = [];
  const alerts = [];
  const answers = [];
  const answer = { value: true };
  const byId = new Map();
  const status = baseStatus();
  const runStatus = { kind: 'run_status', run: null, modes_built: ['air', 'pick_to_reject', 'production'] };
  function makeElement(name, preset) {
    const store = new Map(Object.entries(preset || {}));
    const kids = new Map();
    const attrs = new Map();
    return new Proxy(function () {}, {
      get(t, p) {
        if (p === Symbol.toPrimitive) return () => '';
        if (p === Symbol.iterator) return function* () {};
        if (typeof p === 'symbol' || p === 'then') return undefined;
        if (p === 'innerHTML') return store.has('__markup') ? store.get('__markup') : '';
        if (p === 'textContent' || p === 'innerText') return store.has('__markup') ? textOf(store.get('__markup')) : '';
        if (p === 'setAttribute') return (k, v) => { attrs.set(k, String(v)); };
        if (p === 'getAttribute') return k => (attrs.has(k) ? attrs.get(k) : null);
        if (p === 'removeAttribute') return k => { attrs.delete(k); };
        if (store.has(p)) return store.get(p);
        if (p === 'value') return '';
        if (p === 'checked' || p === 'disabled' || p === 'hidden') return false;
        if (p === 'length') return 0;
        if (!kids.has(p)) kids.set(p, makeElement(`${name}.${String(p)}`));
        return kids.get(p);
      },
      set(t, p, v) {
        if (p === 'innerHTML') store.set('__markup', v === null || v === undefined ? '' : String(v));
        else if (p === 'textContent' || p === 'innerText') store.set('__markup', escText(v === null || v === undefined ? '' : v));
        else store.set(p, v);
        return true;
      },
      apply() { return makeElement(`${name}()`); },
    });
  }
  const document = makeElement('document');
  document.hidden = false;
  document.addEventListener = () => {};
  document.getElementById = id => {
    if (!byId.has(id)) byId.set(id, makeElement(`#${id}`));
    return byId.get(id);
  };
  document.querySelectorAll = () => [];
  const mkResponse = out => ({
    ok: out.httpOk !== false, status: out.httpOk === false ? 500 : 200,
    headers: { get: k => { const h = out.headers || {}; const key = Object.keys(h).find(x => x.toLowerCase() === String(k).toLowerCase()); return key === undefined ? null : h[key]; } },
    json: async () => clone(out.body),
    text: async () => JSON.stringify(out.body),
  });
  const deliver = (out, o) => new Promise((res, rej) => {
    const sig = o.signal;
    const abort = () => rej(new DOMException('The operation was aborted.', 'AbortError'));
    if (sig) { if (sig.aborted) return abort(); sig.addEventListener('abort', abort, { once: true }); }
    if (out.throws) return rej(new TypeError('Failed to fetch'));
    if (out.hold) { held.push(() => res(mkResponse(out))); return; }
    res(mkResponse(out));
  });
  const fetch = (url, o) => {
    o = o || {};
    const u = new URL(String(url), 'http://localhost:8080');
    const r = { method: (o.method || 'GET').toUpperCase(), origin: u.host, path: u.pathname, search: u.search, query: Object.fromEntries(u.searchParams),
      body: o.body === undefined ? null : String(o.body), at: clock.now };
    requests.push(r);
    let out;
    if (r.path.startsWith('/api/job')) out = server.handle(r);
    else if (r.origin !== 'localhost:8080') out = { throws: true };
    else if (r.path === '/api/run/status' && r.method === 'GET') out = { body: runStatus };
    else out = { body: status };
    return deliver(out, o);
  };
  const sandbox = {
    document, fetch,
    setTimeout: (fn, ms, ...a) => { const id = clock.nextId++; clock.timers.set(id, { due: clock.now + Math.max(0, +ms || 0), fn, a, every: 0 }); return id; },
    setInterval: (fn, ms, ...a) => { const id = clock.nextId++; const every = Math.max(1, +ms || 0); clock.timers.set(id, { due: clock.now + every, fn, a, every }); return id; },
    clearTimeout: id => clock.timers.delete(id), clearInterval: id => clock.timers.delete(id),
    performance: { now: () => clock.now },
    localStorage: { getItem: () => null, setItem() {}, removeItem() {} },
    location: { reload() { errors.push(new Error('the page reloaded itself')); } },
    confirm: m => { confirms.push(String(m)); return answers.length ? answers.shift() : answer.value; },
    alert: m => { alerts.push(String(m)); },
    prompt: () => null,
    addEventListener() {}, removeEventListener() {},
    // the browser's FileReader, with the file's text handed over (a file with fail: true is one the browser could not read)
    FileReader: class { readAsText(file) { queueMicrotask(() => { if (file && file.fail) { if (this.onerror) this.onerror(new Error('unreadable')); } else if (this.onload) this.onload({ target: { result: file.text } }); }); } },
    console: { log() {}, info() {}, warn() {}, error() {} },
    AbortController, AbortSignal, DOMException, URLSearchParams, queueMicrotask,
  };
  sandbox.window = sandbox;
  const vctx = vm.createContext(sandbox);
  sandbox.__now = () => clock.now;
  vm.runInContext('(() => { const RD = Date; class FD extends RD { constructor(...a) { if (a.length === 0) super(__now()); else super(...a); } static now() { return __now(); } } globalThis.Date = FD; })();', vctx);
  const settle = async () => { for (let i = 0; i < 8; i++) await new Promise(r => setImmediate(r)); };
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
  try { new vm.Script(code, { filename: pagePath, lineOffset }).runInContext(vctx); } catch (e) { errors.push(e); }
  await settle();
  await advance(50);
  return {
    requests, errors, clock, settle, advance, document, confirms, alerts, answers, answer, status, server, runStatus,
    page: expr => vm.runInContext(expr, vctx),
    give: (k, v) => { sandbox[k] = v; },
    release: () => held.splice(0).forEach(f => f()),
    pendingHeld: () => held.length,
    off: () => process.off('unhandledRejection', onRejection),
    el: id => document.getElementById(id),
    text: id => String(document.getElementById(id).textContent),
    markup: id => String(document.getElementById(id).innerHTML),
    cls: id => String(document.getElementById(id).className || ''),
    display: id => document.getElementById(id).style.display,
  };
}

// ---- the job the page holds before an import: taught marks, the flips, a panel, an origin in its frame, feeder and nozzle pairs, and a named job open
const FRAME = { datum_id: 'sh-0123456789', datum_source: 'switch_home', taught_at: '2026-11-10T09:00:00.000Z' };
const COMP = (ref, i, extra) => Object.assign({ ref, val: '10k', pkg: '0603', x: 10 + i, y: 20 + i, rot: 0, side: 'top', feeder: 1, nozzle: 1, verified: false, skip: false }, extra || {});
const JOB_X = over => Object.assign({
  saved_at: '2026-11-11T08:15:30.000Z', name: 'old-board.csv', slot: '',
  board_origin: { x: 100.5, y: 50.25, frame: FRAME },
  flip_x: true, flip_y: true,
  panel: { cols: 2, rows: 1, pitch_x: 80, pitch_y: 0, skip: [] },
  fiducials: { mode: 'each', tol_mm: 0.5, marks: [{ x: 3, y: 4, ref: 'M1' }, { x: 93, y: 74, ref: 'M2' }] },
  components: [COMP('R1', 0, { val: '10k', pkg: 'R_0603_1608Metric', feeder: 12, nozzle: 3, verified: true }), COMP('C1', 1, { val: '100n', pkg: 'C_0603_1608Metric', feeder: 5, nozzle: 2 }), COMP('Z9', 2, { feeder: 7, nozzle: 4 })],
}, over || {});
const saves = (h, from) => h.requests.slice(from || 0).filter(r => r.method === 'POST' && r.path === '/api/job/save');
const jobReqs = (h, from) => h.requests.slice(from || 0).filter(r => r.path.startsWith('/api/job'));
const posts = (h, from) => h.requests.slice(from || 0).filter(r => r.method === 'POST' && r.path.startsWith('/api/job'));   // the job's own writes (the page also POSTs /api/production/stats, a read, in the background)
const bodyOf = r => JSON.parse(r.body);
const compsNow = h => JSON.parse(h.page('JSON.stringify(components)'));
const world = h => h.page(`JSON.stringify({ origin: boardOrigin, flipX: document.getElementById('flipX').checked, flipY: document.getElementById('flipY').checked, panel, fiducials, calib: typeof calibData === 'undefined' ? null : calibData })`);
const errText = h => h.errors.map(e => String((e && e.stack) || e)).slice(0, 2).join(' | ');
const allSessions = [];
async function open(srvJob, extra) {
  const srv = makeServer();
  if (srvJob !== null) srv.putWork(srvJob === undefined ? JOB_X() : srvJob);
  srv.history.length = 0;   // what was there at the start is the first version, not a replaced one
  const h = await bootPage(Object.assign({ server: srv }, extra || {}));
  allSessions.push(h);
  h.give('__fx', null);
  return h;
}
const file = (name, text, extra) => Object.assign({ name, text }, extra || {});
const read = async (h, f) => { h.give('__file', f); h.page('processCSVFile(__file)'); await h.settle(); };
const CSV_NEW = 'Ref,Val,Package,PosX,PosY,Rot,Side\nR9,10k,0603,5,6,0,top\nR8,22k,0603,7,8,90,top\n';
const SENT = 'جایگزین چیدمان فعلی می‌شود؛ نسخهٔ قبلی در تاریخچه می‌ماند';
const EMPTY = 'چیدمان فعلی خالی است؛ چیزی جایگزین نمی‌شود و نسخهٔ قبلی‌ای هم نیست.';
const seen = [];   // every text the preview showed, for D
// The stand-in DOM keeps one element per id and the page redraws the body by innerHTML, so the parts of the body are read from its markup; the card is shown when the page has set its display to ''.
const cardShown = h => h.display('impCard') === '';
const part = (h, id) => { const m = new RegExp(`id="${id}"[^>]*>([\\s\\S]*?)</(?:div|li|button|label)>`).exec(h.markup('impBody')); return m ? textOf(m[1]) : ''; };
const snap = (h, tag) => { seen.push([tag + ' #impBody', h.text('impBody')]); };
process.setMaxListeners(100);

try {
  // ---------- C1. a file is only READ: nothing of the job changes
  {
    const h = await open();
    const w0 = world(h), c0 = JSON.stringify(compsNow(h)), n0 = h.page('jobName'), s0 = h.page('JOB.slot'), cf0 = h.text('csvFileName');
    const rq0 = h.requests.length;
    report('C1 the page with a job boots without an error and the preview card is hidden', h.errors.length === 0 && !cardShown(h) && h.markup('impBody') === '', errText(h));
    await read(h, file('kicad.csv', fixture('kicad.csv')));
    snap(h, 'C1');
    report('C1 reading a file opens the preview and changes NOTHING of the job: the list, the origin, the flips, the panel, the marks, the name, the named job open and the file-name label are as they were; no request was made',
      cardShown(h) && world(h) === w0 && JSON.stringify(compsNow(h)) === c0 && h.page('jobName') === n0 && h.page('JOB.slot') === s0 && h.text('csvFileName') === cf0 && h.requests.length === rq0 && h.confirms.length === 0 && h.page('JOB.op') === false);
    const body = h.text('impBody');
    report('C1 ... the preview shows the file name, the format (delimiter, unit, decimal mark) each one correctable, the header line, the seven column choices, the counts, the sample of the rows and what an import will and will not touch',
      body.includes('kicad.csv') && h.markup('impBody').includes('onchange="impSetOpt(\'delimiter\'') && h.markup('impBody').includes('onchange="impSetOpt(\'unit\'') && h.markup('impBody').includes('onchange="impSetOpt(\'decimal\'')
      && ['ref', 'val', 'pkg', 'x', 'y', 'rot', 'side'].every(f => h.markup('impBody').includes(`data-imp-field="${f}"`)) && body.includes('سطر عنوان: خط ۱') && body.includes('۶ سطر داده') && body.includes('۶ قابل وارد کردن') && body.includes('۵ بالا، ۱ پایین') && body.includes('۲ مارک')
      && body.includes('مبدأ برد، جهت محورهای برد (برعکس بودن X/Y)، پنل، مارک‌های ثبت‌شده و فیدر و نازل قطعه‌ها دست نمی‌خورند') && !body.includes('آینه') && body.includes('هیچ فرمانی به دستگاه فرستاده نمی‌شود') && body.includes('C1') && body.includes('LQFP-48_7x7mm_P0.5mm'), body.slice(0, 300));
    report('C1 ... the sample table writes a negative coordinate with the real minus after a left-to-right mark (kicad.csv: -31.75 and -75), never a plain hyphen', h.markup('impBody').includes('<td>\u200E\u2212۳۱٫۷۵</td>') && h.markup('impBody').includes('<td>\u200E\u2212۷۵</td>') && !/<td>-/.test(h.markup('impBody')) && !h.markup('impBody').includes('>-۳'), h.markup('impBody').slice(h.markup('impBody').indexOf('<table'), h.markup('impBody').indexOf('<table') + 400));
    report('C1 ... a unit the file did not name is said to be assumed (mm), in the format row and as a warning', body.includes('پیش‌فرض: در فایل نیامده') && body.includes('میلی‌متر فرض شد'));
    h.page('impCancel()');
    report('C1 cancelling closes the preview and changes nothing (the job open stays the job open)', !cardShown(h) && world(h) === w0 && JSON.stringify(compsNow(h)) === c0 && h.page('JOB.slot') === s0 && h.page('IMP.res') === null && h.page('IMP.text') === '');
    // the drop and the picker
    let prevented = 0;
    h.give('__drop', { preventDefault() { prevented++; }, dataTransfer: { files: [file('tab.tsv', fixture('tab.tsv'))] } });
    h.page('handleDropFile(__drop)');
    await h.settle();
    report('C1 dropping a file prevents the browser\'s own handling and opens the same preview (the dropped file, not the picked one)', prevented === 1 && cardShown(h) && h.text('impBody').includes('tab.tsv') && h.page('IMP.res.delimiter') === '\t' && world(h) === w0);
    h.page('impCancel()');
    h.give('__drop2', { preventDefault() { prevented++; }, dataTransfer: { files: [] } });
    h.page('handleDropFile(__drop2)');
    await h.settle();
    report('C1 a drop with no file does nothing', !cardShown(h));
    const tgt = { files: [file('mils.csv', fixture('mils.csv'))], value: 'C:\\fakepath\\mils.csv' };
    h.give('__pick', { target: tgt });
    h.page('handleFileUpload(__pick)');
    await h.settle();
    report('C1 the picker opens the preview, and the picker\'s own value is reset at once so that the same file can be chosen again', cardShown(h) && h.text('impBody').includes('mils.csv') && tgt.value === '' && h.page('IMP.res.unit') === 'mil' && world(h) === w0);
    h.page('impCancel()');
    const tgt2 = { files: [], value: 'x' };
    h.give('__pick2', { target: tgt2 });
    h.page('handleFileUpload(__pick2)');
    await h.settle();
    report('C1 a picker closed with no file does nothing', !cardShown(h) && tgt2.value === '');
    await read(h, file('gone.csv', '', { fail: true }));
    snap(h, 'C1 unreadable');
    report('C1 a file the browser cannot read says so in Persian, offers only «بستن», and changes nothing; the import button does not exist', cardShown(h) && h.text('impBody').includes('فایل خوانده نشد') && h.text('impBody').includes('چیدمان فعلی همان ماند') && !h.markup('impBody').includes('impApplyBtn') && world(h) === w0 && JSON.stringify(compsNow(h)) === c0);
    h.page('impCancel()');
    report('C1 the picker and the preview of the same page raised no error', h.errors.length === 0, errText(h));
    h.off();
  }

  // ---------- C2. (a) the history sentence: shown when it is true, and what is true instead when it is not
  {
    const h = await open();
    await read(h, file('new.csv', CSV_NEW));
    const m = h.markup('impBody');
    report('C2 (a) with the job saved and autosave on, the preview says «جایگزین چیدمان فعلی می‌شود؛ نسخهٔ قبلی در تاریخچه می‌ماند» (as a plain note, not a warning)', m.includes(`class="note imp-hist" id="impHist">${SENT}.</div>`) && !m.includes('warn-note imp-hist'), m.slice(0, 200));
    // every way the sentence would be false
    const variants = [
      ['the start-up read is not over', "JOB.booted = false", 'هنوز از سرور خوانده نشده'],
      ['the saved job could not be read (autosave off)', "JOB.hold = 'unread'", 'خوانده نشد و ذخیرهٔ خودکار خاموش است'],
      ['a saved job on the server has not been decided about', "JOB.hold = 'decide'", 'تکلیفش روشن نشده'],
      ['another window changed the job on the server', "JOB.hold = 'conflict'", 'جای دیگری عوض کرده‌اند'],
      ['the autosave is failing', "JOB.failed = 'سرور جواب نداد: x'", 'سرور جواب نداد: x'],
      ['a run is live and the server refuses job writes', "JOB.busy = true; PRD.view = { state: 'running' }", 'اجرای چرخه در حال انجام است'],
    ];
    for (const [name, js, frag] of variants) {
      const hv = await open();
      await read(hv, file('new.csv', CSV_NEW));
      hv.page(js);
      hv.page('impRender()');
      const mm = hv.markup('impBody');
      const t = part(hv, 'impHist');
      seen.push(['C2 ' + name, t]);
      report(`C2 (a) when ${name}, the preview does NOT say the previous version stays: it says (with ⚠) that it will not be kept in the history and why, and tells that a question comes first`,
        !hv.text('impBody').includes('نسخهٔ قبلی در تاریخچه می‌ماند') && mm.includes('warn-note imp-hist') && t.startsWith('⚠ جایگزین چیدمان فعلی می‌شود، ولی') && t.includes(frag) && t.includes('در تاریخچه نمی‌ماند') && t.includes('از شما پرسیده می‌شود'), t);
      hv.off();
    }
    // nothing to replace -> nothing to keep, whatever the state of autosave
    const he = await open(null);
    he.page("JOB.hold = 'conflict'");
    await read(he, file('new.csv', CSV_NEW));
    report('C2 (a) a page with nothing in it (no parts, no origin) has nothing to replace, even while autosave is held: it does NOT say a previous version stays (there is none); it says the list is empty, nothing is replaced and there is no earlier version, as a plain note',
      he.markup('impBody').includes(`class="note imp-hist" id="impHist">${EMPTY}</div>`) && !he.text('impBody').includes('نسخهٔ قبلی در تاریخچه می‌ماند') && !he.markup('impBody').includes('warn-note imp-hist'));
    he.off();
    report('C2 (a) none of those raised an error', h.errors.length === 0, errText(h));
    h.off();
  }

  // ---------- C3. «وارد کردن» on a clean job: the list is replaced, nothing is written by the import itself, the ONE autosave writes it, and the previous version is in the history
  {
    const h = await open();
    const before = JSON.parse(h.server.work.text);
    const prevText = h.server.work.text, prevRev = h.server.work.rev;
    await read(h, file('kicad.csv', fixture('kicad.csv')));
    const w0 = JSON.parse(world(h));
    const rq = h.requests.length;
    const ok = await h.page('impApply()');
    const cs = compsNow(h);
    report('C3 «وارد کردن» replaces the list with the file\'s rows exactly (six parts in file order, no feeder and no nozzle, not verified, positions as read), closes the preview, clears the selection, and says so in the log',
      ok === true && cs.length === 6 && cs.map(c => c.ref).join() === 'C1,C2,FID1,FID2,R1,U1' && cs.every(c => c.feeder === null && c.nozzle === null && c.verified === false) && same(cs[0], { ref: 'C1', val: '100n', pkg: 'C_0603_1608Metric', x: 45.2, y: -31.75, rot: 90, side: 'top', skip: false, feeder: null, nozzle: null, verified: false })
      && cs[5].side === 'bottom' && !cardShown(h) && h.page('selectedIdx') === -1 && h.page('selectedCopy') === 0);
    report('C3 ... the two fiducial rows are taken off the placement list (skip), as they always were', cs.filter(c => c.skip).map(c => c.ref).join() === 'FID1,FID2' && cs.filter(c => !c.skip).length === 4);
    report('C3 ... the job\'s name is the file, and the named job the page had open is forgotten (a file is a new job), and the file-name label says so; the import itself made no request', h.page('jobName') === 'kicad.csv' && h.page('JOB.slot') === '' && h.text('csvFileName') === 'kicad.csv' && h.requests.length === rq);
    report('C3 ... the job lock is free again (JOB.op false) and the page is dirty (the job\'s own dirty mark: the snapshot is not the one saved)', h.page('JOB.op') === false && h.page('jobDirtyNow()') === true);
    report('C3 ... nothing but the list and the name changed: the origin, the flips, the panel, the marks and the taught positions are as before (the marks box was not ticked, because marks were already taught)', (() => { const w1 = JSON.parse(world(h)); return same(w1.origin, w0.origin) && w1.flipX === w0.flipX && w1.flipY === w0.flipY && same(w1.panel, w0.panel) && same(w1.fiducials, w0.fiducials); })());
    await h.advance(1000);
    report('C3 (c) the import wrote nothing by itself and the autosave waits out its quiet time like for any other change (nothing sent after 1 s)', saves(h).length === 0 && jobReqs(h, rq).length === 0);
    await h.advance(3000);
    const sv = saves(h);
    report('C3 (a)(c) the job\'s own autosave then writes it, ONCE: a POST /api/job/save with kind=auto and base = the revision the page read, never a named save, and no other write', sv.length === 1 && sv[0].query.kind === 'auto' && sv[0].query.base === prevRev && posts(h, rq).length === 1 && jobReqs(h, rq).every(r => r.path === '/api/job/save'));
    const sent = bodyOf(sv[0]);
    report('C3 ... what was written is the new list with the name and no slot, and the SAME origin (with its frame), flips, panel and marks the job had (the import did not touch them)', sent.components.length === 6 && sent.name === 'kicad.csv' && sent.slot === '' && same(sent.board_origin, before.board_origin) && sent.flip_x === before.flip_x && sent.flip_y === before.flip_y && same(sent.panel, before.panel) && same(sent.fiducials, before.fiducials));
    report('C3 (a) the version the import replaced is in the server\'s history (the server keeps the bytes a write replaces): the job as it was is there, byte for byte, and the disk now holds the new one', h.server.history.includes(prevText) && h.server.work.text !== prevText && JSON.parse(h.server.work.text).components.length === 6);
    await h.advance(12000);
    report('C3 (c) and no second write follows (the chip says saved, nothing more is sent in 12 s)', saves(h).length === 1 && h.page('jobDirtyNow()') === false && (h.text('jobSaveState').includes('ذخیره‌شده') || h.text('jobSaveState').includes('مطابق دیسک')), h.text('jobSaveState'));
    report('C3 no error was raised', h.errors.length === 0, errText(h));
    h.off();
  }

  // ---------- C4. a change the autosave had not written yet is written FIRST, so that the previous version really is in the history
  {
    const h = await open();
    const v1 = h.server.work.text;
    h.page('components[0].feeder = 9; refreshPlacement();');
    await h.advance(100);
    await read(h, file('new.csv', CSV_NEW));
    report('C4 a change made 100 ms ago is not on the server yet (the autosave\'s quiet time has not passed), and the preview says the sentence is true (autosave is on)', saves(h).length === 0 && part(h, 'impHist').includes(SENT));
    const rq = h.requests.length;
    const ok = await h.page('impApply()');
    const sv = saves(h, rq);
    report('C4 «وارد کردن» first has the autosave write that change (a POST carrying feeder 9 on R1), waits for it, asks NO question because it was written, and then replaces the list', ok === true && h.confirms.length === 0 && sv.length === 1 && bodyOf(sv[0]).components[0].feeder === 9 && bodyOf(sv[0]).components.length === 3 && sv[0].query.kind === 'auto' && compsNow(h).length === 2 && compsNow(h)[0].ref === 'R9');
    report('C4 ... the job as the server had it is in the history already (the flush replaced it)', h.server.history.length === 1 && h.server.history[0] === v1);
    await h.advance(3600);
    const v2 = h.server.history[1];
    report('C4 ... then the new list is written by the same autosave: two writes in all, both kind=auto, in that order, and no other write', saves(h).length === 2 && bodyOf(saves(h)[1]).components.length === 2 && saves(h).every(r => r.query.kind === 'auto') && posts(h).length === 2);
    report('C4 ... so the history holds BOTH versions: the job as the server had it, and the job as the page had it a moment before the import (with feeder 9), which would otherwise have been lost', h.server.history.length === 2 && h.server.history[0] === v1 && v2 !== undefined && JSON.parse(v2).components[0].feeder === 9 && JSON.parse(h.server.work.text).components.length === 2, h.server.history.length + '');
    h.off();
  }

  // ---------- C5. the previous version cannot be kept: the operator is asked, and «no» changes nothing
  {
    const h = await open();
    h.server.saveQueue.push('throw');
    h.page('components[0].feeder = 9; refreshPlacement();');
    await h.advance(2000);   // the autosave tries and fails (the server does not answer)
    await read(h, file('new.csv', CSV_NEW));
    const before = JSON.stringify(compsNow(h)), w0 = world(h);
    report('C5 with the autosave failing, the preview says so with ⚠ and the reason', part(h, 'impHist').startsWith('⚠') && part(h, 'impHist').includes('ذخیرهٔ خودکار الان خطا دارد') && saves(h).length === 1);
    h.answer.value = false;
    h.server.saveDefault = 'throw';
    const ok = await h.page('impApply()');
    report('C5 «وارد کردن» asks first (naming the 3 parts that are not on the server, the reason, and that they will not stay in the history), and on «no» changes NOTHING: the list, the name, the slot, and says so', ok === false && h.confirms.length === 1 && h.confirms[0].includes('(۳ قطعه) روی سرور ذخیره نیست') && h.confirms[0].includes('در تاریخچه هم نمی‌ماند') && h.confirms[0].includes('ادامه؟')
      && JSON.stringify(compsNow(h)) === before && world(h) === w0 && h.page('jobName') === 'old-board.csv' && h.page('IMP.msg').includes('وارد کردن انجام نشد؛ چیدمان فعلی همان ماند') && cardShown(h) && h.page('JOB.op') === false && h.page('IMP.applying') === false);
    snap(h, 'C5 declined');
    h.answer.value = true;
    const ok2 = await h.page('impApply()');
    report('C5 on «yes» it replaces the list (the operator was told what it costs), still writes nothing itself, and the failing autosave goes on being shown as failing (the chip is not hidden)', ok2 === true && compsNow(h).length === 2 && h.confirms.length === 2 && h.page('jobName') === 'new.csv' && h.page('JOB.failed') !== '' && h.text('jobSaveState').includes('انجام نشد'));
    report('C5 no error was raised', h.errors.length === 0, errText(h));
    h.off();
  }

  // ---------- C6. the autosave is held (another window changed the job): the import asks, writes nothing, and the autosave stays off after it
  {
    const h = await open();
    h.page("JOB.hold = 'conflict'");
    await read(h, file('new.csv', CSV_NEW));
    h.answer.value = true;
    const rq = h.requests.length;
    const ok = await h.page('impApply()');
    report('C6 with the autosave held (conflict) the question names the reason and no save is even attempted by the import', ok === true && h.confirms.length === 1 && h.confirms[0].includes('جای دیگری عوض کرده‌اند') && h.requests.length === rq);
    await h.advance(12000);
    report('C6 (c) after the import the autosave\'s hold still holds: not one write in 12 s (the import is not a second writer), and the chip says autosave is off', saves(h).length === 0 && posts(h).length === 0 && h.text('jobSaveState').includes('خاموش') && compsNow(h).length === 2);
    h.off();
    // a live run: the server refuses job writes; the page must not try
    const h2 = await open();
    h2.page("JOB.busy = true; PRD.view = { state: 'running' }");
    h2.page('components[0].feeder = 9; refreshPlacement();');
    await h2.advance(100);
    await read(h2, file('new.csv', CSV_NEW));
    const rq2 = h2.requests.length;
    const ok2 = await h2.page('impApply()');
    report('C6 with a run live (the server refuses every job write until it ends) the import does not try to flush: it asks, and after it no write is attempted while the run lives', ok2 === true && h2.confirms.length === 1 && h2.confirms[0].includes('اجرای چرخه در حال انجام است') && saves(h2, rq2).length === 0);
    await h2.advance(12000);
    report('C6 ... (c) not one write while the run lives', saves(h2).length === 0 && h2.page('jobDirtyNow()') === true);
    h2.page("PRD.view = { state: 'idle' }");
    await h2.advance(4000);
    report('C6 ... and when the run has ended the job\'s own autosave writes the imported list, once', saves(h2).length === 1 && bodyOf(saves(h2)[0]).components.length === 2);
    h2.off();
  }

  // ---------- C7. a job action is running (the job bar holds JOB.op): the import does not start, and says so
  {
    const h = await open();
    await read(h, file('new.csv', CSV_NEW));
    const before = JSON.stringify(compsNow(h)), w0 = world(h);
    h.page('JOB.op = true');
    const ok = await h.page('impApply()');
    report('C7 (c) while an explicit job action holds JOB.op (open, save as, rename, delete, reload) «وارد کردن» does not start: it says why in Persian, changes nothing, and leaves the other action\'s lock alone', ok === false && h.page('IMP.msg').includes('یک کار روی کارت «کار» در حال انجام است') && h.page('IMP.msg').includes('چیدمان فعلی همان ماند') && JSON.stringify(compsNow(h)) === before && world(h) === w0 && h.page('JOB.op') === true && h.confirms.length === 0 && cardShown(h));
    h.page('JOB.op = false');
    // a double click while the first import waits for the autosave
    const h2 = await open();
    h2.server.saveQueue.push('hold');
    h2.page('components[0].feeder = 9; refreshPlacement();');
    await h2.advance(100);
    await read(h2, file('new.csv', CSV_NEW));
    const p1 = h2.page('impApply()');
    await h2.settle();
    report('C7 the first import is waiting for the autosave to write the page\'s change (the answer is held): the list has not been replaced yet', h2.pendingHeld() === 1 && compsNow(h2).length === 3 && h2.page('IMP.applying') === true);
    const second = await h2.page('impApply()');
    report('C7 a second press meanwhile does nothing (it says an import is running); it does not start a second import or a second flush', second === false && h2.page('IMP.msg').includes('در حال انجام است') && h2.markup('impBody').includes('id="impApplyBtn" onclick="impApply()" disabled') && saves(h2).length === 1);
    h2.release();
    const ok1 = await p1;
    report('C7 when the answer comes the first import goes on and replaces the list, once', ok1 === true && compsNow(h2).length === 2 && h2.confirms.length === 0 && h2.page('IMP.applying') === false && h2.page('JOB.op') === false);
    // another job action takes JOB.op WHILE the import waits for the autosave: it must not replace the list under that action
    const h3 = await open();
    h3.server.saveQueue.push('hold');
    h3.page('components[0].feeder = 9; refreshPlacement();');
    await h3.advance(100);
    await read(h3, file('new.csv', CSV_NEW));
    const before3 = JSON.stringify(compsNow(h3)), name3 = h3.page('jobName'), slot3 = h3.page('JOB.slot'), w3 = world(h3);
    const p3 = h3.page('impApply()');
    await h3.settle();
    h3.page('JOB.op = true');   // the job bar starts e.g. a «save as» while the flush is in flight
    h3.release();
    const ok3 = await p3;
    report('C7 (c) when the other action took the job lock during the wait, the import does NOT replace the list: it says a job action is running, changes nothing (list, name, slot, origin, marks), asks nothing, makes no second write, and leaves the OTHER action\'s lock alone',
      ok3 === false && JSON.stringify(compsNow(h3)) === before3 && h3.page('jobName') === name3 && h3.page('JOB.slot') === slot3 && world(h3) === w3 && h3.page('IMP.msg').includes('یک کار روی کارت «کار» در حال انجام است') && h3.confirms.length === 0
      && saves(h3).length === 1 && posts(h3).length === 1 && h3.page('JOB.op') === true && h3.page('IMP.applying') === false && cardShown(h3), h3.page('IMP.msg'));
    h3.page('JOB.op = false');
    // a replacement that throws leaves nothing locked and the page not stuck «importing»
    const h4 = await open();
    await read(h4, file('new.csv', CSV_NEW));
    h4.page("globalThis.__rp = refreshPlacement; refreshPlacement = () => { throw new Error('boom'); }");
    let thrown = '';
    try { await h4.page('impApply()'); } catch (e) { thrown = String(e && e.message || e); }
    h4.page('refreshPlacement = globalThis.__rp');
    report('C7 a replacement that fails half-way (here refreshPlacement throws) is not swallowed, and leaves the job lock free and the import not «running», so the card is usable again', thrown.includes('boom') && h4.page('JOB.op') === false && h4.page('IMP.applying') === false, thrown);
    h.off(); h2.off(); h3.off(); h4.off();
  }

  // ---------- C7b. the preview changes while the import waits for the autosave: the import does not go on with the preview it was pressed on
  {
    const h = await open();
    h.server.saveQueue.push('hold');
    h.page('components[0].feeder = 9; refreshPlacement();');
    await h.advance(100);
    await read(h, file('new.csv', CSV_NEW));
    const before = JSON.stringify(compsNow(h)), name0 = h.page('jobName');
    const p1 = h.page('impApply()');
    await h.settle();
    report('C7b the import waits for the autosave to write the page\'s change (the answer is held)', h.pendingHeld() === 1 && h.page('IMP.applying') === true && JSON.stringify(compsNow(h)) === before);
    h.page("impSetOpt('unit', 'mil')");   // the operator changes the unit meanwhile: another preview
    h.release();
    const ok = await p1;
    report('C7b when the answer comes the import does NOT replace the list with the preview it was pressed on: it says the file or the options changed meanwhile, the list and the name are the old ones, and nothing is left locked',
      ok === false && JSON.stringify(compsNow(h)) === before && h.page('jobName') === name0 && h.page('IMP.msg').includes('فایل یا گزینه‌ها در همین فاصله عوض شد') && h.page('IMP.applying') === false && h.page('JOB.op') === false && cardShown(h));
    h.off();
  }

  // ---------- C7c. what a CAD file brings in is drawn as text: the file's name, a part's name, a column's name, a duplicate and a refused row
  {
    const h = await open();
    const evil = '<img src=x onerror=alert(1)>';
    await read(h, file('x<u>y.csv', `Ref,Pa<b>ckage,PosX,PosY\n${evil},0603,1,2\n${evil},0603,3,4\nR3,0603,zz,4\n`));
    const m = h.markup('impBody');
    report('C7c the file name, a part name (also as a duplicate and as a refused row) and a column name that carry markup are drawn as text in the preview: no raw tag anywhere in it',
      !/<img|<u>|<b>ckage/.test(m) && m.includes('x&lt;u&gt;y.csv') && m.includes('&lt;img src=x onerror=alert(1)&gt;') && m.includes('Pa&lt;b&gt;ckage'), m.slice(0, 400));
    h.off();
    // every field a CAD file can fill: the name, value, package, a refused X cell, a refused side cell, a refused row's name, a column's name with a quote in it, the file name
    const hh = await open();
    const attacks = ['<img src=x onerror=alert(1)>', '<svg onload=alert(5)>', '<script>alert(2)</script>', '<i>10k</i>', '<u>R5</u>', '\'><b>x</b>', 'Col"x onmouseover="alert(7)'];
    const [aRef, aPkg, aX, aVal, aRefBad, aSide, aCol] = [attacks[0], attacks[1], attacks[2], attacks[3], attacks[4], attacks[5], attacks[6]];
    await read(hh, file('<img src=x onerror=alert(9)>.csv', `Ref,Val,Package,PosX,PosY,Side,${aCol}\n${aRef},${aVal},${aPkg},1,2,top,\n${aRef},v,pk,3,4,top,\nR3,v,pk,${aX},4,top,\nR4,v,pk,1,2,${aSide},\n${aRefBad},v,pk,zz,2,top,\n`));
    const mm = hh.markup('impBody');
    const raw = ['<img', '<svg', '<script', '<i>10k', '<u>R5', '<b>x</b>', '"x onmouseover="', 'onerror=alert(9)>'].filter(t => mm.includes(t));
    report('C7c (every field) a name, a value, a package, a refused X cell, a refused side cell, a refused row\'s own name, a column name with a quote in it and the file name, all full of markup, reach the preview as TEXT: not one raw tag or attribute break-out of any of them is in it (found raw: ' + (raw.join(' ') || 'none') + ')',
      raw.length === 0 && mm.includes('&lt;svg onload=alert(5)&gt;') && mm.includes('&lt;script&gt;alert(2)&lt;/script&gt;') && mm.includes('&lt;i&gt;10k&lt;/i&gt;') && mm.includes('&lt;u&gt;R5&lt;/u&gt;') && mm.includes('&lt;b&gt;x&lt;/b&gt;') && mm.includes('Col&quot;x onmouseover=&quot;alert(7)') && mm.includes('&lt;img src=x onerror=alert(9)&gt;.csv'), mm.slice(0, 300));
    seen.push(['C7c evil #impBody', hh.text('impBody')]);
    // a file the browser could not read, with a name that carries markup
    const hu = await open();
    await read(hu, file('<img src=x onerror=alert(3)>.csv', '', { fail: true }));
    report('C7c the name of a file the browser could not read is drawn as text too', !hu.markup('impBody').includes('<img') && hu.markup('impBody').includes('&lt;img src=x onerror=alert(3)&gt;.csv'));
    // the log line (textContent) and the page's own name label
    const hl = await open();
    await read(hl, file('<img src=x onerror=alert(4)>.csv', 'Ref,Package,PosX,PosY\nFID<img src=x onerror=1>,Fid,1,2\nFIDB,Fid,9,9\nR1,0603,3,4\n'));
    await hl.page('impApply()');
    report('C7c after the import the log and the file-name label carry the same names as text (set by textContent, never as markup)', !hl.markup('jobLogBox').includes('<img') && !hl.markup('csvFileName').includes('<img') && hl.markup('csvFileName').includes('&lt;img src=x onerror=alert(4)&gt;.csv') && hl.markup('jobLogBox').includes('FID&lt;img'));
    hh.off(); hu.off(); hl.off();
  }

  // ---------- C8. (b) what an import never touches, and the two boxes that take more
  {
    // the job has marks, flips, a panel, an origin, a named job and pairs; the file has fiducial rows
    const h = await open();
    const w0 = JSON.parse(world(h));
    h.page("fidResult = { x: 1, y: 2 }");
    await read(h, file('kicad.csv', fixture('kicad.csv')));
    const m = h.markup('impBody');
    report('C8 (b) with marks already taught the box «take the marks from the file» is shown UNticked and says that ticking it replaces the existing marks', m.includes('id="impMarks"') && !/id="impMarks" checked/.test(m) && h.text('impBody').includes('الان مارک ثبت شده و با این تیک عوض می‌شود؛ بدون تیک می‌ماند'));
    report('C8 (b) the carry box (feeder and nozzle of parts with the same name, value and package) is shown unticked, and says how many of the parts now have a pair', m.includes('id="impCarry"') && !/id="impCarry" checked/.test(m) && h.text('impBody').includes('۳ قطعه فعلی جفت دارد'));
    await h.page('impApply()');
    const w1 = JSON.parse(world(h));
    report('C8 (b) with neither box ticked: no origin, no flip, no panel, no mark and no taught or calibrated value is touched (marks stay M1 and M2 as taught, tolerance and mode too, and calibration is as it was)', same(w1.origin, w0.origin) && w1.flipX === w0.flipX && w1.flipY === w0.flipY && same(w1.panel, w0.panel) && same(w1.fiducials, w0.fiducials) && same(w1.calib, w0.calib) && w1.fiducials.marks[0].ref === 'M1');
    report('C8 (b) every part of the new list has NO feeder and NO nozzle (a new file starts with no pairs, as it always did), and the last mark reading (fidResult), which belonged to the old board, is cleared as it always was', compsNow(h).every(c => c.feeder === null && c.nozzle === null) && h.page('fidResult') === null);
    report('C8 (b) the log says how many parts came in and that the taught marks were NOT replaced (the box was not ticked)', h.text('jobLogBox').includes('تعداد 6 قطعه با موفقیت از فایل بارگذاری شد') && h.text('jobLogBox').includes('2 مارک (FID1, FID2) از لیست نصب کنار گذاشته شد') && h.text('jobLogBox').includes('مارک‌های ثبت‌شدهٔ برد دست نخورد (تیک گرفتن مارک از فایل نبود)'), h.text('jobLogBox'));
    h.off();

    // marks box ticked -> the two fiducials farthest apart become M1 and M2
    const h2 = await open();
    await read(h2, file('kicad.csv', fixture('kicad.csv')));
    h2.page("impToggle('marks', true)");
    await h2.page('impApply()');
    const f2 = JSON.parse(h2.page('JSON.stringify(fiducials)'));
    report('C8 (b) with the marks box ticked the two fiducial rows farthest apart become M1 and M2 (FID1 and FID2, with their positions), mode and tolerance are kept, and the log says which', same(f2.marks, [{ x: 5, y: -5, ref: 'FID1' }, { x: 95, y: -75, ref: 'FID2' }]) && f2.mode === 'each' && f2.tol_mm === 0.5 && h2.text('jobLogBox').includes('مارک برد: FID1 و FID2'));
    h2.off();

    // no marks defined -> the box starts ticked: today's outcome
    const h3 = await open(JOB_X({ fiducials: { mode: 'panel', tol_mm: 0.3, marks: [null, null] } }));
    await read(h3, file('kicad.csv', fixture('kicad.csv')));
    report('C8 (b) with NO marks defined the box starts ticked (nothing taught is replaced; the outcome is what the import always did)', /id="impMarks" checked/.test(h3.markup('impBody')) && h3.text('impBody').includes('الان مارکی ثبت نشده'));
    await h3.page('impApply()');
    report('C8 (b) ... and the marks are taken from the file', same(JSON.parse(h3.page('JSON.stringify(fiducials.marks)')), [{ x: 5, y: -5, ref: 'FID1' }, { x: 95, y: -75, ref: 'FID2' }]));
    h3.off();
    // ... and unticked there: no marks
    const h3b = await open(JOB_X({ fiducials: { mode: 'panel', tol_mm: 0.3, marks: [null, null] } }));
    await read(h3b, file('kicad.csv', fixture('kicad.csv')));
    h3b.page("impToggle('marks', false)");
    await h3b.page('impApply()');
    report('C8 (b) ... unticked, no mark is defined', same(JSON.parse(h3b.page('JSON.stringify(fiducials.marks)')), [null, null]));
    h3b.off();

    // three fiducial rows: the two FARTHEST apart are the marks (not the two nearest, not the first two)
    const h3c = await open(JOB_X({ fiducials: { mode: 'panel', tol_mm: 0.3, marks: [null, null] } }));
    await read(h3c, file('three.csv', 'Ref,Package,PosX,PosY,Rot,Side\nFIDA,Fid,0,0,0,top\nFIDB,Fid,5,0,0,top\nR1,0603,10,10,0,top\nFIDC,Fid,100,50,0,top\n'));
    await h3c.page('impApply()');
    report('C8 (b) with three fiducial rows (0,0), (5,0) and (100,50) the marks are the two farthest apart, FIDA and FIDC (not the nearest pair FIDA and FIDB), and all three are taken off the placement list',
      same(JSON.parse(h3c.page('JSON.stringify(fiducials.marks)')), [{ x: 0, y: 0, ref: 'FIDA' }, { x: 100, y: 50, ref: 'FIDC' }]) && compsNow(h3c).filter(c => c.skip).map(c => c.ref).join() === 'FIDA,FIDB,FIDC' && compsNow(h3c).find(c => c.ref === 'R1').skip === false);
    h3c.off();

    // a file with no fiducial rows: no marks box at all, the marks are kept and the log says so
    const h4 = await open();
    await read(h4, file('new.csv', CSV_NEW));
    report('C8 (b) a file with no fiducial rows has no marks box, and the taught marks stay', !h4.markup('impBody').includes('id="impMarks"'));
    await h4.page('impApply()');
    report('C8 (b) ... after the import the marks are still M1 and M2 as taught', JSON.parse(h4.page('JSON.stringify(fiducials.marks)'))[0].ref === 'M1' && JSON.parse(h4.page('JSON.stringify(fiducials.marks)'))[1].ref === 'M2');
    h4.off();

    // the box state follows the file: a new file resets it, an option change keeps it
    const h5 = await open(JOB_X({ fiducials: { mode: 'panel', tol_mm: 0.3, marks: [null, null] } }));
    await read(h5, file('kicad.csv', fixture('kicad.csv')));
    h5.page("impToggle('marks', false)");
    h5.page("impSetOpt('unit', 'mil')");
    report('C8 (b) changing the unit in the preview keeps the operator\'s choice of the marks box', h5.page('IMP.marks') === false);
    await read(h5, file('kicad2.csv', fixture('kicad.csv')));
    report('C8 (b) reading another file starts the boxes again (marks ticked for a file with fiducials and none taught; carry unticked)', h5.page('IMP.marks') === true && h5.page('IMP.carry') === false);
    h5.off();

    // carry: only parts with the same name, value and package, and not verified
    const h6 = await open();
    await read(h6, file('kicad.csv', fixture('kicad.csv')));
    h6.page("impToggle('carry', true)");
    await h6.page('impApply()');
    const cs = compsNow(h6);
    const R1 = cs.find(c => c.ref === 'R1'), C1 = cs.find(c => c.ref === 'C1'), C2 = cs.find(c => c.ref === 'C2');
    report('C8 (b) with the carry box ticked, the two parts of the new file that are the same part as one the job had (R1 10k R_0603_1608Metric, C1 100n C_0603_1608Metric) get its feeder and nozzle, and no one else does; none is marked verified',
      R1.feeder === 12 && R1.nozzle === 3 && C1.feeder === 5 && C1.nozzle === 2 && C2.feeder === null && C2.nozzle === null && cs.filter(c => c.feeder !== null).length === 2 && cs.every(c => c.verified === false));
    h6.off();
    // not the same part: another value or package does not carry
    const h7 = await open(JOB_X({ components: [COMP('R1', 0, { val: '22k', pkg: 'R_0603_1608Metric', feeder: 12, nozzle: 3 }), COMP('C1', 1, { val: '100n', pkg: 'C_0402', feeder: 5, nozzle: 2 })] }));
    await read(h7, file('kicad.csv', fixture('kicad.csv')));
    h7.page("impToggle('carry', true)");
    await h7.page('impApply()');
    report('C8 (b) ... another value (22k for 10k) or another package does not carry a pair, even with the box ticked', compsNow(h7).every(c => c.feeder === null && c.nozzle === null));
    h7.off();
    // a page with no pairs has no carry box
    const h8 = await open(JOB_X({ components: [COMP('R1', 0, { feeder: null, nozzle: null })] }));
    await read(h8, file('new.csv', CSV_NEW));
    report('C8 (b) a job with no pair has no carry box', !h8.markup('impBody').includes('id="impCarry"'));
    h8.off();
  }

  // ---------- C9. rows with errors: the operator must say «I know», and the rows are left out, never repaired
  {
    const h = await open();
    await read(h, file('broken.csv', fixture('broken.csv')));
    snap(h, 'C9');
    const m = h.markup('impBody');
    const bodyT = h.text('impBody');
    report('C9 a file with refused rows shows each with its line number and reason, the same name twice with both lines, and the count', (bodyT.match(/خط ۳ \(R2\)/g) || []).length === 1 && bodyT.includes('خط ۱۱ (R9)') && h.page('IMP.res.errors.length') === 7 && m.includes('id="impErrors"') && m.includes('id="impDups"') && bodyT.includes('R6 (خط ۷، ۸)') && bodyT.includes('۷ ردیف رد شده') && bodyT.includes('هیچ‌کدام صفر یا چیز دیگری به‌جایش گذاشته نشده'));
    report('C9 the import button is OFF and the reason says so (7 rows have errors; tick «I know» or fix the file)', /id="impApplyBtn"[^>]*disabled/.test(m) && part(h, 'impWhy').includes('۷ ردیف خطا دارد و وارد نمی‌شود') && m.includes('id="impAck"') && !/id="impAck" checked/.test(m));
    const ackLabel = 'می‌دانم ۷ ردیف خطادار وارد نمی‌شود';
    report('C9 the reason quotes the checkbox\'s own label word for word (so the operator can find it): «' + ackLabel + '» is the text of the tick in the card and the same words are in the reason', part(h, 'impWhy').includes('«' + ackLabel + '»') && /id="impAck"[^>]*> می‌دانم ۷ ردیف خطادار وارد نمی‌شود<\/label>/.test(m), part(h, 'impWhy'));
    const before = JSON.stringify(compsNow(h));
    const refused = await h.page('impApply()');
    report('C9 pressing it anyway (a stale button) imports nothing and says why', refused === false && JSON.stringify(compsNow(h)) === before && h.page('IMP.msg').includes('ردیف خطا دارد') && cardShown(h));
    h.page("impToggle('ack', true)");
    report('C9 ticking «I know 7 rows will not be imported» switches the button on', !/id="impApplyBtn"[^>]*disabled/.test(h.markup('impBody')) && part(h, 'impWhy') === '');
    h.page("impSetMap('rot', -1)");
    report('C9 the tick belongs to the number of errors it was given for: changing a column changes the errors (6 now), and the tick is taken back', h.page('IMP.res.errors.length') === 6 && h.page('IMP.ack') === false && /id="impApplyBtn"[^>]*disabled/.test(h.markup('impBody')));
    h.page("impToggle('ack', true)");
    await h.page('impApply()');
    const cs = compsNow(h);
    report('C9 after the tick the file is imported WITHOUT the refused rows: the parts that could be read are in (R1, R4, R6 twice, R7, R10 ...), the refused ones are not, and nothing was made up for them', cs.length === 5 && !cs.some(c => ['R2', 'R3', 'R5', 'R8', 'R9'].includes(c.ref)) && cs.filter(c => c.ref === 'R6').length === 2 && cs.every(c => Number.isFinite(c.x) && Number.isFinite(c.y)));
    h.off();
  }

  // ---------- C9b. the tick belongs to WHICH rows are refused: another set of the same size is another question
  {
    const h = await open();
    await read(h, file('mix.csv', 'Ref;X;Y\nR1;1,5;2\nR2;1.5;2\nR3;3;4\n'));
    h.page("impSetOpt('decimal', 'dot')");
    const l1 = h.page('IMP.res.errors.map(e => e.line).join()');
    h.page("impToggle('ack', true)");
    report('C9b with the decimal mark forced to dot the comma row (line 2) is refused; ticking «I know» switches the button on', l1 === '2' && !/id="impApplyBtn"[^>]*disabled/.test(h.markup('impBody')) && h.page('IMP.ack') === true);
    h.page("impSetOpt('unit', 'mil')");
    report('C9b a change that leaves the SAME row refused (another unit) keeps the tick', h.page('IMP.res.errors.map(e => e.line).join()') === '2' && h.page('IMP.ack') === true && !/id="impApplyBtn"[^>]*disabled/.test(h.markup('impBody')));
    h.page("impSetOpt('unit', 'auto')");
    h.page("impSetOpt('decimal', 'comma')");
    const l2 = h.page('IMP.res.errors.map(e => e.line).join()');
    report('C9b forcing comma instead refuses ANOTHER row (the dot row, line 3) with the same number of refused rows (1): the tick is taken back, the checkbox is unticked and the button is off, because the operator said «I know» about a different row',
      l2 === '3' && h.page('IMP.res.errors.length') === 1 && h.page('IMP.ack') === false && !/id="impAck" checked/.test(h.markup('impBody')) && /id="impApplyBtn"[^>]*disabled/.test(h.markup('impBody')) && part(h, 'impWhy').includes('۱ ردیف خطا دارد'), l2);
    const before = JSON.stringify(compsNow(h));
    const refused = await h.page('impApply()');
    report('C9b a press at that moment imports nothing', refused === false && JSON.stringify(compsNow(h)) === before);
    h.page("impToggle('ack', true)");
    await h.page('impApply()');
    report('C9b ticked again for the row that is refused now, it imports the two rows that could be read (R1 and R3), not R2', same(compsNow(h).map(c => c.ref), ['R1', 'R3']));
    h.off();
  }

  // ---------- C10. the operator corrects the column, the unit, the delimiter, the decimal mark
  {
    const h = await open();
    await read(h, file('odd.csv', 'A,B,C,D,E\nR1,x,1,2,3\nR2,y,4,5,6\n'));
    snap(h, 'C10 odd');
    const m0 = h.markup('impBody');
    report('C10 a file whose columns are not named: the preview says which are missing (⛔), lists the file\'s columns in the choices, and the import button is off; nothing was guessed from the place of a column', h.text('impBody').includes('⛔') && h.text('impBody').includes('نام قطعه (Ref)') && m0.includes('۱: A') && m0.includes('۵: E') && /id="impApplyBtn"[^>]*disabled/.test(m0) && h.page('IMP.res.rows.length') === 0 && h.page('IMP.res.map.ref') === -1);
    h.page("impSetMap('ref', 0)"); h.page("impSetMap('x', 2)");
    report('C10 with only some of the required columns chosen it still refuses (Y is missing)', h.page('IMP.res.ok') === false && h.page('IMP.res.fatalCode') === 'map_missing');
    h.page("impSetMap('y', 3)");
    report('C10 once the reference, X and Y are chosen the preview shows the parts as they will be, the choices show the columns chosen, and the button is on', h.page('IMP.res.ok') === true && h.page('IMP.res.rows.length') === 2 && !/id="impApplyBtn"[^>]*disabled/.test(h.markup('impBody')) && /data-imp-field="x" onchange="impSetMap\('x', this.value\)"><option value="-1">[^<]*<\/option><option value="0">[^<]*<\/option><option value="1">[^<]*<\/option><option value="2" selected>/.test(h.markup('impBody')));
    await h.page('impApply()');
    report('C10 the import uses the operator\'s columns', same(compsNow(h).map(c => [c.ref, c.x, c.y]), [['R1', 1, 2], ['R2', 4, 5]]) && compsNow(h).every(c => c.pkg === 'SMD' && c.rot === 0 && c.side === 'top'));
    h.off();

    // unit chosen by the operator; a wrong unit is flagged against the machine's own travel
    const hu = await open();
    await read(hu, file('altium.csv', fixture('altium.csv')));
    report('C10 an Altium file in mil (named in its header) is read as mil, the format row says «از عنوان ستون»', hu.page('IMP.res.unit') === 'mil' && hu.text('impBody').includes('از عنوان ستون') && hu.page('IMP.res.rows[0].x') === 45.72);
    await read(hu, file('kicad.csv', fixture('kicad.csv')));
    hu.page("impSetOpt('unit', 'inch')");
    const w = hu.text('impBody');
    report('C10 choosing inches for a file of millimetres makes the parts 2286 mm apart: the preview warns that it is larger than the gantry\'s soft travel (640 × 480 mm, from the status) and asks whether the unit is right', hu.page('IMP.res.rows[0].x') === 1148.08 && hu.page('IMP.res.extent.w') === 2286 && w.includes('از کورس نرم گانتری') && w.includes('واحد درست انتخاب شده؟') && w.includes('۶۴۰ × ۴۸۰'));
    hu.page("impSetOpt('unit', 'auto')");
    report('C10 and choosing «auto» again goes back to the file\'s own (no unit named: mm, assumed), and the warning goes', hu.page('IMP.res.unit') === 'mm' && hu.page('IMP.res.unitSource') === 'default' && !hu.text('impBody').includes('از کورس نرم گانتری'));
    hu.off();
    // the soft travel is 640 x 480 (X 20..660, Y 20..500): a board too long in ONE direction is flagged, one exactly the size of the travel is not
    const ex = async (name, text) => { const hx = await open(); await read(hx, file(name, text)); const t = hx.text('impBody'); hx.off(); return t; };
    const tY = await ex('long-y.csv', 'Ref,X,Y\nR1,10,0\nR2,20,600\n');
    const tX = await ex('long-x.csv', 'Ref,X,Y\nR1,0,10\nR2,700,20\n');
    const tOk = await ex('fits.csv', 'Ref,X,Y\nR1,0,10\nR2,640,490\n');
    const tBig = await ex('big-y.csv', 'Ref,X,Y\nR1,0,10\nR2,10,491\n');
    report('C10 a board too long in Y ONLY (600 mm against 480) is flagged against the gantry\'s soft travel, a board too long in X only (700 against 640) is flagged, one exactly the size of the travel (640 × 480) is NOT, and one a millimetre over in Y is',
      tY.includes('از کورس نرم گانتری') && tX.includes('از کورس نرم گانتری') && !tOk.includes('از کورس نرم گانتری') && tBig.includes('از کورس نرم گانتری'), [tY.includes('کورس'), tX.includes('کورس'), tOk.includes('کورس'), tBig.includes('کورس')].join());
    const hl = await open();
    await read(hl, file('kicad.csv', fixture('kicad.csv')));
    hl.page("impSetOpt('unit', 'mil')");
    const unitSel = /impSetOpt\('unit', this\.value\)">([\s\S]*?)<\/select>/.exec(hl.markup('impBody'));
    const autoLbl = unitSel && /<option value="auto"[^>]*>([^<]*)<\/option>/.exec(unitSel[1]);
    report('C10 the «auto» entry of the unit list says what AUTO would choose (میلی‌متر, assumed), not what the operator has chosen (mil): the list shows mil as the selected one and auto still says mm', !!autoLbl && autoLbl[1].includes('میلی‌متر') && !autoLbl[1].includes('mil') && /<option value="mil" selected>/.test(unitSel[1]) && !/<option value="auto" selected>/.test(unitSel[1]), autoLbl && autoLbl[1]);
    await read(hl, file('semi.csv', fixture('semicolon-comma-decimal.csv')));
    hl.page("impSetOpt('decimal', 'dot')");
    const dSel = /impSetOpt\('delimiter', this\.value\)">([\s\S]*?)<\/select>/.exec(hl.markup('impBody'));
    const cSel = /impSetOpt\('decimal', this\.value\)">([\s\S]*?)<\/select>/.exec(hl.markup('impBody'));
    const dAuto = dSel && /<option value="auto"[^>]*>([^<]*)<\/option>/.exec(dSel[1]);
    const cAuto = cSel && /<option value="auto"[^>]*>([^<]*)<\/option>/.exec(cSel[1]);
    report('C10 ... likewise, with the decimal mark forced to dot, the decimal mark\'s «auto» still says comma (from the file\'s numbers) and the delimiter\'s «auto» says semicolon', !!dAuto && dAuto[1].includes('نقطه‌ویرگول') && !!cAuto && cAuto[1].includes('ویرگول') && !cAuto[1].includes('نقطه') && !cAuto[1].includes('نقطه (۱۲'), [dAuto && dAuto[1], cAuto && cAuto[1]].join(' | '));
    hl.page("impSetOpt('decimal', 'auto')");
    hl.page("impSetOpt('delimiter', ',')");
    const dSel2 = /impSetOpt\('delimiter', this\.value\)">([\s\S]*?)<\/select>/.exec(hl.markup('impBody'));
    const dAuto2 = dSel2 && /<option value="auto"[^>]*>([^<]*)<\/option>/.exec(dSel2[1]);
    report('C10 ... and with the delimiter forced to comma the delimiter\'s «auto» still says what the file is (semicolon), the selected entry is the comma', !!dAuto2 && dAuto2[1].includes('نقطه‌ویرگول') && /<option value=","[^>]* selected>/.test(dSel2[1]), dAuto2 && dAuto2[1]);
    hl.off();
    hu.page("impSetOpt('unit', 'bogus')");
    report('C10 a unit that is not one is treated as auto (the parser ignores it), and an option name that is not one is ignored', hu.page('IMP.res.unitSource') === 'default' && (hu.page("impSetOpt('nonsense', 'x'); IMP.opts.nonsense === undefined")));
    const hs = await open();
    await read(hs, file('kicad.csv', fixture('kicad.csv')));
    hs.page("impSetOpt('unit', 'mil')");
    report('C10 reading a millimetre file as mil makes the parts a few millimetres across: the preview warns that the board is only about 2 mm wide and asks about the unit', hs.text('impBody').includes('ابعاد قطعه‌ها فقط') && hs.text('impBody').includes('واحد درست انتخاب شده؟'));
    hs.off(); hu.off();

    // delimiter and decimal
    const hd = await open();
    await read(hd, file('semi.csv', fixture('semicolon-comma-decimal.csv')));
    report('C10 a semicolon file with decimal commas is detected (delimiter «;» automatic, decimal comma from the file\'s numbers) and read right', hd.page('IMP.res.delimiter') === ';' && hd.page('IMP.res.decimal') === 'comma' && hd.page('IMP.res.rows[0].x') === 45.2 && hd.text('impBody').includes('نقطه‌ویرگول') && hd.text('impBody').includes('ویرگول (از اعداد فایل)'));
    hd.page("impSetOpt('decimal', 'dot')");
    report('C10 forcing the decimal mark to dot refuses those rows and the import needs nothing less than a correct choice (no row would come in)', hd.page('IMP.res.ok') === false && hd.page('IMP.res.errors.length') === 3 && /id="impApplyBtn"[^>]*disabled/.test(hd.markup('impBody')));
    hd.page("impSetOpt('decimal', 'auto')");
    hd.page("impSetMap('x', 4)");
    hd.page("impSetOpt('delimiter', ',')");
    report('C10 choosing another delimiter forgets the column corrections made for the old one (they would mean other columns now)', hd.page('Object.keys(IMP.opts.mapping).length') === 0 && hd.page('IMP.res.delimiter') === ',');
    hd.off();
    // a tab file and a KiCad .pos file
    const ht = await open();
    await read(ht, file('x.tsv', fixture('tab.tsv')));
    report('C10 a tab file is detected', ht.page('IMP.res.delimiter') === '\t' && ht.page('IMP.res.rows.length') === 3 && ht.text('impBody').includes('تب (Tab)'));
    await read(ht, file('board.pos', fixture('kicad.pos')));
    report('C10 a KiCad .pos file (columns lined up with spaces, its header a comment, «## Unit = mm» in its preface) is read with white space as the delimiter, the unit «از توضیح فایل» and its end-of-file comment counted and said', ht.page('IMP.res.delimiter') === ' ' && ht.page('IMP.res.unitSource') === 'comment' && ht.page('IMP.res.rows.length') === 6 && ht.text('impBody').includes('از توضیح فایل') && ht.text('impBody').includes('۱ سطر توضیح (با # شروع می‌شد) نادیده گرفته شد') && ht.text('impBody').includes('سطر عنوان: خط ۵ (۴ سطر مقدمهٔ قبل از آن نادیده گرفته شد)'));
    ht.off();
    // a duplicate-name warning and nothing else wrong
    const hx = await open();
    await read(hx, file('dup.csv', 'Ref,PosX,PosY\nR1,1,2\nR1,3,4\n'));
    report('C10 the same name twice is a warning (both rows come in) and the import is NOT blocked by it', hx.markup('impBody').includes('id="impDups"') && !/id="impApplyBtn"[^>]*disabled/.test(hx.markup('impBody')) && hx.text('impBody').includes('بررسی اجرا نام تکراری را رد می‌کند'));
    hx.off();
  }

  // ---------- C11. a file with no usable row, an empty file, a binary file: refused in Persian, nothing changes
  {
    const h = await open();
    const w0 = world(h), c0 = JSON.stringify(compsNow(h));
    for (const [name, text] of [['empty.csv', ''], ['blank.csv', '  \n \n'], ['binary.bin', '\u0000\u0001\u0002\ufffd\ufffd'], ['header-only.csv', 'Ref,PosX,PosY\n'], ['all-bad.csv', 'Ref,PosX,PosY\nR1,a,b\n']]) {
      await read(h, file(name, text));
      const m = h.markup('impBody');
      snap(h, 'C11 ' + name);
      const ok = await h.page('impApply()');
      report(`C11 ${name}: the preview refuses in Persian (⛔), the button is off, a press imports nothing, and the job is exactly as it was`, h.text('impBody').includes('⛔') && /id="impApplyBtn"[^>]*disabled/.test(m) && ok === false && world(h) === w0 && JSON.stringify(compsNow(h)) === c0 && h.confirms.length === 0 && cardShown(h));
    }
    report('C11 not one job write was made, only the job\'s reads were, and no error was raised', posts(h).length === 0 && jobReqs(h).every(r => r.method === 'GET') && h.errors.length === 0, errText(h));
    h.off();
  }

  // ---------- C12. the page with no job at all: the first import is saved by the autosave with base = none
  {
    const h = await open(null);
    await read(h, file('first.csv', CSV_NEW));
    report('C12 with nothing on the page and nothing on the server the preview says the list is empty and there is no earlier version (not that a previous version stays), and an import needs no question', part(h, 'impHist') === EMPTY + '' && !h.text('impBody').includes('نسخهٔ قبلی در تاریخچه می‌ماند'), part(h, 'impHist'));
    await h.page('impApply()');
    await h.advance(3600);
    report('C12 the autosave writes it with base=none (the page saw no file) and nothing else is sent', h.confirms.length === 0 && saves(h).length === 1 && saves(h)[0].query.base === 'none' && bodyOf(saves(h)[0]).components.length === 2 && bodyOf(saves(h)[0]).board_origin === null && bodyOf(saves(h)[0]).name === 'first.csv');
    h.off();
  }

  // ---------- C13. (d) the whole session: every request was a job route or a background read, and only the job's autosave wrote
  {
    // The server's own list of what a run does not refuse (read-only routes) is read out of its text: a request outside it, and outside the page's own status reads, would be a command.
    const ro = (/\$readOnly = @\(([^)]*)\)/.exec(serverText) || [0, ''])[1];
    const readOnly = [...ro.matchAll(/"(\/api\/[^"]+)"/g)].map(m => m[1]);
    const okReq = r => {
      if (r.origin === 'localhost:8080') {
        if (r.method === 'POST') return r.path === '/api/job/save' || r.path === '/api/production/stats';
        return r.method === 'GET' && (readOnly.includes(r.path) || r.path === '/api/status' || r.path === '/api/run/status');
      }
      return r.method === 'GET' && (r.origin === 'localhost:8082' || r.origin === 'localhost:8083');   // the camera service's and the journal service's own background reads
    };
    const bad = [];
    let n = 0;
    for (const h of allSessions) for (const r of h.requests) { n++; if (!okReq(r)) bad.push(r.method + ' ' + r.origin + r.path); }
    report(`C13 (d) the server's read-only list was read out of webui-server.ps1 (${readOnly.length} routes, among them the job's two reads)`, readOnly.length >= 8 && readOnly.includes('/api/job/load') && readOnly.includes('/api/jobs/list'));
    report(`C13 (d) in the ${allSessions.length} pages and ${n} requests of this whole test, every request was a read the server allows during a run, a status read, or the job's own autosave (POST /api/job/save): no datagram, no motion, no feeder, no calibration, no head, no pump, no valve`, allSessions.length >= 20 && bad.length === 0, bad.slice(0, 5).join(', '));
    const wrote = uniq(allSessions.flatMap(h => h.requests.filter(r => r.method === 'POST').map(r => r.path)));
    report('C13 (d) the only POSTs of the whole session: ' + wrote.join(', ') + ' (the job\'s autosave, and the page\'s own read of the production counters, which the server lists as read-only)', same(wrote.sort(), ['/api/job/save', '/api/production/stats']));
    const saveKinds = uniq(allSessions.flatMap(h => h.requests.filter(r => r.path === '/api/job/save').map(r => r.query.kind)));
    report('C13 (c) every write the import led to was an autosave (kind=auto), never an explicit save or a named job', same(saveKinds, ['auto']) && !allSessions.some(h => h.requests.some(r => r.path === '/api/jobs/save' || r.path === '/api/jobs/load' || r.query.force === '1')));
    // every control the card drew calls one of its own functions
    const calls = uniq(seen.concat(allSessions.map(h => ['m', h.markup('impBody')])).flatMap(([, t]) => [...String(t).matchAll(/on(?:click|change)="([A-Za-z]+)\(/g)].map(m => m[1])));
    report('C13 (d) every button and choice the preview drew calls an imp... function and nothing else: ' + calls.join(', '), calls.every(n => /^imp[A-Z]/.test(n)) && calls.length >= 4);
    report('C13 no page raised an uncaught error or reloaded itself', allSessions.every(h => h.errors.length === 0), allSessions.map(h => errText(h)).filter(Boolean).slice(0, 2).join(' | '));
  }
} finally {
  for (const h of allSessions) h.off();
}

// ============================== D. everything shown is Persian ==============================
{
  const bodies = allSessions.flatMap(h => [h.text('impBody'), h.page('IMP.msg')]).filter(t => t !== '');
  const all = shown.concat(seen).concat(bodies.map(t => ['page', t]));
  const bad = all.filter(([, t]) => BAD_WORDS.test(t.replace(/NaN/g, '')) && /undefined|\[object|null|NaN/.test(t));
  report(`D: all ${all.length} texts the preview and the parser showed in this test say nothing undefined, NaN, null or [object]`, all.length > 50 && bad.length === 0, bad.slice(0, 3).map(([k, t]) => k + ': ' + t.slice(0, 80)).join(' | '));
  report('D: and the preview always has Persian in it (the fixtures\' own names and the CAD file\'s words aside)', seen.every(([k, t]) => PERSIAN.test(t)), seen.filter(([k, t]) => !PERSIAN.test(t)).map(([k]) => k).join(','));
}
done();
