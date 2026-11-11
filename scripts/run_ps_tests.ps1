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
#   -SlowTimeoutSec <n>  the same for the five heaviest tests of the plan (600); the longer of the two applies to them
#   -ShardCount <n> -ShardIndex <i>   run only shard i (from 0) of n: the files are dealt over n shards by scripts/lib/test_shards.ps1
#                     (heaviest first onto the lightest), and every file is in exactly one. The default, 1 and 0, runs every file, as it always did.
#   -ListOnly         print the files this invocation would run, with the plan's seconds, and run nothing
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
    [int]$TimeoutSec = 300,
    [int]$SlowTimeoutSec = 600,
    [int]$ShardCount = 1,
    [int]$ShardIndex = 0,
    [switch]$ListOnly
)
$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
$inv = [System.Globalization.CultureInfo]::InvariantCulture
$onWindows = ($env:OS -eq 'Windows_NT')   # $IsWindows does not exist in 5.1
if ($TimeoutSec -lt 1) { $TimeoutSec = 1 }
if ($SlowTimeoutSec -lt $TimeoutSec) { $SlowTimeoutSec = $TimeoutSec }
. (Join-Path $PSScriptRoot 'lib/test_shards.ps1')
if (($ShardCount -lt 1) -or ($ShardIndex -lt 0) -or ($ShardIndex -ge $ShardCount)) {
    "FAIL    -ShardIndex ${ShardIndex} with -ShardCount ${ShardCount}: the index counts from 0 and must be below the count"
    exit 1
}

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
"each test may run for $TimeoutSec s (the five heaviest of the plan for $SlowTimeoutSec s)"

# ------------------------------------- the tests -------------------------------------
# -Filter alone also matches longer extensions on Windows (test_x.ps1xml), hence the Where.
$psTests = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter 'test_*.ps1' -File | Where-Object { $_.Extension -eq '.ps1' } | Sort-Object Name)
$jsTests = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter 'test_*.mjs' -File | Where-Object { $_.Extension -eq '.mjs' } | Sort-Object Name)
# The plan over every file, and this invocation's share of it. With the default -ShardCount 1 the share is every file.
$allLabels = @($psTests | ForEach-Object { 'scripts/' + $_.Name }) + @($jsTests | ForEach-Object { 'scripts/' + $_.Name })
$slowSet = @(Get-TestSlowSet $allLabels)
$plan = Get-TestShardPlan $allLabels $ShardCount
$mine = @($plan[$ShardIndex])
$psTests = @($psTests | Where-Object { $mine -ccontains ('scripts/' + $_.Name) })
$jsTests = @($jsTests | Where-Object { $mine -ccontains ('scripts/' + $_.Name) })
"shard " + ($ShardIndex + 1) + " of " + $ShardCount + ": " + ($psTests.Count + $jsTests.Count) + " of " + $allLabels.Count + " files, planned " + (Get-TestPlanSeconds $mine).ToString("0", $inv) + " s of " + (Get-TestPlanSeconds $allLabels).ToString("0", $inv) + " s; the long limit of " + $SlowTimeoutSec + " s is for: " + (($slowSet | ForEach-Object { $_.Substring(8) }) -join ', ')
if ($ListOnly) {
    foreach ($l in $mine) { "LIST    " + $l + "  (planned " + (Get-TestWeight $l).ToString("0", $inv) + " s)" }
    exit 0
}
$results = New-Object System.Collections.ArrayList

function Add-Result([string]$verdict, [string]$label, [string]$note, [double]$secs = 0.0) {
    $line = $verdict.PadRight(8) + $label + "  (" + $note + ")"
    [void]$results.Add(@{ verdict = $verdict; line = $line; label = $label; secs = $secs })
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
    # The five heaviest tests of the plan may run for the long limit; every other test for -TimeoutSec.
    $limitSec = $TimeoutSec
    if (($slowSet -ccontains $label) -and ($SlowTimeoutSec -gt $limitSec)) { $limitSec = $SlowTimeoutSec }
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
        Add-Result "FAIL" $label ("did not run, " + $sw.Elapsed.TotalSeconds.ToString("0.0", $inv) + " s") $sw.Elapsed.TotalSeconds
        return
    }
    $failLines = 0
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
                if ($line -cmatch '^FAIL\b') { $failLines++ }
                "    $line"
                $pending = $p.StandardOutput.ReadLineAsync()
            } elseif ($sw.Elapsed.TotalSeconds -ge $limitSec) {
                $timedOut = $true
                break
            } elseif ($p.HasExited) {
                # It has exited, but something it started still holds its output open.
                if ($null -eq $exitedAt) { $exitedAt = $sw.Elapsed.TotalSeconds }
                elseif ($sw.Elapsed.TotalSeconds - $exitedAt -ge 2) { break }
            }
        }
        if (-not $timedOut) {
            $leftMs = [int][Math]::Max(1000, ($limitSec - $sw.Elapsed.TotalSeconds) * 1000)
            if (-not $p.WaitForExit($leftMs)) { $timedOut = $true }
        }
        if ($timedOut) {
            Stop-TestProcess $p
            [void]$p.WaitForExit(5000)
        }
        $secs = $sw.Elapsed.TotalSeconds.ToString("0.0", $inv) + " s"
        $secsNum = $sw.Elapsed.TotalSeconds
        if ($timedOut) { Add-Result "FAIL" $label ("still running after $limitSec s, stopped") $secsNum }
        elseif ($p.ExitCode -ne 0) { Add-Result "FAIL" $label ("exit " + $p.ExitCode + ", " + $secs) $secsNum }
        elseif ($failLines -gt 0) { Add-Result "FAIL" $label ("exit 0, but it printed " + $failLines + " FAIL line(s), " + $secs) $secsNum }
        else { Add-Result "PASS" $label $secs $secsNum }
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
# Combined review fix (r1-71): the seconds of each file are in its line above (every line ends with its time); here are the heaviest few and the total, so that a shard that is
# creeping towards its bound shows it before the bound is reached.
$timed = @($results | Where-Object { $_.secs -gt 0 } | Sort-Object -Property @{ Expression = { -[double]$_.secs } })
if ($timed.Count -gt 0) {
    $totalSecs = 0.0
    foreach ($r in $timed) { $totalSecs += [double]$r.secs }
    "slowest: " + ((@($timed | Select-Object -First 5) | ForEach-Object { $_.label.Substring(8) + " " + ([double]$_.secs).ToString("0.0", $inv) + " s" }) -join "; ")
    "total of the files' times: " + $totalSecs.ToString("0.0", $inv) + " s (" + ($totalSecs / 60.0).ToString("0.0", $inv) + " min), shard " + ($ShardIndex + 1) + " of " + $ShardCount
}
$passed = @($results | Where-Object { $_.verdict -eq "PASS" }).Count
$failed = @($results | Where-Object { $_.verdict -eq "FAIL" }).Count
$notRun = @($results | Where-Object { $_.verdict -eq "NOT RUN" }).Count
if ($results.Count -eq 0) {
    if ($allLabels.Count -gt 0) {
        "FAIL    shard " + ($ShardIndex + 1) + " of " + $ShardCount + " holds no file: " + $ShardCount + " shards were asked for and there are only " + $allLabels.Count + " test files"
    } else {
        "FAIL    no scripts/test_*.ps1 or scripts/test_*.mjs found under $PSScriptRoot"
    }
    exit 1
}
"$passed passed, $failed failed, $notRun not run"
if ($failed -gt 0) { exit 1 }
exit 0
