# Step S11c (docs/HEAD-BACKEND.md section 4.2, docs/SAFETY-RESIDUALS.md, 2026-11-04, step S11c): the head PLC arm sequence, Invoke-HeadPlcArm, steps 1 to 10, run
# against the fake sidecar of scripts/sim/head_plc_sim.ps1 with its ARM MODEL on (armModel), on machine_sim's model clock. Not a safety function.
#
# WARNING: the fake is the AUTHOR'S MODEL of the sidecar and of the PLC behind it (its header says so). A test that passes here shows that the host does what it is
# written to do against that model. It measures nothing about the PLC, a lift, a valve or a nozzle, and no timing in it is a measurement. The standing residuals of
# docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; there is no external
# device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the vendor boards acknowledge
# nothing; the effect of 106r on a Z lift is unproven; residual 8 (a stop accepted by two of three controllers) is open. A refusal here stops one sequence and no device.
# Not verified: Windows PowerShell 5.1 (the code is written to its rules). Nothing here sends to a machine address, writes to a PLC or commands motion.
#
# What it checks:
#   (A) static: the order of the steps in the text of Invoke-HeadPlcArm (the window opens before CLEAR_FAULT, the CFG write before ARM, the readback after ARM, the window
#       closes in a finally), what the function does not name, and the place of the call in Invoke-Arm (before any halt is released).
#   (B) the happy path, by the lines the fake received, in order, and by the PLC still ARMED a second after the window closes (so armgen was recorded).
#   (C) every refusal code, one case each: the preconditions (head_backend_refused, head_plc_link_down, head_plc_contract, head_plc_stop_leg_down, head_scale_unset,
#       head_plc_window), the bounded waits (head_plc_hb_not_reaching, head_plc_busy_after_abort), the ARM button against the Reset route for a latched FAULT, a PLC
#       restart and an unconfirmed command (head_plc_unresolved_command, head_plc_restart_unacknowledged, with a confirmation that matches, one that does not, and none),
#       the sidecar's and the PLC's own refusals of CLEAR_FAULT and ARM (head_plc_not_armed), a CFG write that does not return, and the readback (head_plc_config_mismatch,
#       valve_policy_mismatch, which fire the stop leg).
#   (D) a stop served inside each wait: the sequence ends as stopped, and no later line is sent.
#   (E) Invoke-Arm: a refused arm releases no halt and sets nothing armed, the refusal is coded, a throw fails closed, "ARMED - head" is printed only when ST shows
#       ARMED, the Reset route's answers are read once, and vendor-udp is unchanged.
#   (F) the BOOT_COUNT acknowledge path: ACKRESTART reaches the sidecar only on the Reset route and head_needs_reset clears for the boot cause only on acknowledgement.
#   (G) mutants, each in a child scope: a mutant that survives its probes fails the test.
#
# Run it as the other PowerShell tests run:
#   pwsh -NoProfile -File scripts/test_head_plc_arm.ps1

$Root = Split-Path -Parent $PSScriptRoot
$fails = 0
$mutTotal = 0
$mutKilled = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { '  ok    ' + $what } else { 'FAIL  ' + $what; $script:fails = $script:fails + 1 }
}

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource $Root
$headPath = Join-Path $Root 'headplc.ps1'
$webPath = Join-Path $Root 'webui-server.ps1'
$headText = [System.IO.File]::ReadAllText($headPath)
$webText = [System.IO.File]::ReadAllText($webPath)

