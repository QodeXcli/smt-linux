# Offline test of the Reset homing cycle and the sensor check in webui-server.ps1, against a
# simulated ZMC. Moves nothing: it never loads zmotion.dll and opens no socket.
#
# It parses the server, takes its REAL top-level functions and configuration, swaps the
# controller (Zmc-Exec), the two UDP links and the clock for a simulator, and runs the real
# /api/datum/reset, /api/datum/home and /api/io/datum-check handler bodies. The simulated
# gantry has a home sensor 3 mm in from each home-side end stop, end stops at both ends
# (hitting one is a failure), Y2 following Y1, a stop that decelerates past where it was
# cancelled, and switches for the things this repo could not confirm on the real controller:
# the sensor's polarity, and whether Y2 follows a redefinition of Y1's position. It also
# counts every write to Y1's counters while Y2 is linked: the home search must make none. And
# since RAPIDSTOP ends the Y2 link, after which each Y side brakes on its own parameters, it
# fails any RAPIDSTOP that finds the linked Y axes with different braking parameters.
#
#   pwsh -NoProfile -File scripts/test_homing_sim.ps1
#
# ⚠ A simulator built from the same reading of the ZMotion documentation as the server. It
# proves the server does what it intends in each case; it cannot prove the intent matches the
# controller. The first home on the machine is still run with a hand on the E-stop.
param([string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"))
$ErrorActionPreference = 'Stop'
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Server, [ref]$tokens, [ref]$errs)
$top = $ast.EndBlock.Statements
$defs = ($top | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$stateNames = 'cal', 'gantryCfg', 'homingCfg', 'headCfg', 'motionCfg', 'motionLevels', 'motionLimits', 'axisAlarmMask', 'machineState', 'nozzleLetters'
$stateNames += 'script:boardInit', 'script:boardInitGraceMs', 'script:gantrySilentMs', 'script:streamRecorded', 'script:stateSaved', 'script:jsonAtomicBeforeSwap'  # plan step 9: the supervision and state-file state (webui-server.ps1)
$state = ($top | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $stateNames -contains $_.Left.VariablePath.UserPath } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$homeIf = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '$urlPath -eq "/api/datum/home"' }, $true) | Select-Object -First 1
$homeBody = $homeIf.Clauses[0].Item2.Extent.Text; $homeBody = $homeBody.Substring(1, $homeBody.Length - 2)
$resetIf = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '$urlPath -eq "/api/datum/reset"' }, $true) | Select-Object -First 1
$resetBody = $resetIf.Clauses[0].Item2.Extent.Text; $resetBody = $resetBody.Substring(1, $resetBody.Length - 2)
$checkIf = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '$urlPath -eq "/api/io/datum-check"' }, $true) | Select-Object -First 1
$checkBody = $checkIf.Clauses[0].Item2.Extent.Text; $checkBody = $checkBody.Substring(1, $checkBody.Length - 2)

$GantryIp = "192.168.1.116"; $HeadIp = "192.168.2.116"; $ZmcIp = "192.168.0.11"
$controllerConnected = $true; $zmcHandle = [IntPtr]1
$feederSync = @{ queue = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList)) }
$defs = $defs.Replace('[System.Diagnostics.Stopwatch]::StartNew()', '(New-SimWatch)')
$homeBody = $homeBody.Replace('[System.Diagnostics.Stopwatch]::StartNew()', '(New-SimWatch)')
. ([scriptblock]::Create($defs))
. ([scriptblock]::Create($state))

