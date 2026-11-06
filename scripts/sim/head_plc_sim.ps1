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
#
# STEP S11c (docs/SAFETY-RESIDUALS.md, 2026-11-04, step S11c): the ARM MODEL. With the option armModel the fake also plays the part of the PLC and the sidecar that the
# arm sequence of docs/HEAD-BACKEND.md section 4.2 needs, in the sidecar's own words and through the server's real parser: it starts latched (WDOG_TRIPPED unless
# startState says otherwise); it models HOST_HB_AGE from the LEASE lines under the beat conditions of section 7.1 (a fresh lease, ARMED or the Reset window, and
# stopgen equal to armgen outside the window) and trips the watchdog when the age passes the window in force; REQ ARM, CLEAR_FAULT and SET_COUNT walk the states with the
# sidecar's dispatch refusals (lease, rehome_required, host_silent, already_armed, not_reset, unresolved) and the PLC's own (wdog_tripped, stop_latched, fault_active,
# config_invalid); CFG is answered DONE, REFUSED write_failed or bad_cfg, or DROPPED when a STOPPED line arrived after it; RESOLVE, ACKRESTART and SUSPECT are answered by
# one terminal RES; the stop leg is a seam (Invoke-HeadPlcStopFire, Get-HeadPlcStopLegUp and Get-HeadPlcFireVerdict are replaced, and delegate to the real ones unless
# armModel is set). Without armModel nothing above is on: the PLC is always ARMED, as the S12b tests need it. The ST line gains awdog and afm in both modes.
# The fake's delays (60 ms for a verb or CFG answer) are the author's, not a measurement of the sidecar.
#
# STEP S11d (docs/SAFETY-RESIDUALS.md, 2026-11-04, step S11d): the INIT MODEL, under armModel only, for the Reset's second half (Invoke-HeadInitPlc). SET_COUNT sets
# COUNT_VALID, the count (the REQ's val) and clears ABORTED, and is refused for a BUSY axis; a stop that fires while a move is in flight ABORTS it (the count is
# frozen where it was, COUNT_VALID clears, ABORTED set and DONE NOT set, DONE_SEQ advances without a DONE: INTERFACE.md section 5.1) [Edit, combined review fixes,
# tests, g1-50: this used to say "ABORTED and the DONE bit set" and cite section 4.4, which is the order inside one scan; section 5.1 says BUSY = 0, DONE = 0,
# ABORTED = 1, COUNT_VALID = 0, and the fake now sets DONE = 0]; MOVE_ABS is refused
# count_invalid on an axis whose count is not valid, MOVE_REL on an invalid Z only for delta > 0 (no limit check then), and a Z target outside [zlo, 0] is refused
# limit; the sidecar refuses a move or a SET_COUNT for an ABORTED axis inside the abort hold, counted from the ST in which it saw STOP_EPOCH change (abort_hold),
# and for a BUSY axis (busy). The ST line carries the aborted mask. All of this is the AUTHOR'S MODEL of INTERFACE.md section 4, and measures nothing.
#
# STEP S11e (docs/SAFETY-RESIDUALS.md, 2026-11-04, step S11e): the SUSPECT MODEL, in both modes. A SUSPECT line (with or without an id) replaces the server's mask at
# receipt, as head_link_service.py does in its reader thread; the sidecar's own suspect_lost mask is set by a test (Set-HeadPlcSimSuspectLost) and cleared by an accepted
# SET_COUNT that names the axis; the ST line carries suspect=<server mask OR suspect_lost>; and the arbiter's z_not_up judges a suspect axis not up, as GantryArbiter._homed
# does. Every SUSPECT line received is logged (Get-HeadPlcSimSuspectLines). This is the AUTHOR'S MODEL of head_link_service.py, and measures nothing.

# COMBINED REVIEW FIXES, TESTS (docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: tests"; items g1-44 to g1-50): the fake is closer to the sidecar and the
# PLC it plays, in seven places, each pinned by scripts/test_head_plc_simfidelity.ps1 with a mutant. Still the AUTHOR'S MODEL, and still not a safety function.
#   g1-44  a STOPPED line ends every QUEUED ticket DROPPED why=stop (the sidecar drops what is queued behind a stop) and empties the ledger. [Corrected by regression review
#          rank 17: the first version dropped WRITING tickets too. A ticket in WRITING is past the writer's last look, so the command went to the PLC and the ticket ends ACKED.]
#   g1-45  VALVE_SET meets the PLC's state gate for an ON bit (wdog_tripped, stop_latched, not_armed) and the 0xFF mask rule (valve_mask), as mock_plc._valve_set does,
#          and a stop that fires under ACTIVE_VALVE_POLICY = DROP zeroes VALVE_CMD (INTERFACE.md section 5.1).
#   g1-46  a ticket that ends REFUSED, EXPIRED or DROPPED leaves the Z ledger, as GantryArbiter.settle has it, so the next TOK is judged on what is still in flight.
#   g1-47  Set-HeadPlcSimLinkDown and Set-HeadPlcSimLinkUp play the link; a link that is down answers no ST, denies G (no_link) and refuses a REQ link_down;
#          Set-HeadPlcSimBoot writes RESTART boot= and the fake refuses a move and an ON valve rehome_required until an ACKRESTART that names the boot; a contract
#          mismatch takes the link down AND withdraws G (the author's choice: the real GantryArbiter.set_link keeps a held G, so this is the harder case for the host).
#   g1-48  Set-HeadPlcSimNoStopLatch plays a PLC that consumes a STOP_REQ and latches nothing (mock_plc_serve's no_stop_latch); the stop verdict defaults to 'auto', read
#          from what the fake's PLC did; CLEAR_FAULT on a PLC that holds no latch returns 0 and disarms nothing (mock_plc._clear_fault).
#   g1-49  a refusal word that is injected must be in the real REFUSED vocabulary, read from head_link_service.py and head-plc/regmap.json (Get-HeadPlcRefusedVocabulary);
#          a SUSPECT with an id is answered at once, as _on_suspect does; LEASE and REL are parsed like _on_lease and _on_rel (a missing field, a wrong tid, a REL for
#          another token are dropped and counted).
#   g1-50  an aborted axis reads DONE = 0, ABORTED = 1 (above), not DONE.
# The sidecar's REFUSED words are not invented here: the fake emits only words that vocabulary holds, and the fidelity test checks every REFUSED it ever wrote.

# REGRESSION REVIEW FIXES, TESTS (docs/SAFETY-RESIDUALS.md, 2026-11-06, "regression review fixes: tests"; ranks 17, 18, 41): three more places where the fake had parted from the sidecar.
#   rank 17  a STOPPED line drops QUEUED tickets only (g1-44 above); a WRITING ticket ends ACKED, as the sidecar's does.
#   rank 18  a TOK while G is held runs the first-grant refusals: DENY with G kept when one is live, else GRANT with the same gepoch (GantryArbiter.grant).
#   rank 41  the two known differences below.
# KNOWN DIFFERENCES FROM head_link_service.py. This list is what reviews have found, not a proof that it is complete; each entry has a check with a mutant in
# scripts/test_head_plc_simfidelity.ps1, section (I), and both are OFF by default, so a test that does not turn them on sees timing and a form the real link cannot give
# (and the server's stale-ST refusals are produced only by a test that does turn them on).
#   1. age_ms. The sidecar writes the age of the STATUS read at the moment it writes the line (_st_line). The fake writes 0, unless Set-HeadPlcSimStAge turns the age model on.
#   2. The busy form. While a command holds the link lock the sidecar writes an ST from the newest STATUS with its real age and without done, aborted, cv, z and r (_busy_pass),
#      and no grant sees that STATUS as an axis snapshot. The fake writes the full form on every poll, unless Set-HeadPlcSimBusyPasses is on, and then only for a poll that falls
#      while a REQ is WRITING.

