# Offline test of the PRODUCTION mode of the cycle executor (production-cycle plan step 21, 2026-10-22), on the machine simulator.
#
# Step 21 teaches the executor to PLACE. In production mode a placement is the pick half of step 20 (feed, move to the feeder, vacuum on, Z down
# to the pick depth, Z up, held) and then, instead of the reject station, the BOARD: R turns by the part's angle from the pocket's as the
# gantry is told to go to the place point (T - top_link - off_n, nozzle_1 frame), the nozzle goes down to the place depth (the board plane at T,
# less the package thickness, plus the place press and the nozzle's tip delta), its vacuum is closed there (00<n>q; the Z waits for a blow pair
# only when cycle.json says blow.enabled), it is raised, R is turned back, and the placement is counted with the outcome 'placed_unchecked': the
# part check is off (plan step 22), and nothing on this machine senses a part, so the run says what was COMMANDED. The run's ledger
# (run-state.json: held, releasing, placed) is written before the vacuum-off frame leaves and again after, so a stop recovery
# (Resume-Run on a stopped run) neither repeats a placement nor drops a part. scripts/sim/machine_sim.ps1 models the board: a part let go over
# it lies where the nozzle's tip was, at the angle R left it at, and a nozzle pressed deeper than the part's thickness plus the press crushes it
# (part_crush) while one that lets go too high drops it (part_dropped_high). The STOP at every op of a production run, then the vendor's reset
# and the recovery, is in scripts/test_cycle_place_sweeps.ps1.
#
#   (1)  the ops of a placement, exactly: with and without an R turn, a place dwell, a blow, an after-pick feeder; each place depth worked out
#        from the model's own surface; and the starts that are refused (part check on, the board not touched, a target outside the touched
#        area, a package thickness nobody knows), nothing sent;
#   (2)  a full production run of 2 boards of 4 parts: every part lies on the board within 0.01 mm of its target and 0.03 degrees of its angle,
#        let go on the surface, with no drag, no crash, no crush; the frames of every nozzle are vacuum on, down, up, down, vacuum off, up; R
#        is back at zero, no blow, no pump, none of the forbidden frames; the journal, the checkpoint, the status, the production log and the
#        counters agree;
#   (3)  true offsets that are not the calibrated ones: the placement error IS the offset error, and the run records the placement as placed
#        and unchecked all the same (only the part check closes that, step 22);
#   (4)  the model's monitors fire when they should (a part thicker or thinner than the cycle file says) and stay quiet when they should;
#   (5)  an empty tape: the run counts the placement placed_unchecked while the board has no part on it, and says so in a warning;
#   (6)  the blow and the dwell: the order of the frames, and the Z waits for both;
#   (7)  the ledger in the checkpoint: held ('picking' then 'held', at feeder then carry then place), 'releasing' written BEFORE the vacuum-off
#        frame leaves and 'placed' after it;
#   (8)  a head reset with a part held: head_reset_keeps_held false sends 00<n>q to every nozzle, true skips the held ones (asserted on the wire);
#   (9)  the stop recovery, one scenario at a time (the full sweep is in scripts/test_cycle_place_sweeps.ps1): the refusals, the restart, the
#        checkpoint of a run killed while it was letting go, the resumed run's records;
#  (10) the records: an air run and a pick_to_reject run are route tests and never production; a run that was stopped writes no production
#        record; one that is resumed and completed writes one that is not 'clean';
#  (11) the pause paths: pause_each pauses after every placement but the last and at the pick boundary with a part held, and the resume
#        completes;
#  (12) the review round: the place leg's timing rule (Test-RunLegReached and its named margin), the checkpoint ahead of the move to the place
#        point and at the carriage's arrival, what a recovery carries over from the stopped run (an R turned by hand, a limit reported after the
#        Reset's datum), the warnings of a fresh start over a stopped run, and a placement caught 'releasing' with its nozzle still held. The
#        data files' hashes across a restart are in (9). The stops at the leg, in the wait for R and across a failing checkpoint write are in
#        scripts/test_cycle_place_stops.ps1.
#
# WARNING This is the AUTHOR'S MODEL of the machine, built from the same reading of the documents as the server. A green run says the executor
# does what it is written to do against that model; it measures nothing about the real machine: a part is a record in the model, and on the
# machine nothing senses a vacuum, a part or its angle - 'placed' means the vacuum was told to close at the place depth. The standing residuals
# are unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; no
# controller or drive enforces a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is undetected on the machine;
# the vendor boards acknowledge nothing, so a Z height, an R angle, a vacuum and a held part are beliefs; and the effect of 106r on a Z lift is
# unproven. Not verified here: Windows PowerShell 5.1, and anything on the machine; the blow was never run, because the blow valve's polarity
# is unproven and the server will not enable it; whether 101w homes the lifts with the 00<n>q frames left out (head_reset_keeps_held) is
# hamed's to observe. The first real run happens only with hamed present and a hand on the E-stop.
#
#   pwsh -NoProfile -File scripts/test_cycle_place.ps1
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
$inv = [System.Globalization.CultureInfo]::InvariantCulture
function Format-Ms([double]$v) { return $v.ToString('0.###', $inv) }

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource -Root $Root
# Board addresses that are not on this network (TEST-NET-1) and the ZMC's loopback: nothing is ever contacted, the simulator replaces every sender.
$HeadIp = "192.0.2.2"; $GantryIp = "192.0.2.1"; $ZmcIp = "127.0.0.1"; $controllerConnected = $true
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
$simDir = Join-Path ([System.IO.Path]::GetTempPath()) ("cycleplace-" + [guid]::NewGuid().ToString("N"))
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

# A production world: the machine as the operator brings it up, parts and a running pump and the BOARD in the model (a pick bite of 0.2 mm, a
# place press of 0.1 mm, the board touched deeper than the air worlds'). $o is Reset-SimWorld's options.
function New-ProdWorld([hashtable]$o = @{}) {
    $o['production'] = $true
    Reset-SimWorld $o
}
function New-ProdPlan([int]$boards = 1, [int]$parts = 4, [int]$batch = 4, [bool]$pauseEach = $false) { return (New-SimPlan $boards $parts $batch $pauseEach 'production' 'off') }

# The frames of one nozzle on the head link, as words: vac:k / vac:q (its vacuum valve), down:<steps> / up:<steps> (its lift: the lift's down
# direction is negative steps), and blow:k / blow:q (its blow valve). R frames are lower case letters and are not in it.
function Get-NozzleWords([int]$n, [int]$from = 0) {
    $letter = ([string]$script:nozzleLetters[$n]).ToUpper()
    $out = @()
    foreach ($e in @(Get-SimEvents 'head' '^00' $from)) {
        $t = [string]$e.text
        if ($t -cmatch '^00(\d+)([kq])$') {
            $v = [int]$Matches[1]
            if ($v -eq $n) { $out += ("vac:" + $Matches[2]) }
            elseif ($v -eq ($n + 12)) { $out += ("blow:" + $Matches[2]) }
        } elseif ($t -cmatch ('^00(-?\d+)' + $letter + '$')) {
            $s = [int]$Matches[1]
            if ($s -lt 0) { $out += ("down:" + (-$s)) } else { $out += ("up:" + $s) }
        }
    }
    return $out
}
# The same with the time of each frame: @{ w; at; i }.
function Get-NozzleTimed([int]$n, [int]$from = 0) {
    $letter = ([string]$script:nozzleLetters[$n]).ToUpper()
    $out = @()
    foreach ($e in @(Get-SimEvents 'head' '^00' $from)) {
        $t = [string]$e.text
        $w = ""
        if ($t -cmatch '^00(\d+)([kq])$') {
            $v = [int]$Matches[1]
            if ($v -eq $n) { $w = "vac:" + $Matches[2] } elseif ($v -eq ($n + 12)) { $w = "blow:" + $Matches[2] }
        } elseif ($t -cmatch ('^00(-?\d+)' + $letter + '$')) {
            $s = [int]$Matches[1]
            if ($s -lt 0) { $w = "down:" + (-$s) } else { $w = "up:" + $s }
        }
        if ($w -ne "") { $out += ,@{ w = $w; at = [double]$e.at; i = [int]$e.i } }
    }
    return @($out)
}
# The R frames (lower case letter) of one nozzle, as the signed steps, in order.
function Get-NozzleRFrames([int]$n, [int]$from = 0) {
    $letter = ([string]$script:nozzleLetters[$n]).ToLower()
    $out = @()
    foreach ($e in @(Get-SimEvents 'head' '^00' $from)) {
        if ([string]$e.text -cmatch ('^00(-?\d+)' + $letter + '$')) { $out += ,@{ steps = [int]$Matches[1]; at = [double]$e.at; i = [int]$e.i } }
    }
    return @($out)
}

function Get-OpKinds($ops) { return @(@($ops) | ForEach-Object { [string]$_.k }) }
function Get-HeldNozzles { return @(Get-RunHeldList $script:run | ForEach-Object { [int]$_.nozzle }) }
function Get-WarningCodes { return @(@($script:run.warnings) | ForEach-Object { [string]$_.code }) }
function Get-SimValvesOpen { $o = @(); for ($n = 1; $n -le 12; $n++) { if ([MachineSim]::Valve[$n]) { $o += $n } }; return $o }

# The place depth the model's own surface asks for (physical truth, not the validator's arithmetic): the surface under the target at the
# nozzle's tip delta, less the part's true thickness, plus the press.
function Get-ExpectedPlaceMm($place) {
    $n = [int]$place.nozzle
    $contact = [MachineSim]::PlaneA * [double]$place.x_mm + [MachineSim]::PlaneB * [double]$place.y_mm + [MachineSim]::PlaneC + [MachineSim]::TipDelta[$n]
    return ($contact - [MachineSim]::FeederThick[[int]$place.feeder] + [MachineSim]::PressMm)
}
# The gantry point that puts nozzle n's tip over the target T: T - top_link - off_n.
function Get-ExpectedGantry($place) {
    $cal = $script:simWorld.calib
    $nz = $cal.nozzles[[string][int]$place.nozzle]
    return @{ x = [Math]::Round([double]$place.x_mm - [double]$cal.top_link.x_mm - [double]$nz.offset_x_mm, 3); y = [Math]::Round([double]$place.y_mm - [double]$cal.top_link.y_mm - [double]$nz.offset_y_mm, 3) }
}
function Get-Journal([string]$kind) { return @(Get-SimJournal $kind) }

# The production-log's lines as objects.
function Get-ProdLog {
    $out = @()
    if (-not (Test-Path -LiteralPath $script:prodLogFile)) { return @($out) }
    foreach ($ln in @([System.IO.File]::ReadAllLines($script:prodLogFile))) { if ($ln.Trim() -ne "") { $out += ,($ln | ConvertFrom-Json) } }
    return @($out)
}
function Get-ProdCounters {
    if (-not (Test-Path -LiteralPath $script:prodCountFile)) { return $null }
    return ([System.IO.File]::ReadAllText($script:prodCountFile) | ConvertFrom-Json)
}

# =====================================================================================================================
# (1) The ops of a placement
# =====================================================================================================================
New-ProdWorld @{}
$plan1 = New-ProdPlan 1 4 4
$null = Start-SimRun $plan1
$r0 = $script:run
Check ([bool]$r0.pick_mode -and [string]$r0.mode -ceq 'production') "(1) a production run is a pick-mode run in mode production"
Check ((@(Get-RunModesBuilt) -join ',') -ceq (@(Get-RunPlanModes) -join ',')) "(1) every mode the plan validator knows (air, pick_to_reject, production) is built: there is no run_mode_unavailable left to pin"
$opsAll = New-RunBatchOps $r0 @(0, 1, 2, 3)
$kinds = Get-OpKinds $opsAll
$noR = @('feed', 'move', 'wait_gantry', 'waitfeed', 'vacuum_on', 'z_down', 'wait_z', 'z_up', 'wait_z', 'hold', 'boundary', 'move', 'wait_gantry', 'z_down', 'wait_z', 'vacuum_off', 'z_up', 'wait_z', 'boundary')
$withR = @('feed', 'move', 'wait_gantry', 'waitfeed', 'vacuum_on', 'z_down', 'wait_z', 'z_up', 'wait_z', 'hold', 'boundary', 'r_turn', 'move', 'wait_gantry', 'z_down', 'wait_z', 'vacuum_off', 'z_up', 'wait_z', 'r_back', 'boundary')
Check ($noR.Count -eq 19 -and $withR.Count -eq 21 -and $kinds.Count -eq (19 + 3 * 21)) "(1) a placement is 19 ops without an R turn and 21 with one: four placements, one of them with no turn, are $($kinds.Count)"
Check (($kinds[0..18] -join ' ') -ceq ($noR -join ' ')) "(1) placement 0 (feeder 3's pocket angle, the part's angle 0: no turn) is: feed, move, wait_gantry, waitfeed, vacuum_on, z_down, wait_z, z_up, wait_z, hold, boundary, move, wait_gantry, z_down, wait_z, vacuum_off, z_up, wait_z, boundary"
$ok = $true
for ($p = 0; $p -lt 3; $p++) { $from = 19 + 21 * $p; if ((($kinds[$from..($from + 20)]) -join ' ') -cne ($withR -join ' ')) { $ok = $false } }
Check $ok "(1) placements 1, 2 and 3 (turned by 90, 180 and 180 degrees) are the same with an r_turn before the move to the place point and an r_back after the Z is up"
Check (@($kinds | Where-Object { $_ -ceq 'record' }).Count -eq 0) "(1) there is no record op in a production run: the vacuum_off op counts the placement, so nothing can lie between a part being let go and the ledger knowing it"
$labels0 = @($opsAll[0..18] | ForEach-Object { [string]$_.label })
Check (($labels0 -join ' ') -ceq 'feed move_pick move_pick wait_feeder vacuum_on z_pick z_pick z_pick z_pick z_pick z_pick move_place move_place z_place z_place vacuum_off z_place z_place record') "(1) the labels are the status's stable words: ... z_pick, then move_place, z_place, vacuum_off, z_place and record for the boundary"
# R: 90 degrees at 17.778 steps a degree is 1600 steps, 180 is 3200, taken the short way round.
$turns = @($opsAll | Where-Object { $_.k -ceq 'r_turn' })
Check ($turns.Count -eq 3 -and [int]$turns[0].steps -eq 1600 -and [int]$turns[1].steps -eq 3200 -and [int]$turns[2].steps -eq 3200 -and [int]$turns[0].n -eq 2 -and [int]$turns[1].n -eq 3 -and [int]$turns[2].n -eq 4) "(1) the R turns are 1600, 3200 and 3200 steps (90, 180 and 180 degrees) for nozzles 2, 3 and 4"
$waits = @($opsAll | Where-Object { $_.k -ceq 'wait_gantry' -and $_.label -ceq 'move_place' })
Check ($waits.Count -eq 4 -and [bool]$waits[0].r_wait -eq $false -and [bool]$waits[1].r_wait -and [bool]$waits[2].r_wait -and [bool]$waits[3].r_wait) "(1) the wait at the place point includes R's busy window exactly when the placement turned R"
# The place depth against the model's own surface.
$downs = @($opsAll | Where-Object { $_.k -ceq 'z_down' -and $_.label -ceq 'z_place' })
$ok = ($downs.Count -eq 4)
$why = @()
foreach ($d in $downs) {
    $pl = $plan1.placements[[int]$d.idx]
    $want = Get-ExpectedPlaceMm $pl
    if ([Math]::Abs([double]$d.mm - $want) -gt 0.006) { $ok = $false; $why += ("placement " + $d.idx + ": " + (Format-Ms $d.mm) + " mm, the surface asks " + (Format-Ms $want)) }
    if (-not [bool]$d.at_place) { $ok = $false; $why += ("placement " + $d.idx + " z_down has no at_place") }
}
Check-Clean $why "(1) each place Z goes to the board plane at the target, less the package's thickness, plus the 0.1 mm press and the nozzle's tip delta (the model's own surface asks the same, within 0.006 mm), and is marked at_place"
$pickDowns = @($opsAll | Where-Object { $_.k -ceq 'z_down' -and $_.label -ceq 'z_pick' })
Check (@($pickDowns | Where-Object { $_.at_place }).Count -eq 0 -and @($opsAll | Where-Object { $_.k -ceq 'vacuum_off' -and -not [bool]$_.place }).Count -eq 0 -and @($opsAll | Where-Object { $_.k -ceq 'vacuum_on' -and [bool]$_.place }).Count -eq 0) "(1) only the place Z is at_place and every vacuum_off of a production placement is a place (the carry and the reject drop are other ops)"
$bounds = @($opsAll | Where-Object { $_.k -ceq 'boundary' })
Check ($bounds.Count -eq 8 -and @($bounds | Where-Object { $_.label -ceq 'z_pick' -and (-not [bool]$_.each) -and (-not [bool]$_.last) }).Count -eq 4 -and @($bounds | Where-Object { $_.label -ceq 'record' -and [bool]$_.each }).Count -eq 4 -and @($bounds | Where-Object { [bool]$_.last }).Count -eq 1 -and [int]($bounds | Where-Object { [bool]$_.last }).idx -eq 3) "(1) a boundary after each pick (never the last) and after each placement; only the last placement's is the last"
# A place dwell, a blow and an after-pick feeder.
$r0.dwell_place_ms = 150
$kd = Get-OpKinds (New-RunBatchOps $r0 @(0))
Check (($kd -join ' ') -ceq 'feed move wait_gantry waitfeed vacuum_on z_down wait_z z_up wait_z hold boundary move wait_gantry z_down wait_z vacuum_off dwell z_up wait_z boundary') "(1) a place dwell of 150 ms is one dwell op between the vacuum_off and the z_up (0 ms, the vendor's value: none)"
$r0.dwell_place_ms = 0
$r0.blow_enabled = $true; $r0.blow_ms = 120
$kb = Get-OpKinds (New-RunBatchOps $r0 @(0))
Check (($kb -join ' ') -ceq 'feed move wait_gantry waitfeed vacuum_on z_down wait_z z_up wait_z hold boundary move wait_gantry z_down wait_z vacuum_off blow_on wait_blow blow_off z_up wait_z boundary') "(1) with blow.enabled the place is vacuum_off, blow_on, wait_blow, blow_off and only then z_up: the Z waits for the blow"
$r0.dwell_place_ms = 150
$kbd = Get-OpKinds (New-RunBatchOps $r0 @(0))
Check (($kbd -join ' ') -ceq 'feed move wait_gantry waitfeed vacuum_on z_down wait_z z_up wait_z hold boundary move wait_gantry z_down wait_z vacuum_off blow_on wait_blow blow_off dwell z_up wait_z boundary') "(1) with a blow and a dwell the dwell follows the blow"
$r0.blow_enabled = $false; $r0.dwell_place_ms = 0
$null = Stop-ActiveRun 'test'

