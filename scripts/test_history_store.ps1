# Offline test of the history of the saved position files (P3, 2026-11-11): a copy BEFORE every replace of feeders.json, cycle.json, nozzle-calibration.json, job.json and
# the named jobs, pruning, the list and the difference, the restore of one version, and the export. It loads the server's OWN functions (scripts/lib/load_server.ps1) and runs
# them on a temporary folder of its own: it starts no listener, sends nothing to any machine address, moves nothing, and writes nothing outside that folder.
#
#   (1)  the source: the history functions are pinned, every writer of the four files is inventoried (a new one fails here until it is considered), and in each writer the
#        copy comes BEFORE the replace and a copy that fails refuses the write;
#   (2)  the pure parts: the stamp, the reason, the key of a path or a name, the prune plan (a hand-made matrix, the 60-day boundary, the only copy, the newest AND the oldest
#        copy of each day, the reasons that are never pruned, and 200 random scenarios against a second, differently made reference; H2, 2026-11-11);
#   (3)  the copy: exact bytes (a byte-order mark kept), no copy of a missing file or of a file whose history is not kept, no second copy of the same bytes, stamps that only
#        go forward, the reason, pruning on a write (130 autosaves in one UTC day keep the day's first copy; a before-restore, a restore, a deleted and an operator's reason stay)
#        and a prune that cannot make a write fail, and the count the missing-file guard uses (Get-SavedFileExtraCopies) against the list;
#   (4)  every writer produces a copy of what it replaces (feeders, cycle, calibration, the working job, a named job saved over, a delete, an open, a restore, and the real
#        route functions that write them);
#   (5)  a copy that fails REFUSES each writer: the file stays byte for byte, no temporary is left, and the refusal says so;
#   (6)  list and difference: counts per file kind, the changes with old and new numbers, the warnings, the limits (400 changes, 256 KiB compared, 512 KiB read, 6000 values);
#   (7)  restore: byte for byte, validated by the same validators as a normal write, the current file kept first, journalled, rolled back when it does not read back;
#   (8)  restore refused: a run active (running, pausing, paused), an armed motion, a stale or missing expect, an unknown file or version, a version the server would not load;
#   (9)  the export: exact bytes, bom, base64, the hash of each part, the header;
#  (10)  the routes: the five handlers run as the server's own text, the busy gate, the verb of the restore.
#
# WARNING None of this is a safety function, and a green run says the HISTORY keeps what it was given and puts it back. It cannot say that a number was RIGHT: a position TAUGHT by
# eye with the top camera, a MEASURED offset and a FACTORY figure are kept alike, and a restored version is only as good as it was. The standing residuals are unchanged: the
# E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no
# controller- or drive-enforced travel limit (the soft limits live only in the host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a
# belief; the effect of 106r on a Z lift is unproven. Not verified here: Windows PowerShell 5.1 (the file is written in its dialect), and anything on the machine.
#
#   pwsh -NoProfile -File scripts/test_history_store.ps1
#   (on the machine PC: powershell.exe -NoProfile -File scripts\test_history_store.ps1)
param([string]$Root = (Join-Path $PSScriptRoot ".."))
$ErrorActionPreference = 'Stop'
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
[System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')

$fails = 0
$total = 0
# A check is a boolean: an array or a string that happens to be true would pass a [bool] parameter silently, so anything else is a failure of its own.
function Check($ok, [string]$what) {
    $script:total++
    if ($ok -isnot [bool]) { "FAIL (not a boolean: " + $what + ")"; $script:fails++; return }
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource -Root $Root
Check (@($srv.server.errors).Count -eq 0 -and @($srv.cycle.errors).Count -eq 0) "(1) webui-server.ps1 and cycle.ps1 parse with no errors"
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
. ([scriptblock]::Create((Get-ServerAssignText $srv @('cal', 'gantryCfg', 'headCfg', 'motionCfg', 'zTimingCfg', 'machineState', 'machineStateLoad', 'parkCodeDefault', 'parkFileValue', 'nozzleLetters', 'factoryNozzleOffsetsX', 'factoryNozzleOffsetsY', 'cycleFeederCount', 'cycleBoardMax', 'cycleTouchPairMm', 'cycleReachMm'))))

# The server's own text of a function, kept so a test that replaces one can put the real one back.
$fnAsts = Get-ServerFunctionAsts $srv
# (A function defined from inside a function would exist only there, so a test puts the real one back with: . ([scriptblock]::Create((Get-FnText 'Name'))) at its own level.)
function Get-FnText([string]$name) { return $fnAsts[$name].ast.Extent.Text }

# ---- stand-ins: the journal records, the frame is a fixed one, the machine is a state this test sets -------------------------------------------------------------------------
$script:jlog = New-Object System.Collections.ArrayList
function Write-Journal([string]$kind, [string]$msg = "", $data = $null, [string]$subj = "") { [void]$script:jlog.Add(@{ kind = $kind; msg = $msg; data = $data; subj = $subj }) }
function Get-FrameIdentityView { return [ordered]@{ id = 'frame-test-1'; source = 'home_switch'; stable = $true } }
function Get-MonoMs { return [double]1000.0 }
function Count-Journal([string]$kind) { return @($script:jlog | Where-Object { $_.kind -eq $kind }).Count }
function Get-ConfigChanged { return @($script:jlog | Where-Object { $_.kind -eq 'config.changed' -and $_.data.what -eq 'history_restore' }) }

$enc = New-Object System.Text.UTF8Encoding($false)
$bomBytes = [byte[]](0xEF, 0xBB, 0xBF)
function B([string]$s) { return ,[byte[]]$enc.GetBytes($s) }
function Put([string]$path, [byte[]]$b) { [System.IO.File]::WriteAllBytes($path, $b) }
function PutText([string]$path, [string]$s) { Put $path ([byte[]]$enc.GetBytes($s)) }
function Get-Bytes([string]$path) { if (-not [System.IO.File]::Exists($path)) { return $null }; return ,[System.IO.File]::ReadAllBytes($path) }
function Same-Bytes($a, $b) {
    if ($null -eq $a -or $null -eq $b) { return ($null -eq $a -and $null -eq $b) }
    if ($a.Length -ne $b.Length) { return $false }
    for ($i = 0; $i -lt $a.Length; $i++) { if ($a[$i] -ne $b[$i]) { return $false } }
    return $true
}
function Sha([byte[]]$b) { return (Get-HistoryBytesSha256 $b) }
function ShaOf([string]$path) { if (-not [System.IO.File]::Exists($path)) { return "none" }; return (Sha ([System.IO.File]::ReadAllBytes($path))) }
function Count-Tmp([string]$dir) { return @(Get-ChildItem -LiteralPath $dir -Force -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '.*.tmp' }).Count }
function Set-Clock([string]$iso) { $script:historyNowUtc = [datetime]::Parse($iso, [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal)) }

$tmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("histstore-" + [guid]::NewGuid().ToString("N"))
[void][System.IO.Directory]::CreateDirectory($tmpRoot)
# Everything below runs inside this try, so the temporary tree is removed whatever happens (a failed or a crashed run used to leave it behind: with $ErrorActionPreference = 'Stop'
# the removal at the end was never reached, and 11 stale folders, some 18 MB each, were found on a disk with 160 MB free).
try {
# The real data-history folder beside the server (on the machine PC it holds the real history): what it holds now, so the end of this file can say this test left it exactly so.
function Get-TreeSnap([string]$dir) {
    if (-not [System.IO.Directory]::Exists($dir)) { return "none" }
    $fs = @(Get-ChildItem -LiteralPath $dir -Force -Recurse -File -ErrorAction SilentlyContinue)
    $newest = [long]0; $bytes = [long]0
    foreach ($f in $fs) { $bytes += $f.Length; if ($f.LastWriteTimeUtc.Ticks -gt $newest) { $newest = $f.LastWriteTimeUtc.Ticks } }
    return ("" + $fs.Count + " files, " + $bytes + " bytes, newest write " + $newest)
}
$rootHist = Join-Path ([System.IO.Path]::GetFullPath($Root)) "data-history"
$rootHistBefore = Get-TreeSnap $rootHist
$script:caseNo = 0
$script:cd = ""
# A fresh server folder for a case. The variables are the ones the server's functions read; every seam and every piece of machine state a case may have set is put back.
function New-Case {
    $script:caseNo++
    $d = Join-Path $tmpRoot ("c" + $script:caseNo)
    [void][System.IO.Directory]::CreateDirectory($d)
    $script:cd = $d
    $script:feedersFile = Join-Path $d "feeders.json"
    $script:cycleFile = Join-Path $d "cycle.json"
    $script:calibFile = Join-Path $d "nozzle-calibration.json"
    $script:frameChecksFile = Join-Path $d "frame-checks.json"
    $script:jobFile = Join-Path $d "job.json"
    $script:jobsDir = Join-Path $d "jobs"
    $script:historyBeforeSwap = $null; $script:historyAfterSwap = $null; $script:historyNowUtc = $null
    $script:jobAtomicBeforeSwap = $null; $script:jsonAtomicBeforeSwap = $null
    $script:runActive = $false; $script:run = $null; $script:gantryTarget = $null; $script:journalRoute = ""
    $script:cycleLoadProblem = ""; $script:feedersLoadProblem = ""
    $machineState.armed = $false; $machineState.z_heights = @{}; $machineState.z_state = @{}
    $zTimingCfg.base_ms = 300.0; $zTimingCfg.ms_per_mm = 100.0; $zTimingCfg.source = 'assumed'
    $script:jlog.Clear()
    return $d
}
function Hdir([string]$key) { return ([string](Resolve-HistoryTarget $key).dir) }
function Rows([string]$key) { return @(Get-HistoryRows (Hdir $key)) }
function Live([string]$key) { return ([string](Resolve-HistoryTarget $key).live) }

# ---- fixtures: valid files, built with the server's own record makers ---------------------------------------------------------------------------------------------------------
function New-FeederRec([double]$x, [double]$y, $depth = $null) {
    $r = New-FeederRecord
    $r.x_mm = $x; $r.y_mm = $y; $r.xy_source = 'taught by eye, top camera'; $r.datum_source = 'home_switch'; $r.datum_id = 'dtm1'; $r.taught_at = 't1'
    if ($null -ne $depth) { $r.pick_depth_mm = [double]$depth; $r.depth_source = 'touch'; $r.depth_nozzle = 1; $r.depth_delta_mm = 0.0; $r.depth_at = 't2' }
    return $r
}
# $taught: feeder number -> @(x, y) or @(x, y, depth); $blank: feeders that are in the file and not taught.
function New-FeedersText($taught, [int[]]$blank = @()) {
    $fe = [ordered]@{}
    $nums = New-Object System.Collections.ArrayList
    foreach ($k in $taught.Keys) { [void]$nums.Add([int]$k) }
    foreach ($b in $blank) { [void]$nums.Add([int]$b) }
    foreach ($n in @($nums | Sort-Object)) {
        if ($taught.Contains($n)) {
            $v = @($taught[$n])
            $d = $null
            if ($v.Count -ge 3) { $d = $v[2] }
            $fe[[string]$n] = New-FeederRec ([double]$v[0]) ([double]$v[1]) $d
        } else { $fe[[string]$n] = New-FeederRecord }
    }
    return (([ordered]@{ version = 1; feeders = $fe }) | ConvertTo-Json -Depth 6)
}
function New-TestPoint([double]$x, [double]$y, [double]$d, [int]$n) { return [ordered]@{ x_mm = $x; y_mm = $y; depth_mm = $d; nozzle = $n; at = "t"; job = "J"; datum_id = "d1"; offset_measured = $true } }
function New-CycleText([int]$points = 0, [double]$base = 300.0, [string]$zsrc = 'assumed', [double]$perMm = -1.0) {
    $c = New-CycleDefaults
    $c.z_timing.base_ms = $base; $c.z_timing.source = $zsrc
    if ($perMm -ge 0) { $c.z_timing.ms_per_mm = $perMm }
    $pts = @()
    for ($i = 0; $i -lt $points; $i++) { $pts += ,(New-TestPoint (10.0 * ($i + 1)) (5.0 * ($i + 1)) (11.0 + $i) 1) }
    $c.board.points = $pts
    return ($c | ConvertTo-Json -Depth 8)
}
# $measured: the nozzles that are MEASURED (calibrated); every other one is exactly the FACTORY seed; $shift moves the measured ones' X.
function New-CalibText([int[]]$measured = @(), [double]$shift = 0.0, [double]$linkX = 10.0) {
    $noz = [ordered]@{}
    for ($i = 1; $i -le 8; $i++) {
        $n = [ordered]@{ id = $i; letter = [string]$nozzleLetters[$i]; offset_x_mm = [double]$factoryNozzleOffsetsX[$i]; offset_y_mm = [double]$factoryNozzleOffsetsY[$i]; focus_z_steps = 600; tip_type = 'unknown'; offset_source = (Get-FactoryOffsetSource $i); calibrated = $false }
        if ($measured -contains $i) { $n.calibrated = $true; $n.offset_source = "bottom camera measurement"; $n.offset_x_mm = [Math]::Round([double]$factoryNozzleOffsetsX[$i] + $shift, 3); $n.focus_z_steps = 640 }
        $noz[[string]$i] = $n
    }
    $o = [ordered]@{ version = 1; offset_frame = 'nozzle_1'; top_link = [ordered]@{ x_mm = $linkX; y_mm = 5.0 }; bottom_camera_center = [ordered]@{ x_mm = 300.0; y_mm = 100.0; set_by_operator = $true }; nozzles = $noz; last_updated = "t" }
    return ($o | ConvertTo-Json -Depth 6)
}
function New-JobText([string]$name, [int]$parts, [double]$ox = 10.5) {
    $comps = New-Object System.Collections.ArrayList
    for ($i = 1; $i -le $parts; $i++) { [void]$comps.Add('{"ref":"R' + $i + '","x_mm":' + $i + '.5,"y_mm":2}') }
    return ('{"saved_at":"2026-11-11T00:00:00Z","name":' + (ConvertTo-Json -InputObject $name -Compress) + ',"components":[' + ($comps -join ",") + '],"board_origin":{"x_mm":' + ([double]$ox).ToString([System.Globalization.CultureInfo]::InvariantCulture) + ',"y_mm":20,"frame":{"id":"a1b2","source":"home_switch"}},"fiducials":{"marks":[{"x_mm":1,"y_mm":2},{"x_mm":3,"y_mm":4}]}}')
}
$fa = -join ([char[]](0x0628, 0x0631, 0x062F, 0x200C, 0x06A9, 0x0627, 0x0631))   # a Persian job name with a half-space (U+200C)

# =============================== (1) the source ===============================
$histFns = @(Get-ServerFunctionNames $srv 'server' | Where-Object { $_ -match '-History' } | Sort-Object)
$expectHist = @('Add-HistoryCopy', 'Add-HistoryLeaves', 'ConvertFrom-HistoryBytes', 'ConvertFrom-HistoryStamp', 'ConvertTo-HistoryLivePublic', 'ConvertTo-HistoryReason', 'ConvertTo-HistoryStamp',
    'Find-HistoryRow', 'Get-HistoryArrayKeyName', 'Get-HistoryBytesSha256', 'Get-HistoryChanges', 'Get-HistoryDiffView', 'Get-HistoryEntity', 'Get-HistoryExportView', 'Get-HistoryFactsKey', 'Get-HistoryFilesView',
    'Get-HistoryFixedKeys', 'Get-HistoryKeyForPath', 'Get-HistoryLeafPrefixes', 'Get-HistoryLimits', 'Get-HistoryListView', 'Get-HistoryLiveInfo', 'Get-HistoryLiveProblem', 'Get-HistoryMotionRefusal', 'Get-HistoryNextStamp', 'Get-HistoryNow',
    'Get-HistoryPointKey', 'Get-HistoryPrunePlan', 'Get-HistoryReasonFor', 'Get-HistoryRestoreRefusal', 'Get-HistoryRowFacts', 'Get-HistoryRowView', 'Get-HistoryRows', 'Get-HistorySummary', 'Get-HistoryWarnings',
    'Invoke-HistoryPrune', 'Invoke-HistoryRestore', 'New-HistoryFacts', 'Resolve-HistoryTarget', 'Save-HistoryFacts', 'Test-HistoryBytes', 'Test-HistoryFieldsDiffer', 'Test-HistoryHasChildLeaf',
    'Test-HistoryLeafEqual', 'Test-HistoryTaughtXy', 'Write-HistoryBytes') | Sort-Object
Check (($histFns -join ",") -ceq ($expectHist -join ",")) ("(1) the history module is exactly these " + $expectHist.Count + " functions (a new one must be tested here first): " + $(if (($histFns -join ",") -cne ($expectHist -join ",")) { "found " + ($histFns -join ",") } else { "as pinned" }))
$lim = Get-HistoryLimits
Check ([int]$lim.keep_newest -eq 100 -and [int]$lim.keep_days -eq 60 -and [int]$lim.max_listed -eq 200 -and [int]$lim.max_changes -eq 400 -and [int]$lim.max_warnings -eq 100 -and [int]$lim.max_diff_bytes -eq 262144 -and [int]$lim.max_diff_leaves -eq 6000 -and [int]$lim.read_max_bytes -eq 524288 -and [int]$lim.list_read_budget_bytes -eq 524288 -and [int]$lim.reason_max -eq 60) "(1) the limits: the newest 100 and the newest of each of the last 60 days, 200 listed, 400 changes, 100 warnings, 256 KiB and 6000 values compared, 512 KiB read per file and per list call, 60 characters of reason"
Check ((@(Get-HistoryFixedKeys) -join ",") -ceq "feeders.json,cycle.json,nozzle-calibration.json,job.json") "(1) the four files whose history is kept, by the names the routes and the page use"

# The writers. Every call that replaces, moves or deletes a file, found in the syntax tree of both server files, by the function it sits in.
function Get-FileCalls($src) {
    $tokens = $null; $errs = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($src.text, [ref]$tokens, [ref]$errs)
    $cmdNames = @('Save-CycleFile', 'Write-JsonAtomic', 'Write-JobBytesAtomic', 'Write-CalibFile', 'Write-HistoryBytes', 'Set-Content', 'Out-File', 'Add-Content', 'Move-Item', 'Remove-Item', 'Copy-Item')
    $members = @('Move', 'Replace', 'WriteAllBytes', 'WriteAllText', 'Delete', 'Copy', 'AppendAllText', 'WriteAllLines')
    $found = $ast.FindAll({ param($n)
            ($n -is [System.Management.Automation.Language.CommandAst] -and ($cmdNames -contains $n.GetCommandName())) -or
            ($n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Static -and ($members -contains $n.Member.Extent.Text) -and ($n.Expression.Extent.Text -match 'IO\.File\]$'))
        }, $true)
    $out = New-Object System.Collections.ArrayList
    foreach ($c in $found) {
        $p = $c.Parent; $fn = '<loop>'
        while ($null -ne $p) { if ($p -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $fn = $p.Name; break }; $p = $p.Parent }
        if ($c -is [System.Management.Automation.Language.CommandAst]) {
            $first = ""
            if ($c.CommandElements.Count -gt 1) { $first = $c.CommandElements[1].Extent.Text }
            [void]$out.Add([pscustomobject]@{ fn = $fn; call = [string]$c.GetCommandName(); first = [string]$first; offset = [int]$c.Extent.StartOffset })
        } else {
            $first = ""
            if ($c.Arguments.Count -gt 0) { $first = $c.Arguments[0].Extent.Text }
            [void]$out.Add([pscustomobject]@{ fn = $fn; call = ('File::' + $c.Member.Extent.Text); first = [string]$first; offset = [int]$c.Extent.StartOffset })
        }
    }
    return @($out.ToArray())
}
$calls = @((Get-FileCalls $srv.server) + (Get-FileCalls $srv.cycle))
# (a) The four choke points, by caller: which function writes which file through them.
$choke = @('Save-CycleFile', 'Write-CalibFile', 'Write-JobBytesAtomic', 'Write-JsonAtomic')
$callers = @($calls | Where-Object { $choke -contains $_.call } | ForEach-Object { $_.fn + " > " + $_.call + " " + $_.first } | Sort-Object)
# The inventory as the server has it today. A writer that is not in this list has no history until somebody decides it should (or should not) and says so here.
$expectCallers = @(
    'Invoke-BoardClear > Save-CycleFile $cycleFile', 'Invoke-BoardTouch > Save-CycleFile $cycleFile', 'Invoke-CycleSet > Save-CycleFile $cycleFile', 'Invoke-FeederDepth > Save-CycleFile $feedersFile',
    'Invoke-FeederSet > Save-CycleFile $feedersFile', 'Invoke-FeederTeach > Save-CycleFile $feedersFile', 'Invoke-FrameCheck > Save-CycleFile $frameChecksFile', 'Invoke-HistoryRestore > Write-CalibFile $v.obj',
    'Invoke-PackageSet > Save-CycleFile $cycleFile', 'Invoke-RejectDropDepth > Save-CycleFile $cycleFile', 'Invoke-RejectSetHere > Save-CycleFile $cycleFile', 'Invoke-TipSet > Save-CycleFile $cycleFile',
    'Invoke-ZTimingSet > Save-CycleFile $cycleFile', 'Keep-JobCopy > Write-JobBytesAtomic $dest', 'Save-CycleFile > Write-JsonAtomic $path', 'Save-JobNamed > Write-JobBytesAtomic $path',
    'Save-JobWorking > Write-JobBytesAtomic ([string]$jobFile)', 'Save-MachineState > Write-JsonAtomic $stateFile', 'Save-RunState > Write-JsonAtomic $path', 'Set-JobLast > Write-JobBytesAtomic (Join-Path ([string]$jobsDir) ".last.json")',
    'Set-RunFirstDone > Save-CycleFile $cycleFile', 'Start-RunCore > Write-JsonAtomic $path',
    '<loop> > Write-CalibFile $cdata', '<loop> > Write-CalibFile $data', '<loop> > Write-CalibFile $data', '<loop> > Write-CalibFile $data', '<loop> > Write-CalibFile $data', '<loop> > Write-CalibFile $data'
) | Sort-Object
Check (($callers -join "`n") -ceq ($expectCallers -join "`n")) ("(1) the writers of the saved files are exactly these " + $expectCallers.Count + " call sites (feeders.json and cycle.json through Save-CycleFile, the calibration through Write-CalibFile, the jobs through Save-JobWorking and Save-JobNamed; the others write files whose history is not kept): " + $(if (($callers -join "`n") -cne ($expectCallers -join "`n")) { "FOUND " + (($callers | Where-Object { $expectCallers -cnotcontains $_ }) -join " | ") + " / MISSING " + (($expectCallers | Where-Object { $callers -cnotcontains $_ }) -join " | ") } else { "as pinned" }))
# (b) The functions that call a raw file primitive (replace, move, write, delete, copy): a new one is a new way to change a file.
$rawFns = @($calls | Where-Object { $_.call -like 'File::*' -or @('Set-Content', 'Out-File', 'Add-Content', 'Move-Item', 'Remove-Item', 'Copy-Item') -contains $_.call } | ForEach-Object { $_.fn } | Sort-Object -Unique)
$expectRaw = @('<loop>', 'Add-HistoryCopy', 'Add-ProductionRecord', 'Clear-JobLast', 'Invoke-HistoryPrune', 'Invoke-HistoryRestore', 'Remove-JobNamed', 'Rename-JobNamed', 'Save-UnreadableDataCopy',
    'Write-CalibFile', 'Write-HistoryBytes', 'Write-JobBytesAtomic', 'Write-JsonAtomic') | Sort-Object
Check (($rawFns -join ",") -ceq ($expectRaw -join ",")) ("(1) the functions that call a raw file primitive are exactly these " + $expectRaw.Count + ": " + $(if (($rawFns -join ",") -cne ($expectRaw -join ",")) { "found " + ($rawFns -join ",") } else { "as pinned" }))
# (c) The routes of the main loop that write a file directly are the CSV and the production counters, none of the four.
$loopRaw = @($calls | Where-Object { $_.fn -eq '<loop>' -and $_.call -like 'File::*' } | ForEach-Object { $_.call + " " + $_.first } | Sort-Object)
Check (($loopRaw -join ",") -ceq 'File::WriteAllText $csvFile,File::WriteAllText $prodCountFile') ("(1) the main loop writes only the CSV and the production counters itself: " + ($loopRaw -join ","))

# (d) The order, in the text of each writer: the copy comes BEFORE the replace, and its failure returns before it.
function Get-FnAst([string]$name) { return $fnAsts[$name].ast }
function Find-CommandOffsets($fnAst, [string]$name) {
    $hits = $fnAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq $name }, $true)
    return @($hits | ForEach-Object { [int]$_.Extent.StartOffset })
}
function Find-MemberOffsets($fnAst, [string]$member) {
    $hits = $fnAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Static -and $n.Member.Extent.Text -eq $member -and $n.Expression.Extent.Text -match 'IO\.File\]$' }, $true)
    return @($hits | ForEach-Object { [int]$_.Extent.StartOffset })
}
$orderCases = @(
    @{ fn = 'Save-CycleFile'; swap = @('cmd:Write-JsonAtomic'); gate = '\$hc\.ok' },
    @{ fn = 'Write-CalibFile'; swap = @('mem:WriteAllBytes', 'mem:WriteAllText', 'mem:Replace', 'mem:Move'); gate = '\$hc\.ok' },
    @{ fn = 'Save-JobWorking'; swap = @('cmd:Write-JobBytesAtomic'); gate = '\$hc\.ok' },
    @{ fn = 'Save-JobNamed'; swap = @('cmd:Write-JobBytesAtomic'); gate = '\$hc\.ok' },
    @{ fn = 'Remove-JobNamed'; swap = @('mem:Delete'); gate = '\$hc\.ok' },
    @{ fn = 'Invoke-HistoryRestore'; swap = @('cmd:Write-CalibFile', 'cmd:Save-JobWorking', 'cmd:Write-HistoryBytes'); gate = '\$snap\.ok' }
)
foreach ($oc in $orderCases) {
    $ast = Get-FnAst $oc.fn
    $copy = @(Find-CommandOffsets $ast 'Add-HistoryCopy')
    $swapOffsets = New-Object System.Collections.ArrayList
    foreach ($s in $oc.swap) {
        $kind, $nm = $s.Split(':')
        $o = $(if ($kind -eq 'cmd') { @(Find-CommandOffsets $ast $nm) } else { @(Find-MemberOffsets $ast $nm) })
        foreach ($x in $o) { [void]$swapOffsets.Add([int]$x) }
    }
    $first = -1
    if ($swapOffsets.Count -gt 0) { $first = [int](($swapOffsets | Measure-Object -Minimum).Minimum) }
    $copyOk = ($copy.Count -ge 1 -and $first -ge 0 -and [int]$copy[0] -lt $first)
    $txt = $ast.Extent.Text
    $m = [regex]::Match($txt, '\$(hc|snap) = Add-HistoryCopy[^\r\n]*\r?\n\s*if \(-not ' + [regex]::Escape($(if ($oc.fn -eq 'Invoke-HistoryRestore') { '$snap.ok' } else { '$hc.ok' })) + '\) \{[^\r\n]*return')
    Check ($copyOk -and $m.Success) ("(1) " + $oc.fn + ": the copy of the file it replaces comes BEFORE the replace, and a copy that fails returns before it" + $(if (-not $copyOk) { " - copy at " + ($copy -join ",") + ", first replace at " + $first } elseif (-not $m.Success) { " - the failure is not returned straight after the copy" } else { "" }))
}
# The two raw writers of the history module itself are the copy's own and the restore's own; the copy never goes through the job store's hook.
$wb = (Get-FnAst 'Write-HistoryBytes').Extent.Text
Check ($wb.Contains('$script:historyBeforeSwap') -and -not $wb.Contains('jobAtomicBeforeSwap')) "(1) the history's own atomic writer has its own test seam (historyBeforeSwap), apart from the job store's"
# Save-CycleFile's calls from the routes name the file as a variable the server owns, and the reason of the first-run flag is its own.
$cycleCalls = @($calls | Where-Object { $_.call -eq 'Save-CycleFile' })
Check ($cycleCalls.Count -eq 13) ("(1) Save-CycleFile is called from 13 places (3 feeder routes, 8 cycle routes, the frame check, the first-run flag): " + $cycleCalls.Count)
Check ((Get-FnAst 'Set-RunFirstDone').Extent.Text.Contains('Save-CycleFile $cycleFile $cs.data "run-first-done"')) "(1) the first-run flag's write says why in the name of its copy (run-first-done)"

# =============================== (2) the pure parts ===============================
# --- the stamp ---
$t0 = [datetime]::new(2026, 11, 11, 8, 5, 3, 7, [System.DateTimeKind]::Utc)
Check ((ConvertTo-HistoryStamp $t0) -ceq '20261111T080503007Z') "(2) the stamp is yyyyMMddTHHmmssfffZ in UTC, Gregorian digits whatever the operator's culture (this run is fa-IR)"
$loc = [datetime]::SpecifyKind($t0, [System.DateTimeKind]::Local)
Check ((ConvertTo-HistoryStamp $loc) -ceq (ConvertTo-HistoryStamp $loc.ToUniversalTime())) "(2) a local time is converted to UTC before it is named"
$rt = ConvertFrom-HistoryStamp (ConvertTo-HistoryStamp $t0)
Check ($null -ne $rt -and $rt -eq $t0 -and $rt.Kind -eq [System.DateTimeKind]::Utc) "(2) a stamp is read back as the same UTC time"
$notStamps = @('', 'abc', '20261111T080503007', '20261111T080503007Z0', '20261301T000000000Z', '20260230T000000000Z', '20261111T240000000Z', '2026-11-11T08:05:03.007Z', ' 20261111T080503007Z')
$bad = @($notStamps | Where-Object { $null -ne (ConvertFrom-HistoryStamp $_) })
Check ($bad.Count -eq 0) ("(2) text that is not a stamp is not read as one (" + $notStamps.Count + " cases)" + $(if ($bad.Count) { " - READ: " + ($bad -join " | ") } else { "" }))

