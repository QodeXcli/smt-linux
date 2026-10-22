# Offline test of the STOP RECOVERY of a PRODUCTION run at the points a stop after an op does not reach (production-cycle plan step 21, 2026-10-22),
# on the machine simulator. The companion of scripts/test_cycle_place_sweeps.ps1 (a stop after every op, then three recoveries): the same run, the
# same truth after the recovery (scripts/lib/place_sweep.ps1), but the stop is raised where an op boundary is not:
#
#   (1)  a dry run: the ops, the ticks, the ZMC calls, the head datagrams and the gantry datagrams of the run, and where it ends;
#   (3)  the operator's STOP route (/api/stop: Invoke-SoftwareStop and the sync) between ticks of the run, then recovery A (head_reset_keeps_held
#        = true: the reset leaves the held parts on their nozzles and the recovery carries them to the reject station);
#   (4)  the second stop door (Port+1) raised INSIDE a primitive: after head datagrams (each vacuum frame, each Z frame and each R frame - among
#        them the vacuum-off frame of a place, between which and the ledger's 'placed' a stop can fall), after gantry datagrams (the feeder
#        strokes), and after a spread of ZMC calls, then recovery A;
#   (5)  a SERVER RESTART between the stop and the reset (the checkpoint is all there is), then recovery A;
#   (6)  a STOP of the RECOVERED run (a second stop, at points of the resumed run's own ops - its prelude's carry first), a second reset and a second
#        recovery, with recovery A and with recovery C (head_reset_keeps_held = false, nobody touched the nozzles, the reset lets the parts go);
#   (7)  the place leg and the checkpoint (step 21 review): a stop while the carriage is on its way to the place point (a part let go before it can
#        be there is lost, one let go when it may be there is placed and UNVERIFIED), a stop with the carriage there and the nozzle still up (the
#        part falls on or beside the pad, and is never picked for again), a stop in the wait for R, a restart that forgets the leg's timing, and a
#        run-state.json that cannot be written before the move to the place point, before the nozzle goes down there or before the vacuum-off
#        frame (the run faults with the command NOT sent);
#   (8)  how many of those stops left a nozzle physically down and how many left a part on a nozzle is PRINTED, not asserted: it is the residual.
#
# After every stop the whole list of Get-SimStopProblems for a pick-mode run must hold, and after the recovery the truth of the model's board: the
# run completes 2 of 2, every target has exactly ONE part on its pad, nothing is placed twice, nothing is lost, R is back at zero, and the journal,
# the checkpoint and the production record agree with the run.
#
# WARNING This is the AUTHOR'S MODEL of the machine, built from the same reading of the documents as the server. A green run says the executor,
# the stop core and the recovery do what they are written to do against that model; it measures nothing about the real machine: a part is a
# record in the model, nothing on the machine senses a vacuum, a part or its angle, and 'placed' means the vacuum was told to close at the place
# depth. The standing residuals are unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM)
# and no guard interlock; no controller or drive enforces a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is
# undetected on the machine; the vendor boards acknowledge nothing, so a Z height, an R angle, a vacuum and a held part are beliefs; and the
# effect of 106r on a Z lift is unproven. Not verified here: Windows PowerShell 5.1, and anything on the machine. The first real run happens only
# with hamed present and a hand on the E-stop.
#
#   pwsh -NoProfile -File scripts/test_cycle_place_stops.ps1
#   -Stride n   samples every n-th tick of section (3), every n-th head and gantry datagram and ZMC call of section (4) (the first and the last
#               datagram are always taken), and every stop point that follows an op that holds a part or lets one go in section (5) (every
#               (2n)-th of the others); -Stride 1 takes every one. The default (3) keeps the file inside the runner's 300 s on pwsh 7 (Windows
#               PowerShell 5.1 is slower).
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
# Board addresses that are not on this network (TEST-NET-1) and the ZMC's loopback: nothing is ever contacted, the simulator replaces every sender.
$HeadIp = "192.0.2.2"; $GantryIp = "192.0.2.1"; $ZmcIp = "127.0.0.1"; $controllerConnected = $true
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
$simDir = Join-Path ([System.IO.Path]::GetTempPath()) ("cycleplacestops-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $simDir | Out-Null
. (Join-Path $PSScriptRoot 'sim/machine_sim.ps1')
. (Join-Path $PSScriptRoot 'lib/place_sweep.ps1')

# =====================================================================================================================
# (1) The dry run
# =====================================================================================================================
Initialize-PlaceSweep
$N = $script:N; $heldKs = $script:heldKs; $critical = $script:critical; $lateFrom = $script:lateFrom

# =====================================================================================================================
# (3) The operator's STOP route between ticks, then recovery A
# =====================================================================================================================
$stepT = [Math]::Max(1, [int][Math]::Floor($script:dryTicks / 16.0)) * $Stride
for ($t = $stepT; $t -lt $script:dryTicks; $t += $stepT) {
    $script:sweepT = $t
    $arm = { Invoke-SimTicks $script:sweepT; Invoke-SimOperatorStop | Out-Null }
    $res = Invoke-Recovery 'A' $arm @{}
    Test-Scenario ("(3) STOP by the operator's route after " + $t + " ticks (" + ($t * 50) + " ms), the reset leaves the held parts, the run is resumed: " + (Get-RecoveredText $res)) $res
}

# =====================================================================================================================
# (4) The second door raised INSIDE a primitive, then recovery A
# =====================================================================================================================
$headDone = 0
for ($j = 1; $j -le $script:dryHeadInRun; $j++) {
    if (($j % $Stride) -ne 0 -and $j -gt 2 -and $j -lt $script:dryHeadInRun - 1) { continue }
    $script:sweepJ = $j
    $script:headSeen = 0
    $script:sweepFired = $false
    $script:sweepCmd = ""
    $arm = {
        $script:simHeadDoneHook = { param($c) $script:headSeen = [int]$script:headSeen + 1; if (-not $script:sweepFired -and [int]$script:headSeen -ge [int]$script:sweepJ) { $script:sweepFired = $true; $script:sweepCmd = $c; Invoke-SimDoorStop 'after a head datagram' | Out-Null } }
    }
    $res = Invoke-Recovery 'A' $arm @{}
    if (-not $script:sweepFired) { [void]$res.problems.Add("the door never fired") } else { $headDone++ }
    Test-Scenario ("(4) STOP by the second door after head datagram " + $j + " of the run's " + $script:dryHeadInRun + " (" + $script:sweepCmd + "), the run is resumed: " + (Get-RecoveredText $res)) $res
}
# After the g-th gantry datagram the model took in (the stroke's frames and the lamp): the door is raised at the first model step at which the board
# has received g frames, which is between two passes of the feeder worker, as a stop landing on the real worker can be.
$gantryDone = 0
for ($g = 1; $g -le $script:dryGantryInRun; $g++) {
    if (($g % $Stride) -ne 0 -and $g -gt 1 -and $g -lt $script:dryGantryInRun) { continue }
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
                Invoke-SimDoorStop 'after a gantry datagram' | Out-Null
            }
        }
    }
    $res = Invoke-Recovery 'A' $arm @{}
    if (-not $script:sweepFired) { [void]$res.problems.Add("the door never fired") } else { $gantryDone++ }
    Test-Scenario ("(4) STOP by the second door after gantry datagram " + $g + " of the run's " + $script:dryGantryInRun + " (" + $script:sweepCmd + "), the run is resumed: " + (Get-RecoveredText $res)) $res
}
$stepZ = [Math]::Max(1, [int][Math]::Floor($script:dryZmcInRun / 10.0)) * $Stride
$zmcDone = 0; $zmcPoints = 0
for ($m = 1; $m -le $script:dryZmcInRun; $m += $stepZ) {
    $zmcPoints++
    $script:sweepM = $m
    $script:zmcSeen = 0
    $script:sweepFired = $false
    $script:sweepCmd = ""
    $arm = {
        [MachineSim]::OnZmcDone = [System.Action[string]]{
            param($c)
            $script:zmcSeen = [int]$script:zmcSeen + 1
            if (-not $script:sweepFired -and [int]$script:zmcSeen -ge [int]$script:sweepM) { $script:sweepFired = $true; $script:sweepCmd = $c; Invoke-SimDoorStop 'inside a ZMC call' | Out-Null }
        }
    }
    $res = Invoke-Recovery 'A' $arm @{}
    if (-not $script:sweepFired) { [void]$res.problems.Add("the door never fired") } else { $zmcDone++ }
    Test-Scenario ("(4) STOP by the second door after ZMC call " + $m + " of the run's " + $script:dryZmcInRun + " (" + $script:sweepCmd + "), the run is resumed: " + (Get-RecoveredText $res)) $res
}
Check ($headDone -ge 6 -and $gantryDone -ge 3 -and $zmcDone -eq $zmcPoints -and $zmcPoints -ge 4) "(4) the door fired at every sampled point: $headDone head datagrams, $gantryDone gantry datagrams, $zmcDone of $zmcPoints ZMC calls"

