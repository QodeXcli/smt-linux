# scripts/lib/place_sweep.ps1 - the shared helpers of the two tests that STOP a production run at every kind of point and then recover it
# (production-cycle plan step 21, 2026-10-22): scripts/test_cycle_place_sweeps.ps1 (a stop after every op) and scripts/test_cycle_place_stops.ps1
# (a stop by the operator's route, inside a primitive, across a server restart, and twice). Neither runs a thing the other does: the split only
# keeps each file inside the runner's 300 s.
#
#   . (Join-Path $PSScriptRoot 'lib/place_sweep.ps1')      # after the simulator (scripts/sim/machine_sim.ps1) is loaded
#   Initialize-PlaceSweep                                   # the dry run: sets $script:dryOps, $N, $vacWindows, $heldKs, $critical ...
#   $res = Invoke-Recovery 'A' $arm @{} ...                 # one STOP and the recovery(ies) after it
#
# The including test defines Check and Check-Clean (PASS / FAIL at column 0) before it calls anything here.
#
# One scenario is: a fresh production world (parts, a running pump, the BOARD in the model), one board of two parts (feeder 3's, on nozzles 1 and
# 2; nozzle 2's turned by R), a STOP raised where the test says, what the operator does (the vendor's Reset: arm, head reset, datum) and Resume;
# then the TRUTH is judged on the model's board and not on the run's own claims (Get-FinalProblems):
#   - the run completes 2 of 2 and every target has exactly ONE part on its pad (within 0.01 mm and 0.03 degrees), and no part anywhere else (a
#     part let go by a reset, recovery C, may lie loose where the head stood, and then only the monitors for a part that fell may have fired);
#     the one exception is a placement the run counted placed and UNVERIFIED (its part was let go at or near the place point, or its vacuum-off
#     was in flight): its pad may hold a seated part, a part that FELL on or beside it (the nozzle was still up), or nothing (the part lies
#     elsewhere), because the run cannot know and says so (uncertain) - what it must never do is pick again for it, so NO pad ever holds two parts;
#   - nothing is placed twice: one cycle.place event per placement, and the checkpoint, the journal and the production record agree with the run;
#   - nothing is lost: every part the model picked is on a pad, in the bin, lost where a reset let go, taken off by hand or loose on the board,
#     and the run's rejected + lost + removed claims cover them all (a nozzle whose vacuum was open before its Z went down held no part, and the
#     run may claim one for it: that is the only excess allowed);
#   - R is back at zero on the model, no tick faulted.
#
# The three recoveries (variant): A head_reset_keeps_held = true - the reset leaves the held parts on their nozzles and the recovery carries them
# to the reject station; B head_reset_keeps_held = false, and the operator took every part off its nozzle by hand and pressed 'the nozzles are
# empty' before the reset; C head_reset_keeps_held = false and nobody touched the nozzles - the reset closes every vacuum and the part falls
# where the head stands (the default, which the page warns about before it lets Reset go).
#
# WARNING This is the AUTHOR'S MODEL of the machine, built from the same reading of the documents as the server. A green run says the executor,
# the stop core and the recovery do what they are written to do against that model; it measures nothing about the real machine: a part is a
# record in the model, nothing on the machine senses a vacuum, a part or its angle, and 'placed' means the vacuum was told to close at the place
# depth. The standing residuals are unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and
# no guard interlock; no controller or drive enforces a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is
# undetected on the machine; the vendor boards acknowledge nothing, so a Z height, an R angle, a vacuum and a held part are beliefs; and the
# effect of 106r on a Z lift is unproven. Not verified here: Windows PowerShell 5.1, and anything on the machine. Whether the vendor's 101w homes
# the lifts with the 00<n>q frames left out (head_reset_keeps_held) is hamed's to observe. The first real run happens only with hamed present
# and a hand on the E-stop.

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
function Get-HeldNozzles { return @(@(Get-RunHeldList $script:run | ForEach-Object { [int]$_.nozzle }) | Sort-Object) }
function Get-Journal([string]$kind) { return @(Get-SimJournal $kind) }
function Get-ProdLog {
    $out = @()
    if (-not (Test-Path -LiteralPath $script:prodLogFile)) { return @($out) }
    foreach ($ln in @([System.IO.File]::ReadAllLines($script:prodLogFile))) { if ($ln.Trim() -ne "") { $out += ,($ln | ConvertFrom-Json) } }
    return @($out)
}

