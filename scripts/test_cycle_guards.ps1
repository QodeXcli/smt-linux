# Offline test of the cycle executor's guards (production-cycle plan step 18, review round 4, 2026-10-22): the things a green run of
# scripts/test_cycle_sim.ps1 did not pin, each one stated as the exact thing it protects, on the machine simulator.
#
#   (0)  the server calls Initialize-RunState before its request loop (and not inside it); the changed comment blocks restate the residuals;
#   (1)  Test-RunSettled, branch by branch (a pause waits for a nozzle that is down or inside its busy window, an R turn inside its busy
#        window, a gantry move awaited, a feeder stroke queued, a blow pair open - each one alone, and a quiet machine is settled);
#   (2)  the exact head datagrams of a four-part air run, in order: every Z frame, and every R frame with its sign and its scale (17.778 steps
#        per degree: 90 deg is 1600 steps, 180 deg is 3200), with a pick bite and a place press set - the allowance cancels, so the frames
#        are the same as with both at zero, and they are what the depth, less the allowance, less the hover, comes to;
#   (3)  a STOP-class refusal is HELD for 2 s and then faults (op_refused), neither at once nor never; the executor's own bound on an
#        arrival the tick's read-back never judged (gantry_unconfirmed) is 2 s past the move's deadline; the preflight is asked again between
#        batches (nozzle_unhomed stops the run before the second batch sends anything);
#   (4)  a restart loads a running, pausing OR paused run as interrupted (run.end once, nothing sent), and a run that had ended as it ended;
#   (5)  limit tokens: only the GANTRY board's are counted (a head board's y+ is not), and a count read before the run started is not held
#        against it;
#   (6)  R is open loop and the run works in relative steps: an R turn made by anything but the run (a manual route, during the run or while
#        it is paused) is a fault or a refused resume (r_changed), a nozzle outside the plan is not the run's business, and what was turned
#        before the run started is the run's zero; an R op passes the same gate as the manual R routes, so a head board that stopped
#        answering since the preflight is sent no R frame and no turn is recorded;
#   (7)  the run block the STOP's answer carries says 'stopped' (the operator's route, the disarm route, the stop core itself), not 'running';
#   (8)  Start-Run writes out a previous run's end that a STOP left pending (run.end once, the checkpoint says stopped); an unreadable
#        checkpoint is kept under a name of its own, journalled (config.file_unreadable), blocks the next run until it is abandoned, writes
#        no run.end for a run of no uid, and the next run carries r_unknown; a hover under the floor is the warning air_hover_low; a state
#        file that cannot be written after the plan was written refuses the run and leaves a plan that does not pair with the checkpoint;
#        Save-UnreadableDataCopy keeps bytes once and never throws.
#
# WARNING This is the AUTHOR'S MODEL of the machine, built from the same reading of the documents as the server. A green run says the
# executor does what it is written to do against that model; it measures nothing about the real machine. The standing residuals are
# unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; no
# controller or drive enforces a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is undetected on the
# machine; the vendor boards acknowledge nothing, so a Z height, an R angle and a vacuum are beliefs; and the effect of 106r on a Z lift is
# unproven. Not verified here: Windows PowerShell 5.1, and anything on the machine. The first real run happens only with hamed present and
# a hand on the E-stop.
#
#   pwsh -NoProfile -File scripts/test_cycle_guards.ps1
#   (on the machine PC: powershell.exe -NoProfile -File scripts\test_cycle_guards.ps1 - it opens no socket and contacts no address)
param([string]$Root = (Join-Path $PSScriptRoot ".."))
$ErrorActionPreference = 'Stop'
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
[System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')

$fails = 0
$total = 0
function Check([bool]$ok, [string]$what) {
    $script:total++
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}
function Check-Clean($problems, [string]$what) {
    $list = @($problems | Where-Object { $null -ne $_ -and [string]$_ -ne "" })
    if ($list.Count -eq 0) { Check $true $what } else { Check $false ($what + " - " + ($list -join " | ")) }
}
function Get-SinceMark([int]$mark) { return ([MachineSim]::Timeline.Count - $mark) }

. (Join-Path $PSScriptRoot 'lib/load_server.ps1')
$srv = Open-ServerSource -Root $Root
# Board addresses that are not on this network (TEST-NET-1) and the ZMC's loopback: nothing is ever contacted, the simulator replaces every sender.
$HeadIp = "192.0.2.2"; $GantryIp = "192.0.2.1"; $ZmcIp = "127.0.0.1"; $controllerConnected = $true
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
$simDir = Join-Path ([System.IO.Path]::GetTempPath()) ("cyclesim-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $simDir | Out-Null
. (Join-Path $PSScriptRoot 'sim/machine_sim.ps1')

function New-Plan2 { return (New-SimPlan 1 2 4 $false 'air' 'off') }
function Get-HeadFrames { return @([MachineSim]::Texts('head', 0, -1) | ForEach-Object { ([string]$_).Substring(5) }) }
function Get-Sha12([byte[]]$bytes) {
    $h = [System.Security.Cryptography.SHA256]::Create()
    try { return ([System.BitConverter]::ToString($h.ComputeHash($bytes))).Replace("-", "").ToLowerInvariant().Substring(0, 12) } finally { $h.Dispose() }
}
# The text of a route's body in the server (an IfStatementAst on $urlPath), as a scriptblock the test can run with its own stubs.
function Get-RouteScript([string]$path) {
    $ifs = $srv.server.top | ForEach-Object { $_.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq ('$urlPath -eq "' + $path + '"') }, $true) } | Select-Object -First 1
    if ($null -eq $ifs) { throw "route $path not found in the server" }
    $body = $ifs.Clauses[0].Item2.Extent.Text
    $body = $body.Substring(1, $body.Length - 2)
    return [scriptblock]::Create("`$urlPath = '" + $path + "'`nforeach (`$once in 1) {`n" + $body + "`n}")
}
$script:answer = $null
function Send-Json($obj) { $script:answer = ($obj | ConvertTo-Json -Depth 6) }
function Send-Refusal([string]$text) { $script:answer = $null }

