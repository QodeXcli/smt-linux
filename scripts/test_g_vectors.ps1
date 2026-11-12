# Offline test of «the gantry point G», the number every move of the machine's tip rests on, against ONE table of vectors (H1, 2026-11-12):
# scripts/fixtures/g_vectors.json. The same table is run through the page's reach arithmetic (scripts/test_board_reach_page.mjs) and through the Rust
# planner's round3 / ReachFrame::check (smt-planner/src/reach.rs, `cargo test -p smt-planner g_vectors`), so the four implementations of
#   G = P - top_link - offset_n          (P: the point over the top camera, in mm; G: where the gantry must stand)
# cannot drift apart without a test failing. This file is the server's side, against the server's REAL functions (webui-server.ps1 and cycle.ps1 are parsed,
# their top-level functions are defined here; the calibration reader and the gantry move are stubs that record):
#
#   (1)  the table is read: its shape, its groups, every row ten numbers, every row finite;
#   (2)  Get-RunGantryPoint (cycle.ps1: the run plan's G, the number the plan checks against the soft limits, shows, and the cycle commands) gives the table's
#        «run» G on every row, to the last bit. It ROUNDS to the micron (Math.Round, half to even, on 3 decimals);
#   (3)  Invoke-NozzleGoTo (webui-server.ps1: «take nozzle n's tip over this point») hands Start-GantryMoveTo the table's «go» target on every row, to the last bit.
#        It does NOT round: its target is  tip - (0 + top_link + offset_n)  as Get-NozzleBoardXy adds them;
#   (4)  Invoke-TipPreview (the preview of that same move) shows the go target rounded to the micron, and moves nothing;
#   (5)  THE DIVERGENCE, PINNED AS IT IS TODAY (not fixed here, and not to be fixed without a decision): the run commands the micron-rounded G, the go-tip commands
#        the unrounded one. They differ by less than half a micron (at most 0.0005 mm) and, at 500 pulses per mm (one pulse is 2 microns), the same target
#        becomes a pulse count that differs by ONE pulse for a share of the targets. Measured on the table: a target with random digits below the micron splits
#        on one axis in about one case in four (the micron-rounded G is half to even, and an odd number of microns is a pulse and a half, where the rounded
#        value goes to the EVEN pulse and the unrounded one to the NEAREST), so about 41 percent of such targets are one pulse apart on X or on Y; a target that is
#        already a whole number of microns splits only at those odd-micron ties, where 1e-13 of floating point decides (14 percent of the targets on the table, 8 percent
#        of the axes); and a target in whole 2-micron steps (a point taught from the counter, which counts in pulses of 2 microns) under a calibration written
#        in even microns does not split at all. So: a nozzle taken over a feeder by the go button and the same feeder reached by the run are, sometimes, one pulse
#        (2 microns) apart. That says nothing about where the pocket is (a repeatability nobody has measured) and everything about which two numbers are not
#        one number. The table records how many rows split, and this test fails if the count changes: a change is a behaviour change to be decided, never a tidy-up;
#   (6)  everything holds under the fa-IR culture (figures are read and written with a point), and this file keeps its BOM and LF;
#   (7)  THE SOFT LIMITS, where the same rounding decides a verdict (group limit_edge: the gantry point at each of the four limits and a few tenths of a micron either
#        side of it, under three calibrations). The limits are INCLUSIVE on every path, but not on the same number: the run's check (Test-RunInLimits) is on the
#        micron-rounded G; the go-tip's refusal (the REAL Start-GantryMoveTo, its limit branch, reached through Invoke-NozzleGoTo with the gates stubbed and the ZMC
#        read answering nothing, so nothing can move) and the tip preview's soft_limit_problem (Get-CycleSoftLimitProblem) are on the UNROUNDED target. So a G less than half
#        a micron past a limit is ACCEPTED by the run's check and REFUSED by the go-tip and by the preview: the run may be told «inside» where the go button is told «outside».
#        That is pinned as a pattern (three letters per row: run, go, preview; A accepted, R refused) and as a count of such rows, and the page's reachCompute and the planner's
#        ReachFrame::check, which round like the run, are held to the run's verdict on the same rows. Not fixed here: a gantry point half a micron past a limit is a quarter of a pulse.
#
#   pwsh -NoProfile -File scripts/test_g_vectors.ps1                     check the server against the table
#   pwsh -NoProfile -File scripts/test_g_vectors.ps1 -Regenerate         write the table from the server's own functions (a change of behaviour, to be reviewed)
#
# WARNING Nothing here is a safety function. A green run says that four implementations of one subtraction agree on the rows of a table; it says nothing about
# where a pocket is, and the tip's place (top_link and the offsets) is PREDICTED from nozzle-calibration.json, never measured by this test. The standing
# residuals are unchanged: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; there is no external
# device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft limits live only in this host); racking (Y1 against
# Y2) is undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven. Not verified here: Windows
# PowerShell 5.1 (pwsh 7 here), and anything on the machine.
param([switch]$Regenerate)
$ErrorActionPreference = 'Stop'
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
[System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
$inv = [System.Globalization.CultureInfo]::InvariantCulture

$fails = 0
$total = 0
function Check([bool]$ok, [string]$what) {
    $script:total++
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}

$selfBytes = [System.IO.File]::ReadAllBytes($PSCommandPath)
Check ($selfBytes[0] -eq 0xEF -and $selfBytes[1] -eq 0xBB -and $selfBytes[2] -eq 0xBF -and ($selfBytes -notcontains 13)) "this test file keeps its UTF-8 BOM and LF line endings"

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource
Check ($srv.server.errors.Count -eq 0 -and $srv.cycle.errors.Count -eq 0) "the server and cycle.ps1 parse"
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
. ([scriptblock]::Create((Get-ServerAssignText $srv @('cal', 'headCfg', 'cycleFeederCount'))))

# --- the stubs: a calibration file that answers what the vector says, and a gantry move that records and sends nothing ---
$script:calObj = $null
$script:moves = New-Object System.Collections.ArrayList
$script:forbidden = New-Object System.Collections.ArrayList
function Read-CalibFile { return @{ problem = ""; code = ""; data = $script:calObj } }
$script:realStartMove = ${function:Start-GantryMoveTo}   # the server's own, kept for section (7): its soft-limit branch is the go-tip's refusal
function Start-GantryMoveTo([double]$x, [double]$y, [double]$capMmS = 0) { [void]$script:moves.Add(@{ x = $x; y = $y }); return $null }
foreach ($n in @('Send-Head-Udp', 'Send-Gantry-Udp', 'Zmc-Exec', 'Read-ZmcInteger', 'Move-NozzleZ', 'Move-NozzleR', 'Invoke-Stop', 'Enter-SafeState', 'Write-JsonAtomic', 'Save-CycleFile', 'Write-CalibFile', 'Sync-Hardware-State')) {
    Set-Item -Path ("Function:\" + $n) -Value ([scriptblock]::Create('[void]$script:forbidden.Add(''' + $n + '''); return $false'))
}
$machineState = @{ datum_id = 'D1'; datum_source = 'switch_home' }
$NOZ = 2   # the nozzle the vectors are run for: any nozzle but 1 (nozzle 1's offset is 0 by definition, so it cannot carry an arbitrary offset)

function Set-VecCalib($v) {
    $script:calObj = [pscustomobject]@{
        offset_frame = 'nozzle_1'
        top_link = [pscustomobject]@{ x_mm = [double]$v[2]; y_mm = [double]$v[3] }
        nozzles = [pscustomobject]@{ '2' = [pscustomobject]@{ id = 2; offset_x_mm = [double]$v[4]; offset_y_mm = [double]$v[5]; calibrated = $true; offset_source = 'bottom camera' } }
    }
}
function Fmt([double]$d) { return $d.ToString('R', $inv) }
function Join-Vec($v) { return ((@($v[0..5] | ForEach-Object { Fmt $_ })) -join ',') }

# What the server's three paths make of one vector (the row: tx, ty, top_x, top_y, off_x, off_y).
function Get-ServerG($v) {
    Set-VecCalib $v
    $run = Get-RunGantryPoint ([double]$v[0]) ([double]$v[1]) @{ x = [double]$v[2]; y = [double]$v[3] } @{ x = [double]$v[4]; y = [double]$v[5] }
    $script:moves.Clear()
    $go = Invoke-NozzleGoTo ([string]$NOZ) ([double]$v[0]) ([double]$v[1]) "the vector"
    $goX = $null; $goY = $null
    if ($script:moves.Count -eq 1) { $goX = [double]$script:moves[0].x; $goY = [double]$script:moves[0].y }
    $pv = Invoke-TipPreview ([string]$NOZ) $null (Fmt ([double]$v[0])) (Fmt ([double]$v[1]))
    $pvX = $null; $pvY = $null
    if ($pv.ok) { $pvX = [double]$pv.preview.gantry_target.x; $pvY = [double]$pv.preview.gantry_target.y }
    return @{ runX = [double]$run.x; runY = [double]$run.y; goX = $goX; goY = $goY; goOk = [bool]$go.ok; pvX = $pvX; pvY = $pvY; pvOk = [bool]$pv.ok }
}
# The pulse count the server's Start-GantryMoveTo makes of a target (its own two lines, on the server's own calibration).
function Get-Pulses([double]$x, [double]$y) {
    return @{ x = [long][Math]::Round($cal.x_sign * $x * [double]$cal.pulses_per_mm_x); y = [long][Math]::Round($y * [double]$cal.pulses_per_mm_y) }
}

# The soft-limit verdicts of one vector on the server's three paths, as three letters: the run's check, the go-tip's refusal, the tip preview's (A accepted, R refused, ? not understood).
#  run     Get-RunGantryPoint (the micron-rounded G) against Test-RunInLimits, with the limits the run plan reads (cycle.ps1: cal.*_safe_mm);
#  go-tip  Invoke-NozzleGoTo with the server's REAL Start-GantryMoveTo, whose limit branch refuses «outside the soft limits» before it reads the ZMC. Here the gates answer
#          «nothing in the way» and Read-ZmcInteger answers nothing, so a target INSIDE the limits ends in «ZMC not answering» (nothing was read, nothing was sent, nothing can
#          move) and one outside ends in the limit refusal. Set-Item on a function that already exists changes it where it lives (the script scope), not in the calling function's
#          own scope, so the originals are saved and put back in a finally: the recording stub is back whatever happens;
#  preview Invoke-TipPreview's soft_limit_problem (Get-CycleSoftLimitProblem on the unrounded target); it reports, never refuses.
$script:zmcReads = 0
function Get-LimitVerdict($v) {
    Set-VecCalib $v
    $lim = @{ x_min = [double]$cal.x_min_safe_mm; x_max = [double]$cal.x_max_safe_mm; y_min = [double]$cal.y_min_safe_mm; y_max = [double]$cal.y_max_safe_mm }
    $run = Get-RunGantryPoint ([double]$v[0]) ([double]$v[1]) @{ x = [double]$v[2]; y = [double]$v[3] } @{ x = [double]$v[4]; y = [double]$v[5] }
    $runC = $(if (Test-RunInLimits ([double]$run.x) ([double]$run.y) $lim) { 'A' } else { 'R' })
    $swapped = @('Start-GantryMoveTo', 'Get-ArmedRefusal', 'Get-StopRefusal', 'Get-GantryReadyProblem', 'Get-GantryOffTargetRefusal', 'Read-ZmcInteger')
    $saved = @{}
    foreach ($n in $swapped) { $saved[$n] = (Get-Command $n -CommandType Function).ScriptBlock }
    try {
        Set-Item -Path Function:\Start-GantryMoveTo -Value $script:realStartMove
        foreach ($gate in @('Get-ArmedRefusal', 'Get-StopRefusal', 'Get-GantryReadyProblem', 'Get-GantryOffTargetRefusal')) { Set-Item -Path ("Function:\" + $gate) -Value ([scriptblock]::Create('return $null')) }
        Set-Item -Path Function:\Read-ZmcInteger -Value ([scriptblock]::Create('$script:zmcReads++; return $null'))
        $go = Invoke-NozzleGoTo ([string]$NOZ) ([double]$v[0]) ([double]$v[1]) "the vector"
    } finally {
        foreach ($n in $swapped) { Set-Item -Path ("Function:\" + $n) -Value $saved[$n] }
    }
    $goText = [string]$go.text
    $goC = '?'
    if ($goText -like '*outside the soft limits*') { $goC = 'R' } elseif ($goText -like '*ZMC not answering*') { $goC = 'A' }
    $pv = Invoke-TipPreview ([string]$NOZ) $null (Fmt ([double]$v[0])) (Fmt ([double]$v[1]))
    $pvC = '?'
    if ($pv.ok) { $pvC = $(if ([string]$pv.preview.soft_limit_problem -eq '') { 'A' } else { 'R' }) }
    return ($runC + $goC + $pvC)
}
# The same verdict, worked out from the TABLE's columns with the table's limits (inclusive): the run on run_g, the go-tip and the preview on go_g.
function Get-TableVerdict($v, $lim) {
    $runIn = ($v[6] -ge [double]$lim.x_min -and $v[6] -le [double]$lim.x_max -and $v[7] -ge [double]$lim.y_min -and $v[7] -le [double]$lim.y_max)
    $goIn = ($v[8] -ge [double]$lim.x_min -and $v[8] -le [double]$lim.x_max -and $v[9] -ge [double]$lim.y_min -and $v[9] -le [double]$lim.y_max)
    $r = $(if ($runIn) { 'A' } else { 'R' })
    $g = $(if ($goIn) { 'A' } else { 'R' })
    return ($r + $g + $g)
}

# --- the rows ---
# A calibration as this machine's is written (top_link to 2 or 3 decimals, nozzle offsets to 2), and an ADVERSARIAL one whose figures are half microns, so that G lands on the edge of the rounding.
$TOPS_REAL = @(@(12.5, -3.25), @(12.46, -3.31), @(13.0, -3.0), @(12.512, -3.248))
$OFFX_REAL = @(0.0, 22.25, 44.2, 66.1, 86.7, 109.6, 133.2, 154.8)
$OFFY_REAL = @(0.0, -0.05, 0.2, 0.15, -0.25, 0.25)
$TOPS_EDGE = @(0.0, 10.0, 10.0005, 10.0625, 19.9995, 20.1875, 37.4995, 0.0005, 12.5)
$OFFS_EDGE = @(0.0, 0.35, 22.25, 44.2, 66.1, 86.7, 109.6, 133.2, 154.8, 0.0005, 0.0015, 0.0025, 0.0625, 0.1875, -0.05, 0.15)
$script:rs = [long]20261112
function Get-Rnd { $script:rs = (($script:rs * 1103515245 + 12345) -band 0x7fffffff); return ([double]$script:rs / 2147483647.0) }
function Get-Pick($list) { return $list[[int][Math]::Floor((Get-Rnd) * $list.Count)] }
function New-RandomRows([int]$count, [int]$dp, [bool]$edge) {
    $rows = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $count; $i++) {
        $tx = [Math]::Round((Get-Rnd) * 1500 - 400, $dp); $ty = [Math]::Round((Get-Rnd) * 1000 - 300, $dp)
        if ($edge) {
            $t1 = Get-Pick $TOPS_EDGE; $t2 = Get-Pick $TOPS_EDGE; $o1 = Get-Pick $OFFS_EDGE; $o2 = Get-Pick $OFFS_EDGE
        } else {
            $tl = Get-Pick $TOPS_REAL; $t1 = $tl[0]; $t2 = $tl[1]; $o1 = Get-Pick $OFFX_REAL; $o2 = Get-Pick $OFFY_REAL
        }
        [void]$rows.Add(@($tx, $ty, $t1, $t2, $o1, $o2))
    }
    return ,$rows
}
function Get-Rows([string]$group) {
    $rows = New-Object System.Collections.ArrayList
    if ($group -eq 'hand') {
        # test_run_plan.ps1: feeder 7 at x 95, nozzle 4 (66.1): 95 - 12.5 - 66.1 = 16.4; y 200 - (-3.25) - 0.15 = 203.1 (smt-planner's reach.rs hand-checks the same)
        [void]$rows.Add(@(95.0, 200.0, 12.5, -3.25, 66.1, 0.15))
        [void]$rows.Add(@(130.0, 120.0, 12.5, -3.25, 0.0, 0.0))
        [void]$rows.Add(@(200.0, 40.0, 12.5, -3.25, 154.8, -0.05))
        [void]$rows.Add(@(32.5, 20.0, 12.5, -3.25, 0.0, 0.0))
        [void]$rows.Add(@(32.4996, 23.25, 12.5, -3.25, 0.0, 0.0))
        [void]$rows.Add(@(-70.0004, 0.0, 90.0, 0.0, 0.0, 0.0))
        [void]$rows.Add(@(-70.0006, 0.0, 90.0, 0.0, 0.0, 0.0))
    }
    elseif ($group -eq 'ties') {
        # G lands exactly between two microns, in binary fractions that are exact: half to EVEN, like .NET Math.Round(x, 3)
        foreach ($tx in @(100.0, 100.0005, 29.9995, 0.0, -0.0005, 0.0005, 0.0015)) { foreach ($tp in @(10.0625, 20.1875, 0.0625)) { [void]$rows.Add(@($tx, $tx, $tp, $tp, 0.0, 0.0)) } }
    }
    elseif ($group -eq 'micron') { $rows = New-RandomRows 160 3 $false }
    elseif ($group -eq 'random') { $rows = New-RandomRows 480 5 $false }
    elseif ($group -eq 'edge') { $rows = New-RandomRows 200 5 $true }
    elseif ($group -eq 'limit_edge') {
        # The gantry point (unrounded) AT each soft limit and a few tenths of a micron either side of it, X limits with Y well inside and the other way round, under three
        # calibrations (two written as this machine's are, one with nothing to subtract, so that the point is the limit plus the step with no floating-point crumb of its own).
        $calsLE = @(@(12.5, -3.25, 22.25, -0.05), @(12.46, -3.31, 66.1, 0.15), @(0.0, 0.0, 0.0, 0.0))
        $limsLE = @(@(0, 20.0), @(0, 660.0), @(1, 20.0), @(1, 500.0))   # axis (0 = X, 1 = Y) and the limit, the server's own defaults (checked against $cal below)
        $stepsLE = @(0.0, 0.0001, -0.0001, 0.0004, -0.0004, 0.0005, -0.0005, 0.0006, -0.0006, 0.001, -0.001)
        foreach ($c in $calsLE) {
            foreach ($l in $limsLE) {
                foreach ($d in $stepsLE) {
                    $g = [double]$l[1] + [double]$d
                    if ($l[0] -eq 0) { [void]$rows.Add(@(($g + $c[0] + $c[2]), 200.0, $c[0], $c[1], $c[2], $c[3])) }
                    else { [void]$rows.Add(@(300.0, ($g + $c[1] + $c[3]), $c[0], $c[1], $c[2], $c[3])) }
                }
            }
        }
    }
    return ,$rows
}
$GROUPS = @('hand', 'ties', 'micron', 'random', 'edge', 'limit_edge')

function Get-Row10($v, $s) {
    return @([double]$v[0], [double]$v[1], [double]$v[2], [double]$v[3], [double]$v[4], [double]$v[5], $s.runX, $s.runY, $s.goX, $s.goY)
}
function Get-SplitCount($rows) {
    $n = 0
    foreach ($r in $rows) {
        $a = Get-Pulses $r[6] $r[7]; $b = Get-Pulses $r[8] $r[9]
        if ($a.x -ne $b.x -or $a.y -ne $b.y) { $n++ }
    }
    return $n
}

$fixPath = Join-Path $PSScriptRoot 'fixtures/g_vectors.json'
if ($Regenerate) {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("{`n")
    [void]$sb.Append('  "version": 1,' + "`n")
    [void]$sb.Append('  "what": "Rows of the gantry point G = P - top_link - offset_n, run through the server (Get-RunGantryPoint, Invoke-NozzleGoTo, Invoke-TipPreview), the page (reachCompute) and the planner (smt-planner reach.rs: round3, ReachFrame::check). Written by: pwsh -NoProfile -File scripts/test_g_vectors.ps1 -Regenerate. Not a measurement of anything: a table of arithmetic.",' + "`n")
    [void]$sb.Append('  "columns": ["tx", "ty", "top_x", "top_y", "off_x", "off_y", "run_gx", "run_gy", "go_gx", "go_gy"],' + "`n")
    [void]$sb.Append('  "columns_say": "tx, ty: the point over the top camera (mm); top_x, top_y: top_link; off_x, off_y: the nozzle offset; run_g*: Get-RunGantryPoint (tx - top - off, ROUNDED to the micron, half to even); go_g*: the target Invoke-NozzleGoTo hands Start-GantryMoveTo (tx - (0 + top + off), NOT rounded).",' + "`n")
    [void]$sb.Append('  "pulses_per_mm": 500,' + "`n")
    [void]$sb.Append('  "max_sub_pulse_mm": 0.0005,' + "`n")
    [void]$sb.Append('  "soft_limits": { "x_min": ' + (Fmt ([double]$cal.x_min_safe_mm)) + ', "x_max": ' + (Fmt ([double]$cal.x_max_safe_mm)) + ', "y_min": ' + (Fmt ([double]$cal.y_min_safe_mm)) + ', "y_max": ' + (Fmt ([double]$cal.y_max_safe_mm)) + ' },' + "`n")
    [void]$sb.Append('  "soft_limits_say": "the server soft limits (cal.*_safe_mm), inclusive on every path. The limit_edge rows put G at each limit and a few tenths of a micron either side of it; limit_edge_pattern is three letters per row (run, go-tip, preview; A accepted, R refused): the run checks the micron-rounded G, the go-tip and the preview the unrounded target. limit_edge_split counts the rows the run accepts and the go-tip refuses.",' + "`n")
    $splits = [ordered]@{}
    $pattern = New-Object System.Text.StringBuilder
    $body = New-Object System.Text.StringBuilder
    $gi = 0
    foreach ($g in $GROUPS) {
        $rows = New-Object System.Collections.ArrayList
        $groupRows = Get-Rows $g
        foreach ($v in $groupRows) { $s = Get-ServerG $v; [void]$rows.Add((Get-Row10 $v $s)) }
        if ($g -eq 'limit_edge') { foreach ($v in $groupRows) { [void]$pattern.Append((Get-LimitVerdict $v)) } }
        $splits[$g] = Get-SplitCount $rows
        [void]$body.Append('    "' + $g + '": [' + "`n")
        for ($i = 0; $i -lt $rows.Count; $i++) {
            $cells = @($rows[$i] | ForEach-Object { Fmt $_ })
            $comma = ','; if ($i -eq $rows.Count - 1) { $comma = '' }
            [void]$body.Append('      [' + ($cells -join ', ') + ']' + $comma + "`n")
        }
        $gi++
        $endComma = ','; if ($gi -eq $GROUPS.Count) { $endComma = '' }
        [void]$body.Append('    ]' + $endComma + "`n")
    }
    $splitText = (@($splits.Keys | ForEach-Object { '"' + $_ + '": ' + $splits[$_] }) -join ', ')
    [void]$sb.Append('  "pulse_split_rows": { ' + $splitText + ' },' + "`n")
    $patText = $pattern.ToString()
    $patSplit = 0
    for ($pk = 0; $pk -lt $patText.Length; $pk += 3) { if ($patText[$pk] -eq 'A' -and $patText[$pk + 1] -eq 'R') { $patSplit++ } }
    [void]$sb.Append('  "limit_edge_split": ' + $patSplit + ',' + "`n")
    [void]$sb.Append('  "limit_edge_pattern": "' + $patText + '",' + "`n")
    [void]$sb.Append('  "pulse_split_say": "rows where the run target and the go target become pulse counts that differ (by one pulse): the pinned divergence of the two paths.",' + "`n")
    [void]$sb.Append('  "groups": {' + "`n")
    [void]$sb.Append($body.ToString())
    [void]$sb.Append('  }' + "`n}`n")
    [System.IO.File]::WriteAllText($fixPath, $sb.ToString(), (New-Object System.Text.UTF8Encoding($false)))
    "wrote $fixPath"
}

# =====================================================================================================================
# (1) the table
# =====================================================================================================================
Check (Test-Path -LiteralPath $fixPath) "scripts/fixtures/g_vectors.json exists"
$fixText = [System.IO.File]::ReadAllText($fixPath, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
Check (-not $fixText.Contains("`r")) "the table has LF line endings"
$head = $fixText | ConvertFrom-Json
Check ($head.version -eq 1 -and $head.pulses_per_mm -eq 500 -and [double]$head.max_sub_pulse_mm -eq 0.0005 -and $head.columns.Count -eq 10) "the table is read: version 1, 500 pulses per mm, a sub-pulse bound of 0.0005 mm, ten columns"
# The rows are parsed by hand, as exact doubles (Windows PowerShell's ConvertFrom-Json reads a decimal into a Decimal): one row per line, between a group's header line and its closing line.
$table = [ordered]@{}
$cur = $null
foreach ($line in ($fixText -split "`n")) {
    if ($line -match '^\s{4}"(\w+)": \[\s*$') { $cur = $Matches[1]; $table[$cur] = New-Object System.Collections.ArrayList; continue }
    if ($line -match '^\s{4}\],?\s*$') { $cur = $null; continue }
    if ($null -ne $cur -and $line -match '^\s{6}\[([^\]]+)\],?\s*$') {
        $cells = @($Matches[1].Split(',') | ForEach-Object { [double]::Parse($_.Trim(), [System.Globalization.NumberStyles]::Float, $inv) })
        [void]$table[$cur].Add($cells)
    }
}
Check (($table.Keys -join ',') -eq ($GROUPS -join ',')) ("the table's groups are " + ($GROUPS -join ', ') + " (found " + ($table.Keys -join ', ') + ")")
$all = New-Object System.Collections.ArrayList
foreach ($g in $table.Keys) { foreach ($r in $table[$g]) { [void]$all.Add(@{ g = $g; r = $r }) } }
$wide = @($all | Where-Object { $_.r.Count -ne 10 }).Count
$fin = @($all | Where-Object { @($_.r | Where-Object { [double]::IsNaN($_) -or [double]::IsInfinity($_) }).Count -gt 0 }).Count
Check ($all.Count -ge 600 -and $wide -eq 0 -and $fin -eq 0) ("every row of the table is ten finite numbers (" + $all.Count + " rows)")
Check ($table['hand'].Count -ge 7 -and $table['ties'].Count -eq 21 -and $table['micron'].Count -ge 100 -and $table['random'].Count -ge 400 -and $table['edge'].Count -ge 100 -and $table['limit_edge'].Count -eq 132) "the groups are filled: hand-checked rows, half-micron ties, targets to the micron, random targets to 5 decimals, the same under a calibration of half-micron figures (the edge of the rounding), and 132 rows at the soft limits"
Check ($table['hand'][0][6] -eq 16.4 -and $table['hand'][0][7] -eq 203.1) "the first hand-checked row is test_run_plan.ps1's: feeder 7 at x 95, nozzle 4: G = (16.4, 203.1)"
$ties = @($table['ties'] | Where-Object { $_[2] -eq 10.0625 -and $_[0] -eq 100.0 })
Check ($ties.Count -eq 1 -and $ties[0][6] -eq 89.938 -and $ties[0][7] -eq 89.938) "the tie rule is in the table: 100 - 10.0625 = 89.9375 -> 89.938 (half to the EVEN micron)"

# =====================================================================================================================
# (2) (3) (4) the server's three paths, on every row
# =====================================================================================================================
$badRun = New-Object System.Collections.ArrayList
$badGo = New-Object System.Collections.ArrayList
$badPv = New-Object System.Collections.ArrayList
$badBound = New-Object System.Collections.ArrayList
$goNotOk = 0
$pvDiffRun = 0
$maxDiff = 0.0
$splitBy = @{}
$splitAxis = @{}
foreach ($g in $table.Keys) { $splitBy[$g] = 0; $splitAxis[$g] = 0 }
foreach ($e in $all) {
    $v = $e.r
    $s = Get-ServerG $v
    if (-not $s.goOk -or -not $s.pvOk) { $goNotOk++; continue }
    if ($s.runX -ne $v[6] -or $s.runY -ne $v[7]) { [void]$badRun.Add(($e.g + ": " + (Join-Vec $v) + " run " + (Fmt $s.runX) + "," + (Fmt $s.runY) + " table " + (Fmt $v[6]) + "," + (Fmt $v[7]))) }
    if ($s.goX -ne $v[8] -or $s.goY -ne $v[9]) { [void]$badGo.Add(($e.g + ": " + (Join-Vec $v) + " go " + (Fmt $s.goX) + "," + (Fmt $s.goY) + " table " + (Fmt $v[8]) + "," + (Fmt $v[9]))) }
    $rx = [Math]::Round($s.goX, 3); $ry = [Math]::Round($s.goY, 3)
    if ($s.pvX -ne $rx -or $s.pvY -ne $ry) { [void]$badPv.Add(($e.g + ": " + (Join-Vec $v) + " preview " + (Fmt $s.pvX) + "," + (Fmt $s.pvY))) }
    if ($s.pvX -ne $s.runX -or $s.pvY -ne $s.runY) { $pvDiffRun++ }
    $dx = [Math]::Abs($s.goX - $s.runX); $dy = [Math]::Abs($s.goY - $s.runY)
    if ($dx -gt $maxDiff) { $maxDiff = $dx }
    if ($dy -gt $maxDiff) { $maxDiff = $dy }
    if ($dx -gt 0.0005 + 1e-9 -or $dy -gt 0.0005 + 1e-9) { [void]$badBound.Add($e.g + ": " + (Join-Vec $v)) }
    $a = Get-Pulses $s.runX $s.runY; $b = Get-Pulses $s.goX $s.goY
    if ($a.x -ne $b.x -or $a.y -ne $b.y) { $splitBy[$e.g]++ }
    if ($a.x -ne $b.x) { $splitAxis[$e.g]++ }
    if ($a.y -ne $b.y) { $splitAxis[$e.g]++ }
}
Check ($goNotOk -eq 0) "every row is accepted by Invoke-NozzleGoTo and Invoke-TipPreview (the stubs answer a nozzle-1-frame calibration)"
Check ($badRun.Count -eq 0) ("Get-RunGantryPoint gives the table's run G on every row, to the last bit" + $(if ($badRun.Count) { ": " + ($badRun[0..2] -join ' | ') } else { "" }))
Check ($badGo.Count -eq 0) ("Invoke-NozzleGoTo hands Start-GantryMoveTo the table's go target on every row, to the last bit" + $(if ($badGo.Count) { ": " + ($badGo[0..2] -join ' | ') } else { "" }))
Check ($badPv.Count -eq 0) ("Invoke-TipPreview's gantry_target is the go target rounded to the micron on every row" + $(if ($badPv.Count) { ": " + ($badPv[0..2] -join ' | ') } else { "" }))
Check ($script:forbidden.Count -eq 0) "no path of the three sent, moved Z or R, stopped, synced or wrote anything (only the recording Start-GantryMoveTo was reached, by the go-tip)"
# the move: the preview never moves, and the go-tip asks for exactly one
$script:moves.Clear()
$v0 = $table['hand'][0]; Set-VecCalib $v0
$null = Invoke-TipPreview ([string]$NOZ) $null (Fmt $v0[0]) (Fmt $v0[1])
Check ($script:moves.Count -eq 0) "Invoke-TipPreview asks Start-GantryMoveTo for nothing: it moves nothing"
$script:moves.Clear()
$r1 = Invoke-NozzleGoTo ([string]$NOZ) $v0[0] $v0[1] "the vector"
Check ($r1.ok -eq $true -and $script:moves.Count -eq 1) "Invoke-NozzleGoTo asks Start-GantryMoveTo for ONE move"

# =====================================================================================================================
# (5) the divergence, pinned
# =====================================================================================================================
Check ($badBound.Count -eq 0 -and $maxDiff -le 0.0005 + 1e-9 -and $maxDiff -gt 0.0004) ("the run's rounded G and the go-tip's unrounded target differ by at most half a micron (the largest on the table: " + (Fmt $maxDiff) + " mm), and the table does reach that")
$recorded = $head.pulse_split_rows
$sameCounts = $true
$said = @()
foreach ($g in $table.Keys) { if ([int]$recorded.$g -ne [int]$splitBy[$g]) { $sameCounts = $false }; $said += ($g + " " + $splitBy[$g] + " of " + $table[$g].Count) }
Check $sameCounts ("the rows whose run target and go target become DIFFERENT pulse counts are exactly the ones the table records: " + ($said -join ', ') + ". A change of this count is a change of behaviour (somebody rounded the go-tip, or stopped rounding the run) to be decided, not a fix")
$rnd = [double]$splitBy['random'] / [double]$table['random'].Count
$rndAxis = [double]$splitAxis['random'] / (2.0 * $table['random'].Count)
Check ($rndAxis -gt 0.20 -and $rndAxis -lt 0.30 -and $rnd -gt 0.36 -and $rnd -lt 0.52) ("a target with random digits below the micron splits on one axis in about one case in four (" + [Math]::Round(100 * $rndAxis, 1).ToString($inv) + " percent of axes) and so on X or Y in about 41 percent of targets (" + [Math]::Round(100 * $rnd, 1).ToString($inv) + " percent of " + $table['random'].Count + "), with a calibration written as this machine's is")
$micAxis = [double]$splitAxis['micron'] / (2.0 * $table['micron'].Count)
Check ($micAxis -gt 0.02 -and $micAxis -lt 0.12) ("a target in whole microns splits on one axis in about one case in thirteen (" + [Math]::Round(100 * $micAxis, 1).ToString($inv) + " percent of axes; " + $splitBy['micron'] + " of " + $table['micron'].Count + " targets): the earlier estimate of about 9 percent is of this kind of target")
$edgeShare = [double]$splitBy['edge'] / [double]$table['edge'].Count
Check ($edgeShare -gt $rnd) ("under a calibration of half-micron figures it is worse, as it must be (" + [Math]::Round(100 * $edgeShare, 1).ToString($inv) + " percent of " + $table['edge'].Count + "): G then sits on the very edge of the rounding")
# A target that is already a whole number of microns: the two paths differ by a floating-point crumb (1e-13) and a pulse is made of it only where G*500 is a whole pulse and a half
# (an odd number of microns), where the crumb decides which way the half-pulse goes.
$crumbOnly = $true
foreach ($v in $table['micron']) {
    $a = Get-Pulses $v[6] $v[7]; $b = Get-Pulses $v[8] $v[9]
    if ($a.x -ne $b.x -or $a.y -ne $b.y) {
        $hx = [Math]::Abs((([Math]::Abs($v[6] * 500.0)) % 1.0) - 0.5); $hy = [Math]::Abs((([Math]::Abs($v[7] * 500.0)) % 1.0) - 0.5)
        $axisOk = (($a.x -ne $b.x) -and $hx -lt 1e-6) -or (($a.y -ne $b.y) -and $hy -lt 1e-6)
        if (-not $axisOk) { $crumbOnly = $false }
        if ([Math]::Abs($v[6] - $v[8]) -gt 1e-9 -or [Math]::Abs($v[7] - $v[9]) -gt 1e-9) { $crumbOnly = $false }
    }
}
Check $crumbOnly ("every split among the targets that are whole microns (" + $splitBy['micron'] + " of " + $table['micron'].Count + ") is a TIE: G is an odd number of microns, G times 500 is a pulse and a half, and 1e-13 decides which way it goes")
# every split is ONE pulse (never more): the rounding of the run is within half a micron, one pulse is two
$maxPulse = 0
foreach ($e in $all) {
    $v = $e.r
    $a = Get-Pulses $v[6] $v[7]; $b = Get-Pulses $v[8] $v[9]
    $d = [Math]::Max([Math]::Abs($a.x - $b.x), [Math]::Abs($a.y - $b.y))
    if ($d -gt $maxPulse) { $maxPulse = $d }
}
Check ($maxPulse -eq 1) ("no row splits by more than ONE pulse (the largest: " + $maxPulse + ")")
Check ([double]$cal.pulses_per_mm_x -eq 500 -and [double]$cal.pulses_per_mm_y -eq 500) "the pulse scale in use is 500 per mm on both axes (the server's own calibration, as Start-GantryMoveTo reads it)"
# The preview rounds the go target ((0 + top + off) subtracted from the tip); the run rounds (tx - top - off). Where the two micron figures differ it is by ONE micron and only at a tie (the figure
# sits on a half micron, where 1e-13 of floating point decides), never elsewhere: so the preview's number is the run's number except on those rows, and no row is further apart than that.
$pvTieOnly = $true
$pvDiffMax = 0.0
foreach ($e in $all) {
    $v = $e.r
    $px = [Math]::Round($v[8], 3); $py = [Math]::Round($v[9], 3)
    foreach ($pair in @(@($px, $v[6], $v[8]), @($py, $v[7], $v[9]))) {
        if ($pair[0] -ne $pair[1]) {
            $t = [Math]::Abs($pair[2] * 1000.0)
            $frac = $t - [Math]::Floor($t)
            if ([Math]::Abs($frac - 0.5) -gt 1e-6) { $pvTieOnly = $false }
            $d = [Math]::Abs($pair[0] - $pair[1]); if ($d -gt $pvDiffMax) { $pvDiffMax = $d }
        }
    }
}
Check ($pvTieOnly -and $pvDiffMax -le 0.001 + 1e-9) ("the preview's rounded target differs from the run's G on " + $pvDiffRun + " rows, every one a tie (the go figure sits on a half micron) and by one micron at most (" + (Fmt $pvDiffMax) + " mm)")
Check ($pvDiffRun -gt 0) "... and the table does contain such rows (the check above is not vacuous: the two orders of addition do disagree at some ties)"

# =====================================================================================================================
# (7) the soft limits: the same rounding, deciding a verdict
# =====================================================================================================================
$limT = $head.soft_limits
Check ([double]$limT.x_min -eq [double]$cal.x_min_safe_mm -and [double]$limT.x_max -eq [double]$cal.x_max_safe_mm -and [double]$limT.y_min -eq [double]$cal.y_min_safe_mm -and [double]$limT.y_max -eq [double]$cal.y_max_safe_mm -and [double]$limT.x_min -eq 20 -and [double]$limT.x_max -eq 660 -and [double]$limT.y_min -eq 20 -and [double]$limT.y_max -eq 500) "the table's soft limits are the server's own (cal.*_safe_mm: X 20 to 660, Y 20 to 500), which the rows of limit_edge sit on"
$leRows = $table['limit_edge']
$pat = [string]$head.limit_edge_pattern
Check ($pat.Length -eq 3 * $leRows.Count -and $pat -match '^[AR]+$') ("the table's pattern has three verdict letters (run, go-tip, preview) for each of the " + $leRows.Count + " limit_edge rows, and nothing else")
$srvPat = New-Object System.Text.StringBuilder
$tabPat = New-Object System.Text.StringBuilder
$script:zmcReads = 0
foreach ($v in $leRows) { [void]$srvPat.Append((Get-LimitVerdict $v)); [void]$tabPat.Append((Get-TableVerdict $v $limT)) }
$srvText = $srvPat.ToString()
$tabText = $tabPat.ToString()
Check ($srvText -notmatch '\?') "every verdict of the server was understood: the go-tip ended in the limit refusal or in «ZMC not answering» (the read the stub answers with nothing), never anywhere else"
Check ($srvText -ceq $pat) "the server's verdicts (run, go-tip, preview) are exactly the pattern the table records, on all limit_edge rows: a change is a change of behaviour at the limits, to be decided, not a tidy-up"
Check ($srvText -ceq $tabText) "... and they are what the table's own columns give with the limits INCLUSIVE: the run on the rounded G, the go-tip and the preview on the unrounded target"
$goA = 0; $prevDiffers = 0; $runAGoR = 0; $runRGoA = 0
for ($k = 0; $k -lt $leRows.Count; $k++) {
    $c = $srvText.Substring(3 * $k, 3)
    if ($c[1] -eq 'A') { $goA++ }
    if ($c[1] -ne $c[2]) { $prevDiffers++ }
    if ($c[0] -eq 'A' -and $c[1] -eq 'R') { $runAGoR++ }
    if ($c[0] -eq 'R' -and $c[1] -eq 'A') { $runRGoA++ }
}
Check ($script:zmcReads -eq 2 * $goA) ("the ZMC read was reached (and answered nothing) only by the targets the real Start-GantryMoveTo found inside the limits: " + $script:zmcReads + " reads for " + $goA + " accepted targets, two counters each; no move can have been sent")
Check ($prevDiffers -eq 0) "the tip preview and the go-tip give the same verdict on every limit_edge row (both are on the unrounded target)"
Check ($runRGoA -eq 0) "the run never refuses a target the go-tip accepts (rounding to the micron cannot push a point out past a limit that is a whole number of microns)"
Check ($runAGoR -eq [int]$head.limit_edge_split -and $runAGoR -ge 12) ("THE DIVERGENCE AT THE LIMITS, PINNED: the run's check ACCEPTS and the go-tip and the preview REFUSE on " + $runAGoR + " rows (the table records " + $head.limit_edge_split + "): a gantry point less than half a micron past a limit is inside for the run and outside for the go button")
$badOver = New-Object System.Collections.ArrayList
for ($k = 0; $k -lt $leRows.Count; $k++) {
    $c = $srvText.Substring(3 * $k, 3)
    if ($c[0] -eq 'A' -and $c[1] -eq 'R') {
        $v = $leRows[$k]
        $over = [Math]::Max([Math]::Max([double]$limT.x_min - $v[8], $v[8] - [double]$limT.x_max), [Math]::Max([double]$limT.y_min - $v[9], $v[9] - [double]$limT.y_max))
        if (-not ($over -gt 0 -and $over -le 0.0005 + 1e-9)) { [void]$badOver.Add((Join-Vec $v)) }
    }
}
Check ($badOver.Count -eq 0) "every such row is past the limit by LESS than half a micron on the unrounded target (the most the run's rounding can forgive), and none by more"
$axesHit = @{ }
foreach ($v in $leRows) { foreach ($c in @(@('x_min', 8, -1), @('x_max', 8, 1), @('y_min', 9, -1), @('y_max', 9, 1))) { $lv = [double]$limT.($c[0]); if ([Math]::Abs($v[$c[1]] - $lv) -le 0.0011) { $axesHit[$c[0]] = $true } } }
Check ($axesHit.Count -eq 4) "the rows sit on all four limits (X low, X high, Y low, Y high)"
# the stub is back after the verdicts: a point far outside the limits is handed to the recording Start-GantryMoveTo, which checks nothing, and nothing forbidden was reached
$script:moves.Clear()
Set-VecCalib $table['hand'][0]
$rFar = Invoke-NozzleGoTo ([string]$NOZ) 5000.0 200.0 "the vector"
Check ($rFar.ok -eq $true -and $script:moves.Count -eq 1 -and $script:forbidden.Count -eq 0) "the real Start-GantryMoveTo was used only inside Get-LimitVerdict: afterwards the recording stub is back (it asks for the move, as before), and nothing forbidden (a send, a Z or R move, a stop, a write) was reached"

# =====================================================================================================================
# (6) culture and the files
# =====================================================================================================================
Check ([System.Threading.Thread]::CurrentThread.CurrentCulture.Name -eq 'fa-IR') "all of the above ran under the fa-IR culture"

"checks: $total"
"failures: $fails"
if ($fails -gt 0) { exit 1 }
exit 0