# =====================================================================================================================
# (5) A server restart between the stop and the reset
# =====================================================================================================================
$restartDone = 0
foreach ($k in @($heldKs)) {
    if ($k -ge $N) { continue }
    if (-not ($Stride -eq 1 -or $critical.ContainsKey($k) -or ($k % ($Stride * 2) -eq 0))) { continue }
    $script:sweepK = $k
    $script:sweepFired = $false
    $arm = { $script:runOpHook = { param($r, $op) if (-not $script:sweepFired -and [int]$r.op_seq -eq $script:sweepK) { $script:sweepFired = $true; Invoke-SimDoorStop 'sweep' | Out-Null } } }
    $res = Invoke-Recovery 'A' $arm @{ restart = $true } $true $k
    $restartDone++
    Test-Scenario ("(5) STOP " + (Get-OpText $k) + ", the SERVER RESTARTS (the checkpoint is all there is), the reset leaves the held parts, the run is resumed: " + (Get-RecoveredText $res)) $res
}
Check ($restartDone -ge 9) "(5) $restartDone stop points were taken across a restart"

# =====================================================================================================================
# (6) A second stop, in the recovered run
# =====================================================================================================================
# The first stop is after one of the ops that holds a part or lets it go; the second after the m-th op of the RECOVERED run (its prelude's ops come
# first), then a second reset and a second recovery. The truth after the second recovery is the same.
$firstKs = @()
foreach ($k in $heldKs) { if ($k -lt $N -and $critical.ContainsKey($k)) { $firstKs += $k } }
$secondMs = @(1, 4, 9, 15, 22, 3)
$pairIx = 0
$twice = 0
foreach ($k in $firstKs) {
    $m = $secondMs[$pairIx % $secondMs.Count]
    $pairIx++
    if ($Stride -gt 1 -and ($pairIx % 2) -eq 0 -and $pairIx -gt 3) { continue }
    $script:sweepK = $k
    $script:sweepM2 = $m
    $script:sweepFired = $false
    $arm = { $script:runOpHook = { param($r, $op) if (-not $script:sweepFired -and [int]$r.op_seq -eq $script:sweepK) { $script:sweepFired = $true; Invoke-SimDoorStop 'sweep' | Out-Null } } }
    $then2 = {
        $script:sweepFired2 = $false
        $script:runOpHook = { param($r, $op) if (-not $script:sweepFired2 -and [int]$r.op_seq -ge [int]$script:sweepM2) { $script:sweepFired2 = $true; Invoke-SimDoorStop 'second sweep' | Out-Null } }
    }
    foreach ($v in @('A', 'C')) {
        if ($v -ceq 'C' -and $Stride -gt 1 -and ($pairIx % 2) -eq 0) { continue }
        $script:sweepFired = $false
        $res = Invoke-Recovery $v $arm @{ then2 = $then2 } $false $k
        $twice++
        Test-Scenario ("(6" + $v + ") STOP " + (Get-OpText $k) + ", reset, resume, and a second STOP of the recovered run after its op " + $m + ", a second reset and a second resume: " + (Get-RecoveredText $res)) $res
    }
}
Check ($twice -ge 8) "(6) $twice two-stop scenarios were run"