# ------------------------------- the simulated controller -------------------------------
function New-Sim([hashtable]$o) {
    $ppm = 500.0
    $s = @{
        t = 0.0; base = 0; wdog = 0; link = $true; ratio = -1; log = New-Object System.Collections.ArrayList
        ax = @{}; inv = @{}; crash = ""; maxRack = 0.0; minH = @{ 0 = 1e9; 1 = 1e9 }; followRedefine = [bool]$o.followRedefine
        darkOn = $(if ($null -ne $o.darkOn) { [bool]$o.darkOn } else { $true }); redefLinked = 0; stopMismatch = @()
        stopAt = $(if ($o.stopAt) { [double]$o.stopAt } else { 1e9 }); deadAt = $(if ($o.deadAt) { [double]$o.deadAt } else { 1e9 })
        sensorMm = 3.0; ppm = $ppm; headDown = [bool]$o.headDown; missingZ = @($o.missingZ); xIn = $(if ($o.swap) { 1 } elseif ($null -ne $o.xIn) { [int]$o.xIn } else { 0 }); yIn = $(if ($o.swap) { 0 } else { 1 }); fingerX = $false; fingerY = $false
    }
    # h = distance from the home end in mm. Home is in the NEGATIVE controller direction.
    $strokes = @{ 0 = 680.0; 1 = 520.0; 2 = 520.0 }
    foreach ($a in 0, 1, 2) {
        $s.ax[$a] = @{ p = 0.0; off = 0.0; mpos_off = 0.0; mode = "idle"; target = 0.0; speed = 100000.0; accel = 500000.0; decel = 1000000.0; fastdec = 2000000.0; sramp = 50.0; stroke = $strokes[$a] }
    }
    $s.ax[0].h0 = [double]$o.xStart; $s.ax[1].h0 = [double]$o.yStart; $s.ax[2].h0 = [double]$o.yStart
    foreach ($a in 0, 1, 2) { $s.ax[$a].p = $s.ax[$a].h0 * $ppm }   # p measured from the home end, + = inward
    return $s
}
function Get-H($a) { return $sim.ax[$a].p / $sim.ppm }
function Get-RawIn([int]$n) {
    # Which input each sensor is really wired to (the server is told 0 and 1).
    $blocked = $false
    if ($n -eq $sim.xIn) { $blocked = (Get-H 0) -le $sim.sensorMm -or $sim.fingerX }
    if ($n -eq $sim.yIn) { $blocked = (Get-H 1) -le $sim.sensorMm -or $sim.fingerY }
    if (-not $sim.darkOn) { if ($n -le 1) { $blocked = -not $blocked } }
    $on = $blocked
    if ($sim.inv[$n]) { $on = -not $on }
    return $on
}
function Move-Axis([int]$a, [double]$dp) {
    # Controller pulses: home is negative, so +dp moves inward (+h).
    $ax = $sim.ax[$a]
    $ax.p += $dp
    # Y2 follows Y1's MOTION: physically the same way (the -1 ratio only mirrors its pulses).
    if ($a -eq 1 -and $sim.link) { $sim.ax[2].p += $dp }
    foreach ($b in 0, 1, 2) {
        $h = Get-H $b
        if ($h -lt 0 -and -not $sim.crash) { $sim.crash = "axis $b hit its HOME-side end stop at t=$([Math]::Round($sim.t,2))" }
        if ($h -gt $sim.ax[$b].stroke -and -not $sim.crash) { $sim.crash = "axis $b hit its FAR end stop at t=$([Math]::Round($sim.t,2))" }
    }
    $rack = [Math]::Abs($sim.ax[1].p - $sim.ax[2].p) / $sim.ppm
    if ($rack -gt $sim.maxRack) { $sim.maxRack = $rack }
    foreach ($b in 0, 1) { $h = Get-H $b; if ($h -lt $sim.minH[$b]) { $sim.minH[$b] = $h } }
}
function Step-Sim([double]$dt) {
    $steps = [Math]::Max(1, [int]($dt / 0.001))
    $h = $dt / $steps
    for ($i = 0; $i -lt $steps; $i++) {
        $sim.t += $h
        foreach ($a in 0, 1) {
            $ax = $sim.ax[$a]
            if ($sim.wdog -ne 1 -and $ax.mode -ne "idle") { continue }   # no pulses with WDOG=0
            switch ($ax.mode) {
                "move" {
                    $d = $ax.target - $ax.p
                    $stp = [Math]::Min([Math]::Abs($d), $ax.speed * $h)
                    Move-Axis $a ([Math]::Sign($d) * $stp)
                    if ([Math]::Abs($ax.target - $ax.p) -lt 0.5) { $ax.mode = "idle" }
                }
            }
        }
    }
}
function Get-Dpos($a) {
    # The commanded counter: physical pulses + offset, expressed in CONTROLLER sign (home = -).
    # Physical p is +inward; controller + is inward too (home is the negative end).
    return [Math]::Round($sim.ax[$a].p + $sim.ax[$a].off)
}
function Zmc-Exec([string]$cmd) {
    [void]$sim.log.Add($cmd)
    Step-Sim 0.001
    # The return code Zmc-Exec keeps (webui-server.ps1 reads it after BASE, so a refused BASE skips the axis's parameters).
    # The simulated controller accepts every command with 0. Once the link has gone nothing answers, so there is no code.
    $script:zmcLastRc = 0
    if ($sim.t -ge $sim.deadAt) { $script:zmcLastRc = $null; return "" }   # the link has gone: nothing answers, nothing arrives
    $c = $cmd.Trim()
    if ($c -match '^BASE\((\d)\)$') { $sim.base = [int]$matches[1]; return "" }
    if ($c -match '^\?DPOS\((\d)\)$') { return [string](Get-Dpos ([int]$matches[1])) }
    if ($c -match '^\?MPOS\((\d)\)$') { return [string]([Math]::Round($sim.ax[[int]$matches[1]].p + $sim.ax[[int]$matches[1]].mpos_off)) }
    if ($c -match '^DPOS=(-?\d+)$') {
        $a = $sim.base; $new = [double]$matches[1]; $old = Get-Dpos $a
        if ($a -eq 1 -and $sim.link) { $sim.redefLinked++ }
        $sim.ax[$a].off = $new - $sim.ax[$a].p
        if ($a -eq 1 -and $sim.link -and $sim.followRedefine) {
            $delta = $new - $old
            if ($sim.wdog -eq 1) { $sim.ax[2].p += $delta } else { $sim.ax[2].off += $sim.ratio * $delta }
        }
        return ""
    }
    if ($c -match '^MPOS=(-?\d+)$') { if ($sim.base -eq 1 -and $sim.link) { $sim.redefLinked++ }; $sim.ax[$sim.base].mpos_off = [double]$matches[1] - $sim.ax[$sim.base].p; return "" }
    if ($c -match '^\?IDLE\((\d)\)$') { $a = [int]$matches[1]; if ($a -eq 2) { return $(if ($sim.link) { "0" } else { "-1" }) }; return $(if ($sim.ax[$a].mode -eq "idle") { "-1" } else { "0" }) }
    if ($c -match '^\?IN\((\d+)\)$') { return $(if (Get-RawIn ([int]$matches[1])) { "-1" } else { "0" }) }
    if ($c -match '^INVERT_IN\((\d+),(ON|OFF)\)$') { $sim.inv[[int]$matches[1]] = ($matches[2] -eq "ON"); return "" }
    if ($c -match '^(SPEED|ACCEL|DECEL|FASTDEC|SRAMP)=(\d+(\.\d+)?)$') { $sim.ax[$sim.base][$matches[1].ToLower()] = [double]$matches[2]; return "" }
    if ($c -match '^\?(SPEED|ACCEL|DECEL|FASTDEC|SRAMP)\((\d)\)$') { return [string]$sim.ax[[int]$matches[2]][$matches[1].ToLower()] }
    if ($c -match '^MOVE\((-?\d+)\)$') { $a = $sim.base; $sim.ax[$a].target = $sim.ax[$a].p + [double]$matches[1]; $sim.ax[$a].mode = "move"; return "" }
    if ($c -match '^CANCEL\(2\)$') {
        if ($sim.base -eq 2) { $sim.link = $false; return "" }
        # A cancelled move decelerates: it runs on by v^2 / 2a before it stops.
        $ax = $sim.ax[$sim.base]
        if ($ax.mode -eq "move") {
            $d = $ax.target - $ax.p
            Move-Axis $sim.base ([Math]::Sign($d) * [Math]::Min([Math]::Abs($d), ($ax.speed * $ax.speed) / (2 * $ax.decel)))
        }
        $ax.mode = "idle"; return ""
    }
    if ($c -eq 'RAPIDSTOP(2)') {
        # The link ends here and each Y side brakes on its own figures: they must be the same.
        if ($sim.link) {
            foreach ($k in 'decel', 'fastdec', 'sramp') { if ($sim.ax[1][$k] -ne $sim.ax[2][$k]) { $sim.stopMismatch += "$k Y1=$($sim.ax[1][$k]) Y2=$($sim.ax[2][$k])" } }
        }
        foreach ($a in 0, 1) { $sim.ax[$a].mode = "idle" }; $sim.link = $false; return ""
    }
    if ($c -match '^CONNECT\((-?\d+), 1\)$') { $sim.link = $true; return "" }
    if ($c -eq '?LINK_AXIS(2)') { return $(if ($sim.link) { "1" } else { "0" }) }
    if ($c -match '^\?AXISSTATUS\(\d\)$') { return "0" }
    if ($c -match '^WDOG=(\d)$') { $sim.wdog = [int]$matches[1]; return "" }
    if ($c -eq '?*task') { return "" }
    if ($c -match '^\?UNITS\(\d\)$') { return "1" }
    return ""
}
function New-SimWatch {
    $w = [pscustomobject]@{ t0 = $sim.t }
    $w | Add-Member -MemberType ScriptProperty -Name ElapsedMilliseconds -Value { ($sim.t - $this.t0) * 1000 }
    $w | Add-Member -MemberType ScriptProperty -Name Elapsed -Value { [TimeSpan]::FromSeconds($sim.t - $this.t0) }
    return $w
}
function Start-Sleep { param([int]$Milliseconds) Step-Sim ($Milliseconds / 1000.0) }
$script:simHeadReplies = New-Object System.Collections.Queue
function Send-Head-Udp([string]$c) {
    [void]$sim.log.Add("HEAD:$c")
    # The head board answers its reset with one zN per fitted nozzle, then P.
    if ($c -eq "101w") { for ($n = 1; $n -le $headCfg.nozzle_count; $n++) { if ($sim.missingZ -notcontains $n) { $script:simHeadReplies.Enqueue("z$n") } }; $script:simHeadReplies.Enqueue("P") }
    return $true
}
# The head reset passes the number of the newest datagram it saw before its first frame (plan step 8);
# every reply here is queued after that, so the stub takes the parameter and has nothing to skip.
function Read-HeadReport([long]$sinceSeq = -1) { if ($script:simHeadReplies.Count) { return $script:simHeadReplies.Dequeue() } return $null }
# The real listener would bind UDP 6666 on the test machine; the reset's replies come from the queue
# above, so the listener is taken as holding the port unless a case says otherwise. $rxProblemAt makes
# it lose the port from that call on (1 = the first check), for the race between the route and the reset.
$script:rxProblem = ""
$script:rxProblemAt = 0
$script:rxChecks = 0
function Get-BoardRxProblem {
    $script:rxChecks++
    if ($script:rxProblemAt -gt 0 -and $script:rxChecks -ge $script:rxProblemAt) { return "Address already in use (simulated)" }
    return $script:rxProblem
}
# The head board answers unless a case says otherwise (no ping leaves this test).
function Get-HeadBoardProblem { if ($sim.headDown) { return "the head board does not answer (simulated)" }; return "" }
function Send-Gantry-Udp([string]$c) { [void]$sim.log.Add("GANTRY:$c"); return $true }
function Clear-FeederQueue { return @() }
function Test-EncoderLimits { return $true }
function Sync-Hardware-State {
    $machineState.x = [Math]::Round($cal.x_sign * (Get-Dpos 0) / $cal.pulses_per_mm_x, 2)
    $machineState.y = [Math]::Round((Get-Dpos 1) / $cal.pulses_per_mm_y, 2)
}
# As the real one since production-cycle plan step 5: no RAPIDSTOP(2) of its own; the stop core
# (Invoke-SoftwareStop) sends the vendor boards' frames, then RAPIDSTOP(2) through Disable-Drives.
function Test-StopRequested {
    if ($sim.t -ge $sim.stopAt) { Invoke-SoftwareStop; $sim.stopAt = 1e9; return $true }
    return $false
}
# The refusal's code too (plan step 8): the page keys its Persian by it.
function Send-Refusal([string]$m, [string]$c = "") { $script:result = "REFUSED: $m"; $script:resultCode = $c }
function Send-Json($o) { $script:result = "OK: " + $o.last }
function Test-Armed { return $true }

