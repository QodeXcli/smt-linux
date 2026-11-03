# Runs the Python tests of head-plc/host (docs/HEAD-BACKEND.md section 9.3; head-backend design step S2).
#
# WHAT IT RUNS. From the repository root:
#     python3 -I -m unittest discover -s head-plc/host -p "test_head_*.py" -v
# -I puts neither the script's folder nor the working folder on sys.path, so every test file puts its own folder there.
# run_ps_tests.ps1 discovers only .ps1 and .mjs files, which is why the Python tests are run from here.
#
# WHAT COUNTS AS A PASS. unittest exits 0, reports at least one test ("Ran N tests", N >= 1), and reports no skipped test.
# A Python that cannot be found, or that does not run, is a FAIL: a test that does not run must not pass. Python is looked
# for as python3, then python, then C:\Python314\python.exe (the order the other tests that call Python use), and the first
# one that runs and is 3.8 or later is used.
#
# WHAT IT OPENS. The Python tests open sockets on 127.0.0.1 only, and start head-plc/host/mock_plc_serve.py, which binds
# 127.0.0.1 only. Nothing is sent to any machine address, nothing is written to a PLC, and nothing is run against hardware.
#
#   pwsh -NoProfile -File scripts/test_head_plc_python.ps1                                  (CI)
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_head_plc_python.ps1  (the machine PC, 5.1)
#
# This file is written to run under pwsh 7 and under Windows PowerShell 5.1. It has been checked by reading only: no
# PowerShell was available where it was written, so it has not been run on either.
#
# WARNING None of this is a safety function. A green run says that the host code matches the mock of the head PLC contract,
# as it is written. It says nothing about the head board, its wiring, or the stop path on the machine. The standing
# residuals are unchanged (docs/SAFETY-RESIDUALS.md, 2026-11-03, step S2): the E-stop is single-channel and needs a person,
# and nothing stops this machine automatically except software that may itself have failed; there is no external device
# monitoring and no guard interlock; no controller or drive enforces a travel limit; Y1/Y2 racking is undetected; the vendor
# boards acknowledge nothing; the head leg of every software stop reaches no device today.

$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
$hostDir = Join-Path (Join-Path $root 'head-plc') 'host'

# ------------------------------------- which Python -------------------------------------
$python = $null
$pyVersion = ''
foreach ($candidate in @('python3', 'python', 'C:\Python314\python.exe')) {
    $cmd = Get-Command $candidate -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $cmd) { continue }
    # one line: the version number, then 1000 * major + minor. No double quote in the code: Windows PowerShell 5.1 does
    # not escape them in arguments to a native program.
    $probe = @(& $cmd.Source -I -c 'import sys; print(sys.version.split()[0] + chr(32) + str(sys.version_info[0] * 1000 + sys.version_info[1]))' 2>$null)
    $probeCode = $LASTEXITCODE
    $parts = @(([string]$probe[0]).Trim() -split ' ')
    $number = 0
    if ($probeCode -eq 0 -and $probe.Count -ge 1 -and $parts.Count -eq 2 -and [int]::TryParse($parts[1], [ref]$number) -and $number -ge 3008) {
        $python = $cmd.Source
        $pyVersion = $parts[0]
        break
    }
}
if ($null -eq $python) {
    "FAIL no Python 3.8 or later found to run the head-plc tests with (tried python3, python and C:\Python314\python.exe)"
    exit 1
}
"python: $python (version $pyVersion)"

# ------------------------------------- the tests -------------------------------------
$pyArgs = @('-I', '-m', 'unittest', 'discover', '-s', $hostDir, '-p', 'test_head_*.py', '-v')
$out = @(& $python @pyArgs 2>&1 | ForEach-Object { [string]$_ })
$runCode = $LASTEXITCODE

$ran = -1
$skipped = 0
foreach ($line in $out) {
    "    $line"
    if ($line -cmatch '^Ran ([0-9]+) tests?\b') { $ran = [int]$Matches[1] }
    if ($line -cmatch '\bskipped\b') { $skipped++ }
}

# ------------------------------------- the verdict -------------------------------------
$failed = $false
if ($runCode -ne 0) {
    "FAIL unittest exited $runCode (the lines above say which test failed)"
    $failed = $true
} elseif ($ran -lt 1) {
    "FAIL unittest reported no tests run (discovery under head-plc/host found none)"
    $failed = $true
} elseif ($skipped -gt 0) {
    "FAIL $skipped line(s) of unittest output name a skipped test, and a skipped test is not a pass"
    $failed = $true
} else {
    "OK $ran Python tests under head-plc/host (test_head_*.py) passed"
}

if ($failed) { exit 1 }
exit 0
