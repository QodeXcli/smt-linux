# Combined review fixes, group "headplc" (docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: headplc"). Not a safety function.
#
# WARNING: the fake sidecar of scripts/sim/head_plc_sim.ps1 is the AUTHOR'S MODEL of the sidecar and of the PLC behind it. A test that passes here shows that the
# host does what it is written to do against that model. It measures nothing about the PLC, a lift, a valve or a nozzle, and no timing in it is a measurement. The
# standing residuals of docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers;
# there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the
# vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven; the head leg of a software stop reaches no device today.
# Not verified: Windows PowerShell 5.1 (the code is written to its rules). Nothing here sends to a machine address, writes to a PLC or commands motion: every socket
# of this file is a loopback socket or none at all, and the ZMC and the boards are the stand-ins of scripts/sim/machine_sim.ps1.
#
# Every case below fails on the code of commit 8b3e813 (the report's) and passes on the fix. The mutants (section M) each put one fix back, in a child scope, and a
# mutant that survives its probes fails the run.
#
#   (1) r1 item 1: a sidecar that dies or is lost while armed raises head_plc_link_lost at once (the REAL Invoke-HeadLinkPass and the REAL stop core).
#   (2) g1 item 1: the evidence latch's own stop fires the PLC stop leg and revokes the gantry token (the REAL Invoke-HeadBackendLatch and the REAL Invoke-Stop).
#   (3) g1 item 2: an assisted raise does not reuse the span of an older aborted move.
#   (4) r1 items 4, 8 and 30: the arm sequence after ARM was sent.
#   (5) r1 items 31, 40 and 41: the NOT SENT verdict, the HL1 socket's inheritance, the token hand-off.
#   (6) g1 items 4 and 6: the pending-move gates with an aborted ticket, and the valve belief against a stale status.
#
# Run it as the other PowerShell tests run:
#   pwsh -NoProfile -File scripts/test_head_plc_review.ps1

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
$simDir = Join-Path ([System.IO.Path]::GetTempPath()) ('hpreview-' + [guid]::NewGuid().ToString('N'))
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

# A process object that the supervisor can ask: HasExited, and the methods the stop of the process calls.
function New-StubProc() {
    $p = [pscustomobject]@{ HasExited = $false }
    $p | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { param($ms) return $true }
    $p | Add-Member -MemberType ScriptMethod -Name Kill -Value { return }
    $p | Add-Member -MemberType ScriptMethod -Name Dispose -Value { return }
    return $p
}

# What a stop did, read off the fake and the server: the fires the stop leg made, the revokes of the token, the cause the stop was recorded under.
function Get-StopFacts {
    $hl = $script:headLink
    $cause = ''
    $legsHead = ''
    if ($null -ne $script:lastStop) { $cause = [string]$script:lastStop.cause; if ($null -ne $script:lastStop.legs) { $legsHead = [string]$script:lastStop.legs.head.st } }
    return @{
        fires = @(Get-HeadPlcSimFires).Count
        revokes = [long]$script:gantryToken.stops
        held = [bool]$script:gantryToken.held
        armed = [bool]$script:machineState.armed
        cause = $cause
        headLeg = $legsHead
        linkUp = [bool]$hl.linkUp
        stNull = ($null -eq $hl.st)
        sockNull = ($null -eq $hl.sock)
        backend = [string]$script:headBackend
    }
}

# The Reset sequence's world (the init test's): the PLC armed by the Reset route's own arm sequence, the machine armed. $marginMm sets plc.abort_run_on_max_mm.
function New-InitWorld([hashtable]$plcOpts = @{}, $marginMm = $null) {
    Remove-HeadPlcSim
    Reset-SimWorld @{}
    $o = @{ armModel = $true }
    foreach ($k in $plcOpts.Keys) { $o[$k] = $plcOpts[$k] }
    Install-HeadPlcSim $o
    $script:legCalls = 0; $script:legDownFrom = $null; $script:legForceUp = $false
    $script:headBackendPre = ''
    $script:headPlcValvePolicy = 'hold'
    $script:HeadPlcCfgWdogMs = 500
    $script:headPlcArmCall = $null
    $script:headPlcInitCall = $null
    if ($null -ne $marginMm) { $script:headPlcCfg | Add-Member -NotePropertyName abort_run_on_max_mm -NotePropertyValue $marginMm -Force }
    $script:machineState.armed = $false
    $script:machineState.gantry_enabled = $false
    $script:feederSync.halt = $true
    $script:stopSync.halt = $true
    Invoke-SimTicks 6
    $a = Invoke-HeadPlcArm @{ source = 'reset' }
    if (-not [bool]$a.ok) { throw ('the arm of the init world failed: ' + [string]$a.code + ' ' + [string]$a.why) }
    $script:machineState.armed = $true
    Invoke-SimTicks 4
}

# A move of nozzle 2 (axis 1) from a count of -1000 to -3000 aborted part-way by a stop, the PLC armed again: the count is not valid, the ticket is ACKED for good.
function New-AbortedWorld($marginMm) {
    New-InitWorld @{} $marginMm
    Set-HeadPlcSimCount 1 -1000
    Invoke-SimTicks 6
    $op = @{ op = 'MOVE_ABS'; axes = @(1); targets = @(-3000); speeds = @(1000); accels = @(20000); deltas = @(2000) }
    $sub = Submit-HeadPlcOp $op
    if (-not [bool]$sub.ok) { throw ('the move to be aborted was not accepted: ' + [string]$sub.code + ' ' + [string]$sub.why) }
    Invoke-SimTicks 8
    [void](Invoke-HeadPlcStopFire 'test_abort')
    Invoke-SimTicks 6
    $script:abortCount = [long](Get-HeadPlcSimCount 1)
    $a = Invoke-HeadPlcArm @{ source = 'reset' }
    if (-not [bool]$a.ok) { throw ('the re-arm of the aborted world failed: ' + [string]$a.code + ' ' + [string]$a.why) }
    $script:machineState.armed = $true
    Invoke-SimTicks 6
}

function Invoke-InitOnce([string]$declared = '', [string]$r8 = '1') {
    Invoke-SimTicks 4
    $rq0 = @(Get-HeadPlcSimReqs).Count
    $script:headPlcInitCall = $null
    $r = Invoke-HeadInitPlc @{ req = $script:journalReq; source = 'reset'; declared = $declared; r8_look = $r8 }
    $rqAll = @(Get-HeadPlcSimReqs)
    $rq = @(); if ($rqAll.Count -gt $rq0) { $rq = @($rqAll[$rq0..($rqAll.Count - 1)]) }
    return @{ r = $r; ok = [bool]$r.ok; reqs = $rq; undeclared = @($r.undeclared); assisted = @($r.assisted); reasons = $r.reasons; count1 = [long](Get-HeadPlcSimCount 1) }
}
function Get-RelCount($c) {
    $n = 0
    foreach ($q in @($c.reqs)) { if (([string]$q.op -ceq 'MOVE_REL') -or ([string]$q -match 'op=MOVE_REL')) { $n = $n + 1 } }
    return $n
}

