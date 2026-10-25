# Offline test of the startup checklist (setup stages, step 1): Get-SetupStatus, Get-SetupStatusAnswer and the route GET /api/setup/status
# in webui-server.ps1. It takes the server's REAL functions (scripts/lib/load_server.ps1), runs them against a temporary folder that holds
# the files they read, and runs the route clause and the homing-wait branch of the server with fake requests. It moves nothing, opens no
# socket, sends no UDP and no ZMC command, and writes nothing outside its own temporary folder (the production counters and the log are
# written only by the server's own Add-ProductionRecord, into that folder).
#
# What it proves:
#   (A) the shape: 21 stages in the order of docs/SETUP-STATUS.md, each with id, group, title, state, detail and action; the five states
#       and the five groups only; no duplicate id; the summary counts add up to the stage count; every title is Persian;
#   (B) an empty machine (no files, nothing set): no stage is done, and each stage says what it is (missing, not_sensed, not_built);
#   (C) every state is reached by a rule, and each rule fires on its own case: done, partial, missing, not_sensed, not_built. The head Z
#       stage is never done (B2); test placement is never partial (I8);
#   (D) the seed is never measured (a seed-only nozzle file leaves nozzle_offsets and nozzle_focus undone), and neither is a calibrated
#       nozzle whose offsets came from the factory file (D-a);
#   (E) the placeholder focus 600 is never done; a focus on an uncalibrated nozzle does not count (E-b);
#   (F) the feeders the job names are the ones counted, or all 80 when it names none;
#   (G) the run counts come from production-counters.json (the counts since its zeroing), through the server's own Add-ProductionRecord;
#       a route test is partial, never done, and a log of posted records is partial, never done (F3);
#   (M) the dry run is DONE only from a complete line of air-runs.jsonl (the air-run ledger, D3): no ledger is partial when posted route tests
#       exist and missing otherwise; a line that is torn, not an air run, or not complete is not counted; an unreadable ledger is not done;
#       the server's own dry-run check is the ledger alone (the counters' route tests never make it done);
#   (H) an unreadable calibration file is refused, not replaced: the file is byte for byte as it was, and its stages are not done;
#   (I) the route is read-only: the files of the temporary folder are unchanged (hash of each) and $machineState is unchanged, for the
#       route clause, the homing-wait branch and the function itself; the checklist creates no file when none exists (I11c);
#   (I4) the feeder depth is never done (B6: it comes from the believed head height): partial for 0 < depth <= 50 mm (0.5, 12.5, 50), missing
#       for the others (-5, 0, 51, none), and at its ceiling for a feeder record held in memory, which the file loader would refuse (50
#       partial; 50.5 and 51 missing): the stage's own input path, not the loader (F4);
#   (I5b) the board origin's detail says the origin is the one saved in the job file, and that a new origin taken on the page shows only after a
#       job save (F5): a changed page origin with no save is still reported as the saved one, with that sentence;
#   (I5) the vacuum detail says the server does not read the sensor; the air-pressure detail says the server does not read it;
#   (I6) every control an action names (in «») is a label the page shows (webui/index.html);
#   (I7) no English in any title, detail or action of the scenarios, except the units and the labels the page itself uses (mm, px, CAD,
#       Home, CSV, and the single axis letters); the file names a detail may show are on the page, except production-counters.json (F6);
#   (I8) test placement is never done and never partial, whatever the count;
#   (I10) the board origin is done only against the datum in force now; partial when the datum differs or is not recorded; an origin
#       with no components is loaded and reads as done when its datum matches;
#   (I11) the zero-determinant rule for the camera matrices (|det| at least 1.0), and the checklist creates no file;
#   (J) the route is served during a run (the busy allowlist lets it through, in any case, and a paused run too) and during a homing or
#       other wait (Test-StopRequested answers it, and still refuses a state-changing request such as /api/jog as busy);
#   (K) the route is a read in the queue's terms (a GET that a STOP does not supersede), and the route clause is in the main loop once;
#   (L) the checklist does not read production-log.jsonl (no function it runs refers to $prodLogFile; a locked-out log with 20 000
#       records does not change its answer), and it answers in under one second with that log present;
#   (T) zero theta (production-cycle plan step 4): missing with no phase, partial with some, and never done, even with every fitted nozzle's
#       phase recorded and every other stage done; a phase counts only as a finite number within 360, on a fitted nozzle;
#   (O) tripwires: no ZMC command, no UDP frame, no gantry move and no datum set was made by any scenario (each sender counts its calls).
#
# WARNING None of this is a safety function, and a green run is not a machine check. The checklist states what the files and the server's
# memory say; a "done" says a record exists, not that the machine is in that state. The standing residuals are unchanged: the E-stop is
# single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces
# a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing,
# so a Z height and a vacuum are beliefs; air pressure and vacuum are not sensed; and the effect of 106r on a Z lift is unproven.
#
#   pwsh -NoProfile -File scripts/test_setup_status.ps1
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

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource -Root $Root
# Every function of webui-server.ps1 and cycle.ps1 (defining them does no I/O), then the top-level values the checklist reads.
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
. ([scriptblock]::Create((Get-ServerAssignText $srv @('headCfg', 'gantryCfg', 'homingCfg', 'cycleFeederCount', 'testPlacementMaxParts', 'gaugeUnits', 'gaugeValueMin', 'gaugeValueMax'))))

# --- the stand-ins the server would have at run time: the journal (recorded, not written), the sentinel (nothing pending), the listener
# (nothing waiting), and the run (none unless a case sets one). Defined after the dot-source so they replace the server's own.
$script:journal = New-Object System.Collections.ArrayList
function Write-Journal([string]$kind, [string]$msg = "", $data = $null, [string]$subj = "") { [void]$script:journal.Add(@{ kind = $kind; msg = $msg; data = $data }) }
function Write-JournalOutsideRequest([string]$path, $body) { }
# The second stop door's check: nothing pending, unless a section (J) case turns the real check on (it then carries out the STOP that the
# test's stop flag holds, through the same tripwire as every stop, and the case counts it).
$script:useRealSentinel = $false
$script:realSentinel = ${function:Invoke-SentinelStopIfRequested}
function Invoke-SentinelStopIfRequested { if ($script:useRealSentinel) { return (& $script:realSentinel) }; return $false }
$script:listener = [pscustomobject]@{ IsListening = $false }
$script:busyWhat = 'homing'
$script:run = $null

# --- tripwires (O): every sender and every stop path is replaced by a counter. The checklist and the routes and waits tested here must
# call none of them. Defined after the dot-source, as the stand-ins above are.
$script:tripCount = 0
$script:tripNames = New-Object System.Collections.ArrayList
function Zmc-Exec { $script:tripCount++; [void]$script:tripNames.Add('Zmc-Exec') }
function Send-Head-Udp { $script:tripCount++; [void]$script:tripNames.Add('Send-Head-Udp') }
function Send-Gantry-Udp { $script:tripCount++; [void]$script:tripNames.Add('Send-Gantry-Udp') }
function Send-VacuumFrame { $script:tripCount++; [void]$script:tripNames.Add('Send-VacuumFrame') }
function Send-StopFrame { $script:tripCount++; [void]$script:tripNames.Add('Send-StopFrame') }
function Send-StopRapid { $script:tripCount++; [void]$script:tripNames.Add('Send-StopRapid') }
function Send-StopBoardFrames { $script:tripCount++; [void]$script:tripNames.Add('Send-StopBoardFrames') }
function Start-GantryMoveTo { $script:tripCount++; [void]$script:tripNames.Add('Start-GantryMoveTo') }
function Set-Datum { $script:tripCount++; [void]$script:tripNames.Add('Set-Datum') }
# A STOP is a tripwire, except in a section (J) case that expects one: there it is counted in $script:stopCalls and not as a trip.
$script:stopScenario = $false
$script:stopCalls = 0
function Invoke-SoftwareStop { if ($script:stopScenario) { $script:stopCalls++; return }; $script:tripCount++; [void]$script:tripNames.Add('Invoke-SoftwareStop') }
# The counter file's reader is counted, so a case can show that the checklist's read did or did not happen. The real reader still runs.
$script:realRunCounts = ${function:Read-SetupRunCounts}
$script:runCountReads = 0
function Read-SetupRunCounts { $script:runCountReads++; return (& $script:realRunCounts) }

Add-Type -TypeDefinition @"
public class SetupFakeResponse {
    public long ContentLength64;
    public string ContentType;
    public System.IO.MemoryStream OutputStream = new System.IO.MemoryStream();
    public void AddHeader(string name, string value) { }
    public void Close() { }
}
"@

# --- the temporary folder the files live in, and the server's file paths pointed at it ---
$dir = Join-Path ([System.IO.Path]::GetTempPath()) ("setuptest-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $dir | Out-Null
$calibFile = Join-Path $dir "nozzle-calibration.json"
$feedersFile = Join-Path $dir "feeders.json"
$gaugesFile = Join-Path $dir "gauges.json"
$cycleFile = Join-Path $dir "cycle.json"
$jobFile = Join-Path $dir "job.json"
$prodLogFile = Join-Path $dir "production-log.jsonl"
$prodCountFile = Join-Path $dir "production-counters.json"
$airRunsFile = Join-Path $dir "air-runs.jsonl"
$stateFile = Join-Path $dir "machine-state.json"
$testPlacementFile = Join-Path $dir "test-placement.json"
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Clear-TestDir { Get-ChildItem -LiteralPath $dir -Force | Remove-Item -Recurse -Force }
function Write-TestFile([string]$path, [string]$text) { [System.IO.File]::WriteAllText($path, $text, $utf8) }
function Write-TestJson([string]$path, $obj) { Write-TestFile $path (($obj | ConvertTo-Json -Depth 12)) }
function Get-TestBytesText([string]$path) { return [System.IO.File]::ReadAllText($path, $utf8) }
# The folder's fingerprint: each file's content hash AND its last write time, so a file rewritten with the same bytes still changes it (a
# read-only check must catch a route that writes the same text back, not only one that changes it).
function Get-TreeHash {
    $h = [ordered]@{}
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Recurse -File -Force | Sort-Object FullName)) {
        $h[$f.FullName.Substring($dir.Length)] = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash + '@' + [string]$f.LastWriteTimeUtc.Ticks
    }
    return ($h | ConvertTo-Json -Compress)
}
# Self-check of the fingerprint: the same bytes written again change it (after a pause, so a coarse file clock would show the write too), and
# removing the probe brings the folder back to the fingerprint it had before the probe was written.
$probeSameBytes = Join-Path $dir "probe-same-bytes.txt"
$treeBaseline = Get-TreeHash
Write-TestFile $probeSameBytes "same"
$probeBefore = Get-TreeHash
Start-Sleep -Milliseconds 1100
Write-TestFile $probeSameBytes "same"
$probeAfter = Get-TreeHash
Remove-Item -LiteralPath $probeSameBytes -Force
Check ($probeBefore -cne $probeAfter -and (Get-TreeHash) -ceq $treeBaseline) "(tree hash) a file rewritten with the same bytes changes the folder's fingerprint, so a read-only check sees a write-back too, and removing it restores the fingerprint"

# The machine's in-memory state as the server holds it, small: only what the checklist reads plus what the other routes touch.
# $datumId is the id Set-Datum gives the datum in force (null when none is set).
function Set-TestMachineState([bool]$datumSet, [string]$datumSource, [bool]$zHomed, $zUnhomed, $vacuumOn, [string]$datumId = $null) {
    $valves = @{}
    for ($n = 1; $n -le 12; $n++) { $valves["v_$n"] = $false }
    foreach ($n in @($vacuumOn)) { if ($n) { $valves["v_$n"] = $true } }
    $script:machineState = [hashtable]::Synchronized(@{
        armed = $false; datum_set = $datumSet; datum_source = $datumSource; datum_id = $datumId; datum_at = $null
        z_homed = $zHomed; z_unhomed = @($zUnhomed); valves = $valves; last = "test"
        x = 0.0; y = 0.0; homing_active = $false
    })
}

# A nozzle record in the file's own shape (Read-CalibFile reads it, Test-SetupNozzleMeasured and Test-SetupFocusReal judge it).
function New-TestNozzle([int]$n, [bool]$calibrated, [string]$source, $focus, [double]$ox, [double]$oy, $wobble) {
    return [ordered]@{ id = $n; letter = [string][char](64 + $n); calibrated = $calibrated; offset_x_mm = $ox; offset_y_mm = $oy
        offset_source = $source; focus_z_steps = $focus; wobble_um = $wobble; tip_type = "unknown"; certified_0201 = $false; last_cal = $null }
}
$seedSource = "factory file 贴片机运行参数.txt L12-14 - read, NOT measured"
function New-TestCalibration([hashtable]$nozzles, [bool]$withTopLink) {
    $noz = [ordered]@{}
    foreach ($k in ($nozzles.Keys | Sort-Object)) { $noz["$k"] = $nozzles[$k] }
    $d = [ordered]@{ offset_frame = "nozzle_1"; bottom_camera_center = [ordered]@{ x_mm = 210.0; y_mm = 55.0; set_by_operator = $false }; nozzles = $noz; last_updated = "2026-10-24T00:00:00Z" }
    if ($withTopLink) { $d.top_link = [ordered]@{ x_mm = 12.5; y_mm = -3.25; source = "imprint, test" } }
    return $d
}
# A calibration where nozzles 1..$measured are measured (imprint source, calibrated true, focus 350, wobble 20) and the rest are seed.
function New-MeasuredCalibration([int]$measured, [bool]$withTopLink) {
    $h = @{}
    for ($n = 1; $n -le 12; $n++) {
        if ($n -le $measured) { $h[$n] = (New-TestNozzle $n $true "bottom camera, test" 350 ([double](($n - 1) * 22)) 0.1 20.0) }
        else { $h[$n] = (New-TestNozzle $n $false $seedSource 600 ([double](($n - 1) * 22)) 0.0 $null) }
    }
    return (New-TestCalibration $h $withTopLink)
}

# Feeders 1..$taught with x, y and depth, the first $pneumatic of them pneumatic, the rest unknown. The default depth is 12.5 mm.
function New-TestFeeders([int]$taught, [int]$pneumatic, $depth = 12.5) {
    $f = [ordered]@{}
    for ($n = 1; $n -le $taught; $n++) {
        $kind = "unknown"; if ($n -le $pneumatic) { $kind = "pneumatic" }
        $f["$n"] = [ordered]@{ x_mm = [double](10 + $n); y_mm = [double](20 + $n); pick_depth_mm = $depth; depth_source = "test"; kind = $kind }
    }
    return [ordered]@{ version = 1; feeders = $f }
}

