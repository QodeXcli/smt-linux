# Offline test that Enter-SafeState in webui-server.ps1 prints its two lines to the console and
# never to the pipeline, so that its text cannot become part of what its callers return. Moves
# nothing and opens no socket: the controller, the feeder queue, the drives and both UDP links
# are replaced by recorders, and the HTTP listener by a fake.
#
# It parses the server, takes its REAL Enter-SafeState, Test-EncoderLimits, Invoke-SoftwareStop,
# Test-StopRequested and Sync-Hardware-State and the REAL configuration, and checks that:
#   - Test-EncoderLimits returns exactly one $false after a following error (x_encoder_wired,
#     DPOS - MPOS over the limit) and after racking, exactly one $true within the limits, and
#     the console receives the SAFE STATE line;
#   - Sync-Hardware-State then reads no AXISSTATUS and enters the safe state once;
#   - Test-StopRequested returns exactly one $true for STOP and disarm and exactly one $false
#     otherwise, and the SAFE STATE line of a STOP it takes reaches the console;
#   - the stop actions run in the stop core's order (production-cycle plan step 5: the feeders,
#     then the vendor boards' frames, then the drives), and Test-StopRequested no longer sends a
#     RAPIDSTOP(2) of its own ahead of them;
#   - a console that cannot be written to keeps no part of the stop from running;
#   - the comment above Enter-SafeState still names every standing residual.
#
#   pwsh -NoProfile -File scripts/test_safe_state_output.ps1
#   (on the machine PC: powershell.exe -NoProfile -File scripts\test_safe_state_output.ps1)
#
# This is journal plan step 4: the journal's own tests (step 5) rely on Enter-SafeState emitting
# nothing to the pipeline. The journal is a RECORD, not a safety function: it stops nothing,
# prevents nothing and detects nothing in time. The machine's protection is unchanged:
#   a single-channel E-stop that needs a person; no external device monitoring (EDM);
#   no guard interlock; no controller- or drive-enforced travel limit;
#   racking (Y1 against Y2) undetected;
#   no software stop reaches the head board's Z lifts or rotations.
# This test checks where a line is printed and what a function returns; it proves nothing about
# whether anything stopped.
param([string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"))
$ErrorActionPreference = 'Stop'
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Server, [ref]$tokens, [ref]$errs)
$top = $ast.EndBlock.Statements
# Write-Journal comes along because these functions call it; with no $journalSync defined here it
# returns at once, so these checks see the stop exactly as before the journal (step 5). The stop
# core and its helpers come along because Enter-SafeState and Invoke-SoftwareStop are it
# (production-cycle plan step 5); Clear-FeederQueue and Disable-Drives stay recorders.
$want = 'Enter-SafeState', 'Test-EncoderLimits', 'Invoke-SoftwareStop', 'Test-StopRequested', 'Sync-Hardware-State',
    'Write-Journal', 'Invoke-Stop', 'Add-StopFrame', 'Send-StopFrame', 'Get-MonoMs',
    'New-StopRecord', 'Set-StopHalts', 'Send-StopRapid', 'Send-StopBoardFrames', 'Stop-HomingSearch',
    # production-cycle plan step 6: Test-StopRequested asks it whether a request is a STOP
    'Test-IsStopRequest',
    # production-cycle plan step 7 (review): Test-StopRequested takes its requests through these
    'Take-OneCompletedRequest', 'Add-WaitingRequest', 'Test-IsReadOnlyRequest', 'Test-IsForbiddenRequest',
    'Send-ForbiddenRequest', 'Send-SupersededRequest', 'Write-JournalOutsideRequest', 'Write-JournalForbidden',
    # production-cycle plan step 19: Add-WaitingRequest stamps the console-presence time of a status poll through it (Get-MonoMs is above),
    # and the origin and read-only tests recognise an /api/ path whatever its case through Test-IsApiPath (review of step 19)
    'Test-IsConsolePoll', 'Test-IsApiPath',
    # production-cycle plan step 9: Sync-Hardware-State runs the gantry's health through this (Y2 link, limits, AXISSTATUS),
    # and writes the state file through Save-MachineState, which writes it with Write-JsonAtomic and rate-limits its
    # journal line with Test-JournalRate (none of which prints)
    'Test-GantryHealth', 'Save-MachineState', 'Write-JsonAtomic', 'Test-JournalRate',
    # H2 (2026-11-11): Save-MachineState keeps an unreadable machine-state.json before its first write (Invoke-MachineStateKeep, which copies with Save-UnreadableDataCopy). Without
    # them here the call threw CommandNotFound inside Save-MachineState's own try, and every check around it passed because nothing was ever written.
    'Invoke-MachineStateKeep', 'Save-UnreadableDataCopy',
    # production-cycle plan step 9 (review): the tick and the supervision reach Enter-SafeState (through Test-GantryHealth),
    # so they must emit nothing either; the head ping and the liveness facts are run from the tick
    'Invoke-Supervision', 'Update-BoardLiveness', 'Update-HeadPing', 'Invoke-MachineTick'
$fnAsts = @($top | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $want -contains $_.Name })
$defs = ($fnAsts | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$stateNames = 'cal', 'gantryCfg', 'homingCfg', 'headCfg', 'motionCfg', 'motionLevels', 'motionLimits', 'axisAlarmMask', 'machineState', 'nozzleLetters'
$stateNames += 'script:boardInit', 'script:boardInitGraceMs', 'script:gantrySilentMs', 'script:streamRecorded', 'script:stateSaved', 'script:jsonAtomicBeforeSwap'  # plan step 9: the supervision and state-file state (webui-server.ps1)
$stateNames += 'script:machineStateKeep', 'script:machineStateLoadProblem', 'script:machineStateKeepOk'  # H2 (2026-11-11): the keep's own state (webui-server.ps1)
$state = ($top | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $stateNames -contains $_.Left.VariablePath.UserPath } | ForEach-Object { $_.Extent.Text }) -join "`n`n"