# ============ (1) r1 item 1: the sidecar is gone while the machine is armed ============
# The world: the PLC reads ARMED, the machine is armed, G is held, the link has delivered a fresh ST, and the sidecar's process is a stub that has not exited.
function Invoke-LinkDeadCase([string]$how, [bool]$armed = $true) {
    New-World @{}
    $script:machineState.armed = $armed
    $script:machineState.gantry_enabled = $armed
    $proc = New-StubProc
    $script:headLink.proc = $proc
    Invoke-SimTicks 3
    Update-HeadPlcLink
    # G is held after the tick's release step has run, so that the stop has something to revoke.
    $script:gantryToken.held = $true
    $before = Get-StopFacts
    if ($how -ceq 'exited') { $proc.HasExited = $true }
    if ($how -ceq 'lost') { $script:headLink.lost = $true }
    Invoke-HeadLinkPass
    $after = Get-StopFacts
    # The tick that follows (the server's own order): the lease and the drain, then the cause check.
    Update-HeadPlcLink
    $later = Get-StopFacts
    return @{ before = $before; after = $after; later = $later; sup = [string]$script:headLink.sup.status }
}

$dead = Invoke-LinkDeadCase 'exited'
Check (($dead.before.fires -eq 0) -and $dead.before.armed -and $dead.before.held -and (-not $dead.before.stNull) -and $dead.before.linkUp) '(1) the world before the death: armed, G held, a fresh ST, no stop fired'
Check (($dead.after.fires - $dead.before.fires) -eq 1) ('(1) the sidecar process exited while armed: the stop leg fired once (fires ' + $dead.before.fires + ' -> ' + $dead.after.fires + ')')
Check (($dead.after.revokes - $dead.before.revokes) -eq 1) '(1) ... and G was revoked once'
Check ((-not $dead.after.armed) -and ($dead.after.cause -ceq 'head_plc_link_lost')) ('(1) ... the machine left armed, under the cause head_plc_link_lost (cause "' + $dead.after.cause + '")')
Check (($dead.after.headLeg -ceq 'SENT NOT CONFIRMED') -or ($dead.after.headLeg -ceq 'NOT SENT')) ('(1) ... the stop record carries a head leg (' + $dead.after.headLeg + ')')
Check ((-not $dead.after.linkUp) -and $dead.after.stNull -and $dead.after.sockNull) '(1) ... and the torn-down link reads linkUp false, no ST, no socket (every belief reader reads unknown)'
Check ($dead.sup -ceq 'waiting') '(1) ... the supervisor still schedules the restart, as before'
Check (($dead.later.fires -eq $dead.after.fires) -and ($dead.later.revokes -eq $dead.after.revokes)) '(1) ... and the next tick does not stop a second time'

$lost = Invoke-LinkDeadCase 'lost'
Check ((($lost.after.fires - $lost.before.fires) -eq 1) -and (($lost.after.revokes - $lost.before.revokes) -eq 1) -and ($lost.after.cause -ceq 'head_plc_link_lost')) '(1) an HL1 send lost while armed: the same stop (one fire, one revoke, head_plc_link_lost)'

$idle = Invoke-LinkDeadCase 'exited' $false
Check (($idle.after.fires -eq 0) -and ($idle.after.revokes -eq 0) -and ($idle.after.cause -ceq '')) '(1) guard: the same death while DISARMED enters no safe state and fires no stop (behaviour unchanged)'
Check ((-not $idle.after.linkUp) -and $idle.after.stNull) '(1) ... but the torn-down link still reads unknown'

# Step-HeadPlcLink with no socket: an armed machine has no beat, which is a lost link; a disarmed one is nothing.
New-World @{}
$script:headLink.sock = $null
Check ((Step-HeadPlcLink $true) -ceq 'head_plc_link_lost') '(1) Step-HeadPlcLink, armed, no socket: head_plc_link_lost'
Check ((Step-HeadPlcLink $false) -ceq '') '(1) Step-HeadPlcLink, disarmed, no socket: nothing'
$script:headBackend = 'vendor-udp'
Check ((Step-HeadPlcLink $true) -ceq '') '(1) Step-HeadPlcLink under vendor-udp: nothing (the default backend is unchanged)'
$script:headBackend = 'plc-sim'

# ============ (2) g1 item 1: the evidence latch's own stop ============
function Invoke-LatchCase([string]$pre = 'plc-sim') {
    New-World @{}
    if ($pre -cne 'plc-sim') { $script:headBackend = $pre }
    $script:machineState.armed = $true
    $script:machineState.gantry_enabled = $true
    Invoke-SimTicks 3
    Update-HeadPlcLink
    $script:gantryToken.held = $true
    $before = Get-StopFacts
    Invoke-HeadBackendLatch 'head_backend_evidence' 'machine evidence under plc-sim: test'
    $after = Get-StopFacts
    # Any later stop under the latched backend, taken by the real stop core.
    $script:gantryToken.held = $true
    Invoke-Stop 'a later stop' 'other'
    $then = Get-StopFacts
    return @{ before = $before; after = $after; then = $then; why = [string]$script:headBackendWhy }
}

$lat = Invoke-LatchCase
Check (($lat.before.fires -eq 0) -and ($lat.before.backend -ceq 'plc-sim')) '(2) the world before the latch: plc-sim, no stop fired'
Check (($lat.after.fires - $lat.before.fires) -eq 1) ('(2) the latch is raised by machine evidence: the stop it triggers fires the PLC stop leg once (fires ' + $lat.before.fires + ' -> ' + $lat.after.fires + ')')
Check (($lat.after.revokes - $lat.before.revokes) -eq 1) '(2) ... and revokes the gantry token once'
Check (($lat.after.backend -ceq 'refused') -and ($lat.after.cause -ceq 'head_backend_evidence') -and (-not $lat.after.armed)) '(2) ... the backend then reads refused, the stop is recorded under head_backend_evidence, and the machine left armed'
Check (($lat.after.headLeg -ceq 'SENT NOT CONFIRMED') -or ($lat.after.headLeg -ceq 'NOT SENT')) ('(2) ... and its record carries the head leg the fire produced (' + $lat.after.headLeg + '), not "not wired yet"')
Check ($lat.why -like 'machine evidence*') '(2) ... the reason is kept for the arm refusal'
Check (($lat.then.fires - $lat.after.fires) -eq 1) '(2) a LATER stop under the latched backend also fires the leg (the stop leg is allowed under refused if it was open: section 1.4)'

$latBoot = Invoke-LatchCase 'refused'
Check (($latBoot.after.fires -eq 0) -and ($latBoot.then.fires -eq 0)) '(2) guard: a backend that was refused from the start (no PLC mode before it) fires no PLC stop, before or after'

