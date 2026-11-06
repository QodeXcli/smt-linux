# Step S12 (docs/HEAD-BACKEND.md sections 8.1, 8.2 and 10): the cycle under the head PLC. Not a safety function. Sections (A) to (E) are step S12's
# and run on stubs. The model-clock half of the row (the fake sidecar on machine_sim's model clock, the count mirror into its lift model, tickets read
# by wait_z, and the cycle cases of section 9.3), which S12 recorded as NOT written, is step S12b's: sections (F) to (M) below, described in the comment
# block before section (F). That statement of S12 is superseded by docs/SAFETY-RESIDUALS.md, step S12b.
#
# WARNING: the standing residuals of docs/SAFETY-RESIDUALS.md hold. The E-stop is single-channel and needs a person, and it is the only stop known
# to reach all three controllers; there is no external device monitoring and no guard interlock; no controller or drive enforces a travel limit;
# racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a Z height is a belief. The checks here are host software. They
# stop a run from starting or going on. They do not stop a device, and they are not a measurement.
#
# What it checks, with the stubs named:
#   (A) static, on the text of cycle.ps1 and headplc.ps1: Resolve-RunRefusal maps a refusal's code before the text patterns and before the
#       head_needs_reset branch; cycle.ps1 names no function that headplc.ps1 defines (the isolation rule of section 9.4); the nozzle count
#       and the parked pair of headplc.ps1 are the ones cycle.ps1 copies.
#   (B) by value, Get-RunFaultForRefusalCode: each code of section 8.1 maps to its run fault, and every name it returns is on
#       Get-RunFaultCodes' list (the list the page is checked against).
#   (C) by value, Get-HeadNozzleMax, Get-RunPlanHeadParked and Test-RunPlanUnderPlc: 12 under vendor-udp and none under no backend, 8 and 5, 7
#       under plc-sim, plc-bench and refused alike (the house test), and the parked pair is equal to headplc.ps1's $script:HeadPlcParkedNozzles.
#   (D) by value, Get-RunPlanHeadProblem with Get-HeadBoardProblem and Get-BoardPortProblem stubbed: under plc it returns the board's answer and
#       calls no port check; a failure to read it is a problem, never a pass; under refused it sends nothing and answers a refusal text.
#   (E) mutants, each in a child scope: the link line of Get-RunFaultForRefusalCode and the plc branch of Get-RunPlanHeadProblem are each
#       shown to be caught by the check that exists for them. A mutant that survives fails the test.
#
# Run it as the other PowerShell tests run:
#   pwsh -NoProfile -File scripts/test_head_plc_cycle.ps1
# Windows PowerShell 5.1 is not checked by running here; the code is written to its rules (no ternary, no null-conditional, no pipeline chains).

$Root = Split-Path -Parent $PSScriptRoot
$fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { '  ok    ' + $what } else { 'FAIL  ' + $what; $script:fails = $script:fails + 1 }
}

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource $Root
$cyclePath = Join-Path $Root 'cycle.ps1'
$headPath = Join-Path $Root 'headplc.ps1'
$cycleText = [System.IO.File]::ReadAllText($cyclePath)
$headText = [System.IO.File]::ReadAllText($headPath)

# The functions under test, taken from cycle.ps1 by the loader (the real code, not a copy).
$fnNames = @('Get-RunFaultForRefusalCode', 'Get-HeadNozzleMax', 'Get-RunPlanHeadParked', 'Test-RunPlanUnderPlc', 'Get-RunPlanHeadProblem', 'Get-RunFaultCodes', 'Get-RunPlanCodes')
$fnText = Get-ServerFunctionText $srv $fnNames
. ([scriptblock]::Create($fnText))

# The stubs. Get-HeadBoardProblem is the board's own answer under plc (webui-server.ps1), and Get-BoardPortProblem is the vendor path's port check;
# the counters show which one a call reached. Get-MonoMs is the server's clock.
$script:boardCalls = 0
$script:boardAnswer = 'head_plc_link_down: stub answer'
$script:boardThrows = $false
$script:portCalls = 0
function Get-HeadBoardProblem {
    $script:boardCalls = $script:boardCalls + 1
    if ($script:boardThrows) { throw 'stub failure' }
    return [string]$script:boardAnswer
}
function Get-BoardPortProblem([string]$ip) { $script:portCalls = $script:portCalls + 1; return '' }
function Get-MonoMs { return [double]1000 }

