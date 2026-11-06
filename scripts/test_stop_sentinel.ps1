# Offline test of the second stop door (production-cycle plan step 10), run for real. The door's runspace is
# started from the file's own top-level statements and serves POST /stop over real HTTP on an ephemeral port.
# Its two boards are loopback UDP sockets on private ports, reached through the file's own Send-Head-Udp and
# Send-Gantry-Udp; a thread of its own reads each board and stamps every datagram on arrival. The main thread
# sits in the file's own Wait-AxesIdle and stop core, against a simulated ZMC whose axes stay busy until RAPIDSTOP(2).
# Moves nothing.
#
#   pwsh -NoProfile -File scripts/test_stop_sentinel.ps1
#
# Cases: a POST from this server's origin, with two queued feeders, one open blow pair and the head board's Z lifts,
# is answered 202 and sends its frames in the stop core's order, the first board frame within the timing bound of the POST; a
# foreign Origin and a cross-site request are each answered 403 with no frame; the refusals are written to the journal
# (request.forbidden, path /stop); the status fields the page reads; the main thread carries out the door's pending STOP,
# with the door's frames in stop.software, cause sentinel_stop on safe_state, and RAPIDSTOP(2) after the board frames;
# a queued state-changing request is refused as superseded while a status poll and a STOP stay queued; a STOP posted to
# the door while the main thread waits in Wait-AxesIdle ends that wait within one 50 ms poll, and RAPIDSTOP(2) follows
# within the timing bound of the POST; and the listener is closed on shutdown, so nothing listens on its port.
#
# The timing bound (combined review fix, report item r1-68, docs/SAFETY-RESIDUALS.md, 2026-11-05): the figures that were here (50 ms, 200 ms, 1 s) were absolute wall-clock
# bounds across several threads, and 14 of 30 runs failed under CPU load although the order of the frames was right. The ORDER checks are unchanged. Each figure is now
# the bound of scripts/lib/timing_bound.ps1: 30 times the median of a baseline of loopback datagrams taken at the start of this run, between 250 and 1000 ms, and every
# measured time is printed as an info: line. The waits for a thread to end are event waits of up to 5 s, not 1.5 s. The bound is a CI bound for this model on this
# computer; it is not a figure for the machine PC talking to three controllers.
#
# Also (review of 2026-10-20): the origin and site edge cases (each refused, nothing sent, a GET is 405, another path 404),
# a same-site request from this server's origin (accepted, as the plan specifies), the cap of 64 refusals kept for the tick,
# and the 202 answer's count of frames that did not leave this PC. The carry-out is run for real from Test-StopRequested
# (a door STOP served in it), from Wait-SlicesServingStop (the purge's waits) and from Wait-GantryServingStop (the park's
# wait); the tick, the top of each pass and the drain's own check are checked against the file's AST. The bind codes of
# the door, and the status of an unbound door, are checked. The launcher's POST to the door is checked against its AST:
# in its own try, before the disarm, after the window has closed. And a STOP whose queue refusal throws, or whose
# bookkeeping throws after the stop, still runs and is handled once, with the failure recorded.
#
# WARNING: this is not a safety function, and it proves what this server does with the frames it is given, not what the
# machine does with them. The standing residuals are unchanged: the E-stop is single-channel and needs a person, and it
# is the only stop known to reach all three controllers; there is no external device monitoring (EDM) and no guard
# interlock; no controller or drive enforces a travel limit (the soft limits live only in this host); racking (Y1 against
# Y2) is undetected; the vendor boards acknowledge nothing, so a Z height is a belief; and no software stop is proven to
# reach the head board's Z lifts (the effect of 106r is unproven).
param([string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"))
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Net.Http

$script:total = 0
$script:fails = 0
function Check([bool]$ok, [string]$name, [string]$detail = "") {
    $script:total++
    if ($ok) { "PASS $name" } else { $script:fails++; "FAIL $name" + $(if ($detail) { " ($detail)" } else { "" }) }
}
. (Join-Path $PSScriptRoot 'lib/timing_bound.ps1')
function Get-AssignRoot($a) {
    $l = $a.Left
    if ($l -is [System.Management.Automation.Language.MemberExpressionAst]) { $l = $l.Expression }
    if ($l -is [System.Management.Automation.Language.VariableExpressionAst]) { return ($l.VariablePath.UserPath -replace '^script:', '') }
    return ''
}

# ---- the server's real functions and its door's top-level statements, in file order (up to the door's worker) ----
$t = $null; $e = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Server, [ref]$t, [ref]$e)
$top = $ast.EndBlock.Statements
$defs = ($top | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$workerStmt = @($top | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and (Get-AssignRoot $_) -eq 'stopSentinelWorker' })[0]
# The door's own top-level statements: the clock, the blow table, the state, the senders' text and the worker. The
# start-up statements that follow the worker are not taken: they need the server's port and its listener.
$doorNames = 'monoClock', 'blowOpen', 'stopSync', 'stopSentinelWorker'
$doorStmts = @($top | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and ($doorNames -contains (Get-AssignRoot $_)) -and $_.Extent.StartOffset -le $workerStmt.Extent.EndOffset })
if ($null -eq $workerStmt -or $doorStmts.Count -lt 4 -or $defs.Length -eq 0) { "FAIL could not take the second stop door from $Server"; exit 1 }

# The boards: loopback sockets on private ports. The senders reach them through Send-Head-Udp and Send-Gantry-Udp.
$HeadIp = '127.0.0.1'; $GantryIp = '127.0.0.1'; $ZmcIp = '127.0.0.1'
$headBoard = [System.Net.Sockets.UdpClient]::new([System.Net.IPEndPoint]::new([System.Net.IPAddress]::Loopback, 0))
$gantryBoard = [System.Net.Sockets.UdpClient]::new([System.Net.IPEndPoint]::new([System.Net.IPAddress]::Loopback, 0))
# A sender of its own, only to time a datagram on this machine now (the timing baseline below); nothing in the server is pointed at it.
$baseSender = [System.Net.Sockets.UdpClient]::new()
$headBoardPort = [int]$headBoard.Client.LocalEndPoint.Port
$gantryBoardPort = [int]$gantryBoard.Client.LocalEndPoint.Port
# The server's own $headPort (its top level sets it to 2000, and Send-Head-Udp reads it). The door's table copies it when
# the table is made below, so it is set first, as a test that points the head board at loopback does.
$headPort = $headBoardPort
$controllerConnected = $true
$zmcHandle = [IntPtr]1
$feederSync = [hashtable]::Synchronized(@{ queue = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList)); halt = $false; run = $true; gantryPort = $gantryBoardPort })
$machineState = @{ armed = $true; gantry_enabled = $true; datum_set = $true; homing_active = $false; last = ''; armed_by = 'test'; z_heights = @{} }

. ([scriptblock]::Create($defs))
. ([scriptblock]::Create((($doorStmts | ForEach-Object { $_.Extent.Text }) -join "`n")))
$monoClock = $script:monoClock
$script:headPort = $headBoardPort

# ---- stand-ins: the ZMC and the journal record, and reach no hardware ----
$script:zmcLog = New-Object System.Collections.ArrayList
$script:axisIdle = $false
$script:rapidAt = $null
$script:injectRapidMs = 0
$script:idleQueryAt = New-Object System.Collections.ArrayList
function Zmc-Exec([string]$c) {
    [void]$script:zmcLog.Add($c)
    if ($c -eq 'RAPIDSTOP(2)') {
        # Rank 20 mutant hook: section 9n sets this to 200 to show that the best-of check fails on a RAPIDSTOP(2) that comes 200 ms late. 0 everywhere else.
        if ([int]$script:injectRapidMs -gt 0) { Start-Sleep -Milliseconds ([int]$script:injectRapidMs) }
        if ($null -eq $script:rapidAt) { $script:rapidAt = [double]$monoClock.Elapsed.TotalMilliseconds }
        $script:axisIdle = $true
        return ""
    }
    if ($c -match '^\?IDLE\((\d)\)$') {
        # Re-review item 9: the first IDLE query of each pass of Wait-AxesIdle is stamped, so that the period of its poll can be read off the gaps (Measure-PollPeriodMs).
        if ($Matches[1] -eq '0') { [void]$script:idleQueryAt.Add([double]$monoClock.Elapsed.TotalMilliseconds) }
        return $(if ($script:axisIdle) { "-1" } else { "0" })
    }
    return ""
}
$script:journal = New-Object System.Collections.ArrayList
function Write-Journal([string]$kind, [string]$msg = "", $data = $null, [string]$subj = "") {
    [void]$script:journal.Add([pscustomobject]@{ kind = $kind; msg = $msg; data = $data })
}
$script:superseded = New-Object System.Collections.ArrayList
function Send-SupersededRequest($ctx) { [void]$script:superseded.Add([string]$ctx.Request.Url.AbsolutePath) }
function Sync-Hardware-State { }

# The server's own state the functions read, as the top level sets it.
$script:readyRest = New-Object System.Collections.ArrayList
$script:busyWhat = 'homing'
$script:idleWaitOutcome = 'idle'
$script:preStop = $null
$script:lastStop = $null
$script:pendingCtx = $null
$script:zmcCallTimeoutMs = $null
$script:journalRoute = '/api/stop'
$script:journalReq = [long]3
$script:journalStopReq = [long]-1
$script:journalSync = [hashtable]::Synchronized(@{ rate = @{}; clock = $monoClock })
$journalSync = $script:journalSync
# The main listener does not exist in this test. A take from it finds nothing, so Test-StopRequested's own queue is what
# the test exercises (the door's carry-out comes first in that function, and is what the test is about).
function Take-OneCompletedRequest { return $false }

