# cycle.ps1 - the production cycle, next to webui-server.ps1 (production-cycle plan, step 17, 2026-10-22).
#
# Dot-sourced by webui-server.ps1 near its top, as  . (Join-Path $scriptDir 'cycle.ps1')  . It holds the run-plan validator
# now (this step) and the cycle executor later (steps 18 to 22). Top-level functions only, saved UTF-8 with a BOM and LF line
# endings like webui-server.ps1, and written for Windows PowerShell 5.1 x86 as well as pwsh 7. Defining the functions does no
# I/O: no file is read, no socket opened, no runspace started, no clock created. The server calls them only behind
# Get-Command guards, and a test loads them with scripts/lib/load_server.ps1 - the same text the server runs.
#
# WHAT THIS STEP IS. A run plan is what the PAGE builds from the job it already holds (docs/CYCLE.md has the schema, v1): the
# placements in CSV order with the part's TOP-CAMERA machine point, its feeder and nozzle, and the batches. The SERVER checks it
# against facts and data and computes every gantry position itself, from nozzle-calibration.json in the nozzle_1 frame:
#     the nozzle tip is at  G + top_link + off_n   (top_link = nozzle 1 minus the top-camera centre ray; off_n = nozzle n
#     minus nozzle 1), so  G = X - top_link - off_n  for a pick (X = the feeder's taught point), a place (X = the part's
#     point) and a reject (X = the reject station). A plan can never carry a gantry position: Test-RunPlanShape refuses a
#     field it does not know.
# POST /api/run/check answers this and NOTHING ELSE. It starts no run, writes no file, sends no datagram to a board and sends the
# ZMC nothing but two read-only ?IDLE queries (the gate Get-GantryReadyProblem asks them, as every gantry motion's gate does). It
# does NOT run Sync-Hardware-State: that sync can find a lost ZMC and carry out a stop and a disarm, and a route that only checks
# must not do either. It reads the state the tick (Invoke-Supervision, once a second while the machine is live) last left, so what
# it reads is up to a second old, as the status answer's is. Nothing here is a safety function, and a plan that passes is a plan
# whose INPUTS are consistent - not a plan that is known to place a part where it should.
#
# STOP DURING A CHECK. The check runs on the server's one main thread, the thread that carries out RAPIDSTOP(2) and WDOG=0, so a
# STOP that arrives while it runs would wait for it. The check therefore polls: the server hands Test-RunPlan a stop poll (a
# scriptblock that asks Test-StopRequested, the question every long wait of the server asks), the check asks it before it reads
# anything, then every Get-RunPlanLimits().poll_every placements while the shape check reads them and again while the check works
# through them (and once before the batches check), and a STOP that was carried out ends the check at once with
# stopped = $true and no answer (the route refuses with run_plan_stopped). The second stop door sends its board frames on its own
# thread whatever this thread is doing; what a poll gains is that RAPIDSTOP(2), WDOG=0 and the stop's record are not made to wait for
# the rest of a check. What a poll cannot interrupt: the JSON parse of the body, a file read, and a ZMC call, which takes up to
# 1000 ms when the ZMC does not answer (the gate asks two). docs/CYCLE.md gives the measured lengths.
#
# Problems block a run; each guards a crash or a wrong frame. Warnings never block: they are accuracy items the operator is told
# about. Every code is stable, the server text is English, and the page keeps the Persian in its RUN_FA table (a node test fails
# when a code here has no entry there). Get-RunPlanCodes is the list, and a test fails when a code is used that is not in it, or
# listed and never produced.
#
# ⚠ Residuals, restated, as every safety-relevant block of this server restates them: the E-stop is single-channel and needs a
# person, and it is the only stop known to reach all three controllers; there is no external device monitoring (EDM) and no guard
# interlock; no controller or drive enforces a travel limit (the soft limits checked here live only in this host); racking (Y1
# against Y2) is undetected; the vendor boards acknowledge nothing, so a Z height is a belief, and a depth computed here is a
# depth that WOULD be commanded; and no software stop is proven to reach the head board's Z lifts (the effect of 106r is
# unproven).

# --- the codes and the limits ------------------------------------------------------------------------------------------------

# Every code Test-RunPlanAgainst can put in a result. A problem blocks the run; a warning never does. The page's RUN_FA table has
# an entry for each, and scripts/test_run_plan.ps1 has one fixture for each.
function Get-RunPlanCodes {
    return [ordered]@{
        problems = @(
            'plan_invalid', 'run_active', 'homing_active', 'gantry_not_ready', 'head_unreachable', 'head_rebooted',
            'gantry_board_restarted', 'gantry_board_silent', 'nozzle_not_fitted', 'nozzle_unhomed', 'calib_unreadable', 'calib_frame', 'top_link_missing', 'offset_missing',
            'nozzle_tip_unknown', 'cycle_unreadable', 'feeders_unreadable', 'feeder_not_taught', 'feeder_disabled',
            'feeder_kind_unknown', 'feeder_depth_unknown', 'board_not_touched', 'place_outside_touched_area',
            'package_thickness_unknown', 'depth_over_max', 'depth_not_below_home', 'target_outside_limits',
            'reject_not_taught', 'batch_invalid', 'bottom_side_part', 'part_check_unavailable'
        )
        warnings = @(
            'offsets_factory', 'k_r_assumed', 'z_timing_assumed', 'r_timing_assumed', 'tape_settle_assumed', 'interval_legacy',
            'pump_not_commanded', 'fiducial_old_datum', 'no_fiducials', 'part_check_off', 'taught_old_datum',
            'air_depth_unknown', 'thickness_nominal'
        )
    }
}

# The bounds of a plan and of its answer. A plan larger than these is refused as plan_invalid; the answer carries at most
# cap_per_code findings of one code (the rest are counted in summary.omitted) and max_positions computed positions. poll_every is
# how many placements the check works through between two asks of the stop poll (STOP DURING A CHECK, above).
function Get-RunPlanLimits {
    return @{
        max_placements = 5000; max_skipped = 5000; max_batch = 12; max_body_bytes = 4194304
        cap_per_code = 25; max_positions = 500; max_name = 200; max_text = 64; poll_every = 50
    }
}

# The modes, in the order they are first used (docs/CYCLE.md).
function Get-RunPlanModes { return @('air', 'pick_to_reject', 'production') }

# --- small pure helpers ---------------------------------------------------------------------------------------------------

# True for a parsed JSON object or a dictionary.
function Test-RunObject($v) {
    return (($v -is [System.Collections.IDictionary]) -or ($v -is [System.Management.Automation.PSCustomObject]))
}

# A field of the plan read WITHOUT the pipeline unrolling it: a function that returns a one-element array hands its caller the
# element, and one that returns an empty array hands it $null, so a plan of ONE placement would have been "not a list". The comma
# wraps the value, the pipeline unwraps that one level, and the caller gets exactly what the plan held.
function Get-RunField($obj, [string]$name) {
    if ($obj -is [System.Collections.IDictionary]) {
        if ($obj.Contains($name)) { return ,$obj[$name] }
        return ,$null
    }
    $pp = $null
    if ($null -ne $obj) { $pp = $obj.PSObject.Properties[$name] }
    if ($null -eq $pp) { return ,$null }
    return ,$pp.Value
}

# True for a JSON array as either shell parses it (never a string, never an object).
function Test-RunList($v) {
    return (($v -is [System.Array]) -or ($v -is [System.Collections.IList]))
}

# One check for a number the plan or a file sent: a JSON number (not a string, not a boolean), finite, within [$min, $max], and
# whole when $whole. One call, because it is made six times per placement. Works for the Int32, Int64, Double and Decimal that
# the two shells' ConvertFrom-Json produce.
function Test-RunNumber($v, [double]$min, [double]$max, [bool]$whole = $false) {
    if ($null -eq $v -or $v -is [bool] -or $v -is [string] -or $v -is [char] -or -not ($v -is [ValueType])) { return $false }
    $d = 0.0
    try { $d = [double]$v } catch { return $false }
    if ([double]::IsNaN($d) -or [double]::IsInfinity($d)) { return $false }
    if ($d -lt $min -or $d -gt $max) { return $false }
    if ($whole -and [Math]::Floor($d) -ne $d) { return $false }
    return $true
}

