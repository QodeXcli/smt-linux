# Offline test that STOP is served while the gantry parks, goes to the bottom camera and while a
# purge runs (production-cycle plan step 6), over real HTTP on localhost:18742. It moves nothing:
# the ZMC, the UDP links and the calibration file are replaced by recorders and a simulated
# controller whose axes stay busy (?IDLE = 0) until RAPIDSTOP(2) is sent.
#
# It parses the server, takes its REAL top-level functions (Wait-GantryServingStop,
# Wait-IdleServingStop, Wait-SlicesServingStop, Test-StopRequested, the stop core), and runs the
# real /api/park, /api/calibration/move-to-bottom-cam and /api/head/purge handler bodies. The
# requests are real HTTP requests from a client in this process. A STOP posted from inside the
# simulated controller or the simulated head board arrives while the handler is waiting, as a
# press of the button would.
#
#   pwsh -NoProfile -File scripts/test_stop_during_waits.ps1
#
# Cases: STOP during park X, park Y and the bottom-camera move (boards first, then RAPIDSTOP(2),
# and nothing after it); a status poll answered during a park, and a jog refused as busy with the
# park's own text; STOP during a 300 ms purge, which sends the blow's closing frame 00<n+12>q once;
# a purge without STOP, which closes its blow; and a purge of 5000 ms, 19 ms and 301 ms, each
# refused before any frame is sent.
#
# ⚠ The answer to a STOP is sent after the stop core's own WDOG=0 wait (Disable-Drives sleeps
# 300 ms after RAPIDSTOP(2)), so it is not within 200 ms of the press. The stop itself, its
# board frames and RAPIDSTOP(2), is. This test reports both times and checks the stop's time.
# The standing residuals are unchanged: the E-stop is single-channel and needs a person, and it
# is the only stop known to reach all three controllers; there is no external device monitoring
# (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft limits
# live only in this host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge
# nothing, so a Z height is a belief; and no software stop is proven to reach the head board's Z
# lifts (the effect of 106r is unproven). A simulator proves what this server does with the
# frames it is given, not what the machine does with them.
param([string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"))
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Net.Http
$t = $null; $e = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Server, [ref]$t, [ref]$e)
$top = $ast.EndBlock.Statements
$defs = ($top | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$stateNames = 'cal', 'gantryCfg', 'homingCfg', 'headCfg', 'motionCfg', 'motionLevels', 'motionLimits', 'axisAlarmMask', 'machineState', 'nozzleLetters'
$state = ($top | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $stateNames -contains $_.Left.VariablePath.UserPath } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$GantryIp = "192.168.1.116"; $HeadIp = "192.168.2.116"; $ZmcIp = "192.168.0.11"
$controllerConnected = $true; $zmcHandle = [IntPtr]1
. ([scriptblock]::Create($defs))
. ([scriptblock]::Create($state))
$script:pendingCtx = $null
$script:busyWhat = "homing"
$script:idleWaitOutcome = "idle"
$script:blowOpen = @{}
for ($i = 1; $i -le $headCfg.nozzle_count; $i++) { $machineState.z_heights["z_$i"] = 0 }

# ------------------------------- the simulators and stubs -------------------------------
$clock = [System.Diagnostics.Stopwatch]::StartNew()
$script:sent = New-Object System.Collections.ArrayList
$script:frameAt = @{}
$script:axisIdle = $false
$script:idleCalls = 0
$script:onIdle = $null
$script:onBlowOpen = $null
$script:calibData = $null
$script:statusTask = $null; $script:jogTask = $null; $script:stopTask = $null
$script:stopPostedAt = 0.0

# The ZMC: both axes stay busy until RAPIDSTOP(2). $script:onIdle runs at each poll, with the poll's number.
function Zmc-Exec([string]$c) {
    [void]$script:sent.Add("ZMC:" + $c)
    if ($c -eq "RAPIDSTOP(2)") { $script:axisIdle = $true; return "" }
    if ($c -match '^\?IDLE\((\d)\)$') {
        $script:idleCalls++
        if ($null -ne $script:onIdle) { & $script:onIdle $script:idleCalls }
        return $(if ($script:axisIdle) { "-1" } else { "0" })
    }
    return ""
}
function Send-Head-Udp([string]$c) {
    [void]$script:sent.Add("HEAD:" + $c)
    if (-not $script:frameAt.ContainsKey("HEAD:" + $c)) { $script:frameAt["HEAD:" + $c] = [double]$clock.Elapsed.TotalMilliseconds }
    if ($c -eq "0015k" -and $null -ne $script:onBlowOpen) { & $script:onBlowOpen }
    return $true
}
function Send-Gantry-Udp([string]$c) {
    [void]$script:sent.Add("GANTRY:" + $c)
    if (-not $script:frameAt.ContainsKey("GANTRY:" + $c)) { $script:frameAt["GANTRY:" + $c] = [double]$clock.Elapsed.TotalMilliseconds }
    return $true
}
function Clear-FeederQueue { return @() }
function Sync-Hardware-State { }
function Test-GantryReady { return $true }
function Test-Armed { return $true }
function Test-HeadReachable { return $true }
function Read-CalibFile { return @{ problem = ""; data = $script:calibData } }
function Send-Json($obj) { Write-JsonTo $response $obj }
function Send-Refusal([string]$msg, [string]$code = "") {
    $machineState.last = "REFUSED: $msg"
    $obj = @{}
    foreach ($k in $machineState.Keys) { $obj[$k] = $machineState[$k] }
    $obj.error = $msg
    Send-Json $obj
}

# The handler body of one route, as the main loop runs it: inside foreach ($once in 1), so that
# its continue ends the handler.
function Get-HandlerBody([string]$urlLiteral) {
    $if = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq ('$urlPath -eq "' + $urlLiteral + '"') }, $true) | Select-Object -First 1
    if ($null -eq $if) { throw "no handler for $urlLiteral in the server" }
    $b = $if.Clauses[0].Item2.Extent.Text
    $b = $b.Substring(1, $b.Length - 2)
    return ('foreach ($once in 1) {' + $b + "`n}")
}