# ---- the board readers: each stamps every datagram on arrival, on the server's own clock ----
$recvScript = {
    param($cli, $list, $clock, $sink)
    $cli.Client.ReceiveTimeout = 20
    while ($sink.run) {
        try {
            $ep = [System.Net.IPEndPoint]::new([System.Net.IPAddress]::Any, 0)
            $bytes = $cli.Receive([ref]$ep)
            [void]$list.Add([pscustomobject]@{ t = [double]$clock.Elapsed.TotalMilliseconds; text = [System.Text.Encoding]::ASCII.GetString($bytes) })
        } catch { }
    }
}
$sink = [hashtable]::Synchronized(@{ run = $true })
$headRx = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
$gantryRx = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
$rxShells = @()
foreach ($pair in @(@($headBoard, $headRx), @($gantryBoard, $gantryRx))) {
    $rs = [runspacefactory]::CreateRunspace(); $rs.Open()
    $sh = [powershell]::Create(); $sh.Runspace = $rs
    [void]$sh.AddScript($recvScript).AddArgument($pair[0]).AddArgument($pair[1]).AddArgument($monoClock).AddArgument($sink)
    [void]$sh.BeginInvoke()
    $rxShells += @{ shell = $sh; runspace = $rs }
}
function Get-Texts($list) { return @($list.ToArray() | ForEach-Object { [string]$_.text }) }

# ---- the timing baseline (r1-68): how long a datagram takes from this thread to the head board's reader, which stamps it, on this machine, now ----
# It is the head reader that is used, and no reader of its own: a reader is a runspace on a thread, and one more of them changes what is being timed (with a third
# runspace the STOP of section 6 took 200 ms to reach RAPIDSTOP(2) where it took 12 ms without). The datagrams are cleared from the reader's list afterwards, so
# nothing below sees them. Three samples are thrown away (the first send of a socket and the first wake of a reader carry the runtime's first-call costs), then 15 are
# taken. The bound the latency checks use is 30 times their median, between 250 and 1000 ms (scripts/lib/timing_bound.ps1); with no sample at all it is 1000 ms.
$baseBytes = [System.Text.Encoding]::ASCII.GetBytes('base')
$baseEp = [System.Net.IPEndPoint]::new([System.Net.IPAddress]::Loopback, $headBoardPort)
$baseSamples = @()
for ($bi = 0; $bi -lt 18; $bi++) {
    $bn0 = $headRx.Count
    $bt0 = [double]$monoClock.Elapsed.TotalMilliseconds
    [void]$baseSender.Send($baseBytes, $baseBytes.Length, $baseEp)
    $bw = 0
    while ($headRx.Count -le $bn0 -and $bw -lt 1000) { Start-Sleep -Milliseconds 1; $bw++ }
    if ($headRx.Count -gt $bn0 -and $bi -ge 3) { $baseSamples += ([double]$headRx[$bn0].t - $bt0) }
    Start-Sleep -Milliseconds 10
}
Start-Sleep -Milliseconds 50
$headRx.Clear()
$timingBoundMs = Get-TimingBoundMs $baseSamples
$waitBoundMs = [Math]::Max(1000.0, 300.0 + 3.0 * $timingBoundMs)
"info: timing baseline: a loopback datagram took a median of {0:N2} ms over {1} samples; the latency bound is {2:N0} ms (30 x the median, between 250 and 1000 ms) and the bound of the wait that includes a 300 ms WDOG wait is {3:N0} ms" -f (Get-TimingMedianMs $baseSamples), $baseSamples.Count, $timingBoundMs, $waitBoundMs

# ---- the door: started the way the server starts it, on a free port, with the main port's origin allowed ----
$probeL = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$probeL.Start(); $doorPort = [int]$probeL.LocalEndpoint.Port; $probeL.Stop()
$mainPort = 18761
$stopSync.port = $doorPort
$stopSync.mainPort = $mainPort
Check ([int]$stopSync.headPort -eq $headBoardPort) 'the door sends its head frames to the server''s own $headPort (what Send-Head-Udp uses), not to a literal' ("door $($stopSync.headPort), board $headBoardPort")
$doorRs = [runspacefactory]::CreateRunspace(); $doorRs.Open()
$doorSh = [powershell]::Create(); $doorSh.Runspace = $doorRs
[void]$doorSh.AddScript($stopSentinelWorker).AddArgument($stopSync)
$doorHandle = $doorSh.BeginInvoke()
for ($i = 0; $i -lt 300 -and -not $stopSync.bound -and -not $stopSync.bindCode; $i++) { Start-Sleep -Milliseconds 10 }
Check ([bool]$stopSync.bound) "the door binds its port on the server's Port+1 pattern (localhost:$doorPort)" ([string]$stopSync.bindError)

# One POST to the door, sent from its own client and awaited by the caller.
function Send-Door([string]$origin, [string]$site, [string]$path = '/stop', [string]$method = 'POST') {
    $h = [System.Net.Http.HttpClient]::new()
    $h.Timeout = [TimeSpan]::FromSeconds(5)
    $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($method), "http://localhost:$doorPort$path")
    if ($origin) { [void]$req.Headers.TryAddWithoutValidation('Origin', $origin) }
    if ($site) { [void]$req.Headers.TryAddWithoutValidation('Sec-Fetch-Site', $site) }
    return $h.SendAsync($req)
}
function Wait-Task($task, [int]$ms) {
    $waited = 0
    while (-not $task.IsCompleted -and $waited -lt $ms) { Start-Sleep -Milliseconds 5; $waited += 5 }
    return [bool]$task.IsCompleted
}

# ================================ 1. a STOP from this server's origin ================================
# A warm-up STOP with nothing queued goes first, and the main thread carries it out, so that the measured STOP below
# does not carry the first-call costs of the door's send path (the runtime's JIT and the runspace's first UDP socket).
# The timing bound is for a door that has sent before, as one does once the server has run.
$task0 = Send-Door "http://localhost:$mainPort" 'same-origin'
$done0 = Wait-Task $task0 3000
Start-Sleep -Milliseconds 300
Check ($done0 -and [int]$task0.Result.StatusCode -eq 202) "the warm-up STOP is answered 202"
Check ($null -ne (Get-Texts $headRx | Where-Object { $_ -eq '106r' })) "the warm-up STOP sends its head frame (106r)"
$null = Invoke-SentinelStopIfRequested
[void]$feederSync.queue.Add([pscustomobject]@{ due = [DateTime]::UtcNow; cmd = 'a'; feeder = 7; stroke = 1; last = $false })
[void]$feederSync.queue.Add([pscustomobject]@{ due = [DateTime]::UtcNow; cmd = 'b'; feeder = 7; stroke = 1; last = $true })
[void]$feederSync.queue.Add([pscustomobject]@{ due = [DateTime]::UtcNow; cmd = 'c'; feeder = 12; stroke = 2; last = $true })
$script:blowOpen[1] = $true
$hBefore = $headRx.Count
$gBefore = $gantryRx.Count
$tPost = [double]$monoClock.Elapsed.TotalMilliseconds
$task1 = Send-Door "http://localhost:$mainPort" 'same-origin'
$done1 = Wait-Task $task1 3000
Start-Sleep -Milliseconds 300
$code1 = if ($done1) { [int]$task1.Result.StatusCode } else { -1 }
# Only what arrived after the warm-up's frames, and so after the measured POST was sent.
$head1 = @(Get-Texts $headRx | Select-Object -Skip $hBefore)
$gantry1 = @(Get-Texts $gantryRx | Select-Object -Skip $gBefore)
Check ($code1 -eq 202) "a STOP from localhost:$mainPort is answered 202" "status $code1"
Check (($head1 -join ' ') -eq '106r 0013q') "head board: 106r, then the closing frame of the open blow pair (0013q)" ($head1 -join ' ')
Check (($gantry1 -join ' ') -eq '017k 0112k 101n 102n 106r') "gantry board: the two feeders' rest frames, then 101n, 102n and 106r" ($gantry1 -join ' ')
$arrivals = @(@($headRx.ToArray()) + @($gantryRx.ToArray()) | Where-Object { $_.t -ge $tPost } | ForEach-Object { $_.t })
$firstMs = if ($arrivals.Count) { ([double]($arrivals | Measure-Object -Minimum).Minimum) - $tPost } else { -1 }
Check ($firstMs -ge 0 -and $firstMs -lt $timingBoundMs) "the first board frame arrives within the timing bound of the POST (30 x the loopback baseline, 250 to 1000 ms; the prototype's median was 1.7 ms)" ("{0:N1} ms against a bound of {1:N0} ms" -f $firstMs, $timingBoundMs)
"info: the first board frame of the measured STOP arrived {0:N1} ms after the POST was sent" -f $firstMs
Check ($stopSync.requested -eq 2 -and $stopSync.halt -eq $true -and $stopSync.handled -eq 1) "the door counts the STOP as requested, halts, and leaves it unhandled for the main thread (the warm-up was handled)" ("requested $($stopSync.requested), handled $($stopSync.handled)")
Check ($feederSync.halt -eq $true -and $feederSync.queue.Count -eq 0) "the feeder queue is halted and cleared: nothing queued is sent after the rest frame"
Check (($stopSync.pending.cancelled -contains 7) -and ($stopSync.pending.cancelled -contains 12)) "the record names the two feeders it cancelled"
Check ($stopSync.pending.frames.Count -eq 7) "the record holds the door's seven frames for the main thread's stop.software" ("$($stopSync.pending.frames.Count) frames")

