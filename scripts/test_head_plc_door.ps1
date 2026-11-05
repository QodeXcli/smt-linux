# Offline test of the second stop door under the head backend (docs/HEAD-BACKEND.md section 9.3, step S3b).
#
# The door's functions are taken from webui-server.ps1 by its syntax tree and nothing else: Send-Head-Udp and Send-Gantry-Udp
# (the two board senders, so the head guard is what runs), and the four functions of the door's worker (Send-SentinelFrame,
# Add-SentinelFrame, Add-SentinelNotApplicable and Invoke-SentinelDoor). They are dot-sourced here and run in this process, against
# two loopback UDP sockets on ports this test opens. Nothing reaches an address other than 127.0.0.1, and no ZMC, PLC, runspace or
# listener is started. It moves nothing, and it sends nothing to any machine.
#
# The one wait in it is a bounded receive: after the door returns, each board socket is read until a receive times out. That
# timeout is what shows that no datagram arrived, and it is the only delay in the test. No sleep is used.
#
#   pwsh -NoProfile -File scripts/test_head_plc_door.ps1                                  (CI)
#   %WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_head_plc_door.ps1
#
# Cases. Under plc-sim, under plc-bench (combined review fix, report item g1-7: the door is gated on both, and only plc-sim was run), and under refused
# (any backend other than vendor-udp): the head board receives no datagram; the gantry board
# receives the feeder cancels, then 101n, 102n and 106r, in that order; the door's frame count (the one the 202 answer reports) counts
# the gantry frames and not the head frames; and the head is recorded once, as a not_applicable entry with no ok value, never as a
# frame that was sent or not sent. The control under vendor-udp, with the same queue and one open blow pair, receives 106r and then the
# blow close 0014q on the head board, and counts all seven frames, so the receiver is shown to see what the door sends.
# The static part checks that Invoke-SoftwareStop files the not_applicable entry under frames_not_applicable, and in neither
# frames_sent nor frames_not_sent.
#
# Step S6 (docs/HEAD-BACKEND.md section 6.2): the door fires the head PLC stop leg before $s.lock is taken, through the type's name in
# $s.headPlcStopType and -as [type], and the runspace compiles nothing. Here no leg is compiled, so under plc-sim the fire is NOT_SENT with
# its reason, the head is still not a frame of the record, and the 202 legs line says the head PLC leg did not send. The fire is kept in
# the record as head_plc, never in its frames. Under vendor-udp the door makes no fire at all.
#
# Mutant (report item g1-7): Invoke-SentinelDoor's text with plc-bench dropped from its gate is run under plc-bench, and the plc-bench fire cases must fail (the door
# would make no head PLC fire; its frames cases are not what the gate decides); the unmutated text is restored and passes again.
#
# NOT covered here, by design: a compiled stop leg reached through the door (test_head_plc_stop_core.ps1 and the step S5 test cover it),
# the nudge datagram that precedes the STOP_REQ bytes (the nudge port is set by step S7), and the console text. Under a PLC backend that
# text is now built from the legs (step S6); the S3b open item about "106r head" is recorded in docs/SAFETY-RESIDUALS.md and is not closed by this file.
#
# WARNING: this is not a safety function, and it proves what this server does with the frames it is given, not what a machine does
# with them. The standing residuals are unchanged: the E-stop is single-channel and needs a person, and it is the only stop known to
# reach all three controllers; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a
# travel limit; racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing; and under a PLC backend the head leg of a
# software stop reaches no device (pending decision 16), so its entry is recorded as not applicable, never as sent.

param([string]$Server = '')
$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrEmpty($Server)) { $Server = Join-Path $Root 'webui-server.ps1' }

$script:total = 0
$script:fails = 0
function Check([bool]$ok, [string]$name, [string]$detail = '') {
    $script:total = $script:total + 1
    if ($ok) { 'PASS ' + $name } else { $script:fails = $script:fails + 1; 'FAIL ' + $name + $(if ($detail -ne '') { ' (' + $detail + ')' } else { '' }) }
}
function Get-AssignRoot($a) {
    $l = $a.Left
    if ($l -is [System.Management.Automation.Language.MemberExpressionAst]) { $l = $l.Expression }
    if ($l -is [System.Management.Automation.Language.VariableExpressionAst]) { return ($l.VariablePath.UserPath -replace '^script:', '') }
    return ''
}