# ------------------------------------- real HTTP -------------------------------------
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://localhost:18742/")
$listener.Start()
$client = New-Object System.Net.Http.HttpClient
$client.Timeout = [TimeSpan]::FromSeconds(20)
function Post-Async([string]$path) { return $client.PostAsync("http://localhost:18742" + $path, $null) }
function Get-Async([string]$path) { return $client.GetAsync("http://localhost:18742" + $path) }
# A task's answer, or $null when it has not come within 5 s (a request nobody served).
function Read-Answer($task) {
    if (-not $task.Wait(5000)) { return $null }
    try { return ($task.Result.Content.ReadAsStringAsync().Result | ConvertFrom-Json) } catch { return $null }
}
# The next request, taken from the listener the way the main loop takes one (BeginGetContext).
function Take-Request {
    if ($null -eq $script:pendingCtx) { $script:pendingCtx = $listener.BeginGetContext($null, $null) }
    if (-not $script:pendingCtx.AsyncWaitHandle.WaitOne(5000)) { throw "no request arrived within 5 s" }
    $ctx = $listener.EndGetContext($script:pendingCtx)
    $script:pendingCtx = $null
    return $ctx
}
# The request a case's handler serves: taken, and the request variables the handler body reads set.
function Serve-Next {
    $ctx = Take-Request
    $script:request = $ctx.Request
    $script:response = $ctx.Response
    $script:urlPath = $ctx.Request.Url.AbsolutePath
    $script:method = $ctx.Request.HttpMethod
}