# True for a string of $min to $max characters with no control character in it.
function Test-RunText($v, [int]$min, [int]$max) {
    if (-not ($v -is [string])) { return $false }
    $s = [string]$v
    if ($s.Length -lt $min -or $s.Length -gt $max) { return $false }
    return (-not [regex]::IsMatch($s, '[\x00-\x1F\x7F]'))
}

# A list of whole numbers as the text a finding carries: "2, 3, 5". Sorted, each once.
function Format-RunList($items) {
    $a = @($items | ForEach-Object { [int]$_ } | Sort-Object -Unique)
    return ($a -join ", ")
}

# The turn a nozzle makes from the feeder's pocket angle to the part's angle, in degrees, in (-180, 180]: the shorter way round.
# R has no home and reports nothing, and the cycle turns it back by the same amount after the place, so the stroke is the short
# one. Pure arithmetic.
function Get-RunAngleDelta([double]$rotDeg, [double]$pocketDeg) {
    $d = [Math]::IEEERemainder($rotDeg - $pocketDeg, 360.0)
    if ($d -le -180.0) { $d += 360.0 }
    return $d
}

# True when a record taught under datum ($recId, $recSource) is not from the datum in force ($nowId, $nowSource): the ids differ
# and the two did not both come from the home switches (the same physical frame, though each Set-Datum makes a new id: the rule
# of the feeder card's «برو ببین» confirm). With no datum in force there is nothing to compare with.
function Test-RunOtherDatum([string]$recId, [string]$recSource, [string]$nowId, [string]$nowSource) {
    if ($nowId -eq "") { return $false }
    if ($recId -eq $nowId) { return $false }
    if ($recSource -eq "switch_home" -and $nowSource -eq "switch_home") { return $false }
    return $true
}

# The gantry point that puts nozzle n's tip over the top-camera point (tx, ty): G = X - top_link - off_n, in mm to the micron.
# $topLink and $off are @{ x; y }. Pure arithmetic: it moves nothing.
function Get-RunGantryPoint([double]$tx, [double]$ty, $topLink, $off) {
    return @{ x = [Math]::Round($tx - [double]$topLink.x - [double]$off.x, 3); y = [Math]::Round($ty - [double]$topLink.y - [double]$off.y, 3) }
}

# True when the gantry point is inside the soft limits (inclusive, as Start-GantryMoveTo compares them). $lim is
# @{ x_min; x_max; y_min; y_max }.
function Test-RunInLimits([double]$x, [double]$y, $lim) {
    return ($x -ge [double]$lim.x_min -and $x -le [double]$lim.x_max -and $y -ge [double]$lim.y_min -and $y -le [double]$lim.y_max)
}

# --- the stop poll -----------------------------------------------------------------------------------------------------------

# Asks the stop poll whether a STOP was carried out while the check ran (STOP DURING A CHECK, in the header). $poll is a scriptblock
# the caller handed over - the server's asks Test-StopRequested - or $null (a caller that does not poll, a test that has none), which
# is never a stop. The poll's LAST output is its answer and only the boolean true counts; whatever else it writes to the pipeline is
# not read as a stop. A poll that throws is not a stop either: the check reads and writes nothing, so going on is harmless, and
# Test-StopRequested records its own failures. This function carries out no stop: it asks, and the poll carries out what it finds.
# ⚠ Not a safety function. Residuals, restated: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers;
# no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits checked
# here live only in this host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief;
# the effect of 106r on a Z lift is unproven.
function Test-RunPlanStopTaken($poll) {
    if ($null -eq $poll) { return $false }
    $out = @()
    try { $out = @(& $poll) } catch { return $false }
    if ($out.Count -eq 0) { return $false }
    $last = $out[$out.Count - 1]
    return (($last -is [bool]) -and $last)
}

# The summary of an answer that carries no plan: every field there, all empty, so a reader of the answer never meets a missing one.
function New-RunPlanEmptySummary {
    return [ordered]@{ mode = ""; placements = 0; batches = 0; boards = 0; nozzles = @(); feeders = @(); skipped = 0; bottom_side = 0; positions = @(); positions_total = 0; positions_shown = 0; omitted = @{} }
}

# The result of a check a STOP ended: stopped = $true, no finding, nothing computed. It is not an answer about the plan, and the
# route does not send it as one: it refuses with run_plan_stopped.
function New-RunPlanStoppedAnswer {
    return [ordered]@{ kind = 'run_plan_check'; ok = $false; stopped = $true; problems = @(); warnings = @(); summary = (New-RunPlanEmptySummary) }
}

# --- the findings -----------------------------------------------------------------------------------------------------------

# A fresh list of findings. seen keeps one finding per (kind, code, key); counts and omitted keep the cap per code.
function New-RunPlanReport {
    $lim = Get-RunPlanLimits
    return @{
        problems = (New-Object System.Collections.ArrayList); warnings = (New-Object System.Collections.ArrayList)
        seen = @{}; counts = @{}; omitted = @{}; cap = [int]$lim.cap_per_code
    }
}

# Adds a finding unless the same (kind, code, key) is there already. A code past its cap is counted in omitted and not listed.
# $kind is 'problem' or 'warning'; $detail is a flat hashtable of the finding's args (scalars only: the answer is sent with a
# JSON depth of 5). Nothing is written to the pipeline.
function Add-RunPlanFinding($rep, [string]$kind, [string]$code, [string]$key, $detail) {
    $sk = $kind + '|' + $code + '|' + $key
    if ($rep.seen.ContainsKey($sk)) { return }
    $rep.seen[$sk] = $true
    $ck = $kind + '|' + $code
    $n = 0
    if ($rep.counts.ContainsKey($ck)) { $n = [int]$rep.counts[$ck] }
    $rep.counts[$ck] = $n + 1
    if ($n -ge [int]$rep.cap) {
        $o = 0
        if ($rep.omitted.ContainsKey($code)) { $o = [int]$rep.omitted[$code] }
        $rep.omitted[$code] = $o + 1
        return
    }
    $a = [ordered]@{}
    if ($null -ne $detail) { foreach ($k in $detail.Keys) { $a[[string]$k] = $detail[$k] } }
    $row = [ordered]@{ code = $code; args = $a }
    if ($kind -eq 'warning') { [void]$rep.warnings.Add($row) } else { [void]$rep.problems.Add($row) }
}

function Add-RunPlanProblem($rep, [string]$code, [string]$key, $detail) { Add-RunPlanFinding $rep 'problem' $code $key $detail }
function Add-RunPlanWarning($rep, [string]$code, [string]$key, $detail) { Add-RunPlanFinding $rep 'warning' $code $key $detail }

# --- the plan's shape ---------------------------------------------------------------------------------------------------------

