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
# through them (and once before the batches check, and every poll_every feeders of the «two feeders on one spot» comparison, H1),
# and a STOP that was carried out ends the check at once with stopped = $true and no answer (the route refuses with run_plan_stopped).
# The second stop door sends its board frames on its own thread whatever this thread is doing; what a poll gains is that RAPIDSTOP(2), WDOG=0 and the stop's record are not made to wait for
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
            'package_thickness_unknown', 'depth_over_max', 'depth_not_below_home', 'target_outside_limits', 'nozzle_cannot_reach_feeder',
            'reject_not_taught', 'batch_invalid', 'bottom_side_part', 'part_check_unavailable'
        )
        warnings = @(
            'offsets_factory', 'k_r_assumed', 'z_timing_assumed', 'r_timing_assumed', 'tape_settle_assumed', 'interval_legacy',
            'pump_not_commanded', 'fiducial_old_datum', 'no_fiducials', 'part_check_off', 'taught_old_datum',
            'air_depth_unknown', 'thickness_nominal', 'feeder_spot_shared'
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

# H1 (2026-11-12): two feeders taught within this many mm of each other, in the frame in force, are the same pocket under two numbers (a
# pocket exists once: the feeders stand at least a tape's width apart). The run check says so as a WARNING (feeder_spot_shared). ONE NUMBER IN
# TWO PLACES, held equal by scripts/test_feeder_spot_parity.ps1 and scripts/test_feeder_spot_page.mjs against the one table
# scripts/fixtures/feeder_spot_cases.json: this one, and FBK_SPOT_TOL_MM in webui/index.html (the teach's refusal of a second press on a
# feeder's point). A change goes into both and the fixture. It is a plausibility limit on two numbers, never a measurement of a pocket.
function Get-RunSpotTolMm { return 1.0 }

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

# True when a record taught under datum ($recId, $recSource) is NOT in the frame of the datum in force ($nowId, $nowSource). P1
# (2026-11-11): this is Get-DatumFrameVerdict's `other` and nothing else, the ONE comparison every consumer shares (the page's
# datumFrameVerdict is its twin). Two Resets from the home switches carry the same STABLE id while the homing setup is the same, so
# they compare equal; a record taught before that id existed (a random id, source switch_home) is taken as the same frame and is named
# «unsigned» (Get-DatumFrameVerdict says so; this answer is just false for it); a changed homing setup, another source or another
# mark/corner datum event is other. With no datum in force there is nothing to compare with.
function Test-RunOtherDatum([string]$recId, [string]$recSource, [string]$nowId, [string]$nowSource) {
    return [bool](Get-DatumFrameVerdict $recId $recSource $nowId $nowSource).other
}

# The reasons (Get-DatumFrameVerdict's `how`, the ones that are «other») a list of taught records are stale for, as the text the
# warning carries: each reason once, in a fixed order, comma-separated; the page turns each into a Persian clause.
function Format-RunStaleWhy($hows) {
    $order = @('other_frame_changed', 'other_source', 'other_event')
    $have = @($hows | ForEach-Object { [string]$_ })
    return (@($order | Where-Object { $have -contains $_ }) -join ",")
}

# The taught points that CAN be compared with each other, as a list of @{ feeder; x; y } (feeder an [int], x and y in mm as [double]): the entries of the
# map $taught ({ feeder number -> @{ x; y; datum_id; datum_source } }) that are a feeder number as the page reads one (plain digits, no leading zero, at most six:
# the page's regex, so a key like "03" is skipped by both), carry two finite numbers within +-1e6 mm (the bound of the rule «taught», Test-FeederTaught) and are in
# the frame of the datum in force ($nowId, $nowSource) by Get-DatumFrameVerdict's `same` - the ONE frame comparison, so a point taught under another datum is a
# point in another coordinate system and is never compared, as a neighbour OR as the point a neighbour is looked up for (H1 fix round, 2026-11-12: the filter used to
# be applied to the neighbours only, so a stale feeder with the lower number still raised the warning against a current one). With no datum in force
# nothing is comparable and the answer is empty. The frame is asked ONCE per feeder here and never per pair: the run check compares every taught feeder it uses with
# every other, and one verdict (a hashtable and string work) per pair made 80 feeders cost about a second on the server's main thread, which a STOP cannot interrupt.
# Pure: it reads its arguments and changes nothing. A caller wraps the call in @( ) as every list-returning function of this file is called, because the pipeline
# hands one element back as the element.
function Get-RunSpotComparable($taught, [string]$nowId, [string]$nowSource) {
    $out = New-Object System.Collections.ArrayList
    if ($nowId -eq "" -or $null -eq $taught) { return @() }
    foreach ($key in @($taught.Keys)) {
        if (-not [regex]::IsMatch([string]$key, '^[1-9][0-9]{0,5}$')) { continue }
        $t = $taught[$key]
        if ($null -eq $t) { continue }
        if (-not ((Test-RunNumber $t.x -1000000 1000000) -and (Test-RunNumber $t.y -1000000 1000000))) { continue }
        $v = Get-DatumFrameVerdict ([string]$t.datum_id) ([string]$t.datum_source) $nowId $nowSource
        if (-not $v.same) { continue }
        [void]$out.Add(@{ feeder = [int][string]$key; x = [double]$t.x; y = [double]$t.y })
    }
    return @($out.ToArray())
}

# The entries of $comparable (Get-RunSpotComparable's answer) other than feeder $skip that lie within $tol mm of the point (x, y), nearest first, then by number:
# a list of @{ feeder; distance_mm } (distance unrounded). The boundary is inclusive, as the page's is: a distance of exactly $tol is a neighbour. Plain arithmetic
# on numbers that are already checked, with no function call per entry: |dx| > $tol or |dy| > $tol cannot be within $tol, and sqrt(dx*dx + dy*dy) is never less than
# either of them in floating point, so skipping them early changes no answer. Pure.
function Get-RunSpotNear($comparable, [double]$x, [double]$y, [int]$skip, [double]$tol) {
    $out = New-Object System.Collections.ArrayList
    if ($null -eq $comparable) { return @() }
    foreach ($e in @($comparable)) {
        if ($e.feeder -eq $skip) { continue }
        $dx = $e.x - $x
        if ($dx -gt $tol -or $dx -lt -$tol) { continue }
        $dy = $e.y - $y
        if ($dy -gt $tol -or $dy -lt -$tol) { continue }
        $d = [Math]::Sqrt($dx * $dx + $dy * $dy)
        if ($d -le $tol) { [void]$out.Add(@{ feeder = $e.feeder; distance_mm = $d }) }
    }
    if ($out.Count -lt 2) { return @($out.ToArray()) }
    return @($out.ToArray() | Sort-Object -Property @{ Expression = { [double]$_.distance_mm } }, @{ Expression = { [int]$_.feeder } })
}

# The feeders other than $skip whose taught point lies within $tol mm of (x, y), counting only the points in the frame of the datum in force: Get-RunSpotNear over
# Get-RunSpotComparable. Nearest first, then by number. The twin of the page's fbkSpotHeldBy, run against the same table (scripts/fixtures/feeder_spot_cases.json).
# The boundary is inclusive, as the page's is: a distance of exactly $tol is a neighbour. Pure. The answer is a list of @{ feeder; distance_mm } (distance unrounded);
# a caller wraps the call in @( ).
function Get-RunSpotHeldBy($taught, [string]$nowId, [string]$nowSource, [double]$x, [double]$y, [int]$skip, [double]$tol) {
    return @(Get-RunSpotNear @(Get-RunSpotComparable $taught $nowId $nowSource) $x $y $skip $tol)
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
    # While a run is RUNNING or PAUSING the gate is not asked: it reads the ZMC's idle flags on this thread (up to a second each when the
    # ZMC does not answer), which would hold the tick - and with it the next step boundary and the console-presence check - behind a
    # plan check the page asked for in the middle of a run. Such a check is refused at its first line anyway (run_active), and its answer
    # says so. A start is never in this state (Start-Run refuses a held run first), so no start skips the gate (review of plan step 19).
    $runStepping = $false
    if (Get-Command Test-RunBusy -ErrorAction SilentlyContinue) { $runStepping = [bool](Test-RunBusy) }
    $g = Get-StopRefusal
    if ($null -eq $g -and -not $runStepping) { $g = Get-GantryReadyProblem }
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
    # The owner's declared nozzle and feeder pairs (Get-DeclaredReach in the server), read once here like every other input, so the
    # check judges a plan against the list it was handed and a test hands it any list.
    $f.declared_reach = @(Get-DeclaredReach)
    return $f
}

# --- the check ---------------------------------------------------------------------------------------------------------------

# The declaration in $list (the facts' declared_reach) that covers nozzle $n at feeder $f, or $null when none does. Pure. The same rule
# as Find-DeclaredReach in the server, which the nozzle-to-feeder move uses on the server's own list; the tests hold both exact on every
# edge of every range.
function Find-RunDeclaredReach($list, [int]$n, [int]$f) {
    foreach ($d in @($list)) {
        if ([int]$d.nozzle -eq $n -and $f -ge [int]$d.first -and $f -le [int]$d.last) { return $d }
    }
    return $null
}

# What nozzle-calibration.json (as Read-CalibFile returns it) says about where each nozzle's tip stands, in the ONE form that the run check
# (Test-RunPlanAgainst) and the nozzle coverage table (Get-NozzleCoverage) both read, so the two cannot drift apart: one reading of the
# file, two callers. $calib is Read-CalibFile's answer (or $null), $nozzleList the nozzle numbers whose offsets are wanted. Pure: it
# reads its arguments; reading the file is the caller's. Returns
#   @{ problem; why; missing; frame; top_link; top_link_missing; offset_missing; offsets }
#   problem           '' when the file is read and in the nozzle_1 frame; 'calib_unreadable' (why says why, missing is true when there is no
#                     file at all) or 'calib_frame' (frame names the frame the file is in); then nothing below is filled
#   top_link          @{ x; y; source } (source is the file's free text, '' when none), or $null; top_link_missing is true when the file is
#                     read, in the frame, and holds no usable top_link
#   offsets           n -> @{ x; y; reference; measured; calibrated; source } for each wanted nozzle that has a usable offset; offset_missing
#                     lists the wanted nozzles that do not, in the order asked
# reference is Test-NozzleXyReference (nozzle 1, offset 0, 0 by definition: neither measured nor unmeasured); measured is true for it too and
# for any other nozzle is the calibrated flag - the rule of 2026-11-11 (S1). calibrated is the flag itself.
function Get-RunCalibrationView($calib, $nozzleList) {
    $v = @{ problem = ''; why = ''; missing = $false; frame = ''; top_link = $null; top_link_missing = $false; offset_missing = @(); offsets = @{} }
    $calibData = $null
    if ($null -ne $calib) { $calibData = $calib.data }
    if ($null -eq $calib -or [string]$calib.problem -ne "") {
        $why = "nozzle-calibration.json could not be read"
        if ($null -ne $calib -and [string]$calib.problem -ne "") { $why = [string]$calib.problem }
        $v.problem = 'calib_unreadable'
        $v.why = $why
        return $v
    }
    if ($null -eq $calibData) {
        $v.problem = 'calib_unreadable'
        $v.missing = $true
        $v.why = "there is no nozzle-calibration.json, so no nozzle's place on the board is known"
        return $v
    }
    $frame = Get-CalibFrame $calibData
    $v.frame = [string]$frame
    if ($frame -ne 'nozzle_1') {
        $v.problem = 'calib_frame'
        return $v
    }
    $tl = $calibData.top_link
    if ($null -eq $tl -or -not ((Test-FiniteNumber $tl.x_mm 1000) -and (Test-FiniteNumber $tl.y_mm 1000))) {
        $v.top_link_missing = $true
    } else {
        $v.top_link = @{ x = [double]$tl.x_mm; y = [double]$tl.y_mm; source = [string]$tl.source }
    }
    $missing = New-Object System.Collections.ArrayList
    foreach ($n in @($nozzleList)) {
        $nz = $null
        if ($calibData.nozzles) { $nz = $calibData.nozzles."$n" }
        if ($null -eq $nz -or -not ((Test-FiniteNumber $nz.offset_x_mm 1000) -and (Test-FiniteNumber $nz.offset_y_mm 1000))) {
            [void]$missing.Add([int]$n)
        } else {
            # reference: nozzle 1 in the nozzle_1 frame, offset 0, 0 by definition (Test-NozzleXyReference), which is neither measured nor
            # unmeasured; measured is true for it too, so a reader of measured alone keeps working. For any other nozzle it is the calibrated flag.
            $isRef = (Test-NozzleXyReference $calibData ([int]$n))
            $v.offsets[[int]$n] = @{ x = [double]$nz.offset_x_mm; y = [double]$nz.offset_y_mm; reference = $isRef; measured = ($isRef -or ($nz.calibrated -eq $true)); calibrated = ($nz.calibrated -eq $true); source = [string]$nz.offset_source }
        }
    }
    $v.offset_missing = @($missing.ToArray())
    return $v
}

# Checks a run plan against the facts and works out every gantry position. Returns
#   @{ kind = 'run_plan_check'; ok; problems = [{ code; args }]; warnings = [{ code; args }]; summary }
# ok is true when there is no problem. Pure: it reads $plan and $facts only, writes nothing and sends nothing, so a test hands it
# any state. $facts.stop_poll, when the caller gave one, is asked before anything is read and every poll_every placements; a STOP it
# reports ends the check with stopped = $true (STOP DURING A CHECK, in the header). Which check applies in which mode:
#   all modes     - the machine (run, homing, gantry gate, head), the nozzles (fitted, homed, tip), the calibration (readable,
#                   nozzle_1 frame, top_link, offsets), the feeders' taught places, the batches, bottom-side parts, the soft
#                   limits of every pick point and (air, production) place point, and the owner's declared nozzle and feeder pairs
#                   (facts.declared_reach; a check handed no list stops with an exception rather than judging without it)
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
    # The owner's declared pairs come in the facts. A check that was not given the list cannot say a pair is allowed, so it stops here
    # (an exception: the caller's refusal is run_plan_failed) instead of passing every pair because there is nothing to compare with.
    $declaredReach = $null
    if ($facts -is [System.Collections.IDictionary] -and $facts.Contains('declared_reach')) { $declaredReach = $facts['declared_reach'] }
    if ($null -eq $declaredReach) { throw "Test-RunPlanAgainst was given no facts.declared_reach, so it cannot judge the owner's declared nozzle and feeder pairs" }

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
    # Read by Get-RunCalibrationView, which the nozzle coverage table (Get-NozzleCoverage) reads with too: one reading of the file, two callers.
    $topLink = $null
    $offsets = @{}
    $cv = Get-RunCalibrationView $facts.calib $nozzles
    if ($cv.problem -eq 'calib_unreadable') {
        Add-RunPlanProblem $rep 'calib_unreadable' '' @{ why = [string]$cv.why }
    } elseif ($cv.problem -eq 'calib_frame') {
        Add-RunPlanProblem $rep 'calib_frame' '' @{ frame = [string]$cv.frame }
    } else {
        if ($cv.top_link_missing) { Add-RunPlanProblem $rep 'top_link_missing' '' @{} }
        else { $topLink = @{ x = [double]$cv.top_link.x; y = [double]$cv.top_link.y } }
        foreach ($mn in @($cv.offset_missing)) { Add-RunPlanProblem $rep 'offset_missing' ([string]$mn) @{ nozzle = [int]$mn } }
        $offsets = $cv.offsets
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
            # H1 (2026-11-12): the one rule of the server (Test-FeederTaught, webui-server.ps1): x_mm and y_mm both finite numbers.
            $taught = (Test-FeederTaught $rec)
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
    # A stop recovery (step 21) that has parts still held asks for the reject station too: it carries them there first. The facts say so
    # (need_reject); a plan alone never does.
    if ($facts -is [System.Collections.IDictionary] -and $facts.Contains('need_reject') -and [bool]$facts['need_reject']) { $needReject = $true }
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
        $plane = Get-BoardPlane $cycle $nowId $nowSource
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
        # The owner's declared physical facts (facts.declared_reach, from Get-DeclaredReach in the server): this nozzle cannot get over this
        # feeder, whatever the arithmetic below says. One finding per pair, in every mode (each mode visits the pocket), and it needs no calibration or feeder
        # data, so it is raised even when those cannot be read. The arithmetic's own refusal (target_outside_limits) is raised as well when it
        # also holds: the two say different things (the owner's word, the soft limits), and neither hides the other.
        $declared = Find-RunDeclaredReach $declaredReach $n $fd
        if ($null -ne $declared) { Add-RunPlanProblem $rep 'nozzle_cannot_reach_feeder' ([string]$fd + "|" + [string]$n) @{ feeder = $fd; nozzle = $n; on = [string]$declared.on } }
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
    } elseif ($nowId -ne "" -and (Test-RunOtherDatum ([string]$fid.datum_id) "" $nowId $nowSource)) {
        # P1: the shared comparison. The fiducials store no datum_source (fiducials.source is how the marks were read), so a fiducial is judged by its id: a
        # stable home-switch id compares equal across Resets, a random one (read before P1, or under the mark or the corner) only with the very datum
        # event. The warning names both ids and why they are not one frame.
        $fidHow = (Get-DatumFrameVerdict ([string]$fid.datum_id) "" $nowId $nowSource).how
        Add-RunPlanWarning $rep 'fiducial_old_datum' '' @{ fiducial_datum = [string]$fid.datum_id; datum = $nowId; stale_why = (Format-RunStaleWhy @($fidHow)) }
    }
    if ($canPlace) {
        # The reference nozzle's offset is measured by definition (offsets[n].measured above), so it is never listed; a nozzle 1 whose stored offset is
        # not 0, 0 in this frame is not the reference and is judged by its calibrated flag like any other.
        $factory = @($nozzles | Where-Object { $offsets.ContainsKey($_) -and -not $offsets[$_].measured })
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
        $oldHows = @()
        foreach ($fd in $feederList) {
            $rec = $feederRec[$fd]
            if ($null -ne $rec -and $feederTaught[$fd]) {
                $fvF = Get-DatumFrameVerdict ([string]$rec.datum_id) ([string]$rec.datum_source) $nowId $nowSource
                if ($fvF.other) { $oldF += $fd; $oldHows += [string]$fvF.how }
            }
        }
        if ($oldF.Count -gt 0) { Add-RunPlanWarning $rep 'taught_old_datum' 'feeder' @{ what = 'feeder'; feeders = (Format-RunList $oldF); count = $oldF.Count; stale_why = (Format-RunStaleWhy $oldHows) } }
        if ($null -ne $rejectInfo) {
            $fvR = Get-DatumFrameVerdict ([string]$rejectInfo.datum_id) ([string]$rejectInfo.datum_source) $nowId $nowSource
            if ($fvR.other) { Add-RunPlanWarning $rep 'taught_old_datum' 'reject' @{ what = 'reject'; count = 1; stale_why = (Format-RunStaleWhy @($fvR.how)) } }
        }
        if ($null -ne $plane -and [int]$plane.datum_mismatch -gt 0) { Add-RunPlanWarning $rep 'taught_old_datum' 'board' @{ what = 'board'; count = [int]$plane.datum_mismatch; stale_why = (Format-RunStaleWhy @($plane.datum_mismatch_hows)) } }
    }
    # H1 (2026-11-12): two feeders the plan uses that stand on ONE spot (within Get-RunSpotTolMm, in the frame in force) are one pocket under two
    # numbers: a WARNING, never a problem (it blocks nothing and writes nothing), one finding for the whole plan. Only taught feeders are
    # compared, and only those in the frame in force (Get-RunSpotComparable, then Get-RunSpotNear: the two halves of Get-RunSpotHeldBy, the twin of the
    # page's fbkSpotHeldBy): a feeder taught under another datum is already named by taught_old_datum and is a point of another frame - neither a neighbour
    # NOR a feeder a neighbour is looked up for, so the number a feeder happens to carry decides nothing. With no datum in force nothing is comparable.
    # The frame is asked once per feeder (80 verdicts at most) and the pairs are plain arithmetic: the whole block is bounded by the feeder count, never by a
    # verdict per pair, because a STOP waits for this thread (STOP DURING A CHECK, in the header).
    if ($feedersOk -and $nowId -ne "") {
        $spotTaught = @{}
        foreach ($fd in $feederList) {
            $rec = $feederRec[$fd]
            if ($null -ne $rec -and $feederTaught[$fd]) { $spotTaught[[string]$fd] = @{ x = [double]$rec.x_mm; y = [double]$rec.y_mm; datum_id = [string]$rec.datum_id; datum_source = [string]$rec.datum_source } }
        }
        $spotTol = [double](Get-RunSpotTolMm)
        $spotSame = @(Get-RunSpotComparable $spotTaught $nowId $nowSource)
        $spotFeeders = @{}
        $spotPairs = 0
        $spotClosest = $null
        $spotPolled = 0
        foreach ($sp in $spotSame) {
            # The stop poll, as the placements' loop asks it: every poll_every feeders (never at the first, the batches check has just asked).
            if ($spotPolled -gt 0 -and ($spotPolled % $pollEvery) -eq 0 -and (Test-RunPlanStopTaken $poll)) { return (New-RunPlanStoppedAnswer) }
            $spotPolled++
            foreach ($nb in @(Get-RunSpotNear $spotSame $sp.x $sp.y $sp.feeder $spotTol)) {
                if ([int]$nb.feeder -lt [int]$sp.feeder) { continue }
                $spotFeeders[[int]$sp.feeder] = $true; $spotFeeders[[int]$nb.feeder] = $true
                $spotPairs++
                if ($null -eq $spotClosest -or [double]$nb.distance_mm -lt $spotClosest) { $spotClosest = [double]$nb.distance_mm }
            }
        }
        if ($spotPairs -gt 0) {
            Add-RunPlanWarning $rep 'feeder_spot_shared' '' @{ feeders = (Format-RunList @($spotFeeders.Keys)); count = $spotFeeders.Count; pairs = $spotPairs; closest_mm = [Math]::Round($spotClosest, 3); tol_mm = $spotTol }
        }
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
    foreach ($n in $nozzles) { if ($offsets.ContainsKey($n)) { $offOut += ,([ordered]@{ nozzle = $n; x_mm = $offsets[$n].x; y_mm = $offsets[$n].y; measured = [bool]$offsets[$n].measured; reference = [bool]$offsets[$n].reference }) } }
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
    # The executor (step 18, below the RUN EXECUTOR marker) asks for EVERY computed position, not the first max_positions of them, by
    # setting keep_all_positions in the facts it hands over. The rows are the very ones above, so what a run commands is what this check
    # computed and showed, from one derivation and not two. A caller that does not ask (the route) gets the answer it always got.
    if ($facts -is [System.Collections.IDictionary] -and $facts.Contains('keep_all_positions') -and [bool]$facts['keep_all_positions']) { $summary['positions_all'] = @($positions.ToArray()) }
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

# === NOZZLE COVERAGE (S3, 2026-11-11) ===========================================================================================
# A read-only table of where every fitted nozzle's TIP would have the gantry stand for every taught feeder (and, when a run plan is handed
# over, for every part of the job): the gantry point G, how far G is from the nearest soft limit and which limit that is, whether G is inside
# the soft limits, whether the owner declared the pair unreachable, and the provenance of every number it rests on - the nozzle's offset
# (reference / measured / factory, the S1 states), top_link (the file's own source text; it has no measured flag), the feeder's taught point
# and whether that was taught under the datum now in force. GET and POST /api/nozzle/coverage (webui-server.ps1) answer it.
#
# WHAT IT IS NOT. Every position in it is a PREDICTION, arithmetic from nozzle-calibration.json and from points a person taught by eye: it
# measures nothing, it does not say a tip lands where the table says, and a green cell means "inside the soft limits on this arithmetic", never
# "safe" or "reachable for certain". It sends nothing, moves nothing, writes nothing and journals nothing: it reads two files (through the
# server's own readers) and the server's own variables, it reads NO ZMC counter and runs no Sync-Hardware-State. It is not a safety function.
#
# ONE IMPLEMENTATION. G is Get-RunGantryPoint (G = X - top_link - off_n, rounded to the micron), the inside test is Test-RunInLimits, the
# declared pairs are Find-RunDeclaredReach over Get-DeclaredReach, the datum rule is Test-RunOtherDatum, and the calibration is read by
# Get-RunCalibrationView, which the run check reads with too: the run check and this table cannot disagree about a number they both
# compute (scripts/test_nozzle_coverage.ps1 holds them to it, pair by pair). The page does not recompute any of it: it draws this answer.
#
# ⚠ Residuals, restated, as every safety-relevant block of this server restates them: the E-stop is single-channel and needs a person, and it
# is the only stop known to reach all three controllers (nothing stops this machine automatically except software that may itself have failed);
# there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft limits used here
# live only in this host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a Z height is a belief; and no
# software stop is proven to reach the head board's Z lifts (the effect of 106r is unproven).

# The words the answer is made of. blank: why a cell has no gantry point, in the order they are looked for - what is wrong for the WHOLE table first
# (the calibration, the feeders file), then for a nozzle, then for a feeder. job_blank: the two more a part can have. The page keeps the Persian for
# each (scripts/test_nozzle_coverage_page.mjs fails when one has no entry there).
function Get-CoverageCodes {
    return [ordered]@{
        blank = @('calib_unreadable', 'calib_missing', 'calib_frame', 'top_link_missing', 'feeders_unreadable', 'offset_missing', 'feeder_not_taught')
        job_blank = @('bottom_side_part', 'nozzle_not_fitted')
        states = @('ok', 'out', 'declared', 'blank')
        offset_states = @('reference', 'measured', 'factory', 'missing', 'unavailable')
        datum_states = @('current', 'old', 'no_datum')
        top_link_sources = @('imprint', 'text', 'none')
        agreements = @('agrees', 'other', 'disagrees', 'unknown')
        directions = @('ascending', 'descending', 'mixed', 'single', 'unknown')
    }
}

# The bound on the job's rows the answer LISTS: a plan may hold 5000 parts (Get-RunPlanLimits) and a JSON answer of every part's two legs would hold the
# server's one thread for seconds; the counts and the per-nozzle summary always cover every part, and the answer says when the list is cut
# (job.rows_truncated), as the run check says it of its positions.
function Get-CoverageLimits {
    return @{ max_job_rows = 2000 }
}

# Everything Get-NozzleCoverage needs from the live server, read once and handed over as plain data (so the table itself touches no global and a
# test hands it any state). Reads only: nozzle-calibration.json and feeders.json through the server's own readers, the soft limits, the datum and
# the head's nozzle count. It asks no ZMC, no board, runs no Sync-Hardware-State and writes nothing.
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no controller-
# or drive-enforced travel limit (the soft limits live only in this host); racking (Y1 against Y2) undetected; the vendor boards acknowledge
# nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.
function Get-CoverageFacts {
    $f = [ordered]@{}
    $f.limits = @{ x_min = [double]$cal.x_min_safe_mm; x_max = [double]$cal.x_max_safe_mm; y_min = [double]$cal.y_min_safe_mm; y_max = [double]$cal.y_max_safe_mm }
    $f.nozzle_count = [int]$headCfg.nozzle_count
    $f.nozzle_letters = @($nozzleLetters.Keys | ForEach-Object { [int]$_ })
    $letterOf = @{}
    foreach ($k in $nozzleLetters.Keys) { $letterOf[[int]$k] = [string]$nozzleLetters[$k] }
    $f.nozzle_letter_of = $letterOf
    $f.feeder_count = [int]$cycleFeederCount
    $f.datum_id = [string]$machineState.datum_id
    $f.datum_source = [string]$machineState.datum_source
    $f.datum_set = [bool]$machineState.datum_set
    $f.calib = Read-CalibFile
    $f.feeders = Get-FeedersFileState
    $f.declared_reach = @(Get-DeclaredReach)
    return $f
}

# The distance in mm from the gantry point (x, y) to the NEAREST soft limit, and which limit that is: @{ margin_mm; edge }. Positive inside the
# limits, 0 on a limit (a limit itself is inside, as Test-RunInLimits has it), negative outside - by how far the point is past the limit it is
# furthest beyond. edge is x_min, x_max, y_min or y_max; of two limits at the same distance the first in that order is named. Rounded to 6
# decimals (G is a whole number of microns, so a margin is too, and the noise of a subtraction is gone), and never -0. Pure.
function Get-CoverageMargin([double]$x, [double]$y, $lim) {
    $d = @(
        @{ edge = 'x_min'; mm = ($x - [double]$lim.x_min) },
        @{ edge = 'x_max'; mm = ([double]$lim.x_max - $x) },
        @{ edge = 'y_min'; mm = ($y - [double]$lim.y_min) },
        @{ edge = 'y_max'; mm = ([double]$lim.y_max - $y) }
    )
    $best = $d[0]
    foreach ($c in $d) { if ([double]$c.mm -lt [double]$best.mm) { $best = $c } }
    return @{ margin_mm = ([Math]::Round([double]$best.mm, 6) + 0.0); edge = [string]$best.edge }
}

# One leg of a nozzle's trip: the gantry point that puts nozzle n's tip over the top-camera point (tx, ty) - Get-RunGantryPoint, the very
# function the run check uses - and where that point stands against the soft limits. $topLink and $off are @{ x; y }, $lim is the soft limits.
# Returns @{ gx; gy; margin_mm; edge; in_limits; violations } where in_limits is Test-RunInLimits (inclusive) and violations names the limits
# G is past (empty exactly when in_limits). Pure: it moves nothing.
function Get-CoverageLeg([double]$tx, [double]$ty, $topLink, $off, $lim) {
    $g = Get-RunGantryPoint $tx $ty $topLink $off
    $m = Get-CoverageMargin ([double]$g.x) ([double]$g.y) $lim
    $viol = New-Object System.Collections.ArrayList
    if ([double]$g.x -lt [double]$lim.x_min) { [void]$viol.Add('x_min') }
    if ([double]$g.x -gt [double]$lim.x_max) { [void]$viol.Add('x_max') }
    if ([double]$g.y -lt [double]$lim.y_min) { [void]$viol.Add('y_min') }
    if ([double]$g.y -gt [double]$lim.y_max) { [void]$viol.Add('y_max') }
    return @{ gx = [double]$g.x; gy = [double]$g.y; margin_mm = [double]$m.margin_mm; edge = [string]$m.edge; in_limits = (Test-RunInLimits ([double]$g.x) ([double]$g.y) $lim); violations = @($viol.ToArray()) }
}

# A text from a file (a calibration source, a datum id) as the answer carries it: control characters replaced, bounded. The page escapes it again.
function Limit-CoverageText($t, [int]$max = 120) {
    $s = ([string]$t) -replace '[\x00-\x1F\x7F]', ' '
    if ($s.Length -gt $max) { $s = $s.Substring(0, $max) + "..." }
    return $s
}

# What a declared pair's own end of the X travel says about the arithmetic: 'agrees' (G is past the very limit the declaration describes: side
# 'min' is the low-X end, x_min; 'max' is x_max), 'other' (G is outside the limits but not at that end: the pocket or a limit is suspect),
# 'disagrees' (G is inside the limits, which contradicts the owner's word: top_link, the nozzle's offset, the pocket or a limit is wrong, or there
# is an obstacle the limits do not know) and 'unknown' (no G could be worked out). Pure.
function Get-CoverageAgreement($decl, $leg) {
    if ($null -eq $leg) { return 'unknown' }
    if ($leg.in_limits) { return 'disagrees' }
    $want = 'x_' + [string]$decl.side
    if (@($leg.violations) -contains $want) { return 'agrees' }
    return 'other'
}

# The answer of a coverage request a STOP ended: no table, and the route refuses with coverage_stopped.
function New-CoverageStoppedAnswer {
    return [ordered]@{ kind = 'nozzle_coverage'; ok = $false; stopped = $true; invalid = $false; why = '' }
}

# The head's nozzles in the order of their predicted tip X, and what that says about the offsets (display only: nothing is gated by it). The tip of
# nozzle n stands at G + top_link + offset_n, so for any one gantry point the order along X is the order of tip_dx = top_link.x + offset_x. $rows are
# the table's nozzle rows (nozzle, tip_dx_mm, tip_dy_mm; tip_* null when no tip can be worked out). Returns an ordered dictionary:
#   state             'unknown' (fewer than two tips), 'ok' (tip X rises with the nozzle number and the owner's declared reach agrees) or 'check'
#   direction         'ascending' / 'descending' (tip X rises / falls with every step in the nozzle number), 'mixed', 'single' or 'unknown'
#   nozzles           [{ nozzle; tip_dx_mm; tip_dy_mm; gap_mm }], by nozzle number; gap_mm is this tip's X less the previous listed nozzle's
#   by_tip_x          the nozzle numbers by tip X, lowest first (a tie by nozzle number)
#   crossings         the [from, to] pairs of consecutive listed nozzles whose tip X does not move the way the whole row does (all pairs when the
#                     row's ends are level)
#   gap_min_mm, gap_max_mm, gap_median_mm   of the gaps, null with none
#   declared_agrees   $true / $false / $null: the owner's declared reach (a nozzle that cannot reach the LOW-X end has the largest tip X, one that
#                     cannot reach the HIGH-X end the smallest) against these tips, null when no declared pair can be compared
#   unplaced          fitted nozzles with no tip (no offset, no top_link, no usable calibration)
# Pure.
function Get-CoverageOrder($rows, $declared) {
    $known = New-Object System.Collections.ArrayList
    $unplaced = New-Object System.Collections.ArrayList
    foreach ($r in @($rows)) {
        if ($null -ne $r.tip_dx_mm) { [void]$known.Add($r) } else { [void]$unplaced.Add([int]$r.nozzle) }
    }
    $entries = New-Object System.Collections.ArrayList
    $gaps = New-Object System.Collections.ArrayList
    $prev = $null
    foreach ($r in $known) {
        $gap = $null
        if ($null -ne $prev) { $gap = [Math]::Round([double]$r.tip_dx_mm - [double]$prev.tip_dx_mm, 3) + 0.0; [void]$gaps.Add($gap) }
        [void]$entries.Add([ordered]@{ nozzle = [int]$r.nozzle; tip_dx_mm = [double]$r.tip_dx_mm; tip_dy_mm = $r.tip_dy_mm; gap_mm = $gap })
        $prev = $r
    }
    # by tip X, lowest first, a tie broken by the nozzle number (an insertion sort: at most twelve nozzles)
    $sorted = New-Object System.Collections.ArrayList
    foreach ($e in $entries) {
        $at = $sorted.Count
        for ($i = 0; $i -lt $sorted.Count; $i++) {
            if ([double]$e.tip_dx_mm -lt [double]$sorted[$i].tip_dx_mm) { $at = $i; break }
        }
        $sorted.Insert($at, $e)
    }
    $direction = 'unknown'
    $crossings = New-Object System.Collections.ArrayList
    if ($entries.Count -eq 1) { $direction = 'single' }
    elseif ($entries.Count -ge 2) {
        $up = @($gaps | Where-Object { [double]$_ -gt 0 }).Count
        $down = @($gaps | Where-Object { [double]$_ -lt 0 }).Count
        if ($up -eq $gaps.Count) { $direction = 'ascending' }
        elseif ($down -eq $gaps.Count) { $direction = 'descending' }
        else {
            $direction = 'mixed'
            $span = [double]$entries[$entries.Count - 1].tip_dx_mm - [double]$entries[0].tip_dx_mm
            for ($i = 1; $i -lt $entries.Count; $i++) {
                $g = [double]$entries[$i].gap_mm
                $bad = $true
                if ($span -gt 0) { $bad = ($g -le 0) } elseif ($span -lt 0) { $bad = ($g -ge 0) }
                if ($bad) { [void]$crossings.Add(@([int]$entries[$i - 1].nozzle, [int]$entries[$i].nozzle)) }
            }
        }
    }
    $gmin = $null; $gmax = $null; $gmed = $null
    if ($gaps.Count -gt 0) {
        $gs = @($gaps | Sort-Object)
        $gmin = [double]$gs[0]; $gmax = [double]$gs[$gs.Count - 1]
        $mid = [int][Math]::Floor($gs.Count / 2)
        if (($gs.Count % 2) -eq 1) { $gmed = [double]$gs[$mid] } else { $gmed = [Math]::Round(([double]$gs[$mid - 1] + [double]$gs[$mid]) / 2.0, 3) + 0.0 }
    }
    # The owner's declared reach against the tips: a nozzle declared unable to reach the low-X end (side 'min') must have a larger tip X than any
    # nozzle declared unable to reach the high-X end (side 'max').
    $tipOf = @{}
    foreach ($e in $entries) { $tipOf[[int]$e.nozzle] = [double]$e.tip_dx_mm }
    $minSide = @(@($declared) | Where-Object { [string]$_.side -eq 'min' } | ForEach-Object { [int]$_.nozzle } | Sort-Object -Unique)
    $maxSide = @(@($declared) | Where-Object { [string]$_.side -eq 'max' } | ForEach-Object { [int]$_.nozzle } | Sort-Object -Unique)
    $agrees = $null
    foreach ($a in $minSide) {
        foreach ($b in $maxSide) {
            if ($a -eq $b -or -not $tipOf.ContainsKey($a) -or -not $tipOf.ContainsKey($b)) { continue }
            if ($tipOf[$a] -gt $tipOf[$b]) { if ($null -eq $agrees) { $agrees = $true } } else { $agrees = $false }
        }
    }
    $state = 'unknown'
    if ($entries.Count -ge 2) { $state = $(if ($direction -eq 'ascending' -and $agrees -ne $false) { 'ok' } else { 'check' }) }
    return [ordered]@{
        state = $state; direction = $direction
        nozzles = @($entries.ToArray())
        by_tip_x = @($sorted | ForEach-Object { [int]$_.nozzle })
        crossings = @($crossings.ToArray())
        gap_min_mm = $gmin; gap_max_mm = $gmax; gap_median_mm = $gmed
        declared_agrees = $agrees
        unplaced = @($unplaced.ToArray())
    }
}

# The coverage table. $facts is Get-CoverageFacts' answer (or any state a test builds), $placements the run plan's placements when the job is
# wanted too (they have passed Test-RunPlanShape: the plan format is the run check's, not a second one), $stopPoll the server's stop poll or
# $null. Returns an ordered dictionary (kind 'nozzle_coverage'; ok $true; prediction $true; motion $false; written $false) with
#   limits, datum, calibration (problem, why, frame, top_link {x_mm, y_mm, source, source_kind}), declared_reach, feeder_count, fitted
#   nozzles   one per fitted nozzle: offset, its provenance (offset_state: reference / measured / factory / missing / unavailable), the file's
#             own offset_source text, tip_dx_mm and tip_dy_mm (the predicted tip less the gantry counter = top_link + offset), and blank
#   feeders   one per feeder number 1..feeder_count: taught, enabled (the feeder's own switch in feeders.json, shown and not applied to the cells: the
#             run check refuses a part from a disabled feeder, feeder_disabled, and the table does not), the taught point, its xy_source and datum,
#             taught_old_datum (Test-RunOtherDatum, the run check's own rule) and datum_state (current / old / no_datum)
#   cells     one per feeder per fitted nozzle: state (ok / out / declared / blank), blank (the first reason, Get-CoverageCodes), declared and
#             agreement (a declared pair against the arithmetic), gx, gy, margin_mm, margin_edge, in_limits, violations
#   per_nozzle, counts, order (Get-CoverageOrder), and job when placements were given: one row per part with both legs (pick at its feeder,
#             place at its point), its state, and per-nozzle counts. The counts cover every part; the rows listed are the first
#             Get-CoverageLimits.max_job_rows of them, and rows_truncated says when that cut some.
# A cell is 'declared' whenever the owner declared the pair unreachable (the owner's word wins over the arithmetic, taught or not, as in the run
# check), and its numbers are still given when they can be worked out. A stop poll that reports a STOP while the job is worked through ends it:
# the answer is then New-CoverageStoppedAnswer. Pure otherwise: reads $facts and $placements, writes nothing, sends nothing.
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no controller-
# or drive-enforced travel limit (the soft limits live only in this host); racking (Y1 against Y2) undetected; the vendor boards acknowledge
# nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven. Every number here is a prediction.
function Get-NozzleCoverage($facts, $placements = $null, $stopPoll = $null) {
    if ($null -eq $facts.declared_reach) { throw "Get-NozzleCoverage was given no facts.declared_reach, so it cannot judge the owner's declared nozzle and feeder pairs" }
    $lim = $facts.limits
    $declared = @($facts.declared_reach)
    $nowId = [string]$facts.datum_id
    $nowSource = [string]$facts.datum_source
    $datumSet = [bool]$facts.datum_set
    $fc = [int]$facts.feeder_count
    $fitted = @(@($facts.nozzle_letters) | ForEach-Object { [int]$_ } | Where-Object { $_ -ge 1 -and $_ -le [int]$facts.nozzle_count } | Sort-Object -Unique)

    # --- the calibration, read as the run check reads it ---
    $cv = Get-RunCalibrationView $facts.calib $fitted
    $topLink = $cv.top_link
    $calibBlank = ''
    if ($cv.problem -eq 'calib_unreadable') { $calibBlank = $(if ($cv.missing) { 'calib_missing' } else { 'calib_unreadable' }) }
    elseif ($cv.problem -eq 'calib_frame') { $calibBlank = 'calib_frame' }
    elseif ($cv.top_link_missing) { $calibBlank = 'top_link_missing' }
    $tlOut = $null
    if ($null -ne $topLink) {
        $src = [string]$topLink.source
        $kind = 'none'
        if ($src.Trim() -ne "") { $kind = $(if ($src.StartsWith('imprint', [System.StringComparison]::Ordinal)) { 'imprint' } else { 'text' }) }
        $tlOut = [ordered]@{ x_mm = [double]$topLink.x; y_mm = [double]$topLink.y; source = (Limit-CoverageText $src); source_kind = $kind }
    }

    # --- the feeders file ---
    $feedersBlank = ''
    $feedersWhy = ''
    $feederMap = $null
    if ($null -eq $facts.feeders -or [string]$facts.feeders.problem -ne "") {
        $feedersBlank = 'feeders_unreadable'
        $feedersWhy = "feeders.json could not be read"
        if ($null -ne $facts.feeders -and [string]$facts.feeders.problem -ne "") { $feedersWhy = [string]$facts.feeders.problem }
    } else {
        $feederMap = $facts.feeders.data.feeders
    }
    $feederRows = New-Object System.Collections.ArrayList
    $feederAt = @{}
    for ($f = 1; $f -le $fc; $f++) {
        $rec = $null
        if ($null -ne $feederMap -and $feederMap.Contains([string]$f)) { $rec = $feederMap[[string]$f] }
        $taught = $null
        if ($feedersBlank -eq '') { $taught = [bool](Test-FeederTaught $rec) }
        $old = $false
        if ($taught -eq $true) { $old = [bool](Test-RunOtherDatum ([string]$rec.datum_id) ([string]$rec.datum_source) $nowId $nowSource) }
        $dstate = ''
        if ($taught -eq $true) { $dstate = $(if ($old) { 'old' } elseif ($nowId -eq "" -or -not $datumSet) { 'no_datum' } else { 'current' }) }
        # The feeder's own on/off switch (feeders.json enabled), which the run check refuses a part for (feeder_disabled, the same [bool] reading): shown as the row's
        # fact and NOT applied to the cells - the table says where a nozzle would stand, not whether the run check would let that feeder be used. $null when the file
        # was not read; a feeder with no record has the default, on.
        $enabled = $null
        if ($feedersBlank -eq '') { $enabled = $true; if ($null -ne $rec) { $enabled = [bool]$rec.enabled } }
        $row = [ordered]@{
            feeder = $f; taught = $taught; enabled = $enabled
            x_mm = $(if ($taught -eq $true) { [double]$rec.x_mm } else { $null })
            y_mm = $(if ($taught -eq $true) { [double]$rec.y_mm } else { $null })
            xy_source = $(if ($taught -eq $true) { Limit-CoverageText $rec.xy_source } else { $null })
            datum_id = $(if ($taught -eq $true) { Limit-CoverageText $rec.datum_id 64 } else { $null })
            datum_source = $(if ($taught -eq $true) { Limit-CoverageText $rec.datum_source 64 } else { $null })
            taught_old_datum = $old; datum_state = $dstate
        }
        [void]$feederRows.Add($row)
        $feederAt[$f] = $row
    }

    # --- the nozzles: provenance and tip ---
    $nozzleRows = New-Object System.Collections.ArrayList
    foreach ($n in $fitted) {
        $off = $null
        if ($cv.offsets.ContainsKey($n)) { $off = $cv.offsets[$n] }
        $ostate = 'unavailable'
        if ($cv.problem -eq '') { $ostate = $(if ($null -eq $off) { 'missing' } elseif ($off.reference) { 'reference' } elseif ($off.measured) { 'measured' } else { 'factory' }) }
        $tdx = $null; $tdy = $null
        if ($null -ne $topLink -and $null -ne $off) {
            $g0 = Get-RunGantryPoint 0 0 $topLink $off
            $tdx = (0.0 - [double]$g0.x) + 0.0
            $tdy = (0.0 - [double]$g0.y) + 0.0
        }
        $nblank = $calibBlank
        if ($nblank -eq '' -and $null -eq $off) { $nblank = 'offset_missing' }
        $letter = ''
        if ($facts.nozzle_letter_of -is [System.Collections.IDictionary] -and $facts.nozzle_letter_of.Contains($n)) { $letter = [string]$facts.nozzle_letter_of[$n] }
        [void]$nozzleRows.Add([ordered]@{
            nozzle = $n; letter = $letter
            offset_x_mm = $(if ($null -ne $off) { [double]$off.x } else { $null })
            offset_y_mm = $(if ($null -ne $off) { [double]$off.y } else { $null })
            offset_state = $ostate
            offset_source = $(if ($null -ne $off) { Limit-CoverageText $off.source } else { $null })
            calibrated = $(if ($null -ne $off) { [bool]$off.calibrated } else { $null })
            tip_dx_mm = $tdx; tip_dy_mm = $tdy; blank = $nblank
        })
    }

    # --- the cells ---
    $cells = New-Object System.Collections.ArrayList
    $acc = @{}
    foreach ($n in $fitted) { $acc[$n] = @{ ok = 0; out = 0; declared = 0; not_taught = 0; no_data = 0; min_margin = $null; min_feeder = $null; min_edge = $null } }
    $tot = @{ ok = 0; out = 0; declared = 0; not_taught = 0; no_data = 0 }
    foreach ($fr in $feederRows) {
        $f = [int]$fr.feeder
        foreach ($n in $fitted) {
            $off = $null
            if ($cv.offsets.ContainsKey($n)) { $off = $cv.offsets[$n] }
            $blank = ''
            if ($calibBlank -ne '') { $blank = $calibBlank }
            elseif ($feedersBlank -ne '') { $blank = $feedersBlank }
            elseif ($null -eq $off) { $blank = 'offset_missing' }
            elseif ($fr.taught -ne $true) { $blank = 'feeder_not_taught' }
            $leg = $null
            if ($blank -eq '') { $leg = Get-CoverageLeg ([double]$fr.x_mm) ([double]$fr.y_mm) $topLink $off $lim }
            $decl = Find-RunDeclaredReach $declared $n $f
            # An array held in a variable and handed over whole stays an array in the answer; one made inside a $( ) of the hashtable below
            # would be unrolled (empty -> $null, one -> a bare string), and the JSON would change shape with the count.
            $viol = @()
            if ($null -ne $leg) { $viol = @($leg.violations) }
            $state = 'blank'
            if ($null -ne $decl) { $state = 'declared' }
            elseif ($blank -ne '') { $state = 'blank' }
            elseif ($leg.in_limits) { $state = 'ok' }
            else { $state = 'out' }
            $a = $acc[$n]
            if ($state -eq 'ok') { $a.ok++; $tot.ok++ }
            elseif ($state -eq 'out') { $a.out++; $tot.out++ }
            elseif ($state -eq 'declared') { $a.declared++; $tot.declared++ }
            elseif ($blank -eq 'feeder_not_taught') { $a.not_taught++; $tot.not_taught++ }
            else { $a.no_data++; $tot.no_data++ }
            if ($null -ne $leg -and ($null -eq $a.min_margin -or [double]$leg.margin_mm -lt [double]$a.min_margin)) { $a.min_margin = [double]$leg.margin_mm; $a.min_feeder = $f; $a.min_edge = [string]$leg.edge }
            [void]$cells.Add([ordered]@{
                feeder = $f; nozzle = $n; state = $state; blank = $blank
                declared = ($null -ne $decl); agreement = $(if ($null -ne $decl) { Get-CoverageAgreement $decl $leg } else { '' })
                gx = $(if ($null -ne $leg) { $leg.gx } else { $null }); gy = $(if ($null -ne $leg) { $leg.gy } else { $null })
                margin_mm = $(if ($null -ne $leg) { $leg.margin_mm } else { $null }); margin_edge = $(if ($null -ne $leg) { $leg.edge } else { $null })
                in_limits = $(if ($null -ne $leg) { [bool]$leg.in_limits } else { $null })
                violations = $viol
            })
        }
    }
    $perNozzle = New-Object System.Collections.ArrayList
    foreach ($n in $fitted) {
        $a = $acc[$n]
        [void]$perNozzle.Add([ordered]@{
            nozzle = $n; ok = $a.ok; out = $a.out; declared = $a.declared; not_taught = $a.not_taught; no_data = $a.no_data; total = ($a.ok + $a.out + $a.declared + $a.not_taught + $a.no_data)
            min_margin_mm = $a.min_margin; min_margin_feeder = $a.min_feeder; min_margin_edge = $a.min_edge
        })
    }
    $taughtCount = @($feederRows | Where-Object { $_.taught -eq $true }).Count
    $oldCount = @($feederRows | Where-Object { $_.taught_old_datum -eq $true }).Count
    $counts = [ordered]@{
        feeders = $fc; feeders_taught = $taughtCount; feeders_untaught = $(if ($feedersBlank -eq '') { $fc - $taughtCount } else { $null }); feeders_old_datum = $oldCount
        nozzles = $fitted.Count; cells = $cells.Count; ok = $tot.ok; out = $tot.out; declared = $tot.declared; not_taught = $tot.not_taught; no_data = $tot.no_data
    }

    $answer = [ordered]@{
        kind = 'nozzle_coverage'; ok = $true; stopped = $false; invalid = $false; why = ''
        prediction = $true; motion = $false; written = $false
        limits = [ordered]@{ x_min = [double]$lim.x_min; x_max = [double]$lim.x_max; y_min = [double]$lim.y_min; y_max = [double]$lim.y_max }
        datum = [ordered]@{ id = $nowId; source = $nowSource; set = $datumSet }
        calibration = [ordered]@{ problem = [string]$cv.problem; why = [string]$cv.why; missing = [bool]$cv.missing; frame = [string]$cv.frame; top_link_missing = [bool]$cv.top_link_missing; top_link = $tlOut }
        feeders_problem = $feedersWhy
        declared_reach = @($declared | ForEach-Object { [ordered]@{ nozzle = [int]$_.nozzle; first = [int]$_.first; last = [int]$_.last; side = [string]$_.side; by = [string]$_.by; on = [string]$_.on } })
        feeder_count = $fc
        fitted = @($fitted)
        nozzles = @($nozzleRows.ToArray())
        feeders = @($feederRows.ToArray())
        cells = @($cells.ToArray())
        per_nozzle = @($perNozzle.ToArray())
        counts = $counts
        order = (Get-CoverageOrder @($nozzleRows.ToArray()) $declared)
        job = $null
    }

    # --- the job's parts ---
    if ($null -ne $placements) {
        $lim2 = Get-RunPlanLimits
        $pollEvery = [int]$lim2.poll_every
        $maxRows = [int](Get-CoverageLimits).max_job_rows
        $rows = New-Object System.Collections.ArrayList
        $jn = @{}
        $jt = @{ parts = 0; ok = 0; out = 0; declared = 0; blank = 0 }
        $polled = 0
        foreach ($p in @($placements)) {
            $polled++
            if (($polled % $pollEvery) -eq 0 -and (Test-RunPlanStopTaken $stopPoll)) { return (New-CoverageStoppedAnswer) }
            $idx = [int]$p.idx; $n = [int]$p.nozzle; $fd = [int]$p.feeder
            $tx = [double]$p.x_mm; $ty = [double]$p.y_mm
            $off = $null
            if ($cv.offsets.ContainsKey($n)) { $off = $cv.offsets[$n] }
            $isFitted = ($fitted -contains $n)
            $pickBlank = ''; $placeBlank = ''
            if ([string]$p.side -ceq 'bottom') { $pickBlank = 'bottom_side_part'; $placeBlank = 'bottom_side_part' }
            elseif (-not $isFitted) { $pickBlank = 'nozzle_not_fitted'; $placeBlank = 'nozzle_not_fitted' }
            elseif ($calibBlank -ne '') { $pickBlank = $calibBlank; $placeBlank = $calibBlank }
            elseif ($null -eq $off) { $pickBlank = 'offset_missing'; $placeBlank = 'offset_missing' }
            else {
                if ($feedersBlank -ne '') { $pickBlank = $feedersBlank }
                elseif (-not $feederAt.ContainsKey($fd) -or $feederAt[$fd].taught -ne $true) { $pickBlank = 'feeder_not_taught' }
            }
            $pick = $null; $place = $null
            if ($pickBlank -eq '') { $pick = Get-CoverageLeg ([double]$feederAt[$fd].x_mm) ([double]$feederAt[$fd].y_mm) $topLink $off $lim }
            if ($placeBlank -eq '') { $place = Get-CoverageLeg $tx $ty $topLink $off $lim }
            $decl = $null
            if ([string]$p.side -cne 'bottom') { $decl = Find-RunDeclaredReach $declared $n $fd }
            $state = 'ok'
            if ($null -ne $decl) { $state = 'declared' }
            elseif (($null -ne $pick -and -not $pick.in_limits) -or ($null -ne $place -and -not $place.in_limits)) { $state = 'out' }
            elseif ($pickBlank -ne '' -or $placeBlank -ne '') { $state = 'blank' }
            $pickDatum = ''
            if ($feederAt.ContainsKey($fd)) { $pickDatum = [string]$feederAt[$fd].datum_state }
            if ($rows.Count -lt $maxRows) { [void]$rows.Add([ordered]@{
                idx = $idx; ref = (Limit-CoverageText $p.ref 64); board_k = [int]$p.board_k; side = [string]$p.side; feeder = $fd; nozzle = $n
                state = $state; declared = ($null -ne $decl); pick_blank = $pickBlank; place_blank = $placeBlank; pick_datum = $pickDatum
                pick_gx = $(if ($null -ne $pick) { $pick.gx } else { $null }); pick_gy = $(if ($null -ne $pick) { $pick.gy } else { $null })
                pick_margin_mm = $(if ($null -ne $pick) { $pick.margin_mm } else { $null }); pick_edge = $(if ($null -ne $pick) { $pick.edge } else { $null })
                pick_in_limits = $(if ($null -ne $pick) { [bool]$pick.in_limits } else { $null })
                place_x = $tx; place_y = $ty
                place_gx = $(if ($null -ne $place) { $place.gx } else { $null }); place_gy = $(if ($null -ne $place) { $place.gy } else { $null })
                place_margin_mm = $(if ($null -ne $place) { $place.margin_mm } else { $null }); place_edge = $(if ($null -ne $place) { $place.edge } else { $null })
                place_in_limits = $(if ($null -ne $place) { [bool]$place.in_limits } else { $null })
            }) }
            if (-not $jn.ContainsKey($n)) { $jn[$n] = @{ parts = 0; ok = 0; out = 0; declared = 0; blank = 0; min_place = $null; min_pick = $null } }
            $b = $jn[$n]
            $b.parts++; $b[$state]++
            $jt.parts++; $jt[$state]++
            if ($null -ne $place -and ($null -eq $b.min_place -or [double]$place.margin_mm -lt [double]$b.min_place)) { $b.min_place = [double]$place.margin_mm }
            if ($null -ne $pick -and ($null -eq $b.min_pick -or [double]$pick.margin_mm -lt [double]$b.min_pick)) { $b.min_pick = [double]$pick.margin_mm }
        }
        $jper = New-Object System.Collections.ArrayList
        foreach ($n in @($jn.Keys | Sort-Object)) {
            $b = $jn[$n]
            [void]$jper.Add([ordered]@{ nozzle = [int]$n; parts = $b.parts; ok = $b.ok; out = $b.out; declared = $b.declared; blank = $b.blank; min_place_margin_mm = $b.min_place; min_pick_margin_mm = $b.min_pick })
        }
        $answer.job = [ordered]@{
            parts = $jt.parts
            rows_shown = $rows.Count
            rows_truncated = ($jt.parts -gt $rows.Count)
            counts = [ordered]@{ ok = $jt.ok; out = $jt.out; declared = $jt.declared; blank = $jt.blank }
            per_nozzle = @($jper.ToArray())
            rows = @($rows.ToArray())
        }
    }
    return $answer
}

# The coverage of THIS server, for the route: a STOP check first, the facts (Get-CoverageFacts), and, when a plan is given, the plan's shape - the
# run check's own Test-RunPlanShape, so a plan the page built for the run check is a plan here and one the server would refuse is refused - then
# Get-NozzleCoverage. Returns the table, New-CoverageStoppedAnswer (a STOP was carried out meanwhile: the route refuses with coverage_stopped), or
# @{ kind; ok = $false; invalid = $true; why } when the plan is not a plan. Sends nothing, writes nothing and asks no ZMC.
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; no
# external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in this host);
# racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
function Get-NozzleCoverageFor($plan, $stopPoll = $null) {
    if (Test-RunPlanStopTaken $stopPoll) { return (New-CoverageStoppedAnswer) }
    $placements = $null
    if ($null -ne $plan) {
        $stopped = $false
        $why = Test-RunPlanShape $plan $stopPoll ([ref]$stopped)
        if ($stopped) { return (New-CoverageStoppedAnswer) }
        if ($why) { return [ordered]@{ kind = 'nozzle_coverage'; ok = $false; stopped = $false; invalid = $true; why = [string]$why } }
        $placements = @($plan.placements)
    }
    $facts = Get-CoverageFacts
    return (Get-NozzleCoverage $facts $placements $stopPoll)
}

# === RUN EXECUTOR BEGIN ======================================================================================================
# Everything above this line is the run-plan VALIDATOR (step 17): it reads, computes and sends nothing, and scripts/test_run_plan.ps1
# holds that part to it. Everything below is the cycle EXECUTOR (production-cycle plan step 18, 2026-10-22): the one place in this file
# that makes the machine move, and it does so only through the server's own primitives (Start-GantryMoveTo, Move-NozzleZ, Move-NozzleR),
# each of which does its own gate, its own travel check and its own frame - this code builds no datagram and calls no board sender, the
# ZMC or a socket itself. It is not run by anything but the tick (Invoke-MachineTick calls Step-Run once a pass), and it is STARTED by
# one thing only: POST /api/run/start (production-cycle plan step 19, 2026-10-22), which an operator's press on the page's production
# card sends, with the plan as its body. No test starts a run except against the machine simulator (scripts/sim/machine_sim.ps1). A
# server that is started never starts a run, and one that is restarted mid-run does not resume it: it loads run-state.json as
# 'interrupted' (Initialize-RunState) and moves nothing. The routes that steer a run (start, pause, resume, abandon, status) are the
# server's; this file knows nothing of HTTP.
#
# WHAT IT IS. A state machine, stepped by the server's ~50 ms tick. Every wait is a deadline checked on a later tick - the arrival of a
# gantry move (the tick's own read-back, Invoke-GantryArrivalCheck, leaves $script:gantryTarget null and $script:gantryLastOutcome
# 'arrived'), the busy window of a Z move (the server's timing model, $machineState.z_state), the busy window of an R turn - so a step
# never sleeps and never waits on an axis. A step runs ops until one is waiting, or 5 ms of the tick have passed, or 8 ops have run. What
# a step cannot bound is a primitive's own ZMC calls: Start-GantryMoveTo makes about thirty (profile writes, two position reads, two
# MOVEs) and a Z down makes two, about a millisecond each when the ZMC answers and 1000 ms each when it does not. STOP does not wait for
# them in the way that matters: the second stop door (Port+1) sends its board frames on its own thread whatever this thread is doing.
# "Never sleeps" is a claim about THIS file's text, and it is no more than that: a checkpoint write (Save-RunState, at every r_turn,
# r_back, record and pause) goes through Write-JsonAtomic, which opens the file WriteThrough, flushes it to the disk (Flush($true)) and,
# on an IOException (a file an antivirus or a share holds), sleeps 50 ms and tries again up to three times - all on the tick's thread.
# A slow or locked disk therefore delays the next op, and the tick's own supervision, by the length of an fsync and at worst by about
# 150 ms; the r_turn checkpoint sits between the R datagram and the move to the place point. The simulator stubs the sleep and writes
# to a temporary folder on a quiet disk, so the tests cannot show it. The second stop door has its own thread, so a STOP is not
# delayed by it.
#
# THREE MODES, AIR (step 18), PICK_TO_REJECT (step 20, 2026-10-22) AND PRODUCTION (step 21, 2026-10-22).
#
# AIR MODE: for each placement the head goes to the feeder's pick point, lowers the nozzle to HOVER above the depth it would pick at and
# raises it, turns R by the part's angle relative to the pocket's while it travels to the part's place point, lowers to HOVER above the
# depth it would place at and raises, and turns R back, and nothing is picked: in AIR mode NO vacuum is switched, NO feeder stroke is
# made and NO frame of any kind goes to the gantry board, by no op of that mode and by no function it reaches (the pick ops below refuse
# to run in an air run: step_exception). The hover height is cycle.json's hover_mm.
#
# PICK_TO_REJECT MODE: for each placement the head picks the part and carries it to the reject station and drops it there, and never goes
# to the board (a part is not placed: this is the test of the pick half of the cycle). In order: the feeder is stroked as the gantry
# LEAVES for it (feeders.json advance 'before_pick'; a feeder whose advance is 'after_pick' is stroked once the part is picked, its nozzle is
# up and the gantry has been told to leave for the reject station), the head goes to the pick point, waits until the feeder has been at rest for its tape_settle_ms - measured from the
# moment the stroke's last frame LEFT this PC (Test-FeederAtRest), never a computed time -, opens the nozzle's vacuum (no settle: the
# vendor opens a vacuum and moves Z at once, docs/udp-protocol.md section 10.35), lowers the nozzle to the pick depth (the validator's:
# the feeder's depth plus the nozzle's tip delta plus the pick bite), raises it, and the placement is 'held' (a belief: nothing senses a
# vacuum). Then the head goes to the reject station (the nozzle's own gantry point, R - top_link - off_n), lowers to the drop depth as
# taught, closes the vacuum, sends a blow pair ONLY if cycle.json's blow.enabled (which the server refuses to read as true until the blow
# valve's polarity is proven, so no file and no route can switch it on), raises, and counts the placement with the outcome 'test_reject'.
# R is not turned in this mode.
#
# PRODUCTION MODE (step 21): the pick half of PICK_TO_REJECT, and then the part goes to the BOARD and not to the reject station. R is turned
# by the part's angle from the pocket's as the head leaves for the place point, the head goes to G = T - top_link - off_n, the nozzle is
# lowered to the place depth (the validator's: the board plane at T, less the package's thickness, plus cycle.json's place press and the
# nozzle's tip delta), the vacuum is CLOSED there (00<n>q) with a blow pair only when blow.enabled and a dwell only when dwell.place_ms is
# above 0 (the vendor has neither), the nozzle goes up and R is turned back. The part check is OFF (it is step 22's, on the bottom camera):
# every placement is recorded as 'placed_unchecked', and nothing in this file looks at a part. A part the head board was told to let go is
# NOT a part on the board: nothing senses it. See THE LEDGER below for what a stop can and cannot leave.
#
# THE LEDGER (step 21). A placement is pending until the run commands something that cannot be taken back. $r.pl keeps, by placement
# number, how far each got: absent = pending, 'held' = a part was picked for it (the vacuum was told to open), 'releasing' = the vacuum-off
# frame is about to be sent (the checkpoint says so BEFORE the frame leaves), 'placed' = the vacuum-off frame left this PC at the place
# depth, so the part is believed to be on the board, UNVERIFIED, and the placement is NEVER repeated. The checkpoint (run-state.json,
# written atomically at every change) carries the ledger as the compact ranges placed and releasing, with attempts, counts and the parts
# released. A STOP before the vacuum-off leaves the placement 'held' and it goes back to pending: nothing was placed. A STOP after it leaves
# it placed. Between the two there is nothing the server can tell, and the choice is made in the direction that cannot put a second part on
# a pad: 'releasing' is counted placed and unverified.
#
# THE STOP RECOVERY (step 21, Resume-StoppedRun). A stop disarms, forgets the datum and leaves the vacuum as it was told to be, so the
# parts the nozzles held are still held. The operator brings the machine back (the vendor's reset: the head reset homes the lifts, ARM,
# the datum from the home switches) and presses Resume. The recovery refuses what it cannot vouch for (the data files changed, the plan
# file gone, a board that restarted, a datum of another frame, a limit, R turned by hand), then builds a NEW table over the same plan and
# the same ledger and runs its PRELUDE first: it undoes the R turns the stopped run left (r_open), then carries every part still held to the
# reject station and lets it go there (the placement it was picked for goes back to pending, the part is counted rejected). A held part is
# never placed by a recovery: it was picked under a stop and nothing says it is where it was. When a head reset has already let a held part
# go (the vendor's reset sends 00<n>q to every nozzle, and the part falls where the head stood), the part is counted lost, and when the
# nozzle was at the place point it is counted placed and unverified - it may be on the board, and a second part on the same pad is worse
# than a gap the operator can see. cycle.json head_reset_keeps_held = true (a switch hamed turns on once he has seen 101w home the lifts
# with those frames left out) makes the head reset skip 00<n>q for the nozzles a run holds a part on.
#
# THE PRODUCTION RECORD (step 21). A run that COMPLETES appends one record to production-log.jsonl through the server's Add-ProductionRecord
# (the same function the route /api/production/record calls): kind 'production' for a production run, 'route_test' for the others, with
# the mode, the boards and placements, how many placements are unchecked, how many parts were rejected, lost or removed by hand, and the
# duration. A page that follows a server run posts nothing.
# The pump is NEVER switched by the cycle (the pump_not_commanded warning says so: the operator starts it, and no part is held without
# it), and no blow is sent by default. The vacuum is switched by Invoke-RunOp's vacuum_on and vacuum_off ops and by nothing else; a feeder
# stroke only by Add-CycleFeederStroke (which Invoke-RunOp's feed op calls and which is the one caller of Add-FeederStroke), a blow pair
# only by Invoke-RunOp's blow_on and blow_off ops, and the lower camera lamp (OFF only) only by Complete-Run, at the end of a pick-mode
# run that completed; scripts/test_cycle_sim.ps1 pins those call sites.
# The cycle NEVER sends 10185q, 10186k, 10187q, 101r, 10188k or 1025q (the vendor's cycle-start frames, the pump's on/off pair and a
# camera lamp), and never 102w, which hangs the head board; the vendor's cycle is not replayed.
#
# THE OVERLAP RULE AT RUN TIME (production-cycle plan step 3). No feeder is stroked while a nozzle is believed down (Add-CycleFeederStroke
# refuses: the fault feeder_nozzle_down, with nothing sent), no nozzle is lowered while a stroke is queued (the z_down op waits for the
# queue to drain, and Move-NozzleZ refuses a Z down under one), and no descent begins before the feeder has been at rest for its settle
# time (waitfeed). A stroke is the server's own k, q, k to the gantry board, queued by Add-FeederStroke; its first frame leaves at once
# and the other two are sent by the feeder worker, so the stroke falls while the gantry travels.
#
# THE GEOMETRY IS THE VALIDATOR'S. Every gantry point and depth is a row of the check's own answer (summary.positions_all, asked for with
# keep_all_positions): the executor computes none of them a second time, so what a run commands is what Test-RunPlanAgainst computed and
# the page was shown. A nozzle's tip is at G + top_link + off_n, so a pick or a place is a move to G = X - top_link - off_n (nozzle_1 frame).
# The air depths are the validator's pick and place depths less the pick bite or place press it adds, less hover_mm; a depth that leaves no
# air under hover_mm is not descended to, and a depth the plan could not work out (air_depth_unknown) is not descended to either.
#
# WHAT IS A BELIEF. The head board reports no height: a Z move is a COMMAND and a timed model ($machineState.z_state, busy_until_ms), so
# 'the nozzle is up' means 'it was told to go up and the model's time has passed'. R is open loop (17.778 steps per degree, assumed; it
# has no home and reports nothing), so a turn is a command and the run turns every nozzle back by the steps it turned it, leaving the
# net R of a placement at zero; the steps not yet turned back are the checkpoint's r_open. Arrival is the ZMC's idle flag plus its
# counters on target - there is no encoder - so it says where the controller thinks the axes are, and nothing about the carriage.
# A VACUUM is a command too, and so is a part HELD: the head board acknowledges nothing and no sensor reads the vacuum, so 'held' (the
# run's held list, in the status and the checkpoint) means 'the nozzle's vacuum was told to open, and has not been told to close since' -
# a part may or may not be on the nozzle, and with no pump command there may be no vacuum at all. A FEEDER ADVANCED is a belief; the one
# fact is the moment its last frame left this PC (the feeder worker's restAt), which is what waitfeed measures from.
#
# STOPPING. A stop is the server's one stop core (Invoke-Stop): its stage 0 calls Stop-ActiveRun, which only marks the run stopped in memory
# (no file, no journal, no ZMC call - it comes ahead of the first board frame), and nothing new is issued after that. The file and the
# journal follow on the next tick (Complete-RunEnd). The run block the answer to the STOP carries ($machineState.run) is refreshed at the
# end of the stop core (Invoke-Stop's last stage calls Update-RunBlock, memory only), so the operator's STOP is answered with a run that
# says 'stopped'. A refusal by a primitive while a STOP is being carried out is that STOP, not a fault.
# A fault of the executor's own (a refusal, an off-target arrival, a ZMC return code, a flag lost behind the run's back, a board that
# restarted, a position stream gone silent, a limit token, a plan nozzle's R turned by anything but the run, any exception in a step) is
# Invoke-Stop with the cause cycle_fault and the fault's code. The machine is disarmed and its datum forgotten by every stop, so a stopped run does not resume itself, and a restart
# loads it as 'interrupted'. A PAUSED run is resumed by Resume-Run as it stands; a STOPPED or INTERRUPTED one by the stop recovery (step 21,
# Resume-StoppedRun, above): a new table over the same plan and ledger, whose prelude undoes r_open and carries the held parts away.
# A STOP DOES NOT DROP A HELD PART. The stop core halts the feeders and sends their rest frames, closes a blow pair that is open (the vendor's
# closing frame), and sends the board stop frames; it does NOT close a vacuum valve, so a nozzle that holds a part keeps holding it and
# the status, the checkpoint and run.end name the held nozzles (held), and the page says so in words. The vacuum is left as it was told
# to be, and a nozzle may be left down as well (the effect of 106r on a Z lift is unproven). What happens to those parts is the stop
# recovery's (step 21): they are carried to the reject station, never placed, and their placements go back to pending.
#
# PAUSE. Honoured at the next boundary - after a placement's pick or place, with every plan nozzle up and past its busy window, the gantry
# idle and unawaited, no feeder stroke queued and no blow open; a nozzle that holds a part keeps its vacuum open through the pause (held).
# The WDOG and the datum are kept, so a resume does not re-home. While a run
# is running or pausing, the server's busy allowlist (webui-server.ps1: Get-RunBusyRefusal, step 19) refuses every manual route but a STOP,
# a disarm, the status and run routes and the read-only reads, with the code run_busy; while it is PAUSED everything is allowed. Resume
# runs the preflight and the watch again, and the next op is
# an absolute move, which is issued fresh from wherever the gantry stands. A manual route may therefore have changed the machine while
# the run was paused, and a resume refuses what it can see: a nozzle no longer up, a datum of another frame, a board that restarted,
# a LIMIT the gantry board reported at any time since the run started (limit_token: after a limit, the ZMC's counters and the datum are
# no longer to be trusted, and no controller or drive enforces a limit), and a plan nozzle whose R is not where the run left it
# (r_changed: R is open loop and the run works in relative steps, so a nozzle turned by hand would be placed at the wrong angle), and in a
# pick mode a held nozzle whose vacuum is no longer believed open (vacuum_changed: something other than the run closed it, so the run's
# held list is no longer true). The run then stays paused: the operator puts the machine back, or abandons the run and starts another.
#
# CONSOLE PRESENCE (hamed's decision, default on: cycle.json console_presence_pause). While a run is RUNNING, the console must be heard:
# the server stamps every /api/status (and /api/run/status) request when it is queued ($script:consolePollMs, Add-WaitingRequest), and
# the tick asks Update-RunPresence, which pauses the run with the code console_lost when the newest of that stamp, the run's start and
# its last resume is 10 s old (console_lost_ms). It is a PAUSE, not a stop: nothing is stopped, the drives and the datum are kept, it is
# honoured at the next boundary like any pause, and the operator resumes it. The setting can be switched off on the page, and when it is
# off the status block says so (presence.enabled false) and the page says so in words next to the run - it is never off silently. A browser
# throttles a page's timers when its tab is hidden for long (Chrome's intensive throttling after five minutes), so a hidden tab can look
# absent and pause the run: that is the safe direction, and the page polls even when hidden during a run. This is NOT a safety function:
# the console being heard says nothing about the machine. The launcher's window-close is a STOP (the second door), then a disarm
# (/api/arm?on=0), and a disarm is a stop (Invoke-Stop, whose stage 0 ends the run).
#
# DECISIONS OF hamed THAT BIND HERE. Production may run with the part check off. A ZMC lost while armed stops and disarms
# (gantry.zmc_lost_stops), and so does a restart of the ZMC's program. STOP does not abort the journal's requests. Nothing here starts at
# server start. One Invoke-Stop reaches all three controllers' links, and the second door never waits behind the main loop.
#
# ⚠ Residuals, restated, as every safety-relevant block of this server restates them: the E-stop is single-channel and needs a person,
# and it is the only stop known to reach all three controllers; there is no external device monitoring (EDM) and no guard interlock; no
# controller or drive enforces a travel limit (the soft limits live only in this host); racking (Y1 against Y2) is undetected; the vendor
# boards acknowledge nothing, so a Z height, an R angle and a vacuum are beliefs; and no software stop is proven to reach the head board's
# Z lifts (the effect of 106r is unproven). Nothing in this section is a safety function, and a stopped nozzle may be left down.

# The executor's bounds. step_budget_ms and max_ops_per_step bound one call of Step-Run (a primitive's own ZMC calls are not bounded by
# them); r_steps_per_deg is the server's assumption for an R turn (Move-NozzleR, /api/nozzle/rotate-deg); hover_floor_mm is the hover
# height under which an 'air' visit is a touch (air_hover_low, a warning); hold_ms is how long an op is held back by a STOP being
# carried out before the run is faulted for it; console_lost_ms is how long the console may go unheard while a run is running before
# the run is paused (hamed's decision: 10 s); feeder_grace_ms is how long beyond its own two intervals a feeder stroke may take to finish
# (the worker's last frame leaving this PC) before the run is faulted for it (feeder_not_at_rest), and feeder_queue_wait_ms is how long a
# Z down waits for a stroke that is still queued (step 20). leg_margin_ms (step 21 review) is the slack a stop recovery gives the carriage on
# the move to the place point: a part let go when the stop took hold less than leg_margin_ms before the move was predicted to be over is
# counted as possibly over the pad (placed and unverified), not as lost (Test-RunLegReached). It errs toward the gap the operator can see and
# away from a second part on one pad; a bigger figure widens that doubt, a smaller one narrows it. It is the server's assumption about its own
# timing model, not a measurement of the gantry.
function Get-RunExecLimits {
    return @{ step_budget_ms = 5.0; max_ops_per_step = 8; r_steps_per_deg = 17.778; hover_floor_mm = 1.0; hold_ms = 2000.0; console_lost_ms = 10000.0; feeder_grace_ms = 2000.0; feeder_queue_wait_ms = 3000.0; leg_margin_ms = 150.0 }
}

# The modes this build runs: air (step 18), pick_to_reject (step 20) and production (step 21: pick, place, no part check).
function Get-RunModesBuilt { return @('air', 'pick_to_reject', 'production') }

# The op kinds only a pick mode runs (step 20): an air run that meets one is faulted (step_exception) before it sends anything.
function Get-RunPickOpKinds { return @('feed', 'waitfeed', 'vacuum_on', 'vacuum_off', 'hold', 'dwell', 'blow_on', 'wait_blow', 'blow_off') }

# Every state a run can be in. running, pausing and paused hold the machine; stopped, completed, cancelled and interrupted do not.
function Get-RunStates { return @('running', 'pausing', 'paused', 'stopped', 'completed', 'cancelled', 'interrupted') }

# True while the run holds the machine.
function Test-RunStateActive([string]$state) {
    return (($state -ceq 'running') -or ($state -ceq 'pausing') -or ($state -ceq 'paused'))
}

# Every code the executor puts in a run's why (a fault it stopped the machine for) or in a refusal of Start-Run or Resume-Run. A stop
# that something else carried out (an operator STOP, the supervision's alarm stop, a ZMC lost) has the stop's own cause as its code.
# A run PAUSED because the console was not heard has the code console_lost as its why until it is resumed (step 19).
# The codes the pick modes add (step 20): feeder_busy (a feeder stroke is still queued at a preflight: at the start, a resume or a batch),
# feeder_nozzle_down (a stroke was asked for while a nozzle is believed down: the overlap rule; nothing was sent), feeder_not_at_rest (a
# stroke did not finish, or its frames were still queued, within its two intervals plus feeder_grace_ms, or a Z down waited longer than
# feeder_queue_wait_ms for the queue), gantry_unreachable (this PC has no live port on the gantry board's network when a stroke was asked
# for; nothing was sent) and vacuum_changed (a nozzle the run holds a part on no longer has its vacuum believed open: something other
# than the run closed it). nozzle_holds_part is a REFUSAL of Start-Run alone (step 20 review): a pick-mode start is refused while a nozzle
# the previous run left holding a part, or a nozzle of the plan, has its vacuum believed open (Get-RunPickStartView).
# checkpoint_not_written (step 21 review) is a fault: run-state.json could not be written BEFORE a command that cannot be taken back (the move that
# takes a held part to the place point, the Z down at it, the vacuum-off that lets it go), so the command was not sent and the run is stopped with
# the part still held. A write AFTER a command is best effort (Save-RunState records a failure once a minute and the run goes on), because the
# command has left and cannot be un-sent; the write-ahead is what a recovery relies on.
function Get-RunFaultCodes {
    return [ordered]@{
        faults = @(
            'not_armed', 'gantry_not_enabled', 'datum_lost', 'datum_changed', 'axes_not_idle', 'gantry_busy', 'nozzle_not_up', 'nozzle_unhomed',
            'zmc_silent', 'head_unreachable', 'head_rebooted', 'gantry_board_silent', 'gantry_board_restarted',
            'op_refused', 'zmc_move_refused', 'zmc_not_answering', 'gantry_off_target', 'gantry_unconfirmed', 'frame_not_sent',
            'limit_token', 'r_changed', 'step_exception',
            'feeder_busy', 'feeder_nozzle_down', 'feeder_not_at_rest', 'gantry_unreachable', 'vacuum_changed',
            'checkpoint_not_written'
        )
        refusals = @(
            'run_active', 'run_check_failed', 'run_check_stopped', 'run_mode_unavailable', 'run_not_active', 'run_not_resumable', 'run_files_unavailable',
            'run_state_unreadable', 'run_files_changed', 'stop_pending', 'stop_halted', 'nozzle_holds_part',
            'run_plan_unreadable', 'held_no_reject'
        )
        # The reasons a run is PAUSED for besides the operator's own press (and the placement boundary's 'each'): the console was not heard.
        pauses = @('console_lost')
    }
}

# --- small helpers ---------------------------------------------------------------------------------------------------------------

# The sha256 of a file's bytes as 64 lower-case hex digits, or '' when the file is not there or cannot be read. Reads only.
function Get-RunFileSha256([string]$path) {
    if ($path -eq "") { return "" }
    $hasher = $null
    try {
        if (-not (Test-Path -LiteralPath $path)) { return "" }
        $hasher = [System.Security.Cryptography.SHA256]::Create()
        return ([System.BitConverter]::ToString($hasher.ComputeHash([System.IO.File]::ReadAllBytes($path)))).Replace("-", "").ToLowerInvariant()
    } catch {
        return ""
    } finally {
        if ($null -ne $hasher) { $hasher.Dispose() }
    }
}

# The wall clock as epoch milliseconds (the journal's started_ms), and as an ISO-8601 text with the invariant culture.
function Get-RunWallMs {
    return [long]([DateTime]::UtcNow - (New-Object System.DateTime 1970, 1, 1, 0, 0, 0, ([System.DateTimeKind]::Utc))).TotalMilliseconds
}
function Get-RunWallIso {
    return [DateTime]::UtcNow.ToString("o", [System.Globalization.CultureInfo]::InvariantCulture)
}

# A number for a message, with the invariant culture.
function Format-RunNum($v) {
    if ($null -eq $v) { return "none" }
    return ([double]$v).ToString("0.###", [System.Globalization.CultureInfo]::InvariantCulture)
}

# --- the record, the checkpoint file and the status block --------------------------------------------------------------------

# The nozzles a pick-mode run holds a part on, as records sorted by nozzle: nozzle, ref, feeder, idx (the placement the part was picked for, -1
# when a checkpoint of an older build did not say), state ('picking': the vacuum was told to open and the pick has not finished; 'held': the
# pick finished, the nozzle was raised), at (where the part is believed to be: 'feeder' while it is picked, 'carry' once the nozzle is up with
# it, 'to_place' once the gantry was sent to the place point (written BEFORE the move leaves) and has not been seen to arrive, 'place' once the
# gantry was seen to arrive there or the nozzle was told to go down: a head reset that lets it go THERE can leave it on the board) and
# vacuum_open (whether the server believes that valve open). A BELIEF: the vacuum is a command, nothing senses it, and a part may or may not be
# on the nozzle. A run with no held list (an air run, a checkpoint of an older build) has none. Pure.
function Get-RunHeldList($r) {
    $out = @()
    if ($null -eq $r -or $null -eq $r.held) { return @($out) }
    foreach ($k in @($r.held.Keys | Sort-Object { [int]$_ })) {
        $h = $r.held[$k]
        $ix = -1
        if ($null -ne $h.idx) { $ix = [int]$h.idx }
        $at = 'carry'
        if ($null -ne $h.at -and [string]$h.at -ne "") { $at = [string]$h.at }
        $out += ,([ordered]@{ nozzle = [int]$k; ref = [string]$h.ref; feeder = [int]$h.feeder; idx = $ix; state = [string]$h.state; at = $at; vacuum_open = (Test-RunVacuumBelievedOpen ([int]$k)) })
    }
    return @($out)
}

# --- the placement ledger (step 21) -------------------------------------------------------------------------------------------------
#
# A placement is PENDING until the run commands something that cannot be taken back, and the ledger ($r.pl, by placement number idx) records
# how far each got: absent = pending; 'held' = a part was picked for it (the vacuum was told to open: a belief, not a reading); 'releasing' =
# the vacuum-off frame is about to be sent (written to the checkpoint BEFORE the frame leaves, so that a server that dies between the frame
# and the next write cannot forget that it may have let go); 'placed' = the vacuum-off frame left this PC at the place depth, so the part is
# believed to be on the board, UNCHECKED, and the placement is NEVER repeated. A stop before the vacuum-off leaves 'held'; the stop recovery
# (Resume-Run on a stopped run) carries a part that is still held to the reject station and puts the placement back to pending, or - when a head
# reset let the part go at the place point - counts it 'placed' and flags it unverified. Pure helpers below; none of them sends anything.

# A list of whole numbers as the compact text the checkpoint keeps: "0-3,5,7-9" (sorted, each once); "" for none.
function ConvertTo-RunRanges($ints) {
    $a = @($ints | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ } | Sort-Object -Unique)
    if ($a.Count -eq 0) { return "" }
    $parts = New-Object System.Collections.ArrayList
    $lo = $a[0]; $hi = $a[0]
    for ($i = 1; $i -lt $a.Count; $i++) {
        if ($a[$i] -eq $hi + 1) { $hi = $a[$i]; continue }
        if ($lo -eq $hi) { [void]$parts.Add([string]$lo) } else { [void]$parts.Add([string]$lo + "-" + [string]$hi) }
        $lo = $a[$i]; $hi = $a[$i]
    }
    if ($lo -eq $hi) { [void]$parts.Add([string]$lo) } else { [void]$parts.Add([string]$lo + "-" + [string]$hi) }
    return ($parts.ToArray() -join ",")
}

# The list of whole numbers a ConvertTo-RunRanges text stands for; an unreadable piece is skipped. Pure.
function ConvertFrom-RunRanges([string]$text) {
    $out = New-Object System.Collections.ArrayList
    if ($null -eq $text -or $text.Trim() -eq "") { return @() }
    foreach ($piece in @($text.Split(','))) {
        $t = $piece.Trim()
        if ($t -match '^(\d+)-(\d+)$') {
            $lo = [int]$Matches[1]; $hi = [int]$Matches[2]
            if ($hi -ge $lo -and ($hi - $lo) -le 100000) { for ($v = $lo; $v -le $hi; $v++) { [void]$out.Add($v) } }
        } elseif ($t -match '^\d+$') { [void]$out.Add([int]$t) }
    }
    return @($out.ToArray())
}

# The placement numbers whose ledger state is $state ('held', 'releasing' or 'placed'), sorted. Pure; $r.pl may be missing.
function Get-RunLedgerIdx($r, [string]$state) {
    $out = @()
    if ($null -eq $r -or $null -eq $r.pl) { return @($out) }
    foreach ($k in @($r.pl.Keys | Sort-Object { [int]$_ })) { if ([string]$r.pl[$k] -ceq $state) { $out += [int]$k } }
    return @($out)
}

# The placement numbers among $idxs that are still pending (not 'placed'; a 'held' or 'releasing' one never survives into a new table: the stop
# recovery resolves it first). Pure.
function Get-RunPendingIdx($r, $idxs) {
    $out = @()
    foreach ($ixv in @($idxs)) {
        $ix = [int]$ixv
        if ($null -ne $r.pl -and $r.pl.ContainsKey($ix) -and [string]$r.pl[$ix] -ceq 'placed') { continue }
        $out += $ix
    }
    return @($out)
}

# The figures of the ledger as the status and the checkpoint carry them. placed counts every placement that is not to be repeated, and
# unchecked says how many of them the run cannot vouch for: with the part check off (until plan step 22) every one. uncertain is the subset a
# head reset may have let go on the board (they are named in released). Pure.
function Get-RunCounts($r) {
    $placed = @(Get-RunLedgerIdx $r 'placed').Count
    $c = @{ rejected = 0; lost = 0; removed = 0; uncertain = 0 }
    if ($null -ne $r -and $null -ne $r.counts) { foreach ($k in @($c.Keys)) { if ($r.counts.ContainsKey($k)) { $c[$k] = [int]$r.counts[$k] } } }
    $unchecked = $placed
    if ($null -ne $r -and [string]$r.part_check -ceq 'on') { $unchecked = 0 }
    return [ordered]@{ placed = $placed; unchecked = $unchecked; rejected = [int]$c.rejected; lost = [int]$c.lost; removed = [int]$c.removed; uncertain = [int]$c.uncertain }
}

# The parts a stop recovery has resolved, newest last, as the checkpoint and the status keep them: nozzle, ref, feeder, idx, how (reset, closed,
# hand), outcome (rejected, lost, removed, placed_unverified). Pure.
function Get-RunReleasedList($r) {
    $out = @()
    if ($null -eq $r -or $null -eq $r.released) { return @($out) }
    foreach ($e in @($r.released)) {
        if ($null -eq $e) { continue }
        $out += ,([ordered]@{ nozzle = [int]$e.nozzle; ref = [string]$e.ref; feeder = [int]$e.feeder; idx = [int]$e.idx; how = [string]$e.how; outcome = [string]$e.outcome })
    }
    if ($out.Count -gt 24) { $out = @($out[($out.Count - 24)..($out.Count - 1)]) }
    return @($out)
}

# Whether the server BELIEVES nozzle $n's vacuum valve is open: $machineState.valves["v_<n>"], which Send-VacuumFrame moves when a frame left this
# PC, Invoke-HeadInit moves when its 00<n>q left (plan step 20 review) and Initialize-RunState sets for a checkpoint's held nozzles. A belief
# of a command, never a reading: the head board acknowledges nothing and no sensor reads the vacuum. $false when there is nothing to read.
# Null-safe, memory only, sends nothing.
# ⚠ Residuals, restated: the single-channel E-stop needs a person and is the only stop known to reach all three controllers; there is no EDM and
# no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing,
# so whether a part is on a nozzle is a belief, and the effect of 106r on a Z lift is unproven. This reads a belief; it is not a safety function.
function Test-RunVacuumBelievedOpen([int]$n) {
    try {
        if ($null -ne $machineState -and $null -ne $machineState.valves -and $machineState.valves.ContainsKey("v_$n")) { return [bool]$machineState.valves["v_$n"] }
    } catch { }
    return $false
}

# What a pick-mode START has to know about parts the machine may still hold (plan step 20, review). The vacuum is a command and the stop core
# closes no vacuum valve, so a run a STOP ended (or a restart interrupted) can leave a nozzle holding a part with its vacuum open, and the
# previous run's held list says which. Three lists, sorted, from $old (the previous run, or $null) and $nozzles (the plan's nozzles):
#   held_open - a nozzle on the previous run's held list whose vacuum is still believed open: the part may be on it;
#   plan_open - a plan nozzle whose vacuum is believed open that the previous run does not name (opened by hand, or left open): the same doubt;
#   released  - a nozzle on the previous run's held list whose vacuum has been closed since (by hand, or by a head reset: both send 00<n>q
#               and move the belief): the part was let go where the head stood, and the start goes ahead with a warning that says so.
# Pure apart from reading the valve belief; sends nothing.
# ⚠ Residuals, restated: the single-channel E-stop needs a person; no EDM; no guard interlock; no controller- or drive-enforced travel limit;
# racking undetected; the vendor boards acknowledge nothing, so none of these three lists is a reading of a part or a vacuum, only of what this
# server sent, and the effect of 106r on a Z lift is unproven. A refusal built on them stops no motion and is not a safety function.
function Get-RunPickStartView($old, $nozzles) {
    $heldOpen = @()
    $released = @()
    $planOpen = @()
    foreach ($h in @(Get-RunHeldList $old)) {
        if (Test-RunVacuumBelievedOpen ([int]$h.nozzle)) { $heldOpen += [int]$h.nozzle } else { $released += [int]$h.nozzle }
    }
    # A part a head reset (or a vacuum closed by hand) let go AFTER the stop is not on the held list any more: the stop recovery moved it to the
    # run's released list (step 21). It was let go where the head stood, which is what the warning says, so it counts here too.
    # Only a run that a stop or a restart ENDED (stopped, interrupted) is asked: its parts are the ones nobody has looked at yet. A run that
    # COMPLETED (its list is its history), one the operator ABANDONED (the abandon is the operator's word that they dealt with it) or a paused
    # one (it still expects its part) is not, so the warning is raised once, for the run just before this start, and not on every later start
    # (step 21 review).
    if ($null -ne $old -and ([string]$old.state -ceq 'stopped' -or [string]$old.state -ceq 'interrupted')) {
        foreach ($e in @(Get-RunReleasedList $old)) {
            if (([string]$e.outcome -ceq 'lost' -or [string]$e.outcome -ceq 'placed_unverified') -and $released -notcontains [int]$e.nozzle) { $released += [int]$e.nozzle }
        }
    }
    foreach ($nz in @($nozzles)) {
        if ((Test-RunVacuumBelievedOpen ([int]$nz)) -and ($heldOpen -notcontains [int]$nz)) { $planOpen += [int]$nz }
    }
    return @{ held_open = @($heldOpen | Sort-Object -Unique); plan_open = @($planOpen | Sort-Object -Unique); released = @($released | Sort-Object -Unique) }
}

# The active time of a run in ms: what it has been running, without the time it was paused or stopped, plus what the runs it resumed from
# had (active_base_ms: a stop recovery starts a new table, step 21). Memory only.
function Get-RunActiveMs($r) {
    $now = [double](Get-MonoMs)
    $active = 0.0
    if ($null -ne $r.started_ms) {
        $end = $now
        if ($null -ne $r.ended_ms) { $end = [double]$r.ended_ms }
        $active = [Math]::Max(0.0, $end - [double]$r.started_ms - [double]$r.paused_total_ms)
        if ($null -ne $r.paused_since_ms -and [string]$r.state -ceq 'paused') { $active = [Math]::Max(0.0, $active - ($now - [double]$r.paused_since_ms)) }
    }
    if ($null -ne $r.active_base_ms) { $active += [double]$r.active_base_ms }
    return $active
}

# The checkpoint run-state.json holds, as a shallow record (Write-JsonAtomic writes it with a depth of 5). done counts the placements
# that were completed and recorded; r_open is each nozzle's R steps turned and not yet turned back; held is each nozzle a part is believed
# to be held on (pick modes: its vacuum was told to open and has not been told to close); current is where the run was.
# Step 21 adds, keeping version 1 (a reader of an older file finds the new fields missing, and a reader of this one that knows only the old
# ones ignores them): the placement ledger (placed and releasing as compact ranges of placement numbers, attempts, counts, released), the
# datum's source and the three data files' hashes (a stop recovery compares them), and the active time.
function New-RunStateRecord($r) {
    $cur = [ordered]@{ ref = ""; nozzle = 0; feeder = 0; op = "" }
    if ($null -ne $r.current) { $cur = [ordered]@{ ref = [string]$r.current.ref; nozzle = [int]$r.current.nozzle; feeder = [int]$r.current.feeder; op = [string]$r.current.op } }
    $open = [ordered]@{}
    foreach ($k in @($r.r_open.Keys | Sort-Object { [int]$_ })) { $open[[string]$k] = [int]$r.r_open[$k] }
    $codes = @()
    foreach ($w in @($r.warnings)) { $codes += [string]$w.code }
    $att = [ordered]@{}
    if ($null -ne $r.attempts) { foreach ($k in @($r.attempts.Keys | Sort-Object { [int]$_ })) { if ([int]$r.attempts[$k] -gt 0) { $att[[string]$k] = [int]$r.attempts[$k] } } }
    $heldRec = @()
    foreach ($h in @(Get-RunHeldList $r)) { $heldRec += ,([ordered]@{ nozzle = [int]$h.nozzle; ref = [string]$h.ref; feeder = [int]$h.feeder; idx = [int]$h.idx; state = [string]$h.state; at = [string]$h.at }) }
    $files = $null
    if ($null -ne $r.files0) { $files = [ordered]@{ feeders = [string]$r.files0.feeders; cycle = [string]$r.files0.cycle; calibration = [string]$r.files0.calibration } }
    return [ordered]@{
        version = 1
        uid = [string]$r.uid
        mode = [string]$r.mode
        state = [string]$r.state
        why = [ordered]@{ code = [string]$r.why.code; msg = [string]$r.why.msg }
        total = [int]$r.total
        done = [int]$r.done
        done_idx = $r.done_idx
        batch = [int]$r.batch_i + 1
        batches = [int]$r.batch_count
        ops_issued = [int]$r.op_seq
        current = $cur
        r_open = $open
        held = @($heldRec)
        pause_each = [bool]$r.pause_each
        part_check = [string]$r.part_check
        plan_sha256 = [string]$r.plan_sha256
        plan_file = "run-plan.json"
        datum_id = [string]$r.datum_id
        datum_source = [string]$r.datum_source
        started_ms = [long]$r.started_wall_ms
        updated_at = (Get-RunWallIso)
        timers = [ordered]@{ move_ms = [int][Math]::Round([double]$r.timers.move_ms); z_ms = [int][Math]::Round([double]$r.timers.z_ms); r_ms = [int][Math]::Round([double]$r.timers.r_ms) }
        warnings = @($codes)
        ledger = [bool]$r.ledger
        placed = (ConvertTo-RunRanges (Get-RunLedgerIdx $r 'placed'))
        releasing = (ConvertTo-RunRanges (Get-RunLedgerIdx $r 'releasing'))
        attempts = $att
        counts = (Get-RunCounts $r)
        released = @(Get-RunReleasedList $r)
        files0 = $files
        active_ms = [int][Math]::Round((Get-RunActiveMs $r))
    }
}

# Writes run-state.json atomically (keeping the previous one as .bak). Returns whether it was written. A failure is recorded once a
# minute (state.write_failed) and never stops a run: the file is the record of what the run did, not what moves the machine.
function Save-RunState($r) {
    $path = ""
    if ($null -ne $runStateFile) { $path = [string]$runStateFile }
    if ($path -eq "") { return $false }
    try {
        Write-JsonAtomic $path (New-RunStateRecord $r) -Backup
        return $true
    } catch {
        $msg = (($_.Exception.Message -replace '\s+', ' ').Trim())
        $held = [long]0
        try {
            if (Test-JournalRate "run.state_write_failed" 60 ([ref]$held)) {
                Write-Journal "state.write_failed" ("run-state.json was not written (" + $msg + "). The previous file is kept, and the run goes on.") @{ file = "run-state.json"; error = $msg; suppressed = $held } "system"
            }
        } catch { }
        return $false
    }
}

# The status block (/api/status and /api/run/status): memory only, no ZMC call, no file. $null when there has been no run. The beliefs
# are stable words and numbers the page words in Persian; the warnings are the plan check's own.
function Get-RunStatus {
    $r = $script:run
    if ($null -eq $r) { return $null }
    $now = [double](Get-MonoMs)
    $active = Get-RunActiveMs $r
    $perPart = $null
    if ([int]$r.done -gt 0) { $perPart = [int][Math]::Round($active / [double]$r.done) }
    $cur = [ordered]@{ ref = ""; nozzle = 0; feeder = 0; op = "" }
    if ($null -ne $r.current) { $cur = [ordered]@{ ref = [string]$r.current.ref; nozzle = [int]$r.current.nozzle; feeder = [int]$r.current.feeder; op = [string]$r.current.op } }
    $open = [ordered]@{}
    foreach ($k in @($r.r_open.Keys | Sort-Object { [int]$_ })) { $open[[string]$k] = [int]$r.r_open[$k] }
    $warn = @()
    foreach ($w in @($r.warnings)) { $warn += ,([ordered]@{ code = [string]$w.code; args = $w.args }) }
    $beliefs = [ordered]@{}
    if ($null -ne $r.beliefs) { foreach ($k in @($r.beliefs.Keys)) { $beliefs[[string]$k] = $r.beliefs[$k] } }
    # The console-presence pause (step 19): whether it is on for this run, the limit, and how long the console has been silent. The
    # silent time is only worked out while the run is running, because only then does it matter; null otherwise.
    $silent = $null
    if ([string]$r.state -ceq 'running' -and [bool]$r.presence) {
        $silent = [int][Math]::Max(0.0, $now - (Get-RunPresenceRef $r))
    }
    $lim = Get-RunExecLimits
    # The board the run is on (1-based) of the boards it will do, for the page's «board k of N»: from the op being worked (its row's board_k)
    # and the count made at the start. Null where this server did not start the run (a checkpoint loaded after a restart has neither).
    $boardK = $null
    if ($null -ne $r.current -and [string]$r.current.ref -ne "" -and $null -ne $r.current.board_k) { $boardK = [int]$r.current.board_k + 1 }
    # Why a PAUSED run paused (each = the plan's pause after each part, operator, console_lost); empty in any other state.
    $pausedFor = ""
    if ([string]$r.state -ceq 'paused' -and $null -ne $r.paused_for) { $pausedFor = [string]$r.paused_for }
    $boardN = $null
    if ($null -ne $r.board_n -and [int]$r.board_n -gt 0) { $boardN = [int]$r.board_n }
    return [ordered]@{
        uid = [string]$r.uid
        mode = [string]$r.mode
        state = [string]$r.state
        why = [ordered]@{ code = [string]$r.why.code; msg = [string]$r.why.msg }
        total = [int]$r.total
        done = [int]$r.done
        batch = [ordered]@{ k = ([int]$r.batch_i + 1); n = [int]$r.batch_count }
        board = [ordered]@{ k = $boardK; n = $boardN }
        current = $cur
        beliefs = $beliefs
        warnings = @($warn)
        ms_per_part = $perPart
        r_open = $open
        held = @(Get-RunHeldList $r)
        pause_each = [bool]$r.pause_each
        pause_requested = ([bool]$r.pause_req -and (([string]$r.state -ceq 'running') -or ([string]$r.state -ceq 'pausing')))
        pause_reason = [string]$r.pause_reason
        paused_for = $pausedFor
        presence = [ordered]@{ enabled = [bool]$r.presence; limit_ms = [int]$lim.console_lost_ms; silent_ms = $silent }
        ops_issued = [int]$r.op_seq
        counts = (Get-RunCounts $r)
        released = @(Get-RunReleasedList $r)
        resumable = (Test-RunResumable $r)
    }
}

# Whether a run that a stop or a restart ended can be taken up again by Resume-Run (step 21): its state is stopped or interrupted, it is not the
# placeholder for a checkpoint that could not be read, its mode is one this build runs, and its checkpoint carries the placement ledger (a
# checkpoint of an older build does not, and what it placed cannot be told from it). Memory only; the files are looked at by Resume-Run.
function Test-RunResumable($r) {
    if ($null -eq $r) { return $false }
    $st = [string]$r.state
    if ($st -cne 'stopped' -and $st -cne 'interrupted') { return $false }
    if ([bool]$r.unreadable) { return $false }
    if ([string]$r.uid -eq "") { return $false }
    if (@(Get-RunModesBuilt) -cnotcontains [string]$r.mode) { return $false }
    if ($null -ne $r.ledger -and -not [bool]$r.ledger) { return $false }
    return $true
}

# --- the console's presence (step 19) ------------------------------------------------------------------------------------------

# The newest time the console counts as heard for this run, on the monotonic clock: the later of the server's newest stamp of a
# status poll ($script:consolePollMs, set when the request is queued) and the run's own reference (its start, and its last resume).
function Get-RunPresenceRef($r) {
    $ref = 0.0
    if ($null -ne $r.presence_from_ms) { $ref = [double]$r.presence_from_ms }
    if ($null -ne $script:consolePollMs -and [double]$script:consolePollMs -gt $ref) { $ref = [double]$script:consolePollMs }
    return $ref
}

# The tick's presence check (Invoke-MachineTick, ahead of Step-Run): a run that is RUNNING, whose console-presence setting is on, and
# whose console has not been heard for console_lost_ms (10 s) is asked to pause, with the reason console_lost. A pause, not a stop:
# it is honoured at the next boundary, nothing is sent, and the operator resumes it. A run that is already pausing or paused is left
# as it is, so the request is made once per silence (a resume re-arms the reference). Sends nothing and moves nothing; a throw is the
# tick's, which records it and goes on. Returns whether a pause was requested.
# ⚠ Not a safety function: that the console is heard says nothing about the machine, and that it is not heard stops nothing. The
# standing residuals are unchanged: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three
# controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1
# against Y2) undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
function Update-RunPresence {
    $r = $script:run
    if ($null -eq $r) { return $false }
    if ([string]$r.state -cne 'running') { return $false }
    if (-not [bool]$r.presence) { return $false }
    $lim = Get-RunExecLimits
    $silent = [double](Get-MonoMs) - (Get-RunPresenceRef $r)
    if ($silent -lt [double]$lim.console_lost_ms) { return $false }
    $r.console_silent_ms = [int][Math]::Round($silent)
    $res = Request-Pause 'console_lost'
    return [bool]$res.ok
}

# Copies the status block into $machineState.run, for the answers that send the whole state. Never throws.
function Update-RunBlock {
    try { if ($null -ne $machineState) { $machineState.run = Get-RunStatus } } catch { }
}

# --- the preflight and the watch ---------------------------------------------------------------------------------------------

# Why the machine may not start or resume a run now, or $null. Read at the start, at a resume and before each batch, from memory
# except for the gantry's idle flags (two ZMC reads). @{ code; text }. $nozzles are the plan's nozzles. Sends nothing.
#   armed, gantry enabled, a datum; no STOP pending or holding; the head board not restarted and heard in the last 5 s (the tick's ping,
#   never a ping of its own); every plan nozzle homed, believed up and past its busy window; the ZMC answering (the last call got a return
#   code); no gantry move awaited or judged off target, and both axes idle; the gantry board's position stream not silent (a board never
#   heard is not flagged), and in a pick mode the gantry board not restarted and no feeder stroke queued (feeder_busy).
# ⚠ A nozzle that is 'believed up' is up by the server's timing model, and the head board reports no height. Residuals as in the
# header: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or drive-enforced travel limit;
# racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
function Get-RunPreflightProblem($nozzles, [bool]$pickMode) {
    if (-not [bool]$machineState.armed) { return @{ code = 'not_armed'; text = "The machine is not armed" } }
    if (-not [bool]$machineState.gantry_enabled) { return @{ code = 'gantry_not_enabled'; text = "The gantry drives are not enabled" } }
    if (-not [bool]$machineState.datum_set) { return @{ code = 'datum_lost'; text = "No datum is set, so no gantry position can be trusted" } }
    $sr = Get-StopRefusal
    if ($null -ne $sr) { return @{ code = [string]$sr.code; text = [string]$sr.text } }
    if ([bool]$machineState.head_needs_reset) { return @{ code = 'head_rebooted'; text = "The head board announced itself again after the last head reset, so its lifts are not where they were believed to be" } }
    $hp = [string](Get-RunPlanHeadProblem)
    if ($hp -ne "") { return @{ code = 'head_unreachable'; text = $hp } }
    $unhomed = @()
    if (-not [bool]$machineState.z_homed) { $unhomed = @($nozzles) }
    else { foreach ($n in @($nozzles)) { if (@($machineState.z_unhomed) -contains [int]$n) { $unhomed += [int]$n } } }
    if ($unhomed.Count -gt 0) { return @{ code = 'nozzle_unhomed'; text = ("Nozzle " + ((@($unhomed | Sort-Object -Unique)) -join ", ") + " has no known height: it has not been homed since the last head reset") } }
    $now = [double](Get-MonoMs)
    $down = @()
    foreach ($n in @($nozzles)) { if (Test-NozzleBelievedDown ([int]$n) $now) { $down += [int]$n } }
    if ($down.Count -gt 0) { return @{ code = 'nozzle_not_up'; text = ("Nozzle " + ((@($down | Sort-Object -Unique)) -join ", ") + " is believed down or still moving") } }
    # A pick mode strokes feeders, and a stroke is refused while ANY nozzle is believed down (the overlap rule: Add-CycleFeederStroke), the
    # plan's or not, so a nozzle outside the plan that is down would fault the run at its first stroke. It is refused here, before anything moves.
    if ($pickMode -and (Test-AnyNozzleBelievedDown $now)) { return @{ code = 'nozzle_not_up'; text = ("A feeder stroke is refused while any nozzle is down, and " + ((@(Get-BelievedDownNozzles $now)) -join ", ") + " is believed down or still moving") } }
    if (-not $controllerConnected) { return @{ code = 'zmc_silent'; text = "The ZMC is not connected" } }
    $zl = $script:zmcLast
    if ($null -ne $zl -and $null -eq $zl.rc) { return @{ code = 'zmc_silent'; text = "The ZMC's last call got no return code" } }
    if ($null -ne $script:gantryTarget) { return @{ code = 'gantry_busy'; text = "A gantry move is still being checked" } }
    if ($null -ne $script:gantryOffTarget) { return @{ code = 'gantry_off_target'; text = ("The last gantry move ended off target: " + [string]$script:gantryOffTarget) } }
    if (-not (Test-AxesIdle)) { return @{ code = 'axes_not_idle'; text = "The gantry axes are not idle" } }
    if ([bool]$machineState.gantry_stream_silent) { return @{ code = 'gantry_board_silent'; text = "The gantry board's position stream has gone silent" } }
    if ($pickMode -and [bool]$machineState.gantry_board_restarted) { return @{ code = 'gantry_board_restarted'; text = "The gantry board announced itself again after this session's init, so its parameter set is gone" } }
    # A feeder stroke still queued would be pulsing a feeder under a nozzle that is about to go down (the overlap rule), and the run's own
    # placements leave none queued at a batch boundary (the drop's Z down waits for the queue to drain), so a stroke here is not the run's.
    if ($pickMode -and (Get-RunFeederQueued 0) -gt 0) { return @{ code = 'feeder_busy'; text = "A feeder stroke is still queued, so a feeder is being pulsed" } }
    return $null
}

# What a running run must see on every step, from memory only (no ZMC call): the flags a stop clears, a head or gantry board that
# restarted, the position stream gone silent, a limit token, a datum of another frame, a gantry move judged off target, and a plan
# nozzle whose R is not where the run left it. $null when all is as it was at the start. @{ code; text }. Resume-Run asks it too, and
# NOTHING is forgiven there: a limit token the gantry board reported while the run was paused still counts (limit0 is the figure read
# at the START and is never moved), and so does an R turn made by hand while it was paused (r_changed). A STOP RECOVERY (Start-RunCore with
# a resume record, step 21) asks it over its new table, which carries the old run's R zeros (a run the stop ended in this session) so that an
# R turned by hand while the run stood is refused (r_changed), and whose limit baseline is the count of limit reports when the CURRENT datum
# was set: the Reset that made that datum re-homed the gantry (and homing can raise a report), so what was reported before it is forgiven,
# and a limit reported after it refuses the recovery (limit_token). A recovery after a server restart has no R zeros (the server's count of
# R steps starts again at 0): it takes the count now less what the run left turned, so a turn made by hand while the server was down is not seen.
#   vacuum_changed - (pick modes) a nozzle the run holds a part on has its vacuum valve believed closed: the run opened it and has not
#               closed it, so only something else (a manual route, while the run was paused) can have.
#   r_changed - R is open loop (no home, no report) and the run works in RELATIVE steps on the assumption that a plan nozzle stands
#               where it stood at the start, plus what this run turned and has not yet turned back (r_open). The server's own count of
#               the R steps it has sent (Move-NozzleR keeps $machineState.r_steps, and every R route goes through it) is compared with
#               that figure; any other R command, from a manual route, would put the next part at the wrong angle with nothing to say so.
# ⚠ A limit report or a hand-turned nozzle is read from what the SERVER heard and sent: the vendor boards acknowledge nothing. Residuals,
# unchanged: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or drive-enforced travel limit;
# racking undetected; the effect of 106r on a Z lift is unproven.
function Get-RunWatchProblem($r) {
    if (-not [bool]$machineState.armed) { return @{ code = 'not_armed'; text = "The machine was disarmed during the run" } }
    if (-not [bool]$machineState.gantry_enabled) { return @{ code = 'gantry_not_enabled'; text = "The gantry drives were disabled during the run" } }
    if (-not [bool]$machineState.datum_set) { return @{ code = 'datum_lost'; text = "The datum was forgotten during the run" } }
    if (Test-RunOtherDatum ([string]$r.datum_id) ([string]$r.datum_source) ([string]$machineState.datum_id) ([string]$machineState.datum_source)) {
        return @{ code = 'datum_changed'; text = "A different datum was set during the run, so its positions are in another frame" }
    }
    # P1: the SAME frame is not enough during a run. The frame's id survives a Reset (two home-switch datums carry one signature), but a datum taken
    # while the run goes is a new origin under the machine: the gantry was homed again and its counter reset, and the repeatability of that is not
    # measured. This is the run's own check, and it is STRICTER than the frame comparison above AND than the watch before P1 (which let two home-switch datums pass
    # whatever their ids): it compares the datum EVENT. A Reset between a pause and its resume therefore refuses the resume; a stopped run taken up again starts a
    # new execution with the current event as its baseline. A run whose record carries no event (restored from run-state.json) has nothing to compare and is
    # judged by the frame alone, as above (scripts/test_cycle_sim.ps1 pins that exemption).
    $evRun = [string]$r.datum_event_id
    if ($evRun -ne "" -and [string]$machineState.datum_event_id -cne $evRun) {
        return @{ code = 'datum_changed'; text = "A new datum was taken during the run (the gantry was homed or its reference re-taken), so its counter was reset under the run even though the frame is the same" }
    }
    if ([bool]$machineState.head_needs_reset) { return @{ code = 'head_rebooted'; text = "The head board announced itself again during the run" } }
    if ([bool]$machineState.gantry_stream_silent) { return @{ code = 'gantry_board_silent'; text = "The gantry board's position stream went silent during the run" } }
    if ([bool]$r.pick_mode -and [bool]$machineState.gantry_board_restarted) { return @{ code = 'gantry_board_restarted'; text = "The gantry board announced itself again during the run" } }
    $lt = [long]0
    if ($null -ne $script:boardLimitTokens) { $lt = [long]$script:boardLimitTokens }
    if ($lt -gt [long]$r.limit0) { return @{ code = 'limit_token'; text = ("The gantry board reported a limit (" + [string]$script:boardLimitLast + ") since the run started") } }
    if ($null -ne $script:gantryOffTarget) { return @{ code = 'gantry_off_target'; text = [string]$script:gantryOffTarget } }
    # A nozzle the run holds a part on keeps its vacuum open (a stop and a pause leave it so). If the server's belief says that valve was
    # closed by something other than the run (a manual route while the run was paused), the run's held list is no longer true.
    if ([bool]$r.pick_mode -and $null -ne $r.held) {
        foreach ($hn in @($r.held.Keys | Sort-Object { [int]$_ })) {
            $vopen = $false
            if ($null -ne $machineState.valves -and $machineState.valves.ContainsKey("v_$hn")) { $vopen = [bool]$machineState.valves["v_$hn"] }
            if (-not $vopen) { return @{ code = 'vacuum_changed'; text = ("Nozzle " + [int]$hn + "'s vacuum is no longer believed open, although the run holds a part on it: something other than the run closed it") } }
        }
    }
    foreach ($nz in @($r.nozzles)) {
        $n = [int]$nz
        $have = 0
        if ($null -ne $machineState.r_steps -and $machineState.r_steps.ContainsKey("r_$n")) { $have = [int]$machineState.r_steps["r_$n"] }
        $want = 0
        if ($null -ne $r.r_base -and $r.r_base.ContainsKey($n)) { $want = [int]$r.r_base[$n] }
        if ($null -ne $r.r_open -and $r.r_open.ContainsKey($n)) { $want += [int]$r.r_open[$n] }
        if ($have -ne $want) {
            return @{ code = 'r_changed'; text = ("Nozzle " + $n + "'s R has been turned by something other than the run: the server has sent " + $have + " steps to it in all, the run left it at " + $want) }
        }
    }
    return $null
}

# Whether the data the run was computed from is still the data on disk: feeders.json, cycle.json and nozzle-calibration.json, by sha256,
# against the figures taken when the run started ($r.files0). Asked by Resume-Run ONLY (it reads three files, so the tick's per-step
# watch does not ask it). The run keeps, in memory, every position, depth and setting it computed at its start, so a file edited while the
# run was paused (everything is allowed then) would be ignored by the resumed run without a word, and the operator would believe the new
# value was in use. So a resume REFUSES with run_files_changed, naming the files: nothing is forgiven, as with the limit count and the R
# count. The way on is to put the file back, or to abandon the run and start another from the new data. A file that cannot be read now
# hashes as '' and counts as changed (the safe direction). A run with no record of its files (none made by this build) is not judged.
# Reads the three files; sends nothing, writes nothing. @{ code; text } or $null.
# ⚠ Not a safety function; the residuals are unchanged: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no
# controller- or drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is
# unproven.
function Get-RunFilesProblem($r) {
    if ($null -eq $r -or $null -eq $r.files0) { return $null }
    $now = [ordered]@{
        'feeders.json' = [string](Get-RunFileSha256 ([string]$feedersFile))
        'cycle.json' = [string](Get-RunFileSha256 ([string]$cycleFile))
        'nozzle-calibration.json' = [string](Get-RunFileSha256 ([string]$calibFile))
    }
    $was = @{ 'feeders.json' = [string]$r.files0.feeders; 'cycle.json' = [string]$r.files0.cycle; 'nozzle-calibration.json' = [string]$r.files0.calibration }
    $changed = @()
    foreach ($name in @($now.Keys)) { if ([string]$now[$name] -cne [string]$was[$name]) { $changed += [string]$name } }
    if ($changed.Count -eq 0) { return $null }
    return @{ code = 'run_files_changed'; text = ("The data this run was computed from has changed since it started (" + ($changed -join ", ") + "), and a run keeps the positions and settings it computed at its start. Put the file back, or abandon the run and start another from the new data") }
}

# True when nothing of the run's is moving or pending: every plan nozzle up and past its busy window, no R turn still inside its busy
# window, no gantry move awaited, no feeder stroke queued and no blow open. The condition of a pause. Memory only.
function Test-RunSettled($r) {
    $now = [double](Get-MonoMs)
    foreach ($n in @($r.nozzles)) {
        if (Test-NozzleBelievedDown ([int]$n) $now) { return $false }
        if ($r.r_busy.ContainsKey([int]$n) -and $now -lt [double]$r.r_busy[[int]$n]) { return $false }
    }
    if ($null -ne $script:gantryTarget) { return $false }
    if ((Get-RunFeederQueued 0) -gt 0) { return $false }
    if ($null -ne $script:blowOpen -and $script:blowOpen.Count -gt 0) { return $false }
    return $true
}

# How many feeder frames are queued, for feeder $fd or (0) for all of them. A stroke's three frames are one at the board and two here:
# the first goes out when the stroke is asked for, the other two wait in the feeder worker's queue, so a count of 0 means the worker has
# sent the stroke's last frame (or nothing was queued). Read under the queue's own lock, as the server's Z-down gate reads it. Memory only;
# null-safe, and 0 when the queue cannot be read.
function Get-RunFeederQueued([int]$fd = 0) {
    $queued = 0
    try {
        if ($null -ne $feederSync -and $null -ne $feederSync.queue) {
            [System.Threading.Monitor]::Enter($feederSync.queue.SyncRoot)
            try {
                if ($fd -le 0) { $queued = [int]$feederSync.queue.Count }
                else { foreach ($e in $feederSync.queue) { if ([int]$e.feeder -eq $fd) { $queued++ } } }
            } finally { [System.Threading.Monitor]::Exit($feederSync.queue.SyncRoot) }
        }
    } catch { $queued = 0 }
    return $queued
}

# --- the run object and its ops ------------------------------------------------------------------------------------------------

# The sha256 of a text (UTF-8) as 64 lower-case hex digits, or '' when it cannot be hashed. Reads nothing else.
function Get-RunTextSha256([string]$text) {
    $hasher = $null
    try {
        $hasher = [System.Security.Cryptography.SHA256]::Create()
        return ([System.BitConverter]::ToString($hasher.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($text)))).Replace("-", "").ToLowerInvariant()
    } catch {
        return ""
    } finally {
        if ($null -ne $hasher) { $hasher.Dispose() }
    }
}

