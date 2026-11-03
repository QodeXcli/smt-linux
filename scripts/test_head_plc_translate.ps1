# Step S3 (docs/HEAD-BACKEND.md sections 3.1 and 9.3): the Send-Head-Udp guard. Under any backend other than vendor-udp no UDP
# head frame leaves this PC. The guard returns false before a socket is made, and nothing translates a frame in its place:
# the head PLC's translator is steps S5 and S6, not this step. This test takes the text of Send-Head-Udp from webui-server.ps1
# by its syntax tree and nothing else, defines that text here, and calls it under each non-vendor backend with a loopback
# listener on the port the function would use.
#
# It never calls Send-Head-Udp under vendor-udp. Under vendor-udp the function sends to the real head board, so this test reads
# the vendor path's text and does not run it. test_vendor_udp_golden.ps1 is the test that replays the vendor path.
#
# What it checks:
#   (1) Send-Head-Udp is defined once in webui-server.ps1. Its first statement is the backend guard, and the try block that
#       makes the socket follows it. The guard compares the backend with vendor-udp case-sensitively (-cne), and its body sets
#       $script:headUdpError and returns false. The vendor path after the guard still makes the UDP client and sends on it.
#   (2) Under each of plc-sim, plc-bench, plc-t13, plc-machine and refused the call returns false, sets $script:headUdpError to
#       "head backend is <backend>: no UDP head frame", leaves $script:headUdp null (no socket was made), and the loopback
#       listener receives no datagram within its receive timeout.
#
# Why an unset backend is not tested here: test_vendor_udp_golden.ps1 replays the vendor path with $script:headBackend undefined
# and requires it to match the vendor-udp replay, so an unset backend reads as vendor-udp by design. The server sets the variable
# at webui-server.ps1 startup (section 1.2), before any board frame can leave.
#
# What it does NOT prove: that the vendor path still sends byte for byte, that a PLC frame is ever translated (none is built until
# steps S5 and S6), or anything about the PLC, the machine or any gate. A green run says that the guard refuses. It moves nothing.
#
#   pwsh -NoProfile -File scripts/test_head_plc_translate.ps1                              (CI)
#   %WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\test_head_plc_translate.ps1
#                                                                                (the machine PC)

$Root = Split-Path -Parent $PSScriptRoot
$fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { '  ok    ' + $what } else { 'FAIL  ' + $what; $script:fails = $script:fails + 1 }
}

# The statements of a function body. The parser keeps a function's statements in Body.EndBlock (pwsh 7 gives Body.Statements as
# null for a function, so an index into it fails), and in Body.Statements in some other shapes. The first that holds them is used.
function Get-FnStatements($fnAst) {
    $st = $fnAst.Body.Statements
    if ($null -eq $st) { $st = $fnAst.Body.EndBlock.Statements }
    if ($null -eq $st) { return @() }
    return @($st)
}