New-ProdWorld @{ feederEdit = { param($f) $f.feeders['3'].advance = 'after_pick' } }
$null = Start-SimRun $plan1
$rA = $script:run
$kA = Get-OpKinds (New-RunBatchOps $rA @(0))
Check (($kA -join ' ') -ceq 'move wait_gantry waitfeed vacuum_on z_down wait_z z_up wait_z hold boundary move feed wait_gantry z_down wait_z vacuum_off z_up wait_z boundary') "(1) a feeder that advances AFTER its pick is not stroked before the pick and is stroked once the gantry has been told to leave for the place point (feed after the place move)"
Check ((Get-WarningCodes) -contains 'advance_after_pick') "(1) the run warns advance_after_pick for it"
$null = Stop-ActiveRun 'test'

# The refusals: each from a fresh world, each says what is wrong and sends nothing.
function Test-ProdRefusal([hashtable]$world, [scriptblock]$planEdit, [string]$problemCode, [string]$what, [string]$partCheck = 'off') {
    New-ProdWorld $world
    $p = New-SimPlan 1 4 4 $false 'production' $partCheck
    if ($null -ne $planEdit) { & $planEdit $p }
    $m = Get-Mark
    $res = Start-Run (ConvertTo-SimPlanObject $p)
    $codes = @()
    if ($null -ne $res.check) { $codes = @(@($res.check.problems) | ForEach-Object { [string]$_.code }) }
    Check (-not [bool]$res.ok -and [string]$res.code -ceq 'run_check_failed' -and $codes -contains $problemCode -and (Get-SinceMark $m) -eq 0 -and -not (Test-RunActive)) ("(1) refused with " + $problemCode + " - " + $what + "; nothing sent (" + (Get-SinceMark $m) + " frames) and no run holds the machine")
}
Test-ProdRefusal @{} $null 'part_check_unavailable' "the part check is on and step 22 has not built it" 'on'
Test-ProdRefusal @{ cycleEdit = { param($c) $c.board.points = @() } } $null 'board_not_touched' "the board plane was never touched"
Test-ProdRefusal @{} { param($p) $p.placements[1].x_mm = 640.0 } 'place_outside_touched_area' "a target far outside the area the touched points span"
Test-ProdRefusal @{} { param($p) $p.placements[2].pkg = 'QFN-64' } 'package_thickness_unknown' "a package the cycle file has no thickness for"
# A package the cycle file lists only by its NOMINAL thickness is accepted and warned about (thickness_nominal); a production plan is not refused for it.
New-ProdWorld @{ cycleEdit = { param($c) $c.packages['0402'].source = 'nominal' } }
$resN = Start-Run (ConvertTo-SimPlanObject (New-ProdPlan 1 4 4))
$wN = @(@($resN.check.warnings) | ForEach-Object { [string]$_.code })
Check ([bool]$resN.ok -and $wN -contains 'thickness_nominal') "(1) a package whose thickness is only the nominal figure is accepted with the warning thickness_nominal (the part check, step 22, is what would catch it)"
$null = Stop-ActiveRun 'test'
New-ProdWorld @{}
$pb = New-ProdPlan 1 4 4
$pb.mode = 'bogus'
$m = Get-Mark
$resB = Start-Run (ConvertTo-SimPlanObject $pb)
$codesB = @(@($resB.check.problems) | ForEach-Object { [string]$_.code })
Check (-not [bool]$resB.ok -and $codesB -contains 'plan_invalid' -and (Get-SinceMark $m) -eq 0) "(1) a plan of a mode the validator does not know (bogus) is refused as plan_invalid: the plan modes are air, pick_to_reject and production, all built"
# A production start needs no reject station (a part is placed, not rejected): the world has one taught, so teach none and start.
New-ProdWorld @{ cycleEdit = { param($c) $c.reject = $null } }
$m = Get-Mark
$res = Start-Run (ConvertTo-SimPlanObject (New-ProdPlan 1 4 4))
Check ([bool]$res.ok -and (Test-RunActive)) "(1) a production start does not need the reject station (it is needed by a pick_to_reject run, and by a recovery that has a part to carry)"
$null = Stop-ActiveRun 'test'