# Feeders with exactly the numbers given (for a job that names some of them), the first $pneumatic of those pneumatic, the rest unknown.
function New-TestFeederSet([int[]]$nums, [int]$pneumatic, $depth = 12.5) {
    $f = [ordered]@{}
    $i = 0
    foreach ($n in $nums) {
        $i++
        $kind = "unknown"; if ($i -le $pneumatic) { $kind = "pneumatic" }
        $f["$n"] = [ordered]@{ x_mm = [double](10 + $n); y_mm = [double](20 + $n); pick_depth_mm = $depth; depth_source = "test"; kind = $kind }
    }
    return [ordered]@{ version = 1; feeders = $f }
}

function New-TestCycle([bool]$air, [bool]$reject, [bool]$production) {
    return [ordered]@{ version = 1; first_run_done = [ordered]@{ air = $air; pick_to_reject = $reject; production = $production } }
}

# job.json as the page saves it. The origin carries the datum id it was taken against ($datumId; null for none).
function New-TestJob([bool]$withOrigin, [int]$fiducials, [int[]]$feeders, [string]$datumId = $null) {
    $origin = $null
    if ($withOrigin) { $origin = [ordered]@{ x = 100.5; y = 200.25; datum_id = $datumId } }
    $marks = @()
    for ($i = 0; $i -lt 2; $i++) {
        if ($i -lt $fiducials) { $marks += [ordered]@{ x = [double](5 + $i); y = [double](6 + $i); ref = "M" + ($i + 1) } } else { $marks += $null }
    }
    $comps = @()
    if ($null -ne $feeders -and $feeders.Count -gt 0) {
        $k = 0
        foreach ($f in $feeders) { $k++; $comps += [ordered]@{ ref = "R$k"; pkg = "0603"; x = 1.0; y = 2.0; rot = 0; side = "top"; feeder = $f; nozzle = 1 } }
    } else {
        $comps += [ordered]@{ ref = "R1"; pkg = "0603"; x = 1.0; y = 2.0; rot = 0; side = "top"; skip = $false; feeder = 0; nozzle = 1 }
    }
    return [ordered]@{ saved_at = "2026-10-24T00:00:00Z"; name = "test board"; board_origin = $origin; flip_x = $false; flip_y = $true
        panel = [ordered]@{ cols = 1; rows = 1; pitch_x = 0; pitch_y = 0; skip = @() }
        fiducials = [ordered]@{ mode = "panel"; tol_mm = 0.3; marks = $marks }; components = $comps }
}

# A job with an origin and no components (the page saves this after a board origin is taken and before a CSV is loaded).
function New-TestOriginOnlyJob([string]$datumId = $null) {
    return [ordered]@{ saved_at = "2026-10-24T00:00:00Z"; name = "origin only"; board_origin = [ordered]@{ x = 100.5; y = 200.25; datum_id = $datumId }
        flip_x = $false; flip_y = $true; fiducials = [ordered]@{ mode = "panel"; tol_mm = 0.3; marks = @($null, $null) }; components = @() }
}

# Writes the production LOG (production-log.jsonl): $prod production records, $route route tests, $air air runs. The checklist does NOT read
# it (section L); this is for the size of the log only.
function Write-TestProdLog([int]$prod, [int]$route, [int]$air) {
    $lines = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $prod; $i++) { [void]$lines.Add((@{ kind = "production"; mode = "production"; run_uid = "p$i"; boards = 1; placements = 4 } | ConvertTo-Json -Compress)) }
    for ($i = 0; $i -lt $route; $i++) { [void]$lines.Add((@{ kind = "route_test"; mode = "pick_to_reject"; run_uid = "r$i"; boards = 1; placements = 2 } | ConvertTo-Json -Compress)) }
    for ($i = 0; $i -lt $air; $i++) { [void]$lines.Add((@{ kind = "route_test"; mode = "air"; run_uid = "a$i"; boards = 1; placements = 0 } | ConvertTo-Json -Compress)) }
    if ($lines.Count -eq 0) { return }
    [System.IO.File]::WriteAllText($prodLogFile, (($lines -join "`n") + "`n"), $utf8)
}

# The air-run ledger (air-runs.jsonl): $complete lines of a complete air run (the shape the executor writes), then $torn lines cut short, and
# nothing at all when both are zero. A line that is not an air run, or not complete, is written by the callers that need one (section M).
function Write-TestLedger([int]$complete, [int]$torn = 0) {
    $lines = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $complete; $i++) {
        $rec = [ordered]@{ version = 1; run_uid = "led$i"; mode = 'air'; outcome = 'complete'; started_at = '2026-10-24T00:00:00.0000000Z'
            ended_at = '2026-10-24T00:01:00.0000000Z'; resumed = $false; plan = [ordered]@{ placements = 2; placed = 2; boards = 1; batches = 1; nozzles = 2 } }
        [void]$lines.Add(($rec | ConvertTo-Json -Compress -Depth 4))
    }
    for ($i = 0; $i -lt $torn; $i++) { [void]$lines.Add('{"version":1,"run_uid":"torn') }
    if ($lines.Count -eq 0) { if (Test-Path -LiteralPath $airRunsFile) { Remove-Item -LiteralPath $airRunsFile -Force }; return }
    [System.IO.File]::WriteAllText($airRunsFile, (($lines -join "`n") + "`n"), $utf8)
}

# One completed run, written through the server's own writer (Add-ProductionRecord: the log line and the counter file). Returns its result.
function Add-TestRun([string]$kind, [string]$mode, [int]$boards, [int]$placements) {
    $uid = "u" + [guid]::NewGuid().ToString("N").Substring(0, 8)
    return (Add-ProductionRecord @{ kind = $kind; mode = $mode; run_uid = $uid; boards = $boards; placements = $placements })
}

# The machine's gantry and camera values as the server holds them: the defaults from the server text, with the camera matrices set or not.
function Set-TestCameras([bool]$top, [bool]$bottom) {
    $gantryCfg.cam_xx = $null; $gantryCfg.cam_xy = $null; $gantryCfg.cam_yx = $null; $gantryCfg.cam_yy = $null
    $gantryCfg.bcam_xx = $null; $gantryCfg.bcam_xy = $null; $gantryCfg.bcam_yx = $null; $gantryCfg.bcam_yy = $null
    if ($top) { $gantryCfg.cam_xx = 1.0; $gantryCfg.cam_xy = 0.0; $gantryCfg.cam_yx = 0.0; $gantryCfg.cam_yy = 1.0 }
    if ($bottom) { $gantryCfg.bcam_xx = 1.0; $gantryCfg.bcam_xy = 0.0; $gantryCfg.bcam_yx = 0.0; $gantryCfg.bcam_yy = 1.0 }
}

# Stages by id, from a list.
function Get-StageMap($stages) {
    $m = @{}
    foreach ($s in @($stages)) { $m[[string]$s.id] = $s }
    return $m
}

$expectedIds = @('datum', 'head_z', 'air_pressure', 'vacuum', 'top_cal', 'bottom_cal', 'top_link', 'nozzle_offsets', 'nozzle_focus',
    'nozzle_runout', 'nozzle_theta', 'feeders_taught', 'feeder_depth', 'feeder_kind', 'feeder_pitch', 'feeder_window', 'board_origin',
    'fiducials', 'dry_run', 'test_placement', 'first_run')
$groupOf = @{ datum = 'start'; head_z = 'start'; air_pressure = 'start'; vacuum = 'start'; top_cal = 'start'; bottom_cal = 'start';
    top_link = 'nozzle'; nozzle_offsets = 'nozzle'; nozzle_focus = 'nozzle'; nozzle_runout = 'nozzle'; nozzle_theta = 'nozzle';
    feeders_taught = 'feeder'; feeder_depth = 'feeder'; feeder_kind = 'feeder'; feeder_pitch = 'feeder'; feeder_window = 'feeder';
    board_origin = 'board'; fiducials = 'board'; dry_run = 'run'; test_placement = 'run'; first_run = 'run' }
$allStates = @('done', 'partial', 'missing', 'not_sensed', 'not_built')

# Every scenario's stage map is kept, so the test can say which state each rule reached, and every stage row is kept for the text checks (I6, I7).
$seenStates = @{}
$allStageRows = New-Object System.Collections.ArrayList
function Record-Seen($map) {
    foreach ($k in $map.Keys) {
        if (-not $seenStates.ContainsKey($k)) { $seenStates[$k] = @{} }
        $seenStates[$k][[string]$map[$k].state] = $true
        [void]$allStageRows.Add($map[$k])
    }
}

# ======================================================================================================================
# (B) an empty machine: no files, nothing set
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
Set-TestCameras $false $false
$headCfg.nozzle_count = 8
$homingCfg.method = "none"
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Record-Seen $m

Check ($stages.Count -eq 21) "(A) 21 stages (got $($stages.Count))"
$order = @($stages | ForEach-Object { [string]$_.id })
Check (($order -join ',') -eq ($expectedIds -join ',')) "(A) the stages are in the order of docs/SETUP-STATUS.md"
$shapeOk = $true
foreach ($s in $stages) {
    foreach ($k in @('id', 'group', 'title', 'state', 'detail', 'action')) { if (-not $s.Contains($k)) { $shapeOk = $false } }
    if ($allStates -notcontains [string]$s.state) { $shapeOk = $false }
    if ([string]$s.group -ne $groupOf[[string]$s.id]) { $shapeOk = $false }
    if ([string]$s.title -eq "" -or [string]$s.detail -eq "") { $shapeOk = $false }
}
Check $shapeOk "(A) every stage has id, group, title, state, detail and action; the state and the group are one of the allowed names; title and detail are text"
Check (@($order | Select-Object -Unique).Count -eq 21) "(A) no duplicate id"
$titleFa = $true
foreach ($s in $stages) { if ([string]$s.title -notmatch '[؀-ۿ]') { $titleFa = $false } }
Check $titleFa "(A) every title is Persian"

Check (@($stages | Where-Object { $_.state -eq 'done' }).Count -eq 0) "(B) an empty machine: no stage is done"
Check ($m.datum.state -eq 'missing' -and $m.datum.action -eq "«⟲ ریست» را بزنید؛ گانتری با سنسورهای Home خودش روی مبدأ می‌رود. اگر سنسورها هنوز بررسی نشده‌اند، اول «بررسی سنسورها» را بزنید.") "(B) datum is missing, with the page's own control names as the next step"
Check ($m.head_z.state -eq 'missing' -and $m.top_cal.state -eq 'missing' -and $m.bottom_cal.state -eq 'missing' -and $m.top_link.state -eq 'missing') "(B) head Z, both cameras and the imprint are missing"
Check ($m.top_link.action -match 'مرحلهٔ «۱\) جای نازل ۱ با رد فشار»' -and $m.top_cal.action -match 'اجرای کالیبراسیون صفحه') "(B) the imprint and top-camera actions name the page's steps"
Check ($m.nozzle_offsets.state -eq 'missing' -and $m.nozzle_focus.state -eq 'missing' -and $m.nozzle_focus.detail -match '۶۰۰') "(B) no calibration file: offsets and focus missing, and the focus detail names the placeholder 600"
Check ($m.feeders_taught.state -eq 'missing' -and $m.feeders_taught.detail -match '۰ از ۸۰') "(B) no feeder file: feeders taught is missing, counted against all 80"
Check ($m.board_origin.state -eq 'missing' -and $m.board_origin.action -match 'فایل CSV برد را در زبانهٔ «📐 برد و چیدمان» بارگذاری کنید') "(B) no job: board origin is missing with the CSV action"
Check ($m.fiducials.state -eq 'missing' -and $m.fiducials.detail -match '^اختیاری') "(B) no job: fiducials is missing and says it is optional"
Check ($m.dry_run.state -eq 'missing' -and $m.test_placement.state -eq 'missing' -and $m.first_run.state -eq 'missing') "(B) no counters and no first run: dry run missing, test placement missing, first run missing"
Check ($m.air_pressure.state -eq 'not_sensed' -and $m.vacuum.state -eq 'not_sensed') "(B) air pressure and vacuum are not sensed"
Check ($m.nozzle_theta.state -eq 'missing' -and $m.feeder_pitch.state -eq 'missing' -and $m.feeder_window.state -eq 'missing') "(B) zero theta is missing (no phase recorded), feeder window is missing (no check recorded), and feeder pitch is missing: no pitch test is recorded on an empty machine"
Check ($m.nozzle_runout.state -eq 'partial' -and $m.nozzle_runout.detail -match 'جدول کالیبراسیون') "(B) the runout test is partial, and its detail says the result is kept in the calibration file and not judged here"
Check ($m.air_pressure.detail -eq "سرور حسگر فشار هوا را نمی‌خواند؛ فشار را روی منبع با دست بخوانید. هیچ خوانش دستی ثبت نشده است." -and $m.vacuum.detail.StartsWith("حسگر خلأ نازل‌ها: سرور این حسگر را نمی‌خواند؛ وجود خلأ فقط فرمان است، نه خوانش.")) "(I5) the air and vacuum details say the server does not read the sensor (no claim about the wiring)"
Check ($m.vacuum.detail -match 'هیچ خلأی فرمان داده نشده') "(I5) with no vacuum commanded the vacuum detail says so as a belief"
Check ($m.nozzle_theta.detail -eq "۰ از ۸ نازل زاویهٔ زیرو ثبت‌شده دارند، از آزمون لنگی ۴ نقطه‌ای (جهت انحراف نوک از محور چرخش در R = ۰، در فریم تصویر دوربین). به چرخش‌ها اعمال نمی‌شود، با محور R سنجیده نشده، و علامتش روی دستگاه تأیید نشده است. چرخش‌ها هنوز از صفر شروع می‌شوند، پس این مرحله «انجام شد» نمی‌شود." -and $m.nozzle_theta.action -eq "در زبانهٔ «🔬 کالیبره نازل»، برای هر نازل جداگانه: «کالیبره» را بزنید، آزمون لنگی ۴ نقطه‌ای را اجرا کنید، نوک را با جوگ وسط تصویر بیاورید و با «💾 تایید و ذخیره کالیبراسیون» ذخیره کنید. ذخیرهٔ نازل ۲ تا ۸ فقط آفست همان نازل را از موقعیت فعلی گانتری می‌نویسد. ذخیرهٔ نازل ۱ مرکز دوربین پایین را جابه‌جا می‌کند و هیچ آفستی ثبت نمی‌کند." -and $m.feeder_pitch.detail -match 'آزمون گام نوار را گذرانده‌اند' -and $m.feeder_pitch.detail -notmatch 'هنوز ساخته نشده' -and $m.feeder_window.detail -match 'هنوز بررسی نشده') "(B) the zero-theta detail and action are the ones the step gives; the feeder details are the ones the spec gives"
Check ($m.test_placement.state -eq 'missing' -and $m.test_placement.detail -match 'کاری ذخیره نشده است' -and $m.test_placement.action -match '«📐 برد و چیدمان»') "(I8) with no job saved, test placement is missing, says so, and names the board page to save one"

