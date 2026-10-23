# Offline test of the cycle executor's STOP (production-cycle plan step 18, 2026-10-22): a STOP at EVERY point of a run, on the machine simulator.
#
# scripts/test_cycle_sim.ps1 runs the executor against scripts/sim/machine_sim.ps1 (the three controllers and the world, watched in their
# PHYSICAL state by monitors). This file sweeps one small run - one board, two parts, the first without an R turn and the second with one,
# 32 ops - and raises a STOP at every point of it, by every door the server has, and requires every one of those stops to end the run
# the same way:
#
#   (1)  a dry run: the ops, the ticks, the commands and the ZMC calls of the run, and where it ends (the reference for everything below);
#   (2)  the second stop door (Port+1) raised after each op k = 0 .. 31 (k = 0: before the first tick), with the lifts ignoring 106r (as
#        far as anyone knows: the effect of 106r on a Z lift is unproven) and again with 106r freezing the lifts where they are;
#   (3)  the operator's STOP route (/api/stop: Invoke-SoftwareStop and the sync) between ticks of the run (every second tick by default);
#   (4)  the second door raised INSIDE a primitive: after each of a spread of ZMC calls of the run (a profile write, a position read,
#        a MOVE, a read-back), and after each head datagram of the run (each Z and R frame);
#   (5)  how many of those stops left a nozzle physically down is PRINTED, for 106r ignored and for 106r freezing the lifts, and not
#        asserted: it is the residual (the prototype left 95 of 200 down).
#
# Every one of those stops must satisfy the same list (Get-SimStopProblems): the run is 'stopped' with a code, with ONE run.end;
# the board frames (106r to the head board, 101n / 102n / 106r to the gantry board) are in the timeline BEFORE the ZMC's first RAPIDSTOP(2);
# the ZMC's RAPIDSTOP(2) and WDOG=0 arrive; the monitors recorded nothing (no MOVE, Z or R frame, valve, feeder or pump after the stop; no
# drag, no crash, no end-stop); no valve was opened, no feeder is energised, the pump was never switched, none of the forbidden frames was
# sent; the gantry stands still and Y1 and Y2 braked on the same figures; the machine is disarmed with its datum forgotten and its drives
# off; and the checkpoint file agrees with the model: its done equals the cycle.place events, and its r_open equals the R steps the lifts
# were really turned by.
#
# The pause sweeps and the fault sweeps are in scripts/test_cycle_pause.ps1 (a file of its own so that each stays inside the runner's
# time limit).
#
# WARNING This is the AUTHOR'S MODEL of the machine, built from the same reading of the documents as the server. A green run says the
# executor and the stop core do what they are written to do against that model; it measures nothing about the real machine. The
# standing residuals are unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no
# guard interlock; no controller or drive enforces a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is
# undetected on the machine; the vendor boards acknowledge nothing, so a Z height, an R angle and a vacuum are beliefs; and the effect of
# 106r on a Z lift is unproven (here a switch, and both settings are swept). Not verified here: Windows PowerShell 5.1, and anything on the
# machine. The first real run happens only with hamed present and a hand on the E-stop.
#
#   pwsh -NoProfile -File scripts/test_cycle_sweeps.ps1
#   -Stride n   samples every n-th tick of section (3) and every n-th point of section (4); the default is 2, which keeps the file at about a
#               minute on pwsh 7 (the runner stops a test after 300 s, and Windows PowerShell 5.1 is slower), and -Stride 1 takes every one
#               (about two minutes). Section (2), the stop after EVERY op, always takes every op.
param([string]$Root = (Join-Path $PSScriptRoot ".."), [int]$Stride = 2)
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
# (1) The dry run
# =====================================================================================================================
$planArgs = @(1, 2, 4, $false, 'air', 'off')
$script:dryOps = New-Object System.Collections.ArrayList
Reset-SimWorld
$null = Start-SimRun (New-SimPlan @planArgs)
$dryZmcAtStart = [MachineSim]::ZmcCalls; $dryHeadAtStart = [MachineSim]::HeadFrames
# tick = the (0-based) tick of the run in which the op was issued: a stop raised after t ticks has seen every op with tick < t.
$script:runOpHook = { param($r, $op) [void]$script:dryOps.Add(@{ seq = [int]$r.op_seq; k = [string]$op.k; label = [string]$op.label; ref = [string]$op.ref; n = [int]$op.n; tick = [int]$script:ticks }) }
$ticks = 0
while ($ticks -lt 3000 -and (Test-RunStateActive ([string]$script:run.state))) { Invoke-SimTick; $ticks++ }
# The ZMC calls and head datagrams the run itself made (the three ticks after it are not the run's).
$dryZmcInRun = [MachineSim]::ZmcCalls - $dryZmcAtStart
$dryHeadInRun = [MachineSim]::HeadFrames - $dryHeadAtStart
Invoke-SimTicks 3
$script:runOpHook = $null
$dryTicks = $ticks
$dryTexts = @([MachineSim]::Texts("", 0, -1))
$dryZmcCalls = [MachineSim]::ZmcCalls
$dryHeadFrames = [MachineSim]::HeadFrames
$dryDpos0 = [MachineSim]::Dpos(0); $dryDpos1 = [MachineSim]::Dpos(1)
$N = $script:dryOps.Count
Check ([string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and $N -eq 32) "(1) the dry run completes 2 of 2 in 32 ops ($N ops, $dryTicks ticks, $dryZmcCalls ZMC calls, $dryHeadFrames head datagrams, $($dryTexts.Count) commands)"
Check ((Get-SimViolations).Count -eq 0 -and $script:simFaults.Count -eq 0) "(1) the dry run is clean: no monitor fired, no tick fault"
$boundaries = @()
$lateFrom = 0
$lateTick = 0
for ($i = 0; $i -lt $N; $i++) {
    if ($script:dryOps[$i].k -ceq 'boundary') { $boundaries += $i }
    if ($script:dryOps[$i].k -ceq 'record') { $lateFrom = $i + 1; $lateTick = [int]$script:dryOps[$i].tick }
}
Check ($boundaries.Count -eq 4) "(1) the run has four boundaries (after each part's pick and after each part's place)"
function Get-OpText([int]$k) {
    if ($k -le 0) { return "before the first op" }
    $o = $script:dryOps[$k - 1]
    return ("after op " + $k + " (" + $o.k + " " + $o.label + " of " + $o.ref + ")")
}

# One stop scenario: a fresh world, the dry run's plan, an arming scriptblock, and a verdict. Returns the verdict's pieces.
function Invoke-StopScenario([hashtable]$world, [scriptblock]$arm, [bool]$completedOk = $false) {
    Reset-SimWorld $world
    $null = Start-SimRun (New-SimPlan @planArgs)
    $script:runOpHook = $null
    $script:simHeadDoneHook = $null
    [MachineSim]::OnZmcDone = $null
    & $arm
    $ended = Wait-SimRunEnd 800
    $script:runOpHook = $null
    $script:simHeadDoneHook = $null
    [MachineSim]::OnZmcDone = $null
    $state = [string]$script:run.state
    $problems = @()
    if ($state -ceq 'stopped' -or ($completedOk -and $state -ceq 'completed')) { $problems = @(Get-SimStopProblems $true $true $completedOk) }
    Advance-Sim 5000
    return @{ ended = $ended; state = $state; code = [string]$script:run.why.code; problems = $problems; down = [int][MachineSim]::NozzlesBelow(0.5); done = [int]$script:run.done }
}

# =====================================================================================================================
# (2) The second stop door raised after each op
# =====================================================================================================================
$downCounts = @{}
foreach ($effect in @(0, 1)) {
    $label106 = $(if ($effect -eq 0) { "106r ignored by the lifts" } else { "106r freezing the lifts" })
    $stops = 0; $down = 0; $inconsistent = 0
    for ($k = 0; $k -lt $N; $k++) {
        $script:sweepK = $k
        $script:sweepFired = $false
        $arm = {
            if ($script:sweepK -eq 0) { Invoke-SimDoorStop 'sweep'; $script:sweepFired = $true }
            else {
                $script:runOpHook = { param($r, $op) if (-not $script:sweepFired -and [int]$r.op_seq -eq $script:sweepK) { $script:sweepFired = $true; Invoke-SimDoorStop 'sweep' } }
            }
        }
        # After the last record only the final boundary is left, and it sends nothing: the run may end 'completed' in the very step in which
        # the door was raised (every placement done), and the stop core then carries the stop out with no run to stop. Before it, never.
        $late = ($k -ge $lateFrom)
        $v = Invoke-StopScenario @{ stop106 = $effect } $arm $late
        $stops++
        if ($v.down -gt 0) { $down++ }
        $endOk = ($v.state -ceq 'stopped' -and $v.code -ne "") -or ($late -and $v.state -ceq 'completed' -and $v.done -eq 2)
        $ok = ($v.ended -and $endOk -and $v.problems.Count -eq 0 -and $script:sweepFired)
        if (-not $ok) { $inconsistent++ }
        if ($effect -eq 0 -or -not $ok) {
            Check-Clean $(if (-not $endOk) { @("the run is '" + $v.state + "'") + $v.problems } else { $v.problems }) ("(2) STOP by the second door " + (Get-OpText $k) + " [" + $label106 + "]: stopped as " + $v.code + ", boards before RAPIDSTOP(2), nothing after, feeders at rest, checkpoint agrees")
        }
    }
    if ($effect -eq 1) { Check ($inconsistent -eq 0) "(2) with 106r freezing the lifts, all $stops stops by the second door are consistent as well" }
    $downCounts["$effect"] = @{ stops = $stops; down = $down }
}

# =====================================================================================================================
# (3) The operator's STOP route between every two ticks
# =====================================================================================================================
$opStops = 0; $opLate = 0; $opDown = @{ 0 = 0; 1 = 0 }
foreach ($effect in @(0, 1)) {
    for ($t = 0; $t -lt $dryTicks; $t += $Stride) {
        $script:sweepT = $t
        $arm = { if ($script:sweepT -gt 0) { Invoke-SimTicks $script:sweepT }; Invoke-SimOperatorStop }
        $v = Invoke-StopScenario @{ stop106 = $effect } $arm
        if ($v.state -ceq 'completed') {
            # Only a stop raised after the last placement's record op has nothing left to stop (the final boundary sends nothing). Before it, a
            # run that "completed" is a stop that was lost - a failure, not a skip.
            if ($t -le $lateTick) { Check $false ("(3) STOP by the operator's route after " + $t + " ticks [106r " + $(if ($effect -eq 0) { "ignored" } else { "freezing" }) + "]: the run ended 'completed' although its last placement is recorded only in tick " + $lateTick + " - the stop was lost") }
            else { $opLate++ }
            continue
        }
        if ($effect -eq 0 -or $v.problems.Count -gt 0 -or $v.state -cne 'stopped') {
            Check-Clean $(if ($v.state -cne 'stopped') { @("the run is '" + $v.state + "'") + $v.problems } else { $v.problems }) ("(3) STOP by the operator's route after " + $t + " ticks (" + ($t * 50) + " ms) [106r " + $(if ($effect -eq 0) { "ignored" } else { "freezing" }) + "]: stopped as " + $v.code + ", boards before RAPIDSTOP(2), nothing after, feeders at rest, checkpoint agrees")
        }
        if ($v.down -gt 0) { $opDown[$effect]++ }
        if ($effect -eq 0) { $opStops++ }
    }
}

# Every tick up to the last placement's record is a stop that must have been executed (the 'completed' answers above are only the ticks after it).
Check ($opStops -ge ([int][Math]::Floor($lateTick / $Stride) + 1)) ("(3) the operator-route sweep executed " + $opStops + " stops (at least " + ([int][Math]::Floor($lateTick / $Stride) + 1) + " = every sampled tick up to the last record, tick " + $lateTick + "), and " + $opLate + " sampled ticks fell after it")

# =====================================================================================================================
# (4) The second door raised INSIDE a primitive
# =====================================================================================================================
# After the m-th ZMC call of the run (the call has been handled by the controller, its answer is on its way back), for a spread of m.
$stepZ = [Math]::Max(1, [int][Math]::Floor($dryZmcInRun / 36.0)) * $Stride
$zmcPoints = @()
for ($m = 1; $m -le $dryZmcInRun; $m += $stepZ) { $zmcPoints += $m }
$zmcDown = 0
$zmcFired = 0
foreach ($m in $zmcPoints) {
    $script:sweepM = $m
    $script:zmcSeen = 0
    $script:sweepFired = $false
    $script:sweepCmd = ""
    $arm = {
        [MachineSim]::OnZmcDone = [System.Action[string]]{
            param($c)
            $script:zmcSeen = [int]$script:zmcSeen + 1
            if (-not $script:sweepFired -and [int]$script:zmcSeen -ge [int]$script:sweepM) { $script:sweepFired = $true; $script:sweepCmd = $c; Invoke-SimDoorStop 'inside a ZMC call' }
        }
    }
    $v = Invoke-StopScenario @{} $arm
    # The points are taken from the ZMC calls the dry run made INSIDE the run, so the door must fire at every one of them: a point it never
    # reached is a sweep that did not test what it says, a failure and not a skip.
    if (-not $script:sweepFired) { Check $false ("(4) STOP by the second door after ZMC call " + $m + " of the run's " + $dryZmcInRun + ": the door never fired (the run is '" + $v.state + "')"); continue }
    $zmcFired++
    Check-Clean $(if ($v.state -cne 'stopped') { @("the run is '" + $v.state + "'") + $v.problems } else { $v.problems }) ("(4) STOP by the second door after ZMC call " + $m + " of the run (" + $script:sweepCmd + "): stopped as " + $v.code + ", boards before RAPIDSTOP(2), nothing after, feeders at rest, checkpoint agrees")
    if ($v.down -gt 0) { $zmcDown++ }
}
Check ($zmcPoints.Count -ge [int][Math]::Max(3, [Math]::Floor(20 / $Stride)) -and $zmcFired -eq $zmcPoints.Count) ("(4) the ZMC-call sweep covered " + $zmcFired + " of " + $zmcPoints.Count + " points of the run's $dryZmcInRun ZMC calls, the door fired at every one")

# After the j-th head datagram of the run (the datagram has been delivered to the board).
$headDown = 0
$headFired = 0
$headPoints = 0
for ($j = 1; $j -le $dryHeadInRun; $j += $Stride) {
    $headPoints++
    $script:sweepJ = $j
    $script:headSeen = 0
    $script:sweepFired = $false
    $script:sweepCmd = ""
    $arm = {
        $script:simHeadDoneHook = {
            param($c)
            $script:headSeen = [int]$script:headSeen + 1
            if (-not $script:sweepFired -and [int]$script:headSeen -ge [int]$script:sweepJ) { $script:sweepFired = $true; $script:sweepCmd = $c; Invoke-SimDoorStop 'after a head datagram' }
        }
    }
    $v = Invoke-StopScenario @{} $arm
    if (-not $script:sweepFired) { Check $false ("(4) STOP by the second door after head datagram " + $j + " of the run's " + $dryHeadInRun + ": the door never fired (the run is '" + $v.state + "')"); continue }
    $headFired++
    Check-Clean $(if ($v.state -cne 'stopped') { @("the run is '" + $v.state + "'") + $v.problems } else { $v.problems }) ("(4) STOP by the second door after head datagram " + $j + " of the run (" + $script:sweepCmd + "): stopped as " + $v.code + ", boards before RAPIDSTOP(2), nothing after, feeders at rest, checkpoint agrees")
    if ($v.down -gt 0) { $headDown++ }
}
Check ($dryHeadInRun -ge 8 -and $headFired -eq $headPoints) "(4) the head-datagram sweep covered $headFired of the run's $dryHeadInRun datagrams (each Z and R frame), the door fired at every one"

# =====================================================================================================================
# (5) The residual, printed
# =====================================================================================================================
"note: STOP by the second door after each of the $N ops (and before the first): stops that left a nozzle physically down 5 s later"
"note:   106r ignored by the lifts : " + $downCounts['0'].down + " of " + $downCounts['0'].stops + " stops left a nozzle down"
"note:   106r freezing the lifts   : " + $downCounts['1'].down + " of " + $downCounts['1'].stops + " stops left a nozzle down"
"note: STOP by the operator's route, one per tick (" + $opStops + " ticks): stops that left a nozzle down: " + $opDown[0] + " (106r ignored), " + $opDown[1] + " (106r freezing)"
"note: STOP inside a ZMC call (" + $zmcPoints.Count + " points): " + $zmcDown + " left a nozzle down; after a head datagram: " + $headDown
"note: whether a software stop raises a nozzle that is down is the unproven effect of 106r, and nothing here says what the E-stop does to a nozzle that is down. Residual, unchanged."

Remove-Item -LiteralPath $simDir -Recurse -Force -ErrorAction SilentlyContinue
"checks: $total"
"failures: $fails"
if ($fails -gt 0) { exit 1 }
