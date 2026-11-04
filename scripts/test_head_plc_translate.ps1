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
    # $script:sendAnswer is what the stub answers once it is set (section (5) makes a write fail); '' answers 'sent', as before.
    $script:sendAnswer = ''
    function Send-HeadLinkLine($sock, [string]$line) { $script:sentLines += $line; if ([string]$script:sendAnswer -ceq '') { return 'sent' }; return [string]$script:sendAnswer }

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
    # Step S11b: SET_COUNT is an op the translator sends now, so the unknown-op example is STOP_ALL (listed for owner review in docs/SAFETY-RESIDUALS.md, step S11b).
    Check ((ConvertTo-HeadPlcRequest @{ op = 'STOP_ALL' }).code -ceq 'head_plc_bad_op') '(3) REQ body: an op the translator does not send is refused'
    Check ((ConvertTo-HeadPlcRequest @{ op = 'arm' }).code -ceq 'head_plc_bad_op') '(3) S11b REQ body: an op name is matched case-sensitively (arm is not ARM)'

    # Step S11b: ARM, CLEAR_FAULT and SET_COUNT. The bodies are the ones the sidecar's parser takes (head-plc/host/test_head_link_service.py).
    $arm = ConvertTo-HeadPlcRequest @{ op = 'ARM' }
    Check ($arm.ok -and ($arm.body -ceq 'op=ARM') -and (@($arm.axes).Count -eq 0)) '(3) S11b REQ body: ARM carries nothing, no want and no axis'
    $cf = ConvertTo-HeadPlcRequest @{ op = 'CLEAR_FAULT'; epoch = 7 }
    Check ($cf.ok -and ($cf.body -ceq 'op=CLEAR_FAULT epoch=7')) '(3) S11b REQ body: CLEAR_FAULT carries the STOP_EPOCH the host read'
    Check ((ConvertTo-HeadPlcRequest @{ op = 'CLEAR_FAULT'; epoch = 0 }).body -ceq 'op=CLEAR_FAULT epoch=0') '(3) S11b REQ body: CLEAR_FAULT epoch 0 is the lower edge and is sent'
    Check ((ConvertTo-HeadPlcRequest @{ op = 'CLEAR_FAULT'; epoch = 65535 }).body -ceq 'op=CLEAR_FAULT epoch=65535') '(3) S11b REQ body: CLEAR_FAULT epoch 65535 is the upper edge and is sent'
    Check ((ConvertTo-HeadPlcRequest @{ op = 'CLEAR_FAULT'; epoch = 65536 }).code -ceq 'head_plc_bad_op') '(3) S11b REQ body: CLEAR_FAULT epoch 65536 is refused'
    Check ((ConvertTo-HeadPlcRequest @{ op = 'CLEAR_FAULT'; epoch = -1 }).code -ceq 'head_plc_bad_op') '(3) S11b REQ body: CLEAR_FAULT with a negative epoch is refused'
    Check ((ConvertTo-HeadPlcRequest @{ op = 'CLEAR_FAULT'; epoch = 'x1' }).code -ceq 'head_plc_bad_op') '(3) S11b REQ body: CLEAR_FAULT with an epoch that is not digits is refused'
    Check ((ConvertTo-HeadPlcRequest @{ op = 'CLEAR_FAULT' }).code -ceq 'head_plc_bad_op') '(3) S11b REQ body: CLEAR_FAULT with no epoch is refused, never sent as 0'
    $sc1 = ConvertTo-HeadPlcRequest @{ op = 'SET_COUNT'; axes = @(0, 2, 3) }
    Check ($sc1.ok -and ($sc1.body -ceq 'op=SET_COUNT ax=0:2:3 val=0') -and (@($sc1.axes).Count -eq 3)) '(3) S11b REQ body: SET_COUNT names its axes and always carries val=0'
    Check ((ConvertTo-HeadPlcRequest @{ op = 'SET_COUNT'; axes = @(0); val = 5 }).body -ceq 'op=SET_COUNT ax=0 val=0') '(3) S11b REQ body: a caller cannot declare another count, the line says val=0 whatever the op carries'
    $sc2 = ConvertTo-HeadPlcRequest @{ op = 'SET_COUNT'; axes = @(2, 4, 12) }
    Check ($sc2.ok -and ($sc2.body -ceq 'op=SET_COUNT ax=2 val=0') -and (@($sc2.masked) -contains 4) -and (@($sc2.masked) -contains 12)) '(3) S11b R8 mask: a multi-axis SET_COUNT drops the parked axes 4 and 12 and sends the rest'
    foreach ($pk in @(4, 6, 12, 14)) {
        Check ((ConvertTo-HeadPlcRequest @{ op = 'SET_COUNT'; axes = @($pk) }).code -ceq 'nozzle_r8_parked') ('(3) S11b R8: a SET_COUNT on the parked axis ' + $pk + ' alone is refused')
    }
    Check ((ConvertTo-HeadPlcRequest @{ op = 'SET_COUNT'; axes = @(4, 6, 12, 14) }).code -ceq 'nozzle_r8_parked') '(3) S11b R8: a SET_COUNT of the four parked axes is refused'
    Check ((ConvertTo-HeadPlcRequest @{ op = 'SET_COUNT' }).code -ceq 'head_plc_bad_op') '(3) S11b REQ body: SET_COUNT with no axes is refused head_plc_bad_op'
    Check ((ConvertTo-HeadPlcRequest @{ op = 'SET_COUNT'; axes = @() }).code -ceq 'head_plc_bad_op') '(3) S11b REQ body: SET_COUNT with an empty axis list is refused head_plc_bad_op'
    Check ((ConvertTo-HeadPlcRequest @{ op = 'SET_COUNT'; axes = @(16) }).code -ceq 'head_plc_bad_axis') '(3) S11b REQ body: SET_COUNT on axis 16 is refused head_plc_bad_axis'
    Check ((ConvertTo-HeadPlcRequest @{ op = 'SET_COUNT'; axes = @(-1) }).code -ceq 'head_plc_bad_axis') '(3) S11b REQ body: SET_COUNT on axis -1 is refused head_plc_bad_axis'
    Check ((ConvertTo-HeadPlcRequest @{ op = 'SET_COUNT'; axes = @(2, 2) }).code -ceq 'head_plc_bad_op') '(3) S11b REQ body: SET_COUNT naming an axis twice is refused'
    Check (-not ($sc1.body -clike '*want*')) '(3) S11b REQ body: none of the three session ops carries want (the sidecar refuses want=Z on them)'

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

    # Step S11b: the three session ops are submitted as tickets of kind cmd. Nothing in the server calls this yet (step S11c).
    $s1 = Submit-HeadPlcOp @{ op = 'ARM' }
    Check ($s1.ok -and ($s1.state -ceq 'SUBMITTED') -and ($script:sentLines.Count -eq 3) -and ($script:sentLines[2] -ceq ('REQ id=' + $s1.ticket + ' op=ARM'))) '(3) S11b Submit-HeadPlcOp: ARM writes one REQ line with no other key'
    $tk1 = $script:headLink.tickets[[string]$s1.ticket]
    Check (([string]$tk1.kind -ceq 'cmd') -and ([string]$tk1.op -ceq 'ARM')) '(3) S11b the ARM ticket is of kind cmd and names its op'
    $s2 = Submit-HeadPlcOp @{ op = 'CLEAR_FAULT'; epoch = 12 }
    Check ($s2.ok -and ($script:sentLines[3] -ceq ('REQ id=' + $s2.ticket + ' op=CLEAR_FAULT epoch=12')) -and ([long]$script:headLink.tickets[[string]$s2.ticket].epoch -eq 12) -and ([string]$script:headLink.tickets[[string]$s2.ticket].kind -ceq 'cmd')) '(3) S11b Submit-HeadPlcOp: CLEAR_FAULT writes its epoch and the ticket keeps it'
    $s3 = Submit-HeadPlcOp @{ op = 'SET_COUNT'; axes = @(0, 1) }
    $tk3 = $script:headLink.tickets[[string]$s3.ticket]
    Check ($s3.ok -and ($script:sentLines[4] -ceq ('REQ id=' + $s3.ticket + ' op=SET_COUNT ax=0:1 val=0')) -and ([string]$tk3.kind -ceq 'cmd') -and (@($tk3.axes) -contains 0) -and (@($tk3.axes) -contains 1)) '(3) S11b Submit-HeadPlcOp: SET_COUNT writes its axes with val=0 and the ticket keeps them'
    Check ((-not (Test-HeadPlcAxisPending $script:headLink.tickets 0)) -and ($null -eq (Get-HeadPlcPendingZHostTarget $script:headLink.tickets 0))) '(3) S11b a cmd ticket on an axis is not a pending move: the move scans read kind move only'
    Check ((Get-HeadPlcBelievedZCount $script:headLink.tickets 1 $true -100) -eq -100) '(3) S11b a pending SET_COUNT does not move the believed Z count (no target is read from a cmd ticket)'
    $s4 = Submit-HeadPlcOp @{ op = 'SET_COUNT'; axes = @(4) }
    Check (($s4.code -ceq 'nozzle_r8_parked') -and (-not $s4.ok) -and ($script:sentLines.Count -eq 5)) '(3) S11b Submit-HeadPlcOp: a SET_COUNT on a parked axis alone is refused and writes nothing'
    $s5 = Submit-HeadPlcOp @{ op = 'CLEAR_FAULT'; epoch = 70000 }
    Check (($s5.code -ceq 'head_plc_bad_op') -and (-not $s5.ok) -and ($script:sentLines.Count -eq 5)) '(3) S11b Submit-HeadPlcOp: a CLEAR_FAULT with a bad epoch is refused and writes nothing'
    $script:headBackend = 'vendor-udp'
    $s6 = Submit-HeadPlcOp @{ op = 'ARM' }
    Check (($s6.code -ceq 'head_backend_refused') -and (-not $s6.ok) -and ($script:sentLines.Count -eq 5)) '(3) S11b Submit-HeadPlcOp under vendor-udp: ARM answers head_backend_refused and writes nothing'
    $script:headBackend = 'plc-sim'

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