$sum = Get-SetupSummary $stages
Check ($sum.total -eq 21 -and ($sum.done + $sum.partial + $sum.missing + $sum.not_sensed + $sum.not_built) -eq 21 -and $sum.not_sensed -eq 2 -and $sum.done -eq 0) "(A) the summary counts add up: 21 stages, 2 not sensed, none done on an empty machine"

# (I11c) the checklist creates no file: the empty folder is still empty after it has run, and so after the answer too
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
$null = @(Get-SetupStatus)
$null = Get-SetupStatusAnswer
$made = @(Get-ChildItem -LiteralPath $dir -Force)
Check ($made.Count -eq 0) "(I11) with no file in the folder, the checklist and its answer create none (feeders.json, calibration, cycle, job and counters all stay absent) (got $($made.Count))"

# ======================================================================================================================
# (C) the full set: every stage that can be done, is done (B1, B2 and I8 hold here too)
Clear-TestDir
Set-TestMachineState $true "switch_home" $true @() @() "d-full"
Set-TestCameras $true $true
$homingCfg.method = "switch"
Write-TestJson $calibFile (New-MeasuredCalibration 8 $true)
Write-TestJson $feedersFile (New-TestFeeders 80 80)
Write-TestJson $cycleFile (New-TestCycle $true $true $true)
Write-TestJson $jobFile (New-TestJob $true 2 @() "d-full")
[void](Add-TestRun 'route_test' 'pick_to_reject' 1 2)
[void](Add-TestRun 'production' 'production' 1 4)
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Record-Seen $m
Check ($m.datum.state -eq 'done') "(C) datum set on the home sensors with method switch is done"
Check ($m.head_z.state -eq 'partial' -and $m.head_z.action -ne "" -and $m.head_z.detail -match 'باور') "(B2) head Z is never done: with every fitted nozzle known it is partial, its action is given, and the detail says it is a belief"
Check ($m.top_cal.state -eq 'done' -and $m.bottom_cal.state -eq 'done') "(C) both camera scales are done when all four entries are set"
Check ($m.top_link.state -eq 'done') "(C) the top link is done with numeric x and y"
Check ($m.nozzle_offsets.state -eq 'done' -and $m.nozzle_offsets.detail -match '^۸ از ۸ نازل') "(C) offsets are done for the fitted nozzles, and the detail reads n of 8"
Check ($m.nozzle_focus.state -eq 'done') "(C) focus is done when every calibrated nozzle has a measured depth"
Check ($m.nozzle_runout.state -eq 'partial') "(C) runout stays partial by rule"
Check ($m.feeders_taught.state -eq 'done' -and $m.feeder_kind.state -eq 'done') "(C) all 80 feeders taught and all pneumatic are done"
Check ($m.feeder_depth.state -eq 'partial' -and $m.feeder_depth.detail -match 'از خوانش هد') "(B6) all 80 feeders have a depth, and the depth is still partial, never done: it comes from the believed head height"
Check ($m.board_origin.state -eq 'done' -and $m.fiducials.state -eq 'done') "(I10) the board origin, taken against the datum in force, and two fiducials are done"
Check ($m.dry_run.state -eq 'partial') "(F3) a route test in the counters makes the dry run partial, never done: no complete air run is in the ledger"
Check ($m.test_placement.state -eq 'missing' -and $m.test_placement.detail -match '^۱ اجرای تولید') "(I8) a production run counted makes no difference to test placement: missing (no measurement), the detail gives the count"
Check ($m.first_run.state -eq 'done') "(C) first runs of all three modes make first run done"
Check ($m.air_pressure.state -eq 'not_sensed' -and $m.vacuum.state -eq 'not_sensed') "(C) the two sensors that are not wired stay not sensed, even on a full machine"
$sum = Get-SetupSummary $stages
Check ($sum.done -eq 11 -and $sum.partial -eq 4 -and $sum.missing -eq 4 -and $sum.not_built -eq 0 -and $sum.not_sensed -eq 2) "(C) full machine counts: 11 done, 4 partial (head Z, runout, feeder depth and dry run: no ledger line, so partial), 0 not built (none is left: the window is a check now), 4 missing (zero theta: no phase recorded; feeder window: no check recorded; feeder pitch: no pitch test recorded; test placement: no measurement yet), 2 not sensed (got done $($sum.done), partial $($sum.partial), missing $($sum.missing), not built $($sum.not_built), not sensed $($sum.not_sensed))"

# (C2) the checklist reads a measurement written for the saved job, through the same file the route writes: every part within the limits is
# done; a part outside them is partial and the detail names it; a measurement of an earlier job is partial, even when its points still match.
$tpJob = Get-TestPlacementJobRows
$tpPart = @($tpJob.rows)[0]
Write-TestJson $testPlacementFile ([ordered]@{ version = 1; at = '2026-10-24T10:00:00Z'; job_sha256 = $tpJob.sha; job_parts = @($tpJob.rows).Count
    limits = [ordered]@{ xy_mm = 0.1; rot_deg = 0.5 }; measured = @([ordered]@{ ref = $tpPart.ref; x = $tpPart.x; y = $tpPart.y; rot = $null }) })
$mTp = Get-StageMap (Get-SetupStatus)
Check ($mTp.test_placement.state -eq 'done') "(C2) a measurement of every part, within the limits, for the saved job: test placement is done"
Write-TestJson $testPlacementFile ([ordered]@{ version = 1; at = '2026-10-24T10:00:00Z'; job_sha256 = $tpJob.sha; job_parts = @($tpJob.rows).Count
    limits = [ordered]@{ xy_mm = 0.1; rot_deg = 0.5 }; measured = @([ordered]@{ ref = $tpPart.ref; x = ($tpPart.x + 0.5); y = $tpPart.y; rot = $null }) })
$mTp = Get-StageMap (Get-SetupStatus)
Check ($mTp.test_placement.state -eq 'partial' -and $mTp.test_placement.detail -match 'خارج از حد') "(C2) a part 0.5 mm out of a 0.1 mm limit: partial, and the detail says it is out of its limit"
Write-TestJson $testPlacementFile ([ordered]@{ version = 1; at = '2026-10-24T10:00:00Z'; job_sha256 = ('0' * 64); job_parts = @($tpJob.rows).Count
    limits = [ordered]@{ xy_mm = 0.1; rot_deg = 0.5 }; measured = @([ordered]@{ ref = $tpPart.ref; x = $tpPart.x; y = $tpPart.y; rot = $null }) })
$mTp = Get-StageMap (Get-SetupStatus)
Check ($mTp.test_placement.state -eq 'partial' -and $mTp.test_placement.detail -match 'تغییر کرده') "(C2) a measurement of an earlier job: partial, even with its points in the limits, and the detail says the job changed"
Remove-Item -LiteralPath $testPlacementFile -Force

# ======================================================================================================================
# (T) the zero-theta phase (production-cycle plan step 4): missing when no fitted nozzle has a runout phase, partial when some do, and never done,
# even when every fitted nozzle has one and every other stage is done. A phase counts only as a finite number within 360, on a fitted nozzle
# (1 to 8 here; nozzle 9 is in the file but is not fitted). The B3 axis angle (wobble_phase_deg) is another quantity: it never counts, and a file
# that holds only B3 angles is missing, with a detail that says they are not counted.
Clear-TestDir
$homingCfg.method = "switch"
Set-TestMachineState $true "switch_home" $true @() @() "d-theta"
Set-TestCameras $true $true
$headCfg.nozzle_count = 8
$calT = New-MeasuredCalibration 8 $true
$calT.nozzles["2"]["wobble_phase_deg"] = 33.0
Write-TestJson $calibFile $calT
$m = Get-StageMap (Get-SetupStatus)
Record-Seen $m
Check ($m.nozzle_theta.state -eq 'missing' -and $m.nozzle_theta.detail.StartsWith("۰ از ۸ نازل") -and $m.nozzle_theta.detail -match '۱ نازل مقدار فاز از' -and $m.nozzle_theta.detail -match 'شمرده نمی') "(T) a B3 angle alone (wobble_phase_deg on nozzle 2) does not count: zero theta is missing, the detail counts 0 of 8 and says the one B3 angle is not counted"
$calT = New-MeasuredCalibration 8 $true
Write-TestJson $calibFile $calT
$m = Get-StageMap (Get-SetupStatus)
Check ($m.nozzle_theta.state -eq 'missing' -and $m.nozzle_theta.detail.StartsWith("۰ از ۸ نازل") -and $m.nozzle_theta.detail -notmatch 'B3') "(T) a calibration with no phase on any nozzle: zero theta is missing, the detail counts 0 of 8, and there is no B3 note"
$calT.nozzles["9"]["runout_phase_deg"] = 40.0
Write-TestJson $calibFile $calT
$m = Get-StageMap (Get-SetupStatus)
Check ($m.nozzle_theta.state -eq 'missing') "(T) a runout phase on nozzle 9, which is not fitted (8 fitted), does not count: missing"
$calT.nozzles["1"]["runout_phase_deg"] = 500.0
Write-TestJson $calibFile $calT
$m = Get-StageMap (Get-SetupStatus)
Check ($m.nozzle_theta.state -eq 'missing') "(T) a runout phase beyond 360 does not count: missing"
$calT.nozzles["1"]["runout_phase_deg"] = -170.0
$calT.nozzles["2"]["runout_phase_deg"] = $null
Write-TestJson $calibFile $calT
$m = Get-StageMap (Get-SetupStatus)
Check ($m.nozzle_theta.state -eq 'partial' -and $m.nozzle_theta.detail.StartsWith("۱ از ۸ نازل")) "(T) one nozzle with a runout phase (-170) gives partial, and the detail counts 1 of 8; a null phase on nozzle 2 does not count"
for ($n = 2; $n -le 8; $n++) { $calT.nozzles["$n"]["runout_phase_deg"] = [double](($n * 45) - 180) }
Write-TestJson $calibFile $calT
$m = Get-StageMap (Get-SetupStatus)
Record-Seen $m
Check ($m.nozzle_theta.state -eq 'partial' -and $m.nozzle_theta.state -ne 'done' -and $m.nozzle_theta.detail.StartsWith("۸ از ۸ نازل")) "(T) every fitted nozzle has a runout phase, and zero theta is still partial, never done"

# The same on a full machine, where every other stage that can be done is done: zero theta is still partial.
Clear-TestDir
Set-TestMachineState $true "switch_home" $true @() @() "d-theta-full"
Set-TestCameras $true $true
$homingCfg.method = "switch"
$calF = New-MeasuredCalibration 8 $true
for ($n = 1; $n -le 8; $n++) { $calF.nozzles["$n"]["runout_phase_deg"] = [double](($n * 45) - 180) }
Write-TestJson $calibFile $calF
Write-TestJson $feedersFile (New-TestFeeders 80 80)
Write-TestJson $cycleFile (New-TestCycle $true $true $true)
Write-TestJson $jobFile (New-TestJob $true 2 @() "d-theta-full")
[void](Add-TestRun 'route_test' 'pick_to_reject' 1 2)
[void](Add-TestRun 'production' 'production' 1 4)
$m = Get-StageMap (Get-SetupStatus)
Record-Seen $m
Check ($m.nozzle_theta.state -eq 'partial' -and $m.datum.state -eq 'done' -and $m.nozzle_offsets.state -eq 'done') "(T) on a full machine with a runout phase on all 8 fitted nozzles, zero theta is partial while the datum and the offsets are done: it is never done"

# ======================================================================================================================
# (B1) the datum: done only when set by the home sensors (exactly switch_home) with the switch method; any other source is partial, and its
# detail says how it was set in Persian. Not set is missing, whatever the method.
Clear-TestDir
$homingCfg.method = "switch"
Set-TestMachineState $true "switch_home" $false @() @()
$m = Get-StageMap (Get-SetupStatus)
Check ($m.datum.state -eq 'done') "(B1) switch_home with the switch method: done"
Set-TestMachineState $true "switch_home" $false @() @()
$homingCfg.method = "none"
$m = Get-StageMap (Get-SetupStatus)
Record-Seen $m
Check ($m.datum.state -eq 'partial' -and $m.datum.detail -match 'روش گانتری روی «سنسور Home» نیست') "(B1) switch_home with method none: partial, and the detail says the method is not the switch"
$homingCfg.method = "switch"
Set-TestMachineState $true "mark" $false @() @()
$m = Get-StageMap (Get-SetupStatus)
Record-Seen $m
Check ($m.datum.state -eq 'partial' -and $m.datum.detail -match 'از روی علامت مرجع دوربین بالا') "(B1) mark: partial, and the detail names the reference mark in Persian"
Set-TestMachineState $true "corner_manual" $false @() @()
$m = Get-StageMap (Get-SetupStatus)
Record-Seen $m
Check ($m.datum.state -eq 'partial' -and $m.datum.detail -match 'با دست تنظیم شده') "(B1) corner_manual: partial, and the detail says it was set by hand"
Set-TestMachineState $true "Switch_Home" $false @() @()
$m = Get-StageMap (Get-SetupStatus)
Check ($m.datum.state -eq 'partial') "(B1) a source that differs in case (Switch_Home) is not switch_home: partial (the match is exact)"
Set-TestMachineState $true $null $false @() @()
$m = Get-StageMap (Get-SetupStatus)
Check ($m.datum.state -eq 'partial' -and $m.datum.detail -match 'ثبت نشده') "(B1) a datum with no recorded source: partial, and the detail says the method is not recorded"
Set-TestMachineState $true "mark" $false @() @()
$homingCfg.method = "switch"
$m = Get-StageMap (Get-SetupStatus)
Check ($m.datum.state -eq 'partial') "(B1) mark with the switch method is still partial: only switch_home is done"
Set-TestMachineState $false $null $false @() @()
$m = Get-StageMap (Get-SetupStatus)
Check ($m.datum.state -eq 'missing') "(B1) no datum in this session: missing, whatever the method"