$ErrorActionPreference = 'Stop'
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
[System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')

# Board addresses that are not on this network (TEST-NET-1) and the ZMC's loopback: nothing is ever contacted, the simulator replaces every sender.
$HeadIp = '192.0.2.2'; $GantryIp = '192.0.2.1'; $ZmcIp = '127.0.0.1'; $controllerConnected = $true
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
. $headPath
. ([scriptblock]::Create((Get-ServerAssignText $srv @('script:gantryMotionVerbPattern'))))
$simDir = Join-Path ([System.IO.Path]::GetTempPath()) ('hparm-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $simDir | Out-Null
. (Join-Path $PSScriptRoot 'sim/machine_sim.ps1')
$script:fakePath = Join-Path $PSScriptRoot 'sim/head_plc_sim.ps1'
. $script:fakePath

# ---- the text of a function from whichever file has it (the server's, headplc.ps1, the fake), as the cycle test reads it ----
function Get-FunctionTextAny([string]$name) {
    $map = Get-ServerFunctionAsts $srv
    if ($map.ContainsKey($name)) { return [string]$map[$name].ast.Extent.Text }
    foreach ($p in @($headPath, $script:fakePath)) {
        $tk = $null; $er = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tk, [ref]$er)
        $hit = @($ast.FindAll({ param($a) ($a -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($a.Name -ceq $name) }, $true))
        if ($hit.Count -eq 1) { return [string]$hit[0].Extent.Text }
    }
    throw ('function ' + $name + ' is in none of the files')
}

# ---- the harness ----
$script:inMutant = $false
$script:caseCache = @{}
$script:caseDefs = @{}

function Get-Case([string]$name) {
    if ((-not $script:inMutant) -and $script:caseCache.ContainsKey($name)) { return $script:caseCache[$name] }
    $v = & $script:caseDefs[$name]
    if (-not $script:inMutant) { $script:caseCache[$name] = $v }
    return $v
}

# A stop served inside a wait. The server's own Test-StopRequested is replaced by machine_sim's, which serves nothing; this one serves ONE stop, at the first call
# at which the case's predicate holds, by firing the fake's stop leg (the PLC latches, the server's real Send-HeadLinkStopped moves its stop generation) and answering
# $true, as the real one does when it has served a stop. The predicate is read at the head of a wait pass, before the pass steps the link.
$script:stopHook = $null
$script:stopFired = $false
$script:stopNoFire = $false
$script:stopReport = $true
function Test-StopRequested {
    if (($null -eq $script:stopHook) -or $script:stopFired) { return $false }
    if (-not [bool](& $script:stopHook)) { return $false }
    $script:stopFired = $true
    if (-not $script:stopNoFire) { [void](Invoke-HeadPlcStopFire 'test_stop') }
    return [bool]$script:stopReport
}

# A hook that runs just after the Reset window opens (for a fake that goes silent when the beat starts).
$script:afterWindowOpen = $null
$script:origSetResetWindow = ${function:Set-HeadPlcResetWindow}
function Set-HeadPlcResetWindow([bool]$open) {
    & $script:origSetResetWindow $open
    if ($open -and ($null -ne $script:afterWindowOpen)) { & $script:afterWindowOpen }
}

# A world under the arm model: brought up under vendor-udp by machine_sim (which arms the machine), then switched to the fake, then DISARMED, with the halts of a
# stopped machine set, so that "a refused arm released nothing" can be read. $plcOpts is Install-HeadPlcSim's.
function New-ArmWorld([hashtable]$plcOpts = @{}, [string]$policy = 'hold') {
    Remove-HeadPlcSim
    Reset-SimWorld @{}
    $o = @{ armModel = $true }
    foreach ($k in $plcOpts.Keys) { $o[$k] = $plcOpts[$k] }
    Install-HeadPlcSim $o
    $script:headPlcValvePolicy = $policy
    $script:headPlcLastArmedPolicy = [long]-1
    $script:HeadPlcCfgWdogMs = 500
    $script:headPlcArmCall = $null
    $script:armRefusal = ''
    $script:stopHook = $null
    $script:stopFired = $false
    $script:afterWindowOpen = $null
    $script:machineState.armed = $false
    $script:machineState.gantry_enabled = $false
    $script:feederSync.halt = $true
    $script:stopSync.halt = $true
    Invoke-SimTicks 6
}

function Get-RxPos($rx, [string]$pattern, [int]$from = 0) {
    for ($i = $from; $i -lt @($rx).Count; $i++) { if ([string]$rx[$i] -match $pattern) { return $i } }
    return -1
}
function Get-RxCount($rx, [string]$pattern) {
    $n = 0
    foreach ($l in @($rx)) { if ([string]$l -match $pattern) { $n = $n + 1 } }
    return $n
}

# One call of the sequence, and everything a check reads about it. The rx is the lines the server sent to the sidecar, in order.
function Invoke-ArmOnce($call = $null) {
    $script:stopFired = $false
    $t0 = [double][MachineSim]::Now
    $r = Invoke-HeadPlcArm $call
    $hp = $script:hpsim
    $hl = $script:headLink
    return @{
        r = $r; ok = [bool]$r.ok; code = [string]$r.code; why = [string]$r.why; stopped = [bool]$r.stopped; ms = ([double][MachineSim]::Now - $t0)
        rx = @(Get-HeadPlcSimRx); session = @(Get-HeadPlcSimSession); fires = @(Get-HeadPlcSimFires)
        state = [string]$hp.state; epoch = [long]$hp.epoch; armGen = [long]$hl.armGen; stopGen = [long]$hl.stopGen; resetWin = [bool]$hl.resetWin
        armCount = [long]$hp.armCount; bootAck = $script:headPlcBootAck; activeWdog = [long]$hp.activeWdog; lastArmed = [long]$script:headPlcLastArmedPolicy
        headFrames = [long](Get-HeadPlcSimHeadFrames)
    }
}

# Whether a ticket of the link has this op and (when given) this state: a stop predicate reads the server's own ticket table.
function Test-TicketIs([string]$op, [string]$state = '') {
    foreach ($k in @($script:headLink.tickets.Keys)) {
        $t = $script:headLink.tickets[$k]
        if ([string]$t.op -ceq $op) { if (($state -ceq '') -or ([string]$t.state -ceq $state)) { return $true } }
    }
    return $false
}

# A refusal's text is read in lower case with its code: the check names a word of it.
function Test-WhyHas($c, [string]$word) { return (([string]$c.why).IndexOf($word, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) }

# Whether the sequence sent a line of a kind: a REQ of an op, a CFG, a RESOLVE, an ACKRESTART, a STOPACK, a LEASE with the Reset window open.
function Get-Sent($c, [string]$kind) {
    if ($kind -ceq 'CLEAR_FAULT') { return (Get-RxCount $c.rx '^REQ id=\d+ op=CLEAR_FAULT') }
    if ($kind -ceq 'ARM') { return (Get-RxCount $c.rx '^REQ id=\d+ op=ARM$') }
    if ($kind -ceq 'CFG') { return (Get-RxCount $c.rx '^CFG ') }
    if ($kind -ceq 'RESOLVE') { return (Get-RxCount $c.rx '^RESOLVE ') }
    if ($kind -ceq 'ACKRESTART') { return (Get-RxCount $c.rx '^ACKRESTART ') }
    if ($kind -ceq 'STOPACK') { return (Get-RxCount $c.rx '^STOPACK ') }
    if ($kind -ceq 'WINDOW') { return (Get-RxCount $c.rx '^LEASE .* resetwin=1 ') }
    if ($kind -ceq 'REQ') { return (Get-RxCount $c.rx '^REQ ') }
    return -1
}

# The number of lines of a kind a run sent, as the difference between two snapshots of the (cumulative) receive log.
function Get-SentSince($c, $prev, [string]$kind) {
    $before = 0
    if ($null -ne $prev) { $before = Get-Sent $prev $kind }
    return ((Get-Sent $c $kind) - $before)
}

# The model of the mutant harness (the cycle test's): a mutant of one function, with each of its probes. A probe is @{ name; run } and its run answers $true when the
# check it stands for holds. The unchanged function must hold every probe; the mutant must break each one (a probe that throws under the mutant is counted as broken).
function Test-MutantW([string]$label, [string]$fnName, [string]$from, [string]$to, [hashtable[]]$probes) {
    $orig = Get-FunctionTextAny $fnName
    $i = $orig.IndexOf($from)
    if (($i -lt 0) -or ($orig.IndexOf($from, $i + 1) -ge 0)) {
        'FAIL  (mutant) ' + $label + ': its source text is not in ' + $fnName + ' exactly once'
        $script:fails = $script:fails + 1
        return
    }
    $mut = $orig.Replace($from, $to)
    foreach ($pr in $probes) {
        $script:mutTotal = $script:mutTotal + 1
        $script:inMutant = $false
        $origHeld = $false
        try { $origHeld = [bool](& $pr.run) } catch { $origHeld = $false }
        if (-not $origHeld) {
            'FAIL  (mutant) ' + $label + ' / ' + $pr.name + ': the probe fails on the unchanged ' + $fnName
            $script:fails = $script:fails + 1
            continue
        }
        $script:inMutant = $true
        $mutHeld = $true
        $threw = ''
        try { $mutHeld = & { . ([scriptblock]::Create($mut)); [bool](& $pr.run) } } catch { $mutHeld = $false; $threw = ' (the probe threw: ' + ($_.Exception.Message -replace '\s+', ' ') + ')' }
        $script:inMutant = $false
        if (-not $mutHeld) { '  ok    (mutant) ' + $label + ' / ' + $pr.name + ' is killed' + $threw; $script:mutKilled = $script:mutKilled + 1 }
        else { 'FAIL  (mutant) ' + $label + ' / ' + $pr.name + ' survives: its check passed on the mutated ' + $fnName; $script:fails = $script:fails + 1 }
    }
}

# ============ (A) static ============
try {
    $arm = Get-FunctionTextAny 'Invoke-HeadPlcArm'
    $iWin = $arm.IndexOf('Set-HeadPlcResetWindow $true')
    $iClr = $arm.IndexOf("op = 'CLEAR_FAULT'")
    $iCfg = $arm.IndexOf('Submit-HeadPlcCfg $cfg')
    $iArm = $arm.IndexOf("op = 'ARM'")
    $iRb = $arm.IndexOf('Test-HeadPlcValvePolicyReadback')
    $iFin = $arm.IndexOf('finally {')
    Check (($iWin -gt 0) -and ($iWin -lt $iClr) -and ($iClr -lt $iCfg) -and ($iCfg -lt $iArm) -and ($iArm -lt $iRb) -and ($iRb -lt $iFin)) '(A) Invoke-HeadPlcArm: the Reset window opens, then CLEAR_FAULT, then the CFG write, then ARM, then the readback, then the finally'
    Check (($iFin -gt 0) -and ($arm.IndexOf('Set-HeadPlcResetWindow $false', $iFin) -gt $iFin)) '(A) ... and the window is closed in the finally (on every path)'
    $iRes = $arm.IndexOf("Invoke-HeadPlcStopFire 'resolve_stale'")
    $iAck = $arm.IndexOf('Send-HeadPlcStopAck')
    $iRsv = $arm.IndexOf("verb = 'RESOLVE'")
    Check (($iRes -gt 0) -and ($iRes -lt $iAck) -and ($iAck -lt $iRsv) -and ($iRsv -lt $iClr)) '(A) ... the Reset route stops first (resolve_stale), then STOPACK, then RESOLVE, all before CLEAR_FAULT'
    $iAk = $arm.IndexOf("verb = 'ACKRESTART'")
    Check (($iAk -gt $iRsv) -and ($iAk -lt $iClr)) '(A) ... ACKRESTART is sent after the resolve and before CLEAR_FAULT'
    $nFromReset = ([regex]::Matches($arm.Substring(0, $iClr), '\(-not \$fromReset\)')).Count
    Check ($nFromReset -ge 3) ('(A) ... the ARM button is held back from the unresolved, the restart and the fault branch by -not $fromReset (' + $nFromReset + ' guards before CLEAR_FAULT)')
    Check ($arm -notmatch '(?i)Send-Head-Udp|Send-Gantry-Udp|Zmc-Exec|Invoke-WebRequest|System\.Net\.|Net\.Sockets|Start-Process|\bping\b') '(A) ... it names no vendor sender, no ZMC call and no network or process API'
    Check ($arm -notmatch '\?\.|\?\?') '(A) ... it uses no null-conditional or null-coalescing operator (not in Windows PowerShell 5.1)'
    $whole = $arm + (Get-FunctionTextAny 'Wait-HeadPlcArm')
    Check (([regex]::Matches($whole, '(?i)Start-Sleep')).Count -le 1) '(A) ... the only sleep in the sequence is the wait loop''s, on the server''s clock'

    $inv = Get-FunctionTextAny 'Invoke-Arm'
    $iCall = $inv.IndexOf('Invoke-HeadPlcArm $hpCall')
    $iHalt = $inv.IndexOf('$feederSync.halt = $false')
    $iStop = $inv.IndexOf('$script:stopSync.halt = $false')
    $iArmed = $inv.IndexOf('$machineState.armed = $true')
    Check (($iCall -gt 0) -and ($iCall -lt $iHalt) -and ($iHalt -lt $iStop) -and ($iStop -lt $iArmed)) '(A) Invoke-Arm calls the head PLC arm sequence before it releases a halt or sets armed'
    $iThrow = $inv.IndexOf('catch { $hpRefusal')
    $iRet = $inv.IndexOf('return', $iThrow)
    Check (($iThrow -gt $iCall) -and ($iRet -gt $iThrow) -and ($iRet -lt $iHalt)) '(A) ... in a try whose catch refuses (it fails closed) and the refusal returns before any halt'
    $iLive = $inv.IndexOf('$headLive')
    Check (($iLive -gt $iArmed) -and ($inv.IndexOf('Test-HeadPlcStateArmed') -gt $iLive)) '(A) ... "head live" is decided by Test-HeadPlcStateArmed (ST), after the gantry half'
} catch {
    'FAIL  (A) the static checks threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (B) the happy path ============
# A latched PLC (the arm model starts WDOG_TRIPPED, boot 1), the ARM button. The server's stop generation is set to 3 first, so that armgen = stopgen = 3 is told
# apart from 0 = 0. Then the machine is armed (as Invoke-Arm does), a second passes with the server's own tick, and the PLC is read: it beats only while stopgen
# equals armgen, so a PLC still ARMED shows that armgen was recorded.
$script:caseDefs['ok_button'] = {
    New-ArmWorld
    $script:headLink.stopGen = [long]3
    $c = Invoke-ArmOnce $null
    $script:machineState.armed = $true
    Invoke-SimTicks 24
    $c.after = [string]$script:hpsim.state
    $c.afterHb = [long](Get-HpHbAge ([double][MachineSim]::Now))
    $c.after_rx = @(Get-HeadPlcSimRx)
    return $c
}
try {
    $c = Get-Case 'ok_button'
    Check ($c.ok -and ($c.code -ceq '')) ('(B) the ARM button on a latched PLC arms (code ''' + $c.code + ''', why ''' + $c.why + ''')')
    $pWin = Get-RxPos $c.rx '^LEASE .* resetwin=1 '
    $pClr = Get-RxPos $c.rx '^REQ id=\d+ op=CLEAR_FAULT epoch=\d+$'
    $pCfg = Get-RxPos $c.rx '^CFG id=\d+ wdog=500 vpol=0 '
    $pArm = Get-RxPos $c.rx '^REQ id=\d+ op=ARM$'
    $pEnd = -1
    for ($i = 0; $i -lt $c.rx.Count; $i++) { if ([string]$c.rx[$i] -match '^LEASE .* resetwin=0 ') { $pEnd = $i } }
    Check (($pWin -ge 0) -and ($pWin -lt $pClr) -and ($pClr -lt $pCfg) -and ($pCfg -lt $pArm) -and ($pArm -lt $pEnd)) ('(B) the fake received, in order: LEASE resetwin=1, CLEAR_FAULT, CFG, ARM, LEASE resetwin=0 (at ' + $pWin + ', ' + $pClr + ', ' + $pCfg + ', ' + $pArm + ', ' + $pEnd + ')')
    $zlo = [long](-1 * [Math]::Round([double]$script:headCfg.z_max_down_mm * 100))
    $cfgLine = [string]$c.rx[$pCfg]
    Check ($cfgLine -match ('^CFG id=\d+ wdog=500 vpol=0 zlo=' + $zlo + ' zspd=1000 zacc=20000 rspd=5900 racc=118000$')) ('(B) the CFG line carries all seven words (zlo is the host''s own z_max_down_mm times the PLC scale): ' + $cfgLine)
    Check (($c.state -ceq 'ARMED') -and ($c.armCount -eq 1) -and ($c.activeWdog -eq 500)) '(B) the PLC reads ARMED once, with the window of 500 ms latched'
    Check ((@($c.session | ForEach-Object { $_.what }) -join ',') -ceq 'clear_fault,cfg,arm') ('(B) the PLC side saw clear_fault, cfg, arm in that order (' + (@($c.session | ForEach-Object { $_.what }) -join ',') + ')')
    Check ((-not $c.resetWin) -and ($c.armGen -eq 3) -and ($c.stopGen -eq 3)) '(B) the window is closed and armgen = stopgen = 3 on the link'
    Check ($c.rx[$pEnd] -match ' stopgen=3 armgen=3 ') '(B) the last LEASE carries stopgen=3 armgen=3'
    Check ($c.after -ceq 'ARMED') '(B) a second after the window closed the PLC still reads ARMED (the beat continues because armgen equals stopgen)'
    Check ($c.headFrames -eq 0) '(B) the sequence sent the vendor head board nothing'
    Check ((Get-RxCount $c.rx '^(REQ|CFG|RESOLVE|ACKRESTART|STOPACK|STOPPED) ') -eq 3) '(B) three lines in all besides the leases: CLEAR_FAULT, CFG, ARM'
    Check ($c.ms -lt 2000.0) ('(B) the whole sequence took ' + $c.ms + ' model ms (the author''s delays, not a measurement)')
} catch {
    'FAIL  (B) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# Step S11d (docs/SAFETY-RESIDUALS.md, departure 7): the Reset route's successful arm leaves the Reset window open for the init sequence, which closes it in its own
# finally; the ARM button's arm, and every refusal of the Reset route's arm, close it here as before. A window left open is what the sidecar's 60 s cap backs up.
$script:caseDefs['ok_reset_window'] = {
    New-ArmWorld
    $script:headLink.stopGen = [long]3
    return (Invoke-ArmOnce @{ source = 'reset' })
}
$script:caseDefs['reset_refused_window'] = {
    New-ArmWorld
    $script:headLink.stopGen = [long]3
    $script:hpsim.beatAt = [double][MachineSim]::Now - 10000.0
    Set-HeadPlcSimHbBlocked $true
    return (Invoke-ArmOnce @{ source = 'reset' })
}
try {
    $o = Get-Case 'ok_reset_window'
    Check ($o.ok -and ($o.state -ceq 'ARMED')) '(B2) the Reset route''s arm arms'
    $lastLease = -1
    for ($i = 0; $i -lt $o.rx.Count; $i++) { if ([string]$o.rx[$i] -match '^LEASE ') { $lastLease = $i } }
    $firstOpen = Get-RxPos $o.rx '^LEASE .* resetwin=1 '
    Check ($o.resetWin -and ($lastLease -ge 0) -and ([string]$o.rx[$lastLease] -match ' resetwin=1 ')) '(B2) ... and leaves the Reset window open for the init sequence: the last LEASE it sent still says resetwin=1'
    Check (($firstOpen -ge 0) -and ((Get-RxPos $o.rx '^LEASE .* resetwin=0 ' $firstOpen) -lt 0)) '(B2) ... and it sent no LEASE that closes the window after the one that opened it'
    $rf = Get-Case 'reset_refused_window'
    Check ((-not $rf.ok) -and ($rf.code -ceq 'head_plc_hb_not_reaching') -and (-not $rf.resetWin)) '(B2) a refusal of the Reset route''s arm closes the window as before'
} catch {
    'FAIL  (B2) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (C1) the preconditions: step 1 refuses before anything is sent ============
# One world, a refusal after another (each breaks one precondition and restores it), then a control that arms: nothing a refusal did is left behind. The refusal
# of step 1 sends nothing at all: no LEASE with the window open, no REQ, no CFG.
$script:caseDefs['pre'] = {
    New-ArmWorld
    $out = @{}
    $origCfg = $script:headPlcCfg
    $origDepth = $script:headCfg.z_max_down_mm
    $goodJson = '{"host":"127.0.0.1","port":1502,"z_pulses_per_mm":100,"r_pulses_per_deg":100,"z_unknown_raise_max_mm":2,"gantry_settle_ms":150,"motion":{"z_speed":1000,"z_accel":20000,"r_speed":5900,"r_accel":118000}}'
    $script:headBackend = 'vendor-udp'; $out.backend = Invoke-ArmOnce; $script:headBackend = 'plc-sim'
    $script:headPlcCfg = ConvertFrom-Json -InputObject ($goodJson.Replace('"z_pulses_per_mm":100,', '')); $out.scale = Invoke-ArmOnce; $script:headPlcCfg = $origCfg
    $script:headPlcCfg = ConvertFrom-Json -InputObject ($goodJson.Replace('"z_pulses_per_mm":100', '"z_pulses_per_mm":0')); $out.scaleZero = Invoke-ArmOnce; $script:headPlcCfg = $origCfg
    $script:headCfg.z_max_down_mm = $null; $out.depth = Invoke-ArmOnce; $script:headCfg.z_max_down_mm = $origDepth
    $script:headPlcCfg = ConvertFrom-Json -InputObject ($goodJson.Replace('"z_speed":1000,', '')); $out.motion = Invoke-ArmOnce; $script:headPlcCfg = $origCfg
    $script:headPlcCfg = ConvertFrom-Json -InputObject ($goodJson.Replace('"r_accel":118000', '"r_accel":0')); $out.motionZero = Invoke-ArmOnce; $script:headPlcCfg = $origCfg
    $script:HeadPlcCfgWdogMs = 199; $out.wdogLow = Invoke-ArmOnce
    $script:HeadPlcCfgWdogMs = 5001; $out.wdogHigh = Invoke-ArmOnce
    $script:HeadPlcCfgWdogMs = 500
    $script:headPlcValvePolicy = ''; $out.policy = Invoke-ArmOnce; $script:headPlcValvePolicy = 'hold'
    Set-HeadPlcSimLegUp $false; $out.leg = Invoke-ArmOnce; Set-HeadPlcSimLegUp $true
    $out.sentBefore = @{ window = (Get-Sent $out.leg 'WINDOW'); req = (Get-Sent $out.leg 'REQ'); cfg = (Get-Sent $out.leg 'CFG') }
    $out.control = Invoke-ArmOnce
    return $out
}
$script:caseDefs['link_down'] = {
    New-ArmWorld
    Set-HeadPlcSimSilent $true
    Invoke-SimTicks 8
    $c = Invoke-ArmOnce
    $c.windowSent = Get-Sent $c 'WINDOW'
    return $c
}
$script:caseDefs['contract'] = {
    New-ArmWorld
    Set-HeadPlcSimContractMismatch
    Invoke-SimTicks 3
    $c = Invoke-ArmOnce
    $c.windowSent = Get-Sent $c 'WINDOW'
    return $c
}
try {
    $p = Get-Case 'pre'
    Check ((-not $p.backend.ok) -and ($p.backend.code -ceq 'head_backend_refused')) ('(C1) vendor-udp: head_backend_refused (' + $p.backend.why + ')')
    Check ((-not $p.scale.ok) -and ($p.scale.code -ceq 'head_scale_unset') -and (Test-WhyHas $p.scale 'z_pulses_per_mm')) ('(C1) no PLC scale: head_scale_unset, naming plc.z_pulses_per_mm (' + $p.scale.why + ')')
    Check ((-not $p.scaleZero.ok) -and ($p.scaleZero.code -ceq 'head_scale_unset')) '(C1) a PLC scale of 0 is head_scale_unset too'
    Check ((-not $p.depth.ok) -and ($p.depth.code -ceq 'head_scale_unset') -and (Test-WhyHas $p.depth 'z_max_down_mm')) ('(C1) no host Z depth: head_scale_unset, naming z_max_down_mm (' + $p.depth.why + ')')
    Check ((-not $p.motion.ok) -and ($p.motion.code -ceq 'head_plc_window') -and (Test-WhyHas $p.motion 'z_speed')) ('(C1) a motion word missing: head_plc_window, naming plc.motion.z_speed (' + $p.motion.why + ')')
    Check ((-not $p.motionZero.ok) -and ($p.motionZero.code -ceq 'head_plc_window') -and (Test-WhyHas $p.motionZero 'r_accel')) '(C1) a motion word of 0 is head_plc_window, naming it'
    Check ((-not $p.wdogLow.ok) -and ($p.wdogLow.code -ceq 'head_plc_window')) '(C1) a watchdog window of 199 ms (below 200) is head_plc_window'
    Check ((-not $p.wdogHigh.ok) -and ($p.wdogHigh.code -ceq 'head_plc_window')) '(C1) a watchdog window of 5001 ms (above 5000) is head_plc_window'
    Check ((-not $p.policy.ok) -and ($p.policy.code -ceq 'head_backend_refused')) ('(C1) no resolved vacuum-on-stop policy: head_backend_refused (' + $p.policy.why + ')')
    Check ((-not $p.leg.ok) -and ($p.leg.code -ceq 'head_plc_stop_leg_down') -and (Test-WhyHas $p.leg 'stop connection')) ('(C1) the stop connection (#3) down: head_plc_stop_leg_down (' + $p.leg.why + ')')
    Check (($p.sentBefore.window -eq 0) -and ($p.sentBefore.req -eq 0) -and ($p.sentBefore.cfg -eq 0)) '(C1) all of those refused before anything was sent: no LEASE with the window open, no REQ, no CFG'
    Check ($p.control.ok -and ($p.control.state -ceq 'ARMED')) ('(C1) the control arms after all of them (nothing a refusal did was left behind; ' + $p.control.code + ')')
    $d = Get-Case 'link_down'
    Check ((-not $d.ok) -and ($d.code -ceq 'head_plc_link_down') -and ($d.windowSent -eq 0)) ('(C1) a silent sidecar (no fresh status): head_plc_link_down and no window opened (' + $d.why + ')')
    $k = Get-Case 'contract'
    Check ((-not $k.ok) -and ($k.code -ceq 'head_plc_contract') -and ($k.windowSent -eq 0)) ('(C1) a contract mismatch: head_plc_contract and no window opened (' + $k.why + ')')
} catch {
    'FAIL  (C1) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (C2) the bounded waits of step 3 ============
$script:caseDefs['hb_blocked'] = {
    New-ArmWorld
    # The PLC has not heard a beat for ten seconds and the beat does not reach it when the window opens (a lease it does not take, a write that does not land).
    $script:hpsim.beatAt = [double][MachineSim]::Now - 10000.0
    Set-HeadPlcSimHbBlocked $true
    return (Invoke-ArmOnce)
}
$script:caseDefs['busy'] = {
    New-ArmWorld
    # A move the PLC accepted and has not finished (an R axis, so no token is needed): AXIS_BUSY_MASK reads bit 8 for a minute of model time.
    [void]$script:hpsim.moves.Add(@{ axis = 8; from = 0; to = 100000; start = [double][MachineSim]::Now; dur = 60000.0; cmd = @{ seq = 0; doneAt = $null } })
    Invoke-SimTicks 3
    return (Invoke-ArmOnce)
}
$script:caseDefs['silent_in_wait'] = {
    New-ArmWorld
    $script:hpsim.beatAt = [double][MachineSim]::Now - 10000.0
    # The sidecar goes silent just as the window opens, and 400 ms pass before the first pass reads: the newest status is then stale, and stays stale.
    $script:afterWindowOpen = { Set-HeadPlcSimSilent $true; Start-Sleep -Milliseconds 400 }
    return (Invoke-ArmOnce)
}
$script:caseDefs['lost_in_wait'] = {
    New-ArmWorld
    $script:hpsim.beatAt = [double][MachineSim]::Now - 10000.0
    $script:afterWindowOpen = { $script:headLink.lost = $true }
    return (Invoke-ArmOnce)
}
try {
    $h = Get-Case 'hb_blocked'
    Check ((-not $h.ok) -and ($h.code -ceq 'head_plc_hb_not_reaching') -and (Test-WhyHas $h 'HOST_HB_AGE reads') -and (Test-WhyHas $h 'window of 500 ms')) ('(C2) a beat that never reaches the PLC: head_plc_hb_not_reaching, naming the age and the window (' + $h.why + ')')
    Check (($h.ms -ge 2000.0) -and ($h.ms -lt 2200.0)) ('(C2) ... after the 2 s bound of step 3 and not before it (' + $h.ms + ' model ms)')
    Check (((Get-Sent $h 'CLEAR_FAULT') -eq 0) -and ((Get-Sent $h 'CFG') -eq 0) -and ((Get-Sent $h 'ARM') -eq 0) -and (-not $h.resetWin)) '(C2) ... nothing was written to the PLC and the window is closed again'
    $b = Get-Case 'busy'
    Check ((-not $b.ok) -and ($b.code -ceq 'head_plc_busy_after_abort') -and (Test-WhyHas $b 'busy mask still reads 256')) ('(C2) an accepted move still in flight after 2 s: head_plc_busy_after_abort (' + $b.why + ')')
    Check (((Get-Sent $b 'CLEAR_FAULT') -eq 0) -and (-not $b.resetWin) -and ($b.ms -ge 2000.0)) '(C2) ... nothing was written and the window is closed'
    $s = Get-Case 'silent_in_wait'
    Check ((-not $s.ok) -and ($s.code -ceq 'head_plc_link_down') -and (Test-WhyHas $s 'no fresh status within 2 s')) ('(C2) a sidecar that goes silent in step 3: head_plc_link_down (' + $s.why + ')')
    $l = Get-Case 'lost_in_wait'
    Check ((-not $l.ok) -and ($l.code -ceq 'head_plc_link_down') -and (Test-WhyHas $l 'lost while waiting for the heartbeat')) ('(C2) HL1 lost in step 3: head_plc_link_down (' + $l.why + ')')
} catch {
    'FAIL  (C2) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (C3) the ARM button against the Reset route: a latched FAULT, a PLC restart, an unconfirmed command (step 5) ============
$script:caseDefs['fault_matrix'] = {
    New-ArmWorld @{ startState = 'FAULT'; fcode = 7; faultMask = 4 }
    $out = @{}
    $out.button = Invoke-ArmOnce $null
    $out.none = Invoke-ArmOnce @{ source = 'reset'; fault_seen = '' }
    $out.wrong = Invoke-ArmOnce @{ source = 'reset'; fault_seen = '6' }
    $out.junk = Invoke-ArmOnce @{ source = 'reset'; fault_seen = '7x' }
    # A call that carries the confirmation but is not the Reset route's: the ARM button never clears a fault, whatever it is handed.
    $out.claimed = Invoke-ArmOnce @{ source = 'arm'; fault_seen = '7' }
    $out.clrBefore = Get-Sent $out.claimed 'CLEAR_FAULT'
    $out.good = Invoke-ArmOnce @{ source = 'reset'; fault_seen = '7' }
    return $out
}
try {
    $f = Get-Case 'fault_matrix'
    Check ((-not $f.button.ok) -and ($f.button.code -ceq 'head_plc_not_armed') -and (Test-WhyHas $f.button 'fault code 7, axis 2') -and (Test-WhyHas $f.button 'never clears a fault')) ('(C3) the ARM button on a latched FAULT: head_plc_not_armed, naming the code and the axis, and that the button never clears it (' + $f.button.why + ')')
    Check ((-not $f.none.ok) -and ($f.none.code -ceq 'head_plc_not_armed') -and (Test-WhyHas $f.none 'fault code none, not 7')) '(C3) the Reset route with no fault_seen: refused, the confirmation names none'
    Check ((-not $f.wrong.ok) -and (Test-WhyHas $f.wrong 'fault code 6, not 7')) '(C3) ... with fault_seen of another code (6): refused'
    Check ((-not $f.junk.ok) -and (Test-WhyHas $f.junk 'fault code none, not 7')) '(C3) ... with a fault_seen that is not a whole number (7x): refused, read as none'
    Check ((-not $f.claimed.ok) -and (Test-WhyHas $f.claimed 'never clears a fault')) '(C3) a call that is not the Reset route''s but carries fault_seen=7 is still refused: the ARM button never clears a fault, whatever it is handed'
    Check ($f.clrBefore -eq 0) '(C3) none of the five refusals wrote a CLEAR_FAULT (a fault is cleared only on a confirmation that names it, from the Reset route)'
    Check ($f.good.ok -and ($f.good.state -ceq 'ARMED') -and ((Get-Sent $f.good 'CLEAR_FAULT') -eq 1) -and ($f.good.armCount -eq 1)) ('(C3) ... with fault_seen of 7: CLEAR_FAULT, CFG, ARM, and the PLC reads ARMED (' + $f.good.code + ')')
    Check ((Get-HeadPlcFaultWords @{ fcode = 3; faxes = 5 }) -ceq 'fault code 3, axes 0, 2') '(C3) the words for a fault name several axes of AXIS_FAULT_MASK'
    Check ((Get-HeadPlcFaultWords @{ fcode = 3; faxes = 0 }) -ceq 'fault code 3, no axis is named in the status') '(C3) ... and say when the status names none'
} catch {
    'FAIL  (C3) fault threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

$script:caseDefs['restart_matrix'] = {
    New-ArmWorld
    Set-HeadPlcSimBoot 2
    Invoke-SimTicks 3
    $out = @{}
    Update-HeadPlcNeedsReset
    $out.needBefore = [bool]$script:machineState.head_needs_reset
    $out.causeBefore = [string]$script:headPlcResetCause
    $out.button = Invoke-ArmOnce $null
    Update-HeadPlcNeedsReset
    $out.needAfterButton = [bool]$script:machineState.head_needs_reset
    $out.none = Invoke-ArmOnce @{ source = 'reset'; restart_ack = '' }
    $out.wrong = Invoke-ArmOnce @{ source = 'reset'; restart_ack = '1' }
    $out.claimed = Invoke-ArmOnce @{ source = 'arm'; restart_ack = '2' }
    $out.ackBefore = Get-Sent $out.claimed 'ACKRESTART'
    $out.bootAckBefore = $script:headPlcBootAck
    $out.good = Invoke-ArmOnce @{ source = 'reset'; restart_ack = '2' }
    Update-HeadPlcNeedsReset
    $out.needAfter = [bool]$script:machineState.head_needs_reset
    return $out
}
$script:caseDefs['rehome_sidecar'] = {
    New-ArmWorld
    # The host believes no restart is pending (BOOT_COUNT equals the acknowledged one) and the sidecar says one is: its own refusal is still reported by name.
    Set-HeadPlcSimRehomePending $true
    return (Invoke-ArmOnce $null)
}
try {
    $r = Get-Case 'restart_matrix'
    Check ($r.needBefore -and ($r.causeBefore -ceq 'boot_count')) '(C3) a BOOT_COUNT change sets head_needs_reset with the cause boot_count'
    Check ((-not $r.button.ok) -and ($r.button.code -ceq 'head_plc_restart_unacknowledged') -and (Test-WhyHas $r.button 'BOOT_COUNT 1 to 2') -and (Test-WhyHas $r.button 'Press Reset')) ('(C3) the ARM button after a restart: head_plc_restart_unacknowledged, naming the counts and the Reset dialog (' + $r.button.why + ')')
    Check ($r.needAfterButton -and ((Get-Sent $r.button 'ACKRESTART') -eq 0) -and ((Get-Sent $r.button 'CLEAR_FAULT') -eq 0)) '(C3) ... it sent no ACKRESTART and no CLEAR_FAULT, and the restart is still pending'
    Check ((-not $r.none.ok) -and ($r.none.code -ceq 'head_plc_restart_unacknowledged') -and (Test-WhyHas $r.none 'BOOT_COUNT none, not 2')) '(C3) the Reset route with no restart_ack: refused, the confirmation names none'
    Check ((-not $r.wrong.ok) -and (Test-WhyHas $r.wrong 'BOOT_COUNT 1, not 2')) '(C3) ... with the old BOOT_COUNT (1): refused'
    Check ((-not $r.claimed.ok) -and ($r.claimed.code -ceq 'head_plc_restart_unacknowledged') -and (Test-WhyHas $r.claimed 'Press Reset')) '(C3) ... a call that is not the Reset route''s but carries restart_ack=2 is refused too: the ARM button never acknowledges a restart'
    Check (($r.ackBefore -eq 0) -and ($r.bootAckBefore -eq 1)) '(C3) ... none of them sent an ACKRESTART, and the acknowledged BOOT_COUNT is still 1'
    Check ($r.good.ok -and ($r.good.state -ceq 'ARMED')) ('(C3) the Reset route with restart_ack of 2 arms (' + $r.good.code + ': ' + $r.good.why + ')')
    $pAck = Get-RxPos $r.good.rx '^ACKRESTART id=\d+ boot=2 by=operator$'
    $pClr = Get-RxPos $r.good.rx '^REQ id=\d+ op=CLEAR_FAULT'
    Check (($pAck -ge 0) -and ($pAck -lt $pClr) -and ((Get-Sent $r.good 'ACKRESTART') -eq 1)) '(C3) ... ACKRESTART boot=2 by=operator went out once, before CLEAR_FAULT'
    Check (($r.good.bootAck -eq 2) -and (-not $r.needAfter)) '(C3) ... the acknowledged BOOT_COUNT is now 2 and head_needs_reset has cleared'
    $rs = Get-Case 'rehome_sidecar'
    Check ((-not $rs.ok) -and ($rs.code -ceq 'head_plc_restart_unacknowledged') -and (Test-WhyHas $rs 'CLEAR_FAULT was refused') -and (Test-WhyHas $rs 'not been acknowledged')) ('(C3) a restart only the sidecar knows (rehome_required): the same code, from its refusal of CLEAR_FAULT (' + $rs.why + ')')
} catch {
    'FAIL  (C3) restart threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

$script:caseDefs['lost_matrix'] = {
    New-ArmWorld
    Set-HeadPlcSimLostSeq 17 'MOVE_ABS' $false
    Invoke-SimTicks 3
    $out = @{}
    $out.button = Invoke-ArmOnce $null
    $out.none = Invoke-ArmOnce @{ source = 'reset'; stale_ack = '' }
    $out.wrong = Invoke-ArmOnce @{ source = 'reset'; stale_ack = '16' }
    $out.claimed = Invoke-ArmOnce @{ source = 'arm'; stale_ack = '17' }
    $out.firesBefore = @(Get-HeadPlcSimFires).Count
    $out.notConsumed = Invoke-ArmOnce @{ source = 'reset'; stale_ack = '17' }
    Set-HeadPlcSimLostSeq 17 'MOVE_ABS' $true
    Invoke-SimTicks 3
    $out.good = Invoke-ArmOnce @{ source = 'reset'; stale_ack = '17' }
    return $out
}
$script:caseDefs['inflight_matrix'] = {
    New-ArmWorld
    Set-HeadPlcSimInflight 9 'MOVE_ABS'
    Invoke-SimTicks 3
    $out = @{}
    Set-HeadPlcSimVerdictMode 'none'
    $out.noVerdict = Invoke-ArmOnce @{ source = 'reset'; stale_ack = '9' }
    Set-HeadPlcSimVerdictMode 'SENT NOT CONFIRMED'
    $out.notAcked = Invoke-ArmOnce @{ source = 'reset'; stale_ack = '9' }
    Set-HeadPlcSimVerdictMode 'ACKNOWLEDGED'
    $out.good = Invoke-ArmOnce @{ source = 'reset'; stale_ack = '9' }
    return $out
}
$script:caseDefs['unknown_matrix'] = {
    New-ArmWorld
    # The sidecar holds an unconfirmed command and has said nothing about it (no UNRESOLVED line): only its refusal of the first command reaches the host.
    Set-HeadPlcSimUnresolvedSilently 1
    $out = @{}
    $out.first = Invoke-ArmOnce $null
    $out.second = Invoke-ArmOnce @{ source = 'reset'; stale_ack = '1' }
    $out.firesAfter = @(Get-HeadPlcSimFires).Count
    return $out
}
try {
    $u = Get-Case 'lost_matrix'
    Check ((-not $u.button.ok) -and ($u.button.code -ceq 'head_plc_unresolved_command') -and (Test-WhyHas $u.button 'seq 17 (MOVE_ABS)') -and (Test-WhyHas $u.button 'may already have run')) ('(C3) the ARM button with a SEQ left unconfirmed: head_plc_unresolved_command, naming the SEQ and the op (' + $u.button.why + ')')
    Check (((Get-Sent $u.button 'CLEAR_FAULT') -eq 0) -and ((Get-Sent $u.button 'RESOLVE') -eq 0) -and ((Get-Sent $u.button 'STOPACK') -eq 0) -and ($u.button.fires.Count -eq 0)) '(C3) ... the button sent no RESOLVE, fired no stop and wrote nothing'
    Check ((-not $u.none.ok) -and ($u.none.code -ceq 'head_plc_unresolved_command') -and (Test-WhyHas $u.none 'names seq none, not seq 17')) '(C3) the Reset route with no stale_ack: refused'
    Check ((-not $u.wrong.ok) -and (Test-WhyHas $u.wrong 'names seq 16, not seq 17')) '(C3) ... with another SEQ (16): refused'
    Check ((-not $u.claimed.ok) -and (Test-WhyHas $u.claimed 'Press Reset') -and ($u.firesBefore -eq 0)) '(C3) ... a call that is not the Reset route''s but carries stale_ack=17 is refused as well, and no stop was fired for any of them'
    Check ((-not $u.notConsumed.ok) -and ($u.notConsumed.code -ceq 'head_plc_unresolved_command') -and (Test-WhyHas $u.notConsumed 'RESOLVE was refused (not_consumed)') -and (Test-WhyHas $u.notConsumed 'again in a moment')) ('(C3) a SEQ the PLC has not consumed yet: stop, STOPACK and RESOLVE are sent and the sidecar refuses not_consumed (' + $u.notConsumed.why + ')')
    $pStop = Get-RxPos $u.notConsumed.rx '^STOPPED '
    $pSa = Get-RxPos $u.notConsumed.rx '^STOPACK fire=1 epoch=\d+$'
    $pRs = Get-RxPos $u.notConsumed.rx '^RESOLVE id=\d+ seq=17$'
    Check (($pStop -ge 0) -and ($pStop -lt $pSa) -and ($pSa -lt $pRs)) ('(C3) ... in the order STOPPED, STOPACK, RESOLVE seq=17 (at ' + $pStop + ', ' + $pSa + ', ' + $pRs + ')')
    Check (($u.notConsumed.fires.Count -eq 1) -and ([string]$u.notConsumed.fires[0].src -ceq 'resolve_stale')) '(C3) ... the one stop fired for it had the reason resolve_stale'
    Check ($u.good.ok -and ($u.good.state -ceq 'ARMED') -and ($u.good.fires.Count -eq 2)) ('(C3) a SEQ the PLC has consumed: RESOLVE is answered and the sequence goes on to ARMED (' + $u.good.code + ': ' + $u.good.why + ')')
    $pCl = Get-RxPos $u.good.rx '^REQ id=\d+ op=CLEAR_FAULT epoch=3$'
    Check (($pCl -ge 0) -and ((Get-SentSince $u.good $u.notConsumed 'CLEAR_FAULT') -eq 1)) '(C3) ... CLEAR_FAULT names the STOP_EPOCH read AFTER the resolve''s stop (3), not the one read before it, and needed no retry'
    Check ((@($u.good.session | Where-Object { $_.what -ceq 'resolve_lost' }).Count -eq 1)) '(C3) ... and the PLC side saw the resolve of the lost SEQ'

    $v = Get-Case 'inflight_matrix'
    Check ((-not $v.noVerdict.ok) -and (Test-WhyHas $v.noVerdict 'verdict not received') -and ((Get-Sent $v.noVerdict 'STOPACK') -eq 0) -and ((Get-Sent $v.noVerdict 'RESOLVE') -eq 0)) ('(C3) the stop for the resolve gets no verdict in 2 s: refused, no STOPACK and no RESOLVE sent (' + $v.noVerdict.why + ')')
    Check ($v.noVerdict.ms -ge 2000.0) ('(C3) ... after the 2 s bound (' + $v.noVerdict.ms + ' model ms)')
    Check ((-not $v.notAcked.ok) -and (Test-WhyHas $v.notAcked 'SENT NOT CONFIRMED') -and ((Get-Sent $v.notAcked 'STOPACK') -eq 0) -and ((Get-Sent $v.notAcked 'RESOLVE') -eq 0)) '(C3) a verdict of SENT NOT CONFIRMED: refused, the verdict named, no STOPACK, no RESOLVE'
    Check ($v.good.ok -and ($v.good.state -ceq 'ARMED') -and ((Get-Sent $v.good 'STOPACK') -eq 1) -and ((Get-Sent $v.good 'RESOLVE') -eq 1)) ('(C3) an ACKNOWLEDGED verdict: STOPACK, RESOLVE (consumed), then the arm completes (' + $v.good.code + ': ' + $v.good.why + ')')
    Check ((@($v.good.session | Where-Object { $_.what -ceq 'resolve_inflight' }).Count -eq 1)) '(C3) ... the PLC side saw the resolve of the unconfirmed command, after the confirmed stop'

    $w = Get-Case 'unknown_matrix'
    Check ((-not $w.first.ok) -and ($w.first.code -ceq 'head_plc_unresolved_command') -and (Test-WhyHas $w.first 'CLEAR_FAULT was refused')) ('(C3) the sidecar refuses CLEAR_FAULT as unresolved with no UNRESOLVED line: the same code (' + $w.first.why + ')')
    Check ((-not $w.second.ok) -and ($w.second.code -ceq 'head_plc_unresolved_command') -and (Test-WhyHas $w.second 'no SEQ can be named') -and ($w.firesAfter -eq 0)) '(C3) then the Reset route cannot match a stale_ack to a SEQ nobody named: refused (fail closed), and no stop was fired'
} catch {
    'FAIL  (C3) unresolved threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (C4) the sidecar's and the PLC's own refusals of CLEAR_FAULT and ARM (steps 4, 6, 8) ============
$script:refusalList = @(
    @{ name = 'cf_host_silent'; op = 'CLEAR_FAULT'; why = 'host_silent'; code = 'head_plc_hb_not_reaching'; word = 'CLEAR_FAULT was refused HOST_SILENT' },
    @{ name = 'cf_lease'; op = 'CLEAR_FAULT'; why = 'lease'; code = 'head_plc_not_armed'; word = 'CLEAR_FAULT was refused: lease' },
    @{ name = 'cf_fault_active'; op = 'CLEAR_FAULT'; why = 'fault_active'; code = 'head_plc_not_armed'; word = 'CLEAR_FAULT was refused: fault_active' },
    @{ name = 'cf_link_down'; op = 'CLEAR_FAULT'; why = 'link_down'; code = 'head_plc_link_down'; word = 'CLEAR_FAULT was refused' },
    @{ name = 'arm_host_silent'; op = 'ARM'; why = 'host_silent'; code = 'head_plc_hb_not_reaching'; word = 'ARM was refused HOST_SILENT' },
    @{ name = 'arm_lease'; op = 'ARM'; why = 'lease'; code = 'head_plc_not_armed'; word = 'ARM was refused: lease' },
    @{ name = 'arm_wdog_tripped'; op = 'ARM'; why = 'wdog_tripped'; code = 'head_plc_not_armed'; word = 'ARM was refused: wdog_tripped' },
    @{ name = 'arm_stop_latched'; op = 'ARM'; why = 'stop_latched'; code = 'head_plc_not_armed'; word = 'ARM was refused: stop_latched' },
    @{ name = 'arm_fault_active'; op = 'ARM'; why = 'fault_active'; code = 'head_plc_not_armed'; word = 'ARM was refused: fault_active' },
    @{ name = 'arm_config_invalid'; op = 'ARM'; why = 'config_invalid'; code = 'head_plc_not_armed'; word = 'CAP word' },
    @{ name = 'arm_already_armed'; op = 'ARM'; why = 'already_armed'; code = 'head_plc_not_armed'; word = 'press Disarm' }
)
$script:caseDefs['refusals'] = {
    New-ArmWorld
    $out = @{}
    $prev = $null
    foreach ($d in $script:refusalList) {
        Set-HeadPlcSimRefuseNext ([string]$d.why) ([string]$d.op)
        $c = Invoke-ArmOnce
        $c.cf = Get-SentSince $c $prev 'CLEAR_FAULT'
        $c.cfg = Get-SentSince $c $prev 'CFG'
        $c.arm = Get-SentSince $c $prev 'ARM'
        $out[[string]$d.name] = $c
        $prev = $c
    }
    # The PLC's own CAP words: a CAP word that reads 0 is CONFIG_INVALID at ARM without any injected refusal.
    Set-HeadPlcSimCapZero $true
    $out['cap_zero'] = Invoke-ArmOnce
    Set-HeadPlcSimCapZero $false
    $out['control'] = Invoke-ArmOnce
    return $out
}
$script:caseDefs['already_armed_start'] = {
    New-ArmWorld @{ startState = 'ARMED' }
    return (Invoke-ArmOnce)
}
$script:caseDefs['not_reset_once'] = {
    New-ArmWorld
    Set-HeadPlcSimEpochDrift 1
    return (Invoke-ArmOnce)
}
$script:caseDefs['not_reset_twice'] = {
    New-ArmWorld
    Set-HeadPlcSimEpochDrift 2
    return (Invoke-ArmOnce)
}
$script:caseDefs['ignored'] = {
    New-ArmWorld
    $out = @{}
    Set-HeadPlcSimEffectIgnored 'CLEAR_FAULT'
    $out.clear = Invoke-ArmOnce
    Set-HeadPlcSimEffectIgnored 'ARM'
    $out.arm = Invoke-ArmOnce
    return $out
}
try {
    $r = Get-Case 'refusals'
    foreach ($d in $script:refusalList) {
        $c = $r[[string]$d.name]
        Check ((-not $c.ok) -and ($c.code -ceq [string]$d.code) -and (Test-WhyHas $c ([string]$d.word)) -and (-not $c.resetWin)) ('(C4) ' + $d.op + ' refused ' + $d.why + ': ' + $d.code + ', the text names it (' + $c.why + ')')
        if ([string]$d.op -ceq 'CLEAR_FAULT') {
            Check (($c.cfg -eq 0) -and ($c.arm -eq 0)) ('(C4) ... after a refused CLEAR_FAULT no CFG and no ARM was sent (' + $d.name + ')')
        } else {
            Check (($c.cf -eq 1) -and ($c.cfg -eq 1) -and ($c.arm -eq 1) -and ($c.armGen -eq -1) -and (-not $c.r.armSent)) ('(C4) ... a refused ARM came after one CLEAR_FAULT and one CFG, armgen was not recorded (it is still -1, the fresh link state; regression review rank 5), and armSent is false: the PLC said no, so it is not ARMED and the wrapper''s "nothing was armed" stands (' + $d.name + ')')
        }
    }
    $z = $r['cap_zero']
    Check ((-not $z.ok) -and ($z.code -ceq 'head_plc_not_armed') -and (Test-WhyHas $z 'config_invalid')) ('(C4) a CAP word that still reads 0: the PLC refuses ARM config_invalid, and the text says a CAP word may be unmeasured (' + $z.why + ')')
    Check ((-not $z.ok) -and (Test-WhyHas $z 'CAP word') -and ($z.armCount -eq 0)) '(C4) ... the PLC was never armed by any of the refused runs (armCount 0)'
    Check ($r['control'].ok -and ($r['control'].state -ceq 'ARMED') -and ($r['control'].armCount -eq 1)) '(C4) the control after all of them arms: a refusal leaves nothing behind in the host'

    $a = Get-Case 'already_armed_start'
    Check ((-not $a.ok) -and ($a.code -ceq 'head_plc_not_armed') -and (Test-WhyHas $a 'already reports ARMED') -and (Test-WhyHas $a 'Disarm') -and ((Get-Sent $a 'CLEAR_FAULT') -eq 0) -and ((Get-Sent $a 'ARM') -eq 0)) ('(C4) a PLC that already reads ARMED: refused at step 4, before any CLEAR_FAULT (' + $a.why + ')')

    $n1 = Get-Case 'not_reset_once'
    $e1 = @($n1.rx | Where-Object { $_ -match '^REQ id=\d+ op=CLEAR_FAULT epoch=\d+$' } | ForEach-Object { [long]([regex]::Match($_, 'epoch=(\d+)').Groups[1].Value) })
    Check ($n1.ok -and ($e1.Count -eq 2) -and ($e1[1] -eq ($e1[0] + 1)) -and ($n1.state -ceq 'ARMED')) ('(C4) CLEAR_FAULT refused NOT_RESET once (a stop event moved STOP_EPOCH): one retry with the epoch read again, then the arm completes (epochs ' + ($e1 -join ', ') + ')')
    $n2 = Get-Case 'not_reset_twice'
    Check ((-not $n2.ok) -and ($n2.code -ceq 'head_plc_not_armed') -and (Test-WhyHas $n2 'NOT_RESET twice') -and ((Get-Sent $n2 'CLEAR_FAULT') -eq 2) -and ((Get-Sent $n2 'CFG') -eq 0)) ('(C4) NOT_RESET twice: refused after exactly two CLEAR_FAULTs, no CFG (' + $n2.why + ')')

    $g = Get-Case 'ignored'
    Check ((-not $g.clear.ok) -and ($g.clear.code -ceq 'head_plc_not_armed') -and (Test-WhyHas $g.clear 'does not show the latch cleared') -and (Test-WhyHas $g.clear 'WDOG_TRIPPED') -and ((Get-Sent $g.clear 'CFG') -eq 0)) ('(C4) CLEAR_FAULT accepted but the status still shows the latch: refused (the ticket is not the effect), no CFG (' + $g.clear.why + ')')
    Check ((-not $g.arm.ok) -and (Test-WhyHas $g.arm 'does not show ARMED') -and ($g.arm.armGen -eq -1)) '(C4) ARM accepted but the status does not show ARMED: refused, and armgen was not recorded (still -1)'
} catch {
    'FAIL  (C4) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (C5) the config write (step 7) and the readback (step 9) ============
$script:caseDefs['cfg_modes'] = {
    New-ArmWorld
    $out = @{}
    $prev = $null
    foreach ($m in @('write_failed', 'drop', 'silent')) {
        Set-HeadPlcSimCfgMode $m
        $c = Invoke-ArmOnce
        $c.cf = Get-SentSince $c $prev 'CLEAR_FAULT'
        $c.cfg = Get-SentSince $c $prev 'CFG'
        $c.arm = Get-SentSince $c $prev 'ARM'
        $out[$m] = $c
        $prev = $c
    }
    Set-HeadPlcSimCfgMode 'ok'
    $out['control'] = Invoke-ArmOnce
    return $out
}
$script:caseDefs['rb_wdog'] = {
    New-ArmWorld
    Set-HeadPlcSimArmLatch 750 0
    return (Invoke-ArmOnce)
}
$script:caseDefs['rb_policy'] = {
    New-ArmWorld
    Set-HeadPlcSimArmLatch 500 1
    return (Invoke-ArmOnce)
}
$script:caseDefs['rb_drop'] = {
    New-ArmWorld @{} 'drop'
    return (Invoke-ArmOnce)
}
$script:caseDefs['rb_windows'] = {
    New-ArmWorld
    $out = @{}
    foreach ($w in @(1200, 200, 5000)) {
        $script:HeadPlcCfgWdogMs = $w
        $c = Invoke-ArmOnce
        $c.cfgLine = [string]@($c.rx | Where-Object { $_ -match '^CFG ' } | Select-Object -Last 1)[0]
        $c.stillArmed = $false
        if ($c.ok) {
            $script:machineState.armed = $true
            Invoke-SimTicks 24
            $c.stillArmed = ([string]$script:hpsim.state -ceq 'ARMED')
            $script:machineState.armed = $false
        }
        $out[[string]$w] = $c
        Set-HeadPlcSimState 'WDOG_TRIPPED' 'WATCHDOG'
        Invoke-SimTicks 2
    }
    $script:HeadPlcCfgWdogMs = 500
    return $out
}
$script:stripAwdog = $false
$script:origReadHeadLinkLines = ${function:Read-HeadLinkLines}
function Read-HeadLinkLines($hl) {
    $lines = @(& $script:origReadHeadLinkLines $hl)
    if (-not $script:stripAwdog) { return $lines }
    $out = @()
    foreach ($l in $lines) { $out += ([string]$l -replace ' awdog=[0-9]+', '') }
    return $out
}
$script:caseDefs['old_sidecar'] = {
    New-ArmWorld
    $script:stripAwdog = $true
    Invoke-SimTicks 3
    $c = Invoke-ArmOnce
    $script:stripAwdog = $false
    return $c
}
try {
    $m = Get-Case 'cfg_modes'
    foreach ($mode in @('write_failed', 'drop', 'silent')) {
        $c = $m[$mode]
        Check ((-not $c.ok) -and ($c.code -ceq 'head_plc_not_armed') -and (Test-WhyHas $c 'config write did not return') -and (Test-WhyHas $c 'ARM was not sent')) ('(C4) a CFG write that ends ' + $mode + ': refused, and the text says ARM was not sent (' + $c.why + ')')
        Check (($c.cf -eq 1) -and ($c.cfg -eq 1) -and ($c.arm -eq 0) -and ($c.armCount -eq 0)) ('(C4) ... CLEAR_FAULT and CFG went out and ARM did not (' + $mode + ')')
    }
    Check (($m['write_failed'].why -like '*(write_failed)*') -and ($m['drop'].why -like '*(stop)*') -and ($m['silent'].why -like '*(SUBMITTED)*')) '(C4) ... each text names how the CFG ticket ended: write_failed, stop (DROPPED), SUBMITTED (never answered)'
    Check ($m['silent'].ms -ge 3000.0) ('(C4) ... a CFG nobody answers is waited for 3 s and no longer (' + $m['silent'].ms + ' model ms is the whole run)')
    Check ($m['control'].ok -and ($m['control'].state -ceq 'ARMED')) '(C4) the control after the CFG failures arms'

    $w = Get-Case 'rb_wdog'
    Check ((-not $w.ok) -and ($w.code -ceq 'head_plc_config_mismatch') -and (Test-WhyHas $w 'ACTIVE_WDOG_MS reads 750 after ARM but 500 was sent') -and (Test-WhyHas $w 'sent a stop')) ('(C5) the PLC latched another window than the one sent: head_plc_config_mismatch, and the text says the PLC was sent a stop (' + $w.why + ')')
    Check (($w.fires.Count -eq 1) -and ([string]$w.fires[0].src -ceq 'arm_readback') -and ($w.state -ceq 'STOP_LATCHED') -and ($w.stopGen -eq 1)) '(C5) ... the stop leg was fired once with the reason arm_readback, the PLC reads STOP_LATCHED and the server''s stop generation moved'
    $q = Get-Case 'rb_policy'
    Check ((-not $q.ok) -and ($q.code -ceq 'valve_policy_mismatch') -and (Test-WhyHas $q 'ACTIVE_VALVE_POLICY reads 1') -and ($q.fires.Count -eq 1) -and ([string]$q.fires[0].src -ceq 'arm_readback')) ('(C5) the PLC latched another valve policy than the one sent: valve_policy_mismatch, stop fired (' + $q.why + ')')
    Check (($q.lastArmed -eq -1) -and ($w.lastArmed -eq -1)) '(C5) ... a refused readback records no last-armed policy (g1-28)'
    $d = Get-Case 'rb_drop'
    Check ($d.lastArmed -eq 1) '(C5) policy drop: the host records the code it read back after the ARM (1), which the valve-policy status names after a DISARM (g1-28)'
    Check ((Get-Case 'ok_button').lastArmed -eq 0) '(C5) policy hold: the host records the code 0 it read back after a good ARM (g1-28)'
    Check ($d.ok -and ((Get-Sent $d 'CFG') -eq 1) -and (@($d.rx | Where-Object { $_ -match '^CFG .* vpol=1 ' }).Count -eq 1) -and ($d.fires.Count -eq 0)) ('(C5) policy drop: the CFG line carries vpol=1, the readback agrees, no stop (' + $d.code + ')')
    $ws = Get-Case 'rb_windows'
    foreach ($k in @('1200', '200', '5000')) {
        $c = $ws[$k]
        Check ($c.ok -and ($c.activeWdog -eq [long]$k) -and ($c.cfgLine -match (' wdog=' + $k + ' ')) -and ($c.fires.Count -eq 0)) ('(C5) a window of ' + $k + ' ms: sent in the CFG, read back as ACTIVE_WDOG_MS, no false mismatch (' + $c.code + ')')
    }
    Check ($ws['1200'].stillArmed) '(C5) ... and the PLC with a 1200 ms window stays ARMED under the server''s own beat'
    $o = Get-Case 'old_sidecar'
    Check ((-not $o.ok) -and ($o.code -ceq 'head_plc_not_armed') -and (Test-WhyHas $o 'no awdog word') -and ((Get-Sent $o 'CLEAR_FAULT') -eq 0)) ('(C5) a status line without awdog (a sidecar older than this software): refused before anything is written (' + $o.why + ')')
} catch {
    'FAIL  (C4/C5) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (C6) every exit after ARM was sent fires the stop, at stop generation 0 too (combined review fix, report item r1-67) ============
# Why stop generation 0: the server's heartbeat runs while its stop generation equals the arm generation. A process that has never fired a stop has both at 0, and
# the arm generation is recorded only after ARMED is seen. So an exit that fires no stop (the ARM never confirmed, its ticket lost, a throw after the readback) leaves
# the beat running at 0 = 0 to a PLC that may be ARMED, and the refusal the operator reads is then false: the machine looks unarmed and is being kept armed. The checks
# above (C5) fire the stop at generation 0 for the two read-back refusals; these are the other exits of Complete-HeadPlcArmFailure. Every case reads the fake PLC itself
# (its state four seconds after the refusal, its ARM count, the ARM that landed late) and not only the stop log, and the machine is left unarmed (the refused arm armed nothing).
$script:c6Hook = $null
function Invoke-ExitCase([string]$kind, [long]$gen0, [long]$armGen0 = 0) {
    New-ArmWorld
    $script:headLink.stopGen = [long]$gen0
    # Regression review fix (rank 5): the fresh link state has armGen -1, which withdraws the beat of a process that has never armed whatever the stop does. These cases are about the
    # stop, so their world is one in which an earlier ARM of this process had completed at generation 0 (what the fresh state used to hold): the beat runs while stopGen equals armGen,
    # and a PLC that is left ARMED is then kept armed only by a stop that did not move the generation. $armGen0 -1 is the fresh state (the case 'exit_lost_runs_fresh' below).
    $script:headLink.armGen = [long]$armGen0
    $script:stopHook = $null
    $throwReadback = $false
    if ($kind -ceq 'late') { Set-HeadPlcSimArmLate 1200.0 }
    if ($kind -ceq 'lost_runs') { Set-HeadPlcSimLostNext $true 'ARM'; Set-HeadPlcSimLostRuns $true }
    if ($kind -ceq 'lost_noruns') { Set-HeadPlcSimLostNext $true 'ARM' }
    # A hook that serves no stop (it answers $false) and moves one thing of the world at the moment its predicate holds.
    if ($kind -ceq 'ticket_link') { $script:stopHook = { if (Test-TicketIs 'ARM') { $script:headLink.lost = $true }; return $false } }
    if ($kind -ceq 'armed_link') { $script:stopHook = { if (Test-TicketIs 'ARM' 'DONE') { $script:headLink.lost = $true }; return $false } }
    # The CFG write is answered by its own job, not by the REQ clock: the hook slows the REQ clock the moment the CFG ticket exists, so only the ARM that follows is never answered.
    if ($kind -ceq 'ticket_timeout') { $script:stopHook = { if (Test-TicketIs 'CFG') { $script:hpsim.ackMs = 600000.0 }; return $false } }
    if ($kind -ceq 'leg_after_arm') { $script:stopHook = { if (Test-TicketIs 'ARM' 'DONE') { Set-HeadPlcSimLegUp $false }; return $false } }
    if ($kind -ceq 'readback_throws') { $throwReadback = $true }
    $before = [long]$script:headLink.stopGen
    if ($kind -ceq 'throw_before_arm') {
        $c = & { function Get-HeadPlcArmPreconditions { throw 'pre-boom' }; Invoke-ArmOnce $null }
    } elseif ($throwReadback) {
        $c = & { function Test-HeadPlcValvePolicyReadback { throw 'boom' }; Invoke-ArmOnce $null }
    } else {
        $c = Invoke-ArmOnce $null
    }
    $script:stopHook = $null
    $c.stopGenBefore = $before
    $c.stateNow = [string]$script:hpsim.state
    $c.armCountNow = [long]$script:hpsim.armCount
    # The refused arm armed nothing, so the machine is not armed and the server's tick beats only by the generation test; four seconds of the model pass.
    $script:machineState.armed = $false
    Invoke-SimTicks 80
    $c.stateLater = [string]$script:hpsim.state
    $c.armCountLater = [long]$script:hpsim.armCount
    $c.stopGenLater = [long]$script:headLink.stopGen
    $c.firesLater = @(Get-HeadPlcSimFires)
    $c.lateArmed = @(Get-HeadPlcSimSession | Where-Object { ($_.what -ceq 'arm') -and ($null -ne $_.late) }).Count
    $c.lateDropped = @(Get-HeadPlcSimSession | Where-Object { $_.what -ceq 'arm_dropped' }).Count
    return $c
}
$script:exitKinds = @('late', 'lost_runs', 'lost_noruns', 'ticket_link', 'armed_link', 'ticket_timeout', 'leg_after_arm', 'readback_throws', 'throw_before_arm')
foreach ($k in $script:exitKinds) {
    $script:caseDefs['exit_' + $k] = [scriptblock]::Create("Invoke-ExitCase '" + $k + "' 0")
}
$script:caseDefs['exit_readback_throws_g3'] = [scriptblock]::Create("Invoke-ExitCase 'readback_throws' 3")
$script:caseDefs['exit_lost_runs_fresh'] = [scriptblock]::Create("Invoke-ExitCase 'lost_runs' 0 -1")
$script:caseDefs['exit_lost_runs_g3'] = [scriptblock]::Create("Invoke-ExitCase 'lost_runs' 3")
# Regression review rank 19 (tests-03, docs/SAFETY-RESIDUALS.md, 2026-11-06, "regression review fixes: tests"): every exit above is also run at stop generation 3, where an arm generation
# that was recorded too early (3) is told apart from the 0 of the earlier ARM the world holds. At generation 0 both read 0, so a recording moved up to the ARM submit point or to the
# accepted ticket passed every `armGen -eq 0` check of (C6). 'readback_throws' has its own case above (armgen 3 is recorded there, before the throw) and 'lost_runs' is the case above.
foreach ($k in $script:exitKinds) {
    if (($k -ceq 'readback_throws') -or ($k -ceq 'lost_runs')) { continue }
    $script:caseDefs['exit_' + $k + '_g3'] = [scriptblock]::Create("Invoke-ExitCase '" + $k + "' 3")
}
# The ARM refusals that fire no stop, at stop generation 3 with an earlier ARM's generation 0 held (every ARM row of the C4 list, seven of them, and a control that arms; the ARM whose
# ticket EXPIRED in the sidecar queue has its own case below). The generation must stay 0 and the stop generation 3 through every refusal, and move to 3 only when ARMED is seen.
$script:caseDefs['arm_refusals_g3'] = {
    New-ArmWorld
    $script:headLink.stopGen = [long]3
    $script:headLink.armGen = [long]0
    $out = @{}
    foreach ($d in @($script:refusalList | Where-Object { [string]$_.op -ceq 'ARM' })) {
        Set-HeadPlcSimRefuseNext ([string]$d.why) 'ARM'
        $out[[string]$d.name] = Invoke-ArmOnce
    }
    $out['control'] = Invoke-ArmOnce
    return $out
}
$script:caseDefs['arm_expired_g3'] = {
    New-ArmWorld
    $script:headLink.stopGen = [long]3
    $script:headLink.armGen = [long]0
    $script:hpsim.expireAfterMs = 150.0
    # The ARM REQ is held in the sidecar queue and expires there, never written (the CLEAR_FAULT before it is answered as usual).
    Set-HeadPlcSimExpireNext $true 'ARM'
    $c = Invoke-ArmOnce
    $c.armCountNow = [long]$script:hpsim.armCount
    return $c
}
# The fake PLC's own state is the check: a stop that was fired leaves it STOP_LATCHED (it was latched by the stop leg), and an ARM that landed late after the stop is dropped.
function Test-ExitStopped($c, [string]$src) {
    $one = (($c.fires.Count -eq 1) -and ([string]$c.fires[0].src -ceq $src))
    return ($one -and ($c.stopGen -gt $c.stopGenBefore) -and ($c.stopGenLater -gt $c.stopGenBefore) -and ($c.stateLater -cne 'ARMED'))
}
try {
    $e = Get-Case 'exit_late'
    Check ((-not $e.ok) -and ($e.code -ceq 'head_plc_arm_unconfirmed') -and $e.r.armSent -and (Test-WhyHas $e 'does not show ARMED') -and (Test-WhyHas $e 'stop')) ('(C6) a PLC that shows ARMED only after the 1 s wait: the sequence is refused, naming the status and the stop (' + $e.why + ')')
    Check ((Test-ExitStopped $e 'arm_unconfirmed') -and ($e.armGen -eq 0)) '(C6) ... at stop generation 0 the stop leg was fired once with the reason arm_unconfirmed, the server''s generation moved, and armgen was not recorded'
    Check (($e.stateLater -ceq 'STOP_LATCHED') -and ($e.armCountLater -eq 0) -and ($e.lateArmed -eq 0) -and ($e.lateDropped -eq 1)) ('(C6) ... and the late ARM found a latched PLC and was dropped: the fake reads STOP_LATCHED four seconds on, with no ARM ever taken (' + $e.stateLater + ', ' + $e.armCountLater + ')')
    $l = Get-Case 'exit_lost_runs'
    Check ((-not $l.ok) -and ($l.code -ceq 'head_plc_arm_unconfirmed') -and $l.r.armSent -and (Test-WhyHas $l 'was lost') -and (Test-WhyHas $l 'stop') -and ($l.armCountNow -eq 1)) ('(C6) an ARM whose ticket is LOST after the PLC took it (the PLC IS armed): refused as unconfirmed (' + $l.why + ')')
    Check ((Test-ExitStopped $l 'arm_unconfirmed') -and ($l.armGen -eq 0)) '(C6) ... at stop generation 0 the stop was fired (arm_unconfirmed), and the PLC the host called unarmed is STOP_LATCHED four seconds later, not ARMED under a running beat'
    $lf = Get-Case 'exit_lost_runs_fresh'
    Check ((-not $lf.ok) -and (Test-ExitStopped $lf 'arm_unconfirmed') -and ($lf.armGen -eq -1) -and ($lf.armCountNow -eq 1)) '(C6) ... and in a process that never armed (armGen -1, the fresh state) the stop is fired all the same, the arm generation stays -1, and the PLC that took the ARM is not left ARMED (the generation test already withdrew the beat; regression review rank 5)'
    $ln = Get-Case 'exit_lost_noruns'
    Check ((-not $ln.ok) -and (Test-ExitStopped $ln 'arm_unconfirmed') -and ($ln.armCountNow -eq 0)) '(C6) an ARM whose ticket is LOST and which the PLC never took: the outcome is unknown to the host, so the stop is fired all the same'
    $tl = Get-Case 'exit_ticket_link'
    Check ((-not $tl.ok) -and ($tl.code -ceq 'head_plc_arm_unconfirmed') -and $tl.r.armSent -and (Test-WhyHas $tl 'lost while waiting for ARM') -and (Test-ExitStopped $tl 'arm_unconfirmed')) ('(C6) HL1 lost while the ARM ticket is awaited: refused as link down, and the stop was fired (' + $tl.why + ')')
    $al = Get-Case 'exit_armed_link'
    Check ((-not $al.ok) -and ($al.code -ceq 'head_plc_arm_unconfirmed') -and $al.r.armSent -and (Test-WhyHas $al 'lost while waiting for ARMED') -and (Test-ExitStopped $al 'arm_unconfirmed')) ('(C6) HL1 lost while ARMED is awaited: refused as link down, and the stop was fired (' + $al.why + ')')
    $tt = Get-Case 'exit_ticket_timeout'
    Check ((-not $tt.ok) -and ($tt.code -ceq 'head_plc_arm_unconfirmed') -and $tt.r.armSent -and (Test-WhyHas $tt 'did not finish within') -and (Test-ExitStopped $tt 'arm_unconfirmed')) ('(C6) an ARM ticket never answered within 3 s: refused as unconfirmed, and the stop was fired (' + $tt.why + ')')
    $lg = Get-Case 'exit_leg_after_arm'
    Check ((-not $lg.ok) -and ($lg.code -ceq 'head_plc_arm_unconfirmed') -and $lg.r.armSent -and ($lg.stopGen -gt $lg.stopGenBefore) -and ($lg.stopGenLater -gt $lg.stopGenBefore) -and ($lg.armGen -eq 0)) ('(C6) the stop connection (#3) down once ARMED is seen: refused, and the server''s stop generation moved past the arm generation, so the beat stops (' + $lg.why + ')')
    Check (($lg.stateLater -cne 'ARMED') -and (Test-WhyHas $lg 'stop')) '(C6) ... the PLC that was armed is not still ARMED four seconds on: with no beat its own watchdog tripped it (the stop could not leave, the beat is what was withdrawn)'
    $rt = Get-Case 'exit_readback_throws'
    Check ((-not $rt.ok) -and ($rt.code -ceq 'head_plc_arm_unconfirmed') -and $rt.r.armSent -and (Test-WhyHas $rt 'stopped on an error: boom') -and ($rt.armCountNow -eq 1)) ('(C6) the readback throws after the PLC was armed: refused, the text names the error (' + $rt.why + ')')
    Check ((Test-ExitStopped $rt 'arm_error') -and ($rt.stateLater -cne 'ARMED')) '(C6) ... at stop generation 0 the stop was fired (arm_error) and the PLC is not ARMED four seconds later'
    $r3 = Get-Case 'exit_readback_throws_g3'
    Check ((-not $r3.ok) -and ($r3.stopGenBefore -eq 3) -and (Test-ExitStopped $r3 'arm_error') -and ($r3.armGen -eq 3)) '(C6) ... the same at stop generation 3, where armgen = 3 had been recorded before the throw: the stop moves the generation past it'
    $tb = Get-Case 'exit_throw_before_arm'
    Check ((-not $tb.ok) -and ($tb.code -ceq 'head_plc_not_armed') -and (-not $tb.r.armSent) -and (Test-WhyHas $tb 'stopped on an error: pre-boom') -and ($tb.fires.Count -eq 0) -and ($tb.stopGen -eq $tb.stopGenBefore) -and ($tb.armCountNow -eq 0) -and ($tb.stateLater -cne 'STOP_LATCHED')) ('(C6) a throw BEFORE ARM was sent fires no stop and moves no generation (nothing was armed, so there is nothing to stop; the PLC is not latched by it) (' + $tb.why + ')')
    $l3 = Get-Case 'exit_lost_runs_g3'
    Check ((-not $l3.ok) -and ($l3.stopGenBefore -eq 3) -and (Test-ExitStopped $l3 'arm_unconfirmed') -and ($l3.stateLater -cne 'ARMED')) '(C6) a lost ARM ticket at stop generation 3 fires the stop as well (the beat was already withdrawn there, armgen 0 against 3; the stop is the honest answer, not the beat)'
} catch {
    'FAIL  (C6) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (C7) the arm generation is recorded only once ARMED is seen, told apart from the stop generation (regression review rank 19, tests-03) ============
try {
    foreach ($k in $script:exitKinds) {
        if ($k -ceq 'readback_throws') { continue }
        $x = $null
        if ($k -ceq 'lost_runs') { $x = Get-Case 'exit_lost_runs_g3' } else { $x = Get-Case ('exit_' + $k + '_g3') }
        Check (($x.stopGenBefore -eq 3) -and ($x.armGen -eq 0)) ('(C7) rank 19: exit ''' + $k + ''' at stop generation 3: the arm generation is still 0 (not 3), so no LEASE reads "armed at this generation" (armGen ' + $x.armGen + ', stop generation before ' + $x.stopGenBefore + ', after ' + $x.stopGen + ')')
        if ($k -cne 'throw_before_arm') {
            Check ((Test-ExitStopped $x 'arm_unconfirmed') -or (Test-ExitStopped $x 'arm_leg_down')) ('(C7) ... and it fired its stop, which moved the generation past 3 (' + $k + ')')
        }
    }
    $rg = Get-Case 'arm_refusals_g3'
    foreach ($d in @($script:refusalList | Where-Object { [string]$_.op -ceq 'ARM' })) {
        $c = $rg[[string]$d.name]
        Check ((-not $c.ok) -and ($c.code -ceq [string]$d.code) -and ($c.armGen -eq 0) -and ($c.stopGen -eq 3) -and ($c.fires.Count -eq 0) -and (-not $c.resetWin)) ('(C7) rank 19: ARM refused ' + $d.why + ' at stop generation 3: no stop was fired, the stop generation is still 3 and the arm generation still 0, not 3 (armGen ' + $c.armGen + ', stopGen ' + $c.stopGen + ')')
    }
    $ctl = $rg['control']
    Check ($ctl.ok -and ($ctl.state -ceq 'ARMED') -and ($ctl.armGen -eq 3) -and ($ctl.stopGen -eq 3)) ('(C7) rank 19 control: the ARM that is seen ARMED at stop generation 3 records armgen = stopgen = 3 (armGen ' + $ctl.armGen + ', stopGen ' + $ctl.stopGen + ', ' + $ctl.code + ')')
    $eg = Get-Case 'arm_expired_g3'
    Check ((-not $eg.ok) -and (Test-WhyHas $eg 'expired') -and ($eg.armGen -eq 0) -and ($eg.stopGen -eq 3) -and ($eg.fires.Count -eq 0) -and ($eg.armCountNow -eq 0)) ('(C7) rank 19: an ARM that EXPIRED in the sidecar queue at stop generation 3 fires no stop, was never taken by the PLC, and leaves the arm generation 0 (' + $eg.why + '; armGen ' + $eg.armGen + ')')
} catch {
    'FAIL  (C7) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (D) a stop served inside each wait ============
# The stop is served by the hook of Test-StopRequested above, at the first wait pass at which the predicate holds: the fake's stop leg is fired (the PLC latches, the
# server's real stop generation moves) and the wait answers 'stopped'. The sequence must end as stopped, with the code head_plc_not_armed and a text that names the
# stop, send nothing after it, record no armgen, and leave the Reset window closed.
$script:stopCases = @(
    @{ name = 'window'; world = 'plain'; pred = { (Get-RxCount @(Get-HeadPlcSimRx) '^LEASE .* resetwin=1 ') -ge 1 }; none = @('REQ'); wait = 'heartbeat' },
    @{ name = 'clear_fault_sent'; world = 'plain'; pred = { Test-TicketIs 'CLEAR_FAULT' }; none = @('CFG', 'ARM'); wait = 'CLEAR_FAULT' },
    @{ name = 'clear_fault_done'; world = 'plain'; pred = { Test-TicketIs 'CLEAR_FAULT' 'DONE' }; none = @('CFG', 'ARM'); wait = 'latch to clear' },
    @{ name = 'not_reset_retry'; world = 'drift'; pred = { Test-TicketIs 'CLEAR_FAULT' 'REFUSED' }; none = @('CFG', 'ARM'); wait = 're-reading STOP_EPOCH'; clr = 1 },
    @{ name = 'cfg_sent'; world = 'plain'; pred = { Test-TicketIs 'CFG' }; none = @('ARM'); wait = 'config write' },
    @{ name = 'arm_sent'; world = 'plain'; pred = { Test-TicketIs 'ARM' }; none = @(); wait = 'ARM' },
    @{ name = 'arm_done'; world = 'plain'; pred = { Test-TicketIs 'ARM' 'DONE' }; none = @(); wait = 'ARMED' },
    @{ name = 'ack_restart_sent'; world = 'restart'; pred = { Test-TicketIs 'ACKRESTART' }; none = @('CLEAR_FAULT', 'CFG', 'ARM'); wait = 'ACKRESTART' },
    @{ name = 'verdict'; world = 'lost'; pred = { @(Get-HeadPlcSimFires).Count -ge 1 }; none = @('STOPACK', 'RESOLVE', 'CLEAR_FAULT', 'CFG', 'ARM'); wait = 'verdict' },
    @{ name = 'resolve_sent'; world = 'lost'; pred = { Test-TicketIs 'RESOLVE' }; none = @('CLEAR_FAULT', 'CFG', 'ARM'); wait = 'RESOLVE' },
    @{ name = 'resolve_done'; world = 'lost'; pred = { Test-TicketIs 'RESOLVE' 'DONE' }; none = @('CLEAR_FAULT', 'CFG', 'ARM'); wait = 'after the resolve' }
)
$script:caseDefs['stop_served_flag'] = {
    # The server's stop poll says it served a stop and the stop generation did not move (a stop core that could not send STOPPED): the sequence still ends.
    New-ArmWorld
    $script:stopHook = { Test-TicketIs 'CFG' }
    $script:stopNoFire = $true
    $before = [long]$script:headLink.stopGen
    $c = Invoke-ArmOnce $null
    $script:stopNoFire = $false
    $script:stopHook = $null
    $c.stopGenBefore = $before
    return $c
}
$script:caseDefs['stop_gen_only'] = {
    # The stop is served (the generation moves) and the poll does not report it: the check of the generation after the wait is what ends the sequence.
    New-ArmWorld
    $script:stopHook = { Test-TicketIs 'CFG' }
    $script:stopReport = $false
    $before = [long]$script:headLink.stopGen
    $c = Invoke-ArmOnce $null
    $script:stopReport = $true
    $script:stopHook = $null
    $c.stopGenBefore = $before
    return $c
}
$script:stopByName = @{}
foreach ($sc in $script:stopCases) { $script:stopByName[[string]$sc.name] = $sc }
function Invoke-StopCase([string]$name) {
    $sc = $script:stopByName[$name]
    New-ArmWorld
    $call = $null
    if ($sc.world -ceq 'drift') { Set-HeadPlcSimEpochDrift 1 }
    if ($sc.world -ceq 'restart') { Set-HeadPlcSimBoot 2; Invoke-SimTicks 3; $call = @{ source = 'reset'; restart_ack = '2' } }
    if ($sc.world -ceq 'lost') { Set-HeadPlcSimLostSeq 17 'MOVE_ABS' $true; Invoke-SimTicks 3; $call = @{ source = 'reset'; stale_ack = '17' } }
    $script:stopHook = $sc.pred
    $before = [long]$script:headLink.stopGen
    $c = Invoke-ArmOnce $call
    $c.stopGenBefore = $before
    $c.hookFired = [bool]$script:stopFired
    $script:stopHook = $null
    return $c
}
foreach ($sc in $script:stopCases) { $script:caseDefs['stop_' + $sc.name] = [scriptblock]::Create("Invoke-StopCase '" + [string]$sc.name + "'") }
try {
    $sf = Get-Case 'stop_served_flag'
    Check ((-not $sf.ok) -and $sf.stopped -and (Test-WhyHas $sf 'a stop was served') -and ($sf.stopGen -eq $sf.stopGenBefore) -and ((Get-Sent $sf 'ARM') -eq 0) -and ($sf.armGen -eq -1)) ('(D) a stop that the poll reports served with the stop generation unmoved still ends the sequence, and no ARM follows (' + $sf.why + ')')
    $sg = Get-Case 'stop_gen_only'
    Check ((-not $sg.ok) -and $sg.stopped -and (Test-WhyHas $sg 'a stop was served') -and ($sg.stopGen -gt $sg.stopGenBefore) -and ((Get-Sent $sg 'ARM') -eq 0) -and ($sg.armGen -eq -1)) ('(D) a stop that moved the stop generation and was not reported by the poll still ends the sequence (the check after each wait), and no ARM follows (' + $sg.why + ')')
    foreach ($sc in $script:stopCases) {
        $c = Get-Case ('stop_' + $sc.name)
        Check ($c.hookFired -and (-not $c.ok) -and $c.stopped -and ($c.code -ceq 'head_plc_not_armed') -and (Test-WhyHas $c 'a stop was served') -and (Test-WhyHas $c ([string]$sc.wait))) ('(D) a stop served while waiting (' + $sc.name + '): the sequence ends as stopped, naming the stop and the wait (' + $c.why + ')')
        $none = $true
        foreach ($k in @($sc.none)) { if ((Get-Sent $c $k) -ne 0) { $none = $false } }
        if ($sc.ContainsKey('clr')) { if ((Get-Sent $c 'CLEAR_FAULT') -ne [int]$sc.clr) { $none = $false } }
        Check ($none -and ($c.armGen -eq -1) -and (-not $c.resetWin) -and ($c.stopGen -gt $c.stopGenBefore) -and ($c.state -cne 'ARMED')) ('(D) ... nothing later was sent (' + (@($sc.none) -join ', ') + '), armgen was not recorded, the window is closed, the stop generation moved and the PLC does not read ARMED (' + $sc.name + ')')
    }
} catch {
    'FAIL  (D) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (E) Invoke-Arm: a refused arm releases nothing, "ARMED - head" only on an ARMED status, the Reset route's answers read once ============
function Get-ArmState {
    return @{
        armed = [bool]$script:machineState.armed; gantry = [bool]$script:machineState.gantry_enabled; feederHalt = [bool]$script:feederSync.halt; stopHalt = [bool]$script:stopSync.halt
        refusal = [string]$script:armRefusal; last = [string]$script:machineState.last; gmsg = [string]$script:armGantryMsg; call = $script:headPlcArmCall
        journal = @(Get-SimJournal 'arm').Count; plc = [string]$script:hpsim.state; needReset = [bool]$script:machineState.head_needs_reset
        sent = [bool]$script:armRefusalSent
    }
}
$script:caseDefs['arm_refused'] = {
    New-ArmWorld
    Set-HeadPlcSimCfgMode 'write_failed'
    $script:armGantryMsg = 'untouched'
    $script:machineState.last = 'before'
    Invoke-Arm
    return (Get-ArmState)
}
$script:caseDefs['arm_ok'] = {
    New-ArmWorld
    $script:armGantryMsg = 'untouched'
    Invoke-Arm
    $s = Get-ArmState
    $s.stateArmed = [bool](Test-HeadPlcStateArmed)
    return $s
}
$script:caseDefs['arm_not_shown'] = {
    New-ArmWorld
    & { function Test-HeadPlcStateArmed { return $false }; Invoke-Arm }
    return (Get-ArmState)
}
$script:caseDefs['arm_throws'] = {
    New-ArmWorld
    $script:armGantryMsg = 'untouched'
    & { function Invoke-HeadPlcArm { throw 'boom' }; Invoke-Arm }
    return (Get-ArmState)
}
$script:caseDefs['arm_call_once'] = {
    New-ArmWorld
    $script:seenCalls = New-Object System.Collections.ArrayList
    $script:headPlcArmCall = @{ source = 'reset'; restart_ack = '2'; stale_ack = '17'; fault_seen = '7' }
    & {
        function Invoke-HeadPlcArm($call = $null) { [void]$script:seenCalls.Add($call); return @{ ok = $false; code = 'head_plc_unresolved_command'; why = 'stub'; stopped = $false } }
        Invoke-Arm
        $script:afterFirst = $script:headPlcArmCall
        $script:firstRefusal = [string]$script:armRefusal
        $script:armRefusal = ''
        Invoke-Arm
    }
    $s = Get-ArmState
    $s.calls = @($script:seenCalls.ToArray())
    $s.afterFirst = $script:afterFirst
    $s.firstRefusal = $script:firstRefusal
    return $s
}
# Regression review fix (new-gates-02, English half): $script:armRefusalSent says that the sequence failed AFTER ARM was written, so the routes may not say that nothing was armed.
# The real sequence in a world where the ARM ticket is lost after the PLC took it (the PLC IS armed); a stub that reports armSent and one that does not, called one after the other
# (the flag is set per call, never carried over); and the refusals before the write (the config write refused, a throw) leave it false.
$script:caseDefs['arm_sent_real'] = {
    New-ArmWorld
    $script:headLink.armGen = [long]0
    Set-HeadPlcSimLostNext $true 'ARM'
    Set-HeadPlcSimLostRuns $true
    $script:armRefusalSent = $false
    Invoke-Arm
    $s = Get-ArmState
    $s.armCountNow = [long]$script:hpsim.armCount
    return $s
}
$script:caseDefs['arm_sent_stub'] = {
    New-ArmWorld
    $out = @{}
    & {
        function Invoke-HeadPlcArm($call = $null) { return @{ ok = $false; code = 'head_plc_arm_unconfirmed'; why = 'stub sent'; stopped = $false; armSent = $true } }
        Invoke-Arm
        $out.first = Get-ArmState
        $script:armRefusal = ''
    }
    # A throw sets no flag of its own, so a flag left by the call before would be read for it.
    & {
        function Invoke-HeadPlcArm($call = $null) { throw 'boom' }
        Invoke-Arm
        $out.thrown = Get-ArmState
        $script:armRefusal = ''
    }
    & {
        function Invoke-HeadPlcArm($call = $null) { return @{ ok = $false; code = 'head_plc_not_armed'; why = 'stub unsent'; stopped = $false; armSent = $false } }
        Invoke-Arm
        $out.second = Get-ArmState
        $script:armRefusal = ''
    }
    & {
        function Invoke-HeadPlcArm($call = $null) { return @{ ok = $false; code = 'head_plc_arm_unconfirmed'; why = 'stub sent again'; stopped = $false; armSent = $true } }
        Invoke-Arm
        $out.third = Get-ArmState
    }
    return $out
}
$script:caseDefs['arm_vendor'] = {
    New-ArmWorld
    $script:headBackend = 'vendor-udp'
    $script:calledPlc = 0
    $script:machineState.armed = $false
    & { function Invoke-HeadPlcArm($call = $null) { $script:calledPlc = $script:calledPlc + 1; return @{ ok = $false; code = 'x'; why = 'x'; stopped = $false } }; Invoke-Arm }
    $s = Get-ArmState
    $s.calledPlc = $script:calledPlc
    return $s
}
$script:caseDefs['arm_other_backends'] = {
    New-ArmWorld
    $out = @{}
    foreach ($b in @('plc-t13', 'refused')) {
        $script:headBackend = $b
        $script:calledPlc = 0
        $script:armRefusal = ''
        & { function Invoke-HeadPlcArm($call = $null) { $script:calledPlc = $script:calledPlc + 1; return @{ ok = $true; code = ''; why = ''; stopped = $false } }; Invoke-Arm }
        $s = Get-ArmState
        $s.calledPlc = $script:calledPlc
        $out[$b] = $s
    }
    $script:headBackend = 'plc-sim'
    return $out
}
try {
    $x = Get-Case 'arm_refused'
    Check ($x.refusal.StartsWith('head_plc_not_armed: the config write did not return')) ('(E) a refused arm leaves $script:armRefusal as <code>: <text> (' + $x.refusal + ')')
    Check ((-not $x.armed) -and (-not $x.gantry) -and $x.feederHalt -and $x.stopHalt) '(E) ... and released nothing: armed false, the gantry not enabled, the feeders'' halt and the second stop door''s halt still set'
    Check (($x.gmsg -ceq 'untouched') -and ($x.last -ceq 'before') -and ($x.journal -eq 0)) '(E) ... the gantry half did not run (its message is untouched), the status line is untouched, and no arm was journalled'
    $k = Get-Case 'arm_ok'
    Check ($k.armed -and $k.gantry -and (-not $k.feederHalt) -and (-not $k.stopHalt) -and ($k.refusal -ceq '')) '(E) an arm that the head PLC accepts releases the halts, arms, and enables the gantry'
    Check ($k.last.StartsWith('ARMED - head, feeders and conveyor live.') -and ($k.plc -ceq 'ARMED') -and $k.stateArmed) '(E) ... and prints "ARMED - head, feeders and conveyor live" with the PLC reading ARMED in a fresh status'
    Check (($k.journal -eq 1) -and (-not $k.needReset)) '(E) ... one arm journalled, and head_needs_reset is clear'
    $n = Get-Case 'arm_not_shown'
    Check ($n.armed -and (-not $n.last.StartsWith('ARMED - head')) -and $n.last.StartsWith('Armed, but the head PLC status does not show ARMED. The head is not live.')) '(E) with a status that does not show ARMED the line is not "ARMED - head, feeders and conveyor live"'
    $t = Get-Case 'arm_throws'
    Check ($t.refusal.StartsWith('head_plc_not_armed: the head PLC arm sequence threw: boom') -and (-not $t.armed) -and $t.feederHalt -and $t.stopHalt -and ($t.gmsg -ceq 'untouched')) '(E) a throw in the arm sequence fails closed: refused, nothing released, nothing armed'
    $o = Get-Case 'arm_call_once'
    Check (($o.calls.Count -eq 2) -and ($o.calls[0] -is [hashtable]) -and ([string]$o.calls[0].source -ceq 'reset') -and ([string]$o.calls[0].restart_ack -ceq '2') -and ([string]$o.calls[0].stale_ack -ceq '17') -and ([string]$o.calls[0].fault_seen -ceq '7')) '(E) the Reset route''s answers reach the arm sequence in the first call'
    Check (($null -eq $o.afterFirst) -and ($null -eq $o.calls[1]) -and ($o.firstRefusal -ceq 'head_plc_unresolved_command: stub')) '(E) ... they are read once: the next Invoke-Arm sees none, and the refusal keeps the sequence''s own code'
    Check ((-not $x.sent) -and (-not $k.sent) -and (-not $t.sent) -and (-not $n.sent)) '(E) a refusal before ARM was written (the config write refused, a throw), an accepted arm and an arm that did not show ARMED leave armRefusalSent false'
    $sr = Get-Case 'arm_sent_real'
    Check ($sr.sent -and ($sr.armCountNow -eq 1) -and $sr.refusal.StartsWith('head_plc_arm_unconfirmed: ') -and (-not $sr.armed) -and $sr.feederHalt -and $sr.stopHalt) ('(E) the real sequence with an ARM ticket lost after the PLC took it (the PLC IS armed): armRefusalSent is true, the refusal carries head_plc_arm_unconfirmed, and nothing was released or armed on the host (' + $sr.refusal + ')')
    $ss = Get-Case 'arm_sent_stub'
    Check ($ss.first.sent -and $ss.first.refusal.StartsWith('head_plc_arm_unconfirmed: stub sent') -and (-not $ss.thrown.sent) -and $ss.thrown.refusal.StartsWith('head_plc_not_armed: the head PLC arm sequence threw: boom') -and (-not $ss.second.sent) -and $ss.second.refusal.StartsWith('head_plc_not_armed: stub unsent') -and $ss.third.sent) '(E) armRefusalSent follows the sequence''s armSent per call: it is set after a sequence that sent ARM, cleared by the call that threw and by the one that did not send, and set again by the one after'
    $v = Get-Case 'arm_vendor'
    Check (($v.calledPlc -eq 0) -and $v.armed -and $v.last.StartsWith('ARMED - head, feeders and conveyor live.') -and ($v.refusal -ceq '')) '(E) vendor-udp: the head PLC arm sequence is not called and the line is the one it always was'
    $ob = Get-Case 'arm_other_backends'
    foreach ($b in @('plc-t13', 'refused')) {
        Check (($ob[$b].calledPlc -eq 0) -and ($ob[$b].refusal -ne '') -and (-not $ob[$b].armed) -and $ob[$b].feederHalt) ('(E) backend ' + $b + ': the old refusal stands, the arm sequence is not called and nothing is released (' + $ob[$b].refusal + ')')
    }
} catch {
    'FAIL  (E) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (F) the BOOT_COUNT acknowledge path through Invoke-Arm ============
$script:caseDefs['restart_arm'] = {
    New-ArmWorld
    Set-HeadPlcSimBoot 2
    Invoke-SimTicks 3
    $out = @{}
    Invoke-Arm
    Update-HeadPlcNeedsReset
    $out.button = Get-ArmState
    $out.buttonCause = [string]$script:headPlcResetCause
    $out.buttonAckRx = Get-Sent (@{ rx = @(Get-HeadPlcSimRx) }) 'ACKRESTART'
    $script:armRefusal = ''
    $script:headPlcArmCall = @{ source = 'reset'; restart_ack = '2'; stale_ack = ''; fault_seen = '' }
    Invoke-Arm
    Update-HeadPlcNeedsReset
    $out.reset = Get-ArmState
    $out.resetCause = [string]$script:headPlcResetCause
    $out.bootAck = $script:headPlcBootAck
    # Another restart: the baseline is the acknowledged BOOT_COUNT (2), so BOOT_COUNT 3 is a new cause. The machine is disarmed first, so that the tick's
    # reaction to a restart while armed (the safe state) is not part of this case.
    $script:machineState.armed = $false
    Set-HeadPlcSimBoot 3
    Invoke-SimTicks 3
    Update-HeadPlcNeedsReset
    $out.again = Get-ArmState
    $out.againCause = [string]$script:headPlcResetCause
    return $out
}
try {
    $q = Get-Case 'restart_arm'
    Check ($q.button.refusal.StartsWith('head_plc_restart_unacknowledged:') -and (-not $q.button.armed) -and $q.button.needReset -and ($q.buttonCause -ceq 'boot_count') -and ($q.buttonAckRx -eq 0)) '(F) the ARM button after a PLC restart: refused with head_plc_restart_unacknowledged, no ACKRESTART sent, head_needs_reset (boot_count) stays set'
    Check ($q.reset.armed -and ($q.reset.refusal -ceq '') -and (-not $q.reset.needReset) -and ($q.resetCause -ceq '') -and ($q.bootAck -eq 2)) '(F) the Reset route with the BOOT_COUNT it was shown: ACKRESTART, armed, head_needs_reset cleared for the boot cause, the acknowledged BOOT_COUNT is 2'
    Check ($q.again.needReset -and ($q.againCause -ceq 'boot_count')) '(F) a second restart (BOOT_COUNT 3) is a new boot_count cause: acknowledging 2 did not clear it for good'
} catch {
    'FAIL  (F) threw: ' + $_.Exception.Message
    $fails = $fails + 1
}

# ============ (G) mutants ============
# Each mutant changes one place in one function (its text is taken from the real file and must be there exactly once), and each of its probes is a check above, re-run
# in the mutant's scope: the unchanged function must hold the probe, the mutant must break it.
$nl = "`n"
$arm12 = '            '
$arm16 = '                '

# ---- Invoke-HeadPlcArm ----
Test-MutantW 'window-never-opened' 'Invoke-HeadPlcArm' 'Set-HeadPlcResetWindow $true' 'Set-HeadPlcResetWindow $false' @(
    @{ name = 'the-arm-sequence-arms'; run = { $c = Get-Case 'ok_button'; $c.ok -and ($c.state -ceq 'ARMED') } }
)
Test-MutantW 'window-left-open' 'Invoke-HeadPlcArm' 'if ($windowOpened -and (-not $keepOpen)) { try { Set-HeadPlcResetWindow $false } catch { } }' 'if ($false) { }' @(
    @{ name = 'closed-after-an-arm'; run = { $c = Get-Case 'ok_button'; -not $c.resetWin } },
    @{ name = 'closed-after-a-refusal'; run = { $c = Get-Case 'hb_blocked'; -not $c.resetWin } }
)
Test-MutantW 'window-kept-open-for-the-button' 'Invoke-HeadPlcArm' 'if ($fromReset) { $keepOpen = $true }' '$keepOpen = $true' @(
    @{ name = 'the-button-arm-closes-the-window'; run = { $c = Get-Case 'ok_button'; -not $c.resetWin } }
)
Test-MutantW 'window-closed-after-the-reset-arm' 'Invoke-HeadPlcArm' 'if ($fromReset) { $keepOpen = $true }' '$null = 0' @(
    @{ name = 'the-reset-arm-leaves-the-window-open'; run = { $c = Get-Case 'ok_reset_window'; [bool]$c.resetWin } }
)
Test-MutantW 'step3-takes-a-status-from-before-the-window' 'Invoke-HeadPlcArm' 'if (([double]$hl.st.recvMs) -le $winAt) { return $false }' '$null = 0' @(
    @{ name = 'hb-wait-runs-its-bound'; run = { $c = Get-Case 'hb_blocked'; ($c.code -ceq 'head_plc_hb_not_reaching') -and ($c.ms -ge 2000.0) } }
)
Test-MutantW 'step3-ignores-busy' 'Invoke-HeadPlcArm' '-and ($obs.busy -eq 0))' ')' @(
    @{ name = 'busy-move-stops-the-arm'; run = { $c = Get-Case 'busy'; (-not $c.ok) -and ((Get-Sent $c 'CLEAR_FAULT') -eq 0) } }
)
Test-MutantW 'already-armed-goes-on' 'Invoke-HeadPlcArm' 'if ([string]$f4[''state''] -ceq ''ARMED'') {' 'if ($false) {' @(
    @{ name = 'no-clear-fault-on-an-armed-plc'; run = { $c = Get-Case 'already_armed_start'; (-not $c.ok) -and ((Get-Sent $c 'CLEAR_FAULT') -eq 0) } }
)
Test-MutantW 'button-clears-a-fault' 'Invoke-HeadPlcArm' 'if (-not $fromReset) { return (New-HeadPlcArmResult $false ''head_plc_not_armed'' ($faultText' 'if ($false) { return (New-HeadPlcArmResult $false ''head_plc_not_armed'' ($faultText' @(
    @{ name = 'a-call-that-is-not-the-reset-route-clears-nothing'; run = { $f = Get-Case 'fault_matrix'; (-not $f.claimed.ok) -and ((Get-Sent $f.claimed 'CLEAR_FAULT') -eq 0) } }
)
Test-MutantW 'button-acknowledges-a-restart' 'Invoke-HeadPlcArm' ('if (-not $fromReset) {' + $nl + $arm16 + 'return (New-HeadPlcArmResult $false ''head_plc_restart_unacknowledged''') ('if ($false) {' + $nl + $arm16 + 'return (New-HeadPlcArmResult $false ''head_plc_restart_unacknowledged''') @(
    @{ name = 'no-acknowledgement-from-the-button'; run = { $r = Get-Case 'restart_matrix'; (-not $r.claimed.ok) -and ((Get-Sent $r.claimed 'ACKRESTART') -eq 0) } }
)
Test-MutantW 'button-resolves-a-command' 'Invoke-HeadPlcArm' ('if (-not $fromReset) {' + $nl + $arm16 + 'return (New-HeadPlcArmResult $false ''head_plc_unresolved_command'' ($what5 + ''. Press Reset (press Disarm') ('if ($false) {' + $nl + $arm16 + 'return (New-HeadPlcArmResult $false ''head_plc_unresolved_command'' ($what5 + ''. Press Reset (press Disarm') @(
    @{ name = 'no-stop-fired-for-the-button'; run = { $u = Get-Case 'lost_matrix'; (-not $u.claimed.ok) -and ($u.firesBefore -eq 0) } }
)
Test-MutantW 'stale-ack-unchecked' 'Invoke-HeadPlcArm' 'if ([string]$ans.stale_ack -cne [string]$fi.seq) {' 'if ($false) {' @(
    @{ name = 'a-wrong-seq-fires-no-stop'; run = { $u = Get-Case 'lost_matrix'; (Test-WhyHas $u.wrong 'names seq 16, not seq 17') -and ($u.firesBefore -eq 0) } }
)
Test-MutantW 'restart-ack-unchecked' 'Invoke-HeadPlcArm' 'if ([string]$ans.restart_ack -cne [string]$fi.boot) {' 'if ($false) {' @(
    @{ name = 'a-wrong-boot-count-acknowledges-nothing'; run = { $r = Get-Case 'restart_matrix'; (Test-WhyHas $r.wrong 'BOOT_COUNT 1, not 2') -and ($r.ackBefore -eq 0) } }
)
Test-MutantW 'fault-seen-unchecked' 'Invoke-HeadPlcArm' 'if ([string]$ans.fault_seen -cne [string][long]$fi.fcode) {' 'if ($false) {' @(
    @{ name = 'an-unconfirmed-fault-is-not-cleared'; run = { $f = Get-Case 'fault_matrix'; (-not $f.none.ok) -and ($f.clrBefore -eq 0) } }
)
Test-MutantW 'restart-ack-not-recorded' 'Invoke-HeadPlcArm' 'Set-HeadPlcBootAck ([long]$fi.boot)' '$null = 0' @(
    @{ name = 'the-acknowledged-boot-count-moves'; run = { $r = Get-Case 'restart_matrix'; $r.good.ok -and ($r.good.bootAck -eq 2) -and (-not $r.needAfter) } }
)
Test-MutantW 'epoch-not-read-again-after-the-resolve' 'Invoke-HeadPlcArm' '$e = Get-HeadPlcNumField $sw.fields ''epoch''' '$null = $sw' @(
    @{ name = 'clear-fault-needs-no-retry'; run = { $u = Get-Case 'lost_matrix'; $u.good.ok -and ((Get-SentSince $u.good $u.notConsumed 'CLEAR_FAULT') -eq 1) } }
)
Test-MutantW 'verdict-not-required' 'Invoke-HeadPlcArm' 'if (($wv -ceq ''timeout'') -or ([string]$verdict.verdict -cne ''ACKNOWLEDGED'')) {' 'if ($false) {' @(
    @{ name = 'no-stopack-without-a-verdict'; run = { $v = Get-Case 'inflight_matrix'; (-not $v.noVerdict.ok) -and ((Get-Sent $v.noVerdict 'STOPACK') -eq 0) } }
)
Test-MutantW 'stopack-not-sent' 'Invoke-HeadPlcArm' '$sa = [string](Send-HeadPlcStopAck $fireSeq)' '$sa = ''sent''' @(
    @{ name = 'the-resolve-is-confirmed-by-a-stopack'; run = { $v = Get-Case 'inflight_matrix'; $v.good.ok -and ((Get-Sent $v.good 'STOPACK') -eq 1) } }
)
Test-MutantW 'clear-fault-retry-removed' 'Invoke-HeadPlcArm' 'for ($attempt = 1; $attempt -le 2; $attempt++)' 'for ($attempt = 1; $attempt -le 1; $attempt++)' @(
    @{ name = 'one-not-reset-is-retried'; run = { $c = Get-Case 'not_reset_once'; $c.ok -and ((Get-Sent $c 'CLEAR_FAULT') -eq 2) } }
)
Test-MutantW 'not-reset-twice-not-named' 'Invoke-HeadPlcArm' 'if ($attempt -ge 2) {' 'if ($false) {' @(
    @{ name = 'two-not-resets-say-so'; run = { $c = Get-Case 'not_reset_twice'; (-not $c.ok) -and (Test-WhyHas $c 'NOT_RESET twice') } }
)
Test-MutantW 'latch-wait-skipped' 'Invoke-HeadPlcArm' 'return (([string]$fr[''state''] -ceq ''IDLE'') -and ((Get-HeadPlcNumField $fr ''ack_seq'') -eq $csq))' 'return $true' @(
    @{ name = 'an-accepted-clear-fault-that-clears-nothing-stops-the-arm'; run = { $g = Get-Case 'ignored'; (-not $g.clear.ok) -and ((Get-Sent $g.clear 'CFG') -eq 0) } }
)
Test-MutantW 'cfg-failure-ignored' 'Invoke-HeadPlcArm' 'if ($null -ne $gr) {' 'if ($false) {' @(
    @{ name = 'no-arm-after-a-failed-config-write'; run = { $m = Get-Case 'cfg_modes'; ($m['write_failed'].arm -eq 0) -and ($m['silent'].arm -eq 0) } }
)
Test-MutantW 'armed-wait-skipped' 'Invoke-HeadPlcArm' 'return (([string]$fr[''state''] -ceq ''ARMED'') -and ((Get-HeadPlcNumField $fr ''ack_seq'') -eq $asq))' 'return $true' @(
    @{ name = 'an-accepted-arm-that-arms-nothing-is-refused-as-such'; run = { $g = Get-Case 'ignored'; (-not $g.arm.ok) -and (Test-WhyHas $g.arm 'does not show ARMED') } }
)
Test-MutantW 'last-armed-policy-not-recorded' 'Invoke-HeadPlcArm' '$script:headPlcLastArmedPolicy = [long]$rb.read' '$null = 0' @(
    @{ name = 'the-code-read-back-after-a-drop-arm-is-recorded'; run = { (Get-Case 'rb_drop').lastArmed -eq 1 } }
)
Test-MutantW 'armgen-not-recorded' 'Invoke-HeadPlcArm' '$hl.armGen = $gen' '$null = $gen' @(
    @{ name = 'the-plc-stays-armed-after-the-window'; run = { $c = Get-Case 'ok_button'; ($c.armGen -eq 3) -and ($c.after -ceq 'ARMED') } }
)
# Regression review rank 19: the recording moved up, to where ARM is submitted and to where its ticket is accepted. The (C6) checks at stop generation 0 passed both; the checks at 3 do not.
$armGenRefusals = { $rg = Get-Case 'arm_refusals_g3'; $all = $true; foreach ($d in @($script:refusalList | Where-Object { [string]$_.op -ceq 'ARM' })) { $c = $rg[[string]$d.name]; if (($c.armGen -ne 0) -or ($c.stopGen -ne 3)) { $all = $false } }; $all }
Test-MutantW 'armgen-recorded-at-submit' 'Invoke-HeadPlcArm' '$armSubmitted = $true' '$armSubmitted = $true; $hl.armGen = $gen' @(
    @{ name = 'a-refused-arm-leaves-armgen-at-3-apart'; run = $armGenRefusals }
    @{ name = 'an-expired-arm-leaves-armgen-at-3-apart'; run = { $e = Get-Case 'arm_expired_g3'; ($e.armGen -eq 0) -and ($e.stopGen -eq 3) } }
    @{ name = 'an-unconfirmed-arm-leaves-armgen-at-3-apart'; run = { $e = Get-Case 'exit_lost_noruns_g3'; ($e.armGen -eq 0) -and ($e.stopGenBefore -eq 3) } }
)
Test-MutantW 'armgen-recorded-at-ticket-done' 'Invoke-HeadPlcArm' '$asq = [long]$mw.ticket.seq' '$asq = [long]$mw.ticket.seq; $hl.armGen = $gen' @(
    @{ name = 'an-arm-the-status-never-shows-leaves-armgen-at-3-apart'; run = { $e = Get-Case 'exit_late_g3'; ($e.armGen -eq 0) -and ($e.stopGenBefore -eq 3) } }
    @{ name = 'an-arm-whose-readback-needs-a-link-leaves-armgen'; run = { $e = Get-Case 'exit_armed_link_g3'; ($e.armGen -eq 0) -and ($e.stopGenBefore -eq 3) } }
)
# The recording moved up to where ARMED is first seen, before the stop connection is looked at once more. The C4 and D checks of the first chain's rank 5 (the fresh value -1) already kill the two
# mutants above on this tree; this one they do not, because the exit 'leg_after_arm' at stop generation 0 reads 0 whether or not 0 was recorded. At 3 it reads 3.
Test-MutantW 'armgen-recorded-before-the-leg-check' 'Invoke-HeadPlcArm' '$legAfterArm = [bool](Get-HeadPlcStopLegUp)' '$hl.armGen = $gen; $legAfterArm = [bool](Get-HeadPlcStopLegUp)' @(
    @{ name = 'the-stop-connection-down-after-armed-leaves-armgen-at-3-apart'; run = { $e = Get-Case 'exit_leg_after_arm_g3'; ($e.armGen -eq 0) -and ($e.stopGenBefore -eq 3) } }
)
Test-MutantW 'wdog-readback-skipped' 'Invoke-HeadPlcArm' 'if ($awRead -ne [long]$cfg.wdog) {' 'if ($false) {' @(
    @{ name = 'another-window-latched-is-caught'; run = { $w = Get-Case 'rb_wdog'; (-not $w.ok) -and ($w.code -ceq 'head_plc_config_mismatch') } }
)
Test-MutantW 'policy-readback-skipped' 'Invoke-HeadPlcArm' 'if (-not $rb.ok) {' 'if ($false) {' @(
    @{ name = 'another-policy-latched-is-caught'; run = { $q = Get-Case 'rb_policy'; (-not $q.ok) -and ($q.code -ceq 'valve_policy_mismatch') } }
)
# Combined review fix (r1 item 8): the stop for a failed read-back is fired by Complete-HeadPlcArmFailure, which keeps the fire's result for the sentence, so the mutants
# take that call out of the refusal (the review test's mutants cover the helper itself).
Test-MutantW 'no-stop-on-a-wdog-mismatch' 'Invoke-HeadPlcArm' ('return (Complete-HeadPlcArmFailure (New-HeadPlcArmResult $false ''head_plc_config_mismatch'' (''ACTIVE_WDOG_MS reads '' + [string]$awRead + '' after ARM but '' + [string]$cfg.wdog + '' was sent'')) ''arm_readback'')') ('return (New-HeadPlcArmResult $false ''head_plc_config_mismatch'' (''ACTIVE_WDOG_MS reads '' + [string]$awRead + '' after ARM but '' + [string]$cfg.wdog + '' was sent''))') @(
    @{ name = 'the-stop-leg-is-fired'; run = { $w = Get-Case 'rb_wdog'; ($w.fires.Count -eq 1) -and ([string]$w.fires[0].src -ceq 'arm_readback') } }
)
Test-MutantW 'no-stop-on-a-policy-mismatch' 'Invoke-HeadPlcArm' 'return (Complete-HeadPlcArmFailure (New-HeadPlcArmResult $false ''valve_policy_mismatch'' ([string]$rb.why)) ''arm_readback'')' 'return (New-HeadPlcArmResult $false ''valve_policy_mismatch'' ([string]$rb.why))' @(
    @{ name = 'the-stop-leg-is-fired'; run = { $q = Get-Case 'rb_policy'; ($q.fires.Count -eq 1) -and ([string]$q.fires[0].src -ceq 'arm_readback') } }
)

# ---- r1-67: every exit after ARM was sent fires the stop (the other exits of Complete-HeadPlcArmFailure; the two read-back exits are mutated above) ----
Test-MutantW 'no-stop-when-armed-is-never-shown' 'Invoke-HeadPlcArm' 'return (Complete-HeadPlcArmFailure (New-HeadPlcArmResult $false ''head_plc_not_armed'' (''ARM was accepted but the status does not show ARMED ('' + $s8 + '')'')) ''arm_unconfirmed'')' 'return (New-HeadPlcArmResult $false ''head_plc_not_armed'' (''ARM was accepted but the status does not show ARMED ('' + $s8 + '')''))' @(
    @{ name = 'the-stop-is-fired-at-generation-0'; run = { $e = Get-Case 'exit_late'; Test-ExitStopped $e 'arm_unconfirmed' } },
    @{ name = 'the-late-arm-does-not-leave-the-plc-armed'; run = { $e = Get-Case 'exit_late'; ($e.stateLater -ceq 'STOP_LATCHED') -and ($e.armCountLater -eq 0) } }
)
Test-MutantW 'no-stop-when-the-link-is-lost-waiting-for-armed' 'Invoke-HeadPlcArm' 'if ($w8 -ceq ''link'') { return (Complete-HeadPlcArmFailure (New-HeadPlcArmResult $false ''head_plc_link_down'' ''the head PLC link was lost while waiting for ARMED'') ''arm_unconfirmed'') }' 'if ($w8 -ceq ''link'') { return (New-HeadPlcArmResult $false ''head_plc_link_down'' ''the head PLC link was lost while waiting for ARMED'') }' @(
    @{ name = 'the-stop-is-fired-at-generation-0'; run = { $a = Get-Case 'exit_armed_link'; Test-ExitStopped $a 'arm_unconfirmed' } },
    @{ name = 'the-plc-is-not-left-armed-under-a-running-beat'; run = { $a = Get-Case 'exit_armed_link'; $a.stateLater -cne 'ARMED' } }
)
Test-MutantW 'no-stop-for-a-timed-out-arm-ticket' 'Invoke-HeadPlcArm' 'if (([string]$mw.how -ceq ''timeout'') -or ([string]$mw.how -ceq ''link'') -or ([string]$mw.state -ceq ''LOST'')) {' 'if (([string]$mw.how -ceq ''link'') -or ([string]$mw.state -ceq ''LOST'')) {' @(
    @{ name = 'the-stop-is-fired-at-generation-0'; run = { $t = Get-Case 'exit_ticket_timeout'; Test-ExitStopped $t 'arm_unconfirmed' } }
)
Test-MutantW 'no-stop-for-a-link-lost-with-the-arm-ticket' 'Invoke-HeadPlcArm' 'if (([string]$mw.how -ceq ''timeout'') -or ([string]$mw.how -ceq ''link'') -or ([string]$mw.state -ceq ''LOST'')) {' 'if (([string]$mw.how -ceq ''timeout'') -or ([string]$mw.state -ceq ''LOST'')) {' @(
    @{ name = 'the-stop-is-fired-at-generation-0'; run = { $t = Get-Case 'exit_ticket_link'; Test-ExitStopped $t 'arm_unconfirmed' } }
)
Test-MutantW 'no-stop-for-a-lost-arm-ticket' 'Invoke-HeadPlcArm' 'if (([string]$mw.how -ceq ''timeout'') -or ([string]$mw.how -ceq ''link'') -or ([string]$mw.state -ceq ''LOST'')) {' 'if (([string]$mw.how -ceq ''timeout'') -or ([string]$mw.how -ceq ''link'')) {' @(
    @{ name = 'the-stop-is-fired-when-the-plc-took-the-arm'; run = { $l = Get-Case 'exit_lost_runs'; Test-ExitStopped $l 'arm_unconfirmed' } },
    @{ name = 'the-plc-that-took-the-arm-is-not-left-armed-under-a-running-beat'; run = { $l = Get-Case 'exit_lost_runs'; ($l.armCountNow -eq 1) -and ($l.stateLater -cne 'ARMED') } },
    @{ name = 'the-stop-is-fired-when-the-plc-never-took-it'; run = { $l = Get-Case 'exit_lost_noruns'; Test-ExitStopped $l 'arm_unconfirmed' } }
)
Test-MutantW 'no-stop-when-the-leg-goes-down-after-arm' 'Invoke-HeadPlcArm' 'return (Complete-HeadPlcArmFailure (New-HeadPlcArmResult $false ''head_plc_stop_leg_down'' ''the head PLC stop connection (#3) went down while ARM was being confirmed, so a stop could not reach the head'') ''arm_leg_down'')' 'return (New-HeadPlcArmResult $false ''head_plc_stop_leg_down'' ''the head PLC stop connection (#3) went down while ARM was being confirmed, so a stop could not reach the head'')' @(
    @{ name = 'the-generation-moves-past-the-arm-generation'; run = { $g = Get-Case 'exit_leg_after_arm'; ($g.stopGen -gt $g.stopGenBefore) -and ($g.stopGenLater -gt $g.stopGenBefore) } },
    @{ name = 'the-plc-is-not-left-armed-under-a-running-beat'; run = { $g = Get-Case 'exit_leg_after_arm'; $g.stateLater -cne 'ARMED' } }
)
Test-MutantW 'no-stop-after-an-error-past-arm' 'Invoke-HeadPlcArm' 'if ($armSubmitted) { try { $errRes = Complete-HeadPlcArmFailure $errRes ''arm_error'' } catch { } }' 'if ($false) { }' @(
    @{ name = 'the-stop-is-fired-at-generation-0'; run = { $r = Get-Case 'exit_readback_throws'; Test-ExitStopped $r 'arm_error' } },
    @{ name = 'the-plc-is-not-left-armed-under-a-running-beat'; run = { $r = Get-Case 'exit_readback_throws'; ($r.armCountNow -eq 1) -and ($r.stateLater -cne 'ARMED') } },
    @{ name = 'the-stop-is-fired-at-generation-3'; run = { $r = Get-Case 'exit_readback_throws_g3'; Test-ExitStopped $r 'arm_error' } }
)
Test-MutantW 'arm-submitted-never-recorded' 'Invoke-HeadPlcArm' '$armSubmitted = $true' '$armSubmitted = $false' @(
    @{ name = 'a-throw-after-arm-fires-the-stop'; run = { $r = Get-Case 'exit_readback_throws'; Test-ExitStopped $r 'arm_error' } }
)
Test-MutantW 'stop-fired-for-a-throw-before-arm' 'Invoke-HeadPlcArm' 'if ($armSubmitted) { try { $errRes = Complete-HeadPlcArmFailure $errRes ''arm_error'' } catch { } }' 'try { $errRes = Complete-HeadPlcArmFailure $errRes ''arm_error'' } catch { }' @(
    @{ name = 'a-throw-before-arm-fires-nothing'; run = { $t = Get-Case 'exit_throw_before_arm'; ($t.fires.Count -eq 0) -and ($t.stopGen -eq $t.stopGenBefore) } }
)

# ---- new-gates-02 (English half): the refusal records that ARM was sent, and carries its own code ----
Test-MutantW 'arm-sent-not-recorded' 'Complete-HeadPlcArmFailure' '$res.armSent = $true' '$null = 0' @(
    @{ name = 'an-exit-after-arm-says-arm-was-sent'; run = { $e = Get-Case 'exit_late'; [bool]$e.r.armSent } },
    @{ name = 'the-invoke-arm-flag-follows'; run = { $s = Get-Case 'arm_sent_real'; [bool]$s.sent } }
)
Test-MutantW 'unconfirmed-code-not-used' 'Complete-HeadPlcArmFailure' '$res.code = ''head_plc_arm_unconfirmed''' '$null = 0' @(
    @{ name = 'an-exit-after-arm-is-not-head-plc-not-armed'; run = { $e = Get-Case 'exit_late'; $e.code -ceq 'head_plc_arm_unconfirmed' } },
    @{ name = 'a-lost-link-after-arm-is-not-head-plc-link-down'; run = { $e = Get-Case 'exit_armed_link'; $e.code -ceq 'head_plc_arm_unconfirmed' } },
    @{ name = 'a-leg-down-after-arm-is-not-head-plc-stop-leg-down'; run = { $e = Get-Case 'exit_leg_after_arm'; $e.code -ceq 'head_plc_arm_unconfirmed' } }
)
Test-MutantW 'config-mismatch-code-remapped' 'Complete-HeadPlcArmFailure' '@(''head_plc_not_armed'', ''head_plc_link_down'', ''head_plc_stop_leg_down'') -ccontains' '@(''head_plc_not_armed'', ''head_plc_link_down'', ''head_plc_stop_leg_down'', ''head_plc_config_mismatch'', ''valve_policy_mismatch'') -ccontains' @(
    @{ name = 'the-readback-refusals-keep-their-own-codes'; run = { $w = Get-Case 'rb_wdog'; $q = Get-Case 'rb_policy'; ($w.code -ceq 'head_plc_config_mismatch') -and ($q.code -ceq 'valve_policy_mismatch') -and $w.r.armSent -and $q.r.armSent } }
)
Test-MutantW 'arm-sent-not-passed-to-the-routes' 'Invoke-Arm' '$script:armRefusalSent = [bool]$hpRes.armSent' '$null = 0' @(
    @{ name = 'the-flag-follows-the-sequence'; run = { $s = Get-Case 'arm_sent_real'; $s.sent } },
    @{ name = 'the-flag-follows-the-stub'; run = { $ss = Get-Case 'arm_sent_stub'; $ss.first.sent -and $ss.third.sent } }
)
Test-MutantW 'arm-sent-flag-not-cleared-per-call' 'Invoke-Arm' '        $script:armRefusalSent = $false' '        $null = 0' @(
    @{ name = 'a-call-that-threw-is-not-read-with-the-last-flag'; run = { $ss = Get-Case 'arm_sent_stub'; (-not $ss.thrown.sent) } }
)

# ---- the waits ----
Test-MutantW 'stop-generation-unchecked' 'Wait-HeadPlcArm' 'if ($served -or ([long]$hl.stopGen -ne $gen)) { return ''stopped'' }' 'if ($served) { return ''stopped'' }' @(
    @{ name = 'a-moved-generation-ends-the-wait'; run = { $c = Get-Case 'stop_gen_only'; $c.stopped -and ((Get-Sent $c 'ARM') -eq 0) } }
)
Test-MutantW 'served-flag-unchecked' 'Wait-HeadPlcArm' 'if ($served -or ([long]$hl.stopGen -ne $gen)) { return ''stopped'' }' 'if (([long]$hl.stopGen -ne $gen)) { return ''stopped'' }' @(
    @{ name = 'a-served-stop-ends-the-wait'; run = { $c = Get-Case 'stop_served_flag'; $c.stopped -and ((Get-Sent $c 'ARM') -eq 0) } }
)
Test-MutantW 'link-loss-ignored' 'Wait-HeadPlcArm' 'if ([bool]$hl.lost) { return ''link'' }' '$null = 0' @(
    @{ name = 'hl1-loss-ends-the-wait'; run = { $l = Get-Case 'lost_in_wait'; (-not $l.ok) -and (Test-WhyHas $l 'lost while waiting for the heartbeat') } }
)

# ---- the preconditions, the config and the refusal mapping ----
Test-MutantW 'stop-leg-unchecked' 'Get-HeadPlcArmPreconditions' 'if (-not (Get-HeadPlcStopLegUp)) {' 'if ($false) {' @(
    # Combined review fix (r1 item 30): the check is made again just before ARM is sent, so a mutant of step 1 alone is only caught by what step 1 keeps from being sent:
    # with the check taken out, the refusal still comes (from the second check) but the window, the CLEAR_FAULT and the CFG have already gone out.
    @{ name = 'no-arm-with-the-stop-connection-down'; run = { $p = Get-Case 'pre'; ($p.leg.code -ceq 'head_plc_stop_leg_down') -and ($p.sentBefore.window -eq 0) -and ($p.sentBefore.req -eq 0) -and ($p.sentBefore.cfg -eq 0) } }
)
Test-MutantW 'link-problem-unchecked' 'Get-HeadPlcArmPreconditions' 'if ($problem -ne '''') {' 'if ($false) {' @(
    @{ name = 'no-window-on-a-contract-mismatch'; run = { $k = Get-Case 'contract'; ($k.code -ceq 'head_plc_contract') -and ($k.windowSent -eq 0) } }
)
Test-MutantW 'window-range-unchecked' 'Get-HeadPlcArmConfig' 'if (($wdogMs -lt 200) -or ($wdogMs -gt 5000)) {' 'if ($false) {' @(
    @{ name = 'a-window-outside-200-to-5000-is-refused'; run = { $p = Get-Case 'pre'; ($p.wdogLow.code -ceq 'head_plc_window') -and ($p.wdogHigh.code -ceq 'head_plc_window') } }
)
Test-MutantW 'host-silent-not-mapped' 'Get-HeadPlcArmWhyRefusal' 'if ($why -ceq ''host_silent'') {' 'if ($why -ceq ''host_silent_x'') {' @(
    @{ name = 'host-silent-is-hb-not-reaching'; run = { $r = Get-Case 'refusals'; ($r['cf_host_silent'].code -ceq 'head_plc_hb_not_reaching') -and ($r['arm_host_silent'].code -ceq 'head_plc_hb_not_reaching') } }
)
Test-MutantW 'unresolved-refusal-forgotten' 'Set-HeadPlcLinkLine' '{ $hl.unresolvedRefused = $true }' '{ $hl.unresolvedRefused = $false }' @(
    @{ name = 'an-unnamed-unresolved-refusal-fails-closed'; run = { $w = Get-Case 'unknown_matrix'; Test-WhyHas $w.second 'no SEQ can be named' } }
)

# ---- Invoke-Arm ----
Test-MutantW 'refusal-falls-through' 'Invoke-Arm' 'if ($hpRefusal -ne '''') {' 'if ($false) {' @(
    @{ name = 'a-refused-arm-releases-nothing'; run = { $x = Get-Case 'arm_refused'; (-not $x.armed) -and $x.feederHalt -and $x.stopHalt } }
)
Test-MutantW 'throw-not-caught' 'Invoke-Arm' '} catch { $hpRefusal = ''head_plc_not_armed: the head PLC arm sequence threw: '' + $_.Exception.Message }' '} catch { }' @(
    @{ name = 'a-throw-fails-closed'; run = { $t = Get-Case 'arm_throws'; (-not $t.armed) -and $t.feederHalt } }
)
Test-MutantW 'head-live-always' 'Invoke-Arm' 'try { $headLive = [bool](Test-HeadPlcStateArmed) } catch { $headLive = $false }' '$headLive = $true' @(
    @{ name = 'armed-head-line-only-on-an-armed-status'; run = { $n = Get-Case 'arm_not_shown'; -not $n.last.StartsWith('ARMED - head') } }
)
Test-MutantW 'arm-call-kept' 'Invoke-Arm' ('$hpCall = $script:headPlcArmCall' + $nl + '        $script:headPlcArmCall = $null') '$hpCall = $script:headPlcArmCall' @(
    @{ name = 'the-reset-answers-are-read-once'; run = { $o = Get-Case 'arm_call_once'; $null -eq $o.afterFirst } }
)

# The temporary directory of the model world and the end of the run.
try { Remove-HeadPlcSim } catch { }
try { Remove-Item -LiteralPath $simDir -Recurse -Force -ErrorAction Stop } catch { }
$script:headBackend = ''
'mutants: ' + $mutKilled + ' killed of ' + $mutTotal

"failures: $fails"
if ($fails -gt 0) { exit 1 }
exit 0
