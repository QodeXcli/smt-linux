# Offline test of nozzle-calibration.json in webui-server.ps1: /api/calibration/get, /save,
# /apply-offsets, /seed-from-factory, /set-cam-center and /move-to-bottom-cam, the one-time
# move of an old top-camera-frame file into the nozzle_1 frame, Set-Datum's datum_id, the R
# bookkeeping of /api/head/r and /api/nozzle/rotate-deg, and the zero-pulse and not-a-number
# rules of /api/moveto. Moves nothing and opens no socket: the controller and both UDP links are
# replaced by recorders, and the calibration file lives in a temporary folder.
#
# It parses the server, takes its REAL calibration functions, Set-Datum and the REAL handler
# bodies, and runs them against fake requests.
#
#   pwsh -NoProfile -File scripts/test_calibration_file.ps1
param([string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"))
$ErrorActionPreference = 'Stop'
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Server, [ref]$tokens, [ref]$errs)
$top = $ast.EndBlock.Statements
# Every top-level function of the server is loaded, as scripts/test_head_commands.ps1 does. The step 12 functions the
# routes call (the arm and STOP gates, Get-NozzleRGate, Start-GantryMoveTo and its reads) are then the server's own,
# and the stubs below replace only the controller, the links and the clock's waits.
$defs = ($top | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$stateNames = 'cal', 'gantryCfg', 'homingCfg', 'headCfg', 'motionCfg', 'motionLevels', 'motionLimits', 'nozzleLetters',
    'factoryNozzleOffsetsX', 'factoryNozzleOffsetsY', 'machineState'
$stateNames += 'script:boardInit', 'script:boardInitGraceMs', 'script:gantrySilentMs', 'script:streamRecorded', 'script:stateSaved', 'script:jsonAtomicBeforeSwap'  # plan step 9: the supervision and state-file state (webui-server.ps1)
$stateNames += 'script:calibBeforeFlush', 'script:calibBeforeSwap', 'script:fsFlushToDisk', 'script:calibLastFlush'  # H2 (2026-11-11): the calibration write's test seams, its flush probe and its flush record
$state = ($top | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $stateNames -contains $_.Left.VariablePath.UserPath } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$init = ($top | Where-Object { $_ -is [System.Management.Automation.Language.ForStatementAst] -and $_.Extent.Text -like '*machineState.valves*' } | ForEach-Object { $_.Extent.Text }) -join "`n"
function Get-Body([string]$path) {
    $if = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -like "`$urlPath -eq `"$path`"*" }, $true) | Select-Object -First 1
    if (-not $if) { throw "handler $path not found" }
    $b = $if.Clauses[0].Item2.Extent.Text
    return $b.Substring(1, $b.Length - 2)
}
$getBody = Get-Body "/api/calibration/get"
$saveBody = Get-Body "/api/calibration/save"
$applyBody = Get-Body "/api/calibration/apply-offsets"
$seedBody = Get-Body "/api/calibration/seed-from-factory"
$camCenterBody = Get-Body "/api/calibration/set-cam-center"
$bottomCamBody = Get-Body "/api/calibration/move-to-bottom-cam"
$headRBody = Get-Body "/api/head/r"
$rotateBody = Get-Body "/api/nozzle/rotate-deg"
$movetoBody = Get-Body "/api/moveto"

$GantryIp = "192.168.1.116"; $HeadIp = "192.168.2.116"; $ZmcIp = "192.168.0.11"
$controllerConnected = $true; $zmcHandle = [IntPtr]1
. ([scriptblock]::Create($defs))
. ([scriptblock]::Create($state))
. ([scriptblock]::Create($init))

$dir = Join-Path ([System.IO.Path]::GetTempPath()) ("calibtest-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $dir | Out-Null
$calibFile = Join-Path $dir "nozzle-calibration.json"
$bakFile = $calibFile + ".bak"
$tmpFile = $calibFile + ".tmp"
$legacyCopy = Join-Path $dir "nozzle-calibration.top_camera_legacy.json"

# Recorders in place of the controller and the two vendor boards.
$script:sent = New-Object System.Collections.ArrayList
# The position reads are answered from the machine's own counters (X = -500 pulses/mm, Y = +500), so a move to the state's
# position is a zero move, and both axes read idle, as on the machine. Every other command answers 0 and is recorded.
function Zmc-Exec([string]$c) {
    $script:zmcLastRc = 0
    if ($c -eq "?DPOS(0)") { return [string][long][Math]::Round(-1.0 * [double]$machineState.x * 500.0) }
    if ($c -eq "?DPOS(1)") { return [string][long][Math]::Round([double]$machineState.y * 500.0) }
    if ($c -like "?IDLE(*") { return "-1" }
    [void]$script:sent.Add($c); return ""
}
# $script:headUdpOk = $false stands for a datagram this host could not send.
$script:headUdpOk = $true
function Send-Head-Udp([string]$c) { if (-not $script:headUdpOk) { return $false }; [void]$script:sent.Add("HEAD:$c"); return $true }
function Send-Gantry-Udp([string]$c) { [void]$script:sent.Add("GANTRY:$c"); return $true }
function Set-GantryCounters([int]$px, [int]$py) { [void]$script:sent.Add("COUNTERS:$px,$py"); return $true }
function Set-GantryProfile([int]$axis, [double]$capMmS = 0) { [void]$script:sent.Add("PROFILE:$axis") }
function Sync-Hardware-State { }
function Wait-AxesIdle([int]$timeoutMs) { return $true }
# The bottom-camera move waits with STOP served (production-cycle plan step 6); here the gantry arrives.
function Wait-GantryServingStop([int]$timeoutMs, [string]$busy, [string]$what) { $script:idleWaitOutcome = "idle"; return "" }
# The move checks for a STOP before the light and before the nozzle moves (production-cycle plan step 7); none arrives here.
function Test-StopRequested { return $false }
function Get-HeadBoardProblem { return "" }
function Enter-SafeState([string]$reason) { [void]$script:sent.Add("SAFE:$reason") }
function Test-GantryReady { return $true }
function Test-Armed { return $true }
# The step 12 gates (Get-ArmedRefusal, Get-GantryReadyProblem) read the machine's own flags, not the stubs above.
$machineState.armed = $true; $machineState.gantry_enabled = $true
function Test-HeadReachable { return $true }

$script:result = $null
function Send-Json($o) { $script:result = $o }
function Send-Refusal([string]$m, [string]$code = "") { $script:result = @{ error = $m; code = $code } }
# The handler runs dot-sourced in this function's scope, so the parameters carry names no
# handler uses: a typed parameter would type-constrain a handler variable of the same name.
function Invoke-Handler([string]$handlerText, [hashtable]$handlerQuery = @{}, [string]$handlerJson = "") {
    $handlerBytes = [System.Text.Encoding]::UTF8.GetBytes($handlerJson)
    $script:request = [pscustomobject]@{ InputStream = (New-Object System.IO.MemoryStream(, $handlerBytes)); QueryString = $handlerQuery }
    $script:result = $null
    $null = foreach ($handlerOnce in 1) { . ([scriptblock]::Create($handlerText)) }
    return $script:result
}
function Get-FileText([string]$p) { return [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8) }
function Get-FileHash64([string]$p) { if (-not (Test-Path -LiteralPath $p)) { return "" }; return [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($p)) }
function Test-NoBom([string]$p) { $b = [System.IO.File]::ReadAllBytes($p); return -not ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) }
function Read-Json([string]$p) { return (Get-FileText $p | ConvertFrom-Json) }
# H2 (2026-11-11): data-history beside the file is cleared too. A write of the file copies the one it replaces into data-history/nozzle-calibration.json/, and the reader now
# counts a version there (and a kept .unreadable copy) as a copy beside a MISSING file, so a fixture that deletes the file to start from nothing must delete those as well.
$histRoot = Join-Path $dir "data-history"
function Reset-Files {
    foreach ($f in @($calibFile, $bakFile, $tmpFile, ($calibFile + ".restore.tmp"), $legacyCopy)) { if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force } }
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -Force -Filter "nozzle-calibration.json.unreadable*")) { Remove-Item -LiteralPath $f.FullName -Force }
    if (Test-Path -LiteralPath $histRoot) { Remove-Item -LiteralPath $histRoot -Recurse -Force }
}
function Near([double]$a, [double]$b) { return [Math]::Abs($a - $b) -lt 1e-9 }
# A file the old server and page would have written: BOM (Encoding.UTF8), the imprint in
# nozzle 1's offset, nozzle 3 centred over the bottom camera in the top-camera frame.
# The factory source text carries Chinese; taken from the server so this file stays ASCII
# (Windows PowerShell 5.1 reads a script without a BOM in the ANSI code page).
$chinese = Get-FactoryOffsetSource 3
function New-LegacyFile {
    $noz = [ordered]@{}
    for ($i = 1; $i -le 8; $i++) {
        $noz["$i"] = [ordered]@{ id = $i; letter = $nozzleLetters[$i]; offset_x_mm = [double]$factoryNozzleOffsetsX[$i]; offset_y_mm = [double]$factoryNozzleOffsetsY[$i]; wobble_um = $null; wobble_phase_deg = $null; focus_z_steps = 600; tip_type = "unknown"; offset_source = $chinese; calibrated = $false; certified_0201 = $false; last_cal = $null }
    }
    $noz["1"].offset_x_mm = 12.5; $noz["1"].offset_y_mm = -3.25; $noz["1"].offset_source = "imprint, top camera 2026-10-17T10:00"; $noz["1"].calibrated = $true
    $noz["3"].offset_x_mm = 56.7; $noz["3"].offset_y_mm = -3.05; $noz["3"].offset_source = "bottom camera 2026-10-17T10:30"; $noz["3"].calibrated = $true
    $d = [ordered]@{ bottom_camera_center = [ordered]@{ x_mm = 300.0; y_mm = 100.0; set_by_operator = $true }; nozzles = $noz; last_updated = "2026-10-17T10:31:00" }
    [System.IO.File]::WriteAllText($calibFile, ($d | ConvertTo-Json -Depth 6), [System.Text.Encoding]::UTF8)
}

$fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}

# --- the server file itself ------------------------------------------------------------
Check ($errs.Count -eq 0) "webui-server.ps1 parses with 0 errors ([Parser]::ParseFile)"
$srvBytes = [System.IO.File]::ReadAllBytes((Resolve-Path $Server))
Check ($srvBytes[0] -eq 0xEF -and $srvBytes[1] -eq 0xBB -and $srvBytes[2] -eq 0xBF -and ($srvBytes -notcontains 13)) "webui-server.ps1 keeps its UTF-8 BOM and LF line endings"
Check ($machineState.ContainsKey("datum_id") -and $machineState.ContainsKey("datum_at") -and $null -eq $machineState.datum_id) "the machine state starts with datum_id and datum_at, both empty"
Check ($machineState.r_steps -is [hashtable] -and $machineState.r_steps["r_1"] -eq 0 -and $machineState.r_steps.Count -eq $headCfg.nozzle_count) "r_steps starts at 0 for every fitted nozzle"

# --- get on a missing file: seeds, as before --------------------------------------------
Reset-Files
$r = Invoke-Handler $getBody
$f = Read-Json $calibFile
Check (-not $r.error -and $f.offset_frame -eq "nozzle_1" -and (Near $f.nozzles."2".offset_x_mm 22.25) -and $f.nozzles."1".offset_x_mm -eq 0 -and $f.nozzles."2".calibrated -eq $false -and @($f.nozzles.PSObject.Properties).Count -eq $headCfg.nozzle_count) "get with no file writes the factory seeds, in the nozzle_1 frame, nothing calibrated"
Check ((Test-NoBom $calibFile) -and -not (Test-Path ($calibFile + ".tmp")) -and -not (Test-Path $bakFile)) "the seeds are written UTF-8 without BOM, no .tmp left, no .bak (nothing to keep)"
Check ($f.nozzles."2".offset_source -eq $chinese) "non-ASCII text survives the write and the read"

# --- save -------------------------------------------------------------------------------
$before = Get-FileHash64 $calibFile
$r = Invoke-Handler $saveBody @{} '{"nozzles": {"1": {"offset_x_mm": 0'
Check ($r.error -eq "Calibration not saved: not valid calibration JSON" -and (Get-FileHash64 $calibFile) -eq $before -and -not (Test-Path $bakFile)) "save with invalid JSON is refused and the file stays byte-identical"
$r = Invoke-Handler $saveBody @{} '{"bottom_camera_center": {"x_mm": 1, "y_mm": 2}}'
Check ($r.error -eq "Calibration not saved: not valid calibration JSON" -and (Get-FileHash64 $calibFile) -eq $before) "save without nozzles is refused and the file stays byte-identical"
$r = Invoke-Handler $saveBody @{} '{"offset_frame": "somewhere", "nozzles": {"1": {"offset_x_mm": 0, "offset_y_mm": 0}}}'
Check ($r.error -like "Calibration not saved: not valid calibration JSON*" -and (Get-FileHash64 $calibFile) -eq $before) "save in an unknown frame is refused"

$c = Read-Json $calibFile
$c.nozzles."1".offset_x_mm = 0.4
$r = Invoke-Handler $saveBody @{} ($c | ConvertTo-Json -Depth 8)
Check ($r.error -eq "Calibration not saved: nozzle 1 offset must be 0 - the imprint goes to top_link" -and (Get-FileHash64 $calibFile) -eq $before) "save with a nonzero nozzle-1 offset in the nozzle_1 frame is refused"

$c = Read-Json $calibFile
$c.nozzles."4".offset_x_mm = 66.321
$c.nozzles."4".calibrated = $true
$oldText = Get-FileText $calibFile
$r = Invoke-Handler $saveBody @{} ($c | ConvertTo-Json -Depth 8)
$f = Read-Json $calibFile
Check ($r.success -and (Near $f.nozzles."4".offset_x_mm 66.321) -and $f.nozzles."4".calibrated -eq $true -and (Get-FileHash64 $bakFile) -eq $before -and (Get-FileText $bakFile) -eq $oldText) "a valid save writes the file, and .bak equals the old file"
Check ((Test-NoBom $calibFile) -and -not (Test-Path ($calibFile + ".tmp"))) "the saved file is UTF-8 without BOM and no .tmp is left"

# --- get on a file that is there but cannot be read --------------------------------------
Reset-Files
[System.IO.File]::WriteAllText($calibFile, '{"nozzles": {"1": {"offset_x_mm": 0.0, "offset_y_mm"', (New-Object System.Text.UTF8Encoding($false)))
$broken = Get-FileHash64 $calibFile
$r = Invoke-Handler $getBody
Check ($r.error -eq "Calibration file unreadable - not replaced; there is no nozzle-calibration.json.bak to go back to" -and (Get-FileHash64 $calibFile) -eq $broken -and -not (Test-Path $bakFile)) "get on an unreadable file with no .bak refuses, says so, and writes nothing"
[System.IO.File]::WriteAllText($bakFile, '{"nozzles": {}}', (New-Object System.Text.UTF8Encoding($false)))
$bakBefore = Get-FileHash64 $bakFile
$r = Invoke-Handler $getBody
Check ($r.error -eq "Calibration file unreadable - not replaced; the previous copy is nozzle-calibration.json.bak" -and (Get-FileHash64 $calibFile) -eq $broken -and (Get-FileHash64 $bakFile) -eq $bakBefore) "get on an unreadable file refuses, leaves it untouched and writes no seeds"
[System.IO.File]::WriteAllText($calibFile, '', (New-Object System.Text.UTF8Encoding($false)))
$r = Invoke-Handler $getBody
Check ($r.error -like "Calibration file unreadable*" -and (Get-FileText $calibFile) -eq "") "an empty file is refused too, not seeded over"

# A save over an unreadable file keeps the unreadable copy apart and leaves the good .bak alone.
[System.IO.File]::WriteAllText($calibFile, 'garbage {', (New-Object System.Text.UTF8Encoding($false)))
$r = Invoke-Handler $saveBody @{} '{"offset_frame": "nozzle_1", "nozzles": {"1": {"offset_x_mm": 0, "offset_y_mm": 0}}}'
Check ($r.success -and (Get-FileHash64 $bakFile) -eq $bakBefore -and (Get-FileText ($calibFile + ".unreadable")) -eq 'garbage {') "a save over an unreadable file keeps it as .unreadable and never overwrites the good .bak"

foreach ($h in @(@("seed-from-factory", $seedBody), @("set-cam-center", $camCenterBody), @("move-to-bottom-cam", $bottomCamBody))) {
    [System.IO.File]::WriteAllText($calibFile, 'garbage {', (New-Object System.Text.UTF8Encoding($false)))
    $machineState.datum_set = $true
    $r = Invoke-Handler $h[1] @{ nozzle = "1" }
    Check ($r.error -like "Calibration file unreadable*" -and (Get-FileText $calibFile) -eq 'garbage {') ($h[0] + " refuses an unreadable file and leaves it as it was")
}

# --- a missing file with a .bak or .tmp beside it: refused, never seeded -------------------
foreach ($left in @($bakFile, $tmpFile)) {
    Reset-Files
    $leftText = '{"offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":0,"offset_y_mm":0},"3":{"offset_x_mm":44.4444,"offset_y_mm":0.1}}}'
    [System.IO.File]::WriteAllText($left, $leftText, (New-Object System.Text.UTF8Encoding($false)))
    $name = Split-Path -Leaf $left
    $r = Invoke-Handler $getBody
    Check ($r.error -eq ("Calibration file missing - not seeded; " + $name + " is there - copy it back to nozzle-calibration.json") -and -not (Test-Path $calibFile) -and (Get-FileText $left) -eq $leftText) ("get with the file missing but " + $name + " there refuses, seeds nothing and leaves " + $name + " as it was")
    $r = Invoke-Handler $saveBody @{} '{"offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":0,"offset_y_mm":0}}}'
    Check ($r.error -like "Calibration not saved: Calibration file missing - not seeded*" -and -not (Test-Path $calibFile) -and (Get-FileText $left) -eq $leftText) ("save with the file missing but " + $name + " there refuses and writes nothing")
    $r = Invoke-Handler $applyBody @{} '{"record_id":"nozzle_axes-1","offset_frame":"nozzle_1","nozzles":{"3":{"offset_x_mm":44.25,"offset_y_mm":0.19,"focus_z_steps":640}}}'
    Check ($r.error -like "Offsets not applied: Calibration file missing - not seeded*" -and -not (Test-Path $calibFile) -and (Get-FileText $left) -eq $leftText) ("apply-offsets with the file missing but " + $name + " there refuses and writes nothing")
    $machineState.datum_set = $true
    foreach ($h in @(@("seed-from-factory", $seedBody), @("set-cam-center", $camCenterBody), @("move-to-bottom-cam", $bottomCamBody))) {
        $r = Invoke-Handler $h[1] @{ nozzle = "3" }
        Check ($r.error -like "Calibration file missing - not seeded*" -and -not (Test-Path $calibFile)) ($h[0] + " with the file missing but " + $name + " there refuses")
    }
}
Reset-Files
[System.IO.File]::WriteAllText($bakFile, '{"nozzles": {}}', (New-Object System.Text.UTF8Encoding($false)))
[System.IO.File]::WriteAllText($tmpFile, '{"nozzles": {}}', (New-Object System.Text.UTF8Encoding($false)))
$r = Invoke-Handler $getBody
Check ($r.error -eq "Calibration file missing - not seeded; nozzle-calibration.json.bak and nozzle-calibration.json.tmp are there - copy one back to nozzle-calibration.json") "with both a .bak and a .tmp left, the refusal names both"

# --- H2 (2026-11-11): a kept .unreadable copy, or a version in data-history, is «a copy beside it» too -------------------------------------
# With the file and its .bak both gone the reader answered «missing, nothing beside it» and the seeds were written as a fresh state - while every taught offset sat in
# data-history/nozzle-calibration.json/ (or in the .unreadable copy of an earlier broken file). Now both count, and the refusal says that History -> restore is the way back.
$histDirCalib = Join-Path $histRoot "nozzle-calibration.json"
function Get-HistNames { if (-not (Test-Path -LiteralPath $histDirCalib)) { return @() }; return @(Get-ChildItem -LiteralPath $histDirCalib -File -Force | ForEach-Object { $_.Name } | Sort-Object) }
Reset-Files
$null = Invoke-Handler $getBody                                  # the seeds: the first write, which has nothing to copy
$cH = Read-Json $calibFile
$cH.nozzles."4".offset_x_mm = 66.321; $cH.nozzles."4".calibrated = $true
$rH = Invoke-Handler $saveBody @{} ($cH | ConvertTo-Json -Depth 8)  # the second write copies the seeds into data-history
$histBefore = @(Get-HistNames)
Check ($rH.success -and $histBefore.Count -eq 1) "(H2) fixture: after a second write the file's history holds one version"
$taughtBytes = [System.IO.File]::ReadAllBytes($calibFile)
Remove-Item -LiteralPath $calibFile -Force; Remove-Item -LiteralPath $bakFile -Force
$wantHist = "Calibration file missing - not seeded; 1 earlier version is in data-history/nozzle-calibration.json - History -> restore is the way back"
$r = Invoke-Handler $getBody
Check ($r.error -ceq $wantHist -and -not (Test-Path -LiteralPath $calibFile)) "(H2) get with the file and its .bak gone but a version in data-history refuses, seeds nothing, and says History -> restore is the way back"
# The CODE travels with the refusal on every route that reads the file and sends its problem on (the page then uses the code's Persian, calibration_missing_copy, not a text rule written for a .bak): a refusal that
# carried the sentence only would be translated by the English text, which is a second place to keep right.
Check ($r.code -ceq "calibration_missing_copy") "(H2) get answers the refusal WITH its code (calibration_missing_copy)"
Check (((@(Get-HistNames) -join ",") -ceq ($histBefore -join ","))) "(H2) and the history is as it was"
$r = Invoke-Handler $saveBody @{} '{"offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":0,"offset_y_mm":0}}}'
Check ($r.error -like "Calibration not saved: Calibration file missing - not seeded; 1 earlier version*History -> restore is the way back" -and -not (Test-Path -LiteralPath $calibFile)) "(H2) save with only history beside it refuses and writes nothing"
$r = Invoke-Handler $applyBody @{} '{"record_id":"nozzle_axes-1","offset_frame":"nozzle_1","nozzles":{"3":{"offset_x_mm":44.25,"offset_y_mm":0.19,"focus_z_steps":640}}}'
Check ($r.error -like "Offsets not applied: Calibration file missing - not seeded*History -> restore is the way back" -and -not (Test-Path -LiteralPath $calibFile)) "(H2) apply-offsets with only history beside it refuses and writes nothing"
Check ($r.code -ceq "calibration_missing_copy") "(H2) apply-offsets answers the refusal WITH its code"
$machineState.datum_set = $true
foreach ($h in @(@("seed-from-factory", $seedBody), @("set-cam-center", $camCenterBody), @("move-to-bottom-cam", $bottomCamBody))) {
    $r = Invoke-Handler $h[1] @{ nozzle = "3" }
    Check ($r.error -like "Calibration file missing - not seeded*History -> restore is the way back" -and -not (Test-Path -LiteralPath $calibFile)) ("(H2) " + $h[0] + " with only history beside it refuses")
    Check ($r.code -ceq "calibration_missing_copy") ("(H2) " + $h[0] + " answers the refusal WITH its code")
}

# The restore is the way back, so it is the one write that may make the file again (Write-CalibFile's $restore exemption): it passes the same reader, and the file is made.
$msgRestore = Write-CalibFile $null ([byte[]]$taughtBytes) $true "restore-test"
Check ($msgRestore -eq "" -and (Test-Path -LiteralPath $calibFile) -and ((Get-FileHash64 $calibFile) -ceq [Convert]::ToBase64String($taughtBytes)) -and -not (Test-Path -LiteralPath ($calibFile + ".restore.tmp"))) "(H2) a restore may make the missing file again, byte for byte, with only history beside it"
Remove-Item -LiteralPath $calibFile -Force; Remove-Item -LiteralPath $bakFile -Force -ErrorAction SilentlyContinue
$msgNormal = Write-CalibFile ($cH) $null $false "not-a-restore"
Check ($msgNormal -ceq $wantHist -and -not (Test-Path -LiteralPath $calibFile)) "(H2) the same write, not as a restore, is refused with the same sentence"
# Two versions: the plural.
Reset-Files
$null = New-Item -ItemType Directory -Path $histDirCalib -Force
foreach ($nm in @("20261101T100000000Z-save.json", "20261102T100000000Z-save.json")) { [System.IO.File]::WriteAllText((Join-Path $histDirCalib $nm), '{"nozzles":{}}', (New-Object System.Text.UTF8Encoding($false))) }
$r = Invoke-Handler $getBody
Check ($r.error -ceq "Calibration file missing - not seeded; 2 earlier versions are in data-history/nozzle-calibration.json - History -> restore is the way back") "(H2) two versions: the sentence counts them"
# A folder with only foreign files is not a way back (the count is by the history's own naming rule).
Reset-Files
$null = New-Item -ItemType Directory -Path $histDirCalib -Force
foreach ($nm in @("notes.txt", "20261301T100000000Z-save.json", "20261101T100000000Z-.json", "readme.json")) { [System.IO.File]::WriteAllText((Join-Path $histDirCalib $nm), 'x', (New-Object System.Text.UTF8Encoding($false))) }
$r = Invoke-Handler $getBody
Check (-not $r.error -and (Test-Path -LiteralPath $calibFile)) "(H2) a history folder with only foreign names (not <stamp>-<reason>.json, or not a real time) is not a copy: the seeds are written as before"
# Another file's history does not count for this one.
Reset-Files
$otherHist = Join-Path $histRoot "feeders.json"
$null = New-Item -ItemType Directory -Path $otherHist -Force
[System.IO.File]::WriteAllText((Join-Path $otherHist "20261101T100000000Z-save.json"), '{}', (New-Object System.Text.UTF8Encoding($false)))
$r = Invoke-Handler $getBody
Check (-not $r.error -and (Test-Path -LiteralPath $calibFile)) "(H2) a version of ANOTHER file in data-history is not a copy of this one"
# A kept .unreadable copy alone.
Reset-Files
[System.IO.File]::WriteAllText(($calibFile + ".unreadable"), 'garbage {', (New-Object System.Text.UTF8Encoding($false)))
$r = Invoke-Handler $getBody
Check ($r.error -ceq "Calibration file missing - not seeded; the bytes of an earlier file that could not be read are kept as nozzle-calibration.json.unreadable" -and -not (Test-Path -LiteralPath $calibFile) -and (Get-FileText ($calibFile + ".unreadable")) -eq 'garbage {') "(H2) get with the file gone but a kept .unreadable copy refuses and names it, seeding nothing"
$r = Invoke-Handler $saveBody @{} '{"offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":0,"offset_y_mm":0}}}'
Check ($r.error -like "Calibration not saved: Calibration file missing - not seeded; the bytes of an earlier file*" -and -not (Test-Path -LiteralPath $calibFile)) "(H2) save with only a kept .unreadable copy beside it refuses and writes nothing"
# All three at once: the segments are joined, none is dropped.
Reset-Files
[System.IO.File]::WriteAllText($bakFile, '{"nozzles": {}}', (New-Object System.Text.UTF8Encoding($false)))
[System.IO.File]::WriteAllText(($calibFile + ".unreadable"), 'garbage {', (New-Object System.Text.UTF8Encoding($false)))
$null = New-Item -ItemType Directory -Path $histDirCalib -Force
[System.IO.File]::WriteAllText((Join-Path $histDirCalib "20261101T100000000Z-save.json"), '{"nozzles":{}}', (New-Object System.Text.UTF8Encoding($false)))
$r = Invoke-Handler $getBody
Check ($r.error -ceq "Calibration file missing - not seeded; nozzle-calibration.json.bak is there - copy it back to nozzle-calibration.json; the bytes of an earlier file that could not be read are kept as nozzle-calibration.json.unreadable; 1 earlier version is in data-history/nozzle-calibration.json - History -> restore is the way back") "(H2) a .bak, a kept copy and a version together: one sentence naming all three"
Reset-Files

# A refusal that is NOT «missing with a copy beside it» carries no such code (an unreadable file is a different thing, with a different way back).
Reset-Files
[System.IO.File]::WriteAllText($calibFile, 'garbage {', (New-Object System.Text.UTF8Encoding($false)))
$r = Invoke-Handler $getBody
Check ($r.error -like "Calibration file unreadable*" -and [string]$r.code -ceq "") "(H2) an unreadable file is refused without the missing-copy code"
Reset-Files

# --- H2 (2026-11-11): the calibration write itself - WriteThrough, flushed to disk, the swap tried again on a held file ----------------------------
# Before: [IO.File]::WriteAllBytes to the .tmp (no flush) and one swap attempt, which a program holding the file (journal_service.py reads it) failed. Now the temp file is a
# FileStream opened WriteThrough and flushed to the disk (FileStream.Flush(bool), looked for at run time), and the SWAP is tried up to four times, 50 ms apart, on an
# IOException only - the same shape as Write-JsonAtomic. The temp name, the .restore.tmp, the .bak and the .unreadable keep are unchanged, and the four writers
# (Write-JsonAtomic, Write-CalibFile, Write-JobBytesAtomic, Write-HistoryBytes) are deliberately NOT merged into one.
Reset-Files
$null = Invoke-Handler $getBody
$c0 = Read-Json $calibFile
$c0.nozzles."4".offset_x_mm = 61.5; $c0.nozzles."4".calibrated = $true
$beforeW = Get-FileHash64 $calibFile
$script:calibTries = 0; $script:calibSeamTmp = $null
$script:calibBeforeSwap = { param($t, $f) $script:calibTries++; $script:calibSeamTmp = $t; if ($script:calibTries -le 2) { throw (New-Object System.IO.IOException "simulated: nozzle-calibration.json is held by another program") } }
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$msgW = Write-CalibFile $c0 $null $false "test-held"
$sw.Stop()
$script:calibBeforeSwap = $null
Check ($msgW -eq "" -and $script:calibTries -eq 3) "(H2) a swap that meets a held file (an IOException) is tried again and lands on the third try"
Check ($sw.ElapsedMilliseconds -ge 90) ("(H2) the two retries wait 50 ms each (took " + $sw.ElapsedMilliseconds + " ms)")
$fW = Read-Json $calibFile
Check ((Near $fW.nozzles."4".offset_x_mm 61.5) -and (Get-FileHash64 $bakFile) -eq $beforeW -and -not (Test-Path -LiteralPath $tmpFile)) "(H2) the new file is in place, .bak is the old file byte for byte, and no .tmp is left"
Check ($script:calibSeamTmp -ceq $tmpFile) "(H2) the temp file is still the fixed name nozzle-calibration.json.tmp"

# A file that stays held: four tries, then the failure reaches the caller as a message, and the old file, its .bak and the folder are as they were.
$beforeW = Get-FileHash64 $calibFile; $bakW = Get-FileHash64 $bakFile
$script:calibTries = 0
$script:calibBeforeSwap = { param($t, $f) $script:calibTries++; throw (New-Object System.IO.IOException "simulated: the file stays held") }
$c1 = Read-Json $calibFile; $c1.nozzles."4".offset_x_mm = 62.5
$msgW = Write-CalibFile $c1 $null $false "test-held"
$script:calibBeforeSwap = $null
Check ($msgW -like "could not write nozzle-calibration.json:*stays held*" -and $script:calibTries -eq 4) "(H2) a file that stays held is tried four times, then the refusal carries the reason"
Check ((Get-FileHash64 $calibFile) -eq $beforeW -and (Get-FileHash64 $bakFile) -eq $bakW -and -not (Test-Path -LiteralPath $tmpFile)) "(H2) and the old file and its .bak are kept byte for byte, with the temp file removed"
# Only a file-held error is retried: an IOException or an UnauthorizedAccessException (.NET on Windows can report a target held for a moment either way; which one was not verified on the machine PC).
$script:calibTries = 0
$script:calibBeforeSwap = { param($t, $f) $script:calibTries++; throw (New-Object System.InvalidOperationException "simulated: not a file-held error") }
$msgW = Write-CalibFile $c1 $null $false "test-other"
$script:calibBeforeSwap = $null
Check ($msgW -like "could not write nozzle-calibration.json:*" -and $script:calibTries -eq 1 -and (Get-FileHash64 $calibFile) -eq $beforeW -and -not (Test-Path -LiteralPath $tmpFile)) "(H2) an error that is neither an IOException nor an UnauthorizedAccessException is not retried"
$script:calibTries = 0
$script:calibBeforeSwap = { param($t, $f) $script:calibTries++; if ($script:calibTries -le 2) { throw (New-Object System.UnauthorizedAccessException "simulated: access to nozzle-calibration.json is denied for a moment") } }
$c1u = Read-Json $calibFile; $c1u.nozzles."4".offset_x_mm = 63.5
$msgW = Write-CalibFile $c1u $null $false "test-denied"
$script:calibBeforeSwap = $null
Check ($msgW -eq "" -and $script:calibTries -eq 3 -and (Near (Read-Json $calibFile).nozzles."4".offset_x_mm 63.5) -and (Get-FileHash64 $bakFile) -eq $beforeW -and -not (Test-Path -LiteralPath $tmpFile)) "(H2) a swap met with an UnauthorizedAccessException is tried again too, and lands on the third try (the .bak is the file it replaced)"
$beforeW = Get-FileHash64 $calibFile; $bakW = Get-FileHash64 $bakFile
$script:calibTries = 0
$script:calibBeforeSwap = { param($t, $f) $script:calibTries++; throw (New-Object System.UnauthorizedAccessException "simulated: access is denied for good") }
$msgW = Write-CalibFile $c1 $null $false "test-denied-for-good"
$script:calibBeforeSwap = $null
Check ($msgW -like "could not write nozzle-calibration.json:*denied for good*" -and $script:calibTries -eq 4 -and (Get-FileHash64 $calibFile) -eq $beforeW -and (Get-FileHash64 $bakFile) -eq $bakW -and -not (Test-Path -LiteralPath $tmpFile)) "(H2) a denial that never clears is tried four times, then refused with its reason; the old file and its .bak stand, no temp is left"

# A flush that fails: nothing is swapped in, the old file stands, the temp file is removed.
$script:flushSaw = $null; $script:calibTries = 0
$script:calibBeforeFlush = { param($t, $f) $script:flushSaw = @{ tmp = $t; same = ((Get-FileHash64 $f) -eq $script:flushBefore) }; throw (New-Object System.IO.IOException "simulated: the disk would not flush") }
$script:flushBefore = $beforeW
$script:calibBeforeSwap = { param($t, $f) $script:calibTries++ }
$msgW = Write-CalibFile $c1 $null $false "test-flush"
$script:calibBeforeFlush = $null; $script:calibBeforeSwap = $null
Check ($msgW -like "could not write nozzle-calibration.json:*would not flush*" -and $script:calibTries -eq 0) "(H2) a failed flush refuses the write before any swap is tried"
Check ($null -ne $script:flushSaw -and $script:flushSaw.tmp -ceq $tmpFile -and $script:flushSaw.same -eq $true) "(H2) the flush runs on the fixed .tmp while the target still holds the old file"
Check ((Get-FileHash64 $calibFile) -eq $beforeW -and (Get-FileHash64 $bakFile) -eq $bakW -and -not (Test-Path -LiteralPath $tmpFile)) "(H2) after a failed flush the file is byte for byte the old one, the .bak is untouched, and no temp is left"
# A restore writes through its own temp name, and the same seams.
$script:calibSeamTmp = $null
$script:calibBeforeSwap = { param($t, $f) $script:calibSeamTmp = $t }
$msgW = Write-CalibFile $null ([byte[]][System.IO.File]::ReadAllBytes($calibFile)) $true "restore-seam"
$script:calibBeforeSwap = $null
Check ($msgW -eq "" -and $script:calibSeamTmp -ceq ($calibFile + ".restore.tmp") -and -not (Test-Path -LiteralPath ($calibFile + ".restore.tmp"))) "(H2) a restore writes through nozzle-calibration.json.restore.tmp"
# Which flush a write REACHED, seen through $script:calibLastFlush (a record the write keeps): on a runtime that has FileStream.Flush(bool) a normal write ends with the flush to the DISK, and on one that does not
# it ends with the stream's own flush and still lands. A text pin alone cannot see an inverted guard (the string «$fs.Flush($true)» is still in the function), this can.
$hasFlushBool = [bool]([System.IO.FileStream].GetMethod('Flush', [type[]]@([bool])))
$script:fsFlushToDisk = $null; $script:calibLastFlush = "x"
$c3 = Read-Json $calibFile; $c3.nozzles."4".offset_x_mm = 64.5
$msgF = Write-CalibFile $c3 $null $false "test-flush-record"
Check ($msgF -eq "" -and $script:fsFlushToDisk -eq $hasFlushBool -and $script:calibLastFlush -ceq $(if ($hasFlushBool) { "disk" } else { "stream" })) ("(H2) a normal write reaches the flush to disk where the runtime has the overload (" + $hasFlushBool + "), and the stream flush where it does not: it was found at the first write, not assumed")
$script:fsFlushToDisk = $false; $script:calibLastFlush = "x"
$c3 = Read-Json $calibFile; $c3.nozzles."4".offset_x_mm = 65.5
$msgF = Write-CalibFile $c3 $null $false "test-flush-record-none"
Check ($msgF -eq "" -and $script:calibLastFlush -ceq "stream" -and (Near (Read-Json $calibFile).nozzles."4".offset_x_mm 65.5)) "(H2) on a runtime that has no Flush(bool) (simulated) the write ends with the stream flush only, and still lands"
if ($hasFlushBool) {
    $script:fsFlushToDisk = $true; $script:calibLastFlush = "x"
    $c3 = Read-Json $calibFile; $c3.nozzles."4".offset_x_mm = 66.5
    $msgF = Write-CalibFile $c3 $null $false "test-flush-record-yes"
    Check ($msgF -eq "" -and $script:calibLastFlush -ceq "disk") "(H2) and where the overload is known to exist the write ends with the flush to disk"
}
$script:fsFlushToDisk = $null
$script:calibBeforeFlush = { param($t, $f) throw (New-Object System.IO.IOException "simulated: the disk would not flush") }
$msgF = Write-CalibFile $c3 $null $false "test-flush-record-fail"
$script:calibBeforeFlush = $null
Check ($msgF -like "could not write*would not flush*" -and $script:calibLastFlush -ceq "") "(H2) a write whose flush failed has reached no flush: the record is empty"

# The temporary is created with FileMode.Create: a leftover from a power cut is OVERWRITTEN. WriteAllBytes did that, and a CreateNew would refuse every later save until somebody deleted the file by hand,
# which would block recording the nozzle offsets. Test both temporary names beside an EXISTING file (beside a missing one the leftover is a refusal on purpose: Read-CalibFile).
Reset-Files
$null = Invoke-Handler $getBody
$cS = Read-Json $calibFile; $cS.nozzles."4".offset_x_mm = 70.5
$rS = Invoke-Handler $saveBody @{} ($cS | ConvertTo-Json -Depth 8)
$beforeS = Get-FileHash64 $calibFile
[System.IO.File]::WriteAllText($tmpFile, 'a half-written newer calibration {"nozzles":', (New-Object System.Text.UTF8Encoding($false)))
$cS.nozzles."4".offset_x_mm = 71.5
$rS = Invoke-Handler $saveBody @{} ($cS | ConvertTo-Json -Depth 8)
Check ($rS.success -and (Near (Read-Json $calibFile).nozzles."4".offset_x_mm 71.5) -and -not (Test-Path -LiteralPath $tmpFile) -and (Get-FileHash64 $bakFile) -eq $beforeS) "(H2) a save over an existing file with a stale .tmp beside it overwrites the leftover: it lands, the .tmp is gone, and the .bak is the file it replaced"
$beforeS = Get-FileHash64 $calibFile
[System.IO.File]::WriteAllText(($calibFile + ".restore.tmp"), 'a stale restore {', (New-Object System.Text.UTF8Encoding($false)))
$newBytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes(((Read-Json $calibFile) | ForEach-Object { $_.nozzles."4".offset_x_mm = 72.5; $_ } | ConvertTo-Json -Depth 8))
$msgS = Write-CalibFile $null ([byte[]]$newBytes) $true "restore-over-stale-temp"
Check ($msgS -eq "" -and (Get-FileHash64 $calibFile) -ceq [Convert]::ToBase64String($newBytes) -and -not (Test-Path -LiteralPath ($calibFile + ".restore.tmp")) -and (Get-FileHash64 $bakFile) -eq $beforeS) "(H2) a restore over an existing file with a stale .restore.tmp beside it overwrites the leftover too, byte for byte"
# ... and a leftover .tmp of the OTHER name is not touched by a restore (a .tmp is a complete newer copy the operator was told to copy back by hand).
[System.IO.File]::WriteAllText($tmpFile, 'the complete newer copy', (New-Object System.Text.UTF8Encoding($false)))
$msgS = Write-CalibFile $null ([byte[]]$newBytes) $true "restore-keeps-tmp"
Check ($msgS -eq "" -and (Get-FileText $tmpFile) -ceq 'the complete newer copy') "(H2) a restore leaves a .tmp beside it as it was"
Reset-Files

# The write's own form, pinned in the server's text.
$wcText = [string](@($top | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq 'Write-CalibFile' }) | Select-Object -First 1).Extent.Text
Check ($wcText -match 'FileOptions\]::WriteThrough' -and $wcText -match "GetMethod\('Flush', \[type\[\]\]@\(\[bool\]\)\)" -and $wcText -match 'if \(\$script:fsFlushToDisk\) \{ \$fs\.Flush\(\$true\)' -and $wcText -notmatch '-not \$script:fsFlushToDisk') "(H2) the temp file is opened WriteThrough and flushed to disk (FileStream.Flush(bool), looked for rather than assumed), and the guard is the exact shape (the behaviour is checked above)"
Check ($wcText -notmatch 'WriteAllBytes|WriteAllText') "(H2) Write-CalibFile no longer writes with WriteAllBytes (which flushes nothing)"
Check ($wcText -match 'for \(\$attempt = 1; \$attempt -le 4; \$attempt\+\+\)' -and $wcText -match 'catch \[System\.IO\.IOException\], \[System\.UnauthorizedAccessException\]' -and $wcText -match 'Start-Sleep -Milliseconds 50' -and $wcText.IndexOf('calibBeforeSwap') -gt $wcText.IndexOf('for ($attempt')) "(H2) the swap is tried four times, 50 ms apart, on an IOException only, with the seam inside each attempt"
Check ($wcText.IndexOf('$fs.Flush()') -gt 0 -and $wcText.IndexOf('$fs.Flush()') -lt $wcText.IndexOf('for ($attempt') -and $wcText.IndexOf('Add-HistoryCopy') -lt $wcText.IndexOf('FileStream]::new')) "(H2) the history copy comes first, then the write and the flush, and only then the swap"
Check ($wcText -match '\$calibFile \+ "\.tmp"' -and $wcText -match '\$calibFile \+ "\.restore\.tmp"' -and $wcText -match '\$calibFile \+ "\.bak"' -and $wcText -match '\$calibFile \+ "\.unreadable"') "(H2) the fixed .tmp, the .restore.tmp, the .bak and the .unreadable keep are all still there (the writers were not merged)"
Reset-Files

# --- get on an old top-camera-frame file: migrated once -----------------------------------
Reset-Files
New-LegacyFile
$legacyBytes = Get-FileHash64 $calibFile
$old = Read-Json $calibFile
Check ((Get-CalibFrame $old) -eq "top_camera_legacy") "Get-CalibFrame reads an imprint on nozzle 1 with no offset_frame as top_camera_legacy"
$r = Invoke-Handler $getBody
$f = Read-Json $calibFile
Check ($r.offset_frame -eq "nozzle_1" -and $f.offset_frame -eq "nozzle_1" -and (Get-CalibFrame $f) -eq "nozzle_1") "get on an imprint-frame file moves it to the nozzle_1 frame"
Check ((Near $f.top_link.x_mm 12.5) -and (Near $f.top_link.y_mm -3.25) -and $f.top_link.source -eq "imprint, top camera 2026-10-17T10:00") "top_link = the old nozzle 1 offset (the imprint), with its source"
$allShifted = $true
for ($i = 1; $i -le 8; $i++) {
    $o = $old.nozzles."$i"; $n = $f.nozzles."$i"
    if (-not ((Near $n.offset_x_mm ([double]$o.offset_x_mm - 12.5)) -and (Near $n.offset_y_mm ([double]$o.offset_y_mm + 3.25)))) { $allShifted = $false }
}
Check ($allShifted -and $f.nozzles."1".offset_x_mm -eq 0 -and $f.nozzles."1".offset_y_mm -eq 0) "every offset is shifted by minus the old nozzle 1 offset, nozzle 1 to 0, 0"
Check ((Near $f.bottom_camera_center.x_mm 287.5) -and (Near $f.bottom_camera_center.y_mm 103.25) -and $f.bottom_camera_center.frame -eq "nozzle_1") "the operator-set camera centre is shifted the same way"
$same = $true
for ($i = 1; $i -le 8; $i++) {
    $gOld = 300.0 - [double]$old.nozzles."$i".offset_x_mm; $gNew = [double]$f.bottom_camera_center.x_mm - [double]$f.nozzles."$i".offset_x_mm
    if (-not (Near $gOld $gNew)) { $same = $false }
}
Check $same "no gantry position over the bottom camera changes (centre - offset, every nozzle)"
Check ((Get-FileHash64 $bakFile) -eq $legacyBytes -and $f.offset_frame_migrated.from -eq "top_camera_legacy" -and (Near $f.offset_frame_migrated.subtracted_x_mm 12.5)) ".bak keeps the old file byte for byte, and what was subtracted is recorded"
Check ((Get-FileHash64 $legacyCopy) -eq $legacyBytes -and $machineState.last -like "*the old file is nozzle-calibration.top_camera_legacy.json") "the old file is also kept as nozzle-calibration.top_camera_legacy.json, and the message names that file"
Check ($f.nozzles."2".offset_source.StartsWith($chinese) -and $f.nozzles."1".offset_source.StartsWith("imprint") -and $f.nozzles."3".calibrated -eq $true) "sources and calibrated flags survive the move (UTF-8 text intact)"
$migrated = Get-FileHash64 $calibFile
$r = Invoke-Handler $getBody
Check ((Get-FileHash64 $calibFile) -eq $migrated -and (Get-FileHash64 $bakFile) -eq $legacyBytes) "a second get does not migrate again"
$r = Invoke-Handler $applyBody @{} '{"offset_frame":"nozzle_1","top_link":{"x_mm":12.5,"y_mm":-3.25,"source":"imprint, top camera 2026-10-17T10:00"}}'
$r = Invoke-Handler $applyBody @{} '{"offset_frame":"nozzle_1","top_link":{"x_mm":12.5,"y_mm":-3.25,"source":"imprint, top camera 2026-10-17T10:00"}}'
Check ($r.success -and (Get-FileHash64 $bakFile) -ne $legacyBytes -and (Get-FileHash64 $legacyCopy) -eq $legacyBytes) "two writes later .bak has rotated, and nozzle-calibration.top_camera_legacy.json still holds the old file"

# A converted file that loses its offset_frame tag is NOT converted a second time: top_link
# stays the measured imprint, not nozzle 1's 0, 0.
$c = Read-Json $calibFile
$c.PSObject.Properties.Remove("offset_frame")
Check ((Get-CalibFrame $c) -eq "nozzle_1") "Get-CalibFrame reads a converted file without its tag as nozzle_1 (it has a top_link)"
$r = Invoke-Handler $saveBody @{} ($c | ConvertTo-Json -Depth 8)
$f = Read-Json $calibFile
Check ($r.success -and (Near $f.top_link.x_mm 12.5) -and (Near $f.top_link.y_mm -3.25) -and (Near $f.nozzles."3".offset_x_mm (56.7 - 12.5))) "a save of a converted body without its tag keeps top_link and every offset"
[System.IO.File]::WriteAllText($calibFile, ($c | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
$r = Invoke-Handler $getBody
$f = Read-Json $calibFile
Check ((Near $r.top_link.x_mm 12.5) -and (Near $f.top_link.x_mm 12.5) -and (Near $f.offset_frame_migrated.subtracted_x_mm 12.5)) "get on a hand-restored converted file without its tag does not convert it again"
# An imprint source with a 0, 0 offset and no top_link has nothing to move: nozzle_1.
$c.PSObject.Properties.Remove("top_link")
Check ((Get-CalibFrame $c) -eq "nozzle_1") "an imprint source on a 0, 0 nozzle 1 with no top_link is read as nozzle_1, not converted"
# An explicitly old-frame object that already has a top_link keeps it.
$c2 = Read-Json $calibFile
Add-Member -InputObject $c2 -NotePropertyName offset_frame -NotePropertyValue "top_camera_legacy" -Force
$c2.nozzles."1".offset_x_mm = 1.5
$null = Convert-CalibToNozzle1Frame $c2
Check ((Near $c2.top_link.x_mm 12.5) -and $c2.nozzles."1".offset_x_mm -eq 0) "a conversion never replaces a top_link that is already there"

# A body still in the old frame (no offset_frame, imprint on nozzle 1) is converted on save.
Reset-Files
New-LegacyFile
$legacyText = Get-FileText $calibFile
$r = Invoke-Handler $saveBody @{} $legacyText
$f = Read-Json $calibFile
Check ($r.success -and $f.offset_frame -eq "nozzle_1" -and (Near $f.top_link.x_mm 12.5) -and $f.nozzles."1".offset_x_mm -eq 0) "save of an old-frame body converts it before writing"

# --- apply-offsets: a validated merge ----------------------------------------------------
Reset-Files
$null = Invoke-Handler $getBody
$c0 = Read-Json $calibFile
$before = Get-FileHash64 $calibFile
$bad = @(
    @('{"record_id":"axes-1","offset_frame":"nozzle_1","nozzles":{"3":{"offset_x_mm":NaN,"offset_y_mm":0.1}}}', "a NaN offset", @("nozzle 3 offset_x_mm / offset_y_mm must be finite numbers within 1000 mm", "the request is not a JSON object")),
    @('{"record_id":"axes-1","offset_frame":"nozzle_1","nozzles":{"3":{"offset_x_mm":1e999,"offset_y_mm":0.1}}}', "an infinite offset", @("nozzle 3 offset_x_mm / offset_y_mm must be finite numbers within 1000 mm", "the request is not a JSON object")),
    @('{"record_id":"axes-1","offset_frame":"nozzle_1","nozzles":{"3":{"offset_x_mm":"44.2","offset_y_mm":0.1}}}', "an offset sent as text", "nozzle 3 offset_x_mm / offset_y_mm must be finite numbers within 1000 mm"),
    @('{"record_id":"axes-1","offset_frame":"nozzle_1","nozzles":{"3":{"offset_x_mm":1000.5,"offset_y_mm":0.1}}}', "an offset beyond 1000 mm", "nozzle 3 offset_x_mm / offset_y_mm must be finite numbers within 1000 mm"),
    @('{"record_id":"axes-1","offset_frame":"nozzle_1","nozzles":{"3":{"offset_x_mm":44,"offset_y_mm":null}}}', "a missing offset", "nozzle 3 offset_x_mm / offset_y_mm must be finite numbers within 1000 mm"),
    @('{"record_id":"axes-1","offset_frame":"nozzle_1","nozzles":{"13":{"offset_x_mm":1,"offset_y_mm":0}}}', "nozzle 13", "nozzle '13' is not 1..12"),
    @('{"record_id":"axes-1","offset_frame":"nozzle_1","nozzles":{"9":{"offset_x_mm":180,"offset_y_mm":0,"focus_z_steps":600}}}', "nozzle 9 on an 8-nozzle head", "nozzle 9 is not fitted"),
    @('{"offset_frame":"nozzle_1","nozzles":{"3":{"offset_x_mm":44,"offset_y_mm":0,"focus_z_steps":600}}}', "nozzles with no record_id", "record_id is required with nozzles or bottom_camera_center"),
    @('{"record_id":"  ","offset_frame":"nozzle_1","nozzles":{"3":{"offset_x_mm":44,"offset_y_mm":0}}}', "nozzles with an empty record_id", "record_id is required with nozzles or bottom_camera_center"),
    @('{"offset_frame":"nozzle_1","bottom_camera_center":{"x_mm":231.5,"y_mm":61.25}}', "a centre with no record_id", "record_id is required with nozzles or bottom_camera_center"),
    @('{"record_id":"axes-1","offset_frame":"nozzle_1","nozzles":{"0":{"offset_x_mm":1,"offset_y_mm":0}}}', "nozzle 0", "nozzle '0' is not 1..12"),
    @('{"record_id":"axes-1","offset_frame":"nozzle_1","nozzles":{"3":{"offset_x_mm":44,"offset_y_mm":0},"03":{"offset_x_mm":45,"offset_y_mm":0}}}', "a nozzle listed twice", "nozzle 3 is listed twice"),
    @('{"record_id":"axes-1","offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":0.02,"offset_y_mm":0}}}', "a nonzero nozzle 1 offset", "nozzle 1 offset must be 0 - the imprint goes to top_link"),
    @('{"record_id":"axes-1","offset_frame":"nozzle_1","nozzles":{"3":{"offset_x_mm":44,"offset_y_mm":0,"focus_z_steps":5000}}}', "a focus depth beyond z_max_down_mm", "nozzle 3 focus_z_steps must be 0..4200"),
    @('{"record_id":"axes-1","offset_frame":"nozzle_1","nozzles":{"3":{"offset_x_mm":44,"offset_y_mm":0,"focus_z_steps":-1}}}', "a focus depth above Z home", "nozzle 3 focus_z_steps must be 0..4200"),
    @('{"record_id":"axes-1","offset_frame":"nozzle_1","nozzles":{"3":{"offset_x_mm":44,"offset_y_mm":0,"wobble_um":-2}}}', "a negative runout", "nozzle 3 wobble_um must be 0..1000"),
    @('{"record_id":"axes-1","offset_frame":"nozzle_1","nozzles":{"3":{"offset_x_mm":44,"offset_y_mm":0,"offset_source":7}}}', "a source that is not text", "nozzle 3 offset_source must be text"),
    @('{"record_id":"axes-1","nozzles":{"3":{"offset_x_mm":44,"offset_y_mm":0}}}', "a body with no offset_frame", "offset_frame must be nozzle_1"),
    @('{"record_id":"axes-1","offset_frame":"top_camera_legacy","nozzles":{"3":{"offset_x_mm":44,"offset_y_mm":0}}}', "a body in another frame", "offset_frame must be nozzle_1"),
    @('{"record_id":5,"offset_frame":"nozzle_1","nozzles":{"3":{"offset_x_mm":44,"offset_y_mm":0}}}', "a record_id that is not text", "record_id must be text"),
    @('{"record_id":"axes-1","offset_frame":"nozzle_1","nozzles":[1,2]}', "nozzles sent as a list", "nozzles must be an object keyed by nozzle number"),
    @('{"record_id":"axes-1","offset_frame":"nozzle_1","bottom_camera_center":{"x_mm":null,"y_mm":3}}', "a centre with no X", "bottom_camera_center needs x_mm and y_mm"),
    @('{"record_id":"axes-1","offset_frame":"nozzle_1"}', "a body with nothing to apply", "nothing to apply"),
    @('{"record_id":"axes-1","offset_frame":"nozzle_1","nozzles":{"3":{"offset_x_mm":44,"offset_y_mm":0}},"top_link":{"x_mm":"a","y_mm":1}}', "a valid nozzle beside an invalid top_link", "top_link needs x_mm and y_mm"),
    @('not json', "a body that is not JSON", "the request is not a JSON object")
)
foreach ($b in $bad) {
    $r = Invoke-Handler $applyBody @{} $b[0]
    # The third field is the expected reason; NaN and 1e999 accept either of two, because
    # Windows PowerShell 5.1's JSON reader may refuse the literal before the handler sees it.
    $reasonOk = $false
    foreach ($want in @($b[2])) { if (([string]$r.error).StartsWith("Offsets not applied: " + $want)) { $reasonOk = $true } }
    $ok = $reasonOk -and (Get-FileHash64 $calibFile) -eq $before -and -not (Test-Path $bakFile)
    if (-not $ok) { "  got: " + $r.error }
    Check $ok ("apply-offsets refuses " + $b[1] + " and changes nothing")
}
$good = '{"record_id":"nozzle_axes-0123456789abcdef","offset_frame":"nozzle_1","datum_id":"a1b2c3d4e5f6",' +
    '"bottom_camera_center":{"x_mm":231.4567,"y_mm":61.2345},' +
    '"nozzles":{"1":{"offset_x_mm":0,"offset_y_mm":0,"focus_z_steps":612,"wobble_um":8.5,"wobble_phase_deg":-30,"offset_source":"bottom camera, axis of rotation"},' +
    '"3":{"offset_x_mm":44.2513,"offset_y_mm":0.1874,"focus_z_steps":640.4,"wobble_um":17.25,"wobble_phase_deg":121.5}}}'
$r = Invoke-Handler $applyBody @{} $good
$f = Read-Json $calibFile
Check ($r.success -and @($r.nozzles).Count -eq 2 -and (Near $f.nozzles."3".offset_x_mm 44.2513) -and (Near $f.nozzles."3".offset_y_mm 0.1874) -and $f.nozzles."3".focus_z_steps -eq 640 -and (Near $f.nozzles."3".wobble_um 17.25) -and (Near $f.nozzles."3".wobble_phase_deg 121.5)) "apply-offsets writes the listed nozzle's figures"
Check ($f.nozzles."3".calibrated -eq $true -and $f.nozzles."3".certified_0201 -eq $false -and [bool]$f.nozzles."3".last_cal -and $f.nozzles."3".offset_source -eq "bottom camera, vision calibration nozzle_axes-0123456789abcdef") "a listed nozzle becomes calibrated, certified_0201 stays false, and its source names the record"
Check ($f.nozzles."1".offset_x_mm -eq 0 -and $f.nozzles."1".focus_z_steps -eq 612 -and $f.nozzles."1".offset_source -eq "bottom camera, axis of rotation") "nozzle 1 at 0, 0 is accepted with its own source"
$untouched = $true
foreach ($i in 2, 4, 5, 6, 7, 8) {
    $a = $c0.nozzles."$i"; $b = $f.nozzles."$i"
    if (($a | ConvertTo-Json -Compress) -ne ($b | ConvertTo-Json -Compress)) { $untouched = $false }
}
Check $untouched "apply-offsets merges only the listed nozzles; every other nozzle is unchanged"
$bc = $f.bottom_camera_center
Check ((Near $bc.x_mm 231.4567) -and (Near $bc.y_mm 61.2345) -and $bc.set_by_operator -eq $true -and $bc.frame -eq "nozzle_1" -and $bc.datum_id -eq "a1b2c3d4e5f6" -and $bc.source -eq "nozzle_axes-0123456789abcdef") "the centre carries set_by_operator, its frame, the datum it was measured under and the record"
Check ($f.last_record_id -eq "nozzle_axes-0123456789abcdef" -and $f.offset_frame -eq "nozzle_1" -and (Get-FileHash64 $bakFile) -eq $before) "last_record_id is written and .bak keeps the file as it was"
$r = Invoke-Handler $applyBody @{} '{"offset_frame":"nozzle_1","top_link":{"x_mm":-41.205,"y_mm":12.75,"source":"imprint pair 0/180"}}'
$f2 = Read-Json $calibFile
Check ($r.success -and (Near $f2.top_link.x_mm -41.205) -and $f2.top_link.source -eq "imprint pair 0/180" -and (Near $f2.nozzles."3".offset_x_mm 44.2513) -and (Near $f2.bottom_camera_center.x_mm 231.4567)) "top_link alone (no record_id) is applied without touching the nozzles or the centre"
Check ($f2.last_record_id -eq "nozzle_axes-0123456789abcdef") "a top_link sent alone leaves last_record_id naming the last record"
$c = Read-Json $calibFile
$c.nozzles.PSObject.Properties.Remove("7")
[System.IO.File]::WriteAllText($calibFile, ($c | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
$r = Invoke-Handler $applyBody @{} '{"record_id":"nozzle_axes-2","offset_frame":"nozzle_1","nozzles":{"7":{"offset_x_mm":153.7,"offset_y_mm":-3.3,"focus_z_steps":630}}}'
$f3 = Read-Json $calibFile
Check ($r.success -and (Near $f3.nozzles."7".offset_x_mm 153.7) -and $f3.nozzles."7".letter -eq "G" -and $f3.nozzles."7".calibrated -eq $true -and $f3.nozzles."7".focus_z_steps -eq 630) "a fitted nozzle the file does not list is added with its letter"
# An offset with no focus depth does not switch on the automatic Z-down: a seeded nozzle's
# focus_z_steps (600, factory) was never measured.
$r = Invoke-Handler $applyBody @{} '{"record_id":"nozzle_axes-3","offset_frame":"nozzle_1","nozzles":{"4":{"offset_x_mm":66.5,"offset_y_mm":0.2}}}'
$f4 = Read-Json $calibFile
Check ($r.success -and (Near $f4.nozzles."4".offset_x_mm 66.5) -and $f4.nozzles."4".calibrated -eq $false -and $f4.nozzles."4".focus_z_steps -eq 600 -and $f4.nozzles."4".offset_source -eq "bottom camera, vision calibration nozzle_axes-3") "an offset with no focus_z_steps is applied but leaves the nozzle uncalibrated"
$machineState.x = 160.0; $machineState.y = 61.0
for ($n = 1; $n -le $headCfg.nozzle_count; $n++) { $machineState.z_heights["z_$n"] = 0 }
$script:sent.Clear()
$r = Invoke-Handler $bottomCamBody @{ nozzle = "4" }
Check (-not $r.error -and -not ($script:sent | Where-Object { $_ -like "HEAD:00*D" }) -and $machineState.last -like "*Z NOT lowered (nozzle not calibrated)") "move-to-bottom-cam then positions that nozzle but does not lower it"
# S1 (2026-11-11): nozzle 1 is the X/Y REFERENCE (its offset is 0, 0 by definition), and that is a fact about its offset, not about its FOCUS. `calibrated` stays the
# focus fact here: an uncalibrated nozzle 1 is positioned over the camera and NOT lowered (to a seeded 600 steps nobody measured), exactly as nozzle 4 above, however
# much of a reference it is. The control below is the same call with the flag set, which does lower it, so the first half is the flag and nothing else.
# ⚠ Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced
# travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.
$c1 = Read-Json $calibFile
$c1.nozzles."1".calibrated = $false
[System.IO.File]::WriteAllText($calibFile, ($c1 | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
Check ($c1.nozzles."1".offset_x_mm -eq 0 -and $c1.nozzles."1".offset_y_mm -eq 0 -and $c1.offset_frame -eq "nozzle_1") "(S1 setup) nozzle 1 is at 0, 0 in the nozzle_1 frame (the reference) and is now not calibrated"
# Z is made known (homed) for these two calls, so that a nozzle which WAS lowered would be lowered and seen: with Z unknown the head refuses every lowering and the
# absence of a Z frame would prove nothing about the calibrated flag.
$zHomedBefore = $machineState.z_homed
$machineState.z_homed = $true
$machineState.x = 160.0; $machineState.y = 61.0
for ($n = 1; $n -le $headCfg.nozzle_count; $n++) { $machineState.z_heights["z_$n"] = 0 }
$script:sent.Clear()
$r = Invoke-Handler $bottomCamBody @{ nozzle = "1" }
Check (-not $r.error -and ($script:sent -contains "GANTRY:10190q") -and -not ($script:sent | Where-Object { $_ -like "HEAD:00*A" }) -and [int]$machineState.z_heights["z_1"] -eq 0 -and $machineState.last -like "*Z NOT lowered (nozzle not calibrated)") "move-to-bottom-cam for the uncalibrated reference nozzle 1 positions it, sends no Z frame and leaves Z at 0: being the reference does not make its focus measured"
$c1.nozzles."1".calibrated = $true
[System.IO.File]::WriteAllText($calibFile, ($c1 | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
$machineState.x = 160.0; $machineState.y = 61.0
for ($n = 1; $n -le $headCfg.nozzle_count; $n++) { $machineState.z_heights["z_$n"] = 0 }
$script:sent.Clear()
$r = Invoke-Handler $bottomCamBody @{ nozzle = "1" }
Check (-not $r.error -and ($script:sent | Where-Object { $_ -like "HEAD:00*A" }) -and $machineState.last -like "*Z=612 steps*") "(S1 control) the same call with nozzle 1 calibrated lowers it to its measured focus (612 steps): the difference above was the flag"
$machineState.z_homed = $zHomedBefore
for ($n = 1; $n -le $headCfg.nozzle_count; $n++) { $machineState.z_heights["z_$n"] = 0 }
$r = Invoke-Handler $applyBody @{} '{"record_id":"nozzle_axes-4","offset_frame":"nozzle_1","nozzles":{"3":{"offset_x_mm":44.3,"offset_y_mm":0.19}}}'
$f5 = Read-Json $calibFile
Check ($r.success -and $f5.nozzles."3".calibrated -eq $true -and $f5.nozzles."3".focus_z_steps -eq 640) "an offset with no focus_z_steps keeps a nozzle that was calibrated calibrated, with its measured depth"
Reset-Files
$r = Invoke-Handler $applyBody @{} $good
Check ($r.error -like "Offsets not applied: there is no nozzle-calibration.json yet*" -and -not (Test-Path $calibFile)) "apply-offsets with no file refuses and creates none"
New-LegacyFile
$r = Invoke-Handler $applyBody @{} '{"record_id":"nozzle_axes-5","offset_frame":"nozzle_1","nozzles":{"3":{"offset_x_mm":44.25,"offset_y_mm":0.19}}}'
$f = Read-Json $calibFile
Check ($r.success -and $f.offset_frame -eq "nozzle_1" -and (Near $f.top_link.x_mm 12.5) -and (Near $f.nozzles."2".offset_x_mm (22.25 - 12.5)) -and (Near $f.nozzles."3".offset_x_mm 44.25)) "apply-offsets into an old-frame file converts the file first, so the frames never mix"

# --- seed-from-factory (P1, 2026-11-11: "saved positions stay saved") -----------------------
# The button used to overwrite every nozzle that was not `calibrated` and whose source did not begin "imprint" or "bottom camera": a hand edit that
# kept the factory source text, an offset applied without a focus depth (apply-offsets keeps calibrated false then), and an entry saved with no source
# all went back to the factory table, silently. Now a nozzle is overwritten ONLY when Get-FactorySeedState says it is exactly the seed (its source is
# the factory file's, X and Y equal the table's, not calibrated); every other nozzle is KEPT and named in `kept` with a code and a reason.
Reset-Files
$null = Invoke-Handler $getBody
$c = Read-Json $calibFile
$c.nozzles."2".offset_x_mm = 99.0
$c.nozzles."8".offset_y_mm = 33.3   # Y alone edited, X and the source text untouched: a rule that looked at X only would call it the seed
$null = Invoke-Handler $saveBody @{} ($c | ConvertTo-Json -Depth 8)
$null = Invoke-Handler $applyBody @{} '{"record_id":"nozzle_axes-6","offset_frame":"nozzle_1","nozzles":{"4":{"offset_x_mm":66.5,"offset_y_mm":0.2}}}'
$sBefore = Read-Json $calibFile
$sHash = Get-FileHash64 $calibFile
$r = Invoke-Handler $seedBody
$f = Read-Json $calibFile
$keptCodes = @{}; foreach ($k in @($r.kept)) { $keptCodes[[int]$k.nozzle] = [string]$k.code }
Check ($r.success -and (Near $f.nozzles."2".offset_x_mm 99.0) -and $keptCodes[2] -eq "edited" -and $f.nozzles."2".offset_source -eq $sBefore.nozzles."2".offset_source) "seed-from-factory KEEPS a nozzle whose X was edited by hand (source text unchanged): 99.0 stays, kept with code edited"
Check ((Near $f.nozzles."4".offset_x_mm 66.5) -and (Near $f.nozzles."4".offset_y_mm 0.2) -and $f.nozzles."4".calibrated -eq $false -and $keptCodes[4] -eq "other_source" -and $f.nozzles."4".offset_source -eq $sBefore.nozzles."4".offset_source) "seed-from-factory KEEPS an offset measured and applied without a focus depth (calibrated false, 66.5 / 0.2): kept with code other_source, its source untouched"
Check ((Near $f.nozzles."8".offset_y_mm 33.3) -and $keptCodes[8] -eq "edited") "seed-from-factory KEEPS a nozzle whose Y alone was edited by hand (X and the source text still the factory's): 33.3 stays, code edited"
Check ($r.kept -isnot [string] -and @($r.kept | Where-Object { -not $_.reason }).Count -eq 0 -and @($r.kept | Where-Object { $_.nozzle -in 2, 4, 8 }).Count -eq 3) "every kept nozzle is named with its reason (nozzles 2, 4 and 8 here)"
$stillSeed = @(3, 5, 6, 7) | Where-Object { $f.nozzles."$_" }
$seedOk = $true
foreach ($i in $stillSeed) { if (-not ((Near $f.nozzles."$i".offset_x_mm ([Math]::Round([double]$factoryNozzleOffsetsX[$i], 3))) -and $f.nozzles."$i".offset_source -eq (Get-FactoryOffsetSource $i) -and $f.nozzles."$i".calibrated -eq $false -and (@($r.seeded) -contains $i))) { $seedOk = $false } }
Check ($seedOk -and (@($r.seeded) -notcontains 2) -and (@($r.seeded) -notcontains 4) -and (@($r.seeded) -notcontains 8)) "the nozzles that are still exactly the factory seed are the ones listed as seeded, and they hold the table's numbers"
Check ((Get-FileHash64 $calibFile) -eq $sHash -and $r.written -eq $false) "nothing differed, so nothing was written (the file is byte-for-byte what it was, no .bak churn)"
# A nozzle that IS the seed but whose source text carries a suffix (what the file conversion appends) is re-stamped to the exact factory text.
$c = Read-Json $calibFile
$c.nozzles."5".offset_source = (Get-FactoryOffsetSource 5) + " (moved to the nozzle_1 frame)"
$null = Invoke-Handler $saveBody @{} ($c | ConvertTo-Json -Depth 8)
$r = Invoke-Handler $seedBody
$f = Read-Json $calibFile
Check ($r.success -and (@($r.seeded) -contains 5) -and $f.nozzles."5".offset_source -eq (Get-FactoryOffsetSource 5) -and $r.written -eq $true -and (Test-NoBom $calibFile) -and (Test-Path $bakFile)) "a nozzle still equal to the table, with a suffix on its source, is re-stamped (UTF-8, .bak kept) and listed as seeded"
# Entries saved without offset_source or calibrated: no throw, and they are KEPT, not overwritten (a missing source means nobody knows where the figure came from).
$null = Invoke-Handler $saveBody @{} '{"offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":0,"offset_y_mm":0},"2":{"offset_x_mm":21.0,"offset_y_mm":0}}}'
$threw = $false
try { $r = Invoke-Handler $seedBody } catch { $threw = $true; "  threw: $_" }
$f = Read-Json $calibFile
$keptCodes = @{}; foreach ($k in @($r.kept)) { $keptCodes[[int]$k.nozzle] = [string]$k.code }
Check (-not $threw -and $r.success -and (Near $f.nozzles."2".offset_x_mm 21.0) -and $keptCodes[2] -eq "no_source" -and $keptCodes[3] -eq "no_entry") "seed-from-factory on entries saved without offset_source or calibrated does not throw, keeps 21.0 (no_source) and says a missing entry is no_entry"
# A calibrated nozzle is kept (code calibrated), whatever its source text says.
Reset-Files
New-LegacyFile
$null = Invoke-Handler $getBody
$r = Invoke-Handler $seedBody
$f = Read-Json $calibFile
$keptCodes = @{}; foreach ($k in @($r.kept)) { $keptCodes[[int]$k.nozzle] = [string]$k.code }
Check ($r.success -and $keptCodes[3] -eq "calibrated" -and (Near $f.nozzles."3".offset_x_mm (56.7 - 12.5)) -and $f.nozzles."3".calibrated -eq $true) "a calibrated nozzle is kept with code calibrated (the legacy file's nozzle 3, measured with the bottom camera, re-expressed in the nozzle_1 frame by the get)"
# The refusal paths of the rule, by the pure function the route and the save route share.
$gs = Get-FactorySeedState $null 3
Check ($gs.seed -eq $false -and $gs.state -eq "no_entry") "Get-FactorySeedState: no entry -> no_entry, not the seed"
$gs = Get-FactorySeedState ([pscustomobject]@{ offset_x_mm = [double]$factoryNozzleOffsetsX[3]; offset_y_mm = [double]$factoryNozzleOffsetsY[3]; offset_source = (Get-FactoryOffsetSource 3); calibrated = $false }) 3
Check ($gs.seed -eq $true -and $gs.state -eq "") "Get-FactorySeedState: the table's X and Y under the factory source, not calibrated -> the seed"
$gs = Get-FactorySeedState ([pscustomobject]@{ offset_x_mm = [double]$factoryNozzleOffsetsX[3] + 0.001; offset_y_mm = [double]$factoryNozzleOffsetsY[3]; offset_source = (Get-FactoryOffsetSource 3); calibrated = $false }) 3
Check ($gs.seed -eq $false -and $gs.state -eq "edited") "Get-FactorySeedState: one micron off the table under the factory source -> edited, not the seed"
$gs = Get-FactorySeedState ([pscustomobject]@{ offset_x_mm = [double]$factoryNozzleOffsetsX[3]; offset_y_mm = [double]$factoryNozzleOffsetsY[3] + 0.001; offset_source = (Get-FactoryOffsetSource 3); calibrated = $false }) 3
Check ($gs.seed -eq $false -and $gs.state -eq "edited") "Get-FactorySeedState: X on the table but Y one micron off, under the factory source -> edited, not the seed (a check on X alone would call it the seed)"
$gs = Get-FactorySeedState ([pscustomobject]@{ offset_x_mm = [double]$factoryNozzleOffsetsX[3]; offset_y_mm = [double]$factoryNozzleOffsetsY[3] + 25; offset_source = (Get-FactoryOffsetSource 3); calibrated = $false }) 3
Check ($gs.seed -eq $false -and $gs.state -eq "edited" -and (Test-NozzleOffsetIsKept ([pscustomobject]@{ offset_x_mm = [double]$factoryNozzleOffsetsX[3]; offset_y_mm = [double]$factoryNozzleOffsetsY[3] + 25; offset_source = (Get-FactoryOffsetSource 3); calibrated = $false }) 3) -eq $false) "Get-FactorySeedState: X on the table, Y 25 mm off -> edited (and an edited seed is not one of the nozzles a save is refused over)"
$gs = Get-FactorySeedState ([pscustomobject]@{ offset_x_mm = [double]$factoryNozzleOffsetsX[3]; offset_y_mm = [double]$factoryNozzleOffsetsY[3]; offset_source = (Get-FactoryOffsetSource 3); calibrated = $true }) 3
Check ($gs.seed -eq $false -and $gs.state -eq "calibrated") "Get-FactorySeedState: the table's numbers but calibrated -> calibrated, not the seed"
$gs = Get-FactorySeedState ([pscustomobject]@{ offset_x_mm = [double]$factoryNozzleOffsetsX[3]; offset_y_mm = [double]$factoryNozzleOffsetsY[3]; offset_source = "bottom camera 2026-11-01"; calibrated = $false }) 3
Check ($gs.seed -eq $false -and $gs.state -eq "other_source") "Get-FactorySeedState: the table's numbers under another source -> other_source, not the seed"
$gs = Get-FactorySeedState ([pscustomobject]@{ offset_x_mm = [double]$factoryNozzleOffsetsX[3]; offset_y_mm = [double]$factoryNozzleOffsetsY[3]; calibrated = $false }) 3
Check ($gs.seed -eq $false -and $gs.state -eq "no_source") "Get-FactorySeedState: no source at all -> no_source, not the seed"
$gs = Get-FactorySeedState ([pscustomobject]@{ offset_source = (Get-FactoryOffsetSource 3); calibrated = $false }) 3
Check ($gs.seed -eq $false -and $gs.state -eq "no_offsets") "Get-FactorySeedState: the factory source but no numbers -> no_offsets, not the seed"
# Never a read in the rule's code of what a fresh read would hide: the route has no path that writes a kept nozzle.
$seedRouteText = $seedBody
Check ($seedRouteText -match 'Get-FactorySeedState' -and $seedRouteText -notmatch 'kept_measured' -and $seedRouteText -notmatch '(?m)^\s*if\s*\(\$n\.calibrated') "the seed route decides with Get-FactorySeedState alone (no calibrated-only rule, no kept_measured)"

# --- save and apply-offsets never silently turn a measurement into the factory seed, and name what they change (P1 audit) ---
Reset-Files
$null = Invoke-Handler $getBody
$null = Invoke-Handler $applyBody @{} '{"record_id":"nozzle_axes-7","offset_frame":"nozzle_1","nozzles":{"4":{"offset_x_mm":66.5,"offset_y_mm":0.2}}}'
$c = Read-Json $calibFile
$stale = Read-Json $calibFile
$stale.nozzles."4".offset_x_mm = [Math]::Round([double]$factoryNozzleOffsetsX[4], 3); $stale.nozzles."4".offset_y_mm = [Math]::Round([double]$factoryNozzleOffsetsY[4], 3)
$stale.nozzles."4".offset_source = (Get-FactoryOffsetSource 4); $stale.nozzles."4".calibrated = $false
$hash0 = Get-FileHash64 $calibFile
$r = Invoke-Handler $saveBody @{} ($stale | ConvertTo-Json -Depth 8)
Check ($r.error -like "Calibration not saved: nozzle 4 holds a measured or operator-set offset*" -and $r.code -eq "nozzle_measured_to_seed" -and (Get-FileHash64 $calibFile) -eq $hash0) "save: a page copy that would turn a measured nozzle back into the factory seed is REFUSED (nozzle_measured_to_seed), and the file is unchanged"
$same = Read-Json $calibFile
$r = Invoke-Handler $saveBody @{} ($same | ConvertTo-Json -Depth 8)
Check ($r.success -and @($r.changed).Count -eq 0) "save: the same figures back are saved and change nothing (changed is empty)"
$edit = Read-Json $calibFile
$edit.nozzles."4".offset_x_mm = 67.25
$r = Invoke-Handler $saveBody @{} ($edit | ConvertTo-Json -Depth 8)
$f = Read-Json $calibFile
Check ($r.success -and @($r.changed).Count -eq 1 -and $r.changed[0].nozzle -eq 4 -and (Near $r.changed[0].was.offset_x_mm 66.5) -and (Near $r.changed[0].now.offset_x_mm 67.25) -and (Near $f.nozzles."4".offset_x_mm 67.25) -and $machineState.last -like "*measured or operator-set nozzle(s) changed: 4*") "save: a deliberate change of a measured nozzle IS saved, and the answer and the last line name it with the old and the new figure"
$edit = Read-Json $calibFile
$edit.nozzles."2".offset_x_mm = 23.5
$r = Invoke-Handler $saveBody @{} ($edit | ConvertTo-Json -Depth 8)
Check ($r.success -and @($r.changed).Count -eq 0) "save: changing a nozzle that is still the factory seed names nothing as changed (it was not measured)"
$r = Invoke-Handler $applyBody @{} '{"record_id":"nozzle_axes-8","offset_frame":"nozzle_1","nozzles":{"4":{"offset_x_mm":67.0,"offset_y_mm":0.25},"6":{"offset_x_mm":110.0,"offset_y_mm":0.1}}}'
Check ($r.success -and @($r.replaced).Count -eq 1 -and $r.replaced[0].nozzle -eq 4 -and (Near $r.replaced[0].was.offset_x_mm 67.25) -and (Near $r.replaced[0].now.offset_x_mm 67.0) -and $r.message -like "*replaced the measured or operator-set offset*") "apply-offsets: replacing a measured nozzle's offset is named in the answer (replaced: old and new), and a seed nozzle (6) is not named"
$r = Invoke-Handler $getBody
$hashG = Get-FileHash64 $calibFile
$r = Invoke-Handler $getBody
Check ((Get-FileHash64 $calibFile) -eq $hashG -and (Near $r.nozzles."4".offset_x_mm 67.0)) "get on an existing file never re-seeds: the measured nozzle and the file's bytes are as they were"

# --- the other branches of the same rule (P1 fix round, 2026-11-11) ---
# Nozzle 2 above is `edited` (factory source text, X 23.5): the third state the rule names. It is NAMED when a save changes it and it is NOT refused,
# so typing the factory figures back is a legitimate way to restore the seed. (A reviewer asked for every state of Get-FactorySeedState to be
# exercised through the routes, not only through the pure function.)
$back = Read-Json $calibFile
$back.nozzles."2".offset_x_mm = [Math]::Round([double]$factoryNozzleOffsetsX[2], 3)
$r = Invoke-Handler $saveBody @{} ($back | ConvertTo-Json -Depth 8)
$f = Read-Json $calibFile
Check ($r.success -and -not $r.error -and @($r.changed).Count -eq 1 -and $r.changed[0].nozzle -eq 2 -and (Near $r.changed[0].was.offset_x_mm 23.5) -and (Near $r.changed[0].now.offset_x_mm 22.25) -and (Near $f.nozzles."2".offset_x_mm 22.25) -and (Get-FactorySeedState $f.nozzles."2" 2).seed) "save: an EDITED nozzle put back to the factory figures is saved, not refused, and is named in changed (23.5 -> 22.25); it is the seed again"
$edit = Read-Json $calibFile
$edit.nozzles."5".offset_y_mm = 1.5
$null = Invoke-Handler $saveBody @{} ($edit | ConvertTo-Json -Depth 8)
$edit = Read-Json $calibFile
$edit.nozzles."5".offset_y_mm = 1.75
$r = Invoke-Handler $saveBody @{} ($edit | ConvertTo-Json -Depth 8)
Check ($r.success -and @($r.changed).Count -eq 1 -and $r.changed[0].nozzle -eq 5 -and (Near $r.changed[0].was.offset_y_mm 1.5) -and (Near $r.changed[0].now.offset_y_mm 1.75) -and $machineState.last -like "*changed: 5*") "save: changing an EDITED nozzle (factory source text, hand-typed Y) is named in changed with the old and the new figure (1.5 -> 1.75), and the last line says so"
$r = Invoke-Handler $applyBody @{} '{"record_id":"nozzle_axes-9","offset_frame":"nozzle_1","nozzles":{"5":{"offset_x_mm":87.0,"offset_y_mm":0.3}}}'
Check ($r.success -and @($r.replaced).Count -eq 1 -and $r.replaced[0].nozzle -eq 5 -and (Near $r.replaced[0].was.offset_y_mm 1.75) -and $r.replaced[0].was.calibrated -eq $false -and $r.message -like "*replaced the measured or operator-set offset*") "apply-offsets: replacing an EDITED nozzle's hand-typed figure is named in replaced (1.75 -> 0.3), not silent"

# A CALIBRATED nozzle that still carries the factory source text and the factory figures: only the calibrated flag tells it from the seed. A save that
# would clear the flag (a stale page copy: the flag is the one thing that page cannot know changed) is refused; an apply-offsets without a focus depth
# replaces its figures, names them, and keeps the flag.
Reset-Files
$null = Invoke-Handler $getBody
$c = Read-Json $calibFile
$c.nozzles."6".calibrated = $true
$null = Invoke-Handler $saveBody @{} ($c | ConvertTo-Json -Depth 8)
$f = Read-Json $calibFile
Check ($f.nozzles."6".calibrated -eq $true -and (Near $f.nozzles."6".offset_x_mm 109.6) -and $f.nozzles."6".offset_source -eq (Get-FactoryOffsetSource 6) -and (Get-FactorySeedState $f.nozzles."6" 6).state -eq "calibrated") "(setup) nozzle 6 is calibrated with the factory figures and the factory source text: the calibrated flag alone keeps it from being the seed"
$hash6 = Get-FileHash64 $calibFile
$stale6 = Read-Json $calibFile
$stale6.nozzles."6".calibrated = $false
$r = Invoke-Handler $saveBody @{} ($stale6 | ConvertTo-Json -Depth 8)
Check ($r.code -eq "nozzle_measured_to_seed" -and $r.error -like "Calibration not saved: nozzle 6 holds a measured or operator-set offset*calibrated*" -and (Get-FileHash64 $calibFile) -eq $hash6) "save: a page copy that would clear a CALIBRATED nozzle's flag (figures and source text equal the seed) is REFUSED with nozzle_measured_to_seed, and the file is byte-for-byte unchanged"
$r = Invoke-Handler $seedBody
$f = Read-Json $calibFile
$keptCodes = @{}; foreach ($k in @($r.kept)) { $keptCodes[[int]$k.nozzle] = [string]$k.code }
Check ($r.success -and $keptCodes[6] -eq "calibrated" -and $f.nozzles."6".calibrated -eq $true -and (@($r.seeded) -notcontains 6) -and (@($r.seeded) -contains 7)) "seed-from-factory keeps that calibrated nozzle (code calibrated) and still lists the plain seed nozzle 7 as seeded"
$r = Invoke-Handler $applyBody @{} '{"record_id":"nozzle_axes-10","offset_frame":"nozzle_1","nozzles":{"6":{"offset_x_mm":109.8,"offset_y_mm":0.05},"7":{"offset_x_mm":133.0,"offset_y_mm":0.0}}}'
$f = Read-Json $calibFile
Check ($r.success -and @($r.replaced).Count -eq 1 -and $r.replaced[0].nozzle -eq 6 -and $r.replaced[0].was.calibrated -eq $true -and $r.replaced[0].now.calibrated -eq $true -and (Near $r.replaced[0].was.offset_x_mm 109.6) -and (Near $r.replaced[0].now.offset_x_mm 109.8) -and $f.nozzles."6".calibrated -eq $true) "apply-offsets onto a CALIBRATED nozzle names it in replaced (109.6 -> 109.8, calibrated true before and after) and the seed nozzle 7 next to it is not named"

# Nozzles 9..12: the factory table has rows for all twelve and the head in this test fits eight. Each table row is exactly the seed by the pure function
# (so a later fit of nozzle 9..12 is protected the same way), 13 has no row, and the seed route and the save never touch an unfitted nozzle.
$all12 = $true
foreach ($i in 9..12) {
    $gs = Get-FactorySeedState ([pscustomobject]@{ offset_x_mm = [Math]::Round([double]$factoryNozzleOffsetsX[$i], 3); offset_y_mm = [Math]::Round([double]$factoryNozzleOffsetsY[$i], 3); offset_source = (Get-FactoryOffsetSource $i); calibrated = $false }) $i
    if (-not ($gs.seed -eq $true -and $gs.state -eq "")) { $all12 = $false; "  nozzle $i state: $($gs.state)" }
}
Check $all12 "Get-FactorySeedState: nozzles 9..12 given their table row, the factory source and calibrated false are exactly the seed"
$gs13 = Get-FactorySeedState ([pscustomobject]@{ offset_x_mm = 1.0; offset_y_mm = 0.0; offset_source = "x"; calibrated = $false }) 13
Check ($gs13.seed -eq $false -and $gs13.state -eq "not_in_table") "Get-FactorySeedState: nozzle 13 has no factory row -> not_in_table, never the seed"
Check ([int]$headCfg.nozzle_count -eq 8) "(setup) the head fits 8 nozzles in this test, so nozzles 9..12 are table rows but not fitted"
$r = Invoke-Handler $seedBody
Check ($r.success -and @($r.seeded | Where-Object { $_ -gt 8 }).Count -eq 0 -and @($r.kept | Where-Object { $_.nozzle -gt 8 }).Count -eq 0) "seed-from-factory on an 8-nozzle head lists no nozzle above 8 as seeded or kept"
$f = Read-Json $calibFile
Check (@($f.nozzles.PSObject.Properties | Where-Object { [int]$_.Name -gt 8 }).Count -eq 0) "and the file holds no nozzle above 8 (the route does not conjure rows for unfitted nozzles)"

# --- set-cam-center -----------------------------------------------------------------------
Reset-Files
$machineState.datum_set = $true; $machineState.datum_id = "feedc0ffee12"; $machineState.x = 205.125; $machineState.y = 58.5
$r = Invoke-Handler $camCenterBody
Check ($r.error -eq "No calibration file yet - open the calibration tab once so it is created" -and -not (Test-Path $calibFile)) "set-cam-center with no file refuses instead of writing a file holding only the centre"
[System.IO.File]::WriteAllText($calibFile, '{"offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":0,"offset_y_mm":0}}}', (New-Object System.Text.UTF8Encoding($false)))
$threw = $false
try { $r = Invoke-Handler $camCenterBody } catch { $threw = $true; "  threw: $_" }
$f = Read-Json $calibFile
Check (-not $threw -and $r.success -and (Near $f.bottom_camera_center.x_mm 205.125) -and (Near $f.bottom_camera_center.y_mm 58.5) -and $f.bottom_camera_center.set_by_operator -eq $true -and $f.bottom_camera_center.frame -eq "nozzle_1" -and $f.bottom_camera_center.datum_id -eq "feedc0ffee12") "set-cam-center on a parsed file without bottom_camera_center does not throw, and tags the frame and datum"
Check ($f.nozzles."1".offset_x_mm -eq 0 -and (Test-Path $bakFile)) "set-cam-center keeps the rest of the file and a .bak"
$machineState.datum_set = $false
$before = Get-FileHash64 $calibFile
$r = Invoke-Handler $camCenterBody
Check ($r.error -eq "No datum set in this session" -and (Get-FileHash64 $calibFile) -eq $before) "set-cam-center without a datum still refuses"
$machineState.datum_set = $true

# --- move-to-bottom-cam: refuse, never clamp ----------------------------------------------
Reset-Files
$null = Invoke-Handler $getBody
$null = Invoke-Handler $applyBody @{} '{"record_id":"nozzle_axes-7","offset_frame":"nozzle_1","bottom_camera_center":{"x_mm":231.5,"y_mm":61.25},"nozzles":{"3":{"offset_x_mm":44.25,"offset_y_mm":0.2,"focus_z_steps":640},"8":{"offset_x_mm":250.0,"offset_y_mm":0.0}}}'
$machineState.x = 100.0; $machineState.y = 100.0
$script:sent.Clear()
$r = Invoke-Handler $bottomCamBody @{ nozzle = "8" }
Check ($r.error -eq "Bottom-camera position for nozzle 8 (X=-18.5, Y=61.25) is outside the soft limits - re-measure the nozzle offsets (step 3)" -and -not ($script:sent | Where-Object { $_ -like "MOVE*" })) "move-to-bottom-cam refuses an out-of-limits target and sends no MOVE"
$c = Read-Json $calibFile
$c.nozzles.PSObject.Properties.Remove("5")
[System.IO.File]::WriteAllText($calibFile, ($c | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
$script:sent.Clear()
$r = Invoke-Handler $bottomCamBody @{ nozzle = "5" }
Check ($r.error -eq "Nozzle 5 has no offset in nozzle-calibration.json" -and $script:sent.Count -eq 0) "move-to-bottom-cam refuses a nozzle with no entry, with no 20 mm fallback"
$c.nozzles."6".offset_x_mm = $null
[System.IO.File]::WriteAllText($calibFile, ($c | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
$r = Invoke-Handler $bottomCamBody @{ nozzle = "6" }
Check ($r.error -eq "Nozzle 6 has no offset in nozzle-calibration.json" -and $script:sent.Count -eq 0) "move-to-bottom-cam refuses a nozzle whose offset is empty"
$script:sent.Clear()
$r = Invoke-Handler $bottomCamBody @{ nozzle = "3" }
# 231.5 - 44.25 = 187.25 mm: X from 100 is +87.25 mm = -43625 pulses (x_sign -1); Y 61.05 - 100 = -19475 pulses.
Check (-not $r.error -and ($script:sent -contains "MOVE(-43625)") -and ($script:sent -contains "MOVE(-19475)") -and ($script:sent -contains "GANTRY:10190q")) "move-to-bottom-cam inside the limits moves to centre - offset exactly"
Reset-Files
$script:sent.Clear()
$r = Invoke-Handler $bottomCamBody @{ nozzle = "3" }
Check ($r.error -like "Bottom camera centre not set*" -and $script:sent.Count -eq 0) "move-to-bottom-cam with no file refuses as before"

# --- H3 (2026-11-11): the bottom camera's centre carries the frame it was taught in ------------------------------------------------------------------------------
# «A position he saved stays until he changes or recalibrates it»: the centre is a gantry coordinate that belongs to the frame (the datum) it was taught in, and every
# nozzle's offset is worked out from it. set-cam-center and apply-offsets stamped it; the page's whole-file save (/api/calibration/save) did not, so a centre could be
# re-saved, or a stale tab could write an old one back, with no frame on it. Now the SERVER stamps it, once, in the save, and only when the centre's numbers change.
# The verdict is SHOWN, never a refusal (move-to-bottom-cam moves exactly as it did and carries the verdict in its answer); a centre with NO stamp is «unsigned», allowed
# and shown, not «another frame» (Get-DatumFrameVerdict says other_source for a record with no id; Get-BottomCamFrame handles that first). One shared comparison.
# ⚠ Not a safety function. Residuals, restated: the E-stop is single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no controller-
# or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is
# unproven. «Same frame» is the same Home corner: its repeatability is NOT MEASURED.
$h3Fixture = (Get-FileText (Join-Path $PSScriptRoot "fixtures/datum_frame_cases.json")) | ConvertFrom-Json
$h3Persian = '[؀-ۿ]'

# (a) the pure verdict, against the shared table (the page's twin, bcfFrame, is run against the same rows by scripts/test_frame_page.mjs)
$h3Cases = @($h3Fixture.centre_cases)
Check ($h3Cases.Count -ge 14) ("(H3) the shared table has its centre rows: " + $h3Cases.Count)
$h3Bad = @()
foreach ($hc in $h3Cases) {
    $hcentre = [pscustomobject]@{ x_mm = 1.0; y_mm = 2.0; datum_id = $hc.centre_id; datum_source = $hc.centre_source }
    $hv = Get-BottomCamFrame $hcentre ([string]$hc.now_id) ([string]$hc.now_source)
    $hok = ($hv.frame -ceq [string]$hc.frame -and $hv.how -ceq [string]$hc.how -and [bool]$hv.same -eq [bool]$hc.same -and [bool]$hv.other -eq [bool]$hc.other -and [bool]$hv.unsigned -eq [bool]$hc.unsigned)
    if (-not $hok) { $h3Bad += ($hc.name + " (got " + $hv.frame + "/" + $hv.how + ")") }
    if ([string]$hv.frame_fa -notmatch $h3Persian -or [string]$hv.frame_fa -match 'undefined|NaN|\[object') { $h3Bad += ($hc.name + " (its Persian sentence is missing or broken)") }
}
Check ($h3Bad.Count -eq 0) ("(H3) Get-BottomCamFrame answers every centre row of the shared table as the table says" + $(if ($h3Bad.Count -gt 0) { ": " + ($h3Bad -join "; ") } else { "" }))
# ...and never says «other» of a centre with no stamp, which is what Get-DatumFrameVerdict says of it (the decided legacy rule)
$h3Raw = Get-DatumFrameVerdict "" "" "sh-fedcba9876" "switch_home"
$h3Unsigned = Get-BottomCamFrame ([pscustomobject]@{ x_mm = 1.0; y_mm = 2.0 }) "sh-fedcba9876" "switch_home"
Check ($h3Raw.other -eq $true -and $h3Raw.how -eq "other_source" -and $h3Unsigned.other -eq $false -and $h3Unsigned.frame -eq "unsigned" -and $h3Unsigned.unsigned -eq $true -and $h3Unsigned.same -eq $false) "(H3) a centre with no stamp: the shared verdict says other_source, and the centre's own verdict says UNSIGNED (not other, not same) - handled explicitly, not refused on .other"
$h3NoCentre = Get-BottomCamFrame $null "sh-fedcba9876" "switch_home"
Check ($h3NoCentre.frame -eq "unsigned" -and $h3NoCentre.other -eq $false) "(H3) no centre object at all is unsigned, never another frame (and never an error)"
$h3Same = Get-BottomCamFrame ([pscustomobject]@{ x_mm = 1.0; y_mm = 2.0; datum_id = "sh-0123456789"; datum_source = "switch_home" }) "sh-0123456789" "switch_home"
Check ($h3Same.frame_fa -like "*تکرارپذیری Home*" -and $h3Same.frame_fa -like "*فرض نمی‌کند*") "(H3) the same frame is never said alone: with the home-switch datum the sentence also says «same frame» is the same Home corner and does not assume Home's repeatability is measured"
$h3SameMark = Get-BottomCamFrame ([pscustomobject]@{ x_mm = 1.0; y_mm = 2.0; datum_id = "0a1b2c3d4e5f"; datum_source = "mark" }) "0a1b2c3d4e5f" "mark"
Check ($h3SameMark.frame -eq "same" -and $h3SameMark.frame_fa -notlike "*تکرارپذیری Home*") "(H3) the Home caveat is about the home switches only: a mark in the same event is the same frame without it"
$h3Other = Get-BottomCamFrame ([pscustomobject]@{ x_mm = 1.0; y_mm = 2.0; datum_id = "sh-0123456789"; datum_source = "switch_home" }) "sh-fedcba9876" "switch_home"
Check ($h3Other.frame -eq "other" -and $h3Other.frame_fa -like "*sh-0123456789*" -and $h3Other.frame_fa -like "*sh-fedcba9876*" -and $h3Other.frame_fa -like "*رد نشد*") "(H3) another frame is named in Persian with BOTH ids, and the sentence says the move was not refused"
$h3Names = @($h3Fixture.source_names_fa)
$h3NameBad = @($h3Names | Where-Object { (Get-DatumSourceFa ([string]$_.source)) -cne [string]$_.fa })
Check ($h3Names.Count -ge 6 -and $h3NameBad.Count -eq 0) "(H3) the server's Persian source words are the table's (the page's datumSourceFa is held to the same rows)"
# the same function twice answers the same, and it changes nothing it was given
$h3C = [pscustomobject]@{ x_mm = 1.0; y_mm = 2.0; datum_id = "sh-0123456789"; datum_source = "switch_home" }
$h3Before = $h3C | ConvertTo-Json -Compress
$h3V1 = Get-BottomCamFrame $h3C "sh-fedcba9876" "switch_home"
$h3V2 = Get-BottomCamFrame $h3C "sh-fedcba9876" "switch_home"
Check (($h3V1 | ConvertTo-Json -Compress) -ceq ($h3V2 | ConvertTo-Json -Compress) -and ($h3C | ConvertTo-Json -Compress) -ceq $h3Before) "(H3) the verdict is pure: the same answer twice, and the centre it was given is unchanged"

# the datum in force is the one the server says is SET: datum_id alone names a datum that WAS in force (the server never clears it, a STOP only sets datum_set false)
$machineState.datum_set = $true; $machineState.datum_id = "sh-aaaaaaaaaa"; $machineState.datum_source = "switch_home"
$h3In = Get-DatumInForce
Check ($h3In.id -ceq "sh-aaaaaaaaaa" -and $h3In.source -ceq "switch_home") "(H3) Get-DatumInForce: with datum_set true the datum in force is machineState's id and source"
$machineState.datum_set = $false
$h3In = Get-DatumInForce
Check ($h3In.id -ceq "" -and $h3In.source -ceq "" -and [string]$machineState.datum_id -ceq "sh-aaaaaaaaaa") "(H3) Get-DatumInForce: with datum_set false NO datum is in force, although machineState still holds the old id (the server never clears it)"
$machineState.datum_set = $true
# the two sentences the server and the page both say are the fixture's (the page's twins are held to the same rows by scripts/test_frame_page.mjs)
Check ((Get-BcfReteachFa) -ceq [string]$h3Fixture.bcf_texts_fa.reteach -and (Get-BcfHomeNoteFa) -ceq [string]$h3Fixture.bcf_texts_fa.home_note) "(H3) the re-teach sentence and the Home note are the shared fixture's words (bcf_texts_fa)"
$h3ReUns = Get-BottomCamFrame ([pscustomobject]@{ x_mm = 1.0; y_mm = 2.0 }) "sh-fedcba9876" "switch_home"
$h3ReOth = Get-BottomCamFrame ([pscustomobject]@{ x_mm = 1.0; y_mm = 2.0; datum_id = "sh-0123456789"; datum_source = "switch_home" }) "sh-fedcba9876" "switch_home"
Check ($h3ReUns.frame_fa -like ("*" + [string]$h3Fixture.bcf_texts_fa.reteach + "*") -and $h3ReOth.frame_fa -like ("*" + [string]$h3Fixture.bcf_texts_fa.reteach + "*")) "(H3) the remedy in the unsigned and the other-frame sentences is a RE-TEACH (nozzle 1 centred first, the button REPLACES the saved centre with where the gantry stands), not a bare «register again»"
Check ($h3ReUns.frame_fa -like "*جایگزین می‌کند*" -and $h3ReUns.frame_fa -like "*نوک نازل ۱*" -and $h3ReOth.frame_fa -like "*جایگزین می‌کند*") "(H3) ...and it says in words that the saved centre is replaced and that nozzle 1 must be on the centre first"
Check ($h3ReOth.frame_fa -like "*مرکز منهای آفست نازل*" -and $h3ReOth.frame_fa -notlike "*با همین مختصات حرکت کرد*") "(H3) the other-frame sentence says the gantry went to centre MINUS the nozzle's offset, not «to exactly these coordinates»"
Check ($h3Same.frame_fa -like ("*" + [string]$h3Fixture.bcf_texts_fa.home_note + "*") -and $h3SameMark.frame_fa -notlike "*کارت فیدرها*") "(H3) the Home note is the shared sentence (it points to the Feeders card for whether Home's repeatability is measured; it does not claim either), and only for the home switches"
$h3Legacy = Get-BottomCamFrame ([pscustomobject]@{ x_mm = 1.0; y_mm = 2.0; datum_id = "0a1b2c3d4e5f"; datum_source = "switch_home" }) "sh-fedcba9876" "switch_home"
Check ($h3Legacy.frame -eq "same" -and $h3Legacy.unsigned -eq $true -and $h3ReUns.unsigned -eq $true -and $h3Legacy.how -eq "same_unsigned" -and $h3ReUns.how -eq "unstamped" -and $h3Legacy.frame_fa -like "*غیر از «بدون مهر قاب»*") "(H3) 'unsigned' is true both for a legacy id (frame same, how same_unsigned) and for a centre with no stamp (frame unsigned, how unstamped): the two are told apart by frame/how, and the legacy sentence says it is NOT the no-stamp case"

# (b) set-cam-center stamps the id AND the source
Reset-Files
$null = Invoke-Handler $getBody
$machineState.datum_set = $true; $machineState.datum_id = "sh-aaaaaaaaaa"; $machineState.datum_source = "switch_home"; $machineState.x = 205.125; $machineState.y = 58.5
$r = Invoke-Handler $camCenterBody
$f = Read-Json $calibFile
Check ($r.success -and $f.bottom_camera_center.datum_id -ceq "sh-aaaaaaaaaa" -and $f.bottom_camera_center.datum_source -ceq "switch_home" -and (Near $f.bottom_camera_center.x_mm 205.125)) "(H3) set-cam-center stores the datum in force: its id and its source"
$machineState.datum_source = ""
$r = Invoke-Handler $camCenterBody
$f = Read-Json $calibFile
Check ($r.success -and $f.bottom_camera_center.datum_id -ceq "sh-aaaaaaaaaa" -and $null -eq $f.bottom_camera_center.datum_source) "(H3) set-cam-center with no source known stores no source (null), not an empty text"
$machineState.datum_source = "switch_home"
$null = Invoke-Handler $camCenterBody

# (c) the save stamps the centre, once, on the server
function Send-H3Save([scriptblock]$h3Mutate) {
    $h3Body = Read-Json $calibFile
    & $h3Mutate $h3Body
    return (Invoke-Handler $saveBody @{} ($h3Body | ConvertTo-Json -Depth 8))
}
$nozBefore = (Read-Json $calibFile).nozzles | ConvertTo-Json -Depth 8 -Compress
# c1: the page rewrote the centre as a NEW object with no stamp, same numbers, after a Reset to another frame: the stored stamp stays
$machineState.datum_id = "sh-bbbbbbbbbb"
$r = Send-H3Save { param($b) $b.bottom_camera_center = [pscustomobject]@{ x_mm = [double]$b.bottom_camera_center.x_mm; y_mm = [double]$b.bottom_camera_center.y_mm; set_by_operator = $true } }
$f = Read-Json $calibFile
Check ($r.success -and $r.centre_stamp.action -eq "kept" -and $f.bottom_camera_center.datum_id -ceq "sh-aaaaaaaaaa" -and $f.bottom_camera_center.datum_source -ceq "switch_home") "(H3) a save whose centre has the same numbers and NO stamp (the page's own rewrite) keeps the stored stamp: a page that omits the field cannot erase it, and a new datum in force does not re-stamp it"
Check ((($f.nozzles | ConvertTo-Json -Depth 8 -Compress) -ceq $nozBefore)) "(H3) the stamping touches the centre only: every nozzle is as it was"
# c2: a forged stamp (the datum in force now) on unchanged numbers is ignored
$r = Send-H3Save { param($b) $b.bottom_camera_center | Add-Member -NotePropertyName datum_id -NotePropertyValue "sh-bbbbbbbbbb" -Force; $b.bottom_camera_center | Add-Member -NotePropertyName datum_source -NotePropertyValue "mark" -Force }
$f = Read-Json $calibFile
Check ($r.success -and $r.centre_stamp.action -eq "kept" -and $f.bottom_camera_center.datum_id -ceq "sh-aaaaaaaaaa" -and $f.bottom_camera_center.datum_source -ceq "switch_home") "(H3) a forged stamp on unchanged numbers is ignored: the stored one stays (a page that forges the field cannot invent a frame)"
$r = Send-H3Save { param($b) $b.bottom_camera_center | Add-Member -NotePropertyName datum_id -NotePropertyValue ([pscustomobject]@{ a = 1 }) -Force }
$f = Read-Json $calibFile
Check ($r.success -and $r.centre_stamp.action -eq "kept" -and $f.bottom_camera_center.datum_id -ceq "sh-aaaaaaaaaa") "(H3) a stamp of the wrong type on unchanged numbers is ignored the same way"
# c3: changed numbers and no stamp: stamped with the datum in force NOW (id and source), by the server
$r = Send-H3Save { param($b) $b.bottom_camera_center = [pscustomobject]@{ x_mm = [double]$b.bottom_camera_center.x_mm + 1.5; y_mm = [double]$b.bottom_camera_center.y_mm; set_by_operator = $true } }
$f = Read-Json $calibFile
Check ($r.success -and $r.centre_stamp.action -eq "stamped" -and $r.centre_stamp.datum_id -ceq "sh-bbbbbbbbbb" -and $f.bottom_camera_center.datum_id -ceq "sh-bbbbbbbbbb" -and $f.bottom_camera_center.datum_source -ceq "switch_home" -and (Near $f.bottom_camera_center.x_mm 206.625)) "(H3) a save whose centre CHANGED is stamped by the server with the datum in force (id and source)"
Check ($machineState.last -like "*bottom camera centre stamped with datum sh-bbbbbbbbbb*") "(H3) the stamp is named in the machine's last message"
# c4: a stale tab: OLD numbers carrying the OLD stamp over a newer centre: stored unsigned, never stamped current
$r = Send-H3Save { param($b) $b.bottom_camera_center = [pscustomobject]@{ x_mm = 205.125; y_mm = 58.5; set_by_operator = $true; datum_id = "sh-aaaaaaaaaa"; datum_source = "switch_home" } }
$f = Read-Json $calibFile
Check ($r.success -and $r.centre_stamp.action -eq "cleared" -and $null -eq $f.bottom_camera_center.datum_id -and $null -eq $f.bottom_camera_center.datum_source -and (Near $f.bottom_camera_center.x_mm 205.125)) "(H3) a stale tab (old numbers with the OLD stamp over a newer centre) is stored UNSIGNED: it is never stamped as current, and its numbers are not refused or changed"
Check ($machineState.last -like "*bottom camera centre stored UNSIGNED*") "(H3) ...and the last message says the centre was stored unsigned"
# c5: changed numbers carrying the STORED stamp: a stale tab (it loaded the stored centre, then another tab re-taught it under the SAME frame, then a Reset made another frame the
# datum in force) or a hand-made request. The server cannot vouch for it, so it is stored UNSIGNED, never stamped with the datum in force now: C1 was taught in the old frame, and
# stamping it with the new one would make it read as «same frame» and silence the one question this stamp exists for.
$null = Invoke-Handler $camCenterBody
$h3Stored = (Read-Json $calibFile).bottom_camera_center
$machineState.datum_id = "sh-cccccccccc"
$r = Send-H3Save { param($b) $b.bottom_camera_center | Add-Member -NotePropertyName y_mm -NotePropertyValue ([double]$b.bottom_camera_center.y_mm - 2.0) -Force }
$f = Read-Json $calibFile
Check ($h3Stored.datum_id -ceq "sh-bbbbbbbbbb" -and $r.success -and $r.centre_stamp.action -eq "cleared" -and $null -eq $f.bottom_camera_center.datum_id -and $null -eq $f.bottom_camera_center.datum_source -and (Near $f.bottom_camera_center.y_mm ([double]$h3Stored.y_mm - 2.0))) "(H3) changed numbers on a copy that carries the STORED stamp (a stale tab, or a hand-made request) are stored UNSIGNED, never stamped with the datum in force now; the numbers are saved as sent"
Check ($machineState.last -like "*bottom camera centre stored UNSIGNED*") "(H3) ...and the last message says the centre was stored unsigned"
# the same with the stale copy's own stamp being ANOTHER one, and with only a source on it: any stamp on a changed centre is a copy, not a re-teach
$null = Invoke-Handler $camCenterBody
$r = Send-H3Save { param($b) $b.bottom_camera_center | Add-Member -NotePropertyName x_mm -NotePropertyValue ([double]$b.bottom_camera_center.x_mm + 3.0) -Force; $b.bottom_camera_center | Add-Member -NotePropertyName datum_id -NotePropertyValue "sh-zzzzzzzzzz" -Force }
$f = Read-Json $calibFile
Check ($r.success -and $r.centre_stamp.action -eq "cleared" -and $null -eq $f.bottom_camera_center.datum_id) "(H3) a changed centre carrying ANOTHER id than the stored one is stored unsigned (the old stale-tab rule, unchanged)"
$null = Invoke-Handler $camCenterBody
$r = Send-H3Save { param($b) $b.bottom_camera_center = [pscustomobject]@{ x_mm = [double]$b.bottom_camera_center.x_mm + 3.0; y_mm = [double]$b.bottom_camera_center.y_mm; set_by_operator = $true; datum_source = "switch_home" } }
$f = Read-Json $calibFile
Check ($r.success -and $r.centre_stamp.action -eq "cleared" -and $null -eq $f.bottom_camera_center.datum_id -and $null -eq $f.bottom_camera_center.datum_source) "(H3) a changed centre carrying ONLY a source is also a copy: stored unsigned (a source alone is a stamp on it)"
# ...while a re-teach, which is what the page always sends (a NEW centre object with no stamp), is stamped with the datum in force
$r = Send-H3Save { param($b) $b.bottom_camera_center = [pscustomobject]@{ x_mm = [double]$b.bottom_camera_center.x_mm + 3.0; y_mm = [double]$b.bottom_camera_center.y_mm; set_by_operator = $true } }
$f = Read-Json $calibFile
Check ($r.success -and $r.centre_stamp.action -eq "stamped" -and $f.bottom_camera_center.datum_id -ceq "sh-cccccccccc" -and $f.bottom_camera_center.datum_source -ceq "switch_home") "(H3) a changed centre with NO stamp (a re-teach: the page's own new object) is stamped with the datum in force"
# c6: changed while NO datum is in force: no frame to claim, stored unsigned. Two ways to have none: the id is empty (never had one), or datum_set is false while the id is
# still there (a STOP, a Disarm or a ZMC reconnect only set datum_set false: the server never clears the id, so the id alone would be a datum that WAS in force)
$machineState.datum_id = ""; $machineState.datum_source = ""
$r = Send-H3Save { param($b) $b.bottom_camera_center = [pscustomobject]@{ x_mm = 210.0; y_mm = 60.0; set_by_operator = $true } }
$f = Read-Json $calibFile
Check ($r.success -and $r.centre_stamp.action -eq "unsigned" -and $null -eq $f.bottom_camera_center.datum_id -and (Near $f.bottom_camera_center.x_mm 210.0)) "(H3) a changed centre saved while no datum is in force (no id) is stored unsigned (there is no frame to stamp it with)"
$machineState.datum_set = $false; $machineState.datum_id = "sh-staleoldid0"; $machineState.datum_source = "switch_home"
$r = Send-H3Save { param($b) $b.bottom_camera_center = [pscustomobject]@{ x_mm = 211.0; y_mm = 61.0; set_by_operator = $true } }
$f = Read-Json $calibFile
Check ($r.success -and $r.centre_stamp.action -eq "unsigned" -and $null -eq $r.centre_stamp.datum_id -and $null -eq $f.bottom_camera_center.datum_id -and $null -eq $f.bottom_camera_center.datum_source -and (Near $f.bottom_camera_center.x_mm 211.0) -and $machineState.last -like "*stored UNSIGNED*") "(H3) a changed centre saved with datum_set FALSE while the old id is still in machineState (STOP, Disarm, ZMC reconnect) is stored unsigned: a datum that is no longer in force is not claimed (the page's own bcfNow() says the same)"
# ...and unchanged numbers under datum_set false keep the stored stamp (the stamp is the stored one's, whatever is in force)
$machineState.datum_set = $true; $machineState.datum_id = "sh-aaaaaaaaaa"; $machineState.datum_source = "switch_home"
$null = Invoke-Handler $camCenterBody
$machineState.datum_set = $false
$r = Send-H3Save { param($b) $b.bottom_camera_center = [pscustomobject]@{ x_mm = [double]$b.bottom_camera_center.x_mm; y_mm = [double]$b.bottom_camera_center.y_mm; set_by_operator = $true } }
$f = Read-Json $calibFile
Check ($r.success -and $r.centre_stamp.action -eq "kept" -and $f.bottom_camera_center.datum_id -ceq "sh-aaaaaaaaaa") "(H3) unchanged numbers under datum_set false keep the stored stamp"
$machineState.datum_set = $true
# c6c: a changed centre that is a PLACEHOLDER (not set by the operator: the factory seed's 210/55, a stale copy) is never stamped: a prediction is not a taught position
$machineState.datum_id = "sh-bbbbbbbbbb"
$r = Send-H3Save { param($b) $b.bottom_camera_center = [pscustomobject]@{ x_mm = 210.0; y_mm = 55.0; set_by_operator = $false } }
$f = Read-Json $calibFile
Check ($r.success -and $r.centre_stamp.action -eq "unsigned" -and $null -eq $f.bottom_camera_center.datum_id -and $f.bottom_camera_center.set_by_operator -eq $false -and $machineState.last -like "*stored UNSIGNED*placeholder*") "(H3) a changed centre that is a placeholder (set_by_operator false) is stored unsigned, never stamped with the datum in force (a prediction labelled as taught)"
$r = Send-H3Save { param($b) $b.bottom_camera_center = [pscustomobject]@{ x_mm = 212.0; y_mm = 56.0 } }
$f = Read-Json $calibFile
Check ($r.success -and $r.centre_stamp.action -eq "unsigned" -and $null -eq $f.bottom_camera_center.datum_id) "(H3) ...and so is a changed centre with no set_by_operator at all"
# c7: an unsigned centre with the same numbers stays unsigned, whatever datum is in force: a stamp is never invented
$machineState.datum_set = $false; $machineState.datum_id = ""; $machineState.datum_source = ""
$r = Send-H3Save { param($b) $b.bottom_camera_center = [pscustomobject]@{ x_mm = 210.0; y_mm = 60.0; set_by_operator = $true } }
$f = Read-Json $calibFile
Check ($r.centre_stamp.action -eq "unsigned" -and $null -eq $f.bottom_camera_center.datum_id) "(H3) c7 set-up: the centre is stored unsigned (it changed while no datum was in force)"
$machineState.datum_set = $true
$machineState.datum_id = "sh-dddddddddd"; $machineState.datum_source = "switch_home"
$r = Send-H3Save { param($b) $b.bottom_camera_center = [pscustomobject]@{ x_mm = [double]$b.bottom_camera_center.x_mm; y_mm = [double]$b.bottom_camera_center.y_mm; set_by_operator = $true } }
$f = Read-Json $calibFile
Check ($r.success -and $r.centre_stamp.action -eq "kept" -and $null -eq $f.bottom_camera_center.datum_id) "(H3) an UNSIGNED centre saved again with the same numbers stays unsigned: the save does not invent a stamp for a position nobody re-taught"
# c8: the numbers are not numbers: no frame is claimed (and the save is not turned into a refusal by the stamping)
$r = Send-H3Save { param($b) $b.bottom_camera_center = [pscustomobject]@{ x_mm = "abc"; y_mm = 5; set_by_operator = $true; datum_id = "sh-dddddddddd" } }
$f = Read-Json $calibFile
Check ($r.success -and $r.centre_stamp.action -eq "cleared" -and $null -eq $f.bottom_camera_center.datum_id) "(H3) a centre whose numbers are not both numbers gets no stamp, whatever it carries"
# c8b: ...and with NO stamp on it at all, while a datum is in force: still no frame is claimed (the stamp must not be handed to numbers that are not a position)
$machineState.datum_id = "sh-dddddddddd"; $machineState.datum_source = "switch_home"
$r = Send-H3Save { param($b) $b.bottom_camera_center = [pscustomobject]@{ x_mm = "abc"; y_mm = 5; set_by_operator = $true } }
$f = Read-Json $calibFile
Check ($r.success -and $r.centre_stamp.action -eq "cleared" -and $null -eq $r.centre_stamp.datum_id -and $null -eq $f.bottom_camera_center.datum_id -and $null -eq $f.bottom_camera_center.datum_source) "(H3) a centre with no stamp whose numbers are not both numbers is stored UNSIGNED while a datum is in force: no frame is claimed for it"
$r = Send-H3Save { param($b) $b.bottom_camera_center = [pscustomobject]@{ y_mm = 5; set_by_operator = $true } }
$f = Read-Json $calibFile
Check ($r.success -and $r.centre_stamp.action -eq "cleared" -and $null -eq $f.bottom_camera_center.datum_id) "(H3) a centre with no x_mm is stored unsigned the same way"
# c9: no centre at all in the body: nothing to stamp, nothing thrown; the save is as before (the body is written as it is), but a TAUGHT centre it drops is NAMED
$null = Invoke-Handler $camCenterBody
$threw = $false
try { $r = Send-H3Save { param($b) $b.PSObject.Properties.Remove("bottom_camera_center") } } catch { $threw = $true; "  threw: $_" }
$f = Read-Json $calibFile
Check (-not $threw -and $r.success -and $r.centre_stamp.action -eq "none" -and $null -eq $f.bottom_camera_center) "(H3) a body with no centre object is saved as before and stamps nothing"
Check ($r.centre_stamp.centre_dropped -eq $true -and $r.centre_stamp.why -like "*no bottom_camera_center object*" -and $machineState.last -like "*bottom camera centre DROPPED*") "(H3) ...but the taught centre it drops from the file is NAMED in the answer (centre_dropped) and in the last message, never silent"
foreach ($h3Odd in @(5, "x", @(1, 2))) {
    $null = Invoke-Handler $camCenterBody
    $r = Send-H3Save { param($b) $b.bottom_camera_center = $h3Odd }
    Check ($r.success -and $r.centre_stamp.action -eq "none" -and $r.centre_stamp.centre_dropped -eq $true) ("(H3) a centre that is not an object (" + (ConvertTo-Json $h3Odd -Compress) + ") is saved as before, stamps nothing, and the dropped taught centre is named")
}
# nothing is claimed dropped when the file held no taught centre: a placeholder, or no file
$null = Invoke-Handler $camCenterBody
$h3Ph = Read-Json $calibFile
$h3Ph.bottom_camera_center = [pscustomobject]@{ x_mm = 210.0; y_mm = 55.0; set_by_operator = $false }
[System.IO.File]::WriteAllText($calibFile, ($h3Ph | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
$r = Send-H3Save { param($b) $b.PSObject.Properties.Remove("bottom_camera_center") }
Check ($r.success -and $r.centre_stamp.action -eq "none" -and $r.centre_stamp.centre_dropped -eq $false -and $machineState.last -notlike "*DROPPED*") "(H3) a placeholder in the file is not a taught centre: dropping it is not named"
# c10: there is no file yet to compare with (a first save), a datum in force: stamped (the centre is new)
Reset-Files
$null = Invoke-Handler $getBody
$machineState.datum_id = "sh-eeeeeeeeee"; $machineState.datum_source = "switch_home"
$r = Send-H3Save { param($b) $b.bottom_camera_center = [pscustomobject]@{ x_mm = 222.0; y_mm = 66.0; set_by_operator = $true } }
$f = Read-Json $calibFile
Check ($r.success -and $r.centre_stamp.action -eq "stamped" -and $f.bottom_camera_center.datum_id -ceq "sh-eeeeeeeeee") "(H3) the seed's placeholder centre (not set by the operator) replaced by a taught one is stamped with the datum in force"

# c11: the comparison of the numbers has edges, tested on BOTH sides. «The same» is exact to a nanometre (the page sends back the numbers it read, which round-trip): a change
# of a micron, of one command step (10 um) or of a millimetre under ANOTHER datum is a RE-TEACH in the new frame and must be stamped with it (a Reset into a different Home frame
# followed by a re-teach that moved the centre by less than a millimetre must not keep the OLD frame's stamp: that is a false label on a coordinate just taught in the new frame).
function Put-H3Taught([string]$h3Id) {
    Reset-Files
    $null = Invoke-Handler $getBody
    $machineState.datum_set = $true; $machineState.datum_id = $h3Id; $machineState.datum_source = "switch_home"; $machineState.x = 205.125; $machineState.y = 58.5
    $null = Invoke-Handler $camCenterBody
}
function Test-H3Edge([string]$h3Name, [double]$h3Dx, [double]$h3Dy, [string]$h3Expect) {
    Put-H3Taught "sh-aaaaaaaaaa"
    $machineState.datum_id = "sh-bbbbbbbbbb"
    $h3r = Send-H3Save { param($b) $b.bottom_camera_center = [pscustomobject]@{ x_mm = [double]$b.bottom_camera_center.x_mm + $h3Dx; y_mm = [double]$b.bottom_camera_center.y_mm + $h3Dy; set_by_operator = $true } }
    $h3f = Read-Json $calibFile
    $h3want = $(if ($h3Expect -eq "kept") { "sh-aaaaaaaaaa" } else { "sh-bbbbbbbbbb" })
    Check ($h3r.success -and $h3r.centre_stamp.action -eq $h3Expect -and $h3f.bottom_camera_center.datum_id -ceq $h3want) ("(H3) the centre's numbers " + $h3Name + ": " + $h3Expect + " (stamp " + $h3want + ")")
}
Test-H3Edge "differ by 1e-12 mm in x and y (below the nanometre)" 1e-12 (-1e-12) "kept"
Test-H3Edge "differ by 5e-10 mm in x (still below the nanometre)" 5e-10 0 "kept"
Test-H3Edge "differ by 2e-9 mm in x (just above the nanometre)" 2e-9 0 "stamped"
Test-H3Edge "differ by one micron in x only (0.001 mm)" 0.001 0 "stamped"
Test-H3Edge "differ by one micron in y only (0.001 mm)" 0 0.001 "stamped"
Test-H3Edge "differ by one command step (0.01 mm) in x" 0.01 0 "stamped"
Test-H3Edge "differ by 0.5 mm in y" 0 0.5 "stamped"
Test-H3Edge "do not differ at all" 0 0 "kept"

# (d) apply-offsets keeps the MEASUREMENT SESSION's datum id (not the one in force now) and its source when the body names it
Reset-Files
$null = Invoke-Handler $getBody
$machineState.datum_set = $true; $machineState.datum_id = "sh-eeeeeeeeee"; $machineState.datum_source = "switch_home"
$r = Invoke-Handler $applyBody @{} '{"record_id":"nozzle_axes-h3a","offset_frame":"nozzle_1","datum_id":"0a1b2c3d4e5f","datum_source":"mark","bottom_camera_center":{"x_mm":231.5,"y_mm":61.25},"nozzles":{"3":{"offset_x_mm":44.25,"offset_y_mm":0.2,"focus_z_steps":640}}}'
$f = Read-Json $calibFile
Check ($r.success -and $f.bottom_camera_center.datum_id -ceq "0a1b2c3d4e5f" -and $f.bottom_camera_center.datum_source -ceq "mark") "(H3) apply-offsets keeps the BODY's datum id and source (the measurement session's), not the datum in force now (sh-eeeeeeeeee)"
$r = Invoke-Handler $applyBody @{} '{"record_id":"nozzle_axes-h3b","offset_frame":"nozzle_1","datum_id":"0a1b2c3d4e5f","bottom_camera_center":{"x_mm":231.5,"y_mm":61.25},"nozzles":{"3":{"offset_x_mm":44.25,"offset_y_mm":0.2,"focus_z_steps":640}}}'
$f = Read-Json $calibFile
Check ($r.success -and $f.bottom_camera_center.datum_id -ceq "0a1b2c3d4e5f" -and $null -eq $f.bottom_camera_center.datum_source) "(H3) apply-offsets with an id and no source keeps the id and stores no source (it does not borrow the source in force now)"
$r = Invoke-Handler $applyBody @{} '{"record_id":"nozzle_axes-h3c","offset_frame":"nozzle_1","bottom_camera_center":{"x_mm":231.5,"y_mm":61.25},"nozzles":{"3":{"offset_x_mm":44.25,"offset_y_mm":0.2,"focus_z_steps":640}}}'
$f = Read-Json $calibFile
Check ($r.success -and $null -eq $f.bottom_camera_center.datum_id -and $null -eq $f.bottom_camera_center.datum_source) "(H3) apply-offsets with no datum in the body stores a centre with no stamp (UNSIGNED), not the datum in force now"
$before = Get-FileHash64 $calibFile
$r = Invoke-Handler $applyBody @{} '{"record_id":"nozzle_axes-h3d","offset_frame":"nozzle_1","datum_id":"0a1b2c3d4e5f","datum_source":5,"bottom_camera_center":{"x_mm":231.5,"y_mm":61.25},"nozzles":{"3":{"offset_x_mm":44.25,"offset_y_mm":0.2}}}'
Check ($r.error -eq "Offsets not applied: datum_source must be text" -and (Get-FileHash64 $calibFile) -eq $before) "(H3) apply-offsets refuses a datum_source that is not text and changes nothing"

# (e) move-to-bottom-cam carries the verdict in its answer, before any motion, and is NOT refused for another frame or for a missing stamp
function Move-H3([string]$noz) {
    $machineState.x = 100.0; $machineState.y = 100.0
    $script:sent.Clear()
    return (Invoke-Handler $bottomCamBody @{ nozzle = $noz })
}
function Put-H3Centre([string]$h3Id, [string]$h3Src) {
    $h3Json = '{"record_id":"nozzle_axes-h3m","offset_frame":"nozzle_1",'
    if ($h3Id) { $h3Json += '"datum_id":"' + $h3Id + '",' }
    if ($h3Src) { $h3Json += '"datum_source":"' + $h3Src + '",' }
    $h3Json += '"bottom_camera_center":{"x_mm":231.5,"y_mm":61.25},"nozzles":{"3":{"offset_x_mm":44.25,"offset_y_mm":0.2,"focus_z_steps":640}}}'
    $h3r = Invoke-Handler $applyBody @{} $h3Json
    return $h3r
}
$null = Put-H3Centre "sh-0123456789" "switch_home"
$machineState.datum_set = $true; $machineState.datum_id = "sh-0123456789"; $machineState.datum_source = "switch_home"
$r = Move-H3 "3"
Check (-not $r.error -and $r.bottom_cam_frame.frame -eq "same" -and $r.bottom_cam_frame.how -eq "same_id" -and $r.bottom_cam_frame.frame_fa -like "*تکرارپذیری Home*" -and ($script:sent -contains "MOVE(-43625)") -and ($script:sent -contains "GANTRY:10190q")) "(H3) move-to-bottom-cam, the centre of the frame in force: the answer says same (with the Home caveat) and the move is exactly as before"
Check ($null -ne $r.x -and $null -ne $r.last -and $null -ne $r.armed -and $r.last -like "*Bottom Camera*") "(H3) the answer is still the machine's state (x, last, armed) with the verdict beside it"
Check ($machineState.Keys -notcontains "bottom_cam_frame") "(H3) the verdict is carried by a copy of the state: the machine's own state never holds it"
$machineState.datum_id = "sh-fedcba9876"
$r = Move-H3 "3"
Check (-not $r.error -and $r.bottom_cam_frame.frame -eq "other" -and $r.bottom_cam_frame.how -eq "other_frame_changed" -and $r.bottom_cam_frame.other -eq $true -and $r.bottom_cam_frame.frame_fa -like "*sh-0123456789*" -and $r.bottom_cam_frame.frame_fa -like "*sh-fedcba9876*") "(H3) a centre of ANOTHER frame: the answer says other, names both ids in Persian..."
Check (($script:sent -contains "MOVE(-43625)") -and ($script:sent -contains "MOVE(-19475)") -and ($script:sent -contains "GANTRY:10190q")) "(H3) ...and the gantry still moves to exactly the same target and the light still goes on: shown, never refused, never re-based, never clamped"
Check ($r.bottom_cam_frame.centre_datum_id -ceq "sh-0123456789" -and $r.bottom_cam_frame.datum_id -ceq "sh-fedcba9876") "(H3) the verdict carries both ids, so the page can say which is which"
$null = Put-H3Centre "" ""
$r = Move-H3 "3"
Check (-not $r.error -and $r.bottom_cam_frame.frame -eq "unsigned" -and $r.bottom_cam_frame.other -eq $false -and $r.bottom_cam_frame.unsigned -eq $true -and ($script:sent -contains "MOVE(-43625)") -and ($script:sent -contains "GANTRY:10190q")) "(H3) a centre with no stamp (taught before H3): the answer says UNSIGNED (not another frame) and the move is exactly as before"
$null = Put-H3Centre "0a1b2c3d4e5f" "mark"
$machineState.datum_id = "0a1b2c3d4e5f"; $machineState.datum_source = "mark"
$r = Move-H3 "3"
Check (-not $r.error -and $r.bottom_cam_frame.frame -eq "same" -and $r.bottom_cam_frame.how -eq "same_id" -and $r.bottom_cam_frame.frame_fa -notlike "*تکرارپذیری Home*") "(H3) a centre taught under a mark, the same mark event in force: same frame"
$machineState.datum_id = "ffeeddccbbaa"
$r = Move-H3 "3"
Check (-not $r.error -and $r.bottom_cam_frame.frame -eq "other" -and $r.bottom_cam_frame.how -eq "other_event" -and ($script:sent -contains "MOVE(-43625)")) "(H3) a centre taught under one mark, another mark in force: other (another event), and the move still happens"
$machineState.datum_id = ""; $machineState.datum_source = ""
$r = Move-H3 "3"
Check (-not $r.error -and $r.bottom_cam_frame.frame -eq "no_datum" -and $r.bottom_cam_frame.other -eq $false -and $r.bottom_cam_frame.same -eq $false -and ($script:sent -contains "MOVE(-43625)")) "(H3) with no datum in force the verdict is no_datum (neither same nor other) and the move is exactly as before"
# no datum in force by datum_set, with the old id still there (a STOP, a Disarm, a ZMC reconnect): the verdict says no_datum, as the page's bcfNow() does, not «same» or «other»
$null = Put-H3Centre "sh-0123456789" "switch_home"
$machineState.datum_set = $false; $machineState.datum_id = "sh-0123456789"; $machineState.datum_source = "switch_home"
$r = Move-H3 "3"
Check (-not $r.error -and $r.bottom_cam_frame.frame -eq "no_datum" -and $r.bottom_cam_frame.same -eq $false -and $r.bottom_cam_frame.other -eq $false -and $null -eq $r.bottom_cam_frame.datum_id -and ($script:sent -contains "MOVE(-43625)")) "(H3) with datum_set false and the old id still in machineState the verdict is no_datum (never same, never other) and the move is exactly as before"
$machineState.datum_set = $true
$machineState.datum_id = "sh-fedcba9876"
$r = Move-H3 "3"
Check ($r.bottom_cam_frame.frame -eq "other" -and $r.bottom_cam_frame.datum_id -ceq "sh-fedcba9876") "(H3) ...and with datum_set true the same id is a datum in force again"
# another SOURCE in force (a home-switch centre while a mark is in force, and the reverse) is shown as other_source and is never a refusal either: a verdict, not a gate
$machineState.datum_id = "ffeeddccbbaa"; $machineState.datum_source = "mark"
$r = Move-H3 "3"
Check (-not $r.error -and $r.bottom_cam_frame.frame -eq "other" -and $r.bottom_cam_frame.how -eq "other_source" -and ($script:sent -contains "MOVE(-43625)") -and ($script:sent -contains "MOVE(-19475)") -and ($script:sent -contains "GANTRY:10190q")) "(H3) a home-switch centre while a MARK is in force: other (another source), shown, never a refusal, and the same MOVE frames"
$null = Put-H3Centre "0a1b2c3d4e5f" "mark"
$machineState.datum_id = "sh-fedcba9876"; $machineState.datum_source = "switch_home"
$r = Move-H3 "3"
Check (-not $r.error -and $r.bottom_cam_frame.frame -eq "other" -and $r.bottom_cam_frame.how -eq "other_source" -and ($script:sent -contains "MOVE(-43625)") -and ($script:sent -contains "MOVE(-19475)") -and ($script:sent -contains "GANTRY:10190q")) "(H3) a mark centre while the home switches are in force: other (another source), shown, never a refusal, and the same MOVE frames"
# a refusal carries no verdict: it is what it always was
$machineState.datum_id = "sh-0123456789"; $machineState.datum_source = "switch_home"
$c = Read-Json $calibFile
$c.nozzles.PSObject.Properties.Remove("5")
[System.IO.File]::WriteAllText($calibFile, ($c | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
$r = Move-H3 "5"
Check ($r.error -eq "Nozzle 5 has no offset in nozzle-calibration.json" -and $null -eq $r.bottom_cam_frame -and -not ($script:sent | Where-Object { $_ -like "MOVE*" })) "(H3) a refusal is what it always was: no verdict in it, and nothing moved"

# --- Set-Datum ------------------------------------------------------------------------------
Set-Datum 680 0 "corner_manual"
$id1 = $machineState.datum_id; $at1 = $machineState.datum_at
Set-Datum 680 0 "corner_manual"
$id2 = $machineState.datum_id
$atOk = $false
try { $null = [DateTime]::Parse($at1, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind); $atOk = $at1.EndsWith("Z") -or $at1.EndsWith("+00:00") } catch {}
Check ($id1 -match '^[0-9a-f]{12}$' -and $id2 -match '^[0-9a-f]{12}$' -and $id1 -ne $id2 -and $atOk -and $machineState.datum_set) "Set-Datum twice gives two different datum_id values, with a UTC datum_at"

# --- R bookkeeping ----------------------------------------------------------------------------
$script:sent.Clear()
$deg0 = [double]$machineState.rotations["r_1"]; $st0 = [int]$machineState.r_steps["r_1"]
$r = Invoke-Handler $headRBody @{ nozzle = "1"; steps = "1600" }
$d1 = [double]$machineState.rotations["r_1"] - $deg0
Check (-not $r.error -and [Math]::Abs($d1 - 90.0) -lt 0.05 -and (Near $d1 (1600 / 17.778)) -and ([int]$machineState.r_steps["r_1"] - $st0) -eq 1600 -and ($script:sent -contains "HEAD:001600a")) "/api/head/r?steps=1600 adds +90.0 deg (shown to one decimal) and +1600 to r_steps"
$r = Invoke-Handler $headRBody @{ nozzle = "1"; steps = "-800" }
Check (([int]$machineState.r_steps["r_1"] - $st0) -eq 800 -and (Near ([double]$machineState.rotations["r_1"] - $deg0) (800 / 17.778))) "a negative step count goes back by its own amount"
# No rounding at each call, so small jogs do not drift away from the steps sent: 10 x 61 steps
# is 610 / 17.778 deg, and rotate-deg 0 then sends exactly -610 back.
$st4 = [int]$machineState.r_steps["r_4"]; $deg4 = [double]$machineState.rotations["r_4"]
for ($k = 0; $k -lt 10; $k++) { $null = Invoke-Handler $headRBody @{ nozzle = "4"; steps = "61" } }
Check ((Near ([double]$machineState.rotations["r_4"] - $deg4) (610 / 17.778)) -and ([int]$machineState.r_steps["r_4"] - $st4) -eq 610) "ten 61-step jogs track 610 / 17.778 deg, not a sum of rounded angles"
$script:sent.Clear()
$r = Invoke-Handler $rotateBody @{ nozzle = "4"; deg = "0" }
Check (($script:sent -contains "HEAD:00-610d") -and [int]$machineState.r_steps["r_4"] -eq $st4) "rotate-deg 0 after them sends -610 steps, back to where r_steps started"
# A datagram this host could not send is refused and counted nowhere.
$script:headUdpOk = $false
$st5 = [int]$machineState.r_steps["r_5"]; $deg5 = [double]$machineState.rotations["r_5"]
$r = Invoke-Handler $headRBody @{ nozzle = "5"; steps = "800" }
Check ($r.error -eq "Head board command not delivered: the R datagram for nozzle 5 could not be sent." -and [int]$machineState.r_steps["r_5"] -eq $st5 -and [double]$machineState.rotations["r_5"] -eq $deg5) "/api/head/r refuses a datagram that was not sent and leaves r_steps and the angle as they were"
$r = Invoke-Handler $rotateBody @{ nozzle = "5"; deg = "90" }
Check ($r.error -like "Head board command not delivered*" -and [int]$machineState.r_steps["r_5"] -eq $st5 -and [double]$machineState.rotations["r_5"] -eq $deg5) "rotate-deg refuses a datagram that was not sent the same way"
$script:headUdpOk = $true
$script:sent.Clear()
$r = Invoke-Handler $headRBody @{ nozzle = "9"; steps = "1600" }
Check ($r.error -eq "Nozzle 9 is not fitted" -and $script:sent.Count -eq 0 -and -not $machineState.r_steps.ContainsKey("r_9")) "/api/head/r refuses nozzle 9 (not fitted) and sends nothing"
$st2 = [int]$machineState.r_steps["r_2"]
$r = Invoke-Handler $rotateBody @{ nozzle = "2"; deg = "90" }
Check (([int]$machineState.r_steps["r_2"] - $st2) -eq 1600 -and $machineState.rotations["r_2"] -eq 90.0) "rotate-deg adds its steps to r_steps too"

# --- moveto: skip an axis only when it is 0 pulses --------------------------------------------
$machineState.x = 100.0; $machineState.y = 100.0
for ($n = 1; $n -le $headCfg.nozzle_count; $n++) { $machineState.z_heights["z_$n"] = 0 }
$script:sent.Clear()
$r = Invoke-Handler $movetoBody @{ x = "100"; y = "100.004" }
$moves = @($script:sent | Where-Object { $_ -like "MOVE*" })
Check (-not $r.error -and $moves.Count -eq 1 -and $moves[0] -eq "MOVE(2)") "moveto with a 4 um Y delta issues MOVE(2), and nothing on X"
$script:sent.Clear()
# The Y move above is awaited until the arrival read-back (Test-GantryArrived, run by the main loop) judges it. That read-back
# is not run here, so each case below starts with the previous move settled. The awaited-move refusal has its own tests
# (scripts/test_head_commands.ps1, scripts/test_motion_primitives.ps1).
$script:gantryTarget = $null
$r = Invoke-Handler $movetoBody @{ x = "100.004"; y = "100" }
$moves = @($script:sent | Where-Object { $_ -like "MOVE*" })
Check ($moves.Count -eq 1 -and $moves[0] -eq "MOVE(-2)") "moveto with a 4 um X delta issues MOVE(-2) (x_sign -1)"
$script:sent.Clear()
$script:gantryTarget = $null
$r = Invoke-Handler $movetoBody @{ x = "100.0005"; y = "100.0005" }
Check (-not $r.error -and @($script:sent | Where-Object { $_ -like "MOVE*" }).Count -eq 0) "moveto with a 0.5 um delta issues nothing"
$script:sent.Clear()
$script:gantryTarget = $null
$threw = $false
try { $r = Invoke-Handler $movetoBody @{ x = "NaN"; y = "100" } } catch { $threw = $true; "  threw: $_" }
Check (-not $threw -and $r.error -eq "Target X=NaN Y=100 is not a number" -and @($script:sent | Where-Object { $_ -like "MOVE*" }).Count -eq 0) "moveto with x=NaN is refused by name and moves nothing"

# --- dates in the file are Gregorian whatever the PC's locale is ---------------------------------
# Needs ICU: with DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1 there is no fa-IR culture to switch to.
$fa = $null
try { $fa = [Globalization.CultureInfo]::GetCultureInfo("fa-IR") } catch { $fa = $null }
if ($fa -and $fa.Calendar -is [Globalization.PersianCalendar]) {
    $saved = [System.Threading.Thread]::CurrentThread.CurrentCulture
    [System.Threading.Thread]::CurrentThread.CurrentCulture = $fa
    try {
        Reset-Files
        New-LegacyFile
        $null = Invoke-Handler $getBody
        $null = Invoke-Handler $applyBody @{} '{"record_id":"nozzle_axes-8","offset_frame":"nozzle_1","nozzles":{"3":{"offset_x_mm":44.25,"offset_y_mm":0.19,"focus_z_steps":640}}}'
    } finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $saved }
    $f = Read-Json $calibFile
    $year = [string](Get-Date).ToUniversalTime().Year
    Check ($f.nozzles."3".last_cal.StartsWith($year + "-") -and $f.nozzles."2".offset_source -like ("*(re-expressed relative to nozzle 1 " + $year + "-*")) "under fa-IR (Persian calendar) last_cal and the migration date are still Gregorian"
} else {
    "SKIP the fa-IR date check (no ICU cultures in this run)"
}

# --- the standing residuals are named where a nozzle is lowered or its offsets written (C6) -------
# The page's automatic write (apply-offsets) and move-to-bottom-cam, which lowers a calibrated nozzle
# on its own, each carry the standing residuals in the comment directly above the route (plan0201
# section 8). A comment is no control, but a reworded or dropped residual should fail here, not go
# unseen. The comment is the run of # lines immediately above the route's if statement.
$serverText = [System.IO.File]::ReadAllText($Server)
function Get-RouteComment([string]$routePath) {
    $routeIf = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -like "`$urlPath -eq `"$routePath`"*" }, $true) | Select-Object -First 1
    if (-not $routeIf) { return "" }
    $before = $serverText.Substring(0, $routeIf.Extent.StartOffset) -split "`n"
    $lines = @()
    for ($i = $before.Count - 2; $i -ge 0 -and $before[$i].TrimStart().StartsWith("#"); $i--) { $lines = @($before[$i].Trim()) + $lines }
    return ($lines -join " ")
}
$residualWords = "single-channel", "needs a person", "EDM", "guard interlock", "travel limit", "racking", "acknowledges", "106r"
foreach ($routePath in "/api/calibration/apply-offsets", "/api/calibration/move-to-bottom-cam") {
    $routeComment = Get-RouteComment $routePath
    $lacking = @($residualWords | Where-Object { $routeComment -notlike "*$_*" })
    $lackText = ""
    if ($lacking.Count) { $lackText = " (lacks: " + ($lacking -join ", ") + ")" }
    Check ($routeComment.Length -gt 0 -and $lacking.Count -eq 0) ("the comment above $routePath names every standing residual" + $lackText)
}

