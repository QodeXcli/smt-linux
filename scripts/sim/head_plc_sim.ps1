# scripts/sim/head_plc_sim.ps1 - the fake head PLC sidecar on machine_sim's model clock (step S12b, docs/HEAD-BACKEND.md sections 2.3 to 2.5, 5.1
# and 9.3; docs/SAFETY-RESIDUALS.md, 2026-11-04, step S12b).
#
# NOT A TEST and not part of the server: a test dot-sources it AFTER the server's functions, headplc.ps1 and scripts/sim/machine_sim.ps1, so that the
# two HL1 functions below replace the server's socket I/O, the way machine_sim replaces Send-Head-Udp. It is IN-PROCESS: no socket, no child process,
# no thread, no real time. Its clock is machine_sim's ([MachineSim]::Now, which every Start-Sleep and every ZMC call advances), and it is stepped on every
# 5 ms step of that model ([MachineSim]::OnStep, chained). It answers in the sidecar's own words, and every answer goes through the server's REAL
# parser (Set-HeadPlcLinkLine), so the server's ticket state machine, its DONE sweep over ST and its token code are the code under test.
#
#   - REQ: SUBMITTED and QUEUED at receipt, WRITING after one in-flight poll (50 ms), ACKED (with a SEQ) one poll later, the writes one at a time,
#     in the order received (the section 2.5 table: poll 50 ms while a ticket is in flight, 100 ms otherwise, ack_wait 250 ms, queue age 5 s). A move is
#     NEVER written DONE by this file: it is DONE only through the ST fields (done_seq, the done and aborted masks), as section 2.4 says.
#   - Injections: REFUSE the next REQ (with a why), let the next one EXPIRE, let the next one go LOST, go SILENT (no line at all, so ST goes stale),
#     latch the PLC, set a fault, change BOOT_COUNT, present a LINK contract mismatch, and a BROKEN arbiter (G granted with a Z down) for the drag proof only.
#   - TOK: GRANT or DENY in the real arbiter's refusal order (no_link, stale_st, lease, fault, z_queued, z_inflight, r8_undeclared, z_not_up), judged on
#     the fake's own last status snapshot and the last LEASE. REL: releases only on the current gepoch with idle=1. LEASE: takes fit and r8ok.
#     STOPPED: revokes G and empties the ledger. A Z REQ carries want=Z and is refused why=token while G is held.
#   - ST: per-axis Z and R counts (the Z count is negative down, 100 counts per mm), with cv, busy, done, aborted, done_seq, valve_cmd and valve_state.
#   - The count mirror: when ITS PLC starts a Z move (at ACKED), the physical lift model (MachineSim.SetLift) moves over the same trapezoid time, so
#     machine_sim's monitors see it. Under this file machine_sim's head model receives NO frame (HeadFrames stays where it was at Install-HeadPlcSim).
#     Valves are not mirrored into the physical model, and no part is modelled under a head PLC backend.
#
# WARNING This is the AUTHOR'S MODEL of the sidecar and of the PLC behind it, built from the same reading of docs/HEAD-BACKEND.md as the server, as
# machine_sim.ps1's header says it is the author's model of the machine. It is NOT head_link_service.py and it is not the PLC: it implements only what
# the tests need, its delays are the design's table and not a measurement, and the PLC it plays is always armed (the PLC arm sequence is not written; the
# world is brought up under vendor-udp and switched, see docs/SAFETY-RESIDUALS.md, step S12b). A test that passes against it shows that the host does what
# it is written to do against that model. It measures nothing about the PLC, a lift or a nozzle, and it is not a safety function. The standing residuals
# are unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; no controller or
# drive enforces a travel limit; racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is
# unproven; residual 8 (a stop accepted by two of three controllers) is open. Not verified: Windows PowerShell 5.1.
#
# Nothing here opens a socket, pings an address or touches the network.

$script:hpsim = $null

