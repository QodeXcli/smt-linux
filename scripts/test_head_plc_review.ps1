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
#   (9) regression review fixes, group "headplc" (docs/SAFETY-RESIDUALS.md, 2026-11-06, "regression review fixes: headplc"): rank 1 (one in-flight rule for the five readers of the pending
#       moves, and the Z-down gate for an op that descends), rank 4 (the prune takes the superseded ACKED valve tickets), rank 5 (armGen -1 and the lease line), rank 6 (a SET_COUNT
#       cuts off the older moves of the abort span), rank 7 (a LOST valve-ON holds until a status sampled after the loss), rank 13 (the arm-failure sentence), rank 21 (the interpreter
#       path) and rank 22 (number grammar and raw control characters in the strict text); their mutants follow their checks at the end of section (9). Rank 3 (the arm refusals after ARM
#       was sent) is tested in test_head_plc_arm.ps1 (E, C4, C6) and test_head_plc_reset.ps1, and what the page shows for its code in test_head_plc_ui_strings.mjs.
#       Run against the code before the fixes (the tree of commit 460b97e, each rank's block of (9) alone, with the helpers it needs, so that a missing function ends that block only), as
#       observed: rank 1 14 checks fail, rank 4 1, rank 5 4, rank 6 5, rank 7 8, rank 13 2, rank 21 8, rank 22 14. The mutants of (9) cannot run there (their source text is absent).
#  (10) re-review of fix chain 2, group "headplc" (docs/SAFETY-RESIDUALS.md, 2026-11-06, "re-review of fix chain 2: fixes, headplc"), item 1 (new-gates-01): an ACKED move of an earlier PLC boot is not in
#       flight (the boot is recorded when the move is ACKED and marked when a status with another BOOT_COUNT arrives), with the real Set-HeadPlcLinkLine: the report's run (SEQ 500, abort, power cycle,
#       tick, SET_COUNT 0 with DONE_SEQ 2) and its control, the same run without the tick, a ticket with no recorded boot, a move of the current boot, the lost= path, the next Z move, and a grid
#       that fails if Get-HeadPlcZInFlightAxes and Test-HeadPlcTicketInFlight ever disagree; its mutants follow its checks. Item 18 is a comment and has no test.
#       What (g) of that section does and does not pin (narrow check of fix chain 3, hold_relaxat-N5): its expected answer is built from the same shared predicate, Test-HeadPlcTicketInFlight, so it pins
#       only that Get-HeadPlcZInFlightAxes has no second copy of the rule (the mutant z-in-flight-axes-has-its-own-copy); it cannot see a wrong predicate. The predicate itself is pinned by (a) to (f) and (h),
#       by the section (9) mutants and by (6) g1-4, and since the narrow check by section (11).
#  (11) narrow check of fix chain 3, group "headplc" (docs/SAFETY-RESIDUALS.md, 2026-11-07, "narrow check of fix chain 3: fixes, headplc"): F1 (a ticket that a PLC boot ended gives no abort span, so the assisted
#       raise is not sized from it), F2 (it is never DONE, and its wait reads a lost move), F3 (the valve belief after a boot: a RECORDED OPEN ITEM, pinned and not fixed), N3 (the first status of a link marks
#       nothing; the status fields are read before the mark); each with its control and its mutants. N1 and N5 are text and have no test.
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
        ok = [bool]$r.ok; code = [string]$r.code; why = [string]$r.why; stopped = [bool]$r.stopped; armSent = [bool]$r.armSent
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
Check ((-not $cLeg2.ok) -and ($cLeg2.code -ceq 'head_plc_arm_unconfirmed') -and $cLeg2.armSent -and ($cLeg2.armCount -eq 1) -and ($cLeg2.fires.Count -eq 1) -and ($cLeg2.stopGen -gt $cLeg2.armGen)) ('(4) #3 drops during ARM: once ARMED is seen the sequence is refused and the stop is fired (fires ' + $cLeg2.fires.Count + ', stopGen ' + $cLeg2.stopGen + ', armGen ' + $cLeg2.armGen + ')')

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
        # Regression review fix (rank 4): the sidecar ends a valve ticket ACKED and never DONE, so the fixture's valve ticket is ACKED (it was DONE, a state the sidecar cannot produce). 15
        # is old and ACKED with a newer ACKED ticket on its bit (19), so it goes; 19 is the newest ACKED on bit 0 and 21 the only one on bit 1, so both stay. Rank 7: 23 is a LOST valve-ON
        # that nothing stamped (it holds, so it stays), 24 a LOST valve-ON lost long before the newest status (released, so it goes), 25 a LOST valve-OFF (goes). Rank 6: 26 and 27 are
        # SET_COUNT tickets on axis 3 (DONE): 27, the newest, stays for Get-HeadPlcAbortSpan, 26 goes.
        $hl.tickets['15'] = (New-SyntheticTicket 15 'ACKED' 'valve' 0 $old)
        $hl.tickets['15'].mask = [long]1; $hl.tickets['15'].value = [long]1
        $hl.tickets['19'] = (New-SyntheticTicket 19 'ACKED' 'valve' 0 $old)
        $hl.tickets['19'].mask = [long]1; $hl.tickets['19'].value = [long]0
        $hl.tickets['21'] = (New-SyntheticTicket 21 'ACKED' 'valve' 0 $old)
        $hl.tickets['21'].mask = [long]2; $hl.tickets['21'].value = [long]2
        $hl.tickets['23'] = (New-SyntheticTicket 23 'LOST' 'valve' 0 $old)
        $hl.tickets['23'].mask = [long]4; $hl.tickets['23'].value = [long]4
        $hl.tickets['24'] = (New-SyntheticTicket 24 'LOST' 'valve' 0 $old)
        $hl.tickets['24'].mask = [long]8; $hl.tickets['24'].value = [long]8; $hl.tickets['24'].lostAt = [double]($old + 1.0)
        $hl.tickets['25'] = (New-SyntheticTicket 25 'LOST' 'valve' 0 $old)
        $hl.tickets['25'].mask = [long]16; $hl.tickets['25'].value = [long]0; $hl.tickets['25'].lostAt = [double]($old + 1.0)
        $hl.tickets['26'] = (New-SyntheticTicket 26 'DONE' 'cmd' 0 $old)
        $hl.tickets['26'].op = 'SET_COUNT'; $hl.tickets['26'].axes = @(3)
        $hl.tickets['27'] = (New-SyntheticTicket 27 'DONE' 'cmd' 0 $old)
        $hl.tickets['27'].op = 'SET_COUNT'; $hl.tickets['27'].axes = @(3)
        $hl.st = @{ fields = @{ state = 'ARMED'; valve_state = '0' }; ageMs = [double]0; recvMs = $now }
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
Check ((-not (& $hasP 1)) -and (-not (& $hasP 2)) -and (-not (& $hasP 15)) -and (-not (& $hasP 17)) -and (-not (& $hasP 3000))) '(8) r1-23: old ended tickets (including a superseded ACKED valve ticket, which is how a valve ticket ends, and a command ticket) are removed'
Check ((-not (& $hasP 15)) -and (& $hasP 19) -and (& $hasP 21)) '(9) rank 4: an old ACKED valve ticket with a newer ACKED ticket on the same bit is pruned (15); the newest ACKED ticket on a bit stays (19, and 21 on its own bit)'
Check ((& $hasP 23) -and (-not (& $hasP 24)) -and (-not (& $hasP 25))) '(9) rank 7: a LOST valve-ON that the belief still reads stays (23, no loss time), one lost before the newest status goes (24), and a LOST valve-OFF goes (25)'
Check ((& $hasP 27) -and (-not (& $hasP 26))) '(9) rank 6: the newest SET_COUNT ticket of an axis stays (27), an older one goes (26)'
Check (($pf.before.s15 -ceq 'ACKED') -and ($pf.after.s15 -ceq 'REFUSED') -and (Test-HeadPlcTicketReached 15 'DONE')) '(8) r1-23: a pruned id (15, an ACKED valve ticket under a newer one: regression review rank 4) resolves as an unknown one does: REFUSED, and a wait on it ends'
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

# ============ (9) regression review fixes, group headplc (docs/SAFETY-RESIDUALS.md, 2026-11-06, "regression review fixes: headplc") ============
'(9) the in-flight rule for every reader of the pending moves; the prune; armGen; the abort span; the valve belief; the arm-failure texts; the resolver'

# ---- rank 1 (headplc-flow-01, HIGH): a move that a stop aborted stays ACKED for good; only the status says it is no longer in flight.
# Pure level first: one aborted ACKED ticket on axis 0 (host 4000, count -4000, SEQ 5), and three statuses: the axis idle with DONE_SEQ at its SEQ, the axis BUSY, and none.
$r1Ab = @{ '7' = @{ id = [long]7; kind = 'move'; op = 'MOVE_ABS'; state = 'ACKED'; axes = @(0); targets = @([long]-4000); hostTarget = [long]4000; seq = [long]5 } }
$r1Idle = @{ cv = '1'; z = '0:0:0:0:0:0:0:0'; busy = '0'; done_seq = '5'; done = '0'; aborted = '1' }
$r1Busy = @{ cv = '1'; z = '0:0:0:0:0:0:0:0'; busy = '1'; done_seq = '4'; done = '0'; aborted = '0' }
$r1Short = @{ cv = '1'; z = '0:0:0:0:0:0:0:0'; busy = '0'; done_seq = '4'; done = '0'; aborted = '0' }
$r1BusyOnly = @{ cv = '1'; z = '0:0:0:0:0:0:0:0'; busy = '1'; done_seq = '5'; done = '0'; aborted = '0' }
$r1NoSeq = @{ '9' = @{ id = [long]9; kind = 'move'; op = 'MOVE_ABS'; state = 'ACKED'; axes = @(0); targets = @([long]-900); hostTarget = [long]900; seq = [long]-1 } }
Check ($null -eq (Get-HeadPlcPendingZHostTarget $r1Ab 0 $r1Idle)) '(9) rank 1: the base of the next move is not the target of an aborted ACKED move once the status shows the axis idle (DONE_SEQ at its SEQ)'
Check ((Get-HeadPlcPendingZHostTarget $r1Ab 0 $r1Busy) -eq 4000) '(9) rank 1 guard: ... but a move whose axis is BUSY still sets the base (4000)'
Check ((Get-HeadPlcPendingZHostTarget $r1Ab 0 $r1Short) -eq 4000) '(9) rank 1 guard: ... and so does one whose DONE_SEQ is short of its SEQ'
Check ((Get-HeadPlcPendingZHostTarget $r1Ab 0 $r1BusyOnly) -eq 4000) '(9) rank 1 guard: ... and so does one whose axis is BUSY with DONE_SEQ at its SEQ'
Check ((Get-HeadPlcPendingZHostTarget $r1Ab 0) -eq 4000) '(9) rank 1 guard: with no status every ACKED move counts, as before (fail closed)'
Check ((Get-HeadPlcPendingZHostTarget $r1NoSeq 0 $r1Idle) -eq 900) '(9) rank 1 guard: an ACKED move with no SEQ is in flight whatever the status says (fail closed)'
Check ((Get-HeadPlcPendingZHostTarget @{ '8' = @{ id = [long]8; kind = 'move'; op = 'MOVE_ABS'; state = 'QUEUED'; axes = @(0); targets = @([long]-900); hostTarget = [long]900; seq = [long]-1 } } 0 $r1Idle) -eq 900) '(9) rank 1 guard: a QUEUED move sets the base whatever the status says'
Check ((Get-HeadPlcBelievedZCount $r1Ab 1 $true 0 $r1Idle) -eq 0) '(9) rank 1: the believed count of a nozzle is the count the PLC reads (0) once the aborted move is not in flight'
Check ((Get-HeadPlcBelievedZCount $r1Ab 1 $true 0 $r1Busy) -eq -4000) '(9) rank 1 guard: ... and the deeper target (-4000) while the move is in flight'
Check ((Get-HeadPlcBelievedZCount $r1Ab 1 $true 0) -eq -4000) '(9) rank 1 guard: ... and without a status (as before)'
Check ($null -eq (Get-HeadPlcBelievedZCount $r1Ab 1 $false 0 $r1Idle)) '(9) rank 1 guard: an invalid count is unknown whatever the status says'
Check (-not (Test-HeadPlcNozzleBelievedDown 1 $r1Idle $r1Ab 100.0 100 100 $false)) '(9) rank 1: Test-HeadPlcNozzleBelievedDown reads a valid count of 0 as up when the aborted move is not in flight'
Check (Test-HeadPlcNozzleBelievedDown 1 $r1Busy $r1Ab 100.0 100 100 $false) '(9) rank 1 guard: ... and as down while the move is in flight'
$r1Sync = @(Get-HeadPlcZSyncPlan $r1Ab $r1Idle 100 100)
Check ([bool]$r1Sync[0].set -and ([long]$r1Sync[0].steps -eq 0)) '(9) rank 1: the Z readback copies the PLC count into the vendor record once the aborted move is not in flight'
Check (-not [bool](Get-HeadPlcZSyncPlan $r1Ab $r1Busy 100 100)[0].set) '(9) rank 1 guard: ... and not while it is'
$r1Hl = @{ st = @{ fields = $r1Idle; ageMs = 0.0; recvMs = [double](Get-MonoMs) }; tickets = $r1Ab }
$r1Sp = @(Get-HeadPlcOpSpans 'MOVE_ABS' @{ axes = @(0); targets = @(-100) } $r1Hl)
Check (($r1Sp.Count -eq 1) -and ($r1Sp[0].from -eq 0) -and ($r1Sp[0].to -eq -100)) '(9) rank 1: a move submitted after the aborted one records its span from the count the PLC reads'
$r1HlB = @{ st = @{ fields = $r1Busy; ageMs = 0.0; recvMs = [double](Get-MonoMs) }; tickets = $r1Ab }
$r1SpB = @(Get-HeadPlcOpSpans 'MOVE_ABS' @{ axes = @(0); targets = @(-100) } $r1HlB)
Check (($r1SpB.Count -eq 1) -and ($null -eq $r1SpB[0].from)) '(9) rank 1 guard: ... and records no start while the older move is in flight'
$r1Mv = New-HeadPlcZMoveOp 1 3000 0 100 100 $r1Idle $r1Ab 1000 20000 2.0 42
Check ($r1Mv.ok -and ([long]$r1Mv.targets[0] -eq -3000) -and ([long]$r1Mv.hostTarget -eq 3000)) ('(9) rank 1: New-HeadPlcZMoveOp builds a 30 mm Z down from the top after an aborted 40 mm descent (target -3000; code ' + [string]$r1Mv.code + ')')
$r1Mv2 = New-HeadPlcZMoveOp 1 -3000 0 100 100 $r1Idle $r1Ab 1000 20000 2.0 42
Check ((-not $r1Mv2.ok) -and ($r1Mv2.code -ceq 'z_travel_limit')) ('(9) rank 1: ... and refuses a 30 mm Z up from the top as above Z home, and does not build a MOVE_ABS that descends (' + [string]$r1Mv2.code + ')')
$r1Mv3 = New-HeadPlcZMoveOp 1 100 0 100 100 $r1Idle $r1Ab 1000 20000 2.0 42
Check ($r1Mv3.ok -and ([long]$r1Mv3.targets[0] -eq -100)) ('(9) rank 1: ... and a 1 mm Z down builds the target -100, not -4100 (' + [string]$r1Mv3.targets[0] + ')')