# The warnings the EXECUTOR adds to a run's own (the plan check's are Get-RunPlanCodes, which the page test pins):
#   air_no_clearance - a visit whose depth leaves no air under hover_mm (the nozzle is not lowered there);
#   air_hover_low    - hover_mm is under hover_floor_mm (1 mm): an 'air' visit then stops at the pick or place surface, or within a
#                      millimetre of it, and a Z height is a timed belief - 'air' would be a touch (hover_mm is allowed down to 0);
#   r_not_returned   - the run before this one left R turned (its checkpoint's r_open was not empty), and R has no home to read;
#   r_unknown        - the checkpoint of the run before this one could not be read (state_unreadable), so whether a nozzle was left
#                      turned is not known, and R has no home to read;
#   advance_after_pick - (pick modes, step 20) a feeder of the plan advances AFTER its pick (feeders.json advance 'after_pick'), so the run
#                      does not stroke it before its first pick: the part it picks first is the one the tape already presents, which the run
#                      cannot see (nothing senses a part). A feeder that was never advanced since the tape was loaded has nothing there;
#   previous_run_held - (pick modes, step 20 review) the run before this one left a part held on a nozzle (a STOP closes no vacuum), and that
#                      nozzle's vacuum has been closed since, by hand or by a head reset, so the part was let go wherever the head stood.
#                      The start is not refused (nothing is believed held any more) and the operator is told to look.
#   resumed_after_stop - (step 21) this run is a RECOVERY: a stop or a restart ended the run before it, and this one carries its books (the
#                      placements that were placed and are not repeated, the parts a head reset let go, the R turns it undoes first, the
#                      parts it carries to the reject station before it picks again). Every part count in it is a belief.
#   previous_run_resumable - (step 21 review) a FRESH start over a run that a stop or a restart ended, that placed parts, and that the stop
#                      recovery could still take up: the new run will not know those placements, so it will place parts on the same pads again
#                      if the board is the same one. Not refused (starting a new board after a stopped one is the normal way on), but said.
function Get-RunExecWarningCodes { return @('air_no_clearance', 'air_hover_low', 'r_not_returned', 'r_unknown', 'advance_after_pick', 'previous_run_held', 'resumed_after_stop', 'previous_run_resumable') }

