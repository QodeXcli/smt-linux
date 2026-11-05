# Runs the script-style Python tests of scripts/ that import numpy and OpenCV (cv2): test_focus_metric.py, test_tip_select.py and test_vision_core.py
# (combined review fix, report item r1-69, docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: tests").
# The fourth file that needs them, test_camera_v2.py, is in scripts/test_python_camera.ps1: it alone took 242 s where it was measured, so it has a wrapper (and a time limit) of its own.
#
# WHY. run_ps_tests.ps1 discovers only .ps1 and .mjs files, and the seven test_*.py files of scripts/ were run by no job. These are the tests of vision_core.py, the code that
# turns a camera image into a position the machine is asked to move to. A test of it that no job runs protects nothing.
#
# WHAT IT NEEDS. numpy and cv2, installed with:  python3 -m pip install -r scripts/requirements-tests.txt  (CI does that before the shards start). If either cannot be
# imported this wrapper FAILS and prints that command: a test that cannot run must not pass, and must not be mistaken for a product failure.
#
# WHAT IT RUNS. From the repository root, for each file:   python3 -I scripts/<file>.py   (the way each file says it is run). test_focus_metric.py is run with --mutants as
# well: that is its own check that its tests fail when the module is broken on purpose, one defect at a time, and it exits non-zero when a mutant survives.
# WHAT COUNTS AS A PASS. For each file: exit code 0, at least one PASS (or "ok") line, no FAIL line, and no SKIP line. A file that fails does not stop the others from running.
#
# WHAT IT OPENS. Nothing: these tests read synthetic images they draw themselves. Nothing is sent to any address and nothing is run against hardware.
#
# NOT RUN HERE. test_camera_v2.py and test_vision_core.py say to run them both ways, with the project's OpenCV 4.x python as well as with the one that is installed. CI
# has the 5.x one only (scripts/requirements-tests.txt); the 4.x run is by hand on the machine PC.
#
#   pwsh -NoProfile -File scripts/test_python_vision.ps1                                  (CI)
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_python_vision.ps1  (the machine PC, 5.1)
#
# This file is written to run under pwsh 7 and under Windows PowerShell 5.1. It has been run under pwsh 7.4 on Linux (2026-11-05); it has not been run under 5.1.
#
# WARNING None of this is a safety function. A green run says that vision_core does what its tests say on synthetic scenes. It says nothing about the camera, the lens, the
# calibration or the machine. The standing residuals are unchanged (docs/SAFETY-RESIDUALS.md): the E-stop is single-channel and needs a person, and nothing stops this machine
# automatically except software that may itself have failed; there is no external device monitoring and no guard interlock; no controller or drive enforces a travel limit;
# Y1/Y2 racking is undetected; the vendor boards acknowledge nothing.

$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'lib/py_tests.ps1')

$found = Find-TestPython
if ($null -eq $found) {
    "FAIL no Python 3.8 or later found to run the vision tests with (tried python3, python and C:\Python314\python.exe)"
    exit 1
}
$python = $found.path
"python: $python (version " + $found.version + ")"

$missing = @(Get-MissingPyModules $python @('numpy', 'cv2'))
if ($missing.Count -gt 0) {
    "FAIL this python cannot import: " + ($missing -join ', ') + ". Install what the tests read with:  " + $python + " -m pip install -r scripts/requirements-tests.txt"
    exit 1
}

$files = @('test_focus_metric.py', 'test_tip_select.py', 'test_vision_core.py')
$failed = $false
foreach ($f in $files) {
    $extra = @()
    if ($f -eq 'test_focus_metric.py') { $extra = @('--mutants') }
    "---- scripts/$f " + ($extra -join ' ')
    $r = Invoke-PyScript $python (Join-Path (Join-Path $root 'scripts') $f) $extra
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
"OK " + $files.Count + " script-style Python tests passed (scripts/test_focus_metric.py, test_tip_select.py, test_vision_core.py)"
exit 0