# --- the reason ---
$reasonCases = [ordered]@{ 'api-job-save' = 'api-job-save'; '/api/cycle/feeder-set' = 'api-cycle-feeder-set'; 'Before Restore!!' = 'before-restore'; 'run-first-done' = 'run-first-done'; '' = 'write'; '   ' = 'write'; '...' = 'write'; '---' = 'write'; '../../x' = 'x'; 'a..b' = 'a..b'; 'A_B.c' = 'a_b.c' }
$badR = @($reasonCases.Keys | Where-Object { (ConvertTo-HistoryReason ([string]$_)) -cne [string]$reasonCases[$_] })
Check ($badR.Count -eq 0) ("(2) a reason is lower-cased and reduced to a-z 0-9 _ . - (" + $reasonCases.Count + " cases)" + $(if ($badR.Count) { " - WRONG: " + (($badR | ForEach-Object { "'" + $_ + "' -> '" + (ConvertTo-HistoryReason ([string]$_)) + "'" }) -join " | ") } else { "" }))
Check ((ConvertTo-HistoryReason $null) -ceq 'write') "(2) no reason is «write»"
$hostile = @($fa, ("a" + [char]0 + "b"), ("x" * 200), (("ab-" * 30) + "-"), ("a" * 59 + "-b"), '..\..\windows', 'C:\x', "a`nb", '%2e%2e', 'con', 'job.json', '.hidden', '-lead')
$badH = @($hostile | Where-Object { $r = ConvertTo-HistoryReason ([string]$_); ($r -cnotmatch '^[a-z0-9_][a-z0-9_.\-]{0,59}$') -or $r.EndsWith('-') -or $r.EndsWith('.') })
Check ($badH.Count -eq 0) ("(2) a hostile reason (Persian, NUL, 200 characters, a trailing dash at the cut, a path, a newline) always becomes a name of 1 to 60 safe characters, never one that begins or ends with a dot or a dash" + $(if ($badH.Count) { " - WRONG: " + ($badH -join " | ") } else { "" }))
Check ((ConvertTo-HistoryReason ("x" * 200)).Length -eq 60) "(2) a reason is cut at 60 characters"
$script:journalRoute = "/api/job/save"
Check ((Get-HistoryReasonFor "explicit") -ceq 'explicit' -and (Get-HistoryReasonFor "") -ceq 'api-job-save' -and (Get-HistoryReasonFor "  ") -ceq 'api-job-save') "(2) the writer's reason wins; without one the route being served names the copy"
$script:journalRoute = ""
Check ((Get-HistoryReasonFor "") -ceq 'write') "(2) with neither, the reason is «write»"

# --- the key of a path, and the target of a key ---
$d = New-Case
$kp = @(
    @($feedersFile, 'feeders.json'), @($cycleFile, 'cycle.json'), @($calibFile, 'nozzle-calibration.json'), @($jobFile, 'job.json'),
    @((Join-Path $jobsDir 'board1.json'), 'jobs/board1'), @((Join-Path $jobsDir ($fa + '.json')), ('jobs/' + $fa)), @((Join-Path $d 'FEEDERS.JSON'), 'feeders.json'),
    @($frameChecksFile, ''), @((Join-Path $d 'machine-state.json'), ''), @((Join-Path $jobsDir '.last.json'), ''), @((Join-Path (Join-Path $jobsDir '.kept') 'x.json'), ''),
    @((Join-Path $jobsDir 'a.json.bak'), ''), @((Join-Path (Join-Path $jobsDir 'sub') 'x.json'), ''), @((Join-Path $jobsDir 'con.json'), ''), @((Join-Path $jobsDir '.json'), ''),
    @(($feedersFile + '.bak'), ''), @((Join-Path $d 'data-history/feeders.json/x.json'), ''), @((Join-Path $d 'c2/job.json'), '')
)
$badK = @($kp | Where-Object { (Get-HistoryKeyForPath ([string]$_[0])) -cne [string]$_[1] })
Check ($badK.Count -eq 0) ("(2) the key of a path: the four files, a named job (a Persian name too), a path that differs by case; NOT frame-checks.json, machine-state.json, .last.json, .kept, a .bak, a subfolder, a device name, a copy in the history, another folder (" + $kp.Count + " cases)" + $(if ($badK.Count) { " - WRONG: " + (($badK | ForEach-Object { "'" + $_[0] + "' -> '" + (Get-HistoryKeyForPath ([string]$_[0])) + "'" }) -join " | ") } else { "" }))
Check ((Get-HistoryKeyForPath "") -ceq "" -and (Get-HistoryKeyForPath $null) -ceq "") "(2) an empty or missing path has no key"
Check ((Get-HistoryKeyForPath (Join-Path $d 'sub/../job.json')) -ceq 'job.json') "(2) a path is resolved before it is named (sub/../job.json is job.json)"
$tf = Resolve-HistoryTarget 'feeders.json'
Check ($tf.ok -and $tf.kind -ceq 'feeders' -and $tf.live -ceq [System.IO.Path]::GetFullPath($feedersFile) -and $tf.dir -ceq (Join-Path (Join-Path $d 'data-history') 'feeders.json')) "(2) feeders.json: its history is data-history/feeders.json beside the file"
$tn = Resolve-HistoryTarget ('jobs/' + $fa)
Check ($tn.ok -and $tn.kind -ceq 'named_job' -and $tn.name -ceq $fa -and $tn.live -ceq (Join-Path ([System.IO.Path]::GetFullPath($jobsDir)) ($fa + '.json')) -and $tn.dir -ceq (Join-Path (Join-Path (Join-Path $d 'data-history') 'jobs') ($fa + '.json'))) "(2) a named job: its history is data-history/jobs/<name>.json, beside the jobs folder and not inside it"
$tk = @(@('cycle.json', 'cycle'), @('nozzle-calibration.json', 'calibration'), @('job.json', 'job'))
Check (@($tk | Where-Object { $t = Resolve-HistoryTarget ([string]$_[0]); -not ($t.ok -and $t.kind -ceq [string]$_[1] -and $t.label -ceq [string]$_[0]) }).Count -eq 0) "(2) cycle.json, nozzle-calibration.json and job.json resolve to their kinds"
$noKeys = @('', 'FEEDERS.JSON', 'Feeders.json', 'machine-state.json', 'frame-checks.json', 'jobs/', 'jobs', 'jobs/../x', 'jobs/a/b', 'jobs\a', 'jobs/con', 'jobs/.last', 'jobs/.kept', 'jobs/..', '../feeders.json', 'feeders.json/', 'feeders.json ', 'C:\x', '/etc/passwd', 'job.json.bak', 'jobs/a:b', ('jobs/' + ('x' * 61)))
$badN = @($noKeys | Where-Object { $t = Resolve-HistoryTarget ([string]$_); $t.ok -or $t.code -cne 'history_file_unknown' -or [string]$t.why -eq '' })
Check ($badN.Count -eq 0) ("(2) a key that is not one of the four files or a valid job name is refused with history_file_unknown and a reason (" + $noKeys.Count + " cases)" + $(if ($badN.Count) { " - ACCEPTED: " + ($badN -join " | ") } else { "" }))
Check (-not (Resolve-HistoryTarget $null).ok) "(2) no key is no file"
Check (-not (Test-Path -LiteralPath (Join-Path $d 'data-history'))) "(2) resolving keys creates nothing"

# --- the rows of a history folder ---
$d = New-Case
$hd = Join-Path $d 'hist'
[void][System.IO.Directory]::CreateDirectory($hd)
PutText (Join-Path $hd '20261111T080503007Z-api-a.json') '{}'
PutText (Join-Path $hd '20261110T010101001Z-b.json') '{"x":1}'
foreach ($junk in @('notes.txt', '.20261111T080503007Z-x.json.tmp', '20261111T080503007Z-.json', '20261111T080503007-x.json', '20261301T000000000Z-x.json', 'x-20261111T080503007Z.json', '20261111T080503007Z-x.json.bak', ('20261111T080503007Z-' + ('r' * 61) + '.json'), '20261111T080503007Z-a b.json')) { PutText (Join-Path $hd $junk) 'junk' }
[void][System.IO.Directory]::CreateDirectory((Join-Path $hd '20261112T000000000Z-dir.json'))
$rows = @(Get-HistoryRows $hd)
Check ($rows.Count -eq 2 -and $rows[0].id -ceq '20261111T080503007Z-api-a' -and $rows[1].id -ceq '20261110T010101001Z-b') ("(2) only <stamp>-<reason>.json files are versions, newest first; a temporary copy, a .bak, a bad stamp, an empty or over-long reason, a space, a folder are not: " + (($rows | ForEach-Object { $_.id }) -join ","))
Check ($rows[0].stamp -ceq '20261111T080503007Z' -and $rows[0].reason -ceq 'api-a' -and $rows[0].bytes -eq 2 -and $rows[0].at -eq [datetime]::new(2026, 11, 11, 8, 5, 3, 7, [System.DateTimeKind]::Utc) -and $rows[1].bytes -eq 7) "(2) a row has its stamp, reason, size and the UTC time the stamp names"
PutText (Join-Path $hd '20261111T080503007Z-api-b.json') '{}'
$rows = @(Get-HistoryRows $hd)
Check ($rows.Count -eq 3 -and $rows[0].id -ceq '20261111T080503007Z-api-b' -and $rows[1].id -ceq '20261111T080503007Z-api-a') "(2) two copies with the same stamp are ordered by their whole name (ordinal), newest first"
Check (@(Get-HistoryRows (Join-Path $d 'nope')).Count -eq 0 -and @(Get-HistoryRows "").Count -eq 0 -and @(Get-HistoryRows $null).Count -eq 0) "(2) a missing folder, an empty path and no path have no rows"
$t = [pscustomobject]@{ dir = $hd }
$fr = Find-HistoryRow $t '20261110T010101001Z-b'
Check ($null -ne $fr -and $fr.id -ceq '20261110T010101001Z-b') "(2) a version is found by its id"
$noFind = @('', '20261110T010101001z-b', '20261110T010101001Z-B', '20261110T010101001Z-b.json', '..\x', '../hist/20261110T010101001Z-b', ('hist/20261110T010101001Z-b'), 'notes.txt', '20261110T010101001Z-b ', '20261111T080503007Z-api-a/../20261110T010101001Z-b')
Check (@($noFind | Where-Object { $null -ne (Find-HistoryRow $t $_) }).Count -eq 0 -and $null -eq (Find-HistoryRow $t $null)) ("(2) an id is matched exactly: another case, a suffix, a path, a file that is not a version are not found (" + $noFind.Count + " cases)")

# --- the prune plan ---
$now = [datetime]::new(2026, 11, 11, 12, 0, 0, [System.DateTimeKind]::Utc)
function New-PlanRow([datetime]$at, [string]$tag = "") { return [pscustomobject]@{ id = ((ConvertTo-HistoryStamp $at) + '-t' + $tag); at = $at } }
function Sort-Newest($list) { return @($list | Sort-Object -Property at -Descending) }
function Ids($rowList) { return (@($rowList | ForEach-Object { $_.id }) -join ",") }
$p = Get-HistoryPrunePlan @() $now 100 60
Check (@($p.keep).Count -eq 0 -and @($p.drop).Count -eq 0) "(2) prune plan: no copies, nothing to keep or drop"
$old1 = New-PlanRow $now.AddDays(-1000)
$p = Get-HistoryPrunePlan @($old1) $now 100 60
Check (@($p.keep).Count -eq 1 -and @($p.drop).Count -eq 0) "(2) prune plan: the only copy is kept however old it is"
$p = Get-HistoryPrunePlan @($old1) $now 0 60
Check (@($p.keep).Count -eq 1 -and @($p.drop).Count -eq 0) "(2) prune plan: the only copy is kept even when the newest-N rule is 0 and no day rule reaches it (never prune the last)"
$two = Sort-Newest @((New-PlanRow $now.AddDays(-1000) 'a'), (New-PlanRow $now.AddDays(-999) 'b'))
$p = Get-HistoryPrunePlan $two $now 100 60
Check (@($p.keep).Count -eq 2 -and @($p.drop).Count -eq 0) "(2) prune plan: two old copies are both kept (fewer than the newest 100)"
$p = Get-HistoryPrunePlan $two $now 0 60
Check (@($p.keep).Count -eq 1 -and $p.keep[0].id -ceq $two[0].id -and @($p.drop).Count -eq 1) "(2) prune plan: with the newest-N rule at 0 and nothing recent, exactly the newest one stays"
$anc = New-Object System.Collections.ArrayList
for ($i = 0; $i -lt 150; $i++) { [void]$anc.Add((New-PlanRow $now.AddDays(-200).AddHours($i) ([string]$i))) }
$anc = Sort-Newest $anc
$p = Get-HistoryPrunePlan $anc $now 100 60
Check (@($p.keep).Count -eq 100 -and @($p.drop).Count -eq 50 -and (Ids $p.keep) -ceq (Ids ($anc | Select-Object -First 100)) -and (Ids $p.drop) -ceq (Ids ($anc | Select-Object -Skip 100))) "(2) prune plan: 150 old copies keep the newest 100 and drop the oldest 50"
$tod = New-Object System.Collections.ArrayList
for ($i = 0; $i -lt 150; $i++) { [void]$tod.Add((New-PlanRow $now.Date.AddMinutes($i) ([string]$i))) }
$tod = Sort-Newest $tod
$p = Get-HistoryPrunePlan $tod $now 100 60
Check (@($p.keep).Count -eq 101 -and @($p.drop).Count -eq 49 -and (Ids $p.keep) -ceq (Ids (@($tod | Select-Object -First 100) + @($tod | Select-Object -Last 1)))) "(2) prune plan: 150 copies in one day keep the newest 100 AND the day's oldest copy (H2: the file as the day before ended; the newest-100 rule alone dropped exactly that one): 101 kept, 49 dropped"
$mixed = Sort-Newest @((New-PlanRow $now.Date.AddHours(1) 'a'), (New-PlanRow $now.Date.AddHours(2) 'b'), (New-PlanRow $now.Date.AddHours(3) 'c'), (New-PlanRow $now.AddDays(-1).Date.AddHours(5) 'd'), (New-PlanRow $now.AddDays(-1).Date.AddHours(9) 'e'), (New-PlanRow $now.AddDays(-5).Date.AddHours(1) 'f'), (New-PlanRow $now.AddDays(-5).Date.AddHours(8) 'g'), (New-PlanRow $now.AddDays(-5).Date.AddHours(23) 'h'))
$p = Get-HistoryPrunePlan $mixed $now 0 60
Check ((Ids $p.keep) -ceq (Ids @($mixed | Where-Object { $_.id -match '-t[acedfh]$' })) -and @($p.drop).Count -eq 2 -and (Ids $p.drop) -ceq (Ids @($mixed | Where-Object { $_.id -match '-t[bg]$' }))) "(2) prune plan: with the newest-N rule at 0, the newest AND the oldest copy of each day within the window stay (3 days: 6 kept, the 2 in between dropped)"
$p = Get-HistoryPrunePlan $mixed $now 1 60
Check (@($p.keep).Count -eq 6 -and @($p.drop).Count -eq 2) "(2) prune plan: the newest copy is also the newest of today, so it is not counted twice"
# a day with a single copy: it is both the newest and the oldest of its day, and is kept once
$oneDay = Sort-Newest @((New-PlanRow $now.Date.AddHours(2) 'a'), (New-PlanRow $now.AddDays(-1).Date.AddHours(5) 'b'), (New-PlanRow $now.AddDays(-3).Date.AddHours(5) 'c'), (New-PlanRow $now.AddDays(-3).Date.AddHours(6) 'd'))
$p = Get-HistoryPrunePlan $oneDay $now 0 60
Check (@($p.keep).Count -eq 4 -and @($p.drop).Count -eq 0) "(2) prune plan: a day with one copy keeps it (newest and oldest at once), a day with two keeps both: nothing dropped"
# the oldest copy of a day OUTSIDE the window is not kept by the day rule (only the window's days have one)
$outDay = Sort-Newest @((New-PlanRow $now 'a'), (New-PlanRow $now.AddDays(-100).Date.AddHours(1) 'b'), (New-PlanRow $now.AddDays(-100).Date.AddHours(2) 'c'), (New-PlanRow $now.AddDays(-100).Date.AddHours(3) 'd'))
$p = Get-HistoryPrunePlan $outDay $now 1 60
Check (@($p.keep).Count -eq 1 -and $p.keep[0].id -like '*-ta' -and @($p.drop).Count -eq 3) "(2) prune plan: the oldest copy of a day outside the 60-day window is not kept by the day rule: 1 kept (the newest), 3 dropped"
# the 60-day boundary: today is day 1, so the window opens on 2026-09-13
$edge = Sort-Newest @((New-PlanRow $now 'now'), (New-PlanRow ([datetime]::new(2026, 9, 13, 0, 0, 0, [System.DateTimeKind]::Utc)) 'in'), (New-PlanRow ([datetime]::new(2026, 9, 12, 23, 59, 59, 999, [System.DateTimeKind]::Utc)) 'out'), (New-PlanRow ([datetime]::new(2026, 9, 12, 10, 0, 0, [System.DateTimeKind]::Utc)) 'out2'))
$p = Get-HistoryPrunePlan $edge $now 1 60
Check ((Ids $p.keep) -ceq (Ids @($edge | Where-Object { $_.id -like '*-tnow' -or $_.id -like '*-tin' })) -and @($p.drop).Count -eq 2) "(2) prune plan: the 60-day window opens at 00:00 UTC on the 60th day (today counts as the first): 2026-09-13 00:00 is kept, 2026-09-12 23:59:59.999 is not"
$p = Get-HistoryPrunePlan $edge $now 1 1
Check (@($p.keep).Count -eq 1 -and $p.keep[0].id -like '*-tnow') "(2) prune plan: a window of 1 day is today"
$p0 = Get-HistoryPrunePlan $edge $now 1 0
Check ((Ids $p0.keep) -ceq (Ids $p.keep)) "(2) prune plan: a window of 0 days is read as 1, never as none"
# the 200-copy matrix: 120 today a minute apart, then one a day for 80 days
$big = New-Object System.Collections.ArrayList
for ($i = 0; $i -lt 120; $i++) { [void]$big.Add((New-PlanRow $now.Date.AddMinutes($i) ('m' + $i))) }
for ($i = 1; $i -le 80; $i++) { [void]$big.Add((New-PlanRow $now.Date.AddDays(-$i).AddHours(12) ('d' + $i))) }
$big = Sort-Newest $big
$p = Get-HistoryPrunePlan $big $now 100 60
$expKeep = @($big | Select-Object -First 100) + @($big | Where-Object { $_.id -match '-td([0-9]+)$' -and [int]$Matches[1] -le 59 }) + @($big | Where-Object { $_.id -like '*-tm0' })
Check (@($p.keep).Count -eq 160 -and @($p.drop).Count -eq 40 -and (Ids $p.keep) -ceq (Ids ($big | Where-Object { $expKeep.id -contains $_.id }))) "(2) prune plan: 200 copies (120 today, then one a day for 80 days) keep the newest 100, today's oldest copy and the 59 days before today: 160 kept, 40 dropped"
# H2: the copies somebody made a decision about are never pruned: before-restore-*, restore-*, deleted and any reason that is not a routine one (api-<route>, run-first-done, write, tick, stop).
function New-ReasonRow([datetime]$at, [string]$reason) { return [pscustomobject]@{ id = ((ConvertTo-HistoryStamp $at) + '-' + $reason); at = $at; reason = $reason } }
$protNames = @('before-restore-20261001T000000000Z', 'restore-20261001T000000000Z', 'deleted', 'operator-note', 'api-', 'Write')
$routNames = @('api-calibration-save', 'run-first-done', 'write', 'tick', 'stop', 'api-job-save')
$reasonRows = New-Object System.Collections.ArrayList
$hrs = 0
foreach ($nm in (@('api-newest') + @($protNames) + @($routNames))) { [void]$reasonRows.Add((New-ReasonRow $now.AddDays(-200).AddHours(-$hrs) $nm)); $hrs++ }
$reasonRows = Sort-Newest $reasonRows
$p = Get-HistoryPrunePlan $reasonRows $now 1 60
$keptReasons = @($p.keep | ForEach-Object { $_.reason }) -join ","
Check (@($p.keep).Count -eq 1 + $protNames.Count -and @($p.drop).Count -eq $routNames.Count -and (@($protNames | Where-Object { @($p.keep | ForEach-Object { $_.reason }) -ccontains $_ }).Count -eq $protNames.Count) -and (@($routNames | Where-Object { @($p.drop | ForEach-Object { $_.reason }) -ccontains $_ }).Count -eq $routNames.Count)) ("(2) prune plan: 200-day-old copies are kept when their reason is not a routine one (before-restore-*, restore-*, deleted, an operator's own note, a bare api-, a different case) and dropped when it is (api-<route>, run-first-done, write, tick, stop): kept [" + $keptReasons + "]")
$noReason = Sort-Newest @((New-PlanRow $now.AddDays(-300) 'a'), (New-PlanRow $now.AddDays(-301) 'b'), (New-PlanRow $now.AddDays(-302) 'c'))
$p = Get-HistoryPrunePlan $noReason $now 1 60
Check (@($p.keep).Count -eq 1 -and @($p.drop).Count -eq 2) "(2) prune plan: a row with no reason at all is routine (Get-HistoryRows always gives one), so the plan of rows that carry only an id and a time is unchanged"
# the only copy, even when its reason is routine and nothing else keeps it
$onlyRouting = @((New-ReasonRow $now.AddDays(-500) 'api-x'))
$p = Get-HistoryPrunePlan $onlyRouting $now 0 60
Check (@($p.keep).Count -eq 1 -and @($p.drop).Count -eq 0) "(2) prune plan: the only copy is never pruned, whatever its reason, with every rule at its minimum"
$fut = Sort-Newest @((New-PlanRow $now.AddDays(1) 'f'), (New-PlanRow $now 'n'), (New-PlanRow $now.AddDays(-400) 'o'))
$p = Get-HistoryPrunePlan $fut $now 1 60
Check (@($p.keep).Count -eq 2 -and $p.keep[0].id -like '*-tf' -and $p.keep[1].id -like '*-tn' -and @($p.drop).Count -eq 1) "(2) prune plan: a copy stamped in the future (a clock that was ahead) is kept as the newest of its day, with no error"
# 150 random scenarios against a second formulation: age in whole days, and a seen-days table, instead of a cut date
function Get-RefKeep($times, $reasons, $protList, [datetime]$nowUtc, [int]$kn, [int]$kd) {
    $n = $times.Count
    if ($n -eq 0) { return "" }
    $keep = @{}
    for ($i = 0; $i -lt [Math]::Min($kn, $n); $i++) { $keep[$i] = $true }
    $win = [Math]::Max(1, $kd)
    $first = @{}; $last = @{}
    for ($i = 0; $i -lt $n; $i++) {
        $age = [int][Math]::Round(($nowUtc.Date - $times[$i].Date).TotalDays)
        if ($age -gt ($win - 1)) { continue }
        $k = [string]$times[$i].Date.Ticks
        if (-not $first.ContainsKey($k)) { $first[$k] = $i }
        $last[$k] = $i
    }
    foreach ($k in $first.Keys) { $keep[[int]$first[$k]] = $true; $keep[[int]$last[$k]] = $true }
    for ($i = 0; $i -lt $n; $i++) { if ($protList -ccontains [string]$reasons[$i]) { $keep[$i] = $true } }
    if ($keep.Count -eq 0) { $keep[0] = $true }
    return ((@($keep.Keys | Sort-Object) | ForEach-Object { [string]$_ }) -join ",")
}
$rng = New-Object System.Random 20261112
$badSc = New-Object System.Collections.ArrayList
$knChoices = @(0, 1, 5, 100)
$kdChoices = @(1, 3, 60)
$routPool = @('', 'api-calibration-save', 'api-feeder-set', 'run-first-done', 'write', 'tick', 'stop')
$protPool = @('before-restore-20261101T000000000Z', 'restore-20261101T000000000Z', 'deleted', 'operator-note', 'api-', 'Write')
$sawProtected = 0; $sawOldestExtra = 0
for ($sc = 0; $sc -lt 200; $sc++) {
    $n = $rng.Next(0, 121)
    $set = New-Object 'System.Collections.Generic.HashSet[long]'
    $times = New-Object System.Collections.ArrayList
    while ($times.Count -lt $n) {
        $mins = [long]$rng.Next(0, 120 * 24 * 60)
        if ($set.Add($mins)) { [void]$times.Add($now.AddMinutes(-$mins)) }
    }
    $sorted = @($times | Sort-Object -Descending)
    $reasons = @(); for ($i = 0; $i -lt $sorted.Count; $i++) { if ($rng.Next(0, 100) -lt 15) { $reasons += $protPool[$rng.Next(0, $protPool.Count)] } else { $reasons += $routPool[$rng.Next(0, $routPool.Count)] } }
    $rows = @(); for ($i = 0; $i -lt $sorted.Count; $i++) { $rows += ,([pscustomobject]@{ id = [string]$i; at = $sorted[$i]; reason = [string]$reasons[$i] }) }
    $kn = $knChoices[$rng.Next(0, 4)]; $kd = $kdChoices[$rng.Next(0, 3)]
    $plan = Get-HistoryPrunePlan $rows $now $kn $kd
    $gotKeep = ((@($plan.keep | ForEach-Object { [int]$_.id } | Sort-Object) | ForEach-Object { [string]$_ }) -join ",")
    $ref = Get-RefKeep $sorted $reasons $protPool $now $kn $kd
    $all = (@($plan.keep | ForEach-Object { [int]$_.id }) + @($plan.drop | ForEach-Object { [int]$_.id }) | Sort-Object) -join ","
    $want = ""
    if ($n -gt 0) { $want = ((0..($n - 1)) | ForEach-Object { [string]$_ }) -join "," }
    # The newest copy is always kept when the newest-N rule is at least 1 (the server's is 100); with it at 0 something is always kept (the only copy is never pruned).
    $inv = ($all -ceq $want) -and ($n -eq 0 -or (@($plan.keep).Count -ge 1 -and ($kn -lt 1 -or [int]$plan.keep[0].id -eq 0)))
    $inv = $inv -and (@($plan.drop | Where-Object { $protPool -ccontains [string]$_.reason }).Count -eq 0)
    $sawProtected += @($reasons | Where-Object { $protPool -ccontains $_ }).Count
    if ($gotKeep -cne $ref -or -not $inv) { [void]$badSc.Add("scenario " + $sc + " n=" + $n + " kn=" + $kn + " kd=" + $kd + " got [" + $gotKeep + "] ref [" + $ref + "]") }
}
Check ($badSc.Count -eq 0 -and $sawProtected -gt 100) ("(2) prune plan: 200 random scenarios (0 to 120 copies over 120 days, a random 15% with a protected reason, newest-N of 0/1/5/100, windows of 1/3/60 days) agree with a second formulation that keeps the newest and the oldest copy of each day in the window and every protected reason; every copy is kept or dropped once, something is always kept (the newest whenever the newest-N rule is 1 or more), and no protected copy is ever dropped (" + $sawProtected + " protected copies were generated)" + $(if ($badSc.Count) { " - " + ($badSc | Select-Object -First 3) -join " | " } else { "" }))

