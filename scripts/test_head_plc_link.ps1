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
#       after the tick; the lease line is built and sent only in Invoke-HeadLinkPass, and the HELLO only in Start-HeadLinkSidecar;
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
    $s | Add-Member -MemberType ScriptMethod -Name Poll -Value { param($timeout, $selectMode) return [bool]$this.writable }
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

$leaseCalls = @(Get-CommandsNamed $srv 'Get-HeadLinkLeaseLine')
Check (($leaseCalls.Count -eq 1) -and ((Get-EnclosingFnName $leaseCalls[0]) -ceq 'Invoke-HeadLinkPass')) ('(1) the lease line is built once, in Invoke-HeadLinkPass (found ' + $leaseCalls.Count + ')')
$helloCalls = @(Get-CommandsNamed $srv 'Get-HeadLinkHelloLine')
Check (($helloCalls.Count -eq 1) -and ((Get-EnclosingFnName $helloCalls[0]) -ceq 'Start-HeadLinkSidecar')) ('(1) the HELLO line is built once, in Start-HeadLinkSidecar (found ' + $helloCalls.Count + ')')
$sendOk = $true
foreach ($c in @(Get-CommandsNamed $srv 'Send-HeadLinkLine')) {
    $f = Get-EnclosingFnName $c
    if (($f -cne 'Start-HeadLinkSidecar') -and ($f -cne 'Invoke-HeadLinkPass')) { $sendOk = $false }
}
Check $sendOk '(1) the server sends on the HL1 link only from Start-HeadLinkSidecar (the HELLO) and Invoke-HeadLinkPass (the leases)'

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
Check-Eq (Get-HeadLinkArguments 'C:\SMT-Studio' 4242 '192.168.3.10' 502 'plc-bench') '-I C:\SMT-Studio\head_link_service.py --parent-pid 4242 --host 192.168.3.10 --port 502 --mode plc-bench' 'arguments: the server form, with the path written with a backslash'
Check-Eq (Get-HeadLinkArguments 'C:\SMT-Studio\' 4242 '192.168.3.10' 502 'plc-bench') '-I C:\SMT-Studio\head_link_service.py --parent-pid 4242 --host 192.168.3.10 --port 502 --mode plc-bench' 'arguments: a root with a trailing backslash gives the same path'
Check-Eq (Get-HeadLinkArguments 'C:\SMT Studio' 4242 '192.168.3.10' 502 'plc-sim') '-I "C:\SMT Studio\head_link_service.py" --parent-pid 4242 --host 192.168.3.10 --port 502 --mode plc-sim' 'arguments: a root with a space is quoted'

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
Check-Eq (Get-HeadLinkLeaseLine 7 1 $false 3 0) 'LEASE n=7 tid=1 resetwin=0 stopgen=3 armgen=0' 'LEASE: resetwin 0 in step S7b'
Check-Eq (Get-HeadLinkLeaseLine 8 1 $true 3 0) 'LEASE n=8 tid=1 resetwin=1 stopgen=3 armgen=0' 'LEASE: resetwin 1 when the window is open'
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
Invoke-HeadLinkPass
$script:fakeNowMs = 100.0
Invoke-HeadLinkPass
$script:fakeNowMs = 250.0
Invoke-HeadLinkPass
$tidNow = [int][System.Threading.Thread]::CurrentThread.ManagedThreadId
Check (($hlA.sock.log.Count -eq 2) -and ($hlA.sock.log[0] -ceq ('LEASE n=1 tid=' + $tidNow + ' resetwin=0 stopgen=0 armgen=0' + "`n")) -and ($hlA.sock.log[1] -ceq ('LEASE n=2 tid=' + $tidNow + ' resetwin=0 stopgen=0 armgen=0' + "`n"))) ('(9) a running sidecar gets a lease when one is due, at 0 and 250 ms, and not at 100 ms (lines ' + $hlA.sock.log.Count + ')')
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
Invoke-HeadLinkPass
Check (($hlD.sup.status -ceq 'waiting') -and ([string]$hlD.sup.why).StartsWith('the lease was not sent to the head PLC sidecar')) '(9) a lease that cannot be sent is HL1 loss'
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

"checks: $($script:total), failures: $($script:fails)"
if ($script:fails -gt 0) { exit 1 }
exit 0