# =====================================================================================================================
# (7) The place leg, a part let go over the pad, and a checkpoint that cannot be written (step 21 review)
# =====================================================================================================================
# The sweeps stop a run after every op; these stop it where the review found the gap: the carriage on its way to the place point, the carriage
# there with the nozzle still up, the wait at the place point for R, and the three writes of run-state.json that go BEFORE a command that cannot
# be taken back (the move to the place point, the nozzle's way down there, the vacuum-off frame). The truth is judged on the model's board by the
# same list as every other scenario here: the run completes 2 of 2 and NO pad ever holds two parts.
$pa7 = $script:planArgs
$plan7 = New-SimPlan @pa7
function Get-PadParts([int]$idx) {
    $cmp = Get-SimBoardAgainstPlan $plan7 1.0
    $row = @($cmp.per | Where-Object { [int]$_.idx -eq $idx })[0]
    if ($null -eq $row) { return @() }
    return @($row.parts)
}
# A STOP by the second door $ticks ticks after the op number $afterOp of the run (its op_seq) has completed; with 0 ticks the door is raised INSIDE
# the step, straight after that op, before the ops that follow it in the same step can run.
function New-LegArm([int]$afterOp, [int]$ticks) {
    $script:legOp = $afterOp
    $script:legTicks = $ticks
    return {
        $script:legSeen = $false
        $script:runOpHook = { param($r, $op) if (-not $script:legSeen -and [int]$r.op_seq -eq $script:legOp) { $script:legSeen = $true; if ([int]$script:legTicks -eq 0) { Invoke-SimDoorStop 'leg' | Out-Null } } }
        $null = Invoke-SimUntil { $script:legSeen } 800
        $script:runOpHook = $null
        if ([int]$script:legTicks -gt 0) {
            Invoke-SimTicks $script:legTicks
            Invoke-SimDoorStop 'leg' | Out-Null
        }
    }
}
# The next $count writes of run-state.json FAIL, from the moment op number $afterOp has completed. The mark is the timeline's length then.
function New-CpArm([int]$afterOp, [int]$count) {
    $script:cpOp = $afterOp
    $script:cpCount = $count
    return {
        Install-CheckpointFail
        $script:cpHooked = $false
        $script:cpMarkAt = -1
        $script:runOpHook = { param($r, $op) if (-not $script:cpHooked -and [int]$r.op_seq -eq $script:cpOp) { $script:cpHooked = $true; $script:cpMarkAt = Get-Mark; $script:cpFailArmed = [int]$script:cpCount } }
    }
}
function Get-RecoveredTextV($res, [string]$v) {
    if ($v -ceq 'A') { return (Get-RecoveredText $res) }
    return "2 of 2, no pad holds two parts, every part the model picked is somewhere the run's counts can name"
}
function Get-FrameCount([string]$regex, [int]$from, [int]$to) { return [int][MachineSim]::Count('head', $regex, $from, $to) }
$zl2 = ([string]$script:nozzleLetters[2]).ToUpper()