# The depth in mm below home an AIR visit lowers the nozzle to, or why it is not lowered. $depth is the validator's pick or place
# depth for the row (the depth the nozzle would press to, with the pick bite or the place press in it), $allowance is that bite or
# press, and $hover is cycle.json's hover_mm. The air depth is the depth less the allowance (the surface the part would be touched at)
# less the hover, so the nozzle stops hover_mm ABOVE the surface and not at it. Returns @{ mm; skip } with skip '' (lower to mm),
# 'unknown' (the plan could not work the depth out: air_depth_unknown) or 'no_clearance' (the result is not below home). Pure.
function Get-RunAirDepth($depth, [double]$allowance, [double]$hover) {
    if ($null -eq $depth) { return @{ mm = $null; skip = 'unknown' } }
    $mm = [double]$depth - $allowance - $hover
    if ($mm -le 0.0) { return @{ mm = $null; skip = 'no_clearance' } }
    return @{ mm = [Math]::Round($mm, 3); skip = '' }
}

# The rows the check computed, by placement number. positions_all is asked for by Start-Run (keep_all_positions).
function New-RunRows($check) {
    $rows = @{}
    foreach ($p in @($check.summary.positions_all)) {
        if ($null -eq $p) { continue }
        $rows[[int]$p.idx] = $p
    }
    return $rows
}

