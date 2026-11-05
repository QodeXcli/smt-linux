# Step S11e (docs/HEAD-BACKEND.md sections 4.1, 4.5, 4.6, 3.4, 4.7 and 8.1; docs/SAFETY-RESIDUALS.md, 2026-11-04, step S11e): the host-side suspect state of
# residual 10 and the E-stop proxy, run against the fake sidecar of scripts/sim/head_plc_sim.ps1 on machine_sim's model clock. Not a safety function.
#
# WARNING: the fake is the AUTHOR'S MODEL of the sidecar and of the PLC behind it (its header says so). A test that passes here shows that the host does what it is
# written to do against that model. It measures nothing about the PLC, a lift, a valve or a nozzle. The E-stop proxy is a GUESS about an event the server saw: it is not
# a reading of the E-stop, which is single-channel, cuts motor power and is read by nothing in this software, and no test here can make it one. Residual 10 is narrowed
# by the suspect state and NOT closed: if G0(a) or G0(b) is yes, an idle Z can fall with no event seen, keep COUNT_VALID and a count of 0, and be taken as homed; no
# answer to G0 can be recorded in the gate file today (decision 12 is pending), so the proxy has no off switch. A clearing tick is a person's word (residual 13). The
# standing residuals of docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers;
# there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the vendor
# boards acknowledge nothing; the effect of 106r on a Z lift is unproven; residual 8 (a stop accepted by two of three controllers) is open. A refusal here stops one
# sequence and no device. Decisions 15 and 17 are option A, decided; decisions 12, 16, 20 and 22 are pending where they are named.
# Not verified: Windows PowerShell 5.1 (the code is written to its rules). Nothing here sends to a machine address, writes to a PLC or commands motion.
#
# What it checks:
#   (A) static, on the syntax trees: the six one-line guarded calls of Note-HeadPlcEStopEvent (two in Test-GantryHealth, four in Sync-Hardware-State) each sit in a
#       try, behind the backend test, and before the safe state or the flag change that follows them in the same block; the two that follow a flag test sit before the
#       computation of $zmcLostStop; nothing else calls the proxy; the proxy and the marking functions name no sender, no wait, no journal writer and no ZMC call, and the
#       proxy names neither gantry.zmc_lost_stops nor the armed flag; the suspect mask is removed from in Clear-HeadPlcSuspect only, and assigned in two functions only;
#       the only caller of Clear-HeadPlcSuspect is Invoke-HeadInitPlc, with the path reset_declaration; headplc.ps1 writes no journal row.
#   (B) every event marks: a BOOT_COUNT change after the first status, a link loss after the link had been up (and a new socket), an abort with a Z move in flight, a
#       Z move ticket that ended LOST, and each of the five proxy events; the first status and the first link-up mark nothing; a stop with no move in flight marks
#       nothing; the proxy marks whatever gantry.zmc_lost_stops says and whether or not the machine is armed, and clears the parked pair's declaration; under vendor-udp
#       it does nothing; the parked pair is never in the mask.
#   (C) only the Reset's declaration clears: every other path name is refused; time, a recovered link, a TOK and a status do not clear; a tick on a suspect nozzle
#       becomes SET_COUNT 0, the clearing of the mark, the SUSPECT line and a wait for a status without the bit; an unticked suspect nozzle stays and stops the Reset
#       (nozzle_not_declared); a sidecar that still reports the nozzle puts the mark back (clear_not_confirmed) and leaves it undeclared.
#   (D) the section 4.1 table: z_homed, z_known and z_unhomed for a suspect nozzle; Get-HeadPlcInitState, Get-HeadPlcStatusBlock, Get-NozzleWorkGate,
#       New-HeadPlcZMoveOp, Get-HeadPlcZSyncPlan and Test-HeadPlcNozzleReady count a suspect nozzle as unconfirmed.
#   (E) the SUSPECT line: sent when the mask differs from what this sidecar was told, again for a new socket, again when a status after the settle time still lacks a
#       bit, before every TOK, and a TOK is not sent when the line could not be; the fake's arbiter denies the gantry token for a suspect axis (z_not_up).
#   (F) the stop-path functions are as before: Test-GantryHealth and Sync-Hardware-State still enter the safe state with the same reason and code (the proxy runs
#       first and changes neither), and the mark is already made when the safe state is entered.
#   (G) mutants, each in a child scope: a mutant that survives its probe fails the test.
#
# Run it as the other PowerShell tests run:
#   pwsh -NoProfile -File scripts/test_head_plc_suspect.ps1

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
$simDir = Join-Path ([System.IO.Path]::GetTempPath()) ('hpsus-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $simDir | Out-Null
. (Join-Path $PSScriptRoot 'sim/machine_sim.ps1')
$script:fakePath = Join-Path $PSScriptRoot 'sim/head_plc_sim.ps1'
. $script:fakePath

# ---- syntax trees ----
$script:headAst = $null
function Get-HeadAst {
    if ($null -eq $script:headAst) {
        $tk = $null; $er = $null
        $script:headAst = [System.Management.Automation.Language.Parser]::ParseFile($headPath, [ref]$tk, [ref]$er)
    }
    return $script:headAst
}
function Get-FnAst([string]$name) {
    $map = Get-ServerFunctionAsts $srv
    if ($map.ContainsKey($name)) { return $map[$name].ast }
    $hit = @((Get-HeadAst).FindAll({ param($a) ($a -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($a.Name -ceq $name) }, $true))
    if ($hit.Count -eq 1) { return $hit[0] }
    throw ('function ' + $name + ' is in none of the files, or in both')
}
function Get-FunctionTextAny([string]$name) {
    $a = Get-FnAst $name
    return [string]$a.Extent.Text
}
function Get-CommandsNamed($ast, [string]$name) {
    return @($ast.FindAll({ param($a) ($a -is [System.Management.Automation.Language.CommandAst]) -and ($a.GetCommandName() -ceq $name) }, $true))
}
function Get-ParentOfType($node, [type]$t) {
    $p = $node.Parent
    while ($null -ne $p) { if ($p -is $t) { return $p }; $p = $p.Parent }
    return $null
}

# The analysis of the six hook sites, on the text of webui-server.ps1: a list of problems, empty when every site is as section 4.5 has it. Sync-Hardware-State and
# Test-GantryHealth are found in the text that is passed, so an edited text can be judged by it.
function Get-HookProblems([string]$text) {
    $problems = New-Object System.Collections.ArrayList
    $tk = $null; $er = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tk, [ref]$er)
    # Combined review fixes, group server (report item g1-5): the three homing failure sites join the six, so the server calls the proxy in nine places. Report item g1-30: every call is voided.
    $expect = @{ 'Test-GantryHealth' = 'axis_alarm,y2_unlinked'; 'Sync-Hardware-State' = 'zmc_lost,zmc_lost,zmc_not_answering,zmc_restarted'
        'Stop-HomingSearch' = 'homing_search_failed'; 'Wait-HomeEdge' = 'homing_creep_ended'; 'Invoke-GantryHome' = 'homing_axis_alarm' }
    $total = @(Get-CommandsNamed $tree 'Note-HeadPlcEStopEvent').Count
    if ($total -ne 9) { [void]$problems.Add('the server calls the proxy in ' + $total + ' places, not nine') }
    foreach ($fnName in @('Test-GantryHealth', 'Sync-Hardware-State', 'Stop-HomingSearch', 'Wait-HomeEdge', 'Invoke-GantryHome')) {
        $fa = @($tree.FindAll({ param($a) ($a -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($a.Name -ceq $fnName) }, $true))
        if ($fa.Count -ne 1) { [void]$problems.Add($fnName + ' is not found once'); continue }
        $fn = $fa[0]
        $hooks = @(Get-CommandsNamed $fn 'Note-HeadPlcEStopEvent')
        $names = @($hooks | ForEach-Object { [string]$_.CommandElements[1].Value } | Sort-Object)
        if ((@($names) -join ',') -cne $expect[$fnName]) { [void]$problems.Add($fnName + ' names ' + (@($names) -join ',') + ' where ' + $expect[$fnName] + ' is expected') }
        foreach ($h in $hooks) {
            $nm = [string]$h.CommandElements[1].Value
            $tag = $fnName + ' / ' + $nm
            if ($null -eq (Get-ParentOfType $h ([System.Management.Automation.Language.TryStatementAst]))) { [void]$problems.Add($tag + ': not in a try') }
            # Report item g1-30: the call is [void](...), so the hashtable it returns never reaches a pipeline (a truthiness test or a capture added later would change behaviour only on the stop path).
            $hp1 = $h.Parent
            $hp2 = $null; $hp3 = $null
            if ($null -ne $hp1) { $hp2 = $hp1.Parent }
            if ($null -ne $hp2) { $hp3 = $hp2.Parent }
            $voided = (($hp1 -is [System.Management.Automation.Language.PipelineAst]) -and ($hp2 -is [System.Management.Automation.Language.ParenExpressionAst]) -and ($hp3 -is [System.Management.Automation.Language.ConvertExpressionAst]) -and ([string]$hp3.Type.TypeName.Name -ceq 'void'))
            if (-not $voided) { [void]$problems.Add($tag + ': the call is not voided ([void](...))') }
            $outerIf = $null
            $p = $h.Parent
            while ($null -ne $p) {
                if (($p -is [System.Management.Automation.Language.IfStatementAst]) -and ([string]$p.Clauses[0].Item1.Extent.Text).Contains('headBackend')) { $outerIf = $p; break }
                $p = $p.Parent
            }
            if ($null -eq $outerIf) { [void]$problems.Add($tag + ': not behind the backend test'); continue }
            $cond = [string]$outerIf.Clauses[0].Item1.Extent.Text
            if ((-not $cond.Contains('vendor-udp')) -or (-not $cond.Contains('function:Note-HeadPlcEStopEvent'))) { [void]$problems.Add($tag + ': the guard does not test vendor-udp and the function') }
            $blk = $outerIf.Parent
            if (($blk -isnot [System.Management.Automation.Language.StatementBlockAst]) -and ($blk -isnot [System.Management.Automation.Language.NamedBlockAst])) { [void]$problems.Add($tag + ': the guard is not in a statement block'); continue }
            $stmts = @($blk.Statements)
            $idx = [array]::IndexOf($stmts, $outerIf)
            for ($i = 0; $i -lt $idx; $i++) { if (@(Get-CommandsNamed $stmts[$i] 'Enter-SafeState').Count -gt 0) { [void]$problems.Add($tag + ': the safe state is entered before the call') } }
            $later = $false
            for ($i = $idx + 1; $i -lt $stmts.Count; $i++) { if (@(Get-CommandsNamed $stmts[$i] 'Enter-SafeState').Count -gt 0) { $later = $true } }
            if (($nm -ceq 'y2_unlinked') -or ($nm -ceq 'axis_alarm')) {
                if (-not $later) { [void]$problems.Add($tag + ': the safe state does not follow the call in its block') }
            }
            if (($nm -ceq 'zmc_not_answering') -or ($nm -ceq 'zmc_restarted')) {
                $zBefore = $false
                for ($i = 0; $i -lt $idx; $i++) {
                    if ($stmts[$i] -is [System.Management.Automation.Language.AssignmentStatementAst]) { if ($stmts[$i].Left.Extent.Text -ceq '$zmcLostStop') { $zBefore = $true } }
                }
                $zAfter = $false
                for ($i = $idx + 1; $i -lt $stmts.Count; $i++) {
                    if ($stmts[$i] -is [System.Management.Automation.Language.AssignmentStatementAst]) { if ($stmts[$i].Left.Extent.Text -ceq '$zmcLostStop') { $zAfter = $true } }
                }
                if ($zBefore -or (-not $zAfter)) { [void]$problems.Add($tag + ': not before the $zmcLostStop computation, so the flag could gate it') }
            }
            if ($nm -ceq 'zmc_lost') {
                $blockText = [string]$blk.Extent.Text
                $iHook = $blockText.IndexOf('Note-HeadPlcEStopEvent')
                $iSafe = $blockText.IndexOf('Enter-SafeState')
                $iFlag = $blockText.IndexOf('$machineState.gantry_enabled = $false')
                $firstChange = -1
                foreach ($x in @($iSafe, $iFlag)) { if (($x -ge 0) -and (($firstChange -lt 0) -or ($x -lt $firstChange))) { $firstChange = $x } }
                if (($firstChange -lt 0) -or ($iHook -lt 0) -or ($iHook -gt $firstChange)) { [void]$problems.Add($tag + ': not before the safe state or the flag change of its branch') }
            }
        }
    }
    return @($problems)
}

# ---- the harness ----
$script:inMutant = $false
function ConvertTo-IntSet($a) {
    $o = @()
    if ($null -ne $a) { foreach ($v in @($a)) { if ($null -ne $v) { $o += [int]$v } } }
    return (@($o | Sort-Object) -join ',')
}
function Test-SameSet($a, $b) { return ((ConvertTo-IntSet $a) -ceq (ConvertTo-IntSet $b)) }

# The model of the mutant harness (the init test's): a mutant of one function, with each of its probes. A probe is @{ name; run } and its run answers $true when the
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

# ---- the worlds ----
# A world on the fake sidecar with the arm model off: the link is up, a status has come, the suspect state has taken its baselines, and nothing is marked.
function New-World([hashtable]$o = @{}) {
    Remove-HeadPlcSim
    Reset-SimWorld @{}
    Install-HeadPlcSim $o
    $script:HeadPlcCfgWdogMs = 500
    $script:headPlcValvePolicy = 'hold'
    $script:machineState.armed = $false
    $script:machineState.gantry_enabled = $false
    Invoke-SimTicks 6
    [void](Take-HeadPlcSuspectRows)
    $script:simJournal.Clear()
}

# A stop served inside a wait (the init test's seam): replaced by the test's, which serves nothing, so the waits of the sequence run to their ends.
function Test-StopRequested { return $false }

# A world under the arm model, ARMED by the Reset route's own arm sequence (which leaves the Reset window open), with the machine armed: what Invoke-HeadInitPlc needs.
function New-ArmWorld([hashtable]$plcOpts = @{}) {
    Remove-HeadPlcSim
    Reset-SimWorld @{}
    $o = @{ armModel = $true }
    foreach ($k in $plcOpts.Keys) { $o[$k] = $plcOpts[$k] }
    Install-HeadPlcSim $o
    $script:headPlcValvePolicy = 'hold'
    $script:HeadPlcCfgWdogMs = 500
    $script:headPlcArmCall = $null
    $script:headPlcInitCall = $null
    $script:machineState.armed = $false
    $script:machineState.gantry_enabled = $false
    $script:feederSync.halt = $true
    $script:stopSync.halt = $true
    Invoke-SimTicks 6
    $a = Invoke-HeadPlcArm @{ source = 'reset' }
    if (-not [bool]$a.ok) { throw ('the arm of the arm world failed: ' + [string]$a.code + ' ' + [string]$a.why) }
    $script:machineState.armed = $true
    Invoke-SimTicks 4
    [void](Take-HeadPlcSuspectRows)
    $script:simJournal.Clear()
}

function New-Call([string]$declared = '', [string]$r8 = '') {
    return @{ req = $script:journalReq; source = 'reset'; declared = $declared; r8_look = $r8 }
}
function Get-Mask { return [long](Get-HeadPlcSuspectMask) }
function Get-MarkedNozzles { $r = @(); foreach ($k in @($script:headPlcSuspect.Keys)) { $r += ([int]$k + 1) }; return @($r | Sort-Object) }
function Get-MarkCause([int]$nozzle) {
    $k = [string]($nozzle - 1)
    if ($script:headPlcSuspect.ContainsKey($k)) { return [string]$script:headPlcSuspect[$k].cause }
    return ''
}
function Get-SuspectLinesSent { return @(Get-HeadPlcSimSuspectLines) }
# Combined review fixes, group server (report item r1-28): the server's tick reads the link's token answers (Read-GantryTokAnswer) and, for an answer to a TOK that this state does not hold, drops a DENY
# and releases a GRANT. A test that submits a TOK by itself (Submit-HeadPlcTok) and then reads its answer therefore pumps the link alone (the fake answers at the link's read), not the server's tick.
function Step-LinkOnly([int]$n) { for ($i = 0; $i -lt $n; $i++) { Advance-Sim 50.0; [void](Step-HeadPlcLink $false) } }
function Step-Suspect {
    $hl = $script:headLink
    Update-HeadPlcSuspect $hl ([double](Get-MonoMs))
}
# The six fitted, non-parked axes of the standard world are 0, 1, 2, 3, 5 and 7, so the mask of a full mark is 175.
$FitAll = @(0, 1, 2, 3, 5, 7)
$FitMask = 175

# Runs one Reset sequence and everything a check reads about it.
function Invoke-InitOnce($call) {
    Invoke-SimTicks 4
    $t0 = [double][MachineSim]::Now
    $r = Invoke-HeadInitPlc $call
    return @{ r = $r; ok = [bool]$r.ok; code = [string]$r.code; ms = ([double][MachineSim]::Now - $t0); rows = @(Take-HeadPlcSuspectRows)
        rx = @(Get-HeadPlcSimRx); declared = @($r.declared); undeclared = @($r.undeclared); homed = @($r.homed); cleared = @($r.suspect_cleared); steps = @($r.steps) }
}

# ============ (A) static ============
try {
    # The six hook sites, by the syntax tree of the server's text. The analysis is a function of the text, so that the same analysis can be run on edited texts below.
    $hp0 = @(Get-HookProblems $webText)
    Check ($hp0.Count -eq 0) ('(A) the nine calls of Note-HeadPlcEStopEvent (two in Test-GantryHealth, four in Sync-Hardware-State, three in the homing search: Stop-HomingSearch, Wait-HomeEdge, Invoke-GantryHome) are each voided, in a try, behind the backend test, before the safe state and before the $zmcLostStop computation' + $(if ($hp0.Count -gt 0) { ': ' + ($hp0 -join '; ') } else { '' }))
    $hookMut = @(
        @{ id = 'hook-removed'; from = 'try { [void](Note-HeadPlcEStopEvent ''y2_unlinked'') } catch { }'; to = '$null = 0' },
        @{ id = 'hook-bare-call'; from = 'try { [void](Note-HeadPlcEStopEvent ''zmc_not_answering'') } catch { }'; to = 'Note-HeadPlcEStopEvent ''zmc_not_answering''' },
        @{ id = 'hook-not-voided'; from = 'try { [void](Note-HeadPlcEStopEvent ''axis_alarm'') } catch { }'; to = 'try { Note-HeadPlcEStopEvent ''axis_alarm'' } catch { }' },
        @{ id = 'hook-without-backend-test'; from = '(([string]$script:headBackend -and [string]$script:headBackend -cne ''vendor-udp'') -and ($null -ne ${function:Note-HeadPlcEStopEvent})) { try { [void](Note-HeadPlcEStopEvent ''axis_alarm'') }'; to = '($true) { try { [void](Note-HeadPlcEStopEvent ''axis_alarm'') }' },
        @{ id = 'homing-search-hook-removed'; from = 'try { [void](Note-HeadPlcEStopEvent ''homing_search_failed'') } catch { }'; to = '$null = 0' },
        @{ id = 'homing-creep-hook-removed'; from = 'try { [void](Note-HeadPlcEStopEvent ''homing_creep_ended'') } catch { }'; to = '$null = 0' },
        @{ id = 'homing-alarm-hook-removed'; from = 'try { [void](Note-HeadPlcEStopEvent ''homing_axis_alarm'') } catch { }'; to = '$null = 0' },
        @{ id = 'hook-after-safe-state'; rx = '(?<hook>[ ]*if \(\(\[string\]\$script:headBackend[^\n]*Note-HeadPlcEStopEvent ''y2_unlinked''[^\n]*\n)(?<safe>[ ]*Enter-SafeState "Y2 is no longer[^\n]*\n)'; to = '${safe}${hook}' },
        @{ id = 'hook-after-zmc-lost-stops'; rx = '(?<hook>[ ]*if \(\(\[string\]\$script:headBackend[^\n]*Note-HeadPlcEStopEvent ''zmc_restarted''[^\n]*\n)(?<next>[ ]*\$zmcLostStop = [^\n]*\n)'; to = '${next}${hook}' },
        @{ id = 'seventh-call'; from = '$machineState.homing_active = $false
    $machineState.homing_blockers'; to = '$machineState.homing_active = $false
    try { [void](Note-HeadPlcEStopEvent ''extra'') } catch { }
    $machineState.homing_blockers' }
    )
    foreach ($hm in $hookMut) {
        $edited = $null
        if ($hm.ContainsKey('from')) {
            $cnt = ([regex]::Matches($webText, [regex]::Escape($hm.from))).Count
            if ($cnt -eq 1) { $edited = $webText.Replace($hm.from, $hm.to) }
        } else {
            $cnt = ([regex]::Matches($webText, $hm.rx)).Count
            if ($cnt -eq 1) { $edited = [regex]::Replace($webText, $hm.rx, $hm.to) }
        }
        if ($null -eq $edited) { 'FAIL  (A) hook mutant ' + $hm.id + ': its text occurs ' + $cnt + ' times in webui-server.ps1, not once'; $fails = $fails + 1; continue }
        $script:mutTotal = $script:mutTotal + 1
        $hpm = @(Get-HookProblems $edited)
        if ($hpm.Count -gt 0) { '  ok    (A) hook mutant ' + $hm.id + ' is caught (' + $hpm[0] + ')'; $script:mutKilled = $script:mutKilled + 1 }
        else { 'FAIL  (A) hook mutant ' + $hm.id + ' is not caught by the hook analysis'; $fails = $fails + 1 }
    }
    # Nothing else calls the proxy.
    $allCalls = @(Get-CommandsNamed (Get-HeadAst) 'Note-HeadPlcEStopEvent')
    $webTk = $null; $webEr = $null
    $webTree = [System.Management.Automation.Language.Parser]::ParseInput($webText, [ref]$webTk, [ref]$webEr)
    $webCalls = @(Get-CommandsNamed $webTree 'Note-HeadPlcEStopEvent')
    Check ($allCalls.Count -eq 0) '(A) headplc.ps1 itself never calls Note-HeadPlcEStopEvent (the events are the server''s)'
    Check ($webCalls.Count -eq 9) ('(A) webui-server.ps1 calls Note-HeadPlcEStopEvent in nine places and nowhere else (found ' + $webCalls.Count + ')')
    $inFns = @($webCalls | ForEach-Object { (Get-ParentOfType $_ ([System.Management.Automation.Language.FunctionDefinitionAst])).Name } | Sort-Object -Unique)
    Check ((@($inFns) -join ',') -ceq 'Invoke-GantryHome,Stop-HomingSearch,Sync-Hardware-State,Test-GantryHealth,Wait-HomeEdge') ('(A) ... and only in Test-GantryHealth, Sync-Hardware-State and the three homing failure sites (' + (@($inFns) -join ',') + ')')

    # The proxy and the marking functions do no I/O.
    $ioPattern = '^(Send-|Zmc-|Start-Sleep|Wait-|Write-Journal|Enter-SafeState|Invoke-WebRequest|Invoke-RestMethod|Start-Process|Test-Connection|ping|Submit-|Invoke-HeadPlcStopFire|Set-Content|Out-File|Add-Content)'
    foreach ($fnName in @('Note-HeadPlcEStopEvent', 'Add-HeadPlcSuspect', 'Add-HeadPlcSuspectRow', 'Clear-HeadPlcSuspect', 'Take-HeadPlcSuspectRows', 'Get-HeadPlcSuspectText',
            'Test-HeadPlcAxisSuspect', 'Test-HeadPlcStSuspectBit', 'Get-HeadPlcSuspectMask', 'Get-HeadPlcSuspectSummary', 'Get-HeadPlcSuspectFitAxes', 'Get-HeadPlcSuspectCauseWords',
            'Get-HeadPlcSuspectEventWords', 'Test-HeadPlcCountValid', 'Get-HeadPlcZInFlightAxes', 'Reset-HeadPlcSuspectState')) {
        $fa = Get-FnAst $fnName
        $cmds = @($fa.FindAll({ param($a) $a -is [System.Management.Automation.Language.CommandAst] }, $true))
        $bad = @($cmds | Where-Object { ([string]$_.GetCommandName()) -match $ioPattern } | ForEach-Object { [string]$_.GetCommandName() })
        $netType = @($fa.FindAll({ param($a) ($a -is [System.Management.Automation.Language.TypeExpressionAst]) -and ([string]$a.TypeName.Name).StartsWith('System.Net') }, $true))
        Check (($bad.Count -eq 0) -and ($netType.Count -eq 0)) ('(A) ' + $fnName + ' names no sender, no wait, no journal writer, no safe state and no network type' + $(if ($bad.Count -gt 0) { ' (' + ($bad -join ',') + ')' } else { '' }))
    }
    $proxyText = Get-FunctionTextAny 'Note-HeadPlcEStopEvent'
    Check (($proxyText -notmatch 'zmc_lost_stops') -and ($proxyText -notmatch 'gantryCfg') -and ($proxyText -notmatch '\.armed') -and ($proxyText -notmatch 'gantry_enabled')) '(A) Note-HeadPlcEStopEvent names neither gantry.zmc_lost_stops nor the armed or gantry-enabled flag: it is keyed on the event'
    Check ($proxyText -match 'plc-sim' -and $proxyText -match 'plc-bench') '(A) ... it acts under plc-sim and plc-bench only'
    Check ($headText -notmatch 'Write-Journal') '(A) headplc.ps1 writes no journal row (the server writes head.z_suspect from the queue)'

    # The mask: removed from in one function, assigned in two.
    $maskAssigns = @((Get-HeadAst).FindAll({ param($a) ($a -is [System.Management.Automation.Language.AssignmentStatementAst]) -and ($a.Left.Extent.Text -match '^\$script:headPlcSuspect(\[.*\])?$') }, $true))
    $assignFns = @($maskAssigns | ForEach-Object { $f = Get-ParentOfType $_ ([System.Management.Automation.Language.FunctionDefinitionAst]); if ($null -eq $f) { '(top level)' } else { [string]$f.Name } } | Sort-Object -Unique)
    Check ((@($assignFns) -join ',') -ceq '(top level),Add-HeadPlcSuspect,Reset-HeadPlcSuspectState') ('(A) $script:headPlcSuspect is assigned at the top level, in Add-HeadPlcSuspect and in Reset-HeadPlcSuspectState only (' + (@($assignFns) -join ',') + ')')
    $removes = @((Get-HeadAst).FindAll({ param($a) ($a -is [System.Management.Automation.Language.InvokeMemberExpressionAst]) -and ($a.Member.Extent.Text -ceq 'Remove') -and ($a.Expression.Extent.Text -ceq '$script:headPlcSuspect') }, $true))
    $removeFns = @($removes | ForEach-Object { [string](Get-ParentOfType $_ ([System.Management.Automation.Language.FunctionDefinitionAst])).Name } | Sort-Object -Unique)
    Check ((@($removeFns) -join ',') -ceq 'Clear-HeadPlcSuspect') ('(A) a mark is removed in Clear-HeadPlcSuspect only (' + (@($removeFns) -join ',') + ')')
    Check ($webText -notmatch 'headPlcSuspect\b(?!Rows)') '(A) webui-server.ps1 never touches the suspect mask'
    $clearCalls = @(Get-CommandsNamed (Get-HeadAst) 'Clear-HeadPlcSuspect')
    $clearFns = @($clearCalls | ForEach-Object { [string](Get-ParentOfType $_ ([System.Management.Automation.Language.FunctionDefinitionAst])).Name } | Sort-Object -Unique)
    Check (($clearCalls.Count -eq 1) -and ((@($clearFns) -join ',') -ceq 'Invoke-HeadInitPlc') -and ($clearCalls[0].CommandElements[2].Value -ceq 'reset_declaration')) '(A) Clear-HeadPlcSuspect has one caller, Invoke-HeadInitPlc, and it passes the path reset_declaration'
    Check (@(Get-CommandsNamed $webTree 'Clear-HeadPlcSuspect').Count -eq 0) '(A) webui-server.ps1 never calls Clear-HeadPlcSuspect'

    # The ticks: the pass, the flush before a TOK.
    $stp = Get-FnAst 'Step-HeadPlcLink'
    $upd = @(Get-CommandsNamed $stp 'Update-HeadPlcSuspect')
    Check (($upd.Count -eq 1) -and ($null -ne (Get-ParentOfType $upd[0] ([System.Management.Automation.Language.TryStatementAst])))) '(A) Step-HeadPlcLink calls Update-HeadPlcSuspect once, inside a try'
    $stpText = Get-FunctionTextAny 'Step-HeadPlcLink'
    $iUpd = $stpText.IndexOf('Update-HeadPlcSuspect $hl $now')
    Check (($iUpd -gt 0) -and ($stpText.IndexOf("'update_failed'", $iUpd) -gt $iUpd)) '(A) ... and a throw there marks every fitted Z (update_failed): a failure of the check never leaves a nozzle taken as known'
    $tokText = Get-FunctionTextAny 'Submit-HeadPlcTok'
    $iFlush = $tokText.IndexOf('Sync-HeadPlcSuspectLine $hl ([double](Get-MonoMs)) $true')
    $iTokSend = $tokText.IndexOf("Send-HeadLinkLine `$hl.sock ('TOK id=")
    Check (($iFlush -gt 0) -and ($iTokSend -gt $iFlush)) '(A) Submit-HeadPlcTok flushes the SUSPECT line before it sends the TOK'
    Check (($tokText.IndexOf('suspect_not_sent', $iFlush) -gt $iFlush) -and ($tokText.IndexOf('suspect_not_sent') -lt $iTokSend)) '(A) ... and returns without sending the TOK when the line could not be sent'
    $apl = Get-FunctionTextAny 'Update-HeadPlcLink'
    $iRows = $apl.IndexOf('Apply-HeadPlcSuspectRows')
    Check ($iRows -gt 0) '(A) Update-HeadPlcLink writes the queued head.z_suspect rows each pass'
    Check ((Get-FunctionTextAny 'Write-JournalHeadZSuspect').Contains('"head.z_suspect"')) '(A) the rows are head.z_suspect'
} catch {
    'FAIL  (A) the static checks threw: ' + $_.Exception.Message + ' at ' + [string]$_.InvocationInfo.ScriptLineNumber
    $fails = $fails + 1
}

# ============ (B) every event marks ============
try {
    # B1: the five proxy events.
    foreach ($ev in @('axis_alarm', 'y2_unlinked', 'zmc_lost', 'zmc_not_answering', 'zmc_restarted')) {
        New-World
        Check ((Get-Mask) -eq 0) ('(B) ' + $ev + ': nothing is marked before the event')
        $r = Note-HeadPlcEStopEvent $ev
        Check ((Test-SameSet $r.marked $FitAll) -and ((Get-Mask) -eq $FitMask)) ('(B) ' + $ev + ': every fitted Z that is not parked is marked (mask ' + (Get-Mask) + ')')
        Check ((Get-MarkCause 1) -ceq ('estop_proxy:' + $ev) -and (Get-MarkCause 8) -ceq ('estop_proxy:' + $ev)) ('(B) ... with the cause estop_proxy:' + $ev)
        Check ([bool]$r.declaration_cleared -and (-not [bool]$script:headPlcR8Declared) -and ([long]$script:headPlcR8DeclBoot -eq -1)) '(B) ... and the parked pair''s declaration is cleared'
        $rows = @(Take-HeadPlcSuspectRows)
        Check (($rows.Count -eq 1) -and ([string]$rows[0].data.event -ceq 'mark') -and ([string]$rows[0].data.cause -ceq ('estop_proxy:' + $ev)) -and (Test-SameSet $rows[0].data.nozzles @(1, 2, 3, 4, 6, 8)) -and ([string]$rows[0].data.via -ceq 'event')) '(B) ... one mark row is queued, naming the cause and the six nozzles'
        Check (([string]$rows[0].text).Contains('guessed') -and ([string]$rows[0].text).Contains('does not read the E-stop')) '(B) ... and its words say the proxy is a guess and that the server does not read the E-stop'
    }
    # B2: the proxy marks whatever gantry.zmc_lost_stops says and whether or not the machine is armed.
    foreach ($stops in @($true, $false)) {
        foreach ($armed in @($true, $false)) {
            New-World
            $script:gantryCfg.zmc_lost_stops = $stops
            $script:machineState.armed = $armed
            $script:machineState.gantry_enabled = $armed
            $r = Note-HeadPlcEStopEvent 'zmc_not_answering'
            Check ((Get-Mask) -eq $FitMask) ('(B) the proxy marks with gantry.zmc_lost_stops ' + $stops + ' and the machine armed ' + $armed)
        }
    }
    # B3: the proxy under other backends, and the cleaning of a name.
    New-World
    $script:headBackend = 'vendor-udp'
    $r = Note-HeadPlcEStopEvent 'zmc_lost'
    Check (((Get-Mask) -eq 0) -and (@($r.marked).Count -eq 0) -and (-not [bool]$r.declaration_cleared) -and [bool]$script:headPlcR8Declared) '(B) under vendor-udp the proxy marks nothing and leaves the declaration alone'
    $script:headBackend = ''
    $r = Note-HeadPlcEStopEvent 'zmc_lost'
    Check ((Get-Mask) -eq 0) '(B) with no backend set the proxy marks nothing'
    $script:headBackend = 'plc-bench'
    $r = Note-HeadPlcEStopEvent 'zmc_lost'
    Check ((Get-Mask) -eq $FitMask) '(B) under plc-bench the proxy marks'
    New-World
    $r = Note-HeadPlcEStopEvent 'Some Weird-Name!'
    Check ((Get-MarkCause 1) -ceq 'estop_proxy:_ome__eird__ame_') '(B) a name outside the five is still a mark, written as given after it is cleaned'
    $r2 = Note-HeadPlcEStopEvent 'zmc_lost'
    Check ((@($r2.marked).Count -eq 0) -and (-not [bool]$r2.declaration_cleared) -and ($script:headPlcSuspect['0'].n -eq 2) -and ((Get-MarkCause 1) -ceq 'estop_proxy:_ome__eird__ame_')) '(B) a second event on marked nozzles keeps the first cause, counts the event and queues no second mark'
    New-World
    [void](Add-HeadPlcSuspect @(4, 6) 'abort' '')
    Check ((Get-Mask) -eq 0) '(B) the parked pair (axes 4 and 6) can never be in the mask'

    # B4: BOOT_COUNT.
    New-World
    $hl = $script:headLink
    Step-Suspect
    Check ((Get-Mask) -eq 0) '(B) BOOT_COUNT: the same value on a later pass marks nothing'
    $hl.st.fields['boot'] = '2'
    Step-Suspect
    Check (((Get-Mask) -eq $FitMask) -and ((Get-MarkCause 1) -ceq 'boot_count') -and ([string]$script:headPlcSuspect['0'].detail -ceq '1 to 2')) '(B) BOOT_COUNT: a change after the first status marks every fitted Z, with the two values'
    $rows = @(Take-HeadPlcSuspectRows)
    Check (($rows.Count -eq 1) -and ([string]$rows[0].data.cause -ceq 'boot_count') -and ([string]$rows[0].text).Contains('restarted')) '(B) ... and queues one row that says the PLC restarted'
    Step-Suspect
    Check (@(Take-HeadPlcSuspectRows).Count -eq 0) '(B) ... a later pass at the new value queues nothing more'
    Reset-HeadPlcSuspectState
    $hl.st.fields['boot'] = '7'
    Step-Suspect
    Check ((Get-Mask) -eq 0) '(B) BOOT_COUNT: the first status of the process only sets the baseline, whatever its value'

    # B5: link loss.
    New-World
    $hl = $script:headLink
    $hl.lost = $true
    Step-Suspect
    Check (((Get-Mask) -eq $FitMask) -and ((Get-MarkCause 2) -ceq 'link_lost')) '(B) link loss: the lost flag after the link had been up marks every fitted Z'
    New-World
    $hl = $script:headLink
    $hl.linkUp = $false
    Step-Suspect
    Check (((Get-Mask) -eq $FitMask) -and ((Get-MarkCause 2) -ceq 'link_lost')) '(B) ... LINK down marks them too'
    [void](Take-HeadPlcSuspectRows)
    Step-Suspect
    Check (@(Take-HeadPlcSuspectRows).Count -eq 0) '(B) ... and a link that stays down is one event, not one for each pass'
    New-World
    $hl = $script:headLink
    $hl.sock = [pscustomobject]@{ sim = $true; again = 2 }
    Step-Suspect
    Check (((Get-Mask) -eq $FitMask) -and ((Get-MarkCause 2) -ceq 'link_lost')) '(B) ... and a new socket after the link had been up (a sidecar restarted) marks them'
    Reset-HeadPlcSuspectState
    $hl = $script:headLink
    $hl.linkUp = $false
    Step-Suspect
    Check ((Get-Mask) -eq 0) '(B) the first link-up of the process is not a loss: a link that was never up marks nothing (a residual stated in the S11e entry)'

    # B6: an abort with a Z move in flight, and a stop with none.
    New-ArmWorld
    Set-HeadPlcSimCount 1 -1000
    Invoke-SimTicks 6
    $op = @{ op = 'MOVE_ABS'; axes = @(1); targets = @(-3000); speeds = @(1000); accels = @(20000); deltas = @(2000) }
    $sub = Submit-HeadPlcOp $op
    Check ([bool]$sub.ok) '(B) abort: the move to be aborted is accepted'
    Invoke-SimTicks 8
    Check ((Get-Mask) -eq 0) '(B) abort: a move in flight marks nothing'
    [void](Invoke-HeadPlcStopFire 'test_abort')
    Invoke-SimTicks 6
    Check (((Get-Mask) -eq 2) -and ((Get-MarkCause 2) -ceq 'abort')) ('(B) abort: a stop that moves STOP_EPOCH with a Z move in flight marks that nozzle (2) and no other, cause abort (mask ' + (Get-Mask) + ')')
    New-ArmWorld
    Invoke-SimTicks 4
    [void](Invoke-HeadPlcStopFire 'test_idle')
    Invoke-SimTicks 6
    Check ((Get-Mask) -eq 0) '(B) abort: a stop with no Z move in flight marks nothing (STOP_EPOCH moved, nothing was running)'

    # B7: a Z move ticket that ended LOST.
    New-World
    $hl = $script:headLink
    $hl.tickets['41'] = @{ id = 41; kind = 'move'; state = 'LOST'; axes = @(3); seq = 9 }
    Step-Suspect
    Check (((Get-Mask) -eq 8) -and ((Get-MarkCause 4) -ceq 'lost_command') -and ([string]$script:headPlcSuspect['3'].detail -ceq 'ticket 41')) '(B) lost command: a Z move ticket that ended LOST marks its own axis (nozzle 4) with the ticket'
    [void](Take-HeadPlcSuspectRows)
    Step-Suspect
    Step-Suspect
    Check ((@(Take-HeadPlcSuspectRows).Count -eq 0) -and ($script:headPlcSuspect['3'].n -eq 1)) '(B) ... once for each ticket, not for each pass'
    New-World
    $hl = $script:headLink
    $hl.tickets['42'] = @{ id = 42; kind = 'valve'; state = 'LOST'; axes = @(3); seq = 10 }
    $hl.tickets['43'] = @{ id = 43; kind = 'move'; state = 'DONE'; axes = @(2); seq = 11 }
    Step-Suspect
    Check ((Get-Mask) -eq 0) '(B) ... a LOST valve ticket and a DONE move mark nothing'

    # B8: the quiet state.
    New-World
    Invoke-SimTicks 60
    Check (((Get-Mask) -eq 0) -and (@(Take-HeadPlcSuspectRows).Count -eq 0) -and (@(Get-SuspectLinesSent).Count -eq 0)) '(B) sixty quiet passes: nothing is marked, no row is queued and no SUSPECT line is sent'

    # B9: the rows reach the journal through the server's writer, once.
    New-World
    $script:journalSync = New-Object object
    [void](Note-HeadPlcEStopEvent 'zmc_restarted')
    Invoke-SimTicks 2
    $jr = @(Get-SimJournal 'head.z_suspect')
    Check (($jr.Count -eq 1) -and ([string]$jr[0].subj -ceq 'head') -and ([string]$jr[0].data.event -ceq 'mark') -and ([string]$jr[0].data.cause -ceq 'estop_proxy:zmc_restarted')) '(B) the server''s pass writes the queued mark as one head.z_suspect row for the head'
    Invoke-SimTicks 4
    Check (@(Get-SimJournal 'head.z_suspect').Count -eq 1) '(B) ... and writes it once'
    $script:journalSync = $null
    New-World
    [void](Note-HeadPlcEStopEvent 'zmc_restarted')
    Invoke-SimTicks 2
    Check (@(Get-SimJournal 'head.z_suspect').Count -eq 0) '(B) ... and writes none when the journal is off'
} catch {
    'FAIL  (B) threw: ' + $_.Exception.Message + ' at ' + [string]$_.InvocationInfo.ScriptLineNumber
    $fails = $fails + 1
}

# ============ (C) only the declaration clears ============
try {
    New-World
    [void](Note-HeadPlcEStopEvent 'zmc_lost')
    [void](Take-HeadPlcSuspectRows)
    foreach ($path in @('link_up', 'timeout', 'reset', 'status', 'time', '', 'Reset_Declaration', 'reset_declaration ')) {
        $c = Clear-HeadPlcSuspect @(0, 1, 2, 3, 5, 7) $path
        Check ((-not [bool]$c.ok) -and (@($c.cleared).Count -eq 0) -and ((Get-Mask) -eq $FitMask) -and ([string]$c.why).Contains('Reset declaration only')) ('(C) the path "' + $path + '" clears nothing')
    }
    Check (@(Take-HeadPlcSuspectRows).Count -eq 0) '(C) ... and queues no row'
    Invoke-SimTicks 400
    Check ((Get-Mask) -eq $FitMask) '(C) four hundred passes later the mask is as it was (time clears nothing)'
    $hl = $script:headLink
    $hl.lost = $true
    Invoke-SimTicks 2
    $hl.lost = $false
    Invoke-SimTicks 20
    Check ($hl.linkUp -and ((Get-Mask) -eq $FitMask)) '(C) a link that was lost and came back clears nothing'
    $tk = Submit-HeadPlcTok
    Step-LinkOnly 6
    $ans = Get-HeadPlcTokAnswer ([long]$tk.id)
    Check (([string]$ans.verb -ceq 'DENY') -and ((Get-Mask) -eq $FitMask)) '(C) a TOK that is denied clears nothing'
    $c = Clear-HeadPlcSuspect @(1, 3) 'reset_declaration'
    Check ([bool]$c.ok -and (Test-SameSet $c.cleared @(1, 3)) -and (Test-SameSet (Get-MarkedNozzles) @(1, 3, 6, 8))) '(C) the path reset_declaration clears the axes it is given and no others'
    $rows = @(Take-HeadPlcSuspectRows)
    Check (($rows.Count -eq 1) -and ([string]$rows[0].data.event -ceq 'clear') -and ([string]$rows[0].data.via -ceq 'reset_declaration') -and (Test-SameSet $rows[0].data.nozzles @(2, 4))) '(C) ... and queues one clear row that names the nozzles and the path'
    $c = Clear-HeadPlcSuspect @(1) 'reset_declaration'
    Check (([bool]$c.ok) -and (@($c.cleared).Count -eq 0) -and (@(Take-HeadPlcSuspectRows).Count -eq 0)) '(C) clearing an axis that is not marked clears nothing and queues no row'

    # The Reset's tick: every fitted nozzle ticked.
    New-ArmWorld
    [void](Note-HeadPlcEStopEvent 'zmc_lost')
    [void](Take-HeadPlcSuspectRows)
    Invoke-SimTicks 4
    Check ((Get-HeadPlcSimSuspectMask) -eq $FitMask) '(C) the sidecar was told the mask (SUSPECT line) and reports it'
    $c = Invoke-InitOnce (New-Call '1:2:3:4:6:8' '1')
    Check ($c.ok -and (Test-SameSet $c.declared @(1, 2, 3, 4, 6, 8))) ('(C) Reset with every suspect nozzle ticked declares them (SET_COUNT 0): ' + [string]$c.code)
    Check ((Get-Mask) -eq 0) '(C) ... and the marks are cleared'
    Check (Test-SameSet $c.cleared @(1, 2, 3, 4, 6, 8)) '(C) ... the result names the nozzles cleared'
    Check (((Get-HeadPlcSimSuspectMask) -eq 0) -and ((Get-HeadPlcSimSuspectLostMask) -eq 0)) '(C) ... the sidecar was told (SUSPECT axes=none) and no longer reports any'
    $lines = @(Get-SuspectLinesSent)
    Check (($lines.Count -ge 2) -and ([string]$lines[$lines.Count - 1].line -ceq 'SUSPECT axes=none')) '(C) ... the last SUSPECT line is axes=none, without an id'
    $iSet = -1; $iNone = -1
    for ($i = 0; $i -lt $c.rx.Count; $i++) {
        if (($iSet -lt 0) -and ([string]$c.rx[$i] -match '^REQ id=\d+ op=SET_COUNT')) { $iSet = $i }
        if ([string]$c.rx[$i] -ceq 'SUSPECT axes=none') { $iNone = $i }
    }
    Check (($iSet -ge 0) -and ($iNone -gt $iSet)) '(C) ... the SET_COUNT is sent first and the clearing line after it'
    Check ((@($c.rows).Count -eq 1) -and ([string]$c.rows[0].data.event -ceq 'clear') -and (Test-SameSet $c.rows[0].data.nozzles @(1, 2, 3, 4, 6, 8))) '(C) ... and one clear row is queued'
    $stepsText = (@($c.steps) -join ' | ')
    Check ($stepsText.Contains('cleared the suspect mark of')) '(C) ... and the steps say so'
    Check (@($c.undeclared).Count -eq 0) '(C) ... and no nozzle is left undeclared'

    # Some ticked, some not.
    New-ArmWorld
    [void](Note-HeadPlcEStopEvent 'zmc_lost')
    [void](Take-HeadPlcSuspectRows)
    $c = Invoke-InitOnce (New-Call '2' '1')
    Check ($c.ok -and (Test-SameSet $c.declared @(2)) -and (Test-SameSet (Get-MarkedNozzles) @(1, 3, 4, 6, 8))) '(C) a tick on nozzle 2 alone clears nozzle 2 alone'
    $und = @($c.undeclared)
    Check (Test-SameSet $und @(1, 3, 4, 6, 8)) ('(C) ... and the others are undeclared, so the route stops (' + ($und -join ',') + ')')
    $stop = Get-HeadPlcInitStop $c.r 'Reset stopped before the gantry moved: '
    Check (($null -ne $stop) -and ([string]$stop.code -ceq 'nozzle_not_declared') -and ([string]$stop.text).Contains('suspect')) '(C) ... with nozzle_not_declared and a reason that says suspect'
    Check ((Get-HeadPlcSimSuspectMask) -eq 173) '(C) ... and the sidecar still reports the five (mask 173)'

    # No tick at all: nothing is sent to the PLC for the suspect nozzles, and the mark stays.
    New-ArmWorld
    [void](Note-HeadPlcEStopEvent 'zmc_lost')
    [void](Take-HeadPlcSuspectRows)
    $c = Invoke-InitOnce (New-Call '' '1')
    $setCount = 0; foreach ($l in $c.rx) { if ([string]$l -match '^REQ id=\d+ op=SET_COUNT') { $setCount++ } }
    Check ($c.ok -and ($setCount -eq 0) -and ((Get-Mask) -eq $FitMask) -and (@($c.undeclared).Count -eq 6) -and (@($c.homed).Count -eq 0)) '(C) with no tick no SET_COUNT is sent, the marks stay, and no suspect nozzle is homed although every count is 0 and valid'

    # A suspect nozzle ticked while its count is valid and not 0: it is declared by SET_COUNT (it is not "by count").
    New-ArmWorld
    Set-HeadPlcSimCount 2 -400
    Invoke-SimTicks 4
    [void](Add-HeadPlcSuspect @(2) 'abort' '')
    [void](Take-HeadPlcSuspectRows)
    $c = Invoke-InitOnce (New-Call '3' '1')
    Check ($c.ok -and (Test-SameSet $c.declared @(3)) -and ((Get-Mask) -eq 0)) '(C) a suspect nozzle below its top is not raised by count; its tick is SET_COUNT 0 and clears the mark'
    $mv = 0; foreach ($l in $c.rx) { if ([string]$l -match '^REQ id=\d+ op=MOVE_(ABS|REL)') { $mv++ } }
    Check ($mv -eq 0) '(C) ... and no move was sent for it'
    # A tick on a nozzle that is not suspect and has a valid count is not used.
    New-ArmWorld
    [void](Add-HeadPlcSuspect @(2) 'abort' '')
    [void](Take-HeadPlcSuspectRows)
    $c = Invoke-InitOnce (New-Call '1:3' '1')
    Check ($c.ok -and (Test-SameSet $c.declared @(3)) -and (Test-SameSet (Get-MarkedNozzles) @()) -and (@($c.r.by_count) -contains 1)) '(C) a tick on a nozzle that is not suspect and has a valid count is not used (the PLC count decides)'

    # The sidecar does not drop the mask: the clearing is not confirmed, so the mark is put back and the nozzle stays undeclared.
    New-ArmWorld
    [void](Add-HeadPlcSuspect @(2) 'abort' '')
    [void](Take-HeadPlcSuspectRows)
    Invoke-SimTicks 6
    Check ((Get-HeadPlcSimSuspectMask) -eq 4) '(C) not confirmed: the sidecar holds the mask before the Reset'
    Set-HeadPlcSimSuspectIgnore $true
    $c = Invoke-InitOnce (New-Call '3' '1')
    Check (($c.ok) -and (-not (Test-SameSet $c.declared @(3))) -and (@($c.undeclared) -contains 3) -and ((Get-MarkCause 3) -ceq 'clear_not_confirmed')) '(C) not confirmed: a sidecar that still reports the nozzle puts the mark back (clear_not_confirmed) and leaves the nozzle undeclared'
    Check ($c.ms -ge 1900) ('(C) ... after waiting out the clear wait on the model clock (' + [Math]::Round($c.ms) + ' ms)')
    $stop = Get-HeadPlcInitStop $c.r 'Reset stopped before the gantry moved: '
    Check (($null -ne $stop) -and ([string]$stop.code -ceq 'nozzle_not_declared')) '(C) ... and the route stops'
    $kinds = @($c.rows | ForEach-Object { [string]$_.data.event })
    Check (($kinds -contains 'clear') -and ($kinds -contains 'mark')) '(C) ... and both the clear and the new mark are on record'
    Set-HeadPlcSimSuspectIgnore $false
    $c2 = Invoke-InitOnce (New-Call '3' '1')
    Check ($c2.ok -and (Test-SameSet $c2.declared @(3)) -and ((Get-Mask) -eq 0)) '(C) ... and a second Reset, once the sidecar takes the line, declares it'
} catch {
    'FAIL  (C) threw: ' + $_.Exception.Message + ' at ' + [string]$_.InvocationInfo.ScriptLineNumber
    $fails = $fails + 1
}

# ============ (D) the section 4.1 table ============
try {
    New-World
    $hl = $script:headLink
    $f = $hl.st.fields
    Check ((Test-HeadPlcCountValid $f 1) -and (Test-HeadPlcCountValid $f 1 $true)) '(D) an unmarked nozzle: COUNT_VALID, and z_known'
    [void](Add-HeadPlcSuspect @(1) 'abort' '')
    Check ((Test-HeadPlcCountValid $f 1) -and (-not (Test-HeadPlcCountValid $f 1 $true))) '(D) a marked nozzle: COUNT_VALID still set (the PLC keeps it), and not z_known'
    $f2 = @{}; foreach ($k in $f.Keys) { $f2[$k] = $f[$k] }
    $f2['suspect'] = '8'
    Check ((-not (Test-HeadPlcCountValid $f2 3 $true)) -and (Test-HeadPlcCountValid $f2 3)) '(D) the suspect= bit of the sidecar alone makes a nozzle not z_known'
    $f2['suspect'] = '16'
    Check (Test-HeadPlcCountValid $f2 4 $true) '(D) ... except for a parked axis, which is judged by the declaration and not by that bit'
    $f2['suspect'] = 'x'
    Check (Test-HeadPlcCountValid $f2 3 $true) '(D) ... and a suspect= word that is not a number carries nothing'
    Check ([string](Get-HeadPlcSuspectText 2 $f) -ceq (Get-HeadPlcSuspectCauseWords 'abort' '')) '(D) Get-HeadPlcSuspectText gives the host''s cause'
    Check (([string](Get-HeadPlcSuspectText 4 $f2)) -ceq '') '(D) ... and nothing for a nozzle that is not suspect'
    $f2['suspect'] = '8'
    Check (([string](Get-HeadPlcSuspectText 4 $f2)).Contains('sidecar reports it suspect')) '(D) ... and the sidecar''s own word when only the status reports it'

    # Get-HeadPlcInitState
    $st = Get-HeadPlcInitState $f $hl.tickets 8 $true
    $r2 = @($st.rows | Where-Object { [int]$_.n -eq 2 })[0]
    $r1 = @($st.rows | Where-Object { [int]$_.n -eq 1 })[0]
    Check (([bool]$r2.cv) -and ([bool]$r2.suspect) -and (-not [bool]$r2.known) -and (-not [bool]$r2.homed) -and (-not [bool]$r2.raise)) '(D) Get-HeadPlcInitState: a suspect nozzle with a valid count at 0 is cv, suspect, not known and not homed'
    Check (([bool]$r1.known) -and ([bool]$r1.homed) -and (-not [bool]$r1.suspect)) '(D) ... and an unmarked one is known and homed'
    Check ((@($st.undeclared) -contains 2) -and (@($st.unknown) -contains 2) -and (-not (@($st.homed) -contains 2)) -and ([string]$st.reasons['2']).Contains('suspect')) '(D) ... the suspect nozzle is unknown and undeclared, and its reason says it is suspect'
    Set-HeadPlcSimCount 1 -500
    Invoke-SimTicks 4
    $f = $script:headLink.st.fields
    $st = Get-HeadPlcInitState $f $script:headLink.tickets 8 $true
    Check (-not (@($st.raise) -contains 2)) '(D) a suspect nozzle below its top is never in the raise set (its count is not trusted)'

    # Get-HeadPlcStatusBlock
    $blk = Get-HeadPlcStatusBlock
    $b2 = @($blk.nozzles | Where-Object { [int]$_.n -eq 2 })[0]
    $b3 = @($blk.nozzles | Where-Object { [int]$_.n -eq 3 })[0]
    Check (([bool]$blk.suspect.any) -and (Test-SameSet $blk.suspect.nozzles @(2)) -and ([string]$blk.suspect.causes['2'] -ceq 'abort') -and ([long]$blk.suspect.mask -eq 2)) '(D) the status block carries the suspect summary: any, the nozzle, its cause and the mask'
    Check (([bool]$b2.suspect) -and ([string]$b2.suspect_cause -ceq 'abort') -and (-not [bool]$b2.known) -and ([bool]$b2.unhomed) -and ([bool]$b2.cv) -and (-not [bool]$b2.homed)) '(D) ... and the nozzle row: suspect, its cause, cv still set, not known, unhomed, not homed (the 4.1 table)'
    Check ((-not [bool]$b3.suspect) -and ([bool]$b3.known) -and (-not [bool]$b3.unhomed) -and ([string]$b3.suspect_cause -ceq '')) '(D) ... and an unmarked row: known and not unhomed'
    Check (($null -ne $blk.suspect.confirmed) -and ($blk.suspect.st_word -ge 0)) '(D) ... with the word the sidecar reports and whether it shows the host''s mask'

    # The gate, the Z move builder, the readback plan and the readiness test.
    $script:machineState.head_needs_reset = $false
    $script:machineState.z_state = $null
    $g2 = Get-NozzleWorkGate 2
    $g3 = Get-NozzleWorkGate 3
    Check (($null -ne $g2) -and ([string]$g2.code -ceq 'nozzle_unconfirmed') -and ([string]$g2.text).Contains('suspect') -and ([string]$g2.text).Contains('a stop aborted a Z move')) '(D) Get-NozzleWorkGate refuses a suspect nozzle as nozzle_unconfirmed, with its cause'
    Check (($null -eq $g3) -or ([string]$g3.code -ceq '')) '(D) ... and passes the next, unmarked one'
    $tick = $script:headLink.tickets
    $fz = $script:headLink.st.fields
    $dn = New-HeadPlcZMoveOp 2 500 0 100 100 $fz $tick 1000 20000 2
    Check ((-not [bool]$dn.ok) -and ([string]$dn.code -ceq 'z_unknown_raise_cap')) '(D) New-HeadPlcZMoveOp: a Z down move on a suspect nozzle is refused (z_unknown_raise_cap)'
    $up = New-HeadPlcZMoveOp 2 -100 0 100 100 $fz $tick 1000 20000 2
    Check (([bool]$up.ok) -and ([string]$up.op -ceq 'MOVE_REL') -and (-not [bool]$up.known)) '(D) ... an up move is the capped MOVE_REL, never a MOVE_ABS'
    $ok3 = New-HeadPlcZMoveOp 3 500 0 100 100 $fz $tick 1000 20000 2
    Check (([bool]$ok3.ok) -and ([string]$ok3.op -ceq 'MOVE_ABS') -and ([bool]$ok3.known)) '(D) ... and an unmarked nozzle still gets MOVE_ABS'
    $plan = @(Get-HeadPlcZSyncPlan $tick $fz 100 100)
    $p2 = @($plan | Where-Object { [int]$_.nozzle -eq 2 })[0]
    $p3 = @($plan | Where-Object { [int]$_.nozzle -eq 3 })[0]
    Check ((-not [bool]$p2.set) -and ([bool]$p3.set)) '(D) Get-HeadPlcZSyncPlan: a suspect count is not copied into the vendor record, and an unmarked one is'
    Check ((-not (Test-HeadPlcNozzleReady 2 $fz)) -and (Test-HeadPlcNozzleReady 3 $fz)) '(D) Test-HeadPlcNozzleReady: a suspect nozzle is not ready for a Z down'
    $script:headBackend = 'vendor-udp'
    $gv = Get-NozzleWorkGate 2
    Check (($null -eq $gv) -or ([string]$gv.code -cne 'nozzle_unconfirmed')) '(D) under vendor-udp the gate does not read the suspect state'
    $script:headBackend = 'plc-sim'
} catch {
    'FAIL  (D) threw: ' + $_.Exception.Message + ' at ' + [string]$_.InvocationInfo.ScriptLineNumber
    $fails = $fails + 1
}

# ============ (E) the SUSPECT line ============
try {
    New-World
    $hl = $script:headLink
    [void](Add-HeadPlcSuspect @(1, 3) 'abort' '')
    Step-Suspect
    $lines = @(Get-SuspectLinesSent)
    Check (($lines.Count -eq 1) -and ([string]$lines[0].line -ceq 'SUSPECT axes=1:3')) ('(E) a mask the sidecar was not told is sent: SUSPECT axes=1:3, with no id (' + $(if ($lines.Count -gt 0) { [string]$lines[0].line } else { 'none' }) + ')')
    Invoke-SimTicks 4
    Check (((Get-HeadPlcSimSuspectMask) -eq 10) -and ([long](Get-HeadPlcNumField $script:headLink.st.fields 'suspect') -eq 10)) '(E) ... and the sidecar holds it and reports it in the suspect= word of its status'
    Invoke-SimTicks 40
    Check (@(Get-SuspectLinesSent).Count -eq 1) '(E) ... and it is not sent again while the status shows it'
    # A new socket is a new sidecar.
    $hl.sock = [pscustomobject]@{ sim = $true; again = 3 }
    $fl = Sync-HeadPlcSuspectLine $hl ([double](Get-MonoMs)) $false
    Check (([bool]$fl.ok) -and ([bool]$fl.sent) -and (@(Get-SuspectLinesSent).Count -eq 2)) '(E) a new socket gets the line again, though the mask is unchanged (a restarted sidecar holds none)'
    $fl = Sync-HeadPlcSuspectLine $hl ([double](Get-MonoMs)) $false
    Check ((-not [bool]$fl.sent) -and (@(Get-SuspectLinesSent).Count -eq 2)) '(E) ... and once only'
    # Before a TOK.
    $n0 = @(Get-HeadPlcSimRx).Count
    $tk = Submit-HeadPlcTok
    $rx = @(Get-HeadPlcSimRx)
    $new = @(); if ($rx.Count -gt $n0) { $new = @($rx[$n0..($rx.Count - 1)]) }
    Check (([bool]$tk.ok) -and ($new.Count -ge 2) -and ([string]$new[$new.Count - 2] -ceq 'SUSPECT axes=1:3') -and ([string]$new[$new.Count - 1] -match '^TOK id=\d+ want=G$')) '(E) a TOK is preceded by the SUSPECT line even when the mask is unchanged'
    # No mask: no line before a TOK.
    New-World
    $n0 = @(Get-HeadPlcSimRx).Count
    $tk = Submit-HeadPlcTok
    $rx = @(Get-HeadPlcSimRx)
    $new = @(); if ($rx.Count -gt $n0) { $new = @($rx[$n0..($rx.Count - 1)]) }
    Check (([bool]$tk.ok) -and (@($new | Where-Object { ([string]$_).StartsWith('SUSPECT') }).Count -eq 0)) '(E) with nothing marked no SUSPECT line goes before a TOK'
    # A line that could not be sent: no TOK.
    New-World
    [void](Add-HeadPlcSuspect @(1) 'abort' '')
    $keepSim = $script:hpsim
    $script:hpsim = $null
    $tk = Submit-HeadPlcTok
    $script:hpsim = $keepSim
    Check ((-not [bool]$tk.ok) -and ([string]$tk.why).StartsWith('suspect_not_sent') -and ([bool]$script:headLink.lost) -and ([long]$tk.id -eq 0)) '(E) a SUSPECT line that cannot be sent stops the TOK (suspect_not_sent), and the link counts as lost, as for any other line'
    # A link already marked lost is not written to: no line, no TOK, nothing recorded as told, and the line goes out once the link is not lost.
    New-World
    [void](Add-HeadPlcSuspect @(1) 'abort' '')
    $script:headLink.lost = $true
    $n0 = @(Get-HeadPlcSimRx).Count
    $fl = Sync-HeadPlcSuspectLine $script:headLink ([double](Get-MonoMs)) $false
    $tk = Submit-HeadPlcTok
    Check ((-not [bool]$fl.ok) -and ([string]$fl.why -ceq 'link_lost') -and (-not [bool]$fl.sent) -and (@(Get-SuspectLinesSent).Count -eq 0) -and ([long]$script:headPlcSuspectSentMask -eq 0) -and (@(Get-HeadPlcSimRx).Count -eq $n0)) '(E) a link already marked lost is not written to: no SUSPECT line goes out and none is recorded as told'
    Check ((-not [bool]$tk.ok) -and ([string]$tk.why).StartsWith('suspect_not_sent') -and ([long]$tk.id -eq 0) -and (@(Get-HeadPlcSimRx).Count -eq $n0)) '(E) ... and no TOK is sent after it'
    $script:headLink.lost = $false
    $fl = Sync-HeadPlcSuspectLine $script:headLink ([double](Get-MonoMs)) $false
    Check (([bool]$fl.ok) -and ([bool]$fl.sent) -and (@(Get-SuspectLinesSent).Count -eq 1)) '(E) ... and once the link is not lost the same line is sent'
    # The status that lacks a bit the host holds, after the settle time.
    New-World
    [void](Add-HeadPlcSuspect @(1) 'abort' '')
    Set-HeadPlcSimSuspectIgnore $true
    Step-Suspect
    Invoke-SimTicks 4
    Check (@(Get-SuspectLinesSent).Count -eq 1) '(E) a line the sidecar did not apply: it is not sent again at once'
    Invoke-SimTicks 40
    $nLines = @(Get-SuspectLinesSent).Count
    Check ($nLines -ge 2) ('(E) ... it is sent again once a status after the settle time still lacks the bit (' + $nLines + ' lines)')
    Check ($nLines -le 5) ('(E) ... at most about once a second, not on every pass (' + $nLines + ' lines in about two seconds)')
    Set-HeadPlcSimSuspectIgnore $false
    Invoke-SimTicks 40
    $nAfter = @(Get-SuspectLinesSent).Count
    Invoke-SimTicks 60
    Check (((Get-HeadPlcSimSuspectMask) -eq 2) -and (@(Get-SuspectLinesSent).Count -eq $nAfter)) '(E) ... and once the sidecar applies it, it is not sent again'
    # The fake's arbiter (the model of GantryArbiter._homed): a suspect axis is not up.
    New-World
    $tk = Submit-HeadPlcTok
    Step-LinkOnly 6
    $ans = Get-HeadPlcTokAnswer ([long]$tk.id)
    Check ([string]$ans.verb -ceq 'GRANT') ('(E) control: with nothing marked the fake grants the gantry token (' + [string]$ans.verb + ' ' + [string]$ans.why + ')')
    New-World
    [void](Add-HeadPlcSuspect @(1) 'abort' '')
    $tk = Submit-HeadPlcTok
    Step-LinkOnly 6
    $ans = Get-HeadPlcTokAnswer ([long]$tk.id)
    Check (([string]$ans.verb -ceq 'DENY') -and ([string]$ans.why -ceq 'z_not_up') -and ([int]$ans.ax -eq 1)) ('(E) with axis 1 marked the fake denies the token, z_not_up on axis 1 (' + [string]$ans.verb + ' ' + [string]$ans.why + ')')
    New-World
    Set-HeadPlcSimSuspectLost 4
    Invoke-SimTicks 4
    $tk = Submit-HeadPlcTok
    Step-LinkOnly 6
    $ans = Get-HeadPlcTokAnswer ([long]$tk.id)
    Check (([string]$ans.verb -ceq 'DENY') -and ([string]$ans.why -ceq 'z_not_up') -and ([int]$ans.ax -eq 2)) '(E) the sidecar''s own suspect_lost bit alone also denies it'
    Check ((Get-Mask) -eq 0) '(E) ... without the host marking anything (the host reads that bit as suspect in the gate, not in its mask)'
    New-World
    [void](Note-HeadPlcEStopEvent 'zmc_lost')
    Invoke-SimTicks 40
    $script:hpsim.r8ok = $true
    Invoke-SimTicks 40
    Check (-not [bool]$script:hpsim.r8ok) '(E) the parked pair''s declaration cleared by the proxy reaches the sidecar in the next lease (r8ok=0)'
} catch {
    'FAIL  (E) threw: ' + $_.Exception.Message + ' at ' + [string]$_.InvocationInfo.ScriptLineNumber
    $fails = $fails + 1
}

# ============ (F) the stop-path functions are as before, and the mark is made before the safe state ============
try {
    New-World
    $script:safeLog = New-Object System.Collections.ArrayList
    $keepSafe = ${function:Enter-SafeState}
    function Enter-SafeState([string]$reason, [string]$code = '') {
        [void]$script:safeLog.Add(@{ reason = $reason; code = $code; mask = [long](Get-HeadPlcSuspectMask); cause = [string]$script:headPlcSuspect['1'].cause })
    }
    $script:machineState.gantry_enabled = $true
    $script:machineState.armed = $true
    Test-GantryHealth "0"
    $e = @($script:safeLog | Where-Object { $_.code -ceq 'y2_unlinked' })
    Check (($e.Count -eq 1) -and ([string]$e[0].reason -ceq 'Y2 is no longer linked to Y1 (LINK_AXIS(2)=0)')) '(F) Test-GantryHealth: the safe state is entered with its own reason and code (y2_unlinked), as before'
    Check (($e.Count -eq 1) -and ([long]$e[0].mask -eq $FitMask) -and ([string]$e[0].cause -ceq 'estop_proxy:y2_unlinked')) '(F) ... and the mark was already made when the safe state was entered'
    New-World
    $script:safeLog.Clear()
    $script:controllerConnected = $false
    $script:machineState.gantry_enabled = $true
    $script:machineState.armed = $true
    $script:gantryCfg.zmc_lost_stops = $true
    Sync-Hardware-State
    $e = @($script:safeLog | Where-Object { $_.code -ceq 'zmc_lost' })
    Check (($e.Count -eq 1) -and ([long]$e[0].mask -eq $FitMask) -and ([string]$e[0].reason).StartsWith('ZMC connection lost - machine disarmed')) '(F) Sync-Hardware-State, ZMC lost, zmc_lost_stops true: the safe state keeps its reason and code, and the mark came first'
    New-World
    $script:safeLog.Clear()
    $script:controllerConnected = $false
    $script:machineState.gantry_enabled = $true
    $script:machineState.armed = $true
    $script:gantryCfg.zmc_lost_stops = $false
    Sync-Hardware-State
    Check ((@($script:safeLog).Count -eq 0) -and ((Get-Mask) -eq $FitMask) -and ((Get-MarkCause 1) -ceq 'estop_proxy:zmc_lost') -and (-not [bool]$script:machineState.gantry_enabled)) '(F) ... with zmc_lost_stops false the machine does what it did (no safe state, the gantry flag cleared) and the proxy marks all the same'
    New-World
    $script:safeLog.Clear()
    $script:controllerConnected = $true
    $script:machineState.gantry_enabled = $true
    $script:machineState.armed = $true
    $script:gantryCfg.zmc_lost_stops = $true
    $script:machineState.datum_set = $true
    $keepZmc = ${function:Zmc-Exec}
    function Zmc-Exec([string]$c) {
        if ($c -ceq '?*task') { return 'Task:0 Running' }
        return (& $keepZmc $c)
    }
    Sync-Hardware-State
    Set-Item -Path function:Zmc-Exec -Value $keepZmc
    $e = @($script:safeLog | Where-Object { $_.code -ceq 'zmc_restarted' })
    Check (($e.Count -eq 1) -and ([long]$e[0].mask -eq $FitMask) -and ([string]$e[0].reason).StartsWith('ZMC program restarted')) '(F) Sync-Hardware-State, ZMC program restarted: the safe state keeps its reason and code, and the mark came first'
    New-World
    $script:safeLog.Clear()
    $script:controllerConnected = $true
    $script:machineState.gantry_enabled = $false
    $script:machineState.armed = $false
    $script:machineState.datum_set = $true
    $script:gantryCfg.zmc_lost_stops = $false
    function Zmc-Exec([string]$c) {
        if ($c -ceq '?*task') { return 'Task:0 Running' }
        return (& $keepZmc $c)
    }
    Sync-Hardware-State
    Set-Item -Path function:Zmc-Exec -Value $keepZmc
    Check (((Get-Mask) -eq $FitMask) -and ((Get-MarkCause 1) -ceq 'estop_proxy:zmc_restarted') -and (@($script:safeLog).Count -eq 0)) '(F) ... with zmc_lost_stops false and the machine disarmed the proxy marks all the same, and no safe state is entered, as before'
    Set-Item -Path function:Enter-SafeState -Value $keepSafe
    $script:gantryCfg.zmc_lost_stops = $true
    $script:controllerConnected = $true
} catch {
    'FAIL  (F) threw: ' + $_.Exception.Message + ' at ' + [string]$_.InvocationInfo.ScriptLineNumber
    $fails = $fails + 1
}

# ============ (G) mutants ============
# The probes: each answers $true when the check it stands for holds.
function Probe-CountValid {
    New-World
    $f = $script:headLink.st.fields
    [void](Add-HeadPlcSuspect @(1) 'abort' '')
    return ((Test-HeadPlcCountValid $f 1) -and (-not (Test-HeadPlcCountValid $f 1 $true)) -and (Test-HeadPlcCountValid $f 2 $true))
}
function Probe-ClearPath {
    New-World
    [void](Note-HeadPlcEStopEvent 'zmc_lost')
    $a = Clear-HeadPlcSuspect @(0, 1) 'timeout'
    $b = Clear-HeadPlcSuspect @(0) ''
    return ((-not [bool]$a.ok) -and (-not [bool]$b.ok) -and ((Get-Mask) -eq $FitMask))
}
function Probe-ClearWorks {
    New-World
    [void](Note-HeadPlcEStopEvent 'zmc_lost')
    $a = Clear-HeadPlcSuspect @(0, 1) 'reset_declaration'
    return (([bool]$a.ok) -and ((Get-Mask) -eq ($FitMask -band (-bnot 3))))
}
function Probe-ProxyStops {
    New-World
    $script:gantryCfg.zmc_lost_stops = $false
    [void](Note-HeadPlcEStopEvent 'zmc_not_answering')
    return ((Get-Mask) -eq $FitMask)
}
function Probe-ProxyDisarmed {
    New-World
    $script:machineState.armed = $false
    $script:machineState.gantry_enabled = $false
    [void](Note-HeadPlcEStopEvent 'zmc_not_answering')
    return ((Get-Mask) -eq $FitMask)
}
function Probe-ProxyDeclaration {
    New-World
    [void](Note-HeadPlcEStopEvent 'axis_alarm')
    return ((-not [bool]$script:headPlcR8Declared) -and ([long]$script:headPlcR8DeclBoot -eq -1))
}
function Probe-ProxyBackend {
    New-World
    $script:headBackend = 'vendor-udp'
    [void](Note-HeadPlcEStopEvent 'axis_alarm')
    $a = ((Get-Mask) -eq 0)
    $script:headBackend = 'plc-sim'
    [void](Note-HeadPlcEStopEvent 'axis_alarm')
    return ($a -and ((Get-Mask) -eq $FitMask))
}
function Probe-Parked {
    New-World
    [void](Add-HeadPlcSuspect @(4, 6, 1) 'abort' '')
    return ((Get-Mask) -eq 2)
}
function Probe-Boot {
    New-World
    $script:headLink.st.fields['boot'] = '2'
    Step-Suspect
    return (((Get-Mask) -eq $FitMask) -and ((Get-MarkCause 1) -ceq 'boot_count'))
}
function Probe-FirstStatus {
    New-World
    Reset-HeadPlcSuspectState
    $script:headLink.st.fields['boot'] = '7'
    Step-Suspect
    return ((Get-Mask) -eq 0)
}
function Probe-LinkLost {
    New-World
    $script:headLink.lost = $true
    Step-Suspect
    return (((Get-Mask) -eq $FitMask) -and ((Get-MarkCause 1) -ceq 'link_lost'))
}
function Probe-LinkEdge {
    New-World
    $script:headLink.lost = $true
    Step-Suspect
    Step-Suspect
    Step-Suspect
    return (((Get-Mask) -eq $FitMask) -and ($script:headPlcSuspect['0'].n -eq 1))
}
function Probe-NewSocket {
    New-World
    $script:headLink.sock = [pscustomobject]@{ sim = $true; again = 9 }
    Step-Suspect
    return (((Get-Mask) -eq $FitMask) -and ((Get-MarkCause 1) -ceq 'link_lost'))
}
function Probe-NeverUp {
    New-World
    Reset-HeadPlcSuspectState
    $script:headLink.linkUp = $false
    Step-Suspect
    return ((Get-Mask) -eq 0)
}
function Probe-Abort {
    New-ArmWorld
    Set-HeadPlcSimCount 1 -1000
    Invoke-SimTicks 6
    $op = @{ op = 'MOVE_ABS'; axes = @(1); targets = @(-3000); speeds = @(1000); accels = @(20000); deltas = @(2000) }
    $sub = Submit-HeadPlcOp $op
    Invoke-SimTicks 8
    [void](Invoke-HeadPlcStopFire 'test_abort')
    Invoke-SimTicks 6
    return (((Get-Mask) -eq 2) -and ((Get-MarkCause 2) -ceq 'abort'))
}
function Probe-AbortIdle {
    New-ArmWorld
    Invoke-SimTicks 4
    [void](Invoke-HeadPlcStopFire 'test_idle')
    Invoke-SimTicks 6
    return ((Get-Mask) -eq 0)
}
function Probe-Lost {
    New-World
    $script:headLink.tickets['41'] = @{ id = 41; kind = 'move'; state = 'LOST'; axes = @(3); seq = 9 }
    Step-Suspect
    $a = (((Get-Mask) -eq 8) -and ((Get-MarkCause 4) -ceq 'lost_command'))
    [void](Take-HeadPlcSuspectRows)
    Step-Suspect
    Step-Suspect
    return ($a -and (@(Take-HeadPlcSuspectRows).Count -eq 0) -and ($script:headPlcSuspect['3'].n -eq 1))
}
function Probe-LostValve {
    New-World
    $script:headLink.tickets['42'] = @{ id = 42; kind = 'valve'; state = 'LOST'; axes = @(3); seq = 10 }
    Step-Suspect
    return ((Get-Mask) -eq 0)
}
function Probe-LineNewSock {
    New-World
    $hl = $script:headLink
    [void](Add-HeadPlcSuspect @(1) 'abort' '')
    Step-Suspect
    $hl.sock = [pscustomobject]@{ sim = $true; again = 3 }
    $fl = Sync-HeadPlcSuspectLine $hl ([double](Get-MonoMs)) $false
    return (([bool]$fl.sent) -and (@(Get-SuspectLinesSent).Count -eq 2))
}
function Probe-LineBeforeTok {
    New-World
    [void](Add-HeadPlcSuspect @(1) 'abort' '')
    Step-Suspect
    $n0 = @(Get-HeadPlcSimRx).Count
    $tk = Submit-HeadPlcTok
    $rx = @(Get-HeadPlcSimRx)
    $new = @(); if ($rx.Count -gt $n0) { $new = @($rx[$n0..($rx.Count - 1)]) }
    return (([bool]$tk.ok) -and ($new.Count -ge 2) -and ([string]$new[$new.Count - 2] -ceq 'SUSPECT axes=1') -and ([string]$new[$new.Count - 1] -match '^TOK '))
}
function Probe-LineFail {
    New-World
    [void](Add-HeadPlcSuspect @(1) 'abort' '')
    $keepSim = $script:hpsim
    $script:hpsim = $null
    $tk = Submit-HeadPlcTok
    $script:hpsim = $keepSim
    return ((-not [bool]$tk.ok) -and ([string]$tk.why).StartsWith('suspect_not_sent'))
}
function Probe-LineLost {
    New-World
    [void](Add-HeadPlcSuspect @(1) 'abort' '')
    $script:headLink.lost = $true
    $n0 = @(Get-HeadPlcSimRx).Count
    $fl = Sync-HeadPlcSuspectLine $script:headLink ([double](Get-MonoMs)) $false
    $tk = Submit-HeadPlcTok
    return ((-not [bool]$fl.ok) -and (-not [bool]$fl.sent) -and (-not [bool]$tk.ok) -and (@(Get-SuspectLinesSent).Count -eq 0) -and (@(Get-HeadPlcSimRx).Count -eq $n0))
}
function Probe-LineResend {
    New-World
    [void](Add-HeadPlcSuspect @(1) 'abort' '')
    Set-HeadPlcSimSuspectIgnore $true
    Step-Suspect
    Invoke-SimTicks 44
    return (@(Get-SuspectLinesSent).Count -ge 2)
}
function Probe-InitState {
    New-World
    [void](Add-HeadPlcSuspect @(1) 'abort' '')
    $hl = $script:headLink
    $st = Get-HeadPlcInitState $hl.st.fields $hl.tickets 8 $true
    $r2 = @($st.rows | Where-Object { [int]$_.n -eq 2 })[0]
    return ((-not [bool]$r2.known) -and (-not [bool]$r2.homed) -and (@($st.undeclared) -contains 2))
}
function Probe-InitClear {
    New-ArmWorld
    [void](Note-HeadPlcEStopEvent 'zmc_lost')
    [void](Take-HeadPlcSuspectRows)
    $c = Invoke-InitOnce (New-Call '1:2:3:4:6:8' '1')
    return ($c.ok -and (Test-SameSet $c.declared @(1, 2, 3, 4, 6, 8)) -and ((Get-Mask) -eq 0) -and ((Get-HeadPlcSimSuspectMask) -eq 0))
}
function Probe-InitNotConfirmed {
    New-ArmWorld
    [void](Add-HeadPlcSuspect @(2) 'abort' '')
    [void](Take-HeadPlcSuspectRows)
    Invoke-SimTicks 6
    Set-HeadPlcSimSuspectIgnore $true
    $c = Invoke-InitOnce (New-Call '3' '1')
    return (($c.ok) -and (-not (Test-SameSet $c.declared @(3))) -and (@($c.undeclared) -contains 3) -and ((Get-MarkCause 3) -ceq 'clear_not_confirmed'))
}
function Probe-InitKnown {
    New-ArmWorld
    [void](Add-HeadPlcSuspect @(2) 'abort' '')
    [void](Take-HeadPlcSuspectRows)
    $c = Invoke-InitOnce (New-Call '' '1')
    return ($c.ok -and (@($c.undeclared) -contains 3) -and (-not (@($c.homed) -contains 3)) -and (@($c.homed) -contains 1))
}
function Probe-ZMove {
    New-World
    [void](Add-HeadPlcSuspect @(1) 'abort' '')
    $hl = $script:headLink
    $dn = New-HeadPlcZMoveOp 2 500 0 100 100 $hl.st.fields $hl.tickets 1000 20000 2
    return ((-not [bool]$dn.ok) -and ([string]$dn.code -ceq 'z_unknown_raise_cap'))
}
function Probe-SyncPlan {
    New-World
    [void](Add-HeadPlcSuspect @(1) 'abort' '')
    $hl = $script:headLink
    $plan = @(Get-HeadPlcZSyncPlan $hl.tickets $hl.st.fields 100 100)
    $p2 = @($plan | Where-Object { [int]$_.nozzle -eq 2 })[0]
    return (-not [bool]$p2.set)
}
function Probe-Ready {
    New-World
    [void](Add-HeadPlcSuspect @(1) 'abort' '')
    $hl = $script:headLink
    return ((-not (Test-HeadPlcNozzleReady 2 $hl.st.fields)) -and (Test-HeadPlcNozzleReady 3 $hl.st.fields))
}
function Probe-Summary {
    New-World
    [void](Add-HeadPlcSuspect @(1) 'abort' '')
    $s = Get-HeadPlcSuspectSummary $script:headLink.st.fields
    return (([bool]$s.any) -and (Test-SameSet $s.nozzles @(2)) -and ([long]$s.mask -eq 2))
}

try {
    Test-MutantW 'count-valid-ignores-suspect' 'Test-HeadPlcCountValid' 'if ($unlessSuspect -and (Test-HeadPlcAxisSuspect $axis $fields)) { return $false }' '$null = 0' @(@{ name = 'z_known'; run = { Probe-CountValid } })
    Test-MutantW 'any-path-clears' 'Clear-HeadPlcSuspect' 'if ($path -cne ''reset_declaration'') {' 'if ($false) {' @(@{ name = 'refuses other paths'; run = { Probe-ClearPath } })
    Test-MutantW 'path-compare-loose' 'Clear-HeadPlcSuspect' 'if ($path -cne ''reset_declaration'') {' 'if ($path -ne ''reset_declaration'') {' @(@{ name = 'case matters'; run = { New-World; [void](Note-HeadPlcEStopEvent 'zmc_lost'); $a = Clear-HeadPlcSuspect @(0) 'RESET_DECLARATION'; return ((-not [bool]$a.ok) -and ((Get-Mask) -eq $FitMask)) } })
    Test-MutantW 'clear-never-clears' 'Clear-HeadPlcSuspect' '[void]$script:headPlcSuspect.Remove($key)' '$null = 0' @(@{ name = 'the declaration clears'; run = { Probe-ClearWorks } })
    Test-MutantW 'proxy-gated-by-zmc-lost-stops' 'Note-HeadPlcEStopEvent' '$out.marked = @(Add-HeadPlcSuspect' 'if ($gantryCfg.zmc_lost_stops -eq $false) { return $out }; $out.marked = @(Add-HeadPlcSuspect' @(@{ name = 'marks with the flag false'; run = { Probe-ProxyStops } })
    Test-MutantW 'proxy-gated-by-armed' 'Note-HeadPlcEStopEvent' '$out.marked = @(Add-HeadPlcSuspect' 'if (-not [bool]$machineState.armed) { return $out }; $out.marked = @(Add-HeadPlcSuspect' @(@{ name = 'marks disarmed'; run = { Probe-ProxyDisarmed } })
    Test-MutantW 'proxy-keeps-declaration' 'Note-HeadPlcEStopEvent' '$script:headPlcR8Declared = $false' '$null = 0' @(@{ name = 'clears the parked declaration'; run = { Probe-ProxyDeclaration } })
    Test-MutantW 'proxy-ignores-backend' 'Note-HeadPlcEStopEvent' 'if (($b -cne ''plc-sim'') -and ($b -cne ''plc-bench'')) { return $out }' '$null = 0' @(@{ name = 'acts under plc only'; run = { Probe-ProxyBackend } })
    Test-MutantW 'proxy-marks-nothing' 'Note-HeadPlcEStopEvent' '$out.marked = @(Add-HeadPlcSuspect (Get-HeadPlcSuspectFitAxes)' '$out.marked = @(Add-HeadPlcSuspect @()' @(@{ name = 'marks the fitted Z'; run = { Probe-ProxyStops } })
    Test-MutantW 'parked-can-be-marked' 'Add-HeadPlcSuspect' 'if ($fit -notcontains $ai) { continue }' 'if ($false) { continue }' @(@{ name = 'parked pair is not in the mask'; run = { Probe-Parked } })
    Test-MutantW 'boot-edge-dropped' 'Update-HeadPlcSuspect' '} elseif ($boot -ne [long]$script:headPlcSuspectBoot) {' '} elseif ($false) {' @(@{ name = 'BOOT_COUNT marks'; run = { Probe-Boot } })
    Test-MutantW 'first-status-marks' 'Update-HeadPlcSuspect' 'if ([long]$script:headPlcSuspectBoot -lt 0) {' 'if ($false) {' @(@{ name = 'first status is a baseline'; run = { Probe-FirstStatus } })
    Test-MutantW 'link-loss-dropped' 'Update-HeadPlcSuspect' 'if ($script:headPlcSuspectWasUp) {' 'if ($false) {' @(@{ name = 'a loss marks'; run = { Probe-LinkLost } })
    Test-MutantW 'new-socket-dropped' 'Update-HeadPlcSuspect' 'if ($newSock -and $script:headPlcSuspectWasUp) {' 'if ($false) {' @(@{ name = 'a new socket marks'; run = { Probe-NewSocket } })
    Test-MutantW 'never-up-marks' 'Update-HeadPlcSuspect' '$script:headPlcSuspectWasUp = $false
            [void](Add-HeadPlcSuspect $fit ''link_lost'' '''')' '[void](Add-HeadPlcSuspect $fit ''link_lost'' '''')' @(@{ name = 'a loss is an edge'; run = { Probe-LinkEdge } })
    Test-MutantW 'abort-edge-dropped' 'Update-HeadPlcSuspect' 'if ($hit.Count -gt 0) {' 'if ($false) {' @(@{ name = 'an abort marks'; run = { Probe-Abort } })
    Test-MutantW 'abort-needs-no-move' 'Update-HeadPlcSuspect' 'if ($hit.Count -gt 0) {' 'if ($true) { $hit = @(0, 1, 2, 3, 5, 7) }; if ($true) {' @(@{ name = 'an idle stop marks nothing'; run = { Probe-AbortIdle } })
    Test-MutantW 'lost-ticket-dropped' 'Update-HeadPlcSuspect' 'if ([string]$t.state -cne ''LOST'') { continue }' 'continue' @(@{ name = 'a LOST ticket marks'; run = { Probe-Lost } })
    Test-MutantW 'lost-valve-marks' 'Update-HeadPlcSuspect' 'if ([string]$t.kind -cne ''move'') { continue }' '$null = 0' @(@{ name = 'a LOST valve ticket marks nothing'; run = { Probe-LostValve } })
    Test-MutantW 'lost-ticket-every-pass' 'Update-HeadPlcSuspect' 'if ([bool]$t.suspectNoted) { continue }' '$null = 0' @(@{ name = 'once for each ticket'; run = { Probe-Lost } })
    Test-MutantW 'socket-not-compared' 'Sync-HeadPlcSuspectLine' 'if (-not [object]::ReferenceEquals($hl.sock, $script:headPlcSuspectSentSock)) {' 'if ($false) {' @(@{ name = 'a new socket is told again'; run = { Probe-LineNewSock } })
    Test-MutantW 'no-line-before-tok' 'Sync-HeadPlcSuspectLine' 'if ((-not $need) -and $beforeTok -and ($mask -ne 0)) { $need = $true }' '$null = 0' @(@{ name = 'a TOK follows the line'; run = { Probe-LineBeforeTok } })
    Test-MutantW 'failed-send-is-ok' 'Sync-HeadPlcSuspectLine' '$hl.lost = $true' '$hl.lost = $true; return $out' @(@{ name = 'a failed line is not ok'; run = { Probe-LineFail } })
    Test-MutantW 'lost-link-written' 'Sync-HeadPlcSuspectLine' 'if ([bool]$hl.lost) {' 'if ($false) {' @(@{ name = 'a lost link is not written to'; run = { Probe-LineLost } })
    Test-MutantW 'no-resend' 'Sync-HeadPlcSuspectLine' 'if (($word -ge 0) -and (($word -band $mask) -ne $mask)) { $need = $true }' '$null = 0' @(@{ name = 'a missing bit is sent again'; run = { Probe-LineResend } })
    Test-MutantW 'tok-ignores-flush' 'Submit-HeadPlcTok' 'if (-not [bool]$fl.ok) {' 'if ($false) {' @(@{ name = 'no TOK without the line'; run = { Probe-LineFail } })
    Test-MutantW 'tok-without-flush' 'Submit-HeadPlcTok' '$fl = Sync-HeadPlcSuspectLine $hl ([double](Get-MonoMs)) $true' '$fl = @{ ok = $true; sent = $false; why = '''' }' @(@{ name = 'the line goes first'; run = { Probe-LineBeforeTok } })
    Test-MutantW 'known-is-count-valid' 'Get-HeadPlcInitState' '$row.known = ($row.cv -and (-not $row.suspect))' '$row.known = $row.cv' @(@{ name = 'a suspect nozzle is not known'; run = { Probe-InitState } }, @{ name = 'and is not homed by the Reset'; run = { Probe-InitKnown } })
    Test-MutantW 'reset-does-not-clear' 'Invoke-HeadInitPlc' '[void](Clear-HeadPlcSuspect $axesS ''reset_declaration'')' '$null = 0' @(@{ name = 'the tick clears the mark'; run = { Probe-InitClear } })
    Test-MutantW 'reset-does-not-wait' 'Invoke-HeadInitPlc' '$w4c = Wait-HeadPlcSuspectCleared $suspSet $gen' '$w4c = @{ how = ''ok''; why = '''' }' @(@{ name = 'a mark the sidecar keeps is put back'; run = { Probe-InitNotConfirmed } })
    Test-MutantW 'reset-trusts-unconfirmed' 'Invoke-HeadInitPlc' '[void](Add-HeadPlcSuspect $axesS ''clear_not_confirmed'' '''')' '$null = 0' @(@{ name = 'a mark the sidecar keeps is put back'; run = { Probe-InitNotConfirmed } })
    Test-MutantW 'zmove-ignores-suspect' 'New-HeadPlcZMoveOp' '(Test-HeadPlcCountValid $fields $axis $true)' '(Test-HeadPlcCountValid $fields $axis)' @(@{ name = 'no MOVE_ABS on a suspect nozzle'; run = { Probe-ZMove } })
    Test-MutantW 'syncplan-ignores-suspect' 'Get-HeadPlcZSyncPlan' '(Test-HeadPlcCountValid $fields $axis $true)' '(Test-HeadPlcCountValid $fields $axis)' @(@{ name = 'no copy of a suspect count'; run = { Probe-SyncPlan } })
    Test-MutantW 'ready-ignores-suspect' 'Test-HeadPlcNozzleReady' 'return (Test-HeadPlcCountValid $fields ($nozzle - 1) $true)' 'return (Test-HeadPlcCountValid $fields ($nozzle - 1))' @(@{ name = 'not ready for a Z down'; run = { Probe-Ready } })
    Test-MutantW 'summary-empty' 'Get-HeadPlcSuspectSummary' 'if (-not (Test-HeadPlcAxisSuspect $a $fields)) { continue }' 'continue' @(@{ name = 'the status block lists the nozzles'; run = { Probe-Summary } })
    Check ($script:mutKilled -eq $script:mutTotal) ('(G) mutants killed: ' + $script:mutKilled + ' of ' + $script:mutTotal)
} catch {
    'FAIL  (G) threw: ' + $_.Exception.Message + ' at ' + [string]$_.InvocationInfo.ScriptLineNumber
    $fails = $fails + 1
}

Remove-Item -Recurse -Force $simDir -ErrorAction SilentlyContinue
''
if ($fails -eq 0) { 'all checks passed' } else { 'failures: ' + $fails }
exit $(if ($fails -eq 0) { 0 } else { 1 })
