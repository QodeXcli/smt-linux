# Step S3 (docs/HEAD-BACKEND.md sections 1.2, 1.3, 1.5, 3.1 and 4.2): the head PLC code stays behind its guards. It reads
# headplc.ps1, webui-server.ps1 and the other root scripts by their syntax trees, and nothing else: it opens no socket, starts no
# process and moves nothing.
#
# What it checks:
#   (1) webui-server.ps1 dot-sources headplc.ps1 behind Test-Path. The backend default (vendor-udp) comes before the resolution,
#       and the resolution (Resolve-HeadBackend) comes before the first top-level Try-ConnectZmc call.
#   (2) Of the root-level scripts, only webui-server.ps1 calls a function that headplc.ps1 defines, and it calls exactly the
#       functions listed in $wantHits below (the set; each is named where it is first added, in the comments there). Each call sits inside a
#       try block, inside an if that tests $script:headBackend or ${function:<the callee>}. The other root scripts do not name any
#       headplc function at all, in code or in comments, so a parse error in one of them cannot hide a call.
#   (3) headplc.ps1 calls none of the functions that send to a board or move a machine (the frame senders, Try-ConnectZmc,
#       Invoke-Arm, the stop and supervision functions), and none of the process, web or ping commands. It calls Enter-SafeState
#       from one place only, Invoke-HeadBackendLatch, behind ${function:Enter-SafeState}.
#   (4) Invoke-Arm's first statement is the head-backend refusal, so no halt is released under any other backend.
#   (5) Invoke-SentinelDoor sends its head frames (the 106r and the blow-close frames, exactly two calls) only in the else branch
#       of a head-backend test, and that branch records one not_applicable entry for the head frames.
#   (6) The stop table carries the backend to the door's runspace (section 3.1), and no headplc function name is defined in any
#       other root script.
#   (7) Step S9c: Apply-HeadPlcTicketRows, the one writer of the head.plc_ticket rows of the link, is defined once in webui-server.ps1,
#       behind the backend test, and its one caller is the tick, behind its ${function:} guard. headplc.ps1 calls Write-Journal nowhere,
#       and its row builders name no journal write and no forbidden command.
#
# What it does NOT prove: that the guards are correct in every path, that the resolver is right, or anything about the PLC, the
# machine or any gate. Its checks are static: a green run says the calls are where section 9.3 says they are. The PowerShell 5.1
# run of this file is the one that matters for the machine PC, and it has not been done for this step.
#
#   pwsh -NoProfile -File scripts/test_head_backend_isolation.ps1                          (CI)
#   %WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_head_backend_isolation.ps1
#                                                                                (the machine PC)

$Root = Split-Path -Parent $PSScriptRoot
$fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { '  ok    ' + $what } else { 'FAIL  ' + $what; $script:fails = $script:fails + 1 }
}

# Parses one file. Returns the tree and the number of parse errors.
function Read-Tree([string]$path) {
    $tk = $null
    $er = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tk, [ref]$er)
    $n = 0
    if ($null -ne $er) { $n = @($er).Count }
    return [pscustomobject]@{ Tree = $tree; Errors = $n }
}

# The nearest ancestor of a node whose type name is the given one, or $null.
function Get-Ancestor($node, [string]$typeName) {
    $p = $node.Parent
    while ($null -ne $p) {
        if ($p.GetType().Name -ceq $typeName) { return $p }
        $p = $p.Parent
    }
    return $null
}

# Whether a call sits in the try (its body or its catch) and in an if whose first condition tests the head backend or the
# callee's ${function:} guard. The try must lie between the call and that if.
function Test-GuardedCall($call, [string]$callee) {
    $seenTry = $false
    $node = $call.Parent
    while ($null -ne $node) {
        if ($node.GetType().Name -ceq 'TryStatementAst') { $seenTry = $true }
        if ($node.GetType().Name -ceq 'IfStatementAst') {
            $cond = $node.Clauses[0].Item1.Extent.Text
            if ($seenTry -and ($cond.Contains('headBackend') -or $cond.Contains('function:' + $callee))) { return $true }
        }
        if ($node.GetType().Name -ceq 'FunctionDefinitionAst') { break }
        $node = $node.Parent
    }
    return $false
}