# ================================ 2. refusals: a foreign origin and a cross-site request ================================
$before2 = $headRx.Count + $gantryRx.Count
$task2a = Send-Door 'http://evil.example' 'same-origin'
$task2b = Send-Door "http://localhost:$mainPort" 'cross-site'
$null = Wait-Task $task2a 3000; $null = Wait-Task $task2b 3000
Start-Sleep -Milliseconds 300
$code2a = if ($task2a.IsCompleted) { [int]$task2a.Result.StatusCode } else { -1 }
$code2b = if ($task2b.IsCompleted) { [int]$task2b.Result.StatusCode } else { -1 }
Check ($code2a -eq 403) "a foreign Origin is answered 403" "status $code2a"
Check ($code2b -eq 403) "a request marked cross-site is answered 403" "status $code2b"
Check (($headRx.Count + $gantryRx.Count) -eq $before2) "the two refusals send no frame to either board" ("$(($headRx.Count + $gantryRx.Count) - $before2) frames")
Check ($stopSync.requested -eq 2 -and $stopSync.refused -eq 2) "the refusals do not count as STOPs, and are counted as refused" ("requested $($stopSync.requested), refused $($stopSync.refused)")
$script:journal.Clear()
Write-StopSentinelRefusals
$forbidden = @($script:journal | Where-Object { $_.kind -eq 'request.forbidden' })
Check ($forbidden.Count -ge 1 -and [string]$forbidden[0].data.path -eq '/stop') "the refusals are written to the journal as request.forbidden, path /stop" ("$($forbidden.Count) records")
Check ($stopSync.refusals.Count -eq 0) "the kept refusals are taken once they are written"

# ================================ 3. the status fields the page reads ================================
Set-StopDoorStatus
Check ($machineState.stop_port -eq $doorPort -and $machineState.sentinel_ok -eq $true -and $machineState.sentinel_refused -eq 2) "the status reports stop_port, sentinel_ok and sentinel_refused" ("$($machineState.stop_port), $($machineState.sentinel_ok), $($machineState.sentinel_refused)")

# ================================ 3b. more origins and paths: each refused, or answered without a STOP ================================
# A foreign origin is refused whatever its site: a host name that only starts with localhost, another port, another scheme,
# a host with no port, a sandboxed page's 'null', and a foreign origin marked same-site. From this server's origin a GET of
# /stop is 405 and a POST to any other path is 404; neither is a STOP. The kept refusals are taken as the tick takes them.
Write-StopSentinelRefusals
$frames3b = $headRx.Count + $gantryRx.Count
$refused3b = [long]$stopSync.refused
$requested3b = [long]$stopSync.requested
$edgeCases = @(
    @('http://localhost.evil.example', 'same-origin'),
    @('http://localhost:9999', ''),
    @('http://127.0.0.1:9999', ''),
    @("https://localhost:$mainPort", ''),
    @('http://localhost', ''),
    @('null', ''),
    @('http://evil.example', 'same-site'),
    @("http://localhost:$mainPort.evil.example", '')
)
$edgeCodes = @()
foreach ($c in $edgeCases) {
    $te = Send-Door $c[0] $c[1]
    $null = Wait-Task $te 3000
    $edgeCodes += $(if ($te.IsCompleted) { [int]$te.Result.StatusCode } else { -1 })
}
Check (@($edgeCodes | Where-Object { $_ -eq 403 }).Count -eq $edgeCases.Count) 'each foreign origin, and a foreign origin marked same-site, is answered 403' ("codes " + ($edgeCodes -join ', '))
$tGet = Send-Door "http://localhost:$mainPort" 'same-origin' '/stop' 'GET'
$tPath = Send-Door "http://localhost:$mainPort" 'same-origin' '/api/stop' 'POST'
$null = Wait-Task $tGet 3000
$null = Wait-Task $tPath 3000
$codeGet = $(if ($tGet.IsCompleted) { [int]$tGet.Result.StatusCode } else { -1 })
$codePath = $(if ($tPath.IsCompleted) { [int]$tPath.Result.StatusCode } else { -1 })
Check ($codeGet -eq 405) 'a GET of /stop from this server''s origin is answered 405' "status $codeGet"
Check ($codePath -eq 404) 'a POST to any path but /stop is answered 404' "status $codePath"
Start-Sleep -Milliseconds 100
Check (($headRx.Count + $gantryRx.Count) -eq $frames3b) 'none of these sends a frame to either board'
Check ([long]$stopSync.requested -eq $requested3b) 'none of these counts as a STOP'
Check ([long]$stopSync.refused -eq ($refused3b + $edgeCases.Count)) 'the foreign origins are counted as refused, and the 405 and the 404 are not' ("refused $($stopSync.refused), expected $($refused3b + $edgeCases.Count)")
Check ($stopSync.refusals.Count -eq $edgeCases.Count) 'the refusals are kept for the tick, one each'
Write-StopSentinelRefusals
Check ($stopSync.refusals.Count -eq 0) 'the tick takes the kept refusals'

# ================================ 4. the main thread carries out the door's pending STOP ================================
$script:journal.Clear(); $script:zmcLog.Clear(); $script:rapidAt = $null; $script:axisIdle = $false
$flagBefore = Test-StopFlag
$served4 = Invoke-SentinelStopIfRequested
Check ($flagBefore -and $served4 -eq $true) "the main thread sees the door's STOP and carries it out" "flag $flagBefore, served $served4"
Check ((Test-StopFlag) -eq $false -and $stopSync.handled -eq 2) "once carried out, the STOP is handled and the flag is down" ("handled $($stopSync.handled)")
$frames4 = @($script:lastStop.frames | ForEach-Object { [string]$_.f })
$rapidIdx = [array]::IndexOf($frames4, 'RAPIDSTOP(2)')
$boardIdx = @(0..($frames4.Count - 1) | Where-Object { $frames4[$_] -match ' (head|gantry)$' })
Check ($rapidIdx -ge 0 -and ($boardIdx | Where-Object { $_ -gt $rapidIdx }).Count -eq 0) "RAPIDSTOP(2) follows every board frame of the stop" ($frames4 -join ' | ')
$zi = [array]::IndexOf(@($script:zmcLog.ToArray()), 'WDOG=0')
Check ($zi -gt [array]::IndexOf(@($script:zmcLog.ToArray()), 'RAPIDSTOP(2)')) "WDOG=0 follows RAPIDSTOP(2) on the ZMC"
$safe4 = @($script:journal | Where-Object { $_.kind -eq 'safe_state' })
Check ($safe4.Count -eq 1 -and $safe4[0].data.cause -eq 'sentinel_stop') "safe_state is recorded once, with cause sentinel_stop" ("$($safe4.Count) records")
$sw4 = @($script:journal | Where-Object { $_.kind -eq 'stop.software' })
$sent4 = if ($sw4.Count) { @($sw4[0].data.frames_sent | ForEach-Object { [string]$_ }) } else { @() }
Check ($sw4.Count -eq 1 -and $sw4[0].data.via -eq 'sentinel' -and ($sent4 -contains '017k gantry') -and ($sent4 -contains '106r head')) "stop.software lists the door's frames first (via sentinel), as the stop core's continued record" ($sent4 -join ', ')

# ================================ 5. a queued state-changing request is refused, a status poll stays ================================
function New-Ctx([string]$method, [string]$path) {
    return [pscustomobject]@{
        Request = [pscustomobject]@{ Url = [uri]("http://localhost:$mainPort" + $path); HttpMethod = $method; QueryString = [System.Collections.Specialized.NameValueCollection]::new() }
        Response = $null
    }
}
$script:readyRest.Clear()
[void]$script:readyRest.Add((New-Ctx 'POST' '/api/jog?axis=x&mm=1'))
[void]$script:readyRest.Add((New-Ctx 'GET' '/api/status'))
[void]$script:readyRest.Add((New-Ctx 'POST' '/api/stop'))
$script:superseded.Clear()
$task5 = Send-Door "http://localhost:$mainPort" 'same-origin'
$null = Wait-Task $task5 3000
Start-Sleep -Milliseconds 100
Invoke-SentinelStopOutside
$queuedPaths = @($script:readyRest | ForEach-Object { [string]$_.Request.Url.AbsolutePath })
Check ($script:superseded -contains '/api/jog') "a queued jog is refused as superseded when a door STOP is carried out" ($script:superseded -join ', ')
Check (($queuedPaths -join ' ') -eq '/api/status /api/stop') "the queue keeps the status poll and the STOP, in that order" ($queuedPaths -join ' ')
Check ($stopSync.handled -eq $stopSync.requested -and $stopSync.handled -eq 3) "the third STOP is handled too, and a handled STOP is not carried out twice" ("requested $($stopSync.requested), handled $($stopSync.handled)")
$script:readyRest.Clear()