# =====================================================================================================================
# (0) The server's start-up and the comment blocks
# =====================================================================================================================
$top = @($srv.server.top)
$initIdx = -1; $loopIdx = -1
for ($i = 0; $i -lt $top.Count; $i++) {
    $st = $top[$i]
    if ($initIdx -lt 0 -and $st -is [System.Management.Automation.Language.IfStatementAst] -and $st.Extent.Text -match 'Initialize-RunState\s*\}\s*$') { $initIdx = $i }
    if ($loopIdx -lt 0 -and $st -is [System.Management.Automation.Language.WhileStatementAst] -and $st.Condition.Extent.Text -match 'IsListening') { $loopIdx = $i }
}
Check ($initIdx -ge 0 -and $loopIdx -ge 0 -and $initIdx -lt $loopIdx) ("(0) the server loads run-state.json (Initialize-RunState) at start-up, before its request loop (statement " + $initIdx + " of the script, the loop is " + $loopIdx + ")")
$initCalls = @($top | ForEach-Object { $_.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Initialize-RunState' }, $true) })
Check ($initCalls.Count -eq 1) "(0) and the server calls Initialize-RunState exactly once"

$cycleText = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath (Join-Path $Root "cycle.ps1")).Path, [System.Text.Encoding]::UTF8)
$execText = $cycleText.Substring($cycleText.IndexOf("# === RUN EXECUTOR BEGIN"))
function Get-LeadingComment([string]$text, [string]$fn) {
    $m = [regex]::Match($text, '(?m)^function ' + [regex]::Escape($fn) + '\b')
    if (-not $m.Success) { return $null }
    $lines = $text.Substring(0, $m.Index).Split("`n")
    $keep = New-Object System.Collections.ArrayList
    for ($i = $lines.Count - 2; $i -ge 0; $i--) {
        if ($lines[$i].TrimStart().StartsWith('#')) { [void]$keep.Insert(0, $lines[$i]) } else { break }
    }
    return [regex]::Replace(($keep -join "`n"), '\s*\n\s*#\s*', ' ')
}
$residualRules = @(
    @{ re = 'single-channel'; what = 'the single-channel E-stop that needs a person' }
    @{ re = '\bEDM\b|external device monitoring'; what = 'no external device monitoring (EDM)' }
    @{ re = 'guard interlock'; what = 'no guard interlock' }
    @{ re = 'travel limit'; what = 'no controller- or drive-enforced travel limit' }
    @{ re = '[Rr]acking'; what = 'racking undetected' }
    @{ re = 'acknowledge'; what = 'the vendor boards acknowledge nothing' }
    @{ re = '106r'; what = 'the effect of 106r on a Z lift is unproven' }
)
foreach ($fn in @('Get-RunWatchProblem', 'Resume-Run', 'Request-Pause')) {
    $blk = Get-LeadingComment $execText $fn
    $missing = @()
    if ($null -eq $blk) { $missing = @('the function') }
    elseif ($fn -ceq 'Request-Pause') { $missing = @() }
    else { foreach ($rule in $residualRules) { if ($blk -notmatch $rule.re) { $missing += $rule.what } } }
    Check ($missing.Count -eq 0) ("(0) the comment block of " + $fn + " restates the standing residuals" + $(if ($missing.Count -gt 0) { " - missing: " + ($missing -join "; ") } else { "" }))
}
$srvText = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath (Join-Path $Root "webui-server.ps1")).Path, [System.Text.Encoding]::UTF8)
# The comment above the one line the stop core gained (the run block refresh) restates the residuals.
$ub = [regex]::Match($srvText, '(?s)(# Plan step 18: the run block the answer to this STOP carries.*?)\r?\n\s*try \{ if \(\$null -ne \$\{function:Update-RunBlock\}\) \{ Update-RunBlock \} \} catch \{ \}')
$stopMissing = @()
if (-not $ub.Success) { $stopMissing = @('the comment and the line') }
else {
    $ubText = [regex]::Replace($ub.Groups[1].Value, '\s*\n\s*#\s*', ' ')
    foreach ($rule in $residualRules) { if ($ubText -notmatch $rule.re) { $stopMissing += $rule.what } }
}
Check ($stopMissing.Count -eq 0) ("(0) the comment on the stop core's run-block refresh restates the standing residuals" + $(if ($stopMissing.Count -gt 0) { " - missing: " + ($stopMissing -join "; ") } else { "" }))

# =====================================================================================================================
# (1) Test-RunSettled, branch by branch
# =====================================================================================================================
function Test-Settled([string]$name, [bool]$expect, [scriptblock]$set) {
    Reset-SimWorld
    $u = @{ nozzles = @(1, 2); r_busy = @{} }
    $script:unit = $u
    & $set
    $got = [bool](Test-RunSettled $script:unit)
    Check ($got -eq $expect) ("(1) Test-RunSettled: " + $name + " -> " + $(if ($expect) { "settled" } else { "not settled" }) + $(if ($got -ne $expect) { " (was " + $got + ")" } else { "" }))
}
Test-Settled 'a quiet machine' $true { }
Test-Settled 'a plan nozzle believed down' $false { $script:machineState.z_heights['z_2'] = 1500 }
Test-Settled 'a nozzle outside the plan believed down' $true { $script:machineState.z_heights['z_5'] = 1500 }
Test-Settled 'a plan nozzle inside its Z busy window' $false { $script:machineState.z_state['z_1'] = @{ busy_until_ms = ((Get-MonoMs) + 500.0); left = $true } }
Test-Settled 'a plan nozzle past its Z busy window' $true { $script:machineState.z_state['z_1'] = @{ busy_until_ms = ((Get-MonoMs) - 5.0); left = $true } }
Test-Settled 'an R turn inside its busy window' $false { $script:unit.r_busy[1] = (Get-MonoMs) + 500.0 }
Test-Settled 'an R turn past its busy window' $true { $script:unit.r_busy[1] = (Get-MonoMs) - 1.0 }
Test-Settled 'a gantry move awaited' $false { $script:gantryTarget = @{ px = 1; py = 1; t0 = 0.0; predictedMs = 1.0; deadlineMs = 99.0 } }
Test-Settled 'a feeder stroke queued' $false { [void]$script:feederSync.queue.Add(@{ feeder = 3 }) }
Test-Settled 'a blow pair open' $false { $script:blowOpen[3] = $true }

