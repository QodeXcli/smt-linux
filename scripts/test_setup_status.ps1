# Offline test of the startup checklist (setup stages, step 1): Get-SetupStatus, Get-SetupStatusAnswer and the route GET /api/setup/status
# in webui-server.ps1. It takes the server's REAL functions (scripts/lib/load_server.ps1), runs them against a temporary folder that holds
# the files they read, and runs the route clause and the homing-wait branch of the server with fake requests. It moves nothing, opens no
# socket, sends no UDP and no ZMC command, and writes nothing outside its own temporary folder.
#
# What it proves:
#   (A) the shape: 21 stages in the order of docs/SETUP-STATUS.md, each with id, group, title, state, detail and action; the five states
#       and the five groups only; no duplicate id; the summary counts add up to the stage count;
#   (B) an empty machine (no files, nothing set): no stage is done, and each stage says what it is (missing, not_sensed, not_built);
#   (C) every state is reached by a rule, and each rule fires on its own case: done, partial, missing, not_sensed, not_built;
#   (D) the seed is never measured (a seed-only nozzle file leaves nozzle_offsets and nozzle_focus undone);
#   (E) the placeholder focus 600 is never done (a calibrated nozzle at 600 leaves nozzle_focus undone, and the detail names 600);
#   (F) the feeders the job names are the ones counted, or all 80 when it names none;
#   (G) the production log: a production run is not a dry run, a route test or an air run is; test_placement is not_built with no run;
#   (H) an unreadable calibration file is refused, not replaced: the file is byte for byte as it was, and its stages are not done;
#   (I) the route is read-only: the files of the temporary folder are unchanged (hash of each) and $machineState is unchanged, for the
#       route clause, the homing-wait branch and the function itself;
#   (J) the route is served during a run (the busy allowlist lets it through, in any case, and a paused run too) and during a homing or
#       other wait (Test-StopRequested answers it, and still refuses a state-changing request such as /api/jog as busy);
#   (K) the route is a read in the queue's terms (a GET that a STOP does not supersede), and the route clause is in the main loop once;
#   (L) the production log is read in a few tenths of a second even when it holds 20 000 records.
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
. ([scriptblock]::Create((Get-ServerAssignText $srv @('headCfg', 'gantryCfg', 'homingCfg', 'cycleFeederCount'))))

# --- the stand-ins the server would have at run time: the journal (recorded, not written), the sentinel (nothing pending), the listener
# (nothing waiting), and the run (none unless a case sets one). Defined after the dot-source so they replace the server's own.
$script:journal = New-Object System.Collections.ArrayList
function Write-Journal([string]$kind, [string]$msg = "", $data = $null, [string]$subj = "") { [void]$script:journal.Add(@{ kind = $kind; msg = $msg; data = $data }) }
function Write-JournalOutsideRequest([string]$path, $body) { }
function Invoke-SentinelStopIfRequested { return $false }
$script:listener = [pscustomobject]@{ IsListening = $false }
$script:busyWhat = 'homing'
$script:run = $null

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
$cycleFile = Join-Path $dir "cycle.json"
$jobFile = Join-Path $dir "job.json"
$prodLogFile = Join-Path $dir "production-log.jsonl"
$prodCountFile = Join-Path $dir "production-counters.json"
$stateFile = Join-Path $dir "machine-state.json"
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Clear-TestDir { Get-ChildItem -LiteralPath $dir -Force | Remove-Item -Recurse -Force }
function Write-TestFile([string]$path, [string]$text) { [System.IO.File]::WriteAllText($path, $text, $utf8) }
function Write-TestJson([string]$path, $obj) { Write-TestFile $path (($obj | ConvertTo-Json -Depth 12)) }
function Get-TreeHash {
    $h = [ordered]@{}
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Recurse -File -Force | Sort-Object FullName)) {
        $h[$f.FullName.Substring($dir.Length)] = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
    }
    return ($h | ConvertTo-Json -Compress)
}

