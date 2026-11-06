# Combined review fix, report item r1-71 (docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: tests"), and r1-69 for the Python wrappers: the test of the way the
# test suite is split. NOT A SAFETY FUNCTION and not a test of the machine: it tests the SCRIPTS THAT RUN THE TESTS, so that a green job means every test file ran, once.
#
# Why: the whole suite ran one file after another in one CI step with a 45 minute bound; its last hosted measurement (76 files) was 38.4 minutes. A slower runner, or one
# test that needs more than its 300 s, ended in a cancelled job with no test output, which looks like a product failure. scripts/run_ps_tests.ps1 now takes -ShardCount and
# -ShardIndex, deals the files over the shards by scripts/lib/test_shards.ps1, gives the five heaviest files a longer limit, and CI runs one job per shard. A split that drops
# a file, or runs one twice, or whose job cannot reach its shard, is worse than no split: it is a suite that is green and has not run.
#
# WARNING: every expectation below is the author's reading of how the runner should deal files out. A green run says the plan is a partition, is the same every time, is
# balanced within the bound a greedy plan gives, and is what the runner and the CI job use. It says nothing about how long a test takes on any runner (the weights in
# scripts/lib/test_shards.ps1 are planning numbers) and nothing about the machine. The standing residuals of docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel and
# needs a person; there is no external device monitoring and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the
# vendor boards acknowledge nothing. Nothing here sends to a machine address, writes to a PLC or commands motion: it runs the runner in -ListOnly mode, and on a temporary
# tree of dummy test files, and runs a few lines of Python from a temporary folder.
#
# What it checks, each with mutants (a copy of the code with one change, run in a child scope or on the temporary tree: a mutant that survives its probe fails the test):
#   (A) the table      every name in the weights table is a test file; the five heaviest files are the slow set and no other file is planned near the default limit.
#   (B) the partition  for 1 to 5 shards, for 0 and a negative count (one shard), and for more shards than files: every file is in exactly one shard, each shard is in name order.
#   (C) determinism    the same plan twice, and from the files in the reverse order.
#   (D) balance        the planned seconds of the heaviest and the lightest shard differ by no more than the heaviest file (the bound of the longest-processing-time rule).
#   (E) the runner     its parameter defaults (-TimeoutSec 300, -SlowTimeoutSec 600, -ShardCount 1, -ShardIndex 0, -ListOnly a switch), so that the default invocation is unchanged.
#   (F) the real tree  -ListOnly: the default lists every file, the shards of 3 together list each once and each is the plan's shard; -ListOnly runs nothing.
#   (G) a dummy tree   the real runner on a temporary tree: the default run, then each shard of 3 runs exactly the plan's files and the three together run all; the long
#                      limit lets a heavy file run past -TimeoutSec and a light one is stopped at it; a bad index, a bad count and an empty shard are refused.
#   (H) CI             .github/workflows/ci.yml: a matrix over every shard index, fail-fast off, -ShardCount equal to the matrix, the job bound at least twice the planned
#                      seconds of the heaviest shard, and Python set up with the pinned packages installed before the tests.
#   (I) Python         every test_*.py of the repository is run by one wrapper: head-plc/host, tools and ladder by test_head_plc_python.ps1, the files of scripts/ by one of
#                      test_python_scripts.ps1, test_python_vision.ps1 and test_python_camera.ps1.
#   (J) the verdicts   scripts/lib/py_tests.ps1 on real Python in a temporary folder: a failing test, a skipped test, no test, a FAIL line, a SKIP line, no PASS line and a
#                      missing module each give a verdict that is not a pass, and a good one passes.
#   (K) the plan       mutants of scripts/lib/test_shards.ps1 on a synthetic table worked by hand.
#   (L) the timing     scripts/lib/timing_bound.ps1 (r1-68): 30 x the median of a baseline, 250 to 1000 ms, 1000 with no baseline; the two timing tests use it and compare
#                      no measured time with an absolute 50, 100 or 200 ms. Rank 20 (2026-11-06): Get-BestOfVerdict, the best of several measured STOPs against a tight bound
#                      (10 x the baseline median, a floor of at most 80 ms), with mutants; test_stop_sentinel.ps1 uses it and shows it fails on 200 ms of added latency.
#
# Run it as the other PowerShell tests run:
#   pwsh -NoProfile -File scripts/test_run_shards.ps1
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_run_shards.ps1     (Windows PowerShell 5.1; not run there: the code is written to its rules)

$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
$scriptsDir = $PSScriptRoot
$libDir = Join-Path $PSScriptRoot 'lib'
$libPath = Join-Path $libDir 'test_shards.ps1'
$pyLibPath = Join-Path $libDir 'py_tests.ps1'
$runnerPath = Join-Path $PSScriptRoot 'run_ps_tests.ps1'
. $libPath
. $pyLibPath
$script:fails = 0
$script:mutTotal = 0
$script:mutKilled = 0

function Check([bool]$ok, [string]$what) {
    if ($ok) { '  ok    ' + $what } else { 'FAIL  ' + $what; $script:fails = $script:fails + 1 }
}

function Join-Sorted([string[]]$a) {
    $x = @($a | ForEach-Object { [string]$_ })
    if ($x.Count -gt 1) { [System.Array]::Sort($x, [System.StringComparer]::Ordinal) }
    return ($x -join '|')
}

function Format-Plan($plan) {
    $parts = @()
    for ($i = 0; $i -lt $plan.Count; $i++) { $parts += (([string[]]@($plan[$i])) -join ',') }
    return ($parts -join '|')
}

# The labels the runner would plan over: scripts/test_*.ps1, then scripts/test_*.mjs (the extension is compared as well, as the runner does).
function Get-DiskLabels([string]$dir) {
    $ps = @(Get-ChildItem -LiteralPath $dir -Filter 'test_*.ps1' -File | Where-Object { $_.Extension -eq '.ps1' } | Sort-Object Name | ForEach-Object { 'scripts/' + $_.Name })
    $js = @(Get-ChildItem -LiteralPath $dir -Filter 'test_*.mjs' -File | Where-Object { $_.Extension -eq '.mjs' } | Sort-Object Name | ForEach-Object { 'scripts/' + $_.Name })
    return @($ps + $js)
}

# What a plan problem is: '' when the plan is a partition of the labels into $want shards, each in ordinal name order.
function Get-PartitionProblem($plan, [string[]]$labs, [int]$want) {
    if ($plan.Count -ne $want) { return ('the plan has ' + $plan.Count + ' shards, not ' + $want) }
    $flat = @()
    foreach ($p in $plan) { $flat += @($p) }
    if ($flat.Count -ne @($labs).Count) { return ('the shards hold ' + $flat.Count + ' files in all, not ' + @($labs).Count) }
    if ((Join-Sorted $flat) -cne (Join-Sorted $labs)) { return 'the shards hold a different set of files than the labels' }
    foreach ($p in $plan) {
        if ((Join-Sorted @($p)) -cne ((@($p) | ForEach-Object { [string]$_ }) -join '|')) { return 'a shard is not in ordinal name order' }
    }
    return ''
}

function Get-RunnerParamDefaults([string]$text) {
    $errs = $null
    $tokens = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errs)
    $h = @{}
    if ($null -ne $ast.ParamBlock) {
        foreach ($p in $ast.ParamBlock.Parameters) {
            $name = $p.Name.VariablePath.UserPath
            $def = ''
            if ($null -ne $p.DefaultValue) { $def = $p.DefaultValue.Extent.Text }
            $h[$name] = $def
            $h[$name + ':type'] = $p.StaticType.Name
        }
    }
    return $h
}

$exe = (Get-Process -Id $PID).Path
$inv = [System.Globalization.CultureInfo]::InvariantCulture

# Runs a runner (a path) with extra arguments in a child PowerShell and returns @{ code; lines }.
function Invoke-Runner([string]$runner, [string[]]$extra) {
    $out = @(& $exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $runner @extra 2>&1 | ForEach-Object { [string]$_ })
    return @{ code = $LASTEXITCODE; lines = $out }
}

function Get-ListedLabels($lines) {
    $r = @()
    foreach ($l in $lines) {
        $m = [regex]::Match([string]$l, '^LIST    (scripts/\S+)')
        if ($m.Success) { $r += $m.Groups[1].Value }
    }
    return @($r)
}

# The result lines of a real run, from its summary: @(@{ verdict; label; note }).
function Get-SummaryResults($lines) {
    $r = @()
    $in = $false
    foreach ($l in $lines) {
        if ([string]$l -ceq '==== summary') { $in = $true; continue }
        if (-not $in) { continue }
        $m = [regex]::Match([string]$l, '^(PASS|FAIL|NOT RUN)\s+(scripts/\S+)\s+\((.*)\)\s*$')
        if ($m.Success) { $r += @{ verdict = $m.Groups[1].Value; label = $m.Groups[2].Value; note = $m.Groups[3].Value } }
    }
    return @($r)
}