# One op: the placement's identity (idx, n, ref, feeder, row) with the op's kind, its label (the stable word the status shows as
# current.op) and its own fields.
function New-RunOp($base, [string]$kind, [string]$label, $extra) {
    $op = @{}
    foreach ($key in @($base.Keys)) { $op[$key] = $base[$key] }
    $op.k = $kind
    $op.label = $label
    if ($null -ne $extra) { foreach ($key in @($extra.Keys)) { $op[$key] = $extra[$key] } }
    return $op
}

# The ops of one batch, placement after placement (docs/CYCLE.md, "The air ops"). For a placement:
#   move_pick, wait_gantry                     - to the feeder's pick point for this nozzle, and the arrival read-back
#   z_down, wait_z, z_up, wait_z               - lower to hover over the pick depth, raise (skipped when there is no air under hover)
#   boundary                                   - a pause is honoured here (the head is over the feeder, every nozzle up)
#   r_turn                                     - turn R by the part's angle from the pocket's, as the move to the place point starts
#   move_place, wait_gantry (and R's window)   - to the place point
#   z_down, wait_z, z_up, wait_z               - lower to hover over the place depth, raise
#   r_back, record, boundary                   - turn R back (net R zero), count the placement, and honour pause_each / a pause
# The ops send nothing here: they are data, run by Invoke-RunOp. Returns the list as one object (the comma).
# A pick-mode run (step 20) gets New-RunPickBatchOps's list instead, which is not this one with a vacuum added: it has no place point.
function New-RunBatchOps($r, $idxs) {
    # A placement the ledger says is done is not built again (a stop recovery resumes a run whose placements are partly placed).
    $idxs = @(Get-RunPendingIdx $r $idxs)
    if ([bool]$r.pick_mode) { return ,(New-RunPickBatchOps $r $idxs) }
    $lim = Get-RunExecLimits
    $ops = New-Object System.Collections.ArrayList
    foreach ($ixv in @($idxs)) {
        $ix = [int]$ixv
        $row = $r.rows[$ix]
        $n = [int]$row.nozzle
        $base = @{ idx = $ix; n = $n; ref = [string]$row.ref; feeder = [int]$row.feeder; row = $row }
        $pa = Get-RunAirDepth $row.pick_depth_mm ([double]$r.bite_mm) ([double]$r.hover_mm)
        $qa = Get-RunAirDepth $row.place_depth_mm ([double]$r.press_mm) ([double]$r.hover_mm)
        $steps = 0
        if ($null -ne $row.r_delta_deg) { $steps = [int][Math]::Round([double]$row.r_delta_deg * [double]$lim.r_steps_per_deg) }
        [void]$ops.Add((New-RunOp $base 'move' 'move_pick' @{ x = [double]$row.pick_x; y = [double]$row.pick_y; first = $true }))
        [void]$ops.Add((New-RunOp $base 'wait_gantry' 'move_pick' @{ r_wait = $false }))
        if ($pa.skip -ceq '') {
            [void]$ops.Add((New-RunOp $base 'z_down' 'z_pick' @{ mm = [double]$pa.mm }))
            [void]$ops.Add((New-RunOp $base 'wait_z' 'z_pick' @{}))
            [void]$ops.Add((New-RunOp $base 'z_up' 'z_pick' @{}))
            [void]$ops.Add((New-RunOp $base 'wait_z' 'z_pick' @{}))
        }
        [void]$ops.Add((New-RunOp $base 'boundary' 'z_pick' @{ each = $false; last = $false }))
        if ($steps -ne 0) { [void]$ops.Add((New-RunOp $base 'r_turn' 'move_place' @{ steps = $steps; deg = [double]$row.r_delta_deg })) }
        [void]$ops.Add((New-RunOp $base 'move' 'move_place' @{ x = [double]$row.place_x; y = [double]$row.place_y; first = $false }))
        [void]$ops.Add((New-RunOp $base 'wait_gantry' 'move_place' @{ r_wait = ($steps -ne 0) }))
        if ($qa.skip -ceq '') {
            [void]$ops.Add((New-RunOp $base 'z_down' 'z_place' @{ mm = [double]$qa.mm }))
            [void]$ops.Add((New-RunOp $base 'wait_z' 'z_place' @{}))
            [void]$ops.Add((New-RunOp $base 'z_up' 'z_place' @{}))
            [void]$ops.Add((New-RunOp $base 'wait_z' 'z_place' @{}))
        }
        if ($steps -ne 0) { [void]$ops.Add((New-RunOp $base 'r_back' 'r_back' @{})) }
        [void]$ops.Add((New-RunOp $base 'record' 'record' @{}))
        [void]$ops.Add((New-RunOp $base 'boundary' 'record' @{ each = $true; last = ($ix -eq [int]$r.last_idx) }))
    }
    return ,$ops
}

# The ops of one batch of a pick_to_reject run (step 20), placement after placement, one nozzle at a time. For a placement:
#   feed                                       - (advance 'before_pick') the feeder's stroke, asked for as the gantry LEAVES for it, with every
#                                                nozzle believed up (Add-CycleFeederStroke); the stroke then falls while the gantry travels
#   move_pick, wait_gantry                     - to the feeder's pick point for this nozzle, and the arrival read-back
#   waitfeed                                   - until the feeder has been at rest for its tape_settle_ms, measured from the moment the stroke's
#                                                last frame LEFT this PC (Test-FeederAtRest); never a computed time
#   vacuum_on                                  - the nozzle's vacuum, before the Z move and with no settle (the vendor's own order, section 10.35)
#   z_down, wait_z, [dwell], z_up, wait_z      - to the pick depth (the validator's: feeder depth + tip delta + pick bite), the pick dwell (cycle.json
#                                                dwell.pick_ms, 0 as the vendor has it: no op then), and up
#   hold                                       - the placement is 'held': a BELIEF (the vacuum was told to open; nothing senses a part)
#   boundary                                   - a pause is honoured here (every nozzle up, a part held, no stroke queued)
#   move_reject                                - the gantry is told to go to the reject station for this nozzle (R - top_link - off_n)
#   feed                                       - (advance 'after_pick') the feeder's stroke, asked for once the gantry has been told to leave
#   wait_gantry                                - the arrival read-back
#   z_down, wait_z                             - to the drop depth as taught (the z_down op waits for any stroke still queued)
#   vacuum_off, [blow_on, wait_blow, blow_off] - the part is let go; a blow pair ONLY when cycle.json's blow.enabled, in the vendor's order
#   z_up, wait_z                               - up (the Z waits for the blow)
#   record, boundary                           - the placement is counted with the outcome 'test_reject', and pause_each / a request is honoured
# R is not turned and no place point is visited. The ops send nothing here: they are data, run by Invoke-RunOp. Returns the list as one object.
# A PRODUCTION run (step 21) has the same pick half, up to and including its boundary, and then goes to the BOARD and not to the reject station:
#   r_turn                                     - R by the part's angle from the pocket's (cycle.json: Get-RunAngleDelta), as the move to the place point starts
#   move                                       - to the place point for this nozzle (T - top_link - off_n, nozzle_1 frame); an 'after_pick' feeder is stroked
#                                                once the gantry has been told to leave, as in pick_to_reject
#   wait_gantry                                - the arrival read-back, and R's busy window
#   z_down, wait_z                             - to the place depth (the validator's: the board plane at T, less the package thickness, plus the place press
#                                                and the nozzle's tip delta). The nozzle's held entry is marked at='place' BEFORE the frame leaves, because a
#                                                head reset that lets go of a part THERE can leave it on the board (see the ledger)
#   vacuum_off, [blow_on, wait_blow, blow_off] - the part is let go (the checkpoint says 'releasing' BEFORE the frame leaves and 'placed' once it did; the
#                                                placement is counted and cycle.place is written in the same step); a blow pair ONLY when blow.enabled, in the
#                                                vendor's order, so the Z waits for the blow
#   [dwell], z_up, wait_z                      - cycle.json dwell.place_ms (0 as the vendor has it: no op then), and up
#   r_back, boundary                           - R turned back (net R zero), and pause_each / a pause request is honoured
# There is no record op in a production run: the vacuum_off op counts the placement itself, so that nothing can lie between a part being let go and
# the ledger knowing it.
# ⚠ This order is the machine's safety order for a pick, and none of it is sensed: a stroke is commanded and the one fact is when its last
# frame left this PC; a vacuum is a command and 'held' a belief; a Z height is a belief. Residuals, unchanged: the E-stop is single-channel and
# needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against
# Y2) undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
function New-RunPickBatchOps($r, $idxs) {
    $ops = New-Object System.Collections.ArrayList
    $lim = Get-RunExecLimits
    $production = ([string]$r.mode -ceq 'production')
    foreach ($ixv in @($idxs)) {
        $ix = [int]$ixv
        $row = $r.rows[$ix]
        $n = [int]$row.nozzle
        $fd = [int]$row.feeder
        $base = @{ idx = $ix; n = $n; ref = [string]$row.ref; feeder = $fd; row = $row }
        $fc = $r.feeder_cfg[$fd]
        $rg = $r.reject_g[$n]
        $before = ([string]$fc.advance -cne 'after_pick')
        $stroke = @{ interval_ms = [int]$fc.interval_ms }
        if ($before) { [void]$ops.Add((New-RunOp $base 'feed' 'feed' $stroke)) }
        [void]$ops.Add((New-RunOp $base 'move' 'move_pick' @{ x = [double]$row.pick_x; y = [double]$row.pick_y; first = $true }))
        [void]$ops.Add((New-RunOp $base 'wait_gantry' 'move_pick' @{ r_wait = $false }))
        $expect = 'maybe'
        if ($before) { $expect = 'stroked' }
        [void]$ops.Add((New-RunOp $base 'waitfeed' 'wait_feeder' @{ settle_ms = [int]$fc.settle_ms; interval_ms = [int]$fc.interval_ms; expect = $expect }))
        [void]$ops.Add((New-RunOp $base 'vacuum_on' 'vacuum_on' @{}))
        [void]$ops.Add((New-RunOp $base 'z_down' 'z_pick' @{ mm = [double]$row.pick_depth_mm }))
        [void]$ops.Add((New-RunOp $base 'wait_z' 'z_pick' @{}))
        if ([int]$r.dwell_pick_ms -gt 0) { [void]$ops.Add((New-RunOp $base 'dwell' 'z_pick' @{ ms = [int]$r.dwell_pick_ms })) }
        [void]$ops.Add((New-RunOp $base 'z_up' 'z_pick' @{}))
        [void]$ops.Add((New-RunOp $base 'wait_z' 'z_pick' @{}))
        [void]$ops.Add((New-RunOp $base 'hold' 'z_pick' @{}))
        [void]$ops.Add((New-RunOp $base 'boundary' 'z_pick' @{ each = $false; last = $false }))
        if ($production) {
            $steps = 0
            if ($null -ne $row.r_delta_deg) { $steps = [int][Math]::Round([double]$row.r_delta_deg * [double]$lim.r_steps_per_deg) }
            if ($steps -ne 0) { [void]$ops.Add((New-RunOp $base 'r_turn' 'move_place' @{ steps = $steps; deg = [double]$row.r_delta_deg })) }
            # The place move and its arrival read-back carry place = $true (step 21 review): the held part's entry goes to 'to_place' BEFORE the
            # move is sent (write-ahead) and to 'place' when the carriage is seen to arrive, so a stop anywhere in the leg is classified by
            # where the carriage was, and not by whether the nozzle had started down.
            [void]$ops.Add((New-RunOp $base 'move' 'move_place' @{ x = [double]$row.place_x; y = [double]$row.place_y; first = $false; place = $true }))
            if (-not $before) { [void]$ops.Add((New-RunOp $base 'feed' 'feed' $stroke)) }
            [void]$ops.Add((New-RunOp $base 'wait_gantry' 'move_place' @{ r_wait = ($steps -ne 0); place = $true }))
            [void]$ops.Add((New-RunOp $base 'z_down' 'z_place' @{ mm = [double]$row.place_depth_mm; at_place = $true }))
            [void]$ops.Add((New-RunOp $base 'wait_z' 'z_place' @{}))
            [void]$ops.Add((New-RunOp $base 'vacuum_off' 'vacuum_off' @{ place = $true }))
            if ([bool]$r.blow_enabled) {
                [void]$ops.Add((New-RunOp $base 'blow_on' 'blow' @{ ms = [int]$r.blow_ms }))
                [void]$ops.Add((New-RunOp $base 'wait_blow' 'blow' @{}))
                [void]$ops.Add((New-RunOp $base 'blow_off' 'blow' @{}))
            }
            if ([int]$r.dwell_place_ms -gt 0) { [void]$ops.Add((New-RunOp $base 'dwell' 'z_place' @{ ms = [int]$r.dwell_place_ms })) }
            [void]$ops.Add((New-RunOp $base 'z_up' 'z_place' @{}))
            [void]$ops.Add((New-RunOp $base 'wait_z' 'z_place' @{}))
            if ($steps -ne 0) { [void]$ops.Add((New-RunOp $base 'r_back' 'r_back' @{})) }
            [void]$ops.Add((New-RunOp $base 'boundary' 'record' @{ each = $true; last = ($ix -eq [int]$r.last_idx) }))
            continue
        }
        [void]$ops.Add((New-RunOp $base 'move' 'move_reject' @{ x = [double]$rg.x; y = [double]$rg.y; first = $false }))
        # An after-pick stroke is asked for once the gantry has been told to LEAVE the feeder (step 20 review): the stroke's first frame is the
        # rest state and its q follows one interval later, so the nozzle that was just raised is already travelling away when the tape
        # advances. That is margin, not clearance: nothing here measures how far the head has moved, and 'believed up' is the timing model's.
        if (-not $before) { [void]$ops.Add((New-RunOp $base 'feed' 'feed' $stroke)) }
        [void]$ops.Add((New-RunOp $base 'wait_gantry' 'move_reject' @{ r_wait = $false }))
        [void]$ops.Add((New-RunOp $base 'z_down' 'z_reject' @{ mm = [double]$r.drop_mm }))
        [void]$ops.Add((New-RunOp $base 'wait_z' 'z_reject' @{}))
        [void]$ops.Add((New-RunOp $base 'vacuum_off' 'vacuum_off' @{}))
        if ([bool]$r.blow_enabled) {
            [void]$ops.Add((New-RunOp $base 'blow_on' 'blow' @{ ms = [int]$r.blow_ms }))
            [void]$ops.Add((New-RunOp $base 'wait_blow' 'blow' @{}))
            [void]$ops.Add((New-RunOp $base 'blow_off' 'blow' @{}))
        }
        [void]$ops.Add((New-RunOp $base 'z_up' 'z_reject' @{}))
        [void]$ops.Add((New-RunOp $base 'wait_z' 'z_reject' @{}))
        [void]$ops.Add((New-RunOp $base 'record' 'record' @{}))
        [void]$ops.Add((New-RunOp $base 'boundary' 'record' @{ each = $true; last = ($ix -eq [int]$r.last_idx) }))
    }
    return ,$ops
}