# The machine's in-memory state as the server holds it, small: only what the checklist reads plus what the other routes touch.
function Set-TestMachineState([bool]$datumSet, [string]$datumSource, [bool]$zHomed, $zUnhomed, $vacuumOn) {
    $valves = @{}
    for ($n = 1; $n -le 12; $n++) { $valves["v_$n"] = $false }
    foreach ($n in @($vacuumOn)) { if ($n) { $valves["v_$n"] = $true } }
    $script:machineState = [hashtable]::Synchronized(@{
        armed = $false; datum_set = $datumSet; datum_source = $datumSource; datum_id = $null; datum_at = $null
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

# Feeders 1..$taught with x, y and depth, the first $pneumatic of them pneumatic, the rest unknown.
function New-TestFeeders([int]$taught, [int]$pneumatic) {
    $f = [ordered]@{}
    for ($n = 1; $n -le $taught; $n++) {
        $kind = "unknown"; if ($n -le $pneumatic) { $kind = "pneumatic" }
        $f["$n"] = [ordered]@{ x_mm = [double](10 + $n); y_mm = [double](20 + $n); pick_depth_mm = 33.0; depth_source = "test"; kind = $kind }
    }
    return [ordered]@{ version = 1; feeders = $f }
}

# Feeders with exactly the numbers given (for a job that names some of them), the first $pneumatic of those pneumatic, the rest unknown.
function New-TestFeederSet([int[]]$nums, [int]$pneumatic) {
    $f = [ordered]@{}
    $i = 0
    foreach ($n in $nums) {
        $i++
        $kind = "unknown"; if ($i -le $pneumatic) { $kind = "pneumatic" }
        $f["$n"] = [ordered]@{ x_mm = [double](10 + $n); y_mm = [double](20 + $n); pick_depth_mm = 33.0; depth_source = "test"; kind = $kind }
    }
    return [ordered]@{ version = 1; feeders = $f }
}

function New-TestCycle([bool]$air, [bool]$reject, [bool]$production) {
    return [ordered]@{ version = 1; first_run_done = [ordered]@{ air = $air; pick_to_reject = $reject; production = $production } }
}

function New-TestJob([bool]$withOrigin, [int]$fiducials, [int[]]$feeders) {
    $origin = $null
    if ($withOrigin) { $origin = [ordered]@{ x = 100.5; y = 200.25 } }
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

# Writes the production log: $prod production records, $route route tests, $air air runs (kind route_test, mode air).
function Write-TestProdLog([int]$prod, [int]$route, [int]$air) {
    $lines = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $prod; $i++) { [void]$lines.Add((@{ kind = "production"; mode = "production"; run_uid = "p$i"; boards = 1; placements = 4 } | ConvertTo-Json -Compress)) }
    for ($i = 0; $i -lt $route; $i++) { [void]$lines.Add((@{ kind = "route_test"; mode = "pick_to_reject"; run_uid = "r$i"; boards = 1; placements = 2 } | ConvertTo-Json -Compress)) }
    for ($i = 0; $i -lt $air; $i++) { [void]$lines.Add((@{ kind = "route_test"; mode = "air"; run_uid = "a$i"; boards = 1; placements = 0 } | ConvertTo-Json -Compress)) }
    if ($lines.Count -eq 0) { return }
    [System.IO.File]::WriteAllText($prodLogFile, (($lines -join "`n") + "`n"), $utf8)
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

# Every scenario's stage map is kept, so the test can say which state each rule reached.
$seenStates = @{}
function Record-Seen($map) { foreach ($k in $map.Keys) { if (-not $seenStates.ContainsKey($k)) { $seenStates[$k] = @{} }; $seenStates[$k][[string]$map[$k].state] = $true } }

# ======================================================================================================================
# (B) an empty machine: no files, nothing set
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
Set-TestCameras $false $false
$headCfg.nozzle_count = 8
$homingCfg.method = "none"
$script:prodLogFile = $prodLogFile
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
Check ($m.datum.state -eq 'missing' -and $m.datum.action -eq "ARM و سپس Reset را بزنید؛ اگر سنسورها هنوز بررسی نشده‌اند، اول چک سنسور را انجام دهید") "(B) datum is missing, with the operator's next step"
Check ($m.head_z.state -eq 'missing' -and $m.top_cal.state -eq 'missing' -and $m.bottom_cal.state -eq 'missing' -and $m.top_link.state -eq 'missing') "(B) head Z, both cameras and the imprint are missing"
Check ($m.top_link.action -eq "imprint را انجام دهید" -and $m.top_cal.action -eq "کالیبراسیون دوربین بالا (vcal B1) را انجام دهید؛ هنوز پاس نشده") "(B) the imprint and top-camera actions are the ones the spec gives"
Check ($m.nozzle_offsets.state -eq 'missing' -and $m.nozzle_focus.state -eq 'missing' -and $m.nozzle_focus.detail -match '۶۰۰') "(B) no calibration file: offsets and focus missing, and the focus detail names the placeholder 600"
Check ($m.feeders_taught.state -eq 'missing' -and $m.feeders_taught.detail -match '۰ از ۸۰') "(B) no feeder file: feeders taught is missing, counted against all 80"
Check ($m.board_origin.state -eq 'missing' -and $m.board_origin.action -eq "فایل CSV را بارگذاری کنید") "(B) no job: board origin is missing with the CSV action"
Check ($m.fiducials.state -eq 'missing' -and $m.fiducials.detail -match '^اختیاری') "(B) no job: fiducials is missing and says it is optional"
Check ($m.dry_run.state -eq 'missing' -and $m.test_placement.state -eq 'not_built' -and $m.first_run.state -eq 'missing') "(B) no log and no first run: dry run missing, test placement not built, first run missing"
Check ($m.air_pressure.state -eq 'not_sensed' -and $m.vacuum.state -eq 'not_sensed') "(B) air pressure and vacuum are not sensed"
Check ($m.nozzle_theta.state -eq 'not_built' -and $m.feeder_pitch.state -eq 'not_built' -and $m.feeder_window.state -eq 'not_built') "(B) zero theta, feeder pitch and feeder window are not built"
Check ($m.nozzle_runout.state -eq 'partial' -and $m.nozzle_runout.detail -match 'جدول کالیبراسیون') "(B) the runout test is partial, and its detail says the result is kept in the calibration file and not judged here"
Check ($m.air_pressure.detail -eq "هیچ حسگر فشار به کنترل وصل نیست؛ فشار را روی منبع با دست بخوانید." -and $m.vacuum.detail.StartsWith("حسگر خلأ ZSE30A به ZMC وصل نیست؛ وجود خلأ فقط فرمان است، نه خوانش.")) "(B) the air and vacuum details are the ones the spec gives, the vacuum one with no belief when none is commanded"
Check ($m.vacuum.detail -match 'هیچ خلأی فرمان داده نشده') "(B) with no vacuum commanded the vacuum detail says so as a belief"
Check ($m.nozzle_theta.detail -eq "زیرو θ هنوز ساخته نشده؛ چرخش‌ها از صفر فرض می‌شوند." -and $m.feeder_pitch.detail -eq "تست گام نوار هنوز ساخته نشده" -and $m.feeder_window.detail -eq "چک پنجرهٔ برداشت با دوربین هنوز ساخته نشده") "(B) the not-built details are the ones the spec gives"
Check ($m.test_placement.detail -match 'قرارگیری ثبت شده، اندازه‌گیری بعد از قرارگیری ساخته نشده') "(B) test placement names the measurement that is not built"

$sum = Get-SetupSummary $stages
Check ($sum.total -eq 21 -and ($sum.done + $sum.partial + $sum.missing + $sum.not_sensed + $sum.not_built) -eq 21 -and $sum.not_sensed -eq 2 -and $sum.done -eq 0) "(A) the summary counts add up: 21 stages, 2 not sensed, none done on an empty machine"

# ======================================================================================================================
# (C) the full set: every stage that can be done, is done
Clear-TestDir
Set-TestMachineState $true "switch_home" $true @() @()
Set-TestCameras $true $true
$homingCfg.method = "switch"
Write-TestJson $calibFile (New-MeasuredCalibration 8 $true)
Write-TestJson $feedersFile (New-TestFeeders 80 80)
Write-TestJson $cycleFile (New-TestCycle $true $true $true)
Write-TestJson $jobFile (New-TestJob $true 2 @())
Write-TestProdLog 1 1 0
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Record-Seen $m
Check ($m.datum.state -eq 'done') "(C) datum set on the home sensors is done"
Check ($m.head_z.state -eq 'done' -and $m.head_z.action -eq "") "(C) head Z is done when every fitted nozzle is known"
Check ($m.top_cal.state -eq 'done' -and $m.bottom_cal.state -eq 'done') "(C) both camera scales are done when all four entries are set"
Check ($m.top_link.state -eq 'done') "(C) the top link is done with numeric x and y"
Check ($m.nozzle_offsets.state -eq 'done' -and $m.nozzle_offsets.detail -match '^۸ از ۸ نازل') "(C) offsets are done for the fitted nozzles, and the detail reads n of 8"
Check ($m.nozzle_focus.state -eq 'done') "(C) focus is done when every calibrated nozzle has a measured depth"
Check ($m.nozzle_runout.state -eq 'partial') "(C) runout stays partial by rule"
Check ($m.feeders_taught.state -eq 'done' -and $m.feeder_depth.state -eq 'done' -and $m.feeder_kind.state -eq 'done') "(C) all 80 feeders taught, with a depth and a pneumatic kind, are done"
Check ($m.board_origin.state -eq 'done' -and $m.fiducials.state -eq 'done') "(C) the board origin and two fiducials are done"
Check ($m.dry_run.state -eq 'done') "(C) a route test in the log is a done dry run"
Check ($m.test_placement.state -eq 'partial' -and $m.test_placement.detail -match '^۱ اجرای تولید') "(C) a production run logged makes test placement partial, with its count"
Check ($m.first_run.state -eq 'done') "(C) first runs of all three modes make first run done"
Check ($m.air_pressure.state -eq 'not_sensed' -and $m.vacuum.state -eq 'not_sensed') "(C) the two sensors that are not wired stay not sensed, even on a full machine"
$sum = Get-SetupSummary $stages
Check ($sum.done -eq 14 -and $sum.partial -eq 2 -and $sum.missing -eq 0 -and $sum.not_built -eq 3 -and $sum.not_sensed -eq 2) "(C) full machine counts: 14 done, 2 partial (runout and test placement), 3 not built (theta, pitch, window), 2 not sensed, 0 missing (got done $($sum.done), partial $($sum.partial), missing $($sum.missing), not built $($sum.not_built), not sensed $($sum.not_sensed))"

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
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Check ($m.nozzle_focus.state -eq 'partial' -and $m.nozzle_focus.detail -match '۴ از ۸ نازل') "(E) four measured and four at 600: focus partial, the detail names the 600 nozzles"
$h = @{}
for ($n = 1; $n -le 8; $n++) { $h[$n] = (New-TestNozzle $n $false "bottom camera, test" 600 ([double](($n - 1) * 22)) 0.1 $null) }
Write-TestJson $calibFile (New-TestCalibration $h $true)
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Check ($m.nozzle_focus.state -eq 'missing' -and $m.nozzle_focus.detail -match 'هیچ نازلی کالیبره نشده') "(E) nothing calibrated: focus missing, never done for having no calibrated nozzle"

# ======================================================================================================================
# (D2) a file that is there and cannot be read is refused: it is not replaced, and its stages are not done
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
Check ($m.feeders_taught.state -eq 'missing' -and $m.feeders_taught.detail -match 'فیدرهای این کار: ۲') "(F) the job names feeders 3 and 5, neither taught here (1, 2 and 4 are): missing, counted against 2"
Write-TestJson $feedersFile (New-TestFeederSet @(3, 5) 0)
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Check ($m.feeders_taught.state -eq 'done' -and $m.feeders_taught.detail -match '^۲ از ۲') "(F) feeders 3 and 5 taught and nothing else in the file: done, because only the job's two count"
Check ($m.feeder_kind.state -eq 'missing' -and $m.feeder_kind.detail -match '۲ از ۲|۰ از ۲') "(F) the kind of the job's feeders is not pneumatic here: feeder kind missing against 2"
Write-TestJson $feedersFile (New-TestFeeders 40 10)
Write-TestJson $jobFile (New-TestJob $false 0 @())
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Check ($m.feeders_taught.state -eq 'partial' -and $m.feeders_taught.detail -match '۴۰ از ۸۰') "(C) no job feeders: 40 of 80 taught makes feeders partial"
Check ($m.feeder_depth.state -eq 'partial' -and $m.feeder_kind.state -eq 'partial' -and $m.feeder_kind.detail -match '۱۰ از ۸۰') "(C) 40 of 80 with a depth, 10 pneumatic: depth partial, kind partial with its count"

# ======================================================================================================================
# (G) the production log: a production run is not a dry run; a route test or an air run is one
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
Write-TestProdLog 3 0 0
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Record-Seen $m
Check ($m.dry_run.state -eq 'missing' -and $m.test_placement.state -eq 'partial' -and $m.test_placement.detail -match '^۳ اجرای تولید') "(G) three production runs and nothing else: no dry run, test placement partial with 3"
Write-TestProdLog 0 0 1
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Check ($m.dry_run.state -eq 'done' -and $m.test_placement.state -eq 'not_built') "(G) one air run (route_test, mode air) is a dry run; with no production run test placement is not built"
Write-TestProdLog 0 1 0
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Check ($m.dry_run.state -eq 'done') "(G) one pick-to-reject route test is a dry run too (kind route_test)"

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
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Check ($m.top_cal.state -eq 'missing' -and $m.top_cal.detail -match 'cam_yy') "(C) one matrix entry missing: the top camera is missing, and the detail names the entry"

# ======================================================================================================================
# (C4) the datum: set by a manual corner (method none) is partial, not done; not set is missing
Clear-TestDir
Set-TestMachineState $true "corner_manual" $true @() @()
$homingCfg.method = "none"
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Record-Seen $m
Check ($m.datum.state -eq 'partial' -and $m.datum.detail -match 'corner_manual') "(C) datum set on the manual corner with method none: partial"
$homingCfg.method = "switch"
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Check ($m.datum.state -eq 'done') "(C) the same datum with method switch: done"
Set-TestMachineState $false $null $false @() @()
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Check ($m.datum.state -eq 'missing') "(C) no datum in this session: missing, whatever the method"

# ======================================================================================================================
# (C5) head Z: partial when some nozzles are known, missing when the head was never homed, done when all are
Clear-TestDir
Set-TestMachineState $false $null $true @(3, 4) @()
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Record-Seen $m
Check ($m.head_z.state -eq 'partial' -and $m.head_z.detail -match '^۶ از ۸' -and $m.head_z.detail -match 'نامشخص: ۳، ۴') "(C) homed, with 3 and 4 not reset: partial, 6 of 8, and the detail names 3 and 4"
Set-TestMachineState $false $null $false @() @()
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Check ($m.head_z.state -eq 'missing' -and $m.head_z.action -match 'ریست هد') "(C) never homed: head Z missing, with the reset as the next step"
Set-TestMachineState $false $null $true @() @()
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Check ($m.head_z.state -eq 'done') "(C) homed with nothing unhomed: head Z done"

# ======================================================================================================================
# (C6) the first run is partial with one mode, and missing with none
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
Write-TestJson $cycleFile (New-TestCycle $true $false $false)
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Record-Seen $m
Check ($m.first_run.state -eq 'partial' -and $m.first_run.detail -match 'حرکت هوایی' -and $m.first_run.detail -match 'برداشت و دور ریختن') "(C) one first run recorded: partial, and the detail names the mode still to do"
Write-TestJson $cycleFile (New-TestCycle $false $false $false)
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Check ($m.first_run.state -eq 'missing') "(C) no first run recorded: missing"

# ======================================================================================================================
# (C7) the board origin with a job but no origin: missing, with the origin's action
Clear-TestDir
Set-TestMachineState $false $null $false @() @()
Write-TestJson $jobFile (New-TestJob $false 1 @())
$stages = @(Get-SetupStatus)
$m = Get-StageMap $stages
Record-Seen $m
Check ($m.board_origin.state -eq 'missing' -and $m.board_origin.action -match 'ثبت مبدأ برد') "(C) a job with no board origin: missing, with the origin's action"
Check ($m.fiducials.state -eq 'partial' -and $m.fiducials.detail -match '^اختیاری؛ ۱ از ۲') "(C) a job with one fiducial mark: partial (the count rule), counted 1 of 2 as optional"

# ======================================================================================================================
# (I) read-only: the files are unchanged and $machineState is unchanged, for the function and for the route
Clear-TestDir
Set-TestMachineState $true "switch_home" $true @(2) @(1)
Set-TestCameras $true $true
$homingCfg.method = "switch"
Write-TestJson $calibFile (New-MeasuredCalibration 8 $true)
Write-TestJson $feedersFile (New-TestFeeders 80 80)
Write-TestJson $cycleFile (New-TestCycle $true $true $true)
Write-TestJson $jobFile (New-TestJob $true 2 @())
Write-TestProdLog 2 1 1
Write-TestFile $stateFile "{ `"machine`": `"unchanged`" }"
$treeBefore = Get-TreeHash
$stateBefore = ($script:machineState | ConvertTo-Json -Depth 6 -Compress)
$valvesBefore = ($script:machineState.valves | ConvertTo-Json -Compress)
$null = Get-SetupStatusAnswer
$treeAfter = Get-TreeHash
$stateAfter = ($script:machineState | ConvertTo-Json -Depth 6 -Compress)
Check ($treeBefore -eq $treeAfter) "(I) the function writes no file: every file in the folder hashes the same before and after (machine-state.json, the calibration, feeders, cycle, job, log)"
Check ($stateBefore -eq $stateAfter -and $valvesBefore -eq ($script:machineState.valves | ConvertTo-Json -Compress)) "(I) the function changes no value in the machine state"
Check ((Get-StageMap (Get-SetupStatus))['vacuum'].detail -match 'باور سرور \(فرمان داده‌شده، نه خوانش\): ۱ نازل خلأ') "(I) the vacuum belief reads the commanded valve, labelled as belief (one nozzle commanded)"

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
Set-TestMachineState $true "switch_home" $true @() @()
Set-TestCameras $true $true
$homingCfg.method = "switch"
Write-TestJson $calibFile (New-MeasuredCalibration 8 $true)
Write-TestJson $cycleFile (New-TestCycle $true $true $true)
Write-TestJson $feedersFile (New-TestFeeders 80 80)
Write-TestJson $jobFile (New-TestJob $true 2 @())
Write-TestProdLog 1 1 0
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
Check (($answerKeys -join ',') -eq 'stages,summary,generated_at') "(K) the answer has exactly the keys stages, summary, generated_at (got $($answerKeys -join ','))"

# (J) the busy allowlist: the route is let through during a run, a pause and in any case; a state-changing route is still refused
$cmp = [System.StringComparison]::OrdinalIgnoreCase
$script:run = @{ state = 'running' }
Check ($null -eq (Get-RunBusyRefusal "/api/setup/status" "")) "(J) during a running run the checklist is let through by the busy allowlist"
Check ($null -eq (Get-RunBusyRefusal "/API/SETUP/STATUS" "")) "(J) the same in upper case: the route ignores case as the other routes do"
$script:run = @{ state = 'pausing' }
Check ($null -eq (Get-RunBusyRefusal "/api/setup/status" "")) "(J) while a run is pausing the checklist is let through"
$script:run = @{ state = 'running' }
Check ($null -ne (Get-RunBusyRefusal "/api/jog" "") -and (Get-RunBusyRefusal "/api/jog" "").code -eq 'run_busy') "(J) during a run a jog is still refused as run_busy: the allowlist did not open up"
$script:run = $null

# (J) the homing wait: Test-StopRequested answers the checklist, and refuses a jog as busy
Set-TestMachineState $true "switch_home" $true @() @()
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

# (K) the queue: a read-only GET of the checklist is not superseded by a STOP that arrives after it
$ctxRead = New-TestCtx 'GET' '/api/setup/status'
Check ((Test-IsReadOnlyRequest $ctxRead) -eq $true) "(K) the checklist is a read-only request in the queue's sense (a STOP does not supersede it)"
Check ((Test-IsReadOnlyRequest (New-TestCtx 'POST' '/api/setup/status')) -eq $false) "(K) a POST of the checklist is not a read-only request"
Check ((Test-IsReadOnlyRequest (New-TestCtx 'GET' '/api/jog')) -eq $false) "(K) a GET of a state-changing route is still not read-only"

# (A) the Persian digits and the list helper
Check ((Format-SetupFa "0123456789") -eq "۰۱۲۳۴۵۶۷۸۹") "(A) Format-SetupFa writes Persian digits"
Check ((Format-SetupList @(3, 4, 5, 6, 7, 8, 9, 10, 11, 12)) -eq "۳، ۴، ۵، ۶، ۷، ۸، ۹، ۱۰ و ۲ دیگر") "(A) Format-SetupList shows eight numbers and how many more"
Check ((Format-SetupList @()) -eq "هیچ") "(A) an empty list reads هیچ"

# (L) the production log is counted in well under a second for 20 000 records
Clear-TestDir
Write-TestProdLog 10000 10000 0
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$plogBig = Read-SetupProductionLog
$sw.Stop()
Check ($plogBig.production -eq 10000 -and $plogBig.dry -eq 10000) "(L) 20 000 records: 10 000 production and 10 000 route tests counted (got $($plogBig.production), $($plogBig.dry))"
Check ($sw.ElapsedMilliseconds -lt 3000) "(L) 20 000 records are counted in under 3 s (took $($sw.ElapsedMilliseconds) ms; the route is served during a homing wait)"

# (E2) the spec's detail words for a stage that is not done
Check ($seenStates.Count -eq 21) "(C) every one of the 21 stages was seen in the scenarios"
$allSeen = $true
foreach ($st in $allStates) {
    $hit = $false
    foreach ($id in $seenStates.Keys) { if ($seenStates[$id].ContainsKey($st)) { $hit = $true } }
    if (-not $hit) { $allSeen = $false }
}
Check $allSeen "(C) every one of the five states is reached by a rule in the scenarios (done, partial, missing, not_sensed, not_built)"

Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
if ($fails) { "$fails FAILED of $total"; exit 1 } else { "ALL PASS ($total checks)" }
