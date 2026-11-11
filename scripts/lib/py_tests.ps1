# The shared parts of the Python test wrappers: scripts/test_head_plc_python.ps1, scripts/test_python_scripts.ps1 and scripts/test_python_vision.ps1
# (combined review fix, report item r1-69, docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: tests").
# Dot-source it:  . (Join-Path $PSScriptRoot 'lib/py_tests.ps1')
#
# Why: run_ps_tests.ps1 discovers only .ps1 and .mjs files, and CI ran Python in one place only, head-plc/host with the pattern test_head_*.py: 347 tests. Another 653 - 347 = 306
# tests of that folder, and the 130 of head-plc/tools, the 78 of head-plc/ladder and the 7 script-style files of scripts/ were never run by any job. A test that is not run
# protects nothing, and a green job that leaves them out says more than it knows.
#
# What it is: functions that find a Python, check what the vision tests import, and run one unittest folder or one script-style file with the same verdict rules. They run no
# test themselves, open no socket and send nothing. The tests they are used for open sockets on 127.0.0.1 only. Not a safety function.
#
# Pass rules, the same as the first wrapper has always had:
#   unittest: exit code 0, at least one test ("Ran N tests", N >= 1), and no line that names a skipped test.
#   script:   exit code 0, at least one PASS line (or the "ok" line of a script that prints that), no FAIL line, and no SKIP line. A script that prints nothing proves nothing.
# A Python that cannot be found, or a module the test imports that cannot be imported, is a FAIL, never a skip: a test that does not run must not pass.
#
# Written to run under pwsh 7 and Windows PowerShell 5.1: no ??, no ?., no ternary, no native argument that holds a double quote.
#
# Regression review rank 29 (tests-01 and py38-01, docs/SAFETY-RESIDUALS.md, 2026-11-06, "regression review fixes: tests"): every python below is started with `-I -X utf8`. -I ignores PYTHONIOENCODING
# and PYTHONUTF8, so on a Windows machine whose ANSI code page is not UTF-8 (cp1252, or cp1256 on a Persian install) a piped stdout was encoded with that code page, and a test that prints a name
# with an arrow (U+2194) or a Persian letter died with UnicodeEncodeError, which read as a product failure. `-X utf8` is a command-line option, which -I does not ignore (Python 3.7 and later), and puts
# the standard streams, and open() without an encoding, in UTF-8. CI (UTF-8 already) never saw it. The argument list lives in one function so that a test can take it out (scripts/test_run_shards.ps1, (J)).

# The options every python of this file is started with: -I (isolated: no PYTHON* variables, no script folder or working folder on sys.path) and -X utf8 (UTF-8 standard streams whatever the code page is).
function Get-PyBaseArgs {
    return @('-I', '-X', 'utf8')
}

# The remedy a wrapper prints when a module its tests read cannot be imported. Regression review rank 30: there is one requirements file for every Python from 3.8 on, and its environment markers pick
# numpy for the interpreter (numpy 2.5.4 needs 3.12 or later), so the text names that file and the version of the python that was asked, and says which one the markers are read against. Pure.
function Get-PyInstallHint([string]$python, [string]$version) {
    return ($python + ' -m pip install -r scripts/requirements-tests.txt  (the one file for every Python from 3.8 on; its markers pick numpy for Python ' + $version + ', so run it with this python)')
}

# The first python that runs and is 3.8 or later: python3, then python, then C:\Python314\python.exe (the order the other tests that call Python use).
# Returns @{ path = ...; version = '3.13.17' }, or $null when none is found.
function Find-TestPython {
    foreach ($candidate in @('python3', 'python', 'C:\Python314\python.exe')) {
        $cmd = Get-Command $candidate -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $cmd) { continue }
        # one line: the version number, then 1000 * major + minor. No double quote in the code: Windows PowerShell 5.1 does not escape them in arguments to a native program.
        $pyBase = @(Get-PyBaseArgs)
        $probe = @(& $cmd.Source @pyBase -c 'import sys; print(sys.version.split()[0] + chr(32) + str(sys.version_info[0] * 1000 + sys.version_info[1]))' 2>$null)
        $probeCode = $LASTEXITCODE
        if (($probeCode -ne 0) -or ($probe.Count -lt 1)) { continue }
        $parts = @(([string]$probe[0]).Trim() -split ' ')
        $number = 0
        if (($parts.Count -eq 2) -and [int]::TryParse($parts[1], [ref]$number) -and ($number -ge 3008)) {
            return @{ path = $cmd.Source; version = $parts[0] }
        }
    }
    return $null
}