New-World @{}
$script:headBackend = 'vendor-udp'
$script:headBackendPre = ''
$f0 = @(Get-HeadPlcSimFires).Count
Invoke-Stop 'vendor stop' 'other'
Check ((@(Get-HeadPlcSimFires).Count -eq $f0) -and ([string]$script:headBackend -ceq 'vendor-udp')) '(2) guard: under vendor-udp a stop fires no PLC leg (the default backend is unchanged)'

# ============ (3) g1 item 2: the span of an assisted raise ============
function New-MoveTicket([long]$id, [string]$state, [int]$axis, $from, $to) {
    return @{ id = $id; kind = 'move'; state = $state; axes = @($axis); spans = @(@{ axis = $axis; from = $from; to = $to }) }
}
function New-RaiseRows([int[]]$ns) {
    $rows = @()
    foreach ($n in $ns) { $rows += @{ n = $n; parked = $false; cv = $false; homed = $false; busy = $false; pending = $false } }
    return @{ rows = $rows }
}
$plcCfg = ConvertFrom-Json -InputObject '{"abort_run_on_max_mm":2,"z_pulses_per_mm":100}'

$tkA = @{}
$tkA['1'] = New-MoveTicket 1 'ACKED' 2 -1000 -3000
$spanA = Get-HeadPlcAbortSpan $tkA 2
Check (($null -ne $spanA) -and ($spanA.from -eq -1000) -and ($spanA.to -eq -3000)) '(3) an aborted move with a span gives its span (unchanged)'

$tkB = @{}
$tkB['1'] = New-MoveTicket 1 'ACKED' 2 -1000 -3000
$tkB['2'] = New-MoveTicket 2 'ACKED' 2 $null $null
Check ($null -eq (Get-HeadPlcAbortSpan $tkB 2)) '(3) a NEWER aborted move with no span (the assisted raise) hides the older span: none'
$planB = Get-HeadPlcAssistedRaisePlan (New-RaiseRows @(3)) $tkB $plcCfg @() 0.0 1000 20000 200
Check ($planB.offered -and (@($planB.nozzles).Count -eq 0) -and (@($planB.no_span) -contains 3)) '(3) ... so the second Reset offers no raise for that nozzle: it falls to no_span, and the operator ticks'
$planA = Get-HeadPlcAssistedRaisePlan (New-RaiseRows @(3)) $tkA $plcCfg @() 0.0 1000 20000 200
Check ((@($planA.nozzles) -contains 3) -and ($planA.raise['3'] -eq 800)) '(3) ... while a single aborted move still gives its raise (1000 - 200 counts, from the end that is nearer the top)'

$tkC = @{}
$tkC['1'] = New-MoveTicket 1 'ACKED' 2 -1000 -3000
$tkC['2'] = New-MoveTicket 2 'DONE' 2 $null $null
Check ($null -eq (Get-HeadPlcAbortSpan $tkC 2)) '(3) a newer move that reached DONE also hides the older span (the nozzle has moved since)'

$tkD = @{}
$tkD['1'] = New-MoveTicket 1 'ACKED' 2 -1000 -3000
$tkD['2'] = New-MoveTicket 2 'REFUSED' 2 $null $null
$spanD = Get-HeadPlcAbortSpan $tkD 2
Check (($null -ne $spanD) -and ($spanD.to -eq -3000)) '(3) guard: a newer ticket that was REFUSED never moved the axis, so the older span stands'

$tkE = @{}
$tkE['1'] = New-MoveTicket 1 'ACKED' 2 -1000 -3000
$tkE['2'] = New-MoveTicket 2 'ACKED' 5 -500 -900
$spanE = Get-HeadPlcAbortSpan $tkE 2
Check (($null -ne $spanE) -and ($spanE.to -eq -3000)) '(3) guard: a newer ticket on ANOTHER axis does not hide it'

$tkF = @{}
$tkF['1'] = New-MoveTicket 1 'ACKED' 2 -1000 -3000
$tkF['2'] = New-MoveTicket 2 'LOST' 2 -200 -400
Check ($null -eq (Get-HeadPlcAbortSpan $tkF 2)) '(3) a newer move whose outcome is unknown (LOST) hides the older span'

# End to end, with the real Reset sequence on the fake, as the report ran it: an aborted move is raised by an assisted raise; a second stop aborts that raise
# part-way (its ticket stays ACKED with no span); the Reset after it must not size another raise from the first move's span, from where the nozzle now is.
function Invoke-RepeatedRaise {
    New-AbortedWorld 2
    Invoke-SimTicks 100
    $out = @()
    for ($k = 1; $k -le 3; $k++) {
        $script:stopFired = $false
        $script:ackedAt = $null
        $script:stopHook = { if (Test-TicketIs 'MOVE_REL' 'ACKED') { if ($null -eq $script:ackedAt) { $script:ackedAt = [double][MachineSim]::Now }; (([double][MachineSim]::Now - [double]$script:ackedAt) -ge 400.0) } else { $false } }
        $r = Invoke-InitOnce
        $script:stopHook = $null
        $r.stopped = [bool]$script:stopFired
        $out += $r
        # The Reset route arms again after a stop, and the abort hold runs out.
        if ($r.stopped) {
            # What the real stop core does first: the machine leaves armed, and the tick drops the epoch baseline of the armed span.
            $script:machineState.armed = $false
            Invoke-SimTicks 2
            $a = Invoke-HeadPlcArm @{ source = 'reset' }
            if (-not [bool]$a.ok) { throw ('the re-arm after raise ' + $k + ' failed: ' + [string]$a.code + ' ' + [string]$a.why) }
            $script:machineState.armed = $true
        }
        Invoke-SimTicks 100
    }
    return @{ rounds = $out; abortCount = [long]$script:abortCount; final = [long](Get-HeadPlcSimCount 1) }
}
$rep = Invoke-RepeatedRaise
$rr = @($rep.rounds)
Check (((Get-RelCount $rr[0]) -eq 1) -and $rr[0].stopped -and ($rr[0].count1 -gt $rep.abortCount) -and ($rr[0].count1 -lt ($rep.abortCount + 800))) ('(3) end to end: the first Reset sends one assisted raise, and a second stop aborts it part-way (abort at ' + $rep.abortCount + ', now ' + $rr[0].count1 + ' of +800)')
Check (((Get-RelCount $rr[1]) -eq 0) -and ((Get-RelCount $rr[2]) -eq 0)) '(3) ... the second and the third Reset send no further MOVE_REL for it (the older span is not reused)'
Check ($rep.final -le 0) ('(3) ... and the nozzle is never carried above its count-0 top (final count ' + $rep.final + ')')
Check (@($rr[2].undeclared) -contains 2) '(3) ... it stays undeclared, for the operator to tick'

# The premise of the report: the assisted raise is submitted while COUNT_VALID is clear, so its ticket records no span.
New-World @{ cvClear = $true }
Invoke-SimTicks 3
Update-HeadPlcLink
$conv = @{ axes = @(2); targets = @(2800) }
$sp = @(Get-HeadPlcOpSpans 'MOVE_REL' $conv $script:headLink)
Check (($sp.Count -eq 1) -and ($null -eq $sp[0].from) -and ($null -eq $sp[0].to)) '(3) premise: a MOVE_REL submitted while COUNT_VALID is clear records a span with no start and no end'

