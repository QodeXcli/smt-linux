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
# What was run against old code, as observed (a run on old code stops at the first call of a function that only the fix has, so it cannot show every case):
#   - against commit 8b3e813 (the report's): 29 checks of sections (1) to (3) and the start of (4) fail, and the run then stops at section (4) on the missing
#     Get-HeadPlcArmStopSentence; sections (4) to (7) were therefore not run as a whole against that code;
#   - section (8) against commit 9dc8631 (the code before it), each block run alone so that a missing function ends that block only: 22 checks fail. The blocks that
#     call Close-HeadPlcSessionTickets and Remove-HeadPlcOldTickets fail by the function being absent, and the mutants of section (8) cannot run there at all.
# The checks that are guards (they must hold on the old code and on the fix) say so in their text. The mutants (section M) each put one fix back, in a child scope, and a
# mutant that survives its probes fails the run.
#
#   (1) r1 item 1: a sidecar that dies or is lost while armed raises head_plc_link_lost at once (the REAL Invoke-HeadLinkPass and the REAL stop core).
#   (2) g1 item 1: the evidence latch's own stop fires the PLC stop leg and revokes the gantry token (the REAL Invoke-HeadBackendLatch and the REAL Invoke-Stop).
#   (3) g1 item 2: an assisted raise does not reuse the span of an older aborted move.
#   (4) r1 items 4, 8 and 30: the arm sequence after ARM was sent.
#   (5) r1 items 31, 40 and 41: the NOT SENT verdict, the HL1 socket's inheritance, the token hand-off.
#   (6) g1 items 4 and 6: the pending-move gates with an aborted ticket, and the valve belief against a stale status.
#   (7) g1 items 3, 11, 12, 23, 24 and 27: the resolver (the validated endpoint, the documents, ordinal comparisons, the strict text, the reason).
#   (8) r1 items 10, 23 and 52, g1 items 34 and 35: the ticket table closed out when the sidecar goes, pruned, and a wait_z that ends; the host's Z bounds under the
#       PLC; the head.plc_ticket rows (one shape, stamped when queued, written before the safe state of a stop).
#   (7b) group "tests", report item r1-70 (docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: tests"): two fail-closed address guards. The stop leg's reader
#       refuses a plc-sim host that is not 127.0.0.1 (and a bad port) and the stop leg then does not start; Test-HeadHostIsMachine reads "no prefix list" and "a host with
#       no /24" as a machine address, so plc-bench and plc-t13 resolve refused with no list; three mutants (the guard flipped, each null branch flipped).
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

# ============ (8) r1 items 10, 23 and 52, g1 items 34 and 35: the ticket table, the Z bounds and the rows ============
'(8) the ticket table is closed out when the sidecar goes, pruned, and wait_z is bounded; the host Z bounds; the head.plc_ticket rows'

# A ticket as the link makes it, with the fields the consumers read. $born is the monotonic time it was made (-1: no clock).
# The model clock starts at 100000, so a ticket 300 s old needs a later clock. The clock is moved by one assignment: Advance-Sim would run the physics for every 5 ms of it.
function Jump-SimClock([double]$ms) { [MachineSim]::Now = [MachineSim]::Now + $ms }
function New-SyntheticTicket([long]$id, [string]$state, [string]$kind, [int]$axis, [double]$born) {
    $op = 'MOVE_ABS'
    if ($kind -ceq 'valve') { $op = 'VALVE_SET' }
    if ($kind -ceq 'cmd') { $op = 'ARM' }
    $t = New-HeadPlcTicket $id $state '' $op
    $t.kind = $kind
    $t.born = $born
    $t.seq = [long]30000
    $t.axes = @()
    $t.targets = @()
    $t.spans = @()
    if ($kind -ceq 'move') { $t.axes = @($axis); $t.targets = @([long]-1000) }
    $t.suspectNoted = $true
    return $t
}

# ---- r1 item 10, part 1: a ticket's birth time, and the wait_z bound (Get-HeadPlcZWaitState is pure; the server hands it the clock)
# The model clock starts at 100000 ms and a birth time below 0 means "no clock", so it is moved well past the ages used below.
New-World @{}
Jump-SimClock 400000.0
$bornNow = [double](Get-MonoMs)
$tkNew = New-HeadPlcTicket 5 'SUBMITTED' '' 'MOVE_ABS'
Check (($null -ne $tkNew.born) -and ([double]$tkNew.born -eq $bornNow)) '(8) r1-10: a new ticket carries the monotonic time it was made'
$zbT = @{ '5' = (New-SyntheticTicket 5 'ACKED' 'move' 1 1000.0) }
Check ((Get-HeadPlcZWaitState $zbT 5 120999.0).state -ceq 'wait') '(8) r1-10: an ACKED Z ticket 119999 ms old is still waited for'
$zbOld = Get-HeadPlcZWaitState $zbT 5 121001.0
Check (($zbOld.state -ceq 'refused') -and ($zbOld.code -ceq 'head_plc_ticket_lost') -and ([string]$zbOld.why -like 'LOST*')) ('(8) r1-10: ... and 120001 ms old ends the wait as lost (' + [string]$zbOld.state + ' ' + [string]$zbOld.code + ')')
Check ((Get-HeadPlcZWaitState $zbT 5).state -ceq 'wait') '(8) r1-10: with no clock handed in the bound is not applied (the old call is unchanged)'
$zbNoBorn = @{ '5' = @{ id = 5; kind = 'move'; state = 'ACKED'; axes = @(1) } }
Check ((Get-HeadPlcZWaitState $zbNoBorn 5 900000.0).state -ceq 'wait') '(8) r1-10: a ticket with no birth time is never judged old'
$zbDone = @{ '5' = (New-SyntheticTicket 5 'DONE' 'move' 1 1000.0) }
Check ((Get-HeadPlcZWaitState $zbDone 5 900000.0).state -ceq 'done') '(8) r1-10: a DONE ticket is done however old it is'
# The server's dispatcher reads the clock itself.
$script:headLink.tickets['777'] = (New-SyntheticTicket 777 'ACKED' 'move' 2 ([double](Get-MonoMs) - 130000.0))
$script:headPlcZTicket['3'] = [long]777
$zwOld = Get-NozzleZWaitState 3
Check (($zwOld.state -ceq 'refused') -and ($zwOld.code -ceq 'head_plc_ticket_lost')) ('(8) r1-10: Get-NozzleZWaitState hands the clock over: a Z ticket open for 130 s ends the run wait as lost (' + [string]$zwOld.state + ' ' + [string]$zwOld.code + ')')
$script:headLink.tickets['777'].born = [double](Get-MonoMs) - 1000.0
Check ((Get-NozzleZWaitState 3).state -ceq 'wait') '(8) r1-10: ... and one that is 1 s old is waited for'
$script:headLink.tickets.Remove('777')
$script:headPlcZTicket = @{}

# ---- r1 item 10, part 2: the sidecar is gone with tickets open. The REAL Invoke-HeadLinkPass tears the sidecar down; the machine is disarmed, so no safe state is entered.
function New-OpenTicketsWorld {
    New-World @{}
    Set-HeadPlcSimCount 1 -1000; Set-HeadPlcSimCount 2 -1000; Set-HeadPlcSimCount 3 -1000
    Invoke-SimTicks 4
    $mv = { param($ax) @{ op = 'MOVE_ABS'; axes = @($ax); targets = @(-3000); speeds = @(1000); accels = @(20000); deltas = @(2000) } }
    $a = Submit-HeadPlcOp (& $mv 1)
    Invoke-SimTicks 6
    Set-HeadPlcSimSilent $true
    $b = Submit-HeadPlcOp (& $mv 2)
    $c = Submit-HeadPlcOp (& $mv 3)
    [void](Set-HeadPlcTicketState ($script:headLink.tickets[[string]$c.ticket]) 'QUEUED' '')
    $v = Submit-HeadPlcOp (New-HeadPlcValveOp 1 $true)
    $ctl = (New-SyntheticTicket 900 'DONE' 'move' 4 ([double](Get-MonoMs)))
    $script:headLink.tickets['900'] = $ctl
    $script:headPlcZTicket = @{ '3' = [long]$b.ticket }
    return @{ a = [long]$a.ticket; b = [long]$b.ticket; c = [long]$c.ticket; v = [long]$v.ticket }
}
function Get-TkState([long]$id) { $t = $script:headLink.tickets[[string]$id]; if ($null -eq $t) { return 'absent' }; return [string]$t.state }
function Invoke-SidecarKill {
    $proc = New-StubProc
    $proc.HasExited = $true
    $script:headLink.proc = $proc
    Invoke-HeadLinkPass
}

$ow = New-OpenTicketsWorld
$pre = @{ a = (Get-TkState $ow.a); b = (Get-TkState $ow.b); c = (Get-TkState $ow.c); v = (Get-TkState $ow.v) }
Check (($pre.a -ceq 'ACKED') -and ($pre.b -ceq 'SUBMITTED') -and ($pre.c -ceq 'QUEUED') -and ($pre.v -ceq 'SUBMITTED')) ('(8) r1-10 premise: tickets in ACKED, SUBMITTED, QUEUED and SUBMITTED (a valve) are open (' + ($pre.a, $pre.b, $pre.c, $pre.v -join ' ') + ')')
Check ((Test-GantryPendingZ) -and ((Get-NozzleZWaitState 3).state -ceq 'wait')) '(8) r1-10 premise: the token gate sees a Z move pending, and the run wait for nozzle 3 waits'
Invoke-SimTicks 2
$script:headLink.journal.Clear()
$simJ0 = $script:simJournal.Count
Invoke-SidecarKill
$post = @{ a = (Get-TkState $ow.a); b = (Get-TkState $ow.b); c = (Get-TkState $ow.c); v = (Get-TkState $ow.v); ctl = (Get-TkState 900) }
Check (($post.a -ceq 'LOST') -and ($post.b -ceq 'LOST') -and ($post.c -ceq 'LOST') -and ($post.v -ceq 'LOST')) ('(8) r1-10: the sidecar is gone: the ACKED, the SUBMITTED, the QUEUED and the valve ticket all end LOST (' + ($post.a, $post.b, $post.c, $post.v -join ' ') + ')')
$wBy = ($script:headLink.tickets[[string]$ow.b]).why
Check (([string]$wBy -ceq 'sidecar_gone') -and ([string]($script:headLink.tickets[[string]$ow.a]).outcome -ceq 'lost: unknown')) '(8) r1-10: ... why sidecar_gone, outcome unknown'
Check ($post.ctl -ceq 'DONE') '(8) r1-10: a ticket that had already ended is left as it was'
Check ((-not (Test-GantryPendingZ)) -and ($null -eq (Get-NozzleWorkGate 2) -or ([string](Get-NozzleWorkGate 2).code -cne 'nozzle_moving'))) '(8) r1-10: the gantry-token gate and the nozzle work gate are open again (the dead tickets no longer hold them)'
$zwGone = Get-NozzleZWaitState 3
Check (($zwGone.state -ceq 'refused') -and ($zwGone.code -ceq 'head_plc_ticket_lost')) ('(8) r1-10: the run wait for nozzle 3 ends refused as lost, not waiting for ever (' + [string]$zwGone.state + ' ' + [string]$zwGone.code + ')')
Check ($script:headLink.journal.Count -eq 4) ('(8) r1-10: four head.plc_ticket rows are queued, one per closed ticket (' + $script:headLink.journal.Count + ')')
Check ((Test-HeadPlcAxisSuspect 1) -and (Test-HeadPlcAxisSuspect 2) -and (Test-HeadPlcAxisSuspect 3) -and (-not (Test-HeadPlcAxisSuspect 4))) '(8) r1-10: the Z axes of the lost moves (axes 1, 2, 3) are marked suspect, and the axis of the finished ticket (4) is not'
Apply-HeadPlcTicketRows
$lostRows = @($script:simJournal | Where-Object { ($_.kind -ceq 'head.plc_ticket') -and ([string]$_.data.state -ceq 'LOST') -and ([string]$_.data.why -ceq 'sidecar_gone') })
Check ($lostRows.Count -eq 4) ('(8) r1-10: the tick writes the four LOST rows with why sidecar_gone (' + $lostRows.Count + ')')
Check ((Close-HeadPlcSessionTickets $script:headLink) -eq 0) '(8) r1-10: closing the session twice closes nothing the second time'

