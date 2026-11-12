# Offline test of the cycle executor's STOP in the PICK modes (production-cycle plan step 20, 2026-10-22): a STOP at EVERY point of a
# pick_to_reject run, on the machine simulator. The pick-mode counterpart of scripts/test_cycle_sweeps.ps1 (step 18's, which sweeps the air
# run and holds the air list of what a stop must leave).
#
# scripts/test_cycle_pick.ps1 runs the pick ops against scripts/sim/machine_sim.ps1 (the three controllers and the world with parts, watched
# in their PHYSICAL state by monitors). This file sweeps one small pick run - one board, two parts of feeder 3 taken by nozzles 1 and 2, 40
# ops - and raises a STOP at every point of it, by every door the server has, and requires every one of those stops to end the run the
# same way:
#
#   (1)  a dry run: the ops, the ticks, the ZMC calls, the head datagrams and the gantry datagrams of the run, and where it ends;
#   (2)  the second stop door (Port+1) raised after each op k = 0 .. 39 (k = 0: before the first tick), with the lifts ignoring 106r (as far as
#        anyone knows: the effect of 106r on a Z lift is unproven) and again with 106r freezing the lifts where they are;
#   (3)  the operator's STOP route (/api/stop: Invoke-SoftwareStop and the sync) between ticks of the run (every third tick by default);
#   (4)  the second door raised INSIDE a primitive: after each of a spread of ZMC calls, after each head datagram (each Z frame and each
#        vacuum frame), and after each gantry datagram, the feeder worker's included (the model step after it left);
#   (5)  how many of those stops left a nozzle physically down and how many left a part on a nozzle is PRINTED, and not asserted: it is the
#        residual (a stop leaves the vacuum as it was told to be, so a held part is not dropped, and does not raise a nozzle that is down).
#
# Every one of those stops must satisfy the whole list of Get-SimStopProblems for a pick run (see it in scripts/sim/machine_sim.ps1), and
# in addition:
#   - the nozzles the run names as held are EXACTLY the nozzle of the placement whose vacuum_on has completed and whose vacuum_off has not
#     (worked out from the dry run's ops, not from the executor), and the model's valves agree;
#   - no part was lost (a stop never lets one go anywhere but where the run was taking it) and none was dropped off the bin;
#   - no vacuum-closing frame left after the first stop frame (the vacuum is left as it is), and no blow valve is open;
#   - no lower-lamp frame (10190k / 10190q) left after the first stop frame: the run's OFF at its end is not sent once a STOP has been accepted.
#
# WARNING This is the AUTHOR'S MODEL of the machine, built from the same reading of the documents as the server. A green run says the
# executor and the stop core do what they are written to do against that model; it measures nothing about the real machine. The standing
# residuals are unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard
# interlock; no controller or drive enforces a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is
# undetected on the machine; the vendor boards acknowledge nothing, so a Z height, an R angle, a vacuum and a held part are beliefs; and
# the effect of 106r on a Z lift is unproven (here a switch, and both settings are swept). Not verified here: Windows PowerShell 5.1, and
# anything on the machine. The first real run happens only with hamed present and a hand on the E-stop.
#
#   pwsh -NoProfile -File scripts/test_cycle_pick_sweeps.ps1
#   -Stride n   samples every n-th tick of section (3) and every n-th ZMC call of section (4) (every head and gantry datagram is always taken); the default is 3, which keeps the file inside the
#               runner's 300 s on pwsh 7 (Windows PowerShell 5.1 is slower), and -Stride 1 takes every one. Section (2), the stop after EVERY
#               op, always takes every op.
param([string]$Root = (Join-Path $PSScriptRoot ".."), [int]$Stride = 3)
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
$simDir = Join-Path ([System.IO.Path]::GetTempPath()) ("cyclepicksweep-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $simDir | Out-Null
. (Join-Path $PSScriptRoot 'sim/machine_sim.ps1')

function Get-SimEvents([string]$link, [string]$regex, [int]$from = 0) {
    $out = New-Object System.Collections.ArrayList
    $rx = New-Object System.Text.RegularExpressions.Regex($regex, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    $tl = [MachineSim]::Timeline
    for ($i = [Math]::Max(0, $from); $i -lt $tl.Count; $i++) {
        $e = $tl[$i]
        if (($link -eq "" -or $e.Link -ceq $link) -and [bool]$e.Left -and $rx.IsMatch([string]$e.Text)) { [void]$out.Add(@{ i = $i; at = [double]$e.At; text = [string]$e.Text }) }
    }
    return @($out.ToArray())
}

# =====================================================================================================================
# (1) The dry run
# =====================================================================================================================
$planArgs = @(1, 2, 2, $false, 'pick_to_reject', 'off')
$biteEdit = { param($c) $c.pick_bite_mm = [ordered]@{ mm = 0.2; source = 'operator' } }
function New-SweepWorld([hashtable]$o = @{}) {
    $o['pick'] = $true
    $o['cycleEdit'] = $biteEdit
    Reset-SimWorld $o
}
$script:dryOps = New-Object System.Collections.ArrayList
New-SweepWorld
$null = Start-SimRun (New-SimPlan @planArgs)
$dryZmcAtStart = [MachineSim]::ZmcCalls; $dryHeadAtStart = [MachineSim]::HeadFrames; $dryGantryAtStart = [MachineSim]::GantryFrames
$script:runOpHook = { param($r, $op) [void]$script:dryOps.Add(@{ seq = [int]$r.op_seq; k = [string]$op.k; label = [string]$op.label; ref = [string]$op.ref; n = [int]$op.n; tick = [int]$script:ticks }) }
$ticks = 0
while ($ticks -lt 3000 -and (Test-RunStateActive ([string]$script:run.state))) { Invoke-SimTick; $ticks++ }
$dryZmcInRun = [MachineSim]::ZmcCalls - $dryZmcAtStart
$dryHeadInRun = [MachineSim]::HeadFrames - $dryHeadAtStart
$dryGantryInRun = [MachineSim]::GantryFrames - $dryGantryAtStart
Invoke-SimTicks 3
$script:runOpHook = $null
$dryTicks = $ticks
$dryTexts = @([MachineSim]::Texts("", 0, -1))
$N = $script:dryOps.Count
$dryParts = Get-SimParts
Check ([string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and $N -eq 40) "(1) the dry run completes 2 of 2 in 40 ops ($N ops, $dryTicks ticks, $dryZmcInRun ZMC calls, $dryHeadInRun head datagrams, $dryGantryInRun gantry datagrams, $($dryTexts.Count) commands)"
Check ((Get-SimViolations).Count -eq 0 -and $script:simFaults.Count -eq 0 -and $dryParts.in_bin -eq 2 -and $dryParts.lost -eq 0) "(1) the dry run is clean: no monitor fired, no tick fault, both parts in the bin"
$boundaries = @(); $lateFrom = 0; $lateTick = 0
$vacWindows = @()
for ($i = 0; $i -lt $N; $i++) {
    $o = $script:dryOps[$i]
    if ($o.k -ceq 'boundary') { $boundaries += $i }
    # In a pick run the last placement's record is immediate (no R to wait for), so a stop raised after the op BEFORE it finds the run completing in the
    # same step: the late stops start there (air mode's record waits for R's busy window, which is why step 18's start one later).
    if ($o.k -ceq 'record') { $lateFrom = $i; $lateTick = [int]$o.tick }
    if ($o.k -ceq 'vacuum_on') {
        $off = -1
        for ($j = $i + 1; $j -lt $N; $j++) { if ($script:dryOps[$j].k -ceq 'vacuum_off' -and $script:dryOps[$j].n -eq $o.n) { $off = $j; break } }
        $vacWindows += ,@{ n = [int]$o.n; on = $i; off = $off }
    }
}
Check ($boundaries.Count -eq 4 -and $vacWindows.Count -eq 2 -and (@($vacWindows | Where-Object { $_.off -lt 0 }).Count -eq 0)) "(1) the run has four boundaries and two vacuum windows (one per nozzle)"
# The nozzles that must be named held after k ops have completed: those whose vacuum_on has completed and whose vacuum_off has not.
function Get-ExpectedHeld([int]$k) {
    return @($vacWindows | Where-Object { $_.on -lt $k -and $_.off -ge $k } | ForEach-Object { [int]$_.n } | Sort-Object)
}
function Get-OpText([int]$k) {
    if ($k -le 0) { return "before the first op" }
    $o = $script:dryOps[$k - 1]
    return ("after op " + $k + " (" + $o.k + " " + $o.label + " of " + $o.ref + ")")
}

# One stop scenario: a fresh world, the dry run's plan, an arming scriptblock, and a verdict. Returns the verdict's pieces.
function Invoke-StopScenario([hashtable]$world, [scriptblock]$arm, [bool]$completedOk = $false) {
    New-SweepWorld $world
    $null = Start-SimRun (New-SimPlan @planArgs)
    $script:runOpHook = $null
    $script:simHeadDoneHook = $null
    $script:simGantryDoneHook = $null
    $script:simStepHook = $null
    [MachineSim]::OnZmcDone = $null
    & $arm
    $ended = Wait-SimRunEnd 1000
    $script:runOpHook = $null
    $script:simHeadDoneHook = $null
    $script:simGantryDoneHook = $null
    $script:simStepHook = $null
    [MachineSim]::OnZmcDone = $null
    $state = [string]$script:run.state
    $problems = @()
    $held = @(Get-RunHeldList $script:run | ForEach-Object { [int]$_.nozzle } | Sort-Object)
    if ($state -ceq 'stopped' -or ($completedOk -and $state -ceq 'completed')) {
        $problems = @(Get-SimStopProblems $true $true $completedOk $true $false)
        # The vacuum is left as it is: no vacuum-closing frame after the first stop frame.
        $f = Get-SimStopFrames 0
        $first = [int]$f.head106
        if ($first -ge 0) {
            $late = @(Get-SimEvents 'head' '^00([1-9]|1[0-2])q$' $first)
            if ($late.Count -gt 0) { $names = (($late | ForEach-Object { $_.text }) -join ", "); $problems += ("a vacuum was closed after the stop: " + $names) }
        }
        # The lower lamp's OFF is the one frame a run sends when it completes, and it is not sent once a STOP has been accepted (step 20 review: it
        # would follow the stop's own frames): no 10190 frame after the first stop frame, whichever of the head's 106r and the gantry's 101n is first.
        $firstStop = [int]$f.head106
        if ([int]$f.gantry101n -ge 0 -and ($firstStop -lt 0 -or [int]$f.gantry101n -lt $firstStop)) { $firstStop = [int]$f.gantry101n }
        if ($firstStop -ge 0) {
            $lampLate = @(Get-SimEvents 'gantry' '^10190[kq]$' $firstStop)
            if ($lampLate.Count -gt 0) { $problems += ("the lower lamp was switched after the stop's first frame: " + (($lampLate | ForEach-Object { $_.text }) -join ", ")) }
        }
        if ([MachineSim]::Lost -ne 0) { $problems += ("a part was lost (" + [MachineSim]::Lost + ")") }
    }
    $heldPhys = @(); for ($n = 1; $n -le 12; $n++) { if ([MachineSim]::Holding[$n]) { $heldPhys += $n } }
    Advance-Sim 5000
    return @{ ended = $ended; state = $state; code = [string]$script:run.why.code; problems = $problems; down = [int][MachineSim]::NozzlesBelow(0.5); done = [int]$script:run.done; held = $held; heldPhys = $heldPhys }
}

# =====================================================================================================================
# (2) The second stop door raised after each op
# =====================================================================================================================
$downCounts = @{}
foreach ($effect in @(0, 1)) {
    $label106 = $(if ($effect -eq 0) { "106r ignored by the lifts" } else { "106r freezing the lifts" })
    $stops = 0; $down = 0; $heldStops = 0; $inconsistent = 0
    for ($k = 0; $k -lt $N; $k++) {
        $script:sweepK = $k
        $script:sweepFired = $false
        $arm = {
            if ($script:sweepK -eq 0) { Invoke-SimDoorStop 'sweep'; $script:sweepFired = $true }
            else {
                $script:runOpHook = { param($r, $op) if (-not $script:sweepFired -and [int]$r.op_seq -eq $script:sweepK) { $script:sweepFired = $true; Invoke-SimDoorStop 'sweep' } }
            }
        }
        # After the last record only the final boundary is left, and it sends nothing: the run may end 'completed' in the very step in which the
        # door was raised (every placement done, the lamp switched off), and the stop core then carries the stop out with no run to stop.
        $late = ($k -ge $lateFrom)
        $v = Invoke-StopScenario @{ stop106 = $effect } $arm $late
        $stops++
        if ($v.down -gt 0) { $down++ }
        if ($v.heldPhys.Count -gt 0) { $heldStops++ }
        $endOk = ($v.state -ceq 'stopped' -and $v.code -ne "") -or ($late -and $v.state -ceq 'completed' -and $v.done -eq 2)
        $expect = @(Get-ExpectedHeld $k)
        $heldOk = $true
        if ($v.state -ceq 'stopped') { $heldOk = (($v.held -join ',') -ceq ($expect -join ',')) }
        $ok = ($v.ended -and $endOk -and $v.problems.Count -eq 0 -and $script:sweepFired -and $heldOk)
        if (-not $ok) { $inconsistent++ }
        if ($effect -eq 0 -or -not $ok) {
            $extra = @()
            if (-not $endOk) { $extra += ("the run is '" + $v.state + "'") }
            if (-not $heldOk) { $extra += ("the run names [" + ($v.held -join ',') + "] as held, the ops say [" + ($expect -join ',') + "]") }
            Check-Clean (@($extra) + $v.problems) ("(2) STOP by the second door " + (Get-OpText $k) + " [" + $label106 + "]: stopped as " + $v.code + ", boards before RAPIDSTOP(2), nothing after, feeders at rest, blow closed, held nozzles " + $(if ($expect.Count -gt 0) { "[" + ($expect -join ',') + "] and left as they were" } else { "none" }) + ", checkpoint agrees")
        }
    }
    if ($effect -eq 1) { Check ($inconsistent -eq 0) "(2) with 106r freezing the lifts, all $stops stops by the second door are consistent as well" }
    $downCounts["$effect"] = @{ stops = $stops; down = $down; held = $heldStops }
}

# =====================================================================================================================
# (3) The operator's STOP route between ticks
# =====================================================================================================================
$opStops = 0; $opLate = 0; $opDown = @{ 0 = 0; 1 = 0 }; $opHeld = @{ 0 = 0; 1 = 0 }
foreach ($effect in @(0, 1)) {
    $stepT = $(if ($effect -eq 0) { $Stride } else { $Stride * 2 })
    for ($t = 0; $t -lt $dryTicks; $t += $stepT) {
        $script:sweepT = $t
        $arm = { if ($script:sweepT -gt 0) { Invoke-SimTicks $script:sweepT }; Invoke-SimOperatorStop }
        $v = Invoke-StopScenario @{ stop106 = $effect } $arm
        if ($v.state -ceq 'completed') {
            if ($t -le $lateTick) { Check $false ("(3) STOP by the operator's route after " + $t + " ticks [106r " + $(if ($effect -eq 0) { "ignored" } else { "freezing" }) + "]: the run ended 'completed' although its last placement is recorded only in tick " + $lateTick + " - the stop was lost") }
            else { $opLate++ }
            continue
        }
        if ($effect -eq 0 -or $v.problems.Count -gt 0 -or $v.state -cne 'stopped') {
            Check-Clean $(if ($v.state -cne 'stopped') { @("the run is '" + $v.state + "'") + $v.problems } else { $v.problems }) ("(3) STOP by the operator's route after " + $t + " ticks (" + ($t * 50) + " ms) [106r " + $(if ($effect -eq 0) { "ignored" } else { "freezing" }) + "]: stopped as " + $v.code + ", boards before RAPIDSTOP(2), nothing after, feeders at rest, blow closed, held nozzles agree with the vacuum, checkpoint agrees")
        }
        if ($v.down -gt 0) { $opDown[$effect]++ }
        if ($v.heldPhys.Count -gt 0) { $opHeld[$effect]++ }
        if ($effect -eq 0) { $opStops++ }
    }
}
Check ($opStops -ge ([int][Math]::Floor($lateTick / $Stride) + 1)) ("(3) the operator-route sweep executed " + $opStops + " stops (at least " + ([int][Math]::Floor($lateTick / $Stride) + 1) + " = every sampled tick up to the last record, tick " + $lateTick + "), and " + $opLate + " sampled ticks fell after it")

# =====================================================================================================================
# (4) The second door raised INSIDE a primitive, and after each gantry datagram
# =====================================================================================================================
$stepZ = [Math]::Max(1, [int][Math]::Floor($dryZmcInRun / 30.0)) * $Stride
$zmcPoints = @()
for ($m = 1; $m -le $dryZmcInRun; $m += $stepZ) { $zmcPoints += $m }
$zmcDown = 0; $zmcFired = 0; $zmcHeld = 0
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
    if (-not $script:sweepFired) { Check $false ("(4) STOP by the second door after ZMC call " + $m + " of the run's " + $dryZmcInRun + ": the door never fired (the run is '" + $v.state + "')"); continue }
    $zmcFired++
    Check-Clean $(if ($v.state -cne 'stopped') { @("the run is '" + $v.state + "'") + $v.problems } else { $v.problems }) ("(4) STOP by the second door after ZMC call " + $m + " of the run (" + $script:sweepCmd + "): stopped as " + $v.code + ", boards before RAPIDSTOP(2), nothing after, feeders at rest, held nozzles agree with the vacuum, checkpoint agrees")
    if ($v.down -gt 0) { $zmcDown++ }
    if ($v.heldPhys.Count -gt 0) { $zmcHeld++ }
}
Check ($zmcPoints.Count -ge 8 -and $zmcFired -eq $zmcPoints.Count) ("(4) the ZMC-call sweep covered " + $zmcFired + " of " + $zmcPoints.Count + " points of the run's $dryZmcInRun ZMC calls, the door fired at every one")

# After the j-th head datagram of the run: each Z frame and each vacuum frame.
$headDown = 0; $headFired = 0; $headPoints = 0; $headHeld = 0
for ($j = 1; $j -le $dryHeadInRun; $j++) {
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
    Check-Clean $(if ($v.state -cne 'stopped') { @("the run is '" + $v.state + "'") + $v.problems } else { $v.problems }) ("(4) STOP by the second door after head datagram " + $j + " of the run (" + $script:sweepCmd + "): stopped as " + $v.code + ", boards before RAPIDSTOP(2), nothing after, feeders at rest, held nozzles agree with the vacuum, checkpoint agrees")
    if ($v.down -gt 0) { $headDown++ }
    if ($v.heldPhys.Count -gt 0) { $headHeld++ }
}
Check ($dryHeadInRun -ge 12 -and $headFired -eq $headPoints) "(4) the head-datagram sweep covered $headFired of the run's $dryHeadInRun datagrams (each Z frame and each vacuum frame), the door fired at every one"

# After the g-th gantry datagram the model took in (the stroke's frames, the worker's included, and the lamp): the door is raised at the first
# model step at which the board has received g frames, which is between two passes of the worker, as a stop landing on the real worker can be.
$gantryDown = 0; $gantryFired = 0; $gantryPoints = 0
for ($g = 1; $g -le $dryGantryInRun; $g++) {
    $gantryPoints++
    $script:sweepG = $g
    $script:sweepFired = $false
    $script:sweepCmd = ""
    $script:gBase = 0
    $arm = {
        $script:gBase = [int][MachineSim]::GantryFrames
        $script:simStepHook = {
            if (-not $script:sweepFired -and ([int][MachineSim]::GantryFrames - [int]$script:gBase) -ge [int]$script:sweepG) {
                $script:sweepFired = $true
                $tl = [MachineSim]::Timeline
                $script:sweepCmd = [string]$tl[$tl.Count - 1].Text
                Invoke-SimDoorStop 'after a gantry datagram'
            }
        }
    }
    $v = Invoke-StopScenario @{} $arm $true
    if (-not $script:sweepFired) { Check $false ("(4) STOP by the second door after gantry datagram " + $g + " of the run's " + $dryGantryInRun + ": the door never fired (the run is '" + $v.state + "')"); continue }
    $gantryFired++
    $okEnd = ($v.state -ceq 'stopped' -and $v.code -ne "") -or ($v.state -ceq 'completed' -and $v.done -eq 2)
    Check-Clean $(if (-not $okEnd) { @("the run is '" + $v.state + "'") + $v.problems } else { $v.problems }) ("(4) STOP by the second door after gantry datagram " + $g + " of the run (" + $script:sweepCmd + "): ended " + $v.state + ", boards before RAPIDSTOP(2), nothing after, every feeder at rest and nothing queued, checkpoint agrees")
    if ($v.down -gt 0) { $gantryDown++ }
}
Check ($dryGantryInRun -ge 7 -and $gantryFired -eq $gantryPoints) "(4) the gantry-datagram sweep covered $gantryFired of the run's $dryGantryInRun datagrams (every stroke's three frames and the lamp), the door fired at every one"

# =====================================================================================================================
# (5) The residual, printed
# =====================================================================================================================
"note: STOP by the second door after each of the $N ops (and before the first): stops that left a nozzle physically down 5 s later, and stops that left a part on a nozzle"
"note:   106r ignored by the lifts : " + $downCounts['0'].down + " of " + $downCounts['0'].stops + " stops left a nozzle down; " + $downCounts['0'].held + " left a part on a nozzle (the vacuum is left as it was told to be)"
"note:   106r freezing the lifts   : " + $downCounts['1'].down + " of " + $downCounts['1'].stops + " stops left a nozzle down; " + $downCounts['1'].held + " left a part on a nozzle"
"note: STOP by the operator's route (" + $opStops + " ticks): stops that left a nozzle down: " + $opDown[0] + " (106r ignored), " + $opDown[1] + " (106r freezing); a part on a nozzle: " + $opHeld[0] + ", " + $opHeld[1]
"note: STOP inside a ZMC call (" + $zmcPoints.Count + " points): " + $zmcDown + " left a nozzle down, " + $zmcHeld + " a part held; after a head datagram: " + $headDown + " down, " + $headHeld + " held; after a gantry datagram: " + $gantryDown + " down"
"note: whether a software stop raises a nozzle that is down is the unproven effect of 106r, and nothing here says what the E-stop does to a nozzle that is down or to a part held on a vacuum that is left open. Residual, unchanged."

Remove-Item -LiteralPath $simDir -Recurse -Force -ErrorAction SilentlyContinue
"checks: $total"
"failures: $fails"
if ($fails -gt 0) { exit 1 }
