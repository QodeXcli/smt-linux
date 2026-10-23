# Runs every PowerShell test (scripts/test_*.ps1), then every page test (scripts/test_*.mjs),
# each in a process of its own, prints PASS or FAIL for each file, and exits 1 if any failed.
# A test passes when its process exits 0 and none of its own lines starts with FAIL. A run that
# finds no test at all, a page test that could not be started (node missing), or a test still
# running after -TimeoutSec, is a failure, never a pass.
#
#   pwsh -NoProfile -File scripts/run_ps_tests.ps1                                     (CI)
#   %WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\run_ps_tests.ps1
#                                                                                (the machine PC)
#
#   -Node <path>      the node to run the page tests with, when node is not on PATH
#   -SkipNode         run no page test: each is listed as NOT RUN and does not fail the run
#   -TimeoutSec <n>   how long one test may run before it is stopped and failed (300)
#
# Each PowerShell test runs under the PowerShell that runs this script, from its own folder
# ($PSHOME): pwsh 7 on Linux in CI, and on the machine PC the 32-bit Windows PowerShell 5.1 that
# Launch-SMT-Studio.ps1 starts the server with (zmotion.dll is 32-bit). That PC is the only
# place the tests meet 5.1 and the .NET Framework the server really runs on: its HttpListener
# (BeginGetContext/WaitOne), SendPingAsync and runspaces. So this is run there after each landed
# step, while the machine is not moving: the tests load the CPU the server shares. It warns when
# it is started from any other PowerShell there.
#
# A test that hangs (a listener nobody answers, a wait with no deadline) is stopped after
# -TimeoutSec, with whatever it started, and the run goes on with the next file, so one hang
# cannot leave the PC without a verdict on the rest.
#
# The summary at the end is the verdict. A test's own lines are indented under its name, except
# what it writes to stderr, which reaches the console as it is.
#
# The tests run the server's and the page's own code against simulators and stubs. A green run
# says that code does what its tests intend; it says nothing about the machine.
param(
    [string]$Node = "",
    [switch]$SkipNode,
    [int]$TimeoutSec = 300
)
$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
$inv = [System.Globalization.CultureInfo]::InvariantCulture
$onWindows = ($env:OS -eq 'Windows_NT')   # $IsWindows does not exist in 5.1
if ($TimeoutSec -lt 1) { $TimeoutSec = 1 }

# ------------------------------- which PowerShell and node -------------------------------
if ($PSVersionTable.PSEdition -eq 'Core') { $shellName = 'pwsh' } else { $shellName = 'powershell' }
if ($onWindows) { $shellName += '.exe' }
$shell = Join-Path $PSHOME $shellName
if (-not (Test-Path -LiteralPath $shell -PathType Leaf)) {
    $found = Get-Command $shellName -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($found) { $shell = $found.Path } else { $shell = $null }
}
$bits = 8 * [IntPtr]::Size
$shellText = $shell
if (-not $shell) { $shellText = "no $shellName found to run the tests with" }
"PowerShell " + $PSVersionTable.PSVersion + " (" + $PSVersionTable.PSEdition + ", " + $bits + "-bit): " + $shellText
if ($onWindows -and -not ($PSVersionTable.PSEdition -eq 'Desktop' -and $bits -eq 32)) {
    "WARNING: the server runs under the 32-bit Windows PowerShell 5.1, and this is not it, so a green"
    "         run here says nothing about it. Run this from $env:WINDIR\SysWOW64\WindowsPowerShell\v1.0\powershell.exe."
}

# A relative -Node is taken from the folder this was started in, and made absolute here: the
# tests run with the repository root as their working folder.
$nodeExe = $null
if (-not $SkipNode) {
    if ($Node) {
        if (Test-Path -LiteralPath $Node -PathType Leaf) { $nodeExe = (Resolve-Path -LiteralPath $Node).ProviderPath }
    } else {
        $found = Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($found) { $nodeExe = $found.Path }
    }
}
if ($SkipNode) { "node: not used (-SkipNode)" }
elseif ($nodeExe) {
    try { "node " + ((& $nodeExe --version) -join " ") + ": " + $nodeExe }
    catch { "node: $nodeExe does not run: " + $_.Exception.Message; $nodeExe = $null }
}
elseif ($Node) { "node: not found at $Node" }
else { "node: not found on PATH" }
"each test may run for $TimeoutSec s"

# ------------------------------------- the tests -------------------------------------
# -Filter alone also matches longer extensions on Windows (test_x.ps1xml), hence the Where.
$psTests = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter 'test_*.ps1' -File | Where-Object { $_.Extension -eq '.ps1' } | Sort-Object Name)
$jsTests = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter 'test_*.mjs' -File | Where-Object { $_.Extension -eq '.mjs' } | Sort-Object Name)
$results = New-Object System.Collections.ArrayList

function Add-Result([string]$verdict, [string]$label, [string]$note, [string[]]$details = @()) {
    $line = $verdict.PadRight(8) + $label + "  (" + $note + ")"
    [void]$results.Add(@{ verdict = $verdict; label = $label; line = $line; details = $details })
    $line
}

# One argument as both Windows and .NET split a command line: quoted when it holds a space or a
# quote, with the backslashes before a quote doubled. ProcessStartInfo.ArgumentList is not in 5.1.
function ConvertTo-ArgText([string]$a) {
    if ($a -ne '' -and $a -notmatch '[\s"]') { return $a }
    $q = $a -replace '(\\*)"', '$1$1\"'
    $q = $q -replace '(\\+)$', '$1$1'
    return '"' + $q + '"'
}

