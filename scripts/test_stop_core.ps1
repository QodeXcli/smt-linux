# Offline test of the stop core (production-cycle plan step 5): every stop cause reaches all three
# controllers' links, the vendor boards first. Moves nothing and opens no socket to the machine:
# the ZMC, both UDP links, the console page and the clock are replaced by recorders.
#
# It parses the server and takes ALL its top-level functions, among them the REAL Invoke-Stop and
# its stages, Stop-HomingSearch, Enter-SafeState, Invoke-SoftwareStop, Disable-Drives,
# Lock-Gantry, Clear-FeederQueue, Test-StopRequested, Test-EncoderLimits, Sync-Hardware-State,
# Invoke-GantryHome and the homing waits, the REAL configuration, and the REAL /api/stop,
# /api/arm and /api/park handler bodies. Then it replaces:
#   - Zmc-Exec by a controller stand-in that answers after a set time per call (1 ms, or the
#     1000 ms a ZMC_Execute that times out takes), on a simulated clock (Get-MonoMs, and every
#     Stopwatch the functions start), and can stop answering after a given number of MOVEs;
#   - Send-Head-Udp and Send-Gantry-Udp by recorders that take 0.05 ms, and can fail (first, or
#     every time) or throw;
#   - Start-Sleep by a step of the simulated clock; Write-Journal by a recorder.
# The only real network call is Sync-Hardware-State's own ping when the ZMC stops answering,
# which goes to 127.0.0.1.
#
# Callers: /api/stop, /api/arm?on=0, a STOP and a disarm taken by the homing watch
# (Test-StopRequested), an axis alarm and Y2 found unlinked (Sync-Hardware-State), a following
# error (Test-EncoderLimits), the park move's timeout, and the three ZMC losses in
# Sync-Hardware-State with gantry.zmc_lost_stops true and false (and the machine armed with the
# gantry off, which a lost connection disarms when the flag is true, and leaves armed when false).
# For each, it checks that:
#   - every vendor-board frame of the stop leaves before its first ZMC command: the queued
#     feeders' 01<n>k, 106r to the head board, then 101n, 102n and 106r to the gantry board;
#   - the machine is disarmed and the feeders halted, the record names the caller's cause, and
#     the stop's frames ($script:lastStop, data.frames) are the ones the recorders saw;
#   - no caller's return value gains a string (or anything) from the stop.
# And, on the simulated clock: with a ZMC answering in 1 ms, RAPIDSTOP(2) has gone by 3 ms after
# the stop began; with one whose every call takes 1000 ms, the board frames have gone by 1 ms and
# the thread is released within 3 s; with the ZMC not connected, no ZMC command at all and every
# board frame still out; a head send that throws still lets every later stage run, and a board
# frame whose send fails is sent once more. And a homing search's own failure (the REAL
# Invoke-GantryHome losing its ZMC mid-search, and the REAL Wait-IdleServingStop running out of
# time with a 1 ms and a 1000 ms ZMC): the board frames go at the failure, before its
# RAPIDSTOP(2) and before the search's parameter restore, which is given up on a ZMC that does
# not answer, and the homing_failed safe state that follows continues the same record.
#
# WARNING None of this is a safety function, and a green run proves only that the server's code
# does what it intends against recorders. The vendor boards acknowledge nothing, so a frame
# "sent" here left a stub, and on the machine it would only have left this PC. The standing
# residuals are unchanged: a single-channel E-stop that needs a person; no external device
# monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft
# limits live only in the server); racking (Y1 against Y2) undetected; a Z height is a belief,
# because the vendor boards acknowledge nothing; and no software stop is proven to reach the head
# board's Z lifts (106r's effect is unproven).
#
#   pwsh -NoProfile -File scripts/test_stop_core.ps1
#   (on the machine PC: powershell.exe -NoProfile -File scripts\test_stop_core.ps1)
param([string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"),
      [string]$Page = (Join-Path $PSScriptRoot "../webui/index.html"))
$ErrorActionPreference = 'Stop'
$serverPath = (Resolve-Path $Server).Path
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($serverPath, [ref]$tokens, [ref]$errs)
$top = $ast.EndBlock.Statements
$AssignAst = [System.Management.Automation.Language.AssignmentStatementAst]
$FuncAst = [System.Management.Automation.Language.FunctionDefinitionAst]
$IfAst = [System.Management.Automation.Language.IfStatementAst]
$defs = ($top | Where-Object { $_ -is $FuncAst } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
# Every wait the homing helpers time runs on the simulated clock too.
$defs = $defs.Replace('[System.Diagnostics.Stopwatch]::StartNew()', '(New-SimWatch)')
$stateNames = 'cal', 'gantryCfg', 'homingCfg', 'headCfg', 'motionCfg', 'motionLevels', 'motionLimits', 'axisAlarmMask', 'machineState', 'nozzleLetters', 'stopOrder'
$stateNames += 'script:boardInit', 'script:boardInitGraceMs', 'script:gantrySilentMs', 'script:streamRecorded', 'script:stateSaved', 'script:jsonAtomicBeforeSwap'  # plan step 9: the supervision and state-file state (webui-server.ps1)
$stateAsts = @($top | Where-Object { $_ -is $AssignAst -and $stateNames -contains $_.Left.VariablePath.UserPath })
$state = ($stateAsts | ForEach-Object { $_.Extent.Text }) -join "`n`n"
function Get-Body([string]$path) {
    $if = $ast.FindAll({ param($n) $n -is $IfAst -and $n.Clauses[0].Item1.Extent.Text -eq "`$urlPath -eq `"$path`"" }, $true) | Select-Object -First 1
    if (-not $if) { throw "handler $path not found" }
    $b = $if.Clauses[0].Item2.Extent.Text
    return $b.Substring(1, $b.Length - 2)
}
$stopBody = Get-Body "/api/stop"
$armBody = Get-Body "/api/arm"
$parkBody = Get-Body "/api/park"
$loaderIf = $top | Where-Object { $_ -is $IfAst -and $_.Clauses[0].Item1.Extent.Text -eq 'Test-Path $stateFile' } | Select-Object -First 1

$fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}
Check ($errs.Count -eq 0 -and $defs -match 'function Invoke-Stop' -and $stateAsts.Count -ge $stateNames.Count -and $null -ne $loaderIf) "found the server's functions, its configuration, `$stopOrder, the three handlers and the state-file loader"
if ($fails -gt 0) { exit 1 }

$dir = Join-Path ([System.IO.Path]::GetTempPath()) ("stopcore-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $dir | Out-Null
$stateFile = Join-Path $dir "machine-state.json"
$GantryIp = "192.0.2.1"; $HeadIp = "192.0.2.2"; $ZmcIp = "127.0.0.1"; $Port = 8080
$controllerConnected = $true; $zmcHandle = [IntPtr]1
. ([scriptblock]::Create($defs))
. ([scriptblock]::Create($state))
Check ($stopOrder -eq 'boards_first' -and $gantryCfg.zmc_lost_stops -eq $true) "the defaults: `$stopOrder is 'boards_first' and gantry.zmc_lost_stops is true"

# ------------------------------------ recorders and stubs ------------------------------------
# Every stub is silent on the pipeline, so whatever a real function returns is its own.
$script:now = 0.0
$script:zmcMs = 1.0
$script:log = New-Object System.Collections.ArrayList
$script:journal = New-Object System.Collections.ArrayList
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
    # Dead from here on: every call runs to the 1000 ms a ZMC_Execute that times out takes.
    if ($script:dieAfterMoves -eq 0 -and $script:dieNext) { $script:zmcDead = $true; $script:zmcMs = 1000.0; $script:dieNext = $false }
    $script:now += $script:zmcMs
    Add-Log ("ZMC:" + $c)
    if ($script:zmcDead) {
        if ($null -eq $script:tDead) { $script:tDead = [double]$script:now }
        return ""
    }
    if ($c -like "MOVE(*" -and $script:dieAfterMoves -gt 0) { $script:dieAfterMoves--; if ($script:dieAfterMoves -eq 0) { $script:dieNext = $true } }
    if ($c -eq "RAPIDSTOP(2)") { $script:link = $script:linkAfterStop; return "" }
    if ($c -eq "STOPTASK 0") { $script:task = "Task:0 Stopped"; return "" }
    if ($c -like "CONNECT(*") { $script:link = "1"; return "" }
    if ($c -eq "?LINK_AXIS(2)") { return $script:link }
    if ($c -match '^\?(DPOS|MPOS)\(\d\)$') { return "0" }
    if ($c -match '^\?AXISSTATUS\((\d)\)$') { return [string]$script:axisStatus[[int]$Matches[1]] }
    if ($c -eq "?*task") { return $script:task }
    if ($c -match '^\?UNITS\(\d\)$') { return "1" }
    if ($c -match '^\?IDLE\(\d\)$') { return $script:idle }
    if ($c -match '^\?IN\(\d+\)$') { return "0" }
    if ($c -match '^\?(SPEED|ACCEL|DECEL|SRAMP)\(\d\)$') { return "1000" }
    return ""
}
# headFailFirst / gantryFailFirst: that many sends fail first (a kept socket gone bad), each
# logged apart, and the sends after them leave.
function Send-Head-Udp([string]$c) {
    $script:now += 0.05
    if ($script:headThrows) { throw "simulated: the head board's socket threw" }
    if ($script:headFailFirst -gt 0) { $script:headFailFirst--; Add-Log ("HEAD-FAILED:" + $c); return $false }
    Add-Log ("HEAD:" + $c)
    return $script:headOk
}
function Send-Gantry-Udp([string]$c) {
    $script:now += 0.05
    if ($script:gantryFailFirst -gt 0) { $script:gantryFailFirst--; Add-Log ("GANTRY-FAILED:" + $c); return $false }
    Add-Log ("GANTRY:" + $c)
    return $script:gantryOk
}
function Write-Journal([string]$kind, [string]$msg = "", $data = $null, [string]$subj = "") {
    Add-Log ("JOURNAL:" + $kind)
    [void]$script:journal.Add([pscustomobject]@{ kind = $kind; msg = $msg; data = $data; subj = $subj })
}
# A run (production-cycle plan step 18) does not exist yet: this stand-in marks where the stop
# began, in stage 0, before any frame.
function Stop-ActiveRun([string]$cause) { Add-Log "STOP-BEGIN"; $script:runStopped += $cause }
function Try-ConnectZmc { return $false }
function Get-HomingBlockers { return @() }
function Test-SwitchHomeAvailable { return $false }
function Write-JsonTo($resp, $obj) { $script:answer = $obj }
function Send-Json($obj) { $script:answer = $obj }
function Send-Refusal([string]$msg, [string]$code = "") { $script:answer = @{ error = $msg } }
function Test-GantryReady { return $true }
function Get-NozzleTravelProblem([double]$moveMm) { return "" }
function Set-GantryProfile([int]$axis, [double]$capMmS = 0) { }
function Wait-AxesIdle([int]$timeoutMs) { $script:now += $timeoutMs; return $false }

# The feeder queue, as the server holds it.
$feederSync = [hashtable]::Synchronized(@{})
$feederSync.queue = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
$feederSync.halt = $false

# The HTTP listener Test-StopRequested polls: every request has already arrived.
$script:pendingCtx = $null
$script:reqPath = "/api/stop"; $script:reqOn = $null
$listener = New-Object psobject
Add-Member -InputObject $listener -MemberType ScriptMethod -Name BeginGetContext -Value {
    param($callback, $st)
    return [pscustomobject]@{ IsCompleted = [bool]$script:reqPending }
}
Add-Member -InputObject $listener -MemberType ScriptMethod -Name EndGetContext -Value {
    param($ar)
    $qs = @{}
    if ($null -ne $script:reqOn) { $qs["on"] = $script:reqOn }
    return [pscustomobject]@{
        Request = [pscustomobject]@{ Url = [uri]("http://localhost:8080" + $script:reqPath); QueryString = $qs }
        Response = "fake response"
    }
}
$script:journalReq = 0; $script:journalStopReq = -1; $script:journalRoute = ""; $script:journalRelinkSent = @()

function Reset-Case([double]$zmcMs = 1.0) {
    $script:now = 1000.0
    $script:zmcMs = $zmcMs
    $script:log.Clear(); $script:journal.Clear()
    $script:zmcDead = $false; $script:headThrows = $false; $script:headOk = $true; $script:gantryOk = $true
    $script:headFailFirst = 0; $script:gantryFailFirst = 0
    $script:dieAfterMoves = -1; $script:dieNext = $false; $script:tDead = $null; $script:idle = "-1"
    $script:reqPending = $true; $script:preStop = $null
    $script:link = "1"; $script:linkAfterStop = "1"; $script:task = "Task:0 Stopped"
    $script:axisStatus = @{ 0 = "0"; 1 = "0"; 2 = "0" }
    $script:controllerConnected = $true; $script:zmcHandle = [IntPtr]1
    $script:stopOrder = 'boards_first'
    $gantryCfg.zmc_lost_stops = $true
    $gantryCfg.y2_direction_verified = $true
    $gantryCfg.x_encoder_wired = $false; $gantryCfg.y_encoders_wired = $false
    $machineState.armed = $true; $machineState.armed_by = "Operator at machine"
    $machineState.gantry_enabled = $true; $machineState.datum_set = $true
    $machineState.homing_active = $false; $machineState.last = "armed"
    $feederSync.halt = $false
    $feederSync.queue.Clear()
    [void]$feederSync.queue.Add(@{ feeder = 7; due = 0 })
    [void]$feederSync.queue.Add(@{ feeder = 41; due = 0 })
    [void]$feederSync.queue.Add(@{ feeder = 7; due = 5 })
    $script:stopSync = @{ halt = $false }
    $script:blowOpen = $null
    $script:lastStop = $null
    $script:runStopped = @()
    $script:answer = $null
    $script:pendingCtx = $null
    $script:reqPath = "/api/stop"; $script:reqOn = $null
    $script:journalRoute = ""
    $script:journalReq = $script:journalReq + 1
}

# Runs $sb with the console captured, and cuts the recorders' log at the stop: from STOP-BEGIN to
# the safe_state record. .win is the stop's own calls, .boards and .zmc its board frames and ZMC
# commands, as frame names ("106r head", "RAPIDSTOP(2)"; the ZMC's queries left out).
function Invoke-Case([scriptblock]$sb) {
    $orig = [Console]::Out
    $sw = New-Object System.IO.StringWriter
    [Console]::SetOut($sw)
    $t0 = [double]$script:now
    try { $out = @(& $sb) } finally { [Console]::SetOut($orig) }
    $entries = @($script:log)
    $begin = -1
    for ($i = 0; $i -lt $entries.Count; $i++) { if ($entries[$i].e -eq "STOP-BEGIN") { $begin = $i; break } }
    $end = $entries.Count
    $win = New-Object System.Collections.ArrayList
    if ($begin -ge 0) {
        for ($i = $begin + 1; $i -lt $entries.Count; $i++) {
            if ($entries[$i].e -eq "JOURNAL:safe_state") { $end = $i; break }
            [void]$win.Add($entries[$i])
        }
    }
    $frames = @()
    foreach ($w in $win) {
        if ($w.e -like "HEAD:*") { $frames += ($w.e.Substring(5) + " head") }
        elseif ($w.e -like "GANTRY:*") { $frames += ($w.e.Substring(7) + " gantry") }
        elseif ($w.e -like "ZMC:*" -and -not $w.e.StartsWith("ZMC:?")) { $frames += $w.e.Substring(4) }
    }
    return [pscustomobject]@{
        out = $out
        console = @($sw.ToString() -split "\r?\n" | Where-Object { $_ -ne "" })
        t0 = $t0; tEnd = [double]$script:now
        begin = $begin
        tBegin = $(if ($begin -ge 0) { [double]$entries[$begin].t } else { [double]::NaN })
        win = @($win)
        frames = $frames
        safe = @($script:journal | Where-Object { $_.kind -eq "safe_state" })
    }
}

$feederRest = "017k gantry", "0141k gantry"
$boardStop = "106r head", "101n gantry", "102n gantry", "106r gantry"

# Everything a stop must be, whoever called it. Returns what is wrong, as text.
function Get-StopProblems($r, [string]$cause, [bool]$zmcExpected, [string[]]$extraBoards = @()) {
    $p = @()
    if ($r.begin -lt 0) { return @("the stop never began") }
    if ($r.safe.Count -ne 1) { $p += ("safe_state recorded " + $r.safe.Count + " times") }
    elseif ($r.safe[0].data.cause -ne $cause) { $p += ("safe_state cause '" + $r.safe[0].data.cause + "', not '" + $cause + "'") }
    $firstZmc = -1
    for ($i = 0; $i -lt $r.win.Count; $i++) { if ($r.win[$i].e -like "ZMC:*") { $firstZmc = $i; break } }
    $lastBoard = -1
    for ($i = 0; $i -lt $r.win.Count; $i++) { if ($r.win[$i].e -like "HEAD:*" -or $r.win[$i].e -like "GANTRY:*") { $lastBoard = $i } }
    if ($zmcExpected) {
        if ($firstZmc -lt 0) { $p += "no ZMC command" }
        elseif ($r.win[$firstZmc].e -ne "ZMC:RAPIDSTOP(2)") { $p += ("first ZMC command " + $r.win[$firstZmc].e) }
        if ($lastBoard -gt $firstZmc) { $p += "a board frame after the first ZMC command" }
        if (@($r.frames | Where-Object { $_ -eq "WDOG=0" }).Count -ne 1) { $p += "WDOG=0 not sent once" }
        if (@($r.frames | Where-Object { $_ -eq "RAPIDSTOP(2)" }).Count -ne 1) { $p += "RAPIDSTOP(2) not sent once" }
    } elseif ($firstZmc -ge 0) { $p += ("a ZMC command with the ZMC not connected: " + $r.win[$firstZmc].e) }
    $boards = @($r.frames | Where-Object { $_ -like "* head" -or $_ -like "* gantry" })
    $wantBoards = @($feederRest) + @($boardStop[0]) + @($extraBoards) + @($boardStop[1..3])
    if (($boards -join ",") -ne ($wantBoards -join ",")) { $p += ("board frames " + ($boards -join ",")) }
    if ($machineState.armed -or $machineState.gantry_enabled -or $machineState.datum_set -or $machineState.armed_by -ne "") { $p += "not disarmed" }
    if (-not $feederSync.halt -or $feederSync.queue.Count -ne 0) { $p += "feeders not halted" }
    if (-not $script:stopSync.halt) { $p += "the second stop door not halted" }
    if (@($script:runStopped) -notcontains $cause) { $p += "Stop-ActiveRun not given the cause" }
    if ($null -eq $script:lastStop -or $script:lastStop.cause -ne $cause) { $p += "lastStop.cause" }
    else {
        $recorded = @($script:lastStop.frames | ForEach-Object { $_.f })
        if (($recorded -join ",") -ne ($r.frames -join ",")) { $p += ("lastStop.frames " + ($recorded -join ",") + " / sent " + ($r.frames -join ",")) }
        if ($r.safe.Count -eq 1 -and ((@($r.safe[0].data.frames | ForEach-Object { $_.f }) -join ",") -ne ($recorded -join ","))) { $p += "data.frames is not lastStop.frames" }
    }
    if ($machineState.last -notlike "SAFE STATE:*" -and $machineState.last -notlike "SOFTWARE STOP:*") { $p += ("last: " + $machineState.last) }
    return $p
}
function Show-Problems($p, $r) {
    foreach ($x in $p) { "      " + $x }
    if ($p.Count) { "      calls: " + (($r.win | ForEach-Object { $_.e + "@" + ($_.t - $r.tBegin) }) -join " ") }
}
function Test-Nothing($out) { return (@($out).Count -eq 0) }
function Test-OnlyBool($out, [bool]$want) { return (@($out).Count -eq 1 -and $out[0] -is [bool] -and $out[0] -eq $want) }

# =============================== 1. the callers ===============================
# /api/stop, as the loop runs it.
Reset-Case
$script:journalRoute = "/api/stop"
$r = Invoke-Case { foreach ($once in 1) { . ([scriptblock]::Create($stopBody)) } }
$p = Get-StopProblems $r "software_stop" $true
$ss = @($script:journal | Where-Object { $_.kind -eq "stop.software" })
Check ($p.Count -eq 0 -and (Test-Nothing $r.out) -and $ss.Count -eq 1 -and $ss[0].data.via -eq "api/stop" -and $script:lastStop.via -eq "api/stop" -and $script:answer.last -like "SOFTWARE STOP: *then RAPIDSTOP(2) and WDOG=0 to the ZMC.*WARNING: 106r is inferred, not proven*") "/api/stop: the boards first, then the ZMC; disarmed; via api/stop; nothing returned"
Show-Problems $p $r
$rapid = @($r.win | Where-Object { $_.e -eq "ZMC:RAPIDSTOP(2)" })
Check ($rapid.Count -eq 1 -and ($rapid[0].t - $r.tBegin) -le 3.0) "/api/stop with a ZMC answering in 1 ms: RAPIDSTOP(2) has gone by 3 ms after the stop began ($(if ($rapid.Count) { [Math]::Round($rapid[0].t - $r.tBegin, 2) }) ms)"
Check ((($ss[0].data.frames_sent) -join ",") -eq (@($r.frames) -join ",") -and $null -eq $ss[0].data.frames_not_sent -and $ss[0].data.not_reached -eq "head Z lifts and rotations") "... stop.software lists every frame the stop sent, in the order sent, and what it does not reach"

# /api/arm?on=0.
Reset-Case
$request = [pscustomobject]@{ QueryString = @{ on = "0" } }
$r = Invoke-Case { foreach ($once in 1) { . ([scriptblock]::Create($armBody)) } }
$p = Get-StopProblems $r "operator_disarm" $true
Check ($p.Count -eq 0 -and (Test-Nothing $r.out) -and $machineState.last -eq "SAFE STATE: Operator disarmed") "/api/arm?on=0: the same stop, cause operator_disarm, nothing returned"
Show-Problems $p $r

# A STOP and a disarm taken by the homing watch.
foreach ($c in @(@("/api/stop", $null, "homing_watch_stop"), @("/api/arm", "0", "homing_watch_disarm"))) {
    Reset-Case
    $machineState.homing_active = $true
    $script:reqPath = $c[0]; $script:reqOn = $c[1]
    $r = Invoke-Case { Test-StopRequested }
    $p = Get-StopProblems $r "software_stop" $true
    $ss = @($script:journal | Where-Object { $_.kind -eq "stop.software" })
    Check ($p.Count -eq 0 -and (Test-OnlyBool $r.out $true) -and $ss.Count -eq 1 -and $ss[0].data.via -eq $c[2] -and -not $machineState.homing_active -and $script:answer.last -like "SOFTWARE STOP*") "Test-StopRequested, $($c[0]) during homing: exactly one `$true; the boards first, then a single RAPIDSTOP(2) (none of its own ahead); via $($c[2])"
    Show-Problems $p $r
}

# Sync-Hardware-State: an axis alarm, and Y2 found unlinked.
Reset-Case
$script:axisStatus[1] = [string]$axisAlarmMask
$r = Invoke-Case { Sync-Hardware-State }
$p = Get-StopProblems $r "axis_alarm" $true
Check ($p.Count -eq 0 -and (Test-Nothing $r.out) -and $machineState.last -like "SAFE STATE: Axis 1 alarm (AXISSTATUS=*") "Sync-Hardware-State, axis alarm: the stop, cause axis_alarm, nothing returned"
Show-Problems $p $r
Reset-Case
$script:link = "0"; $script:linkAfterStop = "0"
$r = Invoke-Case { Sync-Hardware-State }
$p = Get-StopProblems $r "y2_unlinked" $true
$relink = @($r.frames | Where-Object { $_ -like "CONNECT(*" })
Check ($p.Count -eq 0 -and (Test-Nothing $r.out) -and $relink.Count -eq 1 -and [array]::IndexOf($r.frames, "WDOG=0") -lt [array]::IndexOf($r.frames, $relink[0])) "Sync-Hardware-State, Y2 unlinked: the stop, cause y2_unlinked, the relink after WDOG=0 listed, nothing returned"
Show-Problems $p $r

# A following error (encoders only).
Reset-Case
$gantryCfg.x_encoder_wired = $true
$savedZmc = ${function:Zmc-Exec}
function Zmc-Exec([string]$c) { if ($c -eq "?DPOS(0)") { $script:now += $script:zmcMs; Add-Log "ZMC:?DPOS(0)"; return [string][int](20.0 * $cal.pulses_per_mm_x) }; return (& $savedZmc $c) }
$r = Invoke-Case { Test-EncoderLimits }
Set-Item -Path function:Zmc-Exec -Value $savedZmc
$p = Get-StopProblems $r "following_error" $true
Check ($p.Count -eq 0 -and (Test-OnlyBool $r.out $false)) "Test-EncoderLimits, following error: the stop, cause following_error, and still exactly one `$false"
Show-Problems $p $r

# The park move that does not arrive. Production-cycle plan step 6: the park waits with STOP served
# (Wait-IdleServingStop, on the simulated clock), so the axes are made never to arrive: ?IDLE stays 0.
Reset-Case
$script:idle = "0"
$script:reqPending = $false   # no request arrives during the wait (Reset-Case queues a STOP)
$r = Invoke-Case { foreach ($once in 1) { . ([scriptblock]::Create($parkBody)) } }
$script:idle = "-1"
$p = Get-StopProblems $r "move_timeout" $true
Check ($p.Count -eq 0 -and (Test-Nothing $r.out) -and $machineState.last -eq "SAFE STATE: Park: X did not arrive within 30 s" -and @($script:log | Where-Object { $_.e -like "ZMC:MOVE(*" }).Count -eq 1) "/api/park, X not arrived: the stop, cause move_timeout, nothing returned"
Show-Problems $p $r

# =============================== 2. the three ZMC losses ===============================
# gantry.zmc_lost_stops true (the default): each is a stop. A lost ZMC gets nothing; a silent one
# is still sent RAPIDSTOP(2) and WDOG=0 after the board frames, which it may never receive.
Reset-Case
$script:controllerConnected = $false
$r = Invoke-Case { Sync-Hardware-State }
$p = Get-StopProblems $r "zmc_lost" $false
$z = @($script:journal | Where-Object { $_.kind -eq "zmc.connection_lost" })
Check ($p.Count -eq 0 -and (Test-Nothing $r.out) -and $z.Count -eq 1 -and $z[0].data.safe_state -eq $true -and [array]::IndexOf(@($script:journal), $z[0]) -gt [array]::IndexOf(@($script:journal), $r.safe[0]) -and $machineState.last -like "SAFE STATE: ZMC connection lost - machine disarmed*") "ZMC connection lost: the stop, cause zmc_lost, every board frame out and no ZMC command; zmc.connection_lost after its safe_state"
Show-Problems $p $r

# A ZMC that really is gone: every call runs to its 1000 ms timeout.
Reset-Case 1000
$script:zmcDead = $true
$r = Invoke-Case { Sync-Hardware-State }
$p = Get-StopProblems $r "zmc_not_answering" $true
$z = @($script:journal | Where-Object { $_.kind -eq "zmc.not_answering" })
$boardT = @($r.win | Where-Object { $_.e -like "HEAD:*" -or $_.e -like "GANTRY:*" } | ForEach-Object { $_.t - $r.tBegin })
$maxBoardT = ($boardT | Measure-Object -Maximum).Maximum
$pingAt = -1; $safeAt = -1
for ($i = 0; $i -lt $r.console.Count; $i++) { if ($r.console[$i] -like "*ZMC stopped answering (ping: *") { $pingAt = $i }; if ($r.console[$i] -like "SAFE STATE: ZMC stopped answering*") { $safeAt = $i } }
Check ($p.Count -eq 0 -and (Test-Nothing $r.out) -and $safeAt -ge 0 -and $pingAt -gt $safeAt -and $maxBoardT -le 1.0 -and $script:lastStop.relink_skipped -eq $true -and $z.Count -eq 1 -and $z[0].data.safe_state -eq $true -and $z[0].msg -like "*then RAPIDSTOP(2) and WDOG=0 to the ZMC, which may not have received them*" -and -not $controllerConnected -and $machineState.last -like "SAFE STATE: ZMC stopped answering - machine disarmed*may not have reached it*") "ZMC stopped answering: the stop, cause zmc_not_answering, before the ping; every board frame by $([Math]::Round($maxBoardT, 2)) ms, then RAPIDSTOP(2) and WDOG=0 tried, no relink; nothing returned, the log line on the console"
Show-Problems $p $r
Check ((($r.tEnd - $r.t0) - 1000) -le 3000) "... and the stop holds the thread about $([Math]::Round(($r.tEnd - $r.t0 - 1000) / 1000.0, 1)) s after the missed answer"
# A missed answer that was a one-off: the ZMC answers the stop, so its drives are switched off.
Reset-Case
$savedZmc = ${function:Zmc-Exec}
$script:missOnce = $true
function Zmc-Exec([string]$c) { if ($c -eq "?DPOS(0)" -and $script:missOnce) { $script:missOnce = $false; $script:now += $script:zmcMs; Add-Log "ZMC:?DPOS(0)"; return "" }; return (& $savedZmc $c) }
$r = Invoke-Case { Sync-Hardware-State }
Set-Item -Path function:Zmc-Exec -Value $savedZmc
$p = Get-StopProblems $r "zmc_not_answering" $true
Check ($p.Count -eq 0 -and (Test-Nothing $r.out) -and @($r.frames | Where-Object { $_ -eq "WDOG=0" }).Count -eq 1 -and $script:lastStop.relink_skipped -eq $false -and -not $controllerConnected) "a single missed answer: the same stop, and a ZMC that answers it gets RAPIDSTOP(2), WDOG=0 and the relink"
Show-Problems $p $r

Reset-Case
$script:task = "Task:0 Running"
$r = Invoke-Case { Sync-Hardware-State }
$p = Get-StopProblems $r "zmc_restarted" $true
$z = @($script:journal | Where-Object { $_.kind -eq "zmc.program_restarted" })
Check ($p.Count -eq 0 -and (Test-Nothing $r.out) -and @($r.console | Where-Object { $_ -like "*ZMC program running again*" }).Count -eq 1 -and $z.Count -eq 1 -and $z[0].data.safe_state -eq $true -and $machineState.last -like "SAFE STATE: ZMC program restarted*") "ZMC program restarted: the stop, cause zmc_restarted, this ZMC answering gets RAPIDSTOP(2) after the boards; nothing returned, the log line on the console"
Show-Problems $p $r

# gantry.zmc_lost_stops false: what it did before step 5, nothing sent and armed left as it was.
Reset-Case
$gantryCfg.zmc_lost_stops = $false
$script:controllerConnected = $false
$r = Invoke-Case { Sync-Hardware-State }
$sent = @($script:log | Where-Object { $_.e -like "HEAD:*" -or $_.e -like "GANTRY:*" })
$z = @($script:journal | Where-Object { $_.kind -eq "zmc.connection_lost" })
Check ($r.begin -lt 0 -and $sent.Count -eq 0 -and $machineState.armed -and -not $machineState.gantry_enabled -and $feederSync.queue.Count -eq 3 -and $z.Count -eq 1 -and $z[0].data.safe_state -eq $false -and $machineState.last -eq "SAFE STATE: ZMC connection lost - gantry disabled, datum cleared") "zmc_lost_stops false, connection lost: no stop, nothing sent, armed left, the old text"
Reset-Case
$gantryCfg.zmc_lost_stops = $false
$script:zmcDead = $true
$r = Invoke-Case { Sync-Hardware-State }
$sent = @($script:log | Where-Object { $_.e -like "HEAD:*" -or $_.e -like "GANTRY:*" })
Check ($r.begin -lt 0 -and $sent.Count -eq 0 -and $machineState.armed -and (Test-Nothing $r.out) -and @($r.console | Where-Object { $_ -like "*ZMC stopped answering (ping: *" }).Count -eq 1 -and $machineState.last -eq "SAFE STATE: ZMC stopped answering - gantry disabled, datum cleared") "zmc_lost_stops false, not answering: no stop, nothing sent, armed left, the old text"
Reset-Case
$gantryCfg.zmc_lost_stops = $false
$script:task = "Task:0 Running"
$r = Invoke-Case { Sync-Hardware-State }
Check ($r.begin -lt 0 -and $machineState.armed -and -not $machineState.datum_set -and (Test-Nothing $r.out) -and $machineState.last -like "ZMC program restarted (controller reboot?) - datum cleared*") "zmc_lost_stops false, program restarted: no stop, armed left, the old text"

# The restart check also watches an armed machine with no datum (the owner's choice, card of 2026-10-20
# 03:21 UTC, option "فقط مسلح"). Arm stops the controller's program when the Y2 ratio is verified (Enable-Drives,
# STOPTASK 0), so with the ratio verified a program running while armed started after the arm: the stop, the
# disarm, and one zmc.program_restarted row after its safe_state.
Reset-Case
$machineState.datum_set = $false
$script:task = "Task:0 Running"
$r = Invoke-Case { Sync-Hardware-State }
$p = Get-StopProblems $r "zmc_restarted" $true
$z = @($script:journal | Where-Object { $_.kind -eq "zmc.program_restarted" })
Check ($p.Count -eq 0 -and (Test-Nothing $r.out) -and @($r.console | Where-Object { $_ -like "*ZMC program running again*" }).Count -eq 1 -and $z.Count -eq 1 -and $z[0].data.safe_state -eq $true -and $r.safe.Count -eq 1 -and [array]::IndexOf(@($script:journal), $z[0]) -gt [array]::IndexOf(@($script:journal), $r.safe[0]) -and -not $machineState.armed -and $machineState.last -like "SAFE STATE: ZMC program restarted*") "armed with no datum, program restarted: the stop, cause zmc_restarted, disarmed, one zmc.program_restarted after its safe_state"
Show-Problems $p $r
# A guard against over-triggering: it passes with the restart branch removed, so it does not show that the gate
# opens (the armed cases above do).
# The same program still running at a second sync, now disarmed with no datum: nothing more is stopped,
# sent or recorded.
$jBefore = $script:journal.Count
$script:log.Clear()
$r2 = Invoke-Case { Sync-Hardware-State }
$sent2 = @($script:log | Where-Object { $_.e -like "HEAD:*" -or $_.e -like "GANTRY:*" -or ($_.e -like "ZMC:*" -and -not $_.e.StartsWith("ZMC:?")) })
Check ($r2.begin -lt 0 -and $sent2.Count -eq 0 -and (Test-Nothing $r2.out) -and $script:journal.Count -eq $jBefore) "the same program at a second sync, disarmed with no datum: no stop, nothing sent, nothing recorded"

# gantry.zmc_lost_stops false: an armed machine with no datum and the program running is not stopped, and
# nothing is recorded at either sync, so the row is not repeated at every poll.
Reset-Case
$gantryCfg.zmc_lost_stops = $false
$machineState.datum_set = $false
$machineState.gantry_enabled = $false
$script:task = "Task:0 Running"
$r = Invoke-Case { Sync-Hardware-State }
$r2 = Invoke-Case { Sync-Hardware-State }
$sentF = @($script:log | Where-Object { $_.e -like "HEAD:*" -or $_.e -like "GANTRY:*" -or ($_.e -like "ZMC:*" -and -not $_.e.StartsWith("ZMC:?")) })
Check ($r.begin -lt 0 -and $r2.begin -lt 0 -and $sentF.Count -eq 0 -and (Test-Nothing $r.out) -and (Test-Nothing $r2.out) -and $script:journal.Count -eq 0 -and $machineState.armed -and -not $machineState.gantry_enabled) "zmc_lost_stops false, armed with no datum, program running: no stop, nothing sent or recorded at either sync, armed left"

# A guard against over-triggering, as the two above: it passes with the restart branch removed.
# Disarmed with no datum and the vendor's program running, as at every boot: not a restart, and nothing is
# recorded or sent at any sync.
Reset-Case
$machineState.armed = $false
$machineState.gantry_enabled = $false
$machineState.datum_set = $false
$script:task = "Task:0 Running"
$r = Invoke-Case { Sync-Hardware-State }
$r2 = Invoke-Case { Sync-Hardware-State }
$sentB = @($script:log | Where-Object { $_.e -like "HEAD:*" -or $_.e -like "GANTRY:*" -or ($_.e -like "ZMC:*" -and -not $_.e.StartsWith("ZMC:?")) })
Check ($r.begin -lt 0 -and $r2.begin -lt 0 -and $sentB.Count -eq 0 -and (Test-Nothing $r.out) -and (Test-Nothing $r2.out) -and $script:journal.Count -eq 0 -and -not $machineState.armed) "disarmed, no datum, the vendor's program running at boot: no stop, nothing sent or recorded at either sync"

# Armed with the gantry off and no datum, the program running, flag true: the armed term alone opens the gate.
# The earlier armed cases all had the drives on. Reset-Case sets gantry_enabled true, so it is cleared here.
Reset-Case
$machineState.gantry_enabled = $false
$machineState.datum_set = $false
$script:task = "Task:0 Running"
$r = Invoke-Case { Sync-Hardware-State }
$p = Get-StopProblems $r "zmc_restarted" $true
$z = @($script:journal | Where-Object { $_.kind -eq "zmc.program_restarted" })
Check ($p.Count -eq 0 -and (Test-Nothing $r.out) -and $z.Count -eq 1 -and $z[0].data.safe_state -eq $true -and $r.safe.Count -eq 1 -and [array]::IndexOf(@($script:journal), $z[0]) -gt [array]::IndexOf(@($script:journal), $r.safe[0]) -and -not $machineState.armed) "armed with the gantry off and no datum, program restarted: the stop, cause zmc_restarted, disarmed, one zmc.program_restarted after its safe_state"
Show-Problems $p $r

# Datum set, disarmed and the gantry off, the program restarted, flag true: the datum term alone opens the gate.
# Nothing is stopped (not armed, not enabled); the datum is cleared and one row is recorded with safe_state false.
Reset-Case
$machineState.armed = $false
$machineState.gantry_enabled = $false
$machineState.datum_set = $true
$script:task = "Task:0 Running"
$r = Invoke-Case { Sync-Hardware-State }
$z = @($script:journal | Where-Object { $_.kind -eq "zmc.program_restarted" })
Check ($r.begin -lt 0 -and $r.safe.Count -eq 0 -and (Test-Nothing $r.out) -and $z.Count -eq 1 -and $z[0].data.safe_state -eq $false -and -not $machineState.datum_set -and -not $machineState.armed) "datum set, disarmed, gantry off, program restarted: no stop, datum cleared, one zmc.program_restarted with safe_state false"

# The arm itself, with the Y2 ratio verified and the vendor program running. Enable-Drives sends STOPTASK 0 before the
# arm's own sync reads the task, so the arm takes and the restart check does not trip. Not covered here: an arm with the
# ratio unverified, which sends no STOPTASK 0 (the owner said on 2026-10-21 that the Y1 and Y2 conversion ratios are identical and that he checked it; his check, not a measurement here, and untested; see SAFETY-RESIDUALS.md 2026-10-20 later).
Reset-Case
$machineState.armed = $false
$machineState.gantry_enabled = $false
$machineState.datum_set = $false
$script:task = "Task:0 Running"
$gantryCfg.y2_direction_verified = $true
$r = Invoke-Case { Invoke-Arm; Sync-Hardware-State }
$stops = @($script:log | Where-Object { $_.e -eq "ZMC:STOPTASK 0" }).Count
Check ($r.begin -lt 0 -and $r.safe.Count -eq 0 -and $machineState.armed -and $machineState.gantry_enabled -and $script:task -eq "Task:0 Stopped" -and $stops -eq 1 -and @($script:journal | Where-Object { $_.kind -eq "zmc.program_restarted" }).Count -eq 0) "arm with the ratio verified and the vendor program running: STOPTASK 0 sent once, the arm takes, no restart stop"
# A disarmed machine has nothing live to stop: a ZMC that stops answering then is recorded only.
Reset-Case
$machineState.armed = $false; $machineState.gantry_enabled = $false
$script:zmcDead = $true
$r = Invoke-Case { Sync-Hardware-State }
$z = @($script:journal | Where-Object { $_.kind -eq "zmc.not_answering" })
Check ($r.begin -lt 0 -and $z.Count -eq 1 -and $z[0].data.safe_state -eq $false) "a disarmed machine whose ZMC stops answering is recorded, not stopped again"
# Armed with the gantry off (armed without a ZMC, which Invoke-Arm allows), and the connection
# found lost: the stop runs as it does with the gantry enabled, and this sync disarms the machine
# (owner decision, card of 2026-10-19 13:51, time zone not recorded). The record's
# gantry_was_enabled is false, and the disarmed machine has no second stop at a later sync.
Reset-Case
$machineState.gantry_enabled = $false
$machineState.armed = $true
$script:controllerConnected = $false
$r = Invoke-Case { Sync-Hardware-State }
$p = Get-StopProblems $r "zmc_lost" $false
$z = @($script:journal | Where-Object { $_.kind -eq "zmc.connection_lost" })
Check ($p.Count -eq 0 -and (Test-Nothing $r.out) -and -not $machineState.armed -and $machineState.last -like "SAFE STATE: ZMC connection lost - machine disarmed*" -and $z.Count -eq 1 -and $z[0].data.safe_state -eq $true -and $z[0].data.armed_left -eq $false -and $z[0].data.gantry_was_enabled -eq $false -and [array]::IndexOf(@($script:journal), $z[0]) -gt [array]::IndexOf(@($script:journal), $r.safe[0])) "armed with the gantry off, connection lost: the stop, cause zmc_lost, every board frame out and no ZMC command; disarmed at this sync; zmc.connection_lost after its safe_state, gantry_was_enabled false"
Show-Problems $p $r
Check ((@($script:journal | Where-Object { $_.kind -eq "safe_state" })).Count -eq 1) "armed with the gantry off, connection lost: one safe_state recorded, the one this sync wrote"
# A second sync, with the machine now disarmed and the ZMC still lost: nothing is stopped or
# recorded, and no board frame or ZMC command is written to the log. Try-ConnectZmc is a stub
# here, so a reconnect attempt's own sends are not seen by this check.
$jBefore = $script:journal.Count
$safeBefore = @($script:journal | Where-Object { $_.kind -eq "safe_state" }).Count
$script:log.Clear()
$r2 = Invoke-Case { Sync-Hardware-State }
$sent2 = @($script:log | Where-Object { $_.e -like "HEAD:*" -or $_.e -like "GANTRY:*" -or ($_.e -like "ZMC:*" -and -not $_.e.StartsWith("ZMC:?")) })
Check ($r2.begin -lt 0 -and $sent2.Count -eq 0 -and (Test-Nothing $r2.out) -and $script:journal.Count -eq $jBefore -and @($script:journal | Where-Object { $_.kind -eq "safe_state" }).Count -eq $safeBefore -and -not $machineState.armed) "a second sync, disarmed with the ZMC still lost: no stop, no board frame or ZMC command in the log, nothing recorded"

# gantry.zmc_lost_stops false, armed with the gantry off, connection lost: the behaviour before
# the ARM-stop decision. Nothing is stopped, sent or recorded, and the machine stays armed.
Reset-Case
$gantryCfg.zmc_lost_stops = $false
$machineState.gantry_enabled = $false
$machineState.armed = $true
$script:controllerConnected = $false
$r = Invoke-Case { Sync-Hardware-State }
$sentF = @($script:log | Where-Object { $_.e -like "HEAD:*" -or $_.e -like "GANTRY:*" -or ($_.e -like "ZMC:*" -and -not $_.e.StartsWith("ZMC:?")) })
Check ($r.begin -lt 0 -and $sentF.Count -eq 0 -and (Test-Nothing $r.out) -and $script:journal.Count -eq 0 -and $machineState.armed -and -not $machineState.gantry_enabled) "zmc_lost_stops false, armed with the gantry off, connection lost: no stop, nothing sent or recorded, armed left as it was"

# =============================== 3. timing, failures, order ===============================
# A ZMC whose every call runs to its 1000 ms timeout: the boards by 1 ms, the thread back in 3 s.
Reset-Case 1000
$script:linkAfterStop = "0"
$r = Invoke-Case { Enter-SafeState "Operator disarmed" "operator_disarm" }
$p = Get-StopProblems $r "operator_disarm" $true
$boardT = @($r.win | Where-Object { $_.e -like "HEAD:*" -or $_.e -like "GANTRY:*" } | ForEach-Object { $_.t - $r.tBegin })
$maxBoardT = ($boardT | Measure-Object -Maximum).Maximum
$afterWdog = $false; $seenWdog = $false
foreach ($w in $r.win) { if ($w.e -eq "ZMC:WDOG=0") { $seenWdog = $true } elseif ($seenWdog -and $w.e -like "ZMC:*") { $afterWdog = $true } }
Check ($p.Count -eq 0 -and $maxBoardT -le 1.0 -and ($r.tEnd - $r.t0) -le 3000 -and -not $afterWdog -and $script:lastStop.relink_skipped -eq $true -and $r.safe[0].data.relink_skipped -eq $true) "a ZMC taking 1000 ms a call: every board frame by $([Math]::Round($maxBoardT, 2)) ms, the thread released after $([Math]::Round($r.tEnd - $r.t0)) ms, no relink after a WDOG=0 that slow"
Show-Problems $p $r
$script:zmcMs = 1.0
$r = Invoke-Case { Sync-Hardware-State }
Check ($script:link -eq "1" -and @($script:log | Where-Object { $_.e -like "ZMC:CONNECT(*" }).Count -eq 1) "... and the next Sync-Hardware-State relinks Y2, with the drives off"

# The ZMC not connected: no ZMC command, every board frame still out.
Reset-Case
$script:controllerConnected = $false
$r = Invoke-Case { Enter-SafeState "Operator disarmed" "operator_disarm" }
$p = Get-StopProblems $r "operator_disarm" $false
Check ($p.Count -eq 0 -and @($script:log | Where-Object { $_.e -like "ZMC:*" }).Count -eq 0) "the ZMC not connected: no ZMC command at all, every board frame out, disarmed"
Show-Problems $p $r

# A head send that throws: the gantry frames, the ZMC and the state still follow.
Reset-Case
$script:headThrows = $true
$script:blowOpen = @{ 3 = $true }
$threw = $null
try { $r = Invoke-Case { Enter-SafeState "Operator disarmed" "operator_disarm" } } catch { $threw = $_ }
$f106 = @($script:lastStop.frames | Where-Object { $_.f -eq "106r head" })
Check ($null -eq $threw -and $r.safe.Count -eq 1 -and @($r.win | Where-Object { $_.e -like "GANTRY:10*" }).Count -eq 3 -and @($r.win | Where-Object { $_.e -eq "ZMC:RAPIDSTOP(2)" }).Count -eq 1 -and -not $machineState.armed -and $f106.Count -eq 1 -and $f106[0].ok -eq $false -and $script:blowOpen.ContainsKey(3)) "a head send that throws: nothing raised; the gantry frames, RAPIDSTOP(2), the disarm and the record still follow; 106r head listed as not sent, the blow pair kept open"
if ($threw) { "      raised: $threw" }

# A gantry board this PC cannot send to: the software stop says what did not leave.
Reset-Case
$script:gantryOk = $false
$script:journalRoute = "/api/stop"
$r = Invoke-Case { Invoke-SoftwareStop }
$ss = @($script:journal | Where-Object { $_.kind -eq "stop.software" })
$notSent = "017k gantry, 0141k gantry, 101n gantry, 102n gantry, 106r gantry"
Check ((Test-Nothing $r.out) -and $machineState.last -like ("*NOT SENT (this PC could not send them): " + $notSent + ". WARNING: 106r is inferred, not proven*") -and ($ss[0].data.frames_not_sent -join ", ") -eq $notSent -and @($ss[0].data.frames_sent | Where-Object { $_ -like "* gantry" }).Count -eq 0) "a gantry board this PC cannot send to: the frames not sent are named on the page and in the record, and only what left is in frames_sent"

# The blow pairs this server left open are closed, on the head board, before the gantry frames.
Reset-Case
$script:blowOpen = [ordered]@{ 3 = $true; 12 = $true; 0 = $true; 13 = $true }
$r = Invoke-Case { Enter-SafeState "Operator disarmed" "operator_disarm" }
$p = Get-StopProblems $r "operator_disarm" $true @("0015q head", "0024q head")
Check ($p.Count -eq 0 -and $script:blowOpen.Count -eq 2 -and $script:blowOpen.Contains(0) -and $script:blowOpen.Contains(13)) "an open blow pair gets its closing frame 00<n+12>q after 106r and is forgotten; a nozzle outside 1..12 is ignored"
Show-Problems $p $r
Reset-Case
$script:blowOpen = New-Object System.Collections.ArrayList
[void]$script:blowOpen.Add(5)
$r = Invoke-Case { Enter-SafeState "Operator disarmed" "operator_disarm" }
$p = Get-StopProblems $r "operator_disarm" $true @("0017q head")
Check ($p.Count -eq 0 -and $script:blowOpen.Count -eq 0) "... and a list of nozzles works the same"
Show-Problems $p $r

# The order constant flipped: RAPIDSTOP(2) at once, then the boards, then the ZMC's sequence.
Reset-Case
$script:stopOrder = 'zmc_first'
$r = Invoke-Case { Enter-SafeState "Operator disarmed" "operator_disarm" }
$order = @($r.frames)
Check ($order[0] -eq "RAPIDSTOP(2)" -and (($order[1..6]) -join ",") -eq ((@($feederRest) + @($boardStop)) -join ",") -and $order[7] -eq "RAPIDSTOP(2)" -and $order[8] -eq "WDOG=0" -and -not $machineState.armed) "`$stopOrder = 'zmc_first': RAPIDSTOP(2) first, then the board frames, then RAPIDSTOP(2) and WDOG=0"
Reset-Case
$script:stopOrder = 'something else'
$r = Invoke-Case { Enter-SafeState "Operator disarmed" "operator_disarm" }
$p = Get-StopProblems $r "operator_disarm" $true
Check ($p.Count -eq 0) "any other `$stopOrder value is boards first"

# No run and no second stop door yet (steps 10 and 18): the stop runs without them.
Reset-Case
$savedRun = ${function:Stop-ActiveRun}
Remove-Item -Path function:Stop-ActiveRun
$script:stopSync = $null
$threw = $null
try { $r = Invoke-Case { Enter-SafeState "Operator disarmed" "operator_disarm" } } catch { $threw = $_ }
Set-Item -Path function:Stop-ActiveRun -Value $savedRun
Check ($null -eq $threw -and $r.safe.Count -eq 1 -and -not $machineState.armed -and $feederSync.halt -and @($script:log | Where-Object { $_.e -eq "HEAD:106r" }).Count -eq 1) "with no Stop-ActiveRun and no `$stopSync the stop runs the same"

# A cause left out is 'other', which the journal reads from the reason.
Reset-Case
$r = Invoke-Case { Enter-SafeState "Operator disarmed" }
Check ((Test-Nothing $r.out) -and $r.safe[0].data.cause -eq "other" -and $script:lastStop.cause -eq "other") "Enter-SafeState with no cause records 'other'"

# A kept socket gone bad: a stop frame whose first send fails is sent once more, through a new
# socket on the machine, and listed once, as sent.
Reset-Case
$script:headFailFirst = 1; $script:gantryFailFirst = 1
$r = Invoke-Case { Enter-SafeState "Operator disarmed" "operator_disarm" }
$p = Get-StopProblems $r "operator_disarm" $true
$failedSends = @($script:log | Where-Object { $_.e -like "*-FAILED:*" } | ForEach-Object { $_.e })
Check ($p.Count -eq 0 -and $failedSends.Count -eq 2 -and $failedSends -contains "HEAD-FAILED:106r" -and @($script:lastStop.frames | Where-Object { $_.ok -eq $false }).Count -eq 0) "a stop frame whose first send fails is sent once more and listed once, as sent (failed first: $($failedSends -join ', '))"
Show-Problems $p $r

# =============================== 3b. a homing search's own failure ===============================
# The frames a homing failure must send at once, then the safe state's own (the feeder queue is
# empty by then, so no 01<n>k the second time).
$homePre = "017k gantry", "0141k gantry", "106r head", "101n gantry", "102n gantry", "106r gantry", "RAPIDSTOP(2)"
$homeAfter = "106r head", "101n gantry", "102n gantry", "106r gantry", "RAPIDSTOP(2)", "WDOG=0"
function Get-HomingProblems([double]$tFail) {
    $p = @()
    $entries = @($script:log)
    $b1 = -1
    for ($i = 0; $i -lt $entries.Count; $i++) { if ($entries[$i].e -eq "STOP-BEGIN") { $b1 = $i; break } }
    if ($b1 -lt 0) { return @("no stop began at the failure") }
    for ($i = 0; $i -lt $b1; $i++) { if ($entries[$i].e -eq "ZMC:RAPIDSTOP(2)") { $p += "a RAPIDSTOP(2) of the search's own, ahead of the stop" } }
    $rapid = -1
    for ($i = $b1 + 1; $i -lt $entries.Count; $i++) { if ($entries[$i].e -eq "ZMC:RAPIDSTOP(2)") { $rapid = $i; break } }
    $boards = @()
    for ($i = $b1 + 1; $i -lt $entries.Count; $i++) {
        if ($entries[$i].e -eq "STOP-BEGIN") { break }
        if ($entries[$i].e -like "HEAD:*" -or $entries[$i].e -like "GANTRY:*") {
            $boards += $entries[$i]
            if ($rapid -ge 0 -and $i -gt $rapid) { $p += ("board frame after the failure's RAPIDSTOP(2): " + $entries[$i].e) }
            if ($entries[$i].t - $tFail -gt 1.0) { $p += ("board frame " + $entries[$i].e + " at " + [Math]::Round($entries[$i].t - $tFail, 2) + " ms after the failure") }
        }
    }
    if ($boards.Count -ne 6) { $p += ("board frames at the failure: " + (($boards | ForEach-Object { $_.e }) -join ",")) }
    if ($rapid -lt 0) { $p += "no RAPIDSTOP(2) at the failure" }
    $safe = @($script:journal | Where-Object { $_.kind -eq "safe_state" })
    if ($safe.Count -ne 1) { $p += ("safe_state recorded " + $safe.Count + " times") }
    else {
        $f = @($safe[0].data.frames | ForEach-Object { $_.f })
        $want = @($homePre) + @($homeAfter)
        if ($f.Count -lt $want.Count -or (($f[0..($want.Count - 1)]) -join ",") -ne ($want -join ",")) { $p += ("data.frames " + ($f -join ",")) }
        if ($safe[0].data.cause -ne "homing_failed") { $p += ("cause " + $safe[0].data.cause) }
        if ([double]$safe[0].data.frames[0].ms -gt 1.0) { $p += ("the first frame's ms is " + $safe[0].data.frames[0].ms + ", not counted from the failure") }
        if ((@($script:lastStop.frames | ForEach-Object { $_.f }) -join ",") -ne ($f -join ",")) { $p += "lastStop.frames is not data.frames" }
    }
    if ($null -ne $script:preStop) { $p += "the homing failure's record was left behind" }
    if ($machineState.armed -or $machineState.gantry_enabled -or $machineState.datum_set) { $p += "not disarmed" }
    if (-not $feederSync.halt -or $feederSync.queue.Count -ne 0) { $p += "feeders not halted" }
    return $p
}
function Show-Log([double]$tFail) { "      calls: " + ((@($script:log) | Where-Object { -not $_.e.StartsWith("ZMC:?") } | ForEach-Object { $_.e + "@" + [Math]::Round($_.t - $tFail, 1) }) -join " ") }

# The REAL Invoke-GantryHome, as the homing route runs it (then Enter-SafeState with cause
# homing_failed), against a ZMC that answers the setup and both MOVEs and then nothing: the
# search's first look at a sensor goes unanswered. Times from when that read gave up.
$homeAxes = @(
    @{ name = "x"; axis = 0; input = 0; dir = 1; level = 1; maxMm = 700; ppm = 500.0 },
    @{ name = "y"; axis = 1; input = 1; dir = -1; level = 1; maxMm = 540; ppm = 500.0 })
Reset-Case
$script:reqPending = $false
$script:dieAfterMoves = 2
$script:homeErr = ""
$r = Invoke-Case { $hg = Invoke-GantryHome $homeAxes; if ($hg.err) { $script:homeErr = $hg.err; Enter-SafeState $hg.err "homing_failed" } }
$tFail = [double]$script:tDead
$p = @(Get-HomingProblems $tFail)
$entries = @($script:log)
$firstRapid = -1; $secondBegin = -1
for ($i = 0; $i -lt $entries.Count; $i++) { if ($firstRapid -lt 0 -and $entries[$i].e -eq "ZMC:RAPIDSTOP(2)") { $firstRapid = $i } elseif ($firstRapid -ge 0 -and $entries[$i].e -eq "STOP-BEGIN") { $secondBegin = $i; break } }
$restore = @()
if ($firstRapid -ge 0 -and $secondBegin -gt $firstRapid) { $restore = @($entries[($firstRapid + 1)..($secondBegin - 1)] | Where-Object { $_.e -like "ZMC:*" }) }
$threadMs = [double]$script:now - $tFail
Check ($p.Count -eq 0 -and $script:homeErr -like "Axis 0: the controller stopped answering during the home search*" -and $restore.Count -eq 1 -and $threadMs -le 5000 -and $script:lastStop.relink_skipped -eq $true) "homing, the ZMC lost mid-search: every board frame by 1 ms after the failure and before its RAPIDSTOP(2); the parameter restore given up after one call; the homing_failed safe state continues that record; the thread back $([Math]::Round($threadMs / 1000.0, 1)) s after the failure"
foreach ($x in $p) { "      " + $x }
if ($p.Count -or $restore.Count -ne 1) { Show-Log $tFail }

# The REAL Wait-IdleServingStop running out of time (axes never idle), then the homing route's
# Enter-SafeState: with a ZMC answering in 1 ms and one taking 1000 ms a call, and with
# $stopOrder flipped.
foreach ($c in @(@(1.0, 'boards_first'), @(1000.0, 'boards_first'), @(1.0, 'zmc_first'))) {
    Reset-Case $c[0]
    $script:stopOrder = $c[1]
    $script:reqPending = $false
    $script:idle = "0"
    $script:homeErr = ""
    $r = Invoke-Case { $err = Wait-IdleServingStop 5000 "stopping on the home sensors"; if ($err) { $script:homeErr = $err; Enter-SafeState $err "homing_failed" } }
    $begin = @($script:log | Where-Object { $_.e -eq "STOP-BEGIN" }) | Select-Object -First 1
    $tFail = $(if ($begin) { [double]$begin.t } else { 0.0 })
    $lead = $(if ($c[1] -eq 'zmc_first') { "ZMC:RAPIDSTOP(2)" } else { "" })
    $p = @()
    if ($lead) {
        # ZMC first: RAPIDSTOP(2) at once, then the board frames (one ZMC call later).
        $e = @($script:log)
        $b = [array]::IndexOf($e, $begin)
        if ($e[$b + 1].e -ne $lead) { $p += ("first after the timeout: " + $e[$b + 1].e) }
        $safe = @($script:journal | Where-Object { $_.kind -eq "safe_state" })
        $f = @($safe[0].data.frames | ForEach-Object { $_.f })
        $want = @("RAPIDSTOP(2)") + @($homePre[0..5]) + @("RAPIDSTOP(2)") + @($homeAfter[0..3]) + @("RAPIDSTOP(2)", "WDOG=0")
        if ((($f[0..($want.Count - 1)]) -join ",") -ne ($want -join ",")) { $p += ("data.frames " + ($f -join ",")) }
    } else {
        $p = @(Get-HomingProblems $tFail)
    }
    Check ($p.Count -eq 0 -and $script:homeErr -eq "stopping on the home sensors did not finish within 5 s - stopped.") "homing, a settle that runs out of time, ZMC $($c[0]) ms a call, $($c[1]): $(if ($lead) { 'RAPIDSTOP(2) first, then the board frames' } else { 'every board frame by 1 ms after the timeout and before its RAPIDSTOP(2)' }), and the safe state continues the record"
    foreach ($x in $p) { "      " + $x }
    if ($p.Count) { Show-Log $tFail }
}

# A homing failure's record from another request is never taken into this one's stop.
Reset-Case
$script:preStop = @{ t0 = [double]0; frames = (New-Object System.Collections.ArrayList); cancelled = (New-Object System.Collections.ArrayList); relink_skipped = $false; req = ($script:journalReq - 1) }
[void]$script:preStop.frames.Add([ordered]@{ f = "stale gantry"; ms = 0; ok = $true })
$r = Invoke-Case { Enter-SafeState "Operator disarmed" "operator_disarm" }
$p = Get-StopProblems $r "operator_disarm" $true
Check ($p.Count -eq 0 -and $null -eq $script:preStop -and @($script:lastStop.frames | Where-Object { $_.f -eq "stale gantry" }).Count -eq 0) "a homing failure's record from another request is dropped, not merged"
Show-Problems $p $r

# =============================== 4. the configuration file ===============================
foreach ($c in @(@('{"gantry":{"zmc_lost_stops":false}}', $false), @('{"gantry":{"zmc_lost_stops":true}}', $true), @('{"gantry":{"zmc_lost_stops":"no"}}', $true), @('{"gantry":{}}', $true))) {
    $gantryCfg.zmc_lost_stops = $true
    [System.IO.File]::WriteAllText($stateFile, $c[0])
    . ([scriptblock]::Create($loaderIf.Extent.Text))
    Check ($gantryCfg.zmc_lost_stops -eq $c[1]) "machine-state.json $($c[0]): zmc_lost_stops is $($c[1])"
}
. ([scriptblock]::Create($state))

# =============================== 5. the page ===============================
# REFUSAL_FA's patterns, in the page's order, tried with .NET's regex: the first one each new text
# matches is the one the page shows.
$html = [System.IO.File]::ReadAllText((Resolve-Path $Page).Path, [System.Text.Encoding]::UTF8)
$start = $html.IndexOf("const REFUSAL_FA = [")
$end = $html.IndexOf("`n];", $start)
$entries = @()
if ($start -ge 0 -and $end -gt $start) {
    foreach ($line in $html.Substring($start, $end - $start).Split("`n")) {
        $m = [regex]::Match($line, '^\s*\[/((?:\\.|[^/\\])+)/([a-z]*),\s*(.*)$')
        if ($m.Success) { $entries += ,([pscustomobject]@{ pattern = $m.Groups[1].Value; rx = (New-Object System.Text.RegularExpressions.Regex($m.Groups[1].Value)); text = $m.Groups[3].Value }) }
    }
}
# An entry of REFUSAL_FA may be `() => REFUSAL_CODE_FA.<code>` (production-cycle plan step 8 on): its Persian is that code's
# text in the page's REFUSAL_CODE_FA, read here the same way, line by line.
$codeText = @{}
$cStart = $html.IndexOf("const REFUSAL_CODE_FA = {")
$cEnd = $(if ($cStart -ge 0) { $html.IndexOf("`n};", $cStart) } else { -1 })
if ($cStart -ge 0 -and $cEnd -gt $cStart) {
    foreach ($line in $html.Substring($cStart, $cEnd - $cStart).Split("`n")) {
        $m = [regex]::Match($line, '^\s*([A-Za-z_][A-Za-z0-9_]*):\s*(.*)$')
        if ($m.Success) { $codeText[$m.Groups[1].Value] = $m.Groups[2].Value }
    }
}
$texts = @(
    @("SAFE STATE: ZMC connection lost - machine disarmed, datum cleared. No stop reached the ZMC: use the E-stop if the gantry is still moving.", 'ZMC connection lost - machine disarmed'),
    @("SAFE STATE: ZMC stopped answering - machine disarmed, datum cleared. The stop was sent to the ZMC as well, but it may not have reached it: use the E-stop if the gantry is still moving.", 'ZMC stopped answering - machine disarmed'),
    @("SAFE STATE: ZMC program restarted (controller reboot?) - machine disarmed, datum cleared. Arm again.", 'ZMC program restarted \(controller reboot\?\) - machine disarmed'),
    @("SOFTWARE STOP: stop frames to the vendor boards (106r head; 101n, 102n, 106r gantry), then RAPIDSTOP(2) and WDOG=0 to the ZMC. WARNING: 106r is inferred, not proven - use the E-stop if anything keeps moving.", '^SOFTWARE STOP: '),
    # Production-cycle plan step 6 and 7 (review): the busy and purge refusals and the superseded
    # refusal. Their Persian entries name the STOP button rather than the E-Stop, so the E-Stop
    # assertion does not apply to them (the fifth element is $false).
    # The head reset's refusal when this PC cannot hear the boards' reports on UDP 6666 (Invoke-HeadInit).
    # It sends no frame, and its Persian entry names the port and the other program, not the E-Stop.
    # Merge of the journal and production-cycle tracks: the journal track's check expected the page entry whose pattern is
    # `cannot hear the boards`. The production-cycle track has had three entries for this condition since its plan step 8, ahead of
    # that one, and the first of them to match this text is `^The head reset cannot hear the boards' reports`, whose Persian is the
    # code head_reset_unbound's (resolved from REFUSAL_CODE_FA above). So the same text is expected to reach that entry, with
    # Persian and with no E-Stop required, as before; the server's present wording of the refusal is tried too.
    @("The head reset cannot hear the boards' reports: UDP 6666 is not open on this PC (Only one usage of each socket address is normally permitted). Close the program that holds the port, then press Reset again.", "^The head reset cannot hear the boards' reports", $false),
    @("The head reset cannot hear the boards' reports: UDP 6666 is not bound on this PC (Address already in use). Nothing was sent to the head board. Close the vendor's software, or any other program that holds UDP 6666; this server takes the port within a second of it being freed. Then try again.", "^The head reset cannot hear the boards' reports", $false),
    @("Busy: the gantry is parking. Only STOP is served until it finishes.", 'Busy: the gantry is parking', $false),
    @("Busy: the gantry is moving to the bottom camera. Only STOP is served until it finishes.", 'Busy: the gantry is moving to the bottom camera', $false),
    @("Busy: the gantry is purging. Only STOP is served until it finishes.", 'Busy: the gantry is purging', $false),
    @("Purge ms must be a whole number from 20 to 300 - nothing was sent.", 'Purge ms must be', $false),
    @("Superseded by a STOP that arrived after it - nothing was done.", 'Superseded by a STOP', $false)
)
# Head-backend step S13 (docs/SAFETY-RESIDUALS.md, 2026-11-04, step S13 addendum): translateRefusal skips an entry whose function returns null, and the
# page now has a head PLC variant of each of the three ZMC-loss texts placed BEFORE the vendor entry of the same pattern. A variant is a multi-line
# function, so this reader sees its first line only, `[/pattern/, (msg, ctx) => {`, and it declines (null) unless the stop belonged to a head PLC. These
# vendor texts carry no head PLC context, so the page shows the vendor entry after the variant. The variants are therefore read from the text below, and
# an entry is skipped here only when it is one of them, by the three lines that make it decline: `const h = headStopFa(ctx);` and `if (!h.plc) return null;`
# straight after its first line. Anything else that matches first is still the entry the page shows, as before. The head PLC variants' own wording is
# pinned in scripts/test_head_plc_ui_strings.mjs, which runs the page. WARNING A page text is not a safety function: the standing residuals hold
# (single-channel E-stop that needs a person; no EDM; no guard interlock; no controller- or drive-enforced travel limit).
$decliners = @()
foreach ($d in @('ZMC connection lost - machine disarmed', 'ZMC stopped answering - machine disarmed', 'ZMC program restarted \(controller reboot\?\) - machine disarmed')) {
    $needle = '[/' + $d + '/, (msg, ctx) => {'
    $at = $html.IndexOf($needle, [System.StringComparison]::Ordinal)
    if ($at -ge 0) {
        $after = $html.Substring($at + $needle.Length, [Math]::Min(120, $html.Length - $at - $needle.Length))
        if ($after -match '^\s*\r?\n\s*const h = headStopFa\(ctx\);\s*\r?\n\s*if \(!h\.plc\) return null;') { $decliners += $d }
    }
}
Check ($decliners.Count -eq 3) "the page's three head PLC variants of the ZMC-loss texts each decline unless the stop belonged to a head PLC ($($decliners.Count) of 3 read)"
$wrong = @()
foreach ($t in $texts) {
    $needEStop = $(if ($t.Count -gt 2) { [bool]$t[2] } else { $true })
    $first = $entries | Where-Object { $_.rx.IsMatch($t[0]) -and -not (($decliners -contains $_.pattern) -and ($_.text -match '^\(msg, ctx\) => \{\s*$')) } | Select-Object -First 1
    $shown = $(if ($null -ne $first) { [string]$first.text } else { "" })
    if ($shown -match '^\(\)\s*=>\s*REFUSAL_CODE_FA\.([A-Za-z0-9_]+)\s*\]') { $shown = [string]$codeText[$Matches[1]] }
    if ($null -eq $first -or $first.pattern -ne $t[1] -or $shown -notmatch '[؀-ۿ]' -or ($needEStop -and $shown -notmatch 'E-Stop')) { $wrong += $t[0] }
}
Check ($entries.Count -ge 40 -and $wrong.Count -eq 0) "the page shows its own Persian entry, naming the E-Stop where a stop leaves it in last, for each new text a stop, a busy refusal, a purge refusal or a superseded refusal shows ($($entries.Count) entries read)"
foreach ($w in $wrong) { "      not shown right: $w" }
# Merge of the journal and production-cycle tracks: the journal track's REFUSAL_FA entry `cannot hear the boards` is kept, after the
# production-cycle track's entries for the same condition (the first match wins, so those take every text the server builds). Its
# removal is the owner's decision, so it is pinned here, and so is its place behind the one whose pattern is `cannot hear the boards'
# reports`: moved ahead of it, it would change the Persian the page shows for the held report port with no other check failing.
$iCycleRule = @(0..([Math]::Max($entries.Count, 1) - 1) | Where-Object { $_ -lt $entries.Count -and $entries[$_].pattern -eq "cannot hear the boards' reports" })
$iJournalRule = @(0..([Math]::Max($entries.Count, 1) - 1) | Where-Object { $_ -lt $entries.Count -and $entries[$_].pattern -eq 'cannot hear the boards' })
Check ($iCycleRule.Count -eq 1 -and $iJournalRule.Count -eq 1 -and $iJournalRule[0] -gt $iCycleRule[0]) 'the journal track''s page entry for "cannot hear the boards" is kept, and sits after the production-cycle entry for "cannot hear the boards'' reports"'
$jFirst = $entries | Where-Object { $_.rx.IsMatch("The head reset cannot hear the boards: UDP 6666 could not be opened.") } | Select-Object -First 1
Check ($null -ne $jFirst -and $jFirst.pattern -eq 'cannot hear the boards' -and $jFirst.text -match '[؀-ۿ]') 'a text that says "cannot hear the boards" without "'' reports" still reaches the journal track''s Persian entry'
# The texts the server sets are the ones tried above.
$srcText = [System.IO.File]::ReadAllText($serverPath)
# Merge of the journal and production-cycle tracks: the journal track's check pinned `UDP `, `is not open on this PC (` and
# `Close the program that holds the port, then press Reset again.`. The production-cycle track builds the text from
# Get-BoardRxRefusalParts, so the same three pins are on its wording: the prefix the page's `^The head reset cannot hear the boards' reports`
# keys on, the state's `is not bound on this PC (`, and the advice that names the other program.
Check ($srcText.Contains("The head reset cannot hear the boards' reports: ") -and $srcText.Contains('is not bound on this PC (') -and $srcText.Contains("Close the vendor's software, or any other program that holds UDP ")) "the server's head-reset refusal for a held report port has the text the page's REFUSAL_FA keys on"
Check ($srcText.Contains('"ZMC connection lost - machine disarmed, datum cleared. No stop reached the ZMC: use the E-stop if the gantry is still moving."') -and $srcText.Contains('"ZMC stopped answering - machine disarmed, datum cleared. The stop was sent to the ZMC as well, but it may not have reached it: use the E-stop if the gantry is still moving."') -and $srcText.Contains('"ZMC program restarted (controller reboot?) - machine disarmed, datum cleared. Arm again."') -and $srcText.Contains('"SOFTWARE STOP: stop frames to the vendor boards (106r head; 101n, 102n, 106r gantry), "')) "... and they are the server's own texts"

# =============================== 6. the source ===============================
$srcLines = [System.IO.File]::ReadAllLines($serverPath)
$coreAt = -1; $fnAt = -1
for ($i = 0; $i -lt $srcLines.Count; $i++) {
    if ($coreAt -lt 0 -and $srcLines[$i].StartsWith("# ⚠⚠ The stop core")) { $coreAt = $i }
    if ($srcLines[$i].StartsWith("function Invoke-Stop(")) { $fnAt = $i; break }
}
$comment = ""
if ($coreAt -ge 0 -and $fnAt -gt $coreAt) { $comment = (($srcLines[$coreAt..($fnAt - 1)] | Where-Object { $_.TrimStart().StartsWith("#") }) | ForEach-Object { $_.TrimStart().TrimStart('#').Trim() }) -join " " }
$residuals = 'None of this is a safety function', 'single-channel and needs a person', 'external device monitoring (EDM)', 'no guard interlock', 'enforces a travel limit', 'racking (Y1 against Y2) is undetected', 'a Z height is a belief', "no software stop is proven to reach the head board's Z lifts", '106r now goes out on every safe state, and its effect is unproven'
$gone = @($residuals | Where-Object { $comment.IndexOf($_) -lt 0 })
Check ($coreAt -ge 0 -and $gone.Count -eq 0) "the comment above Invoke-Stop names every standing residual, and says 106r goes out on every safe state with its effect unproven"
foreach ($g in $gone) { "      missing: $g" }
Check ($srcText.Contains("#   This server talks to three controllers over three links; there is no known stop`n#   command for the head board, so a software stop cannot reach the Z lifts / rotations.") -or $srcText.Contains("#   This server talks to three controllers over three links; there is no known stop`r`n#   command for the head board, so a software stop cannot reach the Z lifts / rotations.")) "the block saying there is no known stop command for the head board is as it was"
# The stop core and its stages: what each one calls to reach a controller.
$CmdAst = [System.Management.Automation.Language.CommandAst]
$reach = 'Send-Head-Udp', 'Send-Gantry-Udp', 'Send-StopFrame', 'Clear-FeederQueue', 'Disable-Drives', 'Zmc-Exec', 'Send-StopBoardFrames', 'Send-StopRapid', 'Set-StopHalts'
$callsOf = @{}
$sockets = 0
foreach ($fn in 'Invoke-Stop', 'Send-StopBoardFrames', 'Send-StopRapid', 'Set-StopHalts', 'Stop-HomingSearch') {
    $f = $ast.FindAll({ param($n) $n -is $FuncAst -and $n.Name -eq $fn }, $true) | Select-Object -First 1
    $callsOf[$fn] = @()
    if ($null -ne $f) {
        $callsOf[$fn] = @($f.FindAll({ param($n) $n -is $CmdAst -and $reach -contains $n.GetCommandName() }, $true) | ForEach-Object { $_.GetCommandName() } | Sort-Object -Unique)
        $sockets += @($f.FindAll({ param($n) $n -is [System.Management.Automation.Language.TypeExpressionAst] -and $n.TypeName.FullName -match 'Socket|UdpClient' }, $true)).Count
    }
}
Check ((($callsOf['Invoke-Stop']) -join ",") -eq "Disable-Drives,Send-StopBoardFrames,Send-StopRapid,Set-StopHalts" -and (($callsOf['Send-StopBoardFrames']) -join ",") -eq "Clear-FeederQueue,Send-StopFrame" -and (($callsOf['Send-StopRapid']) -join ",") -eq "Zmc-Exec" -and $callsOf['Set-StopHalts'].Count -eq 0 -and (($callsOf['Stop-HomingSearch']) -join ",") -eq "Send-StopBoardFrames,Send-StopRapid,Set-StopHalts" -and $sockets -eq 0) "Invoke-Stop and Stop-HomingSearch reach the boards only through Send-StopFrame (Send-Head-Udp / Send-Gantry-Udp) and Clear-FeederQueue, and the ZMC only through Send-StopRapid and Disable-Drives"
foreach ($fn in $callsOf.Keys) { if ($callsOf[$fn].Count) { "      $fn calls " + ($callsOf[$fn] -join ", ") } }
# The homing helpers send no RAPIDSTOP(2) of their own: a failure goes to Stop-HomingSearch.
$own = @()
foreach ($fn in 'Wait-IdleServingStop', 'Wait-HomeEdge', 'Wait-HomeEdges', 'Exit-HomeSensor', 'Invoke-GantryHome') {
    $f = $ast.FindAll({ param($n) $n -is $FuncAst -and $n.Name -eq $fn }, $true) | Select-Object -First 1
    if ($null -eq $f) { $own += "$fn missing"; continue }
    $own += @($f.FindAll({ param($n) $n -is $CmdAst -and $n.GetCommandName() -eq 'Zmc-Exec' -and $n.Extent.Text -match 'RAPIDSTOP' }, $true) | ForEach-Object { "$fn " + $_.Extent.Text })
}
$homingStops = @('Wait-IdleServingStop', 'Wait-HomeEdge', 'Wait-HomeEdges' | ForEach-Object { $fn = $_; $f = $ast.FindAll({ param($n) $n -is $FuncAst -and $n.Name -eq $fn }, $true) | Select-Object -First 1; @($f.FindAll({ param($n) $n -is $CmdAst -and $n.GetCommandName() -eq 'Stop-HomingSearch' }, $true)).Count })
Check ($own.Count -eq 0 -and ($homingStops -join ",") -eq "1,3,3") "the homing helpers send no RAPIDSTOP(2) of their own; each of their seven failures calls Stop-HomingSearch"
foreach ($o in $own) { "      own: $o" }
$tsr = $ast.FindAll({ param($n) $n -is $FuncAst -and $n.Name -eq 'Test-StopRequested' }, $true) | Select-Object -First 1
Check (@($tsr.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Zmc-Exec' }, $true)).Count -eq 0) "Test-StopRequested sends no RAPIDSTOP(2) of its own"

$self = [System.IO.File]::ReadAllText($PSCommandPath)
$head = $self.Substring(0, [Math]::Min(4000, $self.Length))
$need = 'None of this is a safety function', 'single-channel E-stop that needs a person', 'EDM', 'guard interlock', 'travel limit', 'racking', 'Z height is a belief', "head\s*#?\s*board's Z lifts"
Check (@($need | Where-Object { $head -notmatch $_ }).Count -eq 0) "this file's header states that none of it is a safety function, with every residual"

Remove-Item -Recurse -Force $dir
if ($fails) { "$fails FAILED"; exit 1 } else { "ALL PASS" }