# =====================================================================================================================
# (2) A full production run: 2 boards of 4 parts
# =====================================================================================================================
New-ProdWorld @{}
$plan2 = New-ProdPlan 2 4 4
$planObj2 = ConvertTo-SimPlanObject $plan2
$null = Start-SimRun $plan2
$mark2 = Get-Mark
$ended = Wait-SimRunEnd 6000
$r2 = $script:run
Check ($ended -and [string]$r2.state -ceq 'completed' -and [int]$r2.done -eq 8 -and [int]$r2.total -eq 8 -and [string]$r2.why.code -eq "") "(2) the run completes 8 of 8 ($($script:simTicks) ticks of the model)"
Check ((Get-SimViolations 'drag').Count -eq 0 -and (Get-SimViolations 'crash').Count -eq 0) "(2) 0 drag and 0 crash: no nozzle moved with the gantry while it was down, and none went below the surface"
Check-Clean (@(Get-SimViolations) + @($script:simFaults)) "(2) the monitors saw nothing at all (drag, crash, crush, a part let go too high, a descent off its target, a stroke under a nozzle, a descent before the tape settled, a frame after a stop) and no tick faulted"
$parts2 = Get-SimParts
Check ($parts2.picked -eq 8 -and $parts2.on_board -eq 8 -and $parts2.loose -eq 0 -and $parts2.in_bin -eq 0 -and $parts2.lost -eq 0 -and $parts2.removed -eq 0 -and $parts2.held.Count -eq 0) "(2) the model's truth: 8 parts picked, 8 on the board, none loose, none in the bin, none lost, none held"
$cmp2 = Get-SimBoardAgainstPlan $planObj2 1.0
$why = @()
$worst = 0.0; $worstAng = 0.0; $worstDrop = 0.0; $worstZ = 0.0
foreach ($row in $cmp2.per) {
    if ($row.parts.Count -ne 1) { $why += ($row.ref + " has " + $row.parts.Count + " parts on its pad"); continue }
    $pt = $row.parts[0]
    $e = [Math]::Max([Math]::Abs([double]$row.err.dx), [Math]::Abs([double]$row.err.dy))
    if ($e -gt $worst) { $worst = $e }
    $ag = Get-SimAngleGap ([double]$pt.angle) ([double]$row.rot_deg)
    if ($ag -gt $worstAng) { $worstAng = $ag }
    $dd = [Math]::Abs([double]$pt.drop_mm + [MachineSim]::PressMm)
    if ($dd -gt $worstDrop) { $worstDrop = $dd }
    $zz = [Math]::Abs([double]$pt.z - (Get-ExpectedPlaceMm ($planObj2.placements | Where-Object { [int]$_.idx -eq [int]$row.idx } | Select-Object -First 1)))
    if ($zz -gt $worstZ) { $worstZ = $zz }
    if ($pt.dropped) { $why += ($row.ref + " was dropped") }
}
if ($cmp2.strays.Count -gt 0) { $why += ($cmp2.strays.Count + " parts lie off every target") }
Check-Clean $why "(2) every placement has exactly one part on its pad and none lies anywhere else"
Check ($worst -le 0.01) ("(2) with the true offsets equal to the calibrated ones every part lies within 0.01 mm of its target (worst " + (Format-Ms $worst) + " mm)")
Check ($worstAng -le 0.03) ("(2) every part lies within 0.03 degrees of its angle (worst " + (Format-Ms $worstAng) + "): R turned by the pocket-to-part difference and the step rounding is that small")
Check ($worstDrop -le 0.02 -and $worstZ -le 0.006) ("(2) every part was let go on the surface, pressed by the 0.1 mm press (worst deviation of the drop " + (Format-Ms $worstDrop) + " mm, of the depth from the surface's own " + (Format-Ms $worstZ) + " mm)")
# The frames of each nozzle: vacuum on, down to the pick depth, up, down to the place depth, vacuum off, up - once per board.
$why = @()
$pickStepsOf = @{}
foreach ($n in 1..4) {
    $w = @(Get-NozzleWords $n $mark2)
    if ($w.Count -ne 12) { $why += ("nozzle " + $n + " has " + $w.Count + " frames, not 12: " + ($w -join ' ')); continue }
    for ($c = 0; $c -lt 2; $c++) {
        $b = 6 * $c
        $idx = 4 * $c + ($n - 1)
        $pl = $planObj2.placements | Where-Object { [int]$_.idx -eq $idx } | Select-Object -First 1
        $wantPlace = [int][Math]::Round((Get-ExpectedPlaceMm $pl) * 100.0)
        $okSeq = ($w[$b] -ceq 'vac:k' -and $w[$b + 1] -cmatch '^down:\d+$' -and $w[$b + 2] -ceq ('up:' + ($w[$b + 1] -replace '^down:', '')) -and $w[$b + 3] -cmatch '^down:\d+$' -and $w[$b + 4] -ceq 'vac:q' -and $w[$b + 5] -ceq ('up:' + ($w[$b + 3] -replace '^down:', '')))
        if (-not $okSeq) { $why += ("nozzle " + $n + " board " + ($c + 1) + ": " + (($w[$b..($b + 5)]) -join ' ')); continue }
        $gotPlace = [int]($w[$b + 3] -replace '^down:', '')
        if ([Math]::Abs($gotPlace - $wantPlace) -gt 1) { $why += ("nozzle " + $n + " board " + ($c + 1) + " went down " + $gotPlace + " steps to place, the surface asks " + $wantPlace) }
    }
}
Check-Clean $why "(2) the frames of every nozzle are vacuum on, down, up, down, vacuum off, up, twice: the vacuum opens before the pick's Z goes down, closes only at the place depth, and the place depth is the surface's"
# One nozzle at a time: the frames of one placement all fall before the next placement's.
$why = @()
$lastOf = @{}; $firstOf = @{}
for ($i = 0; $i -lt 8; $i++) {
    $n = ($i % 4) + 1
    $tw = @(Get-NozzleTimed $n $mark2)
    $c = [int][Math]::Floor($i / 4)
    $seg = @($tw[(6 * $c)..(6 * $c + 5)])
    $firstOf[$i] = [int]$seg[0].i; $lastOf[$i] = [int]$seg[5].i
}
for ($i = 0; $i -lt 7; $i++) { if ($lastOf[$i] -ge $firstOf[$i + 1]) { $why += ("placement " + $i + " ends at timeline " + $lastOf[$i] + ", placement " + ($i + 1) + " starts at " + $firstOf[$i + 1]) } }
Check-Clean $why "(2) one nozzle at a time: every frame of a placement is sent before the first frame of the next"
# R: turned as the gantry is told to go to the place point, turned back when the nozzle is up again.
$why = @()
$wantR = @{ 1 = @(); 2 = @(1600, -1600, 1600, -1600); 3 = @(3200, -3200, 3200, -3200); 4 = @(3200, -3200, 3200, -3200) }
$moves = @(Get-SimEvents 'zmc' '^MOVE\(' $mark2)
foreach ($n in 1..4) {
    $rf = @(Get-NozzleRFrames $n $mark2)
    if (($rf | ForEach-Object { $_.steps }) -join ',' -cne ($wantR[$n] -join ',')) { $why += ("nozzle " + $n + "'s R frames are [" + (($rf | ForEach-Object { $_.steps }) -join ',') + "], not [" + ($wantR[$n] -join ',') + "]"); continue }
    $tw = @(Get-NozzleTimed $n $mark2)
    for ($c = 0; $c -lt 2 -and $rf.Count -gt 0; $c++) {
        $upPick = $tw[6 * $c + 2]; $downPlace = $tw[6 * $c + 3]; $upPlace = $tw[6 * $c + 5]
        $turn = $rf[2 * $c]; $back = $rf[2 * $c + 1]
        $mv = $moves | Where-Object { [int]$_.i -gt [int]$upPick.i } | Select-Object -First 1
        if (-not ($upPick.i -lt $turn.i -and $null -ne $mv -and $turn.i -lt $mv.i -and $mv.i -lt $downPlace.i)) { $why += ("nozzle " + $n + " board " + ($c + 1) + ": the R turn is not between the pick's Z up and the gantry's move to the place point") }
        $thisIdx = 4 * $c + ($n - 1)
        $nextFirst = $(if ($thisIdx -lt 7) { [int]$firstOf[$thisIdx + 1] } else { [int]::MaxValue })
        if (-not ($upPlace.i -lt $back.i -and $back.i -lt $nextFirst)) { $why += ("nozzle " + $n + " board " + ($c + 1) + ": R was not turned back after the place's Z was up and before the next placement started") }
    }
}
Check-Clean $why "(2) R is turned by the pocket-to-part angle (90, 180, 180 degrees = 1600, 3200, 3200 steps) after the pick's Z is up and BEFORE the gantry's move to the place point, and back after the place's Z is up"
Check ((Get-SimNetR) -eq 0 -and @($r2.r_open.Keys).Count -eq 0 -and (@(1..4 | Where-Object { [int]$script:machineState.r_steps["r_$_"] -ne 0 }).Count -eq 0)) "(2) net R is zero on the model's lifts, in the run and in the server's count"
Check ([MachineSim]::BlowOpens -eq 0 -and @(Get-SimEvents 'head' '^00(1[3-9]|2[0-4])[kq]$' $mark2).Count -eq 0) "(2) no blow frame was sent (defaults: no blow at place)"
Check ([MachineSim]::PumpFrames -eq 0 -and [MachineSim]::Forbidden.Count -eq 0) "(2) the pump was never switched and none of the vendor's cycle-start frames was sent"
Check ((Get-SimValvesOpen).Count -eq 0 -and [MachineSim]::NozzlesBelow(0.5) -eq 0 -and @([MachineSim]::LeftOn()).Count -eq 0) "(2) at the end every vacuum valve is closed, every lift is up and no feeder is left energised"
# The journal.
$places2 = @(Get-Journal 'cycle.place')
$why = @()
if ($places2.Count -ne 8) { $why += ("cycle.place was written " + $places2.Count + " times, not 8") }
$byIdx = @{}
foreach ($e in $places2) { $byIdx[[int]$e.data.idx] = $e }
for ($i = 0; $i -lt 8; $i++) {
    if (-not $byIdx.ContainsKey($i)) { $why += ("no cycle.place for placement " + $i); continue }
    $d = $byIdx[$i].data
    $pl = $planObj2.placements | Where-Object { [int]$_.idx -eq $i } | Select-Object -First 1
    $fd = $script:simWorld.feeders.feeders[[string][int]$pl.feeder]
    $pg = Get-ExpectedGantry $pl
    $kg = Get-ExpectedGantry @{ nozzle = [int]$pl.nozzle; x_mm = [double]$fd.x_mm; y_mm = [double]$fd.y_mm }
    $steps = 0; if ($i % 4 -ge 1) { $steps = $(if (($i % 4) -eq 1) { 1600 } else { 3200 }) }
    if ([string]$d.outcome -cne 'placed_unchecked') { $why += ("placement " + $i + " outcome " + $d.outcome) }
    if ([string]$d.part_check -cne 'off') { $why += ("placement " + $i + " part_check " + $d.part_check) }
    if ([string]$d.run_uid -cne [string]$plan2.run_uid -or [string]$d.ref -cne [string]$pl.ref -or [int]$d.board_k -ne [int]$pl.board_k -or [int]$d.nozzle -ne [int]$pl.nozzle -or [int]$d.feeder -ne [int]$pl.feeder) { $why += ("placement " + $i + " identity: " + ($d | ConvertTo-Json -Compress -Depth 3)) }
    if ([int]$d.attempt -ne 1 -or -not [bool]$d.picked -or [string]$d.mode -cne 'production' -or [int]$d.done -ne ($i + 1) -or [int]$d.total -ne 8) { $why += ("placement " + $i + " attempt/picked/mode/done/total") }
    if ([Math]::Abs([double]$d.place_g.x_mm - $pg.x) -gt 0.0005 -or [Math]::Abs([double]$d.place_g.y_mm - $pg.y) -gt 0.0005) { $why += ("placement " + $i + " place_g " + (Format-Ms $d.place_g.x_mm) + "," + (Format-Ms $d.place_g.y_mm) + " is not " + (Format-Ms $pg.x) + "," + (Format-Ms $pg.y)) }
    if ([Math]::Abs([double]$d.pick_g.x_mm - $kg.x) -gt 0.0005 -or [Math]::Abs([double]$d.pick_g.y_mm - $kg.y) -gt 0.0005) { $why += ("placement " + $i + " pick_g " + (Format-Ms $d.pick_g.x_mm) + "," + (Format-Ms $d.pick_g.y_mm) + " is not " + (Format-Ms $kg.x) + "," + (Format-Ms $kg.y)) }
    if ([Math]::Abs([double]$d.z_mm - (Get-ExpectedPlaceMm $pl)) -gt 0.006) { $why += ("placement " + $i + " z_mm " + (Format-Ms $d.z_mm)) }
    if ([int]$d.r_steps -ne $steps) { $why += ("placement " + $i + " r_steps " + $d.r_steps + ", not " + $steps) }
}
Check-Clean $why "(2) cycle.place is written once per placement, with run_uid, board_k, ref, attempt 1, nozzle, feeder, the pick and place gantry points (T - top_link - off_n), the Z in mm, the R steps open, part_check 'off' and the outcome 'placed_unchecked'"
Check (@(Get-Journal 'cycle.reject').Count -eq 0 -and @(Get-Journal 'run.start').Count -eq 1 -and [string](Get-Journal 'run.start')[0].data.kind -ceq 'production' -and [string](Get-Journal 'run.start')[0].data.mode -ceq 'production' -and [int](Get-Journal 'run.start')[0].data.placements -eq 8 -and [int](Get-Journal 'run.start')[0].data.batches -eq 2) "(2) run.start names the mode and the kind (production), 8 placements and 2 batches; no part was rejected"
$ends2 = @(Get-Journal 'run.end')
Check ($ends2.Count -eq 1 -and [string]$ends2[0].data.end_state -ceq 'completed' -and [int]$ends2[0].data.done -eq 8 -and @($ends2[0].data.held).Count -eq 0 -and @($ends2[0].data.r_open).Count -eq 0) "(2) run.end says completed, 8 of 8, nothing held and no R left turned"
# The checkpoint and the status.
$f2 = Read-SimRunState
Check ($null -ne $f2 -and [string]$f2.state -ceq 'completed' -and [int]$f2.done -eq 8 -and [string]$f2.placed -ceq '0-7' -and [string]$f2.releasing -ceq '' -and @($f2.held).Count -eq 0 -and [bool]$f2.ledger -and [int]$f2.counts.placed -eq 8 -and [int]$f2.counts.unchecked -eq 8 -and [int]$f2.counts.rejected -eq 0 -and [int]$f2.counts.lost -eq 0 -and [int]$f2.counts.removed -eq 0 -and [int]$f2.counts.uncertain -eq 0) "(2) run-state.json says completed, placed 0-7, nothing releasing or held, 8 placed of which 8 unchecked, none rejected, lost, removed or uncertain"
$att = @(); foreach ($pp in $f2.attempts.PSObject.Properties) { $att += [int]$pp.Value }
Check ($att.Count -eq 8 -and @($att | Where-Object { $_ -ne 1 }).Count -eq 0 -and [string]$f2.datum_source -ceq 'switch_home' -and [string]$f2.files0.cycle -ne '' -and [string]$f2.files0.feeders -ne '' -and [string]$f2.files0.calibration -ne '') "(2) the checkpoint carries one attempt per placement, the datum's source and the three data files' hashes (a recovery compares them)"
$st2 = Get-RunStatus
Check ([int]$st2.counts.placed -eq 8 -and [int]$st2.counts.unchecked -eq 8 -and @($st2.released).Count -eq 0 -and @($st2.held).Count -eq 0 -and -not [bool]$st2.resumable -and ((Get-WarningCodes) -contains 'part_check_off')) "(2) the status counts 8 placed and 8 unchecked, nothing released, nothing held, is not resumable (it completed), and carries the part_check_off warning"
# The production record and the counters.
$log2 = @(Get-ProdLog)
$pc2 = Get-ProdCounters
Check ($log2.Count -eq 1 -and [string]$log2[0].kind -ceq 'production' -and [string]$log2[0].mode -ceq 'production' -and [string]$log2[0].run_uid -ceq [string]$plan2.run_uid -and [int]$log2[0].boards -eq 2 -and [int]$log2[0].placements -eq 8 -and [int]$log2[0].unchecked -eq 8 -and [int]$log2[0].rejected -eq 0 -and [int]$log2[0].lost -eq 0 -and [int]$log2[0].removed -eq 0 -and [int]$log2[0].uncertain -eq 0 -and [bool]$log2[0].clean -and -not [bool]$log2[0].resumed -and [string]$log2[0].part_check -ceq 'off' -and [double]$log2[0].active_s -gt 0 -and [double]$log2[0].motion_s -gt 0) "(2) at the end the server wrote ONE production record: kind production, the run_uid, 2 boards, 8 placements, 8 unchecked, 0 rejected, lost, removed and uncertain, the duration, clean"
Check ($null -ne $pc2 -and [int]$pc2.production.boards -eq 2 -and [int]$pc2.production.panels -eq 1 -and [int]$pc2.production.placements -eq 8 -and [int]$pc2.route_test.boards -eq 0) "(2) the counters count it as production: 2 boards, 1 panel, 8 placements, and the route-test counter is untouched"
$cycleAfter = [System.IO.File]::ReadAllText($script:cycleFile) | ConvertFrom-Json
$fr = @(Get-Journal 'config.changed' | Where-Object { [string]$_.data.what -ceq 'first_run_done' })
Check ([bool]$cycleAfter.first_run_done.production -and -not [bool]$cycleAfter.first_run_done.air -and -not [bool]$cycleAfter.first_run_done.pick_to_reject -and $fr.Count -eq 1 -and [string]$fr[0].data.mode -ceq 'production') "(2) a completed first production run records first_run_done.production once (the page then stops asking for a hand on the E-stop for this mode), and only for this mode"

# =====================================================================================================================
# (3) True offsets that are not the calibrated ones: the placement error IS the offset error
# =====================================================================================================================
$errs = @{ 1 = @(0.05, -0.03); 2 = @(-0.04, 0.02); 3 = @(0.08, 0.06); 4 = @(0.0, -0.07) }
New-ProdWorld @{ trueOffErr = $errs }
$plan3 = New-ProdPlan 1 4 4
$null = Start-SimRun $plan3
$ended = Wait-SimRunEnd 4000
$cmp3 = Get-SimBoardAgainstPlan (ConvertTo-SimPlanObject $plan3) 1.0
$why = @()
foreach ($row in $cmp3.per) {
    if ($row.parts.Count -ne 1) { $why += ($row.ref + " has " + $row.parts.Count + " parts"); continue }
    $want = $errs[[int]$row.nozzle]
    if ([Math]::Abs([double]$row.err.dx - $want[0]) -gt 0.0005 -or [Math]::Abs([double]$row.err.dy - $want[1]) -gt 0.0005) { $why += ($row.ref + " (nozzle " + $row.nozzle + ") is off by " + (Format-Ms $row.err.dx) + ", " + (Format-Ms $row.err.dy) + " mm, the offset error is " + $want[0] + ", " + $want[1]) }
}
Check-Clean $why "(3) with the true offsets 0.05 to 0.1 mm away from the calibrated ones, each part lies off its target by exactly its nozzle's offset error (within 0.0005 mm): the executor places where the CALIBRATION says, and nothing closes the difference but the part check (step 22)"
$st3 = Get-RunStatus
Check ($ended -and [string]$script:run.state -ceq 'completed' -and [int]$st3.counts.placed -eq 4 -and [int]$st3.counts.unchecked -eq 4 -and (Get-SimViolations).Count -eq 0) "(3) the run cannot see it: it completes 4 of 4, all four counted placed and UNCHECKED, and no monitor fires (the errors are within the pad)"
$d3 = @(Get-Journal 'cycle.place' | ForEach-Object { [string]$_.data.outcome })
Check ($d3.Count -eq 4 -and @($d3 | Where-Object { $_ -cne 'placed_unchecked' }).Count -eq 0) "(3) every one is journalled placed_unchecked, never placed: the word says nobody looked"

# =====================================================================================================================
# (4) The model's monitors fire when they should and stay quiet when they should
# =====================================================================================================================
function Invoke-ProdQuick([hashtable]$world, [int]$boards = 1, [int]$parts = 4) {
    New-ProdWorld $world
    $null = Start-SimRun (New-ProdPlan $boards $parts $parts)
    $ok = Wait-SimRunEnd 4000
    return @{ ended = $ok; state = [string]$script:run.state; done = [int]$script:run.done; viol = @(Get-SimViolations); board = @(Get-SimBoardParts) }
}
$q1 = Invoke-ProdQuick @{ thickErr = @{ '0402' = 0.3 } }
Check ($q1.state -ceq 'completed' -and @($q1.viol | Where-Object { $_ -match '^part_crush' }).Count -ge 1 -and @($q1.viol | Where-Object { $_ -notmatch '^part_crush' }).Count -eq 0) "(4) a 0402 that is 0.3 mm thicker than the cycle file says is pressed too hard: part_crush fires (and nothing else does); the run itself cannot know"
$q2 = Invoke-ProdQuick @{ thickErr = @{ '0805' = -0.5 } }
Check ($q2.state -ceq 'completed' -and @($q2.viol | Where-Object { $_ -match '^part_dropped_high' }).Count -ge 1 -and @($q2.board | Where-Object { $_.dropped }).Count -eq 1 -and @($q2.viol | Where-Object { $_ -notmatch '^part_dropped_high' }).Count -eq 0) "(4) a 0805 that is 0.5 mm thinner than the cycle file says is let go 0.4 mm above the board: part_dropped_high fires and the part is marked dropped"
$q3 = Invoke-ProdQuick @{ thickErr = @{ '0402' = 0.04; '0603' = -0.04; '0805' = 0.03 } }
Check ($q3.state -ceq 'completed' -and $q3.viol.Count -eq 0 -and @($q3.board | Where-Object { $_.dropped }).Count -eq 0) "(4) thickness errors of 0.03 to 0.04 mm are inside the press slack and the drop tolerance: neither monitor fires, so the two above are the thresholds firing, not noise"
$q4 = Invoke-ProdQuick @{ trueZ = @(100.0, 20.0) }
Check ($q4.state -ceq 'completed' -and $q4.viol.Count -eq 0 -and $q4.board.Count -eq 4) "(4) a lift exactly as slow as the Z timing model the run waits for (100 ms + 20 ms/mm, no margin) still picks and places all 4: the run waits the model's time and never less"
$q5 = Invoke-ProdQuick @{ trueZ = @(60.0, 30.0) }
Check ($q5.state -ceq 'completed' -and $q5.done -eq 4 -and $q5.board.Count -eq 0 -and $q5.viol.Count -eq 0) "(4) a lift SLOWER than the model (60 ms + 30 ms/mm: the Z is a belief, the head board reports no height) is raised before it reached the part: nothing is picked, nothing is on the board, no monitor fires, and the run still counts 4 of 4 placed and unchecked - the residual the part check and a measured Z timing exist for"

