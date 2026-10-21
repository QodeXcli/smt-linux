# Offline test of the main request loop in webui-server.ps1 (production-cycle plan step 7), run
# for real: the loop's while statement is taken from the file and run over a real HttpListener
# on localhost:18743. Checked: the tick runs while the server is idle; requests are served while
# the ticks run; a tick that throws does not end the loop; a request that a wait left pending
# (no request had arrived) is served by the next pass; a STOP queued with others is served first, and a jog queued ahead of
# that STOP is refused as superseded, not refused busy and not run; a failed request is answered 500 and stops the
# machine only while a run is active, and that cycle-fault stop is entered before the 500 is started (read on the
# loop's own thread, not from the client's clock). In this file the probe's check and the slow status handler's watch
# (both checked below) find no STOP: the STOP queued with that poll is served by the drain before the handler starts.
# A wait that takes a request and answers it (a STOP served by the park, the bottom-camera move or the purge) is
# checked in test_stop_during_waits.ps1, not here.
# The order cases that need arm, reset and feeder handlers are in test_stop_order.ps1. The handlers' hardware
# calls and the stop core are stand-ins that only record. The stop's own safe_state record is written inside the real
# Invoke-Stop, which this file replaces, so that record is not checked here. test_stop_core.ps1 checks that record (one per
# stop, with the caller's cause) for the stop core's other causes, such as move_timeout; no test runs the cycle_fault cause.
# Moves nothing.
#
#   pwsh -NoProfile -File scripts/test_main_loop_tick.ps1
param(
    [string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"),
    [int]$Port = 18743
)
$ErrorActionPreference = 'Stop'
# Windows PowerShell 5.1 does not load System.Net.Http by default (PowerShell 7 does).
Add-Type -AssemblyName System.Net.Http
# The queued requests must each open a connection; the default is two per host.
[System.Net.ServicePointManager]::DefaultConnectionLimit = 1000
$t = $null; $e = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Server, [ref]$t, [ref]$e)
$top = $ast.EndBlock.Statements
# Every top-level function is taken from the file; the ones this test replaces are defined below.
$defs = ($top | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$stateNames = 'machineState', 'journalRoute', 'journalReq', 'journalSync', 'journalStopReq', 'pendingCtx', 'readyRest', 'readyMax', 'requestWaitMs', 'runActive', 'busyWhat', 'idleWaitOutcome', 'blowOpen'
$stateNames += 'boardInit', 'boardInitGraceMs', 'gantrySilentMs', 'streamRecorded', 'stateSaved', 'jsonAtomicBeforeSwap'  # plan step 9: the supervision and state-file state (webui-server.ps1)
$state = ($top | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $stateNames -contains ($_.Left.VariablePath.UserPath -replace '^script:', '') } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$loop = $top | Where-Object { $_ -is [System.Management.Automation.Language.WhileStatementAst] } | Select-Object -Last 1
if ($null -eq $loop -or $state.Length -eq 0 -or $defs.Length -eq 0) { "FAIL could not extract the main loop from $Server"; exit 1 }
. ([scriptblock]::Create($defs)); . ([scriptblock]::Create($state))

$webuiDir = (Resolve-Path (Join-Path $PSScriptRoot "../webui")).Path
$Port = $Port
$script:served = New-Object System.Collections.ArrayList
$script:stopCalls = New-Object System.Collections.ArrayList
$script:probeResult = $null
$script:probeStops = New-Object System.Collections.ArrayList
$sync = [hashtable]::Synchronized(@{
    ticks = 0; tickErrors = 0; blocked = $false; gate = 'open'; throwTicks = $false; boom = $false
    runActive = $false; probe = ''; slow = $false; done = $false; timedOut = $false; clientError = ''; started = [DateTime]::UtcNow
    faultRecorded = $false; answerStatusAtStop = -2
})

# ---- stand-ins: they record, and reach no hardware.
function Sync-Hardware-State {
    if ($sync.boom) { throw "injected request failure" }
    if ($script:journalRoute -eq '/api/status') {
        [void]$script:served.Add('/api/status')
        if ($sync.slow) {
            # What a long handler does while it holds the thread: it watches for STOP (Test-StopRequested).
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            while ($sw.ElapsedMilliseconds -lt 300) { [void]$script:probeStops.Add([bool](Test-StopRequested)); [System.Threading.Thread]::Sleep(5) }
        }
    }
}
function Get-JournalStatus { return @{} }
function Invoke-SoftwareStop([string]$via = "", [string]$path = "") { [void]$script:served.Add('/api/stop') }
# A cycle-fault stop takes 300 ms to record here. The loop starts the 500 answer only after the stop has been entered (plan
# step 7), so the answer's status is still the default 200 when this stub is entered. The stub reads that status on the
# loop's own thread: the check does not depend on how long the client thread takes to read the answer, and a 500 sent
# before the stop shows 500 here, whatever the client does.
# ⚠ Not a safety function. Standing residuals: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a head Z lift unproven.
function Invoke-Stop([string]$reason, [string]$cause = 'other', [string]$via = '') {
    if ($cause -eq 'cycle_fault') {
        try { $sync.answerStatusAtStop = [int]$response.StatusCode } catch { $sync.answerStatusAtStop = -3 }
        [System.Threading.Thread]::Sleep(300)
    }
    [void]$script:stopCalls.Add(@($reason, $cause))
    if ($cause -eq 'cycle_fault') { $sync.faultRecorded = $true }
}
# The tick: counts itself, can hold a pass, can throw, and can run one wait. It also stops the
# listener after 30 s, which is a failure; the client stops it when it is done.
function Invoke-MachineTick {
    $sync.ticks = $sync.ticks + 1
    $script:runActive = [bool]$sync.runActive
    if ($sync.gate -eq 'closed') {
        $sync.blocked = $true
        while ($sync.gate -eq 'closed') { [System.Threading.Thread]::Sleep(5) }
        $sync.blocked = $false
    }
    if ($sync.throwTicks) { $sync.tickErrors = $sync.tickErrors + 1; throw "injected tick failure" }
    if ($sync.probe -eq 'arm') {
        # A wait that finds no STOP returns false and leaves its request pending.
        $script:probeResult = Test-StopRequested
        $sync.probe = 'armed'
    }
    if ($sync.done -or ([DateTime]::UtcNow - $sync.started).TotalSeconds -gt 30) {
        if (-not $sync.done) { $sync.timedOut = $true }
        try { $listener.Stop() } catch {}
    }
}

# ---- the client, in a runspace of its own: it records what it sees and sets done when it ends.
$client = {
    param($port, $sync, $listener)
    Add-Type -AssemblyName System.Net.Http
    $h = New-Object System.Net.Http.HttpClient
    $h.Timeout = [TimeSpan]::FromSeconds(10)
    $base = "http://localhost:$port"
    try {
        # 1. Idle: no request, and the tick keeps running.
        $t0 = $sync.ticks
        [System.Threading.Thread]::Sleep(600)
        $sync.idleTicks = $sync.ticks - $t0
        # 2. A status poll, answered while the ticks run.
        $r = $h.GetAsync("$base/api/status").Result
        $sync.statusCode = [int]$r.StatusCode
        $sync.statusBody = $r.Content.ReadAsStringAsync().Result
        # 3. A path nothing serves.
        $r = $h.GetAsync("$base/no-such-page").Result
        $sync.notFoundCode = [int]$r.StatusCode
        # 4. A STOP.
        $r = $h.PostAsync("$base/api/stop", $null).Result
        $sync.stopCode = [int]$r.StatusCode
        # 5. Ticks that throw: the requests are still answered.
        $sync.throwTicks = $true
        [System.Threading.Thread]::Sleep(150)
        $r = $h.GetAsync("$base/api/status").Result
        $sync.throwCode1 = [int]$r.StatusCode
        $r = $h.GetAsync("$base/api/status").Result
        $sync.throwCode2 = [int]$r.StatusCode
        $sync.throwTicks = $false
        # 6. A request that fails: 500 whether or not a run is active; a stop only while one is.
        $sync.boom = $true
        $r = $h.GetAsync("$base/api/status").Result
        $sync.boomCode = [int]$r.StatusCode
        # The tick copies the flag into the server once per pass, so wait for one pass after it.
        $sync.runActive = $true
        $t1 = $sync.ticks
        $waited = 0
        while ($sync.ticks -eq $t1 -and $waited -lt 5000) { [System.Threading.Thread]::Sleep(5); $waited += 5 }
        $r = $h.GetAsync("$base/api/status").Result
        $sync.boomActiveCode = [int]$r.StatusCode
        $sync.runActive = $false
        $sync.boom = $false
        # 7. A wait that took no request leaves it pending; the next pass serves that request.
        $sync.probe = 'arm'
        $waited = 0
        while ($sync.probe -ne 'armed' -and $waited -lt 5000) { [System.Threading.Thread]::Sleep(5); $waited += 5 }
        $r = $h.GetAsync("$base/api/status").Result
        $sync.probeCode = [int]$r.StatusCode
        $sync.probeBody = $r.Content.ReadAsStringAsync().Result
        # 8. Queued together while the tick holds the pass: a status poll that starts a long wait,
        #    then a jog, then a STOP. The STOP is served first. The jog arrived before the STOP, so it
        #    is refused as superseded by it, and is not run.
        $sync.gate = 'closed'
        $waited = 0
        while (-not $sync.blocked -and $waited -lt 5000) { [System.Threading.Thread]::Sleep(5); $waited += 5 }
        $sync.slow = $true
        $tStatus = $h.GetAsync("$base/api/status")
        [System.Threading.Thread]::Sleep(40)
        $tJog = $h.PostAsync("$base/api/jog?axis=x&mm=1", $null)
        [System.Threading.Thread]::Sleep(40)
        $tStop = $h.PostAsync("$base/api/stop", $null)
        [System.Threading.Thread]::Sleep(150)
        $sync.gate = 'open'
        $r = $tStatus.Result; $sync.queueStatusCode = [int]$r.StatusCode
        $r = $tJog.Result; $sync.jogCode = [int]$r.StatusCode; $sync.jogBody = $r.Content.ReadAsStringAsync().Result
        $r = $tStop.Result; $sync.queueStopCode = [int]$r.StatusCode
        $sync.slow = $false
    } catch {
        $sync.clientError = [string]$_
    } finally {
        $sync.done = $true
        # The loop ends when the listener stops. Stopping it here also ends the loop when no tick
        # runs, so a missing tick is a failed check, not a hang.
        try { $listener.Stop() } catch {}
    }
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://localhost:$Port/")
$listener.Start()
$rs = [runspacefactory]::CreateRunspace()
$rs.Open()
$ps = [powershell]::Create()
$ps.Runspace = $rs
[void]$ps.AddScript($client).AddArgument($Port).AddArgument($sync).AddArgument($listener)
$handle = $ps.BeginInvoke()

# The loop itself, exactly as the file has it.
$loopError = $null
try { . ([scriptblock]::Create($loop.Extent.Text)) } catch { $loopError = $_ }
[void]$ps.EndInvoke($handle)
$ps.Dispose()
$rs.Close()
try { $listener.Close() } catch {}

$fails = 0
function Check([bool]$ok, [string]$pass, [string]$fail) {
    if ($ok) { "PASS $pass" } else { "FAIL $fail"; $script:fails++ }
}
$statusCount = @($script:served | Where-Object { $_ -eq '/api/status' }).Count
$stopServed = @($script:served | Where-Object { $_ -eq '/api/stop' }).Count
$tail = @($script:served | Select-Object -Last 2)
$statusHasArmed = $false
try { $statusHasArmed = (@(($sync.statusBody | ConvertFrom-Json).PSObject.Properties.Name) -contains 'armed') } catch {}

Check ($null -eq $loopError -and -not $sync.timedOut -and $sync.clientError -eq '') "the loop ends only when the listener is stopped, and no error leaves it" "the loop failed: loop=[$loopError] client=[$($sync.clientError)] timedOut=$($sync.timedOut)"
Check ($sync.idleTicks -ge 5) "idle: the tick ran $($sync.idleTicks) times in 600 ms with no request" "idle: the tick ran only $($sync.idleTicks) times in 600 ms"
Check ($sync.statusCode -eq 200 -and $statusHasArmed) "a status poll is answered 200 with the machine state, while the ticks run" "status poll: code $($sync.statusCode), state present $statusHasArmed"
Check ($sync.notFoundCode -eq 404) "an unknown path is answered 404" "unknown path: code $($sync.notFoundCode)"
Check ($sync.stopCode -eq 200) "a STOP is answered 200" "STOP: code $($sync.stopCode)"
Check ($sync.tickErrors -ge 1 -and $sync.throwCode1 -eq 200 -and $sync.throwCode2 -eq 200) "ticks that throw ($($sync.tickErrors) of them) do not end the loop: requests are still answered 200" "throwing ticks: errors $($sync.tickErrors), codes $($sync.throwCode1) and $($sync.throwCode2)"
Check ($sync.boomCode -eq 500 -and $sync.boomActiveCode -eq 500) "a request that fails is answered 500" "failed request: codes $($sync.boomCode) and $($sync.boomActiveCode)"
Check ($script:stopCalls.Count -eq 1 -and $script:stopCalls[0][0] -eq 'server error in /api/status' -and $script:stopCalls[0][1] -eq 'cycle_fault') "a failed request stops the machine only while a run is active (one stop, as a cycle fault)" "stops recorded: $($script:stopCalls.Count) $(@($script:stopCalls | ForEach-Object { $_ -join '/' }) -join '; ')"
# The stop stub above reads the answer's status when the stop is entered, and records a cycle_fault stop there.
Check ($sync.answerStatusAtStop -eq 200 -and $sync.faultRecorded -eq $true) "the cycle-fault stop is entered before the 500 answer is started, and recorded" "the 500 answer was started before the cycle-fault stop was entered (status $($sync.answerStatusAtStop) when it was entered)"
Check ($script:probeResult -eq $false -and $sync.probeCode -eq 200 -and $sync.probeBody -match 'armed') "a request that a wait left pending is served by the next pass, answered 200" "pending request: wait result $($script:probeResult), code $($sync.probeCode)"
Check (@($script:probeStops).Count -gt 0 -and @($script:probeStops | Where-Object { $_ }).Count -eq 0) "the slow status handler's watch served no STOP ($(@($script:probeStops).Count) checks, none returned one)" "the slow status handler's watch served a STOP in $(@($script:probeStops | Where-Object { $_ }).Count) of $(@($script:probeStops).Count) checks"
Check ($statusCount -eq 5) "each status poll is served exactly once (5 of 5: idle, two while ticks throw, the pending one, the queued one)" "status polls served $statusCount, expected 5"
Check ($stopServed -eq 2) "each STOP is served exactly once (2 of 2)" "STOPs served $stopServed, expected 2"
Check ($sync.queueStatusCode -eq 200 -and $sync.queueStopCode -eq 200 -and $tail.Count -eq 2 -and $tail[0] -eq '/api/stop' -and $tail[1] -eq '/api/status') "queued together, the STOP is served before the status poll that queued ahead of it" "queued order: last served [$($tail -join ', ')], codes $($sync.queueStatusCode) and $($sync.queueStopCode)"
Check ($sync.jogBody -match 'Superseded by a STOP that arrived after it' -and -not (@($script:served) -contains '/api/jog')) "a jog queued ahead of a STOP in the same batch is refused as superseded by it, and is not run" "queued jog: code $($sync.jogCode), body [$($sync.jogBody)]"
"failures: $fails"
exit [int]($fails -ne 0)
