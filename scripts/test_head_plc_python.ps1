# Runs the Python unittest tests of head-plc/ (docs/HEAD-BACKEND.md section 9.3; head-backend design step S2; widened by combined review fix r1-69, 2026-11-05).
#
# WHAT IT RUNS. From the repository root, one unittest discovery per folder:
#     python3 -I -m unittest discover -s head-plc/host   -p "test_*.py" -v
#     python3 -I -m unittest discover -s head-plc/tools  -p "test_*.py" -v
#     python3 -I -m unittest discover -s head-plc/ladder -p "test_*.py" -v
# -I puts neither the script's folder nor the working folder on sys.path, so every test file puts its own folder there.
# run_ps_tests.ps1 discovers only .ps1 and .mjs files, which is why the Python tests are run from here.
#
# WHAT CHANGED (r1-69). It ran head-plc/host with the pattern test_head_*.py only. The files of that folder that do not start with test_head_ (test_mock_plc.py,
# test_plc_link.py), the whole of head-plc/tools (test_plc_bench.py, test_plc_probe.py) and head-plc/ladder (test_gen_axis_blocks.py) ran in no job. The script-style tests of
# scripts/*.py are run by scripts/test_python_scripts.ps1 and scripts/test_python_vision.ps1, which share scripts/lib/py_tests.ps1 with this one.
#
# WHAT COUNTS AS A PASS. For each folder: unittest exits 0, reports at least one test ("Ran N tests", N >= 1), and reports no skipped test. A folder that fails does not
# stop the others from running, so one run shows every folder that failed. A Python that cannot be found, or that does not run, is a FAIL: a test that does not run must
# not pass. Python is looked for as python3, then python, then C:\Python314\python.exe (the order the other tests that call Python use), and the first one that runs and
# is 3.8 or later is used. These three folders need the standard library only; scripts/requirements-tests.txt is for the vision tests.
#
# WHAT IT OPENS. The Python tests open sockets on 127.0.0.1 only, and start head-plc/host/mock_plc_serve.py, which binds 127.0.0.1 only. Nothing is sent to any machine
# address, nothing is written to a PLC, and nothing is run against hardware.
#
#   pwsh -NoProfile -File scripts/test_head_plc_python.ps1                                  (CI)
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_head_plc_python.ps1  (the machine PC, 5.1)
#
# This file is written to run under pwsh 7 and under Windows PowerShell 5.1. It has been run under pwsh 7.4 on Linux (2026-11-05); it has not been run under 5.1.
#
# WARNING None of this is a safety function. A green run says that the host code matches the mock of the head PLC contract,
# as it is written. It says nothing about the head board, its wiring, or the stop path on the machine. The standing
# residuals are unchanged (docs/SAFETY-RESIDUALS.md, 2026-11-03, step S2): the E-stop is single-channel and needs a person,
# and nothing stops this machine automatically except software that may itself have failed; there is no external device
# monitoring and no guard interlock; no controller or drive enforces a travel limit; Y1/Y2 racking is undetected; the vendor
# boards acknowledge nothing; the head leg of every software stop reaches no device today.

$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'lib/py_tests.ps1')
$headDir = Join-Path $root 'head-plc'

# ------------------------------------- which Python -------------------------------------
$found = Find-TestPython
if ($null -eq $found) {
    "FAIL no Python 3.8 or later found to run the head-plc tests with (tried python3, python and C:\Python314\python.exe)"
    exit 1
}
$python = $found.path
"python: $python (version " + $found.version + ")"

# ------------------------------------- the tests -------------------------------------
$folders = @('host', 'tools', 'ladder')
$failed = $false
$total = 0
foreach ($f in $folders) {
    $dir = Join-Path $headDir $f
    "---- head-plc/$f (test_*.py)"
    $r = Invoke-PyUnittest $python $dir 'test_*.py'
    foreach ($line in $r.lines) { "    $line" }
    $problem = Get-PyUnittestProblem $r "head-plc/$f"
    if ($problem) {
        "FAIL $problem"
        $failed = $true
    } else {
        "OK $($r.ran) Python tests under head-plc/$f"
        $total = $total + $r.ran
    }
}

# ------------------------------------- the verdict -------------------------------------
if ($failed) { exit 1 }
"OK $total Python tests under head-plc/host, head-plc/tools and head-plc/ladder (test_*.py) passed"
exit 0