# The statements of a function body. The parser keeps a function's statements in Body.EndBlock (pwsh 7 gives Body.Statements as
# null for a function, so an index into it fails), and in Body.Statements in some other shapes. The first that holds them is used.
# Read by the caller with @(), which gives an empty array when there are none.
function Get-FnStatements($fnAst) {
    $st = $fnAst.Body.Statements
    if ($null -eq $st) { $st = $fnAst.Body.EndBlock.Statements }
    if ($null -eq $st) { return @() }
    return @($st)
}

# The else branch of an if is ElseClause, a StatementBlockAst (a property named ElseCase does not exist, and reading it gives $null).
# Whether a node lies inside the else branch of an if that tests the head backend, below the given function.
function Test-InBackendElse($node, $fnAst) {
    $p = $node.Parent
    while ($null -ne $p) {
        if ([object]::ReferenceEquals($p, $fnAst)) { break }
        if ($p.GetType().Name -ceq 'IfStatementAst' -and $null -ne $p.ElseClause) {
            $cond = $p.Clauses[0].Item1.Extent.Text
            $e = $p.ElseClause.Extent
            if ($cond.Contains('headBackend') -and ($node.Extent.StartOffset -ge $e.StartOffset) -and ($node.Extent.EndOffset -le $e.EndOffset)) { return $true }
        }
        $p = $p.Parent
    }
    return $false
}

# All command calls in a tree, as a flat array.
function Get-Commands($tree) {
    return @($tree.FindAll({ param($a) $a -is [System.Management.Automation.Language.CommandAst] }, $true))
}

