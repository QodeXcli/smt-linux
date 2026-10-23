# Offline test of the order in which the main request loop serves requests that are queued together
# (production-cycle plan step 7, review of 2026-10-19), run for real: the loop's while statement is
# taken from webui-server.ps1 and run over a real HttpListener on localhost:18745. The handlers of
# /api/arm, /api/datum/reset, /api/feeder/advance, /api/jog and /api/stop are the server's own, and
# their own Test-Armed is the real one. What they would send to the controllers is stood in for by
# recorders, so nothing reaches hardware. The gantry board's and the head board's send functions (Send-Gantry-Udp,
# Send-Head-Udp) and the ZMC's call (Zmc-Exec, the only path to ZMC_Execute) are replaced too, so no frame is sent
# through them and no ZMC command is sent. The feeder worker runspace is started only by the server's own top level, which this test does not run, so
# no socket of its own sends. The last check fails if any of them recorded a frame or command, so a handler that
# transmitted through them would be seen. Checked: a state-changing request that
# arrived before a STOP is refused as superseded and is not run (arm, reset, feeder advance, jog). A disarm
# is STOP-class (Test-IsStopRequest) and is served, not refused: case D shows an arm superseded by a later
# disarm. A STOP queued behind a long handler is served while requests are still queued behind that handler; a
# jog queued behind a long handler with no STOP is refused busy by that wait.
#
#   pwsh -NoProfile -File scripts/test_stop_order.ps1
param(
    [string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"),
    [int]$Port = 18745
)
$ErrorActionPreference = 'Stop'
# Windows PowerShell 5.1 does not load System.Net.Http by default (PowerShell 7 does).
Add-Type -AssemblyName System.Net.Http
# The queued requests must each open a connection; the default is two per host.
[System.Net.ServicePointManager]::DefaultConnectionLimit = 1000
$t = $null; $e = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Server, [ref]$t, [ref]$e)
$top = $ast.EndBlock.Statements
$defs = ($top | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$stateNames = 'machineState', 'journalRoute', 'journalReq', 'journalSync', 'journalStopReq', 'pendingCtx', 'readyRest', 'readyMax', 'requestWaitMs', 'runActive', 'busyWhat', 'idleWaitOutcome', 'blowOpen'
$stateNames += 'boardInit', 'boardInitGraceMs', 'gantrySilentMs', 'streamRecorded', 'stateSaved', 'jsonAtomicBeforeSwap'  # plan step 9: the supervision and state-file state (webui-server.ps1)
$state = ($top | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $stateNames -contains ($_.Left.VariablePath.UserPath -replace '^script:', '') } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$loop = $top | Where-Object { $_ -is [System.Management.Automation.Language.WhileStatementAst] } | Select-Object -Last 1
if ($null -eq $loop -or $state.Length -eq 0 -or $defs.Length -eq 0) { "FAIL could not extract the main loop from $Server"; exit 1 }
. ([scriptblock]::Create($defs)); . ([scriptblock]::Create($state))
$Port = $Port
$script:served = New-Object System.Collections.ArrayList
$script:probeStops = New-Object System.Collections.ArrayList
$sync = [hashtable]::Synchronized(@{
    gate = 'open'; blocked = $false; slow = $false; slowStarted = $false; remainingAtStop = -1
    done = $false; timedOut = $false; clientError = ''; started = [DateTime]::UtcNow
})
$machineState.armed = $false
$machineState.gantry_enabled = $false
$machineState.datum_set = $false

# ---- stand-ins: they record, and reach no hardware. The real handlers call them.
function Sync-Hardware-State {
    if ($script:journalRoute -eq '/api/status') {
        [void]$script:served.Add('/api/status')
        if ($sync.slow) {
            # What a long handler does while it holds the thread: it watches for STOP (Test-StopRequested).
            $sync.slowStarted = $true
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            while ($sw.ElapsedMilliseconds -lt 300) {
                $r = [bool](Test-StopRequested)
                [void]$script:probeStops.Add($r)
                if ($r) { $sync.remainingAtStop = [int]$script:readyRest.Count }
                [System.Threading.Thread]::Sleep(5)
            }
        }
    }
}
function Get-JournalStatus { return @{} }
function Invoke-SoftwareStop([string]$via = "", [string]$path = "") { [void]$script:served.Add('/api/stop') }
function Invoke-Stop([string]$reason, [string]$cause = 'other', [string]$via = '') { }
function Invoke-Arm { [void]$script:served.Add('ARM-RUN'); $machineState.armed = $true; $machineState.gantry_enabled = $true }
function Invoke-GantryHome([object[]]$axes) { [void]$script:served.Add('HOME-RUN'); return @{ err = "" } }
function Test-SwitchHomeAvailable { return $true }
function Get-HomingBlockers { return @() }
function Test-GantryBoardReachable { return $true }
function Test-GantryBoardLive { return $true }
function Add-FeederStroke([int]$fd, [int]$intervalMs) { [void]$script:served.Add('FEEDER-RUN'); return $true }
# Every send to a controller is a recorder: the gantry board's and the head board's send functions, and the ZMC's call.
# None of them sends a frame or calls the ZMC here, and the check after the loop fails if any of them was called.
$script:transmitted = New-Object System.Collections.ArrayList
function Send-Gantry-Udp([string]$c) { [void]$script:transmitted.Add("GANTRY:" + $c); return $true }
function Send-Head-Udp([string]$c) { [void]$script:transmitted.Add("HEAD:" + $c); return $true }
function Zmc-Exec([string]$c) { [void]$script:transmitted.Add("ZMC:" + $c); return "" }
# The tick: it holds the pass while the client queues requests together, and it stops the listener
# after 30 s, which is a failure; the client stops it when it is done.
function Invoke-MachineTick {
    if ($sync.gate -eq 'closed') {
        $sync.blocked = $true
        while ($sync.gate -eq 'closed') { [System.Threading.Thread]::Sleep(5) }
        $sync.blocked = $false
    }
    if ($sync.done -or ([DateTime]::UtcNow - $sync.started).TotalSeconds -gt 30) {
        if (-not $sync.done) { $sync.timedOut = $true }
        try { $listener.Stop() } catch {}
    }
}

# ---- the client, in a runspace of its own: it queues each set of requests while the pass is held,
# then lets the pass take them together, and records each answer.
$client = {
    param($port, $sync, $listener)
    Add-Type -AssemblyName System.Net.Http
    $h = New-Object System.Net.Http.HttpClient
    $h.Timeout = [TimeSpan]::FromSeconds(10)
    $base = "http://localhost:$port"
    function Hold-Pass {
        $sync.gate = 'closed'
        $waited = 0
        while (-not $sync.blocked -and $waited -lt 5000) { [System.Threading.Thread]::Sleep(5); $waited += 5 }
    }
    function Answer($task) {
        $r = $task.Result
        return @{ code = [int]$r.StatusCode; body = [string]$r.Content.ReadAsStringAsync().Result }
    }
    try {
        # A. ARM on=1, then STOP, queued together: the arm arrived first, so it is refused and not run.
        Hold-Pass
        $tArm = $h.PostAsync("$base/api/arm?on=1", $null)
        [System.Threading.Thread]::Sleep(40)
        $tStop = $h.PostAsync("$base/api/stop", $null)
        [System.Threading.Thread]::Sleep(150)
        $sync.gate = 'open'
        $sync.A_arm = Answer $tArm
        $sync.A_stop = Answer $tStop

        # B. A datum reset, then STOP: the reset would arm and home the gantry, so it is refused and not run.
        Hold-Pass
        $tReset = $h.PostAsync("$base/api/datum/reset", $null)
        [System.Threading.Thread]::Sleep(40)
        $tStop = $h.PostAsync("$base/api/stop", $null)
        [System.Threading.Thread]::Sleep(150)
        $sync.gate = 'open'
        $sync.B_reset = Answer $tReset
        $sync.B_stop = Answer $tStop

        # C. ARM on=1, a feeder advance, then STOP: neither the arm nor the feeder stroke runs.
        Hold-Pass
        $tArm = $h.PostAsync("$base/api/arm?on=1", $null)
        [System.Threading.Thread]::Sleep(20)
        $tFeed = $h.PostAsync("$base/api/feeder/advance?id=3", $null)
        [System.Threading.Thread]::Sleep(20)
        $tStop = $h.PostAsync("$base/api/stop", $null)
        [System.Threading.Thread]::Sleep(150)
        $sync.gate = 'open'
        $sync.C_arm = Answer $tArm
        $sync.C_feed = Answer $tFeed
        $sync.C_stop = Answer $tStop

        # D. ARM on=1, then a disarm (no on=1), queued together: the arm is superseded by the later disarm.
        Hold-Pass
        $tArm = $h.PostAsync("$base/api/arm?on=1", $null)
        [System.Threading.Thread]::Sleep(40)
        $tDisarm = $h.PostAsync("$base/api/arm", $null)
        [System.Threading.Thread]::Sleep(150)
        $sync.gate = 'open'
        $sync.D_arm = Answer $tArm
        $sync.D_disarm = Answer $tDisarm

        # E. A STOP posted during a long handler, with ten status polls queued behind that handler: the
        # STOP is served on the first call after it arrives, so polls are still queued when it is served.
        Hold-Pass
        $sync.slow = $true
        $sync.slowStarted = $false
        $sync.remainingAtStop = -1
        $tSlow = $h.GetAsync("$base/api/status")
        $polls = @()
        for ($i = 0; $i -lt 10; $i++) { $polls += ,$h.GetAsync("$base/api/status?i=$i") }
        [System.Threading.Thread]::Sleep(40)
        $sync.gate = 'open'
        $waited = 0
        while (-not $sync.slowStarted -and $waited -lt 5000) { [System.Threading.Thread]::Sleep(2); $waited += 2 }
        [System.Threading.Thread]::Sleep(20)
        $tStop = $h.PostAsync("$base/api/stop", $null)
        $sync.E_stop = Answer $tStop
        $sync.E_slow = Answer $tSlow
        $sync.E_polls = @($polls | ForEach-Object { Answer $_ } | Where-Object { $_.code -eq 200 }).Count
        $sync.slow = $false

        # F. A jog, then STOP, queued behind a long handler: the jog arrived first, so it is refused as
        # superseded. It is not refused busy, and it is not run.
        Hold-Pass
        $sync.slow = $true
        $sync.slowStarted = $false
        $tSlow = $h.GetAsync("$base/api/status")
        [System.Threading.Thread]::Sleep(40)
        $tJog = $h.PostAsync("$base/api/jog?axis=x&mm=1", $null)
        [System.Threading.Thread]::Sleep(40)
        $tStop = $h.PostAsync("$base/api/stop", $null)
        [System.Threading.Thread]::Sleep(150)
        $sync.gate = 'open'
        $sync.F_jog = Answer $tJog
        $sync.F_stop = Answer $tStop
        $sync.F_slow = Answer $tSlow
        $sync.slow = $false

        # G. A jog queued behind a long handler, and no STOP: the wait refuses it busy.
        Hold-Pass
        $sync.slow = $true
        $sync.slowStarted = $false
        $tSlow = $h.GetAsync("$base/api/status")
        [System.Threading.Thread]::Sleep(40)
        $tJog = $h.PostAsync("$base/api/jog?axis=x&mm=1", $null)
        [System.Threading.Thread]::Sleep(150)
        $sync.gate = 'open'
        $sync.G_jog = Answer $tJog
        $sync.G_slow = Answer $tSlow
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
function Served([string]$what) { return (@($script:served) -contains $what) }
function Errored($ans, [string]$text) { return ($null -ne $ans -and ([string]$ans.body).Contains($text)) }
function Armed($ans) {
    try { return ([bool](($ans.body | ConvertFrom-Json).armed)) } catch { return $true }
}

Check ($null -eq $loopError -and -not $sync.timedOut -and $sync.clientError -eq '') "the loop ends only when the listener is stopped, and no error leaves it" "the loop failed: loop=[$loopError] client=[$($sync.clientError)] timedOut=$($sync.timedOut)"

Check ((Errored $sync.A_arm "Superseded by a STOP that arrived after it") -and -not (Served 'ARM-RUN') -and -not (Armed $sync.A_stop)) "[arm on=1, STOP]: the arm is refused as superseded, not run, and the machine is not armed after the STOP" "[arm on=1, STOP]: arm code $($sync.A_arm.code) body [$($sync.A_arm.body)], ARM-RUN served: $(Served 'ARM-RUN'), armed after STOP: $(Armed $sync.A_stop)"
Check ($sync.A_stop.code -eq 200 -and (Served '/api/stop')) "[arm on=1, STOP]: the STOP is answered 200 and served" "[arm on=1, STOP]: STOP code $($sync.A_stop.code), served: $(Served '/api/stop')"
Check ((Errored $sync.B_reset "Superseded by a STOP that arrived after it") -and -not (Served 'ARM-RUN') -and -not (Served 'HOME-RUN') -and $sync.B_stop.code -eq 200) "[reset, STOP]: the reset is refused as superseded, and neither arms nor homes the gantry" "[reset, STOP]: reset body [$($sync.B_reset.body)], ARM-RUN $(Served 'ARM-RUN'), HOME-RUN $(Served 'HOME-RUN'), STOP code $($sync.B_stop.code)"
Check ((Errored $sync.C_feed "Superseded by a STOP that arrived after it") -and -not (Served 'FEEDER-RUN') -and -not (Served 'ARM-RUN') -and $sync.C_stop.code -eq 200) "[arm on=1, feeder advance, STOP]: neither the arm nor the feeder stroke runs, so no feeder frame is sent" "[arm on=1, feeder advance, STOP]: feed body [$($sync.C_feed.body)], FEEDER-RUN $(Served 'FEEDER-RUN'), ARM-RUN $(Served 'ARM-RUN'), STOP code $($sync.C_stop.code)"
Check ((Errored $sync.D_arm "Superseded by a STOP that arrived after it") -and -not (Served 'ARM-RUN') -and $sync.D_disarm.code -eq 200 -and -not (Armed $sync.D_disarm)) "[arm on=1, disarm]: the arm is superseded, and the machine ends disarmed" "[arm on=1, disarm]: arm body [$($sync.D_arm.body)], ARM-RUN $(Served 'ARM-RUN'), disarm code $($sync.D_disarm.code), armed $(Armed $sync.D_disarm)"
Check ($sync.E_stop.code -eq 200 -and $sync.remainingAtStop -ge 3) "a STOP posted during a long handler is served while $($sync.remainingAtStop) of ten queued polls are still waiting, so it does not queue behind them" "a STOP posted during a long handler was served with $($sync.remainingAtStop) polls still queued (expected at least 3); STOP code $($sync.E_stop.code)"
Check ($sync.E_slow.code -eq 200 -and $sync.E_polls -eq 10) "the status polls queued behind that handler are all answered 200 ($($sync.E_polls) of 10)" "queued polls: handler code $($sync.E_slow.code), answered $($sync.E_polls) of 10"
Check ((Errored $sync.F_jog "Superseded by a STOP that arrived after it") -and $sync.F_stop.code -eq 200 -and $sync.F_slow.code -eq 200) "[slow status, jog, STOP]: the jog that arrived before the STOP is refused as superseded, not run and not refused busy" "[slow status, jog, STOP]: jog body [$($sync.F_jog.body)], STOP code $($sync.F_stop.code)"
Check ((Errored $sync.G_jog "Busy: the gantry is") -and $sync.G_slow.code -eq 200) "[slow status, jog] with no STOP: the jog is refused busy by the wait, and is not run" "[slow status, jog]: jog body [$($sync.G_jog.body)], status code $($sync.G_slow.code)"
Check ($script:transmitted.Count -eq 0) "no frame or ZMC command was sent in any case (the recorders saw none)" "frames or ZMC commands recorded, which must not happen in these cases: $(@($script:transmitted) -join ', ')"
"failures: $fails"
exit [int]($fails -ne 0)