# Checks the plan's shape and types, field by field: '' when it is a plan this server reads, else the first sentence. Every
# object has its known keys and no others - so a plan that carries a gantry position, or any field this server does not know, is
# refused rather than ignored - and every field the plan must hold is required (a missing value is never read as 0). What the
# values MEAN (a nozzle that is not fitted, a feeder that is not taught, a batch that is too big) is Test-RunPlanAgainst's.
# A reference is compared EXACTLY (upper and lower case differ: C1 and c1 are two references, as the page keeps them).
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers;
# no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits checked
# here live only in this host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief;
# the effect of 106r on a Z lift is unproven.
function Test-RunPlanShape($plan, $poll = $null, $stoppedRef = $null) {
    $lim = Get-RunPlanLimits
    $pollEvery = [int]$lim.poll_every
    if (-not (Test-RunObject $plan)) { return "the plan is not an object" }
    $why = Test-CycleKnownKeys $plan @('v', 'run_uid', 'job', 'mode', 'settings', 'fiducials', 'placements', 'batches', 'skipped') ""
    if ($why) { return $why }
    $why = Test-CycleRequired $plan @('v', 'run_uid', 'job', 'mode', 'settings', 'fiducials', 'placements', 'batches') ""
    if ($why) { return $why }
    if (-not (Test-RunNumber (Get-CycleValue $plan 'v') 1 1 $true)) { return "v must be 1" }
    $uid = Get-CycleValue $plan 'run_uid'
    if (-not (($uid -is [string]) -and [regex]::IsMatch([string]$uid, '^[0-9A-Za-z][0-9A-Za-z._:-]{7,63}$'))) { return "run_uid must be 8 to 64 letters, digits, dots, dashes, colons or underscores" }
    $why = Test-CycleChoice $plan 'mode' (Get-RunPlanModes)
    if ($why) { return $why }

    $job = Get-CycleValue $plan 'job'
    if (-not (Test-RunObject $job)) { return "job is not an object" }
    $why = Test-CycleKnownKeys $job @('name', 'sha256') "job."
    if ($why) { return $why }
    $why = Test-CycleRequired $job @('name', 'sha256') "job."
    if ($why) { return $why }
    if (-not (Test-RunText (Get-CycleValue $job 'name') 0 $lim.max_name)) { return ("job.name must be text of at most " + $lim.max_name + " characters") }
    $sha = Get-CycleValue $job 'sha256'
    if (-not (($sha -is [string]) -and [regex]::IsMatch([string]$sha, '^[0-9a-f]{64}$'))) { return "job.sha256 must be 64 lower-case hexadecimal digits" }

    $st = Get-CycleValue $plan 'settings'
    if (-not (Test-RunObject $st)) { return "settings is not an object" }
    $why = Test-CycleKnownKeys $st @('batch', 'pause_each', 'part_check') "settings."
    if ($why) { return $why }
    $why = Test-CycleRequired $st @('batch', 'pause_each', 'part_check') "settings."
    if ($why) { return $why }
    if (-not (Test-RunNumber (Get-CycleValue $st 'batch') 1 $lim.max_batch $true)) { return ("settings.batch must be a whole number from 1 to " + $lim.max_batch) }
    if (-not ((Get-CycleValue $st 'pause_each') -is [bool])) { return "settings.pause_each must be true or false" }
    $why = Test-CycleChoice $st 'part_check' @('off', 'on')
    if ($why) { return ("settings." + $why) }

    $fid = Get-CycleValue $plan 'fiducials'
    if (-not (Test-RunObject $fid)) { return "fiducials is not an object" }
    $why = Test-CycleKnownKeys $fid @('dx', 'dy', 'theta_deg', 'datum_id', 'source') "fiducials."
    if ($why) { return $why }
    $why = Test-CycleRequired $fid @('dx', 'dy', 'theta_deg', 'datum_id', 'source') "fiducials."
    if ($why) { return $why }
    if (-not (Test-RunNumber (Get-CycleValue $fid 'dx') -1000 1000)) { return "fiducials.dx must be a number from -1000 to 1000" }
    if (-not (Test-RunNumber (Get-CycleValue $fid 'dy') -1000 1000)) { return "fiducials.dy must be a number from -1000 to 1000" }
    if (-not (Test-RunNumber (Get-CycleValue $fid 'theta_deg') -180 180)) { return "fiducials.theta_deg must be a number from -180 to 180" }
    $fd = Get-CycleValue $fid 'datum_id'
    if ($null -ne $fd -and -not (Test-RunText $fd 0 $lim.max_text)) { return "fiducials.datum_id must be text or null" }
    $why = Test-CycleChoice $fid 'source' @('none', 'panel', 'each')
    if ($why) { return ("fiducials." + $why) }
    if ((Get-CycleValue $fid 'source') -ceq 'none') {
        if ([double](Get-CycleValue $fid 'dx') -ne 0 -or [double](Get-CycleValue $fid 'dy') -ne 0 -or [double](Get-CycleValue $fid 'theta_deg') -ne 0) { return "fiducials.source is none, so dx, dy and theta_deg must be 0" }
    }

    $pl = Get-RunField $plan 'placements'
    if (-not (Test-RunList $pl)) { return "placements is not a list" }
    $count = @($pl).Count
    if ($count -lt 1) { return "the plan has no placements" }
    if ($count -gt $lim.max_placements) { return ("the plan has " + $count + " placements, more than " + $lim.max_placements) }
    $known = @('idx', 'board_k', 'ref', 'pkg', 'side', 'feeder', 'nozzle', 'x_mm', 'y_mm', 'rot_deg')
    $maxFeeder = 80
    if ($null -ne $cycleFeederCount -and [int]$cycleFeederCount -ge 1) { $maxFeeder = [int]$cycleFeederCount }
    $seenRef = New-Object System.Collections.Hashtable ([System.StringComparer]::Ordinal)
    $prev = -1.0
    $i = 0
    foreach ($p in $pl) {
        $w = "placements[" + $i + "]"
        if (-not (Test-RunObject $p)) { return ($w + " is not an object") }
        $keys = Get-CycleKeys $p
        $fast = ($keys.Count -eq $known.Count)
        if ($fast) { foreach ($k in $known) { if ($keys -cnotcontains $k) { $fast = $false; break } } }
        if (-not $fast) {
            $why = Test-CycleKnownKeys $p $known ($w + ".")
            if ($why) { return $why }
            $why = Test-CycleRequired $p $known ($w + ".")
            if ($why) { return $why }
        }
        if (-not (Test-RunNumber $p.idx 0 1000000 $true)) { return ($w + ".idx must be a whole number from 0 to 1000000") }
        if ([double]$p.idx -le $prev) { return ($w + ".idx must be greater than the one before it: the placements keep the job's order") }
        $prev = [double]$p.idx
        if (-not (Test-RunNumber $p.board_k 0 999 $true)) { return ($w + ".board_k must be a whole number from 0 to 999") }
        if (-not (Test-RunText $p.ref 1 $lim.max_text)) { return ($w + ".ref must be text of 1 to " + $lim.max_text + " characters") }
        if (-not (Test-RunText $p.pkg 1 $lim.max_text)) { return ($w + ".pkg must be text of 1 to " + $lim.max_text + " characters") }
        if (-not (($p.side -is [string]) -and (@('top', 'bottom') -ccontains [string]$p.side))) { return ($w + ".side must be top or bottom") }
        if (-not (Test-RunNumber $p.feeder 1 $maxFeeder $true)) { return ($w + ".feeder must be a whole number from 1 to " + $maxFeeder) }
        if (-not (Test-RunNumber $p.nozzle 1 12 $true)) { return ($w + ".nozzle must be a whole number from 1 to 12") }
        if (-not (Test-RunNumber $p.x_mm -10000 10000)) { return ($w + ".x_mm must be a number from -10000 to 10000") }
        if (-not (Test-RunNumber $p.y_mm -10000 10000)) { return ($w + ".y_mm must be a number from -10000 to 10000") }
        if (-not (Test-RunNumber $p.rot_deg -360 360)) { return ($w + ".rot_deg must be a number from -360 to 360") }
        $rk = [string][int]$p.board_k + "|" + [string]$p.ref
        if ($seenRef.ContainsKey($rk)) { return ($w + " places " + (Limit-CycleText $p.ref) + " on board " + [int]$p.board_k + " a second time (references are compared exactly, upper and lower case differ)") }
        $seenRef[$rk] = $true
        $i++
        # The placements are the long part of the shape check (about a millisecond each on the machine PC's class of hardware), so the
        # stop poll is asked here too, once for every poll_every placements, when the caller handed one over. A STOP sets the caller's
        # [ref] and the check returns "" at once (a stopped check has no verdict on the shape).
        if ($null -ne $poll -and $null -ne $stoppedRef -and ($i % $pollEvery) -eq 0 -and (Test-RunPlanStopTaken $poll)) { $stoppedRef.Value = $true; return "" }
    }

    $bs = Get-RunField $plan 'batches'
    if (-not (Test-RunList $bs)) { return "batches is not a list" }
    if (@($bs).Count -gt $count) { return "batches has more batches than the plan has placements" }
    $bi = 0
    foreach ($b in $bs) {
        $w = "batches[" + $bi + "]"
        if (-not (Test-RunList $b)) { return ($w + " is not a list") }
        if (@($b).Count -gt $lim.max_batch) { return ($w + " holds more than " + $lim.max_batch + " placements") }
        foreach ($x in $b) { if (-not (Test-RunNumber $x 0 1000000 $true)) { return ($w + " holds something that is not a placement number") } }
        $bi++
    }

    if ((Get-CycleKeys $plan) -ccontains 'skipped') {
        $sk = Get-RunField $plan 'skipped'
        if (-not (Test-RunList $sk)) { return "skipped is not a list" }
        if (@($sk).Count -gt $lim.max_skipped) { return ("skipped has more than " + $lim.max_skipped + " entries") }
        $si = 0
        foreach ($s in $sk) {
            $w = "skipped[" + $si + "]"
            if (-not (Test-RunObject $s)) { return ($w + " is not an object") }
            $why = Test-CycleKnownKeys $s @('board_k', 'ref', 'side') ($w + ".")
            if ($why) { return $why }
            $why = Test-CycleRequired $s @('board_k', 'ref', 'side') ($w + ".")
            if ($why) { return $why }
            if (-not (Test-RunNumber $s.board_k 0 999 $true)) { return ($w + ".board_k must be a whole number from 0 to 999") }
            if (-not (Test-RunText $s.ref 1 $lim.max_text)) { return ($w + ".ref must be text of 1 to " + $lim.max_text + " characters") }
            if (-not (($s.side -is [string]) -and (@('top', 'bottom') -ccontains [string]$s.side))) { return ($w + ".side must be top or bottom") }
            $si++
        }
    }
    return ""
}