# ---- the server's functions that the door needs, from its syntax tree ----
$parseTokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Server, [ref]$parseTokens, [ref]$parseErrors)
$parseErrCount = 0
if ($null -ne $parseErrors) { $parseErrCount = @($parseErrors).Count }
$top = @($ast.EndBlock.Statements)
$senderFns = @($top | Where-Object { ($_ -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and (@('Send-Head-Udp', 'Send-Gantry-Udp') -ccontains $_.Name) })
$workerStmt = @($top | Where-Object { ($_ -is [System.Management.Automation.Language.AssignmentStatementAst]) -and ((Get-AssignRoot $_) -ceq 'stopSentinelWorker') })
$doorNames = @('Send-SentinelFrame', 'Add-SentinelFrame', 'Add-SentinelNotApplicable', 'Invoke-SentinelDoor', 'Get-SentinelLegsText')
$doorFns = @()
if ($workerStmt.Count -eq 1) {
    $doorFns = @($workerStmt[0].FindAll({ param($n) ($n -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($doorNames -ccontains $n.Name) }, $true))
}
$found = @($doorFns | ForEach-Object { $_.Name })
$structOk = ($parseErrCount -eq 0) -and ($senderFns.Count -eq 2) -and ($workerStmt.Count -eq 1) -and ($doorFns.Count -eq 5)
Check $structOk ('webui-server.ps1 parses, and has the two board senders and the five functions of the second stop door (found senders ' + $senderFns.Count + ', door ' + ($found -join ', ') + ', parse errors ' + $parseErrCount + ')')
if (-not $structOk) {
    "$($script:total - $script:fails) of $($script:total) checks passed, $($script:fails) failed"
    'failures: ' + $script:fails
    exit 1
}
. ([scriptblock]::Create((@($senderFns | ForEach-Object { $_.Extent.Text })) -join "`n`n"))
. ([scriptblock]::Create((@($doorFns | ForEach-Object { $_.Extent.Text })) -join "`n`n"))

# ---- the boards: loopback sockets on ports this test opens, and the server's own state the door reads ----
$HeadIp = '127.0.0.1'
$GantryIp = '127.0.0.1'
$loopback = [System.Net.IPAddress]::Parse('127.0.0.1')
$headBoard = New-Object System.Net.Sockets.UdpClient -ArgumentList (New-Object System.Net.IPEndPoint -ArgumentList $loopback, 0)
$gantryBoard = New-Object System.Net.Sockets.UdpClient -ArgumentList (New-Object System.Net.IPEndPoint -ArgumentList $loopback, 0)
$headEp = [System.Net.IPEndPoint]$headBoard.Client.LocalEndPoint
$gantryEp = [System.Net.IPEndPoint]$gantryBoard.Client.LocalEndPoint
$script:headPort = [int]$headEp.Port
$script:feederSync = @{
    queue = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    halt = $false
    gantryPort = [int]$gantryEp.Port
}
$script:s = @{
    clock = [System.Diagnostics.Stopwatch]::StartNew()
    lock = (New-Object System.Object)
    requested = [long]0
    at = 0.0
    source = ''
    pending = $null
    halt = $false
    blowOpen = [hashtable]::Synchronized(@{})
}
$script:doorFrameCount = 0
$script:doorNotSentCount = 0
$script:headUdp = $null
$script:gantryUdp = $null
$script:headUdpError = ''
$script:gantryUdpError = ''

# Reads every datagram that arrives on a board socket. Each read waits at most 300 ms; the first timeout ends the read. Loopback
# delivery is in the socket's queue before the door returns, so a timeout means nothing more is coming.
function Read-DoorDatagrams($cli) {
    $got = New-Object System.Collections.ArrayList
    $cli.Client.ReceiveTimeout = 300
    $more = $true
    while ($more) {
        $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
        try {
            $buf = $cli.Receive([ref]$ep)
            [void]$got.Add([System.Text.Encoding]::ASCII.GetString($buf))
        } catch {
            $more = $false
        }
    }
    return @($got)
}
# Discards whatever is already queued on a board socket, without waiting.
function Clear-DoorDatagrams($cli) {
    while ($cli.Available -gt 0) {
        $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
        [void]$cli.Receive([ref]$ep)
    }
}

# One run of the door under a backend: one queued feeder per entry of $feeders, one open blow pair per entry of $nozzles.
function Invoke-DoorCase([string]$backend, [string[]]$feeders, [int[]]$nozzles) {
    $script:headBackend = $backend
    $script:s.pending = $null
    $script:s.halt = $false
    $script:doorFrameCount = 0
    $script:doorNotSentCount = 0
    $script:feederSync.queue.Clear()
    foreach ($fd in $feeders) { [void]$script:feederSync.queue.Add(@{ feeder = [int]$fd }) }
    $script:s.blowOpen.Clear()
    foreach ($n in $nozzles) { $script:s.blowOpen[[string]$n] = $true }
    Clear-DoorDatagrams $headBoard
    Clear-DoorDatagrams $gantryBoard
    Invoke-SentinelDoor 'test'
    $heads = Read-DoorDatagrams $headBoard
    $gantries = Read-DoorDatagrams $gantryBoard
    return @{ rec = $script:s.pending; head = @($heads); gantry = @($gantries); frames = [int]$script:doorFrameCount; notSent = [int]$script:doorNotSentCount }
}

# The PLC case: the head board hears nothing, the gantry frames arrive in order, and the count and the record hold the head to one entry. The results are returned,
# so that the mutant below can run the same case and count the failures.
function Get-PlcDoorResults([string]$label, [string]$backend) {
    $res = New-Object System.Collections.ArrayList
    $c = Invoke-DoorCase $backend @('3', '7') @(2)
    $recFrames = @($c.rec.frames)
    $naEntries = @($recFrames | Where-Object { $_.na -eq $true })
    $headFrameEntries = @($recFrames | Where-Object { (([string]$_.f).Contains(' head')) -and ($_.na -ne $true) })
    [void]$res.Add(@{ ok = ($c.head.Count -eq 0); name = ($label + ': the head board receives no datagram (found ' + $c.head.Count + ')') })
    [void]$res.Add(@{ ok = (($c.gantry -join ',') -ceq '013k,017k,101n,102n,106r'); name = ($label + ': the gantry board receives the feeder cancels, 101n, 102n and 106r, in that order (found ' + ($c.gantry -join ',') + ')') })
    [void]$res.Add(@{ ok = (($c.frames -eq 5) -and ($c.notSent -eq 0)); name = ($label + ': the frame count the 202 answer reports is the five gantry frames, none not sent (counted ' + $c.frames + ', not sent ' + $c.notSent + ')') })
    [void]$res.Add(@{ ok = (($naEntries.Count -eq 1) -and ($null -eq $naEntries[0].ok)); name = ($label + ': the head is one not_applicable entry with no ok value, so it is never recorded as sent or not sent (found ' + $naEntries.Count + ')') })
    [void]$res.Add(@{ ok = ($headFrameEntries.Count -eq 0); name = ($label + ': no head frame is recorded as an ordinary entry (found ' + $headFrameEntries.Count + ')') })
    return $res
}
function Test-PlcDoorCase([string]$label, [string]$backend) {
    foreach ($x in @(Get-PlcDoorResults $label $backend)) { Check ([bool]$x.ok) ([string]$x.name) }
}

Test-PlcDoorCase 'plc-sim' 'plc-sim'
Test-PlcDoorCase 'plc-bench' 'plc-bench'
Test-PlcDoorCase 'refused' 'refused'

# Step S6: the head fire under plc-sim and plc-bench. This runspace has no compiled leg, so the fire is NOT_SENT with its reason; the record holds it as
# head_plc, and the 202 legs line reads it.
function Get-DoorFireResults([string]$fm) {
    $res = New-Object System.Collections.ArrayList
    $simFire = Invoke-DoorCase $fm @('3', '7') @(2)
    $fireRec = $null
    try { $fireRec = $simFire.rec['head_plc'] } catch { }
    [void]$res.Add(@{ ok = (($null -ne $fireRec) -and ($fireRec['outcome'] -ceq 'NOT_SENT') -and ([string]$fireRec['why']).Contains('not loaded in this process')); name = ($fm + ' with no compiled leg: the door records a NOT_SENT head fire, with its reason, under head_plc') })
    [void]$res.Add(@{ ok = (@(@($simFire.rec.frames) | Where-Object { ([string]$_.f).Contains(' head') -and ($_.na -ne $true) }).Count -eq 0); name = ($fm + ': the head fire is not one of the record''s frames') })
    [void]$res.Add(@{ ok = ((Get-SentinelLegsText).StartsWith('legs: head PLC NOT SENT (the head PLC stop leg is not loaded in this process)')); name = ($fm + ': the 202 legs line names the head PLC leg as not sent, with its reason') })
    return $res
}
foreach ($fm in @('plc-sim', 'plc-bench')) {
    foreach ($x in @(Get-DoorFireResults $fm)) { Check ([bool]$x.ok) ([string]$x.name) }
}
$vendorFire = Invoke-DoorCase 'vendor-udp' @('3') @()
Check ($null -eq $script:doorHeadFire) 'vendor-udp: the door makes no head PLC fire (doorHeadFire is null)'
Check ($null -eq $vendorFire.rec['head_plc']) 'vendor-udp: the record holds no head_plc entry'

# The control: under vendor-udp the same queue and blow pair put two head frames on the head board, in order, and seven frames in all.
$v = Invoke-DoorCase 'vendor-udp' @('3', '7') @(2)
Check (($v.head -join ',') -ceq '106r,0014q') ('control, vendor-udp: the head board receives 106r, then the blow close 0014q (found ' + ($v.head -join ',') + ')')
Check (($v.gantry -join ',') -ceq '013k,017k,101n,102n,106r') 'control, vendor-udp: the gantry board receives the same five frames in the same order'
Check ($v.frames -eq 7) ('control, vendor-udp: the door counts all seven frames, the two head frames among them (counted ' + $v.frames + ')')
Check (@(@($v.rec.frames) | Where-Object { $_.na -eq $true }).Count -eq 0) 'control, vendor-udp: no not_applicable entry is recorded'

# ---- mutant (report item g1-7): plc-bench dropped from the door's gate ----
# The door's text with the plc-bench term removed treats plc-bench as a vendor head: the head board is sent 106r, no fire is made, and the plc-bench cases fail.
$doorOnly = @($doorFns | Where-Object { $_.Name -ceq 'Invoke-SentinelDoor' })
if ($doorOnly.Count -eq 1) {
    $doorOrig = [string]$doorOnly[0].Extent.Text
    $gateFrom = " -or ([string]`$script:headBackend -ceq 'plc-bench')"
    Check ($doorOrig.IndexOf($gateFrom) -ge 0) 'mutant: the door''s gate has the plc-bench term the mutant drops'
    if ($doorOrig.IndexOf($gateFrom) -ge 0) {
        $badBench = -1
        try {
            . ([scriptblock]::Create($doorOrig.Replace($gateFrom, '')))
            $badBench = @(Get-PlcDoorResults 'plc-bench (mutant)' 'plc-bench' | Where-Object { -not [bool]$_.ok }).Count
            $badFire = @(Get-DoorFireResults 'plc-bench' | Where-Object { -not [bool]$_.ok }).Count
        } finally {
            . ([scriptblock]::Create($doorOrig))
        }
        # Without the term, the door still files the head as not applicable (that branch tests for vendor-udp), so the frame cases hold; what is lost is the fire.
        Check (($badBench + $badFire) -ge 1) ('mutant: plc-bench dropped from the door''s gate fails ' + ($badBench + $badFire) + ' of the plc-bench door cases (' + $badBench + ' of the frame cases, ' + $badFire + ' of the fire cases)')
        Check ($badFire -ge 1) 'mutant: it is the head PLC fire that the plc-bench cases miss'
        $badAfter = @(Get-PlcDoorResults 'plc-bench (restored)' 'plc-bench' | Where-Object { -not [bool]$_.ok }).Count + @(Get-DoorFireResults 'plc-bench' | Where-Object { -not [bool]$_.ok }).Count
        Check ($badAfter -eq 0) 'the restored door passes the plc-bench cases again'
    }
}
else { Check $false 'the door function is found once, for the mutant' }

# ---- static, step S6: the fire comes before the lock; the worker resolves the type by name and compiles nothing ----
$doorFnText = ''
$doorFnOnly = @($doorFns | Where-Object { $_.Name -ceq 'Invoke-SentinelDoor' })
if ($doorFnOnly.Count -eq 1) { $doorFnText = $doorFnOnly[0].Extent.Text }
$iFire = $doorFnText.IndexOf('$legClass::Fire(' + "'door'" + ')')
$iLock = $doorFnText.IndexOf('[System.Threading.Monitor]::Enter($s.lock)')
Check (($iFire -gt 0) -and ($iLock -gt $iFire)) ('static: Invoke-SentinelDoor fires the head PLC leg before it takes $s.lock (positions ' + $iFire + ', ' + $iLock + ')')
$workerText = ''
if ($workerStmt.Count -eq 1) { $workerText = $workerStmt[0].Extent.Text }
Check ($workerText.Contains('$s.headPlcStopType') -and $workerText.Contains('-as [type]')) 'static: the door worker resolves the leg by stopSync.headPlcStopType with -as [type]'
Check ((-not $workerText.Contains('Add-Type')) -and (-not $workerText.Contains('HeadPlcStopLeg'))) 'static: the door worker has no Add-Type and names no leg type'
# The nudge goes before the STOP_REQ bytes inside the fire the door calls. The nudge port is set by step S7, so this is textual only.
$hpText = [System.IO.File]::ReadAllText((Join-Path $Root 'headplc.ps1'))
$iNudge = $hpText.IndexOf('SendNudge(who, rec.Seq);')
$iWriteBytes = $hpText.IndexOf('if (SendLocked(rec.Frame))')
Check (($iNudge -gt 0) -and ($iWriteBytes -gt $iNudge)) ('static: the leg sends its nudge before the STOP_REQ bytes, in the fire the door calls (positions ' + $iNudge + ', ' + $iWriteBytes + ')')

# ---- static: Invoke-SoftwareStop files a not_applicable entry apart from the sent and not-sent lists ----
$sw = @($top | Where-Object { ($_ -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($_.Name -ceq 'Invoke-SoftwareStop') })
$swText = ''
if ($sw.Count -eq 1) { $swText = $sw[0].Extent.Text }
$iNa = $swText.IndexOf('if ($fr.na -eq $true) { $notApplicable += [string]$fr.f; continue }')
$iNotSent = $swText.IndexOf('$notSent += [string]$fr.f')
$iSent = $swText.IndexOf('$frames += [string]$fr.f')
Check (($iNa -gt 0) -and ($iNa -lt $iNotSent) -and ($iNa -lt $iSent)) ('static: Invoke-SoftwareStop skips a not_applicable entry before it reaches the sent or the not-sent list (positions ' + $iNa + ', ' + $iSent + ', ' + $iNotSent + ')')
Check ($swText.Contains('$journalData.frames_not_applicable = $notApplicable')) 'static: Invoke-SoftwareStop writes the entries as frames_not_applicable'

foreach ($cl in @($headBoard, $gantryBoard)) { try { $cl.Close() } catch { } }
foreach ($sk in @($script:headUdp, $script:gantryUdp)) { if ($null -ne $sk) { try { $sk.Close() } catch { } } }

"$($script:total - $script:fails) of $($script:total) checks passed, $($script:fails) failed"
'failures: ' + $script:fails
exit ([int]($script:fails -ne 0))