# ======================================================================================================================
# (B2) head Z: never done. Partial when some nozzles are known (however many), missing when none is, and the detail calls it a belief.
Clear-TestDir
Set-TestMachineState $false $null $true @(3, 4) @()
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Record-Seen $m
Check ($m.head_z.state -eq 'partial' -and $m.head_z.detail -match '^۶ از ۸' -and $m.head_z.detail -match 'نامشخص: ۳، ۴') "(B2) homed, with 3 and 4 not reset: partial, 6 of 8, and the detail names 3 and 4"
Check ($m.head_z.detail -match 'باور') "(B2) the detail says the height is the server's belief"
Set-TestMachineState $false $null $false @() @()
$m = Get-StageMap (Get-SetupStatus)
Check ($m.head_z.state -eq 'missing' -and $m.head_z.action -match 'ریست هد') "(B2) never homed: head Z missing, with the page's head reset as the next step"
Set-TestMachineState $false $null $true @() @()
$m = Get-StageMap (Get-SetupStatus)
Check ($m.head_z.state -eq 'partial' -and $m.head_z.detail -match 'همهٔ نازل‌ها' -and $m.head_z.detail -match 'باور') "(B2) homed with nothing unhomed: head Z is partial, not done, and says it is a belief"

# ======================================================================================================================
# (D) a seed-only nozzle file: the factory seed is never a measurement
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
Set-TestCameras $false $false
Write-TestJson $calibFile (New-MeasuredCalibration 0 $false)
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Record-Seen $m
Check ($m.nozzle_offsets.state -eq 'missing' -and $m.nozzle_offsets.detail -match '^۰ از ۸ نازل') "(D) a seed-only file: nozzle offsets missing, 0 of 8 measured"
Check ($m.nozzle_focus.state -eq 'missing') "(D) a seed-only file: focus missing (no nozzle is calibrated, and the seed is 600)"
Check ($m.top_link.state -eq 'missing') "(D) a file with no top link: the imprint is missing"

# (D-a) a calibrated nozzle whose offsets came from the factory file is not measured
$h = @{}
for ($n = 1; $n -le 8; $n++) { $h[$n] = (New-TestNozzle $n $true $seedSource 350 ([double](($n - 1) * 22)) 0.0 $null) }
Write-TestJson $calibFile (New-TestCalibration $h $true)
$m = Get-StageMap (Get-SetupStatus)
Check ($m.nozzle_offsets.state -eq 'missing' -and $m.nozzle_offsets.detail -match '^۰ از ۸ نازل') "(D-a) eight calibrated nozzles whose offsets are the factory values: offsets missing, 0 of 8 measured"
Check ($m.nozzle_focus.state -eq 'done') "(D-a) the focus is judged on its own: eight calibrated nozzles at 350 are done for focus"

# ======================================================================================================================
# (C2) partial offsets: 3 of 8 measured
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
Write-TestJson $calibFile (New-MeasuredCalibration 3 $true)
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Record-Seen $m
Check ($m.nozzle_offsets.state -eq 'partial' -and $m.nozzle_offsets.detail -match '^۳ از ۸ نازل') "(C) three measured of eight: offsets partial, the detail reads 3 of 8"
Check ($m.top_link.state -eq 'done') "(C) the top link is read from the same file"

# ======================================================================================================================
# (E) the placeholder focus 600 is never done
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
$h = @{}
for ($n = 1; $n -le 8; $n++) { $h[$n] = (New-TestNozzle $n $true "bottom camera, test" 600 ([double](($n - 1) * 22)) 0.1 $null) }
Write-TestJson $calibFile (New-TestCalibration $h $true)
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Record-Seen $m
Check ($m.nozzle_focus.state -eq 'missing' -and $m.nozzle_focus.detail -match '۶۰۰') "(E) every calibrated nozzle still at 600: focus missing, and the detail names 600"
Check ($m.nozzle_offsets.state -eq 'done') "(E) the offsets are measured here, so offsets are done while focus is not"
$h = @{}
for ($n = 1; $n -le 8; $n++) { $h[$n] = (New-TestNozzle $n $true "bottom camera, test" $(if ($n -le 4) { 350 } else { 600 }) ([double](($n - 1) * 22)) 0.1 $null) }
Write-TestJson $calibFile (New-TestCalibration $h $true)
$m = Get-StageMap (Get-SetupStatus)
Check ($m.nozzle_focus.state -eq 'partial' -and $m.nozzle_focus.detail -match '۴ از ۸ نازل') "(E) four measured and four at 600: focus partial, the detail names the 600 nozzles"
$h = @{}
for ($n = 1; $n -le 8; $n++) { $h[$n] = (New-TestNozzle $n $false "bottom camera, test" 600 ([double](($n - 1) * 22)) 0.1 $null) }
Write-TestJson $calibFile (New-TestCalibration $h $true)
$m = Get-StageMap (Get-SetupStatus)
Check ($m.nozzle_focus.state -eq 'missing' -and $m.nozzle_focus.detail -match 'هیچ نازلی کالیبره نشده') "(E) nothing calibrated: focus missing, never done for having no calibrated nozzle"

# (E-b) a focus on an uncalibrated nozzle does not count: calibrated 1..4 at 600, uncalibrated 5..8 at a real 350
$h = @{}
for ($n = 1; $n -le 8; $n++) {
    if ($n -le 4) { $h[$n] = (New-TestNozzle $n $true "bottom camera, test" 600 ([double](($n - 1) * 22)) 0.1 $null) }
    else { $h[$n] = (New-TestNozzle $n $false "bottom camera, test" 350 ([double](($n - 1) * 22)) 0.1 $null) }
}
Write-TestJson $calibFile (New-TestCalibration $h $true)
$m = Get-StageMap (Get-SetupStatus)
Check ($m.nozzle_focus.state -eq 'missing') "(E-b) a real focus on the uncalibrated nozzles does not rescue the calibrated ones at 600: focus missing"
$h = @{}
for ($n = 1; $n -le 8; $n++) {
    if ($n -le 4) { $h[$n] = (New-TestNozzle $n $true "bottom camera, test" 350 ([double](($n - 1) * 22)) 0.1 $null) }
    else { $h[$n] = (New-TestNozzle $n $false "bottom camera, test" 600 ([double](($n - 1) * 22)) 0.1 $null) }
}
Write-TestJson $calibFile (New-TestCalibration $h $true)
$m = Get-StageMap (Get-SetupStatus)
Check ($m.nozzle_focus.state -eq 'done' -and $m.nozzle_focus.detail -match '۴ از ۴') "(E-b) the four calibrated nozzles at 350 are done; the uncalibrated ones at 600 are not counted at all"

# ======================================================================================================================
# (H) a file that is there and cannot be read is refused: it is not replaced, and its stages are not done
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
Write-TestFile $calibFile "{ this is not json"
Write-TestFile $feedersFile "{ not json either"
$before = Get-TreeHash
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Record-Seen $m
$after = Get-TreeHash
Check ($before -eq $after) "(H) an unreadable calibration and feeder file are left byte for byte as they were"
Check ($m.nozzle_offsets.state -eq 'missing' -and $m.nozzle_offsets.detail -match 'خوانده نشد') "(H) an unreadable calibration file: offsets missing, and the detail says it was not read"
Check ($m.feeders_taught.state -eq 'missing' -and $m.feeders_taught.detail -match 'خوانده نشد') "(H) an unreadable feeder file: feeders missing, and the detail says it was not read"

# ======================================================================================================================
# (F) the feeders the job names are the ones counted
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
Write-TestJson $feedersFile (New-TestFeederSet @(1, 2, 4) 0)
Write-TestJson $jobFile (New-TestJob $false 0 @(3, 5))
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Record-Seen $m
Check ($m.feeders_taught.state -eq 'missing' -and $m.feeders_taught.detail -match 'فیدرهای این کار: ۰ از ۲') "(F) the job names feeders 3 and 5, neither taught here (1, 2 and 4 are): missing, counted against 2"
Write-TestJson $feedersFile (New-TestFeederSet @(3, 5) 0)
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Check ($m.feeders_taught.state -eq 'done' -and $m.feeders_taught.detail -match 'فیدرهای این کار: ۲ از ۲') "(F) feeders 3 and 5 taught and nothing else in the file: done, because only the job's two count"
Check ($m.feeder_kind.state -eq 'missing' -and $m.feeder_kind.detail -match '۰ از ۲') "(F) the kind of the job's feeders is not pneumatic here: feeder kind missing against 2"
Write-TestJson $feedersFile (New-TestFeeders 40 10)
Write-TestJson $jobFile (New-TestJob $false 0 @())
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Check ($m.feeders_taught.state -eq 'partial' -and $m.feeders_taught.detail -match '۴۰ از ۸۰') "(F) no job feeders: 40 of 80 taught makes feeders partial, counted against all 80"
Check ($m.feeder_depth.state -eq 'partial' -and $m.feeder_kind.state -eq 'partial' -and $m.feeder_kind.detail -match '۱۰ از ۸۰') "(F) 40 of 80 with a depth, 10 pneumatic: depth partial, kind partial with its count"

# (I4) the feeder depth: done only for 0 < depth <= 50 mm, for every feeder the job names (one feeder each here)
# B6: the feeder depth is never done, whatever it holds: it is recorded from the commanded head height (a belief, as head Z is). A valid depth
# is partial and says so; no valid depth is missing. The detail says the depth comes from the believed height in both cases.
foreach ($case in @(@(-5, 'missing'), @(0, 'missing'), @(0.5, 'partial'), @(12.5, 'partial'), @(50, 'partial'), @(51, 'missing'), @($null, 'missing'))) {
    Clear-TestDir
    Set-TestMachineState $false $null $false @() @()
    Write-TestJson $feedersFile (New-TestFeederSet @(1) 1 $case[0])
    Write-TestJson $jobFile (New-TestJob $false 0 @(1))
    $mm = Get-StageMap (Get-SetupStatus)
    Record-Seen $mm
    $shown = "no value"; if ($null -ne $case[0]) { $shown = [string]$case[0] + " mm" }
    Check ($mm.feeder_depth.state -eq $case[1] -and $mm.feeder_depth.state -ne 'done') "(I4, B6) a depth of $shown gives feeder depth $($case[1]), never done (got $($mm.feeder_depth.state))"
    Check ($mm.feeder_depth.detail -match 'از خوانش هد' -and $mm.feeder_depth.detail -match 'از ارتفاع باورشده') "(B6) the depth detail says it comes from the believed height, not a head reading ($shown)"
}
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
Write-TestJson $feedersFile (New-TestFeederSet @(1, 2, 3, 4) 0 33.0)
Write-TestJson $jobFile (New-TestJob $false 0 @(1, 2, 3, 4))
$mm = Get-StageMap (Get-SetupStatus)
Check ($mm.feeder_depth.state -eq 'partial' -and $mm.feeder_depth.detail -match '۴ از ۴ فیدر عمق') "(I4, B6) four feeders at 33 mm each (a depth other than the fixture default): feeder depth partial, 4 of 4 with a depth, never done"
Write-TestJson $feedersFile (New-TestFeederSet @(1, 2, 3, 4) 0 (-5))
$mm = Get-StageMap (Get-SetupStatus)
Check ($mm.feeder_depth.state -eq 'missing' -and $mm.feeder_depth.detail -match 'بدون عمق معتبر: ۱، ۲، ۳، ۴') "(I4) the same four feeders at -5 mm: missing, and the detail names all four as having no valid depth"

# (I4-b) the ceiling, with the feeder record held in memory. The file loader refuses a depth outside -50..50, so no file can carry 50.5 or 51,
# and the loop above does not test the ceiling (its 51 is refused by the loader before the stage's rule runs). Here Get-FeedersFileState
# answers from memory for these cases only (the real reader is kept and restored), so the stage's own rule alone decides: 50 is done;
# 50.5 and 51 are not. Changing the stage's ceiling to 500 fails this section.
$script:realFeedersState = ${function:Get-FeedersFileState}
$script:feedersOverride = $null
function Get-FeedersFileState { if ($null -ne $script:feedersOverride) { return $script:feedersOverride }; return (& $script:realFeedersState) }
foreach ($case in @(@(50, 'partial'), @(50.5, 'missing'), @(51, 'missing'))) {
    Clear-TestDir
    Set-TestMachineState $false $null $false @() @()
    Write-TestJson $jobFile (New-TestJob $false 0 @(1))
    $script:feedersOverride = @{ exists = $true; problem = ""; data = @{ version = 1; feeders = @{ "1" = @{ x_mm = 11.0; y_mm = 21.0; pick_depth_mm = [double]$case[0]; kind = "pneumatic" } } } }
    $mm = Get-StageMap (Get-SetupStatus)
    Record-Seen $mm
    Check ($mm.feeder_depth.state -eq $case[1]) "(I4-b) in memory, a feeder at a depth of $([string]$case[0]) mm gives feeder depth $($case[1]) at the ceiling (got $($mm.feeder_depth.state))"
}
$script:feedersOverride = $null

# ======================================================================================================================
# (P) the feeder pitch stage (plan step 2): a required feeder counts only with a passing tape pitch test, pitch_ok the boolean true.
# Missing with none passing, partial with some, done when every required feeder passes. A word 'true' does not count (the stage read
# it as a pass before the check was made a type check). Feeders 1 and 2 are required by the job.
$pitchCases = @(
    @('none passing', @{ "1" = $false; "2" = $false }, 'missing', '۰ از ۲'),
    @('both passing', @{ "1" = $true; "2" = $true }, 'done', '۲ از ۲'),
    @('one passing, one failing', @{ "1" = $true; "2" = $false }, 'partial', '۱ از ۲'),
    @('one passing, one a word', @{ "1" = $true; "2" = 'true' }, 'partial', '۱ از ۲'),
    @('one passing, one not tested', @{ "1" = $true }, 'partial', '۱ از ۲')
)
foreach ($pc in $pitchCases) {
    Clear-TestDir
    Set-TestMachineState $false $null $false @() @()
    Write-TestJson $jobFile (New-TestJob $false 0 @(1, 2))
    $feeders = @{}
    foreach ($k in $pc[1].Keys) { $feeders[$k] = @{ x_mm = 11.0; y_mm = 21.0; kind = "pneumatic"; pick_depth_mm = 12.5; depth_source = "test"; pitch_ok = $pc[1][$k] } }
    $script:feedersOverride = @{ exists = $true; problem = ""; data = @{ version = 1; feeders = $feeders } }
    $mm = Get-StageMap (Get-SetupStatus)
    Record-Seen $mm
    Check ($mm.feeder_pitch.state -eq $pc[2] -and $mm.feeder_pitch.detail -match [regex]::Escape($pc[3])) "(P) feeder pitch with $($pc[0]) is $($pc[2]) and its detail counts $($pc[3]) (got $($mm.feeder_pitch.state): $($mm.feeder_pitch.detail))"
}
$script:feedersOverride = $null