# ================================ 6. a STOP posted while the main thread waits in Wait-AxesIdle ================================
$script:axisIdle = $false; $script:rapidAt = $null; $script:zmcLog.Clear(); $script:journal.Clear()
$probe = [hashtable]::Synchronized(@{ postedAt = $null; code = $null })
$poster = {
    param($port, $origin, $clock, $probe)
    Add-Type -AssemblyName System.Net.Http
    Start-Sleep -Milliseconds 200
    $h = [System.Net.Http.HttpClient]::new()
    $h.Timeout = [TimeSpan]::FromSeconds(5)
    $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, "http://localhost:$port/stop")
    [void]$req.Headers.TryAddWithoutValidation('Origin', $origin)
    $probe.postedAt = [double]$clock.Elapsed.TotalMilliseconds
    $probe.code = [int]$h.SendAsync($req).Result.StatusCode
}
$pshell = [powershell]::Create()
$prs = [runspacefactory]::CreateRunspace(); $prs.Open(); $pshell.Runspace = $prs
[void]$pshell.AddScript($poster).AddArgument($doorPort).AddArgument("http://localhost:$mainPort").AddArgument($monoClock).AddArgument($probe)
$pHandle = $pshell.BeginInvoke()
$w0 = [double]$monoClock.Elapsed.TotalMilliseconds
$waited6 = Wait-AxesIdle 5000
$w1 = [double]$monoClock.Elapsed.TotalMilliseconds
$null = $pHandle.AsyncWaitHandle.WaitOne(3000)
$postedAt = [double]$probe.postedAt
Check ($waited6 -eq $false -and $stopSync.handled -eq 4) "Wait-AxesIdle ends with false when the door's STOP is carried out in it" ("returned $waited6, handled $($stopSync.handled)")
Check ([int]$probe.code -eq 202) "the STOP posted during the wait is answered 202" "status $($probe.code)"
Check ($null -ne $script:rapidAt -and ($script:rapidAt - $postedAt) -ge 0 -and ($script:rapidAt - $postedAt) -lt $timingBoundMs) "RAPIDSTOP(2) follows the POST within the timing bound (one 50 ms poll and the board frames)" ("{0:N1} ms against a bound of {1:N0} ms" -f ($script:rapidAt - $postedAt), $timingBoundMs)
Check (($w1 - $postedAt) -lt $waitBoundMs) "the wait ends within the wait bound of the POST (1 s at least), its 300 ms WDOG wait included" ("{0:N1} ms against a bound of {1:N0} ms" -f ($w1 - $postedAt), $waitBoundMs)
$lateArr = @(@($headRx.ToArray()) + @($gantryRx.ToArray()) | Where-Object { $_.t -ge $postedAt } | ForEach-Object { $_.t })
$firstLate = if ($lateArr.Count) { ([double]($lateArr | Measure-Object -Minimum).Minimum) - $postedAt } else { -1 }
Check ($firstLate -ge 0 -and $firstLate -lt $timingBoundMs) "the first board frame of that STOP arrives within the timing bound of the POST" ("{0:N1} ms against a bound of {1:N0} ms" -f $firstLate, $timingBoundMs)
"info: during Wait-AxesIdle, RAPIDSTOP(2) followed the POST by {0:N1} ms, and the wait ended {1:N1} ms after it" -f ($script:rapidAt - $postedAt), ($w1 - $postedAt)
Check (@($script:zmcLog.ToArray()) -contains 'RAPIDSTOP(2)' -and @($script:journal | Where-Object { $_.kind -eq 'safe_state' -and $_.data.cause -eq 'sentinel_stop' }).Count -eq 1) "that STOP is recorded as sentinel_stop, once" ""

# ================================ 8. a port another program holds: reported, retried, bound once free ================================
# A second door, on a port this test's own listener holds, is started from a copy of the state. It must report port_held
# and keep trying; once the port is freed it must bind and answer a STOP.
$hp = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$hp.Start(); $holdPort = [int]$hp.LocalEndpoint.Port; $hp.Stop()
$holder = [System.Net.HttpListener]::new()
$holder.Prefixes.Add("http://localhost:$holdPort/")
$holder.Start()
$s2 = [hashtable]::Synchronized(@{})
foreach ($k in @($stopSync.Keys)) { $s2[$k] = $stopSync[$k] }
$s2.port = $holdPort; $s2.run = $true; $s2.bound = $false; $s2.bindCode = ''; $s2.bindError = ''; $s2.bindTries = [long]0
$s2rs = [runspacefactory]::CreateRunspace(); $s2rs.Open()
$s2sh = [powershell]::Create(); $s2sh.Runspace = $s2rs
[void]$s2sh.AddScript($stopSentinelWorker).AddArgument($s2)
$s2handle = $s2sh.BeginInvoke()
for ($i = 0; $i -lt 300 -and $s2.bindTries -lt 1; $i++) { Start-Sleep -Milliseconds 10 }
Start-Sleep -Milliseconds 300
Check ($s2.bound -eq $false -and $s2.bindCode -eq 'port_held') "a port another listener holds: the door is not bound, and says port_held" ("bound $($s2.bound), code '$($s2.bindCode)', error '$($s2.bindError)'")
$tries1 = [long]$s2.bindTries
Start-Sleep -Milliseconds 2200
Check ($s2.bindTries -gt $tries1) "the door tries the bind again while the port is held (once a second)" ("$tries1 then $($s2.bindTries)")
$holder.Stop(); $holder.Close()
$bound8 = $false
for ($i = 0; $i -lt 400 -and -not $bound8; $i++) { Start-Sleep -Milliseconds 10; $bound8 = [bool]$s2.bound }
Check $bound8 "once the port is free, the door binds on its own"
if ($bound8) {
    $before8 = [long]$s2.requested
    $h8 = [System.Net.Http.HttpClient]::new()
    $req8 = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, "http://localhost:$holdPort/stop")
    [void]$req8.Headers.TryAddWithoutValidation('Origin', "http://localhost:$mainPort")
    $code8 = [int]$h8.SendAsync($req8).Result.StatusCode
    Check ($code8 -eq 202 -and [long]$s2.requested -eq ($before8 + 1)) "the door that bound answers a STOP 202 and counts it" "status $code8"
}
$s2.run = $false
$s2exit = $s2handle.AsyncWaitHandle.WaitOne(5000)
Check $s2exit "the second door's runspace ends after its shutdown (an event wait of up to 5 s)"
try { $s2sh.Dispose() } catch { }
try { $s2rs.Close() } catch { }

# ================================ 9. the carry-out's call sites, the production waits, the answer, and the failures ================================
# The door's carry-out is called from Test-StopRequested (every production wait that checks for a STOP, and the head reset's
# loop), from the tick, from the top of each pass, and before each queued request. Test-StopRequested and the two production
# waits built on it (Wait-SlicesServingStop for the purge's gap and blow time, Wait-GantryServingStop for the park) are run
# here, against the real door. The tick, the top of the pass and the drain are checked against the file's AST, since their
# routes need the server's own listener.
$script:posterAt = {
    param($port, $origin, $clock, $probe, $delayMs)
    Add-Type -AssemblyName System.Net.Http
    Start-Sleep -Milliseconds $delayMs
    $h = [System.Net.Http.HttpClient]::new()
    $h.Timeout = [TimeSpan]::FromSeconds(5)
    $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, "http://localhost:$port/stop")
    [void]$req.Headers.TryAddWithoutValidation('Origin', $origin)
    $probe.postedAt = [double]$clock.Elapsed.TotalMilliseconds
    $probe.code = [int]$h.SendAsync($req).Result.StatusCode
}
# A POST to the door from a runspace of its own, $delayMs after it starts, so that it lands while the main thread waits.
function Start-DoorPoster([int]$delayMs) {
    $probeX = [hashtable]::Synchronized(@{ postedAt = $null; code = $null })
    $psX = [powershell]::Create()
    $rsX = [runspacefactory]::CreateRunspace(); $rsX.Open(); $psX.Runspace = $rsX
    [void]$psX.AddScript($script:posterAt).AddArgument($doorPort).AddArgument("http://localhost:$mainPort").AddArgument($monoClock).AddArgument($probeX).AddArgument($delayMs)
    $hX = $psX.BeginInvoke()
    return @{ probe = $probeX; handle = $hX; shell = $psX; runspace = $rsX }
}
function Stop-DoorPoster($p) {
    try { [void]$p.handle.AsyncWaitHandle.WaitOne(3000) } catch { }
    try { $p.shell.Dispose() } catch { }
    try { $p.runspace.Close() } catch { }
}
function Get-SafeStates([string]$cause) {
    return @($script:journal | Where-Object { $_.kind -eq 'safe_state' -and ($cause -eq '' -or $_.data.cause -eq $cause) })
}
# The calls of a command name under a node, in the file's own syntax tree.
function Find-Calls($node, [string]$name) {
    return @($node.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq $name }, $true))
}
# One door STOP from this server's origin, sent and answered; returns the status code (-1 when no answer came).
function Send-DoorStop([string]$origin = "http://localhost:$mainPort") {
    $t = Send-Door $origin 'same-origin'
    $null = Wait-Task $t 3000
    if ($t.IsCompleted) { return [int]$t.Result.StatusCode }
    return -1
}

# ---- 9a. Test-StopRequested carries a door STOP out, once, and refuses the jog queued behind it
$script:journal.Clear(); $script:zmcLog.Clear(); $script:rapidAt = $null; $script:axisIdle = $false; $script:superseded.Clear()
$script:readyRest.Clear()
[void]$script:readyRest.Add((New-Ctx 'POST' '/api/jog?axis=x&mm=1'))
$requested9a = [long]$stopSync.requested; $handled9a = [long]$stopSync.handled
$code9a = Send-DoorStop
Check ($code9a -eq 202 -and [long]$stopSync.requested -eq ($requested9a + 1)) 'the door accepts the STOP that Test-StopRequested is to carry out' "status $code9a"
$served9a = Test-StopRequested
Check ($served9a -eq $true) 'Test-StopRequested returns true when the door has accepted a STOP' "returned $served9a"
Check ((Get-SafeStates 'sentinel_stop').Count -eq 1) 'Test-StopRequested carries that STOP out once: one safe_state with cause sentinel_stop' ("$((Get-SafeStates 'sentinel_stop').Count) records")
Check (($script:superseded -contains '/api/jog') -and $script:readyRest.Count -eq 0) 'the jog queued behind the STOP is refused as superseded, and the queue is empty'
Check ((Test-StopFlag) -eq $false -and [long]$stopSync.handled -eq ($handled9a + 1)) 'the STOP is handled once, and the flag is down'
$script:journal.Clear()
$again9a = Test-StopRequested
Check ($again9a -eq $false -and (Get-SafeStates '').Count -eq 0) 'with no STOP accepted, Test-StopRequested returns false and carries nothing out' "returned $again9a, $((Get-SafeStates '').Count) safe_state records"

