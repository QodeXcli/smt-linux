# Offline test of the head PLC sidecar in the server (docs/HEAD-BACKEND.md sections 2.2 to 2.6, 7.1 and 7.3; step S7b). It reads
# webui-server.ps1 and headplc.ps1 by their syntax trees, loads the functions it runs from them, and runs the pure functions, the
# supervisor and the link's sends against stubs. One case opens a real socket on 127.0.0.1 and never reads from it, to show that a
# full socket is not written past its buffers and that the send is not retried.
#
#   pwsh -NoProfile -File scripts/test_head_plc_link.ps1                                       (CI)
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_head_plc_link.ps1     (the machine PC, 5.1)
#
# Nothing reaches a machine. The only sockets are loopback sockets that this test opens. The sidecar process is never started:
# its start is checked for its refusal paths only. No ZMC, no board, no PLC and no motion. The test writes nothing to disk.
#
# Cases.
#   (1) Source: both files parse; each step S7b function is defined once; the sidecar's start is a top-level statement after the
#       stop leg's start and before the request loop, under the backend test; Invoke-HeadLinkPass is a top-level statement of the loop
#       after the tick; the lease line is built and sent only in Step-HeadPlcLink (step S8; before S8 it was Invoke-HeadLinkPass), and
#       the HELLO only in Start-HeadLinkSidecar;
#       the Reconnect route refuses before it acts, sits after the busy gate, and is on no read list; the shutdown BYE follows the
#       loop, under the backend test; SetNudgePort follows the process's start; Invoke-HeadPlcStopFire sends STOPPED after the fire and
#       not on the vendor-udp path; the connect is to loopback only.
#   (2) Language level: no ternary, null-conditional, null-coalescing, pipeline chain, -Parallel, Join-String, -AsHashtable or -AsArray
#       in the new code, by the parser's nodes and tokens (Windows PowerShell 5.1 is the machine PC's host).
#   (3) ASCII: headplc.ps1, this file and the new server functions hold no character above 127.
#   (4) The pure functions: the argument text and its quoting, the READY parse, the token, the HELLO, LEASE and STOPPED lines, the lease
#       cadence, the main-thread check, the error code, the backoff, the refusal of Reconnect, the start's refusal paths.
#   (5) The HL1 send through stub sockets: no link, not writable, sent, short write, WOULDBLOCK, another error. Each send is made once.
#   (6) A real loopback socket that is never read: the sends stop being accepted, and Send-HeadLinkLine has one send and no loop.
#   (7) Invoke-HeadPlcStopFire: under plc-sim a served stop sends STOPPED gen=<n> epoch_seen=0 after the fire, even with the leg not
#       loaded; under vendor-udp nothing is sent and the count does not move; a send that would block is HL1 loss; no socket is not.
#   (8) The supervisor: the restarts and their times (1, 2, 5, 10, 10 s), five restarts within five minutes and then stopped, the
#       window's edge at exactly five minutes, and the operator's Reconnect clearing the history.
#   (9) The server's functions with a fake clock. Under plc-sim: a start that cannot read its configuration is a loss, the restarts
#       fall due on the backoff, the fifth restart is followed by a stop, and Reconnect starts again on a new budget. A running stub
#       sidecar gets its leases on the cadence, and a sidecar that exited, lost a send, could not take a lease, or is on another thread
#       is stopped with BYE and rescheduled. Under vendor-udp nothing runs. Connect-HeadLinkSocket connects to a listener and returns
#       nothing for a port with none.
#   (10) step S8, the static wiring: Test-StopRequested and Wait-AxesIdle call Step-HeadPlcLink under the backend test; the tick
#       calls Update-HeadPlcLink after Update-BoardReports; Get-HeadBoardProblem answers from Get-HeadPlcProblem under a PLC backend;
#       every stop-serving wait reaches Step-HeadPlcLink; the step S8 server functions use nothing Windows PowerShell 5.1 lacks.
#   (11) step S8, the pure functions: the line parser, the ticket states, the staleness boundary at 300 ms, the cause words and texts.
#   (12) step S8, a real loopback socket: a submit writes one REQ line without waiting, a body with a line break is refused, a partial
#       line is held until its line break arrives, and a closed sidecar is HL1 loss.
#   (13) step S8, Step-HeadPlcLink against a stub that reads and sends: the causes (link lost, watchdog, fault, the baseline of each
#       arm), the LEASE, malformed lines, RES lines, and each HL1 loss.
#   (14) step S8, the server's functions loaded from webui-server.ps1 and run against stubs: Test-StopRequested, Wait-AxesIdle,
#       Update-HeadPlcLink, Get-HeadBoardProblem, Wait-HeadPlcTicket, Get-ServedStopText and, step S8b, Enter-HeadPlcSafeState.
#   (15) step S8b: Send-HeadPlcStopAck (the STOPACK line, its epoch from the newest fresh ST, its refusals and its HL1 loss), and the
#       static wiring of Update-HeadPlcStopVerdict, which sends it once, under the ACKNOWLEDGED verdict only.
#   (16) step S9c: the drain queues the head.plc_ticket rows of its RES lines and writes none, and the tick's wiring (the DONE sweep,
#       then the queue, written once, under its guard). Step S9d: the drain also queues the LOST row of a RES st=LOST line and the DONE row
#       of a RES st=DONE line.
#
# What it does NOT prove: that the sidecar starts and answers on this machine (the live process is not run here; the Python sidecar's
# own suite covers its side of the protocol), that the Windows PowerShell 5.1 parse and run of this file have been done (they have
# not been done for this step), or anything about the PLC, the machine or any gate.
#
# WARNING Not a safety function. The sidecar, its lease, its orphan exit and its supervisor's restart budget are host-side rules the
# PLC does not see. The standing residuals are unchanged: the E-stop is single-channel and needs a person; no external device
# monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor
# boards acknowledge nothing; the effect of 106r on a Z lift is unproven; a stop must reach three controllers over three links and
# only the E-stop is known to reach all three (residual 8 of docs/HEAD-BACKEND.md, still open).

param([string]$Server = '', [string]$Headplc = '')
$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrEmpty($Server)) { $Server = Join-Path $Root 'webui-server.ps1' }
if ([string]::IsNullOrEmpty($Headplc)) { $Headplc = Join-Path $Root 'headplc.ps1' }

$script:total = 0
$script:fails = 0
function Check([bool]$ok, [string]$name, [string]$detail = '') {
    $script:total = $script:total + 1
    if ($ok) { 'PASS ' + $name } else { $script:fails = $script:fails + 1; 'FAIL ' + $name + $(if ($detail -ne '') { ' (' + $detail + ')' } else { '' }) }
}
function Check-Eq($got, $want, [string]$name) {
    Check (([string]$got) -ceq ([string]$want)) $name ('got [' + [string]$got + '], want [' + [string]$want + ']')
}

