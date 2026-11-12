# Offline test of the supervision that runs without the page (production-cycle plan step 9): the
# tick, the snapshot /api/status answers from, the board liveness facts and their refusals, the
# head ping kept by the tick, and the ZMC decisions the plan had to keep (hamed: 41ec6e6 and fdeb9dc).
#
# It parses the server and takes ALL its top-level functions (the REAL Invoke-MachineTick,
# Invoke-Supervision, Sync-Hardware-State, Test-GantryHealth, Update-HeadPing, Update-BoardLiveness,
# Register-BoardLinkUp, Get-HeadBoardProblem, Save-MachineState, Enter-SafeState and its stop core,
# the REAL configuration), the nested refusal helpers of the request loop (the REAL Send-Refusal,
# Test-Armed, Test-HeadReachable, Test-GantryBoardReachable and Test-GantryBoardLive), and the REAL
# bodies of /api/status, /api/head/z, /api/feeder/advance, /api/pump, /api/conveyor, /api/clamp,
# /api/rail and /api/gantry-board/init. Then it replaces:
#   - Zmc-Exec by a controller stand-in that answers after a set time per call (1 ms, or the 1000 ms
#     a timed-out ZMC_Execute takes) on a simulated clock (Get-MonoMs, and every Stopwatch the
#     functions start), and can stop answering altogether;
#   - Send-Head-Udp and Send-Gantry-Udp by recorders (0.05 ms each), Write-Journal by a recorder,
#     and Start-Sleep by a step of the simulated clock;
#   - the two board checks that touch this PC's network: Get-BoardPortProblem (the port on the
#     boards' /24, '' unless a test takes one down), Start-HeadPing (the tick's ICMP echo, which is a
#     ScriptProperty task the test completes or leaves hanging), and Invoke-HeadPingNow (the wait-
#     for-one ping, a counter with a set answer); Get-ReadyRequests and Update-BoardReports (the
#     listener's queue, which the tick takes in before the supervision; the tick must not wait on it);
#   - Try-ConnectZmc by a counter (the real one is throttled to one attempt every 10 s by the wall
#     clock, and needs the controller's C# library, so its throttle is not exercised here).
# The only real network call left is Sync-Hardware-State's own ping of 127.0.0.1 when the ZMC stops
# answering, as in test_stop_core.ps1.
#
# For each of the checks, on the simulated clock:
#   Plan (the step's own list):
#   - an AXISSTATUS alarm, found by the tick with no HTTP request taken, reaches an axis_alarm stop,
#     and the first board frame of that stop leaves within 300 ms of the alarm;
#   - a ZMC that stops answering gives zmc_not_answering, with the board frames before RAPIDSTOP(2);
#   - /api/status makes no ZMC call and writes no file while its snapshot is under 1 s old, and runs
#     the full sync once it is older;
#   - a head OK that arrives after the head reset has ended (outside its 5 s grace) sets the head
#     restart flag, and /api/head/z then refuses with head_rebooted before any ping or frame;
#   - the homing cycle is not run by the tick (checked from the code), so the homing path is as it was.
#   Extras:
#   - the window of each board's init: a link_up inside it, or within 5 s after it, is not a restart;
#     none before any init; a success clears the flag; the head's and the gantry's restart flags;
#   - the gantry board's restart refuses the feeder, the conveyor, the clamp, the rail and the pump ON,
#     and does not refuse the pump OFF or the gantry-board init, which clears it;
#   - the gantry position stream silent for more than 1 s after first heard (gantry_silent), recorded
#     once, and heard again (a change the journal's 10 s gate held back is written later);
#   - port_unbound (the listener not bound, or stalled) as an alert, and none when the port is heard;
#   - the head ping kept by the tick: one every 2 s, no synchronous ping while its answer is fresh,
#     one when it is stale, a hung ping given up as "no answer" after 5 s;
#   - the cadence: Test-GantryHealth every 250 ms and Sync-Hardware-State every 1 s while the gantry is
#     enabled; nothing but the connect attempt while disarmed with no datum and the gantry off;
#   - a tick step that throws does not stop the others, and is recorded once a minute;
#   - a ZMC lost while armed: a stop and a disarm at the next sync with gantry.zmc_lost_stops true, and
#     the armed machine left armed with it false (as before);
#   - the restart watch (fdeb9dc): a running program is watched with the datum set while disarmed, and
#     not watched with neither the datum nor armed;
#   - Test-GantryHealth's Y2 link and its no-op with the gantry disabled.
#   Review of step 9 (2026-10-21), each a check added or changed by the review's findings:
#   - an init that throws closes its window, and a head OK after it is a restart (17); a throw before any frame
#     leaves none open;
#   - a link_up that arrived before a successful init, and is judged after it, is not a restart; after a failed
#     init the same report is one (18);
#   - a head reset whose nozzles report home with no P is ok and clears the flag, a decision (19); a reset the
#     head never answers is not ok;
#   - a restarted head refuses a Z move, and the bottom-camera route refuses a calibrated nozzle, before any motion
#     (20);
#   - nothing the tick or the supervision runs emits to the pipeline (21);
#   - every route that sends a board frame is gated against a restart, from the code (22);
#   - each safety-relevant comment block restates the residuals, from the code (23);
#   - disarmed with a datum, the tick sends no board frame and its only ZMC writes are the Y2 relink (24);
#   - armed with the ZMC gone and gantry.zmc_lost_stops false, the sync still tries to reconnect (13, as built).
#
# WARNING None of this is a safety function, and a green run proves only that the server's code does
# what it intends against recorders. The vendor boards acknowledge nothing, so a frame "sent" here left
# a stub, and on the machine it would only have left this PC. The supervision adds no stop of its own:
# it runs the checks the sync already ran, sooner. The standing residuals are unchanged: a single-channel
# E-stop that needs a person, and which is the only stop known to reach all three controllers; no
# external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the
# soft limits live only in the server); racking (Y1 against Y2) undetected; a Z height is a belief,
# because the vendor boards acknowledge nothing; and no software stop is proven to reach the head board's
# Z lifts (106r's effect is unproven). Not established, and recorded for hamed in
# docs/SAFETY-RESIDUALS.md (2026-10-21, step 9): whether the boards repeat ok or OK unprompted after
# connect. A repeat outside an init window is read as a restart and refuses motion until the reset or
# init succeeds, so this test cannot tell that the boards stay silent.
#
#   pwsh -NoProfile -File scripts/test_supervision.ps1
#   (on the machine PC: powershell.exe -NoProfile -File scripts\test_supervision.ps1)
param([string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"))
$ErrorActionPreference = 'Stop'
$serverPath = (Resolve-Path $Server).Path
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($serverPath, [ref]$tokens, [ref]$errs)
$top = $ast.EndBlock.Statements
$AssignAst = [System.Management.Automation.Language.AssignmentStatementAst]
$FuncAst = [System.Management.Automation.Language.FunctionDefinitionAst]
$IfAst = [System.Management.Automation.Language.IfStatementAst]
$defs = ($top | Where-Object { $_ -is $FuncAst } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
# Every wait the functions time runs on the simulated clock.
$defs = $defs.Replace('[System.Diagnostics.Stopwatch]::StartNew()', '(New-SimWatch)')
$stateNames = 'cal', 'gantryCfg', 'homingCfg', 'headCfg', 'motionCfg', 'motionLevels', 'motionLimits', 'axisAlarmMask', 'machineState', 'nozzleLetters', 'stopOrder'
$stateNames += 'script:boardInit', 'script:boardInitGraceMs', 'script:gantrySilentMs', 'script:streamRecorded', 'script:stateSaved', 'script:jsonAtomicBeforeSwap', 'script:headPing', 'script:headPingEveryMs', 'script:headPingTrustMs', 'script:boardCuredMs'
$stateAsts = @($top | Where-Object { $_ -is $AssignAst -and $stateNames -contains $_.Left.VariablePath.UserPath })
$state = ($stateAsts | ForEach-Object { $_.Extent.Text }) -join "`n`n"
function Get-Body([string]$path) {
    $if = $ast.FindAll({ param($n) $n -is $IfAst -and $n.Clauses[0].Item1.Extent.Text -eq "`$urlPath -eq `"$path`"" }, $true) | Select-Object -First 1
    if (-not $if) { return $null }
    $b = $if.Clauses[0].Item2.Extent.Text
    return $b.Substring(1, $b.Length - 2)
}
function Get-TopText([string]$name) {
    $f = @($top | Where-Object { $_ -is $FuncAst -and $_.Name -eq $name }) | Select-Object -First 1
    if ($null -eq $f) { return "" }
    return [string]$f.Extent.Text
}
# The functions of the request loop that the routes below call, defined inside the loop in the server.
$nestedNames = 'Send-Refusal', 'Test-Armed', 'Test-HeadReachable', 'Test-GantryBoardReachable', 'Test-GantryBoardLive', 'Test-GantryReady'
$nested = @($ast.FindAll({ param($n) $n -is $FuncAst -and $nestedNames -contains $n.Name }, $true))
$routePaths = '/api/status', '/api/head/z', '/api/feeder/advance', '/api/pump', '/api/conveyor', '/api/clamp', '/api/rail', '/api/gantry-board/init', '/api/calibration/move-to-bottom-cam'
$bodies = @{}
foreach ($p in $routePaths) { $bodies[$p] = Get-Body $p }
$loaderMissing = @($routePaths | Where-Object { $null -eq $bodies[$_] })

$fails = 0
$total = 0
function Check([bool]$ok, [string]$what) {
    $script:total++
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}
Check ($errs.Count -eq 0 -and $defs -match 'function Invoke-MachineTick' -and $stateAsts.Count -ge $stateNames.Count -and $nested.Count -eq $nestedNames.Count -and $loaderMissing.Count -eq 0) "found the server's functions, its configuration, the six request-loop helpers and the nine routes"
if ($fails -gt 0) { exit 1 }

$dir = Join-Path ([System.IO.Path]::GetTempPath()) ("supervision-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $dir | Out-Null
$stateFile = Join-Path $dir "machine-state.json"
$GantryIp = "192.0.2.1"; $HeadIp = "192.0.2.2"; $ZmcIp = "127.0.0.1"; $Port = 8080
$controllerConnected = $true; $zmcHandle = [IntPtr]1
. ([scriptblock]::Create($defs))
. ([scriptblock]::Create($state))
. ([scriptblock]::Create((($nested | ForEach-Object { $_.Extent.Text }) -join "`n`n")))
Check ($stopOrder -eq 'boards_first' -and $gantryCfg.zmc_lost_stops -eq $true -and $null -ne $machineState -and $machineState.ContainsKey('head_needs_reset')) "the defaults: the stop order, gantry.zmc_lost_stops true, and the state the supervision keeps"

# ------------------------------------ simulated clock and recorders ------------------------------------
$script:now = 100000.0
$script:zmcMs = 1.0
$script:zmcDead = $false
$script:log = New-Object System.Collections.ArrayList
$script:journal = New-Object System.Collections.ArrayList
$script:link = "1"; $script:task = "Task:0 Stopped"; $script:idle = "-1"
$script:axisStatus = @{ 0 = "0"; 1 = "0"; 2 = "0" }
$script:headOk = $true; $script:gantryOk = $true
$script:portDown = @()
$script:connectTries = 0; $script:updateReportsCalls = 0; $script:httpPolls = 0
$script:pingStarts = 0; $script:pingDone = $false; $script:pingStatus = 'Success'
$script:syncPings = 0; $script:syncPingStatus = 'Success'
$script:seqNo = 0
$script:writes = 0
$script:stopSync = @{ halt = $false }; $script:blowOpen = $null; $script:lastStop = $null
$script:runStopped = @(); $script:preStop = $null
$script:journalReq = 0; $script:journalStopReq = -1; $script:journalRoute = ""; $script:journalRelinkSent = @()
$script:answer = $null
$feederSync = [hashtable]::Synchronized(@{})
$feederSync.queue = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
$feederSync.halt = $false
$simClock = [pscustomobject]@{}
$simClock | Add-Member -MemberType ScriptProperty -Name ElapsedMilliseconds -Value { [long]$script:now }
$journalSync = [hashtable]::Synchronized(@{ rate = @{}; clock = $simClock })

function Add-Log([string]$e) { [void]$script:log.Add([pscustomobject]@{ e = $e; t = [double]$script:now }) }
function Get-MonoMs { return [double]$script:now }
function New-SimWatch {
    $w = [pscustomobject]@{ t0 = [double]$script:now }
    $w | Add-Member -MemberType ScriptProperty -Name ElapsedMilliseconds -Value { [long]([double]$script:now - $this.t0) }
    $w | Add-Member -MemberType ScriptProperty -Name Elapsed -Value { [TimeSpan]::FromMilliseconds([double]$script:now - $this.t0) }
    return $w
}
function Start-Sleep { param([int]$Milliseconds = 0, [int]$Seconds = 0) $script:now += $Milliseconds + 1000 * $Seconds }
function Zmc-Exec([string]$c) {
    $script:now += $script:zmcMs
    Add-Log ("ZMC:" + $c)
    if ($script:zmcDead) { return "" }
    if ($c -eq "RAPIDSTOP(2)") { return "" }
    if ($c -eq "STOPTASK 0") { $script:task = "Task:0 Stopped"; return "" }
    if ($c -like "CONNECT(*") { $script:link = "1"; return "" }
    if ($c -eq "?LINK_AXIS(2)") { return $script:link }
    if ($c -match '^\?(DPOS|MPOS)\(\d\)$') { return "0" }
    if ($c -match '^\?AXISSTATUS\((\d)\)$') { return [string]$script:axisStatus[[int]$Matches[1]] }
    if ($c -eq "?*task") { return $script:task }
    if ($c -match '^\?IDLE\(\d\)$') { return $script:idle }
    if ($c -match '^\?UNITS\(\d\)$') { return "1" }
    return ""
}
function Send-Head-Udp([string]$c) {
    $script:now += 0.05
    if ($null -ne $script:throwOn -and $c -eq [string]$script:throwOn) { throw "simulated: the datagram could not be handed to the network" }
    Add-Log ("HEAD:" + $c)
    return $script:headOk
}
function Send-Gantry-Udp([string]$c) {
    $script:now += 0.05
    Add-Log ("GANTRY:" + $c)
    return $script:gantryOk
}
function Write-Journal([string]$kind, [string]$msg = "", $data = $null, [string]$subj = "") {
    Add-Log ("JOURNAL:" + $kind)
    [void]$script:journal.Add([pscustomobject]@{ kind = $kind; msg = $msg; data = $data; subj = $subj })
}
function Write-JournalException($caught, [string]$route, [string]$method) {
    $m = ""
    try { $m = [string]$caught.Exception.Message } catch { }
    Write-Journal "server.exception" $m @{ route = $route } "server"
}
function Add-JournalCount([string]$item, [string]$metric, [double]$n = 1) { }
function Stop-ActiveRun([string]$cause) { $script:runStopped += $cause }
function Try-ConnectZmc { $script:connectTries++; return $false }
function Get-HomingBlockers { return @() }
function Test-SwitchHomeAvailable { return $false }
function Get-JournalStatus { return @{} }
function Get-ReadyRequests([int]$waitMs) { $script:httpPolls++ }
function Update-BoardReports { $script:updateReportsCalls++ }
function Get-BoardPortProblem([string]$ip) {
    if ($script:portDown -contains $ip) { return "this PC's network port for $ip is Down (simulated)" }
    return ""
}
function Start-HeadPing {
    # The tick's ICMP echo: a task whose state the test sets (pingDone, pingStatus).
    $script:pingStarts++
    $t = [pscustomobject]@{}
    $t | Add-Member -MemberType ScriptProperty -Name IsCompleted -Value { [bool]$script:pingDone }
    $t | Add-Member -MemberType ScriptProperty -Name Result -Value { [pscustomobject]@{ Status = [string]$script:pingStatus } }
    return @{ ping = $null; task = $t }
}
function Invoke-HeadPingNow {
    # The wait-for-one ping, which sends a real datagram in the server; its answer is set here.
    $script:syncPings++
    return [string]$script:syncPingStatus
}
function Set-GantryProfile([int]$axis, [double]$capMmS = 0) { }
function Wait-AxesIdle([int]$timeoutMs) { $script:now += $timeoutMs; return $false }
function Send-Json($obj) { $script:answer = $obj }
function Write-JsonTo($resp, $obj) { $script:answer = $obj }

# Invoke-HeadInit's reads: nothing waits on the listener, and the head's reports are the queue $script:reports
# (text, as Read-HeadReport gives them). The bottom-camera route's calibration is $script:calData.
$script:throwOn = $null
$script:reports = New-Object System.Collections.Queue
$script:calData = $null
function Get-BoardRxSeq { return [long]0 }
function Get-BoardRxRefusalParts { return $null }
function Get-BoardRxWaiting { return 0 }
function Read-HeadReport([long]$sinceSeq = -1) {
    if ($script:reports.Count -gt 0) { return [string]$script:reports.Dequeue() }
    return $null
}
function Get-ZLogStamp { return $null }
function Add-ZLogCommand($nozzle, $steps, $target, [string]$cmd, $stamp = $null) { }
function Read-CalibFile { return [pscustomobject]@{ problem = ""; data = $script:calData } }

# The head reset's and the gantry init's windows, and the board listener's state (its queue is not
# read here; the link_up records are handed to Add-BoardReportRecord as the listener would).
function New-InitWindow { return @{ started = $false; startMs = $null; endMs = $null; before = $null } }
function New-FakeRx {
    $clock = [pscustomobject]@{}
    $clock | Add-Member -MemberType ScriptProperty -Name Elapsed -Value { [TimeSpan]::FromMilliseconds([double]$script:now) }
    return @{
        port = 6666; bound = $true; bindError = ""; bindCode = ""; beat = $null; clock = $clock
        lock = (New-Object System.Object)
        stats = @{ head = @{ n = [long]0 }; gantry = @{ stream = [long]0 }; foreign = @{ n = [long]0 } }
        gantryPos = $null; seq = [long]0
    }
}
function New-LinkUp([string]$board, [string]$text) {
    $script:seqNo++
    $ip = $HeadIp
    if ($board -eq 'gantry') { $ip = $GantryIp }
    return [pscustomobject]@{ board = $board; kind = 'link_up'; text = $text; ip = $ip; port = 6666; seq = [long]$script:seqNo; utc = "2026-10-21T00:00:00.000Z"; mono_ms = [double]$script:now }
}
function Set-GantryPos([double]$atMs) {
    $script:boardRx.stats.gantry.stream = [long]([long]$script:boardRx.stats.gantry.stream + 1)
    $script:boardRx.gantryPos = @{ mono_ms = $atMs }
}

function Reset-Case {
    $script:now = 100000.0
    $script:zmcMs = 1.0; $script:zmcDead = $false
    $script:log.Clear(); $script:journal.Clear()
    $script:link = "1"; $script:task = "Task:0 Stopped"; $script:idle = "-1"
    $script:axisStatus = @{ 0 = "0"; 1 = "0"; 2 = "0" }
    $script:headOk = $true; $script:gantryOk = $true; $script:portDown = @()
    $script:controllerConnected = $true; $script:zmcHandle = [IntPtr]1
    $script:stopOrder = 'boards_first'
    $gantryCfg.zmc_lost_stops = $true
    $gantryCfg.y2_direction_verified = $true
    $gantryCfg.x_encoder_wired = $false; $gantryCfg.y_encoders_wired = $false
    $machineState.armed = $true; $machineState.armed_by = "Operator at machine"
    $machineState.gantry_enabled = $true; $machineState.datum_set = $true
    $machineState.homing_active = $false; $machineState.last = "armed"
    $machineState.head_needs_reset = $false; $machineState.head_restarted_at = $null
    $machineState.gantry_board_restarted = $false; $machineState.gantry_restarted_at = $null
    $machineState.gantry_stream_silent = $false; $machineState.gantry_stream_age_ms = $null
    $machineState.board_alerts = @()
    $machineState.pump = $false; $machineState.clamp = $false
    $machineState.gantry_board_init = $false
    $script:boardInit = @{ head = (New-InitWindow); gantry = (New-InitWindow) }
    $script:streamRecorded = $false
    $script:boardRx = New-FakeRx
    $script:headPing = $null
    $script:boardCuredMs = @{ head = $null; gantry = $null }
    $script:throwOn = $null
    $script:reports = New-Object System.Collections.Queue
    $script:lastFullSyncMs = $null; $script:lastHealthMs = $null
    $script:stateSaved = @{ json = $null; mono = $null }
    $script:jsonAtomicBeforeSwap = $null
    $script:writes = 0
    $script:connectTries = 0; $script:updateReportsCalls = 0; $script:httpPolls = 0
    $script:pingStarts = 0; $script:pingDone = $false; $script:pingStatus = 'Success'
    $script:syncPings = 0; $script:syncPingStatus = 'Success'
    $feederSync.halt = $false
    $feederSync.queue.Clear()
    $journalSync.rate.Clear()
    $script:answer = $null
    $script:lastStop = $null; $script:runStopped = @(); $script:preStop = $null
    $script:stopSync = @{ halt = $false }; $script:blowOpen = $null
    $script:journalRoute = ""; $script:journalReq = $script:journalReq + 1
}

# Runs one route body as the request loop does: $request.QueryString, $urlPath, and the body's own
# continue ends it (the foreach(once) stands in for the loop). Returns what Send-Json was given.
function Invoke-Route([string]$routePath, [hashtable]$query = @{}) {
    $request = [pscustomobject]@{ QueryString = $query }
    $urlPath = $routePath
    $script:answer = $null
    $null = @(foreach ($once in 1) { . ([scriptblock]::Create($bodies[$routePath])) })
    return $script:answer
}
function Journal-Of([string]$kind) { return @($script:journal | Where-Object { $_.kind -eq $kind }) }
function Log-Since([double]$since, [string]$prefix) { return @($script:log | Where-Object { $_.t -ge $since -and $_.e.StartsWith($prefix) }) }
function Board-Frames([double]$since) {
    return @($script:log | Where-Object { $_.t -ge $since -and ($_.e.StartsWith("HEAD:") -or $_.e.StartsWith("GANTRY:")) })
}
function Zmc-Calls([double]$since) { return @($script:log | Where-Object { $_.t -ge $since -and $_.e.StartsWith("ZMC:") }) }
function Tick-Until([scriptblock]$done, [double]$maxMs, [double]$stepMs = 10) {
    $end = $script:now + $maxMs
    while ($script:now -lt $end) {
        $null = Invoke-MachineTick
        if (& $done) { return $true }
        $script:now += $stepMs
    }
    return $false
}
function Tick-For([double]$ms, [double]$stepMs = 10) {
    $end = $script:now + $ms
    while ($script:now -lt $end) { $null = Invoke-MachineTick; $script:now += $stepMs }
}
function Causes() { return ,@(Journal-Of 'safe_state' | ForEach-Object { [string]$_.data.cause }) }

# =========================================== the plan's checks ===========================================
# --- 1. An axis alarm, found by the tick alone ---------------------------------------------------------
Reset-Case
Tick-For 300
$polls0 = $script:httpPolls
$t0 = [double]$script:now
$script:axisStatus[1] = "4"
$hit = Tick-Until { @(Journal-Of 'safe_state').Count -gt 0 } 1000
$frames = @(Board-Frames $t0)
$firstFrame = $(if ($frames.Count -gt 0) { [double]$frames[0].t } else { [double]::NaN })
Check ($hit -and @(Causes).Count -eq 1 -and (Causes)[0] -eq 'axis_alarm') "an AXISSTATUS alarm on axis 1 is a stop with cause axis_alarm, found by the tick"
Check ($frames.Count -gt 0 -and ($firstFrame - $t0) -le 300) ("its first board frame leaves within 300 ms of the alarm (" + [math]::Round($firstFrame - $t0, 2) + " ms)")
Check ($script:httpPolls -eq $polls0) "no HTTP request was taken for it (the tick never polls the listener)"
Check (-not $machineState.armed -and -not $machineState.gantry_enabled -and -not $machineState.datum_set) "the machine is disarmed, the gantry disabled and the datum cleared"
Check ($script:updateReportsCalls -gt 0) "the tick took in the board reports before it looked at the gantry"

# --- 2. A ZMC that stops answering ----------------------------------------------------------------------
Reset-Case
Tick-For 300
$t0 = [double]$script:now
$script:zmcMs = 1000.0
$script:zmcDead = $true
$hit = Tick-Until { @(Journal-Of 'safe_state').Count -gt 0 } 10000
$firstBoardIdx = -1; $rapidIdx = -1
for ($i = 0; $i -lt $script:log.Count; $i++) {
    $e = [string]$script:log[$i].e
    if ($script:log[$i].t -lt $t0) { continue }
    if ($firstBoardIdx -lt 0 -and ($e.StartsWith("HEAD:") -or $e.StartsWith("GANTRY:"))) { $firstBoardIdx = $i }
    if ($rapidIdx -lt 0 -and $e -eq "ZMC:RAPIDSTOP(2)") { $rapidIdx = $i }
}
Check ($hit -and (Causes).Count -eq 1 -and (Causes)[0] -eq 'zmc_not_answering') "a ZMC that stops answering is a stop with cause zmc_not_answering"
Check (@(Journal-Of 'zmc.not_answering').Count -eq 1) "the zmc.not_answering row is written once"
Check ($firstBoardIdx -ge 0 -and ($rapidIdx -lt 0 -or $firstBoardIdx -lt $rapidIdx)) "the board frames leave before the ZMC is sent RAPIDSTOP(2)"
Check (-not $script:controllerConnected -and -not $machineState.armed) "the ZMC is marked not connected and the machine is disarmed"

# --- 3. /api/status from the snapshot --------------------------------------------------------------------
Reset-Case
$script:lastFullSyncMs = [double]$script:now
$script:jsonAtomicBeforeSwap = { $script:writes++ }
$z0 = (Zmc-Calls ([double]::MinValue)).Count
$ans = Invoke-Route '/api/status'
$z1 = (Zmc-Calls ([double]::MinValue)).Count
Check ($z1 -eq $z0) "/api/status makes no ZMC call while the snapshot is under 1 s old"
Check ($script:writes -eq 0) "/api/status writes no state file while the snapshot is fresh"
Check ($null -ne $ans -and [int]$ans.snapshot_age_ms -ge 0 -and [int]$ans.snapshot_age_ms -lt 1000) "the answer says how old its snapshot is (snapshot_age_ms)"
$script:now += 1500
$ans2 = Invoke-Route '/api/status'
Check ((Zmc-Calls ([double]::MinValue)).Count -gt $z1) "/api/status runs the full sync once the snapshot is over 1 s old"
Check ($null -ne $ans2 -and [int]$ans2.snapshot_age_ms -ge 0 -and [int]$ans2.snapshot_age_ms -lt 1000) "after that sync the answer's snapshot is new again"

# --- 4. A head OK after the head reset, then /api/head/z refuses --------------------------------------
Reset-Case
Start-BoardInit 'head'
$script:now += 2000
Complete-BoardInit 'head' $true $true
$script:now += 10000
Add-BoardReportRecord (New-LinkUp 'head' 'OK')
Check ($machineState.head_needs_reset -eq $true) "a head OK 10 s after the head reset ended sets the head restart flag"
$rb = @(Journal-Of 'board.restarted')
Check ($rb.Count -eq 1 -and [string]$rb[0].data.refused_until -eq 'the head reset (101w)') "board.restarted is recorded once, and says what cures it"
$pings0 = $script:pingStarts + $script:syncPings
$t0 = [double]$script:now
$ans = Invoke-Route '/api/head/z' @{ nozzle = '1'; mm = '2' }
Check ($null -ne $ans -and [string]$ans.code -eq 'head_rebooted' -and [string]$ans.error -match '^The head board restarted') "/api/head/z refuses with head_rebooted, and the message says the head restarted"
Check ((Board-Frames $t0).Count -eq 0) "nothing was sent to the head board"
Check (($script:pingStarts + $script:syncPings) -eq $pings0) "the refusal comes before the head ping is looked at"

# --- 5. The homing cycle is not run by the tick -----------------------------------------------------------
$homingFns = 'Invoke-GantryHome', 'Wait-IdleServingStop', 'Wait-GantryServingStop', 'Wait-SlicesServingStop', 'Wait-HomeEdge', 'Wait-HomeEdges', 'Exit-HomeSensor', 'Stop-HomingSearch', 'Test-StopRequested'
$tickCallers = 'Invoke-MachineTick', 'Invoke-Supervision', 'Update-HeadPing', 'Update-BoardLiveness', 'Update-BoardReports'
$homingBad = @()
foreach ($hf in $homingFns) {
    $txt = Get-TopText $hf
    if (-not $txt) { $homingBad += "$hf (not found)"; continue }
    foreach ($c in $tickCallers) { if ($txt -match ([regex]::Escape($c) + '\b')) { $homingBad += "$hf calls $c" } }
}
Check ($homingBad.Count -eq 0) ("no homing function calls the tick or its steps (" + ($homingFns.Count) + " checked): " + ($homingBad -join "; "))

# =========================================== extras ===========================================
# --- 6. The head init window: inside it, within grace, and before any init ---------------------------
Reset-Case
Start-BoardInit 'head'
$script:now += 100
Add-BoardReportRecord (New-LinkUp 'head' 'OK')
Check (-not $machineState.head_needs_reset) "a head OK inside the head's init window is not a restart"
$script:now += 900
Complete-BoardInit 'head' $true $true
$script:now += 4500
Add-BoardReportRecord (New-LinkUp 'head' 'OK')
Check (-not $machineState.head_needs_reset) "a head OK 4.5 s after the window ended is inside the 5 s grace"
$script:now += 1000
Add-BoardReportRecord (New-LinkUp 'head' 'OK')
Check ($machineState.head_needs_reset -eq $true) "a head OK 5.5 s after the window ended is a restart"

Reset-Case
Add-BoardReportRecord (New-LinkUp 'gantry' 'ok')
Add-BoardReportRecord (New-LinkUp 'head' 'OK')
Check (-not $machineState.head_needs_reset -and -not $machineState.gantry_board_restarted -and @(Journal-Of 'board.restarted').Count -eq 0) "no board is a restart before this session has initialised it"

Reset-Case
$machineState.head_needs_reset = $true; $machineState.head_restarted_at = "earlier"
Start-BoardInit 'head'
$script:now += 2000
$sentOk = $true
Complete-BoardInit 'head' $true $sentOk
Check (-not $machineState.head_needs_reset -and $null -eq $machineState.head_restarted_at) "a head reset that succeeds clears the head restart flag"
$script:now += 100
$headReachable = Test-HeadReachable
Check ($headReachable -eq $true -and $null -eq $script:answer) "after that, /api/head/z's check passes (no refusal is sent)"

# A reset whose 101w never left this PC does not move the window: the one before it is kept.
Reset-Case
Start-BoardInit 'head'
Complete-BoardInit 'head' $false $false
Check ($script:boardInit.head.started -eq $false) "an init that sent nothing closes its window and leaves no window open"

# --- 7. The gantry board: its restart refuses the feeders, conveyor, clamp, rail and pump ON --------
Reset-Case
$golden = @("10666r", "5111333S", "5213500S", "6110S", "6210S", "7150S", "7250S", "73400S", "74800S", "815S", "825S", "91900S", "92900S", "10187k")
$t0 = [double]$script:now
$r0 = Invoke-Route '/api/gantry-board/init'
$sent = @(Log-Since $t0 "GANTRY:" | ForEach-Object { $_.e.Substring(7) })
Check ($null -ne $r0 -and $r0.gantry_board_init -eq $true -and (($sent -join "|") -eq ($golden -join "|"))) "the gantry-board init sends its 14 parameter frames, in order"
Check (-not $machineState.gantry_board_restarted) "the init is not refused, and no gantry restart is recorded before it"
$script:now += 10000
Add-BoardReportRecord (New-LinkUp 'gantry' 'ok')
Check ($machineState.gantry_board_restarted -eq $true) "a gantry ok 10 s after the init ended sets the gantry restart flag"
$gb = @(Journal-Of 'board.restarted' | Where-Object { [string]$_.data.board -eq 'gantry' })
Check ($gb.Count -eq 1) "board.restarted is recorded for the gantry board"

$refusals = @(
    @{ name = "feeder 5"; path = "/api/feeder/advance"; q = @{ id = "5" } },
    @{ name = "conveyor in"; path = "/api/conveyor"; q = @{ dir = "in" } },
    @{ name = "clamp"; path = "/api/clamp"; q = @{} },
    @{ name = "rail +2 mm"; path = "/api/rail"; q = @{ delta_mm = "2" } },
    @{ name = "pump on"; path = "/api/pump"; q = @{ state = "1" } }
)
foreach ($rf in $refusals) {
    $t = [double]$script:now
    $a = Invoke-Route $rf.path $rf.q
    $gSent = @(Log-Since $t "GANTRY:").Count
    Check ($null -ne $a -and [string]$a.code -eq 'gantry_board_restarted' -and [string]$a.error -match '^The gantry board restarted' -and $gSent -eq 0) ("the gantry restart refuses " + $rf.name + " with nothing sent")
}
Check ($feederSync.queue.Count -eq 0 -and -not $machineState.pump) "the refused feeder stroke was not queued and the pump did not change"

$t = [double]$script:now
$pumpOff = Invoke-Route '/api/pump' @{ state = '0' }
Check ($null -ne $pumpOff -and -not $pumpOff.error -and (@(Log-Since $t "GANTRY:") | ForEach-Object { $_.e }) -contains "GANTRY:10188q") "the pump OFF is not refused by the gantry restart, and sends 10188q"
Check (-not $machineState.pump) "the pump is off after its OFF"

$rInit = Invoke-Route '/api/gantry-board/init'
Check ($null -ne $rInit -and -not $rInit.code -and $rInit.gantry_board_init -eq $true -and -not $machineState.gantry_board_restarted) "the gantry-board init is not refused by the restart, and a success clears the flag"
$fOk = Invoke-Route '/api/feeder/advance' @{ id = '5' }
Check ($null -ne $fOk -and [string]$fOk.last -match '^Feeder 5 advancing') "after the init, the feeder stroke goes ahead"
$feederSync.queue.Clear()

# --- 8. The gantry position stream -------------------------------------------------------------------
Reset-Case
Update-BoardLiveness
Check (-not $machineState.gantry_stream_silent -and @($machineState.board_alerts | Where-Object { $_.code -eq 'gantry_silent' }).Count -eq 0) "no stream heard yet: no silence and no gantry_silent alert"
Set-GantryPos ([double]$script:now)
Update-BoardLiveness
$script:now += 500
Update-BoardLiveness
Check (-not $machineState.gantry_stream_silent -and [int]$machineState.gantry_stream_age_ms -eq 500) "500 ms since the stream was heard is not silence"
$script:now += 1000
Update-BoardLiveness
$sa = @($machineState.board_alerts | Where-Object { $_.code -eq 'gantry_silent' })
Check ($machineState.gantry_stream_silent -eq $true -and $sa.Count -eq 1 -and [string]$sa[0].detail -eq '1500') "the stream silent for more than 1 s is gantry_silent, with its age"
Check (@(Journal-Of 'board.stream_silent').Count -eq 1) "board.stream_silent is recorded once"
$script:now += 100
Update-BoardLiveness
Check (@(Journal-Of 'board.stream_silent').Count -eq 1) "the silence is not recorded again while it lasts"
$script:now += 100
Set-GantryPos ([double]$script:now)
Update-BoardLiveness
Check (-not $machineState.gantry_stream_silent -and @($machineState.board_alerts | Where-Object { $_.code -eq 'gantry_silent' }).Count -eq 0) "heard again: the alert is gone at once"
Check (@(Journal-Of 'board.stream_resumed').Count -eq 0) "board.stream_resumed is held back by the 10 s gate, not dropped"
$script:now += 10000
Set-GantryPos ([double]$script:now)
Update-BoardLiveness
Check (@(Journal-Of 'board.stream_resumed').Count -eq 1) "the held-back board.stream_resumed is written at a later pass"

# --- 9. The listener alert (port_unbound) ------------------------------------------------------------
Reset-Case
$script:boardRx.bound = $false; $script:boardRx.bindCode = 'port_held'
Update-BoardLiveness
$pu = @($machineState.board_alerts | Where-Object { $_.code -eq 'port_unbound' })
Check ($pu.Count -eq 1 -and [string]$pu[0].detail -eq 'port_held') "UDP 6666 held by another program is a port_unbound alert with its code"
$script:boardRx.bound = $true; $script:boardRx.bindCode = ""
$script:boardRx.beat = [double]$script:now - 5000
Update-BoardLiveness
$pu = @($machineState.board_alerts | Where-Object { $_.code -eq 'port_unbound' })
Check ($pu.Count -eq 1 -and [string]$pu[0].detail -eq 'stalled') "a listener that has stopped looping is a port_unbound alert with detail stalled"
$script:boardRx.beat = [double]$script:now
Update-BoardLiveness
Check (@($machineState.board_alerts | Where-Object { $_.code -eq 'port_unbound' }).Count -eq 0 -and @($machineState.board_alerts).Count -eq 0) "a bound, looping listener raises no alert"

# --- 10. The head ping kept by the tick ----------------------------------------------------------------
Reset-Case
$t0 = [double]$script:now
$script:pingDone = $false
Update-HeadPing $t0
Check ($script:pingStarts -eq 1) "the tick sends the head ping once, at the first pass"
$script:pingDone = $true
Update-HeadPing ($t0 + 50)
Check ($script:headPing.status -eq 'Success' -and [double]$script:headPing.seenMs -eq $t0) "the answer is read at a later pass, and the 5 s of trust count from when the ping was sent"
Update-HeadPing ($t0 + 1000)
Check ($script:pingStarts -eq 1) "no new head ping before 2 s have passed"
$script:now = $t0 + 100
$p0 = $script:pingStarts
$hp = Get-HeadBoardProblem
Check ($hp -eq "" -and $script:syncPings -eq 0 -and $script:pingStarts -eq $p0) "a head command within 5 s of a Success answer is passed with no synchronous ping"
$script:now = $t0 + 5001
$script:pingDone = $true; $script:pingStatus = 'TimedOut'
$script:syncPingStatus = 'TimedOut'
$hp = Get-HeadBoardProblem
Check ($script:syncPings -eq 1 -and $hp -match 'TimedOut') "a stale answer makes one synchronous ping, and its failure is refused"

Reset-Case
$t0 = [double]$script:now
$script:pingDone = $true; $script:pingStatus = 'Success'
Update-HeadPing $t0
Check ($script:pingStarts -eq 1) "(start) one ping"
$script:pingStarts = 0
$script:pingDone = $true
$t = 0
for ($k = 0; $k -le 100; $k++) { Update-HeadPing ($t0 + 100 * $k) }
Check ($script:pingStarts -eq 5) ("over 10 s of passes every 100 ms the tick sends one ping every 2 s (" + $script:pingStarts + " after the first)")

Reset-Case
$t0 = [double]$script:now
$script:pingDone = $false
Update-HeadPing $t0
Update-HeadPing ($t0 + 5100)
Check ($script:headPing.status -eq 'no answer' -and $script:pingStarts -eq 2) "a ping that has not ended 5 s after it was sent is given up as 'no answer', and a new one is sent"
$script:now = $t0 + 5100
$hp = Get-HeadBoardProblem
Check ($hp -match 'no answer' -and $script:syncPings -eq 0) "the refusal says 'no answer', with no synchronous ping while that answer is fresh"

# --- 11. The cadence -------------------------------------------------------------------------------
Reset-Case
$t0 = [double]$script:now
Tick-For 3000
$zc = Zmc-Calls $t0
$syncs = @($zc | Where-Object { $_.e -eq "ZMC:?DPOS(0)" }).Count
$healthAll = @($zc | Where-Object { $_.e -eq "ZMC:?AXISSTATUS(0)" }).Count
$healthSup = $healthAll - $syncs
Check ($syncs -ge 3 -and $syncs -le 4) ("the full sync runs about once a second while the gantry is enabled (" + $syncs + " in 3 s)")
Check ($healthSup -ge 9 -and $healthSup -le 14) ("the gantry health runs about every 250 ms from the supervision (" + $healthSup + " in 3 s)")

Reset-Case
$machineState.armed = $false; $machineState.gantry_enabled = $false; $machineState.datum_set = $false
$t0 = [double]$script:now
Tick-For 3000
$zc = Zmc-Calls $t0
Check ($zc.Count -eq 0 -and $script:connectTries -eq 0) "disarmed, no datum, gantry off, connected: the tick makes no ZMC call and no connect attempt"

$script:controllerConnected = $false
$script:connectTries = 0
Tick-For 300
Check ($script:connectTries -gt 0 -and (Zmc-Calls $t0).Count -eq 0) "disconnected and not live: only the connect attempt runs"

# --- 12. A tick step that throws ----------------------------------------------------------------------
Reset-Case
$script:boardRx.lock = $null
$t0 = [double]$script:now
$null = Invoke-MachineTick
$syncsAfterThrow = @(Zmc-Calls $t0 | Where-Object { $_.e -eq "ZMC:?DPOS(0)" }).Count
Check ($syncsAfterThrow -ge 1) "Update-BoardLiveness throwing does not stop the supervision that follows it in the tick"
$script:now += 100
$null = Invoke-MachineTick
Check (@(Journal-Of 'server.exception').Count -eq 1) "the failure is recorded, and not again within the minute"

# --- 13. A ZMC lost while armed (hamed's decisions) -----------------------------------------------------
Reset-Case
$script:lastFullSyncMs = [double]$script:now
$t0 = [double]$script:now
$script:controllerConnected = $false
$hit = Tick-Until { @(Journal-Of 'safe_state').Count -gt 0 } 2000
Check ($hit -and (Causes).Count -eq 1 -and (Causes)[0] -eq 'zmc_lost') "a ZMC lost while armed is a stop with cause zmc_lost, at the next sync"
Check (($script:now - $t0) -le 1100) "...and the next sync is within a second"
Check (-not $machineState.armed -and -not $machineState.datum_set -and -not $machineState.gantry_enabled) "the machine is disarmed, the datum cleared and the gantry disabled"
$cl = @(Journal-Of 'zmc.connection_lost')
Check ($cl.Count -ge 1 -and [bool]$cl[0].data.safe_state) "zmc.connection_lost is recorded with safe_state true"

Reset-Case
$gantryCfg.zmc_lost_stops = $false
$script:lastFullSyncMs = [double]$script:now
$script:controllerConnected = $false
Tick-For 2500
Check ($machineState.armed -eq $true -and (Causes).Count -eq 0) "with gantry.zmc_lost_stops false, a lost ZMC leaves the machine armed and stops nothing (as before)"
Check ($script:connectTries -ge 1) "...and the sync still tries to reconnect while armed, as built at HEAD (decision 6 in docs/SAFETY-RESIDUALS.md)"
$cl = @(Journal-Of 'zmc.connection_lost')
Check ($cl.Count -ge 1 -and -not [bool]$cl[0].data.safe_state -and -not $machineState.gantry_enabled) "...and it clears only the gantry-enabled flag, recorded as not a safe state"

# --- 14. The restart watch (fdeb9dc) --------------------------------------------------------------------
Reset-Case
$machineState.armed = $false; $machineState.gantry_enabled = $false; $machineState.datum_set = $true
$script:task = "Task:0 Running"
$null = Sync-Hardware-State
Check (@(Journal-Of 'zmc.program_restarted').Count -eq 1 -and -not $machineState.datum_set) "with the datum set and disarmed, a running ZMC program is watched: a restart, and the datum is cleared"
Check ((Causes).Count -eq 0) "...and with the gantry off nothing is stopped by it"

Reset-Case
$machineState.armed = $false; $machineState.gantry_enabled = $false; $machineState.datum_set = $false
$script:task = "Task:0 Running"
$null = Sync-Hardware-State
Check (@(Journal-Of 'zmc.program_restarted').Count -eq 0) "with neither the datum nor armed, the program is not watched (the vendor's MAIN.BAS runs at every boot)"

Reset-Case
$script:task = "Task:0 Running"
$null = Sync-Hardware-State
Check ((Causes).Count -eq 1 -and (Causes)[0] -eq 'zmc_restarted' -and -not $machineState.armed) "armed with zmc_lost_stops true, a restarted program is a stop with cause zmc_restarted"

# --- 15. Test-GantryHealth ------------------------------------------------------------------------------
Reset-Case
$script:link = "0"
$null = Test-GantryHealth
Check ((Causes).Count -eq 1 -and (Causes)[0] -eq 'y2_unlinked') "Y2 not linked to Y1 is a stop with cause y2_unlinked"

Reset-Case
$machineState.gantry_enabled = $false
$t0 = [double]$script:now
$null = Test-GantryHealth
Check ((Zmc-Calls $t0).Count -eq 0) "with the gantry disabled, Test-GantryHealth makes no ZMC call"

# --- 16. Static checks on the code the runs above cannot reach ------------------------------------------
$hg = Get-TopText 'Test-GantryHealth'
Check ($hg -match 'LINK_AXIS\(2\)' -and $hg -match 'Test-EncoderLimits' -and $hg -match 'AXISSTATUS' -and $hg -match '\$axisAlarmMask') "Test-GantryHealth checks Y2's link, the encoder limits, and each axis's AXISSTATUS against the alarm mask"

$mt = Get-TopText 'Invoke-MachineTick'
# The call sites only (a comment may name a step too): each step is the one call inside its own try.
$steps = @([regex]::Matches($mt, 'try\s*\{\s*(Update-BoardReports|Update-HeadPing|Update-BoardLiveness|Invoke-Supervision)\s*\}') | ForEach-Object { $_.Groups[1].Value })
$want = 'Update-BoardReports', 'Update-HeadPing', 'Update-BoardLiveness', 'Invoke-Supervision'
Check (($steps -join "|") -eq ($want -join "|")) ("Invoke-MachineTick runs the four steps in order, each in its own try (" + ($steps -join ", ") + ")")

$stBody = [string]$bodies['/api/status']
Check ($stBody -notmatch 'Zmc-Exec' -and $stBody -match 'Sync-Hardware-State' -and $stBody -match 'snapshot_age_ms') "the /api/status body reaches the ZMC only through the full sync, and reports its snapshot's age"

$hi = Get-TopText 'Invoke-HeadInit'
$wStart = $hi.IndexOf("Start-BoardInit 'head'")
$after = $hi.Substring([math]::Max(0, $wStart))
$retsAfter = ([regex]::Matches($after, '\breturn @\{')).Count
# Each return after the window opens is preceded by its close, and the window is closed in a finally as well (review, blocking).
$closeThenReturn = ([regex]::Matches($hi, 'Complete-BoardInit ''head'' \$(?:true|false) \$headSent\r?\n\s*\$headWindowOpen = \$false\r?\n\s*return @\{')).Count
$finallyCloses = ($hi -match 'finally\s*\{\s*if \(\$headWindowOpen\) \{ Complete-BoardInit ''head'' \$false \$headSent \}')
Check ($wStart -gt 0 -and $retsAfter -ge 4 -and $closeThenReturn -eq $retsAfter -and $finallyCloses) ("every return of Invoke-HeadInit after its window opens closes that window first, and a finally closes it on an exception (" + $retsAfter + " returns)")

$gi = [string]$bodies['/api/gantry-board/init']
Check ($gi -match "Start-BoardInit 'gantry'" -and $gi -match "Complete-BoardInit 'gantry' \`$false" -and $gi -match "Complete-BoardInit 'gantry' \`$true") "the gantry-board init opens its window and closes it on a refusal and on a success"

foreach ($route in '/api/feeder/advance', '/api/pump', '/api/conveyor', '/api/clamp', '/api/rail') {
    $rb2 = [string]$bodies[$route]
    Check ($rb2 -match 'Test-GantryBoardLive') ("the gantry restart gate is in " + $route)
}

# =========================================== review fixes (production-cycle plan step 9, 2026-10-21) ===========================================
# --- 17. A head reset that throws closes its window (review, blocking) ---------------------------------------
Reset-Case
$script:throwOn = '101w'
$threwInit = $false
try { $null = Invoke-HeadInit 1 } catch { $threwInit = $true }
$script:throwOn = $null
Check $threwInit "a throw in the head reset, at its 101w, reaches the caller"
Check ($null -ne $script:boardInit.head.endMs) "the head's window is closed when the reset throws after its frames left"
$script:now += 2000
Add-BoardReportRecord (New-LinkUp 'head' 'OK')
Check (-not $machineState.head_needs_reset) "a head OK 2 s after that throw is inside the 5 s grace"
$script:now += 4000
Add-BoardReportRecord (New-LinkUp 'head' 'OK')
Check ($machineState.head_needs_reset -eq $true) "a head OK 6 s after that throw is a restart, and head motion is refused"

Reset-Case
$script:throwOn = '50100.00p'
$threwFirst = $false
try { $null = Invoke-HeadInit 1 } catch { $threwFirst = $true }
$script:throwOn = $null
Check ($threwFirst -and $script:boardInit.head.started -eq $false) "a throw before any frame left leaves no window open"

# --- 18. A link_up from before a successful init, judged after it (review P6) -------------------------------
Reset-Case
$early = New-LinkUp 'head' 'OK'
$script:now += 500
Start-BoardInit 'head'
$script:now += 1000
Complete-BoardInit 'head' $true $true
Register-BoardLinkUp $early
Check (-not $machineState.head_needs_reset) "a head OK that arrived before a successful head reset, and is judged after it, is not a restart"

Reset-Case
$early = New-LinkUp 'head' 'OK'
$script:now += 500
Start-BoardInit 'head'
$script:now += 1000
Complete-BoardInit 'head' $false $true
Register-BoardLinkUp $early
Check ($machineState.head_needs_reset -eq $true) "the same report after a head reset that FAILED is a restart"

# --- 19. A head reset whose nozzles report home but whose P never comes (review P8: a decision, recorded) ----
Reset-Case
$machineState.head_needs_reset = $true; $machineState.head_restarted_at = "earlier"
for ($n = 1; $n -le [int]$headCfg.nozzle_count; $n++) { $script:reports.Enqueue("z$n") }
$hiNoP = Invoke-HeadInit 1
Check ($hiNoP.ok -eq $true -and -not $hiNoP.reset_done -and @($hiNoP.homed).Count -eq [int]$headCfg.nozzle_count) "a reset in which every nozzle reports home and the head's P never comes is ok (the decision in SAFETY-RESIDUALS)"
Check (-not $machineState.head_needs_reset -and $null -eq $machineState.head_restarted_at) "...and that ok clears the head restart flag (ok is taken as the completion)"

Reset-Case
$machineState.head_needs_reset = $true; $machineState.head_restarted_at = "earlier"
$hiSilent = Invoke-HeadInit 1
Check ($hiSilent.ok -eq $false -and $machineState.head_needs_reset -eq $true) "a reset the head never answers (no z, no P) is not ok, and the restart flag stays set"

# --- 20. A restarted head: the Z lift and the bottom-camera route (review, blocking) ---------------------------
Reset-Case
$machineState.head_needs_reset = $true; $machineState.head_restarted_at = "earlier"
$machineState.z_homed = $true; $machineState.z_unhomed = @(); $machineState.z_heights["z_1"] = 100
$t0 = [double]$script:now
$zr = Move-NozzleZ 1 -20
Check ([string]$zr -match '^The head board restarted' -and (Board-Frames $t0).Count -eq 0 -and [int]$machineState.z_heights["z_1"] -eq 100) "Move-NozzleZ refuses a Z move while the head has restarted: no frame, and the height is not changed"

$xMid = ([double]$cal.x_min_safe_mm + [double]$cal.x_max_safe_mm) / 2
$yMid = ([double]$cal.y_min_safe_mm + [double]$cal.y_max_safe_mm) / 2
$script:calData = [pscustomobject]@{
    bottom_camera_center = [pscustomobject]@{ set_by_operator = $true; x_mm = $xMid; y_mm = $yMid }
    nozzles = [pscustomobject]@{ '1' = [pscustomobject]@{ offset_x_mm = 0.0; offset_y_mm = 0.0; focus_z_steps = 500; calibrated = $true } }
}
Reset-Case
$machineState.head_needs_reset = $true; $machineState.head_restarted_at = "earlier"
$t0 = [double]$script:now
$bc = Invoke-Route '/api/calibration/move-to-bottom-cam' @{ nozzle = '1' }
Check ($null -ne $bc -and [string]$bc.code -eq 'head_rebooted' -and [string]$bc.error -match '^The head board restarted') "the bottom-camera route, for a calibrated nozzle, is refused with head_rebooted while the head has restarted"
Check ((Board-Frames $t0).Count -eq 0 -and @(Zmc-Calls $t0 | Where-Object { $_.e -like 'ZMC:MOVE(*' }).Count -eq 0) "...and before any motion: no gantry move, no light, no head frame"
Check ($null -ne $bc -and $null -eq $bc.bottom_cam_frame) "(H3) ...and the refusal carries no frame verdict (the centre here has no datum_id, so it is UNSIGNED, which is shown on a move that is made and never refuses one)"
# (H3) the same centre, no stamp on it, a datum in force and the head fine: the move is made and the answer says UNSIGNED (not another frame, not a refusal)
Reset-Case
$machineState.datum_set = $true; $machineState.datum_id = "sh-0123456789"; $machineState.datum_source = "switch_home"
$t0 = [double]$script:now
$bc = Invoke-Route '/api/calibration/move-to-bottom-cam' @{ nozzle = '1' }
Check ($null -ne $bc -and [string]$bc.code -ne 'head_rebooted' -and $null -eq $bc.error -and [string]$bc.bottom_cam_frame.frame -ceq 'unsigned' -and -not [bool]$bc.bottom_cam_frame.other) "(H3) a centre with no datum_id under a home-switch datum: the move is not refused and the verdict says unsigned"
$machineState.datum_set = $false; $machineState.datum_id = ""; $machineState.datum_source = ""

# --- 21. Nothing the tick or the supervision runs emits to the pipeline (the rule for every path to a stop) -------
Reset-Case
$script:axisStatus[1] = "4"
$emitted = @(Invoke-MachineTick)
Check ($emitted.Count -eq 0 -and @(Journal-Of 'safe_state').Count -ge 1) "a tick that stops the machine on an axis alarm emits nothing to the pipeline"
Reset-Case
$emittedS = @(Invoke-Supervision)
Check ($emittedS.Count -eq 0) "Invoke-Supervision emits nothing to the pipeline"

# --- 22. Every route that sends a board frame is gated against a restart (static, from the code) ---------------
# Exempt, each with its reason. The gantry-board init is the cure: it sends the parameter set. The camera lamp and
# the bottom-camera route's gantry frame (10190q) are lamps, not motion, which a restart does not refuse (decision in
# docs/SAFETY-RESIDUALS.md, 2026-10-21, step 9). The bottom-camera route's own head gate is checked below.
$exemptAll = @{ '/api/gantry-board/init' = 'the cure: it sends the parameter set' }
$exemptHead = @{ '/api/camera/light' = 'a lamp, not a motion' }
$exemptGantry = @{ '/api/camera/light' = 'a lamp, not a motion'; '/api/calibration/move-to-bottom-cam' = 'its gantry frame is the lamp 10190q; its gantry motion is ZMC (Test-GantryReady)' }
$routeIfs = @($ast.FindAll({ param($n) $n -is $IfAst -and $n.Clauses[0].Item1.Extent.Text -match '^\$urlPath -eq "' }, $true))
# Plan step 12: the actuators the routes call (Set-NozzleVacuum, Move-NozzleR, Set-Lamp, Invoke-PurgePulse, ...) are
# top-level functions, and their gates are inside them. A route's text is therefore its own text PLUS the text of
# every step-12 actuator it reaches, followed through those actuators only (not through any other function).
$actuatorNames = 'Set-NozzleVacuum', 'Send-VacuumFrame', 'Move-NozzleR', 'Set-Lamp', 'Invoke-PurgePulse', 'Start-BlowPair', 'End-BlowPair', 'Get-NozzleRGate', 'Get-HeadOutputGate', 'Get-HeadReachableRefusal', 'Get-StopRefusal', 'Start-GantryMoveTo', 'Get-GantryReadyProblem', 'Invoke-GantryMoveCommand'
$actuatorText = @{}
foreach ($an in $actuatorNames) { $af = @($top | Where-Object { $_ -is $FuncAst -and $_.Name -eq $an }) | Select-Object -First 1; if ($null -ne $af) { $actuatorText[$an] = [string]$af.Extent.Text } }
function Get-RouteReach([string]$text) {
    $all = $text
    $done = @{}
    $todo = New-Object System.Collections.ArrayList
    [void]$todo.Add($text)
    while ($todo.Count -gt 0) {
        $t = [string]$todo[0]; $todo.RemoveAt(0)
        foreach ($an in $actuatorNames) {
            if ($done.ContainsKey($an) -or -not $actuatorText.ContainsKey($an)) { continue }
            if ($t -match ('\b' + [regex]::Escape($an) + '\b')) { $done[$an] = $true; $all += "`n" + $actuatorText[$an]; [void]$todo.Add($actuatorText[$an]) }
        }
    }
    return $all
}
$gateBad = @(); $gateChecked = 0
foreach ($ri in $routeIfs) {
    $rp = [string]([regex]::Match($ri.Clauses[0].Item1.Extent.Text, '"([^"]+)"').Groups[1].Value)
    $rbody = Get-RouteReach ([string]$ri.Clauses[0].Item2.Extent.Text)
    $headSend = ($rbody -match 'Send-Head-Udp|Move-NozzleZ')
    $gantrySend = ($rbody -match 'Send-Gantry-Udp')
    if (-not $headSend -and -not $gantrySend) { continue }
    $gateChecked++
    if ($exemptAll.ContainsKey($rp)) { continue }
    if ($headSend -and -not $exemptHead.ContainsKey($rp) -and $rbody -notmatch 'Test-HeadReachable|head_needs_reset') { $gateBad += "$rp (no head gate)" }
    if ($gantrySend -and -not $exemptGantry.ContainsKey($rp) -and $rbody -notmatch 'Test-GantryBoardLive') { $gateBad += "$rp (no gantry gate)" }
}
Check ($gateBad.Count -eq 0 -and $gateChecked -ge 12) ("every route that sends a board frame is gated against a restart (" + $gateChecked + " routes; " + ($exemptAll.Count + $exemptHead.Count + $exemptGantry.Count) + " exemptions, each with its reason): " + ($gateBad -join "; "))
$bcBody = [string]$bodies['/api/calibration/move-to-bottom-cam']
Check ($bcBody.IndexOf('head_needs_reset') -gt 0 -and $bcBody.IndexOf('head_needs_reset') -lt $bcBody.IndexOf('Zmc-Exec "MOVE(')) "the bottom-camera route's head gate comes before its first gantry MOVE"

# --- 23. The safety-relevant comment blocks restate the residuals (CLAUDE.md: the ⚠ notes are not dropped) -------
$resNames = 'Get-HeadBoardProblem', 'Get-HeadRebootedText', 'Update-HeadPing', 'Start-BoardInit', 'Complete-BoardInit', 'Register-BoardLinkUp', 'Update-BoardLiveness', 'Invoke-HeadInit', 'Write-JsonAtomic', 'Save-MachineState', 'Move-NozzleZ', 'Test-HeadReachable', 'Test-GantryBoardLive', 'Test-GantryHealth', 'Invoke-Supervision'
$fileLines = [System.IO.File]::ReadAllLines($serverPath)
$resMissing = @()
foreach ($rn in $resNames) {
    $fd = @($ast.FindAll({ param($n) $n -is $FuncAst -and $n.Name -eq $rn }, $true)) | Select-Object -First 1
    if ($null -eq $fd) { $resMissing += "$rn (not found)"; continue }
    $first = [int]$fd.Extent.StartLineNumber
    $i = $first - 2
    $block = New-Object System.Collections.ArrayList
    while ($i -ge 0 -and $fileLines[$i].Trim().StartsWith('#')) { [void]$block.Add($fileLines[$i]); $i-- }
    if (((@($block.ToArray())) -join "`n") -match '106r') { continue }
    # A comment block inside the function's first lines (Test-HeadReachable's own check).
    $inside = @()
    for ($k = $first; $k -lt [math]::Min($fileLines.Count, $first + 8); $k++) { $inside += $fileLines[$k] }
    if (($inside -join "`n") -notmatch '106r') { $resMissing += $rn }
}
Check ($resMissing.Count -eq 0) ("each safety-relevant block restates the residuals (" + $resNames.Count + " checked): " + ($resMissing -join ", "))

# --- 24. Disarmed with a datum (decision 1): the sync sends no board frame; its ZMC writes are the Y2 relink ----
Reset-Case
$machineState.armed = $false; $machineState.gantry_enabled = $false; $machineState.datum_set = $true
$script:link = "0"
$t0 = [double]$script:now
Tick-For 1500
$writes = @(Zmc-Calls $t0 | ForEach-Object { [string]$_.e.Substring(4) } | Where-Object { -not $_.StartsWith('?') })
$relink = 'BASE(2)', 'AXIS_MODE=0', 'CLUTCH_RATE=1000000'
$other = @($writes | Where-Object { ($relink -notcontains $_) -and -not $_.StartsWith('CONNECT(') })
Check ((Board-Frames $t0).Count -eq 0) "disarmed with a datum and the gantry off, the tick sends no board frame"
Check ($writes.Count -ge 1 -and $other.Count -eq 0) ("...and its ZMC writes are the Y2 relink only (" + (@($writes | Select-Object -Unique) -join ", ") + ")")

# ------------------------------------------------------------------------------------------------------
Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
"$($script:total - $script:fails) of $($script:total) checks passed, $($script:fails) failed"
"failures: $($script:fails)"
exit [int]($script:fails -ne 0)
