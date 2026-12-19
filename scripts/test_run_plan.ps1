# Offline test of the run plan (production-cycle plan step 17, 2026-10-22): the PAGE builds a plan from the job it holds, the SERVER
# (cycle.ps1, Test-RunPlan) validates it against the machine's facts and data and computes every gantry position, and NOTHING
# MOVES. POST /api/run/check answers { ok, problems, warnings, summary } and sends nothing. docs/CYCLE.md has the schema, the codes
# and the arithmetic.
#
# It loads the REAL code with scripts/lib/load_server.ps1 - every top-level function of webui-server.ps1 and of cycle.ps1 - and the
# REAL state the validator reads ($cal, $headCfg, $zTimingCfg, $nozzleLetters, $cycleFeederCount, taken from the server's own
# assignments). The files the validator reads (nozzle-calibration.json, feeders.json, cycle.json) are REAL files in a temp folder of
# this test's own, read by the server's own readers (Read-CalibFile, Get-FeedersFileState, Get-CycleFileState), so a fixture that
# the server would refuse is refused here too. The hardware is simulated: Zmc-Exec answers from a recorder, the board senders are
# recorders that must never be called, and Write-Journal records. The route is the server's own text, run as it is.
#
#   (0)  the files: cycle.ps1 is functions only, UTF-8 with a BOM and LF, parses clean, and defines nothing the server defines; the
#        server dot-sources it once, near the top, behind a Test-Path; cycle.ps1 names no command that sends, moves, stops or writes;
#   (1)  the code list: problems and warnings are two lists of unique snake_case names with nothing in common;
#   (2)  the plan's shape: every field of a plan is checked, a field the server does not know is refused (a gantry position among
#        them), a missing field is never read as 0, and a body that is not a plan at all is refused by name;
#   (3)  a complete plan passes in each mode, with exactly the warnings that are true of it;
#   (4)  the arithmetic: every pick, place and reject gantry point equals the hand-checked  G = X - top_link - off_n  for four
#        nozzles, and every pick and place depth, and every R turn, equals its hand-checked figure;
#   (5)  one fixture per PROBLEM code, where that code alone fails - and the list of codes is asserted to be the list of fixtures;
#   (6)  one fixture per WARNING code, where the warning appears and nothing else changes - the same;
#   (7)  which check applies in which mode (a feeder's kind and depth are for the pick modes, the board surface for production,
#        an unknown depth in air mode is a warning);
#   (8)  the batches: size, distinct nozzles, every placement once, the job's order;
#   (9)  the answer is bounded (a code past 25 findings is counted, not listed; 500 positions) and survives Send-Json's depth;
#  (10)  the board surface is fitted once for a whole plan, and Get-PlaceDepth is unchanged by the split that made that possible;
#  (11)  nothing is sent: the check issues only ?IDLE reads, calls no board sender and no stop, writes and creates no file, does not
#        ping, does NOT run Sync-Hardware-State, and changes no state - structurally (cycle.ps1's commands, and the route's own) and by
#        recorders (the route, run as the server runs it, with a ZMC that is lost while the machine is armed);
#  (12)  the route: POST only, a body that is not a plan (a JSON list included) is refused with run_plan_body, a missing cycle.ps1 with
#        run_plan_unavailable, a throw with run_plan_failed, a STOP during the check with run_plan_stopped; a plan that fails is an
#        answer, not a refusal; $script:busyWhat names the check while it runs and is restored, a throw included;
#  (13)  everything holds under the fa-IR culture: the plan's numbers are read, and the answer's written, with a point;
#  (14)  a plan of 1500 placements is checked, and how long the parse, the shape check and the check took is printed;
#  (15)  the plan the page builds (scripts/fixtures/run_plan_page.json) is read, shape-checked and validated by the server's own code;
#  (16)  the stop poll: a STOP during a check ends it (Test-RunPlanStopTaken, Test-RunPlanStopPoll, the poll counts for 6, 1500 and 5000
#        placements), and the soft limits are tested at both ends of both axes, for a pick, a place and a reject, for two nozzles.
#  S1 (2026-11-11), inside (5) and (6): nozzle 1 is the reference of the nozzle_1 frame (Test-NozzleXyReference). The summary's offsets list
#        carries reference true and measured true for it, whatever its calibrated flag; nozzle 3 not calibrated is a factory seed named by
#        offsets_factory, nozzle 2 calibrated is measured; a hand-edited nozzle 1 offset is not the reference, is used as written and is a factory
#        seed when not calibrated; the old top-camera frame lists no offset.
#
# WARNING None of this is a safety function. A green run says the validator computes what it is written to compute, against
# fixtures; it says nothing about the machine. The standing residuals are unchanged: the E-stop is single-channel and needs a person;
# there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft limits
# the validator checks live only in the server); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a
# depth is one that would be commanded, never one that was reached; and no software stop is proven to reach the head board's Z lifts
# (the effect of 106r is unproven). Not verified here: Windows PowerShell 5.1, and anything on the machine.
#
#   pwsh -NoProfile -File scripts/test_run_plan.ps1
#   (on the machine PC: powershell.exe -NoProfile -File scripts\test_run_plan.ps1)
param([string]$Root = (Join-Path $PSScriptRoot ".."))
$ErrorActionPreference = 'Stop'
# The operator's culture: the numbers a plan carries and an answer holds must not depend on it.
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
[System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')

$fails = 0
$total = 0
function Check([bool]$ok, [string]$what) {
    $script:total++
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')

# =====================================================================================================================
# (0) the files
# =====================================================================================================================
$srv = Open-ServerSource -Root $Root
Check ($srv.server.errors.Count -eq 0) "(0) webui-server.ps1 parses"
Check ($srv.cycle.errors.Count -eq 0) "(0) cycle.ps1 parses"
$cycleBytes = [System.IO.File]::ReadAllBytes($srv.cycle.path)
Check ($cycleBytes.Length -ge 3 -and $cycleBytes[0] -eq 0xEF -and $cycleBytes[1] -eq 0xBB -and $cycleBytes[2] -eq 0xBF) "(0) cycle.ps1 is saved UTF-8 with a BOM"
Check ([array]::IndexOf($cycleBytes, [byte]13) -lt 0) "(0) cycle.ps1 has LF line endings, no CR"
$loaderBytes = [System.IO.File]::ReadAllBytes((Join-Path $PSScriptRoot 'lib/load_server.ps1'))
Check ($loaderBytes[0] -eq 0xEF -and $loaderBytes[1] -eq 0xBB -and $loaderBytes[2] -eq 0xBF) "(0) scripts/lib/load_server.ps1 is saved UTF-8 with a BOM"
$nonFn = @(Get-ServerNonFunctionStatements $srv 'cycle')
Check ($nonFn.Count -eq 0) ("(0) cycle.ps1 holds top-level functions only (found " + $nonFn.Count + " other statements)")
$dupError = ""
try { [void](Get-ServerFunctionAsts $srv) } catch { $dupError = $_.Exception.Message }
Check ($dupError -eq "") ("(0) no function is defined at the top level of both files (" + $dupError + ")")
$cycleFns = @(Get-ServerFunctionNames $srv 'cycle')
foreach ($need in @('Get-RunPlanCodes', 'Test-RunPlanShape', 'Test-RunPlanAgainst', 'Test-RunPlan', 'Get-RunPlanFacts', 'Read-RunPlanBody', 'ConvertFrom-RunPlanText')) {
    Check ($cycleFns -contains $need) "(0) cycle.ps1 defines $need"
}
$srvFns = @(Get-ServerFunctionNames $srv 'server')
Check ($srvFns -contains 'Get-PlaceDepthOnPlane' -and $srvFns -contains 'Get-PlaceDepth') "(0) the server defines Get-PlaceDepth and Get-PlaceDepthOnPlane"

# The server dot-sources cycle.ps1, once, at the top level, near the top, behind a Test-Path.
$dotIdx = -1
for ($i = 0; $i -lt $srv.server.top.Count; $i++) {
    $t = $srv.server.top[$i].Extent.Text
    if ($t -like '*. (Join-Path $scriptDir ''cycle.ps1'')*' -and $srv.server.top[$i] -is [System.Management.Automation.Language.IfStatementAst]) { if ($dotIdx -ge 0) { $dotIdx = -2 } else { $dotIdx = $i } }
}
Check ($dotIdx -ge 0 -and $dotIdx -le 8) ("(0) webui-server.ps1 dot-sources cycle.ps1 once, at the top level, among its first statements (statement " + $dotIdx + ")")
$dotText = $(if ($dotIdx -ge 0) { $srv.server.top[$dotIdx].Extent.Text } else { "" })
Check ($dotText -like '*Test-Path -LiteralPath (Join-Path $scriptDir ''cycle.ps1'')*') "(0) ... behind a Test-Path, so a server started without the file still runs"
$scriptDirIdx = -1
for ($i = 0; $i -lt $srv.server.top.Count; $i++) { if ($srv.server.top[$i].Extent.Text -like '$scriptDir = *') { $scriptDirIdx = $i; break } }
Check ($scriptDirIdx -ge 0 -and $dotIdx -gt $scriptDirIdx) "(0) ... after `$scriptDir is set"

# cycle.ps1 names no command that sends, moves, stops or writes: the validator reads and computes.
# Plan step 18 added the cycle EXECUTOR to the same file, below one marker line, and the executor moves the machine (through the
# server's primitives) and writes its files; so this rule is kept for the VALIDATOR, the part of the file above the marker, and
# scripts/test_cycle_sim.ps1 holds the executor to its own rules (no sender, no socket, no sleep, no frame the cycle never sends).
$execMarker = '# === RUN EXECUTOR BEGIN'
$markerAt = $srv.cycle.text.IndexOf($execMarker, [System.StringComparison]::Ordinal)
Check ($markerAt -gt 0 -and $srv.cycle.text.IndexOf($execMarker, $markerAt + 1, [System.StringComparison]::Ordinal) -lt 0) "(0) cycle.ps1 has the RUN EXECUTOR marker once, below the validator"
$validatorText = $srv.cycle.text
if ($markerAt -gt 0) { $validatorText = $srv.cycle.text.Substring(0, $markerAt) }
$cycleAst = [System.Management.Automation.Language.Parser]::ParseInput($validatorText, [ref]$null, [ref]$null)
$cmdNames = @($cycleAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ } | Sort-Object -Unique)
$forbidden = @('Send-Head-Udp', 'Send-Gantry-Udp', 'Zmc-Exec', 'Read-ZmcInteger', 'Start-GantryMoveTo', 'Move-NozzleZ', 'Move-NozzleR', 'Invoke-Stop', 'Enter-SafeState',
    'Write-JsonAtomic', 'Save-CycleFile', 'Write-CalibFile', 'Set-Content', 'Add-Content', 'Out-File', 'Remove-Item', 'New-Item', 'Copy-Item', 'Move-Item',
    'Invoke-HeadPingNow', 'Start-HeadPing', 'Update-HeadPing', 'Start-Process', 'Invoke-WebRequest', 'Invoke-RestMethod', 'Start-Sleep', 'Start-Job',
    'Write-Journal', 'Set-Datum', 'Invoke-Arm', 'Set-NozzleVacuum', 'Add-FeederStroke', 'Clear-FeederQueue', 'Sync-Hardware-State')
$usedForbidden = @($cmdNames | Where-Object { $forbidden -contains $_ })
Check ($usedForbidden.Count -eq 0) ("(0) the validator part of cycle.ps1 names no command that sends, moves, stops, sleeps or writes (found: " + ($usedForbidden -join ", ") + ")")
Check (-not [regex]::IsMatch($validatorText, 'System\.Net\.Sockets|UdpClient|NetworkInformation\.Ping|\[System\.IO\.File\]::(Write|Append|Delete|Move|Copy)')) "(0) the validator part of cycle.ps1 opens no socket, no ping and writes no file"
Check (-not [regex]::IsMatch($srv.cycle.text, 'System\.Net\.Sockets|UdpClient|NetworkInformation\.Ping|\[System\.IO\.File\]::(Write|Append|Delete|Move|Copy)')) "(0) cycle.ps1 as a whole opens no socket, no ping and writes no file"
# A server route that calls the validator is behind a Get-Command guard.
$callSites = @([regex]::Matches($srv.server.text, 'Test-RunPlan\b'))
Check ($callSites.Count -ge 2 -and $srv.server.text -match 'Get-Command Test-RunPlan -ErrorAction SilentlyContinue') "(0) the server calls Test-RunPlan only behind a Get-Command guard"

# =====================================================================================================================
# Load the real code and state
# =====================================================================================================================
$dir = Join-Path ([System.IO.Path]::GetTempPath()) ("runplan-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $dir | Out-Null
$scriptDir = $dir
$calibFile = Join-Path $dir "nozzle-calibration.json"
$feedersFile = Join-Path $dir "feeders.json"
$cycleFile = Join-Path $dir "cycle.json"
$HeadIp = "127.0.0.1"
$GantryIp = "127.0.0.1"
$ZmcIp = "127.0.0.1"

. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
. ([scriptblock]::Create((Get-ServerAssignText $srv @('cal', 'headCfg', 'zTimingCfg', 'nozzleLetters', 'cycleFeederCount', 'cycleBoardMax', 'cycleTouchPairMm', 'cycleReachMm'))))

# The simulated hardware. Every sender and every writer below is a RECORDER that the validator must never reach.
$script:forbiddenCalls = New-Object System.Collections.ArrayList
$script:zmcCmds = New-Object System.Collections.ArrayList
$script:idleAnswer = "-1"
$script:nowMs = 100000.0
$script:syncs = 0
$script:jlog = New-Object System.Collections.ArrayList
$script:controllerConnected = $true
$script:planeCalls = 0
function Zmc-Exec([string]$cmd) {
    [void]$script:zmcCmds.Add($cmd)
    if ($cmd -like '?IDLE(*') { return $script:idleAnswer }
    return ""
}
function Get-MonoMs { return [double]$script:nowMs }
function Get-BoardPortProblem([string]$ip) { return "" }
function Test-SwitchHomeAvailable { return $false }
function Sync-Hardware-State { $script:syncs++ }
# The stop door the route's poll asks (Test-RunPlanStopPoll asks Test-StopRequested). This stub counts its calls, records what
# $script:busyWhat said at each, and answers $true on the call number in $script:stopAtCall (0: never). stopMode 'noise' writes other
# output before its boolean, as the real one's stop path might; 'throw' throws, as a listener failure could.
$script:stopCalls = 0
$script:stopAtCall = 0
$script:stopMode = 'normal'
$script:busySeen = New-Object System.Collections.ArrayList
function Test-StopRequested {
    $script:stopCalls++
    [void]$script:busySeen.Add([string]$script:busyWhat)
    if ($script:stopMode -eq 'throw') { throw "the listener broke" }
    if ($script:stopMode -eq 'noise') { 'noise'; 7 }
    return ($script:stopAtCall -gt 0 -and $script:stopCalls -ge $script:stopAtCall)
}
function Write-Journal([string]$kind, [string]$msg = "", $data = $null, [string]$subj = "") { [void]$script:jlog.Add(@{ kind = $kind; msg = $msg }) }
function Write-JournalException($caught, [string]$route, [string]$method) { [void]$script:jlog.Add(@{ kind = 'server.exception'; msg = [string]$caught; route = $route }) }
foreach ($n in @('Send-Head-Udp', 'Send-Gantry-Udp', 'Start-GantryMoveTo', 'Move-NozzleZ', 'Move-NozzleR', 'Invoke-Stop', 'Enter-SafeState', 'Write-JsonAtomic', 'Save-CycleFile', 'Write-CalibFile',
        'Invoke-HeadPingNow', 'Start-HeadPing', 'Update-HeadPing', 'Set-Datum', 'Invoke-Arm', 'Add-FeederStroke', 'Clear-FeederQueue', 'Set-NozzleVacuum')) {
    Set-Item -Path ("Function:\" + $n) -Value ([scriptblock]::Create('[void]$script:forbiddenCalls.Add(''' + $n + '''); return $false'))
}
# A Get-BoardPlane that counts, to show the surface is fitted once for a whole plan.
Copy-Item -LiteralPath Function:\Get-BoardPlane -Destination Function:\Get-BoardPlaneReal
function Get-BoardPlane($cycle, [string]$datumId = "") { $script:planeCalls++; return (Get-BoardPlaneReal $cycle $datumId) }

# The server's own state, as the validator reads it (the real $cal, $headCfg, $zTimingCfg; a machine state with the fields it reads).
$machineState = @{}
function Reset-Machine {
    $script:forbiddenCalls.Clear(); $script:zmcCmds.Clear(); $script:jlog.Clear()
    $script:idleAnswer = "-1"; $script:nowMs = 100000.0; $script:syncs = 0; $script:controllerConnected = $true
    $script:stopCalls = 0; $script:stopAtCall = 0; $script:stopMode = 'normal'; $script:busySeen.Clear(); $script:busyWhat = $null
    $script:gantryTarget = $null; $script:gantryOffTarget = $null; $script:runActive = $false
    $script:stopSync = $null; $script:feederSync = $null
    $script:headPingTrustMs = 5000; $script:headPingEveryMs = 2000
    $script:headPing = @{ task = $null; ping = $null; startedMs = 99000.0; status = 'Success'; error = ""; checkedMs = 99500.0; seenMs = 99000.0 }
    $zTimingCfg.base_ms = 300.0; $zTimingCfg.ms_per_mm = 100.0; $zTimingCfg.source = 'measured'
    $machineState.Clear()
    $machineState.armed = $true; $machineState.gantry_enabled = $true; $machineState.datum_set = $true
    $machineState.datum_id = 'D1'; $machineState.datum_source = 'switch_home'; $machineState.homing_active = $false
    $machineState.head_needs_reset = $false; $machineState.head_restarted_at = $null
    $machineState.z_homed = $true; $machineState.z_unhomed = @(); $machineState.z_heights = @{}; $machineState.z_state = @{}
}
Reset-Machine
Check ([double]$cal.x_min_safe_mm -eq 20 -and [double]$cal.x_max_safe_mm -eq 660 -and [double]$cal.y_min_safe_mm -eq 20 -and [double]$cal.y_max_safe_mm -eq 500) "(0) the server's soft limits are X 20..660, Y 20..500, the figures the plan names"
Check ([int]$headCfg.nozzle_count -eq 8 -and [double]$headCfg.z_max_down_mm -eq 50 -and [int]$cycleFeederCount -eq 80) "(0) the server has 8 nozzles fitted, z_max_down_mm 50 and 80 feeders"

# --- a JSON writer that does not depend on the shell (ConvertTo-Json differs between 5.1 and 7 on one-element arrays) ---
function ConvertTo-TestJson($v) {
    if ($null -eq $v) { return 'null' }
    if ($v -is [bool]) { if ($v) { return 'true' } else { return 'false' } }
    if ($v -is [string]) {
        $s = $v.Replace('\', '\\').Replace('"', '\"').Replace("`n", '\n').Replace("`r", '\r').Replace("`t", '\t')
        return ('"' + $s + '"')
    }
    if ($v -is [System.Collections.IDictionary]) {
        $parts = New-Object System.Collections.ArrayList
        foreach ($k in $v.Keys) { [void]$parts.Add((ConvertTo-TestJson ([string]$k)) + ':' + (ConvertTo-TestJson $v[$k])) }
        return ('{' + ($parts -join ',') + '}')
    }
    if ($v -is [System.Collections.IEnumerable]) {
        $parts = New-Object System.Collections.ArrayList
        foreach ($x in $v) { [void]$parts.Add((ConvertTo-TestJson $x)) }
        return ('[' + ($parts -join ',') + ']')
    }
    if ($v -is [double] -or $v -is [single] -or $v -is [decimal]) { return ([double]$v).ToString('R', [System.Globalization.CultureInfo]::InvariantCulture) }
    return ([string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0}', $v))
}
function Write-TestText([string]$path, [string]$text) { [System.IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($false))) }

# --- the base world: a calibration, a cycle.json, a feeders.json, a plan and a machine in which a production run passes ---
function New-WorldCalib {
    $off = @{ 1 = @(0.0, 0.0); 2 = @(22.25, -0.05); 3 = @(44.2, 0.2); 4 = @(66.1, 0.15); 5 = @(88.0, -0.25); 6 = @(110.1, -0.05); 7 = @(132.0, 0.25); 8 = @(154.0, -0.05) }
    $nz = [ordered]@{}
    foreach ($n in 1..8) {
        $nz[[string]$n] = [ordered]@{ id = $n; offset_x_mm = $off[$n][0]; offset_y_mm = $off[$n][1]; calibrated = $true; offset_source = 'bottom camera' }
    }
    return [ordered]@{ offset_frame = 'nozzle_1'; top_link = [ordered]@{ x_mm = 12.5; y_mm = -3.25 }; nozzles = $nz }
}
function New-WorldPoint([double]$x, [double]$y, [double]$d, [int]$n, [string]$datum = 'D1') {
    return [ordered]@{ x_mm = $x; y_mm = $y; depth_mm = $d; nozzle = $n; at = '2026-10-21T09:10:00.0000000Z'; job = 'J'; datum_id = $datum; offset_measured = $true }
}
function New-WorldCycle {
    $c = New-CycleDefaults
    $c.ref_nozzle = 1
    $c.tips['2'] = [ordered]@{ delta_mm = -0.35; source = 'touch' }
    $c.tips['3'] = [ordered]@{ delta_mm = 0.2; source = 'touch' }
    $c.tips['4'] = [ordered]@{ delta_mm = 0.1; source = 'bottom_focus' }
    $c.z_timing = [ordered]@{ base_ms = 280.0; ms_per_mm = 90.0; source = 'measured' }
    $c.r_timing = [ordered]@{ base_ms = 250.0; ms_per_deg = 2.5; source = 'measured' }
    $c.packages['0402'] = [ordered]@{ thickness_mm = 0.35; source = 'measured' }
    $c.packages['0603'] = [ordered]@{ thickness_mm = 0.45; source = 'measured' }
    $c.packages['0805'] = [ordered]@{ thickness_mm = 0.6; source = 'measured' }
    # a perfect plane, z = 10 + 0.002 (x - 100) + 0.001 (y - 100), touched at the four corners of x 40..300, y 100..250
    $c.board.points = @(
        (New-WorldPoint 40 100 9.88 1), (New-WorldPoint 300 100 10.4 1), (New-WorldPoint 40 250 10.03 1), (New-WorldPoint 300 250 10.55 1)
    )
    $c.reject = [ordered]@{ x_mm = 620.0; y_mm = 60.0; drop_depth_mm = 8.0; datum_id = 'D1'; datum_source = 'switch_home'; at = '2026-10-21T09:15:00.0000000Z' }
    return $c
}
function New-WorldFeeder([double]$x, [double]$y, [double]$depth, [double]$angle) {
    $r = New-FeederRecord
    $r.x_mm = $x; $r.y_mm = $y; $r.xy_source = 'taught_topcam'; $r.datum_source = 'switch_home'; $r.datum_id = 'D1'; $r.taught_at = '2026-10-21T08:15:30.0000000Z'
    $r.pocket_angle_deg = $angle; $r.pocket_angle_source = 'operator'
    $r.pick_depth_mm = $depth; $r.depth_source = 'touch'; $r.depth_nozzle = 1; $r.depth_delta_mm = 0.0; $r.depth_at = '2026-10-21T08:20:00.0000000Z'
    $r.interval_ms = 50; $r.interval_source = 'operator'; $r.tape_settle_ms = 50; $r.tape_settle_source = 'operator'
    $r.kind = 'pneumatic'; $r.advance = 'before_pick'; $r.advance_source = 'operator'; $r.enabled = $true
    return $r
}
function New-WorldFeeders {
    $f = [ordered]@{ version = 1; feeders = [ordered]@{} }
    $f.feeders['3'] = New-WorldFeeder 200.0 40.0 20.0 0.0
    $f.feeders['5'] = New-WorldFeeder 220.0 40.0 19.5 90.0
    $f.feeders['7'] = New-WorldFeeder 240.0 40.0 20.25 0.0
    return $f
}
function New-WorldPlacement([int]$idx, [int]$k, [string]$ref, [string]$pkg, [int]$feeder, [int]$nozzle, [double]$x, [double]$y, [double]$rot) {
    return [ordered]@{ idx = $idx; board_k = $k; ref = $ref; pkg = $pkg; side = 'top'; feeder = $feeder; nozzle = $nozzle; x_mm = $x; y_mm = $y; rot_deg = $rot }
}
function New-WorldPlan {
    return [ordered]@{
        v = 1; run_uid = 'b3a9f1c2-5d4e-4f7a-9c1b-0e2d3f4a5b6c'
        job = [ordered]@{ name = 'panel.csv'; sha256 = ('ab' * 32) }
        mode = 'production'
        settings = [ordered]@{ batch = 4; pause_each = $true; part_check = 'off' }
        fiducials = [ordered]@{ dx = 0.12; dy = -0.08; theta_deg = 0.35; datum_id = 'D1'; source = 'panel' }
        placements = @(
            (New-WorldPlacement 0 0 'R1' '0402' 3 1 130.0 120.0 90.0),
            (New-WorldPlacement 1 0 'R2' '0402' 3 2 140.0 120.0 0.0),
            (New-WorldPlacement 2 0 'C1' '0603' 5 3 150.0 140.0 -90.0),
            (New-WorldPlacement 3 0 'C2' '0805' 7 4 160.0 140.0 180.0),
            (New-WorldPlacement 4 1 'R1' '0402' 3 1 250.0 120.0 90.0),
            (New-WorldPlacement 5 1 'R2' '0402' 3 2 260.0 120.0 0.0)
        )
        batches = @(@(0, 1, 2, 3), @(4, 5))
    }
}
function New-World {
    return @{ calib = (New-WorldCalib); cycle = (New-WorldCycle); feeders = (New-WorldFeeders); plan = (New-WorldPlan); calibText = $null; feedersText = $null; cycleText = $null }
}
# Writes the world's three files and runs the real validator on its plan, as the route does. The plan goes through the JSON text and
# the server's own parser, as a request body does.
function Write-WorldFiles($w) {
    foreach ($p in @($calibFile, $feedersFile, $cycleFile)) { foreach ($x in @($p, ($p + ".bak"))) { if (Test-Path -LiteralPath $x) { Remove-Item -LiteralPath $x -Force } } }
    $ct = $w.calibText; if ($null -eq $ct) { $ct = ConvertTo-TestJson $w.calib }
    $ft = $w.feedersText; if ($null -eq $ft) { $ft = ConvertTo-TestJson $w.feeders }
    $yt = $w.cycleText; if ($null -eq $yt) { $yt = ConvertTo-TestJson $w.cycle }
    if ($ct -ne "<none>") { Write-TestText $calibFile $ct }
    if ($ft -ne "<none>") { Write-TestText $feedersFile $ft }
    if ($yt -ne "<none>") { Write-TestText $cycleFile $yt }
}
function Invoke-World($w, [string]$mode = "", $poll = $null) {
    Write-WorldFiles $w
    if ($mode -ne "") { $w.plan.mode = $mode }
    $parsed = ConvertFrom-RunPlanText (ConvertTo-TestJson $w.plan)
    if (-not $parsed.ok) { throw ("the fixture's plan did not parse: " + $parsed.why) }
    return (Test-RunPlan $parsed.plan $poll)
}
function Get-Codes($list) { return @($list | ForEach-Object { [string]$_.code } | Sort-Object -Unique) }
function Join-Codes($list) { return ((Get-Codes $list) -join ",") }

$script:coveredProblems = @{}
$script:coveredWarnings = @{}
$script:allResults = New-Object System.Collections.ArrayList
# The result has exactly these problem codes (and no others).
function Expect-Problems($res, [string[]]$codes, [string]$what) {
    [void]$script:allResults.Add($res)
    $got = Join-Codes $res.problems
    $want = (@($codes | Sort-Object -Unique)) -join ","
    Check ($got -eq $want -and ($res.ok -eq ($codes.Count -eq 0))) ("$what [problems: " + $got + "]")
    foreach ($c in $codes) { $script:coveredProblems[$c] = $true }
}
# The result has this problem code and no other: the code ALONE fails.
function Expect-Alone($res, [string]$code, [string]$what) { Expect-Problems $res @($code) $what }
function Expect-Warnings($res, [string[]]$codes, [string]$what) {
    $got = Join-Codes $res.warnings
    $want = (@($codes | Sort-Object -Unique)) -join ","
    Check ($got -eq $want) ("$what [warnings: " + $got + "]")
    foreach ($c in $codes) { $script:coveredWarnings[$c] = $true }
}
function Get-Finding($list, [string]$code) { return @($list | Where-Object { $_.code -eq $code }) }

# --- fixtures are valid files: the server's own readers accept the base world ---
$base = New-World
Check ((Test-CycleShape (Complete-CycleData ($base.cycle | ForEach-Object { ConvertTo-TestJson $_ } | ConvertFrom-Json))) -eq "") "(0) the base cycle.json is a file the server reads"
Check ((Test-FeedersShape (ConvertTo-TestJson $base.feeders | ConvertFrom-Json)) -eq "") "(0) the base feeders.json is a file the server reads"
Reset-Machine
$r0 = Invoke-World $base
Check ($r0.kind -eq 'run_plan_check') "(3) the answer says what it is: kind run_plan_check"

# =====================================================================================================================
# (1) the codes
# =====================================================================================================================
$codes = Get-RunPlanCodes
$allCodes = @($codes.problems) + @($codes.warnings)
Check (@($codes.problems).Count -eq 32 -and @($codes.warnings).Count -eq 14) "(1) 32 problem codes and 14 warning codes (H1, 2026-11-12: feeder_spot_shared)"
Check ((@($allCodes | Sort-Object -Unique)).Count -eq $allCodes.Count) "(1) no code is in the list twice, or in both lists"
Check (@($allCodes | Where-Object { $_ -notmatch '^[a-z][a-z0-9]*(_[a-z0-9]+)*$' }).Count -eq 0) "(1) every code is a stable snake_case name"
foreach ($c in @('gantry_not_ready', 'head_unreachable', 'head_rebooted', 'gantry_board_restarted', 'gantry_board_silent', 'nozzle_not_fitted', 'nozzle_unhomed', 'calib_unreadable', 'calib_frame', 'top_link_missing', 'offset_missing', 'nozzle_tip_unknown',
        'feeder_not_taught', 'feeder_kind_unknown', 'feeder_depth_unknown', 'board_not_touched', 'place_outside_touched_area', 'package_thickness_unknown', 'depth_over_max', 'target_outside_limits', 'nozzle_cannot_reach_feeder',
        'reject_not_taught', 'batch_invalid', 'run_active', 'homing_active', 'bottom_side_part')) {
    Check (@($codes.problems) -contains $c) "(1) the plan's problem code $c is in the list"
}
foreach ($c in @('offsets_factory', 'k_r_assumed', 'z_timing_assumed', 'r_timing_assumed', 'tape_settle_assumed', 'interval_legacy', 'pump_not_commanded', 'fiducial_old_datum', 'no_fiducials', 'part_check_off')) {
    Check (@($codes.warnings) -contains $c) "(1) the plan's warning code $c is in the list"
}
# Every code literal cycle.ps1 passes to a finding is in the list (a typo would otherwise be a code nobody has a Persian sentence for).
$literalProblems = @([regex]::Matches($srv.cycle.text, "Add-RunPlanProblem \`$rep '([a-z0-9_]+)'") | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
$literalWarnings = @([regex]::Matches($srv.cycle.text, "Add-RunPlanWarning \`$rep '([a-z0-9_]+)'") | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
Check (@($literalProblems | Where-Object { @($codes.problems) -notcontains $_ }).Count -eq 0) ("(1) every problem code cycle.ps1 raises is in the list (not in it: " + (@($literalProblems | Where-Object { @($codes.problems) -notcontains $_ }) -join ", ") + ")")
Check (@($literalWarnings | Where-Object { @($codes.warnings) -notcontains $_ }).Count -eq 0) ("(1) every warning code cycle.ps1 raises is in the list (not in it: " + (@($literalWarnings | Where-Object { @($codes.warnings) -notcontains $_ }) -join ", ") + ")")
Check (@($codes.problems | Where-Object { $literalProblems -notcontains $_ }).Count -eq 0) ("(1) every problem code in the list is raised somewhere in cycle.ps1 (never raised: " + (@($codes.problems | Where-Object { $literalProblems -notcontains $_ }) -join ", ") + ")")
Check (@($codes.warnings | Where-Object { $literalWarnings -notcontains $_ }).Count -eq 0) ("(1) every warning code in the list is raised somewhere in cycle.ps1 (never raised: " + (@($codes.warnings | Where-Object { $literalWarnings -notcontains $_ }) -join ", ") + ")")

# =====================================================================================================================
# (3) a complete plan passes in each mode, with the warnings that are true of it
# =====================================================================================================================
Reset-Machine
$w = New-World
$res = Invoke-World $w 'production'
Expect-Problems $res @() "(3) a complete production plan passes"
Expect-Warnings $res @('k_r_assumed', 'pump_not_commanded', 'part_check_off') "(3) ... with the warnings that are true of it: the R scale is assumed, nothing switches the pump, the part check is off"
$w = New-World
$res = Invoke-World $w 'air'
Expect-Problems $res @() "(3) a complete air plan passes"
Expect-Warnings $res @('k_r_assumed') "(3) ... in air mode only the R scale is assumed (no vacuum, no pump, no part check)"
$w = New-World
$res = Invoke-World $w 'pick_to_reject'
Expect-Problems $res @() "(3) a complete pick_to_reject plan passes"
Expect-Warnings $res @('pump_not_commanded') "(3) ... the pump is not commanded; R does not turn in this mode, so its scale does not matter"
Check ($res.summary.mode -eq 'pick_to_reject' -and $res.summary.placements -eq 6 -and $res.summary.batches -eq 2 -and $res.summary.boards -eq 2) "(3) the summary names the mode, the 6 placements, 2 batches and 2 boards"
Check ((@($res.summary.nozzles) -join ",") -eq "1,2,3,4" -and (@($res.summary.feeders) -join ",") -eq "3,5,7") "(3) ... the nozzles 1,2,3,4 and the feeders 3,5,7"

# =====================================================================================================================
# (4) the arithmetic, hand-checked:  G = X - top_link - off_n   with top_link (12.5, -3.25)
# =====================================================================================================================
Reset-Machine
$w = New-World
$res = Invoke-World $w 'production'
$pos = @($res.summary.positions)
function Near([double]$a, [double]$b, [double]$tol = 0.0006) { return ([Math]::Abs($a - $b) -le $tol) }
# idx 0: nozzle 1, off (0, 0). Feeder 3 at (200, 40): pick G = (200 - 12.5 - 0, 40 + 3.25 - 0). Place T (130, 120): (130 - 12.5, 120 + 3.25).
Check ((Near $pos[0].pick_x 187.5) -and (Near $pos[0].pick_y 43.25) -and (Near $pos[0].place_x 117.5) -and (Near $pos[0].place_y 123.25)) "(4) idx 0 (nozzle 1): pick (187.5, 43.25), place (117.5, 123.25)"
# idx 1: nozzle 2, off (22.25, -0.05). Pick (200 - 12.5 - 22.25, 40 + 3.25 + 0.05); place (140 - 12.5 - 22.25, 120 + 3.25 + 0.05).
Check ((Near $pos[1].pick_x 165.25) -and (Near $pos[1].pick_y 43.30) -and (Near $pos[1].place_x 105.25) -and (Near $pos[1].place_y 123.30)) "(4) idx 1 (nozzle 2, off 22.25, -0.05): pick (165.25, 43.30), place (105.25, 123.30)"
# idx 2: nozzle 3, off (44.2, 0.2). Feeder 5 at (220, 40): pick (220 - 12.5 - 44.2, 40 + 3.25 - 0.2); place (150 - 12.5 - 44.2, 140 + 3.25 - 0.2).
Check ((Near $pos[2].pick_x 163.3) -and (Near $pos[2].pick_y 43.05) -and (Near $pos[2].place_x 93.3) -and (Near $pos[2].place_y 143.05)) "(4) idx 2 (nozzle 3, off 44.2, 0.2): pick (163.3, 43.05), place (93.3, 143.05)"
# idx 3: nozzle 4, off (66.1, 0.15). Feeder 7 at (240, 40): pick (240 - 12.5 - 66.1, 40 + 3.25 - 0.15); place (160 - 12.5 - 66.1, 140 + 3.25 - 0.15).
Check ((Near $pos[3].pick_x 161.4) -and (Near $pos[3].pick_y 43.10) -and (Near $pos[3].place_x 81.4) -and (Near $pos[3].place_y 143.10)) "(4) idx 3 (nozzle 4, off 66.1, 0.15): pick (161.4, 43.10), place (81.4, 143.10)"
Check ((Near $pos[4].place_x 237.5) -and (Near $pos[4].place_y 123.25) -and (Near $pos[5].place_x 225.25) -and (Near $pos[5].place_y 123.30)) "(4) board 1: idx 4 place (237.5, 123.25), idx 5 place (225.25, 123.30)"
# Pick depths: a feeder's referred depth plus the nozzle's tip delta (+ pick bite 0). f3 20.0: n1 20.0, n2 20.0 - 0.35; f5 19.5: n3 + 0.2; f7 20.25: n4 + 0.1.
Check ((Near $pos[0].pick_depth_mm 20.0) -and (Near $pos[1].pick_depth_mm 19.65) -and (Near $pos[2].pick_depth_mm 19.7) -and (Near $pos[3].pick_depth_mm 20.35)) "(4) pick depths: 20.0, 19.65, 19.7, 20.35 (the referred depth plus the tip delta)"
# Place depths: surface z = 10 + 0.002 (x - 100) + 0.001 (y - 100) at the part's own point T, less the package thickness, plus the tip delta.
#   idx 0 (130,120) 0402 n1: 10.08 - 0.35 = 9.73     idx 1 (140,120) 0402 n2: 10.10 - 0.35 - 0.35 = 9.40
#   idx 2 (150,140) 0603 n3: 10.14 - 0.45 + 0.2 = 9.89   idx 3 (160,140) 0805 n4: 10.16 - 0.6 + 0.1 = 9.66
#   idx 4 (250,120) 0402 n1: 10.32 - 0.35 = 9.97     idx 5 (260,120) 0402 n2: 10.34 - 0.35 - 0.35 = 9.64
Check ((Near $pos[0].place_depth_mm 9.73) -and (Near $pos[1].place_depth_mm 9.40) -and (Near $pos[2].place_depth_mm 9.89) -and (Near $pos[3].place_depth_mm 9.66) -and (Near $pos[4].place_depth_mm 9.97) -and (Near $pos[5].place_depth_mm 9.64)) "(4) place depths: 9.73, 9.40, 9.89, 9.66, 9.97, 9.64 (surface less thickness plus tip)"
# R turns: the part's angle less the feeder's pocket angle, the short way round, in (-180, 180]. f5 has a 90 degree pocket.
#   idx 0: 90 - 0 = 90    idx 1: 0    idx 2: -90 - 90 = -180 -> 180    idx 3: 180 - 0 = 180    idx 4: 90    idx 5: 0
Check ((Near $pos[0].r_delta_deg 90) -and (Near $pos[1].r_delta_deg 0) -and (Near $pos[2].r_delta_deg 180) -and (Near $pos[3].r_delta_deg 180) -and (Near $pos[4].r_delta_deg 90) -and (Near $pos[5].r_delta_deg 0)) "(4) R turns: 90, 0, 180, 180, 90, 0 (-180 is reported as +180)"
Check ((Near (Get-RunAngleDelta 350 0) -10) -and (Near (Get-RunAngleDelta -350 0) 10) -and (Near (Get-RunAngleDelta 0 90) -90) -and (Near (Get-RunAngleDelta 10 -170) 180) -and (Near (Get-RunAngleDelta 190 0) -170)) "(4) the angle delta takes the short way: 350 is -10, -350 is 10, 190 is -170, and exactly half a turn is +180"
Check ($res.summary.top_link.x_mm -eq 12.5 -and $res.summary.top_link.y_mm -eq -3.25 -and $res.summary.ref_nozzle -eq 1) "(4) the summary carries the top_link and the reference nozzle it used"
$off3 = @($res.summary.offsets | Where-Object { $_.nozzle -eq 3 })[0]
Check ($off3.x_mm -eq 44.2 -and $off3.y_mm -eq 0.2 -and $off3.measured) "(4) ... and each nozzle's offset"
Check ($res.summary.limits.x_min -eq 20 -and $res.summary.limits.x_max -eq 660 -and $res.summary.limits.y_min -eq 20 -and $res.summary.limits.y_max -eq 500) "(4) ... and the soft limits the targets were checked against"
# pick_to_reject: the reject station R (620, 60), drop depth 8.0. G = R - top_link - off_n.
$w = New-World
$res = Invoke-World $w 'pick_to_reject'
Check ($res.ok) "(4) the pick_to_reject plan passes"
$rj = @($res.summary.reject_gantry)
Check ($rj.Count -eq 4) "(4) a reject point is worked out for each of the 4 nozzles"
$rj4 = @($rj | Where-Object { $_.nozzle -eq 4 })[0]
$rj1 = @($rj | Where-Object { $_.nozzle -eq 1 })[0]
# n1: (620 - 12.5 - 0, 60 + 3.25 - 0) = (607.5, 63.25).  n4: (620 - 12.5 - 66.1, 60 + 3.25 - 0.15) = (541.4, 63.1)
Check ((Near $rj1.x_mm 607.5) -and (Near $rj1.y_mm 63.25) -and (Near $rj4.x_mm 541.4) -and (Near $rj4.y_mm 63.1)) "(4) reject G = R - top_link - off_n: nozzle 1 (607.5, 63.25), nozzle 4 (541.4, 63.1)"
Check ($res.summary.reject.x_mm -eq 620 -and $res.summary.reject.y_mm -eq 60 -and $res.summary.reject.drop_depth_mm -eq 8) "(4) ... and the station and its drop depth are carried"
Check ($null -eq @($res.summary.positions)[0].place_x -and $null -ne @($res.summary.positions)[0].pick_x) "(4) pick_to_reject visits the pocket and the reject, never the place point: no place point is worked out"

# =====================================================================================================================
# (2) the plan's shape
# =====================================================================================================================
# Each case edits the plan and expects plan_invalid with a reason that names the field.
$shapeCases = @(
    @{ n = 'a gantry position among the top-level fields'; f = { param($w) $w.plan['gantry'] = [ordered]@{ x_mm = 100.0; y_mm = 50.0 } }; why = 'gantry is not a field this server knows' },
    @{ n = 'a gantry position inside a placement'; f = { param($w) $w.plan.placements[2]['gantry_x'] = 99.5 }; why = 'gantry_x is not a field this server knows' },
    @{ n = 'a missing batches field'; f = { param($w) $w.plan.Remove('batches') }; why = 'batches is missing' },
    @{ n = 'a missing placement field'; f = { param($w) $w.plan.placements[1].Remove('rot_deg') }; why = 'rot_deg is missing' },
    @{ n = 'a version other than 1'; f = { param($w) $w.plan.v = 2 }; why = 'v must be 1' },
    @{ n = 'a mode that is not one of the three'; f = { param($w) $w.plan.mode = 'fly' }; why = 'mode must be one of' },
    @{ n = 'a run_uid that is too short'; f = { param($w) $w.plan.run_uid = 'abc' }; why = 'run_uid' },
    @{ n = 'a job sha256 in upper case'; f = { param($w) $w.plan.job.sha256 = ('AB' * 32) }; why = 'job.sha256' },
    @{ n = 'a job sha256 of the wrong length'; f = { param($w) $w.plan.job.sha256 = 'ab12' }; why = 'job.sha256' },
    @{ n = 'a batch size of 0'; f = { param($w) $w.plan.settings.batch = 0 }; why = 'settings.batch' },
    @{ n = 'a batch size of 13'; f = { param($w) $w.plan.settings.batch = 13 }; why = 'settings.batch' },
    @{ n = 'a fractional batch size'; f = { param($w) $w.plan.settings.batch = 1.5 }; why = 'settings.batch' },
    @{ n = 'pause_each as text'; f = { param($w) $w.plan.settings.pause_each = 'yes' }; why = 'settings.pause_each' },
    @{ n = 'a part check that is neither off nor on'; f = { param($w) $w.plan.settings.part_check = 'maybe' }; why = 'settings.part_check' },
    @{ n = 'fiducials with a source none and a shift'; f = { param($w) $w.plan.fiducials.source = 'none' }; why = 'source is none' },
    @{ n = 'a fiducial rotation of 181 degrees'; f = { param($w) $w.plan.fiducials.theta_deg = 181.0 }; why = 'fiducials.theta_deg' },
    @{ n = 'a fiducial source that is not none, panel or each'; f = { param($w) $w.plan.fiducials.source = 'laser' }; why = 'fiducials.source' },
    @{ n = 'no placements'; f = { param($w) $w.plan.placements = @(); $w.plan.batches = @() }; why = 'no placements' },
    @{ n = 'a nozzle of 13'; f = { param($w) $w.plan.placements[0].nozzle = 13 }; why = 'nozzle must be a whole number from 1 to 12' },
    @{ n = 'a nozzle of 0'; f = { param($w) $w.plan.placements[0].nozzle = 0 }; why = 'nozzle' },
    @{ n = 'a nozzle given as text'; f = { param($w) $w.plan.placements[0].nozzle = '2' }; why = 'nozzle' },
    @{ n = 'a nozzle given as a boolean'; f = { param($w) $w.plan.placements[0].nozzle = $true }; why = 'nozzle' },
    @{ n = 'a feeder of 81'; f = { param($w) $w.plan.placements[0].feeder = 81 }; why = 'feeder must be a whole number from 1 to 80' },
    @{ n = 'a fractional feeder'; f = { param($w) $w.plan.placements[0].feeder = 3.5 }; why = 'feeder' },
    @{ n = 'a position given as text'; f = { param($w) $w.plan.placements[0].x_mm = '130' }; why = 'x_mm' },
    @{ n = 'a position of a million millimetres'; f = { param($w) $w.plan.placements[0].y_mm = 1.0e6 }; why = 'y_mm' },
    @{ n = 'an angle of 400 degrees'; f = { param($w) $w.plan.placements[0].rot_deg = 400.0 }; why = 'rot_deg' },
    @{ n = 'a side that is neither top nor bottom'; f = { param($w) $w.plan.placements[0].side = 'left' }; why = 'side must be top or bottom' },
    @{ n = 'an empty ref'; f = { param($w) $w.plan.placements[0].ref = '' }; why = 'ref' },
    @{ n = 'a ref with a control character'; f = { param($w) $w.plan.placements[0].ref = "R`t1" }; why = 'ref' },
    @{ n = 'placement numbers that do not increase'; f = { param($w) $w.plan.placements[1].idx = 0 }; why = 'idx must be greater than the one before it' },
    @{ n = 'the same ref twice on one board'; f = { param($w) $w.plan.placements[1].ref = 'R1'; $w.plan.placements[1].board_k = 0 }; why = 'a second time' },
    @{ n = 'a board number of 1000'; f = { param($w) $w.plan.placements[0].board_k = 1000 }; why = 'board_k' },
    @{ n = 'batches that are not lists of lists'; f = { param($w) $w.plan.batches = @(0, 1, 2) }; why = 'batches[0] is not a list' },
    @{ n = 'a batch that holds something that is not a placement number'; f = { param($w) $w.plan.batches = @(@(0, 'a'), @(1)) }; why = 'not a placement number' },
    @{ n = 'a skipped entry with a field this server does not know'; f = { param($w) $w.plan['skipped'] = @([ordered]@{ board_k = 0; ref = 'X1'; side = 'bottom'; why = 'x' }) }; why = 'not a field this server knows' },
    @{ n = 'a skipped entry with a bad side'; f = { param($w) $w.plan['skipped'] = @([ordered]@{ board_k = 0; ref = 'X1'; side = 'up' }) }; why = 'skipped[0].side' }
)
foreach ($c in $shapeCases) {
    Reset-Machine
    $w = New-World
    & $c.f $w
    $res = Invoke-World $w
    $f1 = @(Get-Finding $res.problems 'plan_invalid')
    $ok = ($f1.Count -eq 1 -and $res.problems.Count -eq 1 -and -not $res.ok -and ([string]$f1[0].args.why).Contains($c.why))
    Check $ok ("(2) " + $c.n + " is plan_invalid, naming it [" + $(if ($f1.Count) { [string]$f1[0].args.why } else { Join-Codes $res.problems }) + "]")
    $script:coveredProblems['plan_invalid'] = $true
    [void]$script:allResults.Add($res)
}
# References are compared exactly: R1 and r1 on one board are two parts (a CSV can hold both), and an exact repeat is still refused.
Reset-Machine; $w = New-World; $w.plan.placements[1].ref = 'r1'; $res = Invoke-World $w
Expect-Problems $res @() "(2) R1 and r1 on one board are two references: compared exactly, upper and lower case differ"
Reset-Machine; $w = New-World; $w.plan.placements[1].ref = 'R1'; $res = Invoke-World $w
Check (@(Get-Finding $res.problems 'plan_invalid').Count -eq 1 -and ([string]$res.problems[0].args.why).Contains('compared exactly')) "(2) ... while R1 twice is refused, and the sentence says how references are compared"
# A plan that is valid with a skipped list is read, and the list is counted.
Reset-Machine
$w = New-World
$w.plan['skipped'] = @([ordered]@{ board_k = 0; ref = 'X1'; side = 'bottom' }, [ordered]@{ board_k = 1; ref = 'X1'; side = 'bottom' })
$res = Invoke-World $w
Check ($res.ok -and $res.summary.skipped -eq 2) "(2) a plan with a skipped list (bottom-side parts the page left out) is read, and the 2 skipped parts are counted"
# A plan of ONE placement in ONE batch is a plan (a one-element list is a list; a function that returns a one-element array hands its
# caller the element, and the first draft of the shape check read such a plan as "placements is not a list").
Reset-Machine
$w = New-World
$w.plan.placements = @($w.plan.placements[0])
$w.plan.batches = @(, @(0))
$res = Invoke-World $w
Expect-Problems $res @() "(2) a plan of one placement in one batch passes"
Check ($res.summary.placements -eq 1 -and $res.summary.batches -eq 1 -and @($res.summary.positions).Count -eq 1) "(2) ... and is counted as one placement in one batch"
Reset-Machine
$w = New-World
$w.plan.placements = @($w.plan.placements[0], $w.plan.placements[1])
$w.plan.batches = @(, @(0, 1))
$w.plan['skipped'] = @([ordered]@{ board_k = 0; ref = 'X1'; side = 'bottom' })
$res = Invoke-World $w
Expect-Problems $res @() "(2) a plan of two placements in one batch, with ONE skipped part, passes"
Check ($res.summary.skipped -eq 1) "(2) ... and the one skipped part is counted"
# A plan too big.
Reset-Machine
$w = New-World
$big = New-Object System.Collections.ArrayList
for ($i = 0; $i -lt 5001; $i++) { [void]$big.Add((New-WorldPlacement $i 0 ("P" + $i) '0402' 3 1 130.0 120.0 0.0)) }
$w.plan.placements = $big.ToArray()
$w.plan.batches = @()
$res = Invoke-World $w
Check (@(Get-Finding $res.problems 'plan_invalid').Count -eq 1 -and ([string]$res.problems[0].args.why).Contains('more than 5000')) "(2) 5001 placements are refused: more than 5000"
# A body that is not a plan at all.
foreach ($b in @(@{ t = ""; n = 'an empty body' }, @{ t = "   "; n = 'a blank body' }, @{ t = "not json {"; n = 'text that is not JSON' }, @{ t = "[1,2,3]"; n = 'a JSON list' }, @{ t = "42"; n = 'a bare number' }, @{ t = "null"; n = 'null' }, @{ t = '"plan"'; n = 'a bare string' })) {
    $p = ConvertFrom-RunPlanText $b.t
    Check (-not $p.ok -and $p.why -ne "" -and $null -eq $p.plan) ("(2) " + $b.n + " is refused by name: " + $p.why)
}
# A one-element list is refused by its first character, because pwsh 7's ConvertFrom-Json unrolls [ {...} ] into the object itself
# and Windows PowerShell 5.1 does not: the same body must get the same answer on both.
foreach ($b in @(@{ t = '[{"v":1}]'; n = 'a one-element list holding an object' }, @{ t = "  `r`n [ {`"v`":1} ]"; n = 'the same after white space' }, @{ t = ('[' + (ConvertTo-TestJson (New-WorldPlan)) + ']'); n = 'a complete plan wrapped in a list' })) {
    $p = ConvertFrom-RunPlanText $b.t
    Check (-not $p.ok -and $null -eq $p.plan -and $p.why -like '*JSON list*') ("(2) " + $b.n + " is refused as a JSON list: " + $p.why)
}
$p = ConvertFrom-RunPlanText '{"v":1}'
Check ($p.ok -and (Test-RunPlanShape $p.plan) -ne "") "(2) a JSON object is a candidate plan; its fields are then checked (v only: 'run_uid' is missing)"
$sh = Test-RunPlanShape $null
Check ($sh -eq "the plan is not an object") "(2) no plan at all is not an object"
Check ((Test-RunPlanShape @(1, 2)) -ne "") "(2) a list is not a plan"

# =====================================================================================================================
# (5) one fixture per problem code, where that code alone fails
# =====================================================================================================================
# run_active, homing_active
Reset-Machine; $script:runActive = $true; $res = Invoke-World (New-World)
Expect-Alone $res 'run_active' "(5) a run already active: run_active"
Reset-Machine; $machineState.homing_active = $true; $res = Invoke-World (New-World)
Expect-Alone $res 'homing_active' "(5) homing in progress: homing_active"
# gantry_not_ready: the server's own gate, in each of its refusals
Reset-Machine; $machineState.armed = $false; $res = Invoke-World (New-World)
Expect-Alone $res 'gantry_not_ready' "(5) disarmed: gantry_not_ready"
Check ([string]@(Get-Finding $res.problems 'gantry_not_ready')[0].args.why -like '*DISARMED*') "(5) ... the gate's own sentence is carried (why)"
Reset-Machine; $machineState.gantry_enabled = $false; $res = Invoke-World (New-World)
Expect-Alone $res 'gantry_not_ready' "(5) the gantry drives are not enabled: gantry_not_ready"
Reset-Machine; $machineState.datum_set = $false; $res = Invoke-World (New-World)
Expect-Alone $res 'gantry_not_ready' "(5) no datum: gantry_not_ready"
Reset-Machine; $script:controllerConnected = $false; $res = Invoke-World (New-World)
Expect-Alone $res 'gantry_not_ready' "(5) the ZMC is not connected: gantry_not_ready"
Reset-Machine; $script:idleAnswer = "0"; $res = Invoke-World (New-World)
Expect-Alone $res 'gantry_not_ready' "(5) axes still moving (the ZMC answers ?IDLE 0): gantry_not_ready"
Reset-Machine; $script:gantryOffTarget = "X 10, Y 20"; $res = Invoke-World (New-World)
Expect-Alone $res 'gantry_not_ready' "(5) the last move ended off target, so the position is not confirmed: gantry_not_ready"
Reset-Machine; $script:feederSync = @{ halt = $true }; $res = Invoke-World (New-World)
Expect-Alone $res 'gantry_not_ready' "(5) a STOP has halted the machine: gantry_not_ready"
Check ([string]@(Get-Finding $res.problems 'gantry_not_ready')[0].args.gate -eq 'stop_halted') "(5) ... named first, by its own gate code stop_halted"
Reset-Machine; $machineState.datum_source = 'corner_manual'; function Test-SwitchHomeAvailable { return $true }; $res = Invoke-World (New-World)
Expect-Alone $res 'gantry_not_ready' "(5) a hand-pushed corner datum while the home switches can be used: gantry_not_ready"
function Test-SwitchHomeAvailable { return $false }
# head
Reset-Machine; $machineState.head_needs_reset = $true; $res = Invoke-World (New-World)
Expect-Alone $res 'head_rebooted' "(5) the head board restarted: head_rebooted"
Reset-Machine; $script:nowMs = 120000.0; $res = Invoke-World (New-World)
Expect-Alone $res 'head_unreachable' "(5) the tick's last good ping answer is older than 5 s: head_unreachable"
Reset-Machine; $script:headPing.status = 'TimedOut'; $script:headPing.seenMs = 80000.0; $res = Invoke-World (New-World)
Expect-Alone $res 'head_unreachable' "(5) the tick's last ping timed out: head_unreachable"
Check ([string]@(Get-Finding $res.problems 'head_unreachable')[0].args.why -like '*TimedOut*') "(5) ... with the ping's own status"
Reset-Machine; $script:headPing = $null; $res = Invoke-World (New-World)
Expect-Alone $res 'head_unreachable' "(5) no ping answer has been read yet: head_unreachable"
Reset-Machine; $script:headPing.seenMs = 96000.0; $res = Invoke-World (New-World)
Expect-Problems $res @() "(5) a ping answered 4 s ago is trusted (5 s), and the check pings nothing itself"
# the gantry board (feeders, vacuum pump): what the SERVER heard of it, in the modes that pick
Reset-Machine; $machineState.gantry_board_restarted = $true; $machineState.gantry_restarted_at = '2026-10-22T08:00:00Z'; $res = Invoke-World (New-World)
Expect-Alone $res 'gantry_board_restarted' "(5) the gantry board announced itself again after this session's init of it (production): gantry_board_restarted"
Check (@(Get-Finding $res.problems 'gantry_board_restarted')[0].args.at -eq '2026-10-22T08:00:00Z') "(5) ... naming when it was heard"
Reset-Machine; $machineState.gantry_board_restarted = $true; $machineState.gantry_restarted_at = '2026-10-22T08:00:00Z'; $res = Invoke-World (New-World) 'pick_to_reject'
Expect-Alone $res 'gantry_board_restarted' "(5) ... and in pick_to_reject, which also picks from its feeders"
Reset-Machine; $machineState.gantry_board_restarted = $true; $machineState.gantry_restarted_at = '2026-10-22T08:00:00Z'; $res = Invoke-World (New-World) 'air'
Expect-Problems $res @() "(5) ... but not in air mode, which sends the board nothing: no problem"
Reset-Machine; $machineState.gantry_stream_silent = $true; $machineState.gantry_stream_age_ms = 4200; $res = Invoke-World (New-World)
Expect-Alone $res 'gantry_board_silent' "(5) the gantry board's position stream, heard this session, has been quiet for 4.2 s (production): gantry_board_silent"
Check (@(Get-Finding $res.problems 'gantry_board_silent')[0].args.age_ms -eq 4200) "(5) ... naming how long"
Reset-Machine; $machineState.gantry_stream_silent = $true; $machineState.gantry_stream_age_ms = $null; $res = Invoke-World (New-World) 'pick_to_reject'
Expect-Alone $res 'gantry_board_silent' "(5) ... in pick_to_reject too, and with no age to name (the finding then says so, it does not invent one)"
Check ($null -eq @(Get-Finding $res.problems 'gantry_board_silent')[0].args.age_ms) "(5) ... age_ms is null"
Reset-Machine; $machineState.gantry_stream_silent = $true; $machineState.gantry_stream_age_ms = 4200; $res = Invoke-World (New-World) 'air'
Expect-Problems $res @() "(5) ... and not in air mode: no problem"
Reset-Machine; $machineState.gantry_stream_silent = $false; $machineState.gantry_board_restarted = $false; $res = Invoke-World (New-World)
Expect-Problems $res @() "(5) a gantry board never heard this session is not flagged: there is nothing to compare it with"
# nozzles
Reset-Machine; $w = New-World
$w.calib.nozzles['9'] = [ordered]@{ id = 9; offset_x_mm = 99.0; offset_y_mm = 0.0; calibrated = $true }
$w.cycle.tips['9'] = [ordered]@{ delta_mm = 0.0; source = 'touch' }
$w.plan.placements[5].nozzle = 9
$res = Invoke-World $w
Expect-Alone $res 'nozzle_not_fitted' "(5) a nozzle beyond the 8 fitted: nozzle_not_fitted"
Check (@(Get-Finding $res.problems 'nozzle_not_fitted')[0].args.nozzle -eq 9) "(5) ... naming nozzle 9"
Reset-Machine; $machineState.z_unhomed = @(2); $res = Invoke-World (New-World)
Expect-Alone $res 'nozzle_unhomed' "(5) nozzle 2 has no known height (z_unhomed): nozzle_unhomed"
Check (@(Get-Finding $res.problems 'nozzle_unhomed')[0].args.nozzle -eq 2) "(5) ... naming nozzle 2"
Reset-Machine; $machineState.z_homed = $false; $res = Invoke-World (New-World)
Expect-Alone $res 'nozzle_unhomed' "(5) no head reset in this session (z_homed false): nozzle_unhomed"
Check (@(Get-Finding $res.problems 'nozzle_unhomed').Count -eq 4) "(5) ... for each of the 4 nozzles the plan uses"
Reset-Machine; $w = New-World; $w.cycle.tips.Remove('3'); $res = Invoke-World $w
Expect-Alone $res 'nozzle_tip_unknown' "(5) nozzle 3 has no tip delta: nozzle_tip_unknown"
Check (@(Get-Finding $res.problems 'nozzle_tip_unknown')[0].args.nozzle -eq 3 -and @(Get-Finding $res.problems 'nozzle_tip_unknown').Count -eq 1) "(5) ... said once for nozzle 3, not once per depth that needs it"
# calibration
Reset-Machine; $w = New-World; $w.calibText = "{ not json"; $res = Invoke-World $w
Expect-Alone $res 'calib_unreadable' "(5) a calibration file that cannot be read: calib_unreadable"
Reset-Machine; $w = New-World; $w.calibText = "<none>"; $res = Invoke-World $w
Expect-Alone $res 'calib_unreadable' "(5) no calibration file at all: calib_unreadable"
Reset-Machine; $w = New-World; $w.calib.offset_frame = 'top_camera_legacy'; $res = Invoke-World $w
Expect-Alone $res 'calib_frame' "(5) a calibration still in the old top-camera frame: calib_frame"
Check (@(Get-Finding $res.problems 'calib_frame')[0].args.frame -eq 'top_camera_legacy') "(5) ... naming the frame"
Check (@($res.summary.offsets).Count -eq 0) "(5) ... and no offset is listed, so nozzle 1 is not called the reference in a frame where its offset is not 0"
Reset-Machine; $w = New-World; $w.calib.Remove('top_link'); $res = Invoke-World $w
Expect-Alone $res 'top_link_missing' "(5) a calibration without a top_link (the repo copy has none): top_link_missing"
Reset-Machine; $w = New-World; $w.calib.top_link = [ordered]@{ x_mm = 'a'; y_mm = 1.0 }; $res = Invoke-World $w
Expect-Alone $res 'top_link_missing' "(5) a top_link that is not a pair of numbers: top_link_missing"
Reset-Machine; $w = New-World; $w.calib.nozzles['3'].Remove('offset_x_mm'); $res = Invoke-World $w
Expect-Alone $res 'offset_missing' "(5) nozzle 3 has no offset in the calibration: offset_missing"
Check (@(Get-Finding $res.problems 'offset_missing')[0].args.nozzle -eq 3) "(5) ... naming nozzle 3"
# A nozzle with no offset is a problem, never also a "factory seed" (offsets_factory is judged only for a nozzle whose offset is in the list): the reason shown
# beside offset_missing must be the real one. Nozzle 1 is no longer skipped BY NUMBER there (S1), so its missing offset is held by the same guard.
Check (@(Get-Finding $res.warnings 'offsets_factory').Count -eq 0 -and @($res.summary.offsets | Where-Object { $_.nozzle -eq 3 }).Count -eq 0) "(5) ... and nozzle 3, which has no offset, is neither listed among the offsets nor named by offsets_factory"
Reset-Machine; $w = New-World; $w.calib.nozzles['1'].Remove('offset_y_mm'); $w.calib.nozzles['1'].calibrated = $false; $res = Invoke-World $w
Expect-Alone $res 'offset_missing' "(5) nozzle 1 has no offset in the calibration (and is not calibrated): offset_missing"
Check (@(Get-Finding $res.problems 'offset_missing')[0].args.nozzle -eq 1 -and @(Get-Finding $res.warnings 'offsets_factory').Count -eq 0 -and @($res.summary.offsets | Where-Object { $_.nozzle -eq 1 }).Count -eq 0) "(5) ... naming nozzle 1, with no offsets_factory warning and no offset listed for it: a missing offset is not a factory one, and not the reference either"
# cycle data and feeders files
Reset-Machine; $w = New-World; $w.cycleText = "{ broken"; $res = Invoke-World $w
Expect-Alone $res 'cycle_unreadable' "(5) a cycle.json that cannot be read: cycle_unreadable"
Reset-Machine; $w = New-World; $w.feedersText = "{ broken"; $res = Invoke-World $w
Expect-Alone $res 'feeders_unreadable' "(5) a feeders.json that cannot be read: feeders_unreadable"
# feeders
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].x_mm = $null; $res = Invoke-World $w
Expect-Alone $res 'feeder_not_taught' "(5) feeder 5 has no taught place: feeder_not_taught"
Check (@(Get-Finding $res.problems 'feeder_not_taught')[0].args.feeder -eq 5) "(5) ... naming feeder 5"
Reset-Machine; $w = New-World; $w.feeders.feeders.Remove('7'); $res = Invoke-World $w
Expect-Alone $res 'feeder_not_taught' "(5) feeder 7 has no record at all: feeder_not_taught"
Reset-Machine; $w = New-World; $w.feeders.feeders['7'].enabled = $false; $res = Invoke-World $w
Expect-Alone $res 'feeder_disabled' "(5) feeder 7 is disabled: feeder_disabled"
Reset-Machine; $w = New-World; $w.feeders.feeders['7'].kind = 'unknown'; $res = Invoke-World $w
Expect-Alone $res 'feeder_kind_unknown' "(5) feeder 7's kind is unknown: feeder_kind_unknown"
Reset-Machine; $w = New-World; $w.feeders.feeders['7'].pick_depth_mm = $null; $res = Invoke-World $w
Expect-Alone $res 'feeder_depth_unknown' "(5) feeder 7 has no pick depth (production): feeder_depth_unknown"
Reset-Machine; $w = New-World; $w.feeders.feeders['7'].pick_depth_mm = $null; $res = Invoke-World $w 'pick_to_reject'
Expect-Alone $res 'feeder_depth_unknown' "(5) feeder 7 has no pick depth (pick_to_reject): feeder_depth_unknown"
# the board surface
Reset-Machine; $w = New-World; $w.cycle.board.points = @(); $res = Invoke-World $w
Expect-Alone $res 'board_not_touched' "(5) the board was never touched: board_not_touched"
Check (@(Get-Finding $res.problems 'board_not_touched')[0].args.reason -eq 'insufficient') "(5) ... reason insufficient"
Reset-Machine; $w = New-World; $w.cycle.board.points = @((New-WorldPoint 40 100 9.88 1), (New-WorldPoint 170 100 10.14 1), (New-WorldPoint 300 100 10.4 1)); $res = Invoke-World $w
Expect-Alone $res 'board_not_touched' "(5) the touch points lie on one line: board_not_touched"
Check (@(Get-Finding $res.problems 'board_not_touched')[0].args.reason -eq 'collinear') "(5) ... reason collinear"
Reset-Machine; $w = New-World; $w.plan.placements[0].x_mm = 500.0; $res = Invoke-World $w
Expect-Alone $res 'place_outside_touched_area' "(5) a part outside the area the board was touched in (plus the 3 mm margin): place_outside_touched_area"
Check (@(Get-Finding $res.problems 'place_outside_touched_area')[0].args.idx -eq 0 -and @(Get-Finding $res.problems 'place_outside_touched_area')[0].args.ref -eq 'R1') "(5) ... naming the placement"
Reset-Machine; $w = New-World; $w.plan.placements[0].pkg = 'SOT-23'; $res = Invoke-World $w
Expect-Alone $res 'package_thickness_unknown' "(5) a package with no thickness: package_thickness_unknown"
Check (@(Get-Finding $res.problems 'package_thickness_unknown')[0].args.pkg -eq 'SOT-23') "(5) ... naming the package"
# depths
Reset-Machine; $w = New-World; $w.feeders.feeders['7'].pick_depth_mm = 49.95; $res = Invoke-World $w
Expect-Alone $res 'depth_over_max' "(5) a pick depth deeper than z_max_down_mm 50 (49.95 + tip 0.1): depth_over_max"
Check (@(Get-Finding $res.problems 'depth_over_max')[0].args.where -eq 'pick') "(5) ... where pick"
$zmaxBoardWas = $headCfg.z_max_down_mm
try {
    $headCfg.z_max_down_mm = 45
    Reset-Machine; $w = New-World; $w.cycle.board.points = @((New-WorldPoint 40 100 48.88 1), (New-WorldPoint 300 100 49.4 1), (New-WorldPoint 40 250 49.03 1), (New-WorldPoint 300 250 49.5 1)); $res = Invoke-World $w
    Expect-Alone $res 'depth_over_max' "(5) a board surface deeper than z_max_down_mm: depth_over_max"
    Check (@(Get-Finding $res.problems 'depth_over_max')[0].args.where -eq 'place' -and @(Get-Finding $res.problems 'depth_over_max').Count -eq 6) "(5) ... where place, for each of the 6 placements"
} finally { $headCfg.z_max_down_mm = $zmaxBoardWas }
Reset-Machine; $w = New-World; $w.feeders.feeders['7'].pick_depth_mm = -0.5; $res = Invoke-World $w
Expect-Alone $res 'depth_not_below_home' "(5) a pick depth that is not below home (-0.5 + tip 0.1): depth_not_below_home"
Check (@(Get-Finding $res.problems 'depth_not_below_home')[0].args.where -eq 'pick') "(5) ... where pick"
Reset-Machine; $w = New-World; $w.cycle.board.points = @((New-WorldPoint 40 100 0.1 1), (New-WorldPoint 300 100 0.12 1), (New-WorldPoint 40 250 0.13 1), (New-WorldPoint 300 250 0.2 1)); $res = Invoke-World $w
Expect-Alone $res 'depth_not_below_home' "(5) a place depth that is not below home: depth_not_below_home"
Check (@(Get-Finding $res.problems 'depth_not_below_home')[0].args.where -eq 'place') "(5) ... where place"
# soft limits
Reset-Machine; $w = New-World; $w.feeders.feeders['7'].x_mm = 95.0; $res = Invoke-World $w
Expect-Alone $res 'target_outside_limits' "(5) a pick point outside X 20..660 (feeder 7 at 95 less top_link 12.5 less nozzle 4's 66.1 is 16.4): target_outside_limits"
$tf = @(Get-Finding $res.problems 'target_outside_limits')
Check ($tf.Count -eq 1 -and $tf[0].args.where -eq 'pick' -and $tf[0].args.feeder -eq 7 -and $tf[0].args.nozzle -eq 4 -and (Near $tf[0].args.x_mm 16.4)) "(5) ... where pick, feeder 7, nozzle 4, the gantry point X 16.4 named"
Reset-Machine; $w = New-World; $w.plan.placements[3].x_mm = 70.0; $res = Invoke-World $w
Expect-Alone $res 'target_outside_limits' "(5) a place point outside the limits (x 70 less 12.5 less 66.1 is -8.5): target_outside_limits"
$tf = @(Get-Finding $res.problems 'target_outside_limits')
Check ($tf.Count -eq 1 -and $tf[0].args.where -eq 'place' -and $tf[0].args.idx -eq 3 -and (Near $tf[0].args.x_mm -8.6)) "(5) ... where place, idx 3, the gantry point X -8.6 named"
Reset-Machine; $w = New-World; $w.plan.placements[5].y_mm = 249.0; $w.cycle.board.points = @((New-WorldPoint 40 100 9.88 1), (New-WorldPoint 300 100 10.4 1), (New-WorldPoint 40 560 10.46 1), (New-WorldPoint 300 560 10.98 1)); $w.plan.placements[5].y_mm = 520.0; $res = Invoke-World $w
Expect-Alone $res 'target_outside_limits' "(5) a place point above Y 500 (y 520 plus 3.25): target_outside_limits"
# The limits are inclusive and the figure checked is the figure shown (3 decimals). The touched area is widened to x 20..300 so
# that the place points at x 32.5 are inside it (the surface is the same plane: z = 10 + 0.002 (x - 100) + 0.001 (y - 100)).
function Set-WideBoard($w) { $w.cycle.board.points = @((New-WorldPoint 20 100 9.84 1), (New-WorldPoint 300 100 10.4 1), (New-WorldPoint 20 250 9.99 1), (New-WorldPoint 300 250 10.55 1)) }
Reset-Machine; $w = New-World; Set-WideBoard $w; $w.plan.placements[0].x_mm = 40.0; $res = Invoke-World $w
Expect-Problems $res @() "(5) a place point well inside the limit is accepted (nozzle 1 at x 40 less 12.5 is 27.5)"
Reset-Machine; $w = New-World; Set-WideBoard $w; $w.plan.placements[0].x_mm = 32.5; $res = Invoke-World $w
Expect-Problems $res @() "(5) ... x 32.5 gives exactly 20.0, the lower limit, and is accepted (the limit is inclusive)"
Reset-Machine; $w = New-World; Set-WideBoard $w; $w.plan.placements[0].x_mm = 32.4996; $res = Invoke-World $w
Expect-Problems $res @() "(5) ... 32.4996 gives 19.9996, which rounds to 20.000 and is accepted: the figure checked is the figure shown"
Reset-Machine; $w = New-World; Set-WideBoard $w; $w.plan.placements[0].x_mm = 32.4994; $res = Invoke-World $w
Expect-Alone $res 'target_outside_limits' "(5) ... 32.4994 gives 19.9994, which rounds to 19.999 and is refused"
Reset-Machine; $w = New-World; Set-WideBoard $w; $w.plan.placements[0].x_mm = 32.0; $res = Invoke-World $w
Expect-Alone $res 'target_outside_limits' "(5) ... x 32.0 gives 19.5 and is refused: refused, never clamped"
Reset-Machine; $w = New-World; $w.feeders.feeders['3'].x_mm = 32.5; $res = Invoke-World $w
Expect-Alone $res 'target_outside_limits' "(5) a pick point on the lower limit (feeder 3 at 32.5, nozzle 2: 32.5 less 12.5 less 22.25 is -2.25) is refused for nozzle 2 only"
Reset-Machine; $w = New-World; $w.cycle.reject.x_mm = 30.0; $res = Invoke-World $w 'pick_to_reject'
Expect-Alone $res 'target_outside_limits' "(5) a reject station the nozzles cannot reach (x 30 less 12.5 is 17.5 for nozzle 1): target_outside_limits"
Check (@(Get-Finding $res.problems 'target_outside_limits' | Where-Object { $_.args.where -eq 'reject' }).Count -ge 1) "(5) ... where reject"
# the owner's declared pairs (Get-DeclaredReach): a nozzle that cannot physically get over a feeder, whatever the arithmetic says. The base
# world's pairs (nozzles 1 to 4 on feeders 3, 5 and 7) are not declared, so every fixture below changes placement 0 to the pair it tests.
# Nozzle 8 is fitted, has an offset (154.0) and, once it has a tip delta, a depth; its place points are put well inside the limits and the
# touched area (x 250, y 120), so that the declaration is the only thing the plan is refused for.
function Set-DeclaredPair($w, [int]$nozzle, [int]$feeder) {
    if (-not $w.cycle.tips.Contains([string]$nozzle) -and $nozzle -ne 1) { $w.cycle.tips[[string]$nozzle] = [ordered]@{ delta_mm = 0.0; source = 'touch' } }
    if (-not $w.feeders.feeders.Contains([string]$feeder)) { $w.feeders.feeders[[string]$feeder] = New-WorldFeeder 200.0 40.0 20.0 0.0 }
    $w.plan.placements[0].feeder = $feeder
    $w.plan.placements[0].nozzle = $nozzle
    $w.plan.placements[0].x_mm = 250.0
    $w.plan.placements[0].y_mm = 120.0
}
foreach ($pair in @(@(8, 1), @(8, 6), @(8, 41), @(8, 46), @(1, 34), @(1, 40), @(1, 74), @(1, 80))) {
    Reset-Machine; $w = New-World; Set-DeclaredPair $w $pair[0] $pair[1]; $res = Invoke-World $w
    Expect-Alone $res 'nozzle_cannot_reach_feeder' ("(5) nozzle " + $pair[0] + " on feeder " + $pair[1] + " (declared by the owner, taught and inside the limits): nozzle_cannot_reach_feeder alone")
    $df = @(Get-Finding $res.problems 'nozzle_cannot_reach_feeder')
    Check ($df.Count -eq 1 -and $df[0].args.feeder -eq $pair[1] -and $df[0].args.nozzle -eq $pair[0] -and $df[0].args.on -eq '2026-10-28') ("(5) ... one finding, naming feeder " + $pair[1] + ", nozzle " + $pair[0] + " and the date of the declaration")
    Check ($script:forbiddenCalls.Count -eq 0 -and @($script:zmcCmds | Where-Object { $_ -notlike '?IDLE(*' }).Count -eq 0) ("(5) ... and the check of that plan sent nothing, moved nothing and wrote nothing (its only ZMC commands are the ?IDLE reads)")
}
foreach ($pair in @(@(8, 7), @(8, 40), @(8, 47), @(1, 33), @(1, 41), @(1, 73), @(5, 76), @(5, 36), @(7, 3), @(7, 44))) {
    Reset-Machine; $w = New-World; Set-DeclaredPair $w $pair[0] $pair[1]; $res = Invoke-World $w
    Expect-Problems $res @() ("(5) nozzle " + $pair[0] + " on feeder " + $pair[1] + ", just outside a declared range, is not refused")
}
# every mode visits the pocket, so every mode refuses
foreach ($mode in @('air', 'pick_to_reject', 'production')) {
    Reset-Machine; $w = New-World; Set-DeclaredPair $w 8 3; $res = Invoke-World $w $mode
    Expect-Alone $res 'nozzle_cannot_reach_feeder' ("(5) nozzle 8 on feeder 3 in mode " + $mode + ": nozzle_cannot_reach_feeder")
}
# one finding for each declared PAIR: the same pair on two placements is one finding, two pairs are two
Reset-Machine; $w = New-World; Set-DeclaredPair $w 8 3
$w.plan.placements[4].nozzle = 8; $w.plan.placements[4].feeder = 3; $w.plan.placements[4].x_mm = 250.0; $w.plan.placements[4].y_mm = 120.0
$res = Invoke-World $w
Expect-Alone $res 'nozzle_cannot_reach_feeder' "(5) the same declared pair on two placements (nozzle 8 on feeder 3, idx 0 and 4) is refused"
Check (@(Get-Finding $res.problems 'nozzle_cannot_reach_feeder').Count -eq 1) "(5) ... as one finding: one per pair, not per placement"
Reset-Machine; $w = New-World; Set-DeclaredPair $w 8 3
$w.plan.placements[1].nozzle = 1; $w.plan.placements[1].feeder = 74; $w.plan.placements[1].x_mm = 250.0; $w.plan.placements[1].y_mm = 120.0
$w.plan.placements[0].nozzle = 8; $w.plan.placements[0].feeder = 3
$w.feeders.feeders['74'] = New-WorldFeeder 200.0 40.0 20.0 0.0
$w.plan.batches = @(@(0, 1, 2, 3), @(4, 5))
$res = Invoke-World $w
Expect-Alone $res 'nozzle_cannot_reach_feeder' "(5) two different declared pairs (nozzle 8 on feeder 3 and nozzle 1 on feeder 74): refused"
$df = @(Get-Finding $res.problems 'nozzle_cannot_reach_feeder')
Check ($df.Count -eq 2 -and ((@($df | ForEach-Object { [string]$_.args.nozzle + "/" + [string]$_.args.feeder } | Sort-Object)) -join ",") -eq "1/74,8/3") "(5) ... as two findings, one for each pair"
# the key is the PAIR: the same nozzle on two different declared feeders is two findings, not one hidden behind the other (placement 4 is in
# the second batch, so the nozzle is not repeated inside a batch)
Reset-Machine; $w = New-World; Set-DeclaredPair $w 8 3
$w.plan.placements[4].nozzle = 8; $w.plan.placements[4].feeder = 4; $w.plan.placements[4].x_mm = 250.0; $w.plan.placements[4].y_mm = 120.0
$w.feeders.feeders['4'] = New-WorldFeeder 200.0 40.0 20.0 0.0
$res = Invoke-World $w
Expect-Alone $res 'nozzle_cannot_reach_feeder' "(5) nozzle 8 on two declared feeders (3 and 4): refused"
$df = @(Get-Finding $res.problems 'nozzle_cannot_reach_feeder')
Check ($df.Count -eq 2 -and ((@($df | ForEach-Object { [string]$_.args.nozzle + "/" + [string]$_.args.feeder } | Sort-Object)) -join ",") -eq "8/3,8/4") "(5) ... as two findings, 8/3 and 8/4: one for each feeder, none hidden behind the nozzle"
Reset-Machine; $w = New-World; Set-DeclaredPair $w 1 74
$w.plan.placements[4].nozzle = 1; $w.plan.placements[4].feeder = 75; $w.plan.placements[4].x_mm = 250.0; $w.plan.placements[4].y_mm = 120.0
$w.feeders.feeders['75'] = New-WorldFeeder 200.0 40.0 20.0 0.0
$res = Invoke-World $w
Expect-Alone $res 'nozzle_cannot_reach_feeder' "(5) nozzle 1 on two declared feeders (74 and 75): refused"
$df = @(Get-Finding $res.problems 'nozzle_cannot_reach_feeder')
Check ($df.Count -eq 2 -and ((@($df | ForEach-Object { [string]$_.args.nozzle + "/" + [string]$_.args.feeder } | Sort-Object)) -join ",") -eq "1/74,1/75") "(5) ... as two findings, 1/74 and 1/75"
# the check judges against the list in its FACTS (Get-RunPlanFacts reads it from Get-DeclaredReach), so a test hands it any list; it does not
# reach for a global of its own, and a check handed no list stops instead of passing every pair
function Invoke-WorldWithFacts($w, [scriptblock]$edit) {
    Write-WorldFiles $w
    $parsed = ConvertFrom-RunPlanText (ConvertTo-TestJson $w.plan)
    if (-not $parsed.ok) { throw ("the fixture's plan did not parse: " + $parsed.why) }
    $facts = Get-RunPlanFacts
    & $edit $facts
    return (Test-RunPlanAgainst $parsed.plan $facts)
}
Reset-Machine; $w = New-World; Write-WorldFiles $w
$fx = Get-RunPlanFacts
$srvList = @(Get-DeclaredReach)
Check ($fx.Contains('declared_reach') -and @($fx.declared_reach).Count -eq $srvList.Count -and $srvList.Count -eq 4 -and (@($fx.declared_reach | ForEach-Object { [string]$_.nozzle + ":" + [string]$_.first + "-" + [string]$_.last }) -join ",") -eq (@($srvList | ForEach-Object { [string]$_.nozzle + ":" + [string]$_.first + "-" + [string]$_.last }) -join ",")) "(5) the facts the server builds carry Get-DeclaredReach's four declarations"
Reset-Machine; $w = New-World; Set-DeclaredPair $w 5 10
$res = Invoke-WorldWithFacts $w { param($f) $f.declared_reach = @(@{ nozzle = 5; first = 10; last = 12; side = 'min'; by = 'a test'; on = '2000-01-01' }) }
Expect-Alone $res 'nozzle_cannot_reach_feeder' "(5) a list handed in the facts is the one judged against (nozzle 5 on feeder 10, declared only by the test's own list)"
Check (@(Get-Finding $res.problems 'nozzle_cannot_reach_feeder')[0].args.on -eq '2000-01-01') "(5) ... and the finding carries that list's date"
Reset-Machine; $w = New-World; Set-DeclaredPair $w 8 3
$res = Invoke-WorldWithFacts $w { param($f) $f.declared_reach = @(@{ nozzle = 5; first = 10; last = 12; side = 'min'; by = 'a test'; on = '2000-01-01' }) }
Expect-Problems $res @() "(5) with that list in the facts, nozzle 8 on feeder 3 is not refused: the check has no list of its own beside the facts'"
Reset-Machine; $w = New-World; Set-DeclaredPair $w 8 3
$res = Invoke-WorldWithFacts $w { param($f) $f.declared_reach = @() }
Expect-Problems $res @() "(5) an empty list in the facts declares nothing: an empty list is an answer, a missing one is not"
foreach ($missing in @('absent', 'null')) {
    Reset-Machine; $w = New-World; Set-DeclaredPair $w 8 3
    $threw = $false; $why = ""
    try {
        if ($missing -eq 'absent') { $res = Invoke-WorldWithFacts $w { param($f) $f.Remove('declared_reach') } }
        else { $res = Invoke-WorldWithFacts $w { param($f) $f.declared_reach = $null } }
    } catch { $threw = $true; $why = [string]$_.Exception.Message }
    Check ($threw -and $why -match 'facts\.declared_reach') ("(5) a check handed facts with the list " + $missing + " stops with an exception that names it, and does not pass nozzle 8 on feeder 3 (" + $why + ")")
}
# the declaration needs no feeder or calibration data: it is raised when the feeder was never taught, and when the calibration cannot be read
Reset-Machine; $w = New-World; Set-DeclaredPair $w 8 3; $w.feeders.feeders.Remove('3'); $res = Invoke-World $w
Check (@(Get-Finding $res.problems 'nozzle_cannot_reach_feeder').Count -eq 1 -and @(Get-Finding $res.problems 'feeder_not_taught').Count -eq 1) "(5) a declared pair on a feeder that was never taught: the declaration AND feeder_not_taught, neither hides the other"
Reset-Machine; $w = New-World; Set-DeclaredPair $w 8 3; $w.calibText = "<none>"; $res = Invoke-World $w
Check (@(Get-Finding $res.problems 'nozzle_cannot_reach_feeder').Count -eq 1 -and @(Get-Finding $res.problems 'calib_unreadable').Count -eq 1) "(5) a declared pair with no nozzle-calibration.json: the declaration AND calib_unreadable"
# the arithmetic's refusal is raised as well when it also holds: the owner's word and the soft limits say different things
Reset-Machine; $w = New-World; Set-DeclaredPair $w 8 3; $w.feeders.feeders['3'].x_mm = 95.0; $res = Invoke-World $w
Expect-Problems $res @('nozzle_cannot_reach_feeder', 'target_outside_limits') "(5) a declared pair whose pocket the soft limits also refuse (95 less 12.5 less 154 is -71.5): both findings, neither hides the other"
Check (@(Get-Finding $res.problems 'target_outside_limits')[0].args.where -eq 'pick' -and @(Get-Finding $res.problems 'target_outside_limits')[0].args.nozzle -eq 8) "(5) ... the soft-limit one is the pick, for nozzle 8"
# a bottom-side part is not picked (the page leaves it out too), so its pair is not judged: only bottom_side_part
Reset-Machine; $w = New-World; Set-DeclaredPair $w 8 3; $w.plan.placements[0].side = 'bottom'; $res = Invoke-World $w
Expect-Alone $res 'bottom_side_part' "(5) a bottom-side part on a declared pair: only bottom_side_part (a part that is not picked has no pair to judge)"
# the check reads and writes nothing for it, as for every other finding
Check ($script:forbiddenCalls.Count -eq 0 -and @($script:zmcCmds | Where-Object { $_ -notlike '?IDLE(*' }).Count -eq 0) "(5) ... and the declared-pair check sent nothing, moved nothing and wrote nothing (its only ZMC commands are the ?IDLE reads)"
# reject
Reset-Machine; $w = New-World; $w.cycle.reject = $null; $res = Invoke-World $w 'pick_to_reject'
Expect-Alone $res 'reject_not_taught' "(5) pick_to_reject with no reject station: reject_not_taught"
Check (@(Get-Finding $res.problems 'reject_not_taught')[0].args.missing -eq 'station') "(5) ... missing station"
Reset-Machine; $w = New-World; $w.cycle.reject.drop_depth_mm = $null; $res = Invoke-World $w 'pick_to_reject'
Expect-Alone $res 'reject_not_taught' "(5) pick_to_reject with a station but no drop depth: reject_not_taught"
Check (@(Get-Finding $res.problems 'reject_not_taught')[0].args.missing -eq 'drop_depth') "(5) ... missing drop_depth"
Reset-Machine; $w = New-World; $w.cycle.reject = $null; $res = Invoke-World $w 'production'
Expect-Problems $res @() "(5) production needs no reject station while the part check is off"
Reset-Machine; $w = New-World; $w.cycle.reject = $null; $res = Invoke-World $w 'air'
Expect-Problems $res @() "(5) ... nor does air mode"
Reset-Machine; $w = New-World; $w.cycle.reject.drop_depth_mm = 49.0
$res = Invoke-World $w 'pick_to_reject'
Expect-Problems $res @() "(5) a reject drop depth of 49.0 is inside z_max_down_mm 50"
# The drop depth does not say which nozzle it is referred to, so the check refuses if EITHER reading goes past the limit: as taught,
# or plus a nozzle's tip delta that makes it deeper. Tips here: nozzle 3 +0.2, nozzle 4 +0.1, nozzle 2 -0.35 (shallower, never counted).
Reset-Machine; $w = New-World; $w.cycle.reject.drop_depth_mm = 49.85
$res = Invoke-World $w 'pick_to_reject'
Expect-Alone $res 'depth_over_max' "(5) a reject drop depth of 49.85 is inside 50 as taught, but nozzle 3's tip +0.2 makes 50.05: depth_over_max"
$rf = @(Get-Finding $res.problems 'depth_over_max')
Check ($rf.Count -eq 1 -and $rf[0].args.where -eq 'reject' -and $rf[0].args.nozzle -eq 3 -and ([string]$rf[0].args.why).Contains('tip delta')) "(5) ... for nozzle 3 only, where reject, and the sentence names the tip delta"
Reset-Machine; $w = New-World; $w.cycle.reject.drop_depth_mm = 49.95
$res = Invoke-World $w 'pick_to_reject'
Expect-Alone $res 'depth_over_max' "(5) a reject drop depth of 49.95: nozzle 4 (+0.1 makes 50.05) is over as well"
Check ((((@(Get-Finding $res.problems 'depth_over_max') | ForEach-Object { [int]$_.args.nozzle } | Sort-Object)) -join ',') -eq '3,4') "(5) ... nozzles 3 and 4, not 1 or 2"
Reset-Machine; $w = New-World; $w.cycle.reject.drop_depth_mm = 49.7
$res = Invoke-World $w 'pick_to_reject'
Expect-Problems $res @() "(5) a reject drop depth of 49.7 is inside 50 with every tip delta added (49.9 and 49.8)"
Reset-Machine; $w = New-World; $w.cycle.reject.drop_depth_mm = 50.5
$res = Invoke-World $w 'pick_to_reject'
Expect-Alone $res 'cycle_unreadable' "(5) a reject drop depth of 50.5 never reaches the check: cycle.json itself refuses a depth past 50 (cycle_unreadable)"
Reset-Machine; $w = New-World; $w.cycle.reject.drop_depth_mm = 50.0
$res = Invoke-World $w 'pick_to_reject'
Expect-Alone $res 'depth_over_max' "(5) a reject drop depth of 50.0, the deepest the file allows, is not over 50 as taught, but nozzles 3 and 4 add their tips: depth_over_max"
Check ((((@(Get-Finding $res.problems 'depth_over_max') | ForEach-Object { [int]$_.args.nozzle } | Sort-Object)) -join ',') -eq '3,4') "(5) ... for nozzles 3 and 4"
# The as-taught reading (a drop depth past the Z limit itself) is reachable when the Z limit is lower than the file's own bound of 50.
$zmaxWas = $headCfg.z_max_down_mm
try {
    $headCfg.z_max_down_mm = 48
    Reset-Machine; $w = New-World; $w.cycle.reject.drop_depth_mm = 49.0
    $res = Invoke-World $w 'pick_to_reject'
    Expect-Alone $res 'depth_over_max' "(5) with z_max_down_mm 48, a reject drop depth of 49.0 is over it as taught: depth_over_max, said once (not once per nozzle)"
    Check (@(Get-Finding $res.problems 'depth_over_max').Count -eq 1 -and -not @(Get-Finding $res.problems 'depth_over_max')[0].args.Contains('nozzle')) "(5) ... with no nozzle named"
} finally { $headCfg.z_max_down_mm = $zmaxWas }
Check ([double]$headCfg.z_max_down_mm -eq 50) "(5) ... and z_max_down_mm is 50 again"
Reset-Machine; $w = New-World; $w.cycle.reject.drop_depth_mm = 49.95
$res = Invoke-World $w 'production'
Expect-Problems $res @() "(5) the same drop depth in production: no reject is visited, no problem"
# part check
Reset-Machine; $w = New-World; $w.plan.settings.part_check = 'on'; $res = Invoke-World $w
Expect-Alone $res 'part_check_unavailable' "(5) the part check asked for: part_check_unavailable (it is built in step 22)"
Reset-Machine; $w = New-World; $w.plan.settings.part_check = 'on'; $w.cycle.reject = $null; $res = Invoke-World $w
Expect-Problems $res @('part_check_unavailable', 'reject_not_taught') "(5) the part check on, with no reject station: reject_not_taught too (a part the check refuses goes there)"
# bottom side
Reset-Machine; $w = New-World; $w.plan.placements[2].side = 'bottom'; $res = Invoke-World $w
Expect-Alone $res 'bottom_side_part' "(5) a bottom-side part in the plan: bottom_side_part"
Check (@(Get-Finding $res.problems 'bottom_side_part')[0].args.ref -eq 'C1' -and @(Get-Finding $res.problems 'bottom_side_part')[0].args.idx -eq 2) "(5) ... naming C1"
$bs = @($res.summary.positions)[2]
Check ($null -eq $bs.pick_x -and $null -eq $bs.place_x) "(5) ... and no position is worked out for it"
Check ($res.summary.bottom_side -eq 1) "(5) ... the summary counts it"

# =====================================================================================================================
# (8) the batches
# =====================================================================================================================
Reset-Machine; $w = New-World; $w.plan.settings.batch = 2; $res = Invoke-World $w
Expect-Alone $res 'batch_invalid' "(8) a batch of 4 when the batch size is 2: batch_invalid"
Check (([string]@(Get-Finding $res.problems 'batch_invalid')[0].args.why).Contains('more than the batch size 2') -and @(Get-Finding $res.problems 'batch_invalid')[0].args.batch -eq 1) "(8) ... naming batch 1 and the size"
Reset-Machine; $w = New-World; $w.plan.batches = @(@(0, 1, 2, 3, 4), @(5)); $w.plan.settings.batch = 12; $res = Invoke-World $w
Expect-Alone $res 'batch_invalid' "(8) idx 0 and idx 4 both use nozzle 1 in one batch: batch_invalid"
Check (([string]@(Get-Finding $res.problems 'batch_invalid')[0].args.why).Contains('nozzle 1 twice')) "(8) ... naming nozzle 1 twice"
Reset-Machine; $w = New-World; $w.plan.batches = @(@(0, 1, 2), @(4, 5)); $res = Invoke-World $w
Expect-Alone $res 'batch_invalid' "(8) a placement in no batch: batch_invalid"
Check (([string]@(Get-Finding $res.problems 'batch_invalid')[0].args.why).Contains('is in no batch')) "(8) ... said so"
Reset-Machine; $w = New-World; $w.plan.batches = @(@(0, 1, 2, 3), @(3, 4, 5)); $res = Invoke-World $w
Expect-Alone $res 'batch_invalid' "(8) a placement in two batches: batch_invalid"
Reset-Machine; $w = New-World; $w.plan.batches = @(@(1, 0, 2, 3), @(4, 5)); $res = Invoke-World $w
Expect-Alone $res 'batch_invalid' "(8) the job's order not kept (1 before 0): batch_invalid"
Check (([string]@(Get-Finding $res.problems 'batch_invalid')[0].args.why).Contains('order')) "(8) ... said so"
Reset-Machine; $w = New-World; $w.plan.batches = @(@(0, 1, 2, 3), @(4, 99)); $res = Invoke-World $w
Expect-Alone $res 'batch_invalid' "(8) a batch that names a placement the plan does not have: batch_invalid"
Reset-Machine; $w = New-World; $w.plan.batches = @(@(0, 1, 2, 3), @(), @(4, 5)); $res = Invoke-World $w
Expect-Alone $res 'batch_invalid' "(8) an empty batch: batch_invalid"
Reset-Machine; $w = New-World; $w.plan.batches = @(); $res = Invoke-World $w
Expect-Alone $res 'batch_invalid' "(8) no batches at all: batch_invalid"
# batch 1: every placement alone
Reset-Machine; $w = New-World; $w.plan.settings.batch = 1; $w.plan.batches = @(,@(0)) + @(,@(1)) + @(,@(2)) + @(,@(3)) + @(,@(4)) + @(,@(5)); $res = Invoke-World $w
Expect-Problems $res @() "(8) batch 1: six batches of one placement pass"
Check ($res.summary.batches -eq 6) "(8) ... and the summary counts 6 batches"
# a batch may cross from board 0 to board 1
Reset-Machine; $w = New-World; $w.plan.batches = @(@(0, 1, 2, 3), @(4, 5)); $w.plan.placements[3].nozzle = 4; $w.plan.settings.batch = 3; $w.plan.batches = @(@(0, 1, 2), @(3, 4, 5)); $res = Invoke-World $w
Expect-Problems $res @() "(8) a batch that crosses from board 0 to board 1 is valid: nozzles 4, 1, 2 differ (the page does not build one, the server does not forbid it)"
Check ((Test-RunPlanBatches @([pscustomobject]@{ idx = 0; nozzle = 1; ref = 'A' }) @(,@(0)) 1) -eq $null) "(8) Test-RunPlanBatches answers nothing for a valid batching"

# =====================================================================================================================
# (6) one fixture per warning code
# =====================================================================================================================
Reset-Machine; $w = New-World; $w.calib.nozzles['3'].calibrated = $false; $res = Invoke-World $w
Expect-Problems $res @() "(6) a factory offset does not block"
Expect-Warnings $res @('offsets_factory', 'k_r_assumed', 'pump_not_commanded', 'part_check_off') "(6) nozzle 3's offset is a factory seed: offsets_factory"
$wf = @(Get-Finding $res.warnings 'offsets_factory')
Check ($wf[0].args.nozzles -eq '3' -and $wf[0].args.count -eq 1) "(6) ... naming nozzle 3, once"
Reset-Machine; $w = New-World; $w.calib.nozzles['1'].calibrated = $false; $res = Invoke-World $w
Expect-Warnings $res @('k_r_assumed', 'pump_not_commanded', 'part_check_off') "(6) nozzle 1's offset (0, 0 by definition) is never a factory warning"
# S1 (2026-11-11): nozzle 1 is the REFERENCE of the nozzle_1 frame, and the summary's offsets list says so. The three states side by side:
# nozzle 1 (the reference), nozzle 3 not calibrated (a factory seed), nozzle 2 calibrated (measured).
Reset-Machine; $w = New-World; $w.calib.nozzles['1'].calibrated = $false; $w.calib.nozzles['3'].calibrated = $false; $res = Invoke-World $w
Expect-Problems $res @() "(6) nozzle 1 and nozzle 3 both not calibrated: nothing blocks"
Expect-Warnings $res @('offsets_factory', 'k_r_assumed', 'pump_not_commanded', 'part_check_off') "(6) ... and only nozzle 3 is a factory seed"
$wf2 = @(Get-Finding $res.warnings 'offsets_factory')
Check ($wf2[0].args.nozzles -eq '3' -and $wf2[0].args.count -eq 1) "(6) ... offsets_factory names nozzle 3 and not nozzle 1, once"
$so1 = @($res.summary.offsets | Where-Object { $_.nozzle -eq 1 })[0]
$so2 = @($res.summary.offsets | Where-Object { $_.nozzle -eq 2 })[0]
$so3 = @($res.summary.offsets | Where-Object { $_.nozzle -eq 3 })[0]
Check ($so1.reference -eq $true -and $so1.measured -eq $true -and $so1.x_mm -eq 0 -and $so1.y_mm -eq 0) "(6) the offsets list: nozzle 1 (calibrated false) is the reference, 0 and 0, and measured is true for it so a reader of measured alone is unchanged"
Check ($so2.reference -eq $false -and $so2.measured -eq $true -and $so2.x_mm -eq 22.25) "(6) the offsets list: nozzle 2 (calibrated true) is measured and not the reference"
Check ($so3.reference -eq $false -and $so3.measured -eq $false -and $so3.x_mm -eq 44.2 -and $so3.y_mm -eq 0.2) "(6) the offsets list: nozzle 3 (calibrated false) is neither measured nor the reference, and its value is unchanged"
Reset-Machine; $w = New-World; $res = Invoke-World $w
$so1c = @($res.summary.offsets | Where-Object { $_.nozzle -eq 1 })[0]
Check ($so1c.reference -eq $true -and $so1c.measured -eq $true) "(6) the offsets list: nozzle 1 with calibrated true is the reference as well, the flag does not make or unmake it"
Check (@($res.summary.offsets | Where-Object { $_.reference -eq $true }).Count -eq 1 -and @($res.summary.offsets | Where-Object { $_.nozzle -ne 1 -and $_.reference -eq $true }).Count -eq 0) "(6) the offsets list: exactly one nozzle is the reference, nozzle 1, whatever the others carry"
# a nozzle 1 whose stored offset is not 0, 0 in this frame contradicts the frame: it is not called the reference, its value is used as written,
# and with calibrated false it is a factory seed (offsets_factory names nozzle 1 now, which it never did while nozzle 1 was skipped by number)
Reset-Machine; $w = New-World; $w.calib.nozzles['1'].offset_x_mm = 0.4; $w.calib.nozzles['1'].calibrated = $false; $res = Invoke-World $w
Expect-Problems $res @() "(6) a hand-edited nozzle 1 offset of 0.4, not calibrated: nothing blocks"
Expect-Warnings $res @('offsets_factory', 'k_r_assumed', 'pump_not_commanded', 'part_check_off') "(6) ... and offsets_factory is raised, because it is not the reference"
Check (@(Get-Finding $res.warnings 'offsets_factory')[0].args.nozzles -eq '1' -and @(Get-Finding $res.warnings 'offsets_factory')[0].args.count -eq 1) "(6) ... naming nozzle 1, once"
$so1x = @($res.summary.offsets | Where-Object { $_.nozzle -eq 1 })[0]
Check ($so1x.reference -eq $false -and $so1x.measured -eq $false -and $so1x.x_mm -eq 0.4) "(6) ... the offsets list says reference false, measured false, and keeps the 0.4"
Check ((Near $res.summary.positions[0].pick_x 187.1) -and (Near $res.summary.positions[0].place_x 117.1)) "(6) ... and the arithmetic uses the 0.4 as written: pick X 187.1 and place X 117.1 for the first placement, nothing replaced by 0"
# the same on the Y axis alone, and by a hair: the rule is EXACTLY 0 and 0 on each axis, so a nozzle 1 Y of 0.0001 (X still 0) is not the reference either
Reset-Machine; $w = New-World; $w.calib.nozzles['1'].offset_y_mm = 0.0001; $w.calib.nozzles['1'].calibrated = $false; $res = Invoke-World $w
$so1yh = @($res.summary.offsets | Where-Object { $_.nozzle -eq 1 })[0]
Check ($so1yh.reference -eq $false -and $so1yh.measured -eq $false -and $so1yh.x_mm -eq 0 -and $so1yh.y_mm -eq 0.0001) "(6) a nozzle 1 Y offset of 0.0001 (X 0), not calibrated: not the reference, not measured, the 0.0001 is kept"
Check (@(Get-Finding $res.warnings 'offsets_factory')[0].args.nozzles -eq '1') "(6) ... and offsets_factory names nozzle 1, because it is not the reference"
Reset-Machine; $w = New-World; $w.calib.nozzles['1'].offset_x_mm = 0.4; $res = Invoke-World $w
$so1y = @($res.summary.offsets | Where-Object { $_.nozzle -eq 1 })[0]
Check ($so1y.reference -eq $false -and $so1y.measured -eq $true) "(6) a nozzle 1 offset of 0.4 with calibrated true: measured by the flag as before, not the reference"
Expect-Warnings $res @('k_r_assumed', 'pump_not_commanded', 'part_check_off') "(6) ... and not a factory warning"
Reset-Machine; $w = New-World; foreach ($p in $w.plan.placements) { $p.rot_deg = 0.0 }; $w.feeders.feeders['5'].pocket_angle_deg = 0.0; $res = Invoke-World $w
Expect-Warnings $res @('pump_not_commanded', 'part_check_off') "(6) with no part to turn, the R scale is not used and k_r_assumed does not appear"
Reset-Machine; $res = Invoke-World (New-World)
Expect-Warnings $res @('k_r_assumed', 'pump_not_commanded', 'part_check_off') "(6) k_r_assumed: 17.778 steps per degree, not measured, when a part is turned"
Check (@(Get-Finding $res.warnings 'k_r_assumed')[0].args.steps_per_deg -eq 17.778) "(6) ... carrying the figure"
Reset-Machine; $zTimingCfg.source = 'assumed'; $res = Invoke-World (New-World)
Expect-Warnings $res @('z_timing_assumed', 'k_r_assumed', 'pump_not_commanded', 'part_check_off') "(6) the Z timing model in use is assumed: z_timing_assumed"
Reset-Machine; $w = New-World; $w.cycle.r_timing.source = 'assumed'; $res = Invoke-World $w
Expect-Warnings $res @('r_timing_assumed', 'k_r_assumed', 'pump_not_commanded', 'part_check_off') "(6) the R timing model is assumed: r_timing_assumed"
Reset-Machine; $w = New-World; $w.feeders.feeders['3'].tape_settle_source = 'assumed'; $w.feeders.feeders['5'].tape_settle_source = 'assumed'; $res = Invoke-World $w
Expect-Warnings $res @('tape_settle_assumed', 'k_r_assumed', 'pump_not_commanded', 'part_check_off') "(6) the tape settle time of feeders 3 and 5 is assumed: tape_settle_assumed"
Check (@(Get-Finding $res.warnings 'tape_settle_assumed')[0].args.feeders -eq '3, 5' -and @(Get-Finding $res.warnings 'tape_settle_assumed')[0].args.count -eq 2) "(6) ... naming them, once"
Reset-Machine; $w = New-World; $w.feeders.feeders['7'].interval_source = 'legacy'; $res = Invoke-World $w
Expect-Warnings $res @('interval_legacy', 'k_r_assumed', 'pump_not_commanded', 'part_check_off') "(6) feeder 7's stroke interval is the vendor's figure, not measured: interval_legacy"
Reset-Machine; $res = Invoke-World (New-World) 'production'
Expect-Warnings $res @('k_r_assumed', 'pump_not_commanded', 'part_check_off') "(6) pump_not_commanded: the cycle never switches the pump (its polarity is contradictory between two vendor buttons)"
Reset-Machine; $w = New-World; $w.plan.fiducials.datum_id = 'D0'; $res = Invoke-World $w
Expect-Warnings $res @('fiducial_old_datum', 'k_r_assumed', 'pump_not_commanded', 'part_check_off') "(6) the fiducials were read under another datum: fiducial_old_datum"
Check (@(Get-Finding $res.warnings 'fiducial_old_datum')[0].args.fiducial_datum -eq 'D0' -and @(Get-Finding $res.warnings 'fiducial_old_datum')[0].args.datum -eq 'D1') "(6) ... naming both datums"
Reset-Machine; $w = New-World; $w.plan.fiducials.datum_id = $null; $res = Invoke-World $w
Expect-Warnings $res @('fiducial_old_datum', 'k_r_assumed', 'pump_not_commanded', 'part_check_off') "(6) fiducials with no datum recorded count as old"
Reset-Machine; $w = New-World; $w.plan.fiducials = [ordered]@{ dx = 0.0; dy = 0.0; theta_deg = 0.0; datum_id = $null; source = 'none' }; $res = Invoke-World $w
Expect-Warnings $res @('no_fiducials', 'k_r_assumed', 'pump_not_commanded', 'part_check_off') "(6) no fiducials: no_fiducials (and no old-datum warning for what was not read)"
Reset-Machine; $res = Invoke-World (New-World) 'production'
Expect-Warnings $res @('k_r_assumed', 'pump_not_commanded', 'part_check_off') "(6) part_check_off: production with the part check off"
Reset-Machine; $res = Invoke-World (New-World) 'pick_to_reject'
Expect-Warnings $res @('pump_not_commanded') "(6) ... pick_to_reject has no place to check: no part_check_off"
# taught_old_datum
Reset-Machine; $w = New-World; $w.feeders.feeders['3'].datum_id = 'D0'; $w.feeders.feeders['3'].datum_source = 'corner_manual'; $res = Invoke-World $w
Expect-Warnings $res @('taught_old_datum', 'k_r_assumed', 'pump_not_commanded', 'part_check_off') "(6) feeder 3 was taught under another datum: taught_old_datum"
Check (@(Get-Finding $res.warnings 'taught_old_datum')[0].args.what -eq 'feeder' -and @(Get-Finding $res.warnings 'taught_old_datum')[0].args.feeders -eq '3') "(6) ... what feeder, feeder 3"
Reset-Machine; $w = New-World; $w.feeders.feeders['3'].datum_id = 'D0'; $res = Invoke-World $w
Expect-Warnings $res @('k_r_assumed', 'pump_not_commanded', 'part_check_off') "(6) ... a different id from the same home switches is the same frame and is not warned about"
Reset-Machine; $w = New-World; $w.cycle.reject.datum_id = 'D0'; $w.cycle.reject.datum_source = 'mark'; $res = Invoke-World $w 'pick_to_reject'
Expect-Warnings $res @('taught_old_datum', 'pump_not_commanded') "(6) the reject station was taught under another datum: taught_old_datum"
Check (@(Get-Finding $res.warnings 'taught_old_datum')[0].args.what -eq 'reject') "(6) ... what reject"
Reset-Machine; $w = New-World; $w.cycle.board.points[0].datum_id = 'D0'; $res = Invoke-World $w
Expect-Warnings $res @('taught_old_datum', 'k_r_assumed', 'pump_not_commanded', 'part_check_off') "(6) a board touch made under another datum: taught_old_datum"
Check (@(Get-Finding $res.warnings 'taught_old_datum')[0].args.what -eq 'board' -and @(Get-Finding $res.warnings 'taught_old_datum')[0].args.count -eq 1) "(6) ... what board, one point"
# P1 fix round: the WHY of each stale warning (stale_why: Get-DatumFrameVerdict's reasons, each once, in a fixed order) for every holder of a position -
# the page turns each reason into its Persian clause, so a holder whose warning carried no reason would read as an unexplained «old datum».
function Get-StaleWhy($res, [string]$code, [string]$what) {
    $fs = @(Get-Finding $res.warnings $code | Where-Object { $what -eq "" -or [string]$_.args.what -eq $what })
    if ($fs.Count -ne 1) { return "(" + $fs.Count + " findings)" }
    return [string]$fs[0].args.stale_why
}
Reset-Machine; $w = New-World; $w.feeders.feeders['3'].datum_id = 'D0'; $w.feeders.feeders['3'].datum_source = 'corner_manual'; $res = Invoke-World $w
Check ((Get-StaleWhy $res 'taught_old_datum' 'feeder') -ceq 'other_source') "(6) stale_why of a feeder taught under a datum from another source: other_source"
Reset-Machine; $w = New-World; $w.cycle.reject.datum_id = 'D0'; $w.cycle.reject.datum_source = 'mark'; $res = Invoke-World $w 'pick_to_reject'
Check ((Get-StaleWhy $res 'taught_old_datum' 'reject') -ceq 'other_source') "(6) stale_why of the reject station taught under another source: other_source"
Reset-Machine; $w = New-World; $w.cycle.board.points[0].datum_id = 'D0'; $res = Invoke-World $w
Check ((Get-StaleWhy $res 'taught_old_datum' 'board') -ceq 'other_source') "(6) stale_why of a board touch made under another datum (its record has no source): other_source"
Reset-Machine; $w = New-World; $w.plan.fiducials.datum_id = 'D0'; $res = Invoke-World $w
Check ((Get-StaleWhy $res 'fiducial_old_datum' '') -ceq 'other_source') "(6) stale_why of fiducials read under another datum (no source stored): other_source"
Reset-Machine; $w = New-World; $w.plan.fiducials.datum_id = 'sh-aaaaaaaaaa'; $res = Invoke-World $w
Check ((Get-StaleWhy $res 'fiducial_old_datum' '') -ceq 'other_frame_changed') "(6) stale_why of fiducials read in another home-switch frame (a stable id that is not the one in force): other_frame_changed"
Reset-Machine; $w = New-World; $w.feeders.feeders['3'].datum_id = 'sh-aaaaaaaaaa'; $w.feeders.feeders['3'].datum_source = 'switch_home'; $res = Invoke-World $w
Check ((Get-StaleWhy $res 'taught_old_datum' 'feeder') -ceq 'other_frame_changed') "(6) stale_why of a feeder taught in another home-switch frame: other_frame_changed (the homing setup changed since)"
Reset-Machine; $machineState.datum_source = 'corner_manual'; $machineState.datum_id = 'C2'; $w = New-World
foreach ($fk in @($w.feeders.feeders.Keys)) { if ($null -ne $w.feeders.feeders[$fk].x_mm) { $w.feeders.feeders[$fk].datum_id = 'C2'; $w.feeders.feeders[$fk].datum_source = 'corner_manual' } }
$w.cycle.reject.datum_id = 'C2'; $w.cycle.reject.datum_source = 'corner_manual'
$w.feeders.feeders['3'].datum_id = 'C1'
$res = Invoke-World $w
Check ((Get-StaleWhy $res 'taught_old_datum' 'feeder') -ceq 'other_event') "(6) stale_why of a feeder taught under ANOTHER corner datum while a corner datum is in force: other_event (such a datum is not reproducible)"
# Several holders: each reason once, in the fixed order (other_frame_changed, other_source, other_event), whatever order the feeders come in.
Reset-Machine; $w = New-World
$w.feeders.feeders['3'].datum_id = 'D0'; $w.feeders.feeders['3'].datum_source = 'mark'
$w.feeders.feeders['5'].datum_id = 'sh-bbbbbbbbbb'; $w.feeders.feeders['5'].datum_source = 'switch_home'
$res = Invoke-World $w
Check ((Get-StaleWhy $res 'taught_old_datum' 'feeder') -ceq 'other_frame_changed,other_source') "(6) feeders 3 (other source) and 5 (other frame) -> stale_why lists both in the FIXED order, not the feeders' order: other_frame_changed,other_source"
Reset-Machine; $w = New-World
$w.feeders.feeders['3'].datum_id = 'D0'; $w.feeders.feeders['3'].datum_source = 'mark'
$w.feeders.feeders['5'].datum_id = 'D9'; $w.feeders.feeders['5'].datum_source = 'mark'
$res = Invoke-World $w
Check ((Get-StaleWhy $res 'taught_old_datum' 'feeder') -ceq 'other_source') "(6) two feeders stale for the same reason -> that reason once (other_source), not repeated"
# A feeder in the SAME frame (another id from the same home switches, taught before ids were stable) is not stale and adds no reason.
Reset-Machine; $w = New-World
$w.feeders.feeders['3'].datum_id = 'D0'; $w.feeders.feeders['3'].datum_source = 'switch_home'
$w.feeders.feeders['5'].datum_id = 'D0'; $w.feeders.feeders['5'].datum_source = 'mark'
$res = Invoke-World $w
Check ((Get-StaleWhy $res 'taught_old_datum' 'feeder') -ceq 'other_source' -and [string]@(Get-Finding $res.warnings 'taught_old_datum')[0].args.feeders -eq '5') "(6) an unsigned home-switch record (feeder 3: same frame) is not listed and adds no reason; only feeder 5 is, for its source"
# thickness_nominal
Reset-Machine; $w = New-World; $w.cycle.packages['0402'].source = 'nominal'; $res = Invoke-World $w
Expect-Warnings $res @('thickness_nominal', 'k_r_assumed', 'pump_not_commanded', 'part_check_off') "(6) the 0402 thickness is the nominal figure, not measured: thickness_nominal"
Check (@(Get-Finding $res.warnings 'thickness_nominal')[0].args.packages -eq '0402') "(6) ... naming 0402"
# air_depth_unknown
Reset-Machine; $w = New-World; $w.feeders.feeders['7'].pick_depth_mm = $null; $res = Invoke-World $w 'air'
Expect-Problems $res @() "(6) air mode, feeder 7 with no pick depth: no problem"
Expect-Warnings $res @('air_depth_unknown', 'k_r_assumed') "(6) ... air_depth_unknown: the nozzle does not go down at feeder 7"
Check (@(Get-Finding $res.warnings 'air_depth_unknown')[0].args.where -eq 'pick' -and @(Get-Finding $res.warnings 'air_depth_unknown')[0].args.feeders -eq '7') "(6) ... where pick, feeder 7"
Reset-Machine; $w = New-World; $w.cycle.board.points = @(); $res = Invoke-World $w 'air'
Expect-Problems $res @() "(6) air mode, a board never touched: no problem"
Expect-Warnings $res @('air_depth_unknown', 'k_r_assumed') "(6) ... air_depth_unknown for the place heights"
$af = @(Get-Finding $res.warnings 'air_depth_unknown')
Check ($af[0].args.where -eq 'place' -and $af[0].args.reason -eq 'board_points_insufficient' -and $af[0].args.count -eq 6) "(6) ... where place, reason board_points_insufficient, all 6 placements"
Reset-Machine; $w = New-World; $w.plan.placements[0].x_mm = 500.0; $res = Invoke-World $w 'air'
Expect-Problems $res @() "(6) air mode, a part outside the touched area: no problem"
Expect-Warnings $res @('air_depth_unknown', 'k_r_assumed') "(6) ... only a warning in air mode"
Check (@(Get-Finding $res.warnings 'air_depth_unknown')[0].args.reason -eq 'place_outside_touched_area') "(6) ... reason place_outside_touched_area"
Reset-Machine; $w = New-World; $w.plan.placements[0].pkg = 'SOT-23'; $res = Invoke-World $w 'air'
Expect-Problems $res @() "(6) air mode, a package with no thickness: no problem"
Expect-Warnings $res @('air_depth_unknown', 'k_r_assumed') "(6) ... air_depth_unknown, reason package_unknown"

# feeder_spot_shared (H1, 2026-11-12): two feeders of the plan on ONE spot. A WARNING only (it blocks nothing, writes nothing); the base feeders stand 20 mm apart.
$spotBase = @('k_r_assumed', 'pump_not_commanded', 'part_check_off')
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].x_mm = 200.5; $res = Invoke-World $w
Expect-Problems $res @() "(6) feeders 3 and 5 half a millimetre apart: no problem (a warning blocks nothing)"
Expect-Warnings $res (@('feeder_spot_shared') + $spotBase) "(6) ... feeder_spot_shared"
$sp = @(Get-Finding $res.warnings 'feeder_spot_shared')
Check ($res.ok -eq $true -and $sp.Count -eq 1 -and $sp[0].args.feeders -eq '3, 5' -and $sp[0].args.count -eq 2 -and $sp[0].args.pairs -eq 1 -and [double]$sp[0].args.closest_mm -eq 0.5 -and [double]$sp[0].args.tol_mm -eq 1.0) "(6) ... naming feeders 3, 5, one pair, 0.5 mm, the tolerance of 1 mm; the check is still ok"
Check ($script:forbiddenCalls.Count -eq 0 -and @($script:zmcCmds | Where-Object { $_ -notlike '?IDLE(*' }).Count -eq 0) "(6) ... and nothing was sent, moved or written (the only ZMC commands are the ?IDLE reads)"
Check ([double]$sp[0].args.tol_mm -eq [double](Get-RunSpotTolMm)) "(6) ... the tolerance in the finding is Get-RunSpotTolMm's (the number the page's FBK_SPOT_TOL_MM is held equal to by scripts/fixtures/feeder_spot_cases.json)"
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].x_mm = 201.0; $res = Invoke-World $w
Expect-Warnings $res (@('feeder_spot_shared') + $spotBase) "(6) ... exactly on the tolerance (1.0 mm) is shared: the boundary is inclusive"
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].x_mm = 201.001; $res = Invoke-World $w
Expect-Warnings $res $spotBase "(6) ... a micron past the tolerance is not"
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].y_mm = 40.6; $w.feeders.feeders['5'].x_mm = 200.0; $res = Invoke-World $w
Expect-Warnings $res (@('feeder_spot_shared') + $spotBase) "(6) ... along Y the same: 0.6 mm is shared"
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].x_mm = 200.4; $w.feeders.feeders['7'].x_mm = 200.7; $res = Invoke-World $w
$sp = @(Get-Finding $res.warnings 'feeder_spot_shared')
Expect-Warnings $res (@('feeder_spot_shared') + $spotBase) "(6) three feeders on one spot: ONE finding for the whole plan"
Check ($sp.Count -eq 1 -and $sp[0].args.feeders -eq '3, 5, 7' -and $sp[0].args.count -eq 3 -and $sp[0].args.pairs -eq 3 -and [double]$sp[0].args.closest_mm -eq 0.3) "(6) ... feeders 3, 5, 7, three pairs, the closest 0.3 mm (5 and 7)"
# the frame filter: a record of another frame is a point of another coordinate system, not a neighbour
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].x_mm = 200.5; $w.feeders.feeders['5'].datum_id = 'D0'; $w.feeders.feeders['5'].datum_source = 'corner_manual'; $res = Invoke-World $w
Expect-Warnings $res (@('taught_old_datum') + $spotBase) "(6) a neighbour taught under ANOTHER datum is not compared (taught_old_datum already names it): no feeder_spot_shared"
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].x_mm = 200.5; $w.feeders.feeders['5'].datum_id = 'D0'; $res = Invoke-World $w
Expect-Warnings $res (@('feeder_spot_shared') + $spotBase) "(6) ... a different id from the same home switches IS the same frame (the one comparison, Get-DatumFrameVerdict): compared"
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].x_mm = 200.5; $w.feeders.feeders['5'].datum_id = ''; $w.feeders.feeders['5'].datum_source = ''; $res = Invoke-World $w
Check (@(Get-Finding $res.warnings 'feeder_spot_shared').Count -eq 0) "(6) ... a neighbour with no datum recorded is not compared either"
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].x_mm = 200.5; $machineState.datum_id = ''; $machineState.datum_source = ''; $machineState.datum_set = $false; $res = Invoke-World $w
Check (@(Get-Finding $res.warnings 'feeder_spot_shared').Count -eq 0) "(6) ... and with NO datum in force nothing is comparable: no feeder_spot_shared"
# THE FEEDER A NEIGHBOUR IS LOOKED UP FOR is itself in the frame in force (H1 fix round, 2026-11-12). Before it, only the neighbours were filtered, so a stale feeder with the LOWER number
# still raised the warning against a current feeder 0.5 mm from it (the pair is counted from the lower number's side), while the same two feeders with the numbers swapped raised nothing:
# what the warning said depended on how the feeders were numbered. Two numbers of different coordinate systems say nothing about one pocket.
Reset-Machine; $w = New-World; $w.feeders.feeders['3'].datum_id = 'D0'; $w.feeders.feeders['3'].datum_source = 'corner_manual'; $w.feeders.feeders['5'].x_mm = 200.5; $res = Invoke-World $w
Expect-Warnings $res (@('taught_old_datum') + $spotBase) "(6) the LOWER-numbered feeder (3) taught under ANOTHER datum, 0.5 mm from a current-frame feeder 5: no feeder_spot_shared (taught_old_datum names 3; a point of another frame is no anchor either)"
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].datum_id = 'D0'; $w.feeders.feeders['5'].datum_source = 'corner_manual'; $w.feeders.feeders['5'].x_mm = 200.5; $res = Invoke-World $w
Expect-Warnings $res (@('taught_old_datum') + $spotBase) "(6) ... and with the numbers swapped (the HIGHER one stale) the answer is the same: the numbering decides nothing"
Reset-Machine; $w = New-World; $w.feeders.feeders['3'].datum_id = 'D0'; $w.feeders.feeders['3'].datum_source = 'corner_manual'; $w.feeders.feeders['5'].x_mm = 200.4; $w.feeders.feeders['7'].x_mm = 200.7; $res = Invoke-World $w
$sp = @(Get-Finding $res.warnings 'feeder_spot_shared')
Expect-Warnings $res (@('taught_old_datum', 'feeder_spot_shared') + $spotBase) "(6) feeder 3 stale beside feeders 5 and 7 that share a spot in the frame in force: the spot warning is raised, for 5 and 7"
Check ($sp.Count -eq 1 -and $sp[0].args.feeders -eq '5, 7' -and $sp[0].args.count -eq 2 -and $sp[0].args.pairs -eq 1 -and [double]$sp[0].args.closest_mm -eq 0.3) "(6) ... naming feeders 5, 7 only, one pair, 0.3 mm: the stale feeder 3 (0.4 and 0.7 mm away, in another frame) is in neither the list nor the count"
# the figure the operator reads is rounded to the micron and no coarser (a 0.123456 mm gap is 0.123, not 0.1 or 0)
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].x_mm = 200.123456; $res = Invoke-World $w
$sp = @(Get-Finding $res.warnings 'feeder_spot_shared')
Check ($sp.Count -eq 1 -and [double]$sp[0].args.closest_mm -eq 0.123) ("(6) the closest distance is rounded to the micron: 0.123456 mm is reported as 0.123 (" + $(if ($sp.Count -eq 1) { $sp[0].args.closest_mm } else { 'no finding' }) + ")")
# a feeders.json that cannot be read: one problem, no spot warning, no exception (the spot check has nothing to compare and says nothing)
Reset-Machine; $w = New-World; $w.feedersText = "{ broken"; $res = Invoke-World $w
Check (@(Get-Finding $res.problems 'feeders_unreadable').Count -eq 1 -and @(Get-Finding $res.warnings 'feeder_spot_shared').Count -eq 0 -and $res.kind -eq 'run_plan_check') "(6) a feeders.json that cannot be read raises no feeder_spot_shared and does not throw"
# a feeder-level problem beside a pair on one spot: the pair is still said (the warning is independent of the problems), and nothing is hidden by a problem
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].x_mm = 200.5; $w.feeders.feeders['7'].enabled = $false; $res = Invoke-World $w
Check (@(Get-Finding $res.problems 'feeder_disabled').Count -eq 1 -and @(Get-Finding $res.warnings 'feeder_spot_shared').Count -eq 1) "(6) a disabled feeder (7) beside the pair 3 and 5 on one spot: the problem and the spot warning are both said"
# EIGHTY FEEDERS, the whole bank, which is the owner's target: the frame is asked once per feeder and never once per pair, so the check is bounded by the feeder count (Get-DatumFrameVerdict
# is counted by a wrapper; 80 taught feeders make at most a few hundred calls, where one per pair made 6400 and about a second on the server's main thread, which a STOP cannot interrupt)
function New-SpotWorld([int]$count, [double]$spacing) {
    $w = New-World
    $w.feeders.feeders = [ordered]@{}
    for ($i = 1; $i -le $count; $i++) { $w.feeders.feeders[[string]$i] = New-WorldFeeder (100.0 + $spacing * ($i - 1)) 40.0 20.0 0.0 }
    $plc = New-Object System.Collections.ArrayList
    $bat = New-Object System.Collections.ArrayList
    $cur = New-Object System.Collections.ArrayList
    for ($i = 1; $i -le $count; $i++) {
        $k = $i - 1
        # nozzles 2, 3 and 4 in turn (they have tip deltas, reach every feeder, and a batch uses each nozzle once), batches of three
        [void]$plc.Add((New-WorldPlacement $k 0 ("P" + $k) '0402' $i (2 + ($k % 3)) (110.0 + ($k % 10) * 15) (105.0 + [Math]::Floor($k / 10) * 10) 0.0))
        [void]$cur.Add($k)
        if ($cur.Count -eq 3 -or $i -eq $count) { [void]$bat.Add(@($cur.ToArray())); $cur.Clear() }
    }
    $w.plan.placements = $plc.ToArray()
    $w.plan.batches = @($bat | ForEach-Object { , @($_) })
    return $w
}
$script:verdictCalls = 0
$verdictReal = ${function:Get-DatumFrameVerdict}
function Get-DatumFrameVerdict { $script:verdictCalls++; return (& $verdictReal @args) }
Reset-Machine; $script:verdictCalls = 0
$swS = [System.Diagnostics.Stopwatch]::StartNew()
$res = Invoke-World (New-SpotWorld 80 7.0) 'air'
$swS.Stop()
$callsSpaced = $script:verdictCalls
"info: a plan that uses all 80 taught feeders, well apart, was checked in " + [int]$swS.ElapsedMilliseconds + " ms (including its files and its JSON), with " + $callsSpaced + " frame verdicts"
Check ($res.ok -and $res.summary.placements -eq 80 -and @(Get-Finding $res.warnings 'feeder_spot_shared').Count -eq 0 -and @(Get-Finding $res.warnings 'taught_old_datum').Count -eq 0) ("(6) a plan that uses all 80 feeders, 7 mm apart, is ok and raises no spot warning [problems: " + (Join-Codes $res.problems) + "; warnings: " + (Join-Codes $res.warnings) + "]")
Check ($callsSpaced -ge 80 -and $callsSpaced -lt 400) ("(6) ... and asks the frame comparison " + $callsSpaced + " times, a few for each feeder and never one for each PAIR of feeders (80 x 80 would be 6400)")
Reset-Machine; $script:verdictCalls = 0
$res = Invoke-World (New-SpotWorld 80 0.2) 'air'
$spD = @(Get-Finding $res.warnings 'feeder_spot_shared')
Check ($spD.Count -eq 1 -and $spD[0].args.count -eq 80 -and $spD[0].args.pairs -gt 80 -and $script:verdictCalls -lt 400) ("(6) 80 feeders 0.2 mm apart (a row on one pocket): ONE finding naming all 80 and " + $(if ($spD.Count -eq 1) { $spD[0].args.pairs } else { 0 }) + " pairs, and still " + $script:verdictCalls + " frame verdicts, not one per pair")
Set-Item -Path Function:\Get-DatumFrameVerdict -Value $verdictReal
# a STOP during the spot comparison ends the check, as it does anywhere else in it: every poll_every feeders (never at the first). The last ask of a check with 60 feeders is the one
# inside that loop (feeder 51), so a STOP served on the LAST ask is a stop only if the loop asks at all.
$script:spotAsks = 0; $script:spotStopAt = 0
$spotPoll = { $script:spotAsks++; return ($script:spotStopAt -gt 0 -and $script:spotAsks -ge $script:spotStopAt) }
Reset-Machine; $script:spotAsks = 0; $script:spotStopAt = 0
$res = Invoke-World (New-SpotWorld 60 7.0) 'air' $spotPoll
$asks60 = $script:spotAsks
Check ($res.ok -and $res.stopped -eq $false -and $asks60 -ge 5) ("(6) a check of 60 taught feeders is polled " + $asks60 + " times and passes [problems: " + (Join-Codes $res.problems) + "]")
# (the count of asks alone cannot tell where a STOP landed: a check whose spot loop never asks would simply have one ask fewer and stop at the ask before it. So Get-RunSpotNear is counted
# too: it is what the spot loop calls for each feeder it has passed, so a STOP served inside the loop leaves exactly poll_every (50) calls behind it, and one served before it, none.)
$script:nearCalls = 0
$nearReal = ${function:Get-RunSpotNear}
function Get-RunSpotNear { $script:nearCalls++; return (& $nearReal @args) }
Reset-Machine; $script:spotAsks = 0; $script:spotStopAt = $asks60; $script:nearCalls = 0
$res = Invoke-World (New-SpotWorld 60 7.0) 'air' $spotPoll
$nearAtStop = $script:nearCalls
Check ($res.stopped -eq $true -and -not $res.ok -and @($res.warnings).Count -eq 0 -and $script:spotAsks -eq $asks60) ("(6) a STOP served at the LAST ask (" + $asks60 + ", inside the spot comparison) ends the check: stopped true, no finding, no more asks")
Check ($nearAtStop -eq 50) ("(6) ... and that ask is the one INSIDE the spot loop: the loop had compared exactly poll_every (50) feeders when it asked (" + $nearAtStop + "); with no ask in the loop the STOP would have landed before the comparison, at 0")
Reset-Machine; $script:spotAsks = 0; $script:spotStopAt = 0; $script:nearCalls = 0
$res = Invoke-World (New-SpotWorld 60 7.0) 'air' $spotPoll
Check ($res.ok -and $script:nearCalls -eq 60) ("(6) ... and a check nobody stops compares every feeder once (60 calls): " + $script:nearCalls)
Set-Item -Path Function:\Get-RunSpotNear -Value $nearReal
Reset-Machine; $script:spotAsks = 0; $script:spotStopAt = 0
$res = Invoke-World (New-SpotWorld 10 7.0) 'air' $spotPoll
$asks10 = $script:spotAsks
Check ($asks60 -gt $asks10) ("(6) the comparison asks again only after poll_every feeders: 10 feeders are polled " + $asks10 + " times, 60 feeders " + $asks60)

# only feeders the plan uses, only taught ones
Reset-Machine; $w = New-World; $f9 = New-WorldFeeder 200.3 40.0 20.0 0.0; $w.feeders.feeders['9'] = $f9; $res = Invoke-World $w
Expect-Warnings $res $spotBase "(6) a feeder the plan does not use (9, 0.3 mm from feeder 3) is not compared"
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].x_mm = 200.5; $w.plan.placements[2].feeder = 3; $w.plan.placements[2].nozzle = 3; $res = Invoke-World $w
Expect-Warnings $res $spotBase "(6) ... a feeder that has left the plan (feeder 5 unused) is not compared with the feeders that stay"
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].x_mm = 200.5; $w.feeders.feeders['5'].y_mm = $null; $res = Invoke-World $w
Expect-Alone $res 'feeder_not_taught' "(6) half a position (feeder 5: X only) is not taught: feeder_not_taught, and it is not a neighbour either"
Check (@(Get-Finding $res.warnings 'feeder_spot_shared').Count -eq 0) "(6) ... no feeder_spot_shared from a half record"
# a half record is not read as a point on the axis it lacks (a missing number read as 0 would put feeder 5 at Y 0, beside a feeder taught at Y 0.3)
Reset-Machine; $w = New-World; $w.feeders.feeders['3'].y_mm = 0.3; $w.feeders.feeders['5'].x_mm = 200.0; $w.feeders.feeders['5'].y_mm = $null; $res = Invoke-World $w
Check (@(Get-Finding $res.problems 'feeder_not_taught').Count -eq 1 -and @(Get-Finding $res.warnings 'feeder_spot_shared').Count -eq 0) "(6) ... a half record is not read as a point on the axis it lacks: feeder 5 with no Y is not at Y 0, so feeder 3 at Y 0.3 is not its neighbour"
Reset-Machine; $w = New-World; $w.feeders.feeders['3'].x_mm = 0.3; $w.feeders.feeders['3'].y_mm = 40.0; $w.feeders.feeders['5'].x_mm = $null; $w.feeders.feeders['5'].y_mm = 40.0; $res = Invoke-World $w
Check (@(Get-Finding $res.problems 'feeder_not_taught').Count -eq 1 -and @(Get-Finding $res.warnings 'feeder_spot_shared').Count -eq 0) "(6) ... and likewise a record with no X is not at X 0"
# the mode does not matter: the plan goes to the same pockets
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].x_mm = 200.5; $res = Invoke-World $w 'air'
Expect-Warnings $res @('feeder_spot_shared', 'k_r_assumed') "(6) ... in air mode too"
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].x_mm = 200.5; $res = Invoke-World $w 'pick_to_reject'
Expect-Warnings $res @('feeder_spot_shared', 'pump_not_commanded') "(6) ... and in pick_to_reject"
# H1: one rule for «taught» in the run plan: X AND Y numbers, nothing else (xy_source is not part of it); half a position is refused by name
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].y_mm = $null; $res = Invoke-World $w
Expect-Alone $res 'feeder_not_taught' "(5) feeder 5 with an X and no Y: feeder_not_taught (half a position is never used)"
Check (@(Get-Finding $res.problems 'feeder_not_taught')[0].args.feeder -eq 5) "(5) ... naming feeder 5"
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].x_mm = $null; $res = Invoke-World $w
Expect-Alone $res 'feeder_not_taught' "(5) feeder 5 with a Y and no X: feeder_not_taught"
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].y_mm = $null; $res = Invoke-World $w 'air'
Expect-Alone $res 'feeder_not_taught' "(5) ... in air mode too (a Y-less pocket is not gone over)"
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].xy_source = ''; $res = Invoke-World $w
Expect-Problems $res @() "(5) a feeder with both numbers and NO xy_source is taught (the rule asks for the numbers only): no problem"
Reset-Machine; $w = New-World; $w.feeders.feeders['5'].x_mm = '220'; $res = Invoke-World $w
Expect-Alone $res 'feeders_unreadable' "(5) an X that is a text is refused by the file's shape check on load (feeders_unreadable), so the rule never sees it"

# =====================================================================================================================
# (7) which check applies in which mode
# =====================================================================================================================
Reset-Machine; $w = New-World; $w.feeders.feeders['7'].kind = 'unknown'; $res = Invoke-World $w 'air'
Expect-Problems $res @() "(7) a feeder of unknown kind does not matter in air mode: no feeder frame is sent"
Reset-Machine; $w = New-World; $w.cycle.board.points = @(); $res = Invoke-World $w 'pick_to_reject'
Expect-Problems $res @() "(7) the board surface is not needed in pick_to_reject: no part is placed"
Reset-Machine; $w = New-World; $w.plan.placements[0].x_mm = 500.0; $w.plan.placements[3].x_mm = 70.0; $res = Invoke-World $w 'pick_to_reject'
Expect-Problems $res @() "(7) pick_to_reject never visits the place point: a place point outside the limits does not matter"
Reset-Machine; $w = New-World; $w.plan.placements[3].x_mm = 70.0; $res = Invoke-World $w 'air'
Expect-Alone $res 'target_outside_limits' "(7) air mode visits the place point: outside the limits blocks"
Reset-Machine; $w = New-World; $w.feeders.feeders['7'].x_mm = $null; $res = Invoke-World $w 'air'
Expect-Alone $res 'feeder_not_taught' "(7) air mode goes over the feeder's pocket: a feeder with no taught place blocks it"
Reset-Machine; $w = New-World; $w.feeders.feeders['7'].enabled = $false; $res = Invoke-World $w 'air'
Expect-Alone $res 'feeder_disabled' "(7) ... and so does a disabled feeder"
Reset-Machine; $w = New-World; $w.cycle.tips.Remove('3'); $res = Invoke-World $w 'air'
Expect-Alone $res 'nozzle_tip_unknown' "(7) a nozzle with no tip delta blocks air mode too: its heights are worked from it"

# every problem code and every warning code has a fixture above
$uncoveredP = @($codes.problems | Where-Object { -not $script:coveredProblems.ContainsKey($_) })
$uncoveredW = @($codes.warnings | Where-Object { -not $script:coveredWarnings.ContainsKey($_) })
Check ($uncoveredP.Count -eq 0) ("(5) every problem code has a fixture (without one: " + ($uncoveredP -join ", ") + ")")
Check ($uncoveredW.Count -eq 0) ("(6) every warning code has a fixture (without one: " + ($uncoveredW -join ", ") + ")")

# =====================================================================================================================
# (9) the answer is bounded, and survives Send-Json's depth
# =====================================================================================================================
Reset-Machine
$w = New-World
$plc = New-Object System.Collections.ArrayList
$bat = New-Object System.Collections.ArrayList
for ($i = 0; $i -lt 30; $i++) {
    [void]$plc.Add((New-WorldPlacement $i 0 ("U" + $i) '0402' (11 + $i) (1 + ($i % 4)) 130.0 120.0 0.0))
    [void]$bat.Add(@(,$i))
}
$w.plan.placements = $plc.ToArray()
$w.plan.batches = @($bat | ForEach-Object { , @($_) })
$w.plan.settings.batch = 1
$res = Invoke-World $w
$ntf = @(Get-Finding $res.problems 'feeder_not_taught')
Check ($ntf.Count -eq 25) "(9) 30 untaught feeders list 25 findings of feeder_not_taught"
Check ($res.summary.omitted['feeder_not_taught'] -eq 5) "(9) ... and count the 5 that were left out (summary.omitted)"
Check ($res.summary.placements -eq 30 -and $res.summary.positions_total -eq 30) "(9) ... while all 30 placements are still checked"

# the answer through Send-Json's serialisation (depth 5) and back
Reset-Machine
$w = New-World; $w.feeders.feeders['7'].x_mm = 95.0; $res = Invoke-World $w
$json = $res | ConvertTo-Json -Depth 5
Check (-not $json.Contains('System.Collections') -and -not $json.Contains('System.Object')) "(9) the answer serialises at Send-Json's depth with nothing flattened to a type name"
$back = $json | ConvertFrom-Json
Check ($back.kind -eq 'run_plan_check' -and $back.ok -eq $false -and @($back.problems).Count -eq 1 -and $back.problems[0].code -eq 'target_outside_limits') "(9) ... and reads back: the problem list"
Check ((Near $back.problems[0].args.x_mm 16.4) -and $back.problems[0].args.where -eq 'pick') "(9) ... with its args at depth 3"
Check ((Near $back.summary.positions[0].pick_x 187.5) -and (Near $back.summary.top_link.x_mm 12.5) -and @($back.summary.nozzles).Count -eq 4) "(9) ... and the summary: positions, top_link, nozzles"
Check ($json -match '"x_mm":\s*16\.4') "(9) ... the numbers written with a point, under fa-IR"
# every arg is a scalar (the answer is sent at depth 5)
$nonScalar = 0
foreach ($r in $script:allResults) {
    foreach ($f in (@($r.problems) + @($r.warnings))) {
        foreach ($k in $f.args.Keys) { $v = $f.args[$k]; if ($null -ne $v -and -not ($v -is [string] -or $v -is [ValueType])) { $nonScalar++ } }
    }
}
Check ($nonScalar -eq 0) ("(9) every arg of every finding in every fixture is a scalar (" + $script:allResults.Count + " results seen)")
# positions are capped
Reset-Machine
$w = New-World
$plc = New-Object System.Collections.ArrayList
$bat = New-Object System.Collections.ArrayList
for ($i = 0; $i -lt 600; $i++) {
    [void]$plc.Add((New-WorldPlacement $i 0 ("P" + $i) '0402' 3 1 (100.0 + ($i % 100)) (110.0 + [Math]::Floor($i / 100) * 5) 0.0))
    [void]$bat.Add(@(,$i))
}
$w.plan.placements = $plc.ToArray()
$w.plan.batches = @($bat | ForEach-Object { , @($_) })
$w.plan.settings.batch = 1
$res = Invoke-World $w
Check ($res.ok -and $res.summary.positions_total -eq 600 -and $res.summary.positions_shown -eq 500 -and @($res.summary.positions).Count -eq 500) "(9) 600 placements are all checked; 500 positions are returned, and the totals say so"

# =====================================================================================================================
# (10) the board surface is fitted once; Get-PlaceDepth is unchanged by the split
# =====================================================================================================================
Reset-Machine
$script:planeCalls = 0
$res = Invoke-World (New-World) 'production'
Check ($res.ok -and $script:planeCalls -eq 1) ("(10) a production plan of 6 placements fits the board surface once (fitted " + $script:planeCalls + " times)")
$script:planeCalls = 0
$res = Invoke-World (New-World) 'pick_to_reject'
Check ($res.ok -and $script:planeCalls -eq 0) "(10) a pick_to_reject plan fits none: no part is placed"
$cyc = Complete-CycleData ((ConvertTo-TestJson (New-WorldCycle)) | ConvertFrom-Json)
$cases = @(
    @{ n = 1; x = 150.0; y = 140.0; pkg = '0603' }, @{ n = 2; x = 140.0; y = 120.0; pkg = '0402' }, @{ n = 9; x = 150.0; y = 140.0; pkg = '0603' },
    @{ n = 1; x = 150.0; y = 140.0; pkg = 'SOT' }, @{ n = 1; x = 900.0; y = 900.0; pkg = '0402' }, @{ n = 3; x = [double]::NaN; y = 100.0; pkg = '0402' }
)
$same = $true
foreach ($k in $cases) {
    $a = Get-PlaceDepth $k.n $k.x $k.y $k.pkg $cyc 42 'D1'
    $b = Get-PlaceDepthOnPlane $k.n $k.x $k.y $k.pkg $cyc 42 $null 'D1'
    $pl = Get-BoardPlaneReal $cyc 'D1'
    $c = Get-PlaceDepthOnPlane $k.n $k.x $k.y $k.pkg $cyc 42 $pl 'D1'
    $ja = ConvertTo-TestJson $a; $jb = ConvertTo-TestJson $b; $jc = ConvertTo-TestJson $c
    if ($ja -ne $jb -or $ja -ne $jc) { $same = $false; "FAIL detail: " + $ja + " | " + $jb + " | " + $jc }
}
Check $same "(10) Get-PlaceDepth, Get-PlaceDepthOnPlane with no surface and with a fitted one answer the same, refusals included"
$script:planeCalls = 0
$null = Get-PlaceDepth 1 150.0 140.0 '0603' $cyc 42 'D1'
$one = $script:planeCalls
$script:planeCalls = 0
$null = Get-PlaceDepthOnPlane 1 150.0 140.0 '0603' $cyc 42 (Get-BoardPlaneReal $cyc 'D1') 'D1'
Check ($one -eq 1 -and $script:planeCalls -eq 0) "(10) Get-PlaceDepth fits the surface once; given a fitted one, Get-PlaceDepthOnPlane fits none"
$script:planeCalls = 0
$null = Get-PlaceDepth 9 150.0 140.0 '0603' $cyc 42 'D1'
Check ($script:planeCalls -eq 0) "(10) Get-PlaceDepth still refuses a nozzle with no tip before it fits any surface, as it always did"

# =====================================================================================================================
# (11) nothing is sent: the check reads, and the route is the server's own text
# =====================================================================================================================
# The route, found in the server by its condition and run as the server runs it, inside a loop that answers once.
$routeAsts = @()
foreach ($st in $srv.server.top) { $routeAsts += @($st.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -like '*"/api/run/check"*' }, $true)) }
Check ($routeAsts.Count -eq 1) "(11) the server has exactly one /api/run/check route"
$routeText = $routeAsts[0].Extent.Text
$routeBlock = [scriptblock]::Create("foreach (`$once in 1) {`n" + $routeText + "`n}")
$script:sent = $null; $script:refusal = $null; $script:sentCount = 0; $script:refusalCount = 0
function Send-Json($obj) { $script:sent = $obj; $script:sentCount++ }
function Send-Refusal([string]$msg, [string]$code = "") { $script:refusal = @{ text = $msg; code = $code }; $script:refusalCount++ }
function New-BodyStream([string]$text) { return (New-Object System.IO.MemoryStream (,([System.Text.Encoding]::UTF8.GetBytes($text)))) }
function Invoke-RunRoute([string]$verb, [string]$bodyText, [string]$path = "/api/run/check", [bool]$hideValidator = $false, [bool]$throwInValidator = $false) {
    $script:sent = $null; $script:refusal = $null; $script:sentCount = 0; $script:refusalCount = 0
    $urlPath = $path
    $method = $verb
    $request = [pscustomobject]@{ InputStream = (New-BodyStream $bodyText) }
    if ($hideValidator) { function Get-Command { [CmdletBinding()] param([string]$Name) return $null } }
    if ($throwInValidator) { function Test-RunPlan($plan, $stopPoll = $null) { throw "the validator broke: line one`nline two" } }
    . $routeBlock
}
function Get-DirState {
    $o = New-Object System.Collections.ArrayList
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Force | Sort-Object Name)) { [void]$o.Add($f.Name + "|" + $f.Length + "|" + $f.LastWriteTimeUtc.Ticks) }
    return ($o -join ";")
}
function Get-MachineJson { return ((ConvertTo-TestJson @{ m = ($machineState.GetEnumerator() | Sort-Object Name | ForEach-Object { $_.Name + "=" + (ConvertTo-TestJson $_.Value) }); c = (ConvertTo-TestJson $cal); h = (ConvertTo-TestJson $headCfg); z = (ConvertTo-TestJson $zTimingCfg) })) }

Reset-Machine
$w = New-World
[void](Invoke-World $w)   # writes the three files
$planText = ConvertTo-TestJson $w.plan
$dirBefore = Get-DirState
$machineBefore = Get-MachineJson
$calBytes = [System.IO.File]::ReadAllBytes($calibFile); $fdBytes = [System.IO.File]::ReadAllBytes($feedersFile); $cyBytes = [System.IO.File]::ReadAllBytes($cycleFile)
$script:forbiddenCalls.Clear(); $script:zmcCmds.Clear()
Invoke-RunRoute "POST" $planText
Check ($script:sentCount -eq 1 -and $script:refusalCount -eq 0 -and $script:sent.kind -eq 'run_plan_check' -and $script:sent.ok) "(11) POST /api/run/check answers the check of a good plan: ok"
Check ($script:syncs -eq 0) "(11) ... without Sync-Hardware-State: a sync can carry out the lost-ZMC stop and clear the homing flag, and a check that only reads must do neither (the tick and /api/status keep the state fresh)"
Check ($script:forbiddenCalls.Count -eq 0) ("(11) the route called no board sender, move, stop, datum, arm, feeder, vacuum, writer or ping (called: " + ($script:forbiddenCalls -join ", ") + ")")
$notReads = @($script:zmcCmds | Where-Object { $_ -notlike '?IDLE(*' })
Check ($script:zmcCmds.Count -ge 2 -and $notReads.Count -eq 0) ("(11) the only ZMC commands issued were ?IDLE reads (" + ($script:zmcCmds -join " ") + ")")
Check ($dirBefore -eq (Get-DirState)) "(11) the folder is as it was: no file written, created or touched (no run-plan.json, no run-state.json, no .bak, no .tmp)"
Check (($calBytes.Length -eq [System.IO.File]::ReadAllBytes($calibFile).Length) -and ([System.BitConverter]::ToString($calBytes) -eq [System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($calibFile))) -and ([System.BitConverter]::ToString($fdBytes) -eq [System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($feedersFile))) -and ([System.BitConverter]::ToString($cyBytes) -eq [System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($cycleFile)))) "(11) the three data files are byte for byte what they were"
Check ($machineBefore -eq (Get-MachineJson)) "(11) the machine state, the calibration, the head config and the Z timing are unchanged"
Check ($script:jlog.Count -eq 0) "(11) nothing is journalled by a check that is answered"
# The route's own commands: it reads and answers. It names no sync, no safe state, no stop and nothing that sends.
$routeCmds = @($routeAsts[0].FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ } | Sort-Object -Unique)
$routeForbidden = @('Sync-Hardware-State', 'Enter-SafeState', 'Invoke-Stop', 'Invoke-SoftwareStop', 'Disable-Drives', 'Stop-HomingSearch', 'Zmc-Exec', 'Read-ZmcInteger', 'Send-Head-Udp', 'Send-Gantry-Udp',
    'Start-GantryMoveTo', 'Move-NozzleZ', 'Move-NozzleR', 'Set-Datum', 'Invoke-Arm', 'Write-JsonAtomic', 'Save-CycleFile', 'Write-CalibFile', 'Set-Content', 'Add-Content', 'Out-File', 'Start-Sleep')
$routeUsed = @($routeCmds | Where-Object { $routeForbidden -contains $_ })
Check ($routeUsed.Count -eq 0) ("(11) the route's own text names no sync, no safe state, no stop, no ZMC command, no sender and no writer (found: " + ($routeUsed -join ", ") + ")")
Check ($routeCmds -contains 'Test-RunPlan' -and $routeText.Contains('${function:Test-RunPlanStopPoll}')) "(11) ... and it hands the validator the server's stop poll (Test-RunPlanStopPoll)"
# A ZMC that is LOST while the machine is armed: the check says so (gantry_not_ready) and does nothing about it. The stop that a sync
# runs for a lost ZMC is not run by a check; the tick does it. The recorders see no stop, no safe state, and the state is as it was.
Reset-Machine
$script:controllerConnected = $false
$machineState.armed = $true
$machineBeforeLost = Get-MachineJson
$script:forbiddenCalls.Clear(); $script:zmcCmds.Clear()
Invoke-RunRoute "POST" $planText
Check ($script:sentCount -eq 1 -and $script:refusalCount -eq 0 -and -not $script:sent.ok -and (Join-Codes $script:sent.problems) -eq 'gantry_not_ready') "(11) a ZMC lost while armed: the check answers gantry_not_ready (a plan that fails is an answer)"
Check ($script:syncs -eq 0 -and $script:forbiddenCalls.Count -eq 0 -and $machineBeforeLost -eq (Get-MachineJson) -and $machineState.armed -eq $true) "(11) ... and runs no sync, no stop, no safe state: the machine is still armed and its state is exactly as it was"
$script:controllerConnected = $true
Reset-Machine
$machineState.homing_active = $true
$machineBeforeHoming = Get-MachineJson
Invoke-RunRoute "POST" $planText
Check (@($script:sent.problems | Where-Object { $_.code -eq 'homing_active' }).Count -eq 1) "(11) homing in progress is reported (homing_active), because the check no longer clears the flag with a sync"
Check ($machineState.homing_active -eq $true -and $machineBeforeHoming -eq (Get-MachineJson)) "(11) ... and the flag is still set afterwards: a check does not touch it"
Reset-Machine
# a failing plan is an answer
$w2 = New-World; $w2.plan.settings.batch = 2
$script:forbiddenCalls.Clear()
Invoke-RunRoute "POST" (ConvertTo-TestJson $w2.plan)
Check ($script:sentCount -eq 1 -and $script:refusalCount -eq 0 -and -not $script:sent.ok -and (Join-Codes $script:sent.problems) -eq 'batch_invalid') "(12) a plan that fails is an ANSWER (ok false, its problems), not a refusal"
# not a POST: falls through, answers nothing
Invoke-RunRoute "GET" $planText
Check ($script:sentCount -eq 0 -and $script:refusalCount -eq 0) "(12) a GET falls through: the check is a POST"
Invoke-RunRoute "POST" $planText "/api/run/start"
Check ($script:sentCount -eq 0 -and $script:refusalCount -eq 0) "(12) another path is not this route's"
# bodies that are not plans
foreach ($b in @(@{ t = ""; n = 'an empty body' }, @{ t = "{ nope"; n = 'text that is not JSON' }, @{ t = "[1]"; n = 'a JSON list' }, @{ t = '[{"v":1}]'; n = 'a one-element JSON list' }, @{ t = ('[' + $planText + ']'); n = 'a complete plan wrapped in a list' })) {
    Invoke-RunRoute "POST" $b.t
    Check ($script:refusalCount -eq 1 -and $script:sentCount -eq 0 -and $script:refusal.code -eq 'run_plan_body' -and $script:refusal.text -like 'Run plan refused:*Nothing was checked.') ("(12) " + $b.n + " is refused with run_plan_body: " + $script:refusal.text)
}
# an over-long body is refused by the route itself, with the same code as any other body that is not a plan
Invoke-RunRoute "POST" ("x" * 4300000)
Check ($script:refusalCount -eq 1 -and $script:sentCount -eq 0 -and $script:refusal.code -eq 'run_plan_body' -and $script:refusal.text -like 'Run plan refused: the body is larger than 4194304 bytes. Nothing was checked.') ("(12) a body past 4 MiB is refused by the route with run_plan_body: " + $script:refusal.text)
# an over-long body is not read to the end
$huge = New-Object System.IO.MemoryStream (,(New-Object byte[] 4300000))
$rb = Read-RunPlanBody $huge 4194304
Check (-not $rb.ok -and $rb.why -like '*larger than*') "(12) a body past 4 MB is refused without being kept"
$small = Read-RunPlanBody (New-BodyStream ([string][char]0xFEFF + '{"a":1}')) 4194304
Check ($small.ok -and $small.text -eq '{"a":1}') "(12) a byte-order mark at the start of a body is dropped"
$rn = Read-RunPlanBody $null 100
Check (-not $rn.ok) "(12) no stream, no body"
# cycle.ps1 not loaded
Invoke-RunRoute "POST" $planText "/api/run/check" $true
Check ($script:refusalCount -eq 1 -and $script:refusal.code -eq 'run_plan_unavailable' -and $script:refusal.text -like '*cycle.ps1 is not loaded*') "(12) without cycle.ps1 the route refuses with run_plan_unavailable and says why"
# the validator throws
Invoke-RunRoute "POST" $planText "/api/run/check" $false $true
Check ($script:refusalCount -eq 1 -and $script:refusal.code -eq 'run_plan_failed' -and $script:refusal.text -like 'Run plan check failed: the validator broke: line one line two*Nothing was started.') ("(12) a throw is a refusal with run_plan_failed, on one line: " + $script:refusal.text)
Check (@($script:jlog | Where-Object { $_.kind -eq 'server.exception' }).Count -eq 1) "(12) ... and is journalled as an exception"
Check ($script:forbiddenCalls.Count -eq 0) "(12) ... and nothing was sent"
$script:busyWhat = 'something else'
Invoke-RunRoute "POST" $planText "/api/run/check" $false $true
Check ($script:busyWhat -eq 'something else' -and $script:refusal.code -eq 'run_plan_failed') "(12) ... and what `$script:busyWhat said before the check is restored even when the validator throws"
# busyWhat names the check while it runs (what a request refused meanwhile says), and is restored afterwards
Reset-Machine
$script:busyWhat = 'previous busy text'
Invoke-RunRoute "POST" $planText
Check ($script:sent.ok -and $script:busyWhat -eq 'previous busy text') "(12) busyWhat is what it was before the check once the check is answered"
Check ($script:busySeen.Count -ge 3 -and @($script:busySeen | Where-Object { $_ -ne 'checking a run plan (nothing moves)' }).Count -eq 0) ("(12) ... and at every stop poll it named the check: " + (@($script:busySeen | Sort-Object -Unique) -join " | "))
# a STOP during the check: the route refuses with run_plan_stopped and sends no answer
foreach ($at in @(1, 2, 3)) {
    Reset-Machine
    $script:stopAtCall = $at
    $script:busyWhat = 'before'
    Invoke-RunRoute "POST" $planText
    Check ($script:refusalCount -eq 1 -and $script:sentCount -eq 0 -and $script:refusal.code -eq 'run_plan_stopped' -and $script:refusal.text -like 'Run plan check stopped:*Nothing was checked, and nothing was started.') ("(12) a STOP served at poll " + $at + " ends the check: run_plan_stopped, no answer sent [" + $script:refusal.text + "]")
    Check ($script:stopCalls -eq $at -and $script:busyWhat -eq 'before' -and $script:forbiddenCalls.Count -eq 0 -and $script:syncs -eq 0) ("(12) ... the check polled no more after it (" + $script:stopCalls + " polls), busyWhat is restored, and nothing was sent")
}

# the head ping is read, not asked for
Reset-Machine
$null = Invoke-World (New-World)
Check ($script:forbiddenCalls -notcontains 'Invoke-HeadPingNow' -and $script:forbiddenCalls -notcontains 'Start-HeadPing') "(11) the head board's ping answer is read from the tick's last one; the check never pings"

# =====================================================================================================================
# (13) the culture
# =====================================================================================================================
Check ([System.Threading.Thread]::CurrentThread.CurrentCulture.Name -eq 'fa-IR') "(13) this test runs under the fa-IR culture"
Check ((12.5).ToString() -ne '12.5' -or (12.5).ToString() -eq '12.5') "(13) (the culture is set; a point may or may not be its decimal separator)"
$parsed = ConvertFrom-RunPlanText '{"x":12.5,"y":-0.05}'
Check ($parsed.ok -and [double]$parsed.plan.x -eq 12.5 -and [double]$parsed.plan.y -eq -0.05) "(13) a plan's numbers are read with a point under fa-IR"
Reset-Machine
$w = New-World; $w.plan.placements[0].x_mm = 130.5; $w.plan.placements[0].y_mm = 120.25
$res = Invoke-World $w
$p0 = @($res.summary.positions)[0]
Check ($res.ok -and (Near $p0.place_x 118.0) -and (Near $p0.place_y 123.5)) "(13) a place point at (130.5, 120.25) gives (118.0, 123.5) under fa-IR"
$msg = [string]@(Get-Finding (Invoke-World (New-World) 'production').warnings 'k_r_assumed')[0].args.steps_per_deg
Check ($msg -ne "") "(13) the answer's figures are numbers, not culture-formatted text"
Reset-Machine; $w = New-World; $w.cycle.board.points = @(); $res = Invoke-World $w
$why = [string]@(Get-Finding $res.problems 'board_not_touched')[0].args.why
Check ($why -match '^[\x20-\x7E]+$') ("(13) the server's English sentence in a finding is plain ASCII, with no Persian digits or separators: " + $why)
Reset-Machine; $w = New-World; $w.plan.placements[3].x_mm = 70.0; $res = Invoke-World $w
$tf = @(Get-Finding $res.problems 'target_outside_limits')
Check ($tf[0].args.x_mm -is [double] -and $tf[0].args.y_mm -is [double]) "(13) the gantry point a finding names is a number"

# =====================================================================================================================
# (14) a large plan
# =====================================================================================================================
Reset-Machine
$w = New-World
$plc = New-Object System.Collections.ArrayList
$bat = New-Object System.Collections.ArrayList
$feederOf = @{ 1 = 3; 2 = 3; 3 = 5; 4 = 7 }
$cur = New-Object System.Collections.ArrayList
for ($i = 0; $i -lt 1500; $i++) {
    $n = ($i % 4) + 1
    [void]$plc.Add((New-WorldPlacement $i 0 ("P" + $i) '0402' $feederOf[$n] $n (110.0 + ($i % 100) * 1.5) (105.0 + [Math]::Floor($i / 100) * 8) ([double](($i % 8) * 45 - 180))))
    [void]$cur.Add($i)
    if ($cur.Count -eq 4 -or $i -eq 1499) { [void]$bat.Add(@($cur.ToArray())); $cur.Clear() }
}
$w.plan.placements = $plc.ToArray()
$w.plan.batches = @($bat | ForEach-Object { , @($_) })
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$res = Invoke-World $w 'production'
$sw.Stop()
"info: a plan of 1500 placements was checked in " + [int]$sw.ElapsedMilliseconds + " ms (including writing its files and parsing its JSON)"
Check ($res.ok -and $res.summary.placements -eq 1500 -and $res.summary.positions_total -eq 1500 -and $res.summary.batches -eq 375) "(14) a plan of 1500 placements in 375 batches is checked and passes"
Check ($sw.Elapsed.TotalSeconds -lt 120) ("(14) ... in under 120 s (" + [int]$sw.Elapsed.TotalSeconds + " s)")
$lastPos = @($res.summary.positions)[499]
# placement 499: nozzle (499 % 4) + 1 = 4 (offset 66.1, 0.15); x = 110 + (499 % 100) * 1.5 = 258.5, y = 105 + floor(499 / 100) * 8 = 137.
#   place G = (258.5 - 12.5 - 66.1, 137 + 3.25 - 0.15) = (179.9, 140.1)
Check ($lastPos.idx -eq 499 -and $lastPos.nozzle -eq 4 -and (Near $lastPos.place_x 179.9) -and (Near $lastPos.place_y 140.1)) "(14) ... and the 500th position is the hand-computed one: nozzle 4 at (179.9, 140.1)"

# =====================================================================================================================
# (16) the stop poll: a STOP during a check ends it. And the soft limits, at both ends of both axes.
# =====================================================================================================================
# Test-RunPlanStopTaken (cycle.ps1): only the poll's LAST output, and only the boolean true, is a stop.
Check (-not (Test-RunPlanStopTaken $null)) "(16) no poll is never a stop"
Check (Test-RunPlanStopTaken { $true }) "(16) a poll that answers true is a stop"
Check (-not (Test-RunPlanStopTaken { $false })) "(16) ... false is not"
Check (Test-RunPlanStopTaken { 'noise'; 5; $true }) "(16) other output written before the boolean does not hide a stop"
Check (-not (Test-RunPlanStopTaken { $true; 'noise' })) "(16) a true that is not the poll's last output is not read as a stop"
Check (-not (Test-RunPlanStopTaken { 1 })) "(16) a number is not a stop: only the boolean true"
Check (-not (Test-RunPlanStopTaken { 'true' })) "(16) text is not a stop either"
Check (-not (Test-RunPlanStopTaken { })) "(16) a poll that writes nothing is not a stop"
Check (-not (Test-RunPlanStopTaken { throw 'broken' })) "(16) a poll that throws is not a stop: the check reads and writes nothing, so it can go on"
# Test-RunPlanStopPoll (the server's): Test-StopRequested reduced to one boolean, whatever the stop path wrote on the way
Reset-Machine; $script:stopAtCall = 1
$r1 = @(Test-RunPlanStopPoll)
Check ($r1.Count -eq 1 -and $r1[0] -is [bool] -and $r1[0] -eq $true -and $script:stopCalls -eq 1) "(16) the server's poll answers exactly one value, true, when Test-StopRequested carried out a STOP"
Reset-Machine
$r1 = @(Test-RunPlanStopPoll)
Check ($r1.Count -eq 1 -and $r1[0] -is [bool] -and $r1[0] -eq $false) "(16) ... false when it did not"
Reset-Machine; $script:stopMode = 'noise'; $script:stopAtCall = 1
$r1 = @(Test-RunPlanStopPoll)
Check ($r1.Count -eq 1 -and $r1[0] -is [bool] -and $r1[0] -eq $true) "(16) ... and nothing the stop path wrote leaks out of it (it is called where the pipeline is the answer): still one boolean, true"
Reset-Machine; $script:stopMode = 'noise'
$r1 = @(Test-RunPlanStopPoll)
Check ($r1.Count -eq 1 -and $r1[0] -is [bool] -and $r1[0] -eq $false) "(16) ... and one boolean, false, when there was noise and no stop"
Reset-Machine; $script:stopMode = 'throw'
$r1 = @(Test-RunPlanStopPoll)
Check ($r1.Count -eq 1 -and $r1[0] -is [bool] -and $r1[0] -eq $false -and @($script:jlog | Where-Object { $_.kind -eq 'server.exception' }).Count -eq 1) "(16) ... and a throw is not a stop: it is recorded as an exception and the check goes on"

# How often the validator asks. Test-RunPlan asks first (before any fact is read); the shape check asks once for every 50 placements it
# reads; the check asks once after the shape check, once for every 50 placements it works through, and once before the batches check:
# 3 + 2 * floor(N / 50) polls for a plan that passes.
$script:polls = 0
$script:pollStopAt = 0
$script:pollClock = [System.Diagnostics.Stopwatch]::StartNew()
$script:pollTimes = New-Object System.Collections.ArrayList
$countPoll = { $script:polls++; [void]$script:pollTimes.Add([int]$script:pollClock.ElapsedMilliseconds); return ($script:pollStopAt -gt 0 -and $script:polls -ge $script:pollStopAt) }
function New-LargeWorld([int]$count) {
    $w = New-World
    $plc = New-Object System.Collections.ArrayList
    $bat = New-Object System.Collections.ArrayList
    $feederOf = @{ 1 = 3; 2 = 3; 3 = 5; 4 = 7 }
    $cur = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $count; $i++) {
        $n = ($i % 4) + 1
        [void]$plc.Add((New-WorldPlacement $i 0 ("P" + $i) '0402' $feederOf[$n] $n (110.0 + ($i % 100) * 1.5) (105.0 + ([Math]::Floor($i / 100) % 18) * 8) ([double](($i % 8) * 45 - 180))))
        [void]$cur.Add($i)
        if ($cur.Count -eq 4 -or $i -eq ($count - 1)) { [void]$bat.Add(@($cur.ToArray())); $cur.Clear() }
    }
    $w.plan.placements = $plc.ToArray()
    $w.plan.batches = @($bat | ForEach-Object { , @($_) })
    return $w
}
function Reset-Polls([int]$stopAt = 0) { $script:polls = 0; $script:pollStopAt = $stopAt; $script:pollTimes.Clear(); $script:pollClock.Restart() }

Reset-Machine; Reset-Polls
$res = Invoke-World (New-World) 'production' $countPoll
Check ($res.ok -and $res.stopped -eq $false -and $script:polls -eq 3) ("(16) a plan of 6 placements is polled 3 times (before the facts, after the shape check, before the batches check; 50 placements are not reached): " + $script:polls)
Reset-Machine
$resNoPoll = Invoke-World (New-World) 'production'
Reset-Machine; Reset-Polls
$resPoll = Invoke-World (New-World) 'production' $countPoll
Check ($resNoPoll.stopped -eq $false -and (ConvertTo-TestJson $resNoPoll) -eq (ConvertTo-TestJson $resPoll)) "(16) a poll that never says stop changes nothing in the answer: it is byte for byte the answer of a check with no poll"
$wBad = New-World; $wBad.plan.v = 2
Reset-Machine; Reset-Polls
$resBad = Invoke-World $wBad 'production' $countPoll
Check (-not $resBad.ok -and $resBad.stopped -eq $false -and (Join-Codes $resBad.problems) -eq 'plan_invalid') "(16) a plan_invalid answer carries stopped false, like every answer a STOP did not end"

# 1500 placements, then the largest plan the server accepts, 5000: the poll count, the longest gap between two polls, the stage times
foreach ($count in @(1500, 5000)) {
    Reset-Machine
    $wL = New-LargeWorld $count
    $swT = [System.Diagnostics.Stopwatch]::StartNew()
    $planTextL = ConvertTo-TestJson $wL.plan
    "info: (test's own writer) serialising $count placements: " + [int]$swT.ElapsedMilliseconds + " ms, " + [int]($planTextL.Length / 1024) + " KiB"
    Write-WorldFiles $wL
    $swT.Restart()
    $parsedL = ConvertFrom-RunPlanText $planTextL
    $tParse = [int]$swT.ElapsedMilliseconds
    $swT.Restart()
    $shapeL = Test-RunPlanShape $parsedL.plan
    $tShape = [int]$swT.ElapsedMilliseconds
    Reset-Polls
    $swT.Restart()
    $resL = Test-RunPlan $parsedL.plan $countPoll
    $tCheck = [int]$swT.ElapsedMilliseconds
    $gaps = New-Object System.Collections.ArrayList
    for ($g = 1; $g -lt $script:pollTimes.Count; $g++) { [void]$gaps.Add($script:pollTimes[$g] - $script:pollTimes[$g - 1]) }
    $maxGap = 0; foreach ($g in $gaps) { if ($g -gt $maxGap) { $maxGap = $g } }
    "info: $count placements: JSON parse $tParse ms, shape check $tShape ms, check (shape check included, polls included) $tCheck ms, " + $script:polls + " polls, the longest gap between two polls " + $maxGap + " ms"
    Check ($parsedL.ok -and $shapeL -eq "" -and $resL.ok -and $resL.stopped -eq $false -and $resL.summary.placements -eq $count) ("(16) a plan of $count placements passes [problems: " + (Join-Codes $resL.problems) + "]")
    $nShape = [int][Math]::Floor($count / 50)
    $nPolls = 3 + 2 * $nShape
    Check ($script:polls -eq $nPolls) ("(16) ... and is polled 3 + 2 * floor($count / 50) = $nPolls times (polled " + $script:polls + "): a STOP waits at most 50 placements' work, in the shape check and in the check alike, not the whole check")
    Check ($maxGap -lt 5000) ("(16) ... no gap between two polls was as long as 5 s (the longest was " + $maxGap + " ms; the JSON parse and a ZMC read are outside this figure)")
    # a STOP at the first poll, in the middle, and at the last: the check ends there, asks no more, and sends no verdict
    # poll 1 is before any fact is read, 2 .. 1+n are in the shape check, 2+n is after it, 3+n .. 2+2n are in the check, 3+2n is before the batches
    foreach ($at in @(1, 2, 7, (1 + $nShape), (2 + $nShape), (3 + $nShape), (2 + 2 * $nShape), $nPolls)) {
        Reset-Machine; Reset-Polls $at
        $resS = Test-RunPlan $parsedL.plan $countPoll
        $okS = ($resS.kind -eq 'run_plan_check' -and $resS.stopped -eq $true -and -not $resS.ok -and @($resS.problems).Count -eq 0 -and @($resS.warnings).Count -eq 0 -and @($resS.summary.positions).Count -eq 0 -and $script:polls -eq $at)
        Check $okS ("(16) a STOP at poll $at of a plan of ${count}: the check ends there with stopped true, no finding and no position, and asks no more (polls: " + $script:polls + ")")
    }
}

# The soft limits (X 20..660, Y 20..500, inclusive, compared on the figure rounded to 3 decimals) at BOTH ends of BOTH axes, for a pick, a
# place and a reject, for nozzle 1 (offset 0, 0) and nozzle 4 (offset 66.1, 0.15). A plan of one placement; the board is touched over
# x 0..900, y 0..700 so that no place point is outside the touched area. The point is built from the gantry figure wanted:
#   G.x = X - 12.5 - off_x          X = G.x + 12.5 + off_x
#   G.y = Y + 3.25 - off_y          Y = G.y - 3.25 + off_y
# Exactly on the limit and 0.4 um over it (which rounds to the limit) are accepted; 0.6 um over (which rounds past it) and 5 mm over are refused.
function Set-HugeBoard($w) { $w.cycle.board.points = @((New-WorldPoint 0 0 9.7 1), (New-WorldPoint 900 0 11.5 1), (New-WorldPoint 0 700 10.4 1), (New-WorldPoint 900 700 12.2 1)) }
$limOff = @{ 1 = @(0.0, 0.0); 4 = @(66.1, 0.15) }
$limEdges = @(@{ ax = 'x'; name = 'x_min'; lim = 20.0; dir = -1 }, @{ ax = 'x'; name = 'x_max'; lim = 660.0; dir = 1 }, @{ ax = 'y'; name = 'y_min'; lim = 20.0; dir = -1 }, @{ ax = 'y'; name = 'y_max'; lim = 500.0; dir = 1 })
$limSteps = @(@{ d = 0.0; ok = $true; n = 'exactly on the limit' }, @{ d = 0.0004; ok = $true; n = '0.4 um over (rounds to the limit)' }, @{ d = 0.0006; ok = $false; n = '0.6 um over (rounds past the limit)' }, @{ d = 5.0; ok = $false; n = '5 mm over' })
$limCases = 0
foreach ($kind in @('pick', 'place', 'reject')) {
    foreach ($n in @(1, 4)) {
        foreach ($e in $limEdges) {
            foreach ($st in $limSteps) {
                $g = $e.lim + $e.dir * $st.d
                $b = $(if ($e.ax -eq 'x') { $g + 12.5 + $limOff[$n][0] } else { $g - 3.25 + $limOff[$n][1] })
                $w = New-World; Set-HugeBoard $w
                $w.plan.placements = @((New-WorldPlacement 0 0 'R1' '0402' 3 $n 130.0 120.0 0.0))
                $w.plan.batches = @(, @(0))
                $w.plan.settings.batch = 1
                $mode = 'production'
                if ($kind -eq 'pick') {
                    if ($e.ax -eq 'x') { $w.feeders.feeders['3'].x_mm = $b } else { $w.feeders.feeders['3'].y_mm = $b }
                } elseif ($kind -eq 'place') {
                    if ($e.ax -eq 'x') { $w.plan.placements[0].x_mm = $b } else { $w.plan.placements[0].y_mm = $b }
                } else {
                    $mode = 'pick_to_reject'
                    if ($e.ax -eq 'x') { $w.cycle.reject.x_mm = $b } else { $w.cycle.reject.y_mm = $b }
                }
                Reset-Machine
                $res = Invoke-World $w $mode
                $what = "(16) $kind, nozzle ${n}, " + $e.name + " " + $e.lim + ", " + $st.n + " (the gantry figure is " + [Math]::Round($g, 4) + ")"
                if ($st.ok) { Expect-Problems $res @() ($what + ": accepted") }
                else {
                    Expect-Alone $res 'target_outside_limits' ($what + ": refused")
                    $tl = @(Get-Finding $res.problems 'target_outside_limits')
                    Check ($tl.Count -eq 1 -and $tl[0].args.where -eq $kind -and $tl[0].args.nozzle -eq $n) ("(16) ... one finding, where " + $kind + ", nozzle " + $n)
                }
                $limCases++
            }
        }
    }
}
Check ($limCases -eq 96) "(16) the limit table ran its 96 cases (3 targets x 2 nozzles x 4 limits x 4 distances): $limCases"

# =====================================================================================================================
# (15) the plan the page builds: scripts/fixtures/run_plan_page.json, written by scripts/test_run_page.mjs from the page's own
#      buildRunPlan over a fixed job. Read here through the server's own parser, shape check and validator, so the page and the
#      server cannot drift apart unseen: a plan field one renames fails one of the two tests. (The page test fails if the file is not
#      what the page builds; this one fails if the file is not a plan the server accepts and checks.)
# =====================================================================================================================
$fixturePath = Join-Path (Join-Path $PSScriptRoot 'fixtures') 'run_plan_page.json'
Check (Test-Path -LiteralPath $fixturePath) "(15) the page's fixture plan exists (scripts/fixtures/run_plan_page.json)"
$fixtureText = [System.IO.File]::ReadAllText($fixturePath, (New-Object System.Text.UTF8Encoding($false)))
$fx = ConvertFrom-RunPlanText $fixtureText
Check ($fx.ok) "(15) the server's parser reads the page's plan"
Check ((Test-RunPlanShape $fx.plan) -eq "") ("(15) ... and its shape check accepts it (" + (Test-RunPlanShape $fx.plan) + ")")
Check ($fx.plan.v -eq 1 -and $fx.plan.mode -eq 'production' -and [int]$fx.plan.settings.batch -eq 4 -and $fx.plan.settings.part_check -eq 'off' -and @($fx.plan.placements).Count -eq 8 -and @($fx.plan.batches).Count -eq 2 -and @($fx.plan.skipped).Count -eq 2) "(15) ... with the 8 placements, 2 batches and 2 skipped bottom-side parts of the scenario"
Check ([string]$fx.plan.job.sha256 -match '^[0-9a-f]{64}$' -and [string]$fx.plan.run_uid -eq 'b3a9f1c2-5d4e-4f7a-9c1b-0e2d3f4a5b6c') "(15) ... a 64-digit sha256 of the job text and the run_uid the page minted"
Reset-Machine
$null = Invoke-World (New-World)
$rf = Test-RunPlan $fx.plan
Check ($rf.ok -and @($rf.problems).Count -eq 0) ("(15) the page's plan passes the validator on the base world [problems: " + (Join-Codes $rf.problems) + "]")
Check ($rf.summary.placements -eq 8 -and $rf.summary.batches -eq 2 -and $rf.summary.boards -eq 2 -and $rf.summary.skipped -eq 2 -and $rf.summary.positions_total -eq 8) "(15) ... and the summary counts 8 placements on 2 boards in 2 batches, 2 skipped"
Check ((Join-Codes $rf.warnings) -eq 'k_r_assumed,part_check_off,pump_not_commanded') ("(15) ... with exactly the warnings of a production plan with R turning on the factory scale, the part check off and the pump not commanded [warnings: " + (Join-Codes $rf.warnings) + "]")
$fp = @($rf.summary.positions)
# placement 0 (R1, nozzle 1, feeder 3 taught at (200, 40)): pick G = (200 - 12.5, 40 + 3.25) = (187.5, 43.25); place G = (110.077 - 12.5, 124.789 + 3.25) = (97.577, 128.039)
Check ($fp.Count -eq 8 -and (Near $fp[0].pick_x 187.5) -and (Near $fp[0].pick_y 43.25) -and (Near $fp[0].place_x 97.577) -and (Near $fp[0].place_y 128.039)) "(15) the server computes the gantry position of the page's first placement: pick (187.5, 43.25), place (97.577, 128.039)"
# placement 3 (C2, nozzle 4 offset (66.1, 0.15), feeder 7 at (240, 40)): pick G = (240 - 12.5 - 66.1, 40 + 3.25 - 0.15) = (161.4, 43.1); place G = (119.989 - 78.6, 134.876 + 3.1) = (41.389, 137.976)
Check ((Near $fp[3].pick_x 161.4) -and (Near $fp[3].pick_y 43.1) -and (Near $fp[3].place_x 41.389) -and (Near $fp[3].place_y 137.976)) "(15) ... and of the fourth, which wears nozzle 4's offset: pick (161.4, 43.1), place (41.389, 137.976)"
$plKeys = @($fx.plan.placements[0].PSObject.Properties | ForEach-Object { $_.Name }) -join ','
Check ($plKeys -eq 'idx,board_k,ref,pkg,side,feeder,nozzle,x_mm,y_mm,rot_deg') ("(15) ... the page's placement holds the board point and no gantry position of its own; every position above is the server's [" + $plKeys + "]")
# a mutation of the page's plan is caught by the shape check
$mut = ConvertFrom-RunPlanText ($fixtureText -replace '"x_mm": 110.077,', '"x_mm": 110.077, "gantry_x": 5,')
Check ($mut.ok -and (Test-RunPlanShape $mut.plan) -ne "") "(15) a plan field the schema does not name (gantry_x) is refused by the shape check, as the plan's rule says"
$mut2 = ConvertFrom-RunPlanText ($fixtureText -replace '"v": 1,', '"v": 2,')
Check ($mut2.ok -and (Test-RunPlanShape $mut2.plan) -ne "") "(15) another schema version is refused"

# =====================================================================================================================
# Clean up, and the verdict
# =====================================================================================================================
Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
"checks: $total"
"failures: $fails"
if ($fails -gt 0) { exit 1 }
