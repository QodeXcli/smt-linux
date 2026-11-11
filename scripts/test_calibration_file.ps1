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
function Reset-Files { foreach ($f in @($calibFile, $bakFile, $tmpFile, ($calibFile + ".unreadable"), $legacyCopy)) { if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force } } }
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

Remove-Item -Recurse -Force $dir
if ($fails) { "$fails FAILED"; exit 1 } else { "ALL PASS" }