# ---- 9b. Wait-SlicesServingStop (the purge's gap and blow time) serves a door STOP that arrives during its wait
$script:journal.Clear(); $script:zmcLog.Clear(); $script:rapidAt = $null; $script:axisIdle = $false; $script:superseded.Clear()
# Nothing is queued here on purpose: the wait's first poll takes whatever is queued and answers it in its turn, so a jog put
# in the queue first would be answered there, before the STOP arrives. The queue behind a STOP is 9a's case, in order.
$script:readyRest.Clear()
$p9b = Start-DoorPoster 50
$t9b0 = [double]$monoClock.Elapsed.TotalMilliseconds
$served9b = Wait-SlicesServingStop 5000
$t9b1 = [double]$monoClock.Elapsed.TotalMilliseconds
Stop-DoorPoster $p9b
$post9b = [double]$p9b.probe.postedAt
Check ($served9b -eq $true -and ($t9b1 - $t9b0) -lt 4000) 'Wait-SlicesServingStop (the purge''s waits) serves a door STOP that arrives during its wait (5 s), returns true, and does so well before the wait runs out' ("returned $served9b after {0:N0} ms" -f ($t9b1 - $t9b0))
"info: the purge's wait served the door STOP {0:N0} ms after it began, a STOP posted {1:N0} ms after it began" -f ($t9b1 - $t9b0), ($post9b - $t9b0)
Check ([int]$p9b.probe.code -eq 202) 'the STOP posted during the purge''s wait is answered 202' "status $($p9b.probe.code)"
Check ($null -ne $script:rapidAt -and ($script:rapidAt - $post9b) -ge 0 -and ($script:rapidAt - $post9b) -lt $timingBoundMs) 'RAPIDSTOP(2) follows that POST within the timing bound' ("{0:N1} ms against a bound of {1:N0} ms" -f ($script:rapidAt - $post9b), $timingBoundMs)
Check ($script:superseded.Count -eq 0 -and $script:readyRest.Count -eq 0) 'the wait leaves nothing queued and refuses nothing it did not have to'

# ---- 9c. Wait-GantryServingStop (the park's wait, which Wait-IdleServingStop serves) ends on a door STOP with outcome 'stopped'
$script:journal.Clear(); $script:zmcLog.Clear(); $script:rapidAt = $null; $script:axisIdle = $false
$script:readyRest.Clear()
$p9c = Start-DoorPoster 50
$t9c0 = [double]$monoClock.Elapsed.TotalMilliseconds
$text9c = Wait-GantryServingStop 5000 'parking' 'park X'
$t9c1 = [double]$monoClock.Elapsed.TotalMilliseconds
Stop-DoorPoster $p9c
Check ($text9c -eq "The operator's STOP ended the wait for park X." -and $script:idleWaitOutcome -eq 'stopped') 'Wait-GantryServingStop (the park''s wait) ends on a door STOP, with outcome stopped' "text '$text9c', outcome $($script:idleWaitOutcome)"
Check (($t9c1 - $t9c0) -lt 4000) 'that wait ends well before its 5 s timeout' ("{0:N0} ms" -f ($t9c1 - $t9c0))
Check ($script:busyWhat -eq 'homing') 'the busy text the wait set is put back afterwards'
Check ((Get-SafeStates 'sentinel_stop').Count -eq 1) 'that STOP is carried out once, as one sentinel_stop safe_state'

# ---- 9d. the answer's count: every frame sent says so; a door whose head board address does not parse says how many did not leave
$t9d = Send-Door "http://localhost:$mainPort" 'same-origin'
$null = Wait-Task $t9d 3000
$code9d = $(if ($t9d.IsCompleted) { [int]$t9d.Result.StatusCode } else { -1 })
$t9dBody = ''
if ($t9d.IsCompleted) { $t9dBody = [string]$t9d.Result.Content.ReadAsStringAsync().Result }
Check ($code9d -eq 202 -and $t9dBody -match 'frames left this PC') 'the answer says its frames left this PC when none failed' ("status $code9d, body '$t9dBody'")
$null = Invoke-SentinelStopIfRequested

# A door of its own, copied from the server's table, whose head board address does not parse: its head frames cannot leave
# this PC, and its answer must say so. Its requests are its own: its count, its pending record and its refusals are its own.
$hp9 = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$hp9.Start(); $port9 = [int]$hp9.LocalEndpoint.Port; $hp9.Stop()
$s9 = [hashtable]::Synchronized(@{})
foreach ($k in @($stopSync.Keys)) { $s9[$k] = $stopSync[$k] }
$s9.port = $port9; $s9.run = $true; $s9.bound = $false; $s9.bindCode = ''; $s9.bindError = ''; $s9.bindTries = [long]0
$s9.headIp = 'not-an-address'
$s9.pending = $null
$s9.refusals = (New-Object System.Collections.ArrayList)
$s9rs = [runspacefactory]::CreateRunspace(); $s9rs.Open()
$s9sh = [powershell]::Create(); $s9sh.Runspace = $s9rs
[void]$s9sh.AddScript($stopSentinelWorker).AddArgument($s9)
$s9handle = $s9sh.BeginInvoke()
for ($i = 0; $i -lt 300 -and -not $s9.bound -and -not $s9.bindCode; $i++) { Start-Sleep -Milliseconds 10 }
$s9req0 = [long]$s9.requested
$mainReq9e = [long]$stopSync.requested
# Sent to this door's own port (Send-Door always uses the main door's port), from this server's origin.
$h9e = [System.Net.Http.HttpClient]::new()
$h9e.Timeout = [TimeSpan]::FromSeconds(5)
$rq9e = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, "http://localhost:$port9/stop")
[void]$rq9e.Headers.TryAddWithoutValidation('Origin', "http://localhost:$mainPort")
$t9e = $h9e.SendAsync($rq9e)
$null = Wait-Task $t9e 3000
$code9e = $(if ($t9e.IsCompleted) { [int]$t9e.Result.StatusCode } else { -1 })
$body9e = ''
if ($t9e.IsCompleted) { $body9e = [string]$t9e.Result.Content.ReadAsStringAsync().Result }
$notLeft9e = -1; $total9e = -1
if ($body9e -match '(\d+) of its (\d+) frames did not leave this PC') { $notLeft9e = [int]$matches[1]; $total9e = [int]$matches[2] }
Check ($code9e -eq 202 -and $notLeft9e -ge 1 -and $total9e -gt $notLeft9e) 'a door whose head board address does not parse answers 202 and says how many of its frames did not leave this PC' ("status $code9e, body '$body9e'")
Check ([long]$s9.requested -eq ($s9req0 + 1) -and [long]$stopSync.requested -eq $mainReq9e) 'that door counts its own STOP, and the main door''s count is left alone'
$s9.run = $false
$s9exit = $s9handle.AsyncWaitHandle.WaitOne(5000)
Check $s9exit 'the door whose head address does not parse ends after its shutdown (an event wait of up to 5 s)'
try { $s9sh.Dispose() } catch { }
try { $s9rs.Close() } catch { }

# ---- 9e. the door's 64-refusal cap, and the status field that reports the refusals it could not keep
Write-StopSentinelRefusals
$refused9h = [long]$stopSync.refused; $dropped9h = [long]$stopSync.refusedDropped
$hh = [System.Net.Http.HttpClient]::new()
$hh.Timeout = [TimeSpan]::FromSeconds(5)
$codes9h = 0
for ($i = 0; $i -lt 66; $i++) {
    $rq = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, "http://localhost:$doorPort/stop")
    [void]$rq.Headers.TryAddWithoutValidation('Origin', 'http://evil.example')
    if ([int]$hh.SendAsync($rq).Result.StatusCode -eq 403) { $codes9h++ }
}
Check ($codes9h -eq 66 -and [long]$stopSync.refused -eq ($refused9h + 66)) '66 refused POSTs are each answered 403 and each counted'
Check ($stopSync.refusals.Count -eq 64 -and ([long]$stopSync.refusedDropped - $dropped9h) -eq 2) 'the door keeps 64 refusals for the tick, and counts the 2 it could not keep' ("kept $($stopSync.refusals.Count), dropped $([long]$stopSync.refusedDropped - $dropped9h)")
Set-StopDoorStatus
Check ([long]$machineState.sentinel_refused_dropped -eq [long]$stopSync.refusedDropped) 'the status reports the refusals the door could not keep (sentinel_refused_dropped)'
Write-StopSentinelRefusals
Check ($stopSync.refusals.Count -eq 0) 'the tick takes the kept refusals'

# ---- 9f. the origin edge cases pinned: a same-site request from this server's origin is accepted (the documented difference)
$requested9f = [long]$stopSync.requested
$t9f = Send-Door "http://localhost:$mainPort" 'same-site'
$null = Wait-Task $t9f 3000
$code9f = $(if ($t9f.IsCompleted) { [int]$t9f.Result.StatusCode } else { -1 })
Check ($code9f -eq 202 -and [long]$stopSync.requested -eq ($requested9f + 1)) 'a same-site request from this server''s origin is accepted and counted as a STOP (the one difference from Test-IsForbiddenRequest)' "status $code9f"
$null = Invoke-SentinelStopIfRequested

# ---- 9g. the bind codes of a failed bind, as the door reports them (the helper is inside the door's runspace, so its text is taken from the file)
$gsbDefs = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-SentinelBindCode' }, $true))
Check ($gsbDefs.Count -eq 1) 'the door''s bind-code helper is defined once, in the door''s worker'
if ($gsbDefs.Count -eq 1) {
    . ([scriptblock]::Create($gsbDefs[0].Extent.Text))
    $bindCases = @(
        @('HttpListenerException 32 (in use)', ([System.Net.HttpListenerException]::new(32)), 'port_held'),
        @('HttpListenerException 5 (refused)', ([System.Net.HttpListenerException]::new(5)), 'port_denied'),
        @('HttpListenerException 1234 (other)', ([System.Net.HttpListenerException]::new(1234)), 'bind_failed'),
        @('32 wrapped by PowerShell', ([System.Management.Automation.MethodInvocationException]::new('wrapped', [System.Net.HttpListenerException]::new(32))), 'port_held'),
        @('5 wrapped by PowerShell', ([System.Management.Automation.MethodInvocationException]::new('wrapped', [System.Net.HttpListenerException]::new(5))), 'port_denied'),
        @('a registration conflict, by its text', ([Exception]::new('Failed to listen: conflicts with an existing registration')), 'port_held'),
        @('anything else', ([Exception]::new('boom')), 'bind_failed')
    )
    foreach ($bc in $bindCases) {
        $gotCode = Get-SentinelBindCode $bc[1]
        Check ($gotCode -eq $bc[2]) ("the bind code for " + $bc[0] + " is " + $bc[2]) "got '$gotCode'"
    }
}