$dir = Join-Path ([System.IO.Path]::GetTempPath()) ("safestate-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $dir | Out-Null
$stateFile = Join-Path $dir "machine-state.json"
$GantryIp = "192.168.1.116"; $HeadIp = "192.168.2.116"; $ZmcIp = "192.168.0.11"
$controllerConnected = $true; $zmcHandle = [IntPtr]1
. ([scriptblock]::Create($defs))
. ([scriptblock]::Create($state))

# ------------------------------------ recorders and stubs ------------------------------------
# Every stub is silent on the pipeline, so whatever a real function returns is its own.
$script:log = New-Object System.Collections.ArrayList
$script:zmc = @{}
$script:cancelled = @()
$script:answer = $null
function Zmc-Exec([string]$c) { [void]$script:log.Add($c); if ($script:zmc.ContainsKey($c)) { return $script:zmc[$c] }; return "" }
function Clear-FeederQueue { [void]$script:log.Add("Clear-FeederQueue"); return $script:cancelled }
function Disable-Drives { [void]$script:log.Add("Disable-Drives") }
function Send-Gantry-Udp([string]$c) { [void]$script:log.Add("GANTRY:$c"); return $true }
function Send-Head-Udp([string]$c) { [void]$script:log.Add("HEAD:$c"); return $true }
function Write-JsonTo($resp, $obj) { $script:answer = $obj }
function Get-HomingBlockers { return @() }
function Test-SwitchHomeAvailable { return $false }
function Try-ConnectZmc { return $false }
function Test-AxesIdle { return $true }
function Lock-Gantry { return $true }
function Get-AxisStatusText([string]$s) { return "stub" }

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

# Runs $sb with the console captured. .out is everything $sb wrote to the pipeline, .console the
# non-empty lines it printed.
function Invoke-Captured([scriptblock]$sb) {
    $orig = [Console]::Out
    $sw = New-Object System.IO.StringWriter
    [Console]::SetOut($sw)
    try { $out = @(& $sb) } finally { [Console]::SetOut($orig) }
    $lines = @($sw.ToString() -split "\r?\n" | Where-Object { $_ -ne "" })
    return [pscustomobject]@{ out = $out; console = $lines }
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
}

function Test-OnlyBool($out, [bool]$want) {
    return (@($out).Count -eq 1 -and $out[0] -is [bool] -and $out[0] -eq $want)
}

function Test-SafeStateEntered {
    return (-not $machineState.armed -and $machineState.armed_by -eq "" -and -not $machineState.gantry_enabled -and -not $machineState.datum_set)
}

$fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}
function Show($r) {
    "      returned (" + @($r.out).Count + "): " + ((@($r.out) | ForEach-Object { "[" + $_.GetType().Name + "] " + $_ }) -join " | ")
    "      console: " + ($r.console -join " | ")
}