# (f) the comments say what the stamp does not mean, and carry the residuals (a comment is no control, but a dropped one fails here)
$h3C0 = $serverText.IndexOf("# ---- The bottom camera's centre carries the frame it was taught in (H3")
$h3C1 = $serverText.IndexOf("function Get-DatumSourceFa")
$h3Comment = ""
if ($h3C0 -ge 0 -and $h3C1 -gt $h3C0) { $h3Comment = $serverText.Substring($h3C0, $h3C1 - $h3C0) }
$h3Words = "single-channel", "needs a person", "EDM", "guard interlock", "travel limit", "racking", "acknowledge", "106r", "NOT MEASURED", "stale", "unsigned"
$h3Lack = @($h3Words | Where-Object { $h3Comment -notlike "*$_*" })
Check ($h3Comment.Length -gt 0 -and $h3Lack.Count -eq 0) ("(H3) the comment above Get-BottomCamFrame names every standing residual, the stale-tab residual and the unsigned rule" + $(if ($h3Lack.Count -gt 0) { " (lacks: " + ($h3Lack -join ", ") + ")" } else { "" }))
$h3Set = Get-RouteComment "/api/calibration/set-cam-center"
$h3SetLack = @($residualWords | Where-Object { $h3Set -notlike "*$_*" })
Check ($h3Set.Length -gt 0 -and $h3SetLack.Count -eq 0) ("(H3) the comment above /api/calibration/set-cam-center names every standing residual" + $(if ($h3SetLack.Count -gt 0) { " (lacks: " + ($h3SetLack -join ", ") + ")" } else { "" }))

Remove-Item -Recurse -Force $dir
if ($fails) { "$fails FAILED"; exit 1 } else { "ALL PASS" }