# The identity an op of the PRELUDE carries (the placement a held part was picked for, when the run knows it, else none). The row is the
# placement's own when there is one; the status and the journal read board_k from it.
function New-RunPreludeBase($r, [int]$n) {
    $ix = -1; $ref = ""; $fd = 0
    if ($null -ne $r.held -and $r.held.ContainsKey($n)) {
        $h = $r.held[$n]
        if ($null -ne $h.idx) { $ix = [int]$h.idx }
        $ref = [string]$h.ref
        $fd = [int]$h.feeder
    }
    $row = @{ board_k = 0 }
    if ($ix -ge 0 -and $null -ne $r.rows -and $r.rows.ContainsKey($ix)) { $row = $r.rows[$ix] }
    return @{ idx = $ix; n = $n; ref = $ref; feeder = $fd; row = $row }
}

# The ops a stop recovery runs BEFORE the first batch (step 21), in this order:
#   r_back                                      - for each nozzle the stopped run left turned (the checkpoint's r_open): R is open loop and the run's
#                                                 steps are relative, so the angle is undone first, with the nozzle up
#   then, for each nozzle that still holds a part (its vacuum believed open) in nozzle order:
#   move, wait_gantry                           - to the reject station for that nozzle (R - top_link - off_n)
#   z_down, wait_z                              - to the drop depth as taught
#   vacuum_off (carry), [blow pair], z_up, wait_z - the part is let go, the placement it was picked for goes back to PENDING, and the part is counted
#                                                 rejected; the blow pair only when cycle.json blow.enabled
# A part is never placed by a recovery: it was picked under a stop, and nothing says it is still where it was held (the part check is step 22's),
# so it is thrown away and another is picked. The ops send nothing here: they are data, run by Invoke-RunOp. Returns the list as one object.
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no controller-
# or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a held part and an R angle are
# beliefs; the effect of 106r on a Z lift is unproven.
function New-RunPreludeOps($r) {
    $ops = New-Object System.Collections.ArrayList
    if ($null -ne $r.r_open) {
        foreach ($k in @($r.r_open.Keys | Sort-Object { [int]$_ })) {
            if ([int]$r.r_open[$k] -eq 0) { continue }
            $base = New-RunPreludeBase $r ([int]$k)
            [void]$ops.Add((New-RunOp $base 'r_back' 'r_back' @{}))
        }
    }
    if ($null -ne $r.held) {
        foreach ($k in @($r.held.Keys | Sort-Object { [int]$_ })) {
            $n = [int]$k
            $rg = $null
            if ($null -ne $r.reject_g -and $r.reject_g.ContainsKey($n)) { $rg = $r.reject_g[$n] }
            if ($null -eq $rg -or $null -eq $r.drop_mm) { continue }
            $base = New-RunPreludeBase $r $n
            [void]$ops.Add((New-RunOp $base 'move' 'move_reject' @{ x = [double]$rg.x; y = [double]$rg.y; first = $false }))
            [void]$ops.Add((New-RunOp $base 'wait_gantry' 'move_reject' @{ r_wait = $false }))
            [void]$ops.Add((New-RunOp $base 'z_down' 'z_reject' @{ mm = [double]$r.drop_mm }))
            [void]$ops.Add((New-RunOp $base 'wait_z' 'z_reject' @{}))
            [void]$ops.Add((New-RunOp $base 'vacuum_off' 'vacuum_off' @{ carry = $true }))
            if ([bool]$r.blow_enabled) {
                [void]$ops.Add((New-RunOp $base 'blow_on' 'blow' @{ ms = [int]$r.blow_ms }))
                [void]$ops.Add((New-RunOp $base 'wait_blow' 'blow' @{}))
                [void]$ops.Add((New-RunOp $base 'blow_off' 'blow' @{}))
            }
            [void]$ops.Add((New-RunOp $base 'z_up' 'z_reject' @{}))
            [void]$ops.Add((New-RunOp $base 'wait_z' 'z_reject' @{}))
        }
    }
    return ,$ops
}

# Called when the ops of the current batch are used up: the next batch, after the preflight, or the end of the run. Returns
# 'ops' (new ops are in place), 'completed' or 'fault' (the preflight refused: the machine was stopped).
function Move-RunToNextBatch($r) {
    # A batch whose placements the ledger says are all placed has nothing to do (a stop recovery resumes a run part way through its batches).
    while ($true) {
        $r.batch_i = [int]$r.batch_i + 1
        if ([int]$r.batch_i -ge [int]$r.batch_count) {
            Complete-Run $r
            return 'completed'
        }
        if (@(Get-RunPendingIdx $r @($r.batch_idx[[int]$r.batch_i])).Count -gt 0) { break }
    }
    $pf = Get-RunPreflightProblem $r.nozzles ([bool]$r.pick_mode)
    if ($null -ne $pf) {
        Stop-RunFault $r ([string]$pf.code) ([string]$pf.text)
        return 'fault'
    }
    $r.ops = New-RunBatchOps $r @($r.batch_idx[[int]$r.batch_i])
    $r.op_i = 0
    return 'ops'
}

# --- faults and refusals -----------------------------------------------------------------------------------------------------

# A fault of the executor's own: Invoke-Stop with the cause cycle_fault, the code in the reason ("Cycle fault <code>: <text>"). The
# fault is put on the run first, so that Stop-ActiveRun (the stop core's stage 0) takes it as the run's why. Emits nothing to the
# pipeline (it calls the stop core). A run that is not active is left as it is.
function Stop-RunFault($r, [string]$code, [string]$text) {
    if ($null -eq $r -or -not (Test-RunStateActive ([string]$r.state))) { return }
    $r.fault = @{ code = $code; msg = $text }
    try { Invoke-Stop ("Cycle fault " + $code + ": " + $text) 'cycle_fault' | Out-Null } catch { }
    # The stop core's stage 0 ends the run. If it did not get that far (the core threw first), the run is ended here.
    if (Test-RunStateActive ([string]$r.state)) { try { [void](Stop-ActiveRun 'cycle_fault') } catch { } }
}

# What to do about a refusal by a primitive (Start-GantryMoveTo, Move-NozzleZ, Move-NozzleR). $refusal is the record (text, code)
# or the text. A refusal by the STOP gates while a STOP is being carried out is that STOP and not a fault: the op is held (retried
# on the next step) for at most 2 s, and a run that is still active after that faults as op_refused. Any other refusal is a fault
# with the code its text names: zmc_move_refused (a MOVE or a profile write the ZMC refused), zmc_not_answering (a ZMC that does not
# answer, or whose idle flags could not be read), head_rebooted, frame_not_sent (a datagram that did not leave this PC), head_unreachable
# (the head board does not answer the ping), else op_refused. Returns 'wait', 'fault' or 'stopped'.
function Resolve-RunRefusal($r, $refusal) {
    if (-not (Test-RunStateActive ([string]$r.state))) { return 'stopped' }
    $text = ""
    $code = ""
    if ($refusal -is [string]) { $text = [string]$refusal }
    elseif ($null -ne $refusal) { $text = [string]$refusal.text; $code = [string]$refusal.code }
    $now = [double](Get-MonoMs)
    $stopClass = (($code -ceq 'stop_pending') -or ($code -ceq 'stop_halted') -or ($null -ne (Get-StopRefusal)))
    if ($stopClass) {
        if ($null -eq $r.hold_since_ms) { $r.hold_since_ms = $now; return 'wait' }
        $lim = Get-RunExecLimits
        if (($now - [double]$r.hold_since_ms) -le [double]$lim.hold_ms) { return 'wait' }
        Stop-RunFault $r 'op_refused' $text
        return 'fault'
    }
    $fc = 'op_refused'
    # A ZMC that stopped answering shows up as the gantry gates' own words ("Gantry moving", "Axes still moving": the idle flags could not
    # be read), so those words name the ZMC when the link is down or the ZMC's last call got no return code or a non-zero one.
    $zmcSilent = ((-not [bool]$controllerConnected) -or ($null -ne $script:zmcLast -and ($null -eq $script:zmcLast.rc -or [int]$script:zmcLast.rc -ne 0)))
    if ($text -like 'ZMC refused*' -or $text -like 'The * profile was not written*' -or $text -like 'The Y MOVE was not sent*') { $fc = 'zmc_move_refused' }
    elseif ($text -like 'ZMC not answering*' -or $text -like 'ZMC not connected*') { $fc = 'zmc_not_answering' }
    elseif ($zmcSilent -and ($text -like 'Gantry moving*' -or $text -like 'Axes still moving*')) { $fc = 'zmc_not_answering' }
    elseif ([bool]$machineState.head_needs_reset) { $fc = 'head_rebooted' }
    elseif ($text -like 'Head board command not delivered: the * datagram * could not be sent*') { $fc = 'frame_not_sent' }
    elseif ($text -like 'Head board command not delivered*') { $fc = 'head_unreachable' }
    Stop-RunFault $r $fc $text
    return 'fault'
}

# --- the feeder stroke -----------------------------------------------------------------------------------------------------------

# The ONE place a run strokes a feeder, and the one caller of the server's Add-FeederStroke (a test pins that). It is the overlap rule at
# run time (production-cycle plan step 3): a feeder is not pulsed while a nozzle may be inside it, so a stroke is refused - the run is
# FAULTED, feeder_nozzle_down, with nothing sent - while ANY nozzle is believed down (Get-NozzleDownBoardRefusal, the gate the manual
# /api/feeder/advance route passes too), the plan's or not. In order: the range of what is sent (feeder 1..80, interval 10..500 ms, as the
# route); a STOP being carried out (that STOP, not a fault: the op is held, Resolve-RunRefusal); the overlap rule; this PC's network port on
# the gantry board's subnet (gantry_unreachable: a datagram to a subnet with no live port is lost without an error); then Add-FeederStroke
# itself, whose first frame (01<n>k) leaves at once and whose other two are the feeder worker's, so the stroke falls while the gantry
# travels. A frame that could not be sent is frame_not_sent. The gantry board having announced itself again (gantry_board_restarted) is
# the watch's, asked before every op. On success the run notes when it asked (strokes, for waitfeed's bound), and the answer is 'done'.
# Returns 'done', 'wait', 'fault' or 'stopped'. Emits nothing else.
# ⚠ A stroke is COMMANDED, never seen to advance the tape: the gantry board acknowledges nothing, and the one fact is the moment the last
# frame left this PC (Test-FeederAtRest). Residuals, unchanged: the E-stop is single-channel and needs a person; no external device
# monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor
# boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
function Add-CycleFeederStroke($r, [int]$fd, [int]$intervalMs) {
    if (-not (Test-RunStateActive ([string]$r.state))) { return 'stopped' }
    if ($fd -lt 1 -or $fd -gt 80 -or $intervalMs -lt 10 -or $intervalMs -gt 500) {
        Stop-RunFault $r 'op_refused' ("a feeder stroke for feeder " + $fd + " with an interval of " + $intervalMs + " ms is outside what the server sends (feeder 1 to 80, interval 10 to 500 ms). Nothing was sent")
        return 'fault'
    }
    $sr = Get-StopRefusal
    if ($null -ne $sr) { return (Resolve-RunRefusal $r $sr) }
    $nd = Get-NozzleDownBoardRefusal
    if ($null -ne $nd) {
        Stop-RunFault $r 'feeder_nozzle_down' ("A stroke of feeder " + $fd + " was asked for while a nozzle may be inside a feeder: " + [string]$nd.text)
        return 'fault'
    }
    $pp = Get-BoardPortProblem $GantryIp
    if ($pp) {
        Stop-RunFault $r 'gantry_unreachable' ("Gantry board command not delivered: " + [string]$pp + ". Nothing was sent.")
        return 'fault'
    }
    $now = [double](Get-MonoMs)
    $queued = [bool](Add-FeederStroke $fd $intervalMs)
    if (-not (Test-RunStateActive ([string]$r.state))) { return 'stopped' }
    if (-not $queued) {
        $sr2 = Get-StopRefusal
        if ($null -ne $sr2) { return (Resolve-RunRefusal $r $sr2) }
        Stop-RunFault $r 'frame_not_sent' ("this PC could not send 01" + $fd + "k (" + [string]$script:gantryUdpError + "), so the stroke was not queued")
        return 'fault'
    }
    $r.strokes[$fd] = @{ at_ms = $now; gap_ms = $intervalMs }
    $r.stroke_count = [int]$r.stroke_count + 1
    return 'done'
}

# --- the ledger's writes (step 21) ---------------------------------------------------------------------------------------------------
# Memory only, except where a function says it saves the checkpoint (Save-RunState) or writes a journal event (Write-Journal, which is a
# no-op without the journal). None of them sends a frame: the frames are the ops' own. None calls the stop core, so none can emit to the
# pipeline through it.

# Sets (or, with $null or "", clears) the ledger state of placement $ix.
function Set-RunLedger($r, [int]$ix, $state) {
    if ($null -eq $r.pl) { $r.pl = @{} }
    if ($null -eq $state -or [string]$state -eq "") { [void]$r.pl.Remove($ix) } else { $r.pl[$ix] = [string]$state }
}

# How many times a part was picked for placement $ix.
function Get-RunAttempts($r, [int]$ix) {
    if ($null -ne $r.attempts -and $r.attempts.ContainsKey($ix)) { return [int]$r.attempts[$ix] }
    return 0
}

# Adds one to a count of the run ('rejected', 'lost', 'removed', 'uncertain').
function Add-RunCount($r, [string]$key) {
    if ($null -eq $r.counts) { $r.counts = @{ rejected = 0; lost = 0; removed = 0; uncertain = 0 } }
    $r.counts[$key] = [int]$r.counts[$key] + 1
}

# Remembers a part the run is done with without having placed it: where it went (how: carry, reset, closed, hand) and what became of it
# (outcome: rejected, lost, removed, placed_unverified). The status and the checkpoint show the newest 24.
function Add-RunReleased($r, [int]$n, $entry, [string]$how, [string]$outcome) {
    if ($null -eq $r.released) { $r.released = New-Object System.Collections.ArrayList }
    $ix = -1
    if ($null -ne $entry.idx) { $ix = [int]$entry.idx }
    [void]$r.released.Add(@{ nozzle = $n; ref = [string]$entry.ref; feeder = [int]$entry.feeder; idx = $ix; how = $how; outcome = $outcome })
}

# Moves nozzle $n's held entry to where it is about to be ('to_place' or 'place') and writes the checkpoint BEFORE the command that makes it true is
# sent (write-ahead): a server that dies after the command must not forget that the part may now be over the pad. Returns $true when the
# checkpoint was written, or when nothing is held on the nozzle. When the write fails the entry is put back as it was and $false is returned: the
# caller does NOT send the command and faults the run (checkpoint_not_written). Entering 'to_place' starts a LEG record (the timing of the move
# to the place point), which the op that sends the move fills in; it lives in memory only, so a restart has none and Test-RunLegReached then
# answers in the direction that never puts a second part on a pad. Saves the checkpoint; sends nothing.
# ⚠ Residuals, restated: the single-channel E-stop needs a person; no EDM; no guard interlock; no controller- or drive-enforced travel limit;
# racking undetected; the vendor boards acknowledge nothing, so 'to_place' and 'place' are beliefs about where the carriage was told to go; the
# effect of 106r on a Z lift is unproven.
function Set-RunHeldAtAhead($r, [int]$n, [string]$at) {
    if ($null -eq $r.held -or -not $r.held.ContainsKey($n)) { return $true }
    $h = $r.held[$n]
    $wasAt = [string]$h.at
    $wasLeg = $null
    if ($h.ContainsKey('leg')) { $wasLeg = $h['leg'] }
    $h.at = $at
    if ($at -ceq 'to_place') { $h['leg'] = @{ issued = $false; t0 = $null; pred_ms = 0.0 } }
    if (Save-RunState $r) { return $true }
    $h.at = $wasAt
    if ($null -eq $wasLeg) { [void]$h.Remove('leg') } else { $h['leg'] = $wasLeg }
    return $false
}

# Whether a part that was on its way to the place point ('to_place') may be over the pad when something lets it go, judged for a run a STOP
# ended in THIS session: the move was sent (leg.issued) and the time the stop took hold is not before the time the move was predicted to take
# (the model Test-GantryArrived uses: an axis is not trusted to be on target before it). A stop before that leaves the carriage between the
# feeder and the pad, and the part falls there: lost, and the placement is picked again. Answers $true (the part may be over the pad, so it is
# never picked again for it) whenever the run has no timing to judge by: a run loaded from a checkpoint after a restart (the ZMC finishes a move
# whether or not this server is alive, so the carriage may well have arrived), and a move whose time cannot be known. A leg whose move was
# never sent in this session answers $false. Memory only.
# ⚠ Residuals, restated: the single-channel E-stop needs a person; no EDM; no guard interlock; no controller- or drive-enforced travel limit;
# racking undetected; the vendor boards acknowledge nothing, so the carriage's arrival here is the server's prediction and not a reading; the
# effect of 106r on a Z lift is unproven.
function Test-RunLegReached($r, $h) {
    $leg = $null
    if ($null -ne $h -and $h -is [hashtable] -and $h.ContainsKey('leg')) { $leg = $h['leg'] }
    if ($null -eq $leg) { return $true }
    if (-not [bool]$leg.issued) { return $false }
    $end = [double](Get-MonoMs)
    if ($null -ne $r -and $null -ne $r.ended_ms) { $end = [double]$r.ended_ms }
    # A margin on the early side (Get-RunExecLimits: leg_margin_ms): the predicted time is the server's model, the stop's own time is taken before
    # the stop core cancels the move, and the carriage does not stop on the spot. A part let go within the margin of the arrival is counted as
    # possibly over the pad (a gap the operator can see) and not as lost (which would put a second part on the pad it may be lying on).
    $lim = Get-RunExecLimits
    return ((($end - [double]$leg.t0) + [double]$lim.leg_margin_ms) -ge [double]$leg.pred_ms)
}

# Records on nozzle $n's held entry that the move to the place point IS BEING SENT (called just before the move, with predicted time 0 - 'may have
# arrived', the direction that never puts a second part on a pad, which is what stands if the send throws) and again once it was sent, with the
# time the ZMC's move is predicted to take. $t0 is the server's clock at the move. Memory only.
# ⚠ Residuals, restated: the single-channel E-stop needs a person; no EDM; no guard interlock; no controller- or drive-enforced travel limit;
# racking undetected; the vendor boards acknowledge nothing, so the timing is a prediction; the effect of 106r on a Z lift is unproven.
function Set-RunLegIssued($r, [int]$n, [double]$t0, [double]$predMs) {
    if ($null -eq $r.held -or -not $r.held.ContainsKey($n)) { return }
    $h = $r.held[$n]
    if (-not $h.ContainsKey('leg')) { return }
    $leg = $h['leg']
    $leg.issued = $true
    $leg.t0 = $t0
    $leg.pred_ms = $predMs
}

# A production placement whose vacuum-off frame LEFT (the nozzle is already off the held list): the placement is placed - counted, never repeated -,
# the checkpoint is written, and cycle.place says what was commanded. Unchecked: nothing here looked at the part. Saves the checkpoint and
# writes one journal event; sends nothing.
# ⚠ Residuals, restated: the single-channel E-stop needs a person; no EDM; no guard interlock; no controller- or drive-enforced travel limit;
# racking undetected; the vendor boards acknowledge nothing, so 'placed' means the vacuum was told to close at the place depth, not that a part
# is on the board; the effect of 106r on a Z lift is unproven.
function Complete-RunPlace($r, $op, [double]$now) {
    $ix = [int]$op.idx
    $n = [int]$op.n
    Set-RunLedger $r $ix 'placed'
    $r.done = @(Get-RunLedgerIdx $r 'placed').Count
    $r.done_idx = $ix
    $ms = 0
    if ($null -ne $r.place_start_ms) { $ms = [int][Math]::Round($now - [double]$r.place_start_ms) }
    $steps = 0
    if ($null -ne $r.r_open -and $r.r_open.ContainsKey($n)) { $steps = [int]$r.r_open[$n] }
    [void](Save-RunState $r)
    $row = $op.row
    $pd = @{
        run_uid = [string]$r.uid; idx = $ix; ref = [string]$op.ref; board_k = [int]$row.board_k; nozzle = $n; feeder = [int]$op.feeder
        attempt = (Get-RunAttempts $r $ix); mode = [string]$r.mode; done = [int]$r.done; total = [int]$r.total; ms = $ms; picked = $true
        pick_g = @{ x_mm = [double]$row.pick_x; y_mm = [double]$row.pick_y }
        place_g = @{ x_mm = [double]$row.place_x; y_mm = [double]$row.place_y }
        z_mm = [double]$row.place_depth_mm; r_steps = $steps
        part_check = [string]$r.part_check; outcome = 'placed_unchecked'
    }
    Write-Journal "cycle.place" ("Placement " + [string]$op.ref + " (nozzle " + $n + ", feeder " + [int]$op.feeder + ", attempt " + [int]$pd.attempt + ") of run " + [string]$r.uid + " was placed in production mode, unchecked: its vacuum was told to close at the place depth, " + [int]$r.done + " of " + [int]$r.total + ". Nothing senses a part.") $pd ("nozzle:" + $n)
    Update-RunBlock
}

# A held part carried to the reject station and let go there by a stop recovery's prelude: its nozzle is off the held list, the placement it was
# picked for goes back to pending when it was only held (a placement the ledger already counts is left as it is), and the part is counted
# rejected. Saves the checkpoint and writes one journal event; sends nothing.
function Complete-RunCarry($r, $op) {
    $ix = [int]$op.idx
    $n = [int]$op.n
    if ($ix -ge 0 -and $null -ne $r.pl -and $r.pl.ContainsKey($ix) -and [string]$r.pl[$ix] -ceq 'held') { Set-RunLedger $r $ix $null }
    Add-RunCount $r 'rejected'
    Add-RunReleased $r $n @{ ref = [string]$op.ref; feeder = [int]$op.feeder; idx = $ix } 'carry' 'rejected'
    [void](Save-RunState $r)
    Write-Journal "cycle.reject" ("A part held on nozzle " + $n + " (placement " + [string]$op.ref + ", feeder " + [int]$op.feeder + ") of run " + [string]$r.uid + " was carried to the reject station and let go there; the placement goes back to pending.") @{
        run_uid = [string]$r.uid; idx = $ix; ref = [string]$op.ref; nozzle = $n; feeder = [int]$op.feeder; outcome = 'rejected'; how = 'carry'
    } ("nozzle:" + $n)
    Update-RunBlock
}

# Takes one nozzle's part off the run's held list because something other than the run let it go, and says what became of it:
#   how 'hand'   - the operator took it off the nozzle and said so (Set-RunNozzlesEmpty): outcome 'removed', the placement goes back to pending;
#   how 'reset'  - a head reset (00<n>q) let it go, or 'closed': its vacuum was closed by hand. The part fell WHERE THE HEAD STOOD. If the carriage
#                  was seen to arrive at the place point or the nozzle was told to go down there ('place'), or it was sent there and had had time
#                  to get there when the run stopped (or nothing can say: a restart) ('to_place', Test-RunLegReached), or the vacuum-off was
#                  already being sent ('releasing'), the part may be on the board, so the placement is counted 'placed' and flagged unverified
#                  (outcome 'placed_unverified', never repeated: the other error would be a second part on the same pad); anywhere else it is
#                  outcome 'lost' and the placement goes back to pending.
# Saves the checkpoint and writes one journal event; sends nothing. Returns the outcome, or $null when the nozzle was not on the held list.
# ⚠ Residuals, restated: the single-channel E-stop needs a person; no EDM; no guard interlock; no controller- or drive-enforced travel limit;
# racking undetected; the vendor boards acknowledge nothing, so every outcome here is a belief about where a part went; the effect of 106r on a
# Z lift is unproven.
function Resolve-RunHeldReleased($r, [int]$n, [string]$how) {
    if ($null -eq $r -or $null -eq $r.held -or -not $r.held.ContainsKey($n)) { return $null }
    $h = $r.held[$n]
    $ix = -1
    if ($null -ne $h.idx) { $ix = [int]$h.idx }
    $at = 'carry'
    if ($null -ne $h.at -and [string]$h.at -ne "") { $at = [string]$h.at }
    $plState = ""
    if ($ix -ge 0 -and $null -ne $r.pl -and $r.pl.ContainsKey($ix)) { $plState = [string]$r.pl[$ix] }
    # A 'releasing' placement is the one case nobody can settle, the operator included: the vacuum-off frame may or may not have left, so the
    # part may be on the board or still on the nozzle. It is counted placed and unverified whoever says the nozzle is empty (never a second part
    # on the same pad; the operator looks at the pad).
    $atPad = ($at -ceq 'place')
    if ($at -ceq 'to_place') { $atPad = [bool](Test-RunLegReached $r $h) }
    $outcome = 'lost'
    if ($ix -ge 0 -and $plState -ceq 'releasing') { $outcome = 'placed_unverified' }
    elseif ($how -ceq 'hand') { $outcome = 'removed' }
    elseif ($ix -ge 0 -and $atPad) { $outcome = 'placed_unverified' }
    [void]$r.held.Remove($n)
    if ($outcome -ceq 'placed_unverified') {
        Set-RunLedger $r $ix 'placed'
        $r.done = @(Get-RunLedgerIdx $r 'placed').Count
        $r.done_idx = $ix
        Add-RunCount $r 'uncertain'
    } else {
        if ($plState -ceq 'held' -or $plState -ceq 'releasing') { Set-RunLedger $r $ix $null }
        if ($outcome -ceq 'removed') { Add-RunCount $r 'removed' } else { Add-RunCount $r 'lost' }
    }
    Add-RunReleased $r $n $h $how $outcome
    [void](Save-RunState $r)
    if ($outcome -ceq 'placed_unverified') {
        Write-Journal "cycle.place" ("Placement " + [string]$h.ref + " (nozzle " + $n + ", feeder " + [int]$h.feeder + ") of run " + [string]$r.uid + " is counted placed, UNVERIFIED: its part was let go by a head reset while the nozzle was at the place point, so it may be on the board. It will not be repeated.") @{
            run_uid = [string]$r.uid; idx = $ix; ref = [string]$h.ref; board_k = $null; nozzle = $n; feeder = [int]$h.feeder; attempt = (Get-RunAttempts $r $ix); mode = [string]$r.mode
            done = [int]$r.done; total = [int]$r.total; picked = $true; part_check = [string]$r.part_check; outcome = 'placed_unverified'; how = $how
        } ("nozzle:" + $n)
    } else {
        Write-Journal "cycle.reject" ("A part held on nozzle " + $n + " (placement " + [string]$h.ref + ", feeder " + [int]$h.feeder + ") of run " + [string]$r.uid + " is counted " + $outcome + ": " + $(if ($outcome -ceq 'removed') { "the operator took it off the nozzle" } else { "it was let go where the head stood" }) + "; the placement goes back to pending.") @{
            run_uid = [string]$r.uid; idx = $ix; ref = [string]$h.ref; nozzle = $n; feeder = [int]$h.feeder; outcome = $outcome; how = $how
        } ("nozzle:" + $n)
    }
    Update-RunBlock
    return $outcome
}

# A head reset sent 00<n>q to nozzle $n (Invoke-HeadInit calls this for each frame that left): a run that a stop or a restart ENDED, and that
# had a part on that nozzle, is told so at once, so that its held list is true (a part let go is no longer held). A run that is running,
# pausing or PAUSED is left alone: its op list expects the part, and the watch (vacuum_changed) refuses its resume. Returns whether a held part
# was resolved. Never throws.
function Resolve-RunAfterHeadReset([int]$n) {
    try {
        $r = $script:run
        if ($null -eq $r -or $null -eq $r.held -or -not $r.held.ContainsKey($n)) { return $false }
        if (Test-RunStateActive ([string]$r.state)) { return $false }
        return ($null -ne (Resolve-RunHeldReleased $r $n 'reset'))
    } catch { return $false }
}