# Stops a test that ran out of time, and whatever it started (a listener, a child shell).
function Stop-TestProcess($p) {
    try { $p.Kill($true); return } catch { }   # .NET Core 3 and later: the whole tree
    if ($onWindows) { try { & taskkill.exe /T /F /PID $p.Id | Out-Null } catch { } }
    try { if (-not $p.HasExited) { $p.Kill() } } catch { }
}

# Runs one file and reports it. The child's output is read line by line and indented, so that
# only this script's own verdict lines start in column 0, and so that a FAIL line printed by a
# test that still exits 0 is seen. Its stderr is not redirected.
function Invoke-TestFile([string]$label, [string]$exe, [string[]]$argv) {
    ""
    "---- $label"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = (@($argv | ForEach-Object { ConvertTo-ArgText $_ }) -join ' ')
    $psi.WorkingDirectory = $root
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $p = $null
    try {
        $p = [System.Diagnostics.Process]::Start($psi)
    } catch {
        "    could not start: " + $_.Exception.Message
        Add-Result "FAIL" $label ("did not run, " + $sw.Elapsed.TotalSeconds.ToString("0.0", $inv) + " s")
        return
    }
    $failLines = 0
    $failNamed = New-Object System.Collections.ArrayList
    $afterFail = $false
    $timedOut = $false
    $exitedAt = $null
    try {
        $pending = $p.StandardOutput.ReadLineAsync()
        while ($true) {
            $ready = $false
            try { $ready = $pending.Wait(100) } catch { break }
            if ($ready) {
                $line = $pending.Result
                if ($null -eq $line) { break }   # its output has ended
                if ($line -cmatch '^FAIL\b') { $failLines++; [void]$failNamed.Add("    $line"); $afterFail = $true }
                elseif ($afterFail -and $line -cmatch '^\s') { [void]$failNamed.Add("    $line"); $afterFail = $false }
                else { $afterFail = $false }
                "    $line"
                $pending = $p.StandardOutput.ReadLineAsync()
            } elseif ($sw.Elapsed.TotalSeconds -ge $TimeoutSec) {
                $timedOut = $true
                break
            } elseif ($p.HasExited) {
                # It has exited, but something it started still holds its output open.
                if ($null -eq $exitedAt) { $exitedAt = $sw.Elapsed.TotalSeconds }
                elseif ($sw.Elapsed.TotalSeconds - $exitedAt -ge 2) { break }
            }
        }
        if (-not $timedOut) {
            $leftMs = [int][Math]::Max(1000, ($TimeoutSec - $sw.Elapsed.TotalSeconds) * 1000)
            if (-not $p.WaitForExit($leftMs)) { $timedOut = $true }
        }
        if ($timedOut) {
            Stop-TestProcess $p
            [void]$p.WaitForExit(5000)
        }
        $secs = $sw.Elapsed.TotalSeconds.ToString("0.0", $inv) + " s"
        if ($timedOut) { Add-Result "FAIL" $label ("still running after $TimeoutSec s, stopped") @($failNamed) }
        elseif ($p.ExitCode -ne 0) { Add-Result "FAIL" $label ("exit " + $p.ExitCode + ", " + $secs) @($failNamed) }
        elseif ($failLines -gt 0) { Add-Result "FAIL" $label ("exit 0, but it printed " + $failLines + " FAIL line(s), " + $secs) @($failNamed) }
        else { Add-Result "PASS" $label $secs }
    } finally {
        $p.Dispose()
    }
}

foreach ($t in $psTests) {
    $label = "scripts/" + $t.Name
    if ($shell) {
        Invoke-TestFile $label $shell @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $t.FullName)
    } else {
        ""; "---- $label"; Add-Result "FAIL" $label "no $shellName found to run it with"
    }
}
foreach ($t in $jsTests) {
    $label = "scripts/" + $t.Name
    if ($SkipNode) {
        ""; "---- $label"; Add-Result "NOT RUN" $label "-SkipNode"
    } elseif ($nodeExe) {
        Invoke-TestFile $label $nodeExe @($t.FullName)
    } else {
        ""; "---- $label"; Add-Result "FAIL" $label "no node to run it with: pass -Node <path>, or -SkipNode to leave the page tests out"
    }
}

# ------------------------------------- the summary -------------------------------------
""
"==== summary"
foreach ($r in $results) { $r.line }
# The checks each failing test named, again, after the verdicts. A CI log keeps only its last lines, and a
# test's own output sits earlier in the log, so without this the end of the log shows that a test failed but not which check.
foreach ($r in $results) {
    if ($r.verdict -ne "FAIL" -or $r.details.Count -eq 0) { continue }
    "    checks that failed in " + $r.label + ":"
    $shown = [Math]::Min($r.details.Count, 40)
    for ($k = 0; $k -lt $shown; $k++) { $r.details[$k] }
    if ($r.details.Count -gt $shown) { "    ... and " + ($r.details.Count - $shown) + " more" }
}
$passed = @($results | Where-Object { $_.verdict -eq "PASS" }).Count
$failed = @($results | Where-Object { $_.verdict -eq "FAIL" }).Count
$notRun = @($results | Where-Object { $_.verdict -eq "NOT RUN" }).Count
if ($results.Count -eq 0) {
    "FAIL    no scripts/test_*.ps1 or scripts/test_*.mjs found under $PSScriptRoot"
    exit 1
}
"$passed passed, $failed failed, $notRun not run"
if ($failed -gt 0) { exit 1 }
exit 0