$fails = 0
function Report-Check([bool]$ok, [string]$name) {
    if ($ok) { "PASS $name" } else { "FAIL $name"; $script:fails++ }
}
function Reset-Case {
    $script:sent.Clear(); $script:frameAt.Clear()
    $script:axisIdle = $false; $script:idleCalls = 0
    $script:onIdle = $null; $script:onBlowOpen = $null
    $script:statusTask = $null; $script:jogTask = $null; $script:stopTask = $null
    $machineState.armed = $true; $machineState.gantry_enabled = $true; $machineState.datum_set = $true
    $machineState.homing_active = $false
    $machineState.last = ""
    $script:busyWhat = "homing"
    $script:blowOpen = @{}
}
# Index of the first entry that is exactly $s, or -1.
function Index-Of([string]$s) { return [array]::IndexOf(@($script:sent), $s) }
# How many entries start with $prefix.
function Count-Prefix([string]$prefix) { return @($script:sent | Where-Object { $_ -like ($prefix + "*") }).Count }

# The STOP's frames, from $script:stopFrom (the number of frames sent when the STOP was posted):
# the boards' frames first, then RAPIDSTOP(2), and no other ZMC command before it.
function Test-BoardsThenZmc([string]$name) {
    $from = [int]$script:stopFrom
    $firstZmc = -1
    for ($i = $from; $i -lt $script:sent.Count; $i++) { if ($script:sent[$i] -like "ZMC:*") { $firstZmc = $i; break } }
    $zmcFirst = $(if ($firstZmc -ge 0) { [string]$script:sent[$firstZmc] } else { "(none)" })
    $boardsFirst = $true
    foreach ($f in "HEAD:106r", "GANTRY:101n", "GANTRY:102n", "GANTRY:106r") {
        $at = [array]::IndexOf(@($script:sent), $f)
        if ($at -lt $from -or $firstZmc -lt 0 -or $at -gt $firstZmc) { $boardsFirst = $false }
    }
    Report-Check ($boardsFirst -and $zmcFirst -eq "ZMC:RAPIDSTOP(2)") ("$name : the boards' stop frames, then RAPIDSTOP(2) (first ZMC command after the STOP: $zmcFirst)")
}

# ------------------------------------- park X -------------------------------------
Reset-Case
$machineState.x = $gantryCfg.park_x_mm + 10
$machineState.y = $gantryCfg.park_y_mm
$parkTask = Post-Async "/api/park"
Serve-Next
if ($script:urlPath -ne "/api/park") { throw "expected /api/park, got $($script:urlPath)" }
$script:onIdle = {
    param($n)
    if ($n -eq 3) { $script:statusTask = Get-Async "/api/status"; Start-Sleep -Milliseconds 40 }
    if ($n -eq 6) { $script:jogTask = Post-Async "/api/jog?axis=x&mm=5"; Start-Sleep -Milliseconds 40 }
    if ($n -eq 10) {
        $script:stopPostedAt = [double]$clock.Elapsed.TotalMilliseconds; $script:stopFrom = $script:sent.Count
        $script:stopTask = Post-Async "/api/stop"
        Start-Sleep -Milliseconds 40
    }
}
. ([scriptblock]::Create((Get-HandlerBody "/api/park")))
$answeredMs = [double]$clock.Elapsed.TotalMilliseconds - $script:stopPostedAt
$script:onIdle = $null
$parkBody = Read-Answer $parkTask
$statusBody = Read-Answer $script:statusTask
$jogBody = Read-Answer $script:jogTask
$stopBody = Read-Answer $script:stopTask
$firstFrameMs = $null
foreach ($k in "HEAD:106r", "GANTRY:101n", "GANTRY:102n", "GANTRY:106r") { if ($script:frameAt.ContainsKey($k)) { $v = $script:frameAt[$k] - $script:stopPostedAt; if ($null -eq $firstFrameMs -or $v -lt $firstFrameMs) { $firstFrameMs = $v } } }
Report-Check ($null -ne $statusBody -and -not $statusBody.error -and $statusBody.armed -eq $true) "park X: /api/status is answered during the park, and it is not a stop"
Report-Check ($null -ne $jogBody -and [string]$jogBody.error -like "Busy: the gantry is parking. Only STOP is served until it finishes.*") "park X: /api/jog during the park is refused with the parking busy text"
Report-Check ($null -ne $stopBody -and [string]$stopBody.last -like "SOFTWARE STOP*" -and $stopBody.armed -eq $false) "park X: STOP during the park is answered, and disarms"
Report-Check ($null -ne $parkBody -and $parkBody.armed -eq $false -and [string]$parkBody.last -like "SOFTWARE STOP*") "park X: the park request ends with the stop's state, not 'Parked at'"
Test-BoardsThenZmc "park X: STOP"
Report-Check ((Count-Prefix "ZMC:MOVE(") -eq 1) "park X: one MOVE was sent (X), and no later axis moved after the STOP"
Report-Check ($null -ne $firstFrameMs -and $firstFrameMs -lt 200) ("park X: the first board stop frame left " + [Math]::Round([double]$firstFrameMs, 1) + " ms after the press (limit 200 ms)")
"  park X: the STOP was answered " + [Math]::Round($answeredMs, 0) + " ms after the press (the stop's own WDOG=0 wait is in this figure; see the header)"
Report-Check ($answeredMs -lt 1500) "park X: the STOP is answered within 1.5 s of the press"