# The batches against the placements: '' when they are valid, else @{ batch (1-based); why }. A batch is one to settings.batch
# placements with different nozzles (a head holds one part per nozzle), the batches together name every placement once, and in
# the placements' own order (the job's CSV order). A batch may cross from one board of a panel to the next - the page does not
# build one that does, and the server does not need it not to.
function Test-RunPlanBatches($placements, $batches, [int]$size) {
    $bad = $null
    $byIdx = @{}
    foreach ($p in $placements) { $byIdx[[int]$p.idx] = $p }
    $flat = New-Object System.Collections.ArrayList
    $seenIdx = @{}
    $bi = 0
    foreach ($b in $batches) {
        $bi++
        $items = @($b)
        if ($items.Count -eq 0) { return @{ batch = $bi; why = "batch " + $bi + " is empty" } }
        if ($items.Count -gt $size) { return @{ batch = $bi; why = "batch " + $bi + " holds " + $items.Count + " placements, more than the batch size " + $size } }
        $nz = @{}
        foreach ($x in $items) {
            $ix = [int]$x
            if (-not $byIdx.ContainsKey($ix)) { return @{ batch = $bi; why = "batch " + $bi + " names placement " + $ix + ", which is not in the plan" } }
            if ($seenIdx.ContainsKey($ix)) { return @{ batch = $bi; why = "placement " + $ix + " (" + (Limit-CycleText $byIdx[$ix].ref) + ") is in two batches" } }
            $seenIdx[$ix] = $true
            $n = [int]$byIdx[$ix].nozzle
            if ($nz.ContainsKey($n)) { return @{ batch = $bi; why = "batch " + $bi + " uses nozzle " + $n + " twice (" + (Limit-CycleText $nz[$n]) + " and " + (Limit-CycleText $byIdx[$ix].ref) + ")" } }
            $nz[$n] = [string]$byIdx[$ix].ref
            [void]$flat.Add($ix)
        }
    }
    $pi = 0
    foreach ($p in $placements) {
        $ix = [int]$p.idx
        if (-not $seenIdx.ContainsKey($ix)) { return @{ batch = [Math]::Max(1, $bi); why = "placement " + $ix + " (" + (Limit-CycleText $p.ref) + ") is in no batch" } }
        if ($flat[$pi] -ne $ix) { return @{ batch = [Math]::Max(1, $bi); why = "the batches do not keep the placements' order (placement " + $ix + " comes out of turn)" } }
        $pi++
    }
    return $null
}

# --- the facts the check reads ---------------------------------------------------------------------------------------------

# Why the head board is not known to answer, from what the TICK last heard - without sending anything. Get-HeadBoardProblem asks
# its own question by pinging when the tick's answer is stale; a check that "sends nothing" must not, so a stale or missing
# answer is itself the problem. '' when the board answered in the last $script:headPingTrustMs (5 s). Reads only. A ping that came
# back says the board's network stack answers; it says nothing about its lifts.
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers;
# no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits checked
# here live only in this host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief;
# the effect of 106r on a Z lift is unproven.
function Get-RunPlanHeadProblem {
    $port = Get-BoardPortProblem $HeadIp
    if ($port) { return $port }
    $now = $null
    try { $now = [double](Get-MonoMs) } catch { $now = $null }
    $hp = $script:headPing
    $trust = 5000.0
    if ($script:headPingTrustMs) { $trust = [double]$script:headPingTrustMs }
    if ($null -eq $hp -or $null -eq $now) { return "no answer to the tick's ping of the head board has been read yet" }
    if ($null -ne $hp.seenMs -and ($now - [double]$hp.seenMs) -lt $trust) { return "" }
    if ($null -ne $hp.checkedMs -and [string]$hp.status -ne 'Success') { return (Get-HeadPingProblemText ([string]$hp.status)) }
    return "the head board has not answered the tick's ping in the last " + ([Math]::Round($trust / 1000.0, 1).ToString([System.Globalization.CultureInfo]::InvariantCulture)) + " s"
}

# Everything Test-RunPlanAgainst needs from the live server, read once and handed over as plain data, so the check itself touches
# no global and a test hands it any state. Reads only: files (nozzle-calibration.json, feeders.json, cycle.json) and the
# server's own variables - the state the tick last left, up to a second old while the machine is live, since the route does not run
# Sync-Hardware-State - plus the gate Get-GantryReadyProblem, which asks the ZMC ?IDLE (two read-only queries, up to 1000 ms each
# when the ZMC does not answer). It sends no datagram to a board and no motion.
# The vendor boards acknowledge nothing, so what is read about them is what the SERVER heard, never a reply to this check:
#   - the head board: the tick's last answer to its ping, and head_needs_reset (the board announced itself again after this session's reset);
#   - the gantry board (feeders, vacuum pump, conveyor, clamp): gantry_board_restarted (it announced itself again after this session's
#     init of it, so the parameter set its handshake pushes is gone) and gantry_stream_silent (its position stream, heard before this
#     session, has gone quiet for over a second). A gantry board never heard this session is not flagged: there is nothing to compare with.
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers;
# no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits checked
# here live only in this host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief;
# the effect of 106r on a Z lift is unproven.
function Get-RunPlanFacts {
    $f = [ordered]@{}
    $f.run_active = $false
    if (Get-Command Test-RunActive -ErrorAction SilentlyContinue) { $f.run_active = [bool](Test-RunActive) }
    $f.homing_active = [bool]$machineState.homing_active
    # A STOP pending or holding the machine is named first, then the gate every gantry motion passes, then an off-target move.
    $g = Get-StopRefusal
    if ($null -eq $g) { $g = Get-GantryReadyProblem }
    if ($null -eq $g) { $g = Get-GantryOffTargetRefusal }
    $f.gantry_problem = $g
    $f.head_rebooted = [bool]$machineState.head_needs_reset
    $f.head_problem = [string](Get-RunPlanHeadProblem)
    $f.gantry_board_restarted = [bool]$machineState.gantry_board_restarted
    $f.gantry_restarted_at = [string]$machineState.gantry_restarted_at
    $f.gantry_stream_silent = [bool]$machineState.gantry_stream_silent
    $f.gantry_stream_age_ms = $machineState.gantry_stream_age_ms
    $f.nozzle_count = [int]$headCfg.nozzle_count
    $f.nozzle_letters = @($nozzleLetters.Keys | ForEach-Object { [int]$_ })
    $f.z_homed = [bool]$machineState.z_homed
    $f.z_unhomed = @($machineState.z_unhomed | ForEach-Object { [int]$_ })
    $f.datum_id = [string]$machineState.datum_id
    $f.datum_source = [string]$machineState.datum_source
    $f.limits = @{ x_min = [double]$cal.x_min_safe_mm; x_max = [double]$cal.x_max_safe_mm; y_min = [double]$cal.y_min_safe_mm; y_max = [double]$cal.y_max_safe_mm }
    $f.z_max_mm = [double]$headCfg.z_max_down_mm
    $f.calib = Read-CalibFile
    $f.cycle = Get-CycleFileState
    $f.feeders = Get-FeedersFileState
    $f.z_timing_source = [string]$zTimingCfg.source
    return $f
}

