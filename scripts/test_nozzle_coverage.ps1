# Offline test of the nozzle coverage table (S3, 2026-11-11): a READ-ONLY "nozzle x feeder" table, and the same for the loaded job's parts, that says where
# the gantry would have to stand for every fitted nozzle's TIP to be over every taught feeder (and over every part's pick and place point), with the soft-limit
# margin, the owner's declared pairs and the provenance of every number. cycle.ps1 holds it (Get-NozzleCoverage, Get-NozzleCoverageFor, Get-RunCalibrationView)
# and GET / POST /api/nozzle/coverage in webui-server.ps1 answers it. It sends nothing, writes nothing, journals nothing that moves and asks no ZMC. docs/CYCLE-DATA.md
# ("The nozzle coverage table") has the answer's fields and the codes.
#
# It loads the REAL code with scripts/lib/load_server.ps1 (every top-level function of webui-server.ps1 and cycle.ps1) and the REAL state the table reads ($cal,
# $headCfg, $nozzleLetters, $cycleFeederCount). The files it reads (nozzle-calibration.json, feeders.json) are REAL files in a temp folder of this test's own, read by the
# server's own readers, so a fixture the server would refuse is refused here too. The hardware is simulated: the senders are recorders that must never be called.
#
#   (0)  the files: cycle.ps1 is functions only, UTF-8 with a BOM and LF, and holds the coverage code ABOVE the executor marker (the validator half); it names no
#        command that sends, moves, stops, sleeps or writes; the route is found by the parser, runs only behind a Get-Command guard and names no sync, no ZMC, no sender;
#   (1)  ONE implementation: the table's leg is Get-RunGantryPoint and Test-RunInLimits, the calibration is read by Get-RunCalibrationView (which the run check reads with too),
#        the datum rule is Test-RunOtherDatum and the declared pairs are Find-RunDeclaredReach - by the parser, and by behaviour (a changed Get-RunGantryPoint changes the table);
#   (2)  the codes: every blank reason, offset state, datum state, top_link source kind, agreement, direction and state the answer can carry is in Get-CoverageCodes, and
#        every one of them is produced by a fixture below (the list of codes is the list of fixtures);
#   (3)  the base world: 8 nozzles x 80 feeders = 640 cells, each equal to an INDEPENDENT hand arithmetic (the oracle below), the hand-checked G of four nozzles, the margins
#        and the nearest limit named, the counts and the per-nozzle summary add up;
#   (4)  provenance: a reference nozzle (nozzle 1, 0 and 0, whatever its calibrated flag), a measured one (calibrated), a factory one (not calibrated); a hand-edited nozzle 1 is not
#        the reference; top_link's source kinds, and top_link has NO measured flag;
#   (5)  why a cell is blank: one fixture per reason (calibration unreadable / missing / old frame, no top_link, no offset for one nozzle, feeders.json unreadable, a pocket not
#        taught), and what each leaves answerable;
#   (6)  the owner's declared pairs: declared whatever the arithmetic says (taught or not, calibration or not), with the arithmetic's agreement beside it (agrees, other,
#        disagrees, unknown);
#   (7)  the limit edge: a G exactly ON a limit is inside with margin 0 (never -0), a micron past is outside with margin -0.001, on all four limits; rounding comes before the
#        comparison; a tie between two limits names the first in a fixed order;
#   (8)  the datum: a feeder taught under another datum is taught_old_datum with the run check's own rule (two switch_home datums are one frame), no datum in force compares nothing;
#   (9)  the nozzle-order block: ascending, descending, mixed with its crossings, one nozzle, none, the owner's declared reach for and against, an unplaced nozzle;
#  (10)  the job: the plan is the run check's own format (the page's fixture is accepted, a gantry field is refused), every part has a pick and a place leg that equal the run
#        check's own positions for the same plan, bottom-side, unfitted and untaught parts are blank with their reason, a declared pair is declared, the rows are bounded and
#        the counts are not;
#  (11)  the route: GET and POST, a body that is not a plan is refused with coverage_body, an invalid plan with coverage_plan_invalid, a missing cycle.ps1 with coverage_unavailable,
#        a throw with coverage_failed (journalled as an exception, busyWhat restored), a STOP at every poll point with coverage_stopped; no refusal goes through Send-Refusal;
#  (12)  nothing is sent: no sender, no stop, no ZMC command at all, no Sync-Hardware-State, no file written or touched, the machine state unchanged, nothing journalled;
#  (13)  the answer survives Send-Json's depth, arrays keep their shape at one element and at none, no number is -0; the same under the fa-IR culture; the golden answer
#        (scripts/fixtures/nozzle_coverage_answer.json) is exactly what the server makes for the base world, and is what the page test is fed.
#
# WARNING None of this is a safety function. A green run says the table computes what it is written to compute, against fixtures; it says nothing about where a tip really
# is. Every position in it is a PREDICTION. The standing residuals are unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM)
# and no guard interlock; no controller or drive enforces a travel limit (the soft limits the table uses live only in the server); racking (Y1 against Y2) is undetected; the
# vendor boards acknowledge nothing; and no software stop is proven to reach the head board's Z lifts (the effect of 106r is unproven). Not verified here: Windows PowerShell
# 5.1, and anything on the machine.
#
#   pwsh -NoProfile -File scripts/test_nozzle_coverage.ps1 [-WriteFixture]
#   (on the machine PC: powershell.exe -NoProfile -File scripts\test_nozzle_coverage.ps1)
param([string]$Root = (Join-Path $PSScriptRoot ".."), [switch]$WriteFixture)
$ErrorActionPreference = 'Stop'
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
[System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')

$fails = 0
$total = 0
function Check([bool]$ok, [string]$what) {
    $script:total++
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')

# =====================================================================================================================
# (0) the files
# =====================================================================================================================
$srv = Open-ServerSource -Root $Root
Check ($srv.server.errors.Count -eq 0) "(0) webui-server.ps1 parses"
Check ($srv.cycle.errors.Count -eq 0) "(0) cycle.ps1 parses"
$cycleBytes = [System.IO.File]::ReadAllBytes($srv.cycle.path)
Check ($cycleBytes.Length -ge 3 -and $cycleBytes[0] -eq 0xEF -and $cycleBytes[1] -eq 0xBB -and $cycleBytes[2] -eq 0xBF) "(0) cycle.ps1 is saved UTF-8 with a BOM"
Check ([array]::IndexOf($cycleBytes, [byte]13) -lt 0) "(0) cycle.ps1 has LF line endings, no CR"
$serverBytes = [System.IO.File]::ReadAllBytes($srv.server.path)
Check ($serverBytes[0] -eq 0xEF -and $serverBytes[1] -eq 0xBB -and $serverBytes[2] -eq 0xBF -and [array]::IndexOf($serverBytes, [byte]13) -lt 0) "(0) webui-server.ps1 is saved UTF-8 with a BOM and LF"
$ownBytes = [System.IO.File]::ReadAllBytes($PSCommandPath)
Check ($ownBytes[0] -eq 0xEF -and $ownBytes[1] -eq 0xBB -and $ownBytes[2] -eq 0xBF -and [array]::IndexOf($ownBytes, [byte]13) -lt 0) "(0) this test is saved UTF-8 with a BOM and LF, as a PowerShell 5.1 file with Persian or typographic text needs"
$nonFn = @(Get-ServerNonFunctionStatements $srv 'cycle')
Check ($nonFn.Count -eq 0) ("(0) cycle.ps1 holds top-level functions only (found " + $nonFn.Count + " other statements)")
$dupError = ""
try { [void](Get-ServerFunctionAsts $srv) } catch { $dupError = $_.Exception.Message }
Check ($dupError -eq "") ("(0) no function is defined at the top level of both files (" + $dupError + ")")
$covFns = @('Get-CoverageCodes', 'Get-CoverageLimits', 'Get-CoverageFacts', 'Get-CoverageMargin', 'Get-CoverageLeg', 'Limit-CoverageText', 'Get-CoverageAgreement', 'New-CoverageStoppedAnswer',
    'Get-CoverageOrder', 'Get-NozzleCoverage', 'Get-NozzleCoverageFor', 'Get-RunCalibrationView')
$cycleFns = @(Get-ServerFunctionNames $srv 'cycle')
foreach ($need in $covFns) { Check ($cycleFns -contains $need) "(0) cycle.ps1 defines $need" }
$execMarker = '# === RUN EXECUTOR BEGIN'
$markerAt = $srv.cycle.text.IndexOf($execMarker, [System.StringComparison]::Ordinal)
$allFnAsts = Get-ServerFunctionAsts $srv
function Get-FnAst([string]$name) { if ($script:allFnAsts.ContainsKey($name)) { return $script:allFnAsts[$name].ast }; return $null }
$belowMarker = New-Object System.Collections.ArrayList
foreach ($n in $covFns) { $a = Get-FnAst $n; if ($null -eq $a -or [int]$a.Extent.StartOffset -gt $markerAt) { [void]$belowMarker.Add($n) } }
Check ($markerAt -gt 0 -and $belowMarker.Count -eq 0) ("(0) every coverage function is ABOVE the RUN EXECUTOR marker, in the half of cycle.ps1 that reads and computes and that scripts/test_run_plan.ps1 holds to its forbidden-command list" + $(if ($belowMarker.Count -gt 0) { " - not: " + ($belowMarker -join ", ") } else { "" }))
$forbidden = @('Send-Head-Udp', 'Send-Gantry-Udp', 'Zmc-Exec', 'Read-ZmcInteger', 'Start-GantryMoveTo', 'Move-NozzleZ', 'Move-NozzleR', 'Invoke-Stop', 'Enter-SafeState',
    'Write-JsonAtomic', 'Save-CycleFile', 'Write-CalibFile', 'Set-Content', 'Add-Content', 'Out-File', 'Remove-Item', 'New-Item', 'Copy-Item', 'Move-Item',
    'Invoke-HeadPingNow', 'Start-HeadPing', 'Update-HeadPing', 'Start-Process', 'Invoke-WebRequest', 'Invoke-RestMethod', 'Start-Sleep', 'Start-Job',
    'Write-Journal', 'Write-JournalException', 'Set-Datum', 'Invoke-Arm', 'Set-NozzleVacuum', 'Add-FeederStroke', 'Clear-FeederQueue', 'Sync-Hardware-State',
    'Get-GantryReadyProblem', 'Get-GantryOffTargetRefusal', 'Get-RunPlanHeadProblem', 'Test-StopRequested')
$usedForbidden = New-Object System.Collections.ArrayList
foreach ($n in $covFns) {
    $a = Get-FnAst $n
    if ($null -eq $a) { continue }
    foreach ($cmd in @($a.FindAll({ param($x) $x -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ } | Sort-Object -Unique)) {
        if ($forbidden -contains $cmd) { [void]$usedForbidden.Add($n + " -> " + $cmd) }
    }
}
Check ($usedForbidden.Count -eq 0) ("(0) the coverage functions name no command that sends, moves, stops, asks the ZMC or a board, journals, sleeps or writes (found: " + ($usedForbidden -join ", ") + ")")
Check (-not [regex]::IsMatch($srv.cycle.text, 'System\.Net\.Sockets|UdpClient|NetworkInformation\.Ping|\[System\.IO\.File\]::(Write|Append|Delete|Move|Copy)')) "(0) cycle.ps1 as a whole opens no socket, no ping and writes no file"

# The route, found by the parser.
$routeAsts = @()
foreach ($st in $srv.server.top) { $routeAsts += @($st.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -like '*"/api/nozzle/coverage"*' }, $true)) }
Check ($routeAsts.Count -eq 1) "(0) the server has exactly one /api/nozzle/coverage route"
$routeText = $routeAsts[0].Extent.Text
$routeCmds = @($routeAsts[0].FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ } | Sort-Object -Unique)
$routeForbidden = @('Sync-Hardware-State', 'Enter-SafeState', 'Invoke-Stop', 'Invoke-SoftwareStop', 'Disable-Drives', 'Stop-HomingSearch', 'Zmc-Exec', 'Read-ZmcInteger', 'Send-Head-Udp', 'Send-Gantry-Udp',
    'Start-GantryMoveTo', 'Move-NozzleZ', 'Move-NozzleR', 'Set-Datum', 'Invoke-Arm', 'Write-JsonAtomic', 'Save-CycleFile', 'Write-CalibFile', 'Set-Content', 'Add-Content', 'Out-File', 'Start-Sleep',
    'Send-Refusal', 'Write-Journal', 'Test-RunPlan', 'Start-Run')
$routeUsed = @($routeCmds | Where-Object { $routeForbidden -contains $_ })
Check ($routeUsed.Count -eq 0) ("(0) the route's own text names no sync, no safe state, no stop, no ZMC command, no sender, no writer, no Send-Refusal (a refusal here leaves no trace) and no journal call but the exception's (found: " + ($routeUsed -join ", ") + ")")
Check ($routeCmds -contains 'Get-NozzleCoverageFor' -and $routeText.Contains('${function:Test-RunPlanStopPoll}') -and $routeText -like '*Get-Command Get-NozzleCoverageFor -ErrorAction SilentlyContinue*') "(0) the route asks Get-NozzleCoverageFor behind a Get-Command guard, and hands it the server's stop poll"
Check ($routeText -like '*$method -eq "GET"*' -and $routeText -like '*$method -eq "POST"*') "(0) the route answers GET (the table) and POST (the table and a plan's parts), and no other verb"
Check ((@($routeCmds | Where-Object { $_ -like 'Write-Journal*' }) -join ",") -eq "Write-JournalException") "(0) the one journal call in the route is Write-JournalException (a throw), nothing else is journalled"

