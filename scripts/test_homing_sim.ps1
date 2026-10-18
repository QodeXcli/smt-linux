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
# counts every write to Y1's counters while Y2 is linked: the home search must make none.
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
$stateNames = 'cal', 'gantryCfg', 'homingCfg', 'headCfg', 'axisAlarmMask', 'machineState', 'nozzleLetters'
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
        darkOn = $(if ($null -ne $o.darkOn) { [bool]$o.darkOn } else { $true }); redefLinked = 0
        stopAt = $(if ($o.stopAt) { [double]$o.stopAt } else { 1e9 }); deadAt = $(if ($o.deadAt) { [double]$o.deadAt } else { 1e9 })
        sensorMm = 3.0; ppm = $ppm; headDown = [bool]$o.headDown; missingZ = @($o.missingZ); xIn = $(if ($o.swap) { 1 } elseif ($null -ne $o.xIn) { [int]$o.xIn } else { 0 }); yIn = $(if ($o.swap) { 0 } else { 1 }); fingerX = $false; fingerY = $false
    }
    # h = distance from the home end in mm. Home is in the NEGATIVE controller direction.
    $strokes = @{ 0 = 680.0; 1 = 520.0; 2 = 520.0 }
    foreach ($a in 0, 1, 2) {
        $s.ax[$a] = @{ p = 0.0; off = 0.0; mpos_off = 0.0; mode = "idle"; target = 0.0; speed = 100000.0; accel = 500000.0; decel = 1000000.0; stroke = $strokes[$a] }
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
    if ($sim.t -ge $sim.deadAt) { return "" }   # the link has gone: nothing answers, nothing arrives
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
    if ($c -match '^(SPEED|ACCEL|DECEL)=(\d+(\.\d+)?)$') { $sim.ax[$sim.base][$matches[1].ToLower()] = [double]$matches[2]; return "" }
    if ($c -match '^\?(SPEED|ACCEL|DECEL)\((\d)\)$') { return [string]$sim.ax[[int]$matches[2]][$matches[1].ToLower()] }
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
    if ($c -eq 'RAPIDSTOP(2)') { foreach ($a in 0, 1) { $sim.ax[$a].mode = "idle" }; $sim.link = $false; return "" }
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
function Read-HeadReport { if ($script:simHeadReplies.Count) { return $script:simHeadReplies.Dequeue() } return $null }
# The head board answers unless a case says otherwise (no ping leaves this test).
function Get-HeadBoardProblem { if ($sim.headDown) { return "the head board does not answer (simulated)" }; return "" }
function Send-Gantry-Udp([string]$c) { [void]$sim.log.Add("GANTRY:$c"); return $true }
function Clear-FeederQueue { return @() }
function Test-EncoderLimits { return $true }
function Sync-Hardware-State {
    $machineState.x = [Math]::Round($cal.x_sign * (Get-Dpos 0) / $cal.pulses_per_mm_x, 2)
    $machineState.y = [Math]::Round((Get-Dpos 1) / $cal.pulses_per_mm_y, 2)
}
function Test-StopRequested {
    if ($sim.t -ge $sim.stopAt) { Zmc-Exec "RAPIDSTOP(2)" | Out-Null; Invoke-SoftwareStop; $sim.stopAt = 1e9; return $true }
    return $false
}
function Send-Refusal([string]$m) { $script:result = "REFUSED: $m" }
function Send-Json($o) { $script:result = "OK: " + $o.last }
function Test-Armed { return $true }

function Run-Case([string]$name, [hashtable]$o, [scriptblock]$expect) {
    $script:sim = New-Sim $o
    $gantryCfg.y2_direction_verified = $true; $gantryCfg.y2_connect_ratio = -1
    $homingCfg.method = "switch"; $homingCfg.x_input_confirmed = $true; $homingCfg.y1_input_confirmed = $true
    $lvl = $(if ($sim.darkOn) { -1 } else { 0 })
    $homingCfg.x_home_active_level = $lvl; $homingCfg.y1_home_active_level = $lvl
    $script:result = ""; $machineState.z_homed = $false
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
        redefLinked = $sim.redefLinked; armed = $machineState.armed; t = [Math]::Round($sim.t, 1); follows = $sim.followRedefine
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
$good = { param($r) $r.result -like "OK:*" -and -not $r.crash -and [Math]::Abs($r.x - 566.67) -lt 0.05 -and [Math]::Abs($r.y - 135) -lt 0.05 -and [Math]::Abs($r.hx - 116.33) -lt 0.02 -and [Math]::Abs($r.hy - 138) -lt 0.02 -and $r.rack -lt 0.01 -and $r.source -eq "switch_home" -and $r.invLeft -eq 0 -and -not $r.homing -and $r.redefLinked -eq 0 }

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
Run-Case "X starts ON its sensor" @{ xStart = 1; yStart = 250 } $good
Run-Case "both start ON their sensors" @{ xStart = 0.5; yStart = 2 } $good
Run-Case "light-ON sensor (active level OFF)" @{ xStart = 300; yStart = 250; darkOn = $false } $good
Run-Case "Reset pressed while disarmed: arms, then homes" @{ xStart = 300; yStart = 250; disarmed = $true } { param($r) (& $good $r) -and $r.armed }
# A controller whose CONNECT moves Y2 on a redefinition of Y1: nothing on the homing path
# redefines a linked axis, so the gantry must still home square to the link (rack 0).
Run-Case "Y2 would follow a redefinition of Y1" @{ xStart = 300; yStart = 250; followRedefine = $true } $good
Run-Case "STOP pressed mid X search" @{ xStart = 300; yStart = 250; stopAt = 5 } { param($r) $r.result -like "*Stopped by the operator*" -and -not $r.crash -and -not $r.datum -and -not $r.homing -and $r.invLeft -eq 0 }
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
$script:sim = New-Sim @{ xStart = 300; yStart = 250; missingZ = @(2) }
$machineState.z_homed = $false; $machineState.z_unhomed = @()
$hi = Invoke-HeadInit 5
$down2 = Move-NozzleZ 2 600; $up2 = Move-NozzleZ 2 -100; $down3 = Move-NozzleZ 3 600
$ok = $hi.ok -and $hi.msg -like "*NOT homed: nozzle 2 *" -and (@($machineState.z_unhomed) -contains 2) -and $down2 -like "Nozzle 2 did not reach its home sensor*" -and $up2 -eq "" -and [int]$machineState.z_heights["z_2"] -eq 0 -and $down3 -eq "" -and [int]$machineState.z_heights["z_3"] -eq 600
"{0,-5} {1}" -f $(if ($ok) { "PASS" } else { "FAIL" }), "nozzle 2 does not report home: up only, the others move"
"      msg='" + $hi.msg + "' down2='" + $down2 + "' up2='" + $up2 + "' z_3=" + $machineState.z_heights["z_3"]
if (-not $ok) { $script:failures++ }
$machineState.z_unhomed = @()

"failures: $script:failures"
exit [int]($script:failures -ne 0)