# ... a start that follows no stop of its own: the REAL Start-HeadLinkSidecar closes what is open before it tries a new sidecar. Its process start and its config read are stubs.
function Invoke-StartOverOpenTickets {
    $ow2 = New-OpenTicketsWorld
    $script:headLink.sock = $null
    & {
        function Stop-HeadLinkSidecar([int]$waitMs) { return 'stub' }
        function Read-HeadLinkConfig($f) { return @{ ok = $true } }
        function Start-HeadLinkProcess($d, $c) { return @{ ok = $false; why = 'stub: no process is started in this test' } }
        Start-HeadLinkSidecar $false
    }
    return @{ b = (Get-TkState $ow2.b); a = (Get-TkState $ow2.a) }
}
$so = Invoke-StartOverOpenTickets
Check (($so.b -ceq 'LOST') -and ($so.a -ceq 'LOST')) ('(8) r1-10: Start-HeadLinkSidecar closes the previous session''s open tickets before it starts a new sidecar (' + $so.a + ' ' + $so.b + ')')

# ---- r1 item 23: the table is pruned
function New-PruneWorld([int]$n, [bool]$withOpen = $true) {
    New-World @{}
    Jump-SimClock 400000.0
    $hl = $script:headLink
    $now = [double](Get-MonoMs)
    $old = $now - 300000.0
    $states = @('DONE', 'REFUSED', 'EXPIRED', 'DROPPED', 'LOST')
    for ($i = 1; $i -le $n; $i++) {
        $ax = $i % 8
        if ($ax -eq 6) { $ax = 7 }
        $hl.tickets[[string]$i] = (New-SyntheticTicket ([long]$i) ([string]$states[$i % 5]) 'move' $ax $old)
    }
    $mid = [int]($n / 2)
    if ($withOpen) {
        $hl.tickets['7'] = (New-SyntheticTicket 7 'ACKED' 'move' 2 $old)
        $hl.tickets['50'] = (New-SyntheticTicket 50 'ACKED' 'move' 6 $old)
        $hl.tickets['50'].spans = @(@{ axis = 6; from = [long]-1000; to = [long]-3000 })
        $hl.tickets['100'] = (New-SyntheticTicket 100 'DONE' 'move' 6 $old)
        $hl.tickets['11'] = (New-SyntheticTicket 11 'LOST' 'move' 0 $old)
        $hl.tickets['11'].suspectNoted = $false
        $hl.tickets['13'] = (New-SyntheticTicket 13 'DONE' 'move' 5 $old)
        $hl.tickets['15'] = (New-SyntheticTicket 15 'DONE' 'valve' 0 $old)
        $hl.tickets['17'] = (New-SyntheticTicket 17 'DONE' 'cmd' 0 $old)
        $hl.tickets[[string]$mid] = (New-SyntheticTicket ([long]$mid) 'DONE' 'move' 1 ($now - 1000.0))
        $hl.tickets[[string]($mid + 1)] = (New-SyntheticTicket ([long]($mid + 1)) 'DONE' 'move' 1 -1.0)
    }
    $hl.nextId = [long]$n
    $script:headPlcZTicket = @{ '6' = [long]13 }
    return @{ now = $now; mid = $mid; n = $n }
}
function Get-PruneFacts([int]$n) {
    $pw = New-PruneWorld $n
    $hl = $script:headLink
    $before = @{ count = [int]$hl.tickets.Count; s15 = (Get-HeadPlcTicketState 15); span6 = (Get-HeadPlcAbortSpan $hl.tickets 6) }
    $removed = Remove-HeadPlcOldTickets $hl $pw.now @($script:headPlcZTicket.Values)
    $after = @{ count = [int]$hl.tickets.Count; s15 = (Get-HeadPlcTicketState 15); span6 = (Get-HeadPlcAbortSpan $hl.tickets 6) }
    return @{ pw = $pw; before = $before; after = $after; removed = $removed; has = { param($i) $script:headLink.tickets.ContainsKey([string]$i) } }
}
$pf = Get-PruneFacts 5000
$hasP = $pf.has
Check (($pf.before.count -eq 5000) -and ($pf.removed -gt 4000) -and ($pf.after.count -lt 300) -and (($pf.before.count - $pf.after.count) -eq $pf.removed)) ('(8) r1-23: 5000 tickets are pruned to ' + $pf.after.count + ' (' + $pf.removed + ' removed)')
Check ((& $hasP 7) -and (& $hasP 50) -and (& $hasP 11)) '(8) r1-23: an open ticket (ACKED), and a LOST move whose suspect mark is not noted yet, are never pruned'
Check ((& $hasP 13) -and (& $hasP $pf.pw.mid)) '(8) r1-23: the Z ticket that wait_z names, and a ticket younger than the window, are kept'
Check (& $hasP ($pf.pw.mid + 1)) '(8) r1-23: a ticket with no birth time is kept'
Check ((& $hasP 100) -and (& $hasP 5000) -and (& $hasP 4801) -and (-not (& $hasP 4800))) '(8) r1-23: the newest move ticket of an axis, and the newest 200 ids, are kept; older ones are not'
Check ((-not (& $hasP 1)) -and (-not (& $hasP 2)) -and (-not (& $hasP 15)) -and (-not (& $hasP 17)) -and (-not (& $hasP 3000))) '(8) r1-23: old ended tickets (including a valve and a command ticket) are removed'
Check (($pf.before.s15 -ceq 'DONE') -and ($pf.after.s15 -ceq 'REFUSED') -and (Test-HeadPlcTicketReached 15 'DONE')) '(8) r1-23: a pruned id resolves as an unknown one does: REFUSED, and a wait on it ends'
Check (($null -eq $pf.before.span6) -and ($null -eq $pf.after.span6)) '(8) r1-23: the abort span of an axis is the same after the prune (the newer DONE move still hides the older ACKED span)'
$script:headPlcZTicket = @{ '6' = [long]13 }
Check ((Get-NozzleZWaitState 6).state -ceq 'done') '(8) r1-23: the run wait for the nozzle whose ticket was kept still reads it (done)'
$pfSmall = New-PruneWorld 500 $false
Check (((Remove-HeadPlcOldTickets $script:headLink $pfSmall.now @()) -eq 0) -and ($script:headLink.tickets.Count -eq 500)) '(8) r1-23: a table under the size is not touched'
$pfYoung = New-PruneWorld 700 $false
Check (((Remove-HeadPlcOldTickets $script:headLink ($pfYoung.now - 299000.0) @()) -eq 0) -and ($script:headLink.tickets.Count -eq 700)) '(8) r1-23: tickets younger than the window are not touched, however many there are'
# The tick prunes (the REAL Update-HeadPlcLink), after it has flushed the rows.
$pfTick = New-PruneWorld 700 $false
$tickBefore = $script:headLink.tickets.Count
Update-HeadPlcLink
Check (($tickBefore -eq 700) -and ($script:headLink.tickets.Count -lt 300)) ('(8) r1-23: the tick prunes the table (' + $tickBefore + ' to ' + $script:headLink.tickets.Count + ')')
Check ($script:headLink.tickets.ContainsKey('13')) '(8) r1-23: ... and the tick keeps the Z ticket that wait_z names (ticket 13 here, an old ended ticket)'
$script:headPlcZTicket = @{}

# ---- r1 item 52: the host's two Z bounds under the PLC
New-World @{}
$zfk = @{ cv = '3'; z = '-4000:-300:0:0:0:0:0:0' }
$zOver = New-HeadPlcZMoveOp 1 500 4000 100 100 $zfk @{} 1000 20000 2.0 42
Check ((-not $zOver.ok) -and ($zOver.code -ceq 'z_travel_limit') -and ([string]$zOver.why -like '*Z limit*max 42 mm*')) ('(8) r1-52: a known Z that would go to 45 mm with a 42 mm limit is refused, z_travel_limit (' + [string]$zOver.code + ')')
Check ((New-HeadPlcZMoveOp 1 200 4000 100 100 $zfk @{} 1000 20000 2.0 42).ok) '(8) r1-52: ... exactly the limit (4200 steps) is accepted'
Check ((New-HeadPlcZMoveOp 1 500 4000 100 100 $zfk @{} 1000 20000 2.0 50).ok) '(8) r1-52: ... a looser limit accepts the same move'
Check ((New-HeadPlcZMoveOp 1 500 4000 100 100 $zfk @{} 1000 20000 2.0).ok) '(8) r1-52: ... with no limit handed in (the old call) nothing is checked, as before'
$zTop = New-HeadPlcZMoveOp 2 -500 300 100 100 @{ cv = '3'; z = '0:-300:0:0:0:0:0:0' } @{} 1000 20000 2.0 42
Check ((-not $zTop.ok) -and ($zTop.code -ceq 'z_travel_limit') -and ([string]$zTop.why -like '*above Z home*')) ('(8) r1-52: a known Z moved up past the top is refused, z_travel_limit (' + [string]$zTop.code + ')')
Check ((New-HeadPlcZMoveOp 2 -300 300 100 100 @{ cv = '3'; z = '0:-300:0:0:0:0:0:0' } @{} 1000 20000 2.0 42).ok) '(8) r1-52: ... exactly to the top is accepted'
$zUnk = New-HeadPlcZMoveOp 3 -100 0 100 100 @{ cv = '0'; z = '0:0:0:0:0:0:0:0' } @{} 1000 20000 2.0 42
Check ($zUnk.ok -and ($zUnk.op -ceq 'MOVE_REL') -and (-not $zUnk.known)) '(8) r1-52: an unknown Z is untouched by the bounds (only the capped raise, as before)'