# ======================================================================================================================
# (G) the run counts come from production-counters.json: a production run is not a dry run; a route test is one; an air run that placed
# nothing is refused by the writer (Add-ProductionRecord needs at least one board and one placement), so it is not counted.
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
$r1 = Add-TestRun 'production' 'production' 1 4
$r2 = Add-TestRun 'production' 'production' 1 4
$r3 = Add-TestRun 'production' 'production' 1 4
Check ([bool]$r3.ok -and [bool]$r1.ok) "(G) three production runs written through the server's own writer"
$m = Get-StageMap (Get-SetupStatus)
Record-Seen $m
Check ($m.dry_run.state -eq 'missing' -and $m.test_placement.state -eq 'missing' -and $m.test_placement.detail -match '^۳ اجرای تولید') "(G) three production runs and nothing else: no dry run, and test placement still missing (no measurement), with 3 in its detail"
$ra = Add-TestRun 'route_test' 'air' 1 0
Check (-not [bool]$ra.ok) "(G) an air run with no placement is refused by the writer, so no counter moves (the writer's rule, as at HEAD)"
$m = Get-StageMap (Get-SetupStatus)
Check ($m.dry_run.state -eq 'missing') "(G) and so the dry run is still missing after that refused air run"
$rt = Add-TestRun 'route_test' 'pick_to_reject' 1 2
Check ([bool]$rt.ok) "(G) a pick-to-reject route test with two placements is written"
$m = Get-StageMap (Get-SetupStatus)
Check ($m.dry_run.state -eq 'partial' -and $m.dry_run.detail -match '۱ تست مسیر در شمارنده' -and $m.dry_run.detail -match 'شمرده نمی') "(F3) one route test (route_test kind) makes the dry run partial, never done, and its detail counts it and says it does not count"
Check ($m.dry_run.action -match 'شروع تست مسیر \(دوربین روی هر قطعه\)' -and $m.dry_run.action -match 'یک اجرای هوا را از «⚡ اجرای خودکار» کامل کنید؛ فقط اجراهای کامل‌شدهٔ سرور شمرده می‌شوند') "(F1, D3) the partial dry run's action names the air run that counts (the page's «⚡ اجرای خودکار»), and keeps the route test's own sentence, which says it only records a route test"
Check ($m.dry_run.state -eq 'partial' -and $m.dry_run.detail -match 'هیچ اجرای هوای کامل‌شده‌ای روی سرور ثبت نشده است') "(D3) the partial detail says no complete air run is on the server, so the route test does not make the stage done"

# (G2) the counts are the counts since the counters were zeroed: the log is kept whole, the counters are not
Write-TestJson $prodCountFile @{ route_test = @{ boards = 0; panels = 0; placements = 0 }; production = @{ boards = 0; panels = 0; placements = 0 }; since = "2026-10-24 00:00 UTC" }
$m = Get-StageMap (Get-SetupStatus)
Check ($m.dry_run.state -eq 'missing' -and $m.test_placement.detail -match '^۰ اجرای تولید') "(G2) after the counters are zeroed the checklist counts none, though the log still holds the runs"

# (G3) F3: a log of only POSTED records is partial, never done. The page posts a route test to /api/production/record with kind route_test,
# its boards and its placements (and no mode); the route's writer takes it when those counts are at least one. Three of them are written
# through the server's own writer (the log line and the counter file), and the dry run must not show done for them.
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
foreach ($k in 1..3) {
    $pr = Add-ProductionRecord @{ kind = 'route_test'; boards = 1; placements = 3; moves = 3; run_uid = "posted$k"; job = "posted test" }
    Check ([bool]$pr.ok) "(G3) a posted route test shaped as the page posts it, with counts of one or more, is accepted by the route's writer (posted $k)"
}
$logLines = @([System.IO.File]::ReadAllLines($prodLogFile, $utf8) | Where-Object { $_.Trim() -ne '' })
Check ($logLines.Count -eq 3 -and @($logLines | Where-Object { $_ -notmatch '"kind":"route_test"' }).Count -eq 0) "(G3) the log holds only the three posted route tests"
$m = Get-StageMap (Get-SetupStatus)
Record-Seen $m
Check ($m.dry_run.state -eq 'partial' -and $m.dry_run.detail -match '۳ تست مسیر در شمارنده') "(G3) a log of only posted records gives the dry run partial, with the count 3 in its detail"
Check ($m.dry_run.state -ne 'done' -and $m.dry_run.detail -match 'شمرده نمی') "(G3) it is never done, and its detail says the posted route tests do not count"

# (G4) the checklist reads the counters, not the log (rule 9): a log that holds route tests with no counter file is missing, not partial
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
Write-TestProdLog 0 2 0
$m = Get-StageMap (Get-SetupStatus)
Check ($m.dry_run.state -eq 'missing' -and -not (Test-Path -LiteralPath $prodCountFile)) "(G4) a log with two route tests and no counter file: dry run missing, because the checklist reads the counters and not the log"

# ======================================================================================================================
# (M) D3: the dry run is DONE only from a complete line of the air-run ledger (air-runs.jsonl). The counters' route tests are partial at most.
$airSentence = "یک اجرای هوا را از «⚡ اجرای خودکار» کامل کنید؛ فقط اجراهای کامل‌شدهٔ سرور شمرده می‌شوند"
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
$m = Get-StageMap (Get-SetupStatus)
Record-Seen $m
Check ($m.dry_run.state -eq 'missing' -and $m.dry_run.action -ceq $airSentence -and $m.dry_run.detail -match 'هیچ اجرای هوای کامل‌شده‌ای') "(M) no ledger and no route test: the dry run is missing, its action is the air-run sentence, and the detail says no complete air run is on the server"
Check (-not (Test-Path -LiteralPath $airRunsFile)) "(M) the checklist creates no ledger file when there is none"

# Lines that are not complete air runs are not counted: a pick-to-reject run, a stopped air run, an air run with no run id, a JSON array, a
# blank line and a line that is not JSON. With no route test in the counters, the dry run stays missing.
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
$notCounted = @(
    '{"version":1,"run_uid":"x1","mode":"pick_to_reject","outcome":"complete"}',
    '{"version":1,"run_uid":"x2","mode":"air","outcome":"stopped"}',
    '{"version":1,"run_uid":"","mode":"air","outcome":"complete"}',
    '[{"mode":"air","outcome":"complete","run_uid":"x3"}]',
    '',
    'air complete, not json'
)
[System.IO.File]::WriteAllText($airRunsFile, (($notCounted -join "`n") + "`n"), $utf8)
$m = Get-StageMap (Get-SetupStatus)
Check ($m.dry_run.state -eq 'missing') "(M) six lines that are not complete air runs (another mode, stopped, no run id, an array, blank, not JSON) are not counted: the dry run is missing"

# One complete air run, written by the server's own line builder and writer (New-AirRunLedgerLine, Add-AirRunLedgerLine): done.
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
$fakeRun = @{ uid = "rt-air-1"; mode = "air"; started_wall_ms = [long]1792800000000; total = 12; done = 12; board_n = 2; batch_count = 4; nozzles = @(1, 2, 3); resumed = $false }
$line = New-AirRunLedgerLine $fakeRun
$wr = Add-AirRunLedgerLine $line
Check ([bool]$wr.ok -and (Test-Path -LiteralPath $airRunsFile)) "(M) the server's own writer writes the completed air run's line"
$lineObj = $line | ConvertFrom-Json
Check ($lineObj.run_uid -ceq 'rt-air-1' -and $lineObj.mode -ceq 'air' -and $lineObj.outcome -ceq 'complete' -and [int]$lineObj.plan.placements -eq 12 -and [int]$lineObj.plan.boards -eq 2 -and [int]$lineObj.plan.nozzles -eq 3 -and [int]$lineObj.version -eq 1) "(M) the line carries the run id, mode air, outcome complete, the plan's counts and a version"
Check ($line -match '"started_at":"2026-10-24T00:00:00\.\d+Z"' -and $line -match '"ended_at":"\d{4}-\d\d-\d\dT[\d:.]+Z"' -and $line -match '"resumed":false') "(M) the line carries the start (from its epoch milliseconds, UTC, as text: ConvertFrom-Json would turn it into a date) and the end time, and whether the run was taken up after a stop"
$m = Get-StageMap (Get-SetupStatus)
Record-Seen $m
Check ($m.dry_run.state -eq 'done' -and $m.dry_run.action -eq '' -and $m.dry_run.detail -match 'اجرای هوای کامل‌شده روی سرور ثبت شده است: ۱ اجرا') "(M) one complete air line, read back: the dry run is done, with no action and the count 1 in its detail"

# A torn last line is a line of its own when the next line is added: the writer starts a new line when the file does not end in one.
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
Write-TestFile $airRunsFile $line
$wr2 = Add-AirRunLedgerLine ($line.Replace('rt-air-1', 'rt-air-2'))
$two = @([System.IO.File]::ReadAllLines($airRunsFile, $utf8) | Where-Object { $_.Trim() -ne '' })
Check ([bool]$wr2.ok -and $two.Count -eq 2 -and ($two[1] | ConvertFrom-Json).run_uid -ceq 'rt-air-2') "(M) a ledger that lacks a final line break gets one before the new line: two lines, the second intact"
$m = Get-StageMap (Get-SetupStatus)
Check ($m.dry_run.state -eq 'done' -and $m.dry_run.detail -match '۲ اجرا') "(M) and both are counted: the detail says 2"

# Complete lines beside a torn one: the torn one is not counted, and the complete ones are.
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
Write-TestLedger 2 1
$m = Get-StageMap (Get-SetupStatus)
Check ($m.dry_run.state -eq 'done' -and $m.dry_run.detail -match '۲ اجرا') "(M) two complete lines and one torn line: done, and the count is 2 (the torn line is not counted)"

# Posted route tests beside no ledger: partial, the count is theirs and they do not count; a complete ledger line makes it done and the posted
# tests are said to be outside the count.
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
foreach ($k in 1..3) { [void](Add-ProductionRecord @{ kind = 'route_test'; boards = 1; placements = 3; run_uid = "posted$k"; job = "posted test" }) }
Write-TestLedger 0 1
$m = Get-StageMap (Get-SetupStatus)
Check ($m.dry_run.state -eq 'partial' -and $m.dry_run.detail -match '۳ تست مسیر در شمارنده' -and $m.dry_run.action -ceq ($airSentence + ' «شروع تست مسیر (دوربین روی هر قطعه)» در زبانهٔ «⚡ اجرای خودکار» فقط تست مسیر را ثبت می‌کند.')) "(M) three posted route tests and only a torn line: partial, the detail counts the 3 posted tests as not counted, and the action is the air-run sentence with the route test's own sentence"
Write-TestLedger 1
$m = Get-StageMap (Get-SetupStatus)
Check ($m.dry_run.state -eq 'done' -and $m.dry_run.detail -match 'ارسال‌شده از صفحه در این شمار نیستند') "(M) the same three posted route tests and one complete air line: done, from the line alone, and the detail says the posted tests are not in the count"
Check ($m.dry_run.action -eq '') "(M) a done dry run names no action"

# An unreadable ledger (here: a folder where the file should be) is not done, and the detail says the file was not read.
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
New-Item -ItemType Directory -Path $airRunsFile | Out-Null
$m = Get-StageMap (Get-SetupStatus)
Record-Seen $m
Check ($m.dry_run.state -eq 'missing' -and $m.dry_run.detail -match 'air-runs\.jsonl خوانده نشد و دست نزده شده است' -and $m.dry_run.action -match 'فایل را در پوشهٔ برنامه بررسی کنید') "(M) an unreadable ledger: the dry run is missing, the detail says the file was not read and is left as it is, and the action says where to look"
Check (Test-Path -LiteralPath $airRunsFile -PathType Container) "(M) and the checklist leaves that unreadable entry as it is"
Remove-Item -LiteralPath $airRunsFile -Force

# ======================================================================================================================
# (C3) the top camera with one entry missing is not done; the bottom one is not the same as the top one
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
Set-TestCameras $true $false
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Record-Seen $m
Check ($m.top_cal.state -eq 'done' -and $m.bottom_cal.state -eq 'missing') "(C) the top camera set and the bottom one not: top done, bottom missing (the two are separate)"
$gantryCfg.cam_yy = $null
$m = Get-StageMap (Get-SetupStatus)
Check ($m.top_cal.state -eq 'missing' -and $m.top_cal.detail -match 'کامل نیست: ۱ از ۴') "(C) one matrix entry missing: the top camera is missing, and the detail counts the empty entry in Persian"

# (I11d) the camera matrix: done only when all four entries are numbers and |det| is at least 1.0 (the rule POST /api/topcam/cal applies)
foreach ($case in @(@(1.0, 0.0, 0.0, 1.0, 'done'), @(-2.0, 0.0, 0.0, 1.0, 'done'), @(0.5, 0.0, 0.0, 1.0, 'missing'), @(1.0, 0.0, 0.0, 0.0, 'missing'), @(1.0, 1.0, 1.0, 1.0, 'missing'))) {
    Set-TestCameras $false $false
    $gantryCfg.cam_xx = [double]$case[0]; $gantryCfg.cam_xy = [double]$case[1]; $gantryCfg.cam_yx = [double]$case[2]; $gantryCfg.cam_yy = [double]$case[3]
    $mm = Get-StageMap (Get-SetupStatus)
    Record-Seen $mm
    $det = [double]$case[0] * [double]$case[3] - [double]$case[2] * [double]$case[1]
    Check ($mm.top_cal.state -eq $case[4]) "(I11) a camera matrix with determinant $det gives top camera $($case[4]) (got $($mm.top_cal.state))"
}
Check ((Get-StageMap (Get-SetupStatus)).top_cal.detail -match 'بی.اعتبار') "(I11) a degenerate matrix is named as not valid, not as incomplete"