# ------------------------------------- park Y -------------------------------------
Reset-Case
$machineState.x = $gantryCfg.park_x_mm
$machineState.y = $gantryCfg.park_y_mm + 10
$parkTask = Post-Async "/api/park"
Serve-Next
$script:onIdle = {
    param($n)
    if ($n -eq 4) { $script:stopTask = Post-Async "/api/stop"; $script:stopPostedAt = [double]$clock.Elapsed.TotalMilliseconds; $script:stopFrom = $script:sent.Count; Start-Sleep -Milliseconds 40 }
}
. ([scriptblock]::Create((Get-HandlerBody "/api/park")))
$script:onIdle = $null
$parkBody = Read-Answer $parkTask
$stopBody = Read-Answer $script:stopTask
Report-Check ($null -ne $stopBody -and [string]$stopBody.last -like "SOFTWARE STOP*") "park Y: STOP during the park is answered with the stop's state"
Test-BoardsThenZmc "park Y: STOP"
Report-Check ((Count-Prefix "ZMC:MOVE(") -eq 1) "park Y: one MOVE was sent (Y), none for X"

# ------------------------------------- the bottom camera -------------------------------------
Reset-Case
$script:calibData = [pscustomobject]@{
    bottom_camera_center = [pscustomobject]@{ set_by_operator = $true; x_mm = 300.0; y_mm = 200.0 }
    nozzles = [pscustomobject]@{ "1" = [pscustomobject]@{ offset_x_mm = 0.0; offset_y_mm = 0.0; calibrated = $false; focus_z_steps = 0 } }
}
$machineState.x = 280.0
$machineState.y = 200.0
$camTask = Post-Async "/api/calibration/move-to-bottom-cam?nozzle=1"
Serve-Next
$script:onIdle = {
    param($n)
    if ($n -eq 4) { $script:stopTask = Post-Async "/api/stop"; $script:stopPostedAt = [double]$clock.Elapsed.TotalMilliseconds; $script:stopFrom = $script:sent.Count; Start-Sleep -Milliseconds 40 }
}
. ([scriptblock]::Create((Get-HandlerBody "/api/calibration/move-to-bottom-cam")))
$script:onIdle = $null
$camBody = Read-Answer $camTask
$stopBody = Read-Answer $script:stopTask
Report-Check ($null -ne $stopBody -and [string]$stopBody.last -like "SOFTWARE STOP*") "bottom camera: STOP during the move is answered with the stop's state"
Test-BoardsThenZmc "bottom camera: STOP"
Report-Check ((Index-Of "GANTRY:10190q") -lt 0 -and $null -ne $camBody -and [string]$camBody.last -like "SOFTWARE STOP*") "bottom camera: the STOP ends the move before the light is turned on"

