# Offline golden test of the vendor UDP frames (head-backend design step S1, docs/HEAD-BACKEND.md section 9.2).
#
# WHAT IT CHECKS. Every datagram this server sends to the two vendor boards (and, in the stop scenarios, every non-query command it
# sends to the ZMC), in the order sent, for these scenarios: Reset; homing with the head init; a Z move down and up; an R rotation;
# a vacuum valve on and off; all valves on and off; a blow pair; a purge; the camera lamps (upper and lower, on and off); Invoke-Stop
# in both orders (boards_first and zmc_first); Stop-HomingSearch; the second stop door (the door's own frames, then the main thread
# carrying that STOP out); the software stop; the real board senders over fake sockets; and the cycle's 22 head datagrams
# (docs/CYCLE.md, the four-part air run that scripts/test_cycle_guards.ps1 pins). Each frame is one line of the capture,
#
#     <scenario> <board> <payload>          board is head, gantry or zmc; plain ASCII; LF line ends; times are not recorded
#
# and the whole run is replayed TWICE: once with $script:headBackend undefined and once with $script:headBackend = 'vendor-udp'.
# The two captures must be identical to each other AND to scripts/golden/vendor-udp-frames.txt. Nothing in this step makes the
# backend matter: the variable is set correctly now, so that step S3 (which adds the Send-Head-Udp guard, $stopSync.headBackend and the
# door's backend branch) is held to the same bytes. S3 ALSO adds a THIRD replay, with headplc.ps1 loaded at script scope and the
# backend still 'vendor-udp'; this file has a marker for it ($modes below).
# S3b (docs/HEAD-BACKEND.md section 9.2): the third replay is written as the step brief states it, with headplc.ps1 loaded and the
# backend set to 'plc-sim', then to 'refused'. Under each, the server's own Send-Head-Udp guard runs (through the stand-in below), and
# no vendor head frame may be recorded. The vendor-udp replay with headplc.ps1 loaded is not added in S3b. The two replays above are unchanged. The 16 test scripts that define a Send-Head-Udp
# stand-in of their own are not edited, and this one is the 17th definer.
# [Combined review fix, report item r1-39 (2026-11-05): the sentence "is not added in S3b" stays true of S3b and was never made good. webui-server.ps1 dot-sources headplc.ps1 whenever it exists,
# so the default vendor-udp server always has its functions and its load-time $script: state, and no replay ran that way. It is now the THIRD vendor replay, label 'vendor-udp+headplc':
# headplc.ps1 is loaded at script scope, the backend variables are the server's own top-level defaults (read from webui-server.ps1 by its syntax tree, which is what the server holds
# when there is no head-backend.json), the scenarios run with every assertion on, the cycle runs in phase 2 under it too, and the capture must equal the other two and the SAME golden. A
# static check also fails if a function that headplc.ps1 defines has the name of a server function or of one of this file's own stand-ins (a later definition would silently win).]
#
# -Reference (r1-39): the golden is bootstrapped from the tree of commit 9a657ae, the last commit before step S1, and not from the tip, because a capture of the tip taken by the tip's
# own test checks the tip against itself. -Reference says the tree given by -Root is such a checkout: it has no headplc.ps1 and no guard, so the replays that need them are skipped
# (an "info:" line says so) and -WriteGolden is allowed. Without -Reference a missing headplc.ps1 is a FAIL. scripts/golden/README.md has the commands.
#
# HOW IT RUNS. Nothing is sent and no socket, listener, runspace or controller exists: the server's own functions are loaded by AST
# extraction of webui-server.ps1 as it is when the test runs (scripts/lib/load_server.ps1, as the other tests do), the real route
# bodies are run in process, the two board senders and the ZMC call are recorders, and the clock is a model clock that Start-Sleep
# advances (a stand-in that did nothing would never end a wait that loops on Get-MonoMs). Phase 1 runs every scenario but the cycle
# on those stand-ins, with webui-server.ps1's functions only. Phase 2 loads every function of both files again, adds
# scripts/sim/machine_sim.ps1 (which compiles a C# model, once) and runs the cycle once per mode. The real Test-StopRequested runs at
# every wait of phase 1, so the lease points of the main-gap measurement (docs/SAFETY-RESIDUALS.md, 2026-11-03) are exercised, and
# when the server has that measurement's state ($mainGap) it is loaded, so those calls record for real: the frames must not change.
#
#   pwsh -NoProfile -File scripts/test_vendor_udp_golden.ps1
#   (on the machine PC: powershell.exe -NoProfile -File scripts\test_vendor_udp_golden.ps1 - it opens no socket and contacts no address)
#   Options, none of which the runner passes: -Culture (default fa-IR, the machine PC's own language, as the other offline tests run
#   under it: a frame must not depend on the language; -Culture '' leaves the host's own), -WriteGolden (writes
#   scripts/golden/vendor-udp-frames.txt from the capture, only when the two modes agree and nothing failed; for a deliberate
#   change, after reading the difference).
#   [Regression review rank 32 (vendor-06, docs/SAFETY-RESIDUALS.md, 2026-11-06, "regression review fixes: tests"): -WriteGolden while the golden is MISSING now needs -Reference
#   (Get-WriteGoldenRefusal): the first golden is a capture of the tree of commit 9a657ae, not of the tip. The file's first line names that commit, and the test fails a golden that lacks it.]
#
# BOOTSTRAP RULE. No PowerShell was available where this was written, so the golden file could not be captured then. While
# scripts/golden/vendor-udp-frames.txt is MISSING this prints the capture between the two lines GOLDEN-BEGIN and GOLDEN-END, each
# capture line prefixed "G| " (the runner indents every line of a test by four spaces, so the prefix is what marks them), and prints
# ONE FAIL line saying the golden is missing (the block is withheld, with a line saying so, when the run already has other failures: a capture
# from such a run is not what the server sends). [Regression review rank 32: the block is for READING and for comparing with a capture of
# commit 9a657ae, not for committing: the committed file is the one -Reference -WriteGolden writes from a checkout of 9a657ae (scripts/golden/README.md). A capture of the tip made by
# the tip's own test checks the tip against itself and stays green after a changed vendor frame.]
# Read the lines against the scenarios above: the first run is the first time anyone sees them. When the file
# is present, a mismatch prints the first difference, the scenarios whose frame counts differ, and the lines around it. A golden is
# regenerated only on purpose (scripts/golden/README.md), never to make this test green without understanding the difference.
#
# WHAT IT DOES NOT PROVE. That the boards received or understood anything (they acknowledge nothing; a frame here is a line of a
# list); that the real network, the real clock or the real ZMC behave as the stand-ins do (the ZMC stand-in answers a fixed idle,
# linked, stopped machine); that the homing search moves correctly (Invoke-GantryHome is a stub that succeeds: scripts/test_homing_sim.ps1
# is that test); anything about Windows PowerShell 5.1 (this is written to run on both 5.1 and 7, and has not been run on either by its
# author); or the timing of anything (the golden has no times).
#
# WARNING None of this is a safety function. A green run proves only that the server sends the frames this file lists, in this order,
# against recorders. The standing residuals are unchanged: the E-stop is single-channel and needs a person, and it is the only stop
# known to reach all three controllers; there is no external device monitoring (EDM) and no guard interlock; no controller or drive
# enforces a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is undetected; the vendor boards
# acknowledge nothing, so a Z height is a belief; the head leg of a software stop reaches no device today (the vendor head board
# burned on 2026-10-29, and the head PLC is not fitted); and the effect of 106r on a Z lift is unproven.
param([string]$Root = (Join-Path $PSScriptRoot '..'), [switch]$WriteGolden, [string]$Culture = 'fa-IR', [switch]$Reference)
$ErrorActionPreference = 'Stop'
if ($Culture -ne '') {
    [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($Culture)
    [System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo($Culture)
}
$GoldenRel = 'scripts/golden/vendor-udp-frames.txt'
$GoldenPath = Join-Path $PSScriptRoot 'golden/vendor-udp-frames.txt'
# Regression review rank 32 (vendor-06): where the golden comes from. The first line of the file says it, and a golden without that line is a failure.
$BaselineCommit = '9a657ae'
$BaselineLine = '# baseline: commit ' + $BaselineCommit + ', the last commit before step S1 of docs/HEAD-BACKEND.md: this file is a capture of that tree, not of the tip (scripts/golden/README.md)'
$script:fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { 'PASS ' + $what } else { 'FAIL ' + $what; $script:fails++ }
}

# ---------------------------------------------------------------------------------------------------------------------
# Parse the server: the route bodies, the nested helpers the routes call, and the second stop door's functions.
# ---------------------------------------------------------------------------------------------------------------------
. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource -Root $Root
$IfAst = [System.Management.Automation.Language.IfStatementAst]
$FnAst = [System.Management.Automation.Language.FunctionDefinitionAst]
$AsAst = [System.Management.Automation.Language.AssignmentStatementAst]
# The server's one Stopwatch in a wait is replaced by the model clock's watch, in the function text and in the route bodies.
$sw0 = '[System.Diagnostics.Stopwatch]::StartNew()'

# The body of one route: the text of the if-block of `$urlPath -eq "<path>"`, without its braces.
function Get-Body([string]$path) {
    $hit = $null
    foreach ($st in $srv.server.top) {
        $found = $st.FindAll({ param($n) $n -is $IfAst -and $n.Clauses[0].Item1.Extent.Text -eq ('$urlPath -eq "' + $path + '"') }, $true)
        foreach ($f in $found) { if ($null -eq $hit) { $hit = $f } }
        if ($null -ne $hit) { break }
    }
    if ($null -eq $hit) { throw ('route ' + $path + ' not found in webui-server.ps1') }
    $t = $hit.Clauses[0].Item2.Extent.Text
    return $t.Substring(1, $t.Length - 2).Replace($sw0, '(New-SimWatch)')
}

$bodies = @{}
$parseProblem = ''
try {
    foreach ($p in @('/api/datum/reset', '/api/datum/home', '/api/head/z', '/api/head/r', '/api/head/valve', '/api/head/all-valves', '/api/head/purge', '/api/camera/light')) {
        $bodies[$p] = Get-Body $p
    }
} catch { $parseProblem = ($_.Exception.Message -replace '\s+', ' ') }
$loopNames = @('Send-Refusal', 'Test-Armed', 'Test-HeadReachable', 'Test-GantryReady')
$loopFns = @()
foreach ($st in $srv.server.top) { foreach ($f in @($st.FindAll({ param($n) $n -is $FnAst -and $loopNames -contains $n.Name }, $true))) { $loopFns += $f } }
$workerAssign = @($srv.server.top | Where-Object { $_ -is $AsAst -and $_.Left.VariablePath -and $_.Left.VariablePath.UserPath -eq 'stopSentinelWorker' })
$doorFns = @()
if ($workerAssign.Count -eq 1) { $doorFns = @($workerAssign[0].FindAll({ param($n) $n -is $FnAst }, $true)) }
$doorNames = @($doorFns | ForEach-Object { $_.Name })
# The worker's $s is the stop state; here it is the test's $script:stopSync. EVERY nested function is taken, not a fixed list: step S3
# adds Add-SentinelNotApplicable, which a fixed list would leave out.
$doorText = [regex]::Replace((($doorFns | ForEach-Object { $_.Extent.Text }) -join "`n`n"), '\$s(?![A-Za-z0-9_])', '$$script:stopSync')
$hasMainGap = (@($srv.server.top | Where-Object { $_ -is $AsAst -and $_.Left.VariablePath -and $_.Left.VariablePath.UserPath -eq 'mainGap' }).Count -eq 1)
Check ($srv.server.errors.Count -eq 0 -and $srv.cycle.errors.Count -eq 0 -and $parseProblem -eq '' -and $bodies.Count -eq 8 -and $loopFns.Count -eq 4 -and $doorFns.Count -ge 4 -and $doorNames -contains 'Invoke-SentinelDoor') ('found the server''s 8 routes, its 4 nested route helpers and the door''s ' + $doorFns.Count + ' functions' + $(if ($parseProblem -ne '') { ' (' + $parseProblem + ')' } else { '' }))
if ($script:fails -gt 0) { 'failures: ' + $script:fails; exit 1 }

# ---------------------------------------------------------------------------------------------------------------------
# Phase 1: the server's functions, then the stand-ins (defined after, so they win).
# ---------------------------------------------------------------------------------------------------------------------
# Board addresses that are not on any network (TEST-NET-1) and the ZMC's loopback: nothing is ever contacted.
$HeadIp = '192.0.2.2'; $GantryIp = '192.0.2.1'; $ZmcIp = '127.0.0.1'; $Port = 8080; $headPort = 2000
$controllerConnected = $true; $zmcHandle = [IntPtr]1
$serverNames = @(Get-ServerFunctionNames $srv 'server')
. ([scriptblock]::Create((Get-ServerFunctionText $srv $serverNames).Replace($sw0, '(New-SimWatch)')))
. ([scriptblock]::Create((($loopFns | ForEach-Object { $_.Extent.Text }) -join "`n`n")))
. ([scriptblock]::Create($doorText))
# The REAL board senders, under other names, for the one scenario that runs them over fake sockets.
$realSenders = (Get-ServerFunctionText $srv @('Send-Head-Udp', 'Send-Gantry-Udp')).Replace('function Send-Head-Udp', 'function Invoke-RealHeadSend').Replace('function Send-Gantry-Udp', 'function Invoke-RealGantrySend')
. ([scriptblock]::Create($realSenders))

# The values of the server's own top-level assignments, evaluated afresh in a scope of their own, as a hashtable by name
# (the pattern of scripts/sim/machine_sim.ps1, Get-SimServerValues).
function Get-GoldenValues([string[]]$names) {
    $text = Get-ServerAssignText $srv $names
    $pick = '@{ ' + ((@($names) | ForEach-Object { "'" + $_ + "' = `$" + $_ }) -join '; ') + ' }'
    return (& ([scriptblock]::Create($text + "`n" + $pick)))
}

$script:now = 0.0
$script:guardReplay = $false
$script:guardReturns = New-Object System.Collections.ArrayList
$script:scn = ''
$script:recordZmc = $false
$script:rec = New-Object System.Collections.ArrayList
$script:refusals = New-Object System.Collections.ArrayList
$script:kinds = New-Object System.Collections.ArrayList
$script:headReplies = New-Object System.Collections.Queue
$script:udpEndpoints = New-Object System.Collections.ArrayList

function Add-Frame([string]$board, [string]$payload) { [void]$script:rec.Add($script:scn + ' ' + $board + ' ' + $payload) }
function Get-MonoMs { return [double]$script:now }
function New-SimWatch {
    $w = [pscustomobject]@{ t0 = [double]$script:now }
    $w | Add-Member -MemberType ScriptProperty -Name ElapsedMilliseconds -Value { [long]([double]$script:now - $this.t0) }
    $w | Add-Member -MemberType ScriptProperty -Name Elapsed -Value { [TimeSpan]::FromMilliseconds([double]$script:now - $this.t0) }
    return $w
}
function Start-Sleep {
    param([int]$Milliseconds = 0, [int]$Seconds = 0)
    $script:now += [double]$Milliseconds + 1000.0 * [double]$Seconds
}
function Send-Head-Udp([string]$cmd) {
    # S3b: in the plc replays the server's real Send-Head-Udp runs (Invoke-RealHeadSend), so its guard is what is tested.
    if ($script:guardReplay) { $gr = [bool](Invoke-RealHeadSend $cmd); [void]$script:guardReturns.Add($gr); return $gr }
    $script:now += 0.05
    Add-Frame 'head' $cmd
    # The head board answers its reset with one zN per fitted nozzle, then P.
    if ($cmd -ceq '101w') {
        for ($n = 1; $n -le $headCfg.nozzle_count; $n++) { $script:headReplies.Enqueue('z' + $n) }
        $script:headReplies.Enqueue('P')
    }
    return $true
}
function Send-Gantry-Udp([string]$cmd) {
    $script:now += 0.05
    Add-Frame 'gantry' $cmd
    return $true
}
# The ZMC: a machine that is linked, idle and stopped. Only the stop scenarios record it (queries never are).
function Zmc-Exec([string]$c) {
    $script:now += 1.0
    $script:zmcLastRc = 0
    if ($script:recordZmc -and $c -cnotmatch '^\?') { Add-Frame 'zmc' $c }
    if ($c -ceq '?LINK_AXIS(2)') { return '1' }
    if ($c -ceq '?*task') { return 'Task:0 Stopped' }
    if ($c -cmatch '^\?UNITS\(\d\)$') { return '1' }
    if ($c -cmatch '^\?IDLE\(\d\)$') { return '-1' }
    if ($c -cmatch '^\?(DPOS|MPOS|AXISSTATUS)\(\d\)$') { return '0' }
    if ($c -cmatch '^\?IN\(\d+\)$') { return '0' }
    return ''
}
function Read-HeadReport([long]$sinceSeq = -1) {
    if ($script:headReplies.Count -gt 0) { return $script:headReplies.Dequeue() }
    return $null
}
function Get-BoardRxProblem { return '' }
function Get-HeadBoardProblem { return '' }
function Get-BoardPortProblem([string]$ip) { return '' }
function Take-OneCompletedRequest { return $false }
function Write-Journal([string]$kind, [string]$msg = '', $data = $null, [string]$subj = '') { [void]$script:kinds.Add($kind) }
function Add-JournalCount([string]$item, [string]$metric, [double]$n = 1) { }
function Send-Json($obj) { }
function Send-Refusal([string]$m, [string]$c = '') { [void]$script:refusals.Add($m) }
function Sync-Hardware-State { }
function Test-EncoderLimits { return $true }
function Save-MachineState { return $false }
function Get-ZLogStamp { return $null }
function Add-ZLogCommand { }
function Write-TickFault($err, [string]$where) { }
function Get-NozzleTravelProblem([double]$moveMm) { return '' }
# The homing search itself is scripts/test_homing_sim.ps1's business. Here it succeeds at once, so the route goes on to the datum and
# the stop position; the board frames of Reset and of homing come from the head init alone.
function Invoke-GantryHome([object[]]$axes) {
    return @{ err = ''; x = @{ edge = 0.0; past_mm = 0.0 }; y = @{ edge = 0.0; past_mm = 0.0 }; ms_per_read = 1.0 }
}

# The server's configuration and state, afresh for every scenario (a scenario must not inherit another's edits).
$cfgNames = @('cal', 'gantryCfg', 'homingCfg', 'headCfg', 'motionCfg', 'motionLevels', 'motionLimits', 'axisAlarmMask', 'nozzleLetters', 'zTimingCfg', 'script:boardInit', 'script:boardInitGraceMs', 'script:gantrySilentMs')
$plainCfgNames = @('cal', 'gantryCfg', 'homingCfg', 'headCfg', 'motionCfg', 'motionLevels', 'motionLimits', 'axisAlarmMask', 'nozzleLetters', 'zTimingCfg')

# The main-gap measurement's state (webui-server.ps1 top level), when the server has it, so that its lease-point calls record for real.
function Initialize-MainGap {
    if (-not $script:hasMainGap) { return }
    $script:mainGap = (Get-GoldenValues @('mainGap'))['mainGap']
}

function Reset-Golden([string]$name) {
    $script:scn = $name
    $script:now = 1000.0
    $script:recordZmc = $false
    $script:refusals.Clear()
    $script:kinds.Clear()
    $script:headReplies.Clear()
    $script:udpEndpoints.Clear()
    $v = Get-GoldenValues $cfgNames
    foreach ($k in $plainCfgNames) { Set-Variable -Name $k -Value $v[$k] -Scope Script }
    $script:homingCfg.method = 'switch'
    $script:homingCfg.x_input_confirmed = $true
    $script:homingCfg.y1_input_confirmed = $true
    $script:homingCfg.x_home_active_level = 0
    $script:homingCfg.y1_home_active_level = 0
    $script:gantryCfg.y2_direction_verified = $true
    $script:controllerConnected = $true
    $script:zmcHandle = [IntPtr]1
    $script:stopOrder = 'boards_first'
    $script:feederSync = [hashtable]::Synchronized(@{})
    $script:feederSync.queue = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    $script:feederSync.halt = $false
    $script:feederSync.restAt = [hashtable]::Synchronized(@{})
    $script:feederSync.sendErrors = [hashtable]::Synchronized(@{})
    $script:feederSync.gantryPort = 1000
    $script:feederSync.gantryIp = $GantryIp
    # The blow table is made BEFORE the stop state: the stop state holds this very object, and the door reads it through there.
    $script:blowOpen = [hashtable]::Synchronized(@{})
    $script:monoClock = New-SimWatch
    $script:stopSync = (Get-GoldenValues @('stopSync'))['stopSync']
    # What step S3's statement after the stop state's assignment does; nothing reads it before S3.
    if ($null -ne $script:headBackend) { $script:stopSync.headBackend = $script:headBackend }
    $script:machineState = (Get-GoldenValues @('machineState'))['machineState']
    for ($i = 1; $i -le $script:headCfg.nozzle_count; $i++) {
        $script:machineState.valves['v_' + $i] = $false
        $script:machineState.valves['b_' + $i] = $false
        $script:machineState.rotations['r_' + $i] = 0.0
        $script:machineState.r_steps['r_' + $i] = 0
        $script:machineState.z_heights['z_' + $i] = 0
    }
    $script:machineState.armed = $true
    $script:machineState.armed_by = 'golden test'
    $script:machineState.gantry_enabled = $true
    $script:machineState.datum_set = $true
    $script:machineState.datum_source = 'switch_home'
    $script:machineState.y2_locked = $true
    $script:machineState.z_homed = $true
    $script:preStop = $null
    $script:lastStop = $null
    $script:gantryTarget = $null
    $script:gantryLastOutcome = $null
    $script:gantryOffTarget = $null
    $script:axisWriteRefusal = $null
    $script:zmcCallTimeoutMs = $null
    $script:busyWhat = $null
    $script:readyRest = $null
    $script:pendingCtx = $null
    $script:boardRx = $null
    $script:armGantryMsg = ''
    $script:headUdp = $null
    $script:gantryUdp = $null
    $script:headUdpError = ''
    $script:gantryUdpError = ''
    $script:journalRelinkSent = @()
    $script:journalReq = [long]$script:journalReq + 1
    $script:journalRoute = ''
    $script:journalStopReq = [long]-1
    Initialize-MainGap
}

# One route as the request loop runs it: its body inside a foreach, so that its `continue` ends it. Output is swallowed. The reset
# route hands over to the homing route by setting $urlPath (what the one-button Reset does), so that is followed in the same scope.
function Invoke-Route([string]$path, [hashtable]$query) {
    $request = [pscustomobject]@{ QueryString = $query; Headers = @{}; HttpMethod = 'POST' }
    $method = 'POST'
    $resetArmedHere = $false
    $urlPath = $path
    $null = @(foreach ($once in 1) { . ([scriptblock]::Create($bodies[$path])) })
    if ($path -ceq '/api/datum/reset' -and $urlPath -ceq '/api/datum/home') {
        $null = @(foreach ($once in 1) { . ([scriptblock]::Create($bodies['/api/datum/home'])) })
    }
}

# A fake UDP socket for the real senders: it records what the real function hands it and where to.
function New-FakeUdp([string]$board) {
    $o = New-Object psobject
    Add-Member -InputObject $o -MemberType NoteProperty -Name Board -Value $board
    Add-Member -InputObject $o -MemberType ScriptMethod -Name Send -Value {
        param($bytes, $len, $ep)
        Add-Frame $this.Board ([System.Text.Encoding]::ASCII.GetString($bytes, 0, [int]$len))
        [void]$script:udpEndpoints.Add($this.Board + ' ' + $ep.Address.ToString() + ':' + $ep.Port)
        return [int]$len
    }
    Add-Member -InputObject $o -MemberType ScriptMethod -Name Close -Value { }
    return $o
}
# The real Send-Head-Udp and Send-Gantry-Udp bodies, over fake sockets: where S3's guard line lands, which the recorders above never run.
function Test-RealSenders {
    $fakeHead = New-FakeUdp 'head'
    $fakeGantry = New-FakeUdp 'gantry'
    $script:headUdp = $fakeHead
    $script:gantryUdp = $fakeGantry
    $a = Invoke-RealHeadSend '001q'
    $b = Invoke-RealGantrySend '10190q'
    $headKept = [object]::ReferenceEquals($script:headUdp, $fakeHead)
    $gantryKept = [object]::ReferenceEquals($script:gantryUdp, $fakeGantry)
    $ends = ($script:udpEndpoints.ToArray()) -join ' | '
    $script:headUdp = $null
    $script:gantryUdp = $null
    if (-not ($a -is [bool] -and $a -and $b -is [bool] -and $b)) { throw 'a real board sender did not answer exactly $true' }
    if (-not ($headKept -and $gantryKept)) { throw 'a real board sender dropped its socket, so it took its failure path' }
    if ($ends -cne 'head 192.0.2.2:2000 | gantry 192.0.2.1:1000') { throw ('the real senders went to ' + $ends + ', not to head 192.0.2.2:2000 and gantry 192.0.2.1:1000') }
}

# The load of the stop scenarios: feeders 7, 41 and 7 queued (7 once) and the blow pair of nozzle 3 open. ONE blow pair, because several
# keys of a synchronized hashtable come out in bucket order.
$stopLoad = {
    foreach ($fd in 7, 41, 7) { [void]$script:feederSync.queue.Add(@{ feeder = $fd; due = 0 }) }
    $script:blowOpen[3] = $true
}

$scenarios = @(
    @{ n = 'reset'; stop = $false; act = { $script:machineState.armed = $false; $script:machineState.gantry_enabled = $false; Invoke-Route '/api/datum/reset' @{} } },
    @{ n = 'homing'; stop = $false; act = { Invoke-Route '/api/datum/home' @{} } },
    @{ n = 'z-down'; stop = $false; act = { Invoke-Route '/api/head/z' @{ nozzle = '1'; steps = '100' } } },
    @{ n = 'z-up'; stop = $false; act = { $script:machineState.z_heights['z_1'] = 100; Invoke-Route '/api/head/z' @{ nozzle = '1'; steps = '-100' } } },
    @{ n = 'r'; stop = $false; act = { Invoke-Route '/api/head/r' @{ nozzle = '2'; steps = '10' } } },
    @{ n = 'valve-on'; stop = $false; act = { Invoke-Route '/api/head/valve' @{ nozzle = '5'; type = 'vacuum'; state = '1' } } },
    @{ n = 'valve-off'; stop = $false; act = { Invoke-Route '/api/head/valve' @{ nozzle = '5'; type = 'vacuum'; state = '0' } } },
    @{ n = 'all-valves-on'; stop = $false; act = { Invoke-Route '/api/head/all-valves' @{ action = 'vacuum_on' } } },
    @{ n = 'all-valves-off'; stop = $false; act = { Invoke-Route '/api/head/all-valves' @{ action = 'vacuum_off' } } },
    @{ n = 'blow'; stop = $false; act = { $null = Start-BlowPair 3; $null = End-BlowPair 3 } },
    @{ n = 'purge'; stop = $false; act = { Invoke-Route '/api/head/purge' @{ nozzle = '4' } } },
    @{ n = 'lamp-upper-on'; stop = $false; act = { Invoke-Route '/api/camera/light' @{ cam = 'upper'; state = '1' } } },
    @{ n = 'lamp-upper-off'; stop = $false; act = { Invoke-Route '/api/camera/light' @{ cam = 'upper'; state = '0' } } },
    @{ n = 'lamp-lower-on'; stop = $false; act = { Invoke-Route '/api/camera/light' @{ cam = 'lower'; state = '1' } } },
    @{ n = 'lamp-lower-off'; stop = $false; act = { Invoke-Route '/api/camera/light' @{ cam = 'lower'; state = '0' } } },
    @{ n = 'stop-boards-first'; stop = $true; act = { & $stopLoad; $script:recordZmc = $true; Invoke-Stop 'golden stop' 'golden' } },
    @{ n = 'stop-zmc-first'; stop = $true; act = { & $stopLoad; $script:stopOrder = 'zmc_first'; $script:recordZmc = $true; Invoke-Stop 'golden stop' 'golden' } },
    @{ n = 'stop-homing-search'; stop = $true; act = { & $stopLoad; $script:recordZmc = $true; Stop-HomingSearch; $script:preStop = $null } },
    @{ n = 'door'; stop = $true; act = { & $stopLoad; Invoke-SentinelDoor 'golden test'; $script:scn = 'door-carryout'; $script:recordZmc = $true; $null = Invoke-SentinelStopIfRequested } },
    @{ n = 'software-stop'; stop = $true; act = { $script:recordZmc = $true; Invoke-SoftwareStop } },
    @{ n = 'sender-socket'; stop = $false; act = { Test-RealSenders } }
)

# One scenario in its own try/catch: a harness error is a FAIL line naming the scenario, and the other scenarios still run. A
# scenario that was refused, recorded nothing, or (when it is not a stop) entered a safe state would put a refusal path or a stop into
# the capture, so each of those is a FAIL too.
function Invoke-Scenario($sc, [string]$mode, [switch]$Guard) {
    $before = 0
    $err = $null
    $orig = [Console]::Out
    $con = New-Object System.IO.StringWriter
    try {
        $null = Reset-Golden $sc.n
        $before = $script:rec.Count
        [Console]::SetOut($con)
        try { $null = @(& $sc.act) } finally { [Console]::SetOut($orig) }
    } catch { $err = ($_.Exception.Message -replace '\s+', ' ') }
    # S3b: the plc replays assert nothing about the scenarios (a refused head command is the guard working); they only record.
    if ($Guard) { return }
    if ($null -ne $err) {
        'FAIL scenario ' + $sc.n + ' (' + $mode + ') threw: ' + $err
        $script:fails++
        return
    }
    $safe = @($script:kinds | Where-Object { $_ -ceq 'safe_state' }).Count
    if ($script:rec.Count -eq $before) { 'FAIL scenario ' + $sc.n + ' (' + $mode + '): no frame was recorded'; $script:fails++ }
    if ($script:refusals.Count -gt 0) { 'FAIL scenario ' + $sc.n + ' (' + $mode + ') was refused: ' + ($script:refusals.ToArray() -join ' | '); $script:fails++ }
    if ((-not $sc.stop) -and $safe -gt 0) { 'FAIL scenario ' + $sc.n + ' (' + $mode + '): a safe state was entered, so a stop would be in the capture'; $script:fails++ }
}

# The replays. S3 adds the third here: headplc.ps1 dot-sourced at SCRIPT scope (not inside a scriptblock), the backend still 'vendor-udp'.
$modes = @(
    @{ label = 'unset'; apply = { Remove-Variable -Name headBackend -Scope Script -ErrorAction SilentlyContinue } },
    @{ label = 'vendor-udp'; apply = { $script:headBackend = 'vendor-udp' } }
)
$capture = @{}
foreach ($m in $modes) {
    & $m.apply
    $script:rec = New-Object System.Collections.ArrayList
    foreach ($sc in $scenarios) { Invoke-Scenario $sc $m.label }
    $capture[$m.label] = $script:rec
}

# S3b (docs/HEAD-BACKEND.md section 9.2): the third replay. headplc.ps1 is loaded at script scope, and the backend is set to plc-sim, then to
# refused. The scenarios run with their assertions off (Invoke-Scenario -Guard): refusals and errors are the guard working. What is checked
# is the capture: no vendor head frame may be recorded under either PLC backend, and the gantry frames are still there, so the replay ran.
# The golden file is neither read nor written by this block. Phase 2 below applies its own modes again.
$headplcFile = Join-Path $Root 'headplc.ps1'
$headplcLabel = 'vendor-udp+headplc'
$headplcPresent = (Test-Path -LiteralPath $headplcFile)
if ($Reference) {
    'info: -Reference: this tree is read as a checkout from before step S3 (no headplc.ps1, no guard), so the replays that need headplc.ps1 are skipped; such a tree is only used to bootstrap the golden (scripts/golden/README.md)'
} else {
    Check $headplcPresent 'headplc.ps1 is in the tree: webui-server.ps1 dot-sources it whenever it exists, so the shipped server always has it and the replays below load it'
    if ($headplcPresent) { . $headplcFile }
}

# Combined review fix (r1-39): a function name is defined by headplc.ps1 and also by the server or by this file's stand-ins. In the shipped process headplc.ps1 is loaded first
# and the server's definitions win; here the load order is the other way round, so the replay below is faithful only while no name is defined in both.
function Get-NameCollisions($a, $b) {
    $seen = @{}
    foreach ($n in @($a)) { $seen[([string]$n).ToLowerInvariant()] = $true }
    $out = @()
    foreach ($n in @($b)) { if ($seen.ContainsKey(([string]$n).ToLowerInvariant())) { $out += [string]$n } }
    return @($out)
}
function Get-FileFunctionNames([string]$path) {
    $tk = $null
    $er = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tk, [ref]$er)
    return @($ast.FindAll({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false) | ForEach-Object { $_.Name })
}
Check ((@(Get-NameCollisions @('Send-Head-Udp', 'X-Only') @('send-head-udp', 'Y')).Count -eq 1) -and (@(Get-NameCollisions @('A') @('B')).Count -eq 0)) 'the name-collision test is case-insensitive, as PowerShell is, and finds nothing between disjoint lists'
if ($headplcPresent -and (-not $Reference)) {
    $plcNames = @(Get-FileFunctionNames $headplcFile)
    $srvNames = @(Get-ServerFunctionNames $srv 'server') + @(Get-ServerFunctionNames $srv 'cycle')
    $ownNames = @(Get-FileFunctionNames $PSCommandPath)
    $c1 = @(Get-NameCollisions $plcNames $srvNames)
    $c2 = @(Get-NameCollisions $plcNames $ownNames)
    Check (($plcNames.Count -gt 100) -and ($c1.Count -eq 0)) ('headplc.ps1 defines ' + $plcNames.Count + ' functions and none has the name of a function of webui-server.ps1 or cycle.ps1' + $(if ($c1.Count -gt 0) { ' (collisions: ' + ($c1 -join ', ') + ')' } else { '' }))
    Check ($c2.Count -eq 0) ('... and none has the name of one of this file''s own functions or stand-ins' + $(if ($c2.Count -gt 0) { ' (collisions: ' + ($c2 -join ', ') + ')' } else { '' }))
}

# The third vendor replay (r1-39): the backend variables as the server holds them when there is no head-backend.json (webui-server.ps1, the first top-level assignments of
# $script:headBackend, headBackendWhy and headBackendPre), read from the server's syntax tree; headplc.ps1 is already loaded above, at script scope.
function Set-ServerDefaultBackend {
    $v = Get-GoldenValues @('script:headBackend', 'script:headBackendWhy', 'script:headBackendPre')
    $script:headBackend = $v['script:headBackend']
    $script:headBackendWhy = $v['script:headBackendWhy']
    $script:headBackendPre = $v['script:headBackendPre']
}
$headplcMode = @{ label = $headplcLabel; apply = { Set-ServerDefaultBackend } }
if ($headplcPresent -and (-not $Reference)) {
    & $headplcMode.apply
    Check (([string]$script:headBackend -ceq 'vendor-udp') -and ([string]$script:headBackendWhy -ceq 'no head-backend.json') -and ([string]$script:headBackendPre -ceq '')) ('the server''s own defaults, with no head-backend.json, are headBackend vendor-udp (' + $script:headBackendWhy + ')')
    $script:guardReplay = $false
    $script:rec = New-Object System.Collections.ArrayList
    foreach ($sc in $scenarios) { Invoke-Scenario $sc $headplcLabel }
    $capture[$headplcLabel] = $script:rec
}
$plcCapture = @{}
$plcReturns = @{}
foreach ($plcMode in @('plc-sim', 'refused')) {
    if ($Reference) { break }
    $script:headBackend = $plcMode
    $script:guardReplay = $true
    $script:rec = New-Object System.Collections.ArrayList
    $script:refusals = New-Object System.Collections.ArrayList
    $script:guardReturns = New-Object System.Collections.ArrayList
    foreach ($sc in $scenarios) { Invoke-Scenario $sc $plcMode -Guard }
    $script:guardReplay = $false
    $plcCapture[$plcMode] = @($script:rec)
    $plcReturns[$plcMode] = @($script:guardReturns)
}
foreach ($plcMode in @('plc-sim', 'refused')) {
    if ($Reference) { break }
    $headFrames = @($plcCapture[$plcMode] | Where-Object { $_.Contains(' head ') })
    $gantryFrames = @($plcCapture[$plcMode] | Where-Object { $_.Contains(' gantry ') })
    # The recorder above is the stand-in's vendor branch, which the guard replay never reaches, so "no head frame" alone cannot fail
    # when the guard is missing. The return values are what the server's real Send-Head-Udp gave: each head send must be refused.
    $headSends = @($plcReturns[$plcMode])
    $accepted = @($headSends | Where-Object { $_ })
    Check ($headFrames.Count -eq 0) ('the replay with headBackend ' + $plcMode + ' records no vendor head frame (found ' + $headFrames.Count + ')')
    Check (($headSends.Count -gt 0) -and ($accepted.Count -eq 0)) ('the replay with headBackend ' + $plcMode + ' sends ' + $headSends.Count + ' head frame(s) through the real Send-Head-Udp, and the guard refused every one (accepted ' + $accepted.Count + ')')
    Check ($gantryFrames.Count -gt 0) ('the replay with headBackend ' + $plcMode + ' still records gantry frames, so it ran (found ' + $gantryFrames.Count + ')')
}

# ---------------------------------------------------------------------------------------------------------------------
# Phase 2: the cycle on the machine model (scripts/test_cycle_guards.ps1, section 2). Every real function of both files again, so no
# phase 1 stand-in of a server function survives; machine_sim.ps1 then replaces the I/O functions with its own.
# ---------------------------------------------------------------------------------------------------------------------
$simDir = Join-Path ([System.IO.Path]::GetTempPath()) ('vendorgolden-' + [guid]::NewGuid().ToString('N'))
try {
    . ([scriptblock]::Create((Get-ServerFunctionText $srv)))
    New-Item -ItemType Directory -Path $simDir | Out-Null
    . (Join-Path $PSScriptRoot 'sim/machine_sim.ps1')
    $phase2Modes = @($modes)
    if ($capture.ContainsKey($headplcLabel)) { $phase2Modes += $headplcMode }
    foreach ($m in $phase2Modes) {
        & $m.apply
        $script:scn = 'cycle'
        try {
            Initialize-MainGap
            Reset-SimWorld @{ cycleEdit = { param($c) $c.pick_bite_mm.mm = 1.0; $c.place_press_mm.mm = 0.5 } }
            if ($null -ne $script:headBackend) { $script:stopSync.headBackend = $script:headBackend }
            $null = Start-SimRun (New-SimPlan 1 4 4 $false 'air' 'off')
            $null = Wait-SimRunEnd 3000
            $heads = @([MachineSim]::Texts('head', 0, -1) | ForEach-Object { ([string]$_).Substring(5) })
            Check ([string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 4 -and $heads.Count -eq 22) ('cycle (' + $m.label + '): the four-part air run completes with 22 head datagrams')
            foreach ($h in $heads) { [void]$capture[$m.label].Add('cycle head ' + $h) }
        } catch {
            'FAIL scenario cycle (' + $m.label + ') threw: ' + ($_.Exception.Message -replace '\s+', ' ')
            $script:fails++
        }
    }
} catch {
    'FAIL the cycle phase could not be set up: ' + ($_.Exception.Message -replace '\s+', ' ')
    $script:fails++
} finally {
    Remove-Item -LiteralPath $simDir -Recurse -Force -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------------------------------------------------
# The comparisons and the bootstrap.
# ---------------------------------------------------------------------------------------------------------------------
# The scenario of a capture line: its first token.
function Get-LineScenario([string]$line) {
    $i = $line.IndexOf([char]32)
    if ($i -lt 0) { return $line }
    return $line.Substring(0, $i)
}

# Compares two lists of lines. Prints one PASS line, or one FAIL line with the first difference (its line number, its scenario, both
# lines and both lengths), then the scenarios whose frame counts differ and two lines either side of the difference from both lists.
function Compare-Lines($want, $got, [string]$what) {
    $want = @($want)
    $got = @($got)
    $nw = $want.Count
    $ng = $got.Count
    $n = $nw
    if ($ng -lt $n) { $n = $ng }
    $at = -1
    for ($i = 0; $i -lt $n; $i++) {
        if ([string]$want[$i] -cne [string]$got[$i]) { $at = $i; break }
    }
    if ($at -lt 0 -and $nw -ne $ng) { $at = $n }
    if ($at -lt 0) {
        'PASS vendor golden, ' + $what + ': ' + $nw + ' frames identical (board, payload, order)'
        return
    }
    $w = '<end of list>'
    if ($at -lt $nw) { $w = [string]$want[$at] }
    $g = '<end of list>'
    if ($at -lt $ng) { $g = [string]$got[$at] }
    $scn = ''
    if ($at -lt $nw) { $scn = Get-LineScenario ([string]$want[$at]) } elseif ($at -lt $ng) { $scn = Get-LineScenario ([string]$got[$at]) }
    'FAIL vendor golden, ' + $what + ': first difference at line ' + ($at + 1) + ' (scenario ' + $scn + '): expected ''' + $w + ''', got ''' + $g + ''' (expected ' + $nw + ' lines, got ' + $ng + ')'
    $script:fails++
    $order = New-Object System.Collections.ArrayList
    $cw = @{}
    $cg = @{}
    foreach ($l in $want) {
        $s1 = Get-LineScenario ([string]$l)
        if (-not $cw.ContainsKey($s1)) { $cw[$s1] = 0; [void]$order.Add($s1) }
        $cw[$s1] = [int]$cw[$s1] + 1
    }
    foreach ($l in $got) {
        $s2 = Get-LineScenario ([string]$l)
        if (-not $cg.ContainsKey($s2)) { $cg[$s2] = 0; if (-not $cw.ContainsKey($s2)) { [void]$order.Add($s2) } }
        $cg[$s2] = [int]$cg[$s2] + 1
    }
    foreach ($s3 in $order) {
        $a = 0
        if ($cw.ContainsKey($s3)) { $a = [int]$cw[$s3] }
        $b = 0
        if ($cg.ContainsKey($s3)) { $b = [int]$cg[$s3] }
        if ($a -ne $b) { '  scenario ' + $s3 + ': expected ' + $a + ' frames, got ' + $b }
    }
    $from = $at - 2
    if ($from -lt 0) { $from = 0 }
    for ($i = $from; $i -le $at + 2; $i++) {
        $mark = ' '
        if ($i -eq $at) { $mark = '>' }
        if ($i -lt $nw) { '  ' + $mark + ' expected ' + ($i + 1) + ': ' + [string]$want[$i] }
        if ($i -lt $ng) { '  ' + $mark + '      got ' + ($i + 1) + ': ' + [string]$got[$i] }
    }
}

# The capture between its two marker lines, each line behind "G| ".
function Write-Capture($lines) {
    'GOLDEN-BEGIN'
    foreach ($l in @($lines)) { 'G| ' + [string]$l }
    'GOLDEN-END'
}

# The golden file: how many bytes are above 127, its lines (CRLF taken as LF, empty lines dropped) and its comment lines (those that start with #, kept apart: they are not frames).
# first is the first line of the file, comment or not ('' for an empty file).
function Read-GoldenFile([string]$path) {
    $bytes = [System.IO.File]::ReadAllBytes($path)
    $high = 0
    foreach ($b in $bytes) { if ($b -gt 127) { $high++ } }
    $text = [System.Text.Encoding]::ASCII.GetString($bytes)
    $text = $text.Replace("`r`n", "`n").Replace("`r", "`n")
    $lines = New-Object System.Collections.ArrayList
    $comments = New-Object System.Collections.ArrayList
    $first = ''
    foreach ($p in ($text -split "`n")) {
        if ($p -eq '') { continue }
        if ($first -eq '') { $first = $p }
        if ($p.StartsWith('#')) { [void]$comments.Add($p) } else { [void]$lines.Add($p) }
    }
    return @{ high = $high; lines = $lines; comments = $comments; first = $first }
}

# Regression review rank 32 (vendor-06). Why -WriteGolden is refused when it has no baseline: the first golden is a capture of the tree of commit 9a657ae, and a capture of the tip made by the
# tip's own test is the tip checked against itself. So with the golden MISSING, -WriteGolden needs -Reference (the tree given by -Root is a checkout of the baseline). With a golden present it is
# the deliberate change of the README ("When it may change") and is allowed. Returns the refusal text, or '' when the write may go on. Pure.
function Get-WriteGoldenRefusal([bool]$write, [bool]$reference, [bool]$goldenExists) {
    if (-not $write) { return '' }
    if ($reference) { return '' }
    if ($goldenExists) { return '' }
    return ('FAIL -WriteGolden: nothing was written. The golden is missing, and the first one must be a capture of the tree of commit ' + $BaselineCommit + ' (the last commit before step S1), not of this tree: the tip''s own capture is checked against itself and stays green after a changed vendor frame. Check ' + $BaselineCommit + ' out into a folder and run: pwsh -NoProfile -File scripts/test_vendor_udp_golden.ps1 -Root <that folder> -Reference -WriteGolden (scripts/golden/README.md, "Capture it from ' + $BaselineCommit + ', not from the tip")')
}

# The text of the golden file for a capture: the baseline line first, then (when it was not made from the baseline tree) a line saying so, then the frames. LF line ends. Pure.
function Format-GoldenFile($lines, [bool]$reference) {
    $out = @($BaselineLine)
    if (-not $reference) { $out += '# regenerated from the tip by -WriteGolden, a deliberate change of the vendor frames (scripts/golden/README.md, "When it may change")' }
    $out += @($lines | ForEach-Object { [string]$_ })
    return (($out -join "`n") + "`n")
}

# The two captures must be plain ASCII lines of three parts or more: "<scenario> <board> <payload>".
function Test-CaptureShape($lines, [string]$what) {
    $bad = 0
    $first = ''
    foreach ($l in @($lines)) {
        $s = [string]$l
        $ok = ($s -cmatch '^[a-z0-9-]+ (head|gantry|zmc) \S')
        foreach ($c in $s.ToCharArray()) { if ([int]$c -gt 127 -or [int]$c -lt 32) { $ok = $false } }
        if (-not $ok) { $bad++; if ($first -eq '') { $first = $s } }
    }
    Check ($bad -eq 0) ('the capture of ' + $what + ' is ' + @($lines).Count + ' plain ASCII lines of the form "<scenario> <board> <payload>"' + $(if ($bad -gt 0) { ' (' + $bad + ' are not, the first is: ' + $first + ')' } else { '' }))
}

Test-CaptureShape $capture['unset'] 'the replay with headBackend undefined'
Test-CaptureShape $capture['vendor-udp'] 'the replay with headBackend = vendor-udp'
# The two replays against each other first: a difference there is the backend setting changing a frame, and says so plainly.
Compare-Lines $capture['unset'] $capture['vendor-udp'] 'headBackend vendor-udp against headBackend undefined'
if ($capture.ContainsKey($headplcLabel)) {
    Test-CaptureShape $capture[$headplcLabel] 'the replay with headplc.ps1 loaded and headBackend as the server holds it by default (vendor-udp)'
    Compare-Lines $capture['unset'] $capture[$headplcLabel] 'headplc.ps1 loaded with the server''s default backend against headBackend undefined'
}
$modesAgree = ($script:fails -eq 0)

# ---- regression review rank 32 (vendor-06): the golden's provenance. Static: these checks run no replay, and each mutant is a copy of one function of this file.
$selfText = [System.IO.File]::ReadAllText($PSCommandPath)
function Get-SelfFunction([string]$name) {
    $tk = $null; $er = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($selfText, [ref]$tk, [ref]$er)
    $hit = @($ast.FindAll({ param($a) ($a -is $FnAst) -and ($a.Name -ceq $name) }, $true))
    if ($hit.Count -ne 1) { return '' }
    return [string]$hit[0].Extent.Text
}
function Test-GoldenMutant([string]$label, [string]$fnName, [string]$from, [string]$to, [scriptblock]$probe) {
    $orig = Get-SelfFunction $fnName
    $n = 0
    if ($orig -ne '') { $n = ([regex]::Matches($orig, [regex]::Escape($from))).Count }
    if ($n -lt 1) { Check $false ('(mutant) ' + $label + ': its source text is not in ' + $fnName); return }
    $held = $true
    try { $held = [bool](& { . ([scriptblock]::Create($orig.Replace($from, $to))); & $probe }) } catch { $held = $false }
    Check (-not $held) ('(mutant) ' + $label + ' is caught')
}
$guardProbe = {
    $refBootstrap = [string](Get-WriteGoldenRefusal $true $false $false)
    return (($refBootstrap -clike '*FAIL -WriteGolden*') -and ($refBootstrap -clike '*9a657ae*') -and ($refBootstrap -clike '*-Reference*') -and
        ([string](Get-WriteGoldenRefusal $true $true $false) -eq '') -and ([string](Get-WriteGoldenRefusal $false $false $false) -eq '') -and
        ([string](Get-WriteGoldenRefusal $true $false $true) -eq '') -and ([string](Get-WriteGoldenRefusal $true $true $true) -eq ''))
}
Check ([bool](& $guardProbe)) '-WriteGolden with the golden missing is refused unless -Reference is given, the refusal names commit 9a657ae and -Reference, and nothing else is refused'
# The call is written once where the branch runs and once, as this literal, here: two occurrences mean the call is still there (a literal alone would match itself).
$wgCallText = 'Get-WriteGoldenRefusal ([bool]$WriteGolden) ([bool]$Reference) (Test-Path -LiteralPath $GoldenPath)'
Check (([regex]::Matches($selfText, [regex]::Escape($wgCallText))).Count -ge 2) 'the -WriteGolden branch asks Get-WriteGoldenRefusal before it writes anything (the call is in this file as well as in this check)'
Test-GoldenMutant 'guard-open-without-reference' 'Get-WriteGoldenRefusal' 'if ($reference) { return '''' }' 'if ($true) { return '''' }' $guardProbe
Test-GoldenMutant 'guard-never-refuses-a-missing-golden' 'Get-WriteGoldenRefusal' 'if ($goldenExists) { return '''' }' 'if ($true) { return '''' }' $guardProbe
Test-GoldenMutant 'guard-refuses-the-deliberate-change-too' 'Get-WriteGoldenRefusal' 'if ($goldenExists) { return '''' }' '' $guardProbe
Test-GoldenMutant 'guard-text-without-the-baseline' 'Get-WriteGoldenRefusal' '$BaselineCommit' '''the baseline''' $guardProbe
$fmtProbe = {
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('golden-fmt-' + [guid]::NewGuid().ToString('N') + '.txt')
    try {
        $ok = $true
        foreach ($ref in @($true, $false)) {
            [System.IO.File]::WriteAllText($tmp, (Format-GoldenFile @('reset head 00a', 'reset gantry 10b') $ref), (New-Object System.Text.ASCIIEncoding))
            $g = Read-GoldenFile $tmp
            if (($g.first -cne $BaselineLine) -or ($g.lines.Count -ne 2) -or ([string]$g.lines[0] -cne 'reset head 00a') -or ([string]$g.lines[1] -cne 'reset gantry 10b')) { $ok = $false }
            if ($ref -and ($g.comments.Count -ne 1)) { $ok = $false }
            if ((-not $ref) -and ($g.comments.Count -ne 2)) { $ok = $false }
            if ($g.high -ne 0) { $ok = $false }
        }
        return $ok
    } finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } }
}
Check ([bool](& $fmtProbe)) 'the golden file the writer makes starts with the baseline line naming 9a657ae, and the reader keeps that comment apart from the frames'
Test-GoldenMutant 'writer-without-the-baseline-line' 'Format-GoldenFile' '$out = @($BaselineLine)' '$out = @()' $fmtProbe
Test-GoldenMutant 'reader-counts-comments-as-frames' 'Read-GoldenFile' 'if ($p.StartsWith(''#'')) {' 'if ($false) {' $fmtProbe
Check ($BaselineLine -clike '*9a657ae*') 'the baseline line names commit 9a657ae'

$wgRefusal = Get-WriteGoldenRefusal ([bool]$WriteGolden) ([bool]$Reference) (Test-Path -LiteralPath $GoldenPath)
if ($wgRefusal -ne '') {
    $wgRefusal
    $script:fails++
} elseif ($WriteGolden) {
    if (-not $modesAgree) {
        'FAIL -WriteGolden: nothing was written, because the capture is not clean (see above)'
        $script:fails++
    } else {
        $dir = Split-Path -Parent $GoldenPath
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        [System.IO.File]::WriteAllText($GoldenPath, (Format-GoldenFile $capture['unset'] ([bool]$Reference)), (New-Object System.Text.ASCIIEncoding))
        'wrote ' + @($capture['unset']).Count + ' lines to ' + $GoldenRel
        'failures: ' + $script:fails
        exit 0
    }
} elseif (-not (Test-Path -LiteralPath $GoldenPath)) {
    if ($script:fails -eq 0) {
        Write-Capture $capture['unset']
    } else {
        'NOT printing the golden block: this run already has failures (above), and a capture taken from a run with failures is not what this server sends. Fix them first.'
    }
    'FAIL vendor golden: ' + $GoldenRel + ' is missing. Do NOT commit this tree''s own capture: the golden is a capture of commit ' + $BaselineCommit + ' (the last commit before step S1), made with -Root <a checkout of ' + $BaselineCommit + '> -Reference -WriteGolden (scripts/golden/README.md), and the tip is then compared with it. The lines between GOLDEN-BEGIN and GOLDEN-END, each without its "G| ", are what THIS tree sends: read them against the scenarios in this file''s header and compare them with that capture'
    $script:fails++
} else {
    $golden = Read-GoldenFile $GoldenPath
    Check ($golden.high -eq 0) ($GoldenRel + ' is plain ASCII (' + $golden.high + ' byte(s) above 127)')
    Check ($golden.first -ceq $BaselineLine) ($GoldenRel + ' starts with the baseline line naming commit ' + $BaselineCommit + ' (a golden made from the tip''s own capture does not; scripts/golden/README.md)')
    Compare-Lines $golden.lines $capture['unset'] 'the golden file against the replay with headBackend undefined'
    Compare-Lines $golden.lines $capture['vendor-udp'] 'the golden file against the replay with headBackend = vendor-udp'
    if ($capture.ContainsKey($headplcLabel)) { Compare-Lines $golden.lines $capture[$headplcLabel] 'the golden file against the replay with headplc.ps1 loaded and the server''s default backend' }
    if ($script:fails -gt 0) {
        'The capture of this run, for a deliberate change (scripts/golden/README.md says when that is allowed):'
        Write-Capture $capture['unset']
    }
}
'failures: ' + $script:fails
if ($script:fails -gt 0) { exit 1 }