# --- (7a) the carriage is on its way: a part let go before it can be at the pad is LOST (the placement is picked again), one let go when it may be
# there is counted placed and unverified. The slowest motion level makes the move to the place point last about 550 ms.
$resLost = Invoke-Recovery 'C' (New-LegArm 12 2) @{ slow = $true } $false 12
Test-Scenario ("(7a) SLOW legs: STOP 2 ticks after the move to the place point was sent, the reset lets the part go on the way, the run is resumed: " + (Get-RecoveredTextV $resLost 'C')) $resLost
$cLost = Get-RunCounts $script:run
$rjLost = @(Get-Journal 'cycle.reject' | Where-Object { [string]$_.data.outcome -ceq 'lost' -and [string]$_.data.how -ceq 'reset' })
Check ((@($resLost.atStop) -join ',') -ceq '1:to_place' -and (@($resLost.fileAtStop) -join ',') -ceq '1:held:to_place' -and (@($resLost.legAtStop) -join ',') -cmatch '^1:5\d\d:True$') "(7a) at the stop the run AND its checkpoint say nozzle 1 is on its way ('to_place'), with the move issued and predicted at about 550 ms"
Check ([int]$cLost.lost -eq 1 -and [int]$cLost.uncertain -eq 0 -and [int]$script:run.attempts[0] -eq 2 -and $rjLost.Count -eq 1 -and (Get-SimParts).on_board -eq 2) "(7a) the part was let go BEFORE the carriage could be at the pad: counted lost (not unverified), placement 0 picked again (2 attempts), one cycle.reject (lost, reset), and both pads end with exactly one part"

$resMid = Invoke-Recovery 'C' (New-LegArm 12 9) @{ slow = $true } $false 12
Test-Scenario ("(7b) SLOW legs: STOP 9 ticks after the move was sent (the carriage may be at the pad), the reset lets the part go, the run is resumed: " + (Get-RecoveredTextV $resMid 'C')) $resMid
$cMid = Get-RunCounts $script:run
Check ((@($resMid.atStop) -join ',') -ceq '1:to_place' -and [int]$cMid.uncertain -eq 1 -and [int]$cMid.lost -eq 0 -and [int]$script:run.attempts[0] -eq 1) "(7b) 450 ms into a 550 ms move the run cannot say the part is not over the pad: placement 0 is counted placed and UNVERIFIED (uncertain 1, lost 0) and NOT picked again (1 attempt) - a gap the operator can see, never a second part on a pad"