# ============================================================ (A) the table ============================================================
'-- (A) the table'
$labels = @(Get-DiskLabels $scriptsDir)
Check ($labels.Count -ge 60) ('the runner would plan over the test files of scripts/ (' + $labels.Count + ' found)')
$unknown = @($script:TestShardWeights.Keys | Where-Object { $labels -cnotcontains $_ })
Check ($unknown.Count -eq 0) ('every name in the weights table is a test file (a renamed file drops out of the table silently)' + $(if ($unknown.Count -gt 0) { ': ' + ($unknown -join ', ') } else { '' }))
$nonPositive = @($script:TestShardWeights.Keys | Where-Object { [double]$script:TestShardWeights[$_] -le 0 })
Check (($nonPositive.Count -eq 0) -and ([double]$script:TestShardDefaultWeight -gt 0)) 'every weight, and the default weight, is above zero'
$slow = @(Get-TestSlowSet $labels)
Check ($slow.Count -eq [int]$script:TestShardSlowCount) ('the slow set holds ' + [int]$script:TestShardSlowCount + ' files: ' + (($slow | ForEach-Object { $_.Substring(8) }) -join ', '))
$others = @($labels | Where-Object { $slow -cnotcontains $_ })
$minSlow = (@($slow | ForEach-Object { Get-TestWeight $_ }) | Measure-Object -Minimum).Minimum
$maxOther = (@($others | ForEach-Object { Get-TestWeight $_ }) | Measure-Object -Maximum).Maximum
Check ($minSlow -ge $maxOther) ('every file of the slow set is planned at least as long as every other file (' + $minSlow + ' s against ' + $maxOther + ' s)')
$runnerText = [System.IO.File]::ReadAllText($runnerPath)
$defaults = Get-RunnerParamDefaults $runnerText
$defaultLimit = [double]$defaults['TimeoutSec']
Check (($defaultLimit -gt 0) -and ($maxOther -le 0.8 * $defaultLimit)) ('no file outside the slow set is planned above 80% of the default limit (' + $maxOther + ' s against ' + $defaultLimit + ' s)')
$heaviest = (@($labels | ForEach-Object { Get-TestWeight $_ }) | Measure-Object -Maximum).Maximum

# ============================================================ (B) the partition ============================================================
'-- (B) the partition'
foreach ($n in 1..5) {
    $plan = Get-TestShardPlan $labels $n
    $prob = Get-PartitionProblem $plan $labels $n
    Check ($prob -eq '') ('' + $n + ' shard(s): every file is in exactly one, each in name order' + $(if ($prob) { ' [' + $prob + ']' } else { '' }))
}
foreach ($n in @(0, -3)) {
    $plan = Get-TestShardPlan $labels $n
    $prob = Get-PartitionProblem $plan $labels 1
    Check ($prob -eq '') ('a count of ' + $n + ' is one shard that holds every file' + $(if ($prob) { ' [' + $prob + ']' } else { '' }))
}
$many = $labels.Count + 20
$plan = Get-TestShardPlan $labels $many
$prob = Get-PartitionProblem $plan $labels $many
$empties = @($plan | Where-Object { @($_).Count -eq 0 }).Count
Check (($prob -eq '') -and ($empties -eq 20)) ('more shards than files (' + $many + '): every file once, and exactly the 20 spare shards are empty' + $(if ($prob) { ' [' + $prob + ']' } else { '' }))

# ============================================================ (C) determinism ============================================================
'-- (C) determinism'
$p1 = Get-TestShardPlan $labels 3
$p2 = Get-TestShardPlan $labels 3
$revLabels = @($labels[($labels.Count - 1)..0])
$p3 = Get-TestShardPlan $revLabels 3
Check ((Format-Plan $p1) -ceq (Format-Plan $p2)) 'the same labels give the same plan twice'
Check ((Format-Plan $p1) -ceq (Format-Plan $p3)) 'the labels in the reverse order give the same plan (the plan is a function of the set and the table)'

# ============================================================ (D) balance ============================================================
'-- (D) balance'
foreach ($n in 2..5) {
    $plan = Get-TestShardPlan $labels $n
    $loads = @($plan | ForEach-Object { Get-TestPlanSeconds @($_) })
    $hi = ($loads | Measure-Object -Maximum).Maximum
    $lo = ($loads | Measure-Object -Minimum).Minimum
    Check (($hi - $lo) -le $heaviest) ('' + $n + ' shards: planned seconds ' + ($loads -join '/') + ', the spread ' + ($hi - $lo) + ' s is within the heaviest file (' + $heaviest + ' s)')
}

# ============================================================ (E) the runner's parameters ============================================================
'-- (E) the runner'
Check (($defaults['TimeoutSec'] -ceq '300') -and ($defaults['SlowTimeoutSec'] -ceq '600')) ('-TimeoutSec defaults to 300 and -SlowTimeoutSec to 600 (' + $defaults['TimeoutSec'] + ', ' + $defaults['SlowTimeoutSec'] + ')')
Check (($defaults['ShardCount'] -ceq '1') -and ($defaults['ShardIndex'] -ceq '0')) ('-ShardCount defaults to 1 and -ShardIndex to 0, so that the default invocation runs every file (' + $defaults['ShardCount'] + ', ' + $defaults['ShardIndex'] + ')')
Check ($defaults['ListOnly:type'] -ceq 'SwitchParameter') '-ListOnly is a switch'

# ============================================================ (F) the real tree, -ListOnly ============================================================
'-- (F) the real tree, -ListOnly'
$def = Invoke-Runner $runnerPath @('-ListOnly')
$defListed = @(Get-ListedLabels $def.lines)
Check (($def.code -eq 0) -and ($defListed.Count -eq $labels.Count) -and ((Join-Sorted $defListed) -ceq (Join-Sorted $labels))) ('the default invocation lists every one of the ' + $labels.Count + ' test files (' + $defListed.Count + ' listed, exit ' + $def.code + ')')
$ranNothing = (@($def.lines | Where-Object { ([string]$_ -cmatch '^---- ') -or ([string]$_ -ceq '==== summary') }).Count -eq 0)
Check $ranNothing '-ListOnly runs no test and prints no summary'
$all3 = @()
$plan3 = Get-TestShardPlan $labels 3
for ($i = 0; $i -lt 3; $i++) {
    $r = Invoke-Runner $runnerPath @('-ListOnly', '-ShardCount', '3', '-ShardIndex', [string]$i)
    $listed = @(Get-ListedLabels $r.lines)
    $all3 += $listed
    Check (($r.code -eq 0) -and ((Join-Sorted $listed) -ceq (Join-Sorted @($plan3[$i])))) ('shard ' + $i + ' of 3 lists exactly the plan''s ' + @($plan3[$i]).Count + ' files (' + $listed.Count + ' listed)')
}
Check (($all3.Count -eq $labels.Count) -and ((Join-Sorted $all3) -ceq (Join-Sorted $labels))) ('the three shards together list each of the ' + $labels.Count + ' files once (' + $all3.Count + ' listed in all)')