# ------------------------------------- Test-EncoderLimits -------------------------------------
$fe = 20.0
Reset-Machine
$gantryCfg.x_encoder_wired = $true
$script:zmc["?DPOS(0)"] = [string][int]($fe * $cal.pulses_per_mm_x)
$script:zmc["?MPOS(0)"] = "0"
$r = Invoke-Captured { Test-EncoderLimits }
Check (Test-OnlyBool $r.out $false) "following error: Test-EncoderLimits returns exactly one `$false"
Check (@($r.console | Where-Object { $_ -like "SAFE STATE: Axis 0 following error *" }).Count -eq 1) "following error: the console received the SAFE STATE line"
Check ((Test-SafeStateEntered) -and $machineState.last -like "SAFE STATE: Axis 0 following error *" -and @($script:log | Where-Object { $_ -eq "Disable-Drives" }).Count -eq 1) "following error: the safe state was entered once"
if ($fails) { Show $r }

Reset-Machine
$gantryCfg.x_encoder_wired = $true
$script:zmc["?DPOS(0)"] = [string][int]($fe * $cal.pulses_per_mm_x)
$script:zmc["?MPOS(0)"] = "0"
$r = Invoke-Captured { -not (Test-EncoderLimits) }
Check (Test-OnlyBool $r.out $true) "following error: -not (Test-EncoderLimits) is `$true, as Sync-Hardware-State reads it"

Reset-Machine
$gantryCfg.y_encoders_wired = $true
$script:zmc["?DPOS(1)"] = [string][int](2.0 * $cal.pulses_per_mm_y)
$script:zmc["?MPOS(1)"] = "0"
$script:zmc["?DPOS(2)"] = "0"
$script:zmc["?MPOS(2)"] = "0"
$r = Invoke-Captured { Test-EncoderLimits }
Check (Test-OnlyBool $r.out $false) "racking: Test-EncoderLimits returns exactly one `$false"
Check (@($r.console | Where-Object { $_ -like "SAFE STATE: RACKING: Y1 and Y2 disagree by *" }).Count -eq 1 -and (Test-SafeStateEntered)) "racking: the console received the SAFE STATE line and the safe state was entered"

Reset-Machine
$gantryCfg.x_encoder_wired = $true
$script:zmc["?DPOS(0)"] = "100"
$script:zmc["?MPOS(0)"] = "100"
$r = Invoke-Captured { Test-EncoderLimits }
Check ((Test-OnlyBool $r.out $true) -and $r.console.Count -eq 0 -and $machineState.armed -and $script:log -notcontains "Disable-Drives") "within the limits: exactly one `$true, nothing printed, nothing stopped"

Reset-Machine
$r = Invoke-Captured { Test-EncoderLimits }
Check ((Test-OnlyBool $r.out $true) -and $script:log.Count -eq 0) "no encoder wired (as built): exactly one `$true and no controller read"