# =============================== (3) the copy ===============================
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
$r = Add-HistoryCopy $feedersFile "t"
Check ($r.ok -and $r.tracked -and -not $r.copied -and $r.skipped -ceq 'no_file' -and $r.code -ceq '' -and -not (Test-Path -LiteralPath (Join-Path $d 'data-history'))) "(3) a file that is not there yet (the first write) has nothing to copy: ok, skipped no_file, and no folder is made"
PutText $frameChecksFile '{"a":1}'
$r = Add-HistoryCopy $frameChecksFile "t"
Check ($r.ok -and -not $r.tracked -and -not $r.copied -and -not (Test-Path -LiteralPath (Join-Path $d 'data-history'))) "(3) a file whose history is not kept (frame-checks.json) is passed over: ok, not tracked, no folder"
$r = Add-HistoryCopy (Join-Path $d 'machine-state.json') "t"
Check ($r.ok -and -not $r.tracked) "(3) another file, even a missing one, is not tracked"
$feedersA = [byte[]]($bomBytes + (B (New-FeedersText @{ 1 = @(100.5, 50.25) })))
Put $feedersFile $feedersA
$r = Add-HistoryCopy $feedersFile "api-feeder-teach"
$rows = Rows 'feeders.json'
Check ($r.ok -and $r.copied -and $rows.Count -eq 1 -and $r.id -ceq '20261111T080000000Z-api-feeder-teach' -and $rows[0].id -ceq $r.id -and (Same-Bytes (Get-Bytes $rows[0].path) $feedersA)) "(3) the copy is the file's exact bytes, a byte-order mark included, under <UTC stamp>-<reason>.json in data-history/feeders.json beside the file"
Check ((Get-Bytes $rows[0].path)[0] -eq 0xEF -and (Test-Path -LiteralPath (Join-Path (Join-Path $d 'data-history') 'feeders.json')) -and (Same-Bytes (Get-Bytes $feedersFile) $feedersA)) "(3) the file itself is left as it was"
$r2 = Add-HistoryCopy $feedersFile "api-feeder-teach"
Check ($r2.ok -and -not $r2.copied -and $r2.skipped -ceq 'same_as_newest' -and $r2.id -ceq $r.id -and (Rows 'feeders.json').Count -eq 1) "(3) the same bytes are not copied twice: skipped same_as_newest, and the answer names the copy that holds them"
$feedersB = B (New-FeedersText @{ 1 = @(100.5, 50.25); 2 = @(101.5, 51.25) })
Put $feedersFile $feedersB
$r3 = Add-HistoryCopy $feedersFile "second"
$rows = Rows 'feeders.json'
Check ($r3.ok -and $r3.copied -and $rows.Count -eq 2 -and $rows[0].id -ceq '20261111T080000001Z-second' -and $rows[1].id -ceq $r.id) "(3) a clock that stands still makes the next stamp one millisecond later, so the stamps only go forward and the newest sorts first"
Set-Clock '2026-11-10T00:00:00Z'
Put $feedersFile ([byte[]]($feedersB + [byte[]](0x20)))
$r4 = Add-HistoryCopy $feedersFile "clock-back"
$rows = Rows 'feeders.json'
Check ($r4.ok -and $r4.copied -and $rows.Count -eq 3 -and [string]::CompareOrdinal([string]$rows[0].stamp, [string]$rows[1].stamp) -gt 0 -and $rows[0].id -ceq '20261111T080000002Z-clock-back') "(3) a clock set back (a wrong time, a changed zone) still gives a later stamp than the newest copy: the order is never the clock's"
Set-Clock '2026-11-11T09:00:00Z'
Put $feedersFile $feedersB
$r5 = Add-HistoryCopy $feedersFile "back-to-b"
Put $feedersFile $feedersA
$r6 = Add-HistoryCopy $feedersFile "back-to-a"
$rows = Rows 'feeders.json'
Check ($r5.copied -and $r6.copied -and $rows.Count -eq 5) "(3) only the NEWEST copy is compared: A, B, A makes three copies, none lost"
$shaSet = @($rows | ForEach-Object { Sha (Get-Bytes $_.path) } | Sort-Object -Unique)
Check ($shaSet.Count -eq 3) "(3) and the bytes of each copy are what the file held then (three different contents)"
# a different case of the path is the same file's history
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
Put $feedersFile $feedersA
$r = Add-HistoryCopy (Join-Path $d 'Feeders.JSON') 'case'
Check ($r.ok -and $r.tracked -and $r.copied -and (Rows 'feeders.json').Count -eq 1) "(3) a path spelt in another case reaches the same history (Windows does not tell them apart)"
# a named job, a Persian name
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
[void][System.IO.Directory]::CreateDirectory($jobsDir)
$jp = Join-Path $jobsDir ($fa + '.json')
Put $jp (B (New-JobText $fa 2))
$r = Add-HistoryCopy $jp 'x'
$rowsJ = Rows ('jobs/' + $fa)
Check ($r.ok -and $r.copied -and $rowsJ.Count -eq 1 -and $rowsJ[0].path.Contains('data-history') -and -not (@(Get-ChildItem -LiteralPath $jobsDir -Force -Recurse | Where-Object { $_.FullName -like '*data-history*' }).Count)) "(3) a named job (a Persian name with a half-space) has its own folder in data-history/jobs, and nothing of the history is inside the jobs folder"
Check ((Same-Bytes (Get-Bytes $rowsJ[0].path) (Get-Bytes $jp))) "(3) and its copy is exact"
# the copy and the temporary
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
Put $feedersFile $feedersA
[void](Add-HistoryCopy $feedersFile 'x')
Check ((Count-Tmp $d) -eq 0) "(3) no temporary file is left beside a copy"

# --- a name another writer takes meanwhile: the copy is never put over it (found by the concurrent-writer stress of test_job_store.ps1, which met "no free name" once in about ten runs) ---
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
$hdN = Hdir 'feeders.json'
[void][System.IO.Directory]::CreateDirectory($hdN)
Check ((Get-HistoryNextStamp $hdN '20261111T080000000Z') -ceq '20261111T080000001Z') "(3) the stamp after one, in an empty folder, is one millisecond later"
PutText (Join-Path $hdN '20261111T080000009Z-a.json') '{}'
Check ((Get-HistoryNextStamp $hdN '20261111T080000001Z') -ceq '20261111T080000010Z' -and (Get-HistoryNextStamp $hdN '20261111T090000000Z') -ceq '20261111T090000001Z') "(3) the stamp after one is also later than the newest copy listed now (a copy another writer made meanwhile), and never earlier than the stamp asked about"
Check ((Get-HistoryNextStamp (Join-Path $d 'nope') '20261111T080000000Z') -ceq '20261111T080000001Z') "(3) in a folder that is not there it is one millisecond later"
Remove-Item -LiteralPath $hdN -Recurse -Force
Put $feedersFile $feedersA
$script:intruded = 0
$script:historyBeforeSwap = { param($t, $f) if ([string]$f -like '*data-history*' -and $script:intruded -lt 1) { $script:intruded++; [System.IO.File]::WriteAllBytes([string]$f, [byte[]](0x7B, 0x69, 0x7D)) } }
$rN = Add-HistoryCopy $feedersFile "race"
$script:historyBeforeSwap = $null
$rowsN = Rows 'feeders.json'
Check ($rN.ok -and $rN.copied -and $rowsN.Count -eq 2 -and $rowsN[0].id -ceq '20261111T080000001Z-race' -and (Same-Bytes (Get-Bytes $rowsN[0].path) $feedersA) -and $rowsN[1].id -ceq '20261111T080000000Z-race' -and (Same-Bytes (Get-Bytes $rowsN[1].path) ([byte[]](0x7B, 0x69, 0x7D)))) "(3) a copy whose name is taken between the check and the swap goes under the next stamp, and the copy that took the name keeps its own bytes (a move that refuses a taken name, never a replace)"
Check ((Count-Tmp $d) -eq 0 -and (Same-Bytes (Get-Bytes $feedersFile) $feedersA)) "(3) and no temporary file is left, and the file itself is untouched"
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
Put $feedersFile $feedersA
$script:intruded = 0
$script:historyBeforeSwap = { param($t, $f) if ([string]$f -like '*data-history*' -and $script:intruded -lt 60) { $script:intruded++; [System.IO.File]::WriteAllBytes([string]$f, [byte[]](0x7B, 0x7D)) } }
$rN = Add-HistoryCopy $feedersFile "chase"
$script:historyBeforeSwap = $null
$rowsN = Rows 'feeders.json'
Check ($rN.ok -and $rN.copied -and $rowsN.Count -eq 61 -and $script:intruded -eq 60 -and (Same-Bytes (Get-Bytes $rowsN[0].path) $feedersA) -and @($rowsN | Select-Object -Skip 1 | Where-Object { (Get-Bytes $_.path).Length -ne 2 }).Count -eq 0) "(3) sixty names taken in a row (more than the fifty the copy used to try) are all stepped past: the copy is made, the sixty others are untouched"
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
Put $feedersFile $feedersA
$script:historyBeforeSwap = { param($t, $f) if ([string]$f -like '*data-history*') { [System.IO.File]::WriteAllBytes([string]$f, [byte[]](0x7B, 0x7D)) } }
$rN = Add-HistoryCopy $feedersFile "never"
$script:historyBeforeSwap = $null
$rowsN = Rows 'feeders.json'
Check (-not $rN.ok -and $rN.code -ceq 'history_copy_failed' -and $rN.why -like '*no free name for the copy*' -and $rN.why -like '*nothing was written*' -and @($rowsN | Where-Object { (Get-Bytes $_.path).Length -ne 2 }).Count -eq 0 -and (Count-Tmp $d) -eq 0) "(3) a name that is taken every time is refused as a failed copy (history_copy_failed, «no free name»), no copy of anyone's is replaced and no temporary is left"

$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
Put $feedersFile $feedersA
$script:burst = 0
$script:historyBeforeSwap = { param($t, $f)
    if ([string]$f -like '*data-history*' -and $script:burst -lt 1) {
        $script:burst++
        $s0 = ConvertFrom-HistoryStamp ([System.IO.Path]::GetFileName([string]$f).Substring(0, 19))
        for ($i = 0; $i -lt 250; $i++) { [System.IO.File]::WriteAllBytes((Join-Path ([System.IO.Path]::GetDirectoryName([string]$f)) ((ConvertTo-HistoryStamp $s0.AddMilliseconds($i)) + '-api-burst.json')), [byte[]](0x7B, 0x7D)) }
    }
}
$rN = Add-HistoryCopy $feedersFile "api-burst"
$script:historyBeforeSwap = $null
$rowsN = Rows 'feeders.json'
Check ($rN.ok -and $rN.copied -and $rowsN.Count -eq 101 -and $rowsN[0].id -ceq '20261111T080000250Z-api-burst' -and (Same-Bytes (Get-Bytes $rowsN[0].path) $feedersA) -and $rowsN[1].id -ceq '20261111T080000249Z-api-burst' -and $rowsN[100].id -ceq '20261111T080000000Z-api-burst' -and @($rowsN | Select-Object -Skip 1 | Where-Object { (Get-Bytes $_.path).Length -ne 2 }).Count -eq 0) "(3) 250 copies another writer made between the listing and the swap are stepped past in one go (past the newest listed now, not a millisecond at a time, which would give up after 200): the copy is made after them, none of theirs is touched, and the pruning that follows keeps the newest 100 and the oldest copy of that day (101)"