# ======================================================================================================================
# (C7 / I10) the board origin is taken against the datum in force now
Clear-TestDir
Set-TestMachineState $true "switch_home" $true @() @() "d2"
$homingCfg.method = "switch"
Write-TestJson $jobFile (New-TestJob $false 1 @())
$m = Get-StageMap (Get-SetupStatus)
Record-Seen $m
Check ($m.board_origin.state -eq 'missing' -and $m.board_origin.action -match 'ثبت مبدأ برد') "(C) a job with no board origin: missing, with the origin's action"
Check ($m.fiducials.state -eq 'partial' -and $m.fiducials.detail -match '^اختیاری؛ ۱ از ۲') "(C) a job with one fiducial mark: partial (the count rule), counted 1 of 2 as optional"

Write-TestJson $jobFile (New-TestJob $true 0 @() "d2")
$m = Get-StageMap (Get-SetupStatus)
Check ($m.board_origin.state -eq 'done' -and $m.board_origin.detail -match 'با مرجع فعلی گانتری ثبت شده') "(I10) an origin taken against the datum in force (d2): done"
Check ($m.board_origin.action -eq "") "(I10) a done origin names no action"

Write-TestJson $jobFile (New-TestJob $true 0 @() "d1")
$m = Get-StageMap (Get-SetupStatus)
Check ($m.board_origin.state -eq 'partial' -and $m.board_origin.detail -match 'با مرجع دیگری ثبت شده' -and $m.board_origin.action -match 'ثبت مبدأ برد') "(I10) an origin taken against another datum (d1, now d2): partial, and the detail says the reference differs"

Write-TestJson $jobFile (New-TestJob $true 0 @())
$mo = New-TestJob $true 0 @()
$mo.board_origin.datum_id = $null
Write-TestJson $jobFile $mo
$m = Get-StageMap (Get-SetupStatus)
Check ($m.board_origin.state -eq 'partial' -and $m.board_origin.detail -match 'بدون شناسهٔ مرجع') "(I10) an origin saved with no datum id: partial, and the detail says the reference is not recorded"

Write-TestJson $jobFile (New-TestJob $true 0 @() "d2")
Set-TestMachineState $true "switch_home" $true @() @() $null
$m = Get-StageMap (Get-SetupStatus)
Check ($m.board_origin.state -eq 'partial' -and $m.board_origin.detail -match 'مرجع فعلی گانتری تعیین نشده') "(I10) the origin's datum is d2 but no datum id is in force now: partial, and the detail says no reference is set"

Write-TestJson $jobFile (New-TestOriginOnlyJob "d2")
Set-TestMachineState $true "switch_home" $true @() @() "d2"
$m = Get-StageMap (Get-SetupStatus)
Record-Seen $m
Check ($m.board_origin.state -eq 'done') "(I10) a saved origin with no components, with its datum matching, reads as done (a loaded job, not no job)"
Check ($m.feeders_taught.state -eq 'missing' -and $m.dry_run.state -eq 'missing') "(I10) an origin-only job names no feeders, so the feeders are counted against all 80"

# (F5, I5b) the stage reports the origin SAVED in job.json. A new origin taken on the page is in the page's memory until the job is saved, so
# the checklist keeps reporting the saved one; a save of the new origin changes the answer. The detail says so, in every state that reports one.
$savedSentence = "این همان مبدأی است که در فایل کار ذخیره شده؛ مبدأ تازه‌ای که روی صفحه ثبت شود، تا کار ذخیره نشود اینجا دیده نمی‌شود."
Write-TestJson $jobFile (New-TestJob $true 0 @() "d2")
Set-TestMachineState $true "switch_home" $true @() @() "d2"
$mSaved = Get-StageMap (Get-SetupStatus)
Check ($mSaved.board_origin.state -eq 'done' -and $mSaved.board_origin.detail -match 'X ۱۰۰\.۵' -and $mSaved.board_origin.detail.EndsWith($savedSentence)) "(F5) a saved origin against the datum in force: done, the detail gives the saved X and Y, and says it is the origin saved in the job file and that a new one shows only after a save"
# The page takes a new origin (512, 37.5) and does NOT save: the job file is unchanged, so the checklist still reports the saved origin.
$jobBytesSaved = Get-TestBytesText $jobFile
$mNoSave = Get-StageMap (Get-SetupStatus)
Check ($mNoSave.board_origin.detail -match 'X ۱۰۰\.۵' -and $mNoSave.board_origin.detail -notmatch '۵۱۲' -and (Get-TestBytesText $jobFile) -ceq $jobBytesSaved) "(F5) a changed page origin without a save: the checklist still reports the saved origin (X 100.5), and the job file is unchanged"
# The save of the new origin changes the answer: the stage reads the file, and only the file.
$jbNew = New-TestJob $true 0 @() "d2"
$jbNew.board_origin.x = 512.0; $jbNew.board_origin.y = 37.5
Write-TestJson $jobFile $jbNew
$mSaved2 = Get-StageMap (Get-SetupStatus)
Check ($mSaved2.board_origin.state -eq 'done' -and $mSaved2.board_origin.detail -match 'X ۵۱۲' -and $mSaved2.board_origin.detail.EndsWith($savedSentence)) "(F5) after the job is saved with the new origin, the stage reports the new origin, with the same sentence"
# The same sentence in the partial states (the datum differs; no datum id).
Set-TestMachineState $true "switch_home" $true @() @() "d3"
$mPart = Get-StageMap (Get-SetupStatus)
Check ($mPart.board_origin.state -eq 'partial' -and $mPart.board_origin.detail.EndsWith($savedSentence)) "(F5) a saved origin against another datum: partial, with the same sentence"
Set-TestMachineState $true "switch_home" $true @() @() "d2"
$jbNoId = New-TestJob $true 0 @() $null
Write-TestJson $jobFile $jbNoId
$mNoId = Get-StageMap (Get-SetupStatus)
Check ($mNoId.board_origin.state -eq 'partial' -and $mNoId.board_origin.detail.EndsWith($savedSentence)) "(F5) a saved origin with no datum id: partial, with the same sentence"
Write-TestJson $jobFile (New-TestJob $true 0 @() "d2")

# ======================================================================================================================
# (I) read-only: the files are unchanged and $machineState is unchanged, for the function and for the route
Clear-TestDir
Set-TestMachineState $true "switch_home" $true @(2) @(1) "d-ro"
Set-TestCameras $true $true
$homingCfg.method = "switch"
Write-TestJson $calibFile (New-MeasuredCalibration 8 $true)
Write-TestJson $feedersFile (New-TestFeeders 80 80)
Write-TestJson $cycleFile (New-TestCycle $true $true $true)
Write-TestJson $jobFile (New-TestJob $true 2 @() "d-ro")
[void](Add-TestRun 'production' 'production' 1 4)
[void](Add-TestRun 'production' 'production' 1 4)
[void](Add-TestRun 'route_test' 'pick_to_reject' 1 2)
Write-TestFile $stateFile "{ `"machine`": `"unchanged`" }"
# The air-run ledger is in the folder the hash covers (D3): two complete lines and a torn one, so the dry run is done while the route reads it.
Write-TestLedger 2 1
$treeBefore = Get-TreeHash
$stateBefore = ($script:machineState | ConvertTo-Json -Depth 6 -Compress)
$valvesBefore = ($script:machineState.valves | ConvertTo-Json -Compress)
$null = Get-SetupStatusAnswer
$treeAfter = Get-TreeHash
$stateAfter = ($script:machineState | ConvertTo-Json -Depth 6 -Compress)
Check ($treeBefore -eq $treeAfter) "(I) the function writes no file: every file in the folder hashes the same before and after (machine-state.json, the calibration, feeders, cycle, job, log, counters)"
Check ($stateBefore -eq $stateAfter -and $valvesBefore -eq ($script:machineState.valves | ConvertTo-Json -Compress)) "(I) the function changes no value in the machine state"
Check ((Get-StageMap (Get-SetupStatus))['vacuum'].detail -match 'باور سرور \(فرمان داده‌شده، نه خوانش\): ۱ نازل خلأ') "(I5) the vacuum belief reads the commanded valve, labelled as belief (one nozzle commanded)"
Check ((Get-StageMap (Get-SetupStatus))['dry_run'].state -eq 'done') "(I, D3) with two complete ledger lines in the hashed folder the dry run is done, and the read changed nothing in the folder"
$ledgerBefore = Get-TreeHash
$null = Get-SetupStatusAnswer
Check ((Get-TreeHash) -eq $ledgerBefore) "(I, D3) the answer with the ledger present writes nothing: the ledger, like every file of the folder, hashes the same"

# ======================================================================================================================
# (K) the route clause of the main loop: once, GET only, and it answers the checklist
$tokens = $null; $errs = $null
$serverAst = [System.Management.Automation.Language.Parser]::ParseInput([string]$srv.server.text, [ref]$tokens, [ref]$errs)
# Two clauses name the path: the main loop's ($urlPath) and the homing wait's ($path, in Test-StopRequested). Each is found on its own.
$routeIfs = @($serverAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -like '*$urlPath -eq "/api/setup/status"*' }, $true))
Check ($routeIfs.Count -eq 1) "(K) the route /api/setup/status is compared in the main loop exactly once (got $($routeIfs.Count))"
$waitIfs = @($serverAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -like '*$path -eq "/api/setup/status"*' }, $true))
Check ($waitIfs.Count -eq 1) "(K) the homing wait compares the path once, for the checklist's GET (got $($waitIfs.Count))"
$routeText = [string]$routeIfs[0].Extent.Text
Check ($routeText -match '\$method -eq "GET"' -and $routeText -match 'Send-Json \(Get-SetupStatusAnswer\)' -and $routeText -match 'continue') "(K) the route is a GET that answers Get-SetupStatusAnswer and continues"
Check (([string]$srv.server.text) -notmatch '(?i)/api/setup/status[^\r\n]*-eq "(POST|PUT|DELETE)"') "(K) no verb other than GET is given the checklist"

Clear-TestDir
Set-TestMachineState $true "switch_home" $true @() @() "d-full"
Set-TestCameras $true $true
$homingCfg.method = "switch"
Write-TestJson $calibFile (New-MeasuredCalibration 8 $true)
Write-TestJson $cycleFile (New-TestCycle $true $true $true)
Write-TestJson $feedersFile (New-TestFeeders 80 80)
Write-TestJson $jobFile (New-TestJob $true 2 @() "d-full")
[void](Add-TestRun 'route_test' 'pick_to_reject' 1 2)
$urlPath = "/api/setup/status"; $method = "GET"
$script:result = $null
function Send-Json($o, [int]$depth = 5) { $script:result = $o }
$routeBefore = Get-TreeHash
$stateBefore = ($script:machineState | ConvertTo-Json -Depth 6 -Compress)
foreach ($once in 1) { . ([scriptblock]::Create($routeText)) }
$routeAfter = Get-TreeHash
$stateAfter = ($script:machineState | ConvertTo-Json -Depth 6 -Compress)
Check ($null -ne $script:result -and @($script:result.stages).Count -eq 21) "(K) the route, run as the main loop runs it, answers the 21 stages"
Check ($routeBefore -eq $routeAfter -and $stateBefore -eq $stateAfter) "(I) the route clause writes no file and changes no machine state"
$jsonText = $script:result | ConvertTo-Json -Depth 5
$parsed = $jsonText | ConvertFrom-Json
Check (@($parsed.stages).Count -eq 21 -and $parsed.summary.total -eq 21 -and [bool]$parsed.generated_at -and -not $parsed.PSObject.Properties['error']) "(K) the answer is {stages, summary, generated_at}, with no error key, and it reads back as JSON"
$answerKeys = @($parsed.PSObject.Properties | ForEach-Object { $_.Name })
Check (($answerKeys -join ',') -eq 'stages,summary,generated_at,gauges') "(K) the answer has exactly the keys stages, summary, generated_at and gauges (gauges: the two typed readings for the setup card, plan step 5) (got $($answerKeys -join ','))"

# (J) the busy allowlist: the route is let through during a run, a pause and in any case; a state-changing route is still refused
$script:run = @{ state = 'running' }
Check ($null -eq (Get-RunBusyRefusal "/api/setup/status" "")) "(J) during a running run the checklist is let through by the busy allowlist"
Check ($null -eq (Get-RunBusyRefusal "/API/SETUP/STATUS" "")) "(J) the same in upper case: the route ignores case as the other routes do"
$script:run = @{ state = 'pausing' }
Check ($null -eq (Get-RunBusyRefusal "/api/setup/status" "")) "(J) while a run is pausing the checklist is let through"
$script:run = @{ state = 'running' }
Check ($null -ne (Get-RunBusyRefusal "/api/jog" "") -and (Get-RunBusyRefusal "/api/jog" "").code -eq 'run_busy') "(J) during a run a jog is still refused as run_busy: the allowlist did not open up"
$script:run = $null

# (J) the homing wait: Test-StopRequested answers the checklist, and refuses a jog as busy
Set-TestMachineState $true "switch_home" $true @() @() "d-full"
$script:busyWhat = 'homing'
function New-TestCtx([string]$httpMethod, [string]$path) {
    $resp = New-Object SetupFakeResponse
    $req = [pscustomobject]@{ Url = [uri]("http://localhost:8080" + $path); HttpMethod = $httpMethod; QueryString = @{} }
    return [pscustomobject]@{ Request = $req; Response = $resp }
}
$script:journal.Clear()
$ctxStatus = New-TestCtx 'GET' '/api/setup/status'
$script:readyRest = New-Object System.Collections.ArrayList
[void]$script:readyRest.Add($ctxStatus)
$ret = Test-StopRequested
$body = [System.Text.Encoding]::UTF8.GetString($ctxStatus.Response.OutputStream.ToArray())
$bodyObj = $null
try { $bodyObj = $body | ConvertFrom-Json } catch { $bodyObj = $null }
Check ($ret -eq $false -and $null -ne $bodyObj -and @($bodyObj.stages).Count -eq 21) "(J) during a homing wait the checklist is answered with its 21 stages, and the wait goes on (Test-StopRequested returns false)"
Check ($null -ne $bodyObj -and -not $bodyObj.PSObject.Properties['error']) "(J) the homing-wait answer carries no busy error"
Check (@($script:journal | Where-Object { $_.kind -eq 'refusal' }).Count -eq 0) "(J) the checklist answered during a wait is not journaled as a refusal"

