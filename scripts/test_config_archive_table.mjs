// Offline test that the daily configuration archive and the file table of docs/CYCLE-DATA.md say the same thing (H2, 2026-11-11).
//
//   node scripts/test_config_archive_table.mjs
//
// Why this is a node test and not only a check in scripts/test_journal_store.py: the Python suites are run by hand (they are not in
// scripts/run_ps_tests.ps1 or in CI), and the question «is a position file in the backup?» must be asked on every run. Nothing here runs the backup;
// it reads TEXT: the table under «## Files» in docs/CYCLE-DATA.md, and CONFIG_FILES, CONFIG_TREES, CONFIG_RECORDS_DIR and CONFIG_TREE_POSITION_LEAVES
// in journal_store.py. scripts/test_journal_store.py runs the backup itself and proves what it does with these lists.
//
// Both directions:
//   1  every path the table lists is in the archive (a file is in CONFIG_FILES, a folder, written with a trailing /, is in CONFIG_TREES);
//   2  every position-bearing file this project writes is in the table AND in the archive (the list below is the project's, written out, so a
//      file that is dropped from the table or from the archive fails here, and a NEW one is added here on purpose);
//   3  every entry of CONFIG_FILES is accounted for: it is in the table, it is the .bak of one that is, or it is on the short list of files that
//      are archived and are not positions, with the reason. An entry added to the archive with no decision about the table fails.
//
// WARNING Nothing here is a safety function. A green run says the two documents of what is in the backup agree; it says nothing about whether
// the backup can be read back on the day the disk fails, and it cannot say that a saved position is RIGHT. The standing residuals are
// unchanged: a single-channel E-stop that needs a person, and it is the only stop known to reach all three controllers; no external device
// monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in the PowerShell host); racking
// (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.
// Not verified here: a real backup, a real disk, and anything on the machine.
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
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

// What the project writes that is a saved position (or the only full record of a measured one), and where each is kept in the backup. A file is a path;
// a folder ends in /. frame-checks.json is the measured homing repeatability series, not a position, and is here because the table lists it and the
// archive carries it (P1).
const POSITION_FILES = ['machine-state.json', 'nozzle-calibration.json', 'feeders.json', 'cycle.json', 'job.json', 'frame-checks.json'];
const POSITION_FOLDERS = ['jobs/', 'data-history/'];
// Archived and NOT in the table, each with why. A new entry here is a decision someone took, not a way to quiet the test.
const ARCHIVED_NOT_IN_TABLE = {
  'production-log.jsonl': 'the production log (a record of what was placed, not a position)',
  'production-counters.json': 'the production counters',
  'vision-cal/active.json': 'which vision calibration record is in use (the records themselves are the vision-cal/records folder, archived whole)',
};

// A checkout with CRLF line endings (a Windows git with autocrlf) must read the same: both texts are taken with LF.
const doc = readFileSync(join(root, 'docs', 'CYCLE-DATA.md'), 'utf8').replace(/^﻿/, '').replace(/\r\n/g, '\n');
const py = readFileSync(join(root, 'journal_store.py'), 'utf8').replace(/^﻿/, '').replace(/\r\n/g, '\n');