# ============ the names headplc.ps1 defines, read from its syntax tree ============
$hpPath = Join-Path $Root 'headplc.ps1'
$hpRead = Read-Tree $hpPath
$hpNames = @()
$hpCmds = @()
try {
    Check ($hpRead.Errors -eq 0) '(2) headplc.ps1 parses with no error'
    $hpDefs = @($hpRead.Tree.FindAll({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
    foreach ($d in $hpDefs) { $hpNames += [string]$d.Name }
    Check ($hpNames.Count -ge 20) ('(2) headplc.ps1 defines its functions (found ' + $hpNames.Count + ')')
    $hpCmds = Get-Commands $hpRead.Tree
} catch {
    'FAIL  (2) the headplc.ps1 names could not be read: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (1) the dot-source, the default, the resolution, and the first top-level Try-ConnectZmc ============
try {
    $wPath = Join-Path $Root 'webui-server.ps1'
    $wRead = Read-Tree $wPath
    Check ($wRead.Errors -eq 0) '(1) webui-server.ps1 parses with no error'
    $wCmds = Get-Commands $wRead.Tree
    $dots = @()
    foreach ($c in $wCmds) {
        if (($c.InvocationOperator -eq [System.Management.Automation.Language.TokenKind]::Dot) -and $c.Extent.Text.Contains('headplc.ps1')) { $dots += $c }
    }
    Check ($dots.Count -eq 1) ('(1) webui-server.ps1 dot-sources headplc.ps1 once (found ' + $dots.Count + ')')
    $dotIf = $null
    if ($dots.Count -eq 1) { $dotIf = Get-Ancestor $dots[0] 'IfStatementAst' }
    Check (($null -ne $dotIf) -and $dotIf.Clauses[0].Item1.Extent.Text.Contains('Test-Path')) '(1) the dot-source sits behind Test-Path, so a missing headplc.ps1 is handled, not thrown'
    $dotLine = 0
    if ($dots.Count -ge 1) { $dotLine = $dots[0].Extent.StartLineNumber }
    $resLine = 0
    $resCalls = @()
    foreach ($c in $wCmds) { if ($c.GetCommandName() -ceq 'Resolve-HeadBackend') { $resCalls += $c } }
    if ($resCalls.Count -ge 1) { $resLine = $resCalls[0].Extent.StartLineNumber }
    $defLine = 0
    $defs = @($wRead.Tree.FindAll({ param($a) $a -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true))
    foreach ($a in $defs) {
        if ($a.Extent.Text -ceq ('$script:headBackend = ' + "'vendor-udp'")) { $defLine = $a.Extent.StartLineNumber; break }
    }
    Check (($defLine -gt 0) -and ($defLine -lt $resLine)) ('(1) the default backend (vendor-udp, line ' + $defLine + ') is set before the resolution (line ' + $resLine + ')')
    Check (($dotLine -gt 0) -and ($dotLine -lt $resLine)) ('(1) headplc.ps1 is loaded (line ' + $dotLine + ') before the resolution (line ' + $resLine + ')')
    $firstTop = 0
    foreach ($c in $wCmds) {
        if ($c.GetCommandName() -ceq 'Try-ConnectZmc') {
            $inFn = Get-Ancestor $c 'FunctionDefinitionAst'
            if ($null -eq $inFn) {
                if (($firstTop -eq 0) -or ($c.Extent.StartLineNumber -lt $firstTop)) { $firstTop = $c.Extent.StartLineNumber }
            }
        }
    }
    Check (($resLine -gt 0) -and ($resLine -lt $firstTop)) ('(1) the resolution (line ' + $resLine + ') comes before the first top-level Try-ConnectZmc call (line ' + $firstTop + ')')
} catch {
    'FAIL  (1) the dot-source and resolution checks threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (2) the callers of headplc.ps1 functions, over the root-level scripts ============
try {
    $rootFiles = @(Get-ChildItem -LiteralPath $Root -File -Filter '*.ps1' | Where-Object { $_.Name -cne 'headplc.ps1' })
    $hitsInServer = @()
    $serverGuarded = @()
    $otherHits = @()
    foreach ($f in $rootFiles) {
        if ($f.Name -ceq 'webui-server.ps1') {
            foreach ($c in $wCmds) {
                $nm = [string]$c.GetCommandName()
                if (($nm -ne '') -and ($hpNames -contains $nm)) {
                    $hitsInServer += $nm
                    $serverGuarded += ($nm + '@' + $c.Extent.StartLineNumber + '=' + [string](Test-GuardedCall $c $nm))
                }
            }
        } else {
            $text = [System.IO.File]::ReadAllText($f.FullName)
            foreach ($n in $hpNames) {
                if ([regex]::IsMatch($text, '(?i)\b' + [regex]::Escape($n) + '\b')) { $otherHits += ($f.Name + ' names ' + $n) }
            }
        }
    }
    # Step S3b adds Get-HeadBackendStatus, the status block's one call (docs/HEAD-BACKEND.md section 1.6), guarded in webui-server.ps1.
    # Step S6 adds the head PLC stop leg's three calls (docs/HEAD-BACKEND.md section 6.2), each behind the backend test or its ${function:} guard.
    # Step S7b adds the sidecar's calls (docs/HEAD-BACKEND.md sections 2.2 to 2.6, 7.1 and 7.3): the process, the HL1 line and its socket
    # send, the supervisor, the lease, the STOPPED line through Invoke-HeadPlcStopFire, the Reconnect refusal and the BYE-and-kill stop.
    # The list is a set: a name that is called in more than one place is listed once.
    # Step S8 adds the link client's calls (docs/HEAD-BACKEND.md sections 2.4, 2.8 and 7.1): Step-HeadPlcLink, the wait texts, the ticket state
    # and the ticket wait, and Get-HeadPlcProblem under Get-HeadBoardProblem. The lease line and its cadence are no longer called from the
    # server (Invoke-HeadLinkPass sends none), so they leave the list. Update-HeadPlcLink is defined in webui-server.ps1, not in headplc.ps1.
    $wantHits = @(
        'Get-HeadArmRefusal', 'Get-HeadBackendStatus', 'Get-HeadLinkDueAction', 'Get-HeadLinkHelloLine', 'Get-HeadPlcProblem',
        'Get-HeadPlcReconnectRefusal', 'Get-HeadPlcSafeStateText', 'Get-HeadPlcStoppedText', 'Get-HeadPlcTicketState', 'Invoke-HeadBackendLatch',
        'Invoke-HeadEvidenceCheck', 'Invoke-HeadPlcStopFire', 'Read-HeadLinkConfig', 'Register-HeadLinkLoss', 'Register-HeadLinkRestart',
        'Reset-HeadLinkSupervisor', 'Resolve-HeadBackend', 'Send-HeadLinkLine', 'Start-HeadLinkProcess', 'Start-HeadPlcStopLeg',
        'Step-HeadPlcLink', 'Stop-HeadLinkSidecar', 'Test-HeadLinkMainThread', 'Test-HeadLinkProcessAlive', 'Test-HeadPlcTicketReached',
        'Update-HeadPlcStopVerdict',
        # Combined review fix (r1 item 40, 2026-11-05): the HL1 socket's handle is made not inheritable by the stop leg's helper, behind its ${function:} guard in a try.
        'Set-HeadSocketNoInherit',
        # Combined review fix (g1 item 4, 2026-11-05): the newest fresh status is read by the pending-Z, R-busy and nozzle gates, each behind the ${function:} guard (in a try or its if).
        'Get-HeadPlcFreshFields',
        # Combined review fix (r1 items 10 and 23, 2026-11-05): a new sidecar session starts from closed tickets, and the tick prunes the old ended ones, each behind the ${function:} guard in a try.
        'Close-HeadPlcSessionTickets', 'Remove-HeadPlcOldTickets',
        # Combined review fix (r1 item 52, 2026-11-05): the Z route reads the depth bound the CFG line is built from, inside Move-NozzleZPlc's backend test and try.
        'Get-HeadPlcZLimitDepth',
        # Combined review fix (g1 item 26, 2026-11-05): the work gate names a parked nozzle (5 or 7) as parked, inside its backend test's try, behind its ${function:} guard.
        'Test-HeadPlcNozzleParked',
        # Step S9 adds the site branches' calls (docs/HEAD-BACKEND.md section 3.3): the valve op builders and the submit, the all-valves
        # builder, the valve mask and the belief, and the DONE sweep in the tick. Each sits behind the backend test in a try.
        'Get-HeadPlcBelievedValveOn', 'Get-HeadPlcValveMask', 'New-HeadPlcAllValvesOp', 'New-HeadPlcValveOp', 'Submit-HeadPlcOp', 'Update-HeadPlcDone',
        # Step S9b adds the site branches 4 and 6 and the two ticks (docs/HEAD-BACKEND.md section 3.3 and 2.3): the Z and R op builders, the Z
        # readback plan, the restart plan's applier, and Get-HeadPropertyValue, which reads plc.motion and the scale in Move-NozzleZPlc and
        # Move-NozzleRPlc (it is defined in headplc.ps1, so it counts here). Each call sits in the backend test's try, as the S9 calls do.
        'Get-HeadPlcZSyncPlan', 'Get-HeadPropertyValue', 'New-HeadPlcRMoveOp', 'New-HeadPlcZMoveOp', 'Set-HeadPlcRestartLoss',
        # Step S10b adds the gantry token's calls (docs/HEAD-BACKEND.md sections 5.1, 5.2 and 5.4): the TOK and REL lines, the answer read, the pending-Z
        # and R-busy tests, the Z-down gate and the strict belief, and the readiness part of the gate. Each sits behind the backend test or its guard.
        'Get-HeadPlcTokAnswer', 'Get-HeadPlcZDownGate', 'Send-HeadPlcRel', 'Submit-HeadPlcTok', 'Test-HeadPlcAnyZPending',
        'Test-HeadPlcNozzleBelievedDown', 'Test-HeadPlcNozzleReady', 'Test-HeadPlcRBusy',
        # Step S11 adds three calls (docs/HEAD-BACKEND.md section 4.7): the nozzle gate's pending-move and count tests, inside the backend test's try,
        # and the datum-route refusal, which the two datum routes call inside the backend test's try. Under vendor-udp none of them is called.
        'Get-HeadPlcDatumRouteRefusal', 'Test-HeadPlcAxisPending', 'Test-HeadPlcCountValid',
        # Step S12b adds two calls (docs/HEAD-BACKEND.md sections 2.4 and 4.1; docs/SAFETY-RESIDUALS.md, step S12b), both for the owner's review: the Z ticket's
        # wait state, which Get-NozzleZWaitState (the executor's dispatcher for wait_z) reads, and the head_needs_reset derivation, which Update-HeadPlcNeedsReset
        # (the tick) reads. Each sits behind the backend test and its ${function:} guard in a try. cycle.ps1 names neither, and under vendor-udp neither is called.
        'Get-HeadPlcResetNeed', 'Get-HeadPlcZWaitState',
        # Step S13 adds two calls (docs/HEAD-BACKEND.md sections 3.6 and 8; docs/SAFETY-RESIDUALS.md, step S13): the machine facts the /api/machine route
        # reads under a head-PLC backend (Get-HeadPlcMachineInfo: kind, host, port, the effective nozzle count and the parked ones), and the link table's
        # head row (Get-HeadPlcLinkRow), built once after the table and again when the status is answered. Each sits behind the backend test and its
        # ${function:} guard in a try. Under vendor-udp neither is called. Both are read-only: they read head-backend.json (the plc host and port) once per path, and the link state the tick keeps.
        'Get-HeadPlcLinkRow', 'Get-HeadPlcMachineInfo',
        # Step S11c adds two calls (docs/HEAD-BACKEND.md section 4.2; docs/SAFETY-RESIDUALS.md, step S11c): Invoke-HeadPlcArm, which Invoke-Arm calls first under
        # plc-sim and plc-bench (inside the backend test, behind its ${function:} guard, in a try that fails closed), and Test-HeadPlcStateArmed, which Invoke-Arm
        # reads after its gantry half to decide whether the line says the head is live (same guards). Step-HeadPlcLink, already listed, is called there once
        # more, guarded the same way. Under vendor-udp none of them is called, and the line Invoke-Arm printed is the one it always printed.
        'Invoke-HeadPlcArm', 'Test-HeadPlcStateArmed',
        # Step S11d adds four calls (docs/HEAD-BACKEND.md sections 4.2 to 4.4; docs/SAFETY-RESIDUALS.md, step S11d): Invoke-HeadInitPlc, which Invoke-HeadInit calls in
        # its PLC branch; Get-HeadPlcInitStop, which the homing route and /api/head/z-home call on the result (the stop before any gantry MOVE); Get-HeadPlcStatusBlock,
        # the part of /api/status that the Reset dialog reads; and Close-HeadPlcResetWindowIfOpen, the request loop's backstop for the window a Reset leaves open. Each
        # sits behind the backend test and its ${function:} guard in a try. Under vendor-udp none of them is called. headplc.ps1 writes no journal row: the server writes
        # head.reset_declared from the row that Invoke-HeadInitPlc builds.
        'Close-HeadPlcResetWindowIfOpen', 'Get-HeadPlcInitStop', 'Get-HeadPlcStatusBlock', 'Invoke-HeadInitPlc',
        # Step S11e adds three calls (docs/HEAD-BACKEND.md sections 4.5 and 4.7; docs/SAFETY-RESIDUALS.md, step S11e): Note-HeadPlcEStopEvent, the E-stop proxy, which the two
        # stop-path functions Test-GantryHealth and Sync-Hardware-State call in six places, each before the call that enters the safe state, behind the backend test and
        # its ${function:} guard in a try, with no I/O; Take-HeadPlcSuspectRows, which Apply-HeadPlcSuspectRows (the writer of the head.z_suspect rows) calls; and
        # Get-HeadPlcSuspectText, which Get-NozzleWorkGate calls to name the cause in its refusal of a suspect nozzle. Under vendor-udp none of them is called.
        'Get-HeadPlcSuspectText', 'Note-HeadPlcEStopEvent', 'Take-HeadPlcSuspectRows',
        # Step S14b adds one call (docs/HEAD-BACKEND.md section 6.6; docs/SAFETY-RESIDUALS.md, step S14b): Test-HeadPlcValveDrop, which Get-HeadResetKeptNozzles calls
        # as its first statement so that a Reset under the drop policy keeps no nozzle open. It sits behind its ${function:} guard in a try, reads script variables only
        # and is false under vendor-udp, so the vendor head reset reads Get-HeadResetKeptNozzles exactly as before.
        'Test-HeadPlcValveDrop'
        # Step S9c adds no headplc call from webui-server.ps1: Update-HeadPlcDone takes the link as a third argument (the same function), and
        # Apply-HeadPlcTicketRows is defined in webui-server.ps1, not in headplc.ps1, so it is not listed here (section (7) checks it).
    )
    $gotHits = @($hitsInServer | Sort-Object -Unique)
    $missingHits = @($wantHits | Where-Object { $gotHits -notcontains $_ })
    $extraHits = @($gotHits | Where-Object { $wantHits -notcontains $_ })
    Check (($missingHits.Count -eq 0) -and ($extraHits.Count -eq 0)) ('(2) webui-server.ps1 calls exactly the ' + $wantHits.Count + ' headplc functions listed in $wantHits (found: ' + ($gotHits -join ', ') + '; missing: ' + ($missingHits -join ', ') + '; extra: ' + ($extraHits -join ', ') + ')')
    $unguarded = @($serverGuarded | Where-Object { $_.EndsWith('=False') })
    Check ($unguarded.Count -eq 0) ('(2) every headplc call in webui-server.ps1 is inside a try and an if on the backend or its ${function:} guard' + $(if ($unguarded.Count -gt 0) { ' (unguarded: ' + ($unguarded -join '; ') + ')' } else { '' }))
    Check ($otherHits.Count -eq 0) ('(2) no other root-level script names a headplc function' + $(if ($otherHits.Count -gt 0) { ' (' + ($otherHits -join '; ') + ')' } else { '' }))
} catch {
    'FAIL  (2) the caller scan threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (3) headplc.ps1 calls nothing that sends to a board or moves a machine ============
try {
    $forbidden = @('Send-Head-Udp', 'Send-Gantry-Udp', 'Send-SentinelFrame', 'Try-ConnectZmc', 'Invoke-Arm', 'Invoke-SoftwareStop',
        'Invoke-Supervision', 'Sync-Hardware-State', 'Invoke-SentinelDoor', 'Invoke-WebRequest', 'Invoke-RestMethod', 'Start-Process',
        'Start-Job', 'Start-ThreadJob', 'Register-ObjectEvent', 'Test-Connection', 'Test-NetConnection')
    $badCalls = @()
    $enterCalls = @()
    foreach ($c in $hpCmds) {
        $nm = [string]$c.GetCommandName()
        if (($nm -ne '') -and ($forbidden -contains $nm)) { $badCalls += ($nm + '@' + $c.Extent.StartLineNumber) }
        if ($nm -ceq 'Enter-SafeState') { $enterCalls += $c }
    }
    Check ($badCalls.Count -eq 0) ('(3) headplc.ps1 calls none of the board, arm, stop, process or network commands' + $(if ($badCalls.Count -gt 0) { ' (' + ($badCalls -join '; ') + ')' } else { '' }))
    $hpText = [System.IO.File]::ReadAllText($hpPath)
    Check ((-not $hpText.Contains('UdpClient')) -and (-not $hpText.Contains('TcpClient')) -and (-not $hpText.Contains('Sockets.Socket'))) '(3) headplc.ps1 names no socket class'
    Check ($enterCalls.Count -eq 1) ('(3) headplc.ps1 calls Enter-SafeState once (found ' + $enterCalls.Count + ')')
    if ($enterCalls.Count -eq 1) {
        $encl = Get-Ancestor $enterCalls[0] 'FunctionDefinitionAst'
        $encName = ''
        if ($null -ne $encl) { $encName = [string]$encl.Name }
        Check ($encName -ceq 'Invoke-HeadBackendLatch') '(3) that call is in Invoke-HeadBackendLatch, the only latch'
        $guardIf = Get-Ancestor $enterCalls[0] 'IfStatementAst'
        $gOk = ($null -ne $guardIf) -and $guardIf.Clauses[0].Item1.Extent.Text.Contains('function:Enter-SafeState')
        Check $gOk '(3) that call sits behind ${function:Enter-SafeState}, so a missing server function is not thrown'
    }
} catch {
    'FAIL  (3) the headplc.ps1 call scan threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (4) Invoke-Arm refuses first, before any halt is released ============
try {
    $armFns = @($wRead.Tree.FindAll({ param($a) ($a -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($a.Name -ceq 'Invoke-Arm') }, $true))
    Check ($armFns.Count -eq 1) ('(4) Invoke-Arm is defined once (found ' + $armFns.Count + ')')
    if ($armFns.Count -eq 1) {
        $armBody = @(Get-FnStatements $armFns[0])
        $first = $armBody[0]
        $firstOk = $false
        if ($first -is [System.Management.Automation.Language.IfStatementAst]) {
            $aCond = $first.Clauses[0].Item1.Extent.Text
            $aBody = $first.Clauses[0].Item2.Extent.Text
            $firstOk = $aCond.Contains('headBackend') -and $aCond.Contains("-cne 'vendor-udp'") -and $aBody.Contains('return') -and $aBody.Contains('Get-HeadArmRefusal')
        }
        Check $firstOk '(4) the first statement of Invoke-Arm is the head-backend refusal, which returns before any halt is released'
    }
} catch {
    'FAIL  (4) the Invoke-Arm check threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (5) Invoke-SentinelDoor: the head frames only under vendor-udp, and one not_applicable entry otherwise ============
try {
    $doorFns = @($wRead.Tree.FindAll({ param($a) ($a -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($a.Name -ceq 'Invoke-SentinelDoor') }, $true))
    Check ($doorFns.Count -eq 1) ('(5) Invoke-SentinelDoor is defined once (found ' + $doorFns.Count + ')')
    if ($doorFns.Count -eq 1) {
        $door = $doorFns[0]
        $doorCmds = Get-Commands $door
        $headSends = @()
        $directSends = 0
        foreach ($c in $doorCmds) {
            $nm = [string]$c.GetCommandName()
            if ($nm -ceq 'Send-Head-Udp') { $directSends++ }
            if (($nm -ceq 'Send-SentinelFrame') -and ($c.CommandElements.Count -ge 2)) {
                $a1 = $c.CommandElements[1]
                if (($a1 -is [System.Management.Automation.Language.StringConstantExpressionAst]) -and ($a1.Value -ceq 'head')) { $headSends += $c }
            }
        }
        Check ($headSends.Count -eq 2) ('(5) Invoke-SentinelDoor has exactly two head frames, the 106r and the blow-close loop (found ' + $headSends.Count + ')')
        Check ($directSends -eq 0) '(5) Invoke-SentinelDoor never calls Send-Head-Udp directly; it goes through Send-SentinelFrame'
        $allInElse = $headSends.Count -gt 0
        foreach ($h in $headSends) { if (-not (Test-InBackendElse $h $door)) { $allInElse = $false } }
        Check $allInElse '(5) every head frame of the door is in the else branch of a test on the head backend'
        $backendIf = $null
        $ifs = @($door.FindAll({ param($a) $a -is [System.Management.Automation.Language.IfStatementAst] }, $true))
        foreach ($i in $ifs) {
            if (($null -ne $i.ElseClause) -and $i.Clauses[0].Item1.Extent.Text.Contains('headBackend')) { $backendIf = $i; break }
        }
        Check ($null -ne $backendIf) '(5) the door has an if on the head backend with an else branch'
        if ($null -ne $backendIf) {
            $naCount = 0
            $naInIf = $false
            foreach ($c in $doorCmds) {
                if ([string]$c.GetCommandName() -ceq 'Add-SentinelNotApplicable') {
                    $naCount++
                    if (($c.Extent.StartOffset -ge $backendIf.Clauses[0].Item2.Extent.StartOffset) -and ($c.Extent.EndOffset -le $backendIf.Clauses[0].Item2.Extent.EndOffset)) { $naInIf = $true }
                }
            }
            Check ($naCount -eq 1 -and $naInIf) '(5) the if branch of that test records one not_applicable entry for the head frames'
        }
    }
} catch {
    'FAIL  (5) the door check threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (6) the stop table and the door's runspace carry the backend; no name clash with other root scripts ============
try {
    $wText = [System.IO.File]::ReadAllText((Join-Path $Root 'webui-server.ps1'))
    $stopCopies = [regex]::Matches($wText, [regex]::Escape('headBackend = $script:headBackend')).Count
    $doorCopies = [regex]::Matches($wText, [regex]::Escape('$script:headBackend = $s.headBackend')).Count
    Check ($stopCopies -eq 1) ('(6) the stop table carries the backend to the door (found ' + $stopCopies + ')')
    Check ($doorCopies -eq 1) ('(6) the door runspace copies the backend from the stop table once (found ' + $doorCopies + ')')
    $clashes = @()
    foreach ($f in @(Get-ChildItem -LiteralPath $Root -File -Filter '*.ps1' | Where-Object { $_.Name -cne 'headplc.ps1' })) {
        $tr = Read-Tree $f.FullName
        foreach ($d in @($tr.Tree.FindAll({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))) {
            if ($hpNames -contains [string]$d.Name) { $clashes += ($f.Name + ' defines ' + $d.Name) }
        }
    }
    Check ($clashes.Count -eq 0) ('(6) no other root-level script defines a headplc function name' + $(if ($clashes.Count -gt 0) { ' (' + ($clashes -join '; ') + ')' } else { '' }))
} catch {
    'FAIL  (6) the stop-table or name-clash check threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (7) step S9c: the head.plc_ticket writer is in webui-server.ps1, behind the backend test; headplc.ps1 writes nothing ============
# Apply-HeadPlcTicketRows is the one place the S9c rows reach the journal. It is defined once. Its first statement is the backend test, and
# its one Write-Journal call sits inside that test. Its one caller is the tick (Update-HeadPlcLink), behind its own ${function:} guard. The
# row builders in headplc.ps1 (New-HeadPlcTicketRow and Add-HeadPlcTicketRow) name no journal call and no forbidden command, and headplc.ps1
# calls Write-Journal nowhere.
try {
    $applyDefs = @($wRead.Tree.FindAll({ param($a) ($a -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($a.Name -ceq 'Apply-HeadPlcTicketRows') }, $true))
    Check ($applyDefs.Count -eq 1) ('(7) Apply-HeadPlcTicketRows is defined once in webui-server.ps1 (found ' + $applyDefs.Count + ')')
    if ($applyDefs.Count -eq 1) {
        $apFn = $applyDefs[0]
        $apBody = @(Get-FnStatements $apFn)
        $apFirst = $apBody[0]
        $apFirstOk = $false
        if ($apFirst -is [System.Management.Automation.Language.IfStatementAst]) {
            $apCond = $apFirst.Clauses[0].Item1.Extent.Text
            $apFirstOk = $apCond.Contains('headBackend') -and $apCond.Contains('plc-sim') -and $apCond.Contains('plc-bench')
        }
        Check $apFirstOk '(7) the first statement of Apply-HeadPlcTicketRows is the backend test (plc-sim or plc-bench), before any row is read'
        $apWrites = @(Get-Commands $apFn | Where-Object { [string]$_.GetCommandName() -ceq 'Write-Journal' })
        Check ($apWrites.Count -eq 1) ('(7) Apply-HeadPlcTicketRows calls Write-Journal once (found ' + $apWrites.Count + ')')
        if (($apWrites.Count -eq 1) -and ($apFirst -is [System.Management.Automation.Language.IfStatementAst])) {
            $apBlock = $apFirst.Clauses[0].Item2.Extent
            $inBackend = ($apWrites[0].Extent.StartOffset -ge $apBlock.StartOffset) -and ($apWrites[0].Extent.EndOffset -le $apBlock.EndOffset)
            Check $inBackend '(7) that Write-Journal call is inside the backend test, so vendor-udp writes no row'
        }
    }
    # Combined review fix (g1 item 34, 2026-11-05): a second caller, Invoke-Stop, writes the rows queued before the stop ahead of the stop's own safe_state row. It sits behind the
    # same ${function:} guard in a try. The tick stays the first caller.
    $apCalls = @(Get-Commands $wRead.Tree | Where-Object { [string]$_.GetCommandName() -ceq 'Apply-HeadPlcTicketRows' })
    Check ($apCalls.Count -eq 2) ('(7) webui-server.ps1 calls Apply-HeadPlcTicketRows twice, in the tick and in the stop (found ' + $apCalls.Count + ')')
    if ($apCalls.Count -eq 2) {
        $apNames = @()
        $apGuardsOk = $true
        foreach ($apc in $apCalls) {
            $apCaller = Get-Ancestor $apc 'FunctionDefinitionAst'
            if ($null -ne $apCaller) { $apNames += [string]$apCaller.Name } else { $apNames += '' }
            $apGuard = Get-Ancestor $apc 'IfStatementAst'
            if (-not (($null -ne $apGuard) -and $apGuard.Clauses[0].Item1.Extent.Text.Contains('function:Apply-HeadPlcTicketRows'))) { $apGuardsOk = $false }
        }
        $apSorted = @($apNames | Sort-Object)
        Check (($apSorted.Count -eq 2) -and ($apSorted[0] -ceq 'Invoke-Stop') -and ($apSorted[1] -ceq 'Update-HeadPlcLink')) ('(7) those calls are in Update-HeadPlcLink, the tick, and Invoke-Stop (found ' + ($apNames -join ', ') + ')')
        Check $apGuardsOk '(7) each call sits behind ${function:Apply-HeadPlcTicketRows}, so a missing function is not thrown'
    }
    $rowFnNames = @('New-HeadPlcTicketRow', 'Add-HeadPlcTicketRow')
    $rowCallCount = 0
    $rowBad = @()
    foreach ($c in $hpCmds) {
        $encFn = Get-Ancestor $c 'FunctionDefinitionAst'
        if (($null -ne $encFn) -and ($rowFnNames -contains [string]$encFn.Name)) {
            $rowCallCount++
            $rnm = [string]$c.GetCommandName()
            if (($rnm -ceq 'Write-Journal') -or ($forbidden -contains $rnm)) { $rowBad += ($rnm + '@' + $c.Extent.StartLineNumber) }
        }
    }
    Check (($rowCallCount -gt 0) -and ($rowBad.Count -eq 0)) ('(7) the S9c row builders in headplc.ps1 call no journal write and no forbidden command (their calls: ' + $rowCallCount + '; bad: ' + ($rowBad -join '; ') + ')')
    $hpJournal = @($hpCmds | Where-Object { [string]$_.GetCommandName() -ceq 'Write-Journal' })
    Check ($hpJournal.Count -eq 0) ('(7) headplc.ps1 calls Write-Journal nowhere (found ' + $hpJournal.Count + ')')
} catch {
    'FAIL  (7) the S9c writer checks threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

"failures: $fails"
if ($fails -gt 0) { exit 1 }
exit 0
