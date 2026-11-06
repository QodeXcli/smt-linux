# Step S11d (docs/HEAD-BACKEND.md sections 4.2 second half, 4.3, 4.4; docs/SAFETY-RESIDUALS.md, 2026-11-04, step S11d): the head PLC reset's second half,
# Invoke-HeadInitPlc, run against the fake sidecar of scripts/sim/head_plc_sim.ps1 with its ARM MODEL on (armModel) and its INIT MODEL (SET_COUNT, abort, the abort
# hold, COUNT_INVALID), on machine_sim's model clock. Not a safety function.
#
# WARNING: the fake is the AUTHOR'S MODEL of the sidecar and of the PLC behind it (its header says so). A test that passes here shows that the host does what it is
# written to do against that model. It measures nothing about the PLC, a lift, a valve or a nozzle, and no timing in it is a measurement. A SET_COUNT 0 is a person's
# word that the nozzle is at its top: no test here, and nothing in the code, can check that a nozzle is (residual 13). The auto-raise is a commanded count, not a
# measurement (residual 9). The standing residuals of docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel and needs a person, and it is the only stop known
# to reach all three controllers; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking
# (Y1 against Y2) is undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven; residual 8 (a stop accepted by two of three
# controllers) is open. A refusal here stops one sequence and no device. Decisions 15 and 17 are option A, decided; decisions 16, 20 and 22 are not.
# Not verified: Windows PowerShell 5.1 (the code is written to its rules). Nothing here sends to a machine address, writes to a PLC or commands motion.
#
# What it checks:
#   (A) static: the order of the steps in Invoke-HeadInitPlc (the checks before any write, the raise, then the declarations, then the valves, the window closed in
#       a finally), what it does not name (no vendor sender, no journal writer, no sleep), the place of the call in Invoke-HeadInit (after the rx check and the board
#       problem line, before the first vendor frame), and, in the routes, that the homing route stops BEFORE its first gantry move and z-home answers the same code.
#   (B) the sequence by the lines the fake received: nothing to do; the auto-raise (one MOVE_ABS to 0 over the valid nozzles below 0, never axis 4 or 6, waited for
#       before the next line); a cold PLC with and without ticks (one SET_COUNT 0 over the ticked nozzles, never axis 4, 6, 12 or 14); a tick on a nozzle whose
#       count is valid is not used; a count above the top is never raised; a nozzle with a move in flight is not declared.
#   (C) the parked nozzles 5 and 7 (decision 17, option A): undeclared until a look, declared by r8_look or by both ticks, one tick is not enough, the declaration is
#       cleared by a BOOT_COUNT change and by a lost link, and a flag the Reset did not make is not tracked.
#   (D) the Reset route's answers: parsed once, stamped with the request number (another request's answers are not used), z-home carries none.
#   (E) every refusal before a write: head_backend_refused, head_plc_link_down, head_plc_not_armed, head_plc_unresolved_command, head_scale_unset, head_plc_window,
#       each with nothing sent and the window closed.
#   (F) a stop served inside each wait: the sequence ends stopped and no later line is sent.
#   (G) the abort cases (the fake aborts a move when a stop fires): the assisted raise is not offered without plc.abort_run_on_max_mm, is refused inside the abort
#       hold, goes after it as a MOVE_REL of abs(max(S, T)) less the margin and leaves the nozzle undeclared, is never sent to a ticked nozzle; and a ticked aborted
#       nozzle is declared by SET_COUNT once the hold has passed, refused by the sidecar inside it (the ACKED ticket of an aborted move does not hold its axis pending).
#   (H) the valves, the status block of the Reset dialog, the CFG_Z_LIMIT_LO source, the wait bound, the journal row and its writer, and the real Invoke-HeadInit.
#   (I) mutants, each in a child scope: a mutant that survives its probes fails the test.
#   (J) step S14b (docs/HEAD-BACKEND.md section 6.6; docs/SAFETY-RESIDUALS.md, 2026-11-04, step S14b), the vacuum-on-stop policy once the arm sequence exists, pending decision 1
#       (hold or drop) and decision 12 (drop waits for G3 to be the string pass, so it cannot be resolved on this machine; here the policy is set inside the test process, against the
#       fake sidecar, and the committed gate is neither read nor written): under drop the valve step keeps no nozzle open whatever cycle.json head_reset_keeps_held says, so its one
#       VALVE_SET covers all eight and the run's held part is resolved for every nozzle; under hold, with the same run and the same file, the kept nozzles stay open, as before; a write
#       that is refused leaves every belief as it was under both; Get-HeadResetKeptNozzles answers no nozzle under drop and what it answered before under hold, vendor-udp, plc-t13 and
#       refused; the valve_policy object of the status block (readback, mismatch, unread) and the policy name in the result and the journal row. Mutants of each check are in (I).
#
# Run it as the other PowerShell tests run:
#   pwsh -NoProfile -File scripts/test_head_plc_init.ps1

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
$headText = [System.IO.File]::ReadAllText($headPath)
$webText = [System.IO.File]::ReadAllText($webPath)

