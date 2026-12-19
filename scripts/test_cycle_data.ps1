# Offline test of the production-cycle data (plan step 15, 2026-10-21): the feeders, the pick and place depths, the board
# surface, the tips, the packages, the reject station and the cycle settings are the server's data, in feeders.json and
# cycle.json. docs/CYCLE-DATA.md has the schema, the routes and the refusal codes.
#
# It parses the server and takes the REAL functions of this step (the section between its header and "# Shared Live Machine
# State"), the REAL motion gate (Get-GantryReadyProblem, with its arm, datum and corner rules), the REAL atomic writer
# (Write-JsonAtomic, with its test seam), the REAL calibration reader (Read-CalibFile), the REAL state the server starts from
# ($cal, $gantryCfg, $headCfg, $zTimingCfg, $machineState and the park values), the REAL machine-state loader and the REAL start-up
# block, and the REAL request routes of this step, run as text inside a loop that answers once. The hardware is simulated:
# Read-ZmcInteger answers from $script:dpos0 and $script:dpos1, Start-GantryMoveTo records its targets and returns the refusal
# the test sets, Sync-Hardware-State counts, and Write-Journal, Send-Json and Send-Refusal record. Every file is in a temp folder
# of this test's own.
#
#   (1)  plane fit: a least-squares plane through touch points, two of them tipped, is recovered exactly, and the hull is right;
#   (2)  a target outside the touched area (hull plus board.margin_mm) is refused, and one inside the margin is not;
#   (3)  tip arithmetic in both directions: a longer tip (negative delta) touches shallower and a shorter tip deeper, for a
#        feeder's pick depth, a place depth, a recorded pick depth, and a tip from bottom focus or from a touch pair;
#   (4)  missing inputs give a problem code and no number, in every function that returns a depth;
#   (5)  a depth over z_max_down_mm is refused, and a depth not below home is refused;
#   (6)  teach is refused without a datum, while disarmed, on a corner_manual datum while switch homing is available, when the
#        ZMC cannot be asked, and outside the soft limits; each refusal writes nothing; the record written carries datum_id;
#   (7)  an interrupted atomic write leaves the old file byte for byte with no temp file left; a file held by another program is
#        tried again; a successful write keeps the previous file as .bak; a file held for good is reported and left as it was;
#   (8)  a torn file, or one of a version this server does not read, is refused and left byte-identical; a missing file with a
#        .bak beside it is refused and not replaced with the defaults; a calibration that cannot be read refuses the board;
#   (9)  NaN, Infinity, -Infinity, a number too large for a double, text and a bare word are refused by name, before any write;
#  (10)  everything holds under the fa-IR culture: numbers are read and written with a point, never a comma;
#  (11)  the park report shows the code default and the machine-state.json value side by side, and resolves neither;
#  (12)  the Z timing model is read from cycle.json at start-up, and an unreadable cycle.json leaves the built-in model in use;
#  (13)  the routes are wired to their work: each answers the cycle view on success and the refusal with its code on failure,
#        and a wrong method falls through with no answer;
#  (14)  the journal knows the kinds and the cause this step writes, and the cause's rule is the first refusal rule;
#  (15)  a field with no default is required: a package, reject, tip or board point missing one is refused, not read as zero;
#  (16)  a field the server does not know is refused, not dropped; so is a key not written as the server writes it ('02', '03');
#        a hand-edited blow.enabled true is refused on read;
#  (17)  the choice words are case-sensitive ('Touch' and 'Pneumatic' are refused);
#  (18)  a write whose result the reader would refuse is refused before anything is written (readback_refused);
#  (19)  a depth is gated: the head's restart, the busy window of a Z move, an unconfirmed Z hold, a gantry still moving, a move
#        awaiting its read-back, and a move judged off target (the depth, teach, board touch and reject station each refuse);
#  (20)  a depth is recorded only with the nozzle within the 1 mm pocket tolerance, by the server's own belief of its place;
#  (21)  the absolute positions are checked as sums (G + top_link + offset), the visit goes to the pocket's own Y, and the X and Y
#        scales are read separately;
#  (22)  the defaults and the nominal package thicknesses are asserted as values;
#  (23)  the two views (GET /api/feeders, GET /api/cycle/data) fall through for any other method;
#  (24)  every refusal code the step-15 section and its routes can answer with has a Persian sentence in REFUSAL_CODE_FA;
#  (25)  the tip preview (GET /api/nozzle/tip-preview) is a read: the gantry target over a taught pocket or a point, the offset named
#        when it is not measured, the soft limits reported and not refused, a pocket taught under another datum named as such, every
#        refusal with its code as the answer and no journal entry, and a batch of previews that moves nothing, syncs nothing, reads and
#        sends nothing to the ZMC, journals nothing, sets no last message and leaves the four files byte for byte as they were;
#  (26)  the nozzle-to-feeder move (POST /api/nozzle/go-feeder) refuses the pairs the owner declared physically unreachable (nozzle 8
#        on feeders 1-6 and 41-46, nozzle 1 on 34-40 and 74-80), before the feeder file or the calibration is read, with
#        nozzle_cannot_reach_feeder and no move; the pairs next to them are not held back by it; the list is exactly those four;
#  (27)  nozzle 1 is the X/Y reference of the nozzle_1 frame (2026-11-11): Test-NozzleXyReference is true only for nozzle 1, in that frame, with an
#        offset of exactly 0 and 0, whatever its calibrated flag says; the place on the board, the tip preview's answer and a board touch's record
#        carry offset_reference and keep offset_measured true for it; nozzle 2 not calibrated (factory) and calibrated (measured) are unchanged; a
#        hand-edited nozzle 1 offset (on either axis, by a hair) is not called the reference; the old top-camera frame keeps its calibration_frame
#        refusal; nothing is stored; and `calibrated` stays the FOCUS fact: an uncalibrated nozzle 1 still refuses a bottom-focus tip, on either side
#        of the pair (the move-to-bottom-cam half of the same pin is in test_calibration_file.ps1);
#
# WARNING None of this is a safety function, and it adds none. Teaching moves nothing; a pick or place depth is a commanded depth,
# not a measurement of a lift; the Z timing model a route sets is the operator's figure, not one this server measured; and the
# only motion here is the feeder visit, which goes through Start-GantryMoveTo. The standing residuals are unchanged: the E-stop is
# single-channel and needs a person, and it is the only stop known to reach all three controllers; there is no external device
# monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft limits live only in the
# server); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a Z height is a belief; and no software
# stop is proven to reach the head board's Z lifts (the effect of 106r is unproven).
#
#   pwsh -NoProfile -File scripts/test_cycle_data.ps1
#   (on the machine PC: powershell.exe -NoProfile -File scripts\test_cycle_data.ps1)
param([string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"))
$ErrorActionPreference = 'Stop'
# The operator's culture: the numbers this step reads and writes must not depend on it.
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
[System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')

$fails = 0
$total = 0
function Check([bool]$ok, [string]$what) {
    $script:total++
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}

$serverPath = (Resolve-Path $Server).Path
$src = [System.IO.File]::ReadAllText($serverPath, [System.Text.Encoding]::UTF8)
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseInput($src, [ref]$tokens, [ref]$errs)
Check ($errs.Count -eq 0) "the server parses"
$top = @($ast.EndBlock.Statements)
$FuncAst = [System.Management.Automation.Language.FunctionDefinitionAst]
$AssignAst = [System.Management.Automation.Language.AssignmentStatementAst]
$IfAst = [System.Management.Automation.Language.IfStatementAst]

# --- what is taken from the server ----------------------------------------------------------------------------------------

$secOpen = "# ---- Production-cycle data (plan step 15, 2026-10-21)"
$secClose = "`n# Shared Live Machine State`n"
$i0 = $src.IndexOf($secOpen, [System.StringComparison]::Ordinal)
$i1 = $src.IndexOf($secClose, [System.StringComparison]::Ordinal)
Check ($i0 -ge 0 -and $i1 -gt $i0) "the step-15 section sits between its header and the live machine state"
$sTok = $null; $sErr = $null
$secAst = [System.Management.Automation.Language.Parser]::ParseInput($src.Substring($i0, $i1 - $i0), [ref]$sTok, [ref]$sErr)
Check ($sErr.Count -eq 0) "the step-15 section parses"
$secStmts = @($secAst.EndBlock.Statements)
$secFnText = (@($secStmts | Where-Object { $_ -is $FuncAst }) | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$secRest = @($secStmts | Where-Object { -not ($_ -is $FuncAst) })
# The constants come before the start-up block, which begins at $cycleAtStart. Found by name, not by position, so that a constant
# added to the section does not move the split.
$startIdx = -1
for ($q = 0; $q -lt $secRest.Count; $q++) { if ($secRest[$q].Extent.Text -like '*$cycleAtStart = Get-CycleFileState*') { $startIdx = $q; break } }
Check ($startIdx -ge 5) "the section's constants come before its start-up block, which begins at cycleAtStart"
$constText = (@($secRest[0..($startIdx - 1)]) | ForEach-Object { $_.Extent.Text }) -join "`n"
$startText = (@($secRest[$startIdx..($secRest.Count - 1)]) | ForEach-Object { $_.Extent.Text }) -join "`n"

function Get-TopFunctionText([string[]]$names) {
    $out = New-Object System.Collections.ArrayList
    foreach ($n in $names) {
        $hit = @($top | Where-Object { $_ -is $FuncAst -and $_.Name -eq $n })
        if ($hit.Count -ne 1) { throw ("function " + $n + " is found " + $hit.Count + " times at the top level") }
        [void]$out.Add($hit[0].Extent.Text)
    }
    return ($out -join "`n`n")
}
$serverFnText = Get-TopFunctionText @('Test-FiniteNumber', 'Get-CalibFrame', 'Get-SavedFileExtraCopies', 'Read-CalibFile', 'Write-JsonAtomic', 'New-ActuatorRefusal', 'Get-ArmedRefusal', 'Get-GantryReadyProblem', 'Get-GantryOffTargetRefusal', 'Get-HeadRebootedText')
# P3 (2026-11-11): every write of feeders.json / cycle.json / the calibration now copies the file it replaces into data-history first (Add-HistoryCopy and what it calls), and
# Write-CalibFile / Save-CycleFile need Get-CalibBodyProblem's neighbours: the history functions are loaded with them.
$histFnNames = @($top | Where-Object { $_ -is $FuncAst -and $_.Name -match '-History' } | ForEach-Object { $_.Name })
$serverFnText += "`n`n" + (Get-TopFunctionText $histFnNames)

function Get-TopAssignText([string[]]$names) {
    $out = New-Object System.Collections.ArrayList
    foreach ($n in $names) {
        $hit = @($top | Where-Object { $_ -is $AssignAst -and $_.Left.VariablePath -and $_.Left.VariablePath.UserPath -eq $n })
        if ($hit.Count -ne 1) { throw ("variable " + $n + " is assigned " + $hit.Count + " times at the top level") }
        [void]$out.Add($hit[0].Extent.Text)
    }
    return ($out -join "`n")
}
$serverVarText = Get-TopAssignText @('cal', 'gantryCfg', 'headCfg', 'zTimingCfg', 'machineState', 'machineStateLoad', 'parkCodeDefault', 'parkFileValue')

$loaderIf = @($top | Where-Object { $_ -is $IfAst -and $_.Clauses[0].Item1.Extent.Text -eq 'Test-Path $stateFile' })
if ($loaderIf.Count -ne 1) { throw "the machine-state loader is not found once at the top level" }
$loaderText = [string]$loaderIf[0].Extent.Text

$rtOpen = "# ---- Production-cycle data (plan step 15, docs/CYCLE-DATA.md)"
$rtClose = "            # Z home: the vendor's head reset (parameters + 101w, Invoke-HeadInit)."
$r0 = $src.IndexOf($rtOpen, [System.StringComparison]::Ordinal)
$r1 = $src.IndexOf($rtClose, [System.StringComparison]::Ordinal)
Check ($r0 -gt 0 -and $r1 -gt $r0) "the step-15 routes sit between their header and the Z home route"
# The routes are one block that answers once: 'continue' inside the do leaves it, and a route that does not match falls through.
$routeBlock = [scriptblock]::Create("do {`n" + $src.Substring($r0, $r1 - $r0) + "`n} while (`$false)")

# --- the simulated hardware, the journal and the answers -------------------------------------------------------------------

$dir = Join-Path ([System.IO.Path]::GetTempPath()) ("cycledata-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $dir | Out-Null
$scriptDir = $dir
$calibFile = Join-Path $dir "nozzle-calibration.json"
$feedersFile = Join-Path $dir "feeders.json"
$cycleFile = Join-Path $dir "cycle.json"
$stateFile = Join-Path $dir "machine-state.json"
$script:jlog = New-Object System.Collections.ArrayList
$script:moveCalls = New-Object System.Collections.ArrayList
$script:dpos0 = 0
$script:dpos1 = 0
# Counts of the ZMC being asked (?DPOS) and told to do something (Zmc-Exec): the tip preview must add to neither.
$script:zmcReads = 0
$script:zmcExecs = 0
$script:controllerConnected = $true
$script:switchHome = $false
$script:moveRefusal = $null
$script:syncs = 0
$script:sent = $null; $script:sentCount = 0
$script:refusal = $null; $script:refusalCount = 0
$script:seamHits = 0
$script:jsonAtomicBeforeSwap = $null
$script:gantryTarget = $null
$script:gantryOffTarget = $null

function Read-ZmcInteger([string]$cmd) {
    $script:zmcReads++
    if ($cmd -eq '?DPOS(0)') { return $script:dpos0 }
    if ($cmd -eq '?DPOS(1)') { return $script:dpos1 }
    return $null
}
# The simulated clock the nozzle busy window reads (the server's Get-MonoMs is not extracted: this test puts its own in its place).
$script:nowMs = 0.0
$script:axesIdle = $true
function Get-MonoMs { return [double]$script:nowMs }
function Test-AxesIdle { return ($script:axesIdle -ne $false) }
function Test-SwitchHomeAvailable { return [bool]$script:switchHome }
function Get-StopRefusal { return $null }
function Start-GantryMoveTo([double]$x, [double]$y, [double]$capMmS = 0) {
    [void]$script:moveCalls.Add(@{ x = $x; y = $y })
    return $script:moveRefusal
}
function Sync-Hardware-State { $script:syncs++ }
# The ZMC's command path, as a counting stub: a route that sent it would show in $script:zmcExecs (and would not return a value).
function Zmc-Exec([string]$cmd) { $script:zmcExecs++; return $null }
function Write-Journal([string]$kind, [string]$msg = "", $data = $null, [string]$subj = "") {
    [void]$script:jlog.Add(@{ kind = $kind; msg = $msg; data = $data; subj = $subj })
}
function Send-Json($obj) { $script:sent = $obj; $script:sentCount++ }
function Send-Refusal([string]$msg, [string]$code = "", $extra = $null) { $script:refusal = @{ text = $msg; code = $code; extra = $extra }; $script:refusalCount++ }

# The real functions and state, then the section's own functions and constants, then its start-up block (run where a test wants it).
. ([scriptblock]::Create(@($serverFnText, $serverVarText, $secFnText, $constText) -join "`n`n"))

function Invoke-CycleRoute([string]$path, [string]$verb, [hashtable]$query = @{}) {
    $script:sent = $null; $script:refusal = $null
    $urlPath = $path
    $method = $verb
    $request = [pscustomobject]@{ QueryString = (New-Qs $query) }
    . $routeBlock
}
function New-Qs([hashtable]$h) {
    $c = New-Object System.Collections.Specialized.NameValueCollection
    foreach ($k in $h.Keys) { $c.Add([string]$k, [string]$h[$k]) }
    return ,$c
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
function Count-Tmp { return @(Get-ChildItem -LiteralPath $dir -Force -Filter ".*.tmp" -ErrorAction SilentlyContinue).Count }
function Read-Json([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    return ([System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json)
}
function New-TestPoint([double]$x, [double]$y, [double]$d, [int]$n) {
    return [ordered]@{ x_mm = $x; y_mm = $y; depth_mm = $d; nozzle = $n; at = "t"; job = "J"; datum_id = "d1"; offset_measured = $true }
}
function Set-Gantry([double]$x, [double]$y) {
    $script:dpos0 = [long][Math]::Round($x * [double]$cal.pulses_per_mm_x * [double]$cal.x_sign)
    $script:dpos1 = [long][Math]::Round($y * [double]$cal.pulses_per_mm_y)
}
function Set-Nozzle([int]$n, $mm) {
    $machineState.z_heights["z_$n"] = [int][Math]::Round([double]$mm * [double]$headCfg.z_pulses_per_mm)
}
function Set-CalibFixture([bool]$nozzle2Calibrated = $true) {
    $o = [ordered]@{
        version = 1; offset_frame = 'nozzle_1'
        top_link = [ordered]@{ x_mm = 10.0; y_mm = 5.0 }
        nozzles = [ordered]@{
            '1' = [ordered]@{ offset_x_mm = 0.0; offset_y_mm = 0.0; calibrated = $true; focus_z_steps = 1000 }
            '2' = [ordered]@{ offset_x_mm = 1.5; offset_y_mm = -2.0; calibrated = $nozzle2Calibrated; focus_z_steps = 1030 }
        }
    }
    Write-TestText $calibFile ($o | ConvertTo-Json -Depth 6)
}
function Reset-Fixture {
    foreach ($p in @($calibFile, $feedersFile, $cycleFile, $stateFile)) {
        foreach ($x in @($p, ($p + ".bak"))) { if (Test-Path -LiteralPath $x) { Remove-Item -LiteralPath $x -Force } }
    }
    foreach ($t in @(Get-ChildItem -LiteralPath $dir -Force -Filter ".*.tmp" -ErrorAction SilentlyContinue)) { Remove-Item -LiteralPath $t.FullName -Force }
    # H2 (2026-11-11): data-history and a kept .unreadable copy count as «a copy beside it» of a MISSING file, so a fixture that starts from nothing removes them too.
    $histRootFx = Join-Path $dir "data-history"
    if (Test-Path -LiteralPath $histRootFx) { Remove-Item -LiteralPath $histRootFx -Recurse -Force }
    foreach ($t in @(Get-ChildItem -LiteralPath $dir -File -Force -Filter "*.unreadable*" -ErrorAction SilentlyContinue)) { Remove-Item -LiteralPath $t.FullName -Force }
    $script:jlog.Clear(); $script:moveCalls.Clear(); $script:moveRefusal = $null
    $script:sent = $null; $script:sentCount = 0; $script:refusal = $null; $script:refusalCount = 0
    $script:syncs = 0; $script:switchHome = $false; $script:jsonAtomicBeforeSwap = $null; $script:seamHits = 0
    $script:gantryTarget = $null; $script:gantryOffTarget = $null; $script:controllerConnected = $true
    $script:nowMs = 0.0; $script:axesIdle = $true
    $machineState.head_needs_reset = $false; $machineState.head_restarted_at = $null
    $machineState.z_state = @{}
    $machineState.armed = $true; $machineState.gantry_enabled = $true; $machineState.datum_set = $true
    $machineState.datum_source = "mark"; $machineState.datum_id = "d0000000001"
    $machineState.z_homed = $true; $machineState.z_unhomed = @()
    $machineState.z_heights = @{}
    for ($n = 1; $n -le 8; $n++) { $machineState.z_heights["z_$n"] = 0 }
    $zTimingCfg.base_ms = 300.0; $zTimingCfg.ms_per_mm = 100.0; $zTimingCfg.source = 'assumed'
    $gantryCfg.park_x_mm = 567.7; $gantryCfg.park_y_mm = 132.6
    Set-Gantry 300.0 50.0
    Set-CalibFixture
}

# =====================================================================================================================
# (1)-(5): the arithmetic, on objects, with no file
# =====================================================================================================================
$cyc = New-CycleDefaults
$cyc.board.points = @(
    (New-TestPoint 0 0 10.0 1), (New-TestPoint 100 0 12.0 1), (New-TestPoint 0 100 11.0 1), (New-TestPoint 100 100 13.0 1),
    (New-TestPoint 50 50 11.5 1), (New-TestPoint 25 25 10.25 2), (New-TestPoint 75 75 12.65 3)
)
$cyc.tips['2'] = [ordered]@{ delta_mm = -0.5; source = 'touch' }
$cyc.tips['3'] = [ordered]@{ delta_mm = 0.4; source = 'touch' }

$pl = Get-BoardPlane $cyc "d1"
Check ($pl.problem -eq "" -and $pl.used -eq 7 -and [Math]::Abs($pl.a - 0.02) -lt 1e-9 -and [Math]::Abs($pl.b - 0.01) -lt 1e-9 -and [Math]::Abs($pl.c - 10.0) -lt 1e-9) "(1) the plane through 7 touch points, two of them tipped (delta -0.5 and +0.4), is recovered exactly: a 0.02, b 0.01, c 10"
Check (@($pl.hull).Count -eq 4) "(1) the hull of the touched points is the four corners of the square"
Check ((Get-HullDistance 50 50 $pl.hull) -eq 0) "(1) a point inside the hull is at distance 0"
Check ([Math]::Abs((Get-HullDistance 103 50 $pl.hull) - 3.0) -lt 1e-9) "(1) a point 3 mm past an edge is 3 mm from the hull"
$pdPlain = Get-BoardPlane $cyc "other-datum"
Check ($pdPlain.datum_mismatch -eq 7 -and $pdPlain.problem -eq "") "(1) a surface built under another datum is shown (datum_mismatch counted), not refused"

$p1 = Get-PlaceDepth 1 50 50 "0402" $cyc 42 "d1"
Check ($p1.problem -eq "" -and [Math]::Abs($p1.mm - 11.15) -lt 1e-9) "(3) a place on the reference nozzle at (50, 50): surface 11.5 less the 0402 thickness 0.35 is 11.15"
$p2 = Get-PlaceDepth 2 50 50 "0402" $cyc 42 "d1"
Check ($p2.problem -eq "" -and [Math]::Abs($p2.mm - 10.65) -lt 1e-9) "(3) nozzle 2, a longer tip (delta -0.5), places 0.5 mm shallower: 10.65"
$p3 = Get-PlaceDepth 3 50 50 "0402" $cyc 42 "d1"
Check ($p3.problem -eq "" -and [Math]::Abs($p3.mm - 11.55) -lt 1e-9) "(3) nozzle 3, a shorter tip (delta +0.4), places 0.4 mm deeper: 11.55"
$po = Get-PlaceDepth 1 300 300 "0402" $cyc 42 "d1"
Check ($po.problem -eq "place_outside_touched_area" -and $null -eq $po.mm) "(2) a target at (300, 300) is outside the touched area and gives place_outside_touched_area, with no number"
$pm = Get-PlaceDepth 1 102 50 "0402" $cyc 42 "d1"
Check ($pm.problem -eq "" -and [Math]::Abs($pm.mm - 12.19) -lt 1e-9) "(2) a target 2 mm past the edge is inside the 3 mm margin: 12.19"

$fd = New-FeederRecord
$fd.pick_depth_mm = 20.0
$k1 = Get-PickDepth $fd 1 $cyc 42
$k2 = Get-PickDepth $fd 2 $cyc 42
$k3 = Get-PickDepth $fd 3 $cyc 42
Check ($k1.problem -eq "" -and [Math]::Abs($k1.mm - 20.0) -lt 1e-9) "(3) a pick on the reference nozzle at a referred 20.0 is 20.0"
Check ($k2.problem -eq "" -and [Math]::Abs($k2.mm - 19.5) -lt 1e-9) "(3) nozzle 2 (delta -0.5) picks at 19.5: the referred depth plus its delta"
Check ($k3.problem -eq "" -and [Math]::Abs($k3.mm - 20.4) -lt 1e-9) "(3) nozzle 3 (delta +0.4) picks at 20.4: the other direction"
$cyc.pick_bite_mm.mm = 1.5
$kb = Get-PickDepth $fd 1 $cyc 42
Check ($kb.problem -eq "" -and [Math]::Abs($kb.mm - 21.5) -lt 1e-9) "(3) the pick bite is added: 20.0 + 1.5 = 21.5"
$cyc.pick_bite_mm.mm = 0.0

# (4) missing inputs
$fnone = New-FeederRecord
$m1 = Get-PickDepth $fnone 1 $cyc 42
Check ($m1.problem -eq "pick_depth_missing" -and $null -eq $m1.mm) "(4) a feeder with no pick depth gives pick_depth_missing, and no number"
$m2 = Get-PickDepth $fd 4 $cyc 42
Check ($m2.problem -eq "tip_unknown" -and $null -eq $m2.mm) "(4) a nozzle with no tip delta gives tip_unknown, and no number"
$m3 = Get-PlaceDepth 4 50 50 "0402" $cyc 42 "d1"
Check ($m3.problem -eq "tip_unknown" -and $null -eq $m3.mm) "(4) a place by a nozzle with no tip delta gives tip_unknown"
$m4 = Get-PlaceDepth 1 50 50 "0999" $cyc 42 "d1"
Check ($m4.problem -eq "package_unknown" -and $null -eq $m4.mm) "(4) a package with no thickness gives package_unknown"
$m5 = Get-PlaceDepth 1 ([double]::NaN) 50 "0402" $cyc 42 "d1"
Check ($m5.problem -eq "target_not_number" -and $null -eq $m5.mm) "(4) a NaN target gives target_not_number, and no number"
$m6 = Get-PlaceDepth 1 ([double]::PositiveInfinity) 50 "0402" $cyc 42 "d1"
Check ($m6.problem -eq "target_not_number" -and $null -eq $m6.mm) "(4) an infinite target gives target_not_number, and no number"
$two = New-CycleDefaults
$two.board.points = @((New-TestPoint 0 0 10.0 1), (New-TestPoint 100 0 12.0 1))
$m7 = Get-BoardPlane $two ""
Check ($m7.problem -eq "board_points_insufficient" -and $m7.used -eq 2) "(4) a board surface from 2 points gives board_points_insufficient"
$col = New-CycleDefaults
$col.board.points = @((New-TestPoint 0 0 10.0 1), (New-TestPoint 50 50 11.0 1), (New-TestPoint 100 100 12.0 1))
$m8 = Get-BoardPlane $col ""
Check ($m8.problem -eq "board_degenerate") "(4) three touch points on one line give board_degenerate, not a plane"
$untip = New-CycleDefaults
$untip.board.points = @((New-TestPoint 0 0 10.0 1), (New-TestPoint 100 0 12.0 1), (New-TestPoint 0 100 11.0 1), (New-TestPoint 40 40 9.0 4))
$m9 = Get-BoardPlane $untip ""
Check ($m9.problem -eq "" -and $m9.used -eq 3 -and $m9.untipped -eq 1) "(4) a touch by a nozzle with no tip delta is left out and counted, and the plane is fitted from the rest"
Check ((Get-TipDelta 1 $cyc).mm -eq 0.0 -and (Get-TipDelta 9 $cyc).problem -eq "tip_unknown") "(3) the reference nozzle's tip is zero by definition; an unknown nozzle's tip is tip_unknown"

# (5) limits
$hi = New-FeederRecord; $hi.pick_depth_mm = 41.9
$lim1 = Get-PickDepth $hi 1 $cyc 42
$cyc.pick_bite_mm.mm = 2.0
$lim2 = Get-PickDepth $hi 1 $cyc 42
$cyc.pick_bite_mm.mm = 0.0
Check ($lim2.problem -eq "depth_over_max" -and $null -eq $lim2.mm) "(5) a pick depth of 43.9 is refused as deeper than z_max_down_mm 42, with no number"
Check ($lim1.problem -eq "" -and [Math]::Abs($lim1.mm - 41.9) -lt 1e-9) "(5) a pick depth of 41.9 is inside the limit"
$lo = New-FeederRecord; $lo.pick_depth_mm = -1.0
$lim3 = Get-PickDepth $lo 1 $cyc 42
Check ($lim3.problem -eq "depth_not_below_home" -and $null -eq $lim3.mm) "(5) a depth above home is refused as not below home"
$lim4 = Get-PlaceDepth 1 50 50 "0402" $cyc 5
Check ($lim4.problem -eq "depth_over_max" -and $null -eq $lim4.mm) "(5) a place deeper than the given limit is refused with depth_over_max"

# The tip, both sources, in the same sign: a touch pair and the bottom-focus difference.
Reset-Fixture
Set-Gantry 300.0 50.0
Set-Nozzle 1 10.0
$bt1 = Invoke-BoardTouch "1" "J1"
Check ($bt1.ok) "(3) a board touch with nozzle 1 at 10.0 mm, over (300, 50), is recorded"
Set-Gantry 298.5 52.0
Set-Nozzle 2 9.7
$bt2 = Invoke-BoardTouch "2" "J1"
Check ($bt2.ok -and $bt2.message -like "Board touch recorded: nozzle 2*") "(3) nozzle 2 touches the same spot 9.7 mm down, over (298.5, 52): the tip is at the nozzle 1 spot"
$tt = Invoke-TipSet "2" "touch"
Check ($tt.ok -and [Math]::Abs(([double](Read-Json $cycleFile).tips.'2'.delta_mm) + 0.3) -lt 1e-9) "(3) a tip from a touch pair: nozzle 2 at 9.7 against nozzle 1 at 10.0 is delta -0.3, a longer tip"
$tfocus = Invoke-TipSet "2" "bottom_focus"
Check ($tfocus.ok -and [Math]::Abs(([double](Read-Json $cycleFile).tips.'2'.delta_mm) - 0.3) -lt 1e-9) "(3) a tip from bottom focus: (1030 - 1000) steps at 100 steps/mm is +0.3, a shorter tip"
Check ((Read-Json $cycleFile).tips.'2'.source -eq "bottom_focus") "(3) the tip's source is recorded as bottom_focus"
Set-CalibFixture $false
$tnc = Invoke-TipSet "2" "bottom_focus"
Check (-not $tnc.ok -and $tnc.code -eq "tip_focus_not_measured") "(3) a bottom focus that is not calibrated true is refused, and the factory focus is not imported"
$tref = Invoke-TipSet "1" "touch"
Check (-not $tref.ok -and $tref.code -eq "tip_is_reference") "(3) the reference nozzle's tip cannot be set: it is the zero"
$tsrc = Invoke-TipSet "2" "guess"
Check (-not $tsrc.ok -and $tsrc.code -eq "tip_source") "(3) a tip source other than bottom_focus or touch is refused"
Reset-Fixture
$noPair = Invoke-TipSet "3" "touch"
Check (-not $noPair.ok -and $noPair.code -eq "tip_touch_pair_missing") "(3) a touch tip with no touch pair at the same spot is refused, and says which pair"

# =====================================================================================================================
# (6): teach and its gates, with the real motion gate
# =====================================================================================================================
Reset-Fixture
$machineState.datum_set = $false
$g1 = Invoke-FeederTeach "3"
Check (-not $g1.ok -and $g1.text -like "No datum set*" -and -not (Test-Path -LiteralPath $feedersFile)) "(6) teach without a datum is refused, its text names the datum, and nothing is written"
Reset-Fixture
$machineState.armed = $false
$g2 = Invoke-FeederTeach "3"
Check (-not $g2.ok -and $g2.text -like "Machine is DISARMED*" -and -not (Test-Path -LiteralPath $feedersFile)) "(6) teach while disarmed is refused, and nothing is written"
Reset-Fixture
$machineState.datum_source = "corner_manual"
$script:switchHome = $true
$g3 = Invoke-FeederTeach "3"
Check (-not $g3.ok -and $g3.text -like "This datum came from the gantry being pushed*" -and -not (Test-Path -LiteralPath $feedersFile)) "(6) teach on a corner_manual datum while switch homing is available is refused, and says to press Reset"
Reset-Fixture
$machineState.datum_source = "corner_manual"
$script:switchHome = $false
$g4 = Invoke-FeederTeach "3"
Check ($g4.ok) "(6) a corner_manual datum with no switch homing available may teach"
Reset-Fixture
$script:dpos0 = $null
$g5 = Invoke-FeederTeach "3"
Check (-not $g5.ok -and $g5.code -eq "gantry_position_unread" -and -not (Test-Path -LiteralPath $feedersFile)) "(6) a ZMC that does not answer the position read refuses the teach, with gantry_position_unread, and writes nothing"
Reset-Fixture
Set-Gantry ([double]$cal.x_max_safe_mm + 50.0) 50.0
$g6 = Invoke-FeederTeach "3"
Check (-not $g6.ok -and $g6.code -eq "outside_soft_limits" -and -not (Test-Path -LiteralPath $feedersFile)) "(6) a position outside the soft limits is refused, not clamped, and nothing is written"
Reset-Fixture
$g7 = Invoke-FeederTeach "3"
Check ($g7.ok -and $g7.message -like "Feeder 3 taught at X 300*") "(6) teach at a legal point succeeds and says where"
$fj = Read-Json $feedersFile
Check ([Math]::Abs([double]$fj.feeders.'3'.x_mm - 300.0) -lt 0.001 -and [Math]::Abs([double]$fj.feeders.'3'.y_mm - 50.0) -lt 0.001) "(6) the record holds the position the ZMC reported: X 300, Y 50"
Check ($fj.feeders.'3'.datum_id -eq "d0000000001" -and $fj.feeders.'3'.xy_source -eq "taught_topcam") "(6) the stored record carries the datum_id it was taught under, and its source"
Check (@($script:jlog | Where-Object { $_.kind -eq "config.changed" -and $_.data.what -eq "feeder_position" }).Count -eq 1 -and @($script:jlog | Where-Object { $_.kind -eq "feeder.taught" }).Count -eq 1) "(6) the teach journals config.changed and feeder.taught, once each"
$vis = Invoke-FeederVisit "3"
Check ($vis.ok -and $script:moveCalls.Count -eq 1 -and [Math]::Abs([double]$script:moveCalls[0].x - 300.0) -lt 0.001) "(13) a visit to a taught feeder asks Start-GantryMoveTo for its point, and no other move"
$visNo = Invoke-FeederVisit "4"
Check (-not $visNo.ok -and $visNo.code -eq "feeder_not_taught") "(6) a visit to a feeder with no taught position is refused: feeder_not_taught"
$script:moveRefusal = @{ text = "Target refused by the soft limits"; code = "soft_limit" }
$visRef = Invoke-FeederVisit "3"
$script:moveRefusal = $null
Check (-not $visRef.ok -and $visRef.code -eq "soft_limit") "(6) a move refused by Start-GantryMoveTo passes its text and code through"

# =====================================================================================================================
# (6)-(8) feeder depths, the board, the tips, the reject station, the packages: through the files
# =====================================================================================================================
Reset-Fixture
Set-Nozzle 1 0
$dh = Invoke-FeederDepth "3" "1"
Check (-not $dh.ok -and $dh.code -eq "depth_not_below_home") "(5) a nozzle at home is not a pick depth: depth_not_below_home"
# Feeder 3 taught at (300, 50). Nozzle 2's place is G + top_link (10, 5) + its offset (1.5, -2), so the gantry at (288.5, 47) puts
# nozzle 2 over the pocket at (300, 50).
Set-Gantry 300.0 50.0
$tf0 = Invoke-FeederTeach "3"
Check ($tf0.ok) "(6) feeder 3 is taught at (300, 50), for the pocket checks of the depth tests"
Set-Gantry 288.5 47.0
Set-Nozzle 2 19.5
$dt = Invoke-FeederDepth "3" "2"
Check (-not $dt.ok -and $dt.code -eq "tip_unknown" -and $null -eq (Read-Json $feedersFile).feeders.'3'.pick_depth_mm) "(4) a pick depth needs the nozzle's tip first: tip_unknown, and nothing is written"
Set-Nozzle 2 51.0
$dz = Invoke-FeederDepth "3" "2"
Check (-not $dz.ok -and $dz.code -eq "depth_over_max") "(5) a nozzle 51 mm down is deeper than z_max_down_mm 50: depth_over_max"
$machineState.z_homed = $false
$dn = Invoke-FeederDepth "3" "2"
$machineState.z_homed = $true
Check (-not $dn.ok -and $dn.code -eq "nozzle_height_unknown") "(4) a nozzle with no known height gives nozzle_height_unknown, and no number"
Reset-Fixture
Set-Gantry 300.0 50.0
Set-Nozzle 1 10.0
$bt1b = Invoke-BoardTouch "1" "J1"
Set-Gantry 298.5 52.0
Set-Nozzle 2 9.7
$bt2b = Invoke-BoardTouch "2" "J1"
$tb = Invoke-TipSet "2" "touch"
Check ($tb.ok) "(3) the tip for nozzle 2 is set from its touch pair (-0.3)"
Set-Gantry 300.0 50.0
$tf1 = Invoke-FeederTeach "3"
Check ($tf1.ok) "(6) feeder 3 is taught at (300, 50) again, after the board touches"
Set-Gantry 288.5 47.0
Set-Nozzle 2 19.5
$dok = Invoke-FeederDepth "3" "2"
$rec3 = (Read-Json $feedersFile).feeders.'3'
Check ($dok.ok -and [Math]::Abs([double]$rec3.pick_depth_mm - 19.8) -lt 1e-9 -and [Math]::Abs([double]$rec3.depth_delta_mm + 0.3) -lt 1e-9) "(3) a pick depth recorded by nozzle 2 at 19.5 is referred to the reference nozzle: 19.5 - (-0.3) = 19.8, and the delta is kept"
Check ($rec3.depth_source -eq "touch" -and [int]$rec3.depth_nozzle -eq 2) "(3) the recorded depth names its source and its nozzle"
$pkFromRec = Get-PickDepth (Complete-FeederRecord $rec3) 2 (Complete-CycleData (Read-Json $cycleFile)) 42
Check ($pkFromRec.problem -eq "" -and [Math]::Abs($pkFromRec.mm - 19.5) -lt 1e-9) "(3) read back, nozzle 2's pick depth on that feeder is 19.8 + (-0.3) = 19.5, the same depth it was recorded at"

$bf = Invoke-BoardTouch "2" "J2"
Check ($bf.ok -and @((Read-Json $cycleFile).board.points).Count -ge 1) "(8) a board touch is written to cycle.json"
Reset-Fixture
Set-Nozzle 2 0
$bh = Invoke-BoardTouch "2" "J1"
Check (-not $bh.ok -and $bh.code -eq "depth_not_below_home") "(5) a board touch by a nozzle at home is refused"
Reset-Fixture
$full = New-CycleDefaults
for ($i = 0; $i -lt 200; $i++) { $full.board.points += ,(New-TestPoint 1 1 5.0 1) }
[void](Save-CycleFile $cycleFile $full)
Set-Nozzle 1 5.0
$bfull = Invoke-BoardTouch "1" "J1"
Check (-not $bfull.ok -and $bfull.code -eq "board_full") "(5) a board of 200 touch points refuses another touch: board_full"
$bclr = Invoke-BoardClear
Check ($bclr.ok -and @((Read-Json $cycleFile).board.points).Count -eq 0) "(8) the board surface clears, and the tips, packages and reject station are kept"

$pk1 = Invoke-PackageSet "0402" "0.4"
Check ($pk1.ok -and [Math]::Abs([double](Read-Json $cycleFile).packages.'0402'.thickness_mm - 0.4) -lt 1e-9 -and (Read-Json $cycleFile).packages.'0402'.source -eq "measured") "(8) a package's thickness is set, and its source is measured"
$pk2 = Invoke-PackageSet "0999" "0.4"
Check (-not $pk2.ok -and $pk2.code -eq "package_unknown") "(4) a package that is not one of the five is refused"
$pk3 = Invoke-PackageSet "0603" "0"
Check (-not $pk3.ok -and $pk3.code -eq "package_value") "(9) a package thickness of 0 is refused, the minimum being 0.01"
$rj0 = Invoke-RejectDropDepth "5"
Check (-not $rj0.ok -and $rj0.code -eq "reject_station_missing") "(8) a drop depth with no reject station recorded is refused"
Set-Gantry 400.0 60.0
$rj1 = Invoke-RejectSetHere
Check ($rj1.ok -and (Read-Json $cycleFile).reject.datum_id -eq "d0000000001") "(8) the reject station is recorded at the gantry point, under its datum"
$rj2 = Invoke-RejectDropDepth "5"
Check ($rj2.ok -and [Math]::Abs([double](Read-Json $cycleFile).reject.drop_depth_mm - 5.0) -lt 1e-9) "(8) the drop depth is set once the station is recorded"
$rj3 = Invoke-RejectSetHere
Check ($rj3.ok -and [Math]::Abs([double](Read-Json $cycleFile).reject.drop_depth_mm - 5.0) -lt 1e-9) "(8) recording the station again keeps its drop depth"
$rj4 = Invoke-RejectDropDepth "55"
Check (-not $rj4.ok -and $rj4.code -eq "drop_depth") "(5) a drop depth deeper than z_max_down_mm is refused"
$script:switchHome = $false
$machineState.datum_set = $false
$rj5 = Invoke-RejectSetHere
Check (-not $rj5.ok -and $rj5.text -like "No datum set*") "(6) the reject station is recorded only through the same gate as a teach"
$machineState.datum_set = $true

Reset-Fixture
$zt = Invoke-ZTimingSet "350" "120"
Check ($zt.ok -and $zTimingCfg.base_ms -eq 350.0 -and $zTimingCfg.ms_per_mm -eq 120.0 -and $zTimingCfg.source -eq "measured") "(13) a measured Z timing model is written and used by the Z moves from now on"
Check ((Read-Json $cycleFile).z_timing.source -eq "measured") "(13) cycle.json says the Z timing came from a measurement"
$zt2 = Invoke-ZTimingSet "NaN" "120"
Check (-not $zt2.ok -and $zt2.code -eq "z_timing_value" -and $zTimingCfg.base_ms -eq 350.0) "(9) a NaN Z base is refused, and the model in use is unchanged"

# =====================================================================================================================
# (7)-(9): atomic writes, torn files, held files, NaN and Infinity
# =====================================================================================================================
Reset-Fixture
$cd = New-CycleDefaults
$cd.board.margin_mm = 4.0
$w1 = Save-CycleFile $cycleFile $cd
Check ($w1 -eq "" -and (Test-Path -LiteralPath $cycleFile)) "(7) the first write creates cycle.json"
$before = Read-TestBytes $cycleFile
$cd.board.margin_mm = 5.0
$script:jsonAtomicBeforeSwap = { param($t, $f) throw "simulated power cut between the temp write and the swap" }
$w2 = Save-CycleFile $cycleFile $cd
$script:jsonAtomicBeforeSwap = $null
Check ($w2 -ne "") "(7) an interrupted write is reported, not swallowed"
Check (Same-Bytes $before (Read-TestBytes $cycleFile)) "(7) an interrupted write leaves cycle.json byte for byte as it was"
Check ((Count-Tmp) -eq 0 -and -not (Test-Path -LiteralPath ($cycleFile + ".bak"))) "(7) no temp file and no .bak is left by an interrupted write"
$script:seamHits = 0
$script:jsonAtomicBeforeSwap = { param($t, $f) if ($script:seamHits -lt 2) { $script:seamHits++; throw (New-Object System.IO.IOException "held by another program") } }
$w3 = Save-CycleFile $cycleFile $cd
$script:jsonAtomicBeforeSwap = $null
Check ($w3 -eq "" -and $script:seamHits -eq 2 -and (Read-Json $cycleFile).board.margin_mm -eq 5) "(7) a file held by another program for two tries is written on the third"
$prev = Read-TestBytes $cycleFile
$cd.board.margin_mm = 6.0
$w4 = Save-CycleFile $cycleFile $cd
Check ($w4 -eq "" -and (Same-Bytes $prev (Read-TestBytes ($cycleFile + ".bak")))) "(7) a successful write keeps the previous cycle.json as .bak"
$script:seamHits = 0
$script:jsonAtomicBeforeSwap = { param($t, $f) $script:seamHits++; throw (New-Object System.IO.IOException "held for good") }
$before2 = Read-TestBytes $cycleFile
$w5 = Save-CycleFile $cycleFile $cd
$script:jsonAtomicBeforeSwap = $null
Check ($w5 -ne "" -and $script:seamHits -eq 4 -and (Same-Bytes $before2 (Read-TestBytes $cycleFile)) -and (Count-Tmp) -eq 0) "(7) a file that stays held is tried four times, reported, and left byte for byte, with no temp file"

Reset-Fixture
Write-TestText $cycleFile '{"version": 1, "board": {"points": ['
$torn = Read-TestBytes $cycleFile
$tcs = Get-CycleFileState
Check ($tcs.problem -like "cycle.json is unreadable*") "(8) a torn cycle.json is read as unreadable, not as the defaults"
$tw1 = Invoke-CycleSet @{ hover_mm = "8" }
Check (-not $tw1.ok -and $tw1.code -eq "cycle_file" -and (Same-Bytes $torn (Read-TestBytes $cycleFile))) "(8) a settings write over a torn cycle.json refuses, and the file is byte-identical"
Set-Nozzle 1 10.0
$tw2 = Invoke-BoardTouch "1" "J1"
Check (-not $tw2.ok -and $tw2.code -eq "cycle_file" -and (Same-Bytes $torn (Read-TestBytes $cycleFile))) "(8) a board touch over a torn cycle.json refuses, and the file is byte-identical"
Write-TestText $cycleFile '{"version": 2}'
$vfile = Get-CycleFileState
Check ($vfile.problem -like "cycle.json is a version this server does not read*") "(8) a cycle.json of a version this server does not read is refused"

Reset-Fixture
Write-TestText $feedersFile '[1, 2'
$tornF = Read-TestBytes $feedersFile
$tfe = Invoke-FeederSet "3" @{ interval = "40" }
Check (-not $tfe.ok -and $tfe.code -eq "feeders_file" -and (Same-Bytes $tornF (Read-TestBytes $feedersFile))) "(8) a torn feeders.json refuses a feeder write, and the file is left as it was"
Reset-Fixture
Write-TestText ($cycleFile + ".bak") '{"version": 1}'
$mb = Get-CycleFileState
Check ($mb.problem -like "cycle.json is missing, but cycle.json.bak*") "(8) a missing cycle.json with a .bak beside it is refused, not seeded"
$mbw = Invoke-CycleSet @{ hover_mm = "8" }
Check (-not $mbw.ok -and -not (Test-Path -LiteralPath $cycleFile)) "(8) a settings write then refuses, and the defaults are not written over the .bak"
# (8h) H2 (2026-11-11): a missing file with a non-empty data-history/<leaf>/, or a kept .unreadable copy, beside it is refused too - per kind.
# Before: with the file and its .bak both gone the reader said «missing, nothing beside it» and showed (and a write then stored) the defaults while every taught position sat
# in the history. Now both count as a copy beside it, the refusal says that History -> restore is the way back, and nothing is written. The restore itself does not read the
# file through this reader (scripts/test_history_store.ps1 restores into a missing live file for every kind), so the way back stays open.
$histRootCd = Join-Path $dir "data-history"
function Put-HistVersion([string]$leaf, [string]$name) {
    $hd = Join-Path $histRootCd $leaf
    $null = New-Item -ItemType Directory -Path $hd -Force
    Write-TestText (Join-Path $hd $name) '{"version": 1}'
}
$kinds8h = @(
    @{ leaf = 'cycle.json'; file = $cycleFile; label = 'cycle.json'; state = { Get-CycleFileState }; write = { Invoke-CycleSet @{ hover_mm = "8" } } },
    @{ leaf = 'feeders.json'; file = $feedersFile; label = 'feeders.json'; state = { Get-FeedersFileState }; write = { Invoke-FeederSet "3" @{ interval = "40" } } }
)
foreach ($k8 in $kinds8h) {
    $lf = [string]$k8.leaf
    $tag = "(8h) " + $lf + ": "
    Reset-Fixture
    Put-HistVersion $lf "20261101T100000000Z-save.json"
    $st = & $k8.state
    Check ($st.problem -ceq ($lf + " is missing, but 1 earlier version is in data-history/" + $lf + " - History -> restore is the way back; the defaults are not written over it")) ($tag + "gone, with one version in data-history: refused, and the sentence says History -> restore is the way back")
    $wr = & $k8.write
    Check (-not $wr.ok -and -not (Test-Path -LiteralPath $k8.file) -and @(Get-ChildItem -LiteralPath (Join-Path $histRootCd $lf) -File).Count -eq 1) ($tag + "a write then refuses, creates no file, and leaves the history as it was")
    Reset-Fixture
    Put-HistVersion $lf "20261101T100000000Z-save.json"; Put-HistVersion $lf "20261102T100000000Z-before-restore-20261102T100000000Z.json"
    $st = & $k8.state
    Check ($st.problem -ceq ($lf + " is missing, but 2 earlier versions are in data-history/" + $lf + " - History -> restore is the way back; the defaults are not written over it")) ($tag + "two versions are counted")
    Reset-Fixture
    Write-TestText ($k8.file + ".unreadable-0123456789ab") 'garbage {'
    $st = & $k8.state
    Check ($st.problem -ceq ($lf + " is missing, but the bytes of an earlier file that could not be read are kept as " + $lf + ".unreadable-0123456789ab; the defaults are not written over it")) ($tag + "gone, with a kept .unreadable copy: refused, and the copy is named")
    $wr = & $k8.write
    Check (-not $wr.ok -and -not (Test-Path -LiteralPath $k8.file)) ($tag + "a write then refuses and creates no file")
    Reset-Fixture
    Write-TestText ($k8.file + ".bak") '{"version": 1}'
    Put-HistVersion $lf "20261101T100000000Z-save.json"
    $st = & $k8.state
    Check ($st.problem -ceq ($lf + " is missing, but " + $lf + ".bak is there - copy it back by hand; 1 earlier version is in data-history/" + $lf + " - History -> restore is the way back; the defaults are not written over it")) ($tag + "a .bak and a version together: one sentence naming both")
    Reset-Fixture
    Write-TestText ($k8.file + ".bak") '{"version": 1}'
    $st = & $k8.state
    Check ($st.problem -ceq ($lf + " is missing, but " + $lf + ".bak is there - copy it back by hand; the defaults are not written over it")) ($tag + "a .bak alone: the sentence is the one it always was")
    Reset-Fixture
    $hd = Join-Path $histRootCd $lf; $null = New-Item -ItemType Directory -Path $hd -Force
    foreach ($nm in @("notes.txt", "20261301T100000000Z-save.json", "20261101T100000000Z-.json", "readme.json", "20261101T100000000Z-save.txt")) { Write-TestText (Join-Path $hd $nm) 'x' }
    $st = & $k8.state
    Check ($st.problem -ceq "") ($tag + "a history folder with only foreign names (not <stamp>-<reason>.json, or not a real time) is not a copy: the defaults are shown as before")
    Reset-Fixture
    $other = $(if ($lf -eq 'cycle.json') { 'feeders.json' } else { 'cycle.json' })
    Put-HistVersion $other "20261101T100000000Z-save.json"
    $st = & $k8.state
    Check ($st.problem -ceq "") ($tag + "a version of the OTHER file in data-history is not a copy of this one")
    # Through the writers themselves: two writes, the file deleted, the history is what is left.
    Reset-Fixture
    $w1 = & $k8.write
    $w2 = & { if ($lf -eq 'cycle.json') { Invoke-CycleSet @{ hover_mm = "9" } } else { Invoke-FeederSet "3" @{ interval = "41" } } }
    $hn = @(Get-ChildItem -LiteralPath (Join-Path $histRootCd $lf) -File -ErrorAction SilentlyContinue).Count
    Remove-Item -LiteralPath $k8.file -Force
    foreach ($e in @(".bak")) { if (Test-Path -LiteralPath ($k8.file + $e)) { Remove-Item -LiteralPath ($k8.file + $e) -Force } }
    $st = & $k8.state
    Check ($w1.ok -and $w2.ok -and $hn -ge 1 -and $st.problem -like ($lf + " is missing, but * in data-history/" + $lf + " - History -> restore is the way back*")) ($tag + "after two real writes and a deleted file (and its .bak), the versions the writes kept are what the reader refuses on")
}
# At start-up the same sentence is the load problem, journalled once.
Reset-Fixture
Put-HistVersion 'cycle.json' "20261101T100000000Z-save.json"
$script:jlog.Clear()
. ([scriptblock]::Create($startText))
Check ($script:cycleLoadProblem -like "cycle.json is missing, but 1 earlier version is in data-history/cycle.json - History -> restore is the way back*" -and @($script:jlog | Where-Object { $_.kind -eq "config.file_unreadable" -and $_.data.file -eq "cycle.json" }).Count -eq 1 -and -not (Test-Path -LiteralPath $cycleFile)) "(8h) at start-up a cycle.json that is gone with history beside it is the load problem, journalled once, and is not seeded"
$script:cycleLoadProblem = ""; $script:feedersLoadProblem = ""
Reset-Fixture

Reset-Fixture
Write-TestText $calibFile '{ not json'
Set-Nozzle 1 10.0
$cbt = Invoke-BoardTouch "1" "J1"
Set-CalibFixture
Check (-not $cbt.ok -and $cbt.code -eq "calibration_unreadable") "(8) a torn nozzle-calibration.json refuses a board touch, with calibration_unreadable"
Reset-Fixture
Write-TestText $cycleFile '{"version": 1, "packages": {"0402": {"thickness_mm": "0.4", "source": "measured"}}}'
$pkt = Invoke-PackageSet "0603" "0.45"
Check (-not $pkt.ok -and $pkt.code -eq "cycle_file") "(8) a package thickness written as text is a file that is not read, and the write refuses"

$nanCases = @("NaN", "Infinity", "-Infinity", "1e400", "abc", "", "-0.0x")
$nanRefused = 0
foreach ($c in $nanCases) { $rr = Read-CycleNumber $c -1000 1000 "x"; if (-not $rr.ok) { $nanRefused++ } }
Check ($nanRefused -eq $nanCases.Count) "(9) NaN, Infinity, -Infinity, a number too large for a double, text, an empty field and a stray word are refused by name"
Check ((Read-CycleNumber "12.5" 0 100 "x").ok -and [Math]::Abs((Read-CycleNumber " 7 " 0 100 "x").value - 7) -lt 1e-9) "(9) a finite number with spaces around it is read"
Check (-not (Read-CycleNumber "12,5" 0 100 "x").ok) "(10) a comma is not a decimal point: 12,5 is refused"
Check ((Read-CycleBool "TRUE" "x").value -eq $true -and -not (Read-CycleBool "yes" "x").ok) "(9) a yes or no is true, false, 1 or 0 in any case, and nothing else"
Reset-Fixture
$zn = Invoke-ZTimingSet "Infinity" "120"
Check (-not $zn.ok -and $zn.code -eq "z_timing_value" -and -not (Test-Path -LiteralPath $cycleFile)) "(9) Infinity as a Z base is refused, and nothing is written"
$pn = Invoke-PackageSet "0402" "Infinity"
Check (-not $pn.ok -and $pn.code -eq "package_value") "(9) an infinite package thickness is refused"
$cn = Invoke-CycleSet @{ hover_mm = "NaN" }
Check (-not $cn.ok -and $cn.code -eq "cycle_value") "(9) a NaN hover is refused"
$fn = Invoke-FeederSet "3" @{ angle = "NaN" }
Check (-not $fn.ok -and $fn.code -eq "feeder_value") "(9) a NaN pocket angle is refused"
$fr = Invoke-FeederSet "3" @{ interval = "5" }
Check (-not $fr.ok -and $fr.code -eq "feeder_value") "(9) an interval of 5 ms is below its range of 10 to 500, and is refused"
$fe = Invoke-FeederSet "3" @{ enabled = "maybe" }
Check (-not $fe.ok -and $fe.code -eq "feeder_value") "(9) enabled must be true or false"
$fk = Invoke-FeederSet "3" @{ kind = "weird" }
Check (-not $fk.ok -and $fk.code -eq "feeder_value") "(9) a feeder kind that is not pneumatic or unknown is refused"
$fnone2 = Invoke-FeederSet "3" @{}
Check (-not $fnone2.ok -and $fnone2.code -eq "request_empty") "(9) a settings write with nothing to set is refused: request_empty"
$fok = Invoke-FeederSet "3" @{ angle = "15"; interval = "40"; settle = "60"; kind = "Pneumatic"; advance = "after_pick"; enabled = "false" }
$fset = (Read-Json $feedersFile).feeders.'3'
Check ($fok.ok -and [Math]::Abs([double]$fset.pocket_angle_deg - 15) -lt 1e-9 -and [int]$fset.interval_ms -eq 40 -and [int]$fset.tape_settle_ms -eq 60 -and $fset.kind -eq "pneumatic" -and $fset.advance -eq "after_pick" -and $fset.enabled -eq $false) "(6) a feeder's settings are set, each within its range, and the kind is kept in lower case"

Reset-Fixture
$cz = Invoke-CycleSet @{ blow_enabled = "true" }
Check (-not $cz.ok -and $cz.code -eq "blow_polarity_unproven" -and -not (Test-Path -LiteralPath $cycleFile)) "(9) the blow valve cannot be switched on, while its polarity is unproven"
$cz2 = Invoke-CycleSet @{ hover_mm = "55" }
Check (-not $cz2.ok -and $cz2.code -eq "cycle_value") "(5) a hover deeper than 50 mm is refused"
$cz3 = Invoke-CycleSet @{ hover_mm = "8"; console_presence_pause = "false" }
$cz3d = Read-Json $cycleFile
Check ($cz3.ok -and [Math]::Abs([double]$cz3d.hover_mm.mm - 8) -lt 1e-9 -and $cz3d.console_presence_pause -eq $false -and $cz3d.blow.enabled -eq $false) "(9) a hover and the console flag are set; blow stays off"

# =====================================================================================================================
# fa-IR: the numbers are read and written with a point
# =====================================================================================================================
Check ([System.Threading.Thread]::CurrentThread.CurrentCulture.Name -eq "fa-IR") "(10) the test runs under the fa-IR culture"
Check ((Format-CycleNum 12.5) -eq "12.5") "(10) a number is shown with a point under fa-IR: 12.5"
Reset-Fixture
$fa1 = Invoke-PackageSet "0402" "0.4"
$faText = [System.IO.File]::ReadAllText($cycleFile, [System.Text.Encoding]::UTF8)
Check ($fa1.ok -and $faText -notmatch '0,4' -and $fa1.message -eq "Package 0402 thickness set to 0.4 mm (measured)") "(10) a package thickness is written with a point and shown with one, under fa-IR"
$fa2 = Invoke-CycleSet @{ hover_mm = "7.5" }
Check ($fa2.ok -and [Math]::Abs([double](Read-Json $cycleFile).hover_mm.mm - 7.5) -lt 1e-9) "(10) a hover of 7.5 is read and kept as 7.5"

# =====================================================================================================================
# (11): the park report, from the real loader and the real code default
# =====================================================================================================================
Reset-Fixture
Write-TestText $stateFile (ConvertTo-Json @{ gantry = @{ park_x_mm = 560.0; park_y_mm = 94.2 } })
$gantryCfg.park_x_mm = 567.7; $gantryCfg.park_y_mm = 132.6; $script:parkFileValue = $null
. ([scriptblock]::Create($loaderText))
$pr = Get-ParkReport
Check ($pr.code_default.x_mm -eq 567.7 -and $pr.code_default.y_mm -eq 132.6) "(11) the code default is the value the server starts from, the owner's park 567.7 and 132.6"
Check ($pr.machine_state_json.x_mm -eq 560.0 -and $pr.machine_state_json.y_mm -eq 94.2) "(11) the machine-state.json value is shown beside it: 560 and 94.2"
Check ($pr.disagrees -eq $true -and $pr.note -like "*Shown, not resolved*") "(11) a disagreement is shown and says it is not resolved"
Check ($pr.in_use.x_mm -eq 560.0) "(11) the file's value is the one in use, as it always was, and the report says which"
Reset-Fixture
Write-TestText $stateFile (ConvertTo-Json @{ head = @{ nozzle_count = 8 } })
$gantryCfg.park_x_mm = 567.7; $gantryCfg.park_y_mm = 132.6; $script:parkFileValue = $null
. ([scriptblock]::Create($loaderText))
$pr2 = Get-ParkReport
Check ($null -eq $pr2.machine_state_json -and $pr2.disagrees -eq $false -and $pr2.in_use.x_mm -eq 567.7) "(11) with no park in machine-state.json the report shows the code default alone, and no disagreement"

# =====================================================================================================================
# (12): the Z timing model from cycle.json at start-up, and an unreadable one
# =====================================================================================================================
Reset-Fixture
$cdz = New-CycleDefaults
$cdz.z_timing = [ordered]@{ base_ms = 350.0; ms_per_mm = 120.0; source = 'measured' }
[void](Save-CycleFile $cycleFile $cdz)
$zTimingCfg.base_ms = 300.0; $zTimingCfg.ms_per_mm = 100.0; $zTimingCfg.source = 'assumed'
. ([scriptblock]::Create($startText))
Check ($zTimingCfg.base_ms -eq 350.0 -and $zTimingCfg.ms_per_mm -eq 120.0 -and $zTimingCfg.source -eq "measured") "(12) at start-up the Z timing model is read from cycle.json"
Check ($script:cycleLoadProblem -eq "") "(12) a readable cycle.json starts with no load problem"
Reset-Fixture
Write-TestText $cycleFile '{ torn'
$tornStart = Read-TestBytes $cycleFile
$zTimingCfg.base_ms = 300.0; $zTimingCfg.ms_per_mm = 100.0; $zTimingCfg.source = 'assumed'
$script:jlog.Clear()
. ([scriptblock]::Create($startText))
Check ($zTimingCfg.base_ms -eq 300.0 -and $zTimingCfg.source -eq "assumed" -and $script:cycleLoadProblem -like "cycle.json is unreadable*") "(12) an unreadable cycle.json leaves the built-in model in use, and says so"
Check (@($script:jlog | Where-Object { $_.kind -eq "config.file_unreadable" -and $_.data.file -eq "cycle.json" }).Count -eq 1) "(12) the start-up journals config.file_unreadable for cycle.json, once"
Check (Same-Bytes $tornStart (Read-TestBytes $cycleFile)) "(12) the unreadable cycle.json is not written over at start-up"
Reset-Fixture
Write-TestText $feedersFile '{"version": 1, "feeders": 5}'
$script:jlog.Clear()
. ([scriptblock]::Create($startText))
Check ($script:feedersLoadProblem -like "feeders.json is not read*" -and @($script:jlog | Where-Object { $_.kind -eq "config.file_unreadable" -and $_.data.file -eq "feeders.json" }).Count -eq 1) "(12) a feeders.json that is not read is journalled at start-up, and no feeder is used"
$script:feedersLoadProblem = ""

# =====================================================================================================================
# (13): the routes, through the same route text the server runs
# =====================================================================================================================
Reset-Fixture
Invoke-CycleRoute "/api/feeders" "GET" @{}
Check ($null -ne $script:sent -and $script:sent.feeder_count -eq 80) "(13) GET /api/feeders answers the feeder view, with the 80 feeders the machine has"
Invoke-CycleRoute "/api/cycle/data" "GET" @{}
Check ($null -ne $script:sent -and $script:sent.park.code_default.x_mm -eq 567.7 -and $script:sent.z_max_down_mm -eq 50.0) "(13) GET /api/cycle/data answers the cycle view, with the park report and the limits in use"
# P1: the datum is named by its stable id, its source, and the event that made it (new at every Set-Datum), and the view says whether the id is stable.
$dSave = @($machineState.datum_id, $machineState.datum_source, $machineState.datum_event_id, $machineState.datum_stable)
$machineState.datum_id = "sh-0123456789"; $machineState.datum_source = "switch_home"; $machineState.datum_event_id = "ev0000000001"; $machineState.datum_stable = $true
Invoke-CycleRoute "/api/cycle/data" "GET" @{}
Check ($null -ne $script:sent -and $script:sent.datum_id -ceq "sh-0123456789" -and $script:sent.datum_source -ceq "switch_home" -and $script:sent.datum_event_id -ceq "ev0000000001" -and $script:sent.datum_stable -eq $true) "(13) GET /api/cycle/data carries the datum's id, source, event id and stability (a stable home-switch frame)"
$machineState.datum_id = "ab12cd34ef56"; $machineState.datum_source = "mark"; $machineState.datum_event_id = "ab12cd34ef56"; $machineState.datum_stable = $false
Invoke-CycleRoute "/api/cycle/data" "GET" @{}
Check ($null -ne $script:sent -and $script:sent.datum_event_id -ceq "ab12cd34ef56" -and $script:sent.datum_stable -eq $false -and $script:sent.datum_source -ceq "mark") "(13) ... and for a mark it carries stable false and the id as its own event id"
$machineState.datum_id = $dSave[0]; $machineState.datum_source = $dSave[1]; $machineState.datum_event_id = $dSave[2]; $machineState.datum_stable = $dSave[3]
# H2 (2026-11-11): the view carries what the loader could not do with machine-state.json (the page's load-problems banner reads it), and whether its bytes were kept.
$mlSave = @($script:machineStateLoadProblem, $script:machineStateKeepOk)
$script:machineStateLoadProblem = ""; $script:machineStateKeepOk = $true
Invoke-CycleRoute "/api/cycle/data" "GET" @{}
Check ($null -ne $script:sent -and $null -ne $script:sent.load_problems -and [string]$script:sent.load_problems.machine_state -ceq "" -and $script:sent.load_problems.machine_state_kept -eq $true -and
    @($script:sent.load_problems.Keys) -ccontains "cycle" -and @($script:sent.load_problems.Keys) -ccontains "feeders") "(13) H2: the view's load_problems has a machine_state sentence (empty when the file loaded) next to cycle and feeders, and machine_state_kept"
$script:machineStateLoadProblem = "machine-state.json: unreadable: test - the original bytes are kept as machine-state.json.unreadable-0123456789ab"; $script:machineStateKeepOk = $false
Invoke-CycleRoute "/api/cycle/data" "GET" @{}
Check ($null -ne $script:sent -and [string]$script:sent.load_problems.machine_state -ceq "machine-state.json: unreadable: test - the original bytes are kept as machine-state.json.unreadable-0123456789ab" -and $script:sent.load_problems.machine_state_kept -eq $false) "(13) ... and it carries the sentence the server built and a kept flag that is false when the copy could not be made"
$script:machineStateLoadProblem = $mlSave[0]; $script:machineStateKeepOk = $mlSave[1]
Invoke-CycleRoute "/api/feeder/teach" "GET" @{ id = "3" }
Check ($null -eq $script:sent -and $null -eq $script:refusal) "(13) a route called with the wrong method falls through with no answer, to the server's 404"
Invoke-CycleRoute "/api/feeder/teach" "POST" @{ id = "3" }
Check ($null -ne $script:sent -and $script:sent.success -eq $true -and $script:sent.message -like "Feeder 3 taught*" -and $script:syncs -ge 1) "(13) POST /api/feeder/teach answers the cycle view with its message, and synchronises the hardware first"
Invoke-CycleRoute "/api/feeder/teach" "POST" @{ id = "abc" }
Check ($null -ne $script:refusal -and $script:refusal.code -eq "feeder_id") "(13) a feeder id that is not a number is refused, with its code"
$syncBefore = $script:syncs
Invoke-CycleRoute "/api/feeder/teach" "POST" @{}
Check ($null -ne $script:refusal -and $script:refusal.text -like "*feeder must be a number*") "(13) a teach with no id is refused, and the text says what is wrong"
$script:syncs = $syncBefore
Invoke-CycleRoute "/api/feeder/visit" "POST" @{ id = "3" }
Check ($null -ne $script:sent -and $script:sent.success -eq $true -and $script:moveCalls.Count -ge 1) "(13) POST /api/feeder/visit answers success and goes through Start-GantryMoveTo"
Invoke-CycleRoute "/api/feeder/visit" "POST" @{ id = "4" }
Check ($null -ne $script:refusal -and $script:refusal.code -eq "feeder_not_taught") "(13) a visit to an untaught feeder answers the refusal with its code"
Invoke-CycleRoute "/api/feeder/set" "POST" @{ id = "3"; interval = "5" }
Check ($null -ne $script:refusal -and $script:refusal.code -eq "feeder_value") "(13) POST /api/feeder/set refuses an interval out of range, with its code"
Invoke-CycleRoute "/api/feeder/set" "POST" @{ id = "3"; interval = "40"; kind = "pneumatic"; advance = "after_pick" }
Check ($null -ne $script:sent -and $script:sent.success -eq $true) "(13) POST /api/feeder/set answers success"
Set-Gantry 288.5 47.0
Set-Nozzle 2 19.5
Invoke-CycleRoute "/api/feeder/depth" "POST" @{ id = "3"; nozzle = "2" }
Check ($null -ne $script:refusal -and $script:refusal.code -eq "tip_unknown") "(13) POST /api/feeder/depth refuses a nozzle with no tip, with tip_unknown"
Set-Gantry 300.0 50.0
Set-Nozzle 1 10.0
Invoke-CycleRoute "/api/cycle/board-touch" "POST" @{ nozzle = "1"; job = "J1" }
Check ($null -ne $script:sent -and $script:sent.success -eq $true -and $script:sent.board.points -eq 1) "(13) POST /api/cycle/board-touch records the touch and answers the board count"
Set-Gantry 298.5 52.0
Set-Nozzle 2 9.7
Invoke-CycleRoute "/api/cycle/board-touch" "POST" @{ nozzle = "2"; job = "J1" }
Check ($null -ne $script:sent -and $script:sent.board.points -eq 2) "(13) a second touch by nozzle 2 at the same spot is recorded"
Invoke-CycleRoute "/api/cycle/tip" "POST" @{ nozzle = "2"; source = "touch" }
Check ($null -ne $script:sent -and $script:sent.success -eq $true -and [Math]::Abs([double]$script:sent.cycle.tips.'2'.delta_mm + 0.3) -lt 1e-9) "(13) POST /api/cycle/tip sets nozzle 2 from its touch pair, to -0.3"
Set-Gantry 288.5 47.0
Set-Nozzle 2 19.5
Invoke-CycleRoute "/api/feeder/depth" "POST" @{ id = "3"; nozzle = "2" }
Check ($null -ne $script:sent -and $script:sent.success -eq $true -and [Math]::Abs([double]$script:sent.feeders.feeders.'3'.pick_depth_mm - 19.8) -lt 1e-9) "(13) POST /api/feeder/depth records the referred pick depth 19.8, and the answer carries the feeder"
Invoke-CycleRoute "/api/cycle/board-clear" "POST" @{}
Check ($null -ne $script:sent -and $script:sent.success -eq $true -and $script:sent.board.points -eq 0) "(13) POST /api/cycle/board-clear empties the surface and answers it"
Invoke-CycleRoute "/api/cycle/package" "POST" @{ pkg = "0402"; mm = "0.4" }
Check ($null -ne $script:sent -and $script:sent.success -eq $true) "(13) POST /api/cycle/package sets a package thickness"
Invoke-CycleRoute "/api/cycle/package" "POST" @{ pkg = "0999"; mm = "0.4" }
Check ($null -ne $script:refusal -and $script:refusal.code -eq "package_unknown") "(13) an unknown package is refused, with its code"
Invoke-CycleRoute "/api/cycle/reject/drop-depth" "POST" @{ mm = "5" }
Check ($null -ne $script:refusal -and $script:refusal.code -eq "reject_station_missing") "(13) a drop depth with no station is refused, with its code"
Set-Gantry 400.0 60.0
Invoke-CycleRoute "/api/cycle/reject/set-here" "POST" @{}
Check ($null -ne $script:sent -and $script:sent.success -eq $true) "(13) POST /api/cycle/reject/set-here records the station"
Invoke-CycleRoute "/api/cycle/reject/drop-depth" "POST" @{ mm = "5" }
Invoke-CycleRoute "/api/cycle/reject/set-here" "POST" @{}
Check ($null -ne $script:sent -and [Math]::Abs([double]$script:sent.cycle.reject.drop_depth_mm - 5.0) -lt 1e-9) "(13) recording the station again keeps the drop depth"
Invoke-CycleRoute "/api/cycle/z-timing/set" "POST" @{ base_ms = "350"; ms_per_mm = "120" }
Check ($null -ne $script:sent -and $zTimingCfg.base_ms -eq 350.0) "(13) POST /api/cycle/z-timing/set sets the model in use"
Invoke-CycleRoute "/api/cycle/z-timing/set" "POST" @{ base_ms = "NaN"; ms_per_mm = "120" }
Check ($null -ne $script:refusal -and $script:refusal.code -eq "z_timing_value") "(13) a NaN Z base is refused by the route, with its code"
Invoke-CycleRoute "/api/cycle/set" "POST" @{ blow_enabled = "true" }
Check ($null -ne $script:refusal -and $script:refusal.code -eq "blow_polarity_unproven") "(13) POST /api/cycle/set refuses to switch blow on"
Invoke-CycleRoute "/api/cycle/set" "POST" @{ hover_mm = "8"; console_presence_pause = "false" }
Check ($null -ne $script:sent -and $script:sent.success -eq $true) "(13) POST /api/cycle/set answers success for a hover and the console flag"
Invoke-CycleRoute "/api/cycle/set" "POST" @{}
Check ($null -ne $script:refusal -and $script:refusal.code -eq "request_empty") "(13) a settings write with nothing in it is refused: request_empty"

$jlogKinds = @($script:jlog | ForEach-Object { $_.kind } | Sort-Object -Unique)
Check ($jlogKinds -contains "config.changed" -and $jlogKinds -contains "feeder.taught") "(14) the routes journal config.changed and feeder.taught"

# =====================================================================================================================
# (14): the journal names the kinds and the cause this step writes, and the cause's rule is the first refusal rule
# =====================================================================================================================
$jsText = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "../journal_store.py"), [System.Text.Encoding]::UTF8)
$jvText = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "../journal_service.py"), [System.Text.Encoding]::UTF8)
Check ($jsText.Contains('("feeder.taught", "config", "info",')) "(14) journal_store.py registers the feeder.taught kind"
Check ($jsText.Contains('("cycle_data", "refusal", "notice",')) "(14) journal_store.py registers the cycle_data cause"
$ruleAt = $jsText.IndexOf('("cycle_data", r"^Cycle data refused")', [System.StringComparison]::Ordinal)
$firstRuleAt = $jsText.IndexOf('REFUSAL_RULES = [', [System.StringComparison]::Ordinal)
$busyAt = $jsText.IndexOf('("busy", r"^Busy:")', [System.StringComparison]::Ordinal)
Check ($ruleAt -gt $firstRuleAt -and $ruleAt -lt $busyAt -and $firstRuleAt -gt 0) "(14) the cycle_data rule is the first refusal rule, ahead of every other"
# Merge of the journal and production-cycle tracks: this step added the cycle_data rule at version 12, and the version is now 13. The
# journal track had reached 6 with a head_reports_unheard rule that the merge removed in favour of board_reports_unbound, and a
# merged version must end above both sides' values, so a database stored under either is re-classified. The pin moved from 12 to 13
# and is as exact as before (scripts/test_journal_store.py pins the same 13).
# Merge of the 0201 track: its head_reports rule (version 5 on that track, a third name for the same condition) was removed in favour
# of board_reports_unbound too, and the version had to end above both sides' values again (13 and 5), so it is 14. The pin moved from
# 13 to 14 and is as exact as before (scripts/test_journal_store.py pins the same 14).
# Production-cycle plan step 17 added the run_plan rule (the four refusals of POST /api/run/check) and made it 15. The pin moved from 14 to 15 and is
# as exact as before (scripts/test_journal_store.py pins the same 15).
# Production-cycle plan step 21 registered cycle.reject and gave run.resumed and cycle.place new titles, and made it 18 (the version is bumped with the
# registry, as at step 18). The pin moved from 17 to 18 and is as exact as before (scripts/test_journal_store.py pins the same 18).
Check ($jsText -match 'CLASSIFIER_VERSION = 18\b') "(14) the classifier is at version 18: 12 was where the cycle_data rule was added, the merge with the journal track made it 13, the merge with the 0201 track made it 14, step 17's run_plan rule made it 15, step 18's executor kinds (run.resumed, cycle.place, a run.end that may say stopped or interrupted) made it 16, and step 19's run_busy and run_refused rules made it 17, and step 21's cycle.reject kind (with the new titles of run.resumed and cycle.place) made it 18"
Check ($jvText.Contains('("feeders.json", None)') -and $jvText.Contains('("cycle.json", None)')) "(14) journal_service.py watches feeders.json and cycle.json as whole files"

# =====================================================================================================================
# (15)-(24): the review of 2026-10-21. A field with no default is required; an unknown field, a key not written as the server
# writes it, a blow switch in a file, a choice word in the wrong case, a write that would not read back, the gates of a depth or a
# touch, the pocket tolerance, the absolute positions, the defaults, the GET-only routes and every refusal code's Persian sentence.
# =====================================================================================================================
$reqCases = @(
    @{ name = "a package with no thickness"; text = '{"version": 1, "packages": {"0402": {"source": "measured"}}}'; why = "packages.0402.thickness_mm is missing" },
    @{ name = "a package with no source"; text = '{"version": 1, "packages": {"0402": {"thickness_mm": 0.4}}}'; why = "packages.0402.source is missing" },
    @{ name = "a reject with no y"; text = '{"version": 1, "reject": {"x_mm": 400, "drop_depth_mm": 5}}'; why = "reject.y_mm is missing" },
    @{ name = "a board point with no depth"; text = '{"version": 1, "board": {"points": [{"x_mm": 1, "y_mm": 2, "nozzle": 1, "at": "t", "job": "J", "datum_id": "d", "offset_measured": true}]}}'; why = "board.points: depth_mm is missing" },
    @{ name = "a board point with no nozzle"; text = '{"version": 1, "board": {"points": [{"x_mm": 1, "y_mm": 2, "depth_mm": 5, "at": "t", "job": "J", "datum_id": "d", "offset_measured": true}]}}'; why = "board.points: nozzle is missing" },
    @{ name = "a tip with no source"; text = '{"version": 1, "tips": {"2": {"delta_mm": -0.3}}}'; why = "tips.2.source is missing" },
    @{ name = "a tip with no delta"; text = '{"version": 1, "tips": {"2": {"source": "touch"}}}'; why = "tips.2.delta_mm is missing" }
)
foreach ($rc in $reqCases) {
    Reset-Fixture
    Write-TestText $cycleFile $rc.text
    $rcState = Get-CycleFileState
    $rcBefore = Read-TestBytes $cycleFile
    $rcW = Invoke-CycleSet @{ hover_mm = "8" }
    Check ($rcState.problem -like ("cycle.json is not read: " + $rc.why + "*") -and -not $rcW.ok -and $rcW.code -eq "cycle_file" -and (Same-Bytes $rcBefore (Read-TestBytes $cycleFile))) ("(15) " + $rc.name + " is refused (" + $rc.why + "), and a write over it leaves the file byte for byte")
}

$unknownCases = @(
    @{ name = "a misspelt section"; kind = "cycle"; text = '{"version": 1, "hover_mn": {"mm": 5, "source": "assumed"}}'; why = "hover_mn is not a field this server knows" },
    @{ name = "an extra field in a section"; kind = "cycle"; text = '{"version": 1, "hover_mm": {"mm": 5, "source": "assumed", "x": 1}}'; why = "hover_mm.x is not a field this server knows" },
    @{ name = "an extra field of a reject"; kind = "cycle"; text = '{"version": 1, "reject": {"x_mm": 1, "y_mm": 2, "colour": "red"}}'; why = "reject.colour is not a field this server knows" },
    @{ name = "an extra field of a tip"; kind = "cycle"; text = '{"version": 1, "tips": {"2": {"delta_mm": 0.1, "source": "touch", "note": "x"}}}'; why = "tips.2.note is not a field this server knows" },
    @{ name = "an extra field of the board"; kind = "cycle"; text = '{"version": 1, "board": {"margin_mm": 3, "points": [], "shape": "x"}}'; why = "board.shape is not a field this server knows" },
    @{ name = "a tip key written with a zero"; kind = "cycle"; text = '{"version": 1, "tips": {"02": {"delta_mm": 0.1, "source": "touch"}}}'; why = "tips key '02' is not written as 2" },
    @{ name = "two feeder keys that both name feeder 3"; kind = "feeders"; text = '{"version": 1, "feeders": {"3": {"interval_ms": 40}, "03": {"interval_ms": 40}}}'; why = "feeder key '03' is not written as 3" },
    @{ name = "an extra field of a feeder"; kind = "feeders"; text = '{"version": 1, "feeders": {"3": {"colour": "red"}}}'; why = "feeder 3: colour is not a field this server knows" },
    @{ name = "an extra top-level field of feeders.json"; kind = "feeders"; text = '{"version": 1, "feeders": {}, "extra": 1}'; why = "extra is not a field this server knows" }
)
foreach ($uc in $unknownCases) {
    Reset-Fixture
    if ($uc.kind -eq "cycle") {
        Write-TestText $cycleFile $uc.text
        $ucState = Get-CycleFileState
        $ucBefore = Read-TestBytes $cycleFile
        $ucW = Invoke-CycleSet @{ hover_mm = "8" }
        Check ($ucState.problem -like ("cycle.json is not read: " + $uc.why + "*") -and $ucW.code -eq "cycle_file" -and (Same-Bytes $ucBefore (Read-TestBytes $cycleFile))) ("(15) " + $uc.name + " is refused, not dropped: " + $uc.why)
    } else {
        Write-TestText $feedersFile $uc.text
        $ucState = Get-FeedersFileState
        $ucBefore = Read-TestBytes $feedersFile
        $ucW = Invoke-FeederSet "3" @{ interval = "40" }
        Check ($ucState.problem -like ("feeders.json is not read: " + $uc.why + "*") -and $ucW.code -eq "feeders_file" -and (Same-Bytes $ucBefore (Read-TestBytes $feedersFile))) ("(15) " + $uc.name + " is refused, not dropped: " + $uc.why)
    }
}

Reset-Fixture
Write-TestText $cycleFile '{"version": 1, "blow": {"enabled": true, "ms": 120, "source": "assumed"}}'
$blowState = Get-CycleFileState
$blowBefore = Read-TestBytes $cycleFile
$blowW = Invoke-CycleSet @{ hover_mm = "8" }
Check ($blowState.problem -like "cycle.json is not read: blow.enabled is true, but blow cannot be switched on*" -and $blowW.code -eq "cycle_file" -and (Same-Bytes $blowBefore (Read-TestBytes $cycleFile))) "(16) a hand-edited blow.enabled true is refused on read, and a write over it leaves the file as it was"
Reset-Fixture
Write-TestText $cycleFile '{"version": 1, "tips": {"2": {"delta_mm": 0.1, "source": "Touch"}}}'
$chState = Get-CycleFileState
Check ($chState.problem -like "cycle.json is not read: tips.2.source must be one of bottom_focus, touch*") "(17) a tip source written 'Touch' is refused: the choice words are case-sensitive"
Reset-Fixture
Write-TestText $feedersFile '{"version": 1, "feeders": {"3": {"kind": "Pneumatic"}}}'
$chF = Get-FeedersFileState
Check ($chF.problem -like "feeders.json is not read: feeder 3: kind must be one of pneumatic, unknown*") "(17) a feeder kind written 'Pneumatic' is refused: the choice words are case-sensitive"

# (18) The read-back: a change the reader would refuse is refused BEFORE anything is written.
Reset-Fixture
Set-Gantry 300.0 50.0
[void](Invoke-FeederTeach "3")
Write-TestText $cycleFile '{"version": 1, "tips": {"2": {"delta_mm": -50, "source": "touch"}}}'
Set-Gantry 288.5 47.0
Set-Nozzle 2 50.0
$rbFeedersBefore = Read-TestBytes $feedersFile
$rbDepth = Invoke-FeederDepth "3" "2"
Check (-not $rbDepth.ok -and $rbDepth.code -eq "readback_refused" -and $rbDepth.text -like "Cycle data refused: the change would leave feeders.json unreadable (feeder 3: pick_depth_mm is not a number from -50 to 50)*" -and (Same-Bytes $rbFeedersBefore (Read-TestBytes $feedersFile))) "(18) a pick depth of 100.0 mm (50.0 less a tip of -50) would not read back: it is refused as readback_refused, and feeders.json is byte for byte as it was"
Reset-Fixture
$cfRb = [ordered]@{ version = 1; offset_frame = 'nozzle_1'; top_link = [ordered]@{ x_mm = 10.0; y_mm = 5.0 }; nozzles = [ordered]@{ '1' = [ordered]@{ offset_x_mm = 0.0; offset_y_mm = 0.0; calibrated = $true; focus_z_steps = 1000 }; '2' = [ordered]@{ offset_x_mm = 1.5; offset_y_mm = -2.0; calibrated = $true; focus_z_steps = 7000 } } }
Write-TestText $calibFile ($cfRb | ConvertTo-Json -Depth 6)
$tfb = Invoke-TipSet "2" "bottom_focus"
Check (-not $tfb.ok -and $tfb.code -eq "readback_refused" -and -not (Test-Path -LiteralPath $cycleFile)) "(18) a bottom-focus tip of 60 mm ((7000 - 1000) steps at 100 per mm) is refused before anything is written: its delta would be outside -50..50"

# (19) The gates of a depth: the head's restart, the busy window, an unconfirmed Z move, a gantry still moving, a move awaiting its
# read-back, and a move judged off target. Each refuses, and writes nothing.
Reset-Fixture
Set-Gantry 300.0 50.0
[void](Invoke-FeederTeach "3")
Write-TestText $cycleFile '{"version": 1, "tips": {"2": {"delta_mm": -0.3, "source": "touch"}}}'
Set-Gantry 288.5 47.0
Set-Nozzle 2 19.5
$gBase = Invoke-FeederDepth "3" "2"
Check ($gBase.ok -and [Math]::Abs([double](Read-Json $feedersFile).feeders.'3'.pick_depth_mm - 19.8) -lt 1e-9) "(19) the baseline: nozzle 2 over the pocket, with its tip, records 19.8"
$gateBefore = Read-TestBytes $feedersFile
$machineState.head_needs_reset = $true; $machineState.head_restarted_at = "2026-10-21T10:00:00Z"
$gHead = Invoke-FeederDepth "3" "2"
$machineState.head_needs_reset = $false; $machineState.head_restarted_at = $null
Check (-not $gHead.ok -and $gHead.code -eq "head_rebooted" -and $gHead.text -like "The head board restarted*" -and (Same-Bytes $gateBefore (Read-TestBytes $feedersFile))) "(19) after the head board restarts, a pick depth is refused as head_rebooted, with the head's own text, and nothing is written"
$machineState.z_state["z_2"] = @{ busy_until_ms = 1000.0; unconfirmed = $false; superseded = $false; from_steps = 0 }
$script:nowMs = 500.0
$gBusy = Invoke-FeederDepth "3" "2"
Check (-not $gBusy.ok -and $gBusy.code -eq "nozzle_busy" -and (Same-Bytes $gateBefore (Read-TestBytes $feedersFile))) "(19) 500 ms into a 1000 ms Z move of nozzle 2, a pick depth is refused as nozzle_busy, and nothing is written"
$script:nowMs = 1500.0
$gDone = Invoke-FeederDepth "3" "2"
Check ($gDone.ok) "(19) once the busy window has passed (1500 ms), the same depth records"
$gateBefore = Read-TestBytes $feedersFile
$machineState.z_state["z_2"] = @{ busy_until_ms = $null; unconfirmed = $true; superseded = $false }
$gUnc = Invoke-FeederDepth "3" "2"
Check (-not $gUnc.ok -and $gUnc.code -eq "nozzle_unconfirmed" -and (Same-Bytes $gateBefore (Read-TestBytes $feedersFile))) "(19) a nozzle holding an unconfirmed Z move (its frame never left this PC) is refused as nozzle_unconfirmed"
$machineState.z_state["z_2"] = @{ busy_until_ms = $null; unconfirmed = $true; superseded = $true }
$gSup = Invoke-FeederDepth "3" "2"
Check ($gSup.ok) "(19) a superseded hold no longer refuses the nozzle"
$machineState.z_state = @{}
$gateBefore = Read-TestBytes $feedersFile
$script:axesIdle = $false
$gMove = Invoke-FeederDepth "3" "2"
$script:axesIdle = $true
Check (-not $gMove.ok -and $gMove.code -eq "gantry_moving" -and (Same-Bytes $gateBefore (Read-TestBytes $feedersFile))) "(19) a pick depth read while the gantry is still moving is refused as gantry_moving"
$script:gantryTarget = @{ x = 288.5; y = 47.0 }
$gPend = Invoke-FeederDepth "3" "2"
$script:gantryTarget = $null
Check (-not $gPend.ok -and $gPend.code -eq "gantry_moving") "(19) a move still awaiting its arrival read-back refuses a pick depth as gantry_moving"
$cycleBeforeOff = Read-TestBytes $cycleFile
$script:gantryOffTarget = "X 300.0, Y 50.0 (test)"
$gOffD = Invoke-FeederDepth "3" "2"
$gOffT = Invoke-FeederTeach "3"
$gOffB = Invoke-BoardTouch "2" "J1"
$gOffR = Invoke-RejectSetHere
$script:gantryOffTarget = $null
Check ($gOffD.text -like "The last gantry move ended off target*" -and $gOffT.text -like "The last gantry move ended off target*" -and $gOffB.text -like "The last gantry move ended off target*" -and $gOffR.text -like "The last gantry move ended off target*") "(19) with a move judged off target, a depth, a teach, a board touch and a reject station are each refused, with the off-target text"
Check ((Same-Bytes $gateBefore (Read-TestBytes $feedersFile)) -and (Same-Bytes $cycleBeforeOff (Read-TestBytes $cycleFile))) "(19) and those refusals write nothing: feeders.json and cycle.json are as they were"
Check ($gOffD.ok -eq $false -and $gOffT.ok -eq $false -and $gOffB.ok -eq $false -and $gOffR.ok -eq $false) "(19) the four refusals are refusals, not successes"
$script:nowMs = 0.0

# (20) The pocket tolerance: a depth is recorded only with the nozzle over the pocket, within $cycleReachMm of it.
Reset-Fixture
Set-Gantry 300.0 50.0
[void](Invoke-FeederTeach "3")
Write-TestText $cycleFile '{"version": 1, "tips": {"2": {"delta_mm": -0.3, "source": "touch"}}}'
Set-Nozzle 2 19.5
Set-Gantry 286.5 47.0
$pkFar = Invoke-FeederDepth "3" "2"
Check (-not $pkFar.ok -and $pkFar.code -eq "nozzle_not_at_pocket" -and $pkFar.text -like "Cycle data refused: nozzle 2 is 2 mm from feeder 3's pocket*" -and $null -eq (Get-FeedersFileState).data.feeders['3'].pick_depth_mm) "(20) nozzle 2 2 mm from the pocket (its place X 298, the pocket X 300) is refused as nozzle_not_at_pocket, and nothing is written"
Set-Gantry 288.1 47.0
$pkNear = Invoke-FeederDepth "3" "2"
Check ($pkNear.ok -and [Math]::Abs([double](Read-Json $feedersFile).feeders.'3'.pick_depth_mm - 19.8) -lt 1e-9) "(20) nozzle 2 0.4 mm from the pocket is inside the 1 mm tolerance, and records 19.8"
$pkUntaught = Invoke-FeederDepth "4" "2"
Check ($pkUntaught.code -eq "feeder_not_taught" -and $null -eq (Get-FeedersFileState).data.feeders['4']) "(20) a depth for an untaught feeder is refused as feeder_not_taught, and no record is made for it"

# (21) The absolute positions: the sums are checked as numbers, not only as differences, and the visit's Y and the two scales.
Reset-Fixture
Set-Gantry 300.0 50.0
Set-Nozzle 1 10.0
$abs1 = Invoke-BoardTouch "1" "J1"
$p1abs = @((Read-Json $cycleFile).board.points)[0]
Check ($abs1.ok -and [Math]::Abs([double]$p1abs.x_mm - 310.0) -lt 1e-9 -and [Math]::Abs([double]$p1abs.y_mm - 55.0) -lt 1e-9) "(21) nozzle 1's touch at gantry (300, 50) is recorded at X 310, Y 55: G + top_link (10, 5) + its zero offset"
Set-Gantry 288.5 47.0
Set-Nozzle 2 9.7
$abs2 = Invoke-BoardTouch "2" "J1"
$p2abs = @((Read-Json $cycleFile).board.points)[1]
Check ($abs2.ok -and [Math]::Abs([double]$p2abs.x_mm - 300.0) -lt 1e-9 -and [Math]::Abs([double]$p2abs.y_mm - 50.0) -lt 1e-9 -and $p2abs.offset_measured -eq $true) "(21) nozzle 2's touch at gantry (288.5, 47) is recorded at X 300, Y 50: the top_link and its offset are both in the sum, and the offset is measured"
$nbx = Get-NozzleBoardXy 2 288.1 47.0
Check ($nbx.ok -and [Math]::Abs($nbx.x - 299.6) -lt 1e-9 -and [Math]::Abs($nbx.y - 50.0) -lt 1e-9) "(21) nozzle 2's place at gantry (288.1, 47) is X 299.6, Y 50"
Reset-Fixture
Set-Gantry 300.0 50.0
[void](Invoke-FeederTeach "3")
$script:moveCalls.Clear()
$vY = Invoke-FeederVisit "3"
Check ($vY.ok -and $script:moveCalls.Count -eq 1 -and [Math]::Abs([double]$script:moveCalls[0].y - 50.0) -lt 1e-9 -and [Math]::Abs([double]$script:moveCalls[0].x - 300.0) -lt 1e-9) "(21) the visit asks Start-GantryMoveTo for X 300 and Y 50, the pocket's own point"
Reset-Fixture
$oldPpx = $cal.pulses_per_mm_x; $oldPpy = $cal.pulses_per_mm_y
$cal.pulses_per_mm_x = 400.0; $cal.pulses_per_mm_y = 800.0
Set-Gantry 300.0 50.0
$uScale = Invoke-FeederTeach "3"
$cal.pulses_per_mm_x = $oldPpx; $cal.pulses_per_mm_y = $oldPpy
$uRec = (Read-Json $feedersFile).feeders.'3'
Check ($uScale.ok -and [Math]::Abs([double]$uRec.x_mm - 300.0) -lt 0.001 -and [Math]::Abs([double]$uRec.y_mm - 50.0) -lt 0.001) "(21) with unequal scales (X 400, Y 800 pulses per mm) the teach reads X 300 and Y 50: Y is read with its own scale"

# (22) The defaults and the nominal thicknesses, asserted as values.
$dfr = New-FeederRecord
Check ($dfr.interval_ms -eq 50 -and $dfr.interval_source -eq 'legacy' -and $dfr.tape_settle_ms -eq 50 -and $dfr.tape_settle_source -eq 'assumed' -and $dfr.pocket_angle_deg -eq 0 -and $dfr.kind -eq 'unknown' -and $dfr.advance -eq 'before_pick' -and $dfr.enabled -eq $true -and $null -eq $dfr.x_mm -and $null -eq $dfr.pick_depth_mm) "(22) a new feeder record: interval 50 ms (legacy), settle 50 ms, pocket 0 degrees, kind unknown, advance before_pick, enabled, nothing taught"
$dfc = New-CycleDefaults
Check ($dfc.z_timing.base_ms -eq 300 -and $dfc.z_timing.ms_per_mm -eq 100 -and $dfc.z_timing.source -eq 'assumed' -and $dfc.hover_mm.mm -eq 5 -and $dfc.blow.enabled -eq $false -and $dfc.blow.ms -eq 120 -and $dfc.dwell.pick_ms -eq 0 -and $dfc.ref_nozzle -eq 1 -and $dfc.board.margin_mm -eq 3) "(22) the cycle defaults: Z timing 300 + 100 per mm (assumed), hover 5, blow off at 120 ms, dwell 0, reference nozzle 1, margin 3"
$nomin = Get-CyclePackageNominal
Check ($nomin['0201'] -eq 0.23 -and $nomin['0402'] -eq 0.35 -and $nomin['0603'] -eq 0.45 -and $nomin['0805'] -eq 0.6 -and $nomin['1206'] -eq 0.6 -and @($nomin.Keys).Count -eq 5) "(22) the five nominal thicknesses: 0201 0.23, 0402 0.35, 0603 0.45, 0805 0.6, 1206 0.6 mm"

# (23) The two views are GET routes: a POST to either falls through.
Reset-Fixture
Invoke-CycleRoute "/api/feeders" "POST" @{}
Check ($null -eq $script:sent -and $null -eq $script:refusal) "(23) POST /api/feeders falls through: the feeder view is a GET"
Invoke-CycleRoute "/api/cycle/data" "POST" @{}
Check ($null -eq $script:sent -and $null -eq $script:refusal) "(23) POST /api/cycle/data falls through: the cycle view is a GET"

# (24) Every refusal code the step-15 section and its routes can answer with has a Persian sentence in the page's REFUSAL_CODE_FA.
$pageText = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "../webui/index.html"), [System.Text.Encoding]::UTF8)
$faOpen = $pageText.IndexOf("const REFUSAL_CODE_FA = {", [System.StringComparison]::Ordinal)
$faClose = $pageText.IndexOf("`n};", $faOpen, [System.StringComparison]::Ordinal)
Check ($faOpen -gt 0 -and $faClose -gt $faOpen) "(24) the page's REFUSAL_CODE_FA table is found"
$faBlock = $pageText.Substring($faOpen, $faClose - $faOpen)
$faKeys = @([regex]::Matches($faBlock, '(?m)^  ([a-z][a-z0-9_]*):') | ForEach-Object { $_.Groups[1].Value })
$stepScan = $src.Substring($i0, $i1 - $i0) + "`n" + $src.Substring($r0, $r1 - $r0)
$stepCodes = New-Object System.Collections.ArrayList
foreach ($m in [regex]::Matches($stepScan, '(?m)^.*New-Cycle(?:Problem|Failure)\b.*"([a-z][a-z0-9_]*)"\)')) { [void]$stepCodes.Add($m.Groups[1].Value) }
foreach ($m in [regex]::Matches($stepScan, '\b(?:problem|code)\s*=\s*"([a-z][a-z0-9_]*)"')) { [void]$stepCodes.Add($m.Groups[1].Value) }
$stepCodes = @($stepCodes | Sort-Object -Unique)
$noFa = @($stepCodes | Where-Object { $faKeys -notcontains $_ })
Check ($stepCodes.Count -ge 40 -and $noFa.Count -eq 0) ("(24) every refusal code of the step-15 section and routes has a Persian entry (" + $stepCodes.Count + " codes; without one: " + ($noFa -join ", ") + ")")
$mustScan = @('pick_depth_missing', 'board_points_insufficient', 'board_degenerate', 'place_outside_touched_area', 'target_not_number', 'readback_refused', 'nozzle_busy', 'nozzle_unconfirmed', 'nozzle_not_at_pocket', 'gantry_moving', 'head_rebooted')
$notScanned = @($mustScan | Where-Object { $stepCodes -notcontains $_ })
Check ($notScanned.Count -eq 0) ("(24) the scan finds the codes the pure functions and the new gates answer with (not found: " + ($notScanned -join ", ") + ")")

# =====================================================================================================================
# (25): the tip preview, GET /api/nozzle/tip-preview. A read: the gantry target for a nozzle's tip over a taught pocket or a point,
# the soft limits reported and not refused, an unmeasured offset named, every refusal with its code, and nothing moved or written.
# =====================================================================================================================
# The route's moves and writes, as one snapshot: the gantry moves (Start-GantryMoveTo), the hardware syncs, the ZMC reads and execs, the
# journal entries the route wrote (Write-Journal, counted over the batch), the server's last message (machineState.last), and the bytes
# of the four files the server keeps. Compared before and after a batch of calls.
$script:tipJournalled = 0
function Tip-Snapshot {
    return @{ moves = $script:moveCalls.Count; syncs = $script:syncs; zmcReads = $script:zmcReads; zmcExecs = $script:zmcExecs
        journalled = $script:tipJournalled; last = [string]$machineState.last
        feeders = (Read-TestBytes $feedersFile); cycle = (Read-TestBytes $cycleFile); calib = (Read-TestBytes $calibFile); state = (Read-TestBytes $stateFile) }
}
function Tip-Unchanged($a, $b) {
    return ($a.moves -eq $b.moves -and $a.syncs -eq $b.syncs -and $a.zmcReads -eq $b.zmcReads -and $a.zmcExecs -eq $b.zmcExecs `
        -and $a.journalled -eq $b.journalled -and $a.last -eq $b.last `
        -and (Same-Bytes $a.feeders $b.feeders) -and (Same-Bytes $a.cycle $b.cycle) -and (Same-Bytes $a.calib $b.calib) -and (Same-Bytes $a.state $b.state))
}
# One GET of the preview. The journal is cleared first, so $script:jlog holds what THIS call wrote; the count goes into the batch's total.
function Tip-Route([hashtable]$q) {
    $script:jlog.Clear()
    Invoke-CycleRoute "/api/nozzle/tip-preview" "GET" $q
    $script:tipJournalled += $script:jlog.Count
}
# The refusal the route answered: a refusal is the answer itself, with ok false, error and code (it is not sent through Send-Refusal).
# $null when the route answered a preview, or nothing.
function Tip-Refusal {
    if ($null -ne $script:sent -and $script:sent.ok -eq $false) { return $script:sent }
    return $null
}
Reset-Fixture
Set-Gantry 300.0 50.0
[void](Invoke-FeederTeach "3")
# (a) a taught pocket: nozzle 1's place is top_link (10, 5) and its zero offset, so the gantry target is the pocket less (10, 5)
Tip-Route @{ nozzle = "1"; id = "3" }
$tA = $script:sent
Check ($null -ne $tA -and $tA.ok -eq $true -and [Math]::Abs([double]$tA.gantry_target.x - 290.0) -lt 1e-9 -and [Math]::Abs([double]$tA.gantry_target.y - 45.0) -lt 1e-9) "(25) nozzle 1 over feeder 3's taught pocket (300, 50): the gantry target is X 290, Y 45"
Check ($null -ne $tA -and [Math]::Abs([double]$tA.point.x - 300.0) -lt 1e-9 -and [Math]::Abs([double]$tA.point.y - 50.0) -lt 1e-9 -and $tA.point_kind -eq "feeder" -and [int]$tA.feeder -eq 3) "(25) the answer names the point (the pocket, X 300, Y 50) and the feeder, as a feeder answer"
Check ($null -ne $tA -and $tA.offset_measured -eq $true -and $tA.tip_predicted -eq $true -and $tA.motion -eq $false -and $tA.written -eq $false) "(25) the answer is a prediction from the file (tip_predicted), its offset is measured, and it says motion false and written false"
Check ($null -ne $tA -and $tA.soft_limit_problem -eq "" -and $tA.nozzle -eq 1) "(25) the target inside the soft limits has an empty soft_limit_problem"
Check ($null -ne $tA -and $tA.message -like "*nothing moved*" -and $tA.message -like "*nothing was written*" -and @($script:jlog | Where-Object { $_.kind -ne "" }).Count -eq 0) "(25) the message says nothing moved and nothing was written, and a successful preview journals nothing"
# (b) an unmeasured offset, then measured: nozzle 2 (offset 1.5, -2.0, so its place is (11.5, 3)) over the same pocket: gantry (288.5, 47)
Set-CalibFixture $false
Tip-Route @{ nozzle = "2"; id = "3" }
$tBu = $script:sent
Check ($null -ne $tBu -and $tBu.ok -eq $true -and $tBu.offset_measured -eq $false -and [Math]::Abs([double]$tBu.gantry_target.x - 288.5) -lt 1e-9 -and [Math]::Abs([double]$tBu.gantry_target.y - 47.0) -lt 1e-9) "(25) nozzle 2 with its offset not measured: the target is X 288.5, Y 47, and offset_measured is false"
Check ($null -ne $tBu -and $tBu.message -like "*not measured*") "(25) ... and the message says the tip's place is predicted and nozzle 2's offset is not measured"
Set-CalibFixture $true
Tip-Route @{ nozzle = "2"; id = "3" }
$tBm = $script:sent
Check ($null -ne $tBm -and $tBm.ok -eq $true -and $tBm.offset_measured -eq $true -and [Math]::Abs([double]$tBm.gantry_target.x - 288.5) -lt 1e-9 -and $tBm.message -notlike "*not measured*") "(25) the same nozzle once its offset is measured: offset_measured true, the same target, and no unmeasured sentence"
# (c) the x and y form: the point is the gantry frame's own, a feeder is not read
Tip-Route @{ nozzle = "1"; x = "310"; y = "55" }
$tC = $script:sent
Check ($null -ne $tC -and $tC.ok -eq $true -and $tC.point_kind -eq "point" -and $null -eq $tC.feeder -and [Math]::Abs([double]$tC.gantry_target.x - 300.0) -lt 1e-9 -and [Math]::Abs([double]$tC.gantry_target.y - 50.0) -lt 1e-9) "(25) x=310, y=55 for nozzle 1 is the gantry target X 300, Y 50, as a point answer with no feeder"
# (d) soft limits are reported, never refused and never clamped: X 700 less 10 is 690, beyond the 660 mm soft limit
Tip-Route @{ nozzle = "1"; x = "700"; y = "50" }
$tD = $script:sent
Check ($null -ne $tD -and $tD.ok -eq $true -and $null -eq (Tip-Refusal) -and [Math]::Abs([double]$tD.gantry_target.x - 690.0) -lt 1e-9 -and $tD.soft_limit_problem -like "*outside the soft limits*") "(25) a target outside the soft limits is answered with soft_limit_problem and not refused, and the target is not clamped (X 690)"
# (c2) a pocket taught under another datum: still answered, with the datum named, datum_current false and the shift named as a possible error
Reset-Fixture
Set-Gantry 300.0 50.0
[void](Invoke-FeederTeach "3")
$machineState.datum_id = "d0000000002"
Tip-Route @{ nozzle = "1"; id = "3" }
$dS = $script:sent
Check ($null -ne $dS -and $dS.ok -eq $true -and $dS.datum_current -eq $false -and $dS.feeder_datum_id -eq "d0000000001" -and $dS.datum_id -eq "d0000000002" -and [Math]::Abs([double]$dS.gantry_target.x - 290.0) -lt 1e-9) "(25) a pocket taught under datum d0000000001, with the current datum d0000000002: answered (X 290), with datum_current false and both datums in the answer"
Check ($null -ne $dS -and $dS.frame_verdict -ceq "other_event" -and $dS.feeder_datum_source -ceq "mark" -and $dS.datum_source -ceq "mark") "(25) ... and the answer carries the shared verdict (two marks are another event) and both sources, which the page words"
Check ($null -ne $dS -and $dS.message -like "*taught under datum d0000000001*" -and $dS.message -like "*may be off by the datum shift*") "(25) ... and the message names the datum it was taught under and says the target may be off by the shift"
$machineState.datum_id = $null
Tip-Route @{ nozzle = "1"; id = "3" }
$dN = $script:sent
Check ($null -ne $dN -and $dN.ok -eq $true -and $dN.datum_current -eq $false -and $dN.message -like "*the current datum is not set*") "(25) with no datum set now, a pocket is not current either, and the message says the datum is not set"
$machineState.datum_id = "d0000000001"
Tip-Route @{ nozzle = "1"; id = "3" }
$dC = $script:sent
Check ($null -ne $dC -and $dC.frame_verdict -ceq "same_id") "(25) ... and says same_id for the datum it was taught under"
Check ($null -ne $dC -and $dC.datum_current -eq $true -and $dC.message -notlike "*datum*") "(25) the same pocket under the datum it was taught under is current, and its message names no datum"
Tip-Route @{ nozzle = "1"; x = "300"; y = "50" }
Check ($null -ne $script:sent -and $script:sent.point_kind -eq "point" -and $script:sent.datum_current -eq $true) "(25) a point given in the gantry frame has no datum to check, and is current"
# (e) refusals, each with its code and no answer
Reset-Fixture
Set-Gantry 300.0 50.0
[void](Invoke-FeederTeach "3")
[void](Invoke-FeederSet "5" @{ angle = "10" })
$refusals = @(
    @{ name = "both forms"; q = @{ nozzle = "1"; id = "3"; x = "300"; y = "50" }; code = "preview_form" },
    @{ name = "neither form"; q = @{ nozzle = "1" }; code = "preview_form" },
    @{ name = "x without y"; q = @{ nozzle = "1"; x = "300" }; code = "preview_form" },
    @{ name = "y without x, with the nozzle"; q = @{ nozzle = "1"; y = "50" }; code = "preview_form" },
    @{ name = "x not a number"; q = @{ nozzle = "1"; x = "abc"; y = "50" }; code = "bad_target" },
    @{ name = "x not a finite number"; q = @{ nozzle = "1"; x = "NaN"; y = "50" }; code = "bad_target" },
    @{ name = "x past the 1000000 mm bound"; q = @{ nozzle = "1"; x = "2000000"; y = "50" }; code = "bad_target" },
    @{ name = "y below the -1000000 mm bound"; q = @{ nozzle = "1"; x = "300"; y = "-1000001" }; code = "bad_target" },
    @{ name = "y infinite"; q = @{ nozzle = "1"; x = "300"; y = "Infinity" }; code = "bad_target" },
    @{ name = "id not a number"; q = @{ nozzle = "1"; id = "abc" }; code = "feeder_id" },
    @{ name = "feeder 81 (above 80)"; q = @{ nozzle = "1"; id = "81" }; code = "feeder_id" },
    @{ name = "feeder 0"; q = @{ nozzle = "1"; id = "0" }; code = "feeder_id" },
    @{ name = "nozzle 0"; q = @{ nozzle = "0"; x = "300"; y = "50" }; code = "nozzle_id" },
    @{ name = "nozzle 9 (above the 8 nozzles)"; q = @{ nozzle = "9"; x = "300"; y = "50" }; code = "nozzle_id" },
    @{ name = "nozzle not given"; q = @{ id = "3" }; code = "nozzle_id" },
    @{ name = "feeder 4 not taught (no record)"; q = @{ nozzle = "1"; id = "4" }; code = "feeder_not_taught" },
    @{ name = "feeder 5 with a record but no x_mm (an angle is set, no position)"; q = @{ nozzle = "1"; id = "5" }; code = "feeder_not_taught" }
)
foreach ($rf in $refusals) {
    Tip-Route $rf.q
    $r = Tip-Refusal
    # A refusal is the answer: ok false, the Cycle data refused sentence, the code, and nothing written to the journal (no Write-Journal).
    $ok = ($null -ne $r) -and ($r.code -eq $rf.code) -and ([string]$r.error -like "Cycle data refused*") -and ($script:jlog.Count -eq 0)
    Check $ok ("(25) " + $rf.name + " is refused with " + $rf.code + ", as the answer, and journals nothing")
}
# The upper bounds are answered by the range checks, not refused by them: nozzle 8 (of 8) and feeder 80 (of 80) get past their checks, and
# are then refused for what they lack (this calibration has no nozzle 8 offset; feeder 80 was never taught), so the code is the later one.
Tip-Route @{ nozzle = "8"; x = "300"; y = "50" }
$rUp1 = Tip-Refusal
Check ($null -ne $rUp1 -and $rUp1.code -eq "offset_missing") "(25) nozzle 8, the upper bound, passes the nozzle range and is refused only for its missing offset (offset_missing)"
Tip-Route @{ nozzle = "1"; id = "80" }
$rUp2 = Tip-Refusal
Check ($null -ne $rUp2 -and $rUp2.code -eq "feeder_not_taught") "(25) feeder 80, the upper bound, passes the feeder range and is refused only for not being taught (feeder_not_taught)"
# (f) the calibration: missing, missing with a copy beside it, in the old frame, without a top_link, without this nozzle's offset, torn
Reset-Fixture
Remove-Item -LiteralPath $calibFile -Force
Tip-Route @{ nozzle = "1"; x = "300"; y = "50" }
$rMissing = Tip-Refusal
Check ($null -ne $rMissing -and $rMissing.code -eq "calibration_missing" -and $script:jlog.Count -eq 0) "(25) with no nozzle-calibration.json the preview is refused: calibration_missing, and journals nothing"
Reset-Fixture
Remove-Item -LiteralPath $calibFile -Force
Write-TestText ($calibFile + ".bak") '{ "version": 1 }'
Tip-Route @{ nozzle = "1"; x = "300"; y = "50" }
$rCopy = Tip-Refusal
Check ($null -ne $rCopy -and $rCopy.code -eq "calibration_missing_copy" -and $rCopy.error -like "*nozzle-calibration.json.bak*" -and -not (Test-Path -LiteralPath $calibFile)) "(25) a missing nozzle-calibration.json with a .bak beside it is refused with its own code, calibration_missing_copy, and the file is not seeded"
# H2 (2026-11-11): the tip preview's reader: a missing calibration file with a version beside it has its own code, not calibration_missing.
Reset-Fixture
Remove-Item -LiteralPath $calibFile -Force
Put-HistVersion 'nozzle-calibration.json' "20261101T100000000Z-save.json"
Tip-Route @{ nozzle = "1"; x = "300"; y = "50" }
$rHist = Tip-Refusal
Check ($null -ne $rHist -and $rHist.code -eq "calibration_missing_copy" -and $rHist.error -like "*History -> restore is the way back*" -and -not (Test-Path -LiteralPath $calibFile)) "(25) a missing nozzle-calibration.json with a version in data-history (and no .bak) is refused with calibration_missing_copy, and says History -> restore is the way back"
Reset-Fixture
Reset-Fixture
$oldFrame = [ordered]@{ version = 1; offset_frame = 'top_camera_legacy'; top_link = [ordered]@{ x_mm = 10.0; y_mm = 5.0 }; nozzles = [ordered]@{ '1' = [ordered]@{ offset_x_mm = 0.0; offset_y_mm = 0.0; calibrated = $true } } }
Write-TestText $calibFile ($oldFrame | ConvertTo-Json -Depth 6)
Tip-Route @{ nozzle = "1"; x = "300"; y = "50" }
$rFrame = Tip-Refusal
Check ($null -ne $rFrame -and $rFrame.code -eq "calibration_frame") "(25) a nozzle-calibration.json still in the old top-camera frame is refused: calibration_frame"
Reset-Fixture
$noTop = [ordered]@{ version = 1; offset_frame = 'nozzle_1'; nozzles = [ordered]@{ '1' = [ordered]@{ offset_x_mm = 0.0; offset_y_mm = 0.0; calibrated = $true } } }
Write-TestText $calibFile ($noTop | ConvertTo-Json -Depth 6)
Tip-Route @{ nozzle = "1"; x = "300"; y = "50" }
$rNoTop = Tip-Refusal
Check ($null -ne $rNoTop -and $rNoTop.code -eq "top_link_missing") "(25) a calibration with no top_link is refused: top_link_missing"
Reset-Fixture
# top_link and an offset are read as numbers only, and within 1000 mm: text, and a value past the bound, are the missing case, never a position.
$strTop = [ordered]@{ version = 1; offset_frame = 'nozzle_1'; top_link = [ordered]@{ x_mm = "5"; y_mm = 5.0 }; nozzles = [ordered]@{ '1' = [ordered]@{ offset_x_mm = 0.0; offset_y_mm = 0.0; calibrated = $true } } }
Write-TestText $calibFile ($strTop | ConvertTo-Json -Depth 6)
Tip-Route @{ nozzle = "1"; x = "300"; y = "50" }
$rStrTop = Tip-Refusal
Check ($null -ne $rStrTop -and $rStrTop.code -eq "top_link_missing" -and $script:sent.ok -eq $false) "(25) a top_link whose x_mm is text ('5') is refused: top_link_missing, not read as 5 mm"
$bigTop = [ordered]@{ version = 1; offset_frame = 'nozzle_1'; top_link = [ordered]@{ x_mm = 5000.0; y_mm = 5.0 }; nozzles = [ordered]@{ '1' = [ordered]@{ offset_x_mm = 0.0; offset_y_mm = 0.0; calibrated = $true } } }
Write-TestText $calibFile ($bigTop | ConvertTo-Json -Depth 6)
Tip-Route @{ nozzle = "1"; x = "300"; y = "50" }
$rBigTop = Tip-Refusal
Check ($null -ne $rBigTop -and $rBigTop.code -eq "top_link_missing") "(25) a top_link of 5000 mm (past the 1000 mm bound) is refused: top_link_missing"
Reset-Fixture
$strOff = [ordered]@{ version = 1; offset_frame = 'nozzle_1'; top_link = [ordered]@{ x_mm = 10.0; y_mm = 5.0 }; nozzles = [ordered]@{ '1' = [ordered]@{ offset_x_mm = 0.0; offset_y_mm = 0.0; calibrated = $true }; '2' = [ordered]@{ offset_x_mm = "1.5"; offset_y_mm = -2.0; calibrated = $true } } }
Write-TestText $calibFile ($strOff | ConvertTo-Json -Depth 6)
Tip-Route @{ nozzle = "2"; x = "300"; y = "50" }
$rStrOff = Tip-Refusal
Check ($null -ne $rStrOff -and $rStrOff.code -eq "offset_missing") "(25) nozzle 2 whose offset_x_mm is text ('1.5') is refused: offset_missing, not read as 1.5 mm"
$bigOff = [ordered]@{ version = 1; offset_frame = 'nozzle_1'; top_link = [ordered]@{ x_mm = 10.0; y_mm = 5.0 }; nozzles = [ordered]@{ '1' = [ordered]@{ offset_x_mm = 0.0; offset_y_mm = 0.0; calibrated = $true }; '2' = [ordered]@{ offset_x_mm = 1.5; offset_y_mm = -2000.0; calibrated = $true } } }
Write-TestText $calibFile ($bigOff | ConvertTo-Json -Depth 6)
Tip-Route @{ nozzle = "2"; x = "300"; y = "50" }
$rBigOff = Tip-Refusal
Check ($null -ne $rBigOff -and $rBigOff.code -eq "offset_missing") "(25) nozzle 2 with an offset of -2000 mm (past the 1000 mm bound) is refused: offset_missing"
Reset-Fixture
$noOff = [ordered]@{ version = 1; offset_frame = 'nozzle_1'; top_link = [ordered]@{ x_mm = 10.0; y_mm = 5.0 }; nozzles = [ordered]@{ '1' = [ordered]@{ offset_x_mm = 0.0; offset_y_mm = 0.0; calibrated = $true } } }
Write-TestText $calibFile ($noOff | ConvertTo-Json -Depth 6)
Tip-Route @{ nozzle = "2"; x = "300"; y = "50" }
$rNoOff = Tip-Refusal
Check ($null -ne $rNoOff -and $rNoOff.code -eq "offset_missing") "(25) nozzle 2 with no offset in the file is refused: offset_missing"
Tip-Route @{ nozzle = "1"; x = "300"; y = "50" }
Check ($null -eq (Tip-Refusal) -and $null -ne $script:sent -and $script:sent.ok -eq $true) "(25) ... while nozzle 1, which has its offset, is answered from the same file"
Reset-Fixture
Write-TestText $calibFile '{ torn'
$tornBytes = Read-TestBytes $calibFile
Tip-Route @{ nozzle = "1"; x = "300"; y = "50" }
$rTorn = Tip-Refusal
Check ($null -ne $rTorn -and $rTorn.code -eq "calibration_unreadable" -and (Same-Bytes $tornBytes (Read-TestBytes $calibFile)) -and -not (Test-Path -LiteralPath ($calibFile + ".bak")) -and (Count-Tmp) -eq 0) "(25) a torn nozzle-calibration.json is refused: calibration_unreadable, and the file is byte for byte as it was, with no copy or temp file made"
Reset-Fixture
Write-TestText $feedersFile '{"version": 1, "feeders": 5}'
$feedersBytes = Read-TestBytes $feedersFile
Tip-Route @{ nozzle = "1"; id = "3" }
$rFeeders = Tip-Refusal
Check ($null -ne $rFeeders -and $rFeeders.code -eq "feeders_file" -and (Same-Bytes $feedersBytes (Read-TestBytes $feedersFile)) -and (Count-Tmp) -eq 0) "(25) a feeders.json that is not read refuses a pocket preview: feeders_file, and the file is byte for byte as it was"
# (g) a POST falls through: the preview is a GET
Reset-Fixture
Invoke-CycleRoute "/api/nozzle/tip-preview" "POST" @{ nozzle = "1"; x = "300"; y = "50" }
Check ($null -eq $script:sent -and $null -eq $script:refusal) "(25) POST /api/nozzle/tip-preview falls through: the preview is a GET"
# (h) nothing moved, nothing was sent to a controller, nothing was written: the snapshot of the whole batch, from a fixture with a taught pocket
Reset-Fixture
Set-Gantry 300.0 50.0
[void](Invoke-FeederTeach "3")
$tipBatchStart = Tip-Snapshot
Tip-Route @{ nozzle = "1"; id = "3" }
Tip-Route @{ nozzle = "2"; id = "3" }
Tip-Route @{ nozzle = "1"; x = "700"; y = "50" }
Tip-Route @{ nozzle = "1"; x = "310"; y = "55" }
Tip-Route @{ nozzle = "1"; id = "3"; x = "1"; y = "1" }
Tip-Route @{ nozzle = "9"; x = "1"; y = "1" }
Tip-Route @{ nozzle = "1"; id = "4" }
Check (Tip-Unchanged $tipBatchStart (Tip-Snapshot)) "(25) a batch of seven previews (answered, refused and soft-limit) moved no gantry, synchronised nothing, read and sent nothing to the ZMC, journalled nothing, set no last message, and left feeders.json, cycle.json, nozzle-calibration.json and machine-state.json byte for byte"
Check ($script:moveCalls.Count -eq 0 -and $script:syncs -eq 0) "(25) ... and no Start-GantryMoveTo or Sync-Hardware-State was called"
# (i) the route's own text: the route and its function name no gate that moves, writes or syncs, and carry the residuals of the step
$tipFn = [regex]::Match($secFnText, '(?s)function Invoke-TipPreview.*?\r?\n\}').Value
$tipRoute = [regex]::Match($src, '(?s)# GET /api/nozzle/tip-preview.*?if \(\$urlPath -eq "/api/nozzle/tip-preview".*?\n            \}\n').Value
$motionWords = @('Sync-Hardware-State', 'Start-GantryMoveTo', 'Invoke-NozzleGo', 'Invoke-FeederVisit', 'Invoke-FeederTeach', 'Invoke-BoardTouch', 'Move-NozzleZ', 'Zmc-Exec', 'Read-ZmcInteger', 'Get-GantryPositionMm', 'Write-JsonAtomic', 'Save-CycleFile', 'Write-Journal', 'Set-Content', 'Out-File')
# The route's comment says what it does NOT call ("No Sync-Hardware-State ..."), so the scan reads its code lines only.
$tipRouteCode = (($tipRoute -split "`n") | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
$hitsFn = @($motionWords | Where-Object { $tipFn -match [regex]::Escape($_) })
$hitsRoute = @($motionWords | Where-Object { $tipRouteCode -match [regex]::Escape($_) })
Check ($tipFn.Length -gt 500 -and $hitsFn.Count -eq 0) ("(25) Invoke-TipPreview names none of the calls that move, read the ZMC or write (found: " + ($hitsFn -join ", ") + ")")
Check ($tipFn -notmatch 'machineState\.last\s*=') "(25) Invoke-TipPreview sets no last message (the server's machineState.last is a display of the run, and a read leaves it as it was)"
Check ($tipRoute.Length -gt 200 -and $hitsRoute.Count -eq 0 -and $tipRouteCode -notmatch 'Send-Refusal' -and $tipRouteCode -notmatch 'machineState' `
    -and $tipRouteCode -match '\$tpAns = @\{ ok = \$false; error = \[string\]\$cr\.text; code = \[string\]\$cr\.code' -and $tipRouteCode -match 'Send-Json \$tpAns' -and $tipRouteCode -match 'Send-Json \$cr\.preview') `
    ("(25) the route answers a refusal itself, as the answer (ok false, the text and the code), not through Send-Refusal, and sets no machine state; it names none of the calls that move, read the ZMC or write (found: " + ($hitsRoute -join ", ") + ")")
Check ($tipRoute -match 'Residuals, restated' -and $tipRoute -match 'E-stop is single-channel') "(25) the route's comment restates the residuals, as its neighbours do"
Check ($tipFn -match 'motion = \$false' -and $tipFn -match 'written = \$false') "(25) the answer says motion false and written false, as values"

# =====================================================================================================================
# (26): POST /api/nozzle/go-feeder and the pairs the owner declared physically unreachable (Get-DeclaredReach). The head carries the
# nozzles side by side, so nozzle 8 cannot get over feeders 1 to 6 and 41 to 46 and nozzle 1 cannot get over 34 to 40 and 74 to 80 (two
# rows of feeders, 1 to 40 and 41 to 80, 41 facing 1 and 80 facing 40). Such a move is refused first, whatever the arithmetic or the
# soft limits would say; the pairs beside them are left to the checks they always had.
# =====================================================================================================================
function Set-CalibWithNozzle8 {
    $o = [ordered]@{
        version = 1; offset_frame = 'nozzle_1'
        top_link = [ordered]@{ x_mm = 10.0; y_mm = 5.0 }
        nozzles = [ordered]@{
            '1' = [ordered]@{ offset_x_mm = 0.0; offset_y_mm = 0.0; calibrated = $true; focus_z_steps = 1000 }
            '2' = [ordered]@{ offset_x_mm = 1.5; offset_y_mm = -2.0; calibrated = $true; focus_z_steps = 1030 }
            '8' = [ordered]@{ offset_x_mm = 154.0; offset_y_mm = -0.05; calibrated = $true; focus_z_steps = 1100 }
        }
    }
    Write-TestText $calibFile ($o | ConvertTo-Json -Depth 6)
}
function Teach-Feeders([int[]]$ids) {
    Set-Gantry 300.0 50.0
    foreach ($i in $ids) { [void](Invoke-FeederTeach ([string]$i)) }
}
function GoFeeder([string]$nozzle, [string]$id) {
    $script:moveCalls.Clear()
    $script:refusalCount = 0
    Invoke-CycleRoute "/api/nozzle/go-feeder" "POST" @{ nozzle = $nozzle; id = $id }
}

# (a) the list is exactly the four declarations, and the lookup is exact on its edges
$dl = @(Get-DeclaredReach)
Check ($dl.Count -eq 4) "(26) the declared list holds exactly four declarations"
$dlWant = @(@(8, 1, 6, 'min'), @(8, 41, 46, 'min'), @(1, 34, 40, 'max'), @(1, 74, 80, 'max'))
$dlHave = @($dl | ForEach-Object { ,@([int]$_.nozzle, [int]$_.first, [int]$_.last, [string]$_.side) })
$dlSame = ($dlHave.Count -eq 4)
for ($q = 0; $q -lt $dlHave.Count -and $q -lt 4; $q++) { if (($dlHave[$q] -join ",") -ne ($dlWant[$q] -join ",")) { $dlSame = $false } }
Check $dlSame "(26) ... nozzle 8 on 1-6 and 41-46 (end of travel min), nozzle 1 on 34-40 and 74-80 (end of travel max), in that order"
Check (@($dl | Where-Object { $_.by -ne 'the owner' -or $_.on -ne '2026-10-28' }).Count -eq 0) "(26) ... each one by the owner, on 2026-10-28"
$edges = @(
    @{ n = 8; f = 1; d = $true }, @{ n = 8; f = 6; d = $true }, @{ n = 8; f = 41; d = $true }, @{ n = 8; f = 46; d = $true },
    @{ n = 8; f = 0; d = $false }, @{ n = 8; f = 7; d = $false }, @{ n = 8; f = 40; d = $false }, @{ n = 8; f = 47; d = $false },
    @{ n = 1; f = 34; d = $true }, @{ n = 1; f = 40; d = $true }, @{ n = 1; f = 74; d = $true }, @{ n = 1; f = 80; d = $true },
    @{ n = 1; f = 33; d = $false }, @{ n = 1; f = 41; d = $false }, @{ n = 1; f = 73; d = $false }, @{ n = 1; f = 81; d = $false },
    @{ n = 7; f = 3; d = $false }, @{ n = 7; f = 44; d = $false }, @{ n = 2; f = 76; d = $false }, @{ n = 2; f = 36; d = $false },
    @{ n = 8; f = 76; d = $false }, @{ n = 8; f = 36; d = $false }, @{ n = 1; f = 3; d = $false }, @{ n = 1; f = 43; d = $false }
)
$badEdges = @($edges | Where-Object { ($null -ne (Find-DeclaredReach $_.n $_.f)) -ne $_.d } | ForEach-Object { "n" + $_.n + "/f" + $_.f })
Check ($badEdges.Count -eq 0) ("(26) Find-DeclaredReach is exact on every edge, on both rows (wrong: " + ($badEdges -join ", ") + ")")
$fdHit = Find-DeclaredReach 8 44
Check ($fdHit.on -eq '2026-10-28' -and $fdHit.side -eq 'min' -and $fdHit.first -eq 41 -and $fdHit.last -eq 46) "(26) a hit returns the declaration that covers it (nozzle 8 at 44: the 41-46 one, end of travel min)"

# (b) every edge of a declared range is refused, whatever the feeder file and the calibration say: taught or not, with the offset or without
$declaredEdges = @($edges | Where-Object { $_.d -and $_.f -ge 1 -and $_.f -le 80 })
foreach ($e in $declaredEdges) {
    Reset-Fixture
    Set-CalibWithNozzle8
    Teach-Feeders @([int]$e.f)
    $before = Tip-Snapshot
    GoFeeder ([string]$e.n) ([string]$e.f)
    $ok = ($script:refusalCount -eq 1 -and $script:refusal.code -eq "nozzle_cannot_reach_feeder" -and $script:moveCalls.Count -eq 0 -and $null -eq $script:sent)
    $ok = $ok -and ([string]$script:refusal.text -like ("nozzle " + $e.n + " cannot physically reach feeder " + $e.f + " *declared by the owner on 2026-10-28*no move was sent"))
    Check $ok ("(26) nozzle " + $e.n + " to feeder " + $e.f + " (declared, taught, calibrated) is refused: nozzle_cannot_reach_feeder, no move, the text names the pair and the declaration")
    $after = Tip-Snapshot
    Check ($after.moves -eq $before.moves -and $after.zmcExecs -eq $before.zmcExecs -and (Same-Bytes $after.feeders $before.feeders) -and (Same-Bytes $after.cycle $before.cycle) -and (Same-Bytes $after.calib $before.calib)) ("(26) ... and it wrote nothing and sent nothing to the ZMC (nozzle " + $e.n + ", feeder " + $e.f + ")")
}

# (c) the pairs beside the declared ranges are not held back by the declaration: the move is sent, to the arithmetic's target
foreach ($e in @($edges | Where-Object { -not $_.d -and $_.f -ge 1 -and $_.f -le 80 -and @(1, 2, 8) -contains $_.n })) {
    Reset-Fixture
    Set-CalibWithNozzle8
    Teach-Feeders @([int]$e.f)
    GoFeeder ([string]$e.n) ([string]$e.f)
    $ok = ($script:refusalCount -eq 0 -and $script:moveCalls.Count -eq 1 -and $null -ne $script:sent)
    Check $ok ("(26) nozzle " + $e.n + " to feeder " + $e.f + " (not declared) is not held back by the declaration: one move is sent")
}
Reset-Fixture; Set-CalibWithNozzle8; Teach-Feeders @(7)
GoFeeder "8" "7"
Check ($script:moveCalls.Count -eq 1 -and [Math]::Abs([double]$script:moveCalls[0].x - (300.0 - 10.0 - 154.0)) -lt 1e-9 -and [Math]::Abs([double]$script:moveCalls[0].y - (50.0 - 5.0 + 0.05)) -lt 1e-9) "(26) ... and the target is the pocket less top_link less the nozzle's offset (nozzle 8 at feeder 7: X 136, Y 45.05), as before"

# (d) the declaration comes first: before the feeders file is read (an untaught feeder), and before the calibration is asked for the nozzle
Reset-Fixture; Set-CalibWithNozzle8
GoFeeder "1" "80"
Check ($script:refusalCount -eq 1 -and $script:refusal.code -eq "nozzle_cannot_reach_feeder" -and $script:moveCalls.Count -eq 0) "(26) nozzle 1 to feeder 80, which was never taught, is refused as declared, not as feeder_not_taught"
Reset-Fixture; Teach-Feeders @(3)
GoFeeder "8" "3"
Check ($script:refusalCount -eq 1 -and $script:refusal.code -eq "nozzle_cannot_reach_feeder" -and $script:moveCalls.Count -eq 0) "(26) nozzle 8 to feeder 3 with a calibration that has no nozzle 8 is refused as declared, not as offset_missing"
Reset-Fixture; Teach-Feeders @(10)
GoFeeder "8" "10"
Check ($script:refusalCount -eq 1 -and $script:refusal.code -eq "offset_missing" -and $script:moveCalls.Count -eq 0) "(26) nozzle 8 to feeder 10 (not declared) with no nozzle 8 offset is still refused by the calibration: offset_missing"
Reset-Fixture; Set-CalibWithNozzle8
GoFeeder "8" "10"
Check ($script:refusalCount -eq 1 -and $script:refusal.code -eq "feeder_not_taught" -and $script:moveCalls.Count -eq 0) "(26) nozzle 8 to feeder 10 (not declared) that was never taught is still refused by the feeder file: feeder_not_taught"

# (e) what the route refused before it still refuses with its own code: a feeder or nozzle number that is not one
Reset-Fixture; Set-CalibWithNozzle8; Teach-Feeders @(3)
GoFeeder "8" "abc"
Check ($script:refusalCount -eq 1 -and $script:refusal.code -eq "feeder_id") "(26) a feeder number that is not a number is still feeder_id"
GoFeeder "8" "81"
Check ($script:refusalCount -eq 1 -and $script:refusal.code -eq "feeder_id") "(26) feeder 81 is still feeder_id"
GoFeeder "0" "3"
Check ($script:refusalCount -eq 1 -and $script:refusal.code -eq "nozzle_id" -and $script:moveCalls.Count -eq 0) "(26) nozzle 0 on a taught feeder is still nozzle_id, not read as a declared pair"
GoFeeder "9" "3"
Check ($script:refusalCount -eq 1 -and $script:refusal.code -eq "nozzle_id" -and $script:moveCalls.Count -eq 0) "(26) nozzle 9 (above the 8 fitted) is still nozzle_id"
GoFeeder "abc" "3"
Check ($script:refusalCount -eq 1 -and $script:refusal.code -eq "nozzle_id" -and $script:moveCalls.Count -eq 0) "(26) a nozzle that is not a number is still nozzle_id"
GoFeeder "8.0" "3"
Check ($script:refusalCount -eq 1 -and $script:refusal.code -ne "") "(26) a nozzle written 8.0 is refused one way or the other, never moved"
Check ($script:moveCalls.Count -eq 0) "(26) ... with no move"

# (f) a move the soft limits refuse is still refused by them: the declaration adds to the checks, it replaces none
Reset-Fixture; Set-CalibWithNozzle8; Teach-Feeders @(7)
$script:moveRefusal = @{ text = "the target is outside the soft limits"; code = "outside_limits_test" }
GoFeeder "8" "7"
Check ($script:refusalCount -eq 1 -and $script:refusal.code -eq "outside_limits_test" -and $script:moveCalls.Count -eq 1) "(26) a not-declared pair whose move the gantry gate refuses is refused with the gate's own code"
$script:moveRefusal = $null

# (g) the function and its list carry the residuals of the step, and the page has the sentence for the code
$goFn = [regex]::Match($secFnText, '(?s)function Invoke-NozzleGoFeeder.*?\r?\n\}').Value
$dlFn = [regex]::Match($secFnText, '(?s)function Get-DeclaredReach.*?\r?\n\}').Value
# The comments sit above their functions, outside the function's own text, so they are read from the server file itself.
$goAt = $src.IndexOf("function Invoke-NozzleGoFeeder", [System.StringComparison]::Ordinal)
$dlAt = $src.IndexOf("function Get-DeclaredReach", [System.StringComparison]::Ordinal)
$goHead = $src.Substring([Math]::Max(0, $goAt - 1300), [Math]::Min(1300, $goAt))
$dlHead = $src.Substring([Math]::Max(0, $dlAt - 1800), [Math]::Min(1800, $dlAt))
Check ($goFn.Length -gt 300 -and $goFn -match 'Find-DeclaredReach' -and $goHead -match 'Residuals, restated' -and $goHead -match 'E-stop is single-channel') "(26) Invoke-NozzleGoFeeder asks Find-DeclaredReach and restates the residuals"
Check ($dlFn.Length -gt 200 -and $dlHead -match 'ONE LIST IN THREE PLACES' -and $dlHead -match 'not a safety function' -and $dlHead -match 'single-channel' -and $dlHead -match 'EDM' -and $dlHead -match 'racking') "(26) the declared list says it is one list in three places and not a safety function, and restates the residuals"
Check ($faKeys -contains 'nozzle_cannot_reach_feeder') "(26) the page has a Persian sentence for the refusal code (REFUSAL_CODE_FA)"
Check ($stepCodes -contains 'nozzle_cannot_reach_feeder') "(26) the scan of refusal codes finds nozzle_cannot_reach_feeder in the section"

# =====================================================================================================================
# (27): nozzle 1 is the X/Y REFERENCE of the nozzle_1 frame (2026-11-11). Every other nozzle's offset is its axis less nozzle 1's, so nozzle
# 1's own is 0, 0 BY DEFINITION: it is not measured and not unmeasured, it is what the others are measured against. The server says so
# (Test-NozzleXyReference, offset_reference) and keeps offset_measured true for it, so a reader of offset_measured alone is unchanged. It
# is a different fact from `calibrated`, which still stands for nozzles 2 to 8's offsets and for every nozzle's bottom-camera focus.
# Three states are pinned on every server answer: nozzle 1 (the reference), nozzle 2 not calibrated (factory), nozzle 2 calibrated (measured).
# Nothing here measures anything: top_link, the one number nozzle 1's place rests on, still has no measured flag.
# =====================================================================================================================
function Set-CalibRef([bool]$n1Calibrated, [bool]$n2Calibrated, [double]$n1x = 0.0, [double]$n1y = 0.0) {
    $o = [ordered]@{
        version = 1; offset_frame = 'nozzle_1'
        top_link = [ordered]@{ x_mm = 10.0; y_mm = 5.0 }
        nozzles = [ordered]@{
            '1' = [ordered]@{ offset_x_mm = $n1x; offset_y_mm = $n1y; calibrated = $n1Calibrated; focus_z_steps = 600 }
            '2' = [ordered]@{ offset_x_mm = 1.5; offset_y_mm = -2.0; calibrated = $n2Calibrated; focus_z_steps = 1030 }
        }
    }
    Write-TestText $calibFile ($o | ConvertTo-Json -Depth 6)
}
function Ref-Json([string]$json) { return ($json | ConvertFrom-Json) }

# (a) the rule itself, on parsed objects as Read-CalibFile hands them over
$refCases = @(
    @{ name = "nozzle 1, nozzle_1 frame, offset 0 and 0, not calibrated"; n = 1; want = $true; json = '{"offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":0,"offset_y_mm":0,"calibrated":false}}}' },
    @{ name = "nozzle 1, offset 0.0 and 0.0, calibrated (the flag does not decide it)"; n = 1; want = $true; json = '{"offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":0.0,"offset_y_mm":0.0,"calibrated":true}}}' },
    @{ name = "nozzle 1, no calibrated key at all"; n = 1; want = $true; json = '{"offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":0,"offset_y_mm":0}}}' },
    @{ name = "nozzle 1, no offset_frame but a top_link (the nozzle_1 frame by Get-CalibFrame)"; n = 1; want = $true; json = '{"top_link":{"x_mm":10,"y_mm":5},"nozzles":{"1":{"offset_x_mm":0,"offset_y_mm":0,"calibrated":false}}}' },
    @{ name = "nozzle 1 with X 0.000001 (not exactly zero)"; n = 1; want = $false; json = '{"offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":0.000001,"offset_y_mm":0,"calibrated":false}}}' },
    @{ name = "nozzle 1 with Y 0.000001 (not exactly zero, on the Y axis alone)"; n = 1; want = $false; json = '{"offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":0,"offset_y_mm":0.000001,"calibrated":false}}}' },
    @{ name = "nozzle 1 with Y -0.4 (hand-edited, in contradiction with its frame)"; n = 1; want = $false; json = '{"offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":0,"offset_y_mm":-0.4,"calibrated":true}}}' },
    @{ name = "nozzle 1 whose offsets are text ('0')"; n = 1; want = $false; json = '{"offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":"0","offset_y_mm":"0","calibrated":true}}}' },
    @{ name = "nozzle 1 whose offsets are true"; n = 1; want = $false; json = '{"offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":true,"offset_y_mm":true,"calibrated":true}}}' },
    @{ name = "nozzle 1 whose offsets are null"; n = 1; want = $false; json = '{"offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":null,"offset_y_mm":null,"calibrated":true}}}' },
    @{ name = "nozzle 1 with no offset_y_mm"; n = 1; want = $false; json = '{"offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":0,"calibrated":true}}}' },
    @{ name = "nozzle 2 with offsets of 0 and 0 (only nozzle 1 is the reference)"; n = 2; want = $false; json = '{"offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":0,"offset_y_mm":0},"2":{"offset_x_mm":0,"offset_y_mm":0,"calibrated":true}}}' },
    @{ name = "nozzle 8 with offsets of 0 and 0"; n = 8; want = $false; json = '{"offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":0,"offset_y_mm":0},"8":{"offset_x_mm":0,"offset_y_mm":0}}}' },
    @{ name = "nozzle 1 in the old top-camera frame (offset_frame top_camera_legacy), offsets 0 and 0"; n = 1; want = $false; json = '{"offset_frame":"top_camera_legacy","nozzles":{"1":{"offset_x_mm":0,"offset_y_mm":0,"calibrated":true}}}' },
    @{ name = "nozzle 1 of a file the legacy detection reads as the old frame (imprint, nonzero)"; n = 1; want = $false; json = '{"nozzles":{"1":{"offset_x_mm":0.3,"offset_y_mm":0,"offset_source":"imprint top camera","calibrated":true}}}' },
    @{ name = "a calibration with no nozzle 1"; n = 1; want = $false; json = '{"offset_frame":"nozzle_1","nozzles":{"2":{"offset_x_mm":1.5,"offset_y_mm":-2}}}' },
    @{ name = "a calibration with an empty nozzles object"; n = 1; want = $false; json = '{"offset_frame":"nozzle_1","nozzles":{}}' },
    @{ name = "a calibration with no nozzles at all"; n = 1; want = $false; json = '{"offset_frame":"nozzle_1"}' }
)
foreach ($rc in $refCases) {
    $got = Test-NozzleXyReference (Ref-Json $rc.json) $rc.n
    $wantText = $(if ($rc.want) { "the reference" } else { "not the reference" })
    Check (($got -is [bool]) -and $got -eq $rc.want) ("(27) Test-NozzleXyReference: " + $rc.name + " is " + $wantText)
}
Check ((Test-NozzleXyReference $null 1) -eq $false) "(27) Test-NozzleXyReference: no calibration at all is not the reference"
Check ((Test-NozzleXyReference (Ref-Json '{"offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":0,"offset_y_mm":0}}}') 0) -eq $false) "(27) Test-NozzleXyReference: nozzle 0 is not the reference"

# (b) the place on the board, from the file: the three states, and the two cases that look like the reference and are not
Reset-Fixture
Set-CalibRef $false $false
$g1 = Get-NozzleBoardXy 1 300.0 50.0
Check ($g1.ok -eq $true -and $g1.offset_reference -eq $true -and $g1.offset_measured -eq $true -and [Math]::Abs([double]$g1.x - 310.0) -lt 1e-9 -and [Math]::Abs([double]$g1.y - 55.0) -lt 1e-9) "(27) Get-NozzleBoardXy: nozzle 1 with calibrated false is the reference, its offset counts as measured for old readers, and the place is G + top_link (310, 55)"
$g2f = Get-NozzleBoardXy 2 288.5 47.0
Check ($g2f.ok -eq $true -and $g2f.offset_reference -eq $false -and $g2f.offset_measured -eq $false -and [Math]::Abs([double]$g2f.x - 300.0) -lt 1e-9 -and [Math]::Abs([double]$g2f.y - 50.0) -lt 1e-9) "(27) Get-NozzleBoardXy: nozzle 2 with calibrated false is neither the reference nor measured (the factory state), and the place is unchanged (300, 50)"
Set-CalibRef $false $true
$g2m = Get-NozzleBoardXy 2 288.5 47.0
Check ($g2m.ok -eq $true -and $g2m.offset_reference -eq $false -and $g2m.offset_measured -eq $true -and [Math]::Abs([double]$g2m.x - 300.0) -lt 1e-9) "(27) Get-NozzleBoardXy: nozzle 2 with calibrated true is measured and not the reference"
Set-CalibRef $true $true
$g1c = Get-NozzleBoardXy 1 300.0 50.0
Check ($g1c.ok -eq $true -and $g1c.offset_reference -eq $true -and $g1c.offset_measured -eq $true -and [Math]::Abs([double]$g1c.x - 310.0) -lt 1e-9) "(27) Get-NozzleBoardXy: nozzle 1 with calibrated true is the reference all the same: the flag does not make or unmake it"
Set-CalibRef $false $false 0.4 0.0
$g1x = Get-NozzleBoardXy 1 300.0 50.0
Check ($g1x.ok -eq $true -and $g1x.offset_reference -eq $false -and $g1x.offset_measured -eq $false -and [Math]::Abs([double]$g1x.x - 310.4) -lt 1e-9 -and [Math]::Abs([double]$g1x.y - 55.0) -lt 1e-9) "(27) Get-NozzleBoardXy: a hand-edited nozzle 1 offset of 0.4 is not the reference and, not calibrated, not measured; its value is still used as written (X 310.4)"
Set-CalibRef $true $false 0.4 0.0
$g1xc = Get-NozzleBoardXy 1 300.0 50.0
Check ($g1xc.ok -eq $true -and $g1xc.offset_reference -eq $false -and $g1xc.offset_measured -eq $true) "(27) Get-NozzleBoardXy: the same nozzle 1 offset of 0.4 with calibrated true is measured by the flag as it always was, and still not the reference"
$legacy = [ordered]@{ version = 1; offset_frame = 'top_camera_legacy'; top_link = [ordered]@{ x_mm = 10.0; y_mm = 5.0 }; nozzles = [ordered]@{ '1' = [ordered]@{ offset_x_mm = 0.0; offset_y_mm = 0.0; calibrated = $false } } }
Write-TestText $calibFile ($legacy | ConvertTo-Json -Depth 6)
$gL = Get-NozzleBoardXy 1 300.0 50.0
Check ($gL.ok -eq $false -and $gL.code -eq "calibration_frame" -and $gL.offset_reference -eq $false -and $gL.offset_measured -eq $false) "(27) Get-NozzleBoardXy: the old top-camera frame keeps its calibration_frame refusal, and nozzle 1 is not called the reference there"

# (c) the tip preview's answer, over a taught pocket: the flags, and the sentence
Reset-Fixture
Set-Gantry 300.0 50.0
[void](Invoke-FeederTeach "3")
Set-CalibRef $false $false
Tip-Route @{ nozzle = "1"; id = "3" }
$pRef = $script:sent
Check ($null -ne $pRef -and $pRef.ok -eq $true -and $pRef.offset_reference -eq $true -and $pRef.offset_measured -eq $true -and $pRef.tip_predicted -eq $true) "(27) the preview for nozzle 1 (calibrated false): offset_reference true, offset_measured true (old readers), still a prediction"
Check ($null -ne $pRef -and [Math]::Abs([double]$pRef.gantry_target.x - 290.0) -lt 1e-9 -and [Math]::Abs([double]$pRef.gantry_target.y - 45.0) -lt 1e-9) "(27) ... and the target is the pocket less top_link, X 290, Y 45, as it was"
Check ($null -ne $pRef -and $pRef.message -like "*nozzle 1 is the reference nozzle*" -and $pRef.message -like "*offset is 0 by definition*" -and $pRef.message -like "*top_link alone*" -and $pRef.message -like "*predicted from nozzle-calibration.json*" -and $pRef.message -notlike "*not measured*") "(27) ... and the message says it is the reference nozzle, offset 0 by definition, resting on top_link alone, still predicted, and does not say 'not measured'"
Tip-Route @{ nozzle = "2"; id = "3" }
$pFac = $script:sent
Check ($null -ne $pFac -and $pFac.ok -eq $true -and $pFac.offset_reference -eq $false -and $pFac.offset_measured -eq $false) "(27) the preview for nozzle 2 (calibrated false): offset_reference false, offset_measured false: the factory state"
Check ($null -ne $pFac -and $pFac.message -like "*nozzle 2's offset is not measured*" -and $pFac.message -notlike "*reference nozzle*") "(27) ... and the message still says nozzle 2's offset is not measured, and names no reference"
Set-CalibRef $false $true
Tip-Route @{ nozzle = "2"; id = "3" }
$pMea = $script:sent
Check ($null -ne $pMea -and $pMea.ok -eq $true -and $pMea.offset_reference -eq $false -and $pMea.offset_measured -eq $true -and $pMea.message -notlike "*not measured*" -and $pMea.message -notlike "*reference nozzle*") "(27) the preview for nozzle 2 (calibrated true): offset_reference false, offset_measured true, and neither sentence"
Set-CalibRef $false $false
Tip-Route @{ nozzle = "1"; x = "310"; y = "55" }
$pRefXy = $script:sent
Check ($null -ne $pRefXy -and $pRefXy.ok -eq $true -and $pRefXy.point_kind -eq "point" -and $pRefXy.offset_reference -eq $true -and $pRefXy.offset_measured -eq $true -and [Math]::Abs([double]$pRefXy.gantry_target.x - 300.0) -lt 1e-9) "(27) the x and y form for nozzle 1 carries the same two flags (reference, measured)"
Set-CalibRef $false $false 0.4 0.0
Tip-Route @{ nozzle = "1"; id = "3" }
$pOdd = $script:sent
Check ($null -ne $pOdd -and $pOdd.ok -eq $true -and $pOdd.offset_reference -eq $false -and $pOdd.offset_measured -eq $false -and [Math]::Abs([double]$pOdd.gantry_target.x - 289.6) -lt 1e-9 -and $pOdd.message -like "*nozzle 1's offset is not measured*" -and $pOdd.message -notlike "*reference nozzle*") "(27) a hand-edited nozzle 1 offset of 0.4: not the reference, not measured, the 0.4 is used (X 289.6) and the message says the offset is not measured"
$legacyPrev = [ordered]@{ version = 1; offset_frame = 'top_camera_legacy'; top_link = [ordered]@{ x_mm = 10.0; y_mm = 5.0 }; nozzles = [ordered]@{ '1' = [ordered]@{ offset_x_mm = 0.0; offset_y_mm = 0.0; calibrated = $false } } }
Write-TestText $calibFile ($legacyPrev | ConvertTo-Json -Depth 6)
Tip-Route @{ nozzle = "1"; id = "3" }
$pLeg = Tip-Refusal
Check ($null -ne $pLeg -and $pLeg.code -eq "calibration_frame" -and $null -eq $pLeg.offset_reference -and $null -eq $pLeg.gantry_target) "(27) the old top-camera frame is still refused for nozzle 1: calibration_frame, with no target and no reference flag"
Set-CalibRef $false $false
$snapRef1 = Tip-Snapshot
Set-CalibRef $true $true
Check ((Tip-Unchanged $snapRef1 (Tip-Snapshot)) -eq $false) "(27) the snapshot sees a change to the calibration file, so the unchanged check below is a real one"
Set-CalibRef $false $false
$snapRef2 = Tip-Snapshot
Tip-Route @{ nozzle = "1"; id = "3" }
Tip-Route @{ nozzle = "2"; id = "3" }
Tip-Route @{ nozzle = "1"; x = "310"; y = "55" }
Check (Tip-Unchanged $snapRef2 (Tip-Snapshot)) "(27) previews of the three states move nothing, sync nothing, journal nothing and leave the four files byte for byte as they were"

# (d) a board touch records what the nozzle's place was, and the stored fields are unchanged: nozzle 1 is recorded as offset_measured true
Reset-Fixture
Set-CalibRef $false $false
Set-Gantry 300.0 50.0
Set-Nozzle 1 10.0
$bt1 = Invoke-BoardTouch "1" "J1"
$btRec1 = @((Read-Json $cycleFile).board.points)[0]
Check ($bt1.ok -and [Math]::Abs([double]$btRec1.x_mm - 310.0) -lt 1e-9 -and [Math]::Abs([double]$btRec1.y_mm - 55.0) -lt 1e-9 -and $btRec1.offset_measured -eq $true) "(27) nozzle 1's board touch (calibrated false) is recorded at X 310, Y 55 with offset_measured true: the reference's zero offset is not an unmeasured one"
Set-Gantry 288.5 47.0
Set-Nozzle 2 9.7
$bt2 = Invoke-BoardTouch "2" "J1"
$btRec2 = @((Read-Json $cycleFile).board.points)[1]
Check ($bt2.ok -and [Math]::Abs([double]$btRec2.x_mm - 300.0) -lt 1e-9 -and $btRec2.offset_measured -eq $false) "(27) nozzle 2's board touch (calibrated false) is recorded at X 300 with offset_measured false, as it always was"
Set-CalibRef $false $true
Set-Nozzle 2 9.7
$bt2m = Invoke-BoardTouch "2" "J1"
$btRec2m = @((Read-Json $cycleFile).board.points)[2]
Check ($bt2m.ok -and $btRec2m.offset_measured -eq $true) "(27) nozzle 2's board touch (calibrated true) is recorded with offset_measured true"
$btKeys = @($btRec1.PSObject.Properties.Name | Sort-Object)
Check (($btKeys -join ",") -eq "at,datum_id,depth_mm,job,nozzle,offset_measured,x_mm,y_mm") "(27) a stored board point has exactly its eight keys: nothing was added to the file for the reference (no offset_reference)"
$btAny = @((Read-Json $cycleFile).board.points | Where-Object { $_.PSObject.Properties.Name -contains 'offset_reference' })
Check ($btAny.Count -eq 0) "(27) no stored board point carries an offset_reference key"

# (d2) `calibrated` keeps its meaning: the bottom-camera FOCUS. Being the reference (nothing to measure in X/Y) does NOT make a nozzle's focus measured, so a tip
# taken from focus still refuses for an uncalibrated nozzle 1, whichever side of the pair it is on, and never imports the factory 600 as a depth.
Reset-Fixture
Set-CalibRef $false $true
[void](Invoke-TipSet "3" "touch")   # creates cycle.json with its defaults (the touch pair is missing, so nothing is stored), so the bytes below are a real file
$snapFocus = Tip-Snapshot
$tfr = Invoke-TipSet "2" "bottom_focus"
Check (-not $tfr.ok -and $tfr.code -eq "tip_focus_not_measured" -and $tfr.text -like "*nozzle 1 has no measured bottom-camera focus*") "(27) an uncalibrated nozzle 1 (the reference) as the other side of a bottom-focus tip is refused with tip_focus_not_measured, naming nozzle 1: being the reference does not make its focus measured"
Check (Tip-Unchanged $snapFocus (Tip-Snapshot)) "(27) ... and nothing was written: no tip for nozzle 2 was taken from the factory focus 600 (the four files are byte for byte as they were)"
Set-CalibRef $true $true
$tfok = Invoke-TipSet "2" "bottom_focus"
Check ($tfok.ok -eq $true -and $null -ne (Read-Json $cycleFile).tips.'2') "(27) the control: with nozzle 1 calibrated (focus measured) the same tip is taken, so the refusal above was the focus fact and nothing else"
Set-CalibRef $true $false
$tfn2 = Invoke-TipSet "2" "bottom_focus"
Check (-not $tfn2.ok -and $tfn2.code -eq "tip_focus_not_measured" -and $tfn2.text -like "*nozzle 2 has no measured bottom-camera focus*") "(27) ... and the other way round: nozzle 1 calibrated and nozzle 2 not is refused, naming nozzle 2 (nothing about nozzle 2 changed either)"

# (e) the rule lives in one place, says what it is not, and restates the residuals
$refAt = $src.IndexOf("function Test-NozzleXyReference", [System.StringComparison]::Ordinal)
$refHead = $src.Substring([Math]::Max(0, $refAt - 2200), [Math]::Min(2200, $refAt))
$refFn = [regex]::Match($src.Substring($refAt), '(?s)^function Test-NozzleXyReference.*?\r?\n\}').Value
Check ($refAt -gt 0 -and $refFn.Length -gt 150) "(27) Test-NozzleXyReference is found in the server"
Check ($refHead -match 'BY DEFINITION' -and $refHead -match '`calibrated`' -and $refHead -match 'bottom-camera FOCUS' -and $refHead -match 'top_link' -and $refHead -match 'single-channel' -and $refHead -match 'EDM' -and $refHead -match 'racking') "(27) its comment says it is a different fact from calibrated, that top_link is still unflagged, and restates the residuals"
# The rule's behaviour (nozzle 1 only, the nozzle_1 frame only, exactly 0 and 0 on EACH axis, the calibrated flag never consulted) is pinned by the cases of (a) and
# (b), not by the text of the function: a source-shape check would fail on a rewrite that keeps the behaviour. The one thing read from the text is that the function's
# CODE (its comment lines removed) never names the calibrated flag, which is the invariant the cases above cannot prove for a flag value nobody thought to try.
$refCode = (($refFn -split "\r?\n") | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n"
Check ($refCode -notmatch 'calibrated') "(27) the rule's code does not read the calibrated flag"

# =====================================================================================================================
# (28): H1 (2026-11-12) - ONE rule for «this feeder is taught»: x_mm AND y_mm both finite numbers (Test-FeederTaught). Before it, the visit, the
# go-to-feeder move, the tip preview and the pick depth tested x_mm ALONE, and [double]$null is 0, so a record with an X and no Y would have been
# visited at Y = 0. A record with one half loads (the shape allows null) and is refused AT USE, by name, with the half that is missing; a teach
# under a datum that can never recur carries a WARNING (frame_stable false), never a refusal.
# =====================================================================================================================

# (a) the rule on a table of records, as objects of both kinds the server meets (a parsed file's PSCustomObject, a new record's dictionary)
function New-H1Rec($x, $y, $src = $null) { return [pscustomobject]@{ x_mm = $x; y_mm = $y; xy_source = $src } }
$h1Rows = @(
    @{ n = "both numbers"; r = (New-H1Rec 120.5 44.25 "taught_topcam"); want = ""; ok = $true },
    @{ n = "both numbers, no xy_source at all (a restored or older record): xy_source is not part of the rule"; r = (New-H1Rec 120.5 44.25 $null); want = ""; ok = $true },
    @{ n = "both numbers, an empty xy_source"; r = (New-H1Rec 120.5 44.25 ""); want = ""; ok = $true },
    @{ n = "both zero (a pocket AT the origin is a position, 0 is a number)"; r = (New-H1Rec 0 0); want = ""; ok = $true },
    @{ n = "both whole numbers"; r = (New-H1Rec 300 50); want = ""; ok = $true },
    @{ n = "negative numbers"; r = (New-H1Rec (-3.5) (-0.25)); want = ""; ok = $true },
    @{ n = "X only"; r = (New-H1Rec 120.5 $null "taught_topcam"); want = "y"; ok = $false },
    @{ n = "Y only"; r = (New-H1Rec $null 44.25 "taught_topcam"); want = "x"; ok = $false },
    @{ n = "neither, with a source text (a source with no position is not a position)"; r = (New-H1Rec $null $null "taught_topcam"); want = "both"; ok = $false },
    @{ n = "neither"; r = (New-H1Rec $null $null); want = "both"; ok = $false },
    @{ n = "no record at all"; r = $null; want = "both"; ok = $false },
    @{ n = "X a string"; r = (New-H1Rec "120.5" 44.25); want = "x"; ok = $false },
    @{ n = "Y a string"; r = (New-H1Rec 120.5 "44.25"); want = "y"; ok = $false },
    @{ n = "X a boolean"; r = (New-H1Rec $true 44.25); want = "x"; ok = $false },
    @{ n = "X not a number (NaN)"; r = (New-H1Rec ([double]::NaN) 44.25); want = "x"; ok = $false },
    @{ n = "Y infinite"; r = (New-H1Rec 120.5 ([double]::PositiveInfinity)); want = "y"; ok = $false },
    @{ n = "X beyond any machine (above 1e6 mm)"; r = (New-H1Rec 2000000 44.25); want = "x"; ok = $false }
)
foreach ($row in $h1Rows) {
    Check ((Test-FeederTaught $row.r) -eq $row.ok -and (Get-FeederTaughtMissing $row.r) -ceq $row.want) ("(28) the rule on a record: " + $row.n + " is " + $(if ($row.ok) { "taught" } else { "not taught, missing «" + $row.want + "»" }))
}
$h1Dict = New-FeederRecord
Check ((Test-FeederTaught $h1Dict) -eq $false -and (Get-FeederTaughtMissing $h1Dict) -ceq "both") "(28) a blank new record (a dictionary, x_mm and y_mm null) is not taught"
$h1Dict.x_mm = 12.5; $h1Dict.y_mm = 7.0
Check ((Test-FeederTaught $h1Dict) -eq $true) "(28) the same dictionary with both numbers set is taught"
$h1Dict.y_mm = $null
Check ((Test-FeederTaught $h1Dict) -eq $false -and (Get-FeederTaughtMissing $h1Dict) -ceq "y") "(28) ... and with one half set again, not taught: it is missing Y"
Check ((Test-HistoryTaughtXy (New-H1Rec 1 2)) -eq $true -and (Test-HistoryTaughtXy (New-H1Rec 1 $null)) -eq $false -and (Test-HistoryTaughtXy $null) -eq $false) "(28) the history warnings ask the same rule (Test-HistoryTaughtXy)"
$h1Sum = Get-HistorySummary "feeders" ('{"feeders":{"1":{"x_mm":1,"y_mm":2},"2":{"x_mm":1},"3":{"y_mm":2},"4":{"x_mm":1,"y_mm":"2"},"5":{}}}' | ConvertFrom-Json)
Check ($h1Sum.feeders -eq 5 -and $h1Sum.taught -eq 1) "(28) the history summary counts only the feeder with both numbers as taught (5 records, 1 taught)"

# the shared table (scripts/fixtures/feeder_taught_cases.json): the page's twin (fdhTaughtMissing) is run against the same rows by scripts/test_teach_page.mjs, so the two cannot drift apart
$h1FixPath = Join-Path $PSScriptRoot "fixtures/feeder_taught_cases.json"
$h1Fix = [System.IO.File]::ReadAllText($h1FixPath, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
Check ($h1Fix.version -eq 1 -and @($h1Fix.cases).Count -ge 20 -and @($h1Fix.frame_cases).Count -ge 8) "(28) the shared table is read: version 1, $(@($h1Fix.cases).Count) records, $(@($h1Fix.frame_cases).Count) frames"
$h1FixBad = New-Object System.Collections.ArrayList
foreach ($fc in @($h1Fix.cases)) {
    $fcMiss = [string](Get-FeederTaughtMissing $fc.rec)
    $fcOk = [bool](Test-FeederTaught $fc.rec)
    if ($fcMiss -cne [string]$fc.missing -or $fcOk -ne ([string]$fc.missing -eq "")) { [void]$h1FixBad.Add($fc.name + " (got '" + $fcMiss + "')") }
}
Check ($h1FixBad.Count -eq 0) ("(28) every record of the shared table is judged as the table says (wrong: " + ($h1FixBad -join " | ") + ")")
$h1Miss = @($h1Fix.cases | ForEach-Object { [string]$_.missing } | Sort-Object -Unique)
Check (($h1Miss -join ",") -eq ",both,x,y") ("(28) the table covers taught, missing X, missing Y and neither (" + ($h1Miss -join ",") + ")")
$h1FrameBad = New-Object System.Collections.ArrayList
foreach ($ff in @($h1Fix.frame_cases)) {
    $ffNow = [bool](Test-FeederTeachFrameStable ([string]$ff.datum_source) ([string]$ff.datum_id))
    $ffNote = ((Get-FeederTeachFrameNote ([string]$ff.datum_source) ([string]$ff.datum_id)) -eq "")
    if ($ffNow -ne [bool]$ff.stable -or $ffNote -ne [bool]$ff.stable) { [void]$h1FrameBad.Add($ff.why) }
}
Check ($h1FrameBad.Count -eq 0) ("(28) every datum of the shared table is judged stable or not as the table says, and the teach's note is empty exactly when it is stable (wrong: " + ($h1FrameBad -join " | ") + ")")

# (b) the four routes' work, on records with one half: refused by name, with the half that is missing, and nothing moves or is written
$h1Json = '{"version": 1, "feeders": {"7": {"x_mm": 120.5, "xy_source": "taught_topcam"}, "8": {"y_mm": 44.25, "xy_source": "taught_topcam"}, "9": {"x_mm": 300.0, "y_mm": 50.0, "xy_source": "taught_topcam", "datum_id": "d0000000001", "datum_source": "mark"}}}'
function Set-H1Fixture {
    Reset-Fixture
    Write-TestText $feedersFile $h1Json
    Write-TestText $cycleFile '{"version": 1, "tips": {"2": {"delta_mm": -0.3, "source": "touch"}}}'
    Set-Nozzle 2 19.5
    Set-Gantry 300.0 50.0
}
Set-H1Fixture
$h1Snap = Tip-Snapshot
$h1Cases = @(
    @{ f = "7"; miss = "y"; word = "no taught Y" },
    @{ f = "8"; miss = "x"; word = "no taught X" }
)
foreach ($hc in $h1Cases) {
    $script:moveCalls.Clear()
    $v = Invoke-FeederVisit $hc.f
    Check (-not $v.ok -and $v.code -eq "feeder_not_taught" -and $v.missing -ceq $hc.miss -and $v.text -like ("Cycle data refused: feeder " + $hc.f + " has a taught*" + $hc.word + "*Nothing was written.") -and $script:moveCalls.Count -eq 0) ("(28) a visit to feeder " + $hc.f + " (half a position) is refused as feeder_not_taught, names the missing " + $hc.miss.ToUpper() + ", and sends no move")
    $v2 = Invoke-FeederDepth $hc.f "2"
    Check (-not $v2.ok -and $v2.code -eq "feeder_not_taught" -and $v2.missing -ceq $hc.miss -and $v2.text -like "*so that the nozzle can be checked over its pocket*") ("(28) a pick depth for feeder " + $hc.f + " (half a position) is refused as feeder_not_taught with the missing half named, and the depth text keeps its tail")
    $v3 = Invoke-NozzleGoFeeder "1" $hc.f
    Check (-not $v3.ok -and $v3.code -eq "feeder_not_taught" -and $v3.missing -ceq $hc.miss -and $v3.text -notlike "Cycle data refused*" -and $script:moveCalls.Count -eq 0) ("(28) the move of nozzle 1 to feeder " + $hc.f + " (half a position) is refused as feeder_not_taught with the missing half named, and sends no move")
    $v4 = Invoke-TipPreview "1" $hc.f $null $null
    Check (-not $v4.ok -and $v4.code -eq "feeder_not_taught" -and $v4.missing -ceq $hc.miss -and $null -eq $v4.preview) ("(28) the tip preview of feeder " + $hc.f + " (half a position) is refused as feeder_not_taught with the missing half named, and carries no preview (so no gantry target at Y = 0)")
}
$h1After = Tip-Snapshot
Check ((Same-Bytes $h1Snap.feeders $h1After.feeders) -and (Same-Bytes $h1Snap.cycle $h1After.cycle) -and (Same-Bytes $h1Snap.calib $h1After.calib) -and (Same-Bytes $h1Snap.state $h1After.state) -and $script:moveCalls.Count -eq 0 -and $h1Snap.zmcExecs -eq $h1After.zmcExecs -and $h1Snap.journalled -eq $h1After.journalled) "(28) ... and the eight refusals (both halves) wrote nothing, sent the ZMC nothing and moved nothing: the four files are byte for byte as they were"
# the same four, no record at all, and a blank record: missing «both», the sentence the page always had
$v5 = Invoke-FeederVisit "4"
Check (-not $v5.ok -and $v5.code -eq "feeder_not_taught" -and $v5.missing -ceq "both" -and $v5.text -eq "Cycle data refused: feeder 4 has no taught position yet - teach it first. Nothing was written.") "(28) a feeder with no record is refused with the sentence it always had, and missing «both»"
$v6 = Invoke-NozzleGoFeeder "1" "4"
Check (-not $v6.ok -and $v6.code -eq "feeder_not_taught" -and $v6.missing -ceq "both" -and $v6.text -eq "feeder 4 has no taught position yet - teach it first") "(28) the nozzle move to a feeder with no record keeps its plain sentence (it never said «Cycle data refused»), with missing «both»"
# the control: a feeder with both numbers is not refused by the rule, on the same four
$script:moveCalls.Clear()
$v7 = Invoke-FeederVisit "9"
Check ($v7.ok -and $script:moveCalls.Count -eq 1) "(28) the control: feeder 9 (both numbers) is visited, so the refusals above were the rule and nothing else"
$v8 = Invoke-TipPreview "1" "9" $null $null
Check ($v8.ok -and $null -ne $v8.preview) "(28) ... and previewed"
$script:moveCalls.Clear()
$v9 = Invoke-NozzleGoFeeder "1" "9"
Check ($v9.ok -and $script:moveCalls.Count -eq 1) "(28) ... and the nozzle moves to it"

# (c) the routes answer `missing` beside the code (Send-Refusal's extra), and only for this refusal
Set-H1Fixture
Invoke-CycleRoute "/api/feeder/visit" "POST" @{ id = "7" }
Check ($null -ne $script:refusal -and $script:refusal.code -eq "feeder_not_taught" -and $null -ne $script:refusal.extra -and $script:refusal.extra.missing -ceq "y") "(28) POST /api/feeder/visit answers a half record with its code and missing «y»"
Invoke-CycleRoute "/api/feeder/depth" "POST" @{ id = "8"; nozzle = "2" }
Check ($null -ne $script:refusal -and $script:refusal.code -eq "feeder_not_taught" -and $script:refusal.extra.missing -ceq "x") "(28) POST /api/feeder/depth answers a half record with its code and missing «x»"
Invoke-CycleRoute "/api/nozzle/go-feeder" "POST" @{ nozzle = "1"; id = "7" }
Check ($null -ne $script:refusal -and $script:refusal.code -eq "feeder_not_taught" -and $script:refusal.extra.missing -ceq "y") "(28) POST /api/nozzle/go-feeder answers a half record with its code and missing «y»"
Tip-Route @{ nozzle = "1"; id = "8" }
$h1Tp = Tip-Refusal
Check ($null -ne $h1Tp -and $h1Tp.code -eq "feeder_not_taught" -and $h1Tp.missing -ceq "x" -and $h1Tp.motion -eq $false -and $h1Tp.written -eq $false) "(28) GET /api/nozzle/tip-preview answers a half record with its code and missing «x», and still motion false, written false"
Invoke-CycleRoute "/api/feeder/visit" "POST" @{ id = "abc" }
Check ($null -ne $script:refusal -and $script:refusal.code -eq "feeder_id" -and $null -eq $script:refusal.extra) "(28) a refusal of another kind (feeder_id) carries no extra: only feeder_not_taught adds «missing»"
Tip-Route @{ nozzle = "1"; id = "abc" }
$h1Tp2 = Tip-Refusal
Check ($null -ne $h1Tp2 -and $h1Tp2.code -eq "feeder_id" -and -not $h1Tp2.ContainsKey('missing')) "(28) ... and the tip preview's other refusals carry no «missing» either"

# (d) a half record loads and restores (it is refused at USE, not at load): the shape check accepts it, and the feeders view lists it as not taught
Set-H1Fixture
$h1Read = Get-FeedersFileState
Check ($h1Read.problem -eq "" -and $null -ne $h1Read.data.feeders['7'] -and $null -ne $h1Read.data.feeders['8']) "(28) a feeders.json with half records is read without a problem (Test-FeederRecordShape is unchanged: no refusal at load or restore)"
Check ((Test-FeedersShape ('{"version": 1, "feeders": {"7": {"x_mm": 120.5, "y_mm": null}}}' | ConvertFrom-Json)) -eq "") "(28) Test-FeedersShape accepts an X with a null Y"

# (e) a teach under a datum that can never recur: a WARNING in the answer, in the journal and on the route; it refuses nothing and the point is saved
Reset-Fixture
Check ($machineState.datum_source -eq "mark") "(28) the fixture's datum is a mark (it can never recur)"
$tm = Invoke-FeederTeach "3"
Check ($tm.ok -and $tm.frame_stable -eq $false -and $tm.frame_note -like "Warning:*cannot recur (mark, id d0000000001)*" -and $tm.frame_note -like "*taught again*Nothing was refused*") "(28) a teach under a mark is saved and answers frame_stable false with a sentence naming the datum"
Check ($null -ne (Read-Json $feedersFile).feeders.'3'.x_mm -and (Read-Json $feedersFile).feeders.'3'.datum_id -eq "d0000000001") "(28) ... and the point is written as it always was, under that datum"
$tmj = @($script:jlog | Where-Object { $_.kind -eq "feeder.taught" })
Check ($tmj.Count -eq 1 -and $tmj[0].data.frame_stable -eq $false -and $tmj[0].data.datum_source -eq "mark") "(28) the existing feeder.taught event carries frame_stable false (no new event)"
Check (@($script:jlog | Where-Object { $_.kind -eq "config.changed" }).Count -eq 1) "(28) ... and config.changed is still written once"
$script:jlog.Clear()
Invoke-CycleRoute "/api/feeder/teach" "POST" @{ id = "4" }
Check ($null -ne $script:sent -and $script:sent.success -eq $true -and $script:sent.frame_stable -eq $false -and [string]$script:sent.frame_note -like "Warning:*") "(28) POST /api/feeder/teach answers success with frame_stable false and the sentence"
$machineState.datum_source = "corner_manual"; $machineState.datum_id = "c0000000002"
$script:switchHome = $false
$tc = Invoke-FeederTeach "5"
Check ($tc.ok -and $tc.frame_stable -eq $false -and $tc.frame_note -like "*corner_manual*") "(28) a teach under a corner reference warns the same way (home switches not available: still allowed, still not refused)"
$machineState.datum_source = "switch_home"; $machineState.datum_id = "sh-0123456789"
$script:jlog.Clear()
$ts = Invoke-FeederTeach "6"
Check ($ts.ok -and $ts.frame_stable -eq $true -and $ts.frame_note -eq "") "(28) a teach under a home-switch datum with a stable id answers frame_stable true and no sentence"
$tsj = @($script:jlog | Where-Object { $_.kind -eq "feeder.taught" })
Check ($tsj.Count -eq 1 -and $tsj[0].data.frame_stable -eq $true) "(28) ... and journals frame_stable true"
$machineState.datum_source = "switch_home"; $machineState.datum_id = "a1b2c3d4e5f6"
$tl = Invoke-FeederTeach "7"
Check ($tl.ok -and $tl.frame_stable -eq $false) "(28) a home-switch datum that carries a legacy random id (unsigned) is not a stable frame either"
# ... and its sentence says what is TRUE of it: Get-DatumFrameVerdict takes such a record as the same frame and shows it unsigned (same_unsigned), so the note may not say it will be shown in another frame
$verdictLegacy = Get-DatumFrameVerdict "a1b2c3d4e5f6" "switch_home" "sh-0123456789" "switch_home"
Check ($verdictLegacy.same -eq $true -and $verdictLegacy.how -eq "same_unsigned") "(28) the shared frame verdict takes a legacy-id home-switch record as the SAME frame, unsigned (what the legacy note must not contradict)"
Check ($tl.frame_note -like "Warning:*a1b2c3d4e5f6*not a stable signature*" -and $tl.frame_note -like "*taken as the same frame and shown as unsigned*" -and $tl.frame_note -like "*Nothing was refused and nothing was shifted.*" -and $tl.frame_note -notlike "*cannot recur*" -and $tl.frame_note -notlike "*another frame*") "(28) the legacy-id note says the id is the problem, that the point is taken as the same frame and shown as unsigned, and not that it will be shown as another frame or that the datum cannot recur"
Check ((Get-FeederTeachFrameNote "" "x1") -like "Warning:*cannot recur (unknown source, id x1)*") "(28) a datum with no source is named «unknown source» in the note, never left blank"
Check ((Get-FeederTeachFrameNote "mark" "") -like "*(mark, id )*" -and (Get-FeederTeachFrameNote "mark" "sh-0123456789") -like "*cannot recur (mark, id sh-0123456789)*") "(28) a mark never recurs, whatever its id looks like: an «sh-» id under another source gets the generic note"
Invoke-CycleRoute "/api/feeder/teach" "POST" @{ id = "abc" }
Check ($null -ne $script:refusal -and $script:refusal.code -eq "feeder_id") "(28) a refused teach is still refused as before, with no frame_stable"
# the (source, id) pairs the predicate is asked about: stable only for a home-switch datum with a stable id, the id half being the same predicate Get-DatumFrameVerdict reads
$idRows = @(
    @("switch_home", "sh-0123456789", $true), @("mark", "d0000000001", $false), @("corner_manual", "c0000000002", $false), @("switch_home", "a1b2c3d4e5f6", $false),
    @("switch_home", "", $false), @("", "", $false), @("", "sh-0123456789", $false), @("mark", "sh-0123456789", $false), @("switch_home", "SH-0123456789", $false), @("switch_home", "xsh-0123456789", $false), @("Switch_Home", "sh-0123456789", $false)
)
$idOk = $true
$idBad = New-Object System.Collections.ArrayList
foreach ($ir in $idRows) {
    $stableNow = [bool](Test-FeederTeachFrameStable ([string]$ir[0]) ([string]$ir[1]))
    $noteEmpty = ((Get-FeederTeachFrameNote ([string]$ir[0]) ([string]$ir[1])) -eq "")
    if ($stableNow -ne [bool]$ir[2] -or $noteEmpty -ne $stableNow) { $idOk = $false; [void]$idBad.Add(([string]$ir[0] + "/" + [string]$ir[1])) }
}
Check $idOk ("(28) the frame is stable exactly for a switch_home datum with a stable id, and the teach's note is empty exactly then (wrong: " + ($idBad -join ", ") + ")")
$stFn = [regex]::Match($secFnText, '(?s)function Test-FeederTeachFrameStable.*?\r?\n\}').Value
$noteFn = [regex]::Match($secFnText, '(?s)function Get-FeederTeachFrameNote.*?\r?\n\}').Value
$teachFn = [regex]::Match($secFnText, '(?s)function Invoke-FeederTeach.*?\r?\n\}').Value
Check ($stFn.Length -gt 80 -and $stFn -match 'Test-DatumIdStable' -and $stFn -match 'switch_home' -and $stFn -notmatch "sh-") "(28) the stability predicate asks Test-DatumIdStable (the one Get-DatumFrameVerdict asks) and holds no copy of its prefix test"
Check ($noteFn.Length -gt 100 -and $noteFn -match 'Test-FeederTeachFrameStable' -and $noteFn -notmatch "sh-") "(28) the note asks the stability predicate and holds no copy of the prefix test"
Check ($teachFn -match 'Test-FeederTeachFrameStable' -and $teachFn -match 'Get-FeederTeachFrameNote' -and $teachFn -notmatch "'sh-'|`"sh-`"|-like 'sh") "(28) Invoke-FeederTeach asks the same predicate and the same note, with no copy of the prefix test"
Check ($teachFn -notmatch 'throw|Remove-Item|exit\b' -and $teachFn -match 'frame_stable = \$frameStable' -and $teachFn -match '\$ok\.frame_stable') "(28) the teach reports the flag in the journal event and in its result, and refuses nothing because of it"

# (f) the rule is one function and nothing else tests a feeder's x_mm against null; the helpers restate the residuals
$allCode = (@($src -split "`n") | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n"
Check ($allCode -notmatch '\$null -(eq|ne) \$\w+\.(x_mm|y_mm)\b') "(28) no line of the server tests a record's x_mm or y_mm against null by hand any more"
$ruleAt = $src.IndexOf("function Get-FeederTaughtMissing", [System.StringComparison]::Ordinal)
$ruleHead = $src.Substring([Math]::Max(0, $ruleAt - 2200), [Math]::Min(2200, $ruleAt))
Check ($ruleAt -gt 0 -and $ruleHead -match 'ONE rule' -and $ruleHead -match 'xy_source is NOT part' -and $ruleHead -match 'refused AT USE' -and $ruleHead -match 'single-channel' -and $ruleHead -match 'EDM' -and $ruleHead -match 'racking' -and $ruleHead -match 'Not a safety function') "(28) the rule's comment says what it is, that xy_source is not part of it, that a half record is refused at use, and restates the residuals"
Check ($faKeys -contains 'feeder_not_taught') "(28) the page has a Persian sentence for the refusal code (REFUSAL_CODE_FA)"

# =====================================================================================================================
# Clean up, and the verdict
# =====================================================================================================================
Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
"checks: $total"
"failures: $fails"
if ($fails -gt 0) { exit 1 }
