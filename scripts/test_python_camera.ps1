# Runs scripts/test_camera_v2.py, the script-style Python test of the camera service (combined review fix, report item r1-69, docs/SAFETY-RESIDUALS.md, 2026-11-05,
# "combined review fixes: tests").
#
# WHY A WRAPPER OF ITS OWN. run_ps_tests.ps1 discovers only .ps1 and .mjs files, and the seven test_*.py files of scripts/ were run by no job. This one took 242 s where it was
# measured, alone, on the machine this fix was written on: 340 PASS lines, almost all of that time its own. A file that long shares neither a time limit nor a failure with the
# three that take a minute (scripts/test_python_vision.ps1), and the runner gives the longest few tests a limit of 600 s, not 300 s (run_ps_tests.ps1 -SlowTimeoutSec).
#
# WHAT IT NEEDS. numpy and cv2, installed with:  python3 -m pip install -r scripts/requirements-tests.txt  (CI does that before the shards start). If either cannot be
# imported this wrapper FAILS and prints that command: a test that cannot run must not pass, and must not be mistaken for a product failure.
#
# WHAT IT RUNS. From the repository root:   python3 -I scripts/test_camera_v2.py   (the way the file says it is run). Only the camera SDK is stubbed in that file; cv2 and
# numpy are real.
# WHAT COUNTS AS A PASS. Exit code 0, at least one PASS line, no FAIL line, and no SKIP line.
#
# WHAT IT OPENS. The test drives camera_service's own worker against a stub of the camera SDK and synthetic images; it opens no camera. Nothing is sent to any machine address
# and nothing is run against hardware.
#
# NOT RUN HERE. The file says to run it both ways, with the project's OpenCV 4.x python as well as with the one that is installed. CI has the 5.x one only
# (scripts/requirements-tests.txt); the 4.x run is by hand on the machine PC.
#
#   pwsh -NoProfile -File scripts/test_python_camera.ps1                                  (CI)
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_python_camera.ps1  (the machine PC, 5.1)
#
# This file is written to run under pwsh 7 and under Windows PowerShell 5.1. It has been run under pwsh 7.4 on Linux (2026-11-05); it has not been run under 5.1.
#
# WARNING None of this is a safety function. A green run says that the camera service does what its tests say against a stub of the SDK. It says nothing about the camera, the
# lens, the calibration or the machine. The standing residuals are unchanged (docs/SAFETY-RESIDUALS.md): the E-stop is single-channel and needs a person, and nothing stops
# this machine automatically except software that may itself have failed; there is no external device monitoring and no guard interlock; no controller or drive enforces a
# travel limit; Y1/Y2 racking is undetected; the vendor boards acknowledge nothing.

$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'lib/py_tests.ps1')

$found = Find-TestPython
if ($null -eq $found) {
    "FAIL no Python 3.8 or later found to run the camera test with (tried python3, python and C:\Python314\python.exe)"
    exit 1
}
$python = $found.path
"python: $python (version " + $found.version + ")"

$missing = @(Get-MissingPyModules $python @('numpy', 'cv2'))
if ($missing.Count -gt 0) {
    "FAIL this python cannot import: " + ($missing -join ', ') + ". Install what the tests read with:  " + $python + " -m pip install -r scripts/requirements-tests.txt"
    exit 1
}

$files = @('test_camera_v2.py')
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
"OK scripts/test_camera_v2.py passed"
exit 0