# =====================================================================================================================
# (5) An empty tape: the run says 'placed_unchecked', the board has no part
# =====================================================================================================================
New-ProdWorld @{ emptyFeeders = @(3) }
$plan5 = New-ProdPlan 1 4 4
$null = Start-SimRun $plan5
$ended = Wait-SimRunEnd 4000
$cmp5 = Get-SimBoardAgainstPlan (ConvertTo-SimPlanObject $plan5) 1.0
$counts5 = @($cmp5.per | ForEach-Object { $_.parts.Count })
$parts5 = Get-SimParts
$st5 = Get-RunStatus
Check ($ended -and [string]$script:run.state -ceq 'completed' -and [int]$st5.done -eq 4 -and ($counts5 -join ',') -ceq '0,0,1,1' -and $parts5.picked -eq 2 -and $parts5.on_board -eq 2) "(5) feeder 3's tape is empty: nozzles 1 and 2 pick nothing and their pads stay empty, and the run completes 4 of 4 all the same ($($counts5 -join ',') parts on the four pads)"
Check ([int]$st5.counts.placed -eq 4 -and [int]$st5.counts.unchecked -eq 4 -and @(Get-Journal 'cycle.place' | Where-Object { [string]$_.data.outcome -ceq 'placed_unchecked' }).Count -eq 4 -and (Get-WarningCodes) -contains 'part_check_off') "(5) it counts all 4 placed, 4 UNCHECKED, journals 4 placed_unchecked, and carries the part_check_off warning the page words: with the part check off the machine cannot know a pad is empty"
Check ((Get-SimViolations).Count -eq 0 -and (Get-SimValvesOpen).Count -eq 0) "(5) nothing else is wrong: no monitor fired and every vacuum is closed at the end"

# =====================================================================================================================
# (6) The blow and the dwell: the order of the frames, and the Z waits for both
# =====================================================================================================================
function Get-Gap($tw, [string]$from, [string]$to, [int]$nth = 0) {
    $a = @($tw | Where-Object { $_.w -ceq $from })
    $b = @($tw | Where-Object { $_.w -ceq $to -and $_.i -gt $a[$nth].i })
    if ($a.Count -le $nth -or $b.Count -eq 0) { return $null }
    return ([double]$b[0].at - [double]$a[$nth].at)
}
New-ProdWorld @{}
$null = Start-SimRun (New-ProdPlan 1 2 2)
$null = Wait-SimRunEnd 4000
$tw0 = @(Get-NozzleTimed 1)
$gap0 = Get-Gap $tw0 'vac:q' 'up:' 0
$upQ = @($tw0 | Where-Object { $_.w -cmatch '^up:' })
$vq = @($tw0 | Where-Object { $_.w -ceq 'vac:q' })
$gap0 = [double]$upQ[1].at - [double]$vq[0].at
Check ($tw0.Count -eq 6 -and $gap0 -ge 0.0 -and $gap0 -lt 150.0) ("(6) with no dwell (0 ms, as the vendor has it) the Z comes up within " + (Format-Ms $gap0) + " ms of the vacuum closing: no settle delay is inherited or invented")
New-ProdWorld @{ cycleEdit = { param($c) $c.dwell.place_ms = 150 } }
$null = Start-SimRun (New-ProdPlan 1 2 2)
$null = Wait-SimRunEnd 4000
$tw1 = @(Get-NozzleTimed 1)
$upQ1 = @($tw1 | Where-Object { $_.w -cmatch '^up:' })
$vq1 = @($tw1 | Where-Object { $_.w -ceq 'vac:q' })
$gap1 = [double]$upQ1[1].at - [double]$vq1[0].at
Check ($tw1.Count -eq 6 -and $gap1 -ge 150.0 -and (Get-SimViolations).Count -eq 0 -and [string]$script:run.state -ceq 'completed') ("(6) with cycle.json dwell.place_ms = 150 the Z comes up " + (Format-Ms $gap1) + " ms after the vacuum closed (at least 150), and the run is clean")
$script:blowFactsOn = $true
New-ProdWorld @{}
$null = Start-SimRun (New-ProdPlan 1 4 4)
$null = Wait-SimRunEnd 4000
$script:blowFactsOn = $false
$why = @()
foreach ($n in 1..4) {
    $w = @(Get-NozzleWords $n)
    $want = 'vac:k down up down vac:q blow:k blow:q up'
    $norm = (($w | ForEach-Object { $_ -replace ':\d+$', '' -replace '^(vac|blow)$', '$1' }) -join ' ')
    $norm = (($w | ForEach-Object { if ($_ -cmatch '^(down|up):') { $_ -replace ':\d+$', '' } else { $_ } }) -join ' ')
    if ($norm -cne $want) { $why += ("nozzle " + $n + ": " + $norm) }
}
Check-Clean $why "(6) with a blow (enabled through the plan facts: the server will not read blow.enabled from the file) each nozzle's frames are vacuum on, down, up, down, vacuum off, blow k, blow q, up: the vendor's pair after the vacuum, and the Z up last"
$tb = @(Get-NozzleTimed 1)
$bk = @($tb | Where-Object { $_.w -ceq 'blow:k' })[0]
$bq = @($tb | Where-Object { $_.w -ceq 'blow:q' })[0]
$ub = @($tb | Where-Object { $_.w -cmatch '^up:' })[1]
Check ($null -ne $bk -and $null -ne $bq -and ([double]$bq.at - [double]$bk.at) -ge 119.0 -and [double]$ub.at -ge [double]$bq.at) ("(6) the blow lasts at least its 120 ms (" + (Format-Ms ([double]$bq.at - [double]$bk.at)) + " ms between its two frames) and the Z up is sent after the blow valve closed: the Z waits for the blow")
Check ([MachineSim]::BlowOpens -eq 4 -and @(13..24 | Where-Object { [MachineSim]::Valve[$_] }).Count -eq 0 -and (Get-SimViolations).Count -eq 0 -and [MachineSim]::Forbidden.Count -eq 0) "(6) four blow pairs were opened and closed (one per placement), no blow valve is left open, nothing is forbidden"

# =====================================================================================================================
# (7) The ledger in the checkpoint: held, releasing BEFORE the vacuum-off frame, placed after it
# =====================================================================================================================
function Get-FileHeld($f) { return @(@($f.held) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.nozzle + ':' + [string]$_.state + ':' + [string]$_.at }) }
New-ProdWorld @{}
$script:opLog = New-Object System.Collections.ArrayList
$script:headLog = New-Object System.Collections.ArrayList
$script:runOpHook = {
    param($r, $op)
    $k = [string]$op.k
    if ($k -ceq 'vacuum_on' -or $k -ceq 'hold' -or $k -ceq 'vacuum_off' -or ($k -ceq 'z_down' -and [bool]$op.at_place)) {
        $f = Read-SimRunState
        [void]$script:opLog.Add(@{ k = $k; label = [string]$op.label; n = [int]$op.n; idx = [int]$op.idx; held = (Get-FileHeld $f); releasing = [string]$f.releasing; placed = [string]$f.placed; done = [int]$f.done; memHeld = $(if ($r.held.ContainsKey([int]$op.n)) { [string]$r.held[[int]$op.n].state + ':' + [string]$r.held[[int]$op.n].at } else { '' }); memPl = $(if ($r.pl.ContainsKey([int]$op.idx)) { [string]$r.pl[[int]$op.idx] } else { '' }) })
    }
}
$script:simHeadHook = {
    param($cmd)
    if ($cmd -cmatch '^00(\d+)([kq])$' -and [int]$Matches[1] -le 12) {
        $n = [int]$Matches[1]; $w = [string]$Matches[2]
        $f = Read-SimRunState
        $r = $script:run
        [void]$script:headLog.Add(@{ n = $n; w = $w; fileReleasing = [string]$f.releasing; filePlaced = [string]$f.placed; fileHeld = (Get-FileHeld $f); memHeld = $(if ($r.held.ContainsKey($n)) { [string]$r.held[$n].state + ':' + [string]$r.held[$n].at } else { '' }); memPl = $(if ($r.pl.ContainsKey($n - 1)) { [string]$r.pl[$n - 1] } else { '' }) })
    }
}
$null = Start-SimRun (New-ProdPlan 1 2 2)
$null = Wait-SimRunEnd 4000
$script:runOpHook = $null; $script:simHeadHook = $null
$ks = @($script:headLog | Where-Object { $_.w -ceq 'k' })
$qs = @($script:headLog | Where-Object { $_.w -ceq 'q' })
$why = @()
if ($ks.Count -ne 2 -or $qs.Count -ne 2) { $why += ("expected 2 vacuum-on and 2 vacuum-off frames, saw " + $ks.Count + " and " + $qs.Count) }
foreach ($k in $ks) { if ($k.memHeld -cne 'picking:feeder' -or $k.memPl -cne 'held') { $why += ("vacuum on for nozzle " + $k.n + ": at the frame the run holds '" + $k.memHeld + "' and the ledger '" + $k.memPl + "', not picking:feeder and held") } }
foreach ($q in $qs) {
    if ($q.fileReleasing -cne [string]($q.n - 1)) { $why += ("vacuum off for nozzle " + $q.n + ": the checkpoint on disk says releasing '" + $q.fileReleasing + "' when the frame was about to leave, not '" + ($q.n - 1) + "'") }
    if (@(@($q.filePlaced -split ',') | Where-Object { $_ -ceq [string]($q.n - 1) }).Count -ne 0) { $why += ("vacuum off for nozzle " + $q.n + ": the checkpoint already said placed") }
    if ($q.fileHeld -cnotcontains ([string]$q.n + ':held:place')) { $why += ("vacuum off for nozzle " + $q.n + ": the checkpoint says held [" + ($q.fileHeld -join ' ') + "], not " + $q.n + ":held:place") }
}
Check-Clean $why "(7) write-ahead: at the moment each vacuum-on frame leaves, the run holds the nozzle as 'picking' at the feeder and the ledger says held; at the moment each vacuum-off frame is about to leave, run-state.json ON DISK already says releasing for that placement, not yet placed, and the nozzle held at the place point"
$ol = @($script:opLog)
$pick0 = @($ol | Where-Object { $_.n -eq 1 })
$why = @()
$s = @($pick0 | Where-Object { $_.k -ceq 'vacuum_on' })[0]
if ($null -eq $s -or ($s.held -join ' ') -cne '1:picking:feeder') { $why += ("after vacuum_on the file holds [" + $(if ($null -ne $s) { $s.held -join ' ' } else { '-' }) + "]") }
$s = @($pick0 | Where-Object { $_.k -ceq 'hold' })[0]
if ($null -eq $s -or ($s.held -join ' ') -cne '1:held:carry') { $why += ("after hold the file holds [" + $(if ($null -ne $s) { $s.held -join ' ' } else { '-' }) + "]") }
$s = @($pick0 | Where-Object { $_.k -ceq 'z_down' })[0]
if ($null -eq $s -or ($s.held -join ' ') -cne '1:held:place' -or $s.memHeld -cne 'held:place') { $why += ("after the place Z down the file holds [" + $(if ($null -ne $s) { $s.held -join ' ' } else { '-' }) + "]") }
$s = @($pick0 | Where-Object { $_.k -ceq 'vacuum_off' })[0]
if ($null -eq $s -or $s.placed -cne '0' -or $s.releasing -cne '' -or $s.held.Count -ne 0 -or [int]$s.done -ne 1) { $why += ("after vacuum_off the file says placed '" + $(if ($null -ne $s) { $s.placed } else { '-' }) + "' releasing '" + $(if ($null -ne $s) { $s.releasing } else { '-' }) + "' done " + $(if ($null -ne $s) { $s.done } else { '-' })) }
Check-Clean $why "(7) the checkpoint follows the part: after vacuum_on '1:picking:feeder', after hold '1:held:carry', once the nozzle is told to go down at the place point '1:held:place', and after the vacuum-off frame left: placed 0, nothing releasing, nothing held, done 1 - each on disk at the moment the op completed"

# =====================================================================================================================
# (8) A head reset with a part held: head_reset_keeps_held false sends 00<n>q to every nozzle, true skips the held ones
# =====================================================================================================================
$script:keepsVal = $false
$script:extraEdit = $null
function New-KeepsWorld([bool]$keeps, [hashtable]$o = @{}) {
    $script:keepsVal = $keeps
    $script:extraEdit = $null
    if ($o.ContainsKey('cycleEdit')) { $script:extraEdit = $o['cycleEdit'] }
    $o['cycleEdit'] = { param($c) $c.head_reset_keeps_held = $script:keepsVal; if ($null -ne $script:extraEdit) { & $script:extraEdit $c } }
    New-ProdWorld $o
}
# A world, a plan started, and a STOP by the second door raised after the first op for which $cond is true; waits for the stop to take hold and
# the model to settle for 3 s. Returns whether the run is 'stopped' and the stop was raised.
function Start-StoppedProd([bool]$keeps, [hashtable]$world, $plan, [scriptblock]$cond) {
    New-KeepsWorld $keeps $world
    $null = Start-SimRun $plan
    $script:stopCond = $cond
    $script:stopFired = $false
    $script:runOpHook = { param($r, $op) if (-not $script:stopFired -and (& $script:stopCond $r $op)) { $script:stopFired = $true; Invoke-SimDoorStop 'test' | Out-Null } }
    $ok = Wait-SimRunEnd 3000
    $script:runOpHook = $null
    Advance-Sim 3000
    return ($ok -and $script:stopFired -and [string]$script:run.state -ceq 'stopped')
}
$afterHold0 = { param($r, $op) [string]$op.k -ceq 'hold' -and [int]$op.idx -eq 0 }
function Get-QSent([int]$from) { return @(Get-SimEvents 'head' '^00([1-9]|1[0-2])q$' $from | ForEach-Object { [int](([string]$_.text) -replace '^00(\d+)q$', '$1') }) }