function Run-Case([string]$name, [hashtable]$o, [scriptblock]$expect) {
    $script:sim = New-Sim $o
    $gantryCfg.y2_direction_verified = $true; $gantryCfg.y2_connect_ratio = -1
    $homingCfg.method = "switch"; $homingCfg.x_input_confirmed = $true; $homingCfg.y1_input_confirmed = $true
    $lvl = $(if ($sim.darkOn) { -1 } else { 0 })
    $homingCfg.x_home_active_level = $lvl; $homingCfg.y1_home_active_level = $lvl
    $script:result = ""; $script:resultCode = ""; $machineState.z_homed = $false
    # As at the start of every request in the server's loop (plan step 8, review).
    $resetArmedHere = $false
    # Nozzle heights as this server last sent them before Reset (steps, + = down).
    for ($n = 1; $n -le $headCfg.nozzle_count; $n++) { $machineState.z_heights["z_$n"] = 0 }
    if ($o.zDown) { foreach ($k in $o.zDown.Keys) { $machineState.z_heights["z_$k"] = [int]$o.zDown[$k] } }
    if ($o.disarmed) {
        # The one-button path: Reset from a disarmed machine arms it (Invoke-Arm, the real
        # arm sequence against the simulator), then homes.
        $machineState.armed = $false; $machineState.gantry_enabled = $false; $machineState.y2_locked = $true
        $urlPath = "/api/datum/reset"
        foreach ($once in 1) { . ([scriptblock]::Create($resetBody)) }
        if ($urlPath -eq "/api/datum/home") { foreach ($once in 1) { . ([scriptblock]::Create($homeBody)) } }
    } else {
        $machineState.armed = $true; $machineState.gantry_enabled = $true; $machineState.y2_locked = $true
        $sim.wdog = 1
        $urlPath = "/api/datum/home"
        foreach ($once in 1) { . ([scriptblock]::Create($homeBody)) }
    }
    Sync-Hardware-State
    $r = [pscustomobject]@{
        name = $name; result = $script:result; x = $machineState.x; y = $machineState.y
        hx = [Math]::Round((Get-H 0), 3); hy = [Math]::Round((Get-H 1), 3); crash = $sim.crash; rack = [Math]::Round($sim.maxRack, 3)
        redefLinked = $sim.redefLinked; stopMismatch = ($sim.stopMismatch -join "; "); armed = $machineState.armed; t = [Math]::Round($sim.t, 1); follows = $sim.followRedefine
        source = $machineState.datum_source; datum = $machineState.datum_set; homing = $machineState.homing_active
        invLeft = (@($sim.inv.Keys | Where-Object { $sim.inv[$_] }).Count)
        # How far each axis went past the point its sensor fires (3 mm from the end stop), and
        # what the server reported for it.
        slideX = [Math]::Round($sim.sensorMm - $sim.minH[0], 3); slideY = [Math]::Round($sim.sensorMm - $sim.minH[1], 3)
        pastX = $(if ($machineState.home_past_mm) { $machineState.home_past_mm.x } else { $null }); pastY = $(if ($machineState.home_past_mm) { $machineState.home_past_mm.y } else { $null })
    }
    $ok = & $expect $r
    "{0,-5} {1}`n      {2}`n      x={3} y={4} (phys from home: X {5} mm, Y {6} mm) rack={7} mm crash='{8}' simT={9}s follows={10} source={11} invLeft={12} Y1-redefined-while-linked={13} slid past sensor X {14} / Y {15} mm" -f $(if ($ok) { "PASS" } else { "FAIL" }), $name, $r.result, $r.x, $r.y, $r.hx, $r.hy, $r.rack, $r.crash, $r.t, $r.follows, $r.source, $r.invLeft, $r.redefLinked, $r.slideX, $r.slideY
    if (-not $ok) { $script:failures++ }
}
$script:failures = 0
# Physically: the sensor fires 3 mm from the home end, and the stop position is 113.33 / 135 mm
# further in, so the gantry must end within 0.02 mm of 116.33 / 138 mm from the end stops.
$good = { param($r) $r.result -like "OK:*" -and -not $r.crash -and [Math]::Abs($r.x - 566.67) -lt 0.05 -and [Math]::Abs($r.y - 135) -lt 0.05 -and [Math]::Abs($r.hx - 116.33) -lt 0.02 -and [Math]::Abs($r.hy - 138) -lt 0.02 -and $r.rack -lt 0.01 -and $r.source -eq "switch_home" -and $r.invLeft -eq 0 -and -not $r.homing -and $r.redefLinked -eq 0 -and $r.stopMismatch -eq "" }

