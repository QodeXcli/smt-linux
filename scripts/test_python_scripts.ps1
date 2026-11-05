# Runs the script-style Python tests of scripts/ that need no image library: test_evidence_archive.py, test_journal_service.py and test_journal_store.py
# (combined review fix, report item r1-69, docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: tests").
#
# WHY. run_ps_tests.ps1 discovers only .ps1 and .mjs files, and the seven test_*.py files of scripts/ were run by no job. test_journal_store.py alone holds more than 3000 lines of
# checks of the journal, among them the check that every literal refusal of webui-server.ps1 is classified. The four that need numpy and OpenCV are in
# scripts/test_python_vision.ps1, because those two packages have to be installed (scripts/requirements-tests.txt) and these three do not need them.
#
# WHAT IT RUNS. From the repository root, for each file:   python3 -I scripts/<file>.py     (the way each file says it is run).
# WHAT COUNTS AS A PASS. For each file: exit code 0, at least one PASS line, no FAIL line, and no SKIP line. test_journal_store.py prints SKIP when openpyxl, the independent
# reader of its workbooks, is not installed: this wrapper checks for openpyxl first and fails with the pip command if it is missing, so that a SKIP cannot pass quietly.
# A Python that cannot be found, or that does not run, is a FAIL. A file that fails does not stop the others from running.
#
# WHAT IT OPENS. test_journal_service.py starts scripts/journal_service.py on an ephemeral port of 127.0.0.1 and nothing else; the others open nothing. Nothing is sent to any
# machine address and nothing is run against hardware. The tests write to their own temporary folders and remove them.
#
#   pwsh -NoProfile -File scripts/test_python_scripts.ps1                                  (CI)
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_python_scripts.ps1  (the machine PC, 5.1)
#
# This file is written to run under pwsh 7 and under Windows PowerShell 5.1. It has been run under pwsh 7.4 on Linux (2026-11-05); it has not been run under 5.1.
#
# WARNING None of this is a safety function. A green run says that the journal store, its service and the evidence archive do what their tests say on the inputs the tests
# give. It says nothing about the machine. The standing residuals are unchanged (docs/SAFETY-RESIDUALS.md): the E-stop is single-channel and needs a person, and nothing stops
# this machine automatically except software that may itself have failed; there is no external device monitoring and no guard interlock; no controller or drive enforces a
# travel limit; Y1/Y2 racking is undetected; the vendor boards acknowledge nothing.

$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'lib/py_tests.ps1')

$found = Find-TestPython
if ($null -eq $found) {
    "FAIL no Python 3.8 or later found to run the script tests with (tried python3, python and C:\Python314\python.exe)"
    exit 1
}
$python = $found.path
"python: $python (version " + $found.version + ")"

$missing = @(Get-MissingPyModules $python @('openpyxl'))
if ($missing.Count -gt 0) {
    "FAIL this python cannot import: " + ($missing -join ', ') + ". Install what the tests read with:  " + $python + " -m pip install -r scripts/requirements-tests.txt"
    exit 1
}

$files = @('test_evidence_archive.py', 'test_journal_service.py', 'test_journal_store.py')
$failed = $false
foreach ($f in $files) {
    "---- scripts/$f"
    $r = Invoke-PyScript $python (Join-Path (Join-Path $root 'scripts') $f) @()
    foreach ($line in $r.lines) { "    $line" }
    $problem = Get-PyScriptProblem $r $f
    if ($problem) {
        "FAIL $problem"
        $failed = $true
    } else {
        "OK scripts/$f (" + $r.passes + " PASS lines)"
    }
}

if ($failed) { exit 1 }
"OK " + $files.Count + " script-style Python tests passed (scripts/test_evidence_archive.py, test_journal_service.py, test_journal_store.py)"
exit 0