$okA = Start-StoppedProd $false @{} (New-ProdPlan 1 2 2) $afterHold0
$stA = Get-RunStatus
Check ($okA -and (Get-HeldNozzles) -join ',' -ceq '1' -and (Get-SimParts).held -join ',' -ceq '1' -and [MachineSim]::Valve[1] -and [bool]$stA.resumable -and [int]$stA.done -eq 0 -and (@(Get-ProdLog)).Count -eq 0) "(8) a STOP after the first pick leaves nozzle 1 holding its part (run, model and valve agree), the run resumable, nothing placed, and NO production record (a stopped run adds nothing to the counters)"
$markA = Get-Mark
$hiA = Invoke-SimReset
$sentA = @(Get-QSent $markA)
$allN = @(1..[int]$script:headCfg.nozzle_count)
Check ((($sentA | Sort-Object) -join ',') -ceq ($allN -join ',')) ("(8) head_reset_keeps_held = false (the default): the reset sends 00<n>q to EVERY nozzle, the held one included (nozzles " + ($sentA -join ',') + "), so the confirm the page shows before it - a held part falls where the head stands - is true")
$rA = $script:run
$relA = @(Get-RunReleasedList $rA)
Check (@(Get-HeldNozzles).Count -eq 0 -and $relA.Count -eq 1 -and [int]$relA[0].nozzle -eq 1 -and [string]$relA[0].outcome -ceq 'lost' -and [string]$relA[0].how -ceq 'reset' -and [int](Get-RunCounts $rA).lost -eq 1 -and -not $rA.pl.ContainsKey(0)) "(8) the run is told at once: nozzle 1 left the held list, the part is counted lost (released by a reset, at the pick point: not the place point), and placement 0 is pending again"
Check ((Get-SimParts).lost -eq 1 -and (Get-SimParts).held.Count -eq 0 -and -not [MachineSim]::Valve[1] -and @(Get-SimViolations | Where-Object { $_ -match '^part_dropped_off_bin' }).Count -eq 1 -and -not ([string]$hiA.msg -match 'left OPEN')) "(8) the model agrees: the part fell where the head stood (one part lost, which the monitor names), the vacuum is closed, and the reset's message does not say any vacuum was left open"
$fA = Read-SimRunState
Check ([int]$fA.counts.lost -eq 1 -and @($fA.held).Count -eq 0 -and @($fA.released).Count -eq 1 -and [string]$fA.released[0].outcome -ceq 'lost') "(8) run-state.json says the same (lost 1, nothing held, one part released as lost)"
$rj = @(Get-Journal 'cycle.reject')
Check ($rj.Count -eq 1 -and [string]$rj[0].data.outcome -ceq 'lost' -and [string]$rj[0].data.how -ceq 'reset' -and [int]$rj[0].data.nozzle -eq 1) "(8) one cycle.reject event: outcome lost, how reset, nozzle 1"

$okB = Start-StoppedProd $true @{} (New-ProdPlan 1 2 2) $afterHold0
Check ($okB -and (@(Get-HeadResetKeptNozzles) -join ',') -ceq '1') "(8) with head_reset_keeps_held = true Get-HeadResetKeptNozzles names nozzle 1: a stopped run holds a part on it and its vacuum is believed open"
$markB = Get-Mark
$hiB = Invoke-SimReset
$sentB = @(Get-QSent $markB)
Check ((($sentB | Sort-Object) -join ',') -ceq ((2..[int]$script:headCfg.nozzle_count) -join ',')) ("(8) head_reset_keeps_held = true: the reset sends 00<n>q to every nozzle EXCEPT the held one (" + ($sentB -join ',') + "; no 001q)")
Check ((Get-HeldNozzles) -join ',' -ceq '1' -and (Get-SimParts).held -join ',' -ceq '1' -and [MachineSim]::Valve[1] -and (Test-RunVacuumBelievedOpen 1) -and @(Get-RunReleasedList $script:run).Count -eq 0 -and [int](Get-RunCounts $script:run).lost -eq 0 -and [string]$hiB.msg -match 'left OPEN') "(8) the part is still held: the run, the model and the valve belief all say so, nothing was released, and the reset's message says the vacuum of nozzle 1 was left OPEN"
$markR = Get-Mark
$resB = Resume-Run
$endB = $false
if ([bool]$resB.ok) { $endB = Wait-SimRunEnd 5000 }
$wB = @(Get-NozzleWords 1 $markR)
$wantB = @('down:800', 'vac:q', 'up:800', 'vac:k')
Check ([bool]$resB.ok -and $endB -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and ((@($wB[0..3]) -join ' ') -ceq ($wantB -join ' ')) -and $wB.Count -eq 9) ("(8) the resumed run carries the held part to the reject station FIRST (nozzle 1: down 800 steps = the taught 8 mm drop, vacuum off, up, and only then its own pick again: " + ($wB -join ' ') + ") and completes 2 of 2")
$pB = Get-SimParts
$cB = Get-RunCounts $script:run
Check ($pB.in_bin -eq 1 -and $pB.on_board -eq 2 -and $pB.lost -eq 0 -and $pB.held.Count -eq 0 -and [int]$cB.rejected -eq 1 -and [int]$cB.placed -eq 2 -and (Get-SimViolations).Count -eq 0 -and $script:simFaults.Count -eq 0) "(8) the part went to the bin (1 in the bin), another was picked for its placement, both pads are covered, nothing is lost, and the run counts 1 rejected, 2 placed"
$lgB = @(Get-ProdLog)
Check ($lgB.Count -eq 1 -and [string]$lgB[0].kind -ceq 'production' -and [int]$lgB[0].placements -eq 2 -and [int]$lgB[0].rejected -eq 1 -and [int]$lgB[0].lost -eq 0 -and [bool]$lgB[0].resumed -and -not [bool]$lgB[0].clean) "(8) the resumed run's production record: 2 placements, 1 rejected, resumed, and NOT clean (its duration and speed are not comparable)"

# A run that is PAUSED with a part held (a pause is not a stop: nothing disarms), and a head reset while it waits.
function Start-PausedWithPart([bool]$keeps) {
    New-KeepsWorld $keeps @{}
    $null = Start-SimRun (New-ProdPlan 1 2 2)
    $script:pauseFired = $false
    $script:runOpHook = { param($r, $op) if (-not $script:pauseFired -and [string]$op.k -ceq 'hold' -and [int]$op.idx -eq 0) { $script:pauseFired = $true; [void](Request-Pause 'operator') } }
    $ok = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 2000
    $script:runOpHook = $null
    return $ok
}
function Invoke-HeadInitNow {
    if ($null -ne $script:boardRx) { $script:boardRx.beat = [double][MachineSim]::Now }
    Set-SimHeadPing $true
    return (Invoke-HeadInit 30)
}
$okP = Start-PausedWithPart $false
$markP = Get-Mark
$null = Invoke-HeadInitNow
$sentP = @(Get-QSent $markP)
$resP = Resume-Run
Check ($okP -and (($sentP | Sort-Object) -join ',') -ceq ($allN -join ',') -and -not [bool]$resP.ok -and [string]$resP.code -ceq 'vacuum_changed' -and [string]$script:run.state -ceq 'paused') "(8) a PAUSED run with a held part, the default reset: 00<n>q is sent to every nozzle, the run is left paused (a paused run expects its part), and its resume is refused as vacuum_changed"
$okP2 = Start-PausedWithPart $true
$markP2 = Get-Mark
$null = Invoke-HeadInitNow
$sentP2 = @(Get-QSent $markP2)
$markP3 = Get-Mark
$resP2 = Resume-Run
$endP2 = $false
if ([bool]$resP2.ok) { $endP2 = Wait-SimRunEnd 5000 }
$pP2 = Get-SimParts
Check ($okP2 -and (($sentP2 | Sort-Object) -join ',') -ceq ((2..[int]$script:headCfg.nozzle_count) -join ',') -and [bool]$resP2.ok -and $endP2 -and [string]$script:run.state -ceq 'completed' -and $pP2.on_board -eq 2 -and $pP2.in_bin -eq 0 -and @(Get-RunReleasedList $script:run).Count -eq 0) "(8) the same pause with head_reset_keeps_held = true: nozzle 1 is skipped, the resume is accepted and the held part is PLACED where it was going (a pause is not a stop: no carry; 2 parts on the board, none in the bin)"

# =====================================================================================================================
# (9) The stop recovery, one scenario at a time
# =====================================================================================================================
# A server restart as far as the run and the beliefs go: memory is gone, the files are what they were, the head board kept its outputs.
function Invoke-SimRestart {
    $script:run = $null
    $script:runActive = $false
    for ($i = 1; $i -le $script:headCfg.nozzle_count; $i++) { $script:machineState.valves["v_$i"] = $false; $script:machineState.r_steps["r_$i"] = 0 }
    Initialize-RunState
}
function Update-CheckpointFile([scriptblock]$edit) {
    $o = [System.IO.File]::ReadAllText($script:runStateFile) | ConvertFrom-Json
    & $edit $o
    Write-SimText $script:runStateFile ($o | ConvertTo-Json -Depth 8)
}
$afterPlaceDown0 = { param($r, $op) [string]$op.k -ceq 'z_down' -and [bool]$op.at_place -and [int]$op.idx -eq 0 }
$afterPlaceDown1 = { param($r, $op) [string]$op.k -ceq 'z_down' -and [bool]$op.at_place -and [int]$op.idx -eq 1 }

# --- (9a) the refusals: each changes nothing, the run stays stopped and resumable ---
$null = Start-StoppedProd $true @{} (New-ProdPlan 1 2 2) $afterHold0
$mR = Get-Mark
$x1 = Resume-Run
$p1 = @(@($x1.check.problems) | ForEach-Object { [string]$_.code })
Check (-not [bool]$x1.ok -and [string]$x1.code -ceq 'run_check_failed' -and $p1 -contains 'gantry_not_ready' -and (Get-SinceMark $mR) -eq 0 -and [string]$script:run.state -ceq 'stopped' -and [bool](Get-RunStatus).resumable) "(9) a recovery before the machine is brought back (a stop disarms): refused (the gantry is not ready), nothing sent, the run still stopped and resumable"
$null = Invoke-SimReset
Set-Datum 300.0 200.0 'corner_manual'
$mR = Get-Mark
$x2 = Resume-Run
Check (-not [bool]$x2.ok -and [string]$x2.code -ceq 'datum_changed' -and (Get-SinceMark $mR) -eq 0 -and [string]$script:run.state -ceq 'stopped') "(9) a datum of another frame (set by hand, not from the home switches): refused as datum_changed, nothing sent; a datum from the home switches again (the vendor's reset) is the same frame and is taken"
$null = Invoke-SimReset
$origFeeders = [System.IO.File]::ReadAllText($script:feedersFile)
Write-SimText $script:feedersFile ([regex]::Replace($origFeeders, '("pick_depth_mm"\s*:\s*)20(?=[,\s}])', '${1}20.2'))
$mR = Get-Mark
$x3 = Resume-Run
Check (-not [bool]$x3.ok -and [string]$x3.code -ceq 'run_files_changed' -and [string]$x3.text -match 'feeders\.json' -and (Get-SinceMark $mR) -eq 0 -and [string]$script:run.state -ceq 'stopped') "(9) feeders.json edited since the run started: refused as run_files_changed, naming the file, nothing sent"
Write-SimText $script:feedersFile $origFeeders
$origPlanText = [System.IO.File]::ReadAllText($script:runPlanFile)
Remove-Item -LiteralPath $script:runPlanFile -Force
$x4 = Resume-Run
Check (-not [bool]$x4.ok -and [string]$x4.code -ceq 'run_plan_unreadable' -and (Get-SinceMark $mR) -eq 0) "(9) run-plan.json gone: refused as run_plan_unreadable (a recovery needs the plan the run was started with), nothing sent"
Write-SimText $script:runPlanFile ($origPlanText.Replace([string]$plan2.run_uid, '00000000-0000-4000-8000-000000000000'))
$x5 = Resume-Run
Check (-not [bool]$x5.ok -and [string]$x5.code -ceq 'run_plan_unreadable' -and [string]$x5.text -match 'plan of run') "(9) run-plan.json that is the plan of another run: refused as run_plan_unreadable, naming that"
Write-SimText $script:runPlanFile $origPlanText
$null = Set-NozzleVacuum 2 $true
$x6 = Resume-Run
Check (-not [bool]$x6.ok -and [string]$x6.code -ceq 'nozzle_holds_part' -and [string]$x6.text -match 'nozzle 2' -and [string]$x6.text -notmatch 'Nozzle 1 was left' -and [string]$x6.text -match 'resume again') "(9) a plan nozzle that is NOT the run's own with its vacuum believed open (nozzle 2, opened by hand): refused as nozzle_holds_part naming nozzle 2 and not the run's own held nozzle 1"
$null = Set-NozzleVacuum 2 $false
$mR = Get-Mark
$x7 = Resume-Run
$x8 = Resume-Run
$x9 = Resume-Run
$endR = Wait-SimRunEnd 5000
$x10 = Resume-Run
Check ([bool]$x7.ok -and [bool]$x8.ok -and [bool]$x9.ok -and $endR -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and -not [bool]$x10.ok -and [string]$x10.code -ceq 'run_not_resumable') "(9) with every refusal cured it resumes and completes 2 of 2 (a second Resume while it runs answers ok and sends nothing more); and a COMPLETED run cannot be resumed (run_not_resumable)"
$rsm = @(Get-Journal 'run.resumed')
Check ($rsm.Count -eq 1 -and [bool]$rsm[0].data.recovered -and [string]$rsm[0].data.from -ceq 'stopped' -and (@($rsm[0].data.carry) -join ',') -ceq '1' -and [int]$rsm[0].data.done -eq 0 -and [int]$rsm[0].data.total -eq 2) "(9) run.resumed is written ONCE (recovered, from stopped, carrying nozzle 1, 0 of 2 placed), and the refusals before it wrote none"
Check (@(Get-Journal 'run.start').Count -eq 1 -and @(Get-Journal 'run.end').Count -eq 2 -and @(Get-Journal 'run.end' | ForEach-Object { [string]$_.data.end_state }) -join ',' -ceq 'stopped,completed') "(9) the run has one run.start and two run.end (stopped, then completed) under the same run_uid: a recovery continues the run, it does not start another"
Check ((Get-WarningCodes) -contains 'resumed_after_stop') "(9) the resumed run carries the resumed_after_stop warning (the page words it: what is placed, what is pending, what is carried)"

# --- (9b) the running run is not told its nozzles are empty; a stopped one is, and the part is a recorded fact ---
New-KeepsWorld $true @{}
$null = Start-SimRun (New-ProdPlan 1 2 2)
$ne = Set-RunNozzlesEmpty
Check (-not [bool]$ne.ok -and [string]$ne.code -ceq 'run_not_resumable' -and @($ne.settled).Count -eq 0) "(9) a RUNNING run is not told its nozzles are empty (it expects its part): refused"
# The route /api/run/nozzles-empty is let through the busy gate by the /api/run/ prefix (scripts/test_run_busy_allowlist.ps1 lists it as allowed), so
# the handler itself is what keeps a running, pausing or paused run from being told its parts are gone: it refuses them all and settles nothing.
$null = Request-Pause 'operator'
$nePg = Set-RunNozzlesEmpty
Check ([string]$script:run.state -ceq 'pausing' -and -not [bool]$nePg.ok -and [string]$nePg.code -ceq 'run_not_resumable' -and @($nePg.settled).Count -eq 0) "(9) a PAUSING run is refused too (the busy gate lets the route through, so the handler is what refuses), nothing settled"
$okPz = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 2000
$heldBefore = (Get-HeldNozzles) -join ','
$nePz = Set-RunNozzlesEmpty
Check ($okPz -and [string]$script:run.state -ceq 'paused' -and -not [bool]$nePz.ok -and [string]$nePz.code -ceq 'run_not_resumable' -and @($nePz.settled).Count -eq 0 -and ((Get-HeldNozzles) -join ',') -ceq $heldBefore) "(9) and a PAUSED run is refused: its held list is exactly as it was, nothing settled"
$null = Stop-ActiveRun 'test'