# The route, on the report's scenario with the REAL functions: nozzle 2 is sent 40 mm down (host 4000), a stop aborts it, Reset arms again and the operator's tick declares the top.
function New-AbortedZWorld {
    New-InitWorld @{ abortHoldMs = 100.0 }
    $script:stopSync.halt = $false
    $script:feederSync.halt = $false
    Invoke-SimTicks 6
    Update-HeadPlcLink
    $script:machineState.z_heights['z_2'] = [long]0
    $script:z9GateAnswer = $null
    & {
        function Get-NozzleZDownTokenRefusal([int]$noz) { return $null }
        $script:z9Res0 = [string](Move-NozzleZPlc 2 4000)
    }
    if ([string]$script:z9Res0 -ne '') { throw ('the 40 mm descent to be aborted was refused: ' + [string]$script:z9Res0) }
    Invoke-SimTicks 8
    [void](Invoke-HeadPlcStopFire 'test_abort')
    Invoke-SimTicks 6
    $a = Invoke-HeadPlcArm @{ source = 'reset' }
    if (-not [bool]$a.ok) { throw ('the re-arm of the aborted Z world failed: ' + [string]$a.code + ' ' + [string]$a.why) }
    $script:machineState.armed = $true
    Invoke-SimTicks 12
    Update-HeadPlcLink
    $c = Invoke-InitOnce '2'
    if (-not [bool]$c.ok) { throw ('the declaration of the top failed: undeclared ' + (@($c.undeclared) -join ',') + ' ' + ($c.reasons | ConvertTo-Json -Compress)) }
    Invoke-SimTicks 6
    $script:stopSync.halt = $false
    $script:feederSync.halt = $false
}
# One Z request on nozzle 2 through the real route; the Z-down gate is a stand-in that counts its calls and answers $script:z9GateAnswer.
function Invoke-Z9([int]$steps) {
    $script:z9GateCalls = 0
    $n0 = @($script:headLink.tickets.Keys).Count
    & {
        function Get-NozzleZDownTokenRefusal([int]$noz) { $script:z9GateCalls = $script:z9GateCalls + 1; return $script:z9GateAnswer }
        $script:z9Res = [string](Move-NozzleZPlc 2 $steps)
    }
    $newest = $null
    $maxId = [long]0
    foreach ($k in @($script:headLink.tickets.Keys)) { if ([long]$k -gt $maxId) { $maxId = [long]$k; $newest = $script:headLink.tickets[$k] } }
    return @{ res = [string]$script:z9Res; code = [string]$script:headPlcLastCode; gate = [int]$script:z9GateCalls; tickets = (@($script:headLink.tickets.Keys).Count - $n0); newest = $newest; z = [long]$script:machineState.z_heights['z_2'] }
}
New-AbortedZWorld
$r1Hl2 = $script:headLink
$r1F = Get-HeadPlcFreshFields
$r1Aborted = $null
foreach ($k in @($r1Hl2.tickets.Keys)) { $t = $r1Hl2.tickets[$k]; if (([string]$t.kind -ceq 'move') -and ([string]$t.state -ceq 'ACKED') -and (@($t.axes) -contains 1)) { $r1Aborted = $t } }
Check (($null -ne $r1Aborted) -and ([long]$r1Aborted.hostTarget -eq 4000) -and ($null -ne $r1F) -and (-not (Test-HeadPlcAxisPending $r1Hl2.tickets 1 $r1F)) -and (Test-HeadPlcAxisPending $r1Hl2.tickets 1)) '(9) rank 1 premise: the aborted 40 mm descent is an ACKED ticket (host 4000), the status shows its axis idle, and the declared count is 0'
Check (($null -ne $r1F) -and ([long](Get-HeadPlcZCounts $r1F)[1] -eq 0) -and [bool](Test-HeadPlcCountValid $r1F 1 $true) -and ([long]$script:machineState.z_heights['z_2'] -eq 0)) '(9) rank 1 premise: ... the PLC count of nozzle 2 is 0 and valid, and the vendor record says 0'
$z9Up = Invoke-Z9 -3000
Check (($z9Up.code -ceq 'z_travel_limit') -and ($z9Up.res -like '*above Z home*') -and ($z9Up.tickets -eq 0) -and ($z9Up.z -eq 0)) ('(9) rank 1 (b): a 30 mm Z up from the top is refused above Z home; nothing is submitted, no ticket, the height stays (' + $z9Up.code + ', tickets ' + $z9Up.tickets + ', z ' + $z9Up.z + ')')
$z9One = Invoke-Z9 100
Check (($z9One.res -ceq '') -and ($z9One.tickets -eq 1) -and ($z9One.gate -eq 1) -and ([long]$z9One.newest.targets[0] -eq -100) -and ($z9One.z -eq 100)) ('(9) rank 1 (c): a 1 mm Z down is submitted with the target -100 (not -4100), through the gate (res "' + $z9One.res + '", target ' + $(if ($null -ne $z9One.newest) { [string]$z9One.newest.targets[0] } else { 'none' }) + ', gate calls ' + $z9One.gate + ')')
New-AbortedZWorld
$z9Dn = Invoke-Z9 3000
Check (($z9Dn.res -ceq '') -and ($z9Dn.code -ceq '') -and ($z9Dn.tickets -eq 1) -and ($z9Dn.gate -eq 1) -and ([long]$z9Dn.newest.targets[0] -eq -3000) -and ($z9Dn.z -eq 3000)) ('(9) rank 1 (a): a 30 mm Z down after the declaration is submitted with the target -3000 and not refused z_travel_limit (res "' + $z9Dn.res + '", code ' + $z9Dn.code + ')')

# The gate of the Z-down: a request that is up by sign but builds an op that descends meets it too (the vendor record says 4000, the PLC counts 0).
function New-StaleRecordWorld([long]$recordSteps, [long]$plcCount) {
    New-InitWorld @{}
    $script:stopSync.halt = $false
    $script:feederSync.halt = $false
    Set-HeadPlcSimCount 1 $plcCount
    Invoke-SimTicks 6
    Update-HeadPlcLink
    $script:machineState.z_heights['z_2'] = [long]$recordSteps
    $script:z9GateAnswer = $null
}
New-StaleRecordWorld 4000 0
$script:z9GateAnswer = New-ActuatorRefusal 'Z down refused (nozzle 2): the gantry axes 0 and 1 are not idle. Nothing was sent.' 'z_down_gantry_moving'
$d1 = Invoke-Z9 -3000
Check (($d1.gate -eq 1) -and ($d1.code -ceq 'z_down_gantry_moving') -and ($d1.res -like 'Z down refused*') -and ($d1.tickets -eq 0) -and ($d1.z -eq 4000)) ('(9) rank 1: an up request that builds a MOVE_ABS below the believed count is refused by the Z-down gate; nothing is submitted or recorded (gate calls ' + $d1.gate + ', code ' + $d1.code + ', tickets ' + $d1.tickets + ')')
New-StaleRecordWorld 4000 0
$d2 = Invoke-Z9 -3000
Check (($d2.gate -eq 1) -and ($d2.res -ceq '') -and ($d2.tickets -eq 1) -and ([long]$d2.newest.targets[0] -eq -1000)) ('(9) rank 1: ... and when the gate lets it through it is submitted, as before (gate calls ' + $d2.gate + ', res "' + $d2.res + '")')
New-StaleRecordWorld 4000 -4000
$script:z9GateAnswer = New-ActuatorRefusal 'Z down refused (nozzle 2): test. Nothing was sent.' 'z_down_gantry_moving'
$d3 = Invoke-Z9 -3000
Check (($d3.gate -eq 0) -and ($d3.res -ceq '') -and ($d3.tickets -eq 1) -and ([long]$d3.newest.targets[0] -eq -1000)) ('(9) rank 1 guard: an ordinary Z up (the PLC at -4000, the record 4000) does not meet the Z-down gate (gate calls ' + $d3.gate + ', res "' + $d3.res + '")')
# The host-depth reading: a descent in flight sets the base, and the vendor record is lower than the base.
New-StaleRecordWorld 0 0
$script:z9GateAnswer = $null
$e1 = Invoke-Z9 4000
Check (($e1.res -ceq '') -and ($e1.gate -eq 1)) '(9) rank 1 premise: a 40 mm descent is submitted and is in flight'
$script:machineState.z_heights['z_2'] = [long]1000
$script:z9GateAnswer = New-ActuatorRefusal 'Z down refused (nozzle 2): test. Nothing was sent.' 'z_down_gantry_moving'
$e2 = Invoke-Z9 -500
Check (($e2.gate -eq 1) -and ($e2.code -ceq 'z_down_gantry_moving') -and ($e2.tickets -eq 0)) ('(9) rank 1: an up request whose host target (3500, from the descent in flight) is deeper than the vendor record (1000) meets the gate too (gate calls ' + $e2.gate + ', code ' + $e2.code + ')')
$script:z9GateAnswer = $null

# Mutants of rank 1: each puts one reader or the route back to the old reading, in a child scope.
Test-MutantW 'pending-host-target-counts-every-acked' 'Get-HeadPlcPendingZHostTarget' '        if (-not (Test-HeadPlcTicketInFlight $t $fields $axis)) { continue }' '        $null = 0' @(
    @{ name = 'an-aborted-move-sets-no-base'; run = { $null -eq (Get-HeadPlcPendingZHostTarget $r1Ab 0 $r1Idle) } },
    @{ name = 'the-z-down-after-the-declaration-is-built'; run = { $m = New-HeadPlcZMoveOp 1 3000 0 100 100 $r1Idle $r1Ab 1000 20000 2.0 42; $m.ok -and ([long]$m.targets[0] -eq -3000) } }
)
Test-MutantW 'believed-count-counts-every-acked' 'Get-HeadPlcBelievedZCount' '            if ((@($t.axes) -contains $axis) -and (-not (Test-HeadPlcTicketInFlight $t $fields $axis))) { continue }' '            $null = 0' @(
    @{ name = 'the-count-the-plc-reads-decides'; run = { (Get-HeadPlcBelievedZCount $r1Ab 1 $true 0 $r1Idle) -eq 0 } },
    @{ name = 'the-nozzle-is-believed-up'; run = { -not (Test-HeadPlcNozzleBelievedDown 1 $r1Idle $r1Ab 100.0 100 100 $false) } }
)
Test-MutantW 'zmove-op-reads-no-status-for-the-base' 'New-HeadPlcZMoveOp' '$base = Get-HeadPlcPendingZHostTarget $tickets $axis $fields' '$base = Get-HeadPlcPendingZHostTarget $tickets $axis' @(
    @{ name = 'a-30-mm-z-down-is-built'; run = { $m = New-HeadPlcZMoveOp 1 3000 0 100 100 $r1Idle $r1Ab 1000 20000 2.0 42; $m.ok -and ([long]$m.targets[0] -eq -3000) } },
    @{ name = 'a-30-mm-z-up-is-refused'; run = { $m = New-HeadPlcZMoveOp 1 -3000 0 100 100 $r1Idle $r1Ab 1000 20000 2.0 42; (-not $m.ok) -and ($m.code -ceq 'z_travel_limit') } }
)
Test-MutantW 'zmove-op-reads-no-status-for-the-belief' 'New-HeadPlcZMoveOp' '$believed = Get-HeadPlcBelievedZCount $tickets $noz $true ([long]$counts[$axis]) $fields' '$believed = Get-HeadPlcBelievedZCount $tickets $noz $true ([long]$counts[$axis])' @(
    @{ name = 'the-delta-is-from-the-count-the-plc-reads'; run = { $m = New-HeadPlcZMoveOp 1 3000 0 100 100 $r1Idle $r1Ab 1000 20000 2.0 42; $m.ok -and ([long]$m.deltas[0] -eq -3000) } }
)
Test-MutantW 'belief-reads-no-status-for-the-tickets' 'Test-HeadPlcNozzleBelievedDown' '$believed = Get-HeadPlcBelievedZCount $tickets $nozzle $countValid $read $fields' '$believed = Get-HeadPlcBelievedZCount $tickets $nozzle $countValid $read' @(
    @{ name = 'an-aborted-move-does-not-hold-the-belief-down'; run = { -not (Test-HeadPlcNozzleBelievedDown 1 $r1Idle $r1Ab 100.0 100 100 $false) } }
)
Test-MutantW 'zsync-counts-every-acked' 'Get-HeadPlcZSyncPlan' '(-not (Test-HeadPlcAxisPending $tickets $axis $fields))' '(-not (Test-HeadPlcAxisPending $tickets $axis))' @(
    @{ name = 'the-readback-is-copied-once-the-move-is-over'; run = { [bool](Get-HeadPlcZSyncPlan $r1Ab $r1Idle 100 100)[0].set } }
)
Test-MutantW 'op-spans-count-every-acked' 'Get-HeadPlcOpSpans' '(-not (Test-HeadPlcAxisPending $hl.tickets $a $hl.st.fields))' '(-not (Test-HeadPlcAxisPending $hl.tickets $a))' @(
    @{ name = 'the-span-starts-from-the-count-the-plc-reads'; run = { $hlp = @{ st = @{ fields = $r1Idle; ageMs = 0.0; recvMs = [double](Get-MonoMs) }; tickets = $r1Ab }; $sp = @(Get-HeadPlcOpSpans 'MOVE_ABS' @{ axes = @(0); targets = @(-100) } $hlp); ($sp.Count -eq 1) -and ($sp[0].from -eq 0) } }
)
Test-MutantW 'in-flight-ignores-a-busy-axis' 'Test-HeadPlcTicketInFlight' '    if ((($busy -shr $axis) -band 1) -eq 1) { return $true }' '    $null = 0' @(
    @{ name = 'a-busy-axis-is-in-flight'; run = { (Get-HeadPlcPendingZHostTarget $r1Ab 0 $r1BusyOnly) -eq 4000 } }
)
Test-MutantW 'in-flight-ignores-done-seq' 'Test-HeadPlcTicketInFlight' '    if (-not (Test-HeadPlcSeqReached ([long]$t.seq) $doneSeq)) { return $true }' '    $null = 0' @(
    @{ name = 'a-short-done-seq-is-in-flight'; run = { (Get-HeadPlcPendingZHostTarget $r1Ab 0 $r1Short) -eq 4000 } }
)
Test-MutantW 'in-flight-passes-a-move-with-no-seq' 'Test-HeadPlcTicketInFlight' '    if (($busy -lt 0) -or ($doneSeq -lt 0) -or ([long]$t.seq -lt 0)) { return $true }' '    $null = 0' @(
    @{ name = 'a-move-with-no-seq-is-in-flight'; run = { (Get-HeadPlcPendingZHostTarget $r1NoSeq 0 $r1Idle) -eq 900 } }
)
Test-MutantW 'in-flight-ends-a-queued-move' 'Test-HeadPlcTicketInFlight' "    if (@('SUBMITTED', 'QUEUED', 'WRITING') -ccontains `$st) { return `$true }" '    $null = 0' @(
    @{ name = 'a-queued-move-is-in-flight'; run = { (Get-HeadPlcPendingZHostTarget @{ '8' = @{ id = [long]8; kind = 'move'; op = 'MOVE_ABS'; state = 'QUEUED'; axes = @(0); targets = @([long]-900); hostTarget = [long]900; seq = [long]-1 } } 0 $r1Idle) -eq 900 } }
)
Test-MutantW 'z-route-has-no-gate-for-a-built-descent' 'Move-NozzleZPlc' '                if ($opDescends) {' '                if ($false) {' @(
    @{ name = 'an-up-request-that-descends-meets-the-gate'; run = { New-StaleRecordWorld 4000 0; $script:z9GateAnswer = New-ActuatorRefusal 'Z down refused (nozzle 2): test. Nothing was sent.' 'z_down_gantry_moving'; $q = Invoke-Z9 -3000; ($q.gate -eq 1) -and ($q.code -ceq 'z_down_gantry_moving') -and ($q.tickets -eq 0) } }
)
Test-MutantW 'z-route-ignores-the-count-in-the-descent-test' 'Move-NozzleZPlc' '                    if ([long]@($op.deltas)[0] -lt 0) { $opDescends = $true }' '                    $null = 0' @(
    @{ name = 'a-target-below-the-believed-count-is-a-descent'; run = { New-StaleRecordWorld 4000 0; $script:z9GateAnswer = New-ActuatorRefusal 'Z down refused (nozzle 2): test. Nothing was sent.' 'z_down_gantry_moving'; $q = Invoke-Z9 -3000; ($q.gate -eq 1) -and ($q.tickets -eq 0) } }
)
Test-MutantW 'z-route-ignores-the-host-depth-in-the-descent-test' 'Move-NozzleZPlc' '                    if (($null -ne $op.hostTarget) -and ([long]$op.hostTarget -gt $curHost)) { $opDescends = $true }' '                    $null = 0' @(
    @{ name = 'a-host-target-deeper-than-the-record-is-a-descent'; run = { New-StaleRecordWorld 0 0; $script:z9GateAnswer = $null; [void](Invoke-Z9 4000); $script:machineState.z_heights['z_2'] = [long]1000; $script:z9GateAnswer = New-ActuatorRefusal 'Z down refused (nozzle 2): test. Nothing was sent.' 'z_down_gantry_moving'; $q = Invoke-Z9 -500; $script:z9GateAnswer = $null; ($q.gate -eq 1) -and ($q.tickets -eq 0) } }
)
$script:z9GateAnswer = $null