# A placement whose vacuum-off was being sent ('releasing') when the run ended: whether the frame left is not known after a restart, and a frame
# that left in this session is already 'placed'. It is counted placed, unverified, and never repeated. Its nozzle, if it is still on the held list,
# is carried to the reject station like any held part. In THIS session the valve belief settles it the other way when it can: the belief moves
# only when a frame left this PC, so a nozzle that is still held with its vacuum believed OPEN was not let go (the frame was refused, or an
# exception came before it), and the placement goes back to 'held' - counted placed would drop a part that is still on the nozzle. A run loaded
# from a checkpoint (no started_ms) cannot say, and is counted placed. The resolution is written to the checkpoint, so that a server that dies
# after it does not make it again (and write its journal event a second time). A nozzle that is still on the held list with its vacuum NOT
# believed open (a head reset or a vacuum closed by hand after the stop) is handed to Resolve-RunHeldReleased, which settles it once. One
# cycle.place journal event for each placement it counts (sends nothing); returns how many it counted.
# ⚠ Residuals, restated: the single-channel E-stop needs a person; no EDM; no guard interlock; no controller- or drive-enforced travel limit;
# racking undetected; the vendor boards acknowledge nothing, so whether a vacuum-off frame took effect is a belief; the effect of 106r on a Z lift
# is unproven.
function Resolve-RunReleasing($r) {
    $c = 0
    $changed = $false
    foreach ($ix in @(Get-RunLedgerIdx $r 'releasing')) {
        $nz = 0; $ref = ""; $fd = 0
        if ($null -ne $r.held) { foreach ($k in @($r.held.Keys)) { if ($null -ne $r.held[$k].idx -and [int]$r.held[$k].idx -eq $ix) { $nz = [int]$k; $ref = [string]$r.held[$k].ref; $fd = [int]$r.held[$k].feeder } } }
        if ($null -ne $r.rows -and $r.rows.ContainsKey($ix)) { $ref = [string]$r.rows[$ix].ref; $fd = [int]$r.rows[$ix].feeder }
        # A nozzle still on the held list whose vacuum is NOT believed open (a head reset or a vacuum closed by hand ran after the stop) is settled
        # by Resolve-RunHeldReleased, once and with its own journal event and checkpoint write: counting it here as well would count the same
        # placement twice (uncertain 2, two cycle.place events) when the recovery's held-list pass settles the nozzle a moment later.
        if ($nz -gt 0 -and -not (Test-RunVacuumBelievedOpen $nz)) {
            if ($null -ne (Resolve-RunHeldReleased $r $nz 'closed')) { $c++ }
            continue
        }
        if ($null -ne $r.started_ms -and $nz -gt 0) {
            # In this session, with the valve still believed open: the vacuum-off frame did not leave (it was refused, or an exception came
            # before it), so the part is still on the nozzle and the placement goes back to 'held' (the carry takes the part away).
            Set-RunLedger $r $ix 'held'
            $changed = $true
            continue
        }
        $changed = $true
        Set-RunLedger $r $ix 'placed'
        Add-RunCount $r 'uncertain'
        Add-RunReleased $r $nz @{ ref = $ref; feeder = $fd; idx = $ix } 'unknown' 'placed_unverified'
        $r.done = @(Get-RunLedgerIdx $r 'placed').Count
        $r.done_idx = $ix
        # cycle.place is written once per placement counted placed, whichever way it became so (the count of these events equals done).
        Write-Journal "cycle.place" ("Placement " + $ref + " of run " + [string]$r.uid + " is counted placed, UNVERIFIED: its vacuum-off frame was being sent when the run ended and nothing says whether it left, so its part may be on the board. It will not be repeated.") @{
            run_uid = [string]$r.uid; idx = $ix; ref = $ref; board_k = $(if ($null -ne $r.rows -and $r.rows.ContainsKey($ix)) { [int]$r.rows[$ix].board_k } else { $null }); nozzle = $nz; feeder = $fd; attempt = (Get-RunAttempts $r $ix); mode = [string]$r.mode
            done = [int]$r.done; total = [int]$r.total; picked = $true; part_check = [string]$r.part_check; outcome = 'placed_unverified'; how = 'unknown'
        } $(if ($nz -gt 0) { "nozzle:" + $nz } else { "" })
        $c++
    }
    if ($changed) { [void](Save-RunState $r) }
    return $c
}

# --- one op ----------------------------------------------------------------------------------------------------------------------

# Runs one op. Returns
#   'done'    - the op is complete (a move was issued, a wait is over, a count was made): the caller goes on to the next;
#   'wait'    - the op is waiting on a deadline or on the tick's read-back: the caller returns, and the op is asked again on the next tick;
#   'paused'  - a boundary honoured a pause: the run is paused and the caller goes on from the next op on resume;
#   'fault'   - the op faulted: the machine was stopped (Invoke-Stop);
#   'stopped' - the run was ended by a stop while the op ran.
# It sends nothing itself: every frame and every ZMC command is the server's primitive's (Start-GantryMoveTo, Move-NozzleZ,
# Move-NozzleR, and in a pick mode Add-CycleFeederStroke, Set-NozzleVacuum, Start-BlowPair and End-BlowPair), which do their own gates. A Z
# or R command whose datagram did not leave this PC is a fault (frame_not_sent): Move-NozzleZ answers "" even then.
# The pick ops (Get-RunPickOpKinds) are run only by a pick-mode run: an air run that meets one is faulted (step_exception) first, with
# nothing sent, so air mode sends no vacuum frame and no feeder frame whatever its op list holds.
#   vacuum_on  - the nozzle's vacuum, BEFORE the Z move and with no settle. The nozzle is entered in the run's held list ('picking') before
#                the frame leaves, so that a stop landing anywhere after it names the nozzle; a refusal takes it out again.
#   hold       - the placement is 'held': the pick finished and the nozzle was raised. A belief; nothing here reads a vacuum.
#   vacuum_off - the part is let go; the nozzle leaves the held list when its valve is believed closed (the frame left). Held (nothing sent)
#                while a STOP is pending, so that a stop leaves the vacuum as it was told to be.
# ⚠ Residuals, as in the header of this section: the E-stop is single-channel and needs a person; no external device monitoring (EDM);
# no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge
# nothing, so a Z height and an R angle are beliefs; the effect of 106r on a Z lift is unproven.
function Invoke-RunOp($r, $op) {
    $now = [double](Get-MonoMs)
    $k = [string]$op.k
    $n = [int]$op.n
    $r.current = @{ ref = [string]$op.ref; nozzle = $n; feeder = [int]$op.feeder; op = [string]$op.label; board_k = [int]$op.row.board_k }
    if (-not [bool]$r.pick_mode -and (@(Get-RunPickOpKinds) -ccontains $k)) {
        Stop-RunFault $r 'step_exception' ("op " + $k + " is a pick op and this is a " + [string]$r.mode + " run: nothing was sent")
        return 'fault'
    }

    if ($k -ceq 'move') {
        if ([bool]$op.first) { $r.place_start_ms = $now }
        # The move to the PLACE point of a production placement (step 21 review): the held part's entry says it is on its way ('to_place') in the
        # checkpoint BEFORE the move is sent, so a server that dies with the carriage under way does not remember a part still at the feeder.
        # A STOP that is pending holds the op first (nothing is written for a move that will not be sent); a checkpoint that cannot be written
        # faults the run with nothing sent.
        # ⚠ Residuals, restated: the single-channel E-stop needs a person; no EDM; no guard interlock; no controller- or drive-enforced travel
        # limit; racking undetected; the vendor boards acknowledge nothing, so 'to_place' is a belief about where the carriage was told to go; the
        # effect of 106r on a Z lift is unproven.
        $isLeg = ([bool]$op.place)
        if ($isLeg) {
            $srLeg = Get-StopRefusal
            if ($null -ne $srLeg) { return (Resolve-RunRefusal $r $srLeg) }
            if (-not (Set-RunHeldAtAhead $r $n 'to_place')) {
                Stop-RunFault $r 'checkpoint_not_written' ("run-state.json could not be written before the carriage was sent to the place point with a part held on nozzle " + $n + ": nothing was sent")
                return 'fault'
            }
        }
        $script:gantryLastOutcome = $null
        # The leg is marked as issued BEFORE the send, with no time to judge by (read as 'may have arrived'): a send that throws, or a STOP that
        # takes hold while it is under way, leaves the part classified in the direction that never puts a second part on the pad.
        if ($isLeg) { Set-RunLegIssued $r $n $now 0.0 }
        $srAll = @(Start-GantryMoveTo ([double]$op.x) ([double]$op.y))
        $sr = $null
        if ($srAll.Count -gt 0) { $sr = $srAll[$srAll.Count - 1] }
        if ($isLeg) {
            if ($null -eq $sr) {
                # Sent: the leg is timed from the move's own start with the ZMC move's predicted time (the target the arrival read-back awaits;
                # none left, because a STOP cleared it, keeps the 'may have arrived' above).
                $tg = $script:gantryTarget
                if ($null -ne $tg -and $null -ne $tg.predictedMs) { Set-RunLegIssued $r $n ([double]$tg.t0) ([double]$tg.predictedMs) }
            } elseif ($null -ne $r.held -and $r.held.ContainsKey($n) -and [string]$r.held[$n].at -ceq 'to_place') {
                # Refused: nothing was sent, so the part is where it was (carried), whatever the refusal leads to.
                $r.held[$n].at = 'carry'
                [void]$r.held[$n].Remove('leg')
                [void](Save-RunState $r)
            }
        }
        if (-not (Test-RunStateActive ([string]$r.state))) { return 'stopped' }
        if ($null -ne $sr) { return (Resolve-RunRefusal $r $sr) }
        $r.tmark_move = $now
        return 'done'
    }

    if ($k -ceq 'wait_gantry') {
        $t = $script:gantryTarget
        if ($null -ne $t) {
            # The tick's read-back judges the move and stops the machine at its own deadline; this bound is for a read-back that cannot.
            if ($now -gt ([double]$t.deadlineMs + 2000.0)) {
                Stop-RunFault $r 'gantry_unconfirmed' "the gantry's arrival was not confirmed in time"
                return 'fault'
            }
            return 'wait'
        }
        $o = [string]$script:gantryLastOutcome
        if ($o -ceq 'arrived') {
            # The carriage was seen to arrive at the place point: the held part's entry says so ('place'), here and not only when the nozzle goes
            # down, because a stop in the R wait below (or between this op and the Z) would otherwise let the part fall on the pad and be
            # picked again. Best effort: this is a statement of what was seen, not a write-ahead of a command, and 'to_place' (already in the
            # checkpoint) is read in the same direction after a restart; the Z op that follows writes 'place' ahead of its frame and faults
            # if it cannot. ⚠ Residuals, restated: the single-channel E-stop needs a person; no EDM; no guard interlock; no controller- or drive-
            # enforced travel limit; racking undetected; the vendor boards acknowledge nothing, so 'arrived' is the tick's read-back of the ZMC's own
            # counters and not a sensor on the pad; the effect of 106r on a Z lift is unproven.
            if ([bool]$op.place -and $null -ne $r.held -and $r.held.ContainsKey($n) -and [string]$r.held[$n].at -cne 'place') { [void](Set-RunHeldAtAhead $r $n 'place') }
            if ([bool]$op.r_wait -and $r.r_busy.ContainsKey($n) -and $now -lt [double]$r.r_busy[$n]) { return 'wait' }
            $r.timers.move_ms = [double]$r.timers.move_ms + ($now - [double]$r.tmark_move)
            return 'done'
        }
        if ($null -ne $script:gantryOffTarget) {
            Stop-RunFault $r 'gantry_off_target' ([string]$script:gantryOffTarget)
            return 'fault'
        }
        Stop-RunFault $r 'gantry_unconfirmed' ("the gantry move was not confirmed (" + $o + ")")
        return 'fault'
    }

    if ($k -ceq 'z_down' -or $k -ceq 'z_up') {
        # A nozzle is not lowered while its R turn is still inside its busy window.
        if ($k -ceq 'z_down' -and $r.r_busy.ContainsKey($n) -and $now -lt [double]$r.r_busy[$n]) { return 'wait' }
        # The overlap rule's other half (step 3): no nozzle goes down while a feeder stroke has frames queued, because the pulsed feeder
        # can take the nozzle with it. Move-NozzleZ refuses it (z_down_feeder_stroke); this op waits for the queue to drain instead, for at
        # most feeder_queue_wait_ms, and a stroke that is still there after that is a fault (feeder_not_at_rest): the feeder worker is not
        # sending, and the nozzle stays up.
        if ($k -ceq 'z_down' -and [bool]$r.pick_mode -and (Get-RunFeederQueued 0) -gt 0) {
            if ($null -eq $op.queue_since_ms) { $op.queue_since_ms = $now }
            $qlim = Get-RunExecLimits
            if (($now - [double]$op.queue_since_ms) -gt [double]$qlim.feeder_queue_wait_ms) {
                Stop-RunFault $r 'feeder_not_at_rest' ("a feeder stroke was still queued " + [int]$qlim.feeder_queue_wait_ms + " ms after nozzle " + $n + " was to go down, so it stays up")
                return 'fault'
            }
            return 'wait'
        }
        $cur = [int]$machineState.z_heights["z_$n"]
        $steps = 0
        if ($k -ceq 'z_down') { $steps = [int][Math]::Round([double]$op.mm * [double]$r.z_ppm) - $cur }
        else { $steps = -$cur }
        if (($k -ceq 'z_down' -and $steps -le 0) -or ($k -ceq 'z_up' -and $steps -ge 0)) { return 'done' }
        # A production place (step 21): the nozzle's held entry says it is AT THE PLACE POINT before the frame that takes it down leaves, and the
        # checkpoint says so too. A head reset that lets go of a part there (00<n>q, vacuum off, wherever the nozzle is) can leave it on the board,
        # and the stop recovery counts such a placement placed and unverified instead of picking another part for it: a gap the operator can see,
        # never a second part on the same pad.
        # WRITE-AHEAD: a checkpoint that cannot be written faults the run with the Z frame NOT sent (checkpoint_not_written), because the frame
        # cannot be taken back and the file would then be behind the machine.
        if ($k -ceq 'z_down' -and [bool]$op.at_place -and $null -ne $r.held -and $r.held.ContainsKey($n) -and [string]$r.held[$n].at -cne 'place') {
            if (-not (Set-RunHeldAtAhead $r $n 'place')) {
                Stop-RunFault $r 'checkpoint_not_written' ("run-state.json could not be written before nozzle " + $n + " was sent down at the place point: nothing was sent")
                return 'fault'
            }
        }
        $why = [string](Move-NozzleZ $n $steps)
        if (-not (Test-RunStateActive ([string]$r.state))) { return 'stopped' }
        if ($why -ne "") { return (Resolve-RunRefusal $r $why) }
        $zs = $null
        if ($null -ne $machineState.z_state) { $zs = $machineState.z_state["z_$n"] }
        if ($null -eq $zs -or -not [bool]$zs.left) {
            Stop-RunFault $r 'frame_not_sent' ("the Z frame for nozzle " + $n + " did not leave this PC")
            return 'fault'
        }
        $r.tmark_z = $now
        return 'done'
    }

    if ($k -ceq 'wait_z') {
        $zs = $null
        if ($null -ne $machineState.z_state) { $zs = $machineState.z_state["z_$n"] }
        if ($null -ne $zs -and $null -ne $zs.busy_until_ms -and $now -lt [double]$zs.busy_until_ms) { return 'wait' }
        if ($null -ne $r.tmark_z) { $r.timers.z_ms = [double]$r.timers.z_ms + ($now - [double]$r.tmark_z); $r.tmark_z = $null }
        return 'done'
    }

    if ($k -ceq 'r_turn' -or $k -ceq 'r_back') {
        $steps = 0
        $deg = 0.0
        if ($k -ceq 'r_turn') { $steps = [int]$op.steps; $deg = [double]$op.deg }
        else {
            if ($r.r_open.ContainsKey($n)) { $steps = -[int]$r.r_open[$n] }
            $lim = Get-RunExecLimits
            $deg = [double]$steps / [double]$lim.r_steps_per_deg
        }
        if ($steps -eq 0) { return 'done' }
        # The same gate the manual R routes pass (Get-NozzleRGate: armed, the head board restarted or not answering, a STOP, a nozzle that
        # is not fitted), asked here and not left to Move-NozzleR, which carries the STOP gate alone. The belief below (r_open, the busy
        # window, machineState.r_steps) must change only when the datagram was ALLOWED to leave: a head board that stopped answering
        # between the batch's preflight and this op would otherwise be sent an R frame into the void and recorded as turned.
        $rg = Get-NozzleRGate $n $true
        if ($null -ne $rg) { return (Resolve-RunRefusal $r $rg) }
        $mv = Move-NozzleR $n $steps 'step'
        # The belief follows the frame BEFORE the run's state is looked at (step 21 review): a STOP taken while the frame was being sent must not
        # leave the server's R count ahead of the run's r_open, because a stop recovery compares the two (r_changed) and would then refuse a turn
        # that the run itself made - or, worse, not undo it.
        if ($null -eq $mv.refusal) {
            if ($k -ceq 'r_turn') { $r.r_open[$n] = [int]$steps }
            else { [void]$r.r_open.Remove($n) }
            $busy = [double]$r.r_base_ms + [double]$r.r_ms_per_deg * [Math]::Abs($deg)
            $r.r_busy[$n] = $now + $busy
            $r.timers.r_ms = [double]$r.timers.r_ms + $busy
            # The checkpoint says which nozzles are turned and not yet turned back (r_open), so it is written as soon as that changes.
            [void](Save-RunState $r)
        }
        if (-not (Test-RunStateActive ([string]$r.state))) { return 'stopped' }
        if ($null -ne $mv.refusal) { return (Resolve-RunRefusal $r $mv.refusal) }
        return 'done'
    }

    if ($k -ceq 'feed') {
        return (Add-CycleFeederStroke $r ([int]$op.feeder) ([int]$op.interval_ms))
    }

    if ($k -ceq 'waitfeed') {
        # The feeder must have been at rest for its settle time before a nozzle goes down on it. The only fact is the moment the stroke's
        # last frame LEFT this PC (the feeder worker's restAt, read by Test-FeederAtRest): ms since then, or $null while the stroke is
        # queued or under way, after a stroke a stop cut short or one with a frame that could not be sent, and for a feeder not stroked
        # since the server started. A stroke the run asked for that is not finished within its two intervals plus feeder_grace_ms is a fault
        # (feeder_not_at_rest): the nozzle stays up. A feeder the run has not stroked (advance 'after_pick', its first part) has nothing to
        # wait for unless something is queued on it.
        $fd = [int]$op.feeder
        $lim = Get-RunExecLimits
        $at = Test-FeederAtRest $fd
        $sk = $null
        if ($null -ne $r.strokes -and $r.strokes.ContainsKey($fd)) { $sk = $r.strokes[$fd] }
        if ($null -ne $at) {
            if ([double]$at -ge [double]$op.settle_ms) { return 'done' }
            return 'wait'
        }
        if ($null -eq $sk) {
            if ([string]$op.expect -ceq 'stroked') {
                Stop-RunFault $r 'step_exception' ("feeder " + $fd + " was to be stroked before this pick and no stroke was asked for: nothing was sent")
                return 'fault'
            }
            if ((Get-RunFeederQueued $fd) -gt 0) { return 'wait' }
            return 'done'
        }
        if ($now -gt ([double]$sk.at_ms + 2.0 * [double]$sk.gap_ms + [double]$lim.feeder_grace_ms)) {
            Stop-RunFault $r 'feeder_not_at_rest' ("feeder " + $fd + "'s stroke did not finish within its two intervals (" + [int]$sk.gap_ms + " ms each) plus " + [int]$lim.feeder_grace_ms + " ms: its last frame is not known to have left this PC, so nozzle " + $n + " stays up")
            return 'fault'
        }
        return 'wait'
    }

    if ($k -ceq 'vacuum_on') {
        # Entered in the held list BEFORE the frame leaves: a stop or an exception after it must find the nozzle named. A refusal (nothing
        # was sent) takes it out again, so the watch does not read a closed valve as something else having closed it.
        # The placement's ledger says a part was picked for it ('held', and one more attempt) from here, for the same reason.
        $ixOn = [int]$op.idx
        $plBefore = $null
        if ($null -ne $r.pl -and $r.pl.ContainsKey($ixOn)) { $plBefore = [string]$r.pl[$ixOn] }
        $attBefore = Get-RunAttempts $r $ixOn
        $r.held[$n] = @{ ref = [string]$op.ref; feeder = [int]$op.feeder; state = 'picking'; idx = $ixOn; at = 'feeder' }
        Set-RunLedger $r $ixOn 'held'
        $r.attempts[$ixOn] = $attBefore + 1
        $why = Set-NozzleVacuum $n $true
        $open = $false
        if ($null -ne $machineState.valves -and $machineState.valves.ContainsKey("v_$n")) { $open = [bool]$machineState.valves["v_$n"] }
        if (-not $open) {
            [void]$r.held.Remove($n)
            Set-RunLedger $r $ixOn $plBefore
            $r.attempts[$ixOn] = $attBefore
        }
        if (-not (Test-RunStateActive ([string]$r.state))) { return 'stopped' }
        if ($null -ne $why) { return (Resolve-RunRefusal $r $why) }
        if (-not $open) {
            Stop-RunFault $r 'frame_not_sent' ("the vacuum for nozzle " + $n + " was not sent")
            return 'fault'
        }
        [void](Save-RunState $r)
        Update-RunBlock
        return 'done'
    }

    if ($k -ceq 'dwell') {
        if ($null -eq $op.until_ms) { $op.until_ms = $now + [double]$op.ms }
        if ($now -lt [double]$op.until_ms) { return 'wait' }
        return 'done'
    }

    if ($k -ceq 'hold') {
        # The pick finished and the nozzle is up: the part is HELD, as far as the run can tell. No vacuum is read; the vacuum valve was
        # told to open and has not been told to close.
        $r.held[$n] = @{ ref = [string]$op.ref; feeder = [int]$op.feeder; state = 'held'; idx = [int]$op.idx; at = 'carry' }
        [void](Save-RunState $r)
        Update-RunBlock
        return 'done'
    }

    if ($k -ceq 'vacuum_off') {
        # A part is not let go after a STOP has been accepted: the server's close is never refused by the STOP gate, but a stop LEAVES the vacuum as
        # it was told to be (plan step 20: held parts are not dropped), and an op that runs between the door accepting a stop and the tick carrying
        # it out must not be the one that lets go. The op is held, and the stop that is pending ends the run with the nozzle still named as held.
        $srOff = Get-StopRefusal
        if ($null -ne $srOff) { return (Resolve-RunRefusal $r $srOff) }
        $ixOff = [int]$op.idx
        $isPlace = [bool]$op.place
        $isCarry = [bool]$op.carry
        if ($isPlace) {
            # A production place (step 21). The nozzle must hold the part this placement picked: a run that meets this op with nothing held has
            # lost track of its parts, and counting a placement then would be a lie.
            if ($null -eq $r.held -or -not $r.held.ContainsKey($n) -or [int]$r.held[$n].idx -ne $ixOff) {
                Stop-RunFault $r 'step_exception' ("placement " + [string]$op.ref + " was to be let go while nozzle " + $n + " holds no part picked for it: nothing was sent")
                return 'fault'
            }
            # WRITE-AHEAD: the checkpoint says 'releasing' BEFORE the frame leaves, so that a server that dies between the frame and the next
            # write cannot forget that it may have let go. The recovery counts such a placement placed and unverified, never repeated.
            # A checkpoint that cannot be written faults the run with the frame NOT sent (checkpoint_not_written): the frame cannot be taken
            # back, and a file that is behind the machine is the one thing this write exists to prevent. The ledger is put back first.
            Set-RunLedger $r $ixOff 'releasing'
            if (-not (Save-RunState $r)) {
                Set-RunLedger $r $ixOff 'held'
                Stop-RunFault $r 'checkpoint_not_written' ("run-state.json could not be written before nozzle " + $n + "'s vacuum was closed over placement " + [string]$op.ref + ": nothing was sent")
                return 'fault'
            }
        }
        $why = Set-NozzleVacuum $n $false
        $open = $true
        if ($null -ne $machineState.valves -and $machineState.valves.ContainsKey("v_$n")) { $open = [bool]$machineState.valves["v_$n"] }
        # The belief follows the valve: a frame that left closed it, and the part is then let go as far as the run can tell.
        if (-not $open) { [void]$r.held.Remove($n) }
        # The ledger follows the frame in the same step, BEFORE the run's state is looked at: a frame that left is a part let go even if a stop
        # was accepted while it was being sent.
        if ($isPlace -and -not $open) { Complete-RunPlace $r $op $now }
        elseif ($isPlace) { Set-RunLedger $r $ixOff 'held'; [void](Save-RunState $r) }
        if ($isCarry -and -not $open) { Complete-RunCarry $r $op }
        if (-not (Test-RunStateActive ([string]$r.state))) { return 'stopped' }
        if ($null -ne $why) { return (Resolve-RunRefusal $r $why) }
        if ($open) {
            Stop-RunFault $r 'frame_not_sent' ("the vacuum-off frame for nozzle " + $n + " was not sent")
            return 'fault'
        }
        if (-not $isPlace -and -not $isCarry) { [void](Save-RunState $r) }
        Update-RunBlock
        return 'done'
    }

    if ($k -ceq 'blow_on') {
        # Only a plan with cycle.json blow.enabled gets these ops, and the server refuses to read that as true until the blow valve's
        # polarity is proven. The pair is the vendor's verbatim (00<n+12>k, then 00<n+12>q), registered before the opening frame leaves so
        # that a stop closes it.
        $opened = [bool](Start-BlowPair $n)
        if (-not (Test-RunStateActive ([string]$r.state))) { return 'stopped' }
        if (-not $opened) {
            $sr = Get-StopRefusal
            if ($null -ne $sr) { return (Resolve-RunRefusal $r $sr) }
            Stop-RunFault $r 'frame_not_sent' ("the blow frame for nozzle " + $n + " did not leave this PC")
            return 'fault'
        }
        $r.blow_until_ms = $now + [double]$op.ms
        return 'done'
    }

    if ($k -ceq 'wait_blow') {
        if ($null -ne $r.blow_until_ms -and $now -lt [double]$r.blow_until_ms) { return 'wait' }
        return 'done'
    }

    if ($k -ceq 'blow_off') {
        $closed = [bool](End-BlowPair $n)
        if (-not (Test-RunStateActive ([string]$r.state))) { return 'stopped' }
        $r.blow_until_ms = $null
        if (-not $closed) {
            # The closing frame did not leave: the nozzle stays registered in the server's open-blow list, and the stop this fault makes
            # sends its closing frame again.
            Stop-RunFault $r 'frame_not_sent' ("the closing frame of nozzle " + $n + "'s blow did not leave this PC")
            return 'fault'
        }
        return 'done'
    }

    if ($k -ceq 'record') {
        # A placement is counted when its R is back: until then the nozzle's angle is still moving.
        if ($r.r_busy.ContainsKey($n) -and $now -lt [double]$r.r_busy[$n]) { return 'wait' }
        # A pick-mode placement is counted only when its nozzle no longer holds a part (the vacuum-off frame left).
        if ([bool]$r.pick_mode -and $null -ne $r.held -and $r.held.ContainsKey($n)) {
            Stop-RunFault $r 'step_exception' ("placement " + [string]$op.ref + " was to be counted while nozzle " + $n + " still holds a part")
            return 'fault'
        }
        $r.done = [int]$r.done + 1
        $r.done_idx = [int]$op.idx
        Set-RunLedger $r ([int]$op.idx) 'placed'
        $ms = 0
        if ($null -ne $r.place_start_ms) { $ms = [int][Math]::Round($now - [double]$r.place_start_ms) }
        [void](Save-RunState $r)
        $what = "its commands were sent"
        $pd = @{
            run_uid = [string]$r.uid; idx = [int]$op.idx; ref = [string]$op.ref; board_k = [int]$op.row.board_k; nozzle = $n; feeder = [int]$op.feeder
            mode = [string]$r.mode; done = [int]$r.done; total = [int]$r.total; ms = $ms; picked = $false
        }
        # A pick-mode placement was picked, carried to the reject station and let go there: the commands for that were sent, and nothing
        # senses a part, so 'picked' says the pick was COMMANDED. The outcome is the test mode's own.
        if ([bool]$r.pick_mode) {
            $pd.picked = $true
            $pd.outcome = 'test_reject'
            $what = "its pick and its drop at the reject station were commanded, and nothing senses a part"
        }
        Write-Journal "cycle.place" ("Placement " + [string]$op.ref + " (nozzle " + $n + ", feeder " + [int]$op.feeder + ") of run " + [string]$r.uid + " finished in " + [string]$r.mode + " mode: " + $what + ", " + [int]$r.done + " of " + [int]$r.total + ".") $pd ("nozzle:" + $n)
        Update-RunBlock
        return 'done'
    }

    if ($k -ceq 'boundary') {
        $want = [bool]$r.pause_req
        if ([bool]$op.each -and [bool]$r.pause_each) { $want = $true }
        # After the last placement there is nothing left to pause before.
        if ([bool]$op.last) { $want = $false }
        if (-not $want) { return 'done' }
        if ([string]$r.state -ceq 'running') { $r.state = 'pausing' }
        if (-not (Test-RunSettled $r)) {
            # A feeder stroke that never finishes (the worker is not sending) would hold a pause for ever; it is bounded as a Z down's wait is.
            if ([bool]$r.pick_mode -and (Get-RunFeederQueued 0) -gt 0) {
                if ($null -eq $op.queue_since_ms) { $op.queue_since_ms = $now }
                $blim = Get-RunExecLimits
                if (($now - [double]$op.queue_since_ms) -gt [double]$blim.feeder_queue_wait_ms) {
                    Stop-RunFault $r 'feeder_not_at_rest' ("a feeder stroke was still queued " + [int]$blim.feeder_queue_wait_ms + " ms after the run was to pause")
                    return 'fault'
                }
            }
            return 'wait'
        }
        $reason = 'each'
        if ([bool]$r.pause_req) { $reason = [string]$r.pause_reason }
        $r.state = 'paused'
        $r.pause_req = $false
        $r.paused_since_ms = $now
        $r.paused_for = $reason
        [void](Save-RunState $r)
        $pd = @{ run_uid = [string]$r.uid; done = [int]$r.done; total = [int]$r.total; reason = $reason; mode = [string]$r.mode }
        # A pause for the console not being heard says for how long it had not been (step 19).
        if ($reason -ceq 'console_lost' -and $null -ne $r.console_silent_ms) { $pd.silent_ms = [int]$r.console_silent_ms }
        Write-Journal "run.paused" ("Run " + [string]$r.uid + " paused after " + [int]$r.done + " of " + [int]$r.total + " placements (" + $reason + "). The datum and the drives are kept.") $pd "machine"
        Update-RunBlock
        return 'paused'
    }

    Stop-RunFault $r 'step_exception' ("unknown op " + $k)
    return 'fault'
}

# --- ending a run -----------------------------------------------------------------------------------------------------------------

# Writes what a run that has ended leaves: run-state.json and the run.end event. Called from the tick (Step-Run) and never from the
# stop core's stage 0. The event's end_state is completed, cancelled, stopped or interrupted; the store projects completed and
# cancelled into its run table and keeps the other two as events (docs/JOURNAL.md). Emits nothing.
function Complete-RunEnd($r, [string]$endState) {
    if ($endState -ceq 'stopped' -and [string]$r.why.msg -eq "") {
        $ls = $script:lastStop
        if ($null -ne $ls -and [string]$ls.cause -ceq [string]$r.stop_cause) { $r.why.msg = [string]$ls.reason }
    }
    [void](Save-RunState $r)
    $st = Get-RunStatus
    $ms = $null
    if ($null -ne $st) { $ms = $st.ms_per_part }
    $text = "Run " + [string]$r.uid + " " + $endState + " after " + [int]$r.done + " of " + [int]$r.total + " placements"
    if ([string]$r.why.code -ne "") { $text += " (" + [string]$r.why.code + ")" }
    $open = @()
    foreach ($key in @($r.r_open.Keys | Sort-Object { [int]$_ })) { $open += ([string]$key + ":" + [string]$r.r_open[$key]) }
    # The nozzles the run still holds a part on (a BELIEF: a vacuum is a command, and the vacuum is left as it was told to be when a run
    # stops, so a stopped pick-mode run may end with a nozzle holding a part): named in the text and in the event's held.
    $heldNoz = @()
    foreach ($h in @(Get-RunHeldList $r)) { $heldNoz += [int]$h.nozzle }
    if ($heldNoz.Count -gt 0) { $text += "; nozzle " + ($heldNoz -join ", ") + " is believed to still hold a part (the vacuum was left as it was told to be)" }
    # A run of no uid is the placeholder for a checkpoint that could not be read (Initialize-RunState): it never started, so no run.end is
    # written for it (the store refuses a run.end without a run_uid). The unreadable file was journalled as config.file_unreadable at load.
    if ([string]$r.uid -eq "") { Update-RunBlock; return }
    Write-Journal "run.end" ($text + ".") @{
        run_uid = [string]$r.uid; end_state = $endState; mode = [string]$r.mode; why_code = [string]$r.why.code; why_msg = [string]$r.why.msg
        done = [int]$r.done; total = [int]$r.total; started_ms = [long]$r.started_wall_ms; ms_per_part = $ms
        move_ms = [int][Math]::Round([double]$r.timers.move_ms); z_ms = [int][Math]::Round([double]$r.timers.z_ms); r_ms = [int][Math]::Round([double]$r.timers.r_ms)
        r_open = @($open); held = @($heldNoz); lamp_off = [string]$r.lamp_off
    } "machine"
    Update-RunBlock
}