# --- (9c) the hand: the operator takes the part off the nozzle and says so, BEFORE the reset; no reject station is needed then ---
$noReject = { param($c) $c.reject = $null }
$okC = Start-StoppedProd $true @{ cycleEdit = $noReject } (New-ProdPlan 1 2 2) $afterHold0
$null = Invoke-SimReset
$mC = Get-Mark
$xc1 = Resume-Run
Check ($okC -and -not [bool]$xc1.ok -and [string]$xc1.code -ceq 'held_no_reject' -and [string]$xc1.text -match 'nozzles-empty' -and (Get-SinceMark $mC) -eq 0 -and [string]$script:run.state -ceq 'stopped') "(9) a part still held and no reject station taught: refused as held_no_reject (the text names the nozzles-empty button), nothing sent, the run stays stopped"
$okC2 = Start-StoppedProd $true @{ cycleEdit = $noReject } (New-ProdPlan 1 2 2) $afterHold0
$removed = Invoke-SimHandRemove 1
$ne2 = Set-RunNozzlesEmpty
$rc = $script:run
$mC = Get-Mark
$hiC = Invoke-SimReset
$sentC = @(Get-QSent $mC)
Check ($okC2 -and $removed -and [bool]$ne2.ok -and (@($ne2.settled) -join ',') -ceq '1' -and @(Get-HeldNozzles).Count -eq 0 -and [int](Get-RunCounts $rc).removed -eq 1 -and [int](Get-RunCounts $rc).lost -eq 0 -and -not $rc.pl.ContainsKey(0) -and (($sentC | Sort-Object) -join ',') -ceq ($allN -join ',')) "(9) the operator took the part off and pressed nozzles-empty: nozzle 1 is settled as REMOVED (not lost), placement 0 is pending again, nothing was sent by the button, and the reset that follows closes every vacuum (nozzle 1's too: it is not held any more)"
$mC = Get-Mark
$xc2 = Resume-Run
$endC = $false
if ([bool]$xc2.ok) { $endC = Wait-SimRunEnd 5000 }
$pC = Get-SimParts
$cC = Get-RunCounts $script:run
Check ([bool]$xc2.ok -and $endC -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and $pC.on_board -eq 2 -and $pC.in_bin -eq 0 -and $pC.lost -eq 0 -and $pC.removed -eq 1 -and [int]$cC.removed -eq 1 -and [int]$cC.rejected -eq 0 -and (Get-SimViolations).Count -eq 0) "(9) with no part left to carry the recovery needs no reject station: it re-picks for placement 0, completes 2 of 2 with both pads covered, 1 removed, none rejected or lost, and no monitor fired"
$lgC = @(Get-ProdLog)
Check ($lgC.Count -eq 1 -and [int]$lgC[0].removed -eq 1 -and [int]$lgC[0].placements -eq 2 -and [bool]$lgC[0].resumed) "(9) its production record says removed 1, placements 2, resumed"

# --- (9d) a server restart: the checkpoint is all there is ---
$okD = Start-StoppedProd $true @{} (New-ProdPlan 1 2 2) $afterHold0
Invoke-SimRestart
$rd = $script:run
$sd = Get-RunStatus
Check ($okD -and [string]$rd.state -ceq 'stopped' -and (Get-HeldNozzles) -join ',' -ceq '1' -and (Test-RunVacuumBelievedOpen 1) -and [bool]$sd.resumable -and [int]$sd.done -eq 0) "(9) after a restart the stopped run is loaded as it was: nozzle 1 held, its vacuum believed OPEN again (the head board kept its outputs), resumable"
$null = Invoke-SimReset
$xd = Resume-Run
$endD = $false
if ([bool]$xd.ok) { $endD = Wait-SimRunEnd 5000 }
$pD = Get-SimParts
Check ([bool]$xd.ok -and $endD -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and $pD.in_bin -eq 1 -and $pD.on_board -eq 2 -and (Get-SimViolations).Count -eq 0) "(9) and it is recovered from the checkpoint alone: the held part carried to the bin, 2 of 2 placed, nothing lost"
# A run killed while it was RUNNING (the file says so): loaded as interrupted, and recovered the same way.
$null = Start-StoppedProd $true @{} (New-ProdPlan 1 2 2) $afterHold0
Update-CheckpointFile { param($o) $o.state = 'running'; $o.why.code = ''; $o.why.msg = '' }
Invoke-SimRestart
$re = $script:run
$ends = @(Get-Journal 'run.end' | Where-Object { [string]$_.data.end_state -ceq 'interrupted' })
Check ([string]$re.state -ceq 'interrupted' -and [string]$re.why.code -ceq 'server_restarted' -and $ends.Count -eq 1 -and [bool](Get-RunStatus).resumable -and (Get-HeldNozzles) -join ',' -ceq '1') "(9) a checkpoint that says 'running' (the server died) is loaded as interrupted (server_restarted), run.end interrupted is written once, the held nozzle is kept and it is resumable"
$null = Invoke-SimReset
$xe = Resume-Run
$endE = $false
if ([bool]$xe.ok) { $endE = Wait-SimRunEnd 5000 }
Check ([bool]$xe.ok -and $endE -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and (Get-SimParts).in_bin -eq 1) "(9) the interrupted run is taken up again and completes"
# A checkpoint of an older build (no ledger) cannot be resumed: what it placed cannot be told.
$null = Start-StoppedProd $true @{} (New-ProdPlan 1 2 2) $afterHold0
Update-CheckpointFile { param($o) $o.ledger = $false }
Invoke-SimRestart
$null = Invoke-SimReset
$xf = Resume-Run
Check (-not [bool]$xf.ok -and [string]$xf.code -ceq 'run_not_resumable' -and -not [bool](Get-RunStatus).resumable -and [string]$script:run.state -ceq 'stopped') "(9) a checkpoint with no placement ledger (an older build's) is not resumable: run_not_resumable, the run stays as it is for the operator to abandon"
$ab = Abandon-Run
Check ([bool]$ab.ok -and [string]$script:run.state -ceq 'cancelled') "(9) and it can be abandoned"
# R turned when the run died: a restart forgets the server's count of R steps, the checkpoint says what was left turned.
$okG = Start-StoppedProd $true @{} (New-ProdPlan 1 2 2) $afterPlaceDown1
$fG = Read-SimRunState
Check ($okG -and [int]$fG.r_open.'2' -eq 1600 -and (Get-SimNetR) -eq 1600 -and (@($fG.held | ForEach-Object { [string]$_.nozzle + ':' + [string]$_.at }) -join ',') -ceq '2:place' -and [string]$fG.placed -ceq '0') "(9) a STOP with the nozzle at the place point and R turned 1600 steps: the checkpoint says placement 0 placed, nozzle 2 held at the place point and r_open 2 = 1600, and the model's lift is turned 1600"
Invoke-SimRestart
$null = Invoke-SimReset
$mG = Get-Mark
$xg = Resume-Run
$endG = $false
if ([bool]$xg.ok) { $endG = Wait-SimRunEnd 6000 }
$rfG = @(Get-NozzleRFrames 2 $mG | ForEach-Object { $_.steps })
$pG = Get-SimParts
Check ([bool]$xg.ok -and $endG -and [string]$script:run.state -ceq 'completed' -and ((@($rfG | ForEach-Object { $_.ToString($inv) })) -join ',') -ceq '-1600,1600,-1600' -and (Get-SimNetR) -eq 0 -and $pG.in_bin -eq 1 -and $pG.on_board -eq 2 -and (Get-SimViolations).Count -eq 0) ("(9) the recovery undoes the turn FIRST (R frames of nozzle 2: " + ((@($rfG | ForEach-Object { $_.ToString($inv) })) -join ',') + "), carries the part to the bin, picks again, turns, places, turns back: net R zero on the model, 1 in the bin, 2 on the board, no monitor fired")

# --- (9e) 'releasing': the server died while a part was being let go ---
# The checkpoint is edited to what a server that died between writing 'releasing' and the next write would have left: placement 0 'releasing',
# not placed, nozzle 1 held at the place point. Whether the vacuum-off frame left is NOT KNOWN, so placement 0 is counted placed and UNVERIFIED and is never repeated.
function Start-ReleasingScenario([bool]$keeps) {
    $null = Start-StoppedProd $keeps @{} (New-ProdPlan 1 2 2) $afterPlaceDown0
    Update-CheckpointFile { param($o) $o.releasing = '0'; $o.placed = '' }
    Invoke-SimRestart
}
Start-ReleasingScenario $true
Check ((Get-RunLedgerIdx $script:run 'releasing') -join ',' -ceq '0' -and (Get-HeldNozzles) -join ',' -ceq '1') "(9) the crafted checkpoint loads: placement 0 releasing, nozzle 1 held"
$null = Invoke-SimReset
$mH = Get-Mark
$xh = Resume-Run
$cH0 = Get-RunCounts $script:run
$endH = $false
if ([bool]$xh.ok) { $endH = Wait-SimRunEnd 6000 }
$cH = Get-RunCounts $script:run
$relH = @(Get-RunReleasedList $script:run)
$plH = @(Get-Journal 'cycle.place')
$u0 = @($plH | Where-Object { [int]$_.data.idx -eq 0 })
$pH = Get-SimParts
Check ([bool]$xh.ok -and $endH -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and [int]$cH0.placed -eq 1 -and [int]$cH.uncertain -eq 1 -and [int]$cH.rejected -eq 1 -and @($relH | Where-Object { [string]$_.outcome -ceq 'placed_unverified' -and [string]$_.how -ceq 'unknown' -and [int]$_.idx -eq 0 }).Count -eq 1) "(9) the recovery counts placement 0 placed and UNVERIFIED at once (placed 1 before anything moves, uncertain 1, released how 'unknown'), carries the held part to the bin, and completes 2 of 2"
Check ($u0.Count -eq 1 -and [string]$u0[0].data.outcome -ceq 'placed_unverified' -and [string]$u0[0].data.how -ceq 'unknown' -and $plH.Count -eq 2 -and [int]$script:run.attempts[0] -eq 1 -and @(Get-SimBoardParts).Count -eq 1 -and $pH.in_bin -eq 1) "(9) placement 0 is NEVER repeated: one attempt, one cycle.place for it (outcome placed_unverified), the board has the one part of placement 1 and the part of placement 0 went to the bin - a gap the operator can see, never a second part on a pad"
$lgH = @(Get-ProdLog)
Check ($lgH.Count -eq 1 -and [int]$lgH[0].uncertain -eq 1 -and [int]$lgH[0].rejected -eq 1 -and [int]$lgH[0].placements -eq 2 -and [int]$lgH[0].unchecked -eq 2) "(9) the production record says so: 2 placements, 2 unchecked, 1 uncertain, 1 rejected"
Start-ReleasingScenario $false
$mH = Get-Mark
$hiH = Invoke-SimReset
$sentH = @(Get-QSent $mH)
$cHr = Get-RunCounts $script:run
$relHr = @(Get-RunReleasedList $script:run)
Check ((($sentH | Sort-Object) -join ',') -ceq ($allN -join ',') -and [int]$cHr.uncertain -eq 1 -and [int]$cHr.lost -eq 0 -and @($relHr | Where-Object { [string]$_.outcome -ceq 'placed_unverified' -and [string]$_.how -ceq 'reset' }).Count -eq 1 -and @(Get-SimBoardParts).Count -eq 1 -and (Get-SimParts).lost -eq 0) "(9) the default reset lets the part go AT THE PLACE POINT (the nozzle was told to go down there): the model has it on the board, the run counts placement 0 placed and unverified (uncertain 1, not lost)"
$xh2 = Resume-Run
$endH2 = $false
if ([bool]$xh2.ok) { $endH2 = Wait-SimRunEnd 6000 }
$pH2 = Get-SimParts
Check ([bool]$xh2.ok -and $endH2 -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and $pH2.on_board -eq 2 -and $pH2.in_bin -eq 0 -and [int]$script:run.attempts[0] -eq 1 -and @(Get-Journal 'cycle.place').Count -eq 2) "(9) and the recovery has nothing to carry and does not pick again for it: both pads covered, 2 of 2, one attempt for placement 0"
Start-ReleasingScenario $true
$null = Invoke-SimHandRemove 1
$neH = Set-RunNozzlesEmpty
$cHh = Get-RunCounts $script:run
$relHh = @(Get-RunReleasedList $script:run)
Check ([bool]$neH.ok -and (@($neH.settled) -join ',') -ceq '1' -and [int]$cHh.uncertain -eq 1 -and [int]$cHh.removed -eq 0 -and @($relHh | Where-Object { [string]$_.outcome -ceq 'placed_unverified' -and [string]$_.how -ceq 'hand' }).Count -eq 1) "(9) a 'releasing' placement is the one nobody can settle, the operator included: even with the part taken off by hand it is counted placed and UNVERIFIED (uncertain 1, removed 0), so the operator looks at the pad"

# --- (9f) a server restart and the three data files: a restart loads the hashes from the checkpoint (files0), so a file edited while the server was down is still refused ---
$okF = Start-StoppedProd $true @{} (New-ProdPlan 1 2 2) $afterHold0
Invoke-SimRestart
$rF = $script:run
$h3 = @([string]$rF.files0.feeders, [string]$rF.files0.cycle, [string]$rF.files0.calibration)
Check ($okF -and $null -ne $rF.files0 -and @($h3 | Where-Object { $_ -cmatch '^[0-9a-f]{64}$' }).Count -eq 3 -and $h3[0] -ceq (Get-RunFileSha256 $script:feedersFile) -and $h3[1] -ceq (Get-RunFileSha256 $script:cycleFile) -and $h3[2] -ceq (Get-RunFileSha256 $script:calibFile)) "(9) after a restart the run has its data files' hashes again (files0 is loaded from the checkpoint, not left empty): three sha256 values equal to the files' today"
$null = Invoke-SimReset
$allOk = $true
foreach ($pair in @(@('feeders.json', $script:feedersFile), @('cycle.json', $script:cycleFile), @('nozzle-calibration.json', $script:calibFile))) {
    $origF = [System.IO.File]::ReadAllText($pair[1])
    Write-SimText $pair[1] ($origF + "`n")
    $mF = Get-Mark
    $xF = Resume-Run
    $refused = (-not [bool]$xF.ok -and [string]$xF.code -ceq 'run_files_changed' -and [string]$xF.text -match [regex]::Escape($pair[0]) -and (Get-SinceMark $mF) -eq 0 -and [string]$script:run.state -ceq 'stopped' -and [bool](Get-RunStatus).resumable)
    Write-SimText $pair[1] $origF
    Check $refused ("(9) " + $pair[0] + " edited while the server was down: the recovery is refused as run_files_changed, naming the file, nothing sent, the run still stopped and resumable")
}
$xF2 = Resume-Run
$endF2 = $false
if ([bool]$xF2.ok) { $endF2 = Wait-SimRunEnd 6000 }
Check ([bool]$xF2.ok -and $endF2 -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and (Get-SimParts).in_bin -eq 1 -and (Get-SimParts).on_board -eq 2) "(9) with the three files put back the same recovery is accepted and completes 2 of 2"