# From outside the sensors, the slide past each firing point must stay under 1 mm at the
# search speed, and the figure the server reports must be the slide that happened.
$fast = { param($r) (& $good $r) -and $r.slideX -lt 1.0 -and $r.slideY -lt 1.0 -and [Math]::Abs($r.pastX - $r.slideX) -lt 0.05 -and [Math]::Abs($r.pastY - $r.slideY) -lt 0.05 }
Run-Case "mid-travel start" @{ xStart = 300; yStart = 250 } $fast
Run-Case "far-end start (X 670, Y 510)" @{ xStart = 670; yStart = 510 } $fast
# The usual start: from the stop position the last Reset left it at.
Run-Case "start at the stop position" @{ xStart = 116.33; yStart = 138 } $fast
# Y meets its sensor before X (BASE is on X when it does).
Run-Case "Y nearer its sensor than X" @{ xStart = 400; yStart = 20 } $fast
# Head board silent: Reset still homes, but does not record the nozzles as raised, and says so.
Run-Case "Reset never sends 102w" @{ xStart = 300; yStart = 250 } { param($r) (& $good $r) -and -not ($sim.log -contains "HEAD:102w") }
Run-Case "Reset sends the head reset (parameters, 101w) and every nozzle homes" @{ xStart = 300; yStart = 250 } { param($r) (& $good $r) -and ($sim.log -contains "HEAD:101w") -and ($sim.log -contains "HEAD:71300p") -and $r.result -like "*Every nozzle homed*" -and $machineState.z_homed }
Run-Case "head board not answering" @{ xStart = 300; yStart = 250; headDown = $true } { param($r) (& $good $r) -and $r.result -like "*Head board command not delivered*" -and -not $machineState.z_homed }
# A nozzle this server sent down and nobody saw come up would be dragged by the sweep: Reset
# stops before the gantry moves. One the head reset does see home does not stop it.
$noGantryMove = { param($r) -not (@($sim.log | Where-Object { $_ -like "MOVE(*" }).Count) -and [Math]::Abs($r.hx - 300) -lt 0.001 -and [Math]::Abs($r.hy - 250) -lt 0.001 -and -not $r.homing }
Run-Case "nozzle 2 left at 33 mm and not seen home: Reset stops before the gantry moves" @{ xStart = 300; yStart = 250; missingZ = @(2); zDown = @{ 2 = 3300 } } { param($r) $r.result -like "REFUSED: Reset stopped before the gantry moved. Nozzle down: 2 (33 mm)*" -and (& $noGantryMove $r) }
Run-Case "head board silent with nozzle 5 left at 33 mm: Reset stops" @{ xStart = 300; yStart = 250; headDown = $true; zDown = @{ 5 = 3300 } } { param($r) $r.result -like "REFUSED: Reset stopped before the gantry moved. Nozzle down: 5 (33 mm)*" -and (& $noGantryMove $r) }
# Plan step 8: the head reset hears z1..zN and P only through the listener on UDP 6666. While another
# program holds that port, Reset refuses before anything moves: no head frame (so no 101w sent blind),
# no gantry motion, the datum not cleared, and a disarmed machine not armed. Until this step the
# reset refused its own frames and the sweep went on with every nozzle where it was.
$noHeadFrame = { -not (@($sim.log | Where-Object { $_ -like "HEAD:*" }).Count) }
$script:rxProblem = "Address already in use (simulated)"
$machineState.datum_set = $true
Run-Case "UDP 6666 held by another program: Reset refuses before anything moves" @{ xStart = 300; yStart = 250 } { param($r) $r.result -like "REFUSED: Reset stopped before anything moved, and the nozzles were not raised: the head reset cannot hear the boards' reports, because UDP 6666 is not bound on this PC (Address already in use (simulated)). Nothing was sent.*" -and $script:resultCode -ceq "board_reports_unbound" -and (& $noHeadFrame) -and (& $noGantryMove $r) -and $r.datum }
Run-Case "UDP 6666 held, Reset pressed while disarmed: refused before the arm" @{ xStart = 300; yStart = 250; disarmed = $true } { param($r) $r.result -like "REFUSED: Reset stopped before anything moved, and the nozzles were not raised: *Nothing was enabled and nothing was sent.*Then press Reset again." -and $script:resultCode -ceq "board_reports_unbound" -and -not $r.armed -and (@($sim.log | Where-Object { $_ -like "WDOG=*" -or $_ -like "CONNECT(*" }).Count -eq 0) -and (& $noHeadFrame) -and (& $noGantryMove $r) }
$script:rxProblem = ""
# The listener loses the port after the route's check and before the head reset's own: the reset
# refuses before any frame, so no nozzle was raised, and the gantry does not sweep.
$script:rxChecks = 0; $script:rxProblemAt = 2
Run-Case "UDP 6666 lost between the route's check and the head reset: no sweep" @{ xStart = 300; yStart = 250 } { param($r) $r.result -like "REFUSED: Reset stopped before anything moved, and the nozzles were not raised. The gantry's datum was cleared; a completed Reset sets it again. The head reset cannot hear the boards' reports: UDP 6666 is not bound*Nothing was sent to the head board*" -and $script:resultCode -ceq "board_reports_unbound" -and (& $noHeadFrame) -and (& $noGantryMove $r) -and -not $r.datum }
$script:rxProblemAt = 0
# Review of step 8: Reset pressed while disarmed hears the port at its own check, arms the machine,
# and then finds the port lost - at the homing route's check (the 2nd), or at the head reset's (the
# 3rd). Nothing moves either way, but the drives are enabled by then, so the refusal must not say
# that nothing was enabled: it says the machine was armed and stays armed, with its own code.
$noArmedLie = { $script:result -notlike "*Nothing was enabled*" -and $script:result -notlike "*Nothing was sent.*" }
$machineState.datum_set = $true
$script:rxChecks = 0; $script:rxProblemAt = 2
Run-Case "UDP 6666 lost after Reset armed the machine: refused armed, before the datum is cleared" @{ xStart = 300; yStart = 250; disarmed = $true } { param($r) $r.result -like "REFUSED: Reset armed the machine, then stopped before anything moved, and the nozzles were not raised: the head reset cannot hear the boards' reports, because UDP 6666 is not bound on this PC (Address already in use (simulated)). The machine stays armed with the gantry drives enabled*Then press Reset again." -and $script:resultCode -ceq "board_reports_unbound_armed" -and (& $noArmedLie) -and $r.armed -and $machineState.gantry_enabled -and (@($sim.log | Where-Object { $_ -like "WDOG=1*" }).Count -ge 1) -and (& $noHeadFrame) -and (& $noGantryMove $r) -and $r.datum }
$script:rxChecks = 0; $script:rxProblemAt = 3
Run-Case "UDP 6666 lost after Reset armed the machine, at the head reset's own check: refused armed, no sweep" @{ xStart = 300; yStart = 250; disarmed = $true } { param($r) $r.result -like "REFUSED: Reset armed the machine, then stopped before anything moved, and the nozzles were not raised. The machine stays armed with the gantry drives enabled*The gantry's datum was cleared*The head reset cannot hear the boards' reports: UDP 6666 is not bound*Nothing was sent to the head board*" -and $script:resultCode -ceq "board_reports_unbound_armed" -and $r.armed -and (& $noHeadFrame) -and (& $noGantryMove $r) -and -not $r.datum }
$script:rxProblemAt = 0
# ... and an armed Reset (the homing route alone) that loses the port at the head reset's check does
# not claim an arm it did not make.
$script:rxChecks = 0; $script:rxProblemAt = 2
Run-Case "UDP 6666 lost on an armed machine's Reset: not reported as armed by it" @{ xStart = 300; yStart = 250 } { param($r) $r.result -like "REFUSED: Reset stopped before anything moved*" -and $r.result -notlike "*Reset armed the machine*" -and $script:resultCode -ceq "board_reports_unbound" }
$script:rxProblemAt = 0
Run-Case "nozzle 3 left at 33 mm that homes in the head reset: Reset goes on" @{ xStart = 300; yStart = 250; zDown = @{ 3 = 3300 } } { param($r) (& $good $r) -and [int]$machineState.z_heights["z_3"] -eq 0 }
Run-Case "X starts ON its sensor" @{ xStart = 1; yStart = 250 } $good
Run-Case "both start ON their sensors" @{ xStart = 0.5; yStart = 2 } $good
Run-Case "light-ON sensor (active level OFF)" @{ xStart = 300; yStart = 250; darkOn = $false } $good
Run-Case "Reset pressed while disarmed: arms, then homes" @{ xStart = 300; yStart = 250; disarmed = $true } { param($r) (& $good $r) -and $r.armed }
# A controller whose CONNECT moves Y2 on a redefinition of Y1: nothing on the homing path
# redefines a linked axis, so the gantry must still home square to the link (rack 0).
Run-Case "Y2 would follow a redefinition of Y1" @{ xStart = 300; yStart = 250; followRedefine = $true } $good
Run-Case "STOP pressed mid X search: both Y sides brake alike" @{ xStart = 300; yStart = 250; stopAt = 5 } { param($r) $r.result -like "*Stopped by the operator*" -and -not $r.crash -and -not $r.datum -and -not $r.homing -and $r.invLeft -eq 0 -and $r.stopMismatch -eq "" -and $sim.log -contains "RAPIDSTOP(2)" }
Run-Case "STOP pressed mid search after a disarmed Reset: both Y sides brake alike" @{ xStart = 300; yStart = 250; stopAt = 5; disarmed = $true } { param($r) $r.result -like "*Stopped by the operator*" -and $r.stopMismatch -eq "" -and $sim.log -contains "RAPIDSTOP(2)" }
Run-Case "controller stops answering mid X search" @{ xStart = 300; yStart = 250; deadAt = 5 } { param($r) $r.result -like "*stopped answering*" -and -not $r.datum -and -not $r.homing }