# ---- rank 4 (headplc-flow-02): the prune also takes the ACKED valve tickets that a newer one supersedes, and the belief it leaves is the belief it found.
# The fixture checks are in section (8) (ids 15, 19 and 21 of New-PruneWorld). Here: the valve belief of each nozzle is the same before and after a prune.
function Get-ValvePruneFacts {
    $pw = New-PruneWorld 700 $false
    $hl = $script:headLink
    $old = $pw.now - 300000.0
    $m1 = [long](Get-HeadPlcValveMask 1)
    $m2 = [long](Get-HeadPlcValveMask 2)
    $m3 = [long](Get-HeadPlcValveMask 3)
    $defs = @(
        @{ id = 3; st = 'ACKED'; m = $m1; v = $m1 }, @{ id = 4; st = 'ACKED'; m = $m2; v = $m2 }, @{ id = 5; st = 'ACKED'; m = $m1; v = [long]0 },
        @{ id = 6; st = 'ACKED'; m = $m2; v = $m2 }, @{ id = 8; st = 'ACKED'; m = $m3; v = $m3 }
    )
    foreach ($d in $defs) {
        $t = New-SyntheticTicket ([long]$d.id) ([string]$d.st) 'valve' 0 $old
        $t.mask = [long]$d.m; $t.value = [long]$d.v
        $hl.tickets[[string]$d.id] = $t
    }
    $fieldSets = @(@{ valve_state = '0'; ack_seq = '29999' }, @{ valve_state = '0'; ack_seq = '30000' }, @{ valve_state = '2'; ack_seq = '30000' }, @{ valve_state = '1'; ack_seq = '30000' })
    $read = {
        $o = @()
        foreach ($f in $fieldSets) { foreach ($n in 1, 2, 3) { $o += [string][bool](Get-HeadPlcBelievedValveOn $hl.tickets $n $f) } }
        return ($o -join ',')
    }
    $before = & $read
    $removed = Remove-HeadPlcOldTickets $hl $pw.now @()
    $after = & $read
    return @{ before = $before; after = $after; removed = $removed; has = { param($i) $script:headLink.tickets.ContainsKey([string]$i) } }
}
$vpf = Get-ValvePruneFacts
$hasV = $vpf.has
Check ($vpf.before -ceq $vpf.after) ('(9) rank 4: the valve belief of nozzles 1 to 3, for four statuses, is the same before and after the prune (' + $vpf.before + ')')
Check ((-not (& $hasV 3)) -and (-not (& $hasV 4)) -and (& $hasV 5) -and (& $hasV 6) -and (& $hasV 8)) '(9) rank 4: ... and what went is exactly the ACKED valve tickets with a newer ACKED ticket on every bit of their mask (3 under 5, 4 under 6); 5, 6 and 8 are the newest on their bits and stay'

# ---- rank 5 (headplc-stop-01): a process that has neither armed nor stopped does not keep a PLC that reads ARMED beating.
function Get-BeatCase([long]$armGen) {
    New-World @{ armGen = $armGen }
    Invoke-SimTicks 60
    $lease = ''
    foreach ($l in @(Get-HeadPlcSimRx)) { if ([string]$l -match '^LEASE ') { $lease = [string]$l } }
    return @{ state = [string]$script:hpsim.state; lease = $lease; armed = [bool]$script:machineState.armed; armGen = [long]$script:headLink.armGen; stopGen = [long]$script:headLink.stopGen }
}
Check ([long](New-HeadLinkState).armGen -eq -1) '(9) rank 5: a fresh link state has armGen -1 (no ARM of this process completed)'
$bn = Get-BeatCase -1
Check (($bn.armGen -eq -1) -and ($bn.lease -match ' stopgen=0 armgen=1 ') -and ($bn.state -ceq 'WDOG_TRIPPED') -and (-not $bn.armed)) ('(9) rank 5: a PLC that reads ARMED with a process that never armed it (armGen -1, the machine not armed): the lease carries stopgen=0 armgen=1, the beat is withheld and the PLC''s watchdog trips within 3 s (' + $bn.state + ', ' + $bn.lease + ')')
$bc = Get-BeatCase 0
Check (($bc.lease -match ' stopgen=0 armgen=0 ') -and ($bc.state -ceq 'ARMED')) ('(9) rank 5 control: the same world with the arm generation equal to the stop generation (what a completed ARM leaves) keeps beating (' + $bc.state + ', ' + $bc.lease + ')')
$leaseOk = $true
foreach ($sg in @([long]0, [long]1, [long]7, [long]1099511627776)) {
    $ln = Get-HeadLinkLeaseLine 1 1 $false $sg ([long]-1) 255 $false
    $mm = [regex]::Match($ln, ' stopgen=(\d+) armgen=(\d+) ')
    if ((-not $mm.Success) -or ($mm.Groups[1].Value -ceq $mm.Groups[2].Value) -or ($ln -match '=-')) { $leaseOk = $false }
}
Check $leaseOk '(9) rank 5: with armGen -1 the lease line carries digits only (the sidecar refuses a sign) and the two generations differ at every stop generation'
$stopFresh = $null
New-World @{ armGen = -1 }
[void](Send-HeadLinkStopped)
$stopFresh = Get-HeadLinkLeaseLine 1 1 $false ([long]$script:headLink.stopGen) ([long]$script:headLink.armGen) 255 $false
Check ($stopFresh -match ' stopgen=1 armgen=2 ') ('(9) rank 5: a stop in a process that never armed moves the stop generation and the arm generation still differs (' + $stopFresh + ')')

# ---- rank 6 (headplc-stop-02): a move older than the newest accepted SET_COUNT on the axis is ignored by the abort span.
function New-SetCountTicket([long]$id, [string]$state, [int]$axis) {
    return @{ id = $id; kind = 'cmd'; op = 'SET_COUNT'; state = $state; axes = @($axis) }
}
$scT = @{}
$scT['1'] = New-MoveTicket 1 'ACKED' 3 -1000 -3000
$spBase = Get-HeadPlcAbortSpan $scT 3
Check (($null -ne $spBase) -and ($spBase.from -eq -1000) -and ($spBase.to -eq -3000)) '(9) rank 6 premise: an aborted ACKED move on axis 3 gives its span'
foreach ($stc in @('ACKED', 'DONE', 'WRITING', 'LOST')) {
    $scT['2'] = New-SetCountTicket 2 $stc 3
    Check ($null -eq (Get-HeadPlcAbortSpan $scT 3)) ('(9) rank 6: a SET_COUNT (' + $stc + ') newer than the aborted move hides its span: the nozzle lands in no_span')
}
foreach ($stc in @('SUBMITTED', 'QUEUED', 'REFUSED', 'DROPPED', 'EXPIRED')) {
    $scT['2'] = New-SetCountTicket 2 $stc 3
    $spx = Get-HeadPlcAbortSpan $scT 3
    Check (($null -ne $spx) -and ($spx.from -eq -1000)) ('(9) rank 6 guard: a SET_COUNT (' + $stc + ') that did not reach the PLC does not hide the span')
}
$scT['2'] = New-SetCountTicket 2 'DONE' 4
Check ($null -ne (Get-HeadPlcAbortSpan $scT 3)) '(9) rank 6 guard: a SET_COUNT on another axis does not hide the span'
$scT['2'] = New-SetCountTicket 0 'DONE' 3
$scT['2'].id = [long]0
Check ($null -ne (Get-HeadPlcAbortSpan $scT 3)) '(9) rank 6 guard: a SET_COUNT older than the move does not hide it'
$scT['2'] = New-SetCountTicket 2 'DONE' 3
$scT['3'] = New-MoveTicket 3 'ACKED' 3 -200 -500
$spy = Get-HeadPlcAbortSpan $scT 3
Check (($null -ne $spy) -and ($spy.from -eq -200) -and ($spy.to -eq -500)) '(9) rank 6: a move submitted after the SET_COUNT decides, as before (the newest move)'
# The real ticket shape: Submit-HeadPlcOp makes a SET_COUNT ticket that the span reader recognises.
New-World @{}
Invoke-SimTicks 4
$hlSc = $script:headLink
$hlSc.nextId = [long]10
$hlSc.tickets['5'] = (New-MoveTicket 5 'ACKED' 2 -1000 -3000)
$subSc = Submit-HeadPlcOp @{ op = 'SET_COUNT'; axes = @(2) }
Invoke-SimTicks 6
$tSc = $hlSc.tickets[[string]$subSc.ticket]
Check ($subSc.ok -and ([string]$tSc.kind -ceq 'cmd') -and ([string]$tSc.op -ceq 'SET_COUNT') -and (@($tSc.axes) -contains 2) -and (@('ACKED', 'DONE') -contains [string]$tSc.state)) ('(9) rank 6: the SET_COUNT that Submit-HeadPlcOp submits is a cmd ticket named SET_COUNT with its axes, and the fake accepts it (' + [string]$tSc.state + ')')
Check ($null -eq (Get-HeadPlcAbortSpan $hlSc.tickets 2)) '(9) rank 6: ... and it hides the span of the older aborted move on axis 2'