# ============================================================ (G) a dummy tree ============================================================
'-- (G) the real runner on a temporary tree of dummy test files'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('run-shards-' + [guid]::NewGuid().ToString('N'))
$tScripts = Join-Path $tmp 'scripts'
$tLib = Join-Path $tScripts 'lib'
$tRunner = Join-Path $tScripts 'run_ps_tests.ps1'
$utf8Bom = New-Object System.Text.UTF8Encoding($true)
function Write-RunnerCopy([string]$text) { [System.IO.File]::WriteAllText($tRunner, $text, $utf8Bom) }
$sleeperBody = '$s = 0; if ($env:SHARD_TEST_SLEEP) { $s = [int]$env:SHARD_TEST_SLEEP }; if ($s -gt 0) { Start-Sleep -Seconds $s }; "dummy slept " + $s; exit 0'
try {
    New-Item -ItemType Directory -Path $tLib -Force | Out-Null
    Copy-Item -LiteralPath $libPath -Destination $tLib
    Write-RunnerCopy $runnerText
    # test_python_vision.ps1 is in the weights table, so it is the heaviest file of this tree and in the slow set with the four default-weight files that sort first by name;
    # test_zz_sleeper.ps1 and test_m1.mjs are outside it.
    foreach ($n in @('test_d1', 'test_d2', 'test_d3', 'test_d4')) { [System.IO.File]::WriteAllText((Join-Path $tScripts ($n + '.ps1')), 'exit 0') }
    foreach ($n in @('test_python_vision', 'test_zz_sleeper')) { [System.IO.File]::WriteAllText((Join-Path $tScripts ($n + '.ps1')), $sleeperBody) }
    [System.IO.File]::WriteAllText((Join-Path $tScripts 'test_m1.mjs'), '// a dummy page test: never run, the run is with -SkipNode')
    $tLabels = @(Get-DiskLabels $tScripts)
    $tPlan = Get-TestShardPlan $tLabels 3
    $tSlow = @(Get-TestSlowSet $tLabels)
    Check (($tLabels.Count -eq 7) -and ($tSlow -ccontains 'scripts/test_python_vision.ps1') -and ($tSlow -cnotcontains 'scripts/test_zz_sleeper.ps1') -and ($tSlow -cnotcontains 'scripts/test_m1.mjs')) 'the dummy tree is built as intended: 7 files, the heavy one in the slow set, the sleeper and the page test outside it'

    function Get-RunLabels([int]$index, [int]$count) {
        $r = Invoke-Runner $tRunner @('-SkipNode', '-ShardCount', [string]$count, '-ShardIndex', [string]$index)
        return @(Get-SummaryResults $r.lines | ForEach-Object { $_.label })
    }
    function Get-ListLabels([int]$index, [int]$count) {
        $r = Invoke-Runner $tRunner @('-ListOnly', '-ShardCount', [string]$count, '-ShardIndex', [string]$index)
        return @(Get-ListedLabels $r.lines)
    }
    # The limit probe: the heavy file sleeps 4 s with a limit of 2 s for the others and 8 s for the slow set. Returns '' when it behaves, else what it did.
    function Get-LimitProblem() {
        $old = $env:SHARD_TEST_SLEEP
        $env:SHARD_TEST_SLEEP = '4'
        try { $r = Invoke-Runner $tRunner @('-SkipNode', '-TimeoutSec', '2', '-SlowTimeoutSec', '8') }
        finally { if ($null -eq $old) { Remove-Item Env:\SHARD_TEST_SLEEP -ErrorAction SilentlyContinue } else { $env:SHARD_TEST_SLEEP = $old } }
        $res = @(Get-SummaryResults $r.lines)
        $vision = @($res | Where-Object { $_.label -ceq 'scripts/test_python_vision.ps1' })
        $sleeper = @($res | Where-Object { $_.label -ceq 'scripts/test_zz_sleeper.ps1' })
        if (($vision.Count -ne 1) -or ($vision[0].verdict -cne 'PASS')) { return 'the heavy file, in the slow set, did not pass at 4 s with a slow limit of 8 s' }
        if (($sleeper.Count -ne 1) -or ($sleeper[0].verdict -cne 'FAIL') -or ($sleeper[0].note -cnotmatch 'still running after 2 s')) { return 'the file outside the slow set was not stopped at the limit of 2 s' }
        if ($r.code -ne 1) { return ('the run exited ' + $r.code + ', not 1') }
        return ''
    }

    $d = Invoke-Runner $tRunner @('-SkipNode')
    $dRes = @(Get-SummaryResults $d.lines)
    $dPass = @($dRes | Where-Object { $_.verdict -ceq 'PASS' }).Count
    $dNot = @($dRes | Where-Object { $_.verdict -ceq 'NOT RUN' }).Count
    Check (($d.code -eq 0) -and ($dRes.Count -eq 7) -and ($dPass -eq 6) -and ($dNot -eq 1) -and ((Join-Sorted @($dRes | ForEach-Object { $_.label })) -ceq (Join-Sorted $tLabels))) ('the default invocation runs all 7 files (6 pass, 1 page test not run with -SkipNode; exit ' + $d.code + ')')
    $lineHas = (@($d.lines | Where-Object { [string]$_ -cmatch '^shard 1 of 1: 7 of 7 files' }).Count -eq 1)
    Check $lineHas 'the default invocation says shard 1 of 1: 7 of 7 files'
    $union = @()
    for ($i = 0; $i -lt 3; $i++) {
        $ran = @(Get-RunLabels $i 3)
        $union += $ran
        Check ((Join-Sorted $ran) -ceq (Join-Sorted @($tPlan[$i]))) ('shard ' + $i + ' of 3 runs exactly the plan''s files: ' + (($ran | ForEach-Object { $_.Substring(8) }) -join ', '))
    }
    Check (($union.Count -eq 7) -and ((Join-Sorted $union) -ceq (Join-Sorted $tLabels))) 'the three shards together ran all 7 files, each once'
    $limitProblem = Get-LimitProblem
    Check ($limitProblem -eq '') ('the long limit: the heavy file ran past -TimeoutSec and passed, the file outside the slow set was stopped at it' + $(if ($limitProblem) { ' [' + $limitProblem + ']' } else { '' }))
    $bad1 = Invoke-Runner $tRunner @('-ListOnly', '-ShardCount', '3', '-ShardIndex', '3')
    $bad2 = Invoke-Runner $tRunner @('-ListOnly', '-ShardCount', '3', '-ShardIndex', '-1')
    $bad3 = Invoke-Runner $tRunner @('-ListOnly', '-ShardCount', '0')
    $failLine = { param($r) (@($r.lines | Where-Object { [string]$_ -cmatch '^FAIL ' }).Count -ge 1) }
    Check (($bad1.code -eq 1) -and (& $failLine $bad1) -and ($bad2.code -eq 1) -and (& $failLine $bad2) -and ($bad3.code -eq 1) -and (& $failLine $bad3)) 'an index at or above the count, a negative index and a count below 1 are refused with a FAIL line and exit 1'
    $empty = Invoke-Runner $tRunner @('-SkipNode', '-ShardCount', '9', '-ShardIndex', '8')
    Check (($empty.code -eq 1) -and (@($empty.lines | Where-Object { [string]$_ -cmatch '^FAIL    shard 9 of 9 holds no file' }).Count -eq 1)) 'a shard that holds no file fails and says so (more shards than the 7 files)'
    $clamp = Invoke-Runner $tRunner @('-ListOnly', '-TimeoutSec', '5', '-SlowTimeoutSec', '1')
    Check (@($clamp.lines | Where-Object { [string]$_ -clike '*for 5 s)*' }).Count -eq 1) 'a -SlowTimeoutSec below -TimeoutSec is raised to it: no file gets a shorter limit than the others'

    # ---- mutants of the runner, each run on the dummy tree
    function Test-RunnerMutant([string]$label, [string]$from, [string]$to, [scriptblock]$probe) {
        $script:mutTotal = $script:mutTotal + 1
        $n = ([regex]::Matches($runnerText, [regex]::Escape($from))).Count
        if ($n -ne 1) { 'FAIL  (mutant) ' + $label + ': the text to change occurs ' + $n + ' times in run_ps_tests.ps1, not once'; $script:fails = $script:fails + 1; return }
        Write-RunnerCopy ($runnerText.Replace($from, $to))
        $ok = $true
        try { $ok = [bool](& $probe) } catch { $ok = $false }
        Write-RunnerCopy $runnerText
        if (-not $ok) { '  ok    (mutant) ' + $label + ' is caught'; $script:mutKilled = $script:mutKilled + 1 }
        else { 'FAIL  (mutant) ' + $label + ' survives its probe'; $script:fails = $script:fails + 1 }
    }
    Test-RunnerMutant 'every-shard-lists-shard-0' '$mine = @($plan[$ShardIndex])' '$mine = @($plan[0])' {
        (Join-Sorted @(Get-ListLabels 1 3)) -ceq (Join-Sorted @($tPlan[1]))
    }
    Test-RunnerMutant 'ps-files-not-filtered-by-shard' '$psTests = @($psTests | Where-Object { $mine -ccontains (''scripts/'' + $_.Name) })' '$psTests = @($psTests)' {
        (Join-Sorted @(Get-RunLabels 1 3)) -ceq (Join-Sorted @($tPlan[1]))
    }
    Test-RunnerMutant 'page-files-not-filtered-by-shard' '$jsTests = @($jsTests | Where-Object { $mine -ccontains (''scripts/'' + $_.Name) })' '$jsTests = @($jsTests)' {
        (Join-Sorted @(Get-RunLabels 0 3)) -ceq (Join-Sorted @($tPlan[0]))
    }
    Test-RunnerMutant 'slow-limit-not-applied' '{ $limitSec = $SlowTimeoutSec }' '{ }' {
        (Get-LimitProblem) -eq ''
    }
    Test-RunnerMutant 'default-shard-count-2' '[int]$ShardCount = 1,' '[int]$ShardCount = 2,' {
        (Get-RunnerParamDefaults ([System.IO.File]::ReadAllText($tRunner)))['ShardCount'] -ceq '1'
    }
    Test-RunnerMutant 'index-at-the-count-accepted' '($ShardIndex -ge $ShardCount)' '($ShardIndex -gt $ShardCount)' {
        $r = Invoke-Runner $tRunner @('-ListOnly', '-ShardCount', '3', '-ShardIndex', '3')
        ($r.code -eq 1) -and (@($r.lines | Where-Object { [string]$_ -cmatch '^FAIL ' }).Count -ge 1)
    }
    Test-RunnerMutant 'slow-limit-below-default-kept' 'if ($SlowTimeoutSec -lt $TimeoutSec) { $SlowTimeoutSec = $TimeoutSec }' '' {
        $r = Invoke-Runner $tRunner @('-ListOnly', '-TimeoutSec', '5', '-SlowTimeoutSec', '1')
        @($r.lines | Where-Object { [string]$_ -clike '*for 5 s)*' }).Count -eq 1
    }
}
finally {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

# ============================================================ (H) CI ============================================================
'-- (H) CI'
$ciPath = Join-Path (Join-Path $root '.github') 'workflows/ci.yml'
$reqPath = Join-Path $scriptsDir 'requirements-tests.txt'
$ciText = [System.IO.File]::ReadAllText($ciPath)
$reqText = ''
if (Test-Path -LiteralPath $reqPath) { $reqText = [System.IO.File]::ReadAllText($reqPath) }

# Regression review rank 30 (tests-02 and py38-02): scripts/requirements-tests.txt carries environment markers, because numpy 2.5.4 needs Python 3.12 or later and the wrappers run on 3.8 and later.
# A line is `name==version` with an optional `; marker`; the only marker this test reads is a chain of `python_version <op> "M.m"` joined by `and` (the only kind the file uses), and a marker it
# cannot read is a problem, not a pass. Pure.
function Get-ReqPins([string]$req) {
    $pins = @()
    foreach ($line in ($req -split "`r?`n")) {
        $t = $line.Trim()
        if (($t -eq '') -or $t.StartsWith('#')) { continue }
        $m = [regex]::Match($t, '^([A-Za-z0-9_.-]+)==([0-9][0-9.]*)\s*(?:;\s*(.+?))?\s*$')
        if ($m.Success) { $pins += @{ pkg = $m.Groups[1].Value; ver = $m.Groups[2].Value; marker = $m.Groups[3].Value; line = $t } }
        else { $pins += @{ pkg = ''; ver = ''; marker = ''; line = $t } }
    }
    return @($pins)
}
# Whether a marker holds for an interpreter version ('3.8'); $null when the marker cannot be read.
function Test-ReqMarker([string]$marker, [string]$pyVersion) {
    if ([string]::IsNullOrWhiteSpace($marker)) { return $true }
    $cur = [version]$pyVersion
    foreach ($term in @($marker -split '\s+and\s+')) {
        $m = [regex]::Match($term.Trim(), '^python_version\s*(>=|<=|==|>|<)\s*"([0-9]+\.[0-9]+)"$')
        if (-not $m.Success) { return $null }
        $c = $cur.CompareTo([version]$m.Groups[2].Value)
        $ok = $false
        switch ($m.Groups[1].Value) { '>=' { $ok = ($c -ge 0) } '<=' { $ok = ($c -le 0) } '==' { $ok = ($c -eq 0) } '>' { $ok = ($c -gt 0) } '<' { $ok = ($c -lt 0) } }
        if (-not $ok) { return $false }
    }
    return $true
}
# Every interpreter the wrappers accept (their floor is 3.8; the newest the repository names is 3.14) gets exactly one pin of each package, and no line is unpinned or unreadable.
$script:reqPythons = @('3.8', '3.9', '3.10', '3.11', '3.12', '3.13', '3.14')
function Get-ReqProblems([string]$req) {
    $p = @()
    $pins = @(Get-ReqPins $req)
    foreach ($pin in $pins) { if ($pin.pkg -eq '') { $p += ('scripts/requirements-tests.txt has a line that is not name==version[; marker]: ' + $pin.line) } }
    foreach ($pkg in @('numpy', 'opencv-python-headless', 'openpyxl')) {
        foreach ($pyv in $script:reqPythons) {
            $n = 0
            foreach ($pin in $pins) {
                if ($pin.pkg -cne $pkg) { continue }
                $h = Test-ReqMarker ([string]$pin.marker) $pyv
                if ($null -eq $h) { $p += ('the marker of ' + $pin.line + ' cannot be read'); continue }
                if ($h) { $n = $n + 1 }
            }
            if ($n -ne 1) { $p += ('scripts/requirements-tests.txt has ' + $n + ' pin(s) of ' + $pkg + ' for Python ' + $pyv + ', not one') }
        }
    }
    return @($p | Select-Object -Unique)
}

function Get-CiProblems([string]$yml, [string]$req, [string[]]$labs) {
    $p = @()
    $m = [regex]::Match($yml, '(?ms)^  ps-tests:[ \t]*\r?\n(.*?)(?=^  \S|\z)')
    if (-not $m.Success) { return @('there is no ps-tests job') }
    $job = $m.Groups[1].Value
    $run = [regex]::Match($job, '(?m)^\s+run:\s*pwsh -NoProfile -File scripts/run_ps_tests\.ps1\b(.*)$')
    if (-not $run.Success) { return @('the job does not run scripts/run_ps_tests.ps1 with pwsh') }
    $runArgs = $run.Groups[1].Value
    $cm = [regex]::Match($runArgs, '-ShardCount\s+([0-9]+)')
    if (-not $cm.Success) { $p += 'the run line has no -ShardCount' }
    if ($runArgs -cnotmatch '-ShardIndex\s+\$\{\{\s*matrix\.shard\s*\}\}') { $p += 'the run line does not pass -ShardIndex ${{ matrix.shard }}' }
    $sm = [regex]::Match($job, '(?m)^\s+shard:\s*\[([0-9,\s]*)\]\s*$')
    $count = 0
    if ($cm.Success) { $count = [int]$cm.Groups[1].Value }
    if (-not $sm.Success) { $p += 'there is no matrix of shard indexes' }
    elseif ($cm.Success) {
        $idx = @($sm.Groups[1].Value -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
        $want = @(0..($count - 1) | ForEach-Object { [string]$_ })
        if (($idx -join ',') -cne ($want -join ',')) { $p += ('the matrix is [' + ($idx -join ', ') + '] and -ShardCount is ' + $count + ': a shard would not run, or run twice') }
    }
    if ($job -cnotmatch '(?m)^\s+fail-fast:\s*false\s*$') { $p += 'fail-fast is not false: one failing shard would cancel the others and hide their results' }
    $tm = [regex]::Match($job, '(?m)^\s+timeout-minutes:\s*([0-9]+)\s*$')
    if (-not $tm.Success) { $p += 'the job has no timeout-minutes' }
    elseif ($cm.Success -and ($count -ge 1)) {
        $plan = Get-TestShardPlan $labs $count
        $hi = (@($plan | ForEach-Object { Get-TestPlanSeconds @($_) }) | Measure-Object -Maximum).Maximum
        $bound = 60.0 * [double]$tm.Groups[1].Value
        if ((2.0 * $hi) -gt $bound) { $p += ('the heaviest shard is planned at ' + $hi + ' s and the job bound is ' + $bound + ' s: less than twice') }
    }
    if ($job -cnotmatch 'uses:\s*actions/setup-python@v[0-9]+') { $p += 'Python is not set up with actions/setup-python' }
    if ($job -cnotmatch 'pip install -r scripts/requirements-tests\.txt') { $p += 'the job does not install scripts/requirements-tests.txt' }
    else {
        if ($job.IndexOf('pip install -r scripts/requirements-tests.txt') -gt $run.Index) { $p += 'the packages are installed after the tests are run' }
    }
    $p += @(Get-ReqProblems $req)
    return @($p)
}

$ciProblems = @(Get-CiProblems $ciText $reqText $labels)
Check ($ciProblems.Count -eq 0) ('the ps-tests job is a matrix of every shard, with the job bound, Python and the pinned packages' + $(if ($ciProblems.Count -gt 0) { ' [' + ($ciProblems -join '; ') + ']' } else { '' }))

function Test-TextMutant([string]$label, [string]$text, [string]$from, [string]$to, [scriptblock]$problemsOf) {
    $script:mutTotal = $script:mutTotal + 1
    $n = ([regex]::Matches($text, [regex]::Escape($from))).Count
    if ($n -ne 1) { 'FAIL  (mutant) ' + $label + ': the text to change occurs ' + $n + ' times, not once'; $script:fails = $script:fails + 1; return }
    $found = @()
    try { $found = @(& $problemsOf $text.Replace($from, $to)) } catch { $found = @('threw: ' + $_.Exception.Message) }
    if ($found.Count -gt 0) { '  ok    (mutant) ' + $label + ' is caught: ' + $found[0]; $script:mutKilled = $script:mutKilled + 1 }
    else { 'FAIL  (mutant) ' + $label + ' survives'; $script:fails = $script:fails + 1 }
}
$ciProbe = { param($t) Get-CiProblems $t $reqText $labels }
Test-TextMutant 'a-shard-missing-from-the-matrix' $ciText 'shard: [0, 1, 2]' 'shard: [0, 1]' $ciProbe
Test-TextMutant 'fail-fast-on' $ciText 'fail-fast: false' 'fail-fast: true' $ciProbe
Test-TextMutant 'index-not-passed' $ciText '-ShardIndex ${{ matrix.shard }}' '-ShardIndex 0' $ciProbe
Test-TextMutant 'count-differs-from-the-matrix' $ciText '-ShardCount 3 -ShardIndex ${{' '-ShardCount 4 -ShardIndex ${{' $ciProbe
Test-TextMutant 'job-bound-too-tight' $ciText 'timeout-minutes: 45' 'timeout-minutes: 20' $ciProbe
Test-TextMutant 'packages-not-installed-from-the-file' $ciText 'pip install -r scripts/requirements-tests.txt' 'pip install numpy' $ciProbe
Test-TextMutant 'python-not-set-up' $ciText 'uses: actions/setup-python@v5' 'uses: actions/cache@v4' $ciProbe
$reqProbe = { param($t) Get-CiProblems $ciText $t $labels }
Test-TextMutant 'package-not-pinned' $reqText 'openpyxl==' 'openpyxl>=' $reqProbe
# Regression review rank 30: the markers. The file as it is gives every interpreter from 3.8 to 3.14 exactly one numpy; a tier dropped, two tiers overlapping, a marker removed (one unmarked numpy line
# next to the others) and a marker the test cannot read are each caught.
Test-TextMutant 'numpy-3.8-tier-dropped' $reqText "numpy==1.24.4; python_version < `"3.9`"" '' $reqProbe
Test-TextMutant 'numpy-tiers-overlap' $reqText "python_version < `"3.9`"" "python_version < `"3.10`"" $reqProbe
Test-TextMutant 'numpy-marker-removed' $reqText "numpy==2.5.4; python_version >= `"3.12`"" 'numpy==2.5.4' $reqProbe
Test-TextMutant 'numpy-marker-unreadable' $reqText "numpy==2.5.4; python_version >= `"3.12`"" "numpy==2.5.4; platform_system == `"Linux`"" $reqProbe
Check ((Test-ReqMarker 'python_version >= "3.9" and python_version < "3.12"' '3.10') -and (-not (Test-ReqMarker 'python_version >= "3.9" and python_version < "3.12"' '3.12')) -and (Test-ReqMarker 'python_version < "3.9"' '3.8') -and (-not (Test-ReqMarker 'python_version < "3.9"' '3.10'))) 'the marker reader compares versions as versions (3.10 is later than 3.9)'

# ============================================================ (I) Python coverage ============================================================
'-- (I) Python'
function Find-PyTestFiles([string]$dir, [string]$rel) {
    foreach ($e in @(Get-ChildItem -LiteralPath $dir -Force)) {
        if ($e.PSIsContainer) {
            if (@('.git', 'target', 'node_modules', '__pycache__', '.venv', 'venv') -ccontains $e.Name) { continue }
            Find-PyTestFiles $e.FullName ($rel + $e.Name + '/')
        } elseif ($e.Name -clike 'test_*.py') {
            $rel + $e.Name
        }
    }
}
$pyOnDisk = @(Find-PyTestFiles $root '')
Check ($pyOnDisk.Count -ge 18) ('the repository holds ' + $pyOnDisk.Count + ' test_*.py files')

function Get-QuotedList([string]$text, [string]$varName) {
    $m = [regex]::Match($text, '(?m)^\$' + [regex]::Escape($varName) + '\s*=\s*@\(([^)]*)\)')
    if (-not $m.Success) { return $null }
    return @([regex]::Matches($m.Groups[1].Value, "'([^']*)'") | ForEach-Object { $_.Groups[1].Value })
}

function Get-PyCoverageProblems([string]$headText, [hashtable]$wrappers, [string[]]$onDisk) {
    $p = @()
    $folders = Get-QuotedList $headText 'folders'
    if ($null -eq $folders) { return @('test_head_plc_python.ps1 has no $folders list') }
    if ($headText -cnotmatch "Invoke-PyUnittest \`$python \`$dir 'test_\*\.py'") { $p += 'test_head_plc_python.ps1 does not discover with the pattern test_*.py' }
    $listed = @{}
    foreach ($name in $wrappers.Keys) {
        $files = Get-QuotedList $wrappers[$name] 'files'
        if ($null -eq $files) { $p += ($name + ' has no $files list'); continue }
        foreach ($f in $files) {
            if ($listed.ContainsKey($f)) { $p += ($f + ' is run by ' + $listed[$f] + ' and by ' + $name) } else { $listed[$f] = $name }
        }
    }
    foreach ($f in $onDisk) {
        $parts = $f -split '/'
        if (($parts.Count -eq 3) -and ($parts[0] -ceq 'head-plc')) {
            if ($folders -cnotcontains $parts[1]) { $p += ($f + ' is in a folder test_head_plc_python.ps1 does not run') }
        } elseif (($parts.Count -eq 2) -and ($parts[0] -ceq 'scripts')) {
            if (-not $listed.ContainsKey($parts[1])) { $p += ($f + ' is run by no wrapper') }
        } else {
            $p += ($f + ' is outside every folder a wrapper runs')
        }
    }
    foreach ($f in $listed.Keys) {
        if ($onDisk -cnotcontains ('scripts/' + $f)) { $p += ('a wrapper lists ' + $f + ' and there is no such file in scripts/') }
    }
    return @($p)
}
$wrapperNames = @('test_python_scripts.ps1', 'test_python_vision.ps1', 'test_python_camera.ps1')
$wrapperTexts = @{}
foreach ($w in $wrapperNames) {
    $wp = Join-Path $scriptsDir $w
    if (Test-Path -LiteralPath $wp) { $wrapperTexts[$w] = [System.IO.File]::ReadAllText($wp) } else { $wrapperTexts[$w] = '' }
}
$headWrapper = [System.IO.File]::ReadAllText((Join-Path $scriptsDir 'test_head_plc_python.ps1'))
# Regression review rank 30: the remedy a wrapper prints for a missing module is the lib's Get-PyInstallHint (the one requirements file, and the version of the python asked), not a line of its own.
$hintProbe = { param($t) @(if ($t -cnotlike '*(Get-PyInstallHint $python $found.version)*') { 'a wrapper does not print Get-PyInstallHint' }) }
foreach ($w in $wrapperNames) { Check (@(& $hintProbe $wrapperTexts[$w]).Count -eq 0) ($w + ' prints the lib''s Get-PyInstallHint for a missing module') }
Test-TextMutant 'wrapper-prints-its-own-remedy' $wrapperTexts['test_python_vision.ps1'] '(Get-PyInstallHint $python $found.version)' "`$python + ' -m pip install -r scripts/requirements-tests.txt'" $hintProbe
$covProblems = @(Get-PyCoverageProblems $headWrapper $wrapperTexts $pyOnDisk)
Check ($covProblems.Count -eq 0) ('every test_*.py of the repository is run by exactly one wrapper' + $(if ($covProblems.Count -gt 0) { ' [' + ($covProblems -join '; ') + ']' } else { '' }))
$covProbeHead = { param($t) Get-PyCoverageProblems $t $wrapperTexts $pyOnDisk }
Test-TextMutant 'a-head-plc-folder-dropped' $headWrapper "`$folders = @('host', 'tools', 'ladder')" "`$folders = @('host', 'tools')" $covProbeHead
Test-TextMutant 'head-plc-pattern-narrowed-again' $headWrapper "Invoke-PyUnittest `$python `$dir 'test_*.py'" "Invoke-PyUnittest `$python `$dir 'test_head_*.py'" $covProbeHead
$covProbeW = { param($t) $w2 = @{}; foreach ($k in $wrapperTexts.Keys) { $w2[$k] = $wrapperTexts[$k] }; $w2['test_python_vision.ps1'] = $t; Get-PyCoverageProblems $headWrapper $w2 $pyOnDisk }
Test-TextMutant 'a-vision-file-dropped' $wrapperTexts['test_python_vision.ps1'] "'test_focus_metric.py', 'test_tip_select.py', 'test_vision_core.py'" "'test_focus_metric.py', 'test_tip_select.py'" $covProbeW
Test-TextMutant 'a-file-run-twice' $wrapperTexts['test_python_vision.ps1'] "'test_focus_metric.py', 'test_tip_select.py', 'test_vision_core.py'" "'test_focus_metric.py', 'test_tip_select.py', 'test_vision_core.py', 'test_camera_v2.py'" $covProbeW

# ============================================================ (J) the verdicts, on real Python ============================================================
'-- (J) the verdicts of scripts/lib/py_tests.ps1, on real Python'
$py = Find-TestPython
Check ($null -ne $py) 'a Python 3.8 or later is found (a Python that is not found is a FAIL, never a skip)'
$pyTmp = Join-Path ([System.IO.Path]::GetTempPath()) ('run-shards-py-' + [guid]::NewGuid().ToString('N'))
$pyLibText = [System.IO.File]::ReadAllText($pyLibPath)

# All the probes of this section, given the text of py_tests.ps1 (the real one, or a mutant); returns name -> bool, true when it behaves as it should.
function Invoke-PyProbes([string]$libText, [string]$tmpDir) {
    return (& {
        param([string]$t, [string]$d)
        . ([scriptblock]::Create($t))
        $r = [ordered]@{}
        $found = Find-TestPython
        $r['finds-a-python'] = ($null -ne $found)
        if ($null -eq $found) { return $r }
        $pyexe = $found.path
        $write = { param($sub, $name, $body) $dir = Join-Path $d $sub; New-Item -ItemType Directory -Path $dir -Force | Out-Null; [System.IO.File]::WriteAllText((Join-Path $dir $name), $body); return $dir }
        $okDir = & $write 'ut_ok' 'test_a.py' "import unittest`nclass T(unittest.TestCase):`n    def test_a(self):`n        self.assertTrue(True)`nif __name__ == '__main__':`n    unittest.main()`n"
        $failDir = & $write 'ut_fail' 'test_a.py' "import unittest`nclass T(unittest.TestCase):`n    def test_a(self):`n        self.assertTrue(False)`n"
        $skipDir = & $write 'ut_skip' 'test_a.py' "import unittest`nclass T(unittest.TestCase):`n    @unittest.skip('why')`n    def test_a(self):`n        pass`n    def test_b(self):`n        pass`n"
        $noneDir = & $write 'ut_none' 'helper.py' "x = 1`n"
        # Regression review rank 29: a test that prints a name with an arrow and a Persian digit, run the way a Windows machine with a cp1252 (or cp1256) ANSI code page runs it. Without `-X utf8` such an interpreter
        # encodes a piped stdout with the code page; this machine is UTF-8, so the case says so itself: unless `-X utf8` is in sys._xoptions (the command line gave it; -I does not clear it, and PYTHONUTF8 is ignored under -I)
        # it puts a cp1252 writer over stdout, as that interpreter would have. Its print then raises UnicodeEncodeError, the file exits 1, and the wrapper reports a failure.
        $emulate = "import io, sys`nif 'utf8' not in sys._xoptions:`n    sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding='cp1252', errors='strict', line_buffering=True)`n"
        $arrowDir = & $write 'ut_arrow' 'test_a.py' ($emulate + "import unittest`nclass T(unittest.TestCase):`n    def test_a(self):`n        print('arrow \u2194 persian \u06f3')`n        self.assertTrue(True)`n")
        $ok = Invoke-PyUnittest $pyexe $okDir 'test_*.py'
        $r['unittest-good-is-counted'] = (($ok.code -eq 0) -and ($ok.ran -eq 1) -and ($ok.skipped -eq 0) -and ((Get-PyUnittestProblem $ok 'x') -eq ''))
        $fl = Invoke-PyUnittest $pyexe $failDir 'test_*.py'
        $r['unittest-failing-is-a-problem'] = (($fl.code -ne 0) -and ((Get-PyUnittestProblem $fl 'x') -ne ''))
        $sk = Invoke-PyUnittest $pyexe $skipDir 'test_*.py'
        $r['unittest-skipped-is-counted'] = (($sk.skipped -ge 1) -and ((Get-PyUnittestProblem $sk 'x') -ne ''))
        $nn = Invoke-PyUnittest $pyexe $noneDir 'test_*.py'
        $r['unittest-no-test-is-a-problem'] = ((Get-PyUnittestProblem $nn 'x') -ne '')
        $ar = Invoke-PyUnittest $pyexe $arrowDir 'test_*.py'
        $r['unittest-prints-a-name-a-cp1252-console-cannot-hold'] = (($ar.code -eq 0) -and ($ar.ran -eq 1) -and ((Get-PyUnittestProblem $ar 'x') -eq ''))
        $hint = Get-PyInstallHint 'py' '3.8.20'
        $r['install-hint-names-the-file-and-the-python'] = (($hint -clike '*scripts/requirements-tests.txt*') -and ($hint -clike '*Python 3.8.20*') -and ($hint -clike 'py -m pip install -r *'))
        $r['verdict-zero-tests-with-exit-0'] = ((Get-PyUnittestProblem @{ code = 0; ran = 0; skipped = 0; lines = @() } 'x') -ne '')
        $r['verdict-skipped-with-exit-0'] = ((Get-PyUnittestProblem @{ code = 0; ran = 3; skipped = 1; lines = @() } 'x') -ne '')
        $r['verdict-exit-1-with-tests'] = ((Get-PyUnittestProblem @{ code = 1; ran = 3; skipped = 0; lines = @() } 'x') -ne '')
        $scripts = @{
            good = "print('PASS  a')`nprint('PASS  b')`n"
            ok_style = "print('  ok    a')`nprint('all 1 tests passed')`n"
            failline = "print('PASS  a')`nprint('FAIL  b  [why]')`n"
            failed = "print('PASS  a')`nprint('FAILED: b')`n"
            exit1 = "import sys`nprint('PASS  a')`nsys.exit(1)`n"
            nothing = "x = 1`n"
            skipline = "print('PASS  a')`nprint('SKIP  something is not installed')`n"
            arrow = ($emulate + "print('PASS  arrow \u2194 persian \u06f3')`n")
        }
        $res = @{}
        foreach ($k in $scripts.Keys) {
            $sd = & $write ('sc_' + $k) 'test_s.py' $scripts[$k]
            $res[$k] = Invoke-PyScript $pyexe (Join-Path $sd 'test_s.py') @()
        }
        $r['script-good-passes'] = ((Get-PyScriptProblem $res['good'] 's') -eq '') -and ($res['good'].passes -eq 2)
        $r['script-ok-style-passes'] = ((Get-PyScriptProblem $res['ok_style'] 's') -eq '')
        $r['script-FAIL-line-is-a-problem'] = ($res['failline'].fails -eq 1) -and ((Get-PyScriptProblem $res['failline'] 's') -ne '')
        $r['script-FAILED-line-is-a-problem'] = ((Get-PyScriptProblem $res['failed'] 's') -ne '')
        $r['script-exit-1-is-a-problem'] = ((Get-PyScriptProblem $res['exit1'] 's') -ne '')
        $r['script-no-PASS-line-is-a-problem'] = ((Get-PyScriptProblem $res['nothing'] 's') -ne '')
        $r['script-SKIP-line-is-a-problem'] = ($res['skipline'].skips -eq 1) -and ((Get-PyScriptProblem $res['skipline'] 's') -ne '')
        $r['script-prints-a-name-a-cp1252-console-cannot-hold'] = ($res['arrow'].code -eq 0) -and ($res['arrow'].passes -eq 1) -and ((Get-PyScriptProblem $res['arrow'] 's') -eq '')
        $r['verdict-script-zero-passes'] = ((Get-PyScriptProblem @{ code = 0; passes = 0; fails = 0; skips = 0; lines = @() } 's') -ne '')
        $r['verdict-script-fail-with-exit-0'] = ((Get-PyScriptProblem @{ code = 0; passes = 5; fails = 1; skips = 0; lines = @() } 's') -ne '')
        $r['verdict-script-skip-with-exit-0'] = ((Get-PyScriptProblem @{ code = 0; passes = 5; fails = 0; skips = 1; lines = @() } 's') -ne '')
        $r['verdict-script-exit-1'] = ((Get-PyScriptProblem @{ code = 1; passes = 5; fails = 0; skips = 0; lines = @() } 's') -ne '')
        $miss = @(Get-MissingPyModules $pyexe @('json', 'no_such_module_for_this_test'))
        $r['missing-module-is-named'] = (($miss.Count -eq 1) -and ($miss[0] -ceq 'no_such_module_for_this_test'))
        $none = @(Get-MissingPyModules $pyexe @('json', 'os'))
        $r['no-missing-module-is-empty'] = ($none.Count -eq 0)
        return $r
    } $libText $tmpDir)
}

try {
    New-Item -ItemType Directory -Path $pyTmp -Force | Out-Null
    $probes = Invoke-PyProbes $pyLibText (Join-Path $pyTmp 'real')
    $bad = @($probes.Keys | Where-Object { -not $probes[$_] })
    Check (($probes.Count -ge 20) -and ($bad.Count -eq 0)) ('the verdicts behave: a good run passes; a failing test, a skipped test, no test, a FAIL or FAILED line, a SKIP line, no PASS line and a missing module do not (' + $probes.Count + ' probes)' + $(if ($bad.Count -gt 0) { ' [failed: ' + ($bad -join ', ') + ']' } else { '' }))
    $mi = 0
    function Test-PyMutant([string]$label, [string]$from, [string]$to) {
        $script:mutTotal = $script:mutTotal + 1
        $n = ([regex]::Matches($pyLibText, [regex]::Escape($from))).Count
        if ($n -ne 1) { 'FAIL  (mutant) ' + $label + ': the text to change occurs ' + $n + ' times in py_tests.ps1, not once'; $script:fails = $script:fails + 1; return }
        $script:mi = $script:mi + 1
        $pr = $null
        try { $pr = Invoke-PyProbes ($pyLibText.Replace($from, $to)) (Join-Path $pyTmp ('mut' + $script:mi)) } catch { $pr = $null }
        $badM = @()
        if ($null -eq $pr) { $badM = @('threw') } else { $badM = @($pr.Keys | Where-Object { -not $pr[$_] }) }
        if ($badM.Count -gt 0) { '  ok    (mutant) ' + $label + ' is caught by ' + $badM[0]; $script:mutKilled = $script:mutKilled + 1 }
        else { 'FAIL  (mutant) ' + $label + ' survives all the probes'; $script:fails = $script:fails + 1 }
    }
    Test-PyMutant 'unittest-exit-code-ignored' 'if ($r.code -ne 0) { return "unittest exited "' 'if ($false) { return "unittest exited "'
    Test-PyMutant 'unittest-zero-tests-pass' 'if ($r.ran -lt 1)' 'if ($r.ran -lt 0)'
    Test-PyMutant 'unittest-skipped-pass' 'if ($r.skipped -gt 0)' 'if ($r.skipped -gt 99)'
    Test-PyMutant 'unittest-skipped-not-counted' "'\bskipped\b'" "'\bskippedX\b'"
    Test-PyMutant 'unittest-ran-not-read' "'^Ran ([0-9]+) tests?\b'" "'^Ranx ([0-9]+) tests?\b'"
    Test-PyMutant 'script-exit-code-ignored' 'if ($r.code -ne 0) { return $name + " exited "' 'if ($false) { return $name + " exited "'
    Test-PyMutant 'script-FAIL-line-passes' 'if ($r.fails -gt 0)' 'if ($r.fails -gt 99)'
    Test-PyMutant 'script-SKIP-line-passes' 'if ($r.skips -gt 0)' 'if ($r.skips -gt 99)'
    Test-PyMutant 'script-without-PASS-passes' 'if ($r.passes -lt 1)' 'if ($r.passes -lt 0)'
    Test-PyMutant 'script-FAIL-not-counted' "'^\s*FAIL'" "'^\s*FAILX'"
    Test-PyMutant 'script-ok-style-not-counted' "'^\s*(PASS|ok)\s'" "'^\s*(PASS)\s'"
    Test-PyMutant 'script-SKIP-not-counted' "'^\s*SKIP'" "'^\s*SKIPX'"
    Test-PyMutant 'missing-module-not-reported' 'if ($LASTEXITCODE -ne 0) { $missing += $m }' 'if ($LASTEXITCODE -eq 99) { $missing += $m }'
    Test-PyMutant 'old-python-accepted' '-ge 3008' '-ge 99008'
    # Regression review rank 29: the options of every python of the wrapper, without -X utf8. The two arrow probes (a unittest folder and a script) must fail on it.
    Test-PyMutant 'utf8-mode-dropped' "return @('-I', '-X', 'utf8')" "return @('-I')"
}
finally {
    if (Test-Path -LiteralPath $pyTmp) { Remove-Item -LiteralPath $pyTmp -Recurse -Force -ErrorAction SilentlyContinue }
}

# ============================================================ (L) the timing bound ============================================================
# scripts/lib/timing_bound.ps1 (r1-68): the bound that scripts/test_stop_sentinel.ps1 and scripts/test_cycle_http.ps1 use instead of an absolute 50, 100 or 200 ms.
'-- (L) scripts/lib/timing_bound.ps1'
$timingPath = Join-Path $libDir 'timing_bound.ps1'
$timingText = [System.IO.File]::ReadAllText($timingPath)
function Invoke-TimingProbes([string]$text) {
    return (& {
        param([string]$t)
        . ([scriptblock]::Create($t))
        $r = [ordered]@{}
        try {
            $r['median-of-an-odd-count-is-the-middle'] = ((Get-TimingMedianMs @(3.0, 1.0, 2.0)) -eq 2.0)
            $r['median-of-an-even-count-is-the-mean-of-the-middle-two'] = ((Get-TimingMedianMs @(4.0, 1.0, 3.0, 2.0)) -eq 2.5)
            $r['median-of-one-sample-is-it'] = ((Get-TimingMedianMs @(7.5)) -eq 7.5)
            $r['median-of-no-sample-is-0'] = ((Get-TimingMedianMs @()) -eq 0.0)
            $r['median-ignores-failed-samples'] = ((Get-TimingMedianMs @(-1.0, 5.0, 7.0, -1.0)) -eq 6.0)
            $r['a-fast-machine-gets-the-floor'] = ((Get-TimingBoundMs @(0.2, 0.2, 0.3)) -eq 250.0)
            $r['a-slower-machine-gets-30-times-the-median'] = ((Get-TimingBoundMs @(10.0, 10.0, 10.0)) -eq 300.0)
            $r['a-very-slow-machine-gets-the-cap'] = ((Get-TimingBoundMs @(100.0, 100.0, 100.0)) -eq 1000.0)
            $r['no-sample-gets-the-cap'] = ((Get-TimingBoundMs @()) -eq 1000.0)
            $r['only-failed-samples-get-the-cap'] = ((Get-TimingBoundMs @(-1.0, -1.0)) -eq 1000.0)
            $r['a-failed-sample-does-not-lower-the-bound'] = ((Get-TimingBoundMs @(-1.0, 10.0, 10.0, 10.0)) -eq 300.0)
            $r['the-median-not-the-mean-sets-the-bound'] = ((Get-TimingBoundMs @(10.0, 10.0, 10.0, 500.0, 500.0)) -eq 300.0)
            $r['the-bound-is-never-below-the-floor-or-above-the-cap'] = (((Get-TimingBoundMs @(0.0)) -ge 250.0) -and ((Get-TimingBoundMs @(1.0e6)) -le 1000.0))
            # Rank 20: the tight bound is the same function with the tight factor, floor and cap, and the best-of verdict judges a set of measured STOPs against it.
            $r['the-tight-bound-is-10-times-the-median-not-below-60'] = (((Get-TimingBoundMs @(0.3, 0.3, 0.4) 10.0 60.0 1000.0) -eq 60.0) -and ((Get-TimingBoundMs @(8.0, 8.0, 8.0) 10.0 60.0 1000.0) -eq 80.0) -and ((Get-TimingBoundMs @(50.0, 50.0, 50.0) 10.0 60.0 1000.0) -eq 500.0))
            $r['the-tight-bound-with-no-baseline-is-the-cap'] = ((Get-TimingBoundMs @() 10.0 60.0 1000.0) -eq 1000.0)
            $r['best-of-five-quiet-samples-passes'] = ((Get-BestOfVerdict @(5.0, 4.0, 6.0, 3.0, 7.0) 60.0).ok -eq $true)
            $r['best-of-five-samples-all-200-ms-fails'] = ((Get-BestOfVerdict @(200.0, 210.0, 205.0, 220.0, 201.0) 60.0).ok -eq $false)
            $r['best-of-lets-a-stall-through-when-one-sample-is-quick'] = ((Get-BestOfVerdict @(4.0, 300.0, 280.0, 400.0, 350.0) 60.0).ok -eq $true)
            $r['best-of-fails-a-worst-sample-over-the-cap'] = ((Get-BestOfVerdict @(5.0, 4.0, 1500.0, 3.0, 7.0) 60.0).ok -eq $false)
            $r['best-of-fails-a-measurement-with-no-frame'] = ((Get-BestOfVerdict @(5.0, -1.0, 6.0, 3.0, 7.0) 60.0).ok -eq $false)
            $r['best-of-fails-too-few-samples'] = ((Get-BestOfVerdict @(5.0, 4.0) 60.0).ok -eq $false)
            $r['best-of-bound-is-exclusive-for-the-best'] = (((Get-BestOfVerdict @(60.0, 70.0, 80.0) 60.0).ok -eq $false) -and ((Get-BestOfVerdict @(59.9, 70.0, 80.0) 60.0).ok -eq $true))
            $r['best-of-reports-the-best-and-the-worst'] = ((Get-BestOfVerdict @(5.0, 4.0, 6.0, 3.0, 7.0) 60.0).best -eq 3.0) -and ((Get-BestOfVerdict @(5.0, 4.0, 6.0, 3.0, 7.0) 60.0).worst -eq 7.0)
            $r['best-of-says-why-it-failed'] = (([string](Get-BestOfVerdict @(200.0, 210.0, 205.0) 60.0).why) -like '*tight bound*')
        } catch { $r['probes-did-not-throw'] = $false }
        return $r
    } $text)
}
$tp = Invoke-TimingProbes $timingText
$tpBad = @($tp.Keys | Where-Object { -not $tp[$_] })
Check (($tp.Count -ge 22) -and ($tpBad.Count -eq 0)) ('the timing bound is 30 x the median of the baseline, between 250 and 1000 ms, 1000 with no baseline; the tight best-of verdict (' + $tp.Count + ' probes)' + $(if ($tpBad.Count -gt 0) { ' [failed: ' + ($tpBad -join ', ') + ']' } else { '' }))
$sentinelText = [System.IO.File]::ReadAllText((Join-Path $scriptsDir 'test_stop_sentinel.ps1'))
$httpText = [System.IO.File]::ReadAllText((Join-Path $scriptsDir 'test_cycle_http.ps1'))
Check (($sentinelText -clike '*lib/timing_bound.ps1*') -and ($httpText -clike '*lib/timing_bound.ps1*')) 'the two timing tests use the bound'
# Rank 20: the sentinel test holds the best of its STOPs to the tight bound, with a floor of at most 80 ms (the report names 60 to 80), and asks the verdict function.
$floorHit = [regex]::Match($sentinelText, '(?m)^\$tightFloorMs = (\d+(\.\d+)?)\s*$')
Check ($floorHit.Success -and ([double]$floorHit.Groups[1].Value -le 80.0) -and ([double]$floorHit.Groups[1].Value -ge 20.0)) 'rank 20: test_stop_sentinel.ps1 holds the best of its STOPs to a tight floor of 20 to 80 ms' $(if ($floorHit.Success) { 'floor ' + $floorHit.Groups[1].Value } else { 'no $tightFloorMs line' })
Check (([regex]::Matches($sentinelText, 'Get-BestOfVerdict')).Count -ge 3) 'rank 20: test_stop_sentinel.ps1 judges its measured STOPs with Get-BestOfVerdict (the real door twice, and the two latency mutants)'
$absolute = @()
foreach ($pair in @(@('test_stop_sentinel.ps1', $sentinelText), @('test_cycle_http.ps1', $httpText))) {
    foreach ($m in [regex]::Matches([string]$pair[1], '(?m)^(?!\s*#).*-lt\s+(50|100|200)\b.*$')) { $absolute += ($pair[0] + ': ' + $m.Value.Trim().Substring(0, [Math]::Min(100, $m.Value.Trim().Length))) }
}
Check ($absolute.Count -eq 0) ('neither timing test compares a measured time with an absolute 50, 100 or 200 ms' + $(if ($absolute.Count -gt 0) { ' [' + ($absolute -join '; ') + ']' } else { '' }))
function Test-TimingMutant([string]$label, [string]$from, [string]$to) {
    $script:mutTotal = $script:mutTotal + 1
    $n = ([regex]::Matches($timingText, [regex]::Escape($from))).Count
    if ($n -ne 1) { 'FAIL  (mutant) ' + $label + ': the text to change occurs ' + $n + ' times in timing_bound.ps1, not once'; $script:fails = $script:fails + 1; return }
    $pr = $null
    try { $pr = Invoke-TimingProbes ($timingText.Replace($from, $to)) } catch { $pr = $null }
    $badM = @()
    if ($null -eq $pr) { $badM = @('threw') } else { $badM = @($pr.Keys | Where-Object { -not $pr[$_] }) }
    if ($badM.Count -gt 0) { '  ok    (mutant) ' + $label + ' is caught by ' + $badM[0]; $script:mutKilled = $script:mutKilled + 1 }
    else { 'FAIL  (mutant) ' + $label + ' survives all the probes'; $script:fails = $script:fails + 1 }
}
Test-TimingMutant 'median-index-off-by-one' 'return [double]$a[[int](($n - 1) / 2)]' 'return [double]$a[[int]($n / 2)]'
Test-TimingMutant 'even-median-not-averaged' 'return ([double]$a[[int]($n / 2) - 1] + [double]$a[[int]($n / 2)]) / 2.0' 'return [double]$a[[int]($n / 2)]'
Test-TimingMutant 'median-of-unsorted-values' '[System.Array]::Sort($a)' '[void]$a'
Test-TimingMutant 'failed-samples-kept-in-the-median' '$v = @($values | Where-Object { $_ -ge 0 })' '$v = @($values)'
Test-TimingMutant 'failed-samples-kept-in-the-bound' '$usable = @($samplesMs | Where-Object { $_ -ge 0 })' '$usable = @($samplesMs)'
Test-TimingMutant 'no-sample-gets-the-floor' 'if ($usable.Count -eq 0) { return $capMs }' 'if ($usable.Count -eq 0) { return $floorMs }'
Test-TimingMutant 'factor-3' '[double]$factor = 30.0' '[double]$factor = 3.0'
Test-TimingMutant 'floor-not-applied' 'if ($b -lt $floorMs) { $b = $floorMs }' ''
Test-TimingMutant 'cap-not-applied' 'if ($b -gt $capMs) { $b = $capMs }' ''
Test-TimingMutant 'floor-above-cap-order' '[double]$floorMs = 250.0' '[double]$floorMs = 2500.0'
Test-TimingMutant 'best-of-judges-the-worst-against-the-tight-bound' 'elseif ($best -ge $tightBoundMs)' 'elseif ($worst -ge $tightBoundMs)'
Test-TimingMutant 'best-of-has-no-tight-bound' 'elseif ($best -ge $tightBoundMs)' 'elseif ($false)'
Test-TimingMutant 'best-of-bound-inclusive' 'elseif ($best -ge $tightBoundMs)' 'elseif ($best -gt $tightBoundMs)'
Test-TimingMutant 'best-of-has-no-cap-on-the-worst' 'elseif ($worst -ge $worstCapMs)' 'elseif ($false)'
Test-TimingMutant 'best-of-ignores-a-measurement-with-no-frame' 'elseif ($failed -gt 0)' 'elseif ($false)'
Test-TimingMutant 'best-of-ignores-the-sample-count' 'if ($n -lt $minSamples)' 'if ($false)'
Test-TimingMutant 'best-of-worst-is-the-minimum' '$worst = [double]($usable | Measure-Object -Maximum).Maximum' '$worst = [double]($usable | Measure-Object -Minimum).Minimum'
Test-TimingMutant 'mean-instead-of-median' '$b = $factor * (Get-TimingMedianMs $usable)' '$b = $factor * (($usable | Measure-Object -Average).Average)'

# ============================================================ (K) mutants of the plan ============================================================
# Run last: each mutant dot-sources a changed copy of lib/test_shards.ps1 in a child scope; the real one is loaded again at the end.
'-- (K) mutants of scripts/lib/test_shards.ps1'
$libText = [System.IO.File]::ReadAllText($libPath)

# Probes on a synthetic table, so that they do not move with the real weights. Seven files, two shards: by hand, heaviest first onto the lightest shard (ties to the lowest):
#   z 100 -> shard 0 [100,0]; y 60 -> shard 1 [100,60]; x 50 -> shard 1 [100,110]; w 40 -> shard 0 [140,110]; v 30 -> shard 1 [140,140]; u 20 -> tie, shard 0 [160,140];
#   t (the default weight) -> shard 1. Shard 0 = z, w, u and shard 1 = y, x, v, t, each listed in name order: u,w,z and t,v,x,y.
function Invoke-PlanProbes([string]$text) {
    return (& {
        param([string]$t)
        . ([scriptblock]::Create($t))
        $r = [ordered]@{}
        $script:TestShardWeights = @{
            'scripts/test_z.ps1' = 100; 'scripts/test_y.ps1' = 60; 'scripts/test_x.ps1' = 50; 'scripts/test_w.ps1' = 40; 'scripts/test_v.ps1' = 30; 'scripts/test_u.ps1' = 20
        }
        $L = @('scripts/test_t.ps1', 'scripts/test_u.ps1', 'scripts/test_v.ps1', 'scripts/test_w.ps1', 'scripts/test_x.ps1', 'scripts/test_y.ps1', 'scripts/test_z.ps1')
        $flat = { param($plan) $parts = @(); for ($i = 0; $i -lt $plan.Count; $i++) { $parts += (([string[]]@($plan[$i])) -join ',') }; return ($parts -join '|') }
        try { $r['plan-of-two-is-the-hand-worked-one'] = ((& $flat (Get-TestShardPlan $L 2)) -ceq 'scripts/test_u.ps1,scripts/test_w.ps1,scripts/test_z.ps1|scripts/test_t.ps1,scripts/test_v.ps1,scripts/test_x.ps1,scripts/test_y.ps1') } catch { $r['plan-of-two-is-the-hand-worked-one'] = $false }
        try {
            $p1 = Get-TestShardPlan $L 1
            $p0 = Get-TestShardPlan $L 0
            $r['a-count-of-1-is-one-shard-of-all'] = (($p1.Count -eq 1) -and (@($p1[0]).Count -eq 7))
            $r['a-count-of-0-is-one-shard-of-all'] = (($p0.Count -eq 1) -and (@($p0[0]).Count -eq 7))
        } catch { $r['a-count-of-1-is-one-shard-of-all'] = $false; $r['a-count-of-0-is-one-shard-of-all'] = $false }
        try {
            $p9 = Get-TestShardPlan $L 9
            $n = 0
            foreach ($s in $p9) { $n += @($s).Count }
            $r['more-shards-than-files-keep-each-file-once'] = (($p9.Count -eq 9) -and ($n -eq 7))
        } catch { $r['more-shards-than-files-keep-each-file-once'] = $false }
        try {
            $o = @(Get-TestWeightOrder @('scripts/test_q.ps1', 'scripts/test_p.ps1', 'scripts/test_z.ps1'))
            $r['order-is-heaviest-first-then-name'] = (($o -join ',') -ceq 'scripts/test_z.ps1,scripts/test_p.ps1,scripts/test_q.ps1')
        } catch { $r['order-is-heaviest-first-then-name'] = $false }
        try {
            $s = @(Get-TestSlowSet $L)
            $r['slow-set-is-the-heaviest-five'] = (($s.Count -eq 5) -and (($s -join ',') -ceq 'scripts/test_z.ps1,scripts/test_y.ps1,scripts/test_x.ps1,scripts/test_w.ps1,scripts/test_v.ps1'))
            $few = @(Get-TestSlowSet @('scripts/test_z.ps1', 'scripts/test_y.ps1'))
            $r['slow-set-of-fewer-files-is-all-of-them'] = ($few.Count -eq 2)
        } catch { $r['slow-set-is-the-heaviest-five'] = $false; $r['slow-set-of-fewer-files-is-all-of-them'] = $false }
        $r['an-unlisted-file-weighs-something'] = ((Get-TestWeight 'scripts/test_unlisted.ps1') -gt 0)
        $r['seconds-of-a-shard-are-the-sum'] = ((Get-TestPlanSeconds @('scripts/test_z.ps1', 'scripts/test_y.ps1')) -eq 160)
        return $r
    } $text)
}
$planProbes = Invoke-PlanProbes $libText
$planBad = @($planProbes.Keys | Where-Object { -not $planProbes[$_] })
Check (($planProbes.Count -ge 9) -and ($planBad.Count -eq 0)) ('the plan functions behave on a synthetic table, worked by hand (' + $planProbes.Count + ' probes)' + $(if ($planBad.Count -gt 0) { ' [failed: ' + ($planBad -join ', ') + ']' } else { '' }))
function Test-PlanMutant([string]$label, [string]$from, [string]$to) {
    $script:mutTotal = $script:mutTotal + 1
    $n = ([regex]::Matches($libText, [regex]::Escape($from))).Count
    if ($n -ne 1) { 'FAIL  (mutant) ' + $label + ': the text to change occurs ' + $n + ' times in test_shards.ps1, not once'; $script:fails = $script:fails + 1; return }
    $pr = $null
    try { $pr = Invoke-PlanProbes ($libText.Replace($from, $to)) } catch { $pr = $null }
    $badM = @()
    if ($null -eq $pr) { $badM = @('threw') } else { $badM = @($pr.Keys | Where-Object { -not $pr[$_] }) }
    if ($badM.Count -gt 0) { '  ok    (mutant) ' + $label + ' is caught by ' + $badM[0]; $script:mutKilled = $script:mutKilled + 1 }
    else { 'FAIL  (mutant) ' + $label + ' survives all the probes'; $script:fails = $script:fails + 1 }
}
Test-PlanMutant 'lightest-first' 'if ($wa -ne $wb) { return ($wa -gt $wb) }' 'if ($wa -ne $wb) { return ($wa -lt $wb) }'
Test-PlanMutant 'ties-in-reverse-name-order' 'return ([string]::CompareOrdinal($a, $b) -lt 0)' 'return ([string]::CompareOrdinal($a, $b) -gt 0)'
Test-PlanMutant 'tie-goes-to-the-highest-shard' 'if ($load[$i] -lt $load[$best]) { $best = $i }' 'if ($load[$i] -le $load[$best]) { $best = $i }'
Test-PlanMutant 'heaviest-shard-chosen' 'if ($load[$i] -lt $load[$best]) { $best = $i }' 'if ($load[$i] -gt $load[$best]) { $best = $i }'
Test-PlanMutant 'load-not-accumulated' '$load[$best] = $load[$best] + (Get-TestWeight ([string]$l))' '$load[$best] = $load[$best] + 0'
Test-PlanMutant 'file-not-added' '[void]$bins[$best].Add([string]$l)' '[void]$null'
Test-PlanMutant 'shard-not-sorted-by-name' '[System.Array]::Sort($names, [System.StringComparer]::Ordinal)' '[void]$names'
Test-PlanMutant 'count-below-1-kept' 'if ($count -lt 1) { $count = 1 }' ''
Test-PlanMutant 'first-shard-never-compared' '$best = 0' '$best = 1'
Test-PlanMutant 'plan-flattened' 'return , $plan' 'return $plan'
Test-PlanMutant 'shards-flattened' '$plan += , @($names)' '$plan += @($names)'
Test-PlanMutant 'slow-set-one-too-many' '$order[0..($n - 1)]' '$order[0..$n]'
Test-PlanMutant 'slow-set-of-four' '$script:TestShardSlowCount = 5' '$script:TestShardSlowCount = 4'
Test-PlanMutant 'default-weight-zero' '$script:TestShardDefaultWeight = 12' '$script:TestShardDefaultWeight = 0'
Test-PlanMutant 'seconds-not-summed' '$t = $t + (Get-TestWeight ([string]$l))' '$t = $t + 0'
. $libPath

'mutants: ' + $script:mutKilled + ' killed of ' + $script:mutTotal
'failures: ' + $script:fails
if ($script:fails -gt 0) { exit 1 }
exit 0