# ------------------------------- the sensor check -------------------------------
function Invoke-Check([string]$axis, [string]$phase) {
    $script:request = [pscustomobject]@{ QueryString = @{ axis = $axis; phase = $phase } }
    $script:reply = $null; $script:result = ""
    $urlPath = "/api/io/datum-check"
    foreach ($once in 1) { . ([scriptblock]::Create($checkBody)) }
    return $script:result
}
function Send-Json($o) { $script:result = "OK[" + $o.check_state + "]: " + $o.last }
function Check-Run([string]$name, [hashtable]$o, [scriptblock]$expect) {
    $script:sim = New-Sim $o
    $homingCfg.method = "none"; $homingCfg.x_input_confirmed = $false; $homingCfg.y1_input_confirmed = $false
    $homingCfg.x_home_active_level = $null; $homingCfg.y1_home_active_level = $null
    $script:datumCheckBase = $null
    $steps = @()
    $steps += "x baseline: " + (Invoke-Check x baseline)
    $steps += "x watch: " + (Invoke-Check x watch)
    $sim.fingerX = $true
    $steps += "x watch: " + (Invoke-Check x watch)
    $steps += "x released: " + (Invoke-Check x released)
    $sim.fingerX = $false
    $steps += "x released: " + (Invoke-Check x released)
    $steps += "y baseline: " + (Invoke-Check y baseline)
    $sim.fingerY = $true
    $steps += "y watch: " + (Invoke-Check y watch)
    $sim.fingerY = $false
    $ok = [bool](& $expect -s $steps)
    "{0,-5} {1}" -f $(if ($ok) { "PASS" } else { "FAIL" }), $name
    $steps | ForEach-Object { "      " + $_ }
    "      method=" + $homingCfg.method + " xLevel=" + $homingCfg.x_home_active_level + " yLevel=" + $homingCfg.y1_home_active_level + " blockers=" + @(Get-HomingBlockers).Count + " invLeft=" + (@($sim.inv.Keys | Where-Object { $sim.inv[$_] }).Count)
    if (-not $ok) { $script:failures++ }
}
Check-Run "sensor check, dark-ON, wired as told" @{ xStart = 300; yStart = 250 } { param($s) ($s[1].Contains("OK[waiting]")) -and $s[2].Contains("OK[confirmed]: Confirmed: the x home sensor changes input 0 on this machine, and reads ON") -and ($s[3].Contains("OK[held]")) -and ($s[4].Contains("OK[released]")) -and $s[6].Contains("OK[confirmed]") -and $s[6].Contains("homing is switched on") -and $homingCfg.method -eq "switch" -and $homingCfg.x_home_active_level -eq -1 -and @(Get-HomingBlockers).Count -eq 0 }
Check-Run "sensor check, X and Y swapped" @{ xStart = 300; yStart = 250; swap = $true } { param($s) $s[2] -like "*REFUSED: Input 1 changed, not 0, and input 1 already belongs to another sensor*" -and $homingCfg.method -ne "switch" -and -not $homingCfg.x_input_confirmed -and $homingCfg.x_datum_in -eq 0 }
Check-Run "sensor check, X sensor on IN5 (adopted, not confirmed)" @{ xStart = 300; yStart = 250; xIn = 5 } { param($s) $s[2] -like "*REFUSED: The x home sensor is on input 5, not 0*" -and $homingCfg.x_datum_in -eq 5 -and -not $homingCfg.x_input_confirmed -and $homingCfg.method -ne "switch" }
$homingCfg.x_datum_in = 0
Check-Run "sensor check, light-ON" @{ xStart = 300; yStart = 250; darkOn = $false } { param($s) $s[2].Contains("OK[confirmed]") -and $s[2].Contains("reads OFF") -and $homingCfg.x_home_active_level -eq 0 -and ($s[4].Contains("OK[released]")) }
# ------------------------------- a nozzle height the board never got -------------------------------
# 2026-10-18: the bottom-camera move recorded nozzles 2, 5 and 8 as 6 mm down with the head
# board's port down. Move-NozzleZ itself must refuse, so no caller can record a height unsent.
function Nozzle-Run([string]$name, [bool]$headDown, [scriptblock]$expect) {
    # A feeder halt that an earlier case's STOP left is cleared as Invoke-Arm clears it (plan step 13): these cases test the head
    # board's answers, and the STOP gate has its own cases in scripts/test_interlocks.ps1.
    $feederSync.halt = $false
    $script:sim = New-Sim @{ xStart = 300; yStart = 250; headDown = $headDown }
    $machineState.z_homed = $true; $machineState.z_heights["z_2"] = 0
    $why = Move-NozzleZ 2 600
    $ok = [bool](& $expect -why $why -z ([int]$machineState.z_heights["z_2"]) -sent (@($sim.log | Where-Object { $_ -like "HEAD:*" }).Count))
    "{0,-5} {1}" -f $(if ($ok) { "PASS" } else { "FAIL" }), $name
    "      why='" + $why + "' z_2=" + $machineState.z_heights["z_2"]
    if (-not $ok) { $script:failures++ }
}
Nozzle-Run "nozzle Z with the head board answering" $false { param($why, $z, $sent) $why -eq "" -and $z -eq 600 -and $sent -eq 1 }
Nozzle-Run "nozzle Z with the head board silent: refused, not recorded" $true { param($why, $z, $sent) $why -like "Head board command not delivered:*" -and $z -eq 0 -and $sent -eq 0 }