# ---- rank 7 (headplc-flow-03): a LOST valve-ON is believed ON until a status sampled after the loss exists.
$vm2 = [long](Get-HeadPlcValveMask 2)
function New-ValveTicket([long]$id, [string]$state, [long]$mask, [long]$value, $lostAt = $null) {
    $t = @{ id = $id; kind = 'valve'; op = 'VALVE_SET'; state = $state; mask = $mask; value = $value; seq = [long]40; axes = @() }
    if ($null -ne $lostAt) { $t.lostAt = [double]$lostAt }
    return $t
}
$lvT = @{ '9' = (New-ValveTicket 9 'LOST' $vm2 $vm2 1000.0) }
$clear = @{ valve_state = '0'; ack_seq = '39' }
Check ([bool](Get-HeadPlcBelievedValveOn $lvT 2 $clear 900.0)) '(9) rank 7: a LOST valve-ON and a status sampled before the loss (readback clear) is believed ON'
Check (-not [bool](Get-HeadPlcBelievedValveOn $lvT 2 $clear 1100.0)) '(9) rank 7: ... and once a status sampled after the loss reads the bit clear it is believed OFF'
Check ([bool](Get-HeadPlcBelievedValveOn $lvT 2 @{ valve_state = '2' } 1100.0)) '(9) rank 7: ... and a status sampled after the loss that shows the bit set is ON, by the readback'
Check ([bool](Get-HeadPlcBelievedValveOn $lvT 2 $clear)) '(9) rank 7: ... with no status time handed in it holds ON (fail closed)'
Check ([bool](Get-HeadPlcBelievedValveOn $lvT 2 $clear -1.0)) '(9) rank 7: ... and with a status time of -1 (no status) it holds ON'
$lvNoStamp = @{ '9' = (New-ValveTicket 9 'LOST' $vm2 $vm2) }
Check ([bool](Get-HeadPlcBelievedValveOn $lvNoStamp 2 $clear 99999.0)) '(9) rank 7: a LOST valve-ON that carries no loss time holds ON whatever the status time (fail closed)'
Check (-not [bool](Get-HeadPlcBelievedValveOn $lvT 1 $clear 900.0)) '(9) rank 7 guard: another nozzle is not affected'
$lvOff = @{ '9' = (New-ValveTicket 9 'LOST' $vm2 ([long]0) 1000.0) }
Check ((-not [bool](Get-HeadPlcBelievedValveOn $lvOff 2 $clear 900.0)) -and [bool](Get-HeadPlcBelievedValveOn $lvOff 2 @{ valve_state = '2' } 900.0)) '(9) rank 7 guard: a LOST valve-OFF is as it was: the readback decides (ON while it reads the bit, OFF when it does not)'
$lvAckOff = @{ '9' = (New-ValveTicket 9 'LOST' $vm2 $vm2 1000.0); '10' = (New-ValveTicket 10 'ACKED' $vm2 ([long]0)) }
Check (-not [bool](Get-HeadPlcBelievedValveOn $lvAckOff 2 $clear 900.0)) '(9) rank 7: a later ACKED ticket on the nozzle decides instead (an ACKED OFF after the LOST ON reads the readback)'
$lvAckOn = @{ '9' = (New-ValveTicket 9 'LOST' $vm2 $vm2 1000.0); '10' = (New-ValveTicket 10 'ACKED' $vm2 $vm2) }
Check ([bool](Get-HeadPlcBelievedValveOn $lvAckOn 2 @{ valve_state = '0'; ack_seq = '39' } 1100.0)) '(9) rank 7 guard: ... and an ACKED ON after it is the older rule (ON until its SEQ is consumed)'
$lvOld = @{ '8' = (New-ValveTicket 8 'ACKED' $vm2 ([long]0)); '9' = (New-ValveTicket 9 'LOST' $vm2 $vm2 1000.0) }
Check ([bool](Get-HeadPlcBelievedValveOn $lvOld 2 $clear 900.0)) '(9) rank 7: a LOST ON newer than the newest ACKED ticket of the nozzle holds'
$lvTwo = @{ '9' = (New-ValveTicket 9 'LOST' $vm2 $vm2 1000.0); '10' = (New-ValveTicket 10 'LOST' $vm2 ([long]0) 1000.0) }
Check ([bool](Get-HeadPlcBelievedValveOn $lvTwo 2 $clear 900.0)) '(9) rank 7: a LOST ON followed by a LOST OFF still holds ON (nobody can say which of the two the PLC took)'
# The stamp: Set-HeadPlcTicketState puts the loss time on a ticket it moves to LOST, on the clock of the ticket's born.
$tkS = New-HeadPlcTicket 3 'WRITING' '' 'VALVE_SET'
$tkS.kind = 'valve'; $tkS.mask = $vm2; $tkS.value = $vm2
$monoBefore = [double](Get-MonoMs)
[void](Set-HeadPlcTicketState $tkS 'LOST' 'link')
$monoAfter = [double](Get-MonoMs)
Check (($null -ne $tkS.lostAt) -and ([double]$tkS.lostAt -ge $monoBefore) -and ([double]$tkS.lostAt -le $monoAfter)) ('(9) rank 7: Set-HeadPlcTicketState stamps lostAt when it moves a ticket to LOST (' + [string]$tkS.lostAt + ')')
$tkR = New-HeadPlcTicket 4 'REFUSED' 'x' 'VALVE_SET'
[void](Set-HeadPlcTicketState $tkR 'LOST' 'link')
Check ((-not $tkR.ContainsKey('lostAt')) -and ([string]$tkR.state -ceq 'REFUSED')) '(9) rank 7 guard: an ended ticket stays as it is and gets no loss time'
# The real route: a valve-ON that the fake never answered, the session ends (LOST), and the server's valve record follows the belief.
function Get-LostOnCase {
    New-World @{}
    Invoke-SimTicks 6
    Set-HeadPlcSimSilent $true
    $v = Submit-HeadPlcOp (New-HeadPlcValveOp 2 $true)
    Invoke-SimTicks 2
    $hl = $script:headLink
    [void](Close-HeadPlcSessionTickets $hl)
    $out = @{ state = [string]$hl.tickets[[string]$v.ticket].state }
    Sync-HeadPlcValveBelief
    $out.afterLoss = [bool]$script:machineState.valves['v_2']
    $out.readbackAtLoss = [string]$hl.st.fields['valve_state']
    Set-HeadPlcSimSilent $false
    Invoke-SimTicks 6
    $out.later = [bool]$script:machineState.valves['v_2']
    $out.readbackLater = [string]$hl.st.fields['valve_state']
    return $out
}
$lo = Get-LostOnCase
Check (($lo.state -ceq 'LOST') -and ($lo.readbackAtLoss -ceq '0') -and $lo.afterLoss) ('(9) rank 7: a valve-ON lost with the link (the readback still reads 0) leaves the nozzle''s valve record true (' + $lo.state + ', readback ' + $lo.readbackAtLoss + ')')
Check ((-not $lo.later) -and ($lo.readbackLater -ceq '0')) '(9) rank 7: ... and it follows the readback again once a status sampled after the loss reads the bit clear'

# ---- rank 13 (headplc-stop-04): the arm-failure text does not promise a verdict that nothing reads.
$s13a = Get-HeadPlcArmStopSentence @{ outcome = 'SENT'; seq = 1; why = '' }
$s13b = Get-HeadPlcArmStopSentence @{ outcome = 'COALESCED'; seq = 1; why = '' }
Check (($s13a -match 'verdict will not be reported here') -and ($s13b -match 'verdict will not be reported here') -and ($s13a -notmatch 'verdict is pending') -and ($s13b -notmatch 'verdict is pending')) ('(9) rank 13: the sentences for a stop that left, and one that is queued, say that its verdict will not be reported here and no longer that it is pending (' + $s13a + ' / ' + $s13b + ')')
Check (($s13a -match 'was sent a stop') -and ($s13b -match 'queued')) '(9) rank 13 guard: ... and still say that the stop was sent, or is queued'
$script:lastStop = $null
$c13 = Get-ArmCase 'lost'
Invoke-SimTicks 12
$v13 = Update-HeadPlcStopVerdict
Check ((-not $c13.ok) -and ($c13.fires.Count -eq 1) -and ($c13.why -match 'verdict will not be reported here') -and ($c13.why -notmatch 'verdict is pending') -and ($null -eq $script:lastStop) -and ($null -eq $v13)) ('(9) rank 13: after a lost ARM ticket the stop is fired once and records no stop (lastStop stays empty), so Update-HeadPlcStopVerdict has no verdict to report, and the text says so (' + $c13.why + ')')