# ============ (4) r1 items 4, 8 and 30: the arm sequence after ARM has been submitted ============
# The stop connection (#3) as the sequence asks for it: Get-HeadPlcStopLegUp is the fake's (the PLC's legUp flag), except that a case can make it read down from its Nth
# call on (1: the preconditions, 2: just before ARM is sent, 3: once ARMED is seen) or read up whatever the fake says (a leg that reads up and cannot send).
$script:fakeLegUp = ${function:Get-HeadPlcStopLegUp}
$script:legCalls = 0
$script:legDownFrom = $null
$script:legForceUp = $false
function Get-HeadPlcStopLegUp {
    $script:legCalls = [int]$script:legCalls + 1
    if (($null -ne $script:legDownFrom) -and ([int]$script:legCalls -ge [int]$script:legDownFrom)) { return $false }
    if ($script:legForceUp) { return $true }
    return [bool](& $script:fakeLegUp)
}

function Invoke-ArmOnce {
    $script:stopFired = $false
    $r = Invoke-HeadPlcArm $null
    $hp = $script:hpsim
    $hl = $script:headLink
    return @{
        ok = [bool]$r.ok; code = [string]$r.code; why = [string]$r.why; stopped = [bool]$r.stopped
        fires = @(Get-HeadPlcSimFires); state = [string]$hp.state; armGen = [long]$hl.armGen; stopGen = [long]$hl.stopGen; resetWin = [bool]$hl.resetWin
        armCount = [long]$hp.armCount; rx = @(Get-HeadPlcSimRx)
    }
}
function New-ArmStart([hashtable]$more = @{}) {
    $o = @{ startState = 'WDOG_TRIPPED'; startCause = 'WATCHDOG' }
    foreach ($k in $more.Keys) { $o[$k] = $more[$k] }
    New-World $o
    $script:legCalls = 0; $script:legDownFrom = $null; $script:legForceUp = $false
    $script:stopHook = $null; $script:stopFired = $false
}
# A hook for the stop seam that does something when the named ticket has reached DONE, and never serves a stop. The CFG write is the last wait before ARM is sent, and
# ARM is submitted in the same pass that sees CFG DONE, so what must happen to the ARM request itself (the fake's lostNext marks the NEXT request) is hooked on the
# CLEAR_FAULT ticket instead: the next request after it is the ARM, because the fake takes the CFG line on another path.
function Set-AfterTicketHook([string]$op, [scriptblock]$act) {
    $script:cfgActDone = $false
    $script:cfgAct = $act
    $script:cfgActOp = $op
    $script:stopHook = { if ((-not $script:cfgActDone) -and (Test-TicketIs $script:cfgActOp 'DONE')) { $script:cfgActDone = $true; & $script:cfgAct }; $false }
}
function Set-AfterCfgHook([scriptblock]$act) { Set-AfterTicketHook 'CFG' $act }
function Get-RxArmCount($c) { $n = 0; foreach ($l in @($c.rx)) { if ([string]$l -match '^REQ id=\d+ op=ARM$') { $n = $n + 1 } }; return $n }

function Get-ArmCase([string]$name) {
    if ($name -ceq 'ok') { New-ArmStart; return (Invoke-ArmOnce) }
    if ($name -ceq 'lost') { New-ArmStart; Set-AfterTicketHook 'CLEAR_FAULT' { Set-HeadPlcSimLostNext }; return (Invoke-ArmOnce) }
    if ($name -ceq 'silent') { New-ArmStart; Set-AfterCfgHook { Set-HeadPlcSimSilent }; return (Invoke-ArmOnce) }
    if ($name -ceq 'refused') { New-ArmStart; Set-HeadPlcSimRefuseNext 'config_invalid' 'ARM'; return (Invoke-ArmOnce) }
    if ($name -ceq 'ignored') { New-ArmStart; Set-HeadPlcSimEffectIgnored 'ARM'; return (Invoke-ArmOnce) }
    if ($name -ceq 'throws') {
        New-ArmStart
        $orig = ${function:Test-HeadPlcValvePolicyReadback}
        function Test-HeadPlcValvePolicyReadback { throw 'the readback threw (test)' }
        try { $c = Invoke-ArmOnce } finally { Set-Item -Path function:Test-HeadPlcValvePolicyReadback -Value $orig }
        return $c
    }
    if ($name -ceq 'rb_sent') { New-ArmStart; Set-HeadPlcSimArmLatch 750; return (Invoke-ArmOnce) }
    if ($name -ceq 'rb_not_sent') {
        # The leg reads up, and the write cannot leave: the fire is NOT_SENT.
        New-ArmStart
        $script:legForceUp = $true
        Set-HeadPlcSimArmLatch 750
        Set-AfterCfgHook { Set-HeadPlcSimLegUp $false }
        return (Invoke-ArmOnce)
    }
    if ($name -ceq 'leg_before_arm') { New-ArmStart; $script:legDownFrom = 2; return (Invoke-ArmOnce) }
    if ($name -ceq 'leg_after_armed') { New-ArmStart; $script:legDownFrom = 3; return (Invoke-ArmOnce) }
    throw ('no such case: ' + $name)
}

$cOk = Get-ArmCase 'ok'
Check ($cOk.ok -and ($cOk.fires.Count -eq 0) -and ($cOk.armGen -eq $cOk.stopGen) -and ($cOk.state -ceq 'ARMED')) '(4) control: a sequence that succeeds fires no stop and records armgen = stopgen'
Check ($script:legCalls -eq 3) ('(4) ... and asks whether #3 is up three times: at the start, just before ARM is sent, and once ARMED is seen (' + $script:legCalls + ')')