# ------------------------------- Sync-Hardware-State's reading -------------------------------
# An axis alarm is also reported, so a second safe state would show if AXISSTATUS were read.
Reset-Machine
$gantryCfg.x_encoder_wired = $true
$script:zmc["?DPOS(0)"] = [string][int]($fe * $cal.pulses_per_mm_x)
$script:zmc["?MPOS(0)"] = "0"
$script:zmc["?DPOS(1)"] = "0"
$script:zmc["?LINK_AXIS(2)"] = "1"
foreach ($ax in 0, 1, 2) { $script:zmc["?AXISSTATUS($ax)"] = "4" }
$r = Invoke-Captured { Sync-Hardware-State }
$axisReads = @($script:log | Where-Object { $_ -like "?AXISSTATUS(*" })
Check ($axisReads.Count -eq 0) "Sync-Hardware-State reads no AXISSTATUS after Test-EncoderLimits entered the safe state"
Check (@($script:log | Where-Object { $_ -eq "Disable-Drives" }).Count -eq 1 -and $machineState.last -like "SAFE STATE: Axis 0 following error *") "... enters the safe state once, and keeps the following error as the reason"
Check ($r.out.Count -eq 0 -and @($r.console | Where-Object { $_ -like "SAFE STATE: *" }).Count -eq 1) "... prints the SAFE STATE line to the console and nothing to the pipeline"

# ------------------------------------- Save-MachineState (H2) -------------------------------------
# The state file is written from Sync-Hardware-State, which is the safe-state path's neighbour: it must put nothing on the pipeline, on a write that lands AND on one that is refused, and
# the write must really HAPPEN here (the earlier form of this test did not load the functions Save-MachineState calls, so it threw inside its own try and wrote nothing, and the checks passed anyway).
$machineStateLoad = "ok"
$script:machineStateKeep = $null; $script:machineStateLoadProblem = ""; $script:machineStateKeepOk = $true
$script:stateSaved = @{ json = $null; mono = $null }
$saveData = @{ calibration = $cal; current_position = @{ x_mm = 1.5; y_mm = 2.5; last_saved = "t" }; status = @{ datum_set_this_session = $true } }
$r = Invoke-Captured { Save-MachineState $saveData 1000.0 }
$writtenOk = $false
try { $writtenOk = ((Test-Path -LiteralPath $stateFile) -and ((Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json).current_position.x_mm -eq 1.5)) } catch { $writtenOk = $false }
Check ((Test-OnlyBool $r.out $true) -and $r.console.Count -eq 0 -and $writtenOk) "Save-MachineState writes machine-state.json (the file exists and holds what was saved), returns exactly one `$true and prints nothing"
# A file the loader could not read, and a disk that will not take the copy: the write is REFUSED, one `$false, nothing printed, the file byte for byte as it was.
[System.IO.File]::WriteAllText($stateFile, '{ not json', (New-Object System.Text.UTF8Encoding($false)))
$damaged = [System.IO.File]::ReadAllBytes($stateFile)
$machineStateLoad = "unreadable: the file is empty or could not be read"
$script:machineStateKeep = $null; $script:stateSaved = @{ json = $null; mono = $null }
. ([scriptblock]::Create('function Save-UnreadableDataCopy([string]$path) { return "" }'))
$r = Invoke-Captured { Save-MachineState $saveData 2000.0 }
$after = [System.IO.File]::ReadAllBytes($stateFile)
Check ((Test-OnlyBool $r.out $false) -and $r.console.Count -eq 0 -and $after.Length -eq $damaged.Length -and ([System.BitConverter]::ToString($after) -ceq [System.BitConverter]::ToString($damaged))) "Save-MachineState with a damaged file whose copy cannot be made: exactly one `$false, nothing printed, the file untouched"
$machineStateLoad = "ok"; $script:machineStateKeep = $null
. ([scriptblock]::Create([string](@($fnAsts | Where-Object { $_.Name -eq 'Save-UnreadableDataCopy' }) | Select-Object -First 1).Extent.Text))   # the server's own copy function again
Remove-Item -LiteralPath $stateFile -Force -ErrorAction SilentlyContinue