# ============ (A) static ============
try {
    $resolveText = Get-ServerFunctionText $srv @('Resolve-RunRefusal')
    $iCode = $resolveText.IndexOf('Get-RunFaultForRefusalCode $code')
    # The branch itself, not the word: the word also stands in the comment above the mapping.
    $iHeadNeeds = $resolveText.IndexOf('elseif ([bool]$machineState.head_needs_reset)')
    $iZmcRefused = $resolveText.IndexOf("'ZMC refused*'")
    Check (($iCode -gt 0) -and ($iCode -lt $iHeadNeeds) -and ($iCode -lt $iZmcRefused)) '(A) Resolve-RunRefusal maps the code before the text patterns and before the head_needs_reset branch'
    Check ($resolveText.IndexOf("if (`$code -ceq 'gantry_token') { `$fc = 'op_refused' }") -lt 0) '(A) the old gantry_token line that mapped to op_refused is gone'

    $names = @()
    $tk = $null; $er = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($headPath, [ref]$tk, [ref]$er)
    foreach ($f in @($ast.FindAll({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))) { $names += [string]$f.Name }
    $named = @($names | Where-Object { $cycleText -match ('(?i)\b' + [regex]::Escape($_) + '\b') })
    Check ($named.Count -eq 0) ('(A) cycle.ps1 names no function headplc.ps1 defines (the isolation rule; ' + $names.Count + ' names checked; hits: ' + ($named -join ', ') + ')')

    $hpPark = [regex]::Match($headText, '\$script:HeadPlcParkedNozzles\s*=\s*@\(\s*5\s*,\s*7\s*\)')
    Check $hpPark.Success '(A) headplc.ps1 still defines the parked pair as @(5, 7), which Get-RunPlanHeadParked copies'
} catch {
    'FAIL  (A) the static checks threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (B) Get-RunFaultForRefusalCode ============
$codeCases = @(
    @('gantry_token', 'gantry_token'),
    @('head_plc_link_down', 'head_plc_link'),
    @('head_plc_contract', 'head_plc_link'),
    @('head_plc_stop_leg_down', 'head_plc_link'),
    @('head_plc_reconnect_busy', 'head_plc_link'),
    @('head_plc_fault', 'head_plc_fault'),
    @('head_plc_pulse_engine', 'head_plc_fault'),
    @('head_plc_watchdog', 'head_plc_fault'),
    @('head_plc_nak_busy', 'head_plc_refused'),
    @('head_plc_no_blow', 'head_plc_refused'),
    @('head_plc_hb_not_reaching', 'head_plc_refused'),
    @('head_plc_link_downx', 'head_plc_refused'),
    @('op_refused', ''),
    @('zmc_move_refused', ''),
    @('', '')
)
$faultList = @((Get-RunFaultCodes).faults)
foreach ($c in $codeCases) {
    $got = Get-RunFaultForRefusalCode ([string]$c[0])
    Check ($got -ceq [string]$c[1]) ("(B) code '" + $c[0] + "' maps to '" + $c[1] + "' (got '" + $got + "')")
}
foreach ($n in @('gantry_token', 'head_plc_link', 'head_plc_refused', 'head_plc_fault')) {
    Check ($faultList -contains $n) ("(B) the run fault '" + $n + "' is on Get-RunFaultCodes' list")
}

# ============ (C) the head's count, its parked pair and the facts' PLC flag ============
$script:headBackend = ''
Check ((Get-HeadNozzleMax) -eq 12) '(C) Get-HeadNozzleMax is 12 with no backend'
$script:headBackend = 'vendor-udp'
Check ((Get-HeadNozzleMax) -eq 12) '(C) Get-HeadNozzleMax is 12 under vendor-udp'
foreach ($b in @('plc-sim', 'plc-bench', 'plc-t13', 'refused')) {
    $script:headBackend = $b
    Check ((Get-HeadNozzleMax) -eq 8) ("(C) Get-HeadNozzleMax is 8 under " + $b)
}
$script:headBackend = ''
Check (@(Get-RunPlanHeadParked).Count -eq 0) '(C) no parked nozzles with no backend'
$script:headBackend = 'vendor-udp'
Check (@(Get-RunPlanHeadParked).Count -eq 0) '(C) no parked nozzles under vendor-udp'
$script:headBackend = 'plc-sim'
$parkedNow = @(Get-RunPlanHeadParked)
Check (($parkedNow.Count -eq 2) -and ($parkedNow[0] -eq 5) -and ($parkedNow[1] -eq 7)) '(C) the parked pair under plc-sim is 5 and 7 (decision 17, option A)'
Check (-not (Test-RunPlanUnderPlc $null)) '(C) Test-RunPlanUnderPlc is false for no facts'
Check (-not (Test-RunPlanUnderPlc @{})) '(C) ... and false for facts with no head_backend (every older fixture)'
Check (-not (Test-RunPlanUnderPlc @{ head_backend = 'vendor-udp' })) '(C) ... and false under vendor-udp'
Check (-not (Test-RunPlanUnderPlc @{ head_backend = '' })) '(C) ... and false for an empty name'
Check (Test-RunPlanUnderPlc @{ head_backend = 'plc-sim' }) '(C) ... and true for plc-sim'
$script:headBackend = ''

# ============ (D) Get-RunPlanHeadProblem ============
$script:headBackend = 'plc-sim'
$script:boardCalls = 0; $script:portCalls = 0; $script:boardThrows = $false
$script:boardAnswer = 'head_plc_link_down: the head PLC link is down (no fresh status)'
$pa = [string](Get-RunPlanHeadProblem)
Check ($pa -ceq 'head_plc_link_down: the head PLC link is down (no fresh status)') '(D) under plc the head problem is the board answer, as given'
Check (($script:boardCalls -eq 1) -and ($script:portCalls -eq 0)) '(D) under plc it asks the board answer once and calls no port check (nothing is sent)'
$script:boardAnswer = ''
Check ([string](Get-RunPlanHeadProblem) -eq '') '(D) under plc an empty answer is no problem'
$script:boardThrows = $true
$pb = [string](Get-RunPlanHeadProblem)
Check ($pb.StartsWith('the head PLC link problem could not be read')) '(D) a failure to read the answer is a problem, never a pass'
$script:boardThrows = $false
$script:headBackend = 'refused'
$script:boardCalls = 0; $script:portCalls = 0
$pr = [string](Get-RunPlanHeadProblem)
Check ($pr.StartsWith('head_backend_refused:')) '(D) under refused the problem is a refusal text, not the vendor ping'
Check (($script:boardCalls -eq 0) -and ($script:portCalls -eq 0)) '(D) under refused it calls neither the board answer nor the port check'
$script:headBackend = ''

# ============ (E) mutants: each must be caught by the check that exists for it ============
$mutTotal = 0
$mutKilled = 0
# A mutant is a copy of one function with one line changed. The probe (a check of its own) must pass on the unchanged function and must fail on
# the copy; a mutant the probe still passes on survives, and a probe that fails on the unchanged function is itself a failure.
function Test-Mutant([string]$label, [string]$fnName, [string]$from, [string]$to, [scriptblock]$probe) {
    $script:mutTotal = $script:mutTotal + 1
    $orig = Get-ServerFunctionText $srv @($fnName)
    if ($orig.IndexOf($from) -lt 0) { 'FAIL  (E) mutant ' + $label + ': its source text is not in ' + $fnName; $script:fails = $script:fails + 1; return }
    $mut = $orig.Replace($from, $to)
    $origHeld = & { . ([scriptblock]::Create($orig)); [bool](& $probe) }
    if (-not $origHeld) { 'FAIL  (E) mutant ' + $label + ': the probe fails on the unchanged ' + $fnName; $script:fails = $script:fails + 1; return }
    $mutHeld = & { . ([scriptblock]::Create($mut)); [bool](& $probe) }
    if (-not $mutHeld) { '  ok    (E) mutant ' + $label + ' is killed'; $script:mutKilled = $script:mutKilled + 1 }
    else { 'FAIL  (E) mutant ' + $label + ' survives: its check passed on the mutated code'; $script:fails = $script:fails + 1 }
}
Test-Mutant 'link-line' 'Get-RunFaultForRefusalCode' "return 'head_plc_link' }" "return 'head_plc_refused' }" { (Get-RunFaultForRefusalCode 'head_plc_link_down') -ceq 'head_plc_link' }
Test-Mutant 'gantry-token-line' 'Get-RunFaultForRefusalCode' "if (`$code -ceq 'gantry_token') { return 'gantry_token' }" "" { (Get-RunFaultForRefusalCode 'gantry_token') -ceq 'gantry_token' }
Test-Mutant 'plc-branch' 'Get-RunPlanHeadProblem' "if ([string]`$script:headBackend -and [string]`$script:headBackend -cne 'vendor-udp') {" "if (`$false) {" { $script:headBackend = 'plc-sim'; $script:boardAnswer = 'head_plc_link_down: stub answer'; ([string](Get-RunPlanHeadProblem)) -ceq 'head_plc_link_down: stub answer' }
Test-Mutant 'count-8' 'Get-HeadNozzleMax' "return 8 }" "return 12 }" { $script:headBackend = 'plc-sim'; (Get-HeadNozzleMax) -eq 8 }
$script:headBackend = ''
$script:headBackend = ''

# =====================================================================================================================================
# Step S12b: the model-clock half of the row (docs/HEAD-BACKEND.md section 9.3; docs/SAFETY-RESIDUALS.md, 2026-11-04, step S12b).
# From here on the file runs the REAL server functions, the real tick, the real executor and the real HL1 parser on machine_sim's model clock, with
# the fake sidecar of scripts/sim/head_plc_sim.ps1 in place of the socket. The world is brought up under vendor-udp (Reset-SimWorld) and then
# switched to plc-sim, because the PLC arm sequence is not written (so a PLC world here is "always armed", and that is the fake's word, not a fact).
#   (F)  the fake itself: what it is (a text check, with mutants), that the link comes up on it, that a Z ticket walks SUBMITTED, QUEUED, WRITING,
#        ACKED and is DONE only through ST and only when the move has run its time, and that machine_sim's head model receives NO frame of the
#        motion path (a stop's 106r is the one frame the stop core still sends, and it is told apart);
#   (G)  the executor on the model clock: a one-part air run completes; Move-NozzleZ returns before the PLC has acknowledged; the next Z waits for
#        DONE; a REFUSED, an EXPIRED and a LOST ticket each end the run with head_plc_refused; the gantry move stays current on 'pending'; the
#        vacuum VALVE_SET is queued before the Z MOVE (FIFO order, no gap);
#   (H)  the count mirror: a Z left down while G is granted by a BROKEN arbiter is a drag in machine_sim, the honest arbiter refuses G for it, and
#        with the mirror cut out of the fake there is no drag (so it is the mirror that carries the proof);
#   (I)  by value, Get-HeadPlcZWaitState and Get-NozzleZWaitState: each state of the ticket table, fail closed, nothing read under vendor-udp;
#   (J)  the vendor branch of wait_z is unchanged (text pin and by value), and a mutant that drops its backend test is caught;
#   (K)  the static call graph of Step-Run (leaving out the blocks Start-GantryMoveTo guards with $raiseFirst) reaches no Test-StopRequested,
#        Step-HeadPlcLink, Request-GantryToken or Wait-* function, and no Start-GantryMoveTo call in it passes $raiseFirst;
#   (L)  head_needs_reset under a head PLC backend (section 4.1): Get-HeadPlcResetNeed by value for each cause, in the world for BOOT_COUNT, a
#        latched state, a fault and an unhomed nozzle, and every caller that was changed against the vendor text, which is unchanged;
#   (M)  KNOWN GAPS the world showed (not requirements, pinned so that a later step moves them with its code): a pick-mode run faults at its first
#        vacuum-off, and an air run with an R turn is refused at the Z down that follows it.
# Every check that guards a defect has a mutant that it kills; a mutant that survives fails the test. The mutants are copies of one function
# with one change, run in a child scope; the probe is run on the unchanged function first and must hold there.
# S12's own checks (A) to (E) above are not repeated: the code-first Resolve-RunRefusal mapping is (A) and (B), and the plan check's blow rule
# (head_plc_no_blow, a blow plan refused before start) is checked in scripts/test_run_plan.ps1 (5b).
#
# WARNING: the fake is the AUTHOR'S MODEL of the sidecar and of the PLC behind it (its header says so), and machine_sim is the author's model of the
# machine. A green run says the host does what it is written to do against those models. It measures nothing about the PLC, a lift or a nozzle, and
# it is not a safety function. The standing residuals hold: the E-stop is single-channel and needs a person; there is no external device monitoring
# (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the vendor boards acknowledge
# nothing; the effect of 106r on a Z lift is unproven; residual 8 (a stop accepted by two of three controllers) is open. Not verified: Windows
# PowerShell 5.1, and anything on the machine. Nothing here sends to a machine address.
# =====================================================================================================================================

$ErrorActionPreference = 'Stop'
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
[System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')

# Board addresses that are not on this network (TEST-NET-1) and the ZMC's loopback: nothing is ever contacted, the simulator replaces every sender.
$HeadIp = '192.0.2.2'; $GantryIp = '192.0.2.1'; $ZmcIp = '127.0.0.1'; $controllerConnected = $true
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
. $headPath
. ([scriptblock]::Create((Get-ServerAssignText $srv @('script:gantryMotionVerbPattern'))))
$simDir = Join-Path ([System.IO.Path]::GetTempPath()) ('hpcycle-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $simDir | Out-Null
. (Join-Path $PSScriptRoot 'sim/machine_sim.ps1')
$script:fakePath = Join-Path $PSScriptRoot 'sim/head_plc_sim.ps1'
. $script:fakePath

# ---- the harness: a case is a world and a run, taken once and read by the checks and again, with a mutant in the scope, by the probes ----
$script:inMutant = $false
$script:caseCache = @{}
$script:caseDefs = @{}
$script:tkSeen = @{}
$script:tkTrail = New-Object System.Collections.ArrayList
$script:zCalls = New-Object System.Collections.ArrayList
$script:opTrail = New-Object System.Collections.ArrayList

# The model time each ticket of the link first showed each state at (the tick samples it, so it is as fine as the tick).
function Watch-PlcTickets {
    $hl = $script:headLink
    if (($null -eq $hl) -or ($null -eq $hl.tickets)) { return }
    foreach ($k in @($hl.tickets.Keys)) {
        $s = [string]$hl.tickets[$k].state
        if ((-not $script:tkSeen.ContainsKey($k)) -or ([string]$script:tkSeen[$k] -cne $s)) {
            $script:tkSeen[$k] = $s
            [void]$script:tkTrail.Add(@{ id = [long]$k; state = $s; at = [double][MachineSim]::Now })
        }
    }
}
$script:origInvokeSimTick = ${function:Invoke-SimTick}
function Invoke-SimTick { & $script:origInvokeSimTick; Watch-PlcTickets }

# Move-NozzleZ is the primitive the executor calls for a Z op. This wrapper records, for each call, the model time before and after (a submit that
# waited would show it), the answer, and the ticket the call made (only when it made a new REQ), with that ticket's state at return.
$script:origMoveNozzleZ = ${function:Move-NozzleZ}
function Move-NozzleZ([int]$noz, [int]$steps) {
    $t0 = [double][MachineSim]::Now
    $rq0 = -1
    if ($null -ne $script:hpsim) { $rq0 = @(Get-HeadPlcSimReqs).Count }
    $res = & $script:origMoveNozzleZ $noz $steps
    $t1 = [double][MachineSim]::Now
    $tid = [long]0
    $st = ''
    if (($null -ne $script:hpsim) -and (@(Get-HeadPlcSimReqs).Count -gt $rq0) -and ($null -ne $script:headPlcZTicket) -and $script:headPlcZTicket.ContainsKey([string]$noz)) {
        $tid = [long]$script:headPlcZTicket[[string]$noz]
        $tk = $script:headLink.tickets[[string]$tid]
        if ($null -ne $tk) { $st = [string]$tk.state }
    }
    [void]$script:zCalls.Add(@{ noz = $noz; steps = $steps; t0 = $t0; t1 = $t1; res = [string]$res; ticket = $tid; state = $st })
    return $res
}

# A world under the fake: brought up under vendor-udp by machine_sim, then switched. $simOpts is Reset-SimWorld's, $plcOpts is Install-HeadPlcSim's.
function New-PlcWorld([hashtable]$simOpts = @{}, [hashtable]$plcOpts = @{}) {
    Remove-HeadPlcSim
    Reset-SimWorld $simOpts
    Install-HeadPlcSim $plcOpts
    $script:tkSeen = @{}
    $script:tkTrail.Clear(); $script:zCalls.Clear(); $script:opTrail.Clear()
    $script:runOpHook = {
        param($r, $op)
        [void]$script:opTrail.Add(@{ k = [string]$op.k; n = [int]$op.n; at = [double][MachineSim]::Now; reqs = @(Get-HeadPlcSimReqs).Count })
    }
    Invoke-SimTicks 6
}

# One case: its definition is run once and kept; under a mutant (the probe of Test-MutantW) it is run again in the mutant's scope and not kept.
function Get-Case([string]$name) {
    if ((-not $script:inMutant) -and $script:caseCache.ContainsKey($name)) { return $script:caseCache[$name] }
    $v = & $script:caseDefs[$name]
    if (-not $script:inMutant) { $script:caseCache[$name] = $v }
    return $v
}

# The text of a function from whichever file has it: the server's two, the fake or headplc.ps1 (the fake first: it replaces two of headplc.ps1's
# functions, Send-HeadLinkLine and Read-HeadLinkLines, and the copy that runs in a world is the fake's).
function Get-FunctionTextAny([string]$name) {
    $map = Get-ServerFunctionAsts $srv
    if ($map.ContainsKey($name)) { return [string]$map[$name].ast.Extent.Text }
    foreach ($p in @($script:fakePath, $headPath)) {
        $tk = $null; $er = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tk, [ref]$er)
        $hit = @($ast.FindAll({ param($a) ($a -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($a.Name -ceq $name) }, $true))
        if ($hit.Count -eq 1) { return [string]$hit[0].Extent.Text }
    }
    throw ('function ' + $name + ' is in none of the files')
}

# A mutant of one function, with each of its probes. A probe is @{ name; run } and its run answers $true when the check it stands for holds. The
# unchanged function must hold every probe; the mutant must break each one (a probe that throws under the mutant is counted as broken, and said).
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
        $origHeld = [bool](& $pr.run)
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

# Wait for one ticket of the link to be DONE, on the model clock. Returns whether it was.
function Wait-PlcTicketDone([long]$tid, [int]$maxTicks = 120) {
    return (Invoke-SimUntil { ($null -ne $script:headLink.tickets[[string]$tid]) -and ([string]$script:headLink.tickets[[string]$tid].state -ceq 'DONE') } $maxTicks)
}

# The executor's token request, stepped on ticks, until it answers held or refused (or maxTicks pass). Returns the last answer.
function Step-PlcToken([int]$maxTicks = 60) {
    $op = @{ token_denied_ms = $null }
    $st = ''
    for ($i = 0; $i -lt $maxTicks; $i++) {
        $st = [string](Step-GantryTokenRequest $op)
        if (($st -ceq 'held') -or ($st -ceq 'refused')) { break }
        Invoke-SimTick
    }
    return $st
}

# What the checks read of a run: its end, the REQs the fake received with the model time the PLC finished each move, the fake's own words, the
# ticket trail, the Z calls and the ops, the head model's frames (all, and all but a stop's 106r) and what machine_sim's monitors saw.
function Get-PlcRunSummary {
    $r = $script:run
    $reqs = @(Get-HeadPlcSimReqs)
    $ends = @{}
    foreach ($q in $reqs) { $ends[[string]$q.id] = (Get-HeadPlcSimMoveEnd ([long]$q.id)) }
    $nonStop = @([MachineSim]::Timeline | Where-Object { ($_.Link -ceq 'head') -and ($_.Text -cne '106r') }).Count
    return @{
        state = [string]$r.state; code = [string]$r.why.code; msg = [string]$r.why.msg; done = [int]$r.done; total = [int]$r.total
        reqs = $reqs; ends = $ends; out = @(Get-HeadPlcSimOutLog); rx = @(Get-HeadPlcSimRx); rxAt = @(Get-HeadPlcSimRxAt)
        trail = @($script:tkTrail.ToArray()); zCalls = @($script:zCalls.ToArray()); ops = @($script:opTrail.ToArray())
        headFrames = (Get-HeadPlcSimHeadFrames); nonStop = $nonStop; violations = @(Get-SimViolations)
        zmcMoveAt = (Get-SimEventAt 'zmc' '^MOVE\(')
    }
}

# The model time of the first event of a link whose text matches (case-sensitive), or -1.
function Get-SimEventAt([string]$link, [string]$regex) {
    $i = [int][MachineSim]::Find($link, $regex, 0)
    if ($i -lt 0) { return [double]-1.0 }
    return [double][MachineSim]::Timeline[$i].At
}

function Start-PlcAirRun([int]$parts = 1) {
    [void](Start-SimRun (New-SimPlan 1 $parts 4 $false 'air' 'off'))
    return (Wait-SimRunEnd 3000)
}

# The in-flight states of a ticket: a Z op has returned while the ticket is in one of them, never in DONE.
$script:inFlightStates = @('SUBMITTED', 'QUEUED', 'WRITING', 'ACKED')

# ---- the cases ----
$script:caseDefs['base'] = {
    New-PlcWorld
    Invoke-SimTicks 10
    return @{
        backend = [string]$script:headBackend; linkUp = [bool]$script:headLink.linkUp; problem = [string](Get-HeadBoardProblem)
        state = [string]$script:headLink.st.fields.state; ageMs = [double]$script:headLink.st.ageMs
        leases = @((Get-HeadPlcSimRx) | Where-Object { $_ -clike 'LEASE *' })
        headFrames = (Get-HeadPlcSimHeadFrames); nonStop = @([MachineSim]::Timeline | Where-Object { ($_.Link -ceq 'head') -and ($_.Text -cne '106r') }).Count
    }
}
$script:caseDefs['walk'] = {
    New-PlcWorld
    $res = Move-NozzleZ 1 1500
    $tid = [long]$script:headPlcZTicket['1']
    $w0 = (Get-NozzleZWaitState 1).state
    Invoke-SimTicks 8
    $w1 = (Get-NozzleZWaitState 1).state
    $s1 = [string]$script:headLink.tickets[[string]$tid].state
    $done = Wait-PlcTicketDone $tid 120
    $wEnd = (Get-NozzleZWaitState 1).state
    $z0 = ([string]$script:headLink.st.fields.z).Split(':')[0]
    return @{
        res = [string]$res; tid = $tid; done = $done; w0 = [string]$w0; w1 = [string]$w1; s1 = $s1; wEnd = [string]$wEnd; z0 = $z0
        out = @(Get-HeadPlcSimOutLog); trail = @($script:tkTrail.ToArray()); end = (Get-HeadPlcSimMoveEnd $tid)
        liftMm = [double][MachineSim]::TrueZ(1); calls = @($script:zCalls.ToArray())
        headFrames = (Get-HeadPlcSimHeadFrames); nonStop = @([MachineSim]::Timeline | Where-Object { ($_.Link -ceq 'head') -and ($_.Text -cne '106r') }).Count
    }
}
$script:caseDefs['air_ok'] = { New-PlcWorld; $ended = Start-PlcAirRun 1; $s = Get-PlcRunSummary; $s.ended = $ended; return $s }
$script:caseDefs['refuse'] = { New-PlcWorld; Set-HeadPlcSimRefuseNext 'limit'; $ended = Start-PlcAirRun 1; $s = Get-PlcRunSummary; $s.ended = $ended; return $s }
$script:caseDefs['expire'] = { New-PlcWorld; Set-HeadPlcSimExpireNext $true; $ended = Start-PlcAirRun 1; $s = Get-PlcRunSummary; $s.ended = $ended; return $s }
$script:caseDefs['lost'] = { New-PlcWorld; Set-HeadPlcSimLostNext $true; $ended = Start-PlcAirRun 1; $s = Get-PlcRunSummary; $s.ended = $ended; return $s }
$script:caseDefs['pick'] = {
    New-PlcWorld @{ pick = $true }
    [void](Start-SimRun (New-SimPlan 1 1 4 $false 'pick_to_reject' 'off'))
    $ended = Wait-SimRunEnd 3000
    $s = Get-PlcRunSummary
    $s.ended = $ended
    return $s
}
$script:caseDefs['air_r'] = { New-PlcWorld; $ended = Start-PlcAirRun 2; $s = Get-PlcRunSummary; $s.ended = $ended; return $s }

# The drag world: the surface is 12 mm deeper than the air worlds', so a nozzle 15 mm down is below the travel clear height and neither crashes nor
# hovers. The Z goes down through the real primitive, and then a gantry MOVE is tried twice with a raw ZMC call, which is what the backstop of
# Zmc-Exec judges: first with the honest arbiter (G is refused for a nozzle that is down), then with the fake's BROKEN arbiter (G granted regardless).
function Invoke-DragCase([bool]$mirror, [bool]$zUpFirst) {
    New-PlcWorld @{ boardDepthShift = 12.0 }
    Set-HeadPlcSimMirror $mirror
    $res = Move-NozzleZ 1 1500
    $tid = [long]$script:headPlcZTicket['1']
    $doneDown = Wait-PlcTicketDone $tid 120
    $zDown = [double][MachineSim]::TrueZ(1)
    $upDone = $true
    if ($zUpFirst) {
        [void](Move-NozzleZ 1 -1500)
        $tidUp = [long]$script:headPlcZTicket['1']
        $upDone = Wait-PlcTicketDone $tidUp 120
    }
    $zBefore = [double][MachineSim]::TrueZ(1)
    $tokHonest = Step-PlcToken 60
    $whyHonest = [string](Get-GantryTokenLastDenyWhy)
    $rawA = $null; $refusedA = ''; $moveSeenA = $false
    if ($tokHonest -cne 'held') {
        [void](Zmc-Exec 'BASE(0)')
        $rawA = Zmc-Exec 'MOVE(5000)'
        $refusedA = [string]$script:zmcLast.refused
        $moveSeenA = ([MachineSim]::Find('zmc', '^MOVE\(5000\)', 0) -ge 0)
        Invoke-SimTicks 6
    } else {
        [void](Zmc-Exec 'BASE(0)')
        [void](Zmc-Exec 'MOVE(5000)')
        $moveSeenA = ([MachineSim]::Find('zmc', '^MOVE\(5000\)', 0) -ge 0)
        Invoke-SimTicks 6
    }
    $dragHonest = @(Get-SimViolations 'drag').Count
    $tokBroken = ''
    $dragBroken = $dragHonest
    $moveSeenB = $moveSeenA
    if ($tokHonest -cne 'held') {
        Set-HeadPlcSimBrokenArbiter $true
        $tokBroken = Step-PlcToken 60
        if ($tokBroken -ceq 'held') {
            [void](Zmc-Exec 'BASE(0)')
            [void](Zmc-Exec 'MOVE(5000)')
            $moveSeenB = ([MachineSim]::Find('zmc', '^MOVE\(5000\)', 0) -ge 0)
            Invoke-SimTicks 6
            $dragBroken = @(Get-SimViolations 'drag').Count
        }
    }
    return @{
        res = [string]$res; doneDown = $doneDown; upDone = $upDone; zDown = $zDown; zBefore = $zBefore
        tokHonest = $tokHonest; whyHonest = $whyHonest; rawA = $rawA; refusedA = $refusedA; moveSeenA = $moveSeenA; dragHonest = $dragHonest
        tokBroken = $tokBroken; moveSeenB = $moveSeenB; dragBroken = $dragBroken
        nonStop = @([MachineSim]::Timeline | Where-Object { ($_.Link -ceq 'head') -and ($_.Text -cne '106r') }).Count
    }
}
$script:caseDefs['drag'] = { return (Invoke-DragCase $true $false) }
$script:caseDefs['drag_up'] = { return (Invoke-DragCase $true $true) }
$script:caseDefs['drag_nomirror'] = { return (Invoke-DragCase $false $false) }

# Regression review rank 18 (sim-contract-03, docs/SAFETY-RESIDUALS.md, 2026-11-06, "regression review fixes: tests"): the case review item 5 was written for. The server asks for G and is granted
# it; then it forgets the grant (the state is reset, as a lost link resets it: Reset-GantryTokenState) while the sidecar keeps G; and a refusal is live in the sidecar (here the
# sidecar's own suspect mask names axis 0, which GantryArbiter._homed reads as not up). The executor's next TOK is answered by the real arbiter with DENY and G stays held there; the server
# must hold no token, so the Zmc-Exec backstop holds a raw MOVE back. The fake used to answer GRANT whenever G was held, so the server believed it held G and the MOVE went out.
$script:caseDefs['tok_forgot'] = {
    New-PlcWorld
    $r = @{}
    $r.first = Step-PlcToken 60
    $r.serverHeldFirst = [bool](Test-GantryTokenHeld)
    $r.fakeHeldFirst = [bool]$script:hpsim.held
    $r.gepochFirst = [long]$script:hpsim.gepoch
    Reset-GantryTokenState
    $r.serverHeldAfterReset = [bool](Test-GantryTokenHeld)
    $r.fakeHeldAfterReset = [bool]$script:hpsim.held
    Set-HeadPlcSimSuspectLost 1
    $r.second = Step-PlcToken 40
    $r.why = [string](Get-GantryTokenLastDenyWhy)
    $r.serverHeld = [bool](Test-GantryTokenHeld)
    $r.fakeHeld = [bool]$script:hpsim.held
    $r.gepochNow = [long]$script:hpsim.gepoch
    $r.denies = @((Get-HeadPlcSimOutLog) | Where-Object { ([string]$_.text) -clike 'DENY *' }).Count
    [void](Zmc-Exec 'BASE(0)')
    $r.raw = Zmc-Exec 'MOVE(5000)'
    $r.refused = [string]$script:zmcLast.refused
    $r.moveSeen = ([MachineSim]::Find('zmc', '^MOVE\(5000\)', 0) -ge 0)
    Invoke-SimTicks 6
    $r.drag = @(Get-SimViolations 'drag').Count
    return $r
}

# ============ (F) the fake, the link and the ticket walk ============
try {
    $ftext = [System.IO.File]::ReadAllText($script:fakePath)
    $fbytes = [System.IO.File]::ReadAllBytes($script:fakePath)
    $fbom = (($fbytes.Length -ge 3) -and ($fbytes[0] -eq 0xEF) -and ($fbytes[1] -eq 0xBB) -and ($fbytes[2] -eq 0xBF))
    $fhigh = @($fbytes | Where-Object { $_ -gt 127 }).Count
    Check (($fhigh -eq 0) -or $fbom) '(F) scripts/sim/head_plc_sim.ps1 is plain ASCII (or has a UTF-8 BOM), so Windows PowerShell 5.1 reads it as written'
    Check (-not ($fbytes -contains 13)) '(F) it has LF line ends only'
} catch {
    'FAIL  (F) the fake could not be read: ' + $_.Exception.Message
    $fails = $fails + 1
}

# The text check of the fake: it says what it is, says what it is not, restates the residuals and opens no socket and no process. A pure function of
# the text, so that a mutant of the text can be put through it.
function Get-FakeTextProblems([string]$t) {
    $p = New-Object System.Collections.ArrayList
    if ($t.IndexOf("AUTHOR'S MODEL") -lt 0) { [void]$p.Add("the header does not say it is the AUTHOR'S MODEL") }
    if ($t.IndexOf('NOT head_link_service.py') -lt 0) { [void]$p.Add('the header does not say it is NOT head_link_service.py') }
    foreach ($w in @('single-channel', 'external device monitoring', 'guard interlock', 'racking', 'acknowledge nothing', 'residual 8')) {
        if ($t.IndexOf($w) -lt 0) { [void]$p.Add('the header does not restate the residual: ' + $w) }
    }
    if ($t -match '(?i)System\.Net\.|Net\.Sockets|TcpClient|UdpClient|Start-Process|Test-Connection|Invoke-WebRequest|Invoke-RestMethod') { [void]$p.Add('it names a network or process API') }
    if ($t -match '\?\.|\?\?') { [void]$p.Add('it uses a null-conditional or null-coalescing operator (not in Windows PowerShell 5.1)') }
    return @($p.ToArray())
}
Check ((@(Get-FakeTextProblems $ftext)).Count -eq 0) ('(F) the fake says it is the author''s model and not the sidecar, restates the residuals and opens no socket (problems: ' + ((@(Get-FakeTextProblems $ftext)) -join '; ') + ')')
$mutTotal = $mutTotal + 3
foreach ($m in @(
    @('no-author-header', $ftext.Replace("AUTHOR'S MODEL", 'model')),
    @('opens-a-socket', ($ftext + "`n" + '$x = New-Object System.Net.Sockets.TcpClient' + "`n")),
    @('drops-a-residual', $ftext.Replace('racking', 'a thing'))
)) {
    if ((@(Get-FakeTextProblems ([string]$m[1]))).Count -gt 0) { '  ok    (mutant) fake-text / ' + $m[0] + ' is killed'; $mutKilled = $mutKilled + 1 }
    else { 'FAIL  (mutant) fake-text / ' + $m[0] + ' survives'; $fails = $fails + 1 }
}

try {
    $b = Get-Case 'base'
    Check ($b.backend -ceq 'plc-sim') '(F) the world runs under plc-sim after Install-HeadPlcSim'
    Check ($b.linkUp -and ($b.problem -ceq '')) ('(F) the link is up and the real Get-HeadBoardProblem has no problem on the fake''s ST (problem: ''' + $b.problem + ''')')
    Check (($b.state -ceq 'ARMED') -and ($b.ageMs -lt 300.0)) '(F) the newest ST is the fake''s, fresh by the server''s own staleness rule'
    Check (($b.leases.Count -ge 2) -and ($b.leases[0] -like '*fit=255*') -and ($b.leases[0] -like '*r8ok=1*')) '(F) the server sends LEASE with fit=255 and r8ok=1, as section 5.1 says, and the fake takes it'
    Check (($b.headFrames -eq 0) -and ($b.nonStop -eq 0)) '(F) machine_sim''s head model received ZERO frames in the PLC world'
} catch {
    'FAIL  (F) the base case threw: ' + $_.Exception.Message
    $fails = $fails + 1
}
Test-MutantW 'no-st-line' 'Read-HeadLinkLines' '$lines += (Get-HpStLine)' '$lines += @()' @(
    @{ name = 'link-up'; run = { $b = Get-Case 'base'; ($b.problem -ceq '') -and ($b.state -ceq 'ARMED') } }
)
Test-MutantW 'vendor-frame-alongside' 'Move-NozzleZPlc' '$script:headPlcZTicket[[string]$noz] = [long]$r.ticket' ('$script:headPlcZTicket[[string]$noz] = [long]$r.ticket' + "; [void](Send-Head-Udp '00100A')") @(
    @{ name = 'zero-head-frames'; run = { $w = Get-Case 'walk'; ($w.nonStop -eq 0) -and ($w.headFrames -eq 0) } }
)

try {
    $w = Get-Case 'walk'
    $mine = @($w.out | Where-Object { ($_.text -clike ('SUBMITTED id=' + $w.tid)) -or ($_.text -clike ('RES id=' + $w.tid + ' st=*')) })
    $words = @($mine | ForEach-Object { ([string]$_.text) -replace '^RES id=\d+ st=(\w+).*$', '$1' -replace '^SUBMITTED id=\d+$', 'SUBMITTED' })
    Check ($w.res -ceq '') '(F) Move-NozzleZ under plc-sim submits the Z move and answers empty (nothing refused)'
    Check (($words -join ',') -ceq 'SUBMITTED,QUEUED,WRITING,ACKED') ('(F) the fake walks the REQ SUBMITTED, QUEUED, WRITING, ACKED, in that order (said: ' + ($words -join ',') + ')')
    Check (-not (@($w.out | Where-Object { [string]$_.text -clike ('RES id=' + $w.tid + ' st=DONE*') }).Count)) '(F) the fake never writes DONE for a move: DONE is the server''s, from ST'
    $trailStates = @($w.trail | Where-Object { [long]$_.id -eq [long]$w.tid } | ForEach-Object { [string]$_.state })
    Check (($trailStates.Count -ge 3) -and ($trailStates[$trailStates.Count - 1] -ceq 'DONE')) ('(F) the server''s ticket ends DONE (its states, sampled each tick: ' + ($trailStates -join ',') + ')')
    $doneAt = [double]-1.0
    foreach ($e in $w.trail) { if (([long]$e.id -eq [long]$w.tid) -and ([string]$e.state -ceq 'DONE')) { $doneAt = [double]$e.at } }
    $ackedAt = [double]-1.0
    foreach ($e in $w.out) { if ([string]$e.text -clike ('RES id=' + $w.tid + ' st=ACKED*')) { $ackedAt = [double]$e.at } }
    Check (($null -ne $w.end) -and ($doneAt -ge [double]$w.end)) ('(F) the ticket is DONE only after the PLC has finished the move on the model clock (DONE seen at ' + $doneAt + ', the move ended at ' + $w.end + ')')
    Check (($null -ne $w.end) -and (([double]$w.end - $ackedAt) -ge 1500.0)) '(F) the move took its trapezoid time on the model clock (1500 counts at 1000 counts/s and 20000 counts/s^2: 1550 ms), not an instant'
    Check (($w.w0 -ceq 'wait') -and ($w.w1 -ceq 'wait') -and ($w.wEnd -ceq 'done')) ('(F) the dispatcher says wait while the ticket is in flight (' + $w.s1 + ' mid-flight) and done once it is DONE')
    Check (($w.z0 -ceq '-1500') -and ([Math]::Abs($w.liftMm - 15.0) -lt 0.001)) ('(F) the count mirror: ST carries Z count -1500 (negative down) and machine_sim''s lift is 15 mm down (z ' + $w.z0 + ', lift ' + $w.liftMm + ' mm)')
    Check (($w.headFrames -eq 0) -and ($w.nonStop -eq 0)) '(F) a whole Z move under the fake costs machine_sim''s head model ZERO frames'
} catch {
    'FAIL  (F) the walk case threw: ' + $_.Exception.Message
    $fails = $fails + 1
}
$walkOrder = { $w = Get-Case 'walk'; $d = [double]-1.0; foreach ($e in $w.trail) { if (([long]$e.id -eq [long]$w.tid) -and ([string]$e.state -ceq 'DONE')) { $d = [double]$e.at } }; ($null -ne $w.end) -and ($d -ge [double]$w.end) -and $w.done }
Test-MutantW 'done-at-ack' 'Update-HeadPlcDone' 'if ($allDone -and (Set-HeadPlcTicketState $t ''DONE'' '''')) {' 'if ((Set-HeadPlcTicketState $t ''DONE'' '''')) {' @(
    @{ name = 'done-only-after-the-move'; run = $walkOrder }
)
Test-MutantW 'fake-lies-done' 'Start-HpTicket' '[void]$hp.cmds.Add($cmd)' ('[void]$hp.cmds.Add($cmd)' + "`n" + '    Add-HpOut (''RES id='' + [string]$t.id + '' st=DONE'')') @(
    @{ name = 'done-only-after-the-move'; run = $walkOrder }
)

# ============ (G) the executor on the model clock ============
try {
    $a = Get-Case 'air_ok'
    Check (($a.state -ceq 'completed') -and ($a.done -eq 1) -and ($a.total -eq 1)) ('(G) a one-part air run completes under plc-sim on the model clock (state ' + $a.state + ', ' + $a.done + ' of ' + $a.total + ', code ''' + $a.code + ''')')
    Check (($a.headFrames -eq 0) -and ($a.nonStop -eq 0)) '(G) the whole run costs machine_sim''s head model ZERO frames (no stop was taken, so not even a 106r)'
    Check (@($a.violations).Count -eq 0) ('(G) the run raises no violation in machine_sim (' + (@($a.violations) -join ' | ') + ')')
    $zr = @($a.reqs | Where-Object { ([string]$_.op -ceq 'MOVE_ABS') -and ([string]$_.want -ceq 'Z') })
    Check ($zr.Count -ge 4) ('(G) the run submits its Z moves as REQ want=Z (' + $zr.Count + ' of them: down and up at the feeder, down and up at the place point)')
    $orderOk = $true
    for ($i = 1; $i -lt $zr.Count; $i++) {
        $prevEnd = $a.ends[[string]$zr[$i - 1].id]
        if (($null -eq $prevEnd) -or ([double]$zr[$i].at -lt [double]$prevEnd)) { $orderOk = $false }
    }
    Check $orderOk '(G) wait_z waited on the ticket: each Z REQ was submitted only after the PLC had finished the move before it (order on the model clock, no absolute time)'
    $za = @($a.zCalls | Where-Object { [string]$_.res -ceq '' -and [long]$_.ticket -gt 0 })
    $returned = ($za.Count -ge 4)
    foreach ($c in $za) {
        if ((([double]$c.t1 - [double]$c.t0) -ge 100.0) -or ($script:inFlightStates -cnotcontains [string]$c.state)) { $returned = $false }
    }
    Check $returned '(G) the executor submits without waiting: each Move-NozzleZ returned in under the 100 ms the PLC needs to write and acknowledge it, with its ticket still in flight and never DONE'
    $tokAt = [double]-1.0
    for ($i = 0; $i -lt $a.rx.Count; $i++) { if (($tokAt -lt 0.0) -and ([string]$a.rx[$i] -clike 'TOK *')) { $tokAt = [double]$a.rxAt[$i] } }
    $mv = $null
    foreach ($o in $a.ops) { if (($null -eq $mv) -and ([string]$o.k -ceq 'move')) { $mv = $o } }
    Check (($tokAt -ge 0.0) -and ($null -ne $mv) -and (([double]$mv.at - $tokAt) -ge 50.0)) ('(G) the gantry move stays current on pending: it completed a tick or more after the TOK was sent (TOK at ' + $tokAt + ', move done at ' + $(if ($null -ne $mv) { $mv.at } else { 'never' }) + ')')
    Check (([double]$a.zmcMoveAt -ge ($tokAt + 50.0)) -and ($tokAt -ge 0.0)) '(G) and the first ZMC MOVE reached the model only after the token had been answered and read'
} catch {
    'FAIL  (G) the air run case threw: ' + $_.Exception.Message
    $fails = $fails + 1
}
$probeReturned = { $a = Get-Case 'air_ok'; $za = @($a.zCalls | Where-Object { [string]$_.res -ceq '' -and [long]$_.ticket -gt 0 }); $ok = ($za.Count -ge 4); foreach ($c in $za) { if ((([double]$c.t1 - [double]$c.t0) -ge 100.0) -or ($script:inFlightStates -cnotcontains [string]$c.state)) { $ok = $false } }; $ok }
$probeOrder = { $a = Get-Case 'air_ok'; $zr = @($a.reqs | Where-Object { ([string]$_.op -ceq 'MOVE_ABS') -and ([string]$_.want -ceq 'Z') }); $ok = (($a.state -ceq 'completed') -and ($zr.Count -ge 4)); for ($i = 1; $i -lt $zr.Count; $i++) { $pe = $a.ends[[string]$zr[$i - 1].id]; if (($null -eq $pe) -or ([double]$zr[$i].at -lt [double]$pe)) { $ok = $false } }; $ok }
$probePending = { $a = Get-Case 'air_ok'; $t = [double]-1.0; for ($i = 0; $i -lt $a.rx.Count; $i++) { if (($t -lt 0.0) -and ([string]$a.rx[$i] -clike 'TOK *')) { $t = [double]$a.rxAt[$i] } }; $m = $null; foreach ($o in $a.ops) { if (($null -eq $m) -and ([string]$o.k -ceq 'move')) { $m = $o } }; ($a.state -ceq 'completed') -and ($t -ge 0.0) -and ($null -ne $m) -and (([double]$m.at - $t) -ge 50.0) }
Test-MutantW 'submit-blocks' 'Move-NozzleZPlc' '$script:headPlcZTicket[[string]$noz] = [long]$r.ticket' ('$script:headPlcZTicket[[string]$noz] = [long]$r.ticket' + '; Start-Sleep -Milliseconds 400') @(
    @{ name = 'executor-submits-without-waiting'; run = $probeReturned }
)
Test-MutantW 'wait-never-waits' 'Invoke-RunOp' 'if ([string]$zw.state -ceq ''wait'') { return ''wait'' }' '' @(
    @{ name = 'next-Z-after-DONE'; run = $probeOrder }
)
Test-MutantW 'pending-ignored' 'Invoke-RunOp' 'if ($tkState -cne ''held'') { return ''wait'' }' '' @(
    @{ name = 'move-stays-current-on-pending'; run = $probePending }
)

# --- a REFUSED, an EXPIRED and a LOST Z ticket end the run through the code-first mapping ---
$ticketCases = @(
    @('refuse', 'REFUSED', 'head_plc_refused'),
    @('expire', 'EXPIRED', 'head_plc_refused'),
    @('lost', 'LOST', 'head_plc_refused')
)
foreach ($tc in $ticketCases) {
    try {
        $s = Get-Case ([string]$tc[0])
        $zq = @($s.reqs | Where-Object { ([string]$_.op -ceq 'MOVE_ABS') -and ([string]$_.want -ceq 'Z') })
        Check (($s.state -ceq 'stopped') -and ($s.code -ceq [string]$tc[2])) ('(G) a ' + $tc[1] + ' Z ticket stops the run with ' + $tc[2] + ' (state ' + $s.state + ', code ''' + $s.code + ''')')
        Check ($s.msg -like ('*' + $tc[1] + '*')) ('(G) ... and the text names the ticket''s state (' + $s.msg + ')')
        Check ($zq.Count -eq 1) ('(G) ... and no Z REQ followed the ' + $tc[1] + ' one (' + $zq.Count + ' Z REQs in all)')
        Check (($s.nonStop -eq 0) -and ($s.headFrames -le 1)) ('(G) ... and the head model saw nothing but the stop''s own 106r (' + $s.headFrames + ' frame, ' + $s.nonStop + ' other)')
    } catch {
        'FAIL  (G) the ' + $tc[0] + ' case threw: ' + $_.Exception.Message
        $fails = $fails + 1
    }
}
$exp = $null
try {
    $exp = Get-Case 'expire'
    $zq = @($exp.reqs | Where-Object { ([string]$_.op -ceq 'MOVE_ABS') -and ([string]$_.want -ceq 'Z') })
    $expAt = [double]-1.0
    foreach ($e in $exp.trail) { if (([string]$e.state -ceq 'EXPIRED') -and ($expAt -lt 0.0)) { $expAt = [double]$e.at } }
    Check (($expAt -ge 0.0) -and (($expAt - [double]$zq[0].at) -ge 5000.0)) ('(G) the EXPIRED came on the model clock 5 s after the REQ (the queued-writer age of section 2.5), and the executor was still waiting until then (REQ at ' + $zq[0].at + ', EXPIRED seen at ' + $expAt + ')')
} catch {
    'FAIL  (G) the expire timing check threw: ' + $_.Exception.Message
    $fails = $fails + 1
}
$ignoreRefused = 'if ([string]$zw.state -ceq ''refused'') { return (Resolve-RunRefusal $r (New-ActuatorRefusal ([string]$zw.text) ([string]$zw.code))) }'
$ticketProbe = { param([string]$case, [string]$word) $s = Get-Case $case; ($s.state -ceq 'stopped') -and ($s.code -ceq 'head_plc_refused') -and ($s.msg -like ('*' + $word + '*')) }
Test-MutantW 'refused-ticket-ignored' 'Invoke-RunOp' $ignoreRefused '' @(
    @{ name = 'REFUSED-stops-the-run'; run = { & $ticketProbe 'refuse' 'REFUSED' } },
    @{ name = 'EXPIRED-stops-the-run'; run = { & $ticketProbe 'expire' 'EXPIRED' } },
    @{ name = 'LOST-stops-the-run'; run = { & $ticketProbe 'lost' 'LOST' } }
)

# --- the vacuum VALVE_SET is queued before the Z MOVE (a pick-mode run, whose later fault is a known gap, section (M)) ---
try {
    $p = Get-Case 'pick'
    $first = $null; $zFirst = $null; $vFirst = $null
    for ($i = 0; $i -lt $p.reqs.Count; $i++) {
        if (($null -eq $vFirst) -and ([string]$p.reqs[$i].op -ceq 'VALVE_SET')) { $vFirst = $p.reqs[$i] }
        if (($null -eq $zFirst) -and ([string]$p.reqs[$i].op -ceq 'MOVE_ABS') -and ([string]$p.reqs[$i].want -ceq 'Z')) { $zFirst = $p.reqs[$i] }
    }
    Check (($null -ne $vFirst) -and ($null -ne $zFirst) -and ([long]$vFirst.id -lt [long]$zFirst.id)) '(G) in a pick run the vacuum VALVE_SET is the REQ before the first Z MOVE (FIFO order replaces the vendor''s 20 ms gap)'
    Check (($null -ne $vFirst) -and ([string]$vFirst.mask -ceq '1') -and ([string]$vFirst.value -ceq '1')) '(G) ... and it opens nozzle 1 only (mask 1, value 1)'
    $ackSeq = @{}
    foreach ($e in $p.out) { if ([string]$e.text -match '^RES id=(\d+) st=ACKED seq=(\d+)$') { $ackSeq[$Matches[1]] = [long]$Matches[2] } }
    Check (($null -ne $vFirst) -and ($null -ne $zFirst) -and $ackSeq.ContainsKey([string]$vFirst.id) -and $ackSeq.ContainsKey([string]$zFirst.id) -and ($ackSeq[[string]$vFirst.id] -lt $ackSeq[[string]$zFirst.id])) '(G) ... and the PLC acknowledged the valve write (SEQ) before the Z move: the writes were taken in the order received'
    Check (($p.nonStop -eq 0)) '(G) a pick run costs machine_sim''s head model no frame of the motion or valve path (the stop''s 106r is told apart)'
} catch {
    'FAIL  (G) the pick case threw: ' + $_.Exception.Message
    $fails = $fails + 1
}
$probeVacuumFirst = { $p = Get-Case 'pick'; $v = $null; $z = $null; for ($i = 0; $i -lt $p.reqs.Count; $i++) { if (($null -eq $v) -and ([string]$p.reqs[$i].op -ceq 'VALVE_SET')) { $v = $p.reqs[$i] }; if (($null -eq $z) -and ([string]$p.reqs[$i].op -ceq 'MOVE_ABS') -and ([string]$p.reqs[$i].want -ceq 'Z')) { $z = $p.reqs[$i] } }; ($null -ne $v) -and ($null -ne $z) -and ([long]$v.id -lt [long]$z.id) }
Test-MutantW 'vacuum-not-sent' 'Invoke-RunOp' '$why = Set-NozzleVacuum $n $true' '$why = $null; $machineState.valves["v_$n"] = $true' @(
    @{ name = 'VALVE_SET-before-Z-MOVE'; run = $probeVacuumFirst }
)

# ============ (H) the count mirror: a Z left down during a gantry MOVE is a drag in machine_sim ============
try {
    $d = Get-Case 'drag'
    Check ($d.doneDown -and ($d.res -ceq '')) '(H) a Z 15 mm down goes through the real primitive and reaches DONE on the model clock'
    Check ([Math]::Abs($d.zDown - 15.0) -lt 0.001) ('(H) the mirror put machine_sim''s lift 15 mm down (' + $d.zDown + ' mm), which is below its travel clear height')
    Check (($d.tokHonest -cne 'held') -and ($d.whyHonest -like '*z_not_up*')) ('(H) the honest arbiter does not grant G while that nozzle is down: the executor''s request is not held after 60 ticks, and the DENY it was given names z_not_up (answer ''' + $d.tokHonest + ''', why: ' + $d.whyHonest + ')')
    Check (($null -eq $d.rawA) -and ($d.refusedA -ceq 'gantry_token') -and (-not $d.moveSeenA)) '(H) so the Zmc-Exec backstop holds a raw MOVE back (gantry_token) and nothing reaches the ZMC model'
    Check ($d.dragHonest -eq 0) '(H) and machine_sim raises no drag for it'
    Check (($d.tokBroken -ceq 'held') -and $d.moveSeenB) '(H) with the fake''s BROKEN arbiter G is granted for a nozzle that is down, and the raw MOVE reaches the ZMC model'
    Check ($d.dragBroken -ge 1) ('(H) machine_sim raises its drag violation for the nozzle left down during that MOVE (' + $d.dragBroken + ' drag): the count mirror carries the Z of the PLC into the physical model')
    Check ($d.nonStop -eq 0) '(H) and the head model received no frame at all in this world'
    $u = Get-Case 'drag_up'
    Check ($u.upDone -and ($u.tokHonest -ceq 'held') -and ([Math]::Abs($u.zBefore) -lt 0.001)) '(H) control: with the nozzle raised again (DONE, count 0) the honest arbiter grants G'
    Check ($u.moveSeenA -and ($u.dragHonest -eq 0) -and ($u.dragBroken -eq 0)) '(H) control: the same MOVE then raises no drag, so the drag above is the nozzle''s height and not the move'
    $n = Get-Case 'drag_nomirror'
    Check (($n.tokBroken -ceq 'held') -and ($n.moveSeenB) -and ($n.dragBroken -eq 0) -and ([Math]::Abs($n.zDown) -lt 0.001)) '(H) control: with the mirror switched off in the fake, the same Z and the same MOVE raise no drag (the PLC''s count never reaches the physical model)'
} catch {
    'FAIL  (H) the drag cases threw: ' + $_.Exception.Message
    $fails = $fails + 1
}
Test-MutantW 'mirror-cut-out' 'Start-HpTicket' '[MachineSim]::SetLift([int]($a + 1), $mm, $dur)' '' @(
    @{ name = 'drag-through-the-mirror'; run = { $d = Get-Case 'drag'; ($d.tokBroken -ceq 'held') -and ($d.dragBroken -ge 1) } }
)
Test-MutantW 'backstop-open' 'Zmc-Exec' 'if (-not [bool]$script:gantryToken.held) {' 'if ($false) {' @(
    @{ name = 'raw-MOVE-held-back-without-G'; run = { $d = Get-Case 'drag'; ($null -eq $d.rawA) -and ($d.refusedA -ceq 'gantry_token') -and (-not $d.moveSeenA) -and ($d.dragHonest -eq 0) } }
)

# ---- regression review rank 18: a TOK the server sends after it forgot its grant, with a refusal live and G still held in the sidecar ----
try {
    $tf = Get-Case 'tok_forgot'
    Check (($tf.first -ceq 'held') -and $tf.serverHeldFirst -and $tf.fakeHeldFirst) '(H) rank 18 control: the first TOK is granted, the server holds G and so does the fake'
    Check ((-not $tf.serverHeldAfterReset) -and $tf.fakeHeldAfterReset) '(H) rank 18: after the server resets its token state it holds nothing and the fake still holds G (the case the arbiter''s first-grant refusals were written for)'
    Check ($tf.why -like '*z_not_up*' -and $tf.why -like '*axis 0*') ('(H) rank 18: with the refusal live the TOK sent while the sidecar holds G is answered DENY, and the server records its reason (' + $tf.why + ')')
    Check ((-not $tf.serverHeld) -and ($tf.second -cne 'held')) ('(H) rank 18: the server holds no token after that DENY (fail closed; the executor''s answer was ''' + $tf.second + ''')')
    Check ($tf.fakeHeld -and ($tf.gepochNow -eq $tf.gepochFirst) -and ($tf.denies -ge 1)) ('(H) rank 18: the DENY revoked nothing in the fake (G held, gepoch ' + $tf.gepochNow + ' as granted, ' + $tf.denies + ' DENY line(s) written)')
    Check (($null -eq $tf.raw) -and ($tf.refused -ceq 'gantry_token') -and (-not $tf.moveSeen) -and ($tf.drag -eq 0)) '(H) rank 18: so the Zmc-Exec backstop holds a raw MOVE back (gantry_token) and nothing reaches the ZMC model'
} catch {
    'FAIL  (H) the rank 18 case threw: ' + $_.Exception.Message
    $fails = $fails + 1
}
Test-MutantW 'fake-grants-while-held' 'Send-HeadLinkLine' '        $rf = Get-HpArbiterRefusal $now
' "        if ([bool]`$hp.held) { Add-HpOut ('GRANT id=' + `$id + ' tok=G gepoch=' + [string]`$hp.gepoch); return 'sent' }
        `$rf = Get-HpArbiterRefusal `$now
" @(
    @{ name = 'server-holds-no-token-after-DENY'; run = { $c = Get-Case 'tok_forgot'; (-not $c.serverHeld) -and ($c.second -cne 'held') } }
    @{ name = 'raw-MOVE-held-back-after-a-forgotten-grant'; run = { $c = Get-Case 'tok_forgot'; ($null -eq $c.raw) -and ($c.refused -ceq 'gantry_token') -and (-not $c.moveSeen) } }
)

# ============ (I) the ticket table and the dispatcher, by value ============
# One row per state of the ticket table of section 2.4, and the cases around it: no ticket recorded (nothing to wait for), a ticket the table does not
# hold, and a state this software does not know (both fail closed). The answer is a problem list: empty means every row held.
function Get-ZWaitTableProblems {
    $p = New-Object System.Collections.ArrayList
    $tk = @{
        '11' = @{ state = 'SUBMITTED'; why = '' }; '12' = @{ state = 'QUEUED'; why = '' }; '13' = @{ state = 'WRITING'; why = '' }; '14' = @{ state = 'ACKED'; why = '' }
        '15' = @{ state = 'DONE'; why = '' }; '16' = @{ state = 'REFUSED'; why = 'limit' }; '17' = @{ state = 'EXPIRED'; why = '' }; '18' = @{ state = 'LOST'; why = 'unconfirmed' }
        '19' = @{ state = 'DROPPED'; why = '' }; '20' = @{ state = 'BOGUS'; why = '' }
    }
    $rows = @(
        @(11, 'wait', ''), @(12, 'wait', ''), @(13, 'wait', ''), @(14, 'wait', ''), @(15, 'done', ''), @(0, 'done', ''), @(-1, 'done', ''),
        @(16, 'refused', 'head_plc_ticket_refused'), @(17, 'refused', 'head_plc_ticket_expired'), @(18, 'refused', 'head_plc_ticket_lost'),
        @(19, 'refused', 'head_plc_ticket_dropped'), @(20, 'refused', 'head_plc_ticket_refused'), @(99, 'refused', 'head_plc_ticket_lost')
    )
    foreach ($row in $rows) {
        $got = Get-HeadPlcZWaitState $tk ([long]$row[0])
        if (([string]$got.state -cne [string]$row[1]) -or ([string]$got.code -cne [string]$row[2])) {
            [void]$p.Add('ticket ' + [string]$row[0] + ' answered ' + [string]$got.state + '/' + [string]$got.code + ', not ' + [string]$row[1] + '/' + [string]$row[2])
        }
    }
    $gotNull = Get-HeadPlcZWaitState $null ([long]5)
    if (([string]$gotNull.state -cne 'refused') -or ([string]$gotNull.code -cne 'head_plc_ticket_lost')) { [void]$p.Add('no ticket table at all answered ' + [string]$gotNull.state) }
    $g16 = Get-HeadPlcZWaitState $tk ([long]16)
    if (([string]$g16.why).IndexOf('limit') -lt 0) { [void]$p.Add('a REFUSED ticket''s why is not carried into the answer') }
    return @($p.ToArray())
}

# The dispatcher cycle.ps1 calls (Get-NozzleZWaitState), with the headplc.ps1 function shadowed by a recorder in a child scope: under vendor-udp it
# reads nothing and answers done; under plc it reads the nozzle's newest ticket; a ticket that ended is refused with its text; a check that cannot run
# is refused too (fail closed); and no ticket recorded is nothing to wait for.
function Get-ZDispatchProblems {
    $p = New-Object System.Collections.ArrayList
    $saveB = $script:headBackend; $saveT = $script:headPlcZTicket; $saveL = $script:headLink
    try {
        $script:zwCalls = 0
        $script:headBackend = 'vendor-udp'
        $script:headPlcZTicket = @{ '1' = [long]7 }
        $script:headLink = @{ tickets = @{ '7' = @{ state = 'REFUSED'; why = 'x' } } }
        $r = & { function Get-HeadPlcZWaitState($tickets, [long]$id) { $script:zwCalls = $script:zwCalls + 1; return @{ state = 'refused'; code = 'head_plc_ticket_refused'; why = 'x' } }; Get-NozzleZWaitState 1 }
        if (([string]$r.state -cne 'done') -or ($script:zwCalls -ne 0)) { [void]$p.Add('under vendor-udp the dispatcher answered ' + [string]$r.state + ' and read the table ' + $script:zwCalls + ' time(s), not done and none') }
        $script:headBackend = 'plc-sim'
        $r = Get-NozzleZWaitState 1
        if (([string]$r.state -cne 'refused') -or ([string]$r.code -cne 'head_plc_ticket_refused') -or (([string]$r.text).IndexOf('nozzle 1') -lt 0) -or (([string]$r.text).IndexOf('REFUSED') -lt 0)) {
            [void]$p.Add('under plc a REFUSED ticket answered ' + [string]$r.state + '/' + [string]$r.code + ' with the text: ' + [string]$r.text)
        }
        $script:headLink = @{ tickets = @{ '7' = @{ state = 'ACKED'; why = '' } } }
        $r = Get-NozzleZWaitState 1
        if ([string]$r.state -cne 'wait') { [void]$p.Add('under plc an ACKED ticket answered ' + [string]$r.state + ', not wait') }
        $r = Get-NozzleZWaitState 2
        if ([string]$r.state -cne 'done') { [void]$p.Add('a nozzle with no recorded ticket answered ' + [string]$r.state + ', not done') }
        $script:headLink = @{ tickets = @{ '7' = @{ state = 'DONE'; why = '' } } }
        $r = Get-NozzleZWaitState 1
        if ([string]$r.state -cne 'done') { [void]$p.Add('under plc a DONE ticket answered ' + [string]$r.state + ', not done') }
        $r = & { function Get-HeadPlcZWaitState($tickets, [long]$id) { throw 'stub failure' }; Get-NozzleZWaitState 1 }
        if (([string]$r.state -cne 'refused') -or ([string]$r.code -cne 'head_plc_ticket_unreadable')) { [void]$p.Add('a check that threw answered ' + [string]$r.state + '/' + [string]$r.code + ', not refused/head_plc_ticket_unreadable') }
        $script:headBackend = 'plc-bench'
        $script:headLink = @{ tickets = @{ '7' = @{ state = 'LOST'; why = 'u' } } }
        $r = Get-NozzleZWaitState 1
        if ([string]$r.state -cne 'refused') { [void]$p.Add('under plc-bench a LOST ticket answered ' + [string]$r.state + ', not refused') }
    } finally {
        $script:headBackend = $saveB; $script:headPlcZTicket = $saveT; $script:headLink = $saveL
    }
    return @($p.ToArray())
}
try {
    $tp = @(Get-ZWaitTableProblems)
    Check ($tp.Count -eq 0) ('(I) Get-HeadPlcZWaitState: SUBMITTED, QUEUED, WRITING, ACKED wait; DONE and no ticket are done; REFUSED, EXPIRED, LOST, DROPPED, an unknown state and a missing ticket are refused with their codes (' + ($tp -join '; ') + ')')
    $dp = @(Get-ZDispatchProblems)
    Check ($dp.Count -eq 0) ('(I) Get-NozzleZWaitState: nothing read under vendor-udp, the newest ticket read under plc, refusals carry their text, a check that threw is refused (' + ($dp -join '; ') + ')')
} catch {
    'FAIL  (I) the by-value checks threw: ' + $_.Exception.Message
    $fails = $fails + 1
}
$zwTable = { @(Get-ZWaitTableProblems).Count -eq 0 }
Test-MutantW 'queued-not-waiting' 'Get-HeadPlcZWaitState' '@(''SUBMITTED'', ''QUEUED'', ''WRITING'', ''ACKED'')' '@(''SUBMITTED'', ''WRITING'', ''ACKED'')' @( @{ name = 'table'; run = $zwTable } )
Test-MutantW 'expired-is-done' 'Get-HeadPlcZWaitState' 'if ($s -ceq ''EXPIRED'') { return @{ state = ''refused''' 'if ($s -ceq ''EXPIRED'') { return @{ state = ''done''' @( @{ name = 'table'; run = $zwTable } )
Test-MutantW 'lost-is-done' 'Get-HeadPlcZWaitState' 'if ($s -ceq ''LOST'') { return @{ state = ''refused''' 'if ($s -ceq ''LOST'') { return @{ state = ''done''' @( @{ name = 'table'; run = $zwTable } )
Test-MutantW 'missing-ticket-is-done' 'Get-HeadPlcZWaitState' 'if ($null -eq $t) { return @{ state = ''refused''' 'if ($null -eq $t) { return @{ state = ''done''' @( @{ name = 'table'; run = $zwTable } )
$zwDispatch = { @(Get-ZDispatchProblems).Count -eq 0 }
Test-MutantW 'dispatcher-fails-open' 'Get-NozzleZWaitState' '$ans.state = ''refused''' '$ans.state = ''done''' @( @{ name = 'dispatch'; run = $zwDispatch } )
Test-MutantW 'dispatcher-reads-under-vendor' 'Get-NozzleZWaitState' 'if ([string]$script:headBackend -clike ''plc-*'') {' 'if ($true) {' @( @{ name = 'dispatch'; run = $zwDispatch } )
Test-MutantW 'dispatcher-swallows-refusal' 'Get-NozzleZWaitState' 'if ($ans.state -ceq ''refused'') {' 'if ($false) {' @( @{ name = 'dispatch'; run = $zwDispatch } )

# ============ (J) the vendor branch of wait_z is unchanged ============
$vendorWaitPin = @'
        $zs = $null
        if ($null -ne $machineState.z_state) { $zs = $machineState.z_state["z_$n"] }
        if ($null -ne $zs -and $null -ne $zs.busy_until_ms -and $now -lt [double]$zs.busy_until_ms) { return 'wait' }
        if ($null -ne $r.tmark_z) { $r.timers.z_ms = [double]$r.timers.z_ms + ($now - [double]$r.tmark_z); $r.tmark_z = $null }
        return 'done'
    }

    if ($k -ceq 'r_turn' -or $k -ceq 'r_back') {
'@
# The op, by value, on a synthetic run: the vendor timer decides under vendor-udp and the dispatcher is never asked; under plc the dispatcher decides.
function Get-VendorWaitProblems {
    $p = New-Object System.Collections.ArrayList
    $saveB = $script:headBackend; $saveZ = $machineState.z_state
    try {
        $now = [double](Get-MonoMs)
        $mkRun = { @{ pick_mode = $false; mode = 'air'; tmark_z = ($now - 250.0); timers = @{ z_ms = 0.0; move_ms = 0.0; r_ms = 0.0 }; current = $null; r_busy = @{} } }
        $op = @{ k = 'wait_z'; n = 1; ref = 'R1-1'; label = 'wait for the lift'; feeder = 3; row = @{ board_k = 0 } }
        $script:headBackend = 'vendor-udp'
        $script:zwCalls = 0
        $machineState.z_state = @{ 'z_1' = @{ busy_until_ms = ($now + 500.0) } }
        $r = & $mkRun
        $a1 = @(& { function Get-NozzleZWaitState([int]$noz) { $script:zwCalls = $script:zwCalls + 1; return @{ state = 'done'; code = ''; text = '' } }; Invoke-RunOp $r $op })
        if (([string]$a1[$a1.Count - 1] -cne 'wait') -or ($null -eq $r.tmark_z)) { [void]$p.Add('under vendor-udp a lift still inside its busy window did not answer wait') }
        $machineState.z_state = @{ 'z_1' = @{ busy_until_ms = ($now - 5.0) } }
        $r = & $mkRun
        $a2 = @(& { function Get-NozzleZWaitState([int]$noz) { $script:zwCalls = $script:zwCalls + 1; return @{ state = 'wait'; code = ''; text = '' } }; Invoke-RunOp $r $op })
        if (([string]$a2[$a2.Count - 1] -cne 'done') -or ($null -ne $r.tmark_z) -or ([Math]::Abs([double]$r.timers.z_ms - 250.0) -gt 0.001)) { [void]$p.Add('under vendor-udp a lift past its busy window did not answer done, clear tmark_z and add its 250 ms to the timer') }
        if ($script:zwCalls -ne 0) { [void]$p.Add('under vendor-udp the dispatcher was asked ' + $script:zwCalls + ' time(s)') }
        $script:headBackend = 'plc-sim'
        $script:zwCalls = 0
        $machineState.z_state = @{ 'z_1' = @{ busy_until_ms = ($now + 500.0) } }
        $r = & $mkRun
        $a3 = @(& { function Get-NozzleZWaitState([int]$noz) { $script:zwCalls = $script:zwCalls + 1; return @{ state = 'wait'; code = ''; text = '' } }; Invoke-RunOp $r $op })
        if (([string]$a3[$a3.Count - 1] -cne 'wait') -or ($script:zwCalls -ne 1)) { [void]$p.Add('under plc a ticket in flight did not answer wait through the dispatcher') }
        $machineState.z_state = @{ 'z_1' = @{ busy_until_ms = ($now + 500.0) } }
        $r = & $mkRun
        $a4 = @(& { function Get-NozzleZWaitState([int]$noz) { return @{ state = 'done'; code = ''; text = '' } }; Invoke-RunOp $r $op })
        if (([string]$a4[$a4.Count - 1] -cne 'done') -or ($null -ne $r.tmark_z)) { [void]$p.Add('under plc a finished ticket did not answer done (the vendor busy window must not decide there)') }
        $r = & $mkRun
        $r.tmark_z = $null
        $script:zwCalls = 0
        $a5 = @(& { function Get-NozzleZWaitState([int]$noz) { $script:zwCalls = $script:zwCalls + 1; return @{ state = 'wait'; code = ''; text = '' } }; Invoke-RunOp $r $op })
        if (([string]$a5[$a5.Count - 1] -cne 'done') -or ($script:zwCalls -ne 0)) { [void]$p.Add('under plc a wait_z op after a Z op that issued no move waited on a ticket that is not its own') }
    } finally {
        $script:headBackend = $saveB; $machineState.z_state = $saveZ
    }
    return @($p.ToArray())
}
try {
    $ro = Get-FunctionTextAny 'Invoke-RunOp'
    $pin = ([string]$vendorWaitPin) -replace "`r`n", "`n"
    $roN = $ro -replace "`r`n", "`n"
    Check ($roN.IndexOf($pin) -ge 0) '(J) the vendor lines of wait_z (the busy_until_ms read and the timer) are in cycle.ps1 exactly as before, followed by r_turn'
    $iPlc = $roN.IndexOf('$zw = Get-NozzleZWaitState $n')
    $iVendor = $roN.IndexOf($pin)
    Check (($iPlc -gt 0) -and ($iPlc -lt $iVendor)) '(J) the PLC branch comes first and the vendor lines after it'
    Check ($roN.IndexOf("if ([string]`$script:headBackend -and [string]`$script:headBackend -cne 'vendor-udp') {`n            if (`$null -ne `$r.tmark_z) {") -ge 0) '(J) the PLC branch is behind the house backend test, and the vendor lines are reached only without it'
    New-PlcWorld
    $vp = @(Get-VendorWaitProblems)
    Check ($vp.Count -eq 0) ('(J) by value: the vendor timer decides under vendor-udp and the dispatcher is not asked; under plc the dispatcher decides (' + ($vp -join '; ') + ')')
} catch {
    'FAIL  (J) the vendor wait_z checks threw: ' + $_.Exception.Message
    $fails = $fails + 1
}
$vwProbe = { @(Get-VendorWaitProblems).Count -eq 0 }
$vwPin = { $t = ([string]${function:Invoke-RunOp}) -replace "`r`n", "`n"; $t.IndexOf(([string]$vendorWaitPin -replace "`r`n", "`n")) -ge 0 }
Test-MutantW 'vendor-test-dropped' 'Invoke-RunOp' ("if ([string]`$script:headBackend -and [string]`$script:headBackend -cne 'vendor-udp') {`n            if (`$null -ne `$r.tmark_z) {") ("if (`$true) {`n            if (`$null -ne `$r.tmark_z) {") @( @{ name = 'vendor-reads-nothing'; run = $vwProbe } )
Test-MutantW 'vendor-busy-ignored' 'Invoke-RunOp' '$now -lt [double]$zs.busy_until_ms) { return ''wait'' }' '$now -lt [double]$zs.busy_until_ms) { return ''done'' }' @( @{ name = 'vendor-busy-window-waits'; run = $vwProbe }, @{ name = 'vendor-lines-pinned'; run = $vwPin } )
Test-MutantW 'vendor-timer-dropped' 'Invoke-RunOp' '$r.timers.z_ms = [double]$r.timers.z_ms + ($now - [double]$r.tmark_z); $r.tmark_z = $null' '$r.tmark_z = $null' @( @{ name = 'vendor-timer-counts'; run = $vwProbe } )

# ============ (K) the static call graph of Step-Run ============
# From Step-Run, over every function of the three files, leaving out the commands that sit in a block Start-GantryMoveTo guards with $raiseFirst (the
# route's raise-first path, which waits and serves a stop): none reaches Test-StopRequested, Step-HeadPlcLink, Request-GantryToken or a Wait-* function
# (section 2.4: the executor never waits), and no Start-GantryMoveTo call inside the graph passes $raiseFirst. Dynamic calls ($script:hook, & $x) are not
# followed: the check reads names, and says so.
function Get-StepRunGraphProblems([string[]]$texts, [bool]$prune) {
    $funcs = @{}
    foreach ($t in $texts) {
        $tk = $null; $er = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($t, [ref]$tk, [ref]$er)
        foreach ($fd in @($ast.FindAll({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))) { $funcs[[string]$fd.Name] = $fd }
    }
    $problems = New-Object System.Collections.ArrayList
    if (-not $funcs.ContainsKey('Step-Run')) { [void]$problems.Add('Step-Run is not defined'); return @{ problems = @($problems.ToArray()); reachable = 0 } }
    $callsOf = {
        param([string]$name)
        $fd = $funcs[$name]
        $skipRanges = @()
        if ($prune -and ($name -ceq 'Start-GantryMoveTo')) {
            foreach ($ifs in @($fd.FindAll({ param($a) $a -is [System.Management.Automation.Language.IfStatementAst] }, $true))) {
                foreach ($cl in $ifs.Clauses) {
                    $hit = @($cl.Item1.FindAll({ param($a) ($a -is [System.Management.Automation.Language.VariableExpressionAst]) -and ($a.VariablePath.UserPath -ieq 'raiseFirst') }, $true))
                    if ($hit.Count -gt 0) { $skipRanges += @{ s = $cl.Item2.Extent.StartOffset; e = $cl.Item2.Extent.EndOffset } }
                }
            }
        }
        $found = @{}
        foreach ($c in @($fd.FindAll({ param($a) $a -is [System.Management.Automation.Language.CommandAst] }, $true))) {
            $nm = [string]$c.GetCommandName()
            if (($nm -eq '') -or (-not $funcs.ContainsKey($nm))) { continue }
            $off = $c.Extent.StartOffset
            $skip = $false
            foreach ($rg in $skipRanges) { if (($off -ge $rg.s) -and ($off -lt $rg.e)) { $skip = $true } }
            if (-not $skip) { $found[$nm] = $true }
        }
        return @($found.Keys)
    }
    $seen = @{ 'Step-Run' = $true }
    $parent = @{}
    $queue = New-Object System.Collections.Queue
    $queue.Enqueue('Step-Run')
    while ($queue.Count -gt 0) {
        $n = [string]$queue.Dequeue()
        foreach ($c in @(& $callsOf $n)) { if (-not $seen.ContainsKey($c)) { $seen[$c] = $true; $parent[$c] = $n; $queue.Enqueue($c) } }
    }
    foreach ($bad in @($seen.Keys | Where-Object { ($_ -ceq 'Test-StopRequested') -or ($_ -ceq 'Step-HeadPlcLink') -or ($_ -ceq 'Request-GantryToken') -or ($_ -clike 'Wait-*') })) {
        $path = @($bad); $x = $bad
        while ($parent.ContainsKey($x)) { $x = [string]$parent[$x]; $path = @($x) + $path }
        [void]$problems.Add($bad + ' is reached: ' + ($path -join ' -> '))
    }
    foreach ($n in @($seen.Keys)) {
        foreach ($c in @($funcs[$n].FindAll({ param($a) $a -is [System.Management.Automation.Language.CommandAst] }, $true))) {
            if ([string]$c.GetCommandName() -cne 'Start-GantryMoveTo') { continue }
            $positional = 0
            foreach ($el in @($c.CommandElements | Select-Object -Skip 1)) {
                if ($el -is [System.Management.Automation.Language.CommandParameterAst]) {
                    if ([string]$el.ParameterName -ieq 'raiseFirst') { [void]$problems.Add('a Start-GantryMoveTo call in ' + $n + ' passes -raiseFirst') }
                } else { $positional = $positional + 1 }
                if ($el.Extent.Text -match '(?i)raiseFirst') { [void]$problems.Add('a Start-GantryMoveTo call in ' + $n + ' names raiseFirst: ' + $c.Extent.Text) }
            }
            if ($positional -gt 3) { [void]$problems.Add('a Start-GantryMoveTo call in ' + $n + ' has a fourth positional argument, which is $raiseFirst: ' + $c.Extent.Text) }
        }
    }
    return @{ problems = @($problems.ToArray()); reachable = $seen.Count }
}
$cycleT = [string]$srv.cycle.text
$serverT = [string]$srv.server.text
try {
    $gr = Get-StepRunGraphProblems @($cycleT, $serverT, $headText) $true
    Check ($gr.reachable -ge 100) ('(K) the graph is not empty: ' + $gr.reachable + ' functions are reachable from Step-Run (a check over nothing proves nothing)')
    Check (@($gr.problems).Count -eq 0) ('(K) Step-Run''s graph reaches no Test-StopRequested, Step-HeadPlcLink, Request-GantryToken or Wait-* function, and no Start-GantryMoveTo call in it passes $raiseFirst (' + (@($gr.problems) -join '; ') + ')')
    $gu = Get-StepRunGraphProblems @($cycleT, $serverT, $headText) $false
    Check (@($gu.problems).Count -gt 0) '(K) the $raiseFirst exclusion is load-bearing: without it the graph does reach one of those functions (Start-GantryMoveTo''s raise-first path)'
} catch {
    'FAIL  (K) the call graph check threw: ' + $_.Exception.Message
    $fails = $fails + 1
}
$mutTotal = $mutTotal + 4
foreach ($gm in @(
    @('passes-raiseFirst', $cycleT.Replace('Start-GantryMoveTo ([double]$op.x) ([double]$op.y)', 'Start-GantryMoveTo ([double]$op.x) ([double]$op.y) 0 $true'), $serverT),
    @('calls-Request-GantryToken', $cycleT.Replace('$sent = Send-GantryTokRequest', '$sent = Send-GantryTokRequest; [void](Request-GantryToken)'), $serverT),
    @('calls-a-Wait-function', $cycleT.Replace('$r = $script:run' + "`n" + '    if ($null -eq $r) { return }' + "`n" + '    try {' + "`n" + '        if ($null -ne $r.end_pending) {', '$r = $script:run' + "`n" + '    if ($null -eq $r) { return }' + "`n" + '    try {' + "`n" + '        [void](Wait-IdleServingStop 10 ''x'')' + "`n" + '        if ($null -ne $r.end_pending) {'), $serverT),
    @('calls-Test-StopRequested-via-a-helper', $cycleT, $serverT.Replace('function Test-GantryTokenBusy { return ([long]$script:gantryToken.tokId -gt 0) }', 'function Test-GantryTokenBusy { [void](Test-StopRequested); return ([long]$script:gantryToken.tokId -gt 0) }'))
)) {
    $changed = ((([string]$gm[1]) -cne $cycleT) -or (([string]$gm[2]) -cne $serverT))
    $mr = Get-StepRunGraphProblems @([string]$gm[1], [string]$gm[2], $headText) $true
    if ($changed -and (@($mr.problems).Count -gt 0)) { '  ok    (mutant) call-graph / ' + $gm[0] + ' is killed (' + (@($mr.problems)[0]) + ')'; $mutKilled = $mutKilled + 1 }
    elseif (-not $changed) { 'FAIL  (mutant) call-graph / ' + $gm[0] + ': its source text is not in the file'; $fails = $fails + 1 }
    else { 'FAIL  (mutant) call-graph / ' + $gm[0] + ' survives'; $fails = $fails + 1 }
}

# ============ (L) head_needs_reset under a head PLC backend (section 4.1, narrowed) ============
# 1. by value, Get-HeadPlcResetNeed: one row per cause, the order of the causes, no baseline, no status.
function New-ResetFields([string]$state, [string]$boot, [string]$fault, [string]$fcode, [string]$cause) {
    return @{ state = $state; boot = $boot; fault = $fault; fcode = $fcode; cause = $cause }
}
function New-ResetHl($fields, [bool]$contractBad) {
    $hl = @{ contractBad = $contractBad; st = $null }
    if ($null -ne $fields) { $hl.st = @{ fields = $fields } }
    return $hl
}
function Get-ResetNeedProblems {
    $p = New-Object System.Collections.ArrayList
    $ok = New-ResetFields 'ARMED' '7' '0' '0' 'NONE'
    $rows = @(
        @('no link record', $null, 7, $false, '', [long]-1, ''),
        @('clean status, baseline equal', (New-ResetHl $ok $false), 7, $false, '', [long]7, ''),
        @('clean status, no baseline yet (no baseline is no cause)', (New-ResetHl $ok $false), $null, $false, '', [long]7, ''),
        @('baseline that is not a number (no baseline)', (New-ResetHl $ok $false), 'abc', $false, '', [long]7, ''),
        @('BOOT_COUNT 8 against baseline 7', (New-ResetHl (New-ResetFields 'ARMED' '8' '0' '0' 'NONE') $false), 7, $true, 'boot_count', [long]8, 'BOOT_COUNT 7 to 8'),
        @('BOOT_COUNT back at 0 against baseline 7', (New-ResetHl (New-ResetFields 'ARMED' '0' '0' '0' 'NONE') $false), 7, $true, 'boot_count', [long]0, 'BOOT_COUNT 7 to 0'),
        @('contract check failed', (New-ResetHl $ok $true), 7, $true, 'contract', [long]7, 'contract check failed'),
        @('contract check failed, no status yet', (New-ResetHl $null $true), 7, $true, 'contract', [long]-1, 'contract check failed'),
        @('no status yet, no contract problem', (New-ResetHl $null $false), 7, $false, '', [long]-1, ''),
        @('STOP_LATCHED, cause WATCHDOG', (New-ResetHl (New-ResetFields 'STOP_LATCHED' '7' '0' '0' 'WATCHDOG') $false), 7, $true, 'latched', [long]7, 'state STOP_LATCHED, cause WATCHDOG'),
        @('WDOG_TRIPPED, no cause given', (New-ResetHl (New-ResetFields 'WDOG_TRIPPED' '7' '0' '0' '') $false), 7, $true, 'latched', [long]7, 'cause unknown'),
        @('latched with no baseline', (New-ResetHl (New-ResetFields 'STOP_LATCHED' '7' '0' '0' 'NONE') $false), $null, $true, 'latched', [long]7, 'STOP_LATCHED'),
        @('FAULT 3, FCODE 12', (New-ResetHl (New-ResetFields 'ARMED' '7' '3' '12' 'NONE') $false), 7, $true, 'fault', [long]7, 'fault code 12'),
        @('a state that is not latched (DISARMED)', (New-ResetHl (New-ResetFields 'DISARMED' '7' '0' '0' 'NONE') $false), 7, $false, '', [long]7, ''),
        @('order: a restart over a latched state', (New-ResetHl (New-ResetFields 'STOP_LATCHED' '8' '0' '0' 'WATCHDOG') $false), 7, $true, 'boot_count', [long]8, 'BOOT_COUNT 7 to 8'),
        @('order: a restart over a contract failure', (New-ResetHl (New-ResetFields 'ARMED' '8' '0' '0' 'NONE') $true), 7, $true, 'boot_count', [long]8, 'BOOT_COUNT 7 to 8'),
        @('order: a contract failure over a latched state', (New-ResetHl (New-ResetFields 'STOP_LATCHED' '7' '0' '0' 'WATCHDOG') $true), 7, $true, 'contract', [long]7, 'contract check failed'),
        @('order: a latched state over a fault', (New-ResetHl (New-ResetFields 'STOP_LATCHED' '7' '3' '12' 'WATCHDOG') $false), 7, $true, 'latched', [long]7, 'STOP_LATCHED')
    )
    foreach ($row in $rows) {
        $got = Get-HeadPlcResetNeed $row[1] $row[2]
        $txt = [string]$got.text
        if (([bool]$got.need -ne [bool]$row[3]) -or ([string]$got.cause -cne [string]$row[4]) -or ([long]$got.boot -ne [long]$row[5])) {
            [void]$p.Add(([string]$row[0]) + ': answered need=' + [string]$got.need + ' cause=' + [string]$got.cause + ' boot=' + [string]$got.boot)
            continue
        }
        if ($txt.IndexOf([string]$row[6]) -lt 0) { [void]$p.Add(([string]$row[0]) + ': its text does not say ''' + [string]$row[6] + ''' (' + $txt + ')') }
        if ((-not [bool]$row[3]) -and ($txt -ne '')) { [void]$p.Add(([string]$row[0]) + ': no cause but a text') }
        if ([bool]$row[3] -and (($txt -eq '') -or [regex]::IsMatch($txt, '[^\x00-\x7F]') -or ($txt -match '6666|UDP'))) { [void]$p.Add(([string]$row[0]) + ': its text is empty, not ASCII or names the vendor port (' + $txt + ')') }
    }
    $none = Get-HeadPlcResetNeed $null 7
    if (([bool]$none.need) -or ([long]$none.boot -ne -1)) { [void]$p.Add('no link record: the none answer is wrong') }
    return @($p.ToArray())
}
try {
    $np = @(Get-ResetNeedProblems)
    Check ($np.Count -eq 0) ('(L) Get-HeadPlcResetNeed by value: boot_count, contract, latched and fault, in that order, none for no baseline, no status or a state that is not latched, plain ASCII texts that never name the vendor port (' + ($np -join '; ') + ')')
} catch {
    'FAIL  (L) the reset-need table threw: ' + $_.Exception.Message
    $fails = $fails + 1
}
$needProbe = { @(Get-ResetNeedProblems).Count -eq 0 }
Test-MutantW 'boot-compare-dropped' 'Get-HeadPlcResetNeed' '-and ($boot -ne $ack)) {' '-and $false) {' @( @{ name = 'table'; run = $needProbe } )
Test-MutantW 'baseline-not-required' 'Get-HeadPlcResetNeed' ' -and ($ack -ge 0)' '' @( @{ name = 'table'; run = $needProbe } )
Test-MutantW 'unparsable-baseline-is-zero' 'Get-HeadPlcResetNeed' 'catch { $ack = [long]-1 }' 'catch { $ack = [long]0 }' @( @{ name = 'table'; run = $needProbe } )
Test-MutantW 'latched-wins-over-restart' 'Get-HeadPlcResetNeed' '-and ($boot -ne $ack)) {' '-and ($boot -ne $ack) -and ([string]$f[''state''] -cne ''STOP_LATCHED'')) {' @( @{ name = 'table'; run = $needProbe } )
Test-MutantW 'contract-not-a-cause' 'Get-HeadPlcResetNeed' 'if ([bool]$hl.contractBad) {' 'if ($false) {' @( @{ name = 'table'; run = $needProbe } )
Test-MutantW 'latched-not-a-cause' 'Get-HeadPlcResetNeed' 'if (($state -ceq ''STOP_LATCHED'') -or ($state -ceq ''WDOG_TRIPPED'')) {' 'if ($false) {' @( @{ name = 'table'; run = $needProbe } )
Test-MutantW 'tripped-not-latched' 'Get-HeadPlcResetNeed' ' -or ($state -ceq ''WDOG_TRIPPED'')' '' @( @{ name = 'table'; run = $needProbe } )
Test-MutantW 'fault-not-a-cause' 'Get-HeadPlcResetNeed' 'if ($fault -ne 0) {' 'if ($false) {' @( @{ name = 'table'; run = $needProbe } )
Test-MutantW 'text-names-the-vendor-port' 'Get-HeadPlcResetNeed' '(the contract check failed)' '(the contract check failed, see UDP 6666)' @( @{ name = 'table'; run = $needProbe } )

# 2. in the world: the tick derives the flag from the fake's ST and the link, the first status is the baseline, and a nozzle that is z_unhomed is no cause.
function Get-ResetWorldView {
    $al = @(@($machineState.board_alerts) | Where-Object { ($null -ne $_) -and ([string]$_.code -ceq 'head_restarted') }).Count
    return @{
        need = [bool]$machineState.head_needs_reset; cause = [string]$script:headPlcResetCause; text = [string]$script:headPlcResetText
        ack = $script:headPlcBootAck; hasAt = ($null -ne $machineState.head_restarted_at); chip = ($al -gt 0); backend = [string]$script:headBackend
    }
}
$script:caseDefs['rs_none'] = { New-PlcWorld; Invoke-SimTicks 10; return (Get-ResetWorldView) }
$script:caseDefs['rs_boot'] = {
    New-PlcWorld; Invoke-SimTicks 10
    Set-HeadPlcSimBoot 2; Invoke-SimTicks 6
    $v = Get-ResetWorldView
    Invoke-SimTicks 20
    $v.later = (Get-ResetWorldView)
    return $v
}
$script:caseDefs['rs_latched'] = { New-PlcWorld; Invoke-SimTicks 10; Set-HeadPlcSimState 'STOP_LATCHED' 'WATCHDOG'; Invoke-SimTicks 6; return (Get-ResetWorldView) }
$script:caseDefs['rs_fault'] = { New-PlcWorld; Invoke-SimTicks 10; Set-HeadPlcSimFault 3 12; Invoke-SimTicks 6; return (Get-ResetWorldView) }
$script:caseDefs['rs_contract'] = { New-PlcWorld; Invoke-SimTicks 10; Set-HeadPlcSimContractMismatch; Invoke-SimTicks 6; return (Get-ResetWorldView) }
$script:caseDefs['rs_unhomed'] = { New-PlcWorld; Invoke-SimTicks 10; $machineState.z_unhomed = @(1, 2); Invoke-SimTicks 6; return (Get-ResetWorldView) }
$script:caseDefs['rs_clear'] = {
    New-PlcWorld; Invoke-SimTicks 10
    Set-HeadPlcSimFault 3 12; Invoke-SimTicks 6
    $v = Get-ResetWorldView
    Set-HeadPlcSimFault 0 0; Invoke-SimTicks 6
    $v.after = (Get-ResetWorldView)
    return $v
}
try {
    $n0 = Get-Case 'rs_none'
    Check (($n0.backend -ceq 'plc-sim') -and (-not $n0.need) -and ($n0.cause -ceq '') -and (-not $n0.hasAt) -and (-not $n0.chip)) '(L) in the world a PLC that is up, armed and unchanged sets no head_needs_reset and no chip'
    Check (($null -ne $n0.ack) -and ([long]$n0.ack -eq 1)) ('(L) the first status read is the BOOT_COUNT baseline (the fake''s boot 1; baseline ' + [string]$n0.ack + ')')
    $b1 = Get-Case 'rs_boot'
    Check ($b1.need -and ($b1.cause -ceq 'boot_count') -and ($b1.text -like '*BOOT_COUNT 1 to 2*') -and $b1.hasAt -and $b1.chip) ('(L) a BOOT_COUNT change sets head_needs_reset with cause boot_count, a text that names it and the head_restarted chip (' + $b1.text + ')')
    Check (([long]$b1.ack -eq 1) -and $b1.later.need -and ($b1.later.cause -ceq 'boot_count')) '(L) ... the baseline does not move on its own (the acknowledge path is not written) and the flag stays set'
    $l1 = Get-Case 'rs_latched'
    Check ($l1.need -and ($l1.cause -ceq 'latched') -and ($l1.text -like '*STOP_LATCHED*') -and ($l1.text -like '*WATCHDOG*') -and $l1.hasAt) ('(L) a latched PLC sets head_needs_reset with cause latched (' + $l1.text + ')')
    Check (-not $l1.chip) '(L) ... and shows no head_restarted chip: a latched PLC is not a restart'
    $f1 = Get-Case 'rs_fault'
    Check ($f1.need -and ($f1.cause -ceq 'fault') -and ($f1.text -like '*fault code 12*') -and (-not $f1.chip)) ('(L) a PLC FAULT sets head_needs_reset with cause fault and no chip (' + $f1.text + ')')
    $c1 = Get-Case 'rs_contract'
    Check ($c1.need -and ($c1.cause -ceq 'contract') -and (-not $c1.chip)) '(L) a LINK contract mismatch sets head_needs_reset with cause contract and no chip'
    $u1 = Get-Case 'rs_unhomed'
    Check ((-not $u1.need) -and ($u1.cause -ceq '') -and (-not $u1.chip)) '(L) a nozzle that is z_unhomed is NOT a reset need: that nozzle is gated per nozzle (only the capped up move is allowed)'
    $r1 = Get-Case 'rs_clear'
    Check ($r1.need -and ($r1.cause -ceq 'fault') -and (-not $r1.after.need) -and ($r1.after.cause -ceq '') -and ($r1.after.text -ceq '') -and (-not $r1.after.hasAt)) '(L) a fault that clears clears the flag, its cause, its text and the time it was set (derived from ST, not latched in the host)'
} catch {
    'FAIL  (L) the reset world cases threw: ' + $_.Exception.Message
    $fails = $fails + 1
}
# Under vendor-udp Update-HeadPlcNeedsReset does nothing: the vendor flag is the 6666 listener's and is not touched.
function Get-ResetVendorProblems {
    $p = New-Object System.Collections.ArrayList
    New-PlcWorld
    Remove-HeadPlcSim
    $machineState.head_needs_reset = $true
    $machineState.head_restarted_at = 'T0'
    $script:headPlcResetCause = ''
    $script:headPlcResetText = ''
    Update-HeadPlcNeedsReset
    if (-not [bool]$machineState.head_needs_reset) { [void]$p.Add('under vendor-udp the flag was cleared by the PLC derivation') }
    if ([string]$machineState.head_restarted_at -cne 'T0') { [void]$p.Add('under vendor-udp the restart time was changed') }
    if (([string]$script:headPlcResetCause -ne '') -or ([string]$script:headPlcResetText -ne '')) { [void]$p.Add('under vendor-udp a cause or a text was written') }
    $machineState.head_needs_reset = $false
    $machineState.head_restarted_at = $null
    Update-HeadPlcNeedsReset
    if ([bool]$machineState.head_needs_reset) { [void]$p.Add('under vendor-udp the flag was set by the PLC derivation') }
    return @($p.ToArray())
}
try {
    $vpr = @(Get-ResetVendorProblems)
    Check ($vpr.Count -eq 0) ('(L) under vendor-udp Update-HeadPlcNeedsReset reads nothing and writes nothing (' + ($vpr -join '; ') + ')')
} catch {
    'FAIL  (L) the vendor derivation check threw: ' + $_.Exception.Message
    $fails = $fails + 1
}
$vendorDeriveProbe = { @(Get-ResetVendorProblems).Count -eq 0 }
Test-MutantW 'derivation-runs-under-vendor' 'Update-HeadPlcNeedsReset' 'if (([string]$script:headBackend -ceq ''plc-sim'') -or ([string]$script:headBackend -ceq ''plc-bench'')) {' 'if ($true) {' @( @{ name = 'vendor-flag-untouched'; run = $vendorDeriveProbe } )
Test-MutantW 'unhomed-sets-the-flag' 'Update-HeadPlcNeedsReset' '$machineState.head_needs_reset = [bool]$need.need' '$machineState.head_needs_reset = ([bool]$need.need -or (@($machineState.z_unhomed).Count -gt 0))' @(
    @{ name = 'unhomed-is-no-cause'; run = { $u = Get-Case 'rs_unhomed'; (-not $u.need) -and ($u.cause -ceq '') } }
)
Test-MutantW 'baseline-never-taken' 'Update-HeadPlcNeedsReset' 'if (($null -eq $script:headPlcBootAck) -and ([long]$need.boot -ge 0)) { $script:headPlcBootAck = [long]$need.boot }' '' @(
    @{ name = 'baseline-is-the-first-status'; run = { $n = Get-Case 'rs_none'; ($null -ne $n.ack) -and ([long]$n.ack -eq 1) } },
    @{ name = 'restart-is-seen'; run = { $b = Get-Case 'rs_boot'; $b.need -and ($b.cause -ceq 'boot_count') } }
)
Test-MutantW 'cause-not-stored' 'Update-HeadPlcNeedsReset' '$script:headPlcResetCause = [string]$need.cause' '$script:headPlcResetCause = ''''' @(
    @{ name = 'latched-has-its-cause'; run = { $l = Get-Case 'rs_latched'; $l.need -and ($l.cause -ceq 'latched') } }
)
Test-MutantW 'text-not-stored' 'Update-HeadPlcNeedsReset' '$script:headPlcResetText = [string]$need.text' '$script:headPlcResetText = ''''' @(
    @{ name = 'fault-has-its-text'; run = { $f = Get-Case 'rs_fault'; $f.need -and ($f.text -like '*fault code 12*') } }
)
Test-MutantW 'flag-never-clears' 'Update-HeadPlcNeedsReset' '$machineState.head_needs_reset = [bool]$need.need' 'if ([bool]$need.need) { $machineState.head_needs_reset = $true }' @(
    @{ name = 'cleared-fault-clears-the-flag'; run = { $r = Get-Case 'rs_clear'; $r.need -and (-not $r.after.need) } }
)
Test-MutantW 'restart-time-not-cleared' 'Update-HeadPlcNeedsReset' '$machineState.head_restarted_at = $null' '' @(
    @{ name = 'cleared-fault-clears-the-time'; run = { $r = Get-Case 'rs_clear'; $r.need -and (-not $r.after.hasAt) } }
)
Test-MutantW 'tick-never-derives' 'Update-HeadPlcLink' 'if ($null -ne ${function:Update-HeadPlcNeedsReset}) { Update-HeadPlcNeedsReset }' '' @(
    @{ name = 'the-tick-sets-the-flag'; run = { $b = Get-Case 'rs_boot'; $b.need -and ($b.cause -ceq 'boot_count') } }
)

# 3. the callers, against what each said before: the plc lines are behind the backend test and follow the cause; the vendor lines are unchanged.
# A row is @(backend, cause, the PLC's text, the code under that backend, the plan check's head_rebooted, the chip). The flag is set by hand and
# nothing is ticked, so what is read is the caller's own line.
$vendorPreflightText = 'The head board announced itself again after the last head reset, so its lifts are not where they were believed to be'
$vendorWatchText = 'The head board announced itself again during the run'
$vendorRebootedText = 'The head board restarted (it announced itself on UDP 6666 at T0, after this session''s head reset), and its lifts ignore motion until the head reset has run again. Press Reset first. Nothing was sent.'
$callerRows = @(
    @('plc-sim', 'boot_count', 'the head PLC restarted (BOOT_COUNT 1 to 2)', 'head_rebooted', $true, $true),
    @('plc-sim', 'contract', 'the head PLC program does not match this software (the contract check failed)', 'head_plc_link', $false, $false),
    @('plc-sim', 'latched', 'the head PLC has a latched stop (state STOP_LATCHED, cause WATCHDOG)', 'head_plc_fault', $false, $false),
    @('plc-sim', 'fault', 'the head PLC reports a fault (fault code 12)', 'head_plc_fault', $false, $false),
    @('plc-sim', '', '', 'head_plc_fault', $false, $false),
    @('plc-bench', 'latched', 'the head PLC has a latched stop (state STOP_LATCHED, cause WATCHDOG)', 'head_plc_fault', $false, $false),
    @('plc-bench', 'boot_count', 'the head PLC restarted (BOOT_COUNT 1 to 2)', 'head_rebooted', $true, $true),
    @('vendor-udp', 'latched', 'stale text from a PLC world', 'head_rebooted', $true, $true),
    @('vendor-udp', '', '', 'head_rebooted', $true, $true),
    @('', 'latched', 'stale text from a PLC world', 'head_rebooted', $true, $true)
)
function Get-ResetCallerView($row, [string]$what) {
    $b = [string]$row[0]
    $saveB = $script:headBackend; $saveC = $script:headPlcResetCause; $saveT = $script:headPlcResetText
    $saveF = $machineState.head_needs_reset; $saveA = $machineState.head_restarted_at; $saveAl = $machineState.board_alerts
    try {
        $script:headBackend = $b; $script:headPlcResetCause = [string]$row[1]; $script:headPlcResetText = [string]$row[2]
        $machineState.head_needs_reset = $true; $machineState.head_restarted_at = 'T0'
        if ($what -ceq 'preflight') { $pf = Get-RunPreflightProblem @(1) $false; return @{ code = [string]$pf.code; text = [string]$pf.text } }
        if ($what -ceq 'watch') {
            $wr = @{ datum_id = [string]$machineState.datum_id; datum_source = [string]$machineState.datum_source; pick_mode = $false; limit0 = [long]0; held = $null; state = 'running' }
            $wp = Get-RunWatchProblem $wr
            return @{ code = [string]$wp.code; text = [string]$wp.text }
        }
        if ($what -ceq 'resolve') {
            $script:rrFault = ''
            $rr = @{ state = 'running'; hold_since_ms = $null }
            $res = & { function Stop-RunFault($r2, $c2, $t2) { $script:rrFault = [string]$c2 }; Resolve-RunRefusal $rr 'Some refusal that names no cause' }
            return @{ code = [string]$script:rrFault; res = [string]$res }
        }
        if ($what -ceq 'facts') { $fa = Get-RunPlanFacts; return @{ rebooted = [bool]$fa.head_rebooted } }
        if ($what -ceq 'chip') {
            Update-BoardLiveness
            $al = @(@($machineState.board_alerts) | Where-Object { ($null -ne $_) -and ([string]$_.code -ceq 'head_restarted') }).Count
            return @{ chip = ($al -gt 0) }
        }
        if ($what -ceq 'text') { return @{ text = [string](Get-HeadRebootedText) } }
        throw ('unknown view ' + $what)
    } finally {
        $script:headBackend = $saveB; $script:headPlcResetCause = $saveC; $script:headPlcResetText = $saveT
        $machineState.head_needs_reset = $saveF; $machineState.head_restarted_at = $saveA; $machineState.board_alerts = $saveAl
    }
}
function Get-ResetCallerProblems([string]$what) {
    $p = New-Object System.Collections.ArrayList
    foreach ($row in $callerRows) {
        $plc = (([string]$row[0] -ceq 'plc-sim') -or ([string]$row[0] -ceq 'plc-bench'))
        $tag = ([string]$row[0] + '/' + [string]$row[1])
        $v = Get-ResetCallerView $row $what
        $plcWhy = [string]$row[2]
        if ($plcWhy -eq '') { $plcWhy = 'the head PLC needs a reset' }
        $plcText = 'The head PLC is not ready for head motion: ' + $plcWhy + '. Nothing was sent.'
        if ($what -ceq 'preflight') {
            if ([string]$v.code -cne [string]$row[3]) { [void]$p.Add($tag + ': preflight code ' + [string]$v.code) }
            if ($plc) { if ([string]$v.text -cne $plcText) { [void]$p.Add($tag + ': preflight text ' + [string]$v.text) } }
            elseif ([string]$v.text -cne $vendorPreflightText) { [void]$p.Add($tag + ': the vendor preflight text changed: ' + [string]$v.text) }
        }
        if ($what -ceq 'watch') {
            if ([string]$v.code -cne [string]$row[3]) { [void]$p.Add($tag + ': watch code ' + [string]$v.code) }
            if ($plc) { if ([string]$v.text -cne $plcText) { [void]$p.Add($tag + ': watch text ' + [string]$v.text) } }
            elseif ([string]$v.text -cne $vendorWatchText) { [void]$p.Add($tag + ': the vendor watch text changed: ' + [string]$v.text) }
        }
        if ($what -ceq 'resolve') {
            if (([string]$v.code -cne [string]$row[3]) -or ([string]$v.res -cne 'fault')) { [void]$p.Add($tag + ': refusal resolved to ' + [string]$v.code + ' (' + [string]$v.res + ')') }
        }
        if ($what -ceq 'facts') { if ([bool]$v.rebooted -ne [bool]$row[4]) { [void]$p.Add($tag + ': the plan check''s head_rebooted is ' + [string]$v.rebooted) } }
        if ($what -ceq 'chip') { if ([bool]$v.chip -ne [bool]$row[5]) { [void]$p.Add($tag + ': the head_restarted chip is ' + [string]$v.chip) } }
        if ($what -ceq 'text') {
            if ($plc) {
                if ([string]$v.text -cne $plcText) { [void]$p.Add($tag + ': text ' + [string]$v.text) }
                if (([string]$v.text -match '6666|UDP|Press Reset') -or [regex]::IsMatch([string]$v.text, '[^\x00-\x7F]')) { [void]$p.Add($tag + ': the PLC text names the vendor port or the vendor Reset, or is not ASCII') }
            } elseif ([string]$v.text -cne $vendorRebootedText) { [void]$p.Add($tag + ': the vendor text changed: ' + [string]$v.text) }
        }
    }
    return @($p.ToArray())
}
try {
    New-PlcWorld
    foreach ($w in @(
        @('preflight', 'Get-RunPreflightProblem: the code follows the cause under plc, the text is the PLC''s, and the vendor line and text are as they were'),
        @('watch', 'Get-RunWatchProblem: the same, with the vendor text of the run'),
        @('resolve', 'Resolve-RunRefusal: a refusal that names no cause takes the cause''s fault under plc and head_rebooted under vendor-udp'),
        @('facts', 'Get-RunPlanFacts: head_rebooted is the BOOT_COUNT case only under plc and is the flag under vendor-udp'),
        @('chip', 'Update-BoardLiveness: the head_restarted chip is the BOOT_COUNT case only under plc and shows under vendor-udp'),
        @('text', 'Get-HeadRebootedText: the PLC text names the cause and not the vendor port, the vendor text is as it was')
    )) {
        $cp = @(Get-ResetCallerProblems ([string]$w[0]))
        Check ($cp.Count -eq 0) ('(L) ' + [string]$w[1] + ' (' + ($cp -join '; ') + ')')
    }
    $fcCases = @(@('boot_count', 'head_rebooted'), @('contract', 'head_plc_link'), @('latched', 'head_plc_fault'), @('fault', 'head_plc_fault'), @('', 'head_plc_fault'), @('anything else', 'head_plc_fault'))
    $fcList = @((Get-RunFaultCodes).faults)
    foreach ($fc in $fcCases) {
        $g = Get-RunFaultForResetCause ([string]$fc[0])
        Check (($g -ceq [string]$fc[1]) -and ($fcList -contains $g)) ('(L) Get-RunFaultForResetCause ''' + [string]$fc[0] + ''' is ' + [string]$fc[1] + ' and is on Get-RunFaultCodes'' list (got ' + $g + ')')
    }
} catch {
    'FAIL  (L) the caller checks threw: ' + $_.Exception.Message
    $fails = $fails + 1
}
$pPre = { @(Get-ResetCallerProblems 'preflight').Count -eq 0 }
$pWatch = { @(Get-ResetCallerProblems 'watch').Count -eq 0 }
$pResolve = { @(Get-ResetCallerProblems 'resolve').Count -eq 0 }
$pFacts = { @(Get-ResetCallerProblems 'facts').Count -eq 0 }
$pChip = { @(Get-ResetCallerProblems 'chip').Count -eq 0 }
$pText = { @(Get-ResetCallerProblems 'text').Count -eq 0 }
$plcTest = '[bool]$machineState.head_needs_reset -and (([string]$script:headBackend -ceq ''plc-sim'') -or ([string]$script:headBackend -ceq ''plc-bench''))'
Test-MutantW 'preflight-plc-line-for-all-backends' 'Get-RunPreflightProblem' ('if (' + $plcTest + ') {') 'if ([bool]$machineState.head_needs_reset) {' @( @{ name = 'vendor-line-reached-under-vendor'; run = $pPre } )
Test-MutantW 'preflight-plc-line-dropped' 'Get-RunPreflightProblem' ('if (' + $plcTest + ') {') 'if ($false) {' @( @{ name = 'plc-code-follows-cause'; run = $pPre } )
Test-MutantW 'preflight-cause-ignored' 'Get-RunPreflightProblem' 'return @{ code = (Get-RunFaultForResetCause ([string]$script:headPlcResetCause)); text = [string](Get-HeadRebootedText) }' 'return @{ code = ''head_rebooted''; text = [string](Get-HeadRebootedText) }' @( @{ name = 'plc-code-follows-cause'; run = $pPre } )
Test-MutantW 'watch-plc-line-for-all-backends' 'Get-RunWatchProblem' ('if (' + $plcTest + ') {') 'if ([bool]$machineState.head_needs_reset) {' @( @{ name = 'vendor-line-reached-under-vendor'; run = $pWatch } )
Test-MutantW 'watch-cause-ignored' 'Get-RunWatchProblem' 'return @{ code = (Get-RunFaultForResetCause ([string]$script:headPlcResetCause)); text = [string](Get-HeadRebootedText) }' 'return @{ code = ''head_rebooted''; text = [string](Get-HeadRebootedText) }' @( @{ name = 'plc-code-follows-cause'; run = $pWatch } )
Test-MutantW 'resolve-plc-line-for-all-backends' 'Resolve-RunRefusal' 'elseif ([bool]$machineState.head_needs_reset -and (([string]$script:headBackend -ceq ''plc-sim'') -or ([string]$script:headBackend -ceq ''plc-bench''))) {' 'elseif ([bool]$machineState.head_needs_reset -and $true) {' @( @{ name = 'vendor-line-reached-under-vendor'; run = $pResolve } )
Test-MutantW 'resolve-cause-ignored' 'Resolve-RunRefusal' '$fc = Get-RunFaultForResetCause ([string]$script:headPlcResetCause)' '$fc = ''head_rebooted''' @( @{ name = 'plc-code-follows-cause'; run = $pResolve } )
Test-MutantW 'facts-not-narrowed' 'Get-RunPlanFacts' '-and ([string]$script:headPlcResetCause -cne ''boot_count'')) { $f.head_rebooted = $false }' '-and $false) { $f.head_rebooted = $false }' @( @{ name = 'only-a-restart-is-head_rebooted'; run = $pFacts } )
Test-MutantW 'facts-narrowed-under-vendor' 'Get-RunPlanFacts' 'if ($f.head_rebooted -and (([string]$script:headBackend -ceq ''plc-sim'') -or ([string]$script:headBackend -ceq ''plc-bench'')) -and' 'if ($f.head_rebooted -and $true -and' @( @{ name = 'vendor-flag-unchanged'; run = $pFacts } )
Test-MutantW 'chip-not-narrowed' 'Update-BoardLiveness' '$plcQuiet = ((([string]$script:headBackend -ceq ''plc-sim'') -or ([string]$script:headBackend -ceq ''plc-bench'')) -and ([string]$script:headPlcResetCause -cne ''boot_count''))' '$plcQuiet = $false' @( @{ name = 'only-a-restart-shows-the-chip'; run = $pChip } )
Test-MutantW 'chip-narrowed-under-vendor' 'Update-BoardLiveness' '$plcQuiet = ((([string]$script:headBackend -ceq ''plc-sim'') -or ([string]$script:headBackend -ceq ''plc-bench'')) -and ([string]$script:headPlcResetCause -cne ''boot_count''))' '$plcQuiet = ([string]$script:headPlcResetCause -cne ''boot_count'')' @( @{ name = 'vendor-chip-unchanged'; run = $pChip } )
Test-MutantW 'rebooted-text-plc-branch-dropped' 'Get-HeadRebootedText' 'if (([string]$script:headBackend -ceq ''plc-sim'') -or ([string]$script:headBackend -ceq ''plc-bench'')) {' 'if ($false) {' @( @{ name = 'plc-text-names-the-cause'; run = $pText } )
Test-MutantW 'rebooted-text-plc-for-all-backends' 'Get-HeadRebootedText' 'if (([string]$script:headBackend -ceq ''plc-sim'') -or ([string]$script:headBackend -ceq ''plc-bench'')) {' 'if ($true) {' @( @{ name = 'vendor-text-unchanged'; run = $pText } )
Test-MutantW 'rebooted-text-names-the-vendor-port' 'Get-HeadRebootedText' 'return ("The head PLC is not ready for head motion: " + $plcWhy + ". Nothing was sent.")' 'return ("The head PLC is not ready for head motion: " + $plcWhy + ". Press Reset first (UDP 6666). Nothing was sent.")' @( @{ name = 'plc-text-names-no-vendor-port'; run = $pText } )
$resetCauseTable = { ((Get-RunFaultForResetCause 'boot_count') -ceq 'head_rebooted') -and ((Get-RunFaultForResetCause 'contract') -ceq 'head_plc_link') -and ((Get-RunFaultForResetCause 'latched') -ceq 'head_plc_fault') -and ((Get-RunFaultForResetCause 'fault') -ceq 'head_plc_fault') -and ((Get-RunFaultForResetCause '') -ceq 'head_plc_fault') }
Test-MutantW 'restart-is-a-fault' 'Get-RunFaultForResetCause' 'if ($cause -ceq ''boot_count'') { return ''head_rebooted'' }' '' @( @{ name = 'cause-table'; run = $resetCauseTable } )
Test-MutantW 'contract-is-a-fault' 'Get-RunFaultForResetCause' 'if ($cause -ceq ''contract'') { return ''head_plc_link'' }' '' @( @{ name = 'cause-table'; run = $resetCauseTable } )
Test-MutantW 'default-is-a-restart' 'Get-RunFaultForResetCause' 'return ''head_plc_fault''' 'return ''head_rebooted''' @( @{ name = 'cause-table'; run = $resetCauseTable } )

# ============ (M) KNOWN GAPS the world showed: pinned as they are, so that the step that closes one moves its pin ============
# These are NOT requirements. Each is a behaviour of the code as of step S12b that the model-clock world made visible, and each has a control that
# shows its cause. A step that closes a gap makes the pin fail, and that step moves the pin with its code (docs/SAFETY-RESIDUALS.md, step S12b).
try {
    $pk = Get-Case 'pick'
    Check (($pk.state -ceq 'stopped') -and ($pk.code -ceq 'frame_not_sent') -and ($pk.done -eq 0) -and ($pk.msg -like '*vacuum-off frame for nozzle 1 was not sent*')) ('(M) KNOWN GAP: under plc a pick-mode run stops at its first vacuum-off with frame_not_sent, because the executor reads the valve belief at once and a submitted OFF shows only after VALVE_STATE has read it (state ' + $pk.state + ', code ' + $pk.code + ', ' + $pk.done + ' placed: ' + $pk.msg + ')')
    $ar = Get-Case 'air_r'
    Check (($ar.state -ceq 'stopped') -and ($ar.code -ceq 'op_refused') -and ($ar.done -eq 1) -and ($ar.msg -like '*Z down refused (nozzle 2)*R of this nozzle is busy*')) ('(M) KNOWN GAP: under plc an air run that turns R then puts Z down is refused at that Z down (z_down_r_busy): the executor''s R busy window is the vendor r_timing, and the PLC''s R turn takes longer (state ' + $ar.state + ', code ' + $ar.code + ', ' + $ar.done + ' of ' + $ar.total + ': ' + $ar.msg + ')')
} catch {
    'FAIL  (M) the known-gap cases threw: ' + $_.Exception.Message
    $fails = $fails + 1
}
try {
    $dg = Get-Case 'drag'
    Check (($dg.tokHonest -ceq 'pending') -and ($dg.whyHonest -like '*z_not_up*')) ('(M) KNOWN GAP (step S10b, found by this world): a DENY never reaches the executor. The tick''s Update-GantryTokenRelease reads every answer before Step-Run runs, so the executor''s denial clock (token_wait_ms, 1000 ms) never starts, it re-sends a TOK on each pass and answers ''' + $dg.tokHonest + ''' after 60 ticks (3 s on the model clock), where the design says ''refused'' (gantry_token) after token_wait_ms. The gantry is never moved by it (G is not granted), so this is a stuck run and not a motion hazard (why: ' + $dg.whyHonest + ')')
} catch {
    'FAIL  (M) the DENY known-gap check threw: ' + $_.Exception.Message
    $fails = $fails + 1
}
Test-MutantW 'tick-leaves-the-answer' 'Update-GantryTokenRelease' '[void](Read-GantryTokAnswer)' '' @(
    @{ name = 'the-DENY-is-consumed-by-the-tick'; run = { $d = Get-Case 'drag'; ($d.tokHonest -ceq 'pending') -and ($d.whyHonest -like '*z_not_up*') } }
)
$script:caseDefs['air_r_fast'] = { New-PlcWorld @{} @{ rSpeed = 200000; rAccel = 1000000 }; $ended = Start-PlcAirRun 2; $s = Get-PlcRunSummary; $s.ended = $ended; return $s }
try {
    $af = Get-Case 'air_r_fast'
    Check (($af.state -ceq 'completed') -and ($af.done -eq 2)) ('(M) control: with the fake''s R fast enough to finish inside the executor''s window the same two-part run completes, so the refusal above is the R window and nothing else (state ' + $af.state + ', ' + $af.done + ' of ' + $af.total + ', code ''' + $af.code + ''')')
} catch {
    'FAIL  (M) the fast-R control threw: ' + $_.Exception.Message
    $fails = $fails + 1
}
Test-MutantW 'off-belief-at-once' 'Send-HeadPlcValve' 'Sync-HeadPlcValveBelief' ('Sync-HeadPlcValveBelief; $machineState.valves["v_$noz"] = $on') @(
    @{ name = 'pick-stops-at-the-first-vacuum-off'; run = { $k = Get-Case 'pick'; ($k.state -ceq 'stopped') -and ($k.code -ceq 'frame_not_sent') -and ($k.done -eq 0) } }
)

# The temporary directory of the model world and the end of the run.
try { Remove-HeadPlcSim } catch { }
try { Remove-Item -LiteralPath $simDir -Recurse -Force -ErrorAction Stop } catch { }
$script:headBackend = ''
'mutants: ' + $mutKilled + ' killed of ' + $mutTotal

"failures: $fails"
if ($fails -gt 0) { exit 1 }
exit 0