# ---- rank 21 (ps51-01): the interpreter path is refused by its text for the characters Windows PowerShell 5.1's IsPathRooted throws on.
$py = [System.IO.Path]::GetFullPath('python3')
Check (Test-HeadLinkPython $py) '(9) rank 21 guard: an absolute path is accepted'
foreach ($bad in @(@('a quote', ($py + '"x')), @('a pipe', ($py + '|x')), @('a less-than sign', ($py + '<x')), @('a greater-than sign', ($py + '>x')), @('a tab', ($py + [string][char]9 + 'x')), @('a line break', ($py + [string][char]10 + 'x')), @('a NUL', ($py + [string][char]0 + 'x')))) {
    Check (-not (Test-HeadLinkPython ([string]$bad[1]))) ('(9) rank 21: a path with ' + $bad[0] + ' is refused (it returns, it does not throw)')
}
$hbBadPy = ConvertFrom-Json -InputObject ('{"plc": {"host": "127.0.0.1", "port": 5020}, "link": {"python": "' + ($py.Replace('\', '\\')) + '|x\"y"}}')
$epBad = Get-HeadPlcEndpointFromConfig $hbBadPy 'plc-sim' $true
Check ((-not $epBad.ok) -and ([string]$epBad.why -ceq 'link.python is not an absolute path')) ('(9) rank 21: the resolver''s endpoint check answers a refusal for such a path, not an exception (' + [string]$epBad.why + ')')

# ---- rank 22 (ps51-02): the strict pre-filter checks number grammar and raw control characters in strings.
$nl = [string][char]10
$tab = [string][char]9
$bad22 = @(
    @('a hexadecimal number', '{"port": 0x10}'), @('a leading zero', '{"port": 01}'), @('a bare fraction', '{"a": .5}'), @('a trailing dot', '{"a": 1.}'),
    @('-Infinity', '{"a": -Infinity}'), @('a plus sign', '{"a": +1}'), @('an exponent with no digits', '{"a": 1e}'), @('two dots', '{"a": 1.5.2}'),
    @('a lone minus', '{"a": -}'), @('a leading zero in an array', '{"a": [0, 00]}'), @('a minus inside a number', '{"a": 1-2}'),
    @('a raw TAB in a string', ('{"host": "a' + $tab + 'b"}')), @('a raw line break in a string', ('{"host": "a' + $nl + 'b"}')), @('a raw TAB after a backslash', ('{"host": "a\' + $tab + 'b"}'))
)
foreach ($b22 in $bad22) { Check ((Test-HeadStrictObjectText ([string]$b22[1])) -cne '') ('(9) rank 22: the strict check refuses ' + $b22[0]) }
$good22 = '{"a": [0, -0, 1, -1.5, 0.5, 1e5, 1E+5, 2.5e-3, 10, 100.25], "b": "tab\there \"q\" \\ \u00e9", "c": {"d": null, "e": true}, "f": 0}'
Check ((Test-HeadStrictObjectText $good22) -ceq '') '(9) rank 22 guard: numbers in the JSON grammar and escaped control characters are accepted'
Check ((Test-HeadStrictObjectText ('{' + $nl + $tab + '"a": 1' + $nl + '}')) -ceq '') '(9) rank 22 guard: a tab and line breaks between tokens (outside any string) are white space and are accepted'

# Mutants of ranks 4 to 22: each puts one fix back to the old reading, in a child scope.
Test-MutantW 'prune-keeps-every-acked-valve' 'Remove-HeadPlcOldTickets' '            if (-not (Test-HeadPlcValveSuperseded $newestAckedValve $id ([long]$t.mask))) { continue }' '            continue' @(
    @{ name = 'a-superseded-acked-valve-ticket-goes'; run = { [void](Get-PruneFacts 1200); -not $script:headLink.tickets.ContainsKey('15') } }
)
Test-MutantW 'prune-removes-the-newest-acked-valve' 'Remove-HeadPlcOldTickets' '            if (-not (Test-HeadPlcValveSuperseded $newestAckedValve $id ([long]$t.mask))) { continue }' '            $null = 0' @(
    @{ name = 'the-newest-acked-valve-ticket-of-a-bit-stays'; run = { [void](Get-PruneFacts 1200); $script:headLink.tickets.ContainsKey('19') -and $script:headLink.tickets.ContainsKey('21') } },
    @{ name = 'the-belief-is-the-same-after-the-prune'; run = { $q = Get-ValvePruneFacts; $q.before -ceq $q.after } }
)
Test-MutantW 'superseded-test-passes-an-unsuperseded-bit' 'Test-HeadPlcValveSuperseded' '        if ([long]$newestAckedValve[$bk] -le $id) { return $false }' '        $null = 0' @(
    @{ name = 'the-newest-acked-ticket-is-not-superseded-by-itself'; run = { $m = @{ '0' = [long]19 }; -not (Test-HeadPlcValveSuperseded $m 19 ([long]1)) } },
    @{ name = 'an-older-ticket-is-superseded-by-a-newer-one'; run = { $m = @{ '0' = [long]19 }; (Test-HeadPlcValveSuperseded $m 15 ([long]1)) -and (-not (Test-HeadPlcValveSuperseded $m 21 ([long]1))) } }
)
Test-MutantW 'prune-removes-the-newest-set-count' 'Remove-HeadPlcOldTickets' '    foreach ($v in @($newestSetCount.Values)) { $protect[[string][long]$v] = $true }' '    $null = 0' @(
    @{ name = 'the-newest-set-count-of-an-axis-stays'; run = { [void](Get-PruneFacts 1200); $script:headLink.tickets.ContainsKey('27') -and (-not $script:headLink.tickets.ContainsKey('26')) } }
)
Test-MutantW 'prune-removes-a-lost-valve-on-the-belief-still-reads' 'Remove-HeadPlcOldTickets' ' -and (Test-HeadPlcLostValveHolds $t $statusAt)) { continue }' ' -and $false) { continue }' @(
    @{ name = 'a-holding-lost-valve-on-stays'; run = { [void](Get-PruneFacts 1200); $script:headLink.tickets.ContainsKey('23') -and (-not $script:headLink.tickets.ContainsKey('24')) } }
)
Test-MutantW 'arm-generation-starts-at-zero' 'New-HeadLinkState' 'armGen = [long]-1;' 'armGen = [long]0;' @(
    @{ name = 'a-fresh-link-state-has-not-armed'; run = { [long](New-HeadLinkState).armGen -eq -1 } }
)
Test-MutantW 'lease-writes-the-negative-generation-as-is' 'Get-HeadLinkLeaseLine' '    if ($armGen -lt 0) { $armGen = $stopGen + 1 }' '    $null = 0' @(
    @{ name = 'a-lease-with-no-arm-has-digits-that-differ'; run = { (Get-HeadLinkLeaseLine 8 1 $false 3 -1 255 $false) -ceq 'LEASE n=8 tid=1 resetwin=0 stopgen=3 armgen=4 fit=255 r8ok=0' } }
)
Test-MutantW 'abort-span-ignores-a-set-count' 'Get-HeadPlcAbortSpan' '        if ([long]$t.id -lt $cutId) { continue }' '        $null = 0' @(
    @{ name = 'a-set-count-newer-than-the-move-hides-its-span'; run = { $q = @{}; $q['1'] = New-MoveTicket 1 'ACKED' 3 -1000 -3000; $q['2'] = New-SetCountTicket 2 'DONE' 3; $null -eq (Get-HeadPlcAbortSpan $q 3) } }
)
Test-MutantW 'abort-span-counts-a-set-count-that-never-reached-the-plc' 'Get-HeadPlcAbortSpan' '        if (@(''WRITING'', ''ACKED'', ''DONE'', ''LOST'') -cnotcontains [string]$t.state) { continue }' '        $null = 0' @(
    @{ name = 'a-refused-set-count-does-not-hide-the-span'; run = { $q = @{}; $q['1'] = New-MoveTicket 1 'ACKED' 3 -1000 -3000; $q['2'] = New-SetCountTicket 2 'REFUSED' 3; $null -ne (Get-HeadPlcAbortSpan $q 3) } }
)
Test-MutantW 'lost-valve-on-is-not-read' 'Get-HeadPlcBelievedValveOn' '            if (Test-HeadPlcLostValveHolds $lo.t $statusAtMs) { return $true }' '            $null = 0' @(
    @{ name = 'a-lost-valve-on-holds-before-a-newer-status'; run = { $q = @{ '9' = (New-ValveTicket 9 'LOST' $vm2 $vm2 1000.0) }; [bool](Get-HeadPlcBelievedValveOn $q 2 @{ valve_state = '0' } 900.0) } }
)
Test-MutantW 'lost-valve-on-ignores-a-newer-acked-ticket' 'Get-HeadPlcBelievedValveOn' '        if (([long]$lo.id) -gt $ackedId) {' '        if ($true) {' @(
    @{ name = 'a-later-acked-off-decides'; run = { $q = @{ '9' = (New-ValveTicket 9 'LOST' $vm2 $vm2 1000.0); '10' = (New-ValveTicket 10 'ACKED' $vm2 ([long]0)) }; -not [bool](Get-HeadPlcBelievedValveOn $q 2 @{ valve_state = '0'; ack_seq = '39' } 900.0) } }
)
Test-MutantW 'lost-valve-on-never-released' 'Test-HeadPlcLostValveHolds' '    return ($statusAtMs -le $lostAt)' '    return $true' @(
    @{ name = 'a-status-after-the-loss-releases-it'; run = { $q = @{ '9' = (New-ValveTicket 9 'LOST' $vm2 $vm2 1000.0) }; -not [bool](Get-HeadPlcBelievedValveOn $q 2 @{ valve_state = '0' } 1100.0) } },
    @{ name = 'the-server-valve-record-follows-the-readback-again'; run = { $q = Get-LostOnCase; $q.afterLoss -and (-not $q.later) } }
)
Test-MutantW 'lost-valve-on-without-a-stamp-is-released' 'Test-HeadPlcLostValveHolds' '    if ($lostAt -lt 0.0) { return $true }' '    $null = 0' @(
    @{ name = 'an-unstamped-loss-holds'; run = { $q = @{ '9' = (New-ValveTicket 9 'LOST' $vm2 $vm2) }; [bool](Get-HeadPlcBelievedValveOn $q 2 @{ valve_state = '0' } 99999.0) } }
)
Test-MutantW 'loss-is-not-stamped' 'Set-HeadPlcTicketState' '            $ticket.lostAt = $lostAt' '            $null = 0' @(
    @{ name = 'the-loss-time-is-on-the-ticket'; run = { $q = New-HeadPlcTicket 3 'WRITING' '' 'VALVE_SET'; [void](Set-HeadPlcTicketState $q 'LOST' 'x'); $q.ContainsKey('lostAt') } },
    @{ name = 'a-lost-on-is-released-by-a-later-status-through-the-real-route'; run = { $q = Get-LostOnCase; $q.afterLoss -and (-not $q.later) } }
)
Test-MutantW 'arm-stop-sentence-promises-a-verdict' 'Get-HeadPlcArmStopSentence' '(its verdict will not be reported here)' '(its verdict is pending)' @(
    @{ name = 'a-queued-stop-does-not-promise-a-verdict'; run = { (Get-HeadPlcArmStopSentence @{ outcome = 'COALESCED'; seq = 1; why = '' }) -notmatch 'verdict is pending' } }
)
Test-MutantW 'link-python-accepts-the-characters-5-1-throws-on' 'Test-HeadLinkPython' '        if (($c -lt 32) -or ($c -eq 34) -or ($c -eq 60) -or ($c -eq 62) -or ($c -eq 124)) { return $false }' '        $null = 0' @(
    @{ name = 'a-quote-is-refused'; run = { -not (Test-HeadLinkPython ([System.IO.Path]::GetFullPath('python3') + '"x')) } },
    @{ name = 'a-pipe-is-refused'; run = { -not (Test-HeadLinkPython ([System.IO.Path]::GetFullPath('python3') + '|x')) } }
)
Test-MutantW 'strict-text-accepts-any-number' 'Test-HeadStrictObjectText' "                return 'it holds a number that is not in the JSON number grammar'" '                $null = 0' @(
    @{ name = 'a-hexadecimal-number-is-refused'; run = { (Test-HeadStrictObjectText '{"port": 0x10}') -cne '' } },
    @{ name = 'a-leading-zero-is-refused'; run = { (Test-HeadStrictObjectText '{"port": 01}') -cne '' } },
    @{ name = 'a-bare-fraction-is-refused'; run = { (Test-HeadStrictObjectText '{"a": .5}') -cne '' } }
)
Test-MutantW 'strict-text-accepts-a-raw-control-character' 'Test-HeadStrictObjectText' "            if (`$code -lt 32) { return 'a string holds a raw control character (JSON requires it escaped)' }" '            $null = 0' @(
    @{ name = 'a-raw-tab-in-a-string-is-refused'; run = { (Test-HeadStrictObjectText ('{"host": "a' + [string][char]9 + 'b"}')) -cne '' } }
)
Test-MutantW 'strict-text-accepts-a-raw-control-character-after-a-backslash' 'Test-HeadStrictObjectText' "                if ((`$i + 1 -lt `$n) -and ([int]`$text[`$i + 1] -lt 32)) { return 'a string holds a raw control character (JSON requires it escaped)' }" '                $null = 0' @(
    @{ name = 'a-raw-tab-after-a-backslash-is-refused'; run = { (Test-HeadStrictObjectText ('{"host": "a\' + [string][char]9 + 'b"}')) -cne '' } }
)


# ============ (10) re-review of fix chain 2, group headplc (docs/SAFETY-RESIDUALS.md, 2026-11-06, "re-review of fix chain 2: fixes, headplc") ============
'(10) item 1 (new-gates-01): an ACKED move of an earlier PLC boot is not in flight; Get-HeadPlcZInFlightAxes is the shared predicate; the lost= path and the current boot are unchanged'

# The world is built with the REAL Set-HeadPlcLinkLine from lines of the shape the sidecar writes (no sidecar, no socket): a nozzle-1 Z move is ACKED with a SEQ, a stop aborts it (BUSY clear,
# DONE_SEQ at its SEQ, same boot), the PLC is power cycled (BOOT_COUNT 1 to 2, DONE_SEQ 0, COUNT_VALID clear), the operator ticks the nozzle and SET_COUNT 0 is accepted (cv 1, count 0,
# DONE_SEQ 2). With $suspect true the suspect pass of the tick (Update-HeadPlcSuspect) runs after every line, as Step-HeadPlcLink runs it.
function New-R3St([long]$boot, [long]$doneSeq, [long]$ackSeq, [int]$busy, [int]$cv, [long]$epoch, [string]$z = '0:0:0:0:0:0:0:0') {
    return ('ST age_ms=0 epoch=' + $epoch + ' boot=' + $boot + ' fault=0 fcode=0 state=ARMED cause=NONE link=up contract=ok ack_seq=' + $ackSeq + ' hb_age=0 wdog=0 busy=' + $busy + ' valve_cmd=0 valve_state=0 valve_policy=0 done_seq=' + $doneSeq + ' done=0 aborted=1 cv=' + $cv + ' z=' + $z + ' r=0:0:0:0:0:0:0:0 suspect=0 awdog=500 afm=0')
}
function Send-R3($hl, [string]$line, [bool]$suspect) {
    $script:r3Now = [double]$script:r3Now + 100.0
    [void](Set-HeadPlcLinkLine $hl $line $script:r3Now)
    if ($suspect) { $null = Update-HeadPlcSuspect $hl $script:r3Now }
}
function Add-R3Move($hl, [long]$id, [long]$seq, [bool]$suspect = $false) {
    $t = New-HeadPlcTicket $id 'WRITING' '' 'MOVE_ABS'
    $t.kind = 'move'; $t.axes = @(0); $t.targets = @([long]-4000); $t.hostTarget = [long]4000; $t.spans = @()
    $hl.tickets[[string]$id] = $t
    Send-R3 $hl ('RES id=' + $id + ' st=ACKED seq=' + $seq) $suspect
    return $t
}
function New-R3World([long]$seq, [string]$stage, [bool]$suspect = $false) {
    Reset-HeadPlcSuspectState
    $script:r3Now = 1000.0
    $hl = New-HeadLinkState
    Send-R3 $hl (New-R3St 1 ($seq - 1) ($seq - 1) 0 1 1) $suspect
    $null = Add-R3Move $hl 7 $seq $suspect
    Send-R3 $hl (New-R3St 1 $seq $seq 0 1 2 '-1500:0:0:0:0:0:0:0') $suspect
    if ($stage -ceq 'abort') { return $hl }
    Send-R3 $hl (New-R3St 2 0 0 0 0 1) $suspect
    if ($stage -ceq 'reboot') { return $hl }
    Send-R3 $hl (New-R3St 2 2 2 0 1 1) $suspect
    return $hl
}
function Get-R3State($hl) { return (Get-HeadPlcInitState $hl.st.fields $hl.tickets 8 $true) }
function Test-R3Pending($hl) { return [bool](Test-HeadPlcInitPending $hl.tickets $hl.st.fields 0) }

# (a) the report's run, with the REAL functions: SEQ 500 (the move) against DONE_SEQ 2 (the new boot's count). The control, SEQ 1, is the same run with a SEQ the new count has reached.
$r3a0 = New-R3World 500 'abort'
Check ((-not (Test-R3Pending $r3a0)) -and ([string]$r3a0.tickets['7'].state -ceq 'ACKED')) '(10) item 1 guard: after the abort, in the same boot, the aborted ticket stays ACKED and is not in flight (the second chain''s rank 1)'
Check (([long]$r3a0.tickets['7'].ackBoot -eq 1) -and (-not [bool]$r3a0.tickets['7'].bootEnded)) '(10) item 1: the ticket carries the BOOT_COUNT it was ACKED under (1) and is not marked while the boot is the same'
$r3a1 = New-R3World 500 'reboot'
Check ((-not (Test-R3Pending $r3a1)) -and [bool]$r3a1.tickets['7'].bootEnded -and ([string]$r3a1.tickets['7'].state -ceq 'ACKED')) '(10) item 1: after the PLC is power cycled (BOOT_COUNT 1 to 2) the ACKED ticket of boot 1 is not in flight, and stays ACKED (no state moves, no row is queued)'
Check (@($r3a1.journal).Count -eq 0) '(10) item 1: ... the boot change queued no head.plc_ticket row (option (a) ends nothing, option (b) would have)'
$r3a2 = New-R3World 500 'tick'
$r3s2 = Get-R3State $r3a2
Check ((-not (Test-R3Pending $r3a2)) -and (@($r3s2.homed) -contains 1) -and (-not [bool]$r3s2.rows[0].pending) -and (-not $r3s2.reasons.ContainsKey('1'))) '(10) item 1 (a): the report''s run (SEQ 500, abort, power cycle, tick, SET_COUNT 0 with DONE_SEQ 2): axis 0 is not pending and nozzle 1 is homed'
$r3c2 = New-R3World 1 'tick'
$r3sc = Get-R3State $r3c2
Check ((-not (Test-R3Pending $r3c2)) -and (@($r3sc.homed) -contains 1)) '(10) item 1 guard: the control, the same run with SEQ 1, is homed on the old code and on the fix'
# The release is not a belief: with the host's suspect pass running, the boot_count mark holds the nozzle un-homed until the Reset's declaration clears it (decision 15).
$r3a3 = New-R3World 500 'tick' $true
$r3s3 = Get-R3State $r3a3
Check ((-not [bool]$r3s3.rows[0].pending) -and [bool]$r3s3.rows[0].suspect -and (-not [bool]$r3s3.rows[0].homed) -and (@($r3s3.undeclared) -contains 1) -and ([string]$r3s3.reasons['1'] -match 'suspect')) '(10) item 1: with the suspect pass running the nozzle is not homed after the boot change (the boot_count mark holds it; the reason is the mark, not a move in flight)'
$null = Clear-HeadPlcSuspect @(0) 'reset_declaration'
$r3s3b = Get-R3State $r3a3
Check (@($r3s3b.homed) -contains 1) '(10) item 1: ... and once the Reset''s declaration has cleared the mark it is homed (the tick and the accepted SET_COUNT 0 are what make the belief)'
Reset-HeadPlcSuspectState

# (b) the same run without the tick: COUNT_VALID is clear, so nothing is believed
$r3b = New-R3World 500 'reboot'
$r3sb = Get-R3State $r3b
Check ((-not [bool]$r3sb.rows[0].homed) -and (@($r3sb.unknown) -contains 1) -and (@($r3sb.undeclared) -contains 1) -and (@($r3sb.raise).Count -eq 0) -and ([string]$r3sb.reasons['1'] -match 'COUNT_VALID clear')) '(10) item 1 (b): without the tick the rebooted nozzle is not homed, is listed unknown and undeclared for its COUNT_VALID, and is not raised'
Check (Test-HeadPlcNozzleBelievedDown 1 $r3b.st.fields $r3b.tickets 100.0 100 100 $true) '(10) item 1 (b): ... and is still believed down (an invalid count is down whatever is pending)'
Check ($null -eq (Get-HeadPlcBelievedZCount $r3b.tickets 1 $false 0 $r3b.st.fields)) '(10) item 1 (b): ... its believed count is unknown (null)'
$r3bp = Get-HeadPlcAutoRaisePlan $r3sb 1000 20000 2000
Check ($null -eq $r3bp.op) '(10) item 1 (b): ... and the auto-raise plan has no op for it'

# (c) no recorded boot: fail closed
$r3c = New-HeadLinkState
$script:r3Now = 1000.0
$null = Add-R3Move $r3c 7 500
Check (([long]$r3c.tickets['7'].ackBoot -eq -1) -or ($null -eq $r3c.tickets['7'].ackBoot)) '(10) item 1 (c): a ticket ACKED while the link holds no status records no boot'
Send-R3 $r3c (New-R3St 1 0 0 0 1 1) $false
Send-R3 $r3c (New-R3St 2 2 2 0 1 1) $false
Check ((Test-R3Pending $r3c) -and (-not [bool]$r3c.tickets['7'].bootEnded)) '(10) item 1 (c): ... and a boot change does not end it: it stays in flight (fail closed)'
$r3c2h = New-HeadLinkState
$r3c2h.tickets['7'] = @{ id = [long]7; kind = 'move'; op = 'MOVE_ABS'; state = 'ACKED'; axes = @(0); targets = @([long]-4000); hostTarget = [long]4000; seq = [long]500; journaled = $false }
$script:r3Now = 1000.0
Send-R3 $r3c2h (New-R3St 1 0 0 0 1 1) $false
Send-R3 $r3c2h (New-R3St 2 2 2 0 1 1) $false
Check ((Test-R3Pending $r3c2h) -and (-not [bool]$r3c2h.tickets['7'].bootEnded)) '(10) item 1 (c): a ticket with no ackBoot field at all (made by hand, or of an older table) is not ended by a boot change either'
$r3c3 = New-HeadLinkState
$script:r3Now = 1000.0
Send-R3 $r3c3 (New-R3St 1 499 499 0 1 1) $false
$null = Add-R3Move $r3c3 7 500
Send-R3 $r3c3 (New-R3St 1 499 500 0 1 1) $false
Send-R3 $r3c3 (New-R3St 1 499 500 0 1 1) $false
Check ((Test-R3Pending $r3c3) -and (-not [bool]$r3c3.tickets['7'].bootEnded)) '(10) item 1 (c): a status of the same boot, repeated, ends nothing; the first status of a link has no status before it and marks nothing'

# (d) a move that is in flight in the CURRENT boot is still in flight
$r3d = New-R3World 500 'reboot'
$null = Add-R3Move $r3d 9 3
Send-R3 $r3d (New-R3St 2 2 3 0 0 1) $false
Check (Test-R3Pending $r3d) '(10) item 1 (d): an ACKED move of the current boot (SEQ 3) whose DONE_SEQ is 2 is in flight, with an older ticket of boot 1 beside it'
Check ((-not [bool]$r3d.tickets['9'].bootEnded) -and ([long]$r3d.tickets['9'].ackBoot -eq 2) -and [bool]$r3d.tickets['7'].bootEnded) '(10) item 1 (d): ... only the ticket of boot 1 is marked; the ticket of boot 2 carries boot 2 and is not'
Check ((@(Get-HeadPlcZInFlightAxes $r3d.tickets $r3d.st.fields) -join ',') -ceq '0') '(10) item 1 (d): ... and Get-HeadPlcZInFlightAxes lists axis 0 for it'
Send-R3 $r3d (New-R3St 2 3 3 1 0 1) $false
Check (Test-R3Pending $r3d) '(10) item 1 (d): with DONE_SEQ at its SEQ and the axis BUSY it is still in flight'
Send-R3 $r3d (New-R3St 2 3 3 0 0 1) $false
Check (-not (Test-R3Pending $r3d)) '(10) item 1 (d): with DONE_SEQ at its SEQ and the axis idle it is not (the rule of the same boot is unchanged)'
Send-R3 $r3d (New-R3St 3 0 0 0 0 1) $false
Check ((-not (Test-R3Pending $r3d)) -and [bool]$r3d.tickets['9'].bootEnded) '(10) item 1 (d): a second boot change (2 to 3) marks the ticket of boot 2 as well'
$r3d2 = New-R3World 500 'reboot'
$null = Add-R3Move $r3d2 9 3
Send-R3 $r3d2 (New-R3St 2 1 3 0 0 1) $false
Check ((Test-R3Pending $r3d2) -and ((@(Get-HeadPlcZInFlightAxes $r3d2.tickets $r3d2.st.fields) -join ',') -ceq '0') -and ((Get-HeadPlcPendingZHostTarget $r3d2.tickets 0 $r3d2.st.fields) -eq 4000)) '(10) item 1 (d): ... an ACKED move of the current boot is also the base of the next Z move while it is in flight (host 4000)'

# (e) the lost= path of the restart plan is unchanged, with or without a boot change before it
function Get-R3RestartTake($hl) {
    [void](Set-HeadPlcLinkLine $hl 'RESTART boot=2 lost=500 lost_outcome=consumed ack=OK' 5000.0)
    $rows = @(Set-HeadPlcRestartLoss $hl.restart $hl.tickets)
    $t = $hl.tickets['7']
    return @{ rows = $rows.Count; state = [string]$t.state; why = [string]$t.why; outcome = [string]$t.outcome; result = [string]$t.result; row = $(if ($rows.Count -gt 0) { [string]$rows[0].outcome } else { '' }) }
}
$r3e1 = New-R3World 500 'reboot'
$r3e = Get-R3RestartTake $r3e1
$r3e0 = New-HeadLinkState
$script:r3Now = 1000.0
Send-R3 $r3e0 (New-R3St 2 499 499 0 1 1) $false
$null = Add-R3Move $r3e0 7 500
Send-R3 $r3e0 (New-R3St 2 500 500 0 1 1) $false
$r3ec = Get-R3RestartTake $r3e0
Check (($r3e.rows -eq 1) -and ($r3e.state -ceq 'LOST') -and ($r3e.why -ceq 'sidecar_restart') -and ($r3e.outcome -ceq 'lost: consumed') -and ($r3e.result -ceq 'OK')) ('(10) item 1 (e): a RESTART with lost= after a boot change takes the ACKED ticket to LOST sidecar_restart, outcome "lost: consumed", result OK (' + $r3e.state + ' ' + $r3e.why + ' ' + $r3e.outcome + ' ' + $r3e.result + ')')
Check (($r3ec.rows -eq $r3e.rows) -and ($r3ec.state -ceq $r3e.state) -and ($r3ec.why -ceq $r3e.why) -and ($r3ec.outcome -ceq $r3e.outcome) -and ($r3ec.result -ceq $r3e.result) -and ($r3ec.row -ceq $r3e.row)) '(10) item 1 (e): ... exactly what the same RESTART does when no boot change came before it (the control run)'
$r3e2 = New-R3World 500 'reboot'
[void](Set-HeadPlcLinkLine $r3e2 'RESTART boot=2' 5000.0)
$r3e2rows = @(Set-HeadPlcRestartLoss $r3e2.restart $r3e2.tickets)
Check (($r3e2rows.Count -eq 0) -and ([string]$r3e2.tickets['7'].state -ceq 'ACKED') -and [bool]$r3e2.tickets['7'].bootEnded) '(10) item 1 (e): a RESTART with no lost= (a reboot seen while running) still takes nothing: the ticket stays ACKED, and it is the boot mark, not a state change, that releases it'

# (f) the next Z move after the reboot is built from the vendor record and the count the PLC reads, not from the stale ticket
$r3f = New-R3World 500 'tick'
$r3ff = $r3f.st.fields
$r3fdn = New-HeadPlcZMoveOp 1 300 0 100 100 $r3ff $r3f.tickets 1000 20000 2.0 42
$r3fup = New-HeadPlcZMoveOp 1 -300 0 100 100 $r3ff $r3f.tickets 1000 20000 2.0 42
Check ($r3fdn.ok -and ([long]$r3fdn.targets[0] -eq -300) -and ([long]$r3fdn.hostTarget -eq 300)) ('(10) item 1 (f): a 3 mm Z down after the reboot is built from the top (target -300, host 300; code ' + [string]$r3fdn.code + ')')
Check ((-not $r3fup.ok) -and ([string]$r3fup.code -ceq 'z_travel_limit')) ('(10) item 1 (f): ... and a 3 mm Z up from the top is refused above Z home, not built as a MOVE_ABS that descends (' + [string]$r3fup.code + ')')
Check (($null -eq (Get-HeadPlcPendingZHostTarget $r3f.tickets 0 $r3ff)) -and ((Get-HeadPlcBelievedZCount $r3f.tickets 1 $true 0 $r3ff) -eq 0)) '(10) item 1 (f): ... the stale ticket gives no base and the believed count is the count the PLC reads (0)'
Check ([bool](Get-HeadPlcZSyncPlan $r3f.tickets $r3ff 100 100)[0].set) '(10) item 1 (f): ... and the Z readback copies the PLC count into the vendor record'
Check (@(Get-HeadPlcZInFlightAxes $r3f.tickets $r3ff).Count -eq 0) '(10) item 1 (f): ... and Get-HeadPlcZInFlightAxes lists no axis (it listed axis 0 on the old rule)'

# (g) Get-HeadPlcZInFlightAxes and Test-HeadPlcTicketInFlight cannot disagree. NOTE (narrow check of fix chain 3, hold_relaxat-N5): this check is STRUCTURAL. It builds its expectation from the same
# predicate it compares, so it pins only that there is no second copy of the rule; a wrong predicate would pass it. The predicate is pinned by (a) to (f) and (h), the section (9) mutants, (6) g1-4 and section (11).
# The expected answer is built from the shared predicate over its own grid: a move ticket counts for ZInFlight when
# it is WRITING or ACKED (a SUBMITTED or QUEUED move has not reached the PLC) and the predicate says in flight, on each of its axes 0 to 7.
function Get-R3Grid {
    $states = @('SUBMITTED', 'QUEUED', 'WRITING', 'ACKED', 'DONE', 'LOST')
    $statuses = @($null, @{ busy = '0'; done_seq = '5' }, @{ busy = '0'; done_seq = '4' }, @{ busy = '1'; done_seq = '5' }, @{ busy = '4'; done_seq = '5' }, @{ busy = '0' }, @{ cv = '1' })
    $axesSets = @(@(0), @(2, 9), @(0, 3), @(8))
    $seen = 0
    $inFlight = 0
    $bad = @()
    foreach ($gs in $states) {
        foreach ($gq in @([long]-1, [long]5)) {
            foreach ($gb in @($false, $true)) {
                foreach ($ga in $axesSets) {
                    foreach ($gf in $statuses) {
                        $gt = @{ id = [long]1; kind = 'move'; op = 'MOVE_ABS'; state = $gs; axes = @($ga); seq = $gq }
                        if ($gb) { $gt.bootEnded = $true }
                        $want = @()
                        if (($gs -ceq 'WRITING') -or ($gs -ceq 'ACKED')) {
                            foreach ($ax in @($ga)) { if (($ax -ge 0) -and ($ax -le 7) -and (Test-HeadPlcTicketInFlight $gt $gf $ax)) { $want += $ax } }
                        }
                        $got = @(Get-HeadPlcZInFlightAxes @{ '1' = $gt } $gf)
                        $seen = $seen + 1
                        if ($want.Count -gt 0) { $inFlight = $inFlight + 1 }
                        if (($want -join ',') -cne ($got -join ',')) {
                            $gl = 'none'
                            if ($null -ne $gf) { $gl = (@($gf.Keys | Sort-Object) -join '.') + '=' + (@($gf.Keys | Sort-Object | ForEach-Object { $gf[$_] }) -join '.') }
                            $bad += ($gs + '/seq' + $gq + '/ended' + $gb + '/axes' + ($ga -join '.') + '/status ' + $gl + ' want [' + ($want -join ',') + '] got [' + ($got -join ',') + ']')
                        }
                    }
                }
            }
        }
    }
    return @{ seen = $seen; inFlight = $inFlight; bad = $bad; cases = ($states.Count * 2 * 2 * $axesSets.Count * $statuses.Count) }
}
$r3g = Get-R3Grid
Check (($r3g.bad.Count -eq 0) -and ($r3g.seen -eq $r3g.cases) -and ($r3g.inFlight -gt 100)) ('(10) item 1 (g): Get-HeadPlcZInFlightAxes agrees with Test-HeadPlcTicketInFlight over the whole grid (' + $r3g.seen + ' cases, ' + $r3g.inFlight + ' with an axis in flight, ' + $r3g.bad.Count + ' disagree' + $(if ($r3g.bad.Count -gt 0) { ': ' + ($r3g.bad[0..([Math]::Min(2, $r3g.bad.Count - 1))] -join '; ') } else { '' }) + ')')
Check ((@(Get-HeadPlcZInFlightAxes @{ '1' = @{ id = [long]1; kind = 'valve'; state = 'ACKED'; axes = @(0); seq = [long]5 } } $null).Count -eq 0) -and (@(Get-HeadPlcZInFlightAxes $null $null).Count -eq 0)) '(10) item 1 (g) guard: a valve ticket and a missing table count for nothing'

# (h) the helper on its own (a pure function over a ticket table): which tickets it marks and which it leaves
try {
    $r3h = @{
        '1' = @{ kind = 'move'; state = 'ACKED'; ackBoot = [long]1 }
        '2' = @{ kind = 'move'; state = 'ACKED'; ackBoot = [long]2 }
        '3' = @{ kind = 'move'; state = 'ACKED'; ackBoot = [long]-1 }
        '4' = @{ kind = 'move'; state = 'ACKED' }
        '5' = @{ kind = 'move'; state = 'DONE'; ackBoot = [long]1 }
        '6' = @{ kind = 'move'; state = 'WRITING'; ackBoot = [long]1 }
        '7' = @{ kind = 'valve'; state = 'ACKED'; ackBoot = [long]1 }
    }
    $r3hn = Set-HeadPlcBootEnded $r3h ([long]2)
    $r3hMarked = @($r3h.Keys | Where-Object { [bool]$r3h[$_].bootEnded } | Sort-Object)
    Check ((($r3hMarked -join ',') -ceq '1,7') -and ($r3hn -eq 2)) ('(10) item 1 (h): Set-HeadPlcBootEnded marks the ACKED tickets whose recorded boot (0 or more) differs from the new one, and no other (marked ' + ($r3hMarked -join ',') + '; returned ' + $r3hn + ')')
    Check ((Set-HeadPlcBootEnded $null ([long]2)) -eq 0) '(10) item 1 (h): ... a missing table marks nothing'
    Check ((Set-HeadPlcBootEnded @{ '1' = @{ kind = 'move'; state = 'ACKED'; ackBoot = [long]1 } } ([long]-1)) -eq 0) '(10) item 1 (h): ... and a boot of -1 (none read) marks nothing'
} catch {
    'FAIL  (10) item 1 (h) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# Mutants of item 1: each puts one part of the fix back, in a child scope. A probe builds its own world, so a mutated Set-HeadPlcLinkLine is the one it runs.
Test-MutantW 'boot-change-ends-nothing' 'Set-HeadPlcLinkLine' '        if (($prevBoot -ge 0) -and ($prevBoot -ne [long]$boot)) { [void](Set-HeadPlcBootEnded $hl.tickets ([long]$boot)) }' '$null = 0' @(
    @{ name = 'the-report-run-is-not-pending-after-the-boot-change'; run = { $w = New-R3World 500 'tick'; (-not (Test-R3Pending $w)) -and (@((Get-R3State $w).homed) -contains 1) } }
)
Test-MutantW 'ack-boot-not-recorded' 'Set-HeadPlcLinkLine' '                if (($null -ne $hl.st) -and ($null -ne $hl.st.fields)) { $t.ackBoot = Get-HeadPlcNumField $hl.st.fields ''boot'' }' '$null = 0' @(
    @{ name = 'the-ticket-carries-its-boot'; run = { $w = New-R3World 500 'abort'; [long]$w.tickets['7'].ackBoot -eq 1 } },
    @{ name = 'the-report-run-is-not-pending-after-the-boot-change'; run = { $w = New-R3World 500 'tick'; -not (Test-R3Pending $w) } }
)
Test-MutantW 'predicate-ignores-the-boot-mark' 'Test-HeadPlcTicketInFlight' '    if ([bool]$t.bootEnded) { return $false }' '    $null = 0' @(
    @{ name = 'a-ticket-of-an-earlier-boot-is-not-in-flight'; run = { $w = New-R3World 500 'tick'; (-not (Test-R3Pending $w)) -and (@((Get-R3State $w).homed) -contains 1) } },
    @{ name = 'the-next-z-down-is-built-from-the-top'; run = { $w = New-R3World 500 'tick'; $m = New-HeadPlcZMoveOp 1 300 0 100 100 $w.st.fields $w.tickets 1000 20000 2.0 42; $m.ok -and ([long]$m.targets[0] -eq -300) } }
)
Test-MutantW 'boot-end-marks-a-ticket-with-no-recorded-boot' 'Set-HeadPlcBootEnded' '        if ($was -lt 0) { continue }' '        $null = 0' @(
    @{ name = 'a-ticket-acked-with-no-status-stays-in-flight'; run = { $c = New-HeadLinkState; $script:r3Now = 1000.0; $null = Add-R3Move $c 7 500; Send-R3 $c (New-R3St 1 0 0 0 1 1) $false; Send-R3 $c (New-R3St 2 2 2 0 1 1) $false; (Test-R3Pending $c) -and (-not [bool]$c.tickets['7'].bootEnded) } },
    @{ name = 'a-hand-made-ticket-with-no-boot-stays-in-flight'; run = { $t = @{ '1' = @{ kind = 'move'; state = 'ACKED' } }; $n = Set-HeadPlcBootEnded $t ([long]2); ($n -eq 0) -and (-not [bool]$t['1'].bootEnded) } }
)
Test-MutantW 'boot-end-marks-a-ticket-of-the-current-boot' 'Set-HeadPlcBootEnded' '        if ($was -eq $boot) { continue }' '        $null = 0' @(
    @{ name = 'a-ticket-of-the-boot-just-read-is-not-marked'; run = { $t = @{ '1' = @{ kind = 'move'; state = 'ACKED'; ackBoot = [long]2 } }; $n = Set-HeadPlcBootEnded $t ([long]2); ($n -eq 0) -and (-not [bool]$t['1'].bootEnded) } }
)
Test-MutantW 'boot-end-marks-a-ticket-that-is-not-acked' 'Set-HeadPlcBootEnded' '        if ([string]$t.state -cne ''ACKED'') { continue }' '$null = 0' @(
    @{ name = 'only-an-acked-ticket-is-marked'; run = { $t = @{ '1' = @{ kind = 'move'; state = 'WRITING'; ackBoot = [long]1 } }; $n = Set-HeadPlcBootEnded $t ([long]2); ($n -eq 0) -and (-not [bool]$t['1'].bootEnded) } }
)
# The old copy of the rule, on one line, as Get-HeadPlcZInFlightAxes carried it before the fix.
$r3ZinTo = @'
            $bz = [long]-1; $dz = [long]-1; if ($null -ne $fields) { $bz = Get-HeadPlcNumField $fields 'busy'; $dz = Get-HeadPlcNumField $fields 'done_seq' }; if (($st -ceq 'ACKED') -and ($bz -ge 0) -and ($dz -ge 0) -and ([long]$t.seq -ge 0) -and ((($bz -shr $ai) -band 1) -eq 0) -and (Test-HeadPlcSeqReached ([long]$t.seq) $dz)) { continue }
'@
Test-MutantW 'z-in-flight-axes-has-its-own-copy' 'Get-HeadPlcZInFlightAxes' '            if (-not (Test-HeadPlcTicketInFlight $t $fields $ai)) { continue }' $r3ZinTo @(
    @{ name = 'the-two-agree-over-a-boot-ended-ticket'; run = { $t = @{ '1' = @{ id = [long]1; kind = 'move'; state = 'ACKED'; axes = @(0); seq = [long]500; bootEnded = $true } }; (@(Get-HeadPlcZInFlightAxes $t @{ busy = '0'; done_seq = '2' }).Count -eq 0) -and (-not (Test-HeadPlcTicketInFlight $t['1'] @{ busy = '0'; done_seq = '2' } 0)) } },
    @{ name = 'the-report-run-lists-no-axis-in-flight'; run = { $w = New-R3World 500 'tick'; @(Get-HeadPlcZInFlightAxes $w.tickets $w.st.fields).Count -eq 0 } },
    @{ name = 'the-grid-has-no-disagreement'; run = { (Get-R3Grid).bad.Count -eq 0 } }
)
$script:r3Now = 0.0
Reset-HeadPlcSuspectState


# ============ (11) narrow check of fix chain 3, group headplc (docs/SAFETY-RESIDUALS.md, 2026-11-07, "narrow check of fix chain 3: fixes, headplc") ============
'(11) F1 a boot-ended ticket gives no span; F2 a boot-ended ticket is not DONE and its wait is lost; F3 the valve belief (a recorded open item); N3 the first-status guard and the order of the predicate'

# Worlds are built, as in section (10), with the REAL Set-HeadPlcLinkLine from lines of the shape the sidecar writes. New-R4St differs from New-R3St in the two masks (DONE and ABORTED) and in
# VALVE_STATE, which section (10) holds at done=0 aborted=1 valve_state=0.
function New-R4St([long]$boot, [long]$doneSeq, [long]$ackSeq, [int]$busy, [int]$cv, [long]$epoch, [int]$doneMask = 0, [int]$abortedMask = 1, [int]$valveState = 0, [string]$z = '0:0:0:0:0:0:0:0') {
    return ('ST age_ms=0 epoch=' + $epoch + ' boot=' + $boot + ' fault=0 fcode=0 state=ARMED cause=NONE link=up contract=ok ack_seq=' + $ackSeq + ' hb_age=0 wdog=0 busy=' + $busy + ' valve_cmd=0 valve_state=' + $valveState + ' valve_policy=0 done_seq=' + $doneSeq + ' done=' + $doneMask + ' aborted=' + $abortedMask + ' cv=' + $cv + ' z=' + $z + ' r=0:0:0:0:0:0:0:0 suspect=0 awdog=500 afm=0')
}
# A nozzle-1 Z move with a recorded span (S, T), ACKED with a SEQ through the real RES handling.
function Add-R4Move($hl, [long]$id, [long]$seq, [long]$from, [long]$to) {
    $t = New-HeadPlcTicket $id 'WRITING' '' 'MOVE_ABS'
    $t.kind = 'move'; $t.axes = @(0); $t.targets = @($to); $t.hostTarget = [long]4000; $t.spans = @(@{ axis = 0; from = $from; to = $to })
    $hl.tickets[[string]$id] = $t
    Send-R3 $hl ('RES id=' + $id + ' st=ACKED seq=' + $seq) $false
    return $t
}
# F1: ticket 7 (span -1000 to -4000) is ACKED under boot 1 with $seq, runs, and then either a stop aborts it in the same boot ('abort': BUSY clear, DONE_SEQ at its SEQ, COUNT_VALID clear) or
# the PLC is power cycled ('reboot': boot 2, DONE_SEQ 2, ACK_SEQ 0, COUNT_VALID clear).
function New-R4SpanWorld([long]$seq, [string]$stage) {
    Reset-HeadPlcSuspectState
    $script:r3Now = 1000.0
    $hl = New-HeadLinkState
    Send-R3 $hl (New-R4St 1 ($seq - 1) ($seq - 1) 0 1 1) $false
    $null = Add-R4Move $hl 7 $seq -1000 -4000
    Send-R3 $hl (New-R4St 1 ($seq - 1) $seq 1 1 1 0 1 0 '-1500:0:0:0:0:0:0:0') $false
    if ($stage -ceq 'abort') { Send-R3 $hl (New-R4St 1 $seq $seq 0 0 2 0 1 0 '-1500:0:0:0:0:0:0:0') $false; return $hl }
    Send-R3 $hl (New-R4St 2 2 0 0 0 1) $false
    return $hl
}
function Get-R4Plan($hl) {
    $state = Get-HeadPlcInitState $hl.st.fields $hl.tickets 8 $true
    $cfg = [pscustomobject]@{ abort_run_on_max_mm = 2; z_pulses_per_mm = 100 }
    return (Get-HeadPlcAssistedRaisePlan $state $hl.tickets $cfg @() 0.0 1000 20000 2000)
}
function Get-R4RaiseText($plan) { return (@($plan.raise.Keys | Sort-Object | ForEach-Object { [string]$_ + ':' + [string]$plan.raise[$_] }) -join ',') }

# (a) F1. The old code answered the span of the dead move for every SEQ.
foreach ($r4seq in @(500, 3, 2, 1)) {
    $r4w = New-R4SpanWorld $r4seq 'reboot'
    $r4p = Get-R4Plan $r4w
    $r4span = Get-HeadPlcAbortSpan $r4w.tickets 0
    Check ([bool]$r4w.tickets['7'].bootEnded -and ([string]$r4w.tickets['7'].state -ceq 'ACKED') -and ($null -eq $r4span) -and $r4p.offered -and (@($r4p.nozzles).Count -eq 0) -and ((Get-R4RaiseText $r4p) -ceq '') -and (@($r4p.no_span) -contains 1)) ('(11) F1: SEQ ' + $r4seq + ', abort, power cycle (DONE_SEQ 2): the ticket of boot 1 is marked and gives no span, the plan offers no raise for nozzle 1 and lists it in no_span (span ' + $(if ($null -eq $r4span) { 'none' } else { [string]$r4span.from + ' to ' + [string]$r4span.to }) + '; raise [' + (Get-R4RaiseText $r4p) + ']; no_span ' + (@($r4p.no_span) -join ',') + ')')
}
# the control: the same move aborted inside one boot gives its span and the raise of the shallower end less the margin (|-1000| - 2 mm x 100 = 800)
$r4c = New-R4SpanWorld 500 'abort'
$r4cp = Get-R4Plan $r4c
$r4cs = Get-HeadPlcAbortSpan $r4c.tickets 0
Check ((-not [bool]$r4c.tickets['7'].bootEnded) -and ($null -ne $r4cs) -and ([long]$r4cs.from -eq -1000) -and ([long]$r4cs.to -eq -4000) -and ((Get-R4RaiseText $r4cp) -ceq '1:800')) ('(11) F1 guard: the same move aborted inside one boot (no boot change) still gives its span and the raise of 800 (raise [' + (Get-R4RaiseText $r4cp) + '])')
# a move ACKED under the current boot, after the boot, decides: it gives its own span, never the span of the ticket of boot 1
$r4n = New-R4SpanWorld 500 'reboot'
$null = Add-R4Move $r4n 9 3 -500 -2000
Send-R3 $r4n (New-R4St 2 3 3 0 0 2 0 1 0 '-700:0:0:0:0:0:0:0') $false
$r4ns = Get-HeadPlcAbortSpan $r4n.tickets 0
$r4np = Get-R4Plan $r4n
Check ((-not [bool]$r4n.tickets['9'].bootEnded) -and [bool]$r4n.tickets['7'].bootEnded -and ($null -ne $r4ns) -and ([long]$r4ns.from -eq -500) -and ([long]$r4ns.to -eq -2000) -and ((Get-R4RaiseText $r4np) -ceq '1:300')) ('(11) F1 guard: a move ACKED under the current boot (span -500 to -2000) still gives its own span and a raise of 300 (|-500| - 200), not the span of boot 1 (raise [' + (Get-R4RaiseText $r4np) + '])')
# the tick plus SET_COUNT 0 stays the way to a believed position: after it the nozzle is homed and no raise is planned either way
$r4t = New-R4SpanWorld 500 'reboot'
Send-R3 $r4t (New-R4St 2 4 4 0 1 1) $false
Check ((@((Get-HeadPlcInitState $r4t.st.fields $r4t.tickets 8 $true).homed) -contains 1) -and ($null -eq (Get-HeadPlcAbortSpan $r4t.tickets 0))) '(11) F1: once the PLC reports COUNT_VALID set again for the rebooted nozzle (the tick and an accepted SET_COUNT 0 are what do that) it is homed from its count, and the dead ticket still gives no span'

# (b) F2: the DONE sweep and the wait. The sequence of the check: ticket 7 ACKED (SEQ 7) under boot 1, an ST of boot 2 with DONE_SEQ 0, then an ST of boot 2 with DONE_SEQ 7, the axis DONE bit set and ABORTED clear.
function New-R4DoneWorld([bool]$boot) {
    Reset-HeadPlcSuspectState
    $script:r3Now = 1000.0
    $hl = New-HeadLinkState
    Send-R3 $hl (New-R4St 1 6 6 0 1 1) $false
    $null = Add-R3Move $hl 7 7
    Send-R3 $hl (New-R4St 1 6 7 1 1 1 0 0 0 '-1500:0:0:0:0:0:0:0') $false
    if ($boot) { Send-R3 $hl (New-R4St 2 0 0 0 0 1 0 0) $false }
    return $hl
}
function Invoke-R4DonePass($hl) {
    $before = Update-HeadPlcDone $hl.tickets $hl.st.fields $hl
    Send-R3 $hl (New-R4St $(if ([bool]$hl.tickets['7'].bootEnded) { 2 } else { 1 }) 7 7 0 1 1 1 0) $false
    $after = Update-HeadPlcDone $hl.tickets $hl.st.fields $hl
    return @{ before = [int]$before; after = [int]$after }
}
$r4d = New-R4DoneWorld $true
$r4dEnded = ([bool]$r4d.tickets['7'].bootEnded -and ([string]$r4d.tickets['7'].state -ceq 'ACKED'))
$r4dPass = Invoke-R4DonePass $r4d
$r4dRep = Get-HeadPlcDoneReport $r4d.tickets['7'] $r4d.st.fields 0
$r4dWait = Get-HeadPlcZWaitState $r4d.tickets 7
Check ($r4dEnded -and ($r4dPass.before -eq 0) -and ($r4dPass.after -eq 0) -and ([string]$r4d.tickets['7'].state -ceq 'ACKED') -and (@($r4d.journal).Count -eq 0)) ('(11) F2: a ticket of boot 1 is not moved to DONE by an ST of boot 2 that reaches its SEQ with the DONE bit set and ABORTED clear: it stays ACKED and no head.plc_ticket row is queued (sweep moved ' + $r4dPass.before + ' then ' + $r4dPass.after + '; state ' + [string]$r4d.tickets['7'].state + '; rows ' + @($r4d.journal).Count + ')')
Check ((-not [bool]$r4dRep.done) -and ([string]$r4dRep.why -ceq 'boot_ended')) ('(11) F2: the DONE rule answers not done, boot_ended, for it (' + [string]$r4dRep.why + ')')
Check (([string]$r4dWait.state -ceq 'refused') -and ([string]$r4dWait.code -ceq 'head_plc_ticket_lost') -and ([string]$r4dWait.why -match 'restart')) ('(11) F2: the wait on it reads a lost move (refused / head_plc_ticket_lost, and the reason says the head PLC restarted), not done and not a wait: ' + [string]$r4dWait.state + ' / ' + [string]$r4dWait.code + ' / ' + [string]$r4dWait.why)
# the control: the same ticket with no boot change goes DONE with its row, and the wait reads done
$r4k = New-R4DoneWorld $false
$r4kPass = Invoke-R4DonePass $r4k
$r4kWait = Get-HeadPlcZWaitState $r4k.tickets 7
Check ((-not [bool]$r4k.tickets['7'].bootEnded) -and ($r4kPass.after -eq 1) -and ([string]$r4k.tickets['7'].state -ceq 'DONE') -and (@($r4k.journal).Count -eq 1) -and ([string]$r4k.journal[0].state -ceq 'DONE') -and ([string]$r4kWait.state -ceq 'done')) '(11) F2 guard: the same ticket with no boot change goes DONE by the sweep, queues its one row, and the wait reads done (the DONE rule of section 2.4 is unchanged)'
# a ticket of the current boot that is still running is still waited for (the lost reading is for the mark only)
$r4w2 = New-R4DoneWorld $false
$r4wait2 = Get-HeadPlcZWaitState $r4w2.tickets 7
Check (([string]$r4wait2.state -ceq 'wait') -and ([string]$r4wait2.code -ceq '')) '(11) F2 guard: an ACKED ticket with no mark, still running in its own boot, is still waited for'

Test-MutantW 'abort-span-reads-a-boot-ended-ticket' 'Get-HeadPlcAbortSpan' '    if ([bool]$newest.bootEnded) { return $null }' '    $null = 0' @(
    @{ name = 'the-span-of-a-ticket-of-an-earlier-boot-is-not-read'; run = { $w = New-R4SpanWorld 500 'reboot'; $null -eq (Get-HeadPlcAbortSpan $w.tickets 0) } },
    @{ name = 'the-plan-offers-no-raise-after-the-boot-for-seq-3'; run = { $w = New-R4SpanWorld 3 'reboot'; $p = Get-R4Plan $w; ((Get-R4RaiseText $p) -ceq '') -and (@($p.no_span) -contains 1) } }
)
Test-MutantW 'done-sweep-ignores-the-boot-mark' 'Get-HeadPlcDoneReport' '    if ([bool]$ticket.bootEnded) { return @{ done = $false; why = ''boot_ended'' } }' '    $null = 0' @(
    @{ name = 'the-sweep-does-not-move-a-ticket-of-an-earlier-boot'; run = { $w = New-R4DoneWorld $true; $p = Invoke-R4DonePass $w; ($p.after -eq 0) -and ([string]$w.tickets['7'].state -ceq 'ACKED') -and (@($w.journal).Count -eq 0) } },
    @{ name = 'the-report-says-boot-ended'; run = { $w = New-R4DoneWorld $true; Send-R3 $w (New-R4St 2 7 7 0 1 1 1 0) $false; (Get-HeadPlcDoneReport $w.tickets['7'] $w.st.fields 0).why -ceq 'boot_ended' } }
)
Test-MutantW 'wait-z-reads-a-boot-ended-ticket-as-open' 'Get-HeadPlcZWaitState' '    if (($s -ceq ''ACKED'') -and [bool]$t.bootEnded) {' '    if ($false) {' @(
    @{ name = 'the-wait-on-a-ticket-of-an-earlier-boot-is-lost'; run = { $w = New-R4DoneWorld $true; $x = Get-HeadPlcZWaitState $w.tickets 7; ([string]$x.state -ceq 'refused') -and ([string]$x.code -ceq 'head_plc_ticket_lost') } }
)

# (c) F3, a recorded open item (docs/SAFETY-RESIDUALS.md, 2026-11-07, "narrow check of fix chain 3: fixes, headplc", item 3). The valve belief is NOT changed by this chain: an ACKED valve-ON ticket of an earlier boot
# stays believed ON until ACK_SEQ reaches its SEQ, which a rebooted PLC (ACK_SEQ restarts at 0) may never do. What it should be believed after a boot is the owner's question (recommended: unknown until a
# status read-back or an operator declaration), so this check PINS the answer of the present code and says so: a change to it must be made on purpose, with the owner's answer, and this check changed with it.
function New-R4ValveWorld([bool]$boot) {
    Reset-HeadPlcSuspectState
    $script:r3Now = 1000.0
    $hl = New-HeadLinkState
    Send-R3 $hl (New-R4St 1 499 499 0 1 1) $false
    $t = New-HeadPlcTicket 9 'WRITING' '' 'VALVE_SET'
    $t.kind = 'valve'; $t.value = [long]1; $t.mask = [long]1
    $hl.tickets['9'] = $t
    Send-R3 $hl 'RES id=9 st=ACKED seq=500' $false
    Send-R3 $hl (New-R4St 1 499 500 0 1 1 0 1 1) $false
    if ($boot) { Send-R3 $hl (New-R4St 2 0 0 0 0 1 0 1 0) $false }
    return $hl
}
$r4v0 = New-R4ValveWorld $false
Check (Get-HeadPlcBelievedValveOn $r4v0.tickets 1 $r4v0.st.fields 0.0) '(11) F3 guard: an ACKED valve-ON ticket in its own boot, VALVE_STATE reading 1, is believed ON'
$r4v = New-R4ValveWorld $true
Check ([bool]$r4v.tickets['9'].bootEnded -and ([string]$r4v.tickets['9'].state -ceq 'ACKED') -and ([long]$r4v.st.fields['valve_state'] -eq 0) -and (Get-HeadPlcBelievedValveOn $r4v.tickets 1 $r4v.st.fields 0.0)) '(11) F3 (RECORDED OPEN ITEM, pinned not fixed): after a PLC boot (ACK_SEQ 0, VALVE_STATE 0) the ticket is marked and still ACKED, and nozzle 1 is still believed ON; what it should be believed is the owner''s question'
Test-MutantW 'open-item-valve-belief-reads-the-boot-mark' 'Get-HeadPlcBelievedValveOn' '    if (($null -ne $acked) -and ((([long]$acked.value) -band $bit) -ne 0)) {' '    if (($null -ne $acked) -and (-not [bool]$acked.bootEnded) -and ((([long]$acked.value) -band $bit) -ne 0)) {' @(
    @{ name = 'the-pinned-answer-of-the-open-item-changes-with-the-one-condition'; run = { $w = New-R4ValveWorld $true; [bool](Get-HeadPlcBelievedValveOn $w.tickets 1 $w.st.fields 0.0) } }
)

# (d) N3 (a): Set-HeadPlcLinkLine marks nothing on the first status of a link (no status before it), and a status of boot 0 is a status (the guard is 0 or more).
function New-R4PlainTicket([long]$ackBoot) {
    return @{ id = [long]7; kind = 'move'; op = 'MOVE_ABS'; state = 'ACKED'; axes = @(0); targets = @([long]-4000); hostTarget = [long]4000; seq = [long]500; ackBoot = $ackBoot; spans = @(); journaled = $false }
}
function Get-R4FirstStatusMark {
    $script:r3Now = 1000.0
    $hl = New-HeadLinkState
    $hl.tickets['7'] = New-R4PlainTicket 1
    Send-R3 $hl (New-R4St 3 2 2 0 1 1) $false
    $first = [bool]$hl.tickets['7'].bootEnded
    Send-R3 $hl (New-R4St 3 2 2 0 1 1) $false
    $same = [bool]$hl.tickets['7'].bootEnded
    Send-R3 $hl (New-R4St 4 0 0 0 0 1) $false
    return @{ first = $first; same = $same; later = [bool]$hl.tickets['7'].bootEnded }
}
function Get-R4BootZeroMark {
    $script:r3Now = 1000.0
    $hl = New-HeadLinkState
    Send-R3 $hl (New-R4St 0 499 499 0 1 1) $false
    $null = Add-R3Move $hl 7 500
    Send-R3 $hl (New-R4St 0 499 500 0 1 1) $false
    $same = [bool]$hl.tickets['7'].bootEnded
    Send-R3 $hl (New-R4St 1 0 0 0 0 1) $false
    return @{ ackBoot = [long]$hl.tickets['7'].ackBoot; same = $same; later = [bool]$hl.tickets['7'].bootEnded }
}
$r4f = Get-R4FirstStatusMark
Check ((-not $r4f.first) -and (-not $r4f.same) -and $r4f.later) ('(11) N3: a ticket with a recorded boot on a link with no status is not marked by the first status (boot 3), nor by a repeat of it, and is marked by the next boot change, 3 to 4 (first ' + $r4f.first + ', repeat ' + $r4f.same + ', later ' + $r4f.later + ')')
$r4z = Get-R4BootZeroMark
Check (($r4z.ackBoot -eq 0) -and (-not $r4z.same) -and $r4z.later) ('(11) N3: a ticket ACKED under BOOT_COUNT 0 is marked by the status of boot 1 and not by a repeat of boot 0: a status of boot 0 is a status (ackBoot ' + $r4z.ackBoot + ', repeat ' + $r4z.same + ', later ' + $r4z.later + ')')
Test-MutantW 'boot-change-needs-a-prior-status' 'Set-HeadPlcLinkLine' '($prevBoot -ge 0) -and ' '' @(
    @{ name = 'the-first-status-of-a-link-marks-nothing'; run = { $m = Get-R4FirstStatusMark; (-not $m.first) -and $m.later } }
)
Test-MutantW 'boot-zero-is-not-a-status' 'Set-HeadPlcLinkLine' '($prevBoot -ge 0)' '($prevBoot -gt 0)' @(
    @{ name = 'a-change-from-boot-0-marks-the-ticket'; run = { $m = Get-R4BootZeroMark; ($m.ackBoot -eq 0) -and $m.later } }
)

# (e) N3 (b): the order inside Test-HeadPlcTicketInFlight. The status comes first: with no status, or a status without BUSY or DONE_SEQ, or a ticket with no SEQ, an ACKED ticket is in flight whether or not
# it is marked (fail closed, as Test-HeadPlcAxisPending is without a status). With a complete status the mark wins over BUSY and DONE_SEQ (the rebooted PLC's numbers are not the old ticket's).
function New-R4MoveTicket([bool]$marked, [long]$seq = 500) {
    $t = @{ id = [long]1; kind = 'move'; op = 'MOVE_ABS'; state = 'ACKED'; axes = @(0); seq = $seq }
    if ($marked) { $t.bootEnded = $true }
    return $t
}
$r4m = New-R4MoveTicket $true
$r4u = New-R4MoveTicket $false
Check (Test-HeadPlcTicketInFlight $r4m $null 0) '(11) N3: a marked ACKED ticket with no status is in flight (fail closed; the old order released it)'
Check ((Test-HeadPlcTicketInFlight $r4m @{ busy = '0' } 0) -and (Test-HeadPlcTicketInFlight $r4m @{ done_seq = '2' } 0) -and (Test-HeadPlcTicketInFlight $r4m @{ cv = '1' } 0)) '(11) N3: a marked ACKED ticket under a status without DONE_SEQ, without BUSY, or without both is in flight'
Check (Test-HeadPlcTicketInFlight (New-R4MoveTicket $true -1) @{ busy = '0'; done_seq = '2' } 0) '(11) N3: a marked ACKED ticket with no SEQ is in flight (fail closed)'
Check ((-not (Test-HeadPlcTicketInFlight $r4m @{ busy = '0'; done_seq = '2' } 0)) -and (-not (Test-HeadPlcTicketInFlight $r4m @{ busy = '1'; done_seq = '2' } 0)) -and (-not (Test-HeadPlcTicketInFlight $r4m @{ busy = '0'; done_seq = '600' } 0))) '(11) N3: with a complete status the mark wins: a marked ACKED ticket is not in flight whatever BUSY (axis 0 busy or idle) and DONE_SEQ (short of its SEQ or past it) say'
Check ((Test-HeadPlcTicketInFlight $r4u $null 0) -and (Test-HeadPlcTicketInFlight $r4u @{ busy = '1'; done_seq = '2' } 0) -and (Test-HeadPlcTicketInFlight $r4u @{ busy = '0'; done_seq = '2' } 0) -and (-not (Test-HeadPlcTicketInFlight $r4u @{ busy = '0'; done_seq = '600' } 0))) '(11) N3 guard: the unmarked ticket is unchanged (in flight with no status, while BUSY, while DONE_SEQ is short of its SEQ; not in flight once idle and DONE_SEQ is past it)'
Check ((Test-HeadPlcInitPending @{ '1' = $r4m } $null 0) -and (Test-HeadPlcAxisPending @{ '1' = $r4m } 0 $null)) '(11) N3: Test-HeadPlcInitPending and Test-HeadPlcAxisPending now agree for a marked ticket with no status (both pending)'
Test-MutantW 'boot-mark-read-before-the-status' 'Test-HeadPlcTicketInFlight' '    if (($busy -lt 0) -or ($doneSeq -lt 0) -or ([long]$t.seq -lt 0)) { return $true }' '    if ((-not [bool]$t.bootEnded) -and (($busy -lt 0) -or ($doneSeq -lt 0) -or ([long]$t.seq -lt 0))) { return $true }' @(
    @{ name = 'a-marked-ticket-with-no-status-is-in-flight'; run = { Test-HeadPlcTicketInFlight (New-R4MoveTicket $true) $null 0 } },
    @{ name = 'a-marked-ticket-under-a-status-without-done-seq-is-in-flight'; run = { Test-HeadPlcTicketInFlight (New-R4MoveTicket $true) @{ busy = '0' } 0 } },
    @{ name = 'a-marked-ticket-with-no-seq-is-in-flight'; run = { Test-HeadPlcTicketInFlight (New-R4MoveTicket $true -1) @{ busy = '0'; done_seq = '2' } 0 } }
)
Test-MutantW 'boot-mark-read-after-the-busy-test' 'Test-HeadPlcTicketInFlight' '    if ([bool]$t.bootEnded) { return $false }' '    if ([bool]$t.bootEnded -and ((($busy -shr $axis) -band 1) -eq 0)) { return $false }' @(
    @{ name = 'a-marked-ticket-on-a-busy-axis-is-not-in-flight'; run = { -not (Test-HeadPlcTicketInFlight (New-R4MoveTicket $true) @{ busy = '1'; done_seq = '2' } 0) } }
)
Test-MutantW 'boot-mark-read-after-the-done-seq-test' 'Test-HeadPlcTicketInFlight' '    if ([bool]$t.bootEnded) { return $false }' '    if ([bool]$t.bootEnded -and (Test-HeadPlcSeqReached ([long]$t.seq) $doneSeq)) { return $false }' @(
    @{ name = 'a-marked-ticket-whose-seq-the-new-boots-done-seq-has-not-reached-is-not-in-flight'; run = { -not (Test-HeadPlcTicketInFlight (New-R4MoveTicket $true) @{ busy = '0'; done_seq = '2' } 0) } }
)
$script:r3Now = 0.0
Reset-HeadPlcSuspectState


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
Test-MutantW 'abort-span-takes-the-newest-that-has-a-span' 'Get-HeadPlcAbortSpan' '        if ([long]$t.id -lt $cutId) { continue }' ('        if ([long]$t.id -lt $cutId) { continue }' + "`n" + '        if (($st -cne ''ACKED'') -or ($null -eq @($t.spans)[0].from)) { continue }') @(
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
Test-MutantW 'prune-removes-open-tickets' 'Remove-HeadPlcOldTickets' '} elseif (@(''DONE'', ''REFUSED'', ''EXPIRED'', ''LOST'', ''DROPPED'') -cnotcontains [string]$t.state) {' '} elseif ($false) {' @(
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