function ConvertFrom-HpLine([string]$line) {
    $parts = @($line.Trim() -split ' ' | Where-Object { $_ -ne '' })
    $f = @{}
    for ($i = 1; $i -lt $parts.Count; $i++) {
        $p = [string]$parts[$i]
        $eq = $p.IndexOf('=')
        if ($eq -gt 0) { $f[$p.Substring(0, $eq)] = $p.Substring($eq + 1) }
    }
    return @{ verb = [string]$parts[0]; f = $f }
}

function ConvertTo-HpLong([string]$text, [long]$default = 0) {
    $v = [long]0
    if ([long]::TryParse($text, [System.Globalization.NumberStyles]::Integer, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { return $v }
    return $default
}

function ConvertTo-HpLongList([string]$text) {
    $out = @()
    if ($null -eq $text -or $text -eq '') { return $out }
    foreach ($p in ($text -split ':')) { $out += (ConvertTo-HpLong ([string]$p)) }
    return $out
}

# The time a move of delta counts takes at speed spd (counts per s) and acceleration acc (counts per s^2), in ms: a trapezoid, or a triangle when the
# move is too short to reach speed.
function Get-HpMoveMs([double]$delta, [double]$spd, [double]$acc) {
    $d = [Math]::Abs($delta)
    if ($d -le 0.0 -or $spd -le 0.0 -or $acc -le 0.0) { return 0.0 }
    $ta = $spd / $acc
    $da = 0.5 * $acc * $ta * $ta
    $t = 0.0
    if ($d -ge (2.0 * $da)) { $t = 2.0 * $ta + ($d - 2.0 * $da) / $spd } else { $t = 2.0 * [Math]::Sqrt($d / $acc) }
    return (1000.0 * $t)
}

# Starts the fake: the head link is made afresh with a socket stand-in, the backend is switched to plc-sim, the PLC config is set, the state the PLC arm
# sequence and the Reset declaration would leave (all counts valid at 0, ARMED, r8 declared) is taken as the start, and the model's head frame count is
# noted. The caller has brought the world up under vendor-udp before this (Reset-SimWorld); frames after this call go to the PLC and not to the head model.
# Options: zPpm (the PLC's counts per mm, default 100), zSpeed, zAccel, rSpeed, rAccel, r8Declared (default true), boot (BOOT_COUNT, default 1).
function Install-HeadPlcSim([hashtable]$o = @{}) {
    if ($null -eq $o) { $o = @{} }
    # The backstop in Zmc-Exec tests every command against the server's motion-verb pattern, and an unset pattern matches EVERY command: the caller
    # loads that assignment from the server first (Get-ServerAssignText $srv @('script:gantryMotionVerbPattern')), as the interlock tests do.
    if ([string]::IsNullOrEmpty([string]$script:gantryMotionVerbPattern)) { throw 'load the server assignment gantryMotionVerbPattern before Install-HeadPlcSim' }
    $zPpm = 100
    if ($o.ContainsKey('zPpm')) { $zPpm = $o.zPpm }
    $zSpeed = 1000; $zAccel = 20000; $rSpeed = 5900; $rAccel = 118000
    if ($o.ContainsKey('zSpeed')) { $zSpeed = $o.zSpeed }
    if ($o.ContainsKey('zAccel')) { $zAccel = $o.zAccel }
    if ($o.ContainsKey('rSpeed')) { $rSpeed = $o.rSpeed }
    if ($o.ContainsKey('rAccel')) { $rAccel = $o.rAccel }
    $boot = 1
    if ($o.ContainsKey('boot')) { $boot = [long]$o.boot }
    $script:headBackend = 'plc-sim'
    $script:headPlcCfg = ConvertFrom-Json -InputObject ('{"host":"127.0.0.1","port":1502,"z_pulses_per_mm":' + [string]$zPpm + ',"r_pulses_per_deg":100,"z_unknown_raise_max_mm":2,"gantry_settle_ms":150,"motion":{"z_speed":' + [string]$zSpeed + ',"z_accel":' + [string]$zAccel + ',"r_speed":' + [string]$rSpeed + ',"r_accel":' + [string]$rAccel + '}}')
    $script:headPlcR8Declared = $true
    if ($o.ContainsKey('r8Declared')) { $script:headPlcR8Declared = [bool]$o.r8Declared }
    $script:headPlcBootAck = $null
    $script:headPlcResetCause = ''
    $script:headPlcResetText = ''
    $script:headPlcZTicket = @{}
    $script:gantryToken = @{ held = $false; gepoch = [long]0; tokId = [long]0; tokSentStops = [long]0; stops = [long]0; grantMs = [double]-1.0; orphan = [long]-1; lastDenyWhy = '' }
    $script:gantryLastMoveMs = [double]-1.0
    $hl = New-HeadLinkState
    $hl.sock = [pscustomobject]@{ sim = $true }
    $hl.mainTid = [int][Threading.Thread]::CurrentThread.ManagedThreadId
    $hl.sup.status = 'up'
    $script:headLink = $hl
    $now = [double][MachineSim]::Now
    $counts = New-Object 'long[]' 16
    $cv = New-Object 'bool[]' 16
    for ($a = 0; $a -lt 16; $a++) { $cv[$a] = $true }
    $script:hpsim = @{
        out = (New-Object System.Collections.ArrayList)
        outLog = (New-Object System.Collections.ArrayList)
        reqLog = (New-Object System.Collections.ArrayList)
        rxLog = (New-Object System.Collections.ArrayList)
        rxAt = (New-Object System.Collections.ArrayList)
        tickets = (New-Object System.Collections.ArrayList)
        moves = (New-Object System.Collections.ArrayList)
        cmds = (New-Object System.Collections.ArrayList)
        ledger = @{}
        zPpm = [double]$zPpm
        counts = $counts
        cv = $cv
        doneBit = (New-Object 'bool[]' 16)
        seq = [long]0
        writerFreeAt = $now
        nextPollAt = $now
        pollSeq = [long]0
        stSentSeq = [long]0
        snap = $null
        snapAt = $null
        snapFault = $false
        leaseAt = $null
        fit = 255
        r8ok = $false
        held = $false
        gepoch = [long]0
        linkUp = $true
        state = 'ARMED'
        cause = 'NONE'
        fault = [long]0
        fcode = [long]0
        boot = [long]$boot
        epoch = [long]1
        valveCmd = [long]0
        valveState = [long]0
        silent = $false
        refuseNext = $null
        expireNext = $false
        lostNext = $false
        brokenArbiter = $false
        mirror = $true
        expireAfterMs = 5000.0
        writeMs = 50.0
        ackMs = 50.0
        headFramesAtInstall = [long][MachineSim]::HeadFrames
        unhandled = (New-Object System.Collections.ArrayList)
        prevOnStep = [MachineSim]::OnStep
    }
    [void]$script:hpsim.out.Add('LINK st=up ack_seq=0 mb_seq=0')
    [MachineSim]::OnStep = [Action]{ if ($null -ne $script:hpsim.prevOnStep) { $script:hpsim.prevOnStep.Invoke() }; Step-HeadPlcSim }
}

# Back to the vendor backend, with the fake gone: Reset-SimWorld brings a world up under vendor-udp (the PLC arm sequence is not written), and it does
# not reset the backend itself, so a test that makes a second world calls this first. Nothing is sent.
function Remove-HeadPlcSim {
    $script:headBackend = 'vendor-udp'
    $script:headBackendWhy = ''
    $script:hpsim = $null
    $script:headLink = New-HeadLinkState
    $script:gantryToken = @{ held = $false; gepoch = [long]0; tokId = [long]0; tokSentStops = [long]0; stops = [long]0; grantMs = [double]-1.0; orphan = [long]-1; lastDenyWhy = '' }
    $script:headPlcZTicket = @{}
    $script:headPlcBootAck = $null
    $script:headPlcResetCause = ''
    $script:headPlcResetText = ''
}

# The head model's frames since Install-HeadPlcSim: zero under a head PLC backend, or the vendor path was reached.
function Get-HeadPlcSimHeadFrames { return ([long][MachineSim]::HeadFrames - [long]$script:hpsim.headFramesAtInstall) }

# What the server sent, one line each, in order (the REQ, TOK, REL, LEASE and STOPPED lines), and the REQs as records (id, op, ax, tgt, want, at).
function Get-HeadPlcSimRx { return @($script:hpsim.rxLog.ToArray()) }
# The model time each of those lines was received at, in the same order.
function Get-HeadPlcSimRxAt { return @($script:hpsim.rxAt.ToArray()) }
function Get-HeadPlcSimReqs { return @($script:hpsim.reqLog.ToArray()) }

# Every line the fake wrote, in order, with the model time it was written at (the ST lines are not in this log: they are one slot, written at read time).
function Get-HeadPlcSimOutLog { return @($script:hpsim.outLog.ToArray()) }

# The model time at which the PLC finished the move of a ticket (its cmd's doneAt), or $null while it has not, or when the ticket was never ACKED.
function Get-HeadPlcSimMoveEnd([long]$id) {
    foreach ($t in $script:hpsim.tickets) {
        if ([long]$t.id -eq $id) {
            if ([long]$t.seq -lt 0) { return $null }
            foreach ($c in $script:hpsim.cmds) { if ([long]$c.seq -eq [long]$t.seq) { return $c.doneAt } }
        }
    }
    return $null
}

# ---- the injections ----
function Set-HeadPlcSimRefuseNext([string]$why) { $script:hpsim.refuseNext = $why }
function Set-HeadPlcSimExpireNext([bool]$on = $true) { $script:hpsim.expireNext = $on }
function Set-HeadPlcSimLostNext([bool]$on = $true) { $script:hpsim.lostNext = $on }
function Set-HeadPlcSimSilent([bool]$on = $true) { $script:hpsim.silent = $on }
function Set-HeadPlcSimBrokenArbiter([bool]$on = $true) { $script:hpsim.brokenArbiter = $on }
function Set-HeadPlcSimMirror([bool]$on = $true) { $script:hpsim.mirror = $on }
function Set-HeadPlcSimState([string]$state, [string]$cause = 'NONE') { $script:hpsim.state = $state; $script:hpsim.cause = $cause }
function Set-HeadPlcSimFault([long]$fault, [long]$fcode = 0) { $script:hpsim.fault = $fault; $script:hpsim.fcode = $fcode }
function Set-HeadPlcSimBoot([long]$boot) { $script:hpsim.boot = $boot }
function Set-HeadPlcSimCountValid([int]$axis, [bool]$valid) { $script:hpsim.cv[$axis] = $valid }
# The sidecar's word that the PLC program is not the one this software was written for (LINK st=contract_mismatch). The server's real parser reads it.
function Set-HeadPlcSimContractMismatch { Add-HpOut 'LINK st=contract_mismatch' }

function Add-HpOut([string]$text) {
    if ([bool]$script:hpsim.silent) { return }
    [void]$script:hpsim.out.Add($text)
    [void]$script:hpsim.outLog.Add(@{ at = [double][MachineSim]::Now; text = $text })
}

# The PLC's count of an axis now: the move in flight interpolated, or the count at rest.
function Get-HpCount([int]$axis, [double]$now) {
    $hp = $script:hpsim
    foreach ($m in $hp.moves) {
        if ($m.axis -ne $axis) { continue }
        if ($now -ge ($m.start + $m.dur)) { continue }
        if ($m.dur -le 0.0) { continue }
        $frac = ($now - $m.start) / $m.dur
        if ($frac -lt 0.0) { $frac = 0.0 }
        return [long][Math]::Round([double]$m.from + ([double]$m.to - [double]$m.from) * $frac)
    }
    return [long]$hp.counts[$axis]
}

function Test-HpAxisBusy([int]$axis, [double]$now) {
    foreach ($m in $script:hpsim.moves) { if (($m.axis -eq $axis) -and ($now -lt ($m.start + $m.dur))) { return $true } }
    return $false
}

# Moves that have run their time leave the list, and their axis holds the count they reached, with its DONE bit set.
function Complete-HpMoves([double]$now) {
    $hp = $script:hpsim
    $keep = New-Object System.Collections.ArrayList
    foreach ($m in $hp.moves) {
        if ($now -ge ($m.start + $m.dur)) {
            $hp.counts[$m.axis] = [long]$m.to
            $hp.doneBit[$m.axis] = $true
            $m.cmd.doneAt = [double]($m.start + $m.dur)
        } else { [void]$keep.Add($m) }
    }
    $hp.moves = $keep
}

# The arbiter's refusal for G, in the real arbiter's order (head_link_service.py, GantryArbiter._refusal): the first reason and the axis it names, or ''.
function Get-HpArbiterRefusal([double]$now) {
    $hp = $script:hpsim
    if (-not [bool]$hp.linkUp) { return @{ why = 'no_link'; ax = -1 } }
    if ([bool]$hp.brokenArbiter) { return @{ why = ''; ax = -1 } }
    if (($null -eq $hp.snapAt) -or (($now - [double]$hp.snapAt) -ge 300.0)) { return @{ why = 'stale_st'; ax = -1 } }
    if (($null -eq $hp.leaseAt) -or (($now - [double]$hp.leaseAt) -ge 1500.0)) { return @{ why = 'lease'; ax = -1 } }
    if ([bool]$hp.snapFault) { return @{ why = 'fault'; ax = -1 } }
    foreach ($k in @($hp.ledger.Keys)) { if ([string]$hp.ledger[$k].state -ceq 'queued') { return @{ why = 'z_queued'; ax = -1 } } }
    foreach ($k in @($hp.ledger.Keys)) { if ([string]$hp.ledger[$k].state -cne 'queued') { return @{ why = 'z_inflight'; ax = -1 } } }
    for ($a = 0; $a -lt 8; $a++) {
        if ((([int]$hp.fit -shr $a) -band 1) -eq 0) { continue }
        if (($a -eq 4) -or ($a -eq 6)) {
            if (-not [bool]$hp.r8ok) { return @{ why = 'r8_undeclared'; ax = $a } }
            continue
        }
        $s = $hp.snap[$a]
        $homed = (($null -ne $s) -and [bool]$s.cv -and ([long]$s.count -eq 0) -and (-not [bool]$s.busy))
        if (-not $homed) { return @{ why = 'z_not_up'; ax = $a } }
    }
    return @{ why = ''; ax = -1 }
}

# One status poll: a snapshot of the PLC at this instant, the arbiter's note of it (an ACKED Z item leaves the ledger when its axes read DONE), and
# the sequence number the next ST line carries.
function Invoke-HpPoll([double]$now) {
    $hp = $script:hpsim
    Complete-HpMoves $now
    $snap = @{}
    for ($a = 0; $a -lt 16; $a++) {
        $snap[$a] = @{ cv = [bool]$hp.cv[$a]; count = (Get-HpCount $a $now); busy = (Test-HpAxisBusy $a $now); done = [bool]$hp.doneBit[$a]; aborted = $false }
    }
    $ds = [long]0
    foreach ($c in $hp.cmds) {
        if (($null -ne $c.doneAt) -and ([double]$c.doneAt -le $now)) { $ds = [long]$c.seq } else { break }
    }
    $snap['done_seq'] = $ds
    $hp.snap = $snap
    $hp.snapAt = $now
    $hp.snapFault = ([long]$hp.fault -ne 0)
    foreach ($k in @($hp.ledger.Keys)) {
        $it = $hp.ledger[$k]
        if ([string]$it.state -cne 'acked') { continue }
        $all = $true
        foreach ($a in @($it.axes)) {
            $s = $snap[[int]$a]
            if (-not ([bool]$s.done -and (-not [bool]$s.aborted) -and ($ds -ge [long]$it.seq))) { $all = $false }
        }
        if ($all) { [void]$hp.ledger.Remove($k) }
    }
    $hp.pollSeq = [long]$hp.pollSeq + 1
    $inflight = ($hp.moves.Count -gt 0)
    foreach ($t in $hp.tickets) { if (@('queued', 'writing') -contains [string]$t.state) { $inflight = $true } }
    if ($inflight) { $hp.nextPollAt = $now + 50.0 } else { $hp.nextPollAt = $now + 100.0 }
}

# The ST line for the last snapshot (head_link_service.py, _st_line). age_ms is 0: the read is the poll's.
function Get-HpStLine {
    $hp = $script:hpsim
    $snap = $hp.snap
    $busy = 0; $done = 0; $cvm = 0
    for ($a = 0; $a -lt 16; $a++) {
        $s = $snap[$a]
        if ([bool]$s.busy) { $busy = $busy -bor (1 -shl $a) }
        if ([bool]$s.done) { $done = $done -bor (1 -shl $a) }
        if ([bool]$s.cv) { $cvm = $cvm -bor (1 -shl $a) }
    }
    $z = @(); $r = @()
    for ($a = 0; $a -lt 8; $a++) { $z += [string]$snap[$a].count; $r += [string]$snap[8 + $a].count }
    $wdog = 0
    if ([string]$hp.state -ceq 'WDOG_TRIPPED') { $wdog = 1 }
    return ('ST age_ms=0 epoch=' + [string]$hp.epoch + ' boot=' + [string]$hp.boot + ' fault=' + [string]$hp.fault + ' fcode=' + [string]$hp.fcode + ' state=' + [string]$hp.state + ' cause=' + [string]$hp.cause + ' link=up contract=ok ack_seq=' + [string]$hp.seq + ' hb_age=0 wdog=' + [string]$wdog + ' busy=' + [string]$busy + ' valve_cmd=' + [string]$hp.valveCmd + ' valve_state=' + [string]$hp.valveState + ' valve_policy=1 done_seq=' + [string]$snap['done_seq'] + ' done=' + [string]$done + ' aborted=0 cv=' + [string]$cvm + ' z=' + ($z -join ':') + ' r=' + ($r -join ':'))
}

# The PLC accepts a ticket (ACKED): its SEQ, and the move or the valve write takes effect. A Z move starts the physical lift (the count mirror).
function Start-HpTicket($t, [double]$now) {
    $hp = $script:hpsim
    $hp.seq = [long]$hp.seq + 1
    $t.seq = [long]$hp.seq
    $cmd = @{ seq = [long]$t.seq; doneAt = $null }
    [void]$hp.cmds.Add($cmd)
    if ([string]$t.op -ceq 'VALVE_SET') {
        $hp.valveCmd = ([long]$hp.valveCmd -band (-bnot [long]$t.mask)) -bor [long]$t.value
        $hp.valveState = [long]$hp.valveCmd
        $cmd.doneAt = $now
    } else {
        $maxDur = 0.0
        for ($i = 0; $i -lt @($t.axes).Count; $i++) {
            $a = [int]$t.axes[$i]
            $from = Get-HpCount $a $now
            $to = [long]$t.tgt[$i]
            if ([string]$t.op -ceq 'MOVE_REL') { $to = $from + [long]$t.tgt[$i] }
            $dur = Get-HpMoveMs ([double]($to - $from)) ([double]$t.spd[$i]) ([double]$t.acc[$i])
            $hp.doneBit[$a] = $false
            # An older move on the same axis ends where this one begins.
            $rest = New-Object System.Collections.ArrayList
            foreach ($m in $hp.moves) { if ($m.axis -ne $a) { [void]$rest.Add($m) } }
            $hp.moves = $rest
            [void]$hp.moves.Add(@{ axis = $a; from = $from; to = $to; start = $now; dur = $dur; cmd = $cmd })
            if ($dur -gt $maxDur) { $maxDur = $dur }
            if (($a -le 7) -and [bool]$hp.mirror) {
                $mm = -[double]$to / [double]$hp.zPpm
                [MachineSim]::SetLift([int]($a + 1), $mm, $dur)
            }
        }
        if (@($t.axes).Count -eq 0) { $cmd.doneAt = $now }
    }
}

# The fake's own step, every 5 ms of the model and on every read: tickets walk their states, and the PLC is polled.
function Step-HeadPlcSim {
    $hp = $script:hpsim
    if ($null -eq $hp) { return }
    $now = [double][MachineSim]::Now
    foreach ($t in $hp.tickets) {
        $st = [string]$t.state
        if ($st -ceq 'queued') {
            if ([bool]$t.expire) {
                if ($now -ge [double]$t.expireAt) { $t.state = 'expired'; Add-HpOut ('RES id=' + [string]$t.id + ' st=EXPIRED'); [void]$hp.ledger.Remove([string]$t.id) }
            } elseif ($now -ge [double]$t.writeAt) {
                $t.state = 'writing'
                Add-HpOut ('RES id=' + [string]$t.id + ' st=WRITING')
                if ($hp.ledger.ContainsKey([string]$t.id)) { $hp.ledger[[string]$t.id].state = 'written' }
            }
        } elseif ($st -ceq 'writing') {
            if ($now -ge [double]$t.ackAt) {
                if ([bool]$t.lost) {
                    $t.state = 'lost'
                    Add-HpOut ('RES id=' + [string]$t.id + ' st=LOST why=unconfirmed outcome=unknown')
                    if ($hp.ledger.ContainsKey([string]$t.id)) { $hp.ledger[[string]$t.id].state = 'lost' }
                } else {
                    $t.state = 'acked'
                    Start-HpTicket $t $now
                    Add-HpOut ('RES id=' + [string]$t.id + ' st=ACKED seq=' + [string]$t.seq)
                    if ($hp.ledger.ContainsKey([string]$t.id)) { $hp.ledger[[string]$t.id].state = 'acked'; $hp.ledger[[string]$t.id].seq = [long]$t.seq }
                }
            }
        }
    }
    Complete-HpMoves $now
    if ((-not [bool]$hp.silent) -and ($now -ge [double]$hp.nextPollAt)) { Invoke-HpPoll $now }
}

# A REQ, as the sidecar answers it on receipt: SUBMITTED, then QUEUED or the first refusal. The later states are the step's.
function Receive-HpReq($f, [double]$now) {
    $hp = $script:hpsim
    $id = ConvertTo-HpLong ([string]$f['id']) -1
    $op = [string]$f['op']
    $rec = @{ id = $id; op = $op; ax = [string]$f['ax']; tgt = [string]$f['tgt']; want = [string]$f['want']; at = $now; mask = [string]$f['mask']; value = [string]$f['value'] }
    [void]$hp.reqLog.Add($rec)
    Add-HpOut ('SUBMITTED id=' + [string]$id)
    if ($null -ne $hp.refuseNext) {
        $why = [string]$hp.refuseNext
        $hp.refuseNext = $null
        Add-HpOut ('RES id=' + [string]$id + ' st=REFUSED why=' + $why)
        return
    }
    $isMove = (($op -ceq 'MOVE_ABS') -or ($op -ceq 'MOVE_REL'))
    $axes = @()
    if ($isMove) { $axes = @(ConvertTo-HpLongList ([string]$f['ax'])) }
    $isZ = $false
    foreach ($a in $axes) { if ([long]$a -le 7) { $isZ = $true } }
    if ($isZ -and ([string]$f['want'] -cne 'Z')) { Add-HpOut ('RES id=' + [string]$id + ' st=REFUSED why=token'); return }
    if ($isZ -and [bool]$hp.held) { Add-HpOut ('RES id=' + [string]$id + ' st=REFUSED why=token'); return }
    if ($isZ) { $hp.ledger[[string]$id] = @{ state = 'queued'; axes = @($axes); seq = [long]-1 } }
    $writeAt = [Math]::Max($now, [double]$hp.writerFreeAt) + [double]$hp.writeMs
    $ackAt = $writeAt + [double]$hp.ackMs
    $hp.writerFreeAt = $ackAt
    $t = @{ id = $id; state = 'queued'; op = $op; axes = @($axes); tgt = @(ConvertTo-HpLongList ([string]$f['tgt'])); spd = @(ConvertTo-HpLongList ([string]$f['spd'])); acc = @(ConvertTo-HpLongList ([string]$f['acc']))
        mask = (ConvertTo-HpLong ([string]$f['mask'])); value = (ConvertTo-HpLong ([string]$f['value'])); writeAt = $writeAt; ackAt = $ackAt; seq = [long]-1
        expire = [bool]$hp.expireNext; expireAt = $now + [double]$hp.expireAfterMs; lost = [bool]$hp.lostNext }
    $hp.expireNext = $false
    $hp.lostNext = $false
    [void]$hp.tickets.Add($t)
    Add-HpOut ('RES id=' + [string]$id + ' st=QUEUED')
}

# The server's HL1 send path, replaced (headplc.ps1 defines the real one). Every line is recorded, then answered the way the sidecar answers it. A silent
# fake takes the line and answers nothing, as a sidecar that is gone would.
function Send-HeadLinkLine($sock, [string]$line) {
    $hp = $script:hpsim
    if ($null -eq $hp) { return 'closed' }
    [void]$hp.rxLog.Add($line)
    [void]$hp.rxAt.Add([double][MachineSim]::Now)
    if ([bool]$hp.silent) { return 'sent' }
    $now = [double][MachineSim]::Now
    $p = ConvertFrom-HpLine $line
    $f = $p.f
    $verb = [string]$p.verb
    if ($verb -ceq 'REQ') { Receive-HpReq $f $now; return 'sent' }
    if ($verb -ceq 'TOK') {
        $id = [string]$f['id']
        if ([string]$f['want'] -cne 'G') { Add-HpOut ('DENY id=' + $id + ' why=bad_req'); return 'sent' }
        if ([bool]$hp.held) { Add-HpOut ('GRANT id=' + $id + ' tok=G gepoch=' + [string]$hp.gepoch); return 'sent' }
        $rf = Get-HpArbiterRefusal $now
        if ([string]$rf.why -ne '') {
            $dl = 'DENY id=' + $id + ' why=' + [string]$rf.why
            if ([int]$rf.ax -ge 0) { $dl = $dl + ' ax=' + [string]$rf.ax }
            Add-HpOut $dl
            return 'sent'
        }
        $hp.held = $true
        $hp.gepoch = [long]$hp.gepoch + 1
        Add-HpOut ('GRANT id=' + $id + ' tok=G gepoch=' + [string]$hp.gepoch)
        return 'sent'
    }
    if ($verb -ceq 'REL') {
        if ([bool]$hp.held -and ((ConvertTo-HpLong ([string]$f['gepoch']) -1) -eq [long]$hp.gepoch) -and ([string]$f['idle'] -ceq '1')) { $hp.held = $false }
        return 'sent'
    }
    if ($verb -ceq 'LEASE') {
        $hp.leaseAt = $now
        $hp.fit = [int](ConvertTo-HpLong ([string]$f['fit']) 255)
        $hp.r8ok = ([string]$f['r8ok'] -ceq '1')
        return 'sent'
    }
    if ($verb -ceq 'STOPPED') {
        $hp.held = $false
        $hp.gepoch = [long]$hp.gepoch + 1
        $hp.ledger = @{}
        $hp.snapAt = $null
        return 'sent'
    }
    [void]$hp.unhandled.Add($line)
    return 'sent'
}

# The server's HL1 read path, replaced: what the fake has written since the last read, in order, and then the newest ST when a poll has happened since
# the last one was written (the sidecar keeps one slot for ST, so a long gap gives one line). A silent fake gives nothing.
function Read-HeadLinkLines($hl) {
    $hp = $script:hpsim
    if ($null -eq $hp) { return @() }
    Step-HeadPlcSim
    $lines = @($hp.out.ToArray())
    $hp.out.Clear()
    if ((-not [bool]$hp.silent) -and ($null -ne $hp.snap) -and ([long]$hp.pollSeq -gt [long]$hp.stSentSeq)) {
        $hp.stSentSeq = [long]$hp.pollSeq
        $lines += (Get-HpStLine)
    }
    return $lines
}