# ------------------------------------- Enter-SafeState -------------------------------------
Reset-Machine
$script:cancelled = @(3, 17)
$r = Invoke-Captured { Enter-SafeState "test reason" }
Check ($r.out.Count -eq 0) "Enter-SafeState writes nothing to the pipeline"
Check ($r.console.Count -eq 2 -and $r.console[0] -eq "Stop cancelled queued feeder strokes: 3, 17" -and $r.console[1] -eq "SAFE STATE: test reason") "... and prints the cancelled feeders, then SAFE STATE, on the console"
$coreOrder = "Clear-FeederQueue,HEAD:106r,GANTRY:101n,GANTRY:102n,GANTRY:106r,Disable-Drives"
Check ((($script:log -join ",") -eq $coreOrder) -and (Test-SafeStateEntered) -and $machineState.last -eq "SAFE STATE: test reason") "... clears the feeder queue, sends the vendor boards' stop frames, then the drives, and sets the same state as before"

Reset-Machine
$r = Invoke-Captured { Enter-SafeState "nothing queued" }
Check ($r.out.Count -eq 0 -and $r.console.Count -eq 1 -and $r.console[0] -eq "SAFE STATE: nothing queued") "with no feeder queued only the SAFE STATE line is printed"

# A console that throws on every write (a broken stdout redirect) must not stop the stop.
Reset-Machine
$script:cancelled = @(5)
$broken = New-Object System.IO.StringWriter
$broken.Dispose()
$orig = [Console]::Out
$threw = $null
[Console]::SetOut($broken)
try {
    try { $out = @(Enter-SafeState "console gone") } catch { $threw = $_ }
} finally { [Console]::SetOut($orig) }
Check ($null -eq $threw -and $out.Count -eq 0 -and (($script:log -join ",") -eq $coreOrder) -and (Test-SafeStateEntered) -and $machineState.last -eq "SAFE STATE: console gone") "a console that cannot be written keeps no part of the safe state from running, and raises nothing"
if ($threw) { "      raised: $threw" }

# ----------------------------------- Invoke-SoftwareStop -----------------------------------
# Not $stopOrder: that name is the server's, which Invoke-Stop reads.
$wantOrder = $coreOrder
Reset-Machine
$machineState.homing_active = $true
$r = Invoke-Captured { Invoke-SoftwareStop }
Check ($r.out.Count -eq 0 -and @($r.console | Where-Object { $_ -eq "SAFE STATE: Software STOP" }).Count -eq 1) "Invoke-SoftwareStop writes nothing to the pipeline and prints SAFE STATE: Software STOP"
Check ((($script:log -join ",") -eq $wantOrder) -and (Test-SafeStateEntered) -and -not $machineState.homing_active -and $machineState.last -like "SOFTWARE STOP*") "... sends the stop core's frames in its order, the vendor boards before the drives"

# ------------------------------------ Test-StopRequested ------------------------------------
Reset-Machine
$script:reqPath = "/api/stop"; $script:reqOn = $null
$r = Invoke-Captured { Test-StopRequested }
Check (Test-OnlyBool $r.out $true) "STOP during homing: Test-StopRequested returns exactly one `$true"
Check (@($r.console | Where-Object { $_ -eq "SAFE STATE: Software STOP" }).Count -eq 1) "STOP during homing: its SAFE STATE line reaches the console"
Check ((($script:log -join ",") -eq $wantOrder) -and (Test-SafeStateEntered) -and $script:answer.last -like "SOFTWARE STOP*") "STOP during homing: the stop core's frames, with no RAPIDSTOP(2) of its own ahead of them, answered"
if ($fails) { Show $r }

Reset-Machine
$script:reqPath = "/api/arm"; $script:reqOn = "0"
$r = Invoke-Captured { Test-StopRequested }
Check ((Test-OnlyBool $r.out $true) -and (Test-SafeStateEntered)) "disarm during homing: exactly one `$true, and the stop is carried out"

Reset-Machine
$script:reqPath = "/api/status"; $script:reqOn = $null
$r = Invoke-Captured { Test-StopRequested }
Check ((Test-OnlyBool $r.out $false) -and $r.console.Count -eq 0 -and $script:log.Count -eq 0 -and $machineState.armed -and -not $script:answer.error) "status poll during homing: exactly one `$false, answered, nothing stopped"