# --- (7c) fast legs (about 190 ms): the stop falls inside the margin of the arrival, so the part is counted unverified, not lost
$resFast = Invoke-Recovery 'C' (New-LegArm 12 0) @{} $false 12
Test-Scenario ("(7c) STOP straight after the move to the place point was sent, the reset lets the part go, the run is resumed: " + (Get-RecoveredTextV $resFast 'C')) $resFast
$cFast = Get-RunCounts $script:run
Check ((@($resFast.atStop) -join ',') -ceq '1:to_place' -and [int]$cFast.uncertain -eq 1 -and [int]$cFast.lost -eq 0 -and [int]$script:run.attempts[0] -eq 1) "(7c) a stop inside the leg margin (150 ms) of the predicted arrival is read in the direction that never puts a second part on a pad: unverified, 1 attempt"

# --- (7d) the carriage was SEEN to arrive and the nozzle is still up: the part is let go in the air above the pad and falls on or beside it
$resArr = Invoke-Recovery 'C' (New-LegArm 13 0) @{} $false 13
Test-Scenario ("(7d) STOP straight after the carriage arrived at the place point (the nozzle still up), the reset lets the part go, the run is resumed: " + (Get-RecoveredTextV $resArr 'C')) $resArr
$cArr = Get-RunCounts $script:run
$padArr = @(Get-PadParts 0)
Check ((@($resArr.atStop) -join ',') -ceq '1:place' -and (@($resArr.fileAtStop) -join ',') -ceq '1:held:place') "(7d) at the stop the run AND its checkpoint already say nozzle 1 is at the place point ('place') - written ahead of the Z frame the stop then held back (Move-NozzleZ refused it, and the marker is NOT taken back: the carriage is over the pad). The marker on ARRIVAL alone, before any Z op, is pinned by (7e) below and by (12) in scripts/test_cycle_place.ps1"
Check ([int]$cArr.uncertain -eq 1 -and [int]$cArr.lost -eq 0 -and [int]$script:run.attempts[0] -eq 1 -and $padArr.Count -eq 1 -and [bool]$padArr[0].dropped -and @(Get-SimViolations | Where-Object { $_ -match '^part_dropped_high' }).Count -eq 1 -and (Get-SimParts).on_board -eq 2) "(7d) the review's case, on the model: pad R1-1 holds exactly ONE part, and it is the one that fell from the air (dropped, the monitor part_dropped_high names it); the run counts placement 0 placed and UNVERIFIED (never lost, never picked again: 1 attempt) and finishes 2 of 2 - before the fix it was lost, picked again, and two parts lay on the pad"
$resArrA = Invoke-Recovery 'A' (New-LegArm 13 0) @{} $false 13
Test-Scenario ("(7d) the same stop, the reset LEAVES the held part (recovery A): " + (Get-RecoveredText $resArrA)) $resArrA
$cArrA = Get-RunCounts $script:run
Check ([int]$cArrA.rejected -eq 1 -and [int]$cArrA.uncertain -eq 0 -and [int]$script:run.attempts[0] -eq 2 -and (Get-SimParts).in_bin -eq 1) "(7d) ... the part still on the nozzle is carried to the bin (rejected 1, in the bin 1) and placement 0 is picked again (2 attempts): nothing was let go, so nothing is unverified"