# Records in cycle.json (first_run_done) that a run of $mode went through to its end, so the page stops asking for a hand on the E-stop
# at the start of that mode (it asks once per mode, and a confirm, not a block: docs/CYCLE.md). Written only when a run COMPLETES: a first
# run that was stopped or abandoned leaves the flag as it was, so the next one asks again. A cycle.json that cannot be read or written
# is left as it is (the server never replaces a file it cannot read): the flag then stays false and the page asks again, which is the
# safe direction; the reason (an unreadable file, a change that would not read back, a failed write) is recorded once a minute
# (state.write_failed), and the run is completed all the same. Touches nothing but that file and the journal; sends nothing. Returns
# whether the flag is now true in the file.
function Set-RunFirstDone([string]$mode) {
    if ($mode -cne 'air' -and $mode -cne 'pick_to_reject' -and $mode -cne 'production') { return $false }
    $cs = $null
    try {
        $cs = Get-CycleFileState
        # A file that cannot be read is not replaced (the server never writes over a file it cannot read): the flag stays false, the page
        # asks again, and the reason is recorded the way a failed write is (once a minute), so that the question is not unexplained.
        if ([string]$cs.problem -ne "") { throw ("cycle.json is not readable: " + [string]$cs.problem) }
        if ([bool]$cs.data.first_run_done[$mode]) { return $true }
        $cs.data.first_run_done[$mode] = $true
        $rb = Get-ReadBackProblem "cycle.json" $cs.data
        if ($rb) { throw ("the file would not read back: " + $rb) }
        $why = Save-CycleFile $cycleFile $cs.data "run-first-done"
        if ($why) { throw $why }
        Write-Journal "config.changed" ("The first " + $mode + " run went through to its end: cycle.json first_run_done." + $mode + " is now true.") @{ what = "first_run_done"; section = "cycle"; file = "cycle.json"; mode = $mode } "gantry"
        return $true
    } catch {
        $msg = (($_.Exception.Message -replace '\s+', ' ').Trim())
        $held = [long]0
        try {
            if (Test-JournalRate "run.first_done_write_failed" 60 ([ref]$held)) {
                Write-Journal "state.write_failed" ("cycle.json was not written (" + $msg + "), so the first " + $mode + " run is not recorded and the page will ask for a hand on the E-stop again.") @{ file = "cycle.json"; error = $msg; suppressed = $held } "system"
            }
        } catch { }
        return $false
    }
}

# The lower camera lamp OFF (10190k to the gantry board, Set-Lamp 'lower'), the one frame a run sends when it ends, and only a pick-mode run
# that COMPLETED sends it (plan step 20: the lamp is switched off at the end of a run; an air run sends no gantry-board frame, and a run a
# stop ended sends nothing after the stop). The STOP gate never refuses an OFF, so the gate is asked here: a STOP that the second door has
# accepted and the tick has not yet carried out (or a machine a STOP has halted) means this frame would follow that STOP's own frames, so
# nothing is sent and the run's lamp_off is 'skipped_stop' (step 20 review; the lamp stays as it was, which is on). Otherwise a refusal (this
# PC has no live port on the gantry board's subnet, or the datagram did not leave) is kept as the run's lamp_off ('refused') and does not
# fail the run: a lamp is not a safety device. Called by Complete-Run alone. The lamp is the only thing it switches; the pump is not touched.
# ⚠ Residuals, unchanged: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no
# controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so 'sent' means
# the frame left this PC; the effect of 106r on a Z lift is unproven.
function Set-RunLowerLampOff($r) {
    $r.lamp_off = 'refused'
    try {
        if ($null -ne (Get-StopRefusal)) { $r.lamp_off = 'skipped_stop'; return }
        $resAll = @(Set-Lamp 'lower' $false)
        $res = $null
        if ($resAll.Count -gt 0) { $res = $resAll[$resAll.Count - 1] }
        if ($null -eq $res) { $r.lamp_off = 'sent' }
    } catch { $r.lamp_off = 'refused' }
}

# The last batch is done: the run is completed. The drives and the datum are kept (the operator disarms). Nothing is sent, except that a
# pick-mode run switches the lower camera lamp OFF (Set-RunLowerLampOff). A pick-mode run ends with no part held: the drop of every
# placement closed its vacuum.
function Complete-Run($r) {
    $r.state = 'completed'
    $r.why = @{ code = ""; msg = "" }
    # A pause asked for and not yet taken when the last placement ended is moot: a finished run has no pause pending (the status says so).
    $r.pause_req = $false
    $r.ended_ms = [double](Get-MonoMs)
    $r.current = @{ ref = ""; nozzle = 0; feeder = 0; op = "" }
    $script:runActive = $false
    if ([bool]$r.pick_mode) { Set-RunLowerLampOff $r }
    Complete-RunEnd $r 'completed'
    [void](Write-RunProductionRecord $r)
    [void](Set-RunFirstDone ([string]$r.mode))
}

# The motion profile in force, as the page's records carry it (level, x_speed, x_accel, y_speed, y_accel, sramp_ms), or $null when the
# server has no motion configuration. Reads memory only; never throws.
function Get-RunProfile {
    try {
        $m = $motionCfg
        if ($null -eq $m) { return $null }
        return [ordered]@{ level = [int]$m.level; x_speed = $m.x_speed; x_accel = $m.x_accel; y_speed = $m.y_speed; y_accel = $m.y_accel; sramp_ms = $m.sramp_ms }
    } catch { return $null }
}

# Whether two profiles are the same speeds. Pure; two $null are the same.
function Test-RunSameProfile($a, $b) {
    if ($null -eq $a -and $null -eq $b) { return $true }
    if ($null -eq $a -or $null -eq $b) { return $false }
    foreach ($k in @('level', 'x_speed', 'x_accel', 'y_speed', 'y_accel', 'sramp_ms')) { if ([string]$a[$k] -cne [string]$b[$k]) { return $false } }
    return $true
}

# The production-log record of a run that completed, in the format the page's records have (production-log.jsonl; docs/JOURNAL.md): kind
# 'production' for a production run and 'route_test' for the others (air, pick_to_reject), with the mode in it, so that a run that placed
# nothing never adds to the production counter. A production run says how many of its placements are UNCHECKED (the part check is off until
# step 22: every placement), how many parts went to the reject station, how many were lost where a head reset let them go, how many an
# operator took off a nozzle by hand and how many are counted placed but unverified. Pure: the figures are the run's own.
# A run that was stopped and resumed is not 'clean' (its duration and its speed are not comparable). Never throws.
function New-RunProductionRecord($r) {
    $kind = 'route_test'
    if ([string]$r.mode -ceq 'production') { $kind = 'production' }
    $c = Get-RunCounts $r
    $active = Get-RunActiveMs $r
    $key = ""
    if ($null -ne $r.job_sha256 -and ([string]$r.job_sha256).Length -ge 8) { $key = ([string]$r.job_sha256).Substring(0, 8) }
    $now = Get-RunProfile
    $clean = (Test-RunSameProfile $r.profile0 $now) -and -not [bool]$r.resumed
    $rec = [ordered]@{
        kind = $kind; mode = [string]$r.mode; run_uid = [string]$r.uid
        finished_ms = (Get-RunWallMs); started_ms = [long]$r.started_wall_ms
        job = [string]$r.job_name; job_key = $key
        boards = [int]$r.board_n; placements = [int]$r.done
        active_s = ([Math]::Round($active / 1000.0, 3)); motion_s = ([Math]::Round([double]$r.timers.move_ms / 1000.0, 3))
        fiducials = $(if ($null -ne $r.fid_source -and [string]$r.fid_source -ne "") { [string]$r.fid_source } else { 'none' }); clean = [bool]$clean; resumed = [bool]$r.resumed
    }
    if ($null -ne $now) { $rec.profile = $now }
    if ($kind -ceq 'production') {
        $rec.part_check = [string]$r.part_check
        $rec.unchecked = [int]$c.unchecked
        $rec.rejected = [int]$c.rejected
        $rec.lost = [int]$c.lost
        $rec.removed = [int]$c.removed
        $rec.uncertain = [int]$c.uncertain
    }
    return $rec
}

# Appends the record of a completed run to production-log.jsonl and the counters, through the server's Add-ProductionRecord (the one writer: the
# route /api/production/record calls it too). A server without that function (a test of this file alone) writes nothing. A record that could
# not be written is reported once a minute (state.write_failed) and does not fail the run: the run is over and its run.end is already on record.
# Touches only those files and the journal; sends nothing. Returns whether the record was written.
function Write-RunProductionRecord($r) {
    $why = ""
    try {
        if ($null -eq (Get-Command Add-ProductionRecord -ErrorAction SilentlyContinue)) { return $false }
        $rec = New-RunProductionRecord $r
        $res = Add-ProductionRecord $rec
        if ([bool]$res.ok) { return $true }
        $why = [string]$res.error
    } catch {
        $why = (($_.Exception.Message -replace '\s+', ' ').Trim())
    }
    try {
        $held = [long]0
        if (Test-JournalRate "run.record_write_failed" 60 ([ref]$held)) {
            Write-Journal "state.write_failed" ("The record of run " + [string]$r.uid + " was not added to production-log.jsonl (" + $why + "), so its figures are in the run's own events only.") @{ file = "production-log.jsonl"; error = $why; suppressed = $held } "system"
        }
    } catch { }
    return $false
}

# The stop core's stage 0 for a run (called by Set-StopHalts from Invoke-Stop, ahead of every board frame): MEMORY ONLY. A run that
# holds the machine becomes 'stopped', with the fault the executor put on it (Stop-RunFault) or else the stop's own cause as its code,
# and nothing new is issued after this. No file is written, no journal line, no ZMC call and no board frame: the file and the event
# follow on the next tick (Step-Run, Complete-RunEnd). $machineState.run is NOT refreshed here (the stage is kept as short as it is);
# Invoke-Stop's last stage does it (Update-RunBlock), before the answer to the STOP is built. A run that is not active is left as it
# is. Returns whether a run was stopped.
# ⚠ Residuals, as in the header of this section: the E-stop is single-channel and needs a person, and it is the only stop known to
# reach all three controllers; no EDM; no guard interlock; no controller- or drive-enforced travel limit; racking undetected; the
# vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven - a stopped run may leave a nozzle down.
function Stop-ActiveRun([string]$cause = 'other') {
    $r = $script:run
    if ($null -eq $r) { return $false }
    if (-not (Test-RunStateActive ([string]$r.state))) { return $false }
    $code = $cause
    $msg = ""
    if ($null -ne $r.fault) { $code = [string]$r.fault.code; $msg = [string]$r.fault.msg }
    $r.state = 'stopped'
    $r.why = @{ code = $code; msg = $msg }
    $r.stop_cause = $cause
    $r.ended_ms = [double](Get-MonoMs)
    $r.pause_req = $false
    $r.end_pending = 'stopped'
    $script:runActive = $false
    return $true
}

# --- the tick's step ---------------------------------------------------------------------------------------------------------------

# One step of the executor, called by Invoke-MachineTick after the arrival read-back and the supervision. Runs ops until one is
# waiting, 5 ms of the tick have passed or 8 ops have run (Get-RunExecLimits); never sleeps and never waits on an axis. Before each
# op it looks at what the run must not lose behind its back (Get-RunWatchProblem). Any exception is a fault (step_exception).
# A run a stop ended is written out here (Complete-RunEnd), once. Emits nothing to the pipeline.
function Step-Run {
    $r = $script:run
    if ($null -eq $r) { return }
    try {
        if ($null -ne $r.end_pending) {
            $kind = [string]$r.end_pending
            $r.end_pending = $null
            Complete-RunEnd $r $kind
            return
        }
        if (-not (Test-RunStateActive ([string]$r.state)) -or [string]$r.state -ceq 'paused') { return }
        $lim = Get-RunExecLimits
        $t0 = [double](Get-MonoMs)
        $issued = 0
        while ($true) {
            $st = [string]$r.state
            if (-not (Test-RunStateActive $st) -or $st -ceq 'paused') { return }
            $w = Get-RunWatchProblem $r
            if ($null -ne $w) {
                Stop-RunFault $r ([string]$w.code) ([string]$w.text)
                return
            }
            if ([int]$r.op_i -ge $r.ops.Count) {
                $nbAll = @(Move-RunToNextBatch $r)
                $nb = ""
                if ($nbAll.Count -gt 0) { $nb = [string]$nbAll[$nbAll.Count - 1] }
                if ($nb -cne 'ops') { return }
                continue
            }
            $op = $r.ops[[int]$r.op_i]
            # The last thing the op wrote to the pipeline is its answer; a primitive that wrote something else cannot change it.
            $resAll = @(Invoke-RunOp $r $op)
            $res = ""
            if ($resAll.Count -gt 0) { $res = [string]$resAll[$resAll.Count - 1] }
            if ($res -ceq 'done' -or $res -ceq 'paused') {
                $r.op_i = [int]$r.op_i + 1
                $r.op_seq = [int]$r.op_seq + 1
                $r.hold_since_ms = $null
                # The tests' seam: called after an op that completed, with the run and the op, before the next is looked at.
                if ($null -ne $script:runOpHook) { [void](& $script:runOpHook $r $op) }
                if ($res -ceq 'paused') { return }
                $issued++
                if ($issued -ge [int]$lim.max_ops_per_step) { return }
                if (([double](Get-MonoMs) - $t0) -ge [double]$lim.step_budget_ms) { return }
                continue
            }
            return
        }
    } catch {
        $msg = (($_.Exception.Message -replace '\s+', ' ').Trim())
        try { Stop-RunFault $r 'step_exception' $msg } catch { }
    }
}

# --- starting, pausing, resuming, abandoning ------------------------------------------------------------------------------------

# The plan check's answer as a run route sends it: the problems, the warnings and the summary, without summary.positions_all (every
# position the check computed, kept for the executor and too long to send; the page was shown the sample in summary.positions). A
# check that is $null stays $null. Pure.
function Get-RunCheckBrief($chk) {
    if ($null -eq $chk) { return $null }
    $sum = [ordered]@{}
    if ($null -ne $chk.summary) { foreach ($k in @($chk.summary.Keys)) { if ([string]$k -cne 'positions_all') { $sum[[string]$k] = $chk.summary[$k] } } }
    return [ordered]@{ kind = 'run_plan_check'; ok = [bool]$chk.ok; stopped = [bool]$chk.stopped; problems = @($chk.problems); warnings = @($chk.warnings); summary = $sum }
}

# A refusal of Start-Run, Request-Pause, Resume-Run or Abandon-Run: @{ ok = $false; code; text; check }. Pure.
function New-RunRefusal([string]$code, [string]$text, $check = $null) {
    return @{ ok = $false; code = $code; text = $text; check = $check; status = (Get-RunStatus) }
}

# Starts a run of $plan, in a mode this build runs ('air', 'pick_to_reject' and, since step 21, 'production'). It sends NO BOARD FRAME and
# moves nothing - the first op is issued by the next tick - but it is not silent towards the ZMC: the preflight reads its two idle flags (Test-AxesIdle: two ?IDLE queries, up to a
# second each when the ZMC does not answer) on the calling thread. It checks the plan again (Test-RunPlanAgainst with the executor's
# facts: every computed position kept), then the preflight (Get-RunPreflightProblem), writes run-plan.json and run-state.json
# atomically and sets $machineState.run. A refusal changes nothing on the machine. A server that starts never starts a run.
# A previous run that a STOP ended and the tick has not yet written out (end_pending) is written out FIRST, as Abandon-Run does, so that
# its run.end and its final checkpoint are not lost to the new run; and a previous run whose checkpoint could not be read at start-up
# (state_unreadable) must be abandoned first (run_state_unreadable): whether a nozzle was left turned is then unknown, and the next run
# says so (r_unknown). The two files are written plan first: a state file that failed to write after a plan that did leaves a harmless
# plan beside the previous run's checkpoint, and both carry the plan's sha256 and the run's uid, so a reader can see they do not pair; the
# other order could leave a checkpoint that says 'running' for a run that never started.
# $stopPoll is the server's stop poll (a scriptblock or $null), handed to the check. Returns @{ ok; code; text; check; status }.
# ⚠ Residuals, as in the header of this section: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no
# controller- or drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z
# lift is unproven. The first run of a mode is made with a hand on the E-stop.
# Nothing but the route POST /api/run/start (webui-server.ps1, step 19) calls it, and the tests that run against the simulator.
# It is the wrapper of Start-RunCore, which a stop recovery (Resume-StoppedRun, step 21) calls too.
function Start-Run($plan, $stopPoll = $null) {
    return (Start-RunCore $plan $stopPoll $null)
}

# The body of a start and of a stop recovery. $resume is $null for a start. For a RECOVERY it is the run a stop or a restart ended (memory
# only: Resume-StoppedRun has already read its plan file, resolved the parts a head reset or a closed vacuum let go, and counted the
# placements whose vacuum-off may have left): the same checks run over the same plan, and the new table carries over the ledger (what is
# placed, what was attempted, the counts, the parts released), the nozzles' R and the held parts, builds the PRELUDE (undo the R turns, carry
# the held parts to the reject station) and writes run.resumed instead of run.start. It never rewrites run-plan.json.
function Start-RunCore($plan, $stopPoll, $resume) {
    $isResume = ($null -ne $resume)
    if (Test-RunActive) { return (New-RunRefusal 'run_active' "A run is already in progress") }
    $old = $script:run
    if ($isResume) { $old = $resume }
    if (-not $isResume -and $null -ne $old -and $null -ne $old.end_pending) {
        $was = [string]$old.end_pending
        $old.end_pending = $null
        Complete-RunEnd $old $was
    }
    if (-not $isResume -and $null -ne $old -and [bool]$old.unreadable -and [string]$old.state -cne 'cancelled') {
        return (New-RunRefusal 'run_state_unreadable' "run-state.json could not be read when the server started, so whether a nozzle was left turned is not known. Look at the nozzles and abandon that run before starting another")
    }
    $mode = ""
    try { if (Test-RunObject $plan) { $mode = [string](Get-CycleValue $plan 'mode') } } catch { $mode = "" }
    if ((@(Get-RunPlanModes) -ccontains $mode) -and (@(Get-RunModesBuilt) -cnotcontains $mode)) {
        return (New-RunRefusal 'run_mode_unavailable' ("Mode " + $mode + " is not built yet: this build runs " + ((@(Get-RunModesBuilt)) -join " and ") + " only"))
    }
    $facts = Get-RunPlanFacts
    $facts.stop_poll = $stopPoll
    $facts.keep_all_positions = $true
    # Parts the stop left on the nozzles are carried to the reject station first, so the check must have that station (reject_not_taught
    # otherwise) and its point for every nozzle.
    $heldCarry = @()
    if ($isResume) {
        foreach ($h in @(Get-RunHeldList $old)) { if (Test-RunVacuumBelievedOpen ([int]$h.nozzle)) { $heldCarry += [int]$h.nozzle } }
        if ($heldCarry.Count -gt 0) { $facts.need_reject = $true }
    }
    $chk = Test-RunPlanAgainst $plan $facts
    if ([bool]$chk.stopped) { return (New-RunRefusal 'run_check_stopped' "A STOP was carried out while the plan was checked") }
    if (-not [bool]$chk.ok) {
        if ($heldCarry.Count -gt 0 -and @($chk.problems | Where-Object { [string]$_.code -ceq 'reject_not_taught' }).Count -gt 0) {
            return (New-RunRefusal 'held_no_reject' ("Nozzle " + ($heldCarry -join ", ") + " still holds a part, and the reject station is not taught, so the run cannot carry it away. Take the part off by hand and press the nozzles-empty button, or teach the reject station. Nothing was sent") $chk)
        }
        $notDone = "it was not started"
        if ($isResume) { $notDone = "the run was not resumed" }
        return (New-RunRefusal 'run_check_failed' ("The plan has problems: " + $notDone) $chk)
    }
    $rows = New-RunRows $chk
    # A pick mode (step 20) picks, and a pick_to_reject run goes to the reject station and not to the board: its rows have a pick point and
    # a pick depth, and the check's reject_gantry has a point for every nozzle it uses; the other modes need a place point. A production run
    # (step 21) also needs the place DEPTH of every row (the board plane at the part, the package thickness and the nozzle's tip: the check
    # has already refused a plan without them, and this refuses a row the check left empty all the same).
    $pickMode = ($mode -cne 'air')
    $toReject = ($mode -ceq 'pick_to_reject')
    $production = ($mode -ceq 'production')
    $rejectG = @{}
    foreach ($rg in @($chk.summary.reject_gantry)) { if ($null -ne $rg) { $rejectG[[int]$rg.nozzle] = @{ x = [double]$rg.x_mm; y = [double]$rg.y_mm } } }
    foreach ($p in @($plan.placements)) {
        $row = $rows[[int]$p.idx]
        $complete = ($null -ne $row -and $null -ne $row.pick_x -and $null -ne $row.pick_y)
        if ($complete -and -not $toReject) { $complete = ($null -ne $row.place_x -and $null -ne $row.place_y) }
        if ($complete -and $pickMode) { $complete = ($null -ne $row.pick_depth_mm) }
        if ($complete -and $production) { $complete = ($null -ne $row.place_depth_mm -and $null -ne $row.r_delta_deg) }
        if ($complete -and $toReject) { $complete = ($rejectG.ContainsKey([int]$row.nozzle) -and $null -ne $chk.summary.reject -and $null -ne $chk.summary.reject.drop_depth_mm) }
        if (-not $complete) {
            return (New-RunRefusal 'run_check_failed' ("The check computed no complete position for placement " + [int]$p.idx) $chk)
        }
    }
    foreach ($hn in $heldCarry) {
        if (-not $rejectG.ContainsKey([int]$hn) -or $null -eq $chk.summary.reject -or $null -eq $chk.summary.reject.drop_depth_mm) {
            return (New-RunRefusal 'held_no_reject' ("Nozzle " + $hn + " still holds a part, and the reject station has no point for it, so the run cannot carry it away. Nothing was sent") $chk)
        }
    }
    $nozzles = @($chk.summary.nozzles | ForEach-Object { [int]$_ })
    # A pick mode does not start over a part the machine may still hold (step 20 review). A STOP closes no vacuum valve, so the run before this
    # one may have left a part on a nozzle with its vacuum open (its held list, in memory or loaded from its checkpoint), and a plan nozzle whose
    # vacuum is believed open may hold one that someone put there; a new run would press that part into a feeder pocket, or let it go where
    # the run does not expect it, and its own held list and the journal would know nothing of it. The belief of the valve is what settles it:
    # the operator takes the parts off by hand and closes the vacuum (the page's vacuum buttons, or a head reset), which moves the belief.
    # Nothing was sent, and nothing about the machine or the old run is changed by this refusal.
    # A RECOVERY (step 21) has the old run's own held parts, which it carries to the reject station; only a plan nozzle whose vacuum is open
    # and which the run does NOT name still refuses.
    $startView = $null
    if ($pickMode) {
        $startView = Get-RunPickStartView $old $nozzles
        $refuseHeld = ($startView.held_open.Count -gt 0)
        if ($isResume) { $refuseHeld = $false }
        if ($refuseHeld -or $startView.plan_open.Count -gt 0) {
            $holdText = "A pick run does not start while a nozzle may still hold a part."
            if ($isResume) { $holdText = "A stopped run is not taken up again while a nozzle that is not its own may hold a part." }
            if ($startView.held_open.Count -gt 0 -and -not $isResume) {
                $holdText += " Nozzle " + ($startView.held_open -join ", ") + " was left holding a part by run " + [string]$old.uid + " (a STOP closes no vacuum, so the part stays on the nozzle) and its vacuum is still believed open."
            }
            if ($startView.plan_open.Count -gt 0) {
                $holdText += " The vacuum of nozzle " + ($startView.plan_open -join ", ") + " of this plan is believed open, so a part may be on it."
            }
            $again = "start again"
            if ($isResume) { $again = "resume again" }
            $holdText += " Take the parts off by hand, then close the vacuum (the page's vacuum buttons, or a head reset: both send 00<n>q) and " + $again + ". Nothing was sent."
            return (New-RunRefusal 'nozzle_holds_part' $holdText $chk)
        }
    }
    $pf = Get-RunPreflightProblem $nozzles $pickMode
    if ($null -ne $pf) { return (New-RunRefusal ([string]$pf.code) ([string]$pf.text) $chk) }

    $cycle = $facts.cycle.data
    $uid = [string]$plan.run_uid
    $planText = [string]($plan | ConvertTo-Json -Depth 5 -Compress)
    $planSha = Get-RunTextSha256 $planText
    # A recovery keeps the hash the run was started with: the plan it reads back from run-plan.json is the same plan, written the same way,
    # and a second hash of a re-serialised copy would only make the two files look as if they did not pair.
    if ($isResume -and [string]$old.plan_sha256 -ne "") { $planSha = [string]$old.plan_sha256 }
    $batchIdx = New-Object System.Collections.ArrayList
    foreach ($b in @($plan.batches)) { [void]$batchIdx.Add(@($b | ForEach-Object { [int]$_ })) }
    $lastBatch = @($batchIdx[$batchIdx.Count - 1])
    $lastIdx = [int]$lastBatch[$lastBatch.Count - 1]
    $lim0 = [long]0
    if ($null -ne $script:boardLimitTokens) { $lim0 = [long]$script:boardLimitTokens }

    # The warnings of the run: the check's own, then the executor's.
    $warnings = New-Object System.Collections.ArrayList
    foreach ($w in @($chk.warnings)) { [void]$warnings.Add(@{ code = [string]$w.code; args = $w.args }) }
    # The two air warnings are about the hover height, which only an air run uses: a pick mode goes to the depth itself.
    if (-not $pickMode) {
        $noClear = @{ pick = 0; place = 0 }
        foreach ($p in @($plan.placements)) {
            $row = $rows[[int]$p.idx]
            $pa = Get-RunAirDepth $row.pick_depth_mm ([double]$cycle.pick_bite_mm.mm) ([double]$cycle.hover_mm.mm)
            $qa = Get-RunAirDepth $row.place_depth_mm ([double]$cycle.place_press_mm.mm) ([double]$cycle.hover_mm.mm)
            if ($pa.skip -ceq 'no_clearance') { $noClear.pick = [int]$noClear.pick + 1 }
            if ($qa.skip -ceq 'no_clearance') { $noClear.place = [int]$noClear.place + 1 }
        }
        if ([int]$noClear.pick -gt 0 -or [int]$noClear.place -gt 0) {
            [void]$warnings.Add(@{ code = 'air_no_clearance'; args = @{ pick = [int]$noClear.pick; place = [int]$noClear.place; hover_mm = [double]$cycle.hover_mm.mm } })
        }
        $limX = Get-RunExecLimits
        if ([double]$cycle.hover_mm.mm -lt [double]$limX.hover_floor_mm) {
            [void]$warnings.Add(@{ code = 'air_hover_low'; args = @{ hover_mm = [double]$cycle.hover_mm.mm; floor_mm = [double]$limX.hover_floor_mm } })
        }
    }
    # The feeders of a pick mode (step 20): what the run reads of each one's settings, kept with the run so that a file edited while the run
    # is paused is not read half way (a resume refuses it: run_files_changed). A feeder that advances after its pick is not stroked before
    # its first pick, which the run cannot check (advance_after_pick).
    $feederCfg = @{}
    $afterPick = @()
    if ($pickMode) {
        foreach ($fdv in @($chk.summary.feeders)) {
            $fdn = [int]$fdv
            $frec = $null
            if ($facts.feeders.data.feeders.Contains([string]$fdn)) { $frec = $facts.feeders.data.feeders[[string]$fdn] }
            $adv = 'before_pick'
            if ($null -ne $frec -and [string]$frec.advance -ceq 'after_pick') { $adv = 'after_pick'; $afterPick += $fdn }
            $feederCfg[$fdn] = @{ advance = $adv; interval_ms = [int]$frec.interval_ms; settle_ms = [int]$frec.tape_settle_ms }
        }
        if ($afterPick.Count -gt 0) {
            [void]$warnings.Add(@{ code = 'advance_after_pick'; args = @{ feeders = (Format-RunList $afterPick); count = $afterPick.Count } })
        }
    }
    # What the run before this one left (a RECOVERY is that run itself: its R turns are undone by its prelude and its parts are in its own counts).
    $prev = $old
    if (-not $isResume) {
        if ($null -ne $prev -and $null -ne $prev.r_open -and $prev.r_open.Count -gt 0) {
            $left = @($prev.r_open.Keys | Sort-Object { [int]$_ })
            [void]$warnings.Add(@{ code = 'r_not_returned'; args = @{ nozzles = ($left -join ", "); run_uid = [string]$prev.uid } })
        }
        if ($null -ne $prev -and [bool]$prev.unreadable) {
            [void]$warnings.Add(@{ code = 'r_unknown'; args = @{ copy = [string]$prev.unreadable_copy } })
        }
        # A part the previous run left held whose vacuum has been closed since (by hand or by a head reset) was let go where the head stood.
        if ($null -ne $startView -and $startView.released.Count -gt 0) {
            [void]$warnings.Add(@{ code = 'previous_run_held'; args = @{ nozzles = ($startView.released -join ", "); run_uid = [string]$prev.uid } })
        }
        # A fresh start over a run the stop recovery could still take up, with parts placed on a board (step 21 review): nothing refuses it, and
        # the new run's ledger is empty, so it would place on pads that are already filled. The warning names the run and its figures.
        if ($null -ne $prev -and [string]$prev.mode -ceq 'production' -and (Test-RunResumable $prev) -and $null -ne $prev.pl) {
            $prevPlaced = @(Get-RunLedgerIdx $prev 'placed').Count
            if ($prevPlaced -gt 0) {
                [void]$warnings.Add(@{ code = 'previous_run_resumable'; args = @{ run_uid = [string]$prev.uid; placed = $prevPlaced; total = [int]$prev.total } })
            }
        }
    }

    $beliefs = [ordered]@{
        z_height = 'timed_model'; z_timing_source = [string]$facts.z_timing_source
        r_angle = 'open_loop'; r_timing_source = [string]$cycle.r_timing.source
        arrival = 'zmc_counters'; vacuum = 'not_switched'; feeders = 'not_stroked'
        part_check = [string]$plan.settings.part_check
    }
    # A pick mode switches the vacuum and strokes the feeders, and both are COMMANDS: nothing senses a vacuum or a part, and a stroke is not
    # seen to advance the tape.
    if ($pickMode) { $beliefs.vacuum = 'commanded'; $beliefs.feeders = 'commanded' }

    # R is open loop: the server's count of the steps it has sent each plan nozzle, now, is the run's zero (Get-RunWatchProblem).
    $rBase = @{}
    foreach ($nz in $nozzles) {
        $have = 0
        if ($null -ne $machineState.r_steps -and $machineState.r_steps.ContainsKey("r_$nz")) { $have = [int]$machineState.r_steps["r_$nz"] }
        $rBase[[int]$nz] = $have
    }
    # The three data files the plan was computed from, as they stand now (sha256; '' for a file that is not there): a resume compares them
    # (Get-RunFilesProblem), because the rows of the run keep the positions computed from them and a file edited while the run was paused
    # would otherwise be ignored without a word. The same figures go into the run.start event.
    $files0 = @{ feeders = (Get-RunFileSha256 ([string]$feedersFile)); cycle = (Get-RunFileSha256 ([string]$cycleFile)); calibration = (Get-RunFileSha256 ([string]$calibFile)) }
    $now = [double](Get-MonoMs)
    $r = @{
        files0 = $files0
        uid = $uid; mode = [string]$plan.mode; state = 'running'; why = @{ code = ""; msg = "" }; fault = $null; stop_cause = ""
        plan_sha256 = $planSha; datum_id = [string]$facts.datum_id; datum_source = [string]$facts.datum_source
        # P1: the datum EVENT in force when this execution began (memory only, not in run-state.json): a home-switch frame keeps its id across a Reset,
        # but a Reset during a run is still a new origin under the machine, and Get-RunWatchProblem stops the run for it.
        datum_event_id = [string]$machineState.datum_event_id
        total = @($plan.placements).Count; done = 0; done_idx = $null
        board_n = @(@($rows.Values) | ForEach-Object { [int]$_.board_k } | Sort-Object -Unique).Count
        rows = $rows; batch_idx = @($batchIdx.ToArray()); batch_i = -1; batch_count = $batchIdx.Count; last_idx = $lastIdx
        nozzles = $nozzles; pick_mode = $pickMode
        held = @{}; strokes = @{}; stroke_count = 0; feeder_cfg = $feederCfg; reject_g = $rejectG; lamp_off = ""; blow_until_ms = $null
        drop_mm = $(if (($toReject -or $heldCarry.Count -gt 0) -and $null -ne $chk.summary.reject -and $null -ne $chk.summary.reject.drop_depth_mm) { [double]$chk.summary.reject.drop_depth_mm } else { $null })
        blow_enabled = [bool]$cycle.blow.enabled; blow_ms = [int]$cycle.blow.ms; dwell_pick_ms = [int]$cycle.dwell.pick_ms; dwell_place_ms = [int]$cycle.dwell.place_ms
        pl = @{}; attempts = @{}; counts = @{ rejected = 0; lost = 0; removed = 0; uncertain = 0 }; released = (New-Object System.Collections.ArrayList)
        ledger = $true; active_base_ms = 0.0; resumed = $false; profile0 = (Get-RunProfile)
        job_name = [string]$plan.job.name; job_sha256 = [string]$plan.job.sha256; fid_source = [string]$plan.fiducials.source
        ops = (New-Object System.Collections.ArrayList); op_i = 0; op_seq = 0
        current = @{ ref = ""; nozzle = 0; feeder = 0; op = "" }
        r_open = @{}; r_busy = @{}; r_base = $rBase
        pause_each = [bool]$plan.settings.pause_each; pause_req = $false; pause_reason = 'operator'; part_check = [string]$plan.settings.part_check
        started_ms = $now; started_wall_ms = (Get-RunWallMs); ended_ms = $null; paused_total_ms = 0.0; paused_since_ms = $null
        timers = @{ move_ms = 0.0; z_ms = 0.0; r_ms = 0.0 }
        warnings = @($warnings.ToArray()); beliefs = $beliefs
        limit0 = $lim0; end_pending = $null; hold_since_ms = $null
        presence = [bool]$cycle.console_presence_pause; presence_from_ms = $now; console_silent_ms = $null
        hover_mm = [double]$cycle.hover_mm.mm; bite_mm = [double]$cycle.pick_bite_mm.mm; press_mm = [double]$cycle.place_press_mm.mm
        r_base_ms = [double]$cycle.r_timing.base_ms; r_ms_per_deg = [double]$cycle.r_timing.ms_per_deg; z_ppm = [double]$headCfg.z_pulses_per_mm
        tmark_move = $null; tmark_z = $null; place_start_ms = $null
    }

    # A RECOVERY carries the old run's books over (step 21): the ledger (what is placed, what was picked for how many tries), the counts, the
    # parts released, the nozzles still holding a part, the R turns not yet undone and the time already worked. What the new table recomputes
    # is everything that depends on the world NOW (positions, depths, the data files' hashes are the old run's: a recovery refuses a file
    # that changed, Get-RunFilesProblem).
    if ($isResume) {
        $r.started_wall_ms = [long]$old.started_wall_ms
        $r.active_base_ms = [double](Get-RunActiveMs $old)
        $r.resumed = $true
        if ($null -ne $old.pl) { foreach ($k in @($old.pl.Keys)) { $r.pl[[int]$k] = [string]$old.pl[$k] } }
        if ($null -ne $old.attempts) { foreach ($k in @($old.attempts.Keys)) { $r.attempts[[int]$k] = [int]$old.attempts[$k] } }
        if ($null -ne $old.counts) { foreach ($k in @($old.counts.Keys)) { $r.counts[[string]$k] = [int]$old.counts[$k] } }
        if ($null -ne $old.released) { foreach ($e in @($old.released)) { if ($null -ne $e) { [void]$r.released.Add($e) } } }
        if ($null -ne $old.timers) { $r.timers = @{ move_ms = [double]$old.timers.move_ms; z_ms = [double]$old.timers.z_ms; r_ms = [double]$old.timers.r_ms } }
        if ([string]$old.datum_id -ne "") { $r.datum_id = [string]$old.datum_id; $r.datum_source = [string]$old.datum_source }
        if ($null -ne $old.files0) { $r.files0 = @{ feeders = [string]$old.files0.feeders; cycle = [string]$old.files0.cycle; calibration = [string]$old.files0.calibration } }
        # A held entry keeps its 'at' and drops its leg timing: the new table carries the part to the reject station, and a second stop on the way
        # judges it by 'at' alone (no timing: Test-RunLegReached answers 'may be over the pad'), the direction that never puts a second part on a pad.
        foreach ($k in @($old.held.Keys)) {
            $h = $old.held[$k]
            $r.held[[int]$k] = @{ ref = [string]$h.ref; feeder = [int]$h.feeder; state = [string]$h.state; idx = $(if ($null -ne $h.idx) { [int]$h.idx } else { -1 }); at = $(if ($null -ne $h.at -and [string]$h.at -ne "") { [string]$h.at } else { 'carry' }) }
        }
        if ($null -ne $old.r_open) {
            foreach ($k in @($old.r_open.Keys)) {
                if ([int]$old.r_open[$k] -ne 0) { $r.r_open[[int]$k] = [int]$old.r_open[$k] }
            }
        }
        # The run's zero for each plan nozzle's R. A run the stop ended in THIS session (it has a start time and its zeros) keeps its own: the
        # server's count of the R steps it has sent is cumulative and only Move-NozzleR moves it, so a nozzle turned by hand while the run stood
        # shows as a count that is not zero + r_open, and the watch below refuses the recovery (r_changed) instead of the new table adopting the
        # turn as its zero. A run loaded from a checkpoint (a restart: the count starts again at 0 and the old zeros mean nothing) takes the
        # count NOW less what the run left turned: a turn made by hand while the server was down cannot be seen, which is the same open-loop
        # residual as at a start.
        # ⚠ Residuals, restated: the single-channel E-stop needs a person; no EDM; no guard interlock; no controller- or drive-enforced travel limit
        # (a limit report is the gantry board's word and nothing enforces it); racking undetected; the vendor boards acknowledge nothing; the effect of
        # 106r on a Z lift is unproven.
        $sameSession = ($null -ne $old.started_ms -and $null -ne $old.r_base)
        foreach ($nz in $nozzles) {
            $have = 0
            if ($null -ne $machineState.r_steps -and $machineState.r_steps.ContainsKey("r_$nz")) { $have = [int]$machineState.r_steps["r_$nz"] }
            $open = 0
            if ($r.r_open.ContainsKey([int]$nz)) { $open = [int]$r.r_open[[int]$nz] }
            if ($sameSession -and $old.r_base.ContainsKey([int]$nz)) { $r.r_base[[int]$nz] = [int]$old.r_base[[int]$nz] }
            else { $r.r_base[[int]$nz] = $have - $open }
        }
        # The limit baseline of a recovery is the count of limit reports when the CURRENT datum was set, not the count now: a Reset re-homes the
        # gantry and sets a new datum from the home switches, which forgives what was reported before it (homing itself can raise a report), and
        # nothing after it. A limit the gantry board reported between that datum and the resume refuses the recovery (limit_token), as it
        # refuses a resume. Without a datum record (a datum set by a route that does not record it) the count now stands, as before.
        if ($null -ne $script:datumLimitTokens) { $r.limit0 = [Math]::Min([long]$lim0, [long]$script:datumLimitTokens) }
        $r.done = @(Get-RunLedgerIdx $r 'placed').Count
        $r.done_idx = $old.done_idx
        $newLast = -1
        for ($bi = $batchIdx.Count - 1; $bi -ge 0 -and $newLast -lt 0; $bi--) {
            $pend = @(Get-RunPendingIdx $r @($batchIdx[$bi]))
            if ($pend.Count -gt 0) { $newLast = [int]$pend[$pend.Count - 1] }
        }
        $r.last_idx = $newLast
        $r.ops = (New-RunPreludeOps $r)
        # What a recovery adds to the warnings, in words of the run's own figures. The part counts are beliefs (nothing senses a part).
        $pendingCount = [int]$r.total - [int]$r.done
        [void]$warnings.Add(@{ code = 'resumed_after_stop'; args = @{ placed = [int]$r.done; pending = $pendingCount; carry = (Format-RunList $heldCarry); turned = (Format-RunList @($r.r_open.Keys)); lost = [int]$r.counts.lost; uncertain = [int]$r.counts.uncertain } })
        $r.warnings = @($warnings.ToArray())
        # The recovery's watch, asked before anything is installed: a datum of another frame (the run's positions are in the old one), a head or
        # gantry board that restarted, a limit, an R turned by hand, a vacuum no longer believed open under a part the run holds.
        $wp = Get-RunWatchProblem $r
        if ($null -ne $wp) { return (New-RunRefusal ([string]$wp.code) ([string]$wp.text) $chk) }
    }

    # The files, before anything is set: a run that cannot write its plan and its checkpoint does not start. A recovery does not rewrite the
    # plan (it is the plan the run was started with, and its hash is in the checkpoint).
    $planOk = $false
    if ($isResume) { $planOk = $true }
    else {
        try {
            $path = ""
            if ($null -ne $runPlanFile) { $path = [string]$runPlanFile }
            if ($path -ne "") {
                Write-JsonAtomic $path ([ordered]@{ version = 1; run_uid = $uid; plan_sha256 = $planSha; saved_at = (Get-RunWallIso); plan = $plan }) -Backup
                $planOk = $true
            }
        } catch { $planOk = $false }
    }
    if (-not $planOk -or -not (Save-RunState $r)) {
        return (New-RunRefusal 'run_files_unavailable' "run-plan.json or run-state.json could not be written, so the run was not started. Nothing was sent")
    }
    $script:run = $r
    $script:runActive = $true
    $kind = 'route_test'
    if ([string]$plan.mode -ceq 'production') { $kind = 'production' }
    $codes = @()
    foreach ($w in @($r.warnings)) { $codes += [string]$w.code }
    if ($isResume) {
        $pre = @($r.ops.ToArray() | Where-Object { [string]$_.k -ceq 'vacuum_off' }).Count
        Write-Journal "run.resumed" ("Run " + $uid + " was taken up again after a " + [string]$old.state + " (stop recovery): " + [int]$r.done + " of " + [int]$r.total + " placements are placed and are not repeated, " + $pre + " held part(s) will be carried to the reject station first.") @{
            run_uid = $uid; done = [int]$r.done; total = [int]$r.total; mode = [string]$r.mode; recovered = $true; from = [string]$old.state
            carry = @($heldCarry); turned = @(@($r.r_open.Keys) | ForEach-Object { [int]$_ } | Sort-Object); counts = (Get-RunCounts $r)
            datum_id = [string]$r.datum_id; warnings = @($codes)
        } "machine"
        Update-RunBlock
        return @{ ok = $true; code = ""; text = ""; check = $chk; status = (Get-RunStatus) }
    }
    Write-Journal "run.start" ("Run " + $uid + " started in " + [string]$plan.mode + " mode: " + $r.total + " placements in " + $r.batch_count + " batches.") @{
        run_uid = $uid; kind = $kind; mode = [string]$plan.mode; job_name = [string]$plan.job.name; job_sha256 = [string]$plan.job.sha256
        plan_sha256 = $planSha; started_ms = [long]$r.started_wall_ms; placements = [int]$r.total; batches = [int]$r.batch_count
        settings = @{ batch = [int]$plan.settings.batch; pause_each = [bool]$plan.settings.pause_each; part_check = [string]$plan.settings.part_check; console_presence_pause = [bool]$r.presence }
        datum_id = [string]$r.datum_id; datum_source = [string]$r.datum_source
        files = @{ feeders_sha256 = [string]$files0.feeders; cycle_sha256 = [string]$files0.cycle; calibration_sha256 = [string]$files0.calibration }
        warnings = @($codes)
    } "machine"
    Update-RunBlock
    return @{ ok = $true; code = ""; text = ""; check = $chk; status = (Get-RunStatus) }
}