# ---- 9h. the status of an unbound door, and of no door at all
$savedDoor = $script:stopSync
$script:stopSync = @{ port = 8081; bound = $false; bindCode = 'port_held'; refused = [long]2; refusedDropped = [long]3 }
Set-StopDoorStatus
Check ($machineState.stop_port -eq 8081 -and $machineState.sentinel_ok -eq $false -and $machineState.sentinel_code -eq 'port_held' -and $machineState.sentinel_refused -eq 2 -and $machineState.sentinel_refused_dropped -eq 3) 'an unbound door reports sentinel_ok false, its bind code, its refusals and drops, and the port it would use' ("ok $($machineState.sentinel_ok), code $($machineState.sentinel_code), port $($machineState.stop_port)")
$script:stopSync = $null
Set-StopDoorStatus
Check ($machineState.stop_port -eq 0 -and $machineState.sentinel_ok -eq $false -and $machineState.sentinel_code -eq 'not_started') 'with no door made, the status says not_started, with stop_port 0'
$script:stopSync = $savedDoor

# ---- 9i. a STOP whose queue refusal throws: the stop still runs, the failure is recorded, and the STOP is handled once
$script:journal.Clear(); $script:zmcLog.Clear(); $script:rapidAt = $null; $script:axisIdle = $false
$handled9i = [long]$stopSync.handled
$code9i = Send-DoorStop
Check ($code9i -eq 202) 'the door accepts a STOP for the queue-refusal failure' "status $code9i"
$savedRemoveFn = ${function:Remove-QueuedBySentinelStop}
function Remove-QueuedBySentinelStop { throw 'injected: the queue refusal failed' }
$r9i = Invoke-SentinelStopIfRequested
Set-Item -Path function:Remove-QueuedBySentinelStop -Value $savedRemoveFn
$r9iAgain = Invoke-SentinelStopIfRequested
Check ($r9i -eq $true) 'a STOP is carried out, and the call returns true, when refusing the queue throws'
Check ($null -ne $script:rapidAt) 'RAPIDSTOP(2) is still sent after the queue refusal throws'
Check ([long]$stopSync.handled -eq ($handled9i + 1) -and (Test-StopFlag) -eq $false) 'that STOP is handled once, and the flag is down'
Check (@($script:journal | Where-Object { $_.kind -eq 'server.exception' -and $_.data.route -eq '/stop' }).Count -eq 1) 'the queue failure is recorded once, as server.exception on route /stop'
Check ($r9iAgain -eq $false) 'the STOP is not carried out a second time'

# ---- 9j. a STOP whose bookkeeping throws after the stop has run: the stop ran, it is handled once, and it is not retried
$script:journal.Clear(); $script:zmcLog.Clear(); $script:rapidAt = $null; $script:axisIdle = $false
$handled9j = [long]$stopSync.handled
$code9j = Send-DoorStop
Check ($code9j -eq 202) 'the door accepts a STOP for the bookkeeping failure' "status $code9j"
$script:savedSoftwareStop = ${function:Invoke-SoftwareStop}
function Invoke-SoftwareStop { $null = & $script:savedSoftwareStop 'sentinel' '/stop' 'sentinel_stop'; throw 'injected: the bookkeeping after the stop failed' }
$r9j = Invoke-SentinelStopIfRequested
Set-Item -Path function:Invoke-SoftwareStop -Value $script:savedSoftwareStop
$r9jAgain = Invoke-SentinelStopIfRequested
Check ($r9j -eq $true -and $null -ne $script:rapidAt) 'a STOP whose bookkeeping throws after the stop still ran: RAPIDSTOP(2) was sent, and the call returns true'
Check ([long]$stopSync.handled -eq ($handled9j + 1) -and (Test-StopFlag) -eq $false) 'that STOP is handled once'
Check (@($script:journal | Where-Object { $_.kind -eq 'server.exception' -and $_.data.route -eq '/stop' }).Count -eq 1) 'the bookkeeping failure is recorded once, as server.exception on route /stop'
Check ($r9jAgain -eq $false) 'the STOP is not retried, so no second safe_state is written for it'

# ---- 9k. the launcher's POST to the door: its own try, after the window closes, before the disarm
$launcher = (Resolve-Path (Join-Path $PSScriptRoot "../Launch-SMT-Studio.ps1")).Path
$lt = $null; $le = $null
$lAst = [System.Management.Automation.Language.Parser]::ParseFile($launcher, [ref]$lt, [ref]$le)
Check ($le.Count -eq 0) 'the launcher parses'
$doorTries = @($lAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.TryStatementAst] -and $n.Body.Extent.Text -match '/stop' }, $true))
Check ($doorTries.Count -eq 1) 'the launcher has one try that posts to the door''s /stop'
if ($doorTries.Count -eq 1) {
    $dt = $doorTries[0]
    Check ($dt.Body.Extent.Text -match '\$\(\$port \+ 1\)/stop' -and $dt.Body.Statements.Count -eq 1 -and $dt.CatchClauses.Count -ge 1) 'that try holds one POST to localhost:(port + 1)/stop, and has its own catch, so a failed POST cannot stop the rest'
    $disarmTries = @($lAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.TryStatementAst] -and $n.Body.Extent.Text -match 'api/arm\?on=0' }, $true))
    Check ($disarmTries.Count -eq 1 -and $dt.Extent.EndOffset -le $disarmTries[0].Extent.StartOffset) 'the door''s POST comes before the disarm, which is in a try of its own'
    # Only the wait on the browser's process counts ($ui in the production-cycle launcher, $uiProc in the merged one). The merged
    # launcher has another WaitForExit earlier in the file, inside Stop-Ours (the journal track's kill of a service, with a
    # timeout); taking the first WaitForExit in the file compared the door's POST with that one, so a POST moved above the browser
    # start still passed. There must be exactly one wait on the browser, and the POST must come after it.
    $waits = @($lAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Member.Extent.Text -eq 'WaitForExit' -and $n.Expression.Extent.Text -match '^\$ui(Proc)?$' }, $true))
    Check ($waits.Count -eq 1 -and $waits[0].Extent.EndOffset -le $dt.Extent.StartOffset) 'the door''s POST is in the window-close step, after the browser has exited'
}

# ---- 9l. the call sites, in the file's own syntax tree: the tick, Test-StopRequested, the top of the pass, the drain, the status route, shutdown
$topWhile = @($ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.WhileStatementAst] -and $_.Condition.Extent.Text -eq '$listener.IsListening' })[0]
Check ($null -ne $topWhile) 'the main loop, while ($listener.IsListening), is in the file'
$loopEnd = 0
if ($null -ne $topWhile) {
    $loopEnd = [int]$topWhile.Extent.EndOffset
    $tickFn = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-MachineTick' }, $true))[0]
    Check ((Find-Calls $tickFn.Body 'Invoke-SentinelStopOutside').Count -ge 1) 'Invoke-MachineTick calls Invoke-SentinelStopOutside, so a tick carries out a STOP the door accepted'
    $tsrFn = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Test-StopRequested' }, $true))[0]
    $tsrDoor = @(Find-Calls $tsrFn.Body 'Invoke-SentinelStopIfRequested')
    $tsrTake = @(Find-Calls $tsrFn.Body 'Take-OneCompletedRequest')
    Check ($tsrDoor.Count -eq 1 -and $tsrTake.Count -ge 1 -and $tsrDoor[0].Extent.StartOffset -lt $tsrTake[0].Extent.StartOffset) 'Test-StopRequested looks at the door once, before the listener, so every wait built on it does too'
    $getReady = @(Find-Calls $topWhile.Body 'Get-ReadyRequests')
    $passDoor = @(Find-Calls $topWhile.Body 'Invoke-SentinelStopOutside')
    $passOffsets = @($passDoor | ForEach-Object { [int]$_.Extent.StartOffset } | Sort-Object)
    Check ($passOffsets.Count -ge 1 -and $getReady.Count -ge 1 -and $passOffsets[0] -lt [int]$getReady[0].Extent.StartOffset) 'the main loop carries out a door STOP at the top of each pass, before it waits for requests'
    $inner = @($topWhile.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.WhileStatementAst] -and $n.Condition.Extent.Text -eq 'Test-QueuedRequest' }, $true))[0]
    Check ($null -ne $inner) 'the drain, while (Test-QueuedRequest), is in the main loop'
    if ($null -ne $inner) {
        $innerDoor = @(Find-Calls $inner.Body 'Invoke-SentinelStopOutside')
        $readAt = @($inner.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$context' -and $n.Right.Extent.Text -match 'readyRest\[0\]' }, $true))
        Check ($innerDoor.Count -ge 1 -and $readAt.Count -ge 1 -and [int]$innerDoor[0].Extent.StartOffset -lt [int]$readAt[0].Extent.StartOffset) 'the drain carries out a door STOP before it reads each queued request, so none is served after it'
    }
    Check ((Find-Calls $topWhile.Body 'Set-StopDoorStatus').Count -ge 1) 'the main loop, the status route among it, answers through Set-StopDoorStatus'
}
$shutdown = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$stopSync.run' -and $n.Right.Extent.Text -eq '$false' -and [int]$n.Extent.StartOffset -gt $loopEnd }, $true))
Check ($shutdown.Count -ge 1) 'shutdown ends the door: its loop, its listener and its runspace'