# --- pruning on a write ---
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
Put $feedersFile $feedersA
$hdir = Hdir 'feeders.json'
[void][System.IO.Directory]::CreateDirectory($hdir)
$base = [datetime]::new(2026, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
for ($i = 0; $i -lt 105; $i++) { PutText (Join-Path $hdir ((ConvertTo-HistoryStamp $base.AddHours($i)) + '-api-old.json')) ('{"i":' + $i + '}') }
PutText (Join-Path $hdir 'notes.txt') 'keep me'
$r = Add-HistoryCopy $feedersFile 'api-new'
$rows = Rows 'feeders.json'
Check ($r.ok -and $r.copied -and $rows.Count -eq 100 -and $rows[0].id -ceq '20261111T080000000Z-api-new') "(3) a copy prunes: 105 old copies and the new one is 106; the newest 100 stay"
$oldLeft = @($rows | Where-Object { $_.reason -ceq 'api-old' } | ForEach-Object { $_.stamp })
$expectLeft = @(6..104 | ForEach-Object { ConvertTo-HistoryStamp $base.AddHours($_) } | Sort-Object -Descending)
Check ((($oldLeft | Sort-Object -Descending) -join ",") -ceq ($expectLeft -join ",")) "(3) it is the 6 OLDEST that went, and the 99 newest old copies are all still there"
Check ((Get-Content -LiteralPath (Join-Path $hdir 'notes.txt') -Raw) -ceq 'keep me') "(3) a file that is not a version is never touched by pruning"
# the day rule on a write: one old copy per day within the window survives when the newest-100 rule would drop it
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
Put $feedersFile $feedersA
$hdir = Hdir 'feeders.json'
[void][System.IO.Directory]::CreateDirectory($hdir)
for ($i = 0; $i -lt 120; $i++) { PutText (Join-Path $hdir ((ConvertTo-HistoryStamp ([datetime]::new(2026, 11, 10, 0, 0, 0, [System.DateTimeKind]::Utc).AddMinutes($i))) + '-api-y.json')) ('{"i":' + $i + '}') }
for ($i = 1; $i -le 3; $i++) { PutText (Join-Path $hdir ((ConvertTo-HistoryStamp ([datetime]::new(2026, 10, 1, 0, 0, 0, [System.DateTimeKind]::Utc).AddDays($i).AddHours(3))) + '-api-z.json')) '{}' }
$r = Add-HistoryCopy $feedersFile 'api-new'
$rows = Rows 'feeders.json'
$zs = @($rows | Where-Object { $_.reason -ceq 'api-z' })
$ys = @($rows | Where-Object { $_.reason -ceq 'api-y' })
Check ($r.ok -and $zs.Count -eq 3 -and $ys.Count -eq 100 -and $rows.Count -eq 104) "(3) the newest copy of each of the last 60 days stays even when 100 newer copies exist, and so does the OLDEST copy of each of those days (3 older days kept, the 100 newest kept, and yesterday's oldest: 99 + 1 of yesterday's and today's)"
Check (@($ys | Where-Object { $_.id -ceq '20261110T000000000Z-api-y' }).Count -eq 1 -and (Get-Content -LiteralPath ($ys | Where-Object { $_.id -ceq '20261110T000000000Z-api-y' }).path -Raw) -ceq '{"i":0}') "(3) the one that stays is yesterday's first copy (the file as the day before ended), with its own bytes"
# H2: more than 100 autosaves in one UTC day. Before, the newest-100 rule alone dropped the day's FIRST copy - the file as the day before ended.
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
Put $feedersFile $feedersA
$hdir = Hdir 'feeders.json'
[void][System.IO.Directory]::CreateDirectory($hdir)
$dayStart = [datetime]::new(2026, 11, 11, 0, 0, 0, [System.DateTimeKind]::Utc)
for ($i = 0; $i -lt 130; $i++) { PutText (Join-Path $hdir ((ConvertTo-HistoryStamp $dayStart.AddMinutes($i)) + '-api-autosave.json')) ('{"i":' + $i + '}') }
$r = Add-HistoryCopy $feedersFile 'api-new'
$rows = Rows 'feeders.json'
$firstOfDay = @($rows | Where-Object { $_.id -ceq '20261111T000000000Z-api-autosave' })
Check ($r.ok -and $r.copied -and $rows.Count -eq 101 -and $firstOfDay.Count -eq 1 -and (Get-Content -LiteralPath $firstOfDay[0].path -Raw) -ceq '{"i":0}') "(3) 130 autosaves in one UTC day and one more copy: the newest 100 stay AND the day's first copy (the file as the day before ended) with its own bytes: 101 copies"
$left = @($rows | Where-Object { $_.reason -ceq 'api-autosave' } | ForEach-Object { $_.stamp } | Sort-Object)
$expectDay = @(0) + @(31..129)
Check (($left -join ",") -ceq ((@($expectDay | ForEach-Object { ConvertTo-HistoryStamp $dayStart.AddMinutes($_) }) | Sort-Object) -join ",")) "(3) it is the 30 copies between the first and the newest hundred that went, and nothing else"
Check ((Invoke-HistoryPrune $hdir) -eq 0 -and (Rows 'feeders.json').Count -eq 101) "(3) pruning again deletes nothing: the plan is stable"
# H2: a copy somebody decided about is never pruned, however old and however many copies there are
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
Put $feedersFile $feedersA
$hdir = Hdir 'feeders.json'
[void][System.IO.Directory]::CreateDirectory($hdir)
$base = [datetime]::new(2026, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
$protectedIds = @('20260101T000000000Z-before-restore-20260101T000000000Z', '20260102T000000000Z-restore-20260101T000000000Z', '20260103T000000000Z-deleted', '20260104T000000000Z-operator-note')
foreach ($pid2 in $protectedIds) { PutText (Join-Path $hdir ($pid2 + '.json')) '{"keep":1}' }
for ($i = 0; $i -lt 130; $i++) { PutText (Join-Path $hdir ((ConvertTo-HistoryStamp $base.AddDays(10).AddHours($i)) + '-api-old.json')) ('{"i":' + $i + '}') }
$r = Add-HistoryCopy $feedersFile 'api-new'
$ids = @((Rows 'feeders.json') | ForEach-Object { $_.id })
Check ($r.ok -and @($protectedIds | Where-Object { $ids -ccontains $_ }).Count -eq 4 -and @((Rows 'feeders.json') | Where-Object { $_.reason -ceq 'api-old' }).Count -eq 99) "(3) a before-restore, a restore, a deleted and an operator's own reason are never pruned, however old (all 4 stay), while the routine copies go by the newest-100 rule (99 + the new one)"
# the deletion of a named job leaves a «deleted» copy that pruning of that job's folder keeps
Check ((Invoke-HistoryPrune $hdir) -eq 0) "(3) and a second pass deletes nothing"
# H2: the history count the missing-file guard uses and the list the page shows agree, over valid names, foreign names and impossible times
. ([scriptblock]::Create((Get-FnText 'Get-SavedFileExtraCopies')))
$d = New-Case
$hdir = Hdir 'feeders.json'
[void][System.IO.Directory]::CreateDirectory($hdir)
$good = @('20261101T100000000Z-api-a.json', '20261102T100000000Z-before-restore-20261101T100000000Z.json', '20261103T235959999Z-deleted.json', '20200101T000000000Z-write.json')
$foreign = @('notes.txt', '20261301T100000000Z-save.json', '20261101T100000000Z-.json', 'readme.json', '20261101T100000000Z-save.txt', '20261101T100000Z-save.json', '20260230T100000000Z-save.json', '20261101T250000000Z-save.json', '20261101T100000000Z-' + ('a' * 61) + '.json', '20261101T100000000Z-a b.json')
foreach ($nm in ($good + $foreign)) { PutText (Join-Path $hdir $nm) '{}' }
$cnt = (Get-SavedFileExtraCopies $feedersFile).history
Check ($cnt -eq (Rows 'feeders.json').Count -and $cnt -eq $good.Count) ("(3) the number of versions the missing-file guard counts in data-history/<file>/ is the number Get-HistoryRows lists (" + $cnt + " of " + ($good.Count + $foreign.Count) + " files: valid names only, a real time, a reason of 1 to 60 characters)")
# pruning never refuses a write, and never takes the only copy
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
Put $feedersFile $feedersA
function Get-HistoryPrunePlan { throw "plan broke (test)" }
$r = Add-HistoryCopy $feedersFile 'x'
$pruned = Invoke-HistoryPrune (Hdir 'feeders.json')
. ([scriptblock]::Create((Get-FnText 'Get-HistoryPrunePlan')))
Check ($r.ok -and $r.copied -and (Rows 'feeders.json').Count -eq 1 -and $pruned -eq 0) "(3) a prune that fails does not refuse the write: the copy is made, the answer is ok"
$d = New-Case
$hdir = Hdir 'feeders.json'
[void][System.IO.Directory]::CreateDirectory($hdir)
PutText (Join-Path $hdir '20200101T000000000Z-ancient.json') '{}'
Check ((Invoke-HistoryPrune $hdir) -eq 0 -and (Rows 'feeders.json').Count -eq 1) "(3) the only copy is never pruned, however old"
PutText (Join-Path $hdir '20200102T000000000Z-ancient2.json') '{}'
Check ((Invoke-HistoryPrune $hdir) -eq 0 -and (Rows 'feeders.json').Count -eq 2) "(3) two old copies are both kept (fewer than the newest 100)"
Check ((Invoke-HistoryPrune (Join-Path $d 'nope')) -eq 0 -and (Invoke-HistoryPrune "") -eq 0) "(3) pruning a folder that is not there does nothing and does not fail"

# =============================== (4) every writer produces a copy ===============================
# A helper: the writer runs, and the history of `key` then holds exactly one more copy, whose bytes are the file's content BEFORE and whose reason is as given.
function Test-WriterCopy([string]$label, [string]$key, [byte[]]$before, [scriptblock]$write, [string]$reasonLike, [bool]$fileHoldsAfter = $true) {
    $nBefore = (Rows $key).Count
    $liveBefore = ShaOf (Live $key)
    $res = & $write
    $rows = Rows $key
    $ok = ($rows.Count -eq $nBefore + 1)
    $top = $null
    if ($rows.Count -gt 0) { $top = $rows[0] }
    $holds = ($null -ne $top -and (Same-Bytes (Get-Bytes $top.path) $before))
    $reasonOk = ($null -ne $top -and ([string]$top.reason -like $reasonLike))
    $changed = ((ShaOf (Live $key)) -cne $liveBefore) -or (-not $fileHoldsAfter)
    Check ($ok -and $holds -and $reasonOk -and $changed) ("(4) " + $label + ": one more copy (" + $(if ($null -ne $top) { $top.id } else { "none" }) + "), holding the file as it was before, reason like '" + $reasonLike + "'" + $(if (-not $ok) { " - copies " + $nBefore + " -> " + $rows.Count } elseif (-not $holds) { " - the bytes differ" } elseif (-not $reasonOk) { " - reason " + $top.reason } elseif (-not $changed) { " - the file did not change" } else { "" }))
    $script:wres = $res
}
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
$script:journalRoute = '/api/cycle/feeder-teach'
$fa0 = B (New-FeedersText @{ 1 = @(100.5, 50.25) })
Put $feedersFile $fa0
$obj = ConvertFrom-Json (New-FeedersText @{ 1 = @(100.5, 50.25); 2 = @(110.5, 60.25) })
Test-WriterCopy 'Save-CycleFile on feeders.json' 'feeders.json' $fa0 { Save-CycleFile $feedersFile $obj } 'api-cycle-feeder-teach'
$w = $script:wres
Check ($w -ceq "" -and @((Get-FeedersFileState).data.feeders.Keys).Count -eq 2) "(4) and the write itself went through, and the file reads back with both feeders"
$w = Save-CycleFile $feedersFile $obj "explicit-reason"
$rowsF = Rows 'feeders.json'
Check ($w -ceq "" -and $rowsF.Count -eq 2 -and $rowsF[0].reason -ceq 'explicit-reason' -and (Same-Bytes (Get-Bytes $rowsF[0].path) (Get-Bytes $feedersFile))) "(4) a second write of the same object copies the file as the first write left it (the newest copy was the one before it), under the reason the writer gave"
$script:journalRoute = ""
Set-Clock '2026-11-11T08:00:01Z'
$cy0 = B (New-CycleText 1)
Put $cycleFile $cy0
$objC = ConvertFrom-Json (New-CycleText 2 450.0 'measured')
Test-WriterCopy 'Save-CycleFile on cycle.json' 'cycle.json' $cy0 { Save-CycleFile $cycleFile $objC "api-cycle-board-touch" } 'api-cycle-board-touch'
Set-Clock '2026-11-11T08:00:02Z'
$ca0 = B (New-CalibText @(3))
Put $calibFile $ca0
$objK = ConvertFrom-Json (New-CalibText @(3, 5) 0.1)
Test-WriterCopy 'Write-CalibFile' 'nozzle-calibration.json' $ca0 { Write-CalibFile $objK $null $false "api-calibration-save" } 'api-calibration-save'
$wr = $script:wres
Check ($wr -ceq "" -and (Count-Journal 'calibration.saved') -eq 1) "(4) and it wrote (the answer is empty) and journalled calibration.saved once"
Set-Clock '2026-11-11T08:00:03Z'
$j0 = B (New-JobText 'one' 1)
[void][System.IO.Directory]::CreateDirectory($jobsDir)
Put $jobFile $j0
Test-WriterCopy 'Save-JobWorking (an autosave)' 'job.json' $j0 { Save-JobWorking (B (New-JobText 'one' 2)) "" $false $false "api-job-save-auto" } 'api-job-save-auto'
$wr = $script:wres
Check ($wr.ok) "(4) and the save was accepted"
Set-Clock '2026-11-11T08:00:04Z'
$j1 = B (New-JobText 'one' 2)
Test-WriterCopy 'Save-JobWorking (an explicit save, forced)' 'job.json' $j1 { Save-JobWorking (B (New-JobText 'one' 3)) "" $true $true "api-job-save" } 'api-job-save'
$wr = $script:wres
Check ($wr.ok) "(4) and the forced save was accepted"
# a save of the same bytes writes nothing and copies nothing
$before = (Rows 'job.json').Count
$same = Save-JobWorking (B (New-JobText 'one' 3)) "" $false $false "api-job-save"
Check ($same.ok -and (Rows 'job.json').Count -eq $before) "(4) a save of the bytes the file already holds is not a write, so it makes no copy"
# the first write of a file makes no copy and does not fail
$d = New-Case
Set-Clock '2026-11-11T09:00:00Z'
$first = Save-JobWorking (B (New-JobText 'first' 1)) "" $false $false "api-job-save"
Check ($first.ok -and (Rows 'job.json').Count -eq 0 -and [System.IO.File]::Exists($jobFile)) "(4) the very first write of a file has nothing to copy and is not refused"
# named jobs
Set-Clock '2026-11-11T09:00:01Z'
$s1 = Save-JobNamed 'board1' (B (New-JobText 'board1' 1)) $false
Check ($s1.ok -and (Rows 'jobs/board1').Count -eq 0) "(4) a named job saved for the first time has no earlier content to copy"
Set-Clock '2026-11-11T09:00:02Z'
$nj0 = Get-Bytes (Join-Path $jobsDir 'board1.json')
Test-WriterCopy 'Save-JobNamed (saved over)' 'jobs/board1' $nj0 { Save-JobNamed 'board1' (B (New-JobText 'board1' 4)) $true } '*'
$wr = $script:wres
Check ($wr.ok) "(4) and the save over it was accepted"
Set-Clock '2026-11-11T09:00:03Z'
$nj1 = Get-Bytes (Join-Path $jobsDir 'board1.json')
Test-WriterCopy 'Remove-JobNamed (a delete)' 'jobs/board1' $nj1 { Remove-JobNamed 'board1' } 'deleted' $false
$wr = $script:wres
Check ($wr.ok -and -not [System.IO.File]::Exists((Join-Path $jobsDir 'board1.json'))) "(4) and the delete went through: the job is gone from jobs/ and its content is in the history"
Check (@((Get-HistoryFilesView).files | Where-Object { $_.key -ceq 'jobs/board1' -and $_.versions -eq 2 -and $_.current.exists -eq $false }).Count -eq 1) "(4) a deleted job is listed in the history's files with its versions and no file"
# open
Set-Clock '2026-11-11T09:00:04Z'
[void](Save-JobNamed 'board2' (B (New-JobText 'board2' 5)) $false)
Put $jobFile (B (New-JobText 'scratch' 9))
$wk0 = Get-Bytes $jobFile
Test-WriterCopy 'Open-JobNamed (it replaces the working slot)' 'job.json' $wk0 { Open-JobNamed 'board2' } '*'
$wr = $script:wres
Check ($wr.ok -and (Same-Bytes (Get-Bytes $jobFile) (Get-Bytes (Join-Path $jobsDir 'board2.json')))) "(4) and the working slot is now the named job"
# the real route functions
$d = New-Case
Set-Clock '2026-11-11T10:00:00Z'
Put $feedersFile (B (New-FeedersText @{ 3 = @(1.5, 2.5) }))
$f0 = Get-Bytes $feedersFile
$script:journalRoute = '/api/cycle/feeder-set'
Test-WriterCopy 'Invoke-FeederSet (a real route function)' 'feeders.json' $f0 { Invoke-FeederSet "3" @{ angle = "10" } } 'api-cycle-feeder-set'
$rr = $script:wres
Check ($rr.ok -eq $true) "(4) and the route function succeeded"
Set-Clock '2026-11-11T10:00:01Z'
Put $cycleFile (B (New-CycleText 0))
$c0 = Get-Bytes $cycleFile
$script:journalRoute = '/api/cycle/z-timing'
Test-WriterCopy 'Invoke-ZTimingSet (a real route function)' 'cycle.json' $c0 { Invoke-ZTimingSet "410" "120" } 'api-cycle-z-timing'
$rr = $script:wres
Check ($rr.ok -eq $true -and $zTimingCfg.base_ms -eq 410.0) "(4) and the route function succeeded, and the in-memory Z timing follows"
Set-Clock '2026-11-11T10:00:02Z'
$c1 = Get-Bytes $cycleFile
$script:journalRoute = '/api/cycle/package'
Test-WriterCopy 'Invoke-PackageSet (a real route function)' 'cycle.json' $c1 { Invoke-PackageSet "0402" "0.41" } 'api-cycle-package'
$rr = $script:wres
Check ($rr.ok -eq $true) "(4) and the package route function succeeded"
Set-Clock '2026-11-11T10:00:03Z'
$script:journalRoute = ""
$c2 = Get-Bytes $cycleFile
Test-WriterCopy 'Set-RunFirstDone (the first-run flag, cycle.ps1)' 'cycle.json' $c2 { Set-RunFirstDone 'air' } 'run-first-done'
$rr = $script:wres
Check ($rr -eq $true -and (Get-CycleFileState).data.first_run_done.air -eq $true) "(4) and the flag is set"

# =============================== (5) a copy that fails REFUSES the write ===============================
# Two ways a copy fails: the folder cannot be made (data-history is a FILE), and the copy cannot be written (the swap of the copy throws, the way a full disk does).
function Open-Failure([string]$how) {
    if ($how -eq 'folder') {
        $hd = Join-Path $script:cd 'data-history'
        if (Test-Path -LiteralPath $hd) { Remove-Item -LiteralPath $hd -Recurse -Force }
        PutText $hd 'this is a file, not a folder'
    } else {
        $script:historyBeforeSwap = { param($t, $f) if ([string]$f -like '*data-history*') { throw [System.IO.IOException]::new("disk full (test)") } }
    }
}
function Close-Failure([string]$how) {
    if ($how -eq 'folder') { Remove-Item -LiteralPath (Join-Path $script:cd 'data-history') -Force }
    else { $script:historyBeforeSwap = $null }
}
function Snapshot-Tree([string]$root, [bool]$withHistory = $false) {
    $out = New-Object System.Collections.ArrayList
    foreach ($f in @(Get-ChildItem -LiteralPath $root -Force -Recurse -File | Where-Object { $withHistory -or $_.FullName -notlike '*data-history*' } | Sort-Object FullName)) { [void]$out.Add(($f.FullName.Substring($root.Length) + "=" + (Sha ([System.IO.File]::ReadAllBytes($f.FullName))))) }
    return ($out -join "`n")
}
foreach ($how in @('folder', 'swap')) {
    $d = New-Case
    Set-Clock '2026-11-11T11:00:00Z'
    Put $feedersFile (B (New-FeedersText @{ 3 = @(1.5, 2.5) }))
    Put $cycleFile (B (New-CycleText 1))
    Put $calibFile (B (New-CalibText @(3)))
    [void][System.IO.Directory]::CreateDirectory($jobsDir)
    Put $jobFile (B (New-JobText 'w' 1))
    [void](Save-JobNamed 'named' (B (New-JobText 'named' 1)) $false)
    Put $jobFile (B (New-JobText 'w' 2))
    $tree0 = Snapshot-Tree $d
    $rowCounts0 = (Rows 'feeders.json').Count.ToString() + '/' + (Rows 'job.json').Count + '/' + (Rows 'jobs/named').Count + '/' + (Rows 'cycle.json').Count
    Open-Failure $how
    # feeders.json and cycle.json, by the save and by two real route functions
    $w1 = Save-CycleFile $feedersFile (ConvertFrom-Json (New-FeedersText @{ 3 = @(9.5, 9.5) })) "t"
    Check (($w1 -is [string]) -and $w1.StartsWith('History copy failed:') -and $w1.Contains('nothing was written')) ("(5) [" + $how + "] Save-CycleFile refuses when the copy cannot be made, and says so: " + $w1)
    $w2 = Save-CycleFile $cycleFile (ConvertFrom-Json (New-CycleText 2)) "t"
    Check (($w2 -is [string]) -and $w2.StartsWith('History copy failed:')) ("(5) [" + $how + "] and so does a write of cycle.json")
    $rr = Invoke-FeederSet "3" @{ angle = "10" }
    Check ($rr.ok -eq $false -and $rr.code -ceq 'feeders_write' -and $rr.text.Contains('History copy failed:')) ("(5) [" + $how + "] a feeder route answers feeders_write with the history text inside")
    $rr = Invoke-ZTimingSet "410" "120"
    Check ($rr.ok -eq $false -and $rr.code -ceq 'cycle_write' -and $rr.text.Contains('History copy failed:') -and $zTimingCfg.base_ms -eq 300.0) ("(5) [" + $how + "] a cycle route answers cycle_write, and the in-memory Z timing is not moved")
    $w3 = Write-CalibFile (ConvertFrom-Json (New-CalibText @(3, 5))) $null $false "t"
    Check (($w3 -is [string]) -and $w3.StartsWith('History copy failed:')) ("(5) [" + $how + "] the calibration write refuses, and returns the history text")
    $w4 = Save-JobWorking (B (New-JobText 'w' 3)) "" $false $false "t"
    Check ($w4.ok -eq $false -and $w4.code -ceq 'history_copy_failed' -and $w4.why.StartsWith('History copy failed:')) ("(5) [" + $how + "] the working job refuses with history_copy_failed")
    $w5 = Save-JobNamed 'named' (B (New-JobText 'named' 9)) $true
    Check ($w5.ok -eq $false -and $w5.code -ceq 'history_copy_failed') ("(5) [" + $how + "] a named job saved over refuses with history_copy_failed")
    $w6 = Remove-JobNamed 'named'
    Check ($w6.ok -eq $false -and $w6.code -ceq 'history_copy_failed' -and [System.IO.File]::Exists((Join-Path $jobsDir 'named.json'))) ("(5) [" + $how + "] a delete refuses, and the job is still there")
    [void](Set-JobLast 'named' 'save')
    $w7 = Open-JobNamed 'named'
    Check ($w7.ok -eq $false -and $w7.code -ceq 'history_copy_failed') ("(5) [" + $how + "] an open that would replace the working slot refuses")
    $tree1 = Snapshot-Tree $d
    $diff = @(($tree0 -split "`n") | Where-Object { ($tree1 -split "`n") -cnotcontains $_ })
    $diff = @($diff | Where-Object { $_ -notlike '*jobs/.last.json*' -and $_ -notlike '*jobs/.kept*' })
    Check ($diff.Count -eq 0) ("(5) [" + $how + "] every file, its .bak included, is byte for byte what it was" + $(if ($diff.Count) { " - CHANGED: " + ($diff -join " | ") } else { "" }))
    Check ((Count-Tmp $d) -eq 0) ("(5) [" + $how + "] no temporary file is left anywhere")
    $rowCounts1 = (Rows 'feeders.json').Count.ToString() + '/' + (Rows 'job.json').Count + '/' + (Rows 'jobs/named').Count + '/' + (Rows 'cycle.json').Count
    Check ($how -eq 'folder' -or $rowCounts1 -ceq $rowCounts0) ("(5) [" + $how + "] and no half copy is left in the history (copies of feeders/job/named/cycle " + $rowCounts0 + " -> " + $rowCounts1 + ")")
    Check ((Count-Journal 'calibration.saved') -eq 0) ("(5) [" + $how + "] nothing was journalled as written")
    # a refused write does not stick: with the cause gone the same write goes through
    Close-Failure $how
    $w1 = Save-CycleFile $feedersFile (ConvertFrom-Json (New-FeedersText @{ 3 = @(9.5, 9.5) })) "t"
    Check ($w1 -ceq "" -and (Rows 'feeders.json').Count -eq 1) ("(5) [" + $how + "] once the cause is gone the same write is made, with its copy")
}
# the restore, with the copy failing at the swap
$d = New-Case
Set-Clock '2026-11-11T12:00:00Z'
Put $feedersFile (B (New-FeedersText @{ 1 = @(1.5, 2.5) }))
Set-Clock '2026-11-11T12:00:01Z'
[void](Save-CycleFile $feedersFile (ConvertFrom-Json (New-FeedersText @{ 1 = @(7.5, 8.5) })) 't')
$v1 = (Rows 'feeders.json')[0]
$cur0 = Get-Bytes $feedersFile
Open-Failure 'swap'
$rs = Invoke-HistoryRestore 'feeders.json' $v1.id (ShaOf $feedersFile)
Close-Failure 'swap'
Check ($rs.ok -eq $false -and $rs.code -ceq 'history_copy_failed' -and $rs.why.StartsWith('History copy failed:') -and (Same-Bytes (Get-Bytes $feedersFile) $cur0) -and (Count-Journal 'config.changed') -eq 0) "(5) a restore whose snapshot of the current file cannot be made refuses with history_copy_failed, writes nothing and journals nothing"

# =============================== (6) list and difference ===============================
# The changes at a path. Always call it as @(Find-Ch ...): one change comes back as itself, not as a list of one.
function Find-Ch($dv, [string]$path) { return @($dv.changes | Where-Object { $_.path -ceq $path }) }
function Seed-History([string]$key, [byte[]]$content) {
    # What a writer does: the file as it is goes into the history; the content is then the file's.
    $t = Resolve-HistoryTarget $key
    [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName([string]$t.live))
    if ([System.IO.File]::Exists([string]$t.live)) { [void](Add-HistoryCopy ([string]$t.live) 'seed') }
    Put ([string]$t.live) $content
}
$nf = (New-FeederRecord).Count
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
$FdA = B (New-FeedersText @{ 1 = @(100.5, 50.25); 2 = @(101.5, 51.25, 12.0); 3 = @(102.5, 52.25) } @(4))
$FdB = B (New-FeedersText @{ 1 = @(105.5, 50.25); 2 = @(101.5, 51.25, 12.0); 3 = @(102.5, 52.25); 4 = @(103.5, 53.25); 5 = @(104.5, 54.25) })
$FdC = B (New-FeedersText @{ 1 = @(106.5, 50.25); 2 = @(101.5, 51.25, 13.5); 4 = @(103.5, 53.25) })
Seed-History 'feeders.json' $FdA
Set-Clock '2026-11-11T08:01:00Z'
Seed-History 'feeders.json' $FdB
Set-Clock '2026-11-11T08:02:00Z'
Seed-History 'feeders.json' $FdC
$lv = Get-HistoryListView 'feeders.json'
Check ($lv.ok -and $lv.kind -ceq 'history_list' -and $lv.file -ceq 'feeders.json' -and $lv.file_kind -ceq 'feeders' -and $lv.count -eq 2 -and $lv.truncated -eq $false -and @($lv.versions).Count -eq 2) "(6) list: the versions of feeders.json, newest first, and how many there are"
$va = $lv.versions[0]; $vb = $lv.versions[1]
Check ($va.reason -ceq 'seed' -and $va.at -like '2026-11-11T08:02:00*Z' -and $va.bytes -eq $FdB.Length -and $va.sha256 -ceq (Sha $FdB) -and $va.readable -eq $true -and $va.same_as_current -eq $false) "(6) list: a version has its reason, its UTC time, its size, its SHA-256, and whether it is the file as it is now"
Check ($va.summary.feeders -eq 5 -and $va.summary.taught -eq 5 -and $va.summary.depth_set -eq 1 -and $vb.summary.feeders -eq 4 -and $vb.summary.taught -eq 3 -and $vb.summary.depth_set -eq 1) "(6) list: the counts of feeders.json versions: feeders in the file, feeders taught (an X and a Y), pick depths set (5/5/1 and 4/3/1)"
Check ($lv.current.exists -eq $true -and $lv.current.readable -eq $true -and $lv.current.bytes -eq $FdC.Length -and $lv.current.sha256 -ceq (Sha $FdC) -and $lv.current.summary.feeders -eq 3 -and $lv.current.summary.taught -eq 3) "(6) list: the file as it is now is listed with its size, SHA-256 and counts (3 feeders, 3 taught)"
$vid0 = $vb.id
$dv = Get-HistoryDiffView 'feeders.json' $vid0
$c1 = @(Find-Ch $dv 'feeders.1.x_mm'); $c2 = @(Find-Ch $dv 'feeders.2.pick_depth_mm'); $c3 = @(Find-Ch $dv 'feeders.3.x_mm'); $c4 = @(Find-Ch $dv 'feeders.4.x_mm')
Check ($dv.ok -and $dv.kind -ceq 'history_diff' -and $dv.compared -eq $true -and $dv.identical -eq $false -and $dv.can_restore -eq $true -and $dv.restore_problem -ceq '' -and $dv.expect -ceq (Sha $FdC) -and $dv.version.id -ceq $vid0) "(6) diff: compared, not identical, may be restored, and expect is the SHA-256 of the file as shown (the revision a restore must be given back)"
Check ($c1.Count -eq 1 -and $c1[0].kind -ceq 'changed' -and [double]$c1[0].current -eq 106.5 -and [double]$c1[0].version -eq 100.5 -and $c1[0].group -ceq 'feeders' -and $c1[0].id -ceq '1' -and $c1[0].field -ceq 'x_mm') "(6) diff: a feeder moved is a change with the number NOW (106.5) and the number IN THE VERSION (100.5), named by feeder and field"
Check ($c2.Count -eq 1 -and [double]$c2[0].current -eq 13.5 -and [double]$c2[0].version -eq 12.0) "(6) diff: a pick depth changed shows both numbers"
Check ($c3.Count -eq 1 -and $c3[0].kind -ceq 'added' -and $null -eq $c3[0].current -and [double]$c3[0].version -eq 102.5) "(6) diff: a feeder the version has and the file has not is ADDED by a restore (no number now, 102.5 in the version)"
Check ($c4.Count -eq 1 -and $c4[0].kind -ceq 'changed' -and [double]$c4[0].current -eq 103.5 -and $null -eq $c4[0].version) "(6) diff: a feeder taught now that the version did not have taught is shown with no number in the version"
Check ($dv.total_changes -eq (1 + 1 + $nf + 6) -and @($dv.changes).Count -eq $dv.total_changes -and $dv.truncated -eq $false) ("(6) diff: the changes are exactly the 2 fields that moved, the " + $nf + " fields of the feeder that is added and the 6 taught fields of feeder 4 (" + $dv.total_changes + ")")
$wk = @($dv.warnings)
Check ($wk.Count -eq 2 -and $wk[0].kind -ceq 'taught_moved' -and $wk[0].feeder -eq 1 -and $wk[1].kind -ceq 'taught_lost' -and $wk[1].feeder -eq 4) "(6) diff: a restore would MOVE the taught position of feeder 1 and LOSE the taught position of feeder 4: both are named as warnings"
$dv2 = Get-HistoryDiffView 'feeders.json' $va.id
Check ($dv2.total_changes -eq (2 + 2 * $nf) -and @($dv2.warnings).Count -eq 1 -and $dv2.warnings[0].kind -ceq 'taught_moved' -and @(Find-Ch $dv2 'feeders.5.x_mm').Count -eq 1) "(6) diff: the newer version adds feeders 3 and 5 (no warning: nothing taught is lost) and moves feeder 1 back (one warning)"
# the version that IS the file
Put $feedersFile (Get-Bytes (Find-HistoryRow (Resolve-HistoryTarget 'feeders.json') $va.id).path)
$dvI = Get-HistoryDiffView 'feeders.json' $va.id
$lvI = Get-HistoryListView 'feeders.json'
Check ($dvI.identical -eq $true -and $dvI.compared -eq $false -and @($dvI.changes).Count -eq 0 -and $dvI.can_restore -eq $true -and $lvI.versions[0].same_as_current -eq $true -and $lvI.versions[1].same_as_current -eq $false) "(6) diff: a version equal to the file is identical, with no changes; the list marks it as the file now"
# a corrupt file now
PutText $feedersFile '{ not json'
$dvC = Get-HistoryDiffView 'feeders.json' $vid0
$lvC = Get-HistoryListView 'feeders.json'
Check ($dvC.ok -and $dvC.current.exists -eq $true -and $dvC.current.readable -eq $false -and [string]$dvC.current.why -ne '' -and $dvC.compared -eq $false -and $dvC.can_restore -eq $true -and $dvC.expect -ceq (Sha (B '{ not json')) -and $lvC.current.readable -eq $false -and $lvC.current.summary.readable -eq $false) "(6) diff: a file that is corrupt now is said so, no comparison is made, and a restore of a good version is still offered (the case a restore is for)"
Remove-Item -LiteralPath $feedersFile -Force
$dvM = Get-HistoryDiffView 'feeders.json' $vid0
$allAdded = (@($dvM.changes | Where-Object { $_.kind -cne 'added' -or $null -ne $_.current }).Count -eq 0)
Check ($dvM.ok -and $dvM.current.exists -eq $false -and $dvM.expect -ceq 'none' -and $dvM.compared -eq $true -and $dvM.total_changes -gt 0 -and $allAdded -and @($dvM.warnings).Count -eq 0) "(6) diff: with no file now, expect is «none» and everything in the version is ADDED"
Put $feedersFile $FdC
# a version that makes no change of its own for an empty container, and a long list of changes
$hdirF = Hdir 'feeders.json'
$emptyId = '20261111T080300000Z-empty'
PutText (Join-Path $hdirF ($emptyId + '.json')) '{"version":1,"feeders":{}}'
$dvE = Get-HistoryDiffView 'feeders.json' $emptyId
Check ($dvE.ok -and @(Find-Ch $dvE 'feeders').Count -eq 0 -and $dvE.total_changes -eq 3 * $nf -and $dvE.can_restore -eq $true) "(6) diff: an empty feeders list in the version is not a change of its own beside the 3 feeders it takes away (3 x fields)"
$many = @{}; for ($n = 1; $n -le 30; $n++) { $many[$n] = @((10.5 + $n), 20.5) }
Put $feedersFile (B (New-FeedersText $many))
$dvT = Get-HistoryDiffView 'feeders.json' $emptyId
Check ($dvT.total_changes -eq 30 * $nf -and @($dvT.changes).Count -eq 400 -and $dvT.truncated -eq $true) ("(6) diff: more than 400 changes are listed 400, counted all (" + $dvT.total_changes + ") and marked truncated")
# the empty-container rule asks «is there anything below this path?» of a set built once per document (it used to scan every path for every empty container: 3000 empty lists against
# 3000 values took 1.7 s on the thread STOP waits behind)
$lpDict = [ordered]@{}
foreach ($pp in @('a.b', 'a[1]', 'ab.c', 'x', 'm[R1.1].v', 'q.', '[0].z')) { $lpDict[$pp] = $true }
$lpSet = Get-HistoryLeafPrefixes $lpDict
Check (($lpSet -is [System.Collections.Generic.HashSet[string]]) -and (Test-HistoryHasChildLeaf $lpSet 'a') -and (Test-HistoryHasChildLeaf $lpSet 'ab') -and (Test-HistoryHasChildLeaf $lpSet 'm') -and (Test-HistoryHasChildLeaf $lpSet 'm[R1.1]') -and (Test-HistoryHasChildLeaf $lpSet 'q') -and (Test-HistoryHasChildLeaf $lpSet '[0]') -and (Test-HistoryHasChildLeaf $lpSet '')) "(6) leaf prefixes: a path with a leaf below it (a dot or a bracket after it, a key with a dot in a bracket, a trailing dot, a list at the root, the root itself) is found"
Check ((-not (Test-HistoryHasChildLeaf $lpSet 'x')) -and (-not (Test-HistoryHasChildLeaf $lpSet 'a.b')) -and (-not (Test-HistoryHasChildLeaf $lpSet 'abc')) -and (-not (Test-HistoryHasChildLeaf $lpSet 'a.')) -and (-not (Test-HistoryHasChildLeaf $lpSet 'm[R1.1].v'))) "(6) leaf prefixes: a leaf itself, a path that only starts with another's name, and a longer path than any leaf have nothing below them"
$lpEmpty = Get-HistoryLeafPrefixes ([ordered]@{})
$lpScalar = Get-HistoryLeafPrefixes ([ordered]@{ '' = $true })
Check ($lpEmpty.Count -eq 0 -and $lpScalar.Count -eq 0 -and -not (Test-HistoryHasChildLeaf $lpEmpty '') -and -not (Test-HistoryHasChildLeaf $lpScalar '')) "(6) leaf prefixes: an empty document, and a document that is one value, have no root with leaves below it"
$chText = Get-FnText 'Get-HistoryChanges'
Check ($chText.Contains('Get-HistoryLeafPrefixes $b') -and $chText.Contains('Get-HistoryLeafPrefixes $a') -and $chText.Contains('$null -eq $prefA') -and $chText.Contains('$null -eq $prefB') -and ($chText -notmatch 'Test-HistoryHasChildLeaf\s+\$\(')) "(6) the source: Get-HistoryChanges builds each document's prefix set once and only when an empty container needs it (not a scan of every path per empty container)"
$manyE = New-Object System.Collections.ArrayList; $manyN = New-Object System.Collections.ArrayList
for ($i = 1; $i -le 3000; $i++) { [void]$manyE.Add('{"ref":"R' + $i + '","tags":[]}'); [void]$manyN.Add('{"ref":"R' + $i + '"}') }
$chBig = Get-HistoryChanges (('{"components":[' + ($manyE -join ',') + ']}') | ConvertFrom-Json) (('{"components":[' + ($manyN -join ',') + ']}') | ConvertFrom-Json) 400 6000
Check ($chBig.capped -eq $false -and $chBig.total -eq 3000 -and @($chBig.changes).Count -eq 400 -and $chBig.truncated -eq $true -and $chBig.changes[0].kind -ceq 'removed') "(6) diff: 3000 empty lists the version does not have are 3000 removals (6000 values, at the cap and not over it), and the list says it is cut at 400"
$chBack = Get-HistoryChanges (('{"components":[' + ($manyN -join ',') + ']}') | ConvertFrom-Json) (('{"components":[' + ($manyE -join ',') + ']}') | ConvertFrom-Json) 400 6000
Check ($chBack.total -eq 3000 -and $chBack.changes[0].kind -ceq 'added') "(6) diff: the same 3000 empty lists the file does not have are 3000 additions"
$chKids = Get-HistoryChanges (('{"a":[],"b":{}}') | ConvertFrom-Json) (('{"a":[{"x":1}],"b":{"y":2}}') | ConvertFrom-Json) 400 6000
Check ($chKids.total -eq 2 -and @($chKids.changes | Where-Object { $_.path -ceq 'a' -or $_.path -ceq 'b' }).Count -eq 0) "(6) diff: an empty list or object that the other side has CONTENT in is not a change of its own, only the content is"
Put $feedersFile $FdC
$lvu = Get-HistoryListView 'machine-state.json'
$dvu = Get-HistoryDiffView 'feeders.json' 'nope'
$dvu2 = Get-HistoryDiffView 'nope.json' $vid0
Check ($lvu.ok -eq $false -and $lvu.code -ceq 'history_file_unknown' -and $dvu.ok -eq $false -and $dvu.code -ceq 'history_version_not_found' -and $dvu2.ok -eq $false -and $dvu2.code -ceq 'history_file_unknown') "(6) list and diff refuse an unknown file or version with their codes"
# a version that is corrupt in the history
$badId = '20261111T080400000Z-corrupt'
Put (Join-Path $hdirF ($badId + '.json')) ([byte[]](0x7B, 0x80, 0x7D))
$lvB = Get-HistoryListView 'feeders.json'
$vbad = @($lvB.versions | Where-Object { $_.id -ceq $badId })[0]
$dvB = Get-HistoryDiffView 'feeders.json' $badId
Check ($vbad.readable -eq $false -and $vbad.summary.readable -eq $false -and $dvB.ok -and $dvB.can_restore -eq $false -and [string]$dvB.restore_problem -ne '' -and $dvB.compared -eq $false) "(6) a version that is not readable is listed as such, and its diff says it cannot be restored and why"
$beforeTree = Snapshot-Tree $d $true
[void](Get-HistoryFilesView); [void](Get-HistoryListView 'feeders.json'); [void](Get-HistoryDiffView 'feeders.json' $vid0); [void](Get-HistoryExportView)
Check ((Snapshot-Tree $d $true) -ceq $beforeTree) "(6) the files, list, diff and export reads write nothing (every file under the folder, the history included, is byte for byte what it was)"

# calibration
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
$CaA = B (New-CalibText @())
$CaB = B (New-CalibText @(3) 0.5)
$CaC = B (New-CalibText @(3, 5) 0.5)
Seed-History 'nozzle-calibration.json' $CaA
Set-Clock '2026-11-11T08:01:00Z'
Seed-History 'nozzle-calibration.json' $CaB
Set-Clock '2026-11-11T08:02:00Z'
Seed-History 'nozzle-calibration.json' $CaC
$lc = Get-HistoryListView 'nozzle-calibration.json'
$sm0 = $lc.versions[1].summary; $sm1 = $lc.versions[0].summary; $smn = $lc.current.summary
Check ($sm0.nozzles -eq 8 -and $sm0.measured -eq 0 -and $sm0.reference -eq 1 -and $sm0.factory -eq 7 -and $sm0.other -eq 0 -and $sm1.measured -eq 1 -and $sm1.reference -eq 1 -and $sm1.factory -eq 6 -and $smn.measured -eq 2 -and $smn.reference -eq 1 -and $smn.factory -eq 5 -and $smn.other -eq 0 -and $smn.frame -ceq 'nozzle_1' -and $smn.top_link -eq $true) "(6) list: the calibration versions are counted as nozzles MEASURED (calibrated), the X/Y REFERENCE (nozzle 1, 0/0 by definition: never «factory»), FACTORY (exactly the seed) and other: 0+1/7, 1+1/6, and 2+1/5 now, in the nozzle_1 frame"
$dc = Get-HistoryDiffView 'nozzle-calibration.json' $lc.versions[1].id
$cc = @(Find-Ch $dc 'nozzles.3.offset_x_mm')
$ccf = @(Find-Ch $dc 'nozzles.3.calibrated')
Check ($dc.ok -and $cc.Count -eq 1 -and [double]$cc[0].current -eq 44.7 -and [double]$cc[0].version -eq 44.2 -and $ccf[0].current -eq $true -and $ccf[0].version -eq $false -and $cc[0].group -ceq 'nozzles' -and $cc[0].id -ceq '3') "(6) diff: a measured nozzle offset shows the number now (44.7) and the factory number in the version (44.2), and its calibrated flag"
$w = @($dc.warnings)
Check ($w.Count -eq 2 -and $w[0].kind -ceq 'measured_lost' -and $w[0].nozzle -eq 3 -and $w[0].becomes -ceq 'factory' -and $w[1].nozzle -eq 5 -and $w[1].becomes -ceq 'factory') "(6) diff: a restore of the all-factory version would take the MEASUREMENT of nozzles 3 and 5 away and put the FACTORY figure back: both are named"
$dc1 = Get-HistoryDiffView 'nozzle-calibration.json' $lc.versions[0].id
Check (@($dc1.warnings).Count -eq 1 -and $dc1.warnings[0].nozzle -eq 5 -and @($dc1.changes | Where-Object { $_.id -ceq '3' }).Count -eq 0 -and @(Find-Ch $dc1 'nozzles.5.calibrated').Count -eq 1) "(6) diff: against the version that measured only nozzle 3, only nozzle 5 differs, and only nozzle 5 is warned about"
# a nozzle that is neither measured nor the seed
$hand = (New-CalibText @() ) | ConvertFrom-Json
$hand.nozzles.'2'.offset_source = 'hand edit'
$sh = Get-HistorySummary 'calibration' $hand
Check ($sh.measured -eq 0 -and $sh.reference -eq 1 -and $sh.factory -eq 6 -and $sh.other -eq 1) "(6) a nozzle whose offset came from somewhere else is counted as other, not as factory (nozzle 1, the X/Y reference, is counted as the reference, never as factory)"
$hand.nozzles.'3'.calibrated = $true; $hand.nozzles.'3'.offset_source = 'applied'
$wFac = @(Get-HistoryWarnings 'calibration' $hand (ConvertFrom-Json (New-CalibText @())))
Check ($wFac.Count -eq 2 -and $wFac[0].kind -ceq 'offset_replaced' -and $wFac[0].nozzle -eq 2 -and $wFac[0].becomes -ceq 'factory' -and $wFac[1].kind -ceq 'measured_lost' -and $wFac[1].nozzle -eq 3 -and $wFac[1].becomes -ceq 'factory' -and $wFac[1].xy_reference -eq $false) "(6) a measured nozzle whose version has the factory seed becomes «factory» (measured_lost), and an operator-set offset (a source that is not the factory file's) that the version puts back to the seed is offset_replaced, named as well"
$noN3 = ConvertFrom-Json (New-CalibText @()); $noN3.nozzles.PSObject.Properties.Remove('3')
$oth = ConvertFrom-Json (New-CalibText @()); $oth.nozzles.'3'.offset_source = 'hand edit'
$bec = @((Get-HistoryWarnings 'calibration' $hand $noN3) | Where-Object { $_.kind -ceq 'measured_lost' } | ForEach-Object { $_.becomes }) + @((Get-HistoryWarnings 'calibration' $hand $oth) | Where-Object { $_.kind -ceq 'measured_lost' } | ForEach-Object { $_.becomes })
Check ((($bec -join ',') -ceq 'missing,other')) "(6) ... one whose version lacks the nozzle becomes «missing», one whose version has another source becomes «other»"

# cycle
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
$CyA = B (New-CycleText 0 300.0 'assumed')
$CyB = B (New-CycleText 2 450.0 'measured')
$CyC = B (New-CycleText 3 450.0 'measured')
Seed-History 'cycle.json' $CyA
Set-Clock '2026-11-11T08:01:00Z'
Seed-History 'cycle.json' $CyB
Set-Clock '2026-11-11T08:02:00Z'
Seed-History 'cycle.json' $CyC
$ly = Get-HistoryListView 'cycle.json'
Check ($ly.versions[1].summary.board_points -eq 0 -and $ly.versions[1].summary.z_timing_source -ceq 'assumed' -and $ly.versions[0].summary.board_points -eq 2 -and $ly.current.summary.board_points -eq 3 -and $ly.current.summary.z_timing_source -ceq 'measured' -and $ly.current.summary.reject_taught -eq $false) "(6) list: the cycle.json versions are counted as board touch points (0, 2, 3 now) and the Z timing's source (assumed, measured)"
$dy = Get-HistoryDiffView 'cycle.json' $ly.versions[1].id
Check ($dy.ok -and @(Find-Ch $dy 'z_timing.base_ms').Count -eq 1 -and [double]@(Find-Ch $dy 'z_timing.base_ms')[0].current -eq 450.0 -and [double]@(Find-Ch $dy 'z_timing.base_ms')[0].version -eq 300.0 -and @(Find-Ch $dy 'z_timing.source')[0].version -ceq 'assumed' -and @(Find-Ch $dy 'board.points').Count -eq 0 -and @(Find-Ch $dy 'board.points[2].depth_mm').Count -eq 1 -and $dy.total_changes -eq (2 + 3 * 8)) "(6) diff: the Z timing numbers and source change; the 3 touch points (8 fields each) the version does not have are listed by position, and the empty list is not a change of its own"
Check ((@($dy.warnings | ForEach-Object { $_.kind }) -join ',') -ceq 'board_points_lost,z_timing_lost') "(6) diff: the restore of the version with no touch points and an assumed Z timing warns of the 3 touch points and of the measured Z timing it takes away"
$dy1 = Get-HistoryDiffView 'cycle.json' $ly.versions[0].id
Check ($dy1.total_changes -eq 8 -and @(Find-Ch $dy1 'board.points[2].x_mm').Count -eq 1 -and @($dy1.warnings).Count -eq 1 -and $dy1.warnings[0].kind -ceq 'board_points_lost' -and $dy1.warnings[0].lost -eq 1 -and $dy1.warnings[0].now -eq 3 -and $dy1.warnings[0].version -eq 2) "(6) diff: against the version with two touch points only the third point (8 fields) differs, and the one touch point a restore would drop is named (board_points_lost: 1 of 3)"

# jobs: the working slot and a named job, a Persian name
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
$JbA = B (New-JobText 'a' 1 10.5)
$JbB = B (New-JobText 'a' 2 10.5)
$JbC = B (New-JobText 'a' 3 11.5)
Seed-History ('jobs/' + $fa) $JbA
Set-Clock '2026-11-11T08:01:00Z'
Seed-History ('jobs/' + $fa) $JbB
Set-Clock '2026-11-11T08:02:00Z'
Seed-History ('jobs/' + $fa) $JbC
$lj = Get-HistoryListView ('jobs/' + $fa)
Check ($lj.ok -and $lj.file_kind -ceq 'named_job' -and $lj.count -eq 2 -and $lj.versions[1].summary.parts -eq 1 -and $lj.versions[0].summary.parts -eq 2 -and $lj.current.summary.parts -eq 3 -and $lj.current.summary.origin -eq $true -and $lj.current.summary.fiducials -eq 2 -and $lj.current.summary.name -ceq 'a') "(6) list: a named job (a Persian name) has its own versions, counted as parts, origin taught, fiducials"
$dj = Get-HistoryDiffView ('jobs/' + $fa) $lj.versions[1].id
$bo = @(Find-Ch $dj 'board_origin.x_mm')
Check ($dj.ok -and $bo.Count -eq 1 -and [double]$bo[0].current -eq 11.5 -and [double]$bo[0].version -eq 10.5 -and @($dj.changes | Where-Object { $_.group -ceq 'components' -and $_.id -ceq 'R3' }).Count -eq 3 -and @($dj.changes | Where-Object { $_.group -ceq 'components' -and $_.id -ceq 'R2' }).Count -eq 3) "(6) diff: a job's parts are matched by their ref (R2 and R3 are three fields each that the version lacks) and the taught board origin shows 11.5 now against 10.5"
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
[void][System.IO.Directory]::CreateDirectory($jobsDir)
$big = [string]::new([char]'x', 4400000)
$bigBytes = B ('{"name":"big","components":[],"pad":"' + $big + '"}')
Seed-History 'job.json' $bigBytes
Set-Clock '2026-11-11T08:01:00Z'
Seed-History 'job.json' (B (New-JobText 'small' 40))
$dBig = Get-HistoryDiffView 'job.json' ((Rows 'job.json')[0].id)
Check ($dBig.ok -and $dBig.too_large -eq $true -and $dBig.compared -eq $false -and $dBig.can_restore -eq $true -and @($dBig.changes).Count -eq 0) "(6) diff: a pair of documents over the limits (a 4.4 MB one here) is not compared field by field (too_large), and the version can still be restored"
# the list limit
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
$hj = Hdir 'job.json'
[void][System.IO.Directory]::CreateDirectory($hj)
$b0 = [datetime]::new(2026, 3, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
for ($i = 0; $i -lt 205; $i++) { PutText (Join-Path $hj ((ConvertTo-HistoryStamp $b0.AddMinutes($i)) + '-bulk.json')) ('{"i":' + $i + '}') }
$lb = Get-HistoryListView 'job.json'
Check ($lb.count -eq 205 -and @($lb.versions).Count -eq 200 -and $lb.truncated -eq $true -and $lb.versions[0].stamp -ceq (ConvertTo-HistoryStamp $b0.AddMinutes(204))) "(6) list: at most 200 versions are listed, the newest 200, and the answer says it is cut and how many there are"
# the files
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
Seed-History 'feeders.json' $FdA
Seed-History 'feeders.json' $FdB
Seed-History ('jobs/' + $fa) $JbA
Seed-History ('jobs/' + $fa) $JbB
$fv = Get-HistoryFilesView
$keys = @($fv.files | ForEach-Object { $_.key })
Check ($fv.ok -and $fv.kind -ceq 'history_files' -and ($keys -join '|') -ceq ('feeders.json|cycle.json|nozzle-calibration.json|job.json|jobs/' + $fa) -and $fv.limits.keep_newest -eq 100 -and $fv.dir -ceq 'data-history') "(6) files: the four files, then the named jobs that have a history, each by its key"
$ff = $fv.files[0]; $fj = $fv.files[4]
Check ($ff.versions -eq 1 -and $ff.current.exists -eq $true -and $ff.current.summary.feeders -eq 5 -and $fv.files[1].versions -eq 0 -and $fv.files[1].current.exists -eq $false -and $fj.named -eq $true -and $fj.versions -eq 1 -and $fj.current.exists -eq $true) "(6) files: how many versions each has, whether the file is there, and its counts"

# =============================== (7) restore ===============================
function Test-RestoreFlow([string]$label, [string]$key, [byte[]]$vBytes, [byte[]]$liveBytes, [scriptblock]$loaderProblem, [scriptblock]$extra) {
    $d = New-Case
    Set-Clock '2026-11-11T14:00:00Z'
    $t = Resolve-HistoryTarget $key
    [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName([string]$t.live))
    Put ([string]$t.live) $vBytes
    [void](Add-HistoryCopy ([string]$t.live) 'seed')
    Put ([string]$t.live) $liveBytes
    Set-Clock '2026-11-11T14:05:00Z'
    $v = (Rows $key)[0]
    $script:feedersLoadProblem = "stale-f"; $script:cycleLoadProblem = "stale-c"
    $zTimingCfg.base_ms = 300.0; $zTimingCfg.source = 'assumed'
    $dv = Get-HistoryDiffView $key $v.id
    $rs = Invoke-HistoryRestore $key $v.id $dv.expect
    $rows = Rows $key
    $live = [string]$t.live
    Check ($rs.ok -eq $true -and $rs.written -eq $true -and $rs.code -ceq '' -and $rs.sha256 -ceq (Sha $vBytes) -and $rs.previous_sha256 -ceq (Sha $liveBytes) -and $rs.bytes -eq $vBytes.Length -and $rs.file -ceq $key -and $rs.version -ceq $v.id) ("(7) " + $label + ": the restore succeeds and answers with the revision it wrote, the revision it replaced and the size" + $(if (-not $rs.ok) { " - " + $rs.code + ": " + $rs.why } else { "" }))
    Check ((Same-Bytes (Get-Bytes $live) $vBytes)) ("(7) " + $label + ": the file is the version, byte for byte" + $(if ($vBytes.Length -ge 3 -and $vBytes[0] -eq 0xEF) { " (the byte-order mark too)" } else { "" }))
    Check ($rows.Count -eq 2 -and $rows[0].id -ceq $rs.snapshot -and $rows[0].reason -ceq ('before-restore-' + ([string]$v.stamp).ToLowerInvariant()) -and (Same-Bytes (Get-Bytes $rows[0].path) $liveBytes)) ("(7) " + $label + ": the file it replaced was copied into the history FIRST, as before-restore-<the version's stamp, lower-cased like every reason>")
    Check ((Same-Bytes (Get-Bytes ($live + '.bak')) $liveBytes)) ("(7) " + $label + ": and the file it replaced is also the .bak beside it")
    $cc = @(Get-ConfigChanged)
    Check ($cc.Count -eq 1 -and $cc[0].subj -ceq 'system' -and $cc[0].data.file -ceq $key -and $cc[0].data.version -ceq $v.id -and $cc[0].data.section -ceq 'history' -and $cc[0].data.sha256 -ceq (Sha $vBytes) -and $cc[0].data.previous_sha256 -ceq (Sha $liveBytes) -and $cc[0].data.snapshot -ceq $rs.snapshot -and $cc[0].data.bytes -eq $vBytes.Length -and $cc[0].msg -like ('*' + $v.id + '*')) ("(7) " + $label + ": it is journalled as config.changed (what history_restore) with the file, the version restored, both revisions and the snapshot")
    $lp = & $loaderProblem
    Check ([string]$lp -ceq '') ("(7) " + $label + ": the server loads the restored file with no problem" + $(if ([string]$lp -ne '') { " - " + $lp } else { "" }))
    if ($null -ne $extra) { & $extra }
    Check ((Count-Tmp $d) -eq 0) ("(7) " + $label + ": no temporary file is left")
    $jBefore = $script:jlog.Count
    $again = Invoke-HistoryRestore $key $v.id (ShaOf $live)
    Check ($again.ok -eq $true -and $again.written -eq $false -and (Rows $key).Count -eq 2 -and $script:jlog.Count -eq $jBefore -and (Same-Bytes (Get-Bytes $live) $vBytes)) ("(7) " + $label + ": restoring the version the file already is changes nothing: ok, not written, no copy, no journal entry")
    $undo = Invoke-HistoryRestore $key $rs.snapshot (ShaOf $live)
    $rows2 = Rows $key
    Check ($undo.ok -eq $true -and $undo.written -eq $true -and (Same-Bytes (Get-Bytes $live) $liveBytes) -and $rows2.Count -eq 3 -and (Same-Bytes (Get-Bytes $rows2[0].path) $vBytes)) ("(7) " + $label + ": a restore is undone by restoring its snapshot: the file is what it was before, and the restored one is kept in turn")
}
$fBom = [byte[]]($bomBytes + (B (New-FeedersText @{ 1 = @(1.5, 2.5) })))
Test-RestoreFlow 'feeders.json' 'feeders.json' $fBom (B (New-FeedersText @{ 1 = @(1.5, 2.5); 2 = @(3.5, 4.5) })) { (Get-FeedersFileState).problem } {
    Check ($script:feedersLoadProblem -ceq '' -and $script:cycleLoadProblem -ceq 'stale-c') "(7) feeders.json: the load problem the server showed for it is cleared, and cycle.json's is left alone"
    Check (@((Get-FeedersFileState).data.feeders.Keys).Count -eq 1) "(7) feeders.json: and the server reads one feeder from it now"
}
Test-RestoreFlow 'cycle.json' 'cycle.json' (B (New-CycleText 2 450.0 'measured' 120.0)) (B (New-CycleText 1 300.0 'assumed' 100.0)) { (Get-CycleFileState).problem } {
    Check ($zTimingCfg.base_ms -eq 450.0 -and $zTimingCfg.ms_per_mm -eq 120.0 -and $zTimingCfg.source -ceq 'measured' -and $script:cycleLoadProblem -ceq '' -and $script:feedersLoadProblem -ceq 'stale-f') "(7) cycle.json: the Z timing model the server holds in memory follows the restored file in all three fields (450 ms, 120 ms/mm, measured; it was 300 ms, 100 ms/mm, assumed), and the cycle load problem is cleared"
}
Test-RestoreFlow 'nozzle-calibration.json' 'nozzle-calibration.json' (B (New-CalibText @(3, 5) 0.2)) (B (New-CalibText @(3, 5) 0.5)) { $c = Read-CalibFile; if ($c.problem) { $c.problem } else { Get-CalibBodyProblem $c.data } } {
    Check ((Count-Journal 'calibration.saved') -ge 1 -and $script:feedersLoadProblem -ceq 'stale-f' -and $script:cycleLoadProblem -ceq 'stale-c') "(7) nozzle-calibration.json: the calibration writer's own journal entry stands beside the history one, and nothing else is touched"
}
Test-RestoreFlow 'job.json' 'job.json' (B (New-JobText 'a' 2)) (B (New-JobText 'b' 3)) { $jt = Read-JobText ([System.IO.File]::ReadAllBytes($script:jobFile)); if ($jt.ok) { '' } else { $jt.why } } $null
Test-RestoreFlow ('jobs/' + $fa) ('jobs/' + $fa) (B (New-JobText $fa 2)) (B (New-JobText $fa 4)) { $jt = Read-JobText ([System.IO.File]::ReadAllBytes((Get-JobPath $fa))); if ($jt.ok) { '' } else { $jt.why } } $null

# a named job that was deleted comes back, a feeders file that is gone comes back, a calibration that is gone with a .bak beside it comes back
$d = New-Case
Set-Clock '2026-11-11T15:00:00Z'
[void](Save-JobNamed $fa (B (New-JobText $fa 2)) $false)
[void](Save-JobNamed $fa (B (New-JobText $fa 3)) $true)
Set-Clock '2026-11-11T15:01:00Z'
$delBytes = Get-Bytes (Get-JobPath $fa)
[void](Remove-JobNamed $fa)
$rowsD = Rows ('jobs/' + $fa)
$dvD = Get-HistoryDiffView ('jobs/' + $fa) $rowsD[0].id
$rsD = Invoke-HistoryRestore ('jobs/' + $fa) $rowsD[0].id $dvD.expect
Check ($dvD.expect -ceq 'none' -and $dvD.current.exists -eq $false -and $rsD.ok -eq $true -and $rsD.written -eq $true -and $rsD.snapshot -ceq '' -and (Same-Bytes (Get-Bytes (Get-JobPath $fa)) $delBytes) -and @(Get-JobNames | Where-Object { $_.name -ceq $fa }).Count -eq 1) "(7) a DELETED named job is put back from its history: no file now, so no snapshot, and the job is listed again with its bytes"
Check (@(Get-ConfigChanged).Count -eq 1) "(7) and it is journalled"
$d = New-Case
Set-Clock '2026-11-11T15:00:00Z'
Seed-History 'feeders.json' $FdA
Put $feedersFile $FdB
[void](Add-HistoryCopy $feedersFile 'keep')
Remove-Item -LiteralPath $feedersFile -Force
PutText ($feedersFile + '.bak') '{"old":true}'
$vF = (Rows 'feeders.json')[0]
$rsF = Invoke-HistoryRestore 'feeders.json' $vF.id 'none'
Check ($rsF.ok -eq $true -and $rsF.snapshot -ceq '' -and (Same-Bytes (Get-Bytes $feedersFile) $FdB) -and (Get-FeedersFileState).problem -ceq '') "(7) a feeders.json that is gone (with a .bak beside it, which the loader would not write over) is put back from its history by a restore, which is the point of one"
$d = New-Case
Set-Clock '2026-11-11T15:00:00Z'
Seed-History 'nozzle-calibration.json' (B (New-CalibText @(2) 0.5))
Put $calibFile (B (New-CalibText @(2, 4) 0.5))
[void](Add-HistoryCopy $calibFile 'keep')
Remove-Item -LiteralPath $calibFile -Force
PutText ($calibFile + '.bak') '{"old":true}'
$bakBefore = Get-Bytes ($calibFile + '.bak')
$normal = Write-CalibFile (ConvertFrom-Json (New-CalibText @(2, 4) 0.5))
$vK = (Rows 'nozzle-calibration.json')[0]
$rsK = Invoke-HistoryRestore 'nozzle-calibration.json' $vK.id 'none'
Check ($normal -like 'Calibration file missing*' -and $rsK.ok -eq $true -and [System.IO.File]::Exists($calibFile) -and (Same-Bytes (Get-Bytes $calibFile) (Get-Bytes $vK.path)) -and (Same-Bytes (Get-Bytes ($calibFile + '.bak')) $bakBefore)) "(7) a calibration file that is missing with a .bak beside it: a normal write refuses (it would write over the last good copy), a restore of a saved version puts the file back and leaves the .bak alone"

# a restore does not read back: the file is put back as it was
foreach ($kindCase in @(
        @{ key = 'feeders.json'; v = (B (New-FeedersText @{ 1 = @(1.5, 2.5) })); l = (B (New-FeedersText @{ 1 = @(1.5, 2.5); 2 = @(3.5, 4.5) })) },
        @{ key = 'cycle.json'; v = (B (New-CycleText 1)); l = (B (New-CycleText 2)) },
        @{ key = 'nozzle-calibration.json'; v = (B (New-CalibText @(3, 5) 0.2)); l = (B (New-CalibText @(3, 5) 0.5)) },
        @{ key = 'job.json'; v = (B (New-JobText 'a' 1)); l = (B (New-JobText 'a' 2)) },
        @{ key = ('jobs/' + $fa); v = (B (New-JobText $fa 1)); l = (B (New-JobText $fa 2)) })) {
    $key = [string]$kindCase.key
    foreach ($mode in @('corrupt', 'throw', 'missing-live', 'other-valid', 'loader-no')) {
        $d = New-Case
        Set-Clock '2026-11-11T16:00:00Z'
        $t = Resolve-HistoryTarget $key
        [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName([string]$t.live))
        Put ([string]$t.live) ([byte[]]$kindCase.v)
        [void](Add-HistoryCopy ([string]$t.live) 'seed')
        if ($mode -ne 'missing-live') { Put ([string]$t.live) ([byte[]]$kindCase.l) } else { Remove-Item -LiteralPath ([string]$t.live) -Force }
        $v = (Rows $key)[0]
        $expect = $(if ($mode -eq 'missing-live') { 'none' } else { ShaOf ([string]$t.live) })
        $before = Get-Bytes ([string]$t.live)
        # 'other-valid': after the swap the file holds a DIFFERENT but perfectly readable file (the version and a newline), so only the byte-for-byte check can tell; 'loader-no': the bytes are the
        # version's and the server's own loader says no (a stand-in for a read-back that fails for a reason that is not the bytes), so only the loader read-back can tell.
        $origLive = $null
        if ($mode -eq 'throw') { $script:historyAfterSwap = { param($p) throw "the read-back broke (test)" } }
        elseif ($mode -eq 'other-valid') { $script:historyAfterSwap = { param($p) [System.IO.File]::WriteAllBytes($p, [byte[]]($kindCase.v + [byte[]](0x0A))) } }
        elseif ($mode -eq 'loader-no') { $origLive = ${function:Get-HistoryLiveProblem}; ${function:Get-HistoryLiveProblem} = { param($target) "the loader says no (test)" } }
        else { $script:historyAfterSwap = { param($p) [System.IO.File]::WriteAllBytes($p, [byte[]](0x7B)) } }
        $rs = Invoke-HistoryRestore $key $v.id $expect
        $script:historyAfterSwap = $null
        if ($null -ne $origLive) { ${function:Get-HistoryLiveProblem} = $origLive }
        $after = Get-Bytes ([string]$t.live)
        Check ($rs.ok -eq $false -and $rs.code -ceq 'history_restore_unreadable' -and $rs.why -like '*put back as it was*' -and (Same-Bytes $before $after) -and (Count-Journal 'config.changed') -eq 0 -and (Count-Tmp $d) -eq 0) ("(7) " + $key + " [" + $mode + "]: a file that does not read back as the version is put back as it was (" + $(if ($null -eq $before) { "no file" } else { "the same bytes" }) + "), refused with history_restore_unreadable, not journalled")
    }
}
# a write that fails: the file is as it was
foreach ($key in @('feeders.json', 'cycle.json', 'nozzle-calibration.json', 'job.json', ('jobs/' + $fa))) {
    $d = New-Case
    Set-Clock '2026-11-11T16:00:00Z'
    $verB = $(if ($key -eq 'feeders.json') { B (New-FeedersText @{ 1 = @(1.5, 2.5) }) } elseif ($key -eq 'cycle.json') { B (New-CycleText 1) } elseif ($key -eq 'nozzle-calibration.json') { B (New-CalibText @(3, 5) 0.2) } else { B (New-JobText 'a' 1) })
    $liveB = $(if ($key -eq 'feeders.json') { B (New-FeedersText @{ 1 = @(1.5, 2.5); 2 = @(3.5, 4.5) }) } elseif ($key -eq 'cycle.json') { B (New-CycleText 2) } elseif ($key -eq 'nozzle-calibration.json') { B (New-CalibText @(3, 5) 0.5) } else { B (New-JobText 'a' 2) })
    $t = Resolve-HistoryTarget $key
    [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName([string]$t.live))
    Put ([string]$t.live) $verB
    [void](Add-HistoryCopy ([string]$t.live) 'seed')
    Put ([string]$t.live) $liveB
    $v = (Rows $key)[0]
    $expect = ShaOf ([string]$t.live)
    if ($key -eq 'nozzle-calibration.json') { [void][System.IO.Directory]::CreateDirectory($calibFile + '.restore.tmp') }
    elseif ($key -eq 'job.json') { $script:jobAtomicBeforeSwap = { param($a, $b) throw [System.IO.IOException]::new("the disk refused (test)") } }
    else { $script:historyBeforeSwap = { param($a, $b) if ([string]$b -notlike '*data-history*') { throw [System.IO.IOException]::new("the disk refused (test)") } } }
    $rs = Invoke-HistoryRestore $key $v.id $expect
    $script:historyBeforeSwap = $null; $script:jobAtomicBeforeSwap = $null
    Check ($rs.ok -eq $false -and $rs.code -ceq 'history_restore_write_failed' -and $rs.why -like '*The file is as it was' -and (Same-Bytes (Get-Bytes ([string]$t.live)) $liveB) -and (Count-Journal 'config.changed') -eq 0) ("(7) " + $key + ": a restore whose write fails says so with history_restore_write_failed, and the file is as it was, and nothing is journalled")
}

# =============================== (8) restore refused ===============================
function New-RefusalCase {
    $d = New-Case
    Set-Clock '2026-11-11T17:00:00Z'
    Put $feedersFile (B (New-FeedersText @{ 1 = @(1.5, 2.5) }))
    [void](Add-HistoryCopy $feedersFile 'seed')
    Put $feedersFile (B (New-FeedersText @{ 1 = @(1.5, 2.5); 2 = @(3.5, 4.5) }))
    Set-Clock '2026-11-11T17:05:00Z'
    return $d
}
# One refusal: its code and a part of its sentence, and NOTHING changed: every file under the folder, the history included, is byte for byte what it was, and nothing is journalled.
function Test-Refused([string]$label, [string]$key, [string]$id, [string]$expect, [string]$code, [string]$whyLike = '*') {
    $tree0 = Snapshot-Tree $script:cd $true
    $j0 = $script:jlog.Count
    $rs = Invoke-HistoryRestore $key $id $expect
    $tree1 = Snapshot-Tree $script:cd $true
    $okc = ($rs.ok -eq $false -and $rs.code -ceq $code -and ([string]$rs.why -like $whyLike) -and $rs.written -eq $false -and $tree0 -ceq $tree1 -and $script:jlog.Count -eq $j0)
    Check $okc ("(8) " + $label + ": refused with " + $code + ", nothing written (every file and the history byte for byte as it was), nothing journalled" + $(if (-not $okc) { " - got ok=" + $rs.ok + " code=" + $rs.code + " why=" + $rs.why + $(if ($tree0 -cne $tree1) { " [FILES CHANGED]" } else { "" }) } else { "" }))
}
$d = New-RefusalCase
$vid = (Rows 'feeders.json')[0].id
$cur = ShaOf $feedersFile
foreach ($badKey in @('machine-state.json', '../x', '', 'FEEDERS.JSON', 'jobs/con', 'jobs/../x', 'frame-checks.json')) { Test-Refused ("the file '" + $badKey + "'") $badKey $vid $cur 'history_file_unknown' }
foreach ($badVer in @('nope', '', '..\x', ('../feeders.json/' + $vid), ($vid + '.json'), $vid.ToUpperInvariant(), ($vid + ' '), '20261111T170000000Z-seed/../20261111T170000000Z-seed')) { Test-Refused ("the version '" + $badVer + "'") 'feeders.json' $badVer $cur 'history_version_not_found' }
# a run holds the machine: running, pausing or paused (the busy gate only refuses the first two, so the restore names the third itself)
foreach ($st in @('running', 'pausing', 'paused')) {
    $script:runActive = $true; $script:run = @{ state = $st }
    Test-Refused ("a production run is " + $st) 'feeders.json' $vid $cur 'history_restore_run_active' '*production run*Stop or abandon the run first*'
}
$script:runActive = $false; $script:run = $null
# an armed motion
$machineState.armed = $true
$script:gantryTarget = @{ x = 100.0; y = 50.0 }
Test-Refused 'the machine is armed and a gantry move is still being checked' 'feeders.json' $vid $cur 'history_restore_motion' '*gantry move*press STOP*'
$script:gantryTarget = $null
$machineState.z_heights = @{ 'z_2' = 100000 }
Test-Refused 'the machine is armed and nozzle 2 is believed down' 'feeders.json' $vid $cur 'history_restore_motion' '*nozzle is believed to be down*Raise it*'
$machineState.z_heights = @{}
$machineState.armed = $false
# what is allowed: armed and idle, disarmed with a move or a nozzle down (nothing is being driven by this machine's own motion)
foreach ($allowCase in @(
        @{ n = 'armed with nothing in motion'; s = { $machineState.armed = $true } },
        @{ n = 'disarmed, with a gantry move noted'; s = { $script:gantryTarget = @{ x = 1.0; y = 2.0 } } },
        @{ n = 'disarmed, with a nozzle believed down'; s = { $machineState.z_heights = @{ 'z_2' = 100000 } } },
        @{ n = 'a run that is not active'; s = { $script:run = @{ state = 'running' } } })) {
    $d = New-RefusalCase
    $vid2 = (Rows 'feeders.json')[0].id
    & $allowCase.s
    $rs = Invoke-HistoryRestore 'feeders.json' $vid2 (ShaOf $feedersFile)
    Check ($rs.ok -eq $true -and $rs.written -eq $true) ("(8) " + $allowCase.n + ": the restore is NOT refused" + $(if (-not $rs.ok) { " - " + $rs.code } else { "" }))
}
# the revision the operator was shown
$d = New-RefusalCase
$vid = (Rows 'feeders.json')[0].id
$cur = ShaOf $feedersFile
foreach ($badE in @('', 'abc', ('A' * 64), ('a' * 63), ('a' * 65), 'NONE', 'none ', ' none', $cur.ToUpperInvariant(), ('g' * 64), ($cur + "`n"))) { Test-Refused ("expect '" + $badE.Replace("`n", '\n') + "'") 'feeders.json' $vid $badE 'history_expect_invalid' }
Test-Refused 'expect «none» while the file is there' 'feeders.json' $vid 'none' 'history_stale' '*changed after the difference was shown*'
Test-Refused 'expect the revision of another file' 'feeders.json' $vid ('0' * 64) 'history_stale'
Test-Refused 'expect the revision of the version itself (the file is not it)' 'feeders.json' $vid (Sha (Get-Bytes (Find-HistoryRow (Resolve-HistoryTarget 'feeders.json') $vid).path)) 'history_stale'
Put $feedersFile (B (New-FeedersText @{ 1 = @(9.5, 9.5) }))
Test-Refused 'the file changed after the difference was shown (another window saved)' 'feeders.json' $vid $cur 'history_stale'
Remove-Item -LiteralPath $feedersFile -Force
Test-Refused 'a revision is given and there is no file now' 'feeders.json' $vid $cur 'history_stale'
function Get-HistoryLiveInfo($target) { return @{ exists = $true; bytes = [long]0; sha256 = ""; modified = ""; readable = $false; why = "the file is locked (test)"; summary = $null; obj = $null } }
Test-Refused 'the file is there and cannot be read, so it could not be kept first' 'feeders.json' $vid 'none' 'history_live_unreadable' '*could not be kept first*locked*'
. ([scriptblock]::Create((Get-FnText 'Get-HistoryLiveInfo')))

# a version the server would not load is never restored
function Test-InvalidVersion([string]$label, [string]$key, [byte[]]$bad, [string]$whyLike = '*') {
    $d = New-Case
    Set-Clock '2026-11-11T17:00:00Z'
    $t = Resolve-HistoryTarget $key
    [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName([string]$t.live))
    $liveBytes = $(if ($key -eq 'feeders.json') { B (New-FeedersText @{ 1 = @(1.5, 2.5) }) } elseif ($key -eq 'cycle.json') { B (New-CycleText 1) } elseif ($key -eq 'nozzle-calibration.json') { B (New-CalibText @(3) 0.5) } else { B (New-JobText 'live' 2) })
    Put ([string]$t.live) $liveBytes
    $hd = [string]$t.dir
    [void][System.IO.Directory]::CreateDirectory($hd)
    $id = '20261111T170000000Z-tampered'
    Put (Join-Path $hd ($id + '.json')) $bad
    $dv = Get-HistoryDiffView $key $id
    $dvOk = ($dv.ok -eq $true -and $dv.can_restore -eq $false -and [string]$dv.restore_problem -like $whyLike -and [string]$dv.restore_problem -ne '')
    Test-Refused ("an invalid " + $key + " version (" + $label + ")") $key $id (ShaOf ([string]$t.live)) 'history_version_invalid' ('*would not be accepted as a saved file today*Nothing was written*' )
    Check $dvOk ("(8) and the difference of it says so beforehand: can_restore false, with the validators' reason" + $(if (-not $dvOk) { " - ok=" + $dv.ok + " can=" + $dv.can_restore + " problem=" + $dv.restore_problem } else { "" }))
}
$bigOver = [byte[]]::new(8388609); for ($i = 0; $i -lt $bigOver.Length; $i++) { $bigOver[$i] = 0x20 }; $bigOver[0] = 0x7B; $bigOver[$bigOver.Length - 1] = 0x7D
Test-InvalidVersion 'a version this server does not read' 'feeders.json' (B '{"version":2,"feeders":{}}') '*version this server does not read*'
Test-InvalidVersion 'a position out of range' 'feeders.json' (B '{"version":1,"feeders":{"1":{"x_mm":99999}}}') '*x_mm*'
Test-InvalidVersion 'a feeder number out of range' 'feeders.json' (B '{"version":1,"feeders":{"81":{}}}') '*81*'
Test-InvalidVersion 'a key the server does not know' 'feeders.json' (B '{"version":1,"feeders":{},"extra":1}') '*extra*'
Test-InvalidVersion 'a choice word it does not know' 'feeders.json' (B '{"version":1,"feeders":{"1":{"kind":"weird"}}}') '*kind*'
Test-InvalidVersion 'not JSON' 'feeders.json' (B '{ not json') '*not valid JSON*'
Test-InvalidVersion 'empty' 'feeders.json' ([byte[]]@()) '*empty*'
Test-InvalidVersion 'an array' 'feeders.json' (B '[1,2]') '*not a JSON object*'
Test-InvalidVersion 'not UTF-8' 'feeders.json' ([byte[]](0x7B, 0xFF, 0xFE, 0x7D)) '*not valid UTF-8*'
Test-InvalidVersion 'blow switched on' 'cycle.json' (B '{"version":1,"blow":{"enabled":true}}') '*blow cannot be switched on*'
Test-InvalidVersion 'a nozzle number out of range' 'cycle.json' (B '{"version":1,"ref_nozzle":99}') '*ref_nozzle*'
Test-InvalidVersion 'a version this server does not read' 'cycle.json' (B '{"version":2}') '*version this server does not read*'
Test-InvalidVersion 'a Z timing out of range' 'cycle.json' (B '{"version":1,"z_timing":{"base_ms":99999}}') '*base_ms*'
Test-InvalidVersion 'a section it does not know' 'cycle.json' (B '{"version":1,"mystery":{}}') '*mystery*'
Test-InvalidVersion 'not JSON' 'cycle.json' (B 'nope') '*not valid JSON*'
Test-InvalidVersion 'no nozzles' 'nozzle-calibration.json' (B '{}') '*not valid calibration JSON*'
Test-InvalidVersion 'a frame it does not know' 'nozzle-calibration.json' (B '{"offset_frame":"somewhere","nozzles":{"1":{}}}') '*not valid calibration JSON*'
Test-InvalidVersion 'nozzle 1 with an offset in the nozzle_1 frame' 'nozzle-calibration.json' (B '{"offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":1.5,"offset_y_mm":0}}}') '*nozzle 1 offset must be 0*'
Test-InvalidVersion 'not JSON' 'nozzle-calibration.json' (B '{"nozzles":') '*not valid JSON*'
Test-InvalidVersion 'empty' 'job.json' ([byte[]]@()) '*not valid JSON*'
Test-InvalidVersion 'an array' 'job.json' (B '[1]') '*not a JSON object*'
Test-InvalidVersion 'not UTF-8' 'job.json' ([byte[]](0x7B, 0x80, 0x7D)) '*not valid UTF-8*'
Test-InvalidVersion 'over 8 MiB' 'job.json' $bigOver '*larger than*'
Test-InvalidVersion 'null' ('jobs/' + $fa) (B 'null') '*not a JSON object*'
Test-InvalidVersion 'a number' ('jobs/' + $fa) (B '5') '*not a JSON object*'

# The validators of a restore ARE the loaders' (and a normal write's): over a corpus of files of every kind, valid and not, what Test-HistoryBytes accepts is what the server then loads, and
# for feeders.json, cycle.json and the job what it refuses is what the server refuses to load. (The calibration's write check is stricter than its loader on purpose: nozzle 1's offset.)
$corpus = @(
    @{ k = 'feeders'; b = (B (New-FeedersText @{ 1 = @(1.5, 2.5) })); ok = $true }, @{ k = 'feeders'; b = [byte[]]($bomBytes + (B (New-FeedersText @{ 1 = @(1.5, 2.5) }))); ok = $true },
    @{ k = 'feeders'; b = (B ((New-FeedersText @{ 1 = @(1.5, 2.5) }) -replace "`n", "`r`n")); ok = $true }, @{ k = 'feeders'; b = (B '{"version":1,"feeders":{}}'); ok = $true }, @{ k = 'feeders'; b = (B '{"version":1}'); ok = $false },
    @{ k = 'feeders'; b = (B '{"version":2,"feeders":{}}'); ok = $false }, @{ k = 'feeders'; b = (B '{"version":1,"feeders":{"1":{"x_mm":99999}}}'); ok = $false }, @{ k = 'feeders'; b = (B '{"version":1,"feeders":{"1":{"x_mm":"1.5"}}}'); ok = $false },
    @{ k = 'feeders'; b = (B '{"version":1,"feeders":{"0":{}}}'); ok = $false }, @{ k = 'feeders'; b = (B '{"version":1,"feeders":[]}'); ok = $false }, @{ k = 'feeders'; b = (B '{"version":1,"feeders":{},"x":1}'); ok = $false },
    @{ k = 'feeders'; b = (B '{"version":"1","feeders":{}}'); ok = $false }, @{ k = 'feeders'; b = (B '[]'); ok = $false }, @{ k = 'feeders'; b = (B ''); ok = $false }, @{ k = 'feeders'; b = (B '{'); ok = $false }, @{ k = 'feeders'; b = [byte[]](0xFF, 0xFE); ok = $false },
    @{ k = 'cycle'; b = (B (New-CycleText 2 450.0 'measured')); ok = $true }, @{ k = 'cycle'; b = (B '{"version":1}'); ok = $true }, @{ k = 'cycle'; b = [byte[]]($bomBytes + (B (New-CycleText 0))); ok = $true },
    @{ k = 'cycle'; b = (B '{"version":1,"blow":{"enabled":true}}'); ok = $false }, @{ k = 'cycle'; b = (B '{"version":1,"ref_nozzle":0}'); ok = $false }, @{ k = 'cycle'; b = (B '{"version":0}'); ok = $false },
    @{ k = 'cycle'; b = (B '{"version":1,"board":{"points":[null]}}'); ok = $true }, @{ k = 'cycle'; b = (B '{"version":1,"tips":{"13":{"delta_mm":1,"source":"touch"}}}'); ok = $false }, @{ k = 'cycle'; b = (B '{"version":1,"tips":{"2":{"delta_mm":1,"source":"guess"}}}'); ok = $false },
    @{ k = 'cycle'; b = (B '{"version":1,"packages":{"9999":{"thickness_mm":1,"source":"x"}}}'); ok = $false }, @{ k = 'cycle'; b = (B '{"version":1,"reject":{"x_mm":1}}'); ok = $false }, @{ k = 'cycle'; b = (B 'null'); ok = $false },
    @{ k = 'job'; b = (B '{}'); ok = $true }, @{ k = 'job'; b = (B (New-JobText 'a' 3)); ok = $true }, @{ k = 'job'; b = [byte[]]($bomBytes + (B '{"a":1}')); ok = $true },
    @{ k = 'job'; b = (B '[1]'); ok = $false }, @{ k = 'job'; b = (B 'null'); ok = $false }, @{ k = 'job'; b = (B ''); ok = $false }, @{ k = 'job'; b = [byte[]](0x7B, 0x80, 0x7D); ok = $false }, @{ k = 'job'; b = $bigOver; ok = $false },
    @{ k = 'calibration'; b = (B (New-CalibText @(3) 0.5)); ok = $true }, @{ k = 'calibration'; b = (B (New-CalibText @())); ok = $true },
    @{ k = 'calibration'; b = (B '{}'); ok = $false }, @{ k = 'calibration'; b = (B '{"offset_frame":"x","nozzles":{"1":{}}}'); ok = $false }, @{ k = 'calibration'; b = (B '{"offset_frame":"nozzle_1","nozzles":{"1":{"offset_x_mm":1,"offset_y_mm":0}}}'); ok = $false }, @{ k = 'calibration'; b = (B 'nope'); ok = $false }
)
$parityBad = New-Object System.Collections.ArrayList
$accepted = 0; $refusedN = 0
foreach ($c in $corpus) {
    $d = New-Case
    $kind = [string]$c.k
    $tv = Test-HistoryBytes $kind ([byte[]]$c.b)
    $loaderProblem = ""
    if ($kind -eq 'feeders') { Put $feedersFile ([byte[]]$c.b); $loaderProblem = [string](Get-FeedersFileState).problem }
    elseif ($kind -eq 'cycle') { Put $cycleFile ([byte[]]$c.b); $loaderProblem = [string](Get-CycleFileState).problem }
    elseif ($kind -eq 'job') { $jt = Read-JobText ([byte[]]$c.b); if (-not $jt.ok) { $loaderProblem = [string]$jt.why } }
    else { Put $calibFile ([byte[]]$c.b); $rc = Read-CalibFile; $loaderProblem = [string]$rc.problem; if ($loaderProblem -eq "" -and $null -eq $rc.data) { $loaderProblem = "missing" } }
    if ($tv.ok) { $accepted++ } else { $refusedN++ }
    if ([bool]$tv.ok -ne [bool]$c.ok) { [void]$parityBad.Add($kind + ": expected ok=" + $c.ok + " got " + $tv.ok + " (" + $tv.why + ")") }
    if ($tv.ok -and $loaderProblem -ne "") { [void]$parityBad.Add($kind + ": accepted for a restore but the server would refuse to load it: " + $loaderProblem) }
    if (-not $tv.ok -and $kind -ne 'calibration' -and $loaderProblem -eq "") { [void]$parityBad.Add($kind + ": refused for a restore but the server loads it: " + $tv.why) }
}
Check ($parityBad.Count -eq 0) ("(8) over " + $corpus.Count + " files of every kind (" + $accepted + " valid, " + $refusedN + " not) the validators of a restore agree with the server's loaders: nothing a restore accepts is a file the server would refuse to load" + $(if ($parityBad.Count) { " - " + (($parityBad | Select-Object -First 4) -join " | ") } else { "" }))

# a named job: the name is taken in another case, or the folder is full
$d = New-Case
Set-Clock '2026-11-11T18:00:00Z'
[void](Save-JobNamed 'Board' (B (New-JobText 'a' 1)) $false)
[void](Save-JobNamed 'Board' (B (New-JobText 'a' 2)) $true)
[void](Remove-JobNamed 'Board')
[void](Save-JobNamed 'board' (B (New-JobText 'other' 1)) $false)
$vN = (Rows 'jobs/Board')[0]
Test-Refused 'a job named like it (another case) exists' 'jobs/Board' $vN.id 'none' 'job_exists' '*names ignore case*'
$d = New-Case
Set-Clock '2026-11-11T18:00:00Z'
[void](Save-JobNamed 'gone' (B (New-JobText 'a' 1)) $false)
[void](Save-JobNamed 'gone' (B (New-JobText 'a' 2)) $true)
[void](Remove-JobNamed 'gone')
for ($i = 1; $i -le 200; $i++) { PutText (Join-Path $jobsDir ('n' + $i.ToString('000') + '.json')) '{}' }
$vG = (Rows 'jobs/gone')[0]
Test-Refused 'there are already 200 saved jobs' 'jobs/gone' $vG.id 'none' 'job_too_many' '*200 saved jobs*'
# a corrupt file now is replaced, and kept
$d = New-Case
Set-Clock '2026-11-11T19:00:00Z'
$good = B (New-FeedersText @{ 1 = @(1.5, 2.5) })
Put $feedersFile $good
[void](Add-HistoryCopy $feedersFile 'seed')
$badLive = B '{ torn file'
Put $feedersFile $badLive
$script:feedersLoadProblem = 'feeders.json is unreadable - not replaced'
$v = (Rows 'feeders.json')[0]
$rs = Invoke-HistoryRestore 'feeders.json' $v.id (Sha $badLive)
$rowsX = Rows 'feeders.json'
Check ($rs.ok -eq $true -and (Same-Bytes (Get-Bytes $feedersFile) $good) -and (Same-Bytes (Get-Bytes $rowsX[0].path) $badLive) -and $script:feedersLoadProblem -ceq '' -and (Get-FeedersFileState).problem -ceq '') "(8) a feeders.json that is torn is replaced by a restore of a good version, the torn bytes are kept in the history, and the load problem the server showed is cleared"

# =============================== (9) the export ===============================
$d = New-Case
Set-Clock '2026-11-11T20:00:00Z'
$exF = [byte[]]($bomBytes + (B ((New-FeedersText @{ 1 = @(1.5, 2.5) }).Replace('taught by eye, top camera', ('taught ' + $fa + ' "quoted" \ back')))))
Put $feedersFile $exF
[void](Add-HistoryCopy $feedersFile 'x')
$exC = B (New-CycleText 1)
Put $cycleFile $exC
$exJ = [byte[]](0x7B, 0xFF, 0xFE, 0x7D)
Put $jobFile $exJ
$treeE0 = Snapshot-Tree $d $true
$ex = Get-HistoryExportView
$treeE1 = Snapshot-Tree $d $true
$h = $ex.header
$gen = [datetime]::Parse([string]$h.generated_at_utc, [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal))
Check ($ex.ok -eq $true -and $ex.kind -ceq 'history_export' -and $h.format -ceq 'smt-position-files' -and $h.format_version -eq 1 -and $h.generated_at_utc -like '*Z' -and [Math]::Abs(([datetime]::UtcNow - $gen).TotalSeconds) -lt 60 -and $h.machine_frame.id -ceq 'frame-test-1' -and $h.note -like '*Import is not built*') "(9) export: the header has the format and its version, the UTC time, the frame state in force and a note that it cannot say a number is right and that import is not built"
Check ((@($h.files.Keys) -join ',') -ceq 'feeders.json,cycle.json,nozzle-calibration.json,job.json' -and (@($ex.parts.Keys) -join ',') -ceq 'feeders.json,cycle.json,nozzle-calibration.json,job.json') "(9) export: the four files, in the order of the history's files, in the header and as parts"
function Get-PartBytes($part) {
    if (-not $part.exists) { return $null }
    if ($part.encoding -ceq 'base64') { return ,[System.Convert]::FromBase64String([string]$part.base64) }
    $b = $enc.GetBytes([string]$part.text)
    if ($part.bom) { return ,[byte[]]($bomBytes + $b) }
    return ,[byte[]]$b
}
# as the page receives it: through JSON text and back
$wire = ($ex | ConvertTo-Json -Depth 8) | ConvertFrom-Json
$allSame = $true; $detail = @()
foreach ($k in @('feeders.json', 'cycle.json', 'job.json')) {
    $live = Get-Bytes (Live $k)
    $meta = $wire.header.files.$k
    $pb = Get-PartBytes $wire.parts.$k
    $same = ((Same-Bytes $pb $live) -and ([string]$meta.sha256 -ceq (Sha $live)) -and ([long]$meta.bytes -eq $live.Length) -and ((Sha $pb) -ceq [string]$meta.sha256))
    if (-not $same) { $allSame = $false; $detail += $k }
}
Check ($allSame) ("(9) export: for each file the bytes rebuilt from its part (after JSON text and back) are the file's own, and the SHA-256 and size in the header are theirs" + $(if (-not $allSame) { " - DIFFERENT: " + ($detail -join ",") } else { "" }))
Check ($ex.parts.'feeders.json'.bom -eq $true -and $ex.parts.'feeders.json'.encoding -ceq 'utf-8' -and $ex.parts.'cycle.json'.bom -eq $false -and $ex.parts.'job.json'.encoding -ceq 'base64' -and $ex.parts.'job.json'.text -eq $null -and $ex.parts.'feeders.json'.base64 -eq $null -and $h.files.'feeders.json'.bom -eq $true -and $h.files.'job.json'.encoding -ceq 'base64') "(9) export: a byte-order mark is a flag, not text; a file that is not UTF-8 text is carried as base64 (its hash is still of its bytes)"
Check ($wire.parts.'feeders.json'.text.Contains($fa) -and $wire.parts.'feeders.json'.text.Contains('"quoted"') -and $wire.parts.'feeders.json'.text.Contains('\ back')) "(9) export: Persian text, quotes and a backslash survive the trip through the bundle"
Check ($h.files.'nozzle-calibration.json'.exists -eq $false -and $h.files.'nozzle-calibration.json'.sha256 -ceq '' -and $ex.parts.'nozzle-calibration.json'.exists -eq $false -and $ex.parts.'nozzle-calibration.json'.text -eq $null -and $ex.parts.'nozzle-calibration.json'.base64 -eq $null) "(9) export: a file that is not there is said not to be (exists false, no hash, no text)"
Check ($h.files.'feeders.json'.versions -eq 1 -and $h.files.'feeders.json'.newest_version -ceq ((Rows 'feeders.json')[0].id) -and $h.files.'cycle.json'.versions -eq 0 -and $h.files.'cycle.json'.newest_version -ceq '') "(9) export: each file's header says how many versions the history holds and which is the newest"
Check ($treeE0 -ceq $treeE1) "(9) export: it reads and writes nothing"

# =============================== (10) the routes ===============================
$srvAst = [System.Management.Automation.Language.Parser]::ParseInput($srv.server.text, [ref]$null, [ref]$null)
function Get-RouteIfs([string]$path) {
    return @($srvAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -like ('$urlPath -eq "' + $path + '"*') }, $true))
}
function Get-RouteBody([string]$path) {
    $ifs = @(Get-RouteIfs $path)
    if ($ifs.Count -ne 1) { throw ("route " + $path + " is found " + $ifs.Count + " times") }
    $b = [string]$ifs[0].Clauses[0].Item2.Extent.Text
    return $b.Substring(1, $b.Length - 2)
}
$script:sent = $null; $script:sentDepth = -1; $script:refusal = $null
function Send-Json($obj, [int]$depth = 5) { $script:sent = $obj; $script:sentDepth = $depth }
function Send-Refusal([string]$msg, [string]$code = "", $extra = $null) { $script:refusal = @{ text = $msg; code = $code; extra = $extra } }
function Invoke-Handler([string]$handlerText, [string]$handlerUrl) {
    $script:request = [pscustomobject]@{ Url = [System.Uri]("http://127.0.0.1:8080" + $handlerUrl) }
    $script:sent = $null; $script:sentDepth = -1; $script:refusal = $null
    $null = foreach ($handlerOnce in 1) { . ([scriptblock]::Create($handlerText)) }
}
$routes = @('/api/history/files', '/api/history/list', '/api/history/diff', '/api/history/export', '/api/history/restore')
$oneEach = (@($routes | Where-Object { @(Get-RouteIfs $_).Count -eq 1 }).Count -eq 5)
Check $oneEach "(10) each of the five history routes is in the server's route chain exactly once"
$restoreCond = [string](@(Get-RouteIfs '/api/history/restore')[0].Clauses[0].Item1.Extent.Text)
Check ($restoreCond -like '*-and $method -eq "POST"') "(10) the restore is a POST and only a POST (a GET to it falls through)"
Check (@('/api/history/files', '/api/history/list', '/api/history/diff', '/api/history/export' | Where-Object { [string](@(Get-RouteIfs $_)[0].Clauses[0].Item1.Extent.Text) -notlike '*$method*' }).Count -eq 4) "(10) the four reads do not look at the verb (the page GETs them), and none of them writes: see (6) and (9)"
$d = New-Case
Set-Clock '2026-11-11T21:00:00Z'
Put $feedersFile (B (New-FeedersText @{ 1 = @(1.5, 2.5) }))
[void](Add-HistoryCopy $feedersFile 'seed')
Put $feedersFile (B (New-FeedersText @{ 1 = @(1.5, 2.5); 2 = @(3.5, 4.5) }))
Set-Clock '2026-11-11T21:05:00Z'
Invoke-Handler (Get-RouteBody '/api/history/files') '/api/history/files'
Check ($script:sent.kind -ceq 'history_files' -and $script:sentDepth -eq 8 -and @($script:sent.files).Count -ge 4) "(10) GET /api/history/files answers the files view, serialised 8 levels deep"
Invoke-Handler (Get-RouteBody '/api/history/list') '/api/history/list?file=feeders.json'
Check ($script:sent.kind -ceq 'history_list' -and $script:sent.count -eq 1 -and $script:sentDepth -eq 8 -and $null -eq $script:refusal) "(10) GET /api/history/list?file=feeders.json answers the list"
Invoke-Handler (Get-RouteBody '/api/history/list') '/api/history/list?file=machine-state.json'
Check ($null -eq $script:sent -and $script:refusal.code -ceq 'history_file_unknown' -and $script:refusal.extra.file -ceq 'machine-state.json') "(10) a list of a file that is not kept is refused with history_file_unknown, naming the file"
Invoke-Handler (Get-RouteBody '/api/history/list') '/api/history/list'
Check ($script:refusal.code -ceq 'history_file_unknown') "(10) a list with no file named is refused the same way"
$vidR = (Rows 'feeders.json')[0].id
Invoke-Handler (Get-RouteBody '/api/history/diff') ('/api/history/diff?file=feeders.json&version=' + $vidR)
$diffExpect = [string]$script:sent.expect
Check ($script:sent.kind -ceq 'history_diff' -and $script:sent.can_restore -eq $true -and $diffExpect -ceq (ShaOf $feedersFile)) "(10) GET /api/history/diff answers the difference, and its `expect` is the file's revision"
Invoke-Handler (Get-RouteBody '/api/history/diff') '/api/history/diff?file=feeders.json&version=nope'
Check ($script:refusal.code -ceq 'history_version_not_found' -and $script:refusal.extra.version -ceq 'nope' -and $script:refusal.extra.file -ceq 'feeders.json') "(10) a difference of a version that is not there is refused with history_version_not_found"
Invoke-Handler (Get-RouteBody '/api/history/export') '/api/history/export'
Check ($script:sent.kind -ceq 'history_export' -and $script:sentDepth -eq 8 -and $script:sent.header.format -ceq 'smt-position-files') "(10) GET /api/history/export answers the bundle"
# the Persian name travels as UTF-8 in the query
[void](Save-JobNamed $fa (B (New-JobText $fa 1)) $false)
[void](Save-JobNamed $fa (B (New-JobText $fa 2)) $true)
Invoke-Handler (Get-RouteBody '/api/history/list') ('/api/history/list?file=' + [System.Uri]::EscapeDataString('jobs/' + $fa))
Check ($script:sent.kind -ceq 'history_list' -and $script:sent.file -ceq ('jobs/' + $fa) -and $script:sent.count -eq 1) "(10) a named job with a Persian name is listed by the key jobs/<name> sent as UTF-8 in the query"
# restore
$tree0 = Snapshot-Tree $d $true
Invoke-Handler (Get-RouteBody '/api/history/restore') ('/api/history/restore?file=feeders.json&version=' + $vidR + '&expect=' + ('0' * 64))
Check ($script:refusal.code -ceq 'history_stale' -and $null -eq $script:sent -and (Snapshot-Tree $d $true) -ceq $tree0) "(10) POST /api/history/restore with a revision that is not the file's is refused with history_stale and changes nothing"
Invoke-Handler (Get-RouteBody '/api/history/restore') ('/api/history/restore?file=feeders.json&version=' + $vidR + '&expect=' + $diffExpect)
$ans = $script:sent
Check ($null -eq $script:refusal -and $ans.success -eq $true -and $ans.kind -ceq 'history_restore' -and $ans.file -ceq 'feeders.json' -and $ans.version -ceq $vidR -and $ans.written -eq $true -and [string]$ans.snapshot -ne '' -and $ans.sha256 -ceq (ShaOf $feedersFile) -and $ans.previous_sha256 -ceq $diffExpect -and $ans.bytes -eq (Get-Bytes $feedersFile).Length) "(10) POST /api/history/restore with the revision shown restores it, and answers success with the version, the snapshot kept, both revisions and the size"
Check (@(Get-ConfigChanged).Count -eq 1 -and @(Get-ConfigChanged)[0].data.version -ceq $vidR) "(10) and the journal has the one config.changed with the version restored"
# the busy gate
$script:run = @{ state = 'running' }
$gateBad = @($routes | Where-Object { $r = Get-RunBusyRefusal $_; $null -eq $r -or $r.code -cne 'run_busy' })
Check ($gateBad.Count -eq 0) ("(10) while a run is RUNNING each of the five routes answers run_busy (the busy gate is by path): " + $(if ($gateBad.Count) { "NOT: " + ($gateBad -join ",") } else { "all five" }))
$script:run = @{ state = 'pausing' }
Check (@($routes | Where-Object { $r = Get-RunBusyRefusal $_; $null -eq $r -or $r.code -cne 'run_busy' }).Count -eq 0) "(10) and while it is PAUSING"
Check (@($routes | Where-Object { $r = Get-RunBusyRefusal $_.ToUpperInvariant(); $null -eq $r -or $r.code -cne 'run_busy' }).Count -eq 0 -and $null -ne (Get-RunBusyRefusal '/api/history/restore' '1')) "(10) in any spelling of the path, and whatever the query"
$script:run = @{ state = 'paused' }
Check (@($routes | Where-Object { $null -ne (Get-RunBusyRefusal $_) }).Count -eq 0) "(10) a PAUSED run does not set the busy gate (it allows everything), which is why the restore names a paused run itself: see (8)"
$script:run = $null
Check (@($routes | Where-Object { $null -ne (Get-RunBusyRefusal $_) }).Count -eq 0) "(10) with no run none of them is refused by the gate"

# =============================== (10b) the fix round (2026-11-11) ===============================
# What the independent review of P3 found, one test each: a calibration restore is held to P1's rule (it cannot put the factory seed over a measurement); the warnings survive a
# damaged live file and name what a restore takes away (a measured offset that moves, an operator-set one, board points, the reject station, tips, the Z timing, the board origin, the
# fiducials, a feeder moved in Y only, a half-taught feeder); a route that throws is answered, never thrown into the main loop; the reads are BOUNDED (a file larger than history reads
# value by value, a list that reads a budget per call and remembers what it read, a difference at its byte and value limits, on both sides of each limit); a calibration restore writes
# through a temporary of its own; two files of one length are two versions; a truncated copy is refused; the loaders per kind; a version that cannot be read.
function Edit-JsonBytes([string]$text, [scriptblock]$edit) { $o = ConvertFrom-Json $text; & $edit $o; return ,[byte[]]$enc.GetBytes(($o | ConvertTo-Json -Depth 8)) }
function J([string]$t) { return (ConvertFrom-Json $t) }
function Kinds($w) { return (@($w | ForEach-Object { [string]$_.kind }) -join ',') }
# A calibration folder: `$verBytes` is the version (copied into the history), `$liveBytes` is the file now.
function New-CalibCase([byte[]]$liveBytes, [byte[]]$verBytes) {
    $d = New-Case
    Set-Clock '2026-11-11T22:00:00Z'
    Put $calibFile $verBytes
    [void](Add-HistoryCopy $calibFile 'seed')
    Put $calibFile $liveBytes
    Set-Clock '2026-11-11T22:05:00Z'
    return $d
}
# A valid job.json of EXACTLY $size bytes (an object with one long text), and a document of $n numbers (one value each, $bump moved).
function New-PadJobBytes([int]$size, [string]$ch = 'x') { $head = '{"name":"p","pad":"'; $tail = '"}'; return ,[byte[]]$enc.GetBytes($head + ($ch * ($size - $head.Length - $tail.Length)) + $tail) }
function New-NumsBytes([int]$n, [int]$bump = -1) {
    $a = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $n; $i++) { if ($i -eq $bump) { [void]$a.Add($i + 1000000) } else { [void]$a.Add($i) } }
    return ,[byte[]]$enc.GetBytes('{"v":[' + ($a -join ',') + ']}')
}
$CK = 'nozzle-calibration.json'