# A resume (or a pause withdrawn) ends a pause for the console not being heard: its why is cleared, and the run's presence reference
# is the moment of the resume, so the console has the full 10 s to be heard again before the run is paused a second time. Memory only.
function Clear-RunPauseWhy($r) {
    if ([string]$r.why.code -ceq 'console_lost') { $r.why = @{ code = ""; msg = "" } }
    # The reason of a pause that is over is the default again (a status must not say a running run has a console_lost pause behind it).
    $r.pause_reason = 'operator'
    $r.console_silent_ms = $null
    $r.presence_from_ms = [double](Get-MonoMs)
}

# Asks for a pause: honoured at the next boundary (after a placement's pick, and after its place), not at once. A run that is running
# becomes 'pausing'; one that is pausing or paused is left as it is. Sends nothing. Returns @{ ok; code; text; status }.
function Request-Pause([string]$reason = 'operator') {
    $r = $script:run
    if ($null -eq $r -or -not (Test-RunStateActive ([string]$r.state))) { return (New-RunRefusal 'run_not_active' "There is no run to pause") }
    if ([string]$r.state -ceq 'paused') { return @{ ok = $true; code = ""; text = ""; status = (Get-RunStatus) } }
    # A pause already asked for because the console was not heard keeps its reason: the operator's press adds nothing to it.
    if ([string]$r.state -ceq 'pausing' -and [string]$r.pause_reason -ceq 'console_lost') { return @{ ok = $true; code = ""; text = ""; status = (Get-RunStatus) } }
    $r.pause_req = $true
    $r.pause_reason = $reason
    # A pause for the console not being heard is the run's why while it lasts (cleared by a resume): the page words it by its code.
    if ($reason -ceq 'console_lost') {
        $silentS = 0
        if ($null -ne $r.console_silent_ms) { $silentS = [int][Math]::Round([double]$r.console_silent_ms / 1000.0) }
        $r.why = @{ code = 'console_lost'; msg = ("The console was not heard for " + $silentS + " s (a status poll is expected at least every " + [int]((Get-RunExecLimits).console_lost_ms / 1000.0) + " s while a run is running), so the run is paused. Nothing was stopped.") }
    }
    if ([string]$r.state -ceq 'running') { $r.state = 'pausing' }
    Update-RunBlock
    return @{ ok = $true; code = ""; text = ""; status = (Get-RunStatus) }
}

# Resumes a PAUSED run: the preflight again (Get-RunPreflightProblem) and the watch (Get-RunWatchProblem: a datum of another frame, a
# board that restarted, a LIMIT the gantry board reported since the run started - including while it was paused -, and a plan nozzle
# whose R was turned by anything but the run), then the next op. A run that is only 'pausing' goes back to running (the pause is
# withdrawn). A run a stop ended, or one the server restarted under, is taken up by Resume-StoppedRun (step 21: the stop recovery, which
# undoes r_open, carries a held part to the reject station and never repeats a placement that was placed). A refusal leaves the run paused
# and sends nothing; the operator puts the machine back, or abandons the run. The next op is an absolute move, issued from wherever the gantry stands, so a resume repeats no move.
# Nothing is forgiven: the baseline of the limit count (limit0) is the figure read at the START and is never moved by a resume, because
# a limit report means an axis reached an end switch, no controller or drive enforces a travel limit, and after one the ZMC's counted
# position and the datum are not to be trusted - while the resume issues an absolute move from those counters.
# ⚠ Residuals, unchanged: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or drive-enforced
# travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
function Resume-Run {
    $r = $script:run
    if ($null -eq $r) { return (New-RunRefusal 'run_not_active' "There is no run to resume") }
    $st = [string]$r.state
    if ($st -ceq 'running') { return @{ ok = $true; code = ""; text = ""; status = (Get-RunStatus) } }
    if ($st -ceq 'pausing') {
        $r.pause_req = $false
        $r.state = 'running'
        Clear-RunPauseWhy $r
        Update-RunBlock
        return @{ ok = $true; code = ""; text = ""; status = (Get-RunStatus) }
    }
    # A run a stop or a restart ENDED is taken up again by a stop recovery (step 21): a new table over the same plan and the same books.
    if ($st -ceq 'stopped' -or $st -ceq 'interrupted') { return (Resume-StoppedRun $r) }
    if ($st -cne 'paused') { return (New-RunRefusal 'run_not_resumable' "Only a paused, stopped or interrupted run can be resumed") }
    $pf = Get-RunPreflightProblem $r.nozzles ([bool]$r.pick_mode)
    if ($null -ne $pf) { return (New-RunRefusal ([string]$pf.code) ([string]$pf.text)) }
    $w = Get-RunWatchProblem $r
    if ($null -ne $w) { return (New-RunRefusal ([string]$w.code) ([string]$w.text)) }
    $fp = Get-RunFilesProblem $r
    if ($null -ne $fp) { return (New-RunRefusal ([string]$fp.code) ([string]$fp.text)) }
    $now = [double](Get-MonoMs)
    if ($null -ne $r.paused_since_ms) { $r.paused_total_ms = [double]$r.paused_total_ms + ($now - [double]$r.paused_since_ms) }
    $r.paused_since_ms = $null
    $r.state = 'running'
    $r.pause_req = $false
    Clear-RunPauseWhy $r
    [void](Save-RunState $r)
    Write-Journal "run.resumed" ("Run " + [string]$r.uid + " resumed after " + [int]$r.done + " of " + [int]$r.total + " placements.") @{
        run_uid = [string]$r.uid; done = [int]$r.done; total = [int]$r.total; mode = [string]$r.mode
    } "machine"
    Update-RunBlock
    return @{ ok = $true; code = ""; text = ""; status = (Get-RunStatus) }
}

# The plan a run was started with, read back from run-plan.json: @{ ok; plan; why }. It must be the plan of THIS run (run_uid) and pair with
# the checkpoint (plan_sha256: the two files carry the same hash). Reads the file; sends nothing and writes nothing. Never throws.
function Read-RunSavedPlan($r) {
    $res = @{ ok = $false; plan = $null; why = "" }
    try {
        $path = ""
        if ($null -ne $runPlanFile) { $path = [string]$runPlanFile }
        if ($path -eq "" -or -not (Test-Path -LiteralPath $path)) { $res.why = "run-plan.json is not there"; return $res }
        $rd = Read-DataFile $path "run-plan.json"
        if ([string]$rd.problem -ne "" -or $null -eq $rd.data) { $res.why = ("run-plan.json could not be read: " + [string]$rd.problem); return $res }
        $d = $rd.data
        if ([string]$d.run_uid -cne [string]$r.uid) { $res.why = ("run-plan.json is the plan of run " + [string]$d.run_uid + ", not of run " + [string]$r.uid); return $res }
        if ([string]$r.plan_sha256 -ne "" -and [string]$d.plan_sha256 -cne [string]$r.plan_sha256) { $res.why = "run-plan.json and run-state.json do not pair (their plan_sha256 differ)"; return $res }
        if ($null -eq $d.plan -or -not (Test-RunObject $d.plan)) { $res.why = "run-plan.json holds no plan"; return $res }
        $res.ok = $true
        $res.plan = $d.plan
        return $res
    } catch {
        $res.why = (($_.Exception.Message -replace '\s+', ' ').Trim())
        return $res
    }
}

# The STOP RECOVERY (plan step 21): takes up a run that a stop or a server restart ended, so that no placement is dropped and none is repeated.
# What it relies on is the run's LEDGER (the checkpoint's placed / releasing ranges, attempts, counts, released): a placement is pending until
# its vacuum-off frame was commanded at the place depth; a stop before that leaves it 'held' and it goes back to pending (the part is carried
# to the reject station and another is picked); after it the placement is 'placed', UNVERIFIED (nothing senses a part), and is never repeated.
# In order, and a refusal at any step sends nothing and changes nothing but the facts it records:
#   1. the run must be resumable (Test-RunResumable: a checkpoint that carries the ledger, a mode this build runs) and its plan file must
#      read back and pair with the checkpoint (run_plan_unreadable);
#   2. the three data files must be the ones the run started from (run_files_changed);
#   3. a placement whose vacuum-off was in flight when the server died ('releasing') is counted placed and unverified, and a held part whose
#      vacuum is no longer believed open (a head reset let it go, or someone closed it) is settled as lost, or as placed and unverified when
#      the nozzle was at the place point (Resolve-RunHeldReleased);
#   4. Start-RunCore checks the plan again over the same facts as a start (with the reject station required when a part is still held:
#      held_no_reject), refuses a plan nozzle that is open and not the run's own (nozzle_holds_part), runs the preflight (armed, drives
#      enabled, a datum, nozzles homed, the head board heard) and the watch (a datum of another frame, a restarted board, a limit, R), builds
#      the new table over the same books, and its prelude: undo the R turns, carry the held parts to the reject station;
#   5. the run is 'running' again with run.resumed in the journal; the tick issues the prelude's first op.
# The operator brings the machine back first: a stop disarms, forgets the datum and leaves the nozzles where they are, so the way is the
# vendor's reset (the head reset homes the lifts, ARM, the datum from the home switches). The datum is then the same frame (both from the home
# switches) and the run's positions stand.
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no controller-
# or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so the ledger is a record of
# commands and every part count is a belief; the effect of 106r on a Z lift is unproven. Not a safety function.
function Resume-StoppedRun($r) {
    if (Test-RunActive) { return (New-RunRefusal 'run_active' "A run is already in progress") }
    if (-not (Test-RunResumable $r)) {
        $why = "Only a stopped or interrupted run whose checkpoint keeps the placement ledger can be taken up again"
        if ([bool]$r.unreadable) { $why = "The checkpoint of this run could not be read when the server started, so what it placed is not known. Abandon it" }
        elseif ($null -ne $r.ledger -and -not [bool]$r.ledger) { $why = "This run's checkpoint was written by a build that did not keep the placement ledger, so what it placed cannot be told. Abandon it" }
        return (New-RunRefusal 'run_not_resumable' $why)
    }
    if ($null -ne $r.end_pending) {
        $was = [string]$r.end_pending
        $r.end_pending = $null
        Complete-RunEnd $r $was
    }
    $sp = Read-RunSavedPlan $r
    if (-not [bool]$sp.ok) { return (New-RunRefusal 'run_plan_unreadable' ("The plan this run was started with cannot be read back: " + [string]$sp.why + ". Abandon the run")) }
    $fp = Get-RunFilesProblem $r
    if ($null -ne $fp) { return (New-RunRefusal ([string]$fp.code) ([string]$fp.text)) }
    # What became of the parts while the run stood (facts, so recorded before any refusal that may follow).
    [void](Resolve-RunReleasing $r)
    if ($null -ne $r.held) {
        foreach ($hk in @($r.held.Keys | Sort-Object { [int]$_ })) {
            if (-not (Test-RunVacuumBelievedOpen ([int]$hk))) { [void](Resolve-RunHeldReleased $r ([int]$hk) 'closed') }
        }
    }
    return (Start-RunCore $sp.plan $null $r)
}

# The operator says the nozzles are empty (plan step 21): the parts a stopped or interrupted run held were taken off by hand. Each nozzle on the
# run's held list is settled as 'removed' - its placement goes back to pending and the part is counted removed - except a placement whose
# vacuum-off was in flight ('releasing'), which nobody can settle and which is counted placed and unverified (Resolve-RunHeldReleased).
# It RECORDS what the operator did and SENDS NOTHING: no vacuum is closed here (the head reset does that, and the pick-mode start refuses a
# plan nozzle whose vacuum is still believed open until it has). Only a run a stop or a restart ended can be told so; a run that is running or
# paused expects its part. Returns @{ ok; code; text; settled (the nozzles); status }.
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no controller-
# or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing and no sensor reads a nozzle, so
# this is the operator's word and nothing the machine checked; the effect of 106r on a Z lift is unproven.
function Set-RunNozzlesEmpty {
    $r = $script:run
    if ($null -eq $r) { return @{ ok = $true; code = ""; text = ""; settled = @(); status = $null } }
    $st = [string]$r.state
    if ($st -cne 'stopped' -and $st -cne 'interrupted') {
        $res = New-RunRefusal 'run_not_resumable' "Only a run that a stop or a restart ended can be told its nozzles are empty: a running or paused run expects its part"
        $res.settled = @()
        return $res
    }
    $settled = @()
    if ($null -ne $r.held) {
        foreach ($hk in @($r.held.Keys | Sort-Object { [int]$_ })) {
            if ($null -ne (Resolve-RunHeldReleased $r ([int]$hk) 'hand')) { $settled += [int]$hk }
        }
    }
    Update-RunBlock
    return @{ ok = $true; code = ""; text = ""; settled = @($settled); status = (Get-RunStatus) }
}

# Ends a run the operator does not mean to finish: a paused run, or one a stop or a restart ended. It is 'cancelled', which is the
# state the store's run table has for it (a stopped run is otherwise left open there). Sends nothing and moves nothing; nozzles
# turned and not turned back stay in r_open. Returns @{ ok; code; text; status }.
function Abandon-Run {
    $r = $script:run
    if ($null -eq $r) { return (New-RunRefusal 'run_not_active' "There is no run to abandon") }
    $st = [string]$r.state
    if ($st -cne 'paused' -and $st -cne 'stopped' -and $st -cne 'interrupted') { return (New-RunRefusal 'run_not_active' "Only a paused, stopped or interrupted run can be abandoned") }
    # A stop's own end (the event the next tick would have written) is written first, so that the run has both ends in the journal.
    if ($null -ne $r.end_pending) {
        $was = [string]$r.end_pending
        $r.end_pending = $null
        Complete-RunEnd $r $was
    }
    $r.state = 'cancelled'
    $r.why = @{ code = 'abandoned'; msg = "The operator abandoned the run" }
    $r.ended_ms = [double](Get-MonoMs)
    $r.pause_req = $false
    $r.end_pending = $null
    $script:runActive = $false
    Complete-RunEnd $r 'cancelled'
    return @{ ok = $true; code = ""; text = ""; status = (Get-RunStatus) }
}

# --- after a restart ----------------------------------------------------------------------------------------------------------------

# Loads run-state.json at server start. It STARTS NOTHING and sends nothing: a run that was running, pausing or paused when the server
# went down is loaded as 'interrupted' (its checkpoint is written back so, once, and run.end is recorded as an event) and is not
# resumed - the gantry may not be where it was, the datum is gone, and R may be turned (r_open). A run that had ended is loaded as it
# ended, for the status. A file that is there and cannot be read is loaded as an interrupted run of no uid (state_unreadable,
# `unreadable`), and it is NOT overwritten at load: its bytes are also kept under a name of their own (Save-UnreadableDataCopy:
# run-state.json.unreadable-<12 hex of its sha256>, once), because the file is rewritten later - by the abandon the operator must make
# before another run can start (run_state_unreadable), and by every checkpoint of that run - and run-state.json.bak holds one
# generation only. Whether a nozzle was left turned is then UNKNOWN, and the next run says so (r_unknown). It is journalled as
# config.file_unreadable. Never throws.
function Initialize-RunState {
    try {
        $path = ""
        if ($null -ne $runStateFile) { $path = [string]$runStateFile }
        if ($path -eq "" -or -not (Test-Path -LiteralPath $path)) { return }
        $rd = Read-DataFile $path "run-state.json"
        if ($rd.problem -ne "" -or $null -eq $rd.data) {
            $kept = ""
            if ($null -ne ${function:Save-UnreadableDataCopy}) { $kept = [string](Save-UnreadableDataCopy $path) }
            $script:run = @{
                unreadable = $true; unreadable_copy = $kept
                uid = ""; mode = ""; state = 'interrupted'; why = @{ code = 'state_unreadable'; msg = [string]$rd.problem }; total = 0; done = 0; done_idx = $null
                batch_i = -1; batch_count = 0; op_seq = 0; current = @{ ref = ""; nozzle = 0; feeder = 0; op = "" }; r_open = @{}; pause_each = $false; pause_req = $false
                part_check = "off"; plan_sha256 = ""; datum_id = ""; started_wall_ms = 0; started_ms = $null; ended_ms = $null; paused_total_ms = 0.0; paused_since_ms = $null
                timers = @{ move_ms = 0.0; z_ms = 0.0; r_ms = 0.0 }; warnings = @(); beliefs = [ordered]@{}; nozzles = @(); r_busy = @{}
            }
            try {
                Write-Journal "config.file_unreadable" ("run-state.json: " + [string]$rd.problem + ". A run of unknown identity is loaded as interrupted, whether a nozzle was left turned is not known, and no run starts until it is abandoned." + $(if ($kept -ne "") { " Its bytes are kept as " + (Split-Path -Leaf $kept) + "." } else { " Its bytes could not be copied aside." })) @{ file = "run-state.json"; load = [string]$rd.problem; copy = $(if ($kept -ne "") { Split-Path -Leaf $kept } else { "" }) }
            } catch { }
            return
        }
        $d = $rd.data
        $open = @{}
        if ($null -ne $d.r_open) { foreach ($pp in $d.r_open.PSObject.Properties) { $open[[int]$pp.Name] = [int]$pp.Value } }
        # The nozzles the run held a part on when the server went down (a checkpoint of an older build has none). Whether any is still held
        # is not known after a restart: the vacuum is a belief the restart has lost, so the status says what the checkpoint recorded and a
        # pick-mode start is refused over those nozzles (nozzle_holds_part) until their vacuum has been closed.
        $heldLoaded = @{}
        foreach ($hh in @($d.held)) {
            if ($null -eq $hh -or $null -eq $hh.nozzle) { continue }
            $hix = -1
            if ($null -ne $hh.idx) { $hix = [int]$hh.idx }
            $hat = 'carry'
            if ($null -ne $hh.at -and [string]$hh.at -ne "") { $hat = [string]$hh.at }
            $heldLoaded[[int]$hh.nozzle] = @{ ref = [string]$hh.ref; feeder = [int]$hh.feeder; state = [string]$hh.state; idx = $hix; at = $hat }
            # The head board keeps its outputs when this PC restarts, so a vacuum the checkpoint says was told to open, and was not told to close
            # since, is believed OPEN again: the server's own belief of each valve starts at 'closed' and would otherwise let a pick run start
            # over a part that the restart made the server forget (Get-RunPickStartView reads it). A belief, set in memory: nothing is sent and
            # nothing is read from the board. A head reset or a vacuum-off (00<n>q) moves it back. ⚠ Residuals, restated: single-channel E-stop that
            # needs a person; no EDM; no guard interlock; no controller- or drive-enforced travel limit; racking undetected; the vendor boards
            # acknowledge nothing, so this is not a reading of a part, and the effect of 106r on a Z lift is unproven.
            try { if ($null -ne $machineState -and $null -ne $machineState.valves -and [int]$hh.nozzle -ge 1) { $machineState.valves["v_" + [int]$hh.nozzle] = $true } } catch { }
        }
        $warn = @()
        foreach ($c in @($d.warnings)) { if ($null -ne $c) { $warn += ,@{ code = [string]$c; args = $null } } }
        $cur = @{ ref = ""; nozzle = 0; feeder = 0; op = "" }
        if ($null -ne $d.current) { $cur = @{ ref = [string]$d.current.ref; nozzle = [int]$d.current.nozzle; feeder = [int]$d.current.feeder; op = [string]$d.current.op } }
        $tm = @{ move_ms = 0.0; z_ms = 0.0; r_ms = 0.0 }
        if ($null -ne $d.timers) { $tm = @{ move_ms = [double]$d.timers.move_ms; z_ms = [double]$d.timers.z_ms; r_ms = [double]$d.timers.r_ms } }
        $was = [string]$d.state
        # The placement ledger (step 21): what was placed, what was only held, how many times each part was tried, the counts and the parts a
        # recovery settled. A checkpoint of an older build has none of it, and is then NOT resumable (ledger false): what it placed cannot be told.
        $plLoaded = @{}
        foreach ($ix in @(ConvertFrom-RunRanges ([string]$d.placed))) { $plLoaded[[int]$ix] = 'placed' }
        foreach ($ix in @(ConvertFrom-RunRanges ([string]$d.releasing))) { $plLoaded[[int]$ix] = 'releasing' }
        foreach ($hk in @($heldLoaded.Keys)) { $hx = [int]$heldLoaded[$hk].idx; if ($hx -ge 0 -and -not $plLoaded.ContainsKey($hx)) { $plLoaded[$hx] = 'held' } }
        $attLoaded = @{}
        if ($null -ne $d.attempts) { foreach ($pp in $d.attempts.PSObject.Properties) { $attLoaded[[int]$pp.Name] = [int]$pp.Value } }
        $cntLoaded = @{ rejected = 0; lost = 0; removed = 0; uncertain = 0 }
        if ($null -ne $d.counts) { foreach ($ck in @($cntLoaded.Keys)) { if ($null -ne $d.counts.PSObject.Properties[$ck]) { $cntLoaded[$ck] = [int]$d.counts.$ck } } }
        $relLoaded = New-Object System.Collections.ArrayList
        foreach ($e in @($d.released)) {
            if ($null -eq $e -or $null -eq $e.nozzle) { continue }
            [void]$relLoaded.Add(@{ nozzle = [int]$e.nozzle; ref = [string]$e.ref; feeder = [int]$e.feeder; idx = $(if ($null -ne $e.idx) { [int]$e.idx } else { -1 }); how = [string]$e.how; outcome = [string]$e.outcome })
        }
        $files0Loaded = $null
        if ($null -ne $d.files0) { $files0Loaded = @{ feeders = [string]$d.files0.feeders; cycle = [string]$d.files0.cycle; calibration = [string]$d.files0.calibration } }
        $activeLoaded = 0.0
        if ($null -ne $d.active_ms) { $activeLoaded = [double]$d.active_ms }
        $r = @{
            uid = [string]$d.uid; mode = [string]$d.mode; state = $was; why = @{ code = [string]$d.why.code; msg = [string]$d.why.msg }
            total = [int]$d.total; done = [int]$d.done; done_idx = $d.done_idx; batch_i = ([int]$d.batch - 1); batch_count = [int]$d.batches; op_seq = [int]$d.ops_issued
            current = $cur; r_open = $open; held = $heldLoaded; pause_each = [bool]$d.pause_each; pause_req = $false; part_check = [string]$d.part_check
            plan_sha256 = [string]$d.plan_sha256; datum_id = [string]$d.datum_id; datum_source = [string]$d.datum_source; started_wall_ms = [long]$d.started_ms; started_ms = $null; ended_ms = $null
            paused_total_ms = 0.0; paused_since_ms = $null; timers = $tm; warnings = @($warn); beliefs = [ordered]@{}; nozzles = @(); r_busy = @{}
            ledger = [bool]$d.ledger; pl = $plLoaded; attempts = $attLoaded; counts = $cntLoaded; released = $relLoaded; files0 = $files0Loaded; active_base_ms = $activeLoaded
        }
        $script:run = $r
        if (Test-RunStateActive $was) {
            $r.state = 'interrupted'
            $r.why = @{ code = 'server_restarted'; msg = ("The server restarted while the run was " + $was + ". Nothing was resumed: the gantry, the datum and R are not as they were.") }
            Complete-RunEnd $r 'interrupted'
        }
    } catch {
        try { $script:run = $null } catch { }
    }
}