# =====================================================================================================================
# (2) The head datagrams of a four-part air run, exactly
# =====================================================================================================================
# Part j has nozzle j+1 (the letters a to d for R, A to D for Z) and the angles 0, 90, 180 (from -90 against a pocket of 90) and 180, so
# the R turns are 90 deg = 1600 steps (17.778 steps per degree), and 180 deg = 3200 steps twice. A Z down command is NEGATIVE on the wire
# (z_down_sign -1), and its depth is the surface the part would be touched at, less the hover: 100 steps per mm.
$expected = @(
    '00-1500A', '001500A', '00-469A', '00469A'
    '00-1465B', '001465B', '001600b', '00-437B', '00437B', '00-1600b'
    '00-1470C', '001470C', '003200c', '00-484C', '00484C', '00-3200c'
    '00-1535D', '001535D', '003200d', '00-460D', '00460D', '00-3200d'
)
Reset-SimWorld @{ cycleEdit = { param($c) $c.pick_bite_mm.mm = 1.0; $c.place_press_mm.mm = 0.5 } }
$null = Start-SimRun (New-SimPlan 1 4 4 $false 'air' 'off')
$null = Wait-SimRunEnd 3000
$framesAllowance = @(Get-HeadFrames)
Check ([string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 4 -and (Get-SimViolations).Count -eq 0) "(2) the four-part run (pick bite 1.0 mm, place press 0.5 mm) completes with no monitor fired"
Check (($framesAllowance -join ' ') -ceq ($expected -join ' ')) ("(2) its head datagrams are exactly the expected " + $expected.Count + ", in order: " + ($framesAllowance -join ' '))
# The pick depths are the feeders' depth plus the tip delta less the hover: 20.0, 20.0 - 0.35, 19.5 + 0.2 and 20.25 + 0.1, less 5.0.
$rows = $script:run.rows
$derived = @()
foreach ($ix in 0..3) {
    $row = $rows[$ix]
    $let = [string]([char]([int][char]'A' + [int]$row.nozzle - 1))
    $derived += ("00-" + [string][int][Math]::Round(([double]$row.pick_depth_mm - 1.0 - 5.0) * 100.0) + $let)
}
$pickFrames = @($framesAllowance | Where-Object { $_ -cmatch '^00-\d+[A-D]$' })
Check ($derived[0] -ceq '00-1500A' -and $derived[1] -ceq '00-1465B' -and $derived[2] -ceq '00-1470C' -and $derived[3] -ceq '00-1535D') ("(2) the pick depth the check computed, less the bite and the hover, is the Z frame: " + ($derived -join ' '))
Check ($pickFrames.Count -eq 8) "(2) there are eight Z-down frames (a pick and a place for each of four parts)"
$placeDerived = @()
foreach ($ix in 0..3) {
    $row = $rows[$ix]
    $let = [string]([char]([int][char]'A' + [int]$row.nozzle - 1))
    $placeDerived += ("00-" + [string][int][Math]::Round(([double]$row.place_depth_mm - 0.5 - 5.0) * 100.0) + $let)
}
Check (($placeDerived -join ' ') -ceq '00-469A 00-437B 00-484C 00-460D') ("(2) the place depth the check computed, less the press and the hover, is the Z frame: " + ($placeDerived -join ' '))
# With both allowances at zero the same frames go out: the bite and the press are in the validator's depth and come out of the air depth again.
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 4 4 $false 'air' 'off')
$null = Wait-SimRunEnd 3000
$framesZero = @(Get-HeadFrames)
Check (($framesZero -join ' ') -ceq ($expected -join ' ')) "(2) with the bite and the press at zero the same datagrams go out: the allowance cancels (the nozzle stops at the hover over the surface, not at the part)"
Check ([MachineSim]::RSteps[1] -eq 0 -and [MachineSim]::RSteps[2] -eq 0 -and [MachineSim]::RSteps[3] -eq 0 -and [MachineSim]::RSteps[4] -eq 0) "(2) and the net R of every nozzle is zero in the model after the run"

# =====================================================================================================================
# (3) The holds and the bounds
# =====================================================================================================================
# A STOP-class refusal (here: a machine a STOP halted, refusing the first move) is held, not a fault at once, and not held for ever.
Reset-SimWorld
$null = Start-SimRun (New-Plan2)
$script:h3 = $false
$script:runOpHook = { param($r, $op) if (-not $script:h3 -and [int]$r.op_i -lt $r.ops.Count -and [string]$r.ops[[int]$r.op_i].k -ceq 'z_down') { $script:h3 = $true; $script:stopSync.halt = $true } }
$ok = Invoke-SimUntil { $script:h3 } 600
$script:runOpHook = $null
$mark = [MachineSim]::Mark()
Invoke-SimTicks 1
$r = $script:run
Check ($ok -and [string]$r.state -ceq 'running' -and $null -ne $r.hold_since_ms) "(3) a Z descent refused because a STOP halted the machine is held: the run is still running and the hold has started"
$h0 = [double]$r.hold_since_ms
Invoke-SimTicks 35
Check ([string]$r.state -ceq 'running' -and (Get-SinceMark $mark) -eq 0 -and ([double](Get-MonoMs) - $h0) -ge 1700.0) ("(3) 1.7 s or more into the hold the run is still running and nothing has been sent (held " + ([double](Get-MonoMs) - $h0) + " ms)")
$k = 0
while ($k -lt 20 -and (Test-RunStateActive ([string]$r.state))) { Invoke-SimTick; $k++ }
$held = $null
if ($null -ne $r.ended_ms) { $held = [double]$r.ended_ms - $h0 }
Check ([string]$r.state -ceq 'stopped' -and [string]$r.why.code -ceq 'op_refused') ("(3) after 2 s the hold ends in a fault: stopped as op_refused (state " + [string]$r.state + ", code " + [string]$r.why.code + ")")
Check ($null -ne $held -and $held -ge 2000.0 -and $held -le 2200.0) ("(3) and it ended 2000 to 2200 ms after the hold began (" + $held + " ms)")
$script:stopSync.halt = $false