$script:hpsim = $null
# The repository root, from this file's own path (a dot-sourced script's path is $MyInvocation.MyCommand.Path), for the files the vocabulary is read from.
if ($null -eq $script:hpsimRepoRoot) {
    $hpsimSelf = [string]$MyInvocation.MyCommand.Path
    if ($hpsimSelf -ne '') { $script:hpsimRepoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $hpsimSelf)) }
}
$script:hpsimVocab = $null
# The server's real stop fire, taken ONCE (before this file defines its own Invoke-HeadPlcStopFire below): the override delegates to it unless armModel is
# set. The guard keeps a second dot-source from capturing the override and recursing.
if ($null -eq $script:hpsimOrigStopFire) { $script:hpsimOrigStopFire = ${function:Invoke-HeadPlcStopFire} }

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
# armGen (the link's arm generation; default: the stop generation when the PLC starts ARMED, else -1, see below).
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
    $armModel = $false
    if ($o.ContainsKey('armModel')) { $armModel = [bool]$o.armModel }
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
        aborted = (New-Object 'bool[]' 16)
        epochSeen = [long]-1
        epochMovedAt = $null
        abortHoldMs = [double]5000.0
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
        armModel = $armModel
        activeWdog = [long]500
        activePolicy = [long]1
        faultMask = [long]0
        cfg = $null
        cfgMode = 'ok'
        beatAt = $now
        hbBlocked = $false
        leaseResetWin = $false
        leaseStopGen = [long]0
        leaseArmGen = [long]0
        stopCount = [long]0
        legUp = $true
        verdictMode = 'auto'
        noStopLatch = $false
        armLateMs = [double]0.0
        runOnMs = [double]0.0
        armPending = $null
        lostNextOp = ''
        lostRuns = $false
        contractBad = $false
        wire = @{ bad_lease = 0; bad_lease_tid = 0; bad_rel = 0; bad_tok = 0; lease = 0 }
        fires = (New-Object System.Collections.ArrayList)
        stopack = $null
        rehomePending = $false
        lostSeq = $null
        verbs = (New-Object System.Collections.ArrayList)
        cfgJobs = (New-Object System.Collections.ArrayList)
        armLatch = $null
        capZero = $false
        faultActive = $false
        sessionLog = (New-Object System.Collections.ArrayList)
        armCount = [long]0
        stopFlag = $false
        epochDrift = [int]0
        refuseNextOp = ''
        ignoreOp = ''
        suspect = [int]0
        suspectLost = [int]0
        suspectIgnore = $false
        suspectLog = (New-Object System.Collections.ArrayList)
        inflight = $null
        fcode = [long]0
        boot = [long]$boot
        epoch = [long]1
        valveCmd = [long]0
        valveState = [long]0
        silent = $false
        stAgeReal = $false
        stAgeExtraMs = 0.0
        busyPasses = $false
        busyPass = $false
        refuseNext = $null
        expireNext = $false
        expireNextOp = ''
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
    if ($o.ContainsKey('abortHoldMs')) { $script:hpsim.abortHoldMs = [double]$o.abortHoldMs }
    if ($o.ContainsKey('cvClear') -and [bool]$o.cvClear) { for ($a = 0; $a -lt 16; $a++) { $script:hpsim.cv[$a] = $false } }
    # Step S11d: the Reset's state is the server's, and a world that is made afresh forgets what the last one declared.
    $script:headPlcR8DeclBoot = [long]-1
    $script:headPlcInitCall = $null
    # Step S11e: the suspect state is the server's, and a world that is made afresh forgets what the last one marked.
    Reset-HeadPlcSuspectState
    if ($armModel) {
        $hp0 = $script:hpsim
        $hp0.state = 'WDOG_TRIPPED'; $hp0.cause = 'WATCHDOG'
        if ($o.ContainsKey('startState')) { $hp0.state = [string]$o.startState }
        if ($o.ContainsKey('startCause')) { $hp0.cause = [string]$o.startCause }
        if ($o.ContainsKey('wdog')) { $hp0.activeWdog = [long]$o.wdog }
        if ($o.ContainsKey('policy')) { $hp0.activePolicy = [long]$o.policy } else { $hp0.activePolicy = [long]0 }
        if ($o.ContainsKey('legUp')) { $hp0.legUp = [bool]$o.legUp }
        if ($o.ContainsKey('epoch')) { $hp0.epoch = [long]$o.epoch }
        if ($o.ContainsKey('fault')) { $hp0.fault = [long]$o.fault }
        if ($o.ContainsKey('fcode')) { $hp0.fcode = [long]$o.fcode }
        if ($o.ContainsKey('faultMask')) { $hp0.faultMask = [long]$o.faultMask }
        if ($hp0.state -ceq 'ARMED') { $hp0.cause = 'NONE' }
        if ($hp0.state -ceq 'STOP_LATCHED') { $hp0.stopFlag = $true }
        if ($hp0.state -ceq 'FAULT') { if ([long]$hp0.fault -eq 0) { $hp0.fault = [long]1 }; $hp0.cause = 'FAULT' }
        $script:headPlcBootAck = [long]$boot
    }
    # Regression review fix (rank 5): the link state now starts with armGen -1, "this process has not completed an ARM", and the lease line then carries an arm generation that never equals
    # the stop generation, so the real sidecar would hold the beat. This fake models that beat condition, so a world that starts ARMED stands for the state the arm sequence leaves: the
    # arm generation is the stop generation it began under (0 here). The option armGen overrides it; armGen = -1 is a PLC that reads ARMED which this process never armed.
    if ($o.ContainsKey('armGen')) { $hl.armGen = [long]$o.armGen }
    elseif ([string]$script:hpsim.state -ceq 'ARMED') { $hl.armGen = [long]$hl.stopGen }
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
# op (optional, Step S11c): refuse the next REQ of that op only (ARM, CLEAR_FAULT, ...), at receipt, with the sidecar's or the PLC's word for why.
function Set-HeadPlcSimRefuseNext([string]$why, [string]$op = '') {
    # Step g1-49: only a word the real sidecar can write is injected (a test that injects an invented word proves the host handles a word it will never receive).
    if (-not (Test-HeadPlcRefusedWord $why)) { throw ("the REFUSED word '" + $why + "' is not in the real vocabulary (head_link_service.py, head-plc/regmap.json)") }
    $script:hpsim.refuseNext = $why; $script:hpsim.refuseNextOp = $op
}
# op (optional, regression review rank 19): the next REQ of that op only expires in the sidecar queue (an ARM that is never written), as Set-HeadPlcSimRefuseNext and Set-HeadPlcSimLostNext take one.
function Set-HeadPlcSimExpireNext([bool]$on = $true, [string]$op = '') { $script:hpsim.expireNext = $on; $script:hpsim.expireNextOp = $op }
# op (optional, combined review fix r1-67): the next REQ of that op only goes LOST (an ARM that was written and whose answer never came).
function Set-HeadPlcSimLostNext([bool]$on = $true, [string]$op = '') { $script:hpsim.lostNext = $on; $script:hpsim.lostNextOp = $op }
# A LOST ticket whose command the PLC DID take (the answer was lost, not the command): the effect is applied at the ack time and the sidecar still says LOST.
function Set-HeadPlcSimLostRuns([bool]$on = $true) { $script:hpsim.lostRuns = $on }
# Combined review fix r1-67: the PLC takes an ARM (ACKED) and shows ARMED only this many ms later, if it is still unlatched then (a PLC that reaches ARMED after the
# arm sequence has given up waiting). A stop that latches it in between drops the late ARM, as a latched PLC refuses a command it has not yet executed.
function Set-HeadPlcSimArmLate([double]$ms) { $script:hpsim.armLateMs = $ms }
# Step g1-50: every move started from now on stays BUSY (and DONE stays clear) for $ms longer than its profile, as the mock's run_on_ms holds an axis; 0 turns it off.
function Set-HeadPlcSimRunOn([double]$ms) { $script:hpsim.runOnMs = $ms }
function Set-HeadPlcSimSilent([bool]$on = $true) { $script:hpsim.silent = $on }
# Regression review rank 41 (sim-contract-05): the age and the form of the ST line. Both are off by default, and the lines are then what they were: age_ms=0 and always the full form.
# Set-HeadPlcSimStAge $true [$extraMs]: age_ms is the whole ms between the poll that took the snapshot and the moment the line is written (the fake writes the line when the server reads
# it, the sidecar when it polls and the server adds the wait, so the sum the server judges is the same), plus $extraMs for an axis read that was slow. A line can then reach the server
# older than the 300 ms of the stale-ST rule, which age_ms=0 never allowed.
function Set-HeadPlcSimStAge([bool]$real = $true, [double]$extraMs = 0.0) { $script:hpsim.stAgeReal = $real; $script:hpsim.stAgeExtraMs = $extraMs }
# Set-HeadPlcSimBusyPasses: a poll that falls while a REQ is being written is a busy pass (see Invoke-HpPoll): the ST has no done, aborted, cv, z or r and carries the real age.
function Set-HeadPlcSimBusyPasses([bool]$on = $true) { $script:hpsim.busyPasses = $on }
function Set-HeadPlcSimBrokenArbiter([bool]$on = $true) { $script:hpsim.brokenArbiter = $on }
function Set-HeadPlcSimMirror([bool]$on = $true) { $script:hpsim.mirror = $on }
function Set-HeadPlcSimState([string]$state, [string]$cause = 'NONE') { $script:hpsim.state = $state; $script:hpsim.cause = $cause }
function Set-HeadPlcSimFault([long]$fault, [long]$fcode = 0) { $script:hpsim.fault = $fault; $script:hpsim.fcode = $fcode }
# A PLC restart: BOOT_COUNT changes. With the arm model the restart is also one the sidecar has not been told was acknowledged (REHOME_REQUIRED until
# an ACKRESTART that names this BOOT_COUNT is answered).
# Step g1-47: the sidecar writes RESTART boot=B when it sees BOOT_COUNT move (head_link_service.py, _on_status), the restart is unacknowledged in BOTH modes, and
# plc_link refuses a move and an ON valve REHOME_REQUIRED (the sidecar's word: rehome_required) until an ACKRESTART that names the boot is answered.
function Set-HeadPlcSimBoot([long]$boot) {
    $script:hpsim.boot = $boot
    $script:hpsim.rehomePending = $true
    Add-HpOut ('RESTART boot=' + [string]$boot)
}
function Set-HeadPlcSimCountValid([int]$axis, [bool]$valid) { $script:hpsim.cv[$axis] = $valid }
# Step S11d: a count at rest (an axis that is down, or above its top), the ABORTED bit, and the time the sidecar saw STOP_EPOCH change (to end an abort hold).
function Set-HeadPlcSimCount([int]$axis, [long]$count) { $script:hpsim.counts[$axis] = $count }
function Set-HeadPlcSimAborted([int]$axis, [bool]$on = $true) { $script:hpsim.aborted[$axis] = $on }
function Set-HeadPlcSimEpochMovedAt($ms) { $script:hpsim.epochMovedAt = $ms }
function Get-HeadPlcSimCount([int]$axis) { return [long](Get-HpCount $axis ([double][MachineSim]::Now)) }
function Get-HeadPlcSimCountValid([int]$axis) { return [bool]$script:hpsim.cv[$axis] }
function Get-HeadPlcSimAborted([int]$axis) { return [bool]$script:hpsim.aborted[$axis] }
# The sidecar's word that the PLC program is not the one this software was written for (LINK st=contract_mismatch). The server's real parser reads it.
# Step g1-47: the link is down as well, and G is withdrawn. The real GantryArbiter.set_link only flips link_up and keeps a held G, so withdrawing it here is the
# author's choice: a held G the sidecar no longer has is the harder case for the host (its REL is ignored, its next TOK is denied no_link).
function Set-HeadPlcSimContractMismatch {
    $hp = $script:hpsim
    $hp.linkUp = $false
    $hp.contractBad = $true
    $hp.held = $false
    $hp.gepoch = [long]$hp.gepoch + 1
    Add-HpOut 'LINK st=contract_mismatch'
    Stop-HpLinkWork 'link_down'
}
# Step g1-47: the link to the PLC goes down (the sidecar writes LINK st=down) and comes back (LINK st=up). While it is down the fake writes no ST, denies G no_link,
# refuses every queued REQ link_down at once (the sidecar's queue.refuse_all) and every later one at its dispatch, and a write in flight ends LOST.
function Set-HeadPlcSimLinkDown {
    $hp = $script:hpsim
    $hp.linkUp = $false
    Add-HpOut 'LINK st=down'
    Stop-HpLinkWork 'link_down'
}
function Set-HeadPlcSimLinkUp {
    $hp = $script:hpsim
    $hp.linkUp = $true
    Add-HpOut 'LINK st=up'
}
# What the sidecar does to the work it has queued when the link goes down: the REQs still queued are refused link_down (and leave the ledger), the CFG jobs are
# refused write_failed and the verb jobs link_down. A ticket that is already being written is not touched here (its end is LOST, in Step-HeadPlcSim).
function Stop-HpLinkWork([string]$why) {
    $hp = $script:hpsim
    foreach ($t in $hp.tickets) {
        if ([string]$t.state -ceq 'queued') {
            $t.state = 'refused'
            Add-HpOut ('RES id=' + [string]$t.id + ' st=REFUSED why=' + $why)
            [void]$hp.ledger.Remove([string]$t.id)
        }
    }
    foreach ($j in @($hp.cfgJobs)) { Add-HpOut ('RES id=' + [string]$j.id + ' st=REFUSED why=write_failed') }
    $hp.cfgJobs = New-Object System.Collections.ArrayList
    foreach ($j in @($hp.verbs)) { Add-HpOut ('RES id=' + [string]$j.id + ' st=REFUSED why=' + $why) }
    $hp.verbs = New-Object System.Collections.ArrayList
}
# Step g1-48: the PLC consumes a STOP_REQ and latches nothing (mock_plc_serve's no_stop_latch): no STOP_EPOCH step, no abort, the state stays what it was. The
# server's own stop generation still moves, because that is the host's.
function Set-HeadPlcSimNoStopLatch([bool]$on = $true) { $script:hpsim.noStopLatch = $on }