# The modules of the list that the python cannot import (an import, not a look at the path: a module that is installed and broken is missing here too).
function Get-MissingPyModules([string]$python, [string[]]$modules) {
    $missing = @()
    $pyBase = @(Get-PyBaseArgs)
    foreach ($m in @($modules)) {
        $null = @(& $python @pyBase -c ('import ' + $m) 2>&1)
        if ($LASTEXITCODE -ne 0) { $missing += $m }
    }
    return @($missing)
}

# One unittest folder, from the repository root's point of view: python -I -X utf8 -m unittest discover -s <dir> -p <pattern> -v. -I puts neither the script's folder nor the working
# folder on sys.path, so every test file puts its own folder there. Returns @{ code; ran; skipped; lines }: ran is -1 when no "Ran N tests" line was seen.
function Invoke-PyUnittest([string]$python, [string]$dir, [string]$pattern) {
    $pyArgs = @(Get-PyBaseArgs) + @('-m', 'unittest', 'discover', '-s', $dir, '-p', $pattern, '-v')
    $out = @(& $python @pyArgs 2>&1 | ForEach-Object { [string]$_ })
    $code = $LASTEXITCODE
    $ran = -1
    $skipped = 0
    foreach ($line in $out) {
        if ($line -cmatch '^Ran ([0-9]+) tests?\b') { $ran = [int]$Matches[1] }
        if ($line -cmatch '\bskipped\b') { $skipped++ }
    }
    return @{ code = $code; ran = $ran; skipped = $skipped; lines = $out }
}

# One script-style test file: python -I -X utf8 <script> [extra]. Returns @{ code; passes; fails; skips; lines }. A PASS line is "PASS ..." or the "  ok  name" of test_focus_metric.py;
# a FAIL line is any that starts with FAIL (so "FAILED: ..." too); a SKIP line starts with SKIP.
function Invoke-PyScript([string]$python, [string]$script, [string[]]$extra) {
    $pyArgs = @(Get-PyBaseArgs) + @($script) + @($extra | Where-Object { $_ })
    $out = @(& $python @pyArgs 2>&1 | ForEach-Object { [string]$_ })
    $code = $LASTEXITCODE
    $passes = 0
    $fails = 0
    $skips = 0
    foreach ($line in $out) {
        if ($line -cmatch '^\s*(PASS|ok)\s') { $passes++ }
        if ($line -cmatch '^\s*FAIL') { $fails++ }
        if ($line -cmatch '^\s*SKIP') { $skips++ }
    }
    return @{ code = $code; passes = $passes; fails = $fails; skips = $skips; lines = $out }
}

# The verdict of an Invoke-PyUnittest result, as a string that is empty when it passed and says why when it did not.
function Get-PyUnittestProblem($r, [string]$where) {
    if ($r.code -ne 0) { return "unittest exited " + $r.code + " under " + $where + " (the lines above say which test failed)" }
    if ($r.ran -lt 1) { return "unittest reported no tests run (discovery under " + $where + " found none)" }
    if ($r.skipped -gt 0) { return ([string]$r.skipped + " line(s) of unittest output under " + $where + " name a skipped test, and a skipped test is not a pass") }
    return ''
}

# The verdict of an Invoke-PyScript result, the same way.
function Get-PyScriptProblem($r, [string]$name) {
    if ($r.code -ne 0) { return $name + " exited " + $r.code + " (the lines above say which check failed)" }
    if ($r.fails -gt 0) { return $name + " exited 0 but printed " + $r.fails + " FAIL line(s)" }
    if ($r.skips -gt 0) { return $name + " printed " + $r.skips + " SKIP line(s), and a skipped check is not a pass (a module it reads with is not installed: python -m pip install -r scripts/requirements-tests.txt, run with the python that runs the tests)" }
    if ($r.passes -lt 1) { return $name + " printed no PASS line: a script that checks nothing is not a pass" }
    return ''
}