# The route: nothing is recorded or submitted on a refusal. The Z-down token gate (S10b) is not what is tested here, so the test stands in for it.
function Invoke-ZRouteCase([int]$steps, [long]$startSteps) {
    New-InitWorld @{}
    # The Reset route releases the stop halt when its sequence ends; the init world leaves it set, and the route would refuse stop_halted.
    $script:stopSync.halt = $false
    $script:feederSync.halt = $false
    Invoke-SimTicks 6
    Update-HeadPlcLink
    $script:machineState.z_heights['z_2'] = [long]$startSteps
    $reqs0 = @(Get-HeadPlcSimReqs).Count
    $tk0 = [int]$script:headLink.tickets.Count
    $zl0 = [long]$script:machineState.z_heights['z_2']
    $res = ''
    & {
        function Get-NozzleZDownTokenRefusal([int]$noz) { return $null }
        $script:zRouteRes = [string](Move-NozzleZPlc 2 $steps)
    }
    $res = [string]$script:zRouteRes
    return @{ res = $res; code = [string]$script:headPlcLastCode; reqs = (@(Get-HeadPlcSimReqs).Count - $reqs0); tickets = ([int]$script:headLink.tickets.Count - $tk0); zl = [long]$script:machineState.z_heights['z_2']; zl0 = $zl0 }
}
$zrDeep = Invoke-ZRouteCase 500 4000
Check (($zrDeep.res -like '*Z limit*') -and ($zrDeep.code -ceq 'z_travel_limit') -and ($zrDeep.reqs -eq 0) -and ($zrDeep.tickets -eq 0) -and ($zrDeep.zl -eq $zrDeep.zl0)) ('(8) r1-52: the route refuses a move to 45 mm (limit 42 mm): z_travel_limit, nothing submitted, no ticket, the height unchanged (' + $zrDeep.code + ', reqs ' + $zrDeep.reqs + ', tickets ' + $zrDeep.tickets + ')')
$zrTop = Invoke-ZRouteCase -500 0
Check (($zrTop.res -like '*above Z home*') -and ($zrTop.code -ceq 'z_travel_limit') -and ($zrTop.reqs -eq 0) -and ($zrTop.tickets -eq 0) -and ($zrTop.zl -eq $zrTop.zl0)) ('(8) r1-52: the route refuses an up move from the top: z_travel_limit, nothing submitted, no ticket (' + $zrTop.code + ', reqs ' + $zrTop.reqs + ', tickets ' + $zrTop.tickets + ')')
$zrOk = Invoke-ZRouteCase 400 0
Check (($zrOk.res -ceq '') -and ($zrOk.tickets -eq 1) -and ($zrOk.reqs -ge 1)) ('(8) r1-52: a move inside the bounds is submitted as before (res "' + $zrOk.res + '", tickets ' + $zrOk.tickets + ')')

# ---- g1 items 34 and 35: the rows
New-World @{}
$script:headLink.journal.Clear()
$script:simJournal.Clear()
$rowT = New-SyntheticTicket 31 'DONE' 'move' 1 ([double](Get-MonoMs))
[void](Add-HeadPlcTicketRow $script:headLink 31 $rowT 'DONE' '')
$rowR = New-SyntheticTicket 32 'REFUSED' 'move' 1 ([double](Get-MonoMs))
[void](Set-HeadPlcTicketState $rowR 'REFUSED' 'limit')
[void](Add-HeadPlcTicketRow $script:headLink 32 $rowR 'REFUSED' 'limit')
$rowE = New-SyntheticTicket 33 'EXPIRED' 'move' 1 ([double](Get-MonoMs))
[void](Add-HeadPlcTicketRow $script:headLink 33 $rowE 'EXPIRED' '')
$rowL = New-SyntheticTicket 34 'LOST' 'move' 1 ([double](Get-MonoMs))
$rowL.outcome = 'lost: consumed'
[void](Add-HeadPlcTicketRow $script:headLink 34 $rowL 'LOST' 'restart')
$rowA = New-SyntheticTicket 35 'DONE' 'cmd' 0 ([double](Get-MonoMs))
[void](Add-HeadPlcTicketRow $script:headLink 35 $rowA 'DONE' 'acked')
$rowV = New-SyntheticTicket 36 'DONE' 'verb' 0 ([double](Get-MonoMs))
$rowV.detail = @{ outcome = 'cleared'; ack = 'OK' }
[void](Add-HeadPlcTicketRow $script:headLink 36 $rowV 'DONE' 'verb')
Apply-HeadPlcTicketRows
# A restart LOST row (the restart plan's), written by the REAL Apply-HeadPlcRestartLoss.
$rsT = New-SyntheticTicket 40 'ACKED' 'move' 2 ([double](Get-MonoMs))
$rsT.seq = [long]9
$script:headLink.tickets['40'] = $rsT
$script:headLink.restart = @{ fields = @{ lost = '9'; lost_outcome = 'consumed'; ack = 'ACCEPTED' }; atMs = 0.0; handled = $false }
Apply-HeadPlcRestartLoss
$tkRows = @($script:simJournal | Where-Object { [string]$_.kind -ceq 'head.plc_ticket' })
Check ($tkRows.Count -eq 7) ('(8) g1-35: seven rows were written, one per ticket above and the restart LOST row (' + $tkRows.Count + ')')
$shapeBad = @()
foreach ($r in $tkRows) {
    foreach ($k in @('ticket', 'op', 'seq', 'state', 'why', 'outcome')) { if (-not $r.data.ContainsKey($k)) { $shapeBad += ('ticket ' + [string]$r.data.ticket + ' lacks ' + $k) } }
}
Check ($shapeBad.Count -eq 0) ('(8) g1-35: every head.plc_ticket row carries ticket, op, seq, state, why and outcome' + $(if ($shapeBad.Count -gt 0) { ' (' + ($shapeBad -join '; ') + ')' } else { '' }))
$rsRow = @($tkRows | Where-Object { [string]$_.data.why -ceq 'sidecar_restart' })
Check (($rsRow.Count -eq 1) -and ([string]$rsRow[0].data.op -ceq 'MOVE_ABS') -and ([string]$rsRow[0].data.kind -ceq 'move') -and ([long]$rsRow[0].data.lost -eq 9)) '(8) g1-35: the restart LOST row carries op (and still kind, lost and restart)'
$stampBad = @()
foreach ($r in $tkRows) {
    $qa = [string]$r.data.queued_at
    if (-not [regex]::IsMatch($qa, '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z$')) { $stampBad += ('ticket ' + [string]$r.data.ticket + ' queued_at "' + $qa + '"') }
    if (-not ($r.data.ContainsKey('queued_mono_ms') -and ([double]$r.data.queued_mono_ms -ge 0))) { $stampBad += ('ticket ' + [string]$r.data.ticket + ' has no queued_mono_ms') }
}
Check ($stampBad.Count -eq 0) ('(8) g1-34: every row is stamped with the time it was queued (queued_at, queued_mono_ms)' + $(if ($stampBad.Count -gt 0) { ' (' + ($stampBad -join '; ') + ')' } else { '' }))

# A DONE seen inside the wait that serves a stop is written before the stop's safe_state row (the REAL Invoke-Stop).
function Invoke-StopOrderCase {
    New-World @{}
    $script:machineState.armed = $true
    $script:machineState.gantry_enabled = $true
    Invoke-SimTicks 3
    Update-HeadPlcLink
    $script:headLink.journal.Clear()
    $script:simJournal.Clear()
    $rowS = New-SyntheticTicket 61 'DONE' 'move' 1 ([double](Get-MonoMs))
    [void](Add-HeadPlcTicketRow $script:headLink 61 $rowS 'DONE' '')
    Invoke-Stop 'a stop with a ticket row queued' 'other'
    $order = @($script:simJournal | ForEach-Object { [string]$_.kind })
    return @{ iTk = [array]::IndexOf($order, 'head.plc_ticket'); iSs = [array]::IndexOf($order, 'safe_state'); left = [int]$script:headLink.journal.Count }
}
$so2 = Invoke-StopOrderCase
Check (($so2.iTk -ge 0) -and ($so2.iSs -ge 0) -and ($so2.iTk -lt $so2.iSs)) ('(8) g1-34: the stop writes the queued head.plc_ticket row before its safe_state row (positions ' + $so2.iTk + ' and ' + $so2.iSs + ')')
Check ($so2.left -eq 0) '(8) g1-34: ... and the tick finds nothing left to write for it'
$script:headPlcZTicket = @{}

# ============ (7) g1 items 3, 11, 12, 23, 24 and 27: the resolver ============
'(7) the resolver: the validated endpoint, the documents, ordinal comparisons, the strict text, the reason'
$sh = [string][char]0xAD      # a soft hyphen: invisible, and equal to nothing under an ordinal comparison, but "equal" under a culture one
$zw = [string][char]0x200B    # a zero-width space
$script:s7Saved = @{
    cfg = $script:headPlcCfg; ep = $script:headPlcEndpoint; vp = $script:headPlcValvePolicy; t13 = $script:headT13Window; pfx = $script:headRefusedPrefixes
    nic = $script:headNicOnMachine; nw = $script:headNetWatchOn; be = $script:headBackend; why = $script:headBackendWhy; cache = $script:headPlcInfoCache
}
$script:s7Tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('hpreview7-' + [guid]::NewGuid().ToString('N'))
[void][System.IO.Directory]::CreateDirectory($script:s7Tmp)
$script:s7Utf8 = New-Object System.Text.UTF8Encoding($false)
$script:s7Pfx = @('10.254.0', '10.254.1', '10.254.2')
$script:s7Now = [DateTime]::UtcNow
$script:s7GateOpen = [System.IO.File]::ReadAllText((Join-Path $Root 'docs/HEAD-PLC-GATE.json'), (New-Object System.Text.UTF8Encoding($false, $true)))
$script:s7GatePass = $script:s7GateOpen.Replace('"G3": "open"', '"G3": "pass"')
$script:s7GateBench = $script:s7GateOpen.Replace('"bench_sessions": []', '"bench_sessions": [{"id": "b1"}]')
$script:s7GatePath = Join-Path $script:s7Tmp 'gate.json'
$script:s7ResPath = Join-Path $script:s7Tmp 'residuals.md'
[System.IO.File]::WriteAllText($script:s7GatePath, $script:s7GateOpen, $script:s7Utf8)
[System.IO.File]::WriteAllText($script:s7ResPath, '', $script:s7Utf8)
$s7SimBody = '"host": "127.0.0.1", "port": 5020, "bench_session": null'
function New-S7Hb([string]$backend, [string]$plcBody, [string]$linkJson = '"link": {"python": "/usr/bin/python3"}') {
    $t = '{"schema": 1, "head": {"backend": "' + $backend + '"}, "plc": {' + $plcBody + '}'
    if ($linkJson -ne '') { $t = $t + ', ' + $linkJson }
    return ($t + '}')
}
function Resolve-S7([string]$hb, [string]$gate = $script:s7GateOpen, [string]$res = '', [bool]$nic = $false) {
    return (Resolve-HeadBackendText $hb $gate $res $script:s7Now $script:s7Pfx $nic)
}
# Resolves a plc-sim file on disk, edits the file, and answers what the stop leg's reader, the sidecar's reader and the address row give afterwards.
function Invoke-S7Scenario {
    $hbp = Join-Path $script:s7Tmp 'sc-head-backend.json'
    [System.IO.File]::WriteAllText($hbp, (New-S7Hb 'plc-sim' '"host": "127.0.0.1", "port": 5020, "bench_session": null'), $script:s7Utf8)
    $script:headBackend = 'plc-sim'
    $script:headPlcEndpoint = $null
    $r = Resolve-HeadBackend $hbp $script:s7GatePath $script:s7ResPath '10.254.0.11' '10.254.1.116' '10.254.2.116'
    [System.IO.File]::WriteAllText($hbp, (New-S7Hb 'plc-sim' '"host": "127.0.0.1", "port": 5099, "abort_hold_ms": 7000, "bench_session": null' '"link": {"python": "/usr/bin/other"}'), $script:s7Utf8)
    $script:headPlcInfoCache = $null
    return @{ r = $r; ep = (Read-HeadPlcStopEndpoint $hbp); cfg = (Read-HeadLinkConfig $hbp); addr = (Get-HeadPlcAddress $hbp) }
}
# Resolves a file of the given backend text against a gate file that cannot be read (bytes that are not UTF-8); answers the result, or the text of what it threw.
function Invoke-S7BadDocs([string]$hbText, [bool]$gateBad = $true, [bool]$resBad = $true) {
    $hbp = Join-Path $script:s7Tmp 'bd-head-backend.json'
    $badGate = Join-Path $script:s7Tmp 'bad-gate.json'
    $badRes = Join-Path $script:s7Tmp 'bad-residuals.md'
    [System.IO.File]::WriteAllText($hbp, $hbText, $script:s7Utf8)
    # Bytes that are not UTF-8 and do not look like a byte order mark (FF FE would be read as UTF-16, not refused).
    [System.IO.File]::WriteAllBytes($badGate, [byte[]](0x41, 0xC3, 0x28, 0x42))
    [System.IO.File]::WriteAllBytes($badRes, [byte[]](0x41, 0xC3, 0x28, 0x42))
    $gp = $script:s7GatePath
    if ($gateBad) { $gp = $badGate }
    $rp = $script:s7ResPath
    if ($resBad) { $rp = $badRes }
    try { return @{ r = (Resolve-HeadBackend $hbp $gp $rp '10.254.0.11' '10.254.1.116' '10.254.2.116'); threw = '' } } catch { return @{ r = $null; threw = $_.Exception.Message } }
}