# =====================================================================================================================
# Load the real code and state
# =====================================================================================================================
$dir = Join-Path ([System.IO.Path]::GetTempPath()) ("covtest-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $dir | Out-Null
$scriptDir = $dir
$calibFile = Join-Path $dir "nozzle-calibration.json"
$feedersFile = Join-Path $dir "feeders.json"
$cycleFile = Join-Path $dir "cycle.json"
$HeadIp = "127.0.0.1"
$GantryIp = "127.0.0.1"
$ZmcIp = "127.0.0.1"
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
. ([scriptblock]::Create((Get-ServerAssignText $srv @('cal', 'headCfg', 'zTimingCfg', 'nozzleLetters', 'cycleFeederCount', 'cycleBoardMax', 'cycleTouchPairMm', 'cycleReachMm'))))

# The simulated hardware: every sender and every writer is a RECORDER that the table must never reach; the ZMC answers from a recorder, and the table must never ask it.
$script:forbiddenCalls = New-Object System.Collections.ArrayList
$script:zmcCmds = New-Object System.Collections.ArrayList
$script:syncs = 0
$script:jlog = New-Object System.Collections.ArrayList
$script:nowMs = 100000.0
$script:controllerConnected = $true
$script:idleAnswer = "-1"
function Zmc-Exec([string]$cmd) { [void]$script:zmcCmds.Add($cmd); if ($cmd -like '?IDLE(*') { return $script:idleAnswer }; return "" }
function Get-MonoMs { return [double]$script:nowMs }
function Get-BoardPortProblem([string]$ip) { return "" }
function Test-SwitchHomeAvailable { return $false }
function Sync-Hardware-State { $script:syncs++ }
$script:stopCalls = 0
$script:stopAtCall = 0
$script:busySeen = New-Object System.Collections.ArrayList
function Test-StopRequested {
    $script:stopCalls++
    [void]$script:busySeen.Add([string]$script:busyWhat)
    return ($script:stopAtCall -gt 0 -and $script:stopCalls -ge $script:stopAtCall)
}
function Write-Journal([string]$kind, [string]$msg = "", $data = $null, [string]$subj = "") { [void]$script:jlog.Add(@{ kind = $kind; msg = $msg }) }
function Write-JournalException($caught, [string]$route, [string]$method) { [void]$script:jlog.Add(@{ kind = 'server.exception'; msg = [string]$caught; route = $route }) }
foreach ($n in @('Send-Head-Udp', 'Send-Gantry-Udp', 'Start-GantryMoveTo', 'Move-NozzleZ', 'Move-NozzleR', 'Invoke-Stop', 'Enter-SafeState', 'Write-JsonAtomic', 'Save-CycleFile', 'Write-CalibFile',
        'Invoke-HeadPingNow', 'Start-HeadPing', 'Update-HeadPing', 'Set-Datum', 'Invoke-Arm', 'Add-FeederStroke', 'Clear-FeederQueue', 'Set-NozzleVacuum')) {
    Set-Item -Path ("Function:\" + $n) -Value ([scriptblock]::Create('[void]$script:forbiddenCalls.Add(''' + $n + '''); return $false'))
}
$machineState = @{}
function Reset-Machine {
    $script:forbiddenCalls.Clear(); $script:zmcCmds.Clear(); $script:jlog.Clear(); $script:busySeen.Clear()
    $script:syncs = 0; $script:stopCalls = 0; $script:stopAtCall = 0; $script:busyWhat = $null; $script:controllerConnected = $true; $script:idleAnswer = "-1"; $script:nowMs = 100000.0
    $script:gantryTarget = $null; $script:gantryOffTarget = $null; $script:runActive = $false; $script:stopSync = $null; $script:feederSync = $null
    $script:headPingTrustMs = 5000; $script:headPingEveryMs = 2000
    $script:headPing = @{ task = $null; ping = $null; startedMs = 99000.0; status = 'Success'; error = ""; checkedMs = 99500.0; seenMs = 99000.0 }
    $zTimingCfg.base_ms = 300.0; $zTimingCfg.ms_per_mm = 100.0; $zTimingCfg.source = 'measured'
    $machineState.Clear()
    $machineState.armed = $true; $machineState.gantry_enabled = $true; $machineState.datum_set = $true
    $machineState.datum_id = 'D1'; $machineState.datum_source = 'switch_home'; $machineState.homing_active = $false
    $machineState.head_needs_reset = $false; $machineState.head_restarted_at = $null
    $machineState.z_homed = $true; $machineState.z_unhomed = @(); $machineState.z_heights = @{}; $machineState.z_state = @{}
}
Reset-Machine
Check ([double]$cal.x_min_safe_mm -eq 20 -and [double]$cal.x_max_safe_mm -eq 660 -and [double]$cal.y_min_safe_mm -eq 20 -and [double]$cal.y_max_safe_mm -eq 500) "(0) the server's soft limits are X 20..660, Y 20..500, the figures the fixtures are built on"
Check ([int]$headCfg.nozzle_count -eq 8 -and [int]$cycleFeederCount -eq 80 -and @($nozzleLetters.Keys).Count -ge 8) "(0) the server has 8 nozzles fitted and 80 feeders"

# --- a JSON writer that does not depend on the shell (ConvertTo-Json differs between 5.1 and 7 in layout and on one-element arrays) ---
function ConvertTo-TestJson($v) {
    if ($null -eq $v) { return 'null' }
    if ($v -is [bool]) { if ($v) { return 'true' } else { return 'false' } }
    if ($v -is [string]) {
        $s = $v.Replace('\', '\\').Replace('"', '\"').Replace("`n", '\n').Replace("`r", '\r').Replace("`t", '\t')
        return ('"' + $s + '"')
    }
    if ($v -is [System.Collections.IDictionary]) {
        $parts = New-Object System.Collections.ArrayList
        foreach ($k in $v.Keys) { [void]$parts.Add((ConvertTo-TestJson ([string]$k)) + ':' + (ConvertTo-TestJson $v[$k])) }
        return ('{' + ($parts -join ',') + '}')
    }
    if ($v -is [System.Collections.IEnumerable]) {
        $parts = New-Object System.Collections.ArrayList
        foreach ($x in $v) { [void]$parts.Add((ConvertTo-TestJson $x)) }
        return ('[' + ($parts -join ',') + ']')
    }
    if ($v -is [double] -or $v -is [single] -or $v -is [decimal]) { return ([double]$v).ToString('R', [System.Globalization.CultureInfo]::InvariantCulture) }
    return ([string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0}', $v))
}
function Write-TestText([string]$path, [string]$text) { [System.IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($false))) }
function Near($a, $b) { return ([Math]::Abs([double]$a - [double]$b) -lt 1e-9) }

# =====================================================================================================================
# The base world: a calibration, a feeders.json and a machine in which the table is worked out
# =====================================================================================================================
# Offsets from nozzle 1 (the factory pitch), and the calibrated flags: nozzle 1 is the reference whatever its flag (here false), 3 is a factory seed, the rest are measured.
$script:OFF = @{ 1 = @(0.0, 0.0); 2 = @(22.25, -0.05); 3 = @(44.2, 0.2); 4 = @(66.1, 0.15); 5 = @(88.0, -0.25); 6 = @(110.1, -0.05); 7 = @(132.0, 0.25); 8 = @(154.0, -0.05) }
$script:CALFLAG = @{ 1 = $false; 2 = $true; 3 = $false; 4 = $true; 5 = $true; 6 = $true; 7 = $true; 8 = $true }
$script:TOPX = 12.5
$script:TOPY = -3.25
function New-CovCalib {
    $nz = [ordered]@{}
    foreach ($n in 1..8) {
        $nz[[string]$n] = [ordered]@{ id = $n; offset_x_mm = $script:OFF[$n][0]; offset_y_mm = $script:OFF[$n][1]; calibrated = $script:CALFLAG[$n]; offset_source = $(if ($script:CALFLAG[$n]) { 'bottom camera' } else { 'factory seed' }) }
    }
    return [ordered]@{ offset_frame = 'nozzle_1'; top_link = [ordered]@{ x_mm = $script:TOPX; y_mm = $script:TOPY; source = 'imprint, top camera 2026-11-10 09:00' }; nozzles = $nz }
}
function New-CovFeeder($x, $y, [string]$datum = 'D1', [string]$dsrc = 'switch_home', [string]$xysrc = 'taught_topcam') {
    $r = New-FeederRecord
    $r.x_mm = $x; $r.y_mm = $y; $r.xy_source = $xysrc; $r.datum_source = $dsrc; $r.datum_id = $datum; $r.taught_at = '2026-11-10T08:00:00.0000000Z'; $r.kind = 'pneumatic'
    return $r
}
# The taught pockets: [x, y, datum id, datum source]. F5 is absent (not taught), F30 has a y and no x (not taught either).
$script:POCKETS = @{
    1 = @(100.0, 200.0); 2 = @(100.0, 530.0); 3 = @(200.0, 40.0); 4 = @(300.0, 530.0)
    10 = @(32.5, 200.0); 11 = @(32.499, 200.0); 12 = @(672.5, 200.0); 13 = @(672.501, 200.0); 14 = @(300.0, 16.75); 15 = @(300.0, 496.75); 16 = @(32.4996, 200.0); 17 = @(32.4994, 200.0)
    20 = @(300.0, 100.0, 'D0', 'corner_manual'); 21 = @(300.0, 100.0, 'D2', 'switch_home'); 22 = @(300.0, 100.0, 'D1', 'switch_home')
    34 = @(690.0, 100.0); 35 = @(300.0, 100.0); 36 = @(690.0, 530.0); 37 = @(300.0, 530.0)
}
function New-CovFeeders {
    $f = [ordered]@{ version = 1; feeders = [ordered]@{} }
    foreach ($k in ($script:POCKETS.Keys | Sort-Object)) {
        $p = $script:POCKETS[$k]
        if ($p.Count -ge 4) { $f.feeders[[string]$k] = New-CovFeeder $p[0] $p[1] $p[2] $p[3] } else { $f.feeders[[string]$k] = New-CovFeeder $p[0] $p[1] }
    }
    $nt = New-CovFeeder 0.0 100.0
    $nt.x_mm = $null
    $f.feeders['30'] = $nt
    return $f
}
function New-CovWorld { return @{ calib = (New-CovCalib); feeders = (New-CovFeeders); calibText = $null; feedersText = $null; bak = $false } }
function Write-CovFiles($w) {
    foreach ($p in @($calibFile, $feedersFile, $cycleFile)) { foreach ($x in @($p, ($p + ".bak"))) { if (Test-Path -LiteralPath $x) { Remove-Item -LiteralPath $x -Force } } }
    $ct = $w.calibText; if ($null -eq $ct) { $ct = ConvertTo-TestJson $w.calib }
    $ft = $w.feedersText; if ($null -eq $ft) { $ft = ConvertTo-TestJson $w.feeders }
    if ($ct -ne "<none>") { Write-TestText $calibFile $ct }
    if ($ft -ne "<none>") { Write-TestText $feedersFile $ft }
    if ($w.bak) { Write-TestText ($calibFile + ".bak") (ConvertTo-TestJson $w.calib) }
}

# What every answer showed, so the list of codes can be held to the list of fixtures.
$script:seen = @{ blank = @{}; offset_states = @{}; datum_states = @{}; top_link_sources = @{}; agreements = @{}; directions = @{}; states = @{} }
function Note-Answer($a) {
    if ($null -eq $a -or -not $a.ok) { return }
    foreach ($c in @($a.cells)) { if ($c.blank -ne "") { $script:seen.blank[[string]$c.blank] = $true }; $script:seen.states[[string]$c.state] = $true; if ($c.agreement -ne "") { $script:seen.agreements[[string]$c.agreement] = $true } }
    foreach ($z in @($a.nozzles)) { $script:seen.offset_states[[string]$z.offset_state] = $true; if ($z.blank -ne "") { $script:seen.blank[[string]$z.blank] = $true } }
    foreach ($f in @($a.feeders)) { if ($f.datum_state -ne "") { $script:seen.datum_states[[string]$f.datum_state] = $true } }
    if ($null -ne $a.calibration.top_link) { $script:seen.top_link_sources[[string]$a.calibration.top_link.source_kind] = $true }
    $script:seen.directions[[string]$a.order.direction] = $true
    if ($null -ne $a.job) {
        foreach ($r in @($a.job.rows)) { if ($r.pick_blank -ne "") { $script:seen.blank[[string]$r.pick_blank] = $true }; if ($r.place_blank -ne "") { $script:seen.blank[[string]$r.place_blank] = $true }; $script:seen.states[[string]$r.state] = $true }
    }
}
function Get-Cov($w) {
    Reset-Machine
    Write-CovFiles $w
    $a = Get-NozzleCoverageFor $null $null
    Note-Answer $a
    return $a
}
function Get-CovIndex($a) { $h = @{}; foreach ($c in @($a.cells)) { $h[[string]$c.feeder + "|" + [string]$c.nozzle] = $c }; return $h }
function Get-Cell($a, [int]$f, [int]$n) { return (Get-CovIndex $a)[[string]$f + "|" + [string]$n] }
function Get-NozzleRow($a, [int]$n) { foreach ($z in @($a.nozzles)) { if ([int]$z.nozzle -eq $n) { return $z } }; return $null }
function Get-FeederRow($a, [int]$f) { foreach ($z in @($a.feeders)) { if ([int]$z.feeder -eq $f) { return $z } }; return $null }
function Join-States($cells) { return ((@($cells | ForEach-Object { [string]$_.state } | Sort-Object -Unique)) -join ",") }

$base = New-CovWorld
$a0 = Get-Cov $base

# =====================================================================================================================
# (3) the base world, against an independent hand arithmetic
# =====================================================================================================================
Check ($a0.kind -eq 'nozzle_coverage' -and $a0.ok -eq $true -and $a0.stopped -eq $false -and $a0.invalid -eq $false -and $a0.prediction -eq $true -and $a0.motion -eq $false -and $a0.written -eq $false) "(3) the answer says what it is: kind nozzle_coverage, ok, a PREDICTION, motion false, written false"
Check ($null -eq $a0.job) "(3) a request with no plan has no job part"
Check ((Near $a0.limits.x_min 20) -and (Near $a0.limits.x_max 660) -and (Near $a0.limits.y_min 20) -and (Near $a0.limits.y_max 500)) "(3) the soft limits in the answer are the server's: X 20..660, Y 20..500"
Check ($a0.datum.id -eq 'D1' -and $a0.datum.source -eq 'switch_home' -and $a0.datum.set -eq $true) "(3) the datum in force is in the answer"
Check ($a0.feeder_count -eq 80 -and @($a0.fitted).Count -eq 8 -and (@($a0.fitted) -join ",") -eq "1,2,3,4,5,6,7,8") "(3) 80 feeders and the fitted nozzles 1 to 8"
Check (@($a0.cells).Count -eq 640 -and @($a0.feeders).Count -eq 80 -and @($a0.nozzles).Count -eq 8 -and @($a0.per_nozzle).Count -eq 8) "(3) 8 nozzles x 80 feeders = 640 cells, one feeder row per feeder, one nozzle row and one per-nozzle row per nozzle"
$ordered = $true
for ($i = 0; $i -lt 640; $i++) { $c = $a0.cells[$i]; if ([int]$c.feeder -ne ([int][Math]::Floor($i / 8) + 1) -or [int]$c.nozzle -ne (($i % 8) + 1)) { $ordered = $false; break } }
Check $ordered "(3) the cells are in a fixed order: feeder 1 to 80, and within a feeder nozzle 1 to 8"
Check ((@($a0.feeders | ForEach-Object { [int]$_.feeder }) -join ",") -eq ((1..80) -join ",")) "(3) the feeder rows are 1 to 80"

# The oracle: G = pocket - top_link - offset, rounded to the micron, against the inclusive soft limits, the owner's declared pairs written out by hand.
function Test-OracleDeclared([int]$n, [int]$f) {
    if ($n -eq 8 -and (($f -ge 1 -and $f -le 6) -or ($f -ge 41 -and $f -le 46))) { return $true }
    if ($n -eq 1 -and (($f -ge 34 -and $f -le 40) -or ($f -ge 74 -and $f -le 80))) { return $true }
    return $false
}
$bad = New-Object System.Collections.ArrayList
$nOk = 0; $nOut = 0; $nDecl = 0; $nNt = 0
$idx0 = Get-CovIndex $a0
foreach ($f in 1..80) {
    foreach ($n in 1..8) {
        $c = $idx0[[string]$f + "|" + [string]$n]
        $taught = $script:POCKETS.Contains($f)
        $decl = Test-OracleDeclared $n $f
        if ($taught) {
            $px = [double]$script:POCKETS[$f][0]; $py = [double]$script:POCKETS[$f][1]
            $gx = [Math]::Round($px - 12.5 - $script:OFF[$n][0], 3)
            $gy = [Math]::Round($py - (-3.25) - $script:OFF[$n][1], 3)
            $inl = ($gx -ge 20 -and $gx -le 660 -and $gy -ge 20 -and $gy -le 500)
            $m = [Math]::Min([Math]::Min($gx - 20, 660 - $gx), [Math]::Min($gy - 20, 500 - $gy))
            $want = $(if ($decl) { 'declared' } elseif ($inl) { 'ok' } else { 'out' })
            if ($c.state -ne $want -or -not (Near $c.gx $gx) -or -not (Near $c.gy $gy) -or -not (Near $c.margin_mm $m) -or $c.in_limits -ne $inl -or $c.blank -ne "") { [void]$bad.Add("F$f N$n got " + $c.state + " " + $c.gx + "," + $c.gy + " m " + $c.margin_mm + " want $want $gx,$gy m $m") }
            if ($want -eq 'ok') { $nOk++ } elseif ($want -eq 'out') { $nOut++ } else { $nDecl++ }
        } else {
            $want = $(if ($decl) { 'declared' } else { 'blank' })
            if ($c.state -ne $want -or $c.blank -ne 'feeder_not_taught' -or $null -ne $c.gx -or $null -ne $c.margin_mm -or $null -ne $c.in_limits) { [void]$bad.Add("F$f N$n untaught: got " + $c.state + " blank " + $c.blank) }
            if ($decl) { $nDecl++ } else { $nNt++ }
        }
    }
}
Check ($bad.Count -eq 0) ("(3) every one of the 640 cells equals the independent hand arithmetic: state, G (X and Y), margin, in_limits" + $(if ($bad.Count -gt 0) { " - " + (($bad | Select-Object -First 4) -join " | ") } else { "" }))
Check ($a0.counts.cells -eq 640 -and $a0.counts.ok -eq $nOk -and $a0.counts.out -eq $nOut -and $a0.counts.declared -eq $nDecl -and $a0.counts.not_taught -eq $nNt -and $a0.counts.no_data -eq 0 -and ($nOk + $nOut + $nDecl + $nNt) -eq 640) ("(3) the counts are the cells counted: ok " + $nOk + ", out " + $nOut + ", declared " + $nDecl + ", not taught " + $nNt + ", no data 0")
Check ($a0.counts.feeders -eq 80 -and $a0.counts.feeders_taught -eq 19 -and $a0.counts.feeders_untaught -eq 61 -and $a0.counts.feeders_old_datum -eq 1 -and $a0.counts.nozzles -eq 8) "(3) 19 feeders taught, 61 not (F5 absent, F30 with no x), 1 under another datum"
$pnBad = New-Object System.Collections.ArrayList
foreach ($p in @($a0.per_nozzle)) {
    $cs = @($a0.cells | Where-Object { [int]$_.nozzle -eq [int]$p.nozzle })
    $okc = @($cs | Where-Object { $_.state -eq 'ok' }).Count; $outc = @($cs | Where-Object { $_.state -eq 'out' }).Count; $dc = @($cs | Where-Object { $_.state -eq 'declared' }).Count
    $ntc = @($cs | Where-Object { $_.state -eq 'blank' -and $_.blank -eq 'feeder_not_taught' }).Count
    $mins = @($cs | Where-Object { $null -ne $_.margin_mm } | ForEach-Object { [double]$_.margin_mm } | Sort-Object)
    if ($p.ok -ne $okc -or $p.out -ne $outc -or $p.declared -ne $dc -or $p.not_taught -ne $ntc -or $p.total -ne 80 -or -not (Near $p.min_margin_mm $mins[0])) { [void]$bad.Add("N" + $p.nozzle) ; [void]$pnBad.Add("N" + $p.nozzle) }
    $at = Get-Cell $a0 ([int]$p.min_margin_feeder) ([int]$p.nozzle)
    if (-not (Near $at.margin_mm $p.min_margin_mm) -or $at.margin_edge -ne $p.min_margin_edge) { [void]$pnBad.Add("N" + $p.nozzle + " min cell") }
}
Check ($pnBad.Count -eq 0) ("(3) the per-nozzle summary adds up: its counts are the nozzle's cells counted, its smallest margin is the smallest of them and names the feeder and the limit" + $(if ($pnBad.Count -gt 0) { " - " + ($pnBad -join ", ") } else { "" }))
# Hand-checked numbers (G = X - top_link - off_n with top_link 12.5, -3.25), written out as literals.
$c = Get-Cell $a0 3 1; Check ((Near $c.gx 187.5) -and (Near $c.gy 43.25) -and (Near $c.margin_mm 23.25) -and $c.margin_edge -eq 'y_min' -and $c.state -eq 'ok' -and $c.in_limits -eq $true) "(3) feeder 3 (200, 40), nozzle 1: G (187.5, 43.25), 23.25 mm from the Y low limit, inside"
$c = Get-Cell $a0 3 2; Check ((Near $c.gx 165.25) -and (Near $c.gy 43.3) -and (Near $c.margin_mm 23.3) -and $c.margin_edge -eq 'y_min') "(3) ... nozzle 2: G (165.25, 43.3)"
$c = Get-Cell $a0 3 4; Check ((Near $c.gx 121.4) -and (Near $c.gy 43.1) -and (Near $c.margin_mm 23.1)) "(3) ... nozzle 4: G (121.4, 43.1)"
$c = Get-Cell $a0 3 8; Check ((Near $c.gx 33.5) -and (Near $c.gy 43.3) -and (Near $c.margin_mm 13.5) -and $c.margin_edge -eq 'x_min' -and $c.in_limits -eq $true) "(3) ... nozzle 8: G (33.5, 43.3), 13.5 mm from the X low limit, inside (and declared unreachable by the owner, below)"
$c = Get-Cell $a0 1 8; Check ((Near $c.gx -66.5) -and (Near $c.gy 203.3) -and (Near $c.margin_mm -86.5) -and $c.margin_edge -eq 'x_min' -and $c.in_limits -eq $false -and (@($c.violations) -join ",") -eq 'x_min') "(3) feeder 1 (100, 200), nozzle 8: G (-66.5, 203.3), 86.5 mm PAST the X low limit, outside (a negative margin), the limit named"
$c = Get-Cell $a0 2 8; Check ((Near $c.gx -66.5) -and (Near $c.gy 533.3) -and (Near $c.margin_mm -86.5) -and (@($c.violations) -join ",") -eq 'x_min,y_max') "(3) feeder 2 (100, 530), nozzle 8: past two limits, both named, and the margin is the furthest past"
$c = Get-Cell $a0 36 1; Check ((Near $c.gx 677.5) -and (Near $c.gy 533.25) -and (@($c.violations) -join ",") -eq 'x_max,y_max' -and (Near $c.margin_mm -33.25) -and $c.margin_edge -eq 'y_max') "(3) feeder 36 (690, 530), nozzle 1: past X high (17.5) and Y high (33.25): the margin names the limit it is furthest past, y_max"

# Get-CoverageMargin on its own: ties, edges, -0.
$lim = @{ x_min = 20.0; x_max = 660.0; y_min = 20.0; y_max = 500.0 }
$m = Get-CoverageMargin 30.0 30.0 $lim; Check ((Near $m.margin_mm 10) -and $m.edge -eq 'x_min') "(7) a tie between two limits (X low and Y low both 10 mm) names the first in the order x_min, x_max, y_min, y_max"
$m = Get-CoverageMargin 640.0 480.0 $lim; Check ((Near $m.margin_mm 20) -and $m.edge -eq 'x_max') "(7) ... x_max before y_max"
$m = Get-CoverageMargin 300.0 30.0 $lim; Check ((Near $m.margin_mm 10) -and $m.edge -eq 'y_min') "(7) ... and the single nearest limit when there is no tie"
$m = Get-CoverageMargin 20.0 300.0 $lim; Check ((Near $m.margin_mm 0) -and $m.edge -eq 'x_min' -and [BitConverter]::DoubleToInt64Bits([double]$m.margin_mm) -eq 0) "(7) a point ON a limit has margin 0, and it is +0, never -0"
$m = Get-CoverageMargin 19.9995 300.0 $lim; Check ((Near $m.margin_mm -0.0005) -and $m.edge -eq 'x_min') "(7) outside by half a micron is a negative margin, kept to six decimals"
$m = Get-CoverageMargin 300.0 300.0 @{ x_min = 20.0; x_max = 660.0; y_min = 20.0; y_max = 580.0 }; Check ((Near $m.margin_mm 280) -and $m.edge -eq 'x_min') "(7) with other limits the limits handed in are used (the soft limits are the facts', not a constant)"
$m = Get-CoverageMargin 20.0 300.0 @{ x_min = 20.0000004; x_max = 660.0; y_min = 20.0; y_max = 500.0 }
Check ((Near $m.margin_mm 0) -and $m.edge -eq 'x_min' -and [BitConverter]::DoubleToInt64Bits([double]$m.margin_mm) -eq 0) "(7) a margin that rounds to zero from below (0.4 micron past a limit) is 0 with the sign bit clear, never -0"
$m = Get-CoverageMargin 20.0 300.0 @{ x_min = 19.9999996; x_max = 660.0; y_min = 20.0; y_max = 500.0 }
Check ((Near $m.margin_mm 0) -and [BitConverter]::DoubleToInt64Bits([double]$m.margin_mm) -eq 0) "(7) ... and 0.4 micron inside is 0 too"

# =====================================================================================================================
# (1) ONE implementation
# =====================================================================================================================
function Get-CmdNames([string]$fn) { $x = Get-FnAst $fn; return @($x.FindAll({ param($q) $q -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ } | Sort-Object -Unique) }
$legCmds = Get-CmdNames 'Get-CoverageLeg'
Check ($legCmds -contains 'Get-RunGantryPoint' -and $legCmds -contains 'Test-RunInLimits') "(1) a leg of the table is Get-RunGantryPoint and Test-RunInLimits: the run check's own functions"
$tabCmds = Get-CmdNames 'Get-NozzleCoverage'
Check ($tabCmds -contains 'Get-RunCalibrationView' -and $tabCmds -contains 'Find-RunDeclaredReach' -and $tabCmds -contains 'Test-RunOtherDatum' -and $tabCmds -contains 'Get-CoverageLeg' -and $tabCmds -contains 'Get-RunGantryPoint') "(1) the table reads the calibration with Get-RunCalibrationView, the declared pairs with Find-RunDeclaredReach, the datum with Test-RunOtherDatum, every leg with Get-CoverageLeg"
Check ((Get-CmdNames 'Test-RunPlanAgainst') -contains 'Get-RunCalibrationView') "(1) the RUN CHECK reads the calibration with the same Get-RunCalibrationView: one reading of the file, two callers"
Check ((Get-CmdNames 'Get-NozzleCoverageFor') -contains 'Test-RunPlanShape') "(1) a plan is judged by the run check's own shape check (Test-RunPlanShape): there is no second plan format"
$mathText = (((Get-FnAst 'Get-NozzleCoverage').Extent.Text + "`n" + (Get-FnAst 'Get-CoverageLeg').Extent.Text) -split "`n" | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n"
Check (-not [regex]::IsMatch($mathText, '\$(off|topLink|tl|nz)\.(x|y|offset_x_mm|offset_y_mm|x_mm|y_mm)\s*[-+*/]|[-+*/]\s*\$(off|topLink|tl|nz)\.(x|y|offset_x_mm|offset_y_mm|x_mm|y_mm)\b|\$calibData|\[Math\]::Round\(\[double\]\$t')) "(1) the table's own code does no gantry arithmetic and reads no raw calibration number: it has only what Get-RunGantryPoint and Get-RunCalibrationView hand it"
$viewText = (Get-FnAst 'Get-RunCalibrationView').Extent.Text
Check ($viewText -like '*Test-NozzleXyReference*' -and $viewText -like '*Get-CalibFrame*' -and $viewText -like '*Test-FiniteNumber*') "(1) Get-RunCalibrationView is the one place the calibration is judged: the frame, the finite numbers, the reference rule"

# By behaviour: change Get-RunGantryPoint and the table changes with it; change Test-RunInLimits and every inside/outside changes.
Copy-Item -LiteralPath Function:\Get-RunGantryPoint -Destination Function:\Get-RunGantryPointReal
Set-Item -Path Function:\Get-RunGantryPoint -Value ([scriptblock]::Create('param([double]$tx, [double]$ty, $topLink, $off) $r = Get-RunGantryPointReal $tx $ty $topLink $off; return @{ x = ($r.x + 0.5); y = $r.y }'))
Reset-Machine; Write-CovFiles $base
$aShift = Get-NozzleCoverageFor $null $null
Set-Item -Path Function:\Get-RunGantryPoint -Value (Get-Item Function:\Get-RunGantryPointReal).ScriptBlock
Remove-Item -Path Function:\Get-RunGantryPointReal
$c = Get-Cell $aShift 3 1
Check ((Near $c.gx 188.0) -and (Near $c.gy 43.25)) "(1) by behaviour: with Get-RunGantryPoint changed to add 0.5 mm in X, feeder 3 nozzle 1 is at 188.0: the table has no arithmetic of its own to keep the old answer"
$cNow = Get-Cell (Get-Cov $base) 3 1
Check ((Near $cNow.gx 187.5)) "(1) ... and with the function put back the table is as before"
Copy-Item -LiteralPath Function:\Test-RunInLimits -Destination Function:\Test-RunInLimitsReal
Set-Item -Path Function:\Test-RunInLimits -Value ([scriptblock]::Create('param([double]$x, [double]$y, $lim) return $false'))
Reset-Machine; Write-CovFiles $base
$aNone = Get-NozzleCoverageFor $null $null
Set-Item -Path Function:\Test-RunInLimits -Value (Get-Item Function:\Test-RunInLimitsReal).ScriptBlock
Remove-Item -Path Function:\Test-RunInLimitsReal
Check ($aNone.counts.ok -eq 0 -and $aNone.counts.out -eq ($a0.counts.ok + $a0.counts.out) -and -not (Get-Cell $aNone 3 1).in_limits) "(1) by behaviour: with Test-RunInLimits answering false every taught, undeclared cell is outside: the table asks the run check's own test"
$script:viewCalls = 0
Copy-Item -LiteralPath Function:\Get-RunCalibrationView -Destination Function:\Get-RunCalibrationViewReal
Set-Item -Path Function:\Get-RunCalibrationView -Value ([scriptblock]::Create('param($calib, $nozzleList) $script:viewCalls++; return (Get-RunCalibrationViewReal $calib $nozzleList)'))
Reset-Machine; Write-CovFiles $base
$null = Get-NozzleCoverageFor $null $null
$tableViewCalls = $script:viewCalls
Set-Item -Path Function:\Get-RunCalibrationView -Value (Get-Item Function:\Get-RunCalibrationViewReal).ScriptBlock
Remove-Item -Path Function:\Get-RunCalibrationViewReal
Check ($tableViewCalls -eq 1) "(1) the table reads the calibration through Get-RunCalibrationView once per answer"
# (the run check's own use of the same function is proved by behaviour in section (10), next to the parity check: a view changed to move top_link moves BOTH callers)

# =====================================================================================================================
# (4) provenance
# =====================================================================================================================
$z1 = Get-NozzleRow $a0 1; $z2 = Get-NozzleRow $a0 2; $z3 = Get-NozzleRow $a0 3
Check ($z1.offset_state -eq 'reference' -and $z1.calibrated -eq $false -and (Near $z1.offset_x_mm 0) -and (Near $z1.offset_y_mm 0)) "(4) nozzle 1, offset 0 and 0, calibrated FALSE in the file, is the REFERENCE: neither measured nor unmeasured, whatever the flag says"
Check ($z2.offset_state -eq 'measured' -and $z2.calibrated -eq $true -and $z2.offset_source -eq 'bottom camera') "(4) nozzle 2, calibrated true, is MEASURED, and the file's own offset_source text is carried"
Check ($z3.offset_state -eq 'factory' -and $z3.calibrated -eq $false -and $z3.offset_source -eq 'factory seed') "(4) nozzle 3, not calibrated, is a FACTORY offset (not measured)"
Check ((Near $z2.tip_dx_mm 34.75) -and (Near $z2.tip_dy_mm -3.3) -and (Near $z1.tip_dx_mm 12.5) -and (Near $z1.tip_dy_mm -3.25)) "(4) the predicted tip against the gantry counter is top_link + offset: nozzle 1 (12.5, -3.25), nozzle 2 (34.75, -3.3)"
Check ($a0.calibration.problem -eq "" -and $a0.calibration.top_link_missing -eq $false -and $a0.calibration.frame -eq 'nozzle_1') "(4) a readable nozzle_1 calibration has no problem"
$tl = $a0.calibration.top_link
Check ((Near $tl.x_mm 12.5) -and (Near $tl.y_mm -3.25) -and $tl.source -eq 'imprint, top camera 2026-11-10 09:00' -and $tl.source_kind -eq 'imprint') "(4) top_link's number and its own source text are carried, the text 'imprint, ...' is kind imprint"
Check (-not $tl.Contains('measured') -and -not $tl.Contains('calibrated')) "(4) top_link has NO measured flag in the answer: the file has none, and the table does not invent one"
$w = New-CovWorld; $w.calib.top_link.source = 'typed by hand'; $a = Get-Cov $w
Check ($a.calibration.top_link.source_kind -eq 'text' -and $a.calibration.top_link.source -eq 'typed by hand') "(4) a top_link source that is another text is kind text, shown as written"
$w = New-CovWorld; $w.calib.top_link.Remove('source'); $a = Get-Cov $w
Check ($a.calibration.top_link.source_kind -eq 'none' -and $a.calibration.top_link.source -eq '' -and $a.calibration.top_link_missing -eq $false) "(4) a top_link with no source is kind none: the numbers are used, the table says nothing vouches for them"
$w = New-CovWorld; $w.calib.top_link.source = "imprint`r`n<script>"; $a = Get-Cov $w
Check ($a.calibration.top_link.source -notmatch "[\x00-\x1F]" -and $a.calibration.top_link.source_kind -eq 'imprint') "(4) a text from the file has its control characters replaced (the page escapes the rest)"
$w = New-CovWorld; $w.calib.nozzles['1'].offset_x_mm = 0.4; $w.calib.nozzles['1'].calibrated = $false; $a = Get-Cov $w
Check ((Get-NozzleRow $a 1).offset_state -eq 'factory' -and (Near (Get-Cell $a 3 1).gx 187.1)) "(4) a hand-edited nozzle 1 (offset 0.4, not calibrated) is NOT the reference: it is a factory offset and the arithmetic uses the 0.4 as written (G_x 187.1)"
$w = New-CovWorld; $w.calib.nozzles['1'].offset_x_mm = 0.4; $w.calib.nozzles['1'].calibrated = $true; $a = Get-Cov $w
Check ((Get-NozzleRow $a 1).offset_state -eq 'measured') "(4) ... and the same nozzle 1 with calibrated true is measured"
$w = New-CovWorld; $w.calib.nozzles['2'].Remove('calibrated'); $a = Get-Cov $w
Check ((Get-NozzleRow $a 2).offset_state -eq 'factory' -and (Get-NozzleRow $a 2).calibrated -eq $false) "(4) a nozzle with no calibrated flag at all is factory: measured is only what the file says is measured"
$w = New-CovWorld; $w.calib.nozzles['2'].calibrated = 'true'; $a = Get-Cov $w
Check ((Get-NozzleRow $a 2).offset_state -eq 'measured') "(4) a calibrated flag typed as the TEXT 'true' reads as calibrated, because the server's one rule everywhere (tip preview, run check, this table) is `$nz.calibrated -eq `$true, which PowerShell answers true for the text 'true'; the table does not invent a stricter rule of its own (see the open point in docs/CYCLE-DATA.md)"
$w = New-CovWorld; $w.calib.nozzles['2'].calibrated = 'yes'; $a = Get-Cov $w
Check ((Get-NozzleRow $a 2).offset_state -eq 'factory') "(4) ... and any other text ('yes') is not calibrated: factory"

# =====================================================================================================================
# (5) why a cell is blank
# =====================================================================================================================
function Expect-AllBlank($a, [string]$code, [string]$what) {
    $bad = @($a.cells | Where-Object { $_.blank -ne $code -or ($_.state -ne 'blank' -and $_.state -ne 'declared') -or $null -ne $_.gx -or $null -ne $_.margin_mm -or $null -ne $_.in_limits })
    Check ($a.ok -eq $true -and @($a.cells).Count -eq 640 -and $bad.Count -eq 0) ("${what}: every one of the 640 cells is blank with the reason $code, none has a number")
}
$w = New-CovWorld; $w.calibText = "{ not json"; $a = Get-Cov $w
Expect-AllBlank $a 'calib_unreadable' "(5) a calibration file that cannot be read"
Check ($a.calibration.problem -eq 'calib_unreadable' -and $a.calibration.missing -eq $false -and $a.calibration.why -like 'Calibration file unreadable*' -and $null -eq $a.calibration.top_link) "(5) ... the answer says calib_unreadable, with the reader's own words, and holds no top_link"
Check ((@($a.nozzles | ForEach-Object { $_.offset_state } | Sort-Object -Unique) -join ",") -eq 'unavailable' -and (@($a.nozzles | ForEach-Object { $_.blank } | Sort-Object -Unique) -join ",") -eq 'calib_unreadable' -and $null -eq (Get-NozzleRow $a 1).tip_dx_mm) "(5) ... no nozzle has a provenance state (unavailable) or a tip"
Check ((Join-States @($a.cells | Where-Object { $_.declared })) -eq 'declared' -and @($a.cells | Where-Object { $_.declared }).Count -eq 26 -and @($a.cells | Where-Object { $_.declared -and $_.agreement -ne 'unknown' }).Count -eq 0) "(6) with no calibration the 26 declared cells are still declared (the owner's word needs no arithmetic), and the arithmetic's agreement is unknown"
$w = New-CovWorld; $w.calibText = "<none>"; $a = Get-Cov $w
Expect-AllBlank $a 'calib_missing' "(5) no calibration file at all"
Check ($a.calibration.problem -eq 'calib_unreadable' -and $a.calibration.missing -eq $true -and $a.calibration.why -like '*no nozzle-calibration.json*') "(5) ... the answer says the file is MISSING, apart from unreadable"
$w = New-CovWorld; $w.calibText = "<none>"; $w.bak = $true; $a = Get-Cov $w
Expect-AllBlank $a 'calib_unreadable' "(5) no calibration file but a .bak beside it (the reader's calibration_missing_copy case)"
$w = New-CovWorld; $w.calib.offset_frame = 'top_camera_legacy'; $a = Get-Cov $w
Expect-AllBlank $a 'calib_frame' "(5) a calibration still in the old top-camera frame"
Check ($a.calibration.problem -eq 'calib_frame' -and $a.calibration.frame -eq 'top_camera_legacy' -and (@($a.nozzles | ForEach-Object { $_.offset_state } | Sort-Object -Unique) -join ",") -eq 'unavailable') "(5) ... naming the frame, and no offset is called reference, measured or factory in a frame where nozzle 1's offset is not 0"
$w = New-CovWorld; $w.calib.Remove('top_link'); $a = Get-Cov $w
Expect-AllBlank $a 'top_link_missing' "(5) a calibration with no top_link"
Check ($a.calibration.top_link_missing -eq $true -and $a.calibration.problem -eq "" -and $null -eq $a.calibration.top_link -and (Get-NozzleRow $a 2).offset_state -eq 'measured' -and $null -eq (Get-NozzleRow $a 2).tip_dx_mm -and (Get-NozzleRow $a 2).blank -eq 'top_link_missing') "(5) ... the nozzles' provenance is still known (nozzle 2 is measured) but no tip can be placed without top_link"
$w = New-CovWorld; $w.calib.top_link = [ordered]@{ x_mm = 'a'; y_mm = 1.0 }; $a = Get-Cov $w
Expect-AllBlank $a 'top_link_missing' "(5) a top_link that is not a pair of numbers"
$w = New-CovWorld; $w.calib.nozzles['3'].Remove('offset_x_mm'); $a = Get-Cov $w
$n3 = @($a.cells | Where-Object { [int]$_.nozzle -eq 3 })
$others = @($a.cells | Where-Object { [int]$_.nozzle -ne 3 })
Check ($n3.Count -eq 80 -and @($n3 | Where-Object { $_.blank -ne 'offset_missing' -or $null -ne $_.gx }).Count -eq 0 -and (Get-NozzleRow $a 3).offset_state -eq 'missing' -and (Get-NozzleRow $a 3).blank -eq 'offset_missing' -and $null -eq (Get-NozzleRow $a 3).offset_x_mm) "(5) nozzle 3 with no offset: its 80 cells are blank with offset_missing, its provenance is 'missing', it is not called factory"
Check (@($others | Where-Object { $_.blank -eq 'offset_missing' }).Count -eq 0 -and (Near (Get-Cell $a 3 1).gx 187.5) -and (Get-NozzleRow $a 2).offset_state -eq 'measured') "(5) ... and every other nozzle is answered as before"
$w = New-CovWorld; $w.calib.nozzles['1'].Remove('offset_y_mm'); $w.calib.nozzles['1'].calibrated = $false; $a = Get-Cov $w
Check ((Get-NozzleRow $a 1).offset_state -eq 'missing' -and (Get-Cell $a 3 1).blank -eq 'offset_missing') "(5) nozzle 1 with no offset (and not calibrated) is missing, not the reference and not factory"
$w = New-CovWorld; $w.feedersText = "{ broken"; $a = Get-Cov $w
Expect-AllBlank $a 'feeders_unreadable' "(5) a feeders.json that cannot be read"
Check ($a.feeders_problem -ne "" -and @($a.feeders | Where-Object { $null -ne $_.taught }).Count -eq 0 -and $null -eq $a.counts.feeders_untaught -and $a.counts.feeders_taught -eq 0) "(5) ... the answer carries the reader's words, no feeder is called taught or untaught, and the untaught count is null rather than 80"
Check ((Get-NozzleRow $a 2).offset_state -eq 'measured' -and (Near (Get-NozzleRow $a 2).tip_dx_mm 34.75)) "(5) ... the nozzles' own columns are still answered"
$w = New-CovWorld; $w.feedersText = "<none>"; $a = Get-Cov $w
Check ($a.feeders_problem -eq "" -and $a.counts.feeders_taught -eq 0 -and $a.counts.not_taught -eq 614 -and $a.counts.declared -eq 26 -and $a.counts.ok -eq 0) "(5) no feeders.json at all is not an error: every feeder is untaught (614 cells not taught; the 26 declared cells stay declared)"
$c = Get-Cell $a0 5 2; Check ($c.state -eq 'blank' -and $c.blank -eq 'feeder_not_taught' -and $null -eq $c.gx -and $c.agreement -eq "") "(5) a pocket that is not taught (feeder 5, absent from the file): blank, feeder_not_taught, no number"
$c = Get-Cell $a0 30 2; Check ($c.state -eq 'blank' -and $c.blank -eq 'feeder_not_taught' -and (Get-FeederRow $a0 30).taught -eq $false -and $null -eq (Get-FeederRow $a0 30).x_mm) "(5) a record with a y and no x is not taught either (the server's own rule: both must be present)"
# H1 (2026-11-12): ONE rule of «taught» (Test-FeederTaught, webui-server.ps1: x_mm AND y_mm both finite numbers, xy_source NOT part of it), the same as the run plan's, the frame check's and the visit's.
$w = New-CovWorld; $w.feeders.feeders['3'].y_mm = $null; $a = Get-Cov $w
$c = Get-Cell $a 3 2; $fr = Get-FeederRow $a 3
Check ($c.state -eq 'blank' -and $c.blank -eq 'feeder_not_taught' -and $null -eq $c.gx -and $fr.taught -eq $false -and $null -eq $fr.x_mm -and $null -eq $fr.y_mm -and $a.counts.feeders_taught -eq ($a0.counts.feeders_taught - 1)) "(5) H1: a record with an X and no Y is not taught either: blank, feeder_not_taught, no number, and the row shows neither half"
$w = New-CovWorld; $w.feeders.feeders['3'].xy_source = ''; $a = Get-Cov $w
$c = Get-Cell $a 3 2; $fr = Get-FeederRow $a 3
Check ($fr.taught -eq $true -and $c.state -ne 'blank' -and $a.counts.feeders_taught -eq $a0.counts.feeders_taught) "(5) H1: a record with both numbers and NO xy_source is taught (the rule asks for the numbers only), as in the run check"
$w = New-CovWorld; $w.feeders.feeders['3'].x_mm = $null; $w.feeders.feeders['3'].y_mm = $null; $a = Get-Cov $w
Check ((Get-FeederRow $a 3).taught -eq $false -and (Get-Cell $a 3 2).blank -eq 'feeder_not_taught') "(5) H1: a record with neither number is not taught"
$fr = Get-FeederRow $a0 3
Check ($fr.taught -eq $true -and (Near $fr.x_mm 200) -and (Near $fr.y_mm 40) -and $fr.xy_source -eq 'taught_topcam' -and $fr.datum_id -eq 'D1' -and $fr.datum_source -eq 'switch_home') "(5) a taught feeder row carries the pocket, how it was taught (xy_source) and under which datum"
$w = New-CovWorld; $w.feeders.feeders['3'].xy_source = 'typed'; $a = Get-Cov $w
Check ((Get-FeederRow $a 3).xy_source -eq 'typed') "(5) ... a pocket typed by hand says so in its xy_source"

# nozzle count: a head of four
Reset-Machine; Write-CovFiles $base
$facts4 = Get-CoverageFacts
$facts4.nozzle_count = 4
$a4 = Get-NozzleCoverage $facts4
Check (@($a4.cells).Count -eq 320 -and (@($a4.fitted) -join ",") -eq "1,2,3,4" -and @($a4.nozzles).Count -eq 4) "(3) a head of four nozzles has 4 x 80 = 320 cells, and no nozzle beyond the fitted count"
$factsT = Get-CoverageFacts
$threw = $false
try { $factsT.Remove('declared_reach'); [void](Get-NozzleCoverage $factsT) } catch { $threw = $true }
Check $threw "(6) a table handed no declared list stops with an exception rather than judging without it (as the run check does)"

# =====================================================================================================================
# (6) the owner's declared pairs
# =====================================================================================================================
Check (@($a0.declared_reach).Count -eq 4 -and (@($a0.declared_reach | ForEach-Object { [string]$_.nozzle + ":" + $_.first + "-" + $_.last + ":" + $_.side }) -join " ") -eq '8:1-6:min 8:41-46:min 1:34-40:max 1:74-80:max') "(6) the answer carries the declared list the server holds: nozzle 8 not 1-6 and 41-46 (low-X end), nozzle 1 not 34-40 and 74-80 (high-X end)"
$decl = @($a0.cells | Where-Object { $_.declared })
Check ($decl.Count -eq 26 -and @($decl | Where-Object { $_.state -ne 'declared' }).Count -eq 0 -and @($a0.cells | Where-Object { $_.state -eq 'declared' -and -not $_.declared }).Count -eq 0) "(6) 26 cells are declared (12 for nozzle 8, 14 for nozzle 1), all in state declared, and nothing else is"
Check ((Get-Cell $a0 1 8).agreement -eq 'agrees' -and (Get-Cell $a0 2 8).agreement -eq 'agrees') "(6) agrees: the arithmetic puts nozzle 8's G past the X LOW limit at feeders 1 and 2, the very end the declaration describes"
Check ((Get-Cell $a0 4 8).agreement -eq 'other' -and (@((Get-Cell $a0 4 8).violations) -join ",") -eq 'y_max') "(6) other: at feeder 4 nozzle 8 is outside only by Y (y_max), not off the declared end"
Check ((Get-Cell $a0 3 8).agreement -eq 'disagrees' -and (Get-Cell $a0 3 8).in_limits -eq $true -and (Get-Cell $a0 3 8).state -eq 'declared') "(6) disagrees: at feeder 3 the arithmetic puts nozzle 8 INSIDE the limits, which contradicts the owner's word; the cell stays declared and shows the numbers"
Check ((Get-Cell $a0 5 8).agreement -eq 'unknown' -and (Get-Cell $a0 5 8).state -eq 'declared' -and (Get-Cell $a0 5 8).blank -eq 'feeder_not_taught' -and $null -eq (Get-Cell $a0 5 8).gx) "(6) unknown: feeder 5 is not taught, so the declared cell has no numbers and no agreement, and is still declared"
Check ((Get-Cell $a0 34 1).agreement -eq 'agrees' -and (Get-Cell $a0 36 1).agreement -eq 'agrees' -and (Get-Cell $a0 37 1).agreement -eq 'other' -and (Get-Cell $a0 35 1).agreement -eq 'disagrees') "(6) nozzle 1's declared end is the X HIGH limit: 34 and 36 agree (x_max), 37 is another reason (y only), 35 disagrees"
Check ((Get-Cell $a0 3 1).declared -eq $false -and (Get-Cell $a0 3 1).agreement -eq "" -and (Get-Cell $a0 36 8).declared -eq $false) "(6) a pair that is not declared has no agreement, whatever the arithmetic says (feeder 36 is outside for nozzle 8 and is simply out)"
Check ((Get-Cell $a0 36 8).state -eq 'out') "(6) ... an undeclared pair outside the limits is 'out', not 'declared'"
# A declared list handed in, not the server's: the table judges against it (the second bank has its twin ranges: 41-46 for nozzle 8).
Reset-Machine; Write-CovFiles $base
$factsD = Get-CoverageFacts
$factsD.declared_reach = @(@{ nozzle = 3; first = 10; last = 11; side = 'min'; by = 'a test'; on = '2026-11-11' })
$aD = Get-NozzleCoverage $factsD
Check (@($aD.cells | Where-Object { $_.declared }).Count -eq 2 -and (Get-Cell $aD 10 3).state -eq 'declared' -and (Get-Cell $aD 1 8).state -eq 'out' -and (Get-Cell $aD 3 8).state -eq 'ok') "(6) the list handed to the table is the list it judges by (nozzle 3 at feeders 10 and 11 declared; nozzle 8 at feeders 1 and 3 is then outside and inside by arithmetic alone)"

# =====================================================================================================================
# (7) the limit edge
# =====================================================================================================================
$c = Get-Cell $a0 10 1; Check ((Near $c.gx 20.0) -and $c.state -eq 'ok' -and $c.in_limits -eq $true -and (Near $c.margin_mm 0) -and $c.margin_edge -eq 'x_min' -and @($c.violations).Count -eq 0) "(7) feeder 10 (32.5, 200), nozzle 1: G_x is exactly 20, ON the X low limit: inside (inclusive), margin 0, the limit named"
$c = Get-Cell $a0 11 1; Check ((Near $c.gx 19.999) -and $c.state -eq 'out' -and $c.in_limits -eq $false -and (Near $c.margin_mm -0.001) -and $c.margin_edge -eq 'x_min' -and (@($c.violations) -join ",") -eq 'x_min') "(7) feeder 11, one micron past: G_x 19.999, outside, margin -0.001, x_min"
$c = Get-Cell $a0 12 1; Check ((Near $c.gx 660.0) -and $c.state -eq 'ok' -and (Near $c.margin_mm 0) -and $c.margin_edge -eq 'x_max') "(7) feeder 12 (672.5, 200), nozzle 1: G_x exactly 660, ON the X high limit: inside, margin 0, x_max"
$c = Get-Cell $a0 13 1; Check ((Near $c.gx 660.001) -and $c.state -eq 'out' -and (Near $c.margin_mm -0.001) -and $c.margin_edge -eq 'x_max') "(7) feeder 13, one micron past: G_x 660.001, outside, margin -0.001, x_max"
$c = Get-Cell $a0 14 1; Check ((Near $c.gy 20.0) -and $c.state -eq 'ok' -and (Near $c.margin_mm 0) -and $c.margin_edge -eq 'y_min') "(7) feeder 14 (300, 16.75), nozzle 1: G_y exactly 20, ON the Y low limit: inside, y_min"
$c = Get-Cell $a0 15 1; Check ((Near $c.gy 500.0) -and $c.state -eq 'ok' -and (Near $c.margin_mm 0) -and $c.margin_edge -eq 'y_max') "(7) feeder 15 (300, 496.75), nozzle 1: G_y exactly 500, ON the Y high limit: inside, y_max"
$c = Get-Cell $a0 16 1; Check ((Near $c.gx 20.0) -and $c.state -eq 'ok' -and $c.in_limits -eq $true) "(7) rounding comes BEFORE the comparison, as in the run check: G_x 19.9996 is 20.0 and is inside (feeder 16)"
$c = Get-Cell $a0 17 1; Check ((Near $c.gx 19.999) -and $c.state -eq 'out') "(7) ... and 19.9994 is 19.999, a micron outside (feeder 17)"
$minusZero = @($a0.cells | Where-Object { $null -ne $_.margin_mm -and (Near $_.margin_mm 0) -and [BitConverter]::DoubleToInt64Bits([double]$_.margin_mm) -ne 0 })
Check ($minusZero.Count -eq 0 -and @($a0.cells | Where-Object { $null -ne $_.margin_mm -and (Near $_.margin_mm 0) }).Count -ge 4) "(7) no margin of 0 in the answer is -0 (at least four cells stand exactly on a limit)"

# =====================================================================================================================
# (8) the datum
# =====================================================================================================================
$fr = Get-FeederRow $a0 20
Check ($fr.taught_old_datum -eq $true -and $fr.datum_state -eq 'old' -and $fr.datum_id -eq 'D0' -and $fr.datum_source -eq 'corner_manual') "(8) feeder 20, taught under D0 by hand while D1 (switch_home) is in force: taught_old_datum, datum_state old"
$fr = Get-FeederRow $a0 21
Check ($fr.taught_old_datum -eq $false -and $fr.datum_state -eq 'current' -and $fr.datum_id -eq 'D2') "(8) feeder 21, taught under D2 (switch_home) while D1 (switch_home) is in force: the SAME frame, the run check's own rule (two home-switch datums are one frame): current"
$fr = Get-FeederRow $a0 22
Check ($fr.taught_old_datum -eq $false -and $fr.datum_state -eq 'current') "(8) feeder 22, taught under the datum in force: current"
$fr = Get-FeederRow $a0 5
Check ($fr.taught -eq $false -and $fr.taught_old_datum -eq $false -and $fr.datum_state -eq "" -and $null -eq $fr.datum_id) "(8) a feeder that is not taught has no datum state (nothing to compare)"
Check ((Get-Cell $a0 20 1).state -eq 'ok' -and (Near (Get-Cell $a0 20 1).gx (Get-Cell $a0 22 1).gx)) "(8) an old-datum pocket still has its numbers (they are the pocket as taught), and its cell is not hidden: the feeder row says it may have moved"
# The rule, one fixture per branch (Test-RunOtherDatum is the run check's own function).
$ruleOk = (Test-RunOtherDatum 'D0' 'corner_manual' 'D1' 'switch_home') -and -not (Test-RunOtherDatum 'D2' 'switch_home' 'D1' 'switch_home') -and -not (Test-RunOtherDatum 'D1' 'corner_manual' 'D1' 'corner_manual') -and -not (Test-RunOtherDatum 'D0' 'x' '' '') -and (Test-RunOtherDatum 'D2' 'switch_home' 'D1' 'corner_manual')
Check $ruleOk "(8) the rule the table asks: different ids are another datum unless both are switch_home; with no datum in force there is nothing to compare"
Reset-Machine; Write-CovFiles $base
$machineState.datum_id = ''; $machineState.datum_source = ''; $machineState.datum_set = $false
$aN = Get-NozzleCoverageFor $null $null
Note-Answer $aN
Check ($aN.datum.id -eq '' -and $aN.datum.set -eq $false -and (Get-FeederRow $aN 20).taught_old_datum -eq $false -and (Get-FeederRow $aN 20).datum_state -eq 'no_datum' -and (Get-FeederRow $aN 3).datum_state -eq 'no_datum' -and $aN.counts.feeders_old_datum -eq 0) "(8) with no datum in force no feeder is old and every taught feeder says no_datum: the table does not claim a comparison it could not make"
Reset-Machine; Write-CovFiles $base
$machineState.datum_set = $false
$aS = Get-NozzleCoverageFor $null $null
Check ($aS.datum.set -eq $false -and (Get-FeederRow $aS 22).datum_state -eq 'no_datum' -and (Get-FeederRow $aS 20).datum_state -eq 'old') "(8) a datum id that is not set (datum_set false) is no_datum for a pocket under the same id; a pocket under another is still old by the rule"

# =====================================================================================================================
# (9) the nozzle-order block
# =====================================================================================================================
$ord = $a0.order
Check ($ord.state -eq 'ok' -and $ord.direction -eq 'ascending' -and (@($ord.by_tip_x) -join ",") -eq "1,2,3,4,5,6,7,8" -and @($ord.crossings).Count -eq 0 -and $ord.declared_agrees -eq $true -and @($ord.unplaced).Count -eq 0) "(9) the base world: tip X rises with the nozzle number (ascending), the owner's declared reach agrees (nozzle 8 has the largest tip X, nozzle 1 the smallest), no crossing"
Check ((Near $ord.nozzles[0].tip_dx_mm 12.5) -and $null -eq $ord.nozzles[0].gap_mm -and (Near $ord.nozzles[1].gap_mm 22.25) -and (Near $ord.nozzles[2].gap_mm 21.95) -and (Near $ord.gap_min_mm 21.9) -and (Near $ord.gap_max_mm 22.25)) "(9) tip X of nozzle 1 is 12.5, the gaps are the differences (22.25, 21.95, ...), the smallest 21.9 and the largest 22.25"
Check (Near $ord.gap_median_mm 21.95) ("(9) the median gap of the 7 gaps (21.9 21.9 21.9 21.95 22 22.1 22.25) is the middle one, exactly 21.95 (" + $ord.gap_median_mm + ")")
function New-OrderRows($tips) { $o = New-Object System.Collections.ArrayList; $i = 1; foreach ($t in $tips) { [void]$o.Add([ordered]@{ nozzle = $i; tip_dx_mm = $t; tip_dy_mm = 0.0; blank = $(if ($null -eq $t) { 'offset_missing' } else { '' }) }); $i++ }; return @($o.ToArray()) }
$decl4 = @(@{ nozzle = 4; side = 'min' }, @{ nozzle = 1; side = 'max' })
function Get-OrderNoted($rows, $decl) { $o = Get-CoverageOrder $rows $decl; $script:seen.directions[[string]$o.direction] = $true; return $o }
$o = Get-OrderNoted (New-OrderRows @(10.0, 20.0, 30.0, 40.0)) @(); Check ($o.direction -eq 'ascending' -and $o.state -eq 'ok' -and $null -eq $o.declared_agrees) "(9) ascending with no declared pair to compare: ok, declared_agrees null"
$o = Get-OrderNoted (New-OrderRows @(40.0, 30.0, 20.0, 10.0)) @(); Check ($o.direction -eq 'descending' -and $o.state -eq 'check' -and (@($o.by_tip_x) -join ",") -eq "4,3,2,1") "(9) descending (the heads' numbering reversed): state check, and the order by tip X is listed"
$o = Get-OrderNoted (New-OrderRows @(10.0, 30.0, 20.0, 40.0)) @(); Check ($o.direction -eq 'mixed' -and $o.state -eq 'check' -and @($o.crossings).Count -eq 1 -and (@($o.crossings[0]) -join ",") -eq "2,3" -and (@($o.by_tip_x) -join ",") -eq "1,3,2,4") "(9) mixed: the one pair that goes against the row (nozzles 2 and 3) is named, and by_tip_x is the sorted order"
$o = Get-OrderNoted (New-OrderRows @(10.0, 10.0, 30.0)) @(); Check ($o.direction -eq 'mixed' -and @($o.crossings).Count -eq 1 -and (@($o.crossings[0]) -join ",") -eq "1,2") "(9) two nozzles with the same tip X (a zero gap) are a crossing: they cannot both be where they are"
# the branches the base world never reaches: a mixed row that runs DOWN, a mixed row whose ends are level, an even number of gaps, ties, and several declared pairs
$o = Get-OrderNoted (New-OrderRows @(40.0, 45.0, 30.0, 10.0)) @(); Check ($o.direction -eq 'mixed' -and @($o.crossings).Count -eq 1 -and (@($o.crossings[0]) -join ",") -eq "1,2") "(9) mixed with the row going DOWN overall (40 to 10): the one pair that goes UP (nozzles 1 and 2) is the crossing, not the pairs that go down"
$o = Get-OrderNoted (New-OrderRows @(40.0, 40.0, 30.0, 10.0)) @(); Check ($o.direction -eq 'mixed' -and @($o.crossings).Count -eq 1 -and (@($o.crossings[0]) -join ",") -eq "1,2") "(9) ... and with the row going down a zero gap (nozzles 1 and 2 at the same X) is a crossing too"
$o = Get-OrderNoted (New-OrderRows @(10.0, 30.0, 20.0, 10.0)) @(); Check ($o.direction -eq 'mixed' -and @($o.crossings).Count -eq 3 -and (@($o.crossings | ForEach-Object { @($_) -join "-" }) -join ",") -eq "1-2,2-3,3-4") "(9) mixed with LEVEL ends (the first and the last tip at the same X): no direction to go against, so every pair is named a crossing"
$o = Get-OrderNoted (New-OrderRows @(0.0, 10.0, 30.0, 60.0, 110.0)) @(); Check ((Near $o.gap_median_mm 25) -and (Near $o.gap_min_mm 10) -and (Near $o.gap_max_mm 50) -and $o.direction -eq 'ascending') "(9) an EVEN number of gaps (10 20 30 50): the median is the mean of the two middle ones, 25 (not the lower 20 or the upper 30)"
$o = Get-OrderNoted (New-OrderRows @(0.0, 10.0)) @(); Check ((Near $o.gap_median_mm 10) -and (Near $o.gap_min_mm 10) -and (Near $o.gap_max_mm 10)) "(9) one gap: it is the minimum, the maximum and the median"
$o = Get-OrderNoted (New-OrderRows @(20.0, 10.0, 15.0, 20.0)) $decl4; Check ($o.declared_agrees -eq $false -and $o.state -eq 'check') "(9) a TIE is not agreement: nozzle 4 (cannot reach the low end) at the same tip X as nozzle 1 (cannot reach the high end) disagrees with the declared reach"
$declMany = @(@{ nozzle = 4; side = 'min' }, @{ nozzle = 2; side = 'min' }, @{ nozzle = 1; side = 'max' })
$o = Get-OrderNoted (New-OrderRows @(20.0, 10.0, 30.0, 40.0)) $declMany; Check ($o.declared_agrees -eq $false -and $o.state -eq 'check') "(9) two nozzles that cannot reach the low end, one pair against the declaration (nozzle 2 at 10 under nozzle 1 at 20) and a later pair for it (nozzle 4 at 40): the one disagreement decides, a later agreement does not undo it"
$o = Get-OrderNoted (New-OrderRows @(20.0, 30.0, 5.0, 10.0)) $declMany; Check ($o.declared_agrees -eq $false) "(9) ... and an agreeing pair first (nozzle 2 at 30 over nozzle 1 at 20) with a disagreeing one after it (nozzle 4 at 10) is a disagreement too"
$o = Get-OrderNoted (New-OrderRows @(10.0, 20.0, 30.0, 40.0)) $declMany; Check ($o.declared_agrees -eq $true -and $o.state -eq 'ok') "(9) every pair for the declaration: agrees"
$declManyMax = @(@{ nozzle = 4; side = 'min' }, @{ nozzle = 1; side = 'max' }, @{ nozzle = 2; side = 'max' })
$o = Get-OrderNoted (New-OrderRows @(10.0, 50.0, 30.0, 40.0)) $declManyMax; Check ($o.declared_agrees -eq $false) "(9) two nozzles that cannot reach the HIGH end: nozzle 4 at 40 is over nozzle 1 at 10 and under nozzle 2 at 50, a disagreement"
$o = Get-OrderNoted (New-OrderRows @(10.0, 20.0, 30.0, 40.0)) @(@{ nozzle = 4; side = 'min' }, @{ nozzle = 9; side = 'max' }); Check ($null -eq $o.declared_agrees) "(9) a declared nozzle with no tip (nozzle 9 is not in the row) cannot be compared: null, not agreement"
$o = Get-OrderNoted (New-OrderRows @(10.0, 20.0, 30.0, 40.0)) @(@{ nozzle = 3; side = 'min' }, @{ nozzle = 3; side = 'max' }); Check ($null -eq $o.declared_agrees) "(9) the same nozzle on both sides is skipped, not compared with itself"
$o = Get-OrderNoted (New-OrderRows @(10.0)) @(); Check ($o.direction -eq 'single' -and $o.state -eq 'unknown' -and $null -eq $o.gap_min_mm -and @($o.nozzles).Count -eq 1) "(9) one nozzle with a tip: direction single, state unknown, no gaps"
$o = Get-OrderNoted (New-OrderRows @($null, $null)) @(); Check ($o.direction -eq 'unknown' -and $o.state -eq 'unknown' -and @($o.nozzles).Count -eq 0 -and (@($o.unplaced) -join ",") -eq "1,2") "(9) no nozzle has a tip: direction unknown, every nozzle unplaced"
$o = Get-OrderNoted (New-OrderRows @(10.0, $null, 30.0, 40.0)) @(); Check ($o.direction -eq 'ascending' -and (@($o.unplaced) -join ",") -eq "2" -and @($o.nozzles).Count -eq 3 -and (Near $o.nozzles[1].gap_mm 20)) "(9) a nozzle with no tip is unplaced and left out of the gaps; the others are compared among themselves"
$o = Get-OrderNoted (New-OrderRows @(10.0, 20.0, 30.0, 40.0)) $decl4; Check ($o.declared_agrees -eq $true -and $o.state -eq 'ok') "(9) declared reach for: the nozzle that cannot reach the low-X end (4, side min) has a larger tip X than the one that cannot reach the high end (1, side max)"
$o = Get-OrderNoted (New-OrderRows @(40.0, 30.0, 20.0, 10.0)) $decl4; Check ($o.declared_agrees -eq $false -and $o.state -eq 'check') "(9) declared reach against: reversed offsets disagree with it"
$o = Get-OrderNoted (New-OrderRows @(10.0, 20.0, 30.0, 40.0)) @(@{ nozzle = 4; side = 'min' }); Check ($null -eq $o.declared_agrees) "(9) one side only: nothing to compare, declared_agrees null"
# The state is 'ok' only when the row ascends AND the declaration agrees: a row that ascends against the owner's word (nozzle 2, which cannot reach the low end, with its tip BELOW nozzle 3's, which cannot reach the high end) is 'check'.
$o = Get-OrderNoted (New-OrderRows @(10.0, 20.0, 30.0, 40.0)) @(@{ nozzle = 2; side = 'min' }, @{ nozzle = 3; side = 'max' }); Check ($o.direction -eq 'ascending' -and $o.declared_agrees -eq $false -and $o.state -eq 'check') "(9) an ASCENDING row that goes against the owner's declared reach is state check, not ok (the state needs both)"
$o = Get-OrderNoted (New-OrderRows @(10.0, 20.0, 30.0, 40.0)) @(@{ nozzle = 3; side = 'min' }, @{ nozzle = 2; side = 'max' }); Check ($o.direction -eq 'ascending' -and $o.declared_agrees -eq $true -and $o.state -eq 'ok') "(9) ... and the same row with the declaration the other way round agrees and is ok"
$w = New-CovWorld; $w.calib.nozzles['8'].offset_x_mm = -20.0; $a = Get-Cov $w
Check ($a.order.state -eq 'check' -and $a.order.declared_agrees -eq $false -and $a.order.direction -eq 'mixed') "(9) through the table: nozzle 8 given an offset on the wrong side makes the block say check (display only: the cells are still answered)"
Check ((Get-Cell $a 3 1).state -eq 'ok' -and @($a.cells).Count -eq 640) "(9) ... and nothing is gated by it"
Check ($(Get-CoverageCodes).directions -contains 'single' -and $(Get-CoverageCodes).directions.Count -eq 5) "(9) the order block's directions are the five of Get-CoverageCodes"

# =====================================================================================================================
# (10) the job
# =====================================================================================================================
function New-CovPlacement([int]$idx, [string]$ref, [int]$feeder, [int]$nozzle, [double]$x, [double]$y, [string]$side = 'top') {
    return [ordered]@{ idx = $idx; board_k = 0; ref = $ref; pkg = '0402'; side = $side; feeder = $feeder; nozzle = $nozzle; x_mm = $x; y_mm = $y; rot_deg = 0.0 }
}
function New-CovPlan($placements, [string]$mode = 'air') {
    $list = @($placements)
    $batches = New-Object System.Collections.ArrayList
    foreach ($p in $list) { [void]$batches.Add(@([int]$p.idx)) }
    return [ordered]@{
        v = 1; run_uid = 'b3a9f1c2-5d4e-4f7a-9c1b-0e2d3f4a5b6c'
        job = [ordered]@{ name = 'panel.csv'; sha256 = ('ab' * 32) }
        mode = $mode
        settings = [ordered]@{ batch = 1; pause_each = $true; part_check = 'off' }
        fiducials = [ordered]@{ dx = 0.0; dy = 0.0; theta_deg = 0.0; datum_id = 'D1'; source = 'none' }
        placements = $list
        batches = @($batches.ToArray())
    }
}
function ConvertFrom-PlanObject($plan) { $p = ConvertFrom-RunPlanText (ConvertTo-TestJson $plan); if (-not $p.ok) { throw ("the fixture's plan did not parse: " + $p.why) }; return $p.plan }
$jobParts = @(
    (New-CovPlacement 0 'R1' 3 1 130.0 120.0),
    (New-CovPlacement 1 'R2' 3 4 140.0 120.0),
    (New-CovPlacement 2 'C1' 3 8 160.0 140.0),
    (New-CovPlacement 3 'C2' 5 2 150.0 140.0),
    (New-CovPlacement 4 'C3' 3 2 700.0 120.0),
    (New-CovPlacement 5 'C4' 3 9 150.0 150.0),
    (New-CovPlacement 6 'U1' 3 1 150.0 160.0 'bottom'),
    (New-CovPlacement 7 '=R9' 10 1 100.0 100.0)
)
Reset-Machine; Write-CovFiles $base
$aJ = Get-NozzleCoverageFor (ConvertFrom-PlanObject (New-CovPlan $jobParts)) $null
Note-Answer $aJ
Check ($aJ.ok -eq $true -and $null -ne $aJ.job -and $aJ.job.parts -eq 8 -and @($aJ.job.rows).Count -eq 8 -and $aJ.job.rows_truncated -eq $false -and $aJ.job.rows_shown -eq 8) "(10) a plan in the run check's format gives the table AND the job: 8 parts, 8 rows, none cut"
Check (@($aJ.cells).Count -eq 640 -and (ConvertTo-TestJson $aJ.cells) -eq (ConvertTo-TestJson $a0.cells)) "(10) the table part of a POST answer is the table of a GET answer, cell for cell"
$r = @($aJ.job.rows)
Check ($r[0].state -eq 'ok' -and (Near $r[0].pick_gx 187.5) -and (Near $r[0].pick_gy 43.25) -and (Near $r[0].place_gx 117.5) -and (Near $r[0].place_gy 123.25) -and $r[0].pick_in_limits -eq $true -and $r[0].place_in_limits -eq $true -and $r[0].pick_blank -eq "") "(10) part 0 (feeder 3, nozzle 1, placed at 130, 120): pick G (187.5, 43.25), place G (117.5, 123.25), both inside, state ok"
Check ((Near $r[1].pick_gx 121.4) -and (Near $r[1].pick_gy 43.1) -and (Near $r[1].place_gx 61.4) -and (Near $r[1].place_gy 123.1) -and (Near $r[1].place_margin_mm 41.4) -and $r[1].place_edge -eq 'x_min') "(10) part 1 (nozzle 4): pick G (121.4, 43.1), place G (61.4, 123.1), 41.4 mm from the X low limit at the place"
Check ($r[2].state -eq 'declared' -and $r[2].declared -eq $true -and (Near $r[2].pick_gx 33.5) -and $r[2].place_in_limits -eq $false -and (Near $r[2].place_gx -6.5)) "(10) part 2 (feeder 3, nozzle 8) is DECLARED, with its numbers: the pick is inside and the place is outside by 26.5 mm; the owner's word wins the state"
Check ($r[3].state -eq 'blank' -and $r[3].pick_blank -eq 'feeder_not_taught' -and $null -eq $r[3].pick_gx -and $r[3].place_blank -eq "" -and (Near $r[3].place_gx 115.25) -and $r[3].pick_datum -eq "") "(10) part 3 (feeder 5, not taught): blank, the pick has the reason feeder_not_taught, the place leg is still worked out (115.25), no datum for a pocket that is not taught"
Check ($r[4].state -eq 'out' -and (Near $r[4].place_gx 665.25) -and $r[4].place_in_limits -eq $false -and $r[4].pick_in_limits -eq $true -and (Near $r[4].place_margin_mm -5.25) -and $r[4].place_edge -eq 'x_max') "(10) part 4 placed at X 700 with nozzle 2: G 665.25, 5.25 mm past the X high limit, state out"
Check ($r[5].state -eq 'blank' -and $r[5].pick_blank -eq 'nozzle_not_fitted' -and $r[5].place_blank -eq 'nozzle_not_fitted' -and $null -eq $r[5].pick_gx -and $null -eq $r[5].place_gx) "(10) part 5 (nozzle 9, not fitted on this 8-nozzle head): blank on both legs with nozzle_not_fitted"
Check ($r[6].state -eq 'blank' -and $r[6].pick_blank -eq 'bottom_side_part' -and $r[6].place_blank -eq 'bottom_side_part' -and $r[6].declared -eq $false) "(10) part 6 (a bottom-side part): blank on both legs with bottom_side_part (the machine places the top side only)"
Check ($r[7].ref -eq '=R9' -and $r[7].state -eq 'ok' -and (Near $r[7].pick_gx 20.0) -and (Near $r[7].pick_margin_mm 0) -and $r[7].pick_edge -eq 'x_min') "(10) part 7 (feeder 10, nozzle 1): its pick stands exactly on the X low limit and is inside; the ref is carried as the plan wrote it"
Check ($aJ.job.counts.ok -eq 3 -and $aJ.job.counts.out -eq 1 -and $aJ.job.counts.declared -eq 1 -and $aJ.job.counts.blank -eq 3 -and $aJ.job.parts -eq 8) "(10) the job's counts: ok 3 (parts 0, 1, 7), out 1 (4), declared 1 (2), blank 3 (3, 5, 6) of 8"
$jn = @{}; foreach ($p in @($aJ.job.per_nozzle)) { $jn[[int]$p.nozzle] = $p }
Check ((@($aJ.job.per_nozzle | ForEach-Object { $_.nozzle }) -join ",") -eq "1,2,4,8,9" -and $jn[1].parts -eq 3 -and $jn[1].ok -eq 2 -and $jn[1].blank -eq 1 -and $jn[2].parts -eq 2 -and $jn[2].out -eq 1 -and $jn[2].blank -eq 1 -and $jn[8].declared -eq 1 -and $jn[9].blank -eq 1) "(10) the per-nozzle job summary lists the nozzles the job uses, ascending, with their own counts"
Check ((Near $jn[1].min_place_margin_mm 67.5) -and (Near $jn[1].min_pick_margin_mm 0) -and [BitConverter]::DoubleToInt64Bits([double]$jn[1].min_pick_margin_mm) -eq 0 -and (Near $jn[8].min_place_margin_mm -26.5) -and (Near $jn[8].min_pick_margin_mm 13.5) -and $null -eq $jn[9].min_place_margin_mm -and $null -eq $jn[9].min_pick_margin_mm) "(10) ... and each carries the smallest margins of its place and pick legs, exactly: nozzle 1 place 67.5 (part 7) and pick 0 (part 7, on the limit, +0), nozzle 8 place -26.5 and pick 13.5 (part 2), nozzle 9 (not fitted) none"
Check ((Near $jn[2].min_place_margin_mm -5.25) -and (Near $jn[4].min_pick_margin_mm 23.1)) "(10) ... nozzle 2's smallest place margin is -5.25 (the part past the limit), nozzle 4's smallest pick margin 23.1"

# The pick leg carries the datum state of its feeder (the step's taught_old_datum requirement), and the place leg has no feeder to carry.
$datumParts = @((New-CovPlacement 0 'D20' 20 1 140.0 130.0), (New-CovPlacement 1 'D21' 21 1 140.0 130.0), (New-CovPlacement 2 'D22' 22 1 140.0 130.0), (New-CovPlacement 3 'D5' 5 1 140.0 130.0), (New-CovPlacement 4 'D3' 3 1 140.0 130.0))
Reset-Machine; Write-CovFiles $base
$aDt = Get-NozzleCoverageFor (ConvertFrom-PlanObject (New-CovPlan $datumParts)) $null
$dr = @($aDt.job.rows)
Check ($dr[0].pick_datum -eq 'old' -and $dr[1].pick_datum -eq 'current' -and $dr[2].pick_datum -eq 'current' -and $dr[3].pick_datum -eq "" -and $dr[4].pick_datum -eq 'current') "(10) the pick leg carries its feeder's datum state: feeder 20 (taught under D0 by hand) old, 21 (another home-switch datum) and 22 and 3 current, feeder 5 (not taught) none"
Check ($dr[0].state -eq 'ok' -and (Near $dr[0].pick_gx 287.5)) "(10) ... and a part picked from an old-datum pocket still has its numbers and its state: the datum is a column beside them, not a verdict"
Reset-Machine; Write-CovFiles $base
$machineState.datum_set = $false
$aDt2 = Get-NozzleCoverageFor (ConvertFrom-PlanObject (New-CovPlan $datumParts)) $null
$dr2 = @($aDt2.job.rows)
Check ($dr2[1].pick_datum -eq 'no_datum' -and $dr2[0].pick_datum -eq 'old' -and $dr2[3].pick_datum -eq "") "(10) ... with the datum not set a taught pocket under the same id is no_datum (nothing compared), one under another id is still old"

# A bottom-side part is never 'declared': the machine places the top side only, so its pair is not judged by the owner's reach (feeder 3 and nozzle 8 are a declared pair for a top-side part).
Reset-Machine; Write-CovFiles $base
$aBt = Get-NozzleCoverageFor (ConvertFrom-PlanObject (New-CovPlan @((New-CovPlacement 0 'BOT' 3 8 160.0 140.0 'bottom'), (New-CovPlacement 1 'TOP' 3 8 160.0 140.0 'top')))) $null
$br = @($aBt.job.rows)
Check ($br[0].declared -eq $false -and $br[0].state -eq 'blank' -and $br[0].pick_blank -eq 'bottom_side_part' -and $br[1].declared -eq $true -and $br[1].state -eq 'declared') "(10) a bottom-side part on a declared pair (feeder 3, nozzle 8) is blank with bottom_side_part and NOT declared, the same pair on the top side is declared"

# The blank-reason order. A CELL (a feeder x nozzle pair) names what is wrong for the whole table first - the calibration, then the feeders file - then the nozzle, then the pocket.
$w = New-CovWorld; $w.feedersText = "{ broken"; $w.calib.nozzles['3'].Remove('offset_x_mm'); $a = Get-Cov $w
Check ((@($a.cells | Where-Object { [int]$_.nozzle -eq 3 } | ForEach-Object { $_.blank } | Sort-Object -Unique) -join ",") -eq 'feeders_unreadable' -and (Get-NozzleRow $a 3).blank -eq 'offset_missing') "(5) with feeders.json unreadable AND nozzle 3 with no offset, the cells of nozzle 3 say feeders_unreadable (the whole-table reason comes before the nozzle's), and the nozzle's own row still says offset_missing"
$w = New-CovWorld; $w.calibText = "{ not json"; $w.feedersText = "{ broken"; $a = Get-Cov $w
Check ((@($a.cells | ForEach-Object { $_.blank } | Sort-Object -Unique) -join ",") -eq 'calib_unreadable') "(5) with the calibration AND the feeders file unreadable the calibration is the reason, before the feeders file"
# A PART names its nozzle's own reason for both legs before it looks at the feeder: a part cannot be placed with a nozzle that has no offset, whatever its feeder.
$w = New-CovWorld; $w.feedersText = "{ broken"; $w.calib.nozzles['3'].Remove('offset_x_mm'); Reset-Machine; Write-CovFiles $w
$aBo = Get-NozzleCoverageFor (ConvertFrom-PlanObject (New-CovPlan @((New-CovPlacement 0 'N3' 3 3 150.0 150.0), (New-CovPlacement 1 'N1' 3 1 150.0 150.0)))) $null
Note-Answer $aBo
$bo = @($aBo.job.rows)
Check ($bo[0].pick_blank -eq 'offset_missing' -and $bo[0].place_blank -eq 'offset_missing' -and $bo[1].pick_blank -eq 'feeders_unreadable' -and $bo[1].place_blank -eq "" -and (Near $bo[1].place_gx 137.5)) "(10) a part whose nozzle has no offset says offset_missing on both legs even when feeders.json is unreadable; a part with an offset says feeders_unreadable on its pick leg and still has its place leg"
# ... but a part names what is wrong with the WHOLE calibration before its nozzle's own offset: with no usable calibration, or no top_link, no nozzle has a place at all, and «this nozzle has no offset» would blame the one thing that is not the cause.
$w = New-CovWorld; $w.calibText = "{ not json"; Reset-Machine; Write-CovFiles $w
$aCu = Get-NozzleCoverageFor (ConvertFrom-PlanObject (New-CovPlan @((New-CovPlacement 0 'U1' 3 1 150.0 150.0)))) $null
Note-Answer $aCu
$cu = @($aCu.job.rows)[0]
Check ($cu.pick_blank -eq 'calib_unreadable' -and $cu.place_blank -eq 'calib_unreadable' -and $cu.state -eq 'blank') "(10) with the calibration unreadable a part says calib_unreadable on both legs (the calibration's reason, not offset_missing: no nozzle has an offset to look at)"
$w = New-CovWorld; $w.calib.Remove('top_link'); $w.calib.nozzles['3'].Remove('offset_x_mm'); Reset-Machine; Write-CovFiles $w
$aTl = Get-NozzleCoverageFor (ConvertFrom-PlanObject (New-CovPlan @((New-CovPlacement 0 'T3' 3 3 150.0 150.0), (New-CovPlacement 1 'T1' 3 1 150.0 150.0)))) $null
Note-Answer $aTl
$tl = @($aTl.job.rows)
Check ($tl[0].pick_blank -eq 'top_link_missing' -and $tl[0].place_blank -eq 'top_link_missing' -and $tl[1].pick_blank -eq 'top_link_missing' -and $tl[1].place_blank -eq 'top_link_missing') "(10) with no top_link a part says top_link_missing on both legs, whether or not its own nozzle has an offset (nozzle 3 has none here: still top_link_missing, the cause that comes first)"

# A text from a file is bounded: 120 characters and then '...', and the kind of top_link's source is read from the text as written, not from the cut.
Check ((Limit-CoverageText ('a' * 120)).Length -eq 120 -and (Limit-CoverageText ('a' * 121)).Length -eq 123 -and (Limit-CoverageText ('a' * 121)).EndsWith('...') -and (Limit-CoverageText ('a' * 100) 64).Length -eq 67 -and (Limit-CoverageText "a`tb`nc") -eq 'a b c') "(4) Limit-CoverageText keeps 120 characters, cuts a longer text to 120 and '...', takes a given bound, and replaces control characters"
$w = New-CovWorld; $w.calib.top_link.source = ('imprint ' + ('x' * 100000)); $w.feeders.feeders['3'].datum_id = ('D' * 500); $a = Get-Cov $w
Check ($a.calibration.top_link.source.Length -eq 123 -and $a.calibration.top_link.source_kind -eq 'imprint' -and (Get-FeederRow $a 3).datum_id.Length -eq 67 -and $a.calibration.top_link.source.EndsWith('...')) "(4) a 100000-character top_link source and a 500-character datum id come out at 123 and 67 characters, and the source is still kind imprint"

# A feeder switched off in feeders.json (the run check refuses its parts with feeder_disabled): shown as the row's fact, and the cells are NOT changed by it.
$w = New-CovWorld; $w.feeders.feeders['3'].enabled = $false; $aEn = Get-Cov $w
Check ((Get-FeederRow $aEn 3).enabled -eq $false -and (Get-FeederRow $aEn 4).enabled -eq $true -and (Get-FeederRow $aEn 5).enabled -eq $true -and (Get-FeederRow $a0 3).enabled -eq $true) "(5) a feeder row carries enabled: false for a feeder switched off, true for the others and for a feeder with no record (the default is on)"
Check ((ConvertTo-TestJson (Get-Cell $aEn 3 1)) -eq (ConvertTo-TestJson (Get-Cell $a0 3 1)) -and (Get-Cell $aEn 3 1).state -eq 'ok') "(5) ... and its cells are exactly as if it were on: the table does not apply the switch (that is the run check's), it shows it"
$w = New-CovWorld; $w.feedersText = "{ broken"; $aEn2 = Get-Cov $w
Check ($null -eq (Get-FeederRow $aEn2 3).enabled) "(5) with feeders.json unreadable no feeder says enabled either way: null"
$w = New-CovWorld; $w.feeders.feeders['3'].enabled = $false; Reset-Machine; Write-CovFiles $w; Write-TestText $cycleFile (ConvertTo-TestJson (New-CycleDefaults))
$chkEn = Test-RunPlan (ConvertFrom-PlanObject (New-CovPlan @((New-CovPlacement 0 'R1' 3 1 130.0 120.0)))) $null
Check (@($chkEn.problems | Where-Object { $_.code -eq 'feeder_disabled' }).Count -eq 1) "(5) the run check does refuse a part from that feeder (feeder_disabled): the row's flag and the check's refusal are the same fact"

# The plan the page builds is a plan here, and a field the format does not name is refused by the same shape check.
$pageFixturePath = Join-Path $PSScriptRoot 'fixtures/run_plan_page.json'
$pageText = [System.IO.File]::ReadAllText($pageFixturePath, [System.Text.Encoding]::UTF8)
$pp = ConvertFrom-RunPlanText $pageText
Reset-Machine; Write-CovFiles $base
$aP = Get-NozzleCoverageFor $pp.plan $null
Check ($pp.ok -and $aP.ok -eq $true -and $aP.job.parts -eq 8 -and @($aP.job.rows).Count -eq 8) "(10) the plan the PAGE builds (scripts/fixtures/run_plan_page.json, the run check's fixture) is a plan here: 8 parts, with no second format"
$bad = ConvertFrom-PlanObject (New-CovPlan $jobParts)
$bad | Add-Member -NotePropertyName gantry_x -NotePropertyValue 100.0
Reset-Machine; $aBad = Get-NozzleCoverageFor $bad $null
Check ($aBad.ok -eq $false -and $aBad.invalid -eq $true -and $aBad.stopped -eq $false -and $aBad.why -ne "" -and $aBad.kind -eq 'nozzle_coverage') ("(10) a plan with a field the format does not name (gantry_x) is refused by the run check's shape check, as the answer's invalid with the reason: " + $aBad.why)
$bad2 = ConvertFrom-PlanObject (New-CovPlan $jobParts); $bad2.v = 2
Reset-Machine; $aBad2 = Get-NozzleCoverageFor $bad2 $null
Check ($aBad2.invalid -eq $true) "(10) another schema version is invalid too"

# Parity with the run check: the same plan, the same feeders, the same calibration - every pick and place point the run check computes is the table's.
$script:forbiddenCalls.Clear()
$parts2 = @()
$i = 0
foreach ($f in @(1, 2, 3, 4, 10, 11, 12, 13, 14, 15, 16, 17, 20, 34, 35, 36, 37, 5, 30)) {
    foreach ($n in 1..8) { $parts2 += , (New-CovPlacement $i ("P" + $i) $f $n (100.0 + $n * 10.0) (80.0 + ($f % 7) * 30.0)); $i++ }
}
$partsP = @($parts2)
$planP = ConvertFrom-PlanObject (New-CovPlan $partsP)
Reset-Machine; Write-CovFiles $base
$cyc = New-CycleDefaults
Write-TestText $cycleFile (ConvertTo-TestJson $cyc)
$chk = Test-RunPlan $planP $null
$aPar = Get-NozzleCoverageFor $planP $null
$posRows = @($chk.summary.positions)
Check ($chk.kind -eq 'run_plan_check' -and $posRows.Count -eq $partsP.Count -and @($aPar.job.rows).Count -eq $partsP.Count) ("(10) parity: the run check computes " + $posRows.Count + " positions for the same " + $partsP.Count + " parts the table has rows for (one part per feeder and nozzle)")
$parBad = New-Object System.Collections.ArrayList
for ($k = 0; $k -lt $partsP.Count; $k++) {
    $pr = $posRows[$k]; $jr = $aPar.job.rows[$k]
    foreach ($pair in @(@('pick_x', 'pick_gx'), @('pick_y', 'pick_gy'), @('place_x', 'place_gx'), @('place_y', 'place_gy'))) {
        $rv = $pr.($pair[0]); $tv = $jr.($pair[1])
        if (($null -eq $rv) -ne ($null -eq $tv)) { [void]$parBad.Add("part $k " + $pair[0] + ": run check " + $rv + " table " + $tv) }
        elseif ($null -ne $rv -and [double]$rv -ne [double]$tv) { [void]$parBad.Add("part $k " + $pair[0] + ": run check " + $rv + " table " + $tv) }
    }
    # the soft limits, judged again from the run check's own numbers
    if ($null -ne $pr.pick_x) {
        $inl = ([double]$pr.pick_x -ge 20 -and [double]$pr.pick_x -le 660 -and [double]$pr.pick_y -ge 20 -and [double]$pr.pick_y -le 500)
        if ($jr.pick_in_limits -ne $inl) { [void]$parBad.Add("part $k pick in_limits") }
    }
    if ($null -ne $pr.place_x) {
        $inl = ([double]$pr.place_x -ge 20 -and [double]$pr.place_x -le 660 -and [double]$pr.place_y -ge 20 -and [double]$pr.place_y -le 500)
        if ($jr.place_in_limits -ne $inl) { [void]$parBad.Add("part $k place in_limits") }
    }
}
Check ($parBad.Count -eq 0) ("(10) parity: every pick and place gantry point of 152 parts is the run check's own, to the last digit, and the table's inside/outside is the run check's (" + (($parBad | Select-Object -First 3) -join " | ") + ")")
# By behaviour, the other caller: a Get-RunCalibrationView that moves top_link 1 mm in X moves the RUN CHECK's positions and the table's by the same millimetre, and the check
# reads the view once. A run check that read the file's structure itself would not move.
Copy-Item -LiteralPath Function:\Get-RunCalibrationView -Destination Function:\Get-RunCalibrationViewReal
Set-Item -Path Function:\Get-RunCalibrationView -Value ([scriptblock]::Create('param($calib, $nozzleList) $script:viewCalls++; $v = Get-RunCalibrationViewReal $calib $nozzleList; if ($null -ne $v.top_link) { $v.top_link.x = [double]$v.top_link.x + 1.0 }; return $v'))
Reset-Machine; Write-CovFiles $base
Write-TestText $cycleFile (ConvertTo-TestJson (New-CycleDefaults))
$script:viewCalls = 0
$chkS = Test-RunPlan $planP $null
$checkViewCalls = $script:viewCalls
$script:viewCalls = 0
$aParS = Get-NozzleCoverageFor $planP $null
$tableViewCalls2 = $script:viewCalls
Set-Item -Path Function:\Get-RunCalibrationView -Value (Get-Item Function:\Get-RunCalibrationViewReal).ScriptBlock
Remove-Item -Path Function:\Get-RunCalibrationViewReal
$posS = @($chkS.summary.positions)
$shiftBad = New-Object System.Collections.ArrayList
for ($k = 0; $k -lt $partsP.Count; $k++) {
    foreach ($pair in @(@('pick_x', 'pick_gx'), @('place_x', 'place_gx'))) {
        $rv0 = $posRows[$k].($pair[0]); $rv1 = $posS[$k].($pair[0]); $tv0 = $aPar.job.rows[$k].($pair[1]); $tv1 = $aParS.job.rows[$k].($pair[1])
        if ($null -eq $rv0 -or $null -eq $tv0) { continue }
        if (-not ((Near $rv1 ([double]$rv0 - 1.0)) -and (Near $tv1 ([double]$tv0 - 1.0)))) { [void]$shiftBad.Add("part $k " + $pair[0]) }
    }
}
Check ($checkViewCalls -eq 1 -and $tableViewCalls2 -eq 1 -and $shiftBad.Count -eq 0) ("(1) by behaviour: with Get-RunCalibrationView moving top_link by +1 mm in X, every pick and place X of the run check AND of the table is 1 mm lower, and each reads the view once (check " + $checkViewCalls + ", table " + $tableViewCalls2 + ")" + $(if ($shiftBad.Count -gt 0) { " - not moved: " + (($shiftBad | Select-Object -First 3) -join ", ") } else { "" }))
$decChk = @($chk.problems | Where-Object { $_.code -eq 'nozzle_cannot_reach_feeder' })
$decTab = @($aPar.job.rows | Where-Object { $_.declared })
Check ($decChk.Count -eq $decTab.Count -and $decTab.Count -gt 0) ("(10) parity: the run check's declared-pair findings (" + $decChk.Count + ") are the table's declared parts (" + $decTab.Count + ")")
$tabOut = @($aPar.job.rows | Where-Object { $_.state -eq 'out' })
Check ($tabOut.Count -gt 0 -and @($aPar.job.rows | Where-Object { $_.state -eq 'ok' }).Count -gt 0) "(10) the parity plan has parts in every state worth comparing (ok, out and declared)"

# The rows are bounded; the counts are not.
$big = @()
for ($k = 0; $k -lt 2300; $k++) { $big += , (New-CovPlacement $k ("B" + $k) 3 1 130.0 120.0) }
$planBig = ConvertFrom-PlanObject (New-CovPlan @($big))
Reset-Machine; Write-CovFiles $base
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$aBig = Get-NozzleCoverageFor $planBig $null
$msBig = $sw.ElapsedMilliseconds
Check ($aBig.ok -and $aBig.job.parts -eq 2300 -and $aBig.job.counts.ok -eq 2300 -and $aBig.job.rows_shown -eq 2000 -and @($aBig.job.rows).Count -eq 2000 -and $aBig.job.rows_truncated -eq $true) "(10) 2300 parts: the counts cover all 2300, 2000 rows are listed and the answer says the list is cut"
"INFO the table of 2300 parts took " + $msBig + " ms to work out"
Check ((Get-CoverageLimits).max_job_rows -eq 2000) "(10) the bound is Get-CoverageLimits.max_job_rows (2000)"
$aPer = @($aBig.job.per_nozzle)
Check ($aPer.Count -eq 1 -and $aPer[0].parts -eq 2300) "(10) ... and the per-nozzle summary counts every part, not the listed ones"

# =====================================================================================================================
# (11) the route, as the server runs it
# =====================================================================================================================
$routeBlock = [scriptblock]::Create("foreach (`$once in 1) {`n" + $routeText + "`n}")
$script:sent = $null; $script:sentCount = 0; $script:refusalCount = 0
function Send-Json($obj) { $script:sent = $obj; $script:sentCount++ }
function Send-Refusal([string]$msg, [string]$code = "") { $script:refusalCount++ }
function New-BodyStream([string]$text) { return (New-Object System.IO.MemoryStream (,([System.Text.Encoding]::UTF8.GetBytes($text)))) }
function Invoke-CovRoute([string]$verb, [string]$bodyText = "", [string]$path = "/api/nozzle/coverage", [bool]$hideCoverage = $false, [bool]$throwInCoverage = $false) {
    $script:sent = $null; $script:sentCount = 0; $script:refusalCount = 0
    $urlPath = $path
    $method = $verb
    $request = [pscustomobject]@{ InputStream = (New-BodyStream $bodyText) }
    if ($hideCoverage) { function Get-Command { [CmdletBinding()] param([string]$Name) return $null } }
    if ($throwInCoverage) { function Get-NozzleCoverageFor($plan, $stopPoll = $null) { throw "the table broke: line one`nline two" } }
    . $routeBlock
}
function Get-DirState {
    $o = New-Object System.Collections.ArrayList
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Force | Sort-Object Name)) { [void]$o.Add($f.Name + "|" + $f.Length + "|" + $f.LastWriteTimeUtc.Ticks) }
    return ($o -join ";")
}
function Get-MachineJson { return ((ConvertTo-TestJson @{ m = ($machineState.GetEnumerator() | Sort-Object Name | ForEach-Object { $_.Name + "=" + (ConvertTo-TestJson $_.Value) }); c = (ConvertTo-TestJson $cal); h = (ConvertTo-TestJson $headCfg); z = (ConvertTo-TestJson $zTimingCfg) })) }
function Is-Refusal($s, [string]$code) { return ($null -ne $s -and $s.ok -eq $false -and $s.code -eq $code -and $s.motion -eq $false -and $s.written -eq $false -and [string]$s.error -ne "") }

Reset-Machine; Write-CovFiles $base
Write-TestText $cycleFile (ConvertTo-TestJson (New-CycleDefaults))
$dirBefore = Get-DirState
$machineBefore = Get-MachineJson
$calBytes = [System.IO.File]::ReadAllBytes($calibFile); $fdBytes = [System.IO.File]::ReadAllBytes($feedersFile)
$script:forbiddenCalls.Clear(); $script:zmcCmds.Clear()
Invoke-CovRoute "GET"
Check ($script:sentCount -eq 1 -and $script:refusalCount -eq 0 -and $script:sent.kind -eq 'nozzle_coverage' -and $script:sent.ok -eq $true -and $null -eq $script:sent.job -and @($script:sent.cells).Count -eq 640) "(11) GET answers the table of the taught feeders, with no job"
Check ((ConvertTo-TestJson $script:sent.cells) -eq (ConvertTo-TestJson $a0.cells)) "(11) ... the very table the function makes"
$planText = ConvertTo-TestJson (New-CovPlan $jobParts)
Invoke-CovRoute "POST" $planText
Check ($script:sentCount -eq 1 -and $script:sent.kind -eq 'nozzle_coverage' -and $script:sent.ok -eq $true -and $script:sent.job.parts -eq 8) "(11) POST of a run plan answers the table and the job's 8 parts"
Invoke-CovRoute "POST" ""
Check ($script:sentCount -eq 1 -and $script:sent.ok -eq $true -and $null -eq $script:sent.job) "(11) POST with an empty body is the table alone (no plan)"
Invoke-CovRoute "POST" "   `n"
Check ($script:sentCount -eq 1 -and $script:sent.ok -eq $true -and $null -eq $script:sent.job) "(11) ... a body of only white space too"
Invoke-CovRoute "DELETE"
Check ($script:sentCount -eq 0 -and $script:refusalCount -eq 0) "(11) another verb falls through"
Invoke-CovRoute "GET" "" "/api/nozzle/coverage2"
Check ($script:sentCount -eq 0 -and $script:refusalCount -eq 0) "(11) another path is not this route's"
Check ($script:forbiddenCalls.Count -eq 0) ("(12) the route called no board sender, move, stop, datum, arm, feeder, vacuum, writer or ping (called: " + ($script:forbiddenCalls -join ", ") + ")")
Check ($script:zmcCmds.Count -eq 0) ("(12) the route issued NO ZMC command at all - not even the run check's ?IDLE reads (" + ($script:zmcCmds -join " ") + ")")
Check ($script:syncs -eq 0) "(12) ... and ran no Sync-Hardware-State: a sync can carry out the lost-ZMC stop and clear the homing flag, which a read must not do"
Check ($dirBefore -eq (Get-DirState)) "(12) the folder is as it was: no file written, created or touched (no .bak, no .tmp, nothing)"
Check ([System.BitConverter]::ToString($calBytes) -eq [System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($calibFile)) -and [System.BitConverter]::ToString($fdBytes) -eq [System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($feedersFile))) "(12) nozzle-calibration.json and feeders.json are byte for byte as they were"
Check ($machineBefore -eq (Get-MachineJson)) "(12) the machine state, the calibration, the head config and the Z timing are unchanged"
Check ($script:jlog.Count -eq 0) "(12) nothing is journalled by a table that is answered"
# a ZMC that is lost while the machine is armed: the table says nothing about it and does nothing about it
Reset-Machine; Write-CovFiles $base
$script:controllerConnected = $false
$machineBeforeLost = Get-MachineJson
Invoke-CovRoute "GET"
Check ($script:sentCount -eq 1 -and $script:sent.ok -eq $true -and $script:syncs -eq 0 -and $script:forbiddenCalls.Count -eq 0 -and $script:zmcCmds.Count -eq 0 -and $machineBeforeLost -eq (Get-MachineJson) -and $machineState.armed -eq $true) "(12) a ZMC lost while armed: the table is answered all the same (it reads files), runs no sync, no stop, no ZMC read, and the machine is still armed and as it was"
$script:controllerConnected = $true
# bodies that are not plans
foreach ($b in @(@{ t = "{ nope"; n = 'text that is not JSON' }, @{ t = "[1]"; n = 'a JSON list' }, @{ t = '[{"v":1}]'; n = 'a one-element JSON list' }, @{ t = ('[' + $planText + ']'); n = 'a complete plan wrapped in a list' }, @{ t = "42"; n = 'a bare number' })) {
    Reset-Machine; Invoke-CovRoute "POST" $b.t
    Check ($script:sentCount -eq 1 -and $script:refusalCount -eq 0 -and (Is-Refusal $script:sent 'coverage_body') -and $script:sent.error -like 'Nozzle coverage refused:*Nothing was read.') ("(11) " + $b.n + " is refused with coverage_body, answered as a refusal that leaves no trace (not through Send-Refusal): " + $script:sent.error)
}
Reset-Machine; Invoke-CovRoute "POST" ("x" * 4300000)
Check ($script:sentCount -eq 1 -and (Is-Refusal $script:sent 'coverage_body') -and $script:sent.error -like '*larger than 4194304 bytes*') "(11) a body past 4 MiB is refused by the route with coverage_body, and is not read to the end"
# a plan the shape check refuses
$badText = ConvertTo-TestJson (New-CovPlan $jobParts)
$badText = $badText.Replace('"v":1', '"v":2')
Reset-Machine; Invoke-CovRoute "POST" $badText
Check ($script:sentCount -eq 1 -and (Is-Refusal $script:sent 'coverage_plan_invalid') -and [string]$script:sent.why -ne "" -and $script:sent.error -like 'Nozzle coverage refused: the plan is not a run plan the check accepts (*') ("(11) a plan the run check's shape check refuses is refused with coverage_plan_invalid, with the reason: " + $script:sent.why)
$badText = (ConvertTo-TestJson (New-CovPlan $jobParts)).Replace('"mode":"air"', '"mode":"air","gantry_x":100')
Reset-Machine; Invoke-CovRoute "POST" $badText
Check ($script:sentCount -eq 1 -and (Is-Refusal $script:sent 'coverage_plan_invalid') -and $script:sent.why -like '*gantry_x*') "(11) a plan carrying a gantry position is refused (a plan never carries one: the server works every one out)"
# cycle.ps1 not loaded
Reset-Machine; Invoke-CovRoute "GET" "" "/api/nozzle/coverage" $true
Check ($script:sentCount -eq 1 -and (Is-Refusal $script:sent 'coverage_unavailable') -and $script:sent.error -like '*cycle.ps1 is not loaded*') "(11) without cycle.ps1 the route answers coverage_unavailable and says why"
# the table throws
Reset-Machine
$script:busyWhat = 'something else'
Invoke-CovRoute "GET" "" "/api/nozzle/coverage" $false $true
Check ($script:sentCount -eq 1 -and (Is-Refusal $script:sent 'coverage_failed') -and $script:sent.error -like 'Nozzle coverage failed: the table broke: line one line two*Nothing was sent and nothing was written.') ("(11) a throw is answered coverage_failed, on one line: " + $script:sent.error)
Check (@($script:jlog | Where-Object { $_.kind -eq 'server.exception' }).Count -eq 1 -and $script:jlog.Count -eq 1) "(11) ... and is journalled as an exception, and nothing else is"
Check ($script:busyWhat -eq 'something else' -and $script:forbiddenCalls.Count -eq 0) "(11) ... and `$script:busyWhat is what it was before, even when the table throws, and nothing was sent"
# busyWhat names the table while it runs
Reset-Machine
$script:busyWhat = 'previous busy text'
Invoke-CovRoute "POST" $planText
Check ($script:sent.ok -eq $true -and $script:busyWhat -eq 'previous busy text') "(11) busyWhat is what it was before once the table is answered"
Check ($script:busySeen.Count -ge 1 -and @($script:busySeen | Where-Object { $_ -ne 'reading the nozzle coverage table (nothing moves)' }).Count -eq 0) ("(11) ... and at every stop poll it named the table: " + (@($script:busySeen | Sort-Object -Unique) -join " | "))
# a STOP at every poll point ends it; none after the last
Reset-Machine
Invoke-CovRoute "POST" ((ConvertTo-TestJson (New-CovPlan @($partsP[0..119]))))
$pollsAll = $script:stopCalls
Check ($pollsAll -ge 5 -and $script:sent.ok -eq $true) ("(11) a plan of 120 parts is polled for a STOP " + $pollsAll + " times (before anything is read, while the shape is read, and every 50 parts of the table)")
$stoppedAll = $true; $detail = ""
for ($at = 1; $at -le $pollsAll; $at++) {
    Reset-Machine; $script:stopAtCall = $at; $script:busyWhat = 'before'
    Invoke-CovRoute "POST" ((ConvertTo-TestJson (New-CovPlan @($partsP[0..119]))))
    if (-not ($script:sentCount -eq 1 -and (Is-Refusal $script:sent 'coverage_stopped') -and $script:sent.error -like 'Nozzle coverage stopped:*Nothing was sent.' -and $script:stopCalls -eq $at -and $script:busyWhat -eq 'before' -and $script:refusalCount -eq 0)) { $stoppedAll = $false; $detail += " at $at"; }
}
Check $stoppedAll ("(11) a STOP served at ANY of the " + $pollsAll + " polls ends the work with coverage_stopped, no table, the poll asked no more after it, busyWhat restored" + $detail)
Reset-Machine; $script:stopAtCall = $pollsAll + 1
Invoke-CovRoute "POST" ((ConvertTo-TestJson (New-CovPlan @($partsP[0..119]))))
Check ($script:sent.ok -eq $true -and $script:stopCalls -eq $pollsAll) "(11) ... and a STOP that would come after the last poll does not end it: the answer is whole"
Reset-Machine; $script:stopAtCall = 1; Invoke-CovRoute "GET"
Check (Is-Refusal $script:sent 'coverage_stopped') "(11) GET asks for a STOP before it reads anything, and ends on it"
$stoppedAnswer = New-CoverageStoppedAnswer
Check ($stoppedAnswer.stopped -eq $true -and $stoppedAnswer.ok -eq $false -and $null -eq $stoppedAnswer.cells) "(11) the answer of a stopped table carries no table"
# the stop poll of the pure function, with no server around it
$script:polls = 0
$poll = { $script:polls++; return $false }
Reset-Machine; Write-CovFiles $base
$null = Get-NozzleCoverageFor (ConvertFrom-PlanObject (New-CovPlan @($partsP[0..119]))) $poll
Check ($script:polls -ge 5) "(11) the function polls the scriptblock it is handed (and none is a no-stop: a caller with no poll is never stopped)"
$a = Get-NozzleCoverageFor $null $null
Check ($a.ok -eq $true) "(11) no poll at all is not a stop"

# The job loop's STOP poll, by itself (Get-NozzleCoverage with the placements and a poll, no shape check around it): one ask for every poll_every parts, at part 50, 100, 150.
$pe = [int](Get-RunPlanLimits).poll_every
Check ($pe -eq 50) "(11) the poll cadence is the run check's own, every 50 parts"
$cadence = New-Object System.Collections.ArrayList
foreach ($cnt in @(1, 49, 50, 51, 99, 100, 120, 149, 150)) {
    $pp = @((ConvertFrom-PlanObject (New-CovPlan @($partsP[0..($cnt - 1)]))).placements)
    $script:polls = 0
    Reset-Machine; Write-CovFiles $base
    $f0 = Get-CoverageFacts
    $r0 = Get-NozzleCoverage $f0 $pp ({ $script:polls++; return $false })
    [void]$cadence.Add([string]$cnt + ':' + [string]$script:polls + ':' + [string]([Math]::Floor($cnt / $pe)))
    if ($script:polls -ne [int][Math]::Floor($cnt / $pe) -or $r0.ok -ne $true) { [void]$cadence.Add("WRONG at $cnt") }
}
Check (@($cadence | Where-Object { $_ -like 'WRONG*' }).Count -eq 0) ("(11) the job loop asks for a STOP exactly once for every 50 parts, at the 50th, 100th and 150th, and not before (parts:asked:expected " + ($cadence -join " ") + ")")
$pp120 = @((ConvertFrom-PlanObject (New-CovPlan @($partsP[0..119]))).placements)
$stopAt = @()
foreach ($at in 1, 2) {
    # a closure has a script scope of its own, so the count lives in a hashtable the closure shares by reference
    $ctr = @{ n = 0; at = $at }
    Reset-Machine; Write-CovFiles $base
    $rS = Get-NozzleCoverage (Get-CoverageFacts) $pp120 ({ $ctr.n++; return ($ctr.n -ge $ctr.at) }.GetNewClosure())
    $stopAt += , @($at, $ctr.n, [bool]$rS.stopped, ($null -eq $rS.cells))
}
Check (@($stopAt | Where-Object { -not ($_[2] -eq $true -and $_[3] -eq $true -and $_[1] -eq $_[0]) }).Count -eq 0) "(11) a STOP reported at the 50th part or at the 100th ends the job loop at once (coverage_stopped, no table) and the poll is asked no more after it"

# the code of the page: the same codes the page keeps Persian text for
Check ((@('coverage_body', 'coverage_failed', 'coverage_plan_invalid', 'coverage_stopped', 'coverage_unavailable') -join ",") -eq ((@([regex]::Matches($routeText, 'code = "(coverage_[a-z_]+)"') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)) -join ",")) "(11) the route's refusal codes are exactly coverage_body, coverage_failed, coverage_plan_invalid, coverage_stopped and coverage_unavailable"

# =====================================================================================================================
# (13) the answer as Send-Json sends it
# =====================================================================================================================
Reset-Machine; Write-CovFiles $base
$aFull = Get-NozzleCoverageFor (ConvertFrom-PlanObject (New-CovPlan $jobParts)) $null
$warn = $null
$json = $aFull | ConvertTo-Json -Depth 5 -WarningVariable warn -WarningAction SilentlyContinue
Check (@($warn).Count -eq 0 -or $null -eq $warn) "(13) the answer fits Send-Json's default depth of 5: no level is cut (no truncation warning)"
Check ($json -notmatch '(?<![\d.])-0(\.0+)?(?![\d.])') "(13) no number in the JSON text is -0"
Check ($json -match '"violations":\s*\[\s*"x_min"\s*\]' -or $json -match '"violations":\s*\[\s*"y_max"\s*\]') "(13) a list with ONE element is still a list in the JSON (violations: [\"x_min\"]), not a bare string"
Check ($json -match '"violations":\s*\[\s*\]') "(13) ... and an empty list is [], not null"
$back = $json | ConvertFrom-Json
Check (@($back.cells).Count -eq 640 -and $back.job.parts -eq 8 -and @($back.job.rows).Count -eq 8 -and @($back.declared_reach).Count -eq 4 -and @($back.fitted).Count -eq 8 -and $back.prediction -eq $true -and $back.motion -eq $false) "(13) the JSON reads back whole: 640 cells, 8 parts, 4 declared ranges, 8 fitted nozzles, prediction true, motion false"
$oneFit = Get-CoverageFacts; $oneFit.nozzle_count = 1
$aOne = Get-NozzleCoverage $oneFit (ConvertFrom-PlanObject (New-CovPlan @($jobParts[0]))).placements $null
$jOne = $aOne | ConvertTo-Json -Depth 5
Check ($jOne -match '"fitted":\s*\[\s*1\s*\]' -and $jOne -match '"cells":\s*\[' -and $jOne -match '"per_nozzle":\s*\[' -and $jOne -match '"rows":\s*\[') "(13) one fitted nozzle and one part: fitted, nozzles, cells, per_nozzle and rows are all still arrays in the JSON"
# the culture: a point is a point, in the numbers read from the files and written to the answer
Check ((ConvertTo-TestJson @{ x = 1.5 }) -eq '{"x":1.5}' -and [System.Threading.Thread]::CurrentThread.CurrentCulture.Name -eq 'fa-IR') "(13) this run is under the fa-IR culture, and a number is written with a point"
Check ((Near (Get-Cell $aFull 3 2).gx 165.25) -and (Near (Get-Cell $aFull 12 1).gx 660) -and $json -match '165\.25') "(13) ... the answer's numbers are right under it (feeder 3, nozzle 2: 165.25)"

# =====================================================================================================================
# (2) the codes are the fixtures
# =====================================================================================================================
$codes = Get-CoverageCodes
foreach ($k in @('blank', 'job_blank', 'states', 'offset_states', 'datum_states', 'top_link_sources', 'agreements', 'directions')) {
    $l = @($codes[$k])
    Check ($l.Count -gt 0 -and (@($l | Sort-Object -Unique)).Count -eq $l.Count -and @($l | Where-Object { $_ -notmatch '^[a-z][a-z0-9]*(_[a-z0-9]+)*$' }).Count -eq 0) "(2) Get-CoverageCodes.$k is a list of unique snake_case names ($($l.Count))"
}
Check (@($codes.blank).Count -eq 7 -and @($codes.job_blank).Count -eq 2 -and @($codes.states).Count -eq 4 -and @($codes.offset_states).Count -eq 5 -and @($codes.datum_states).Count -eq 3 -and @($codes.top_link_sources).Count -eq 3 -and @($codes.agreements).Count -eq 4 -and @($codes.directions).Count -eq 5) "(2) 7 blank reasons + 2 more for a part, 4 states, 5 offset states, 3 datum states, 3 top_link source kinds, 4 agreements, 5 directions"
Check (@($codes.blank | Where-Object { @($codes.job_blank) -contains $_ }).Count -eq 0) "(2) no reason is in both the table's list and the job's"
$seenBlank = @($script:seen.blank.Keys | Sort-Object)
$allBlank = @(@($codes.blank) + @($codes.job_blank) | Sort-Object)
Check (($seenBlank -join ",") -eq ($allBlank -join ",")) ("(2) every blank reason the answers showed is in the list, and every one in the list was produced by a fixture (seen: " + ($seenBlank -join ", ") + ")")
Check ((@($script:seen.states.Keys | Sort-Object) -join ",") -eq (@($codes.states | Sort-Object) -join ",")) "(2) every state in the list was shown (ok, out, declared, blank), and no other"
Check ((@($script:seen.offset_states.Keys | Sort-Object) -join ",") -eq (@($codes.offset_states | Sort-Object) -join ",")) ("(2) every offset provenance state was shown: reference, measured, factory, missing, unavailable (seen: " + (@($script:seen.offset_states.Keys | Sort-Object) -join ", ") + ")")
Check ((@($script:seen.datum_states.Keys | Sort-Object) -join ",") -eq (@($codes.datum_states | Sort-Object) -join ",")) "(2) every datum state was shown: current, old, no_datum"
Check ((@($script:seen.top_link_sources.Keys | Sort-Object) -join ",") -eq (@($codes.top_link_sources | Sort-Object) -join ",")) "(2) every top_link source kind was shown: imprint, text, none"
Check ((@($script:seen.agreements.Keys | Sort-Object) -join ",") -eq (@($codes.agreements | Sort-Object) -join ",")) "(2) every agreement was shown: agrees, other, disagrees, unknown"
Check ((@($script:seen.directions.Keys | Sort-Object) -join ",") -eq (@($codes.directions | Sort-Object) -join ",")) ("(2) every direction was shown (seen: " + (@($script:seen.directions.Keys | Sort-Object) -join ", ") + ")")

# =====================================================================================================================
# (13) the golden answer: what the server makes for the base world and the job above, and what the page test is fed
# =====================================================================================================================
$fixturePath = Join-Path $PSScriptRoot 'fixtures/nozzle_coverage_answer.json'
Reset-Machine; Write-CovFiles $base
$goldenAnswer = Get-NozzleCoverageFor (ConvertFrom-PlanObject (New-CovPlan $jobParts)) $null
$goldenText = (ConvertTo-TestJson $goldenAnswer) + "`n"
if ($WriteFixture) { Write-TestText $fixturePath $goldenText; "wrote " + $fixturePath }
$stored = ""
if (Test-Path -LiteralPath $fixturePath) { $stored = [System.IO.File]::ReadAllText($fixturePath, [System.Text.Encoding]::UTF8) }
Check ($stored -eq $goldenText) ("(13) scripts/fixtures/nozzle_coverage_answer.json is exactly what the server answers for the base world and the 8-part job (run with -WriteFixture after a change of the answer, and review the diff)" + $(if ($stored -eq "") { " - no fixture" } else { "" }))
$gj = $stored | ConvertFrom-Json
Check ($gj.kind -eq 'nozzle_coverage' -and @($gj.cells).Count -eq 640 -and $gj.job.parts -eq 8) "(13) the fixture is a whole answer: 640 cells and a job of 8 parts"

# =====================================================================================================================
Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
"checks: " + $total
"failures: " + $fails
if ($fails -gt 0) { exit 1 }
exit 0