# ---- 9m. a measurement, not a check: what one press costs when the door's carry-out and /api/stop's own stop both run
$script:journal.Clear(); $script:zmcLog.Clear(); $script:rapidAt = $null; $script:axisIdle = $false
$code9m = Send-DoorStop
$tA9m = [double]$monoClock.Elapsed.TotalMilliseconds
$null = Invoke-SentinelStopIfRequested
$tB9m = [double]$monoClock.Elapsed.TotalMilliseconds
$null = Invoke-SoftwareStop 'api/stop' '/api/stop' 'software_stop'
$tC9m = [double]$monoClock.Elapsed.TotalMilliseconds
$rapid9m = @($script:zmcLog | Where-Object { $_ -eq 'RAPIDSTOP(2)' }).Count
"info: one press runs the stop twice (status $code9m): the door's carry-out took {0:N0} ms and /api/stop's own full stop took {1:N0} ms, with a ZMC stub that answers at once; RAPIDSTOP(2) was sent {2} times" -f ($tB9m - $tA9m), ($tC9m - $tB9m), $rapid9m

# ---- 9n. the best of five measured STOPs (regression review rank 20, tests-04; docs/SAFETY-RESIDUALS.md, 2026-11-06, "regression review fixes: tests")
# The checks above hold ONE sample to a bound of 250 to 1000 ms, and on a quiet machine 250 ms is the bound, so a chain that took 200 ms where it takes 7 ms passed them. Here the same two chains are
# measured five times each and the BEST sample is held to a tight bound: 10 times the baseline median, not below $tightFloorMs ms (scripts/lib/timing_bound.ps1, Get-TimingBoundMs with that factor and floor),
# with the worst sample under the 1000 ms cap and no measurement missing (Get-BestOfVerdict). A scheduler stall slows some samples; a chain that is 200 ms slower slows all of them. Both chains are then
# measured with 200 ms put back between the POST and the first board frame / RAPIDSTOP(2), and the verdict must fail on them.
$tightFloorMs = 60.0
$tightBoundMs = Get-TimingBoundMs $baseSamples 10.0 $tightFloorMs 1000.0
$bestOfN = 5
# Waits until neither board's reader has stamped a new datagram for $quietMs ms (at most 3 s), so that the next sample starts from a door that has finished the last one.
function Wait-BoardsQuiet([int]$quietMs = 150) {
    $last = $headRx.Count + $gantryRx.Count
    $since = [double]$monoClock.Elapsed.TotalMilliseconds
    $limit = $since + 3000.0
    while ([double]$monoClock.Elapsed.TotalMilliseconds -lt $limit) {
        Start-Sleep -Milliseconds 10
        $nowCount = $headRx.Count + $gantryRx.Count
        if ($nowCount -ne $last) { $last = $nowCount; $since = [double]$monoClock.Elapsed.TotalMilliseconds }
        elseif (([double]$monoClock.Elapsed.TotalMilliseconds - $since) -ge $quietMs) { return }
    }
}
# One STOP posted to the door on $port: the ms from the POST to the first board frame it caused; -1 when it was not answered 202 or no frame came in 3 s.
function Measure-DoorFirstFrameMs([int]$port) {
    Wait-BoardsQuiet
    $h = [System.Net.Http.HttpClient]::new()
    $h.Timeout = [TimeSpan]::FromSeconds(5)
    $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, "http://localhost:$port/stop")
    [void]$req.Headers.TryAddWithoutValidation('Origin', "http://localhost:$mainPort")
    $t0 = [double]$monoClock.Elapsed.TotalMilliseconds
    $task = $h.SendAsync($req)
    $answered = Wait-Task $task 3000
    $code = $(if ($answered) { [int]$task.Result.StatusCode } else { -1 })
    $first = -1.0
    $waited = 0
    while ($first -lt 0 -and $waited -lt 3000) {
        $arr = @(@($headRx.ToArray()) + @($gantryRx.ToArray()) | Where-Object { $_.t -ge $t0 } | ForEach-Object { [double]$_.t })
        if ($arr.Count -gt 0) { $first = ([double]($arr | Measure-Object -Minimum).Minimum) - $t0 } else { Start-Sleep -Milliseconds 5; $waited += 5 }
    }
    try { $h.Dispose() } catch { }
    if ($code -ne 202) { return -1.0 }
    return $first
}
# Section 6's chain once: a STOP posted $delayMs ms into Wait-AxesIdle, and the ms from the POST to RAPIDSTOP(2); -1 when the wait did not end on the STOP or the POST was not answered 202. Wait-AxesIdle
# looks for the STOP once every 50 ms, so a POST at a fixed delay always meets the same point of that cycle (50 ms into the wait the five samples were all 48 to 52 ms). The delays below meet many different points of it.
# Re-review of fix chain 2, item 9 (tests-04; docs/SAFETY-RESIDUALS.md, 2026-11-06, "re-review of fix chain 2: fixes, tests"): the five delays of rank 20 (20, 37, 54, 71 and 88 ms) met only three points of a 50 ms cycle and
# the check took the best of them, which is the sample the poll was nearly due for, so it bounded the CHAIN (about 14 ms) and not the wait for the poll: a poll of 100 ms stayed green. The eight delays below are spaced 14 ms
# (13 ms from the first to the second) over 100 ms, so that a poll of 50 ms meets all of its phases within 9 ms and a poll of up to 100 ms meets all of its phases within 14 ms, whatever the offset between the poster's
# start and the wait's start. The WORST of the eight is held to one sleep of 50 ms (as this machine times it) plus an allowance for the chain, and the period of the poll itself is read off the gaps between its IDLE queries.
$idleDelays = @(8, 22, 36, 49, 63, 77, 91, 105)
function Measure-IdleStopMs([int]$delayMs, [string]$waiter = 'Wait-AxesIdle') {
    Wait-BoardsQuiet
    $script:axisIdle = $false; $script:rapidAt = $null; $script:zmcLog.Clear(); $script:journal.Clear()
    $pI = Start-DoorPoster $delayMs
    $waitedI = & $waiter 5000
    Stop-DoorPoster $pI
    if (($null -eq $script:rapidAt) -or ($waitedI -ne $false) -or ([int]$pI.probe.code -ne 202)) { return -1.0 }
    return [double]($script:rapidAt - [double]$pI.probe.postedAt)
}
# The period of the poll of a wait ($waiter is Wait-AxesIdle or a copy of it): it runs for $runMs against axes that stay busy with nobody posting a STOP, and the median gap between the first IDLE queries of its passes
# is returned in ms (-1 when fewer than 6 passes were seen).
function Measure-PollPeriodMs([string]$waiter, [int]$runMs = 800) {
    Wait-BoardsQuiet
    $script:axisIdle = $false; $script:rapidAt = $null; $script:zmcLog.Clear(); $script:journal.Clear()
    $script:idleQueryAt.Clear()
    $null = & $waiter $runMs
    $at = @($script:idleQueryAt.ToArray())
    if ($at.Count -lt 6) { return -1.0 }
    $gaps = @()
    for ($q = 1; $q -lt $at.Count; $q++) { $gaps += [double]($at[$q] - $at[$q - 1]) }
    return [double](Get-TimingMedianMs $gaps)
}
function Format-Samples($v) { return ((@($v) | ForEach-Object { '{0:N1}' -f [double]$_ }) -join ', ') }

# The real door, five STOPs; the main thread carries each one out, as it does in production, before the next is posted.
$firstSamples = @()
for ($bo = 0; $bo -lt $bestOfN; $bo++) {
    $firstSamples += (Measure-DoorFirstFrameMs $doorPort)
    $null = Invoke-SentinelStopIfRequested
}
$firstVerdict = Get-BestOfVerdict $firstSamples $tightBoundMs 1000.0 3
Check ($firstVerdict.ok -eq $true) ('rank 20: the best of ' + $bestOfN + ' STOPs reaches a board within the tight bound of the POST, the worst within 1000 ms, no measurement missing') ("{0}; best {1:N1} ms, worst {2:N1} ms, tight bound {3:N0} ms, samples {4}" -f $firstVerdict.why, $firstVerdict.best, $firstVerdict.worst, $tightBoundMs, (Format-Samples $firstSamples))
"info: first board frame after the POST, {0} STOPs (ms): {1}; best {2:N1}, worst {3:N1}; the tight bound is {4:N0} ms (10 x the baseline median of {5:N2} ms, not below {6:N0} ms)" -f $bestOfN, (Format-Samples $firstSamples), $firstVerdict.best, $firstVerdict.worst, $tightBoundMs, (Get-TimingMedianMs $baseSamples), $tightFloorMs