# A nozzle whose home sensor does not report in the head reset (nozzle 2 on 2026-10-18): Reset
# names it, it may move up (with no top bound to refuse it) but never down; the others move.
$feederSync.halt = $false
$script:sim = New-Sim @{ xStart = 300; yStart = 250; missingZ = @(2) }
$machineState.z_homed = $false; $machineState.z_unhomed = @()
$hi = Invoke-HeadInit 5
$down2 = Move-NozzleZ 2 600; $up2 = Move-NozzleZ 2 -100; $down3 = Move-NozzleZ 3 600
$ok = $hi.ok -and $hi.msg -like "*NOT homed: nozzle 2 *" -and (@($machineState.z_unhomed) -contains 2) -and $down2 -like "Nozzle 2 did not reach its home sensor*" -and $up2 -eq "" -and [int]$machineState.z_heights["z_2"] -eq 0 -and $down3 -eq "" -and [int]$machineState.z_heights["z_3"] -eq 600
"{0,-5} {1}" -f $(if ($ok) { "PASS" } else { "FAIL" }), "nozzle 2 does not report home: up only, the others move"
"      msg='" + $hi.msg + "' down2='" + $down2 + "' up2='" + $up2 + "' z_3=" + $machineState.z_heights["z_3"]
if (-not $ok) { $script:failures++ }
$machineState.z_unhomed = @()

