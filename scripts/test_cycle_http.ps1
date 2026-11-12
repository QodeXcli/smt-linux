# Offline test of the run routes, the busy allowlist and the console-presence pause, over REAL HTTP (production-cycle plan step 19, 2026-10-22).
#
# The server's main request loop (webui-server.ps1: the while statement, exactly as the file has it) is taken from the file and run on a
# real HttpListener on a private loopback port, with the real route handlers, the real stop core, the real second-door functions and the
# real executor (cycle.ps1) stepped by the real tick - on the machine simulator (scripts/sim/machine_sim.ps1), which replaces the board
# senders, the ZMC and the clock (the model's: 50 ms pass at each pass of the loop). A client in a runspace of its own talks to it over
# HTTP, so what is checked is what a browser would see. NOTHING is contacted but the private loopback port: no board, no ZMC, no camera,
# no address of the machine's network; and no test here sends a datagram anywhere.
#
#   (0)  nothing starts by itself: a server that has been up for a while with polls only has no run and has sent nothing to any controller;
#   (1)  start / pause / resume round trip: POST /api/run/start accepts a plan, the status carries the run block (board k of N, placement,
#        the current op, beliefs, the presence line), POST /api/run/pause pauses at the next boundary (pausing, then paused), POST
#        /api/run/resume continues it, and the run completes; GET /api/run/status answers the same block; a second start is refused;
#   (2)  the busy allowlist: while a run is RUNNING and while it is PAUSING, jog, moveto, valve, feeder advance, Z, R, the pump, ARM and the
#        rest answer code run_busy and send NOTHING to any controller (the model's timeline does not grow); the reads on the allowlist
#        (status, the run routes, the static page, the job, the production counters, the calibration, the feeders, the cycle data, the
#        Z log, the machine, the nozzle tip preview) are answered; the test is by path, ignoring case; while the run is PAUSED everything is allowed again;
#   (3)  STOP during a run, under a poll storm (a status poll every 30 ms): the answer, the board stop frames and the ZMC's RAPIDSTOP(2)
#        all happen within 100 ms of wall time, in the stop core's order, the run is stopped with its cause and every monitor of the model is clean;
#   (4)  the second stop door (a STOP it accepted) and a disarm (POST /api/arm?on=0, which is the launcher's window-close disarm) each end the
#        run, stopped, with their own cause, through the one stop core;
#   (5)  the console-presence pause: no poll for 10 s pauses a running run with the code console_lost, and nothing is stopped (still armed,
#        drives on, datum kept, no stop frame); it is a pause the operator resumes; a poll every second never pauses; and with the setting
#        off (cycle.json console_presence_pause) the run goes on and the status SAYS the presence is off;
#   (6)  bad plans: a body that is not JSON, an empty body, a plan the check refuses (the full problem list comes back), a mode this build
#        does not run, a start while disarmed - each refused with its code, with nothing started and nothing sent;
#   (7)  the origin test, in every spelling: an /API/... request (upper case, mixed case) from another origin, from a cross-site fetch or as an
#        OPTIONS is answered 403 and does nothing - it starts no run, pauses none, does not count as the console being there - while the
#        same request from this origin is served (the routes ignore case, so the origin test must too);
#   (8)  the stop poll: a STOP that ends a plan check ends a /api/run/check (run_plan_stopped) and a /api/run/start (run_check_stopped) with
#        nothing started, the start passes the same poll the check does, and /api/run/status names the modes this build runs (modes_built);
#   (9)  /api/calibration/get while a run runs reads the file and answers, but does not rewrite it (a file still in the old frame is
#        re-expressed for that read only); while the run is paused the old behaviour is unchanged.
#
# The STOP-at-every-op sweeps are in scripts/test_cycle_sweeps.ps1 and the executor's own cases in scripts/test_cycle_sim.ps1; the browser side
# is scripts/test_run_page.mjs.
#
# WARNING This is the AUTHOR'S MODEL of the machine, built from the same reading of the documents as the server. A green run says the routes
# and the loop do what they are written to do against that model, in the order they are written to do it; it measures nothing about the real
# machine, and the 100 ms bound is wall time on THIS computer talking to a model, not on the machine PC talking to three controllers. The
# standing residuals are unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no
# guard interlock; no controller or drive enforces a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is
# undetected on the machine; the vendor boards acknowledge nothing, so a Z height, an R angle and a vacuum are beliefs; and the effect of
# 106r on a Z lift is unproven. Not verified here: Windows PowerShell 5.1, and anything on the machine. The first real run happens only
# with hamed present and a hand on the E-stop.
#
#   pwsh -NoProfile -File scripts/test_cycle_http.ps1
#   (on the machine PC: powershell.exe -NoProfile -File scripts\test_cycle_http.ps1 - it listens on localhost:18771 (loopback) only)
param(
    [string]$Root = (Join-Path $PSScriptRoot ".."),
    [int]$Port = 18771
)
$ErrorActionPreference = 'Stop'
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
[System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
# Windows PowerShell 5.1 does not load System.Net.Http by default (PowerShell 7 does).
Add-Type -AssemblyName System.Net.Http
[System.Net.ServicePointManager]::DefaultConnectionLimit = 1000

$fails = 0
$total = 0
function Check([bool]$ok, [string]$what) {
    $script:total++
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}
function Check-Clean($problems, [string]$what) {
    $list = @($problems | Where-Object { $null -ne $_ -and [string]$_ -ne "" })
    if ($list.Count -eq 0) { Check $true $what } else { Check $false ($what + " - " + ($list -join " | ")) }
}

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource -Root $Root
# Board addresses that are not on this network (TEST-NET-1) and the ZMC's loopback: nothing is ever contacted, the simulator replaces every sender.
$HeadIp = "192.0.2.2"; $GantryIp = "192.0.2.1"; $ZmcIp = "127.0.0.1"; $controllerConnected = $true
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
$simDir = Join-Path ([System.IO.Path]::GetTempPath()) ("cyclehttp-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $simDir | Out-Null
. (Join-Path $PSScriptRoot 'sim/machine_sim.ps1')

# ---- the real main loop, and the state it reads --------------------------------------------------------------------------------------
$loopAst = @($srv.server.top | Where-Object { $_ -is [System.Management.Automation.Language.WhileStatementAst] }) | Select-Object -Last 1
if ($null -eq $loopAst) { "FAIL could not find the main loop in webui-server.ps1"; exit 1 }
$loopText = $loopAst.Extent.Text
$stateNames = @('pendingCtx', 'readyRest', 'readyMax', 'requestWaitMs', 'idleWaitOutcome', 'consolePollMs')
$stateText = (@($srv.server.top | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $_.Left.VariablePath -and ($stateNames -contains ($_.Left.VariablePath.UserPath -replace '^script:', '')) } | ForEach-Object { $_.Extent.Text })) -join "`n"
Check ($stateText.Length -gt 0 -and $loopText.StartsWith('while ($listener.IsListening)')) "(0) the main loop and the state it reads are found in webui-server.ps1"
$webuiDir = (Resolve-Path (Join-Path $Root "webui")).Path
$callsStart = @($loopAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Start-Run' }, $true)).Count
Check ($callsStart -eq 1) "(0) the loop calls Start-Run exactly once (the start route)"

# The tick: the model's 50 ms pass at each pass of the loop, the gantry board's stream speaks, then the server's REAL Invoke-MachineTick.
# It also publishes what the client may read (the model is not thread safe, so the client reads only these copies), carries out a STOP the
# test asks the second door to accept, and ends the listener when the client is done. While no scenario is active (the simulator's own
# bring-up calls the tick too) it is the server's tick and nothing else.
$script:RealTick = ${function:Invoke-MachineTick}
$script:sync = [hashtable]::Synchronized(@{})
$script:sync.active = $false
$script:sw = [System.Diagnostics.Stopwatch]::StartNew()
function Invoke-MachineTick {
    if (-not $sync.active) { & $script:RealTick; return }
    $sync.ticks = [int]$sync.ticks + 1
    if ($sync.doorStop) {
        $sync.doorStop = $false
        Invoke-SimDoorStop 'http-test'
    }
    Advance-Sim 50.0
    if ($script:simStreamOn) { Add-SimBoardReport 'gantry' ([MachineSim]::StreamText()) ([MachineSim]::Now) }
    if ($null -ne $script:boardRx) { $script:boardRx.beat = [double][MachineSim]::Now }
    $script:simTicks++
    & $script:RealTick
    $r = $script:run
    $sync.simNow = [double][MachineSim]::Now
    $sync.tl = [int][MachineSim]::Timeline.Count
    if ($null -eq $r) { $sync.runState = ''; $sync.runWhy = ''; $sync.runDone = -1; $sync.pausedFor = '' }
    else {
        $sync.runState = [string]$r.state; $sync.runWhy = [string]$r.why.code; $sync.runDone = [int]$r.done
        $sync.pausedFor = $(if ($null -ne $r.paused_for) { [string]$r.paused_for } else { '' })
    }
    $sync.armed = [bool]$script:machineState.armed
    $sync.wdog = [bool][MachineSim]::Wdog
    $sync.pollMs = $(if ($null -eq $script:consolePollMs) { [double]-1 } else { [double]$script:consolePollMs })
    if ($sync.done -or ($sw.Elapsed.TotalSeconds - [double]$sync.startedAt) -gt [double]$sync.limitS) {
        if (-not $sync.done) { $sync.timedOut = $true }
        try { $script:listener.Stop() } catch { }
    }
}

# The client (a runspace of its own): helpers shared by every scenario. It records PASS / FAIL lines in $sync.results; it reads the model only
# through the copies the tick publishes.
$clientPrelude = @'
param($port, $sync, $listener)
Add-Type -AssemblyName System.Net.Http
$http = New-Object System.Net.Http.HttpClient
$http.Timeout = [TimeSpan]::FromSeconds(20)
$base = "http://localhost:$port"
function Rec([string]$name, [bool]$ok, [string]$detail = '') { [void]$sync.results.Add(@{ name = $name; ok = $ok; detail = $detail }) }
function Call([string]$method, [string]$path, $body = $null, $headers = $null) {
    $t0 = $sync.sw.Elapsed.TotalMilliseconds
    $req = New-Object System.Net.Http.HttpRequestMessage (New-Object System.Net.Http.HttpMethod $method), ($base + $path)
    if ($null -ne $body) { $req.Content = New-Object System.Net.Http.StringContent ([string]$body), ([System.Text.Encoding]::UTF8), 'application/json' }
    if ($null -ne $headers) { foreach ($hk in @($headers.Keys)) { [void]$req.Headers.TryAddWithoutValidation([string]$hk, [string]$headers[$hk]) } }
    $res = $http.SendAsync($req).GetAwaiter().GetResult()
    $bytes = $res.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
    $t1 = $sync.sw.Elapsed.TotalMilliseconds
    $txt = [System.Text.Encoding]::UTF8.GetString($bytes)
    $obj = $null
    try { $obj = $txt | ConvertFrom-Json } catch { }
    $xrev = ''
    try { $hv = $null; if ($res.Headers.TryGetValues('X-Job-Rev', [ref]$hv)) { $xrev = [string]@($hv)[0] } } catch { }
    return @{ code = [int]$res.StatusCode; text = $txt; json = $obj; t0 = $t0; t1 = $t1; ms = ($t1 - $t0); xrev = $xrev; bytes = $bytes }
}
function WaitFor([scriptblock]$cond, [int]$ms = 20000) {
    $w = [System.Diagnostics.Stopwatch]::StartNew()
    while ($w.ElapsedMilliseconds -lt $ms) { if (& $cond) { return $true }; [System.Threading.Thread]::Sleep(5) }
    return [bool](& $cond)
}
function WaitTicks([int]$n) {
    $t = [int]$sync.ticks
    return (WaitFor { [int]$sync.ticks -ge ($t + $n) } 15000)
}
function RunBlock { $r = Call 'GET' '/api/status'; if ($null -ne $r.json) { return $r.json.run } return $null }
function Describe($r) { return ("HTTP " + $r.code + " " + [string]$r.text).Substring(0, [Math]::Min(160, ("HTTP " + $r.code + " " + [string]$r.text).Length)) }
function NowMs { return [double]$sync.sw.Elapsed.TotalMilliseconds }
# A console that polls: a status poll every $everyMs ms, fired without waiting for the answer, from a runspace of its own. At 250 ms it is the
# keepalive of a console that is there (the presence pause counts the MODEL's clock, 50 ms a pass); at 30 ms it is the storm the STOP is sent
# into. Returns a handle for Stop-Storm; the counts of polls sent, answered and failed are in .st.
function Start-Storm([int]$everyMs) {
    $st = [hashtable]::Synchronized(@{ stop = $false; sent = 0; ok = 0; fail = 0; finished = $false })
    $rsx = [runspacefactory]::CreateRunspace()
    $rsx.Open()
    $pwx = [powershell]::Create()
    $pwx.Runspace = $rsx
    [void]$pwx.AddScript({
        param($port, $st, $every)
        Add-Type -AssemblyName System.Net.Http
        $h = New-Object System.Net.Http.HttpClient
        $h.Timeout = [TimeSpan]::FromSeconds(20)
        $open = New-Object System.Collections.ArrayList
        $w = [System.Diagnostics.Stopwatch]::StartNew()
        $next = 0
        while (-not $st.stop -or $open.Count -gt 0) {
            if (-not $st.stop -and $w.ElapsedMilliseconds -ge $next) {
                $next += $every
                if ($open.Count -lt 30) { $st.sent = [int]$st.sent + 1; [void]$open.Add($h.GetAsync("http://localhost:$port/api/status")) }
            }
            for ($i = $open.Count - 1; $i -ge 0; $i--) {
                $t = $open[$i]
                if ($t.IsCompleted) {
                    if ($t.IsFaulted -or $t.IsCanceled) { $st.fail = [int]$st.fail + 1 } else { $st.ok = [int]$st.ok + 1; $t.Result.Dispose() }
                    $open.RemoveAt($i)
                }
            }
            if ($w.ElapsedMilliseconds -gt 150000) { break }
            [System.Threading.Thread]::Sleep(1)
        }
        $st.finished = $true
    }).AddArgument($port).AddArgument($st).AddArgument($everyMs)
    $hnd = $pwx.BeginInvoke()
    return @{ st = $st; ps = $pwx; rs = $rsx; h = $hnd }
}
function Stop-Storm($storm) {
    $storm.st.stop = $true
    [void](WaitFor { [bool]$storm.st.finished } 25000)
    try { [void]$storm.ps.EndInvoke($storm.h) } catch { }
    try { $storm.ps.Dispose(); $storm.rs.Close() } catch { }
    return $storm.st
}
'@

# One scenario: a fresh simulated world, the real loop on a real listener, a client in a runspace of its own. $scn holds the scenario (set by
# the caller); the block is dot-sourced, so that the loop runs in THIS script's scope, as the server's own script does.
$runScenario = {
    Reset-SimWorld $scn.world
    $script:Port = $Port
    # The server's own assignments of the queue state (readyMax, readyRest, pendingCtx, consolePollMs ...), evaluated as they stand in the file;
    # a loop that reads a queue limit nobody set takes no request at all. Then the one wait this test shortens.
    . ([scriptblock]::Create($stateText))
    $script:requestWaitMs = 5
    $sync.Clear()
    $sync.results = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    $sync.sw = $sw
    $sync.active = $true
    $sync.ticks = 0; $sync.done = $false; $sync.timedOut = $false; $sync.doorStop = $false; $sync.startedAt = $sw.Elapsed.TotalSeconds; $sync.limitS = $scn.limitS
    $sync.clientError = ''; $sync.runState = ''; $sync.runWhy = ''; $sync.runDone = -1; $sync.pausedFor = ''; $sync.simNow = [double][MachineSim]::Now
    $sync.tl = [int][MachineSim]::Timeline.Count; $sync.tl0 = [int][MachineSim]::Timeline.Count; $sync.armed = [bool]$script:machineState.armed; $sync.wdog = [bool][MachineSim]::Wdog
    foreach ($k in $scn.data.Keys) { $sync[$k] = $scn.data[$k] }
    # What the client may read of the controllers' traffic (copies the main thread makes, as the model is not thread safe): every frame each
    # board was sent, and every command the ZMC was sent that is not a query. And the wall time of the first stop frame to each board and
    # of the ZMC's RAPIDSTOP(2) after the client marked the instant it sent its STOP ($sync.stopSentAt), for the 100 ms bound.
    $sync.headLog = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    $sync.gantryLog = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    $sync.zmcLog = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    $sync.stopSentAt = $null; $sync.head106At = $null; $sync.gantry101nAt = $null; $sync.rapidAt = $null
    $script:simHeadHook = { param($cmd) [void]$sync.headLog.Add([string]$cmd); if ($cmd -ceq '106r' -and $null -ne $sync.stopSentAt -and $null -eq $sync.head106At) { $sync.head106At = $sw.Elapsed.TotalMilliseconds } }
    $script:simGantryHook = { param($cmd) [void]$sync.gantryLog.Add([string]$cmd); if ($cmd -ceq '101n' -and $null -ne $sync.stopSentAt -and $null -eq $sync.gantry101nAt) { $sync.gantry101nAt = $sw.Elapsed.TotalMilliseconds } }
    [MachineSim]::OnZmc = [System.Action[string]]{ param([string]$c) if ($c.StartsWith('?')) { return }; [void]$sync.zmcLog.Add($c); if ($c -ceq 'RAPIDSTOP(2)' -and $null -ne $sync.stopSentAt -and $null -eq $sync.rapidAt) { $sync.rapidAt = $sw.Elapsed.TotalMilliseconds } }
    if ($scn.cycleEdit) { & $scn.cycleEdit }
    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add("http://localhost:$Port/")
    $listener.Start()
    $script:listener = $listener
    $clientScript = [scriptblock]::Create($clientPrelude + "`n" + 'try {' + "`n" + $scn.client + "`n" + '} catch { $sync.clientError = [string]$_ + " at " + $_.ScriptStackTrace } finally { $sync.done = $true; $wend = [System.Diagnostics.Stopwatch]::StartNew(); while ($listener.IsListening -and $wend.ElapsedMilliseconds -lt 3000) { [System.Threading.Thread]::Sleep(5) }; try { $listener.Stop() } catch { } }')
    $rsp = [runspacefactory]::CreateRunspace()
    $rsp.Open()
    $psh = [powershell]::Create()
    $psh.Runspace = $rsp
    [void]$psh.AddScript($clientScript).AddArgument($Port).AddArgument($sync).AddArgument($listener)
    $handle = $psh.BeginInvoke()
    $loopError = $null
    try { . ([scriptblock]::Create($loopText)) } catch { $loopError = $_ }
    try { [void]$psh.EndInvoke($handle) } catch { if ($null -eq $loopError) { $loopError = $_ } }
    $psh.Dispose(); $rsp.Close()
    $sync.active = $false
    try { $listener.Close() } catch { }
    foreach ($rr in @($sync.results.ToArray())) {
        $line = $scn.name + ": " + $rr.name
        if ($rr.ok) { Check $true $line } else { Check $false ($line + $(if ($rr.detail) { " (" + $rr.detail + ")" } else { "" })) }
    }
    Check ($sync.results.Count -ge 3) ($scn.name + ": the client recorded its checks (" + $sync.results.Count + ")")
    Check ($null -eq $loopError -and -not $sync.timedOut -and $sync.clientError -eq '') ($scn.name + ": the loop ended with its listener, the client ended without an error and the scenario was not cut by its time limit" + $(if ($null -ne $loopError -or $sync.timedOut -or $sync.clientError -ne '') { " - loop=[$loopError] client=[$($sync.clientError)] timedOut=$($sync.timedOut)" } else { "" }))
    Check-Clean (Get-SimViolations) ($scn.name + ": the model's monitors saw nothing")
    Check ($script:simFaults.Count -eq 0) ($scn.name + ": no exception and no tick fault was recorded" + $(if ($script:simFaults.Count -gt 0) { " - " + (@($script:simFaults) -join " | ") } else { "" }))
}

$uidOf = 'b3a9f1c2-5d4e-4f7a-9c1b-0e2d3f4a5b6c'
function Get-PlanText($Boards, $Parts, $Batch, $PauseEach) { return (ConvertTo-SimJson (New-SimPlan -Boards $Boards -Parts $Parts -Batch $Batch -PauseEach $PauseEach)) }

# =====================================================================================================================
# (0)(1) Nothing starts by itself; start, pause, resume and the end, over HTTP
# =====================================================================================================================
$scn = @{ name = 'roundtrip'; world = @{}; limitS = 90; data = @{ plan = (Get-PlanText 1 4 4 $false); uid = $uidOf }; client = @'
WaitTicks 60 | Out-Null
$st = Call 'GET' '/api/status'
Rec '(0) a server that has been up for 60 passes with polls only has no run and answers its state' ($st.code -eq 200 -and $null -ne $st.json -and $null -eq $st.json.run -and $st.json.armed -eq $true) (Describe $st)
Rec '(0) ... and has sent nothing to any controller (the model''s timeline did not grow)' ([int]$sync.tl -eq [int]$sync.tl0) ("$($sync.tl) vs $($sync.tl0)")
$rs = Call 'GET' '/api/run/status'
Rec '(1) GET /api/run/status before any run answers kind run_status and run null' ($rs.code -eq 200 -and $rs.json.kind -eq 'run_status' -and $null -eq $rs.json.run) (Describe $rs)
$g = Call 'GET' '/api/run/start'
Rec '(0) a GET of the start route starts nothing (not found)' ($g.code -eq 404 -and $null -eq (RunBlock)) (Describe $g)

$s = Call 'POST' '/api/run/start' $sync.plan
$run = $s.json.run
Rec '(1) POST /api/run/start accepts the plan: 200, no error, the run is running, with the plan''s uid, mode and 4 placements' ($s.code -eq 200 -and $null -eq $s.json.error -and $run.uid -eq $sync.uid -and $run.state -eq 'running' -and $run.mode -eq 'air' -and $run.total -eq 4 -and $run.done -eq 0) (Describe $s)
Rec '(1) ... the answer carries the plan check (ok, no problems) and the machine state' ($s.json.check.ok -eq $true -and @($s.json.check.problems).Count -eq 0 -and $s.json.armed -eq $true -and $null -eq $s.json.check.summary.positions_all) (Describe $s)
Rec '(1) ... the presence pause is ON by default, with its limit 10000 ms' ($run.presence.enabled -eq $true -and $run.presence.limit_ms -eq 10000) ($run.presence | ConvertTo-Json -Compress)
Rec '(1) ... and the beliefs are stated: Z from a timed model, R open loop, arrival from the ZMC counters, no vacuum, no feeder stroke, part check off' ($run.beliefs.z_height -eq 'timed_model' -and $run.beliefs.r_angle -eq 'open_loop' -and $run.beliefs.arrival -eq 'zmc_counters' -and $run.beliefs.vacuum -eq 'not_switched' -and $run.beliefs.feeders -eq 'not_stroked' -and $run.beliefs.part_check -eq 'off') ($run.beliefs | ConvertTo-Json -Compress)
$ok = WaitFor { $b = RunBlock; $null -ne $b -and [string]$b.current.op -ne '' }
$b = RunBlock
Rec '(1) the status carries the run block while it runs: board 1 of 1, batch 1 of 1, the current op and reference' ($ok -and $b.state -eq 'running' -and $b.board.k -eq 1 -and $b.board.n -eq 1 -and $b.batch.k -eq 1 -and $b.batch.n -eq 1 -and [string]$b.current.ref -like 'R1-*' -and @('move_pick','z_pick','move_place','z_place','r_back','record') -contains [string]$b.current.op) ($b | ConvertTo-Json -Compress -Depth 4)
$rs = Call 'GET' '/api/run/status'
Rec '(1) GET /api/run/status answers the same block (uid, mode, total, beliefs, presence)' ($rs.json.kind -eq 'run_status' -and $rs.json.run.uid -eq $sync.uid -and $rs.json.run.total -eq 4 -and $rs.json.run.beliefs.z_height -eq 'timed_model' -and $rs.json.run.presence.enabled -eq $true) (Describe $rs)

$s2 = Call 'POST' '/api/run/start' $sync.plan
Rec '(1) a second start while the run is held is refused with run_active, and the run goes on' ($s2.code -eq 200 -and $s2.json.code -eq 'run_active' -and $s2.json.error -like 'Run refused:*' -and $s2.json.run.uid -eq $sync.uid) (Describe $s2)

$p = Call 'POST' '/api/run/pause'
Rec '(1) POST /api/run/pause is accepted: no error, and the machine state carries the run as pausing (or already paused)' ($p.code -eq 200 -and $null -eq $p.json.error -and @('pausing','paused') -contains [string]$p.json.run.state) (Describe $p)
$ok = WaitFor { $b = RunBlock; $null -ne $b -and $b.state -eq 'paused' }
$b = RunBlock
Rec '(1) the run pauses at the next boundary: paused, for the operator, with 0 to 3 placements done' ($ok -and $b.state -eq 'paused' -and $b.paused_for -eq 'operator' -and $b.done -ge 0 -and $b.done -le 3 -and $b.pause_reason -eq 'operator') ($b | ConvertTo-Json -Compress -Depth 4)
$d0 = [int]$b.done; $tlP = [int]$sync.tl
WaitTicks 40 | Out-Null
$b2 = RunBlock
Rec '(1) a paused run does not progress and sends nothing to any controller in 40 passes' ($b2.state -eq 'paused' -and [int]$b2.done -eq $d0 -and [int]$sync.tl -eq $tlP) ("done $($b2.done) vs $d0, timeline $($sync.tl) vs $tlP")
$pp = Call 'POST' '/api/run/pause'
Rec '(1) a pause of a paused run is accepted and changes nothing' ($pp.code -eq 200 -and $null -eq $pp.json.error -and (RunBlock).state -eq 'paused') (Describe $pp)

$r = Call 'POST' '/api/run/resume'
Rec '(1) POST /api/run/resume is accepted: no error, and the run runs again' ($r.code -eq 200 -and $null -eq $r.json.error -and @('running','completed') -contains [string]$r.json.run.state) (Describe $r)
$ok = WaitFor { $b = RunBlock; $null -ne $b -and $b.state -eq 'completed' } 30000
$b = RunBlock
Rec '(1) the run completes: 4 of 4 placements, a time per part, and nothing left turned' ($ok -and $b.state -eq 'completed' -and $b.done -eq 4 -and $b.total -eq 4 -and $b.ms_per_part -gt 0 -and @($b.r_open.PSObject.Properties | Where-Object { [int]$_.Value -ne 0 }).Count -eq 0) ($b | ConvertTo-Json -Compress -Depth 4)
$st = Call 'GET' '/api/status'
Rec '(1) /api/status carries the same run block as /api/run/status' ($st.json.run.uid -eq $sync.uid -and $st.json.run.state -eq 'completed') (Describe $st)
$pq = Call 'POST' '/api/run/pause'
Rec '(1) a pause with no run held is refused (run_not_active)' ($pq.json.code -eq 'run_not_active' -and $pq.json.error -like 'Run refused:*') (Describe $pq)
$rq = Call 'POST' '/api/run/resume'
Rec '(1) a resume of a completed run is refused (run_not_resumable)' ($rq.json.code -eq 'run_not_resumable') (Describe $rq)
$aq = Call 'POST' '/api/run/abandon'
Rec '(1) an abandon of a completed run is refused (run_not_active)' ($aq.json.code -eq 'run_not_active') (Describe $aq)
$cd = Call 'GET' '/api/cycle/data'
Rec '(1) the first air run that went through to its end is recorded in cycle.json (first_run_done.air), and the other modes are not' ($cd.json.cycle.first_run_done.air -eq $true -and $cd.json.cycle.first_run_done.pick_to_reject -eq $false -and $cd.json.cycle.first_run_done.production -eq $false) ($cd.json.cycle.first_run_done | ConvertTo-Json -Compress)
'@ }
. $runScenario
Check ($script:run.state -ceq 'completed' -and $script:run.done -eq 4) "roundtrip: the model ran four placements to their end"
Check ([MachineSim]::VacuumOpens -eq 0 -and [MachineSim]::BlowOpens -eq 0 -and [MachineSim]::PumpFrames -eq 0 -and [MachineSim]::Forbidden.Count -eq 0 -and (Get-SimNetR) -eq 0) "roundtrip: no valve, no pump, none of the frames the cycle never sends, and the net R of every nozzle is zero"

# The files the read routes of the allowlist look at, in the test's own folder (none of them exists: the routes answer their empty state).
$jobFile = Join-Path $simDir "job.json"
# P2 (2026-11-11): the named jobs' folder, in the test's own folder too (the routes of the job store write only here).
$jobsDir = Join-Path $simDir "jobs"
$prodLogFile = Join-Path $simDir "production-log.jsonl"
$prodCountFile = Join-Path $simDir "production-counters.json"
$cal0 = (Get-SimServerValues @('cal')).cal
# A jog length no run produces: the pulses of it are the proof that a refused jog sent nothing and an allowed one did.
$jogMm = 3.1417
$jogPx = [int]$cal0.x_sign * [int][Math]::Round($jogMm * [double]$cal0.pulses_per_mm_x)
$jogPy = [int][Math]::Round($jogMm * [double]$cal0.pulses_per_mm_y)

# What a STOP must have done, judged on the model and the records (Get-SimStopProblems), as one check.
function Check-Stopped([string]$name, [string]$cause) {
    Check ($script:run.state -ceq 'stopped' -and [string]$script:run.why.code -ceq $cause) ($name + ": the run is stopped, with the stop's cause (" + $cause + ") as its code" + $(if ($script:run.state -cne 'stopped' -or [string]$script:run.why.code -cne $cause) { " - state " + $script:run.state + ", code " + [string]$script:run.why.code } else { "" }))
    Check-Clean (Get-SimStopProblems) ($name + ": the stop ended the run the way a stop must (board frames before RAPIDSTOP(2), nothing after it, drives off, disarmed, the checkpoint and the journal agree)")
}

# =====================================================================================================================
# (2) The busy allowlist, over HTTP: running, pausing, paused
# =====================================================================================================================
$scn = @{ name = 'busy'; world = @{ zModel = @(300.0, 60.0) }; limitS = 150; data = @{ plan = (Get-PlanText 1 12 4 $false); uid = $uidOf; jogMm = $jogMm; jogPx = $jogPx; jogPy = $jogPy; simDir = $simDir }; client = @'
$ka = Start-Storm 250
$s = Call 'POST' '/api/run/start' $sync.plan
$ok = WaitFor { $b = RunBlock; $null -ne $b -and $b.state -eq 'running' -and [string]$b.current.op -ne '' }
Rec '(2) a 12-placement run is started and is running' ($s.code -eq 200 -and $null -eq $s.json.error -and $ok) (Describe $s)
$px = "MOVE($($sync.jogPx))"; $py = "MOVE($($sync.jogPy))"
$busyCalls = @(
    @('POST', "/api/jog?axis=x&mm=$($sync.jogMm)"), @('POST', "/api/jog?axis=y&mm=$($sync.jogMm)"), @('POST', '/api/moveto?x=200&y=100'),
    @('POST', '/api/park'), @('POST', '/api/home'), @('POST', '/api/set-datum'), @('POST', '/api/set-datum-corner'), @('POST', '/api/datum/reset'),
    @('POST', '/api/datum/home'), @('POST', '/api/datum/from-mark'), @('POST', '/api/park/set-here'),
    @('POST', '/api/head/z?nozzle=1&mm=1'), @('POST', '/api/head/z-to?nozzle=1&mm=1'), @('POST', '/api/head/z-home'), @('POST', '/api/head/z-zero-here'),
    @('POST', '/api/head/r?nozzle=1&steps=100'), @('POST', '/api/nozzle/rotate-deg'), @('POST', '/api/head/valve?nozzle=1&type=vacuum&state=1'),
    @('POST', '/api/head/all-valves?state=1'), @('POST', '/api/head/purge'), @('POST', '/api/gantry-board/init'),
    @('POST', '/api/feeder/advance?id=3'), @('POST', '/api/pump?state=1'), @('POST', '/api/conveyor'), @('POST', '/api/clamp'), @('POST', '/api/rail'),
    @('POST', '/api/arm?on=1'), @('POST', '/api/calibration/save'), @('POST', '/api/calibration/apply-offsets'), @('POST', '/api/cycle/set'), @('POST', '/api/feeder/teach'),
    @('POST', '/api/job/save'), @('POST', '/api/jobs/save?name=busy-test'), @('POST', '/api/jobs/load?name=busy-test'), @('POST', '/api/jobs/rename?from=busy-test&to=busy-test2'), @('POST', '/api/jobs/delete?name=busy-test'), @('POST', '/api/upload-csv'), @('POST', '/api/production/record'), @('POST', '/api/production/reset-counters'),
    @('GET', '/api/io/inputs'), @('GET', '/api/board-reports'), @('POST', '/api/no-such-route'), @('POST', "/Api/Jog?axis=x&mm=$($sync.jogMm)"), @('POST', '/API/HEAD/VALVE?nozzle=1&type=vacuum&state=1')
)
$bad = New-Object System.Collections.ArrayList
foreach ($c in $busyCalls) {
    $r = Call $c[0] $c[1]
    if (-not ($r.code -eq 200 -and $r.json.code -eq 'run_busy' -and $r.json.error -ceq 'Busy: a run is in progress - pause or stop it first')) { [void]$bad.Add(($c[0] + ' ' + $c[1] + ' -> ' + (Describe $r))) }
}
Rec ("(2) while the run is RUNNING, " + $busyCalls.Count + " routes off the allowlist (moves, Z, R, valves, feeders, the pump, ARM on, the datum, the saves, an unknown path, other letters) each answer run_busy with the stable text") ($bad.Count -eq 0) ($bad -join ' | ')
Rec '(2) ... and the job routes that write (the working slot, save as, open, rename, delete) wrote nothing: no job.json and no jobs folder in the server''s folder' (-not [System.IO.File]::Exists((Join-Path $sync.simDir 'job.json')) -and -not [System.IO.Directory]::Exists((Join-Path $sync.simDir 'jobs'))) ('job.json ' + [System.IO.File]::Exists((Join-Path $sync.simDir 'job.json')) + ' jobs ' + [System.IO.Directory]::Exists((Join-Path $sync.simDir 'jobs')))
$b = RunBlock
Rec '(2) ... and the run went on: still running, not complete' ($b.state -eq 'running' -and [int]$b.done -lt [int]$b.total) ($b | ConvertTo-Json -Compress -Depth 3)
$h = @($sync.headLog.ToArray()); $g = @($sync.gantryLog.ToArray()); $z = @($sync.zmcLog.ToArray())
Rec '(2) ... and none of the frames those routes would have sent left: no jog MOVE, no valve open, no R turn of 100 steps, no purge, no feeder 3 advance' (($z -notcontains $px) -and ($z -notcontains $py) -and ($h -notcontains '001k') -and ($h -notcontains '00100a') -and ($h -notcontains '1022r') -and ($g -notcontains '013k') -and ($g -notcontains '013q')) ("zmc " + (($z | Select-Object -Last 4) -join ',') + " head " + (($h | Select-Object -Last 4) -join ',') + " gantry " + (($g | Select-Object -Last 4) -join ','))

$readCalls = @(@('GET', '/api/status'), @('GET', '/api/run/status'), @('GET', '/api/feeders'), @('GET', '/api/cycle/data'), @('GET', '/api/machine'), @('GET', '/api/production/stats'), @('GET', '/api/calibration/get'), @('GET', '/api/head/z-log'), @('GET', '/api/job/load'), @('GET', '/api/jobs/list'), @('GET', '/'), @('GET', '/index.html'), @('GET', '/api/nozzle/tip-preview?nozzle=1&x=300&y=50'))
$bad = New-Object System.Collections.ArrayList
foreach ($c in $readCalls) {
    $r = Call $c[0] $c[1]
    $isPage = ($c[1] -eq '/' -or $c[1] -eq '/index.html')
    $fine = $(if ($isPage) { $r.text.StartsWith('<!doctype html>') } else { $r.text -notmatch 'run_busy' -and $r.text.Length -gt 1 })
    if (-not ($r.code -eq 200 -and $fine)) { [void]$bad.Add(($c[0] + ' ' + $c[1] + ' -> ' + (Describe $r))) }
}
Rec ("(2) while the run is RUNNING, the " + $readCalls.Count + " reads of the allowlist (status, run status, feeders, cycle data, machine, production stats, calibration, Z log, job, the job list, the tip preview, the page) are answered") ($bad.Count -eq 0) ($bad -join ' | ')
$ck = Call 'POST' '/api/run/check' $sync.plan
Rec '(2) a plan check (a /api/run route) is let through while the run runs: it is answered, not run_busy, and it does not touch the run' ($ck.code -eq 200 -and $ck.json.code -ne 'run_busy' -and (RunBlock).state -eq 'running') (Describe $ck)
$u = Call 'GET' '/api/job/load'
Rec '(2) the job read answers its empty state' ($u.code -eq 200) (Describe $u)

# --- PAUSING: a pause asked for and not yet taken still holds the machine
$proved = $false; $tries = 0; $pr = $null
while (-not $proved -and $tries -lt 8) {
    $tries++
    $b = RunBlock
    if ($b.state -eq 'paused') {
        $rr = Call 'POST' '/api/run/resume'
        WaitFor { [string]$sync.runState -eq 'running' } 5000 | Out-Null
        WaitTicks 4 | Out-Null
    }
    $p = Call 'POST' '/api/run/pause'
    if ($p.json.run.state -ne 'pausing') { continue }
    $pr = Call 'POST' "/api/jog?axis=x&mm=$($sync.jogMm)"
    # The state only goes on from pausing to paused (or ends), so a status read AFTER the request that still says pausing proves it was pausing
    # when the request was served.
    if ((RunBlock).state -eq 'pausing') { $proved = $true }
}
Rec ('(2) while the run is PAUSING (a pause asked for and not yet taken: the pause was answered pausing and a status read after the request still says pausing, try ' + $tries + ') a jog answers run_busy and sends nothing') ($proved -and $pr.json.code -eq 'run_busy' -and (@($sync.zmcLog.ToArray()) -notcontains $px)) ("proved $proved " + (Describe $pr))
$wd = Call 'POST' '/api/run/resume'
Rec '(2) ... and POST /api/run/resume (a /api/run route) is let through while pausing: it is answered, and it is not run_busy' ($wd.code -eq 200 -and $wd.json.code -ne 'run_busy') (Describe $wd)

# --- PAUSED: everything is allowed again
$p = Call 'POST' '/api/run/pause'
$ok = WaitFor { [string]$sync.runState -eq 'paused' } 30000
WaitTicks 30 | Out-Null
Rec '(2) the run is paused (for the operator)' ($ok -and [string]$sync.pausedFor -eq 'operator') ("state $($sync.runState) paused_for $($sync.pausedFor)")
$j = Call 'POST' "/api/jog?axis=x&mm=$($sync.jogMm)"
WaitTicks 4 | Out-Null
Rec '(2) while the run is PAUSED a jog is allowed: answered 200 with no error, and its MOVE reached the ZMC once' ($j.code -eq 200 -and $null -eq $j.json.error -and $j.json.code -ne 'run_busy' -and ([string]$j.json.last) -like 'Moving x by*' -and @(@($sync.zmcLog.ToArray()) | Where-Object { $_ -ceq $px }).Count -eq 1) ((Describe $j) + " zmc " + ((@($sync.zmcLog.ToArray()) | Select-Object -Last 3) -join ','))
$f = Call 'POST' '/api/feeder/advance?id=3'
Rec '(2) while PAUSED a feeder advance is allowed: answered with no error, and its first frame (the rest frame 013k) reached the gantry board' ($f.code -eq 200 -and $null -eq $f.json.error -and $f.json.code -ne 'run_busy' -and @(@($sync.gantryLog.ToArray()) | Where-Object { $_ -ceq '013k' }).Count -ge 1) ((Describe $f) + " gantry " + ((@($sync.gantryLog.ToArray()) | Select-Object -Last 3) -join ','))
$v = Call 'POST' '/api/head/valve?nozzle=1&type=vacuum&state=0'
Rec '(2) while PAUSED closing a vacuum valve is allowed: answered with no error, and its frame (001q) reached the head board' ($v.code -eq 200 -and $null -eq $v.json.error -and $v.json.code -ne 'run_busy' -and @(@($sync.headLog.ToArray()) | Where-Object { $_ -ceq '001q' }).Count -ge 1) ((Describe $v) + " head " + ((@($sync.headLog.ToArray()) | Select-Object -Last 3) -join ','))
$m = Call 'POST' '/api/moveto?x=200&y=100'
Rec '(2) while PAUSED a move-to is not run_busy (the route decides: this one is accepted or refused on its own grounds)' ($m.code -eq 200 -and $m.json.code -ne 'run_busy') (Describe $m)
$mb = RunBlock
Rec '(2) a paused run does not move by itself while the operator uses the machine' ($mb.state -eq 'paused') ($mb | ConvertTo-Json -Compress -Depth 3)

# --- and the way out is a STOP, which is never busy
$sync.stopSentAt = NowMs
$st = Call 'POST' '/api/stop'
Rec '(2) a STOP is answered while all this is going on, and ends the run' ($st.code -eq 200 -and $null -eq $st.json.error) (Describe $st)
WaitFor { [string]$sync.runState -eq 'stopped' } 15000 | Out-Null
WaitTicks 6 | Out-Null
$kst = Stop-Storm $ka
Rec '(2) the keepalive polls were all answered' ([int]$kst.fail -eq 0 -and [int]$kst.ok -ge 3) ("ok $($kst.ok) fail $($kst.fail)")
'@ }
. $runScenario
Check-Stopped 'busy' 'software_stop'
Check ([MachineSim]::VacuumOpens -eq 0 -and [MachineSim]::BlowOpens -eq 0 -and [MachineSim]::PumpFrames -eq 0 -and [MachineSim]::Forbidden.Count -eq 0) "busy: no vacuum or blow valve was opened, the pump was never switched, none of the frames the cycle never sends was sent"

# =====================================================================================================================
# (3) STOP during a run, under a poll storm
# =====================================================================================================================
$scn = @{ name = 'storm'; world = @{}; limitS = 120; data = @{ plan = (Get-PlanText 1 12 4 $false); uid = $uidOf }; client = @'
$storm = Start-Storm 30
$s = Call 'POST' '/api/run/start' $sync.plan
Rec '(3) a run is started with a console polling every 30 ms' ($s.code -eq 200 -and $null -eq $s.json.error -and $s.json.run.state -eq 'running') (Describe $s)
$ok = WaitFor { $b = RunBlock; $null -ne $b -and [int]$b.done -ge 1 -and (@('z_pick', 'z_place') -contains [string]$b.current.op) } 60000
$pre = $storm.st
Rec '(3) one placement is done and a nozzle is on its way down or up when the STOP comes, and the storm is being answered (polls sent/answered/failed in the detail)' ($ok -and [int]$pre.ok -ge 10 -and [int]$pre.fail -eq 0) ("polls sent $($pre.sent) ok $($pre.ok) fail $($pre.fail), done $($sync.runDone)")
$sync.stopSentAt = NowMs
$st = Call 'POST' '/api/stop'
$ok = WaitFor { [string]$sync.runState -eq 'stopped' } 15000
WaitTicks 6 | Out-Null
$kst = Stop-Storm $storm
$t0 = [double]$sync.stopSentAt; $h = $sync.head106At; $g = $sync.gantry101nAt; $z = $sync.rapidAt
$dh = $(if ($null -ne $h) { [Math]::Round($h - $t0, 1) } else { 'never' }); $dg = $(if ($null -ne $g) { [Math]::Round($g - $t0, 1) } else { 'never' }); $dz = $(if ($null -ne $z) { [Math]::Round($z - $t0, 1) } else { 'never' })
Rec ("(3) the head board's 106r, the gantry board's 101n and the ZMC's RAPIDSTOP(2) each left within 100 ms of the STOP being sent, into the storm (106r +" + $dh + " ms, 101n +" + $dg + " ms, RAPIDSTOP +" + $dz + " ms, the answer +" + [Math]::Round($st.t1 - $t0, 1) + " ms)") ($null -ne $h -and $null -ne $g -and $null -ne $z -and ($h - $t0) -lt 100 -and ($g - $t0) -lt 100 -and ($z - $t0) -lt 100) "106r $dh, 101n $dg, RAPIDSTOP $dz"
Rec '(3) the board frames left before the RAPIDSTOP(2), as the stop core orders them' ($null -ne $h -and $null -ne $g -and $null -ne $z -and $h -le $z -and $g -le $z) "106r $dh, 101n $dg, RAPIDSTOP $dz"
Rec '(3) the STOP is answered 200 with no error, and the answer says the run is stopped and the machine disarmed (the page is not told running by the answer to the STOP)' ($ok -and $st.code -eq 200 -and $null -eq $st.json.error -and $st.json.run.state -eq 'stopped' -and $st.json.armed -eq $false) (Describe $st)
Rec '(3) the storm went on being answered through the STOP: no poll failed or timed out' ([int]$kst.fail -eq 0 -and [int]$kst.ok -ge 10) ("polls sent $($kst.sent) ok $($kst.ok) fail $($kst.fail)")
$b = RunBlock
Rec '(3) the status says the run is stopped, with the cause as its code and its end written' ($b.state -eq 'stopped' -and $b.why.code -eq 'software_stop') ($b | ConvertTo-Json -Compress -Depth 3)
$n1 = @($sync.zmcLog.ToArray()).Count
WaitTicks 20 | Out-Null
Rec '(3) after the STOP nothing more is sent to the ZMC in 20 passes' (@($sync.zmcLog.ToArray()).Count -eq $n1) ("$n1 vs " + @($sync.zmcLog.ToArray()).Count)
'@ }
. $runScenario
Check-Stopped 'storm' 'software_stop'

# =====================================================================================================================
# (4) The second stop door, and a disarm
# =====================================================================================================================
$scn = @{ name = 'door'; world = @{}; limitS = 120; data = @{ plan = (Get-PlanText 1 12 4 $false); uid = $uidOf }; client = @'
$storm = Start-Storm 30
$s = Call 'POST' '/api/run/start' $sync.plan
Rec '(4) a run is started with a console polling every 30 ms' ($s.code -eq 200 -and $null -eq $s.json.error -and $s.json.run.state -eq 'running') (Describe $s)
$ok = WaitFor { $b = RunBlock; $null -ne $b -and [int]$b.done -ge 1 -and (@('z_pick', 'z_place') -contains [string]$b.current.op) } 60000
Rec '(4) a placement is done and a nozzle is moving when the second stop door takes a STOP' $ok ("done $($sync.runDone)")
# The door accepts a STOP on its own thread in the real server and sends its board frames there and then; here the test hands it the
# instant (the tick of the main thread calls the door's own function, Invoke-SentinelDoor), and the main thread carries the stop out at
# the top of its next pass (Invoke-SentinelStopOutside), whatever else it is serving.
$sync.stopSentAt = NowMs
$sync.doorStop = $true
$ok = WaitFor { [string]$sync.runState -eq 'stopped' } 15000
WaitTicks 6 | Out-Null
$kst = Stop-Storm $storm
$t0 = [double]$sync.stopSentAt; $h = $sync.head106At; $g = $sync.gantry101nAt; $z = $sync.rapidAt
$dh = $(if ($null -ne $h) { [Math]::Round($h - $t0, 1) } else { 'never' }); $dg = $(if ($null -ne $g) { [Math]::Round($g - $t0, 1) } else { 'never' }); $dz = $(if ($null -ne $z) { [Math]::Round($z - $t0, 1) } else { 'never' })
Rec ("(4) the door's STOP reached the executor: the run is stopped, and the door's board frames and the stop core's RAPIDSTOP(2) all left within 100 ms (106r +" + $dh + " ms, 101n +" + $dg + " ms, RAPIDSTOP +" + $dz + " ms)") ($ok -and $null -ne $h -and $null -ne $g -and $null -ne $z -and ($h - $t0) -lt 100 -and ($g - $t0) -lt 100 -and ($z - $t0) -lt 100) "106r $dh, 101n $dg, RAPIDSTOP $dz"
Rec '(4) the door sent its board frames first and the main thread''s RAPIDSTOP(2) came after them' ($null -ne $h -and $null -ne $g -and $null -ne $z -and $h -le $z -and $g -le $z) "106r $dh, 101n $dg, RAPIDSTOP $dz"
$b = RunBlock
Rec '(4) the status says: stopped, by the door (code sentinel_stop), and the machine is disarmed' ($b.state -eq 'stopped' -and $b.why.code -eq 'sentinel_stop' -and (Call 'GET' '/api/status').json.armed -eq $false) ($b | ConvertTo-Json -Compress -Depth 3)
Rec '(4) the storm was answered through it' ([int]$kst.fail -eq 0 -and [int]$kst.ok -ge 10) ("polls sent $($kst.sent) ok $($kst.ok) fail $($kst.fail)")
'@ }
. $runScenario
Check-Stopped 'door' 'sentinel_stop'

$scn = @{ name = 'disarm'; world = @{}; limitS = 120; data = @{ plan = (Get-PlanText 1 12 4 $false); uid = $uidOf }; client = @'
$ka = Start-Storm 250
$s = Call 'POST' '/api/run/start' $sync.plan
Rec '(4) a run is started' ($s.code -eq 200 -and $null -eq $s.json.error -and $s.json.run.state -eq 'running') (Describe $s)
$ok = WaitFor { $b = RunBlock; $null -ne $b -and [int]$b.done -ge 1 -and (@('z_pick', 'z_place') -contains [string]$b.current.op) } 60000
Rec '(4) a placement is done and a nozzle is moving when the disarm comes' $ok ("done $($sync.runDone)")
$sync.stopSentAt = NowMs
$d = Call 'POST' '/api/arm?on=0'
$ok = WaitFor { [string]$sync.runState -eq 'stopped' } 15000
WaitTicks 6 | Out-Null
$t0 = [double]$sync.stopSentAt; $z = $sync.rapidAt
Rec '(4) POST /api/arm?on=0 (the launcher''s window-close disarm) is a STOP: answered 200 with the machine disarmed and the run stopped, and the RAPIDSTOP(2) left within 100 ms' ($ok -and $d.code -eq 200 -and $null -eq $d.json.error -and $d.json.armed -eq $false -and $d.json.run.state -eq 'stopped' -and $null -ne $z -and ($z - $t0) -lt 100) ((Describe $d) + " RAPIDSTOP +" + $(if ($null -ne $z) { [Math]::Round($z - $t0, 1) } else { 'never' }))
$b = RunBlock
Rec '(4) the status says the run is stopped with the cause operator_disarm' ($b.state -eq 'stopped' -and $b.why.code -eq 'operator_disarm') ($b | ConvertTo-Json -Compress -Depth 3)
$d2 = Call 'POST' '/api/arm?on=0'
Rec '(4) a second disarm with no run held is answered the same way (a stop is never refused)' ($d2.code -eq 200 -and $null -eq $d2.json.error -and $d2.json.armed -eq $false) (Describe $d2)
$r = Call 'POST' '/api/run/resume'
Rec '(4) a stopped run is resumable in principle (step 21) but a disarm stops everything and forgets the datum, so the resume is refused by the plan check itself (run_check_failed, with gantry_not_ready listed and the text saying the run was not resumed), the run stays stopped, and nothing is sent by the attempt' ([string]$r.json.code -eq 'run_check_failed' -and [string]$r.json.error -match 'not resumed' -and (@($r.json.check.problems | ForEach-Object { [string]$_.code }) -contains 'gantry_not_ready') -and [string]$r.json.run.state -eq 'stopped') (Describe $r)
$kst = Stop-Storm $ka
Rec '(4) the keepalive polls were all answered' ([int]$kst.fail -eq 0 -and [int]$kst.ok -ge 3) ("ok $($kst.ok) fail $($kst.fail)")
'@ }
. $runScenario
Check-Stopped 'disarm' 'operator_disarm'

# =====================================================================================================================
# (5) The console-presence pause
# =====================================================================================================================
$scn = @{ name = 'presence'; world = @{}; limitS = 150; data = @{ plan = (Get-PlanText 2 12 4 $false); uid = $uidOf }; client = @'
# From the start of the run until the pause the client polls NOTHING: the time that counts is the model's (50 ms a pass), and it is read
# from the tick's own copy, never from a request.
$s = Call 'POST' '/api/run/start' $sync.plan
$tStart = [double]$sync.simNow
$run = $s.json.run
Rec '(5) the run starts, and its presence line says the pause is ON with the limit 10 s' ($s.code -eq 200 -and $null -eq $s.json.error -and $run.presence.enabled -eq $true -and $run.presence.limit_ms -eq 10000) (Describe $s)
$ok = WaitFor { [double]$sync.simNow - $tStart -ge 8000 } 60000
Rec '(5) 8 s of the model''s time with no poll: the run is still running (the limit is 10 s, not less)' ($ok -and [string]$sync.runState -eq 'running') ("state $($sync.runState) after " + ([double]$sync.simNow - $tStart) + " ms")
$ok = WaitFor { [string]$sync.runState -eq 'paused' } 60000
$gone = [double]$sync.simNow - $tStart
Rec ('(5) no poll for 10 s of the model''s time pauses the running run at its next boundary, for the console (paused after ' + [int]$gone + ' ms of silence)') ($ok -and [string]$sync.pausedFor -eq 'console_lost' -and [string]$sync.runWhy -eq 'console_lost' -and $gone -ge 10000) ("state $($sync.runState) paused_for $($sync.pausedFor) why $($sync.runWhy) after $gone ms")
$st = Call 'GET' '/api/status'
$b = $st.json.run
Rec '(5) the status says so: paused, for console_lost, the reason console_lost, the why code console_lost with a message that names the silence, and the presence line still says ON' ($b.state -eq 'paused' -and $b.paused_for -eq 'console_lost' -and $b.pause_reason -eq 'console_lost' -and $b.why.code -eq 'console_lost' -and $b.why.msg -like '*not heard*' -and $b.presence.enabled -eq $true) ($b | ConvertTo-Json -Compress -Depth 4)
$h = @($sync.headLog.ToArray()); $g = @($sync.gantryLog.ToArray()); $z = @($sync.zmcLog.ToArray())
Rec '(5) nothing was stopped: still armed, the gantry drives enabled, the datum kept, and no stop frame went to any board or to the ZMC' ($st.json.armed -eq $true -and $st.json.gantry_enabled -eq $true -and $st.json.datum_set -eq $true -and ($h -notcontains '106r') -and ($g -notcontains '101n') -and ($g -notcontains '102n') -and ($z -notcontains 'RAPIDSTOP(2)') -and ($z -notcontains 'WDOG=0')) ("armed $($st.json.armed) gantry $($st.json.gantry_enabled) datum $($st.json.datum_set)")
$d0 = [int]$b.done
WaitTicks 60 | Out-Null
Rec '(5) the paused run does not progress while it waits for the operator' ((RunBlock).state -eq 'paused' -and [int]$sync.runDone -eq $d0) ("done $($sync.runDone) vs $d0")
$rr = Call 'POST' '/api/run/resume'
Rec '(5) the operator resumes it: accepted, running again, and the console_lost reason is gone' ($rr.code -eq 200 -and $null -eq $rr.json.error -and $rr.json.run.state -eq 'running' -and [string]$rr.json.run.why.code -eq '') (Describe $rr)
$states = @(); $allRunning = $true
for ($i = 0; $i -lt 3; $i++) {
    WaitTicks 150 | Out-Null
    $b = RunBlock
    $states += ([string]$b.state + '/' + [string]$b.done)
    if ($b.state -ne 'running') { $allRunning = $false }
}
Rec '(5) with a poll every 7.5 s of the model''s time (150 passes), 22 s of the run go by and it never pauses' $allRunning ($states -join ' ')
$p = Call 'POST' '/api/run/pause'
$ok = WaitFor { [string]$sync.runState -eq 'paused' } 30000
$ab = Call 'POST' '/api/run/abandon'
$b = RunBlock
Rec '(5) the paused run can be abandoned (moves nothing): cancelled, why abandoned' ($ok -and $ab.code -eq 200 -and $null -eq $ab.json.error -and $b.state -eq 'cancelled' -and $b.why.code -eq 'abandoned') ((Describe $ab) + ' ' + ($b | ConvertTo-Json -Compress -Depth 3))
'@ }
. $runScenario
Check ($script:run.state -ceq 'cancelled' -and [string]$script:run.why.code -ceq 'abandoned' -and [MachineSim]::VacuumOpens -eq 0 -and [MachineSim]::PumpFrames -eq 0 -and [MachineSim]::Forbidden.Count -eq 0) "presence: the run ended abandoned, and nothing but air moves was sent"

$scn = @{ name = 'presence_off'; world = @{ cycleEdit = { param($c) $c.console_presence_pause = $false } }; limitS = 120; data = @{ plan = (Get-PlanText 1 12 4 $false); uid = $uidOf }; client = @'
$s = Call 'POST' '/api/run/start' $sync.plan
$tStart = [double]$sync.simNow
$run = $s.json.run
Rec '(5) with console_presence_pause off in cycle.json the run starts and its presence line SAYS the pause is off' ($s.code -eq 200 -and $null -eq $s.json.error -and $run.presence.enabled -eq $false) (Describe $s)
WaitFor { [string]$sync.runState -eq 'running' } 10000 | Out-Null
$notRunning = 0
while ([double]$sync.simNow - $tStart -lt 16000 -and [string]$sync.runState -ne 'completed') {
    if ([string]$sync.runState -ne 'running') { $notRunning++ }
    [System.Threading.Thread]::Sleep(5)
}
Rec '(5) 16 s of the model''s time with no poll: the run never left running' ($notRunning -eq 0 -and [string]$sync.runState -eq 'running' -and [string]$sync.runWhy -eq '') ("not running in $notRunning samples, state $($sync.runState) why $($sync.runWhy)")
$b = RunBlock
Rec '(5) the status still says the presence pause is off (never silently)' ($b.presence.enabled -eq $false -and $b.state -eq 'running') ($b.presence | ConvertTo-Json -Compress)
$sync.stopSentAt = NowMs
$st = Call 'POST' '/api/stop'
WaitFor { [string]$sync.runState -eq 'stopped' } 15000 | Out-Null
WaitTicks 6 | Out-Null
Rec '(5) and a STOP ends it' ($st.code -eq 200 -and $null -eq $st.json.error) (Describe $st)
'@ }
. $runScenario
Check-Stopped 'presence_off' 'software_stop'

# =====================================================================================================================
# (6) Bad plans
# =====================================================================================================================
$planBad = New-SimPlan 1 4 4 $false 'air' 'off'
$planBad.placements[0].nozzle = 12
$planBad.placements[1].feeder = 79
$scn = @{ name = 'badplans'; world = @{}; limitS = 90; data = @{ plan = (Get-PlanText 1 4 4 $false); planBad = (ConvertTo-SimJson $planBad); planProd = (ConvertTo-SimJson (New-SimPlan 1 2 4 $false 'production' 'on')); uid = $uidOf }; client = @'
$nothing = { (RunBlock) -eq $null -and [int]$sync.tl -eq [int]$sync.tl0 }
$r = Call 'POST' '/api/run/start' 'this is not a plan'
Rec '(6) a body that is not JSON is refused (run_plan_body) with the reason in the text, and nothing is started or sent' ($r.code -eq 200 -and $r.json.code -eq 'run_plan_body' -and $r.json.error -like 'Run plan refused:*' -and (& $nothing)) (Describe $r)
$r = Call 'POST' '/api/run/start' ''
Rec '(6) an empty body is refused (run_plan_body), and nothing is started or sent' ($r.json.code -eq 'run_plan_body' -and $r.json.error -like 'Run plan refused:*' -and (& $nothing)) (Describe $r)
$r = Call 'POST' '/api/run/start' '{"v":1}'
Rec '(6) JSON that is not a plan is refused with a code and its text, and nothing is started or sent' ($r.json.error -like 'Run*refused*' -and -not [string]::IsNullOrEmpty([string]$r.json.code) -and (& $nothing)) (Describe $r)
$chk = Call 'POST' '/api/run/check' $sync.planBad
$r = Call 'POST' '/api/run/start' $sync.planBad
$np = @($r.json.check.problems).Count
Rec ('(6) a plan the check refuses (nozzle 12 has no calibration, feeder 79 is not taught) is refused with run_check_failed and the FULL problem list (' + $np + ' problems, each with a code) - the same list the check gives') ($r.code -eq 200 -and $r.json.code -eq 'run_check_failed' -and $r.json.error -like 'Run refused:*' -and $np -ge 2 -and $np -eq @($chk.json.problems).Count -and @(@($r.json.check.problems) | Where-Object { [string]::IsNullOrEmpty([string]$_.code) }).Count -eq 0 -and $null -eq $r.json.run -and (& $nothing)) ((Describe $r) + " check problems " + $np + " vs " + @($chk.json.problems).Count)
$r = Call 'POST' '/api/run/start' $sync.planProd
Rec '(6) a production plan with the part check ON is refused with run_check_failed whose problem list says part_check_unavailable (production is built, plan step 21, but the part check is plan step 22: a plan that asks for it cannot be run), and nothing is started or sent' ($r.json.code -eq 'run_check_failed' -and $r.json.error -like 'Run refused:*' -and (@($r.json.check.problems | ForEach-Object { [string]$_.code }) -contains 'part_check_unavailable') -and $null -eq $r.json.run -and (& $nothing)) ((Describe $r) + " problems=[" + (@($r.json.check.problems | ForEach-Object { [string]$_.code }) -join ',') + "]")
$r1 = Call 'POST' '/api/run/pause'
$r2 = Call 'POST' '/api/run/resume'
$r3 = Call 'POST' '/api/run/abandon'
Rec '(6) a pause, a resume and an abandon with no run at all are each refused (run_not_active) with their own text' ($r1.json.code -eq 'run_not_active' -and $r2.json.code -eq 'run_not_active' -and $r3.json.code -eq 'run_not_active' -and $r1.json.error -ne $r2.json.error -and $r2.json.error -ne $r3.json.error -and (& $nothing)) ("codes: [" + [string]$r1.json.code + "] [" + [string]$r2.json.code + "] [" + [string]$r3.json.code + "] errors: [" + [string]$r1.json.error + "] [" + [string]$r2.json.error + "] [" + [string]$r3.json.error + "]")
$d = Call 'POST' '/api/arm?on=0'
$r = Call 'POST' '/api/run/start' $sync.plan
Rec '(6) a start while the machine is disarmed is refused (run_check_failed, whose problem list says gantry_not_ready) with the text, and nothing is started or sent' ($d.json.armed -eq $false -and $r.json.code -eq 'run_check_failed' -and $r.json.error -like 'Run refused:*' -and (@($r.json.check.problems | ForEach-Object { [string]$_.code }) -contains 'gantry_not_ready') -and $null -eq (RunBlock)) ("disarm armed=[" + [string]$d.json.armed + "] code=[" + [string]$r.json.code + "] error=[" + [string]$r.json.error + "] block=[" + [string](RunBlock).state + "] problems=[" + (@($r.json.check.problems | ForEach-Object { [string]$_.code }) -join ',') + "]")
'@ }
. $runScenario
Check (-not (Test-Path -LiteralPath $script:runPlanFile) -and -not (Test-Path -LiteralPath $script:runStateFile)) "badplans: no refused start wrote run-plan.json or run-state.json"
Check ($null -eq $script:run -and [MachineSim]::VacuumOpens -eq 0 -and [MachineSim]::PumpFrames -eq 0) "badplans: no run was ever created"

# =====================================================================================================================
# (7) The origin test, in every spelling
# =====================================================================================================================
$scn = @{ name = 'origin'; world = @{}; limitS = 120; data = @{ plan = (Get-PlanText 1 12 4 $false); uid = $uidOf; jogMm = $jogMm }; client = @'
$evil = @{ 'Origin' = 'http://evil.example' }
$cross = @{ 'Sec-Fetch-Site' = 'cross-site' }
$home1 = @{ 'Origin' = "http://localhost:$port" }
WaitTicks 10 | Out-Null
$c0 = Call 'GET' '/api/status' $null $home1
WaitTicks 3 | Out-Null
$m1 = [double]$sync.pollMs; $tl1 = [int]$sync.tl
Rec '(7) fixture: a poll from this origin is served, and the server has stamped the console as there' ($c0.code -eq 200 -and $m1 -ge 0) ("$(Describe $c0) stamp $m1")
$cases = @(
    @('GET', '/API/STATUS', $evil, $null), @('GET', '/API/RUN/STATUS', $cross, $null), @('POST', '/API/RUN/START', $evil, $sync.plan),
    @('POST', "/Api/Jog?axis=x&mm=$($sync.jogMm)", $evil, $null), @('OPTIONS', '/API/RUN/START', @{}, $null), @('POST', '/api/run/start', $evil, $sync.plan),
    @('POST', '/API/ARM?on=1', $cross, $null), @('POST', '/API/HEAD/VALVE?nozzle=1&type=vacuum&state=1', $evil, $null), @('POST', '/aPi/RuN/cHeCk', $evil, $sync.plan)
)
$bad = New-Object System.Collections.ArrayList
foreach ($c in $cases) {
    $r = Call $c[0] $c[1] $c[3] $c[2]
    if (-not ($r.code -eq 403 -and $r.text -ceq 'Forbidden: cross-origin request')) { [void]$bad.Add(($c[0] + ' ' + $c[1] + ' -> ' + (Describe $r))) }
}
WaitTicks 4 | Out-Null
Rec ('(7) ' + $cases.Count + ' requests in upper, mixed and lower case from another origin, from a cross-site fetch or as an OPTIONS are each answered 403 Forbidden: cross-origin request') ($bad.Count -eq 0) ($bad -join ' | ')
Rec '(7) ... and they started no run, sent nothing to any controller, and did not count as the console being there (the stamp did not move)' ([string]$sync.runState -eq '' -and [int]$sync.tl -eq $tl1 -and [double]$sync.pollMs -eq $m1) ("run [$($sync.runState)] timeline $($sync.tl) vs $tl1 stamp $($sync.pollMs) vs $m1")
$c1 = Call 'GET' '/API/STATUS' $null $home1
WaitTicks 3 | Out-Null
Rec '(7) the same upper-case poll from this origin is served, and moves the stamp (the console is there)' ($c1.code -eq 200 -and $null -ne $c1.json -and [double]$sync.pollMs -gt $m1) ("$(Describe $c1) stamp $($sync.pollMs) vs $m1")
$c2 = Call 'GET' '/API/RUN/STATUS' $null $home1
Rec '(7) ... and so is an upper-case run status poll (the routes ignore case, so these are the same routes)' ($c2.code -eq 200 -and $c2.json.kind -eq 'run_status') (Describe $c2)

$ka = Start-Storm 250
$s = Call 'POST' '/API/RUN/START' $sync.plan $home1
Rec '(7) an upper-case start from this origin starts the run (the same route as the lower-case one)' ($s.code -eq 200 -and $null -eq $s.json.error -and $s.json.run.state -eq 'running') (Describe $s)
$ok = WaitFor { $b = RunBlock; $null -ne $b -and $b.state -eq 'running' -and [string]$b.current.op -ne '' }
$bad = New-Object System.Collections.ArrayList
foreach ($c in @(@('POST', '/API/RUN/PAUSE', $evil), @('POST', '/Api/Run/Resume', $cross), @('POST', '/API/RUN/ABANDON', $evil), @('POST', '/API/RUN/START', $evil))) {
    $r = Call $c[0] $c[1] ($(if ($c[1] -like '*START') { $sync.plan } else { $null })) $c[2]
    if (-not ($r.code -eq 403 -and $r.text -ceq 'Forbidden: cross-origin request')) { [void]$bad.Add(($c[1] + ' -> ' + (Describe $r))) }
}
$b = RunBlock
Rec '(7) while the run runs, a pause, a resume, an abandon and a second start from another origin are each 403, and the run is still running with no pause asked for' ($ok -and $bad.Count -eq 0 -and $b.state -eq 'running' -and $b.pause_requested -eq $false) (($bad -join ' | ') + ' ' + ($b | ConvertTo-Json -Compress -Depth 3))
$j = Call 'POST' "/API/JOG?axis=x&mm=$($sync.jogMm)" $null $home1
Rec '(7) an upper-case jog from this origin reaches the busy gate and is refused run_busy (the gate and the origin test agree on the spelling)' ($j.code -eq 200 -and $j.json.code -eq 'run_busy') (Describe $j)
$sync.stopSentAt = NowMs
$st = Call 'POST' '/api/stop'
WaitFor { [string]$sync.runState -eq 'stopped' } 15000 | Out-Null
WaitTicks 6 | Out-Null
$kst = Stop-Storm $ka
Rec '(7) a STOP from this origin ends the run' ($st.code -eq 200 -and $null -eq $st.json.error) (Describe $st)
'@ }
. $runScenario
Check-Stopped 'origin' 'software_stop'

# =====================================================================================================================
# (8) The stop poll reaches the check a start runs, and the page can ask which modes the build runs
# =====================================================================================================================
$script:RealStopPoll = ${function:Test-RunPlanStopPoll}
# The server's poll carries out a real STOP when one is waiting; the test's stands in for it, answers what the client sets and counts how many
# times it was asked. It is the very name the routes pass to the check (${function:Test-RunPlanStopPoll}).
function Test-RunPlanStopPoll { $sync.stopPollCalls = [int]$sync.stopPollCalls + 1; return [bool]$sync.stopPollAnswer }
$scn = @{ name = 'stoppoll'; world = @{}; limitS = 120; data = @{ plan = (Get-PlanText 1 12 4 $false); uid = $uidOf; stopPollAnswer = $false; stopPollCalls = 0 }; client = @'
$nothing = { (RunBlock) -eq $null -and [int]$sync.tl -eq [int]$sync.tl0 }
$rs = Call 'GET' '/api/run/status'
Rec '(8) GET /api/run/status names the modes this build runs (modes_built): air, pick_to_reject and production (plan step 20 added the second, step 21 the third), and the run is null' ($rs.code -eq 200 -and $rs.json.kind -eq 'run_status' -and (@($rs.json.modes_built) -join ',') -ceq 'air,pick_to_reject,production' -and $null -eq $rs.json.run) (Describe $rs)
$sync.stopPollAnswer = $true
$n0 = [int]$sync.stopPollCalls
$ck = Call 'POST' '/api/run/check' $sync.plan
Rec '(8) a plan check that a STOP ended is refused run_plan_stopped, is not answered as a result, and the stop poll was asked' ($ck.json.code -eq 'run_plan_stopped' -and $ck.json.error -like 'Run plan check stopped*' -and $null -eq $ck.json.ok -and [int]$sync.stopPollCalls -gt $n0 -and (& $nothing)) ((Describe $ck) + " asked " + ([int]$sync.stopPollCalls - $n0))
$n0 = [int]$sync.stopPollCalls
$s = Call 'POST' '/api/run/start' $sync.plan
Rec '(8) a start whose check a STOP ended is refused run_check_stopped (the start passes the same poll to its check), nothing is started or sent, and the stop poll was asked' ($s.code -eq 200 -and $s.json.code -eq 'run_check_stopped' -and $s.json.error -like 'Run refused:*' -and [int]$sync.stopPollCalls -gt $n0 -and (& $nothing)) ((Describe $s) + " asked " + ([int]$sync.stopPollCalls - $n0))
$sync.stopPollAnswer = $false
$n0 = [int]$sync.stopPollCalls
$ka = Start-Storm 250
$s = Call 'POST' '/api/run/start' $sync.plan
Rec '(8) with no STOP the same start is accepted, and the stop poll was asked on the way' ($s.code -eq 200 -and $null -eq $s.json.error -and $s.json.run.state -eq 'running' -and [int]$sync.stopPollCalls -gt $n0) ((Describe $s) + " asked " + ([int]$sync.stopPollCalls - $n0))
$rs = Call 'GET' '/api/run/status'
Rec '(8) ... and /api/run/status still names the modes, now with the run' ((@($rs.json.modes_built) -join ',') -ceq 'air,pick_to_reject,production' -and $rs.json.run.state -eq 'running') (Describe $rs)
$sync.stopSentAt = NowMs
$st = Call 'POST' '/api/stop'
WaitFor { [string]$sync.runState -eq 'stopped' } 15000 | Out-Null
WaitTicks 6 | Out-Null
$kst = Stop-Storm $ka
Rec '(8) a STOP ends the run' ($st.code -eq 200 -and $null -eq $st.json.error) (Describe $st)
'@ }
. $runScenario
Set-Item -Path Function:\Test-RunPlanStopPoll -Value $script:RealStopPoll
Check-Stopped 'stoppoll' 'software_stop'

# =====================================================================================================================
# (9) /api/calibration/get does not rewrite the file while a run runs
# =====================================================================================================================
$calPath = Join-Path $simDir "nozzle-calibration.json"
$calLegacy = Join-Path $simDir "nozzle-calibration.top_camera_legacy.json"
$calBak = Join-Path $simDir "nozzle-calibration.json.bak"
$scn = @{ name = 'calread'; world = @{}; limitS = 120; data = @{ plan = (Get-PlanText 1 12 4 $false); uid = $uidOf; calPath = $calPath; calLegacy = $calLegacy; calBak = $calBak }; client = @'
function FileHash([string]$path) {
    if (-not [System.IO.File]::Exists($path)) { return 'missing' }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return [System.BitConverter]::ToString($sha.ComputeHash([System.IO.File]::ReadAllBytes($path))) } finally { $sha.Dispose() }
}
$ka = Start-Storm 250
$s = Call 'POST' '/api/run/start' $sync.plan
$ok = WaitFor { $b = RunBlock; $null -ne $b -and $b.state -eq 'running' -and [string]$b.current.op -ne '' }
Rec '(9) a run is started' ($s.code -eq 200 -and $null -eq $s.json.error -and $ok) (Describe $s)
# The file goes back to the old frame (nozzle 1's imprint in its offset, no offset_frame) while the run runs: the run holds the positions it
# computed at its start, so this does not touch it, and it is exactly what a read would re-express and rewrite.
$o = [System.IO.File]::ReadAllText($sync.calPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
[void]$o.PSObject.Properties.Remove('offset_frame')
[void]$o.PSObject.Properties.Remove('top_link')
$o.nozzles.'1'.offset_source = 'imprint (test fixture)'
$o.nozzles.'1'.offset_x_mm = 12.5
$o.nozzles.'1'.offset_y_mm = -3.25
[System.IO.File]::WriteAllText($sync.calPath, ($o | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
$h0 = FileHash $sync.calPath
$r = Call 'GET' '/api/calibration/get'
$h1 = FileHash $sync.calPath
Rec '(9) while the run RUNS, GET /api/calibration/get answers the calibration re-expressed in the nozzle_1 frame for that read (nozzle 1 is the reference: 0, 0, its imprint moved to top_link, the migration recorded)' ($r.code -eq 200 -and $null -eq $r.json.error -and $r.json.offset_frame -eq 'nozzle_1' -and [double]$r.json.top_link.x_mm -eq 12.5 -and [double]$r.json.nozzles.'1'.offset_x_mm -eq 0 -and $null -ne $r.json.offset_frame_migrated) (Describe $r)
Rec '(9) ... and the file was NOT rewritten: its bytes are the same, there is no .bak and no top_camera_legacy copy' ($h0 -ne 'missing' -and $h1 -ceq $h0 -and -not [System.IO.File]::Exists($sync.calBak) -and -not [System.IO.File]::Exists($sync.calLegacy)) ("same bytes: " + ($h1 -ceq $h0) + " bak " + [System.IO.File]::Exists($sync.calBak) + " legacy " + [System.IO.File]::Exists($sync.calLegacy))
$r2 = Call 'GET' '/api/calibration/get'
Rec '(9) a second read while the run runs gives the same answer and still writes nothing' ($r2.json.offset_frame -eq 'nozzle_1' -and [double]$r2.json.nozzles.'1'.offset_x_mm -eq 0 -and (FileHash $sync.calPath) -ceq $h0 -and -not [System.IO.File]::Exists($sync.calLegacy)) (Describe $r2)
$p = Call 'POST' '/api/run/pause'
$ok = WaitFor { [string]$sync.runState -eq 'paused' } 30000
WaitTicks 10 | Out-Null
$r3 = Call 'GET' '/api/calibration/get'
$h3 = FileHash $sync.calPath
Rec '(9) while the run is PAUSED the read is what it always was: the file is re-expressed and rewritten, the old one kept as .bak and as the top_camera_legacy copy' ($ok -and $r3.json.offset_frame -eq 'nozzle_1' -and [double]$r3.json.nozzles.'1'.offset_x_mm -eq 0 -and $h3 -cne $h0 -and [System.IO.File]::Exists($sync.calBak) -and [System.IO.File]::Exists($sync.calLegacy)) ("rewritten: " + ($h3 -cne $h0) + " bak " + [System.IO.File]::Exists($sync.calBak) + " legacy " + [System.IO.File]::Exists($sync.calLegacy) + " " + (Describe $r3))
$ab = Call 'POST' '/api/run/abandon'
$kst = Stop-Storm $ka
Rec '(9) the paused run is abandoned' ($ab.code -eq 200 -and $null -eq $ab.json.error) (Describe $ab)
'@ }
. $runScenario
Check ($script:run.state -ceq 'cancelled' -and [MachineSim]::VacuumOpens -eq 0 -and [MachineSim]::PumpFrames -eq 0 -and [MachineSim]::Forbidden.Count -eq 0) "calread: the run ended abandoned, and nothing but air moves was sent"

# =====================================================================================================================
# (10) The placement job over HTTP: the working slot, the named jobs, the refusals (P2, 2026-11-11)
# =====================================================================================================================
# No run, no machine command: the job routes store a file the page sends and send nothing to any controller. The names go over the wire as the page
# sends them (encodeURIComponent, UTF-8), so the server's own decoding of a Persian name with a half-space is exercised, not a stand-in's.
$scn = @{ name = 'jobs'; world = @{}; limitS = 120; data = @{ simDir = $simDir }; client = @'
$fa = -join ([char[]](0x0628, 0x0631, 0x062F, 0x200C, 0x06A9, 0x0627, 0x0631))
$enc = [System.Uri]::EscapeDataString($fa)
$u8 = New-Object System.Text.UTF8Encoding($false)
$jobsDir = Join-Path $sync.simDir 'jobs'
$z0 = @($sync.zmcLog.ToArray()).Count; $h0 = @($sync.headLog.ToArray()).Count; $g0 = @($sync.gantryLog.ToArray()).Count
$j1 = '{"saved_at":"2026-11-11T00:00:00Z","name":"' + $fa + '","components":[{"ref":"R1"}],"board_origin":{"x_mm":10.5,"y_mm":20,"frame":{"id":"a1b2","source":"home_switch"}}}'
$e = Call 'GET' '/api/job/load'
Rec '(10) no working job: /api/job/load answers {} as it always did, with no revision header' ($e.code -eq 200 -and $e.text.Trim() -ceq '{}' -and $e.xrev -eq '') (Describe $e)
$s1 = Call 'POST' '/api/job/save?kind=auto&base=none' $j1
Rec '(10) the page''s first autosave (base=none) is written: success, the revision is the SHA-256 of the bytes sent' ($s1.code -eq 200 -and $s1.json.success -eq $true -and [string]$s1.json.rev -match '^[0-9a-f]{64}$') (Describe $s1)
$sha = [System.Security.Cryptography.SHA256]::Create()
$want = ([System.BitConverter]::ToString($sha.ComputeHash($u8.GetBytes($j1))) -replace '-', '').ToLowerInvariant()
Rec '(10) ... and that revision is the hash of the exact bytes (UTF-8, Persian intact)' ([string]$s1.json.rev -ceq $want) ([string]$s1.json.rev + ' vs ' + $want)
$l1 = Call 'GET' '/api/job/load'
Rec '(10) /api/job/load returns the bytes as saved and X-Job-Rev says the same revision' ($l1.code -eq 200 -and $u8.GetString($l1.bytes) -ceq $j1 -and $l1.xrev -ceq $want) ((Describe $l1) + ' xrev ' + $l1.xrev)
$s2 = Call 'POST' ('/api/job/save?kind=auto&base=' + ('0' * 64)) '{"name":"other window"}'
Rec '(10) a save whose base is not the file''s revision is refused (job_changed_elsewhere) with the file''s revision, and the file is unchanged' ($s2.json.code -eq 'job_changed_elsewhere' -and [string]$s2.json.current_rev -ceq $want -and $u8.GetString((Call 'GET' '/api/job/load').bytes) -ceq $j1) (Describe $s2)
$s3 = Call 'POST' ('/api/job/save?kind=auto&base=' + $want) ($j1 -replace 'R1', 'R2')
Rec '(10) a save with the right base is written, and the previous content is job.json.bak' ($s3.json.success -eq $true -and [System.IO.File]::Exists((Join-Path $sync.simDir 'job.json.bak')) -and $u8.GetString([System.IO.File]::ReadAllBytes((Join-Path $sync.simDir 'job.json.bak'))) -ceq $j1) (Describe $s3)
$s4 = Call 'POST' '/api/job/save' 'not json'
Rec '(10) a body that is not JSON is refused with the text the route always gave, and the file is untouched' ($s4.json.error -ceq 'Job is not valid JSON' -and $s4.json.code -eq 'job_not_json') (Describe $s4)
$s5 = Call 'POST' '/api/job/save' '[1,2]'
Rec '(10) a JSON array is not a job (job_not_object)' ($s5.json.code -eq 'job_not_object') (Describe $s5)

# ---- named jobs
$n1 = Call 'POST' ('/api/jobs/save?name=' + $enc) $j1
Rec '(10) save as: a name with Persian letters and a half-space is accepted and answered back as sent' ($n1.code -eq 200 -and $n1.json.success -eq $true -and $n1.json.name -ceq $fa -and [System.IO.File]::Exists((Join-Path $jobsDir ($fa + '.json')))) (Describe $n1)
$ls = Call 'GET' '/api/jobs/list'
Rec '(10) the list holds it (name intact), says it was the last one saved, and carries the working slot''s revision' ($ls.json.kind -eq 'job_list' -and @($ls.json.jobs).Count -eq 1 -and @($ls.json.jobs)[0].name -ceq $fa -and $ls.json.last.name -ceq $fa -and $ls.json.last.exists -eq $true -and [string]$ls.json.working.rev -match '^[0-9a-f]{64}$') (Describe $ls)
$n2 = Call 'POST' ('/api/jobs/save?name=' + $enc) $j1
Rec '(10) a second save under the same name is refused (job_exists), not overwritten' ($n2.json.code -eq 'job_exists') (Describe $n2)
$n2b = Call 'POST' ('/api/jobs/save?overwrite=1&name=' + [System.Uri]::EscapeDataString($fa.ToUpperInvariant()) ) ($j1 -replace 'R1', 'R3')
Rec '(10) overwrite=1 under the same name replaces it (the previous content is .bak)' ($n2b.json.success -eq $true -and [System.IO.File]::Exists((Join-Path $jobsDir ($fa + '.json.bak')))) (Describe $n2b)
$bad = New-Object System.Collections.ArrayList
$evil = @('..%2F..%2Fevil', '..%5C..%5Cevil', 'a%2Fb', 'a%5Cb', 'C%3A%5Cevil', '%2E%2E', '.hidden', 'x.', 'x%20', 'con', 'NUL.txt', 'a%3Ab', '%E2%80%AEevil', '%252e%252e%252fevil', 'a%00b', 'a%0Ab', ('a' * 61), '', 'a%2Bb', '.last')
foreach ($ev in $evil) {
    $r = Call 'POST' ('/api/jobs/save?name=' + $ev) $j1
    if (-not ($r.json.code -eq 'job_name_invalid' -and $r.json.success -ne $true)) { [void]$bad.Add($ev + ' -> ' + (Describe $r)) }
}
Rec ('(10) ' + $evil.Count + ' names that are paths, device names, hidden, too long, empty or built to confuse are each refused (job_name_invalid)') ($bad.Count -eq 0) ($bad -join ' | ')
$outside = @(Get-ChildItem -LiteralPath $sync.simDir -Recurse -Force -File | Where-Object { $_.Name -like '*evil*' })
$inside = @(Get-ChildItem -LiteralPath $jobsDir -Force | ForEach-Object { $_.Name })
Rec '(10) ... and nothing was written by them: no file named evil anywhere, the jobs folder holds only the job, its .bak and the last-opened pointer' ($outside.Count -eq 0 -and @($inside | Where-Object { $_ -ne ($fa + '.json') -and $_ -ne ($fa + '.json.bak') -and $_ -ne '.last.json' }).Count -eq 0) ('outside ' + ($outside | ForEach-Object { $_.FullName }) + ' inside ' + ($inside -join ','))
$o1 = Call 'POST' ('/api/jobs/load?name=' + $enc)
Rec '(10) open: the answer carries the job as stored (not re-written by the server), its revision and name, and it is now the working slot' ($o1.code -eq 200 -and $o1.json.success -eq $true -and $o1.json.job.components[0].ref -eq 'R3' -and $o1.json.job.board_origin.frame.id -eq 'a1b2' -and [string]$o1.json.rev -ceq (Call 'GET' '/api/job/load').xrev) (Describe $o1)
$o2 = Call 'POST' '/api/jobs/load?name=nope'
Rec '(10) opening a job that is not there is refused (job_not_found)' ($o2.json.code -eq 'job_not_found') (Describe $o2)
$fb = 'bad' + [char]0x0646
[System.IO.File]::WriteAllBytes((Join-Path $jobsDir ($fb + '.json')), [byte[]](0xFF, 0xFE, 0x41, 0x00))
$o3 = Call 'POST' ('/api/jobs/load?name=' + [System.Uri]::EscapeDataString($fb))
$cj = [System.IO.File]::ReadAllText((Join-Path $sync.simDir 'job.json'), [System.Text.Encoding]::UTF8)
Rec '(10) a job file that is not UTF-8 is refused (job_not_utf8) and the working slot is not touched' ($o3.json.code -eq 'job_not_utf8' -and $cj.Contains('"R3"')) (Describe $o3)
[System.IO.File]::WriteAllText((Join-Path $jobsDir ($fb + '.json')), '{"truncated":', $u8)
$o4 = Call 'POST' ('/api/jobs/load?name=' + [System.Uri]::EscapeDataString($fb))
Rec '(10) a corrupt (truncated) job file is refused (job_not_json), and a refused open leaves the working slot as it was' ($o4.json.code -eq 'job_not_json' -and ([System.IO.File]::ReadAllText((Join-Path $sync.simDir 'job.json'), [System.Text.Encoding]::UTF8)).Contains('"R3"')) (Describe $o4)
$r1 = Call 'POST' ('/api/jobs/rename?from=' + $enc + '&to=renamed-1')
Rec '(10) rename: done, and the old name is gone and the new one is listed, the last-opened pointer following it' ($r1.json.success -eq $true -and -not [System.IO.File]::Exists((Join-Path $jobsDir ($fa + '.json'))) -and [System.IO.File]::Exists((Join-Path $jobsDir 'renamed-1.json')) -and (Call 'GET' '/api/jobs/list').json.last.name -ceq 'renamed-1') (Describe $r1)
$r2 = Call 'POST' ('/api/jobs/rename?from=renamed-1&to=' + [System.Uri]::EscapeDataString($fb))
Rec '(10) rename onto a name that is taken is refused (job_exists)' ($r2.json.code -eq 'job_exists') (Describe $r2)
$r3 = Call 'POST' '/api/jobs/rename?from=renamed-1&to=..%2Fx'
Rec '(10) rename to a path is refused (job_name_invalid)' ($r3.json.code -eq 'job_name_invalid') (Describe $r3)
$nb = Call 'POST' '/api/jobs/save?name=notjson' 'not json'
$nc = Call 'POST' '/api/jobs/save?name=notobject' '[1,2]'
Rec '(10) save as with a body that is not a JSON object is refused (job_not_json, job_not_object) and no file is written' ($nb.json.code -eq 'job_not_json' -and $nc.json.code -eq 'job_not_object' -and -not [System.IO.File]::Exists((Join-Path $jobsDir 'notjson.json')) -and -not [System.IO.File]::Exists((Join-Path $jobsDir 'notobject.json'))) ((Describe $nb) + ' | ' + (Describe $nc))
# A GET must never change a job: the four writing routes are POST only (a link, a prefetch or a stray GET cannot delete, rename, open or save one).
$wjBefore = [System.IO.File]::ReadAllText((Join-Path $sync.simDir 'job.json'), [System.Text.Encoding]::UTF8)
$gets = @(@('/api/jobs/delete?name=renamed-1'), @('/api/jobs/rename?from=renamed-1&to=probe-x'), @('/api/jobs/load?name=renamed-1'), @('/api/jobs/save?name=probe-y')) | ForEach-Object { Call 'GET' $_[0] }
Rec '(10) a GET to delete, rename, open or save falls through (404) and changes nothing: the job is still there, no probe file exists, the working slot is as it was' (@($gets | Where-Object { $_.code -ne 404 }).Count -eq 0 -and [System.IO.File]::Exists((Join-Path $jobsDir 'renamed-1.json')) -and -not [System.IO.File]::Exists((Join-Path $jobsDir 'probe-x.json')) -and -not [System.IO.File]::Exists((Join-Path $jobsDir 'probe-y.json')) -and ([System.IO.File]::ReadAllText((Join-Path $sync.simDir 'job.json'), [System.Text.Encoding]::UTF8)) -ceq $wjBefore) (($gets | ForEach-Object { [string]$_.code }) -join ',')
$d1 = Call 'POST' '/api/jobs/delete?name=renamed-1'
$kept = @(Get-ChildItem -LiteralPath (Join-Path $jobsDir '.kept') -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
Rec '(10) delete: the job is gone from the list and its bytes are kept under jobs/.kept (a delete hides, never loses)' ($d1.json.success -eq $true -and -not [System.IO.File]::Exists((Join-Path $jobsDir 'renamed-1.json')) -and @($kept | Where-Object { $_ -like 'renamed-1.deleted-*' }).Count -ge 1 -and ([string]$d1.json.kept) -like 'jobs/.kept/renamed-1.deleted-*') ((Describe $d1) + ' kept ' + ($kept -join ','))
$d2 = Call 'POST' '/api/jobs/delete?name=renamed-1'
Rec '(10) deleting it again is refused (job_not_found)' ($d2.json.code -eq 'job_not_found') (Describe $d2)
$big = '{"x":"' + ('a' * 8388700) + '"}'
$bg = $null
try { $bg = Call 'POST' '/api/jobs/save?name=big' $big } catch { $bg = @{ code = 0; json = $null; text = [string]$_.Exception.Message } }
Rec '(10) a body over 8 MiB is refused (job_too_large) or the connection is cut; either way no file is written' (($null -ne $bg.json -and $bg.json.code -eq 'job_too_large' -or $bg.code -eq 0) -and -not [System.IO.File]::Exists((Join-Path $jobsDir 'big.json'))) ((Describe $bg))
# ---- the page's «replace with this page» (force=1) keeps what it displaces, over HTTP
$wjPath = Join-Path $sync.simDir 'job.json'
Remove-Item -LiteralPath $wjPath -Force -ErrorAction SilentlyContinue
$aBody = '{"name":"window A","components":[{"ref":"A1"}]}'
$bBody = '{"name":"window B","components":[{"ref":"B1"}]}'
$cBody = '{"name":"window C","components":[{"ref":"C1"}]}'
$fw0 = Call 'POST' '/api/job/save?kind=manual&base=none' $aBody
$fwNo = Call 'POST' ('/api/job/save?kind=manual&base=' + ('0' * 64)) $bBody
Rec '(10) a save over a version this page never read is refused (job_changed_elsewhere) WITHOUT force: nothing written, nothing kept' ($fw0.json.success -eq $true -and $fwNo.json.code -eq 'job_changed_elsewhere' -and $u8.GetString([System.IO.File]::ReadAllBytes($wjPath)) -ceq $aBody -and @(Get-ChildItem -LiteralPath (Join-Path $jobsDir '.kept') -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'working.forced-over-*' }).Count -eq 0) (Describe $fwNo)
$fwSpell = @()
foreach ($fv in @('0', 'true', 'yes', '', '11', '1x')) {
    $fx = Call 'POST' ('/api/job/save?kind=manual&force=' + $fv + '&base=' + ('0' * 64)) $bBody
    if ($fx.json.code -ne 'job_changed_elsewhere' -or $fx.json.success -eq $true -or $u8.GetString([System.IO.File]::ReadAllBytes($wjPath)) -cne $aBody) { $fwSpell += ('force=' + $fv + ' -> ' + (Describe $fx)) }
}
Rec '(10) only force=1 forces: force=0, true, yes, an empty value, 11 and 1x are all still a conflict (job_changed_elsewhere) and write nothing' ($fwSpell.Count -eq 0) ($fwSpell -join ' | ')
$fw1 = Call 'POST' ('/api/job/save?kind=manual&force=1&base=' + ('0' * 64)) $bBody
$forcedKept = @(Get-ChildItem -LiteralPath (Join-Path $jobsDir '.kept') -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'working.forced-over-*' })
Rec '(10) force=1 replaces it, and the version it displaced (window A) is KEPT first: the answer names jobs/.kept/working.forced-over-..., the copy holds A byte for byte, job.json holds B' ($fw1.json.success -eq $true -and [string]$fw1.json.kept -like 'jobs/.kept/working.forced-over-*' -and $forcedKept.Count -eq 1 -and $u8.GetString([System.IO.File]::ReadAllBytes($forcedKept[0].FullName)) -ceq $aBody -and $u8.GetString([System.IO.File]::ReadAllBytes($wjPath)) -ceq $bBody) (Describe $fw1)
$bRev = ([System.BitConverter]::ToString($sha.ComputeHash($u8.GetBytes($bBody))) -replace '-', '').ToLowerInvariant()
$fw2 = Call 'POST' ('/api/job/save?kind=auto&base=' + $bRev) $cBody
Rec '(10) the autosave that follows pushes A out of the .bak (one generation): the .bak now holds B and the displaced A is STILL in jobs/.kept' ($fw2.json.success -eq $true -and $u8.GetString([System.IO.File]::ReadAllBytes($wjPath + '.bak')) -ceq $bBody -and @(Get-ChildItem -LiteralPath (Join-Path $jobsDir '.kept') -File | Where-Object { $_.Name -like 'working.forced-over-*' }).Count -eq 1 -and $u8.GetString([System.IO.File]::ReadAllBytes($forcedKept[0].FullName)) -ceq $aBody) (Describe $fw2)
$keptDirPath = Join-Path $jobsDir '.kept'
Remove-Item -LiteralPath $keptDirPath -Recurse -Force
[System.IO.File]::WriteAllText($keptDirPath, 'a file where the folder should be')
$fw3 = Call 'POST' ('/api/job/save?kind=manual&force=1&base=' + ('0' * 64)) $aBody
$cNow = $u8.GetString([System.IO.File]::ReadAllBytes($wjPath))
Remove-Item -LiteralPath $keptDirPath -Force
Rec '(10) force=1 when the displaced version cannot be kept (the .kept path is a file) is REFUSED (job_keep_failed): nothing written, job.json is still window C' ($fw3.json.code -eq 'job_keep_failed' -and $fw3.json.success -ne $true -and $cNow -ceq $cBody) (Describe $fw3)
[System.IO.File]::WriteAllText($wjPath, '{}', $u8)
$fw4 = Call 'POST' '/api/job/save?kind=manual&force=1' $bBody
Rec '(10) force=1 over a job.json that holds only {} (nothing was ever saved there) does not make a copy: kept is empty, the write is made' ($fw4.json.success -eq $true -and [string]$fw4.json.kept -ceq '' -and $u8.GetString([System.IO.File]::ReadAllBytes($wjPath)) -ceq $bBody) (Describe $fw4)

# ---- a working slot that cannot be used, over HTTP (the page's start-up read)
[System.IO.File]::WriteAllBytes($wjPath, [byte[]](0xFF, 0xFE, 0x41, 0x00))
$bc = Call 'GET' '/api/job/load'
$unrC = @(Get-ChildItem -LiteralPath $sync.simDir -Force -File | Where-Object { $_.Name -like 'job.json.unreadable-*' })
Rec '(10) /api/job/load over a job.json whose CONTENT is bad: the refusal job_working_unusable (a different code from a lock), the answer says a copy was kept beside job.json, the copy holds its four bytes, the file is unchanged, and there is no revision header' ($bc.json.code -eq 'job_working_unusable' -and [string]$bc.json.error -like '*job.json.unreadable-*' -and $unrC.Count -eq 1 -and [System.IO.File]::ReadAllBytes($unrC[0].FullName).Length -eq 4 -and [System.IO.File]::ReadAllBytes($wjPath).Length -eq 4 -and $bc.xrev -eq '') (Describe $bc)
$bc2 = Call 'GET' '/api/job/load'
Rec '(10) ... and reading it again makes no second copy (the same bytes are one copy)' ($bc2.json.code -eq 'job_working_unusable' -and @(Get-ChildItem -LiteralPath $sync.simDir -Force -File | Where-Object { $_.Name -like 'job.json.unreadable-*' }).Count -eq 1) (Describe $bc2)
$fsOver = [System.IO.File]::Create($wjPath); $fsOver.SetLength(8388608 + 1); $fsOver.Dispose()
$bc3 = Call 'GET' '/api/job/load'
Rec '(10) /api/job/load over a job.json larger than 8 MiB: the refusal job_too_large, NOT read, and NO copy is made (the answer says so); the file is untouched' ($bc3.json.code -eq 'job_too_large' -and [string]$bc3.json.error -like '*no copy was made*' -and @(Get-ChildItem -LiteralPath $sync.simDir -Force -File | Where-Object { $_.Name -like 'job.json.unreadable-*' }).Count -eq 1 -and (Get-Item -LiteralPath $wjPath).Length -eq 8388609) (Describe $bc3)
Remove-Item -LiteralPath $wjPath -Force
# H2 (2026-11-11): no working slot, but a kept job.json.unreadable-* (the one copy made above) beside where it was: the page's start-up read is REFUSED, not answered {}. A page that
# was answered {} would show a fresh board and its first autosave would write a new working slot over the memory of the origin and places. Nothing is written by this read.
$namesBeforeM = @(Get-ChildItem -LiteralPath $sync.simDir -Recurse -Force -File | ForEach-Object { $_.FullName } | Sort-Object)
$bm = Call 'GET' '/api/job/load'
$namesAfterM = @(Get-ChildItem -LiteralPath $sync.simDir -Recurse -Force -File | ForEach-Object { $_.FullName } | Sort-Object)
Rec '(10) H2: /api/job/load with no working slot but a kept job.json.unreadable-* beside it: the refusal job_working_missing_copy (not {}), it names History -> restore, there is no revision header, and the read wrote nothing' ($bm.json.code -eq 'job_working_missing_copy' -and [string]$bm.json.error -like '*job.json.unreadable-*' -and [string]$bm.json.error -like '*History -> restore is the way back*' -and $bm.xrev -eq '' -and -not [System.IO.File]::Exists($wjPath) -and (($namesBeforeM -join '|') -ceq ($namesAfterM -join '|'))) (Describe $bm)
foreach ($uc in @(Get-ChildItem -LiteralPath $sync.simDir -Force -File | Where-Object { $_.Name -like 'job.json.unreadable-*' })) { Remove-Item -LiteralPath $uc.FullName -Force }
$histJobDir = Join-Path (Join-Path $sync.simDir 'data-history') 'job.json'
$histJobSave = $null
if (Test-Path -LiteralPath $histJobDir) { $histJobSave = Join-Path $sync.simDir 'data-history-job-aside'; Move-Item -LiteralPath $histJobDir -Destination $histJobSave }
if (Test-Path -LiteralPath ($wjPath + '.bak')) { Move-Item -LiteralPath ($wjPath + '.bak') -Destination (Join-Path $sync.simDir 'job.json.bak.aside') -Force }
$bm2 = Call 'GET' '/api/job/load'
Rec '(10) H2: with nothing of the working slot beside it (no .bak, no history, no copy) /api/job/load answers {} as it always did' ($bm2.code -eq 200 -and $bm2.text.Trim() -ceq '{}' -and $bm2.xrev -eq '') (Describe $bm2)
if ($null -ne $histJobSave) { Move-Item -LiteralPath $histJobSave -Destination $histJobDir }
if (Test-Path -LiteralPath (Join-Path $sync.simDir 'job.json.bak.aside')) { Move-Item -LiteralPath (Join-Path $sync.simDir 'job.json.bak.aside') -Destination ($wjPath + '.bak') -Force }

# A named save that cannot write the working slot still stands, and says so (working_ok false): job.json is made a FOLDER, so the working write must fail.
Remove-Item -LiteralPath (Join-Path $sync.simDir 'job.json') -Force
[void][System.IO.Directory]::CreateDirectory((Join-Path $sync.simDir 'job.json'))
$wf = Call 'POST' '/api/jobs/save?name=wfail' $j1
Remove-Item -LiteralPath (Join-Path $sync.simDir 'job.json') -Recurse -Force
Rec '(10) save as when the working slot cannot be written: the named job is written and the answer says working_ok false with the reason (the save stands, nothing is claimed that did not happen)' ($wf.json.success -eq $true -and $wf.json.working_ok -eq $false -and [string]$wf.json.working_why -ne '' -and [System.IO.File]::Exists((Join-Path $jobsDir 'wfail.json'))) (Describe $wf)
$l2 = Call 'GET' '/api/status'
Rec '(10) the server is still answering after all this' ($l2.code -eq 200 -and $null -eq $l2.json.error) (Describe $l2)
Rec '(10) none of the job routes sent anything to the ZMC, the head board or the gantry board' (@($sync.zmcLog.ToArray()).Count -eq $z0 -and @($sync.headLog.ToArray()).Count -eq $h0 -and @($sync.gantryLog.ToArray()).Count -eq $g0) ("zmc " + @($sync.zmcLog.ToArray()).Count + "/$z0 head " + @($sync.headLog.ToArray()).Count + "/$h0 gantry " + @($sync.gantryLog.ToArray()).Count + "/$g0")
'@ }
. $runScenario
Check ([MachineSim]::VacuumOpens -eq 0 -and [MachineSim]::BlowOpens -eq 0 -and [MachineSim]::PumpFrames -eq 0 -and [MachineSim]::Forbidden.Count -eq 0) "jobs: no valve, no pump and none of the frames the cycle never sends"
# What the routes wrote to the journal (the simulator records Write-Journal): one row for each job the scenario opened, renamed and deleted, none for a refusal.
$jjFa = -join ([char[]](0x0628, 0x0631, 0x062F, 0x200C, 0x06A9, 0x0627, 0x0631))
$jjRows = @(Get-SimJournal 'config.changed' | Where-Object { [string]$_.data.section -ceq 'jobs' })
$jjOpen = @($jjRows | Where-Object { [string]$_.data.what -ceq 'job_open' }); $jjRen = @($jjRows | Where-Object { [string]$_.data.what -ceq 'job_rename' }); $jjDel = @($jjRows | Where-Object { [string]$_.data.what -ceq 'job_delete' })
Check ($jjOpen.Count -eq 1 -and [string]$jjOpen[0].data.file -ceq ('jobs/' + $jjFa + '.json') -and [string]$jjOpen[0].data.sha256 -match '^[0-9a-f]{64}$') "(10) the one successful open is journalled (config.changed, what job_open, the job's file and the SHA-256 of what became the working copy); the refused opens are not"
Check ($jjRen.Count -eq 1 -and [string]$jjRen[0].data.file -ceq 'jobs/renamed-1.json' -and [string]$jjRen[0].data.from -ceq $jjFa) "(10) the one successful rename is journalled (job_rename, the new file and the old name); the refused ones are not"
Check ($jjDel.Count -eq 1 -and [string]$jjDel[0].data.file -ceq 'jobs/renamed-1.json' -and [string]$jjDel[0].data.kept -like 'jobs/.kept/renamed-1.deleted-*') "(10) the one successful delete is journalled (job_delete, the file and where its bytes were kept); the refused ones are not"
$jjForced = @($jjRows | Where-Object { [string]$_.data.what -ceq 'job_replace_forced' })
Check ($jjForced.Count -eq 1 -and [string]$jjForced[0].data.file -ceq 'job.json' -and [string]$jjForced[0].data.kept -like 'jobs/.kept/working.forced-over-*' -and [string]$jjForced[0].data.sha256 -match '^[0-9a-f]{64}$') "(10) the one forced replace that kept a version is journalled (config.changed, what job_replace_forced, the file, where the displaced version was kept, the SHA-256 of the new one); the refused one and the one with nothing to keep are not"

# =====================================================================================================================
# Clean up, and the verdict
# =====================================================================================================================
Remove-Item -LiteralPath $simDir -Recurse -Force -ErrorAction SilentlyContinue
"checks: $total"
"failures: $fails"
if ($fails -gt 0) { exit 1 }