# --- (7e) the wait at the place point for R: the carriage is there, R is still turning, the nozzle has not been sent down
foreach ($v in @('C', 'A')) {
    $armR = {
        $script:rwaitOp = ''
        $null = Invoke-SimUntil { $script:run.held.ContainsKey(2) -and [string]$script:run.held[2].at -ceq 'place' } 1500
        if ([int]$script:run.op_i -lt $script:run.ops.Count) { $script:rwaitOp = [string]$script:run.ops[[int]$script:run.op_i].k }
        $script:rwaitMark = Get-Mark
        Invoke-SimDoorStop 'rwait' | Out-Null
    }
    $resR = Invoke-Recovery $v $armR @{ rslow = $true } $false
    Test-Scenario ("(7e" + $v + ") STOP in the wait at the place point for R (nozzle 2, turned 90 degrees, R slow), the reset " + $(if ($v -ceq 'A') { "leaves" } else { "lets go of" }) + " the held parts, the run is resumed: " + (Get-RecoveredTextV $resR $v)) $resR
    $cR = Get-RunCounts $script:run
    $downsR = Get-FrameCount ('^00-\d+' + $zl2 + '$') $script:rwaitMark $resR.stopMark
    Check ($script:rwaitOp -ceq 'wait_gantry' -and $downsR -eq 0 -and (@($resR.atStop) -contains '2:place')) ("(7e" + $v + ") the stop fell inside the wait_gantry op, the carriage had arrived (nozzle 2 is 'place' in the run), and no Z-down frame had been sent to nozzle 2")
    if ($v -ceq 'C') { Check ([int]$cR.uncertain -eq 1 -and [int]$cR.lost -eq 0 -and [int]$script:run.attempts[1] -eq 1 -and @(Get-PadParts 1).Count -eq 1) "(7eC) placement 1 is counted placed and UNVERIFIED, picked once, and its pad holds exactly one part" }
    else { Check ([int]$cR.uncertain -eq 0 -and [int]$cR.rejected -eq 1 -and [int]$script:run.attempts[1] -eq 2) "(7eA) the held part was carried to the bin and placement 1 picked again (2 attempts)" }
}

# --- (7f) a server restart forgets the leg's timing: the part of a move that was sent is read as possibly over the pad (the conservative direction)
$resRs = Invoke-Recovery 'C' (New-LegArm 12 2) @{ slow = $true; restart = $true } $false 12
Test-Scenario ("(7f) SLOW legs: STOP 2 ticks after the move was sent, the SERVER RESTARTS, the reset lets the part go, the run is resumed: " + (Get-RecoveredTextV $resRs 'C')) $resRs
$cRs = Get-RunCounts $script:run
Check ([int]$cRs.uncertain -eq 1 -and [int]$cRs.lost -eq 0 -and [int]$script:run.attempts[0] -eq 1) "(7f) after a restart the run has no timing to judge the leg by (memory only): the carriage may have finished the move without the server, so the part is counted placed and UNVERIFIED and not picked again - the answer that never puts a second part on a pad"

# --- (7g) run-state.json cannot be written before the move to the place point: the run faults with NOTHING sent
$mv0 = 0
foreach ($v in @('A', 'C')) {
    $resCp1 = Invoke-Recovery $v (New-CpArm 11 1) @{} $false
    Test-Scenario ("(7g" + $v + ") the checkpoint cannot be written before the move to the place point, the run faults, the reset " + $(if ($v -ceq 'A') { "leaves" } else { "lets go of" }) + " the held parts, the run is resumed: " + (Get-RecoveredTextV $resCp1 $v)) $resCp1
    $moves = [int][MachineSim]::Count('zmc', '^MOVE\(', $script:cpMarkAt, $resCp1.stopMark)
    $zdn = Get-FrameCount '^00-\d+[A-N]$' $script:cpMarkAt $resCp1.stopMark
    $movesAll = [int][MachineSim]::Count('zmc', '^MOVE\(', $script:cpMarkAt, -1)
    $zdnAll = Get-FrameCount '^00-\d+[A-N]$' $script:cpMarkAt -1
    Check ($movesAll -gt 0 -and $zdnAll -gt 0) ("(7g" + $v + ") control: the recovery that followed DID send MOVEs and Z-down frames ($movesAll/$zdnAll), so the zero before the stop is not a pattern that sees nothing")
    Check ($script:cpFailed -eq 1 -and $resCp1.faultCode -ceq 'checkpoint_not_written' -and $moves -eq 0 -and $zdn -eq 0 -and (@($resCp1.atStop) -join ',') -ceq '1:carry' -and (@($resCp1.fileAtStop) -join ',') -ceq '1:held:carry' -and @($resCp1.legAtStop).Count -eq 0) ("(7g" + $v + ") one write failed, the run's fault is checkpoint_not_written, no MOVE and no Z frame was sent after it ($moves/$zdn), and the part is still recorded where it is - carried, in the run and on disk, with no leg left behind")
}