# ---- Step S11c: the arm model's injections and reads (armModel only; each changes the fake's PLC or sidecar, and nothing else) ----
# The beat does not reach the PLC (a Reset window that opens and no HOST_HB lands): HOST_HB_AGE keeps growing.
function Set-HeadPlcSimHbBlocked([bool]$on = $true) { $script:hpsim.hbBlocked = $on }
# How the next CFG jobs are answered: ok (DONE), write_failed (REFUSED), drop (DROPPED why=stop) or silent (no answer at all).
function Set-HeadPlcSimCfgMode([string]$mode) { $script:hpsim.cfgMode = $mode }
# The words an ARM latches in place of the ones sent (a PLC that holds other numbers): $null clears it.
function Set-HeadPlcSimArmLatch($wdog = $null, $policy = $null) {
    if ($null -eq $wdog) { $script:hpsim.armLatch = $null; return }
    $script:hpsim.armLatch = @{ wdog = [long]$wdog; policy = [long]$policy }
}
# A CAP word that still reads 0 (nothing measured on the bench): ARM is refused CONFIG_INVALID.
function Set-HeadPlcSimCapZero([bool]$on = $true) { $script:hpsim.capZero = $on }
# The fault condition persists: ARM and CLEAR_FAULT are refused FAULT_ACTIVE.
function Set-HeadPlcSimFaultActive([bool]$on = $true) { $script:hpsim.faultActive = $on }
# A stop event moves STOP_EPOCH between the host's read and the next CLEAR_FAULT, for the next N CLEAR_FAULT dispatches (NOT_RESET).
function Set-HeadPlcSimEpochDrift([int]$times = 1) { $script:hpsim.epochDrift = $times }
# A SEQ that an earlier sidecar left written (decision 22, option A): UNRESOLVED seq=S op=OP id=none, and state=consumed once the PLC consumed it.
function Set-HeadPlcSimLostSeq([long]$seq, [string]$op = 'MOVE_ABS', [bool]$consumed = $false) {
    $script:hpsim.lostSeq = @{ seq = $seq; op = $op; consumed = $consumed }
    $line = 'UNRESOLVED seq=' + [string]$seq + ' op=' + $op + ' id=none'
    if ($consumed) { $line = $line + ' state=consumed outcome=unknown ack=ACCEPTED axes=0' }
    Add-HpOut $line
}
# A command the sidecar itself wrote and never saw confirmed (plc_link's unresolved command): RESOLVE stops first, and needs the STOPACK.
function Set-HeadPlcSimInflight([long]$seq, [string]$op = 'MOVE_ABS') {
    $script:hpsim.inflight = @{ seq = $seq; op = $op }
    Add-HpOut ('UNRESOLVED seq=' + [string]$seq + ' op=' + $op + ' id=none')
}
# The sidecar refuses a command unresolved and says nothing about which (no UNRESOLVED line): only the refusal reaches the host.
# Step S11e: the sidecar's own suspect_lost mask (bit a, Z axis a), as a lost SEQ that the PLC consumed would set it. Cleared by an accepted SET_COUNT that names the axis.
function Set-HeadPlcSimSuspectLost([int]$mask) { $script:hpsim.suspectLost = [int]$mask -band 255 }
# A sidecar that logs a SUSPECT line and does not apply it (a line the reader dropped): the mask it holds stays what it was. For the tests of the not-confirmed paths.
function Set-HeadPlcSimSuspectIgnore([bool]$on = $true) { $script:hpsim.suspectIgnore = $on }
function Get-HeadPlcSimSuspectMask { return [int]$script:hpsim.suspect }
function Get-HeadPlcSimSuspectLostMask { return [int]$script:hpsim.suspectLost }
function Get-HeadPlcSimSuspectLines { return @($script:hpsim.suspectLog.ToArray()) }
function Set-HeadPlcSimUnresolvedSilently([long]$seq = 1) { $script:hpsim.inflight = @{ seq = $seq; op = 'MOVE_ABS' } }
function Set-HeadPlcSimRehomePending([bool]$on = $true) { $script:hpsim.rehomePending = $on }
# ARM or CLEAR_FAULT is accepted (ACKED) and has no effect on the status; '' clears it.
function Set-HeadPlcSimEffectIgnored([string]$op = '') { $script:hpsim.ignoreOp = $op }
# The stop leg's verdict for a fire: ACKNOWLEDGED, 'SENT NOT CONFIRMED', 'NOT SENT', or 'none' (the verdict never comes).
function Set-HeadPlcSimVerdictMode([string]$mode) { $script:hpsim.verdictMode = $mode }
# #3, the stop connection: up or down (the seam Get-HeadPlcStopLegUp is replaced under the arm model).
function Set-HeadPlcSimLegUp([bool]$on = $true) { $script:hpsim.legUp = $on }
# What the PLC and the sidecar did, in order (arm, clear_fault, cfg, ackrestart, resolve_*, watchdog_trip, stop) and the stop fires the server made.
function Get-HeadPlcSimSession { return @($script:hpsim.sessionLog.ToArray()) }
function Get-HeadPlcSimFires { return @($script:hpsim.fires.ToArray()) }
function Get-HeadPlcSimArmCount { return [long]$script:hpsim.armCount }

# ---- Step g1-49: the real REFUSED vocabulary ----
# The words the real sidecar writes after st=REFUSED why=, read from its own source and the contract, not typed here: the literal words in head_link_service.py
# (st=REFUSED why=<word>, ReqError("<word>"), _refuse_verb(ident, "<word>")), S9_REFUSALS, the second element of each _REFUSAL_PREFIXES pair, and the name of
# each PLC error (regmap.json errors, code 10 and up, lower case: res_line writes _slug(error_name) for a REJECTED command). "stop" is not one of them: a refusal
# whose word is stop is written DROPPED why=stop. Returns a hashtable word -> where it was found.
function Get-HeadPlcRefusedVocabulary {
    if ($null -ne $script:hpsimVocab) { return $script:hpsimVocab }
    if ([string]::IsNullOrEmpty([string]$script:hpsimRepoRoot)) { throw 'the repository root of head_plc_sim.ps1 is unknown' }
    $py = [System.IO.File]::ReadAllText((Join-Path $script:hpsimRepoRoot 'head_link_service.py'))
    $words = @{}
    foreach ($m in [regex]::Matches($py, 'st=REFUSED why=([a-z][a-z0-9_]*)')) { $words[[string]$m.Groups[1].Value] = 'literal' }
    foreach ($m in [regex]::Matches($py, 'ReqError\("([a-z][a-z0-9_]*)"\)')) { $words[[string]$m.Groups[1].Value] = 'ReqError' }
    foreach ($m in [regex]::Matches($py, '_refuse_verb\(ident,\s*"([a-z][a-z0-9_]*)"\)')) { $words[[string]$m.Groups[1].Value] = '_refuse_verb' }
    # refusal_why's own fallback word (return "link_refused"): the literal returns inside that one function.
    $rw = [regex]::Match($py, 'def refusal_why\(.*?\n(?=\S)', [System.Text.RegularExpressions.RegexOptions]::Singleline)
    if (-not $rw.Success) { throw 'refusal_why is not in head_link_service.py' }
    foreach ($m in [regex]::Matches($rw.Value, 'return "([a-z][a-z0-9_]*)"')) { $words[[string]$m.Groups[1].Value] = 'refusal_why' }
    $s9 = [regex]::Match($py, 'S9_REFUSALS\s*=\s*\(([^)]*)\)')
    if (-not $s9.Success) { throw 'S9_REFUSALS is not in head_link_service.py' }
    foreach ($m in [regex]::Matches($s9.Groups[1].Value, '"([a-z][a-z0-9_]*)"')) { $words[[string]$m.Groups[1].Value] = 'S9_REFUSALS' }
    $pf = [regex]::Match($py, '_REFUSAL_PREFIXES\s*=\s*\((.*?)\n\)', [System.Text.RegularExpressions.RegexOptions]::Singleline)
    if (-not $pf.Success) { throw '_REFUSAL_PREFIXES is not in head_link_service.py' }
    foreach ($m in [regex]::Matches($pf.Groups[1].Value, '\("[^"]*",\s*"([a-z][a-z0-9_]*)"\)')) { $words[[string]$m.Groups[1].Value] = '_REFUSAL_PREFIXES' }
    $reg = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:hpsimRepoRoot 'head-plc/regmap.json')))
    foreach ($e in @($reg.errors)) { if ([int]$e.code -ge 10) { $words[([string]$e.name).ToLowerInvariant()] = 'regmap.json errors' } }
    [void]$words.Remove('stop')
    if ($words.Count -lt 30) { throw ('the REFUSED vocabulary has only ' + $words.Count + ' words: a source moved') }
    $script:hpsimVocab = $words
    return $words
}
function Test-HeadPlcRefusedWord([string]$word) { return (Get-HeadPlcRefusedVocabulary).ContainsKey($word) }
# Every REFUSED why that the fake has written, in order (a read of the out log, for the fidelity test).
function Get-HeadPlcSimRefusedWords {
    $out = @()
    foreach ($e in $script:hpsim.outLog) {
        $m = [regex]::Match([string]$e.text, '^RES id=\d+ st=REFUSED why=([A-Za-z0-9_]+)')
        if ($m.Success) { $out += [string]$m.Groups[1].Value }
    }
    return $out
}
function Get-HeadPlcSimWireCounts { return $script:hpsim.wire }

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

