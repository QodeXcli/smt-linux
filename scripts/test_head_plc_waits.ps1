# Offline test of the head PLC waits (docs/HEAD-BACKEND.md sections 2.4, 2.8, 7.1 and 7.2; step S8b). It loads the real functions by
# their syntax trees: headplc.ps1 whole, and from webui-server.ps1 Test-StopRequested, Wait-HeadPlcTicket and Enter-HeadPlcSafeState. The
# clock is virtual: Get-MonoMs and Start-Sleep are stubs, and the stub Start-Sleep advances the virtual time. The socket is a stub that
# reads what the test queues and records each LEASE line it is given. Nothing is started and nothing is sent to any address.
#
#   pwsh -NoProfile -File scripts/test_head_plc_waits.ps1                                       (CI)
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_head_plc_waits.ps1     (the machine PC, 5.1)
#
# This is the stub-based version of the wait test that docs/HEAD-BACKEND.md section 9.3 names. It is NOT run against mock_plc_serve:
# that needs an armed PLC and the sidecar's beat, which step S8b writes but which has no Windows run yet. What it proves is the lease
# and cause logic of the server's waits, with the stubs the brief allows. It does not prove a PLC's watchdog (residual 11 of
# docs/HEAD-BACKEND.md), and the stub socket is not a TCP connection.
#
# Cases.
#   (1) Source: the four functions are each defined once; Test-StopRequested reaches Enter-HeadPlcSafeState and not a variable-cause
#       Enter-SafeState; Wait-HeadPlcTicket has a bound parameter and checks it on every pass.
#   (2) The bounded route wait: a ticket that never reaches its state ends at the bound and is not reported as stopped; a ticket that is
#       reached ends at once; a STOP that Test-StopRequested takes ends the wait as stopped.
#   (3) The head-PLC causes, through Test-StopRequested while the machine is armed: a latched PLC is head_plc_watchdog; no status is
#       head_plc_link_lost; a LINK st=down is head_plc_link_lost; a fault is head_plc_fault; a boot change after the baseline is
#       head_plc_fault; an epoch change after the baseline is head_plc_watchdog. Each enters the safe state once, with its cause and text.
#   (4) Not armed, nothing is entered: a latched PLC while the machine is not armed is not a stop.
#   (5) The lease cadence on the virtual clock: a 30 s wait that serves the stop on each 10 ms pass, with a fresh status every 100 ms,
#       keeps every gap between LEASE lines under 500 ms, and the wait ends healthy. A 30 s wait that does not serve the stop leaves a gap
#       longer than the 1500 ms lease timeout: that is the residual of docs/SAFETY-RESIDUALS.md (2026-11-03, step S8b), stated as a
#       measured fact and not as a pass.
#
# Standing residuals, restated (not softened). Not a safety function. The E-stop is single-channel and needs a person; there is no
# external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is
# undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven; a stop must reach three controllers over
# three links, and only the E-stop is known to reach all three (residual 8 of docs/HEAD-BACKEND.md, still open). The lease, the staleness
# rule and the causes are host-side rules that the PLC does not see; a watchdog trip on the PLC is the designed stop when the beat stops,
# and that is unproven until G6 (residual 11).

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
function Get-TopFn($tree, [string]$name) {
    return @($tree.EndBlock.Statements | Where-Object { ($_ -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($_.Name -ceq $name) })
}
function Get-FnText($tree, [string]$name) {
    $hits = @(Get-TopFn $tree $name)
    if ($hits.Count -ne 1) { return '' }
    return [string]$hits[0].Extent.Text
}
function Get-CommandsNamed($tree, [string]$name) {
    return @($tree.FindAll({ param($n) ($n -is [System.Management.Automation.Language.CommandAst]) -and ([string]$n.GetCommandName() -ceq $name) }, $true))
}

# ---- load: headplc.ps1 whole, and the server's four functions ----
$srv = Read-Tree $Server
$hp = Read-Tree $Headplc
Check (($srv.Errors -eq 0) -and ($hp.Errors -eq 0)) '(1) both files parse with no error'
. $Headplc
$loadFns = @()
$s1Ok = $true
foreach ($nm in @('Test-StopRequested', 'Wait-HeadPlcTicket', 'Enter-HeadPlcSafeState')) {
    $hits = @(Get-TopFn $srv.Tree $nm)
    if ($hits.Count -ne 1) { $s1Ok = $false }
    $loadFns += $hits
}
Check $s1Ok '(1) the server functions are top-level and each is defined once'
. ([scriptblock]::Create((@($loadFns | ForEach-Object { $_.Extent.Text })) -join "`n`n"))

$tsrNode = @(Get-TopFn $srv.Tree 'Test-StopRequested')[0]
$tsrText = [string]$tsrNode.Extent.Text
Check (($tsrText.Contains('Enter-HeadPlcSafeState $hpCause')) -and ((@(Get-CommandsNamed $tsrNode 'Enter-SafeState')).Count -eq 0)) '(1) Test-StopRequested enters the safe state through Enter-HeadPlcSafeState, not through a variable-cause Enter-SafeState'
$wtText = Get-FnText $srv.Tree 'Wait-HeadPlcTicket'
Check (($wtText.Contains('[int]$boundMs = 1500')) -and ($wtText.Contains('ElapsedMilliseconds -ge $boundMs'))) '(1) Wait-HeadPlcTicket has a bound, and checks it on every pass'

# ---- the virtual clock, and the stubs the functions call ----
$script:vnow = 1000.0
function Get-MonoMs { return [double]$script:vnow }
# A function named Start-Sleep takes precedence over the cmdlet in this script: each sleep advances the virtual time at once.
function Start-Sleep {
    param([int]$Milliseconds = 0, [int]$Seconds = 0)
    $script:vnow = [double]$script:vnow + [double]$Milliseconds + 1000.0 * [double]$Seconds
}
$script:leaseTimes = New-Object System.Collections.ArrayList
function Send-HeadLinkLine($sock, [string]$line) {
    if ($line.StartsWith('LEASE')) { [void]$script:leaseTimes.Add([double]$script:vnow) }
    return 'sent'
}
function Invoke-SentinelStopIfRequested { return $false }
function Take-OneCompletedRequest { return }
function Note-MainAlive { return }
function Write-TickFault($err, [string]$where) { }
$script:readyRest = $null
$script:safeCount = 0
$script:safeReason = ''
$script:safeCause = ''
function Enter-SafeState([string]$reason, [string]$cause = 'other') {
    $script:safeCount = [int]$script:safeCount + 1
    $script:safeReason = $reason
    $script:safeCause = $cause
}
$script:ticketState = 'QUEUED'
$script:ticketReached = $false
function Get-HeadPlcTicketState([long]$id) { return [string]$script:ticketState }
function Test-HeadPlcTicketReached([long]$id, [string]$untilState) { return [bool]$script:ticketReached }

# A socket that reads what the test queues in `pending`. Poll reports it readable only when the test closes it.
function New-LinkSock {
    $s = [pscustomobject]@{ pending = ''; closed = $false; writable = $true; sends = 0 }
    $s | Add-Member -MemberType ScriptProperty -Name Available -Value { [int]([System.Text.Encoding]::ASCII.GetByteCount([string]$this.pending)) }
    $s | Add-Member -MemberType ScriptMethod -Name Poll -Value {
        param($timeout, $selectMode)
        if ([string]$selectMode -ceq 'SelectRead') { return [bool]$this.closed }
        return [bool]$this.writable
    }
    $s | Add-Member -MemberType ScriptMethod -Name Receive -Value {
        param($buf)
        $bytes = [System.Text.Encoding]::ASCII.GetBytes([string]$this.pending)
        $n = [Math]::Min($bytes.Length, $buf.Length)
        [Array]::Copy($bytes, $buf, $n)
        $this.pending = ''
        return [int]$n
    }
    return $s
}
function New-TestLink([string]$mode) {
    return @{ sock = (New-LinkSock); tickets = @{}; inbuf = ''; st = $null; linkUp = $true; linkWhy = ''; contractBad = $false;
        lost = $false; malformed = [long]0; stopGen = [long]0; leaseN = [long]0; lastLeaseMs = [double]-1.0; mainTid = [int][Threading.Thread]::CurrentThread.ManagedThreadId;
        stepBusy = $false; wasArmed = $false; epochBase = [long]0; bootBase = [long]0 }
}
$script:headBackend = 'plc-sim'
$script:HeadLinkLeaseMs = 250
$script:stopServedCause = ''
$script:machineState = @{ armed = $true }
$script:headLink = New-TestLink 'plc-sim'

# An ST line as the sidecar writes it, with the fields Get-HeadPlcStepCause reads.
function St([string]$state, [int]$epoch = 3, [int]$boot = 1, [int]$fault = 0, [string]$cause = 'NONE') {
    return ("ST age_ms=0 epoch=" + $epoch + " boot=" + $boot + " fault=" + $fault + " fcode=0 state=" + $state + " cause=" + $cause +
            " link=up contract=ok ack_seq=0 hb_age=0 wdog=0 busy=0 valve_cmd=0 valve_state=0 valve_policy=0`n")
}
function Reset-Armed([bool]$armed) {
    $script:safeCount = 0
    $script:safeReason = ''
    $script:safeCause = ''
    $script:stopServedCause = ''
    $script:headLink = New-TestLink 'plc-sim'
    $script:machineState = @{ armed = $armed }
}

# ============ (2) the bounded route wait ============
Reset-Armed $false
$script:vnow = 1000.0
$script:ticketState = 'QUEUED'
$script:ticketReached = $false
# The bound of a route wait is measured with a stopwatch, which is real time, so the check is that the wait returns within a few seconds.
$swBound = [System.Diagnostics.Stopwatch]::StartNew()
$r2a = Wait-HeadPlcTicket 7 'DONE' 200
Check (($r2a.stopped -eq $false) -and ($r2a.state -ceq 'QUEUED')) '(2) a ticket that never reaches its state ends at the bound: not stopped, and the last state is given'
Check ($swBound.ElapsedMilliseconds -lt 5000) ('(2) the bound ends the wait (' + $swBound.ElapsedMilliseconds + ' ms real)')
$script:ticketReached = $true
$script:ticketState = 'DONE'
$r2b = Wait-HeadPlcTicket 7 'DONE' 200
Check (($r2b.stopped -eq $false) -and ($r2b.state -ceq 'DONE')) '(2) a ticket that is reached ends the wait at once, not stopped'
$script:ticketReached = $false
Reset-Armed $true
$script:headLink.sock.pending = (St 'STOP_LATCHED')
$r2c = Wait-HeadPlcTicket 7 'DONE' 200
Check (($r2c.stopped -eq $true) -and ($script:safeCount -eq 1) -and ($script:safeCause -ceq 'head_plc_watchdog')) '(2) a latched PLC while armed ends the bounded wait as a stop, entered once with its cause'

# ============ (3) the head-PLC causes through Test-StopRequested while armed ============
# Each case: the machine is armed, the link is up, and the first pass reads a baseline (epoch and boot) before the change under test.
Reset-Armed $true
$script:headLink.sock.pending = (St 'ARMED')
Check (-not (Test-StopRequested)) '(3) armed and healthy: the first fresh status is the baseline, and the wait is not stopped'
Check ($script:safeCount -eq 0) '(3) and the safe state is not entered'
$script:headLink.sock.pending = (St 'ARMED')
Check (-not (Test-StopRequested)) '(3) a fresh healthy status while armed does not stop the wait'
$script:headLink.sock.pending = (St 'STOP_LATCHED')
$r3a = Test-StopRequested
Check ($r3a -and ($script:safeCount -eq 1) -and ($script:safeCause -ceq 'head_plc_watchdog') -and
       ($script:safeReason -ceq 'Stopped: the head PLC watchdog tripped while the machine was armed.') -and ($script:stopServedCause -ceq 'head_plc_watchdog')) '(3) a latched PLC while armed: head_plc_watchdog, entered once, with its text, and the cause recorded'

Reset-Armed $true
$r3b = Test-StopRequested
Check ($r3b -and ($script:safeCause -ceq 'head_plc_link_lost') -and ($script:safeReason -ceq 'Stopped: the head PLC link was lost while the machine was armed.')) '(3) armed with no status at all: head_plc_link_lost'

Reset-Armed $true
$script:headLink.sock.pending = (St 'ARMED')
[void](Test-StopRequested)
$script:headLink.sock.pending = ("LINK st=down`n")
$r3c = Test-StopRequested
Check ($r3c -and ($script:safeCause -ceq 'head_plc_link_lost')) '(3) a LINK st=down from the sidecar while armed: head_plc_link_lost'

Reset-Armed $true
$script:headLink.sock.pending = (St 'ARMED' -fault 0)
[void](Test-StopRequested)
$script:headLink.sock.pending = (St 'FAULT' -fault 7)
$r3d = Test-StopRequested
Check ($r3d -and ($script:safeCause -ceq 'head_plc_fault') -and ($script:safeReason -ceq 'Stopped: the head PLC reported a fault while the machine was armed.')) '(3) a fault word while armed: head_plc_fault'

Reset-Armed $true
$script:headLink.sock.pending = (St 'ARMED' -boot 1)
[void](Test-StopRequested)
$script:headLink.sock.pending = (St 'ARMED' -boot 2)
$r3e = Test-StopRequested
Check ($r3e -and ($script:safeCause -ceq 'head_plc_fault')) '(3) a boot change after the baseline while armed: head_plc_fault'

Reset-Armed $true
$script:headLink.sock.pending = (St 'ARMED' -epoch 3)
[void](Test-StopRequested)
$script:headLink.sock.pending = (St 'ARMED' -epoch 4)
$r3f = Test-StopRequested
Check ($r3f -and ($script:safeCause -ceq 'head_plc_watchdog')) '(3) an epoch change after the baseline while armed: head_plc_watchdog'

Reset-Armed $true
$script:headLink.sock.pending = (St 'ARMED' -epoch 3)
[void](Test-StopRequested)
$script:vnow = $script:vnow + 400.0
$r3g = Test-StopRequested
Check ($r3g -and ($script:safeCause -ceq 'head_plc_link_lost')) '(3) a status more than 300 ms old while armed: head_plc_link_lost (stale, not zero)'

# ============ (4) not armed: a latched PLC is not a stop ============
Reset-Armed $false
$script:headLink.sock.pending = (St 'STOP_LATCHED')
$r4 = Test-StopRequested
Check ((-not $r4) -and ($script:safeCount -eq 0)) '(4) not armed, a latched PLC enters nothing and does not stop the wait'

# ============ (5) the lease cadence on the virtual clock ============
# The stop-serving wait: Test-StopRequested on each 10 ms pass, with a fresh status every 100 ms, as the sidecar sends it.
Reset-Armed $true
$script:leaseTimes.Clear()
$script:headLink.lastLeaseMs = [double]-1.0
$t0 = [double]$script:vnow
$script:headLink.sock.pending = (St 'ARMED')
$lastSt = $t0
$stoppedDuring = $false
while ((([double]$script:vnow) - $t0) -lt 30000.0) {
    if ((([double]$script:vnow) - $lastSt) -ge 100.0) {
        $script:headLink.sock.pending = (St 'ARMED')
        $lastSt = [double]$script:vnow
    }
    if (Test-StopRequested) { $stoppedDuring = $true; break }
    Start-Sleep -Milliseconds 10
}
$gapMax = 0.0
for ($i = 1; $i -lt $script:leaseTimes.Count; $i++) {
    $g = [double]$script:leaseTimes[$i] - [double]$script:leaseTimes[$i - 1]
    if ($g -gt $gapMax) { $gapMax = $g }
}
Check ((-not $stoppedDuring) -and ($script:leaseTimes.Count -ge 100)) ('(5) a 30 s stop-serving wait ends healthy, with leases sent (' + $script:leaseTimes.Count + ')')
Check ($gapMax -lt 500.0) ('(5) every gap between LEASE lines under a stop-serving wait is under 500 ms (largest ' + [math]::Round($gapMax, 1) + ' ms; lease timeout 1500 ms)')

# The same 30 s, but no pass serves the stop: the gap is longer than the lease timeout. This is the residual, and the test states it.
Reset-Armed $true
$script:leaseTimes.Clear()
$script:headLink.lastLeaseMs = [double]-1.0
[void](Step-HeadPlcLink $true)
$t1 = [double]$script:vnow
while ((([double]$script:vnow) - $t1) -lt 30000.0) { Start-Sleep -Milliseconds 10 }
[void](Step-HeadPlcLink $true)
$gapSilent = 0.0
for ($i = 1; $i -lt $script:leaseTimes.Count; $i++) {
    $g = [double]$script:leaseTimes[$i] - [double]$script:leaseTimes[$i - 1]
    if ($g -gt $gapSilent) { $gapSilent = $g }
}
Check ($gapSilent -gt 1500.0) ('(5) a 30 s wait that does not serve the stop leaves a gap over the 1500 ms lease timeout (largest ' + [math]::Round($gapSilent, 1) + ' ms): residual, not a pass')

"checks: $($script:total), failures: $($script:fails)"
if ($script:fails -gt 0) { exit 1 }
exit 0