$ctxJog = New-TestCtx 'POST' '/api/jog'
$script:readyRest = New-Object System.Collections.ArrayList
[void]$script:readyRest.Add($ctxJog)
$ret = Test-StopRequested
$body2 = [System.Text.Encoding]::UTF8.GetString($ctxJog.Response.OutputStream.ToArray())
$obj2 = $null
try { $obj2 = $body2 | ConvertFrom-Json } catch { $obj2 = $null }
Check ($ret -eq $false -and $null -ne $obj2 -and ([string]$obj2.error).StartsWith("Busy: the gantry is homing")) "(J) during the same wait a jog is still refused as busy: the homing wait's behaviour for other routes is unchanged"
Check (@($script:journal | Where-Object { $_.kind -eq 'refusal' }).Count -eq 1) "(J) and that refusal is journaled once, as before"

# (J-STOP) STOP first (F2). The checklist's read comes after every STOP that is pending in the wait: a STOP the second door accepted
# (carried out at the top of Test-StopRequested, by the real Invoke-SentinelStopIfRequested), a STOP queued ahead of the read, and a STOP
# taken from the listener (Take-OneCompletedRequest, before the branch). Each of the three ends the wait with the STOP (true), carries it
# out once, reads no counter file and answers no GET. Deleting the second door's call, or moving the branch or the take after the read, fails
# these checks. A STOP is counted by $script:stopCalls, not as a tripwire trip, because a STOP is what these cases expect.
Clear-TestDir
Set-TestMachineState $true "switch_home" $true @() @() "d-full"
Write-TestJson $prodCountFile @{ route_test = @{ boards = 1; panels = 1; placements = 2 }; production = @{ boards = 0; panels = 0; placements = 0 } }
$script:stopScenario = $true

# (a) a STOP the second door accepted and the main thread has not carried out
$script:useRealSentinel = $true
$script:stopSync = @{ lock = (New-Object System.Object); requested = [long]1; handled = [long]0; pending = $null }
$script:runCountReads = 0; $script:stopCalls = 0
$ctxS1 = New-TestCtx 'GET' '/api/setup/status'
$script:readyRest = New-Object System.Collections.ArrayList
[void]$script:readyRest.Add($ctxS1)
$retS1 = Test-StopRequested
Check ($retS1 -eq $true -and $script:stopCalls -eq 1) "(J-STOP) a STOP the second door accepted is carried out first: the wait ends with the STOP (true), and it is carried out once (got $retS1, $($script:stopCalls))"
Check ($script:runCountReads -eq 0) "(J-STOP) and no counter file is read before it (reads: $($script:runCountReads))"
Check ($ctxS1.Response.OutputStream.Length -eq 0 -and $script:readyRest.Count -eq 1) "(J-STOP) the checklist's GET is not answered by that wait: it stays queued behind the STOP"
$script:useRealSentinel = $false

# (b) a STOP queued ahead of the checklist's GET
$script:runCountReads = 0; $script:stopCalls = 0
$ctxStop2 = New-TestCtx 'POST' '/api/stop'
$ctxS2 = New-TestCtx 'GET' '/api/setup/status'
$script:readyRest = New-Object System.Collections.ArrayList
[void]$script:readyRest.Add($ctxStop2)
[void]$script:readyRest.Add($ctxS2)
$retS2 = Test-StopRequested
Check ($retS2 -eq $true -and $script:stopCalls -eq 1 -and $script:runCountReads -eq 0) "(J-STOP) a STOP queued ahead of the checklist's GET is carried out first, with no counter read (got $retS2, stops $($script:stopCalls), reads $($script:runCountReads))"
Check ($ctxS2.Response.OutputStream.Length -eq 0 -and $script:readyRest.Count -eq 1) "(J-STOP) the GET is not answered in that wait; it stays queued behind the STOP"

# (c) a STOP at the listener, taken after the checklist's GET was queued: the take comes before the branch, so the STOP is served first
$script:listenerCtx = New-TestCtx 'POST' '/api/stop'
$script:listener = [pscustomobject]@{ IsListening = $true }
$script:listener | Add-Member -MemberType ScriptMethod -Name BeginGetContext -Value { param($cb, $state) [pscustomobject]@{ IsCompleted = $true } }
$script:listener | Add-Member -MemberType ScriptMethod -Name EndGetContext -Value { param($res) $script:listenerCtx }
$script:pendingCtx = $null
$script:runCountReads = 0; $script:stopCalls = 0
$ctxS3 = New-TestCtx 'GET' '/api/setup/status'
$script:readyRest = New-Object System.Collections.ArrayList
[void]$script:readyRest.Add($ctxS3)
$retS3 = Test-StopRequested
Check ($retS3 -eq $true -and $script:stopCalls -eq 1 -and $script:runCountReads -eq 0) "(J-STOP) a STOP taken from the listener while the GET is queued is carried out before the GET is answered, with no counter read (got $retS3, stops $($script:stopCalls), reads $($script:runCountReads))"
Check ($ctxS3.Response.OutputStream.Length -eq 0) "(J-STOP) the queued GET is not answered in that wait"
$script:listener = [pscustomobject]@{ IsListening = $false }
$script:pendingCtx = $null
$script:readyRest = New-Object System.Collections.ArrayList
$script:stopScenario = $false
$script:stopSync = @{ lock = (New-Object System.Object); requested = [long]0; handled = [long]0; pending = $null }

# (d) the read itself, with nothing pending, does read the counter file once: the tripwire is live, so the three cases above prove something
$script:runCountReads = 0
$ctxS4 = New-TestCtx 'GET' '/api/setup/status'
$script:readyRest = New-Object System.Collections.ArrayList
[void]$script:readyRest.Add($ctxS4)
$retS4 = Test-StopRequested
Check ($retS4 -eq $false -and $script:runCountReads -eq 1 -and $ctxS4.Response.OutputStream.Length -gt 0) "(J-STOP) with no STOP pending the GET is answered and the counter file is read once (so the reads counted above are real)"
$script:readyRest = New-Object System.Collections.ArrayList

# (K) the queue: a read-only GET of the checklist is not superseded by a STOP that arrives after it
$ctxRead = New-TestCtx 'GET' '/api/setup/status'
Check ((Test-IsReadOnlyRequest $ctxRead) -eq $true) "(K) the checklist is a read-only request in the queue's sense (a STOP does not supersede it)"
Check ((Test-IsReadOnlyRequest (New-TestCtx 'POST' '/api/setup/status')) -eq $false) "(K) a POST of the checklist is not a read-only request"
Check ((Test-IsReadOnlyRequest (New-TestCtx 'GET' '/api/jog')) -eq $false) "(K) a GET of a state-changing route is still not read-only"

# (A) the Persian digits and the list helper
Check ((Format-SetupFa "0123456789") -eq "۰۱۲۳۴۵۶۷۸۹") "(A) Format-SetupFa writes Persian digits"
Check ((Format-SetupList @(3, 4, 5, 6, 7, 8, 9, 10, 11, 12)) -eq "۳، ۴، ۵، ۶، ۷، ۸، ۹، ۱۰ و ۲ دیگر") "(A) Format-SetupList shows eight numbers and how many more"
Check ((Format-SetupList @()) -eq "هیچ") "(A) an empty list reads هیچ"

# ======================================================================================================================
# (L) the checklist does not read production-log.jsonl. Static: no function the checklist or the wait branch runs refers to $prodLogFile.
# Dynamic: the log is made 20 000 records long, the counters say none, and the answer counts none and takes under one second.
$fnAsts = Get-ServerFunctionAsts $srv
$readers = @('Get-SetupStatus', 'Get-SetupStatusAnswer', 'Get-SetupSummary', 'Read-SetupJob', 'Read-SetupRunCounts', 'Read-CalibFile',
    'Get-FeedersFileState', 'Get-CycleFileState', 'Read-DataFile', 'Test-StopRequested', 'Read-SetupAirRuns', 'Get-AirRunLineCount')
$leak = @()
foreach ($rn in $readers) {
    if (-not $fnAsts.ContainsKey($rn)) { $leak += ("missing " + $rn); continue }
    # The variable under any scope prefix: $prodLogFile, $script:prodLogFile, $global:prodLogFile.
    if ([string]$fnAsts[$rn].ast.Extent.Text -match '\$(script:|global:)?prodLogFile') { $leak += $rn }
}
Check ($leak.Count -eq 0) "(L) no function the checklist or the wait branch runs refers to the production log (`$prodLogFile) (found: $($leak -join ', '))"
# The call closure, not only the list above: every function reachable BY NAME from the stop poll's wait and from the checklist's answer
# (a command in a function body is followed to its definition in the server; a dynamic call is not followed).
$closure = @{}
$queue = New-Object System.Collections.ArrayList
[void]$queue.Add('Test-StopRequested'); [void]$queue.Add('Get-SetupStatusAnswer')
while ($queue.Count -gt 0) {
    $cfn = [string]$queue[0]
    $queue.RemoveAt(0)
    if ($closure.ContainsKey($cfn) -or -not $fnAsts.ContainsKey($cfn)) { continue }
    $closure[$cfn] = $true
    foreach ($cmd in @($fnAsts[$cfn].ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))) {
        $cname = [string]$cmd.GetCommandName()
        if ($cname -ne '') { [void]$queue.Add($cname) }
    }
}
$closureLeak = @($closure.Keys | Where-Object { [string]$fnAsts[$_].ast.Extent.Text -match '\$(script:|global:)?prodLogFile' })
Check ($closureLeak.Count -eq 0 -and $closure.Count -gt $readers.Count) ("(L) no function reachable by name from the stop poll's wait or the checklist's answer refers to the production log (" + $closure.Count + " functions in the closure; found: " + ($closureLeak -join ', ') + ")")
Check (-not $fnAsts.ContainsKey('Read-SetupProductionLog')) "(L) the function that read the whole log is gone"

Clear-TestDir
Set-TestMachineState $false $null $false @() @()
Write-TestProdLog 10000 10000 0
Write-TestJson $prodCountFile @{ route_test = @{ boards = 0; panels = 0; placements = 0 }; production = @{ boards = 0; panels = 0; placements = 0 }; since = "2026-10-24 00:00 UTC" }
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$ansBig = Get-SetupStatusAnswer
$sw.Stop()
$mBig = Get-StageMap $ansBig.stages
Check ($mBig.dry_run.state -eq 'missing' -and $mBig.test_placement.detail -match '^۰ اجرای تولید') "(L) with a log of 20 000 records and zeroed counters the answer counts none: the counters are what it reads"
Check ($sw.ElapsedMilliseconds -lt 1000) "(L) the answer with a 20 000-record log comes in under one second (took $($sw.ElapsedMilliseconds) ms, pwsh 7; the answer does not read this log, so its size should make no difference)"

# ======================================================================================================================
# (L2) the air-run ledger is read INCREMENTALLY (Read-SetupAirRuns, docs/SAFETY-RESIDUALS.md 2026-10-24): a read parses only the lines added
# since the last one, after the bytes already counted hash the same. A torn last line counts once, when it is completed. An edit to a
# counted line is seen (the whole file is counted again). A file that is gone drops the count.
function New-TestLedgerLine([int]$k) {
    return ('{"version":1,"run_uid":"ledger-' + $k + '","mode":"air","outcome":"complete","started_at":"2026-10-24T10:00:00.0000000Z","ended_at":"2026-10-24T10:01:00.0000000Z","resumed":false,"plan":{"placements":2,"placed":2,"boards":1,"batches":1,"nozzles":1}}')
}
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
$sbL = New-Object System.Text.StringBuilder
for ($li = 1; $li -le 2000; $li++) { [void]$sbL.Append((New-TestLedgerLine $li)).Append("`n") }
Write-TestFile $airRunsFile $sbL.ToString()
$swFull = [System.Diagnostics.Stopwatch]::StartNew()
$rFull = Read-SetupAirRuns
$swFull.Stop()
Check ($rFull.complete -eq 2000 -and $rFull.parsed -eq 2000) ("(L2) a ledger of 2000 complete lines is counted whole, every line parsed (" + $rFull.complete + " counted, " + $rFull.parsed + " parsed; the first read took " + $swFull.ElapsedMilliseconds + " ms)")
[System.IO.File]::AppendAllText($airRunsFile, ((New-TestLedgerLine 2001) + "`n"), $utf8)
$swInc = [System.Diagnostics.Stopwatch]::StartNew()
$rInc = Read-SetupAirRuns
$swInc.Stop()
Check ($rInc.complete -eq 2001 -and $rInc.parsed -eq 1 -and $swInc.ElapsedMilliseconds -lt 500) ("(L2) after one appended line the read parses 1 line and counts 2001 (" + $rInc.complete + " counted, " + $rInc.parsed + " parsed, " + $swInc.ElapsedMilliseconds + " ms)")
$rSame = Read-SetupAirRuns
Check ($rSame.complete -eq 2001 -and $rSame.parsed -eq 0) ("(L2) with nothing added since the last read, nothing is parsed (" + $rSame.complete + " counted, " + $rSame.parsed + " parsed)")
$torn = New-TestLedgerLine 2002
[System.IO.File]::AppendAllText($airRunsFile, $torn.Substring(0, 60), $utf8)
$rTorn = Read-SetupAirRuns
[System.IO.File]::AppendAllText($airRunsFile, ($torn.Substring(60) + "`n"), $utf8)
$rDone = Read-SetupAirRuns
Check ($rTorn.complete -eq 2001 -and $rTorn.parsed -eq 0 -and $rDone.complete -eq 2002 -and $rDone.parsed -eq 1) ("(L2) a torn last line is not counted while it is torn and counts once when it is completed (torn " + $rTorn.complete + ", completed " + $rDone.complete + ")")
# A carriage return ends a line too, as StreamReader.ReadLine ended them: two complete lines on one LF-terminated physical line count two.
$pairCr = (New-TestLedgerLine 2003) + "`r" + (New-TestLedgerLine 2004) + "`n"
[System.IO.File]::AppendAllText($airRunsFile, $pairCr, $utf8)
$rCr = Read-SetupAirRuns
Check ($rCr.complete -eq 2004 -and $rCr.parsed -eq 2) ("(L2) a carriage return ends a line as it did before: two lines on one physical line count two (" + $rCr.complete + " counted, " + $rCr.parsed + " parsed)")
# A line that ends in a CARRIAGE RETURN only (no line feed yet): it counts now, the kept count moves past the CR (so the next answer parses
# nothing), and the LF that comes later is an empty line, so nothing is counted twice.
[System.IO.File]::AppendAllText($airRunsFile, ((New-TestLedgerLine 2005) + "`r"), $utf8)
$rCrTail = Read-SetupAirRuns
$rCrTail2 = Read-SetupAirRuns
[System.IO.File]::AppendAllText($airRunsFile, "`n", $utf8)
$rCrLf = Read-SetupAirRuns
Check ($rCrTail.complete -eq 2005 -and $rCrTail.parsed -eq 1 -and $rCrTail2.complete -eq 2005 -and $rCrTail2.parsed -eq 0 -and $rCrLf.complete -eq 2005 -and $rCrLf.parsed -eq 0) ("(L2) a line ended by a bare CR counts once, the kept count moves past the CR (the next read parses " + $rCrTail2.parsed + "), and the LF that follows adds nothing (" + $rCrLf.complete + " counted, " + $rCrLf.parsed + " parsed)")
# A SAME-LENGTH edit to a counted line: the offset guard passes, so only the SHA-256 of the counted bytes can see it. The count must
# follow the edit (the first line is no longer complete), not the cached 2004.
$oldOutcome = '"outcome":"complete"'
$sameOutcome = '"outcome":"completf"'
$textL = [System.IO.File]::ReadAllText($airRunsFile, $utf8)
$at = $textL.IndexOf($oldOutcome)
$sameLen = $textL.Substring(0, $at) + $sameOutcome + $textL.Substring($at + $oldOutcome.Length)
Write-TestFile $airRunsFile $sameLen
$rSameLen = Read-SetupAirRuns
$rSameLen2 = Read-SetupAirRuns
Check ($sameLen.Length -eq $textL.Length -and $rSameLen.complete -eq 2004 -and $rSameLen.parsed -eq 2005 -and $rSameLen2.complete -eq 2004 -and $rSameLen2.parsed -eq 0) ("(L2) a same-length edit to a counted line is seen: the digest differs, so the whole file is counted again (" + $rSameLen.complete + " counted, " + $rSameLen.parsed + " parsed), then nothing is parsed again (" + $rSameLen2.parsed + ")")
# A SHORTER edit (the offset is now past the end of the file): the guard fails and the whole file is counted again.
$shortOutcome = '"outcome":"torn"'
$textS = [System.IO.File]::ReadAllText($airRunsFile, $utf8)
$at2 = $textS.IndexOf($sameOutcome)
$shorter = $textS.Substring(0, $at2) + $shortOutcome + $textS.Substring($at2 + $sameOutcome.Length)
Write-TestFile $airRunsFile $shorter
$rShort = Read-SetupAirRuns
Check ($shorter.Length -lt $textS.Length -and $rShort.complete -eq 2004 -and $rShort.parsed -eq 2005) ("(L2) a shorter edit is seen too: the file is counted again (" + $rShort.complete + " counted, " + $rShort.parsed + " parsed)")
Remove-Item -LiteralPath $airRunsFile -Force
$rGone = Read-SetupAirRuns
Check (-not $rGone.exists -and $rGone.complete -eq 0 -and $null -eq $script:airRunsCount) "(L2) a ledger that is gone answers no file, no count, and drops the held count"