foreach ($nm in @('lost', 'silent', 'ignored', 'throws')) {
    $c = Get-ArmCase $nm
    $what = @{ lost = 'the ARM ticket was lost'; silent = 'nobody answered the ARM ticket (3 s)'; ignored = 'ARM was accepted and the status never shows ARMED'; throws = 'a throw in step 9' }[$nm]
    Check ((-not $c.ok) -and ($c.fires.Count -eq 1) -and ($c.stopGen -gt $c.armGen)) ('(4) ' + $what + ': refused, the stop leg fired once, and the server''s stop generation passed the arm generation so the beat stops (fires ' + $c.fires.Count + ', stopGen ' + $c.stopGen + ', armGen ' + $c.armGen + ', ' + $c.code + ')')
    Check ($c.why -match 'The PLC was sent a stop') ('(4) ... and its text says the stop was sent (' + $c.why + ')')
}
$cRef = Get-ArmCase 'refused'
Check ((-not $cRef.ok) -and ($cRef.code -ceq 'head_plc_not_armed') -and ($cRef.fires.Count -eq 0)) '(4) guard: an ARM the PLC refused (definite: nothing was armed) fires no stop, as before'
$cLeg1 = Get-ArmCase 'leg_before_arm'
Check ((-not $cLeg1.ok) -and ($cLeg1.code -ceq 'head_plc_stop_leg_down') -and ((Get-RxArmCount $cLeg1) -eq 0) -and ($cLeg1.armCount -eq 0) -and ($cLeg1.fires.Count -eq 0)) ('(4) #3 drops after the preconditions: the sequence is refused just before ARM is sent, ARM is never sent and nothing is armed (' + $cLeg1.code + ')')
$cLeg2 = Get-ArmCase 'leg_after_armed'
Check ((-not $cLeg2.ok) -and ($cLeg2.code -ceq 'head_plc_stop_leg_down') -and ($cLeg2.armCount -eq 1) -and ($cLeg2.fires.Count -eq 1) -and ($cLeg2.stopGen -gt $cLeg2.armGen)) ('(4) #3 drops during ARM: once ARMED is seen the sequence is refused and the stop is fired (fires ' + $cLeg2.fires.Count + ', stopGen ' + $cLeg2.stopGen + ', armGen ' + $cLeg2.armGen + ')')

$rbs = Get-ArmCase 'rb_sent'
Check ((-not $rbs.ok) -and ($rbs.code -ceq 'head_plc_config_mismatch') -and ($rbs.fires.Count -eq 1) -and ($rbs.why -match 'The PLC was sent a stop') -and ($rbs.why -notmatch 'NOT leave')) '(4) a watchdog read-back mismatch with a stop that leaves: the text says the PLC was sent a stop'
$rbn = Get-ArmCase 'rb_not_sent'
Check ((-not $rbn.ok) -and ($rbn.code -ceq 'head_plc_config_mismatch') -and ($rbn.fires.Count -eq 1) -and ([string]$rbn.fires[0].outcome -ceq 'NOT_SENT')) ('(4) ... and with a stop that cannot leave this PC the fire is NOT_SENT (' + $rbn.code + ')')
Check (($rbn.why -match 'did NOT leave this PC') -and ($rbn.why -match 'E-stop') -and ($rbn.why -notmatch 'was sent a stop')) ('(4) ... and the text no longer says the PLC was sent a stop: it says the stop did NOT leave this PC and names the E-stop (' + $rbn.why + ')')

# The helper, for the outcome the fake cannot make.
$sSent = Get-HeadPlcArmStopSentence @{ outcome = 'SENT'; seq = 1; why = '' }
$sCoal = Get-HeadPlcArmStopSentence @{ outcome = 'COALESCED'; seq = 1; why = '' }
$sNot = Get-HeadPlcArmStopSentence @{ outcome = 'NOT_SENT'; seq = -1; why = 'x' }
$sNull = Get-HeadPlcArmStopSentence $null
Check (($sSent -match 'was sent a stop') -and ($sCoal -match 'queued') -and ($sCoal -notmatch 'was sent a stop') -and ($sNot -match 'did NOT leave this PC') -and ($sNull -match 'did NOT leave this PC')) ('(4) the sentence of the three outcomes (and of a fire that gave no answer): "' + $sSent + '" / "' + $sCoal + '" / "' + $sNot + '"')

# ============ (5) r1 items 31, 40 and 41: the NOT SENT verdict, the HL1 socket, the token ============
# r1 item 31: a fire that was queued (COALESCED) and whose write then did not leave this PC is NOT SENT; the verdict update must list the write as not sent. The REAL C#
# leg is used (the fake replaces only the PowerShell seams), against a port that nothing listens on, with no keeper: Fire gives NOT_SENT and publishes the verdict at once.
function Get-NotSentVerdictLegs {
    $saveType = $script:headPlcStopType
    $saveLast = $script:lastStop
    $saveBackend = $script:headBackend
    $leg = $null
    try {
        if ($null -eq ($script:HeadPlcStopLegType -as [type])) { Add-Type -TypeDefinition ([string]$script:HeadPlcStopLegSource) -Language CSharp }
        $leg = $script:HeadPlcStopLegType -as [type]
        $leg::Reset()
        $tmp = New-Object System.Net.Sockets.TcpListener -ArgumentList @([System.Net.IPAddress]::Loopback, 0)
        $tmp.Start()
        $deadPort = ([System.Net.IPEndPoint]$tmp.LocalEndpoint).Port
        $tmp.Stop()
        $leg::SetEndpoint('127.0.0.1', $deadPort)
        $script:headPlcStopType = $script:HeadPlcStopLegType
        $script:headBackend = 'plc-sim'
        $out = [string]$leg::Fire('main')
        $seq = [int]$leg::LatestSeq
        # The record the stop wrote when the fire answered COALESCED: SENT NOT CONFIRMED, nothing listed as not sent.
        $legs = @{ zmc = @{ st = 'ACKNOWLEDGED'; why = '' }; gantry = @{ st = 'SENT NOT CONFIRMED'; why = ''; unsent = @() }
            head = @{ st = 'SENT NOT CONFIRMED'; why = 'queued'; unsent = @(); verdict_ms = $null; coalesced = $true }; acknowledged = 1; total = 3; backend = 'plc-sim' }
        $script:lastStop = @{ cause = 'software_stop'; head_seq = $seq; legs = $legs }
        $changed = Update-HeadPlcStopVerdict
        return @{ fire = $out; changed = $changed }
    } finally {
        if ($null -ne $leg) { try { [void]$leg::Reset() } catch { } }
        $script:headPlcStopType = $saveType
        $script:lastStop = $saveLast
        $script:headBackend = $saveBackend
    }
}
$nsv = Get-NotSentVerdictLegs
Check (([string]$nsv.fire -ceq 'NOT_SENT') -and ($null -ne $nsv.changed) -and ([string]$nsv.changed.head.st -ceq 'NOT SENT')) '(5) r1-31 premise: a fire that did not leave this PC gives the NOT SENT verdict to the head leg'
Check (($null -ne $nsv.changed) -and (@($nsv.changed.head.unsent).Count -eq 1) -and ([string]@($nsv.changed.head.unsent)[0] -ceq 'STOP_REQ head PLC')) '(5) r1-31: ... and the head leg lists STOP_REQ head PLC as not sent'

# The tick writes the follow-up row with the frame listed (the server's text).
$tickText = [System.IO.File]::ReadAllText($webPath)
Check ($tickText.Contains('$legsData.frames_not_sent = @($changedLegs.head.unsent)')) '(5) r1-31: the tick that applies the verdict lists the frame in the follow-up stop.legs row'

