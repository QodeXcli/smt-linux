# Combined review fixes, group "server" (docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: server"). Not a safety function.
#
# WARNING: the simulated world of scripts/sim/machine_sim.ps1 and the fake sidecar of scripts/sim/head_plc_sim.ps1 are the AUTHOR'S MODEL of the machine, the sidecar and the PLC
# behind it. A test that passes here shows that the host does what it is written to do against that model. It measures nothing about the PLC, a lift, a valve or a nozzle, and no
# timing in it is a measurement. The standing residuals of docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel and needs a person, and it is the only stop known to reach all
# three controllers; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the
# vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven; the head leg of a software stop reaches no device today.
# Not verified: Windows PowerShell 5.1 (the code is written to its rules). Nothing here sends to a machine address, writes to a PLC or commands motion: every socket of this file is a
# loopback socket or none at all, and the ZMC and the boards are the stand-ins of scripts/sim/machine_sim.ps1.
#
# Each section names the report items it covers (r1-N: the first round, g1-N: the completion pass) and says which of its checks are GUARDS (they must hold on the old code and on the fix).
# Every other check is meant to fail on the code before the fixes (commit bad968d). Run as a whole against that commit's files, this file does not get far: it fails 3 checks of section (1)
# and then stops with an error at its first call of a function that the fixes added (Copy-JournalData), because most of the new tests call the new functions. The per-check proof is the
# mutants: each puts one fix back in a child scope (or removes it) and the run fails if a mutant survives its probes.
#
#   (1) g1-8, g1-9, g1-17, r1-33: the stop core's journal rows and the answer to /api/stop.
#   (2) g1-5, g1-30: the homing search's failures reach the E-stop proxy, and the nine proxy calls leave nothing in the pipeline.
#   (3) r1-28: the token state ends with the sidecar, and a grant nobody owns is released.
#   (4) r1-51, g1-26: nozzles the head PLC does not count (the belief loops and the work gate).
#   (5) r1-24, r1-53, r1-54: refusals keep their codes, the vacuum valve says what it sent, the wear counters count.
#   (6) r1-57, g1-15: the executor's wait for G, and how it ends.
#   (7) r1-20, g1-37: what "homed" means after a Reset under a PLC backend (the homing result and the head.reset row).
#   (8) g1-33, r1-50: head.plc_link and head.plc_fault have writers; the stale S9b sentence.
#   (9) g1-37: head.reset_declared names its route in head.reset's words.
#   (10) r1-42: the server's HL1 socket sets NoDelay.
# Items covered by other files: r1-38, g1-10, g1-25 (camera_service.py, test-leds.ps1: head-plc/host/test_head_camera_lamp.py and scripts/test_head_plc_lamp.ps1), r1-56, g1-41 and the
# texts above (scripts/test_journal_store.py, scripts/test_cycle_data.ps1), r1-42 on the sidecar side (head-plc/host/test_head_link_review.py), r1-37 (a comment and a doc line, text only).
# Report items r1-81, r1-84, g1-18 and g1-21 are record only.
#
# Run it as the other PowerShell tests run:
#   pwsh -NoProfile -File scripts/test_server_review.ps1

$Root = Split-Path -Parent $PSScriptRoot
$fails = 0
$mutTotal = 0
$mutKilled = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { '  ok    ' + $what } else { 'FAIL  ' + $what; $script:fails = $script:fails + 1 }
}

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource $Root
$headPath = Join-Path $Root 'headplc.ps1'
$webPath = Join-Path $Root 'webui-server.ps1'