# The executor's own bound on an arrival the tick's read-back never judged: 2 s past the move's deadline.
Reset-SimWorld
$null = Start-SimRun (New-Plan2)
$r = $script:run
$opW = @{ k = 'wait_gantry'; n = 1; ref = 'R1-1'; label = 'move_pick'; feeder = 3; r_wait = $false }
$now = [double](Get-MonoMs)
$script:gantryTarget = @{ px = 1.0; py = 1.0; t0 = ($now - 5000.0); predictedMs = 100.0; deadlineMs = ($now - 1500.0) }
$resAll = @(Invoke-RunOp $r $opW)
Check ([string]$resAll[$resAll.Count - 1] -ceq 'wait' -and [string]$r.state -ceq 'running') "(3) a gantry arrival 1.5 s past its deadline is still waited for (the tick's read-back judges it)"
$script:gantryTarget = @{ px = 1.0; py = 1.0; t0 = ($now - 5000.0); predictedMs = 100.0; deadlineMs = ($now - 2500.0) }
$resAll = @(Invoke-RunOp $r $opW)
Check ([string]$resAll[$resAll.Count - 1] -ceq 'fault' -and [string]$r.state -ceq 'stopped' -and [string]$r.why.code -ceq 'gantry_unconfirmed') ("(3) and 2.5 s past its deadline the executor stops the machine itself: gantry_unconfirmed (state " + [string]$r.state + ", code " + [string]$r.why.code + ")")

