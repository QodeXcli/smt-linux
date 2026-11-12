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
# Cases: STOP during park X, park Y and the bottom-camera move (the boards' stop frames first, then
# RAPIDSTOP(2), which is the first ZMC command after them); STOP while the ZMC does not answer ?IDLE,
# and STOP as the axes are seen idle, each with no later axis moved; STOP as the axes are seen idle with
# no Y leg, where the wait's own check must serve it; a STOP between the park's X leg and its Y leg, and
# one between the bottom-camera move and its light, each with nothing sent after the STOP but the stop's own
# frames; a status poll answered during a park, and a jog refused as busy with the park's own text; a cross-origin
# /api/stop and a request marked cross-site, each answered 403 during a park with no frame and no MOVE;
# a listener failure in the take during a park, recorded as route listener with request number 0 while
# the park goes on, and the same failure in four checks running, recorded once per check; a calibrated nozzle's Z move after the light, which a control without STOP shows is
# sent, and which a STOP between the light and the move prevents; STOP during a 300 ms purge, which sends
# the blow's closing frame 00<n+12>q once; a purge without STOP, which closes its blow; a purge whose
# opening frame does not leave; a purge that throws while its blow is open, which still sends the
# closing frame; and a purge of 5000 ms, 19 ms and 301 ms, each refused before any frame is sent.
# A listener that fails in every check during a park or a bottom-camera move runs out its own 30 s or 20 s limit, enters the safe state (cause move_timeout), and has its answer and its record checked.
# Every case that serves a STOP checks its first board frame and RAPIDSTOP(2) against 200 ms and its answer
# against 1.5 s, on the simulated clock; journals the STOP once as stop.software with via homing_watch_stop and
# path /api/stop (docs/JOURNAL.md); and sends nothing after the press but the stop's own frames (the boards'
# frames, the closing frame of an open blow, RAPIDSTOP(2) and WDOG=0) and the read-only ZMC queries (ZMC:?...,
# in practice ?IDLE) its wait makes. A later step the STOP must stop (a move,
# the light, a Z step, a Y leg) is checked against that step. A handler with no step after its wait has nothing
# for the STOP to stop, so its check there guards against a step being added.
# The order checks are added to those: each STOP case checks that its board stop frames go before RAPIDSTOP(2), and
# that RAPIDSTOP(2) goes before WDOG=0, by position in the sent list; and once, that Disable-Drives has a single
# Start-Sleep of 300 ms between the two sends, read from its source.
#
# ⚠ The answer to a STOP is sent after the stop core's own WDOG=0 wait (Disable-Drives sleeps
# 300 ms after RAPIDSTOP(2)), so it is not within 200 ms of the press. The stop itself, its
# board frames and RAPIDSTOP(2), is. Each wait checks the first board frame and RAPIDSTOP(2) against
# 200 ms and the answer against 1.5 s, on the simulated clock.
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
$stateNames += 'script:boardInit', 'script:boardInitGraceMs', 'script:gantrySilentMs', 'script:streamRecorded', 'script:stateSaved', 'script:jsonAtomicBeforeSwap'  # plan step 9: the supervision and state-file state (webui-server.ps1)
$state = ($top | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $stateNames -contains $_.Left.VariablePath.UserPath } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$GantryIp = "192.168.1.116"; $HeadIp = "192.168.2.116"; $ZmcIp = "192.168.0.11"
$controllerConnected = $true; $zmcHandle = [IntPtr]1
. ([scriptblock]::Create($defs))
. ([scriptblock]::Create($state))
$script:pendingCtx = $null
# The server's own queue of requests the main loop took (production-cycle plan step 7): the waits take
# from it, so the test starts it empty, as the server does.
$script:readyRest = New-Object System.Collections.ArrayList
$script:busyWhat = "homing"
$script:idleWaitOutcome = "idle"
$script:blowOpen = @{}
$script:zmcSilent = $false
$script:zmcCallTimeoutMs = $null
$script:failFrame = $null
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
# Each call's first send is stamped on the simulated clock. With $script:zmcSilent the ?IDLE polls do not
# answer: each returns after the timeout the server asked for (Zmc-Exec's 1000 ms, or the wait's 100 ms)
# with no answer, as a ZMC that has stopped answering would.
function Zmc-Exec([string]$c) {
    [void]$script:sent.Add("ZMC:" + $c)
    if (-not $script:frameAt.ContainsKey("ZMC:" + $c)) { $script:frameAt["ZMC:" + $c] = [double]$clock.Elapsed.TotalMilliseconds }
    if ($c -eq "RAPIDSTOP(2)") { $script:axisIdle = $true; return "" }
    if ($c -match '^\?IDLE\((\d)\)$') {
        $script:idleCalls++
        if ($null -ne $script:onIdle) { & $script:onIdle $script:idleCalls }
        if ($script:zmcSilent) {
            $ms = 1000
            if ($null -ne $script:zmcCallTimeoutMs) { $ms = [int]$script:zmcCallTimeoutMs }
            Start-Sleep -Milliseconds $ms
            return ""
        }
        return $(if ($script:axisIdle) { "-1" } else { "0" })
    }
    return ""
}
function Send-Head-Udp([string]$c) {
    [void]$script:sent.Add("HEAD:" + $c)
    if (-not $script:frameAt.ContainsKey("HEAD:" + $c)) { $script:frameAt["HEAD:" + $c] = [double]$clock.Elapsed.TotalMilliseconds }
    if ($c -eq "0015k" -and $null -ne $script:onBlowOpen) { & $script:onBlowOpen }
    # A frame named by $script:failFrame does not leave this PC (its send fails).
    if ($null -ne $script:failFrame -and $c -eq $script:failFrame) { return $false }
    return $true
}
function Send-Gantry-Udp([string]$c) {
    [void]$script:sent.Add("GANTRY:" + $c)
    if (-not $script:frameAt.ContainsKey("GANTRY:" + $c)) { $script:frameAt["GANTRY:" + $c] = [double]$clock.Elapsed.TotalMilliseconds }
    # The bottom camera's light (10190q) is sent after its check before the light and before the nozzle's Z move:
    # a hook here puts a STOP between that check and the Z move. ⚠ Standing residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a head Z lift unproven.
    if ($c -eq "10190q" -and $null -ne $script:onLightOn) { & $script:onLightOn }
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
# Move-NozzleZ asks the head board's link itself (Get-HeadBoardProblem), not through Test-HeadReachable, so that
# link check is stood in for too: nothing here probes a network port or pings a board. ⚠ Standing residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a head Z lift unproven.
function Get-HeadBoardProblem { return "" }
# The journal is not open in this test. Its writer is a recorder, so a case can read what the server wrote and the
# route and request number it wrote under.
$script:journalRecs = New-Object System.Collections.ArrayList
function Write-Journal([string]$kind, [string]$msg = "", $data = $null, [string]$subj = "") {
    [void]$script:journalRecs.Add([pscustomobject]@{ kind = $kind; msg = $msg; route = [string]$script:journalRoute; req = $script:journalReq; data = $data })
}
# The listener's take, with one injected failure: when $script:failTakeOnce is set, the take raises an error and
# takes nothing, as a listener that failed would. Otherwise the server's own take runs. ⚠ Standing residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a head Z lift unproven.
$script:realTakeOne = ${function:Take-OneCompletedRequest}
$script:failTakeOnce = $false
# $script:failTakeRemaining takes fail in a row, one per check, and $script:repeatFailures counts them: the journal must hold
# one record for each. ⚠ Standing residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a head Z lift unproven.
$script:failTakeRemaining = 0
$script:repeatFailures = 0
function Take-OneCompletedRequest {
    if ($script:failTakeOnce) { $script:failTakeOnce = $false; throw "injected listener failure in the take" }
    if ($script:failTakeRemaining -gt 0) { $script:failTakeRemaining--; $script:repeatFailures++; throw "injected listener failure in the take (repeated)" }
    return (& $script:realTakeOne)
}
# Wait-GantryServingStop, with a hook run once the wait has ended idle: every check of that leg has run and found no
# STOP, so a STOP the hook posts arrives after the leg's last check and only the check the caller makes next can serve it. ⚠ Standing residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a head Z lift unproven.
$script:realWaitGantry = ${function:Wait-GantryServingStop}
$script:afterWait = $null
$script:afterWaitWhat = ""
function Wait-GantryServingStop([int]$timeoutMs, [string]$busy, [string]$what) {
    $r = & $script:realWaitGantry $timeoutMs $busy $what
    if ($null -ne $script:afterWait -and $what -eq $script:afterWaitWhat -and $r -eq "") {
        $hook = $script:afterWait
        $script:afterWait = $null
        & $hook
    }
    return $r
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
# A task's status code and text as they are (a refusal's body is plain text, not JSON), or $null when none came in 5 s.
function Read-Reply($task) {
    if (-not $task.Wait(5000)) { return $null }
    try { $r = $task.Result; return @{ code = [int]$r.StatusCode; text = [string]$r.Content.ReadAsStringAsync().Result } } catch { return $null }
}
# Posts a request, then returns once the listener holds it, so that the next check takes it and not a request still
# on its way. Used by the hooks that post a STOP inside a wait or a handler. ⚠ Standing residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a head Z lift unproven.
function Post-And-Await([string]$path) {
    $task = Post-Async $path
    if ($null -eq $script:pendingCtx) { $script:pendingCtx = $listener.BeginGetContext($null, $null) }
    [void]$script:pendingCtx.AsyncWaitHandle.WaitOne(2000)
    return $task
}
# A request with an Origin, or a Sec-Fetch-Site, of the kind a browser sends from another site. Post-Async cannot set them.
function Post-Foreign([string]$path, [string]$origin, [string]$fetchSite) {
    $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, ("http://localhost:18742" + $path))
    if ($origin) { [void]$req.Headers.TryAddWithoutValidation("Origin", $origin) }
    if ($fetchSite) { [void]$req.Headers.TryAddWithoutValidation("Sec-Fetch-Site", $fetchSite) }
    return $client.SendAsync($req)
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
# A request that arrived and that no case served is a failure of the case before it: it is reported as a FAIL, and
# answered 503, so the next case starts clean. Called at the start of each case and before the summary. ⚠ Standing residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a head Z lift unproven.
function Take-Unserved {
    if ($null -ne $script:pendingCtx -and $script:pendingCtx.IsCompleted) {
        $leftover = $script:pendingCtx
        $script:pendingCtx = $null
        $lctx = $listener.EndGetContext($leftover)
        try { $lctx.Response.StatusCode = 503; $lctx.Response.Close() } catch { }
        "FAIL a request was left unserved by the case before: " + $lctx.Request.HttpMethod + " " + $lctx.Request.Url.AbsolutePath
        $script:fails++
    }
}
function Reset-Case {
    Take-Unserved
    $script:sent.Clear(); $script:frameAt.Clear()
    $script:axisIdle = $false; $script:idleCalls = 0
    $script:onIdle = $null; $script:onBlowOpen = $null; $script:onLightOn = $null
    $script:afterWait = $null; $script:afterWaitWhat = ""; $script:failTakeOnce = $false
    $script:failTakeRemaining = 0; $script:repeatFailures = 0; $script:journalRecs.Clear()
    $script:zmcSilent = $false; $script:failFrame = $null
    $script:statusTask = $null; $script:jogTask = $null; $script:stopTask = $null
    $machineState.armed = $true; $machineState.gantry_enabled = $true; $machineState.datum_set = $true
    $machineState.homing_active = $false
    $machineState.last = ""
    $script:busyWhat = "homing"
    $script:blowOpen = @{}
}
# Index of the first entry that is exactly $s, or -1.
function Index-Of([string]$s) { return [array]::IndexOf(@($script:sent), $s) }
# The entries sent from index $from on.
function Sent-From([int]$from) { return @($script:sent | Select-Object -Skip ([Math]::Max(0, $from))) }
# How many entries start with $prefix.
function Count-Prefix([string]$prefix) { return @($script:sent | Where-Object { $_ -like ($prefix + "*") }).Count }
# How many MOVEs were sent from entry $from on: a move after a STOP is a move the STOP did not stop.
function Count-MovesFrom([int]$from) {
    $n = 0
    for ($i = [Math]::Max(0, $from); $i -lt $script:sent.Count; $i++) { if ($script:sent[$i] -like "ZMC:MOVE(*") { $n++ } }
    return $n
}
# The entries a STOP sends itself: the boards' stop frames (106r to the head board; 101n, 102n and 106r to the gantry
# board), the closing frame 00<n+12>q of each open blow, RAPIDSTOP(2) and WDOG=0. A wait's own poll may make a read-only
# status query (?IDLE) after the press, because it reads each axis in turn; a query moves nothing, so it is not work.
# ⚠ Standing residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a head Z lift unproven.
$script:stopOwnFrame = '^(HEAD:106r|HEAD:00(1[3-9]|2[0-4])q|GANTRY:(101n|102n|106r)|ZMC:RAPIDSTOP\(2\)|ZMC:WDOG=0)$'
$script:readOnlyQuery = '^ZMC:\?'
# The entries sent from $from on that are not the STOP's own or a read-only query: a move, a light, a Z step or any other
# command the STOP was meant to stop. The check is empty when the STOP ended the work. ⚠ Standing residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a head Z lift unproven.
function Work-After-Stop([int]$from) {
    return @(Sent-From $from | Where-Object { ($_ -notmatch $script:stopOwnFrame) -and ($_ -notmatch $script:readOnlyQuery) })
}
# The entries of a Work-After-Stop list, for a check's name.
function Work-Text($list) { if (@($list).Count -eq 0) { return "none" } return (@($list) -join ", ") }
# The stop.software records the case wrote: one per STOP, with the via and path the journal row names for a STOP served in a
# wait (docs/JOURNAL.md, stop.software; test_event_log.ps1 pins the same for the homing watch). ⚠ Standing residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a head Z lift unproven.
function Check-StopJournal([string]$name) {
    $sr = @($script:journalRecs | Where-Object { $_.kind -eq "stop.software" })
    $ok = ($sr.Count -eq 1 -and [string]$sr[0].data.via -eq "homing_watch_stop" -and [string]$sr[0].data.path -eq "/api/stop")
    Report-Check $ok ($name + ": the STOP is journalled once as stop.software, via homing_watch_stop, path /api/stop")
}
# The time from the press to the first of the boards' stop frames, on the simulated clock, or $null when none left.
function First-Frame-Ms {
    $best = $null
    foreach ($k in "HEAD:106r", "GANTRY:101n", "GANTRY:102n", "GANTRY:106r") {
        if ($script:frameAt.ContainsKey($k)) { $v = $script:frameAt[$k] - $script:stopPostedAt; if ($null -eq $best -or $v -lt $best) { $best = $v } }
    }
    return $best
}
# A time for a message: the milliseconds after the press, or 'none sent' when the frame did not go out.
function Ms-Text($v) { if ($null -eq $v) { return 'none sent' } return ([string][Math]::Round([double]$v, 1) + ' ms') }
# The time from the press to RAPIDSTOP(2), or $null when it was not sent.
function Rapid-Ms {
    if ($script:frameAt.ContainsKey("ZMC:RAPIDSTOP(2)")) { return ($script:frameAt["ZMC:RAPIDSTOP(2)"] - $script:stopPostedAt) }
    return $null
}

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
# The stop core's order after the press: RAPIDSTOP(2), then WDOG=0 (Disable-Drives). Checked by position in the sent list, not by the clock.
function Check-RapidThenWdog([string]$name) {
    $r = Index-Of "ZMC:RAPIDSTOP(2)"
    $w = Index-Of "ZMC:WDOG=0"
    Report-Check ($r -ge [int]$script:stopFrom -and $w -gt $r) ($name + ": RAPIDSTOP(2) is sent after the press, and WDOG=0 after it")
}
# The 300 ms between RAPIDSTOP(2) and WDOG=0 is a Start-Sleep in Disable-Drives. It is checked once, in the source: exactly one
# Start-Sleep of 300 ms, sitting between the two sends. No clock is read.
$ddAst = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Disable-Drives' }, $true) | Select-Object -First 1
$ddSleeps = @()
$ddSleepMs = $null
$ddRapidAt = -1; $ddSleepAt = -1; $ddWdogAt = -1
if ($null -ne $ddAst) {
    $ddText = [string]$ddAst.Extent.Text
    $ddRapidAt = $ddText.IndexOf('Zmc-Exec "RAPIDSTOP(2)"')
    $ddWdogAt = $ddText.IndexOf('Zmc-Exec "WDOG=0"')
    $ddSleeps = @($ddAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Start-Sleep' }, $true))
    if ($ddSleeps.Count -eq 1) {
        $els = @($ddSleeps[0].CommandElements)
        for ($i = 0; $i -lt $els.Count - 1; $i++) {
            if ($els[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and $els[$i].ParameterName -eq 'Milliseconds') { $ddSleepMs = $els[$i + 1].Value }
        }
        $ddSleepAt = $ddSleeps[0].Extent.StartOffset - $ddAst.Extent.StartOffset
    }
}
Report-Check ($ddSleeps.Count -eq 1 -and $ddSleepMs -eq 300 -and $ddRapidAt -ge 0 -and $ddSleepAt -gt $ddRapidAt -and $ddWdogAt -gt $ddSleepAt) "the stop core (Disable-Drives) has one Start-Sleep of 300 ms between RAPIDSTOP(2) and WDOG=0, read from its source"

# S3 (2026-11-11), harness only, no limit changed: every timed case below measures wall-clock time against 200 ms, and this script holds the parsed syntax tree of the whole
# server (hundreds of thousands of objects, freshly allocated). The first .NET garbage collection after that parse promotes them and takes about 100 ms; where it falls
# depends on how much was allocated before (and on the machine and the tree: it was once seen not to fall there in a copy of the tree; re-measured in review on 2026-11-11 with the next line removed, RAPIDSTOP(2) read 212.4, 225.8 and 226 ms in 3 of 3 runs in this tree), so it fell between the stop's last board frame and RAPIDSTOP(2) in "park X, ZMC silent on ?IDLE" (about 200 to 220 ms against
# the limit) once a read-only route was added to webui-server.ps1, and not before (a 512 MB first-generation budget removed it; a collection here removes it). The
# collection is paid for once, here, before the first timed case, so a case measures the server and not when the harness's own garbage is collected. It is a harness
# fix, not a measurement of the machine: a pause of that size in the real server's stop path is possible in principle and nothing measures it there. The standing
# residuals are unchanged: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; no EDM; no guard
# interlock; no controller- or drive-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.
[GC]::Collect(); [GC]::WaitForPendingFinalizers(); [GC]::Collect()

# ------------------------------------- park X -------------------------------------
# Y is off its park position too, so that a Y move would follow the X move if the STOP did not stop it.
Reset-Case
$machineState.x = $gantryCfg.park_x_mm + 10
$machineState.y = $gantryCfg.park_y_mm + 10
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
$firstFrameMs = First-Frame-Ms
Report-Check ($null -ne $statusBody -and -not $statusBody.error -and $statusBody.armed -eq $true) "park X: /api/status is answered during the park, and it is not a stop"
Report-Check ($null -ne $jogBody -and [string]$jogBody.error -like "Busy: the gantry is parking. Only STOP is served until it finishes.*") "park X: /api/jog during the park is refused with the parking busy text"
Report-Check ($null -ne $stopBody -and [string]$stopBody.last -like "SOFTWARE STOP*" -and $stopBody.armed -eq $false) "park X: STOP during the park is answered, and disarms"
Report-Check ($null -ne $parkBody -and $parkBody.armed -eq $false -and [string]$parkBody.last -like "SOFTWARE STOP*") "park X: the park request ends with the stop's state, not 'Parked at'"
Test-BoardsThenZmc "park X: STOP"
Check-RapidThenWdog "park X: STOP"
Check-StopJournal "park X"
Report-Check ((Count-Prefix "ZMC:MOVE(") -eq 1 -and (Count-MovesFrom $script:stopFrom) -eq 0) "park X: one MOVE was sent (X), and no later axis (Y) moved after the STOP"
Report-Check ($null -ne $firstFrameMs -and $firstFrameMs -lt 200) ("park X: the first board stop frame left " + [Math]::Round([double]$firstFrameMs, 1) + " ms after the press (limit 200 ms)")
Report-Check ($null -ne (Rapid-Ms) -and (Rapid-Ms) -lt 200) ("park X: RAPIDSTOP(2) went out " + [Math]::Round([double](Rapid-Ms), 1) + " ms after the press (limit 200 ms)")
"  park X: the STOP was answered " + [Math]::Round($answeredMs, 0) + " ms after the press (the stop's own WDOG=0 wait is in this figure; see the header)"
Report-Check ($answeredMs -lt 1500) "park X: the STOP is answered within 1.5 s of the press"
Report-Check ((Work-After-Stop $script:stopFrom).Count -eq 0) ("park X: nothing but the stop's own frames is sent after the STOP (sent after it: " + (Work-Text (Work-After-Stop $script:stopFrom)) + ")")

# ------------------------------------- park X, the ZMC does not answer ?IDLE -------------------------------------
# The first poll is the only one, and the STOP is posted as it starts. Each poll returns after the
# 100 ms the wait asks for, so the STOP is read at the first check after that poll.
Reset-Case
$script:zmcSilent = $true
$machineState.x = $gantryCfg.park_x_mm + 10
$machineState.y = $gantryCfg.park_y_mm + 10
$parkTask = Post-Async "/api/park"
Serve-Next
$script:onIdle = {
    param($n)
    if ($n -eq 1) { $script:stopPostedAt = [double]$clock.Elapsed.TotalMilliseconds; $script:stopFrom = $script:sent.Count; $script:stopTask = Post-Async "/api/stop" }
}
. ([scriptblock]::Create((Get-HandlerBody "/api/park")))
$script:onIdle = $null
$script:zmcSilent = $false
$parkBody = Read-Answer $parkTask
$stopBody = Read-Answer $script:stopTask
$firstFrameMs = First-Frame-Ms
Report-Check ($null -ne $stopBody -and [string]$stopBody.last -like "SOFTWARE STOP*") "park X, ZMC silent on ?IDLE: the STOP is answered"
Test-BoardsThenZmc "park X, ZMC silent on ?IDLE: STOP"
Check-RapidThenWdog "park X, ZMC silent on ?IDLE: STOP"
Report-Check ($null -ne $firstFrameMs -and $firstFrameMs -lt 200) ("park X, ZMC silent on ?IDLE: the first board stop frame left " + [Math]::Round([double]$firstFrameMs, 1) + " ms after the press (limit 200 ms)")
Report-Check ((Work-After-Stop $script:stopFrom).Count -eq 0) ("park X, ZMC silent on ?IDLE: nothing but the stop's own frames is sent after the STOP (sent after it: " + (Work-Text (Work-After-Stop $script:stopFrom)) + ")")
Check-StopJournal "park X, ZMC silent on ?IDLE"
Report-Check ($null -ne (Rapid-Ms) -and (Rapid-Ms) -lt 200) ("park X, ZMC silent on ?IDLE: RAPIDSTOP(2): " + (Ms-Text (Rapid-Ms)) + " after the press (limit 200 ms)")
$silentAnsweredMs = [double]$clock.Elapsed.TotalMilliseconds - $script:stopPostedAt
Report-Check ($silentAnsweredMs -lt 1500) ("park X, ZMC silent on ?IDLE: the STOP was answered " + [Math]::Round($silentAnsweredMs, 0) + " ms after the press (limit 1.5 s)")

# ------------------------------------- park X, STOP as the axes are seen idle -------------------------------------
# The STOP arrives during the poll that finds both axes idle. That poll returns idle, so the wait's own
# check after it must serve the STOP before the park moves Y (production-cycle plan step 7, review).
Reset-Case
$machineState.x = $gantryCfg.park_x_mm + 10
$machineState.y = $gantryCfg.park_y_mm + 10
$parkTask = Post-Async "/api/park"
Serve-Next
$script:onIdle = {
    param($n)
    if ($n -eq 2) {
        $script:axisIdle = $true
        $script:stopPostedAt = [double]$clock.Elapsed.TotalMilliseconds; $script:stopFrom = $script:sent.Count
        $script:stopTask = Post-Async "/api/stop"
        Start-Sleep -Milliseconds 40
    }
}
. ([scriptblock]::Create((Get-HandlerBody "/api/park")))
$script:onIdle = $null
$parkBody = Read-Answer $parkTask
$stopBody = Read-Answer $script:stopTask
Report-Check ($null -ne $stopBody -and [string]$stopBody.last -like "SOFTWARE STOP*") "park X, STOP as the axes are seen idle: the STOP is answered"
# The second axis is polled once more after the STOP was posted, so the check is by position: every
# board frame and RAPIDSTOP(2) went out after the press, and RAPIDSTOP(2) after the boards' frames.
$boardAt = @("HEAD:106r", "GANTRY:101n", "GANTRY:102n", "GANTRY:106r") | ForEach-Object { Index-Of $_ }
$rapidAt = Index-Of "ZMC:RAPIDSTOP(2)"
Report-Check ((@($boardAt | Where-Object { $_ -lt $script:stopFrom }).Count -eq 0) -and $rapidAt -gt (($boardAt | Measure-Object -Maximum).Maximum) -and $rapidAt -ge $script:stopFrom) "park X, STOP as the axes are seen idle: the boards' stop frames, then RAPIDSTOP(2), all after the press"
Report-Check ((Count-Prefix "ZMC:MOVE(") -eq 1 -and (Count-MovesFrom $script:stopFrom) -eq 0) "park X, STOP as the axes are seen idle: the Y move is not sent"
Report-Check ((Work-After-Stop $script:stopFrom).Count -eq 0) ("park X, STOP as the axes are seen idle: nothing but the stop's own frames is sent after the STOP (sent after it: " + (Work-Text (Work-After-Stop $script:stopFrom)) + ")")
Check-RapidThenWdog "park X, STOP as the axes are seen idle: STOP"
Check-StopJournal "park X, STOP as the axes are seen idle"
$idleFirstFrameMs = First-Frame-Ms
$idleAnsweredMs = [double]$clock.Elapsed.TotalMilliseconds - $script:stopPostedAt
Report-Check ($null -ne $idleFirstFrameMs -and $idleFirstFrameMs -lt 200) ("park X, STOP as the axes are seen idle: the first board stop frame: " + (Ms-Text $idleFirstFrameMs) + " after the press (limit 200 ms)")
Report-Check ($null -ne (Rapid-Ms) -and (Rapid-Ms) -lt 200) ("park X, STOP as the axes are seen idle: RAPIDSTOP(2): " + (Ms-Text (Rapid-Ms)) + " after the press (limit 200 ms)")
Report-Check ($idleAnsweredMs -lt 1500) ("park X, STOP as the axes are seen idle: the STOP was answered " + [Math]::Round($idleAnsweredMs, 0) + " ms after the press (limit 1.5 s)")

# ------------------------------------- park X, cross-origin requests during the wait -------------------------------------
# A cross-origin /api/stop, and a request marked cross-site, are refused when they are taken, while the park waits: each
# is answered 403 and not served, so no frame and no MOVE follows them, and the park goes on to its own end. ⚠ Not a
# safety function. Standing residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a head Z lift unproven.
Reset-Case
$machineState.x = $gantryCfg.park_x_mm + 10
$machineState.y = $gantryCfg.park_y_mm
$parkTask = Post-Async "/api/park"
Serve-Next
$script:onIdle = {
    param($n)
    if ($n -eq 3) {
        $script:foreignFrom = $script:sent.Count
        $script:foreignStopTask = Post-Foreign "/api/stop" "http://evil.example" ""
        $script:foreignJogTask = Post-Foreign "/api/jog?axis=x&mm=5" "" "cross-site"
        Start-Sleep -Milliseconds 100
    }
    # Set after both foreign requests have been taken (one per check), so the wait ends after them.
    if ($n -eq 6) { $script:axisIdle = $true }
}
. ([scriptblock]::Create((Get-HandlerBody "/api/park")))
$script:onIdle = $null
$parkBody = Read-Answer $parkTask
$foreignStop = Read-Reply $script:foreignStopTask
$foreignJog = Read-Reply $script:foreignJogTask
$afterForeign = Sent-From $script:foreignFrom
Report-Check ($null -ne $foreignStop -and $foreignStop.code -eq 403 -and $foreignStop.text -eq "Forbidden: cross-origin request") "park X, cross-origin /api/stop during the park: answered 403, and not served"
Report-Check ($null -ne $foreignJog -and $foreignJog.code -eq 403 -and $foreignJog.text -eq "Forbidden: cross-origin request") "park X, a request marked Sec-Fetch-Site cross-site during the park: answered 403, and not served"
Report-Check ((@($afterForeign | Where-Object { $_ -notlike "ZMC:?IDLE(*" }).Count) -eq 0) "park X, the two foreign requests: no frame, no MOVE and no RAPIDSTOP(2) was sent after them"
Report-Check ($null -ne $parkBody -and [string]$parkBody.last -like "Parked at*" -and $parkBody.armed -eq $true) "park X, the two foreign requests: the park goes on and ends Parked at, still armed"

# ------------------------------------- park X, STOP between the X leg and the Y leg -------------------------------------
# The X wait has seen both axes idle and found no STOP, so the STOP arrives after its last check. Only the check before the
# Y leg can serve it: no Y MOVE may follow the STOP. ⚠ Not a safety function. Standing residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a head Z lift unproven.
Reset-Case
$machineState.x = $gantryCfg.park_x_mm + 10
$machineState.y = $gantryCfg.park_y_mm + 10
$parkTask = Post-Async "/api/park"
Serve-Next
$script:onIdle = { param($n) if ($n -eq 2) { $script:axisIdle = $true } }
$script:afterWaitWhat = "park X"
$script:afterWait = {
    $script:stopPostedAt = [double]$clock.Elapsed.TotalMilliseconds; $script:stopFrom = $script:sent.Count
    $script:stopTask = Post-And-Await "/api/stop"
}
. ([scriptblock]::Create((Get-HandlerBody "/api/park")))
$betweenAnsweredMs = [double]$clock.Elapsed.TotalMilliseconds - $script:stopPostedAt
$script:onIdle = $null; $script:afterWait = $null
$parkBody = Read-Answer $parkTask
$stopBody = Read-Answer $script:stopTask
Report-Check ($null -ne $stopBody -and [string]$stopBody.last -like "SOFTWARE STOP*") "park X, STOP between the legs: the STOP is answered with the stop's state"
Test-BoardsThenZmc "park X, STOP between the legs: STOP"
Check-RapidThenWdog "park X, STOP between the legs: STOP"
Check-StopJournal "park X, STOP between the legs"
Report-Check ((Count-Prefix "ZMC:MOVE(") -eq 1 -and (Count-MovesFrom $script:stopFrom) -eq 0) "park X, STOP between the legs: one MOVE was sent (X), and no Y move follows the STOP"
Report-Check ((Work-After-Stop $script:stopFrom).Count -eq 0) ("park X, STOP between the legs: nothing but the stop's own frames is sent after the STOP, no light, Z or Y step (sent after it: " + (Work-Text (Work-After-Stop $script:stopFrom)) + ")")
Report-Check ($null -ne $parkBody -and $parkBody.armed -eq $false -and [string]$parkBody.last -like "SOFTWARE STOP*") "park X, STOP between the legs: the park ends with the stop's state, not 'Parked at'"
$betweenFirstFrameMs = First-Frame-Ms
Report-Check ($null -ne $betweenFirstFrameMs -and $betweenFirstFrameMs -lt 200) ("park X, STOP between the legs: the first board stop frame: " + (Ms-Text $betweenFirstFrameMs) + " after the press (limit 200 ms)")
Report-Check ($null -ne (Rapid-Ms) -and (Rapid-Ms) -lt 200) ("park X, STOP between the legs: RAPIDSTOP(2): " + (Ms-Text (Rapid-Ms)) + " after the press (limit 200 ms)")
Report-Check ($betweenAnsweredMs -lt 1500) ("park X, STOP between the legs: the STOP was answered " + [Math]::Round($betweenAnsweredMs, 0) + " ms after the press (limit 1.5 s)")

# ------------------------------------- park X, a listener failure in the take -------------------------------------
# The take of a request the listener has completed fails once, during the park's wait, with nothing taken. That is the
# listener's failure: it is recorded as route listener with request number 0, and the park goes on to its own end, with no
# record charged to the park. ⚠ Not a safety function. Standing residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a head Z lift unproven.
Reset-Case
$script:journalRecs.Clear()
$machineState.x = $gantryCfg.park_x_mm + 10
$machineState.y = $gantryCfg.park_y_mm
$parkTask = Post-Async "/api/park"
Serve-Next
$script:journalRoute = "/api/park"
$script:journalSync = @{}
$script:onIdle = {
    param($n)
    if ($n -eq 2) { $script:failTakeOnce = $true }
    if ($n -eq 4) { $script:axisIdle = $true }
}
$handlerThrew = $null
# A failure that reaches the request is answered and recorded as the main loop's catch records it: under the park's route.
try { . ([scriptblock]::Create((Get-HandlerBody "/api/park"))) } catch { $handlerThrew = [string]$_; Write-JournalException $_ ([string]$script:journalRoute) "POST" }
$script:onIdle = $null
$script:journalSync = $null
$script:journalRoute = ""
$parkBody = Read-Answer $parkTask
$listenerRecs = @($script:journalRecs | Where-Object { $_.kind -eq "server.exception" -and $_.route -eq "listener" -and [long]$_.req -eq 0 })
$parkRecs = @($script:journalRecs | Where-Object { $_.kind -eq "server.exception" -and $_.route -eq "/api/park" })
Report-Check ($null -eq $handlerThrew) "park X, a listener failure in the take: the failure does not reach the park"
Report-Check ($listenerRecs.Count -eq 1 -and [string]$listenerRecs[0].msg -like "*injected listener failure*") "park X, a listener failure in the take: recorded as route listener, request 0"
Report-Check ($parkRecs.Count -eq 0) "park X, a listener failure in the take: no record is charged to the park's route"
Report-Check ($null -ne $parkBody -and [string]$parkBody.last -like "Parked at*") "park X, a listener failure in the take: the park goes on and ends Parked at"
Report-Check ((Count-Prefix "ZMC:RAPIDSTOP") -eq 0) "park X, a listener failure in the take: no stop was sent"

# ------------------------------------- park X, the listener keeps failing -------------------------------------
# The take fails in four checks running. Each failed take is recorded as route listener with request number 0, so the journal
# holds one record per failed check (no rate gate), and the park still ends at its own answer. This is the volume that
# docs/SAFETY-RESIDUALS.md states for a listener that keeps failing during a wait. ⚠ Not a safety function. Standing residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a head Z lift unproven.
Reset-Case
$machineState.x = $gantryCfg.park_x_mm + 10
$machineState.y = $gantryCfg.park_y_mm
$parkTask = Post-Async "/api/park"
Serve-Next
$script:journalRoute = "/api/park"
# The journal is open here, as the listener case above opens it: Write-JournalException records nothing without it.
$script:journalSync = @{}
$script:onIdle = {
    param($n)
    if ($n -eq 2) { $script:failTakeRemaining = 4 }
    if ($script:repeatFailures -ge 4) { $script:axisIdle = $true }
}
$handlerThrew = $null
try { . ([scriptblock]::Create((Get-HandlerBody "/api/park"))) } catch { $handlerThrew = [string]$_; Write-JournalException $_ ([string]$script:journalRoute) "POST" }
$script:onIdle = $null
$script:journalSync = $null
$script:journalRoute = ""
$parkBody = Read-Answer $parkTask
$keepRecs = @($script:journalRecs | Where-Object { $_.kind -eq "server.exception" -and $_.route -eq "listener" -and [long]$_.req -eq 0 })
Report-Check ($null -eq $handlerThrew) "park X, the listener fails in four checks running: the failures do not reach the park"
Report-Check ($script:repeatFailures -eq 4 -and $keepRecs.Count -eq 4) ("park X, the listener fails in four checks running: one listener record per failed check (" + $keepRecs.Count + " records for " + $script:repeatFailures + " failures)")
Report-Check ($null -ne $parkBody -and [string]$parkBody.last -like "Parked at*" -and $script:failTakeRemaining -eq 0) "park X, the listener fails in four checks running: the park goes on and ends Parked at"

# ------------------------------------- park X, the listener fails in every check until the park's own limit -------------------------------------
# No request can be taken while the take fails, and the axis never goes idle, so the park must run out its own 30 s limit. That
# limit enters the safe state with cause move_timeout, and the park answers with it. This case takes 30 s of real time, and its
# client waits 120 s for the answer, since the answer comes after the limit. ⚠ Not a safety function. Standing residuals: the E-stop
# is single-channel and needs a person; no EDM; no guard interlock; no controller-enforced travel limit; racking undetected; the
# vendor boards acknowledge nothing; the effect of 106r on a head Z lift unproven.
Reset-Case
$machineState.x = $gantryCfg.park_x_mm + 10
$machineState.y = $gantryCfg.park_y_mm
$longClient = New-Object System.Net.Http.HttpClient
$longClient.Timeout = [TimeSpan]::FromSeconds(120)
$parkTask = $longClient.PostAsync("http://localhost:18742/api/park", $null)
Serve-Next
$script:failTakeRemaining = 1000000
$script:journalRoute = "/api/park"
$script:journalSync = @{}
$sw = [System.Diagnostics.Stopwatch]::StartNew()
. ([scriptblock]::Create((Get-HandlerBody "/api/park")))
$parkLimitMs = [double]$sw.Elapsed.TotalMilliseconds
$script:failTakeRemaining = 0
$script:journalSync = $null
$script:journalRoute = ""
$parkBody = Read-Answer $parkTask
$parkLimitRecs = @($script:journalRecs | Where-Object { $_.kind -eq "safe_state" -and [string]$_.data.cause -eq "move_timeout" })
$parkFailRecs = @($script:journalRecs | Where-Object { $_.kind -eq "server.exception" -and $_.route -eq "listener" -and [long]$_.req -eq 0 })
Report-Check ($parkLimitMs -ge 30000) "park X, the listener fails in every check: the park does not end before its own 30 s limit"
"INFO park X, the listener fails in every check: the park ended after " + [Math]::Round($parkLimitMs, 0) + " ms (not asserted above its 30 s lower bound)"
Report-Check ($null -ne $parkBody -and [string]$parkBody.last -eq "SAFE STATE: Park: X did not arrive within 30 s" -and $parkBody.armed -eq $false) "park X, the listener fails in every check: the park answers with the safe state its own limit entered"
Report-Check ($parkLimitRecs.Count -eq 1 -and [string]$parkLimitRecs[0].msg -eq "Park: X did not arrive within 30 s") "park X, the listener fails in every check: that safe state is recorded once, with cause move_timeout"
Report-Check ($script:repeatFailures -gt 0 -and $parkFailRecs.Count -eq $script:repeatFailures) ("park X, the listener fails in every check: one listener record per failed check (" + $parkFailRecs.Count + " records for " + $script:repeatFailures + " failures)")
Report-Check ((Index-Of "ZMC:RAPIDSTOP(2)") -ge 0 -and (Count-Prefix "ZMC:MOVE(") -eq 1) "park X, the listener fails in every check: the limit's safe state sends RAPIDSTOP(2), and the X move is the only move"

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
Check-RapidThenWdog "park Y: STOP"
Report-Check ((Count-Prefix "ZMC:MOVE(") -eq 1) "park Y: one MOVE was sent (Y), none for X"
Report-Check ((Work-After-Stop $script:stopFrom).Count -eq 0) ("park Y: nothing but the stop's own frames is sent after the STOP (sent after it: " + (Work-Text (Work-After-Stop $script:stopFrom)) + ")")
Check-StopJournal "park Y"
$firstFrameMs = First-Frame-Ms
Report-Check ($null -ne $firstFrameMs -and $firstFrameMs -lt 200) ("park Y: the first board stop frame left " + [Math]::Round([double]$firstFrameMs, 1) + " ms after the press (limit 200 ms)")
Report-Check ($null -ne (Rapid-Ms) -and (Rapid-Ms) -lt 200) ("park Y: RAPIDSTOP(2) went out " + [Math]::Round([double](Rapid-Ms), 1) + " ms after the press (limit 200 ms)")
Report-Check ($null -ne $stopBody -and ([double]$clock.Elapsed.TotalMilliseconds - $script:stopPostedAt) -lt 1500) "park Y: the STOP is answered within 1.5 s of the press"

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
$camAnsweredMs = [double]$clock.Elapsed.TotalMilliseconds - $script:stopPostedAt
$script:onIdle = $null
$camBody = Read-Answer $camTask
$stopBody = Read-Answer $script:stopTask
"  bottom camera: the STOP was answered " + [Math]::Round($camAnsweredMs, 0) + " ms after the press (the stop's own WDOG=0 wait is in this figure; see the header)"
Report-Check ($camAnsweredMs -lt 1500) "bottom camera: the STOP is answered within 1.5 s of the press"
Report-Check ($null -ne $stopBody -and [string]$stopBody.last -like "SOFTWARE STOP*") "bottom camera: STOP during the move is answered with the stop's state"
Test-BoardsThenZmc "bottom camera: STOP"
Check-RapidThenWdog "bottom camera: STOP"
Report-Check ((Index-Of "GANTRY:10190q") -lt 0 -and $null -ne $camBody -and [string]$camBody.last -like "SOFTWARE STOP*") "bottom camera: the STOP ends the move before the light is turned on"
Report-Check ((Work-After-Stop $script:stopFrom).Count -eq 0) ("bottom camera: nothing but the stop's own frames is sent after the STOP (sent after it: " + (Work-Text (Work-After-Stop $script:stopFrom)) + ")")
Check-StopJournal "bottom camera"
$firstFrameMs = First-Frame-Ms
Report-Check ($null -ne $firstFrameMs -and $firstFrameMs -lt 200) ("bottom camera: the first board stop frame left " + [Math]::Round([double]$firstFrameMs, 1) + " ms after the press (limit 200 ms)")
Report-Check ($null -ne (Rapid-Ms) -and (Rapid-Ms) -lt 200) ("bottom camera: RAPIDSTOP(2) went out " + [Math]::Round([double](Rapid-Ms), 1) + " ms after the press (limit 200 ms)")

# ------------------------------------- bottom camera, STOP between the move and the light -------------------------------------
# The move's wait has seen the axes idle and found no STOP, so the STOP arrives after its last check. Only the check before the
# light can serve it: the light (10190q) must not be turned on after the STOP. ⚠ Not a safety function. Standing residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a head Z lift unproven.
# A delay before that check changes no frame and no order, so the order checks do not see it; the first-frame limit below does, since a scratch copy with a 400 ms sleep placed there failed this case at 403.2 ms against the 200 ms limit (mutant M7, docs/SAFETY-RESIDUALS.md, 2026-10-19 review entry).
Reset-Case
$script:calibData = [pscustomobject]@{
    bottom_camera_center = [pscustomobject]@{ set_by_operator = $true; x_mm = 300.0; y_mm = 200.0 }
    nozzles = [pscustomobject]@{ "1" = [pscustomobject]@{ offset_x_mm = 0.0; offset_y_mm = 0.0; calibrated = $false; focus_z_steps = 0 } }
}
$machineState.x = 280.0
$machineState.y = 200.0
$camTask = Post-Async "/api/calibration/move-to-bottom-cam?nozzle=1"
Serve-Next
$script:onIdle = { param($n) if ($n -eq 2) { $script:axisIdle = $true } }
$script:afterWaitWhat = "the move to the bottom camera"
$script:afterWait = {
    $script:stopPostedAt = [double]$clock.Elapsed.TotalMilliseconds; $script:stopFrom = $script:sent.Count
    $script:stopTask = Post-And-Await "/api/stop"
}
. ([scriptblock]::Create((Get-HandlerBody "/api/calibration/move-to-bottom-cam")))
$betweenLightAnsweredMs = [double]$clock.Elapsed.TotalMilliseconds - $script:stopPostedAt
$script:onIdle = $null; $script:afterWait = $null
$camBody = Read-Answer $camTask
$stopBody = Read-Answer $script:stopTask
Report-Check ($null -ne $stopBody -and [string]$stopBody.last -like "SOFTWARE STOP*") "bottom camera, STOP between the move and the light: the STOP is answered with the stop's state"
Test-BoardsThenZmc "bottom camera, STOP between the move and the light: STOP"
Check-RapidThenWdog "bottom camera, STOP between the move and the light: STOP"
Check-StopJournal "bottom camera, STOP between the move and the light"
Report-Check ((Index-Of "GANTRY:10190q") -lt 0) "bottom camera, STOP between the move and the light: the light is not turned on after the STOP"
Report-Check ((Work-After-Stop $script:stopFrom).Count -eq 0) ("bottom camera, STOP between the move and the light: nothing but the stop's own frames is sent after the STOP, no move, light or Z step (sent after it: " + (Work-Text (Work-After-Stop $script:stopFrom)) + ")")
$betweenLightFirstFrameMs = First-Frame-Ms
Report-Check ($null -ne $betweenLightFirstFrameMs -and $betweenLightFirstFrameMs -lt 200) ("bottom camera, STOP between the move and the light: the first board stop frame: " + (Ms-Text $betweenLightFirstFrameMs) + " after the press (limit 200 ms)")
Report-Check ($null -ne (Rapid-Ms) -and (Rapid-Ms) -lt 200) ("bottom camera, STOP between the move and the light: RAPIDSTOP(2): " + (Ms-Text (Rapid-Ms)) + " after the press (limit 200 ms)")
Report-Check ($betweenLightAnsweredMs -lt 1500) ("bottom camera, STOP between the move and the light: the STOP was answered " + [Math]::Round($betweenLightAnsweredMs, 0) + " ms after the press (limit 1.5 s)")

# ------------------------------------- bottom camera, the listener fails in every check until the move's own limit -------------------------------------
# As the park case above, for the move to the bottom camera: no request can be taken and the axes never go idle, so the move must
# run out its own 20 s limit. That limit enters the safe state with cause move_timeout, and no light is turned on. This case takes
# 20 s of real time. ⚠ Not a safety function. Standing residuals: the E-stop is single-channel and needs a person; no EDM; no guard
# interlock; no controller-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a
# head Z lift unproven.
Reset-Case
$script:calibData = [pscustomobject]@{
    bottom_camera_center = [pscustomobject]@{ set_by_operator = $true; x_mm = 300.0; y_mm = 200.0 }
    nozzles = [pscustomobject]@{ "1" = [pscustomobject]@{ offset_x_mm = 0.0; offset_y_mm = 0.0; calibrated = $false; focus_z_steps = 0 } }
}
$machineState.x = 280.0
$machineState.y = 200.0
$camLimitTask = $longClient.PostAsync("http://localhost:18742/api/calibration/move-to-bottom-cam?nozzle=1", $null)
Serve-Next
$script:failTakeRemaining = 1000000
$script:journalRoute = "/api/calibration/move-to-bottom-cam"
$script:journalSync = @{}
$sw = [System.Diagnostics.Stopwatch]::StartNew()
. ([scriptblock]::Create((Get-HandlerBody "/api/calibration/move-to-bottom-cam")))
$camLimitMs = [double]$sw.Elapsed.TotalMilliseconds
$script:failTakeRemaining = 0
$script:journalSync = $null
$script:journalRoute = ""
$camLimitBody = Read-Answer $camLimitTask
$camLimitRecs = @($script:journalRecs | Where-Object { $_.kind -eq "safe_state" -and [string]$_.data.cause -eq "move_timeout" })
$camFailRecs = @($script:journalRecs | Where-Object { $_.kind -eq "server.exception" -and $_.route -eq "listener" -and [long]$_.req -eq 0 })
Report-Check ($camLimitMs -ge 20000) "bottom camera, the listener fails in every check: the move does not end before its own 20 s limit"
"INFO bottom camera, the listener fails in every check: the move ended after " + [Math]::Round($camLimitMs, 0) + " ms (not asserted above its 20 s lower bound)"
Report-Check ($null -ne $camLimitBody -and [string]$camLimitBody.last -eq "SAFE STATE: Gantry did not reach the bottom camera within 20 s" -and $camLimitBody.armed -eq $false) "bottom camera, the listener fails in every check: the move answers with the safe state its own limit entered"
Report-Check ($camLimitRecs.Count -eq 1 -and [string]$camLimitRecs[0].msg -eq "Gantry did not reach the bottom camera within 20 s") "bottom camera, the listener fails in every check: that safe state is recorded once, with cause move_timeout"
Report-Check ($script:repeatFailures -gt 0 -and $camFailRecs.Count -eq $script:repeatFailures) ("bottom camera, the listener fails in every check: one listener record per failed check (" + $camFailRecs.Count + " records for " + $script:repeatFailures + " failures)")
Report-Check ((Index-Of "GANTRY:10190q") -lt 0) "bottom camera, the listener fails in every check: no light is turned on"
$longClient.Dispose()

# ------------------------------------- bottom camera, a calibrated nozzle's Z move after the light -------------------------------------
# With the calibration set, the nozzle is lowered to its focus height after the light, once the check before the Z move
# has passed. The control has no STOP and shows that this case enters that branch and that Move-NozzleZ sends its frame
# (00-300A: nozzle 1 at 300 steps, z_down_sign -1). The STOP case posts a STOP between the light and the Z move, and no
# Z frame may follow it. ⚠ Not a safety function. Standing residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a head Z lift unproven.
$calibratedCal = [pscustomobject]@{
    bottom_camera_center = [pscustomobject]@{ set_by_operator = $true; x_mm = 300.0; y_mm = 200.0 }
    nozzles = [pscustomobject]@{ "1" = [pscustomobject]@{ offset_x_mm = 0.0; offset_y_mm = 0.0; calibrated = $true; focus_z_steps = 300 } }
}
Reset-Case
$script:calibData = $calibratedCal
$machineState.x = 280.0
$machineState.y = 200.0
$machineState.z_homed = $true
$machineState.z_unhomed = @()
$machineState.z_heights["z_1"] = 0
$camTask = Post-Async "/api/calibration/move-to-bottom-cam?nozzle=1"
Serve-Next
$script:onIdle = { param($n) if ($n -eq 2) { $script:axisIdle = $true } }
. ([scriptblock]::Create((Get-HandlerBody "/api/calibration/move-to-bottom-cam")))
$script:onIdle = $null
$camBody = Read-Answer $camTask
$zFrames = @($script:sent | Where-Object { $_ -like "HEAD:00-300*" })
Report-Check ($zFrames.Count -eq 1 -and [int]$machineState.z_heights["z_1"] -eq 300) "bottom camera, calibrated nozzle 1, no STOP: the nozzle is lowered once, to its focus height (control: the branch is entered)"
# H3 (2026-11-11): this fixture's centre carries NO datum_id (a centre taught before centres were stamped). With a datum in force the route must still move and lower
# exactly as above (the verdict is SHOWN, never a refusal), and its answer must call the centre UNSIGNED, not «another frame» (Get-DatumFrameVerdict says
# other_source for a record with no id, and the route does not refuse on that). Same fixture, one change: the datum in force.
# ⚠ Not a safety function. Residuals, restated: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller- or drive-enforced travel
# limit; racking undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.
Reset-Case
$script:calibData = $calibratedCal
$machineState.datum_id = "sh-0123456789"; $machineState.datum_source = "switch_home"
$machineState.x = 280.0
$machineState.y = 200.0
$machineState.z_homed = $true
$machineState.z_unhomed = @()
$machineState.z_heights["z_1"] = 0
$camTask = Post-Async "/api/calibration/move-to-bottom-cam?nozzle=1"
Serve-Next
$script:onIdle = { param($n) if ($n -eq 2) { $script:axisIdle = $true } }
. ([scriptblock]::Create((Get-HandlerBody "/api/calibration/move-to-bottom-cam")))
$script:onIdle = $null
$camBody = Read-Answer $camTask
$zFrames = @($script:sent | Where-Object { $_ -like "HEAD:00-300*" })
Report-Check ($zFrames.Count -eq 1 -and [int]$machineState.z_heights["z_1"] -eq 300 -and (Index-Of "GANTRY:10190q") -ge 0) "bottom camera, a centre with no datum_id and a datum in force: the move is NOT refused (the light is on, the nozzle is lowered once)"
Report-Check ($null -ne $camBody -and $null -ne $camBody.bottom_cam_frame -and [string]$camBody.bottom_cam_frame.frame -eq "unsigned" -and $camBody.bottom_cam_frame.other -eq $false -and $camBody.bottom_cam_frame.unsigned -eq $true -and [string]$camBody.bottom_cam_frame.frame_fa -match '[\u0600-\u06FF]') "bottom camera, a centre with no datum_id: the answer says UNSIGNED (not another frame), in Persian"
Report-Check ($null -ne $camBody -and [string]$camBody.last -like "*Z=300 steps*" -and $null -ne $camBody.x -and $null -ne $camBody.armed) "bottom camera: the answer is still the machine's state (last, x, armed) with the verdict beside it"
$machineState.datum_id = ""; $machineState.datum_source = ""

Reset-Case
$script:calibData = $calibratedCal
$machineState.x = 280.0
$machineState.y = 200.0
$machineState.z_homed = $true
$machineState.z_unhomed = @()
$machineState.z_heights["z_1"] = 0
$camTask = Post-Async "/api/calibration/move-to-bottom-cam?nozzle=1"
Serve-Next
$script:onIdle = { param($n) if ($n -eq 2) { $script:axisIdle = $true } }
$script:onLightOn = {
    $script:stopPostedAt = [double]$clock.Elapsed.TotalMilliseconds; $script:stopFrom = $script:sent.Count
    $script:stopTask = Post-And-Await "/api/stop"
}
. ([scriptblock]::Create((Get-HandlerBody "/api/calibration/move-to-bottom-cam")))
$calZAnsweredMs = [double]$clock.Elapsed.TotalMilliseconds - $script:stopPostedAt
$script:onIdle = $null; $script:onLightOn = $null
$camBody = Read-Answer $camTask
$stopBody = Read-Answer $script:stopTask
$lightAt = Index-Of "GANTRY:10190q"
$afterStop = Sent-From $script:stopFrom
$zAfterStop = @($afterStop | Where-Object { $_ -like "HEAD:*" -and $_ -ne "HEAD:106r" })
Report-Check ($null -ne $stopBody -and [string]$stopBody.last -like "SOFTWARE STOP*") "bottom camera, calibrated nozzle 1, STOP between the light and the Z move: the STOP is answered with the stop's state"
Test-BoardsThenZmc "bottom camera, calibrated nozzle 1, STOP between the light and the Z move: STOP"
Check-RapidThenWdog "bottom camera, calibrated nozzle 1, STOP between the light and the Z move: STOP"
Check-StopJournal "bottom camera, calibrated nozzle 1, STOP between the light and the Z move"
Report-Check ($lightAt -ge 0 -and $lightAt -lt $script:stopFrom) "bottom camera, calibrated nozzle 1: the light was on before the STOP, so the Z branch was entered"
Report-Check ($zAfterStop.Count -eq 0) "bottom camera, calibrated nozzle 1: no nozzle Z frame is sent after the STOP"
Report-Check ([int]$machineState.z_heights["z_1"] -eq 0) "bottom camera, calibrated nozzle 1: the nozzle's height is not changed by a move the STOP prevented"
Report-Check ((Work-After-Stop $script:stopFrom).Count -eq 0) ("bottom camera, calibrated nozzle 1: nothing but the stop's own frames is sent after the STOP, no move, light or Z frame (sent after it: " + (Work-Text (Work-After-Stop $script:stopFrom)) + ")")
$calZFirstFrameMs = First-Frame-Ms
Report-Check ($null -ne $calZFirstFrameMs -and $calZFirstFrameMs -lt 200) ("bottom camera, calibrated nozzle 1, STOP between the light and the Z move: the first board stop frame: " + (Ms-Text $calZFirstFrameMs) + " after the press (limit 200 ms)")
Report-Check ($null -ne (Rapid-Ms) -and (Rapid-Ms) -lt 200) ("bottom camera, calibrated nozzle 1, STOP between the light and the Z move: RAPIDSTOP(2): " + (Ms-Text (Rapid-Ms)) + " after the press (limit 200 ms)")
Report-Check ($calZAnsweredMs -lt 1500) ("bottom camera, calibrated nozzle 1, STOP between the light and the Z move: the STOP was answered " + [Math]::Round($calZAnsweredMs, 0) + " ms after the press (limit 1.5 s)")

# ------------------------------------- the purge -------------------------------------
# A STOP posted when the blow opens (0015k) arrives during the 300 ms pulse. The stop closes the
# blow with 0015q, once, and the purge does not send a second closing frame.
Reset-Case
$purgeTask = Get-Async "/api/head/purge?nozzle=3&ms=300"
Serve-Next
$script:onBlowOpen = {
    # The blow is registered before its opening frame leaves (production-cycle plan step 6).
    $script:blowAtOpen = [bool]$script:blowOpen.Contains(3)
    $script:stopPostedAt = [double]$clock.Elapsed.TotalMilliseconds; $script:stopFrom = $script:sent.Count
    $script:stopTask = Post-Async "/api/stop"
    Start-Sleep -Milliseconds 30
}
. ([scriptblock]::Create((Get-HandlerBody "/api/head/purge")))
$purgeAnsweredMs = [double]$clock.Elapsed.TotalMilliseconds - $script:stopPostedAt
$script:onBlowOpen = $null
$purgeBody = Read-Answer $purgeTask
$stopBody = Read-Answer $script:stopTask
$openAt = Index-Of "HEAD:0015k"
$closeAt = Index-Of "HEAD:0015q"
Report-Check ($null -ne $stopBody -and [string]$stopBody.last -like "SOFTWARE STOP*") "purge with STOP: the STOP is answered during the 300 ms pulse"
Report-Check ($script:blowAtOpen -eq $true) "purge with STOP: nozzle 3 is registered as an open blow when its opening frame leaves"
Report-Check ($openAt -ge 0 -and $closeAt -gt $openAt -and (Count-Prefix "HEAD:0015q") -eq 1) "purge with STOP: the blow was opened (00<n+12>k) and its closing frame 00<n+12>q was sent once, after it"
Report-Check (@($script:lastStop.frames | Where-Object { $_.f -eq "0015q head" }).Count -eq 1) "purge with STOP: that closing frame was sent by the stop's board frames (Send-StopBoardFrames), recorded in its frames"
Report-Check ((Index-Of "HEAD:106r") -ge 0 -and (Index-Of "HEAD:106r") -lt (Index-Of "ZMC:RAPIDSTOP(2)")) "purge with STOP: the stop's board frames still go before RAPIDSTOP(2)"
Report-Check (-not $script:blowOpen.Contains(3)) "purge with STOP: nozzle 3 is no longer registered as an open blow"
Report-Check ($null -ne $purgeBody -and $purgeBody.valves.b_3 -eq $false) "purge with STOP: the blow valve belief is off, as the stop closed it"
Test-BoardsThenZmc "purge with STOP: STOP"
Check-RapidThenWdog "purge with STOP: STOP"
$purgeFirstFrameMs = First-Frame-Ms
Report-Check ($null -ne $purgeFirstFrameMs -and $purgeFirstFrameMs -lt 200) ("purge with STOP: the first board stop frame: " + (Ms-Text $purgeFirstFrameMs) + " after the press (limit 200 ms)")
Report-Check ($null -ne (Rapid-Ms) -and (Rapid-Ms) -lt 200) ("purge with STOP: RAPIDSTOP(2): " + (Ms-Text (Rapid-Ms)) + " after the press (limit 200 ms)")
Report-Check ($purgeAnsweredMs -lt 1500) ("purge with STOP: the STOP was answered " + [Math]::Round($purgeAnsweredMs, 0) + " ms after the press (limit 1.5 s)")
Check-StopJournal "purge with STOP"
Report-Check ((Work-After-Stop $script:stopFrom).Count -eq 0) ("purge with STOP: nothing but the stop's own frames is sent after the STOP (sent after it: " + (Work-Text (Work-After-Stop $script:stopFrom)) + ")")

# A purge with no STOP: the blow is closed by the purge and forgotten.
Reset-Case
$purgeTask = Get-Async "/api/head/purge?nozzle=3&ms=120"
Serve-Next
$sw = [System.Diagnostics.Stopwatch]::StartNew()
. ([scriptblock]::Create((Get-HandlerBody "/api/head/purge")))
$purgeBody = Read-Answer $purgeTask
$elapsedPurge = $sw.Elapsed.TotalMilliseconds
Report-Check ((Index-Of "HEAD:0015q") -gt (Index-Of "HEAD:0015k") -and (Count-Prefix "HEAD:0015q") -eq 1 -and -not $script:blowOpen.Contains(3)) "purge without STOP: the blow is closed once by the purge, and forgotten"
Report-Check ($null -ne $purgeBody -and [string]$purgeBody.last -eq "Purge sent on nozzle 3 (120 ms pulse); the head board acknowledges nothing.") "purge without STOP: the answer says the pulse was sent, not that it completed"
Report-Check ($elapsedPurge -ge 120 -and $elapsedPurge -lt 1000) ("purge without STOP: 120 ms pulse took " + [Math]::Round($elapsedPurge, 0) + " ms")

# A purge whose opening frame does not leave this PC: no blow is reported, and the closing frame still goes.
Reset-Case
$script:failFrame = "0015k"
$purgeTask = Get-Async "/api/head/purge?nozzle=3&ms=120"
Serve-Next
. ([scriptblock]::Create((Get-HandlerBody "/api/head/purge")))
$script:failFrame = $null
$purgeBody = Read-Answer $purgeTask
Report-Check ($null -ne $purgeBody -and [string]$purgeBody.last -eq "Purge on nozzle 3: its opening frame did not leave this PC; no blow was sent.") "purge whose opening frame did not leave: the answer says no blow was sent, and does not say it was sent"
Report-Check ((Count-Prefix "HEAD:0015q") -eq 1 -and -not $script:blowOpen.Contains(3)) "purge whose opening frame did not leave: the closing frame is still sent, and nozzle 3 is forgotten"

# A purge that throws while its blow is open: its finally sends the closing frame once, and the failure
# still reaches the request (the request loop answers it 500).
Reset-Case
$purgeTask = Get-Async "/api/head/purge?nozzle=3&ms=300"
Serve-Next
$script:onBlowOpen = { throw "injected failure while the blow is open" }
$threw = $false
try { . ([scriptblock]::Create((Get-HandlerBody "/api/head/purge"))) } catch { $threw = $true }
$script:onBlowOpen = $null
Report-Check $threw "purge that throws while its blow is open: the failure reaches the request, and is not swallowed"
Report-Check ((Count-Prefix "HEAD:0015q") -eq 1 -and (Index-Of "HEAD:0015q") -gt (Index-Of "HEAD:0015k") -and -not $script:blowOpen.Contains(3)) "purge that throws while its blow is open: its closing frame 00<n+12>q is sent once, and nozzle 3 is forgotten"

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

# ------------------------------------- park X, STOP in the poll that finds the axes idle, with no Y leg -------------------------------------
# The STOP arrives during the poll that finds both axes idle. With no Y leg after that poll, the wait's own check after it is
# the only one before the park answers: the wait must return the STOP, and the park must end with the stop's state and send no
# further motion. This case is last; a request a failing build leaves unserved is reported by Take-Unserved before the summary.
# ⚠ Not a safety function. ⚠ Standing residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a head Z lift unproven.
Reset-Case
$machineState.x = $gantryCfg.park_x_mm + 10
$machineState.y = $gantryCfg.park_y_mm
$parkTask = Post-Async "/api/park"
Serve-Next
$script:onIdle = {
    param($n)
    if ($n -eq 2) {
        $script:axisIdle = $true
        $script:stopPostedAt = [double]$clock.Elapsed.TotalMilliseconds; $script:stopFrom = $script:sent.Count
        $script:stopTask = Post-Async "/api/stop"
        Start-Sleep -Milliseconds 40
    }
}
. ([scriptblock]::Create((Get-HandlerBody "/api/park")))
$noYAnsweredMs = [double]$clock.Elapsed.TotalMilliseconds - $script:stopPostedAt
$script:onIdle = $null
$parkBody = Read-Answer $parkTask
$stopBody = Read-Answer $script:stopTask
Report-Check ($script:idleWaitOutcome -eq "stopped") "park X with no Y leg, STOP in the idle poll: the wait returns the STOP (outcome stopped)"
Report-Check ($null -ne $stopBody -and [string]$stopBody.last -like "SOFTWARE STOP*") "park X with no Y leg, STOP in the idle poll: the STOP is answered with the stop's state"
Report-Check ($null -ne $parkBody -and [string]$parkBody.last -like "SOFTWARE STOP*" -and $parkBody.armed -eq $false) "park X with no Y leg, STOP in the idle poll: the park ends with the stop's state, not 'Parked at'"
Report-Check ((Count-Prefix "ZMC:MOVE(") -eq 1) "park X with no Y leg, STOP in the idle poll: the X move is the only move of the case"
Report-Check ((Work-After-Stop $script:stopFrom).Count -eq 0) ("park X with no Y leg, STOP in the idle poll: nothing but the stop's own frames is sent after the STOP (sent after it: " + (Work-Text (Work-After-Stop $script:stopFrom)) + ")")
Check-StopJournal "park X with no Y leg, STOP in the idle poll"
# As in the case above, the second axis is polled once more after the press, so the check is by position: every board
# frame and RAPIDSTOP(2) went out after the press, and RAPIDSTOP(2) after the boards' frames.
$noYBoardAt = @("HEAD:106r", "GANTRY:101n", "GANTRY:102n", "GANTRY:106r") | ForEach-Object { Index-Of $_ }
$noYRapidAt = Index-Of "ZMC:RAPIDSTOP(2)"
Report-Check ((@($noYBoardAt | Where-Object { $_ -lt $script:stopFrom }).Count -eq 0) -and $noYRapidAt -gt (($noYBoardAt | Measure-Object -Maximum).Maximum) -and $noYRapidAt -ge $script:stopFrom) "park X with no Y leg, STOP in the idle poll: the boards' stop frames, then RAPIDSTOP(2), all after the press"
Check-RapidThenWdog "park X with no Y leg, STOP in the idle poll: STOP"
$noYFirstFrameMs = First-Frame-Ms
Report-Check ($null -ne $noYFirstFrameMs -and $noYFirstFrameMs -lt 200) ("park X with no Y leg, STOP in the idle poll: the first board stop frame: " + (Ms-Text $noYFirstFrameMs) + " after the press (limit 200 ms)")
Report-Check ($null -ne (Rapid-Ms) -and (Rapid-Ms) -lt 200) ("park X with no Y leg, STOP in the idle poll: RAPIDSTOP(2): " + (Ms-Text (Rapid-Ms)) + " after the press (limit 200 ms)")
Report-Check ($noYAnsweredMs -lt 1500) ("park X with no Y leg, STOP in the idle poll: the STOP was answered " + [Math]::Round($noYAnsweredMs, 0) + " ms after the press (limit 1.5 s)")

# ------------------------------------- done -------------------------------------
Take-Unserved
$listener.Stop()
"failures: $fails"
exit [int]($fails -ne 0)