# Step S11d: aborts every move in flight at `now` (armModel's stop fire; also callable by a test through Stop-HeadPlcSimMoves). Returns the axes aborted.
function Stop-HpMoves([double]$now) {
    $hp = $script:hpsim
    $hit = @()
    Complete-HpMoves $now
    foreach ($m in @($hp.moves)) {
        if ($now -ge ($m.start + $m.dur)) { continue }
        $a = [int]$m.axis
        $c = Get-HpCount $a $now
        $hp.counts[$a] = [long]$c
        $hp.cv[$a] = $false
        $hp.aborted[$a] = $true
        # Step g1-50 (INTERFACE.md section 5.1): an aborted axis reads BUSY = 0, DONE = 0, ABORTED = 1, COUNT_VALID = 0. It used to read DONE, against the contract.
        $hp.doneBit[$a] = $false
        $m.cmd.doneAt = $now
        $hit += $a
        if (($a -le 7) -and [bool]$hp.mirror) { [MachineSim]::SetLift([int]($a + 1), (-[double]$c / [double]$hp.zPpm), 0.0) }
    }
    $hp.moves = New-Object System.Collections.ArrayList
    return $hit
}
function Stop-HeadPlcSimMoves { return @(Stop-HpMoves ([double][MachineSim]::Now)) }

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
        # Step S11e: a suspect axis (the server's mask OR the sidecar's own) is not up, as GantryArbiter._homed has it.
        if ((([int]$hp.suspect -bor [int]$hp.suspectLost) -shr $a) -band 1) { $homed = $false }
        if (-not $homed) { return @{ why = 'z_not_up'; ax = $a } }
    }
    return @{ why = ''; ax = -1 }
}