# =====================================================================================================================
# (10) The records: a route test is never production, and a run that did not finish writes nothing
# =====================================================================================================================
# The record of a completed run goes through the server's Add-ProductionRecord (the route /api/production/record calls the same function), so
# the file format and the counters are the page's own. An air run and a pick_to_reject run are kind 'route_test' with the mode in them and never
# move the production counter; a production run is kind 'production'. The run.start event carries the kind and the mode.
New-ProdWorld @{}
$null = Start-SimRun (New-SimPlan 1 2 2 $false 'pick_to_reject' 'off')
$endT = Wait-SimRunEnd 5000
$lgT = @(Get-ProdLog)
$cnT = Get-ProdCounters
$stT = @(Get-Journal 'run.start')
Check ($endT -and [string]$script:run.state -ceq 'completed' -and $lgT.Count -eq 1 -and [string]$lgT[0].kind -ceq 'route_test' -and [string]$lgT[0].mode -ceq 'pick_to_reject' -and [string]$lgT[0].run_uid -ceq [string]$script:run.uid -and [int]$lgT[0].boards -eq 1 -and [int]$lgT[0].placements -ge 1) "(10) a pick_to_reject run writes ONE record, kind route_test, mode pick_to_reject, its own run_uid"
Check (@($lgT[0].PSObject.Properties.Name) -notcontains 'unchecked' -and @($lgT[0].PSObject.Properties.Name) -notcontains 'part_check' -and $stT.Count -eq 1 -and [string]$stT[0].data.kind -ceq 'route_test' -and [string]$stT[0].data.mode -ceq 'pick_to_reject') "(10) ... it carries none of the production figures (unchecked, part_check), and the run.start event says kind route_test, mode pick_to_reject"
Check ($null -ne $cnT -and [int]$cnT.production.boards -eq 0 -and [int]$cnT.production.placements -eq 0 -and [int]$cnT.production.panels -eq 0 -and [int]$cnT.route_test.panels -eq 1 -and [int]$cnT.route_test.placements -eq [int]$lgT[0].placements) "(10) ... and the counters moved only for route_test (a run that placed nothing never adds to the production counter)"

New-ProdWorld @{}
$null = Start-SimRun (New-SimPlan 1 2 2 $false 'air' 'off')
$endAir = Wait-SimRunEnd 5000
$lgAir = @(Get-ProdLog)
$cnAir = Get-ProdCounters
$stAir = @(Get-Journal 'run.start')
Check ($endAir -and [string]$script:run.state -ceq 'completed' -and $lgAir.Count -eq 1 -and [string]$lgAir[0].kind -ceq 'route_test' -and [string]$lgAir[0].mode -ceq 'air' -and [int]$cnAir.production.placements -eq 0 -and [int]$cnAir.route_test.panels -eq 1 -and $stAir.Count -eq 1 -and [string]$stAir[0].data.kind -ceq 'route_test' -and [string]$stAir[0].data.mode -ceq 'air') "(10) an air run is a route_test record too (mode air) and leaves the production counter alone; its run.start says so"

New-ProdWorld @{}
$null = Start-SimRun (New-ProdPlan 1 2 2)
$endPr = Wait-SimRunEnd 5000
$lgPr = @(Get-ProdLog)
$cnPr = Get-ProdCounters
$stPr = @(Get-Journal 'run.start')
Check ($endPr -and $lgPr.Count -eq 1 -and [string]$lgPr[0].kind -ceq 'production' -and [string]$lgPr[0].mode -ceq 'production' -and [int]$lgPr[0].placements -eq 2 -and [int]$lgPr[0].unchecked -eq 2 -and [string]$lgPr[0].part_check -ceq 'off' -and [int]$lgPr[0].rejected -eq 0 -and [int]$lgPr[0].lost -eq 0 -and [int]$lgPr[0].uncertain -eq 0 -and [bool]$lgPr[0].clean -and -not [bool]$lgPr[0].resumed -and [string]$lgPr[0].fiducials -ceq 'panel') "(10) a production run writes kind production: 2 placements, 2 unchecked (the part check is off), none rejected, lost or uncertain, clean, not resumed, the fiducials' source named"
Check ([int]$cnPr.production.boards -eq 1 -and [int]$cnPr.production.placements -eq 2 -and [int]$cnPr.production.panels -eq 1 -and [int]$cnPr.route_test.placements -eq 0 -and $stPr.Count -eq 1 -and [string]$stPr[0].data.kind -ceq 'production' -and [string]$stPr[0].data.mode -ceq 'production') "(10) ... the production counters moved (1 board, 2 placements), the route_test ones did not, and the run.start event says kind production"

# A run that is stopped writes nothing, and neither does one that is abandoned afterwards.
$okS = Start-StoppedProd $true @{} (New-ProdPlan 1 2 2) $afterHold0
$abS = Abandon-Run
Check ($okS -and [bool]$abS.ok -and [string]$script:run.state -ceq 'cancelled' -and @(Get-ProdLog).Count -eq 0 -and $null -eq (Get-ProdCounters)) "(10) a run that was stopped and then abandoned wrote no production record and no counter file: only a run that finishes is counted"

# A recovery that completes writes one record that is not clean (its duration is not the run's own).
$okT2 = Start-StoppedProd $true @{} (New-ProdPlan 1 2 2) $afterPlaceDown0
$null = Invoke-SimReset
$xT2 = Resume-Run
$endT2 = $false
if ([bool]$xT2.ok) { $endT2 = Wait-SimRunEnd 6000 }
$lgT2 = @(Get-ProdLog)
Check ($okT2 -and $endT2 -and $lgT2.Count -eq 1 -and [string]$lgT2[0].kind -ceq 'production' -and [bool]$lgT2[0].resumed -and -not [bool]$lgT2[0].clean -and [int]$lgT2[0].placements -eq 2 -and [int]$lgT2[0].rejected -eq 1) "(10) a stopped run that is resumed and completes writes ONE production record (resumed, not clean, 2 placements, 1 rejected): the stop and the recovery are one run"

# =====================================================================================================================
# (11) The pause paths of a production run
# =====================================================================================================================
# (11a) pause_each: three parts pause twice - after placements 1 and 2, only after the placement is counted (nothing held, every vacuum closed,
# the part on the board) - never after the last, and the resume of each completes.
New-ProdWorld @{}
$null = Start-SimRun (New-ProdPlan 1 3 3 $true)
$pauseLogP = New-Object System.Collections.ArrayList
for ($round = 0; $round -lt 6; $round++) {
    $null = Invoke-SimUntil { (-not (Test-RunStateActive ([string]$script:run.state))) -or [string]$script:run.state -ceq 'paused' } 2000
    if ([string]$script:run.state -cne 'paused') { break }
    $openModelP = @(1..12 | Where-Object { [bool][MachineSim]::Valve[$_] }).Count
    $openBeliefP = @(1..12 | Where-Object { [bool]$script:machineState.valves["v_$_"] }).Count
    [void]$pauseLogP.Add(("done=" + [int]$script:run.done + " held=" + ((Get-HeldNozzles) -join ',') + " valves_open=" + $openModelP + " believed_open=" + $openBeliefP + " on_board=" + (Get-SimParts).on_board))
    $resPa = Resume-Run
    if (-not [bool]$resPa.ok) { break }
}
$null = Wait-SimRunEnd 20
$pePa = @(Get-Journal 'run.paused')
Check ($pauseLogP.Count -eq 2 -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 3) ("(11) pause_each on a run of 3 pauses exactly twice (after placements 1 and 2, never after the last) and completes 3 of 3: " + ($pauseLogP -join ' | '))
Check (($pauseLogP -join '|') -ceq 'done=1 held= valves_open=0 believed_open=0 on_board=1|done=2 held= valves_open=0 believed_open=0 on_board=2') "(11) ... each pause is AFTER the placement was counted: that part is on the board, nothing is held, every valve closed"
Check ($pePa.Count -eq 2 -and @($pePa | Where-Object { [string]$_.data.reason -cne 'each' }).Count -eq 0 -and (Get-SimParts).on_board -eq 3 -and (Get-SimParts).in_bin -eq 0 -and (Get-SimViolations).Count -eq 0) "(11) ... the two run.paused events say 'each', all three parts are on the board and no monitor fired"

# (11b) A pause asked for with a part held (the 'hold' boundary): the run waits holding it - nothing disarms - and the plain resume places it
# where it was going; nothing is carried and nothing is picked again.
$okB1 = Start-PausedWithPart $true
$fB1 = Read-SimRunState
Check ($okB1 -and [string]$fB1.state -ceq 'paused' -and (@(Get-FileHeld $fB1) -join ' ') -ceq '1:held:carry' -and (Get-HeldNozzles) -join ',' -ceq '1' -and [MachineSim]::Valve[1]) "(11) paused with a part held: the checkpoint says paused, nozzle 1 held (carry), and the model's vacuum of nozzle 1 is open"
$mB1 = Get-Mark
$resB1 = Resume-Run
$endB1 = $false
if ([bool]$resB1.ok) { $endB1 = Wait-SimRunEnd 5000 }
$wB1 = @(Get-NozzleWords 1 $mB1)
Check ([bool]$resB1.ok -and $endB1 -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and ($wB1.Count -eq 3) -and ($wB1[0] -cmatch '^down:\d+$') -and $wB1[1] -ceq 'vac:q' -and $wB1[2] -cmatch '^up:\d+$' -and (Get-SimParts).picked -eq 2 -and (Get-SimParts).on_board -eq 2 -and (Get-SimParts).in_bin -eq 0 -and (Get-SimViolations).Count -eq 0) ("(11) the plain resume places the held part where it was going (nozzle 1 after the pause: " + ($wB1 -join ' ') + ": down, vacuum off, up - no carry, no second pick): 2 of 2, 2 picked, 2 on the board, none in the bin")

# (11c) A pause and then a STOP with the part held: the run becomes 'stopped' with the part still held, and the vendor's reset and the recovery
# carry it to the reject station and finish: nothing is placed twice and nothing is lost.
$okC1 = Start-PausedWithPart $true
Invoke-SimDoorStop 'test' | Out-Null
$null = Invoke-SimUntil { [string]$script:run.state -ceq 'stopped' } 400
Advance-Sim 3000
$fC1 = Read-SimRunState
Check ($okC1 -and [string]$script:run.state -ceq 'stopped' -and [string]$fC1.state -ceq 'stopped' -and (Get-HeldNozzles) -join ',' -ceq '1' -and (Get-SimParts).held -join ',' -ceq '1' -and [bool](Get-RunStatus).resumable) "(11) a STOP of a paused run with a part held: the run is stopped, nozzle 1 still held (run, checkpoint and model agree), and it is resumable"
$null = Invoke-SimReset
# What the run's own ledger says about the carried placement at the moment the carry's vacuum-off has completed: the nozzle is off the held list
# and the placement is pending again (not 'held': nothing holds a part for it any more).
$script:carryLog = New-Object System.Collections.ArrayList
$script:runOpHook = { param($r, $op) if ([string]$op.k -ceq 'vacuum_off' -and [bool]$op.carry) { [void]$script:carryLog.Add(@{ n = [int]$op.n; idx = [int]$op.idx; inPl = [bool]$r.pl.ContainsKey([int]$op.idx); heldHas = [bool]$r.held.ContainsKey([int]$op.n); rejected = [int](Get-RunCounts $r).rejected; releasedN = @(Get-RunReleasedList $r).Count }) } }
$xC1 = Resume-Run
$endC1 = $false
if ([bool]$xC1.ok) { $endC1 = Wait-SimRunEnd 6000 }
$script:runOpHook = $null
$cl = @($script:carryLog)
Check ($cl.Count -eq 1 -and $cl[0].n -eq 1 -and $cl[0].idx -eq 0 -and -not $cl[0].inPl -and -not $cl[0].heldHas -and $cl[0].rejected -eq 1 -and $cl[0].releasedN -eq 1) "(11) the moment the carry's vacuum-off has completed the run's own books are settled: nozzle 1 is off the held list, placement 0 is PENDING again (no 'held' entry left in the ledger), the part is counted rejected and listed as released"
$pC1 = Get-SimParts
Check ([bool]$xC1.ok -and $endC1 -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and $pC1.in_bin -eq 1 -and $pC1.on_board -eq 2 -and $pC1.lost -eq 0 -and $pC1.picked -eq 3 -and [int](Get-RunCounts $script:run).rejected -eq 1 -and (Get-SimViolations).Count -eq 0) "(11) ... after the reset the recovery carries the held part to the reject station, picks again and completes 2 of 2: 1 in the bin, 2 on the board, 3 picked, none lost"

# (11d) A pause and then the server dies: the checkpoint says paused, it is loaded as interrupted (server_restarted) with the part still held, and
# the same recovery finishes the job.
$okD1 = Start-PausedWithPart $true
Invoke-SimRestart
$rD1 = $script:run
Check ($okD1 -and [string]$rD1.state -ceq 'interrupted' -and [string]$rD1.why.code -ceq 'server_restarted' -and (Get-HeldNozzles) -join ',' -ceq '1' -and (Test-RunVacuumBelievedOpen 1) -and [bool](Get-RunStatus).resumable) "(11) a checkpoint that says paused (the server died) is loaded as interrupted, server_restarted, the part still held and its vacuum believed open, resumable"
$null = Invoke-SimReset
$xD1 = Resume-Run
$endD1 = $false
if ([bool]$xD1.ok) { $endD1 = Wait-SimRunEnd 6000 }
$pD1 = Get-SimParts
Check ([bool]$xD1.ok -and $endD1 -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and $pD1.in_bin -eq 1 -and $pD1.on_board -eq 2 -and $pD1.lost -eq 0 -and (Get-SimViolations).Count -eq 0) "(11) ... and it is recovered: the held part carried to the bin, 2 of 2 placed, nothing lost, no monitor fired"

