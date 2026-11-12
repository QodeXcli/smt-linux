# Offline test of the journal hooks in webui-server.ps1: what the server records about itself,
# and that recording changes nothing it does. Moves nothing: it never loads zmotion.dll and opens
# no socket except one ping to 127.0.0.1. The controller, the feeder queue, the drives, both UDP
# links and the HTTP listener are replaced by recorders and fakes.
#
# This is journal plan steps 5 and 6. The journal is a RECORD, not a safety function: it stops
# nothing, prevents nothing and detects nothing in time. The machine's protection is unchanged:
#   a single-channel E-stop that needs a person; no external device monitoring (EDM);
#   no guard interlock; no controller- or drive-enforced travel limit;
#   racking (Y1 against Y2) undetected;
#   no software stop reaches the head board's Z lifts or rotations.
# These checks prove what the record keeps and that the stop runs as before, never that
# anything was stopped.
#
# It parses the server and takes the REAL journal block ($journalSync and its worker, the start
# block, Write-Journal, Add-JournalCount, Get-JournalStatus and the helpers), the REAL hooked
# functions (Enter-SafeState, Test-EncoderLimits, Invoke-SoftwareStop, Test-StopRequested,
# Sync-Hardware-State, Try-ConnectZmc, Invoke-Arm, Set-Datum, the loop's Send-Refusal), the REAL
# /api/head/z-zero-here and /api/head/z-home bodies and the loop's 500 catch, with the data root
# in a temporary folder, and checks that:
#   - no hook writes to the pipeline: Test-EncoderLimits still returns exactly one $false,
#     Test-StopRequested exactly one $true or $false, Try-ConnectZmc exactly one bool;
#   - Write-Journal is a no-op with $journalSync = $null, and a broken journal raises nothing;
#   - each hook records its kind, with the data the store reads, after the action it records;
#   - a stop lists every command it sent, in order, the Y2 relink the REAL Disable-Drives and
#     Lock-Gantry send among them, and the safe state the homing route enters for a STOP the
#     same request already took says so (follows_stop), with head.reset after it;
#   - every event is written once, with seq contiguous from 1, in UTF-8 without a BOM, Persian
#     text intact, t in invariant ISO and t_ms the same instant in epoch milliseconds;
#   - the worker's own lines (log.gap, counters, alive, spool.close) wait for the queue to
#     empty and are never stamped earlier than a line before them, and counters goes out in
#     the batch that writes a stop or a safe state;
#   - a torn fragment left in the file stays on its own line when the worker reopens it;
#   - a spool directory that cannot be created raises nothing on this thread, is reported by
#     Get-JournalStatus, and what was queued is written once it can be, followed by a log.gap
#     line for what the full queue dropped;
#   - the queue cap drops and counts, while stop-class kinds still fit;
#   - the spools it wrote pass journal_store.py --check-spool (when a Python is found).
# From journal plan step 6 it also takes the REAL Zmc-Exec (against a stand-in controller that
# answers with a chosen code), the cross-origin check, the configuration routes, Write-CalibFile,
# /api/job/save, the feeder block and its worker, Add-FeederStroke, Move-NozzleZ and the two valve
# routes, and checks that:
#   - a ZMC command answered with a non-zero code is recorded once per 10 s per command head,
#     the next one carrying the count held back, a call that throws likewise, and one answered
#     with 0 never, while Zmc-Exec answers exactly as before;
#   - a cross-origin request is answered 403 as before and recorded at most once per 10 s;
#   - each configuration route records config.changed after the change, before its answer;
#   - a calibration file written, a job saved, record what was written; a refused write nothing;
#   - feeder strokes, vacuum opens and Z downs are counted as COMMANDS, and a frame the feeder
#     worker could not send reaches the counters line as feeder:<n>|send_errors; a fraction of
#     a count is not counted;
#   - server.stop carries what the rate limit still held back;
#   - a NaN or an infinite number in an event (the speed route lets a NaN through) is written
#     as a string, even by a worker whose ConvertTo-Json writes it bare as Windows PowerShell
#     5.1's does (emulated here), so the store accepts the line.
# It prints the enqueue cost and the count cost as INFO lines: re-measure them on the machine PC.
#
#   pwsh -NoProfile -File scripts/test_event_log.ps1
#   (on the machine PC: powershell.exe -NoProfile -File scripts\test_event_log.ps1)
param([string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"))
$ErrorActionPreference = 'Stop'
$serverPath = (Resolve-Path $Server).Path
$storePy = Join-Path (Split-Path -Parent $serverPath) "journal_store.py"
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($serverPath, [ref]$tokens, [ref]$errs)
$top = $ast.EndBlock.Statements
$A = [System.Management.Automation.Language.AssignmentStatementAst]
$F = [System.Management.Automation.Language.FunctionDefinitionAst]
$I = [System.Management.Automation.Language.IfStatementAst]

$journalNames = 'journalDataRoot', 'journalBoot', 'journalSpoolPath', 'journalRoute', 'journalReq', 'journalStopReq',
    'journalRelinkSent', 'journalZmcFailed', 'journalSync', 'journalWorker', 'journalShell', 'journalHandle'
$journalAsts = @($top | Where-Object { $_ -is $A -and $journalNames -contains $_.Left.VariablePath.UserPath })
$journalState = ($journalAsts | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$startIf = $top | Where-Object { $_ -is $I -and $_.Clauses[0].Item1.Extent.Text -eq '$null -ne $journalSync' } | Select-Object -First 1
$want = 'Write-Journal', 'Add-JournalCount', 'Get-JournalStatus', 'Write-JournalZmcConnect', 'Write-JournalServerStart',
    'Write-JournalException', 'Write-JournalHeadReset', 'Enter-SafeState', 'Test-EncoderLimits', 'Invoke-SoftwareStop', 'Test-StopRequested',
    'Sync-Hardware-State', 'Try-ConnectZmc', 'Invoke-Arm', 'Set-Datum',
    # P1 (2026-11-11): Set-Datum names the datum's frame and event through these two (pure: they read the calibration and the homing configuration)
    'New-DatumIdentity', 'Get-HomeFrameSignature',
    # production-cycle plan step 6: what Test-StopRequested calls to tell a STOP from other requests
    'Test-IsStopRequest',
    # production-cycle plan step 7 (review): Test-StopRequested takes its requests through these
    'Take-OneCompletedRequest', 'Add-WaitingRequest', 'Test-IsReadOnlyRequest', 'Test-IsForbiddenRequest',
    'Send-ForbiddenRequest', 'Send-SupersededRequest', 'Write-JournalOutsideRequest',
    # production-cycle plan step 19: Add-WaitingRequest stamps the console-presence time of a status poll through it (Get-MonoMs is below),
    # and the origin and read-only tests recognise an /api/ path whatever its case through Test-IsApiPath (review of step 19)
    'Test-IsConsolePoll', 'Test-IsApiPath',
    # production-cycle plan step 7: the request loop's 500 catch asks it whether a run is active
    'Test-RunActive',
    # step 6
    'Test-JournalRate', 'Get-JournalSuppressed', 'Write-JournalZmcError', 'Write-JournalForbidden', 'Write-JournalJobSaved',
    'Add-FeederStroke', 'Move-NozzleZ', 'Write-CalibFile', 'Read-CalibFile', 'Get-SavedFileExtraCopies', 'Invoke-MachineStateKeep', 'Save-UnreadableDataCopy', 'Get-CalibFrame', 'Test-FiniteNumber',
    # production-cycle plan step 5: the stop core, which Enter-SafeState and Invoke-SoftwareStop are
    'Invoke-Stop', 'Add-StopFrame', 'Send-StopFrame', 'Get-MonoMs', 'New-StopRecord', 'Set-StopHalts', 'Send-StopRapid',
    'Send-StopBoardFrames', 'Stop-HomingSearch',
    # production-cycle plan step 9: the full sync's gantry health, the state file's atomic write and save
    'Test-GantryHealth', 'Write-JsonAtomic', 'Save-MachineState',
    # plan step 9: the gantry-board init's window, which its route opens and closes
    'Start-BoardInit', 'Complete-BoardInit',
    # production-cycle plan step 13: the Z belief Move-NozzleZ records and checks (its down gate, its busy window and the
    # travel count it resets), and the refusal record they return
    'Get-NozzleZDownRefusal', 'Reset-GantryTravelIfClear', 'Test-AnyNozzleBelievedDown', 'Test-NozzleBelievedDown',
    'Set-NozzleZBelief', 'New-ActuatorRefusal',
    # plan step 13 (review of 2026-10-21): the STOP gate every Z move passes first (Get-NozzleZMoveRefusal: Get-StopRefusal in both
    # directions, then the Z-down gate), the superseding of an unsent move's hold (the operator's zero, /api/head/z-zero-here), and
    # the travel's Euclidean length
    'Get-NozzleZMoveRefusal', 'Get-StopRefusal', 'Test-StopFlag', 'Test-ActuatorsHalted', 'Set-NozzleZBeliefSuperseded',
    'Get-GantryMoveLengthMm',
    # P2 (2026-11-11): /api/job/save goes through the job store (the request's query, its bounded body, the checked text, the atomic write)
    'Get-JobLimits', 'Test-JobName', 'Get-JobQuery', 'Get-JobBytesSha256', 'Read-JobText', 'Read-JobRequestBody', 'Write-JobBytesAtomic', 'Save-JobWorking'
# P3 (2026-11-11): Write-CalibFile and Save-JobWorking copy the file they replace into data-history first, so the history functions are loaded too.
$want += @($top | Where-Object { $_ -is $F -and $_.Name -match '-History' } | ForEach-Object { $_.Name })
$want += 'Get-JobPath', 'Get-CalibBodyProblem'
$fnAsts = @($top | Where-Object { $_ -is $F -and $want -contains $_.Name })
$defs = ($fnAsts | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$stateNames = 'cal', 'gantryCfg', 'homingCfg', 'headCfg', 'motionCfg', 'motionLevels', 'motionLimits', 'axisAlarmMask', 'machineState', 'nozzleLetters'
$stateNames += 'script:boardInit', 'script:boardInitGraceMs', 'script:gantrySilentMs', 'script:streamRecorded', 'script:stateSaved', 'script:jsonAtomicBeforeSwap', 'script:machineStateKeep', 'script:machineStateLoadProblem', 'script:machineStateKeepOk'  # H2 (2026-11-11): the keep of an unreadable machine-state.json; plan step 9: the supervision and state-file state (webui-server.ps1)
# plan step 13: the Z timing model the belief's busy windows read (Set-NozzleZBelief)
$stateNames += 'zTimingCfg'
$state = ($top | Where-Object { $_ -is $A -and $stateNames -contains $_.Left.VariablePath.UserPath } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$loop = $top | Where-Object { $_ -is [System.Management.Automation.Language.WhileStatementAst] } | Select-Object -Last 1
$refusalAst = $loop.FindAll({ param($n) $n -is $F -and $n.Name -eq 'Send-Refusal' }, $true) | Select-Object -First 1
# The request's try, inside the loop's pass over the requests it took (production-cycle plan step 7);
# the loop's first top-level try belongs to taking the requests, and has a catch of its own.
$passLoop = $loop.Body.Statements | Where-Object { $_ -is [System.Management.Automation.Language.WhileStatementAst] } | Select-Object -First 1
$loopTry = $passLoop.Body.Statements | Where-Object { $_ -is [System.Management.Automation.Language.TryStatementAst] } | Select-Object -First 1
function Get-Body([string]$path) {
    $if = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -like "`$urlPath -eq `"$path`"*" }, $true) | Select-Object -First 1
    if (-not $if) { throw "handler $path not found" }
    $b = $if.Clauses[0].Item2.Extent.Text
    return $b.Substring(1, $b.Length - 2)
}
$zeroBody = Get-Body "/api/head/z-zero-here"
$zHomeBody = Get-Body "/api/head/z-home"
$statusBody = Get-Body "/api/status"
$homeBody = Get-Body "/api/datum/home"
# The homing route's answer to a head reset a STOP ended, and the REAL Disable-Drives and
# Lock-Gantry (stubbed below; section 1 puts them back for two stops).
$stoppedIf = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '$hi.msg -like "Stopped by the operator*"' }, $true) | Select-Object -First 1
$drivesText = ($top | Where-Object { $_ -is $F -and ($_.Name -eq 'Disable-Drives' -or $_.Name -eq 'Lock-Gantry') } | ForEach-Object { $_.Extent.Text }) -join "`n`n"

$fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}
Check ($journalAsts.Count -eq $journalNames.Count -and $null -ne $startIf -and $fnAsts.Count -eq $want.Count -and $null -ne $refusalAst -and $null -ne $loopTry -and $null -ne $stoppedIf -and $drivesText -match 'function Disable-Drives' -and $drivesText -match 'function Lock-Gantry') "found the journal block, its start, the hooked functions, Send-Refusal, the loop's catch, the homing route's stopped branch and the drive functions ($($journalAsts.Count) assignments, $($fnAsts.Count) functions)"

$base = Join-Path ([System.IO.Path]::GetTempPath()) ("eventlog-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $base | Out-Null
$stateFile = Join-Path $base "machine-state.json"
$GantryIp = "192.168.1.116"; $HeadIp = "192.168.2.116"; $ZmcIp = "127.0.0.1"; $Port = 8080
$controllerConnected = $true; $zmcHandle = [IntPtr]1
. ([scriptblock]::Create($defs))
. ([scriptblock]::Create($state))

# Try-ConnectZmc's controller: a stand-in for zmotion.dll that answers with Rc. The real
# Zmc-Exec (section 6) calls its ZMC_Execute, which answers Reply with ExecRc, or throws.
if (-not ('ZmcHardware' -as [type])) {
    Add-Type -TypeDefinition @"
public class ZmcHardware {
    public static int Rc = 0;
    public static int ExecRc = 0;
    public static bool ExecThrows = false;
    public static string Reply = "";
    public static int ExecCalls = 0;
    public static int ZMC_OpenEth(string ip, out System.IntPtr handle) {
        handle = (Rc == 0) ? new System.IntPtr(1) : System.IntPtr.Zero;
        return Rc;
    }
    public static int ZMC_Execute(System.IntPtr handle, string cmd, uint timeoutMs, System.Text.StringBuilder resp, uint len) {
        ExecCalls++;
        if (ExecThrows) { throw new System.InvalidOperationException("stand-in controller: no answer"); }
        resp.Append(Reply);
        return ExecRc;
    }
}
"@
}

# ------------------------------------ recorders and stubs ------------------------------------
# Every stub is silent on the pipeline, so whatever a real function returns is its own.
$script:log = New-Object System.Collections.ArrayList
$script:zmc = @{}
$script:cancelled = @()
$script:answer = $null
function Zmc-Exec([string]$c) { [void]$script:log.Add($c); if ($script:zmc.ContainsKey($c)) { return $script:zmc[$c] }; return "" }
function Clear-FeederQueue { [void]$script:log.Add("Clear-FeederQueue"); return $script:cancelled }
function Disable-Drives { [void]$script:log.Add("Disable-Drives") }
function Enable-Drives { [void]$script:log.Add("Enable-Drives") }
function Send-Gantry-Udp([string]$c) { [void]$script:log.Add("GANTRY:$c"); return $true }
function Send-Head-Udp([string]$c) { [void]$script:log.Add("HEAD:$c"); return $true }
function Write-JsonTo($resp, $obj) { $script:answer = $obj }
function Send-Json($obj) { $script:answer = $obj }
function Get-HomingBlockers { return @() }
function Test-SwitchHomeAvailable { return $false }
function Test-AxesIdle { return $true }
function Lock-Gantry { return $true }
function Get-AxisStatusText([string]$s) { return "stub" }
function Set-GantryCounters($px, $py) { return $true }
function Test-Armed { return $true }
function Invoke-HeadInit([double]$t) { return @{ ok = $true; homed = @(1, 2); missing = @(3); msg = "Head reset done: 2 of 3 nozzles reached their home sensor. NOT homed: nozzle 3" } }
. ([scriptblock]::Create($refusalAst.Extent.Text))

# The HTTP listener Test-StopRequested polls: every request has already arrived.
$script:pendingCtx = $null
$script:reqPath = "/api/stop"; $script:reqOn = $null
$listener = New-Object psobject
Add-Member -InputObject $listener -MemberType ScriptMethod -Name BeginGetContext -Value {
    param($callback, $st)
    return [pscustomobject]@{ IsCompleted = $true }
}
Add-Member -InputObject $listener -MemberType ScriptMethod -Name EndGetContext -Value {
    param($ar)
    $qs = @{}
    if ($null -ne $script:reqOn) { $qs["on"] = $script:reqOn }
    return [pscustomobject]@{
        Request = [pscustomobject]@{ Url = [uri]("http://localhost:8080" + $script:reqPath); QueryString = $qs }
        Response = "fake response"
    }
}

# Runs $sb with the console captured: .out is what it wrote to the pipeline.
function Invoke-Captured([scriptblock]$sb) {
    $orig = [Console]::Out
    $sw = New-Object System.IO.StringWriter
    [Console]::SetOut($sw)
    try { $out = @(& $sb) } finally { [Console]::SetOut($orig) }
    return [pscustomobject]@{ out = $out; console = @($sw.ToString() -split "\r?\n" | Where-Object { $_ -ne "" }) }
}
function Test-OnlyBool($out, [bool]$want) {
    return (@($out).Count -eq 1 -and $out[0] -is [bool] -and $out[0] -eq $want)
}
function Reset-Machine {
    $machineState.armed = $true
    $machineState.armed_by = "Operator at machine"
    $machineState.gantry_enabled = $true
    $machineState.datum_set = $true
    $machineState.last = "armed"
    $gantryCfg.x_encoder_wired = $false
    $gantryCfg.y_encoders_wired = $false
    $script:log.Clear()
    $script:zmc = @{}
    $script:cancelled = @()
    $script:answer = $null
    $script:pendingCtx = $null
    $script:controllerConnected = $true
    $script:zmcHandle = [IntPtr]1
    # Each case is a request of its own, as the loop numbers them, so a stop in one case is not
    # taken for a stop earlier in the same request by the next (follows_stop).
    $script:journalReq = $script:journalReq + 1
}

# A journal of its own for each case: the REAL block, with the data root in this test's folder.
# Dot-sourced (". Initialize-TestJournal"), so its variables land in this script's scope.
function Initialize-TestJournal([string]$root, [switch]$NoWorker) {
    $DataRoot = $root
    . ([scriptblock]::Create($journalState))
    $journalSync.script = $serverPath
    if (-not $NoWorker) { . ([scriptblock]::Create($startIf.Extent.Text)) }
}
function Wait-Written([long]$n, [int]$ms) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ([long]$journalSync.written -lt $n -and $sw.ElapsedMilliseconds -lt $ms) { Start-Sleep -Milliseconds 20 }
    return ([long]$journalSync.written -ge $n)
}
function Stop-TestJournal([int]$ms) {
    $journalSync.run = $false
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not $journalHandle.IsCompleted -and $sw.ElapsedMilliseconds -lt $ms) { Start-Sleep -Milliseconds 20 }
    $done = [bool]$journalHandle.IsCompleted
    try { $journalShell.Dispose() } catch { }
    return $done
}
function Read-Spool([string]$path) {
    $bytes = [System.IO.File]::ReadAllBytes($path)
    $text = (New-Object System.Text.UTF8Encoding($false)).GetString($bytes)
    $lines = @($text.Split([char]10))
    # The last element is what follows the final newline: "" for a file of complete lines.
    return [pscustomobject]@{ bytes = $bytes; tail = $lines[-1]; lines = @($lines | Select-Object -First ($lines.Count - 1)) }
}
$isoRx = '"t":"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z)"'
function Get-T([string]$line) {
    if ($line -match $isoRx) { return $Matches[1] }
    return ""
}
function Get-EpochOf([string]$iso) {
    $d = [DateTime]::ParseExact($iso, "yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [System.Globalization.CultureInfo]::InvariantCulture,
        ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
    return [long](($d.Ticks - 621355968000000000) / 10000)
}
$python = $null
foreach ($c in @("C:\Python314\python.exe", "python3", "python")) {
    $cmd = Get-Command $c -ErrorAction SilentlyContinue
    if ($cmd) { $python = $cmd.Source; break }
}
function Invoke-CheckSpool([string]$path) {
    $out = & $python -I $storePy --check-spool $path
    $code = $LASTEXITCODE
    return [pscustomobject]@{ code = $code; report = (($out -join "`n") | ConvertFrom-Json) }
}

# A Persian-calendar culture for the worker, where the PC has one: the times must stay Gregorian.
$faCulture = $null
try { $faCulture = [System.Globalization.CultureInfo]::GetCultureInfo("fa-IR") } catch { $faCulture = $null }
$savedCulture = [System.Threading.Thread]::CurrentThread.CurrentCulture
$savedDefault = [System.Globalization.CultureInfo]::DefaultThreadCurrentCulture
if ($faCulture -and $faCulture.Calendar -is [System.Globalization.PersianCalendar]) {
    [System.Globalization.CultureInfo]::DefaultThreadCurrentCulture = $faCulture
    [System.Threading.Thread]::CurrentThread.CurrentCulture = $faCulture
} else {
    "SKIP the worker under fa-IR (no ICU cultures in this run): the invariant-time check below still runs"
}

# =============================== 1. the hooks, and the spool they fill ===============================
. Initialize-TestJournal (Join-Path $base "one")
$expect = New-Object System.Collections.ArrayList
$fa = -join ([char[]]@(0x0646, 0x0627, 0x0632, 0x0644, 0x20, 0x06F3, 0x20, 0x0628, 0x0627, 0x0644, 0x0627))

$r = Invoke-Captured { Write-Journal "note" $fa @{ fa = $fa; n = 3 } "nozzle:3" }
Check ($r.out.Count -eq 0 -and $r.console.Count -eq 0) "Write-Journal writes nothing to the pipeline or the console"
[void]$expect.Add("note")

# Test-EncoderLimits after a following error: exactly one $false, and safe_state recorded.
Reset-Machine
$gantryCfg.x_encoder_wired = $true
$script:zmc["?DPOS(0)"] = [string][int](20.0 * $cal.pulses_per_mm_x)
$script:zmc["?MPOS(0)"] = "0"
$r = Invoke-Captured { Test-EncoderLimits }
Check (Test-OnlyBool $r.out $false) "following error: Test-EncoderLimits still returns exactly one `$false"
$r = Invoke-Captured { -not (Test-EncoderLimits) }
Check (Test-OnlyBool $r.out $true) "... and -not (Test-EncoderLimits) is `$true, as Sync-Hardware-State reads it"
[void]$expect.Add("safe_state"); [void]$expect.Add("safe_state")

# Enter-SafeState with feeders queued, named as /api/arm?on=0 names it. The stop core's order
# (production-cycle plan step 5): the feeders, the vendor boards' frames, then the drives.
$coreOrder = "Clear-FeederQueue,HEAD:106r,GANTRY:101n,GANTRY:102n,GANTRY:106r,Disable-Drives"
Reset-Machine
$script:cancelled = @(3, 17)
$r = Invoke-Captured { Enter-SafeState "Operator disarmed" "operator_disarm" }
Check ($r.out.Count -eq 0 -and (($script:log -join ",") -eq $coreOrder) -and -not $machineState.armed) "Enter-SafeState: nothing on the pipeline, the stop core's actions in its order"
[void]$expect.Add("safe_state")

# Test-StopRequested: STOP, disarm, a jog (busy) and a status poll during homing.
# Not $stopOrder: that name is the server's, which Invoke-Stop reads.
$wantOrder = $coreOrder
Reset-Machine
$script:reqPath = "/api/stop"; $script:reqOn = $null
$r = Invoke-Captured { Test-StopRequested }
Check ((Test-OnlyBool $r.out $true) -and (($script:log -join ",") -eq $wantOrder)) "STOP during homing: exactly one `$true, the stop core's frames with no RAPIDSTOP(2) of its own ahead of them"
[void]$expect.Add("safe_state"); [void]$expect.Add("stop.software")
Reset-Machine
$script:reqPath = "/api/arm"; $script:reqOn = "0"
$r = Invoke-Captured { Test-StopRequested }
Check ((Test-OnlyBool $r.out $true) -and -not $machineState.armed) "disarm during homing: exactly one `$true, and the stop is carried out"
[void]$expect.Add("safe_state"); [void]$expect.Add("stop.software")
Reset-Machine
$script:reqPath = "/api/jog"; $script:reqOn = $null
$r = Invoke-Captured { Test-StopRequested }
Check ((Test-OnlyBool $r.out $false) -and $script:log.Count -eq 0 -and $script:answer.error -like "Busy*") "jog during homing: exactly one `$false, refused as busy, nothing stopped"
[void]$expect.Add("refusal")
# The same watch serves /api/head/z-home's head reset: the same answer, recorded as during it.
Reset-Machine
$script:journalRoute = "/api/head/z-home"
$r = Invoke-Captured { Test-StopRequested }
Check ((Test-OnlyBool $r.out $false) -and $script:log.Count -eq 0 -and $script:answer.error -like "Busy: the gantry is homing*") "jog during /api/head/z-home's head reset: the same busy answer, nothing stopped"
[void]$expect.Add("refusal")
$script:journalRoute = ""
Reset-Machine
$script:reqPath = "/api/status"; $script:reqOn = $null
$r = Invoke-Captured { Test-StopRequested }
Check ((Test-OnlyBool $r.out $false) -and $script:log.Count -eq 0) "status poll during homing: exactly one `$false (and nothing is recorded, checked in the file)"

# /api/stop itself: Invoke-SoftwareStop with no arguments takes its via from the request.
Reset-Machine
$script:journalRoute = "/api/stop"; $script:journalReq = 41
$script:controllerConnected = $false
$r = Invoke-Captured { Invoke-SoftwareStop }
Check ($r.out.Count -eq 0 -and (($script:log -join ",") -eq $wantOrder)) "Invoke-SoftwareStop: nothing on the pipeline, the stop core's frames in its order"
[void]$expect.Add("safe_state"); [void]$expect.Add("stop.software")
$script:journalRoute = ""

# One STOP during the homing route's head reset: the watch's software stop, then the route's
# own branch for it, REAL, in the same request: the safe state again, head.reset, the refusal.
Reset-Machine
$script:journalRoute = "/api/datum/home"
$script:reqPath = "/api/stop"; $script:reqOn = $null
$machineState.homing_active = $true
$r = Invoke-Captured { Test-StopRequested }
$hi = @{ ok = $false; homed = @(1, 2); missing = @(); msg = "Stopped by the operator during the head reset." }
$script:log.Clear()
$r2 = Invoke-Captured { foreach ($once in 1) { . ([scriptblock]::Create($stoppedIf.Extent.Text)) } }
Check ((Test-OnlyBool $r.out $true) -and $r2.out.Count -eq 0 -and (($script:log -join ",") -eq $coreOrder) -and -not $machineState.homing_active -and $script:answer.error -eq $hi.msg) "STOP during the homing route's head reset: the watch stops, then the route enters the safe state and refuses, as before"
[void]$expect.Add("safe_state"); [void]$expect.Add("stop.software"); [void]$expect.Add("safe_state"); [void]$expect.Add("head.reset"); [void]$expect.Add("refusal")
$script:journalRoute = ""

# The REAL Disable-Drives and Lock-Gantry: Y2 found unlinked is relinked after WDOG=0, and the
# stop lists those commands too; then Y2 found linked, and nothing of the first relink is listed.
$savedVerified = $gantryCfg.y2_direction_verified
$gantryCfg.y2_direction_verified = $true
. ([scriptblock]::Create($drivesText))
$relinkLogs = @()
foreach ($linked in "0", "1") {
    Reset-Machine
    $script:journalRoute = "/api/stop"
    $script:zmc["?LINK_AXIS(2)"] = $linked; $script:zmc["?*task"] = "Task:0 Stopped"
    $script:zmc["?UNITS(1)"] = "1"; $script:zmc["?UNITS(2)"] = "1"; $script:zmc["?IDLE(1)"] = "-1"
    $r = Invoke-Captured { Invoke-SoftwareStop }
    $relinkLogs += ,@($script:log)
    Check ($r.out.Count -eq 0) "the REAL Disable-Drives and Lock-Gantry (Y2 link read as $linked): nothing on the pipeline"
    [void]$expect.Add("safe_state"); [void]$expect.Add("stop.software")
}
$script:journalRoute = ""
$gantryCfg.y2_direction_verified = $savedVerified
function Disable-Drives { [void]$script:log.Add("Disable-Drives") }
function Lock-Gantry { return $true }

# Send-Refusal (the loop's own).
Reset-Machine
$r = Invoke-Captured { Send-Refusal "Machine is DISARMED - arm first" }
Check ($r.out.Count -eq 0 -and $script:answer.error -eq "Machine is DISARMED - arm first") "Send-Refusal: nothing on the pipeline, the same answer"
[void]$expect.Add("refusal")

# Try-ConnectZmc: the first failure, not the retries; a success; the first failure after it.
Reset-Machine
$script:controllerConnected = $false; $script:zmcHandle = [IntPtr]::Zero
[ZmcHardware]::Rc = 5
$script:lastConnectTry = [DateTime]::MinValue
$r = Invoke-Captured { Try-ConnectZmc }
Check (Test-OnlyBool $r.out $false) "Try-ConnectZmc, controller refusing: exactly one `$false"
[void]$expect.Add("zmc.connect_failed")
$script:lastConnectTry = [DateTime]::MinValue
$r = Invoke-Captured { Try-ConnectZmc }
Check (Test-OnlyBool $r.out $false) "... and again (a retry, not recorded)"
[ZmcHardware]::Rc = 0
$script:lastConnectTry = [DateTime]::MinValue
$r = Invoke-Captured { Try-ConnectZmc }
Check ((Test-OnlyBool $r.out $true) -and $controllerConnected -and -not $machineState.datum_set) "Try-ConnectZmc, controller answering: exactly one `$true, connected, datum cleared as before"
[void]$expect.Add("zmc.connected")
# An empty address makes the ping itself throw: the catch path, the same everywhere.
$ZmcIp = ""
$script:lastConnectTry = [DateTime]::MinValue
$r = Invoke-Captured { Try-ConnectZmc }
Check (Test-OnlyBool $r.out $false) "Try-ConnectZmc, ping failing: exactly one `$false"
[void]$expect.Add("zmc.connect_failed")
$ZmcIp = "127.0.0.1"

# Sync-Hardware-State: the steady state records nothing; each bypass records once. With
# gantry.zmc_lost_stops true (the default, production-cycle plan step 5) each bypass first enters
# the safe state (its safe_state, then its zmc.* row); with it false, as before, only the flags.
foreach ($lostStops in $true, $false) {
    $gantryCfg.zmc_lost_stops = $lostStops
    $what = $(if ($lostStops) { "zmc_lost_stops true" } else { "zmc_lost_stops false" })
    Reset-Machine
    $script:zmc["?DPOS(0)"] = "0"; $script:zmc["?DPOS(1)"] = "0"; $script:zmc["?LINK_AXIS(2)"] = "1"
    foreach ($ax in 0, 1, 2) { $script:zmc["?AXISSTATUS($ax)"] = "0" }
    $quiet = 0
    for ($k = 0; $k -lt 5; $k++) { $r = Invoke-Captured { Sync-Hardware-State }; $quiet += $r.out.Count }
    Check ($quiet -eq 0 -and $machineState.gantry_enabled -and -not ($script:log -contains "Disable-Drives")) "Sync-Hardware-State, steady state x5 ($what): nothing on the pipeline, no stop (and nothing recorded, checked in the file)"
    $script:log.Clear()
    $script:zmc.Remove("?DPOS(0)")
    $r = Invoke-Captured { Sync-Hardware-State }
    $sent = @($script:log | Where-Object { -not $_.StartsWith("?") }) -join ","
    if ($lostStops) {
        Check ($r.out.Count -eq 0 -and @($r.console | Where-Object { $_ -like "*ZMC stopped answering (ping: Success)" }).Count -eq 1 -and -not $controllerConnected -and -not $machineState.gantry_enabled -and -not $machineState.armed -and $sent -eq $coreOrder -and $machineState.last -like "SAFE STATE: ZMC stopped answering*") "ZMC not answering ($what): the same log line with the ping status, on the console and not the pipeline, then the stop core, disarmed"
        [void]$expect.Add("safe_state")
    } else {
        Check ($r.out.Count -eq 0 -and @($r.console | Where-Object { $_ -like "*ZMC stopped answering (ping: Success)" }).Count -eq 1 -and -not $controllerConnected -and -not $machineState.gantry_enabled -and $machineState.armed -and $sent -eq "") "ZMC not answering ($what): the same log line with the ping status, on the console, the same flags cleared, nothing sent"
    }
    [void]$expect.Add("zmc.not_answering")
    $machineState.gantry_enabled = $true
    $script:lastConnectTry = [DateTime]::Now
    $script:log.Clear()
    $r = Invoke-Captured { Sync-Hardware-State }
    $sent = @($script:log | Where-Object { -not $_.StartsWith("?") }) -join ","
    if ($lostStops) {
        Check ($r.out.Count -eq 0 -and -not $machineState.gantry_enabled -and -not $machineState.armed -and $sent -eq $coreOrder -and $machineState.last -like "SAFE STATE: ZMC connection lost - machine disarmed*") "ZMC connection lost ($what): the stop core, disarmed"
        [void]$expect.Add("safe_state")
    } else {
        Check ($r.out.Count -eq 0 -and -not $machineState.gantry_enabled -and $machineState.armed -and $sent -eq "") "ZMC connection lost ($what): flags cleared, armed left as it was, nothing sent (recorded, not fixed)"
    }
    [void]$expect.Add("zmc.connection_lost")
    Reset-Machine
    $script:zmc["?DPOS(0)"] = "0"; $script:zmc["?DPOS(1)"] = "0"; $script:zmc["?LINK_AXIS(2)"] = "1"; $script:zmc["?*task"] = "Task:0 Running"
    $r = Invoke-Captured { Sync-Hardware-State }
    $sent = @($script:log | Where-Object { -not $_.StartsWith("?") }) -join ","
    if ($lostStops) {
        Check ($r.out.Count -eq 0 -and @($r.console | Where-Object { $_ -like "*ZMC program running again - controller reboot?" }).Count -eq 1 -and -not $machineState.datum_set -and -not $machineState.gantry_enabled -and -not $machineState.armed -and $sent.StartsWith($coreOrder) -and $machineState.last -like "SAFE STATE: ZMC program restarted*") "ZMC program restarted ($what): the same log line, on the console, the stop core, disarmed"
        [void]$expect.Add("safe_state")
    } else {
        Check ($r.out.Count -eq 0 -and @($r.console | Where-Object { $_ -like "*ZMC program running again - controller reboot?" }).Count -eq 1 -and -not $machineState.datum_set -and -not $machineState.gantry_enabled -and $machineState.armed -and -not ($script:log -contains "Disable-Drives") -and $machineState.last -like "ZMC program restarted*") "ZMC program restarted ($what): the same log line, on the console, the same flags cleared, no stop"
    }
    [void]$expect.Add("zmc.program_restarted")
}
$gantryCfg.zmc_lost_stops = $true

# Invoke-Arm and Set-Datum.
Reset-Machine
$script:controllerConnected = $false
$machineState.gantry_enabled = $false
$r = Invoke-Captured { Invoke-Arm }
Check ($r.out.Count -eq 0 -and $machineState.armed -and $script:armGantryMsg -eq "Gantry NOT enabled: ZMC not connected.") "Invoke-Arm: nothing on the pipeline, the same result"
[void]$expect.Add("arm")
Reset-Machine
$r = Invoke-Captured { Set-Datum 12.5 7.25 "switch_home" }
Check ($r.out.Count -eq 0 -and $machineState.datum_source -eq "switch_home") "Set-Datum: nothing on the pipeline, the same datum"
[void]$expect.Add("datum.set")

# The two head routes.
Reset-Machine
foreach ($once in 1) { . ([scriptblock]::Create($zeroBody)) }
Check ($machineState.z_homed -and $script:answer.last -like "Z zero set*") "/api/head/z-zero-here answers as before"
[void]$expect.Add("head.z_zero_asserted")
Reset-Machine
foreach ($once in 1) { . ([scriptblock]::Create($zHomeBody)) }
Check ($machineState.last -like "Head reset done*") "/api/head/z-home answers as before"
[void]$expect.Add("head.reset")

# The loop's 500 catch, with a response that takes the answer.
$script:journalRoute = "/api/jog"; $method = "POST"
$response = [pscustomobject]@{ StatusCode = 200; OutputStream = (New-Object System.IO.MemoryStream) }
Add-Member -InputObject $response -MemberType ScriptMethod -Name Close -Value { }
$catchText = "try { throw 'journal test: something broke' } catch " + $loopTry.CatchClauses[0].Body.Extent.Text
$r = Invoke-Captured { . ([scriptblock]::Create($catchText)) }
$body500 = [System.Text.Encoding]::UTF8.GetString($response.OutputStream.ToArray())
Check ($r.out.Count -eq 0 -and $response.StatusCode -eq 500 -and $body500 -eq "Server Error: journal test: something broke") "the 500 catch answers as before"
[void]$expect.Add("server.exception")
$script:journalRoute = ""

# server.start, and config.file_unreadable when machine-state.json was not read.
$machineStateLoad = "unreadable: test"
# H2 (2026-11-11): the bytes the loader could not read, and the .bak beside them, are KEPT before anything writes over them, and the row says under which names.
[System.IO.File]::WriteAllBytes($stateFile, [System.Text.Encoding]::UTF8.GetBytes('{"calibration": {"scale_x'))
[System.IO.File]::WriteAllBytes($stateFile + ".bak", [System.Text.Encoding]::UTF8.GetBytes('{"calibration": {"scale_x": 100}}'))
$script:machineStateKeep = $null
$script:zmc["?WDOG"] = "0"
$r = Invoke-Captured { Write-JournalServerStart }
Check ($r.out.Count -eq 0) "Write-JournalServerStart writes nothing to the pipeline"
[void]$expect.Add("server.start"); [void]$expect.Add("config.file_unreadable")

# With no journal, every hook is a no-op; with a broken one, nothing raises.
$savedSync = $journalSync
$journalSync = $null
$threw = $null
try {
    Write-Journal "note" "never recorded: no journal"
    Add-JournalCount "feeder:9" "strokes_cmd"
    $st = Get-JournalStatus
    Reset-Machine
    $r = Invoke-Captured { Enter-SafeState "no journal" }
} catch { $threw = $_ }
Check ($null -eq $threw -and $st.state -eq "off" -and $r.out.Count -eq 0 -and -not $machineState.armed) "with `$journalSync = `$null every hook is a no-op and Get-JournalStatus says off"
$journalSync = $savedSync
$savedQueue = $journalSync.queue
$journalSync.queue = "not a queue"
$threw = $null
try { Reset-Machine; $r = Invoke-Captured { Enter-SafeState "broken journal" }; Write-Journal "note" "never recorded: broken queue" } catch { $threw = $_ }
$journalSync.queue = $savedQueue
Check ($null -eq $threw -and $r.out.Count -eq 0 -and -not $machineState.armed -and $machineState.last -eq "SAFE STATE: broken journal") "a broken journal raises nothing and the safe state still runs"

# Counts, and one name the store would refuse (not counted).
Add-JournalCount "feeder:3" "strokes_cmd"
Add-JournalCount "feeder:3" "strokes_cmd"
Add-JournalCount "nozzle:3" "vacuum_open_cmd"
Add-JournalCount "Feeder 3" "strokes_cmd"

# The enqueue cost, over 10000 events.
$n = 10000
$sw = [System.Diagnostics.Stopwatch]::StartNew()
for ($i = 0; $i -lt $n; $i++) { Write-Journal "refusal" "Machine is DISARMED - arm first" @{ i = $i } }
$sw.Stop()
"INFO enqueue cost: {0:N1} us per event over {1} events ({2})" -f ($sw.Elapsed.TotalMilliseconds * 1000 / $n), $n, $PSVersionTable.PSVersion
$events = $expect.Count + $n
$okWritten = Wait-Written $events 120000
$okStopped = Stop-TestJournal 30000
[System.Globalization.CultureInfo]::DefaultThreadCurrentCulture = $savedDefault
[System.Threading.Thread]::CurrentThread.CurrentCulture = $savedCulture
Check ($okWritten -and $okStopped -and $journalSync.error -eq "") "the worker wrote $events events and stopped ($($journalSync.written) written)"

$sp = Read-Spool $journalSync.path
$objs = @($sp.lines | ForEach-Object { $_ | ConvertFrom-Json })
Check (-not ($sp.bytes.Length -ge 3 -and $sp.bytes[0] -eq 0xEF -and $sp.bytes[1] -eq 0xBB -and $sp.bytes[2] -eq 0xBF)) "the spool is UTF-8 without a BOM"
Check ($sp.tail -eq "" -and @($sp.lines | Where-Object { $_.EndsWith([string][char]13) }).Count -eq 0) "every line ends in LF, none in CR LF"
$seqOk = $true
for ($k = 0; $k -lt $objs.Count; $k++) { if ([long]$objs[$k].seq -ne $k + 1) { $seqOk = $false; break } }
Check ($seqOk -and $objs.Count -ge $events + 2) "seq runs 1..$($objs.Count) in file order with no gap and no repeat"
$fill = @($objs | Where-Object { $_.kind -eq "refusal" -and $null -ne $_.data.i })
$distinct = @($fill | ForEach-Object { [int]$_.data.i } | Sort-Object -Unique)
Check ($fill.Count -eq $n -and $distinct.Count -eq $n) "every one of the $n queued events is written exactly once"
$hookKinds = @($objs | Where-Object { -not ($_.kind -eq "refusal" -and $null -ne $_.data.i) -and @("counters", "spool.close", "alive") -notcontains $_.kind } | ForEach-Object { $_.kind })
Check (($hookKinds -join ",") -eq ($expect -join ",")) "the hooks recorded exactly the expected kinds, in order"
if (($hookKinds -join ",") -ne ($expect -join ",")) { "      got:      " + ($hookKinds -join ","); "      expected: " + ($expect -join ",") }
Check ($objs[-1].kind -eq "spool.close") "a clean stop ends the file with spool.close"
Check (@($objs | Where-Object { $_.msg -like "never recorded*" }).Count -eq 0) "nothing was recorded without a journal or through a broken queue"

$badT = 0
for ($k = 0; $k -lt $objs.Count; $k++) { $t = Get-T $sp.lines[$k]; if (-not $t -or (Get-EpochOf $t) -ne [long]$objs[$k].t_ms) { $badT++ } }
Check ($badT -eq 0) "every t is invariant ISO (yyyy-MM-ddTHH:mm:ss.fffZ) and t_ms is the same instant in epoch ms"
$year = [string][DateTime]::UtcNow.Year
Check ((Get-T $sp.lines[0]).StartsWith($year + "-")) "t is Gregorian (year $year)"
Check (@($objs | Where-Object { $_.src -ne "ps" -or $_.v -ne 1 -or $_.boot -ne $journalSync.boot -or $null -eq $_.off }).Count -eq 0) "every line is v 1, src ps, this boot, with off"
# What is guaranteed while events keep arriving: this thread's events are in the order they
# were stamped, and each of the worker's own lines is stamped no earlier than any line before it.
$ownKinds = @("log.gap", "counters", "alive", "spool.close")
$monoBad = @(); $hiMono = [long]-1; $lastEv = [long]-1
for ($k = 0; $k -lt $objs.Count; $k++) {
    $m = [long]$objs[$k].mono_ms
    if ($ownKinds -contains $objs[$k].kind) { if ($m -lt $hiMono) { $monoBad += $k } }
    else { if ($m -lt $lastEv) { $monoBad += $k }; $lastEv = $m }
    if ($m -gt $hiMono) { $hiMono = $m }
}
Check ($monoBad.Count -eq 0) "mono_ms never goes back along the events, and no worker line is stamped before a line ahead of it"
$note = $objs | Where-Object { $_.kind -eq "note" } | Select-Object -First 1
Check ($note.msg -eq $fa -and $note.data.fa -eq $fa -and $note.subj -eq "nozzle:3") "Persian text round-trips (msg and data)"

# What each hook said.
$k = @{}
foreach ($o in $objs) { if (-not $k.ContainsKey($o.kind)) { $k[$o.kind] = New-Object System.Collections.ArrayList }; [void]$k[$o.kind].Add($o) }
$stops = $k["stop.software"]
# frames_sent is the stop core's record: Disable-Drives is a recorder in these cases, so only the
# board frames are in it; the REAL Disable-Drives cases below list the ZMC's after them.
$boardFrames = "106r head,101n gantry,102n gantry,106r gantry"
Check ($stops[0].data.via -eq "homing_watch_stop" -and $stops[0].data.path -eq "/api/stop" -and ($stops[0].data.frames_sent -join ",") -eq $boardFrames -and $stops[0].data.not_reached -eq "head Z lifts and rotations" -and $stops[0].msg -eq "Software STOP: stop frames sent, none acknowledged." -and $stops[0].data.shown -like "SOFTWARE STOP*") "stop.software from the homing watch: via homing_watch_stop, the frames it sent, what it does not reach"
Check ($stops[1].data.via -eq "homing_watch_disarm" -and $stops[1].data.path -eq "/api/arm") "stop.software from a disarm during homing: via homing_watch_disarm"
Check ($stops[2].data.via -eq "api/stop" -and $stops[2].route -eq "/api/stop" -and [long]$stops[2].req -eq 41 -and ($stops[2].data.frames_sent -join ",") -eq $boardFrames -and $stops[2].data.zmc_connected -eq $false) "stop.software from /api/stop: via api/stop, the request's route and number, no ZMC frame while it is not connected"
$safe = $k["safe_state"]
$disarm = $safe | Where-Object { $_.msg -eq "Operator disarmed" } | Select-Object -First 1
Check ($safe[0].msg -like "Axis 0 following error *" -and ($disarm.data.feeders_cancelled -join ",") -eq "3,17" -and $disarm.subj -eq "machine" -and $disarm.st.armed -eq $false -and $disarm.st.en -eq $false) "safe_state: the reason as msg, the feeders cancelled, the state after it"
$dFrames = @($disarm.data.frames)
Check ($disarm.data.cause -eq "operator_disarm" -and $safe[0].data.cause -eq "following_error" -and (($dFrames | ForEach-Object { $_.f }) -join ",") -eq ("013k gantry,0117k gantry," + $boardFrames) -and @($dFrames | Where-Object { $_.ok -ne $true }).Count -eq 0 -and $disarm.data.relink_skipped -eq $false) "safe_state (production-cycle plan step 5): the caller's cause, and the frames it sent, the feeders' rest frames first"
$stopSafe = $safe | Where-Object { $_.msg -eq "Software STOP" } | Select-Object -First 1
$stopIdx = [array]::IndexOf($objs, $stops[0]); $safeIdx = [array]::IndexOf($objs, $stopSafe)
Check ($safeIdx -ge 0 -and $safeIdx -lt $stopIdx) "a stop's safe_state comes before its stop.software (each recorded after its action)"
# The homing route's safe state after the watch's STOP, in the same request.
$again = @($safe | Where-Object { $_.msg -eq "Stopped by the operator during the head reset." })
$againIdx = $(if ($again.Count) { [array]::IndexOf($objs, $again[0]) } else { -1 })
Check ($again.Count -eq 1 -and $again[0].data.follows_stop -eq $true -and $againIdx -ge 2 -and $objs[$againIdx - 1] -eq $stops[3] -and $objs[$againIdx - 2].kind -eq "safe_state" -and $objs[$againIdx - 2].data.follows_stop -eq $false -and $objs[$againIdx - 2].req -eq $again[0].req -and $stops[3].data.via -eq "homing_watch_stop") "the homing route's safe state after a STOP the same request took says follows_stop; the stop's own does not"
Check (@($safe | Where-Object { $_.data.follows_stop -ne $false }).Count -eq 1) "... and no other safe state says it (each case is a request of its own)"
Check ($objs[$againIdx + 1].kind -eq "head.reset" -and $objs[$againIdx + 1].data.via -eq "homing" -and $objs[$againIdx + 1].data.ok -eq $false -and $objs[$againIdx + 2].kind -eq "refusal" -and $objs[$againIdx + 2].msg -eq "Stopped by the operator during the head reset.") "... then head.reset (via homing), after the safe state and never before it, then the refusal"
$relinkSent = @()
foreach ($lg in $relinkLogs) {
    $relinkSent += ,@($lg | Where-Object { $_ -ne "Clear-FeederQueue" -and -not $_.StartsWith("?") } | ForEach-Object { if ($_ -like "GANTRY:*") { $_.Substring(7) + " gantry" } elseif ($_ -like "HEAD:*") { $_.Substring(5) + " head" } else { $_ } })
}
$connect = "CONNECT(" + $gantryCfg.y2_connect_ratio + ", 1)"
Check ((($relinkSent[0] -join ",") -eq ($boardFrames + ",RAPIDSTOP(2),WDOG=0,BASE(2),AXIS_MODE=0,CLUTCH_RATE=1000000," + $connect)) -and (($stops[4].data.frames_sent -join ",") -eq ($relinkSent[0] -join ","))) "a stop that relinks Y2 lists every command it sent, in the order sent: the board frames, then the ZMC's, the relink after WDOG=0 too"
Check ((($relinkSent[1] -join ",") -eq ($boardFrames + ",RAPIDSTOP(2),WDOG=0")) -and (($stops[5].data.frames_sent -join ",") -eq ($relinkSent[1] -join ","))) "... and one that finds Y2 linked lists no relink, not even the previous stop's"
$busy = $k["refusal"] | Where-Object { $_.data.during -eq "homing" } | Select-Object -First 1
Check ($busy.msg -like "Busy:*" -and $busy.data.path -eq "/api/jog" -and @($k["refusal"] | Where-Object { $_.data.path -eq "/api/status" }).Count -eq 0) "refusal while homing: the busy text, during homing, the path; no status poll recorded"
$busyHr = @($k["refusal"] | Where-Object { $_.data.during -eq "head_reset" })
Check ($busyHr.Count -eq 1 -and $busyHr[0].route -eq "/api/head/z-home" -and $busyHr[0].data.path -eq "/api/jog" -and $busyHr[0].msg -eq $busy.msg) "refusal during /api/head/z-home's head reset: during head_reset, its route, the same text"
Check (@($k["refusal"] | Where-Object { $_.msg -eq "Machine is DISARMED - arm first" -and $null -eq $_.data.i }).Count -eq 1) "Send-Refusal records its message"
$cf = $k["zmc.connect_failed"]
Check ($cf.Count -eq 2 -and [int]$cf[0].data.rc -eq 5 -and $cf[0].data.ping -eq "Success" -and $cf[1].data.ping -like "ping failed: *" -and $null -eq $cf[1].data.rc -and $k["zmc.connected"].Count -eq 1) "zmc.connect_failed only for the first failure at start and after a success (rc, ping); zmc.connected once"
# [0] with gantry.zmc_lost_stops true (the default), [1] with it false (before step 5).
$na = $k["zmc.not_answering"][1]
Check ($na.data.ping -eq "Success" -and $na.data.armed_left -eq $true -and $na.data.gantry_was_enabled -eq $true -and $na.subj -eq "zmc" -and $na.data.safe_state -eq $false) "zmc.not_answering (zmc_lost_stops false): the ping status, armed left as it was, the gantry was enabled"
$cl = $k["zmc.connection_lost"][1]; $pr = $k["zmc.program_restarted"][1]
Check ($cl.data.armed_left -eq $true -and $cl.data.gantry_was_enabled -eq $true -and $cl.data.shown -like "SAFE STATE: ZMC connection lost*" -and $pr.data.gantry_was_enabled -eq $true -and $pr.data.armed_left -eq $true -and $pr.msg -like "*nothing reached the drives." -and $cl.data.safe_state -eq $false -and $pr.data.safe_state -eq $false) "zmc.connection_lost and zmc.program_restarted (zmc_lost_stops false): armed_left and gantry_was_enabled"
$lostOk = $true
foreach ($pair in @(@("zmc.not_answering", "zmc_not_answering"), @("zmc.connection_lost", "zmc_lost"), @("zmc.program_restarted", "zmc_restarted"))) {
    $z = $k[$pair[0]][0]
    $zi = [array]::IndexOf($objs, $z)
    $before = $(if ($zi -ge 1) { $objs[$zi - 1] } else { $null })
    if ($null -eq $before -or $before.kind -ne "safe_state" -or $before.data.cause -ne $pair[1] -or $before.data.follows_stop -ne $false -or
        $z.data.safe_state -ne $true -or $z.data.armed_left -ne $false -or $z.msg -notlike "*entered the safe state*") { $lostOk = $false; "      " + $pair[0] + ": " + ($z | ConvertTo-Json -Compress -Depth 4) }
}
Check $lostOk "each ZMC loss (zmc_lost_stops true): its safe_state, with its cause, right before its zmc.* row, which says the server entered the safe state"
$arm = $k["arm"][0]; $ds = $k["datum.set"][0]
Check ($arm.msg -eq "Gantry NOT enabled: ZMC not connected." -and $arm.data.gantry_enabled -eq $false -and $ds.data.source -eq "switch_home" -and [double]$ds.data.x_mm -eq 12.5 -and [double]$ds.data.y_mm -eq 7.25 -and $ds.data.id -match '^sh-[0-9a-f]{10}$' -and $ds.data.event_id.Length -eq 12 -and $ds.data.event_id -ne $ds.data.id -and $ds.data.stable -eq $true -and ([string]$ds.data.signature).StartsWith("v=2;") -and $ds.st.datum -eq $true) "arm and datum.set: the gantry message, the source, the place, the home-switch frame's stable id (P1: sh- and ten hex digits), a separate datum event id, stable true and the signature"
$hr = $k["head.reset"] | Where-Object { $_.data.via -eq "api/head/z-home" } | Select-Object -First 1; $zz = $k["head.z_zero_asserted"][0]
Check ($hr.data.via -eq "api/head/z-home" -and $hr.data.ok -eq $true -and ($hr.data.missing -join ",") -eq "3" -and ($hr.data.homed -join ",") -eq "1,2" -and [int]$zz.data.nozzle_count -eq [int]$headCfg.nozzle_count) "head.reset (via, ok, homed, missing) and head.z_zero_asserted"
$ex = $k["server.exception"][0]
Check ($ex.msg -eq "journal test: something broke" -and $ex.data.route -eq "/api/jog" -and $ex.data.method -eq "POST" -and $ex.data.type -like "*RuntimeException" -and [int]$ex.data.line -gt 0) "server.exception: the message, route, method, type and line"
$ss = $k["server.start"][0]; $cu = $k["config.file_unreadable"][0]
$sha = (Get-FileHash -LiteralPath $serverPath -Algorithm SHA256).Hash.ToLowerInvariant()
Check ($ss.data.script_sha256 -eq $sha -and $ss.data.wdog_at_start -eq "0" -and $ss.data.machine_state_load -eq "unreadable: test" -and [int]$ss.data.port -eq 8080 -and [int]$ss.data.pid -eq $PID -and $ss.data.spool -eq $journalSync.path -and $null -ne $ss.data.is64 -and $ss.data.ps_version) "server.start: the script's sha256, ?WDOG as read, the load result, port, pid, spool"
Check ($cu.data.load -eq "unreadable: test" -and $cu.data.file -eq "machine-state.json") "config.file_unreadable when machine-state.json was not read"
# H2: ... and it names the copies it kept (the damaged file and the last good .bak, which the first save would have pushed out), and the bytes are really there.
$keptMain = @(Get-ChildItem -LiteralPath $base -File -Force | Where-Object { $_.Name -like "machine-state.json.unreadable-*" })
$keptBak = @(Get-ChildItem -LiteralPath $base -File -Force | Where-Object { $_.Name -like "machine-state.json.bak.unreadable-*" })
Check ($keptMain.Count -eq 1 -and $keptBak.Count -eq 1 -and [string]$cu.data.copy -ceq $keptMain[0].Name -and [string]$cu.data.bak_copy -ceq $keptBak[0].Name -and
    [System.IO.File]::ReadAllText($keptMain[0].FullName) -ceq '{"calibration": {"scale_x' -and [System.IO.File]::ReadAllText($keptBak[0].FullName) -ceq '{"calibration": {"scale_x": 100}}' -and
    [string]$cu.msg -like "*Its bytes are kept as machine-state.json.unreadable-*" -and [string]$cu.msg -like "*The .bak beside it, which the first save would have replaced, is kept as machine-state.json.bak.unreadable-*") "H2: config.file_unreadable carries the names of the kept copies (copy, bak_copy), the kept files hold the original bytes, and the message says so"
$cn = @($k["counters"])
$cnSum = @{}
foreach ($o in $cn) { foreach ($p in $o.data.delta.PSObject.Properties) { $cnSum[$p.Name] = [double]$cnSum[$p.Name] + [double]$p.Value } }
Check ($cn.Count -ge 1 -and $cnSum["feeder:3|strokes_cmd"] -eq 2 -and $cnSum["nozzle:3|vacuum_open_cmd"] -eq 1 -and $cnSum.Count -eq 2) "the counts go out in counters lines, without the name the store would refuse"
$pathOne = $journalSync.path
if ($python) {
    $cs = Invoke-CheckSpool $pathOne
    Check ($cs.code -eq 0 -and $cs.report.ok -and [int]$cs.report.valid -eq $objs.Count) "journal_store.py --check-spool accepts the spool ($($cs.report.valid) lines)"
} else { "SKIP journal_store.py --check-spool (no Python found)" }

# =============================== 2. a torn fragment from an earlier crash ===============================
. Initialize-TestJournal (Join-Path $base "two")
[void][System.IO.Directory]::CreateDirectory($journalSync.dir)
$frag = '{"v":1,"src":"ps","boot":"' + $journalSync.boot + '","seq":0,"torn'
[System.IO.File]::WriteAllText($journalSync.path, $frag)
Write-Journal "note" "after the fragment 1"
Write-Journal "note" "after the fragment 2"
$ok = Wait-Written 2 20000
$ok = (Stop-TestJournal 20000) -and $ok
$sp = Read-Spool $journalSync.path
Check ($ok -and $sp.lines[0] -eq $frag -and ($sp.lines[1] | ConvertFrom-Json).msg -eq "after the fragment 1" -and ($sp.lines[1] | ConvertFrom-Json).seq -eq 1) "a torn fragment stays on its own line; the next line starts with seq 1"
if ($python) {
    $cs = Invoke-CheckSpool $journalSync.path
    Check ($cs.code -eq 1 -and @($cs.report.bad).Count -eq 1 -and [int]$cs.report.bad[0].off -eq 0 -and @($cs.report.seq_problems).Count -eq 0 -and [int]$cs.report.valid -eq 3) "... and the store quarantines the fragment alone (one bad line at offset 0, no seq problem)"
}

# =============================== 3. a spool directory that cannot be created ===============================
$blocker = Join-Path $base "blocked"
[System.IO.File]::WriteAllText($blocker, "a file where the data root should be")
. Initialize-TestJournal $blocker
$journalSync.max = 50
$threw = $false
try { for ($i = 0; $i -lt 5; $i++) { Write-Journal "note" ("before " + $i) } } catch { $threw = $true }
$sw = [System.Diagnostics.Stopwatch]::StartNew()
while (-not $journalSync.error -and $sw.ElapsedMilliseconds -lt 10000) { Start-Sleep -Milliseconds 20 }
try { for ($i = 0; $i -lt 60; $i++) { Write-Journal "note" ("while failing " + $i) } } catch { $threw = $true }
$st = Get-JournalStatus
Check (-not $threw -and $st.state -eq "error" -and $st.error -like "the spool file could not be written*" -and [int]$st.dropped -eq 10 -and [int]$st.queued -eq 55 -and [long]$st.written -eq 0) "a disk that refuses: nothing raised here, Get-JournalStatus says error, 55 queued, 10 dropped"
"      " + $st.error.Substring(0, [Math]::Min(110, $st.error.Length))
Remove-Item -LiteralPath $blocker
$ok = Wait-Written 56 20000
$st = Get-JournalStatus
$ok = (Stop-TestJournal 20000) -and $ok
$sp = Read-Spool $journalSync.path
$objs = @($sp.lines | ForEach-Object { $_ | ConvertFrom-Json })
$gapAt = -1; for ($k = 0; $k -lt $objs.Count; $k++) { if ($objs[$k].kind -eq "log.gap") { $gapAt = $k; break } }
Check ($ok -and $st.state -eq "ok" -and $st.error -eq "") "the disk comes back: the worker recovers and the status is ok again"
$failing = @($objs | Where-Object { $_.msg -like "while failing*" } | ForEach-Object { $_.msg })
Check (@($objs | Select-Object -First 5 | Where-Object { $_.msg -like "before *" }).Count -eq 5 -and $failing.Count -eq 50 -and $objs[5].msg -eq "while failing 0" -and $objs[54].msg -eq "while failing 49") "the 5 queued before the failure come first, then the 50 queued while failing, in order"
Check ($gapAt -eq 55 -and [int]$objs[$gapAt].data.dropped -eq 10 -and [int]$objs[$gapAt].data.by_kind.note -eq 10 -and [long]$objs[$gapAt].data.to_ms -ge [long]$objs[$gapAt].data.from_ms -and [long]$objs[$gapAt].data.from_ms -gt 0 -and $objs[-1].kind -eq "spool.close") "... then log.gap (10 dropped, by kind, from/to), after the backlog, and spool.close last"
$monoUp = $true; $tUp = $true
for ($k = 1; $k -lt $objs.Count; $k++) { if ([long]$objs[$k].mono_ms -lt [long]$objs[$k - 1].mono_ms) { $monoUp = $false }; if ([long]$objs[$k].t_ms -lt [long]$objs[$k - 1].t_ms) { $tUp = $false } }
Check ($monoUp -and $tUp -and [long]$objs[$gapAt].t_ms -ge [long]$objs[$gapAt].data.to_ms) "no line's time goes back: log.gap is stamped no earlier than the line before it or its last drop"
if ($python) {
    $cs = Invoke-CheckSpool $journalSync.path
    Check ($cs.code -eq 0 -and $cs.report.ok) "journal_store.py --check-spool accepts the recovered spool"
}

# --- a backlog the worker finds when it starts: its own lines come after it ---
# Events queued (and some dropped) before the worker runs, the last a safe state, with a count:
# the worker writes the events, then log.gap and counters in that same batch, never ahead.
. Initialize-TestJournal (Join-Path $base "three-backlog") -NoWorker
$journalSync.max = 30
for ($i = 0; $i -lt 40; $i++) { Write-Journal "note" ("queued " + $i) }
Add-JournalCount "feeder:2" "strokes_cmd" 3
Write-Journal "safe_state" "backlog: a safe state at the end of it"
$sw = [System.Diagnostics.Stopwatch]::StartNew()
. ([scriptblock]::Create($startIf.Extent.Text))
$ok = Wait-Written 33 9000
$fast = $sw.ElapsedMilliseconds -lt 9500
$ok = (Stop-TestJournal 20000) -and $ok
$sp = Read-Spool $journalSync.path
$objs = @($sp.lines | ForEach-Object { $_ | ConvertFrom-Json })
$bk = @($objs | ForEach-Object { $_.kind })
$want3 = @(@("note") * 30) + @("safe_state", "log.gap", "counters", "spool.close")
Check ($ok -and ($bk -join ",") -eq ($want3 -join ",")) "a backlog: its 30 events and the safe state first, then log.gap, counters and spool.close"
if (($bk -join ",") -ne ($want3 -join ",")) { "      got: " + ($bk -join ",") }
Check ($ok -and $fast -and [int]$objs[32].data.delta.'feeder:2|strokes_cmd' -eq 3 -and [int]$objs[31].data.dropped -eq 10) "... counters in the batch after the safe state, not 10 s on (3 strokes), and the 10 dropped"
$monoUp = $true; $tUp = $true
for ($k = 1; $k -lt $objs.Count; $k++) { if ([long]$objs[$k].mono_ms -lt [long]$objs[$k - 1].mono_ms) { $monoUp = $false }; if ([long]$objs[$k].t_ms -lt [long]$objs[$k - 1].t_ms) { $tUp = $false } }
Check ($monoUp -and $tUp) "... and neither mono_ms nor t_ms goes back anywhere in the file"
if ($python) {
    $cs = Invoke-CheckSpool $journalSync.path
    Check ($cs.code -eq 0 -and $cs.report.ok -and [int]$cs.report.valid -eq $objs.Count) "journal_store.py --check-spool accepts it"
}

# =============================== 4. the queue cap ===============================
. Initialize-TestJournal (Join-Path $base "four") -NoWorker
$journalSync.max = 100
$sw = [System.Diagnostics.Stopwatch]::StartNew()
for ($i = 0; $i -lt 150; $i++) { Write-Journal "note" "x" }
for ($i = 0; $i -lt 1000; $i++) { Write-Journal "stop.software" "Software STOP" }
Write-Journal "safe_state" "over the stop-class margin"
Write-Journal "refusal" "over the cap"
$sw.Stop()
$st = Get-JournalStatus
Check ($journalSync.queue.Count -eq 1100 -and [long]$journalSync.dropped -eq 52 -and $journalSync.droppedKinds["note"] -eq 50 -and $journalSync.droppedKinds["safe_state"] -eq 1 -and $journalSync.droppedKinds["refusal"] -eq 1 -and $journalSync.gap.n -eq 52) "past the cap events are dropped and counted (52), while 1000 stop-class events still fit"
Check ([int]$st.queued -eq 1100 -and [long]$st.dropped -eq 52 -and $sw.ElapsedMilliseconds -lt 30000) "Get-JournalStatus reports the queue and the drops; a full queue never blocks"

# =============================== 5. the source ===============================
$src = [System.IO.File]::ReadAllText($serverPath)
$blockStart = $src.IndexOf("# The journal: what this server did")
$blockEnd = $src.IndexOf('$journalDataRoot = ')
$comment = $src.Substring($blockStart, $blockEnd - $blockStart) -replace "\s*\r?\n#\s*", " "
$residuals = @("RECORD, not a safety function", "single-channel E-stop that needs a person", "(EDM)", "guard interlock", "travel limit", "racking (Y1 against Y2) undetected", "Z lifts or rotations", "no E-stop event")
$gone = @($residuals | Where-Object { $comment.IndexOf($_) -lt 0 })
Check ($blockStart -ge 0 -and $gone.Count -eq 0) "the journal block's comment says it is a record, not a safety function, with every residual"
if ($gone.Count) { "      missing: " + ($gone -join "; ") }
$addType = $src.IndexOf("Add-Type -TypeDefinition `$csharp")
$firstConnect = $src.IndexOf("[void](Try-ConnectZmc)`n`nfunction Zmc-Exec")
if ($firstConnect -lt 0) { $firstConnect = $src.IndexOf("[void](Try-ConnectZmc)") }
Check ($blockStart -lt $addType -and $src.IndexOf("`$journalHandle = `$journalShell.BeginInvoke()") -lt $addType -and $addType -lt $firstConnect) "the journal is set up and its worker started before Add-Type and the first connect"
# Every call, from the parse: a kind that is not a constant could be anything, so it fails here.
$wjCalls = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Write-Journal' }, $true))
$notConst = @($wjCalls | Where-Object { $_.CommandElements.Count -lt 2 -or -not ($_.CommandElements[1] -is [System.Management.Automation.Language.StringConstantExpressionAst]) } | ForEach-Object { $_.Extent.Text })
$kinds = @($wjCalls | Where-Object { $_.CommandElements.Count -ge 2 -and $_.CommandElements[1] -is [System.Management.Automation.Language.StringConstantExpressionAst] } | ForEach-Object { $_.CommandElements[1].Value })
Check ($notConst.Count -eq 0 -and $kinds.Count -ge 18) "every Write-Journal call names its kind as a constant ($($wjCalls.Count) calls)"
if ($notConst.Count) { "      " + ($notConst -join "; ") }
Check (@($kinds | Where-Object { $_ -match '(^|\.)e_?stop' }).Count -eq 0) "no E-stop kind is written"
$hb = $homeBody.IndexOf('Write-JournalHeadReset')
Check ($homeBody -notmatch 'Write-Journal "head\.reset"' -and $zHomeBody -notmatch 'Write-Journal "head\.reset"' -and $hb -gt $homeBody.IndexOf('Enter-SafeState $hi.msg') -and $homeBody.IndexOf('Enter-SafeState $hi.msg') -gt $homeBody.IndexOf('$hi = Invoke-HeadInit')) "the homing route records head.reset after its safe state for a STOP, never before"
$wj = $fnAsts | Where-Object { $_.Name -eq 'Write-Journal' }
$firstStmt = $wj.Body.EndBlock.Statements[0].Extent.Text
$tries = @($wj.Body.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.TryStatementAst] -and $_.CatchClauses.Count -gt 0 })
Check ($firstStmt -eq 'if ($null -eq $journalSync) { return }' -and $tries.Count -eq 1 -and $wj.Body.EndBlock.Statements.Count -eq 2) "Write-Journal returns at once without a journal, and does everything else inside a try with a catch"
$syncAst = $journalAsts | Where-Object { $_.Left.VariablePath.UserPath -eq 'journalSync' }
$inFn = @($fnAsts | Where-Object { $_.Name -like '*Journal*' -and $_.Extent.Text -match 'Stopwatch' })
Check ($syncAst.Extent.Text -match 'clock = \[System\.Diagnostics\.Stopwatch\]::StartNew\(\)' -and $inFn.Count -eq 0) "the journal's clock is created at the top level, in no function"
Check ($statusBody -match '\$machineState\.journal = Get-JournalStatus' -and $statusBody -notmatch 'Write-Journal') "/api/status reports the journal and records nothing"
$zmcExec = $top | Where-Object { $_ -is $F -and $_.Name -eq 'Zmc-Exec' }
$zmcJournal = @([regex]::Matches($zmcExec.Extent.Text, '[^\r\n]*Journal[^\r\n]*') | ForEach-Object { $_.Value.Trim() })
Check ($zmcJournal.Count -eq 2 -and $zmcJournal[0] -eq 'if ($r -ne 0) { Write-JournalZmcError $cmd $r "" }' -and $zmcJournal[1] -eq 'Write-JournalZmcError $cmd $null $_.Exception.Message' -and $zmcExec.Extent.Text -match '\s+return \$sb\.ToString\(\)\.Trim\(\)' -and $zmcExec.Extent.Text -notmatch 'Write-Journal ') "Zmc-Exec records only a non-zero code or a call that throws (step 6), and answers as before"
foreach ($fn in 'Invoke-Stop', 'Invoke-SoftwareStop') {
    $last = ($fnAsts | Where-Object { $_.Name -eq $fn }).Body.EndBlock.Statements[-1].Extent.Text
    Check ($last.StartsWith('Write-Journal "')) "$fn records as its last statement, after every action"
}
$esaStmts = @(($fnAsts | Where-Object { $_.Name -eq 'Enter-SafeState' }).Body.EndBlock.Statements)
Check ($esaStmts.Count -eq 1 -and $esaStmts[0].Extent.Text -eq 'Invoke-Stop $reason $cause') "Enter-SafeState is the stop core and nothing else (production-cycle plan step 5)"
$hd = $homeBody.IndexOf('Write-Journal "homing.done"')
Check ($hd -gt $homeBody.IndexOf('$machineState.last = ("Homed on the sensors') -and $hd -lt $homeBody.LastIndexOf('Send-Json $machineState')) "homing.done is recorded after the homing result is set and before it is answered"
$loopText = $loop.Body.Extent.Text
Check ($loopText.IndexOf('$script:journalReq++') -gt $loopText.IndexOf('$method = $request.HttpMethod') -and $loopText.IndexOf('$script:journalRoute = $urlPath') -gt $loopText.IndexOf('$method = $request.HttpMethod')) "the loop head numbers each request and keeps its path for the record"

# =============================== 6. step 6: execute errors, cross-origin, configuration, counts ===============================
# The pieces step 6 hooks, REAL, with the same kind of recorders: the controller answers through
# the stand-in's ZMC_Execute, a request is a fake carrying a query, a body and headers, and the
# feeder worker runs in a runspace of its own against an address that cannot be sent to.
# The section-1 aliases $A, $F and $I share their names with loop and result variables ($a, $f, $i)
# because PowerShell names ignore case, so this section keeps its own.
$AssignAst = [System.Management.Automation.Language.AssignmentStatementAst]
$FuncAst = [System.Management.Automation.Language.FunctionDefinitionAst]
$IfAst = [System.Management.Automation.Language.IfStatementAst]
. Initialize-TestJournal (Join-Path $base "six")
Reset-Machine
$six = New-Object System.Collections.ArrayList
function Sync-Hardware-State { [void]$script:log.Add("Sync-Hardware-State") }
function Test-HeadReachable { return $true }
function Get-HeadBoardProblem { return "" }
# The gantry board's port check (production-cycle plan step 4) is scripts/test_board_send.ps1's.
function Test-GantryBoardReachable { return $true }
function Test-GantryBoardLive { return $true }
$script:headOk = $true
function Send-Head-Udp([string]$c) { [void]$script:log.Add("HEAD:$c"); return $script:headOk }
$script:gantryOk = $true
function Send-Gantry-Udp([string]$c) { [void]$script:log.Add("GANTRY:$c"); return $script:gantryOk }
. ([scriptblock]::Create(($zmcExec.Extent.Text -replace '^function Zmc-Exec', 'function Invoke-RealZmcExec')))
# One route body as the loop runs it: the request's path and number first, its `continue` caught.
function Invoke-Route([string]$path, [string]$body, [hashtable]$query = @{}, [string]$json = "") {
    $script:journalRoute = $path
    $script:journalReq = $script:journalReq + 1
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    # Url carries the same query as a real request's (P2: the job routes read it through Get-JobQuery, as UTF-8 text).
    $qs = (@($query.Keys | ForEach-Object { [System.Uri]::EscapeDataString([string]$_) + "=" + [System.Uri]::EscapeDataString([string]$query[$_]) }) -join "&")
    $script:request = [pscustomobject]@{ QueryString = $query; Url = [System.Uri]("http://127.0.0.1:8080" + $path + $(if ($qs -ne "") { "?" + $qs } else { "" })); InputStream = (New-Object System.IO.MemoryStream(, $bytes)); Headers = @{} }
    $script:answer = $null
    $null = @(foreach ($once in 1) { . ([scriptblock]::Create($body)) })
    $script:journalRoute = ""
    return [pscustomobject]@{ answer = $script:answer }
}

# --- Test-JournalRate, on a gate table of its own ---
$savedRate = $journalSync.rate
$journalSync.rate = @{}
$h = [long]-1
$o1 = @(Test-JournalRate "unit" 10 ([ref]$h))
$h1 = $h
$heldOut = @(); for ($n6 = 0; $n6 -lt 3; $n6++) { $heldOut += ,@(Test-JournalRate "unit" 10 ([ref]$h)) }
$journalSync.rate["unit"].at = [long]$journalSync.rate["unit"].at - 10001
$o2 = @(Test-JournalRate "unit" 10 ([ref]$h))
Check ((Test-OnlyBool $o1 $true) -and $h1 -eq 0 -and @($heldOut | Where-Object { -not (Test-OnlyBool $_ $false) }).Count -eq 0 -and (Test-OnlyBool $o2 $true) -and $h -eq 3) "Test-JournalRate: exactly one `$true, then exactly one `$false each within 10 s, then `$true with the 3 held back"
[void](Test-JournalRate "unit" 10 ([ref]$h)); [void](Test-JournalRate "unit" 10 ([ref]$h))
$sup = Get-JournalSuppressed
Check ($sup -is [hashtable] -and $sup.Count -eq 1 -and $sup["unit"] -eq 2) "Get-JournalSuppressed: what is still held back, by key"
for ($n6 = 0; $n6 -lt 300; $n6++) { [void](Test-JournalRate ("k" + $n6) 10 ([ref]$h)) }
Check ($journalSync.rate.Count -eq 257 -and $journalSync.rate.ContainsKey("overflow")) "past 256 keys a new key shares one gate, so the table stays bounded ($($journalSync.rate.Count) keys)"
$journalSync.rate = $savedRate
$savedSync = $journalSync
$journalSync = $null
$threw = $null
try {
    $o3 = @(Test-JournalRate "x" 10 ([ref]$h)); $sup0 = Get-JournalSuppressed
    Write-JournalZmcError "MOVE(1)" 3 ""; Write-JournalForbidden "o" "s" "/api/x" "GET"; Write-JournalJobSaved "{}" $null
} catch { $threw = $_ }
$journalSync = $savedSync
Check ($null -eq $threw -and (Test-OnlyBool $o3 $false) -and $sup0 -is [hashtable] -and $sup0.Count -eq 0) "with `$journalSync = `$null the step 6 helpers are no-ops (Test-JournalRate `$false, nothing held)"

# --- Zmc-Exec, the real one ---
[ZmcHardware]::ExecRc = 3; [ZmcHardware]::Reply = " 12 "; [ZmcHardware]::ExecThrows = $false
$zOut = @(); for ($n6 = 0; $n6 -lt 5; $n6++) { $zOut += ,@(Invoke-RealZmcExec "MOVE(100)") }
Check (@($zOut | Where-Object { -not ($_.Count -eq 1 -and $_[0] -is [string] -and $_[0] -eq "12") }).Count -eq 0) "Zmc-Exec answered with code 3: exactly one string, the same answer each time (x5)"
[void]$six.Add("zmc.execute_error")
$journalSync.rate["zmc:MOVE"].at = [long]$journalSync.rate["zmc:MOVE"].at - 10001
[void](Invoke-RealZmcExec "MOVE(200)")
[void]$six.Add("zmc.execute_error")
[ZmcHardware]::ExecRc = 0
$calls = [ZmcHardware]::ExecCalls
$zOk = 0; for ($n6 = 0; $n6 -lt 50; $n6++) { $z = @(Invoke-RealZmcExec "?DPOS(0)"); if ($z.Count -eq 1 -and $z[0] -eq "12") { $zOk++ } }
Check ($zOk -eq 50 -and [ZmcHardware]::ExecCalls -eq $calls + 50 -and -not $journalSync.rate.ContainsKey("zmc:?DPOS")) "answered with 0 (x50): the same answers, and the journal is not even asked"
[ZmcHardware]::ExecThrows = $true
$z = @(Invoke-RealZmcExec "?IN(3)")
Check ($z.Count -eq 1 -and $z[0] -eq "") "a call that throws: exactly one empty answer, as before"
[void]$six.Add("zmc.execute_error")
[ZmcHardware]::ExecThrows = $false; [ZmcHardware]::ExecRc = 3
[void](Invoke-RealZmcExec "MOVE(300)")
$script:controllerConnected = $false
$calls = [ZmcHardware]::ExecCalls
$z = @(Invoke-RealZmcExec "MOVE(400)")
Check ($z.Count -eq 1 -and $z[0] -eq "" -and [ZmcHardware]::ExecCalls -eq $calls) "not connected: an empty answer and no call, as before (and nothing recorded)"
[ZmcHardware]::ExecRc = 0
$script:controllerConnected = $true

# --- the cross-origin check, from the loop ---
# The loop's origin check decides "is this an API request" with Test-IsApiPath (review of plan step 19: it was a case-sensitive StartsWith, which
# let an upper-case /API/... request from another origin past the check). A loop that went back to the old test is not found here, and the next check fails.
$originIf = $loop.FindAll({ param($n) $n -is $IfAst -and $n.Clauses[0].Item1.Extent.Text -eq 'Test-IsApiPath $urlPath' }, $true) | Select-Object -First 1
function Invoke-OriginCheck([string]$path, [string]$verb, [hashtable]$headers) {
    $script:journalRoute = $path
    $urlPath = $path; $method = $verb
    $request = [pscustomobject]@{ Headers = $headers }
    $response = [pscustomobject]@{ StatusCode = 200; OutputStream = (New-Object System.IO.MemoryStream); Closed = $false }
    Add-Member -InputObject $response -MemberType ScriptMethod -Name Close -Value { $this.Closed = $true }
    $fell = $false
    $out = @(foreach ($once in 1) { . ([scriptblock]::Create($originIf.Extent.Text)); $fell = $true })
    $script:journalRoute = ""
    return [pscustomobject]@{ fell = $fell; out = $out.Count; status = $response.StatusCode; closed = $response.Closed; body = [System.Text.Encoding]::UTF8.GetString($response.OutputStream.ToArray()) }
}
$evil = "http://evil.example/" + ("a" * 300)
$fb = @(); for ($n6 = 0; $n6 -lt 5; $n6++) { $fb += Invoke-OriginCheck "/api/arm" "POST" @{ "Origin" = $evil; "Sec-Fetch-Site" = "cross-site" } }
Check ($null -ne $originIf -and @($fb | Where-Object { $_.fell -or $_.out -ne 0 -or $_.status -ne 403 -or -not $_.closed -or $_.body -ne "Forbidden: cross-origin request" }).Count -eq 0) "a cross-origin request: 403, the same body, closed and not served, nothing on the pipeline (x5)"
[void]$six.Add("request.forbidden")
$journalSync.rate["forbidden"].at = [long]$journalSync.rate["forbidden"].at - 10001
$f = Invoke-OriginCheck "/api/stop" "OPTIONS" @{}
Check ($f.status -eq 403 -and -not $f.fell) "an OPTIONS preflight: 403 as before"
[void]$six.Add("request.forbidden")
for ($n6 = 0; $n6 -lt 2; $n6++) { [void](Invoke-OriginCheck "/api/jog" "POST" @{ "Sec-Fetch-Site" = "same-site" }) }
$f = Invoke-OriginCheck "/api/status" "GET" @{ "Origin" = "http://localhost:8080"; "Sec-Fetch-Site" = "same-origin" }
Check ($f.fell -and $f.status -eq 200) "a same-origin request goes on to its route, unrecorded"

# --- the configuration routes ---
Reset-Machine
$cfgOrder = [ordered]@{
    "/api/motion/profile" = @('$motionCfg.set_by_operator = $true', 'Sync-Hardware-State')
    "/api/topcam/cal" = @('$gantryCfg[$pre + "yy"] = [double]$b.yy', 'Sync-Hardware-State')
    "/api/refmark/set-here" = @('$gantryCfg.mark_y_mm = ', 'Send-Json')
    "/api/park/set-here" = @('$gantryCfg.park_y_mm = ', 'Send-Json')
    "/api/head/pick-depth/set" = @('$headCfg.pick_depth_mm = $mm', 'Send-Json')
    "/api/gantry-board/init" = @('$machineState.gantry_board_init = $true', 'Send-Json')
}
$badOrder = @()
foreach ($p in $cfgOrder.Keys) {
    $b = Get-Body $p
    $at = $b.IndexOf('Write-Journal "config.changed"')
    $n = ([regex]::Matches($b, 'Write-Journal "config\.changed"')).Count
    if ($n -ne 1 -or $at -lt 0 -or $at -lt $b.IndexOf($cfgOrder[$p][0]) -or $b.IndexOf($cfgOrder[$p][0]) -lt 0 -or $at -gt $b.LastIndexOf($cfgOrder[$p][1])) { $badOrder += $p }
}
$dcBody = Get-Body "/api/io/datum-check"
$dcAt = @([regex]::Matches($dcBody, 'Write-Journal "config\.changed"') | ForEach-Object { $_.Index })
$dcOk = ($dcAt.Count -eq 2 -and $dcAt[0] -gt $dcBody.IndexOf('$homingCfg[$key] = [int]$changed[0]') -and $dcAt[0] -lt $dcBody.IndexOf('Send-Refusal ("The $axis home sensor is on input') -and $dcAt[1] -gt $dcBody.IndexOf('$machineState.last = $msg') -and $dcAt[1] -lt $dcBody.LastIndexOf('Sync-Hardware-State'))
if (-not $dcOk) { $badOrder += "/api/io/datum-check" }
Check ($badOrder.Count -eq 0) "each configuration route records config.changed once its change is applied and before it answers (7 routes; /api/io/datum-check in both its branches)"
if ($badOrder.Count) { "      out of place: " + ($badOrder -join ", ") }

$lv2 = $motionLevels | Where-Object { $_.level -eq 2 } | Select-Object -First 1
$r = Invoke-Route "/api/motion/profile" (Get-Body "/api/motion/profile") @{ level = "2" }
Check ($r.answer -eq $machineState -and $machineState.last -like "Speed level 2: X 700 mm/s*" -and [double]$motionCfg.x_speed -eq [double]$lv2.x_speed -and [int]$motionCfg.level -eq 2) "/api/motion/profile applies level 2 and answers as before"
[void]$six.Add("config.changed")
$r = Invoke-Route "/api/motion/profile" (Get-Body "/api/motion/profile") @{ x_speed = "-5" }
Check ($r.answer.error -like "Speed setting refused*" -and [double]$motionCfg.x_speed -eq [double]$lv2.x_speed) "... a speed out of range is refused as before, and recorded as a refusal, not a change"
[void]$six.Add("refusal")
$machineState.x = 12.5; $machineState.y = 7.25
$r = Invoke-Route "/api/park/set-here" (Get-Body "/api/park/set-here")
Check ($r.answer -eq $machineState -and $gantryCfg.park_x_mm -eq 12.5 -and $machineState.last -eq "Park position set to X=12.5 Y=7.25 mm") "/api/park/set-here sets the park position and answers as before"
[void]$six.Add("config.changed")
$machineState.x = 30.125; $machineState.y = 40.5
$r = Invoke-Route "/api/refmark/set-here" (Get-Body "/api/refmark/set-here")
Check ($r.answer -eq $machineState -and $gantryCfg.mark_x_mm -eq 30.125) "/api/refmark/set-here teaches the mark and answers as before"
[void]$six.Add("config.changed")
$machineState.z_homed = $true; $machineState.z_unhomed = @()
for ($n = 1; $n -le 12; $n++) { $machineState.z_heights["z_$n"] = 0 }
$machineState.z_heights["z_4"] = 1250
$r = Invoke-Route "/api/head/pick-depth/set" (Get-Body "/api/head/pick-depth/set") @{ nozzle = "4" }
Check ($r.answer -eq $machineState -and $headCfg.pick_depth_mm -eq 12.5) "/api/head/pick-depth/set keeps the depth and answers as before"
[void]$six.Add("config.changed")
$machineState.z_heights["z_4"] = 0
$r = Invoke-Route "/api/topcam/cal" (Get-Body "/api/topcam/cal") @{ cam = "bottom" } '{"xx":101.5,"xy":-2,"yx":3,"yy":99.25}'
Check ($r.answer -eq $machineState -and $gantryCfg.bcam_xx -eq 101.5 -and $gantryCfg.bcam_yy -eq 99.25 -and $machineState.last -like "Bottom camera calibrated*") "/api/topcam/cal (bottom) keeps the scale and answers as before"
[void]$six.Add("config.changed")
$homingCfg.x_datum_in = 0; $homingCfg.y1_datum_in = 1; $homingCfg.x_limit_in = 2; $homingCfg.y_limit_in = 3
$homingCfg.x_input_confirmed = $false; $homingCfg.y1_input_confirmed = $false; $homingCfg.method = "none"
for ($n = 0; $n -le 23; $n++) { $script:zmc["?IN($n)"] = "0" }
$r = Invoke-Route "/api/io/datum-check" $dcBody @{ axis = "x"; phase = "baseline" }
$script:zmc["?IN(9)"] = "-1"
$r = Invoke-Route "/api/io/datum-check" $dcBody @{ axis = "x"; phase = "trigger" }
Check ($r.answer.error -like "The x home sensor is on input 9, not 0.*" -and $homingCfg.x_datum_in -eq 9 -and -not $homingCfg.x_input_confirmed) "/api/io/datum-check, the sensor found on another input: renumbered and answered as a refusal, as before"
[void]$six.Add("config.changed"); [void]$six.Add("refusal")
$script:zmc["?IN(9)"] = "0"
$r = Invoke-Route "/api/io/datum-check" $dcBody @{ axis = "x"; phase = "baseline" }
$script:zmc["?IN(9)"] = "-1"
$r = Invoke-Route "/api/io/datum-check" $dcBody @{ axis = "x"; phase = "trigger" }
Check ($r.answer.check_state -eq "confirmed" -and $homingCfg.x_input_confirmed -and $homingCfg.x_home_active_level -eq -1 -and $homingCfg.method -eq "none") "... and run again on it: confirmed, as before"
[void]$six.Add("config.changed")
$script:log.Clear()
$r = Invoke-Route "/api/gantry-board/init" (Get-Body "/api/gantry-board/init")
$gFrames = @($script:log | Where-Object { $_ -like "GANTRY:*" } | ForEach-Object { $_.Substring(7) })
Check ($r.answer -eq $machineState -and $machineState.gantry_board_init -and $gFrames.Count -eq 14) "/api/gantry-board/init sends its 14 frames and answers as before"
[void]$six.Add("config.changed")

# --- Write-CalibFile ---
$calibDir = Join-Path $base "six-calib"
New-Item -ItemType Directory -Path $calibDir | Out-Null
$calibFile = Join-Path $calibDir "nozzle-calibration.json"
$script:journalRoute = "/api/calibration/save"
$calData = @{ offset_frame = "nozzle_1"; nozzles = @{ "1" = @{ offset_x_mm = 0; offset_y_mm = 0 } } }
$w1 = @(Write-CalibFile $calData)
[void]$six.Add("calibration.saved")
$w2 = @(Write-CalibFile $calData)
[void]$six.Add("calibration.saved")
Remove-Item -LiteralPath $calibFile
$w3 = @(Write-CalibFile $calData)
$script:journalRoute = ""
Check ($w1.Count -eq 1 -and $w1[0] -eq "" -and $w2.Count -eq 1 -and $w2[0] -eq "" -and (Test-Path -LiteralPath ($calibFile + ".bak")) -and $w3.Count -eq 1 -and $w3[0] -like "Calibration file missing - not seeded*" -and -not (Test-Path -LiteralPath $calibFile)) "Write-CalibFile returns exactly `"`" when it writes and its refusal when it does not, as before"

# --- /api/job/save ---
$jobFile = Join-Path $base "six-job.json"
$jobJson = '{"saved_at":"2026-10-19T00:00:00Z","name":"' + $fa + '","components":[{"ref":"R1"}]}'
$jobSaveBody = Get-Body "/api/job/save"
$r = Invoke-Route "/api/job/save" $jobSaveBody @{} $jobJson
$jobBytes = [System.IO.File]::ReadAllBytes($jobFile)
$jobSha = (Get-FileHash -LiteralPath $jobFile -Algorithm SHA256).Hash.ToLowerInvariant()
Check ($r.answer.success -eq $true -and (New-Object System.Text.UTF8Encoding($false)).GetString($jobBytes) -eq $jobJson) "/api/job/save writes the job as sent and answers as before"
[void]$six.Add("job.saved")
$r = Invoke-Route "/api/job/save" $jobSaveBody @{} 'not json'
Check ($r.answer.error -eq "Job is not valid JSON" -and (Get-FileHash -LiteralPath $jobFile -Algorithm SHA256).Hash.ToLowerInvariant() -eq $jobSha) "... and refuses one that is not JSON, leaving the file, as before"
[void]$six.Add("refusal")
# P2 (2026-11-11): the page's autosave (kind=auto) writes at every change but is recorded at most once in 30 s (the journal service's config watcher keeps every version of the file).
$jobJsonB = $jobJson -replace 'R1', 'R2'
$ra1 = Invoke-Route "/api/job/save" $jobSaveBody @{ kind = "auto" } $jobJsonB
$ra2 = Invoke-Route "/api/job/save" $jobSaveBody @{ kind = "auto" } $jobJson
Check ($ra1.answer.success -eq $true -and $ra2.answer.success -eq $true -and (New-Object System.Text.UTF8Encoding($false)).GetString([System.IO.File]::ReadAllBytes($jobFile)) -eq $jobJson -and (New-Object System.Text.UTF8Encoding($false)).GetString([System.IO.File]::ReadAllBytes($jobFile + ".bak")) -eq $jobJsonB) "two autosaves are both written (the file holds the second, the .bak the first)"
[void]$six.Add("job.saved")

# --- the counts: feeder strokes and the feeder worker's send errors, Z downs, vacuum opens ---
Reset-Machine
# The feeder block's own assignments: those before the journal is handed its state (the shutdown's
# $feederSync.run = $false, near the end of the file, is not one of them).
$feederLink = $top | Where-Object { $_ -is $IfAst -and $_.Clauses[0].Item2.Extent.Text -match '\$journalSync\.feeder = \$feederSync' } | Select-Object -First 1
$feederAsts = @($top | Where-Object { $_ -is $AssignAst -and $_.Extent.Text -match '^\$feeder(Sync|Worker)\b' -and $_.Extent.EndOffset -lt $feederLink.Extent.StartOffset })
. ([scriptblock]::Create((($feederAsts | ForEach-Object { $_.Extent.Text }) -join "`n")))
$feederSync.gantryIp = "not-an-address"
$fShell = [powershell]::Create()
[void]$fShell.AddScript($feederWorker).AddArgument($feederSync)
$fHandle = $fShell.BeginInvoke()
$fo = @()
for ($n6 = 0; $n6 -lt 3; $n6++) { $fo += @(Add-FeederStroke 7 5) }
$script:gantryOk = $false
$fo9 = @(Add-FeederStroke 9 5)
$queued9 = @($feederSync.queue.ToArray() | Where-Object { $_.feeder -eq 9 }).Count
$script:gantryOk = $true
$sw = [System.Diagnostics.Stopwatch]::StartNew()
while (($feederSync.queue.Count -gt 0 -or [long]$feederSync.sendErrors[7] -lt 6) -and $sw.ElapsedMilliseconds -lt 10000) { Start-Sleep -Milliseconds 20 }
# Since production-cycle plan step 3 the block also holds gantryPort, halt and restAt (9), and
# Add-FeederStroke answers $true for a queued stroke ($false only while a stop has halted the
# feeders): its answer, and nothing else, reaches the pipeline. Since step 4 a stroke whose first
# frame could not be sent is not queued either, and answers $false: nothing of feeder 9's reaches
# the worker.
Check ($feederAsts.Count -eq 9 -and $fo.Count -eq 3 -and @($fo | Where-Object { $_ -ne $true }).Count -eq 0 -and $feederSync.queue.Count -eq 0 -and [long]$feederSync.sendErrors[7] -eq 6 -and -not $fHandle.IsCompleted) "the feeder worker counts each frame it could not send, per feeder, and carries on (7: 6); Add-FeederStroke returns `$true for each stroke and nothing else"
Check ($fo9.Count -eq 1 -and $fo9[0] -eq $false -and $queued9 -eq 0 -and [long]$feederSync.sendErrors[9] -eq 0) "a stroke whose first frame could not be sent: Add-FeederStroke returns exactly `$false and queues nothing for the worker"
. ([scriptblock]::Create($feederLink.Extent.Text))
$feederSync.run = $false
$sw.Restart()
while (-not $fHandle.IsCompleted -and $sw.ElapsedMilliseconds -lt 5000) { Start-Sleep -Milliseconds 20 }
Check ($fHandle.IsCompleted -and [string]$fShell.InvocationStateInfo.State -eq "Completed" -and $journalSync.feeder -eq $feederSync) "... it stops when told to, and the journal reads it from here"
$fShell.Dispose()
$machineState.z_homed = $true; $machineState.z_unhomed = @()
for ($n = 1; $n -le 12; $n++) { $machineState.z_heights["z_$n"] = 0 }
$down = [int]$headCfg.z_pulses_per_mm
$m1 = @(Move-NozzleZ 4 $down)
$m2 = @(Move-NozzleZ 4 (-$down))
$script:headOk = $false
$m3 = @(Move-NozzleZ 4 $down)
$script:headOk = $true
$m4 = @(Move-NozzleZ 13 $down)
$m5 = @(Move-NozzleZ 4 0)
Check ($m1.Count -eq 1 -and $m1[0] -eq "" -and $m2.Count -eq 1 -and $m2[0] -eq "" -and $m3.Count -eq 1 -and $m3[0] -eq "" -and $m4.Count -eq 1 -and $m4[0] -eq "Nozzle 13 is not fitted" -and $m5.Count -eq 1 -and $m5[0] -eq "" -and [int]$machineState.z_heights["z_4"] -eq $down) "Move-NozzleZ returns exactly one string and keeps the same heights, as before (down, up, a frame not sent, not fitted, zero)"
# Plan step 12: the valve and all-valves routes call the top-level actuators and their gates, loaded as the server has them.
$stepTwelve = @($top | Where-Object { $_ -is $FuncAst -and ('Set-NozzleVacuum', 'Send-VacuumFrame', 'Get-HeadOutputGate', 'Get-ArmedRefusal', 'Get-HeadReachableRefusal', 'Get-StopRefusal', 'Test-ActuatorsHalted', 'Test-StopFlag', 'New-ActuatorRefusal', 'Get-HeadRebootedText') -contains $_.Name } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
. ([scriptblock]::Create($stepTwelve))
$vBody = Get-Body "/api/head/valve"; $avBody = Get-Body "/api/head/all-valves"
$r = Invoke-Route "/api/head/valve" $vBody @{ nozzle = "5"; type = "vacuum"; state = "1" }
Check ($r.answer -eq $machineState -and $machineState.valves["v_5"] -eq $true -and ($script:log -contains "HEAD:005k")) "/api/head/valve vacuum on: the same frame and answer"
$r = Invoke-Route "/api/head/valve" $vBody @{ nozzle = "5"; type = "vacuum"; state = "0" }
$r = Invoke-Route "/api/head/all-valves" $avBody @{ action = "vacuum_on" }
$r = Invoke-Route "/api/head/all-valves" $avBody @{ action = "vacuum_off" }
Check ($r.answer -eq $machineState -and $machineState.valves["v_5"] -eq $false -and $machineState.last -eq "All 12 Vacuum Valves CLOSED") "/api/head/all-valves on then off: the same answers"
foreach ($bad in @("feeder:81", "feeder:0", "feeder", "nozzle:13", "nozzle:0", "nozzle:x", "nozzle", "Feeder:3", "feeder:3 ")) { Add-JournalCount $bad "strokes_cmd" }
Add-JournalCount "feeder:3" "Strokes_cmd"
# A count goes up by whole commands: a fraction would make the store refuse the whole line.
Add-JournalCount "feeder:3" "strokes_cmd" 0.5
Add-JournalCount "feeder:3" "strokes_cmd" 2.25
$n = 10000
$sw = [System.Diagnostics.Stopwatch]::StartNew()
for ($n6 = 0; $n6 -lt $n; $n6++) { Add-JournalCount "feeder:80" "strokes_cmd" }
$sw.Stop()
"INFO count cost: {0:N1} us per Add-JournalCount over {1} calls ({2})" -f ($sw.Elapsed.TotalMilliseconds * 1000 / $n), $n, $PSVersionTable.PSVersion

# --- server.stop, the statement itself, with what is still held back ---
$stopStmt = $top | Where-Object { $_.Extent.Text -like 'Write-Journal "server.stop"*' } | Select-Object -First 1
. ([scriptblock]::Create($stopStmt.Extent.Text))
[void]$six.Add("server.stop")

$okStopped = Stop-TestJournal 30000
Check ($okStopped -and $journalSync.error -eq "") "the worker wrote section 6's events and stopped"
$sp = Read-Spool $journalSync.path
$objs = @($sp.lines | ForEach-Object { $_ | ConvertFrom-Json })
$kinds6 = @($objs | Where-Object { @("counters", "spool.close", "alive") -notcontains $_.kind } | ForEach-Object { $_.kind })
Check (($kinds6 -join ",") -eq ($six -join ",")) "step 6's hooks recorded exactly the expected kinds, in order ($($six.Count))"
if (($kinds6 -join ",") -ne ($six -join ",")) { "      got:      " + ($kinds6 -join ","); "      expected: " + ($six -join ",") }
$k6 = @{}
foreach ($o in $objs) { if (-not $k6.ContainsKey($o.kind)) { $k6[$o.kind] = New-Object System.Collections.ArrayList }; [void]$k6[$o.kind].Add($o) }
$ze = $k6["zmc.execute_error"]
Check ($ze[0].msg -eq "MOVE(100)" -and [int]$ze[0].data.rc -eq 3 -and [int]$ze[0].data.suppressed -eq 0 -and $ze[0].data.head -eq "MOVE" -and $ze[0].subj -eq "zmc" -and $null -eq $ze[0].data.error) "zmc.execute_error: the command, its code and head, nothing held back yet"
Check ($ze[1].msg -eq "MOVE(200)" -and [int]$ze[1].data.suppressed -eq 4) "... the next one, 10 s on, carries the 4 held back"
Check ($ze[2].msg -eq "?IN(3)" -and $null -eq $ze[2].data.rc -and $ze[2].data.error -like "*stand-in controller: no answer*" -and $ze[2].data.head -eq "?IN") "... a call that throws: no code, the error, its own command head"
$fbo = $k6["request.forbidden"]
Check ($fbo[0].data.origin.Length -eq 200 -and $fbo[0].data.origin.StartsWith("http://evil.example/") -and $fbo[0].data.fetch_site -eq "cross-site" -and $fbo[0].data.path -eq "/api/arm" -and $fbo[0].data.method -eq "POST" -and [int]$fbo[0].data.suppressed -eq 0 -and $fbo[0].msg -eq "Forbidden: cross-origin request" -and $fbo[0].route -eq "/api/arm") "request.forbidden: the origin cut to 200 characters, the fetch site, the path and the method"
Check ($fbo[1].data.method -eq "OPTIONS" -and $fbo[1].data.origin -eq "" -and [int]$fbo[1].data.suppressed -eq 4) "... the next one, 10 s on, carries the 4 held back"
$byWhat = @{}
foreach ($o in $k6["config.changed"]) { $byWhat[[string]$o.data.what] = $o }
$mp = $byWhat["motion_profile"]
Check ($mp.data.section -eq "motion" -and [int]$mp.data.level -eq 2 -and [double]$mp.data.x_speed -eq [double]$lv2.x_speed -and [double]$mp.data.y_accel -eq [double]$lv2.y_accel -and [double]$mp.data.sramp_ms -eq [double]$lv2.sramp_ms -and $mp.msg -like "Speed level 2*" -and $mp.route -eq "/api/motion/profile") "config.changed motion_profile: the section, the level and the new values, with the message shown"
$pk = $byWhat["park_position"]; $rm = $byWhat["reference_mark"]; $pd = $byWhat["pick_depth"]; $cs6 = $byWhat["camera_scale"]
Check ([double]$pk.data.park_x_mm -eq 12.5 -and [double]$pk.data.park_y_mm -eq 7.25 -and $pk.data.section -eq "gantry" -and [double]$rm.data.mark_x_mm -eq 30.125 -and [double]$rm.data.mark_y_mm -eq 40.5) "config.changed park_position and reference_mark: the positions taught"
Check ([double]$pd.data.pick_depth_mm -eq 12.5 -and [int]$pd.data.nozzle -eq 4 -and $pd.data.section -eq "head" -and $cs6.data.camera -eq "bottom" -and [double]$cs6.data.bcam_xx -eq 101.5 -and [double]$cs6.data.bcam_yy -eq 99.25 -and $null -eq $cs6.data.cam_xx) "config.changed pick_depth and camera_scale: the values set, named as in machine-state.json"
$hi = $byWhat["home_input"]; $hc = $byWhat["home_input_confirmed"]
$hiIdx = [array]::IndexOf($objs, $hi)
Check ([int]$hi.data.x_datum_in -eq 9 -and [int]$hi.data.asked -eq 0 -and $hi.data.confirmed -eq $false -and $objs[$hiIdx + 1].kind -eq "refusal" -and $objs[$hiIdx + 1].msg -like "The x home sensor is on input 9*") "config.changed home_input: the new input, the one asked for, unconfirmed, then its refusal"
Check ([int]$hc.data.input -eq 9 -and $hc.data.x_input_confirmed -eq $true -and [int]$hc.data.x_home_active_level -eq -1 -and $hc.data.method -eq "none") "config.changed home_input_confirmed: the input, confirmed, its level and the homing method"
$gb = $byWhat["gantry_board_parameters"]
Check (((@($gb.data.frames_commanded) -join ",") -eq ($gFrames -join ",")) -and $gb.data.acknowledged -eq $false) "config.changed gantry_board_parameters: the frames commanded, in order, unacknowledged"
$cv = $k6["calibration.saved"]
Check ($cv.Count -eq 2 -and $cv[0].data.route -eq "/api/calibration/save" -and $cv[0].data.file -eq "nozzle-calibration.json" -and $cv[0].data.previous_kept_as -eq "" -and $cv[1].data.previous_kept_as -eq "nozzle-calibration.json.bak") "calibration.saved: the route that wrote it and what the previous file was kept as; nothing for a refused write"
$jsv = $k6["job.saved"][0]
Check ($jsv.data.sha256 -eq $jobSha -and [int]$jsv.data.bytes -eq $jobBytes.Length -and $jsv.data.name -eq $fa -and $jsv.data.file -eq "job.json") "job.saved: the sha256 and size of the file as written, and the job's name (Persian intact)"
Check ($jsv.data.how -eq "manual") "job.saved: says how it was saved (P2: manual here; autosave and named are the others)"
Check ($k6["job.saved"].Count -eq 2 -and $k6["job.saved"][1].data.how -eq "autosave") "job.saved: of two autosaves only one is recorded (30 s gate), as autosave"

$ss6 = $k6["server.stop"][0]
Check ([int]$ss6.data.suppressed.'zmc:MOVE' -eq 1 -and [int]$ss6.data.suppressed.forbidden -eq 2 -and [int]$ss6.data.suppressed.'job.autosave' -eq 1 -and @($ss6.data.suppressed.PSObject.Properties).Count -eq 3) "server.stop carries what the rate limit still held back, by key (the one autosave not recorded included)"
$sum = @{}
foreach ($o in @($objs | Where-Object { $_.kind -eq "counters" })) { foreach ($p in $o.data.delta.PSObject.Properties) { $sum[$p.Name] = [double]$sum[$p.Name] + [double]$p.Value } }
$expectCounts = @{ "feeder:7|strokes_cmd" = 3; "feeder:7|send_errors" = 6; "feeder:9|send_errors" = 1; "nozzle:4|z_down_cmd" = 1; "feeder:80|strokes_cmd" = $n }
for ($k = 1; $k -le [int]$headCfg.nozzle_count; $k++) { $expectCounts["nozzle:$k|vacuum_open_cmd"] = $(if ($k -eq 5) { 2 } else { 1 }) }
$countDiff = @(@($sum.Keys) + @($expectCounts.Keys) | Sort-Object -Unique | Where-Object { [double]$sum[$_] -ne [double]$expectCounts[$_] } | ForEach-Object { $_ + "=" + $sum[$_] + " (expected " + $expectCounts[$_] + ")" })
Check ($countDiff.Count -eq 0) "the counters lines hold exactly the COMMANDS counted: strokes, the send errors of both threads, one Z down, the vacuum opens; no up move, no unsent Z frame, no name the store would refuse, no fraction of a count"
if ($countDiff.Count) { "      " + ($countDiff -join "; ") }
if ($python) {
    $cs = Invoke-CheckSpool $journalSync.path
    Check ($cs.code -eq 0 -and $cs.report.ok -and [int]$cs.report.valid -eq $objs.Count) "journal_store.py --check-spool accepts step 6's spool ($($cs.report.valid) lines)"
} else { "SKIP journal_store.py --check-spool (no Python found)" }

# --- a NaN under Windows PowerShell 5.1 ---
# 5.1's ConvertTo-Json writes a NaN or an infinite double bare (NaN, Infinity, -Infinity), which
# is not JSON, and the store refuses the whole line; PowerShell 7's writes a string. The worker
# runs here with a ConvertTo-Json that writes them as 5.1 does, and the speed route, which lets a
# NaN through its range checks (found, not changed), records one.
. Initialize-TestJournal (Join-Path $base "six-nan") -NoWorker
$emu51 = @'
param($s)
function ConvertTo-Json($InputObject, [switch]$Compress, [int]$Depth = 2) {
    function Set-Bare($v, [int]$d) {
        if ($v -is [double] -or $v -is [single]) {
            if ([double]::IsNaN([double]$v) -or [double]::IsInfinity([double]$v)) { return ("~bare~" + ([double]$v).ToString([System.Globalization.CultureInfo]::InvariantCulture) + "~") }
            return ,$v
        }
        if ($null -eq $v -or $v -is [string] -or $d -ge 8) { return ,$v }
        if ($v -is [System.Collections.IDictionary]) {
            $h = New-Object System.Collections.Specialized.OrderedDictionary
            foreach ($k in @($v.Keys)) { $h[[string]$k] = @(Set-Bare $v[$k] ($d + 1))[0] }
            return ,$h
        }
        if ($v -is [System.Collections.IEnumerable]) { return ,@(foreach ($x in $v) { @(Set-Bare $x ($d + 1))[0] }) }
        return ,$v
    }
    $j = Microsoft.PowerShell.Utility\ConvertTo-Json -InputObject @(Set-Bare $InputObject 0)[0] -Compress:$Compress -Depth $Depth
    return [regex]::Replace($j, '"~bare~([^~"]*)~"', '$1')
}
'@
$journalShell = [powershell]::Create()
[void]$journalShell.AddScript($emu51 + "`n. {" + $journalWorker.ToString() + "`n} `$s").AddArgument($journalSync)
$journalHandle = $journalShell.BeginInvoke()
$savedMotion = @{}; foreach ($key in @($motionCfg.Keys)) { $savedMotion[$key] = $motionCfg[$key] }
$r = Invoke-Route "/api/motion/profile" (Get-Body "/api/motion/profile") @{ x_speed = "NaN" }
Check ($r.answer -eq $machineState -and [double]::IsNaN([double]$motionCfg.x_speed)) "/api/motion/profile still takes x_speed=NaN, as before (found, not changed)"
foreach ($key in @($savedMotion.Keys)) { $motionCfg[$key] = $savedMotion[$key] }
$savedX = $machineState.x
$machineState.x = [double]::NaN
Write-Journal "note" "NaN" @{ inf = [double]::PositiveInfinity; nested = @{ list = @(1.5, [double]::NegativeInfinity); text = "NaN" } }
$machineState.x = $savedX
$ok = Wait-Written 2 20000
$ok = (Stop-TestJournal 20000) -and $ok
$sp = Read-Spool $journalSync.path
$objs = @($sp.lines | ForEach-Object { $_ | ConvertFrom-Json })
$bare = @($sp.lines | Where-Object { $_ -match '[:\[,]-?(NaN|Infinity)\b' })
$cfgNan = $objs | Where-Object { $_.kind -eq "config.changed" } | Select-Object -First 1
$noteNan = $objs | Where-Object { $_.kind -eq "note" } | Select-Object -First 1
Check ($ok -and $bare.Count -eq 0 -and $cfgNan.data.x_speed -is [string] -and $cfgNan.data.x_speed -eq "NaN" -and [double]$cfgNan.data.y_speed -eq [double]$savedMotion.y_speed) "a NaN in an event is written as the string NaN by a 5.1-style worker, the other numbers as numbers"
Check ($noteNan.msg -eq "NaN" -and $noteNan.data.inf -eq "Infinity" -and $noteNan.data.nested.list[1] -eq "-Infinity" -and [double]$noteNan.data.nested.list[0] -eq 1.5 -and $noteNan.data.nested.text -eq "NaN" -and $noteNan.st.x -eq "NaN") "... nested ones and the state's too, and a text that says NaN is left as it was"
if ($python) {
    $cs = Invoke-CheckSpool $journalSync.path
    Check ($cs.code -eq 0 -and $cs.report.ok -and [int]$cs.report.valid -eq $objs.Count) "journal_store.py --check-spool accepts the 5.1-style worker's lines ($($cs.report.valid))"
} else { "SKIP journal_store.py --check-spool (no Python found)" }

# --- step 6 in the source ---
$wcf = $fnAsts | Where-Object { $_.Name -eq 'Write-CalibFile' }
$wcfTry = $wcf.Body.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.TryStatementAst] } | Select-Object -First 1
$wcfStmts = $wcfTry.Body.Statements
Check ($wcfStmts[-1].Extent.Text -eq 'return ""' -and $wcfStmts[-2].Extent.Text.StartsWith('Write-Journal "calibration.saved"')) "Write-CalibFile records calibration.saved last, once the file is in place, just before its `"`""
$order = @(
    @("/api/job/save", 'Save-JobWorking $jb.bytes', 'Write-JournalJobSaved $jsonBody $jobParsed', 'Send-Json @{ success = $true; kind = "job_save"'),
    @("/api/production/reset-counters", '[System.IO.File]::WriteAllText($prodCountFile', 'Write-Journal "production.counters_reset"', 'Send-Json @{ success = $true; counters = $c }')
)
$badSeq = @($order | Where-Object { $b = Get-Body $_[0]; $i1 = $b.IndexOf($_[1]); $i2 = $b.IndexOf($_[2]); $i3 = $b.IndexOf($_[3]); -not ($i1 -ge 0 -and $i2 -gt $i1 -and $i3 -gt $i2) } | ForEach-Object { $_[0] })
Check ($badSeq.Count -eq 0) "job.saved and production.counters_reset are recorded after the file is written and before the answer"
$oi = $originIf.Clauses[0].Item2.Statements | Where-Object { $_ -is $IfAst } | Select-Object -First 1
$oiText = $oi.Clauses[0].Item2.Extent.Text
$oiLast = $oi.Clauses[0].Item2.Statements[-1].Extent.Text
Check ($oiText.IndexOf('Write-JournalForbidden') -gt $oiText.IndexOf('$response.StatusCode = 403') -and $oiText.IndexOf('Write-JournalForbidden') -lt $oiText.IndexOf('$response.OutputStream.Write(') -and $oiLast -eq 'continue') "the cross-origin branch records before its answer, as Send-Refusal does, and still ends in continue"
$fw = $top | Where-Object { $_ -is $AssignAst -and $_.Left.VariablePath.UserPath -eq 'feederWorker' }
# The try around the send that has a catch: since production-cycle plan step 3 the send also sits
# inside the queue lock's try, which has only a finally.
$sendTry = $fw.FindAll({ param($n) $n -is [System.Management.Automation.Language.TryStatementAst] -and $n.Body.Extent.Text -like '*$udp.Send(*' -and $n.CatchClauses.Count -gt 0 }, $true) | Select-Object -First 1
$fwCatch = $sendTry.CatchClauses[0].Body.Statements
Check ($fwCatch.Count -eq 1 -and $fwCatch[0] -is [System.Management.Automation.Language.TryStatementAst] -and $fwCatch[0].CatchClauses.Count -eq 1 -and $fwCatch[0].Body.Extent.Text -like '*$sync.sendErrors*') "the feeder worker's catch only counts, inside a try of its own: counting can never end its loop"
$linkAt = $src.IndexOf('$journalSync.feeder = $feederSync')
Check ($null -ne $feederLink -and $linkAt -gt $src.IndexOf('[void]$feederShell.BeginInvoke()')) "the journal is handed the feeder worker's state after the feeder block"
$metrics = @([regex]::Matches($src, 'Add-JournalCount \([^)]*\) "([a-z_]+)"') | ForEach-Object { $_.Groups[1].Value })
# Plan step 12: a vacuum open is counted where it is asked for (Set-NozzleVacuum, and the all-valves route), not in
# Send-VacuumFrame, which is the one place a vacuum frame is sent. So the count sites are as at HEAD: the two vacuum opens,
# the Z down, the feeder strokes and the feeder send errors. The floor is unchanged at 5 (review of 2026-10-21).
Check ($metrics.Count -ge 5 -and @($metrics | Where-Object { $_ -notmatch '_cmd$' -and $_ -ne 'send_errors' }).Count -eq 0) "every count the server makes is a COMMAND (*_cmd) or a frame that could not be sent (send_errors) ($($metrics.Count) calls)"
$nofold = @('Add-FeederStroke', 'Move-NozzleZ' | Where-Object { $nm = $_; ($top | Where-Object { $_ -is $FuncAst -and $_.Name -eq $nm }).Extent.Text -match 'Write-Journal ' })
Check ($nofold.Count -eq 0) "a feeder stroke or a Z move is counted, never an event of its own"
$shapeBad = @()
foreach ($nm in 'Write-JournalZmcError', 'Write-JournalForbidden', 'Write-JournalJobSaved', 'Test-JournalRate') {
    $st6 = ($fnAsts | Where-Object { $_.Name -eq $nm }).Body.EndBlock.Statements
    $firstOk = $(if ($nm -eq 'Test-JournalRate') { 'if ($null -eq $journalSync) { return $false }' } else { 'if ($null -eq $journalSync) { return }' })
    if ($st6.Count -ne 2 -or $st6[0].Extent.Text -ne $firstOk -or -not ($st6[1] -is [System.Management.Automation.Language.TryStatementAst] -and $st6[1].CatchClauses.Count -eq 1)) { $shapeBad += $nm }
}
Check ($shapeBad.Count -eq 0) "the step 6 helpers return at once without a journal and do everything else inside a try with a catch"

Remove-Item -Recurse -Force $base
if ($fails) { "$fails FAILED"; exit 1 } else { "ALL PASS" }