# The world: a production world (parts, a running pump, the BOARD), with cycle.json's head_reset_keeps_held as the variant says.
$script:planArgs = @(1, 2, 2, $false, 'production', 'off')
$script:sweepKeeps = $true
$script:sweepRSlow = $false
# cycle.json as the scenario wants it: head_reset_keeps_held as the variant says, and (rslow) an R turn that takes the server 6 ms a degree, so that
# the wait at the place point outlasts the carriage's arrival when the part is turned (a stop inside that wait is a stop with the carriage there).
$script:sweepEdit = { param($c) $c.head_reset_keeps_held = $script:sweepKeeps; if ($script:sweepRSlow) { $c.r_timing.ms_per_deg = 6.0 } }
function New-SweepWorld([bool]$keeps, [hashtable]$o = @{}) {
    $script:sweepKeeps = $keeps
    $o['production'] = $true
    $o['cycleEdit'] = $script:sweepEdit
    Reset-SimWorld $o
}
function Clear-SweepHooks {
    $script:runOpHook = $null
    $script:simHeadDoneHook = $null
    $script:simGantryDoneHook = $null
    $script:simStepHook = $null
    [MachineSim]::OnZmcDone = $null
    $script:jsonAtomicBeforeSwap = $null
    $script:cpFailArmed = 0
}
# The slowest motion level the server has, for the world made last (Reset-SimWorld takes the fastest, whose legs are about 190 ms and so lie
# inside the recovery's margin of the arrival): the move to the place point then takes about 550 ms, long enough for a stop in the first part
# of it to be one the carriage cannot have finished (Test-RunLegReached). Must be called before the run starts (the profile is read when a move is sent).
function Set-SlowLegs {
    $lv = $null
    foreach ($l in @($script:motionLevels)) { if ($null -eq $lv -or [int]$l.level -lt [int]$lv.level) { $lv = $l } }
    foreach ($k in @('x_speed', 'y_speed', 'x_accel', 'y_accel', 'x_decel', 'y_decel', 'sramp_ms')) { $script:motionCfg[$k] = $lv[$k] }
    $script:motionCfg.level = [int]$lv.level
}
# A checkpoint write that FAILS: the next $script:cpFailArmed writes of run-state.json by Write-JsonAtomic throw (a locked file: not an IOException,
# so the writer's own retries do not hide it), and the ones after them succeed. Armed by $script:cpFailArmed = <count> (a test arms it from the op
# hook of the op BEFORE the write-ahead it wants to fail; $true is one); $script:cpFailed counts the failures made.
function Install-CheckpointFail {
    $script:cpFailed = 0
    $script:cpFailArmed = 0
    $script:jsonAtomicBeforeSwap = {
        param($tmp, $full)
        if ([int]$script:cpFailArmed -gt 0 -and ([System.IO.Path]::GetFileName([string]$full) -ceq 'run-state.json')) {
            $script:cpFailArmed = [int]$script:cpFailArmed - 1
            $script:cpFailed = [int]$script:cpFailed + 1
            throw [System.UnauthorizedAccessException]::new('run-state.json is locked (the test made this write fail)')
        }
    }
}
function Get-Mark { return [int][MachineSim]::Timeline.Count }
# A server restart as far as the run and the beliefs go: memory is gone, the files are what they were, the head board kept its outputs.
function Invoke-SweepRestart {
    $script:run = $null
    $script:runActive = $false
    for ($i = 1; $i -le $script:headCfg.nozzle_count; $i++) { $script:machineState.valves["v_$i"] = $false; $script:machineState.r_steps["r_$i"] = 0 }
    Initialize-RunState
}