# Re-review item 9: what a sleep of 50 ms costs on THIS machine (the median of nine), which is what the poll can be expected to take here; Linux gives about 51 ms, a Windows timer tick of 15.6 ms rounds it up to about 62 ms.
$sleepSamples = @()
for ($ks = 0; $ks -lt 9; $ks++) { $swK = [System.Diagnostics.Stopwatch]::StartNew(); Start-Sleep -Milliseconds 50; $sleepSamples += [double]$swK.Elapsed.TotalMilliseconds }
$sleep50Ms = Get-TimingMedianMs $sleepSamples
# The allowance for the chain and for scheduler noise. 30 ms is the tightest value that is still well clear of both sides in the runs recorded in docs/SAFETY-RESIDUALS.md (2026-11-06, "re-review of fix chain 2: fixes, tests, addendum"):
# the worst of the eight STOPs of the real poll was 46.8 to 54.4 ms (a sleep of 50 ms here takes 50.3 ms), and the worst of the eight of a poll of 100 ms can never be below about 100 - 14 + the chain, which is 94.6 ms or more there.
# The report's own suggestion, a cap of 3 x the poll (150 ms), would pass a poll of 100 ms, so it is not used.
$idleAllowanceMs = 30.0
$idleWorstBoundMs = $sleep50Ms + $idleAllowanceMs
$pollBoundMs = 1.5 * $sleep50Ms
$idleSamples = @()
foreach ($dl in $idleDelays) { $idleSamples += (Measure-IdleStopMs ([int]$dl)) }
$idleVerdict = Get-BestOfVerdict $idleSamples $tightBoundMs $idleWorstBoundMs 3
Check ($idleVerdict.ok -eq $true) ('rank 20 and re-review item 9: the best of ' + $idleDelays.Count + ' STOPs posted during Wait-AxesIdle, over a full poll, reaches RAPIDSTOP(2) within the tight bound of the POST (the chain), and the worst within one sleep of 50 ms plus the allowance (the wait for the poll)') ("{0}; best {1:N1} ms, worst {2:N1} ms, tight bound {3:N0} ms, samples {4}" -f $idleVerdict.why, $idleVerdict.best, $idleVerdict.worst, $tightBoundMs, (Format-Samples $idleSamples))
("info: RAPIDSTOP(2) after the POST during Wait-AxesIdle, {0} STOPs (ms): {1}; best {2:N1}, worst {3:N1}; the worst bound is {4:N1} ms (a sleep of 50 ms takes a median of {5:N1} ms here, plus {6:N0} ms for the chain)" -f $idleDelays.Count, (Format-Samples $idleSamples), $idleVerdict.best, $idleVerdict.worst, $idleWorstBoundMs, $sleep50Ms, $idleAllowanceMs)
$pollReal = Measure-PollPeriodMs 'Wait-AxesIdle'
Check (($pollReal -gt 0) -and ($pollReal -le $pollBoundMs)) 're-review item 9: the poll of Wait-AxesIdle takes a median of no more than 1.5 sleeps of 50 ms between passes (the wait for the poll is bounded at its source)' ("median {0:N1} ms between passes, bound {1:N1} ms" -f $pollReal, $pollBoundMs)
"info: the poll of Wait-AxesIdle: a median of {0:N1} ms between the first IDLE queries of its passes (the bound is {1:N1} ms, 1.5 x {2:N1} ms)" -f $pollReal, $pollBoundMs, $sleep50Ms

# The mutants. (1) A door that waits 200 ms before it starts the STOP: the text of the worker with a Start-Sleep put at the top of Invoke-SentinelDoor, started on a port of its own beside the real one.
$workerText = $stopSentinelWorker.ToString()
$sleepFrom = 'function Invoke-SentinelDoor([string]$source) {'
$sleepHits = ([regex]::Matches($workerText, [regex]::Escape($sleepFrom))).Count
Check ($sleepHits -eq 1) 'rank 20 mutant: the text to put a 200 ms latency into the door (the top of Invoke-SentinelDoor) is in the worker exactly once' "$sleepHits times"
if ($sleepHits -eq 1) {
    $slowWorker = [scriptblock]::Create($workerText.Replace($sleepFrom, $sleepFrom + "`n        Start-Sleep -Milliseconds 200"))
    $slowProbe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $slowProbe.Start(); $slowPort = [int]$slowProbe.LocalEndpoint.Port; $slowProbe.Stop()
    $s3 = [hashtable]::Synchronized(@{})
    foreach ($k in @($stopSync.Keys)) { $s3[$k] = $stopSync[$k] }
    $s3.port = $slowPort; $s3.run = $true; $s3.bound = $false; $s3.bindCode = ''; $s3.bindError = ''; $s3.bindTries = [long]0; $s3.pending = $null
    $s3rs = [runspacefactory]::CreateRunspace(); $s3rs.Open()
    $s3sh = [powershell]::Create(); $s3sh.Runspace = $s3rs
    [void]$s3sh.AddScript($slowWorker).AddArgument($s3)
    $s3handle = $s3sh.BeginInvoke()
    for ($i = 0; $i -lt 400 -and -not $s3.bound; $i++) { Start-Sleep -Milliseconds 10 }
    Check ([bool]$s3.bound) 'rank 20 mutant: the door with 200 ms put back before its STOP binds its own port' ([string]$s3.bindError)
    if ($s3.bound) {
        $slowSamples = @()
        for ($bo3 = 0; $bo3 -lt $bestOfN; $bo3++) { $slowSamples += (Measure-DoorFirstFrameMs $slowPort) }
        $slowVerdict = Get-BestOfVerdict $slowSamples $tightBoundMs 1000.0 3
        Check (($slowVerdict.ok -eq $false) -and ($slowVerdict.best -ge 150.0)) 'rank 20 mutant: with 200 ms put back between the POST and the first board frame the best-of check FAILS (the single-sample bound of 250 ms would have passed it)' ("{0}; best {1:N1} ms, samples {2}" -f $slowVerdict.why, $slowVerdict.best, (Format-Samples $slowSamples))
    }
    $s3.run = $false
    $s3exit = $s3handle.AsyncWaitHandle.WaitOne(5000)
    Check $s3exit 'rank 20 mutant: the slow door''s runspace ends after its shutdown (an event wait of up to 5 s)'
    try { $s3sh.Dispose() } catch { }
    try { $s3rs.Close() } catch { }
}
# (2) RAPIDSTOP(2) 200 ms late: the ZMC stand-in waits before it stamps the command.
$script:injectRapidMs = 200
$lateSamples = @()
foreach ($dl3 in $idleDelays) { $lateSamples += (Measure-IdleStopMs ([int]$dl3)) }
$script:injectRapidMs = 0
$lateVerdict = Get-BestOfVerdict $lateSamples $tightBoundMs $idleWorstBoundMs 3
Check (($lateVerdict.ok -eq $false) -and ($lateVerdict.best -ge 150.0)) 'rank 20 mutant: with RAPIDSTOP(2) 200 ms late the best-of check FAILS (the 250 ms single-sample bound would have passed it)' ("{0}; best {1:N1} ms, samples {2}" -f $lateVerdict.why, $lateVerdict.best, (Format-Samples $lateSamples))

# (3) Re-review item 9: a poll of 100 ms instead of 50. The text of the server's own Wait-AxesIdle, with its name changed and its one Start-Sleep of 50 ms made 100, is defined beside the real one and run through the same two measurements:
# the period of its poll, and the eight STOPs over a full poll. The old five delays and the 1000 ms cap passed it (worst 81 ms against 50 ms in the report); both new checks must fail it.
$waitFn = @($top | Where-Object { ($_ -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($_.Name -eq 'Wait-AxesIdle') })
$waitFnText = $(if ($waitFn.Count -eq 1) { [string]$waitFn[0].Extent.Text } else { '' })
$pollFrom = 'Start-Sleep -Milliseconds 50'
$pollNameFrom = 'function Wait-AxesIdle('
$pollHits = ([regex]::Matches($waitFnText, [regex]::Escape($pollFrom))).Count
$pollNameHits = ([regex]::Matches($waitFnText, [regex]::Escape($pollNameFrom))).Count
Check (($pollHits -eq 1) -and ($pollNameHits -eq 1)) 're-review item 9 mutant: the text to make the poll 100 ms (the one Start-Sleep of 50 ms of Wait-AxesIdle, and its name) is in the function exactly once' "$pollHits sleeps, $pollNameHits names"
if (($pollHits -eq 1) -and ($pollNameHits -eq 1)) {
    . ([scriptblock]::Create($waitFnText.Replace($pollNameFrom, 'function Wait-AxesIdleSlowPoll(').Replace($pollFrom, 'Start-Sleep -Milliseconds 100')))
    $pollSlow = Measure-PollPeriodMs 'Wait-AxesIdleSlowPoll'
    Check ($pollSlow -gt $pollBoundMs) 're-review item 9 mutant: with the poll at 100 ms the poll-period check FAILS' ("median {0:N1} ms between passes, bound {1:N1} ms" -f $pollSlow, $pollBoundMs)
    $pollSamples = @()
    foreach ($dl4 in $idleDelays) { $pollSamples += (Measure-IdleStopMs ([int]$dl4) 'Wait-AxesIdleSlowPoll') }
    $pollVerdict = Get-BestOfVerdict $pollSamples $tightBoundMs $idleWorstBoundMs 3
    Check (($pollVerdict.ok -eq $false) -and ($pollVerdict.worst -ge $idleWorstBoundMs)) 're-review item 9 mutant: with the poll at 100 ms the eight STOPs over a full poll FAIL the worst bound (the old five delays and the 1000 ms cap passed it)' ("{0}; best {1:N1} ms, worst {2:N1} ms, worst bound {3:N1} ms, samples {4}" -f $pollVerdict.why, $pollVerdict.best, $pollVerdict.worst, $idleWorstBoundMs, (Format-Samples $pollSamples))
    "info: with the poll at 100 ms: a median of {0:N1} ms between passes, STOPs (ms): {1}" -f $pollSlow, (Format-Samples $pollSamples)
}

# ================================ 7. the listener closes on shutdown ================================
$stopSync.run = $false
$exited = $doorHandle.AsyncWaitHandle.WaitOne(5000)
Check $exited "the door's runspace ends after shutdown (an event wait of up to 5 s)"
Check ($stopSync.bound -eq $false) "the door reports itself not bound after shutdown"
$listening = $true
try { $c = [System.Net.Sockets.TcpClient]::new('127.0.0.1', $doorPort); $c.Close() } catch { $listening = $false }
Check (-not $listening) "nothing listens on the door's port after shutdown"
try { $doorSh.Dispose() } catch { }
try { $doorRs.Close() } catch { }
try { $pshell.Dispose() } catch { }
try { $prs.Close() } catch { }
$sink.run = $false
Start-Sleep -Milliseconds 100
foreach ($r in $rxShells) { try { $r.runspace.Close() } catch { } }
try { $headBoard.Close() } catch { }
try { $gantryBoard.Close() } catch { }
try { $baseSender.Close() } catch { }

"$($script:total - $script:fails) of $($script:total) checks passed, $($script:fails) failed"
"failures: $($script:fails)"
exit [int]($script:fails -ne 0)