# One status poll: a snapshot of the PLC at this instant, the arbiter's note of it (an ACKED Z item leaves the ledger when its axes read DONE), and
# the sequence number the next ST line carries.
function Invoke-HpPoll([double]$now) {
    $hp = $script:hpsim
    # Regression review rank 41 (sim-contract-05), off unless Set-HeadPlcSimBusyPasses: a poll that falls while a REQ is being written (the command holds the link lock) is a busy
    # pass, head_link_service.py _busy_pass. It reads nothing: it writes an ST from the newest snapshot, with that snapshot's real age and no axis fields, it does not refresh the
    # snapshot the arbiter judges a grant on ("no grant sees this STATUS as an axis snapshot") and it does not sweep the ledger.
    $hp.busyPass = $false
    if ([bool]$hp.busyPasses -and ($null -ne $hp.snap)) {
        $wr = $false
        foreach ($bt in $hp.tickets) { if ([string]$bt.state -ceq 'writing') { $wr = $true } }
        if ($wr) {
            $hp.busyPass = $true
            $hp.pollSeq = [long]$hp.pollSeq + 1
            $hp.nextPollAt = $now + 50.0
            return
        }
    }
    Complete-HpMoves $now
    $snap = @{}
    for ($a = 0; $a -lt 16; $a++) {
        $snap[$a] = @{ cv = [bool]$hp.cv[$a]; count = (Get-HpCount $a $now); busy = (Test-HpAxisBusy $a $now); done = [bool]$hp.doneBit[$a]; aborted = [bool]$hp.aborted[$a] }
    }
    $ds = [long]0
    foreach ($c in $hp.cmds) {
        if (($null -ne $c.doneAt) -and ([double]$c.doneAt -le $now)) { $ds = [long]$c.seq } else { break }
    }
    $snap['done_seq'] = $ds
    $hp.snap = $snap
    $hp.snapAt = $now
    # Step S11d: the sidecar's abort hold counts from the first status in which it saw STOP_EPOCH change (the first status only records it).
    if (([long]$hp.epochSeen -ge 0) -and ([long]$hp.epoch -ne [long]$hp.epochSeen)) { $hp.epochMovedAt = $now }
    $hp.epochSeen = [long]$hp.epoch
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

# The ST line for the last snapshot (head_link_service.py, _st_line). age_ms is 0 unless the age model is on, and the line has the full form unless the last poll was a busy pass.
function Get-HpStLine {
    $hp = $script:hpsim
    $snap = $hp.snap
    $busy = 0; $done = 0; $cvm = 0; $abm = 0
    for ($a = 0; $a -lt 16; $a++) {
        $s = $snap[$a]
        if ([bool]$s.aborted) { $abm = $abm -bor (1 -shl $a) }
        if ([bool]$s.busy) { $busy = $busy -bor (1 -shl $a) }
        if ([bool]$s.done) { $done = $done -bor (1 -shl $a) }
        if ([bool]$s.cv) { $cvm = $cvm -bor (1 -shl $a) }
    }
    $z = @(); $r = @()
    for ($a = 0; $a -lt 8; $a++) { $z += [string]$snap[$a].count; $r += [string]$snap[8 + $a].count }
    $wdog = 0
    if ([string]$hp.state -ceq 'WDOG_TRIPPED') { $wdog = 1 }
    # Without the arm model the host-heartbeat age is 0 and the policy word reads 1, as the S12b tests need them; with it both are the model's.
    $hbAge = 0
    $vpol = 1
    if ([bool]$hp.armModel) {
        $hbAge = Get-HpHbAge ([double][MachineSim]::Now)
        $vpol = [long]$hp.activePolicy
    }
    # Regression review rank 41 (sim-contract-05): age_ms is 0 unless the age model is on (Set-HeadPlcSimStAge), and the busy form (a pass that had no axis read: see
    # Invoke-HpPoll) carries no done, aborted, cv, z or r and always the real age of the snapshot it repeats, as head_link_service.py _busy_pass and _st_line do.
    $ageMs = [long]0
    if ([bool]$hp.busyPass -or [bool]$hp.stAgeReal) {
        if ($null -ne $hp.snapAt) { $ageMs = [long][Math]::Max(0.0, [Math]::Floor([double][MachineSim]::Now - [double]$hp.snapAt)) }
        if ([bool]$hp.stAgeReal) { $ageMs = $ageMs + [long][Math]::Floor([double]$hp.stAgeExtraMs) }
    }
    $stHead = 'ST age_ms=' + [string]$ageMs + ' epoch=' + [string]$hp.epoch + ' boot=' + [string]$hp.boot + ' fault=' + [string]$hp.fault + ' fcode=' + [string]$hp.fcode + ' state=' + [string]$hp.state + ' cause=' + [string]$hp.cause + ' link=up contract=ok ack_seq=' + [string]$hp.seq + ' hb_age=' + [string]$hbAge + ' wdog=' + [string]$wdog + ' busy=' + [string]$busy + ' valve_cmd=' + [string]$hp.valveCmd + ' valve_state=' + [string]$hp.valveState + ' valve_policy=' + [string]$vpol + ' done_seq=' + [string]$snap['done_seq']
    $axisPart = ''
    if (-not [bool]$hp.busyPass) {
        $axisPart = ' done=' + [string]$done + ' aborted=' + [string]$abm + ' cv=' + [string]$cvm + ' z=' + ($z -join ':') + ' r=' + ($r -join ':')
    }
    $stTail = ' suspect=' + [string]([int]$hp.suspect -bor [int]$hp.suspectLost) + ' awdog=' + [string]$hp.activeWdog + ' afm=' + [string]$hp.faultMask
    return ($stHead + $axisPart + $stTail)
}

# The host-heartbeat age the model reports: ms since the last beat, 0 at the start. A model of the PLC's HOST_HB_AGE, not a measurement.
function Get-HpHbAge([double]$now) {
    $age = [long][Math]::Round($now - [double]$script:hpsim.beatAt)
    if ($age -lt 0) { $age = 0 }
    return $age
}

# Section 7.1, as the fake models it: the beat reaches the PLC while the last LEASE is fresh (1.5 s), the PLC is ARMED or the Reset window is open, and,
# outside the window, the stop generation equals the arm generation; and the PLC's watchdog (in IDLE and ARMED) trips when the age passes the window in
# force. A trip latches WDOG_TRIPPED, cause WATCHDOG, and moves STOP_EPOCH. Only with armModel.
function Update-HpBeat([double]$now) {
    $hp = $script:hpsim
    if (-not [bool]$hp.armModel) { return }
    $fresh = (($null -ne $hp.leaseAt) -and (($now - [double]$hp.leaseAt) -lt 1500.0))
    $armed = ([string]$hp.state -ceq 'ARMED')
    $window = [bool]$hp.leaseResetWin
    $beat = ($fresh -and ($armed -or $window) -and ($window -or ([long]$hp.leaseStopGen -eq [long]$hp.leaseArmGen)) -and (-not [bool]$hp.hbBlocked) -and [bool]$hp.linkUp)
    if ($beat) { $hp.beatAt = $now }
    $age = Get-HpHbAge $now
    $running = ((([string]$hp.state -ceq 'IDLE') -or $armed))
    if ($running -and ($age -gt [long]$hp.activeWdog)) {
        $hp.state = 'WDOG_TRIPPED'
        $hp.cause = 'WATCHDOG'
        $hp.epoch = [long]$hp.epoch + 1
        [void]$hp.sessionLog.Add(@{ at = $now; what = 'watchdog_trip'; age = $age })
    }
}

# The PLC accepts a ticket (ACKED): its SEQ, and the move or the valve write takes effect. A Z move starts the physical lift (the count mirror).
function Start-HpTicket($t, [double]$now) {
    $hp = $script:hpsim
    $hp.seq = [long]$hp.seq + 1
    $t.seq = [long]$hp.seq
    $cmd = @{ seq = [long]$t.seq; doneAt = $null }
    [void]$hp.cmds.Add($cmd)
    if ([string]$t.op -ceq 'VALVE_SET') {
        $hp.valveCmd = (([long]$hp.valveCmd -band (-bnot [long]$t.mask)) -bor ([long]$t.value -band [long]$t.mask)) -band 0xFF
        $hp.valveState = [long]$hp.valveCmd
        $cmd.doneAt = $now
    } elseif (@('MOVE_ABS', 'MOVE_REL') -cnotcontains [string]$t.op) {
        # ARM, CLEAR_FAULT and SET_COUNT (Step S11d: it names axes, and moves none): done at the ACK, with the effect in Invoke-HpSessionEffect.
        $cmd.doneAt = $now
    } else {
        $maxDur = 0.0
        for ($i = 0; $i -lt @($t.axes).Count; $i++) {
            $a = [int]$t.axes[$i]
            $from = Get-HpCount $a $now
            $to = [long]$t.tgt[$i]
            if ([string]$t.op -ceq 'MOVE_REL') { $to = $from + [long]$t.tgt[$i] }
            $dur = Get-HpMoveMs ([double]($to - $from)) ([double]$t.spd[$i]) ([double]$t.acc[$i])
            # Step g1-50: the hardware run-on (mock_plc_serve.py run_on_ms): a move that has a profile stays BUSY for this much longer than the profile says.
            if ($dur -gt 0.0) { $dur = $dur + [double]$hp.runOnMs }
            $hp.doneBit[$a] = $false
            $hp.aborted[$a] = $false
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

# Step g1-47, both modes: the two refusals that come first at dispatch (head_link_service.py, _refusal: _down_refusal, then plc_link's REHOME_REQUIRED for a move and
# an ON valve). A link that is not up refuses every REQ link_down; an unacknowledged PLC restart refuses MOVE_ABS, MOVE_REL and a VALVE_SET with an ON bit
# rehome_required until an ACKRESTART that names the boot is answered.
function Get-HpLinkRefusal($t) {
    $hp = $script:hpsim
    if (-not [bool]$hp.linkUp) { return 'link_down' }
    $op = [string]$t.op
    if ([bool]$hp.rehomePending) {
        $onBits = (($op -ceq 'VALVE_SET') -and (([long]$t.mask -band [long]$t.value) -ne 0))
        if (($op -ceq 'MOVE_ABS') -or ($op -ceq 'MOVE_REL') -or $onBits) { return 'rehome_required' }
    }
    return ''
}

# Step S11c (armModel only): the session command ARM or CLEAR_FAULT as the PLC and the sidecar take it. The sidecar's dispatch refusals come first, in the
# order of head_link_service.py (_s9_refusal, then _session_refusal): an unconfirmed command (unresolved), a stale lease, a PLC restart not acknowledged
# (rehome_required), a heartbeat older than the window in force (host_silent), then ARM while ARMED (already_armed) and CLEAR_FAULT for an epoch that is not
# the PLC's (not_reset). Returns the why word, or ''. The author's model of the order; the sidecar's own test is test_head_link_service.py.
function Get-HpDispatchRefusal($t, [double]$now) {
    $hp = $script:hpsim
    $op = [string]$t.op
    # Step S11d: a move or a SET_COUNT meets the sidecar's unresolved, abort_hold and busy refusals (section 3.4), in that order, on its axes.
    if (@('MOVE_ABS', 'MOVE_REL', 'SET_COUNT') -ccontains $op) {
        if (($null -ne $hp.lostSeq) -or ($null -ne $hp.inflight)) { return 'unresolved' }
        foreach ($a in @($t.axes)) {
            if ([bool]$hp.aborted[[int]$a] -and ($null -ne $hp.epochMovedAt) -and (($now - [double]$hp.epochMovedAt) -lt [double]$hp.abortHoldMs)) { return 'abort_hold' }
        }
        foreach ($a in @($t.axes)) { if (Test-HpAxisBusy ([int]$a) $now) { return 'busy' } }
        return ''
    }
    if (($op -cne 'ARM') -and ($op -cne 'CLEAR_FAULT')) { return '' }
    if (($null -ne $hp.lostSeq) -or ($null -ne $hp.inflight)) { return 'unresolved' }
    if (($null -eq $hp.leaseAt) -or (($now - [double]$hp.leaseAt) -ge 1500.0)) { return 'lease' }
    if ([bool]$hp.rehomePending) { return 'rehome_required' }
    if ((Get-HpHbAge $now) -gt [long]$hp.activeWdog) { return 'host_silent' }
    if (($op -ceq 'ARM') -and ([string]$hp.state -ceq 'ARMED')) { return 'already_armed' }
    if ($op -ceq 'CLEAR_FAULT') {
        if ([int]$hp.epochDrift -gt 0) { $hp.epochDrift = [int]$hp.epochDrift - 1; $hp.epoch = [long]$hp.epoch + 1 }
        if ([long]$t.epoch -ne [long]$hp.epoch) { return 'not_reset' }
    }
    return ''
}

# The PLC's own answer to ARM or CLEAR_FAULT at the moment it consumes the SEQ: '' for accepted, else the slug the sidecar reports as REFUSED why=. ARM is
# refused WDOG_TRIPPED or STOP_LATCHED by the latch, FAULT_ACTIVE by a fault, and CONFIG_INVALID by a CAP word that reads 0 or by a config word out of its range
# (the watchdog window outside 200 to 5000, a policy word that is not 0 or 1). CLEAR_FAULT is refused NOT_RESET for an epoch that is not the PLC's and
# FAULT_ACTIVE while the fault condition persists (faultActive). The author's model.
# The PLC's state gate (mock_plc._gate): the first of wdog_tripped, stop_latched, not_armed, or ''. FAULT is a stop latch in the mock (a fault is a stop event), but
# this fake has always read it as not armed for a move, and keeps doing so.
function Get-HpPlcGate {
    $st0 = [string]$script:hpsim.state
    if ($st0 -ceq 'WDOG_TRIPPED') { return 'wdog_tripped' }
    if ($st0 -ceq 'STOP_LATCHED') { return 'stop_latched' }
    if ($st0 -cne 'ARMED') { return 'not_armed' }
    return ''
}

function Get-HpPlcRejection($t, [double]$now) {
    $hp = $script:hpsim
    $op = [string]$t.op
    # Step g1-45: VALVE_SET, as mock_plc._valve_set has it: an ON bit needs the state gate first, then mask 0, a bit above 0xFF in mask or value, or a value bit
    # outside the mask is valve_mask. (The sidecar refuses a value bit outside the mask at receipt, before this: Receive-HpReq.)
    if ($op -ceq 'VALVE_SET') {
        $vm = [long]$t.mask
        $vv = [long]$t.value
        if (($vv -band $vm) -ne 0) {
            $g = Get-HpPlcGate
            if ($g -ne '') { return $g }
        }
        if (($vm -eq 0) -or ((($vm -bor $vv) -band 0xFF00) -ne 0) -or (($vv -band (-bnot $vm) -band 0xFFFF) -ne 0)) { return 'valve_mask' }
        return ''
    }
    # Step S11d: MOVE_ABS, MOVE_REL and SET_COUNT, as INTERFACE.md section 4 has them: the state gate (wdog_tripped, stop_latched, not_armed), then per axis in ascending
    # order axis_fault, busy, count_invalid and limit. A MOVE_REL on a Z whose count is not valid is accepted only for a delta above 0, with no limit check.
    if (@('MOVE_ABS', 'MOVE_REL', 'SET_COUNT') -ccontains $op) {
        $g0 = Get-HpPlcGate
        if ($g0 -ne '') { return $g0 }
        $zlo = [long]-4200
        if (($null -ne $hp.cfg) -and $hp.cfg.ContainsKey('zlo')) { $zlo = [long]$hp.cfg.zlo }
        $ax0 = @($t.axes | Sort-Object)
        for ($i0 = 0; $i0 -lt $ax0.Count; $i0++) {
            $a0 = [int]$ax0[$i0]
            if ((([long]$hp.faultMask -shr $a0) -band 1) -eq 1) { return 'axis_fault' }
            if (Test-HpAxisBusy $a0 $now) { return 'busy' }
            if ($op -ceq 'SET_COUNT') { continue }
            $idx = [array]::IndexOf(@($t.axes), $ax0[$i0])
            $tg = [long]$t.tgt[$idx]
            $valid = [bool]$hp.cv[$a0]
            if ($op -ceq 'MOVE_ABS') {
                if (-not $valid) { return 'count_invalid' }
                if (($a0 -le 7) -and (($tg -lt $zlo) -or ($tg -gt 0))) { return 'limit' }
            } else {
                if (($a0 -le 7) -and (-not $valid)) {
                    if ($tg -le 0) { return 'count_invalid' }
                } elseif ($a0 -le 7) {
                    $c0 = [long](Get-HpCount $a0 $now) + $tg
                    if (($c0 -lt $zlo) -or ($c0 -gt 0)) { return 'limit' }
                }
            }
        }
        return ''
    }
    if ($op -ceq 'ARM') {
        $st = [string]$hp.state
        if ($st -ceq 'WDOG_TRIPPED') { return 'wdog_tripped' }
        if ($st -ceq 'STOP_LATCHED') { return 'stop_latched' }
        if (($st -ceq 'FAULT') -or [bool]$hp.faultActive) { return 'fault_active' }
        if ([bool]$hp.capZero) { return 'config_invalid' }
        if ($null -ne $hp.cfg) {
            if (([long]$hp.cfg.wdog -lt 200) -or ([long]$hp.cfg.wdog -gt 5000)) { return 'config_invalid' }
            if (([long]$hp.cfg.vpol -ne 0) -and ([long]$hp.cfg.vpol -ne 1)) { return 'config_invalid' }
        }
        return ''
    }
    if ($op -ceq 'CLEAR_FAULT') {
        # Step g1-48 (mock_plc._clear_fault): a PLC that holds no latch (not STOP_LATCHED, WDOG_TRIPPED or FAULT) answers 0 and checks nothing.
        if (@('STOP_LATCHED', 'WDOG_TRIPPED', 'FAULT') -cnotcontains [string]$hp.state) { return '' }
        if ([long]$t.epoch -ne [long]$hp.epoch) { return 'not_reset' }
        if ([bool]$hp.faultActive) { return 'fault_active' }
        return ''
    }
    return ''
}

# An accepted ARM or CLEAR_FAULT takes effect. ARM latches the config words (ACTIVE_WDOG_MS and ACTIVE_VALVE_POLICY) and sets ARMED; with no CFG written the
# PLC's defaults (500 ms, policy 0) are latched. The armLatch injection replaces what is latched (a PLC that holds other words than the ones sent).
# CLEAR_FAULT clears the latch, the fault and the axis fault mask and leaves IDLE. The beat's age restarts at the ARM, as a PLC that has just been written to.
function Invoke-HpSessionEffect($t, [double]$now) {
    $hp = $script:hpsim
    if (-not [bool]$hp.armModel) { return }
    $op = [string]$t.op
    # An op the PLC accepts and does nothing about (ACKED, and the status does not change): the host reads the effect from ST, not from the ticket.
    if (([string]$hp.ignoreOp -ceq $op) -and ($op -cne '')) { return }
    if ($op -ceq 'ARM') {
        $w = [long]500
        $p = [long]0
        if ($null -ne $hp.cfg) { $w = [long]$hp.cfg.wdog; $p = [long]$hp.cfg.vpol }
        if ($null -ne $hp.armLatch) { $w = [long]$hp.armLatch.wdog; $p = [long]$hp.armLatch.policy }
        if ([double]$hp.armLateMs -gt 0.0) {
            $hp.armPending = @{ at = $now + [double]$hp.armLateMs; wdog = $w; policy = $p }
            [void]$hp.sessionLog.Add(@{ at = $now; what = 'arm_pending'; late_ms = [double]$hp.armLateMs })
            return
        }
        $hp.activeWdog = $w
        $hp.activePolicy = $p
        $hp.state = 'ARMED'
        $hp.cause = 'NONE'
        $hp.armCount = [long]$hp.armCount + 1
        [void]$hp.sessionLog.Add(@{ at = $now; what = 'arm'; wdog = $w; policy = $p })
    }
    if ($op -ceq 'SET_COUNT') {
        # The operator's zero (INTERFACE.md section 4.5): the count becomes the REQ's val, COUNT_VALID is set, ABORTED is cleared. The PLC checks nothing about where
        # the nozzle is: it takes the word (residual 13).
        foreach ($a in @($t.axes)) {
            $hp.counts[[int]$a] = [long]$t.val
            $hp.cv[[int]$a] = $true
            $hp.aborted[[int]$a] = $false
            # Step S11e: an accepted SET_COUNT is the operator's declared zero on the axis, so the sidecar's own suspicion of it ends (_settle_req). The server's mask is not touched.
            if ([int]$a -le 7) { $hp.suspectLost = [int]$hp.suspectLost -band (-bnot (1 -shl [int]$a)) -band 255 }
        }
        [void]$hp.sessionLog.Add(@{ at = $now; what = 'set_count'; axes = @($t.axes); val = [long]$t.val })
    }
    if ($op -ceq 'CLEAR_FAULT') {
        # Step g1-48: with no latch the PLC returns 0 and changes nothing, and in particular it does not disarm (mock_plc._clear_fault).
        if (@('STOP_LATCHED', 'WDOG_TRIPPED', 'FAULT') -cnotcontains [string]$hp.state) {
            [void]$hp.sessionLog.Add(@{ at = $now; what = 'clear_fault_noop'; epoch = [long]$t.epoch; state = [string]$hp.state })
            return
        }
        $hp.state = 'IDLE'
        $hp.cause = 'NONE'
        $hp.fault = [long]0
        $hp.fcode = [long]0
        $hp.faultMask = [long]0
        $hp.stopFlag = $false
        [void]$hp.sessionLog.Add(@{ at = $now; what = 'clear_fault'; epoch = [long]$t.epoch })
    }
}

# The CFG jobs and the verb jobs of the sidecar's link worker, run when their (author's) 60 ms are up: a job queued under an older stop generation is
# DROPPED (why=stop); a CFG is answered by cfgMode (ok, write_failed, drop, silent); RESOLVE and ACKRESTART by the rules of head_link_service.py
# (_do_resolve, _do_ackrestart). One terminal RES each. armModel only.
function Step-HpJobs([double]$now) {
    $hp = $script:hpsim
    if (-not [bool]$hp.armModel) { return }
    $due = @()
    $rest = New-Object System.Collections.ArrayList
    foreach ($j in $hp.cfgJobs) { if ($now -ge [double]$j.readyAt) { $due += $j } else { [void]$rest.Add($j) } }
    $hp.cfgJobs = $rest
    foreach ($j in $due) {
        $mode = [string]$hp.cfgMode
        if ($mode -ceq 'silent') { continue }
        if (([long]$j.gen -ne [long]$hp.stopCount) -or ($mode -ceq 'drop')) { Add-HpOut ('RES id=' + [string]$j.id + ' st=DROPPED why=stop'); continue }
        if ($mode -ceq 'write_failed') { Add-HpOut ('RES id=' + [string]$j.id + ' st=REFUSED why=write_failed'); continue }
        $hp.cfg = $j.words
        [void]$hp.sessionLog.Add(@{ at = $now; what = 'cfg'; words = $j.words })
        Add-HpOut ('RES id=' + [string]$j.id + ' st=DONE')
    }
    $dueV = @()
    $restV = New-Object System.Collections.ArrayList
    foreach ($j in $hp.verbs) { if ($now -ge [double]$j.readyAt) { $dueV += $j } else { [void]$restV.Add($j) } }
    $hp.verbs = $restV
    foreach ($j in $dueV) {
        if ([long]$j.gen -ne [long]$hp.stopCount) { Add-HpOut ('RES id=' + [string]$j.id + ' st=DROPPED why=stop'); continue }
        Invoke-HpVerbJob $j $now
    }
}

function Test-HpLeaseFresh([double]$now) {
    $hp = $script:hpsim
    return (($null -ne $hp.leaseAt) -and (($now - [double]$hp.leaseAt) -lt 1500.0))
}

function Invoke-HpVerbJob($j, [double]$now) {
    $hp = $script:hpsim
    $id = [string]$j.id
    $f = $j.f
    # Step g1-49: SUSPECT is no longer a verb job: it is answered at receipt, in Send-HeadLinkLine.
    if (-not (Test-HpLeaseFresh $now)) { Add-HpOut ('RES id=' + $id + ' st=REFUSED why=lease'); return }
    if ([string]$j.kind -ceq 'ACKRESTART') {
        $boot = ConvertTo-HpLong ([string]$f['boot']) -1
        if ($boot -ne [long]$hp.boot) { Add-HpOut ('RES id=' + $id + ' st=REFUSED why=boot_mismatch'); return }
        if (-not [bool]$hp.rehomePending) { Add-HpOut ('RES id=' + $id + ' st=DONE outcome=nothing boot=' + [string]$boot); return }
        $hp.rehomePending = $false
        [void]$hp.sessionLog.Add(@{ at = $now; what = 'ackrestart'; boot = $boot })
        Add-HpOut ('RES id=' + $id + ' st=DONE outcome=acknowledged boot=' + [string]$boot)
        return
    }
    # RESOLVE id=N [seq=S]
    $seqArg = $null
    if ($f.ContainsKey('seq')) { $seqArg = ConvertTo-HpLong ([string]$f['seq']) -1 }
    $lost = $hp.lostSeq
    if ($null -ne $lost) {
        if (($null -ne $seqArg) -and ([long]$seqArg -ne [long]$lost.seq)) { Add-HpOut ('RES id=' + $id + ' st=REFUSED why=seq_mismatch'); return }
        if (-not [bool]$lost.consumed) { Add-HpOut ('RES id=' + $id + ' st=REFUSED why=not_consumed'); return }
        $hp.lostSeq = $null
        [void]$hp.sessionLog.Add(@{ at = $now; what = 'resolve_lost'; seq = [long]$lost.seq })
        Add-HpOut 'UNRESOLVED seq=none'
        Add-HpOut ('RES id=' + $id + ' st=DONE outcome=lost_consumed ack=ACCEPTED err=none')
        return
    }
    $inf = $hp.inflight
    if ($null -eq $inf) { Add-HpOut ('RES id=' + $id + ' st=DONE outcome=nothing'); return }
    if (($null -ne $seqArg) -and ([long]$seqArg -ne [long]$inf.seq)) { Add-HpOut ('RES id=' + $id + ' st=REFUSED why=seq_mismatch'); return }
    # resolve_stale() stops first, and that stop is confirmed only by a STOPACK that names the PLC's epoch while the latch is up.
    $ack = $hp.stopack
    $confirmed = (($null -ne $ack) -and (-not [bool]$ack.used) -and ([long]$ack.epoch -eq [long]$hp.epoch) -and [bool]$hp.stopFlag)
    if (-not $confirmed) { Add-HpOut ('RES id=' + $id + ' st=REFUSED why=stop_not_confirmed'); return }
    $ack.used = $true
    $hp.inflight = $null
    [void]$hp.sessionLog.Add(@{ at = $now; what = 'resolve_inflight'; seq = [long]$inf.seq })
    Add-HpOut 'UNRESOLVED seq=none'
    Add-HpOut ('RES id=' + $id + ' st=DONE outcome=consumed ack=ACCEPTED err=none')
}

# The fake's own step, every 5 ms of the model and on every read: tickets walk their states, and the PLC is polled.
function Step-HeadPlcSim {
    $hp = $script:hpsim
    if ($null -eq $hp) { return }
    $now = [double][MachineSim]::Now
    # Combined review fix r1-67: a late ARM takes effect now if the PLC is still unlatched (IDLE), and is dropped if a stop latched it meanwhile.
    if (($null -ne $hp.armPending) -and ($now -ge [double]$hp.armPending.at)) {
        $ap = $hp.armPending
        $hp.armPending = $null
        if ([string]$hp.state -ceq 'IDLE') {
            $hp.activeWdog = [long]$ap.wdog
            $hp.activePolicy = [long]$ap.policy
            $hp.state = 'ARMED'
            $hp.cause = 'NONE'
            $hp.armCount = [long]$hp.armCount + 1
            $hp.beatAt = $now
            [void]$hp.sessionLog.Add(@{ at = $now; what = 'arm'; wdog = [long]$ap.wdog; policy = [long]$ap.policy; late = $true })
        } else {
            [void]$hp.sessionLog.Add(@{ at = $now; what = 'arm_dropped'; state = [string]$hp.state })
        }
    }
    Update-HpBeat $now
    foreach ($t in $hp.tickets) {
        $st = [string]$t.state
        if ($st -ceq 'queued') {
            if ([bool]$t.expire) {
                if ($now -ge [double]$t.expireAt) { $t.state = 'expired'; Add-HpOut ('RES id=' + [string]$t.id + ' st=EXPIRED'); [void]$hp.ledger.Remove([string]$t.id) }
            } elseif ($now -ge [double]$t.writeAt) {
                # Step S11c: the sidecar's dispatch checks run just before the first byte, so a refusal replaces WRITING.
                $why = Get-HpLinkRefusal $t
                if (($why -eq '') -and [bool]$hp.armModel) { $why = Get-HpDispatchRefusal $t $now }
                if ($why -ne '') {
                    $t.state = 'refused'
                    Add-HpOut ('RES id=' + [string]$t.id + ' st=REFUSED why=' + $why)
                    # Step g1-46: a command refused before its first byte leaves the Z ledger (GantryArbiter.settle), so the next TOK is judged on what is still in flight.
                    [void]$hp.ledger.Remove([string]$t.id)
                    continue
                }
                $t.state = 'writing'
                Add-HpOut ('RES id=' + [string]$t.id + ' st=WRITING')
                if ($hp.ledger.ContainsKey([string]$t.id)) { $hp.ledger[[string]$t.id].state = 'written' }
            }
        } elseif ($st -ceq 'writing') {
            if ($now -ge [double]$t.ackAt) {
                # Step g1-47: a write that was in flight when the link went down is not known to have landed.
                if ([bool]$t.lost -or (-not [bool]$hp.linkUp)) {
                    # Combined review fix r1-67 (lostRuns): the PLC took the command and the answer was lost.
                    if ([bool]$t.lost -and [bool]$hp.lostRuns) { Start-HpTicket $t $now; Invoke-HpSessionEffect $t $now }
                    $t.state = 'lost'
                    Add-HpOut ('RES id=' + [string]$t.id + ' st=LOST why=unconfirmed outcome=unknown')
                    if ($hp.ledger.ContainsKey([string]$t.id)) { $hp.ledger[[string]$t.id].state = 'lost' }
                } else {
                    $rej = ''
                    if ([bool]$hp.armModel) { $rej = Get-HpPlcRejection $t $now }
                    if ($rej -ne '') {
                        $t.state = 'refused'
                        Add-HpOut ('RES id=' + [string]$t.id + ' st=REFUSED why=' + $rej)
                        # Step g1-46: a command the PLC rejected was never run, so its ledger entry goes (GantryArbiter.settle: REJECTED leaves the ledger).
                        [void]$hp.ledger.Remove([string]$t.id)
                        continue
                    }
                    $t.state = 'acked'
                    Start-HpTicket $t $now
                    Invoke-HpSessionEffect $t $now
                    Add-HpOut ('RES id=' + [string]$t.id + ' st=ACKED seq=' + [string]$t.seq)
                    if ($hp.ledger.ContainsKey([string]$t.id)) { $hp.ledger[[string]$t.id].state = 'acked'; $hp.ledger[[string]$t.id].seq = [long]$t.seq }
                }
            }
        }
    }
    Step-HpJobs $now
    Complete-HpMoves $now
    # Step g1-47: a link that is down is not polled (the sidecar reads no status), so the last snapshot ages and the arbiter's stale_st becomes reachable.
    if ((-not [bool]$hp.silent) -and [bool]$hp.linkUp -and ($now -ge [double]$hp.nextPollAt)) { Invoke-HpPoll $now }
}

# A REQ, as the sidecar answers it on receipt: SUBMITTED, then QUEUED or the first refusal. The later states are the step's.
function Receive-HpReq($f, [double]$now) {
    $hp = $script:hpsim
    $id = ConvertTo-HpLong ([string]$f['id']) -1
    $op = [string]$f['op']
    $rec = @{ id = $id; op = $op; ax = [string]$f['ax']; tgt = [string]$f['tgt']; want = [string]$f['want']; at = $now; mask = [string]$f['mask']; value = [string]$f['value'] }
    [void]$hp.reqLog.Add($rec)
    Add-HpOut ('SUBMITTED id=' + [string]$id)
    if (($null -ne $hp.refuseNext) -and (([string]$hp.refuseNextOp -ceq '') -or ([string]$hp.refuseNextOp -ceq $op))) {
        $why = [string]$hp.refuseNext
        $hp.refuseNext = $null
        $hp.refuseNextOp = ''
        Add-HpOut ('RES id=' + [string]$id + ' st=REFUSED why=' + $why)
        return
    }
    # Step g1-45 (parse_req): a VALVE_SET whose value has a bit outside its mask is refused valve_mask at receipt, and a mask or value that is not 0..65535 is bad_req.
    if ($op -ceq 'VALVE_SET') {
        $pm = ConvertTo-HpLong ([string]$f['mask']) -1
        $pv = ConvertTo-HpLong ([string]$f['value']) -1
        if (($pm -lt 0) -or ($pm -gt 65535) -or ($pv -lt 0) -or ($pv -gt 65535)) { Add-HpOut ('RES id=' + [string]$id + ' st=REFUSED why=bad_req'); return }
        if (($pv -band (-bnot $pm)) -ne 0) { Add-HpOut ('RES id=' + [string]$id + ' st=REFUSED why=valve_mask'); return }
    }
    $isMove = (($op -ceq 'MOVE_ABS') -or ($op -ceq 'MOVE_REL'))
    $axes = @()
    if ($isMove) { $axes = @(ConvertTo-HpLongList ([string]$f['ax'])) }
    # Step S11d: a SET_COUNT names its axes too, but it is not a move: no token, no ledger.
    $scAxes = @()
    if ($op -ceq 'SET_COUNT') { $scAxes = @(ConvertTo-HpLongList ([string]$f['ax'])) }
    $isZ = $false
    foreach ($a in $axes) { if ([long]$a -le 7) { $isZ = $true } }
    if ($isZ -and ([string]$f['want'] -cne 'Z')) { Add-HpOut ('RES id=' + [string]$id + ' st=REFUSED why=token'); return }
    if ($isZ -and [bool]$hp.held) { Add-HpOut ('RES id=' + [string]$id + ' st=REFUSED why=token'); return }
    if ($isZ) { $hp.ledger[[string]$id] = @{ state = 'queued'; axes = @($axes); seq = [long]-1 } }
    # Combined review fix r1-67: a lost-next injection that names an op waits for that op.
    $lostNow = ([bool]$hp.lostNext -and (([string]$hp.lostNextOp -ceq '') -or ([string]$hp.lostNextOp -ceq $op)))
    if ($lostNow) { $hp.lostNext = $false; $hp.lostNextOp = '' }
    $expireNow = ([bool]$hp.expireNext -and (([string]$hp.expireNextOp -ceq '') -or ([string]$hp.expireNextOp -ceq $op)))
    if ($expireNow) { $hp.expireNext = $false; $hp.expireNextOp = '' }
    $writeAt = [Math]::Max($now, [double]$hp.writerFreeAt) + [double]$hp.writeMs
    $ackAt = $writeAt + [double]$hp.ackMs
    $hp.writerFreeAt = $ackAt
    $tAxes = @($axes)
    if ($op -ceq 'SET_COUNT') { $tAxes = @($scAxes) }
    $t = @{ id = $id; state = 'queued'; op = $op; axes = @($tAxes); val = (ConvertTo-HpLong ([string]$f['val'])); tgt = @(ConvertTo-HpLongList ([string]$f['tgt'])); spd = @(ConvertTo-HpLongList ([string]$f['spd'])); acc = @(ConvertTo-HpLongList ([string]$f['acc']))
        mask = (ConvertTo-HpLong ([string]$f['mask'])); value = (ConvertTo-HpLong ([string]$f['value'])); epoch = (ConvertTo-HpLong ([string]$f['epoch']) -1); writeAt = $writeAt; ackAt = $ackAt; seq = [long]-1
        expire = $expireNow; expireAt = $now + [double]$hp.expireAfterMs; lost = $lostNow }
    [void]$hp.tickets.Add($t)
    Add-HpOut ('RES id=' + [string]$id + ' st=QUEUED')
}

# CFG id=N wdog= vpol= zlo= zspd= zacc= rspd= racc= (section 2.3): the sidecar's answer is one terminal RES and nothing before it (no SUBMITTED, QUEUED or ACKED).
# A line with a word missing or not a whole number is refused bad_cfg at once; otherwise the job waits 60 ms (the author's figure) and is answered by cfgMode.
# Without armModel nothing answers a CFG line (the S12b world has no CFG), and the line is recorded in the receive log only.
function Receive-HpCfg($f, [double]$now) {
    $hp = $script:hpsim
    if (-not [bool]$hp.armModel) { [void]$hp.unhandled.Add('CFG'); return }
    $id = ConvertTo-HpLong ([string]$f['id']) -1
    $words = @{}
    $good = ($id -ge 1)
    foreach ($k in @('wdog', 'vpol', 'zlo', 'zspd', 'zacc', 'rspd', 'racc')) {
        if ((-not $f.ContainsKey($k)) -or (-not [regex]::IsMatch([string]$f[$k], '^-?[0-9]{1,12}$'))) { $good = $false } else { $words[$k] = ConvertTo-HpLong ([string]$f[$k]) }
    }
    if (-not $good) { Add-HpOut ('RES id=' + [string]$id + ' st=REFUSED why=bad_cfg'); return }
    [void]$hp.cfgJobs.Add(@{ id = $id; words = $words; gen = [long]$hp.stopCount; readyAt = $now + 60.0 })
}

# RESOLVE, ACKRESTART and SUSPECT (section 2.3): SUBMITTED at once (a SUSPECT without an id is not answered at all), then one terminal RES after 60 ms.
function Receive-HpVerb([string]$verb, $f, [double]$now) {
    $hp = $script:hpsim
    if (-not [bool]$hp.armModel) { [void]$hp.unhandled.Add($verb); return }
    $id = ConvertTo-HpLong ([string]$f['id']) -1
    if ($id -lt 1) { return }
    Add-HpOut ('SUBMITTED id=' + [string]$id)
    [void]$hp.verbs.Add(@{ id = $id; kind = $verb; f = $f; gen = [long]$hp.stopCount; readyAt = $now + 60.0 })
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
        # Step g1-49 (_on_tok): an id that is not decimal digits is malformed and unanswered.
        if (-not [regex]::IsMatch($id, '^[0-9]{1,18}$')) { $hp.wire.bad_tok = [int]$hp.wire.bad_tok + 1; return 'sent' }
        if ([string]$f['want'] -cne 'G') { Add-HpOut ('DENY id=' + $id + ' why=bad_req'); return 'sent' }
        # Regression review rank 18 (sim-contract-03), GantryArbiter.grant: a TOK while G is held runs the refusals of a first grant too. With one live the answer is DENY and G stays
        # held (nothing is revoked, so no Z move is admitted that was refused before); with none it is a GRANT with the gepoch G already has. The server forgets its grant when it
        # resets and the sidecar does not, so this is the answer a server that lost its token is given.
        $rf = Get-HpArbiterRefusal $now
        if ([string]$rf.why -ne '') {
            $dl = 'DENY id=' + $id + ' why=' + [string]$rf.why
            if ([int]$rf.ax -ge 0) { $dl = $dl + ' ax=' + [string]$rf.ax }
            Add-HpOut $dl
            return 'sent'
        }
        if ([bool]$hp.held) { Add-HpOut ('GRANT id=' + $id + ' tok=G gepoch=' + [string]$hp.gepoch); return 'sent' }
        $hp.held = $true
        $hp.gepoch = [long]$hp.gepoch + 1
        Add-HpOut ('GRANT id=' + $id + ' tok=G gepoch=' + [string]$hp.gepoch)
        return 'sent'
    }
    if ($verb -ceq 'REL') {
        # Step g1-49 (_on_rel): tok must be G, gepoch decimal digits and idle 0 or 1, or the line is malformed and changes nothing.
        if (([string]$f['tok'] -cne 'G') -or (-not [regex]::IsMatch([string]$f['gepoch'], '^[0-9]{1,18}$')) -or (@('0', '1') -cnotcontains [string]$f['idle'])) {
            $hp.wire.bad_rel = [int]$hp.wire.bad_rel + 1
            return 'sent'
        }
        if ([bool]$hp.held -and ((ConvertTo-HpLong ([string]$f['gepoch']) -1) -eq [long]$hp.gepoch) -and ([string]$f['idle'] -ceq '1')) { $hp.held = $false }
        return 'sent'
    }
    if ($verb -ceq 'LEASE') {
        # Step g1-49 (_on_lease): tid, n, stopgen and armgen are decimal digits, resetwin is 0 or 1, fit (absent: 255) is 0..255 and r8ok (absent: 0) is 0 or 1, or the
        # line is bad_lease and changes nothing; a tid that is not the HELLO main_tid is not the main thread's lease (bad_lease_tid), and changes nothing either.
        $dg = '^[0-9]{1,18}$'
        $fitText = '255'
        if ($f.ContainsKey('fit')) { $fitText = [string]$f['fit'] }
        $r8Text = '0'
        if ($f.ContainsKey('r8ok')) { $r8Text = [string]$f['r8ok'] }
        $leaseOk = ([regex]::IsMatch([string]$f['tid'], $dg) -and [regex]::IsMatch([string]$f['n'], $dg) -and [regex]::IsMatch([string]$f['stopgen'], $dg) -and [regex]::IsMatch([string]$f['armgen'], $dg) -and
            (@('0', '1') -ccontains [string]$f['resetwin']) -and [regex]::IsMatch($fitText, $dg) -and ((ConvertTo-HpLong $fitText 256) -le 255) -and (@('0', '1') -ccontains $r8Text))
        if (-not $leaseOk) { $hp.wire.bad_lease = [int]$hp.wire.bad_lease + 1; return 'sent' }
        if ((ConvertTo-HpLong ([string]$f['tid']) -1) -ne [long]$script:headLink.mainTid) { $hp.wire.bad_lease_tid = [int]$hp.wire.bad_lease_tid + 1; return 'sent' }
        $hp.wire.lease = [int]$hp.wire.lease + 1
        $hp.leaseAt = $now
        $hp.fit = [int](ConvertTo-HpLong $fitText 255)
        $hp.r8ok = ($r8Text -ceq '1')
        # Step S11c: the fields the beat conditions of section 7.1 read.
        $hp.leaseResetWin = ([string]$f['resetwin'] -ceq '1')
        $hp.leaseStopGen = ConvertTo-HpLong ([string]$f['stopgen']) 0
        $hp.leaseArmGen = ConvertTo-HpLong ([string]$f['armgen']) 0
        return 'sent'
    }
    if ($verb -ceq 'STOPPED') {
        $hp.held = $false
        $hp.gepoch = [long]$hp.gepoch + 1
        # Step g1-44, corrected by regression review rank 17 (sim-contract-02): a REQ still QUEUED behind the stop ends DROPPED why=stop and never moves an axis; the sidecar's writer
        # drops what a stop generation has overtaken at its last look, before the first byte (QueuedWriter._run_one). A REQ that is already WRITING is past that look: WRITING is
        # announced inside the write, after the generation check (HeadLink._write_command_locked), so the command is on its way to the PLC and the ticket goes on to its own
        # answer (ACKED, or a refusal or LOST as the model says); the sidecar cannot recall it. The ledger is emptied (GantryArbiter.on_stop) and a late ACKED does not put the
        # item back (GantryArbiter.settle ignores an item it does not hold). The first version of this step dropped WRITING tickets too, "the safe side": it was not the sidecar's.
        foreach ($qt in $hp.tickets) {
            if (@('queued') -ccontains [string]$qt.state) {
                $qt.state = 'dropped'
                Add-HpOut ('RES id=' + [string]$qt.id + ' st=DROPPED why=stop')
            }
        }
        $hp.ledger = @{}
        $hp.snapAt = $null
        $hp.stopCount = [long]$hp.stopCount + 1
        return 'sent'
    }
    if ($verb -ceq 'STOPACK') {
        $hp.stopack = @{ fire = (ConvertTo-HpLong ([string]$f['fire']) -1); epoch = (ConvertTo-HpLong ([string]$f['epoch']) -1); at = $now; used = $false }
        return 'sent'
    }
    if ($verb -ceq 'CFG') { Receive-HpCfg $f $now; return 'sent' }
    if ($verb -ceq 'SUSPECT') {
        # Step S11e: the mask replaces the last one at receipt (the reader thread does it); an id asks for an answer, which the verb job gives.
        $sm = 0
        $sax = [string]$f['axes']
        if (($sax -cne 'none') -and ($sax -cne '')) { foreach ($a in (ConvertTo-HpLongList $sax)) { $sm = $sm -bor (1 -shl [int]$a) } }
        if (-not [bool]$hp.suspectIgnore) { $hp.suspect = [int]$sm -band 255 }
        [void]$hp.suspectLog.Add(@{ at = $now; mask = [int]$sm; line = $line; applied = (-not [bool]$hp.suspectIgnore) })
        # Step g1-49 (_on_suspect): an id asks for an answer, and the sidecar gives it at once, on the reader thread, in both modes: SUBMITTED, then RES st=DONE with the
        # effective mask. Not a verb job: no 60 ms wait, and a stop does not drop it.
        if ($f.ContainsKey('id')) {
            $sid = ConvertTo-HpLong ([string]$f['id']) -1
            if ($sid -ge 1) {
                Add-HpOut ('SUBMITTED id=' + [string]$sid)
                Add-HpOut ('RES id=' + [string]$sid + ' st=DONE suspect=' + [string]([int]$hp.suspect -bor [int]$hp.suspectLost))
            }
        }
        return 'sent'
    }
    if (($verb -ceq 'RESOLVE') -or ($verb -ceq 'ACKRESTART')) { Receive-HpVerb $verb $f $now; return 'sent' }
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
    if ((-not [bool]$hp.silent) -and [bool]$hp.linkUp -and ($null -ne $hp.snap) -and ([long]$hp.pollSeq -gt [long]$hp.stSentSeq)) {
        $hp.stSentSeq = [long]$hp.pollSeq
        $lines += (Get-HpStLine)
    }
    return $lines
}

# ---- Step S11c: the stop leg's seams, replaced under the arm model (they delegate to the server's own functions when armModel is not set) ----
# The server's Invoke-HeadPlcStopFire, Get-HeadPlcStopLegUp and Get-HeadPlcFireVerdict reach the C# stop leg, which a test has no socket for. Under the arm model
# a fire is recorded here, the PLC latches (STOP_LATCHED, cause STOP_REQ, STOP_EPOCH + 1: the author's model), and the server's REAL Send-HeadLinkStopped
# follows, so the server's stop generation moves exactly as a served stop moves it. The verdict comes 100 ms after the fire (the author's figure), in the mode
# verdictMode names.
if ($null -eq $script:hpsimOrigStopLegUp) { $script:hpsimOrigStopLegUp = ${function:Get-HeadPlcStopLegUp} }
if ($null -eq $script:hpsimOrigFireVerdict) { $script:hpsimOrigFireVerdict = ${function:Get-HeadPlcFireVerdict} }

function Invoke-HeadPlcStopFire([string]$src) {
    $hp = $script:hpsim
    if (($null -eq $hp) -or (-not [bool]$hp.armModel)) { return (& $script:hpsimOrigStopFire $src) }
    $now = [double][MachineSim]::Now
    $seq = [int]($hp.fires.Count + 1)
    $out = 'SENT'
    $why = 'the STOP_REQ write left this PC (the fake)'
    $latched = $false
    if (-not [bool]$hp.legUp) {
        $out = 'NOT_SENT'
        $seq = -1
        $why = 'the stop connection is down (the fake)'
    } else {
        # Step S11d: a stop that fires while a move is in flight ABORTS it (INTERFACE.md section 5.1): the count stays where it had got to, COUNT_VALID clears,
        # ABORTED is set and DONE is not, and DONE_SEQ moves on without a DONE for that ticket. The mirrored physical lift stops where the count is.
        # Step g1-48: with noStopLatch (mock_plc_serve's no_stop_latch) the STOP_REQ is consumed and counted and nothing latches: no abort, no STOP_EPOCH step, no state
        # change. The write left this PC either way, so the outcome is SENT, and the fire record says whether the PLC latched.
        if (-not [bool]$hp.noStopLatch) {
            Stop-HpMoves $now
            $hp.stopFlag = $true
            if ([string]$hp.state -cne 'FAULT') { $hp.state = 'STOP_LATCHED' }
            $hp.cause = 'STOP_REQ'
            $hp.epoch = [long]$hp.epoch + 1
            $latched = $true
            # Step g1-45 (INTERFACE.md section 5.1): under ACTIVE_VALVE_POLICY = DROP the stop zeroes VALVE_CMD (all eight outputs off); HOLD leaves it.
            if ([long]$hp.activePolicy -eq 1) { $hp.valveCmd = [long]0; $hp.valveState = [long]0 }
        }
    }
    [void]$hp.fires.Add(@{ src = $src; seq = $seq; at = $now; outcome = $out; epochAfter = [long]$hp.epoch; latched = $latched })
    [void]$hp.sessionLog.Add(@{ at = $now; what = 'stop'; src = $src; outcome = $out })
    try { [void](Send-HeadLinkStopped) } catch { }
    return @{ outcome = $out; seq = $seq; why = $why }
}

function Get-HeadPlcStopLegUp {
    $hp = $script:hpsim
    if (($null -eq $hp) -or (-not [bool]$hp.armModel)) { return (& $script:hpsimOrigStopLegUp) }
    return [bool]$hp.legUp
}

function Get-HeadPlcFireVerdict([int]$seq) {
    $hp = $script:hpsim
    if (($null -eq $hp) -or (-not [bool]$hp.armModel)) { return (& $script:hpsimOrigFireVerdict $seq) }
    $none = @{ done = $false; verdict = ''; detail = '' }
    $mode = [string]$hp.verdictMode
    if ($mode -ceq 'none') { return $none }
    foreach ($fr in $hp.fires) {
        if ([int]$fr.seq -ne $seq) { continue }
        if (([double][MachineSim]::Now - [double]$fr.at) -lt 100.0) { return $none }
        # Step g1-48: in 'auto' (the default) the verdict is what the fake's PLC did, not an injection: a stop that was written and that the PLC latched (STOP_EPOCH
        # stepped) is ACKNOWLEDGED, a stop that was written and latched nothing is SENT NOT CONFIRMED (the dangerous outcome), and one that was not written is NOT SENT.
        # The named modes stay what they were: a forced verdict.
        $v = $mode
        if ($mode -ceq 'auto') {
            if ([string]$fr.outcome -ceq 'NOT_SENT') { $v = 'NOT SENT' }
            elseif ([bool]$fr.latched) { $v = 'ACKNOWLEDGED' }
            else { $v = 'SENT NOT CONFIRMED' }
        }
        return @{ done = $true; verdict = $v; detail = ('the fake''s verdict ' + $v) }
    }
    return $none
}