# --- the check ---------------------------------------------------------------------------------------------------------------

# Checks a run plan against the facts and works out every gantry position. Returns
#   @{ kind = 'run_plan_check'; ok; problems = [{ code; args }]; warnings = [{ code; args }]; summary }
# ok is true when there is no problem. Pure: it reads $plan and $facts only, writes nothing and sends nothing, so a test hands it
# any state. $facts.stop_poll, when the caller gave one, is asked before anything is read and every poll_every placements; a STOP it
# reports ends the check with stopped = $true (STOP DURING A CHECK, in the header). Which check applies in which mode:
#   all modes     - the machine (run, homing, gantry gate, head), the nozzles (fitted, homed, tip), the calibration (readable,
#                   nozzle_1 frame, top_link, offsets), the feeders' taught places, the batches, bottom-side parts, the soft
#                   limits of every pick point and (air, production) place point
#   pick modes    - (pick_to_reject, production) the gantry board (it restarted; its position stream is silent), the feeder's kind
#                   and pick depth, a reject station for pick_to_reject
#   production    - the board surface, the touched area, the package thickness
#   air           - a depth that cannot be worked out is a warning (air_depth_unknown): the nozzle does not go down there
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock;
# no controller- or drive-enforced travel limit (the soft limits checked here live only in this host); racking (Y1 against Y2)
# undetected; the vendor boards acknowledge nothing, so a depth is one that would be commanded, never one that was reached; the
# effect of 106r on a Z lift is unproven.
function Test-RunPlanAgainst($plan, $facts) {
    $rep = New-RunPlanReport
    $lim = Get-RunPlanLimits
    $poll = $null
    if ($facts -is [System.Collections.IDictionary] -and $facts.Contains('stop_poll')) { $poll = $facts['stop_poll'] }
    $pollEvery = [int]$lim.poll_every
    $shapeStopped = $false
    $shape = Test-RunPlanShape $plan $poll ([ref]$shapeStopped)
    if ($shapeStopped) { return (New-RunPlanStoppedAnswer) }
    if ($shape) {
        Add-RunPlanProblem $rep 'plan_invalid' '' @{ why = $shape }
        return [ordered]@{
            kind = 'run_plan_check'; ok = $false; stopped = $false; problems = @($rep.problems.ToArray()); warnings = @()
            summary = (New-RunPlanEmptySummary)
        }
    }

    # The shape check polled while it read the placements; the next ask is here, once the shape is known to be good.
    if (Test-RunPlanStopTaken $poll) { return (New-RunPlanStoppedAnswer) }
    $mode = [string]$plan.mode
    $pickMode = ($mode -ne 'air')
    $placements = @($plan.placements)
    $batchSize = [int]$plan.settings.batch
    $partCheck = [string]$plan.settings.part_check
    $nowId = [string]$facts.datum_id
    $nowSource = [string]$facts.datum_source
    $zmax = [double]$facts.z_max_mm

    # The nozzles and the feeders the plan uses, and the boards it covers.
    $nozzles = @($placements | ForEach-Object { [int]$_.nozzle } | Sort-Object -Unique)
    $feederList = @($placements | ForEach-Object { [int]$_.feeder } | Sort-Object -Unique)
    $boards = @($placements | ForEach-Object { [int]$_.board_k } | Sort-Object -Unique)

    # --- the machine ---
    if ($facts.run_active) { Add-RunPlanProblem $rep 'run_active' '' @{} }
    if ($facts.homing_active) { Add-RunPlanProblem $rep 'homing_active' '' @{} }
    if ($null -ne $facts.gantry_problem) {
        $gp = $facts.gantry_problem
        Add-RunPlanProblem $rep 'gantry_not_ready' '' @{ why = [string]$gp.text; gate = [string]$gp.code }
    }
    if ($facts.head_rebooted) { Add-RunPlanProblem $rep 'head_rebooted' '' @{} }
    if ([string]$facts.head_problem -ne "") { Add-RunPlanProblem $rep 'head_unreachable' '' @{ why = [string]$facts.head_problem } }
    # The gantry board owns the feeders and the vacuum pump, so only the modes that pick depend on it. It acknowledges nothing: what
    # is checked is what the server HEARD (a second announcement, a stream gone quiet), and a board it never heard is not flagged.
    if ($pickMode) {
        if ($facts.gantry_board_restarted) { Add-RunPlanProblem $rep 'gantry_board_restarted' '' @{ at = [string]$facts.gantry_restarted_at } }
        if ($facts.gantry_stream_silent) {
            $silentAge = $null
            if ($null -ne $facts.gantry_stream_age_ms) { $silentAge = [int]$facts.gantry_stream_age_ms }
            Add-RunPlanProblem $rep 'gantry_board_silent' '' @{ age_ms = $silentAge }
        }
    }

    # --- the nozzles ---
    foreach ($n in $nozzles) {
        $fitted = (($n -le [int]$facts.nozzle_count) -and (@($facts.nozzle_letters) -contains $n))
        if (-not $fitted) { Add-RunPlanProblem $rep 'nozzle_not_fitted' ([string]$n) @{ nozzle = $n }; continue }
        if ((-not $facts.z_homed) -or (@($facts.z_unhomed) -contains $n)) { Add-RunPlanProblem $rep 'nozzle_unhomed' ([string]$n) @{ nozzle = $n } }
    }

    # --- the calibration: top_link and each nozzle's offset, in the nozzle_1 frame ---
    $topLink = $null
    $offsets = @{}
    $calib = $facts.calib
    $calibData = $null
    if ($null -ne $calib) { $calibData = $calib.data }
    if ($null -eq $calib -or [string]$calib.problem -ne "") {
        $why = "nozzle-calibration.json could not be read"
        if ($null -ne $calib -and [string]$calib.problem -ne "") { $why = [string]$calib.problem }
        Add-RunPlanProblem $rep 'calib_unreadable' '' @{ why = $why }
    } elseif ($null -eq $calibData) {
        Add-RunPlanProblem $rep 'calib_unreadable' '' @{ why = "there is no nozzle-calibration.json, so no nozzle's place on the board is known" }
    } else {
        $frame = Get-CalibFrame $calibData
        if ($frame -ne 'nozzle_1') {
            Add-RunPlanProblem $rep 'calib_frame' '' @{ frame = [string]$frame }
        } else {
            $tl = $calibData.top_link
            if ($null -eq $tl -or -not ((Test-FiniteNumber $tl.x_mm 1000) -and (Test-FiniteNumber $tl.y_mm 1000))) {
                Add-RunPlanProblem $rep 'top_link_missing' '' @{}
            } else {
                $topLink = @{ x = [double]$tl.x_mm; y = [double]$tl.y_mm }
            }
            foreach ($n in $nozzles) {
                $nz = $null
                if ($calibData.nozzles) { $nz = $calibData.nozzles."$n" }
                if ($null -eq $nz -or -not ((Test-FiniteNumber $nz.offset_x_mm 1000) -and (Test-FiniteNumber $nz.offset_y_mm 1000))) {
                    Add-RunPlanProblem $rep 'offset_missing' ([string]$n) @{ nozzle = $n }
                } else {
                    $offsets[$n] = @{ x = [double]$nz.offset_x_mm; y = [double]$nz.offset_y_mm; measured = ($nz.calibrated -eq $true) }
                }
            }
        }
    }
    $canPlace = ($null -ne $topLink)

    # --- the cycle data and the feeders ---
    $cycleOk = $false
    $cycle = $null
    if ($null -eq $facts.cycle -or [string]$facts.cycle.problem -ne "") {
        $why = "cycle.json could not be read"
        if ($null -ne $facts.cycle -and [string]$facts.cycle.problem -ne "") { $why = [string]$facts.cycle.problem }
        Add-RunPlanProblem $rep 'cycle_unreadable' '' @{ why = $why }
    } else {
        $cycleOk = $true
        $cycle = $facts.cycle.data
    }
    $feedersOk = $false
    $feederMap = $null
    if ($null -eq $facts.feeders -or [string]$facts.feeders.problem -ne "") {
        $why = "feeders.json could not be read"
        if ($null -ne $facts.feeders -and [string]$facts.feeders.problem -ne "") { $why = [string]$facts.feeders.problem }
        Add-RunPlanProblem $rep 'feeders_unreadable' '' @{ why = $why }
    } else {
        $feedersOk = $true
        $feederMap = $facts.feeders.data.feeders
    }

    # --- tips ---
    if ($cycleOk) {
        foreach ($n in $nozzles) {
            $tip = Get-TipDelta $n $cycle
            if ($tip.problem) { Add-RunPlanProblem $rep 'nozzle_tip_unknown' ([string]$n) @{ nozzle = $n; ref_nozzle = [int]$cycle.ref_nozzle } }
        }
    }

    # --- the feeders: taught place, enabled, kind, pick depth ---
    $feederRec = @{}
    $feederTaught = @{}
    $pickDepth = @{}
    $airPickUnknown = New-Object System.Collections.ArrayList
    if ($feedersOk) {
        foreach ($fd in $feederList) {
            $rec = $null
            if ($feederMap.Contains([string]$fd)) { $rec = $feederMap[[string]$fd] }
            $feederRec[$fd] = $rec
            $taught = ($null -ne $rec -and $null -ne $rec.x_mm -and $null -ne $rec.y_mm)
            $feederTaught[$fd] = $taught
            if (-not $taught) { Add-RunPlanProblem $rep 'feeder_not_taught' ([string]$fd) @{ feeder = $fd } }
            if ($null -ne $rec -and -not [bool]$rec.enabled) { Add-RunPlanProblem $rep 'feeder_disabled' ([string]$fd) @{ feeder = $fd } }
            if ($pickMode -and $null -ne $rec -and [string]$rec.kind -cne 'pneumatic') { Add-RunPlanProblem $rep 'feeder_kind_unknown' ([string]$fd) @{ feeder = $fd } }
        }
        if ($cycleOk) {
            $pairs = @{}
            foreach ($p in $placements) {
                $fd = [int]$p.feeder; $n = [int]$p.nozzle
                $pk = [string]$fd + "|" + [string]$n
                if ($pairs.ContainsKey($pk)) { continue }
                $pairs[$pk] = $true
                $rec = $feederRec[$fd]
                if ($null -eq $rec) { continue }
                $d = Get-PickDepth $rec $n $cycle $zmax
                if ($d.problem -eq 'pick_depth_missing') {
                    if ($pickMode) { Add-RunPlanProblem $rep 'feeder_depth_unknown' ([string]$fd) @{ feeder = $fd } }
                    elseif ($airPickUnknown -notcontains $fd) { [void]$airPickUnknown.Add($fd) }
                } elseif ($d.problem -eq 'depth_over_max') {
                    Add-RunPlanProblem $rep 'depth_over_max' ("pick|" + $pk) @{ where = 'pick'; feeder = $fd; nozzle = $n; why = [string]$d.why }
                } elseif ($d.problem -eq 'depth_not_below_home') {
                    Add-RunPlanProblem $rep 'depth_not_below_home' ("pick|" + $pk) @{ where = 'pick'; feeder = $fd; nozzle = $n; why = [string]$d.why }
                } elseif ($d.problem -eq "") {
                    $pickDepth[$pk] = [double]$d.mm
                }
            }
        }
    }

    # --- the reject station ---
    $rejectG = @{}
    $rejectInfo = $null
    $needReject = ($mode -eq 'pick_to_reject') -or ($partCheck -eq 'on')
    if ($needReject -and $cycleOk) {
        $rj = $cycle.reject
        if ($null -eq $rj) {
            Add-RunPlanProblem $rep 'reject_not_taught' 'station' @{ missing = 'station' }
        } else {
            $rejectInfo = @{ x_mm = [double]$rj.x_mm; y_mm = [double]$rj.y_mm; drop_depth_mm = $null; datum_id = [string]$rj.datum_id; datum_source = [string]$rj.datum_source }
            if ($null -eq $rj.drop_depth_mm) {
                Add-RunPlanProblem $rep 'reject_not_taught' 'drop_depth' @{ missing = 'drop_depth' }
            } else {
                $rejectInfo.drop_depth_mm = [double]$rj.drop_depth_mm
                if ([double]$rj.drop_depth_mm -gt $zmax) { Add-RunPlanProblem $rep 'depth_over_max' 'reject' @{ where = 'reject'; why = "the reject drop depth " + (Format-CycleNum $rj.drop_depth_mm) + " mm is deeper than z_max_down_mm " + (Format-CycleNum $zmax) } }
                else {
                    # The step that drops a part (step 20) has not been written, and the drop depth does not say which nozzle it is referred to.
                    # So the check refuses if EITHER reading would go past the limit: the depth as taught, and the depth plus this nozzle's tip
                    # delta when the delta makes it deeper (the pick and place depths both add it). A nozzle with no tip delta is
                    # nozzle_tip_unknown already.
                    foreach ($n in $nozzles) {
                        $tipR = Get-TipDelta $n $cycle
                        if ($tipR.problem -ne "" -or [double]$tipR.mm -le 0) { continue }
                        $deep = [double]$rj.drop_depth_mm + [double]$tipR.mm
                        if ($deep -gt $zmax) { Add-RunPlanProblem $rep 'depth_over_max' ("reject|" + $n) @{ where = 'reject'; nozzle = $n; why = "the reject drop depth " + (Format-CycleNum $rj.drop_depth_mm) + " mm plus nozzle " + $n + "'s tip delta " + (Format-CycleNum ([Math]::Round([double]$tipR.mm, 3))) + " mm is " + (Format-CycleNum ([Math]::Round($deep, 3))) + " mm, deeper than z_max_down_mm " + (Format-CycleNum $zmax) } }
                    }
                }
            }
            if ($canPlace) {
                foreach ($n in $nozzles) {
                    if (-not $offsets.ContainsKey($n)) { continue }
                    $g = Get-RunGantryPoint ([double]$rj.x_mm) ([double]$rj.y_mm) $topLink $offsets[$n]
                    $rejectG[$n] = $g
                    if (-not (Test-RunInLimits $g.x $g.y $facts.limits)) { Add-RunPlanProblem $rep 'target_outside_limits' ("reject|" + $n) @{ where = 'reject'; nozzle = $n; x_mm = $g.x; y_mm = $g.y } }
                }
            }
        }
    }
    if ($partCheck -eq 'on') { Add-RunPlanProblem $rep 'part_check_unavailable' '' @{} }

    # --- the board surface ---
    $plane = $null
    $planeReason = ""
    if ($cycleOk -and ($mode -eq 'production' -or $mode -eq 'air')) {
        $plane = Get-BoardPlane $cycle $nowId
        if ($plane.problem) {
            $planeReason = [string]$plane.problem
            if ($mode -eq 'production') {
                $reason = 'insufficient'
                if ($plane.problem -eq 'board_degenerate') { $reason = 'collinear' }
                Add-RunPlanProblem $rep 'board_not_touched' '' @{ reason = $reason; used = [int]$plane.used; untipped = [int]$plane.untipped; why = [string]$plane.why }
            }
            $plane = $null
        }
    }

    # --- each placement: positions, depths, the soft limits ---
    $positions = New-Object System.Collections.ArrayList
    $pickG = @{}
    $airPlaceUnknown = @{}
    $rMoves = 0
    $bottom = 0
    $nominalPkgs = @{}
    $polled = 0
    foreach ($p in $placements) {
        $polled++
        if (($polled % $pollEvery) -eq 0 -and (Test-RunPlanStopTaken $poll)) { return (New-RunPlanStoppedAnswer) }
        $idx = [int]$p.idx; $n = [int]$p.nozzle; $fd = [int]$p.feeder; $ref = [string]$p.ref
        $row = [ordered]@{ idx = $idx; ref = $ref; board_k = [int]$p.board_k; nozzle = $n; feeder = $fd; pick_x = $null; pick_y = $null; place_x = $null; place_y = $null; pick_depth_mm = $null; place_depth_mm = $null; r_delta_deg = $null }
        if ([string]$p.side -ceq 'bottom') {
            $bottom++
            Add-RunPlanProblem $rep 'bottom_side_part' ([string]$idx) @{ idx = $idx; ref = $ref; board_k = [int]$p.board_k }
            [void]$positions.Add($row)
            continue
        }
        $rec = $feederRec[$fd]
        $off = $null
        if ($offsets.ContainsKey($n)) { $off = $offsets[$n] }
        $pocket = 0.0
        if ($null -ne $rec -and $null -ne $rec.pocket_angle_deg) { $pocket = [double]$rec.pocket_angle_deg }
        $delta = Get-RunAngleDelta ([double]$p.rot_deg) $pocket
        $row.r_delta_deg = [Math]::Round($delta, 4)
        if ($mode -ne 'pick_to_reject' -and [Math]::Abs($delta) -gt 1e-9) { $rMoves++ }
        $pk = [string]$fd + "|" + [string]$n
        # the pick point: the feeder's taught top-camera point, turned into the gantry point for this nozzle
        if ($canPlace -and $null -ne $off -and $feederTaught[$fd]) {
            if (-not $pickG.ContainsKey($pk)) {
                $g = Get-RunGantryPoint ([double]$rec.x_mm) ([double]$rec.y_mm) $topLink $off
                $pickG[$pk] = $g
                if (-not (Test-RunInLimits $g.x $g.y $facts.limits)) { Add-RunPlanProblem $rep 'target_outside_limits' ("pick|" + $pk) @{ where = 'pick'; feeder = $fd; nozzle = $n; x_mm = $g.x; y_mm = $g.y } }
            }
            $row.pick_x = $pickG[$pk].x; $row.pick_y = $pickG[$pk].y
        }
        if ($pickDepth.ContainsKey($pk)) { $row.pick_depth_mm = [Math]::Round([double]$pickDepth[$pk], 3) }
        # the place point (air and production visit it; pick_to_reject goes to the reject station instead)
        if ($mode -ne 'pick_to_reject') {
            if ($canPlace -and $null -ne $off) {
                $g = Get-RunGantryPoint ([double]$p.x_mm) ([double]$p.y_mm) $topLink $off
                $row.place_x = $g.x; $row.place_y = $g.y
                if (-not (Test-RunInLimits $g.x $g.y $facts.limits)) { Add-RunPlanProblem $rep 'target_outside_limits' ("place|" + $idx) @{ where = 'place'; idx = $idx; ref = $ref; nozzle = $n; x_mm = $g.x; y_mm = $g.y } }
            }
            # the place depth, from the board surface fitted once for the whole plan
            if ($cycleOk -and $null -ne $plane) {
                $d = Get-PlaceDepthOnPlane $n ([double]$p.x_mm) ([double]$p.y_mm) ([string]$p.pkg) $cycle $zmax $plane $nowId
                if ($d.problem -eq "") {
                    $row.place_depth_mm = [double]$d.mm
                    if ($mode -eq 'production' -and [string]$cycle.packages[[string]$p.pkg].source -eq 'nominal') { $nominalPkgs[[string]$p.pkg] = $true }
                } elseif ($d.problem -eq 'package_unknown') {
                    if ($mode -eq 'production') { Add-RunPlanProblem $rep 'package_thickness_unknown' ([string]$p.pkg) @{ pkg = [string]$p.pkg; ref = $ref } }
                    else { $airPlaceUnknown['package_unknown'] = 1 + [int]$airPlaceUnknown['package_unknown'] }
                } elseif ($d.problem -eq 'place_outside_touched_area') {
                    if ($mode -eq 'production') { Add-RunPlanProblem $rep 'place_outside_touched_area' ([string]$idx) @{ idx = $idx; ref = $ref; why = [string]$d.why } }
                    else { $airPlaceUnknown['place_outside_touched_area'] = 1 + [int]$airPlaceUnknown['place_outside_touched_area'] }
                } elseif ($d.problem -eq 'depth_over_max') {
                    Add-RunPlanProblem $rep 'depth_over_max' ("place|" + $idx) @{ where = 'place'; idx = $idx; ref = $ref; nozzle = $n; why = [string]$d.why }
                } elseif ($d.problem -eq 'depth_not_below_home') {
                    Add-RunPlanProblem $rep 'depth_not_below_home' ("place|" + $idx) @{ where = 'place'; idx = $idx; ref = $ref; nozzle = $n; why = [string]$d.why }
                }
                # tip_unknown is reported once per nozzle above (nozzle_tip_unknown); target_not_number cannot happen after the shape check.
            }
        }
        [void]$positions.Add($row)
    }
    if ($mode -eq 'air') {
        if ($planeReason -ne "") { $airPlaceUnknown[$planeReason] = [int]$placements.Count }
    }

    # --- the batches ---
    if (Test-RunPlanStopTaken $poll) { return (New-RunPlanStoppedAnswer) }
    $bt = Test-RunPlanBatches $placements @($plan.batches) $batchSize
    if ($null -ne $bt) { Add-RunPlanProblem $rep 'batch_invalid' '' @{ batch = [int]$bt.batch; why = [string]$bt.why } }

    # --- the warnings: accuracy items, never blocking ---
    $fid = $plan.fiducials
    if ([string]$fid.source -ceq 'none') {
        Add-RunPlanWarning $rep 'no_fiducials' '' @{}
    } elseif ($nowId -ne "" -and [string]$fid.datum_id -ne $nowId) {
        Add-RunPlanWarning $rep 'fiducial_old_datum' '' @{ fiducial_datum = [string]$fid.datum_id; datum = $nowId }
    }
    if ($canPlace) {
        $factory = @($nozzles | Where-Object { $_ -ne 1 -and $offsets.ContainsKey($_) -and -not $offsets[$_].measured })
        if ($factory.Count -gt 0) { Add-RunPlanWarning $rep 'offsets_factory' '' @{ nozzles = (Format-RunList $factory); count = $factory.Count } }
    }
    if ($rMoves -gt 0) {
        Add-RunPlanWarning $rep 'k_r_assumed' '' @{ steps_per_deg = 17.778 }
        if ($cycleOk -and [string]$cycle.r_timing.source -eq 'assumed') { Add-RunPlanWarning $rep 'r_timing_assumed' '' @{ base_ms = [double]$cycle.r_timing.base_ms; ms_per_deg = [double]$cycle.r_timing.ms_per_deg } }
    }
    if ([string]$facts.z_timing_source -eq 'assumed' -and $cycleOk) {
        Add-RunPlanWarning $rep 'z_timing_assumed' '' @{ base_ms = [double]$cycle.z_timing.base_ms; ms_per_mm = [double]$cycle.z_timing.ms_per_mm }
    }
    if ($pickMode) {
        Add-RunPlanWarning $rep 'pump_not_commanded' '' @{}
        $settle = @(); $legacy = @()
        foreach ($fd in $feederList) {
            $rec = $feederRec[$fd]
            if ($null -eq $rec) { continue }
            if ([string]$rec.tape_settle_source -eq 'assumed') { $settle += $fd }
            if ([string]$rec.interval_source -eq 'legacy') { $legacy += $fd }
        }
        if ($settle.Count -gt 0) { Add-RunPlanWarning $rep 'tape_settle_assumed' '' @{ feeders = (Format-RunList $settle); count = $settle.Count } }
        if ($legacy.Count -gt 0) { Add-RunPlanWarning $rep 'interval_legacy' '' @{ feeders = (Format-RunList $legacy); count = $legacy.Count } }
    }
    if ($mode -eq 'production' -and $partCheck -eq 'off') { Add-RunPlanWarning $rep 'part_check_off' '' @{} }
    if ($nominalPkgs.Count -gt 0) { Add-RunPlanWarning $rep 'thickness_nominal' '' @{ packages = (@($nominalPkgs.Keys | Sort-Object) -join ", "); count = $nominalPkgs.Count } }
    # what was taught under another datum than the one in force
    if ($nowId -ne "") {
        $oldF = @()
        foreach ($fd in $feederList) {
            $rec = $feederRec[$fd]
            if ($null -ne $rec -and $feederTaught[$fd] -and (Test-RunOtherDatum ([string]$rec.datum_id) ([string]$rec.datum_source) $nowId $nowSource)) { $oldF += $fd }
        }
        if ($oldF.Count -gt 0) { Add-RunPlanWarning $rep 'taught_old_datum' 'feeder' @{ what = 'feeder'; feeders = (Format-RunList $oldF); count = $oldF.Count } }
        if ($null -ne $rejectInfo -and (Test-RunOtherDatum $rejectInfo.datum_id $rejectInfo.datum_source $nowId $nowSource)) { Add-RunPlanWarning $rep 'taught_old_datum' 'reject' @{ what = 'reject'; count = 1 } }
        if ($null -ne $plane -and [int]$plane.datum_mismatch -gt 0) { Add-RunPlanWarning $rep 'taught_old_datum' 'board' @{ what = 'board'; count = [int]$plane.datum_mismatch } }
    }
    if ($mode -eq 'air') {
        if ($airPickUnknown.Count -gt 0) { Add-RunPlanWarning $rep 'air_depth_unknown' 'pick' @{ where = 'pick'; feeders = (Format-RunList $airPickUnknown); count = $airPickUnknown.Count } }
        foreach ($rk in @($airPlaceUnknown.Keys | Sort-Object)) {
            Add-RunPlanWarning $rep 'air_depth_unknown' ("place|" + $rk) @{ where = 'place'; reason = [string]$rk; count = [int]$airPlaceUnknown[$rk] }
        }
    }

    # --- the answer ---
    $shown = [Math]::Min($positions.Count, [int]$lim.max_positions)
    $posOut = @()
    if ($shown -gt 0) { $posOut = @($positions.GetRange(0, $shown).ToArray()) }
    $offOut = @()
    foreach ($n in $nozzles) { if ($offsets.ContainsKey($n)) { $offOut += ,([ordered]@{ nozzle = $n; x_mm = $offsets[$n].x; y_mm = $offsets[$n].y; measured = [bool]$offsets[$n].measured }) } }
    $rejOut = @()
    foreach ($n in $nozzles) { if ($rejectG.ContainsKey($n)) { $rejOut += ,([ordered]@{ nozzle = $n; x_mm = $rejectG[$n].x; y_mm = $rejectG[$n].y }) } }
    $omitted = @{}
    foreach ($k in $rep.omitted.Keys) { $omitted[[string]$k] = [int]$rep.omitted[$k] }
    $summary = [ordered]@{
        mode = $mode
        placements = $placements.Count
        batches = @($plan.batches).Count
        boards = $boards.Count
        nozzles = $nozzles
        feeders = $feederList
        skipped = $(if (Test-CycleHas $plan 'skipped') { @($plan.skipped).Count } else { 0 })
        bottom_side = $bottom
        top_link = $(if ($null -ne $topLink) { [ordered]@{ x_mm = $topLink.x; y_mm = $topLink.y } } else { $null })
        ref_nozzle = $(if ($cycleOk) { [int]$cycle.ref_nozzle } else { $null })
        offsets = $offOut
        reject = $(if ($null -ne $rejectInfo) { [ordered]@{ x_mm = $rejectInfo.x_mm; y_mm = $rejectInfo.y_mm; drop_depth_mm = $rejectInfo.drop_depth_mm } } else { $null })
        reject_gantry = $rejOut
        limits = [ordered]@{ x_min = [double]$facts.limits.x_min; x_max = [double]$facts.limits.x_max; y_min = [double]$facts.limits.y_min; y_max = [double]$facts.limits.y_max }
        z_max_mm = $zmax
        datum_id = $nowId
        positions = $posOut
        positions_total = $positions.Count
        positions_shown = $shown
        omitted = $omitted
    }
    return [ordered]@{
        kind = 'run_plan_check'
        ok = ($rep.problems.Count -eq 0)
        stopped = $false
        problems = @($rep.problems.ToArray())
        warnings = @($rep.warnings.ToArray())
        summary = $summary
    }
}