$ErrorActionPreference = 'Stop'
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
[System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')

# Board addresses that are not on this network (TEST-NET-1) and the ZMC's loopback: nothing is ever contacted, the simulator replaces every sender.
$HeadIp = '192.0.2.2'; $GantryIp = '192.0.2.1'; $ZmcIp = '127.0.0.1'; $controllerConnected = $true
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
. $headPath
. ([scriptblock]::Create((Get-ServerAssignText $srv @('script:gantryMotionVerbPattern'))))
$simDir = Join-Path ([System.IO.Path]::GetTempPath()) ('serverreview-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $simDir | Out-Null
. (Join-Path $PSScriptRoot 'sim/machine_sim.ps1')
$script:fakePath = Join-Path $PSScriptRoot 'sim/head_plc_sim.ps1'
. $script:fakePath

# ---- the text of a function from whichever file has it (the server's, headplc.ps1, the fake) ----
function Get-FunctionTextAny([string]$name) {
    $map = Get-ServerFunctionAsts $srv
    if ($map.ContainsKey($name)) { return [string]$map[$name].ast.Extent.Text }
    foreach ($p in @($headPath, $script:fakePath)) {
        $tk = $null; $er = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tk, [ref]$er)
        $hit = @($ast.FindAll({ param($a) ($a -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($a.Name -ceq $name) }, $true))
        if ($hit.Count -eq 1) { return [string]$hit[0].Extent.Text }
    }
    throw ('function ' + $name + ' is in none of the files')
}

# The mutant harness of the arm and cycle tests: a mutant of one function, with each of its probes. A probe is @{ name; run } and its run answers $true when the
# check it stands for holds. The unchanged function must hold every probe; the mutant must break each one (a probe that throws under the mutant is counted as broken).
function Test-MutantW([string]$label, [string]$fnName, [string]$from, [string]$to, [hashtable[]]$probes) {
    $orig = Get-FunctionTextAny $fnName
    $i = $orig.IndexOf($from)
    if (($i -lt 0) -or ($orig.IndexOf($from, $i + 1) -ge 0)) {
        'FAIL  (mutant) ' + $label + ': its source text is not in ' + $fnName + ' exactly once'
        $script:fails = $script:fails + 1
        return
    }
    $mut = $orig.Replace($from, $to)
    foreach ($pr in $probes) {
        $script:mutTotal = $script:mutTotal + 1
        $origHeld = $false
        $origThrew = ''
        try { $origHeld = [bool](& $pr.run) } catch { $origHeld = $false; $origThrew = ' (it threw: ' + ($_.Exception.Message -replace '\s+', ' ') + ')' }
        if (-not $origHeld) {
            'FAIL  (mutant) ' + $label + ' / ' + $pr.name + ': the probe fails on the unchanged ' + $fnName + $origThrew
            $script:fails = $script:fails + 1
            continue
        }
        $mutHeld = $true
        $threw = ''
        try { $mutHeld = & { . ([scriptblock]::Create($mut)); [bool](& $pr.run) } } catch { $mutHeld = $false; $threw = ' (the probe threw: ' + ($_.Exception.Message -replace '\s+', ' ') + ')' }
        if (-not $mutHeld) { '  ok    (mutant) ' + $label + ' / ' + $pr.name + ' is killed' + $threw; $script:mutKilled = $script:mutKilled + 1 }
        else { 'FAIL  (mutant) ' + $label + ' / ' + $pr.name + ' survives: its check passed on the mutated ' + $fnName; $script:fails = $script:fails + 1 }
    }
}

# A stop served inside a wait (the arm and init tests' seam): the server's Test-StopRequested is replaced by machine_sim's, which serves nothing; this one serves ONE
# stop, at the first call at which the predicate holds, by firing the fake's stop leg and answering $true, as the real one does when it has served a stop.
$script:stopHook = $null
$script:stopFired = $false
function Test-StopRequested {
    if (($null -eq $script:stopHook) -or $script:stopFired) { return $false }
    if (-not [bool](& $script:stopHook)) { return $false }
    $script:stopFired = $true
    [void](Invoke-HeadPlcStopFire 'test_stop')
    return $true
}
function Test-TicketIs([string]$op, [string]$state = '') {
    foreach ($k in @($script:headLink.tickets.Keys)) {
        $t = $script:headLink.tickets[$k]
        if ([string]$t.op -ceq $op) { if (($state -ceq '') -or ([string]$t.state -ceq $state)) { return $true } }
    }
    return $false
}

# A world under the fake sidecar: brought up under vendor-udp by machine_sim, then switched to the fake, then DISARMED. $plcOpts is Install-HeadPlcSim's.
function New-World([hashtable]$plcOpts = @{}) {
    Remove-HeadPlcSim
    Reset-SimWorld @{}
    $o = @{ armModel = $true; startState = 'ARMED' }
    foreach ($k in $plcOpts.Keys) { $o[$k] = $plcOpts[$k] }
    Install-HeadPlcSim $o
    # The stop connection wrapper of section (4) must not carry a "down from the Nth call" over into a world of another section.
    $script:legCalls = 0; $script:legDownFrom = $null; $script:legForceUp = $false
    $script:headBackendPre = ''
    $script:headPlcValvePolicy = 'hold'
    $script:HeadPlcCfgWdogMs = 500
    $script:headPlcArmCall = $null
    $script:armRefusal = ''
    $script:machineState.armed = $false
    $script:machineState.gantry_enabled = $false
    $script:feederSync.halt = $false
    $script:stopSync.halt = $false
    Invoke-SimTicks 6
}

# ============ (1) g1-8, g1-9, g1-17, r1-33: the stop core's journal rows and the answer to /api/stop ============
function Get-StopRows([string]$kind) { return @(Get-SimJournal $kind) }

# g1-8: follows_stop. A stop taken outside a request (the second door, the tick: request number 0), then a safe state raised from the tick.
function Invoke-FollowsCase([long]$stopReq, [long]$laterReq, [string]$cause) {
    New-World @{}
    $script:simJournal.Clear()
    $script:journalReq = $stopReq
    Invoke-SoftwareStop 'probe' '/api/stop'
    $script:simJournal.Clear()
    $script:journalReq = $laterReq
    Enter-SafeState 'a later safe state' $cause
    $rows = Get-StopRows 'safe_state'
    $script:journalReq = [long]0
    if ($rows.Count -ne 1) { return $null }
    return [bool]$rows[0].data.follows_stop
}
$f00 = Invoke-FollowsCase 0 0 'head_plc_link_lost'
Check ($f00 -eq $false) ('(1) g1-8: a stop at request 0 (the sentinel / the tick), then a tick-time safe state: follows_stop is false (got ' + $f00 + ')')
$f77 = Invoke-FollowsCase 7 7 'homing_failed'
Check ($f77 -eq $true) '(1) g1-8 guard: the same request that took a software stop and then enters the safe state again follows it (follows_stop true; the homing route case)'
$f78 = Invoke-FollowsCase 7 8 'head_plc_link_lost'
Check ($f78 -eq $false) '(1) g1-8 guard: another request does not follow'
$f10 = Invoke-FollowsCase 7 0 'head_plc_watchdog'
Check ($f10 -eq $false) '(1) g1-8 guard: the tick after a stop taken in a request does not follow it'

# g1-9: the legs in the rows are copies. The PLC's verdict edits the live table later; a row that is queued must not change with it.
function Get-LegsJson($row) { return (ConvertTo-Json -InputObject $row.data.legs -Depth 8 -Compress) }
function Invoke-AliasCase {
    New-World @{}
    $script:simJournal.Clear()
    $script:journalReq = [long]5
    Invoke-Stop 'alias probe' 'other'
    $script:journalReq = [long]0
    $safe = @(Get-StopRows 'safe_state')
    $legs = @(Get-StopRows 'stop.legs')
    if (($safe.Count -ne 1) -or ($legs.Count -ne 1) -or ($null -eq $script:lastStop) -or ($null -eq $script:lastStop.legs)) { return $null }
    $before = @{ safe = (Get-LegsJson $safe[0]); legs = (Get-LegsJson $legs[0]) }
    # What Update-HeadPlcStopVerdict does to the live table when the verdict arrives.
    $script:lastStop.legs.head.st = 'ACKNOWLEDGED'
    $script:lastStop.legs.head.why = 'the verdict arrived after the rows were queued'
    $script:lastStop.legs.acknowledged = 2
    return @{ before = $before; after = @{ safe = (Get-LegsJson $safe[0]); legs = (Get-LegsJson $legs[0]) }; liveJson = (ConvertTo-Json -InputObject $script:lastStop.legs -Depth 8 -Compress) }
}
$al = Invoke-AliasCase
Check ($null -ne $al) '(1) g1-9: the stop core wrote its safe_state and stop.legs rows and kept a live table'
if ($null -ne $al) {
    Check ($al.before.safe -ceq $al.after.safe) '(1) g1-9: the safe_state row is not changed by a later edit of the live legs'
    Check ($al.before.legs -ceq $al.after.legs) '(1) g1-9: the first stop.legs row is not changed by a later edit of the live legs'
    Check (($al.before.safe -cne $al.liveJson) -and ($al.liveJson -like '*the verdict arrived*')) '(1) g1-9: the live table did change (the probe edits the table that $script:lastStop holds)'
}
function Test-CopiesAreIndependent {
    $inner = @{ a = 1; list = @(1, 2, @{ deep = 'x' }) }
    $ord = [ordered]@{ z = 1; y = $null; s = 'text'; b = $true }
    $src = @{ h = $inner; o = $ord; arr = @(@{ k = 'v' }); empty = @(); nul = $null; n = 3.5 }
    $cp = Copy-JournalData $src
    if ($null -eq $cp) { return $false }
    if ([object]::ReferenceEquals($cp, $src) -or [object]::ReferenceEquals($cp.h, $inner) -or [object]::ReferenceEquals($cp.arr[0], $src.arr[0])) { return $false }
    $inner.a = 99; $inner.list[2].deep = 'changed'; $src.arr[0].k = 'changed'; $ord.z = 99
    if (($cp.h.a -ne 1) -or ([string]$cp.h.list[2].deep -cne 'x') -or ([string]$cp.arr[0].k -cne 'v') -or ($cp.o.z -ne 1)) { return $false }
    if (-not ($cp.empty -is [array]) -or ($cp.empty.Count -ne 0) -or ($null -ne $cp.nul) -or ($cp.n -ne 3.5) -or ($cp.o.b -ne $true) -or ([string]$cp.o.s -cne 'text')) { return $false }
    return $true
}
Check (Test-CopiesAreIndependent) '(1) g1-9: Copy-JournalData copies nested tables, ordered tables and arrays, keeps scalars, nulls and empty arrays, and shares nothing'
Check ($null -eq (Copy-JournalData $null)) '(1) g1-9: Copy-JournalData of $null is $null'
$odd = New-Object System.Text.StringBuilder
Check ([object]::ReferenceEquals((Copy-JournalData $odd), $odd)) '(1) g1-9: a value of another kind is returned as it was (the copy never loses a row)'

# g1-17: Enter-HeadPlcSafeState marks the request, the route's own stop after it follows.
function Invoke-HeadPlcStopTwiceCase([long]$req) {
    New-World @{}
    $script:simJournal.Clear()
    $script:journalReq = $req
    $f0 = @(Get-HeadPlcSimFires).Count
    Enter-HeadPlcSafeState 'head_plc_link_lost'
    Enter-SafeState 'Stopped by the operator during the head reset.' 'head_reset_stopped'
    $script:journalReq = [long]0
    $rows = @(Get-StopRows 'safe_state')
    $first = $false; $second = $false
    if ($rows.Count -eq 2) { $first = [bool]$rows[0].data.follows_stop; $second = [bool]$rows[1].data.follows_stop }
    return @{ n = $rows.Count; first = $first; second = $second; fires = (@(Get-HeadPlcSimFires).Count - $f0); c1 = [string]$rows[0].data.cause; c2 = [string]$rows[1].data.cause }
}
$tw = Invoke-HeadPlcStopTwiceCase 11
Check (($tw.n -eq 2) -and ($tw.c1 -ceq 'head_plc_link_lost') -and ($tw.c2 -ceq 'head_reset_stopped')) '(1) g1-17: both rows are in the journal, the head-link cause first (nothing is dropped)'
Check (($tw.first -eq $false) -and ($tw.second -eq $true)) ('(1) g1-17: the route''s second safe state follows the head-PLC stop in the same request (first ' + $tw.first + ', second ' + $tw.second + ')')
Check ($tw.fires -eq 2) ('(1) g1-17 guard: the second stop is still FIRED (the head PLC stop leg fired ' + $tw.fires + ' times; a stop is never skipped, decision 16 stays open)')
$twTick = Invoke-HeadPlcStopTwiceCase 0
Check (($twTick.n -eq 2) -and ($twTick.first -eq $false) -and ($twTick.second -eq $false)) '(1) g1-17 guard: outside a request (the tick, request 0) two stops are counted as two (follows_stop false on both)'

# r1-33: the machine state after a software stop carries that stop's legs.
function Invoke-StopLegsAnswerCase {
    New-World @{}
    $script:simJournal.Clear()
    $script:journalReq = [long]3
    $script:machineState.stop_legs = @{ stale = 'the previous stop''s legs, set by an earlier status poll' }
    Invoke-SoftwareStop 'probe' '/api/stop'
    $script:journalReq = [long]0
    return @{ answer = $script:machineState.stop_legs; live = $script:lastStop.legs }
}
$sl = Invoke-StopLegsAnswerCase
Check (($null -ne $sl.answer) -and ($null -ne $sl.live) -and [object]::ReferenceEquals($sl.answer, $sl.live) -and (-not $sl.answer.ContainsKey('stale'))) '(1) r1-33: after a software stop the machine state (the answer to /api/stop) carries the legs of that stop, not the previous poll''s'
$server = [System.IO.File]::ReadAllText($webPath, [System.Text.Encoding]::UTF8)
$stopRoute = $server.Substring($server.IndexOf('if ($urlPath -eq "/api/stop") {'), 400)
Check ($stopRoute.Contains('Invoke-SoftwareStop') -and ($stopRoute.IndexOf('Invoke-SoftwareStop') -lt $stopRoute.IndexOf('Send-Json $machineState'))) '(1) r1-33 guard: the /api/stop route answers with the machine state after Invoke-SoftwareStop'

# --- mutants of section (1)
Test-MutantW 'follows-stop-at-request-0' 'Invoke-Stop' '([long]$script:journalReq -gt 0) -and ' '' @(
    @{ name = 'a-tick-safe-state-after-a-sentinel-stop-is-a-stop'; run = { (Invoke-FollowsCase 0 0 'head_plc_link_lost') -eq $false } }
)
Test-MutantW 'safe-state-row-aliases-the-legs' 'Invoke-Stop' 'relink_skipped = [bool]$rec.relink_skipped; legs = (Copy-JournalData $legs)' 'relink_skipped = [bool]$rec.relink_skipped; legs = $legs' @(
    @{ name = 'the-safe-state-row-keeps-the-legs-it-was-written-with'; run = { $r = Invoke-AliasCase; $r.before.safe -ceq $r.after.safe } }
)
Test-MutantW 'legs-row-aliases-the-legs' 'Invoke-Stop' '@{ cause = $cause; legs = (Copy-JournalData $legs) }' '@{ cause = $cause; legs = $legs }' @(
    @{ name = 'the-legs-row-keeps-the-legs-it-was-written-with'; run = { $r = Invoke-AliasCase; $r.before.legs -ceq $r.after.legs } }
)
Test-MutantW 'head-plc-safe-state-does-not-mark-the-request' 'Enter-HeadPlcSafeState' 'Enter-SafeState $text "head_plc_link_lost"; $script:journalStopReq = $script:journalReq; return' 'Enter-SafeState $text "head_plc_link_lost"; return' @(
    @{ name = 'the-route-s-second-stop-follows'; run = { (Invoke-HeadPlcStopTwiceCase 11).second -eq $true } }
)
Test-MutantW 'software-stop-leaves-the-old-legs' 'Invoke-SoftwareStop' '{ $machineState.stop_legs = $script:lastStop.legs }' '{ }' @(
    @{ name = 'the-answer-carries-this-stops-legs'; run = { $r = Invoke-StopLegsAnswerCase; ($null -ne $r.answer) -and [object]::ReferenceEquals($r.answer, $r.live) } }
)

# ============ (2) g1-5, g1-30: the homing search's failures reach the E-stop proxy, and the nine proxy calls leave nothing in the pipeline ============
# The ZMC of this section is the simulator's, with the answers of a few reads replaced by a stub that a case defines for itself (inside the case function, so that it ends with the case).
function Get-ProxyMarks {
    $c = ''
    foreach ($k in @($script:headPlcSuspect.Keys)) { $c = [string]$script:headPlcSuspect[$k].cause; break }
    return @{ mask = [long](Get-HeadPlcSuspectMask); cause = $c; declared = [bool]$script:headPlcR8Declared }
}
function New-HomingWorld([string]$backend) {
    New-World @{}
    $script:headBackend = $backend
    $script:preStop = $null
    $script:zmcLast = $null
    $script:stopHook = $null; $script:stopFired = $false
    $script:controllerConnected = $true
    $script:gantryCfg.zmc_lost_stops = $true
    $script:machineState.armed = $false
    $script:machineState.gantry_enabled = $false
    [void](Take-HeadPlcSuspectRows)
    $script:simJournal.Clear()
}
# What one proxy event marks in a fresh plc world: the mask every homing case below must reach.
New-HomingWorld 'plc-sim'
[void](Note-HeadPlcEStopEvent 'reference')
$refMarks = Get-ProxyMarks
Check (($refMarks.mask -gt 0) -and ($refMarks.cause -ceq 'estop_proxy:reference') -and (-not $refMarks.declared)) ('(2) the reference event marks the fitted Z axes (mask ' + $refMarks.mask + ') and clears the declaration')

function Test-Marked($m, [string]$cause) { return (($m.mask -eq $refMarks.mask) -and ($m.cause -ceq ('estop_proxy:' + $cause)) -and (-not $m.declared)) }
function Test-NotMarked($m) { return (($m.mask -eq 0) -and ($m.cause -ceq '') -and $m.declared) }
function Test-NoProxyResultIn($out) {
    foreach ($o in @($out)) { if (($o -is [System.Collections.IDictionary]) -and ($o.Contains('marked') -or $o.Contains('declaration_cleared'))) { return $false } }
    return $true
}

# The homing routes that end in Stop-HomingSearch. $route: stop | edge-lost | edge-timeout | edges-ended | edges-timeout | idle-timeout | operator-stop | creep-ended
function Invoke-HomingRoute([string]$route, [string]$backend = 'plc-sim') {
    New-HomingWorld $backend
    $keepZ = ${function:Zmc-Exec}
    $zs = @{ ins = '1'; idle = '-1'; dpos = $null }
    function Zmc-Exec([string]$cmd) {
        if ($cmd -match '^\?IN\(\d+\)$') { return [string]$zs.ins }
        if ($cmd -match '^\?IDLE\(\d+\)$') { return [string]$zs.idle }
        return (& $keepZ $cmd)
    }
    $axisRow = @{ axis = 0; input = 0; level = 1 }
    $out = @()
    $how = ''
    switch ($route) {
        'stop' { $out = @(Stop-HomingSearch) }
        'edge-lost' { $zs.ins = 'no answer'; $out = @(Wait-HomeEdge 0 0 1 3000); $how = [string]$out[0].how }
        'edge-timeout' { $out = @(Wait-HomeEdge 0 0 1 0); $how = [string]$out[0].how }
        'edges-ended' { $zs.ins = '0'; $zs.idle = '-1'; $out = @(Wait-HomeEdges @($axisRow) 0 3000); $how = [string]$out[0].how }
        'edges-timeout' { $zs.ins = '0'; $out = @(Wait-HomeEdges @($axisRow) 0 0); $how = [string]$out[0].how }
        'idle-timeout' { $zs.idle = '0'; $out = @(Wait-IdleServingStop 30 'a probe'); $how = [string]$script:idleWaitOutcome }
        'operator-stop' {
            $script:stopHook = { $true }; $script:stopFired = $false
            $out = @(Wait-HomeEdge 0 0 1 3000); $how = [string]$out[0].how
            $script:stopHook = $null; $script:stopFired = $false
        }
        'creep-ended' { $out = @(Wait-HomeEdge 0 0 1 3000); $how = [string]$out[0].how }
    }
    return @{ out = $out; how = $how; marks = (Get-ProxyMarks) }
}

# g1-5: every way the homing search fails, other than the operator's STOP, tells the proxy; under vendor-udp none does.
$routeCases = @(
    @{ route = 'stop'; how = ''; cause = 'homing_search_failed' },
    @{ route = 'edge-lost'; how = 'lost'; cause = 'homing_search_failed' },
    @{ route = 'edge-timeout'; how = 'timeout'; cause = 'homing_search_failed' },
    @{ route = 'edges-ended'; how = 'ended'; cause = 'homing_search_failed' },
    @{ route = 'edges-timeout'; how = 'timeout'; cause = 'homing_search_failed' },
    @{ route = 'idle-timeout'; how = 'timeout'; cause = 'homing_search_failed' },
    @{ route = 'creep-ended'; how = 'ended'; cause = 'homing_creep_ended' }
)
foreach ($rc in $routeCases) {
    $r = Invoke-HomingRoute $rc.route
    Check ((Test-Marked $r.marks $rc.cause) -and ($r.how -ceq $rc.how)) ('(2) g1-5: the homing route "' + $rc.route + '" marks the fitted Z axes suspect with cause estop_proxy:' + $rc.cause + ' and clears the declaration (outcome "' + $r.how + '", mask ' + $r.marks.mask + ')')
    $v = Invoke-HomingRoute $rc.route 'vendor-udp'
    Check (Test-NotMarked $v.marks) ('(2) g1-5 guard: the same route "' + $rc.route + '" under vendor-udp marks nothing and leaves the declaration alone')
}
$r = Invoke-HomingRoute 'operator-stop'
Check (($r.how -ceq 'stopped') -and (Test-NotMarked $r.marks)) '(2) g1-5 guard: the operator''s STOP ends the creep wait ("stopped") and is not an E-stop event: nothing is marked'
$r = Invoke-HomingRoute 'stop'
Check (Test-NoProxyResultIn $r.out) '(2) g1-30: Stop-HomingSearch puts nothing of the proxy into the pipeline'
$r = Invoke-HomingRoute 'creep-ended'
Check ((@($r.out).Count -eq 1) -and (Test-NoProxyResultIn $r.out) -and ([string]$r.out[0].how -ceq 'ended')) '(2) g1-30: Wait-HomeEdge answers one object ("ended") on the creep branch, the proxy''s result is not in the pipeline'

# g1-5: the alarm branch of the creep (Invoke-GantryHome). A one-axis home on a stub that reads the sensor clear, blocked, clear, and then the axis status asked for.
function Invoke-HomeAlarmCase([string]$backend, [string]$status) {
    New-HomingWorld $backend
    $keepZ = ${function:Zmc-Exec}
    $zs = @{ ins = @('0', '1', '0'); status = $status }
    function Test-GantryTokenMode { return $false }
    # The backstop of the real Zmc-Exec refuses a motion verb under plc unless the server holds the token; the case holds it (no token request is made: Test-GantryTokenMode is off here).
    $script:gantryToken.held = $true
    function Zmc-Exec([string]$cmd) {
        if ($cmd -match '^\?IN\(\d+\)$') {
            $q = @($zs.ins)
            $v = [string]$q[0]
            if ($q.Count -gt 1) { $zs.ins = @($q[1..($q.Count - 1)]) }
            return $v
        }
        if ($cmd -match '^\?IDLE\(\d+\)$') { return '-1' }
        if ($cmd -match '^\?AXISSTATUS\(\d+\)$') { return [string]$zs.status }
        return (& $keepZ $cmd)
    }
    $ax = @(@{ name = 'x'; axis = 0; input = 0; dir = 1; level = 1; maxMm = 700; ppm = 500.0 })
    $out = @(Invoke-GantryHome $ax)
    $script:gantryToken.held = $false
    return @{ out = $out; err = [string]$out[0].err; marks = (Get-ProxyMarks) }
}
$al4 = Invoke-HomeAlarmCase 'plc-sim' '4'
Check (($al4.err -like '*AXISSTATUS=4*') -and (Test-Marked $al4.marks 'homing_axis_alarm')) ('(2) g1-5: a creep that ends with alarm bits in AXISSTATUS marks the fitted Z axes (cause homing_axis_alarm) and the home fails with the status text (err: ' + $al4.err + ')')
$alV = Invoke-HomeAlarmCase 'vendor-udp' '4'
Check (($alV.err -like '*AXISSTATUS=4*') -and (Test-NotMarked $alV.marks)) '(2) g1-5 guard: the same alarm under vendor-udp fails the home as before and marks nothing'
$alOk = Invoke-HomeAlarmCase 'plc-sim' '0'
Check (([string]$alOk.err -ceq '') -and (Test-NotMarked $alOk.marks) -and ($null -ne $alOk.out[0].x)) '(2) g1-5 guard: a home that completes (status 0) marks nothing'
Check (Test-NoProxyResultIn $al4.out) '(2) g1-30: Invoke-GantryHome puts nothing of the proxy into the pipeline'

# g1-30: the other six callers. Each case sets up the event and answers what the function put into the pipeline.
function Invoke-HealthCase([string]$event) {
    New-HomingWorld 'plc-sim'
    $keepZ = ${function:Zmc-Exec}
    $script:machineState.gantry_enabled = $true
    $script:machineState.armed = $true
    $zs = @{ status = '0' }
    function Zmc-Exec([string]$cmd) {
        if ($cmd -match '^\?AXISSTATUS\(\d+\)$') { return [string]$zs.status }
        return (& $keepZ $cmd)
    }
    $out = @()
    if ($event -ceq 'y2_unlinked') { $out = @(Test-GantryHealth '0') }
    if ($event -ceq 'axis_alarm') { $zs.status = '4'; $out = @(Test-GantryHealth '1') }
    return @{ out = $out; marks = (Get-ProxyMarks) }
}
function Invoke-SyncCase([string]$event) {
    New-HomingWorld 'plc-sim'
    $keepZ = ${function:Zmc-Exec}
    $zs = @{ dpos0 = $null; task = $null }
    function Zmc-Exec([string]$cmd) {
        if (($cmd -ceq '?DPOS(0)') -and ($null -ne $zs.dpos0)) { return [string]$zs.dpos0 }
        if (($cmd -ceq '?*task') -and ($null -ne $zs.task)) { return [string]$zs.task }
        return (& $keepZ $cmd)
    }
    $script:machineState.gantry_enabled = $true
    $script:machineState.armed = $true
    if ($event -ceq 'zmc_lost_stops') { $script:controllerConnected = $false; $script:gantryCfg.zmc_lost_stops = $true }
    if ($event -ceq 'zmc_lost_flag') { $script:controllerConnected = $false; $script:gantryCfg.zmc_lost_stops = $false }
    if ($event -ceq 'zmc_not_answering') { $zs.dpos0 = '' }
    if ($event -ceq 'zmc_restarted') { $script:machineState.datum_set = $true; $zs.task = 'Task:0 Running' }
    $out = @(Sync-Hardware-State)
    $script:controllerConnected = $true
    $script:gantryCfg.zmc_lost_stops = $true
    return @{ out = $out; marks = (Get-ProxyMarks) }
}
$pipeCases = @(
    @{ id = 'y2_unlinked'; run = { Invoke-HealthCase 'y2_unlinked' } },
    @{ id = 'axis_alarm'; run = { Invoke-HealthCase 'axis_alarm' } },
    @{ id = 'zmc_lost'; run = { Invoke-SyncCase 'zmc_lost_stops' } },
    @{ id = 'zmc_lost'; run = { Invoke-SyncCase 'zmc_lost_flag' } },
    @{ id = 'zmc_not_answering'; run = { Invoke-SyncCase 'zmc_not_answering' } },
    @{ id = 'zmc_restarted'; run = { Invoke-SyncCase 'zmc_restarted' } }
)
$pi = 0
foreach ($pc in $pipeCases) {
    $pi = $pi + 1
    $r = & $pc.run
    Check ((Test-Marked $r.marks $pc.id) -and (Test-NoProxyResultIn $r.out)) ('(2) g1-30: caller ' + $pi + ' of the six (' + $pc.id + '): the event marks (cause estop_proxy:' + $pc.id + ') and the proxy''s result is not in the pipeline (' + @($r.out).Count + ' object(s) out)')
}

# --- mutants of section (2)
$homeProbes = @{
    stop = { $r = Invoke-HomingRoute 'stop'; (Test-Marked $r.marks 'homing_search_failed') }
    creep = { $r = Invoke-HomingRoute 'creep-ended'; (Test-Marked $r.marks 'homing_creep_ended') }
    alarm = { $r = Invoke-HomeAlarmCase 'plc-sim' '4'; (Test-Marked $r.marks 'homing_axis_alarm') }
}
Test-MutantW 'homing-search-failure-does-not-tell-the-proxy' 'Stop-HomingSearch' 'try { [void](Note-HeadPlcEStopEvent ''homing_search_failed'') } catch { }' '$null = 0' @(
    @{ name = 'a-failed-search-marks-the-fitted-z-axes'; run = $homeProbes.stop },
    @{ name = 'a-search-that-lost-its-sensor-marks-them'; run = { $r = Invoke-HomingRoute 'edge-lost'; (Test-Marked $r.marks 'homing_search_failed') } },
    @{ name = 'a-search-that-ran-out-of-time-marks-them'; run = { $r = Invoke-HomingRoute 'idle-timeout'; (Test-Marked $r.marks 'homing_search_failed') } }
)
Test-MutantW 'homing-creep-ended-does-not-tell-the-proxy' 'Wait-HomeEdge' 'try { [void](Note-HeadPlcEStopEvent ''homing_creep_ended'') } catch { }' '$null = 0' @(
    @{ name = 'a-creep-that-ran-out-marks-the-fitted-z-axes'; run = $homeProbes.creep }
)
Test-MutantW 'homing-axis-alarm-does-not-tell-the-proxy' 'Invoke-GantryHome' 'try { [void](Note-HeadPlcEStopEvent ''homing_axis_alarm'') } catch { }' '$null = 0' @(
    @{ name = 'a-home-that-ends-in-an-axis-alarm-marks-the-fitted-z-axes'; run = $homeProbes.alarm }
)
$nl = "`n"
$unvoid = @(
    @{ label = 'stop-homing-search'; fn = 'Stop-HomingSearch'; from = '[void](Note-HeadPlcEStopEvent ''homing_search_failed'')'; to = '(Note-HeadPlcEStopEvent ''homing_search_failed'')'
        probe = { $r = Invoke-HomingRoute 'stop'; (Test-NoProxyResultIn $r.out) -and (Test-Marked $r.marks 'homing_search_failed') } },
    @{ label = 'wait-home-edge'; fn = 'Wait-HomeEdge'; from = '[void](Note-HeadPlcEStopEvent ''homing_creep_ended'')'; to = '(Note-HeadPlcEStopEvent ''homing_creep_ended'')'
        probe = { $r = Invoke-HomingRoute 'creep-ended'; (@($r.out).Count -eq 1) -and (Test-NoProxyResultIn $r.out) } },
    @{ label = 'invoke-gantry-home'; fn = 'Invoke-GantryHome'; from = '[void](Note-HeadPlcEStopEvent ''homing_axis_alarm'')'; to = '(Note-HeadPlcEStopEvent ''homing_axis_alarm'')'
        probe = { $r = Invoke-HomeAlarmCase 'plc-sim' '4'; (Test-NoProxyResultIn $r.out) -and (Test-Marked $r.marks 'homing_axis_alarm') } },
    @{ label = 'test-gantry-health-y2'; fn = 'Test-GantryHealth'; from = '[void](Note-HeadPlcEStopEvent ''y2_unlinked'')'; to = '(Note-HeadPlcEStopEvent ''y2_unlinked'')'
        probe = { $r = Invoke-HealthCase 'y2_unlinked'; (Test-NoProxyResultIn $r.out) -and (Test-Marked $r.marks 'y2_unlinked') } },
    @{ label = 'test-gantry-health-alarm'; fn = 'Test-GantryHealth'; from = '[void](Note-HeadPlcEStopEvent ''axis_alarm'')'; to = '(Note-HeadPlcEStopEvent ''axis_alarm'')'
        probe = { $r = Invoke-HealthCase 'axis_alarm'; (Test-NoProxyResultIn $r.out) -and (Test-Marked $r.marks 'axis_alarm') } },
    @{ label = 'sync-zmc-lost-stops'; fn = 'Sync-Hardware-State'; from = ('[void](Note-HeadPlcEStopEvent ''zmc_lost'') } catch { } }' + $nl + '            Enter-SafeState "ZMC connection lost'); to = ('(Note-HeadPlcEStopEvent ''zmc_lost'') } catch { } }' + $nl + '            Enter-SafeState "ZMC connection lost')
        probe = { $r = Invoke-SyncCase 'zmc_lost_stops'; (Test-NoProxyResultIn $r.out) -and (Test-Marked $r.marks 'zmc_lost') } },
    @{ label = 'sync-zmc-lost-flag'; fn = 'Sync-Hardware-State'; from = ('[void](Note-HeadPlcEStopEvent ''zmc_lost'') } catch { } }' + $nl + '            $machineState.gantry_enabled = $false'); to = ('(Note-HeadPlcEStopEvent ''zmc_lost'') } catch { } }' + $nl + '            $machineState.gantry_enabled = $false')
        probe = { $r = Invoke-SyncCase 'zmc_lost_flag'; (Test-NoProxyResultIn $r.out) -and (Test-Marked $r.marks 'zmc_lost') } },
    @{ label = 'sync-zmc-not-answering'; fn = 'Sync-Hardware-State'; from = '[void](Note-HeadPlcEStopEvent ''zmc_not_answering'')'; to = '(Note-HeadPlcEStopEvent ''zmc_not_answering'')'
        probe = { $r = Invoke-SyncCase 'zmc_not_answering'; (Test-NoProxyResultIn $r.out) -and (Test-Marked $r.marks 'zmc_not_answering') } },
    @{ label = 'sync-zmc-restarted'; fn = 'Sync-Hardware-State'; from = '[void](Note-HeadPlcEStopEvent ''zmc_restarted'')'; to = '(Note-HeadPlcEStopEvent ''zmc_restarted'')'
        probe = { $r = Invoke-SyncCase 'zmc_restarted'; (Test-NoProxyResultIn $r.out) -and (Test-Marked $r.marks 'zmc_restarted') } }
)
foreach ($u in $unvoid) {
    Test-MutantW ('proxy-result-not-voided-' + $u.label) $u.fn $u.from $u.to @( @{ name = 'the-pipeline-holds-no-proxy-result'; run = $u.probe } )
}

# ============ (3) r1-28: the token state ends with the sidecar, and a grant nobody owns is released ============
function Get-TokState {
    $gt = $script:gantryToken
    $hl = $script:headLink
    return @{ tokId = [long]$gt.tokId; held = [bool]$gt.held; orphan = [long]$gt.orphan; answers = @($hl.tokenAnswers.Keys).Count; linkUp = [bool]$hl.linkUp; stNull = ($null -eq $hl.st) }
}
function Test-TokClean($s) { return (($s.tokId -eq 0) -and (-not $s.held) -and ($s.orphan -eq -1) -and ($s.answers -eq 0) -and (-not $s.linkUp) -and $s.stNull) }

# A TOK is out (really sent: the fake has answered it, the answer is not yet read), G is held, and an unread answer sits in the link's table; then the sidecar ends.
function Invoke-SidecarEndCase([string]$how) {
    New-World @{}
    Invoke-SimTicks 3
    $script:gantryToken.held = $false
    $script:gantryToken.orphan = [long]-1
    $sent = Send-GantryTokRequest
    if ($sent -cne 'sent') { throw ('the TOK was not sent: ' + $sent) }
    $script:gantryToken.held = $true
    $script:gantryToken.gepoch = [long]4
    $script:headLink.tokenAnswers['99'] = @{ verb = 'GRANT'; fields = @{ id = '99'; gepoch = '4' } }
    $script:headLink.linkUp = $true
    $before = Get-TokState
    if ($how -ceq 'stop') {
        [void](Stop-HeadLinkSidecar 0)
    } else {
        # The start fails at its process (the sidecar is not started in a test), after the part that clears the old session.
        function Read-HeadLinkConfig($file) { return @{} }
        function Start-HeadLinkProcess($dir, $cfg) { return @{ ok = $false; why = 'a test: no process is started' } }
        $script:headLink.sup.status = 'up'
        Start-HeadLinkSidecar $false
    }
    return @{ before = $before; after = (Get-TokState) }
}
foreach ($how in @('stop', 'start')) {
    $r = Invoke-SidecarEndCase $how
    Check (($r.before.tokId -gt 0) -and $r.before.held -and ($r.before.answers -ge 1) -and $r.before.linkUp) ('(3) r1-28: before the sidecar''s ' + $how + ' a TOK is out (id ' + $r.before.tokId + '), G is held, an answer is unread and the link is up')
    Check (Test-TokClean $r.after) ('(3) r1-28: after the sidecar''s ' + $how + ' the token state is clear: no TOK out, no G held, no orphan, no unread answer, the link not up, no ST (' + (($r.after.GetEnumerator() | Sort-Object Name | ForEach-Object { $_.Name + '=' + $_.Value }) -join ' ') + ')')
}

# The grant of a TOK whose state was reset (the link flapped with the TOK out) is the sidecar holding G with no owner: it is released with a REL.
function Invoke-OrphanGrantCase {
    New-World @{}
    Invoke-SimTicks 3
    $script:gantryToken.held = $false
    $script:gantryToken.orphan = [long]-1
    $sent = Send-GantryTokRequest
    if ($sent -cne 'sent') { throw ('the TOK was not sent: ' + $sent) }
    $heldAtFake = [bool]$script:hpsim.held
    Reset-GantryTokenState
    Invoke-SimTicks 3
    $rels = @(Get-HeadPlcSimRx | Where-Object { ([string]$_).StartsWith('REL ') })
    return @{ fakeHeldBefore = $heldAtFake; fakeHeldAfter = [bool]$script:hpsim.held; rels = $rels.Count; tok = (Get-TokState) }
}
$og = Invoke-OrphanGrantCase
Check ($og.fakeHeldBefore -and (-not $og.fakeHeldAfter) -and ($og.rels -ge 1)) ('(3) r1-28: a GRANT that arrives for a TOK the state no longer holds is released with a REL by the tick (the fake held G before: ' + $og.fakeHeldBefore + ', after: ' + $og.fakeHeldAfter + ', REL lines sent: ' + $og.rels + ')')
Check (($og.tok.tokId -eq 0) -and (-not $og.tok.held) -and ($og.tok.answers -eq 0)) '(3) r1-28: ... and the table of answers is empty and nothing is held on the server'
# The normal path is unchanged: a TOK that is still wanted claims its GRANT (it is held, then released by the tick once the gantry is attested idle), and no orphan is recorded.
function Invoke-ClaimedGrantCase {
    New-World @{}
    Invoke-SimTicks 3
    $script:gantryToken.held = $false
    $script:gantryToken.orphan = [long]-1
    $sent = Send-GantryTokRequest
    if ($sent -cne 'sent') { throw ('the TOK was not sent: ' + $sent) }
    $stops0 = [long]$script:gantryToken.stops
    $seenHeld = $false; $seenOrphan = $false
    # Until the fake no longer holds G (the tick releases it once the gantry is attested idle and settled), or 600 ticks.
    for ($i = 0; $i -lt 600; $i++) {
        Invoke-SimTick
        if ([bool]$script:gantryToken.held) { $seenHeld = $true }
        if ([long]$script:gantryToken.orphan -ge 0) { $seenOrphan = $true }
        if ($seenHeld -and (-not [bool]$script:gantryToken.held) -and (-not [bool]$script:hpsim.held)) { break }
    }
    return @{ seenOrphan = $seenOrphan; seenHeld = $seenHeld; fakeHeld = [bool]$script:hpsim.held; answers = @($script:headLink.tokenAnswers.Keys).Count }
}
$cg = Invoke-ClaimedGrantCase
Check ($cg.seenHeld -and (-not $cg.seenOrphan) -and (-not $cg.fakeHeld) -and ($cg.answers -eq 0)) ('(3) r1-28 guard: a GRANT for a TOK the state still holds is claimed, not orphaned, and G is released after it (orphan seen ' + $cg.seenOrphan + ', held seen ' + $cg.seenHeld + ', the fake holds G ' + $cg.fakeHeld + ', unread answers ' + $cg.answers + ')')
# An unowned DENY is dropped; nothing is recorded for it.
function Invoke-UnownedDenyCase {
    New-World @{}
    $script:gantryToken.tokId = [long]0
    $script:gantryToken.orphan = [long]-1
    $script:headLink.tokenAnswers['12'] = @{ verb = 'DENY'; fields = @{ id = '12'; why = 'z_not_up' } }
    $a = Read-GantryTokAnswer
    return @{ a = [string]$a; tok = (Get-TokState) }
}
$ud = Invoke-UnownedDenyCase
Check (([string]$ud.a -ceq '') -and ($ud.tok.answers -eq 0) -and ($ud.tok.orphan -eq -1)) '(3) r1-28 guard: an answer that is a DENY for a TOK nobody holds is dropped and records no orphan'

# --- mutants of section (3)
$resetCall = 'if ($null -ne ${function:Reset-GantryTokenState}) { try { Reset-GantryTokenState } catch { } }'
Test-MutantW 'sidecar-stop-keeps-the-token-state' 'Stop-HeadLinkSidecar' $resetCall '$null = 0' @(
    @{ name = 'the-tok-out-and-the-held-g-are-gone-after-a-stop'; run = { $r = Invoke-SidecarEndCase 'stop'; Test-TokClean $r.after } }
)
Test-MutantW 'sidecar-stop-keeps-the-answers' 'Stop-HeadLinkSidecar' '$hl.tokenAnswers = @{}' '$null = 0' @(
    @{ name = 'the-unread-answers-are-gone-after-a-stop'; run = { $r = Invoke-SidecarEndCase 'stop'; $r.after.answers -eq 0 } }
)
Test-MutantW 'sidecar-start-keeps-the-token-state' 'Start-HeadLinkSidecar' $resetCall '$null = 0' @(
    @{ name = 'the-tok-out-and-the-held-g-are-gone-after-a-start'; run = { $r = Invoke-SidecarEndCase 'start'; Test-TokClean $r.after } }
)
Test-MutantW 'sidecar-start-keeps-the-answers' 'Start-HeadLinkSidecar' '$hl.tokenAnswers = @{}' '$null = 0' @(
    @{ name = 'the-unread-answers-are-gone-after-a-start'; run = { $r = Invoke-SidecarEndCase 'start'; $r.after.answers -eq 0 } }
)
Test-MutantW 'sidecar-start-keeps-link-up' 'Start-HeadLinkSidecar' '$hl.linkUp = $false' '$null = 0' @(
    @{ name = 'the-link-is-not-up-and-has-no-st-after-a-start'; run = { $r = Invoke-SidecarEndCase 'start'; Test-TokClean $r.after } }
)
Test-MutantW 'unowned-grant-is-not-recorded' 'Read-GantryTokAnswer' 'if ([regex]::IsMatch($ugs, ''^[0-9]{1,18}$'')) { $gt.orphan = [long]$ugs;' 'if ($false) { $gt.orphan = [long]$ugs;' @(
    @{ name = 'a-grant-for-no-tok-is-released'; run = { $r = Invoke-OrphanGrantCase; $r.fakeHeldBefore -and (-not $r.fakeHeldAfter) } }
)

# ============ (4) r1-51, g1-26: nozzles the head PLC does not count ============
# r1-51: the strict belief of a nozzle outside 1 to 8, in the function itself and in the loops over headCfg.nozzle_count.
function Invoke-BeliefCase([int]$count) {
    New-World @{}
    Invoke-SimTicks 6
    $keep = $script:headCfg.nozzle_count
    $script:headCfg.nozzle_count = $count
    $now = [double](Get-MonoMs)
    $r = @{ any = [bool](Test-AnyNozzleBelievedDown $now); down = @(Get-BelievedDownNozzles $now).Count }
    $script:headCfg.nozzle_count = $keep
    return $r
}
$b8 = Invoke-BeliefCase 8
Check ((-not $b8.any) -and ($b8.down -eq 0)) '(4) r1-51 guard: with the shipped nozzle_count (8) and every nozzle up, no nozzle is believed down'
$b12 = Invoke-BeliefCase 12
Check ($b12.any -and ($b12.down -eq 4)) ('(4) r1-51: a nozzle_count of 12 under a PLC backend: nozzles 9 to 12 (which the PLC does not drive) are believed down, so the loops answer down (' + $b12.down + ' nozzles named)')
function Invoke-BeliefDirect([int]$nozzle) {
    New-World @{}
    Invoke-SimTicks 6
    $fields = $script:headLink.st.fields
    $lim = [double][Math]::Round([double]$motionCfg.z_travel_clear_mm * [double]$headCfg.z_pulses_per_mm)
    return [bool](Test-HeadPlcNozzleBelievedDown $nozzle $fields $script:headLink.tickets $lim $headCfg.z_pulses_per_mm $script:headPlcCfg.z_pulses_per_mm $true)
}
foreach ($nz in @(0, 9, 10, 11, 12)) {
    Check (Invoke-BeliefDirect $nz) ('(4) r1-51: Test-HeadPlcNozzleBelievedDown answers "down" for nozzle ' + $nz + ', which is not on the head PLC, whatever bits the status holds for that index')
}
Check (-not (Invoke-BeliefDirect 1)) '(4) r1-51 guard: nozzle 1, up and counted, is believed up'
Check (-not (Invoke-BeliefDirect 8)) '(4) r1-51 guard: nozzle 8, up and counted, is believed up'

# g1-26: the work gate for a parked nozzle and for one beyond the PLC's eight.
function Invoke-WorkGateCase([int]$n, [string]$backend = 'plc-sim') {
    New-World @{}
    Invoke-SimTicks 6
    $script:headBackend = $backend
    return (Get-NozzleWorkGate $n)
}
foreach ($pn in @(5, 7)) {
    $g = Invoke-WorkGateCase $pn
    Check (($null -ne $g) -and ([string]$g.code -ceq 'nozzle_r8_parked') -and (-not ([string]$g.text).Contains('Reset')) -and ([string]$g.text).Contains('decision 17')) ('(4) g1-26: the work gate refuses the parked nozzle ' + $pn + ' as parked (code ' + [string]$g.code + '), and its words do not send the operator to Reset')
}
foreach ($bn in @(9, 12)) {
    $g = Invoke-WorkGateCase $bn
    Check (($null -ne $g) -and ([string]$g.code -ceq 'nozzle_not_on_plc') -and (-not ([string]$g.text).Contains('Reset')) -and ([string]$g.text).Contains('1 to 8')) ('(4) g1-26: the work gate refuses nozzle ' + $bn + ' as not on the head PLC (code ' + [string]$g.code + '), and its words do not send the operator to Reset')
}
$g1 = Invoke-WorkGateCase 1
Check (($null -eq $g1) -or (([string]$g1.code -cne 'nozzle_r8_parked') -and ([string]$g1.code -cne 'nozzle_not_on_plc'))) '(4) g1-26 guard: nozzle 1 is not refused as parked or as not on the PLC'
$gv = Invoke-WorkGateCase 5 'vendor-udp'
Check (($null -eq $gv) -or (([string]$gv.code -cne 'nozzle_r8_parked') -and ([string]$gv.code -cne 'nozzle_not_on_plc'))) '(4) g1-26 guard: under vendor-udp the gate does not read either test (the vendor path is unchanged)'
# Every other refusal of the plc block still names Reset where Reset helps (an uncounted height of a nozzle on the PLC).
New-World @{}
Invoke-SimTicks 6
$script:headLink.st = $null
$gNoSt = Get-NozzleWorkGate 2
Check (($null -ne $gNoSt) -and ([string]$gNoSt.code -ceq 'nozzle_unconfirmed') -and ([string]$gNoSt.text).Contains('press Reset')) '(4) g1-26 guard: with no status a counted nozzle is still refused as unconfirmed, and that text still says Reset'

# --- mutants of section (4)
Test-MutantW 'belief-reads-nozzles-beyond-the-plc' 'Test-HeadPlcNozzleBelievedDown' 'if (($nozzle -lt 1) -or ($nozzle -gt 8)) { return $true }' '$null = 0' @(
    @{ name = 'a-nozzle-beyond-eight-is-believed-down'; run = { Invoke-BeliefDirect 9 } },
    @{ name = 'the-loops-name-nozzles-nine-to-twelve'; run = { $r = Invoke-BeliefCase 12; $r.any -and ($r.down -eq 4) } }
)
Test-MutantW 'work-gate-lets-a-parked-nozzle-fall-through' 'Get-NozzleWorkGate' 'if (($null -ne ${function:Test-HeadPlcNozzleParked}) -and (Test-HeadPlcNozzleParked $n)) {' 'if ($false) {' @(
    @{ name = 'a-parked-nozzle-is-refused-as-parked'; run = { $g = Invoke-WorkGateCase 5; ($null -ne $g) -and ([string]$g.code -ceq 'nozzle_r8_parked') } }
)
Test-MutantW 'work-gate-lets-a-nozzle-beyond-eight-fall-through' 'Get-NozzleWorkGate' 'if (($n -lt 1) -or ($n -gt 8)) {' 'if ($false) {' @(
    @{ name = 'a-nozzle-beyond-eight-is-refused-as-not-on-the-plc'; run = { $g = Invoke-WorkGateCase 9; ($null -ne $g) -and ([string]$g.code -ceq 'nozzle_not_on_plc') } }
)

# ============ (5) r1-24, r1-53, r1-54: refusals keep their codes, the vacuum valve says what it sent, the wear counters count ============
# The journal's counters are recorded by a stub in the cases that read them: "nozzle:N/metric" per call.
$script:jc = New-Object System.Collections.ArrayList

# r1-24: a Z move refused by the head PLC branch.
function Invoke-ZRefusalCase([int]$noz, [int]$steps, [string]$backend = 'plc-sim') {
    New-World @{}
    $script:headBackend = $backend
    $script:machineState.armed = $false
    $a = [string](Move-NozzleZ $noz $steps)
    return @{ text = $a; code = (Get-NozzleZRefusalCode) }
}
$zr = Invoke-ZRefusalCase 1 -100
Check (($zr.text -like 'Machine is DISARMED*') -and ($zr.code -ceq 'head_plc_not_armed')) ('(5) r1-24: a Z move refused because the machine is not armed gives its code, head_plc_not_armed (text: ' + $zr.text + ')')
# The code of an earlier refusal is not given to a later refusal that has none of its own.
function Invoke-ZStaleCodeCase {
    New-World @{}
    $script:machineState.armed = $false
    [void](Move-NozzleZ 1 -100)
    $first = Get-NozzleZRefusalCode
    $a = [string](Move-NozzleZ 13 -100)
    return @{ first = $first; text = $a; second = (Get-NozzleZRefusalCode) }
}
$zs1 = Invoke-ZStaleCodeCase
Check (($zs1.first -ceq 'head_plc_not_armed') -and ($zs1.text -like '*not fitted*') -and ($zs1.second -ceq '')) '(5) r1-24: a later refusal with no code of its own ("Nozzle 13 is not fitted") does not read the earlier refusal''s code'
$zv = Invoke-ZRefusalCase 13 -100 'vendor-udp'
Check (($zv.text -like '*not fitted*') -and ($zv.code -ceq '')) '(5) r1-24 guard: under vendor-udp a refused Z move has no code (the routes pass the empty code they always passed)'
# The measurement's stroke names the code.
function Invoke-StrokeRefusalCase {
    New-World @{}
    $script:machineState.armed = $false
    $st = Invoke-ZTimingStroke 1 -100 -100
    return @{ st = $st }
}
$sk = Invoke-StrokeRefusalCase
Check (($null -ne $sk.st.refusal) -and ([string]$sk.st.refusal.code -ceq 'head_plc_not_armed')) ('(5) r1-24: the Z timing stroke''s refusal carries the code of the refused Z move (code: ' + [string]$sk.st.refusal.code + ')')
# The executor's z_up / z_down op: a refused move reaches Resolve-RunRefusal with its code.
function Invoke-ZOpRefusalCase([string]$backend, [string]$text, [string]$code) {
    New-World @{}
    $script:headBackend = $backend
    $script:faultCode = ''; $script:faultText = ''
    $saveH = $machineState.z_heights['z_1']
    $machineState.z_heights['z_1'] = 300
    $rr = @{ pick_mode = $false; mode = 'air'; state = 'running'; timers = @{ z_ms = 0.0; move_ms = 0.0; r_ms = 0.0 }; current = $null; r_busy = @{}; hold_since_ms = $null }
    $op = @{ k = 'z_up'; n = 1; ref = 'R1-1'; label = 'raise'; feeder = 3; row = @{ board_k = 0 } }
    $textL = $text; $codeL = $code
    $out = @(& {
        function Move-NozzleZ([int]$noz, [int]$steps) { $script:headPlcLastCode = $codeL; return $textL }
        function Stop-RunFault($rx, [string]$c, [string]$t) { $script:faultCode = $c; $script:faultText = $t }
        Invoke-RunOp $rr $op
    })
    $machineState.z_heights['z_1'] = $saveH
    return @{ out = $out; fault = $script:faultCode }
}
$linkText = 'Head board command not delivered: head_plc_link_down: no status has been read from the head PLC. Nothing was sent.'
$eo = Invoke-ZOpRefusalCase 'plc-sim' $linkText 'head_plc_link_down'
Check ($eo.fault -ceq 'head_plc_link') ('(5) r1-24: a pick or air run whose Z op is refused for a down head link faults as head_plc_link, not by its text as head_unreachable (fault: ' + $eo.fault + ')')
$eo2 = Invoke-ZOpRefusalCase 'plc-sim' 'Z move refused: a probe.' 'head_plc_window'
Check ($eo2.fault -ceq 'head_plc_refused') ('(5) r1-24: another head_plc_* code is the head_plc_refused fault (fault: ' + $eo2.fault + ')')
$eoV = Invoke-ZOpRefusalCase 'vendor-udp' 'Head board command not delivered: the Z datagram for nozzle 1 could not be sent.' ''
Check ($eoV.fault -ceq 'frame_not_sent') ('(5) r1-24 guard: under vendor-udp the text still decides (fault: ' + $eoV.fault + ')')
# The two routes, which cannot be run here, pass the code: pinned in the server's text.
$zToIdx = $server.IndexOf('if ($urlPath -eq "/api/head/z-to") {')
$zIdx = $server.IndexOf('if ($urlPath -eq "/api/head/z") {')
$zToText = $server.Substring($zToIdx, [Math]::Min(3500, $server.Length - $zToIdx))
$zText = $server.Substring($zIdx, [Math]::Min(2500, $server.Length - $zIdx))
Check (($zToIdx -gt 0) -and $zToText.Contains('if ($why) { Send-Refusal $why (Get-NozzleZRefusalCode); continue }')) '(5) r1-24: /api/head/z-to passes Get-NozzleZRefusalCode to Send-Refusal (text pin: the route cannot be run here)'
Check (($zIdx -gt 0) -and $zText.Contains('if ($why) { Send-Refusal $why (Get-NozzleZRefusalCode); continue }')) '(5) r1-24: /api/head/z passes Get-NozzleZRefusalCode to Send-Refusal (text pin)'

# r1-53: the vacuum valve.
function Invoke-ValveCase([int]$noz, [bool]$on, [string]$backend = 'plc-sim', [int]$count = 12) {
    New-World @{}
    Invoke-SimTicks 3
    $script:headBackend = $backend
    $keep = $headCfg.nozzle_count
    $headCfg.nozzle_count = $count
    $script:jc.Clear()
    $r = & {
        function Get-HeadOutputGate { return $null }
        function Add-JournalCount([string]$item, [string]$metric, [double]$n = 1) { [void]$script:jc.Add($item + '/' + $metric) }
        Set-NozzleVacuum $noz $on
    }
    $headCfg.nozzle_count = $keep
    return @{ r = $r; last = [string]$machineState.last; counts = @($script:jc.ToArray()) }
}
$v9 = Invoke-ValveCase 9 $false
Check (($null -ne $v9.r) -and ([string]$v9.r.code -ceq 'nozzle_not_on_plc') -and (-not ([string]$v9.r.text).Contains('datagram')) -and ([string]$v9.r.text).Contains('nozzle 9 is not on the head PLC')) ('(5) r1-53: nozzle 9 under plc-sim is refused as not on the head PLC, with its code, and not as a failed datagram (text: ' + [string]$v9.r.text + ')')
$v9on = Invoke-ValveCase 9 $true
Check (($null -ne $v9on.r) -and ([string]$v9on.r.code -ceq 'nozzle_not_on_plc') -and ($v9on.counts.Count -eq 0)) '(5) r1-53: ... an open of nozzle 9 too, and no open is counted for it'
$v1 = Invoke-ValveCase 1 $false
Check (($null -eq $v1.r) -and ($v1.last -like '*(head PLC VALVE_SET mask=0x01 ticket *)') -and (-not $v1.last.Contains('Cmd:'))) ('(5) r1-53: a submitted valve write''s note names the VALVE_SET, its mask and its ticket and quotes no frame that was never sent (last: ' + $v1.last + ')')
$v1on = Invoke-ValveCase 3 $true
Check (($null -eq $v1on.r) -and ($v1on.last -like '*VALVE_SET mask=0x04 ticket *') -and ($v1on.counts -ccontains 'nozzle:3/vacuum_open_cmd')) '(5) r1-53: an open of nozzle 3 counts vacuum_open_cmd and names mask 0x04'
# A write the PLC branch refused keeps its reason and its code: the submit is stubbed to refuse.
function Invoke-ValveRefusedCase {
    New-World @{}
    Invoke-SimTicks 3
    $r = & {
        function Get-HeadOutputGate { return $null }
        function Submit-HeadPlcOp($op = $null) { return @{ ok = $false; code = 'head_plc_refused'; why = 'no_link'; ticket = [long]0; state = '' } }
        Set-NozzleVacuum 2 $true
    }
    return @{ r = $r }
}
$vr = Invoke-ValveRefusedCase
Check (($null -ne $vr.r) -and ([string]$vr.r.code -ceq 'head_plc_refused') -and ([string]$vr.r.text -like 'Head PLC command not sent for the vacuum valve of nozzle 2: no_link*') -and (-not ([string]$vr.r.text).Contains('datagram'))) ('(5) r1-53: a valve write the PLC branch refused names its reason and its code (text: ' + [string]$vr.r.text + ')')
# The vendor text and note are unchanged.
function Invoke-VendorValveCase([bool]$fail) {
    New-World @{}
    $script:headBackend = 'vendor-udp'
    $r = & {
        function Get-HeadOutputGate { return $null }
        if ($fail) { function Send-VacuumFrame([int]$n, [bool]$o) { return $false } }
        Set-NozzleVacuum 2 $false
    }
    return @{ r = $r; last = [string]$machineState.last }
}
$vvf = Invoke-VendorValveCase $true
Check (($null -ne $vvf.r) -and ([string]$vvf.r.text -ceq 'Head board command not delivered: the vacuum datagram for nozzle 2 could not be sent.') -and ([string]$vvf.r.code -ceq '')) '(5) r1-53 guard: under vendor-udp a frame that did not leave keeps its text and has no code'
$vvo = Invoke-VendorValveCase $false
Check (($null -eq $vvo.r) -and ($vvo.last -ceq 'Vacuum Nozzle 2: OFF (Cmd: 002q)')) ('(5) r1-53 guard: under vendor-udp the note still quotes the frame (last: ' + $vvo.last + ')')
# The all-valves refusal has a code and its opens are counted (r1-54).
function Invoke-AllValvesCase([bool]$on, [string]$mode = 'ok', [int]$count = 12) {
    New-World @{}
    Invoke-SimTicks 3
    $keep = $headCfg.nozzle_count
    $headCfg.nozzle_count = $count
    $script:jc.Clear()
    $r = & {
        function Add-JournalCount([string]$item, [string]$metric, [double]$n = 1) { [void]$script:jc.Add($item + '/' + $metric) }
        if ($mode -ceq 'refused') { function Submit-HeadPlcOp($op = $null) { return @{ ok = $false; code = 'head_plc_refused'; why = 'no_link'; ticket = [long]0; state = '' } } }
        if ($mode -ceq 'throws') { function Submit-HeadPlcOp($op = $null) { throw 'a probe' } }
        Set-AllVacuumValvesPlc $on
    }
    $headCfg.nozzle_count = $keep
    return @{ r = $r; counts = @($script:jc.ToArray()) }
}
$av = Invoke-AllValvesCase $true
Check (($null -eq $av.r.refusal) -and ([int]$av.r.nozzles -eq 8) -and ($av.counts.Count -eq 8) -and ($av.counts -ccontains 'nozzle:1/vacuum_open_cmd') -and ($av.counts -ccontains 'nozzle:8/vacuum_open_cmd') -and (-not ($av.counts -ccontains 'nozzle:9/vacuum_open_cmd'))) ('(5) r1-54: the all-valves open under plc counts vacuum_open_cmd for each of the eight nozzles the PLC drives, and for no other (' + $av.counts.Count + ' counts, nozzles ' + $av.r.nozzles + ')')
$avOff = Invoke-AllValvesCase $false
Check (($null -eq $avOff.r.refusal) -and ($avOff.counts.Count -eq 0)) '(5) r1-54 guard: the all-valves close counts nothing'
$avRef = Invoke-AllValvesCase $true 'refused'
Check (($null -ne $avRef.r.refusal) -and ([string]$avRef.r.refusal.code -ceq 'head_plc_refused') -and ([string]$avRef.r.refusal.text -ceq 'Head PLC command not sent for the vacuum valves: no_link.') -and ($avRef.counts.Count -eq 0)) '(5) r1-53: the all-valves refusal carries the op''s code, keeps its text, and counts nothing'
$avThr = Invoke-AllValvesCase $true 'throws'
Check (($null -ne $avThr.r.refusal) -and ([string]$avThr.r.refusal.code -ceq 'head_plc_threw') -and ([string]$avThr.r.refusal.text -like 'Head PLC command not sent for the vacuum valves: the head PLC call threw: a probe*')) '(5) r1-53: a submit that throws is a refusal with the code head_plc_threw'
$avIdx = $server.IndexOf('if ($urlPath -eq "/api/head/all-valves") {')
$avText = $server.Substring($avIdx, [Math]::Min(3000, $server.Length - $avIdx))
Check (($avIdx -gt 0) -and $avText.Contains('$allRes = Set-AllVacuumValvesPlc $on') -and $avText.Contains('Send-Refusal $allRes.refusal.text $allRes.refusal.code')) '(5) r1-53: the all-valves route calls Set-AllVacuumValvesPlc and passes the refusal''s code (text pin: the route cannot be run here)'

# r1-54: z_down_cmd.
function Invoke-ZDownCountCase([int]$steps, [bool]$armed = $true, [int]$startHeight = 0) {
    New-World @{}
    Invoke-SimTicks 3
    $script:machineState.armed = $armed
    $machineState.z_heights['z_1'] = $startHeight
    $script:jc.Clear()
    $a = & {
        function Get-NozzleZDownTokenRefusal([int]$n) { return $null }
        function Add-JournalCount([string]$item, [string]$metric, [double]$n = 1) { [void]$script:jc.Add($item + '/' + $metric) }
        [string](Move-NozzleZPlc 1 $steps)
    }
    return @{ a = $a; counts = @($script:jc.ToArray()) }
}
$zd = Invoke-ZDownCountCase 100
Check (($zd.a -ceq '') -and ($zd.counts -ccontains 'nozzle:1/z_down_cmd')) ('(5) r1-54: a Z-down move the head PLC accepted counts z_down_cmd for its nozzle (answer "' + $zd.a + '", counts: ' + ($zd.counts -join ',') + ')')
$zu = Invoke-ZDownCountCase -100 $true 300
Check ($zd.counts.Count -eq 1) '(5) r1-54 guard: ... exactly once'
Check (($zu.a -ceq '') -and ($zu.counts.Count -eq 0)) ('(5) r1-54 guard: a move up counts nothing (answer "' + $zu.a + '")')
$zn = Invoke-ZDownCountCase 100 $false
Check (($zn.a -like 'Machine is DISARMED*') -and ($zn.counts.Count -eq 0)) '(5) r1-54 guard: a refused move counts nothing'

# --- mutants of section (5)
Test-MutantW 'z-move-does-not-clear-the-code' 'Move-NozzleZ' '$script:headPlcLastCode = ''''' '$null = 0' @(
    @{ name = 'a-refusal-without-a-code-has-no-code'; run = { $s = Invoke-ZStaleCodeCase; ($s.first -ceq 'head_plc_not_armed') -and ($s.second -ceq '') } }
)
Test-MutantW 'refusal-code-reader-answers-nothing' 'Get-NozzleZRefusalCode' 'return [string]$script:headPlcLastCode' 'return ''''' @(
    @{ name = 'a-refused-move-has-its-code'; run = { $z = Invoke-ZRefusalCase 1 -100; $z.code -ceq 'head_plc_not_armed' } }
)
Test-MutantW 'stroke-drops-the-code' 'Invoke-ZTimingStroke' '(Get-NozzleZRefusalCode)); return $st }' '""); return $st }' @(
    @{ name = 'the-strokes-refusal-has-the-code'; run = { $s = Invoke-StrokeRefusalCase; ($null -ne $s.st.refusal) -and ([string]$s.st.refusal.code -ceq 'head_plc_not_armed') } }
)
Test-MutantW 'executor-drops-the-code' 'Invoke-RunOp' 'if ($zrc -ne '''') { return (Resolve-RunRefusal $r (New-ActuatorRefusal $why $zrc)) }' '' @(
    @{ name = 'a-link-down-z-op-is-a-head-plc-link-fault'; run = { $e = Invoke-ZOpRefusalCase 'plc-sim' $linkText 'head_plc_link_down'; $e.fault -ceq 'head_plc_link' } }
)
Test-MutantW 'valve-refusal-has-no-code-for-nozzle-9' 'Send-HeadPlcValve' '$script:headPlcLastCode = ''nozzle_not_on_plc''' '$null = 0' @(
    @{ name = 'nozzle-9-has-its-code'; run = { $v = Invoke-ValveCase 9 $false; ($null -ne $v.r) -and ([string]$v.r.code -ceq 'nozzle_not_on_plc') } }
)
Test-MutantW 'valve-refusal-is-a-datagram-failure' 'Set-NozzleVacuum' '"Head PLC command not sent for the vacuum valve of nozzle ${noz}: "' '"Head board command not delivered: the vacuum datagram for nozzle ${noz}: "' @(
    @{ name = 'the-refusal-is-not-a-datagram-failure'; run = { $v = Invoke-ValveCase 9 $false; ($null -ne $v.r) -and (-not ([string]$v.r.text).Contains('datagram')) } }
)
Test-MutantW 'valve-note-quotes-the-vendor-frame' 'Set-NozzleVacuum' '$cmdNote = [string]$script:headPlcLastValveNote' '$cmdNote = $cmdNote' @(
    @{ name = 'the-note-names-the-valve-set'; run = { $v = Invoke-ValveCase 1 $false; ($v.last -like '*VALVE_SET mask=0x01 ticket *') -and (-not $v.last.Contains('Cmd:')) } }
)
Test-MutantW 'all-valves-counts-no-opens' 'Set-AllVacuumValvesPlc' 'try { [void](Add-JournalCount ("nozzle:" + $n) "vacuum_open_cmd") } catch { }' '$null = 0' @(
    @{ name = 'eight-opens-are-counted'; run = { $a = Invoke-AllValvesCase $true; $a.counts.Count -eq 8 } }
)
Test-MutantW 'all-valves-refusal-has-no-code' 'Set-AllVacuumValvesPlc' '$code = [string]$allRes.code' '$code = ''''' @(
    @{ name = 'the-refusal-has-the-ops-code'; run = { $a = Invoke-AllValvesCase $true 'refused'; ($null -ne $a.r.refusal) -and ([string]$a.r.refusal.code -ceq 'head_plc_refused') } }
)
Test-MutantW 'z-down-is-not-counted' 'Move-NozzleZPlc' 'if ($steps -gt 0) { try { [void](Add-JournalCount ("nozzle:" + $noz) "z_down_cmd") } catch { } }' '$null = 0' @(
    @{ name = 'a-z-down-is-counted'; run = { $c = Invoke-ZDownCountCase 100; $c.counts -ccontains 'nozzle:1/z_down_cmd' } }
)
Test-MutantW 'z-up-is-counted-as-a-down' 'Move-NozzleZPlc' 'if ($steps -gt 0) { try { [void](Add-JournalCount' 'if ($true) { try { [void](Add-JournalCount' @(
    @{ name = 'a-z-up-is-not-counted'; run = { $c = Invoke-ZDownCountCase -100 $true 300; ($c.a -ceq '') -and ($c.counts.Count -eq 0) } }
)

# ============ (6) r1-57, g1-15: the executor's wait for G, and how it ends ============
# A z_down op on a synthetic run, G held, the op's wait having begun $waitedMs ago, with the settle time $settleMs.
function Invoke-TokenWaitCase([double]$settleMs, [double]$waitedMs) {
    New-World @{}
    $script:headPlcCfg.gantry_settle_ms = $settleMs
    $script:gantryToken.held = $true
    $script:faultCode = ''; $script:faultText = ''
    $rr = @{ pick_mode = $false; mode = 'air'; state = 'running'; timers = @{ z_ms = 0.0; move_ms = 0.0; r_ms = 0.0 }; current = $null; r_busy = @{}; hold_since_ms = $null; z_ppm = 100.0 }
    $now = [double](Get-MonoMs)
    $op = @{ k = 'z_down'; n = 1; ref = 'R1-1'; label = 'lower'; feeder = 3; mm = 5.0; row = @{ board_k = 0 }; token_since_ms = ($now - $waitedMs) }
    $machineState.z_heights['z_1'] = 0
    $out = @(& {
        function Stop-RunFault($rx, [string]$c, [string]$t) { $script:faultCode = $c; $script:faultText = $t }
        Invoke-RunOp $rr $op
    })
    $script:gantryToken.held = $false
    return @{ out = $out; answer = [string]$out[$out.Count - 1]; fault = $script:faultCode; text = $script:faultText }
}
$tw0 = Invoke-TokenWaitCase 150 1100
Check ($tw0.answer -ceq 'wait') ('(6) g1-15: with the default settle time (150 ms) a Z down that has waited 1100 ms for G still waits (the bound is 1000 + 150; answer ' + $tw0.answer + ')')
$tw1 = Invoke-TokenWaitCase 3000 2500
Check (($tw1.answer -ceq 'wait') -and ($tw1.fault -ceq '')) ('(6) g1-15: with a settle time of 3000 ms a Z down that has waited 2500 ms for G still waits (answer ' + $tw1.answer + ', fault ' + $tw1.fault + ')')
$tw2 = Invoke-TokenWaitCase 3000 4100
Check (($tw2.answer -ceq 'fault') -and ($tw2.fault -ceq 'gantry_token')) ('(6) r1-57: a Z down that has waited past the bound (4000 ms) faults with the code gantry_token, as every other token refusal (answer ' + $tw2.answer + ', fault ' + $tw2.fault + ')')
Check (([string]$tw2.text).StartsWith('The gantry token was not granted (') -and ([string]$tw2.text).Contains('4000 ms') -and ([string]$tw2.text).Contains('stays up') -and ([string]$tw2.text).Contains('Nothing was sent')) ('(6) r1-57: ... its words are the token refusal''s, which the journal''s rule reads, and name the bound it ran out at (' + [string]$tw2.text + ')')
$tw3 = Invoke-TokenWaitCase 150 1200
Check (($tw3.answer -ceq 'fault') -and ($tw3.fault -ceq 'gantry_token')) '(6) r1-57: with the default settle time the bound is 1150 ms: 1200 ms is a fault'
New-World @{}
$script:headPlcCfg.gantry_settle_ms = 3000
Check (([double](Get-GantryZDownWaitMs) -eq 4000.0) -and ([double](Get-GantryTokenWaitMs) -eq 1000.0)) '(6) g1-15: Get-GantryZDownWaitMs is the token wait plus the settle time, and Get-GantryTokenWaitMs itself is still 1000'
# The text of a route's refusal is built from the route's bound.
function Invoke-RouteTextCase {
    New-World @{}
    Invoke-SimTicks 3
    Set-HeadPlcSimSilent $true
    $script:gantryToken.held = $false
    $script:headPlcTokenRouteMs = 450
    $rq = Request-GantryToken
    $script:headPlcTokenRouteMs = 300
    Set-HeadPlcSimSilent $false
    return $rq
}
$rt = Invoke-RouteTextCase
Check (($null -ne $rt) -and ([string]$rt.text -like '*no answer within 450 ms*')) ('(6) g1-15: the route''s "no answer" text is built from the route''s bound, not from 300 (' + [string]$rt.text + ')')

# --- mutants of section (6)
Test-MutantW 'executor-waits-the-token-wait-only' 'Invoke-RunOp' '-le (Get-GantryZDownWaitMs)) { return ''wait'' }' '-le (Get-GantryTokenWaitMs)) { return ''wait'' }' @(
    @{ name = 'a-long-settle-time-is-waited-for'; run = { $t = Invoke-TokenWaitCase 3000 2500; $t.answer -ceq 'wait' } }
)
Test-MutantW 'executor-faults-with-op-refused' 'Invoke-RunOp' 'New-GantryTokenRefusal (''the token was still held or requested ''' 'New-ActuatorRefusal (''gantry_token: the token was still held or requested ''' @(
    @{ name = 'the-timeout-is-a-gantry-token-fault'; run = { $t = Invoke-TokenWaitCase 3000 4100; ($t.fault -ceq 'gantry_token') -and ([string]$t.text).StartsWith('The gantry token was not granted (') } }
)
Test-MutantW 'z-down-wait-leaves-out-the-settle-time' 'Get-GantryZDownWaitMs' '+ [double](Get-GantrySettleMs)' '+ 0.0' @(
    @{ name = 'the-bound-includes-the-settle-time'; run = { New-World @{}; $script:headPlcCfg.gantry_settle_ms = 3000; [double](Get-GantryZDownWaitMs) -eq 4000.0 } }
)
Test-MutantW 'route-text-names-300' 'Request-GantryToken' '(''no answer within '' + [string][int](Get-GantryTokenRouteMs) + '' ms'')' '''no answer within 300 ms''' @(
    @{ name = 'the-route-text-names-its-bound'; run = { $q = Invoke-RouteTextCase; ($null -ne $q) -and ([string]$q.text -like '*no answer within 450 ms*') } }
)

# ============ (7) r1-20, g1-37: what "homed" means after a Reset under a PLC backend ============
function Get-NozzleClauseFor([string]$backend) {
    New-World @{}
    $script:headBackend = $backend
    return @{ clause = [string](Get-HomingNozzleClause); basis = [string](Get-HomingNozzleBasis) }
}
$cp = Get-NozzleClauseFor 'plc-sim'
Check (($cp.basis -ceq 'declared_or_counted') -and $cp.clause.Contains('declared by you (looked at, ticked)') -and $cp.clause.Contains('raised by the PLC count') -and $cp.clause.Contains('no sensor confirmed them') -and (-not $cp.clause.Contains('homed on its sensor'))) ('(7) r1-20: under plc-sim the homing result''s nozzle clause says who confirmed the heights and that no sensor did, and not that every nozzle homed on its sensor (' + $cp.clause.Trim() + ')')
$cb = Get-NozzleClauseFor 'plc-bench'
Check (($cb.basis -ceq 'declared_or_counted') -and (-not $cb.clause.Contains('homed on its sensor'))) '(7) r1-20: ... and under plc-bench'
$cv = Get-NozzleClauseFor 'vendor-udp'
Check (($cv.basis -ceq 'sensor') -and ($cv.clause -ceq ' Every nozzle homed on its sensor.')) '(7) r1-20 guard: under vendor-udp the clause is the vendor''s words, byte for byte'
$cn = Get-NozzleClauseFor ''
Check (($cn.basis -ceq 'sensor') -and ($cn.clause -ceq ' Every nozzle homed on its sensor.')) '(7) r1-20 guard: with no backend set the clause is the vendor''s'
$sensorWords = [regex]::Matches($server, 'Every nozzle homed on its sensor').Count
Check ($sensorWords -eq 1) ('(7) r1-20: the sentence "Every nozzle homed on its sensor" is in the server once, inside Get-HomingNozzleClause (found ' + $sensorWords + ')')
$homeRoute = $server.Substring($server.IndexOf('$machineState.last = ("Homed on the sensors and stopped at X'), 2600)
Check ($homeRoute.Contains('else { Get-HomingNozzleClause }') -and $homeRoute.Contains('nozzle_basis = (Get-HomingNozzleBasis)') -and $homeRoute.Contains('Write-Journal "homing.done"')) '(7) r1-20: the Reset homing route ends its result with Get-HomingNozzleClause and records nozzle_basis in homing.done (text pin: the route cannot be run here)'

# g1-37: the head.reset row.
function Invoke-HeadResetRowCase([string]$backend) {
    New-World @{}
    $script:headBackend = $backend
    $keepJ = $script:journalSync
    $script:journalSync = [pscustomobject]@{ sim = $true }
    $script:simJournal.Clear()
    $hi = @{ ok = $true; msg = 'Head reset done.'; homed = @(1, 2); missing = @(); reset_done = $true; reset_token = 'p'; heard = @(); heard_extra = $null; since_seq = 0; code = '' }
    Write-JournalHeadReset $hi 'homing'
    $script:journalSync = $keepJ
    return @(Get-SimJournal 'head.reset')
}
$hrP = Invoke-HeadResetRowCase 'plc-sim'
Check (($hrP.Count -eq 1) -and ([string]$hrP[0].data.head_backend -ceq 'plc-sim') -and ([string]$hrP[0].data.homed_basis -ceq 'count_zero') -and (@($hrP[0].data.homed).Count -eq 2) -and ([string]$hrP[0].data.via -ceq 'homing')) '(7) g1-37: under plc-sim the head.reset row carries head_backend and homed_basis count_zero, and the key homed is unchanged'
$hrV = Invoke-HeadResetRowCase 'vendor-udp'
Check (($hrV.Count -eq 1) -and ([string]$hrV[0].data.head_backend -ceq 'vendor-udp') -and ([string]$hrV[0].data.homed_basis -ceq 'sensor') -and (@($hrV[0].data.homed).Count -eq 2)) '(7) g1-37: under vendor-udp the row carries head_backend and homed_basis sensor'

# --- mutants of section (7)
Test-MutantW 'homing-clause-keeps-the-sensor-words-under-plc' 'Get-HomingNozzleClause' 'if ((Get-HomingNozzleBasis) -ceq ''declared_or_counted'')' 'if ($false)' @(
    @{ name = 'the-plc-clause-does-not-claim-a-sensor'; run = { $c = Get-NozzleClauseFor 'plc-sim'; (-not $c.clause.Contains('homed on its sensor')) -and $c.clause.Contains('no sensor confirmed them') } }
)
Test-MutantW 'homing-basis-is-always-sensor' 'Get-HomingNozzleBasis' 'return ''declared_or_counted''' 'return ''sensor''' @(
    @{ name = 'the-plc-clause-says-no-sensor-confirmed'; run = { $c = Get-NozzleClauseFor 'plc-sim'; $c.clause.Contains('no sensor confirmed them') -and ($c.basis -ceq 'declared_or_counted') } }
)
Test-MutantW 'head-reset-row-says-sensor-under-plc' 'Write-JournalHeadReset' '{ ''count_zero'' }' '{ ''sensor'' }' @(
    @{ name = 'the-plc-row-says-count-zero'; run = { $h = Invoke-HeadResetRowCase 'plc-sim'; ($h.Count -eq 1) -and ([string]$h[0].data.homed_basis -ceq 'count_zero') } }
)
Test-MutantW 'head-reset-row-has-no-backend' 'Write-JournalHeadReset' 'head_backend = [string]$script:headBackend; ' '' @(
    @{ name = 'the-row-names-its-backend'; run = { $h = Invoke-HeadResetRowCase 'plc-sim'; ($h.Count -eq 1) -and ([string]$h[0].data.head_backend -ceq 'plc-sim') } }
)

# ============ (8) g1-33, r1-50: head.plc_link and head.plc_fault have writers; the stale S9b sentence ============
function Reset-LinkRowState {
    $script:headPlcLinkRowState = $null; $script:headPlcLinkRowAtMs = $null
    $script:headPlcRestartRowAtMs = $null; $script:headPlcRestartRowWrittenMs = $null
    $script:headPlcFaultRowKey = $null; $script:headPlcFaultRowAtMs = $null
    $script:headPlcBootSeen = $null; $script:headPlcBootRowAtMs = $null
}
# $body runs in a world with a dummy journal (Write-Journal is machine_sim's, which keeps the rows) and no link row state.
function Invoke-LinkRowCase([scriptblock]$body) {
    New-World @{}
    Reset-LinkRowState
    $keepJ = $script:journalSync
    $script:journalSync = [pscustomobject]@{ sim = $true }
    $script:simJournal.Clear()
    try { return (& $body) } finally { $script:journalSync = $keepJ }
}
function Set-LinkSt([hashtable]$fields) {
    $script:headLink.st = @{ fields = $fields; ageMs = 0.0; recvMs = [double](Get-MonoMs) }
}
function Get-LinkRows { return @(Get-SimJournal 'head.plc_link') }
function Get-FaultRows { return @(Get-SimJournal 'head.plc_fault') }

# The link state: up and down, each one row, and none for a state that did not change. Disarmed (the usual state during a Reset).
function Invoke-LinkChangeCase {
    return (Invoke-LinkRowCase {
        $hl = $script:headLink
        $hl.linkUp = $false
        Write-JournalHeadPlcLinkRows $false
        $r0 = (Get-LinkRows).Count
        $hl.linkUp = $true; $hl.linkWhy = ''
        Write-JournalHeadPlcLinkRows $false
        Write-JournalHeadPlcLinkRows $false
        $r1 = @(Get-LinkRows)
        $hl.linkUp = $false; $hl.linkWhy = 'sidecar_gone'
        $script:headPlcLinkRowAtMs = [double](Get-MonoMs) - 1500.0
        Write-JournalHeadPlcLinkRows $false
        $r2 = @(Get-LinkRows)
        return @{ r0 = $r0; r1 = $r1; r2 = $r2 }
    })
}
$lc = Invoke-LinkChangeCase
Check ($lc.r0 -eq 0) '(8) g1-33: a link that is down at the start (the state the server begins with) writes no row'
Check (($lc.r1.Count -eq 1) -and ([string]$lc.r1[0].data.event -ceq 'link_up') -and ([string]$lc.r1[0].data.state -ceq 'up') -and ([string]$lc.r1[0].data.was -ceq 'down') -and ($lc.r1[0].data.armed -eq $false)) '(8) g1-33: the link coming up while the machine is NOT armed writes one head.plc_link row (event link_up, was down, armed false), and a second pass with no change writes none'
Check (($lc.r2.Count -eq 2) -and ([string]$lc.r2[1].data.event -ceq 'link_down') -and ([string]$lc.r2[1].data.why -ceq 'sidecar_gone') -and ([string]$lc.r2[1].msg).Contains('sidecar_gone')) '(8) g1-33: the link going down writes a second row that names why, disarmed too'
# Armed: the same rows, with armed true.
$la = Invoke-LinkRowCase { $script:headLink.linkUp = $true; Write-JournalHeadPlcLinkRows $true; return @(Get-LinkRows) }
Check (($la.Count -eq 1) -and ($la[0].data.armed -eq $true)) '(8) g1-33: armed, the row carries armed true'
# Rate limit: a flap inside the minimum interval is one net change, written at the first pass after it.
function Invoke-LinkFlapCase {
    return (Invoke-LinkRowCase {
        $hl = $script:headLink
        $hl.linkUp = $true
        Write-JournalHeadPlcLinkRows $false
        $hl.linkUp = $false; $hl.linkWhy = 'flap'
        Write-JournalHeadPlcLinkRows $false
        $hl.linkUp = $true; $hl.linkWhy = ''
        Write-JournalHeadPlcLinkRows $false
        $afterFlap = (Get-LinkRows).Count
        $hl.linkUp = $false; $hl.linkWhy = 'down again'
        Write-JournalHeadPlcLinkRows $false
        $held = (Get-LinkRows).Count
        $script:headPlcLinkRowAtMs = [double](Get-MonoMs) - 1100.0
        Write-JournalHeadPlcLinkRows $false
        return @{ afterFlap = $afterFlap; held = $held; after = (Get-LinkRows).Count }
    })
}
$lf = Invoke-LinkFlapCase
Check (($lf.afterFlap -eq 1) -and ($lf.held -eq 1) -and ($lf.after -eq 2)) ('(8) g1-33: a link that goes down and up again inside one second writes nothing for the flap, and a change inside the second is held until the second has passed (rows ' + $lf.afterFlap + ', ' + $lf.held + ', ' + $lf.after + ')')
# The sidecar's RESTART line: one row per line.
function Invoke-RestartRowCase {
    return (Invoke-LinkRowCase {
        $hl = $script:headLink
        $hl.linkUp = $false
        $hl.restart = @{ fields = @{ lost = '2'; boot = '5' }; atMs = 1000.0; handled = $false }
        Write-JournalHeadPlcLinkRows $false
        $script:headPlcRestartRowWrittenMs = [double](Get-MonoMs) - 1500.0
        Write-JournalHeadPlcLinkRows $false
        $one = @(Get-LinkRows)
        $script:headPlcRestartRowWrittenMs = [double](Get-MonoMs)
        $hl.restart = @{ fields = @{ boot = '6' }; atMs = 2000.0; handled = $false }
        Write-JournalHeadPlcLinkRows $false
        $early = (Get-LinkRows).Count
        $script:headPlcRestartRowWrittenMs = [double](Get-MonoMs) - 1500.0
        Write-JournalHeadPlcLinkRows $false
        return @{ one = $one; early = $early; two = @(Get-LinkRows) }
    })
}
$rr = Invoke-RestartRowCase
Check (($rr.one.Count -eq 1) -and ([string]$rr.one[0].data.event -ceq 'restart') -and ([string]$rr.one[0].data.fields.lost -ceq '2') -and ($rr.early -eq 1) -and ($rr.two.Count -eq 2) -and ([string]$rr.two[1].data.fields.boot -ceq '6')) '(8) g1-33: a RESTART line the link read writes one head.plc_link row (event restart, with its fields), once, a second line inside the second waits, and is written after it'
# The ST: a fault, a watchdog trip, a boot count that moved. Disarmed.
function Invoke-FaultRowCase {
    return (Invoke-LinkRowCase {
        Set-LinkSt @{ fault = '0'; state = 'IDLE'; cause = 'NONE'; boot = '3'; fcode = '0' }
        Write-JournalHeadPlcLinkRows $false
        $clean = (Get-FaultRows).Count
        Set-LinkSt @{ fault = '7'; state = 'FAULT'; cause = 'NONE'; boot = '3'; fcode = '12' }
        Write-JournalHeadPlcLinkRows $false
        $script:headPlcFaultRowAtMs = [double](Get-MonoMs) - 1500.0
        Write-JournalHeadPlcLinkRows $false
        $one = @(Get-FaultRows)
        # Back to clean, then the same fault again after the second: a new row.
        Set-LinkSt @{ fault = '0'; state = 'IDLE'; cause = 'NONE'; boot = '3'; fcode = '0' }
        Write-JournalHeadPlcLinkRows $false
        $script:headPlcFaultRowAtMs = [double](Get-MonoMs) - 1500.0
        Set-LinkSt @{ fault = '7'; state = 'FAULT'; cause = 'NONE'; boot = '3'; fcode = '12' }
        Write-JournalHeadPlcLinkRows $false
        return @{ clean = $clean; one = $one; two = @(Get-FaultRows) }
    })
}
$fr = Invoke-FaultRowCase
Check (($fr.clean -eq 0) -and ($fr.one.Count -eq 1) -and ([long]$fr.one[0].data.fault -eq 7) -and ([string]$fr.one[0].data.event -ceq 'fault') -and ($fr.one[0].data.armed -eq $false) -and ($fr.two.Count -eq 2)) '(8) g1-33: an ST that names a fault, read while the machine is NOT armed, writes one head.plc_fault row (once, not on each pass), and the same fault after a clean reading writes another'
$trip = Invoke-LinkRowCase { Set-LinkSt @{ fault = '0'; state = 'WDOG_TRIPPED'; cause = 'WATCHDOG'; boot = '3'; fcode = '0' }; Write-JournalHeadPlcLinkRows $false; return @(Get-FaultRows) }
Check (($trip.Count -eq 1) -and ([string]$trip[0].msg).Contains('watchdog trip')) '(8) g1-33: a watchdog trip with no fault code writes a head.plc_fault row that says watchdog trip'
$latched = Invoke-LinkRowCase { Set-LinkSt @{ fault = '0'; state = 'STOP_LATCHED'; cause = 'SERVER'; boot = '3'; fcode = '0' }; Write-JournalHeadPlcLinkRows $false; return @(Get-FaultRows) }
Check ($latched.Count -eq 0) '(8) g1-33 guard: STOP_LATCHED alone (what a stop this server took leaves) is not a fault and writes no row'
function Invoke-BootRowCase {
    return (Invoke-LinkRowCase {
        Set-LinkSt @{ fault = '0'; state = 'IDLE'; cause = 'NONE'; boot = '3'; fcode = '0' }
        Write-JournalHeadPlcLinkRows $false
        $base = (Get-FaultRows).Count
        Set-LinkSt @{ fault = '0'; state = 'IDLE'; cause = 'NONE'; boot = '4'; fcode = '0' }
        Write-JournalHeadPlcLinkRows $false
        Write-JournalHeadPlcLinkRows $false
        return @{ base = $base; rows = @(Get-FaultRows) }
    })
}
$br = Invoke-BootRowCase
Check (($br.base -eq 0) -and ($br.rows.Count -eq 1) -and ([string]$br.rows[0].data.event -ceq 'boot_count_changed') -and ([long]$br.rows[0].data.boot_was -eq 3) -and ([long]$br.rows[0].data.boot -eq 4) -and ($br.rows[0].data.armed -eq $false)) '(8) g1-33: the first ST sets the boot baseline and writes nothing; a BOOT_COUNT that is not the last one seen writes one head.plc_fault row, disarmed'
# Under vendor-udp nothing is written.
$vu = Invoke-LinkRowCase { $script:headBackend = 'vendor-udp'; $script:headLink.linkUp = $true; Set-LinkSt @{ fault = '9'; state = 'FAULT'; cause = 'NONE'; boot = '3'; fcode = '1' }; Write-JournalHeadPlcLinkRows $false; $n = (Get-LinkRows).Count + (Get-FaultRows).Count; $script:headBackend = 'plc-sim'; return $n }
Check ($vu -eq 0) '(8) g1-33 guard: under vendor-udp the writer writes nothing'
# The tick: Update-HeadPlcLink writes the row (end to end, against the fake sidecar), and does not raise anything for a disarmed machine.
function Invoke-TickLinkRowCase {
    New-World @{}
    Reset-LinkRowState
    $keepJ = $script:journalSync
    $script:journalSync = [pscustomobject]@{ sim = $true }
    $script:simJournal.Clear()
    try {
        Invoke-SimTicks 3
        return @{ rows = @(Get-LinkRows); up = [bool]$script:headLink.linkUp; armed = [bool]$script:machineState.armed }
    } finally { $script:journalSync = $keepJ }
}
$tk = Invoke-TickLinkRowCase
Check ($tk.up -and (-not $tk.armed) -and ($tk.rows.Count -ge 1) -and ([string]$tk.rows[0].data.event -ceq 'link_up')) ('(8) g1-33: the tick writes the link_up row on its own while the machine is disarmed (rows ' + $tk.rows.Count + ')')
# Every registered head.plc_* kind has a writer.
$jsText = [System.IO.File]::ReadAllText((Join-Path $Root 'journal_store.py'), [System.Text.Encoding]::UTF8)
$plcKinds = @([regex]::Matches($jsText, '\("(head\.plc_[a-z_]+)"') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
$headText = [System.IO.File]::ReadAllText($headPath, [System.Text.Encoding]::UTF8)
$unwritten = @($plcKinds | Where-Object { (-not $server.Contains('Write-Journal "' + $_ + '"')) -and (-not $headText.Contains('Write-Journal "' + $_ + '"')) })
Check (($plcKinds.Count -ge 3) -and ($unwritten.Count -eq 0)) ('(8) g1-33: every head.plc_* kind that journal_store.py registers (' + ($plcKinds -join ', ') + ') has a Write-Journal writer in the server or headplc.ps1 (without: ' + ($unwritten -join ', ') + ')')
$tickBody = [string](Get-FunctionTextAny 'Update-HeadPlcLink')
Check ($tickBody.Contains('Write-JournalHeadPlcLinkRows ([bool]$machineState.armed)') -and ($tickBody.IndexOf('Write-JournalHeadPlcLinkRows') -lt $tickBody.IndexOf('Enter-HeadPlcSafeState $cause'))) '(8) g1-33: the tick calls the writer before it enters the safe state, armed or not (text pin)'

# r1-50 (text only, no mutant): the S9b header no longer says a Z down is refused until step S10, and says what the gate keys on.
$s9b = $server.Substring($server.IndexOf('# ---- Step S9b: the head PLC''s Z move'), 1800)
Check ((-not $s9b.Contains('is refused with')) -and (-not $s9b.Contains('until step S10.')) -and $s9b.Contains('Get-NozzleZDownTokenRefusal') -and $s9b.Contains('host step sign')) '(8) r1-50: the S9b header comment of Move-NozzleZPlc no longer says a Z down is refused with gantry_token until step S10, and names the gate and the host step sign it keys on (text only: the test fails on the old comment)'

# --- mutants of section (8)
Test-MutantW 'link-rows-never-written' 'Write-JournalHeadPlcLinkRows' 'if (($cur -cne $was) -and' 'if ($false -and' @(
    @{ name = 'a-link-change-is-written'; run = { $r = Invoke-LinkRowCase { $script:headLink.linkUp = $true; Write-JournalHeadPlcLinkRows $false; return @(Get-LinkRows) }; $r.Count -eq 1 } }
)
Test-MutantW 'link-rows-only-when-armed' 'Write-JournalHeadPlcLinkRows' 'if ($null -eq $journalSync) { return }' 'if (($null -eq $journalSync) -or (-not $armed)) { return }' @(
    @{ name = 'a-disarmed-link-change-is-written'; run = { $r = Invoke-LinkRowCase { $script:headLink.linkUp = $true; Write-JournalHeadPlcLinkRows $false; return @(Get-LinkRows) }; $r.Count -eq 1 } }
)
Test-MutantW 'link-rows-not-rate-limited' 'Write-JournalHeadPlcLinkRows' '(($lastAt -lt 0) -or (($now - $lastAt) -ge $minMs))' '$true' @(
    @{ name = 'a-flap-inside-the-second-writes-no-extra-row'; run = { $f = Invoke-LinkFlapCase; ($f.held -eq 1) -and ($f.after -eq 2) } }
)
Test-MutantW 'restart-lines-never-written' 'Write-JournalHeadPlcLinkRows' 'if (($rsAt -ne $seenAt) -and' 'if ($false -and' @(
    @{ name = 'a-restart-line-is-written'; run = { $r = Invoke-RestartRowCase; $r.one.Count -eq 1 } }
)
Test-MutantW 'restart-row-repeats' 'Write-JournalHeadPlcLinkRows' '$script:headPlcRestartRowAtMs = $rsAt' '$script:headPlcRestartRowAtMs = $null' @(
    @{ name = 'a-restart-line-is-written-once'; run = { $r = Invoke-RestartRowCase; $r.one.Count -eq 1 } }
)
Test-MutantW 'a-stop-latch-is-a-fault' 'Write-JournalHeadPlcLinkRows' 'if (($fault -ne 0) -or $tripped) {' 'if (($fault -ne 0) -or $tripped -or ($state -ceq ''STOP_LATCHED'')) {' @(
    @{ name = 'a-latched-stop-is-not-a-fault'; run = { $l = Invoke-LinkRowCase { Set-LinkSt @{ fault = '0'; state = 'STOP_LATCHED'; cause = 'SERVER'; boot = '3'; fcode = '0' }; Write-JournalHeadPlcLinkRows $false; return @(Get-FaultRows) }; $l.Count -eq 0 } }
)
Test-MutantW 'a-fault-is-never-written' 'Write-JournalHeadPlcLinkRows' 'if ($key -cne $lastKey) {' 'if ($false) {' @(
    @{ name = 'a-fault-is-written'; run = { $r = Invoke-FaultRowCase; $r.one.Count -eq 1 } }
)
Test-MutantW 'a-fault-row-on-every-pass' 'Write-JournalHeadPlcLinkRows' '$script:headPlcFaultRowKey = $key' '$script:headPlcFaultRowKey = $lastKey' @(
    @{ name = 'a-fault-is-written-once'; run = { $r = Invoke-FaultRowCase; $r.one.Count -eq 1 } }
)
Test-MutantW 'a-boot-change-is-never-written' 'Write-JournalHeadPlcLinkRows' 'if (($seenBoot -ge 0) -and ($boot -ne $seenBoot)) {' 'if ($false) {' @(
    @{ name = 'a-boot-count-change-is-written'; run = { $b = Invoke-BootRowCase; $b.rows.Count -eq 1 } }
)
Test-MutantW 'the-tick-does-not-write-the-rows' 'Update-HeadPlcLink' 'try { Write-JournalHeadPlcLinkRows ([bool]$machineState.armed) } catch { }' '$null = 0' @(
    @{ name = 'the-tick-writes-the-link-up-row'; run = { $t = Invoke-TickLinkRowCase; $t.rows.Count -ge 1 } }
)

# ============ (9) g1-37: head.reset_declared names its route in head.reset's words ============
function Invoke-DeclaredRouteCase([string]$via) {
    return (Invoke-LinkRowCase {
        $script:headBackend = 'plc-sim'
        $hi = @{ journal = @{ text = 'Head PLC reset: declared 1 at the top (SET_COUNT 0).'; data = @{ via = $via; declared = @(1) } } }
        Write-JournalHeadResetDeclared $hi
        return @(Get-SimJournal 'head.reset_declared')
    })
}
$dr = Invoke-DeclaredRouteCase 'reset'
Check (($dr.Count -eq 1) -and ([string]$dr[0].data.via -ceq 'reset') -and ([string]$dr[0].data.route -ceq 'homing')) '(9) g1-37: a head.reset_declared row from the Reset homing cycle keeps its via (reset) and says route homing, the word head.reset uses'
$dz = Invoke-DeclaredRouteCase 'z-home'
Check (($dz.Count -eq 1) -and ([string]$dz[0].data.via -ceq 'z-home') -and ([string]$dz[0].data.route -ceq 'api/head/z-home')) '(9) g1-37: ... and one from /api/head/z-home says route api/head/z-home'
Test-MutantW 'declared-row-has-no-route' 'Write-JournalHeadResetDeclared' '$rd[''route''] = $rt' '$null = $rt' @(
    @{ name = 'the-declared-row-has-a-route'; run = { $d = Invoke-DeclaredRouteCase 'reset'; ($d.Count -eq 1) -and ([string]$d[0].data.route -ceq 'homing') } }
)
Test-MutantW 'declared-route-for-z-home-is-homing' 'Write-JournalHeadResetDeclared' 'elseif ([string]$rd[''via''] -ceq ''z-home'') { $rt = ''api/head/z-home'' }' 'elseif ([string]$rd[''via''] -ceq ''z-home'') { $rt = ''homing'' }' @(
    @{ name = 'z-home-is-its-own-route'; run = { $d = Invoke-DeclaredRouteCase 'z-home'; ($d.Count -eq 1) -and ([string]$d[0].data.route -ceq 'api/head/z-home') } }
)

# ============ (10) r1-42: the HL1 socket sets NoDelay ============
function Invoke-NoDelayCase {
    $lsn = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback), 0
    $lsn.Start()
    $port = [int]$lsn.LocalEndpoint.Port
    $sock = $null
    try {
        $sock = Connect-HeadLinkSocket $port 2000
        if ($null -eq $sock) { return $null }
        return [bool]$sock.NoDelay
    } finally {
        if ($null -ne $sock) { try { $sock.Close() } catch { } }
        try { $lsn.Stop() } catch { }
    }
}
$nd = Invoke-NoDelayCase
Check ($nd -eq $true) ('(10) r1-42: the server''s HL1 socket (Connect-HeadLinkSocket, against a loopback listener of this process) has NoDelay set (got ' + $nd + ')')
Test-MutantW 'hl1-socket-has-nagle' 'Connect-HeadLinkSocket' 'try { $sock.NoDelay = $true } catch { }' '$null = 0' @(
    @{ name = 'the-socket-has-no-delay'; run = { (Invoke-NoDelayCase) -eq $true } }
)

# ============ (11) regression review rank 14 (server-02): the gantry token refusal names the party that waits ============
# docs/SAFETY-RESIDUALS.md, 2026-11-06, "regression review fixes: server". New-GantryTokenRefusal ended every refusal with "A gantry move waits until every Z is up and no
# Z is moving", also when it was the executor's Z down that timed out waiting for G, where the sentence names the opposite party. It takes a second argument now, the side: 'z_down'
# gives the Z down's sentence, anything else (or nothing) the gantry move's, byte for byte. The code gantry_token and the opening words (which journal_store.py's rule reads)
# are the same for both. GUARDS (they hold on the old code and on the fix): the move side's exact text, its code, the opening words. Every other check is meant to fail on the old code.
$script:rk14Move = 'A gantry move waits until every Z is up and no Z is moving. Nothing was sent.'
$script:rk14Down = 'A Z down waits until the gantry is idle and G is released. Nothing was sent.'
function Get-TokenRefusalFor([string]$why, [string]$side) {
    try {
        if ($side -ceq '') { return (New-GantryTokenRefusal $why) }
        return (New-GantryTokenRefusal $why $side)
    } catch { return $null }
}
$tr0 = Get-TokenRefusalFor 'x' ''
Check (($null -ne $tr0) -and ([string]$tr0.code -ceq 'gantry_token') -and ([string]$tr0.text -ceq ('The gantry token was not granted (x). ' + $script:rk14Move))) ('(11) rank 14 guard: with no side the refusal is the gantry move''s text, byte for byte, with the code gantry_token (' + [string]$tr0.text + ')')
$tr1 = Get-TokenRefusalFor 'x' 'z_down'
Check (($null -ne $tr1) -and ([string]$tr1.code -ceq 'gantry_token') -and ([string]$tr1.text -ceq ('The gantry token was not granted (x). ' + $script:rk14Down))) ('(11) rank 14: with the side z_down the sentence after the reason is the Z down''s, and the code is still gantry_token (' + [string]$tr1.text + ')')
Check (($null -ne $tr1) -and (-not ([string]$tr1.text).Contains('A gantry move waits')) -and (-not ([string]$tr1.text).Contains('every Z is up'))) '(11) rank 14: the z_down text does not contain "A gantry move waits"'
Check (($null -ne $tr0) -and (-not ([string]$tr0.text).Contains('A Z down waits'))) '(11) rank 14 guard: the gantry move text does not contain "A Z down waits"'
$tr2 = Get-TokenRefusalFor 'x' 'gantry'
Check (($null -ne $tr2) -and ([string]$tr2.text -ceq [string]$tr0.text)) '(11) rank 14: any side other than z_down is the gantry move text (a side named gantry reads as none)'
Check (($null -ne $tr1) -and ([string]$tr1.text).StartsWith('The gantry token was not granted (') -and ([string]$tr0.text).StartsWith('The gantry token was not granted (')) '(11) rank 14 guard: both begin with the words that journal_store.py''s gantry_token rule reads'

# The executor: a Z down that timed out waiting for G (the refusal comes from Invoke-RunOp's z_down branch) and a move op whose token request was refused (its move branch).
$tz = Invoke-TokenWaitCase 3000 4100
Check (($tz.answer -ceq 'fault') -and ($tz.fault -ceq 'gantry_token') -and ([string]$tz.text).Contains($script:rk14Down) -and (-not ([string]$tz.text).Contains('A gantry move waits'))) ('(11) rank 14: the executor''s Z down timeout is a gantry_token fault whose text names the Z down as the one that waits (' + [string]$tz.text + ')')
Check (([string]$tz.text).StartsWith('The gantry token was not granted (') -and ([string]$tz.text).Contains('4000 ms') -and ([string]$tz.text).Contains('stays up')) '(11) rank 14 guard: ... and still carries the reason with the bound it ran out at'
function Invoke-MoveTokenRefusedCase {
    New-World @{}
    $script:faultCode = ''; $script:faultText = ''
    $script:gantryToken.lastDenyWhy = 'z_not_up'
    $rr = @{ pick_mode = $false; mode = 'air'; state = 'running'; timers = @{ z_ms = 0.0; move_ms = 0.0; r_ms = 0.0 }; current = $null; r_busy = @{}; hold_since_ms = $null; z_ppm = 100.0 }
    $op = @{ k = 'move'; n = 1; ref = 'R1-1'; label = 'move'; feeder = 3; row = @{ board_k = 0 }; first = $false; place = $false }
    $out = @(& {
        function Stop-RunFault($rx, [string]$c, [string]$t) { $script:faultCode = $c; $script:faultText = $t }
        function Step-GantryTokenRequest($o) { return 'refused' }
        Invoke-RunOp $rr $op
    })
    return @{ answer = [string]$out[$out.Count - 1]; fault = $script:faultCode; text = $script:faultText }
}
$tm = Invoke-MoveTokenRefusedCase
Check (($tm.answer -ceq 'fault') -and ($tm.fault -ceq 'gantry_token') -and ([string]$tm.text -ceq ('The gantry token was not granted (z_not_up). ' + $script:rk14Move))) ('(11) rank 14 guard: the executor''s move op, whose token request was refused, keeps the gantry move''s sentence (' + [string]$tm.text + ')')
$rk14Run = Get-FunctionTextAny 'Invoke-RunOp'
Check ([regex]::Matches($rk14Run, [regex]::Escape("so it stays up') 'z_down'))")).Count -eq 1) '(11) rank 14: Invoke-RunOp names the side z_down once, at the Z down timeout'
Check (([regex]::Matches($rk14Run, "New-GantryTokenRefusal")).Count -eq 2) '(11) rank 14 guard: Invoke-RunOp builds the token refusal at two places only (the move op and the Z down timeout)'
$rk14Others = 0
$rk14Map = Get-ServerFunctionAsts $srv
foreach ($rk14Name in @($rk14Map.Keys)) {
    if ($rk14Name -ceq 'Invoke-RunOp') { continue }
    if ([regex]::IsMatch([string]$rk14Map[$rk14Name].ast.Extent.Text, "New-GantryTokenRefusal[^\r\n]*'z_down'")) { $rk14Others++ }
}
Check ($rk14Others -eq 0) '(11) rank 14: no other function of the server names the side z_down (every other caller is on the gantry side)'

# --- mutants of section (11)
Test-MutantW 'z-down-timeout-says-gantry-move' 'Invoke-RunOp' " 'z_down'))" '))' @(
    @{ name = 'the-timeout-names-the-z-down'; run = { $t = Invoke-TokenWaitCase 3000 4100; ([string]$t.text).Contains($script:rk14Down) -and (-not ([string]$t.text).Contains('A gantry move waits')) } }
)
Test-MutantW 'builder-ignores-the-side' 'New-GantryTokenRefusal' "if (`$side -ceq 'z_down')" 'if ($false)' @(
    @{ name = 'z-down-side-has-its-sentence'; run = { $q = Get-TokenRefusalFor 'x' 'z_down'; ($null -ne $q) -and ([string]$q.text).Contains($script:rk14Down) -and (-not ([string]$q.text).Contains('A gantry move waits')) } },
    @{ name = 'the-timeout-has-its-sentence'; run = { $t = Invoke-TokenWaitCase 3000 4100; ([string]$t.text).Contains($script:rk14Down) } }
)
Test-MutantW 'builder-gives-every-side-the-z-down-sentence' 'New-GantryTokenRefusal' "if (`$side -ceq 'z_down')" 'if ($true)' @(
    @{ name = 'the-gantry-move-keeps-its-sentence'; run = { $q = Get-TokenRefusalFor 'x' ''; ($null -ne $q) -and ([string]$q.text).Contains($script:rk14Move) -and (-not ([string]$q.text).Contains('A Z down waits')) } },
    @{ name = 'the-move-op-keeps-its-sentence'; run = { $m = Invoke-MoveTokenRefusedCase; [string]$m.text -ceq ('The gantry token was not granted (z_not_up). ' + $script:rk14Move) } }
)
Test-MutantW 'move-op-names-the-z-down-side' 'Invoke-RunOp' 'New-GantryTokenRefusal (Get-GantryTokenLastDenyWhy)' "New-GantryTokenRefusal (Get-GantryTokenLastDenyWhy) 'z_down'" @(
    @{ name = 'the-move-op-keeps-its-sentence'; run = { $m = Invoke-MoveTokenRefusedCase; ([string]$m.text).Contains($script:rk14Move) -and (-not ([string]$m.text).Contains('A Z down waits')) } }
)

#@@SECTIONS@@

# ============ the end ============
$script:headBackend = ''
try { Remove-HeadPlcSim } catch { }
try { Remove-Item -LiteralPath $simDir -Recurse -Force -ErrorAction Stop } catch { }
'mutants: ' + $mutKilled + ' killed of ' + $mutTotal
"failures: $fails"
if ($fails -gt 0) { exit 1 }
exit 0
