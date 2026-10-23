# Offline test of the cycle executor's FAULTS (production-cycle plan step 18, 2026-10-22), each injected at a spread of points of a run, on
# the machine simulator.
#
# scripts/test_cycle_sim.ps1 injects every fault at three places in a run. This file injects the faults the plan lists at EVERY op of one
# small run (one board, two parts, the first without an R turn and the second with one, 32 ops): after op k, for k = 0 .. 31 (k = 0:
# before the first tick; -Stride 4 samples every fourth), and requires what the plan requires of a fault:
#
#   - the run ends 'stopped', with the fault's own code and the stop's cause;
#   - the board frames (106r to the head board, 101n / 102n / 106r to the gantry board) are in the timeline BEFORE the ZMC's first
#     RAPIDSTOP(2), and RAPIDSTOP(2) and WDOG=0 are attempted (they arrive unless the fault is the ZMC being dead);
#   - nothing is sent after the stop (no MOVE, Z or R frame, valve, feeder or pump), no feeder is left energised, no valve was opened, none
#     of the frames the cycle never sends was sent, the machine is disarmed with its datum forgotten, and the checkpoint agrees with the
#     physical R (Get-SimStopProblems).
#
# A fault is only a fault to a run that still has an op to notice it with. For each fault the file names the ops that notice it
# (a MOVE refused needs a later MOVE; dropped pulses need a later MOVE; a Z frame that does not leave needs a later Z or R op; a
# fault the watch sees before each op - the arm cleared, the drives disabled, the datum forgotten - needs any later op; a head board that
# restarted or a limit token, which arrive with the next tick, need a tick left; a silent position stream needs a second of the run left). Where a later op that notices it exists, the run
# MUST end stopped with the fault's code; where none does, the run may complete (and every placement is then done), and if it stops
# anyway it is with the same code and cleanly.
#
# WARNING This is the AUTHOR'S MODEL of the machine, built from the same reading of the documents as the server. A green run says the
# executor and the stop core do what they are written to do against that model; it measures nothing about the real machine. The standing
# residuals are unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard
# interlock; no controller or drive enforces a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is
# undetected on the machine; the vendor boards acknowledge nothing, so a Z height, an R angle and a vacuum are beliefs; and the effect of
# 106r on a Z lift is unproven - a stop may leave a nozzle down (the counts are printed, not asserted). A dead ZMC cannot be told to
# stop: the E-stop is the only stop known to reach all three controllers. Not verified here: Windows PowerShell 5.1, and anything on the
# machine. The first real run happens only with hamed present and a hand on the E-stop.
#
#   pwsh -NoProfile -File scripts/test_cycle_faultk.ps1            (-Stride 4 by default, about a minute on pwsh 7; -Stride 1 injects every
#                                                                   fault at every op: about three minutes, over the runner's 300 s on a slow shell)
param([string]$Root = (Join-Path $PSScriptRoot ".."), [int]$Stride = 4)
$ErrorActionPreference = 'Stop'
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
[System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
if ($Stride -lt 1) { $Stride = 1 }

$fails = 0
$total = 0
function Check([bool]$ok, [string]$what) {
    $script:total++
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}
function Check-Clean($problems, [string]$what) {
    $list = @($problems | Where-Object { $null -ne $_ -and [string]$_ -ne "" })
    if ($list.Count -eq 0) { Check $true $what } else { Check $false ($what + " - " + ($list -join " | ")) }
}

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource -Root $Root
$HeadIp = "192.0.2.2"; $GantryIp = "192.0.2.1"; $ZmcIp = "127.0.0.1"; $controllerConnected = $true
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
$simDir = Join-Path ([System.IO.Path]::GetTempPath()) ("cyclesim-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $simDir | Out-Null
. (Join-Path $PSScriptRoot 'sim/machine_sim.ps1')

# =====================================================================================================================
# The dry run
# =====================================================================================================================
$planArgs = @(1, 2, 4, $false, 'air', 'off')
$script:dryOps = New-Object System.Collections.ArrayList
Reset-SimWorld
$null = Start-SimRun (New-SimPlan @planArgs)
$script:runOpHook = { param($r, $op) [void]$script:dryOps.Add(@{ seq = [int]$r.op_seq; k = [string]$op.k; label = [string]$op.label; ref = [string]$op.ref; tick = [int]$script:simTicks }) }
$t0 = $script:simTicks
while (($script:simTicks - $t0) -lt 3000 -and (Test-RunStateActive ([string]$script:run.state))) { Invoke-SimTick }
$script:runOpHook = $null
$dryEndTick = [int]$script:simTicks
$opCount = $script:dryOps.Count
Check ([string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and $opCount -eq 32) "the dry run completes 2 of 2 in 32 ops ($opCount ops, $($dryEndTick - $t0) ticks)"
Check ((Get-SimViolations).Count -eq 0 -and $script:simFaults.Count -eq 0) "the dry run is clean: no monitor fired, no tick fault"

# The ops after the last record are only the final boundary, which sends nothing and waits for nothing: after op lateFrom the run ends in the
# very step in which a fault was injected, with no tick between. A fault that reaches the server through the tick (a board's report: a
# head board that announced itself again, a limit token) is only seen on the NEXT tick, so it needs a tick to be left: k < lateFrom. The
# flags a fault sets directly (the arm cleared, the drives disabled, the datum forgotten) are read before the final boundary as well.
$lateFrom = 0
for ($i = 0; $i -lt $opCount; $i++) { if ($script:dryOps[$i].k -ceq 'record') { $lateFrom = $i + 1 } }
Check ($lateFrom -eq 31) "the last record is op 31, so a fault that arrives with the next tick is not seen by a run that ends in the same step ($lateFrom)"

# Whether an op of one of the kinds is left after op k (the ops k+1 .. 32; for k = 0 all of them).
function Test-OpsLeft([int]$k, [string[]]$kinds) {
    for ($i = $k; $i -lt $opCount; $i++) { if ($kinds -ccontains [string]$script:dryOps[$i].k) { return $true } }
    return $false
}
# The model's milliseconds left in the dry run after op k.
function Get-MsLeft([int]$k) {
    if ($k -le 0) { return ([double](($dryEndTick - $t0) * 50)) }
    return ([double](($dryEndTick - [int]$script:dryOps[$k - 1].tick) * 50))
}
function Get-OpText([int]$k) {
    if ($k -le 0) { return "before the first op" }
    $o = $script:dryOps[$k - 1]
    return ("after op " + $k + " (" + $o.k + " " + $o.label + " of " + $o.ref + ")")
}

$allKinds = @('move', 'wait_gantry', 'z_down', 'z_up', 'wait_z', 'r_turn', 'r_back', 'record', 'boundary')
$zKinds = @('z_down', 'z_up', 'r_turn', 'r_back')
# name; code; the stop's cause (any of); needs: the ops that notice it (a scriptblock of k -> bool); act; zmc / head answer after the fault;
# warm; skip0: the fault cannot be injected before the first tick (it is a throw inside the executor's own seam).
$faults = @(
    @{ name = 'ZMC lost'; code = 'zmc_not_answering'; cause = @('zmc_not_answering', 'cycle_fault'); zmc = $false
       needs = { param($k) Test-OpsLeft $k @('move', 'wait_gantry', 'z_down') }; act = { [MachineSim]::DeadAtMs = [MachineSim]::Now } }
    @{ name = 'MOVE refused (rc 4)'; code = 'zmc_move_refused'; cause = @('cycle_fault'); needs = { param($k) Test-OpsLeft $k @('move') }
       act = { [MachineSim]::RefusePrefix = 'MOVE('; [MachineSim]::RefuseRc = 4 } }
    @{ name = 'axis alarm'; code = 'axis_alarm'; cause = @('axis_alarm'); needs = { param($k) Test-OpsLeft $k @('move', 'wait_gantry', 'z_down') }
       act = { [MachineSim]::AlarmAtMs = [MachineSim]::Now; [MachineSim]::AlarmAxis = 1 } }
    @{ name = 'dropped pulses'; code = 'gantry_off_target'; cause = @('cycle_fault'); needs = { param($k) Test-OpsLeft $k @('move') }
       act = { [MachineSim]::ShortNext = 2000.0 } }
    @{ name = 'stalled axis'; code = 'move_timeout'; cause = @('move_timeout'); needs = { param($k) Test-OpsLeft $k @('move') }
       act = { [MachineSim]::Hang = $true } }
    @{ name = 'head board restart'; code = 'head_rebooted'; cause = @('cycle_fault'); needs = { param($k) $k -lt $lateFrom }; warm = 6000
       act = { [MachineSim]::RebootHead(); Sync-SimReports } }
    @{ name = 'position stream silent'; code = 'gantry_board_silent'; cause = @('cycle_fault'); needs = { param($k) (Get-MsLeft $k) -ge 1600.0 }
       act = { $script:simStreamOn = $false } }
    @{ name = 'throwing step'; code = 'step_exception'; cause = @('cycle_fault'); needs = { param($k) $true }; skip0 = $true; act = { throw "injected failure" } }
    @{ name = 'armed cleared'; code = 'not_armed'; cause = @('cycle_fault'); needs = { param($k) $true }; act = { $script:machineState.armed = $false } }
    @{ name = 'gantry_enabled cleared'; code = 'gantry_not_enabled'; cause = @('cycle_fault'); needs = { param($k) $true }; act = { $script:machineState.gantry_enabled = $false } }
    @{ name = 'datum forgotten'; code = 'datum_lost'; cause = @('cycle_fault'); needs = { param($k) $true }; act = { $script:machineState.datum_set = $false } }
    @{ name = 'limit token y+'; code = 'limit_token'; cause = @('cycle_fault'); needs = { param($k) $k -lt $lateFrom }; act = { Send-SimBoardWord 'gantry' 'y+' } }
    @{ name = 'Z datagram does not leave'; code = 'frame_not_sent'; cause = @('cycle_fault'); needs = { param($k) Test-OpsLeft $k $zKinds }
       act = { [MachineSim]::HeadSendFails = 1 } }
)

$leftDown = @()
$mustStop = 0; $mayComplete = 0; $completedEarly = 0
foreach ($f in $faults) {
    $stoppedHere = 0
    for ($k = 0; $k -lt $opCount; $k += $Stride) {
        if ($k -eq 0 -and $f.ContainsKey('skip0')) { continue }
        $o = @{}
        if ($f.ContainsKey('warm')) { $o.warmMs = $f.warm }
        Reset-SimWorld $o
        $null = Start-SimRun (New-SimPlan @planArgs)
        $script:faultK = $k
        $script:faultFired = $false
        $script:faultAct = $f.act
        $script:runOpHook = $null
        if ($k -eq 0) { $script:faultFired = $true; & $f.act }
        else { $script:runOpHook = { param($r, $op) if (-not $script:faultFired -and [int]$r.op_seq -eq $script:faultK) { $script:faultFired = $true; & $script:faultAct } } }
        $ended = Wait-SimRunEnd 1800
        $script:runOpHook = $null
        $state = [string]$script:run.state
        $code = [string]$script:run.why.code
        $must = [bool](& $f.needs $k)
        $problems = New-Object System.Collections.ArrayList
        if (-not $script:faultFired) { [void]$problems.Add("the fault was never injected") }
        if (-not $ended) { [void]$problems.Add("the run did not end (state " + $state + ")") }
        if ($must) {
            $mustStop++
            if ($state -cne 'stopped') { [void]$problems.Add("the run is '" + $state + "', not 'stopped'") }
        } else {
            $mayComplete++
            if ($state -ceq 'completed') { $completedEarly++ }
            elseif ($state -cne 'stopped') { [void]$problems.Add("the run is '" + $state + "'") }
        }
        if ($state -ceq 'stopped') {
            $stoppedHere++
            if ($code -cne [string]$f.code) { [void]$problems.Add("the code is '" + $code + "', not " + [string]$f.code) }
            $lastCause = ""
            if ($null -ne $script:lastStop) { $lastCause = [string]$script:lastStop.cause }
            if (@($f.cause) -cnotcontains $lastCause) { [void]$problems.Add("the stop's cause is '" + $lastCause + "', not " + (@($f.cause) -join " or ")) }
            $zmcAns = $true; if ($f.ContainsKey('zmc')) { $zmcAns = [bool]$f.zmc }
            foreach ($q in (Get-SimStopProblems $zmcAns $true)) { [void]$problems.Add($q) }
        } elseif ($state -ceq 'completed') {
            if ([int]$script:run.done -ne 2) { [void]$problems.Add("completed with done = " + [int]$script:run.done) }
            foreach ($v in (Get-SimViolations)) { [void]$problems.Add("monitor: " + $v) }
        }
        $verb = $(if ($must) { "ends 'stopped' as " + $f.code + " with the board frames before RAPIDSTOP(2), nothing after, feeders at rest, checkpoint agrees" } else { "no op left notices it: stopped as " + $f.code + " cleanly, or completed with every placement done" })
        Check-Clean @($problems.ToArray()) ("" + $f.name + " injected " + (Get-OpText $k) + ": " + $verb)
        Advance-Sim 3000
        if ($state -ceq 'stopped') { $leftDown += [int][MachineSim]::NozzlesBelow(0.5) }
    }
    Check ($stoppedHere -gt 0) ("" + $f.name + ": at least one injection point stopped the run (" + $stoppedHere + ")")
}
"note: " + $mustStop + " injections had an op left that notices the fault, " + $mayComplete + " had none (" + $completedEarly + " of those completed)"
"note: after the stops (106r ignored by the lifts in the model) the number of nozzles physically left down was: " + (($leftDown | Group-Object | Sort-Object Name | ForEach-Object { $_.Count.ToString() + " stops with " + $_.Name }) -join ", ")
"note: whether a software stop raises a nozzle that is down is the unproven effect of 106r. Residual, unchanged."

Remove-Item -LiteralPath $simDir -Recurse -Force -ErrorAction SilentlyContinue
"checks: $total"
"failures: $fails"
if ($fails -gt 0) { exit 1 }