# ======================================================================================================================
# (I6) every control an action names (the text in «») is a label the page shows. (I7) no English in any title, detail or action, except the
# units and labels (mm, px, CAD, Home, CSV), the single axis letters, and the file names the checklist reads (checked below).
$pageText = [System.IO.File]::ReadAllText((Join-Path $Root 'webui/index.html'), [System.Text.Encoding]::UTF8)
$ctl = @()
foreach ($row in $allStageRows) {
    foreach ($mt in [regex]::Matches([string]$row.action, '«([^»]+)»')) { $ctl += $mt.Groups[1].Value }
}
$ctl = @($ctl | Select-Object -Unique)
$notOnPage = @($ctl | Where-Object { -not $pageText.Contains($_) })
Check ($ctl.Count -ge 10 -and $notOnPage.Count -eq 0) "(I6) every control an action names is a label the page shows (named: $($ctl.Count); not on the page: $($notOnPage -join ' | '))"

# The file names a stage may name are the ones the checklist reads: four of them the page shows too, and the counters file it does not show
# (F6; docs/SETUP-STATUS.md). The operator needs them to find the file on disk. They are taken out before the scan, and every file name
# found must be one of these. The units and labels allowed are mm, px, CAD, Home and CSV (the page's own «فایل CSV» label).
# air-runs.jsonl (the air-run ledger, D3) is named only when it cannot be read; the page does not show it, as it does not show the counters.
$fileNames = @('nozzle-calibration.json', 'feeders.json', 'cycle.json', 'job.json', 'production-counters.json', 'air-runs.jsonl')
$allowedWords = @('Home', 'CAD', 'mm', 'px', 'CSV')
$foreign = @()
$fileOdd = @()
foreach ($row in $allStageRows) {
    foreach ($fld in @('title', 'detail', 'action')) {
        $txt = [string]$row[$fld]
        foreach ($fm in [regex]::Matches($txt, '[A-Za-z0-9_\-]+\.[A-Za-z]+')) { if ($fileNames -cnotcontains $fm.Value) { $fileOdd += $fm.Value } }
        $txt = [regex]::Replace($txt, '[A-Za-z0-9_\-]+\.json', ' ')
        foreach ($mt in [regex]::Matches($txt, '[A-Za-z]{2,}')) {
            if ($allowedWords -cnotcontains $mt.Value) { $foreign += ([string]$row.id + "." + $fld + ": " + $mt.Value) }
        }
    }
}
$foreignUniq = @($foreign | Select-Object -Unique)
Check ($foreignUniq.Count -eq 0) "(I7) no English word in any title, detail or action, outside the file names and the units (found: $($foreignUniq -join '; '))"
Check ($fileOdd.Count -eq 0) "(I7) every file name in a stage is one the checklist reads (odd: $(@($fileOdd | Select-Object -Unique) -join '; '))"
# (F6) the four files the page shows are on the page; production-counters.json is not, and docs/SETUP-STATUS.md says so.
$pageShows = @('nozzle-calibration.json', 'feeders.json', 'cycle.json', 'job.json')
$pageMissing = @($pageShows | Where-Object { -not $pageText.Contains($_) })
Check ($pageMissing.Count -eq 0 -and -not $pageText.Contains('production-counters.json')) "(F6) the four file names the page shows are on the page, and production-counters.json is not (missing from the page: $($pageMissing -join ', '))"
$allText = (@($allStageRows | ForEach-Object { [string]$_.detail + " " + [string]$_.action }) -join " ")
Check ($allText -notmatch 'ARM|switch|none|seed|imprint|vcal|cam_|top_link|wobble|ZMC|ZSE|این ریسک را بپذیرید|\(همهٔ') "(I7) none of the banned words or the repeated (همهٔ ۸۰ فیدر) parenthesis appears in any detail or action"

# (W) the ruler window stage (plan step 5): a required feeder counts only with a window check that passed at its CURRENT taught position.
# Missing with none, partial with some, done with all required. A check made before the feeder was taught again is stale and does not count,
# and the detail names it. A failed check is named. The detail gives the nozzle each check used, and says the limit is an assumption.
function New-WinTestRec([bool]$checked, $winOk, [int]$nz, [double]$wx, [double]$wy, [double]$x, [double]$y) {
    $r = @{ x_mm = $x; y_mm = $y; kind = "pneumatic"; pick_depth_mm = 12.5; depth_source = "test"; pitch_ok = $true }
    if ($checked) { $r.window_ok = $winOk; $r.window_nozzle = $nz; $r.window_dx_mm = 0.1; $r.window_dy_mm = 0.1; $r.window_error_mm = 0.14; $r.window_limit_mm = 0.5; $r.window_x_mm = $wx; $r.window_y_mm = $wy; $r.window_at = '2026-10-25T10:00:00Z' }
    return $r
}
$winCases = @(
    @('none checked', @{ "1" = (New-WinTestRec $false $null 0 0 0 100 200); "2" = (New-WinTestRec $false $null 0 0 0 100 200) }, 'missing', '۰ از ۲', 'هنوز بررسی نشده'),
    @('both checked, both within', @{ "1" = (New-WinTestRec $true $true 2 100 200 100 200); "2" = (New-WinTestRec $true $true 3 100 200 100 200) }, 'done', '۲ از ۲', 'نازل هر بررسی'),
    @('one within, one outside on nozzle 3', @{ "1" = (New-WinTestRec $true $true 2 100 200 100 200); "2" = (New-WinTestRec $true $false 3 100 200 100 200) }, 'partial', '۱ از ۲', 'خارج از حد: ۲ (نازل ۳)'),
    @('one within, one taught again after its check', @{ "1" = (New-WinTestRec $true $true 2 100 200 100 200); "2" = (New-WinTestRec $true $true 5 100 200 101 200) }, 'partial', '۱ از ۲', 'قدیمی'),
    @('one within, the other a word for ok', @{ "1" = (New-WinTestRec $true $true 2 100 200 100 200); "2" = (New-WinTestRec $true 'true' 5 100 200 100 200) }, 'partial', '۱ از ۲', 'هنوز بررسی نشده: ۲')
)
foreach ($wc in $winCases) {
    Clear-TestDir
    Set-TestMachineState $false $null $false @() @()
    Write-TestJson $jobFile (New-TestJob $false 0 @(1, 2))
    $script:feedersOverride = @{ exists = $true; problem = ""; data = @{ version = 1; feeders = $wc[1] } }
    $mm = Get-StageMap (Get-SetupStatus)
    Record-Seen $mm
    $fw = $mm.feeder_window
    Check ($fw.state -eq $wc[2] -and $fw.detail -match [regex]::Escape($wc[3]) -and $fw.detail -match [regex]::Escape($wc[4])) "(W) feeder window with $($wc[0]) is $($wc[2]), counts $($wc[3]), and its detail says '$($wc[4])' (got $($fw.state): $($fw.detail))"
    Check ($fw.detail -match 'فرض' -and $fw.detail -match 'سرور نازل و جیب را نمی‌بیند') "(W) with $($wc[0]) the detail says the 0.50 mm limit is an assumption and that the server does not see the nozzle or the pocket"
}
$script:feedersOverride = $null
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
Write-TestJson $jobFile (New-TestJob $false 0 @(1, 2))
$script:feedersOverride = @{ exists = $true; problem = ""; data = @{ version = 1; feeders = @{ "1" = (New-WinTestRec $true $true 2 100 200 100 200); "2" = (New-WinTestRec $true $true 3 100 200 100 200) } } }
$mm = Get-StageMap (Get-SetupStatus)
Check ($mm.feeder_window.state -eq 'done' -and $mm.feeder_window.action -eq '') "(W) with every required feeder checked at its current position, the window stage is done and has no action to take"
$script:feedersOverride = $null

# (G) the hand readings (plan step 5): the air and vacuum stages stay not_sensed with a typed reading on file, and their details show it. A typed
# reading never makes a stage done or partial. The answer of the checklist route carries the two readings for the setup tab's card.
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
Write-TestJson $gaugesFile ([ordered]@{ version = 1; air = [ordered]@{ value = 6; unit = 'bar'; at = '2026-10-25T09:00:00Z' }; vacuum = [ordered]@{ value = -60; unit = 'kPa'; at = '2026-10-25T09:07:00Z' } })
$mm = Get-StageMap (Get-SetupStatus)
Record-Seen $mm
Check ($mm.air_pressure.state -eq 'not_sensed' -and $mm.vacuum.state -eq 'not_sensed') "(G) with a typed air and vacuum reading on file, both stages stay not_sensed: a typed reading is not a sensed one"
Check ($mm.air_pressure.detail -match '۶ bar' -and $mm.air_pressure.detail -match 'نه حسگر' -and $mm.vacuum.detail -match '-۶۰ kPa') "(G) the air detail shows 6 bar and the vacuum detail shows -60 kPa, each says it is typed, not sensed"
Check ($mm.air_pressure.action -match 'خوانش دستی گیج‌ها') "(G) the action for air pressure points at the hand-reading card"
$ga = Get-SetupStatusAnswer
Check ($ga.gauges.air.value -eq 6 -and $ga.gauges.vacuum.unit -eq 'kPa' -and $ga.gauges.problem -eq '') "(G) the checklist answer carries the two typed readings for the setup tab's card"
Write-TestFile $gaugesFile '{ torn'
$mm = Get-StageMap (Get-SetupStatus)
Check ($mm.air_pressure.state -eq 'not_sensed' -and $mm.air_pressure.detail -match 'خوانش دستی خوانده نشد' -and -not ($mm.air_pressure.detail -match 'هیچ خوانش')) "(G) an unreadable gauges.json is said so in the air detail, and is not read as none recorded"
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
$mm = Get-StageMap (Get-SetupStatus)
Check ($mm.vacuum.state -eq 'not_sensed' -and $mm.vacuum.detail -match 'هیچ خوانش دستی ثبت نشده است') "(G) with no gauges.json, the vacuum detail says none is recorded, and the stage is not_sensed"

# (O) the tripwires: the checklist, the routes and the waits tested here call no sender and no stop path, and no datum is set
Check ($script:tripCount -eq 0) "(O) no ZMC command, UDP frame, gantry move, datum set or software stop was made by any scenario (calls: $($script:tripCount) $(@($script:tripNames | Select-Object -Unique) -join ', '))"

# Every stage the scenarios reached is one of the 21, and every state a stage can take now is reached by a rule in the scenarios. not_built is
# no longer a rule's answer: zero theta (step 4) and the feeder window (step 5) are built, so no stage says not_built any more. The word stays
# in the allowed list above (the page still draws it), and no scenario may produce it.
Check ($seenStates.Count -eq 21) "(C) every one of the 21 stages was seen in the scenarios"
$allSeen = $true
foreach ($st in @('done', 'partial', 'missing', 'not_sensed')) {
    $hit = $false
    foreach ($id in $seenStates.Keys) { if ($seenStates[$id].ContainsKey($st)) { $hit = $true } }
    if (-not $hit) { $allSeen = $false }
}
Check $allSeen "(C) every one of the four states a stage now takes is reached by a rule in the scenarios (done, partial, missing, not_sensed)"
$notBuiltSeen = $false
foreach ($id in $seenStates.Keys) { if ($seenStates[$id].ContainsKey('not_built')) { $notBuiltSeen = $true } }
Check (-not $notBuiltSeen) "(C) no scenario gives any stage not_built: the feeder window and zero theta are built"

Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
if ($fails) { "$fails FAILED of $total"; exit 1 } else { "ALL PASS ($total checks)" }