# The preflight is asked again between batches: a nozzle that lost its height between batch 1 and batch 2 stops the run before batch 2 sends anything.
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 8 4 $false 'air' 'off')
$null = Wait-SimRunEnd 3000
Check ([string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 8 -and [int]$script:run.batch_count -eq 2) "(3) fixture: a 1 x 8 plan of two batches completes without the hook"
Reset-SimWorld
$null = Start-SimRun (New-SimPlan 1 8 4 $false 'air' 'off')
$script:pfFired = $false
$script:runOpHook = { param($r, $op) if (-not $script:pfFired -and [int]$r.batch_i -eq 0 -and [int]$r.op_i -ge $r.ops.Count) { $script:pfFired = $true; $script:machineState.z_homed = $false } }
$null = Wait-SimRunEnd 3000
$script:runOpHook = $null
Check ($script:pfFired -and [string]$script:run.state -ceq 'stopped' -and [string]$script:run.why.code -ceq 'nozzle_unhomed' -and [int]$script:run.done -eq 4 -and @(Get-SimJournal 'cycle.place').Count -eq 4) ("(3) a nozzle that is no longer homed between the batches stops the run as nozzle_unhomed with four placements done (state " + [string]$script:run.state + ", code " + [string]$script:run.why.code + ", done " + [int]$script:run.done + ")")
Check-Clean (Get-SimStopProblems) "(3) and that stop is consistent: boards before RAPIDSTOP(2), nothing after, feeders at rest, checkpoint agrees"

# =====================================================================================================================
# (4) A restart loads every state
# =====================================================================================================================
function Set-CheckpointState([string]$state) {
    $j = Read-SimRunState
    $j.state = $state
    Write-SimText $script:runStateFile ($j | ConvertTo-Json -Depth 6)
}
foreach ($was in @('running', 'pausing', 'paused')) {
    Reset-SimWorld
    $null = Start-SimRun (New-Plan2)
    Invoke-SimTicks 10
    Set-CheckpointState $was
    $uid = [string]$script:run.uid
    $script:run = $null; $script:runActive = $false; $script:runOpHook = $null
    $script:simJournal.Clear()
    $mark = [MachineSim]::Mark()
    Initialize-RunState
    $ends = @(Get-SimJournal 'run.end')
    Check ($null -ne $script:run -and [string]$script:run.state -ceq 'interrupted' -and [string]$script:run.uid -ceq $uid -and [string]$script:run.why.code -ceq 'server_restarted' -and -not (Test-RunActive)) ("(4) a checkpoint that says '" + $was + "' is loaded as interrupted (server_restarted), and does not hold the machine")
    Check ($ends.Count -eq 1 -and [string]$ends[0].data.end_state -ceq 'interrupted' -and [string]$ends[0].data.run_uid -ceq $uid) ("(4) and its end is journaled once as interrupted (was '" + $was + "')")
    Check ([string](Read-SimRunState).state -ceq 'interrupted' -and (Get-SinceMark $mark) -eq 0) ("(4) the checkpoint is written back as interrupted and nothing is sent (was '" + $was + "')")
    Invoke-SimTicks 10
    Check ((Get-SinceMark $mark) -eq 0 -and [string]$script:run.state -ceq 'interrupted') ("(4) ten ticks later nothing has resumed by itself (was '" + $was + "')")
}
foreach ($was in @('completed', 'stopped', 'cancelled', 'interrupted')) {
    Reset-SimWorld
    $null = Start-SimRun (New-Plan2)
    Invoke-SimTicks 10
    Set-CheckpointState $was
    $script:run = $null; $script:runActive = $false; $script:runOpHook = $null
    $script:simJournal.Clear()
    Initialize-RunState
    Check ([string]$script:run.state -ceq $was -and @(Get-SimJournal 'run.end').Count -eq 0 -and -not (Test-RunActive)) ("(4) a checkpoint that says '" + $was + "' is loaded as it ended: no run.end again, the machine is not held")
}

# =====================================================================================================================
# (5) Limit tokens
# =====================================================================================================================
$hw = ConvertFrom-BoardReport $HeadIp 'y+'
Check ([string]$hw.board -ceq 'head' -and [string]$hw.kind -ceq 'limit') "(5) fixture: a 'y+' from the head board's address is a limit-kind word of the head board"
Reset-SimWorld
$null = Start-SimRun (New-Plan2)
Invoke-SimTicks 3
$tok0 = [long]$script:boardLimitTokens
Send-SimBoardWord 'head' 'y+'
Invoke-SimTicks 2
Check ([long]$script:boardLimitTokens -eq $tok0 -and [string]$script:run.state -ceq 'running') "(5) a limit-kind word from the HEAD board is not counted and does not stop the run (only the gantry board's x+ x- y+ y- are limits of the gantry)"
$null = Wait-SimRunEnd 3000
Check ([string]$script:run.state -ceq 'completed') "(5) and the run completes"
# A count read before the run started is the run's baseline.
Reset-SimWorld
Send-SimBoardWord 'gantry' 'y+'
Invoke-SimTicks 2
Check ([long]$script:boardLimitTokens -eq 1) "(5) fixture: the gantry board's y+ is counted (1)"
$null = Start-SimRun (New-Plan2)
Check ([long]$script:run.limit0 -eq 1) "(5) a run started after that reads the count as its baseline (limit0 = 1)"
$null = Wait-SimRunEnd 3000
Check ([string]$script:run.state -ceq 'completed') "(5) and a limit reported BEFORE the run started does not stop it"
# A limit reported after the start does: nothing is forgiven.
Reset-SimWorld
$null = Start-SimRun (New-Plan2)
Invoke-SimTicks 3
Send-SimBoardWord 'gantry' 'x-'
$null = Wait-SimRunEnd 3000
Check ([string]$script:run.state -ceq 'stopped' -and [string]$script:run.why.code -ceq 'limit_token') "(5) a limit the gantry board reports after the start stops the run (limit_token)"

# A limit the gantry board reports while the run is PAUSED is not forgiven by the resume: the baseline is the count read at the start.
Reset-SimWorld
$null = Start-SimRun (New-Plan2)
$null = Request-Pause
$null = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 800
Check ([string]$script:run.state -ceq 'paused' -and [long]$script:run.limit0 -eq 0) "(5) fixture: a run paused with the limit count at zero"
Send-SimBoardWord 'gantry' 'y+'
Invoke-SimTicks 2
$mark = [MachineSim]::Mark()
$rs = Resume-Run
Check (-not $rs.ok -and [string]$rs.code -ceq 'limit_token' -and [string]$script:run.state -ceq 'paused' -and [long]$script:run.limit0 -eq 0 -and (Get-SinceMark $mark) -eq 0) "(5) a limit reported while the run is paused refuses the resume (limit_token): the baseline is not moved, the run stays paused, nothing is sent"
$rs = Resume-Run
Check (-not $rs.ok -and [string]$rs.code -ceq 'limit_token') "(5) and asking again is refused again: the count is not forgiven by having been seen once"
$pa = Abandon-Run
Check ($pa.ok -and [string]$script:run.state -ceq 'cancelled') "(5) the operator abandons it"

# =====================================================================================================================
# (6) R is open loop: an R turn the run did not make
# =====================================================================================================================
# A manual R turn of a plan nozzle during the run.
Reset-SimWorld
$null = Start-SimRun (New-Plan2)
$script:hook6 = $false
$script:runOpHook = { param($r, $op) if (-not $script:hook6 -and [string]$op.k -ceq 'record' -and [string]$op.ref -ceq 'R1-1') { $script:hook6 = $true; $null = Move-NozzleR 2 100 'step' } }
$null = Wait-SimRunEnd 3000
$script:runOpHook = $null
$fr = Get-SimStopFrames 0
Check ($script:hook6 -and [string]$script:run.state -ceq 'stopped' -and [string]$script:run.why.code -ceq 'r_changed' -and [int]$script:run.done -eq 1) ("(6) a manual R turn of a plan nozzle during the run stops it: r_changed (state " + [string]$script:run.state + ", code " + [string]$script:run.why.code + ")")
Check ([string]$script:run.why.msg -match 'Nozzle 2' -and $fr.head106 -ge 0 -and $fr.rapid -gt $fr.head106) "(6) and the reason names the nozzle, and the board frames precede the ZMC's RAPIDSTOP(2)"
# A manual R turn of a nozzle outside the plan is not the run's business.
Reset-SimWorld
$null = Start-SimRun (New-Plan2)
$script:hook6 = $false
$script:runOpHook = { param($r, $op) if (-not $script:hook6 -and [string]$op.k -ceq 'record' -and [string]$op.ref -ceq 'R1-1') { $script:hook6 = $true; $null = Move-NozzleR 6 100 'step' } }
$null = Wait-SimRunEnd 3000
$script:runOpHook = $null
Check ($script:hook6 -and [string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2) "(6) an R turn of a nozzle outside the plan (nozzle 6) does not stop the run"
# What was turned before the run started is the run's zero.
Reset-SimWorld
$mv = Move-NozzleR 1 500 'step'
Check ($null -eq $mv.refusal -and [int]$machineState.r_steps['r_1'] -eq 500) "(6) fixture: nozzle 1 was turned by hand, 500 steps, before the run"
$null = Start-SimRun (New-Plan2)
Check ([int]$script:run.r_base[1] -eq 500 -and [int]$script:run.r_base[2] -eq 0) "(6) the run reads each plan nozzle's count as its zero (r_base)"
$null = Wait-SimRunEnd 3000
Check ([string]$script:run.state -ceq 'completed' -and [int]$machineState.r_steps['r_1'] -eq 500 -and [int]$machineState.r_steps['r_2'] -eq 0) "(6) and the run completes: what was turned before it is not a change, and the run leaves every nozzle as it found it"
# A manual R turn while the run is paused refuses the resume; putting the nozzle back allows it.
Reset-SimWorld
$null = Start-SimRun (New-Plan2)
$null = Request-Pause
$null = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' } 800
Check ([string]$script:run.state -ceq 'paused') "(6) fixture: the run paused"
$mv = Move-NozzleR 1 -80 'step'
$mark = [MachineSim]::Mark()
$rs = Resume-Run
Check (-not $rs.ok -and [string]$rs.code -ceq 'r_changed' -and [string]$script:run.state -ceq 'paused' -and (Get-SinceMark $mark) -eq 0) "(6) an R turn made by hand while the run is paused refuses the resume (r_changed): the run stays paused and nothing is sent"
Invoke-SimTicks 20
Check ([string]$script:run.state -ceq 'paused') "(6) and 20 ticks later it is still paused: a refused resume does not stop or resume the run by itself"
$mv = Move-NozzleR 1 80 'step'
$rs = Resume-Run
Check ($rs.ok -and [string]$script:run.state -ceq 'running') "(6) the operator puts the nozzle back (+80 steps): the resume is accepted"
$null = Wait-SimRunEnd 3000
Check ([string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2) "(6) and the run completes"

# An R op passes the manual routes' gate: a head board that stopped answering since the preflight is sent no R frame.
Reset-SimWorld
$null = Start-SimRun (New-Plan2)
$script:hook6 = $false
$script:runOpHook = {
    param($r, $op)
    if ($script:hook6) { return }
    if ([int]$r.op_i -ge $r.ops.Count) { return }
    $next = $r.ops[[int]$r.op_i]
    if ([string]$next.k -ceq 'r_turn' -and [string]$next.ref -ceq 'R1-2') {
        $script:hook6 = $true
        Set-SimHeadPing $false
        $script:headPing.seenMs = (Get-MonoMs) - 60000.0
    }
}
$null = Wait-SimRunEnd 3000
$script:runOpHook = $null
Check ($script:hook6 -and [string]$script:run.state -ceq 'stopped' -and [string]$script:run.why.code -ceq 'head_unreachable') ("(6) a head board that stopped answering stops the run at the R op: head_unreachable (state " + [string]$script:run.state + ", code " + [string]$script:run.why.code + ")")
Check ([MachineSim]::Count('head', '^00-?1600b$', 0, -1) -eq 0 -and [MachineSim]::RSteps[2] -eq 0 -and [int]$machineState.r_steps['r_2'] -eq 0) "(6) no R frame was sent to nozzle 2, and the server's count of its R steps is unchanged"
Check (@($script:run.r_open.Keys).Count -eq 0 -and -not $script:run.r_busy.ContainsKey(2)) "(6) and no turn was recorded for it: r_open is empty and the nozzle has no R busy window"

# =====================================================================================================================
# (7) The run block in the STOP's answer
# =====================================================================================================================
$stopRoute = Get-RouteScript '/api/stop'
$armRoute = Get-RouteScript '/api/arm'
Reset-SimWorld
$null = Start-SimRun (New-Plan2)
Invoke-SimTicks 4
Check ([string]$machineState.run.state -ceq 'running') "(7) fixture: the machine state carries the running run"
$script:answer = $null
& $stopRoute
$j = $script:answer | ConvertFrom-Json
Check ($null -ne $j -and [string]$j.run.state -ceq 'stopped' -and [string]$j.run.why.code -ne "") ("(7) the answer of /api/stop carries the run as stopped, with a code, before any tick (state " + [string]$j.run.state + ", why " + [string]$j.run.why.code + ")")
Check ([string]$script:run.state -ceq 'stopped' -and $null -ne $script:run.end_pending) "(7) and the run's end is still pending for the tick (nothing was written by the stop's first stage)"
Reset-SimWorld
$null = Start-SimRun (New-Plan2)
Invoke-SimTicks 4
$request = @{ QueryString = @{ on = '0' } }
$script:answer = $null
& $armRoute
$j = $script:answer | ConvertFrom-Json
Check ($null -ne $j -and [string]$j.run.state -ceq 'stopped' -and [string]$j.run.why.code -ceq 'operator_disarm') ("(7) the answer of /api/arm?on=0 (the disarm) carries the run as stopped (operator_disarm): state " + [string]$j.run.state + ", why " + [string]$j.run.why.code)
Reset-SimWorld
$null = Start-SimRun (New-Plan2)
Invoke-SimTicks 4
Enter-SafeState "Park: X did not arrive within 30 s" "move_timeout"
Check ([string]$machineState.run.state -ceq 'stopped') "(7) after Enter-SafeState the machine state's run block says stopped at once"
Reset-SimWorld
$null = Start-SimRun (New-Plan2)
Invoke-SimTicks 4
Invoke-SimDoorStop 'guards'
Invoke-SimTicks 1
Check ([string]$machineState.run.state -ceq 'stopped') "(7) one tick after the second door's STOP the machine state's run block says stopped"
# A run that is not active is not touched by a later stop.
Reset-SimWorld
$null = Start-SimRun (New-Plan2)
$null = Wait-SimRunEnd 3000
Invoke-SimOperatorStop
Check ([string]$machineState.run.state -ceq 'completed' -and [string]$script:run.state -ceq 'completed') "(7) a STOP after a run completed leaves its block as completed"

# =====================================================================================================================
# (8) Start-Run, the checkpoint and its files
# =====================================================================================================================
# A previous run's end that a STOP left pending is written out by the next Start-Run.
Reset-SimWorld
$null = Start-SimRun (New-Plan2)
Invoke-SimTicks 8
$uidOld = [string]$script:run.uid
$null = Invoke-SoftwareStop
Check ([string]$script:run.state -ceq 'stopped' -and $null -ne $script:run.end_pending -and @(Get-SimJournal 'run.end').Count -eq 0) "(8) fixture: a stopped run whose end is still pending (no tick since the stop)"
$mark = [MachineSim]::Mark()
$res = Start-Run (ConvertTo-SimPlanObject (New-Plan2))
$ends = @(Get-SimJournal 'run.end')
Check (-not $res.ok -and [string]$res.code -ceq 'run_check_failed' -and (Get-SinceMark $mark) -eq 0) "(8) the Start-Run after it is refused (the machine is disarmed after the stop) and sends nothing"
Check ($ends.Count -eq 1 -and [string]$ends[0].data.end_state -ceq 'stopped' -and [string]$ends[0].data.run_uid -ceq $uidOld -and $null -eq $script:run.end_pending) "(8) and the old run's end was written out first: run.end once, stopped, and nothing pending"
Check ([string](Read-SimRunState).state -ceq 'stopped' -and [string](Read-SimRunState).uid -ceq $uidOld) "(8) and the checkpoint says stopped"
Invoke-SimTicks 10
Check (@(Get-SimJournal 'run.end').Count -eq 1) "(8) ten ticks later there is still exactly one run.end"
# The same, with the machine brought back up, so that the new run starts and replaces the old one in memory.
Reset-SimWorld
$null = Start-SimRun (New-Plan2)
Invoke-SimTicks 8
$uidOld = [string]$script:run.uid
$null = Invoke-SoftwareStop
$null = Invoke-HeadInit 30
$null = Invoke-Arm
Set-Datum 300.0 200.0 'switch_home'
$machineState.datum_id = 'D1'
$planNew = New-Plan2
$planNew.run_uid = 'c4d5e6f7-0a1b-4c2d-8e3f-a1b2c3d4e5f6'
$res = Start-Run (ConvertTo-SimPlanObject $planNew)
if ($res.ok) {
    $ends = @(Get-SimJournal 'run.end')
    Check ([string]$script:run.uid -ceq 'c4d5e6f7-0a1b-4c2d-8e3f-a1b2c3d4e5f6' -and $ends.Count -eq 1 -and [string]$ends[0].data.run_uid -ceq $uidOld -and [string]$ends[0].data.end_state -ceq 'stopped') "(8) a new run that starts at once replaces the old one in memory, and the old run's end (stopped) is in the journal, once"
} else {
    Check ($false) ("(8) fixture: the machine could not be brought back without a tick: " + [string]$res.code + " " + [string]$res.text)
}

# An unreadable checkpoint.
Reset-SimWorld
$garbage = "{ this is not json " + [guid]::NewGuid().ToString("N")
Write-SimText $script:runStateFile $garbage
$garbageBytes = [System.IO.File]::ReadAllBytes($script:runStateFile)
$copyPath = $script:runStateFile + ".unreadable-" + (Get-Sha12 $garbageBytes)
$copyLeaf = Split-Path -Leaf $copyPath
$script:run = $null
$script:simJournal.Clear()
Initialize-RunState
Check ([string]$script:run.state -ceq 'interrupted' -and [string]$script:run.why.code -ceq 'state_unreadable' -and [bool]$script:run.unreadable) "(8) an unreadable checkpoint is loaded as an interrupted run of unknown identity"
Check ((Test-Path -LiteralPath $copyPath) -and (@([System.IO.File]::ReadAllBytes($copyPath)) -join ',') -ceq ($garbageBytes -join ',')) ("(8) its bytes are kept, whole, as " + $copyLeaf)
Check ([string]$script:run.unreadable_copy -ceq $copyPath) "(8) and the run records where"
$fu = @(Get-SimJournal 'config.file_unreadable')
Check ($fu.Count -eq 1 -and [string]$fu[0].data.file -ceq 'run-state.json' -and [string]$fu[0].data.copy -ceq $copyLeaf) "(8) config.file_unreadable is journaled once, naming the file and the copy"
Check (([System.IO.File]::ReadAllText($script:runStateFile)) -ceq $garbage -and @(Get-SimJournal 'run.end').Count -eq 0) "(8) the unreadable file is left as it was, and no run.end is written for a run of no identity"
$mark = [MachineSim]::Mark()
$res = Start-Run (ConvertTo-SimPlanObject (New-Plan2))
Check (-not $res.ok -and [string]$res.code -ceq 'run_state_unreadable' -and (Get-SinceMark $mark) -eq 0 -and ([System.IO.File]::ReadAllText($script:runStateFile)) -ceq $garbage -and [bool]$script:run.unreadable) "(8) no run starts while that checkpoint is unread (run_state_unreadable): nothing sent, the file untouched"
Check (@((Get-RunFaultCodes).refusals) -ccontains 'run_state_unreadable') "(8) and run_state_unreadable is a listed refusal"
$rs = Resume-Run
Check (-not $rs.ok -and [string]$rs.code -ceq 'run_not_resumable') "(8) the placeholder cannot be resumed"
$pa = Abandon-Run
Check ($pa.ok -and [string]$script:run.state -ceq 'cancelled' -and -not (Test-RunActive)) "(8) the operator abandons it: cancelled"
Check (@(Get-SimJournal 'run.end').Count -eq 0) "(8) and still no run.end is written for a run that never had an identity"
$sNow = Read-SimRunState
Check ($null -ne $sNow -and [string]$sNow.state -ceq 'cancelled') "(8) the checkpoint file is now a readable file that says cancelled"
Check ((@([System.IO.File]::ReadAllBytes($copyPath)) -join ',') -ceq ($garbageBytes -join ',')) "(8) and the evidence is still whole under its own name"
$res = Start-Run (ConvertTo-SimPlanObject (New-Plan2))
Check ($res.ok) ("(8) after the abandon a run starts: " + [string]$res.code + " " + [string]$res.text)
$wc = @($res.status.warnings | ForEach-Object { [string]$_.code })
Check ($wc -contains 'r_unknown') "(8) and it carries the warning r_unknown: whether a nozzle was left turned is not known"
$wr = @($res.status.warnings | Where-Object { [string]$_.code -ceq 'r_unknown' })
Check ($wr.Count -eq 1 -and [string]$wr[0].args.copy -ceq $copyPath) "(8) and the warning names where the old bytes are"
Check (@((Get-RunExecWarningCodes)) -ccontains 'r_unknown') "(8) and r_unknown is a listed warning code"
$null = Wait-SimRunEnd 3000
Check ([string]$script:run.state -ceq 'completed' -and (@([System.IO.File]::ReadAllBytes($copyPath)) -join ',') -ceq ($garbageBytes -join ',')) "(8) the run completes, and the evidence is still whole"
# The same bytes at a second start are kept once.
Write-SimText $script:runStateFile $garbage
$script:run = $null
Initialize-RunState
Check ([string]$script:run.unreadable_copy -ceq $copyPath -and @(Get-ChildItem -LiteralPath $simDir -Filter $copyLeaf).Count -eq 1) "(8) the same bytes found again at the next start are kept once, under the same name"

# Save-UnreadableDataCopy by itself.
Reset-SimWorld
$p1 = Join-Path $simDir "unit-a.json"
Write-SimText $p1 "unit-a bytes"
$c1 = Save-UnreadableDataCopy $p1
$expectC1 = $p1 + ".unreadable-" + (Get-Sha12 ([System.IO.File]::ReadAllBytes($p1)))
Check ($c1 -ceq $expectC1 -and (Test-Path -LiteralPath $c1) -and [System.IO.File]::ReadAllText($c1) -ceq "unit-a bytes") "(8) Save-UnreadableDataCopy keeps a file's bytes beside it under the first 12 hex digits of their sha256"
Write-SimText $c1 "someone changed the copy"
$c1b = Save-UnreadableDataCopy $p1
Check ($c1b -ceq $c1 -and [System.IO.File]::ReadAllText($c1) -ceq "someone changed the copy") "(8) and never overwrites a copy that is there"
Check ((Save-UnreadableDataCopy (Join-Path $simDir "no-such-file.json")) -ceq "" -and (Save-UnreadableDataCopy "") -ceq "") "(8) a missing file, and no path, give an empty answer"
$threw = $false
$dirAnswer = "x"
try { $dirAnswer = Save-UnreadableDataCopy $simDir } catch { $threw = $true }
Check (-not $threw -and $dirAnswer -ceq "") "(8) a path that is a folder gives an empty answer and no exception"

# A hover under the floor is a warning.
Reset-SimWorld @{ cycleEdit = { param($c) $c.hover_mm.mm = 0.5 } }
$res = Start-Run (ConvertTo-SimPlanObject (New-Plan2))
$hw = @($res.status.warnings | Where-Object { [string]$_.code -ceq 'air_hover_low' })
Check ($res.ok -and $hw.Count -eq 1 -and [double]$hw[0].args.hover_mm -eq 0.5 -and [double]$hw[0].args.floor_mm -eq 1.0) ("(8) a hover of 0.5 mm (under the 1.0 mm floor) is the warning air_hover_low, with the figures: " + [string]$res.code + " " + (($res.status.warnings | ForEach-Object { [string]$_.code }) -join ","))
Check (@((Get-RunExecWarningCodes)) -ccontains 'air_hover_low') "(8) and air_hover_low is a listed warning code"
Reset-SimWorld @{ cycleEdit = { param($c) $c.hover_mm.mm = 1.0 } }
$res = Start-Run (ConvertTo-SimPlanObject (New-Plan2))
Check ($res.ok -and @($res.status.warnings | Where-Object { [string]$_.code -ceq 'air_hover_low' }).Count -eq 0) "(8) a hover of exactly the floor (1.0 mm) is not"
Reset-SimWorld
$res = Start-Run (ConvertTo-SimPlanObject (New-Plan2))
Check ($res.ok -and @($res.status.warnings | Where-Object { [string]$_.code -ceq 'air_hover_low' }).Count -eq 0) "(8) and the default hover (5 mm) is not"

# The state file cannot be written after the plan was.
Reset-SimWorld
$null = Start-SimRun (New-Plan2)
$null = Wait-SimRunEnd 3000
$uidA = [string]$script:run.uid
$shaA = [string](Read-SimRunState).plan_sha256
$stateA = [System.IO.File]::ReadAllText($script:runStateFile)
Check ([string]$script:run.state -ceq 'completed') "(8) fixture: a run A completed and left its checkpoint"
$goodStateFile = $script:runStateFile
$script:runStateFile = Join-Path (Join-Path $simDir "no-such-folder") "run-state.json"
$planB = New-Plan2
$planB.run_uid = 'd5e6f7a8-1b2c-4d3e-9f4a-b2c3d4e5f6a7'
$mark = [MachineSim]::Mark()
$res = Start-Run (ConvertTo-SimPlanObject $planB)
Check (-not $res.ok -and [string]$res.code -ceq 'run_files_unavailable' -and (Get-SinceMark $mark) -eq 0 -and [string]$script:run.uid -ceq $uidA -and -not (Test-RunActive)) "(8) a run whose state file cannot be written is refused (run_files_unavailable): nothing sent, no busy flag, the previous run is still the one in memory"
$planFile = $null
try { $planFile = [System.IO.File]::ReadAllText($script:runPlanFile) | ConvertFrom-Json } catch { $planFile = $null }
Check ($null -ne $planFile -and [string]$planFile.run_uid -ceq 'd5e6f7a8-1b2c-4d3e-9f4a-b2c3d4e5f6a7') "(8) the plan was written first, so run-plan.json now holds B's plan (the other order could leave a checkpoint for a run that never started)"
Check (([System.IO.File]::ReadAllText($goodStateFile) -ceq $stateA) -and ([string]$planFile.run_uid -cne $uidA)) "(8) and it does not pair with the checkpoint beside it: the checkpoint is still A's and the plan carries another uid"
$script:runStateFile = $goodStateFile

Remove-Item -LiteralPath $simDir -Recurse -Force -ErrorAction SilentlyContinue
"checks: $total"
"failures: $fails"
if ($fails -gt 0) { exit 1 }