# ------------------------------- the motion profile -------------------------------
# Level 1 must be exactly what every move sent before 2026-10-18, level 5 must stop at the
# ZMC's 500 kpps, and a faster Z reaches the head board only through its own factor.
function Get-ProfileLog([int]$axis, [double]$cap = 0) {
    $script:sim = New-Sim @{ xStart = 300; yStart = 250 }
    Set-GantryProfile $axis $cap
    return (@($sim.log) -join " ")
}
function Set-Level([int]$l) { $p = $motionLevels | Where-Object { $_.level -eq $l }; foreach ($k in 'x_speed', 'x_accel', 'x_decel', 'y_speed', 'y_accel', 'y_decel', 'sramp_ms') { $motionCfg[$k] = [double]$p[$k] }; $motionCfg.level = $l }
function Report([string]$name, [bool]$ok, [string]$detail) {
    "{0,-5} {1}" -f $(if ($ok) { "PASS" } else { "FAIL" }), $name
    "      $detail"
    if (-not $ok) { $script:failures++ }
}
Set-Level 1
$lx = Get-ProfileLog 0; $ly = Get-ProfileLog 1; $lp = Get-ProfileLog 1 120
Report "level 1 is the old X profile" ($lx -eq "BASE(0) SPEED=250000 ACCEL=1500000 DECEL=2000000 FASTDEC=3000000 SRAMP=50") $lx
# Y1's figures are the old ones, and Y2 gets the same first, so BASE is left on Y1.
$oldY = "SPEED=100000 ACCEL=500000 DECEL=1000000 FASTDEC=2000000 SRAMP=50"
Report "level 1 is the old Y profile, on Y2 and Y1 alike" ($ly -eq "BASE(2) $oldY BASE(1) $oldY") $ly
Report "park keeps its old Y speed (120 mm/s)" ($lp -like "BASE(2) SPEED=60000 * BASE(1) SPEED=60000 *") $lp
Set-Level 5
$lx = Get-ProfileLog 0; $ly = Get-ProfileLog 1
Report "level 5 stops at 500 kpps" ($lx -like "BASE(0) SPEED=500000 ACCEL=8000000 DECEL=8000000 FASTDEC=12000000 SRAMP=20" -and $ly -like "*BASE(1) SPEED=500000 ACCEL=4500000 *") "$lx | $ly"
# Armed at level 1, then level 5 picked and a Y move made: a stop must find Y1 and Y2 braking
# alike. Before 2026-10-18 (later) only Y1 got the level-5 figures.
Set-Level 1
$script:sim = New-Sim @{ xStart = 300; yStart = 250 }
Set-GantryProfile 1; Set-GantryProfile 2
Set-Level 5
Set-GantryProfile 1
Zmc-Exec "RAPIDSTOP(2)" | Out-Null
Report "level change then a stop: Y1 and Y2 brake alike" ($sim.stopMismatch.Count -eq 0 -and $sim.ax[1].fastdec -eq 6750000 -and $sim.ax[2].fastdec -eq 6750000) ("mismatch: '" + ($sim.stopMismatch -join "; ") + "' FASTDEC Y1=" + $sim.ax[1].fastdec + " Y2=" + $sim.ax[2].fastdec)
$motionLimits.max_pps = 400000
$lx = Get-ProfileLog 0
Report "a lower controller MAX_SPEED caps the speed" ($lx -like "BASE(0) SPEED=400000 *") $lx
$motionLimits.max_pps = 500000
Set-Level 1
$motionCfg.z_factor = 1.5
$script:sim = New-Sim @{ xStart = 300; yStart = 250 }
$hi = Invoke-HeadInit 5
Report "Z factor 1.5 reaches the head reset as 71450p / 81150p" (($sim.log -contains "HEAD:71450p") -and ($sim.log -contains "HEAD:81150p") -and -not ($sim.log -contains "HEAD:71300p")) ((@($sim.log | Where-Object { $_ -like "HEAD:7*" -or $_ -like "HEAD:8*" })) -join " ")
$motionCfg.z_factor = 1.0

# A nozzle down stops long gantry moves but not the short ones that centre it, and a nozzle at
# its bottom-camera focus (6 mm) stops nothing.
for ($n = 1; $n -le $headCfg.nozzle_count; $n++) { $machineState.z_heights["z_$n"] = 0 }
$machineState.z_heights["z_3"] = 3300
$long = Get-NozzleTravelProblem 50; $short = Get-NozzleTravelProblem 1.5
$machineState.z_heights["z_3"] = 600
$focus = Get-NozzleTravelProblem 50
$machineState.z_heights["z_3"] = 0
Report "nozzle at 33 mm: long move refused, 1.5 mm jog allowed, 6 mm focus allowed" ($long -like "Nozzle down: 3 (33 mm)*" -and $short -eq "" -and $focus -eq "") "long='$long' short='$short' focus='$focus'"

"failures: $script:failures"
exit [int]($script:failures -ne 0)