# The check of a plan against THIS server: the facts it reads, then Test-RunPlanAgainst. Sends nothing, starts nothing. $stopPoll is
# the server's stop poll (a scriptblock, or $null): it is asked first, before any fact is read, and the check carries it on. The
# answer's stopped is $true when a STOP ended the check; the route then refuses with run_plan_stopped and sends no answer.
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers;
# no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits checked
# here live only in this host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief;
# the effect of 106r on a Z lift is unproven.
function Test-RunPlan($plan, $stopPoll = $null) {
    if (Test-RunPlanStopTaken $stopPoll) { return (New-RunPlanStoppedAnswer) }
    $facts = Get-RunPlanFacts
    $facts.stop_poll = $stopPoll
    return (Test-RunPlanAgainst $plan $facts)
}

# --- the request body --------------------------------------------------------------------------------------------------------

# Reads a request body from a stream, at most $maxBytes: @{ ok; text; why }. A body past the bound is refused without being kept.
# A leading byte-order mark is dropped. Reads the stream it is given and nothing else.
function Read-RunPlanBody($stream, [int]$maxBytes) {
    $r = @{ ok = $false; text = ""; why = "" }
    if ($null -eq $stream) { $r.why = "the request has no body"; return $r }
    $ms = New-Object System.IO.MemoryStream
    try {
        $buf = New-Object byte[] 8192
        while ($true) {
            $got = $stream.Read($buf, 0, $buf.Length)
            if ($got -le 0) { break }
            $ms.Write($buf, 0, $got)
            if ($ms.Length -gt $maxBytes) { $r.why = "the body is larger than " + $maxBytes + " bytes"; return $r }
        }
        $r.text = [System.Text.Encoding]::UTF8.GetString($ms.ToArray()).TrimStart([char]0xFEFF)
        $r.ok = $true
    } catch {
        $r.why = "the body could not be read: " + (($_.Exception.Message -replace '\s+', ' ').Trim())
    } finally {
        $ms.Dispose()
    }
    return $r
}

# Parses a plan's JSON text: @{ ok; plan; why }. Only a JSON object is a plan; an empty body, a list, a bare value and text that is
# not JSON are refused by name. The two shells parse a number differently (Decimal or Double) and the checks read both. A list is
# refused by the text's first character, not by what the parser returned: pwsh 7 unrolls a one-element list into its element, so
# [{...}] would have been taken for the plan {...} there and refused in Windows PowerShell 5.1. (A list is never parsed.)
function ConvertFrom-RunPlanText([string]$text) {
    $r = @{ ok = $false; plan = $null; why = "" }
    if ($null -eq $text -or $text.Trim() -eq "") { $r.why = "the body is empty: POST the run plan as JSON"; return $r }
    if ($text.TrimStart().StartsWith('[')) { $r.why = "the body is a JSON list, not an object: a run plan is an object, written { ... }"; return $r }
    $d = $null
    try { $d = $text | ConvertFrom-Json } catch { $r.why = "the body is not JSON"; return $r }
    if (-not ($d -is [System.Management.Automation.PSCustomObject])) { $r.why = "the body is JSON, but not an object: a run plan is an object"; return $r }
    $r.ok = $true
    $r.plan = $d
    return $r
}