$ErrorActionPreference = 'Stop'
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
[System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')

# Board addresses that are not on this network (TEST-NET-1) and the ZMC's loopback: nothing is ever contacted, the simulator replaces every sender.
$HeadIp = '192.0.2.2'; $GantryIp = '192.0.2.1'; $ZmcIp = '127.0.0.1'; $controllerConnected = $true
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
. $headPath
. ([scriptblock]::Create((Get-ServerAssignText $srv @('script:gantryMotionVerbPattern'))))
$simDir = Join-Path ([System.IO.Path]::GetTempPath()) ('hpinit-' + [guid]::NewGuid().ToString('N'))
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

# ---- the harness ----
$script:inMutant = $false
$script:caseCache = @{}
$script:caseDefs = @{}
function Get-Case([string]$name) {
    if ((-not $script:inMutant) -and $script:caseCache.ContainsKey($name)) { return $script:caseCache[$name] }
    $v = & $script:caseDefs[$name]
    if (-not $script:inMutant) { $script:caseCache[$name] = $v }
    return $v
}

# A stop served inside a wait (the arm test's seam): the server's Test-StopRequested is replaced by machine_sim's, which serves nothing; this one serves ONE stop, at
# the first call at which the case's predicate holds, by firing the fake's stop leg and answering $true, as the real one does when it has served a stop.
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

# A world under the arm model and the init model, ARMED by the Reset route's own arm sequence (which leaves the Reset window open, as the route does), with the
# machine armed. $plcOpts is Install-HeadPlcSim's; $marginMm sets plc.abort_run_on_max_mm (null on this machine); $beforeArm runs after the install and before the arm.
function New-InitWorld([hashtable]$plcOpts = @{}, $marginMm = $null, [scriptblock]$beforeArm = $null) {
    Remove-HeadPlcSim
    Reset-SimWorld @{}
    $o = @{ armModel = $true }
    foreach ($k in $plcOpts.Keys) { $o[$k] = $plcOpts[$k] }
    Install-HeadPlcSim $o
    $script:headPlcValvePolicy = 'hold'
    $script:HeadPlcCfgWdogMs = 500
    $script:headPlcArmCall = $null
    $script:headPlcInitCall = $null
    $script:stopHook = $null
    $script:stopFired = $false
    if ($null -ne $marginMm) { $script:headPlcCfg | Add-Member -NotePropertyName abort_run_on_max_mm -NotePropertyValue $marginMm -Force }
    if ($null -ne $beforeArm) { & $beforeArm }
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

# A world in which a move of nozzle 2 (axis 1), from a count of -1000 to -3000, was aborted part-way by a stop and the PLC was armed again by the Reset route: nozzle 2's
# count is not valid, ABORTED is set, its ticket is ACKED for good, and the abort hold has about four seconds left (the fake's, on the server's clock).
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

function Set-Ax([int]$nozzle, [long]$count, [bool]$cv = $true) {
    Set-HeadPlcSimCount ($nozzle - 1) $count
    Set-HeadPlcSimCountValid ($nozzle - 1) $cv
}

function New-Call([string]$declared = '', [string]$r8 = '', $req = $null) {
    $rq = $req
    if ($null -eq $rq) { $rq = $script:journalReq }
    return @{ req = $rq; source = 'reset'; declared = $declared; r8_look = $r8 }
}

# One call of the sequence, and everything a check reads about it. The rx is the lines the server sent to the sidecar during it, in order, and the REQs as records.
function Invoke-InitOnce($call = $null) {
    Invoke-SimTicks 4
    $rx0 = @(Get-HeadPlcSimRx).Count
    $rq0 = @(Get-HeadPlcSimReqs).Count
    $t0 = [double][MachineSim]::Now
    $script:stopFired = $false
    $r = Invoke-HeadInitPlc $call
    $rxAll = @(Get-HeadPlcSimRx)
    $rqAll = @(Get-HeadPlcSimReqs)
    $rx = @(); if ($rxAll.Count -gt $rx0) { $rx = @($rxAll[$rx0..($rxAll.Count - 1)]) }
    $rq = @(); if ($rqAll.Count -gt $rq0) { $rq = @($rqAll[$rq0..($rqAll.Count - 1)]) }
    $hp = $script:hpsim
    $hl = $script:headLink
    return @{ r = $r; ok = [bool]$r.ok; code = [string]$r.code; msg = [string]$r.msg; stopped = [bool]$r.stopped; ms = ([double][MachineSim]::Now - $t0)
        rx = $rx; reqs = $rq; resetWin = [bool]$hl.resetWin; fires = @(Get-HeadPlcSimFires); session = @(Get-HeadPlcSimSession)
        undeclared = @($r.undeclared); homed = @($r.homed); raised = @($r.raised); declared = @($r.declared); assisted = @($r.assisted); by_count = @($r.by_count)
        r8 = [bool]$script:headPlcR8Declared; r8Boot = [long]$script:headPlcR8DeclBoot
        headFrames = [long](Get-HeadPlcSimHeadFrames) }
}

function Get-ReqLines($c, [string]$op) {
    $out = @()
    foreach ($l in @($c.rx)) { if ([string]$l -match ('^REQ id=\d+ op=' + $op + '( |$)')) { $out += [string]$l } }
    return $out
}
function Get-ReqCount($c, [string]$op) { return @(Get-ReqLines $c $op).Count }
function Get-AnyReqCount($c) { $n = 0; foreach ($l in @($c.rx)) { if ([string]$l -match '^(REQ|CFG|RESOLVE|ACKRESTART|STOPACK) ') { $n = $n + 1 } }; return $n }
function Get-ReqAxes([string]$line) {
    if ($line -match ' ax=([0-9:]+)') { return @($Matches[1] -split ':' | ForEach-Object { [int]$_ }) }
    return @()
}
function Test-AnyAxisIn($lines, [int[]]$set) {
    foreach ($l in @($lines)) { foreach ($a in (Get-ReqAxes ([string]$l))) { if ($set -contains $a) { return $true } } }
    return $false
}
function Test-TextHas([string]$text, [string]$word) { return ($text.IndexOf($word, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) }
function Test-SameSet($a, $b) {
    $x = @($a | ForEach-Object { [int]$_ } | Sort-Object)
    $y = @($b | ForEach-Object { [int]$_ } | Sort-Object)
    return ((@($x) -join ',') -ceq (@($y) -join ','))
}

# The model of the mutant harness (the arm test's): a mutant of one function, with each of its probes. A probe is @{ name; run } and its run answers $true when the check
# it stands for holds. The unchanged function must hold every probe; the mutant must break each one (a probe that throws under the mutant is counted as broken).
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
        $script:inMutant = $false
        $origHeld = $false
        try { $origHeld = [bool](& $pr.run) } catch { $origHeld = $false }
        if (-not $origHeld) {
            'FAIL  (mutant) ' + $label + ' / ' + $pr.name + ': the probe fails on the unchanged ' + $fnName
            $script:fails = $script:fails + 1
            continue
        }
        $script:inMutant = $true
        $mutHeld = $true
        $threw = ''
        try { $mutHeld = & { . ([scriptblock]::Create($mut)); [bool](& $pr.run) } } catch { $mutHeld = $false; $threw = ' (the probe threw: ' + ($_.Exception.Message -replace '\s+', ' ') + ')' }
        $script:inMutant = $false
        if (-not $mutHeld) { '  ok    (mutant) ' + $label + ' / ' + $pr.name + ' is killed' + $threw; $script:mutKilled = $script:mutKilled + 1 }
        else { 'FAIL  (mutant) ' + $label + ' / ' + $pr.name + ' survives: its check passed on the mutated ' + $fnName; $script:fails = $script:fails + 1 }
    }
}

# ============ (A) static ============
try {
    $fn = Get-FunctionTextAny 'Invoke-HeadInitPlc'
    $iProb = $fn.IndexOf('Get-HeadPlcProblem')
    $iRaise = $fn.IndexOf('Submit-HeadPlcArmOp $plan2.op')
    $iSet = $fn.IndexOf("op = 'SET_COUNT'")
    $iValve = $fn.IndexOf("op = 'VALVE_SET'")
    $iFin = $fn.IndexOf('finally {')
    Check (($iProb -gt 0) -and ($iProb -lt $iRaise) -and ($iRaise -lt $iSet) -and ($iSet -lt $iValve) -and ($iValve -lt $iFin)) '(A) Invoke-HeadInitPlc: the checks, then the auto-raise, then SET_COUNT, then the valve write, then the finally'
    Check (($iFin -gt 0) -and ($fn.IndexOf('Set-HeadPlcResetWindow $false', $iFin) -gt $iFin)) '(A) ... the Reset window is closed in the finally (on every path)'
    $iAss = $fn.IndexOf('Submit-HeadPlcArmOp $plan3.op')
    Check (($iAss -gt $iRaise) -and ($iAss -lt $iSet)) '(A) ... the assisted raise, when offered, is after the auto-raise and before SET_COUNT'
    Check ($fn -notmatch '(?i)Send-Head-Udp|Send-Gantry-Udp|Zmc-Exec|Invoke-WebRequest|System\.Net\.|Net\.Sockets|Start-Process|\bping\b') '(A) ... it names no vendor sender, no ZMC call and no network or process API'
    Check ($fn -notmatch 'Write-Journal') '(A) ... it names no journal writer (the server writes head.reset_declared from the row)'
    Check ($fn -notmatch '\?\.|\?\?') '(A) ... it uses no null-conditional or null-coalescing operator (not in Windows PowerShell 5.1)'
    Check (([regex]::Matches($fn, '(?i)Start-Sleep')).Count -eq 0) '(A) ... it has no sleep of its own: every wait is Wait-HeadPlcArm''s, on the server''s clock'
    Check (($fn -match 'op = ''SET_COUNT''; axes = \$axes4') -and ($fn.IndexOf('$toSet') -gt 0)) '(A) ... SET_COUNT is built from the ticked set only'
    $ansT = Get-FunctionTextAny 'Get-HeadPlcInitAnswers'
    Check ($ansT.IndexOf('Test-HeadPlcNozzleParked') -gt 0) '(A) Get-HeadPlcInitAnswers leaves the parked nozzles out of the declared set'

    $init = Get-FunctionTextAny 'Invoke-HeadInit'
    $iBoard = $init.IndexOf('Get-HeadBoardProblem')
    $iPlc = $init.IndexOf('Invoke-HeadInitPlc')
    $iVend = $init.IndexOf('Send-Head-Udp')
    Check (($iBoard -gt 0) -and ($iPlc -gt $iBoard) -and ($iVend -gt $iPlc)) '(A) Invoke-HeadInit: the head PLC branch is after the rx check and the board problem line and before the first vendor frame'
    $iNullCall = $init.IndexOf('$script:headPlcInitCall = $null', $iPlc)
    $iWrite = $init.IndexOf('Write-JournalHeadResetDeclared', $iPlc)
    Check (($iNullCall -gt $iPlc) -and ($iWrite -gt $iNullCall) -and ($iVend -gt $iWrite)) '(A) ... the route''s answers are dropped after the one use, and the journal row is written, before the vendor path'

    $hiHome = $webText.IndexOf('if ($urlPath -eq "/api/datum/home") {')
    $iStop = $webText.IndexOf('Get-HeadPlcInitStop $hi "Reset stopped before the gantry moved: "', $hiHome)
    $iHomeCall = $webText.IndexOf('Invoke-GantryHome @(', $hiHome)
    $iUnbound = $webText.IndexOf('board_reports_unbound', $hiHome)
    $iHead = $webText.IndexOf('Invoke-HeadInit', $hiHome)
    Check (($hiHome -gt 0) -and ($iHead -gt $hiHome) -and ($iStop -gt $iHead) -and ($iHomeCall -gt $iStop)) '(A) the homing route: Invoke-HeadInit, then the nozzle_not_declared stop, then the first gantry move (Invoke-GantryHome)'
    Check (($iUnbound -gt $hiHome) -and ($iUnbound -lt $iHead)) '(A) ... the 6666 refusals stay before the head reset'
    $iNoMove = $webText.IndexOf('Send-Refusal ([string]$hiStop.text) ([string]$hiStop.code)', $iStop)
    $iHomeAct = $webText.IndexOf('$machineState.homing_active = $false', $iStop)
    Check (($iNoMove -gt $iStop) -and ($iHomeAct -gt $iStop) -and ($iHomeAct -lt $iNoMove) -and ($iNoMove -lt $iHomeCall)) '(A) ... the stop clears homing_active, answers with the sequence''s own code and text, and continues (no gantry move follows)'
    $zh = $webText.IndexOf('if ($urlPath -eq "/api/head/z-home") {')
    $iZNull = $webText.IndexOf('$script:headPlcInitCall = $null', $zh)
    $iZInit = $webText.IndexOf('Invoke-HeadInit 30', $zh)
    $iZStop = $webText.IndexOf('Get-HeadPlcInitStop $hi "Head reset stopped: "', $zh)
    Check (($zh -gt 0) -and ($iZNull -gt $zh) -and ($iZInit -gt $iZNull) -and ($iZStop -gt $iZInit)) '(A) the z-home route: it carries no tick (the answers are cleared before the call) and answers a nozzle left undeclared with the same stop'
    $rr = $webText.IndexOf('if ($urlPath -eq "/api/datum/reset") {')
    $iCallSet = $webText.IndexOf('$script:headPlcInitCall = @{ req = $script:journalReq; source = ''reset''', $rr)
    $iToHome = $webText.IndexOf('$urlPath = "/api/datum/home"', $rr)
    Check (($rr -gt 0) -and ($iCallSet -gt $rr) -and ($iCallSet -lt $iToHome)) '(A) the Reset route stamps its answers with the request number and hands them over just before it falls through to the homing route'
    Check ($webText.IndexOf('QueryString["declared"]', $iCallSet) -gt 0 -and $webText.IndexOf('QueryString["r8_look"]', $iCallSet) -gt 0) '(A) ... the answers are the query parameters declared and r8_look'
    $iEnd = $webText.IndexOf('Close-HeadPlcResetWindowIfOpen')
    $iTick = $webText.IndexOf('# The tick: after every request taken in this pass.')
    Check (($iEnd -gt 0) -and ($iTick -gt $iEnd)) '(A) the request loop closes the Reset window after its batch, before the tick (the pass-level backstop)'
} catch {
    'FAIL  (A) the static checks threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (B) the sequence ============
$script:caseDefs['all_homed'] = { New-InitWorld; return (Invoke-InitOnce (New-Call)) }
try {
    $c = Get-Case 'all_homed'
    Check ($c.ok -and ($c.code -ceq '')) ('(B) nothing to raise or declare: the sequence is ok (' + $c.msg + ')')
    Check ((Get-ReqCount $c 'MOVE_ABS') -eq 0 -and (Get-ReqCount $c 'MOVE_REL') -eq 0 -and (Get-ReqCount $c 'SET_COUNT') -eq 0) '(B) ... no move and no SET_COUNT is sent'
    Check ((Get-ReqCount $c 'VALVE_SET') -eq 1 -and (@(Get-ReqLines $c 'VALVE_SET')[0] -match 'mask=255 value=0$')) '(B) ... one VALVE_SET closes the vacuum of the eight nozzles'
    Check (Test-SameSet $c.homed @(1, 2, 3, 4, 6, 8)) ('(B) ... homed is the six non-parked nozzles at 0 with a valid count (' + (@($c.homed) -join ',') + ')')
    Check (@($c.undeclared).Count -eq 0) '(B) ... nothing is undeclared (the parked pair was declared when the world was made)'
    Check ((-not $c.resetWin) -and ([string]$c.rx[$c.rx.Count - 1] -match '^LEASE .* resetwin=0 ')) '(B) ... the Reset window is closed, and the last line is the LEASE that says so'
    Check ($c.headFrames -eq 0) '(B) ... the vendor head board was sent nothing'
    Check ($null -eq $c.r.journal) '(B) ... nothing was declared or raised, so there is no head.reset_declared row'
    Check ($null -eq (Get-HeadPlcInitStop $c.r 'Reset stopped before the gantry moved: ')) '(B) ... the route may go on (Get-HeadPlcInitStop answers nothing)'
    Check (($script:machineState.z_unhomed.Count -eq 0) -and [bool]$script:machineState.z_homed) '(B) ... the server believes no nozzle is unhomed'
} catch {
    'FAIL  (B1) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

$script:caseDefs['raise'] = {
    New-InitWorld
    Set-Ax 1 -500; Set-Ax 4 -300; Set-Ax 6 -1200; Set-Ax 5 -400
    $c = Invoke-InitOnce (New-Call)
    $c.counts = @(); for ($a = 0; $a -lt 8; $a++) { $c.counts += (Get-HeadPlcSimCount $a) }
    $mv = $null; foreach ($q in $c.reqs) { if ([string]$q.op -ceq 'MOVE_ABS') { $mv = $q } }
    $vs = $null; foreach ($q in $c.reqs) { if ([string]$q.op -ceq 'VALVE_SET') { $vs = $q } }
    $c.moveEnd = $null; if ($null -ne $mv) { $c.moveEnd = Get-HeadPlcSimMoveEnd ([long]$mv.id) }
    $c.valveAt = $null; if ($null -ne $vs) { $c.valveAt = [double]$vs.at }
    return $c
}
try {
    $c = Get-Case 'raise'
    $mvl = @(Get-ReqLines $c 'MOVE_ABS')
    Check ($c.ok -and ($mvl.Count -eq 1) -and ($mvl[0] -match ' ax=0:3:5 tgt=0:0:0 spd=1000:1000:1000 acc=20000:20000:20000 want=Z$')) ('(B) the auto-raise is one MOVE_ABS to 0 over the valid nozzles below 0 (1, 4, 6), at plc.motion speed and acceleration: ' + ($mvl -join ' | '))
    Check (-not (Test-AnyAxisIn $c.rx.Where({ $_ -match '^REQ ' }) @(4, 6))) '(B) ... nozzle 5, parked, was below 0 and nothing was sent to axis 4 or 6'
    Check (Test-SameSet $c.raised @(1, 4, 6)) ('(B) ... raised names nozzles 1, 4 and 6 (' + (@($c.raised) -join ',') + ')')
    Check (($c.counts[0] -eq 0) -and ($c.counts[3] -eq 0) -and ($c.counts[5] -eq 0)) ('(B) ... the fake''s counts of axes 0, 3 and 5 read 0 afterwards (' + ($c.counts -join ',') + ')')
    Check (($null -ne $c.moveEnd) -and ($null -ne $c.valveAt) -and ($c.valveAt -ge [double]$c.moveEnd)) ('(B) ... the next write waited for the move to be DONE: the move ended at ' + $c.moveEnd + ' and the valve write was received at ' + $c.valveAt)
    Check (Test-SameSet $c.homed @(1, 2, 3, 4, 6, 8)) '(B) ... the three raised nozzles are homed with the rest'
    Check (($null -ne $c.r.journal) -and (Test-SameSet $c.r.journal.data.raised @(1, 4, 6))) '(B) ... the row of head.reset_declared records the raise'
    Check ($c.ms -lt 4000.0) ('(B) ... the sequence took ' + $c.ms + ' model ms (the author''s delays, not a measurement)')
} catch {
    'FAIL  (B2) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

$script:caseDefs['cold_partial'] = {
    New-InitWorld @{ cvClear = $true }
    $c = Invoke-InitOnce (New-Call '2:3')
    $c.zUnhomed = @($script:machineState.z_unhomed)
    $c.zHeight2 = $script:machineState.z_heights['z_2']
    $c.zHomed = [bool]$script:machineState.z_homed
    return $c
}
$script:caseDefs['cold_unticked'] = { New-InitWorld @{ cvClear = $true }; return (Invoke-InitOnce (New-Call)) }
$script:caseDefs['cold_all'] = {
    New-InitWorld @{ cvClear = $true; r8Declared = $false }
    $c = Invoke-InitOnce (New-Call '1:2:3:4:5:6:7:8')
    $c.cv = @(); for ($a = 0; $a -lt 8; $a++) { $c.cv += (Get-HeadPlcSimCountValid $a) }
    return $c
}
try {
    $c = Get-Case 'cold_partial'
    $sc = @(Get-ReqLines $c 'SET_COUNT')
    Check ($c.ok -and ($sc.Count -eq 1) -and ($sc[0] -match '^REQ id=\d+ op=SET_COUNT ax=1:2 val=0$')) ('(B) a cold PLC with nozzles 2 and 3 ticked: one SET_COUNT 0 over axes 1 and 2: ' + ($sc -join ' | '))
    Check ((Get-ReqCount $c 'MOVE_ABS') -eq 0) '(B) ... no move is sent for a nozzle whose count is not valid (it cannot be raised to a count)'
    Check (Test-SameSet $c.declared @(2, 3)) ('(B) ... declared is 2 and 3, confirmed by the status (' + (@($c.declared) -join ',') + ')')
    Check (Test-SameSet $c.undeclared @(1, 4, 6, 8)) ('(B) ... nozzles 1, 4, 6 and 8 stay undeclared (' + (@($c.undeclared) -join ',') + ')')
    $stp = Get-HeadPlcInitStop $c.r 'Reset stopped before the gantry moved: '
    Check (($null -ne $stp) -and ($stp.code -ceq 'nozzle_not_declared')) '(B) ... the route stops with nozzle_not_declared'
    Check (($stp.text.StartsWith('Reset stopped before the gantry moved: ')) -and (Test-TextHas $stp.text 'nozzles 1, 4, 6, 8') -and (Test-TextHas $stp.text 'tick "I have looked"') -and (Test-TextHas $stp.text 'Nothing moved on the gantry')) ('(B) ... its text names each nozzle, what clears it, and that nothing moved: ' + $stp.text)
    Check (($null -ne $c.r.journal) -and (Test-SameSet $c.r.journal.data.declared @(2, 3)) -and ([string]$c.r.journal.data.via -ceq 'reset')) '(B) ... the row of head.reset_declared names the nozzles declared and the Reset route'
    Check ((@($c.r.journal.data.by) -join '') -match 'operator tick') '(B) ... the row says the declaration was the operator''s tick, and names no person'
    Check ((Test-SameSet $c.zUnhomed @(1, 4, 6, 8)) -and ($c.zHeight2 -eq 0) -and $c.zHomed) '(B) ... the server believes nozzles 2 and 3 at the top and nozzles 1, 4, 6 and 8 unhomed (a host belief, not a measurement)'

    $u = Get-Case 'cold_unticked'
    Check ($u.ok -and (Get-ReqCount $u 'SET_COUNT') -eq 0 -and (Get-ReqCount $u 'MOVE_ABS') -eq 0) '(B) a cold PLC, nothing ticked: no SET_COUNT and no move is sent'
    Check (Test-SameSet $u.undeclared @(1, 2, 3, 4, 6, 8)) ('(B) ... every non-parked nozzle is undeclared (' + (@($u.undeclared) -join ',') + ')')
    $su = Get-HeadPlcInitStop $u.r 'Head reset stopped: '
    Check (($su.code -ceq 'nozzle_not_declared') -and ($su.text.StartsWith('Head reset stopped: ')) -and (Test-TextHas $su.text 'COUNT_VALID clear')) '(B) ... the z-home lead is used and the reason of each is given'
    Check ($null -eq $u.r.journal) '(B) ... nothing was declared, so no row is written'

    $a = Get-Case 'cold_all'
    $sca = @(Get-ReqLines $a 'SET_COUNT')
    Check ($a.ok -and ($sca.Count -eq 1) -and ($sca[0] -match ' ax=0:1:2:3:5:7 val=0$')) ('(B) every nozzle ticked: one SET_COUNT over axes 0 to 3, 5 and 7, never 4 or 6: ' + ($sca -join ' | '))
    Check (Test-SameSet $a.declared @(1, 2, 3, 4, 6, 8)) ('(B) ... declared is the six non-parked nozzles, confirmed by the status (' + (@($a.declared) -join ',') + ')')
    Check (@($a.undeclared).Count -eq 0) '(B) ... nothing is undeclared once all eight are ticked (ticking 5 and 7 is the parked look)'
    Check ($a.r8 -and ($a.r8Boot -eq 1)) ('(B) ... the parked declaration is made under BOOT_COUNT 1 (' + $a.r8Boot + ')')
    Check (($a.cv[4] -ceq $false) -and ($a.cv[6] -ceq $false) -and $a.cv[0] -and $a.cv[7]) '(B) ... axes 4 and 6 have no valid count (SET_COUNT never reached them)'
} catch {
    'FAIL  (B3) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

$script:caseDefs['tick_valid'] = {
    New-InitWorld
    Set-Ax 2 -300; Set-Ax 3 50
    return (Invoke-InitOnce (New-Call '2:3'))
}
$script:caseDefs['busy'] = {
    New-InitWorld @{ cvClear = $true }
    Invoke-SimTicks 4
    $sub = Submit-HeadPlcOp @{ op = 'MOVE_REL'; axes = @(3); targets = @(3000); speeds = @(1000); accels = @(20000); deltas = @(3000) }
    if (-not [bool]$sub.ok) { throw ('the long upward move was not accepted: ' + [string]$sub.code + ' ' + [string]$sub.why) }
    Invoke-SimTicks 8
    return (Invoke-InitOnce (New-Call '4'))
}
try {
    $c = Get-Case 'tick_valid'
    Check ($c.ok -and (Get-ReqCount $c 'SET_COUNT') -eq 0) '(B) a tick on a nozzle whose count is valid sends no SET_COUNT (the PLC count decides)'
    Check ((@(Get-ReqLines $c 'MOVE_ABS')[0]) -match ' ax=1 tgt=0 ') '(B) ... nozzle 2, below 0, was raised by count, and nozzle 3, above 0, was not raised'
    Check (Test-SameSet $c.by_count @(2, 3)) ('(B) ... by_count names 2 and 3 (' + (@($c.by_count) -join ',') + ')')
    Check ((Test-SameSet $c.undeclared @(3)) -and ($c.r.reasons['3'] -match 'above the top')) ('(B) ... nozzle 3 stays undeclared with the reason that its count is above the top (' + $c.r.reasons['3'] + ')')
    Check ($c.msg -match 'was not used: its count is valid') '(B) ... the message says the tick was not used'
    Check (($null -ne $c.r.journal) -and (Test-SameSet $c.r.journal.data.by_count @(2, 3))) '(B) ... the row records the ticks the PLC count overruled'

    $b = Get-Case 'busy'
    Check ($b.ok -and (Get-ReqCount $b 'SET_COUNT') -eq 0) '(B) a nozzle with a move in flight (an upward move on an invalid count) is not declared: no SET_COUNT is sent for its tick'
    Check (@($b.undeclared) -contains 4 -and ($b.r.reasons['4'] -match 'in flight')) ('(B) ... it is undeclared with the reason that a move is in flight (' + $b.r.reasons['4'] + ')')
    Check ($b.msg -match 'a tick on nozzle 4 was not sent') '(B) ... and the message says the tick was not sent'
} catch {
    'FAIL  (B4) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (C) the parked nozzles 5 and 7 ============
$script:caseDefs['r8_none'] = { New-InitWorld @{ r8Declared = $false }; return (Invoke-InitOnce (New-Call)) }
$script:caseDefs['r8_look'] = { New-InitWorld @{ r8Declared = $false }; return (Invoke-InitOnce (New-Call '' '1')) }
$script:caseDefs['r8_one'] = { New-InitWorld @{ r8Declared = $false }; return (Invoke-InitOnce (New-Call '5')) }
$script:caseDefs['r8_both'] = { New-InitWorld @{ r8Declared = $false }; return (Invoke-InitOnce (New-Call '5:7')) }
try {
    $n = Get-Case 'r8_none'
    Check ($n.ok -and (Test-SameSet $n.undeclared @(5, 7))) ('(C) the parked pair, not looked at: nozzles 5 and 7 are undeclared (' + (@($n.undeclared) -join ',') + ')')
    Check ($n.r.reasons['5'] -match 'person must look') '(C) ... with the reason that a person must look and tick the parked pair'
    Check ((-not $n.r8) -and (Get-ReqCount $n 'SET_COUNT') -eq 0 -and -not (Test-AnyAxisIn (Get-ReqLines $n 'VALVE_SET') @(4, 6))) '(C) ... nothing was sent for axes 4 and 6 and the flag stays clear'
    $sn = Get-HeadPlcInitStop $n.r 'Reset stopped before the gantry moved: '
    Check (($sn.code -ceq 'nozzle_not_declared') -and (Test-TextHas $sn.text 'nozzles 5, 7')) '(C) ... the route stops with nozzle_not_declared, naming 5 and 7'
    $l = Get-Case 'r8_look'
    Check ($l.ok -and (@($l.undeclared).Count -eq 0) -and $l.r8 -and ($l.r8Boot -eq 1)) '(C) r8_look declares the parked pair under the PLC''s BOOT_COUNT (1)'
    Check (($null -ne $l.r.journal) -and [bool]$l.r.journal.data.r8_parked) '(C) ... the row records the parked declaration'
    Check ((Get-ReqCount $l 'SET_COUNT') -eq 0 -and (Get-ReqCount $l 'MOVE_ABS') -eq 0 -and (Get-ReqCount $l 'MOVE_REL') -eq 0) '(C) ... and sends the PLC no SET_COUNT and no move (a declaration is host-side)'
    $o = Get-Case 'r8_one'
    Check ((Test-SameSet $o.undeclared @(5, 7)) -and (-not $o.r8)) '(C) one tick (nozzle 5 alone) does not declare the pair'
    $b = Get-Case 'r8_both'
    Check ((@($b.undeclared).Count -eq 0) -and $b.r8) '(C) both ticks (5 and 7) declare the pair'

    # The clearing (section 3.4): a BOOT_COUNT that is not the one it was declared under, and a lost link. A flag the Reset did not make is not tracked.
    $script:headPlcR8Declared = $true; $script:headPlcR8DeclBoot = [long]1
    $hlk = @{ lost = $false; linkUp = $true; st = @{ fields = @{ boot = '1' } } }
    $r1 = Update-HeadPlcR8Declared $hlk
    Check ((-not $r1) -and $script:headPlcR8Declared) '(C) Update-HeadPlcR8Declared: the same BOOT_COUNT keeps the declaration'
    $hlk.st.fields.boot = '2'
    $r2 = Update-HeadPlcR8Declared $hlk
    Check ($r2 -and (-not $script:headPlcR8Declared) -and ($script:headPlcR8DeclBoot -eq -1)) '(C) ... a BOOT_COUNT change clears it'
    $script:headPlcR8Declared = $true; $script:headPlcR8DeclBoot = [long]1
    $r3 = Update-HeadPlcR8Declared @{ lost = $true; linkUp = $true; st = @{ fields = @{ boot = '1' } } }
    Check ($r3 -and (-not $script:headPlcR8Declared)) '(C) ... a lost link clears it'
    $script:headPlcR8Declared = $true; $script:headPlcR8DeclBoot = [long]1
    $r4 = Update-HeadPlcR8Declared @{ lost = $false; linkUp = $false; st = @{ fields = @{ boot = '1' } } }
    Check ($r4 -and (-not $script:headPlcR8Declared)) '(C) ... a link that is not up clears it'
    $script:headPlcR8Declared = $true; $script:headPlcR8DeclBoot = [long]1
    $r5 = Update-HeadPlcR8Declared $null
    Check ($r5 -and (-not $script:headPlcR8Declared)) '(C) ... no link at all clears it'
    $script:headPlcR8Declared = $true; $script:headPlcR8DeclBoot = [long]-1
    $r6 = Update-HeadPlcR8Declared @{ lost = $true; linkUp = $false; st = @{ fields = @{ boot = '9' } } }
    Check ((-not $r6) -and $script:headPlcR8Declared) '(C) ... a flag the Reset did not make (no recorded BOOT_COUNT) is not tracked or cleared here'
    $script:headPlcR8Declared = $false; $script:headPlcR8DeclBoot = [long]-1

    # Through the link: a PLC restart seen in ST takes r8ok=1 off the next LEASE.
    New-InitWorld @{ r8Declared = $false }
    $cl = Invoke-InitOnce (New-Call '' '1')
    Invoke-SimTicks 6
    $lastBefore = ''
    foreach ($ln in @(Get-HeadPlcSimRx)) { if ([string]$ln -match '^LEASE ') { $lastBefore = [string]$ln } }
    Set-HeadPlcSimBoot 2
    Invoke-SimTicks 12
    $lastAfter = ''
    foreach ($ln in @(Get-HeadPlcSimRx)) { if ([string]$ln -match '^LEASE ') { $lastAfter = [string]$ln } }
    Check (($lastBefore -match ' r8ok=1') -and ($lastAfter -match ' r8ok=0') -and (-not $script:headPlcR8Declared)) ('(C) through the link: after a BOOT_COUNT change the next LEASE carries r8ok=0 (before: ' + $lastBefore + '; after: ' + $lastAfter + ')')
} catch {
    'FAIL  (C) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (D) the Reset route's answers ============
try {
    $req = 'req-7'
    $a1 = Get-HeadPlcInitAnswers @{ req = $req; source = 'reset'; declared = '2:3'; r8_look = '1' } $req
    Check ($a1.stamped -and ($a1.source -ceq 'reset') -and (Test-SameSet $a1.declared @(2, 3)) -and $a1.r8_look) '(D) a stamped call is used: source, declared and the parked look'
    $a2 = Get-HeadPlcInitAnswers @{ req = 'req-6'; source = 'reset'; declared = '2:3'; r8_look = '1' } $req
    Check ((-not $a2.stamped) -and ($a2.source -ceq 'z-home') -and (@($a2.declared).Count -eq 0) -and (-not $a2.r8_look)) '(D) ... a call stamped for another request is not used (nothing ticked, nothing looked at)'
    $a3 = Get-HeadPlcInitAnswers $null $req
    Check ((-not $a3.stamped) -and ($a3.source -ceq 'z-home') -and (@($a3.declared).Count -eq 0)) '(D) ... no call is "nothing ticked, nothing confirmed", the z-home route''s case'
    $a4 = Get-HeadPlcInitAnswers @{ source = 'reset'; declared = '2' } $req
    Check ((-not $a4.stamped) -and (@($a4.declared).Count -eq 0)) '(D) ... a call with no stamp at all is not used'
    $a5 = Get-HeadPlcInitAnswers @{ req = $req; source = 'reset'; declared = '5:7:2:2:9:0:abc:12:3x:,4' } $req
    Check ((Test-SameSet $a5.declared @(2, 4)) -and $a5.r8_look -and (@($a5.ignored).Count -ge 4)) ('(D) the digits are parsed once each: 5 and 7 are not in declared, a repeat counts once, 9, 0, 12 and text are ignored and listed (declared ' + (@($a5.declared) -join ',') + ', ignored ' + (@($a5.ignored) -join ',') + ')')
    $a6 = Get-HeadPlcInitAnswers @{ req = $req; source = 'reset'; declared = @(1, 2); r8_look = '0' } $req
    Check ((Test-SameSet $a6.declared @(1, 2)) -and (-not $a6.r8_look)) '(D) ... an array of numbers is read too, and r8_look=0 is no look'
    $a7 = Get-HeadPlcInitAnswers @{ req = $req; source = 'reset'; declared = ''; r8_look = $true } $req
    Check ($a7.r8_look) '(D) ... a boolean true is a look'
    $a8 = Get-HeadPlcInitAnswers @{ req = $req; source = 'reset'; declared = ''; r8_look = 'yes' } $req
    Check (-not $a8.r8_look) '(D) ... any other word is not'
    New-InitWorld @{ cvClear = $true; r8Declared = $false }
    $z = Invoke-InitOnce $null
    Check ($z.ok -and ([string]$z.r.source -ceq 'z-home') -and (Get-ReqCount $z 'SET_COUNT') -eq 0 -and (Test-SameSet $z.undeclared @(1, 2, 3, 4, 5, 6, 7, 8))) '(D) the sequence with no call (z-home): nothing is declared, every cold nozzle is undeclared'
    $st = Invoke-InitOnce (New-Call '2' '1' 'another-request')
    Check ((Get-ReqCount $st 'SET_COUNT') -eq 0 -and (-not $script:headPlcR8Declared)) '(D) the sequence with answers stamped for another request: they are not used'
} catch {
    'FAIL  (D) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (E) refusals before a write ============
$script:caseDefs['refusals'] = {
    New-InitWorld @{ cvClear = $true }
    $out = @{}
    $origCfg = $script:headPlcCfg
    $goodJson = '{"host":"127.0.0.1","port":1502,"z_pulses_per_mm":100,"r_pulses_per_deg":100,"z_unknown_raise_max_mm":2,"gantry_settle_ms":150,"motion":{"z_speed":1000,"z_accel":20000,"r_speed":5900,"r_accel":118000}}'
    $call = New-Call '2:3' '1'
    Set-HeadPlcResetWindow $true; $script:headBackend = 'vendor-udp'; $out.backend = Invoke-InitOnce $call; $script:headBackend = 'plc-sim'
    Set-HeadPlcResetWindow $true; $script:headPlcCfg = ConvertFrom-Json -InputObject ($goodJson.Replace('"z_pulses_per_mm":100,', '')); $out.scale = Invoke-InitOnce $call; $script:headPlcCfg = $origCfg
    Set-HeadPlcResetWindow $true; $script:headPlcCfg = ConvertFrom-Json -InputObject ($goodJson.Replace('"z_speed":1000,', '')); $out.motion = Invoke-InitOnce $call; $script:headPlcCfg = $origCfg
    Set-HeadPlcResetWindow $true; $script:hpsim.state = 'IDLE'; $script:hpsim.cause = 'NONE'; Invoke-SimTicks 4; $out.notArmed = Invoke-InitOnce $call; $script:hpsim.state = 'ARMED'; Invoke-SimTicks 4
    Set-HeadPlcResetWindow $true; Set-HeadPlcSimUnresolvedSilently; $script:headLink.unresolvedRefused = $true; $out.unresolved = Invoke-InitOnce $call; $script:headLink.unresolvedRefused = $false; $script:hpsim.inflight = $null
    Set-HeadPlcResetWindow $true; Set-HeadPlcSimSilent $true; Invoke-SimTicks 12; $out.linkDown = Invoke-InitOnce $call
    return $out
}
try {
    $e = Get-Case 'refusals'
    foreach ($k in @(@('backend', 'head_backend_refused'), @('scale', 'head_scale_unset'), @('motion', 'head_plc_window'), @('notArmed', 'head_plc_not_armed'), @('unresolved', 'head_plc_unresolved_command'), @('linkDown', 'head_plc_link_down'))) {
        $x = $e[$k[0]]
        Check ((-not $x.ok) -and ($x.code -ceq $k[1])) ('(E) ' + $k[0] + ': refused with ' + $k[1] + ' (got ' + $x.code + ': ' + $x.msg + ')')
        Check ((Get-AnyReqCount $x) -eq 0) ('(E) ... ' + $k[0] + ': nothing was sent to the sidecar')
        if ($k[0] -cne 'backend') { Check (-not $x.resetWin) ('(E) ... ' + $k[0] + ': the Reset window is closed') }
        $sx = Get-HeadPlcInitStop $x.r 'Reset stopped before the gantry moved: '
        Check (($null -ne $sx) -and ($sx.code -ceq $k[1]) -and $sx.text.StartsWith('Reset stopped before the gantry moved: ') -and (Test-TextHas $sx.text 'NOT done')) ('(E) ... ' + $k[0] + ': the route stops with the sequence''s own code and text')
        Check ($null -eq $x.r.journal) ('(E) ... ' + $k[0] + ': nothing was declared, so no row is written')
    }
    Check (Test-SameSet $e.notArmed.undeclared @(1, 2, 3, 4, 6, 8)) '(E) a refusal names every nozzle as undeclared (the sequence read nothing it could use)'
    Check ($e.notArmed.msg -match 'Nothing was sent') '(E) ... and says that nothing was sent'
} catch {
    'FAIL  (E) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (F) a stop served inside each wait ============
$script:caseDefs['stop_raise'] = {
    New-InitWorld @{ cvClear = $false }
    Set-Ax 1 -800
    Invoke-SimTicks 4
    $script:stopHook = { Test-TicketIs 'MOVE_ABS' 'ACKED' }
    $c = Invoke-InitOnce (New-Call '2')
    $script:stopHook = $null
    return $c
}
$script:caseDefs['stop_setcount'] = {
    New-InitWorld @{ cvClear = $true }
    $script:stopHook = { Test-TicketIs 'SET_COUNT' }
    $c = Invoke-InitOnce (New-Call '2:3')
    $script:stopHook = $null
    return $c
}
$script:caseDefs['stop_valve'] = {
    New-InitWorld
    $script:stopHook = { Test-TicketIs 'VALVE_SET' }
    $c = Invoke-InitOnce (New-Call)
    $script:stopHook = $null
    return $c
}
try {
    $s1 = Get-Case 'stop_raise'
    Check ((-not $s1.ok) -and $s1.stopped -and ($s1.fires.Count -eq 1) -and ($s1.msg -match 'Stopped by the operator')) ('(F) a stop served in the auto-raise wait ends the sequence as stopped (' + $s1.msg + ')')
    Check (((Get-ReqCount $s1 'SET_COUNT') -eq 0) -and ((Get-ReqCount $s1 'VALVE_SET') -eq 0)) '(F) ... no later line is sent (no SET_COUNT, no VALVE_SET)'
    Check (-not $s1.resetWin) '(F) ... the Reset window is closed'
    $s2 = Get-Case 'stop_setcount'
    Check ((-not $s2.ok) -and $s2.stopped -and ($s2.fires.Count -eq 1) -and ((Get-ReqCount $s2 'VALVE_SET') -eq 0)) '(F) a stop served in the SET_COUNT wait ends it as stopped and no valve write follows'
    Check ((-not $s2.resetWin) -and ($null -ne $s2.r.journal) -and (Test-SameSet $s2.r.journal.data.asked @(2, 3)) -and [bool]$s2.r.journal.data.stopped) '(F) ... the row of head.reset_declared still records the SET_COUNT that was asked for (the PLC may hold the operator''s word)'
    $s3 = Get-Case 'stop_valve'
    Check ((-not $s3.ok) -and $s3.stopped -and ($s3.fires.Count -eq 1) -and (-not $s3.resetWin)) '(F) a stop served in the valve wait ends it as stopped, with the window closed'
    $hs = Get-HeadPlcInitStop $s1.r 'Reset stopped before the gantry moved: '
    Check (($null -ne $hs) -and ($hs.text -match 'Stopped by the operator')) '(F) ... and the route stops on it (no gantry move after a stop)'
} catch {
    'FAIL  (F) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (G) the abort cases ============
$script:caseDefs['ab_hold'] = { New-AbortedWorld 2; $c = Invoke-InitOnce (New-Call '' '1'); $c.holdLeft = $null; return $c }
$script:caseDefs['ab_after'] = {
    New-AbortedWorld 2
    Invoke-SimTicks 100
    $c = Invoke-InitOnce (New-Call '' '1')
    $c.count1 = Get-HeadPlcSimCount 1
    $c.cv1 = Get-HeadPlcSimCountValid 1
    $c.abortCount = [long]$script:abortCount
    return $c
}
$script:caseDefs['ab_nomargin'] = { New-AbortedWorld $null; Invoke-SimTicks 100; return (Invoke-InitOnce (New-Call '' '1')) }
$script:caseDefs['ab_tick_hold'] = { New-AbortedWorld 2; return (Invoke-InitOnce (New-Call '2' '1')) }
$script:caseDefs['ab_tick_after'] = {
    New-AbortedWorld 2
    Invoke-SimTicks 100
    $c = Invoke-InitOnce (New-Call '2' '1')
    $c.count1 = Get-HeadPlcSimCount 1
    $c.cv1 = Get-HeadPlcSimCountValid 1
    $c.ab1 = Get-HeadPlcSimAborted 1
    return $c
}
try {
    $h = Get-Case 'ab_hold'
    Check ($h.ok -and ((Get-ReqCount $h 'MOVE_REL') -eq 0)) '(G) inside the abort hold the assisted raise is refused by the host: no MOVE_REL is sent'
    Check ($h.msg -match 'assisted raise of nozzle 2 was refused: the abort hold has \d+ ms left') ('(G) ... and the message says the hold has time left: ' + $h.msg)
    Check ((Test-SameSet $h.undeclared @(2)) -and (@($h.assisted).Count -eq 0)) '(G) ... nozzle 2 stays undeclared and nothing is believed raised'
    $a = Get-Case 'ab_after'
    $rel = @(Get-ReqLines $a 'MOVE_REL')
    Check ($a.ok -and ($rel.Count -eq 1) -and ($rel[0] -match ' ax=1 tgt=800 spd=1000 acc=20000 want=Z$')) ('(G) after the hold, with plc.abort_run_on_max_mm = 2 mm (200 counts), the assisted raise is a MOVE_REL of abs(max(S, T)) - margin = 1000 - 200 counts upward: ' + ($rel -join ' | '))
    Check (Test-SameSet $a.assisted @(2)) '(G) ... assisted names nozzle 2'
    Check (($a.abortCount -lt -1000) -and ($a.abortCount -gt -3000) -and ($a.count1 -eq ($a.abortCount + 800)) -and (-not $a.cv1)) ('(G) ... the fake''s count rose by 800 from where the abort left it (' + $a.abortCount + ') and COUNT_VALID is still clear (count ' + $a.count1 + ', valid ' + $a.cv1 + ')')
    Check ((Test-SameSet $a.undeclared @(2)) -and (@($a.homed) -notcontains 2) -and (@($script:machineState.z_unhomed) -contains 2)) '(G) ... the assisted raise is not homing: nozzle 2 is undeclared and the server believes it unhomed'
    Check (($null -ne $a.r.journal) -and (Test-SameSet $a.r.journal.data.assisted @(2))) '(G) ... the row of head.reset_declared records the assisted raise'
    $m = Get-Case 'ab_nomargin'
    Check ($m.ok -and ((Get-ReqCount $m 'MOVE_REL') -eq 0) -and (@($m.assisted).Count -eq 0)) '(G) with plc.abort_run_on_max_mm unset (null on this machine) the assisted raise is not offered'
    Check (($m.r.reasons['2'] -match 'COUNT_VALID clear') -and ($m.r.reasons['2'] -notmatch 'in flight')) ('(G) ... and the ACKED ticket of the aborted move does not hold the axis pending: the reason is the unknown height, not a move in flight (' + $m.r.reasons['2'] + ')')
    $th = Get-Case 'ab_tick_hold'
    Check ($th.ok -and ((Get-ReqCount $th 'MOVE_REL') -eq 0) -and ((Get-ReqCount $th 'SET_COUNT') -eq 1)) '(G) a ticked aborted nozzle inside the hold: SET_COUNT is sent (it is not held pending), and no assisted raise is sent for it'
    Check ((Test-SameSet $th.undeclared @(2)) -and (@($th.declared).Count -eq 0) -and ($th.msg -match 'SET_COUNT for nozzle 2 was refused \(abort_hold')) ('(G) ... the sidecar refuses it abort_hold, the nozzle stays undeclared and the message says so (' + $th.msg + ')')
    Check ($th.r.reasons['2'] -match '^ticked, but its SET_COUNT was refused \(abort_hold') '(G) ... the reason is that the tick was refused, not that no tick was given'
    Check (($null -eq $th.r.journal) -or (@($th.r.journal.data.asked).Count -eq 0)) '(G) ... a SET_COUNT the sidecar refused is not recorded as asked (it never reached the PLC)'
    $ta = Get-Case 'ab_tick_after'
    Check ($ta.ok -and ((Get-ReqCount $ta 'MOVE_REL') -eq 0) -and (@(Get-ReqLines $ta 'SET_COUNT')[0] -match ' ax=1 val=0$')) '(G) a ticked aborted nozzle after the hold: SET_COUNT is sent and no assisted raise is'
    Check ((Test-SameSet $ta.declared @(2)) -and ($ta.count1 -eq 0) -and $ta.cv1 -and (-not $ta.ab1) -and (@($ta.undeclared).Count -eq 0)) '(G) ... the PLC has count 0, COUNT_VALID set and ABORTED cleared, and nothing is undeclared'
} catch {
    'FAIL  (G) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# The pure planners and the pending test, by value.
try {
    $cfgJson = ConvertFrom-Json -InputObject '{"abort_run_on_max_mm":2,"z_pulses_per_mm":100}'
    $cfgNone = ConvertFrom-Json -InputObject '{"z_pulses_per_mm":100}'
    $row2 = @{ n = 2; parked = $false; cv = $false; homed = $false; busy = $false; pending = $false }
    $st = @{ rows = @($row2) }
    $tk = @{ '7' = @{ kind = 'move'; id = 7; axes = @(1); state = 'ACKED'; seq = 3; spans = @(@{ axis = 1; from = -1000; to = -3000 }) } }
    $p1 = Get-HeadPlcAssistedRaisePlan $st $tk $cfgJson @() 0.0 1000 20000 2000
    Check ($p1.offered -and (@($p1.nozzles) -contains 2) -and ([long]$p1.raise['2'] -eq 800) -and ([string]$p1.op.op -ceq 'MOVE_REL') -and ([long]$p1.op.targets[0] -eq 800)) '(G) Get-HeadPlcAssistedRaisePlan: a span (-1000, -3000) with a 2 mm margin gives MOVE_REL +800'
    $tkUp = @{ '8' = @{ kind = 'move'; id = 8; axes = @(1); state = 'ACKED'; seq = 4; spans = @(@{ axis = 1; from = -3000; to = -1000 }) } }
    $pUp = Get-HeadPlcAssistedRaisePlan $st $tkUp $cfgJson @() 0.0 1000 20000 2000
    Check ([long]$pUp.raise['2'] -eq 800) '(G) ... the raise is abs(max(S, T)) - margin whichever way the aborted move went'
    $p2 = Get-HeadPlcAssistedRaisePlan $st $tk $cfgNone @() 0.0 1000 20000 2000
    Check ((-not $p2.offered) -and ($null -eq $p2.op) -and ($p2.why -match 'abort_run_on_max_mm')) '(G) ... not offered while plc.abort_run_on_max_mm is unset'
    $p3 = Get-HeadPlcAssistedRaisePlan $st $tk $cfgJson @() 3500.0 1000 20000 2000
    Check ($p3.offered -and ($null -eq $p3.op) -and (@($p3.held) -contains 2)) '(G) ... refused for an axis inside the abort hold (held)'
    $p4 = Get-HeadPlcAssistedRaisePlan $st $tk $cfgJson @(2) 0.0 1000 20000 2000
    Check ($null -eq $p4.op) '(G) ... never offered to a nozzle the operator ticked'
    $tk0 = @{ '9' = @{ kind = 'move'; id = 9; axes = @(1); state = 'ACKED'; seq = 5; spans = @(@{ axis = 1; from = -150; to = -3000 }) } }
    $p5 = Get-HeadPlcAssistedRaisePlan $st $tk0 $cfgJson @() 0.0 1000 20000 2000
    Check ($p5.offered -and ($null -eq $p5.op)) '(G) ... a span no deeper than the margin (150 counts under 200) gives no raise'
    $tkNo = @{ '10' = @{ kind = 'move'; id = 10; axes = @(1); state = 'ACKED'; seq = 6; spans = @(@{ axis = 1; from = $null; to = -3000 }) } }
    $p6 = Get-HeadPlcAssistedRaisePlan $st $tkNo $cfgJson @() 0.0 1000 20000 2000
    Check (($null -eq $p6.op) -and (@($p6.no_span) -contains 2)) '(G) ... a span whose start was not known gives no raise (no_span)'

    # Test-HeadPlcInitPending: a move that an abort ended is not pending although its ticket is ACKED for good.
    $tAck = @{ '1' = @{ kind = 'move'; axes = @(1); state = 'ACKED'; seq = 5 } }
    Check (-not (Test-HeadPlcInitPending $tAck @{ busy = '0'; done_seq = '5' } 1)) '(G) Test-HeadPlcInitPending: ACKED, DONE_SEQ reached and the axis not BUSY is not pending (an aborted move)'
    Check (Test-HeadPlcInitPending $tAck @{ busy = '0'; done_seq = '4' } 1) '(G) ... DONE_SEQ not reached is pending'
    Check (Test-HeadPlcInitPending $tAck @{ busy = '2'; done_seq = '5' } 1) '(G) ... the axis BUSY is pending'
    Check (Test-HeadPlcInitPending $tAck $null 1) '(G) ... no status at all is pending (fail closed)'
    Check (Test-HeadPlcInitPending @{ '1' = @{ kind = 'move'; axes = @(1); state = 'WRITING'; seq = -1 } } @{ busy = '0'; done_seq = '9' } 1) '(G) ... WRITING is pending'
    Check (-not (Test-HeadPlcInitPending @{ '1' = @{ kind = 'move'; axes = @(1); state = 'DONE'; seq = 5 } } @{ busy = '0'; done_seq = '5' } 1)) '(G) ... DONE is not'
    Check (-not (Test-HeadPlcInitPending $tAck @{ busy = '0'; done_seq = '5' } 2)) '(G) ... another axis is not'
    Check (-not (Test-HeadPlcInitPending @{ '1' = @{ kind = 'cmd'; axes = @(1); state = 'ACKED'; seq = 5 } } @{ busy = '0'; done_seq = '0' } 1)) '(G) ... a session command is not a move'
} catch {
    'FAIL  (G2) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (G3) the raise bounds: an axis that stays BUSY past the bound (combined review fix, report item g1-50) ============
# docs/HEAD-BACKEND.md named a test of the auto-raise's timeout and of the assisted raise's bound that did not exist. The fake's run-on injection (Set-HeadPlcSimRunOn, after
# mock_plc_serve.py's run_on_ms) keeps a moving axis BUSY longer than its profile says. Nozzle 1 from -500 at plc.motion 1000 / 20000 has a 550 ms profile and a bound of
# 550 ms plus HeadPlcInitMarginMs; nozzle 2's assisted raise of 800 counts has an 850 ms profile and a bound of 850 ms plus the margin. The margin and the run-on are set
# inside the case and the margin is put back after it. The model clock makes these exact; nothing here is a measurement of a lift.
function Invoke-RaiseBoundCase([long]$marginMs, [double]$runOn, [string]$kind) {
    $saved = $script:HeadPlcInitMarginMs
    try {
        $script:HeadPlcInitMarginMs = $marginMs
        if ($kind -ceq 'auto') {
            New-InitWorld
            Set-HeadPlcSimRunOn $runOn
            Set-Ax 1 -500
            # Nozzle 3 (axis 2) has no valid count and is ticked: the sequence must go on past a timed-out raise and declare it, so the row of the journal exists.
            Set-Ax 3 0 $false
            $c = Invoke-InitOnce (New-Call '3')
            $c.count0 = [long](Get-HeadPlcSimCount 0)
            return $c
        }
        New-AbortedWorld 2
        Invoke-SimTicks 100
        Set-HeadPlcSimRunOn $runOn
        $c = Invoke-InitOnce (New-Call '' '1')
        return $c
    } finally {
        $script:HeadPlcInitMarginMs = $saved
    }
}
$script:caseDefs['raise_within'] = { Invoke-RaiseBoundCase 600 300.0 'auto' }
$script:caseDefs['raise_timeout'] = { Invoke-RaiseBoundCase 100 600.0 'auto' }
$script:caseDefs['assist_within'] = { Invoke-RaiseBoundCase 2000 1000.0 'assist' }
$script:caseDefs['assist_timeout'] = { Invoke-RaiseBoundCase 100 5000.0 'assist' }
try {
    $rw = Get-Case 'raise_within'
    Check ($rw.ok -and (Test-SameSet $rw.raised @(1)) -and (-not [bool]$rw.r.timed_out)) ('(G3) an auto-raise that stays BUSY 300 ms past its 550 ms profile finishes inside its bound (550 + 600 = 1150 ms; the wait also covers the 100 ms of the write and the acknowledgement): raised, not timed out (' + $rw.msg + ')')
    $rt = Get-Case 'raise_timeout'
    Check ($rt.ok -and [bool]$rt.r.timed_out -and (@($rt.raised).Count -eq 0)) '(G3) an auto-raise that stays BUSY 600 ms past its profile misses its bound (550 + 100 = 650 ms): timed_out is set and nothing is believed raised'
    Check (@($rt.r.steps | Where-Object { [string]$_ -match 'the auto-raise of nozzle 1 did not finish within 650 ms \(last state ACKED\)' }).Count -eq 1) ('(G3) ... the steps say the raise did not finish within 650 ms, in the bound the plan computed (' + (@($rt.r.steps) -join ' | ') + ')')
    Check (($rt.ms -ge 650.0) -and ($rt.ms -lt 4000.0)) ('(G3) ... the wait ended at the bound and not at the end of the move (' + $rt.ms + ' model ms for the whole sequence)')
    Check ((@($rt.undeclared) -contains 1) -and (@($rt.homed) -notcontains 1)) ('(G3) ... nozzle 1 is not homed and stays undeclared (' + (@($rt.undeclared) -join ',') + ')')
    Check ((-not $rt.resetWin) -and ([string]$rt.rx[$rt.rx.Count - 1] -match '^LEASE .* resetwin=0 ')) '(G3) ... the Reset window is closed, and the last line is the LEASE that says so'
    Check (($null -ne $rt.r.journal) -and [bool]$rt.r.journal.data.timed_out -and (Test-SameSet $rt.r.journal.data.declared @(3))) '(G3) ... the sequence went on and declared nozzle 3, and the row of head.reset_declared carries timed_out'
    Check ([bool]$rt.r.timed_out -and ($rt.msg -match 'did not finish')) ('(G3) ... the message the operator reads says the raise did not finish (' + $rt.msg + ')')
    Check ($rt.count0 -lt 0) ('(G3) ... the fake''s axis 0 is still below 0 when the sequence ends: the bound, not the move, ended the wait (count ' + $rt.count0 + ')')
    $aw = Get-Case 'assist_within'
    Check ($aw.ok -and (Test-SameSet $aw.assisted @(2)) -and ((Get-ReqCount $aw 'MOVE_REL') -eq 1)) '(G3) an assisted raise that stays BUSY 1 s past its profile finishes inside its bound (850 + 2000 ms): assisted names nozzle 2'
    $at = Get-Case 'assist_timeout'
    Check ($at.ok -and ((Get-ReqCount $at 'MOVE_REL') -eq 1) -and (@($at.assisted).Count -eq 0)) '(G3) an assisted raise that stays BUSY 5 s past its profile misses its bound (850 + 100 ms): it was sent, and nothing is believed assisted'
    Check (@($at.r.steps | Where-Object { [string]$_ -match 'the assisted raise of nozzle 2 did not finish \(last state ACKED\)' }).Count -eq 1) ('(G3) ... the steps say the assisted raise did not finish (' + (@($at.r.steps) -join ' | ') + ')')
    Check ((Test-SameSet $at.undeclared @(2)) -and (-not $at.resetWin)) '(G3) ... nozzle 2 stays undeclared and the Reset window is closed'
} catch {
    'FAIL  (G3) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (H) the valves, the status block, the CFG source, the bound, the journal, and the real Invoke-HeadInit ============
$script:caseDefs['valve_clear'] = {
    New-InitWorld
    $script:hpsim.valveCmd = [long]15; $script:hpsim.valveState = [long]15
    Invoke-SimTicks 4
    $c = Invoke-InitOnce (New-Call)
    $c.valveState = [long]$script:hpsim.valveState
    return $c
}
$script:caseDefs['valve_refused'] = {
    New-InitWorld
    $script:hpsim.valveCmd = [long]15; $script:hpsim.valveState = [long]15
    Set-HeadPlcSimRefuseNext 'wdog_tripped' 'VALVE_SET'
    Invoke-SimTicks 4
    $c = Invoke-InitOnce (New-Call)
    $c.valveState = [long]$script:hpsim.valveState
    return $c
}
try {
    $v = Get-Case 'valve_clear'
    Check ($v.ok -and ($v.valveState -eq 0) -and (Test-SameSet $v.r.cleared @(1, 2, 3, 4, 5, 6, 7, 8)) -and [bool]$v.r.valves_cleared) '(H) the valve write closes the vacuum and the belief follows the VALVE_STATE readback (nozzles 1 to 8)'
    Check (($v.msg -match 'commanded closed and read back as off in the output image: the vacuum valves of nozzles 1, 2, 3, 4, 5, 6, 7, 8') -and ($v.msg -notmatch 'kept open:')) '(H) ... and the message says what was commanded and read back (the output image), and names no kept nozzle'
    $r = Get-Case 'valve_refused'
    Check ($r.ok -and (-not [bool]$r.r.valves_cleared) -and (@($r.r.cleared).Count -eq 0) -and ($r.valveState -eq 15)) '(H) a refused valve write: no vacuum is believed closed (valves_cleared false, cleared empty, the fake''s valves still open)'
    Check ($r.msg -match 'the valve write was not confirmed') ('(H) ... and the message says the write was not confirmed (' + $r.msg + ')')
} catch {
    'FAIL  (H1) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

$script:caseDefs['status_block'] = {
    New-InitWorld @{ cvClear = $true } 2
    Set-Ax 1 -500
    Set-Ax 3 40
    Invoke-SimTicks 6
    $out = @{}
    $out.blk = Get-HeadPlcStatusBlock
    Set-HeadPlcSimFault 1 7
    Invoke-SimTicks 6
    $out.fault = Get-HeadPlcStatusBlock
    Set-HeadPlcSimFault 0 0
    Set-HeadPlcSimInflight 9 'MOVE_ABS'
    Invoke-SimTicks 6
    $out.unres = Get-HeadPlcStatusBlock
    $script:headBackend = 'vendor-udp'
    $out.vendor = Get-HeadPlcStatusBlock
    $script:headBackend = 'plc-sim'
    return $out
}
try {
    $o = Get-Case 'status_block'
    $b = $o.blk
    Check ($b.active -and ([string]$b.backend -ceq 'plc-sim') -and $b.st_fresh -and $b.link_up -and ([string]$b.state -ceq 'ARMED') -and ($b.boot -eq 1) -and $b.window_open) '(H) Get-HeadPlcStatusBlock: active, the backend, a fresh status, the link, the PLC state, BOOT_COUNT and the open Reset window'
    Check ((@($b.nozzles).Count -eq 8) -and (Test-SameSet $b.parked @(5, 7)) -and (Test-SameSet $b.raise @(1))) ('(H) ... eight nozzle rows, the parked pair, and the raise set (nozzle 1 below 0 with a valid count: ' + (@($b.raise) -join ',') + ')')
    $r3 = $null; $r1 = $null; $r2 = $null
    foreach ($row in @($b.nozzles)) { if ($row.n -eq 3) { $r3 = $row }; if ($row.n -eq 1) { $r1 = $row }; if ($row.n -eq 2) { $r2 = $row } }
    Check (($r1.count -eq -500) -and $r1.cv -and $r1.raise -and (-not $r1.homed)) '(H) ... a row carries the count, COUNT_VALID, whether it will be raised and whether it is homed'
    Check (($r3.count -eq 40) -and ([string]$r3.reason -match 'above the top')) '(H) ... a nozzle above the top carries its reason'
    Check (([string]$r2.reason -match 'COUNT_VALID clear') -and (@($b.undeclared) -contains 2)) '(H) ... a cold nozzle is undeclared with the reason that its height is unknown'
    Check ((-not $b.assisted.offered) -eq $false -and ([double]$b.assisted.margin_mm -eq 2.0)) '(H) ... the assisted raise is offered when plc.abort_run_on_max_mm is set, with its margin'
    Check ($null -eq $b.fault -and $null -eq $b.unresolved) '(H) ... no fault and no unconfirmed command are shown when there are none'
    Check (($null -ne $o.fault.fault) -and ([long]$o.fault.fault.code -eq 7) -and ([string]$o.fault.fault.text -ne '')) '(H) a latched fault is shown with its code and words'
    Check (($null -ne $o.unres.unresolved) -and ([string]$o.unres.unresolved.seq -ceq '9') -and ([string]$o.unres.unresolved.op -ceq 'MOVE_ABS')) '(H) an unconfirmed command is shown with its SEQ and op'
    Check ($null -eq $o.vendor) '(H) under vendor-udp there is no block'
} catch {
    'FAIL  (H2) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

try {
    $hd = $null
    $pj = ConvertFrom-Json -InputObject '{"z_max_down_mm":30}'
    $d1 = Get-HeadPlcZLimitDepth (ConvertFrom-Json -InputObject '{"host":"x"}') 42
    Check ($d1.ok -and ($d1.depth -eq 42) -and ($d1.source -ceq 'host')) '(H) Get-HeadPlcZLimitDepth: plc.z_max_down_mm unset gives the host''s depth'
    $d2 = Get-HeadPlcZLimitDepth $pj 42
    Check ($d2.ok -and ($d2.depth -eq 30) -and ($d2.source -ceq 'plc')) '(H) ... a smaller plc.z_max_down_mm narrows it'
    $d3 = Get-HeadPlcZLimitDepth (ConvertFrom-Json -InputObject '{"z_max_down_mm":60}') 42
    Check ($d3.ok -and ($d3.depth -eq 42) -and ($d3.source -ceq 'host')) '(H) ... a larger one never widens it'
    foreach ($bad in @('"abc"', '0', 'true', '-5', '""')) {
        $db = Get-HeadPlcZLimitDepth (ConvertFrom-Json -InputObject ('{"z_max_down_mm":' + $bad + '}')) 42
        Check ((-not $db.ok) -and $db.bad_key) ('(H) ... plc.z_max_down_mm = ' + $bad + ' is a refusal, never a fall-back to the host''s number')
    }
    $d4 = Get-HeadPlcZLimitDepth $pj $null
    Check ((-not $d4.ok) -and (-not $d4.bad_key)) '(H) ... no host depth is a refusal'
} catch {
    'FAIL  (H3) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# The CFG_Z_LIMIT_LO source (section 1.1): the arm's CFG line carries the host's depth, narrowed by plc.z_max_down_mm; a key that is set to anything else is a refusal.
try {
    New-InitWorld @{} $null { $script:headPlcCfg | Add-Member -NotePropertyName z_max_down_mm -NotePropertyValue 30 -Force }
    $cfgLine = ''
    foreach ($ln in @(Get-HeadPlcSimRx)) { if ([string]$ln -match '^CFG ') { $cfgLine = [string]$ln } }
    Check ($cfgLine -match ' zlo=-3000 ') ('(H) the arm''s CFG line carries zlo=-3000 for plc.z_max_down_mm = 30 mm at 100 counts per mm: ' + $cfgLine)
    Remove-HeadPlcSim
    Reset-SimWorld @{}
    Install-HeadPlcSim @{ armModel = $true }
    $script:headPlcValvePolicy = 'hold'
    $script:HeadPlcCfgWdogMs = 500
    $script:headPlcCfg | Add-Member -NotePropertyName z_max_down_mm -NotePropertyValue 'abc' -Force
    $script:machineState.armed = $false
    Invoke-SimTicks 6
    $bad = Invoke-HeadPlcArm @{ source = 'reset' }
    $cfgSent = 0
    foreach ($ln in @(Get-HeadPlcSimRx)) { if ([string]$ln -match '^CFG ') { $cfgSent = $cfgSent + 1 } }
    Check ((-not [bool]$bad.ok) -and ([string]$bad.code -ceq 'head_scale_unset') -and ($cfgSent -eq 0)) ('(H) a plc.z_max_down_mm that is not a number refuses the arm (head_scale_unset) and no CFG line is built (' + [string]$bad.code + ')')
} catch {
    'FAIL  (H4) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# The wait bound (section 2.5) and the auto-raise plan, by value.
try {
    Check ([long]$script:HeadPlcInitMarginMs -eq 2000) '(H) the auto-raise margin is 2000 ms (section 2.5)'
    Check ((Get-HeadPlcInitBoundMs 1200.0 1000.0 20000.0 2000) -eq 3250) '(H) Get-HeadPlcInitBoundMs: ceil(1000 x (1200 / 1000 + 1000 / 20000)) + 2000 = 3250 ms'
    Check ((Get-HeadPlcInitBoundMs 1200.0 0.0 20000.0 2000) -eq [long]$script:HeadPlcInitMaxMs) '(H) ... a speed below 1 gives the cap'
    Check ((Get-HeadPlcInitBoundMs 1.0e9 1000.0 20000.0 2000) -eq [long]$script:HeadPlcInitMaxMs) '(H) ... and no bound is above the cap (120000 ms)'
    $rowsA = @(
        @{ n = 1; raise = $true; count = -500 }, @{ n = 2; raise = $false; count = 0 }, @{ n = 3; raise = $true; count = -1200 }, @{ n = 5; raise = $false; count = -400 })
    $pa = Get-HeadPlcAutoRaisePlan @{ rows = $rowsA } 1000 20000 2000
    Check ($pa.ok -and (Test-SameSet $pa.nozzles @(1, 3)) -and ([string]$pa.op.op -ceq 'MOVE_ABS') -and ((@($pa.op.axes) -join ',') -ceq '0,2') -and ([long]$pa.boundMs -eq 3250)) ('(H) Get-HeadPlcAutoRaisePlan: nozzles 1 and 3 only, MOVE_ABS to 0, the bound from the longest travel (' + [string]$pa.boundMs + ' ms)')
    $pn = Get-HeadPlcAutoRaisePlan @{ rows = @(@{ n = 2; raise = $false; count = 0 }) } 1000 20000 2000
    Check ($pn.ok -and ($null -eq $pn.op) -and (@($pn.nozzles).Count -eq 0)) '(H) ... nothing to raise gives no op'
    $pw = Get-HeadPlcAutoRaisePlan @{ rows = $rowsA } 5 20000 2000
    Check ((-not $pw.ok) -and ([string]$pw.code -ceq 'head_plc_window')) '(H) ... a speed outside the 7.2 window is head_plc_window (every axis passes the window)'
} catch {
    'FAIL  (H5) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# The journal row and its writer, by value.
try {
    $empty = New-HeadPlcInitJournalRow @{ declared = @(); asked = @(); raised = @(); assisted = @(); by_count = @(); r8_look = $false }
    Check ($null -eq $empty) '(H) New-HeadPlcInitJournalRow: a sequence that declared, asked for, raised and looked at nothing has no row'
    $row = New-HeadPlcInitJournalRow @{ declared = @(2, 3); asked = @(2, 3); raised = @(1); assisted = @(); by_count = @(4); r8_look = $true; source = 'reset'; boot = 1; undeclared = @(); timed_out = $false; valves_cleared = $true; stopped = $false; ok = $true }
    Check (($null -ne $row) -and ($row.text -match 'declared nozzles 2, 3 at the top \(SET_COUNT 0\)') -and ($row.text -match 'raised nozzle 1 by count') -and ($row.text -match 'parked nozzles 5 and 7 declared by a look')) ('(H) ... a row says what was declared, raised and looked at: ' + $row.text)
    Check (($row.data.via -ceq 'reset') -and (Test-SameSet $row.data.declared @(2, 3)) -and (Test-SameSet $row.data.by_count @(4)) -and [bool]$row.data.r8_parked -and ($row.data.boot -eq 1) -and ([string]$row.data.by -match 'operator tick')) '(H) ... with the route, the nozzles, the parked look, BOOT_COUNT and the operator''s tick as the source'
    $rowZ = New-HeadPlcInitJournalRow @{ declared = @(); asked = @(); raised = @(1); assisted = @(); by_count = @(); r8_look = $false; source = 'z-home'; boot = 1; undeclared = @(); timed_out = $false; valves_cleared = $true; stopped = $false; ok = $true }
    Check ([string]$rowZ.data.by -match 'no dialog') '(H) ... a row from the z-home route says it carried no tick'

    $keepSync = $script:journalSync
    $script:journalSync = New-Object object
    $script:simJournal.Clear()
    $script:headBackend = 'plc-sim'
    Write-JournalHeadResetDeclared @{ journal = $row }
    $jr = @(Get-SimJournal 'head.reset_declared')
    Check (($jr.Count -eq 1) -and ([string]$jr[0].subj -ceq 'head') -and ([string]$jr[0].msg -ceq [string]$row.text)) '(H) Write-JournalHeadResetDeclared writes one head.reset_declared row for the head, with the row''s text'
    $script:simJournal.Clear()
    Write-JournalHeadResetDeclared @{ journal = $null }
    Write-JournalHeadResetDeclared $null
    Check (@(Get-SimJournal 'head.reset_declared').Count -eq 0) '(H) ... and none for a sequence with no row'
    $script:headBackend = 'vendor-udp'
    Write-JournalHeadResetDeclared @{ journal = $row }
    Check (@(Get-SimJournal 'head.reset_declared').Count -eq 0) '(H) ... and none under vendor-udp'
    $script:headBackend = 'plc-sim'
    $script:journalSync = $null
    Write-JournalHeadResetDeclared @{ journal = $row }
    Check (@(Get-SimJournal 'head.reset_declared').Count -eq 0) '(H) ... and none when there is no journal'
    $script:journalSync = $keepSync
} catch {
    'FAIL  (H6) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# The real Invoke-HeadInit under plc-sim: the vendor path is not entered, the Reset route's answers are used once, the row is written, and a throw fails closed.
try {
    New-InitWorld @{ cvClear = $true; r8Declared = $false }
    $keepSync = $script:journalSync
    $script:journalSync = New-Object object
    $script:simJournal.Clear()
    $script:headPlcInitCall = @{ req = $script:journalReq; source = 'reset'; declared = '2:3'; r8_look = '1' }
    $hf0 = Get-HeadPlcSimHeadFrames
    $hi = Invoke-HeadInit 10
    Check ([bool]$hi.ok -and ([string]$hi.msg -match 'declared nozzles 2, 3 at the top') -and ((Get-HeadPlcSimHeadFrames) -eq $hf0)) ('(H) Invoke-HeadInit under plc-sim runs the head PLC reset and sends the vendor head board no frame (' + [string]$hi.msg + ')')
    Check ($null -eq $script:headPlcInitCall) '(H) ... the Reset route''s answers are dropped after the one use'
    $jr = @(Get-SimJournal 'head.reset_declared')
    Check (($jr.Count -eq 1) -and (Test-SameSet $jr[0].data.declared @(2, 3)) -and [bool]$jr[0].data.r8_parked) '(H) ... and the row of head.reset_declared is written once, with the declared nozzles and the parked look'
    Check (-not $script:headLink.resetWin) '(H) ... the Reset window is closed'
    Check ((Test-SameSet $hi.missing @(1, 4, 6, 8)) -and (@($hi.homed).Count -eq 2)) ('(H) ... missing (the vendor result''s name for undeclared) is 1, 4, 6 and 8 (' + (@($hi.missing) -join ',') + ')')
    $script:simJournal.Clear()
    $script:headPlcInitCall = @{ req = $script:journalReq; source = 'reset'; declared = '2'; r8_look = '' }
    $hiT = & { function Invoke-HeadInitPlc($call = $null) { throw 'a test throw' }; Invoke-HeadInit 5 }
    Check ((-not [bool]$hiT.ok) -and ([string]$hiT.code -ceq 'head_plc_not_armed') -and ([string]$hiT.msg -match 'No nozzle may be taken for raised') -and ($null -eq $script:headPlcInitCall)) '(H) a throw inside the sequence fails closed: not ok, head_plc_not_armed, no nozzle taken for raised, the answers dropped'
    Check (@(Get-SimJournal 'head.reset_declared').Count -eq 0) '(H) ... and no row is written for a sequence that did not run'
    $script:journalSync = $keepSync
} catch {
    'FAIL  (H7) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (J) the vacuum-on-stop policy (step S14b) ============
# Resolve-RunAfterHeadReset and Get-CycleFileState are stubbed from here on: the first records the nozzles it is called for (the real one needs a whole run, and its own
# behaviour is checked by scripts/test_cycle_place.ps1, section 8), the second answers the file cycle.json would give with head_reset_keeps_held set by the case. The run that
# Get-HeadResetKeptNozzles reads is a stopped run that holds a part on nozzles 1 and 3, with those two vacuum valves believed open and the fake's valves 1 and 3 open.
$script:keepsHeld = $false
$script:resolvedNozzles = @()
function Get-CycleFileState {
    $kv = 'false'
    if ($script:keepsHeld) { $kv = 'true' }
    return @{ problem = ''; data = (ConvertFrom-Json -InputObject ('{"head_reset_keeps_held":' + $kv + '}')) }
}
function Resolve-RunAfterHeadReset([int]$n) { $script:resolvedNozzles += $n; return $true }
function Set-JWorld([bool]$keeps) {
    $script:keepsHeld = $keeps
    $script:resolvedNozzles = @()
    $script:run = @{ state = 'stopped'; held = @{ 1 = @{ ref = 'P1' }; 3 = @{ ref = 'P3' } } }
    $script:machineState.valves['v_1'] = $true
    $script:machineState.valves['v_3'] = $true
    $script:hpsim.valveCmd = [long]5
    $script:hpsim.valveState = [long]5
    Invoke-SimTicks 4
}
function Complete-JCase($c) {
    $c.valveState = [long]$script:hpsim.valveState
    $c.resolved = @($script:resolvedNozzles)
    $c.v1 = [bool]$script:machineState.valves['v_1']
    $c.v3 = [bool]$script:machineState.valves['v_3']
    $c.activePolicy = [long]$script:hpsim.activePolicy
    $script:keepsHeld = $false
    $script:run = $null
    return $c
}
$script:caseDefs['j_drop_held'] = {
    New-InitWorld @{} $null { $script:headPlcValvePolicy = 'drop' }
    Set-JWorld $true
    return (Complete-JCase (Invoke-InitOnce (New-Call)))
}
$script:caseDefs['j_hold_held'] = {
    New-InitWorld
    Set-JWorld $true
    return (Complete-JCase (Invoke-InitOnce (New-Call)))
}
$script:caseDefs['j_hold_default'] = {
    New-InitWorld
    Set-JWorld $false
    return (Complete-JCase (Invoke-InitOnce (New-Call)))
}
# The sequence's own rule, apart from the function's: Get-HeadResetKeptNozzles is replaced, inside this case only, by one that always names nozzles 1 and 3.
$script:caseDefs['j_drop_stubkept'] = {
    function Get-HeadResetKeptNozzles { return @(1, 3) }
    New-InitWorld @{} $null { $script:headPlcValvePolicy = 'drop' }
    Set-JWorld $true
    return (Complete-JCase (Invoke-InitOnce (New-Call)))
}
$script:caseDefs['j_hold_allkept'] = {
    function Get-HeadResetKeptNozzles { return @(1, 2, 3, 4, 5, 6, 7, 8) }
    New-InitWorld
    Set-JWorld $true
    return (Complete-JCase (Invoke-InitOnce (New-Call)))
}
$script:caseDefs['j_hold_stubkept'] = {
    function Get-HeadResetKeptNozzles { return @(1, 3) }
    New-InitWorld
    Set-JWorld $true
    return (Complete-JCase (Invoke-InitOnce (New-Call)))
}
$script:caseDefs['j_drop_refused'] = {
    New-InitWorld @{} $null { $script:headPlcValvePolicy = 'drop' }
    Set-JWorld $true
    Set-HeadPlcSimRefuseNext 'wdog_tripped' 'VALVE_SET'
    return (Complete-JCase (Invoke-InitOnce (New-Call)))
}
$script:caseDefs['j_hold_refused'] = {
    New-InitWorld
    Set-JWorld $true
    Set-HeadPlcSimRefuseNext 'wdog_tripped' 'VALVE_SET'
    return (Complete-JCase (Invoke-InitOnce (New-Call)))
}
$script:caseDefs['j_kept_fn'] = {
    New-InitWorld
    Set-JWorld $true
    $out = @{}
    foreach ($combo in @(@('plc-sim', 'hold'), @('plc-sim', 'drop'), @('plc-bench', 'hold'), @('plc-bench', 'drop'), @('vendor-udp', 'hold'), @('vendor-udp', 'drop'), @('plc-t13', 'drop'), @('refused', 'drop'))) {
        $script:headBackend = [string]$combo[0]
        $script:headPlcValvePolicy = [string]$combo[1]
        $out[[string]$combo[0] + '/' + [string]$combo[1]] = (@(Get-HeadResetKeptNozzles) -join ',')
    }
    $script:headBackend = 'plc-sim'
    $script:headPlcValvePolicy = 'hold'
    $script:keepsHeld = $false
    $out['plc-sim/hold/file-false'] = (@(Get-HeadResetKeptNozzles) -join ',')
    $script:headPlcValvePolicy = 'drop'
    $out['plc-sim/drop/file-false'] = (@(Get-HeadResetKeptNozzles) -join ',')
    $script:headPlcValvePolicy = 'hold'
    $script:run = $null
    return $out
}
$script:caseDefs['j_status'] = {
    $o = @{}
    New-InitWorld
    Invoke-SimTicks 6
    $o.hold = (Get-HeadPlcStatusBlock).valve_policy
    New-InitWorld @{} $null { $script:headPlcValvePolicy = 'drop' }
    Invoke-SimTicks 6
    $o.drop = (Get-HeadPlcStatusBlock).valve_policy
    $script:headPlcValvePolicy = 'hold'
    $o.mismatch_hold = (Get-HeadPlcStatusBlock).valve_policy
    New-InitWorld
    Invoke-SimTicks 6
    $script:headPlcValvePolicy = 'drop'
    $o.mismatch_drop = (Get-HeadPlcStatusBlock).valve_policy
    $script:headPlcValvePolicy = 'hold'
    [void](Invoke-HeadPlcStopFire 'test_status')
    Invoke-SimTicks 6
    $o.stopped = (Get-HeadPlcStatusBlock).valve_policy
    $o.stopped_state = [string](Get-HeadPlcStatusBlock).state
    return $o
}
try {
    $fnJ = Get-FunctionTextAny 'Invoke-HeadInitPlc'
    $iPol = $fnJ.IndexOf('Get-HeadPlcResolvedValvePolicy')
    $iDrop = $fnJ.IndexOf('$dropPolicy = ')
    $iKeptFn = $fnJ.IndexOf('Get-HeadResetKeptNozzles')
    $iValveJ = $fnJ.IndexOf("op = 'VALVE_SET'")
    Check (($iPol -gt 0) -and ($iDrop -gt $iPol) -and ($iKeptFn -gt $iDrop) -and ($iValveJ -gt $iKeptFn)) '(J) Invoke-HeadInitPlc: the policy is read, then the drop test, then the kept list, then the one VALVE_SET'
    Check ([regex]::Matches($fnJ, "op = 'VALVE_SET'").Count -eq 1) '(J) ... there is still exactly one VALVE_SET in the sequence (the policy does not add a second write)'
    $fnK = Get-FunctionTextAny 'Get-HeadResetKeptNozzles'
    $iT = $fnK.IndexOf('Test-HeadPlcValveDrop')
    $iCf = $fnK.IndexOf('Get-CycleFileState')
    Check (($iT -gt 0) -and ($iCf -gt $iT) -and ($fnK -match 'function:Test-HeadPlcValveDrop') -and ($fnK -match 'try \{ \$dropNow = ')) '(J) Get-HeadResetKeptNozzles: the drop test comes first, behind its function guard, in a try'
    Check ($fnK -notmatch 'Send-|Submit-|Invoke-HeadPlc|Write-Journal|Start-Sleep') '(J) ... and it still sends nothing, submits nothing and writes no journal row'

    $dd = Get-Case 'j_drop_held'
    $dv = @(Get-ReqLines $dd 'VALVE_SET')
    Check ($dd.ok -and ($dd.activePolicy -eq 1)) '(J) the world is armed under drop (the fake latched policy 1)'
    Check (($dv.Count -eq 1) -and ($dv[0] -match 'mask=255 value=0$')) ('(J) drop: with cycle.json head_reset_keeps_held true and a run holding nozzles 1 and 3, the one VALVE_SET still covers all eight (' + (@($dv) -join ' | ') + ')')
    Check ((Test-SameSet $dd.r.cleared @(1, 2, 3, 4, 5, 6, 7, 8)) -and ($dd.valveState -eq 0) -and [bool]$dd.r.valves_cleared) '(J) drop: the readback reads 0, so every nozzle is cleared'
    Check ((Test-SameSet $dd.resolved @(1, 2, 3, 4, 5, 6, 7, 8)) -and (-not $dd.v1) -and (-not $dd.v3)) '(J) drop: the run is told for every nozzle (the held list is emptied) and the beliefs of valves 1 and 3 are false'
    Check (([string]$dd.r.valve_policy -ceq 'drop') -and ($dd.msg -match 'the vacuum valves of nozzles 1, 2, 3, 4, 5, 6, 7, 8 \(drop policy: no nozzle is kept open\)') -and ($dd.msg -notmatch '; kept open:')) '(J) drop: the result names the policy and the step text says that no nozzle was kept'
    Check (-not ($dd.msg -match 'left OPEN')) '(J) drop: nothing is reported as left open'

    $hh = Get-Case 'j_hold_held'
    $hv = @(Get-ReqLines $hh 'VALVE_SET')
    Check (($hv.Count -eq 1) -and ($hv[0] -match 'mask=250 value=0$')) ('(J) hold: with the same file and the same run, nozzles 1 and 3 are kept and the one VALVE_SET covers the other six (' + (@($hv) -join ' | ') + ')')
    Check ((Test-SameSet $hh.r.cleared @(2, 4, 5, 6, 7, 8)) -and ($hh.valveState -eq 5) -and [bool]$hh.r.valves_cleared) '(J) hold: the other six are cleared and the fake''s valves 1 and 3 are still open'
    Check ((Test-SameSet $hh.resolved @(2, 4, 5, 6, 7, 8)) -and $hh.v1 -and $hh.v3) '(J) hold: the run is told only for the cleared nozzles, and the beliefs of valves 1 and 3 stay true (the held list is kept)'
    Check (([string]$hh.r.valve_policy -ceq 'hold') -and ($hh.msg -match 'commanded closed and read back as off in the output image: the vacuum valves of nozzles 2, 4, 5, 6, 7, 8; kept open: nozzles 1, 3') -and ($hh.msg -notmatch 'drop policy')) '(J) hold: the result names hold, and the step text says what was commanded closed and read back (the output image) and names the nozzles it kept open (g1-29)'
    $ak = Get-Case 'j_hold_allkept'
    Check ((@(Get-ReqLines $ak 'VALVE_SET').Count -eq 0) -and ($ak.msg -match 'no vacuum valve was commanded closed; kept open: nozzles 1, 2, 3, 4, 5, 6, 7, 8') -and ($ak.msg -notmatch 'commanded closed and read back')) '(J) hold, every nozzle kept: no valve write, and the step text names the nozzles it left open instead of saying nothing (g1-29)'

    $hd2 = Get-Case 'j_hold_default'
    $hdv = @(Get-ReqLines $hd2 'VALVE_SET')
    Check (($hdv.Count -eq 1) -and ($hdv[0] -match 'mask=255 value=0$') -and (Test-SameSet $hd2.r.cleared @(1, 2, 3, 4, 5, 6, 7, 8)) -and (Test-SameSet $hd2.resolved @(1, 2, 3, 4, 5, 6, 7, 8)) -and ($hd2.msg -notmatch 'drop policy')) '(J) hold, head_reset_keeps_held false (the default): every nozzle is cleared, as before'

    $sd = Get-Case 'j_drop_stubkept'
    $sdv = @(Get-ReqLines $sd 'VALVE_SET')
    Check (($sdv.Count -eq 1) -and ($sdv[0] -match 'mask=255 value=0$') -and (Test-SameSet $sd.r.cleared @(1, 2, 3, 4, 5, 6, 7, 8))) '(J) drop: the sequence keeps no nozzle by its own rule, even when the kept function (replaced) names 1 and 3'
    $sh = Get-Case 'j_hold_stubkept'
    $shv = @(Get-ReqLines $sh 'VALVE_SET')
    Check (($shv.Count -eq 1) -and ($shv[0] -match 'mask=250 value=0$') -and (Test-SameSet $sh.r.cleared @(2, 4, 5, 6, 7, 8))) '(J) hold: the same replaced function is honoured (the control for the case above)'

    $dr = Get-Case 'j_drop_refused'
    $hr = Get-Case 'j_hold_refused'
    Check ($dr.ok -and (-not [bool]$dr.r.valves_cleared) -and (@($dr.r.cleared).Count -eq 0) -and (@($dr.resolved).Count -eq 0) -and $dr.v1 -and $dr.v3 -and ($dr.valveState -eq 5) -and ($dr.msg -match 'the valve write was not confirmed')) '(J) drop: a refused valve write clears no belief and tells the run nothing (the all-or-nothing rule, not loosened by the policy)'
    Check ($hr.ok -and (-not [bool]$hr.r.valves_cleared) -and (@($hr.r.cleared).Count -eq 0) -and (@($hr.resolved).Count -eq 0) -and $hr.v1 -and $hr.v3 -and ($hr.valveState -eq 5)) '(J) hold: the same refusal gives the same result'

    $kf = Get-Case 'j_kept_fn'
    Check (($kf['plc-sim/hold'] -ceq '1,3') -and ($kf['plc-bench/hold'] -ceq '1,3')) '(J) Get-HeadResetKeptNozzles under hold names the nozzles a stopped run holds with their vacuum believed open (1 and 3), as it always did'
    Check (($kf['plc-sim/drop'] -ceq '') -and ($kf['plc-bench/drop'] -ceq '')) '(J) ... and names none under drop, with head_reset_keeps_held true and the same run'
    Check (($kf['vendor-udp/hold'] -ceq '1,3') -and ($kf['vendor-udp/drop'] -ceq '1,3')) '(J) ... and under vendor-udp it names them whatever policy name a script variable holds (the vendor head reset reads it unchanged)'
    Check (($kf['plc-t13/drop'] -ceq '1,3') -and ($kf['refused/drop'] -ceq '1,3')) '(J) ... and under plc-t13 and a refused backend, which build no link, it is unchanged too'
    Check (($kf['plc-sim/hold/file-false'] -ceq '') -and ($kf['plc-sim/drop/file-false'] -ceq '')) '(J) ... and with head_reset_keeps_held false it names none under either policy'

    $so = Get-Case 'j_status'
    Check (($so.hold.configured -ceq 'hold') -and ($so.hold.state -ceq 'readback') -and ($so.hold.read -eq 0) -and ($so.hold.read_name -ceq 'hold') -and ($so.hold.weak -eq $true)) '(J) Get-HeadPlcStatusBlock.valve_policy: hold armed and read back as 0 is a readback of hold, marked weak'
    Check (($so.drop.configured -ceq 'drop') -and ($so.drop.state -ceq 'readback') -and ($so.drop.read -eq 1) -and ($so.drop.read_name -ceq 'drop') -and ($so.drop.weak -eq $false)) '(J) ... drop armed and read back as 1 is a readback of drop, not weak'
    Check (($so.mismatch_hold.configured -ceq 'hold') -and ($so.mismatch_hold.state -ceq 'mismatch') -and ($so.mismatch_hold.read_name -ceq 'drop')) '(J) ... a PLC that reads drop under a configured hold is a mismatch'
    Check (($so.mismatch_drop.configured -ceq 'drop') -and ($so.mismatch_drop.state -ceq 'mismatch') -and ($so.mismatch_drop.read_name -ceq 'hold')) '(J) ... a PLC that reads 0 under a configured drop is a mismatch'
    Check (($so.stopped_state -cne 'ARMED') -and ($so.stopped.state -ceq 'unread') -and ($so.stopped.read -eq -1) -and ($so.stopped.weak -eq $false) -and ($so.stopped.configured -ceq 'hold')) ('(J) ... a PLC that is no longer ARMED (state ' + $so.stopped_state + ') is unread, whatever D118 holds')

    $jr0 = New-HeadPlcInitBase
    $jr0.declared = @(2)
    foreach ($pn in @('hold', 'drop', '')) {
        $jr0.valve_policy = $pn
        $jrow = New-HeadPlcInitJournalRow $jr0
        Check (($null -ne $jrow) -and ([string]$jrow.data.valve_policy -ceq $pn)) ('(J) New-HeadPlcInitJournalRow: data.valve_policy is ''' + $pn + ''' when the sequence ran under it')
    }
    Check ([string](New-HeadPlcInitBase).valve_policy -ceq '') '(J) a sequence that refused before the valve step names no policy (the base result is empty)'
} catch {
    'FAIL  (J) threw: ' + $_.Exception.Message + ' at line ' + [string]$_.InvocationInfo.ScriptLineNumber
    $fails = $fails + 1
}

# ============ (I) mutants ============
Test-MutantW 'window-not-closed' 'Invoke-HeadInitPlc' 'if (($null -ne $hl) -and [bool]$hl.resetWin) { try { Set-HeadPlcResetWindow $false } catch { } }' '$null = 0' @(
    @{ name = 'the-window-is-closed-after-a-success'; run = { $o = Get-Case 'all_homed'; -not $o.resetWin } }
)
Test-MutantW 'look-always-taken' 'Invoke-HeadInitPlc' 'if ($ans.r8_look) {' 'if ($true) {' @(
    @{ name = 'no-look-leaves-5-and-7-undeclared'; run = { $o = Get-Case 'r8_none'; (Test-SameSet $o.undeclared @(5, 7)) -and (-not $o.r8) } }
)
Test-MutantW 'parked-always-declared' 'Get-HeadPlcInitState' 'if (-not $r8Declared) {' 'if ($false) {' @(
    @{ name = 'parked-nozzles-undeclared-without-a-look'; run = { $o = Get-Case 'r8_none'; Test-SameSet $o.undeclared @(5, 7) } }
)
Test-MutantW 'cold-count-zero-is-homed' 'Get-HeadPlcInitState' '$row.homed = ($row.known -and ($row.count -eq 0)' '$row.homed = (($row.count -eq 0)' @(
    @{ name = 'a-cold-nozzle-is-undeclared'; run = { $o = Get-Case 'cold_unticked'; Test-SameSet $o.undeclared @(1, 2, 3, 4, 6, 8) } }
)
Test-MutantW 'parked-ticks-declared' 'Get-HeadPlcInitAnswers' '-or (Test-HeadPlcNozzleParked $n)) { continue }' '-or $false) { continue }' @(
    @{ name = 'ticks-on-5-and-7-are-not-in-declared'; run = { $a = Get-HeadPlcInitAnswers @{ req = 'q'; source = 'reset'; declared = '5:7:2' } 'q'; (Test-SameSet $a.declared @(2)) -and $a.r8_look } }
    @{ name = 'the-six-ticked-nozzles-are-declared-and-5-and-7-are-not-asked'; run = { $o = Get-Case 'cold_all'; (Test-SameSet $o.declared @(1, 2, 3, 4, 6, 8)) -and (-not (Test-AnyAxisIn (Get-ReqLines $o 'SET_COUNT') @(4, 6))) } }
)
Test-MutantW 'aborted-ticket-holds-the-axis' 'Test-HeadPlcTicketInFlight' 'if (-not (Test-HeadPlcSeqReached ([long]$t.seq) $doneSeq)) { return $true }' 'return $true' @(
    @{ name = 'acked-and-reached-is-not-pending'; run = { -not (Test-HeadPlcInitPending @{ '1' = @{ kind = 'move'; axes = @(1); state = 'ACKED'; seq = 5 } } @{ busy = '0'; done_seq = '5' } 1) } }
    @{ name = 'the-aborted-nozzle-reason-is-not-a-move-in-flight'; run = { $o = Get-Case 'ab_nomargin'; ($o.r.reasons['2'] -match 'COUNT_VALID clear') -and ($o.r.reasons['2'] -notmatch 'in flight') } }
)
Test-MutantW 'hold-ignored' 'Get-HeadPlcAssistedRaisePlan' 'if ($holdLeftMs -gt 0.0) { $out.held += [int]$r.n; continue }' '$null = 0' @(
    @{ name = 'inside-the-hold-no-op'; run = {
            $cfg = ConvertFrom-Json -InputObject '{"abort_run_on_max_mm":2,"z_pulses_per_mm":100}'
            $p = Get-HeadPlcAssistedRaisePlan @{ rows = @(@{ n = 2; parked = $false; cv = $false; homed = $false; busy = $false; pending = $false }) } @{ '7' = @{ kind = 'move'; id = 7; axes = @(1); state = 'ACKED'; seq = 3; spans = @(@{ axis = 1; from = -1000; to = -3000 }) } } $cfg @() 3500.0 1000 20000 2000
            ($null -eq $p.op) -and (@($p.held) -contains 2) } }
    @{ name = 'the-host-sends-no-MOVE_REL-inside-the-hold'; run = { $o = Get-Case 'ab_hold'; (Get-ReqCount $o 'MOVE_REL') -eq 0 } }
)
Test-MutantW 'ticked-nozzle-raised' 'Get-HeadPlcAssistedRaisePlan' 'if (@($declared) -contains [int]$r.n) { continue }' '$null = 0' @(
    @{ name = 'a-ticked-nozzle-is-not-raised'; run = {
            $cfg = ConvertFrom-Json -InputObject '{"abort_run_on_max_mm":2,"z_pulses_per_mm":100}'
            $p = Get-HeadPlcAssistedRaisePlan @{ rows = @(@{ n = 2; parked = $false; cv = $false; homed = $false; busy = $false; pending = $false }) } @{ '7' = @{ kind = 'move'; id = 7; axes = @(1); state = 'ACKED'; seq = 3; spans = @(@{ axis = 1; from = -1000; to = -3000 }) } } $cfg @(2) 0.0 1000 20000 2000
            $null -eq $p.op } }
)
Test-MutantW 'span-uses-the-deeper-end' 'Get-HeadPlcAssistedRaisePlan' '$top = [Math]::Max([long]$span.from, [long]$span.to)' '$top = [Math]::Min([long]$span.from, [long]$span.to)' @(
    @{ name = 'raise-is-abs-max-S-T-less-the-margin'; run = {
            $cfg = ConvertFrom-Json -InputObject '{"abort_run_on_max_mm":2,"z_pulses_per_mm":100}'
            $p = Get-HeadPlcAssistedRaisePlan @{ rows = @(@{ n = 2; parked = $false; cv = $false; homed = $false; busy = $false; pending = $false }) } @{ '7' = @{ kind = 'move'; id = 7; axes = @(1); state = 'ACKED'; seq = 3; spans = @(@{ axis = 1; from = -1000; to = -3000 }) } } $cfg @() 0.0 1000 20000 2000
            [long]$p.raise['2'] -eq 800 } }
)
Test-MutantW 'undeclared-does-not-stop' 'Get-HeadPlcInitStop' 'if ($und.Count -eq 0) { return $null }' 'return $null' @(
    @{ name = 'an-undeclared-nozzle-stops-the-route'; run = { $o = Get-Case 'cold_partial'; $s = Get-HeadPlcInitStop $o.r 'Reset stopped before the gantry moved: '; ($null -ne $s) -and ($s.code -ceq 'nozzle_not_declared') } }
)
Test-MutantW 'boot-change-keeps-the-look' 'Update-HeadPlcR8Declared' '($boot -ne [long]$script:headPlcR8DeclBoot)' '($boot -eq [long]$script:headPlcR8DeclBoot)' @(
    @{ name = 'a-boot-change-clears-the-declaration'; run = {
            $script:headPlcR8Declared = $true; $script:headPlcR8DeclBoot = [long]1
            $r = Update-HeadPlcR8Declared @{ lost = $false; linkUp = $true; st = @{ fields = @{ boot = '2' } } }
            $ok = $r -and (-not $script:headPlcR8Declared)
            $script:headPlcR8Declared = $false; $script:headPlcR8DeclBoot = [long]-1
            $ok } }
)
Test-MutantW 'z-limit-widens' 'Get-HeadPlcZLimitDepth' 'if ($pd -lt $hd) {' 'if ($pd -gt $hd) {' @(
    @{ name = 'a-smaller-key-narrows-and-a-larger-one-does-not-widen'; run = {
            $a = Get-HeadPlcZLimitDepth (ConvertFrom-Json -InputObject '{"z_max_down_mm":30}') 42
            $b = Get-HeadPlcZLimitDepth (ConvertFrom-Json -InputObject '{"z_max_down_mm":60}') 42
            ($a.depth -eq 30) -and ($b.depth -eq 42) } }
)
Test-MutantW 'raise-set-ignored' 'Get-HeadPlcAutoRaisePlan' 'if (-not [bool]$r.raise) { continue }' '$null = 0' @(
    @{ name = 'only-the-raise-set-is-sent'; run = {
            $p = Get-HeadPlcAutoRaisePlan @{ rows = @(@{ n = 1; raise = $true; count = -500 }, @{ n = 2; raise = $false; count = 0 }) } 1000 20000 2000
            (Test-SameSet $p.nozzles @(1)) } }
)
Test-MutantW 'tick-overrides-a-valid-count' 'Invoke-HeadInitPlc' 'if ([bool]$row.known) { $byCount += $n; continue }' '$null = 0' @(
    @{ name = 'a-tick-on-a-valid-count-sends-no-SET_COUNT'; run = { $o = Get-Case 'tick_valid'; (Get-ReqCount $o 'SET_COUNT') -eq 0 } }
)
Test-MutantW 'raise-not-waited-for' 'Invoke-HeadInitPlc' '$w2 = Wait-HeadPlcInitMove ([long]$sub2.ticket) $gen ([long]$plan2.boundMs)' '$w2 = @{ how = ''ok''; state = ''DONE''; why = ''''; ticket = $null }' @(
    @{ name = 'the-valve-write-waits-for-the-raise'; run = { $o = Get-Case 'raise'; ($null -ne $o.moveEnd) -and ($null -ne $o.valveAt) -and ($o.valveAt -ge [double]$o.moveEnd) } }
)

# Step S14b: the checks of (J), each taken out in turn.
Test-MutantW 'drop-keeps-by-the-sequence' 'Invoke-HeadInitPlc' '(-not $dropPolicy) -and ($null -ne (Get-Command Get-HeadResetKeptNozzles' '($true) -and ($null -ne (Get-Command Get-HeadResetKeptNozzles' @(
    @{ name = 'drop-keeps-no-nozzle-by-the-sequences-own-rule'; run = { $o = Get-Case 'j_drop_stubkept'; $v = @(Get-ReqLines $o 'VALVE_SET'); ($v.Count -eq 1) -and ($v[0] -match 'mask=255 value=0$') } }
)
Test-MutantW 'drop-test-false' 'Invoke-HeadInitPlc' '$dropPolicy = ($res.valve_policy -ceq ''drop'')' '$dropPolicy = $false' @(
    @{ name = 'drop-keeps-no-nozzle-by-the-sequences-own-rule'; run = { $o = Get-Case 'j_drop_stubkept'; $v = @(Get-ReqLines $o 'VALVE_SET'); ($v.Count -eq 1) -and ($v[0] -match 'mask=255 value=0$') } }
    @{ name = 'the-step-text-says-drop-policy'; run = { $o = Get-Case 'j_drop_held'; $o.msg -match 'drop policy: no nozzle is kept open' } }
)
Test-MutantW 'policy-name-not-recorded' 'Invoke-HeadInitPlc' 'if ([bool]$vpol.ok) { $res.valve_policy = [string]$vpol.name }' '$null = 0' @(
    @{ name = 'the-result-names-the-policy'; run = { $o = Get-Case 'j_drop_held'; ([string]$o.r.valve_policy -ceq 'drop') } }
)
Test-MutantW 'drop-text-always' 'Invoke-HeadInitPlc' '$(if ($dropPolicy) { '' (drop policy: no nozzle is kept open)'' } else { '''' })' '('' (drop policy: no nozzle is kept open)'')' @(
    @{ name = 'hold-does-not-say-drop-policy'; run = { $o = Get-Case 'j_hold_held'; $o.msg -notmatch 'drop policy' } }
)
Test-MutantW 'step-names-no-kept-nozzle' 'Invoke-HeadInitPlc' '$keptText = ''; kept open: '' + (Get-HeadPlcNozzleListText $keptShown)' '$keptText = ''''' @(
    @{ name = 'the-step-text-names-the-nozzles-it-kept-open'; run = { $o = Get-Case 'j_hold_held'; $o.msg -match 'kept open: nozzles 1, 3' } }
)
Test-MutantW 'step-says-closed-the-vacuum' 'Invoke-HeadInitPlc' '''commanded closed and read back as off in the output image: the vacuum valves of ''' '''closed the vacuum of ''' @(
    @{ name = 'the-step-text-says-what-was-read-back'; run = { $o = Get-Case 'j_hold_held'; $o.msg -match 'read back as off in the output image' } }
)
Test-MutantW 'all-kept-says-nothing' 'Invoke-HeadInitPlc' '} elseif (@($keptShown).Count -gt 0) {' '} elseif ($false) {' @(
    @{ name = 'all-kept-names-the-nozzles'; run = { $o = Get-Case 'j_hold_allkept'; $o.msg -match 'no vacuum valve was commanded closed; kept open: nozzles 1, 2, 3, 4, 5, 6, 7, 8' } }
)
Test-MutantW 'kept-function-ignores-drop' 'Get-HeadResetKeptNozzles' 'if ($dropNow) { return @() }' '$null = 0' @(
    @{ name = 'drop-names-no-nozzle'; run = { $o = Get-Case 'j_kept_fn'; ($o['plc-sim/drop'] -ceq '') -and ($o['plc-bench/drop'] -ceq '') } }
)
Test-MutantW 'kept-function-always-drop' 'Get-HeadResetKeptNozzles' '$dropNow = [bool](Test-HeadPlcValveDrop)' '$dropNow = $true' @(
    @{ name = 'hold-and-vendor-name-the-held-nozzles'; run = { $o = Get-Case 'j_kept_fn'; ($o['plc-sim/hold'] -ceq '1,3') -and ($o['vendor-udp/drop'] -ceq '1,3') } }
)
Test-MutantW 'kept-function-guard-off' 'Get-HeadResetKeptNozzles' 'if ($null -ne ${function:Test-HeadPlcValveDrop}) {' 'if ($false) {' @(
    @{ name = 'drop-names-no-nozzle'; run = { $o = Get-Case 'j_kept_fn'; ($o['plc-sim/drop'] -ceq '') } }
)
Test-MutantW 'journal-row-drops-the-policy' 'New-HeadPlcInitJournalRow' 'valve_policy = [string]$res.valve_policy }' 'valve_policy = '''' }' @(
    @{ name = 'the-row-names-the-policy'; run = { $r = New-HeadPlcInitBase; $r.declared = @(2); $r.valve_policy = 'drop'; $w = New-HeadPlcInitJournalRow $r; ($null -ne $w) -and ([string]$w.data.valve_policy -ceq 'drop') } }
)
Test-MutantW 'status-block-without-the-policy' 'Get-HeadPlcStatusBlock' '$blk.valve_policy = Get-HeadPlcValvePolicyStatus $hl ([double](Get-MonoMs))' '$null = 0' @(
    @{ name = 'the-block-reads-the-policy-back'; run = { $o = Get-Case 'j_status'; ($o.hold.state -ceq 'readback') -and ($o.drop.state -ceq 'readback') -and ($o.mismatch_hold.state -ceq 'mismatch') } }
)

# ---- g1-50: the bounds of the raises ----
Test-MutantW 'margin-sign-flipped' 'Get-HeadPlcInitBoundMs' '$t = $t + $marginMs' '$t = $t - $marginMs' @(
    @{ name = 'a-raise-inside-its-bound-is-not-timed-out'; run = { $o = Get-Case 'raise_within'; $o.ok -and (Test-SameSet $o.raised @(1)) -and (-not [bool]$o.r.timed_out) } }
)
Test-MutantW 'bound-ignored-by-the-wait' 'Wait-HeadPlcInitMove' '$ms = [int][Math]::Min([long]$boundMs, [long]$script:HeadPlcInitMaxMs)' '$ms = [int][long]$script:HeadPlcInitMaxMs' @(
    @{ name = 'the-auto-raise-wait-ends-at-its-bound'; run = { $o = Get-Case 'raise_timeout'; [bool]$o.r.timed_out -and ($o.ms -lt 4000.0) } },
    @{ name = 'the-assisted-raise-wait-ends-at-its-bound'; run = { $o = Get-Case 'assist_timeout'; (@($o.assisted).Count -eq 0) } }
)
Test-MutantW 'timed-out-not-recorded' 'Invoke-HeadInitPlc' '$res.timed_out = ([string]$w2.how -ceq ''timeout'')' '$res.timed_out = $false' @(
    @{ name = 'the-result-and-the-row-carry-timed-out'; run = { $o = Get-Case 'raise_timeout'; [bool]$o.r.timed_out -and [bool]$o.r.journal.data.timed_out } }
)
Test-MutantW 'timed-out-raise-believed-done' 'Invoke-HeadInitPlc' 'if ([string]$w2.state -ceq ''DONE'') {' 'if ($true) {' @(
    @{ name = 'nothing-is-raised-when-the-bound-is-missed'; run = { $o = Get-Case 'raise_timeout'; (@($o.raised).Count -eq 0) -and [bool]$o.r.timed_out } }
)
Test-MutantW 'timed-out-assisted-raise-believed-done' 'Invoke-HeadInitPlc' 'if ([string]$w3.state -ceq ''DONE'') {' 'if ($true) {' @(
    @{ name = 'nothing-is-assisted-when-the-bound-is-missed'; run = { $o = Get-Case 'assist_timeout'; (@($o.assisted).Count -eq 0) } }
)

# The temporary directory of the model world and the end of the run.
try { Remove-HeadPlcSim } catch { }
try { Remove-Item -LiteralPath $simDir -Recurse -Force -ErrorAction Stop } catch { }
$script:headBackend = ''
'mutants: ' + $mutKilled + ' killed of ' + $mutTotal

"failures: $fails"
if ($fails -gt 0) { exit 1 }
exit 0