# ------------------------------------- the purge -------------------------------------
# A STOP posted when the blow opens (0015k) arrives during the 300 ms pulse. The stop closes the
# blow with 0015q, once, and the purge does not send a second closing frame.
Reset-Case
$purgeTask = Get-Async "/api/head/purge?nozzle=3&ms=300"
Serve-Next
$script:onBlowOpen = {
    $script:stopPostedAt = [double]$clock.Elapsed.TotalMilliseconds; $script:stopFrom = $script:sent.Count
    $script:stopTask = Post-Async "/api/stop"
    Start-Sleep -Milliseconds 30
}
. ([scriptblock]::Create((Get-HandlerBody "/api/head/purge")))
$script:onBlowOpen = $null
$purgeBody = Read-Answer $purgeTask
$stopBody = Read-Answer $script:stopTask
$openAt = Index-Of "HEAD:0015k"
$closeAt = Index-Of "HEAD:0015q"
Report-Check ($null -ne $stopBody -and [string]$stopBody.last -like "SOFTWARE STOP*") "purge with STOP: the STOP is answered during the 300 ms pulse"
Report-Check ($openAt -ge 0 -and $closeAt -gt $openAt -and (Count-Prefix "HEAD:0015q") -eq 1) "purge with STOP: the blow was opened (00<n+12>k) and closed once, 00<n+12>q, by the stop"
Report-Check ((Index-Of "HEAD:106r") -ge 0 -and (Index-Of "HEAD:106r") -lt (Index-Of "ZMC:RAPIDSTOP(2)")) "purge with STOP: the stop's board frames still go before RAPIDSTOP(2)"
Report-Check (-not $script:blowOpen.Contains(3)) "purge with STOP: nozzle 3 is no longer registered as an open blow"
Report-Check ($null -ne $purgeBody -and $purgeBody.valves.b_3 -eq $false) "purge with STOP: the blow valve belief is off, as the stop closed it"

# A purge with no STOP: the blow is closed by the purge and forgotten.
Reset-Case
$purgeTask = Get-Async "/api/head/purge?nozzle=3&ms=120"
Serve-Next
$sw = [System.Diagnostics.Stopwatch]::StartNew()
. ([scriptblock]::Create((Get-HandlerBody "/api/head/purge")))
$purgeBody = Read-Answer $purgeTask
$elapsedPurge = $sw.Elapsed.TotalMilliseconds
Report-Check ((Index-Of "HEAD:0015q") -gt (Index-Of "HEAD:0015k") -and (Count-Prefix "HEAD:0015q") -eq 1 -and -not $script:blowOpen.Contains(3)) "purge without STOP: the blow is closed once by the purge, and forgotten"
Report-Check ($null -ne $purgeBody -and [string]$purgeBody.last -eq "Purge completed on nozzle 3 (120 ms pulse)") "purge without STOP: the answer says it completed"
Report-Check ($elapsedPurge -ge 120 -and $elapsedPurge -lt 1000) ("purge without STOP: 120 ms pulse took " + [Math]::Round($elapsedPurge, 0) + " ms")

# Refused purges: outside 20..300, or not a whole number. Each is refused with no frame sent.
foreach ($bad in "5000", "19", "301", "abc") {
    Reset-Case
    $task = Get-Async ("/api/head/purge?nozzle=3&ms=" + $bad)
    Serve-Next
    . ([scriptblock]::Create((Get-HandlerBody "/api/head/purge")))
    $body = Read-Answer $task
    $headFrames = @($script:sent | Where-Object { $_ -like "HEAD:*" }).Count
    Report-Check ($null -ne $body -and [string]$body.error -like "Purge ms must be a whole number from 20 to 300*" -and $headFrames -eq 0) "purge ms=$bad is refused before any frame is sent"
}

# ------------------------------------- done -------------------------------------
$listener.Stop()
"failures: $fails"
exit [int]($fails -ne 0)