# --- a calibration restore is held to P1's rule (finding 1) ---
$d = New-CalibCase (B (New-CalibText @(3, 5) 0.5)) (B (New-CalibText @(3) 0.5))
$vid = (Rows $CK)[0].id
$cur = ShaOf $calibFile
Test-Refused 'a calibration version holding the FACTORY seed for nozzle 5, which is MEASURED now' $CK $vid $cur 'history_restore_measured_to_seed' '*nozzle 5 holds a measured or operator-set offset*calibrated*exact factory seed*nozzle_measured_to_seed*Nothing was written'
$dv = Get-HistoryDiffView $CK $vid
Check ($dv.ok -and $dv.can_restore -eq $false -and $dv.restore_code -ceq 'history_restore_measured_to_seed' -and [string]$dv.restore_problem -like '*nozzle 5*' -and $dv.validated -eq $true -and $dv.compared -eq $true -and @($dv.warnings | Where-Object { $_.kind -ceq 'measured_lost' -and $_.nozzle -eq 5 -and $_.becomes -ceq 'factory' }).Count -eq 1) "(10b) the difference says so BEFORE the question: can_restore false with restore_code history_restore_measured_to_seed and the sentence, and the measured_lost warning of nozzle 5 is still listed"
Invoke-Handler (Get-RouteBody '/api/history/restore') ('/api/history/restore?file=' + $CK + '&version=' + $vid + '&expect=' + $cur)
Check ($script:refusal.code -ceq 'history_restore_measured_to_seed' -and $null -eq $script:sent -and $script:refusal.extra.file -ceq $CK) "(10b) over the route the refusal carries history_restore_measured_to_seed and names the file, and nothing is sent as a success"
$opLive = Edit-JsonBytes (New-CalibText @()) { param($o) $o.nozzles.'4'.offset_source = 'bottom camera, applied without a focus depth'; $o.nozzles.'4'.offset_x_mm = 51.2 }
$d = New-CalibCase $opLive (B (New-CalibText @()))
$vid = (Rows $CK)[0].id
Test-Refused "an OPERATOR-SET offset (nozzle 4: a source that is not the factory file's, not calibrated) that the version puts back to the seed" $CK $vid (ShaOf $calibFile) 'history_restore_measured_to_seed' '*nozzle 4*bottom camera, applied*'
$dv = Get-HistoryDiffView $CK $vid
$ow = @($dv.warnings | Where-Object { $_.kind -ceq 'offset_replaced' })
Check ($dv.can_restore -eq $false -and $ow.Count -eq 1 -and $ow[0].nozzle -eq 4 -and $ow[0].becomes -ceq 'factory') "(10b) and the difference names that operator-set offset as offset_replaced (becomes factory), not only the nozzles flagged calibrated"
$edLive = Edit-JsonBytes (New-CalibText @()) { param($o) $o.nozzles.'2'.offset_x_mm = 21.7 }
$d = New-CalibCase $edLive (B (New-CalibText @()))
$vid = (Rows $CK)[0].id
$dv = Get-HistoryDiffView $CK $vid
$rs = Invoke-HistoryRestore $CK $vid (ShaOf $calibFile)
Check ($dv.can_restore -eq $true -and $dv.restore_code -ceq '' -and @($dv.warnings).Count -eq 0 -and $rs.ok -eq $true -and $rs.written -eq $true -and (Same-Bytes (Get-Bytes $calibFile) (Get-Bytes (Find-HistoryRow (Resolve-HistoryTarget $CK) $vid).path))) "(10b) a HAND-EDITED nozzle (the factory source text, other figures) may be put back to the seed by a restore, as a deliberate save may: not refused, and the file is the version"
$d = New-CalibCase (B (New-CalibText @(3) 0.5)) (B (New-CalibText @()))
Remove-Item -LiteralPath $calibFile -Force
$vid = (Rows $CK)[0].id
$rs = Invoke-HistoryRestore $CK $vid 'none'
Check ($rs.ok -eq $true -and $rs.written -eq $true) "(10b) with no calibration file there is no measurement to lose: a version with the seed is restored"
$d = New-CalibCase (B '{ torn') (B (New-CalibText @()))
$vid = (Rows $CK)[0].id
$rs = Invoke-HistoryRestore $CK $vid (ShaOf $calibFile)
Check ($rs.ok -eq $true -and (Same-Bytes (Get-Bytes $calibFile) (Get-Bytes (Find-HistoryRow (Resolve-HistoryTarget $CK) $vid).path))) ("(10b) a calibration file that does not read has no measurement to lose either: the version is restored" + $(if (-not $rs.ok) { " - " + $rs.code + ": " + $rs.why } else { "" }))
# the rule itself, on objects: the one function the save route and the restore both ask
$cA = ConvertFrom-Json (New-CalibText @(3, 5) 0.5)
$cB = ConvertFrom-Json (New-CalibText @(3) 0.5)
$cC = ConvertFrom-Json (New-CalibText @(3, 5) 0.2)
$cD = ConvertFrom-Json (New-CalibText @(3, 5)); $cD.nozzles.PSObject.Properties.Remove('5')
$ls = Get-CalibSeedLoss $cA $cB
Check ($null -ne $ls -and $ls.nozzle -eq 5 -and [string]$ls.why -like '*calibrated*') "(10b) Get-CalibSeedLoss: a nozzle measured now that the other calibration holds as the factory seed is the loss it names (nozzle 5)"
Check ($null -eq (Get-CalibSeedLoss $cB $cA) -and $null -eq (Get-CalibSeedLoss $cA $cC) -and $null -eq (Get-CalibSeedLoss $cA $cD) -and $null -eq (Get-CalibSeedLoss $cA $cA)) "(10b) ... a calibration that measures more, another measurement, a nozzle the other does not have, or the same one loses nothing"
Check ($null -eq (Get-CalibSeedLoss $null $cA) -and $null -eq (Get-CalibSeedLoss $cA $null) -and $null -eq (Get-CalibSeedLoss ([pscustomobject]@{}) $cA) -and $null -eq (Get-CalibSeedLoss $cA ([pscustomobject]@{}))) "(10b) ... and it answers nothing, rather than throwing, when either side has no nozzles"
$n1 = ConvertFrom-Json (New-CalibText @(1))
$ls1 = Get-CalibSeedLoss $n1 (ConvertFrom-Json (New-CalibText @()))
Check ($null -ne $ls1 -and $ls1.nozzle -eq 1) "(10b) ... nozzle 1 with its FOCUS measured (calibrated) is held like any other (its offset is 0, 0 by definition, but the focus depth is a measurement), exactly as the save route holds it"
$routeSave = Get-RouteBody '/api/calibration/save'
Check ($routeSave.Contains('Get-CalibSeedLoss $saveCur.data $data') -and $routeSave.Contains('"nozzle_measured_to_seed"') -and (Get-FnAst 'Get-HistoryRestoreRefusal').Extent.Text.Contains('Get-CalibSeedLoss $c.data $vp.obj')) "(10b) the save route and the restore ask the SAME function (Get-CalibSeedLoss), so the two cannot drift apart; the save route still refuses with nozzle_measured_to_seed"
Check ((Get-HistoryRestoreRefusal ([pscustomobject]@{ kind = 'feeders' }) (B (New-CalibText @()))) -eq $null) "(10b) the rule is a calibration's: a feeders target is never asked it"