# --- (7h) ... or before the nozzle is sent down at the place point (the marker's best-effort write on arrival fails too, so this is the write-ahead)
foreach ($v in @('A', 'C')) {
    $resCp2 = Invoke-Recovery $v (New-CpArm 12 2) @{} $false
    Test-Scenario ("(7h" + $v + ") the checkpoint cannot be written on the carriage's arrival nor before the nozzle goes down there, the run faults, the reset " + $(if ($v -ceq 'A') { "leaves" } else { "lets go of" }) + " the held parts, the run is resumed: " + (Get-RecoveredTextV $resCp2 $v)) $resCp2
    $zdn2 = Get-FrameCount '^00-\d+[A-N]$' $script:cpMarkAt $resCp2.stopMark
    Check ($script:cpFailed -eq 2 -and $resCp2.faultCode -ceq 'checkpoint_not_written' -and $zdn2 -eq 0 -and (@($resCp2.atStop) -join ',') -ceq '1:to_place' -and (@($resCp2.fileAtStop) -join ',') -ceq '1:held:to_place') ("(7h" + $v + ") both writes failed, the run's fault is checkpoint_not_written, no Z-down frame was sent ($zdn2), and the part is still recorded on its way ('to_place') in the run and on disk")
    $cCp2 = Get-RunCounts $script:run
    if ($v -ceq 'C') { Check ([int]$cCp2.uncertain -eq 1 -and [int]$script:run.attempts[0] -eq 1) "(7hC) the carriage had arrived, the reset let the part go above the pad: counted placed and UNVERIFIED, picked once" }
    else { Check ([int]$cCp2.rejected -eq 1 -and [int]$script:run.attempts[0] -eq 2) "(7hA) the part was carried to the bin and placement 0 picked again" }
}

# --- (7i) ... or before the vacuum-off frame: the frame is NOT sent and the placement stays 'held' (not 'releasing')
foreach ($v in @('A', 'C')) {
    $resCp3 = Invoke-Recovery $v (New-CpArm 15 1) @{} $false
    Test-Scenario ("(7i" + $v + ") the checkpoint cannot be written before the part is let go, the run faults, the reset " + $(if ($v -ceq 'A') { "leaves" } else { "lets go of" }) + " the held parts, the run is resumed: " + (Get-RecoveredTextV $resCp3 $v)) $resCp3
    $qOff = Get-FrameCount '^00([1-9]|1[0-2])q$' $script:cpMarkAt $resCp3.stopMark
    Check ($script:cpFailed -eq 1 -and $resCp3.faultCode -ceq 'checkpoint_not_written' -and $qOff -eq 0 -and (@($resCp3.plAtStop) -join ',') -ceq '0:held' -and $resCp3.fileReleasing -ceq '' -and (@($resCp3.atStop) -join ',') -ceq '1:place') ("(7i" + $v + ") one write failed, the fault is checkpoint_not_written, NO vacuum-off frame was sent ($qOff), the ledger in the run says placement 0 is still 'held' (the 'releasing' was put back) and the file on disk never said 'releasing'")
    $cCp3 = Get-RunCounts $script:run
    if ($v -ceq 'C') { Check ([int]$cCp3.uncertain -eq 1 -and [int]$script:run.attempts[0] -eq 1 -and @(Get-PadParts 0).Count -eq 1) "(7iC) the part was down at the place depth when the reset let it go: counted placed and UNVERIFIED, picked once, one part on the pad" }
    else { Check ([int]$cCp3.rejected -eq 1 -and [int]$script:run.attempts[0] -eq 2) "(7iA) the part, still held with its nozzle down, was carried to the bin and placement 0 picked again" }
}

# =====================================================================================================================
# (8) What the stops left behind (printed, not asserted: the residual)
# =====================================================================================================================
Check ($script:sumStops -ge 50) ("(8) the sweep ran " + $script:sumStops + " stop-and-recover scenarios (" + $script:sumRecovered + " recovered, " + $script:sumLate + " stops that came after the run had finished)")
"note: of the " + $script:sumStops + " stops, " + $script:sumDown + " left a nozzle physically below the surface-clear height and " + $script:sumHeld + " left a part on a nozzle 3 s later (a stop does not raise a nozzle and does not close a vacuum)"
"note: whether a software stop raises a nozzle that is down is the unproven effect of 106r, and nothing here says what the E-stop does to a nozzle that is down or to a part held on a vacuum that is left open. Residual, unchanged."

Remove-Item -LiteralPath $simDir -Recurse -Force -ErrorAction SilentlyContinue
"checks: $total"
"failures: $fails"
if ($fails -gt 0) { exit 1 }