Reset-Machine
$script:reqPath = "/api/jog"; $script:reqOn = $null
$r = Invoke-Captured { Test-StopRequested }
Check ((Test-OnlyBool $r.out $false) -and $script:log.Count -eq 0 -and $script:answer.error -like "Busy*") "jog during homing: exactly one `$false, refused as busy"

# ------------------------------------- the source itself -------------------------------------
$esa = $fnAsts | Where-Object { $_.Name -eq 'Enter-SafeState' } | Select-Object -First 1
# The console lines are the stop core's since production-cycle plan step 5 (Enter-SafeState calls it).
# Nothing that is the stop or calls it prints to the pipeline either (production-cycle plan
# section 4): Sync-Hardware-State's two ZMC log lines went to [Console]::Out after review.
$core = $fnAsts | Where-Object { $_.Name -eq 'Invoke-Stop' } | Select-Object -First 1
$quiet = 'Enter-SafeState', 'Invoke-Stop', 'New-StopRecord', 'Set-StopHalts', 'Send-StopRapid', 'Send-StopBoardFrames', 'Stop-HomingSearch',
    'Sync-Hardware-State', 'Test-EncoderLimits', 'Test-StopRequested', 'Invoke-SoftwareStop', 'Test-GantryHealth', 'Save-MachineState',
    'Invoke-Supervision', 'Update-BoardLiveness', 'Update-HeadPing', 'Invoke-MachineTick', 'Invoke-MachineStateKeep', 'Save-UnreadableDataCopy'
$quietAsts = @($fnAsts | Where-Object { $quiet -contains $_.Name })
$printers = @($quietAsts | ForEach-Object { $_.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and @('Write-Output', 'echo', 'Write-Host', 'Out-Host', 'Out-Default') -contains $n.GetCommandName() }, $true) })
Check ($quietAsts.Count -eq $quiet.Count -and $printers.Count -eq 0) "the stop core, its stages, Enter-SafeState and every function here that calls them call no Write-Output, echo, Write-Host, Out-Host or Out-Default"
foreach ($pr in $printers) { "      prints: " + $pr.Extent.Text }
$writes = @($core.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Member.Extent.Text -eq 'WriteLine' }, $true))
$guarded = @($writes | Where-Object {
    $p = $_.Parent; $inTry = $false
    while ($p -and $p -ne $core) {
        if ($p -is [System.Management.Automation.Language.TryStatementAst] -and $p.CatchClauses.Count -gt 0) { $inTry = $true; break }
        $p = $p.Parent
    }
    $inTry
})
Check ($writes.Count -eq 2 -and $guarded.Count -eq 2) "both of its console writes sit inside a try with a catch"

$srcLines = [System.IO.File]::ReadAllLines((Resolve-Path $Server).Path)
$at = $esa.Extent.StartLineNumber - 1
$k = $at - 1
while ($k -ge 0 -and $srcLines[$k].TrimStart().StartsWith("#")) { $k-- }
$comment = ($srcLines[($k + 1)..($at - 1)] | ForEach-Object { $_.TrimStart().TrimStart('#').Trim() }) -join " "
$residuals = 'single-channel and needs a person', 'external device monitoring (EDM)', 'no guard interlock', 'enforces a travel limit', 'racking (Y1 against Y2) is undetected', "Z lifts or rotations"
$gone = @($residuals | Where-Object { $comment -notlike "*$_*" })
Check ($gone.Count -eq 0) "the comment above Enter-SafeState names every standing residual"
if ($gone.Count) { "      missing: " + ($gone -join "; ") }

$self = [System.IO.File]::ReadAllText($PSCommandPath)
$head = $self.Substring(0, [Math]::Min(4000, $self.Length))
$need = 'RECORD, not a safety function', 'single-channel E-stop that needs a person', 'EDM', 'guard interlock', 'travel limit', 'racking', 'Z lifts or rotations'
Check (@($need | Where-Object { -not $head.Contains($_) }).Count -eq 0) "this file's header states it is a record, not a safety function, with every residual"

Remove-Item -Recurse -Force $dir
if ($fails) { "$fails FAILED"; exit 1 } else { "ALL PASS" }