# --- a calibration restore writes through a temporary of its own (finding 5) ---
$d = New-CalibCase (B (New-CalibText @(3, 5) 0.5)) (B (New-CalibText @(3, 5) 0.2))
Remove-Item -LiteralPath $calibFile -Force
PutText ($calibFile + '.bak') '{"old":true}'
$tmpKeep = B (New-CalibText @(3, 5) 0.9)
Put ($calibFile + '.tmp') $tmpKeep
$bakKeep = Get-Bytes ($calibFile + '.bak')
$vid = (Rows $CK)[0].id
$rs = Invoke-HistoryRestore $CK $vid 'none'
Check ($rs.ok -eq $true -and (Same-Bytes (Get-Bytes ($calibFile + '.tmp')) $tmpKeep) -and (Same-Bytes (Get-Bytes ($calibFile + '.bak')) $bakKeep) -and -not [System.IO.File]::Exists($calibFile + '.restore.tmp') -and (Same-Bytes (Get-Bytes $calibFile) (Get-Bytes (Find-HistoryRow (Resolve-HistoryTarget $CK) $vid).path))) "(10b) a restore over a missing calibration that has a .bak AND a .tmp beside it (a cut-off write) leaves both as they were: the .tmp, a complete newer copy the operator was told to copy back, is not overwritten or consumed, and no restore temporary is left"
Check ((Get-FnText 'Write-CalibFile').Contains('$calibFile + ".restore.tmp"')) "(10b) and the restore's own temporary is named in the writer (nozzle-calibration.json.restore.tmp)"