# ============ (1) the guard is the first statement of Send-Head-Udp, read by its syntax tree ============
$fnAst = $null
$fnText = ''
try {
    $wTk = $null
    $wEr = $null
    $wAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root 'webui-server.ps1'), [ref]$wTk, [ref]$wEr)
    $parseErrs = 0
    if ($null -ne $wEr) { $parseErrs = @($wEr).Count }
    Check ($parseErrs -eq 0) '(1) webui-server.ps1 parses with no error'
    $sendFns = @($wAst.FindAll({ param($a) ($a -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($a.Name -ceq 'Send-Head-Udp') }, $true))
    Check ($sendFns.Count -eq 1) ('(1) Send-Head-Udp is defined exactly once in webui-server.ps1 (found ' + $sendFns.Count + ')')
    if ($sendFns.Count -eq 1) {
        $fnAst = $sendFns[0]
        $fnText = $fnAst.Extent.Text
        $body = @(Get-FnStatements $fnAst)
        $guard = $body[0]
        $isIf = ($guard -is [System.Management.Automation.Language.IfStatementAst])
        Check $isIf '(1) the first statement of Send-Head-Udp is an if: the backend guard, before any socket is made'
        if ($isIf) {
            $gCond = $guard.Clauses[0].Item1.Extent.Text
            $gBody = $guard.Clauses[0].Item2.Extent.Text
            Check ($gCond.Contains('headBackend') -and $gCond.Contains("-cne 'vendor-udp'")) '(1) the guard tests $script:headBackend against vendor-udp case-sensitively (-cne)'
            Check ($gBody.Contains('headUdpError') -and $gBody.Contains('return $false')) '(1) the guard sets $script:headUdpError and returns false'
        }
        Check (($body.Count -ge 2) -and ($body[1] -is [System.Management.Automation.Language.TryStatementAst])) '(1) the try block that makes the socket follows the guard'
        Check ($fnText.Contains('New-Object System.Net.Sockets.UdpClient')) '(1) the vendor path still makes the UDP client after the guard'
        Check ($fnText.Contains('[void]$script:headUdp.Send($bytes, $bytes.Length, $ep)')) '(1) the vendor path still sends on that client'
    }
} catch {
    'FAIL  (1) the syntax-tree checks threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (2) under every non-vendor backend the function refuses, makes no socket, and sends nothing ============
if ($null -ne $fnAst) {
    try {
        # The function's text is defined here as it is in the server, and no copy of it is kept in this file.
        . ([scriptblock]::Create($fnText))
        $HeadIp = '127.0.0.1'
        # A loopback listener on a port nothing else uses. If the guard failed, a datagram would arrive here.
        $lst = New-Object System.Net.Sockets.UdpClient -ArgumentList 0
        $lst.Client.ReceiveTimeout = 300
        $script:headPort = ([System.Net.IPEndPoint]$lst.Client.LocalEndPoint).Port
        foreach ($b in @('plc-sim', 'plc-bench', 'plc-t13', 'plc-machine', 'refused')) {
            $script:headBackend = $b
            $script:headUdp = $null
            $script:headUdpError = ''
            $r = Send-Head-Udp 'A'
            $buf = New-Object byte[] 64
            $arrived = $true
            try { [void]$lst.Client.Receive($buf) } catch { $arrived = $false }
            Check (($r -is [bool]) -and (-not $r)) ('(2) ' + $b + ': Send-Head-Udp returns false')
            Check ($script:headUdpError -ceq ('head backend is ' + $b + ': no UDP head frame')) ('(2) ' + $b + ': the refusal says which backend refused it')
            Check ($null -eq $script:headUdp) ('(2) ' + $b + ': no UDP client was made')
            Check (-not $arrived) ('(2) ' + $b + ': no datagram reached the loopback listener')
        }
        $lst.Close()
    } catch {
        'FAIL  (2) the guard checks threw: ' + $_.Exception.Message
        $fails = $fails + 1
    }
}

# ============ (3) step S9: the translator in headplc.ps1 (docs/HEAD-BACKEND.md sections 3.1 to 3.5, 4.1 and 2.4) ============
# The pure functions are checked by value. Submit-HeadPlcOp is checked under plc-sim with Send-HeadLinkLine replaced by a stub that
# keeps the line, so no socket is opened; under the other backends it must write nothing at all.
try {
    . (Join-Path $Root 'headplc.ps1')
    $script:sentLines = @()
    function Send-HeadLinkLine($sock, [string]$line) { $script:sentLines += $line; return 'sent' }

    Check ((Test-HeadPlcSeqReached 5 5) -and (-not (Test-HeadPlcSeqReached 6 5))) '(3) serial compare: DONE_SEQ has reached SEQ when equal, and not when behind'
    Check ((Test-HeadPlcSeqReached 65535 0) -and (-not (Test-HeadPlcSeqReached 0 65535))) '(3) serial compare holds across the 16-bit wrap'

    Check ((Test-HeadPlcWindow 1000 20000 50) -eq '') '(3) window: 1000/20000 gives t = 50 ms, on the lower edge, and admits it'
    Check ((Test-HeadPlcWindow 1000 19999 50) -eq '') '(3) window: t = 51 ms is admitted'
    Check ((Test-HeadPlcWindow 5900 118000 50) -eq '') '(3) window: the bench R defaults give t = 50 ms and are admitted'
    Check ((Test-HeadPlcWindow 10 2 0) -eq '') '(3) window: t = 5000 ms, on the upper edge, is admitted'
    Check ((Test-HeadPlcWindow 1000 100 50) -ne '') '(3) window: t = 10000 ms is refused'
    Check ((Test-HeadPlcWindow 9 20000 50) -ne '') '(3) window: SPEED below 10 is refused'
    Check ((Test-HeadPlcWindow 200001 4000000 50) -ne '') '(3) window: SPEED above 200000 is refused'
    Check ((Test-HeadPlcWindow 1000 4000001 50) -ne '') '(3) window: ACCEL above 4000000 is refused'
    Check ((Test-HeadPlcWindow 1000 20000 1000000) -ne '') '(3) window: |DELTA| above 999999 is refused'
    Check ((Test-HeadPlcWindow 1000 20000 -999999) -eq '') '(3) window: a negative DELTA is judged by its size'

    Check ((ConvertTo-HeadPlcCount 33.0 100) -eq -3300) '(3) count: 33 mm down at 100 pulses/mm is -3300'
    Check ((ConvertTo-HeadPlcCount 33.005 100) -eq -3301) '(3) count: the half counts round away from zero'
    Check ((ConvertTo-HeadPlcCount 0 100) -eq 0) '(3) count: zero is zero'
    Check ($null -eq (ConvertTo-HeadPlcCount 33 $null)) '(3) count: an unset scale gives no count (head_scale_unset)'
    Check ((ConvertFrom-HeadPlcCount -3300 100 100) -eq 3300) '(3) readback: count -3300 at 100 and 100 is 3300 down on the host scale'
    Check ((ConvertFrom-HeadPlcCount -3300 100 50) -eq 6600) '(3) readback: unequal scales (host 100, PLC 50) give 6600'
    Check ((ConvertFrom-HeadPlcCount -3300 50 100) -eq 1650) '(3) readback: unequal scales (host 50, PLC 100) give 1650'
    Check ((ConvertFrom-HeadPlcCount 5 100 100) -eq -5) '(3) readback: a count above zero reads as up (negative on the host scale)'
    Check ($null -eq (ConvertFrom-HeadPlcCount -3300 100 $null)) '(3) readback: an unset PLC scale gives no height'

    $doneTicket = @{ state = 'ACKED'; seq = 100 }
    $okFields = @{ done_seq = '100'; done = '4'; aborted = '0' }
    Check ((Get-HeadPlcDoneReport $doneTicket $okFields 2).done) '(3) DONE: ACKED, DONE_SEQ at SEQ, the axis DONE bit set and ABORTED clear is DONE'
    Check (((Get-HeadPlcDoneReport $doneTicket @{ done_seq = '99'; done = '4'; aborted = '0' } 2).why) -eq 'seq_not_reached') '(3) DONE: a DONE_SEQ behind the SEQ is not DONE'
    Check (((Get-HeadPlcDoneReport $doneTicket @{ done_seq = '100'; done = '0'; aborted = '0' } 2).why) -eq 'done_bit_clear') '(3) DONE: a clear DONE bit is not DONE'
    Check (((Get-HeadPlcDoneReport $doneTicket @{ done_seq = '100'; done = '4'; aborted = '4' } 2).why) -eq 'aborted') '(3) DONE: an ABORTED axis is never DONE'
    Check (((Get-HeadPlcDoneReport @{ state = 'SUBMITTED'; seq = 100 } $okFields 2).why) -eq 'not_acked') '(3) DONE: a ticket that is not ACKED is not DONE'
    Check ((Get-HeadPlcDoneReport @{ state = 'ACKED'; seq = 65535 } @{ done_seq = '2'; done = '4'; aborted = '0' } 2).done) '(3) DONE: a SEQ before the wrap is DONE once DONE_SEQ has wrapped past it'
    $upd = @{ 1 = @{ kind = 'move'; state = 'ACKED'; seq = 100; axes = @(2) }; 2 = @{ kind = 'valve'; state = 'ACKED'; seq = 101 } }
    Check ((Update-HeadPlcDone $upd $okFields) -eq 1) '(3) DONE: the sweep moves one move ticket and leaves a valve ticket alone'
    Check ([string]$upd[1].state -ceq 'DONE') '(3) DONE: the moved ticket reads DONE'
    Check ([string]$upd[2].state -ceq 'ACKED') '(3) DONE: a valve ticket never reads DONE'

    Check ((Get-HeadPlcValveMask 1) -eq 1 -and (Get-HeadPlcValveMask 8) -eq 128) '(3) valve masks: nozzle n is bit n-1 for 1 to 8'
    Check ((Get-HeadPlcValveMask 9) -lt 0 -and (Get-HeadPlcValveMask 0) -lt 0) '(3) valve masks: nozzles 0 and 9 are not on the PLC'
    $allOn = New-HeadPlcAllValvesOp 12 $true
    Check (($allOn.mask -eq 255) -and ($allOn.value -eq 255) -and ($allOn.nozzles -eq 8)) '(3) all-valves: 12 configured nozzles give one VALVE_SET over 8 (the PLC drives 8)'
    $allOff = New-HeadPlcAllValvesOp 4 $false
    Check (($allOff.mask -eq 15) -and ($allOff.value -eq 0) -and ($allOff.nozzles -eq 4)) '(3) all-valves: 4 nozzles off is mask 15 with value 0'
    $one = New-HeadPlcValveOp 5 $false
    Check (($one.mask -eq 16) -and ($one.value -eq 0)) '(3) masked valve: nozzle 5 off is mask 16, value 0'
    Check ((New-HeadPlcValveOp 9 $true).code -ceq 'nozzle_not_on_plc') '(3) masked valve: nozzle 9 is refused as not on the PLC'
    Check ((Get-HeadPlcEffectiveNozzleCount 12) -eq 8 -and (Get-HeadPlcEffectiveNozzleCount 4) -eq 4) '(3) effective count: 12 becomes 8, and 4 stays 4'
    Check ((Get-HeadPlcParkedAxisMask) -eq 20560) '(3) parked axes: 4, 6, 12 and 14 (nozzles 5 and 7, R8 and decision 17)'
    Check ((Test-HeadPlcNozzleParked 5) -and (Test-HeadPlcNozzleParked 7) -and (-not (Test-HeadPlcNozzleParked 6))) '(3) parked nozzles are 5 and 7 only'

    $vr = ConvertTo-HeadPlcRequest @{ op = 'VALVE_SET'; mask = 4; value = 4 }
    Check ($vr.ok -and ($vr.body -ceq 'op=VALVE_SET mask=4 value=4')) '(3) REQ body: a VALVE_SET names its mask and value'
    Check ((ConvertTo-HeadPlcRequest @{ op = 'VALVE_SET'; mask = 256; value = 0 }).code -ceq 'nozzle_not_on_plc') '(3) REQ body: a valve above nozzle 8 is refused'
    Check ((ConvertTo-HeadPlcRequest @{ op = 'VALVE_SET'; mask = 4; value = 6 }).code -ceq 'head_plc_valve_mask') '(3) REQ body: a value bit outside its mask is refused'
    $mr = ConvertTo-HeadPlcRequest @{ op = 'MOVE_REL'; axes = @(2); targets = @(50); speeds = @(1000); accels = @(20000); deltas = @(50) }
    Check ($mr.ok -and ($mr.body -ceq 'op=MOVE_REL ax=2 tgt=50 spd=1000 acc=20000 want=Z')) '(3) REQ body: a Z move names its axis, target, speed, accel and token'
    $rr = ConvertTo-HeadPlcRequest @{ op = 'MOVE_REL'; axes = @(8); targets = @(10); speeds = @(5900); accels = @(118000); deltas = @(10) }
    Check ($rr.ok -and ($rr.body -ceq 'op=MOVE_REL ax=8 tgt=10 spd=5900 acc=118000 want=none')) '(3) REQ body: an R move carries want=none'
    $masked = ConvertTo-HeadPlcRequest @{ op = 'MOVE_ABS'; axes = @(2, 4); targets = @(-100, -100); speeds = @(1000, 1000); accels = @(20000, 20000); deltas = @(100, 100) }
    Check ($masked.ok -and ($masked.body -ceq 'op=MOVE_ABS ax=2 tgt=-100 spd=1000 acc=20000 want=Z') -and (@($masked.masked) -contains 4)) '(3) R8 mask: a multi-axis move drops axis 4 and sends the rest'
    Check ((ConvertTo-HeadPlcRequest @{ op = 'MOVE_REL'; axes = @(4); targets = @(10); speeds = @(1000); accels = @(20000); deltas = @(10) }).code -ceq 'nozzle_r8_parked') '(3) R8: a single parked axis 4 is refused'
    Check ((ConvertTo-HeadPlcRequest @{ op = 'MOVE_REL'; axes = @(14); targets = @(10); speeds = @(1000); accels = @(20000); deltas = @(10) }).code -ceq 'nozzle_r8_parked') '(3) R8: a single parked R axis 14 is refused'
    Check ((ConvertTo-HeadPlcRequest @{ op = 'MOVE_REL'; axes = @(2); targets = @(10); speeds = @(1000); accels = @(1); deltas = @(10) }).code -ceq 'head_plc_window') '(3) window: a move outside the 7.2 window is refused before submit'
    Check ((ConvertTo-HeadPlcRequest @{ op = 'MOVE_REL'; axes = @(16); targets = @(10); speeds = @(1000); accels = @(20000); deltas = @(10) }).code -ceq 'head_plc_bad_axis') '(3) REQ body: an axis above 15 is refused'
    Check ((ConvertTo-HeadPlcRequest @{ op = 'SET_COUNT' }).code -ceq 'head_plc_bad_op') '(3) REQ body: an op the translator does not send is refused'

    $fr1 = ConvertFrom-HeadFrame '00-3300A'
    Check ($fr1.ok -and ($fr1.kind -ceq 'z') -and ($fr1.nozzle -eq 1) -and ($fr1.steps -eq -3300) -and ($fr1.plc -ceq 'MOVE_ABS')) '(3) frames: 00-3300A is a Z lift of nozzle 1, down, MOVE_ABS'
    $fr2 = ConvertFrom-HeadFrame '00-100a'
    Check ($fr2.ok -and ($fr2.kind -ceq 'r') -and ($fr2.nozzle -eq 1) -and ($fr2.plc -ceq 'MOVE_REL')) '(3) frames: 00-100a is an R rotation of nozzle 1, MOVE_REL'
    Check ((ConvertFrom-HeadFrame '00-100m').nozzle -eq 11) '(3) frames: the R letter m is nozzle 11 (K and L are skipped)'
    $fr3 = ConvertFrom-HeadFrame '001k'
    Check ($fr3.ok -and ($fr3.kind -ceq 'valve') -and ($fr3.nozzle -eq 1) -and $fr3.on -and ($fr3.plc -ceq 'VALVE_SET')) '(3) frames: 001k is vacuum on for nozzle 1 (k is on)'
    Check (ConvertFrom-HeadFrame '0012q').ok -and (-not (ConvertFrom-HeadFrame '0012q').on) '(3) frames: 0012q is vacuum off for nozzle 12 (q is off)'
    Check ((ConvertFrom-HeadFrame '0013k').why -ceq 'head_plc_no_blow') '(3) frames: 0013k is a blow-off valve, refused under plc (site 7)'
    Check ((ConvertFrom-HeadFrame '1025q').ok -eq $false) '(3) frames: the lamp frame 1025q is not a motion or valve frame here'
    Check ((ConvertFrom-HeadFrame '00-100K').ok -eq $false) '(3) frames: the letter K is not a nozzle letter'
    Check ((ConvertFrom-HeadFrame '00-100N').why -ceq 'nozzle_not_on_plc') '(3) frames: nozzle 12 (N) is not on the PLC'

    $script:headLink = @{ sock = 'stub'; nextId = [long]0; tickets = @{}; lost = $false }
    $script:headBackend = 'vendor-udp'
    $r0 = Submit-HeadPlcOp
    Check (($r0.code -ceq 'head_backend_refused') -and (-not $r0.ok)) '(3) Submit-HeadPlcOp under vendor-udp answers head_backend_refused and writes nothing'
    $script:headBackend = ''
    Check ((Submit-HeadPlcOp).code -ceq 'head_backend_refused') '(3) Submit-HeadPlcOp with no backend answers head_backend_refused'
    $script:headBackend = 'plc-t13'
    $r1 = Submit-HeadPlcOp @{ op = 'MOVE_REL'; axes = @(2); targets = @(50); speeds = @(1000); accels = @(20000); deltas = @(50) }
    Check (($r1.code -ceq 'head_backend_refused') -and ($script:sentLines.Count -eq 0)) '(3) Submit-HeadPlcOp under plc-t13 is refused and writes nothing'
    $script:headBackend = 'plc-sim'
    $r2 = Submit-HeadPlcOp @{ op = 'MOVE_REL'; axes = @(2); targets = @(50); speeds = @(1000); accels = @(20000); deltas = @(50) }
    Check ($r2.ok -and ($r2.state -ceq 'SUBMITTED') -and ($script:sentLines.Count -eq 1) -and ($script:sentLines[0] -ceq 'REQ id=1 op=MOVE_REL ax=2 tgt=50 spd=1000 acc=20000 want=Z')) '(3) Submit-HeadPlcOp under plc-sim writes one REQ line and returns a SUBMITTED ticket'
    Check (([string]$script:headLink.tickets['1'].kind -ceq 'move') -and (@($script:headLink.tickets['1'].axes) -contains 2)) '(3) the ticket keeps its kind and its axes for the DONE rule'
    $r3 = Submit-HeadPlcOp @{ op = 'VALVE_SET'; mask = 4; value = 4 }
    Check ($r3.ok -and ($script:sentLines[1] -ceq 'REQ id=2 op=VALVE_SET mask=4 value=4') -and ([string]$script:headLink.tickets['2'].kind -ceq 'valve')) '(3) Submit-HeadPlcOp under plc-sim sends a masked VALVE_SET and keeps the valve value'
    $r4 = Submit-HeadPlcOp @{ op = 'MOVE_REL'; axes = @(2); targets = @(50); speeds = @(1000); accels = @(1); deltas = @(50) }
    Check (($r4.code -ceq 'head_plc_window') -and ($script:sentLines.Count -eq 2)) '(3) Submit-HeadPlcOp refuses a window failure before any line is written'
    $r5 = Submit-HeadPlcOp (New-HeadPlcValveOp 9 $true)
    Check (($r5.code -ceq 'nozzle_not_on_plc') -and (-not $r5.ok) -and ($script:sentLines.Count -eq 2)) '(3) Submit-HeadPlcOp passes a builder refusal (nozzle 9) on with its own code and writes nothing'

    $belZ = @{ 1 = @{ kind = 'move'; state = 'QUEUED'; axes = @(1); targets = @(-500) } }
    Check ((Get-HeadPlcBelievedZCount $belZ 2 $true -100) -eq -500) '(3) beliefs: a pending Z is believed at the deeper of its old count and its target'
    Check ((Get-HeadPlcBelievedZCount $belZ 2 $true -800) -eq -800) '(3) beliefs: an old count deeper than the target is kept'
    Check ($null -eq (Get-HeadPlcBelievedZCount $belZ 2 $false 0)) '(3) beliefs: a pending Z with no valid count is unknown (strict: down)'
    Check ((Get-HeadPlcBelievedZCount @{} 2 $true -100) -eq -100) '(3) beliefs: with nothing pending the readback count is believed'
    Check ($null -eq (Get-HeadPlcBelievedZCount @{} 2 $false 0)) '(3) beliefs: no valid count and nothing pending is unknown'
    $belV = @{ 1 = @{ kind = 'valve'; state = 'QUEUED'; value = 1 }; 2 = @{ kind = 'valve'; state = 'ACKED'; value = 0 } }
    Check (Get-HeadPlcBelievedValveOn $belV 1 @{ valve_state = '0' }) '(3) beliefs: a pending VALVE-ON counts as ON from submit'
    Check ((Get-HeadPlcBelievedValveOn $belV 2 @{ valve_state = '2' }) -and (-not (Get-HeadPlcBelievedValveOn $belV 2 @{ valve_state = '0' }))) '(3) beliefs: a valve-OFF stays ON until VALVE_STATE reads 0'
    Check (-not (Get-HeadPlcBelievedValveOn $belV 3 @{ valve_state = '0' })) '(3) beliefs: a valve with no pending and a 0 readback is OFF'
}
catch {
    'FAIL  (3) the S9 checks threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

"failures: $fails"
if ($fails -gt 0) { exit 1 }
exit 0