# =====================================================================================================================
# (12) Review round: the place leg, what a recovery carries over from the run that was stopped, and the last corners of the ledger
# =====================================================================================================================
# --- (12a) Test-RunLegReached, the rule that tells a part let go on the way to the place point from one that may be over the pad
$lim12 = Get-RunExecLimits
Check ([double]$lim12.leg_margin_ms -eq 150.0) "(12) the leg margin is a NAMED limit of the executor (Get-RunExecLimits.leg_margin_ms = 150 ms), not a number inside an expression"
function New-LegHeld($leg) {
    $h = @{ ref = 'R1-1'; feeder = 3; state = 'held'; idx = 0; at = 'to_place' }
    if ($null -ne $leg) { $h['leg'] = $leg }
    return $h
}
function Test-LegEnd([double]$endMs, [double]$t0 = 0.0, [double]$pred = 550.0) { return [bool](Test-RunLegReached @{ ended_ms = $endMs } (New-LegHeld @{ issued = $true; t0 = $t0; pred_ms = $pred })) }
Check (-not (Test-LegEnd 0.0) -and -not (Test-LegEnd 399.0) -and (Test-LegEnd 400.0) -and (Test-LegEnd 1000.0)) "(12) a stop at 0, 399, 400 and 1000 ms into a move predicted to take 550 ms: not reached, not reached, reached (the margin ends exactly there), reached"
Check ((Test-RunLegReached @{ ended_ms = 0.0 } (New-LegHeld $null)) -and -not (Test-RunLegReached @{ ended_ms = 9999.0 } (New-LegHeld @{ issued = $false; t0 = $null; pred_ms = 0.0 })) -and (Test-RunLegReached @{ ended_ms = 0.0 } (New-LegHeld @{ issued = $true; t0 = 0.0; pred_ms = 0.0 }))) "(12) a part with NO timing (a restart) is read as possibly over the pad; a leg whose move was never sent is not; a leg sent with no time to judge by (predicted 0) is"
$nowMs = [double](Get-MonoMs)
Check (-not [bool](Test-RunLegReached $null (New-LegHeld @{ issued = $true; t0 = ($nowMs - 100.0); pred_ms = 550.0 })) -and [bool](Test-RunLegReached $null (New-LegHeld @{ issued = $true; t0 = ($nowMs - 500.0); pred_ms = 550.0 })) -and [bool](Test-RunLegReached @{ ended_ms = $null } (New-LegHeld @{ issued = $true; t0 = ($nowMs - 500.0); pred_ms = 550.0 }))) "(12) a run with no end time (or no run) is judged at the clock now: 100 ms into the move is not reached, 500 ms is"
Check (@((Get-RunFaultCodes).faults) -ccontains 'checkpoint_not_written' -and @((Get-RunExecWarningCodes)) -ccontains 'previous_run_resumable') "(12) checkpoint_not_written is a listed fault and previous_run_resumable a listed warning (the page's tables are checked against those lists)"

# --- (12b) the checkpoint follows the carriage: 'to_place' is on disk BEFORE the first MOVE of the place leg leaves, 'place' once it was seen to arrive
New-ProdWorld @{}
$script:mvLog = New-Object System.Collections.ArrayList
$script:armMv = $false
$script:runOpHook = {
    param($r, $op)
    if ([string]$op.k -ceq 'boundary' -and [string]$op.label -ceq 'z_pick' -and [int]$op.idx -eq 0) { $script:armMv = $true }
    if ([string]$op.k -ceq 'wait_gantry' -and [string]$op.label -ceq 'move_place' -and [int]$op.idx -eq 0) {
        [void]$script:mvLog.Add(@{ w = 'arrived'; file = ((Get-FileHeld (Read-SimRunState)) -join ' '); mem = $(if ($r.held.ContainsKey(1)) { [string]$r.held[1].at } else { '' }) })
    }
}
[MachineSim]::OnZmcDone = [System.Action[string]]{
    param($c)
    if ($script:armMv -and ([string]$c) -cmatch '^MOVE\(') {
        $script:armMv = $false
        $lgi = $false; if ($script:run.held.ContainsKey(1) -and $script:run.held[1].ContainsKey('leg')) { $lgi = [bool]$script:run.held[1]['leg'].issued }
        [void]$script:mvLog.Add(@{ w = 'move'; file = ((Get-FileHeld (Read-SimRunState)) -join ' '); mem = $(if ($script:run.held.ContainsKey(1)) { [string]$script:run.held[1].at } else { '' }); issued = $lgi })
    }
}
$null = Start-SimRun (New-ProdPlan 1 2 2)
$null = Wait-SimRunEnd 4000
$script:runOpHook = $null
[MachineSim]::OnZmcDone = $null
$mvMove = @($script:mvLog | Where-Object { $_.w -ceq 'move' })
$mvArr = @($script:mvLog | Where-Object { $_.w -ceq 'arrived' })
Check ($mvMove.Count -eq 1 -and $mvMove[0].file -ceq '1:held:to_place' -and $mvMove[0].mem -ceq 'to_place' -and [bool]$mvMove[0].issued) "(12) when the first MOVE of the place leg reaches the ZMC, run-state.json ON DISK already says nozzle 1 is on its way ('1:held:to_place') and the leg is marked as issued: the write is ahead of the command"
Check ($mvArr.Count -eq 1 -and $mvArr[0].file -ceq '1:held:place' -and $mvArr[0].mem -ceq 'place') "(12) once the carriage was seen to arrive the run AND its checkpoint say 'place' - before the nozzle is sent down, so a stop in the wait for R is read as a part over the pad"

# --- (12c) a recovery carries the stopped run's R zeros: an R turned by hand while the run stood is refused, and turned back it is accepted
$okRc = Start-StoppedProd $true @{} (New-ProdPlan 1 2 2) $afterPlaceDown1
$null = Invoke-SimReset
$turn = Move-NozzleR 2 100
$mRc = Get-Mark
$xRc = Resume-Run
Check ($okRc -and $null -eq $turn.refusal -and -not [bool]$xRc.ok -and [string]$xRc.code -ceq 'r_changed' -and [string]$xRc.text -match 'Nozzle 2' -and (Get-SinceMark $mRc) -eq 0 -and [string]$script:run.state -ceq 'stopped' -and [bool](Get-RunStatus).resumable) "(12) nozzle 2 turned 100 steps by hand between the stop and the resume: the recovery is refused as r_changed (the old run's zero and what it left turned are carried, not re-read), nothing sent, the run still stopped and resumable"
$back = Move-NozzleR 2 (-100)
$xRc2 = Resume-Run
$endRc = $false
if ([bool]$xRc2.ok) { $endRc = Wait-SimRunEnd 6000 }
Check ($null -eq $back.refusal -and [bool]$xRc2.ok -and $endRc -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and (Get-SimNetR) -eq 0 -and (Get-SimParts).on_board -eq 2) "(12) turned back by the same steps the recovery is accepted and completes 2 of 2 with R at zero"

# --- (12d) ... and its limit baseline is the count when the CURRENT datum was set: a report before the Reset is forgiven, a report after it is not
function Send-LimitReport {
    $t0 = [long]$script:boardLimitTokens
    Send-SimBoardWord 'gantry' 'x+'
    Invoke-SimTick
    return ([long]$script:boardLimitTokens - $t0)
}
$okL1 = Start-StoppedProd $true @{} (New-ProdPlan 1 2 2) $afterHold0
$dl1 = Send-LimitReport
$null = Invoke-SimReset
$xL1 = Resume-Run
$endL1 = $false
if ([bool]$xL1.ok) { $endL1 = Wait-SimRunEnd 6000 }
Check ($okL1 -and $dl1 -eq 1 -and [bool]$xL1.ok -and $endL1 -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2) "(12) a limit reported while the run stood and BEFORE the Reset (the Reset re-homes the gantry and sets a new datum) is forgiven: the recovery is accepted and completes"
$okL2 = Start-StoppedProd $true @{} (New-ProdPlan 1 2 2) $afterHold0
$null = Invoke-SimReset
$dl2 = Send-LimitReport
$mL2 = Get-Mark
$xL2 = Resume-Run
Check ($okL2 -and $dl2 -eq 1 -and -not [bool]$xL2.ok -and [string]$xL2.code -ceq 'limit_token' -and (Get-SinceMark $mL2) -eq 0 -and [string]$script:run.state -ceq 'stopped' -and [bool](Get-RunStatus).resumable) "(12) a limit reported AFTER the Reset's datum: the recovery is refused as limit_token (the carriage may have met an end), nothing sent, the run still stopped and resumable"
$null = Invoke-SimReset
$xL3 = Resume-Run
$endL3 = $false
if ([bool]$xL3.ok) { $endL3 = Wait-SimRunEnd 6000 }
Check ([bool]$xL3.ok -and $endL3 -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2) "(12) a new Reset (a new datum, taken after the report) is the way on: the same recovery is then accepted and completes 2 of 2"

# --- (12e) a fresh start over a run that was stopped: previous_run_held for a stopped/interrupted run only, previous_run_resumable when it placed parts
function Get-WarnArgs([string]$code) { return @(@($script:run.warnings) | Where-Object { [string]$_.code -ceq $code } | Select-Object -First 1)[0].args }
$okW1 = Start-StoppedProd $false @{} (New-ProdPlan 1 2 2) $afterHold0
$null = Invoke-SimReset
$uidW1 = [string]$script:run.uid
$null = Start-SimRun (New-ProdPlan 1 2 2)
$wc1 = Get-WarningCodes
Check ($okW1 -and $wc1 -contains 'previous_run_held' -and ([string](Get-WarnArgs 'previous_run_held').nozzles) -ceq '1' -and $wc1 -cnotcontains 'previous_run_resumable') "(12) a fresh start over a STOPPED run whose held part a reset let go: previous_run_held names nozzle 1; nothing was placed, so there is no previous_run_resumable"
$okW2 = Start-StoppedProd $true @{} (New-ProdPlan 1 2 2) { param($r, $op) [string]$op.k -ceq 'boundary' -and [string]$op.label -ceq 'record' -and [int]$op.idx -eq 0 }
$uidW2 = [string]$script:run.uid
$doneW2 = [int]$script:run.done
$null = Invoke-SimReset
$null = Start-SimRun (New-ProdPlan 1 2 2)
$wa2 = Get-WarnArgs 'previous_run_resumable'
Check ($okW2 -and $doneW2 -eq 1 -and (Get-WarningCodes) -contains 'previous_run_resumable' -and [string]$wa2.run_uid -ceq $uidW2 -and [int]$wa2.placed -eq 1 -and [int]$wa2.total -eq 2) "(12) a fresh start over a stopped run that PLACED a part (1 of 2): previous_run_resumable names that run and its figures - the new run's ledger is empty and would place on a filled pad"
$okW3 = Start-StoppedProd $false @{} (New-ProdPlan 1 2 2) $afterHold0
$null = Invoke-SimReset
$xW3 = Resume-Run
$endW3 = $false
if ([bool]$xW3.ok) { $endW3 = Wait-SimRunEnd 6000 }
$relW3 = @(Get-RunReleasedList $script:run)
$null = Start-SimRun (New-ProdPlan 1 2 2)
$wc3 = Get-WarningCodes
Check ($okW3 -and $endW3 -and $relW3.Count -eq 1 -and [string]$relW3[0].outcome -ceq 'lost' -and $wc3 -cnotcontains 'previous_run_held' -and $wc3 -cnotcontains 'previous_run_resumable') "(12) a COMPLETED run keeps its released list as history: a fresh start after it does not raise previous_run_held again (nor previous_run_resumable)"
$okW4 = Start-StoppedProd $false @{} (New-ProdPlan 1 2 2) $afterHold0
$null = Invoke-SimReset
$abW4 = Abandon-Run
$null = Start-SimRun (New-ProdPlan 1 2 2)
$wc4 = Get-WarningCodes
Check ($okW4 -and [bool]$abW4.ok -and $wc4 -cnotcontains 'previous_run_held' -and $wc4 -cnotcontains 'previous_run_resumable') "(12) and an ABANDONED run is the operator's word that they dealt with it: no previous_run_held, no previous_run_resumable"

# --- (12f) a placement caught 'releasing' in THIS session with a nozzle still held (Resolve-RunReleasing)
# The valve is still believed OPEN: the vacuum-off frame did not leave, the part is on the nozzle, the placement goes back to 'held' (it is not counted placed).
$okQ1 = Start-StoppedProd $true @{} (New-ProdPlan 1 2 2) $afterPlaceDown0
$rq1 = $script:run
Set-RunLedger $rq1 0 'releasing'
[void](Save-RunState $rq1)
$nq1 = Resolve-RunReleasing $rq1
$fq1 = Read-SimRunState
Check ($okQ1 -and $nq1 -eq 0 -and [string]$rq1.pl[0] -ceq 'held' -and [int](Get-RunCounts $rq1).uncertain -eq 0 -and @(Get-Journal 'cycle.place').Count -eq 0 -and (Get-HeldNozzles) -join ',' -ceq '1' -and [string]$fq1.releasing -ceq '' -and (@(Get-FileHeld $fq1) -join ' ') -ceq '1:held:place') "(12) 'releasing' with the nozzle still held and its valve believed OPEN (the frame did not leave): back to 'held', counted nothing, no cycle.place, and the checkpoint was saved (no 'releasing' on disk)"
$null = Invoke-SimReset
$xq1 = Resume-Run
$endQ1 = $false
if ([bool]$xq1.ok) { $endQ1 = Wait-SimRunEnd 6000 }
$cq1 = Get-RunCounts $script:run
Check ([bool]$xq1.ok -and $endQ1 -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and [int]$cq1.rejected -eq 1 -and [int]$cq1.uncertain -eq 0 -and [int]$script:run.attempts[0] -eq 2 -and (Get-SimParts).in_bin -eq 1) "(12) ... and the recovery carries that part to the bin and places the placement again: 2 of 2, 1 rejected, none unverified, 2 attempts for placement 0"
# The valve was closed by hand (the page's vacuum button) after the stop: counted placed and UNVERIFIED exactly ONCE, not once here and again by the recovery's held-list pass.
$okQ2 = Start-StoppedProd $true @{} (New-ProdPlan 1 2 2) $afterPlaceDown0
$rq2 = $script:run
Set-RunLedger $rq2 0 'releasing'
[void](Save-RunState $rq2)
$null = Invoke-SimReset
$offQ2 = Set-NozzleVacuum 1 $false
$xq2 = Resume-Run
$endQ2 = $false
if ([bool]$xq2.ok) { $endQ2 = Wait-SimRunEnd 6000 }
$cq2 = Get-RunCounts $script:run
$relQ2 = @(Get-RunReleasedList $script:run)
$plQ2 = @(Get-Journal 'cycle.place' | Where-Object { [int]$_.data.idx -eq 0 })
Check ($okQ2 -and $null -eq $offQ2 -and [bool]$xq2.ok -and $endQ2 -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and [int]$cq2.uncertain -eq 1 -and [int]$cq2.rejected -eq 0 -and [int]$cq2.lost -eq 0 -and $relQ2.Count -eq 1 -and [string]$relQ2[0].outcome -ceq 'placed_unverified' -and [string]$relQ2[0].how -ceq 'closed' -and $plQ2.Count -eq 1 -and [int]$script:run.attempts[0] -eq 1) "(12) 'releasing' with the nozzle held and its vacuum closed by hand: counted placed and UNVERIFIED exactly ONCE (uncertain 1, one released entry how 'closed', one cycle.place for placement 0, one attempt) - not twice"

# ===== FOOTER =====
Remove-Item -LiteralPath $simDir -Recurse -Force -ErrorAction SilentlyContinue
"checks: $total"
"failures: $fails"
if ($fails -gt 0) { exit 1 }