# --- the warnings: a damaged live file, the half-taught and the Y-only (findings 3, 9) ---
$fT = J '{"version":1,"feeders":{"7":{"x_mm":10.5,"y_mm":52.25}}}'
$fY = J '{"version":1,"feeders":{"7":{"x_mm":10.5,"y_mm":80.25}}}'
$fXo = J '{"version":1,"feeders":{"7":{"x_mm":10.5}}}'
$fYo = J '{"version":1,"feeders":{"7":{"y_mm":52.25}}}'
$fNone = J '{"version":1,"feeders":{}}'
Check ((Kinds (Get-HistoryWarnings 'feeders' $fT $fY)) -ceq 'taught_moved') "(10b) a taught feeder that moves in Y ONLY (X the same) is named: taught_moved"
Check ((Kinds (Get-HistoryWarnings 'feeders' $fT (J '{"version":1,"feeders":{"7":{"x_mm":11.5,"y_mm":52.25}}}'))) -ceq 'taught_moved') "(10b) ... and one that moves in X only"
Check ((Kinds (Get-HistoryWarnings 'feeders' $fT $fXo)) -ceq 'taught_lost' -and (Kinds (Get-HistoryWarnings 'feeders' $fT $fYo)) -ceq 'taught_lost') "(10b) a feeder taught now whose version has an X only, or a Y only, loses its taught position (the version's record is not taught)"
Check ((Kinds (Get-HistoryWarnings 'feeders' $fXo $fT)) -ceq '' -and (Kinds (Get-HistoryWarnings 'feeders' $fYo $fNone)) -ceq '' -and (Kinds (Get-HistoryWarnings 'feeders' $fT $fT)) -ceq '') "(10b) a half-taught feeder NOW has no taught position to lose, and a restore that changes nothing warns of nothing"
$smH = Get-HistorySummary 'feeders' (J '{"version":1,"feeders":{"1":{"x_mm":1.5},"2":{"y_mm":2.5},"3":{"x_mm":1.5,"y_mm":2.5,"pick_depth_mm":11}}}')
Check ($smH.feeders -eq 3 -and $smH.taught -eq 1 -and $smH.depth_set -eq 1) "(10b) the counts: a feeder with an X only or a Y only is in the file and not taught (3 feeders, 1 taught, 1 depth)"
$fBad = J '{"version":1,"feeders":{"1a":{"x_mm":1,"y_mm":2},"-3":{"x_mm":1,"y_mm":2},"2":{"x_mm":3,"y_mm":4}}}'
$threw = ""; $wBad = @()
try { $wBad = @(Get-HistoryWarnings 'feeders' $fBad $fNone) } catch { $threw = $_.Exception.Message }
Check ($threw -eq "" -and $wBad.Count -eq 1 -and $wBad[0].kind -ceq 'taught_lost' -and $wBad[0].feeder -eq 2) ("(10b) a live feeders.json with a key that is not a feeder number ('1a', '-3') does not make the warnings throw: only feeder 2 is named" + $(if ($threw -ne "") { " - THREW: " + $threw } else { "" }))
$cBadKey = J '{"version":1,"nozzles":{"1a":{"calibrated":true,"offset_x_mm":1,"offset_y_mm":2},"-4":{"calibrated":true,"offset_x_mm":1,"offset_y_mm":2},"3":{"calibrated":true,"offset_x_mm":0.5,"offset_y_mm":0.5,"focus_z_steps":500}}}'
$threw = ""; $wBadC = @()
try { $wBadC = @(Get-HistoryWarnings 'calibration' $cBadKey (J '{"version":1,"nozzles":{}}')) } catch { $threw = $_.Exception.Message }
Check ($threw -eq "" -and $wBadC.Count -eq 1 -and $wBadC[0].kind -ceq 'measured_lost' -and $wBadC[0].nozzle -eq 3) ("(10b) a live calibration with a nozzle key that is not a nozzle number ('1a', '-4') does not make the warnings throw: only nozzle 3 is named" + $(if ($threw -ne "") { " - THREW: " + $threw } else { "" }))
$d = New-Case
Set-Clock '2026-11-11T22:00:00Z'
Put $feedersFile (B (New-FeedersText @{ 1 = @(1.5, 2.5) }))
[void](Add-HistoryCopy $feedersFile 'seed')
PutText $feedersFile '{"version":1,"feeders":{"1a":{"x_mm":1.5,"y_mm":2.5},"2":{"x_mm":3.5,"y_mm":4.5}}}'
$vid = (Rows 'feeders.json')[0].id
$threw = ""; $dvBad = $null
try { $dvBad = Get-HistoryDiffView 'feeders.json' $vid } catch { $threw = $_.Exception.Message }
Check ($threw -eq "" -and $dvBad.ok -and $dvBad.can_restore -eq $true -and $dvBad.compared -eq $true -and $dvBad.expect -ceq (ShaOf $feedersFile) -and @($dvBad.warnings).Count -eq 1) ("(10b) the difference of a version against a feeders.json with a damaged key (the very case a restore is for) is answered, with the restore offered" + $(if ($threw -ne "") { " - THREW: " + $threw } else { "" }))
# a warning list is cut at max_warnings
$many150 = @{}; for ($n = 1; $n -le 150; $n++) { $many150[$n] = @((10.5 + $n), 20.5) }
$wMany = @(Get-HistoryWarnings 'feeders' (J (New-FeedersText $many150)) $fNone)
Check ($wMany.Count -eq 100) ("(10b) a restore that would lose 150 taught feeders lists 100 warnings (the limit), not 150 and not none: " + $wMany.Count)

# --- the warnings of the other files (finding 6, 17, 22) ---
$cM = J (New-CalibText @(3) 0.5)
$wm = @(Get-HistoryWarnings 'calibration' $cM (J (New-CalibText @(3) 0.9)))
$cF = J (New-CalibText @(3) 0.5); $cF.nozzles.'3'.focus_z_steps = 700
$wf = @(Get-HistoryWarnings 'calibration' $cM $cF)
Check ($wm.Count -eq 1 -and $wm[0].kind -ceq 'measured_moved' -and $wm[0].nozzle -eq 3 -and $wm[0].xy_reference -eq $false -and $wf.Count -eq 1 -and $wf[0].kind -ceq 'measured_moved') "(10b) a nozzle measured in both whose offset (or focus depth) differs is measured_moved: a restore swaps one measurement for another and says so"
Check ((Kinds (Get-HistoryWarnings 'calibration' $cM $cM)) -ceq '') "(10b) ... and an identical measurement warns of nothing"
$c1a = J (New-CalibText @(1)); $c1b = J (New-CalibText @(1)); $c1b.nozzles.'1'.focus_z_steps = 700
$w1 = @(Get-HistoryWarnings 'calibration' $c1a $c1b)
$w1l = @(Get-HistoryWarnings 'calibration' $c1a (J (New-CalibText @())))
Check ($w1.Count -eq 1 -and $w1[0].kind -ceq 'measured_moved' -and $w1[0].nozzle -eq 1 -and $w1[0].xy_reference -eq $true -and $w1l.Count -eq 1 -and $w1l[0].kind -ceq 'measured_lost' -and $w1l[0].nozzle -eq 1 -and $w1l[0].xy_reference -eq $true) "(10b) nozzle 1 is flagged xy_reference in its warnings (its offset is 0, 0 by definition: only its focus depth is measured), so the page does not say its measured OFFSET is lost"
$op1 = J (New-CalibText @()); $op1.nozzles.'4'.offset_source = 'applied bottom camera'; $op1.nozzles.'4'.offset_x_mm = 51.2
$op2 = J (New-CalibText @()); $op2.nozzles.'4'.offset_source = 'applied bottom camera'; $op2.nozzles.'4'.offset_x_mm = 52.0
$opGone = J (New-CalibText @()); $opGone.nozzles.PSObject.Properties.Remove('4')
$becomes = @(
    ((Get-HistoryWarnings 'calibration' $op1 (J (New-CalibText @()))) | ForEach-Object { $_.kind + ':' + $_.becomes }),
    ((Get-HistoryWarnings 'calibration' $op1 $op2) | ForEach-Object { $_.kind + ':' + $_.becomes }),
    ((Get-HistoryWarnings 'calibration' $op1 $opGone) | ForEach-Object { $_.kind + ':' + $_.becomes }),
    ('same[' + (Kinds (Get-HistoryWarnings 'calibration' $op1 $op1)) + ']'))
Check (($becomes -join ' | ') -ceq 'offset_replaced:factory | offset_replaced:other | offset_replaced:missing | same[]') ("(10b) an operator-set offset (an applied measurement without a focus depth) is offset_replaced when the version changes it: it becomes factory, other or missing; the same offset warns of nothing: " + ($becomes -join ' | '))
$cyL = J '{"board":{"points":[{"x_mm":1,"y_mm":2,"depth_mm":3,"nozzle":1},{"x_mm":4,"y_mm":5,"depth_mm":6,"nozzle":1}]},"reject":{"x_mm":10,"y_mm":20,"drop_depth_mm":5},"tips":{"2":{"delta_mm":1.5},"3":{"delta_mm":0.5}},"z_timing":{"base_ms":400,"ms_per_mm":110,"source":"measured"}}'
$cyV = J '{"board":{"points":[{"x_mm":1,"y_mm":2,"depth_mm":3,"nozzle":1}]},"reject":{"x_mm":10,"y_mm":20.5,"drop_depth_mm":5},"tips":{"2":{"delta_mm":1.7}},"z_timing":{"base_ms":400,"ms_per_mm":120,"source":"measured"}}'
$wc = @(Get-HistoryWarnings 'cycle' $cyL $cyV)
Check ((Kinds $wc) -ceq 'board_points_lost,reject_moved,tips_lost,tips_moved,z_timing_moved' -and $wc[0].lost -eq 1 -and $wc[0].now -eq 2 -and $wc[0].version -eq 1 -and (@($wc[2].nozzles) -join ',') -ceq '3' -and (@($wc[3].nozzles) -join ',') -ceq '2') "(10b) cycle.json: board points the version does not have, a reject station moved, a tip delta lost and one moved, and a measured Z timing moved (ms_per_mm alone) are each named"
$wn = @(Get-HistoryWarnings 'cycle' $cyL (J '{}'))
Check ((Kinds $wn) -ceq 'board_points_lost,reject_lost,tips_lost,z_timing_lost' -and $wn[0].lost -eq 2 -and $wn[0].version -eq 0 -and (@($wn[2].nozzles) -join ',') -ceq '2,3' -and $wn[3].becomes -ceq '') "(10b) ... a version with none of them loses all four: points (2 of 2), the reject station, tips 2 and 3, and the measured Z timing (becomes nothing)"
$cyA = J '{"z_timing":{"base_ms":300,"ms_per_mm":100,"source":"assumed"}}'
$wza = @(Get-HistoryWarnings 'cycle' $cyL $cyA)
Check (($wza | Where-Object { $_.kind -ceq 'z_timing_lost' } | ForEach-Object { $_.becomes }) -ceq 'assumed') "(10b) a measured Z timing replaced by an assumed one says it becomes «assumed»"
$cyP = J '{"board":{"points":[{"x_mm":4,"y_mm":5,"depth_mm":7,"nozzle":1},{"x_mm":1,"y_mm":2,"depth_mm":3,"nozzle":1}]}}'
$cyQ = J '{"board":{"points":[{"x_mm":4,"y_mm":5,"depth_mm":6,"nozzle":1},{"x_mm":1,"y_mm":2,"depth_mm":3,"nozzle":1}]}}'
$cyPts = J '{"board":{"points":[{"x_mm":1,"y_mm":2,"depth_mm":3,"nozzle":1},{"x_mm":4,"y_mm":5,"depth_mm":6,"nozzle":1}]}}'
$wp = @(Get-HistoryWarnings 'cycle' $cyPts $cyP)
Check ($wp.Count -eq 1 -and $wp[0].kind -ceq 'board_points_lost' -and $wp[0].lost -eq 1 -and (Kinds (Get-HistoryWarnings 'cycle' $cyPts $cyQ)) -ceq '') "(10b) a touch point whose depth changed counts as lost (the same count of points, one of them another touch); the same points in another order lose nothing"
$jL = J '{"board_origin":{"x_mm":10,"y_mm":20},"fiducials":{"marks":[{"x_mm":1,"y_mm":2},{"x_mm":3,"y_mm":4}]}}'
$wj = @(Get-HistoryWarnings 'job' $jL (J '{"board_origin":{"x_mm":10,"y_mm":21},"fiducials":{"marks":[{"x_mm":1,"y_mm":2}]}}'))
$wjn = @(Get-HistoryWarnings 'named_job' $jL (J '{}'))
Check ((Kinds $wj) -ceq 'origin_moved,fiducials_lost' -and $wj[1].now -eq 2 -and $wj[1].version -eq 1 -and (Kinds $wjn) -ceq 'origin_lost,fiducials_lost') "(10b) a job: the taught board origin that moves (in Y only), or is lost, and fiducial marks the version has fewer of are named, for the working slot and a named job alike"
Check ((Kinds (Get-HistoryWarnings 'job' $jL $jL)) -ceq '' -and (Kinds (Get-HistoryWarnings 'job' (J '{}') $jL)) -ceq '') "(10b) ... and an identical job, or one with nothing taught now, warns of nothing"
# an end-to-end cycle difference, through real files
$d = New-Case
Set-Clock '2026-11-11T22:00:00Z'
Seed-History 'cycle.json' (B (New-CycleText 0 300.0 'assumed'))
Set-Clock '2026-11-11T22:01:00Z'
Seed-History 'cycle.json' (B (New-CycleText 3 450.0 'measured'))
$dyE = Get-HistoryDiffView 'cycle.json' ((Rows 'cycle.json')[0].id)
Check ((Kinds $dyE.warnings) -ceq 'board_points_lost,z_timing_lost' -and $dyE.warnings[0].lost -eq 3 -and $dyE.warnings[1].becomes -ceq 'assumed') "(10b) cycle.json through the real files: a restore of the version with no touch points and an assumed Z timing names the 3 points and the measured Z timing it would take away"

# --- entity groups, 1 and 1.0 (finding 14) ---
$eg = @(
    @('tips.3.delta_mm', 'tips', '3', 'delta_mm'), @('packages.0603.thickness_mm', 'packages', '0603', 'thickness_mm'), @('feeders.12.x_mm', 'feeders', '12', 'x_mm'), @('nozzles.4.calibrated', 'nozzles', '4', 'calibrated'),
    @('components[R1].x_mm', 'components', 'R1', 'x_mm'), @('board.points[2].x_mm', 'board', '', 'points[2].x_mm'), @('z_timing.base_ms', 'z_timing', '', 'base_ms'), @('version', 'version', '', ''))
$badEg = @($eg | Where-Object { $e = Get-HistoryEntity ([string]$_[0]); $e.group -cne [string]$_[1] -or $e.id -cne [string]$_[2] -or $e.field -cne [string]$_[3] })
Check ($badEg.Count -eq 0) ("(10b) a path is named by its entity: tips and packages by number, feeders, nozzles, components by ref, a section by its name (" + $eg.Count + " cases)" + $(if ($badEg.Count) { " - WRONG: " + (($badEg | ForEach-Object { $_[0] }) -join ", ") } else { "" }))
$d = New-Case
Set-Clock '2026-11-11T22:00:00Z'
Seed-History 'cycle.json' (B (New-CycleText 0))
Seed-History 'cycle.json' (Edit-JsonBytes (New-CycleText 0) { param($o) $o | Add-Member -NotePropertyName tips -NotePropertyValue ([pscustomobject]@{ '2' = [pscustomobject]@{ delta_mm = 1.5; source = 'touch' } }) -Force })
$dtp = Get-HistoryDiffView 'cycle.json' ((Rows 'cycle.json')[0].id)
$tpc = @($dtp.changes | Where-Object { $_.group -ceq 'tips' -and $_.id -ceq '2' })
Check ($dtp.ok -and $tpc.Count -ge 1 -and @($tpc | Where-Object { $_.field -ceq 'delta_mm' -and $_.kind -ceq 'removed' }).Count -eq 1) "(10b) a tip delta in a cycle.json difference is a change of the group «tips», entity 2, field delta_mm"
$chn = Get-HistoryChanges (J '{"a":1,"b":2.50,"c":"1","d":true,"e":null}') (J '{"a":1.0,"b":2.5,"c":1,"d":1,"e":null}') 400
Check ($chn.total -eq 2 -and (@($chn.changes | ForEach-Object { $_.path }) -join ',') -ceq 'c,d' -and $chn.capped -eq $false) "(10b) 1 and 1.0 are one number, 2.50 and 2.5 too; a text «1» against the number 1, and true against 1, are changes"

# --- reads are bounded: a file too large to read value by value (finding 2) ---
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
$script:historyFactsCache = @{}
$hj = Hdir 'job.json'
[void][System.IO.Directory]::CreateDirectory($hj)
$limR = Get-HistoryLimits
Put (Join-Path $hj '20261101T000000000Z-a.json') (New-PadJobBytes ([int]$limR.read_max_bytes) 'a')
Put (Join-Path $hj '20261102T000000000Z-b.json') (New-PadJobBytes ([int]$limR.read_max_bytes + 1) 'b')
Put $jobFile (New-PadJobBytes 1000 'c')
$lb = Get-HistoryListView 'job.json'
$vbB = $lb.versions[0]; $vaA = $lb.versions[1]
Check ($lb.count -eq 2 -and $vbB.id -ceq '20261102T000000000Z-b' -and $vbB.read -eq $false -and $vbB.summary.skipped -eq $true -and $vbB.summary.readable -eq $false -and $vbB.sha256 -ceq '' -and $vbB.bytes -eq ([long]$limR.read_max_bytes + 1) -and $vaA.read -eq $true -and $vaA.readable -eq $true -and $vaA.sha256 -ceq (Sha (Get-Bytes (Join-Path $hj '20261101T000000000Z-a.json'))) -and $lb.unread -eq 1) "(10b) list: a version of exactly read_max_bytes (512 KiB) is read and counted, one byte more is NOT read (read false, summary.skipped, no hash, its size and time still listed), and the list says how many were left unread"
$dvB = Get-HistoryDiffView 'job.json' '20261102T000000000Z-b'
Check ($dvB.ok -and $dvB.validated -eq $false -and $dvB.too_large -eq $true -and $dvB.compared -eq $false -and $dvB.can_restore -eq $true -and $dvB.version.read -eq $false -and @($dvB.changes).Count -eq 0) "(10b) diff: a version over read_max_bytes is not parsed: validated false, too_large, not compared, and a restore is still offered (the restore runs the validators)"
$dvA = Get-HistoryDiffView 'job.json' '20261101T000000000Z-a'
Check ($dvA.ok -and $dvA.validated -eq $true -and $dvA.version.read -eq $true -and $dvA.too_large -eq $true -and $dvA.compared -eq $false) "(10b) diff: a version of exactly read_max_bytes is validated and read, but with the file now it is over max_diff_bytes together, so it is not compared value by value"
Put $jobFile (New-PadJobBytes ([int]$limR.read_max_bytes) 'c')
$lvE = Get-HistoryListView 'job.json'
Check ($lvE.current.exists -eq $true -and $lvE.current.skipped -eq $false -and $lvE.current.readable -eq $true -and -not $lvE.current.summary.skipped -and $lvE.current.bytes -eq [long]$limR.read_max_bytes) "(10b) a FILE NOW of exactly read_max_bytes is read and counted (the next check is one byte more)"
Put $jobFile (New-PadJobBytes ([int]$limR.read_max_bytes + 1) 'c')
$lv = Get-HistoryListView 'job.json'
$dvL = Get-HistoryDiffView 'job.json' '20261101T000000000Z-a'
Check ($lv.current.exists -eq $true -and $lv.current.skipped -eq $true -and $lv.current.readable -eq $false -and $lv.current.sha256 -cne '' -and $lv.current.summary.skipped -eq $true -and $dvL.ok -and $dvL.too_large -eq $true -and $dvL.expect -ceq (ShaOf $jobFile) -and $dvL.can_restore -eq $true) "(10b) a FILE NOW over read_max_bytes is shown by size, time and hash only (skipped, not «unreadable»), no comparison is made, and a restore is still offered against its revision"
$fv = Get-HistoryFilesView
Check ($fv.files[3].current.skipped -eq $true -and $fv.files[3].current.exists -eq $true -and $fv.files[3].current.bytes -eq ([long]$limR.read_max_bytes + 1)) "(10b) files: the same file is listed with its size and skipped"
# a big valid version is restored (the validators run at the restore), a big invalid one is refused there
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
$hj = Hdir 'job.json'
[void][System.IO.Directory]::CreateDirectory($hj)
$bigOk = New-PadJobBytes 600000 'a'
Put (Join-Path $hj '20261101T000000000Z-big.json') $bigOk
Put $jobFile (B (New-JobText 'now' 2))
$dvO = Get-HistoryDiffView 'job.json' '20261101T000000000Z-big'
$rsO = Invoke-HistoryRestore 'job.json' '20261101T000000000Z-big' $dvO.expect
Check ($dvO.validated -eq $false -and $dvO.can_restore -eq $true -and $rsO.ok -eq $true -and (Same-Bytes (Get-Bytes $jobFile) $bigOk)) "(10b) a 600 KB job version that is valid: the difference says validated false and can_restore true, and the restore (which validates) puts it back"
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
$hf = Hdir 'feeders.json'
[void][System.IO.Directory]::CreateDirectory($hf)
$bigBad = [byte[]]$enc.GetBytes('{"version":1,"feeders":{},"pad":"' + ('x' * 600000) + '"}')
Put (Join-Path $hf '20261101T000000000Z-bad.json') $bigBad
Put $feedersFile (B (New-FeedersText @{ 1 = @(1.5, 2.5) }))
$dvX = Get-HistoryDiffView 'feeders.json' '20261101T000000000Z-bad'
$tree0 = Snapshot-Tree $d $true
$rsX = Invoke-HistoryRestore 'feeders.json' '20261101T000000000Z-bad' $dvX.expect
Check ($dvX.validated -eq $false -and $dvX.can_restore -eq $true -and $rsX.ok -eq $false -and $rsX.code -ceq 'history_version_invalid' -and (Snapshot-Tree $d $true) -ceq $tree0) "(10b) a 600 KB feeders version the server would not load: offered by the difference (not validated there) and REFUSED by the restore with history_version_invalid, nothing written"