# ============ (4) step S9b: the Z and R builders, the readback plan, the restart plan, and the two webui branches ============
# The builders, plans and the link line are checked by value. The webui functions (Move-NozzleZPlc, Move-NozzleRPlc, Sync-HeadPlcZHeights,
# Apply-HeadPlcRestartLoss) are taken from webui-server.ps1 by their syntax trees and run here, with the vendor's helpers stubbed. Nothing
# is sent: Send-HeadLinkLine is a stub that keeps the line, and every backend the checks use is plc-sim.
try {
    function Get-WebuiFnText([string]$name) {
        $tk = $null
        $er = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root 'webui-server.ps1'), [ref]$tk, [ref]$er)
        $hits = @($ast.FindAll({ param($a) ($a -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($a.Name -ceq $name) }, $true))
        if ($hits.Count -ne 1) { throw ('function ' + $name + ' is defined ' + $hits.Count + ' times') }
        return $hits[0].Extent.Text
    }
    # Stubs for the vendor helpers the extracted functions call. Each records what it was asked.
    $script:stopRef = $null
    $script:boardProblem = ''
    $script:journalRows = @()
    $script:zBelief = @()
    $script:journalCount = @()
    function Get-StopRefusal { return $script:stopRef }
    function Get-HeadBoardProblem { return [string]$script:boardProblem }
    function Get-MonoMs { return [double]1000 }
    function Reset-GantryTravelIfClear([double]$now) { }
    function Set-NozzleZBelief([int]$noz, [int]$steps, [int]$fromSteps, [bool]$fromKnown, [int]$newSteps, [bool]$left) {
        $script:zBelief += ,@($noz, $steps, $fromSteps, $fromKnown, $newSteps, $left)
    }
    function Add-JournalCount([string]$k, [string]$c) { $script:journalCount += $k }
    function Write-Journal([string]$kind, [string]$msg = '', $data = $null, [string]$subj = '') { $script:journalRows += ,@($kind, $msg, $data) }
    . ([scriptblock]::Create((Get-WebuiFnText 'New-ActuatorRefusal')))
    . ([scriptblock]::Create((Get-WebuiFnText 'Move-NozzleZPlc')))
    . ([scriptblock]::Create((Get-WebuiFnText 'Move-NozzleRPlc')))
    . ([scriptblock]::Create((Get-WebuiFnText 'Sync-HeadPlcZHeights')))
    . ([scriptblock]::Create((Get-WebuiFnText 'Apply-HeadPlcRestartLoss')))
    # Step S10b: the Z-down gate of section 5.2 is applied by Move-NozzleZPlc before the builder, with its eight facts read here.
    . ([scriptblock]::Create((Get-WebuiFnText 'Test-GantryTokenMode')))
    . ([scriptblock]::Create((Get-WebuiFnText 'Test-GantryTokenHeld')))
    . ([scriptblock]::Create((Get-WebuiFnText 'Test-GantryTokenBusy')))
    . ([scriptblock]::Create((Get-WebuiFnText 'Test-GantryY2Still')))
    . ([scriptblock]::Create((Get-WebuiFnText 'Get-GantrySettleMs')))
    . ([scriptblock]::Create((Get-WebuiFnText 'Test-GantrySettled')))
    . ([scriptblock]::Create((Get-WebuiFnText 'Get-NozzleZDownTokenRefusal')))
    function Test-AxesIdle { return $false }
    function Read-ZmcInteger([string]$cmd) { return $null }
    $script:gantryToken = @{ held = $false; gepoch = [long]0; tokId = [long]0; tokSentStops = [long]0; stops = [long]0; grantMs = [double]-1.0; orphan = [long]-1; lastDenyWhy = '' }
    $script:gantryLastMoveMs = -1.0
    $script:gantryTarget = $null
    $nozzleLetters = @{ 1 = 'A'; 2 = 'B'; 3 = 'C'; 4 = 'D'; 5 = 'E'; 6 = 'F'; 7 = 'G'; 8 = 'H' }
    $headCfg = [pscustomobject]@{ z_pulses_per_mm = 100; nozzle_count = 8 }
    $machineState = @{ armed = $true; z_heights = @{}; z_state = @{}; rotations = @{}; r_steps = @{} }
    for ($n = 1; $n -le 8; $n++) { $machineState.z_heights["z_$n"] = 0; $machineState.rotations["r_$n"] = 0.0; $machineState.r_steps["r_$n"] = 0 }
    $script:headPlcCfg = ConvertFrom-Json -InputObject '{"host":"127.0.0.1","port":1502,"z_pulses_per_mm":100,"r_pulses_per_deg":100,"z_unknown_raise_max_mm":2,"motion":{"z_speed":1000,"z_accel":20000,"r_speed":5900,"r_accel":118000}}'
    $script:headBackend = 'plc-sim'
    $script:headLink = New-HeadLinkState
    $script:headLink.sock = 'stub'
    $script:headLink.linkUp = $true
    $script:headLink.st = @{ fields = @{ cv = '1'; z = '-3300:0:0:0:0:0:0:0'; r = '0:0:0:0:0:0:0:0'; done_seq = '0'; done = '0'; aborted = '0' }; ageMs = 0.0; recvMs = 0.0 }
    $script:sentLines = @()
    $script:zBelief = @()

    # ---- the pure builders and plans
    $zf = @{ cv = '3'; z = '-3300:0:0:0:0:0:0:0' }
    Check ((@(Get-HeadPlcZCounts $zf)).Count -eq 8 -and [long](Get-HeadPlcZCounts $zf)[0] -eq -3300) '(4) Z counts: the ST z field reads as eight signed counts'
    Check ($null -eq (Get-HeadPlcZCounts @{ z = '1:2' })) '(4) Z counts: a z field that is not eight counts is not read'
    Check ((Test-HeadPlcCountValid $zf 0) -and (Test-HeadPlcCountValid $zf 1) -and (-not (Test-HeadPlcCountValid $zf 2))) '(4) COUNT_VALID: bit a of cv, axes 0 and 1 valid, axis 2 not'

    $zUp = New-HeadPlcZMoveOp 1 -500 3300 100 100 $zf @{} 1000 20000 2.0
    Check ($zUp.ok -and ($zUp.op -ceq 'MOVE_ABS') -and ([long]$zUp.targets[0] -eq -2800) -and ([long]$zUp.deltas[0] -eq 500) -and ([long]$zUp.hostTarget -eq 2800) -and $zUp.known) '(4) Z up, known: MOVE_ABS to the count of the target, with DELTA = target less the believed count'
    $zUpReq = ConvertTo-HeadPlcRequest $zUp
    Check ($zUpReq.ok -and ($zUpReq.body -ceq 'op=MOVE_ABS ax=0 tgt=-2800 spd=1000 acc=20000 want=Z')) '(4) Z up, known: the REQ body names axis 0, the target count and the Z token'
    Check ((New-HeadPlcZMoveOp 1 500 3300 100 100 $zf @{} 1000 20000 2.0).ok) '(4) Z down, known: the builder makes the MOVE_ABS; the Z-down gate (step S10b) is applied before it, in Move-NozzleZPlc'
    Check ((New-HeadPlcZMoveOp 5 -100 0 100 100 $zf @{} 1000 20000 2.0).code -ceq 'nozzle_r8_parked') '(4) Z: nozzle 5 is refused as parked (decision 17, option A)'
    Check ((New-HeadPlcZMoveOp 7 -100 0 100 100 $zf @{} 1000 20000 2.0).code -ceq 'nozzle_r8_parked') '(4) Z: nozzle 7 is refused as parked'
    Check ((New-HeadPlcZMoveOp 9 -100 0 100 100 $zf @{} 1000 20000 2.0).code -ceq 'nozzle_not_on_plc') '(4) Z: nozzle 9 is not on the PLC'
    Check ((New-HeadPlcZMoveOp 1 -100 0 $null 100 $zf @{} 1000 20000 2.0).code -ceq 'head_scale_unset') '(4) Z: a null plc.z_pulses_per_mm is head_scale_unset'
    Check ((New-HeadPlcZMoveOp 1 -100 0 100 $null $zf @{} 1000 20000 2.0).code -ceq 'head_scale_unset') '(4) Z: a null host scale is head_scale_unset'
    Check ((New-HeadPlcZMoveOp 1 -500 3300 100 100 $zf @{} 1000 1 2.0).code -ceq 'head_plc_window') '(4) Z up, known: a move outside the 7.2 window is refused'
    $zPend = @{ 1 = @{ id = 1; kind = 'move'; op = 'MOVE_ABS'; state = 'ACKED'; axes = @(0); targets = @(-2800); hostTarget = 2800 } }
    $zNext = New-HeadPlcZMoveOp 1 -500 3300 100 100 $zf $zPend 1000 20000 2.0
    Check (($zNext.ok) -and ([long]$zNext.hostTarget -eq 2300) -and ([long]$zNext.targets[0] -eq -2300)) '(4) Z up with a move in flight: the next move starts from the pending target, not the vendor record'
    $zUnk = @{ cv = '0'; z = '0:0:0:0:0:0:0:0' }
    $zUk1 = New-HeadPlcZMoveOp 2 -150 0 100 100 $zUnk @{} 1000 20000 2.0
    Check (($zUk1.ok) -and ($zUk1.op -ceq 'MOVE_REL') -and ([long]$zUk1.targets[0] -eq 150) -and (-not $zUk1.known)) '(4) Z up, unknown: a bounded MOVE_REL up, 150 counts for 1.5 mm'
    Check ((New-HeadPlcZMoveOp 2 -300 0 100 100 $zUnk @{} 1000 20000 2.0).code -ceq 'z_unknown_raise_cap') '(4) Z up, unknown: 3 mm is over the 2 mm cap (z_unknown_raise_cap)'
    Check ((New-HeadPlcZMoveOp 2 -200 0 100 100 $zUnk @{} 1000 20000 $null).ok) '(4) Z up, unknown: exactly 2 mm, with no configured cap, is the default cap and is admitted'
    Check ((New-HeadPlcZMoveOp 2 -201 0 100 100 $zUnk @{} 1000 20000 $null).code -ceq 'z_unknown_raise_cap') '(4) Z up, unknown: 2.01 mm is over the default cap'
    Check ((New-HeadPlcZMoveOp 2 100 0 100 100 $zUnk @{} 1000 20000 2.0).code -ceq 'z_unknown_raise_cap') '(4) Z down, unknown: refused (z_unknown_raise_cap)'

    $rOk = New-HeadPlcRMoveOp 1 1778 100 5900 118000
    Check (($rOk.ok) -and ($rOk.op -ceq 'MOVE_REL') -and ([long]$rOk.targets[0] -eq 10001) -and ([long]$rOk.axes[0] -eq 8)) '(4) R: 1778 steps is 100.011 degrees, 10001 pulses on axis 8 (MOVE_REL)'
    $rReq = ConvertTo-HeadPlcRequest $rOk
    Check ($rReq.ok -and ($rReq.body -ceq 'op=MOVE_REL ax=8 tgt=10001 spd=5900 acc=118000 want=none')) '(4) R: the REQ body names axis 8 and carries want=none'
    Check (([long](New-HeadPlcRMoveOp 1 -1 100 5900 118000).targets[0]) -eq -6) '(4) R: -1 step is -0.056 degrees, -5.6 pulses, rounded away from zero to -6'
    Check ((New-HeadPlcRMoveOp 5 100 100 5900 118000).code -ceq 'nozzle_r8_parked') '(4) R: nozzle 5 is refused as parked'
    Check ((New-HeadPlcRMoveOp 7 100 100 5900 118000).code -ceq 'nozzle_r8_parked') '(4) R: nozzle 7 is refused as parked'
    Check ((New-HeadPlcRMoveOp 1 100 $null 5900 118000).code -ceq 'head_scale_unset') '(4) R: a null plc.r_pulses_per_deg is head_scale_unset'
    Check ((New-HeadPlcRMoveOp 1 1 1 5900 118000).code -ceq 'head_plc_bad_op') '(4) R: a move under one pulse (1 step at 1 pulse per degree) is not sent'

    $syncF = @{ cv = '3'; z = '-3300:0:0:0:0:0:0:0' }
    $sp = Get-HeadPlcZSyncPlan @{} $syncF 100 100
    Check (($sp.Count -eq 8) -and [bool]$sp[0].set -and ([long]$sp[0].steps -eq 3300) -and [bool]$sp[1].set -and ([long]$sp[1].steps -eq 0)) '(4) readback: COUNT_VALID axes 0 and 1 give 3300 and 0 down on the host scale'
    Check ((-not [bool]$sp[2].set) -and (-not [bool]$sp[7].set)) '(4) readback: an axis with COUNT_VALID clear is not written'
    $spPend = @{ 1 = @{ kind = 'move'; state = 'QUEUED'; axes = @(0); targets = @(-2800); id = 1; op = 'MOVE_ABS' } }
    Check (-not [bool](Get-HeadPlcZSyncPlan $spPend $syncF 100 100)[0].set) '(4) readback: a nozzle with a move pending on its axis is not read back'
    Check (-not [bool](Get-HeadPlcZSyncPlan @{} $syncF 100 $null)[0].set) '(4) readback: a null PLC scale writes nothing'

    $rsTk = @{
        '1' = @{ id = 1; kind = 'move'; state = 'ACKED'; seq = [long]10; axes = @(2); targets = @(-100); op = 'MOVE_ABS' }
        '2' = @{ id = 2; kind = 'move'; state = 'ACKED'; seq = [long]11; axes = @(2); targets = @(-200); op = 'MOVE_ABS' }
        '3' = @{ id = 3; kind = 'move'; state = 'ACKED'; seq = [long]12; axes = @(2); targets = @(-300); op = 'MOVE_ABS' }
        '4' = @{ id = 4; kind = 'move'; state = 'WRITING'; seq = [long]-1; axes = @(3); targets = @(-50); op = 'MOVE_ABS' }
        '5' = @{ id = 5; kind = 'move'; state = 'DONE'; seq = [long]9; axes = @(2); targets = @(-10); op = 'MOVE_ABS' }
    }
    $rpC = Get-HeadPlcRestartPlan @{ lost = '11'; lost_outcome = 'consumed'; ack = 'ACCEPTED'; boot = '3' } $rsTk
    $rpCids = @($rpC.takes | ForEach-Object { [long]$_.id })
    Check (($rpC.kind -ceq 'consumed') -and ($rpCids.Count -eq 2) -and ($rpCids[0] -eq 1) -and ($rpCids[1] -eq 2)) '(4) restart, consumed: the ACKED tickets at or below lost are taken, and the later and the DONE ones are not'
    Check (([string]$rpC.takes[0].result -ceq 'unknown') -and ([string]$rpC.takes[1].result -ceq 'ACCEPTED') -and ([string]$rpC.takes[0].outcome -ceq 'lost: consumed')) '(4) restart, consumed: the ACK name is the result only for the ticket whose SEQ is lost'
    $rpW = Get-HeadPlcRestartPlan @{ lost = '11'; lost_outcome = 'written_not_consumed' } @{ '7' = @{ id = 7; kind = 'move'; state = 'WRITING'; seq = [long]-1; axes = @(2); targets = @(-5) }; '8' = @{ id = 8; kind = 'move'; state = 'ACKED'; seq = [long]9; axes = @(2); targets = @(-5) } }
    Check (($rpW.kind -ceq 'written_not_consumed') -and (@($rpW.takes).Count -eq 1) -and ([long]$rpW.takes[0].id -eq 7) -and ([string]$rpW.takes[0].result -ceq 'unknown')) '(4) restart, written-not-consumed: the one WRITING ticket is taken, with an unknown result'
    $rpW2 = Get-HeadPlcRestartPlan @{ lost = '11'; lost_outcome = 'written_not_consumed' } @{ '7' = @{ id = 7; kind = 'move'; state = 'WRITING'; seq = [long]-1 }; '8' = @{ id = 8; kind = 'move'; state = 'WRITING'; seq = [long]-1 } }
    Check ((@($rpW2.takes).Count -eq 0) -and ([string]$rpW2.why).Contains('exactly one')) '(4) restart, written-not-consumed: with two WRITING tickets none is taken, and the reason says so'
    Check (((Get-HeadPlcRestartPlan @{ boot = '4' } $rsTk).takes).Count -eq 0) '(4) restart: a RESTART line with no lost= (a PLC reboot) takes nothing'
    $rpWrap = Get-HeadPlcRestartPlan @{ lost = '1'; lost_outcome = 'consumed'; ack = 'NONE' } @{ '1' = @{ id = 1; kind = 'move'; state = 'ACKED'; seq = [long]65535; axes = @(2) } }
    Check ((@($rpWrap.takes).Count -eq 1) -and ([string]$rpWrap.takes[0].result -ceq 'unknown')) '(4) restart, consumed: a SEQ before the 16-bit wrap is taken when lost has passed it'

    # ---- applying the restart plan once, and the RESTART line's keeping
    $tkApply = @{ '1' = @{ id = 1; kind = 'move'; state = 'ACKED'; seq = [long]10; axes = @(2); targets = @(-100); op = 'MOVE_ABS' } }
    $rsObj = @{ fields = @{ lost = '11'; lost_outcome = 'consumed'; ack = 'ACCEPTED'; boot = '3' }; atMs = 0.0; handled = $false }
    $appRows = @(Set-HeadPlcRestartLoss $rsObj $tkApply)
    Check (($appRows.Count -eq 1) -and ([string]$tkApply['1'].state -ceq 'LOST') -and ([string]$tkApply['1'].why -ceq 'sidecar_restart') -and ([string]$tkApply['1'].outcome -ceq 'lost: consumed')) '(4) restart apply: the taken ticket reads LOST, with why sidecar_restart and its outcome'
    Check (([bool]$rsObj.handled) -and (@(Set-HeadPlcRestartLoss $rsObj $tkApply).Count -eq 0)) '(4) restart apply: the line is handled once, and a second apply takes nothing'
    $hlR = @{ restart = $null; malformed = 0; unhandled = 0 }
    [void](Set-HeadPlcLinkLine $hlR 'RESTART boot=3 lost=11 lost_outcome=consumed ack=ACCEPTED' 0.0)
    [void](Set-HeadPlcLinkLine $hlR 'RESTART boot=4' 1.0)
    Check (($hlR.restart.fields.ContainsKey('lost')) -and (-not [bool]$hlR.restart.handled)) '(4) RESTART line: a boot-only RESTART does not replace a classification still waiting for the tick'
    $hlR.restart.handled = $true
    [void](Set-HeadPlcLinkLine $hlR 'RESTART boot=4' 2.0)
    Check (-not $hlR.restart.fields.ContainsKey('lost')) '(4) RESTART line: once the classification is handled, a later RESTART line is kept as the newest'

    # ---- the webui functions: the Z branch
    $script:headLink.tickets = @{}
    $script:headLink.nextId = [long]0
    $script:sentLines = @()
    $script:headBackend = 'vendor-udp'
    $vz = Move-NozzleZPlc 1 -500
    Check (($vz -like 'head_backend_refused*') -and ($script:sentLines.Count -eq 0)) '(4) Move-NozzleZPlc under vendor-udp refuses, and sends nothing'
    $script:headBackend = 'plc-sim'
    $machineState.z_heights['z_1'] = 3300
    $machineState.armed = $false
    $nz = Move-NozzleZPlc 1 -500
    Check (($nz -like 'Machine is DISARMED*') -and ($script:headPlcLastCode -ceq 'head_plc_not_armed') -and ($script:sentLines.Count -eq 0)) '(4) Move-NozzleZPlc: not armed is head_plc_not_armed (the DISARMED text), and nothing is sent'
    $machineState.armed = $true
    $script:stopRef = @{ text = 'A STOP is being carried out - nothing was sent.'; code = 'stop_pending' }
    $ns = Move-NozzleZPlc 1 -500
    Check (($ns -like 'A STOP*') -and ($script:headPlcLastCode -ceq 'stop_pending') -and ($script:sentLines.Count -eq 0)) '(4) Move-NozzleZPlc: the STOP gate answers first, with its code'
    $script:stopRef = $null
    $script:boardProblem = 'head_plc_link_down: the head PLC link is down (no fresh status)'
    $nb = Move-NozzleZPlc 1 -500
    Check (($nb -like 'Head board command not delivered*') -and ($script:sentLines.Count -eq 0)) '(4) Move-NozzleZPlc: the link check refuses and sends nothing'
    $script:boardProblem = ''
    $script:zBelief = @()
    $machineState.z_heights['z_1'] = 3300
    $z1 = Move-NozzleZPlc 1 -500
    Check (($z1 -ceq '') -and ($script:sentLines.Count -eq 1) -and ($script:sentLines[0] -ceq 'REQ id=1 op=MOVE_ABS ax=0 tgt=-2800 spd=1000 acc=20000 want=Z')) '(4) Move-NozzleZPlc: a known up move submits one MOVE_ABS line'
    Check (([long]$machineState.z_heights['z_1'] -eq 3300) -and ($script:zBelief.Count -eq 1) -and ([long]$script:zBelief[0][4] -eq 3300)) '(4) Move-NozzleZPlc: the vendor record holds the deeper height (3300), not the up target, while the move is pending'
    $z2 = Move-NozzleZPlc 1 -500
    Check (($z2 -ceq '') -and ($script:sentLines[1] -ceq 'REQ id=2 op=MOVE_ABS ax=0 tgt=-2300 spd=1000 acc=20000 want=Z')) '(4) Move-NozzleZPlc: a second up move starts from the pending target (2800), so it goes to 2300'
    $z3 = Move-NozzleZPlc 1 500
    Check (($script:headPlcLastCode -ceq 'z_down_no_gantry_state') -and ($z3 -like '*Nothing was sent*') -and ($script:sentLines.Count -eq 2)) '(4) Move-NozzleZPlc: a Z down is refused by the Z-down gate (no controller here, so z_down_no_gantry_state), and nothing is sent'
    $z5 = Move-NozzleZPlc 5 -100
    Check (($script:headPlcLastCode -ceq 'nozzle_r8_parked') -and ($script:sentLines.Count -eq 2)) '(4) Move-NozzleZPlc: nozzle 5 is refused as parked, and nothing is sent'
    $script:headLink.sock = $null
    $zRefused = Move-NozzleZPlc 2 -100
    Check (($zRefused -like 'Head PLC refused the Z move (head_plc_refused)*no_link*') -and ($script:headPlcLastCode -ceq 'head_plc_refused')) '(4) Move-NozzleZPlc: a submit that the link refuses answers with its code (a stated residual: the belief stays deeper)'
    $script:headLink.sock = 'stub'

    # ---- the webui functions: the R branch
    $script:sentLines = @()
    $rr1 = Move-NozzleRPlc 1 1778 'step' 0.0
    Check (($null -eq $rr1.refusal) -and ($script:sentLines.Count -eq 1) -and ($script:sentLines[0] -cmatch '^REQ id=[0-9]+ op=MOVE_REL ax=8 tgt=10001 spd=5900 acc=118000 want=none$')) '(4) Move-NozzleRPlc: one MOVE_REL line on axis 8, with the pulses'
    Check (([int]$machineState.r_steps['r_1'] -eq 1778) -and ([Math]::Abs([double]$machineState.rotations['r_1'] - 100.011) -lt 0.01)) '(4) Move-NozzleRPlc: the R record moves as the vendor path moves it (steps added, degrees by 17.778)'
    $rr7 = Move-NozzleRPlc 7 100 'step' 0.0
    Check (($rr7.refusal.code -ceq 'nozzle_r8_parked') -and ($script:sentLines.Count -eq 1)) '(4) Move-NozzleRPlc: nozzle 7 is refused as parked, and nothing is sent'
    $rrAbs = Move-NozzleRPlc 2 1778 'absolute' 45.0
    Check (($null -eq $rrAbs.refusal) -and ([Math]::Abs([double]$machineState.rotations['r_2'] - 45.0) -lt 0.01)) '(4) Move-NozzleRPlc: an absolute move sets the degree record, as the vendor does'
    $script:headBackend = 'vendor-udp'
    $linesBeforeV = $script:sentLines.Count
    $rrV = Move-NozzleRPlc 1 100 'step' 0.0
    Check (($rrV.refusal.code -ceq 'head_backend_refused') -and ($script:sentLines.Count -eq $linesBeforeV)) '(4) Move-NozzleRPlc under vendor-udp refuses, and sends nothing'
    $script:headBackend = 'plc-sim'

    # ---- the readback tick and the restart tick
    $script:headLink.tickets = @{}
    $script:headLink.st.recvMs = [double](Get-MonoMs)
    $machineState.z_heights['z_3'] = 999
    $script:headLink.st.fields = @{ cv = '5'; z = '-1200:0:-700:0:0:0:0:0'; r = '0:0:0:0:0:0:0:0' }
    Sync-HeadPlcZHeights
    Check (([long]$machineState.z_heights['z_1'] -eq 1200) -and ([long]$machineState.z_heights['z_3'] -eq 700) -and ([long]$machineState.z_heights['z_2'] -eq 0)) '(4) readback tick: the Z heights are read from the count on the host scale (cv bits 0 and 2)'
    Check (([long]$machineState.z_heights['z_4'] -eq 0)) '(4) readback tick: a nozzle with COUNT_VALID clear keeps its record'
    $script:headLink.st.fields = @{ cv = '1'; z = '-1200:0:0:0:0:0:0:0' }
    $machineState.z_heights['z_1'] = 1200
    Sync-HeadPlcZHeights
    Check ([long]$machineState.z_heights['z_1'] -eq 1200) '(4) readback tick: a value that agrees is written unchanged'
    $script:headLink.tickets = @{ '40' = @{ id = 40; kind = 'move'; op = 'MOVE_ABS'; state = 'QUEUED'; seq = [long]-1; axes = @(0); targets = @(-100); hostTarget = 100 } }
    $machineState.z_heights['z_1'] = 555
    Sync-HeadPlcZHeights
    Check ([long]$machineState.z_heights['z_1'] -eq 555) '(4) readback tick: a nozzle with a move pending on its axis is not read back'
    $script:headLink.tickets = @{ '1' = @{ id = 1; kind = 'move'; state = 'ACKED'; seq = [long]10; axes = @(2); targets = @(-100); op = 'MOVE_ABS' } }
    $script:headLink.restart = @{ fields = @{ lost = '10'; lost_outcome = 'consumed'; ack = 'REJECTED'; boot = '3' }; atMs = 0.0; handled = $false }
    $script:journalRows = @()
    Apply-HeadPlcRestartLoss
    Check ((@($script:journalRows).Count -eq 1) -and ([string]$script:journalRows[0][0] -ceq 'head.plc_ticket') -and ([string]$script:headLink.tickets['1'].state -ceq 'LOST')) '(4) restart tick: one head.plc_ticket row for the ticket taken, and the ticket reads LOST'
    Apply-HeadPlcRestartLoss
    Check (@($script:journalRows).Count -eq 1) '(4) restart tick: the line is applied once, so a later tick writes no second row'
    $script:headBackend = 'vendor-udp'
    $script:journalRows = @()
    $script:headLink.restart = @{ fields = @{ lost = '10'; lost_outcome = 'consumed'; ack = 'REJECTED' }; atMs = 0.0; handled = $false }
    Apply-HeadPlcRestartLoss
    Check (@($script:journalRows).Count -eq 0) '(4) restart tick under vendor-udp writes nothing'
    $script:headBackend = 'plc-sim'
}
catch {
    'FAIL  (4) the S9b checks threw: ' + $_.Exception.Message + ' at ' + [string]$_.InvocationInfo.ScriptLineNumber
    $fails = $fails + 1
}