# ---- syntax-tree helpers ----
function Read-Tree([string]$path) {
    $tk = $null
    $er = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tk, [ref]$er)
    $n = 0
    if ($null -ne $er) { $n = @($er).Count }
    return [pscustomobject]@{ Tree = $tree; Tokens = $tk; Errors = $n }
}
function Get-BlockStatements($sb) {
    if ($null -eq $sb) { return @() }
    if ($null -ne $sb.EndBlock) { return @($sb.EndBlock.Statements) }
    return @($sb.Statements)
}
function Get-TopFn($tree, [string]$name) {
    return @($tree.EndBlock.Statements | Where-Object { ($_ -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($_.Name -ceq $name) })
}
function Find-Fn($tree, [string]$name) {
    return @($tree.FindAll({ param($n) ($n -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($n.Name -ceq $name) }, $true))
}
function Get-CommandsNamed($tree, [string]$name) {
    return @($tree.FindAll({ param($n) ($n -is [System.Management.Automation.Language.CommandAst]) -and ([string]$n.GetCommandName() -ceq $name) }, $true))
}
function Get-FnNode($tree, [string]$name) {
    $hits = @(Find-Fn $tree $name)
    if ($hits.Count -ge 1) { return $hits[0] }
    return $null
}
function Get-FnText($tree, [string]$name) {
    $n = Get-FnNode $tree $name
    if ($null -eq $n) { return '' }
    return [string]$n.Extent.Text
}
function Get-EnclosingFnName($node) {
    $p = $node.Parent
    while ($null -ne $p) {
        if ($p -is [System.Management.Automation.Language.FunctionDefinitionAst]) { return [string]$p.Name }
        $p = $p.Parent
    }
    return ''
}
function Test-UnderBackendIf($node) {
    $p = $node.Parent
    while ($null -ne $p) {
        if ($p -is [System.Management.Automation.Language.IfStatementAst]) {
            $c = $p.Clauses[0].Item1.Extent.Text
            if ($c.Contains('plc-sim') -and $c.Contains('plc-bench')) { return $true }
        }
        $p = $p.Parent
    }
    return $false
}
function Get-Bad51Nodes($root) {
    $out = @()
    foreach ($n in @($root.FindAll({ param($x) $true }, $true))) {
        $tn = $n.GetType().Name
        if ($tn -ceq 'TernaryExpressionAst') { $out += 'ternary' }
        if ($tn -ceq 'PipelineChainAst') { $out += 'pipeline chain' }
        if ($n -is [System.Management.Automation.Language.CommandParameterAst]) {
            if (@('Parallel', 'AsHashtable', 'AsArray') -contains [string]$n.ParameterName) { $out += ('parameter -' + [string]$n.ParameterName) }
        }
        if ($n -is [System.Management.Automation.Language.CommandAst]) {
            if ([string]$n.GetCommandName() -ceq 'Join-String') { $out += 'Join-String' }
        }
    }
    return $out
}
function Get-Bad51Tokens($tokens) {
    $out = @()
    foreach ($t in @($tokens)) {
        $k = [string]$t.Kind
        if (@('QuestionQuestion', 'QuestionQuestionEquals', 'QuestionDot', 'QuestionLBracket', 'AndAnd', 'OrOr') -contains $k) { $out += $k }
    }
    return $out
}
function Test-Ascii([string]$text) { return (-not [regex]::IsMatch($text, '[^\x00-\x7F]')) }

# ---- the stubs the functions run against ----
# A socket-like object with the three methods the link uses. Its mode says what Send does; every line sent is kept in log.
function New-StubSock([bool]$writable, [string]$mode) {
    $s = [pscustomobject]@{ writable = $writable; mode = $mode; sends = 0; log = (New-Object System.Collections.ArrayList) }
    $s | Add-Member -MemberType ScriptMethod -Name Poll -Value {
        param($timeout, $selectMode)
        if ([string]$selectMode -ceq 'SelectRead') { return $false }
        return [bool]$this.writable
    }
    $s | Add-Member -MemberType ScriptMethod -Name Send -Value {
        param($buf)
        $this.sends = [int]$this.sends + 1
        if ($this.mode -ceq 'short') { return ([int]$buf.Length - 1) }
        if ($this.mode -ceq 'wouldblock') { throw (New-Object System.Net.Sockets.SocketException -ArgumentList 10035) }
        if ($this.mode -ceq 'throw') { throw 'the socket is gone' }
        [void]$this.log.Add([System.Text.Encoding]::ASCII.GetString($buf))
        return [int]$buf.Length
    }
    $s | Add-Member -MemberType ScriptMethod -Name Close -Value { return }
    return $s
}
# A process-like object: HasExited can be changed; WaitForExit returns at once; Kill and Dispose do nothing.
function New-StubProc() {
    $p = [pscustomobject]@{ HasExited = $false }
    $p | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { param($ms) return $true }
    $p | Add-Member -MemberType ScriptMethod -Name Kill -Value { return }
    $p | Add-Member -MemberType ScriptMethod -Name Dispose -Value { return }
    return $p
}

# ============ (1) source ============
$srvRead = Read-Tree $Server
$hpRead = Read-Tree $Headplc
Check ($srvRead.Errors -eq 0) ('(1) webui-server.ps1 parses with no error (errors ' + $srvRead.Errors + ')')
Check ($hpRead.Errors -eq 0) ('(1) headplc.ps1 parses with no error (errors ' + $hpRead.Errors + ')')
$srv = $srvRead.Tree
$hp = $hpRead.Tree

foreach ($nm in @('Connect-HeadLinkSocket', 'Start-HeadLinkSidecar', 'Invoke-HeadLinkPass', 'Invoke-HeadLinkReconnect')) {
    $c = @(Get-TopFn $srv $nm).Count
    Check ($c -eq 1) ('(1) webui-server.ps1 defines ' + $nm + ' once, at the top level (found ' + $c + ')')
}
Check (@(Find-Fn $hp 'Invoke-HeadPlcStopFire').Count -eq 1) '(1) headplc.ps1 defines Invoke-HeadPlcStopFire once'

$topStmts = @(Get-BlockStatements $srv)
$whileStmt = $null
foreach ($st in $topStmts) {
    if (($st -is [System.Management.Automation.Language.WhileStatementAst]) -and $st.Condition.Extent.Text.Contains('IsListening')) { $whileStmt = $st }
}
Check ($null -ne $whileStmt) '(1) the request loop (while $listener.IsListening) is a top-level statement'

$startTop = @(Get-CommandsNamed $srv 'Start-HeadLinkSidecar' | Where-Object { (Get-EnclosingFnName $_) -eq '' })
Check (($startTop.Count -eq 1) -and ([string]$startTop[0].Extent.Text -ceq 'Start-HeadLinkSidecar $false')) ('(1) the sidecar is started once at the top level, with $false (found ' + $startTop.Count + ')')
if ($startTop.Count -eq 1) {
    $legCalls = @(Get-CommandsNamed $srv 'Start-HeadPlcStopLeg')
    $legOff = -1
    if ($legCalls.Count -ge 1) { $legOff = [int]$legCalls[0].Extent.StartOffset }
    $startOff = [int]$startTop[0].Extent.StartOffset
    $whileOff = [int]$whileStmt.Extent.StartOffset
    Check (($legOff -ge 0) -and ($legOff -lt $startOff) -and ($startOff -lt $whileOff)) ('(1) the sidecar starts after the stop leg (offset ' + $legOff + ') and before the request loop (offset ' + $whileOff + ')')
    Check (Test-UnderBackendIf $startTop[0]) '(1) the sidecar start sits under the backend test (plc-sim or plc-bench)'
}

$whileBody = @(Get-BlockStatements $whileStmt.Body)
$passIdx = -1
$tickIdx = -1
for ($i = 0; $i -lt $whileBody.Count; $i++) {
    $s = $whileBody[$i]
    if (($s -is [System.Management.Automation.Language.PipelineAst]) -and (@($s.PipelineElements).Count -eq 1) -and ($s.PipelineElements[0] -is [System.Management.Automation.Language.CommandAst]) -and ([string]$s.PipelineElements[0].GetCommandName() -ceq 'Invoke-HeadLinkPass')) { $passIdx = $i }
    if (($s -is [System.Management.Automation.Language.TryStatementAst]) -and $s.Extent.Text.Contains('Invoke-MachineTick')) { $tickIdx = $i }
}
Check (($passIdx -ge 0) -and ($tickIdx -ge 0) -and ($tickIdx -lt $passIdx)) ('(1) Invoke-HeadLinkPass is a top-level statement of the request loop, after the tick (tick at ' + $tickIdx + ', pass at ' + $passIdx + ')')
Check ((@(Get-CommandsNamed $srv 'Invoke-HeadLinkPass')).Count -eq 1) '(1) Invoke-HeadLinkPass is called once in the server'

$leaseCallsSrv = @(Get-CommandsNamed $srv 'Get-HeadLinkLeaseLine')
$leaseCalls = @(Get-CommandsNamed $hp 'Get-HeadLinkLeaseLine')
Check (($leaseCallsSrv.Count -eq 0) -and ($leaseCalls.Count -eq 1) -and ((Get-EnclosingFnName $leaseCalls[0]) -ceq 'Step-HeadPlcLink')) ('(1) the lease line is built once, in Step-HeadPlcLink, and not by the server (step S8; found ' + $leaseCalls.Count + ')')
$helloCalls = @(Get-CommandsNamed $srv 'Get-HeadLinkHelloLine')
Check (($helloCalls.Count -eq 1) -and ((Get-EnclosingFnName $helloCalls[0]) -ceq 'Start-HeadLinkSidecar')) ('(1) the HELLO line is built once, in Start-HeadLinkSidecar (found ' + $helloCalls.Count + ')')
$sendOk = $true
foreach ($c in @(Get-CommandsNamed $srv 'Send-HeadLinkLine')) {
    $f = Get-EnclosingFnName $c
    if ($f -cne 'Start-HeadLinkSidecar') { $sendOk = $false }
}
Check $sendOk '(1) the server sends on the HL1 link only from Start-HeadLinkSidecar (the HELLO); the leases are sent by Step-HeadPlcLink (step S8)'

$route = $null
$routeIfs = @($srv.FindAll({ param($n) ($n -is [System.Management.Automation.Language.IfStatementAst]) -and $n.Clauses[0].Item1.Extent.Text.Contains('"/api/head-plc/reconnect"') }, $true))
Check ($routeIfs.Count -eq 1) ('(1) the Reconnect route is one if on "/api/head-plc/reconnect" (found ' + $routeIfs.Count + ')')
if ($routeIfs.Count -eq 1) {
    $route = $routeIfs[0]
    $rText = [string]$route.Extent.Text
    $refOff = $rText.IndexOf('Get-HeadPlcReconnectRefusal')
    $actOff = $rText.IndexOf('Invoke-HeadLinkReconnect')
    $contOff = $rText.IndexOf('continue')
    Check (($refOff -ge 0) -and ($contOff -gt $refOff) -and ($contOff -lt $actOff) -and ($actOff -gt $refOff)) '(1) the Reconnect route refuses (continue) after its check and before its action'
    Check (($rText.IndexOf('Test-RunActive') -ge 0) -and ($rText.IndexOf('machineState.armed') -ge 0)) '(1) the Reconnect refusal is given the run state and the armed flag'
    Check ((@(Get-CommandsNamed $srv 'Invoke-HeadLinkReconnect')).Count -eq 1) '(1) Invoke-HeadLinkReconnect is called once, in the route'
    $gateCalls = @(Get-CommandsNamed $srv 'Get-RunBusyRefusal')
    Check (($gateCalls.Count -eq 1) -and ($route.Extent.StartOffset -gt $gateCalls[0].Extent.StartOffset)) '(1) the Reconnect route is after the busy gate, which sees it first'
}
$gateFns = @(Find-Fn $srv 'Get-RunBusyRefusal')
$gateText = ''
if ($gateFns.Count -eq 1) { $gateText = [string]$gateFns[0].Extent.Text }
$roList = [regex]::Match($gateText, '\$readOnly = @\([^\)]*\)').Value
Check (($roList.Length -gt 40) -and (-not $roList.Contains('head-plc')) -and (-not $gateText.Contains('head-plc'))) ('(1) the Reconnect route is on no read list and no allowlist of the busy gate (read list found: ' + ($roList.Length -gt 0) + ')')

$byeCalls = @($srv.FindAll({ param($n) ($n -is [System.Management.Automation.Language.CommandAst]) -and ([string]$n.GetCommandName() -ceq 'Stop-HeadLinkSidecar') -and ($n.Extent.StartOffset -gt $whileStmt.Extent.EndOffset) }, $true))
Check (($byeCalls.Count -eq 1) -and ((Get-EnclosingFnName $byeCalls[0]) -eq '') -and ([string]$byeCalls[0].Extent.Text).Contains('HeadLinkByeMs') -and (Test-UnderBackendIf $byeCalls[0])) ('(1) the shutdown stops the sidecar after the loop, with the BYE wait HeadLinkByeMs, under the backend test (found ' + $byeCalls.Count + ')')

$startFnText = Get-FnText $srv 'Start-HeadLinkSidecar'
$oProc = $startFnText.IndexOf('Start-HeadLinkProcess')
$oNudge = $startFnText.IndexOf('SetNudgePort')
$oConn = $startFnText.IndexOf('Connect-HeadLinkSocket')
$oHello = $startFnText.IndexOf('Get-HeadLinkHelloLine')
Check (($oProc -ge 0) -and ($oProc -lt $oNudge) -and ($oNudge -lt $oConn) -and ($oConn -lt $oHello)) '(1) in Start-HeadLinkSidecar the order is the process and its READY, then SetNudgePort, then the connect, then the HELLO'
$rcText = Get-FnText $srv 'Invoke-HeadLinkReconnect'
$oBye = $rcText.IndexOf('Stop-HeadLinkSidecar')
$oReset = $rcText.IndexOf('Reset-HeadLinkSupervisor')
$oRestart = $rcText.IndexOf('Start-HeadLinkSidecar')
Check (($oBye -ge 0) -and ($oBye -lt $oReset) -and ($oReset -lt $oRestart)) '(1) Invoke-HeadLinkReconnect stops the sidecar, clears the supervisor, then starts it'
$connText = Get-FnText $srv 'Connect-HeadLinkSocket'
Check ($connText.Contains('[System.Net.IPAddress]::Loopback') -and (-not ([regex]::IsMatch($connText, '\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b')))) '(1) Connect-HeadLinkSocket connects to the loopback address only, with no literal address'
foreach ($nm in @('Start-HeadLinkSidecar', 'Invoke-HeadLinkPass', 'Invoke-HeadLinkReconnect')) {
    $bt = Get-FnText $srv $nm
    Check ($bt.Contains("'plc-sim'") -and $bt.Contains("'plc-bench'")) ('(1) ' + $nm + ' runs under plc-sim and plc-bench only')
}
$fireText = Get-FnText $hp 'Invoke-HeadPlcStopFire'
$oEarly = $fireText.IndexOf("return @{ outcome = 'NOT_SENT'")
$oFire = $fireText.IndexOf('$leg::Fire(')
$oStopped = $fireText.IndexOf('Send-HeadLinkStopped')
Check (($oEarly -ge 0) -and ($oFire -gt $oEarly) -and ($oStopped -gt $oFire)) '(1) Invoke-HeadPlcStopFire returns before any send under the other backends, fires, and then sends STOPPED'

# ============ (2) language level, Windows PowerShell 5.1 ============
$hpBad = @(Get-Bad51Nodes $hp) + @(Get-Bad51Tokens $hpRead.Tokens)
Check ($hpBad.Count -eq 0) ('(2) headplc.ps1 uses nothing Windows PowerShell 5.1 lacks' + $(if ($hpBad.Count -gt 0) { ' (' + (($hpBad | Select-Object -Unique) -join ', ') + ')' } else { '' }))
$srvBad = @()
foreach ($nm in @('Connect-HeadLinkSocket', 'Start-HeadLinkSidecar', 'Invoke-HeadLinkPass', 'Invoke-HeadLinkReconnect')) {
    $srvBad += @(Get-Bad51Nodes (Get-FnNode $srv $nm))
}
if ($null -ne $route) { $srvBad += @(Get-Bad51Nodes $route) }
Check ($srvBad.Count -eq 0) ('(2) the step S7b functions and the Reconnect route use nothing Windows PowerShell 5.1 lacks' + $(if ($srvBad.Count -gt 0) { ' (' + (($srvBad | Select-Object -Unique) -join ', ') + ')' } else { '' }))
$selfRead = Read-Tree $PSCommandPath
$selfBad = @(Get-Bad51Nodes $selfRead.Tree) + @(Get-Bad51Tokens $selfRead.Tokens)
Check ($selfBad.Count -eq 0) ('(2) this test uses nothing Windows PowerShell 5.1 lacks' + $(if ($selfBad.Count -gt 0) { ' (' + (($selfBad | Select-Object -Unique) -join ', ') + ')' } else { '' }))

# ============ (3) ASCII ============
Check (Test-Ascii ([System.IO.File]::ReadAllText($Headplc))) '(3) headplc.ps1 holds no character above 127'
Check (Test-Ascii ([System.IO.File]::ReadAllText($PSCommandPath))) '(3) this test holds no character above 127'
$srvNew = ''
foreach ($nm in @('Connect-HeadLinkSocket', 'Start-HeadLinkSidecar', 'Invoke-HeadLinkPass', 'Invoke-HeadLinkReconnect')) { $srvNew += (Get-FnText $srv $nm) }
if ($null -ne $route) { $srvNew += [string]$route.Extent.Text }
Check (Test-Ascii $srvNew) '(3) the step S7b functions and the Reconnect route hold no character above 127'

# ============ load the functions the rest runs ============
. (Join-Path $Root 'headplc.ps1')
$loadFns = @()
foreach ($nm in @('Connect-HeadLinkSocket', 'Start-HeadLinkSidecar', 'Invoke-HeadLinkPass', 'Invoke-HeadLinkReconnect')) { $loadFns += @(Get-TopFn $srv $nm) }
. ([scriptblock]::Create((@($loadFns | ForEach-Object { $_.Extent.Text })) -join "`n`n"))
# The clock and the tick's fault record, stubbed: the server's own are not loaded here.
$script:fakeNowMs = 0.0
$script:tickFaults = 0
function Get-MonoMs { return [double]$script:fakeNowMs }
function Write-TickFault($err, [string]$where) { $script:tickFaults = [int]$script:tickFaults + 1 }
$script:scriptDir = $Root
$script:hbFile = Join-Path ([System.IO.Path]::GetTempPath()) ('no-such-head-backend-' + [guid]::NewGuid().ToString('N') + '.json')

# ============ (4) the pure functions ============
Check-Eq (ConvertTo-HeadLinkArgText 'C:\SMT-Studio\head_link_service.py') 'C:\SMT-Studio\head_link_service.py' 'argument text: a path with no space is left as it is'
Check-Eq (ConvertTo-HeadLinkArgText 'C:\SMT Studio\head_link_service.py') '"C:\SMT Studio\head_link_service.py"' 'argument text: a path with a space is quoted'
Check-Eq (ConvertTo-HeadLinkArgText 'a"b') '"a\"b"' 'argument text: a quote is escaped inside the quotes'
Check-Eq (ConvertTo-HeadLinkArgText 'C:\dir with space\') '"C:\dir with space\\"' 'argument text: the backslashes at the end are doubled before the closing quote'
Check-Eq (ConvertTo-HeadLinkArgText '') '""' 'argument text: an empty argument is two quotes'
Check-Eq (Get-HeadLinkArguments 'C:\SMT-Studio' 4242 '192.168.3.10' 502 'plc-bench' 5000) '-I C:\SMT-Studio\head_link_service.py --parent-pid 4242 --host 192.168.3.10 --port 502 --mode plc-bench --abort-hold-ms 5000' 'arguments: the server form, with the path written with a backslash, and the abort hold (step S9b)'
Check-Eq (Get-HeadLinkArguments 'C:\SMT-Studio\' 4242 '192.168.3.10' 502 'plc-bench' 5000) '-I C:\SMT-Studio\head_link_service.py --parent-pid 4242 --host 192.168.3.10 --port 502 --mode plc-bench --abort-hold-ms 5000' 'arguments: a root with a trailing backslash gives the same path'
Check-Eq (Get-HeadLinkArguments 'C:\SMT Studio' 4242 '192.168.3.10' 502 'plc-sim' 1500) '-I "C:\SMT Studio\head_link_service.py" --parent-pid 4242 --host 192.168.3.10 --port 502 --mode plc-sim --abort-hold-ms 1500' 'arguments: a root with a space is quoted, and a configured hold reaches the text'

$rdy = Read-HeadLinkReady 'HL1 READY port=40123 nudge=40124'
Check ($rdy.ok -and ($rdy.tcp -eq 40123) -and ($rdy.nudge -eq 40124)) 'READY: the two ports of a good line are read'
foreach ($bad in @('HL1 READY port=0 nudge=40124', 'HL1 READY port=40123 nudge=70000', 'HL1 READY port=40123', 'hl1 READY port=40123 nudge=40124', 'HL1 READY port=40123 nudge=40124 extra', '')) {
    $rb = Read-HeadLinkReady $bad
    Check (-not $rb.ok) ('READY: refused [' + $bad + ']')
}

$tok1 = New-HeadLinkToken
$tok2 = New-HeadLinkToken
Check (Test-HeadLinkToken $tok1) 'token: a new token is 32 lower-case hex digits'
Check ($tok1 -cne $tok2) 'token: two tokens differ'
Check (-not (Test-HeadLinkToken ('A' * 32))) 'token: an upper-case token is refused'
Check (-not (Test-HeadLinkToken ('a' * 31))) 'token: a short token is refused'
Check (-not (Test-HeadLinkToken ('a' * 33))) 'token: a long token is refused'
Check-Eq (Get-HeadLinkHelloLine ('a' * 32) 4242 1) ('HELLO token=' + ('a' * 32) + ' pid=4242 main_tid=1') 'HELLO: the line the server sends first'
Check-Eq (Get-HeadLinkLeaseLine 7 1 $false 3 0 255 $false) 'LEASE n=7 tid=1 resetwin=0 stopgen=3 armgen=0 fit=255 r8ok=0' 'LEASE: resetwin 0 in step S7b, with fit and r8ok (step S10b)'
Check-Eq (Get-HeadLinkLeaseLine 9 1 $false 3 0 31 $true) 'LEASE n=9 tid=1 resetwin=0 stopgen=3 armgen=0 fit=31 r8ok=1' 'LEASE: fit and r8ok are written as given (step S10b)'
Check-Eq (Get-HeadLinkLeaseLine 8 1 $true 3 0 255 $false) 'LEASE n=8 tid=1 resetwin=1 stopgen=3 armgen=0 fit=255 r8ok=0' 'LEASE: resetwin 1 when the window is open'
Check-Eq (Get-HeadLinkLeaseLine 8 1 $false 3 -1 255 $false) 'LEASE n=8 tid=1 resetwin=0 stopgen=3 armgen=4 fit=255 r8ok=0' 'LEASE: an arm generation of -1 (no ARM of this process completed) is written as stopgen + 1, never as a sign the sidecar would refuse (regression review rank 5)'
Check-Eq (Get-HeadLinkLeaseLine 8 1 $false 0 -1 255 $false) 'LEASE n=8 tid=1 resetwin=0 stopgen=0 armgen=1 fit=255 r8ok=0' 'LEASE: ... at stop generation 0 too (the two generations differ, so the sidecar holds the beat)'
Check-Eq ([long](New-HeadLinkState).armGen) ([long]-1) 'link state: a fresh state has armGen -1 (no ARM of this process completed), not 0 (regression review rank 5)'
Check-Eq (Get-HeadLinkStoppedLine 2 0) 'STOPPED gen=2 epoch_seen=0' 'STOPPED: gen and epoch_seen'
Check (Test-HeadLinkLeaseDue -1.0 0.0) 'lease cadence: the first lease is always due'
Check (-not (Test-HeadLinkLeaseDue 0.0 249.0)) 'lease cadence: not due 249 ms after the last'
Check (Test-HeadLinkLeaseDue 0.0 250.0) 'lease cadence: due at 250 ms'
Check (-not (Test-HeadLinkLeaseDue 1000.0 1100.0)) 'lease cadence: not due 100 ms after a lease at 1000'
Check (Test-HeadLinkMainThread 1 1) 'main thread: the recorded thread is the current one'
Check (-not (Test-HeadLinkMainThread 1 2)) 'main thread: another thread is refused'
Check (-not (Test-HeadLinkMainThread 0 0)) 'main thread: no recorded thread is refused'
Check-Eq ((@(0, 1, 2, 3, 4, 9) | ForEach-Object { Get-HeadLinkBackoffS $_ }) -join ',') '1,2,5,10,10,10' 'backoff: 1, 2, 5, 10, and 10 s past the list'
Check-Eq (Get-HeadLinkBackoffS -1) '1' 'backoff: a negative index takes the first'

$inner = New-Object System.Net.Sockets.SocketException -ArgumentList 10035
$wrapped = New-Object System.Exception -ArgumentList 'outer', $inner
Check (Test-HeadLinkWouldBlock ([pscustomobject]@{ Exception = $wrapped })) 'would-block: a WouldBlock socket error inside a wrapper is found'
Check (Test-HeadLinkWouldBlock ([pscustomobject]@{ Exception = $inner })) 'would-block: a WouldBlock socket error on its own is found'
$reset = New-Object System.Net.Sockets.SocketException -ArgumentList 10054
Check (-not (Test-HeadLinkWouldBlock ([pscustomobject]@{ Exception = $reset }))) 'would-block: a connection reset is not a would-block'
Check (-not (Test-HeadLinkWouldBlock ([pscustomobject]@{ Exception = (New-Object System.Exception -ArgumentList 'plain') }))) 'would-block: an exception without a socket error is not a would-block'
Check (-not (Test-HeadLinkWouldBlock $null)) 'would-block: no error is not a would-block'

$rr = Get-HeadPlcReconnectRefusal $true $false
Check (($null -ne $rr) -and ($rr.code -ceq 'head_plc_reconnect_busy') -and ([string]$rr.text).StartsWith('Reconnect refused')) 'Reconnect: refused with head_plc_reconnect_busy while a run is active or paused'
Check (($null -ne (Get-HeadPlcReconnectRefusal $false $true)) -and ((Get-HeadPlcReconnectRefusal $false $true).code -ceq 'head_plc_reconnect_busy')) 'Reconnect: refused while the machine is armed'
Check ($null -eq (Get-HeadPlcReconnectRefusal $false $false)) 'Reconnect: allowed with no run and the machine disarmed'
Check (Test-HeadLinkPython ([System.IO.Path]::GetFullPath('python3'))) 'python: an absolute path is accepted'
Check (-not (Test-HeadLinkPython 'python.exe')) 'python: a relative path is refused'
Check (-not (Test-HeadLinkPython '')) 'python: an empty path is refused'
Check (-not (Test-HeadLinkProcessAlive $null)) 'process: no process is not alive'
$pNotOk = Start-HeadLinkProcess $Root @{ ok = $false; why = 'a test reason' }
Check ((-not $pNotOk.ok) -and ($pNotOk.why -ceq 'a test reason')) 'start: a configuration that is not ok starts nothing and gives its reason'
$pNoFile = Start-HeadLinkProcess $Root @{ ok = $true; python = (Join-Path $Root 'no-such-python.exe'); host = '127.0.0.1'; port = 502; mode = 'plc-sim' }
Check ((-not $pNoFile.ok) -and ([string]$pNoFile.why).StartsWith('link.python is not a file')) 'start: an interpreter that is not a file starts nothing'
$script:headBackend = 'vendor-udp'
$cfgV = Read-HeadLinkConfig $script:hbFile
Check ((-not $cfgV.ok) -and ([string]$cfgV.why).Contains('no sidecar is started')) 'config: under vendor-udp no sidecar is configured'

# ============ (S9b) plc.abort_hold_ms: absent is 5000, a whole number from 1 to 60000 is that value, anything else refuses the start ============
# The file is written with a plc block that has the loopback endpoint and the interpreter; only the hold varies. The fields are written as
# JSON text, so a string, a fraction, a boolean and null are each their own case.
$ahPy = ([System.IO.Path]::GetFullPath('python3')).Replace('\', '\\')
function Write-AbortHoldCfg($holdJson) {
    $extra = ''
    if ($null -ne $holdJson) { $extra = ',"abort_hold_ms":' + [string]$holdJson }
    $p = Join-Path ([System.IO.Path]::GetTempPath()) ('head-backend-abort-' + [guid]::NewGuid().ToString('N') + '.json')
    $text = '{"head":{"backend":"plc-sim"},"plc":{"host":"127.0.0.1","port":1502' + $extra + '},"link":{"python":"' + $ahPy + '"}}'
    [System.IO.File]::WriteAllText($p, $text, (New-Object System.Text.UTF8Encoding($false)))
    return $p
}
$script:headBackend = 'plc-sim'
$ahAbsent = Read-HeadLinkConfig (Write-AbortHoldCfg $null)
Check (($ahAbsent.ok) -and ([int]$ahAbsent.abort_hold_ms -eq 5000)) 'abort hold: absent gives the default, 5000 ms'
$ahSet = Read-HeadLinkConfig (Write-AbortHoldCfg '1500')
Check (($ahSet.ok) -and ([int]$ahSet.abort_hold_ms -eq 1500)) 'abort hold: a configured 1500 is read as 1500 ms'
Check ((Read-HeadLinkConfig (Write-AbortHoldCfg '1')).abort_hold_ms -eq 1) 'abort hold: the lower edge, 1 ms, is read'
Check ((Read-HeadLinkConfig (Write-AbortHoldCfg '60000')).abort_hold_ms -eq 60000) 'abort hold: the upper edge, 60000 ms, is read'
foreach ($bad in @('0', '60001', '-5', '"1500"', '1.5', 'true', 'null')) {
    $cb = Read-HeadLinkConfig (Write-AbortHoldCfg $bad)
    Check ((-not $cb.ok) -and ([string]$cb.why).Contains('plc.abort_hold_ms') -and ([string]$cb.why).Contains('no sidecar is started')) ('abort hold: ' + $bad + ' refuses the start and names the key')
}
$argsHold = Get-HeadLinkArguments 'C:\SMT-Studio' 4242 '127.0.0.1' 1502 'plc-sim' 1500
Check ($argsHold -ceq '-I C:\SMT-Studio\head_link_service.py --parent-pid 4242 --host 127.0.0.1 --port 1502 --mode plc-sim --abort-hold-ms 1500') 'abort hold: the configured value is on the sidecar command line as --abort-hold-ms'
# The start passes the configured hold on: the builder's call in Start-HeadLinkProcess reads cfg.abort_hold_ms (checked on the syntax tree).
$hlAst = [System.Management.Automation.Language.Parser]::ParseFile($Headplc, [ref]$null, [ref]$null)
$startFn = @($hlAst.FindAll({ param($a) ($a -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($a.Name -ceq 'Start-HeadLinkProcess') }, $true))
Check (($startFn.Count -eq 1) -and $startFn[0].Extent.Text.Contains('([int]$cfg.abort_hold_ms)')) 'abort hold: Start-HeadLinkProcess passes the configured hold to the argument builder'
$script:headBackend = 'vendor-udp'

# ============ (5) the HL1 send through stub sockets ============
Check-Eq (Send-HeadLinkLine $null 'LINE') 'no_link' 'send: no socket is no_link'
$sA = New-StubSock $false 'ok'
Check-Eq (Send-HeadLinkLine $sA 'LINE') 'would_block' 'send: a socket that is not writable now is would_block'
Check-Eq $sA.sends 0 'send: and nothing is sent to it'
$sB = New-StubSock $true 'ok'
Check-Eq (Send-HeadLinkLine $sB 'LINE') 'sent' 'send: a writable socket sends'
Check (($sB.log.Count -eq 1) -and ($sB.log[0] -ceq ('LINE' + "`n"))) 'send: the line goes out with its newline, once'
$sC = New-StubSock $true 'short'
Check-Eq (Send-HeadLinkLine $sC 'LINE') 'short_write' 'send: a short write is HL1 loss'
Check-Eq $sC.sends 1 'send: a short write is not retried'
$sD = New-StubSock $true 'wouldblock'
Check-Eq (Send-HeadLinkLine $sD 'LINE') 'would_block' 'send: a WOULDBLOCK (10035) is would_block'
Check-Eq $sD.sends 1 'send: a WOULDBLOCK is not retried'
$sE = New-StubSock $true 'throw'
Check-Eq (Send-HeadLinkLine $sE 'LINE') 'error' 'send: another error is error'
Check-Eq $sE.sends 1 'send: an error is not retried'

# ============ (6) a real loopback socket that is never read ============
$lst = $null
$cli = $null
$acc = $null
try {
    $lst = New-Object System.Net.Sockets.TcpListener -ArgumentList ([System.Net.IPAddress]::Loopback), 0
    $lst.Server.ReceiveBufferSize = 4096
    $lst.Start()
    $port6 = [int]$lst.LocalEndpoint.Port
    $cli = New-Object System.Net.Sockets.Socket -ArgumentList ([System.Net.Sockets.AddressFamily]::InterNetwork), ([System.Net.Sockets.SocketType]::Stream), ([System.Net.Sockets.ProtocolType]::Tcp)
    $cli.SendBufferSize = 4096
    $cli.Connect([System.Net.IPAddress]::Loopback, $port6)
    $acc = $lst.AcceptSocket()
    $cli.Blocking = $false
    $bigLine = 'X' * 1000
    $last6 = 'sent'
    $tries = 0
    while (($last6 -ceq 'sent') -and ($tries -lt 20000)) {
        $last6 = Send-HeadLinkLine $cli $bigLine
        $tries = $tries + 1
    }
    Check (($last6 -ceq 'would_block') -or ($last6 -ceq 'short_write')) ('(6) a loopback socket that is never read stops taking lines: the send says ' + $last6 + ' after ' + ($tries - 1) + ' accepted lines')
    $again = Send-HeadLinkLine $cli $bigLine
    Check (($again -ceq 'would_block') -or ($again -ceq 'short_write')) ('(6) and it still says ' + $again + ' on the next send, with no exception')
} catch {
    Check $false ('(6) the loopback case threw: ' + $_.Exception.Message)
} finally {
    if ($null -ne $cli) { try { $cli.Close() } catch { } }
    if ($null -ne $acc) { try { $acc.Close() } catch { } }
    if ($null -ne $lst) { try { $lst.Stop() } catch { } }
}
$sendFn = Get-FnNode $hp 'Send-HeadLinkLine'
$loopNodes = @($sendFn.FindAll({ param($n) ($n -is [System.Management.Automation.Language.WhileStatementAst]) -or ($n -is [System.Management.Automation.Language.ForStatementAst]) -or ($n -is [System.Management.Automation.Language.ForEachStatementAst]) -or ($n -is [System.Management.Automation.Language.DoWhileStatementAst]) -or ($n -is [System.Management.Automation.Language.DoUntilStatementAst]) }, $true))
$sendInFn = @($sendFn.FindAll({ param($n) ($n -is [System.Management.Automation.Language.InvokeMemberExpressionAst]) -and ([string]$n.Member.Value -ceq 'Send') }, $true))
Check (($loopNodes.Count -eq 0) -and ($sendInFn.Count -eq 1)) ('(6) Send-HeadLinkLine has one send and no loop, so a WOULDBLOCK is never retried (loops ' + $loopNodes.Count + ', sends ' + $sendInFn.Count + ')')

# ============ (7) Invoke-HeadPlcStopFire and the STOPPED line ============
$script:headBackend = 'plc-sim'
$script:headPlcStopType = ''
$script:headPlcStopWhy = 'the stop leg is not loaded (test)'
$script:headLink = New-HeadLinkState
$sF1 = New-StubSock $true 'ok'
$script:headLink.sock = $sF1
$fire1 = Invoke-HeadPlcStopFire 'main'
Check-Eq $fire1.outcome 'NOT_SENT' '(7) the fire under plc-sim with the leg not loaded is NOT_SENT'
Check (($sF1.log.Count -eq 1) -and ($sF1.log[0] -ceq ('STOPPED gen=1 epoch_seen=0' + "`n"))) '(7) under plc-sim a served stop sends STOPPED gen=1 epoch_seen=0 after the fire, even with the leg not loaded'
Check-Eq $script:headLink.stopGen 1 '(7) the stop count is 1 after one stop'
$script:headBackend = 'vendor-udp'
$fire2 = Invoke-HeadPlcStopFire 'main'
Check (([string]$fire2.outcome -ceq 'NOT_SENT') -and ($sF1.log.Count -eq 1) -and ($script:headLink.stopGen -eq 1)) '(7) under vendor-udp nothing is sent and the stop count does not move'
$script:headBackend = 'plc-sim'
$sF2 = New-StubSock $true 'wouldblock'
$script:headLink.sock = $sF2
$null = Invoke-HeadPlcStopFire 'door'
Check (($script:headLink.lost -eq $true) -and ($script:headLink.stopGen -eq 2)) '(7) a STOPPED send that would block is HL1 loss, and the stop still counts'
$script:headLink = New-HeadLinkState
$null = Invoke-HeadPlcStopFire 'main'
Check (($script:headLink.lost -eq $false) -and ($script:headLink.stopGen -eq 1)) '(7) with no socket the stop counts and is not HL1 loss'

# ============ (8) the supervisor ============
$sup = New-HeadLinkSupervisor
$n1 = Register-HeadLinkLoss $sup 0.0 'first start failed'
Check (($n1 -ceq 'scheduled') -and ($sup.nextMs -eq 1000.0) -and ($sup.status -ceq 'waiting')) '(8) the first loss schedules a restart one second on'
Check ((Get-HeadLinkDueAction $sup 999.0) -ceq 'none') '(8) not due at 999 ms'
Check ((Get-HeadLinkDueAction $sup 1000.0) -ceq 'restart') '(8) due at 1000 ms'
$nexts = @()
$statuses = @()
$dueAfter = @()
$tNow = 1000.0
$lastRes = ''
for ($k = 1; $k -le 5; $k++) {
    Register-HeadLinkRestart $sup $tNow
    $statuses += [string]$sup.status
    $dueAfter += [string](Get-HeadLinkDueAction $sup $tNow)
    $lastRes = Register-HeadLinkLoss $sup $tNow 'the restart failed'
    $nexts += [string]$sup.nextMs
    if ($lastRes -ceq 'scheduled') { $tNow = [double]$sup.nextMs }
}
Check-Eq ($nexts -join ',') '3000,8000,18000,28000,-1' '(8) after each failed restart the next is due after 2, 5, 10 and 10 s, and the fifth loss stops it'
Check-Eq ($statuses -join ',') 'starting,starting,starting,starting,starting' '(8) each restart is starting'
Check-Eq ($dueAfter -join ',') 'none,none,none,none,none' '(8) none is due while a restart is starting'
Check-Eq $lastRes 'stopped' '(8) the fifth restart in five minutes, then its loss, stops the supervisor'
Check (($sup.status -ceq 'stopped') -and ([string]$sup.why).Contains('Reconnect') -and (@($sup.restartMs).Count -eq 5)) '(8) the stop names the Reconnect and keeps the five restarts'
Check ((Get-HeadLinkDueAction $sup 1e9) -ceq 'none') '(8) a stopped supervisor is never due'

$supW = New-HeadLinkSupervisor
$supW.restartMs = @(0.0, 0.0, 0.0, 0.0, 0.0)
Check-Eq (Register-HeadLinkLoss $supW 299999.0 'x') 'stopped' '(8) five restarts 299.999 s old are still in the window'
$supE = New-HeadLinkSupervisor
$supE.restartMs = @(0.0, 0.0, 0.0, 0.0, 0.0)
Check-Eq (Register-HeadLinkLoss $supE 300000.0 'x') 'scheduled' '(8) five restarts exactly five minutes old have left the window'
Check ($supE.nextMs -eq 301000.0) '(8) and the next restart is one second on'
$supR = New-HeadLinkSupervisor
$supR.restartMs = @(0.0)
Register-HeadLinkRestart $supR 400000.0
$rmFirst = @($supR.restartMs)[0]
Check ((@($supR.restartMs).Count -eq 1) -and ([double]$rmFirst -eq 400000.0)) '(8) a restart drops the restarts that have left the window'
Reset-HeadLinkSupervisor $sup
Check (($sup.status -ceq 'none') -and (@($sup.restartMs).Count -eq 0)) '(8) the operator reset clears the history and the status'
Check-Eq (Register-HeadLinkLoss $sup 2000000.0 'after the reconnect') 'scheduled' '(8) after the reset a loss is scheduled, not stopped'
Check ($sup.nextMs -eq 2001000.0) '(8) and it is one second on, as a first loss is'

# ============ (9) the server's functions, with a fake clock ============
$script:headBackend = 'plc-sim'
$script:headLink = New-HeadLinkState
$script:fakeNowMs = 0.0
$script:tickFaults = 0
Start-HeadLinkSidecar $false
$sup9 = $script:headLink.sup
Check (($sup9.status -ceq 'waiting') -and ($sup9.nextMs -eq 1000.0) -and ($null -eq $script:headLink.proc)) '(9) under plc-sim a start that cannot read its configuration is a loss, one second on, with no process'
$script:fakeNowMs = 999.0
Invoke-HeadLinkPass
Check ((@($sup9.restartMs).Count -eq 0) -and ($sup9.status -ceq 'waiting')) '(9) a pass before the restart is due restarts nothing'
$script:fakeNowMs = 1000.0
Invoke-HeadLinkPass
Check ((@($sup9.restartMs).Count -eq 1) -and ($sup9.nextMs -eq 3000.0) -and ($sup9.status -ceq 'waiting')) '(9) at one second the pass restarts, the restart fails, and the next is at three seconds'
foreach ($tm in @(3000.0, 8000.0, 18000.0, 28000.0)) {
    $script:fakeNowMs = $tm
    Invoke-HeadLinkPass
}
Check ((@($sup9.restartMs).Count -eq 5) -and ($sup9.status -ceq 'stopped')) '(9) five restarts within five minutes, then the supervisor stops'
$script:fakeNowMs = 2000000.0
Invoke-HeadLinkPass
Check ((@($sup9.restartMs).Count -eq 5) -and ($sup9.status -ceq 'stopped')) '(9) a stopped supervisor makes no restart on a later pass'
$rcRes = Invoke-HeadLinkReconnect
Check (($rcRes -ceq 'waiting') -and (@($sup9.restartMs).Count -eq 0) -and ($sup9.nextMs -eq 2001000.0)) ('(9) the operator Reconnect starts again on a new budget: the start fails here, and the next restart is scheduled, not stopped (' + $rcRes + ')')

$script:headBackend = 'vendor-udp'
$script:headLink = New-HeadLinkState
Start-HeadLinkSidecar $false
Invoke-HeadLinkPass
$rcV = Invoke-HeadLinkReconnect
Check (($script:headLink.sup.status -ceq 'none') -and ($null -eq $script:headLink.proc) -and ($rcV -ceq 'none') -and ($script:tickFaults -eq 0)) '(9) under vendor-udp the sidecar functions start nothing and pass nothing, and Reconnect answers none'

$script:headBackend = 'plc-sim'
$stubProcA = New-StubProc
$hlA = New-HeadLinkState
$script:headLink = $hlA
$hlA.proc = $stubProcA
$hlA.sock = (New-StubSock $true 'ok')
$hlA.mainTid = [int][System.Threading.Thread]::CurrentThread.ManagedThreadId
$hlA.sup.status = 'up'
$script:fakeNowMs = 0.0
[void](Step-HeadPlcLink $false)
$script:fakeNowMs = 100.0
[void](Step-HeadPlcLink $false)
$script:fakeNowMs = 250.0
[void](Step-HeadPlcLink $false)
Invoke-HeadLinkPass
$tidNow = [int][System.Threading.Thread]::CurrentThread.ManagedThreadId
Check (($hlA.sock.log.Count -eq 2) -and ($hlA.sock.log[0] -ceq ('LEASE n=1 tid=' + $tidNow + ' resetwin=0 stopgen=0 armgen=1 fit=255 r8ok=0' + "`n")) -and ($hlA.sock.log[1] -ceq ('LEASE n=2 tid=' + $tidNow + ' resetwin=0 stopgen=0 armgen=1 fit=255 r8ok=0' + "`n"))) ('(9) a running sidecar gets a lease when one is due, at 0 and 250 ms, and not at 100 ms; a fresh link state has armGen -1, written as stopgen + 1 (regression review rank 5) (lines ' + $hlA.sock.log.Count + ')')
Check ($hlA.sup.status -ceq 'up') '(9) and it stays up while its leases go out'

$stubSockA = $hlA.sock
$stubProcA.HasExited = $true
$script:fakeNowMs = 300.0
Invoke-HeadLinkPass
Check (($hlA.sup.status -ceq 'waiting') -and ($null -eq $hlA.proc) -and ($null -eq $hlA.sock) -and ($hlA.sup.why -ceq 'the head PLC sidecar exited')) '(9) an exited sidecar is stopped and rescheduled'
Check (([string]$stubSockA.log[$stubSockA.log.Count - 1]) -ceq ("BYE`n")) '(9) and it is sent BYE before the stop'

$hlB = New-HeadLinkState
$script:headLink = $hlB
$hlB.proc = New-StubProc
$hlB.sock = (New-StubSock $true 'ok')
$hlB.mainTid = [int][System.Threading.Thread]::CurrentThread.ManagedThreadId
$hlB.sup.status = 'up'
$hlB.lost = $true
$script:fakeNowMs = 0.0
Invoke-HeadLinkPass
Check (($hlB.sup.status -ceq 'waiting') -and ($hlB.sup.why -ceq 'an HL1 send to the head PLC sidecar was lost')) '(9) a lost HL1 send stops the sidecar and reschedules it'

$hlC = New-HeadLinkState
$script:headLink = $hlC
$hlC.proc = New-StubProc
$hlC.sock = (New-StubSock $true 'ok')
$hlC.mainTid = $tidNow + 1
$hlC.sup.status = 'up'
$script:fakeNowMs = 0.0
Invoke-HeadLinkPass
Check (($hlC.sup.status -ceq 'waiting') -and ([string]$hlC.sup.why).StartsWith('the lease would leave a thread that is not the main thread')) '(9) a lease from another thread is refused, and the sidecar is stopped'

$hlD = New-HeadLinkState
$script:headLink = $hlD
$hlD.proc = New-StubProc
$hlD.sock = (New-StubSock $false 'ok')
$hlD.mainTid = $tidNow
$hlD.sup.status = 'up'
$script:fakeNowMs = 0.0
[void](Step-HeadPlcLink $false)
Check ([bool]$hlD.lost) '(9) a lease that cannot be sent is HL1 loss'
Invoke-HeadLinkPass
Check (($hlD.sup.status -ceq 'waiting') -and ([string]$hlD.sup.why).StartsWith('an HL1 send to the head PLC sidecar was lost')) '(9) and the pass stops the sidecar and reschedules it'
Check ($script:tickFaults -eq 0) '(9) none of these passes threw'

$lstC = New-Object System.Net.Sockets.TcpListener -ArgumentList ([System.Net.IPAddress]::Loopback), 0
$lstC.Start()
$portC = [int]$lstC.LocalEndpoint.Port
$connected = $null
$accC = $null
try {
    $connected = Connect-HeadLinkSocket $portC 2000
    $accC = $lstC.AcceptSocket()
    Check (($null -ne $connected) -and $connected.Connected -and (-not $connected.Blocking)) '(9) Connect-HeadLinkSocket connects to a listener on loopback and returns it non-blocking'
} finally {
    if ($null -ne $connected) { try { $connected.Close() } catch { } }
    if ($null -ne $accC) { try { $accC.Close() } catch { } }
    $lstC.Stop()
}
$lstD = New-Object System.Net.Sockets.TcpListener -ArgumentList ([System.Net.IPAddress]::Loopback), 0
$lstD.Start()
$portD = [int]$lstD.LocalEndpoint.Port
$lstD.Stop()
$noConn = Connect-HeadLinkSocket $portD 2000
Check ($null -eq $noConn) '(9) a connect to a loopback port with no listener returns nothing and throws nothing'

# ============ (10) step S8: the static wiring of the link client into the server (docs/HEAD-BACKEND.md sections 2.1, 2.4 and 7.2) ============
function Get-CallNames($node) {
    $names = @()
    foreach ($c in @($node.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))) {
        $nm = [string]$c.GetCommandName()
        if ($nm -ne '') { $names += $nm }
    }
    return $names
}
function Get-AnyFnNode([string]$name) {
    $n = Get-FnNode $srv $name
    if ($null -eq $n) { $n = Get-FnNode $hp $name }
    return $n
}
# True when the node sits under an if whose condition names the vendor backend (the inline backend test of section 9.4).
function Test-UnderVendorGuard($node) {
    $p = $node.Parent
    while ($null -ne $p) {
        if ($p -is [System.Management.Automation.Language.IfStatementAst]) {
            $c = $p.Clauses[0].Item1.Extent.Text
            if ($c.Contains('headBackend') -and $c.Contains('vendor-udp')) { return $true }
        }
        $p = $p.Parent
    }
    return $false
}
# True when the name reaches Step-HeadPlcLink through the calls of the server and of headplc.ps1 (a breadth-first walk, bounded).
function Test-ReachesStep([string]$start) {
    $seen = @{}
    $queue = New-Object System.Collections.ArrayList
    [void]$queue.Add($start)
    $steps = 0
    while (($queue.Count -gt 0) -and ($steps -lt 400)) {
        $steps = $steps + 1
        $cur = [string]$queue[0]
        $queue.RemoveAt(0)
        if ($cur -ceq 'Step-HeadPlcLink') { return $true }
        if ($seen.ContainsKey($cur)) { continue }
        $seen[$cur] = $true
        $node = Get-AnyFnNode $cur
        if ($null -eq $node) { continue }
        foreach ($nm in @(Get-CallNames $node)) { if (-not $seen.ContainsKey($nm)) { [void]$queue.Add($nm) } }
    }
    return $false
}

$tsrNode = Get-FnNode $srv 'Test-StopRequested'
$tsrStep = @(Get-CommandsNamed $tsrNode 'Step-HeadPlcLink')
Check (($tsrStep.Count -eq 1) -and (Test-UnderVendorGuard $tsrStep[0])) ('(10) Test-StopRequested calls Step-HeadPlcLink once, under the inline backend test (found ' + $tsrStep.Count + ')')
$waNode = Get-FnNode $srv 'Wait-AxesIdle'
$waStep = @(Get-CommandsNamed $waNode 'Step-HeadPlcLink')
Check (($waStep.Count -eq 1) -and (Test-UnderVendorGuard $waStep[0])) ('(10) Wait-AxesIdle calls Step-HeadPlcLink once, under the inline backend test (found ' + $waStep.Count + ')')
$mtNode = Get-FnNode $srv 'Invoke-MachineTick'
$mtUpd = @(Get-CommandsNamed $mtNode 'Update-HeadPlcLink')
$mtBoard = @(Get-CommandsNamed $mtNode 'Update-BoardReports')
Check (($mtUpd.Count -eq 1) -and ($mtBoard.Count -ge 1) -and ($mtUpd[0].Extent.StartOffset -gt $mtBoard[0].Extent.StartOffset)) ('(10) Invoke-MachineTick calls Update-HeadPlcLink once, after Update-BoardReports (found ' + $mtUpd.Count + ')')
$updCalls = @(Get-CommandsNamed $srv 'Update-HeadPlcLink')
Check (($updCalls.Count -eq 1) -and ((Get-EnclosingFnName $updCalls[0]) -ceq 'Invoke-MachineTick')) ('(10) Update-HeadPlcLink is called from nowhere else in the server (found ' + $updCalls.Count + ')')
$gbpNode = Get-FnNode $srv 'Get-HeadBoardProblem'
$gbpText = [string]$gbpNode.Extent.Text
$gbpDispatch = $gbpText.IndexOf("-clike 'plc-*'")
$gbpPing = $gbpText.IndexOf('Get-BoardPortProblem $HeadIp')
Check (($gbpDispatch -ge 0) -and ($gbpText.IndexOf('Get-HeadPlcProblem') -gt $gbpDispatch) -and ($gbpPing -gt $gbpDispatch)) '(10) Get-HeadBoardProblem answers from Get-HeadPlcProblem under a PLC backend, before its vendor ping'
Check ((@(Get-CommandsNamed $srv 'Get-HeadPlcProblem')).Count -eq 2) '(10) Get-HeadPlcProblem is called in Get-HeadBoardProblem and once more, in the readback of the Z heights (step S9b), and nowhere else'
$wtNode = Get-FnNode $srv 'Wait-HeadPlcTicket'
Check (($null -ne $wtNode) -and (@(Get-CommandsNamed $wtNode 'Test-StopRequested')).Count -ge 1 -and ([string]$wtNode.Extent.Text).Contains('1500')) '(10) Wait-HeadPlcTicket calls Test-StopRequested on each pass and is bounded at 1500 ms by default'
$stwNode = Get-FnNode $srv 'Get-ServedStopText'
Check (($null -ne $stwNode) -and (@(Get-CommandsNamed $stwNode 'Get-HeadPlcStoppedText')).Count -eq 1) '(10) Get-ServedStopText asks for the head-PLC text, and the vendor text is its fallback'
$waits = @('Wait-IdleServingStop', 'Wait-GantryServingStop', 'Wait-SlicesServingStop', 'Wait-HomeEdge', 'Wait-HomeEdges', 'Exit-HomeSensor', 'Invoke-GantryHome', 'Wait-HeadPlcTicket', 'Wait-AxesIdle')
$noStep = @()
foreach ($w in $waits) {
    if (($null -eq (Get-AnyFnNode $w)) -or (-not (Test-ReachesStep $w))) { $noStep += $w }
}
Check ($noStep.Count -eq 0) ('(10) every stop-serving wait reaches Step-HeadPlcLink (' + $waits.Count + ' checked, not reaching: ' + ($noStep -join ', ') + ')')
$newWebui = ''
foreach ($nm in @('Get-ServedStopText', 'Wait-HeadPlcTicket', 'Update-HeadPlcLink')) { $newWebui += (Get-FnText $srv $nm) }
Check (Test-Ascii $newWebui) '(10) the step S8 server functions hold no character above 127'
$s8Bad = @(Get-Bad51Nodes (Get-FnNode $srv 'Get-ServedStopText')) + @(Get-Bad51Nodes (Get-FnNode $srv 'Wait-HeadPlcTicket')) + @(Get-Bad51Nodes (Get-FnNode $srv 'Update-HeadPlcLink'))
Check ($s8Bad.Count -eq 0) ('(10) the step S8 server functions use nothing Windows PowerShell 5.1 lacks' + $(if ($s8Bad.Count -gt 0) { ' (' + (($s8Bad | Select-Object -Unique) -join ', ') + ')' } else { '' }))

# ============ (11) step S8: the pure functions of the link client ============
$pl1 = Read-HeadPlcLine 'ST age_ms=12 state=STOP_LATCHED epoch=3 boot=1 fault=0'
Check (($pl1.ok) -and ($pl1.verb -ceq 'ST') -and ($pl1.fields['age_ms'] -ceq '12') -and ($pl1.fields['state'] -ceq 'STOP_LATCHED')) '(11) a valid ST line parses to its verb and fields'
$badLines = @('st age_ms=1', 'ST age_ms', 'ST Age=1', 'ST age_ms=1 x', 'ST age_ms=1/2', 'ST a=', '', '   ', ('ST ' + ('a' * 1025)))
$badOk = 0
foreach ($bl in $badLines) { if ((Read-HeadPlcLine $bl).ok) { $badOk = $badOk + 1 } }
Check ($badOk -eq 0) '(11) a line with a lower-case verb, no equals sign, an upper-case key, a bad value, an empty field or over 1024 characters is not ok'
Check ((-not (Read-HeadPlcLine $null).ok) -and ((Read-HeadPlcLine 'LINK st=up').ok)) '(11) a null line is not ok, and LINK st=up is'
$bareHl = New-HeadLinkState
Check (((Read-HeadPlcLine 'ST').ok) -and ((Set-HeadPlcLinkLine $bareHl 'ST' 0.0) -ceq 'malformed') -and ($null -eq $bareHl.st)) '(11) a bare ST verb parses, and the ST handler refuses it as malformed with no status kept'
Check (((Get-HeadPlcTicketRank 'SUBMITTED') -lt (Get-HeadPlcTicketRank 'QUEUED')) -and ((Get-HeadPlcTicketRank 'WRITING') -lt (Get-HeadPlcTicketRank 'ACKED')) -and ((Get-HeadPlcTicketRank 'ACKED') -lt (Get-HeadPlcTicketRank 'DONE')) -and ((Get-HeadPlcTicketRank 'FOO') -eq 0)) '(11) the ticket states are ranked SUBMITTED, QUEUED, WRITING, ACKED, DONE, and an unknown state has no rank'
$tk = New-HeadPlcTicket 5 'SUBMITTED' ''
Check ((Set-HeadPlcTicketState $tk 'QUEUED' '') -and ($tk.state -ceq 'QUEUED')) '(11) a ticket moves forward: SUBMITTED to QUEUED'
Check ((-not (Set-HeadPlcTicketState $tk 'SUBMITTED' '')) -and ($tk.state -ceq 'QUEUED')) '(11) a ticket never moves backward: a SUBMITTED report after QUEUED is ignored'
Check ((Set-HeadPlcTicketState $tk 'WRITING' '') -and (Set-HeadPlcTicketState $tk 'ACKED' '') -and (Set-HeadPlcTicketState $tk 'DONE' '') -and ($tk.state -ceq 'DONE')) '(11) a ticket reaches DONE through WRITING and ACKED'
Check ((-not (Set-HeadPlcTicketState $tk 'WRITING' '')) -and ($tk.state -ceq 'DONE')) '(11) DONE is not moved back by a later WRITING'
$tk2 = New-HeadPlcTicket 6 'SUBMITTED' ''
Check ((Set-HeadPlcTicketState $tk2 'REFUSED' 'busy') -and ($tk2.state -ceq 'REFUSED') -and ($tk2.why -ceq 'busy')) '(11) REFUSED ends a ticket from SUBMITTED, with its reason'
Check ((-not (Set-HeadPlcTicketState $tk2 'ACKED' '')) -and (-not (Set-HeadPlcTicketState $tk2 'LOST' 'x')) -and ($tk2.state -ceq 'REFUSED')) '(11) an ended ticket stays ended, whatever arrives after it'
Check ((-not (Set-HeadPlcTicketState (New-HeadPlcTicket 7 'QUEUED' '') 'FOO' '')) -and (Test-HeadPlcTicketEnded 'EXPIRED') -and (-not (Test-HeadPlcTicketEnded 'ACKED'))) '(11) an unknown state is ignored, and EXPIRED ends a ticket while ACKED does not'
$stHl = @{ st = @{ fields = @{}; ageMs = 0.0; recvMs = 0.0 } }
Check ((-not (Test-HeadPlcStStale $stHl 300.0)) -and (Test-HeadPlcStStale $stHl 301.0)) '(11) an ST is fresh at exactly 300 ms of age and stale past it'
$stHl2 = @{ st = @{ fields = @{}; ageMs = 250.0; recvMs = 0.0 } }
Check (Test-HeadPlcStStale $stHl2 60.0) '(11) the age the PLC wrote counts with the time since it arrived (250 + 60 is over 300)'
Check (Test-HeadPlcStStale @{ st = $null } 0.0) '(11) a link that has never read an ST is stale'
Check (((Get-HeadPlcCauseWords 'head_plc_link_lost') -ceq 'link was lost') -and ((Get-HeadPlcCauseWords 'head_plc_watchdog') -ceq 'watchdog tripped') -and ((Get-HeadPlcCauseWords 'head_plc_fault') -ceq 'reported a fault') -and ((Get-HeadPlcCauseWords 'other') -ceq '')) '(11) the three head-PLC causes read as their words, and any other cause reads as nothing'
$script:stopServedCause = 'head_plc_watchdog'
Check-Eq (Get-HeadPlcStoppedText 'homing') 'Stopped: the head PLC watchdog tripped during homing.' '(11) the wait text names the cause and the wait'
$script:stopServedCause = 'other'
Check-Eq (Get-HeadPlcStoppedText 'homing') '' '(11) a stop that is not a head-PLC cause gives no head-PLC text'
$script:stopServedCause = ''
Check-Eq (Get-HeadPlcSafeStateText 'head_plc_fault') 'Stopped: the head PLC reported a fault while the machine was armed.' '(11) the safe-state reason names the cause'
$hpNone = $script:headLink
$script:headLink = $null
Check ((Get-HeadPlcProblem 0.0) -ceq 'head_plc_link_down: no head PLC link is started') '(11) with no link, the problem is the link being down'
$script:headLink = New-HeadLinkState
$script:headLink.contractBad = $true
Check (([string](Get-HeadPlcProblem 0.0)).StartsWith('head_plc_contract:')) '(11) a refused contract is the head_plc_contract problem'
$script:headLink.contractBad = $false
Check (([string](Get-HeadPlcProblem 0.0)).StartsWith('head_plc_link_down:')) '(11) a link that has read no ST is down'
$script:headLink.linkUp = $true
$script:headLink.st = @{ fields = @{}; ageMs = 0.0; recvMs = 0.0 }
Check ((Get-HeadPlcProblem 10.0) -ceq '') '(11) a link that is up with a fresh ST has no problem'
$script:headLink = $hpNone

# ============ (12) step S8: a real loopback socket, the non-blocking submit and the drain ============
$lstS = New-Object System.Net.Sockets.TcpListener -ArgumentList ([System.Net.IPAddress]::Loopback), 0
$lstS.Start()
$s8Port = [int]$lstS.LocalEndpoint.Port
$s8Client = $null
$s8Peer = $null
try {
    $s8Client = Connect-HeadLinkSocket $s8Port 2000
    $s8Peer = $lstS.AcceptSocket()
    $s8Peer.ReceiveTimeout = 3000
    $script:headBackend = 'plc-sim'
    $script:headLink = New-HeadLinkState
    $script:headLink.sock = $s8Client
    $sub = Submit-HeadPlcLine 'op=MOVE_ABS ax=2 tgt=-3300 spd=1000 acc=20000 want=Z'
    Check (($sub.ok) -and ($sub.state -ceq 'SUBMITTED') -and ($sub.ticket -eq 1)) '(12) the submit answers at once with ticket 1 in SUBMITTED'
    $rbuf = New-Object byte[] 256
    $rn = $s8Peer.Receive($rbuf)
    $rtext = [System.Text.Encoding]::ASCII.GetString($rbuf, 0, $rn)
    Check ($rtext -ceq ("REQ id=1 op=MOVE_ABS ax=2 tgt=-3300 spd=1000 acc=20000 want=Z" + "`n")) '(12) the peer receives one REQ line with the id, and nothing else'
    $bad = Submit-HeadPlcLine ("op=MOVE_ABS`nREQ id=9")
    Check ((-not $bad.ok) -and ($bad.why -ceq 'bad_body') -and ($s8Client.Available -eq 0)) '(12) a body with a line break is refused, and nothing is sent'
    $peerLine = [System.Text.Encoding]::ASCII.GetBytes("ST age_ms=5 state=OPEN epoch=3 boot=1 fault=0")
    [void]$s8Peer.Send($peerLine)
    $gotSt = @()
    $dl = [double](Get-Date).AddSeconds(3).Ticks
    while ((([string]$script:headLink.inbuf).Length -lt 10) -and ([double](Get-Date).Ticks -lt $dl)) { $gotSt = @(Read-HeadLinkLines $script:headLink); Start-Sleep -Milliseconds 5 }
    $gotSt = @(Read-HeadLinkLines $script:headLink)
    Check (($gotSt.Count -eq 0) -and (-not $script:headLink.lost) -and ([string]$script:headLink.inbuf -ceq 'ST age_ms=5 state=OPEN epoch=3 boot=1 fault=0')) '(12) a partial line is not returned before its line break arrives'
    $peerRest = [System.Text.Encoding]::ASCII.GetBytes("`nLINK st=up`n")
    [void]$s8Peer.Send($peerRest)
    $gotAll = @()
    $dl2 = [double](Get-Date).AddSeconds(3).Ticks
    while (($gotAll.Count -lt 2) -and ([double](Get-Date).Ticks -lt $dl2)) { $gotAll += @(Read-HeadLinkLines $script:headLink); Start-Sleep -Milliseconds 5 }
    Check (($gotAll.Count -eq 2) -and ($gotAll[0] -ceq 'ST age_ms=5 state=OPEN epoch=3 boot=1 fault=0') -and ($gotAll[1] -ceq 'LINK st=up')) '(12) the drain returns whole lines in order once the line break has arrived'
    $s8Peer.Close()
    $dl3 = [double](Get-Date).AddSeconds(3).Ticks
    while ((-not $script:headLink.lost) -and ([double](Get-Date).Ticks -lt $dl3)) { [void](Read-HeadLinkLines $script:headLink) ; Start-Sleep -Milliseconds 5 }
    Check ([bool]$script:headLink.lost) '(12) a sidecar that closes its end is HL1 loss, found by the drain'
} finally {
    if ($null -ne $s8Client) { try { $s8Client.Close() } catch { } }
    if ($null -ne $s8Peer) { try { $s8Peer.Close() } catch { } }
    $lstS.Stop()
}

# ============ (13) step S8: Step-HeadPlcLink, against a stub link that reads and sends ============
# A socket-like object that reads: its inbound text is what Available and Receive give, and Poll answers SelectRead with closed.
function New-StubIn([string]$inbound) {
    $s = [pscustomobject]@{ pending = $inbound; closed = $false; writable = $true; sends = 0; log = (New-Object System.Collections.ArrayList) }
    $s | Add-Member -MemberType ScriptProperty -Name Available -Value { [int]([System.Text.Encoding]::ASCII.GetByteCount([string]$this.pending)) }
    $s | Add-Member -MemberType ScriptMethod -Name Poll -Value {
        param($timeout, $selectMode)
        if ([string]$selectMode -ceq 'SelectRead') { return [bool]$this.closed }
        return [bool]$this.writable
    }
    $s | Add-Member -MemberType ScriptMethod -Name Send -Value {
        param($buf)
        $this.sends = [int]$this.sends + 1
        [void]$this.log.Add([System.Text.Encoding]::ASCII.GetString($buf))
        return [int]$buf.Length
    }
    $s | Add-Member -MemberType ScriptMethod -Name Receive -Value {
        param($buf)
        $bytes = [System.Text.Encoding]::ASCII.GetBytes([string]$this.pending)
        $n = [int][Math]::Min([int]$bytes.Length, [int]$buf.Length)
        [Array]::Copy($bytes, 0, $buf, 0, $n)
        $this.pending = [string]$this.pending.Substring($n)
        return $n
    }
    $s | Add-Member -MemberType ScriptMethod -Name Close -Value { return }
    return $s
}
# A link for the causes: LINK st=up and one ST line, the machine's state fixed by the test, the lease due at once.
function New-S13Link([string]$first) {
    # Step S11e: each case here is a process of its own. The suspect state is host memory that outlives a link, so a socket opened after an earlier case's socket
    # had been up is a reconnect, which marks the Z axes and sends a SUSPECT line; these cases count sends and read the causes of the lease, so they start clean.
    Reset-HeadPlcSuspectState
    $hx = New-HeadLinkState
    $hx.sock = (New-StubIn ("LINK st=up`n" + $first))
    $hx.mainTid = [int][System.Threading.Thread]::CurrentThread.ManagedThreadId
    $hx.proc = New-StubProc
    $hx.sup.status = 'up'
    return $hx
}
$tid13 = [int][System.Threading.Thread]::CurrentThread.ManagedThreadId

# Under vendor-udp nothing is read, sent or decided, even with a socket and a line waiting.
$script:headBackend = 'vendor-udp'
$h0 = New-HeadLinkState
$h0.sock = (New-StubIn ("LINK st=up`n"))
$h0.mainTid = $tid13
$script:headLink = $h0
$script:fakeNowMs = 0.0
$c0 = [string](Step-HeadPlcLink $true)
Check (($c0 -ceq '') -and ($h0.sock.sends -eq 0) -and (-not [bool]$h0.linkUp) -and ([string]$h0.sock.pending -ceq ("LINK st=up`n"))) '(13) under vendor-udp Step-HeadPlcLink sends nothing, reads nothing and decides nothing'
$script:headBackend = 'plc-sim'

# With no socket nothing happens.
$h1 = New-HeadLinkState
$h1.mainTid = $tid13
$script:headLink = $h1
Check (([string](Step-HeadPlcLink $false)) -ceq '') '(13) with no socket and the machine disarmed Step-HeadPlcLink returns nothing'
# Combined review fix (r1 item 1): the old answer for an ARMED machine with no socket was '' as well, which let a torn-down sidecar leave the machine armed with the
# heartbeat stopped. An armed machine with no HL1 socket has no beat, and that is a lost link.
Check (([string](Step-HeadPlcLink $true)) -ceq 'head_plc_link_lost') '(13) with no socket and the machine ARMED Step-HeadPlcLink returns head_plc_link_lost (combined review, r1 item 1)'

# A re-entrant call returns at once and leaves the busy flag as it found it.
$h2 = New-HeadLinkState
$h2.sock = (New-StubIn ("LINK st=up`n"))
$h2.mainTid = $tid13
$h2.stepBusy = $true
$script:headLink = $h2
$c2 = [string](Step-HeadPlcLink $true)
Check (($c2 -ceq '') -and ($h2.sock.sends -eq 0) -and ([string]$h2.sock.pending -ceq ("LINK st=up`n")) -and [bool]$h2.stepBusy) '(13) a re-entrant call returns nothing, reads and sends nothing, and leaves the busy flag set'

# plc-bench is the same as plc-sim: one lease goes out when one is due.
$script:headBackend = 'plc-bench'
$hB = New-S13Link "ST age_ms=0 state=OPEN epoch=3 boot=1 fault=0`n"
$script:headLink = $hB
$script:fakeNowMs = 0.0
$cB = [string](Step-HeadPlcLink $true)
Check (($cB -ceq '') -and ($hB.sock.sends -eq 1)) '(13) under plc-bench the same pass runs: one LEASE is sent and the link is read'
$script:headBackend = 'plc-sim'

# Armed and healthy: one LEASE, the LINK and the ST read, and no cause.
$hA = New-S13Link "ST age_ms=5 state=OPEN epoch=3 boot=1 fault=0`n"
$script:headLink = $hA
$script:fakeNowMs = 0.0
$a1 = [string](Step-HeadPlcLink $true)
Check (($a1 -ceq '') -and [bool]$hA.linkUp -and ($null -ne $hA.st) -and ($hA.sock.sends -eq 1) -and ([string]$hA.sock.log[0] -ceq ("LEASE n=1 tid=" + $tid13 + " resetwin=0 stopgen=0 armgen=1 fit=255 r8ok=0" + "`n"))) ('(13) armed and healthy: one LEASE goes out, the LINK and the ST are read, and there is no cause (cause [' + $a1 + '])')
# 100 ms on: no lease is due, and the ST of 5 ms plus 100 ms is still fresh.
$script:fakeNowMs = 100.0
$a2 = [string](Step-HeadPlcLink $true)
Check (($a2 -ceq '') -and ($hA.sock.sends -eq 1)) '(13) 100 ms on, no lease is due, and a fresh ST is no cause'
# 400 ms on: the ST is stale (5 ms plus 400 ms is over 300 ms), and the lease at 400 ms is due and goes out.
$script:fakeNowMs = 400.0
$a3 = [string](Step-HeadPlcLink $true)
Check (($a3 -ceq 'head_plc_link_lost') -and ($hA.sock.sends -eq 2)) ('(13) 400 ms on the ST is stale, so the cause is head_plc_link_lost, and the lease at 400 ms went out (cause [' + $a3 + '])')
# A fresh ST that reads STOP_LATCHED is the watchdog.
$hA.sock.pending = ("ST age_ms=0 state=STOP_LATCHED epoch=3 boot=1 fault=0`n")
$script:fakeNowMs = 450.0
$a4 = [string](Step-HeadPlcLink $true)
Check ($a4 -ceq 'head_plc_watchdog') ('(13) a fresh ST that reads STOP_LATCHED is head_plc_watchdog (cause [' + $a4 + '])')
# An ST without its fault field is malformed, and the newest good ST is kept.
$hA.sock.pending = ("ST age_ms=1 state=OPEN epoch=3 boot=1`n")
$script:fakeNowMs = 460.0
[void](Step-HeadPlcLink $true)
Check ((([long]$hA.malformed) -eq 1) -and ([string]$hA.st.fields['state'] -ceq 'STOP_LATCHED')) '(13) an ST without its fault field is malformed, and the newest good ST is kept'

# Fault, epoch, boot and the cause word, each against the baseline of its own first armed pass.
$hF = New-S13Link "ST age_ms=0 state=OPEN epoch=3 boot=1 fault=0`n"
$script:headLink = $hF
$script:fakeNowMs = 0.0
$f1 = [string](Step-HeadPlcLink $true)
$hF.sock.pending = ("ST age_ms=0 state=OPEN epoch=3 boot=1 fault=7`n")
$script:fakeNowMs = 10.0
$f2 = [string](Step-HeadPlcLink $true)
Check (($f1 -ceq '') -and ($f2 -ceq 'head_plc_fault')) ('(13) the first armed pass takes the baseline; a fault of 7 is head_plc_fault (causes [' + $f1 + '] then [' + $f2 + '])')

$hEp = New-S13Link "ST age_ms=0 state=OPEN epoch=3 boot=1 fault=0`n"
$script:headLink = $hEp
$script:fakeNowMs = 0.0
$e1 = [string](Step-HeadPlcLink $true)
$hEp.sock.pending = ("ST age_ms=0 state=OPEN epoch=4 boot=1 fault=0`n")
$script:fakeNowMs = 10.0
$e2 = [string](Step-HeadPlcLink $true)
Check (($e1 -ceq '') -and ($e2 -ceq 'head_plc_watchdog')) ('(13) an epoch that moves while armed is head_plc_watchdog (causes [' + $e1 + '] then [' + $e2 + '])')

$hBt = New-S13Link "ST age_ms=0 state=OPEN epoch=3 boot=1 fault=0`n"
$script:headLink = $hBt
$script:fakeNowMs = 0.0
$b1 = [string](Step-HeadPlcLink $true)
$hBt.sock.pending = ("ST age_ms=0 state=OPEN epoch=3 boot=2 fault=0`n")
$script:fakeNowMs = 10.0
$b2 = [string](Step-HeadPlcLink $true)
Check (($b1 -ceq '') -and ($b2 -ceq 'head_plc_fault')) ('(13) a boot count that changes while armed is head_plc_fault (causes [' + $b1 + '] then [' + $b2 + '])')

$hCw = New-S13Link "ST age_ms=0 state=OPEN epoch=3 boot=1 fault=0 cause=WATCHDOG`n"
$script:headLink = $hCw
$script:fakeNowMs = 0.0
$cw = [string](Step-HeadPlcLink $true)
Check ($cw -ceq 'head_plc_watchdog') ('(13) a PLC that reports STOP_CAUSE WATCHDOG is head_plc_watchdog (cause [' + $cw + '])')

# Disarmed: no cause, and the next arm takes a new baseline (the boot count changed while disarmed is not a fault).
$hDis = New-S13Link "ST age_ms=0 state=OPEN epoch=3 boot=1 fault=0`n"
$script:headLink = $hDis
$script:fakeNowMs = 0.0
$d1 = [string](Step-HeadPlcLink $true)
$hDis.sock.pending = ("ST age_ms=0 state=OPEN epoch=3 boot=2 fault=0`n")
$script:fakeNowMs = 10.0
$d2 = [string](Step-HeadPlcLink $false)
$script:fakeNowMs = 20.0
$d3 = [string](Step-HeadPlcLink $true)
Check (($d1 -ceq '') -and ($d2 -ceq '') -and ($d3 -ceq '') -and (-not [bool]$hDis.lost)) ('(13) disarmed, nothing is judged; the next arm takes its baseline from the new boot count (causes [' + $d1 + '], [' + $d2 + '], [' + $d3 + '])')

# The sidecar's tickets: a RES line moves its ticket, an ACKED carries its sequence, and a RES for no ticket is unhandled.
$hT = New-S13Link "ST age_ms=0 state=OPEN epoch=3 boot=1 fault=0`n"
$script:headLink = $hT
$script:fakeNowMs = 0.0
[void](Step-HeadPlcLink $false)
$sub13 = Submit-HeadPlcLine 'op=MOVE_ABS ax=2 tgt=0 spd=1 acc=1 want=Z'
$hT.sock.pending = ("RES id=1 st=WRITING`nRES id=1 st=ACKED seq=4`nRES id=9 st=DONE`n")
$script:fakeNowMs = 10.0
[void](Step-HeadPlcLink $false)
$tk13 = [string](Get-HeadPlcTicketState 1)
Check (($sub13.ok) -and ($tk13 -ceq 'ACKED') -and (([long]$hT.tickets['1'].seq) -eq 4) -and (([long]$hT.unhandled) -eq 1)) ('(13) RES lines drained by Step move ticket 1 to ACKED with seq 4, and a RES for no ticket is unhandled (state ' + $tk13 + ')')

# HL1 loss: an error inside the step while armed is head_plc_link_lost; a lease that cannot be written now is lost; a lease from another thread is lost.
$hX = New-HeadLinkState
$hX.sock = (New-StubIn '')
$hX.mainTid = $tid13
$hX.lastLeaseMs = 'not a number'
$script:headLink = $hX
$script:fakeNowMs = 0.0
$x1 = [string](Step-HeadPlcLink $true)
Check (($x1 -ceq 'head_plc_link_lost') -and [bool]$hX.lost -and (-not [bool]$hX.stepBusy)) ('(13) an error inside the step while armed is head_plc_link_lost, sets the lost flag, and clears the busy flag (cause [' + $x1 + '])')
$hX.lost = $false
$hX.lastLeaseMs = 'not a number'
$x2 = [string](Step-HeadPlcLink $false)
Check (($x2 -ceq '') -and [bool]$hX.lost) '(13) an error while not armed is the lost flag, with no cause'

$hW = New-HeadLinkState
$hW.sock = (New-StubIn '')
$hW.sock.writable = $false
$hW.mainTid = $tid13
$script:headLink = $hW
$script:fakeNowMs = 0.0
$w1 = [string](Step-HeadPlcLink $false)
Check (($w1 -ceq '') -and [bool]$hW.lost -and ([double]$hW.lastLeaseMs -eq -1.0) -and ($hW.sock.sends -eq 0)) '(13) a LEASE that cannot be written now is HL1 loss, and the lease is not counted as sent'

$hL = New-HeadLinkState
$hL.sock = (New-StubIn '')
$hL.mainTid = $tid13 + 1
$script:headLink = $hL
$script:fakeNowMs = 0.0
$l1 = [string](Step-HeadPlcLink $true)
Check (($l1 -ceq 'head_plc_link_lost') -and [bool]$hL.lost -and ($hL.sock.sends -eq 0)) ('(13) a LEASE from another thread is HL1 loss and is not sent (cause [' + $l1 + '])')

# ============ (14) step S8: the server's functions, loaded from webui-server.ps1 and run against stubs ============
$s14Src = @()
$s14Ok = $true
foreach ($nm in @('Test-StopRequested', 'Wait-AxesIdle', 'Update-HeadPlcLink', 'Get-HeadBoardProblem', 'Wait-HeadPlcTicket', 'Get-ServedStopText', 'Enter-HeadPlcSafeState')) {
    $fnHits = @(Get-TopFn $srv $nm)
    if ($fnHits.Count -ne 1) { $s14Ok = $false }
    $s14Src += $fnHits
}
Check $s14Ok '(14) the seven server functions are top-level and each is defined once'
. ([scriptblock]::Create((@($s14Src | ForEach-Object { $_.Extent.Text })) -join "`n`n"))

# The stubs these call: the second stop door (no stop), the listener (nothing queued), the safe state (recorded), the vendor ping and the
# axis poll (counted).
$script:s14EnterCount = 0
$script:s14EnterReason = ''
$script:s14EnterCause = ''
$script:s14PortCalls = 0
$script:s14IdleCalls = 0
$script:s14IdleAnswer = $true
function Invoke-SentinelStopIfRequested { return $false }
function Take-OneCompletedRequest { return }
function Enter-SafeState([string]$reason, [string]$cause = 'other') {
    $script:s14EnterCount = [int]$script:s14EnterCount + 1
    $script:s14EnterReason = $reason
    $script:s14EnterCause = $cause
}
function Get-BoardPortProblem([string]$ip) {
    $script:s14PortCalls = [int]$script:s14PortCalls + 1
    return ''
}
function Test-AxesIdle {
    $script:s14IdleCalls = [int]$script:s14IdleCalls + 1
    return [bool]$script:s14IdleAnswer
}
# Sets the backend, the armed flag, a fresh link with the given inbound text, and clears the counters.
function Set-S14State([string]$backend, [bool]$armed, [string]$inbound) {
    $script:headBackend = $backend
    $script:machineState = @{ armed = $armed }
    $script:stopServedCause = ''
    $script:s14EnterCount = 0
    $script:s14EnterReason = ''
    $script:s14EnterCause = ''
    $script:s14PortCalls = 0
    $script:s14IdleCalls = 0
    $script:s14IdleAnswer = $true
    $script:readyRest = New-Object System.Collections.ArrayList
    $script:fakeNowMs = 0.0
    $hs = New-HeadLinkState
    $hs.sock = (New-StubIn $inbound)
    $hs.mainTid = [int][System.Threading.Thread]::CurrentThread.ManagedThreadId
    $hs.proc = New-StubProc
    $hs.sup.status = 'up'
    $script:headLink = $hs
    return $hs
}
$latched = "ST age_ms=0 state=STOP_LATCHED epoch=3 boot=1 fault=0`n"
$healthy = "LINK st=up`nST age_ms=0 state=OPEN epoch=3 boot=1 fault=0`n"

# Test-StopRequested: a latched PLC is nothing under vendor-udp, and nothing while the machine is not armed.
$hv = Set-S14State 'vendor-udp' $true ("LINK st=up`n" + $latched)
$rv = [bool](Test-StopRequested)
Check ((-not $rv) -and ($script:s14EnterCount -eq 0) -and ([string]$hv.sock.pending -ceq ("LINK st=up`n" + $latched))) '(14) under vendor-udp Test-StopRequested answers false, enters nothing, and does not read the link'
$hu = Set-S14State 'plc-sim' $false ("LINK st=up`n" + $latched)
$ru = [bool](Test-StopRequested)
Check ((-not $ru) -and ($script:s14EnterCount -eq 0)) '(14) under plc-sim with the machine not armed, a latched PLC is not a stop'
# Armed and healthy: the wait goes on.
$null = Set-S14State 'plc-sim' $true $healthy
$rh = [bool](Test-StopRequested)
Check ((-not $rh) -and ($script:s14EnterCount -eq 0)) '(14) armed and healthy, Test-StopRequested answers false'
# Armed, the first pass set the baseline; then a latched PLC ends the wait as a stop, with its cause and its reason.
$hw = Set-S14State 'plc-sim' $true $healthy
[void](Test-StopRequested)
$hw.sock.pending = $latched
$script:fakeNowMs = 5.0
$rw = [bool](Test-StopRequested)
Check (($rw) -and ($script:s14EnterCount -eq 1) -and ($script:s14EnterCause -ceq 'head_plc_watchdog') -and ($script:s14EnterReason -ceq 'Stopped: the head PLC watchdog tripped while the machine was armed.') -and ($script:stopServedCause -ceq 'head_plc_watchdog')) '(14) armed, a latched PLC ends the wait as a stop: it enters the safe state once with its cause and reason, and records the cause'
# Armed with no status at all: the link was lost, and that is the cause.
$null = Set-S14State 'plc-sim' $true "LINK st=up`n"
$rl = [bool](Test-StopRequested)
Check (($rl) -and ($script:s14EnterCause -ceq 'head_plc_link_lost') -and ($script:s14EnterReason -ceq 'Stopped: the head PLC link was lost while the machine was armed.')) '(14) armed with no status, Test-StopRequested ends the wait as head_plc_link_lost'

# Update-HeadPlcLink (the tick): nothing under vendor-udp or while unarmed; one entry for a cause while armed.
$null = Set-S14State 'plc-sim' $true $healthy
Update-HeadPlcLink
$script:headLink.sock.pending = $latched
Update-HeadPlcLink
Check (($script:s14EnterCount -eq 1) -and ($script:s14EnterCause -ceq 'head_plc_watchdog') -and ($script:stopServedCause -ceq 'head_plc_watchdog')) '(14) the tick enters the safe state once for a head-PLC cause while armed, with the cause recorded'
$null = Set-S14State 'vendor-udp' $true $latched
$tv = [string]$script:headLink.sock.pending
Update-HeadPlcLink
Check (($script:s14EnterCount -eq 0) -and ([string]$script:headLink.sock.pending -ceq $tv)) '(14) under vendor-udp the tick does not read the link and enters nothing'
$null = Set-S14State 'plc-sim' $false $latched
Update-HeadPlcLink
Check ($script:s14EnterCount -eq 0) '(14) unarmed, the tick enters nothing for a latched PLC'

# Wait-AxesIdle: a cause while armed ends the wait with false before the axes are polled; a healthy link lets the poll answer.
$null = Set-S14State 'plc-sim' $true "LINK st=up`n"
$wa1 = [bool](Wait-AxesIdle 500)
Check ((-not $wa1) -and ($script:s14EnterCount -eq 1) -and ($script:s14EnterCause -ceq 'head_plc_link_lost') -and ($script:s14IdleCalls -eq 0)) '(14) Wait-AxesIdle: a head-PLC cause while armed ends the wait with false, enters the safe state once, and does not poll the axes'
$null = Set-S14State 'plc-sim' $true $healthy
$wa2 = [bool](Wait-AxesIdle 500)
Check (($wa2) -and ($script:s14EnterCount -eq 0) -and ($script:s14IdleCalls -eq 1)) '(14) Wait-AxesIdle: a healthy link and idle axes answer true, and the poll is made'

# Get-HeadBoardProblem: under a PLC backend the head board is the link's problem, and the vendor ping is not made.
$null = Set-S14State 'plc-sim' $true $healthy
[void](Step-HeadPlcLink $false)
$gb0 = [string](Get-HeadBoardProblem)
Check (($gb0 -ceq '') -and ($script:s14PortCalls -eq 0)) '(14) under plc-sim a fresh link is no problem for the head board, and the vendor ping is not made'
$script:fakeNowMs = 400.0
$gb1 = [string](Get-HeadBoardProblem)
Check (($gb1.StartsWith('head_plc_link_down:')) -and ($script:s14PortCalls -eq 0)) ('(14) under plc-sim a status 400 ms old is the link being down, and the vendor ping is not made (' + $gb1 + ')')
$script:headLink = $null
$gb2 = [string](Get-HeadBoardProblem)
Check (($gb2 -ceq 'head_plc_link_down: no head PLC link is started') -and ($script:s14PortCalls -eq 0)) '(14) under plc-sim with no link, the head board is down, and the vendor ping is not made'

# Wait-HeadPlcTicket: it ends at its bound with the state it last received; a reply that reaches the state ends it; a STOP ends it; no link is REFUSED.
$null = Set-S14State 'plc-sim' $false $healthy
$subq = Submit-HeadPlcLine 'op=MOVE_ABS ax=2 tgt=0 spd=1 acc=1 want=Z'
$wq1 = Wait-HeadPlcTicket ([long]$subq.ticket) 'ACKED' 40
Check (([string]$wq1.state -ceq 'SUBMITTED') -and (-not [bool]$wq1.stopped)) '(14) Wait-HeadPlcTicket: with no reply the wait ends at its bound in SUBMITTED, and no stop is taken'
$script:headLink.sock.pending = ("RES id=1 st=ACKED seq=9`n")
$wq2 = Wait-HeadPlcTicket ([long]$subq.ticket) 'ACKED' 1000
Check (([string]$wq2.state -ceq 'ACKED') -and (-not [bool]$wq2.stopped)) '(14) Wait-HeadPlcTicket: a reply that reaches the state asked for ends the wait with that state'
$null = Set-S14State 'plc-sim' $true $healthy
$subs = Submit-HeadPlcLine 'op=MOVE_ABS ax=2 tgt=0 spd=1 acc=1 want=Z'
[void](Test-StopRequested)
$script:headLink.sock.pending = $latched
$wq3 = Wait-HeadPlcTicket ([long]$subs.ticket) 'DONE' 1000
Check (([bool]$wq3.stopped) -and ([string]$wq3.state -ceq 'SUBMITTED') -and ($script:s14EnterCount -eq 1)) '(14) Wait-HeadPlcTicket: a latched PLC while the machine is armed ends the wait as a stop, not as a reply, with the ticket still SUBMITTED'
$script:headLink = $null
$wq4 = Wait-HeadPlcTicket 1 'DONE' 1000
Check (([string]$wq4.state -ceq 'REFUSED') -and (-not [bool]$wq4.stopped)) '(14) Wait-HeadPlcTicket: with no link the ticket is REFUSED, so the wait ends at once'

# Get-ServedStopText: the vendor text unless a head-PLC cause served the stop.
$script:stopServedCause = ''
Check-Eq (Get-ServedStopText 'vendor text' 'homing') 'vendor text' '(14) Get-ServedStopText: with no stop cause the vendor text comes back'
$script:stopServedCause = 'head_plc_watchdog'
Check-Eq (Get-ServedStopText 'vendor text' 'homing') 'Stopped: the head PLC watchdog tripped during homing.' '(14) Get-ServedStopText: with a head-PLC cause the head-PLC text names the cause and the wait'
$script:stopServedCause = 'other'
Check-Eq (Get-ServedStopText 'vendor text' 'homing') 'vendor text' '(14) Get-ServedStopText: with a cause that is not a head-PLC cause the vendor text comes back'
$script:stopServedCause = ''
$script:headBackend = 'vendor-udp'

# ============ (15) step S8b: the STOPACK line, and the verdict that sends it ============
# Enter-HeadPlcSafeState: the three head-PLC causes reach Enter-SafeState as quoted constants, and any other cause is recorded as
# head_plc_fault, since the link names only the three (Get-HeadPlcStepCause).
$script:stopServedCause = ''
$script:s14EnterCount = 0
$script:fakeNowMs = 0.0
Enter-HeadPlcSafeState 'head_plc_watchdog'
Check (($script:s14EnterCount -eq 1) -and ($script:s14EnterCause -ceq 'head_plc_watchdog') -and ($script:stopServedCause -ceq 'head_plc_watchdog') -and ($script:s14EnterReason -ceq 'Stopped: the head PLC watchdog tripped while the machine was armed.')) '(15) Enter-HeadPlcSafeState: a watchdog cause enters the safe state once, with its cause and its text, and records the cause'
Enter-HeadPlcSafeState 'something_else'
Check (($script:s14EnterCause -ceq 'head_plc_fault') -and ($script:s14EnterReason -ceq 'Stopped: the head PLC reported a problem while the machine was armed.')) '(15) Enter-HeadPlcSafeState: a cause the link does not name is recorded as head_plc_fault'
$script:stopServedCause = ''

# Send-HeadPlcStopAck, against a stub socket with a fresh or stale ST.
function New-StopAckLink([string]$epoch, [double]$recvMs, [string]$mode) {
    $fields = @{ state = 'STOP_LATCHED'; boot = '1' }
    if ($epoch -cne '') { $fields['epoch'] = $epoch }
    return @{ sock = (New-StubSock $true $mode); st = @{ fields = $fields; ageMs = 0.0; recvMs = $recvMs }; linkUp = $true; lost = $false }
}
$script:fakeNowMs = 1000.0
$script:headLink = $null
Check-Eq (Send-HeadPlcStopAck 5) 'no_link' '(15) Send-HeadPlcStopAck with no link sends nothing and says no_link'
$script:headLink = New-StopAckLink '3' 1000.0 'ok'
$r15a = Send-HeadPlcStopAck 5
Check-Eq $r15a 'sent' '(15) Send-HeadPlcStopAck with a fresh ST sends'
Check-Eq ([string]$script:headLink.sock.log[0]) ("STOPACK fire=5 epoch=3`n") '(15) the line is STOPACK fire=<seq> epoch=<the newest fresh ST epoch>, one line'
Check (([int]$script:headLink.sock.sends -eq 1) -and (-not [bool]$script:headLink.lost)) '(15) one send, and a sent line is not HL1 loss'
$script:headLink = New-StopAckLink '3' 500.0 'ok'
Check-Eq (Send-HeadPlcStopAck 5) 'no_fresh_status' '(15) a status more than 300 ms old sends nothing'
Check (([int]$script:headLink.sock.sends -eq 0)) '(15) and the socket is not written'
$script:headLink = New-StopAckLink '' 1000.0 'ok'
Check-Eq (Send-HeadPlcStopAck 5) 'no_epoch' '(15) a fresh ST without an epoch sends nothing'
$script:headLink = New-StopAckLink '3' 1000.0 'throw'
Check-Eq (Send-HeadPlcStopAck 5) 'error' '(15) a send that throws is an error, not a success'
Check ([bool]$script:headLink.lost) '(15) a failed STOPACK send is HL1 loss: the lost flag is set'

# Update-HeadPlcStopVerdict sends STOPACK only under ACKNOWLEDGED, and once: the call sits in an if whose condition names ACKNOWLEDGED.
$uvNode = Get-FnNode $hp 'Update-HeadPlcStopVerdict'
$ackCalls = @(Get-CommandsNamed $uvNode 'Send-HeadPlcStopAck')
Check ($ackCalls.Count -eq 1) '(15) Update-HeadPlcStopVerdict calls Send-HeadPlcStopAck exactly once'
$ackUnderIf = $false
if ($ackCalls.Count -eq 1) {
    $p = $ackCalls[0].Parent
    while ($null -ne $p) {
        if ($p -is [System.Management.Automation.Language.IfStatementAst]) {
            if (([string]$p.Clauses[0].Item1.Extent.Text).Contains('ACKNOWLEDGED')) { $ackUnderIf = $true }
            break
        }
        $p = $p.Parent
    }
}
Check $ackUnderIf '(15) the STOPACK call is under the ACKNOWLEDGED test, not under any other verdict'
$hpRaw = [System.IO.File]::ReadAllText($Headplc)
$ackAt = $hpRaw.IndexOf('function Send-HeadPlcStopAck')
Check (($ackAt -gt 0) -and ($hpRaw.Substring([Math]::Max(0, $ackAt - 1000), [Math]::Min(1000, $ackAt)).Contains('pending decision 16'))) '(15) the STOPACK sender'"'"'s comment names pending decision 16, and says the parent-death write is not this line'

# ============ (16) step S9c: the drain queues its head.plc_ticket rows and writes none; the tick's wiring ============
# Step-HeadPlcLink (the drain) queues the REFUSED and EXPIRED rows of the RES lines it reads, on the link, and writes no journal row
# itself. Write-Journal is a stub here that records each call, and the count must stay at zero. The tick's wiring is read from the syntax
# trees of webui-server.ps1 and headplc.ps1. The tick itself is run in translate section (5).
function Write-Journal([string]$kind, [string]$msg = '', $data = $null, [string]$subj = '') { $script:s16Kinds += $kind }
$script:s16Kinds = @()
$script:headBackend = 'plc-sim'
$script:fakeNowMs = 0.0
$h16 = New-S13Link ("RES id=1 st=REFUSED why=busy`nRES id=2 st=EXPIRED`nRES id=3 st=DROPPED why=stop`n")
$h16.mainTid = [int][System.Threading.Thread]::CurrentThread.ManagedThreadId
$h16.nextId = [long]3
$h16.tickets['1'] = @{ id = 1; kind = 'valve'; op = 'VALVE_SET'; state = 'QUEUED'; seq = [long]-1; why = ''; journaled = $false; axes = @() }
$h16.tickets['2'] = @{ id = 2; kind = 'move'; op = 'MOVE_REL'; state = 'QUEUED'; seq = [long]-1; why = ''; journaled = $false; axes = @(2) }
$h16.tickets['3'] = @{ id = 3; kind = 'move'; op = 'MOVE_REL'; state = 'QUEUED'; seq = [long]-1; why = ''; journaled = $false; axes = @(2) }
$script:headLink = $h16
$cause16 = [string](Step-HeadPlcLink $true)
Check ((@($h16.journal).Count -eq 2) -and ([string]$h16.journal[0].outcome -ceq 'refused: busy') -and ([string]$h16.journal[0].op -ceq 'VALVE_SET') -and ([long]$h16.journal[0].ticket -eq 1)) '(16) the drain queues the REFUSED row of ticket 1, with its op and outcome refused: busy'
Check ((([string]$h16.journal[1].outcome).StartsWith('expired:')) -and ([long]$h16.journal[1].ticket -eq 2)) '(16) the drain queues the EXPIRED row of ticket 2'
Check ((([string]$h16.tickets['3'].state) -ceq 'DROPPED') -and (-not [bool]$h16.tickets['3'].journaled)) '(16) a DROPPED ticket is not queued'
Check (@($script:s16Kinds).Count -eq 0) '(16) the drain writes no journal row: Write-Journal is never called'

# Step S9d (docs/HEAD-BACKEND.md section 8.4): the drain queues the LOST row of a RES st=LOST line and the DONE row of a RES st=DONE line, and
# writes no journal row for either. Step-HeadPlcLink is called unarmed, so no head-PLC cause is raised by the drain itself.
$script:s16Kinds = @()
$h16b = New-S13Link ("RES id=5 st=LOST why=unconfirmed outcome=unknown`nRES id=6 st=DONE`n")
$h16b.nextId = [long]6
$h16b.tickets['5'] = @{ id = 5; kind = 'move'; op = 'MOVE_REL'; state = 'QUEUED'; seq = [long]-1; why = ''; journaled = $false; axes = @(2); outcome = '' }
$h16b.tickets['6'] = @{ id = 6; kind = 'move'; op = 'MOVE_REL'; state = 'ACKED'; seq = [long]8; why = ''; journaled = $false; axes = @(2); outcome = '' }
$script:headLink = $h16b
[void](Step-HeadPlcLink $false)
Check ((@($h16b.journal).Count -eq 2) -and ([string]$h16b.journal[0].state -ceq 'LOST') -and ([string]$h16b.journal[0].why -ceq 'unconfirmed') -and ([string]$h16b.journal[0].outcome -ceq 'lost: unknown') -and ([long]$h16b.journal[0].ticket -eq 5) -and ([string]$h16b.journal[1].state -ceq 'DONE') -and ([long]$h16b.journal[1].ticket -eq 6)) '(16) S9d: the drain queues the LOST row of ticket 5 and the DONE row of ticket 6, in that order'
Check (@($script:s16Kinds).Count -eq 0) '(16) S9d: the drain writes no journal row for either: Write-Journal is never called'

# The tick's wiring. The queue is written by one call in Update-HeadPlcLink, behind its own ${function:} guard, and after the DONE sweep,
# which is called with the link so that the rows it queues are on it.
$applyDefs16 = @(Get-TopFn $srv 'Apply-HeadPlcTicketRows')
Check ($applyDefs16.Count -eq 1) ('(16) Apply-HeadPlcTicketRows is defined once, at the top level of webui-server.ps1 (found ' + $applyDefs16.Count + ')')
# Combined review fix (g1 item 34, 2026-11-05): Invoke-Stop makes a second call, ahead of its safe_state row, behind the same guard in a try. The tick keeps exactly one call.
$applyAll16 = @(Get-CommandsNamed $srv 'Apply-HeadPlcTicketRows')
$applyCalls16 = @()
$applyStop16 = @()
foreach ($ac in $applyAll16) {
    if ((Get-EnclosingFnName $ac) -ceq 'Update-HeadPlcLink') { $applyCalls16 += $ac }
    if ((Get-EnclosingFnName $ac) -ceq 'Invoke-Stop') { $applyStop16 += $ac }
}
Check (($applyAll16.Count -eq 2) -and ($applyStop16.Count -eq 1)) ('(16) the queue is written by two calls, one in Update-HeadPlcLink and one in Invoke-Stop (found ' + $applyAll16.Count + ')')
Check (($applyCalls16.Count -eq 1) -and ((Get-EnclosingFnName $applyCalls16[0]) -ceq 'Update-HeadPlcLink')) ('(16) the queue is written by one call, in Update-HeadPlcLink (found ' + $applyCalls16.Count + ')')
$stopGuard16 = $false
if ($applyStop16.Count -eq 1) {
    $ifs = $applyStop16[0].Parent
    while (($null -ne $ifs) -and (-not ($ifs -is [System.Management.Automation.Language.IfStatementAst]))) { $ifs = $ifs.Parent }
    if (($null -ne $ifs) -and ([string]$ifs.Clauses[0].Item1.Extent.Text).Contains('function:Apply-HeadPlcTicketRows')) { $stopGuard16 = $true }
}
Check $stopGuard16 '(16) the stop''s call sits behind ${function:Apply-HeadPlcTicketRows} too'
$applyGuard16 = $false
if ($applyCalls16.Count -eq 1) {
    $ifp = $applyCalls16[0].Parent
    while (($null -ne $ifp) -and (-not ($ifp -is [System.Management.Automation.Language.IfStatementAst]))) { $ifp = $ifp.Parent }
    if (($null -ne $ifp) -and ([string]$ifp.Clauses[0].Item1.Extent.Text).Contains('function:Apply-HeadPlcTicketRows')) { $applyGuard16 = $true }
}
Check $applyGuard16 '(16) that call sits behind ${function:Apply-HeadPlcTicketRows}, so a missing function is not thrown'
$doneCalls16 = @()
foreach ($dc in @(Get-CommandsNamed $srv 'Update-HeadPlcDone')) { if ((Get-EnclosingFnName $dc) -ceq 'Update-HeadPlcLink') { $doneCalls16 += $dc } }
Check (($doneCalls16.Count -eq 1) -and ([string]$doneCalls16[0].CommandElements[-1].Extent.Text -ceq '$script:headLink')) '(16) the tick calls the DONE sweep once, with the link as its third argument'
Check (($doneCalls16.Count -eq 1) -and ($applyCalls16.Count -eq 1) -and ($doneCalls16[0].Extent.StartOffset -lt $applyCalls16[0].Extent.StartOffset)) '(16) the DONE sweep comes before the queue is written, so a row the sweep queues goes out in the same tick'
Check (@(Get-CommandsNamed $hp 'Write-Journal').Count -eq 0) '(16) headplc.ps1 calls Write-Journal nowhere: the rows reach the journal only through the tick'

# ============ (17) step S11b: the verb builders, the verb sender, and the ticket machine for session commands and verbs ============
# docs/HEAD-BACKEND.md sections 2.3 and 4.2; docs/SAFETY-RESIDUALS.md, step S11b. The builders are checked by value and by the line grammar the
# sidecar reads (Read-HeadPlcLine). The sender runs against stub sockets under plc-sim. The ticket machine is Set-HeadPlcLinkLine, fed RES lines.
# Nothing here reaches a machine. Nothing in the server calls the verb sender yet: the arm sequence is step S11c. A green run shows that the host
# does what it is written to do against these stubs. It measures nothing about the PLC, a board, a valve or a lift, and it is not a safety function.
Check-Eq (Get-HeadPlcResolveLine 3) 'RESOLVE id=3' '(17) RESOLVE: with no seq the line carries only its id'
Check-Eq (Get-HeadPlcResolveLine 3 7) 'RESOLVE id=3 seq=7' '(17) RESOLVE: a named seq is on the line'
Check-Eq (Get-HeadPlcResolveLine 3 0) 'RESOLVE id=3 seq=0' '(17) RESOLVE: seq 0 is a SEQ and is named, not read as none'
Check-Eq (Get-HeadPlcResolveLine 3 65535) 'RESOLVE id=3 seq=65535' '(17) RESOLVE: seq 65535, the upper edge, is named'
Check ($null -eq (Get-HeadPlcResolveLine 3 65536)) '(17) RESOLVE: seq 65536 builds no line (a bad value is never turned into a looser line)'
Check ($null -eq (Get-HeadPlcResolveLine 3 -2)) '(17) RESOLVE: seq -2 builds no line'
Check ($null -eq (Get-HeadPlcResolveLine 0 5)) '(17) RESOLVE: id 0 builds no line'
Check-Eq (Get-HeadPlcAckRestartLine 4 2) 'ACKRESTART id=4 boot=2 by=operator' '(17) ACKRESTART: id, boot and the literal by=operator'
Check-Eq (Get-HeadPlcAckRestartLine 4 0) 'ACKRESTART id=4 boot=0 by=operator' '(17) ACKRESTART: boot 0 is a boot count and is named'
Check-Eq (Get-HeadPlcAckRestartLine 4 65535) 'ACKRESTART id=4 boot=65535 by=operator' '(17) ACKRESTART: boot 65535, the upper edge, is named'
Check ($null -eq (Get-HeadPlcAckRestartLine 4 65536)) '(17) ACKRESTART: boot 65536 builds no line'
Check ($null -eq (Get-HeadPlcAckRestartLine 4 -1)) '(17) ACKRESTART: a negative boot builds no line'
Check ($null -eq (Get-HeadPlcAckRestartLine 0 2)) '(17) ACKRESTART: id 0 builds no line'
Check-Eq (Get-HeadPlcSuspectLine 0) 'SUSPECT axes=none' '(17) SUSPECT: mask 0 is axes=none, which clears the server mask'
Check-Eq (Get-HeadPlcSuspectLine 5) 'SUSPECT axes=0:2' '(17) SUSPECT: mask 5 names axes 0 and 2'
Check-Eq (Get-HeadPlcSuspectLine 5 9) 'SUSPECT axes=0:2 id=9' '(17) SUSPECT: an id asks for the answer'
Check-Eq (Get-HeadPlcSuspectLine 255) 'SUSPECT axes=0:1:2:3:4:5:6:7' '(17) SUSPECT: mask 255 names the eight Z axes'
Check ($null -eq (Get-HeadPlcSuspectLine 256)) '(17) SUSPECT: mask 256 (an R axis) builds no line, the sidecar names Z axes only'
Check ($null -eq (Get-HeadPlcSuspectLine -1)) '(17) SUSPECT: a negative mask builds no line'
Check ($null -eq (Get-HeadPlcSuspectLine 5 0)) '(17) SUSPECT: id 0 builds no line'
$vLines17 = @((Get-HeadPlcResolveLine 3 7), (Get-HeadPlcResolveLine 3), (Get-HeadPlcAckRestartLine 4 2), (Get-HeadPlcSuspectLine 5 9), (Get-HeadPlcSuspectLine 0))
$vParsed17 = @()
foreach ($vl in $vLines17) { $vParsed17 += (Read-HeadPlcLine $vl) }
Check ((@($vParsed17 | Where-Object { $_.ok }).Count -eq 5) -and ([string]$vParsed17[0].verb -ceq 'RESOLVE') -and ([string]$vParsed17[0].fields['seq'] -ceq '7') -and ([string]$vParsed17[2].fields['by'] -ceq 'operator') -and ([string]$vParsed17[3].fields['axes'] -ceq '0:2')) '(17) every built verb line is a line of the HL1 grammar, with the verb and keys the sidecar reads'

# The sender, under plc-sim, against stub sockets.
$script:headBackend = 'vendor-udp'
$sock17v = New-StubSock $true 'ok'
$script:headLink = (New-HeadLinkState)
$script:headLink.sock = $sock17v
$rV0 = Submit-HeadPlcVerb @{ verb = 'RESOLVE'; seq = 5 }
Check (($rV0.code -ceq 'head_backend_refused') -and (-not $rV0.ok) -and ($sock17v.sends -eq 0) -and ([long]$script:headLink.nextId -eq 0)) '(17) Submit-HeadPlcVerb under vendor-udp is refused, writes nothing and takes no id'
$script:headBackend = 'plc-t13'
Check (((Submit-HeadPlcVerb @{ verb = 'RESOLVE' }).code -ceq 'head_backend_refused') -and ($sock17v.sends -eq 0)) '(17) Submit-HeadPlcVerb under plc-t13 is refused and writes nothing'
$script:headBackend = 'plc-sim'
$rV1 = Submit-HeadPlcVerb @{ verb = 'RESOLVE'; seq = 5 }
Check ($rV1.ok -and ($rV1.state -ceq 'SUBMITTED') -and ($sock17v.sends -eq 1) -and ([string]$sock17v.log[0] -ceq ("RESOLVE id=1 seq=5`n"))) '(17) Submit-HeadPlcVerb under plc-sim writes one RESOLVE line with the new id and returns a SUBMITTED ticket'
$tkV1 = $script:headLink.tickets['1']
Check (([string]$tkV1.kind -ceq 'verb') -and ([string]$tkV1.op -ceq 'RESOLVE') -and ([string]$tkV1.state -ceq 'SUBMITTED')) '(17) the verb ticket is of kind verb and names its op'
$rV2 = Submit-HeadPlcVerb @{ verb = 'RESOLVE' }
Check ($rV2.ok -and ([string]$sock17v.log[1] -ceq ("RESOLVE id=2`n"))) '(17) Submit-HeadPlcVerb: RESOLVE with no seq writes the bare form'
$rV3 = Submit-HeadPlcVerb @{ verb = 'ACKRESTART'; boot = 3 }
Check ($rV3.ok -and ([string]$sock17v.log[2] -ceq ("ACKRESTART id=3 boot=3 by=operator`n")) -and ([string]$script:headLink.tickets['3'].op -ceq 'ACKRESTART')) '(17) Submit-HeadPlcVerb: ACKRESTART writes by=operator'
$rV4 = Submit-HeadPlcVerb @{ verb = 'SUSPECT'; mask = 5 }
Check ($rV4.ok -and ([string]$sock17v.log[3] -ceq ("SUSPECT axes=0:2 id=4`n")) -and ([string]$script:headLink.tickets['4'].kind -ceq 'verb')) '(17) Submit-HeadPlcVerb: SUSPECT always asks for its answer (it carries an id)'
$nextBefore17 = [long]$script:headLink.nextId
$sends17 = [int]$sock17v.sends
foreach ($badVerb in @(@{ verb = 'RESOLVE'; seq = 70000 }, @{ verb = 'RESOLVE'; seq = 'x' }, @{ verb = 'ACKRESTART' }, @{ verb = 'ACKRESTART'; boot = -1 }, @{ verb = 'SUSPECT'; mask = 300 }, @{ verb = 'SUSPECT' }, @{ verb = 'STOP' }, @{ verb = 'resolve' })) {
    $rBad = Submit-HeadPlcVerb $badVerb
    Check (($rBad.code -ceq 'head_plc_bad_op') -and (-not $rBad.ok) -and ([long]$script:headLink.nextId -eq $nextBefore17) -and ($sock17v.sends -eq $sends17)) ('(17) Submit-HeadPlcVerb refuses [' + (($badVerb.Keys | Sort-Object | ForEach-Object { $_ + '=' + [string]$badVerb[$_] }) -join ' ') + '] before any write, and takes no id')
}
Check (((Submit-HeadPlcVerb $null).code -ceq 'head_plc_bad_op') -and ($sock17v.sends -eq $sends17)) '(17) Submit-HeadPlcVerb with no verb is refused'
$script:headLink = $null
Check ((Submit-HeadPlcVerb @{ verb = 'RESOLVE' }).code -ceq 'head_plc_link_down') '(17) Submit-HeadPlcVerb with no link is refused head_plc_link_down'
$script:headLink = (New-HeadLinkState)
$rVn = Submit-HeadPlcVerb @{ verb = 'RESOLVE' }
Check (($rVn.code -ceq 'head_plc_link_down') -and ([string]$script:headLink.tickets[[string]$rVn.ticket].state -ceq 'REFUSED') -and ([string]$script:headLink.tickets[[string]$rVn.ticket].why -ceq 'no_link') -and ([string]$script:headLink.tickets[[string]$rVn.ticket].kind -ceq 'verb')) '(17) Submit-HeadPlcVerb with no socket records a REFUSED verb ticket, as Submit-HeadPlcLine does'
$script:headLink = (New-HeadLinkState)
$script:headLink.sock = (New-StubSock $false 'ok')
$rVw = Submit-HeadPlcVerb @{ verb = 'ACKRESTART'; boot = 1 }
$tkVw = $script:headLink.tickets[[string]$rVw.ticket]
Check ((-not $rVw.ok) -and ($rVw.code -ceq 'head_plc_refused') -and ($rVw.why -ceq 'would_block') -and ([string]$tkVw.state -ceq 'REFUSED') -and [bool]$script:headLink.lost -and (@($script:headLink.journal).Count -eq 1) -and ([string]$script:headLink.journal[0].op -ceq 'ACKRESTART')) '(17) a verb write the socket refuses is HL1 loss: the ticket is REFUSED, the link is marked lost and its REFUSED row is queued'

# The ticket machine. Each case builds a link state with no socket and feeds Set-HeadPlcLinkLine one line.
function New-Link17($tickets) {
    $hx = New-HeadLinkState
    foreach ($k in @($tickets.Keys)) { $hx.tickets[[string]$k] = $tickets[$k] }
    return $hx
}
function New-Tk17([long]$id, [string]$kind, [string]$op, [string]$state) {
    $t = New-HeadPlcTicket $id $state '' $op
    $t.kind = $kind
    return $t
}
# A session command: ACKED is its end. The row is queued once, on the state change, and says it did not read the effect from ST.
$hC = New-Link17 @{ 1 = (New-Tk17 1 'cmd' 'ARM' 'SUBMITTED'); 2 = (New-Tk17 2 'move' 'MOVE_REL' 'SUBMITTED'); 3 = (New-Tk17 3 'valve' 'VALVE_SET' 'SUBMITTED'); 4 = (New-Tk17 4 'cmd' 'SET_COUNT' 'SUBMITTED') }
Check-Eq (Set-HeadPlcLinkLine $hC 'RES id=1 st=QUEUED' 0.0) 'RES' '(17) a cmd ticket reads QUEUED as any ticket does'
Check (([string]$hC.tickets['1'].state -ceq 'QUEUED') -and (@($hC.journal).Count -eq 0)) '(17) a cmd ticket at QUEUED is not DONE and has no row'
Check-Eq (Set-HeadPlcLinkLine $hC 'RES id=1 st=ACKED seq=9' 0.0) 'RES' '(17) a cmd ticket takes RES ACKED'
$tkC = $hC.tickets['1']
Check (([string]$tkC.state -ceq 'DONE') -and ([long]$tkC.seq -eq 9)) '(17) a cmd ticket is DONE when the sidecar says ACKED, and keeps its SEQ'
Check ((@($hC.journal).Count -eq 1) -and ([string]$hC.journal[0].state -ceq 'DONE') -and ([string]$hC.journal[0].op -ceq 'ARM') -and ([long]$hC.journal[0].seq -eq 9) -and ([string]$hC.journal[0].outcome).StartsWith('done: the sidecar reported ACKED') -and ([string]$hC.journal[0].outcome).Contains('did not read its effect from ST')) '(17) that DONE queues one row, which says ACKED and that the effect was not read from ST'
[void](Set-HeadPlcLinkLine $hC 'RES id=1 st=ACKED seq=9' 0.0)
Check ((@($hC.journal).Count -eq 1) -and ([string]$hC.tickets['1'].state -ceq 'DONE')) '(17) a repeated ACKED queues no second row'
[void](Set-HeadPlcLinkLine $hC 'RES id=2 st=ACKED seq=10' 0.0)
[void](Set-HeadPlcLinkLine $hC 'RES id=3 st=ACKED seq=11' 0.0)
Check (([string]$hC.tickets['2'].state -ceq 'ACKED') -and ([string]$hC.tickets['3'].state -ceq 'ACKED') -and (@($hC.journal).Count -eq 1)) '(17) a move ticket and a valve ticket stay ACKED: only a cmd ticket is DONE at ACKED, and a move waits for the DONE rule of section 2.4'
[void](Set-HeadPlcLinkLine $hC 'RES id=4 st=ACKED seq=12' 0.0)
Check (([string]$hC.tickets['4'].state -ceq 'DONE') -and ([string]$hC.journal[1].op -ceq 'SET_COUNT')) '(17) a SET_COUNT ticket is DONE at ACKED as well'
Check ((Update-HeadPlcDone $hC.tickets @{ done_seq = '12'; done = '65535'; aborted = '0' } $hC) -eq 1) '(17) the DONE sweep still moves the move ticket and leaves the cmd tickets to Set-HeadPlcLinkLine'
# A cmd ticket the sidecar refuses ends REFUSED with its reason, as every ticket does.
$hCr = New-Link17 @{ 1 = (New-Tk17 1 'cmd' 'CLEAR_FAULT' 'SUBMITTED') }
[void](Set-HeadPlcLinkLine $hCr 'RES id=1 st=REFUSED why=rehome_required' 0.0)
Check (([string]$hCr.tickets['1'].state -ceq 'REFUSED') -and ([string]$hCr.tickets['1'].why -ceq 'rehome_required') -and (@($hCr.journal).Count -eq 1) -and ([string]$hCr.journal[0].outcome -ceq 'refused: rehome_required')) '(17) a cmd ticket refused by the sidecar ends REFUSED with its why, and queues its REFUSED row'
# A PLC restart after the ACKED does not take a cmd ticket that is already DONE (the restart plan takes ACKED tickets only).
$hCs = New-Link17 @{ 1 = (New-Tk17 1 'cmd' 'ARM' 'SUBMITTED') }
[void](Set-HeadPlcLinkLine $hCs 'RES id=1 st=ACKED seq=5' 0.0)
$planS = Get-HeadPlcRestartPlan @{ lost = '5'; lost_outcome = 'consumed'; ack = 'ACCEPTED' } $hCs.tickets
Check (($planS.kind -ceq 'consumed') -and (@($planS.takes).Count -eq 0)) '(17) a DONE cmd ticket is not taken by a consumed restart plan'

# A verb: it ends on its terminal RES, whose words are kept on the ticket.
$hV = New-Link17 @{ 1 = (New-Tk17 1 'verb' 'RESOLVE' 'SUBMITTED'); 2 = (New-Tk17 2 'verb' 'ACKRESTART' 'SUBMITTED'); 3 = (New-Tk17 3 'verb' 'SUSPECT' 'SUBMITTED'); 4 = (New-Tk17 4 'verb' 'RESOLVE' 'SUBMITTED'); 5 = (New-Tk17 5 'move' 'MOVE_REL' 'ACKED') }
Check-Eq (Set-HeadPlcLinkLine $hV 'SUBMITTED id=1' 0.0) 'SUBMITTED' '(17) a verb ticket reads the SUBMITTED line'
Check-Eq (Set-HeadPlcLinkLine $hV 'RES id=1 st=DONE outcome=lost_consumed ack=ACCEPTED err=none' 0.0) 'RES' '(17) a verb ticket takes its terminal RES'
$d1 = $hV.tickets['1'].detail
Check (([string]$hV.tickets['1'].state -ceq 'DONE') -and ([string]$d1.outcome -ceq 'lost_consumed') -and ([string]$d1.ack -ceq 'ACCEPTED') -and ([string]$d1.err -ceq 'none') -and ([string]$d1.boot -ceq '') -and ([string]$d1.suspect -ceq '')) '(17) RESOLVE DONE: the outcome, ack and err words are kept on the ticket, and the words the line lacks are empty'
Check ((@($hV.journal).Count -eq 1) -and ([string]$hV.journal[0].op -ceq 'RESOLVE') -and ([string]$hV.journal[0].outcome -ceq 'done: the sidecar answered the verb (outcome=lost_consumed ack=ACCEPTED err=none), and the host did not check what the PLC did')) '(17) RESOLVE DONE: one row, which names the words and says the host did not check what the PLC did'
[void](Set-HeadPlcLinkLine $hV 'RES id=2 st=DONE outcome=acknowledged boot=3' 0.0)
Check (([string]$hV.tickets['2'].state -ceq 'DONE') -and ([string]$hV.tickets['2'].detail.outcome -ceq 'acknowledged') -and ([string]$hV.tickets['2'].detail.boot -ceq '3')) '(17) ACKRESTART DONE: the outcome and the boot count are kept'
[void](Set-HeadPlcLinkLine $hV 'RES id=3 st=DONE suspect=5' 0.0)
Check (([string]$hV.tickets['3'].state -ceq 'DONE') -and ([string]$hV.tickets['3'].detail.suspect -ceq '5') -and ([string]$hV.tickets['3'].detail.outcome -ceq '') -and ([string]$hV.journal[2].outcome).Contains('suspect=5')) '(17) SUSPECT DONE: the effective mask is kept, and the row names it'
[void](Set-HeadPlcLinkLine $hV 'RES id=4 st=REFUSED why=not_consumed' 0.0)
Check (([string]$hV.tickets['4'].state -ceq 'REFUSED') -and ([string]$hV.tickets['4'].why -ceq 'not_consumed') -and ($null -eq $hV.tickets['4'].detail) -and ([string]$hV.journal[3].outcome -ceq 'refused: not_consumed')) '(17) a verb the sidecar refuses ends REFUSED with its why and has no detail'
[void](Set-HeadPlcLinkLine $hV 'RES id=5 st=DONE outcome=lost_consumed' 0.0)
Check (([string]$hV.tickets['5'].state -ceq 'DONE') -and ($null -eq $hV.tickets['5'].detail) -and ([string]$hV.journal[4].outcome).Contains('did not check the DONE rule of section 2.4')) '(17) a DONE of a ticket that is not a verb keeps no detail and reads as before (the sidecar text of S9d)'
Check-Eq (Set-HeadPlcLinkLine $hV 'RES id=1 st=DONE outcome=nothing' 0.0) 'RES' '(17) a second terminal RES for a verb is read'
Check (([string]$hV.tickets['1'].detail.outcome -ceq 'lost_consumed') -and (@($hV.journal).Count -eq 5)) '(17) and it changes neither the detail nor the rows of a ticket that is already DONE'
$hVd = New-Link17 @{ 1 = (New-Tk17 1 'verb' 'RESOLVE' 'SUBMITTED') }
[void](Set-HeadPlcLinkLine $hVd 'RES id=1 st=DROPPED why=stop' 0.0)
Check (([string]$hVd.tickets['1'].state -ceq 'DROPPED') -and (@($hVd.journal).Count -eq 0)) '(17) a verb the sidecar dropped for a stop ends DROPPED and queues no row (DROPPED is not written)'

# The new words of the UNRESOLVED line and of the ST line are kept whole, and an ST line with suspect= is still an ST line.
$hU = New-HeadLinkState
Check-Eq (Set-HeadPlcLinkLine $hU 'UNRESOLVED seq=7 op=MOVE_ABS id=none state=consumed outcome=unknown ack=ACCEPTED axes=3' 12.0) 'UNRESOLVED' '(17) the UNRESOLVED line of a lost SEQ is read'
Check (([string]$hU.unresolved.fields['seq'] -ceq '7') -and ([string]$hU.unresolved.fields['id'] -ceq 'none') -and ([string]$hU.unresolved.fields['state'] -ceq 'consumed') -and ([string]$hU.unresolved.fields['ack'] -ceq 'ACCEPTED') -and ([string]$hU.unresolved.fields['axes'] -ceq '3')) '(17) its words (seq, id=none, state=consumed, ack, axes) are kept on the link state'
Check-Eq (Set-HeadPlcLinkLine $hU 'UNRESOLVED seq=none' 13.0) 'UNRESOLVED' '(17) UNRESOLVED seq=none is read'
Check (([string]$hU.unresolved.fields['seq'] -ceq 'none') -and ($hU.unresolved.atMs -eq 13.0)) '(17) and it replaces the last: seq=none says that nothing is held'
$st17 = 'ST age_ms=0 epoch=1 boot=1 fault=0 fcode=0 state=IDLE cause=NONE link=up contract=ok ack_seq=0 hb_age=0 wdog=0 busy=0 valve_cmd=0 valve_state=0 valve_policy=0 done_seq=0 done=0 aborted=0 cv=0 z=0:0:0:0:0:0:0:0 r=0:0:0:0:0:0:0:0 suspect=5'
Check-Eq (Set-HeadPlcLinkLine $hU $st17 20.0) 'ST' '(17) an ST line that ends with suspect=<mask> is an ST line'
Check (([string]$hU.st.fields['suspect'] -ceq '5') -and ([long]$hU.malformed -eq 0) -and (-not (Test-HeadPlcStStale $hU 20.0))) '(17) its suspect word is kept, the line is not counted malformed and the status is fresh'
Check-Eq (Set-HeadPlcLinkLine $hU ($st17.Replace(' suspect=5', '')) 21.0) 'ST' '(17) an ST line without suspect= is read as before'

# Nothing in webui-server.ps1 calls the verb sender or the builders; in headplc.ps1 only Invoke-HeadPlcArm (step S11c) calls the sender.
$callNames17 = @('Submit-HeadPlcVerb', 'Get-HeadPlcResolveLine', 'Get-HeadPlcAckRestartLine', 'Get-HeadPlcSuspectLine', 'Get-HeadPlcVerbLine')
$outsideCalls17 = @()
foreach ($cn in $callNames17) {
    foreach ($c in @(Get-CommandsNamed $srv $cn)) { $outsideCalls17 += ($cn + ' in webui-server.ps1') }
}
Check ($outsideCalls17.Count -eq 0) ('(17) webui-server.ps1 calls none of the verb sender and builders: no route, tick or dialog sends a verb yet' + $(if ($outsideCalls17.Count -gt 0) { ' (' + ($outsideCalls17 -join ', ') + ')' } else { '' }))
$hpCallers17 = @()
foreach ($c in @(Get-CommandsNamed $hp 'Submit-HeadPlcVerb')) { $hpCallers17 += (Get-EnclosingFnName $c) }
# Step S11c: the arm sequence is the one caller, twice (RESOLVE and ACKRESTART, on the Reset route only; test_head_plc_arm.ps1 runs both).
$hpCallersOther17 = @($hpCallers17 | Where-Object { $_ -cne 'Invoke-HeadPlcArm' })
Check (($hpCallers17.Count -eq 2) -and ($hpCallersOther17.Count -eq 0)) ('(17) the only callers of Submit-HeadPlcVerb in headplc.ps1 are the two calls in Invoke-HeadPlcArm (found: ' + ($hpCallers17 -join ', ') + ')')
$sendCallers17 = @()
foreach ($c in @(Get-CommandsNamed $hp 'Send-HeadLinkLine')) { $sendCallers17 += (Get-EnclosingFnName $c) }
Check ((@($sendCallers17 | Where-Object { $_ -ceq 'Submit-HeadPlcVerb' }).Count -eq 1)) '(17) Submit-HeadPlcVerb writes through Send-HeadLinkLine once, the same non-blocking send as every other HL1 line'

"checks: $($script:total), failures: $($script:fails)"
if ($script:fails -gt 0) { exit 1 }
exit 0
