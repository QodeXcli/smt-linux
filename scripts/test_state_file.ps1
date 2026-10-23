# Offline test of the state file (production-cycle plan step 9): machine-state.json is written
# atomically and only when its content changes, and the file written is the one the server reads back.
#
# It parses the server and takes the REAL Write-JsonAtomic, Save-MachineState, Test-JournalRate and the
# loader's helper Get-FeederRestGapMs, the
# REAL state they keep ($script:jsonAtomicBeforeSwap, $script:stateSaved), the REAL configuration the
# file holds ($cal, $gantryCfg, $homingCfg, $headCfg, $motionCfg), and the REAL loader: the top-level
# "if (Test-Path $stateFile)" block, run as text against the file written here. Get-MonoMs is a
# simulated clock and Write-Journal a recorder. The file is written in a temp folder of this test's
# own; nothing of the machine is touched.
#
#   (1) The file is UTF-8 with a byte order mark, parses as JSON, and the existing loader reads back
#       the values that were saved, including after the live values were changed.
#   (2) Numbers are written with a point in a culture that uses a comma (de-DE): the loader reads them
#       back as the same numbers.
#   (3) A throw between the temp write and the swap (the test's seam, $script:jsonAtomicBeforeSwap)
#       leaves the file byte for byte as it was, still loadable; no temp file or .bak is left; the
#       temp file is in the file's own folder, and the target was still the old file when the swap
#       was reached.
#   (4) A successful write over an existing file keeps the previous one as .bak with -Backup, and does
#       not without it; the first write (no file yet) makes no .bak.
#   (5) Save-MachineState writes only when the content changed (last_saved left out of the comparison)
#       or 30 s have passed since the last write; an unchanged call makes no file write at all.
#   (6) A failed write returns false, keeps the previous file, records state.write_failed once a minute
#       (system category, with the count held back), and the next call tries again.
#   (7) A leftover temp file from a crash is not read, and a corrupt file is reported by the loader
#       without an exception.
#   (8) A swap that throws an IOException (another program holding the file, as journal_service.py's read
#       can) is tried again, up to four times in all; the write lands on the third try here.
#   (9) A file that stays held: four tries, then the IOException reaches the caller; the old file is kept
#       byte for byte and no temp file is left.
#  (10) The temp file is opened WriteThrough, FileStream.Flush(bool) is looked for rather than assumed, and the
#       retry covers the swap only (the seam runs inside each attempt).
#
# WARNING None of this is a safety function, and it adds none. The state file holds the calibration
# and the server's flags, so a file that did not reach disk is a file that does not say what the
# server believes; this test shows the server keeps the previous one, not that the machine agrees with
# it. The standing residuals are unchanged: a single-channel E-stop that needs a person; no external
# device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft
# limits live only in the server); racking (Y1 against Y2) undetected; a Z height is a belief, because
# the vendor boards acknowledge nothing; and no software stop is proven to reach the head board's Z lifts
# (106r's effect is unproven).
#
#   pwsh -NoProfile -File scripts/test_state_file.ps1
#   (on the machine PC: powershell.exe -NoProfile -File scripts\test_state_file.ps1)
param([string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"))
$ErrorActionPreference = 'Stop'
$serverPath = (Resolve-Path $Server).Path
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($serverPath, [ref]$tokens, [ref]$errs)
$top = $ast.EndBlock.Statements
$AssignAst = [System.Management.Automation.Language.AssignmentStatementAst]
$FuncAst = [System.Management.Automation.Language.FunctionDefinitionAst]
$IfAst = [System.Management.Automation.Language.IfStatementAst]

# Get-FeederRestGapMs is the loader's one helper: it reads gantry.feeder_rest_gap_ms through it.
$wantFns = 'Write-JsonAtomic', 'Save-MachineState', 'Test-JournalRate', 'Get-FeederRestGapMs'
$fnAsts = @($top | Where-Object { $_ -is $FuncAst -and $wantFns -contains $_.Name })
$fnDefs = ($fnAsts | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$stateNames = 'cal', 'gantryCfg', 'homingCfg', 'headCfg', 'motionCfg', 'script:jsonAtomicBeforeSwap', 'script:stateSaved'
$stateAsts = @($top | Where-Object { $_ -is $AssignAst -and $stateNames -contains $_.Left.VariablePath.UserPath })
$stateDefs = ($stateAsts | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$loaderIf = $top | Where-Object { $_ -is $IfAst -and $_.Clauses[0].Item1.Extent.Text -eq 'Test-Path $stateFile' } | Select-Object -First 1
$loaderText = $(if ($null -ne $loaderIf) { [string]$loaderIf.Extent.Text } else { "" })

$fails = 0
$total = 0
function Check([bool]$ok, [string]$what) {
    $script:total++
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}
Check ($errs.Count -eq 0 -and $fnAsts.Count -eq $wantFns.Count -and $stateAsts.Count -ge $stateNames.Count -and $null -ne $loaderIf) "found the server's writers and the loader's helper, their state, its configuration and the state-file loader"
# The loader calls Get-FeederRestGapMs, so the function must be defined before the loader runs at start-up. The test
# defines it first for its own purposes; this pins the order in the server itself.
$gapFnAst = @($fnAsts | Where-Object { $_.Name -eq 'Get-FeederRestGapMs' }) | Select-Object -First 1
Check ($null -ne $gapFnAst -and $null -ne $loaderIf -and $gapFnAst.Extent.StartOffset -lt $loaderIf.Extent.StartOffset) "Get-FeederRestGapMs is defined before the state-file loader runs"
# The saver this test replays is a replica of the server's, so pin the one entry the new check relies on: the
# gantry section that Sync-Hardware-State saves is the live configuration, $gantryCfg, whole.
$syncAst = @($top | Where-Object { $_ -is $FuncAst -and $_.Name -eq 'Sync-Hardware-State' }) | Select-Object -First 1
$gantrySaved = @()
if ($null -ne $syncAst) {
    $gantrySaved = @($syncAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.HashtableAst] -and @($n.KeyValuePairs | Where-Object { $_.Item1.Extent.Text -eq 'gantry' -and $_.Item2.Extent.Text -eq '$gantryCfg' }).Count -gt 0 }, $true))
}
Check ($gantrySaved.Count -eq 1) "Sync-Hardware-State saves the gantry section as `$gantryCfg, whole, in one place (so the round trip below is of the server's own configuration)"
if ($fails -gt 0) { exit 1 }

$dir = Join-Path ([System.IO.Path]::GetTempPath()) ("statefile-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $dir | Out-Null
$stateFile = Join-Path $dir "machine-state.json"
$script:now = 200000.0
$script:log = New-Object System.Collections.ArrayList
$script:journal = New-Object System.Collections.ArrayList
$simClock = [pscustomobject]@{}
$simClock | Add-Member -MemberType ScriptProperty -Name ElapsedMilliseconds -Value { [long]$script:now }
$journalSync = [hashtable]::Synchronized(@{ rate = @{}; clock = $simClock })
function Get-MonoMs { return [double]$script:now }
function Write-Journal([string]$kind, [string]$msg = "", $data = $null, [string]$subj = "") {
    [void]$script:journal.Add([pscustomobject]@{ kind = $kind; msg = $msg; data = $data; subj = $subj })
}
. ([scriptblock]::Create($fnDefs))
. ([scriptblock]::Create($stateDefs))

function Journal-Of([string]$kind) { return @($script:journal | Where-Object { $_.kind -eq $kind }) }
function Read-Bytes { if (Test-Path $stateFile) { return ,([System.IO.File]::ReadAllBytes($stateFile)) } return ,([byte[]]@()) }
function Same-Bytes([byte[]]$a, [byte[]]$b) {
    if ($a.Length -ne $b.Length) { return $false }
    for ($i = 0; $i -lt $a.Length; $i++) { if ($a[$i] -ne $b[$i]) { return $false } }
    return $true
}
# The existing loader, as the server runs it at start-up: the text of its top-level block, against $stateFile.
function Run-Loader {
    # The loader assigns $machineStateLoad in the scope it runs in, which is this function's.
    $machineStateLoad = $null
    . ([scriptblock]::Create($loaderText))
    return [string]$machineStateLoad
}
# A state of the shape Sync-Hardware-State saves, built from the real configuration.
function New-SaveData {
    return @{
        calibration = $cal
        current_position = @{ x_mm = 1.5; y_mm = 2.5; dpos_x = 3.0; dpos_y1 = 4.0; last_saved = (Get-Date).ToString("o") }
        gantry = $gantryCfg
        homing = $homingCfg
        switch_home_available = $false
        head = $headCfg
        motion = $motionCfg
        status = @{ datum_set_this_session = $true; y2_linked = $true; controller_ip = "127.0.0.1" }
    }
}
function Remove-StateFiles {
    foreach ($f in @($stateFile, ($stateFile + ".bak"))) { if (Test-Path $f) { Remove-Item -Force $f } }
    Get-ChildItem -Path $dir -Force -Filter "*.tmp" | Remove-Item -Force
}

# --- (1) the written file, read back by the existing loader -------------------------------------------
Remove-StateFiles
$script:jsonAtomicBeforeSwap = $null
$script:stateSaved = @{ json = $null; mono = $null }
$cal.pulses_per_mm_x = 123.25
$gantryCfg.y2_connect_ratio = 77
$gantryCfg.feeder_rest_gap_ms = 35
$headCfg.pick_depth_mm = 12.5
$wrote = Save-MachineState (New-SaveData)
Check ($wrote -eq $true -and (Test-Path $stateFile)) "the first save writes the file"
$bytes = Read-Bytes
Check ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) "the file starts with a UTF-8 byte order mark, as before"
$parsed = $null
try { $parsed = [System.IO.File]::ReadAllText($stateFile) | ConvertFrom-Json } catch { $parsed = $null }
Check ($null -ne $parsed -and [double]$parsed.calibration.pulses_per_mm_x -eq 123.25) "the file parses as JSON and holds the calibration"
Check ($parsed.current_position.PSObject.Properties.Name -contains 'last_saved') "last_saved is in the file (it is written, only left out of the comparison)"
$cal.pulses_per_mm_x = 1.0; $gantryCfg.y2_connect_ratio = 1; $gantryCfg.feeder_rest_gap_ms = 20; $headCfg.pick_depth_mm = 1.0
$ml = Run-Loader
Check ($ml -eq 'ok' -and $cal.pulses_per_mm_x -eq 123.25 -and $gantryCfg.y2_connect_ratio -eq 77 -and $headCfg.pick_depth_mm -eq 12.5) "the existing loader reads back what was saved, over values changed after the save"
Check ($parsed.gantry.feeder_rest_gap_ms -eq 35 -and $gantryCfg.feeder_rest_gap_ms -eq 35 -and $gantryCfg.feeder_rest_gap_ms -is [int]) "the feeder rest gap is written to the file (35) and the loader reads it back as an int, over a different value (20)"

# --- (2) a comma-decimal culture writes points, and reads back the same numbers -----------------------
Remove-StateFiles
$origCulture = [System.Threading.Thread]::CurrentThread.CurrentCulture
$text = ""; $loadedDe = ""
try {
    [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('de-DE')
    $cal.pulses_per_mm_x = 100.5
    $d = New-SaveData
    $d.current_position.x_mm = 9.5
    $null = Save-MachineState $d
    $text = [System.IO.File]::ReadAllText($stateFile)
    $cal.pulses_per_mm_x = 1.0
    $loadedDe = Run-Loader
} finally {
    [System.Threading.Thread]::CurrentThread.CurrentCulture = $origCulture
}
Check ($text -match '"pulses_per_mm_x":\s*100\.5' -and $text -match '"x_mm":\s*9\.5' -and $text -notmatch '100,5') "in de-DE the numbers are written with a point"
Check ($loadedDe -eq 'ok' -and $cal.pulses_per_mm_x -eq 100.5) "and the loader reads them back as 100.5"
$cal.pulses_per_mm_x = 123.25

# --- (3) a throw between the temp write and the swap -------------------------------------------------
Remove-StateFiles
$null = Write-JsonAtomic $stateFile (New-SaveData) -Backup
$oldBytes = Read-Bytes
$script:seamTmp = $null; $script:seamFull = $null; $script:seamSawOld = $false
$script:jsonAtomicBeforeSwap = {
    param($tmp, $full)
    $script:seamTmp = $tmp; $script:seamFull = $full
    $script:seamSawOld = Same-Bytes ([System.IO.File]::ReadAllBytes($full)) $oldBytes
    throw "simulated: the disk went away between the temp write and the swap"
}
$threw = $false
try { Write-JsonAtomic $stateFile (New-SaveData) -Backup } catch { $threw = $true }
$script:jsonAtomicBeforeSwap = $null
Check ($threw) "a throw in the seam reaches the caller"
Check ($script:seamSawOld) "when the swap was reached, the target still held the old file"
Check (Same-Bytes (Read-Bytes) $oldBytes) "after the failure the file is byte for byte the old one"
Check ((Run-Loader) -eq 'ok') "and the existing loader still reads it"
Check (@(Get-ChildItem -Path $dir -Force -Filter "*.tmp").Count -eq 0) "the temp file is removed"
Check (-not (Test-Path ($stateFile + ".bak"))) "no .bak is made, since no swap happened"
Check ($null -ne $script:seamTmp -and [System.IO.Path]::GetDirectoryName($script:seamTmp) -eq [System.IO.Path]::GetDirectoryName($stateFile)) "the temp file is in the file's own folder, so the swap is a rename on one volume"

# --- (4) the swap, with and without the backup; the first write ---------------------------------------
Remove-StateFiles
$null = Write-JsonAtomic $stateFile (New-SaveData)
Check (-not (Test-Path ($stateFile + ".bak"))) "the first write (no file yet) makes no .bak"
$first = Read-Bytes
$cal.pulses_per_mm_x = 150.75
$null = Write-JsonAtomic $stateFile (New-SaveData) -Backup
Check ((Test-Path ($stateFile + ".bak")) -and (Same-Bytes ([System.IO.File]::ReadAllBytes($stateFile + ".bak")) $first)) "with -Backup, the previous file is kept as .bak"
Check ((Run-Loader) -eq 'ok' -and $cal.pulses_per_mm_x -eq 150.75) "and the new file is the one that is read"
Remove-Item -Force ($stateFile + ".bak")
$cal.pulses_per_mm_x = 160.0
$null = Write-JsonAtomic $stateFile (New-SaveData)
Check (-not (Test-Path ($stateFile + ".bak"))) "without -Backup no .bak is made"
$cal.pulses_per_mm_x = 123.25

# --- (5) Save-MachineState writes only on a change, or every 30 s --------------------------------------
Remove-StateFiles
$script:writes = 0
$script:jsonAtomicBeforeSwap = { $script:writes++ }
$script:stateSaved = @{ json = $null; mono = $null }
$d = New-SaveData
# 30 more keys, so that a hashtable's enumeration order is set by how it was filled (collisions), not just by its keys.
for ($i = 1; $i -le 30; $i++) { $d.current_position["extra_$i"] = [double]$i }
Check ((Save-MachineState $d $script:now) -eq $true -and $script:writes -eq 1) "the first call writes"
$script:now += 1000
Check ((Save-MachineState $d $script:now) -eq $false -and $script:writes -eq 1) "an unchanged state one second later is not written"
$d.current_position.last_saved = (Get-Date).AddMinutes(5).ToString("o")
Check ((Save-MachineState $d $script:now) -eq $false -and $script:writes -eq 1) "a changed last_saved alone is not a change"
# The same state, its position's keys filled in eight different orders (seeded): the same state, so not
# written. A hashtable's enumeration order depends on the order its keys were filled in, and the
# comparison must not.
$rng = New-Object System.Random 7
$orderOk = $true
for ($t = 0; $t -lt 8; $t++) {
    $e = New-SaveData
    $e.current_position = @{}
    foreach ($k in ($d.current_position.Keys | Sort-Object { $rng.Next() })) { $e.current_position[$k] = $d.current_position[$k] }
    if ((Save-MachineState $e $script:now) -ne $false) { $orderOk = $false }
}
Check ($orderOk -and $script:writes -eq 1) "the same state with its keys filled in eight other orders is not a change"
$d.current_position.y_mm = 3.5
Check ((Save-MachineState $d $script:now) -eq $true -and $script:writes -eq 2) "a changed position is written at once"
$script:now += 29000
Check ((Save-MachineState $d $script:now) -eq $false -and $script:writes -eq 2) "unchanged, 29 s after the last write, is not written"
$script:now += 1000
Check ((Save-MachineState $d $script:now) -eq $true -and $script:writes -eq 3) "unchanged, 30 s after the last write, is written"
$script:jsonAtomicBeforeSwap = $null

# --- (6) a failed write ----------------------------------------------------------------------------------
Remove-StateFiles
$script:jsonAtomicBeforeSwap = $null
$script:stateSaved = @{ json = $null; mono = $null }
$script:journal.Clear()
$d = New-SaveData
$null = Save-MachineState $d $script:now
$kept = Read-Bytes
$script:attempts = 0
$script:jsonAtomicBeforeSwap = { $script:attempts++; throw "simulated: no space left on the device" }
$d.current_position.y_mm = 4.5
$script:now += 1000
$r1 = Save-MachineState $d $script:now
Check ($r1 -eq $false -and $script:attempts -eq 1) "a failed write returns false, after one attempt"
Check (Same-Bytes (Read-Bytes) $kept) "the previous file is kept, byte for byte"
$wf = @(Journal-Of 'state.write_failed')
Check ($wf.Count -eq 1 -and [string]$wf[0].subj -eq 'system' -and [long]$wf[0].data.suppressed -eq 0) "state.write_failed is recorded once, in the system category"
$script:now += 1000
$r2 = Save-MachineState $d $script:now
Check ($r2 -eq $false -and $script:attempts -eq 2) "the next sync tries again: the change is still unwritten"
Check (@(Journal-Of 'state.write_failed').Count -eq 1) "a second failure within a minute is not recorded again"
$script:now += 61000
$r3 = Save-MachineState $d $script:now
$wf = @(Journal-Of 'state.write_failed')
Check ($r3 -eq $false -and $wf.Count -eq 2 -and [long]$wf[1].data.suppressed -eq 1) "a failure a minute later is recorded, with the one held back counted"
$script:jsonAtomicBeforeSwap = $null
$script:now += 1000
$r4 = Save-MachineState $d $script:now
Check ($r4 -eq $true -and (Run-Loader) -eq 'ok') "once the disk takes the write again, the state is written and loads"

# --- (7) a crash's leftover temp file is not read, and a corrupt file is reported ----------------------
Remove-StateFiles
$null = Save-MachineState (New-SaveData) ($script:now + 60000)
$leftover = Join-Path $dir (".machine-state.json." + [guid]::NewGuid().ToString("N") + ".tmp")
[System.IO.File]::WriteAllText($leftover, "{ this is not json", (New-Object System.Text.UTF8Encoding($false)))
Check ((Run-Loader) -eq 'ok') "a leftover temp file beside the state file is not read"
[System.IO.File]::WriteAllText($stateFile, "{ this is not json", (New-Object System.Text.UTF8Encoding($false)))
$threwLoad = $false
$msL = ""
try { $msL = Run-Loader } catch { $threwLoad = $true }
Check (-not $threwLoad -and $msL -like 'unreadable*') "a corrupt state file is reported by the loader, not thrown"

# ------------------------------------------------------------------------------------------------------
# --- (8) a swap that meets a file another program holds (an IOException) is tried again -----------------------
Remove-StateFiles
$null = Write-JsonAtomic $stateFile (New-SaveData)
$before8 = Read-Bytes
$cal.pulses_per_mm_x = 175.5
$script:swapTries = 0
$script:jsonAtomicBeforeSwap = {
    param($tmp, $full)
    $script:swapTries++
    if ($script:swapTries -le 2) { throw (New-Object System.IO.IOException "simulated: the file is held by another program") }
}
$threw8 = $false
try { $null = Write-JsonAtomic $stateFile (New-SaveData) } catch { $threw8 = $true }
$script:jsonAtomicBeforeSwap = $null
Check (-not $threw8 -and $script:swapTries -eq 3) "a swap that meets a held file (an IOException) is tried again, and succeeds on the third try"
Check ((Run-Loader) -eq 'ok' -and $cal.pulses_per_mm_x -eq 175.5 -and -not (Same-Bytes (Read-Bytes) $before8)) "the new file is in place, and the existing loader reads it"
Check (@(Get-ChildItem -Path $dir -Force -Filter "*.tmp").Count -eq 0) "no temp file is left by the retried write"
$cal.pulses_per_mm_x = 123.25

# --- (9) a file that stays held: four tries, then the IOException reaches the caller, and the old file stays -----
Remove-StateFiles
$null = Write-JsonAtomic $stateFile (New-SaveData)
$old9 = Read-Bytes
$script:swapTries = 0
$script:jsonAtomicBeforeSwap = {
    param($tmp, $full)
    $script:swapTries++
    throw (New-Object System.IO.IOException "simulated: the file stays held")
}
$threw9 = $false
$isIo9 = $false
try { $null = Write-JsonAtomic $stateFile (New-SaveData) } catch { $threw9 = $true; $isIo9 = ($_.Exception -is [System.IO.IOException]) }
$script:jsonAtomicBeforeSwap = $null
Check ($threw9 -and $isIo9 -and $script:swapTries -eq 4) "a file that stays held is tried four times, then the IOException reaches the caller"
Check ((Same-Bytes (Read-Bytes) $old9) -and @(Get-ChildItem -Path $dir -Force -Filter "*.tmp").Count -eq 0) "the old file is kept byte for byte, and the temp file is removed"

# --- (10) the write's own form: WriteThrough, the flush overload looked for, and the retry around the swap only ----
$wjText = [string](@($fnAsts | Where-Object { $_.Name -eq 'Write-JsonAtomic' }) | Select-Object -First 1).Extent.Text
Check ($wjText -match 'FileOptions\]::WriteThrough' -and $wjText -match 'GetMethod' -and $wjText -match "'Flush'") "the temp file is opened WriteThrough, and FileStream.Flush(bool) is looked for at run time rather than assumed"
Check ($wjText.IndexOf('jsonAtomicBeforeSwap') -gt $wjText.IndexOf('for ($attempt') -and $wjText -match 'catch \[System\.IO\.IOException\]') "the swap is retried on an IOException only, and the seam runs inside each attempt"

# ------------------------------------------------------------------------------------------------------
Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
"$($script:total - $script:fails) of $($script:total) checks passed, $($script:fails) failed"
"failures: $($script:fails)"
exit [int]($script:fails -ne 0)