# ============ (5) step S9c: the head.plc_ticket rows (docs/HEAD-BACKEND.md section 8.4) ============
# A row is queued on the link once, when a ticket reaches DONE (the DONE sweep), REFUSED (a REQ write that the socket refuses, or the
# sidecar's RES st=REFUSED) or EXPIRED (the sidecar's RES st=EXPIRED). The tick writes the queue, through Apply-HeadPlcTicketRows in
# webui-server.ps1. The builders, the queue, the writers and the tick are checked here. The tick is Update-HeadPlcLink and
# Apply-HeadPlcTicketRows, taken from webui-server.ps1 by their syntax trees. Send-HeadLinkLine is the stub of section (3), and
# $script:sendAnswer makes a write fail. No socket is opened and nothing is sent.
# Step S9d (docs/SAFETY-RESIDUALS.md, step S9d) adds three things to this section, checked in its last block: a RES st=DONE queues its DONE
# row once, a RES st=LOST queues its LOST row, and a REFUSED or EXPIRED that moves a ticket from DONE queues one labelled row more. The
# expectations of the S9c checks that describe those three are changed where the S9d entry says so (departure 4).
try {
    $script:headBackend = 'plc-sim'
    $script:s9cEnter = @()
    function Enter-HeadPlcSafeState([string]$cause) { $script:s9cEnter += $cause }
    . ([scriptblock]::Create((Get-WebuiFnText 'Apply-HeadPlcTicketRows')))
    . ([scriptblock]::Create((Get-WebuiFnText 'Update-HeadPlcLink')))
    $okFields9c = @{ done_seq = '100'; done = '4'; aborted = '0' }
    # A link with its sidecar socket (a stub), its id counter at lastId and an empty queue.
    function New-LinkS9c([long]$lastId) {
        $hx = New-HeadLinkState
        $hx.nextId = $lastId
        $hx.sock = 'stub'
        $hx.linkUp = $true
        return $hx
    }
    # The head.plc_ticket calls the tick has made, in order. Each entry is the stub's array (kind, message, data).
    function Get-S9cRows {
        $rows = @($script:journalRows | Where-Object { [string]$_[0] -ceq 'head.plc_ticket' })
        return ,$rows
    }

    # ---- the pure builders
    $tkX = @{ seq = [long]-1; op = 'MOVE_REL' }
    $rowDone = New-HeadPlcTicketRow 9 @{ seq = [long]30; op = 'MOVE_ABS' } 'DONE' ''
    Check ((([long]$rowDone.ticket) -eq 9) -and ([string]$rowDone.state -ceq 'DONE') -and ([long]$rowDone.seq -eq 30) -and ([string]$rowDone.outcome -ceq 'done: DONE_SEQ reached the SEQ, the axis DONE bit is set and ABORTED is clear')) '(5) the DONE row: the ticket, the DONE state, its seq and the outcome text'
    Check ([string](New-HeadPlcTicketRow 7 $tkX 'REFUSED' '').outcome -ceq 'refused: no reason given') '(5) a REFUSED row with no reason says so'
    Check ([string](New-HeadPlcTicketRow 7 $tkX 'REFUSED' 'busy').why -ceq 'busy') '(5) a REFUSED row carries its reason'
    Check ([string](New-HeadPlcTicketRow 7 $tkX 'EXPIRED' '').outcome -ceq 'expired: queued past the sidecar bound, reported by the sidecar as never sent') '(5) an EXPIRED row says what the sidecar reported'
    Check (($null -eq (New-HeadPlcTicketRow 7 $tkX 'DROPPED' 'stop')) -and ($null -eq (New-HeadPlcTicketRow 7 $tkX 'ACKED' ''))) '(5) no row for DROPPED or ACKED'
    # Step S9d: a LOST row takes the outcome the caller puts on the ticket, and reads lost: unknown when the ticket has none. The S9b restart
    # rows keep their own writer, so they do not pass through here.
    Check (([string](New-HeadPlcTicketRow 7 @{ seq = [long]-1; op = 'MOVE_REL'; outcome = 'lost: unknown' } 'LOST' 'unconfirmed').outcome -ceq 'lost: unknown') -and ([string](New-HeadPlcTicketRow 7 $tkX 'LOST' 'unconfirmed').outcome -ceq 'lost: unknown') -and ([string](New-HeadPlcTicketRow 7 @{ seq = [long]-1; op = 'MOVE_REL'; outcome = 'lost: consumed' } 'LOST' 'x').outcome -ceq 'lost: consumed')) '(5) S9d: a LOST row takes the outcome the caller gives, and reads lost: unknown when it gives none'
    Check ([string](New-HeadPlcTicketRow 7 $tkX 'LOST' 'unconfirmed').why -ceq 'unconfirmed') '(5) S9d: a LOST row carries the reason the sidecar gave'
    Check ([string](New-HeadPlcTicketRow 7 $tkX 'REFUSED' 'late' $true).outcome -ceq 'refused_after_done: late') '(5) S9d: a REFUSED row after a DONE is labelled refused_after_done'
    Check ([string](New-HeadPlcTicketRow 7 $tkX 'EXPIRED' '' $true).outcome -ceq 'expired_after_done: queued past the sidecar bound, reported by the sidecar as never sent') '(5) S9d: an EXPIRED row after a DONE is labelled expired_after_done'
    Check ([string](New-HeadPlcTicketRow 9 @{ seq = [long]30; op = 'MOVE_ABS' } 'DONE' 'sidecar').outcome -ceq 'done: the sidecar reported DONE, and the host did not check the DONE rule of section 2.4 for it') '(5) S9d: a DONE row from a RES st=DONE names the sidecar as its source'

    # ---- the DONE sweep queues one row per ticket, and a valve ticket none
    $script:headLink = New-LinkS9c 0
    $hl = $script:headLink
    $tkD = @{ id = 9; kind = 'move'; op = 'MOVE_ABS'; state = 'ACKED'; seq = [long]100; axes = @(2); journaled = $false; why = '' }
    $hl.tickets['9'] = $tkD
    $hl.tickets['10'] = @{ id = 10; kind = 'valve'; op = 'VALVE_SET'; state = 'ACKED'; seq = [long]101; axes = @(); journaled = $false; why = '' }
    $movedS = Update-HeadPlcDone $hl.tickets $okFields9c $hl
    Check (($movedS -eq 1) -and ($hl.journal.Count -eq 1)) '(5) DONE sweep: one move ticket moves and queues one row, and the valve ticket queues none'
    Check ((([long]$hl.journal[0].ticket) -eq 9) -and ([string]$hl.journal[0].op -ceq 'MOVE_ABS') -and ([long]$hl.journal[0].seq -eq 100) -and ([string]$hl.journal[0].state -ceq 'DONE')) '(5) the DONE row names the ticket, its op, its seq and the DONE state'
    Check ([bool]$tkD.journaled) '(5) the moved ticket carries its journaled mark'
    $movedS2 = Update-HeadPlcDone $hl.tickets $okFields9c $hl
    Check (($movedS2 -eq 0) -and ($hl.journal.Count -eq 1)) '(5) one row per ticket: a DONE ticket is not moved again and queues no second row'
    Check ((-not (Add-HeadPlcTicketRow $hl 9 $tkD 'REFUSED' 'busy')) -and ($hl.journal.Count -eq 1)) '(5) one row per ticket: a journaled ticket takes no second row, whatever its state'

    # ---- a REQ write that the socket refuses is a REFUSED row; a refusal before the write is not
    $script:sendAnswer = 'would_block'
    $script:headLink = New-LinkS9c 4
    $hlW = $script:headLink
    $rW = Submit-HeadPlcLine 'op=MOVE_REL ax=2 tgt=50 spd=1000 acc=20000 want=Z' 'MOVE_REL'
    Check ((-not $rW.ok) -and ([string]$rW.why -ceq 'would_block') -and ([bool]$hlW.lost)) '(5) a REQ write that would block is REFUSED with its result, and the link is marked lost'
    Check (($hlW.journal.Count -eq 1) -and ([long]$hlW.journal[0].ticket -eq 5) -and ([string]$hlW.journal[0].outcome -ceq 'refused: would_block') -and ([string]$hlW.journal[0].op -ceq 'MOVE_REL') -and ([long]$hlW.journal[0].seq -eq -1)) '(5) the failed write queues one REFUSED row: ticket 5, outcome refused: would_block, op MOVE_REL, seq -1 (none)'
    $script:sendAnswer = 'short_write'
    $script:headLink = New-LinkS9c 0
    $hlS = $script:headLink
    [void](Submit-HeadPlcLine 'op=VALVE_SET mask=1 value=1' 'VALVE_SET')
    Check (($hlS.journal.Count -eq 1) -and ([string]$hlS.journal[0].outcome -ceq 'refused: short_write')) '(5) a short write is REFUSED too: refused: short_write'
    $script:sendAnswer = ''
    $script:headLink = New-LinkS9c 0
    $hlNL = $script:headLink
    $hlNL.sock = $null
    $rNL = Submit-HeadPlcLine 'op=VALVE_SET mask=1 value=1' 'VALVE_SET'
    Check (([string]$rNL.why -ceq 'no_link') -and ($hlNL.journal.Count -eq 0)) '(5) no_link is answered to the caller and is not journaled'
    $hlNL.sock = 'stub'
    $rBB = Submit-HeadPlcLine 'op=bad;body' 'MOVE_ABS'
    Check (([string]$rBB.why -ceq 'bad_body') -and ($hlNL.journal.Count -eq 0)) '(5) bad_body is answered to the caller and is not journaled'
    $hlOk = New-LinkS9c 0
    $script:headLink = $hlOk
    $rOk = Submit-HeadPlcOp (New-HeadPlcValveOp 1 $true)
    Check (($rOk.ok) -and ($hlOk.journal.Count -eq 0) -and ([string]$hlOk.tickets['1'].state -ceq 'SUBMITTED') -and ([string]$hlOk.tickets['1'].op -ceq 'VALVE_SET')) '(5) a written REQ queues no row, and its ticket keeps its op'

    # ---- the sidecar's RES lines: REFUSED and EXPIRED are queued with the ticket's op; DROPPED is not; a second end queues nothing
    $script:headLink = New-LinkS9c 0
    $hlRes = $script:headLink
    [void](Submit-HeadPlcLine 'op=MOVE_ABS ax=2 tgt=50 spd=1000 acc=20000 want=Z' 'MOVE_ABS')
    [void](Submit-HeadPlcLine 'op=MOVE_ABS ax=2 tgt=60 spd=1000 acc=20000 want=Z' 'MOVE_ABS')
    [void](Submit-HeadPlcLine 'op=MOVE_ABS ax=2 tgt=70 spd=1000 acc=20000 want=Z' 'MOVE_ABS')
    $resA = Set-HeadPlcLinkLine $hlRes 'RES id=1 st=REFUSED why=busy' 0.0
    Check ((($resA -ceq 'RES')) -and ($hlRes.journal.Count -eq 1) -and ([string]$hlRes.journal[0].outcome -ceq 'refused: busy') -and ([string]$hlRes.journal[0].op -ceq 'MOVE_ABS') -and ([string]$hlRes.tickets['1'].state -ceq 'REFUSED')) '(5) RES st=REFUSED why=busy: one REFUSED row, with the op of the ticket and outcome refused: busy'
    $resB = Set-HeadPlcLinkLine $hlRes 'RES id=2 st=DROPPED why=stop' 0.0
    Check ((($resB -ceq 'RES')) -and ($hlRes.journal.Count -eq 1) -and ([string]$hlRes.tickets['2'].state -ceq 'DROPPED')) '(5) RES st=DROPPED: the ticket is DROPPED and no row is queued'
    $resC = Set-HeadPlcLinkLine $hlRes 'RES id=3 st=EXPIRED' 0.0
    Check ((($resC -ceq 'RES')) -and ($hlRes.journal.Count -eq 2) -and ([string]$hlRes.journal[1].outcome -ceq 'expired: queued past the sidecar bound, reported by the sidecar as never sent') -and ([long]$hlRes.journal[1].seq -eq -1)) '(5) RES st=EXPIRED: one EXPIRED row, with seq -1 (none)'
    $resD = Set-HeadPlcLinkLine $hlRes 'RES id=1 st=REFUSED why=again' 0.0
    Check (($hlRes.journal.Count -eq 2) -and ([string]$hlRes.tickets['1'].why -ceq 'busy')) '(5) a second end for an ended ticket queues nothing, and keeps the first reason'
    [void](Submit-HeadPlcLine 'op=MOVE_ABS ax=2 tgt=80 spd=1000 acc=20000 want=Z' 'MOVE_ABS')
    $hlRes.tickets['4'].kind = 'move'
    $hlRes.tickets['4'].state = 'ACKED'
    $hlRes.tickets['4'].seq = [long]100
    $hlRes.tickets['4'].axes = @(2)
    [void](Update-HeadPlcDone $hlRes.tickets $okFields9c $hlRes)
    Check (($hlRes.journal.Count -eq 3) -and ([string]$hlRes.journal[2].state -ceq 'DONE')) '(5) the sweep queues the DONE row of ticket 4 after the REFUSED and EXPIRED rows'
    [void](Set-HeadPlcLinkLine $hlRes 'RES id=4 st=REFUSED why=late' 0.0)
    # Step S9d (departure 4, changed from "queues no second row"): a REFUSED that moves a ticket from its DONE row queues one labelled row.
    Check (($hlRes.journal.Count -eq 4) -and ([string]$hlRes.journal[3].outcome -ceq 'refused_after_done: late') -and ([string]$hlRes.tickets['4'].state -ceq 'REFUSED')) '(5) S9d: a REFUSED that follows the DONE row of ticket 4 queues one labelled row, and the state is REFUSED'
    [void](Set-HeadPlcLinkLine $hlRes 'RES id=4 st=REFUSED why=again' 0.0)
    Check (($hlRes.journal.Count -eq 4) -and ([string]$hlRes.tickets['4'].why -ceq 'late')) '(5) S9d: a repeated end after the labelled row queues nothing, and keeps the first reason'

    # ---- the tick: the queue is written in the order it was queued, and a later tick writes nothing more
    $script:journalRows = @()
    $script:s9cEnter = @()
    $script:headLink = New-LinkS9c 10
    $hlT = $script:headLink
    $hlT.st = @{ fields = @{ done_seq = '30'; done = '4'; aborted = '0'; cv = '0'; z = '0:0:0:0:0:0:0:0'; r = '0:0:0:0:0:0:0:0' }; ageMs = 0.0; recvMs = 0.0 }
    $hlT.tickets['9'] = @{ id = 9; kind = 'move'; op = 'MOVE_ABS'; state = 'ACKED'; seq = [long]30; axes = @(2); journaled = $false; why = '' }
    $script:sendAnswer = 'busy'
    [void](Submit-HeadPlcOp (New-HeadPlcValveOp 1 $true))
    $script:sendAnswer = ''
    Check ((([string]$hlT.tickets['11'].state) -ceq 'REFUSED') -and ($hlT.journal.Count -eq 1)) '(5) the valve ticket 11 is REFUSED by a busy write and queued once, before the tick'
    $hlT.sock = $null
    Update-HeadPlcLink
    $tickRows = Get-S9cRows
    Check ($tickRows.Count -eq 2) ('(5) the tick writes the two queued rows (found ' + $tickRows.Count + ')')
    if ($tickRows.Count -eq 2) {
        Check ([string]$tickRows[0][1] -ceq 'head PLC ticket 11: refused: busy (op VALVE_SET, seq none)') '(5) the first row written is the REFUSED one of ticket 11, which was queued first'
        Check ([string]$tickRows[1][1] -ceq 'head PLC ticket 9: done: DONE_SEQ reached the SEQ, the axis DONE bit is set and ABORTED is clear (op MOVE_ABS, seq 30)') '(5) the second row written is the DONE row of ticket 9, from the sweep of the same tick'
        Check ([long]$tickRows[0][2].ticket -eq 11) '(5) the row data is the row itself (ticket 11)'
    }
    Check ($hlT.journal.Count -eq 0) '(5) the queue is empty after the tick'
    Update-HeadPlcLink
    Check ((Get-S9cRows).Count -eq 2) '(5) a later tick writes no second row'

    # ---- step S9d: a RES st=DONE queues its DONE row once, and the sweep does not queue it again
    $script:headLink = New-LinkS9c 0
    $hlD = $script:headLink
    $hlD.tickets['30'] = @{ id = 30; kind = 'move'; op = 'MOVE_ABS'; state = 'ACKED'; seq = [long]50; axes = @(2); journaled = $false; why = ''; outcome = '' }
    $rD1 = Set-HeadPlcLinkLine $hlD 'RES id=30 st=DONE' 0.0
    Check ((($rD1 -ceq 'RES')) -and ($hlD.journal.Count -eq 1) -and ([string]$hlD.journal[0].state -ceq 'DONE') -and ([string]$hlD.journal[0].op -ceq 'MOVE_ABS') -and ([long]$hlD.journal[0].seq -eq 50) -and ([long]$hlD.journal[0].ticket -eq 30) -and ([string]$hlD.journal[0].outcome -ceq 'done: the sidecar reported DONE, and the host did not check the DONE rule of section 2.4 for it') -and ([string]$hlD.tickets['30'].state -ceq 'DONE')) '(5) S9d: RES st=DONE moves the ticket to DONE and queues one DONE row, which names the sidecar as its source'
    [void](Set-HeadPlcLinkLine $hlD 'RES id=30 st=DONE' 0.0)
    Check ($hlD.journal.Count -eq 1) '(5) S9d: a second RES st=DONE for the same ticket queues no row'
    $movedD = Update-HeadPlcDone $hlD.tickets $okFields9c $hlD
    Check (($movedD -eq 0) -and ($hlD.journal.Count -eq 1)) '(5) S9d: the DONE sweep then moves nothing and queues nothing for that ticket'

    # ---- step S9d: a RES st=LOST queues one LOST row with the reason the sidecar gave; a second end queues nothing
    $hlD.tickets['31'] = @{ id = 31; kind = 'move'; op = 'MOVE_REL'; state = 'QUEUED'; seq = [long]-1; axes = @(2); journaled = $false; why = ''; outcome = '' }
    $hlD.tickets['32'] = @{ id = 32; kind = 'move'; op = 'MOVE_REL'; state = 'ACKED'; seq = [long]60; axes = @(2); journaled = $false; why = ''; outcome = '' }
    $rL1 = Set-HeadPlcLinkLine $hlD 'RES id=31 st=LOST why=unconfirmed outcome=unknown' 0.0
    Check ((($rL1 -ceq 'RES')) -and ($hlD.journal.Count -eq 2) -and ([string]$hlD.journal[1].state -ceq 'LOST') -and ([string]$hlD.journal[1].why -ceq 'unconfirmed') -and ([string]$hlD.journal[1].outcome -ceq 'lost: unknown') -and ([long]$hlD.journal[1].ticket -eq 31) -and ([string]$hlD.journal[1].op -ceq 'MOVE_REL') -and ([long]$hlD.journal[1].seq -eq -1) -and ([string]$hlD.tickets['31'].state -ceq 'LOST')) '(5) S9d: RES st=LOST queues one LOST row, carrying the sidecar why and the outcome lost: unknown'
    [void](Set-HeadPlcLinkLine $hlD 'RES id=32 st=LOST why=exception outcome=unknown' 0.0)
    Check (($hlD.journal.Count -eq 3) -and ([string]$hlD.journal[2].why -ceq 'exception') -and ([string]$hlD.journal[2].outcome -ceq 'lost: unknown') -and ([long]$hlD.journal[2].seq -eq 60)) '(5) S9d: a LOST from a settle that raised carries its why exception and its seq'
    [void](Set-HeadPlcLinkLine $hlD 'RES id=31 st=LOST why=exception outcome=unknown' 0.0)
    Check (($hlD.journal.Count -eq 3) -and ([string]$hlD.tickets['31'].why -ceq 'unconfirmed')) '(5) S9d: a second end of a LOST ticket queues nothing, and keeps the first reason'
    $hlD.tickets['33'] = @{ id = 33; kind = 'move'; op = 'MOVE_REL'; state = 'ACKED'; seq = [long]61; axes = @(2); journaled = $false; why = ''; outcome = '' }
    [void](Set-HeadPlcLinkLine $hlD 'RES id=33 st=DROPPED why=stop' 0.0)
    Check ((([string]$hlD.tickets['33'].state) -ceq 'DROPPED') -and ($hlD.journal.Count -eq 3)) '(5) S9d: RES st=DROPPED from ACKED ends the ticket and queues no row'

    # ---- step S9d: a ticket has one row, whichever path ends it first (the restart's rows are written by the tick, not queued)
    $hlR2 = New-LinkS9c 0
    $hlR2.tickets['40'] = @{ id = 40; kind = 'move'; op = 'MOVE_REL'; state = 'WRITING'; seq = [long]-1; axes = @(2); journaled = $false; why = ''; outcome = ''; result = '' }
    $hlR2.restart = @{ fields = @{ boot = '3'; lost = '7'; lost_outcome = 'written_not_consumed' }; atMs = 0.0; handled = $false }
    $rowsR2 = @(Set-HeadPlcRestartLoss $hlR2.restart $hlR2.tickets)
    Check (($rowsR2.Count -eq 1) -and ([bool]$hlR2.tickets['40'].journaled) -and ([string]$hlR2.tickets['40'].state -ceq 'LOST')) '(5) S9d: the restart takes its one WRITING ticket once, and marks it journaled'
    [void](Set-HeadPlcLinkLine $hlR2 'RES id=40 st=LOST why=unconfirmed outcome=unknown' 0.0)
    Check (($hlR2.journal.Count -eq 0) -and (-not (Add-HeadPlcTicketRow $hlR2 40 $hlR2.tickets['40'] 'LOST' 'x'))) '(5) S9d: a RES st=LOST for a ticket the restart took queues no row, and no second writer adds one'
    $hlR3 = New-LinkS9c 0
    $hlR3.tickets['41'] = @{ id = 41; kind = 'move'; op = 'MOVE_REL'; state = 'ACKED'; seq = [long]9; axes = @(2); journaled = $false; why = ''; outcome = ''; result = '' }
    [void](Set-HeadPlcLinkLine $hlR3 'RES id=41 st=LOST why=unconfirmed outcome=unknown' 0.0)
    $hlR3.restart = @{ fields = @{ boot = '3'; lost = '9'; lost_outcome = 'consumed'; ack = 'ACCEPTED' }; atMs = 0.0; handled = $false }
    $rowsR3 = @(Set-HeadPlcRestartLoss $hlR3.restart $hlR3.tickets)
    Check (($rowsR3.Count -eq 0) -and ($hlR3.journal.Count -eq 1)) '(5) S9d: a ticket that a RES st=LOST already ended is not taken again by the restart, and keeps its one row'

    # ---- step S9d: a REFUSED or EXPIRED that follows a DONE queues one labelled row after the DONE row; no other end does
    $hlA = New-LinkS9c 0
    $hlA.tickets['50'] = @{ id = 50; kind = 'move'; op = 'MOVE_ABS'; state = 'ACKED'; seq = [long]100; axes = @(2); journaled = $false; why = ''; outcome = '' }
    [void](Update-HeadPlcDone $hlA.tickets $okFields9c $hlA)
    Check (($hlA.journal.Count -eq 1) -and ([string]$hlA.tickets['50'].state -ceq 'DONE')) '(5) S9d: the sweep queues the DONE row of ticket 50, as before'
    [void](Set-HeadPlcLinkLine $hlA 'RES id=50 st=REFUSED why=late' 0.0)
    Check ((([string]$hlA.tickets['50'].state) -ceq 'REFUSED') -and ($hlA.journal.Count -eq 2) -and ([string]$hlA.journal[0].state -ceq 'DONE') -and ([string]$hlA.journal[1].state -ceq 'REFUSED') -and ([string]$hlA.journal[1].outcome -ceq 'refused_after_done: late') -and ([string]$hlA.journal[1].why -ceq 'late') -and ([long]$hlA.journal[1].ticket -eq 50)) '(5) S9d: a DONE followed by RES st=REFUSED leaves the state REFUSED and queues exactly two rows, the second labelled refused_after_done'
    [void](Set-HeadPlcLinkLine $hlA 'RES id=50 st=REFUSED why=again' 0.0)
    [void](Set-HeadPlcLinkLine $hlA 'RES id=50 st=EXPIRED' 0.0)
    Check (($hlA.journal.Count -eq 2) -and ([string]$hlA.tickets['50'].why -ceq 'late') -and ([string]$hlA.tickets['50'].state -ceq 'REFUSED')) '(5) S9d: later ends of a REFUSED ticket queue nothing, and keep the state and the first reason'

    $hlB = New-LinkS9c 0
    $hlB.tickets['51'] = @{ id = 51; kind = 'move'; op = 'MOVE_ABS'; state = 'ACKED'; seq = [long]100; axes = @(2); journaled = $false; why = ''; outcome = '' }
    [void](Update-HeadPlcDone $hlB.tickets $okFields9c $hlB)
    [void](Set-HeadPlcLinkLine $hlB 'RES id=51 st=EXPIRED' 0.0)
    Check ((([string]$hlB.tickets['51'].state) -ceq 'EXPIRED') -and ($hlB.journal.Count -eq 2) -and ([string]$hlB.journal[1].outcome -ceq 'expired_after_done: queued past the sidecar bound, reported by the sidecar as never sent')) '(5) S9d: a DONE followed by RES st=EXPIRED queues one labelled EXPIRED row'

    $hlC = New-LinkS9c 0
    $hlC.tickets['52'] = @{ id = 52; kind = 'move'; op = 'MOVE_ABS'; state = 'ACKED'; seq = [long]100; axes = @(2); journaled = $false; why = ''; outcome = '' }
    [void](Set-HeadPlcLinkLine $hlC 'RES id=52 st=REFUSED why=busy' 0.0)
    Check (($hlC.journal.Count -eq 1) -and ([string]$hlC.journal[0].outcome -ceq 'refused: busy')) '(5) S9d: a REFUSED that does not follow a DONE queues one unlabelled row'

    # ---- step S9d, OPEN (departure 7), pinned as found: a LOST or a DROPPED that follows a DONE moves the state and queues no row
    $hlO = New-LinkS9c 0
    $hlO.tickets['53'] = @{ id = 53; kind = 'move'; op = 'MOVE_ABS'; state = 'ACKED'; seq = [long]100; axes = @(2); journaled = $false; why = ''; outcome = '' }
    $hlO.tickets['54'] = @{ id = 54; kind = 'move'; op = 'MOVE_ABS'; state = 'ACKED'; seq = [long]100; axes = @(2); journaled = $false; why = ''; outcome = '' }
    [void](Update-HeadPlcDone $hlO.tickets $okFields9c $hlO)
    [void](Set-HeadPlcLinkLine $hlO 'RES id=53 st=LOST why=unconfirmed outcome=unknown' 0.0)
    [void](Set-HeadPlcLinkLine $hlO 'RES id=54 st=DROPPED why=stop' 0.0)
    Check ((([string]$hlO.tickets['53'].state) -ceq 'LOST') -and (([string]$hlO.tickets['54'].state) -ceq 'DROPPED') -and ($hlO.journal.Count -eq 2)) '(5) S9d, OPEN: a LOST or a DROPPED that follows a DONE moves the state and queues no row (the DONE rows of the sweep stay the only record)'

    # ---- step S9d: the tick writes the LOST row and the sidecar DONE row, in the order they were queued
    $script:journalRows = @()
    $script:headLink = New-LinkS9c 0
    $hlW9 = $script:headLink
    $hlW9.tickets['60'] = @{ id = 60; kind = 'move'; op = 'MOVE_REL'; state = 'QUEUED'; seq = [long]-1; axes = @(2); journaled = $false; why = ''; outcome = '' }
    $hlW9.tickets['61'] = @{ id = 61; kind = 'move'; op = 'MOVE_ABS'; state = 'ACKED'; seq = [long]70; axes = @(2); journaled = $false; why = ''; outcome = '' }
    [void](Set-HeadPlcLinkLine $hlW9 'RES id=60 st=LOST why=unconfirmed outcome=unknown' 0.0)
    [void](Set-HeadPlcLinkLine $hlW9 'RES id=61 st=DONE' 0.0)
    Apply-HeadPlcTicketRows
    $w9 = Get-S9cRows
    Check (($w9.Count -eq 2) -and ([string]$w9[0][1] -ceq 'head PLC ticket 60: lost: unknown (op MOVE_REL, seq none)') -and ([string]$w9[1][1] -ceq 'head PLC ticket 61: done: the sidecar reported DONE, and the host did not check the DONE rule of section 2.4 for it (op MOVE_ABS, seq 70)')) '(5) S9d: the tick writes the LOST row and the sidecar DONE row, in the order they were queued'
    Check ($hlW9.journal.Count -eq 0) '(5) S9d: the queue is empty after the write'

    # ---- under vendor-udp the tick writes nothing and drains nothing
    $script:headBackend = 'vendor-udp'
    $hlV = New-LinkS9c 0
    [void]$hlV.journal.Add(@{ ticket = 1; op = 'MOVE_ABS'; seq = [long]-1; state = 'REFUSED'; why = 'x'; outcome = 'refused: x'; result = '' })
    $script:headLink = $hlV
    $script:journalRows = @()
    Apply-HeadPlcTicketRows
    Update-HeadPlcLink
    Check (((Get-S9cRows).Count -eq 0) -and ($hlV.journal.Count -eq 1)) '(5) under vendor-udp the tick writes no head.plc_ticket row and leaves the queue as it is'
    $script:headBackend = 'plc-sim'
}
catch {
    'FAIL  (5) the S9c checks threw: ' + $_.Exception.Message + ' at ' + [string]$_.InvocationInfo.ScriptLineNumber
    $fails = $fails + 1
}

"failures: $fails"
if ($fails -gt 0) { exit 1 }
exit 0