// ---- the table: the first table under «## Files», the code spans of its first column ----
const afterFiles = doc.split('\n## Files\n')[1];
report('docs/CYCLE-DATA.md has a «## Files» section', typeof afterFiles === 'string');
const section = (afterFiles || '').split('\n## ')[0].split('\n### ')[0];
const tablePaths = [];
for (const row of section.split('\n')) {
  if (!row.startsWith('| `')) continue;
  const first = row.split('|')[1] || '';
  for (const m of first.matchAll(/`([^`]+)`/g)) tablePaths.push(m[1]);
}
report('the table lists its files (found: ' + tablePaths.join(', ') + ')', tablePaths.length >= 8 && new Set(tablePaths).size === tablePaths.length);

// ---- the archive: the lists of journal_store.py, read as text ----
function tuple(name) {
  const m = py.match(new RegExp('^' + name + ' = \\(([^)]*)\\)', 'm'));
  if (!m) return null;
  return [...m[1].matchAll(/"([^"]*)"/g)].map(x => x[1]);
}
function scalar(name) {
  const m = py.match(new RegExp('^' + name + ' = "([^"]*)"', 'm'));
  return m ? m[1] : null;
}
const configFiles = tuple('CONFIG_FILES');
const configTrees = tuple('CONFIG_TREES');
const leaves = tuple('CONFIG_TREE_POSITION_LEAVES');
const recordsDir = scalar('CONFIG_RECORDS_DIR');
report('journal_store.py: CONFIG_FILES, CONFIG_TREES, CONFIG_TREE_POSITION_LEAVES and CONFIG_RECORDS_DIR are found as text',
  Array.isArray(configFiles) && configFiles.length >= 10 && Array.isArray(configTrees) && Array.isArray(leaves) && recordsDir === 'vision-cal/records',
  JSON.stringify([configFiles && configFiles.length, configTrees, leaves, recordsDir]));
const files = configFiles || [];
const trees = (configTrees || []).map(t => t + '/');

// ---- 1  every path of the table is archived ----
const notArchived = tablePaths.filter(p => (p.endsWith('/') ? !trees.includes(p) : !files.includes(p)));
report('every path in the table is in the archive: a file in CONFIG_FILES, a folder (trailing /) in CONFIG_TREES', notArchived.length === 0, notArchived.join(', '));

// ---- 2  every position-bearing file and folder is in the table and in the archive ----
const notInTable = [...POSITION_FILES, ...POSITION_FOLDERS].filter(p => !tablePaths.includes(p));
report('every position file and folder the project writes is in the table (' + [...POSITION_FILES, ...POSITION_FOLDERS].join(', ') + ')', notInTable.length === 0, notInTable.join(', '));
const notInArchive = [...POSITION_FILES.filter(p => !files.includes(p)), ...POSITION_FOLDERS.filter(p => !trees.includes(p))];
report('... and in the archive', notInArchive.length === 0, notInArchive.join(', '));
report('the archive\'s folders are exactly jobs/ and data-history/ (a third folder is a decision to take here and in the table)',
  JSON.stringify(trees) === JSON.stringify(POSITION_FOLDERS), JSON.stringify(trees));
report('the three files whose versions the cap keeps first (CONFIG_TREE_POSITION_LEAVES) are position files in the table and in the archive',
  Array.isArray(leaves) && leaves.length === 3 && leaves.every(l => POSITION_FILES.includes(l) && tablePaths.includes(l) && files.includes(l)), JSON.stringify(leaves));

// ---- 3  every CONFIG_FILES entry is accounted for ----
const unaccounted = files.filter(f => {
  if (tablePaths.includes(f) || Object.prototype.hasOwnProperty.call(ARCHIVED_NOT_IN_TABLE, f)) return false;
  if (f.endsWith('.bak')) {
    const base = f.slice(0, -'.bak'.length);
    return !(tablePaths.includes(base) || Object.prototype.hasOwnProperty.call(ARCHIVED_NOT_IN_TABLE, base));
  }
  return true;
});
report('every entry of CONFIG_FILES is in the table, is the .bak of one that is, or is on the short list of archived non-positions', unaccounted.length === 0, unaccounted.join(', '));
const staleExempt = Object.keys(ARCHIVED_NOT_IN_TABLE).filter(f => !files.includes(f));
report('... and nothing on that short list is a file the archive no longer carries', staleExempt.length === 0, staleExempt.join(', '));

// ---- the document says what the test reads ----
report('the table says the daily archive carries every file in it, and that the test reads the table',
  /carries every file in this table/.test(section) && /scripts\/test_journal_store\.py/.test(section) && /scripts\/test_config_archive_table\.mjs/.test(section));

done();
