# Offline test of the journal hooks in webui-server.ps1: what the server records about itself,
# and that recording changes nothing it does. Moves nothing: it never loads zmotion.dll and opens
# no socket except one ping to 127.0.0.1. The controller, the feeder queue, the drives, both UDP
# links and the HTTP listener are replaced by recorders and fakes.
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
# It prints the enqueue cost as an INFO line: re-measure it on the machine PC.
#
#   pwsh -NoProfile -File scripts/test_event_log.ps1
#   (on the machine PC: powershell.exe -NoProfile -File scripts\test_event_log.ps1)
#
# This is journal plan step 5. The journal is a RECORD, not a safety function: it stops nothing,
# prevents nothing and detects nothing in time. The machine's protection is unchanged:
#   a single-channel E-stop that needs a person; no external device monitoring (EDM);
#   no guard interlock; no controller- or drive-enforced travel limit;
#   racking (Y1 against Y2) undetected;
#   no software stop reaches the head board's Z lifts or rotations.
# These checks prove what the record keeps and that the stop runs as before, never that
# anything was stopped.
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
    'Sync-Hardware-State', 'Try-ConnectZmc', 'Invoke-Arm', 'Set-Datum'
$fnAsts = @($top | Where-Object { $_ -is $F -and $want -contains $_.Name })
$defs = ($fnAsts | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$stateNames = 'cal', 'gantryCfg', 'homingCfg', 'headCfg', 'motionCfg', 'motionLevels', 'motionLimits', 'axisAlarmMask', 'machineState', 'nozzleLetters'
$state = ($top | Where-Object { $_ -is $A -and $stateNames -contains $_.Left.VariablePath.UserPath } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$loop = $top | Where-Object { $_ -is [System.Management.Automation.Language.WhileStatementAst] } | Select-Object -Last 1
$refusalAst = $loop.FindAll({ param($n) $n -is $F -and $n.Name -eq 'Send-Refusal' }, $true) | Select-Object -First 1
$loopTry = $loop.Body.Statements | Where-Object { $_ -is [System.Management.Automation.Language.TryStatementAst] } | Select-Object -First 1
function Get-Body([string]$path) {
    $if = $ast.FindAll({ param($n) $n -is $I -and $n.Clauses[0].Item1.Extent.Text -eq "`$urlPath -eq `"$path`"" }, $true) | Select-Object -First 1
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

# Try-ConnectZmc's controller: a stand-in for zmotion.dll that answers with Rc.
if (-not ('ZmcHardware' -as [type])) {
    Add-Type -TypeDefinition @"
public class ZmcHardware {
    public static int Rc = 0;
    public static int ZMC_OpenEth(string ip, out System.IntPtr handle) {
        handle = (Rc == 0) ? new System.IntPtr(1) : System.IntPtr.Zero;
        return Rc;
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

# Enter-SafeState with feeders queued.
Reset-Machine
$script:cancelled = @(3, 17)
$r = Invoke-Captured { Enter-SafeState "Operator disarmed" }
Check ($r.out.Count -eq 0 -and (($script:log -join ",") -eq "Clear-FeederQueue,Disable-Drives") -and -not $machineState.armed) "Enter-SafeState: nothing on the pipeline, the same actions in the same order"
[void]$expect.Add("safe_state")

# Test-StopRequested: STOP, disarm, a jog (busy) and a status poll during homing.
$stopOrder = "Clear-FeederQueue,Disable-Drives,GANTRY:101n,GANTRY:102n,GANTRY:106r,HEAD:106r"
Reset-Machine
$script:reqPath = "/api/stop"; $script:reqOn = $null
$r = Invoke-Captured { Test-StopRequested }
Check ((Test-OnlyBool $r.out $true) -and (($script:log -join ",") -eq ("RAPIDSTOP(2)," + $stopOrder))) "STOP during homing: exactly one `$true, RAPIDSTOP first, the same stop frames after it"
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
Check ($r.out.Count -eq 0 -and (($script:log -join ",") -eq $stopOrder)) "Invoke-SoftwareStop: nothing on the pipeline, the same stop frames in the same order"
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
Check ((Test-OnlyBool $r.out $true) -and $r2.out.Count -eq 0 -and (($script:log -join ",") -eq "Clear-FeederQueue,Disable-Drives") -and -not $machineState.homing_active -and $script:answer.error -eq $hi.msg) "STOP during the homing route's head reset: the watch stops, then the route enters the safe state and refuses, as before"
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

# Sync-Hardware-State: the steady state records nothing; each bypass records once.
Reset-Machine
$script:zmc["?DPOS(0)"] = "0"; $script:zmc["?DPOS(1)"] = "0"; $script:zmc["?LINK_AXIS(2)"] = "1"
foreach ($ax in 0, 1, 2) { $script:zmc["?AXISSTATUS($ax)"] = "0" }
$quiet = 0
for ($k = 0; $k -lt 5; $k++) { $r = Invoke-Captured { Sync-Hardware-State }; $quiet += $r.out.Count }
Check ($quiet -eq 0 -and $machineState.gantry_enabled) "Sync-Hardware-State, steady state x5: nothing on the pipeline (and nothing recorded, checked in the file)"
$script:zmc.Remove("?DPOS(0)")
$r = Invoke-Captured { Sync-Hardware-State }
Check ($r.out.Count -eq 1 -and [string]$r.out[0] -like "*ZMC stopped answering (ping: Success)" -and -not $controllerConnected -and -not $machineState.gantry_enabled) "ZMC not answering: the same log line with the ping status, the same flags cleared"
[void]$expect.Add("zmc.not_answering")
$machineState.gantry_enabled = $true
$script:lastConnectTry = [DateTime]::Now
$r = Invoke-Captured { Sync-Hardware-State }
Check ($r.out.Count -eq 0 -and -not $machineState.gantry_enabled -and $machineState.armed) "ZMC connection lost: flags cleared, armed left as it was (recorded, not fixed)"
[void]$expect.Add("zmc.connection_lost")
Reset-Machine
$script:zmc["?DPOS(0)"] = "0"; $script:zmc["?DPOS(1)"] = "0"; $script:zmc["?LINK_AXIS(2)"] = "1"; $script:zmc["?*task"] = "Task:0 Running"
$r = Invoke-Captured { Sync-Hardware-State }
Check ($r.out.Count -eq 1 -and -not $machineState.datum_set -and -not $machineState.gantry_enabled) "ZMC program restarted: the same log line, the same flags cleared"
[void]$expect.Add("zmc.program_restarted")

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
Check ($stops[0].data.via -eq "homing_watch_stop" -and $stops[0].data.path -eq "/api/stop" -and ($stops[0].data.frames_sent -join ",") -eq "RAPIDSTOP(2),RAPIDSTOP(2),WDOG=0,101n gantry,102n gantry,106r gantry,106r head" -and $stops[0].data.not_reached -eq "head Z lifts and rotations" -and $stops[0].msg -eq "Software STOP: stop frames sent, none acknowledged." -and $stops[0].data.shown -like "SOFTWARE STOP*") "stop.software from the homing watch: via homing_watch_stop, the frames it sent, what it does not reach"
Check ($stops[1].data.via -eq "homing_watch_disarm" -and $stops[1].data.path -eq "/api/arm") "stop.software from a disarm during homing: via homing_watch_disarm"
Check ($stops[2].data.via -eq "api/stop" -and $stops[2].route -eq "/api/stop" -and [long]$stops[2].req -eq 41 -and ($stops[2].data.frames_sent -join ",") -eq "101n gantry,102n gantry,106r gantry,106r head" -and $stops[2].data.zmc_connected -eq $false) "stop.software from /api/stop: via api/stop, the request's route and number, no ZMC frame while it is not connected"
$safe = $k["safe_state"]
$disarm = $safe | Where-Object { $_.msg -eq "Operator disarmed" } | Select-Object -First 1
Check ($safe[0].msg -like "Axis 0 following error *" -and ($disarm.data.feeders_cancelled -join ",") -eq "3,17" -and $disarm.subj -eq "machine" -and $disarm.st.armed -eq $false -and $disarm.st.en -eq $false) "safe_state: the reason as msg, the feeders cancelled, the state after it"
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
Check ((($relinkSent[0] -join ",") -eq ("RAPIDSTOP(2),WDOG=0,BASE(2),AXIS_MODE=0,CLUTCH_RATE=1000000," + $connect + ",101n gantry,102n gantry,106r gantry,106r head")) -and (($stops[4].data.frames_sent -join ",") -eq ($relinkSent[0] -join ","))) "a stop that relinks Y2 lists every command it sent, in the order sent: the relink after WDOG=0 too"
Check ((($relinkSent[1] -join ",") -eq "RAPIDSTOP(2),WDOG=0,101n gantry,102n gantry,106r gantry,106r head") -and (($stops[5].data.frames_sent -join ",") -eq ($relinkSent[1] -join ","))) "... and one that finds Y2 linked lists no relink, not even the previous stop's"
$busy = $k["refusal"] | Where-Object { $_.data.during -eq "homing" } | Select-Object -First 1
Check ($busy.msg -like "Busy:*" -and $busy.data.path -eq "/api/jog" -and @($k["refusal"] | Where-Object { $_.data.path -eq "/api/status" }).Count -eq 0) "refusal while homing: the busy text, during homing, the path; no status poll recorded"
$busyHr = @($k["refusal"] | Where-Object { $_.data.during -eq "head_reset" })
Check ($busyHr.Count -eq 1 -and $busyHr[0].route -eq "/api/head/z-home" -and $busyHr[0].data.path -eq "/api/jog" -and $busyHr[0].msg -eq $busy.msg) "refusal during /api/head/z-home's head reset: during head_reset, its route, the same text"
Check (@($k["refusal"] | Where-Object { $_.msg -eq "Machine is DISARMED - arm first" -and $null -eq $_.data.i }).Count -eq 1) "Send-Refusal records its message"
$cf = $k["zmc.connect_failed"]
Check ($cf.Count -eq 2 -and [int]$cf[0].data.rc -eq 5 -and $cf[0].data.ping -eq "Success" -and $cf[1].data.ping -like "ping failed: *" -and $null -eq $cf[1].data.rc -and $k["zmc.connected"].Count -eq 1) "zmc.connect_failed only for the first failure at start and after a success (rc, ping); zmc.connected once"
$na = $k["zmc.not_answering"][0]
Check ($na.data.ping -eq "Success" -and $na.data.armed_left -eq $true -and $na.data.gantry_was_enabled -eq $true -and $na.subj -eq "zmc") "zmc.not_answering: the ping status, armed left as it was, the gantry was enabled"
$cl = $k["zmc.connection_lost"][0]; $pr = $k["zmc.program_restarted"][0]
Check ($cl.data.armed_left -eq $true -and $cl.data.gantry_was_enabled -eq $true -and $cl.data.shown -like "SAFE STATE: ZMC connection lost*" -and $pr.data.gantry_was_enabled -eq $true -and $pr.data.armed_left -eq $true -and $pr.msg -like "*nothing reached the drives.") "zmc.connection_lost and zmc.program_restarted: armed_left and gantry_was_enabled"
$arm = $k["arm"][0]; $ds = $k["datum.set"][0]
Check ($arm.msg -eq "Gantry NOT enabled: ZMC not connected." -and $arm.data.gantry_enabled -eq $false -and $ds.data.source -eq "switch_home" -and [double]$ds.data.x_mm -eq 12.5 -and [double]$ds.data.y_mm -eq 7.25 -and $ds.data.id.Length -eq 12 -and $ds.st.datum -eq $true) "arm and datum.set: the gantry message, the source, the place and the new datum id"
$hr = $k["head.reset"] | Where-Object { $_.data.via -eq "api/head/z-home" } | Select-Object -First 1; $zz = $k["head.z_zero_asserted"][0]
Check ($hr.data.via -eq "api/head/z-home" -and $hr.data.ok -eq $true -and ($hr.data.missing -join ",") -eq "3" -and ($hr.data.homed -join ",") -eq "1,2" -and [int]$zz.data.nozzle_count -eq [int]$headCfg.nozzle_count) "head.reset (via, ok, homed, missing) and head.z_zero_asserted"
$ex = $k["server.exception"][0]
Check ($ex.msg -eq "journal test: something broke" -and $ex.data.route -eq "/api/jog" -and $ex.data.method -eq "POST" -and $ex.data.type -like "*RuntimeException" -and [int]$ex.data.line -gt 0) "server.exception: the message, route, method, type and line"
$ss = $k["server.start"][0]; $cu = $k["config.file_unreadable"][0]
$sha = (Get-FileHash -LiteralPath $serverPath -Algorithm SHA256).Hash.ToLowerInvariant()
Check ($ss.data.script_sha256 -eq $sha -and $ss.data.wdog_at_start -eq "0" -and $ss.data.machine_state_load -eq "unreadable: test" -and [int]$ss.data.port -eq 8080 -and [int]$ss.data.pid -eq $PID -and $ss.data.spool -eq $journalSync.path -and $null -ne $ss.data.is64 -and $ss.data.ps_version) "server.start: the script's sha256, ?WDOG as read, the load result, port, pid, spool"
Check ($cu.data.load -eq "unreadable: test" -and $cu.data.file -eq "machine-state.json") "config.file_unreadable when machine-state.json was not read"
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
Check ($zmcExec.Extent.Text -notmatch 'Journal') "Zmc-Exec records nothing"
foreach ($fn in 'Enter-SafeState', 'Invoke-SoftwareStop') {
    $last = ($fnAsts | Where-Object { $_.Name -eq $fn }).Body.EndBlock.Statements[-1].Extent.Text
    Check ($last.StartsWith('Write-Journal "')) "$fn records as its last statement, after every action"
}
$hd = $homeBody.IndexOf('Write-Journal "homing.done"')
Check ($hd -gt $homeBody.IndexOf('$machineState.last = ("Homed on the sensors') -and $hd -lt $homeBody.LastIndexOf('Send-Json $machineState')) "homing.done is recorded after the homing result is set and before it is answered"
$loopText = $loop.Body.Extent.Text
Check ($loopText.IndexOf('$script:journalReq++') -gt $loopText.IndexOf('$method = $request.HttpMethod') -and $loopText.IndexOf('$script:journalRoute = $urlPath') -gt $loopText.IndexOf('$method = $request.HttpMethod')) "the loop head numbers each request and keeps its path for the record"

Remove-Item -Recurse -Force $base
if ($fails) { "$fails FAILED"; exit 1 } else { "ALL PASS" }