# --- the list reads a budget per call and remembers (finding 2) ---
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
$script:historyFactsCache = @{}
$hj = Hdir 'job.json'
[void][System.IO.Directory]::CreateDirectory($hj)
$b0 = [datetime]::new(2026, 11, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
for ($i = 0; $i -lt 15; $i++) { Put (Join-Path $hj ((ConvertTo-HistoryStamp $b0.AddMinutes($i)) + '-bulk.json')) (B (New-JobText 'big' 1500 (10.0 + $i))) }
Put $jobFile (B (New-JobText 'big' 1500 99.0))
$rowsBig = Rows 'job.json'
$expRead = 0; $spent = [long]0
foreach ($rw in $rowsBig) { if ($spent -gt 0 -and ($spent + [long]$rw.bytes) -gt [long]$limR.list_read_budget_bytes) { break }; $spent += [long]$rw.bytes; $expRead++ }
$l1 = Get-HistoryListView 'job.json'
$readFlags = @($l1.versions | ForEach-Object { [bool]$_.read })
$firstUnread = [Array]::IndexOf($readFlags, $false)
Check ($expRead -ge 2 -and $expRead -lt 15 -and @($readFlags | Where-Object { $_ }).Count -eq $expRead -and $firstUnread -eq $expRead -and $l1.unread -eq (15 - $expRead) -and $l1.count -eq 15 -and @($l1.versions).Count -eq 15) ("(10b) list: one call reads the NEWEST versions up to the budget (" + $expRead + " of 15 here, 512 KiB) and lists the older ones unread (" + (15 - $expRead) + "), all of them with their size and time")
$unreadRows = @($l1.versions | Where-Object { -not $_.read })
Check ($unreadRows.Count -eq (15 - $expRead) -and @($unreadRows | Where-Object { $_.summary.skipped -ne $true -or $_.sha256 -cne '' -or $_.readable -ne $false -or $_.same_as_current -ne $false -or $_.bytes -le 0 }).Count -eq 0) "(10b) ... an unread version has no counts, no hash, is not «readable» and is not claimed to be the file now, and still has its size"
Check ($script:historyFactsCache.Count -eq $expRead) "(10b) ... and what was read is remembered: the cache holds those versions and no others"
$l2 = Get-HistoryListView 'job.json'
Check ($l2.unread -eq 0 -and @($l2.versions | Where-Object { $_.read }).Count -eq 15 -and $script:historyFactsCache.Count -eq 15 -and @($l2.versions | Where-Object { $_.summary.parts -ne 1500 }).Count -eq 0) "(10b) a second call reads the rest (versions read once are not read again): none unread, every version counted (1500 parts)"
# a version file that changed (another size or another last-write time) is read again
$victim = (Rows 'job.json')[3]
$orig = Get-Bytes $victim.path
$tam = [byte[]]$orig.Clone()
$tam[[Array]::IndexOf($orig, [byte][char]'R')] = [byte][char]'Q'
Put $victim.path $tam
[System.IO.File]::SetLastWriteTimeUtc($victim.path, ([System.IO.File]::GetLastWriteTimeUtc($victim.path)).AddSeconds(7))
$l3 = Get-HistoryListView 'job.json'
$vv = @($l3.versions | Where-Object { $_.id -ceq $victim.id })[0]
Check ($vv.sha256 -ceq (Sha $tam) -and $vv.sha256 -cne (Sha $orig)) "(10b) the memory is keyed by path, size AND last-write time: a version file that was changed is read again, not answered from the memory"
$script:historyFactsCache = @{}
for ($i = 0; $i -lt 4005; $i++) { $script:historyFactsCache['k' + $i] = @{ sha256 = ''; readable = $false; summary = $null } }
Save-HistoryFacts $victim @{ sha256 = 'x'; readable = $false; summary = $null }
Check ($script:historyFactsCache.Count -eq 1) "(10b) the memory is bounded: past 4000 entries it starts again"
$script:historyFactsCache = @{}
# a version that exactly fills the budget is still read; the one after it is not
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
$script:historyFactsCache = @{}
$hj = Hdir 'job.json'
[void][System.IO.Directory]::CreateDirectory($hj)
$bgA = 300000; $bgB = [int]$limR.list_read_budget_bytes - $bgA
Put (Join-Path $hj '20261103T000000000Z-a.json') (New-PadJobBytes $bgA 'a')
Put (Join-Path $hj '20261102T000000000Z-b.json') (New-PadJobBytes $bgB 'b')
Put (Join-Path $hj '20261101T000000000Z-c.json') (New-PadJobBytes 1000 'c')
Put $jobFile (B (New-JobText 'now' 2))
$lx = Get-HistoryListView 'job.json'
Check ($lx.count -eq 3 -and $lx.versions[0].read -eq $true -and $lx.versions[1].read -eq $true -and $lx.versions[1].bytes -eq [long]$bgB -and ($lx.versions[0].bytes + $lx.versions[1].bytes) -eq [long]$limR.list_read_budget_bytes -and $lx.versions[2].read -eq $false -and $lx.unread -eq 1) "(10b) list: two versions that together fill the budget exactly (512 KiB) are both read; the third, which would pass it by a byte, is left unread"
$script:historyFactsCache = @{}

# --- the difference at its limits (finding 2, 14) ---
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
$hj = Hdir 'job.json'
[void][System.IO.Directory]::CreateDirectory($hj)
Put $jobFile (New-PadJobBytes 131072 'c')
Put (Join-Path $hj '20261101T000000000Z-a.json') (New-PadJobBytes 131072 'a')
Put (Join-Path $hj '20261102T000000000Z-b.json') (New-PadJobBytes 131073 'b')
$dAt = Get-HistoryDiffView 'job.json' '20261101T000000000Z-a'
$dOver = Get-HistoryDiffView 'job.json' '20261102T000000000Z-b'
Check ([int]$limR.max_diff_bytes -eq 262144 -and $dAt.compared -eq $true -and $dAt.too_large -eq $false -and $dAt.total_changes -eq 1 -and $dOver.compared -eq $false -and $dOver.too_large -eq $true -and $dOver.total_changes -eq 0) "(10b) two files of exactly max_diff_bytes (256 KiB) together are compared (1 change), one byte more and they are not (too_large)"
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
$hj = Hdir 'job.json'
[void][System.IO.Directory]::CreateDirectory($hj)
Put $jobFile (New-NumsBytes 6000)
Put (Join-Path $hj '20261101T000000000Z-a.json') (New-NumsBytes 6000 7)
Put (Join-Path $hj '20261102T000000000Z-b.json') (New-NumsBytes 6001)
$dLa = Get-HistoryDiffView 'job.json' '20261101T000000000Z-a'
$dLb = Get-HistoryDiffView 'job.json' '20261102T000000000Z-b'
Check ([int]$limR.max_diff_leaves -eq 6000 -and $dLa.compared -eq $true -and $dLa.too_large -eq $false -and $dLa.total_changes -eq 1 -and $dLb.compared -eq $false -and $dLb.too_large -eq $true -and $dLb.total_changes -eq 0 -and @($dLb.changes).Count -eq 0 -and @($dLb.warnings).Count -eq 0 -and $dLb.can_restore -eq $true) "(10b) a document of exactly max_diff_leaves (6000) values is compared (1 change), one with 6001 is not (too_large, no half comparison, no changes, no warnings) and its restore is still offered"
$capSt = @{ capped = $false }
$capOut = [ordered]@{}
Add-HistoryLeaves (J '{"v":[1,2,3,4,5]}') "" $capOut 0 3 $capSt
Check ($capSt.capped -eq $true -and $capOut.Count -eq 3) "(10b) Add-HistoryLeaves stops at the cap and says so (3 of 5 values, capped)"
$deepTxt = ('{"a":' * 30) + '1' + ('}' * 30)
$deepOut = [ordered]@{}
$deepObj = $null
try { $deepObj = ConvertFrom-Json -InputObject $deepTxt -Depth 100 } catch { $deepObj = $null }
if ($null -ne $deepObj) { Add-HistoryLeaves $deepObj "" $deepOut 0 }
Check ($null -eq $deepObj -or ($deepOut.Count -eq 1 -and @($deepOut.Values)[0].t -ceq 'deep')) "(10b) a document nested deeper than 24 levels is one «deep» value (its text), not a walk that never ends"

# --- a route that throws is answered, never thrown into the main loop (finding 3) ---
$d = New-Case
Set-Clock '2026-11-11T23:00:00Z'
Put $feedersFile (B (New-FeedersText @{ 1 = @(1.5, 2.5) }))
[void](Add-HistoryCopy $feedersFile 'seed')
Put $feedersFile (B (New-FeedersText @{ 1 = @(1.5, 2.5); 2 = @(3.5, 4.5) }))
$vidT = (Rows 'feeders.json')[0].id
$throwCases = @(
    @{ fn = 'Get-HistoryFilesView'; route = '/api/history/files'; url = '/api/history/files' },
    @{ fn = 'Get-HistoryListView'; route = '/api/history/list'; url = '/api/history/list?file=feeders.json' },
    @{ fn = 'Get-HistoryDiffView'; route = '/api/history/diff'; url = ('/api/history/diff?file=feeders.json&version=' + $vidT) },
    @{ fn = 'Get-HistoryExportView'; route = '/api/history/export'; url = '/api/history/export' },
    @{ fn = 'Invoke-HistoryRestore'; route = '/api/history/restore'; url = ('/api/history/restore?file=feeders.json&version=' + $vidT + '&expect=' + (ShaOf $feedersFile)) })
foreach ($tc in $throwCases) {
    Set-Item -Path ('function:' + $tc.fn) -Value { throw "boom (test)" }
    $escaped = $false
    try { Invoke-Handler (Get-RouteBody $tc.route) $tc.url } catch { $escaped = $true }
    $gotRef = $script:refusal; $gotSent = $script:sent
    . ([scriptblock]::Create((Get-FnText $tc.fn)))
    Check ((-not $escaped) -and $null -eq $gotSent -and $gotRef.code -ceq 'history_internal_error' -and $gotRef.text -like '*boom (test)*') ("(10b) " + $tc.route + ": a handler whose function THROWS is answered history_internal_error with the reason, and nothing escapes into the main loop (whose catch would stop a paused run)")
}
Invoke-Handler (Get-RouteBody '/api/history/files') '/api/history/files'
Check ($script:sent.kind -ceq 'history_files') "(10b) and the real functions are back (the files view answers again)"

# --- two files of one length are two versions (finding 8) ---
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
$sameLen = @((B (New-FeedersText @{ 1 = @(100.5, 50.25) })), (B (New-FeedersText @{ 1 = @(101.5, 50.25) })), (B (New-FeedersText @{ 1 = @(102.5, 50.25) })))
Check ($sameLen[0].Length -eq $sameLen[1].Length -and $sameLen[1].Length -eq $sameLen[2].Length -and (Sha $sameLen[0]) -cne (Sha $sameLen[1])) "(10b) the fixtures: three feeders files of ONE length that differ in one digit"
Put $feedersFile $sameLen[0]
$q1 = Add-HistoryCopy $feedersFile 'a'
Put $feedersFile $sameLen[1]
Set-Clock '2026-11-11T08:00:01Z'
$q2 = Add-HistoryCopy $feedersFile 'b'
Put $feedersFile $sameLen[2]
Set-Clock '2026-11-11T08:00:02Z'
$q3 = Add-HistoryCopy $feedersFile 'c'
$q3b = Add-HistoryCopy $feedersFile 'c2'
$rowsS = Rows 'feeders.json'
Check ($q1.copied -and $q2.copied -and $q3.copied -and -not $q3b.copied -and $q3b.skipped -ceq 'same_as_newest' -and $q3b.id -ceq $q3.id -and $rowsS.Count -eq 3 -and (Same-Bytes (Get-Bytes $rowsS[0].path) $sameLen[2]) -and (Same-Bytes (Get-Bytes $rowsS[1].path) $sameLen[1]) -and (Same-Bytes (Get-Bytes $rowsS[2].path) $sameLen[0])) "(10b) the copy compares CONTENT, not size: three files of one length give three copies, each with its own bytes, and only identical bytes are «same_as_newest»"
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
$ob = @((J (New-FeedersText @{ 1 = @(100.5, 50.25) })), (J (New-FeedersText @{ 1 = @(101.5, 50.25) })), (J (New-FeedersText @{ 1 = @(102.5, 50.25) })))
[void](Save-CycleFile $feedersFile $ob[0] "w1")
$bw1 = Get-Bytes $feedersFile
Set-Clock '2026-11-11T08:00:01Z'
[void](Save-CycleFile $feedersFile $ob[1] "w2")
$bw2 = Get-Bytes $feedersFile
Set-Clock '2026-11-11T08:00:02Z'
[void](Save-CycleFile $feedersFile $ob[2] "w3")
$bw3 = Get-Bytes $feedersFile
$rowsW = Rows 'feeders.json'
Check ($bw1.Length -eq $bw2.Length -and $bw2.Length -eq $bw3.Length -and $rowsW.Count -eq 2 -and (Same-Bytes (Get-Bytes $rowsW[0].path) $bw2) -and (Same-Bytes (Get-Bytes $rowsW[1].path) $bw1) -and $rowsW[0].reason -ceq 'w3' -and $rowsW[1].reason -ceq 'w2') "(10b) through the real writer: a feeder re-taught three times to equal-length files keeps the file as it was before each of the two replacing writes"

# --- a copy that is cut short is refused (finding 12) ---
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
Put $feedersFile $feedersA
$script:historyBeforeSwap = { param($t, $f) if ([string]$f -like '*data-history*') { [System.IO.File]::WriteAllBytes([string]$t, [byte[]](0x7B)) } }
$rT = Add-HistoryCopy $feedersFile 'trunc'
$script:historyBeforeSwap = $null
Check ((-not $rT.ok) -and $rT.code -ceq 'history_copy_failed' -and $rT.why -like '*does not have the size of the file*' -and $rT.why -like '*nothing was written*' -and (Rows 'feeders.json').Count -eq 0 -and (Same-Bytes (Get-Bytes $feedersFile) $feedersA) -and (Count-Tmp $d) -eq 0) "(10b) a copy that lands with fewer bytes than the file (cut short by a short write or a lock) is removed and refused: history_copy_failed, no version is kept, the file is untouched"
$script:historyBeforeSwap = { param($t, $f) if ([string]$f -like '*data-history*') { [System.IO.File]::WriteAllBytes([string]$t, [byte[]](0x7B)) } }
$objTr = J (New-FeedersText @{ 1 = @(1.5, 2.5); 2 = @(3.5, 4.5) })
$wTr = Save-CycleFile $feedersFile $objTr "trunc-write"
$script:historyBeforeSwap = $null
Check ($wTr -like 'History copy failed*' -and (Same-Bytes (Get-Bytes $feedersFile) $feedersA)) "(10b) and the writer then refuses the write (History copy failed...), the file as it was"

# --- the loaders per kind, and a version that cannot be read (finding 13) ---
$d = New-Case
$lp = @(
    @{ key = 'feeders.json'; good = (B (New-FeedersText @{ 1 = @(1.5, 2.5) })) }, @{ key = 'cycle.json'; good = (B (New-CycleText 1)) },
    @{ key = $CK; good = (B (New-CalibText @(3) 0.5)) }, @{ key = 'job.json'; good = (B (New-JobText 'a' 2)) })
foreach ($c in $lp) {
    $t = Resolve-HistoryTarget ([string]$c.key)
    Put ([string]$t.live) ([byte[]]$c.good)
    $okP = Get-HistoryLiveProblem $t
    Put ([string]$t.live) (B '{ torn')
    $badP = Get-HistoryLiveProblem $t
    Check ([string]$okP -ceq '' -and [string]$badP -cne '') ("(10b) " + $c.key + ": the read-back asks the real loader: a good file has no problem, a torn one gives the loader's sentence (" + $badP + ")")
}
$tm = Resolve-HistoryTarget $CK
Remove-Item -LiteralPath ([string]$tm.live) -Force
$tj = Resolve-HistoryTarget 'job.json'
Remove-Item -LiteralPath ([string]$tj.live) -Force
Check ((Get-HistoryLiveProblem $tm) -cne '' -and (Get-HistoryLiveProblem $tj) -cne '') "(10b) ... and a calibration or a job that is not there is a problem of the read-back (a restore that left no file is put back)"
$d = New-Case
Set-Clock '2026-11-11T08:00:00Z'
Put $feedersFile (B (New-FeedersText @{ 1 = @(1.5, 2.5) }))
[void](Add-HistoryCopy $feedersFile 'seed')
Put $feedersFile (B (New-FeedersText @{ 1 = @(1.5, 2.5); 2 = @(3.5, 4.5) }))
$rowU = (Rows 'feeders.json')[0]
$liveU = ShaOf $feedersFile
$lockFs = [System.IO.FileStream]::new([string]$rowU.path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
try {
    $dvU = Get-HistoryDiffView 'feeders.json' $rowU.id
    $j0 = $script:jlog.Count
    $rsU = Invoke-HistoryRestore 'feeders.json' $rowU.id $liveU
    Check ($dvU.ok -eq $false -and $dvU.code -ceq 'history_version_unreadable' -and $rsU.ok -eq $false -and $rsU.code -ceq 'history_version_unreadable' -and $rsU.written -eq $false -and (ShaOf $feedersFile) -ceq $liveU -and $script:jlog.Count -eq $j0 -and (Rows 'feeders.json').Count -eq 1) "(10b) a version that cannot be read (locked by another program) is refused by the difference and by the restore with history_version_unreadable: nothing written, nothing journalled, no snapshot made"
} finally { $lockFs.Dispose() }

# --- the limit of jobs, on both sides (finding 14) ---
$d = New-Case
Set-Clock '2026-11-11T18:00:00Z'
[void](Save-JobNamed 'gone' (B (New-JobText 'a' 1)) $false)
[void](Save-JobNamed 'gone' (B (New-JobText 'a' 2)) $true)
[void](Remove-JobNamed 'gone')
for ($i = 1; $i -le 199; $i++) { PutText (Join-Path $jobsDir ('n' + $i.ToString('000') + '.json')) '{}' }
$vG = (Rows 'jobs/gone')[0]
$rsG = Invoke-HistoryRestore 'jobs/gone' $vG.id 'none'
Check ($rsG.ok -eq $true -and $rsG.written -eq $true -and @(Get-JobNames).Count -eq 200) ("(10b) with 199 saved jobs a deleted job is restored (the 200th): the limit refuses only when 200 are already there" + $(if (-not $rsG.ok) { " - " + $rsG.code } else { "" }))

# --- the source stays free of what 5.1 was not available to try (finding 7) ---
$rowsCode = (((Get-FnAst 'Get-HistoryRows').Extent.Text -split "`n") | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n"
Check (-not $rowsCode.Contains('[Array]::Sort') -and $rowsCode.Contains('Sort-Object -Property stamp, id -Descending')) "(10b) the version list is ordered with Sort-Object on the stamp and the id (the overload [Array]::Sort with a comparer was never used by this server, and Windows PowerShell 5.1 was not available to try it)"

# =============================== (10c) the page's Persian names are tied to the server's (fix round, findings 11 and 20) ===============================
# The reasons the server can write into a copy's name and the field names it writes into the four files are DERIVED from its own syntax tree and its own default builders, and each
# must have a Persian name in the page (HIST_REASON_FA, and HIST_FIELD_FA / HIST_SECTION_FA / HIST_GROUP_FA in webui/index.html), which is read as text here. A route that writes a file
# whose history is kept, or a field a writer sets, that has no Persian name fails here until the page has one, instead of showing snake_case in the card.
$pageText = [System.IO.File]::ReadAllText((Join-Path $Root 'webui/index.html'))
function Get-PageTableKeys([string]$tableName) {
    $i = $pageText.IndexOf('const ' + $tableName + ' = {')
    if ($i -lt 0) { return @() }
    $j = $pageText.IndexOf("`n};", $i)
    $body = $pageText.Substring($i, $j - $i)
    $keys = New-Object System.Collections.Generic.List[string]
    foreach ($m in [regex]::Matches($body, "(?:^|[,{\s])('?)([A-Za-z_][A-Za-z0-9_\-]*)\1\s*:\s*'")) { [void]$keys.Add($m.Groups[2].Value) }
    return @($keys.ToArray())
}
$pageReasons = @(Get-PageTableKeys 'HIST_REASON_FA')
$pageNames = @((Get-PageTableKeys 'HIST_FIELD_FA') + (Get-PageTableKeys 'HIST_SECTION_FA') + (Get-PageTableKeys 'HIST_GROUP_FA'))
Check ($pageReasons.Count -ge 20 -and $pageNames.Count -ge 80) ("(10c) the page's tables were read: " + $pageReasons.Count + " reasons and " + $pageNames.Count + " field, section and group names")

# (a) The reasons. A route that calls a writer of a file whose history is kept (directly or through the functions that call one) names the copy after the route; four reasons are given
# explicitly. The functions that pass their own reason, or write a file with no history, are excluded by name.
$cmdAst = [System.Management.Automation.Language.CommandAst]
$fnDefs = @{}
foreach ($src in @($srv.server, $srv.cycle)) {
    $a = [System.Management.Automation.Language.Parser]::ParseInput($src.text, [ref]$null, [ref]$null)
    foreach ($fd in $a.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
        $fnDefs[[string]$fd.Name] = @($fd.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { [string]$_.GetCommandName() } | Where-Object { $_ })
    }
}
$histRoots = @('Save-CycleFile', 'Write-CalibFile', 'Save-JobWorking', 'Save-JobNamed')
$ownReason = @('Invoke-FrameCheck', 'Set-RunFirstDone', 'Invoke-HistoryRestore', 'Remove-JobNamed')   # frame-checks.json keeps no history; the others give their own reason (run-first-done, restore-/before-restore-, deleted)
$writerFns = New-Object 'System.Collections.Generic.HashSet[string]'
foreach ($r in $histRoots) { [void]$writerFns.Add($r) }
do {
    $grew = $false
    foreach ($k in @($fnDefs.Keys)) {
        if ($writerFns.Contains($k) -or ($ownReason -contains $k)) { continue }
        foreach ($c in $fnDefs[$k]) { if ($writerFns.Contains($c) -and -not ($ownReason -contains $c)) { [void]$writerFns.Add($k); $grew = $true; break } }
    }
} while ($grew)
$derivedReasons = New-Object 'System.Collections.Generic.HashSet[string]'
$routeNames = New-Object System.Collections.Generic.List[string]
$ifsAll = @($srvAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and [regex]::IsMatch($n.Clauses[0].Item1.Extent.Text, '^\$urlPath -eq "/api/') }, $true))
foreach ($ifa in $ifsAll) {
    $route = [regex]::Match($ifa.Clauses[0].Item1.Extent.Text, '^\$urlPath -eq "(/[^"]+)"').Groups[1].Value
    if ($route -ceq '/api/history/restore') { continue }
    $calls = @($ifa.Clauses[0].Item2.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { [string]$_.GetCommandName() })
    $hit = $false
    foreach ($c in $calls) { if ($writerFns.Contains($c)) { $hit = $true; break } }
    if ($hit) { [void]$derivedReasons.Add((ConvertTo-HistoryReason $route)); [void]$routeNames.Add($route) }
}
# the reasons a writer is GIVEN (kebab-case text constants among the arguments of a call to a writer or to the copy)
$explicitNames = New-Object System.Collections.Generic.List[string]
foreach ($src in @($srv.server, $srv.cycle)) {
    $a = [System.Management.Automation.Language.Parser]::ParseInput($src.text, [ref]$null, [ref]$null)
    foreach ($c in $a.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and (@('Save-CycleFile', 'Save-JobWorking', 'Add-HistoryCopy', 'Write-CalibFile') -contains $n.GetCommandName()) }, $true)) {
        foreach ($sc in $c.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true)) {
            if ([regex]::IsMatch([string]$sc.Value, '^([a-z]+(-[a-z0-9]+)+|deleted)$')) { [void]$derivedReasons.Add([string]$sc.Value); [void]$explicitNames.Add([string]$sc.Value) }
        }
    }
}
$needReasons = @($derivedReasons | Sort-Object)
Check (($needReasons -contains 'api-feeder-teach') -and ($needReasons -contains 'api-cycle-set') -and ($needReasons -contains 'api-calibration-save') -and ($needReasons -contains 'api-calibration-get') -and ($needReasons -contains 'api-jobs-load') -and ($needReasons -contains 'api-job-save-auto') -and ($needReasons -contains 'deleted') -and ($needReasons -contains 'run-first-done') -and $routeNames.Count -ge 18) ("(10c) the reasons the server can write were derived from its syntax tree (" + $needReasons.Count + ", from " + $routeNames.Count + " routes and the explicit ones " + ((@($explicitNames | Sort-Object -Unique)) -join ",") + "): " + ($needReasons -join ", "))
$noReason = @($needReasons | Where-Object { $pageReasons -cnotcontains $_ })
Check ($noReason.Count -eq 0) ("(10c) every reason the server can write has a Persian name in the page (HIST_REASON_FA)" + $(if ($noReason.Count -gt 0) { ": MISSING " + ($noReason -join ", ") } else { "" }))
# and the page keeps no name for a reason that exists nowhere (a name left behind by a rename), apart from the one the server falls back to
$stale = @($pageReasons | Where-Object { $needReasons -cnotcontains $_ -and $_ -cne 'write' })
Check ($stale.Count -eq 0) ("(10c) the page names no reason the server cannot write" + $(if ($stale.Count -gt 0) { ": STALE " + ($stale -join ", ") } else { "" }))

# (b) The fields. The leaf names of the server's own default builders, and the keys of the records its writers build (the hashtable on the right of an assignment in the writer).
$names = New-Object 'System.Collections.Generic.HashSet[string]'
function Add-NameLeaves($node, [int]$depth) {
    if ($null -eq $node -or $depth -gt 6) { return }
    $props = @()
    if ($node -is [System.Collections.IDictionary]) { foreach ($k in $node.Keys) { $props += ,@([string]$k, $node[$k]) } }
    elseif ($node -is [System.Management.Automation.PSCustomObject]) { foreach ($p in $node.PSObject.Properties) { $props += ,@([string]$p.Name, $p.Value) } }
    else { return }
    foreach ($kv in $props) {
        if (-not [regex]::IsMatch($kv[0], '^[0-9]+$')) { [void]$names.Add($kv[0]) }
        Add-NameLeaves $kv[1] ($depth + 1)
    }
}
Add-NameLeaves (New-FeederRecord) 0
Add-NameLeaves (New-CycleDefaults) 0
$rhsFns = @('Invoke-BoardTouch', 'Invoke-RejectSetHere', 'Invoke-TipSet', 'Invoke-PackageSet')
foreach ($fn in $rhsFns) {
    foreach ($a in (Get-FnAst $fn).FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true)) {
        foreach ($h in $a.Right.FindAll({ param($n) $n -is [System.Management.Automation.Language.HashtableAst] }, $true)) { foreach ($kv in $h.KeyValuePairs) { [void]$names.Add($kv.Item1.Extent.Text) } }
    }
}
foreach ($rt in @('/api/calibration/get', '/api/calibration/apply-offsets')) {
    foreach ($ifa in @(Get-RouteIfs $rt)) {
        foreach ($a in $ifa.Clauses[0].Item2.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and [regex]::IsMatch($n.Left.Extent.Text, '^(\$nozzlesObj\[|\$set$)') }, $true)) {
            foreach ($h in $a.Right.FindAll({ param($n) $n -is [System.Management.Automation.Language.HashtableAst] }, $true)) { foreach ($kv in $h.KeyValuePairs) { [void]$names.Add($kv.Item1.Extent.Text) } }
        }
    }
}
$needNames = @($names | Sort-Object)
Check ($needNames.Count -ge 60 -and ($needNames -contains 'xy_source') -and ($needNames -contains 'pocket_angle_deg') -and ($needNames -contains 'ms_per_mm') -and ($needNames -contains 'drop_depth_mm') -and ($needNames -contains 'certified_0201') -and ($needNames -contains 'offset_source')) ("(10c) the field names the server writes were derived (" + $needNames.Count + "): " + ($needNames -join ", "))
$noName = @($needNames | Where-Object { $pageNames -cnotcontains $_ })
Check ($noName.Count -eq 0) ("(10c) every field, section and group name the server writes has a Persian name in the page (HIST_FIELD_FA, HIST_SECTION_FA, HIST_GROUP_FA)" + $(if ($noName.Count -gt 0) { ": MISSING " + ($noName -join ", ") } else { "" }))

# ---- (11) the end: nothing outside the temporary folder was touched, and the files keep the encoding the server needs ----------------------------------------------------------------
Check ((Get-TreeSnap $rootHist) -ceq $rootHistBefore) ("(11) the real data-history folder beside the server is exactly as this test found it (" + $rootHistBefore + "): every case ran in a temporary folder of its own")
function Get-FileHead([string]$path) { $fs = [System.IO.File]::OpenRead($path); try { $b = New-Object byte[] 3; $n = $fs.Read($b, 0, 3); return ,$b } finally { $fs.Dispose() } }
foreach ($ef in @((Join-Path $Root 'webui-server.ps1'), (Join-Path $Root 'cycle.ps1'), $PSCommandPath)) {
    $head = Get-FileHead $ef
    $all = [System.IO.File]::ReadAllBytes($ef)
    $hasCr = ([Array]::IndexOf($all, [byte]13) -ge 0)
    Check ($head[0] -eq 0xEF -and $head[1] -eq 0xBB -and $head[2] -eq 0xBF -and -not $hasCr) ("(11) " + [System.IO.Path]::GetFileName($ef) + " keeps its byte-order mark and its LF line ends (Windows PowerShell 5.1 reads a script without the mark in the ANSI code page, which would garble every Persian text)")
}
$gi = ""
if ([System.IO.File]::Exists((Join-Path $Root '.gitignore'))) { $gi = [System.IO.File]::ReadAllText((Join-Path $Root '.gitignore')) }
Check ([regex]::IsMatch($gi, '(?m)^/data-history/\s*$')) "(11) .gitignore keeps the history out of the source (machine data: the positions the operator taught)"

} finally {
    Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
}
"checks: $total"
"failures: $fails"
if ($fails -gt 0) { exit 1 }
