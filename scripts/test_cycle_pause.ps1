# Offline test of the cycle executor's PAUSE and RESUME (production-cycle plan step 18, 2026-10-22), on the machine simulator.
#
# scripts/test_cycle_sim.ps1 runs the executor against scripts/sim/machine_sim.ps1 (the three controllers and the world, watched in their
# PHYSICAL state by monitors), and scripts/test_cycle_sweeps.ps1 sweeps STOP across one small run. This file sweeps PAUSE across the same
# run - one board, two parts, the first without an R turn and the second with one, 32 ops - and checks the resume:
#
#   (1)  a dry run, with no pause: the ops, the commands sent, where the gantry ends (the reference for everything below);
#   (2)  a pause requested after each op k = 0 .. 31 (k = 0: before the first tick). It is honoured at the NEXT boundary that is not the
#        run's last (a pause has nothing to wait for after the last placement), and a request made after the last such boundary lets the
#        run complete. At the pause: the run is 'paused' with one run.paused (reason operator); the arm, the drives (WDOG) and the datum
#        are kept; every nozzle is up (physically, 20 ticks later), the gantry idle; nothing at all is sent over 20 ticks;
#   (3)  the resume: Resume-Run is accepted and the run finishes. The commands sent by the whole run are IDENTICAL, text for text, to the
#        dry run's (no move, Z or R command is repeated, none is lost), the gantry ends where the dry run's did, there are exactly two
#        cycle.place events for two distinct placements, one run.paused, one run.resumed, one run.end of completed, the net R of every
#        nozzle is zero, and no monitor fired;
#   (4)  pause_each: one board of five parts in batches of two, pausing after every placement but the last: four pauses and four
#        resumes, the commands identical to the same plan without pause_each, ms_per_part not counting the time spent paused;
#   (5)  a pause that waits for the boundary is withdrawn by Resume-Run (nothing sent) and the run goes on without pausing.
#
# The faults swept across a run are in scripts/test_cycle_faultk.ps1 (a file of its own so that each stays inside the runner's time limit).
#
# WARNING This is the AUTHOR'S MODEL of the machine, built from the same reading of the documents as the server. A green run says the
# executor does what it is written to do against that model; it measures nothing about the real machine. The standing residuals are
# unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; no
# controller or drive enforces a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is undetected on the
# machine; the vendor boards acknowledge nothing, so a Z height, an R angle and a vacuum are beliefs; and the effect of 106r on a Z lift is
# unproven. A paused run holds the machine with the drives enabled and the datum kept: only the E-stop (a person) cuts motor power. Not
# verified here: Windows PowerShell 5.1, and anything on the machine. The first real run happens only with hamed present and a hand on
# the E-stop.
#
#   pwsh -NoProfile -File scripts/test_cycle_pause.ps1            (-Stride 3 samples every third point, for a quick look)
param([string]$Root = (Join-Path $PSScriptRoot ".."), [int]$Stride = 1)
$ErrorActionPreference = 'Stop'
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
[System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
if ($Stride -lt 1) { $Stride = 1 }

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
$HeadIp = "192.0.2.2"; $GantryIp = "192.0.2.1"; $ZmcIp = "127.0.0.1"; $controllerConnected = $true
. ([scriptblock]::Create((Get-ServerFunctionText $srv)))
$simDir = Join-Path ([System.IO.Path]::GetTempPath()) ("cyclesim-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $simDir | Out-Null
. (Join-Path $PSScriptRoot 'sim/machine_sim.ps1')

# =====================================================================================================================
# (1) The dry run
# =====================================================================================================================
$planArgs = @(1, 2, 4, $false, 'air', 'off')
$script:dryOps = New-Object System.Collections.ArrayList
Reset-SimWorld
$dryMark = [MachineSim]::Mark()
$null = Start-SimRun (New-SimPlan @planArgs)
$script:runOpHook = { param($r, $op) [void]$script:dryOps.Add(@{ seq = [int]$r.op_seq; k = [string]$op.k; label = [string]$op.label; ref = [string]$op.ref; n = [int]$op.n; last = [bool]$op.last }) }
$ticks = 0
while ($ticks -lt 3000 -and (Test-RunStateActive ([string]$script:run.state))) { Invoke-SimTick; $ticks++ }
Invoke-SimTicks 3
$script:runOpHook = $null
$dryTexts = @([MachineSim]::Texts("", $dryMark, -1))
$dryDpos0 = [MachineSim]::Dpos(0); $dryDpos1 = [MachineSim]::Dpos(1)
$opCount = $script:dryOps.Count
Check ([string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 2 -and $opCount -eq 32) "(1) the dry run completes 2 of 2 in 32 ops ($opCount ops, $ticks ticks, $($dryTexts.Count) commands)"
Check ((Get-SimViolations).Count -eq 0 -and $script:simFaults.Count -eq 0 -and $dryTexts.Count -gt 20) "(1) the dry run is clean: no monitor fired, no tick fault"
# The boundaries a pause can be honoured at (not the last one) and the placements recorded before each.
$pauseAt = @()
for ($i = 0; $i -lt $opCount; $i++) { if ($script:dryOps[$i].k -ceq 'boundary' -and -not $script:dryOps[$i].last) { $pauseAt += ($i + 1) } }
Check ($pauseAt.Count -eq 3) "(1) the run has three boundaries a pause can be honoured at (after the first pick, after the first place, after the second pick)"
function Get-RecordsBefore([int]$seq) {
    $c = 0
    for ($i = 0; $i -lt $seq - 1; $i++) { if ($script:dryOps[$i].k -ceq 'record') { $c++ } }
    return $c
}
function Get-OpText([int]$k) {
    if ($k -le 0) { return "before the first op" }
    $o = $script:dryOps[$k - 1]
    return ("after op " + $k + " (" + $o.k + " " + $o.label + " of " + $o.ref + ")")
}
# The first position in a list of texts where two lists differ, as a sentence ("" when they are the same).
function Get-FirstDifference($a, $b) {
    $m = [Math]::Min($a.Count, $b.Count)
    for ($i = 0; $i -lt $m; $i++) { if ([string]$a[$i] -cne [string]$b[$i]) { return ("command " + $i + " is '" + $a[$i] + "', the dry run's is '" + $b[$i] + "'") } }
    if ($a.Count -ne $b.Count) { return ("the run sent " + $a.Count + " commands, the dry run " + $b.Count) }
    return ""
}

# What a finished (resumed) run must look like, as a list of problems: the same commands as the reference, the same place, two distinct
# placements recorded once each, one pause and one resume as expected, one end, no net R, no monitor.
function Get-ResumedRunProblems([int]$mark, $refTexts, [long]$ref0, [long]$ref1, [int]$pauses, [int]$parts) {
    $p = New-Object System.Collections.ArrayList
    if ([string]$script:run.state -cne 'completed') { [void]$p.Add("the run is '" + [string]$script:run.state + "' (" + [string]$script:run.why.code + ")") }
    if ([int]$script:run.done -ne $parts) { [void]$p.Add("done is " + [int]$script:run.done + ", not " + $parts) }
    $texts = @([MachineSim]::Texts("", $mark, -1))
    $diff = Get-FirstDifference $texts $refTexts
    if ($diff -ne "") { [void]$p.Add("the commands differ from the run with no pause: " + $diff) }
    if ([MachineSim]::Dpos(0) -ne $ref0 -or [MachineSim]::Dpos(1) -ne $ref1) { [void]$p.Add("the gantry ended at (" + [MachineSim]::Dpos(0) + ", " + [MachineSim]::Dpos(1) + "), the run with no pause at (" + $ref0 + ", " + $ref1 + ")") }
    $places = @(Get-SimJournal 'cycle.place')
    $idxs = @($places | ForEach-Object { [int]$_.data.idx } | Sort-Object -Unique)
    if ($places.Count -ne $parts -or $idxs.Count -ne $parts) { [void]$p.Add("cycle.place was written " + $places.Count + " times for " + $idxs.Count + " distinct placements, not " + $parts) }
    if (@(Get-SimJournal 'run.paused').Count -ne $pauses) { [void]$p.Add("run.paused was written " + @(Get-SimJournal 'run.paused').Count + " times, not " + $pauses) }
    if (@(Get-SimJournal 'run.resumed').Count -ne $pauses) { [void]$p.Add("run.resumed was written " + @(Get-SimJournal 'run.resumed').Count + " times, not " + $pauses) }
    $ends = @(Get-SimJournal 'run.end')
    if ($ends.Count -ne 1 -or [string]$ends[0].data.end_state -cne 'completed') { [void]$p.Add("run.end was written " + $ends.Count + " times") }
    if ((Get-SimNetR) -ne 0) { [void]$p.Add("the net R is " + (Get-SimNetR) + " steps, not 0") }
    foreach ($v in (Get-SimViolations)) { [void]$p.Add("monitor: " + $v) }
    if ($script:simFaults.Count -gt 0) { [void]$p.Add("a tick faulted: " + ($script:simFaults -join " | ")) }
    $file = Read-SimRunState
    if ($null -eq $file -or [string]$file.state -cne 'completed' -or [int]$file.done -ne $parts) { [void]$p.Add("run-state.json does not say completed " + $parts + " of " + $parts) }
    return @($p.ToArray())
}

# =====================================================================================================================
# (2) + (3) A pause requested after each op, and the resume
# =====================================================================================================================
$pausedCount = 0; $unpausedCount = 0
for ($k = 0; $k -lt $opCount; $k += $Stride) {
    Reset-SimWorld
    $mark = [MachineSim]::Mark()
    $null = Start-SimRun (New-SimPlan @planArgs)
    $datum0 = [string]$script:machineState.datum_id
    $script:pauseK = $k
    $script:pauseFired = $false
    if ($k -eq 0) { $script:pauseFired = $true; [void](Request-Pause 'operator') }
    else { $script:runOpHook = { param($r, $op) if (-not $script:pauseFired -and [int]$r.op_seq -eq $script:pauseK) { $script:pauseFired = $true; [void](Request-Pause 'operator') } } }
    # The first boundary a pause can be honoured at after the request, if there is one.
    $b = 0
    foreach ($c in $pauseAt) { if ($c -gt $k) { $b = $c; break } }
    $problems = New-Object System.Collections.ArrayList
    $reached = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' -or -not (Test-RunStateActive ([string]$script:run.state)) } 800
    $script:runOpHook = $null
    if (-not $script:pauseFired) { [void]$problems.Add("the pause was never requested") }
    $pauses = 0
    if ($b -gt 0) {
        $pausedCount++
        $pauses = 1
        $wantDone = Get-RecordsBefore $b
        if (-not $reached -or [string]$script:run.state -cne 'paused') { [void]$problems.Add("the run is '" + [string]$script:run.state + "', not 'paused', at the boundary after op " + $b) }
        else {
            if ([int]$script:run.op_seq -ne $b) { [void]$problems.Add("paused after op " + [int]$script:run.op_seq + ", not at the boundary after op " + $b) }
            if ([int]$script:run.done -ne $wantDone) { [void]$problems.Add("paused with done = " + [int]$script:run.done + ", not " + $wantDone) }
            $pj = @(Get-SimJournal 'run.paused')
            if ($pj.Count -ne 1 -or [string]$pj[0].data.reason -cne 'operator') { [void]$problems.Add("run.paused was written " + $pj.Count + " times") }
            $mk = [MachineSim]::Mark()
            Invoke-SimTicks 20
            if ((Get-SinceMark $mk) -ne 0) { [void]$problems.Add("20 ticks while paused sent " + (Get-SinceMark $mk) + " commands") }
            if (-not [bool]$machineState.armed -or -not [bool]$machineState.gantry_enabled -or -not [bool]$machineState.datum_set -or -not [MachineSim]::Wdog) { [void]$problems.Add("the arm, the drives or the datum were not kept") }
            if ([string]$machineState.datum_id -cne $datum0) { [void]$problems.Add("the datum changed") }
            if (-not (Test-RunActive)) { [void]$problems.Add("a paused run does not hold the machine") }
            if ([int][MachineSim]::NozzlesBelow(0.5) -ne 0) { [void]$problems.Add(([int][MachineSim]::NozzlesBelow(0.5)).ToString() + " nozzles are physically down") }
            if ([MachineSim]::GantryMoving()) { [void]$problems.Add("the gantry is moving") }
            $down = 0
            for ($n = 1; $n -le 12; $n++) { if ([int]$machineState.z_heights["z_$n"] -ne 0) { $down++ } }
            if ($down -gt 0) { [void]$problems.Add("$down nozzles are believed down") }
            $rs = Resume-Run
            if (-not $rs.ok) { [void]$problems.Add("Resume-Run refused: " + [string]$rs.code) }
            $null = Wait-SimRunEnd 1500
        }
    } else {
        $unpausedCount++
        # No boundary is left to pause at: the run goes on to its end.
        $null = Wait-SimRunEnd 1500
    }
    foreach ($q in (Get-ResumedRunProblems $mark $dryTexts $dryDpos0 $dryDpos1 $pauses 2)) { [void]$problems.Add($q) }
    $what = "(2) a pause requested " + (Get-OpText $k) + ": "
    if ($b -gt 0) { $what += "honoured at the boundary after op " + $b + ", the arm and datum kept, nozzles up, nothing sent over 20 ticks; (3) the resume sends the same commands as the run with no pause, once each" }
    else { $what += "no boundary is left, so the run completes with the same commands" }
    Check-Clean @($problems.ToArray()) $what
}
"note: " + $pausedCount + " of the pause requests were honoured at a boundary and resumed; " + $unpausedCount + " came after the last boundary a pause can be honoured at"
$wantPaused = 0
for ($k = 0; $k -lt $opCount; $k += $Stride) { if ($k -lt $pauseAt[$pauseAt.Count - 1]) { $wantPaused++ } }
Check ($pausedCount -eq $wantPaused -and $pausedCount + $unpausedCount -eq [int][Math]::Ceiling($opCount / [double]$Stride) -and $unpausedCount -ge 1) "(2) the sweep covered the whole run: $pausedCount requests before the last boundary a pause can be honoured at (all honoured), $unpausedCount after it (the run completed)"

# =====================================================================================================================
# (4) pause_each
# =====================================================================================================================
$eachArgs = @(1, 5, 2, $true, 'air', 'off')
$plainArgs = @(1, 5, 2, $false, 'air', 'off')
Reset-SimWorld
$mark5 = [MachineSim]::Mark()
$null = Start-SimRun (New-SimPlan @plainArgs)
$null = Wait-SimRunEnd 3000
$plainTexts = @([MachineSim]::Texts("", $mark5, -1))
$plain0 = [MachineSim]::Dpos(0); $plain1 = [MachineSim]::Dpos(1)
Check ([string]$script:run.state -ceq 'completed' -and [int]$script:run.done -eq 5) "(4) the reference run of one board of five parts in batches of two completes ($($plainTexts.Count) commands)"
Check (@(Get-SimJournal 'run.paused').Count -eq 0) "(4) without pause_each it never pauses"

Reset-SimWorld
$mark5 = [MachineSim]::Mark()
$null = Start-SimRun (New-SimPlan @eachArgs)
$problems = New-Object System.Collections.ArrayList
$paused = 0
$longPause = 60000.0
for ($i = 0; $i -lt 8; $i++) {
    $reached = Invoke-SimUntil { [string]$script:run.state -ceq 'paused' -or -not (Test-RunStateActive ([string]$script:run.state)) } 1500
    if ([string]$script:run.state -cne 'paused') { break }
    $paused++
    if ([int]$script:run.done -ne $paused) { [void]$problems.Add("pause " + $paused + " came with done = " + [int]$script:run.done) }
    $mk = [MachineSim]::Mark()
    Invoke-SimTicks 20
    if ((Get-SinceMark $mk) -ne 0) { [void]$problems.Add("pause " + $paused + ": 20 ticks sent " + (Get-SinceMark $mk) + " commands") }
    if ([int][MachineSim]::NozzlesBelow(0.5) -ne 0 -or [MachineSim]::GantryMoving()) { [void]$problems.Add("pause " + $paused + ": a nozzle is down or the gantry moves") }
    if ($paused -eq 2) {
        # A long pause: a minute of the model's time, with the supervision running (so the stream stays alive).
        for ($t = 0; $t -lt 1200; $t++) { Invoke-SimTick }
        if ([string]$script:run.state -cne 'paused') { [void]$problems.Add("the run left the pause by itself after a minute (" + [string]$script:run.state + ")") }
    }
    $rs = Resume-Run
    if (-not $rs.ok) { [void]$problems.Add("pause " + $paused + ": Resume-Run refused: " + [string]$rs.code); break }
}
$null = Wait-SimRunEnd 3000
Check ($paused -eq 4) "(4) pause_each pauses after every placement but the last: $paused pauses for 5 placements"
foreach ($q in (Get-ResumedRunProblems $mark5 $plainTexts $plain0 $plain1 4 5)) { [void]$problems.Add($q) }
Check-Clean @($problems.ToArray()) "(4) with four pauses and four resumes (one of a minute) the commands are those of the run without pause_each, once each, and the run is clean"
$st = Get-RunStatus
$span = [double]$script:run.ended_ms - [double]$script:run.started_ms
$active = $span - [double]$script:run.paused_total_ms
Check ([double]$script:run.paused_total_ms -ge $longPause -and $null -ne $st.ms_per_part -and [double]$st.ms_per_part -lt 10000.0 -and [Math]::Abs([double]$st.ms_per_part * 5.0 - $active) -lt 5.0) ("(4) ms_per_part (" + $st.ms_per_part + ") does not count the time spent paused (the run's clock ran " + [int]$span + " ms, " + [int]$script:run.paused_total_ms + " ms of it paused)")
$pj = @(Get-SimJournal 'run.paused')
Check ($pj.Count -eq 4 -and @($pj | Where-Object { [string]$_.data.reason -cne 'each' }).Count -eq 0) "(4) run.paused is journaled four times, with the reason 'each'"

# =====================================================================================================================
# (5) A pause that is still waiting for its boundary is withdrawn by Resume-Run
# =====================================================================================================================
Reset-SimWorld
$mark = [MachineSim]::Mark()
$null = Start-SimRun (New-SimPlan @planArgs)
Invoke-SimTicks 2
$null = Request-Pause 'operator'
Check ([string]$script:run.state -ceq 'pausing' -or [string]$script:run.state -ceq 'running') "(5) a pause request is accepted while the run is moving"
$wd = Resume-Run
Check ($wd.ok -and -not [bool]$script:run.pause_req) "(5) Resume-Run withdraws a pause that has not been honoured yet"
$null = Wait-SimRunEnd 1500
Check-Clean (Get-ResumedRunProblems $mark $dryTexts $dryDpos0 $dryDpos1 0 2) "(5) the run then completes with the commands of the run with no pause, and never paused"

Remove-Item -LiteralPath $simDir -Recurse -Force -ErrorAction SilentlyContinue
"checks: $total"
"failures: $fails"
if ($fails -gt 0) { exit 1 }