try {
    # ---- the committed files are strict objects (the new check must not refuse them)
    Check ((Test-HeadStrictObjectText $script:s7GateOpen) -ceq '') '(7) the committed docs/HEAD-PLC-GATE.json is a strict JSON object'
    $exText = [System.IO.File]::ReadAllText((Join-Path $Root 'head-backend.example.json'), (New-Object System.Text.UTF8Encoding($false, $true)))
    Check ((Test-HeadStrictObjectText $exText) -ceq '') '(7) the committed head-backend.example.json is a strict JSON object'
    Check ((Test-HeadStrictObjectText '{"a": [1, 2, {"b": [true, false, null, -1.5e+3, "x//y''z,]"]}], "c": "\" // not a comment"}') -ceq '') '(7) nested arrays, numbers, and slashes, quotes and commas inside strings are accepted'

    # ---- g1 item 23: the resolver checks what the readers check
    $good = Resolve-S7 (New-S7Hb 'plc-sim' $s7SimBody)
    Check (($good.backend -ceq 'plc-sim') -and ($good.endpoint.host -ceq '127.0.0.1') -and ($good.endpoint.port -eq 5020) -and ($good.endpoint.abort_hold_ms -eq 5000) -and ($good.endpoint.python -ceq '/usr/bin/python3')) '(7) a good plc-sim file resolves and carries the endpoint it validated'
    $bad23 = @(
        @{ n = 'plc-sim on ::1'; hb = (New-S7Hb 'plc-sim' '"host": "::1", "port": 5020, "bench_session": null'); w = 'plc.host' },
        @{ n = 'plc-sim with no port'; hb = (New-S7Hb 'plc-sim' '"host": "127.0.0.1", "bench_session": null'); w = 'plc.port' },
        @{ n = 'plc-sim with port 0'; hb = (New-S7Hb 'plc-sim' '"host": "127.0.0.1", "port": 0, "bench_session": null'); w = 'plc.port' },
        @{ n = 'plc-sim with port 65536'; hb = (New-S7Hb 'plc-sim' '"host": "127.0.0.1", "port": 65536, "bench_session": null'); w = 'plc.port' },
        @{ n = 'plc-sim with a port that is a word'; hb = (New-S7Hb 'plc-sim' '"host": "127.0.0.1", "port": "abc", "bench_session": null'); w = 'plc.port' },
        @{ n = 'plc-sim with abort_hold_ms 0'; hb = (New-S7Hb 'plc-sim' '"host": "127.0.0.1", "port": 5020, "abort_hold_ms": 0, "bench_session": null'); w = 'abort_hold_ms' },
        @{ n = 'plc-sim with abort_hold_ms 60001'; hb = (New-S7Hb 'plc-sim' '"host": "127.0.0.1", "port": 5020, "abort_hold_ms": 60001, "bench_session": null'); w = 'abort_hold_ms' },
        @{ n = 'plc-sim with abort_hold_ms a string'; hb = (New-S7Hb 'plc-sim' '"host": "127.0.0.1", "port": 5020, "abort_hold_ms": "5000", "bench_session": null'); w = 'abort_hold_ms' },
        @{ n = 'plc-sim with abort_hold_ms a fraction'; hb = (New-S7Hb 'plc-sim' '"host": "127.0.0.1", "port": 5020, "abort_hold_ms": 1.5, "bench_session": null'); w = 'abort_hold_ms' },
        @{ n = 'plc-sim with no link object'; hb = (New-S7Hb 'plc-sim' $s7SimBody ''); w = 'link.python' },
        @{ n = 'plc-sim with a relative link.python'; hb = (New-S7Hb 'plc-sim' $s7SimBody '"link": {"python": "python3"}'); w = 'link.python' }
    )
    foreach ($c in $bad23) {
        $r = Resolve-S7 $c.hb
        Check (($r.backend -ceq 'refused') -and ([string]$r.why).Contains($c.w)) ('(7) ' + $c.n + ' resolves refused, with the reason (' + $r.backend + ': ' + [string]$r.why + ')')
    }
    $benchBody = '"host": "10.20.30.40", "port": 502, "bench_session": "b1"'
    $b1 = Resolve-S7 (New-S7Hb 'plc-bench' $benchBody) $script:s7GateBench
    Check (($b1.backend -ceq 'plc-bench') -and ($b1.endpoint.port -eq 502) -and ($b1.endpoint.host -ceq '10.20.30.40')) '(7) a good plc-bench file resolves and carries its endpoint'
    $b2 = Resolve-S7 (New-S7Hb 'plc-bench' '"host": "10.20.30.40", "port": 0, "bench_session": "b1"') $script:s7GateBench
    Check (($b2.backend -ceq 'refused') -and ([string]$b2.why).Contains('plc.port')) '(7) a plc-bench file with port 0 resolves refused'
    $b3 = Resolve-S7 (New-S7Hb 'plc-bench' $benchBody '') $script:s7GateBench
    Check (($b3.backend -ceq 'refused') -and ([string]$b3.why).Contains('link.python')) '(7) a plc-bench file with no link.python resolves refused'

    # ---- g1 item 3: the stop leg and the sidecar are started from the values validated at boot, whatever the file says later
    $sc = Invoke-S7Scenario
    Check (($sc.r.backend -ceq 'plc-sim') -and $sc.ep.ok -and ($sc.ep.port -eq 5020)) ('(7) the stop leg is given port 5020, validated at boot, after the file was edited to 5099 (got ' + $sc.ep.port + ')')
    Check ($sc.cfg.ok -and ($sc.cfg.port -eq 5020) -and ($sc.cfg.abort_hold_ms -eq 5000) -and ($sc.cfg.python -ceq '/usr/bin/python3')) ('(7) the sidecar is given port 5020, hold 5000 and the first python, not the edited file (got ' + $sc.cfg.port + ', ' + $sc.cfg.abort_hold_ms + ', ' + $sc.cfg.python + ')')
    Check ([int]$sc.addr.port -eq 5020) '(7) the address row shows the endpoint in use'
    $script:headPlcEndpoint = $null
    $fb = Read-HeadLinkConfig (Join-Path $script:s7Tmp 'sc-head-backend.json')
    Check ($fb.ok -and ($fb.port -eq 5099) -and ($fb.abort_hold_ms -eq 7000)) '(7) with no resolver having run, the reader still reads and checks the file (the tests of the readers rely on it)'

    # ---- g1 item 11: an explicit vendor-udp touches neither document; a PLC mode fails closed on an unreadable one
    $vd = Invoke-S7BadDocs '{"schema": 1, "head": {"backend": "vendor-udp"}}'
    Check (($vd.threw -eq '') -and ($null -ne $vd.r) -and ($vd.r.backend -ceq 'vendor-udp')) ('(7) vendor-udp resolves with unreadable gate and residuals documents (threw: ' + $vd.threw + ')')
    $pd = Invoke-S7BadDocs (New-S7Hb 'plc-sim' $s7SimBody)
    Check (($pd.threw -eq '') -and ($null -ne $pd.r) -and ($pd.r.backend -ceq 'refused') -and ([string]$pd.r.why).Contains('HEAD-PLC-GATE.json could not be read')) ('(7) plc-sim with an unreadable gate document is refused, with the reason (threw: ' + $pd.threw + '; ' + $(if ($null -ne $pd.r) { [string]$pd.r.why } else { '' }) + ')')

    $pr = Invoke-S7BadDocs (New-S7Hb 'plc-sim' $s7SimBody) $false $true
    Check (($pr.threw -eq '') -and ($null -ne $pr.r) -and ($pr.r.backend -ceq 'refused') -and ([string]$pr.r.why).Contains('SAFETY-RESIDUALS.md could not be read')) ('(7) plc-sim with an unreadable residuals document is refused, with the reason (threw: ' + $pr.threw + '; ' + $(if ($null -ne $pr.r) { [string]$pr.r.why } else { '' }) + ')')

    # ---- g1 item 12: ordinal comparisons
    $dropSh = $s7SimBody.Replace('"bench_session": null', '"valve_policy_on_stop": "dr' + $sh + 'op", "bench_session": null')
    $dropZw = $s7SimBody.Replace('"bench_session": null', '"valve_policy_on_stop": "dr' + $zw + 'op", "bench_session": null')
    $dropOk = $s7SimBody.Replace('"bench_session": null', '"valve_policy_on_stop": "drop", "bench_session": null')
    $r = Resolve-S7 (New-S7Hb 'plc-sim' $dropOk) $script:s7GatePass
    Check (($r.backend -ceq 'plc-sim') -and ([string]$r.valve_policy -ceq 'drop')) '(7) control: drop with G3 recorded as pass resolves, with the policy drop'
    $r = Resolve-S7 (New-S7Hb 'plc-sim' $dropSh) $script:s7GatePass
    Check (($r.backend -ceq 'refused') -and ([string]$r.why).Contains('must be the string')) ('(7) a policy spelt with a soft hyphen inside drop is refused (' + $r.backend + ')')
    $r = Resolve-S7 (New-S7Hb 'plc-sim' $dropZw) $script:s7GatePass
    Check (($r.backend -ceq 'refused') -and ([string]$r.why).Contains('must be the string')) ('(7) a policy spelt with a zero-width space inside drop is refused (' + $r.backend + ')')
    $r = Resolve-S7 (New-S7Hb 'plc-sim' $dropOk) ($script:s7GatePass.Replace('"G3": "pass"', '"G3": "pa' + $sh + 'ss"'))
    Check (($r.backend -ceq 'refused') -and ([string]$r.why).Contains('G3')) ('(7) drop with G3 spelt pa<soft hyphen>ss is refused (' + $r.backend + ')')
    $r = Resolve-S7 (New-S7Hb ('plc-s' + $sh + 'im') $s7SimBody)
    Check ($r.backend -ceq 'refused') ('(7) a head.backend spelt plc-s<soft hyphen>im is refused (' + $r.backend + ')')
    $r = Resolve-S7 ('{"schema": 1, "head": {"backend": "vendor' + $sh + '-udp"}}')
    Check ($r.backend -ceq 'refused') ('(7) a head.backend spelt vendor<soft hyphen>-udp is refused, not taken for vendor-udp (' + $r.backend + ')')
    $r = Resolve-S7 (New-S7Hb 'plc-sim' ('"ho' + $sh + 'st": "127.0.0.1", "port": 5020, "bench_session": null'))
    Check (($r.backend -ceq 'refused') -and ([string]$r.why).Contains('unknown key')) ('(7) a plc key spelt ho<soft hyphen>st is an unknown key (' + $r.backend + ')')
    $r = Resolve-S7 ('{"schema": 1, "sch' + $sh + 'ema": 2, "head": {"backend": "vendor-udp"}}')
    Check (($r.backend -ceq 'refused') -and ([string]$r.why).Contains('unknown key')) ('(7) a top-level key spelt sch<soft hyphen>ema is an unknown key (' + $r.backend + ')')
    $script:s7Res = "# Synthetic residuals`n`n" + $script:HeadGateBegin + "`nGO given`n" + $script:HeadGateEnd + "`n"
    $sha = Get-HeadSha256Hex "GO given`n"
    $gateGo = $script:s7GateOpen.Replace('"verdict": "NO-GO"', '"verdict": "GO"').Replace('"residuals_sha256": null', '"residuals_sha256": "' + $sha + '"')
    $r = Resolve-S7 (New-S7Hb 'plc-sim' $s7SimBody) $gateGo $script:s7Res
    Check ($r.backend -ceq 'plc-sim') '(7) control: a GO whose hash checks out resolves plc-sim'
    $r = Resolve-S7 (New-S7Hb 'plc-sim' $s7SimBody) ($gateGo.Replace('"verdict": "GO"', '"verdict": "G' + $sh + 'O"')) $script:s7Res
    Check (($r.backend -ceq 'refused') -and ([string]$r.why).Contains('verdict')) ('(7) a verdict spelt G<soft hyphen>O is refused, not read as a GO or a NO-GO (' + $r.backend + ')')
    $pn = ConvertFrom-Json -InputObject ('{"ho' + $sh + 'st": "x"}')
    Check ($null -eq (Get-HeadPropertyValue $pn 'host')) '(7) a property named ho<soft hyphen>st is not found as host'
    Check ((Get-HeadPlcValvePolicyCode ('dr' + $sh + 'op')) -eq -1) '(7) the code lookup answers -1 for a name that is not a key of the table, not 0 (hold)'
    Check (((Get-HeadPlcValvePolicyCode 'hold') -eq 0) -and ((Get-HeadPlcValvePolicyCode 'drop') -eq 1)) '(7) the code lookup still answers 0 for hold and 1 for drop'
    New-World @{}
    $rb = Test-HeadPlcValvePolicyReadback $script:headLink 'hold' ([double](Get-MonoMs))
    $rbSh = Test-HeadPlcValvePolicyReadback $script:headLink ('ho' + $sh + 'ld') ([double](Get-MonoMs))
    Check ([bool]$rb.ok -and (-not [bool]$rbSh.ok)) ('(7) the step 9 readback accepts hold and refuses a name spelt with a soft hyphen (' + [bool]$rb.ok + ', ' + [bool]$rbSh.ok + ': ' + [string]$rbSh.why + ')')

    # ---- g1 item 24: a head-backend.json that is not one strict JSON object is refused on every edition
    $vend = '{"schema": 1, "head": {"backend": "vendor-udp"}}'
    $corpus = @(
        @{ n = 'a top-level array holding the object'; t = '[' + $vend + ']' },
        @{ n = 'a top-level array holding a plc-sim object'; t = '[' + (New-S7Hb 'plc-sim' $s7SimBody) + ']' },
        @{ n = 'a line comment before the object'; t = "// note`n" + $vend },
        @{ n = 'a line comment inside the object'; t = '{"schema": 1, // c' + "`n" + '"head": {"backend": "vendor-udp"}}' },
        @{ n = 'a block comment'; t = '{"schema": 1, /* c */ "head": {"backend": "vendor-udp"}}' },
        @{ n = 'a trailing comma in the object'; t = '{"schema": 1, "head": {"backend": "vendor-udp"},}' },
        @{ n = 'a trailing comma in an inner object'; t = '{"schema": 1, "head": {"backend": "vendor-udp",}}' },
        @{ n = 'single quotes'; t = "{'schema': 1, 'head': {'backend': 'vendor-udp'}}" },
        @{ n = 'an unquoted key'; t = '{schema: 1, "head": {"backend": "vendor-udp"}}' },
        @{ n = 'text after the object'; t = $vend + ' x' },
        @{ n = 'two objects'; t = $vend + $vend },
        @{ n = 'text before the object'; t = 'x ' + $vend },
        @{ n = 'the empty text'; t = '' }
    )
    foreach ($c in $corpus) {
        $r = Resolve-S7 $c.t
        Check ($r.backend -ceq 'refused') ('(7) ' + $c.n + ' resolves refused (' + $r.backend + ')')
    }
    $r = Resolve-S7 ("{`r`n`t`"schema`": 1,`r`n`t`"head`": { `"backend`": `"vendor-udp`" }`r`n}`r`n")
    Check ($r.backend -ceq 'vendor-udp') '(7) a valid file with tabs and CRLF line ends still resolves vendor-udp'
    $r = Resolve-S7 (New-S7Hb 'plc-sim' '"host": "127.0.0.1", "port": 5020, "bench_session": "x//y''z,]"')
    Check ($r.backend -ceq 'plc-sim') '(7) a valid file with slashes, a quote and a bracket inside a string still resolves'
    # the checker on its own, one defect at a time (so that a lenient parser cannot hide a hole in it)
    $strictBad = @(
        @{ n = 'a block comment'; t = '{"a": 1, /* c */ "b": 2}' },
        @{ n = 'a line comment'; t = '{"a": 1 // c' + "`n" + '}' },
        @{ n = 'a comma before the closing brace'; t = '{"a": 1,}' },
        @{ n = 'a comma before the closing bracket'; t = '{"a": [1,]}' },
        @{ n = 'a single quote'; t = "{'a': 1}" },
        @{ n = 'a bare word'; t = '{"a": yes}' },
        @{ n = 'text after the object'; t = '{"a": 1} x' },
        @{ n = 'a top-level array'; t = '[{"a": 1}]' },
        @{ n = 'two commas in a row'; t = '{"a": 1,, "b": 2}' }
    )
    foreach ($c in $strictBad) { Check ((Test-HeadStrictObjectText $c.t) -cne '') ('(7) the strict check refuses ' + $c.n) }

    # ---- g1 item 27: the arm refusal carries the recorded cause
    $script:headBackend = 'refused'
    $script:headBackendWhy = 'resolver test reason 123'
    $a1 = [string](Get-HeadArmRefusal)
    Check ($a1.StartsWith('head_backend_refused: ') -and $a1.Contains('resolver test reason 123') -and (-not $a1.Contains('not wired'))) ('(7) a refused backend: the arm refusal carries the recorded cause and no longer says not wired (' + $a1 + ')')
    $script:headBackendWhy = ''
    $a2 = [string](Get-HeadArmRefusal)
    Check ($a2.StartsWith('head_backend_refused: ') -and $a2.Contains('no reason was recorded')) '(7) a refused backend with no recorded cause says so'
    $script:headBackend = 'plc-t13'
    $a3 = [string](Get-HeadArmRefusal)
    Check ($a3.StartsWith('head_backend_refused: ') -and $a3.Contains('plc-t13') -and $a3.Contains('head PLC not wired')) '(7) a backend that is not refused keeps its text (the PLC is not wired there)'
    $webText = [System.IO.File]::ReadAllText($webPath, (New-Object System.Text.UTF8Encoding($false, $true)))
    Check ($webText.Contains('$info.head_backend.why = [string]$script:headBackendWhy')) '(7) the /api/machine head_backend object carries the cause when the backend is refused'
} catch {
    'FAIL  (7) the resolver section threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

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
# ---- (8) the ticket table, the Z bounds and the rows
Test-MutantW 'sidecar-stop-closes-nothing' 'Stop-HeadLinkSidecar' 'try { [void](Close-HeadPlcSessionTickets $hl) } catch { }' '$null = 0' @(
    @{ name = 'a-dead-sidecar-ends-its-open-tickets'; run = { $o = New-OpenTicketsWorld; Invoke-SidecarKill; ((Get-TkState $o.a) -ceq 'LOST') -and ((Get-TkState $o.b) -ceq 'LOST') -and ((Get-TkState $o.c) -ceq 'LOST') } },
    @{ name = 'the-gates-open-again'; run = { $o = New-OpenTicketsWorld; Invoke-SidecarKill; (-not (Test-GantryPendingZ)) } }
)
Test-MutantW 'close-ends-nothing' 'Close-HeadPlcSessionTickets' 'if (-not (Set-HeadPlcTicketState $t ''LOST'' ''sidecar_gone'')) { continue }' 'continue' @(
    @{ name = 'every-open-ticket-ends-lost'; run = { $o = New-OpenTicketsWorld; Invoke-SidecarKill; ((Get-TkState $o.a) -ceq 'LOST') -and ((Get-TkState $o.b) -ceq 'LOST') -and ((Get-TkState $o.c) -ceq 'LOST') -and ((Get-TkState $o.v) -ceq 'LOST') } }
)
Test-MutantW 'close-skips-the-unsent-states' 'Close-HeadPlcSessionTickets' '@(''SUBMITTED'', ''QUEUED'', ''WRITING'', ''ACKED'') -cnotcontains' '@(''ACKED'') -cnotcontains' @(
    @{ name = 'a-submitted-and-a-queued-ticket-end-lost'; run = { $o = New-OpenTicketsWorld; Invoke-SidecarKill; ((Get-TkState $o.b) -ceq 'LOST') -and ((Get-TkState $o.c) -ceq 'LOST') } }
)
Test-MutantW 'close-queues-no-row' 'Close-HeadPlcSessionTickets' '[void](Add-HeadPlcTicketRow $hl ([long]$key) $t ''LOST'' ''sidecar_gone'')' '$null = 0' @(
    @{ name = 'each-closed-ticket-has-a-row'; run = { $o = New-OpenTicketsWorld; Invoke-SimTicks 2; $script:headLink.journal.Clear(); Invoke-SidecarKill; ($script:headLink.journal.Count -eq 4) } }
)
Test-MutantW 'close-marks-no-axis-suspect' 'Close-HeadPlcSessionTickets' '[void](Add-HeadPlcSuspect $zax ''lost_command'' (''ticket '' + [string]$key + '', the sidecar was gone''))' '$null = 0' @(
    @{ name = 'the-axes-of-the-lost-moves-are-suspect'; run = { $o = New-OpenTicketsWorld; Invoke-SidecarKill; (Test-HeadPlcAxisSuspect 1) -and (Test-HeadPlcAxisSuspect 2) -and (Test-HeadPlcAxisSuspect 3) } }
)
Test-MutantW 'start-closes-nothing' 'Start-HeadLinkSidecar' 'if ($null -ne ${function:Close-HeadPlcSessionTickets}) { try { [void](Close-HeadPlcSessionTickets $hl) } catch { } }' '$null = 0' @(
    @{ name = 'a-start-closes-the-previous-session'; run = { $so = Invoke-StartOverOpenTickets; ($so.a -ceq 'LOST') -and ($so.b -ceq 'LOST') } }
)
Test-MutantW 'new-ticket-has-no-birth-time' 'New-HeadPlcTicket' 'journaled = $false; born = $born }' 'journaled = $false }' @(
    @{ name = 'a-new-ticket-carries-its-birth-time'; run = { $t = New-HeadPlcTicket 5 'SUBMITTED' ''; ($null -ne $t.born) -and ([double]$t.born -eq [double](Get-MonoMs)) } }
)
Test-MutantW 'wait-z-is-unbounded' 'Get-HeadPlcZWaitState' 'if (($born -ge 0) -and (($nowMs - $born) -gt [double]$script:HeadPlcZWaitMaxMs)) {' 'if ($false) {' @(
    @{ name = 'an-old-open-z-ticket-ends-the-wait'; run = { $z = @{ '5' = (New-SyntheticTicket 5 'ACKED' 'move' 1 1000.0) }; (Get-HeadPlcZWaitState $z 5 121001.0).state -ceq 'refused' } }
)
Test-MutantW 'wait-z-gets-no-clock' 'Get-NozzleZWaitState' 'Get-HeadPlcZWaitState $zt $zid ([double](Get-MonoMs))' 'Get-HeadPlcZWaitState $zt $zid' @(
    @{ name = 'the-run-wait-ends-for-a-130-s-old-ticket'; run = { New-World @{}; Jump-SimClock 400000.0; $script:headLink.tickets['777'] = (New-SyntheticTicket 777 'ACKED' 'move' 2 ([double](Get-MonoMs) - 130000.0)); $script:headPlcZTicket = @{ '3' = [long]777 }; $w = Get-NozzleZWaitState 3; $script:headPlcZTicket = @{}; ($w.state -ceq 'refused') -and ($w.code -ceq 'head_plc_ticket_lost') } }
)
Test-MutantW 'prune-forgets-the-newest-per-axis' 'Remove-HeadPlcOldTickets' 'foreach ($v in @($newestOnAxis.Values)) { $protect[[string][long]$v] = $true }' '$null = 0' @(
    @{ name = 'the-newest-move-of-an-axis-and-its-abort-span-stay'; run = { $f = Get-PruneFacts 1200; $script:headLink.tickets.ContainsKey('100') -and ($null -eq $f.after.span6) } }
)
Test-MutantW 'prune-forgets-the-named-z-tickets' 'Remove-HeadPlcOldTickets' 'if ($null -ne $keepIds) { foreach ($k in @($keepIds)) { $protect[[string][long]$k] = $true } }' '$null = 0' @(
    @{ name = 'the-ticket-wait_z-names-stays'; run = { $f = Get-PruneFacts 1200; $script:headLink.tickets.ContainsKey('13') } }
)
Test-MutantW 'prune-ignores-the-age' 'Remove-HeadPlcOldTickets' 'if (($nowMs - $born) -lt [double]$script:HeadPlcTicketKeepMs) { continue }' '$null = 0' @(
    @{ name = 'a-young-ended-ticket-stays'; run = { $f = Get-PruneFacts 1200; $script:headLink.tickets.ContainsKey([string]$f.pw.mid) } }
)
Test-MutantW 'prune-removes-open-tickets' 'Remove-HeadPlcOldTickets' 'if (@(''DONE'', ''REFUSED'', ''EXPIRED'', ''LOST'', ''DROPPED'') -cnotcontains [string]$t.state) { continue }' '$null = 0' @(
    @{ name = 'an-open-ticket-stays'; run = { $f = Get-PruneFacts 1200; $script:headLink.tickets.ContainsKey('7') -and $script:headLink.tickets.ContainsKey('50') } }
)
Test-MutantW 'prune-removes-unnoted-lost-moves' 'Remove-HeadPlcOldTickets' 'if (([string]$t.kind -ceq ''move'') -and ([string]$t.state -ceq ''LOST'') -and (-not [bool]$t.suspectNoted)) { continue }' '$null = 0' @(
    @{ name = 'a-lost-move-not-yet-marked-suspect-stays'; run = { $f = Get-PruneFacts 1200; $script:headLink.tickets.ContainsKey('11') } }
)
Test-MutantW 'prune-ignores-the-newest-ids' 'Remove-HeadPlcOldTickets' 'if ($id -gt ($maxId - [long]$script:HeadPlcTicketKeepNewest)) { continue }' '$null = 0' @(
    @{ name = 'the-newest-ids-stay'; run = { $f = Get-PruneFacts 1200; $script:headLink.tickets.ContainsKey('1200') -and $script:headLink.tickets.ContainsKey('1001') } }
)
Test-MutantW 'prune-reads-a-missing-birth-time-as-zero' 'Remove-HeadPlcOldTickets' 'if ($null -eq $bornRaw) { continue }' 'if ($null -eq $bornRaw) { $bornRaw = 0.0 }' @(
    @{ name = 'a-ticket-with-no-birth-time-stays'; run = { $pw = New-PruneWorld 1200; $script:headLink.tickets['20'].Remove('born'); [void](Remove-HeadPlcOldTickets $script:headLink $pw.now @()); $script:headLink.tickets.ContainsKey('20') } }
)
Test-MutantW 'prune-runs-on-small-tables' 'Remove-HeadPlcOldTickets' 'if ([int]$tickets.Count -le [int]$script:HeadPlcTicketPruneAbove) { return 0 }' '$null = 0' @(
    @{ name = 'a-small-table-is-not-touched'; run = { $pw = New-PruneWorld 500 $false; [void](Remove-HeadPlcOldTickets $script:headLink $pw.now @()); ($script:headLink.tickets.Count -eq 500) } }
)
Test-MutantW 'the-tick-never-prunes' 'Update-HeadPlcLink' '[void](Remove-HeadPlcOldTickets $script:headLink ([double](Get-MonoMs)) $keepZ)' '$null = 0' @(
    @{ name = 'the-tick-prunes-a-big-table'; run = { [void](New-PruneWorld 700 $false); Update-HeadPlcLink; ($script:headLink.tickets.Count -lt 300) } }
)
Test-MutantW 'the-tick-names-no-z-ticket' 'Update-HeadPlcLink' 'if ($null -ne $script:headPlcZTicket) { $keepZ = @($script:headPlcZTicket.Values) }' '$null = 0' @(
    @{ name = 'the-tick-keeps-the-z-ticket'; run = { [void](New-PruneWorld 700 $false); Update-HeadPlcLink; $script:headLink.tickets.ContainsKey('13') } }
)
Test-MutantW 'z-depth-is-not-checked' 'New-HeadPlcZMoveOp' 'if ($targetHost -gt $maxSteps) {' 'if ($false) {' @(
    @{ name = 'a-move-past-the-depth-limit-is-refused'; run = { $r = New-HeadPlcZMoveOp 1 500 4000 100 100 $zfk @{} 1000 20000 2.0 42; (-not $r.ok) -and ($r.code -ceq 'z_travel_limit') } },
    @{ name = 'the-route-refuses-it-and-records-nothing'; run = { $z = Invoke-ZRouteCase 500 4000; ($z.code -ceq 'z_travel_limit') -and ($z.tickets -eq 0) -and ($z.reqs -eq 0) } }
)
Test-MutantW 'z-top-is-not-checked' 'New-HeadPlcZMoveOp' 'if ($targetHost -lt 0) {' 'if ($false) {' @(
    @{ name = 'a-move-above-the-top-is-refused'; run = { $r = New-HeadPlcZMoveOp 2 -500 300 100 100 @{ cv = '3'; z = '0:-300:0:0:0:0:0:0' } @{} 1000 20000 2.0 42; (-not $r.ok) -and ($r.code -ceq 'z_travel_limit') } },
    @{ name = 'the-route-refuses-it-and-records-nothing'; run = { $z = Invoke-ZRouteCase -500 0; ($z.code -ceq 'z_travel_limit') -and ($z.tickets -eq 0) -and ($z.reqs -eq 0) } }
)
Test-MutantW 'z-route-hands-over-no-bound' 'Move-NozzleZPlc' '$zSpeed $zAccel $unk $maxDown' '$zSpeed $zAccel $unk' @(
    @{ name = 'the-route-refuses-a-move-past-the-limit'; run = { $z = Invoke-ZRouteCase 500 4000; ($z.code -ceq 'z_travel_limit') -and ($z.tickets -eq 0) } }
)
Test-MutantW 'ticket-rows-are-not-stamped' 'Add-HeadPlcTicketRow' '[void](Set-HeadPlcRowStamp $row)' '$null = 0' @(
    @{ name = 'a-queued-row-carries-the-time'; run = { New-World @{}; $script:headLink.journal.Clear(); $t = New-SyntheticTicket 31 'DONE' 'move' 1 ([double](Get-MonoMs)); [void](Add-HeadPlcTicketRow $script:headLink 31 $t 'DONE' ''); $r = $script:headLink.journal[0]; $r.ContainsKey('queued_at') -and $r.ContainsKey('queued_mono_ms') } }
)
Test-MutantW 'restart-row-has-no-op' 'Set-HeadPlcRestartLoss' 'op = [string]$t.op; kind = [string]$t.kind;' 'kind = [string]$t.kind;' @(
    @{ name = 'the-restart-lost-row-carries-op'; run = { $tk = @{ '40' = (New-SyntheticTicket 40 'ACKED' 'move' 2 0.0) }; $tk['40'].seq = [long]9; $rs = @{ fields = @{ lost = '9'; lost_outcome = 'consumed'; ack = 'ACCEPTED' }; handled = $false }; $rows = @(Set-HeadPlcRestartLoss $rs $tk); ($rows.Count -eq 1) -and ([string]$rows[0].op -ceq 'MOVE_ABS') -and ([string]$rows[0].kind -ceq 'move') } }
)
Test-MutantW 'stop-writes-the-ticket-rows-late' 'Invoke-Stop' 'try { if ($null -ne ${function:Apply-HeadPlcTicketRows}) { Apply-HeadPlcTicketRows } } catch { }' '$null = 0' @(
    @{ name = 'the-ticket-row-comes-before-the-safe-state-row'; run = { $c = Invoke-StopOrderCase; ($c.iTk -ge 0) -and ($c.iSs -ge 0) -and ($c.iTk -lt $c.iSs) } }
)
# ---- (7) the resolver
Test-MutantW 'resolver-skips-the-sim-endpoint-check' 'Resolve-HeadBackendText' ("`$ep = Get-HeadPlcEndpointFromConfig `$hb 'plc-sim'`n        if (-not `$ep.ok) { return (New-HeadRefusal ([string]`$ep.why)) }") '$ep = @{ ok = $true; host = ''127.0.0.1''; port = 1; abort_hold_ms = 5000; python = ''x'' }' @(
    @{ name = 'plc-sim-on-ipv6-loopback-is-refused'; run = { (Resolve-S7 (New-S7Hb 'plc-sim' '"host": "::1", "port": 5020, "bench_session": null')).backend -ceq 'refused' } },
    @{ name = 'plc-sim-with-no-port-is-refused'; run = { (Resolve-S7 (New-S7Hb 'plc-sim' '"host": "127.0.0.1", "bench_session": null')).backend -ceq 'refused' } }
)
Test-MutantW 'resolver-skips-the-bench-endpoint-check' 'Resolve-HeadBackendText' ("`$ep = Get-HeadPlcEndpointFromConfig `$hb 'plc-bench'`n        if (-not `$ep.ok) { return (New-HeadRefusal ([string]`$ep.why)) }") '$ep = @{ ok = $true; host = ''10.20.30.40''; port = 1; abort_hold_ms = 5000; python = ''x'' }' @(
    @{ name = 'plc-bench-with-port-0-is-refused'; run = { (Resolve-S7 (New-S7Hb 'plc-bench' '"host": "10.20.30.40", "port": 0, "bench_session": "b1"') $script:s7GateBench).backend -ceq 'refused' } }
)
Test-MutantW 'the-text-is-not-checked-before-it-is-parsed' 'Read-HeadBackendRequest' 'if ($strict -ne '''') {' 'if ($false) {' @(
    @{ name = 'an-array-wrapped-vendor-file-is-refused'; run = { (Resolve-S7 '[{"schema": 1, "head": {"backend": "vendor-udp"}}]').backend -ceq 'refused' } },
    @{ name = 'a-file-with-a-comment-is-refused'; run = { (Resolve-S7 '{"schema": 1, /* c */ "head": {"backend": "vendor-udp"}}').backend -ceq 'refused' } },
    @{ name = 'a-file-with-a-trailing-comma-is-refused'; run = { (Resolve-S7 '{"schema": 1, "head": {"backend": "vendor-udp"},}').backend -ceq 'refused' } }
)
Test-MutantW 'the-backend-name-is-matched-by-culture' 'Read-HeadBackendRequest' '$mode = Get-HeadOrdinalMember $backend $script:HeadBackendModes' '$mode = $null; if (($backend -is [string]) -and ($script:HeadBackendModes -ccontains $backend)) { $mode = [string]$backend }' @(
    @{ name = 'plc-sim-with-a-soft-hyphen-is-refused'; run = { (Resolve-S7 (New-S7Hb ('plc-s' + [string][char]0xAD + 'im') '"host": "127.0.0.1", "port": 5020, "bench_session": null')).backend -ceq 'refused' } }
)
Test-MutantW 'top-level-keys-are-matched-by-culture' 'Read-HeadBackendRequest' 'if (-not (Test-HeadOrdinalIn $k $script:HeadBackendTopKeys)) {' 'if ($script:HeadBackendTopKeys -cnotcontains $k) {' @(
    @{ name = 'a-soft-hyphen-key-is-unknown'; run = { (Resolve-S7 ('{"schema": 1, "sch' + [string][char]0xAD + 'ema": 2, "head": {"backend": "vendor-udp"}}')).backend -ceq 'refused' } }
)
Test-MutantW 'the-policy-is-matched-by-culture' 'Get-HeadPlcValvePolicy' '$canon = Get-HeadOrdinalMember $raw @(''hold'', ''drop'')' '$canon = $null; if (($raw -is [string]) -and ($raw -ceq ''hold'')) { $canon = ''hold'' } elseif (($raw -is [string]) -and ($raw -ceq ''drop'')) { $canon = ''drop'' }' @(
    @{ name = 'drop-with-a-soft-hyphen-is-refused'; run = { (Resolve-S7 (New-S7Hb 'plc-sim' ('"host": "127.0.0.1", "port": 5020, "valve_policy_on_stop": "dr' + [string][char]0xAD + 'op", "bench_session": null')) $script:s7GatePass).backend -ceq 'refused' } }
)
Test-MutantW 'g3-is-matched-by-culture' 'Get-HeadPlcValvePolicy' 'if (-not (Test-HeadOrdinalEq $recorded $script:HeadPlcGateRecorded)) {' 'if (-not ($recorded -ceq $script:HeadPlcGateRecorded)) {' @(
    @{ name = 'g3-with-a-soft-hyphen-does-not-record-pass'; run = { (Resolve-S7 (New-S7Hb 'plc-sim' '"host": "127.0.0.1", "port": 5020, "valve_policy_on_stop": "drop", "bench_session": null') ($script:s7GatePass.Replace('"G3": "pass"', '"G3": "pa' + [string][char]0xAD + 'ss"'))).backend -ceq 'refused' } }
)
Test-MutantW 'the-verdict-is-matched-by-culture' 'Get-HeadGateProblems' '(Test-HeadOrdinalEq $verdict ''NO-GO'') -or (Test-HeadOrdinalEq $verdict ''GO'')' '($verdict -ceq ''NO-GO'') -or ($verdict -ceq ''GO'')' @(
    @{ name = 'a-verdict-with-a-soft-hyphen-is-refused'; run = { (Resolve-S7 (New-S7Hb 'plc-sim' '"host": "127.0.0.1", "port": 5020, "bench_session": null') ($script:s7GateOpen.Replace('"verdict": "NO-GO"', '"verdict": "NO-' + [string][char]0xAD + 'GO"'))).backend -ceq 'refused' } }
)
Test-MutantW 'property-names-are-matched-by-culture' 'Get-HeadPropertyValue' 'if ([string]::Equals([string]$p.Name, $name, [System.StringComparison]::Ordinal)) { return ,$p.Value }' 'if ($p.Name -ceq $name) { return ,$p.Value }' @(
    @{ name = 'a-soft-hyphen-property-is-not-host'; run = { $o = ConvertFrom-Json -InputObject ('{"ho' + [string][char]0xAD + 'st": "x"}'); ($null -eq (Get-HeadPropertyValue $o 'host')) } }
)
Test-MutantW 'the-code-lookup-defaults-to-hold' 'Get-HeadPlcValvePolicyCode' 'if (-not $script:HeadPlcValvePolicyCodes.ContainsKey([string]$name)) { return -1 }' '' @(
    @{ name = 'an-unknown-name-has-no-code'; run = { (Get-HeadPlcValvePolicyCode ('dr' + [string][char]0xAD + 'op')) -eq -1 } }
)
Test-MutantW 'the-readback-looks-the-name-up-as-before' 'Test-HeadPlcValvePolicyReadback' '$want = Get-HeadPlcValvePolicyCode (Get-HeadOrdinalMember $policyName @(''hold'', ''drop''))' '$want = [int]$script:HeadPlcValvePolicyCodes[$policyName]' @(
    @{ name = 'a-soft-hyphen-name-is-not-read-back-as-hold'; run = { New-World @{}; $r = Test-HeadPlcValvePolicyReadback $script:headLink ('ho' + [string][char]0xAD + 'ld') ([double](Get-MonoMs)); (-not [bool]$r.ok) } }
)
Test-MutantW 'vendor-udp-reads-the-documents' 'Resolve-HeadBackend' 'if ($req.ok -and ([string]$req.mode -cne ''vendor-udp'')) {' 'if ($true) {' @(
    @{ name = 'vendor-udp-resolves-with-unreadable-documents'; run = { $v = Invoke-S7BadDocs '{"schema": 1, "head": {"backend": "vendor-udp"}}'; ($v.threw -eq '') -and ($null -ne $v.r) -and ($v.r.backend -ceq 'vendor-udp') } }
)
Test-MutantW 'an-unreadable-gate-is-ignored' 'Resolve-HeadBackend' 'catch { return (New-HeadRefusal (''docs/HEAD-PLC-GATE.json could not be read: '' + $_.Exception.Message)) }' 'catch { }' @(
    @{ name = 'plc-sim-names-the-unreadable-gate'; run = { $v = Invoke-S7BadDocs (New-S7Hb 'plc-sim' '"host": "127.0.0.1", "port": 5020, "bench_session": null'); ($v.threw -eq '') -and ($null -ne $v.r) -and ($v.r.backend -ceq 'refused') -and ([string]$v.r.why).Contains('HEAD-PLC-GATE.json could not be read') } }
)
Test-MutantW 'an-unreadable-residuals-document-is-ignored' 'Resolve-HeadBackend' 'catch { return (New-HeadRefusal (''docs/SAFETY-RESIDUALS.md could not be read: '' + $_.Exception.Message)) }' 'catch { }' @(
    @{ name = 'plc-sim-names-the-unreadable-residuals'; run = { $v = Invoke-S7BadDocs (New-S7Hb 'plc-sim' '"host": "127.0.0.1", "port": 5020, "bench_session": null') $false $true; ($v.threw -eq '') -and ($null -ne $v.r) -and ($v.r.backend -ceq 'refused') -and ([string]$v.r.why).Contains('SAFETY-RESIDUALS.md could not be read') } }
)
Test-MutantW 'the-resolver-keeps-no-endpoint' 'Resolve-HeadBackend' 'if (($res.backend -ceq ''plc-sim'') -or ($res.backend -ceq ''plc-bench'')) { $script:headPlcEndpoint = $res.endpoint }' '$null = 0' @(
    @{ name = 'the-stop-leg-keeps-the-boot-port'; run = { $s = Invoke-S7Scenario; $s.ep.ok -and ($s.ep.port -eq 5020) } },
    @{ name = 'the-sidecar-keeps-the-boot-port'; run = { $s = Invoke-S7Scenario; $s.cfg.ok -and ($s.cfg.port -eq 5020) -and ($s.cfg.abort_hold_ms -eq 5000) } }
)
Test-MutantW 'the-sidecar-reader-rereads-the-file' 'Read-HeadLinkConfig' '$kept = $script:headPlcEndpoint' '$kept = $null' @(
    @{ name = 'the-sidecar-gets-the-boot-endpoint'; run = { $s = Invoke-S7Scenario; $s.cfg.ok -and ($s.cfg.port -eq 5020) } }
)
Test-MutantW 'the-stop-leg-reader-rereads-the-file' 'Read-HeadPlcStopEndpoint' '$kept = $script:headPlcEndpoint' '$kept = $null' @(
    @{ name = 'the-stop-leg-gets-the-boot-endpoint'; run = { $s = Invoke-S7Scenario; $s.ep.ok -and ($s.ep.port -eq 5020) } }
)
Test-MutantW 'the-address-row-rereads-the-file' 'Get-HeadPlcAddress' '$kept = $script:headPlcEndpoint' '$kept = $null' @(
    @{ name = 'the-address-row-shows-the-boot-port'; run = { $s = Invoke-S7Scenario; ([int]$s.addr.port -eq 5020) } }
)
Test-MutantW 'the-arm-refusal-hides-the-cause' 'Get-HeadArmRefusal' 'if ([string]$script:headBackend -ceq ''refused'') {' 'if ($false) {' @(
    @{ name = 'a-refused-backend-gives-its-cause'; run = { $b = $script:headBackend; $w = $script:headBackendWhy; $script:headBackend = 'refused'; $script:headBackendWhy = 'probe cause 77'; $t = [string](Get-HeadArmRefusal); $script:headBackend = $b; $script:headBackendWhy = $w; $t.Contains('probe cause 77') } }
)
$s7Strict = @(
    @{ id = 'strict-ignores-trailing-commas'; from = 'if ($last -ceq '','') { return ''a comma stands before a closing bracket'' }'; t = '{"a": [1,]}' },
    @{ id = 'strict-ignores-text-after-the-object'; from = 'if ($ended) { return ''text follows the end of the object'' }'; t = '{"a": 1} 5' },
    @{ id = 'strict-ignores-a-leading-array'; from = 'if ($code -ne 123) { return ''it does not begin with an opening brace (a top-level array, or text before the object)'' }'; t = '[{"a": 1}]' },
    @{ id = 'strict-ignores-bare-words'; from = 'return ''it holds a bare word that is not true, false or null'''; t = '{"a": yes}' },
    @{ id = 'strict-ignores-doubled-commas'; from = 'return ''a comma stands where a value is needed'''; t = '{"a": 1,, "b": 2}' }
)
foreach ($sm in $s7Strict) {
    $script:s7ProbeText = $sm.t
    Test-MutantW $sm.id 'Test-HeadStrictObjectText' $sm.from '$null = 0' @(
        @{ name = 'the-text-is-refused'; run = { (Test-HeadStrictObjectText $script:s7ProbeText) -cne '' } }
    )
}
# ============ (7b) report item r1-70 (docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: tests"): two fail-closed address guards had no test ============
# (a) Get-HeadPlcEndpointFromConfig's plc-sim rule (the host must be 127.0.0.1), as the stop leg's reader meets it when no endpoint was kept at boot: the file is read again and a host
# that is not loopback is refused, the stop leg is not started, and no keeper runs. (b) Test-HeadHostIsMachine's two fail-closed branches: no prefix list, and a host that has no /24.
# Flipping either leaves the rest of the suite green (found by mutation); here each is pinned by value and by a mutant.
$script:r70Path = Join-Path $script:s7Tmp 'r70-head-backend.json'
function Read-R70Endpoint([string]$mode, [string]$plcBody, [bool]$tryStart = $false) {
    [System.IO.File]::WriteAllText($script:r70Path, (New-S7Hb $mode $plcBody), $script:s7Utf8)
    $script:headPlcEndpoint = $null
    $script:headBackend = $mode
    $script:headPlcStopType = ''
    $script:headPlcStopWhy = ''
    $ep = Read-HeadPlcStopEndpoint $script:r70Path
    $st = $null
    if ($tryStart) { $st = Start-HeadPlcStopLeg $script:r70Path }
    return @{ ep = $ep; start = $st }
}
$r70Hosts = @(
    @{ n = 'a documentation address (192.0.2.7)'; h = '192.0.2.7' },
    @{ n = 'a private address (10.0.0.5)'; h = '10.0.0.5' },
    @{ n = 'a second loopback address (127.0.0.2)'; h = '127.0.0.2' },
    @{ n = 'a host name (plc.example)'; h = 'plc.example' },
    @{ n = 'an empty host'; h = '' }
)
foreach ($rh in $r70Hosts) {
    $rr = Read-R70Endpoint 'plc-sim' ('"host": "' + [string]$rh.h + '", "port": 5020, "bench_session": null') $true
    Check ((-not [bool]$rr.ep.ok) -and ([string]$rr.ep.why).Contains('plc.host')) ('(7b) plc-sim with ' + [string]$rh.n + ': the stop leg''s reader refuses it, with the reason (' + [string]$rr.ep.why + ')')
    Check ((-not [bool]$rr.start.ok) -and ([string]$script:headPlcStopType -ceq '') -and ([string]$rr.start.why).StartsWith('the head PLC stop leg did not start: ')) ('(7b) plc-sim with ' + [string]$rh.n + ': the stop leg does not start, and no keeper is recorded')
}
foreach ($rp in @(@('port 0', '0'), @('port 65536', '65536'), @('a port that is a word', '"abc"'))) {
    $rr = Read-R70Endpoint 'plc-sim' ('"host": "127.0.0.1", "port": ' + [string]$rp[1] + ', "bench_session": null') $true
    Check ((-not [bool]$rr.ep.ok) -and ([string]$rr.ep.why).Contains('plc.port') -and (-not [bool]$rr.start.ok) -and ([string]$script:headPlcStopType -ceq '')) ('(7b) plc-sim with ' + [string]$rp[0] + ': the reader refuses it and the stop leg does not start')
}
$rrGood = Read-R70Endpoint 'plc-sim' '"host": "127.0.0.1", "port": 5020, "bench_session": null'
Check (([bool]$rrGood.ep.ok) -and ([string]$rrGood.ep.host -ceq '127.0.0.1') -and ([int]$rrGood.ep.port -eq 5020)) '(7b) control: plc-sim with 127.0.0.1 and port 5020 is read'
$rrBench = Read-R70Endpoint 'plc-bench' '"host": "10.20.30.40", "port": 502, "bench_session": "b1"'
Check (([bool]$rrBench.ep.ok) -and ([string]$rrBench.ep.host -ceq '10.20.30.40')) '(7b) control: the loopback rule belongs to plc-sim alone, a plc-bench host outside this PC is read (the resolver keeps it off the machine /24s)'
$rrOther = Read-R70Endpoint 'vendor-udp' '"host": "127.0.0.1", "port": 5020, "bench_session": null'
Check ((-not [bool]$rrOther.ep.ok) -and ([string]$rrOther.ep.why).Contains('so the stop leg is not started')) '(7b) control: under vendor-udp the stop leg''s reader reads no endpoint'
# (b) the prefix list
$r70Pfx = @('10.254.0', '10.254.1', '10.254.2')
Check (Test-HeadHostIsMachine '10.1.2.3' $null) '(7b) with no prefix list a host counts as a machine address (the check cannot be made, so it fails closed)'
Check (Test-HeadHostIsMachine '10.254.1.9' $r70Pfx) '(7b) a host inside a refused /24 counts as a machine address'
Check (-not (Test-HeadHostIsMachine '10.20.30.40' $r70Pfx)) '(7b) a host outside the refused /24s does not'
Check (Test-HeadHostIsMachine 'not-an-address' $r70Pfx) '(7b) a host that has no /24 counts as a machine address (it fails closed)'
$r70Bench = '"host": "10.20.30.40", "port": 502, "bench_session": "b1"'
$rb0 = Resolve-HeadBackendText (New-S7Hb 'plc-bench' $r70Bench) $script:s7GateBench '' $script:s7Now $null $false
Check (($rb0.backend -ceq 'refused') -and ([string]$rb0.why).Contains('refused /24')) ('(7b) plc-bench with no prefix list resolves refused (' + [string]$rb0.backend + ': ' + [string]$rb0.why + ')')
$rb1 = Resolve-HeadBackendText (New-S7Hb 'plc-bench' $r70Bench) $script:s7GateBench '' $script:s7Now $r70Pfx $false
Check ($rb1.backend -ceq 'plc-bench') '(7b) control: the same plc-bench file with the prefix list resolves plc-bench'
# A gate file with a T13 window that is open now, so that the host rule is the only thing between the file and plc-t13.
$r70From = $script:s7Now.AddMinutes(-10).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
$r70To = $script:s7Now.AddMinutes(60).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
$script:r70GateT13 = $script:s7GateOpen.Replace('"t13_window": null', '"t13_window": {"from": "' + $r70From + '", "to": "' + $r70To + '", "operator": "hamed", "max_minutes": 120}')
$r70T13Body = '"host": "10.20.30.40", "port": 502, "bench_session": null'
$rt1 = Resolve-HeadBackendText (New-S7Hb 'plc-t13' $r70T13Body) $script:r70GateT13 '' $script:s7Now $r70Pfx $false
Check ($rt1.backend -ceq 'plc-t13') ('(7b) control: plc-t13 inside an open window and outside the refused /24s resolves plc-t13 (' + [string]$rt1.backend + ': ' + [string]$rt1.why + ')')
$rt0 = Resolve-HeadBackendText (New-S7Hb 'plc-t13' $r70T13Body) $script:r70GateT13 '' $script:s7Now $null $false
Check (($rt0.backend -ceq 'refused') -and ([string]$rt0.why).Contains('refused /24')) ('(7b) plc-t13 with no prefix list resolves refused (' + [string]$rt0.backend + ': ' + [string]$rt0.why + ')')
Test-MutantW 'the-sim-endpoint-needs-no-loopback' 'Get-HeadPlcEndpointFromConfig' 'if (($mode -ceq ''plc-sim'') -and (-not (Test-HeadLoopbackLiteral $h))) {' 'if ($false) {' @(
    @{ name = 'a-sim-host-outside-this-pc-is-refused'; run = { (-not [bool](Read-R70Endpoint 'plc-sim' '"host": "192.0.2.7", "port": 5020, "bench_session": null').ep.ok) } },
    @{ name = 'the-stop-leg-does-not-start-on-it'; run = { $q = Read-R70Endpoint 'plc-sim' '"host": "10.0.0.5", "port": 5020, "bench_session": null' $true; (-not [bool]$q.start.ok) -and ([string]$script:headPlcStopType -ceq '') } }
)
Test-MutantW 'no-prefix-list-reads-as-not-a-machine' 'Test-HeadHostIsMachine' 'if ($null -eq $prefixes) { return $true }' 'if ($null -eq $prefixes) { return $false }' @(
    @{ name = 'a-host-with-no-prefix-list-is-a-machine-address'; run = { [bool](Test-HeadHostIsMachine '10.1.2.3' $null) } },
    @{ name = 'plc-bench-with-no-prefix-list-is-refused'; run = { (Resolve-HeadBackendText (New-S7Hb 'plc-bench' $r70Bench) $script:s7GateBench '' $script:s7Now $null $false).backend -ceq 'refused' } },
    @{ name = 'plc-t13-with-no-prefix-list-is-refused'; run = { (Resolve-HeadBackendText (New-S7Hb 'plc-t13' $r70T13Body) $script:r70GateT13 '' $script:s7Now $null $false).backend -ceq 'refused' } }
)
Test-MutantW 'a-host-with-no-prefix-reads-as-not-a-machine' 'Test-HeadHostIsMachine' 'if ($null -eq $p) { return $true }' 'if ($null -eq $p) { return $false }' @(
    @{ name = 'a-host-with-no-24-is-a-machine-address'; run = { [bool](Test-HeadHostIsMachine 'not-an-address' $r70Pfx) } }
)
$script:headPlcEndpoint = $null
$script:headPlcStopType = ''
$script:headPlcStopWhy = ''
$script:headPlcCfg = $script:s7Saved.cfg; $script:headPlcEndpoint = $script:s7Saved.ep; $script:headPlcValvePolicy = $script:s7Saved.vp; $script:headT13Window = $script:s7Saved.t13
$script:headRefusedPrefixes = $script:s7Saved.pfx; $script:headNicOnMachine = $script:s7Saved.nic; $script:headNetWatchOn = $script:s7Saved.nw; $script:headBackend = $script:s7Saved.be
$script:headBackendWhy = $script:s7Saved.why; $script:headPlcInfoCache = $script:s7Saved.cache
try { Remove-Item -LiteralPath $script:s7Tmp -Recurse -Force -ErrorAction Stop } catch { }
try { Remove-HeadPlcSim } catch { }
try { Remove-Item -LiteralPath $simDir -Recurse -Force -ErrorAction Stop } catch { }
$script:headBackend = ''
'mutants: ' + $mutKilled + ' killed of ' + $mutTotal

"failures: $fails"
if ($fails -gt 0) { exit 1 }
exit 0
