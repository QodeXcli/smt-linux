# Offline test of the stable frame identity and the reference check (P1, 2026-11-11): "saved positions stay saved".
#
# A Reset homes the gantry on its own sensors and takes a datum from them. That datum used to get a NEW random id at every Reset, so
# every position taught before it looked "taught under another datum" the moment the machine was reset, which is a warning that fires
# daily and is read by nobody. P1 gives a home-switch datum a STABLE id, a signature of what places the counter's zero, and keeps a
# second id, datum_event_id, that is new at every Set-Datum. This file pins the whole of it, against the server's REAL functions:
#
#   (1)  the signature (v=2, sixteen inputs): the exact text of a known configuration, the same text under the fa-IR culture, and the id it hashes to, pinned;
#        every one of the sixteen inputs moves the id (the stop position after homing among them, on purpose); what is NOT an input (the soft limits) does not;
#   (2)  New-DatumIdentity: a home-switch id is "sh-" and ten hex digits of the SHA-256 of the signature, the same in every call; any other
#        source is a one-off (id = event id, never stable, no signature); the event id is new at every call; a source's name is case-sensitive;
#   (3)  Set-Datum: a Reset twice is the same id and two events (memory and the datum.set journal event both carry id, event_id, stable and
#        signature); a mark or a hand-pushed corner twice is two ids; a changed homing configuration is another id; the counters are written;
#   (4)  the ONE comparison, Get-DatumFrameVerdict / Test-DatumSameFrame, against scripts/fixtures/datum_frame_cases.json (the table the page
#        is run against too, scripts/test_frame_page.mjs): every case, and what the table must cover;
#   (5)  the consumers use it: the feeder visit and the tip preview name a point taught in another frame and say why, name a legacy one
#        "unsigned" and accept it as the same frame, name nothing for the same frame, never refuse and never shift the stored point; the
#        board surface counts the touch points of another frame;
#   (6)  the status carries the identity (machineState has datum_id, datum_source, datum_event_id, datum_stable, datum_at) and the frame
#        view says which kind of frame is in force;
#   (7)  the reference check, POST /api/frame/check: a check after a Reset records dx, dy and r, the frame, the Reset, the verdict, and writes
#        only frame-checks.json and one frame.check journal event; it needs what a teach needs and a datum from the home switches; it is
#        refused, recording nothing, for a bad feeder, a disarmed machine, a gantry that is not live, no datum, a datum that is not from the
#        home switches, an untaught feeder, a feeder taught in another frame, a feeder taught at or after the datum, a counter more than
#        5 mm from the point (5 mm itself is accepted), an unread counter, an off-target move, a gantry still moving, and a frame-checks.json
#        that cannot be read (left byte for byte);
#   (8)  it is READ-ONLY: no ZMC command, no counter written, no move, feeders.json, cycle.json and nozzle-calibration.json byte for byte as
#        they were, the datum in force unchanged, no .bak made of them;
#   (9)  the statistics: one value per distinct Reset (several checks after one Reset are one), the sample standard deviation, "measured" only
#        from five distinct Resets (a hundred checks after one Reset are not), a check under another source is shown and not counted; and the
#        sentence the answer carries says NOT MEASURED until then;
#  (10)  frame-checks.json keeps its newest 200, its validators refuse a missing key, an unknown key, a wrong type and a verdict a check
#        cannot have, and a file that is there and cannot be read is refused and never replaced;
#  (11)  the routes are wired to their work (the answer is the view, with success, message and the check; a refusal carries its code), the
#        GET is on the read-only allowlist and the POST is not, and Invoke-FrameCheck's own text names no motion, no counter and no stored point;
#  (12)  everything holds under the fa-IR culture: figures are read and written with a point.
#
# WARNING None of this is a safety function, and it adds none. The verdict decides what is SHOWN as stale; the check moves nothing. The
# homing repeatability is NOT MEASURED: until five distinct Resets have been checked, "same frame" means the same corner to within a number
# nobody has measured. The standing residuals are unchanged: the E-stop is single-channel and needs a person, and it is the only stop known
# to reach all three controllers; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a
# travel limit (the soft limits live only in the server); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so
# a Z height is a belief; and the effect of 106r on a Z lift is unproven.
#
#   pwsh -NoProfile -File scripts/test_frame_identity.ps1
param([string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"))
$ErrorActionPreference = 'Stop'
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
[System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')

$fails = 0
$total = 0
function Check([bool]$ok, [string]$what) {
    $script:total++
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}

$serverPath = (Resolve-Path $Server).Path
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($serverPath, [ref]$tokens, [ref]$errs)
Check ($errs.Count -eq 0) "the server parses"
$top = @($ast.EndBlock.Statements)
$FuncAst = [System.Management.Automation.Language.FunctionDefinitionAst]
$AssignAst = [System.Management.Automation.Language.AssignmentStatementAst]
$IfAst = [System.Management.Automation.Language.IfStatementAst]
$srvBytes = [System.IO.File]::ReadAllBytes($serverPath)
Check ($srvBytes[0] -eq 0xEF -and $srvBytes[1] -eq 0xBB -and $srvBytes[2] -eq 0xBF -and ($srvBytes -notcontains 13)) "webui-server.ps1 keeps its UTF-8 BOM and LF line endings"
$selfBytes = [System.IO.File]::ReadAllBytes($PSCommandPath)
Check ($selfBytes[0] -eq 0xEF -and $selfBytes[1] -eq 0xBB -and $selfBytes[2] -eq 0xBF -and ($selfBytes -notcontains 13)) "this test file keeps its UTF-8 BOM and LF line endings"

# --- what is taken from the server: every top-level function, the state the functions read, and the routes ---------------------
$defs = (@($top | Where-Object { $_ -is $FuncAst }) | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$stateNames = 'cal', 'gantryCfg', 'homingCfg', 'headCfg', 'motionCfg', 'motionLevels', 'motionLimits', 'nozzleLetters',
    'factoryNozzleOffsetsX', 'factoryNozzleOffsetsY', 'machineState', 'cycleFeederCount', 'cycleBoardMax', 'cycleTouchPairMm', 'cycleReachMm',
    'script:boardInit', 'script:boardInitGraceMs', 'script:gantrySilentMs', 'script:streamRecorded', 'script:stateSaved', 'script:jsonAtomicBeforeSwap',
    'script:datumSignature'
$stateText = (@($top | Where-Object { $_ -is $AssignAst -and $stateNames -contains $_.Left.VariablePath.UserPath }) | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$initText = (@($top | Where-Object { $_ -is [System.Management.Automation.Language.ForStatementAst] -and $_.Extent.Text -like '*machineState.valves*' }) | ForEach-Object { $_.Extent.Text }) -join "`n"
function Get-Body([string]$path) {
    $if = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -like "`$urlPath -eq `"$path`"*" }, $true) | Select-Object -First 1
    if (-not $if) { throw "handler $path not found" }
    $b = $if.Clauses[0].Item2.Extent.Text
    return $b.Substring(1, $b.Length - 2)
}
$checksGetBody = Get-Body "/api/frame/checks"
$checkPostBody = Get-Body "/api/frame/check"
$jogBody = Get-Body "/api/jog"
$statusBody = Get-Body "/api/status"
function Get-FunctionText([string]$name) {
    $hit = @($top | Where-Object { $_ -is $FuncAst -and $_.Name -eq $name })
    if ($hit.Count -ne 1) { throw ("function " + $name + " is found " + $hit.Count + " times at the top level") }
    return [string]$hit[0].Extent.Text
}

$GantryIp = "192.168.1.116"; $HeadIp = "192.168.2.116"; $ZmcIp = "192.168.0.11"
$controllerConnected = $true; $zmcHandle = [IntPtr]1
. ([scriptblock]::Create($defs))
# Test-GantryReady is defined INSIDE the server's main loop (not at the top level): the REAL one, taken by the parser, is what the /api/jog route calls.
$tgrHit = @($ast.FindAll({ param($n) $n -is $FuncAst -and $n.Name -eq 'Test-GantryReady' }, $true))
Check ($tgrHit.Count -eq 1) "the server defines Test-GantryReady once (the jog route's own gate, used by the test as it is)"
. ([scriptblock]::Create($tgrHit[0].Extent.Text))
. ([scriptblock]::Create($stateText))
. ([scriptblock]::Create($initText))

# --- the simulated machine, the journal and the answers -------------------------------------------------------------------------
$dir = Join-Path ([System.IO.Path]::GetTempPath()) ("frameid-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $dir | Out-Null
$scriptDir = $dir
$feedersFile = Join-Path $dir "feeders.json"
$cycleFile = Join-Path $dir "cycle.json"
$calibFile = Join-Path $dir "nozzle-calibration.json"
$frameChecksFile = Join-Path $dir "frame-checks.json"
$stateFile = Join-Path $dir "machine-state.json"
$script:jlog = New-Object System.Collections.ArrayList
$script:moveCalls = New-Object System.Collections.ArrayList
$script:counterCalls = New-Object System.Collections.ArrayList
$script:zmcLog = New-Object System.Collections.ArrayList
$script:zmcReads = 0
$script:dpos0 = 0
$script:dpos1 = 0
$script:axesIdle = $true
$script:moveRefusal = $null
$script:sent = $null; $script:sentCount = 0
$script:refusal = $null; $script:refusalCount = 0
$script:syncs = 0
$script:gantryOffTarget = $null
$script:gantryTarget = $null
$script:gantryLastGoto = $null
$script:jsonAtomicBeforeSwap = $null

function Read-ZmcInteger([string]$cmd) {
    $script:zmcReads++
    if ($cmd -eq '?DPOS(0)') { return $script:dpos0 }
    if ($cmd -eq '?DPOS(1)') { return $script:dpos1 }
    return $null
}
# The ZMC's command path: every call is recorded, so a thing that sends a command shows in $script:zmcLog.
function Zmc-Exec([string]$cmd) { [void]$script:zmcLog.Add($cmd); return $null }
function Set-GantryCounters([int]$px, [int]$py) { [void]$script:counterCalls.Add(@{ px = $px; py = $py }); return $true }
function Test-AxesIdle { return ($script:axesIdle -ne $false) }
function Test-SwitchHomeAvailable { return $true }
function Get-StopRefusal { return $null }
function Get-MonoMs { return 0.0 }
function Start-GantryMoveTo([double]$x, [double]$y, [double]$capMmS = 0) {
    [void]$script:moveCalls.Add(@{ x = $x; y = $y })
    return $script:moveRefusal
}
function Sync-Hardware-State { $script:syncs++ }
function Write-Journal([string]$kind, [string]$msg = "", $data = $null, [string]$subj = "") {
    [void]$script:jlog.Add(@{ kind = $kind; msg = $msg; data = $data; subj = $subj })
}
function Send-Json($obj) { $script:sent = $obj; $script:sentCount++ }
function Send-Refusal([string]$msg, [string]$code = "", $extra = $null) { $script:refusal = @{ text = $msg; code = $code; extra = $extra }; $script:refusalCount++ }

# A route's text, run the way the server runs it: as the body of a block that answers once ('continue' leaves it).
function Invoke-Route([string]$bodyText, [hashtable]$query = @{}) {
    $script:sent = $null; $script:refusal = $null
    $request = [pscustomobject]@{ QueryString = $query }
    $null = foreach ($routeOnce in 1) { . ([scriptblock]::Create($bodyText)) }
}

function Write-TestText([string]$path, [string]$text) {
    [System.IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($false)))
}
function Read-TestBytes([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    return [System.IO.File]::ReadAllBytes($path)
}
function Same-Bytes($a, $b) {
    if ($null -eq $a -or $null -eq $b) { return ($null -eq $a -and $null -eq $b) }
    if ($a.Length -ne $b.Length) { return $false }
    for ($i = 0; $i -lt $a.Length; $i++) { if ($a[$i] -ne $b[$i]) { return $false } }
    return $true
}
function Read-Json([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    return ([System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json)
}
function Near([double]$a, [double]$b) { return [Math]::Abs($a - $b) -lt 1e-9 }
function As-Instant($v) {
    if ($v -is [datetime]) { return ([datetime]$v).ToUniversalTime() }
    return [datetime]::Parse([string]$v, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
}
function Count-Journal([string]$kind) { return @($script:jlog | Where-Object { $_.kind -eq $kind }).Count }
function Last-Journal([string]$kind) { return (@($script:jlog | Where-Object { $_.kind -eq $kind }) | Select-Object -Last 1) }

function Set-Gantry([double]$x, [double]$y) {
    $script:dpos0 = [long][Math]::Round($x * [double]$cal.pulses_per_mm_x * [double]$cal.x_sign)
    $script:dpos1 = [long][Math]::Round($y * [double]$cal.pulses_per_mm_y)
}
function Set-CalibFixture {
    $o = [ordered]@{
        version = 1; offset_frame = 'nozzle_1'
        top_link = [ordered]@{ x_mm = 10.0; y_mm = 5.0 }
        nozzles = [ordered]@{
            '1' = [ordered]@{ offset_x_mm = 0.0; offset_y_mm = 0.0; calibrated = $true; focus_z_steps = 1000 }
            '2' = [ordered]@{ offset_x_mm = 1.5; offset_y_mm = -2.0; calibrated = $true; focus_z_steps = 1030 }
        }
    }
    Write-TestText $calibFile ($o | ConvertTo-Json -Depth 6)
}
function Reset-Fixture {
    foreach ($p in @($calibFile, $feedersFile, $cycleFile, $frameChecksFile, $stateFile)) {
        foreach ($x in @($p, ($p + ".bak"))) { if (Test-Path -LiteralPath $x) { Remove-Item -LiteralPath $x -Force } }
    }
    foreach ($t in @(Get-ChildItem -LiteralPath $dir -Force -Filter ".*.tmp" -ErrorAction SilentlyContinue)) { Remove-Item -LiteralPath $t.FullName -Force }
    # H2 (2026-11-11): a position file that is gone while its versions are still in data-history is REFUSED by the readers (History -> restore is the way back),
    # no longer read as a fresh install; so a fixture that starts from nothing removes the history too.
    $histDir = Join-Path $dir "data-history"
    if (Test-Path -LiteralPath $histDir) { Remove-Item -LiteralPath $histDir -Recurse -Force }
    $script:jlog.Clear(); $script:moveCalls.Clear(); $script:counterCalls.Clear(); $script:zmcLog.Clear()
    $script:zmcReads = 0; $script:syncs = 0; $script:axesIdle = $true; $script:moveRefusal = $null
    $script:sent = $null; $script:sentCount = 0; $script:refusal = $null; $script:refusalCount = 0
    $script:gantryOffTarget = $null; $script:gantryTarget = $null; $script:gantryLastGoto = $null; $script:jsonAtomicBeforeSwap = $null
    $script:controllerConnected = $true
    $machineState.armed = $true; $machineState.gantry_enabled = $true
    $machineState.datum_set = $false; $machineState.datum_source = $null; $machineState.datum_id = $null
    $machineState.datum_event_id = $null; $machineState.datum_stable = $false; $machineState.datum_at = $null
    $script:datumSignature = $null
    Set-Gantry 300.0 50.0
    Set-CalibFixture
}
# What a Reset ends with: the home-switch datum (webui-server.ps1 calls Set-Datum $x $y "switch_home" once the gantry has homed).
function Press-Reset { Set-Datum 0.0 0.0 "switch_home" }
# A taught feeder, written the way Invoke-FeederTeach writes it (Get-FeedersFileState, Save-CycleFile), with the datum and the time chosen.
function Write-Feeder([int]$id, [double]$x, [double]$y, $datumId, $datumSource, $takenAt) {
    $st = Get-FeedersFileState
    if ($st.problem) { throw $st.problem }
    $rec = $st.data.feeders[[string]$id]
    if ($null -eq $rec) { $rec = New-FeederRecord }
    $rec.x_mm = $x; $rec.y_mm = $y; $rec.xy_source = "taught_topcam"
    $rec.datum_id = $datumId; $rec.datum_source = $datumSource; $rec.taught_at = $takenAt
    $st.data.feeders[[string]$id] = $rec
    $why = Save-CycleFile $feedersFile $st.data
    if ($why) { throw $why }
}
function Get-DatumTime { return [datetime]::Parse([string]$machineState.datum_at, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime() }
function Format-O($dt) { return ([datetime]$dt).ToUniversalTime().ToString("o", [System.Globalization.CultureInfo]::InvariantCulture) }
# A feeder taught one hour before the datum in force, under the given datum.
function Write-FeederBeforeReset([int]$id, $datumId, $datumSource) {
    Write-Feeder $id 300.0 50.0 $datumId $datumSource (Format-O ((Get-DatumTime).AddHours(-1)))
}
function Get-StoredFilesBytes { return @((Read-TestBytes $feedersFile), (Read-TestBytes $cycleFile), (Read-TestBytes $calibFile)) }
function Same-StoredFiles($a, $b) { for ($i = 0; $i -lt 3; $i++) { if (-not (Same-Bytes $a[$i] $b[$i])) { return $false } }; return $true }

# =====================================================================================================================
# (1) the signature
# =====================================================================================================================
function New-BaseCal { return @{ x_total_stroke_mm = 680.0; y_total_stroke_mm = 520.0; x_sign = -1; pulses_per_mm_x = 500; pulses_per_mm_y = 500; x_min_safe_mm = 20.0; y_max_safe_mm = 500.0 } }
function New-BaseHome { return @{ x_datum_in = 0; y1_datum_in = 1; x_home_active_level = 1; y1_home_active_level = 0; x_home_dir = 1; y_home_dir = -1; x_home_gap_mm = 2.5; y_home_gap_mm = 2.5; creep_speed = 1000; x_stop_from_home_mm = 113.33; y_stop_from_home_mm = 135.0 } }
$expectedSig = "v=2;x_sensor_in=0;y_sensor_in=1;x_sensor_level=1;y_sensor_level=0;x_home_dir=1;y_home_dir=-1;x_home_gap_mm=2.5;y_home_gap_mm=2.5;x_stroke_mm=680;y_stroke_mm=520;x_sign=-1;x_pulses_per_mm=500;y_pulses_per_mm=500;x_stop_from_home_mm=113.33;y_stop_from_home_mm=135;creep_speed=1000"
$sig = Get-HomeFrameSignature (New-BaseCal) (New-BaseHome)
Check ($sig -ceq $expectedSig) "(1) the signature of a known configuration is exactly the documented text (v=2, sixteen key=value pairs, the sensor levels among them, invariant culture), under fa-IR"
Check ((Get-HomeFrameSignature (New-BaseCal) (New-BaseHome)) -ceq $sig) "(1) the same configuration gives the same text every time"
$idBase = (New-DatumIdentity "switch_home" (New-BaseCal) (New-BaseHome)).id
Check ($idBase -ceq "sh-dd227d837e") "(1) the id of that configuration is pinned: sh-dd227d837e, worked out outside PowerShell with hashlib (a change here is a deliberate new signature version, and every stored home-switch id changes with it)"
$changes = @(
    @('x sensor input', 'home', 'x_datum_in', 2), @('y sensor input', 'home', 'y1_datum_in', 3),
    @('x sensor level (its polarity)', 'home', 'x_home_active_level', 0), @('y sensor level (its polarity)', 'home', 'y1_home_active_level', 1),
    @('x home direction', 'home', 'x_home_dir', -1), @('y home direction', 'home', 'y_home_dir', 1),
    @('x home gap', 'home', 'x_home_gap_mm', 3.5), @('y home gap', 'home', 'y_home_gap_mm', 3.5),
    @('x stroke', 'cal', 'x_total_stroke_mm', 681.0), @('y stroke', 'cal', 'y_total_stroke_mm', 521.0),
    @('x_sign', 'cal', 'x_sign', 1),
    @('x pulses per mm', 'cal', 'pulses_per_mm_x', 501), @('y pulses per mm', 'cal', 'pulses_per_mm_y', 501),
    @('x stop position after homing', 'home', 'x_stop_from_home_mm', 200.0), @('y stop position after homing', 'home', 'y_stop_from_home_mm', 10.0),
    @('creep speed', 'home', 'creep_speed', 1001)
)
foreach ($c in $changes) {
    $cl = New-BaseCal; $hm = New-BaseHome
    if ($c[1] -eq 'cal') { $cl[$c[2]] = $c[3] } else { $hm[$c[2]] = $c[3] }
    $idc = (New-DatumIdentity "switch_home" $cl $hm).id
    Check ($idc -cne $idBase -and $idc -cmatch '^sh-[0-9a-f]{10}$') ("(1) changing the " + $c[0] + " is another frame: another id")
}
Check ($changes.Count -eq 16) "(1) there are exactly sixteen inputs to the signature"
$sigPairs = @($sig -split ";")
Check ($sigPairs.Count -eq 17 -and $sigPairs[0] -ceq "v=2") "(1) the signature text is a version and sixteen key=value pairs"
foreach ($c in @(@('x soft limit', 'cal', 'x_min_safe_mm', 30.0), @('y soft limit', 'cal', 'y_max_safe_mm', 400.0))) {
    $cl = New-BaseCal; $hm = New-BaseHome
    if ($c[1] -eq 'cal') { $cl[$c[2]] = $c[3] } else { $hm[$c[2]] = $c[3] }
    Check ((New-DatumIdentity "switch_home" $cl $hm).id -ceq $idBase) ("(1) the " + $c[0] + " is NOT an input: it moves no point, so it does not move the id")
}
$hm = New-BaseHome; $hm.creep_speed = 1000.0
Check ((New-DatumIdentity "switch_home" (New-BaseCal) $hm).id -ceq $idBase) "(1) 1000 and 1000.0 are the same figure"
$hm = New-BaseHome; $hm.x_home_gap_mm = -0.0; $hm2 = New-BaseHome; $hm2.x_home_gap_mm = 0
Check ((New-DatumIdentity "switch_home" (New-BaseCal) $hm).id -ceq (New-DatumIdentity "switch_home" (New-BaseCal) $hm2).id) "(1) minus zero and zero are the same figure"
$hm = New-BaseHome; $hm.Remove('creep_speed')
Check ((Get-HomeFrameSignature (New-BaseCal) $hm) -like '*;creep_speed=null') "(1) a figure that is missing is written null, not read as zero"
$hz = New-BaseHome; $hz.creep_speed = 0
Check ((New-DatumIdentity "switch_home" (New-BaseCal) $hm).id -cne (New-DatumIdentity "switch_home" (New-BaseCal) $hz).id) "(1) a missing figure and a zero are two frames"

# =====================================================================================================================
# (2) New-DatumIdentity
# =====================================================================================================================
# Every key the signature reads is a key the SERVER's own configuration has (a misspelt key would be read as missing and written null, and the
# figure it stood for would silently leave the id). The default levels are null (a sensor not yet checked): a machine that homes has them.
$missingKeys = @()
foreach ($k in (New-BaseHome).Keys) { if (-not $homingCfg.ContainsKey($k)) { $missingKeys += ('homingCfg.' + $k) } }
foreach ($k in (New-BaseCal).Keys) { if (-not $cal.ContainsKey($k)) { $missingKeys += ('cal.' + $k) } }
Check ($missingKeys.Count -eq 0) ("(1) every figure the signature reads is a key of the server's own cal / homingCfg" + $(if ($missingKeys.Count -gt 0) { ": missing " + ($missingKeys -join ", ") } else { "" }))
$homingCfg.x_home_active_level = 1; $homingCfg.y1_home_active_level = 0
Check ((Get-HomeFrameSignature $cal $homingCfg) -notlike '*null*') "(1) the signature of this server's own configuration, with the sensors' polarity recorded, has no figure missing (null)"
$ident = New-DatumIdentity "switch_home" (New-BaseCal) (New-BaseHome)
$shaT = [System.Security.Cryptography.SHA256]::Create()
$hashT = $shaT.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($expectedSig)); $shaT.Dispose()
$hexT = (($hashT | ForEach-Object { $_.ToString("x2") }) -join "")
Check ($ident.id -ceq ("sh-" + $hexT.Substring(0, 10))) "(2) a home-switch id is sh- and the first ten hex digits of the SHA-256 of the signature text, worked out here independently"
Check ($ident.stable -eq $true -and $ident.signature -ceq $expectedSig -and $ident.event_id -cmatch '^[0-9a-f]{12}$' -and $ident.event_id -cne $ident.id) "(2) a home-switch identity is stable, carries its signature, and has a 12-hex event id of its own"
$ident2 = New-DatumIdentity "switch_home" (New-BaseCal) (New-BaseHome)
Check ($ident2.id -ceq $ident.id -and $ident2.event_id -cne $ident.event_id) "(2) two home-switch identities have the same id and two event ids"
foreach ($src in @("mark", "corner_manual", "", "something_else", "Switch_Home", "SWITCH_HOME")) {
    $a = New-DatumIdentity $src (New-BaseCal) (New-BaseHome); $b = New-DatumIdentity $src (New-BaseCal) (New-BaseHome)
    Check ($a.stable -eq $false -and $null -eq $a.signature -and $a.id -ceq $a.event_id -and $a.id -cmatch '^[0-9a-f]{12}$' -and $a.id -cne $b.id) ("(2) source '" + $src + "' is a one-off: id = event id (12 hex), never stable, no signature, new every time")
}
$jlogBefore = $script:jlog.Count; $zBefore = $script:zmcLog.Count; $cBefore = $script:counterCalls.Count
$null = New-DatumIdentity "switch_home" (New-BaseCal) (New-BaseHome)
Check ($script:jlog.Count -eq $jlogBefore -and $script:zmcLog.Count -eq $zBefore -and $script:counterCalls.Count -eq $cBefore) "(2) making an identity writes nothing, sends nothing and journals nothing"

# =====================================================================================================================
# (3) Set-Datum
# =====================================================================================================================
Reset-Fixture
Check ($machineState.ContainsKey("datum_id") -and $machineState.ContainsKey("datum_source") -and $machineState.ContainsKey("datum_event_id") -and $machineState.ContainsKey("datum_stable") -and $machineState.ContainsKey("datum_at")) "(3) the machine state has datum_id, datum_source, datum_event_id, datum_stable and datum_at"
Press-Reset
$id1 = [string]$machineState.datum_id; $ev1 = [string]$machineState.datum_event_id; $at1 = [string]$machineState.datum_at
$jr1 = Last-Journal "datum.set"
Press-Reset
$id2 = [string]$machineState.datum_id; $ev2 = [string]$machineState.datum_event_id
$jr2 = Last-Journal "datum.set"
Check ($id1 -ceq $id2 -and $id1 -cmatch '^sh-[0-9a-f]{10}$' -and $ev1 -cne $ev2 -and $machineState.datum_stable -eq $true -and $machineState.datum_source -eq "switch_home") "(3) two Resets are the same frame (one stable id) and two datum events"
Check ($id1 -ceq (New-DatumIdentity "switch_home" $cal $homingCfg).id) "(3) the id in force is the signature hash of THIS machine's own cal and homing configuration"
Check ($script:datumSignature -ceq (Get-HomeFrameSignature $cal $homingCfg) -and $script:datumSignature -like 'v=2;*') "(3) the signature of the frame in force is kept in memory"
Check ((Count-Journal "datum.set") -eq 2 -and $jr1.data.id -ceq $id1 -and $jr1.data.event_id -ceq $ev1 -and $jr1.data.stable -eq $true -and $jr1.data.signature -ceq $script:datumSignature -and $jr2.data.event_id -ceq $ev2 -and $jr1.subj -eq "gantry") "(3) each Reset is journalled as datum.set with its id, its own event id, stable and the signature"
Check ($script:counterCalls.Count -eq 2 -and $script:counterCalls[0].px -eq 0 -and $script:counterCalls[0].py -eq 0) "(3) the counters are written at the datum (the same writing as before P1)"
$stopPlan = @($script:zmcLog | Where-Object { $_ -like "STOPTASK*" }).Count
Check ($stopPlan -eq 2) "(3) every datum still stops the ZMC's tasks first"
Check ($at1 -match '^\d{4}-\d{2}-\d{2}T') "(3) the datum's time is written in the round-trip format, always the Gregorian one, under fa-IR"
Set-Datum 10.0 20.0 "mark"
$m1 = [string]$machineState.datum_id; $me1 = [string]$machineState.datum_event_id
Set-Datum 10.0 20.0 "mark"
$m2 = [string]$machineState.datum_id; $me2 = [string]$machineState.datum_event_id
Check ($m1 -cne $m2 -and $m1 -ceq $me1 -and $m2 -ceq $me2 -and $machineState.datum_stable -eq $false -and (Last-Journal "datum.set").data.stable -eq $false -and $null -eq (Last-Journal "datum.set").data.signature) "(3) two marks are two ids (id = event id, never stable, no signature in the journal event)"
Set-Datum 0.0 0.0 "corner_manual"
Check ($machineState.datum_stable -eq $false -and [string]$machineState.datum_id -ceq [string]$machineState.datum_event_id -and $null -eq $script:datumSignature) "(3) a hand-pushed corner is a one-off, and the memory of the signature is cleared with it"
Press-Reset
$idNow = [string]$machineState.datum_id
$homingCfg.x_home_gap_mm = [double]$homingCfg.x_home_gap_mm + 1.0
Press-Reset
$idChanged = [string]$machineState.datum_id
$homingCfg.x_home_gap_mm = [double]$homingCfg.x_home_gap_mm - 1.0
Press-Reset
Check ($idChanged -cne $idNow -and [string]$machineState.datum_id -ceq $idNow) "(3) a changed gap makes the next Reset another frame, and putting it back makes the old frame again"
$stopBefore = [double]$homingCfg.x_stop_from_home_mm
$homingCfg.x_stop_from_home_mm = $stopBefore + 50.0
Press-Reset
$idStopMoved = [string]$machineState.datum_id
$homingCfg.x_stop_from_home_mm = $stopBefore
Press-Reset
Check ($idStopMoved -cne $idNow -and [string]$machineState.datum_id -ceq $idNow) "(3) a changed stop position after homing is another frame (the owner's rule: it MUST make the taught points stale), and putting it back makes the old frame again"
$script:gantryOffTarget = "a move that ended off target"
Press-Reset
Check ($null -eq $script:gantryOffTarget) "(3) a datum still lifts the off-target refusal"

# =====================================================================================================================
# (4) the ONE comparison, against the shared fixture
# =====================================================================================================================
$fixturePath = Join-Path $PSScriptRoot "fixtures/datum_frame_cases.json"
$fixture = [System.IO.File]::ReadAllText($fixturePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
$cases = @($fixture.cases)
Check ($fixture.version -eq 1 -and $cases.Count -ge 34) ("(4) the fixture is read: " + $cases.Count + " cases")
$caseNames = @($cases | ForEach-Object { [string]$_.name })
Check (@($caseNames | Select-Object -Unique).Count -eq $caseNames.Count -and @($caseNames | Where-Object { $_ -like "*CONTRADICTS*" }).Count -ge 1 -and @($caseNames | Where-Object { $_ -like "*near-miss*" }).Count -ge 2) "(4) the case names are unique, and the table holds a stable id whose source contradicts it and the near-miss ids without a dash"
$badCases = @()
foreach ($c in $cases) {
    $v = Get-DatumFrameVerdict ([string]$c.rec_id) ([string]$c.rec_source) ([string]$c.now_id) ([string]$c.now_source)
    $s = Test-DatumSameFrame ([string]$c.rec_id) ([string]$c.rec_source) ([string]$c.now_id) ([string]$c.now_source)
    $ok = ($v.how -ceq [string]$c.how -and [bool]$v.same -eq [bool]$c.same -and [bool]$v.other -eq [bool]$c.other -and [bool]$v.unsigned -eq [bool]$c.unsigned -and $s -eq [bool]$c.same)
    if (-not $ok) { $badCases += ($c.name + " (got " + $v.how + ")") }
}
Check ($badCases.Count -eq 0) ("(4) every case of the shared table is answered as the table says" + $(if ($badCases.Count -gt 0) { ": " + ($badCases -join "; ") } else { "" }))
# The run check's own rule (cycle.ps1: Test-RunOtherDatum, which the run check, the coverage table, the resume and the tip preview all ask) is the
# SAME comparison: it is taken from cycle.ps1 by the parser and must say, for every case of the shared table, exactly the table's other flag. A rule
# that went back to «the ids differ» (the pre-P1 rule) agrees with the table on most cases and not on the legacy home-switch record.
$cyclePath = Join-Path (Split-Path -Parent $serverPath) "cycle.ps1"
$cTokens = $null; $cErrs = $null
$cAst = [System.Management.Automation.Language.Parser]::ParseFile($cyclePath, [ref]$cTokens, [ref]$cErrs)
Check ($cErrs.Count -eq 0) "(4) cycle.ps1 parses"
$cycleFns = @($cAst.EndBlock.Statements | Where-Object { $_ -is $FuncAst -and ($_.Name -eq 'Test-RunOtherDatum' -or $_.Name -eq 'Format-RunStaleWhy') })
Check ($cycleFns.Count -eq 2) "(4) Test-RunOtherDatum and Format-RunStaleWhy are each found once in cycle.ps1"
. ([scriptblock]::Create((($cycleFns | ForEach-Object { $_.Extent.Text }) -join "`n`n")))
$badRun = @()
foreach ($c in $cases) {
    $o = Test-RunOtherDatum ([string]$c.rec_id) ([string]$c.rec_source) ([string]$c.now_id) ([string]$c.now_source)
    if ($o -isnot [bool] -or $o -ne [bool]$c.other) { $badRun += $c.name }
}
Check ($badRun.Count -eq 0) ("(4) the run check's rule, Test-RunOtherDatum, answers every case of the shared table as the table's other flag" + $(if ($badRun.Count -gt 0) { ": " + ($badRun -join "; ") } else { "" }))
Check ((Test-RunOtherDatum 'a1b2c3d4e5f6' 'switch_home' 'sh-dd227d837e' 'switch_home') -eq $false) "(4) a legacy home-switch record (a random id) is NOT another frame for the run check: it is the same frame, called unsigned"
Check ((Test-RunOtherDatum 'sh-dd227d837e' 'switch_home' 'sh-dd227d837e' 'switch_home') -eq $false -and (Test-RunOtherDatum 'sh-dd227d837e' 'switch_home' 'sh-0000000000' 'switch_home') -eq $true) "(4) the same stable id is the same frame, a changed one is another, for the run check"
Check ((Test-RunOtherDatum '' '' 'sh-dd227d837e' 'switch_home') -eq $true -and (Test-RunOtherDatum 'a1b2c3d4e5f6' '' 'sh-dd227d837e' 'switch_home') -eq $true -and (Test-RunOtherDatum 'sh-dd227d837e' 'switch_home' '' '') -eq $false) "(4) a record with no id, and a legacy id with no source, are another frame; with no datum in force nothing is compared"
Check ((Format-RunStaleWhy @('other_source', 'other_frame_changed', 'other_source')) -ceq 'other_frame_changed,other_source') "(4) the stale reasons are listed once each in a fixed order (the text the run check's warning carries)"
$hows = @($cases | ForEach-Object { [string]$_.how } | Sort-Object -Unique)
Check ((($hows -join ",") -ceq "no_datum,other_event,other_frame_changed,other_source,same_id,same_unsigned")) ("(4) the table covers every verdict the function can give: " + ($hows -join ", "))
$whyBad = @()
foreach ($c in $cases) {
    $v = Get-DatumFrameVerdict ([string]$c.rec_id) ([string]$c.rec_source) ([string]$c.now_id) ([string]$c.now_source)
    if ($v.how -eq "same_id") { if ($v.why -ne "") { $whyBad += $c.name } }
    elseif ($v.why -eq "") { $whyBad += $c.name }
}
Check ($whyBad.Count -eq 0) "(4) every verdict except an equal id says why, in words; an equal id says nothing"
$u = Get-DatumFrameVerdict "0a1b2c3d4e5f" "switch_home" "sh-0123456789" "switch_home"
Check ($u.why -like "*stable id*" -and $u.why -like "*unsigned*") "(4) the unsigned verdict names itself in its sentence"
Check ((Test-DatumIdStable "sh-0123456789") -and -not (Test-DatumIdStable "0a1b2c3d4e5f") -and -not (Test-DatumIdStable "SH-0123456789") -and -not (Test-DatumIdStable "")) "(4) a stable id is one that starts with sh-, exactly"
# The same call under the null and the empty text.
$vn = Get-DatumFrameVerdict $null $null $null $null
Check ($vn.how -eq "no_datum" -and $vn.same -eq $false -and $vn.other -eq $false) "(4) nothing in force and nothing on the record is no_datum: neither same nor other"

# =====================================================================================================================
# (5) the consumers
# =====================================================================================================================
Reset-Fixture
Press-Reset
$nowId = [string]$machineState.datum_id
$filesBefore = Get-StoredFilesBytes
# --- the feeder visit
Write-FeederBeforeReset 5 $nowId "switch_home"
$filesBefore = Get-StoredFilesBytes
$script:moveCalls.Clear()
$r = Invoke-FeederVisit "5"
Check ($r.ok -and $r.message -notlike "*taught under*" -and $r.message -notlike "*unsigned*" -and $script:moveCalls.Count -eq 1) "(5) a visit to a feeder taught in this frame says nothing about the frame"
Check ($script:moveCalls[0].x -eq 300.0 -and $script:moveCalls[0].y -eq 50.0) "(5) the visit goes to the stored point, not a corrected one"
Write-FeederBeforeReset 5 "sh-ffffffffff" "switch_home"
$r = Invoke-FeederVisit "5"
Check ($r.ok -and $r.message -like "*taught under datum sh-ffffffffff, the current datum is $nowId*" -and $r.message -like "*homing setup changed*") "(5) a visit to a feeder taught in ANOTHER frame names both ids and says the homing setup changed, and still goes"
Write-FeederBeforeReset 5 "0a1b2c3d4e5f" "switch_home"
$r = Invoke-FeederVisit "5"
Check ($r.ok -and $r.message -like "*unsigned*" -and $r.message -notlike "*taught under datum*") "(5) a visit to a feeder taught before the ids were stable takes it as the same frame and names it unsigned"
Write-FeederBeforeReset 5 "0a1b2c3d4e5f" "mark"
$r = Invoke-FeederVisit "5"
Check ($r.ok -and $r.message -like "*taught under datum 0a1b2c3d4e5f*" -and $r.message -like "*another source (mark)*") "(5) a visit to a feeder taught under a mark names the other source, and still goes"
Check ((Same-StoredFiles (Get-StoredFilesBytes) $filesBefore) -eq $false) "(5) (control: the feeder files above really were rewritten by the fixture, so the byte check below is a real one)"
$filesBefore = Get-StoredFilesBytes
$null = Invoke-FeederVisit "5"
Check (Same-StoredFiles (Get-StoredFilesBytes) $filesBefore) "(5) a visit changes no stored file"
# --- the tip preview (a read)
Write-FeederBeforeReset 5 $nowId "switch_home"
$filesBefore = Get-StoredFilesBytes; $zr0 = $script:zmcLog.Count; $jl0 = $script:jlog.Count
$r = Invoke-TipPreview "2" "5" $null $null
Check ($r.ok -and $r.preview.datum_current -eq $true -and $r.preview.frame_verdict -eq "same_id" -and $r.message -notlike "*taught under datum*") "(5) the tip preview of a feeder taught in this frame is current, and says nothing about the frame"
Write-FeederBeforeReset 5 "sh-ffffffffff" "switch_home"
$r = Invoke-TipPreview "2" "5" $null $null
Check ($r.ok -and $r.preview.datum_current -eq $false -and $r.preview.frame_verdict -eq "other_frame_changed" -and $r.message -like "*taught under datum sh-ffffffffff*" -and $r.message -like "*homing setup changed*") "(5) the tip preview of a feeder taught in another frame is not current, says why, and still answers"
Write-FeederBeforeReset 5 "0a1b2c3d4e5f" "switch_home"
$r = Invoke-TipPreview "2" "5" $null $null
Check ($r.ok -and $r.preview.datum_current -eq $true -and $r.preview.frame_verdict -eq "same_unsigned" -and $r.message -like "*unsigned*") "(5) the tip preview of a legacy home-switch feeder is current and names it unsigned"
Check ($r.preview.point.x -eq 300.0 -and $r.preview.point.y -eq 50.0 -and $r.preview.motion -eq $false -and $r.preview.written -eq $false) "(5) the preview works from the stored point as it is, and moves and writes nothing"
$machineState.datum_set = $false; $machineState.datum_id = ""; $machineState.datum_source = $null
$r = Invoke-TipPreview "2" "5" $null $null
Check ($r.ok -and $r.preview.datum_current -eq $false -and $r.message -like "*current datum is not set*") "(5) with no datum in force the preview is not current and says the datum is not set"
Press-Reset
# --- the board surface
$cyc = New-CycleDefaults
$pt = { param($x, $y, $z, $id) [ordered]@{ x_mm = $x; y_mm = $y; depth_mm = $z; nozzle = 1; at = "t"; job = "J"; datum_id = $id; offset_measured = $true } }
$cyc.board.points = @((& $pt 0 0 10.0 "sh-aaaaaaaaaa"), (& $pt 100 0 12.0 "sh-aaaaaaaaaa"), (& $pt 0 100 11.0 "sh-bbbbbbbbbb"), (& $pt 100 100 13.0 "0a1b2c3d4e5f"))
$pl = Get-BoardPlane $cyc "sh-aaaaaaaaaa" "switch_home"
Check ($pl.used -eq 4 -and $pl.datum_mismatch -eq 2 -and (@($pl.datum_mismatch_hows) -join ",") -ceq "other_frame_changed,other_source") "(5) the board surface counts the touch points of another frame (a stable id that differs; a random id with no source) and still uses all four"
$pl2 = Get-BoardPlane $cyc "sh-aaaaaaaaaa" "switch_home"
$cyc.board.points = @((& $pt 0 0 10.0 "sh-aaaaaaaaaa"), (& $pt 100 0 12.0 "sh-aaaaaaaaaa"), (& $pt 0 100 11.0 "sh-aaaaaaaaaa"))
$pl3 = Get-BoardPlane $cyc "sh-aaaaaaaaaa" "switch_home"
Check ($pl3.datum_mismatch -eq 0 -and $pl3.problem -eq "") "(5) touch points all taught in this frame are counted as none other"
$plNone = Get-BoardPlane $cyc "" ""
Check ($plNone.datum_mismatch -eq 0) "(5) with no datum in force no touch point is counted as another frame"

# =====================================================================================================================
# (6) the status and the frame view
# =====================================================================================================================
Check ($statusBody -like "*Send-Json `$machineState*") "(6) /api/status answers the machine state itself, so it carries the datum's id, source, event id and stability"
Reset-Fixture
$view = Get-FrameChecksView
Check ($view.frame.kind -eq "none" -and $view.frame.datum_set -eq $false -and $view.count -eq 0 -and $view.exists -eq $false -and $view.shifts_nothing -eq $true -and $view.summary.measured -eq $false -and $view.summary.resets -eq 0 -and $view.problem -eq "") "(6) with no datum and no file the frame view says none, no checks, nothing measured, and that it shifts nothing"
Press-Reset
$view = Get-FrameChecksView
Check ($view.frame.kind -eq "home_switch" -and $view.frame.datum_stable -eq $true -and $view.frame.datum_id -ceq [string]$machineState.datum_id -and $view.frame.datum_event_id -ceq [string]$machineState.datum_event_id -and $view.frame.datum_source -eq "switch_home" -and $view.frame.signature -like "v=2;*") "(6) after a Reset the frame view says home_switch, with the stable id, the event id, the source and the signature"
Set-Datum 0.0 0.0 "mark"
$view = Get-FrameChecksView
Check ($view.frame.kind -eq "one_off" -and $view.frame.datum_stable -eq $false -and $null -eq $view.frame.signature) "(6) after a mark the frame view says one_off, not stable, no signature"
Check ($view.limits.max_mm -eq 5.0 -and $view.limits.keep -eq 200 -and $view.limits.list -eq 20 -and $view.limits.measured_min_resets -eq 5) "(6) the limits are the documented ones: 5 mm, keep 200, list 20, measured from 5 Resets"

# =====================================================================================================================
# (7)/(8) the reference check: success, what it writes, what it must not touch
# =====================================================================================================================
function Assert-Refused([string]$what, $res, [string]$code, $filesBefore, [int]$zmcBefore) {
    $nothing = ((-not (Test-Path -LiteralPath $frameChecksFile)) -and (Count-Journal "frame.check") -eq 0 -and (Same-StoredFiles (Get-StoredFilesBytes) $filesBefore))
    Check (-not $res.ok -and ($code -eq "" -or $res.code -ceq $code) -and $nothing -and $script:zmcLog.Count -eq $zmcBefore -and $script:moveCalls.Count -eq 0 -and $script:counterCalls.Count -eq 0) ("(7) refused, recording nothing, sending nothing: " + $what + $(if ($code -ne "") { " [" + $code + "]" } else { "" }))
}
function Clear-Logs { $script:counterCalls.Clear(); $script:zmcLog.Clear(); $script:jlog.Clear(); $script:moveCalls.Clear(); $script:zmcReads = 0 }
function Get-Fresh {
    Reset-Fixture
    Press-Reset
    Write-FeederBeforeReset 5 ([string]$machineState.datum_id) "switch_home"
    Clear-Logs
}
Get-Fresh
Set-Gantry 300.12 49.92
$filesBefore = Get-StoredFilesBytes
$stateBefore = @([string]$machineState.datum_id, [string]$machineState.datum_event_id, [string]$machineState.datum_source, [string]$machineState.datum_at, [bool]$machineState.datum_stable)
$bakBefore = @((Test-Path -LiteralPath ($feedersFile + ".bak")), (Test-Path -LiteralPath ($cycleFile + ".bak")), (Test-Path -LiteralPath ($calibFile + ".bak")))
$zExecBefore = $script:zmcLog.Count; $readsBefore = $script:zmcReads
$r = Invoke-FrameCheck "5"
Check ($r.ok -eq $true -and $r.check.feeder -eq 5 -and (Near $r.check.dx_mm 0.12) -and (Near $r.check.dy_mm (-0.08)) -and (Near $r.check.r_mm 0.144)) "(7) a check after a Reset records dx +0.12, dy -0.08 and r 0.144 mm: the counter now less the taught point"
Check ($r.check.datum_id -ceq [string]$machineState.datum_id -and $r.check.datum_event_id -ceq [string]$machineState.datum_event_id -and $r.check.datum_source -eq "switch_home" -and $r.check.datum_stable -eq $true -and $r.check.frame_verdict -eq "same_id" -and $r.check.feeder_x_mm -eq 300.0 -and $r.check.feeder_y_mm -eq 50.0) "(7) the record carries the frame, the Reset it was made after, the verdict and the taught point"
Check ($r.message -like "*dx +0.120, dy -0.080*" -and $r.message -like "*1 Reset(s) checked*" -and $r.message -like "*NOT MEASURED (it needs 5)*" -and $r.message -like "*no taught point was shifted*") "(7) the answer says the figures, one Reset checked, NOT MEASURED, and that nothing was shifted"
$fileJ = Read-Json $frameChecksFile
Check ($null -ne $fileJ -and $fileJ.version -eq 1 -and @($fileJ.checks).Count -eq 1 -and @($fileJ.checks)[0].datum_event_id -ceq [string]$machineState.datum_event_id) "(7) frame-checks.json holds the one check, version 1"
$stored = @($fileJ.checks)[0]
$expectedKeys = 'at,feeder,dx_mm,dy_mm,r_mm,feeder_x_mm,feeder_y_mm,gantry_x_mm,gantry_y_mm,taught_at,datum_id,datum_event_id,datum_source,datum_stable,datum_at,frame_verdict'
Check (($stored.PSObject.Properties.Name -join ',') -ceq $expectedKeys) "(7) the stored check has exactly these sixteen keys, in this order"
Check ($stored.feeder -eq 5 -and (Near $stored.dx_mm 0.12) -and (Near $stored.dy_mm (-0.08)) -and (Near $stored.r_mm 0.144) -and $stored.feeder_x_mm -eq 300.0 -and $stored.feeder_y_mm -eq 50.0 -and (Near $stored.gantry_x_mm 300.12) -and (Near $stored.gantry_y_mm 49.92)) "(7) the stored figures are the offset, its length, the taught point and the counter as read"
Check ($stored.datum_id -ceq [string]$machineState.datum_id -and $stored.datum_source -ceq "switch_home" -and $stored.datum_stable -eq $true -and $stored.frame_verdict -ceq "same_id") "(7) the stored frame is the one in force: its id, its source, stable, verdict same_id"
Check (([Math]::Abs(((As-Instant $stored.datum_at) - (Get-DatumTime)).TotalMilliseconds) -lt 1) -and ([Math]::Abs(((As-Instant $stored.taught_at) - (Get-DatumTime).AddHours(-1)).TotalMilliseconds) -lt 1) -and ((As-Instant $stored.at) -gt (Get-DatumTime))) "(7) the stored times are the datum's time, the feeder's taught time, and a time of the check itself after the datum"
Check ((Count-Journal "frame.check") -eq 1 -and (Count-Journal "config.changed") -eq 0 -and $script:jlog.Count -eq 1) "(7) exactly one journal event is written, a frame.check, and no config.changed"
$je = Last-Journal "frame.check"
Check ($je.subj -eq "gantry" -and $je.data.feeder -eq 5 -and (Near $je.data.dx_mm 0.12) -and $je.data.resets -eq 1 -and $je.data.measured -eq $false -and $je.data.frame_verdict -eq "same_id" -and $je.data.datum_event_id -ceq [string]$machineState.datum_event_id) "(7) the frame.check event carries the feeder, the figures, the Reset count, measured false and the verdict"
Check (Same-StoredFiles (Get-StoredFilesBytes) $filesBefore) "(8) feeders.json, cycle.json and nozzle-calibration.json are byte for byte what they were"
Check (-not ($bakBefore[0] -or $bakBefore[1] -or $bakBefore[2]) -and -not (Test-Path -LiteralPath ($feedersFile + ".bak")) -and -not (Test-Path -LiteralPath ($cycleFile + ".bak")) -and -not (Test-Path -LiteralPath ($calibFile + ".bak"))) "(8) no .bak was made of any stored point file"
Check ($script:zmcLog.Count -eq $zExecBefore -and $script:counterCalls.Count -eq 0 -and $script:moveCalls.Count -eq 0 -and $script:zmcReads -eq ($readsBefore + 2)) "(8) the check sends the ZMC nothing, writes no counter, moves nothing: it only reads the two counters"
$stateAfter = @([string]$machineState.datum_id, [string]$machineState.datum_event_id, [string]$machineState.datum_source, [string]$machineState.datum_at, [bool]$machineState.datum_stable)
Check (($stateAfter -join "|") -ceq ($stateBefore -join "|")) "(8) the datum in force is unchanged by it"
$st = Get-FeedersFileState
Check ($st.data.feeders["5"].x_mm -eq 300.0 -and $st.data.feeders["5"].y_mm -eq 50.0) "(8) the taught point is exactly where it was taught, not re-based to the counter"
$view = Get-FrameChecksView
Check ($view.count -eq 1 -and @($view.checks).Count -eq 1 -and $view.exists -eq $true -and $view.checks[0].dx_mm -eq 0.12) "(7) the view lists the check"
# A second check after the same Reset: recorded, but the same Reset.
Set-Gantry 300.1 49.9
$r = Invoke-FrameCheck "5"
$view = Get-FrameChecksView
Check ($r.ok -and $view.count -eq 2 -and $view.summary.checks -eq 2 -and $view.summary.resets -eq 1 -and $view.summary.measured -eq $false) "(9) a second check after the same Reset is recorded and still counts as one Reset"

# --- the refusals
Get-Fresh
$fb = Get-StoredFilesBytes
foreach ($bad in @("", "0", "81", "abc", "-1", "5.5")) {
    $r = Invoke-FrameCheck $bad
    Assert-Refused ("feeder '" + $bad + "'") $r "feeder_id" $fb 0
}
Get-Fresh; $fb = Get-StoredFilesBytes
$machineState.armed = $false
Assert-Refused "the machine is disarmed" (Invoke-FrameCheck "5") "" $fb 0
Get-Fresh; $fb = Get-StoredFilesBytes
$machineState.gantry_enabled = $false
Assert-Refused "the gantry drives are not enabled" (Invoke-FrameCheck "5") "" $fb 0
Get-Fresh; $fb = Get-StoredFilesBytes
$script:controllerConnected = $false; $controllerConnected = $false
Assert-Refused "the ZMC is not connected" (Invoke-FrameCheck "5") "" $fb 0
$controllerConnected = $true; $script:controllerConnected = $true
Get-Fresh; $fb = Get-StoredFilesBytes
$machineState.datum_set = $false
Assert-Refused "no datum is set" (Invoke-FrameCheck "5") "" $fb 0
Get-Fresh; $fb = Get-StoredFilesBytes
$script:axesIdle = $false
Assert-Refused "an axis is still moving" (Invoke-FrameCheck "5") "" $fb 0
$script:axesIdle = $true
Get-Fresh; $fb = Get-StoredFilesBytes
$script:gantryOffTarget = "X 10 Y 20"
Assert-Refused "the last move ended off target" (Invoke-FrameCheck "5") "" $fb 0
$script:gantryOffTarget = $null
Get-Fresh; $fb = Get-StoredFilesBytes
Set-Datum 0.0 0.0 "mark"
Clear-Logs
Assert-Refused "the datum in force is a mark, not the home switches" (Invoke-FrameCheck "5") "frame_check_not_home_switch" $fb 0
Set-Datum 0.0 0.0 "corner_manual"
Clear-Logs
$r = Invoke-FrameCheck "5"
Assert-Refused "the datum in force is a hand-pushed corner (the motion gate refuses it first, naming Reset)" $r "" $fb 0
Check ($r.text -like "*Press Reset*") "(7) the refusal for a hand-pushed corner says to press Reset"
Get-Fresh; $fb = Get-StoredFilesBytes
Assert-Refused "the feeder has never been taught" (Invoke-FrameCheck "6") "feeder_not_taught" $fb 0
# H1 (2026-11-12): ONE rule for «taught» (Test-FeederTaught: x_mm AND y_mm both finite numbers). The check already refused a record with no Y; it now asks the
# shared rule, and names the half that is missing. A record with ONE half is refused at use (it loads fine), and the check records nothing.
foreach ($half in @(@("y", "an X and no Y (half a position)", $true, $false), @("x", "a Y and no X (half a position)", $false, $true))) {
    Get-Fresh
    $hst = Get-FeedersFileState
    $hrec = $hst.data.feeders["5"]
    if (-not $half[2]) { $hrec.x_mm = $null }
    if (-not $half[3]) { $hrec.y_mm = $null }
    $hst.data.feeders["5"] = $hrec
    $hwhy = Save-CycleFile $feedersFile $hst.data
    Check ($hwhy -eq "") "(7) the fixture: a feeders.json with $($half[1]) is written (a half record is a valid file)"
    $fb = Get-StoredFilesBytes
    $rh = Invoke-FrameCheck "5"
    Assert-Refused ("the feeder has " + $half[1]) $rh "feeder_not_taught" $fb 0
    Check ($rh.missing -ceq $half[0] -and $rh.text -like "Cycle data refused: feeder 5 has a taught*but no taught*teach it again, then Reset, then check it*") ("(7) the refusal names the half that is missing («" + $half[0] + "») and keeps the sentence's tail: teach it again, then Reset, then check it")
}
Get-Fresh
$hst = Get-FeedersFileState
$hrec = $hst.data.feeders["5"]; $hrec.x_mm = $null; $hrec.y_mm = $null
$hst.data.feeders["5"] = $hrec; [void](Save-CycleFile $feedersFile $hst.data); $fb = Get-StoredFilesBytes
$rh = Invoke-FrameCheck "5"
Assert-Refused "the feeder has a record and no position at all" $rh "feeder_not_taught" $fb 0
Check ($rh.missing -ceq "both" -and $rh.text -eq "Cycle data refused: feeder 5 has no taught position yet - teach it first, then Reset, then check it. Nothing was written.") "(7) ... and keeps the sentence it always had, with missing «both»"
Get-Fresh
$hst = Get-FeedersFileState
$hrec = $hst.data.feeders["5"]; $hrec.xy_source = $null
$hst.data.feeders["5"] = $hrec; [void](Save-CycleFile $feedersFile $hst.data)
$rh = Invoke-FrameCheck "5"
Check ($rh.ok -eq $true) "(7) the control: a record with both numbers and NO xy_source is taught (xy_source is not part of the rule), so the check measures it"
Get-Fresh
Write-FeederBeforeReset 5 "sh-ffffffffff" "switch_home"; $fb = Get-StoredFilesBytes
$r = Invoke-FrameCheck "5"
Assert-Refused "the feeder was taught in another frame (the homing setup changed)" $r "frame_check_other_frame" $fb 0
Check ($r.text -like "*homing setup changed*" -and $r.text -like "*teach it again in this frame*") "(7) the refusal says why, and what to do"
Get-Fresh
Write-FeederBeforeReset 5 "0a1b2c3d4e5f" "mark"; $fb = Get-StoredFilesBytes
Assert-Refused "the feeder was taught under a mark" (Invoke-FrameCheck "5") "frame_check_other_frame" $fb 0
Get-Fresh
Write-Feeder 5 300.0 50.0 ([string]$machineState.datum_id) "switch_home" (Format-O ((Get-DatumTime).AddSeconds(30))); $fb = Get-StoredFilesBytes
Assert-Refused "the feeder was taught after the datum in force was taken (no Reset between)" (Invoke-FrameCheck "5") "frame_check_same_reset" $fb 0
Get-Fresh
Write-Feeder 5 300.0 50.0 ([string]$machineState.datum_id) "switch_home" ([string]$machineState.datum_at); $fb = Get-StoredFilesBytes
Assert-Refused "the feeder was taught at the very instant of the datum" (Invoke-FrameCheck "5") "frame_check_same_reset" $fb 0
Get-Fresh
Write-Feeder 5 300.0 50.0 ([string]$machineState.datum_id) "switch_home" (Format-O ((Get-DatumTime).AddMilliseconds(-1))); $fb = Get-StoredFilesBytes
$r = Invoke-FrameCheck "5"
Check ($r.ok -eq $true) "(7) a feeder taught one millisecond before the datum is accepted: a Reset lies between"
Get-Fresh
Write-Feeder 5 300.0 50.0 ([string]$machineState.datum_id) "switch_home" $null; $fb = Get-StoredFilesBytes
Assert-Refused "the feeder has no taught time" (Invoke-FrameCheck "5") "frame_check_no_taught_time" $fb 0
Get-Fresh; $fb = Get-StoredFilesBytes
$machineState.datum_at = $null
Assert-Refused "the datum in force has no time" (Invoke-FrameCheck "5") "frame_check_no_datum_time" $fb 0
Get-Fresh; $fb = Get-StoredFilesBytes
$script:dpos0 = $null
Assert-Refused "the counter cannot be read" (Invoke-FrameCheck "5") "gantry_position_unread" $fb 0
Get-Fresh; $fb = Get-StoredFilesBytes
Set-Gantry 310.0 50.0
$r = Invoke-FrameCheck "5"
Assert-Refused "the counter is 10 mm from the taught point" $r "frame_check_too_far" $fb 0
Check ($r.text -like "*+10.000, 0.000*" -and $r.text -like "*not recorded*" -and $r.text -like "*nothing was shifted*") "(7) the too-far refusal states the figures, that nothing was recorded, and that nothing was shifted"
Get-Fresh; $fb = Get-StoredFilesBytes
Set-Gantry 303.0 54.0
$r = Invoke-FrameCheck "5"
Check ($r.ok -eq $true -and (Near $r.check.r_mm 5.0)) "(7) a counter exactly 5 mm from the point (3, 4) is accepted: the limit is 'more than'"
Get-Fresh; $fb = Get-StoredFilesBytes
Set-Gantry 303.0 54.002
Assert-Refused "the counter is 5.002 mm from the point" (Invoke-FrameCheck "5") "frame_check_too_far" $fb 0

# --- the counter is a COMMANDED position (no encoder behind it): a reading that is exactly where the last commanded move ended is not a centring
Get-Fresh; $fb = Get-StoredFilesBytes
Set-Gantry 300.0 50.0
$script:gantryLastGoto = @{ px = [long]$script:dpos0; py = [long]$script:dpos1 }
$r = Invoke-FrameCheck "5"
Assert-Refused "the counter reads exactly where the last commanded move ended (nobody centred the camera)" $r "frame_check_not_centred" $fb 0
Check ($r.text -like "*perfect 0.000*" -and $r.text -like "*jog*" -and $r.text -like "*centre the camera*") "(7) the not-centred refusal says what the reading is, what it would be recorded as, and what to do (centre by eye with a jog)"
Check ($null -ne $script:gantryLastGoto -and $script:gantryLastGoto.px -eq [long]$script:dpos0) "(7) a refusal does not clear the place of the last commanded move: a second press is refused again"
Assert-Refused "the same press again" (Invoke-FrameCheck "5") "frame_check_not_centred" $fb 0
# Both axes must agree for it to be that place: one pulse off on either axis is a reading someone took after moving.
$px0 = [long]$script:dpos0; $py0 = [long]$script:dpos1
$script:dpos0 = $px0 + 1
$r = Invoke-FrameCheck "5"
Check ($r.ok -eq $true) "(7) one pulse off the last commanded place in X is accepted: both axes must agree to be that place"
Remove-Item -LiteralPath $frameChecksFile -Force
$script:dpos0 = $px0; $script:dpos1 = $py0 - 1
$r = Invoke-FrameCheck "5"
Check ($r.ok -eq $true) "(7) one pulse off the last commanded place in Y is accepted too"
Remove-Item -LiteralPath $frameChecksFile -Force
# A jog since the move clears the place (the /api/jog route does exactly this), and the same counter is then accepted.
$script:dpos1 = $py0
$script:gantryLastGoto = $null
$r = Invoke-FrameCheck "5"
Check ($r.ok -eq $true -and (Near $r.check.dx_mm 0.0) -and (Near $r.check.dy_mm 0.0)) "(7) with the place cleared (a jog since the move) the same counter is accepted: an exact landing by hand is a real reading"
Remove-Item -LiteralPath $frameChecksFile -Force
# The REAL /api/jog route (run as the server runs it, with the controller stubbed): an accepted jog clears the place, a refused one does not.
Get-Fresh
Set-Gantry 300.0 50.0
$machineState.x = 300.0; $machineState.y = 50.0
$script:gantryLastGoto = @{ px = [long]$script:dpos0; py = [long]$script:dpos1 }
Clear-Logs
Invoke-Route $jogBody @{ axis = "x"; mm = "0.05" }
$jogMoves = @($script:zmcLog | Where-Object { $_ -like 'MOVE(*' })
Check ($null -eq $script:refusal -and $jogMoves.Count -eq 1 -and $null -eq $script:gantryLastGoto) "(7) a jog the route accepts (it sent one MOVE) clears the place of the last commanded move: the operator moved the gantry by hand since"
$script:gantryLastGoto = @{ px = [long]1; py = [long]2 }
Clear-Logs
Invoke-Route $jogBody @{ axis = "q"; mm = "1" }
Check ($null -ne $script:refusal -and @($script:zmcLog | Where-Object { $_ -like 'MOVE(*' }).Count -eq 0 -and $null -ne $script:gantryLastGoto -and $script:gantryLastGoto.px -eq 1) "(7) a jog the route refuses (an unknown axis, no MOVE sent) leaves the place as it was"
$script:gantryLastGoto = @{ px = [long]1; py = [long]2 }
$machineState.x = 20.0
Clear-Logs
Invoke-Route $jogBody @{ axis = "x"; mm = "-5" }
Check ($null -ne $script:refusal -and @($script:zmcLog | Where-Object { $_ -like 'MOVE(*' }).Count -eq 0 -and $null -ne $script:gantryLastGoto) "(7) a jog past a soft limit is refused, sends no MOVE, and leaves the place as it was"
# Every datum clears it: the move was before the Reset, and the gantry was homed since.
$script:gantryLastGoto = @{ px = [long]$script:dpos0; py = [long]$script:dpos1 }
Press-Reset
Check ($null -eq $script:gantryLastGoto) "(7) a Reset (any datum) clears the place of the last commanded move"
$script:gantryLastGoto = @{ px = 1; py = 2 }
Set-Datum 0.0 0.0 "mark"
Check ($null -eq $script:gantryLastGoto) "(7) a mark clears it too"
# Far from the point and exactly the commanded place: the commanded place is what is refused (the reading tells nothing about the pocket).
Get-Fresh; $fb = Get-StoredFilesBytes
Set-Gantry 310.0 50.0
$script:gantryLastGoto = @{ px = [long]$script:dpos0; py = [long]$script:dpos1 }
Assert-Refused "the counter is 10 mm out AND is the last commanded place" (Invoke-FrameCheck "5") "frame_check_not_centred" $fb 0
# An unread counter is refused before it is compared with anything.
Get-Fresh; $fb = Get-StoredFilesBytes
$script:gantryLastGoto = @{ px = 0; py = 0 }
$script:dpos0 = $null
Assert-Refused "the counter cannot be read (a place of the last move is held)" (Invoke-FrameCheck "5") "gantry_position_unread" $fb 0
Get-Fresh
Check ((Get-GantryPositionMm).ok -eq $true -and (Get-GantryPositionMm).px -eq [long]$script:dpos0 -and (Get-GantryPositionMm).py -eq [long]$script:dpos1) "(7) the position reader hands back the two counters in pulses, as read (px, py), beside the millimetres"
$script:dpos0 = $null
$gp = Get-GantryPositionMm
Check ($gp.ok -eq $false -and $gp.px -eq 0 -and $gp.py -eq 0) "(7) an unread counter hands back px, py as 0 with ok false"

# --- the two ends of the bank of eighty
foreach ($edge in @(1, 80)) {
    Get-Fresh
    Write-FeederBeforeReset $edge ([string]$machineState.datum_id) "switch_home"
    Set-Gantry 300.02 50.01
    $r = Invoke-FrameCheck ([string]$edge)
    Check ($r.ok -eq $true -and $r.check.feeder -eq $edge -and @((Read-Json $frameChecksFile).checks)[0].feeder -eq $edge -and $r.message -like ("*Reference check, feeder " + $edge + ":*")) ("(7) feeder " + $edge + " (an end of the bank of eighty) can be checked and is recorded under its number")
}

# --- a file that cannot be read is refused and never replaced
Get-Fresh
Write-TestText $frameChecksFile "{ this is not json"
$bad = Read-TestBytes $frameChecksFile; $fb = Get-StoredFilesBytes
$r = Invoke-FrameCheck "5"
Check (-not $r.ok -and $r.code -ceq "frame_checks_file" -and (Same-Bytes (Read-TestBytes $frameChecksFile) $bad) -and (Count-Journal "frame.check") -eq 0 -and (Same-StoredFiles (Get-StoredFilesBytes) $fb) -and -not (Test-Path -LiteralPath ($frameChecksFile + ".bak"))) "(10) an unreadable frame-checks.json is refused (frame_checks_file) and left byte for byte, no .bak, no journal event"
Write-TestText $frameChecksFile '{ "version": 2, "checks": [] }'
$bad = Read-TestBytes $frameChecksFile
$r = Invoke-FrameCheck "5"
Check (-not $r.ok -and $r.code -ceq "frame_checks_file" -and (Same-Bytes (Read-TestBytes $frameChecksFile) $bad)) "(10) a frame-checks.json of another version is refused and left byte for byte"
Write-TestText $frameChecksFile '{ "version": 1, "checks": [], "extra": 1 }'
$bad = Read-TestBytes $frameChecksFile
$r = Invoke-FrameCheck "5"
Check (-not $r.ok -and $r.code -ceq "frame_checks_file" -and (Same-Bytes (Read-TestBytes $frameChecksFile) $bad)) "(10) a frame-checks.json with a key this server does not know is refused and left byte for byte"
$view = Get-FrameChecksView
Check ($view.problem -ne "" -and $view.count -eq 0) "(10) the view of an unreadable file shows the problem and no checks"
Write-TestText $frameChecksFile '{ "version": 1 }'
$r = Invoke-FrameCheck "5"
Check ($r.ok -eq $true) "(10) a file with no checks list is a series with no checks: the first check is written into it"
Remove-Item -LiteralPath $frameChecksFile -Force

# =====================================================================================================================
# (9) five distinct Resets, one at a time, through the real flow
# =====================================================================================================================
Reset-Fixture
Press-Reset
Write-FeederBeforeReset 5 ([string]$machineState.datum_id) "switch_home"
$stableId = [string]$machineState.datum_id
$offs = @(@(0.10, -0.05), @(0.14, -0.02), @(0.08, -0.07), @(0.12, -0.04), @(0.16, -0.06))
$answers = @()
$sameIdEveryReset = $true
for ($i = 0; $i -lt 5; $i++) {
    Press-Reset
    if ([string]$machineState.datum_id -cne $stableId) { $sameIdEveryReset = $false }
    Set-Gantry (300.0 + $offs[$i][0]) (50.0 + $offs[$i][1])
    $answers += ,(Invoke-FrameCheck "5")
}
Check ($sameIdEveryReset) "(9) five Resets in a row land in one frame: the stable id never changes"
Check ($answers[0].ok -and $answers[0].message -like "*1 Reset(s) checked*NOT MEASURED (it needs 5)*") "(9) after the first Reset the answer says one Reset and NOT MEASURED"
Check ($answers[3].ok -and $answers[3].message -like "*4 Reset(s) checked*NOT MEASURED (it needs 5)*") "(9) after the fourth the answer still says NOT MEASURED"
Check ($answers[4].ok -and $answers[4].message -like "*5 Reset(s) checked*repeatability measured.*" -and $answers[4].message -notlike "*NOT MEASURED*") "(9) after the fifth distinct Reset the answer says measured"
$view = Get-FrameChecksView
$s = $view.summary
Check ($s.measured -eq $true -and $s.resets -eq 5 -and $s.checks -eq 5 -and $s.min_resets -eq 5) "(9) the summary: 5 checks, 5 Resets, measured"
Check ((Near $s.dx.min 0.08) -and (Near $s.dx.max 0.16) -and (Near $s.dx.mean 0.12) -and (Near $s.dx.std 0.032) -and $s.dx.n -eq 5) "(9) dx over the five Resets: min 0.08, max 0.16, mean 0.12, sample std 0.032"
Check ((Near $s.dy.min (-0.07)) -and (Near $s.dy.max (-0.02)) -and (Near $s.dy.mean (-0.048)) -and (Near $s.dy.std 0.019)) "(9) dy over the five Resets: min -0.07, max -0.02, mean -0.048, sample std 0.019"
Check ((Near $s.worst_mm 0.171)) "(9) the worst offset of any Reset is the largest of their lengths: 0.171 mm (0.16, -0.06)"
Check ($view.checks[0].datum_event_id -cne $view.checks[1].datum_event_id -and @($view.checks).Count -eq 5 -and $view.checks[0].dx_mm -eq 0.16) "(9) the list is newest first, and each check carries its own Reset's event id"
# Many checks after ONE Reset never make it measured.
Reset-Fixture
Press-Reset
Write-FeederBeforeReset 5 ([string]$machineState.datum_id) "switch_home"
for ($i = 0; $i -lt 12; $i++) { Set-Gantry (300.0 + 0.01 * $i) 50.0; $null = Invoke-FrameCheck "5" }
$s = (Get-FrameChecksView).summary
Check ($s.checks -eq 12 -and $s.resets -eq 1 -and $s.measured -eq $false -and $null -eq $s.dx.std) "(9) twelve checks after ONE Reset are one Reset: not measured, and one value has no spread"
Check ((Near $s.dx.mean 0.055) -and $s.dx.n -eq 1) "(9) the twelve are averaged into that Reset's one value (mean of 0.00 .. 0.11)"
# A legacy feeder (a random datum id from the time every Reset made a new one, source switch_home): the pages and the run check call it «the same
# frame, unsigned» and show it, but THIS check refuses it. Nothing shows that the homing setup was the same when it was taught, so a change of setup
# would sit in the figure as if it were the home switch's. The way out is the one named: teach again (a stable id), Reset, check.
Get-Fresh
Write-FeederBeforeReset 5 "0a1b2c3d4e5f" "switch_home"; $fb = Get-StoredFilesBytes
Set-Gantry 300.05 50.0
$r = Invoke-FrameCheck "5"
Assert-Refused "the feeder was taught before frames were signed (a random id, source switch_home)" $r "frame_check_unsigned" $fb 0
Check ($r.text -like "*taught before frames were signed*" -and $r.text -like "*teach it again, then Reset, then check*" -and $r.text -like "*feeder 5*") "(7) the refusal names the feeder, says why, and says what to do"
Check ($script:zmcReads -eq 0) "(7) it is refused before the counter is even read"
$v5 = Get-DatumFrameVerdict "0a1b2c3d4e5f" "switch_home" ([string]$machineState.datum_id) "switch_home"
Check ($v5.how -ceq "same_unsigned" -and $v5.same -eq $true -and $v5.unsigned -eq $true) "(7) (control: for every other consumer that same feeder is still the same frame, called unsigned, so the refusal is this check's own and not a change of the shared rule)"
# A legacy id with another source is refused too, by the frame rule before it (it is another frame, not an unsigned one).
Get-Fresh
Write-FeederBeforeReset 5 "0a1b2c3d4e5f" "mark"; $fb = Get-StoredFilesBytes
Assert-Refused "the feeder was taught under a mark with a random id" (Invoke-FrameCheck "5") "frame_check_other_frame" $fb 0
# A summary of a series is not changed by a refused check: nothing was recorded.
Check (-not (Test-Path -LiteralPath $frameChecksFile)) "(7) and nothing was written to frame-checks.json by any of those refusals"
# The real teach, then a Reset, then the check: the whole path with no test helper writing the feeder.
Reset-Fixture
Press-Reset
$t = Invoke-FeederTeach "7"
Start-Sleep -Milliseconds 40
Press-Reset
Set-Gantry 300.03 50.02
$r = Invoke-FrameCheck "7"
Check ($t.ok -eq $true -and $r.ok -eq $true -and $r.check.frame_verdict -eq "same_id" -and (Near $r.check.dx_mm 0.03) -and (Near $r.check.dy_mm 0.02)) "(7) teach, then Reset, then check: the taught point carries the stable id, the Reset keeps it, and the check measures 0.03, 0.02"
Reset-Fixture
Press-Reset
$t = Invoke-FeederTeach "7"
$r = Invoke-FrameCheck "7"
Check ($t.ok -eq $true -and -not $r.ok -and $r.code -ceq "frame_check_same_reset") "(7) teach, then check with NO Reset between: refused as the same Reset"
$rec = (Get-FeedersFileState).data.feeders["7"]
Check ([string]$rec.datum_id -ceq [string]$machineState.datum_id -and $rec.datum_source -eq "switch_home") "(7) the teach stores the stable id and the source (feeders.json carries the frame)"

# =====================================================================================================================
# (9)/(10) the statistics and the file validators, on constructed data
# =====================================================================================================================
$stats = Get-FrameCheckStats @(1, 2, 3, 4)
Check ($stats.n -eq 4 -and $stats.min -eq 1 -and $stats.max -eq 4 -and $stats.mean -eq 2.5 -and (Near $stats.std 1.291)) "(9) Get-FrameCheckStats of 1, 2, 3, 4: min 1, max 4, mean 2.5, sample std 1.291 (n - 1)"
$stats = Get-FrameCheckStats @(7)
Check ($stats.n -eq 1 -and $null -eq $stats.std -and $stats.min -eq 7) "(9) one number has no spread"
Check ($null -eq (Get-FrameCheckStats @())) "(9) no number has no statistics"
function New-FakeCheck($ev, $dx, $dy, $src = "switch_home", $verdict = "same_id") { return [pscustomobject]@{ datum_source = $src; datum_event_id = $ev; dx_mm = $dx; dy_mm = $dy; frame_verdict = $verdict } }
$sum = Get-FrameCheckSummary @((New-FakeCheck "a" 0.1 0.0), (New-FakeCheck "a" 0.3 0.0), (New-FakeCheck "b" 0.4 0.0))
Check ($sum.checks -eq 3 -and $sum.resets -eq 2 -and (Near $sum.dx.mean 0.3) -and (Near $sum.dx.std 0.141) -and $sum.measured -eq $false) "(9) per-Reset means: Reset a is 0.2 (0.1 and 0.3), Reset b is 0.4: mean 0.3, std 0.141 over two Resets"
$four = @(); foreach ($e in "a", "b", "c", "d") { for ($k = 0; $k -lt 25; $k++) { $four += (New-FakeCheck $e 0.1 0.0) } }
$sum = Get-FrameCheckSummary $four
Check ($sum.checks -eq 100 -and $sum.resets -eq 4 -and $sum.measured -eq $false) "(9) a hundred checks over four Resets are not measured"
$five = $four + @((New-FakeCheck "e" 0.1 0.0))
$sum = Get-FrameCheckSummary $five
Check ($sum.resets -eq 5 -and $sum.measured -eq $true) "(9) the fifth distinct Reset makes it measured, and no sooner"
$sum = Get-FrameCheckSummary ($four + @((New-FakeCheck "e" 0.1 0.0 "mark")))
Check ($sum.checks -eq 101 -and $sum.excluded -eq 1 -and $sum.resets -eq 4 -and $sum.measured -eq $false) "(9) a check made under another source (a hand-edited file) is listed and counted as a check and as excluded, never as a Reset"
$sum = Get-FrameCheckSummary ($four + @((New-FakeCheck "e" 0.1 0.0 "switch_home" "same_unsigned")))
Check ($sum.checks -eq 101 -and $sum.excluded -eq 1 -and $sum.resets -eq 4 -and $sum.measured -eq $false) "(9) a check against a legacy (same_unsigned) feeder is listed and counted as excluded, never as a Reset: the fifth Reset it stands for does not make it measured"
$sum = Get-FrameCheckSummary ($four + @((New-FakeCheck "e" 0.1 0.0 "switch_home" "same_unsigned"), (New-FakeCheck "e" 0.1 0.0 "switch_home" "same_id")))
Check ($sum.checks -eq 102 -and $sum.excluded -eq 1 -and $sum.resets -eq 5 -and $sum.measured -eq $true) "(9) the same Reset with one check that counts and one that does not is one Reset that counts"
$sum = Get-FrameCheckSummary ($four + @((New-FakeCheck "e" 99.0 99.0 "switch_home" "same_unsigned")))
Check ((Near $sum.dx.mean 0.1) -and (Near $sum.dy.mean 0.0) -and (Near $sum.worst_mm 0.1)) "(9) an excluded check's figures are not in the mean, the spread or the worst offset (a 99 mm offset in it changes nothing)"
$sum = Get-FrameCheckSummary @((New-FakeCheck "a" 0.1 0.0 "switch_home" "other_source"), (New-FakeCheck "b" 0.1 0.0 "switch_home" ""), (New-FakeCheck "c" 0.1 0.0 "switch_home" $null))
Check ($sum.checks -eq 3 -and $sum.excluded -eq 3 -and $sum.resets -eq 0 -and $null -eq $sum.dx) "(9) any verdict but same_id (another one, an empty one, none) is excluded"
$noVerdict = [pscustomobject]@{ datum_source = "switch_home"; datum_event_id = "z"; dx_mm = 0.1; dy_mm = 0.0 }
$sum = Get-FrameCheckSummary @($noVerdict)
Check ($sum.checks -eq 1 -and $sum.excluded -eq 1 -and $sum.resets -eq 0) "(9) a record with no verdict key at all is excluded (a file from before verdicts, or a hand-made one)"
$sum = Get-FrameCheckSummary @()
Check ($sum.checks -eq 0 -and $sum.excluded -eq 0 -and $sum.resets -eq 0 -and $sum.measured -eq $false -and $null -eq $sum.dx -and $null -eq $sum.worst_mm) "(9) no checks: nothing measured, no figures"

function New-ValidCheck([int]$i) {
    return [ordered]@{
        at = "2026-11-11T10:00:00.0000000Z"; feeder = 5; dx_mm = 0.1; dy_mm = -0.1; r_mm = 0.141; feeder_x_mm = 300.0; feeder_y_mm = 50.0
        gantry_x_mm = 300.1; gantry_y_mm = 49.9; taught_at = "2026-11-11T09:00:00.0000000Z"; datum_id = "sh-0123456789"; datum_event_id = ("ev" + $i)
        datum_source = "switch_home"; datum_stable = $true; datum_at = "2026-11-11T09:30:00.0000000Z"; frame_verdict = "same_id"
    }
}
Check ((Test-FrameCheckRecordShape (New-ValidCheck 1)) -eq "") "(10) a complete check is valid"
$mut = New-ValidCheck 1; $mut.Remove('datum_event_id')
Check ((Test-FrameCheckRecordShape $mut) -ne "") "(10) a check with no datum_event_id is refused (it could not be counted)"
$mut = New-ValidCheck 1; $mut.extra = 1
Check ((Test-FrameCheckRecordShape $mut) -ne "") "(10) a check with a key this server does not know is refused"
$mut = New-ValidCheck 1; $mut.frame_verdict = "other_source"
Check ((Test-FrameCheckRecordShape $mut) -ne "") "(10) a verdict a check cannot have (other_source) is refused"
$mut = New-ValidCheck 1; $mut.frame_verdict = "same_unsigned"
Check ((Test-FrameCheckRecordShape $mut) -eq "") "(10) same_unsigned is a verdict a check can have"
$mut = New-ValidCheck 1; $mut.datum_stable = "yes"
Check ((Test-FrameCheckRecordShape $mut) -ne "") "(10) datum_stable as text is refused"
$mut = New-ValidCheck 1; $mut.feeder = 81
Check ((Test-FrameCheckRecordShape $mut) -ne "") "(10) feeder 81 is refused"
$mut = New-ValidCheck 1; $mut.dx_mm = 2500.0
Check ((Test-FrameCheckRecordShape $mut) -ne "") "(10) an offset of 2500 mm is refused"
$mut = New-ValidCheck 1; $mut.r_mm = -1.0
Check ((Test-FrameCheckRecordShape $mut) -ne "") "(10) a negative length is refused"
$mut = New-ValidCheck 1; $mut.dx_mm = "0.1"
Check ((Test-FrameCheckRecordShape $mut) -ne "") "(10) an offset as text is refused"
Check ((Test-FrameChecksShape ([pscustomobject]@{ version = 1; checks = @(New-ValidCheck 1) })) -eq "") "(10) a series of one valid check is valid"
Check ((Test-FrameChecksShape ([pscustomobject]@{ version = 1; checks = @() })) -eq "") "(10) an empty series is valid"
Check ((Test-FrameChecksShape ([pscustomobject]@{ version = 1; checks = @($null) })) -ne "") "(10) a series holding one null is refused (not read as an empty series)"
Check ((Test-FrameChecksShape ([pscustomobject]@{ version = 1; checks = @((New-ValidCheck 1), $null) })) -ne "") "(10) a series holding a valid check and a null is refused"
$many = @(); for ($i = 1; $i -le 201; $i++) { $many += ,(New-ValidCheck $i) }
Check ((Test-FrameChecksShape ([pscustomobject]@{ version = 1; checks = $many })) -ne "") "(10) a series of 201 is refused: the file keeps 200"

# The newest 200 are kept: a check on a full file drops the oldest.
Get-Fresh
$full = @(); for ($i = 1; $i -le 200; $i++) { $full += ,(New-ValidCheck $i) }
Write-TestText $frameChecksFile ([ordered]@{ version = 1; checks = $full } | ConvertTo-Json -Depth 6)
Set-Gantry 300.02 50.0
$r = Invoke-FrameCheck "5"
$kept = Read-Json $frameChecksFile
$keptList = @($kept.checks)
Check ($r.ok -and $keptList.Count -eq 200 -and $keptList[0].datum_event_id -ceq "ev2" -and $keptList[199].datum_event_id -ceq [string]$machineState.datum_event_id) "(10) a check on a full file (200) keeps 200: the oldest (ev1) is dropped, the new one is last"
$view = Get-FrameChecksView
Check ($view.count -eq 200 -and @($view.checks).Count -eq 20 -and $view.checks[0].datum_event_id -ceq [string]$machineState.datum_event_id) "(10) the view lists the newest 20 of the 200, newest first"

# A hand-edited file that already holds a check against a legacy feeder (same_unsigned): the next real check is the series' first one that counts,
# and the answer, the journal event and the view all say so (one Reset, one excluded), not "two".
Get-Fresh
$legacyCheck = New-ValidCheck 1; $legacyCheck.frame_verdict = "same_unsigned"
Write-TestText $frameChecksFile ([ordered]@{ version = 1; checks = @($legacyCheck) } | ConvertTo-Json -Depth 6)
Set-Gantry 300.02 50.0
$r = Invoke-FrameCheck "5"
$je = Last-Journal "frame.check"
$view = Get-FrameChecksView
Check ($r.ok -and $r.message -like "*1 Reset(s) checked*" -and $je.data.resets -eq 1 -and $je.data.measured -eq $false -and $view.count -eq 2 -and $view.summary.checks -eq 2 -and $view.summary.excluded -eq 1 -and $view.summary.resets -eq 1) "(10) a check against a legacy feeder already in the file is listed and excluded: the answer, the journal event and the view count ONE Reset"

# =====================================================================================================================
# (11) the routes, the allowlist and the check's own text
# =====================================================================================================================
Get-Fresh
Set-Gantry 300.12 49.92
Invoke-Route $checksGetBody
Check ($script:sentCount -ge 1 -and $null -ne $script:sent.frame -and $script:sent.shifts_nothing -eq $true -and $null -ne $script:sent.summary -and $script:syncs -eq 0 -and $script:zmcReads -eq 0) "(11) GET /api/frame/checks answers the view and reads nothing from the machine (no sync, no ZMC read)"
Check ($script:jlog.Count -eq 0 -and -not (Test-Path -LiteralPath $frameChecksFile)) "(11) the GET journals nothing and writes nothing"
$script:syncs = 0
Invoke-Route $checkPostBody @{ feeder = "5" }
Check ($null -eq $script:refusal -and $script:sent.success -eq $true -and $script:sent.message -like "*Reference check, feeder 5*" -and $script:sent.check.feeder -eq 5 -and $script:sent.count -eq 1 -and @($script:sent.checks).Count -eq 1 -and $script:syncs -eq 1) "(11) POST /api/frame/check?feeder=5 syncs the machine once, then answers the view with success, the message and the check"
Invoke-Route $checkPostBody @{ feeder = "5" }
Check ($script:sentCount -ge 1 -and $script:sent.count -eq 2) "(11) a second POST adds a second check"
Get-Fresh
Invoke-Route $checkPostBody @{ feeder = "99" }
Check ($null -eq $script:sent -and $script:refusal.code -ceq "feeder_id" -and $script:refusal.text -like "Cycle data refused:*") "(11) a refused POST is answered by the refusal with its code, and no view"
Invoke-Route $checkPostBody @{}
Check ($null -eq $script:sent -and $script:refusal.code -ceq "feeder_id") "(11) a POST with no feeder is refused as a bad feeder"
Get-Fresh
Set-Gantry 300.0 50.0
$script:gantryLastGoto = @{ px = [long]$script:dpos0; py = [long]$script:dpos1 }
Invoke-Route $checkPostBody @{ feeder = "5" }
Check ($null -eq $script:sent -and $script:refusal.code -ceq "frame_check_not_centred" -and $script:refusal.text -like "Cycle data refused:*" -and -not (Test-Path -LiteralPath $frameChecksFile)) "(11) a POST at the last commanded place is refused over HTTP with frame_check_not_centred, no view, and nothing written"
Get-Fresh
$hst = Get-FeedersFileState
$hrec = $hst.data.feeders["5"]; $hrec.y_mm = $null
$hst.data.feeders["5"] = $hrec; [void](Save-CycleFile $feedersFile $hst.data)
Invoke-Route $checkPostBody @{ feeder = "5" }
Check ($null -eq $script:sent -and $script:refusal.code -ceq "feeder_not_taught" -and $null -ne $script:refusal.extra -and $script:refusal.extra.missing -ceq "y" -and -not (Test-Path -LiteralPath $frameChecksFile)) "(11) a POST for a feeder with half a position is refused over HTTP with feeder_not_taught and missing «y» beside it, no view, and nothing written"
Get-Fresh
Write-FeederBeforeReset 5 "0a1b2c3d4e5f" "switch_home"
Invoke-Route $checkPostBody @{ feeder = "5" }
Check ($null -eq $script:sent -and $script:refusal.code -ceq "frame_check_unsigned" -and -not (Test-Path -LiteralPath $frameChecksFile)) "(11) a POST for a legacy feeder is refused over HTTP with frame_check_unsigned, no view, and nothing written"
$serverText = [System.IO.File]::ReadAllText($serverPath, [System.Text.Encoding]::UTF8)
$ro = [regex]::Match($serverText, '\$readOnly = @\(([^)]*)\)')
Check ($ro.Success -and $ro.Groups[1].Value -like '*"/api/frame/checks"*' -and $ro.Groups[1].Value -notlike '*"/api/frame/check"*') "(11) GET /api/frame/checks is on the read-only allowlist, and POST /api/frame/check is not"
$fnText = Get-FunctionText "Invoke-FrameCheck"
$bodyOnly = ($fnText -split "`n" | Where-Object { $_.TrimStart() -notlike "#*" }) -join "`n"
$forbidden = @('Zmc-Exec', 'Send-Gantry-Udp', 'Send-Head-Udp', 'Start-GantryMoveTo', 'Set-Datum', 'Set-GantryCounters', 'Move-', '$feedersFile', '$cycleFile', '$calibFile', 'Write-JsonAtomic', 'Save-FeedersFile')
$hit = @($forbidden | Where-Object { $bodyOnly.Contains($_) })
Check ($hit.Count -eq 0) ("(11) Invoke-FrameCheck's own code names no motion, no controller command, no counter write and no stored point file" + $(if ($hit.Count -gt 0) { ": " + ($hit -join ", ") } else { "" }))
Check ($bodyOnly -like '*Save-CycleFile $frameChecksFile*' -and ([regex]::Matches($bodyOnly, 'Save-CycleFile')).Count -eq 1) "(11) the only file it saves is frame-checks.json, once"
foreach ($fn in @('Test-DatumIdStable', 'Get-DatumFrameVerdict', 'Test-DatumSameFrame', 'Get-HomeFrameSignature', 'New-DatumIdentity')) {
    $t = Get-FunctionText $fn
    $impure = @('Zmc-Exec', 'Write-Journal', 'Save-CycleFile', 'Write-JsonAtomic', 'Set-Content', 'Out-File', 'Send-', 'Start-Sleep', '$machineState') | Where-Object { $t.Contains($_) }
    Check (@($impure).Count -eq 0) ("(11) " + $fn + " is pure: it reads its arguments and nothing else" + $(if (@($impure).Count -gt 0) { ": " + (@($impure) -join ", ") } else { "" }))
}

# =====================================================================================================================
# the residuals, restated where the code states them
# =====================================================================================================================
$block = $serverText.Substring($serverText.IndexOf("# ---- The reference check (P1, 2026-11-11)", [System.StringComparison]::Ordinal), 6000)
Check ($block -like "*NOT MEASURED*" -and $block -like "*single-channel*" -and $block -like "*EDM*" -and $block -like "*guard interlock*" -and $block -like "*racking*" -and $block -like "*106r*") "the reference check's comment says the repeatability is NOT MEASURED and restates the standing residuals"
$c0 = $serverText.IndexOf("# ---- The ONE comparison of two datums (P1, 2026-11-11)", [System.StringComparison]::Ordinal)
$c1 = $serverText.IndexOf("function Test-DatumIdStable", [System.StringComparison]::Ordinal)
$cmt = $serverText.Substring($c0, $c1 - $c0)
Check ($c0 -gt 0 -and $c1 -gt $c0 -and $cmt -like "*NOT MEASURED*" -and $cmt -like "*single-channel*" -and $cmt -like "*EDM*" -and $cmt -like "*guard interlock*" -and $cmt -like "*racking*" -and $cmt -like "*106r*" -and $cmt -like "*SHOWN*" -and $cmt -like "*not refused*") "the comment above the one comparison says it shows and refuses nothing, that the repeatability is NOT MEASURED, and restates the residuals"

Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
""
if ($fails -eq 0) { "ALL PASS ($total checks)" } else { "$fails of $total FAILED"; exit 1 }
