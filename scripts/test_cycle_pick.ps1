# Offline test of the pick modes of the cycle executor (production-cycle plan step 20, 2026-10-22), on the machine simulator.
#
# Step 20 teaches the executor to PICK: in pick_to_reject mode the head goes to a feeder, the feeder is stroked (01<n>k, 01<n>q, 01<n>k: a
# pneumatic feeder's three frames, the first sent when the gantry leaves for the feeder, the other two by the feeder worker while it travels),
# the nozzle's vacuum is opened (00<n>k) before its Z goes down with no settle, the nozzle is lowered to the feeder's pick depth plus its tip
# delta plus the pick bite, raised, carried to the reject station, lowered to the drop depth, the vacuum closed (00<n>q), a blow pair only when
# cycle.json says blow.enabled, raised, and the placement is counted with the outcome 'test_reject'. R is not turned; no place point is
# visited; the pump is never switched; the lower camera lamp is switched off when the run completes. This file runs that against
# scripts/sim/machine_sim.ps1 (the three controllers and the world, with PARTS: a feeder presents one after a stroke, a nozzle with its vacuum
# open and its tip at the part's depth takes it, a part let go over the bin is in the bin, anywhere else it is lost), which watches the
# PHYSICAL state and never what the server believes. The real server functions, the real tick, the real stop core and the real second stop
# door run on the model's clock; the feeder worker's loop body runs as Invoke-SimFeederPass on the same clock (a copy of the worker's own
# body: scripts/test_feeder_stop.ps1 and scripts/test_event_log.ps1 run the real worker).
#
#   (1)  the op list of a placement, exactly, with a before-pick and an after-pick feeder, with a pick dwell and with a blow;
#   (2)  a full pick_to_reject run of 4 parts: every picked part ends in the bin (the model's truth), no feeder is left in q, the stroke frames
#        fall while the gantry travels and never while a nozzle is believed or physically inside that feeder, no descent comes before the
#        stroke's last frame plus the tape settle time (asserted at the frame the head board is sent, not only by the monitor), the vacuum
#        opens before the Z goes down with no settle in between, the depth is the feeder's depth plus the tip delta plus the bite (measured on
#        the model's lift), the drop is at the taught depth with the vacuum closed there, R is never turned, the pump is never switched, none
#        of the forbidden frames is sent, the lower lamp is switched off once at the end, and the journal and the checkpoint agree;
#   (3)  a longer interval and tape settle, and a pick dwell: the same, and the descent waits for both;
#   (4)  a feeder that advances after its pick: no stroke before the first pick; and a tape with no part on it, which the run cannot see;
#   (5)  the blow: a run with blow.enabled (injected through the plan facts, because the server refuses a cycle.json that says so) opens and
#        closes the pair in the vendor's order, the Z up waits for it, and the blow time is the host-side gap;
#   (6)  the overlap rule at run time: a stroke is refused while any nozzle is believed down (feeder_nozzle_down), nothing sent; a Z down
#        waits for a queued stroke; a feeder worker that does not send faults the run (feeder_not_at_rest) with the nozzle up; the monitors fire
#        on a stroke under a nozzle and on a descent before the tape has settled (a monitor that cannot fire proves nothing);
#   (7)  the starts that are refused: an untaught reject station (reject_not_taught), a feeder with no depth or no known kind, a nozzle
#        believed down, a stroke still queued, a gantry board that announced itself again; and what air mode does not refuse;
#   (8)  air mode is unchanged: no vacuum frame, no feeder frame, no lamp frame, and each of the nine pick op kinds meeting an air run faults it
#        with nothing sent (the guard's list is checked against the ops a pick run builds, so a tenth kind cannot slip past it);
#   (9)  a pause with a part held, a resume, and a resume refused because the vacuum was closed behind the run's back (vacuum_changed);
#  (10)  a STOP in the middle of a stroke (after its first frame, after its q, after its last k) and in the middle of a blow leaves every
#        feeder at rest and every blow valve closed; a stop leaves the vacuum as it is, so a held part is not dropped, and the status, the
#        checkpoint, the run.end event and its text name the nozzle;
#  (11)  (review of step 20) the held ledger: a nozzle is 'picking' from its vacuum frame and 'held' from the hold op, in the run and in the
#        checkpoint file at every one of those points; a server restart loads the held nozzles back and believes their vacuum open; a pick
#        start is refused over a part the previous run left held, over a vacuum believed open on a plan nozzle, and after a restart, and the
#        two ways out (a vacuum-off by hand, a head reset) let it start with the previous_run_held warning; an air start is not refused;
#  (12)  a head reset (Invoke-HeadInit) while a run is paused with a part held moves the valve belief, so the resume is refused (vacuum_changed);
#  (13)  the pause paths: pause_each pauses after every placement but the last and only after its record (never with a part held);
#        Test-RunSettled reads the feeder queue, and a pause waiting for a stroke the worker never sends is bounded (feeder_not_at_rest);
#  (14)  the lower lamp: a refused OFF is lamp_off 'refused' and the run still completes; an OFF under a pending STOP is not sent (skipped_stop);
#  (15)  a vacuum or blow frame that does not leave this PC faults the run (frame_not_sent) and leaves the nozzle, the valve and the held list
#        as the frame that did leave left them.
# The STOP at every op of a pick run, by every door the server has, is in scripts/test_cycle_pick_sweeps.ps1.
#
# WARNING This is the AUTHOR'S MODEL of the machine, built from the same reading of the documents as the server. A green run says the
# executor does what it is written to do against that model; it measures nothing about the real machine: a part is a flag in the model, and
# on the machine nothing senses a vacuum or a part. The standing residuals are unchanged: the E-stop is single-channel and needs a person; there
# is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft limits live only in
# the server); racking (Y1 against Y2) is undetected on the machine; the vendor boards acknowledge nothing, so a Z height, an R angle, a vacuum
# and a held part are beliefs; and the effect of 106r on a Z lift is unproven. Not verified here: Windows PowerShell 5.1, and anything on the
# machine; the blow was never run, because the blow valve's polarity is unproven and the server will not enable it. The first real run
# happens only with hamed present and a hand on the E-stop.
#
#   pwsh -NoProfile -File scripts/test_cycle_pick.ps1
param([string]$Root = (Join-Path $PSScriptRoot ".."))
$ErrorActionPreference = 'Stop'
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
[System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')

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
function Format-Ms([double]$v) { return $v.ToString('0.#', [System.Globalization.CultureInfo]::InvariantCulture) }

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource -Root $Root
# Board addresses that are not on this network (TEST-NET-1) and the ZMC's loopback: nothing is ever contacted, the simulator replaces every sender.
$HeadIp = "192.0.2.2"; $GantryIp = "192.0.2.1"; $ZmcIp = "127.0.0.1"; $controllerConnected = $true
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
$simDir = Join-Path ([System.IO.Path]::GetTempPath()) ("cyclepick-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $simDir | Out-Null
. (Join-Path $PSScriptRoot 'sim/machine_sim.ps1')

# The plan facts, with a switch that turns the blow on: a cycle.json that says blow.enabled is refused on read (its polarity is unproven), so
# the only way to run the blow's ops is through the facts, here and nowhere else.
$script:origGetRunPlanFacts = ${function:Get-RunPlanFacts}
$script:blowFactsOn = $false
function Get-RunPlanFacts {
    $f = & $script:origGetRunPlanFacts
    if ($script:blowFactsOn) { $f.cycle.data.blow.enabled = $true; $f.cycle.data.blow.ms = 120 }
    return $f
}

# The timeline's events of a link whose text matches a regex (case-sensitive), in order, from an index: @{ i; at; text }. Datagrams that did
# not leave this PC are not events here.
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
function Get-Mark { return [int][MachineSim]::Timeline.Count }
function Get-SinceMark([int]$mark) { return ([MachineSim]::Timeline.Count - $mark) }

# A pick world: the machine as the operator brings it up, parts and a running pump in the model. $o is Reset-SimWorld's options.
function New-PickWorld([hashtable]$o = @{}) {
    $o['pick'] = $true
    Reset-SimWorld $o
}
# The cycle edits every world of this file starts from: a pick bite of 0.2 mm (the default is 0, which would hide the bite).
$script:biteMm = 0.2
$script:baseCycleEdit = { param($c) $c.pick_bite_mm = [ordered]@{ mm = 0.2; source = 'operator' } }
function New-BiteWorld([hashtable]$o = @{}) {
    $edit = $null
    if ($o.ContainsKey('cycleEdit')) { $edit = $o['cycleEdit'] }
    $o['cycleEdit'] = { param($c) & $script:baseCycleEdit $c; if ($null -ne $script:extraCycleEdit) { & $script:extraCycleEdit $c } }
    $script:extraCycleEdit = $edit
    New-PickWorld $o
}
$script:extraCycleEdit = $null

function New-PickPlan([int]$parts = 4, [int]$batch = 4, [bool]$pauseEach = $false) { return (New-SimPlan 1 $parts $batch $pauseEach 'pick_to_reject' 'off') }

# The statuses and the stop's pieces the pick tests read, as compact strings.
function Get-HeldNozzles { return @(Get-RunHeldList $script:run | ForEach-Object { [int]$_.nozzle }) }
function Get-WarningCodes { return @(@($script:run.warnings) | ForEach-Object { [string]$_.code }) }

# The ops of the placement at plan index $idx of the run now in $script:run, as kinds.
function Get-OpKinds($ops) { return @(@($ops) | ForEach-Object { [string]$_.k }) }

# The frames of one nozzle on the head link, as a sequence of words: vac:k / vac:q for its vacuum valve, z:<signed steps> for its lift, and
# blow:k / blow:q for its blow valve.
function Get-NozzleFrameWords([int]$n, [int]$from = 0) {
    $letter = ([string]$script:nozzleLetters[$n]).ToUpper()
    $out = @()
    foreach ($e in @(Get-SimEvents 'head' '^00' $from)) {
        $t = [string]$e.text
        if ($t -cmatch '^00(\d+)([kq])$') {
            $v = [int]$Matches[1]
            if ($v -eq $n) { $out += ("vac:" + $Matches[2]) }
            elseif ($v -eq ($n + 12)) { $out += ("blow:" + $Matches[2]) }
        } elseif ($t -cmatch ('^00(-?\d+)' + $letter + '$')) { $out += ("z:" + $Matches[1]) }
    }
    return $out
}

# =====================================================================================================================
# (1) The ops of a placement
# =====================================================================================================================
New-BiteWorld @{ presented = @(3, 5, 7) }
$null = Start-SimRun (New-PickPlan 4 4)
$r0 = $script:run
Check ([bool]$r0.pick_mode -and [string]$r0.mode -ceq 'pick_to_reject') "(1) a pick_to_reject run is a pick-mode run"
$opsA = New-RunBatchOps $r0 @(0, 1, 2, 3)
$kindsAll = Get-OpKinds $opsA
$perPlacement = @('feed', 'move', 'wait_gantry', 'waitfeed', 'vacuum_on', 'z_down', 'wait_z', 'z_up', 'wait_z', 'hold', 'boundary', 'move', 'wait_gantry', 'z_down', 'wait_z', 'vacuum_off', 'z_up', 'wait_z', 'record', 'boundary')
Check ($perPlacement.Count -eq 20 -and $kindsAll.Count -eq 80) "(1) a placement is 20 ops, four placements 80"
$ok = $true
for ($p = 0; $p -lt 4; $p++) { if ((($kindsAll[($p * 20)..($p * 20 + 19)]) -join ' ') -cne ($perPlacement -join ' ')) { $ok = $false } }
Check $ok "(1) every placement is: feed, move, wait_gantry, waitfeed, vacuum_on, z_down, wait_z, z_up, wait_z, hold, boundary, move, wait_gantry, z_down, wait_z, vacuum_off, z_up, wait_z, record, boundary"
Check (@($kindsAll | Where-Object { $_ -ceq 'r_turn' -or $_ -ceq 'r_back' }).Count -eq 0) "(1) a pick_to_reject placement has no R turn and no R back"
# The labels are the status's stable words.
$labels = @($opsA[0..19] | ForEach-Object { [string]$_.label })
Check (($labels -join ' ') -ceq 'feed move_pick move_pick wait_feeder vacuum_on z_pick z_pick z_pick z_pick z_pick z_pick move_reject move_reject z_reject z_reject vacuum_off z_reject z_reject record record') "(1) the labels are feed, move_pick, wait_feeder, vacuum_on, z_pick, move_reject, z_reject, vacuum_off, record: the words the page has"
# The depth: the validator's pick depth is the feeder's depth plus the tip delta plus the bite, worked out here from the data.
$world = $script:simWorld
$expectMm = @{}
$fdOf = @{ 1 = 3; 2 = 3; 3 = 5; 4 = 7 }
foreach ($n in 1..4) {
    $depth = [double]$world.feeders.feeders[[string]$fdOf[$n]].pick_depth_mm
    $delta = 0.0
    if ($null -ne $world.cycle.tips[[string]$n]) { $delta = [double]$world.cycle.tips[[string]$n].delta_mm }
    $expectMm[$n] = $depth + $delta + $script:biteMm
}
$downOps = @($opsA | Where-Object { $_.k -ceq 'z_down' -and $_.label -ceq 'z_pick' })
$ok = ($downOps.Count -eq 4)
foreach ($o in $downOps) { if ([Math]::Abs([double]$o.mm - [double]$expectMm[[int]$o.n]) -gt 0.0005) { $ok = $false } }
Check $ok "(1) each pick's Z goes to the feeder's depth plus the nozzle's tip delta plus the pick bite (nozzle 1: $(Format-Ms $expectMm[1]), 2: $(Format-Ms $expectMm[2]), 3: $(Format-Ms $expectMm[3]), 4: $(Format-Ms $expectMm[4]) mm)"
$dropOps = @($opsA | Where-Object { $_.k -ceq 'z_down' -and $_.label -ceq 'z_reject' })
$ok = ($dropOps.Count -eq 4)
foreach ($o in $dropOps) { if ([Math]::Abs([double]$o.mm - 8.0) -gt 0.0005) { $ok = $false } }
Check $ok "(1) each drop's Z goes to the reject station's drop depth as taught (8 mm), the tip delta not added: the validator refuses the plan if either reading is deeper than the lift's limit"
$feedOps = @($opsA | Where-Object { $_.k -ceq 'feed' })
Check ($feedOps.Count -eq 4 -and (@($feedOps | Where-Object { [int]$_.interval_ms -ne 50 }).Count -eq 0)) "(1) each feed op carries the feeder's own interval (50 ms)"
$wf = @($opsA | Where-Object { $_.k -ceq 'waitfeed' })
Check ($wf.Count -eq 4 -and (@($wf | Where-Object { [int]$_.settle_ms -ne 50 -or [string]$_.expect -cne 'stroked' }).Count -eq 0)) "(1) each waitfeed carries the feeder's tape settle time (50 ms) and expects the stroke it asked for"
# A pick dwell becomes an op between the wait for the Z and the Z up, a blow becomes three ops, and an after-pick feeder is stroked after the hold.
$r0.dwell_pick_ms = 150
$opsD = Get-OpKinds (New-RunBatchOps $r0 @(0))
Check (($opsD -join ' ') -ceq 'feed move wait_gantry waitfeed vacuum_on z_down wait_z dwell z_up wait_z hold boundary move wait_gantry z_down wait_z vacuum_off z_up wait_z record boundary') "(1) a pick dwell of 150 ms is one dwell op between the pick's wait_z and its z_up (0 ms, the vendor's value: none)"
$r0.dwell_pick_ms = 0
$r0.blow_enabled = $true; $r0.blow_ms = 120
$opsB = Get-OpKinds (New-RunBatchOps $r0 @(0))
Check (($opsB -join ' ') -ceq 'feed move wait_gantry waitfeed vacuum_on z_down wait_z z_up wait_z hold boundary move wait_gantry z_down wait_z vacuum_off blow_on wait_blow blow_off z_up wait_z record boundary') "(1) with blow.enabled the drop is vacuum_off, blow_on, wait_blow, blow_off, and only then z_up: the Z waits for the blow"
$r0.blow_enabled = $false
$r0.feeder_cfg[3].advance = 'after_pick'
$opsAfter = New-RunBatchOps $r0 @(0)
$kAfter = Get-OpKinds $opsAfter
Check (($kAfter -join ' ') -ceq 'move wait_gantry waitfeed vacuum_on z_down wait_z z_up wait_z hold boundary move feed wait_gantry z_down wait_z vacuum_off z_up wait_z record boundary') "(1) a feeder that advances after its pick is stroked once the gantry has been told to leave for the reject station (after the hold, the boundary and the move) and not before the pick"
Check ([string]$opsAfter[2].expect -ceq 'maybe') "(1) ... and its waitfeed does not expect a stroke"
$r0.feeder_cfg[3].advance = 'before_pick'
# The op list of an air run is the one of step 18 and holds no pick op.
$ok = $true
$airOps = $null
Invoke-SimOperatorStop
New-PickWorld @{}
$null = Start-SimRun (New-SimPlan 1 4 4 $false 'air' 'off')
$airKinds = Get-OpKinds (New-RunBatchOps $script:run @(0, 1, 2, 3))
Check (-not [bool]$script:run.pick_mode -and (@($airKinds | Where-Object { @(Get-RunPickOpKinds) -ccontains $_ }).Count -eq 0)) "(1) an air run's ops hold none of the pick ops"
Invoke-SimOperatorStop

# =====================================================================================================================
# (2) A full pick_to_reject run
# =====================================================================================================================
$sw = [System.Diagnostics.Stopwatch]::StartNew()
New-BiteWorld @{}
$resetMs = $sw.ElapsedMilliseconds
$null = Start-SimRun (New-PickPlan 4 4)
$warnCodes = Get-WarningCodes
Check ($warnCodes -contains 'pump_not_commanded') "(2) the run carries the pump_not_commanded warning: the cycle never switches the pump"
Check ([string]$script:run.beliefs.vacuum -ceq 'commanded' -and [string]$script:run.beliefs.feeders -ceq 'commanded') "(2) the run's beliefs say the vacuum and the feeders are COMMANDED (nothing senses them)"
Check ($warnCodes -notcontains 'air_no_clearance' -and $warnCodes -notcontains 'air_hover_low' -and $warnCodes -notcontains 'advance_after_pick') "(2) a pick run carries none of the air warnings and no advance_after_pick (every feeder advances before its pick)"
$script:zFrames = New-Object System.Collections.ArrayList
$script:strokeSamples = 0
$script:strokeBad = New-Object System.Collections.ArrayList
$script:headHookErrors = 0
$script:simHeadHook = {
    param($cmd)
    if ($cmd -cmatch '^00(-?)(\d+)([A-N])$') {
        $cur = $script:run.current
        $fdNow = [int]$cur.feeder
        [void]$script:zFrames.Add(@{ cmd = $cmd; down = ($Matches[1] -eq '-'); steps = [int]$Matches[2]; letter = $Matches[3]; op = [string]$cur.op; fd = $fdNow; n = [int]$cur.nozzle
            queued = [int]$script:feederSync.queue.Count; energised = @([MachineSim]::LeftOn()).Count; atRest = (Test-FeederAtRest $fdNow); at = [double][MachineSim]::Now })
    }
}
$script:simStepHook = {
    $busy = ($script:feederSync.queue.Count -gt 0) -or (@([MachineSim]::LeftOn()).Count -gt 0)
    if ($busy) {
        $script:strokeSamples++
        $down = @(Get-BelievedDownNozzles ([double](Get-MonoMs)))
        $below = [int][MachineSim]::NozzlesBelow(0.5)
        if ($down.Count -gt 0 -or $below -gt 0) { [void]$script:strokeBad.Add(("t=" + (Format-Ms ([MachineSim]::Now)) + " believed down: " + ($down -join ",") + "; physically below 0.5 mm: " + $below)) }
    }
}
$t0 = [MachineSim]::Now
$ended = Wait-SimRunEnd 4000
$script:simHeadHook = $null
$script:simStepHook = $null
$runMs = [MachineSim]::Now - $t0
Check ($ended -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 4 -and [string]$script:run.why.code -eq "") "(2) the full run completes 4 of 4 ($(Format-Ms $runMs) ms of model time; reset $resetMs ms wall)"
Check ($script:simFaults.Count -eq 0) "(2) no tick fault"
Check-Clean (Get-SimViolations) "(2) no monitor fired: no drag, crash, descent off target, stroke under a nozzle, nozzle in a stroking feeder, descent before the tape settled, part dropped off the bin, frame after a stop"
$pt = Get-SimParts
Check ($pt.picked -eq 4 -and $pt.in_bin -eq 4 -and $pt.lost -eq 0 -and $pt.held.Count -eq 0 -and $pt.skipped -eq 0) "(2) THE MODEL'S TRUTH: every picked part ends in the bin (picked $($pt.picked), in the bin $($pt.in_bin), lost $($pt.lost), still on a nozzle $($pt.held.Count), advanced past $($pt.skipped))"
$q = 0; for ($i = 1; $i -le 80; $i++) { $q += [int][MachineSim]::FeederQs[$i] }
Check (@([MachineSim]::LeftOn()).Count -eq 0 -and $script:feederSync.queue.Count -eq 0) "(2) no feeder is left in q at the end and nothing is queued for the feeder worker"
Check ($q -eq 4 -and [MachineSim]::Strokes[3] -eq 2 -and [MachineSim]::Strokes[5] -eq 1 -and [MachineSim]::Strokes[7] -eq 1) "(2) four strokes were energised: feeder 3 twice, feeders 5 and 7 once ($q q frames)"
foreach ($f in @(3, 5, 7)) {
    $ev = @(Get-SimEvents 'gantry' ('^01' + $f + '[kq]$'))
    $words = ($ev | ForEach-Object { $_.text.Substring($_.text.Length - 1) }) -join ''
    $want = $(if ($f -eq 3) { 'kqkkqk' } else { 'kqk' })
    Check ($words -ceq $want) "(2) feeder $f's frames are k q k per stroke, the last frame a k (the rest state): $words"
}
Check ([MachineSim]::QFrames -eq 4 -and [MachineSim]::QFramesMoving -eq 4 -and [MachineSim]::KFramesMoving -eq 4) "(2) every stroke's q ($([MachineSim]::QFramesMoving) of $([MachineSim]::QFrames)) and last k ($([MachineSim]::KFramesMoving) of 4) left while the gantry was travelling"
# The first frame of a stroke goes out with the move command, the q after it: ik < MOVE < q.
$moves = @(Get-SimEvents 'zmc' '^MOVE\(')
$gev = @(Get-SimEvents 'gantry' '^01[0-9]+[kq]$')
$ok = ($gev.Count -eq 12)
for ($s = 0; $s -lt 4 -and $ok; $s++) {
    $ik = [int]$gev[3 * $s].i; $iq = [int]$gev[3 * $s + 1].i
    $im = @($moves | Where-Object { $_.i -gt $ik } | Select-Object -First 1)
    if ($im.Count -eq 0 -or [int]$im[0].i -gt $iq) { $ok = $false }
}
Check $ok "(2) each stroke's first frame precedes the gantry's MOVE command and its q follows it: the stroke is asked for as the gantry leaves for the feeder"
Check ($script:strokeSamples -gt 30 -and $script:strokeBad.Count -eq 0) "(2) at none of the $($script:strokeSamples) model steps at which a stroke was queued or a feeder was in q was a nozzle believed down or physically below 0.5 mm$(if ($script:strokeBad.Count -gt 0) { ': ' + $script:strokeBad[0] })"
$zd = @($script:zFrames | Where-Object { $_.down })
$zu = @($script:zFrames | Where-Object { -not $_.down })
Check ($zd.Count -eq 8 -and $zu.Count -eq 8) "(2) eight Z-down and eight Z-up frames: a pick and a drop for each of four nozzles"
Check (@($zd | Where-Object { $_.queued -ne 0 -or $_.energised -ne 0 }).Count -eq 0) "(2) at every Z-down frame no stroke was queued and no feeder was energised"
$pickDown = @($zd | Where-Object { $_.op -ceq 'z_pick' })
$minRest = 1e9
foreach ($z in $pickDown) { if ($null -ne $z.atRest -and [double]$z.atRest -lt $minRest) { $minRest = [double]$z.atRest } }
Check ($pickDown.Count -eq 4 -and (@($pickDown | Where-Object { $null -eq $_.atRest -or [double]$_.atRest -lt 50.0 }).Count -eq 0)) "(2) no descent before the stroke's last frame plus the tape settle: at each pick's Z-down frame the feeder had been at rest for at least 50 ms (the least: $(Format-Ms $minRest) ms)"
# The vacuum, the Z, the drop: the frames of each nozzle in order.
foreach ($n in 1..4) {
    $steps = [int][Math]::Round([double]$expectMm[$n] * 100.0)
    $want = @('vac:k', ('z:-' + $steps), ('z:' + $steps), 'z:-800', 'vac:q', 'z:800') -join ' '
    $got = (Get-NozzleFrameWords $n) -join ' '
    Check ($got -ceq $want) "(2) nozzle $n's head frames: vacuum open, Z down to $(Format-Ms $expectMm[$n]) mm, up, down to the drop depth, vacuum closed there, up: $got"
}
$ok = $true; $worst = 0.0
foreach ($n in 1..4) {
    $letter = ([string]$script:nozzleLetters[$n]).ToUpper()
    $vk = @(Get-SimEvents 'head' ('^00' + $n + 'k$'))
    $zdn = @(Get-SimEvents 'head' ('^00-[0-9]+' + $letter + '$'))
    if ($vk.Count -ne 1 -or $zdn.Count -lt 1) { $ok = $false; continue }
    $gap = [double]$zdn[0].at - [double]$vk[0].at
    if ($gap -gt $worst) { $worst = $gap }
    if ([int]$zdn[0].i -le [int]$vk[0].i -or $gap -gt 20.0) { $ok = $false }
}
Check $ok "(2) the vacuum opens BEFORE the Z goes down and with no settle between them, as the vendor does (section 10.35): the longest gap is $(Format-Ms $worst) ms, a few ZMC reads"
$ok = $true
foreach ($n in 1..4) {
    $steps = [int][Math]::Round([double]$expectMm[$n] * 100.0)
    if ([Math]::Abs([double][MachineSim]::ZMaxSeen[$n] - $steps / 100.0) -gt 0.02) { $ok = $false }
}
Check $ok "(2) the model's lifts reached the depth (feeder depth + tip delta + bite) and no deeper: $(((1..4) | ForEach-Object { Format-Ms ([MachineSim]::ZMaxSeen[$_]) }) -join ', ') mm"
# The pick's Z-up comes one Z busy time after its Z-down: a pick dwell of 0 inserts nothing.
$pz = @($script:zFrames | Where-Object { $_.n -eq 1 -and $_.op -ceq 'z_pick' })
$pickGap = [double]$pz[1].at - [double]$pz[0].at
$busyBelief = 100.0 + 20.0 * [double]$expectMm[1]
Check ($pz.Count -eq 2 -and $pickGap -ge $busyBelief - 1.0 -and $pickGap -lt $busyBelief + 60.0) "(2) with a pick dwell of 0 the pick's Z up follows its Z down by the believed Z time alone ($(Format-Ms $pickGap) ms for $(Format-Ms $busyBelief) ms of belief)"
Check ([MachineSim]::RCmds -eq 0 -and (Get-SimNetR) -eq 0 -and $script:run.r_open.Count -eq 0) "(2) R was never turned (a pick_to_reject placement has no R move)"
Check ([MachineSim]::BlowOpens -eq 0 -and @(Get-SimEvents 'head' '^00(1[3-9]|2[0-4])[kq]$').Count -eq 0) "(2) no blow valve was opened or addressed: a blow pair only when blow.enabled, and the server will not enable it"
Check ([MachineSim]::PumpFrames -eq 0 -and [MachineSim]::Pump -and @(Get-SimEvents 'gantry' '^10188[kq]$').Count -eq 0) "(2) the pump was never switched (the operator's, and still on in the model)"
Check ([MachineSim]::Forbidden.Count -eq 0) "(2) none of the frames the cycle never sends was sent (10185q, 10186k, 10187q, 101r, 10188k, 1025q, 102w)"
$lamp = @(Get-SimEvents 'gantry' '^10190[kq]$')
$lastGantry = @(Get-SimEvents 'gantry' '.')
$lastHead = @(Get-SimEvents 'head' '.')
Check ($lamp.Count -eq 1 -and $lamp[0].text -ceq '10190k' -and [int]$lamp[0].i -eq [int]$lastGantry[$lastGantry.Count - 1].i -and [int]$lamp[0].i -gt [int]$lastHead[$lastHead.Count - 1].i) "(2) the lower camera lamp is switched OFF once (10190k), after the last placement, and is the last frame sent"
Check (-not [bool]$script:machineState.lights.lower -and [string]$script:run.lamp_off -ceq 'sent') "(2) the server's belief of the lamp is off and the run says it sent that"
$places = @(Get-SimJournal 'cycle.place')
Check ($places.Count -eq 4 -and (@($places | Where-Object { $_.data.picked -ne $true -or [string]$_.data.outcome -cne 'test_reject' -or [string]$_.data.mode -cne 'pick_to_reject' }).Count -eq 0)) "(2) four cycle.place events, each picked with the outcome test_reject in mode pick_to_reject"
Check ($places[0].msg -match 'commanded, and nothing senses a part') "(2) the event's own words say the pick and the drop were COMMANDED and nothing senses a part"
$ends = @(Get-SimJournal 'run.end')
Check ($ends.Count -eq 1 -and [string]$ends[0].data.end_state -ceq 'completed' -and @($ends[0].data.held).Count -eq 0 -and [string]$ends[0].data.lamp_off -ceq 'sent') "(2) one run.end: completed, nothing held, the lamp switched off"
$kinds = @($script:simJournal | ForEach-Object { [string]$_.kind } | Sort-Object -Unique)
$allowed = @('run.start', 'cycle.place', 'run.end', 'config.changed', 'run.paused', 'run.resumed')
Check (@($kinds | Where-Object { $allowed -cnotcontains $_ }).Count -eq 0) "(2) the run wrote no journal kind that is new: $($kinds -join ', ')"
$st = Get-RunStatus
Check (@($st.held).Count -eq 0 -and [string]$st.beliefs.vacuum -ceq 'commanded') "(2) the status's held list is empty at the end"
$file = Read-SimRunState
Check ($null -ne $file -and [string]$file.state -ceq 'completed' -and [int]$file.done -eq 4 -and @($file.held).Count -eq 0) "(2) the checkpoint says completed, 4 done, nothing held"
$cyc = Get-Content -LiteralPath $script:cycleFile -Raw | ConvertFrom-Json
Check ($cyc.first_run_done.pick_to_reject -eq $true -and $cyc.first_run_done.air -eq $false -and $cyc.first_run_done.production -eq $false) "(2) the completed run recorded first_run_done.pick_to_reject (and no other mode) in cycle.json"
Check ([int][MachineSim]::Valve[1] + [int][MachineSim]::Valve[2] + [int][MachineSim]::Valve[3] + [int][MachineSim]::Valve[4] -eq 0 -and @(Get-RunHeldList $script:run).Count -eq 0) "(2) every vacuum valve is closed at the end"

# =====================================================================================================================
# (3) A longer interval, a longer tape settle and a pick dwell
# =====================================================================================================================
New-BiteWorld @{ feederEdit = { param($f) $f.feeders['3'].interval_ms = 120; $f.feeders['3'].tape_settle_ms = 400 }; cycleEdit = { param($c) $c.dwell = [ordered]@{ pick_ms = 150; place_ms = 0; source = 'operator' } } }
$null = Start-SimRun (New-PickPlan 2 2)
$script:zFrames = New-Object System.Collections.ArrayList
$script:simHeadHook = {
    param($cmd)
    if ($cmd -cmatch '^00(-?)(\d+)([A-N])$') {
        $cur = $script:run.current
        [void]$script:zFrames.Add(@{ down = ($Matches[1] -eq '-'); op = [string]$cur.op; fd = [int]$cur.feeder; n = [int]$cur.nozzle; atRest = (Test-FeederAtRest ([int]$cur.feeder)); at = [double][MachineSim]::Now })
    }
}
$ended = Wait-SimRunEnd 4000
$script:simHeadHook = $null
Check ($ended -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2) "(3) a run with a 120 ms interval, a 400 ms tape settle and a 150 ms pick dwell completes 2 of 2"
Check-Clean (Get-SimViolations) "(3) no monitor fired (the model holds a descent to the 400 ms settle too)"
$pt = Get-SimParts
Check ($pt.picked -eq 2 -and $pt.in_bin -eq 2 -and $pt.lost -eq 0) "(3) both parts are in the bin"
$pd = @($script:zFrames | Where-Object { $_.down -and $_.op -ceq 'z_pick' })
Check ($pd.Count -eq 2 -and (@($pd | Where-Object { $null -eq $_.atRest -or [double]$_.atRest -lt 400.0 }).Count -eq 0)) "(3) each descent came at least 400 ms after the feeder's last frame (the tape settle of this feeder, not the default)"
$sev = @(Get-SimEvents 'gantry' '^013[kq]$')
Check ($sev.Count -ge 3 -and ([double]$sev[1].at - [double]$sev[0].at) -ge 120.0 -and ([double]$sev[2].at - [double]$sev[1].at) -ge 120.0) "(3) the stroke's frames are one interval (120 ms) apart: k, then q $(Format-Ms ([double]$sev[1].at - [double]$sev[0].at)) ms later, then k $(Format-Ms ([double]$sev[2].at - [double]$sev[1].at)) ms later"
$p1 = @($script:zFrames | Where-Object { $_.n -eq 1 -and $_.op -ceq 'z_pick' })
$gap1 = [double]$p1[1].at - [double]$p1[0].at
Check ($p1.Count -eq 2 -and $gap1 -ge (100.0 + 20.0 * 20.2 + 150.0) - 1.0) "(3) the pick dwell is honoured: the Z up came $(Format-Ms $gap1) ms after the Z down, at least the believed Z time plus 150 ms"

# =====================================================================================================================
# (4) A feeder that advances after its pick
# =====================================================================================================================
New-BiteWorld @{ presented = @(3); feederEdit = { param($f) $f.feeders['3'].advance = 'after_pick' } }
$res = Start-Run (ConvertTo-SimPlanObject (New-PickPlan 2 2))
Check ($res.ok) "(4) a plan whose feeder advances after its pick starts"
$aw = @(@($script:run.warnings) | Where-Object { [string]$_.code -ceq 'advance_after_pick' })
Check ($aw.Count -eq 1 -and [string]$aw[0].args.feeders -ceq '3' -and [int]$aw[0].args.count -eq 1) "(4) it carries the advance_after_pick warning, naming feeder 3: the first part is the one the tape already presents, and nothing senses a part"
$script:opLog = New-Object System.Collections.ArrayList
$script:runOpHook = { param($r, $op) [void]$script:opLog.Add(([string]$op.k + ':' + [string]$op.label)) }
$ended = Wait-SimRunEnd 4000
$script:runOpHook = $null
Check ($ended -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2) "(4) the run completes 2 of 2"
Check-Clean (Get-SimViolations) "(4) no monitor fired"
$pt = Get-SimParts
Check ($pt.picked -eq 2 -and $pt.in_bin -eq 2 -and $pt.lost -eq 0 -and [MachineSim]::Strokes[3] -eq 2) "(4) with a part already presented, both parts are in the bin: two strokes, one after each pick"
$firstUp = @(Get-SimEvents 'head' '^00[0-9]+[A-N]$' | Where-Object { $_.text -notmatch '^00-' } | Select-Object -First 1)
$firstFeed = @(Get-SimEvents 'gantry' '^013k$' | Select-Object -First 1)
$firstVac = @(Get-SimEvents 'head' '^001k$' | Select-Object -First 1)
Check ($firstFeed.Count -eq 1 -and $firstUp.Count -eq 1 -and [int]$firstFeed[0].i -gt [int]$firstUp[0].i -and [int]$firstFeed[0].i -gt [int]$firstVac[0].i) "(4) no feeder frame precedes the first pick: the stroke is after the nozzle is raised, with the part held"
Check (-not [bool][MachineSim]::Presented[7] -and [bool][MachineSim]::Presented[3]) "(4) the model: the last stroke left a part on the tape that no one picked (feeder 3), which the run could not know"
# The after-pick stroke is asked for once the gantry has been told to leave (review of step 20): each feed op of this run directly follows the move to the reject station.
$feedAt = @(); for ($i = 0; $i -lt $script:opLog.Count; $i++) { if ($script:opLog[$i] -ceq 'feed:feed') { $feedAt += $i } }
$okOrder = ($feedAt.Count -eq 2)
foreach ($i in $feedAt) { if ($i -lt 1 -or $script:opLog[$i - 1] -cne 'move:move_reject' -or $i + 1 -ge $script:opLog.Count -or $script:opLog[$i + 1] -cne 'wait_gantry:move_reject') { $okOrder = $false } }
Check $okOrder "(4) each after-pick stroke is asked for right after the move to the reject station was issued and before its arrival read-back: the gantry has been told to leave the feeder, so the tape advances behind a nozzle that is already travelling away (margin, not clearance)"

# An empty tape: the same plan with no part presented. Nothing senses a part, so the run goes through with what it commanded.
New-BiteWorld @{ presented = @(); feederEdit = { param($f) $f.feeders['3'].advance = 'after_pick' } }
$null = Start-SimRun (New-PickPlan 2 2)
$ended = Wait-SimRunEnd 4000
$pt = Get-SimParts
Check ($ended -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and $pt.picked -eq 1 -and $pt.in_bin -eq 1) "(4) the run cannot see an empty tape: it completes 2 of 2 and counts both, while the model's nozzles took $($pt.picked) part (what advance_after_pick warns of)"
Check-Clean (Get-SimViolations) "(4) ... and no monitor fired"

# =====================================================================================================================
# (5) The blow
# =====================================================================================================================
$script:blowFactsOn = $true
New-BiteWorld @{}
$null = Start-SimRun (New-PickPlan 2 2)
Check ([bool]$script:run.blow_enabled -and [int]$script:run.blow_ms -eq 120) "(5) the run read blow.enabled and blow.ms 120 from the facts"
$ended = Wait-SimRunEnd 4000
$script:blowFactsOn = $false
Check ($ended -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2) "(5) a run with the blow completes 2 of 2"
Check-Clean (Get-SimViolations) "(5) no monitor fired"
$pt = Get-SimParts
Check ($pt.picked -eq 2 -and $pt.in_bin -eq 2 -and $pt.lost -eq 0) "(5) both parts are in the bin"
Check ([MachineSim]::BlowOpens -eq 2 -and (@(13..24 | Where-Object { [MachineSim]::Valve[$_] }).Count -eq 0) -and $script:blowOpen.Count -eq 0) "(5) two blow valves were opened and every one is closed at the end; none is registered as open"
$ok = $true
foreach ($n in 1..2) {
    $got = (Get-NozzleFrameWords $n) -join ' '
    $steps = [int][Math]::Round([double]$expectMm[$n] * 100.0)
    $want = @('vac:k', ('z:-' + $steps), ('z:' + $steps), 'z:-800', 'vac:q', 'blow:k', 'blow:q', 'z:800') -join ' '
    if ($got -cne $want) { $ok = $false; "FAIL (5) nozzle $n's frames: $got (wanted $want)"; $fails++ }
}
Check $ok "(5) each nozzle's head frames: vacuum closed, then the blow valve's k and q (the vendor's pair, n+12), then the Z up"
$bk = @(Get-SimEvents 'head' '^0013k$'); $bq = @(Get-SimEvents 'head' '^0013q$'); $zup = @(Get-SimEvents 'head' '^00800A$')
Check ($bk.Count -eq 1 -and $bq.Count -eq 1 -and $zup.Count -eq 1 -and ([double]$bq[0].at - [double]$bk[0].at) -ge 120.0 -and ([double]$bq[0].at - [double]$bk[0].at) -lt 200.0 -and [double]$zup[0].at -ge [double]$bq[0].at) "(5) the blow is held for the blow time (120 ms, the host-side gap: $(Format-Ms ([double]$bq[0].at - [double]$bk[0].at)) ms) and the Z up waits for it"
Check (@(Get-SimEvents 'head' '^10[0-9]+Q$').Count -eq 0) "(5) the cycle sends no 10<t>Q: the blow time stays one number, the host-side gap (docs/CYCLE.md says so)"
Check (@(Get-SimEvents 'head' '^00(-?)[0-9]+[A-N]$' | Where-Object { $_.at -lt [double]$bq[0].at -and $_.text -ceq '00800A' }).Count -eq 0) "(5) no Z up of nozzle 1 before its blow pair closed"
# The server refuses a cycle.json that says blow.enabled, so the blow cannot be switched on from a file.
$d = New-CycleDefaults
$d.blow.enabled = $true
$why = Test-CycleShape $d
Check (-not [string]::IsNullOrEmpty([string]$why) -and ([string]$why) -match 'blow cannot be switched on') "(5) a cycle.json that says blow.enabled is refused on read ($why): the ops above are reachable only through the plan facts, here"

# =====================================================================================================================
# (6) The overlap rule at run time
# =====================================================================================================================
# (6a) Add-CycleFeederStroke, called as the run's op does: a good stroke, a port with no live subnet, a believed-down nozzle, bad numbers, a STOP.
New-BiteWorld @{}
$null = Start-SimRun (New-PickPlan 2 2)
$rr = $script:run
$mark = Get-Mark
$res = @(Add-CycleFeederStroke $rr 7 50)
Check ($res[$res.Count - 1] -ceq 'done' -and $rr.strokes.ContainsKey(7) -and [int]$rr.strokes[7].gap_ms -eq 50 -and [int]$rr.stroke_count -eq 1) "(6) a stroke asked for with every nozzle up is queued ('done'), and the run notes when and the gap"
$sent = @(Get-SimEvents 'gantry' '^017[kq]$' $mark)
Check ($sent.Count -eq 1 -and $sent[0].text -ceq '017k' -and $script:feederSync.queue.Count -eq 2) "(6) only the first frame (017k) left at once; the q and the last k are the worker's, queued"
Check ($null -eq (Test-FeederAtRest 7)) "(6) the feeder is not at rest while its stroke is under way: Test-FeederAtRest answers null"
Advance-Sim 300
$at = Test-FeederAtRest 7
Check ($null -ne $at -and [double]$at -ge 100.0 - 1.0 -and [double]$at -lt 300.0) "(6) once the worker's last k has left, Test-FeederAtRest counts from THAT frame ($(Format-Ms ([double]$at)) ms), not from the stroke's start"
$script:simPortProblems['192.0.2.1'] = 'this PC has no live port on 192.0.2.x'
$mark = Get-Mark
$res = @(Add-CycleFeederStroke $rr 5 50)
Check ($res[$res.Count - 1] -ceq 'fault' -and [string]$rr.fault.code -ceq 'gantry_unreachable' -and (@(Get-SimEvents 'gantry' '^015[kq]$' $mark)).Count -eq 0) "(6) a gantry subnet with no live port faults the run (gantry_unreachable) and sends no feeder frame"
Check ([string]$rr.state -ceq 'stopped' -and [string]$rr.why.code -ceq 'gantry_unreachable') "(6) the fault is a STOP: the run is stopped with that code"
$script:simPortProblems = @{}
foreach ($bad in @(@(0, 50), @(81, 50), @(3, 9), @(3, 501))) {
    $fresh = @{ state = 'running'; strokes = @{}; stroke_count = 0; fault = $null; why = @{ code = ""; msg = "" } }
    $mark = Get-Mark
    $res = @(Add-CycleFeederStroke $fresh ([int]$bad[0]) ([int]$bad[1]))
    Check ($res[$res.Count - 1] -ceq 'fault' -and [string]$fresh.fault.code -ceq 'op_refused' -and (@(Get-SimEvents 'gantry' '^01[0-9]+[kq]$' $mark)).Count -eq 0) "(6) a stroke of feeder $($bad[0]) with an interval of $($bad[1]) ms is outside what the server sends: op_refused, nothing sent"
}
$fresh = @{ state = 'running'; strokes = @{}; stroke_count = 0; fault = $null; why = @{ code = ""; msg = "" }; hold_since_ms = $null }
$mark = Get-Mark
$res = @(Add-CycleFeederStroke $fresh 3 50)
Check ($res[$res.Count - 1] -ceq 'wait' -and (@(Get-SimEvents 'gantry' '^013[kq]$' $mark)).Count -eq 0 -and $null -ne $fresh.hold_since_ms) "(6) while the machine is halted by a STOP a stroke is held, not faulted, and nothing is sent"
$fresh.state = 'stopped'
$res = @(Add-CycleFeederStroke $fresh 3 50)
Check ($res[$res.Count - 1] -ceq 'stopped') "(6) a run that is no longer active strokes nothing ('stopped')"

# (6b) A nozzle believed down appears between two placements of a batch (a manual route, or a belief that never came back up): the next stroke
# is refused whatever the plan says. The start and each batch's preflight look at it too (7), so it is put in AFTER the first placement's
# record, where only the stroke's own gate can see it.
New-BiteWorld @{ presented = @(3) }
$null = Start-SimRun (New-PickPlan 2 2)
$script:injected = $false
$script:injectMark = 0
$script:runOpHook = { param($r, $op) if (-not $script:injected -and [string]$op.k -ceq 'record') { $script:injected = $true; $script:injectMark = Get-Mark; $script:machineState.z_heights['z_6'] = 1500 } }
$ended = Wait-SimRunEnd 800
$script:runOpHook = $null
$script:machineState.z_heights['z_6'] = 0
Check ($script:injected -and $ended -and [string]$script:run.state -ceq 'stopped' -and [string]$script:run.why.code -ceq 'feeder_nozzle_down') "(6) a nozzle (6) believed down, which the plan does not use, faults the run at its next stroke: feeder_nozzle_down"
Check ((@(Get-SimEvents 'gantry' '^01[0-9]+[kq]$' $script:injectMark)).Count -eq 0 -and [MachineSim]::VacuumOpens -eq 1 -and [MachineSim]::ZDownCmds -eq 2 -and [MachineSim]::QFrames -eq 1) "(6) ... nothing was sent for the second stroke, no second vacuum was opened and no second lift moved (one placement was done)"
Check ([string]$script:run.why.msg -match 'may be inside a feeder' -and [string]$script:run.why.msg -match 'Nozzle down: 6') "(6) ... and the run's why names the nozzle: $([string]$script:run.why.msg)"
$pt = Get-SimParts
Check ($pt.in_bin -eq 1 -and $pt.held.Count -eq 0 -and (Get-HeldNozzles).Count -eq 0) "(6) ... the first part is in the bin and nothing is held"
Check-Clean (Get-SimStopProblems $true $true $false $true $false) "(6) ... and the stop satisfies the whole list of a stop (boards before RAPIDSTOP, nothing after, feeders at rest, checkpoint agrees)"

# (6c) A feeder worker that does not send: the stroke never finishes. The run faults with the nozzle UP.
New-BiteWorld @{}
[MachineSim]::OnStep = $null
$null = Start-SimRun (New-PickPlan 2 2)
$t0 = [MachineSim]::Now
$ended = Wait-SimRunEnd 1500
$tStop = [MachineSim]::Now - $t0
Check ($ended -and [string]$script:run.state -ceq 'stopped' -and [string]$script:run.why.code -ceq 'feeder_not_at_rest') "(6) a stroke whose last frame never leaves (the worker is not sending) faults the run: feeder_not_at_rest, after $(Format-Ms $tStop) ms"
Check ($tStop -ge 2000.0 -and $tStop -lt 3500.0) "(6) ... bounded by the stroke's two intervals plus feeder_grace_ms (2000 ms), not waited for ever"
Check ([MachineSim]::ZDownCmds -eq 0 -and [MachineSim]::VacuumOpens -eq 0 -and (@(Get-SimEvents 'head' '^00[0-9]+[A-N]$')).Count -eq 0) "(6) ... no nozzle went down and no vacuum was opened: the descent waits for the fact, not for a computed time"
Check-Clean (Get-SimStopProblems $true $true $false $true $false) "(6) ... and the stop satisfies the whole list (the queued frames cleared, the feeder rested)"
$restFrames = @(Get-SimEvents 'gantry' '^013k$')
Check ($restFrames.Count -ge 2) "(6) ... the stop core sent the feeder its rest frame (013k) because frames of its stroke were still queued"

# (6d) A Z down waits for a stroke still queued: an after-pick feeder whose worker does not send. The part is HELD when the run faults.
New-BiteWorld @{ presented = @(3); feederEdit = { param($f) $f.feeders['3'].advance = 'after_pick' } }
[MachineSim]::OnStep = $null
$null = Start-SimRun (New-PickPlan 1 1)
$t0 = [MachineSim]::Now
$ended = Wait-SimRunEnd 1500
$tStop = [MachineSim]::Now - $t0
Check ($ended -and [string]$script:run.state -ceq 'stopped' -and [string]$script:run.why.code -ceq 'feeder_not_at_rest' -and [string]$script:run.why.msg -match 'was still queued') "(6) a Z down at the reject station waits for the stroke still queued, and faults when it is not drained in 3000 ms: feeder_not_at_rest ($(Format-Ms $tStop) ms in all)"
$zdAll = @(Get-SimEvents 'head' '^00-[0-9]+A$')
Check ($zdAll.Count -eq 1) "(6) ... the nozzle went down once (its pick) and not at the reject station: the descent was held"
Check ((Get-HeldNozzles) -join ',' -ceq '1' -and [bool][MachineSim]::Valve[1] -and [bool][MachineSim]::Holding[1]) "(6) ... the part is still on nozzle 1 (the model's truth), its vacuum was left open by the stop, and the run names nozzle 1 as held"
Check-Clean (Get-SimStopProblems $true $true $false $true $false) "(6) ... and the stop satisfies the whole list of a pick-mode stop (held nozzles agree with the open vacuum valves, the checkpoint agrees)"
$stp = Get-RunStatus
Check (@($stp.held).Count -eq 1 -and [int]$stp.held[0].nozzle -eq 1 -and [string]$stp.held[0].state -ceq 'held' -and [string]$stp.held[0].ref -ceq 'R1-1' -and [int]$stp.held[0].feeder -eq 3) "(6) the status names the held nozzle (1), its ref (R1-1), its feeder (3) and that it is 'held'"
$endEv = @(Get-SimJournal 'run.end')
Check ($endEv.Count -eq 1 -and @($endEv[0].data.held).Count -eq 1 -and [int]@($endEv[0].data.held)[0] -eq 1 -and $endEv[0].msg -match 'nozzle 1 is believed to still hold a part') "(6) the run.end event names nozzle 1 in its data and its text"
$fileS = Read-SimRunState
Check ($null -ne $fileS -and @($fileS.held).Count -eq 1 -and [int]$fileS.held[0].nozzle -eq 1) "(6) the checkpoint names nozzle 1 as held"
Check (@(Get-SimEvents 'head' '^001q$' ($endEv.Count * 0)).Count -eq 0) "(6) the vacuum was NOT closed by the stop: no 001q frame in the whole run"
Check ([string]$script:run.lamp_off -eq "" -and @(Get-SimEvents 'gantry' '^10190[kq]$').Count -eq 0) "(6) a run a stop ended switched no lamp"

# (6e) The monitors fire. A stroke under a nozzle that is down in the pocket, with the rule bypassed, is seen by both of the model's monitors.
New-BiteWorld @{}
$null = Start-SimRun (New-PickPlan 1 1)
$script:probeFired = $false
$script:runOpHook = { param($r, $op) if (-not $script:probeFired -and [string]$op.k -ceq 'z_down' -and [string]$op.label -ceq 'z_pick') { $script:probeFired = $true; [void](Add-FeederStroke 3 500) } }
$null = Invoke-SimUntil { $script:probeFired } 800
$script:runOpHook = $null
Advance-Sim 1200
$vk = @(Get-SimViolations | ForEach-Object { ($_ -split ' ')[0] } | Sort-Object -Unique)
Check ($vk -contains 'nozzle_in_stroking_feeder' -and $vk -contains 'stroke_under_nozzle') "(6) MONITORS FIRE: a stroke asked for past the gate while a nozzle is down in the pocket is recorded as nozzle_in_stroking_feeder and stroke_under_nozzle ($($vk -join ', '))"
Invoke-SimOperatorStop
# A descent before the tape has settled: the model's tape needs 5 s, the server's settle (50 ms) is shorter.
New-BiteWorld @{}
[MachineSim]::FeederSettle[3] = 5000.0
$null = Start-SimRun (New-PickPlan 1 1)
$null = Wait-SimRunEnd 600
$vk = @(Get-SimViolations | ForEach-Object { ($_ -split ' ')[0] } | Sort-Object -Unique)
Check ($vk -contains 'descent_before_settle') "(6) MONITORS FIRE: a descent before the model's tape has settled is recorded as descent_before_settle ($($vk -join ', '))"
Invoke-SimOperatorStop

# (6f) A placement is never COUNTED while its nozzle is believed to hold a part. The ops never put a record after a held nozzle (the
# vacuum_off comes first), so the belief (the held entry and an open vacuum valve, so the run's watch is content) is put in by the test's
# seam between the last Z move and the record: the record must refuse and
# fault the run, and must not write a cycle.place that says the part was let go.
New-BiteWorld @{}
$null = Start-SimRun (New-PickPlan 1 1)
$script:heldInjected = $false
$script:runOpHook = { param($r, $op) if (-not $script:heldInjected -and [int]$r.op_i -lt @($r.ops).Count -and [string]$r.ops[[int]$r.op_i].k -ceq 'record') { $script:heldInjected = $true; $r.held[1] = @{ ref = 'R1-1'; feeder = 3; state = 'held' }; $script:machineState.valves['v_1'] = $true } }
$ended = Wait-SimRunEnd 800
$script:runOpHook = $null
$script:machineState.valves['v_1'] = $false
Check ($script:heldInjected -and $ended -and [string]$script:run.state -ceq 'stopped' -and [string]$script:run.why.code -ceq 'step_exception' -and [string]$script:run.why.msg -match 'still holds a part') "(6) a record op that meets a nozzle believed to hold a part faults the run (step_exception) instead of counting the placement: $([string]$script:run.why.code) $([string]$script:run.why.msg)"
Check (@(Get-SimJournal 'cycle.place').Count -eq 0 -and [int]$script:run.done -eq 0) "(6) ... no cycle.place was written and no placement was counted"
Check ((Get-HeldNozzles) -join ',' -ceq '1') "(6) ... and the run still names nozzle 1 as held (a STOP closes no vacuum)"

# (6g) The nozzle is entered in the held list BEFORE its vacuum frame leaves. The stop core only marks a run stopped and the tick writes the
# end record, so a STOP arriving between the frame and the entry is not seen in any record; an exception in the send path after the frame
# left is: the run faults, and the nozzle whose valve is open (no part on it yet) must already be named.
New-BiteWorld @{}
$script:thrown = $false
$script:simHeadDoneHook = { param($c) if (-not $script:thrown -and [string]$c -ceq '001k') { $script:thrown = $true; throw "the send path failed after the vacuum frame left" } }
$null = Start-SimRun (New-PickPlan 1 1)
$ended = Wait-SimRunEnd 800
$script:simHeadDoneHook = $null
Check ($script:thrown -and $ended -and [string]$script:run.state -ceq 'stopped' -and [string]$script:run.why.code -ceq 'step_exception') "(6) an exception in the send path AFTER nozzle 1's vacuum frame left faults the run (step_exception): $([string]$script:run.why.code)"
Check ((Get-HeldNozzles) -join ',' -ceq '1' -and [bool][MachineSim]::Valve[1]) "(6) ... the run names nozzle 1 as held although the failure came before the op could record anything else: its valve is open in the model"
Check-Clean (Get-SimStopProblems $true $true $false $true $false) "(6) ... and the stop satisfies the whole list (the run's held list, the checkpoint and the run.end event all name the nozzle whose valve is open)"

# =====================================================================================================================
# (7) The starts that are refused
# =====================================================================================================================
function Test-StartRefused([string]$what, [string]$code, [string]$problemCode = "") {
    $mark = Get-Mark
    $res = Start-Run (ConvertTo-SimPlanObject (New-PickPlan 2 2))
    $okRef = (-not $res.ok -and [string]$res.code -ceq $code -and $null -eq $script:run -and (Get-SinceMark $mark) -eq 0 -and -not (Test-Path -LiteralPath $script:runStateFile))
    if ($problemCode -ne "") {
        $pc = @(@($res.check.problems) | ForEach-Object { [string]$_.code })
        $okRef = ($okRef -and ($pc -contains $problemCode))
    }
    Check $okRef "(7) $what is refused with $code$(if ($problemCode -ne '') { ' (problem ' + $problemCode + ')' }): nothing sent, no run, no file ($([string]$res.code): $([string]$res.text))"
}
New-BiteWorld @{ cycleEdit = { param($c) $c.reject = $null } }
Test-StartRefused "an untaught reject station" 'run_check_failed' 'reject_not_taught'
$mpf = @(@((Start-Run (ConvertTo-SimPlanObject (New-PickPlan 2 2))).check.problems) | Where-Object { [string]$_.code -ceq 'reject_not_taught' })
Check ($mpf.Count -eq 1 -and [string]$mpf[0].args.missing -ceq 'station') "(7) ... and it says the station is what is missing"
$airChk = Test-RunPlanAgainst (ConvertTo-SimPlanObject (New-SimPlan 1 2 2 $false 'air' 'off')) (Get-RunPlanFacts)
Check ([bool]$airChk.ok) "(7) the same machine with no reject station still passes the check for an AIR run: the station is a pick_to_reject need"
New-BiteWorld @{ cycleEdit = { param($c) $c.reject.drop_depth_mm = $null } }
Test-StartRefused "a reject station with no drop depth" 'run_check_failed' 'reject_not_taught'
$mpf = @(@((Start-Run (ConvertTo-SimPlanObject (New-PickPlan 2 2))).check.problems) | Where-Object { [string]$_.code -ceq 'reject_not_taught' })
Check ($mpf.Count -eq 1 -and [string]$mpf[0].args.missing -ceq 'drop_depth') "(7) ... and it says the drop depth is what is missing"
New-BiteWorld @{ feederEdit = { param($f) $f.feeders['5'].pick_depth_mm = $null; $f.feeders['5'].depth_source = $null; $f.feeders['5'].depth_nozzle = $null; $f.feeders['5'].depth_delta_mm = $null; $f.feeders['5'].depth_at = $null } }
$res = Start-Run (ConvertTo-SimPlanObject (New-PickPlan 4 4))
$pc = @(@($res.check.problems) | ForEach-Object { [string]$_.code })
Check (-not $res.ok -and [string]$res.code -ceq 'run_check_failed' -and $pc -contains 'feeder_depth_unknown' -and $null -eq $script:run) "(7) a feeder with no pick depth (feeder 5) is refused: feeder_depth_unknown"
$airChk = Test-RunPlanAgainst (ConvertTo-SimPlanObject (New-SimPlan 1 4 4 $false 'air' 'off')) (Get-RunPlanFacts)
Check ([bool]$airChk.ok -and @(@($airChk.warnings) | Where-Object { [string]$_.code -ceq 'air_depth_unknown' }).Count -ge 1) "(7) ... which an AIR run only warns of (air_depth_unknown): the nozzle does not go down there"
New-BiteWorld @{ feederEdit = { param($f) $f.feeders['7'].kind = 'unknown' } }
$res = Start-Run (ConvertTo-SimPlanObject (New-PickPlan 4 4))
$pc = @(@($res.check.problems) | ForEach-Object { [string]$_.code })
Check (-not $res.ok -and $pc -contains 'feeder_kind_unknown' -and $null -eq $script:run) "(7) a feeder whose kind is not known to be pneumatic (feeder 7) is refused: feeder_kind_unknown"
$airChk = Test-RunPlanAgainst (ConvertTo-SimPlanObject (New-SimPlan 1 4 4 $false 'air' 'off')) (Get-RunPlanFacts)
Check ([bool]$airChk.ok) "(7) ... which an AIR run does not mind"
# A pair the owner declared physically unreachable (Get-DeclaredReach) is refused at the START too: the executor's own start asks the same check
# the page's button asks, so a plan that did not come through the page (or an older page) is stopped here, before anything leaves this PC.
New-BiteWorld @{}
foreach ($declared in @(@(8, 3), @(1, 74))) {
    $mark = Get-Mark
    $dplan = New-PickPlan 2 2
    $dplan.placements[0].nozzle = $declared[0]; $dplan.placements[0].feeder = $declared[1]
    $res = Start-Run (ConvertTo-SimPlanObject $dplan)
    $pc = @(@($res.check.problems) | ForEach-Object { [string]$_.code })
    $df = @(@($res.check.problems) | Where-Object { [string]$_.code -ceq 'nozzle_cannot_reach_feeder' })
    Check (-not $res.ok -and [string]$res.code -ceq 'run_check_failed' -and $pc -contains 'nozzle_cannot_reach_feeder' -and $df.Count -eq 1 -and [int]$df[0].args.nozzle -eq $declared[0] -and [int]$df[0].args.feeder -eq $declared[1] -and $null -eq $script:run -and (Get-SinceMark $mark) -eq 0 -and -not (Test-Path -LiteralPath $script:runStateFile)) ("(7) a pick run that sends nozzle " + $declared[0] + " to feeder " + $declared[1] + " (declared unreachable by the owner) is refused with run_check_failed and nozzle_cannot_reach_feeder: nothing sent, no run, no file (" + [string]$res.code + ", problems " + ($pc -join ',') + ")")
}

# State refusals, one after the other in one world: each is read from the machine's state at the start, and sends nothing.
New-BiteWorld @{}
$script:machineState.z_heights['z_6'] = 1500
Test-StartRefused "a nozzle outside the plan (6) believed down" 'nozzle_not_up'
$pfAir = Get-RunPreflightProblem @(1, 2) $false
$pfPick = Get-RunPreflightProblem @(1, 2) $true
Check ($null -eq $pfAir -and [string]$pfPick.code -ceq 'nozzle_not_up') "(7) ... for a pick mode only: an air run never strokes a feeder, so a nozzle the plan does not use being down is not its concern"
$script:machineState.z_heights['z_6'] = 0
$strokeOk = [bool](Add-FeederStroke 7 50)
Test-StartRefused "a feeder stroke still queued (the operator's own)" 'feeder_busy'
Advance-Sim 400
Check ($strokeOk -and $script:feederSync.queue.Count -eq 0) "(7) ... and the worker drains it, after which a start is not refused for it"
$script:machineState.gantry_board_restarted = $true
Test-StartRefused "a gantry board that announced itself again (its parameter set is gone)" 'run_check_failed' 'gantry_board_restarted'
Check ($null -eq (Get-RunPreflightProblem @(1, 2) $false) -and [string](Get-RunPreflightProblem @(1, 2) $true).code -ceq 'gantry_board_restarted') "(7) ... the batch preflight of a pick run refuses it too (gantry_board_restarted), and an air run's does not: air mode uses no feeder"
$script:machineState.gantry_board_restarted = $false
$res = Start-Run (ConvertTo-SimPlanObject (New-PickPlan 2 2))
Check ($res.ok) "(7) with the state put right the same start is accepted"
Invoke-SimOperatorStop
# A gantry board that announces itself in the middle of a pick run faults it; an air run is not asked.
New-BiteWorld @{}
$null = Start-SimRun (New-PickPlan 2 2)
Invoke-SimTicks 3
$script:machineState.gantry_board_restarted = $true
$ended = Wait-SimRunEnd 400
Check ($ended -and [string]$script:run.state -ceq 'stopped' -and [string]$script:run.why.code -ceq 'gantry_board_restarted') "(7) a gantry board that announces itself in the middle of a pick run faults it: gantry_board_restarted (its feeder parameters are gone)"
Check-Clean (Get-SimStopProblems $true $true $false $true $false) "(7) ... and the stop satisfies the whole list"

# =====================================================================================================================
# (8) Air mode is unchanged
# =====================================================================================================================
Reset-SimWorld @{}
$null = Start-SimRun (New-SimPlan 1 4 4 $false 'air' 'off')
$ended = Wait-SimRunEnd 3000
Check ($ended -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 4) "(8) an air run of 4 parts completes"
Check ([MachineSim]::ValveFrames -eq 0 -and [MachineSim]::VacuumOpens -eq 0 -and [MachineSim]::BlowOpens -eq 0 -and @(Get-SimEvents 'head' '^00[0-9]+[kq]$').Count -eq 0) "(8) an air run sends no vacuum frame and no blow frame"
Check ([MachineSim]::GantryFrames -eq 0 -and @(Get-SimEvents 'gantry' '.').Count -eq 0) "(8) an air run sends the gantry board nothing at all: no feeder frame, no pump frame, no lamp frame"
Check (-not [bool]$script:run.pick_mode -and $script:run.strokes.Count -eq 0 -and $script:run.held.Count -eq 0 -and [string]$script:run.lamp_off -eq "" -and [int]$script:run.stroke_count -eq 0) "(8) an air run's record holds no stroke, no held nozzle and no lamp"
Check ([string]$script:run.beliefs.vacuum -ceq 'not_switched' -and [string]$script:run.beliefs.feeders -ceq 'not_stroked') "(8) an air run's beliefs still say the vacuum is not switched and the feeders are not stroked"
Check ([MachineSim]::Forbidden.Count -eq 0 -and [MachineSim]::PumpFrames -eq 0) "(8) none of the forbidden frames and no pump frame"
Check (@(Get-RunHeldList $script:run).Count -eq 0 -and @((Get-RunStatus).held).Count -eq 0) "(8) an air run's status names no held nozzle"
# The nine op kinds only a pick mode runs, as a literal list (review of step 20: the guard was tried with four of them), and the executor's own list of them.
$pickKinds = @('feed', 'waitfeed', 'vacuum_on', 'vacuum_off', 'hold', 'dwell', 'blow_on', 'wait_blow', 'blow_off')
Check ((@(Get-RunPickOpKinds) -join ' ') -ceq ($pickKinds -join ' ')) "(8) Get-RunPickOpKinds is exactly the nine pick op kinds: $($pickKinds -join ' ')"
foreach ($inject in @(@('feed', 'feed'), @('waitfeed', 'wait_feeder'), @('vacuum_on', 'vacuum_on'), @('vacuum_off', 'vacuum_off'), @('hold', 'z_pick'), @('dwell', 'z_pick'), @('blow_on', 'blow'), @('wait_blow', 'blow'), @('blow_off', 'blow'))) {
    Reset-SimWorld @{}
    $null = Start-SimRun (New-SimPlan 1 2 2 $false 'air' 'off')
    $rj = $script:run
    $base = @{ idx = 0; n = 1; ref = 'R1-1'; feeder = 3; row = $rj.rows[0] }
    $op = New-RunOp $base ([string]$inject[0]) ([string]$inject[1]) @{ interval_ms = 50; ms = 120 }
    [void]$rj.ops.Add($op)
    $rj.batch_i = 0
    $rj.ops.Clear(); [void]$rj.ops.Add($op)
    $rj.op_i = 0
    $mark = Get-Mark
    $ended = Wait-SimRunEnd 200
    Check ($ended -and [string]$script:run.state -ceq 'stopped' -and [string]$script:run.why.code -ceq 'step_exception') "(8) a $($inject[0]) op meeting an AIR run faults it (step_exception) before it sends anything"
    Check ((@(Get-SimEvents 'gantry' '^01[0-9]+[kq]$' $mark)).Count -eq 0 -and [MachineSim]::ValveFrames -eq 0 -and [MachineSim]::VacuumOpens -eq 0 -and [MachineSim]::BlowOpens -eq 0) "(8) ... no feeder frame and no valve frame left"
}

# The kinds a pick run's ops hold that an air run's do not (with a pick dwell, a blow and an after-pick feeder, so that every op the builder can
# make is present) are exactly the guarded list: an op kind added to the pick list of ops and not to the guard would run in an AIR run.
Reset-SimWorld @{ pick = $true }
$null = Start-SimRun (New-PickPlan 2 2)
$rp = $script:run
$rp.dwell_pick_ms = 150; $rp.blow_enabled = $true; $rp.blow_ms = 120
$kindsPick = @(Get-OpKinds (New-RunBatchOps $rp @(0, 1)))
$rp.feeder_cfg[3].advance = 'after_pick'
$kindsPick += @(Get-OpKinds (New-RunBatchOps $rp @(0, 1)))
Invoke-SimOperatorStop
Reset-SimWorld @{}
$null = Start-SimRun (New-SimPlan 1 2 2 $false 'air' 'off')
$kindsAirSet = @(Get-OpKinds (New-RunBatchOps $script:run @(0, 1)))
Invoke-SimOperatorStop
$onlyPick = @($kindsPick | Where-Object { $kindsAirSet -cnotcontains $_ } | Sort-Object -Unique)
Check (($onlyPick -join ' ') -ceq (($pickKinds | Sort-Object) -join ' ')) "(8) the op kinds only a pick run's ops hold are exactly the nine the air guard refuses ($($onlyPick -join ' '))"

# =====================================================================================================================
# (9) A pause with a part held
# =====================================================================================================================
function Start-PauseAfterHold {
    New-BiteWorld @{}
    $null = Start-SimRun (New-PickPlan 2 2)
    $script:pauseAsked = $false
    $script:runOpHook = { param($r, $op) if (-not $script:pauseAsked -and [string]$op.k -ceq 'hold') { $script:pauseAsked = $true; [void](Request-Pause 'operator') } }
    $got = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 800
    $script:runOpHook = $null
    return $got
}
$got = Start-PauseAfterHold
Check ($got -and [string]$script:run.state -ceq 'paused' -and [int]$script:run.done -eq 0) "(9) a pause asked for after the pick is honoured at the pick's boundary, with the part held and nothing yet done"
Check ((Get-HeldNozzles) -join ',' -ceq '1' -and [bool][MachineSim]::Holding[1] -and [bool][MachineSim]::Valve[1]) "(9) the paused run names nozzle 1 as held, the model's nozzle holds the part and its vacuum is open"
$st = Get-RunStatus
Check (@($st.held).Count -eq 1 -and [string]$st.held[0].state -ceq 'held') "(9) the status of the paused run names the held nozzle"
$mark = Get-Mark
Advance-Sim 3000
Check ((Get-SinceMark $mark) -eq 0) "(9) while paused nothing is sent, the vacuum is neither closed nor refreshed, and no feeder is stroked (3 s of model time)"
$res = Resume-Run
Check ($res.ok -and [string]$script:run.state -ceq 'running') "(9) the paused run resumes"
$ended = Wait-SimRunEnd 3000
$pt = Get-SimParts
Check ($ended -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and $pt.picked -eq 2 -and $pt.in_bin -eq 2 -and $pt.lost -eq 0 -and @(Get-RunHeldList $script:run).Count -eq 0) "(9) it carries on to the end: both parts in the bin, none held, none lost"
Check-Clean (Get-SimViolations) "(9) no monitor fired across the pause and the resume"
# The vacuum closed behind the run's back while it is paused with a part held.
$got = Start-PauseAfterHold
$null = Set-NozzleVacuum 1 $false
Check ($got -and -not [bool]$script:machineState.valves['v_1']) "(9) fixture: the vacuum of the held nozzle is closed by a manual command while the run is paused"
$mark = Get-Mark
$res = Resume-Run
Check (-not $res.ok -and [string]$res.code -ceq 'vacuum_changed' -and [string]$script:run.state -ceq 'paused' -and (Get-SinceMark $mark) -eq 0) "(9) the resume is REFUSED, vacuum_changed: the run's held list is no longer true, and it sends nothing"
$vio = @(Get-SimViolations | ForEach-Object { ($_ -split ' ')[0] } | Sort-Object -Unique)
Check ($vio.Count -eq 1 -and $vio[0] -ceq 'part_dropped_off_bin') "(9) the model agrees the part was dropped where no bin is ($($vio -join ', ')): the manual close, not the run, did that"
$ab = Abandon-Run
Check ($ab.ok -and [string]$script:run.state -ceq 'cancelled') "(9) the operator can abandon that run"
# The running run's watch: the same change while the run is RUNNING faults it.
New-BiteWorld @{}
$null = Start-SimRun (New-PickPlan 2 2)
$script:flipped = $false
$script:runOpHook = { param($r, $op) if (-not $script:flipped -and [string]$op.k -ceq 'hold') { $script:flipped = $true; $script:machineState.valves['v_1'] = $false } }
$ended = Wait-SimRunEnd 800
$script:runOpHook = $null
Check ($ended -and [string]$script:run.state -ceq 'stopped' -and [string]$script:run.why.code -ceq 'vacuum_changed') "(9) a held nozzle whose vacuum is believed closed behind the run's back faults a RUNNING run: vacuum_changed"

# =====================================================================================================================
# (10) A STOP in the middle of a stroke and in the middle of a blow
# =====================================================================================================================
# The stop is raised at a model step at which a condition on the PHYSICAL state first holds, by the second door (the door runs on its own
# thread and can land between two worker passes, which is exactly where this hook is called) or at the tick's boundary by the operator's route.
function Invoke-StrokeStop([string]$phase, [int]$nth, [string]$how) {
    New-BiteWorld @{}
    $null = Start-SimRun (New-PickPlan 2 2)
    $script:phase = $phase; $script:nth = $nth; $script:fired = $false
    if ($how -ceq 'door') {
        $script:simStepHook = {
            if ($script:fired) { return }
            $hit = $false
            if ($script:phase -ceq 'after_first_k') { $hit = ($script:feederSync.queue.Count -gt 0 -and [MachineSim]::QFrames -eq ($script:nth - 1) -and [MachineSim]::Strokes[3] -eq ($script:nth - 1) -and -not [bool][MachineSim]::FeederState[3]) }
            elseif ($script:phase -ceq 'after_q') { $hit = ([bool][MachineSim]::FeederState[3] -and [MachineSim]::QFrames -eq $script:nth) }
            elseif ($script:phase -ceq 'after_last_k') { $hit = ([MachineSim]::Strokes[3] -eq $script:nth) }
            if ($hit) { $script:fired = $true; Invoke-SimDoorStop 'mid-stroke' }
        }
        $ended = Wait-SimRunEnd 800
    } else {
        $script:runOpHook = { param($r, $op) if (-not $script:fired -and [string]$op.k -ceq 'feed') { $script:fired = $true; Invoke-SimOperatorStop } }
        $ended = Wait-SimRunEnd 800
    }
    $script:simStepHook = $null
    $script:runOpHook = $null
    $v = @{ ended = $ended; fired = $script:fired; state = [string]$script:run.state; code = [string]$script:run.why.code }
    $v.problems = @(Get-SimStopProblems $true $true $false $true $false)
    $v.queued = [int]$script:feederSync.queue.Count
    $v.restAt = (Test-FeederAtRest 3)
    $v.f3 = [int][MachineSim]::FeederState[3]
    Advance-Sim 3000
    $v.f3Late = [int][MachineSim]::FeederState[3]
    $v.qLate = [int][MachineSim]::QFrames
    return $v
}
foreach ($case in @(@('after_first_k', 1, 'door'), @('after_q', 1, 'door'), @('after_last_k', 1, 'door'), @('after_first_k', 2, 'door'), @('after_q', 2, 'door'), @('after_last_k', 2, 'door'), @('feed', 1, 'operator'))) {
    $v = Invoke-StrokeStop ([string]$case[0]) ([int]$case[1]) ([string]$case[2])
    $label = "STOP by " + $case[2] + " " + $(if ($case[2] -ceq 'operator') { "right after the first stroke was asked for" } else { "at stroke " + $case[1] + ", " + ($case[0] -replace '_', ' ') })
    Check ($v.ended -and $v.fired -and $v.state -ceq 'stopped' -and $v.code -ne "") "(10) $label : the run is stopped as $($v.code)"
    Check-Clean $v.problems "(10) $label : boards before RAPIDSTOP(2), nothing after, no feeder in q, nothing queued, held nozzles agree, checkpoint agrees"
    if ($case[0] -ceq 'after_last_k') {
        Check ($v.queued -eq 0 -and $v.f3 -eq 0 -and $v.f3Late -eq 0) "(10) $label : the feeder is at rest (its last frame had left) and stays so"
    } else {
        Check ($v.queued -eq 0 -and $v.f3 -eq 0 -and $v.f3Late -eq 0 -and $null -eq $v.restAt) "(10) $label : the feeder is at rest, nothing is queued, it was never energised again, and Test-FeederAtRest does NOT claim the cut stroke finished"
    }
}
# Where the stop falls with the feeder in q: the rest frame must come after the q (k is the rest state), and no q after the stop.
$v = Invoke-StrokeStop 'after_q' 1 'door'
$f3 = @(Get-SimEvents 'gantry' '^013[kq]$')
$words = ($f3 | ForEach-Object { $_.text.Substring($_.text.Length - 1) }) -join ''
Check ($words -ceq 'kqk' -and [MachineSim]::Strokes[3] -eq 1 -and $v.f3Late -eq 0) "(10) a stop with feeder 3 in q: the frames are k, q, and the stop's k - the feeder is released by the stop, not by the worker ($words)"
Check ([MachineSim]::ZDownCmds -eq 0 -and [MachineSim]::VacuumOpens -eq 0) "(10) ... and nothing had been lowered or opened"

# A stop in the middle of a blow closes the valve.
function Invoke-BlowStop([string]$how, [int]$ticksAfter) {
    $script:blowFactsOn = $true
    New-BiteWorld @{}
    $null = Start-SimRun (New-PickPlan 1 1)
    $script:blowFactsOn = $false
    $script:fired = $false
    $script:runOpHook = { param($r, $op) if (-not $script:fired -and [string]$op.k -ceq 'blow_on') { $script:fired = $true; if ($script:how -ceq 'door') { Invoke-SimDoorStop 'mid-blow' } else { $script:waitTicks = $true } } }
    $script:how = $how
    $script:waitTicks = $false
    if ($how -ceq 'door') { $ended = Wait-SimRunEnd 800 }
    else {
        $null = Invoke-SimUntil { $script:fired } 800
        Invoke-SimTicks $ticksAfter
        Invoke-SimOperatorStop
        $ended = Wait-SimRunEnd 800
    }
    $script:runOpHook = $null
    $open13 = [bool][MachineSim]::Valve[13]
    $res = @{ ended = $ended; state = [string]$script:run.state; code = [string]$script:run.why.code; open = $open13; problems = @(Get-SimStopProblems $true $true $false $true $true) }
    $res.blowK = @(Get-SimEvents 'head' '^0013k$').Count
    $res.blowQ = @(Get-SimEvents 'head' '^0013q$').Count
    $res.reg = [int]$script:blowOpen.Count
    $res.believed = [bool]$script:machineState.valves['b_1']
    Advance-Sim 2000
    $res.openLate = [bool][MachineSim]::Valve[13]
    return $res
}
foreach ($case in @(@('door', 0), @('operator', 1))) {
    $v = Invoke-BlowStop ([string]$case[0]) ([int]$case[1])
    $label = "a STOP by the " + $case[0] + " in the middle of the blow"
    Check ($v.ended -and $v.state -ceq 'stopped' -and $v.code -ne "") "(10) $label : the run is stopped as $($v.code)"
    Check ($v.blowK -eq 1 -and $v.blowQ -ge 1 -and -not $v.open -and -not $v.openLate -and $v.reg -eq 0) "(10) $label : the blow valve was opened once and CLOSED by the stop (the closing frame sent, the model's valve closed, nothing registered as open, still closed 2 s later)"
    "note: after $label the server's belief of that blow valve (machineState.valves b_1) is $($v.believed): the stop core sends the closing frame and forgets the nozzle but does not update that belief (pre-existing, webui-server.ps1 not touched by step 20)"
    Check-Clean $v.problems "(10) $label : the whole list of a stop holds"
}
# The vacuum of the nozzle whose part was being blown is closed already (the drop closed it before the blow): the stop leaves no part held.
Check ((Get-HeldNozzles).Count -eq 0 -and -not [bool][MachineSim]::Valve[1]) "(10) a stop in the blow holds nothing: the vacuum was closed at the drop, before the blow"

# =====================================================================================================================
# (11) (Review of step 20) The held ledger, a restart, and the start that is refused over a part
# =====================================================================================================================
# A part is a BELIEF here: a vacuum is a command, the head board acknowledges nothing and nothing senses a part, and the stop core closes no
# vacuum. So the server keeps, for each nozzle, (a) the run's held list ('picking' from the vacuum frame, 'held' from the hold op), which the
# checkpoint carries, and (b) its belief of the valve ($machineState.valves v_<n>). A pick start reads both (Get-RunPickStartView).
function Get-HeldStateOf($list, [int]$n) {
    foreach ($h in @($list)) { if ($null -ne $h -and [int]$h.nozzle -eq $n) { return [string]$h.state } }
    return "-"
}
function Set-ValveBeliefs([int[]]$open) {
    for ($i = 1; $i -le 12; $i++) { $script:machineState.valves["v_$i"] = ($open -contains $i) }
}
function New-HeldRun([int[]]$nozzles) {
    $h = @{}
    foreach ($n in $nozzles) { $h[[int]$n] = @{ ref = "R1-$n"; feeder = 3; state = 'held' } }
    return @{ held = $h }
}
function Format-StartView($v) { return ("held_open=" + (@($v.held_open) -join ",") + " plan_open=" + (@($v.plan_open) -join ",") + " released=" + (@($v.released) -join ",")) }

# (11a) The ledger at every point where it changes, in the run and in the checkpoint file, and the valve belief and the model's valve with it.
New-BiteWorld @{}
$null = Start-SimRun (New-PickPlan 2 2)
$script:heldTrace = New-Object System.Collections.ArrayList
$script:runOpHook = {
    param($r, $op)
    $k = [string]$op.k
    if ($k -ceq 'vacuum_on' -or $k -ceq 'hold' -or $k -ceq 'vacuum_off') {
        $n = [int]$op.n
        $fileNow = Read-SimRunState
        $fs = "-"
        if ($null -ne $fileNow) { $fs = Get-HeldStateOf @($fileNow.held) $n }
        $vb = "closed"; if ([bool]$script:machineState.valves["v_$n"]) { $vb = "open" }
        $vm = "closed"; if ([bool][MachineSim]::Valve[$n]) { $vm = "open" }
        [void]$script:heldTrace.Add(($k + ":" + $n + ":" + (Get-HeldStateOf (Get-RunHeldList $r) $n) + ":" + $fs + ":" + $vb + ":" + $vm))
    }
}
$ended = Wait-SimRunEnd 4000
$script:runOpHook = $null
$wantTrace = 'vacuum_on:1:picking:picking:open:open hold:1:held:held:open:open vacuum_off:1:-:-:closed:closed vacuum_on:2:picking:picking:open:open hold:2:held:held:open:open vacuum_off:2:-:-:closed:closed'
Check ($ended -and [string]$script:run.state -ceq 'completed' -and ($script:heldTrace -join ' ') -ceq $wantTrace) "(11) the held ledger: a nozzle is 'picking' once its vacuum frame has left and 'held' once the pick is done and the nozzle raised, and is dropped when its vacuum-off has left, IN THE RUN AND IN THE CHECKPOINT FILE at each of those points, with the server's valve belief and the model's valve beside it ($($script:heldTrace -join ' '))"

# (11b) Get-RunPickStartView: the three lists, from the previous run's held list, the plan's nozzles and the valve belief.
New-BiteWorld @{}
Set-ValveBeliefs @()
Check ((Format-StartView (Get-RunPickStartView $null @(1, 2))) -ceq 'held_open= plan_open= released=') "(11) the start view with no previous run and every valve believed closed: nothing is open, nothing released"
Set-ValveBeliefs @(1)
Check ((Format-StartView (Get-RunPickStartView (New-HeldRun @(1, 2)) @(1, 2))) -ceq 'held_open=1 plan_open= released=2') "(11) the previous run held nozzles 1 and 2 and only 1's valve is believed open: 1 is held_open, 2 was released (its vacuum has been closed since)"
Set-ValveBeliefs @(1, 2)
Check ((Format-StartView (Get-RunPickStartView (New-HeldRun @(1)) @(1, 2))) -ceq 'held_open=1 plan_open=2 released=') "(11) a plan nozzle the previous run does not name whose valve is believed open is plan_open (2), and a held nozzle is not listed twice"
Set-ValveBeliefs @(3, 5)
Check ((Format-StartView (Get-RunPickStartView $null @(1, 2))) -ceq 'held_open= plan_open= released=') "(11) a vacuum believed open on nozzles the plan does not use (3, 5) is not this plan's concern"
Check ((Format-StartView (Get-RunPickStartView (New-HeldRun @(5)) @(1, 2))) -ceq 'held_open=5 plan_open= released=') "(11) ... but a nozzle the previous run held is named whether or not this plan uses it"
Set-ValveBeliefs @()
$saveValves = $script:machineState.valves
$script:machineState.valves = $null
Check ((Format-StartView (Get-RunPickStartView (New-HeldRun @(1)) @(1, 2))) -ceq 'held_open= plan_open= released=1') "(11) with no valve belief to read (null) nothing is believed open (Test-RunVacuumBelievedOpen is null-safe)"
$script:machineState.valves = $saveValves

# (11c) A run abandoned with a part held: a pick start is refused, nothing is sent, and no file or run is touched.
$got = Start-PauseAfterHold
$uidHeld = [string]$script:run.uid
$ab = Abandon-Run
Check ($got -and $ab.ok -and [string]$script:run.state -ceq 'cancelled' -and (Get-HeldNozzles) -join ',' -ceq '1' -and [bool]$script:machineState.valves['v_1']) "(11) fixture: a run abandoned while paused with a part on nozzle 1 (its vacuum open, the held list still names it)"
$mark = Get-Mark
$stateBefore = [System.IO.File]::ReadAllText($script:runStateFile)
$planBefore = [System.IO.File]::ReadAllText($script:runPlanFile)
$res = Start-Run (ConvertTo-SimPlanObject (New-PickPlan 2 2))
Check (-not $res.ok -and [string]$res.code -ceq 'nozzle_holds_part' -and (Get-SinceMark $mark) -eq 0) "(11) a pick start over a part the previous run left held is REFUSED, nozzle_holds_part, and sends nothing ($([string]$res.code))"
Check ([string]$script:run.uid -ceq $uidHeld -and [string]$script:run.state -ceq 'cancelled' -and (Get-HeldNozzles) -join ',' -ceq '1' -and [System.IO.File]::ReadAllText($script:runStateFile) -ceq $stateBefore -and [System.IO.File]::ReadAllText($script:runPlanFile) -ceq $planBefore) "(11) ... the previous run is still the run, its held list and both files are exactly as they were: the refusal changes nothing"
Check ([string]$res.text -match ('Nozzle 1 was left holding a part by run ' + [regex]::Escape($uidHeld)) -and [string]$res.text -match 'a STOP closes no vacuum' -and [string]$res.text -match 'Nothing was sent') "(11) ... and its words name the nozzle, the run, the reason (a STOP closes no vacuum) and that nothing was sent: $([string]$res.text)"
Check (@((Get-RunFaultCodes).refusals) -ccontains 'nozzle_holds_part') "(11) ... and nozzle_holds_part is a listed refusal (the page's table is checked against that list)"
$airRes = $null
# An AIR start over the same part is not refused (it sends no vacuum frame and switches nothing); the belief it leaves behind still stops a pick start.
$airRes = Start-Run (ConvertTo-SimPlanObject (New-SimPlan 1 2 2 $false 'air' 'off'))
Check ($airRes.ok -and @($script:run.warnings | Where-Object { [string]$_.code -ceq 'previous_run_held' }).Count -eq 0) "(11) an AIR start is not refused over a held part, and says nothing of it: air mode sends no vacuum frame and moves no part"
$null = Wait-SimRunEnd 3000
Check ([string]$script:run.state -ceq 'completed' -and [bool]$script:machineState.valves['v_1']) "(11) ... the air run completes, and the server still believes nozzle 1's vacuum open"
$mark = Get-Mark
$res = Start-Run (ConvertTo-SimPlanObject (New-PickPlan 2 2))
Check (-not $res.ok -and [string]$res.code -ceq 'nozzle_holds_part' -and (Get-SinceMark $mark) -eq 0 -and [string]$res.text -match 'The vacuum of nozzle 1 of this plan is believed open') "(11) ... so a pick start after it is still refused, now by the plan's own nozzle (the air run replaced the held record, the valve belief did not move): $([string]$res.text)"

# (11d) A plan nozzle whose vacuum was opened by hand: refused. A nozzle the plan does not use: not.
New-BiteWorld @{}
$null = Set-NozzleVacuum 2 $true
Check ([bool]$script:machineState.valves['v_2']) "(11) fixture: nozzle 2's vacuum opened by the page's valve button"
Test-StartRefused "a pick plan that uses nozzle 2 while its vacuum is believed open" 'nozzle_holds_part'
$res = Start-Run (ConvertTo-SimPlanObject (New-PickPlan 2 2))
Check ([string]$res.text -match 'The vacuum of nozzle 2 of this plan is believed open' -and [string]$res.text -notmatch 'was left holding') "(11) ... and says so, without blaming a previous run (there is none): $([string]$res.text)"
$null = Set-NozzleVacuum 2 $false
$null = Set-NozzleVacuum 5 $true
$res = Start-Run (ConvertTo-SimPlanObject (New-PickPlan 2 2))
Check ($res.ok -and (Get-WarningCodes) -notcontains 'previous_run_held') "(11) a vacuum open on nozzle 5, which the plan does not use, does not refuse the start, and with no previous run there is no previous_run_held warning"
Invoke-SimOperatorStop
$null = Set-NozzleVacuum 5 $false

# (11e) After a STOP that left a part held, the machine is brought back up (ARM, the datum) with no head reset: the start is refused until the
# vacuum is closed by hand, and then it goes ahead and says that a part was let go.
New-BiteWorld @{}
$null = Start-SimRun (New-PickPlan 1 1)
$script:stopAsked = $false
$script:runOpHook = { param($r, $op) if (-not $script:stopAsked -and [string]$op.k -ceq 'hold') { $script:stopAsked = $true; Invoke-SimOperatorStop } }
$ended = Wait-SimRunEnd 800
$script:runOpHook = $null
$uidStopped = [string]$script:run.uid
Check ($ended -and [string]$script:run.state -ceq 'stopped' -and (Get-HeldNozzles) -join ',' -ceq '1' -and [bool]$script:machineState.valves['v_1'] -and [bool][MachineSim]::Valve[1]) "(11) fixture: an operator STOP after the pick leaves nozzle 1 holding its part with the vacuum open (the stop closes no vacuum)"
$null = Invoke-Arm
Set-Datum 300.0 200.0 'switch_home'
$script:machineState.datum_id = 'D1'
Check ([bool]$script:machineState.gantry_enabled -and [bool]$script:machineState.datum_set) "(11) fixture: the machine is armed again with a datum, and no head reset was run"
$mark = Get-Mark
$res = Start-Run (ConvertTo-SimPlanObject (New-PickPlan 2 2))
Check (-not $res.ok -and [string]$res.code -ceq 'nozzle_holds_part' -and (Get-SinceMark $mark) -eq 0 -and [string]$script:run.uid -ceq $uidStopped) "(11) the start after the STOP is refused over the held part, nothing sent: $([string]$res.code)"
$null = Set-NozzleVacuum 1 $false
$res = Start-Run (ConvertTo-SimPlanObject (New-PickPlan 2 2))
$pw = @(@($script:run.warnings) | Where-Object { [string]$_.code -ceq 'previous_run_held' })
Check ($res.ok -and $pw.Count -eq 1 -and [string]$pw[0].args.nozzles -ceq '1' -and [string]$pw[0].args.run_uid -ceq $uidStopped) "(11) once nozzle 1's vacuum has been closed by hand the start goes ahead with the previous_run_held warning, naming nozzle 1 and the run that left it ($((Get-WarningCodes) -join ','))"
$fileW = Read-SimRunState
Check (@($fileW.warnings) -ccontains 'previous_run_held') "(11) ... and the checkpoint of the new run carries that warning"
$vio = @(Get-SimViolations | ForEach-Object { ($_ -split ' ')[0] } | Sort-Object -Unique)
Check ($vio.Count -eq 1 -and $vio[0] -ceq 'part_dropped_off_bin') "(11) ... and the model says the manual close let the part go where no bin is ($($vio -join ', ')): the warning is what tells the operator so"
Check (@((Get-RunExecWarningCodes)) -ccontains 'previous_run_held') "(11) ... and previous_run_held is a listed warning code (the page's table is checked against that list)"
Invoke-SimOperatorStop

# (11f) A server restart with a part held: the checkpoint is loaded, the held nozzle is named, and its vacuum is believed OPEN again.
$got = Start-PauseAfterHold
$uidPaused = [string]$script:run.uid
$fileP = Read-SimRunState
Check ($got -and [string]$fileP.state -ceq 'paused' -and @($fileP.held).Count -eq 1 -and [int]@($fileP.held)[0].nozzle -eq 1 -and [string]@($fileP.held)[0].state -ceq 'held') "(11) fixture: the checkpoint of a run paused with a part held names nozzle 1 as 'held'"
# The server goes down and comes back: memory is gone (the run and every belief), the head board and the model keep their outputs.
$script:run = $null
$script:runActive = $false
$script:machineState.valves['v_1'] = $false
$mark = Get-Mark
Initialize-RunState
Check ($null -ne $script:run -and [string]$script:run.state -ceq 'interrupted' -and [string]$script:run.why.code -ceq 'server_restarted') "(11) the restart loads the paused run as interrupted (server_restarted)"
Check ((Get-HeldNozzles) -join ',' -ceq '1' -and [string]$script:run.held[1].state -ceq 'held' -and [string]$script:run.held[1].ref -ceq 'R1-1' -and [int]$script:run.held[1].feeder -eq 3) "(11) ... and names nozzle 1 as held, with its ref, its feeder and its state, as the checkpoint recorded"
Check ((Get-SinceMark $mark) -eq 0) "(11) ... and the restart sends nothing"
Check ([bool]$script:machineState.valves['v_1'] -and [bool][MachineSim]::Valve[1] -and [bool][MachineSim]::Holding[1]) "(11) ... and the server believes nozzle 1's vacuum open again, which is what the model's head board still has (the belief was set in memory: nothing was read from the board)"
$ends = @(Get-SimJournal 'run.end')
Check ($ends.Count -eq 1 -and [string]$ends[0].data.end_state -ceq 'interrupted' -and [int]@($ends[0].data.held)[0] -eq 1) "(11) ... and the interrupted run's end event names nozzle 1"
$mark = Get-Mark
$res = Start-Run (ConvertTo-SimPlanObject (New-PickPlan 2 2))
Check (-not $res.ok -and [string]$res.code -ceq 'nozzle_holds_part' -and (Get-SinceMark $mark) -eq 0) "(11) a pick start after the restart is refused over that part (nozzle_holds_part), nothing sent: the restart did not make the server forget it"
$null = Set-NozzleVacuum 1 $false
$res = Start-Run (ConvertTo-SimPlanObject (New-PickPlan 2 2))
$pw = @(@($script:run.warnings) | Where-Object { [string]$_.code -ceq 'previous_run_held' })
Check ($res.ok -and $pw.Count -eq 1 -and [string]$pw[0].args.nozzles -ceq '1' -and [string]$pw[0].args.run_uid -ceq $uidPaused) "(11) ... and goes ahead, with the previous_run_held warning naming the interrupted run, once nozzle 1's vacuum has been closed"
Invoke-SimOperatorStop

# =====================================================================================================================
# (12) (Review of step 20) A head reset while a run is paused with a part held
# =====================================================================================================================
# Invoke-HeadInit sends 00<n>q to every nozzle (the vendor's parameter set): that is a vacuum-OFF frame, and it let the part go. The belief of
# the valve follows each frame that left, as Send-VacuumFrame's does; before the review it did not, and the paused run was resumed over a part
# that was no longer there.
$got = Start-PauseAfterHold
Check ($got -and (Get-HeldNozzles) -join ',' -ceq '1' -and [bool]$script:machineState.valves['v_1'] -and [bool][MachineSim]::Holding[1]) "(12) fixture: a run paused with a part held on nozzle 1, its vacuum open"
$hi = Invoke-HeadInit 30
Check ([bool]$hi.ok) "(12) the head reset runs to its end ($([string]$hi.msg))"
$openAfter = @(1..12 | Where-Object { [bool]$script:machineState.valves["v_$_"] })
Check ($openAfter.Count -eq 0 -and -not [bool][MachineSim]::Valve[1] -and -not [bool][MachineSim]::Holding[1]) "(12) after it no vacuum valve is believed open and the model's valve 1 is closed (each 00<n>q left this PC), so the part was let go"
$vio = @(Get-SimViolations | ForEach-Object { ($_ -split ' ')[0] } | Sort-Object -Unique)
Check ($vio.Count -eq 1 -and $vio[0] -ceq 'part_dropped_off_bin') "(12) the model agrees the part was dropped where no bin is ($($vio -join ', ')): the reset did that, not the run"
$mark = Get-Mark
$res = Resume-Run
Check (-not $res.ok -and [string]$script:run.state -ceq 'paused' -and (Get-SinceMark $mark) -eq 0) "(12) the resume is REFUSED after the reset and sends nothing: the run stays paused ($([string]$res.code))"
Check ([string]$res.code -ceq 'vacuum_changed') "(12) ... by the watch's own code, vacuum_changed: the run's held list is no longer true ($([string]$res.code): $([string]$res.text))"
$ab = Abandon-Run
$res = Start-Run (ConvertTo-SimPlanObject (New-PickPlan 2 2))
$pw = @(@($script:run.warnings) | Where-Object { [string]$_.code -ceq 'previous_run_held' })
Check ($ab.ok -and $res.ok -and $pw.Count -eq 1 -and [string]$pw[0].args.nozzles -ceq '1') "(12) after the abandon a pick start is not refused (the reset closed the vacuum: the second way out of nozzle_holds_part) and carries previous_run_held for nozzle 1 ($([string]$res.code))"
Invoke-SimOperatorStop
# A 00<n>q that did not leave this PC changes nothing: its valve is still believed open, and the model's still is.
$got = Start-PauseAfterHold
$script:failedOnce = $false
$script:simHeadHook = { param($cmd) if ($cmd -ceq '001q' -and -not $script:failedOnce) { $script:failedOnce = $true; [MachineSim]::HeadSendFails = 1 } }
$hi = Invoke-HeadInit 30
$script:simHeadHook = $null
Check ($got -and $script:failedOnce -and [string]$hi.msg -match '001q') "(12) a head reset whose 001q did not leave names that frame in its message ($([string]$hi.msg))"
Check ([bool]$script:machineState.valves['v_1'] -and [bool][MachineSim]::Valve[1] -and [bool][MachineSim]::Holding[1] -and -not [bool]$script:machineState.valves['v_2']) "(12) ... and the belief of nozzle 1 stays 'open' (the frame did not leave, the model's valve is still open and still holds the part) while the other nozzles' closes were believed"
Invoke-SimOperatorStop

# =====================================================================================================================
# (13) (Review of step 20) The pause paths
# =====================================================================================================================
# (13a) pause_each: a run of three parts that pauses after each placement pauses twice (never after the last), and only AFTER the record,
# when the vacuum has been closed and nothing is held. A pause with a part held is the 'hold' boundary's, which pause_each does not take.
New-BiteWorld @{}
$null = Start-SimRun (New-PickPlan 3 3 $true)
$pauseLog = New-Object System.Collections.ArrayList
for ($round = 0; $round -lt 6; $round++) {
    $null = Invoke-SimUntil { (-not (Test-RunStateActive ([string]$script:run.state))) -or [string]$script:run.state -ceq 'paused' } 2000
    if ([string]$script:run.state -cne 'paused') { break }
    $openModel = @(1..12 | Where-Object { [bool][MachineSim]::Valve[$_] }).Count
    $openBelief = @(1..12 | Where-Object { [bool]$script:machineState.valves["v_$_"] }).Count
    $holdingModel = @(1..12 | Where-Object { [bool][MachineSim]::Holding[$_] }).Count
    [void]$pauseLog.Add(("done=" + [int]$script:run.done + " held=" + ((Get-HeldNozzles) -join ',') + " valves_open=" + $openModel + " believed_open=" + $openBelief + " parts_on_nozzles=" + $holdingModel))
    $res = Resume-Run
    if (-not $res.ok) { break }
}
$null = Wait-SimRunEnd 20
$pe = @(Get-SimJournal 'run.paused')
Check ($pauseLog.Count -eq 2 -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 3) "(13) pause_each on a run of 3 pauses exactly twice (after placements 1 and 2, never after the last) and then completes 3 of 3: $($pauseLog -join ' | ')"
Check (($pauseLog -join '|') -ceq 'done=1 held= valves_open=0 believed_open=0 parts_on_nozzles=0|done=2 held= valves_open=0 believed_open=0 parts_on_nozzles=0') "(13) ... each pause is AFTER the placement's record: that placement counted, nothing held, every valve closed and no part on any nozzle"
Check ($pe.Count -eq 2 -and (@($pe | Where-Object { [string]$_.data.reason -cne 'each' }).Count -eq 0)) "(13) ... and the two run.paused events say the reason is 'each'"
$pt = Get-SimParts
Check ($pt.picked -eq 3 -and $pt.in_bin -eq 3 -and $pt.lost -eq 0) "(13) ... all three parts are in the bin"
Check-Clean (Get-SimViolations) "(13) ... and no monitor fired across the two pauses"

# (13b) Test-RunSettled reads the feeder queue: a run with a stroke still queued is not settled, which is what a pause waits for.
New-BiteWorld @{}
$null = Start-SimRun (New-PickPlan 1 1)
$rs = $script:run
Check ([bool](Test-RunSettled $rs)) "(13) a started run that has done nothing is settled"
$strokeOk = [bool](Add-FeederStroke 7 50)
Check ($strokeOk -and $script:feederSync.queue.Count -gt 0 -and -not [bool](Test-RunSettled $rs)) "(13) ... with a feeder stroke queued it is NOT settled"
Advance-Sim 400
Check ($script:feederSync.queue.Count -eq 0 -and [bool](Test-RunSettled $rs)) "(13) ... and settled again once the worker has sent the stroke's last frame"
Invoke-SimOperatorStop

# (13c) A pause that waits for a stroke the worker never sends is bounded: after feeder_queue_wait_ms the run faults (feeder_not_at_rest) with
# the part still held, and the stop leaves everything as a stop does.
New-BiteWorld @{}
$null = Start-SimRun (New-PickPlan 1 1)
$script:pauseStall = $false
$script:pauseStallAt = 0.0
$script:runOpHook = {
    param($r, $op)
    if (-not $script:pauseStall -and [string]$op.k -ceq 'hold') {
        $script:pauseStall = $true
        $script:pauseStallAt = [double][MachineSim]::Now
        [MachineSim]::OnStep = $null
        [void](Add-FeederStroke 7 50)
        [void](Request-Pause 'operator')
    }
}
$ended = Wait-SimRunEnd 1500
$script:runOpHook = $null
$waited = [double][MachineSim]::Now - $script:pauseStallAt
Check ($script:pauseStall -and $ended -and [string]$script:run.state -ceq 'stopped' -and [string]$script:run.why.code -ceq 'feeder_not_at_rest' -and [string]$script:run.why.msg -match 'after the run was to pause') "(13) a pause asked for with a stroke queued that the worker never sends faults the run at the boundary: feeder_not_at_rest, 'after the run was to pause' ($([string]$script:run.why.code): $([string]$script:run.why.msg))"
Check ($waited -ge 3000.0 -and $waited -lt 4500.0) "(13) ... after the 3000 ms bound and not before or long after it ($(Format-Ms $waited) ms)"
Check ((Get-HeldNozzles) -join ',' -ceq '1' -and [bool][MachineSim]::Valve[1]) "(13) ... the part is still held (the pause was to come after the pick) and the run names it"
Check-Clean (Get-SimStopProblems $true $true $false $true $false) "(13) ... and the stop satisfies the whole list (the queued frames cleared, the feeder rested)"

# =====================================================================================================================
# (14) (Review of step 20) The lower lamp at the end of a run
# =====================================================================================================================
# (14a) A refused OFF: the run still completes, the run says so, no 10190 frame leaves and the belief of the lamp stays 'on'.
New-BiteWorld @{}
$script:machineState.lights.lower = $true
$null = Start-SimRun (New-PickPlan 1 1)
$script:lampArmed = $false
$script:runOpHook = { param($r, $op) if (-not $script:lampArmed -and [string]$op.k -ceq 'record' -and [int]$r.done -eq [int]$r.total) { $script:lampArmed = $true; $script:simPortProblems['192.0.2.1'] = 'this PC has no live port on 192.0.2.x' } }
$ended = Wait-SimRunEnd 800
$script:runOpHook = $null
$script:simPortProblems = @{}
$ends = @(Get-SimJournal 'run.end')
Check ($script:lampArmed -and $ended -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 1) "(14) a run whose lamp OFF is refused (no live port on the gantry board's subnet) still completes"
Check ([string]$script:run.lamp_off -ceq 'refused' -and $ends.Count -eq 1 -and [string]$ends[0].data.end_state -ceq 'completed' -and [string]$ends[0].data.lamp_off -ceq 'refused') "(14) ... and the run and its run.end event say lamp_off 'refused'"
Check (@(Get-SimEvents 'gantry' '^10190[kq]$').Count -eq 0 -and [bool]$script:machineState.lights.lower) "(14) ... no 10190 frame left and the belief of the lamp is unchanged (still on)"

# (14b) A STOP the second door has accepted and the tick has not yet carried out: the OFF would follow the stop's own frames, so it is not sent.
New-BiteWorld @{}
$script:machineState.lights.lower = $true
$null = Start-SimRun (New-PickPlan 1 1)
$script:lampStop = $false
$script:runOpHook = { param($r, $op) if (-not $script:lampStop -and [string]$op.k -ceq 'record' -and [int]$r.done -eq [int]$r.total) { $script:lampStop = $true; Invoke-SimDoorStop 'after the last placement' } }
$ended = Wait-SimRunEnd 800
$script:runOpHook = $null
$ends = @(Get-SimJournal 'run.end')
Check ($script:lampStop -and $ended -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 1) "(14) a STOP accepted by the second door after the last placement ends the run completed (nothing was left to send but the lamp)"
Check ([string]$script:run.lamp_off -ceq 'skipped_stop' -and $ends.Count -eq 1 -and [string]$ends[0].data.lamp_off -ceq 'skipped_stop') "(14) ... and the run and its run.end event say lamp_off 'skipped_stop'"
Check (@(Get-SimEvents 'gantry' '^10190[kq]$').Count -eq 0 -and [bool]$script:machineState.lights.lower) "(14) ... no 10190 frame left, so none follows the stop's frames, and the lamp is as it was (on)"
Check-Clean (Get-SimStopProblems $true $true $true $true $false) "(14) ... and the whole list of a stop holds"

# =====================================================================================================================
# (15) (Review of step 20) A vacuum or blow frame that does not leave this PC
# =====================================================================================================================
# A head frame the model drops at the sender (the link says it was not sent): the run faults (frame_not_sent), and the nozzle, the valve and the
# held list stay as the frames that DID leave left them. $rx is the frame; $blow runs the world with the blow on (through the plan facts).
function Invoke-FrameLoss([string]$rx, [bool]$blow) {
    $script:blowFactsOn = $blow
    New-BiteWorld @{}
    $null = Start-SimRun (New-PickPlan 1 1)
    $script:blowFactsOn = $false
    $script:lossDone = $false
    $script:lossRx = $rx
    $script:simHeadHook = { param($cmd) if (-not $script:lossDone -and $cmd -cmatch $script:lossRx) { $script:lossDone = $true; [MachineSim]::HeadSendFails = 1 } }
    $ended = Wait-SimRunEnd 1500
    $script:simHeadHook = $null
    $v = @{ ended = $ended; fired = $script:lossDone; state = [string]$script:run.state; code = [string]$script:run.why.code; msg = [string]$script:run.why.msg }
    $v.problems = @(Get-SimStopProblems $true $true $false $true $blow)
    return $v
}
# (15a) The vacuum-open frame of nozzle 1 does not leave.
$v = Invoke-FrameLoss '^001k$' $false
Check ($v.fired -and $v.ended -and $v.state -ceq 'stopped' -and $v.code -ceq 'frame_not_sent') "(15) a 001k that does not leave faults the run: frame_not_sent ($($v.code): $($v.msg))"
Check ((Get-HeldNozzles).Count -eq 0 -and -not [bool]$script:machineState.valves['v_1'] -and -not [bool][MachineSim]::Valve[1] -and [MachineSim]::VacuumOpens -eq 0) "(15) ... nothing is held, the belief and the model's valve are closed, no vacuum was opened"
Check (@(Get-SimEvents 'head' '^00-[0-9]+[A-N]$').Count -eq 0 -and [MachineSim]::ZDownCmds -eq 0) "(15) ... and the nozzle was never lowered: the descent follows the vacuum, and the vacuum never opened"
Check-Clean $v.problems "(15) ... and the stop satisfies the whole list of a pick-mode stop"
# (15b) The vacuum-off frame at the drop does not leave: the part is still on the nozzle, the valve is still open, and the run says so.
$v = Invoke-FrameLoss '^001q$' $false
Check ($v.fired -and $v.ended -and $v.state -ceq 'stopped' -and $v.code -ceq 'frame_not_sent' -and $v.msg -match 'vacuum datagram for nozzle 1') "(15) a 001q (the drop) that does not leave faults the run: frame_not_sent ($($v.code): $($v.msg))"
$stH = Get-RunStatus
Check ((Get-HeldNozzles) -join ',' -ceq '1' -and [bool]$script:machineState.valves['v_1'] -and [bool][MachineSim]::Valve[1] -and [bool][MachineSim]::Holding[1]) "(15) ... the part is still held: the run names nozzle 1, the belief and the model's valve are open and the model's nozzle still has the part"
Check (@($stH.held).Count -eq 1 -and [int]$stH.held[0].nozzle -eq 1 -and [int]$script:run.done -eq 0 -and @(Get-SimJournal 'cycle.place').Count -eq 0) "(15) ... the status names it, and the placement was not counted (no cycle.place: the record op never ran)"
Check-Clean $v.problems "(15) ... and the stop satisfies the whole list of a pick-mode stop (the held nozzle is the one whose valve is open)"
# (15c) The blow's opening frame does not leave: no blow valve opened, and the stop closes the registration it left.
$v = Invoke-FrameLoss '^0013k$' $true
Check ($v.fired -and $v.ended -and $v.state -ceq 'stopped' -and $v.code -ceq 'frame_not_sent' -and $v.msg -match 'blow frame') "(15) a 0013k (the blow's opening frame) that does not leave faults the run: frame_not_sent ($($v.code): $($v.msg))"
Check ([MachineSim]::BlowOpens -eq 0 -and -not [bool][MachineSim]::Valve[13] -and $script:blowOpen.Count -eq 0 -and (Get-HeldNozzles).Count -eq 0) "(15) ... the blow valve never opened, nothing is registered as open after the stop, and nothing is held (the drop closed the vacuum before the blow)"
Check (@(Get-SimEvents 'head' '^0013q$').Count -ge 1) "(15) ... the stop sent the closing frame of a nozzle that was registered before its opening frame went out"
Check-Clean $v.problems "(15) ... and the stop satisfies the whole list (every blow valve closed)"
# (15d) The blow's closing frame does not leave: the valve is open, the nozzle stays registered, and the stop's own closing frame closes it.
$v = Invoke-FrameLoss '^0013q$' $true
Check ($v.fired -and $v.ended -and $v.state -ceq 'stopped' -and $v.code -ceq 'frame_not_sent' -and $v.msg -match 'closing frame') "(15) a 0013q (the blow's closing frame) that does not leave faults the run: frame_not_sent ($($v.code): $($v.msg))"
Check ([MachineSim]::BlowOpens -eq 1 -and -not [bool][MachineSim]::Valve[13] -and $script:blowOpen.Count -eq 0) "(15) ... the valve was opened once, and the stop's closing frame closed it and cleared the registration"
Check (@(Get-SimEvents 'head' '^0013q$').Count -eq 1) "(15) ... exactly one 0013q left this PC: the stop's (the run's own was the one that did not)"
Check-Clean $v.problems "(15) ... and the stop satisfies the whole list (the blow valve closed)"

"checks: $total"
Remove-Item -LiteralPath $simDir -Recurse -Force -ErrorAction SilentlyContinue
"failures: $fails"
if ($fails -gt 0) { exit 1 }