# r1 item 40: the HL1 socket is made not inheritable (the helper is the stop leg's), and the helper is harmless where it can do nothing.
$connText = Get-FunctionTextAny 'Connect-HeadLinkSocket'
Check ($connText -match '\[void\]\(Set-HeadSocketNoInherit \$sock\)') '(5) r1-40: Connect-HeadLinkSocket makes the HL1 socket not inheritable'
$sk40 = New-Object System.Net.Sockets.Socket -ArgumentList ([System.Net.Sockets.AddressFamily]::InterNetwork), ([System.Net.Sockets.SocketType]::Stream), ([System.Net.Sockets.ProtocolType]::Tcp)
try {
    $saveType40 = $script:headPlcStopType
    $script:headPlcStopType = ''
    Check ((-not (Set-HeadSocketNoInherit $null)) -and (-not (Set-HeadSocketNoInherit $sk40))) '(5) r1-40: with no socket, or no stop leg loaded, the helper does nothing and answers false'
    $script:headPlcStopType = 'No.Such.Type'
    Check (-not (Set-HeadSocketNoInherit $sk40)) '(5) r1-40: with a type that does not exist it answers false and does not throw'
    $script:headPlcStopType = $saveType40
} finally {
    $sk40.Close()
}

# r1 item 41: the token goes to the sidecar as raw ASCII bytes. A stand-in sidecar (a Python file that prints READY and writes the first stdin line, in hex, to a file) is
# started by the REAL Start-HeadLinkProcess; Get-HeadLinkArguments is replaced for the call, because its path is written with a backslash for Windows.
function Find-ReviewPython {
    foreach ($candidate in @('python3', 'python')) {
        $cmd = Get-Command $candidate -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $cmd) { return [string]$cmd.Source }
    }
    return ''
}
function Invoke-TokenHandoff {
    $py = Find-ReviewPython
    if ($py -eq '') { return $null }
    $dir = Join-Path $simDir ('tok-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir | Out-Null
    $stub = Join-Path $dir 'stub_sidecar.py'
    $outFile = Join-Path $dir 'token.hex'
    $code = "import sys`nsys.stdout.write('HL1 READY port=1 nudge=2\n')`nsys.stdout.flush()`ndata = sys.stdin.buffer.readline()`nopen(sys.argv[1], 'w').write(data.hex())`n"
    [System.IO.File]::WriteAllText($stub, $code)
    $saveArgs = ${function:Get-HeadLinkArguments}
    $res = $null
    try {
        Set-Item -Path function:Get-HeadLinkArguments -Value ([scriptblock]::Create('param($root, $parentPid, $plcHost, $plcPort, $mode, $abortHoldMs) return (''-I "' + $stub + '" "' + $outFile + '"'')'))
        $res = Start-HeadLinkProcess $dir @{ ok = $true; python = $py; host = '127.0.0.1'; port = 502; mode = 'plc-sim'; abort_hold_ms = 1000 }
        $hex = ''
        for ($i = 0; $i -lt 100; $i++) {
            if (Test-Path -LiteralPath $outFile) { $hex = [System.IO.File]::ReadAllText($outFile); if ($hex.Length -ge 66) { break } }
            [System.Threading.Thread]::Sleep(50)
        }
        $tokenHex = ''
        if ($null -ne $res.token) { $tokenHex = (([System.Text.Encoding]::ASCII.GetBytes([string]$res.token + "`n") | ForEach-Object { $_.ToString('x2') }) -join '') }
        return @{ ok = [bool]$res.ok; hex = $hex; want = $tokenHex; proc = $res.proc }
    } finally {
        Set-Item -Path function:Get-HeadLinkArguments -Value $saveArgs
        if (($null -ne $res) -and ($null -ne $res.proc)) { try { $res.proc.Kill() } catch { } }
    }
}
$th = Invoke-TokenHandoff
if ($null -eq $th) { '  note  (5) r1-41: no python on the path, the hand-off case is not run' }
else {
    Check ($th.ok -and ($th.want.Length -eq 66) -and ($th.hex -ceq $th.want)) ('(5) r1-41: the sidecar reads exactly the 32 hex digits and a line feed from its stdin (' + $th.hex.Length + ' hex digits, no byte order mark)')
}
function Test-TokenWrittenAsBytes([string]$text) {
    return ((-not $text.Contains('StandardInput.Write(')) -and $text.Contains('StandardInput.BaseStream') -and $text.Contains('[System.Text.Encoding]::ASCII.GetBytes($token'))
}
$startText = Get-FunctionTextAny 'Start-HeadLinkProcess'
Check (Test-TokenWrittenAsBytes $startText) '(5) r1-41: the token is written as ASCII bytes to the base stream, not through the console input encoding (a pin: the byte order mark needs a UTF-8 console page, which this host does not have)'
$oldTokenBlock = [regex]::Match($startText, '(?s)\$tokenBytes = .*?\$inStream\.Flush\(\)').Value
Check (($oldTokenBlock.Length -gt 0) -and (-not (Test-TokenWrittenAsBytes ($startText.Replace($oldTokenBlock, '$p.StandardInput.Write($token + "`n")' + "`n" + '        $p.StandardInput.Flush()'))))) '(5) r1-41: (mutant) the old write through the console input encoding is caught by that pin'

# ============ (6) g1 items 4 and 6: the pending-move gates and the valve belief ============
# g1 item 4: a move that a stop aborted stays ACKED for good. With the newest fresh status the gantry-token gate, the R-busy test and the nozzle work gate must not count
# it as pending once the axis shows idle; a move that is truly in flight still counts. The REAL gates (Test-GantryPendingZ, Get-NozzleWorkGate) run on the aborted world.
New-AbortedWorld $null
$hl6 = $script:headLink
$ab = $null
foreach ($k in @($hl6.tickets.Keys)) { $t = $hl6.tickets[$k]; if (([string]$t.kind -ceq 'move') -and ([string]$t.state -ceq 'ACKED') -and (@($t.axes) -contains 1)) { $ab = $t } }
Check (($null -ne $ab) -and (Test-HeadPlcAxisPending $hl6.tickets 1)) '(6) g1-4 premise: the aborted move is an ACKED ticket, and counted pending when no status is given (as before)'
$fresh6 = Get-HeadPlcFreshFields
Check (($null -ne $fresh6) -and (-not (Test-HeadPlcAxisPending $hl6.tickets 1 $fresh6))) '(6) g1-4: with the fresh status (axis idle, DONE_SEQ past its SEQ) the aborted move no longer counts as pending'
Check ((-not (Test-HeadPlcAnyZPending $hl6.tickets $fresh6)) -and (Test-HeadPlcAnyZPending $hl6.tickets)) '(6) g1-4: ... for any Z axis, and still pending without a status'
Check (-not (Test-GantryPendingZ)) '(6) g1-4: the gantry-token gate (the real Test-GantryPendingZ) is not held shut by the aborted move'
$gate6 = Get-NozzleWorkGate 2
$gateCode = ''
if ($null -ne $gate6) { $gateCode = [string]$gate6.code }
Check ($gateCode -cne 'nozzle_moving') ('(6) g1-4: the nozzle work gate does not answer nozzle_moving for it (it answers: ' + $(if ($gateCode -ne '') { $gateCode } else { 'no problem' }) + ')')

# ... and a move that is truly in flight still counts: busy bit set, SEQ not reached, no status, and a ticket that is only QUEUED.
$fl = @{ busy = '2'; done_seq = [string]$ab.seq; done = '0'; aborted = '0' }
Check (Test-HeadPlcAxisPending $hl6.tickets 1 $fl) '(6) g1-4 guard: the axis BUSY keeps an ACKED move pending'
$fl2 = @{ busy = '0'; done_seq = [string]([long]$ab.seq - 1); done = '0'; aborted = '0' }
Check (Test-HeadPlcAxisPending $hl6.tickets 1 $fl2) '(6) g1-4 guard: DONE_SEQ short of the SEQ keeps an ACKED move pending'
Check (Test-HeadPlcAxisPending $hl6.tickets 1 @{ busy = '0' }) '(6) g1-4 guard: a status without DONE_SEQ keeps an ACKED move pending (fail closed)'
$qTickets = @{ '9' = @{ kind = 'move'; state = 'QUEUED'; axes = @(1); seq = [long]-1 } }
Check (Test-HeadPlcAxisPending $qTickets 1 $fresh6) '(6) g1-4 guard: a QUEUED move is pending whatever the status says'

# g1 item 6: an ACKED ON valve ticket is believed ON until a status that consumed its SEQ arrives.
$vt = @{ '5' = @{ kind = 'valve'; state = 'ACKED'; mask = [long]1; value = [long]1; seq = [long]40; axes = @() } }
Check ([bool](Get-HeadPlcBelievedValveOn $vt 1 @{ valve_state = '0'; ack_seq = '39' })) '(6) g1-6: an ACKED ON ticket and a status from before the ACK (ack_seq 39 of 40, bit clear) is believed ON'
Check (-not [bool](Get-HeadPlcBelievedValveOn $vt 1 @{ valve_state = '0'; ack_seq = '40' })) '(6) g1-6: ... and once a status has consumed the SEQ and shows the bit clear it is believed OFF'
Check ([bool](Get-HeadPlcBelievedValveOn $vt 1 @{ valve_state = '1'; ack_seq = '39' })) '(6) g1-6: a stale status that shows the bit set is ON, as before'
Check ([bool](Get-HeadPlcBelievedValveOn $vt 1 @{ valve_state = '0' })) '(6) g1-6: a status without ack_seq cannot show that the ACK was consumed, so it is ON (fail closed)'
$vt0 = @{ '5' = @{ kind = 'valve'; state = 'ACKED'; mask = [long]1; value = [long]0; seq = [long]40; axes = @() } }
Check ([bool](Get-HeadPlcBelievedValveOn $vt0 1 @{ valve_state = '1'; ack_seq = '39' }) -and (-not [bool](Get-HeadPlcBelievedValveOn $vt0 1 @{ valve_state = '0'; ack_seq = '39' }))) '(6) g1-6 guard: the OFF direction is as it was (an ACKED OFF reads the readback)'
$vtOld = @{ '5' = @{ kind = 'valve'; state = 'ACKED'; mask = [long]1; value = [long]1; seq = [long]40; axes = @() }; '8' = @{ kind = 'valve'; state = 'ACKED'; mask = [long]1; value = [long]0; seq = [long]41; axes = @() } }
Check (-not [bool](Get-HeadPlcBelievedValveOn $vtOld 1 @{ valve_state = '0'; ack_seq = '30' })) '(6) g1-6 guard: only the newest ACKED ticket of the nozzle is read (an older ON under a newer OFF does not come back)'
Check (-not [bool](Get-HeadPlcBelievedValveOn $vt 2 @{ valve_state = '0'; ack_seq = '39' })) '(6) g1-6 guard: another nozzle is not affected'

# ============ (M) mutants ============
Test-MutantW 'link-pass-enters-no-safe-state' 'Invoke-HeadLinkPass' "Enter-HeadPlcSafeState 'head_plc_link_lost'" '$null = 0' @(
    @{ name = 'a-dead-sidecar-fires-the-stop-leg'; run = { $c = Invoke-LinkDeadCase 'exited'; (($c.after.fires - $c.before.fires) -eq 1) -and ($c.after.cause -ceq 'head_plc_link_lost') } },
    @{ name = 'a-lost-send-fires-the-stop-leg'; run = { $c = Invoke-LinkDeadCase 'lost'; (($c.after.fires - $c.before.fires) -eq 1) } }
)
Test-MutantW 'step-link-ignores-a-missing-socket' 'Step-HeadPlcLink' "if (`$armed -and (`$null -ne `$hl)) { return 'head_plc_link_lost' }" '$null = 0' @(
    @{ name = 'armed-with-no-socket-is-a-lost-link'; run = { New-World @{}; $script:headLink.sock = $null; (Step-HeadPlcLink $true) -ceq 'head_plc_link_lost' } }
)

Test-MutantW 'latch-forgets-the-mode-it-replaced' 'Invoke-HeadBackendLatch' '{ $script:headBackendPre = $latchedFrom }' '{ }' @(
    @{ name = 'the-latch-stop-fires-the-leg'; run = { $c = Invoke-LatchCase; (($c.after.fires - $c.before.fires) -eq 1) -and (($c.after.revokes - $c.before.revokes) -eq 1) } }
)
Test-MutantW 'revoke-gate-reads-only-the-live-mode' 'Revoke-GantryTokenOnStop' "if (`$hbRev -ceq 'refused') { `$hbRev = [string]`$script:headBackendPre }" '$null = 0' @(
    @{ name = 'a-latched-backend-still-revokes'; run = { $c = Invoke-LatchCase; (($c.after.revokes - $c.before.revokes) -eq 1) } }
)
Test-MutantW 'fire-gate-reads-only-the-live-mode' 'Invoke-StopHeadPlcFire' "if (`$hbFire -ceq 'refused') { `$hbFire = [string]`$script:headBackendPre }" '$null = 0' @(
    @{ name = 'a-latched-backend-still-fires'; run = { $c = Invoke-LatchCase; (($c.after.fires - $c.before.fires) -eq 1) } }
)
Test-MutantW 'legs-read-only-the-live-mode' 'New-StopLegs' "if (`$backend -ceq 'refused') { `$fireBackend = [string]`$script:headBackendPre }" '$null = 0' @(
    @{ name = 'the-latch-stop-record-carries-the-fire'; run = { $c = Invoke-LatchCase; $c.after.headLeg -ceq 'SENT NOT CONFIRMED' } }
)
Test-MutantW 'abort-span-takes-the-newest-that-has-a-span' 'Get-HeadPlcAbortSpan' '        if (-not (@($t.axes) -contains $axis)) { continue }' ('        if (-not (@($t.axes) -contains $axis)) { continue }' + "`n" + '        if (($st -cne ''ACKED'') -or ($null -eq @($t.spans)[0].from)) { continue }') @(
    @{ name = 'a-newer-ticket-without-a-span-hides-the-old-span'; run = { $tk = @{}; $tk['1'] = New-MoveTicket 1 'ACKED' 2 -1000 -3000; $tk['2'] = New-MoveTicket 2 'ACKED' 2 $null $null; $null -eq (Get-HeadPlcAbortSpan $tk 2) } },
    @{ name = 'a-newer-done-move-hides-the-old-span'; run = { $tk = @{}; $tk['1'] = New-MoveTicket 1 'ACKED' 2 -1000 -3000; $tk['2'] = New-MoveTicket 2 'DONE' 2 $null $null; $null -eq (Get-HeadPlcAbortSpan $tk 2) } },
    @{ name = 'three-resets-raise-once'; run = { $r = Invoke-RepeatedRaise; $q = @($r.rounds); ((Get-RelCount $q[0]) -eq 1) -and ((Get-RelCount $q[1]) -eq 0) -and ((Get-RelCount $q[2]) -eq 0) } }
)

Test-MutantW 'arm-failure-fires-no-stop' 'Complete-HeadPlcArmFailure' '$fire = Invoke-HeadPlcStopFire $src' '$fire = @{ outcome = ''SENT''; seq = 0; why = '''' }' @(
    @{ name = 'a-lost-arm-ticket-fires-the-stop'; run = { $c = Get-ArmCase 'lost'; ($c.fires.Count -eq 1) -and ($c.stopGen -gt $c.armGen) } },
    @{ name = 'an-unanswered-arm-ticket-fires-the-stop'; run = { $c = Get-ArmCase 'silent'; ($c.fires.Count -eq 1) } },
    @{ name = 'an-arm-that-never-shows-armed-fires-the-stop'; run = { $c = Get-ArmCase 'ignored'; ($c.fires.Count -eq 1) } },
    @{ name = 'a-throw-after-arm-fires-the-stop'; run = { $c = Get-ArmCase 'throws'; ($c.fires.Count -eq 1) } }
)
Test-MutantW 'readback-sentence-ignores-the-outcome' 'Get-HeadPlcArmStopSentence' 'if ($o -ceq ''SENT'') {' 'if ($true) {' @(
    @{ name = 'a-stop-that-cannot-leave-is-not-called-sent'; run = { $c = Get-ArmCase 'rb_not_sent'; ($c.why -match 'did NOT leave this PC') -and ($c.why -notmatch 'was sent a stop') } }
)
Test-MutantW 'no-leg-check-before-arm' 'Invoke-HeadPlcArm' '$legBeforeArm = [bool](Get-HeadPlcStopLegUp)' '$legBeforeArm = $true' @(
    @{ name = 'leg-down-before-arm-sends-no-arm'; run = { $c = Get-ArmCase 'leg_before_arm'; (-not $c.ok) -and ($c.armCount -eq 0) } }
)
Test-MutantW 'no-leg-check-after-armed' 'Invoke-HeadPlcArm' '$legAfterArm = [bool](Get-HeadPlcStopLegUp)' '$legAfterArm = $true' @(
    @{ name = 'leg-down-after-armed-fires-the-stop'; run = { $c = Get-ArmCase 'leg_after_armed'; (-not $c.ok) -and ($c.fires.Count -eq 1) } }
)

# The temporary directory of the model world and the end of the run.
Test-MutantW 'verdict-lists-nothing-unsent' 'Update-HeadPlcStopVerdict' "if (`$st -ceq 'NOT SENT') { `$legs.head.unsent = @('STOP_REQ head PLC') }" '$null = 0' @(
    @{ name = 'a-queued-write-that-did-not-leave-is-listed'; run = { $v = Get-NotSentVerdictLegs; ($null -ne $v.changed) -and (@($v.changed.head.unsent).Count -eq 1) } }
)
Test-MutantW 'hl1-socket-stays-inheritable' 'Connect-HeadLinkSocket' '[void](Set-HeadSocketNoInherit $sock)' '$null = 0' @(
    @{ name = 'the-hl1-socket-is-made-not-inheritable'; run = {
        $script:niCalls = 0
        function Set-HeadSocketNoInherit($s) { $script:niCalls = $script:niCalls + 1; return $true }
        $l = New-Object System.Net.Sockets.TcpListener -ArgumentList @([System.Net.IPAddress]::Loopback, 0)
        $l.Start()
        $sk = $null
        try { $sk = Connect-HeadLinkSocket ([int]([System.Net.IPEndPoint]$l.LocalEndpoint).Port) 1000 } finally { if ($null -ne $sk) { $sk.Close() }; $l.Stop() }
        ($script:niCalls -eq 1)
    } }
)
Test-MutantW 'pending-ignores-the-status' 'Test-HeadPlcAxisPending' 'if ($null -ne $fields) { return (Test-HeadPlcInitPending $tickets $fields $axis) }' '$null = 0' @(
    @{ name = 'an-aborted-acked-move-does-not-hold-an-idle-axis'; run = { New-AbortedWorld $null; $f = Get-HeadPlcFreshFields; ($null -ne $f) -and (-not (Test-HeadPlcAxisPending $script:headLink.tickets 1 $f)) } }
)
Test-MutantW 'token-gate-passes-no-status' 'Test-GantryPendingZ' 'Test-HeadPlcAnyZPending $tickets $pendFields' 'Test-HeadPlcAnyZPending $tickets' @(
    @{ name = 'the-token-gate-is-open-for-an-aborted-move'; run = { New-AbortedWorld $null; (-not (Test-GantryPendingZ)) } }
)
Test-MutantW 'work-gate-passes-no-status' 'Get-NozzleWorkGate' 'Test-HeadPlcAxisPending $plcTickets ($n - 1) $plcFresh' 'Test-HeadPlcAxisPending $plcTickets ($n - 1)' @(
    @{ name = 'the-work-gate-is-open-for-an-aborted-move'; run = { New-AbortedWorld $null; $g = Get-NozzleWorkGate 2; ($null -eq $g) -or ([string]$g.code -cne 'nozzle_moving') } }
)
Test-MutantW 'acked-on-valve-overruled-by-a-stale-status' 'Get-HeadPlcBelievedValveOn' 'if (-not (Test-HeadPlcSeqReached ([long]$acked.seq) $ackSeq)) { return $true }' '$null = 0' @(
    @{ name = 'an-acked-on-valve-is-on-until-its-seq-is-consumed'; run = { $vt = @{ '5' = @{ kind = 'valve'; state = 'ACKED'; mask = [long]1; value = [long]1; seq = [long]40; axes = @() } }; [bool](Get-HeadPlcBelievedValveOn $vt 1 @{ valve_state = '0'; ack_seq = '39' }) } }
)
try { Remove-HeadPlcSim } catch { }
try { Remove-Item -LiteralPath $simDir -Recurse -Force -ErrorAction Stop } catch { }
$script:headBackend = ''
'mutants: ' + $mutKilled + ' killed of ' + $mutTotal

"failures: $fails"
if ($fails -gt 0) { exit 1 }
exit 0