# The dry run: one uninterrupted production run of the scenario's plan. Sets $script:dryOps (each op as it completed), $N, $dryTicks, $dryZmcInRun,
# $dryHeadInRun, $dryGantryInRun, $lateFrom (the index of the last placement's final boundary), $vacWindows (one per nozzle: the ops between its
# vacuum_on and its vacuum_off), $heldKs (the stop points after which a part is held), $critical (the stop points straight after an op that holds
# a part, lets one go, or turns R), and $planDry. Checks that it is clean.
function Initialize-PlaceSweep {
    $script:dryOps = New-Object System.Collections.ArrayList
    New-SweepWorld $true
    $pa = $script:planArgs
    $script:planDry = New-SimPlan @pa
    $null = Start-SimRun $script:planDry
    $zmc0 = [MachineSim]::ZmcCalls; $head0 = [MachineSim]::HeadFrames; $gantry0 = [MachineSim]::GantryFrames
    $script:runOpHook = { param($r, $op) [void]$script:dryOps.Add(@{ seq = [int]$r.op_seq; k = [string]$op.k; label = [string]$op.label; ref = [string]$op.ref; n = [int]$op.n; idx = [int]$op.idx; tick = [int]$script:dryTickCount }) }
    $script:dryTickCount = 0
    while ($script:dryTickCount -lt 3000 -and (Test-RunStateActive ([string]$script:run.state))) { Invoke-SimTick; $script:dryTickCount++ }
    $script:dryZmcInRun = [MachineSim]::ZmcCalls - $zmc0
    $script:dryHeadInRun = [MachineSim]::HeadFrames - $head0
    $script:dryGantryInRun = [MachineSim]::GantryFrames - $gantry0
    Invoke-SimTicks 3
    $script:runOpHook = $null
    $script:dryTicks = $script:dryTickCount
    $script:N = $script:dryOps.Count
    $parts = Get-SimParts
    $cmp = Get-SimBoardAgainstPlan $script:planDry 1.0
    Check ([string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and $script:N -eq 40) ("(1) the dry run completes 2 of 2 in 40 ops (" + $script:N + " ops, " + $script:dryTicks + " ticks, " + $script:dryZmcInRun + " ZMC calls, " + $script:dryHeadInRun + " head datagrams, " + $script:dryGantryInRun + " gantry datagrams)")
    Check ((Get-SimViolations).Count -eq 0 -and $script:simFaults.Count -eq 0 -and $parts.on_board -eq 2 -and $parts.in_bin -eq 0 -and $parts.lost -eq 0 -and $cmp.strays.Count -eq 0 -and @($cmp.per | Where-Object { $_.parts.Count -ne 1 }).Count -eq 0 -and (Get-SimNetR) -eq 0) "(1) the dry run is clean: no monitor fired, no tick fault, both parts on their pads and nowhere else, R back at zero"
    $script:lateFrom = 0
    $script:vacWindows = @()
    for ($i = 0; $i -lt $script:N; $i++) {
        $o = $script:dryOps[$i]
        if ($o.k -ceq 'boundary' -and $o.label -ceq 'record') { $script:lateFrom = $i }
        if ($o.k -ceq 'vacuum_on') {
            $off = -1
            for ($j = $i + 1; $j -lt $script:N; $j++) { if ($script:dryOps[$j].k -ceq 'vacuum_off' -and $script:dryOps[$j].n -eq $o.n) { $off = $j; break } }
            $script:vacWindows += ,@{ n = [int]$o.n; on = $i; off = $off; idx = [int]$o.idx }
        }
    }
    Check ($script:vacWindows.Count -eq 2 -and @($script:vacWindows | Where-Object { $_.off -lt 0 }).Count -eq 0 -and $script:lateFrom -gt 30) ("(1) the run has two vacuum windows (one per nozzle) and its last placement's record is op " + $script:lateFrom)
    $script:heldKs = @()
    for ($k = 0; $k -le $script:N; $k++) { if ((Get-ExpectedHeld $k).Count -gt 0) { $script:heldKs += $k } }
    $script:critical = @{}
    for ($i = 0; $i -lt $script:N; $i++) { if (@('vacuum_on', 'hold', 'z_down', 'vacuum_off', 'r_turn', 'r_back') -ccontains [string]$script:dryOps[$i].k) { $script:critical[$i + 1] = $true } }
    Check ($script:heldKs.Count -ge 20) ("(1) a part is held after " + $script:heldKs.Count + " of the run's " + $script:N + " stop points, and " + $script:critical.Count + " stop points follow an op that holds a part, lets one go or turns R")
}
# The nozzles that must be named held after k ops have completed: those whose vacuum_on has completed and whose vacuum_off has not.
function Get-ExpectedHeld([int]$k) { return @($script:vacWindows | Where-Object { $_.on -lt $k -and $_.off -ge $k } | ForEach-Object { [int]$_.n } | Sort-Object) }
# The placements that must be counted placed after k ops: those whose vacuum_off has completed.
function Get-ExpectedDone([int]$k) { return @($script:vacWindows | Where-Object { $_.off -ge 0 -and $_.off -lt $k }).Count }
function Get-OpText([int]$k) {
    if ($k -le 0) { return "before the first op" }
    $o = $script:dryOps[$k - 1]
    return ("after op " + $k + " (" + $o.k + " " + $o.label + " of " + $o.ref + ")")
}

# What is wrong with the truth AFTER the recovery has completed, as a list of sentences. $res carries what was seen at the stops ($res.picking: the
# nozzles whose vacuum was open before their Z went down, summed over every stop of the scenario; $res.resumes: how many recoveries were made).
function Get-FinalProblems([string]$variant, $res, $plan) {
    $p = New-Object System.Collections.ArrayList
    $r = $script:run
    if ([string]$r.state -cne 'completed' -or [int]$r.done -ne 2) { [void]$p.Add("the recovered run is '" + [string]$r.state + "' with " + [int]$r.done + " of 2 placed (" + [string]$r.why.code + ": " + [string]$r.why.msg + ")"); return @($p.ToArray()) }
    if ((Get-SimNetR) -ne 0) { [void]$p.Add("R is not back at zero on the model (" + (Get-SimNetR) + " steps off)") }
    if ($script:simFaults.Count -gt 0) { [void]$p.Add("a tick faulted: " + (@($script:simFaults) -join "; ")) }
    $parts = Get-SimParts
    $c = Get-RunCounts $r
    $rel = @(Get-RunReleasedList $r)
    $uncertain = @($rel | Where-Object { [string]$_.outcome -ceq 'placed_unverified' } | ForEach-Object { [int]$_.idx })
    # The board against the plan. The rule that matters most is the safe direction (step 21 review): NEVER A SECOND PART ON A PAD, in any variant. A
    # placement the run counted placed and UNVERIFIED (a part let go at or near the place point, or while its vacuum-off was in flight) may have a
    # seated part on its pad, a part that fell on or beside it (dropped: the nozzle was still up), or nothing (the part lies elsewhere): the run
    # does not know and says so (uncertain), and never picks again for it. Every other placement has exactly ONE part on its pad, seated.
    # $uBad counts the unverified placements whose pad holds no seated part: the parts those placements picked are somewhere else (lost, loose on
    # the board, or dropped on the pad) and the run's claims need not cover them, because the run counted them placed.
    $cmp = Get-SimBoardAgainstPlan $plan 1.0
    $uBad = 0
    foreach ($row in $cmp.per) {
        $good = @($row.parts | Where-Object { -not $_.dropped })
        $isU = ($uncertain -contains [int]$row.idx)
        if ($row.parts.Count -gt 1) { [void]$p.Add($row.ref + " has " + $row.parts.Count + " parts on its pad, not one: a second part on a pad is the one error the recovery must never make") }
        elseif ($isU) { if ($good.Count -ne 1) { $uBad++ } }
        elseif ($good.Count -ne 1) { [void]$p.Add($row.ref + " has no seated part on its pad (" + $row.parts.Count + " parts on it, " + $good.Count + " seated) and the run did not count it unverified") }
        if ($good.Count -eq 1) {
            $want = $plan.placements | Where-Object { [int]$_.idx -eq [int]$row.idx } | Select-Object -First 1
            $dx = [double]$good[0].x - [double]$want.x_mm
            $dy = [double]$good[0].y - [double]$want.y_mm
            if ([Math]::Max([Math]::Abs($dx), [Math]::Abs($dy)) -gt 0.01) { [void]$p.Add($row.ref + " lies " + [Math]::Round([Math]::Sqrt($dx * $dx + $dy * $dy), 4) + " mm off its target") }
            $ag = Get-SimAngleGap ([double]$good[0].angle) ([double]$row.rot_deg)
            if ($ag -gt 0.03) { [void]$p.Add($row.ref + " lies " + [Math]::Round($ag, 3) + " degrees off its angle") }
        }
    }
    if ($variant -cne 'C') {
        if ($cmp.strays.Count -gt 0) { [void]$p.Add($cmp.strays.Count.ToString() + " parts lie off every target") }
        if ($parts.loose -gt 0) { [void]$p.Add($parts.loose.ToString() + " parts lie loose on the board") }
    }
    # Conservation: every part the model picked is somewhere.
    if ($parts.held.Count -gt 0) { [void]$p.Add("parts are still held on nozzles " + ($parts.held -join ',')) }
    if ([int]$parts.picked -ne ([int]$parts.on_board + [int]$parts.in_bin + [int]$parts.lost + [int]$parts.removed)) {
        [void]$p.Add("conservation: " + $parts.picked + " parts picked, " + $parts.on_board + " on the board, " + $parts.in_bin + " in the bin, " + $parts.lost + " lost, " + $parts.removed + " taken off by hand")
    }
    # The claims cover the truth: rejected + lost + removed >= the parts that are not on a pad, except for the parts of placements the run counted
    # placed and unverified (those it does not claim: $uBad of them at most), and exceed them only by nozzles that held none.
    $claims = [int]$c.rejected + [int]$c.lost + [int]$c.removed
    $truth = [int]$parts.in_bin + [int]$parts.lost + [int]$parts.removed + [int]$parts.loose
    if (($claims + $uBad) -lt $truth -or $claims -gt $truth + [int]$res.picking) {
        [void]$p.Add("the run claims " + $claims + " parts rejected, lost or removed (" + [int]$c.rejected + "/" + [int]$c.lost + "/" + [int]$c.removed + "), the model has " + $truth + " (bin " + $parts.in_bin + ", lost " + $parts.lost + ", by hand " + $parts.removed + ", loose " + $parts.loose + "), only " + $uBad + " unverified placement(s) have no seated part on their pad, and only " + [int]$res.picking + " nozzles could have held none")
    }
    # One placement is counted unverified once: the count, the released list and the journal agree.
    if (@($uncertain).Count -ne [int]$c.uncertain -or @($uncertain | Sort-Object -Unique).Count -ne @($uncertain).Count) { [void]$p.Add("the run counts " + [int]$c.uncertain + " placements unverified and lists them as [" + ($uncertain -join ',') + "]: a placement was counted twice or not listed") }
    if ([int]$c.rejected -lt [int]$parts.in_bin) { [void]$p.Add("the model has " + $parts.in_bin + " parts in the bin and the run counts only " + [int]$c.rejected + " rejected") }
    if ($variant -ceq 'A' -and ([int]$c.lost -ne 0 -or [int]$c.removed -ne 0 -or [int]$c.uncertain -ne 0)) { [void]$p.Add("recovery A counted lost " + [int]$c.lost + ", removed " + [int]$c.removed + ", uncertain " + [int]$c.uncertain) }
    if ($variant -ceq 'B' -and ([int]$c.lost -ne 0 -or [int]$c.rejected -ne 0)) { [void]$p.Add("recovery B counted lost " + [int]$c.lost + ", rejected " + [int]$c.rejected) }
    # The monitors: none, or in variant C only a part that fell where a reset let it go. Every part that fell is either counted lost (the recovery
    # picks again for its placement) or belongs to a placement counted placed and unverified (it fell on or beside the pad, or off the board, and
    # the recovery never picks again for that placement): at most lost + $uBad falls.
    $viol = @(Get-SimViolations)
    if ($variant -ceq 'C') {
        foreach ($b in @($viol | Where-Object { $_ -notmatch '^part_dropped_off_bin' -and $_ -notmatch '^part_dropped_high' })) { [void]$p.Add("monitor: " + $b) }
        if ($viol.Count -gt [int]$c.lost + $uBad) { [void]$p.Add("the monitors saw " + $viol.Count + " parts fall but the run counts " + [int]$c.lost + " lost and " + $uBad + " unverified placement(s) have no seated part") }
    } else { foreach ($v in $viol) { [void]$p.Add("monitor: " + $v) } }
    # The journal: one cycle.place per placement, one cycle.reject per part not placed, one start, one resume per recovery.
    $pl = @(Get-Journal 'cycle.place')
    $ixs = @($pl | ForEach-Object { [int]$_.data.idx } | Sort-Object)
    if (($ixs -join ',') -cne '0,1') { [void]$p.Add("cycle.place was written for placements [" + ($ixs -join ',') + "], not once each for [0,1]") }
    $rj = @(Get-Journal 'cycle.reject')
    if ($rj.Count -ne $claims) { [void]$p.Add("cycle.reject was written " + $rj.Count + " times for " + $claims + " parts rejected, lost or removed") }
    if (@(Get-Journal 'run.start').Count -ne 1) { [void]$p.Add("run.start was written " + @(Get-Journal 'run.start').Count + " times: a recovery continues the run") }
    $ends = @(Get-Journal 'run.end')
    if ($ends.Count -lt 2 -or [string]$ends[$ends.Count - 1].data.end_state -cne 'completed') { [void]$p.Add("the last run.end is not 'completed' (" + (@($ends | ForEach-Object { [string]$_.data.end_state }) -join ',') + ")") }
    if (@(Get-Journal 'run.resumed').Count -ne [int]$res.resumes) { [void]$p.Add("run.resumed was written " + @(Get-Journal 'run.resumed').Count + " times for " + [int]$res.resumes + " recoveries") }
    # The checkpoint and the production record.
    $f = Read-SimRunState
    if ($null -eq $f) { [void]$p.Add("run-state.json is not there") }
    else {
        $fh = @(@($f.held) | Where-Object { $null -ne $_ })
        $ro = @(); if ($null -ne $f.r_open) { foreach ($pp in $f.r_open.PSObject.Properties) { if ([long]$pp.Value -ne 0) { $ro += $pp.Name } } }
        if ([string]$f.state -cne 'completed' -or [int]$f.done -ne 2 -or $fh.Count -ne 0 -or $ro.Count -ne 0) { [void]$p.Add("run-state.json says " + [string]$f.state + ", done " + [int]$f.done + ", " + $fh.Count + " held, " + $ro.Count + " nozzles turned") }
        if ([int]$f.counts.rejected -ne [int]$c.rejected -or [int]$f.counts.lost -ne [int]$c.lost -or [int]$f.counts.removed -ne [int]$c.removed -or [int]$f.counts.uncertain -ne [int]$c.uncertain) { [void]$p.Add("run-state.json counts differ from the run's") }
    }
    $lg = @(Get-ProdLog)
    if ($lg.Count -ne 1) { [void]$p.Add("production-log.jsonl has " + $lg.Count + " records, not one") }
    else {
        $l = $lg[0]
        if ([string]$l.kind -cne 'production' -or [int]$l.placements -ne 2 -or [int]$l.unchecked -ne 2 -or [int]$l.rejected -ne [int]$c.rejected -or [int]$l.lost -ne [int]$c.lost -or [int]$l.removed -ne [int]$c.removed -or [int]$l.uncertain -ne [int]$c.uncertain) { [void]$p.Add("the production record disagrees with the run: " + ($l | ConvertTo-Json -Compress)) }
        if ([bool]$l.resumed -ne ([int]$res.resumes -gt 0) -or ([int]$res.resumes -gt 0 -and [bool]$l.clean)) { [void]$p.Add("the production record's resumed/clean flags are wrong for a run recovered " + [int]$res.resumes + " time(s)") }
    }
    return @($p.ToArray())
}

# One STOP and the recovery after it. $variant A, B or C (see the header). $arm raises the stop (a scriptblock run after the run has started).
# $opt: restart (a server restart between the stop and the reset), slow (the slowest motion level: Set-SlowLegs), rslow (R turns slowly: the wait
# at the place point outlasts the carriage), then2 (a scriptblock that raises a SECOND
# stop in the recovered run, after which the reset and the recovery are done a second time). $opsAligned: the stop is exactly after op $k completed, so the held list and the placed count are
# checked against the dry run's ops. Returns @{ problems; state; late; down; physHeld; heldAtStop; picking; resumes }.
function Invoke-Recovery([string]$variant, [scriptblock]$arm, [hashtable]$opt = @{}, [bool]$opsAligned = $false, [int]$k = -1) {
    $keeps = ($variant -ceq 'A')
    $script:sweepRSlow = $opt.ContainsKey('rslow')
    New-SweepWorld $keeps @{}
    $script:sweepRSlow = $false
    if ($opt.ContainsKey('slow')) { Set-SlowLegs }
    $pa = $script:planArgs
    $plan = New-SimPlan @pa
    $null = Start-SimRun $plan
    Clear-SweepHooks
    & $arm
    $ended = Wait-SimRunEnd 1000
    Clear-SweepHooks
    $res = @{ problems = (New-Object System.Collections.ArrayList); state = [string]$script:run.state; late = $false; down = 0; physHeld = @(); heldAtStop = @(); picking = 0; resumes = 0; atStop = @(); fileAtStop = @(); fileReleasing = ''; filePlaced = ''; plAtStop = @(); legAtStop = @(); stopMark = 0; faultCode = [string]$script:run.fault.code; whyCode = [string]$script:run.why.code }
    $pr = $res.problems
    if (-not $ended) { [void]$pr.Add("the run did not end in 1000 ticks (it is '" + [string]$script:run.state + "')"); return $res }
    if ($res.state -ceq 'completed') {
        # A stop raised after the last op that sends anything: the run ends in the same step, with the stop carried out on the next tick and no run to stop.
        $res.late = $true
        foreach ($x in @(Get-SimStopProblems $true $true $true $true $false)) { [void]$pr.Add($x) }
        if ([int]$script:run.done -ne 2) { [void]$pr.Add("the late stop ended the run completed with " + [int]$script:run.done + " of 2") }
        return $res
    }
    if ($res.state -cne 'stopped') { [void]$pr.Add("the run is '" + $res.state + "', not stopped"); return $res }
    for ($round = 1; $round -le 2; $round++) {
        foreach ($x in @(Get-SimStopProblems $true $true $false $true $false)) {
            # The second stop is the second run.end of the run, and a part a reset let go in recovery C is a monitor's record that was already judged.
            if ($round -eq 2 -and $x -match '^run\.end was written 2 times') { continue }
            if ($round -eq 2 -and $variant -ceq 'C' -and $x -match '^monitor: part_dropped_(off_bin|high)') { continue }
            [void]$pr.Add("stop " + $round + ": " + $x)
        }
        Advance-Sim 3000
        $res.heldAtStop = @(Get-HeldNozzles)
        if ($round -eq 1) {
            # Where the run and its checkpoint say each held part is, at the first stop (before the reset can change anything).
            $res.atStop = @(Get-RunHeldList $script:run | ForEach-Object { [string]$_.nozzle + ':' + [string]$_.at })
            $fs = Read-SimRunState
            if ($null -ne $fs) {
                $res.fileAtStop = @(@($fs.held) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.nozzle + ':' + [string]$_.state + ':' + [string]$_.at })
                $res.fileReleasing = [string]$fs.releasing
                $res.filePlaced = [string]$fs.placed
            }
            $res.plAtStop = @(@($script:run.pl.Keys | Sort-Object { [int]$_ }) | ForEach-Object { [string]$_ + ':' + [string]$script:run.pl[$_] })
            $res.legAtStop = @()
            foreach ($hk in @($script:run.held.Keys)) { $hh = $script:run.held[$hk]; if ($hh.ContainsKey('leg')) { $res.legAtStop += ([string]$hk + ':' + [int]$hh['leg'].pred_ms + ':' + [string][bool]$hh['leg'].issued) } }
            $res.stopMark = [int][MachineSim]::Timeline.Count
        }
        $res.picking = [int]$res.picking + @(Get-RunHeldList $script:run | Where-Object { [string]$_.state -ceq 'picking' }).Count
        $res.physHeld = @(); for ($n = 1; $n -le 12; $n++) { if ([MachineSim]::Holding[$n]) { $res.physHeld += $n } }
        if ($round -eq 1) { $res.down = [int][MachineSim]::NozzlesBelow(0.5) }
        if ($opsAligned -and $round -eq 1) {
            $eh = @(Get-ExpectedHeld $k); $ed = Get-ExpectedDone $k
            if (($res.heldAtStop -join ',') -cne ($eh -join ',')) { [void]$pr.Add("the run names [" + ($res.heldAtStop -join ',') + "] as held, the ops say [" + ($eh -join ',') + "]") }
            if ([int]$script:run.done -ne $ed) { [void]$pr.Add("the run counts " + [int]$script:run.done + " placed, the ops say " + $ed) }
        }
        if ($opt.ContainsKey('restart')) {
            Invoke-SweepRestart
            if ([string]$script:run.state -cne 'stopped' -and [string]$script:run.state -cne 'interrupted') { [void]$pr.Add("after the restart the run is '" + [string]$script:run.state + "'"); return $res }
            if ((@(Get-HeldNozzles) -join ',') -cne ($res.heldAtStop -join ',')) { [void]$pr.Add("after the restart the held list is [" + (@(Get-HeldNozzles) -join ',') + "], it was [" + ($res.heldAtStop -join ',') + "]") }
        }
        if ($variant -ceq 'B') {
            foreach ($n in $res.physHeld) { [void](Invoke-SimHandRemove $n) }
            $ne = Set-RunNozzlesEmpty
            if (-not [bool]$ne.ok) { [void]$pr.Add("the nozzles-empty button was refused: " + [string]$ne.code); return $res }
            if (@($ne.settled).Count -ne $res.heldAtStop.Count) { [void]$pr.Add("nozzles-empty settled [" + (@($ne.settled) -join ',') + "], the run held [" + ($res.heldAtStop -join ',') + "]") }
        }
        $hi = Invoke-SimReset
        $heldNow = @(Get-HeldNozzles)
        $open = @(); for ($n = 1; $n -le 12; $n++) { if ([MachineSim]::Valve[$n]) { $open += $n } }
        if ($variant -ceq 'A') {
            if (($heldNow -join ',') -cne ($res.heldAtStop -join ',') -or ($open -join ',') -cne ($res.heldAtStop -join ',')) { [void]$pr.Add("recovery A: after the reset the run holds [" + ($heldNow -join ',') + "] and the open valves are [" + ($open -join ',') + "], both should be [" + ($res.heldAtStop -join ',') + "]") }
            if ($res.heldAtStop.Count -gt 0 -and [string]$hi.msg -notmatch 'left OPEN') { [void]$pr.Add("the reset's message does not say a vacuum was left open") }
        } else {
            if ($heldNow.Count -gt 0 -or $open.Count -gt 0) { [void]$pr.Add("recovery " + $variant + ": after the reset the run holds [" + ($heldNow -join ',') + "] and the open valves are [" + ($open -join ',') + "], both should be empty") }
            $physNow = @(); for ($n = 1; $n -le 12; $n++) { if ([MachineSim]::Holding[$n]) { $physNow += $n } }
            if ($physNow.Count -gt 0) { [void]$pr.Add("a part is still on nozzle " + ($physNow -join ',') + " after the reset") }
        }
        $x = Resume-Run
        if (-not [bool]$x.ok) { [void]$pr.Add("the recovery was refused: " + [string]$x.code + " - " + [string]$x.text); return $res }
        $res.resumes = [int]$res.resumes + 1
        if ($round -eq 1 -and $opt.ContainsKey('then2')) {
            Clear-SweepHooks
            & $opt['then2']
            $e2 = Wait-SimRunEnd 1500
            Clear-SweepHooks
            if (-not $e2) { [void]$pr.Add("the recovered run did not end in 1500 ticks"); return $res }
            if ([string]$script:run.state -ceq 'stopped') { continue }
            if ([string]$script:run.state -cne 'completed') { [void]$pr.Add("after the second stop the run is '" + [string]$script:run.state + "'"); return $res }
            break
        }
        $e2 = Wait-SimRunEnd 6000
        if (-not $e2) { [void]$pr.Add("the recovered run did not end in 6000 ticks"); return $res }
        break
    }
    foreach ($x in @(Get-FinalProblems $variant $res $plan)) { [void]$pr.Add($x) }
    return $res
}

# --- the summary of the residual: how many stops left a nozzle down or a part on a nozzle (printed at the end of a test, not asserted)
$script:sumStops = 0; $script:sumDown = 0; $script:sumHeld = 0; $script:sumLate = 0; $script:sumRecovered = 0
function Test-Scenario([string]$title, $res) {
    $script:sumStops++
    if ($res.late) { $script:sumLate++ } else { $script:sumRecovered++ }
    if ([int]$res.down -gt 0) { $script:sumDown++ }
    if (@($res.physHeld).Count -gt 0) { $script:sumHeld++ }
    Check-Clean @($res.problems) $title
}
function Get-RecoveredText($res) {
    if ($res.late) { return "the run had finished" }
    if (@($res.heldAtStop).Count -eq 0) { return "nothing held, 2 of 2, one part on each pad, nothing lost" }
    return ("held [" + ($res.heldAtStop -join ',') + "] carried to the bin, 2 of 2, one part on each pad, nothing lost")
}
