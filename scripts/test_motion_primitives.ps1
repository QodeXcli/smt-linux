# Offline test of the gantry move primitive (production-cycle plan step 12): Start-GantryMoveTo, its
# ZMC return codes, and the arrival read-back Test-GantryArrived / Invoke-GantryArrivalCheck.
#
# It parses webui-server.ps1 and takes ALL its top-level functions, among them the REAL Zmc-Exec, the REAL
# Start-GantryMoveTo, Invoke-GantryMoveCommand, Cancel-GantryAxis, Get-GantryReadyProblem, Test-GantryArrived,
# Invoke-GantryArrivalCheck, Stop-GantryMoveLate, the REAL Invoke-Stop with Set-StopHalts, Send-StopBoardFrames,
# Disable-Drives and Lock-Gantry, the REAL configuration, and the REAL Set-GantryProfile and Set-AxisParams. Only these
# are replaced:
#   - the ZMC: a controller simulator (C#, ZmcHardware below) behind the real Zmc-Exec. It moves each axis on a
#     trapezoidal profile in simulated time, answers ?IDLE and ?DPOS, and can be made to refuse a MOVE with a
#     return code, to throw on one, to stall (a MOVE that starts nothing, with the axis reading idle), or to hang
#     (a MOVE that never ends, reading moving);
#   - the clock: Get-MonoMs and every Start-Sleep move a simulated clock, which the test advances;
#   - the two UDP links (Send-Head-Udp, Send-Gantry-Udp): recorders, in the same log as the ZMC's commands, so
#     the order of a stop's board frames against its ZMC commands can be read;
#   - the journal (Write-Journal): a recorder.
# Nothing here opens a socket or reaches an address; the controller is a simulator in this process.
#
#   pwsh -NoProfile -File scripts/test_motion_primitives.ps1
#
#   (1) The trapezoid prediction: a long move, a triangular one and a zero-length one, against the arithmetic.
#   (2) 200 random targets in the soft limits, from an odd starting point, each started by Start-GantryMoveTo and
#       read back by the tick's Invoke-GantryArrivalCheck, land EXACTLY on the target (both counters, read through
#       the real ?DPOS), with no stop and no journal entry; each target's pulses are round(x_sign * x * 500) and
#       round(y * 500).
#   (3) A MOVE the ZMC answers with a non-zero code is refused as 'ZMC refused MOVE (rc N)', CANCELs both axes,
#       records no target, and leaves the machine's 'last' unchanged; the same on Y, with X already started.
#   (4) A MOVE whose call throws, or that gets no return code, is refused as 'ZMC not answering' with the same CANCELs.
#   (5) An axis that reads idle at the target-less position after its predicted time is an error ('ended off target'),
#       journaled once as gantry.move_error; the move is no longer awaited and no stop is taken. Before the predicted
#       time the same reading is 'moving' (an axis can read idle before its move has begun).
#   (6) A move that never arrives is stopped at its deadline (1000 ms + 2 x the prediction): the stop's reason is
#       'Gantry move did not arrive within ...', its journal row has cause move_timeout, the board frames (106r, 101n,
#       102n, 106r) leave before the ZMC's first RAPIDSTOP(2) and WDOG=0 (the boards-first order), and the gantry
#       target is forgotten.
#   (7) NaN and Infinity are refused by name, before any MOVE; a point outside the soft limits, and a move that the
#       nozzle travel check refuses, are refused before any MOVE and never clamped.
#   (8) A STOP pending (the second door's requested > handled) refuses with code stop_pending, and a machine halted by a
#       STOP refuses with code stop_halted; both before any ZMC call. A disarmed machine is still refused as DISARMED.
#   (9) Test-GantryArrived emits exactly one value to the pipeline, both while a move is awaited and when none is.
#  (10) A STOP accepted while the profile is written (the ZMC's BASE(0) or BASE(1)) is refused before the MOVE that would
#       follow it; a STOP after the X MOVE was sent cancels that MOVE on both axes.
#  (11) Invoke-Stop forgets an awaited move: a later tick, long after the deadline, judges nothing.
#  (12) A ?DPOS that is not a whole number (text, or an empty answer) is refused by name, and no MOVE is sent.
#  (13) A ?DPOS written with a zero fraction ("1001.0") is read as 1001.
#  (14) An unreadable ?IDLE waits before the deadline ('ZMC not answering') and stops at it (cause move_timeout).
#  (12, again) A ?DPOS with a fraction ("1001.5") is refused by name, not rounded.
#  (15) The server's own Invoke-MachineTick reads an awaited move back: it leaves it alone before the deadline and stops it at it.
#  (16) Zmc-Exec keeps its last call (zmcLast): the command, the return code, and null when the call threw or the controller is not connected.
#  (17) The deadline is exact: a move that never arrives is not stopped 5 ms early, and is stopped at the deadline.
#  (19) Invoke-Stop forgets an awaited move before its first stage, so a stage that throws leaves no move for a later tick to judge.
#  (10, again) A STOP accepted during the Y profile's first write is served before any MOVE: no MOVE and no CANCEL.
#  (20) A BASE(0) the ZMC refuses (rc 3) is refused by name: no parameter and no MOVE is written after it, no target.
#  (21) A BASE write whose call throws is refused the same way ('ZMC not answering').
#  (22) A FASTDEC or DECEL the ZMC refuses is refused by name, before any MOVE, on Y and on X.
#  (23) A BASE(1) refused between the two MOVEs cancels the X MOVE on both axes, sends no Y MOVE, and records no target.
#  (24) The soft limits: one past each limit is refused by name (no clamp, no MOVE); each limit is accepted and lands exactly.
#  (25) The arrival prediction with unequal ramps (acceleration 100, deceleration 50): a triangle and a trapezoid.
#  (26) A second move is refused while the first is awaited, even when the axes read idle; no MOVE is sent.
#  (27) An off-target arrival refuses the next move (no MOVE) and sets the last line; nothing is stopped; Set-Datum lifts it.
#  (28) The place a COMMANDED move ends is remembered (P1 fix round): by an accepted move, not by a refused one; it is what the counter then reads; every datum and the /api/jog route clear it.
#
# WARNING None of this is a safety function, and a green run proves only that the server's code does what it intends
# against a simulator. The simulator is the author's model of the controller: the rc semantics of MOVE on the real
# ZMC304 are NOT verified by this test (docs/SAFETY-RESIDUALS.md, 2026-10-21). Arrival here is the simulator's counters,
# not a measured carriage. The standing residuals are unchanged: the E-stop is single-channel and needs a person, and
# it is the only stop known to reach all three controllers; there is no external device monitoring (EDM) and no guard
# interlock; no controller or drive enforces a travel limit (the soft limits live only in the server); racking (Y1
# against Y2) is undetected; the vendor boards acknowledge nothing, so a Z height is a belief; and no software stop is
# proven to reach the head board's Z lifts (the effect of 106r is unproven).
param([string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"))
$ErrorActionPreference = 'Stop'
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $Server).Path, [ref]$tokens, [ref]$errs)
$top = $ast.EndBlock.Statements
$AssignAst = [System.Management.Automation.Language.AssignmentStatementAst]
$FuncAst = [System.Management.Automation.Language.FunctionDefinitionAst]

$defs = ($top | Where-Object { $_ -is $FuncAst } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$stateNames = 'cal', 'gantryCfg', 'homingCfg', 'headCfg', 'motionCfg', 'motionLevels', 'motionLimits', 'axisAlarmMask', 'nozzleLetters', 'stopOrder'
$stateAsts = @($top | Where-Object { $_ -is $AssignAst -and $stateNames -contains $_.Left.VariablePath.UserPath })
$state = ($stateAsts | ForEach-Object { $_.Extent.Text }) -join "`n`n"

$fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}
$wantFns = 'Start-GantryMoveTo', 'Test-GantryArrived', 'Invoke-GantryArrivalCheck', 'Invoke-GantryMoveCommand', 'Cancel-GantryAxis', 'Get-GantryReadyProblem', 'Get-TrapezoidMs', 'Invoke-Stop', 'Zmc-Exec', 'Set-GantryProfile', 'Set-AxisParams', 'Read-ZmcInteger', 'Get-StopRefusal', 'Test-StopFlag', 'Get-ArmedRefusal', 'Set-GantryProfileChecked', 'Set-GantryBaseChecked', 'Note-ZmcWrite', 'Get-GantryOffTargetRefusal', 'Set-Datum', 'New-DatumIdentity', 'Get-HomeFrameSignature', 'Get-GantryPositionMm'
$haveFns = @($top | Where-Object { $_ -is $FuncAst -and $wantFns -contains $_.Name } | ForEach-Object { $_.Name })
Check ($errs.Count -eq 0 -and @($wantFns | Where-Object { $haveFns -notcontains $_ }).Count -eq 0 -and $state -match '\$cal\s*=' -and $stateAsts.Count -eq $stateNames.Count) "found the server's motion functions and its configuration (missing: $(@($wantFns | Where-Object { $haveFns -notcontains $_ }) -join ', '))"
if ($fails -gt 0) { exit 1 }

# ------------------------------- the controller simulator -------------------------------
# The real Zmc-Exec calls [ZmcHardware]::ZMC_Execute with its handle, the command, the timeout, a StringBuilder and its
# length, and reads the return code. Times are in ms of simulated clock; positions and speeds in counts and counts/s.
$simSource = @'
using System;
using System.Collections.Generic;
using System.Globalization;
using System.Text;

public static class ZmcHardware {
    public static double Now = 0.0;
    public static double[] Pos = new double[3];
    public static double[] Speed = new double[3];
    public static double[] Accel = new double[3];
    public static double[] Decel = new double[3];
    private static bool[] active = new bool[3];
    private static double[] start = new double[3];
    private static double[] span = new double[3];
    private static double[] sgn = new double[3];
    private static double[] t0 = new double[3];
    public static int Base = 0;
    public static bool Stall = false;
    public static bool Hang = false;
    public static int RcCount = 0;
    public static int RcValue = 3;
    public static int RcOnAxis = -1;
    public static string ThrowOn = "";
    // Any command that starts with RefusePrefix is answered with RefuseRc and does nothing (a BASE or a parameter write).
    public static string RefusePrefix = "";
    public static int RefuseRc = 4;
    public static int LastRc = 0;
    public static List<string> Log = new List<string>();
    // Run before each command is answered (a test uses it to raise a STOP inside a call). Null by default.
    public static Action<string> OnCmd = null;
    // When set for an axis, ?DPOS(axis) and ?IDLE(axis) answer this text instead of the simulated counter.
    public static string[] DposText = new string[3];
    public static string[] IdleText = new string[3];

    public static void Reset() {
        Now = 0.0; Base = 0; Stall = false; Hang = false; RcCount = 0; RcValue = 3; RcOnAxis = -1; ThrowOn = ""; LastRc = 0;
        RefusePrefix = ""; RefuseRc = 4;
        OnCmd = null;
        for (int i = 0; i < 3; i++) { Pos[i] = 0; Speed[i] = 1e6; Accel[i] = 1e7; Decel[i] = 1e7; active[i] = false; DposText[i] = null; IdleText[i] = null; }
        Log.Clear();
    }

    // The displacement after tau seconds of a trapezoidal (or triangular) move of span s, and its total duration.
    private static double Profile(double s, double v, double a, double d, double tau, out double total) {
        if (s <= 0) { total = 0; return 0; }
        double dA = v * v / (2 * a), dD = v * v / (2 * d);
        if (dA + dD <= s) {
            double ta = v / a, td = v / d, tc = (s - dA - dD) / v;
            total = ta + tc + td;
            if (tau <= 0) return 0;
            if (tau >= total) return s;
            if (tau < ta) return 0.5 * a * tau * tau;
            if (tau < ta + tc) return dA + v * (tau - ta);
            double r = total - tau;
            return s - 0.5 * d * r * r;
        } else {
            double vp = Math.Sqrt(2 * s / (1.0 / a + 1.0 / d));
            double ta = vp / a, td = vp / d;
            total = ta + td;
            if (tau <= 0) return 0;
            if (tau >= total) return s;
            if (tau < ta) return 0.5 * a * tau * tau;
            double r = total - tau;
            return s - 0.5 * d * r * r;
        }
    }

    private static bool Finished(int ax, out double total) {
        double tau = (Now - t0[ax]) / 1000.0;
        Profile(span[ax], Speed[ax], Accel[ax], Decel[ax], tau, out total);
        return !Hang && tau >= total;
    }

    // The axis's position now. An axis that has finished is recorded at its target and stops being active.
    private static double Cur(int ax) {
        if (!active[ax]) return Pos[ax];
        double total;
        if (Finished(ax, out total)) { Pos[ax] = start[ax] + sgn[ax] * span[ax]; active[ax] = false; return Pos[ax]; }
        if (Hang) return start[ax];
        double tau = (Now - t0[ax]) / 1000.0;
        return start[ax] + sgn[ax] * Profile(span[ax], Speed[ax], Accel[ax], Decel[ax], tau, out total);
    }

    private static int Inside(string cmd, int from) {
        int close = cmd.IndexOf(')', from);
        return int.Parse(cmd.Substring(from, close - from), CultureInfo.InvariantCulture);
    }

    private static string Handle(string cmd) {
        if (cmd.StartsWith("?IDLE(")) { int ax = Inside(cmd, 6); Cur(ax); if (IdleText[ax] != null) return IdleText[ax]; return active[ax] ? "0" : "-1"; }
        if (cmd.StartsWith("?DPOS(") || cmd.StartsWith("?MPOS(")) { int ax = Inside(cmd, 6); if (DposText[ax] != null) return DposText[ax]; return ((long)Math.Round(Cur(ax))).ToString(CultureInfo.InvariantCulture); }
        if (cmd.StartsWith("?LINK_AXIS(")) return "1";
        if (cmd.StartsWith("BASE(")) { Base = Inside(cmd, 5); return ""; }
        if (cmd.StartsWith("CANCEL(")) { int ax = Inside(cmd, 7); if (active[ax]) { Pos[ax] = Cur(ax); active[ax] = false; } return ""; }
        if (cmd == "RAPIDSTOP(2)") { for (int ax = 0; ax < 3; ax++) { if (active[ax]) { Pos[ax] = Cur(ax); active[ax] = false; } } return ""; }
        if (cmd.StartsWith("MOVE(")) {
            long n = long.Parse(cmd.Substring(5, cmd.IndexOf(')') - 5), CultureInfo.InvariantCulture);
            if (RcCount > 0 && (RcOnAxis < 0 || RcOnAxis == Base)) { RcCount--; LastRc = RcValue; return ""; }
            if (Stall || n == 0) return "";
            int ax = Base;
            double p = Cur(ax);
            active[ax] = true; start[ax] = p; span[ax] = Math.Abs((double)n); sgn[ax] = n > 0 ? 1 : -1; t0[ax] = Now;
            return "";
        }
        if (cmd.StartsWith("SPEED=")) { Speed[Base] = double.Parse(cmd.Substring(6), CultureInfo.InvariantCulture); return ""; }
        if (cmd.StartsWith("ACCEL=")) { Accel[Base] = double.Parse(cmd.Substring(6), CultureInfo.InvariantCulture); return ""; }
        if (cmd.StartsWith("DECEL=")) { Decel[Base] = double.Parse(cmd.Substring(6), CultureInfo.InvariantCulture); return ""; }
        if (cmd.StartsWith("DPOS=") || cmd.StartsWith("MPOS=")) { if (!active[Base]) Pos[Base] = double.Parse(cmd.Substring(5), CultureInfo.InvariantCulture); return ""; }
        return "0";
    }

    public static int ZMC_Execute(IntPtr handle, string cmd, int timeout, StringBuilder sb, int len) {
        Log.Add(cmd);
        if (OnCmd != null) OnCmd(cmd);
        if (ThrowOn.Length > 0 && cmd.StartsWith(ThrowOn)) throw new InvalidOperationException("sim: the link is down");
        // A refused command takes no effect: the controller answers its return code and nothing else.
        if (RefusePrefix.Length > 0 && cmd.StartsWith(RefusePrefix)) { LastRc = RefuseRc; sb.Clear(); return RefuseRc; }
        LastRc = 0;
        string answer = Handle(cmd);
        sb.Clear();
        sb.Append(answer);
        return LastRc;
    }
}
'@
Add-Type -TypeDefinition $simSource -Language CSharp

# ------------------------------- the server's functions, with the stand-ins -------------------------------
$script:simNow = 0.0
$script:journal = New-Object System.Collections.ArrayList
$GantryIp = "192.0.2.1"; $HeadIp = "192.0.2.2"; $ZmcIp = "127.0.0.1"; $Port = 8080
$controllerConnected = $true; $zmcHandle = [IntPtr]1
$machineState = @{}
$feederSync = [hashtable]::Synchronized(@{})
$feederSync.queue = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
$feederSync.halt = $false
$feederSync.restAt = [hashtable]::Synchronized(@{})
$feederSync.sendErrors = [hashtable]::Synchronized(@{})
$feederSync.gantryPort = 1000
$feederSync.gantryIp = $GantryIp
$stopSync = [hashtable]::Synchronized(@{ lock = New-Object System.Object; requested = [long]0; handled = [long]0; halt = $false })
$script:blowOpen = [hashtable]::Synchronized(@{})
$script:stopOrder = 'boards_first'
. ([scriptblock]::Create($defs))
. ([scriptblock]::Create($state))
# Replaced after the server's definitions, so that these are the ones the functions call.
function Get-MonoMs { return [double]$script:simNow }
function Start-Sleep { param([int]$Milliseconds = 0, [int]$Seconds = 0) ; Advance-Sim ([double]$Milliseconds + 1000.0 * [double]$Seconds) }
function Advance-Sim([double]$ms) { $script:simNow += $ms; [ZmcHardware]::Now = $script:simNow }
function Write-Journal([string]$kind, [string]$msg = "", $data = $null, [string]$subj = "") { [void]$script:journal.Add([pscustomobject]@{ kind = $kind; msg = $msg; data = $data }) }
function Add-JournalCount([string]$item, [string]$metric, [double]$n = 1) { }
function Send-Head-Udp([string]$cmd) { [ZmcHardware]::Log.Add("BOARD:head " + $cmd); return $true }
function Send-Gantry-Udp([string]$cmd) { [ZmcHardware]::Log.Add("BOARD:gantry " + $cmd); return $true }
function Get-HeadBoardProblem { return "" }
function Get-BoardPortProblem([string]$ip) { return "" }
function Test-SwitchHomeAvailable { return $false }
function Get-ZLogStamp { return $null }
function Add-ZLogCommand { }
function Write-TickFault($err, [string]$where) { }

function New-TestMachine {
    $z = @{}
    for ($n = 1; $n -le 12; $n++) { $z["z_$n"] = 0 }
    return @{ armed = $true; armed_by = "test"; gantry_enabled = $true; datum_set = $true; datum_source = "switch_home"; z_heights = $z; z_homed = $true; z_unhomed = @(); head_needs_reset = $false; last = ""; x = 0.0; y = 0.0; valves = @{}; rotations = @{}; r_steps = @{}; lights = @{ upper = $false; lower = $false } }
}
function Reset-Sim([double[]]$start) {
    [ZmcHardware]::Reset()
    $script:simNow = 0.0
    [ZmcHardware]::Pos[0] = $start[0]; [ZmcHardware]::Pos[1] = $start[1]
    $script:journal.Clear()
    $script:gantryTarget = $null
    $script:gantryLastOutcome = $null
    $script:gantryOffTarget = $null
    $script:gantryLastGoto = $null
    $script:axisWriteRefusal = $null
    $script:blowOpen.Clear()
    $feederSync.halt = $false
    $stopSync.halt = $false
    $stopSync.requested = [long]0; $stopSync.handled = [long]0
    $script:machineState = New-TestMachine
    $script:stopSyncHalt = $false
}
function Run-UntilSettled([int]$maxTicks, [int]$tickMs) {
    $ticks = 0
    while ($null -ne $script:gantryTarget -and $ticks -lt $maxTicks) { Advance-Sim $tickMs; Invoke-GantryArrivalCheck; $ticks++ }
    return $ticks
}
function Count-Journal([string]$kind) { return @($script:journal | Where-Object { $_.kind -eq $kind }).Count }

# ------------------------------- (1) the trapezoid prediction -------------------------------
$t1 = [Math]::Abs((Get-TrapezoidMs 100.0 50.0 100.0 100.0) - 2500.0) -lt 0.01
$t2 = [Math]::Abs((Get-TrapezoidMs 1.0 50.0 100.0 100.0) - 200.0) -lt 0.01
$t3 = (Get-TrapezoidMs 0.0 50.0 100.0 100.0) -eq 0.0
Check ($t1 -and $t2 -and $t3) "(1) the prediction: 100 mm at 50 mm/s with 100 mm/s^2 ramps is 2500 ms; 1 mm is a triangle of 200 ms; a zero move is 0 ms"

# ------------------------------- (2) 200 random targets land exactly -------------------------------
Reset-Sim @([double](-12347), [double]9871)
$script:machineState = New-TestMachine
$rng = New-Object System.Random 20261021
$landed = 0; $badTargets = @(); $refusedStarts = @(); $totalTicks = 0
for ($i = 0; $i -lt 200; $i++) {
    $x = 20.0 + $rng.NextDouble() * 640.0
    $y = 20.0 + $rng.NextDouble() * 480.0
    $expX = [long][Math]::Round(-1 * $x * 500.0)
    $expY = [long][Math]::Round($y * 500.0)
    $refusal = Start-GantryMoveTo $x $y 0
    if ($null -ne $refusal) { $refusedStarts += ("#$i " + $refusal.text); continue }
    $totalTicks += Run-UntilSettled 100000 25
    $gx = Read-ZmcInteger "?DPOS(0)"; $gy = Read-ZmcInteger "?DPOS(1)"
    if ($script:gantryLastOutcome -eq 'arrived' -and $gx -eq $expX -and $gy -eq $expY) { $landed++ } else { $badTargets += ("#$i x=" + $x + " y=" + $y + " want " + $expX + "," + $expY + " got " + $gx + "," + $gy + " outcome=" + $script:gantryLastOutcome) }
}
if ($badTargets.Count -gt 0) { $badTargets | Select-Object -First 5 | ForEach-Object { "  " + $_ } }
if ($refusedStarts.Count -gt 0) { $refusedStarts | Select-Object -First 5 | ForEach-Object { "  refused: " + $_ } }
Check ($landed -eq 200 -and $refusedStarts.Count -eq 0) "(2) 200 random targets from an odd start land exactly on target, both counters, read through ?DPOS ($landed of 200; the ticks spent: $totalTicks)"
Check ((Count-Journal "safe_state") -eq 0 -and (Count-Journal "gantry.move_error") -eq 0 -and $script:machineState.armed -eq $true) "(2) ... with no stop, no move error and the machine still armed"

# ------------------------------- (3) a non-zero return code on X, and on Y -------------------------------
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
[ZmcHardware]::RcCount = 1; [ZmcHardware]::RcValue = 3; [ZmcHardware]::RcOnAxis = 0
[ZmcHardware]::Log.Clear()
$before = $script:machineState.last
$r = Start-GantryMoveTo 300.0 300.0 0
$logX = @([ZmcHardware]::Log.ToArray())
Check ($null -ne $r -and $r.text -like "ZMC refused MOVE (rc 3) on axis 0*" -and $r.code -eq '' -and $null -eq $script:gantryTarget -and $script:machineState.last -eq $before -and ($logX -contains "CANCEL(1)") -and ($logX -contains "CANCEL(0)")) "(3) a MOVE on X the ZMC refuses with rc 3: refused as 'ZMC refused MOVE (rc 3)', CANCEL on both axes, no target recorded, the 'last' line unchanged"
[ZmcHardware]::Reset(); $script:simNow = 0.0; [ZmcHardware]::Pos[0] = 1001; [ZmcHardware]::Pos[1] = 2001
[ZmcHardware]::RcCount = 1; [ZmcHardware]::RcValue = 5; [ZmcHardware]::RcOnAxis = 1
$r = Start-GantryMoveTo 300.0 300.0 0
$logY = @([ZmcHardware]::Log.ToArray())
$xMoved = [ZmcHardware]::Pos[0] -ne 1001
Check ($null -ne $r -and $r.text -like "ZMC refused MOVE (rc 5) on axis 1*" -and $null -eq $script:gantryTarget -and ($logY -contains "CANCEL(0)") -and ($logY -contains "CANCEL(1)")) "(3) ... and a refusal on Y after X was started: the X axis is cancelled too, and nothing is recorded as moving (X moved $xMoved)"

# ------------------------------- (4) a call that throws, or gets no answer -------------------------------
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
[ZmcHardware]::ThrowOn = "MOVE"
[ZmcHardware]::Log.Clear()
$r = Start-GantryMoveTo 300.0 300.0 0
$logT = @([ZmcHardware]::Log.ToArray())
Check ($null -ne $r -and $r.text -like "ZMC not answering*" -and $null -eq $script:gantryTarget -and ($logT -contains "CANCEL(0)") -and ($logT -contains "CANCEL(1)")) "(4) a MOVE whose call throws: refused as 'ZMC not answering', the axes cancelled, nothing recorded as moving"
[ZmcHardware]::ThrowOn = ""
# No code at all: Zmc-Exec answers "" with no return code when the controller is not connected.
$controllerConnected = $false
$r = Start-GantryMoveTo 300.0 300.0 0
$controllerConnected = $true
Check ($null -ne $r -and $r.text -like "ZMC not connected*") "(4) with the controller not connected, the gantry gate refuses before any call, as Test-GantryReady did"

# ------------------------------- (5) idle off target after the predicted time -------------------------------
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
[ZmcHardware]::Stall = $true
$r = Start-GantryMoveTo 300.0 300.0 0
$predicted = $script:gantryTarget.predictedMs
Check ($null -eq $r -and $null -ne $script:gantryTarget -and $predicted -gt 0) "(5) a MOVE the controller accepts without moving is recorded, with a predicted time of $([int]$predicted) ms"
Advance-Sim ($predicted * 0.5)
$early = @(Test-GantryArrived)
Check ($early.Count -eq 1 -and $early[0] -eq 'moving') "(5) before the predicted time an idle axis reads 'moving' (one value to the pipeline)"
Advance-Sim ($predicted * 0.5 + 10)
# The tick judges the move (Invoke-GantryArrivalCheck), once past the predicted time.
Advance-Sim 10
Invoke-GantryArrivalCheck
Check ($null -eq $script:gantryTarget -and ($script:gantryLastOutcome -like "Gantry move ended off target by *pulses*") -and (Count-Journal "gantry.move_error") -eq 1 -and (Count-Journal "safe_state") -eq 0 -and $script:machineState.armed) "(5) past the predicted time, idle and off target, is an error: the move is no longer awaited, journaled once as gantry.move_error, and no stop is taken ('$($script:gantryLastOutcome)')"
Invoke-GantryArrivalCheck
Check ((Count-Journal "gantry.move_error") -eq 1) "(5) ... and the error is journaled once, not again on the next tick"
[ZmcHardware]::Stall = $false

# ------------------------------- (6) a move that never arrives is stopped at its deadline -------------------------------
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
[ZmcHardware]::Log.Clear()
$r = Start-GantryMoveTo 300.0 300.0 0
$moveAt = [ZmcHardware]::Log.Count
$deadline = $script:gantryTarget.deadlineMs
[ZmcHardware]::Hang = $true
$ticks = Run-UntilSettled 100000 25
$outcome = [string]$script:gantryLastOutcome
$logH = @([ZmcHardware]::Log.ToArray())
$boardAt = -1; $rapidAt = -1; $wdogAt = -1
for ($k = $moveAt; $k -lt $logH.Count; $k++) {
    if ($boardAt -lt 0 -and $logH[$k] -like "BOARD:*") { $boardAt = $k }
    if ($rapidAt -lt 0 -and $logH[$k] -eq "RAPIDSTOP(2)") { $rapidAt = $k }
    if ($wdogAt -lt 0 -and $logH[$k] -eq "WDOG=0") { $wdogAt = $k }
}
Check ($null -eq $r -and $outcome -like "Gantry move did not arrive within *" -and $script:machineState.last -like "SAFE STATE: Gantry move did not arrive within*" -and $null -eq $script:gantryTarget) "(6) a move that never arrives is stopped at its deadline ($([int]$deadline) ms after the start): '$outcome'"
$causeOk = $false
foreach ($row in $script:journal) { if ($row.kind -eq "safe_state" -and $row.data.cause -eq 'move_timeout') { $causeOk = $true } }
Check ($causeOk) "(6) the stop is journaled as safe_state with cause move_timeout"
Check ($boardAt -ge 0 -and $rapidAt -gt $boardAt -and $wdogAt -gt $boardAt -and ($logH -contains "BOARD:head 106r") -and ($logH -contains "BOARD:gantry 101n")) "(6) the boards' stop frames leave before the ZMC's RAPIDSTOP(2) and WDOG=0 (boards first), including 106r, 101n"
[ZmcHardware]::Hang = $false

# ------------------------------- (7) not a number, the soft limits, the travel check -------------------------------
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
[ZmcHardware]::Log.Clear()
$nanR = Start-GantryMoveTo ([double]::NaN) 100.0 0
$infR = Start-GantryMoveTo 100.0 ([double]::PositiveInfinity) 0
$moves = @([ZmcHardware]::Log.ToArray() | Where-Object { $_ -like 'MOVE(*' }).Count
Check ($nanR.text -eq "Target X=NaN Y=100 is not a number" -and $infR.text -like "Target X=100 Y=*is not a number" -and $moves -eq 0) "(7) NaN and Infinity are refused by name, with no MOVE sent"
$lim = Start-GantryMoveTo 5.0 100.0 0
Check ($lim.text -like "Target X=5 Y=100 is outside the soft limits*" -and $lim.code -eq '') "(7) a point outside the soft limits is refused, not clamped"
$script:machineState.z_heights["z_3"] = 9000
$trv = Start-GantryMoveTo 400.0 400.0 0
Check ($trv.text -like "Nozzle down: 3 *raise it before moving the gantry more than 2 mm") "(7) a move longer than 2 mm with nozzle 3 down is refused by the travel check"
$script:machineState.z_heights["z_3"] = 0

# ------------------------------- (8) the STOP gates and DISARMED, before any ZMC call -------------------------------
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
[ZmcHardware]::Log.Clear()
$stopSync.requested = [long]1
$pend = Start-GantryMoveTo 300.0 300.0 0
Check ($pend.text -like "A STOP is being carried out*" -and $pend.code -eq 'stop_pending' -and ([ZmcHardware]::Log.Count -eq 0)) "(8) a STOP pending refuses the move as stop_pending, and the controller is not called"
$stopSync.requested = [long]0
$feederSync.halt = $true
$hal = Start-GantryMoveTo 300.0 300.0 0
Check ($hal.text -like "A STOP halted the machine*" -and $hal.code -eq 'stop_halted' -and ([ZmcHardware]::Log.Count -eq 0)) "(8) a machine halted by a STOP refuses the move as stop_halted, and the controller is not called"
$feederSync.halt = $false
$script:machineState.armed = $false
$dis = Start-GantryMoveTo 300.0 300.0 0
Check ($dis.text -eq "Machine is DISARMED - arm first" -and $dis.code -eq '') "(8) a disarmed machine is refused as DISARMED, as before (the armed check comes first)"
$script:machineState.armed = $true

# ------------------------------- (9) one value to the pipeline, always -------------------------------
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
$none = @(Test-GantryArrived)
$null = Start-GantryMoveTo 300.0 300.0 0
$awaiting = @(Test-GantryArrived)
Check ($none.Count -eq 1 -and $none[0] -eq '' -and $awaiting.Count -eq 1 -and $awaiting[0] -eq 'moving') "(9) Test-GantryArrived emits one value whether or not a move is awaited (none: '$($none[0])', awaiting: '$($awaiting[0])')"

# ------------------------------- (10) a STOP accepted while the profile is written is not followed by a MOVE -------------------------------
# A STOP the second door accepts during the profile's ZMC writes (BASE(0) for X, BASE(1) for Y) is refused before the MOVE that would follow it.
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
[ZmcHardware]::Log.Clear()
[ZmcHardware]::OnCmd = [Action[string]]{ param($c) if ($c -eq 'BASE(0)') { $stopSync.requested = [long]1 } }
$r10 = Start-GantryMoveTo 300.0 300.0 0
[ZmcHardware]::OnCmd = $null
$stopSync.requested = [long]0
$log10 = @([ZmcHardware]::Log.ToArray())
Check ($null -ne $r10 -and $r10.code -eq 'stop_pending' -and @($log10 | Where-Object { $_ -like 'MOVE(*' }).Count -eq 0 -and $null -eq $script:gantryTarget) "(10) a STOP accepted while the X profile is written is refused as stop_pending before the MOVE: no MOVE is sent and no target is recorded"
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
[ZmcHardware]::Log.Clear()
# The Y profile writes BASE(1) too (before the X MOVE), so the hook counts: it raises the STOP at the SECOND BASE(1), the
# one between the two MOVEs.
$hk10 = @{ n = 0 }
[ZmcHardware]::OnCmd = [Action[string]]{ param($c) if ($c -eq 'BASE(1)') { $hk10.n++; if ($hk10.n -eq 2) { $stopSync.requested = [long]1 } } }
$r10b = Start-GantryMoveTo 300.0 300.0 0
[ZmcHardware]::OnCmd = $null
$stopSync.requested = [long]0
$log10b = @([ZmcHardware]::Log.ToArray())
Check ($null -ne $r10b -and $r10b.code -eq 'stop_pending' -and @($log10b | Where-Object { $_ -like 'MOVE(*' }).Count -eq 1 -and ($log10b -contains 'CANCEL(0)') -and ($log10b -contains 'CANCEL(1)') -and $null -eq $script:gantryTarget) "(10) a STOP accepted after the X MOVE was sent and before the Y MOVE: the X MOVE is cancelled on both axes, the Y MOVE is not sent, and no target is recorded"
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
[ZmcHardware]::Log.Clear()
[ZmcHardware]::OnCmd = [Action[string]]{ param($c) if ($c -eq 'BASE(2)') { $stopSync.requested = [long]1 } }
$r10c = Start-GantryMoveTo 300.0 300.0 0
[ZmcHardware]::OnCmd = $null
$stopSync.requested = [long]0
$log10c = @([ZmcHardware]::Log.ToArray())
Check ($null -ne $r10c -and $r10c.code -eq 'stop_pending' -and @($log10c | Where-Object { $_ -like 'MOVE(*' }).Count -eq 0 -and @($log10c | Where-Object { $_ -like 'CANCEL(*' }).Count -eq 0 -and $null -eq $script:gantryTarget) "(10) a STOP accepted during the Y profile's writes (BASE(2), the first write) is served before any MOVE: refused as stop_pending, no MOVE and no CANCEL (nothing had started)"

# ------------------------------- (11) a STOP forgets the awaited target -------------------------------
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
$null = Start-GantryMoveTo 300.0 300.0 0
$awaitedBefore = ($null -ne $script:gantryTarget)
$stopOut = [Console]::Out
[Console]::SetOut((New-Object System.IO.StringWriter))
try { Invoke-Stop "test: a stop with a move awaited" 'software_stop' } finally { [Console]::SetOut($stopOut) }
$awaitedAfter = ($null -ne $script:gantryTarget)
Advance-Sim 100000
Invoke-GantryArrivalCheck
Check ($awaitedBefore -and -not $awaitedAfter -and (Count-Journal "gantry.move_error") -eq 0 -and (Count-Journal "safe_state") -eq 1 -and -not ([string]$script:gantryLastOutcome -like "Gantry move*")) "(11) Invoke-Stop forgets an awaited gantry move: a later tick, long after the deadline, judges nothing (no move_error, no move_timeout, one safe_state)"

# ------------------------------- (12) a ?DPOS that is not a whole number is refused -------------------------------
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
[ZmcHardware]::Log.Clear()
[ZmcHardware]::DposText[0] = "abc"
$r12 = Start-GantryMoveTo 300.0 300.0 0
[ZmcHardware]::DposText[0] = $null
[ZmcHardware]::DposText[1] = ""
$r12b = Start-GantryMoveTo 300.0 300.0 0
[ZmcHardware]::DposText[1] = $null
$log12 = @([ZmcHardware]::Log.ToArray())
Check ($null -ne $r12 -and $r12.text -like "ZMC not answering: the gantry position (?DPOS) could not be read*" -and $null -ne $r12b -and $r12b.text -like "ZMC not answering: the gantry position*" -and @($log12 | Where-Object { $_ -like 'MOVE(*' }).Count -eq 0 -and $null -eq $script:gantryTarget) "(12) a ?DPOS answer that is not a whole number ('abc', then an empty answer) is refused by name, and no MOVE is sent (it is not read as 0)"

# ------------------------------- (13) a ?DPOS with a zero fraction is read as its whole number -------------------------------
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
[ZmcHardware]::Log.Clear()
[ZmcHardware]::DposText[0] = "1001.0"
$r13 = Start-GantryMoveTo 300.0 300.0 0
[ZmcHardware]::DposText[0] = $null
$log13 = @([ZmcHardware]::Log.ToArray())
Check ($null -eq $r13 -and ($log13 -contains "MOVE(-151001)") -and $null -ne $script:gantryTarget -and [long]$script:gantryTarget.px -eq -150000) "(13) a ?DPOS written as '1001.0' is read as 1001: the X MOVE is -151001, as for the integer answer"

# ------------------------------- (14) an unreadable ?IDLE: waits, then stops at the deadline -------------------------------
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
$null = Start-GantryMoveTo 300.0 300.0 0
$dl14 = [double]$script:gantryTarget.deadlineMs
[ZmcHardware]::IdleText[0] = "x"
Advance-Sim 10
Invoke-GantryArrivalCheck
$beforeOk = ([string]$script:gantryLastOutcome -eq 'ZMC not answering') -and ($null -ne $script:gantryTarget) -and ((Count-Journal "safe_state") -eq 0)
Advance-Sim $dl14
Invoke-GantryArrivalCheck
$causeOk = $false
foreach ($row in $script:journal) { if ($row.kind -eq "safe_state" -and $row.data.cause -eq 'move_timeout') { $causeOk = $true } }
Check $beforeOk "(14) an unreadable ?IDLE while a move is awaited, before its deadline: 'ZMC not answering', the move stays awaited, and no stop is taken"
Check ($null -eq $script:gantryTarget -and ([string]$script:gantryLastOutcome -like "Gantry move did not arrive within *") -and $causeOk) "(14) ... and past the deadline the same unreadable answer is a stop with cause move_timeout (a read failure does not wait for ever)"
[ZmcHardware]::IdleText[0] = $null

# ------------------------------- (15) the server's own tick reads an awaited move back -------------------------------
# Invoke-MachineTick is the server's (test_main_loop_tick.ps1 runs a stand-in tick, so it cannot show this). Its other steps
# are replaced by no-ops here, so that the arrival read-back is the only thing that can stop the move.
function Update-BoardReports { }
function Invoke-SentinelStopOutside { }
function Write-StopSentinelRefusals { }
function Set-StopDoorStatus { }
function Update-HeadPing { }
function Update-BoardLiveness { }
function Invoke-Supervision { }
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
$null = Start-GantryMoveTo 300.0 300.0 0
$dl15 = [double]$script:gantryTarget.deadlineMs
[ZmcHardware]::Hang = $true
Advance-Sim 10
Invoke-MachineTick
$early15 = ($null -ne $script:gantryTarget) -and ((Count-Journal "safe_state") -eq 0)
Advance-Sim $dl15
Invoke-MachineTick
$stopped15 = @($script:journal | Where-Object { $_.kind -eq 'safe_state' -and $_.data.cause -eq 'move_timeout' }).Count
[ZmcHardware]::Hang = $false
Check $early15 "(15) the server's own tick leaves an awaited move alone before its deadline (no stop, still awaited)"
Check ($null -eq $script:gantryTarget -and $stopped15 -eq 1) "(15) the server's own tick reads an awaited move back: past its deadline the tick stops it (cause move_timeout, once)"

# ------------------------------- (12, again) a ?DPOS with a fraction is refused, not rounded -------------------------------
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
[ZmcHardware]::Log.Clear()
[ZmcHardware]::DposText[0] = "1001.5"
$r12c = Start-GantryMoveTo 300.0 300.0 0
[ZmcHardware]::DposText[0] = $null
$log12c = @([ZmcHardware]::Log.ToArray())
Check ($null -ne $r12c -and $r12c.text -like "ZMC not answering: the gantry position*" -and @($log12c | Where-Object { $_ -like 'MOVE(*' }).Count -eq 0 -and $null -eq $script:gantryTarget) "(12) a ?DPOS of 1001.5 is refused by name and not rounded: no MOVE is sent and no target is recorded"

# ------------------------------- (16) Zmc-Exec keeps its last call: command, return code, duration -------------------------------
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
[ZmcHardware]::Log.Clear()
$null = Zmc-Exec "?DPOS(0)"
$okLast = ($script:zmcLast.cmd -eq "?DPOS(0)" -and [int]$script:zmcLast.rc -eq 0 -and [double]$script:zmcLast.ms -ge 0.0)
[ZmcHardware]::RcCount = 1; [ZmcHardware]::RcValue = 7; [ZmcHardware]::RcOnAxis = -1
$null = Zmc-Exec "MOVE(10)"
$refusedLast = ($script:zmcLast.cmd -eq "MOVE(10)" -and [int]$script:zmcLast.rc -eq 7)
[ZmcHardware]::RcCount = 0
[ZmcHardware]::ThrowOn = "MOVE"
$null = Zmc-Exec "MOVE(20)"
$threwLast = ($script:zmcLast.cmd -eq "MOVE(20)" -and $null -eq $script:zmcLast.rc)
[ZmcHardware]::ThrowOn = ""
$controllerConnected = $false
$null = Zmc-Exec "?IDLE(0)"
$offLast = ($script:zmcLast.cmd -eq "?IDLE(0)" -and $null -eq $script:zmcLast.rc)
$controllerConnected = $true
Check ($okLast -and $refusedLast -and $threwLast -and $offLast) "(16) Zmc-Exec keeps the command, the return code and the duration of its last call: 0 on success, the code of a refusal, null when the call threw or the controller is not connected"

# ------------------------------- (17) the deadline is exact: not stopped one tick early, stopped at it -------------------------------
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
$null = Start-GantryMoveTo 300.0 300.0 0
$tgt17 = $script:gantryTarget
$dl17 = [double]$tgt17.deadlineMs
[ZmcHardware]::Hang = $true
Advance-Sim ($dl17 - 5.0)
Invoke-GantryArrivalCheck
$beforeDl17 = ($null -ne $script:gantryTarget) -and ((Count-Journal "safe_state") -eq 0) -and ($null -eq $script:gantryLastOutcome)
Advance-Sim 5.0
Invoke-GantryArrivalCheck
$atDl17 = ($null -eq $script:gantryTarget) -and ((Count-Journal "safe_state") -eq 1) -and ([string]$script:gantryLastOutcome -like "Gantry move did not arrive within *")
[ZmcHardware]::Hang = $false
# The target was cleared by the stop above, so the formula reads the reference taken when the move was recorded.
$dlFormula17 = [Math]::Abs($dl17 - ([double]$tgt17.t0 + 1000.0 + 2.0 * [double]$tgt17.predictedMs)) -lt 0.001
Check ($beforeDl17 -and $atDl17 -and $dlFormula17) "(17) a move that never arrives is not stopped 5 ms before its deadline ($([int]$dl17) ms after the start, which is 1000 ms + 2 x the prediction), and is stopped at the deadline"

# ------------------------------- (19) a stop that throws in its first stage still forgets the awaited move -------------------------------
# Invoke-Stop clears the awaited target before its first stage, so a throw in that stage cannot leave a move for a later tick to judge.
$setHaltsText = [string](@($top | Where-Object { $_ -is $FuncAst -and $_.Name -eq 'Set-StopHalts' }) | Select-Object -First 1).Extent.Text
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
$null = Start-GantryMoveTo 300.0 300.0 0
$awaited19 = ($null -ne $script:gantryTarget)
function Set-StopHalts { throw 'sim: the stop halts could not be set' }
$thrown19 = $false
$stopOut19 = [Console]::Out
[Console]::SetOut((New-Object System.IO.StringWriter))
try { Invoke-Stop "test: a stop whose first stage throws" 'software_stop' } catch { $thrown19 = $true } finally { [Console]::SetOut($stopOut19) }
. ([scriptblock]::Create($setHaltsText))
Advance-Sim 100000
Invoke-GantryArrivalCheck
Check ($awaited19 -and $thrown19 -and $null -eq $script:gantryTarget -and -not ([string]$script:gantryLastOutcome -like "Gantry move*")) "(19) Invoke-Stop forgets an awaited move before its first stage: the stage throws, and a later tick judges nothing"

# ------------------------------- (20) a refused BASE is refused before any parameter or MOVE -------------------------------
# BASE left on Y1, as a previous move would leave it. X's BASE(0) is refused (rc 3). The refusal names BASE(0), no SPEED or other
# parameter is written (they would land on Y1), no MOVE is sent and no target is recorded.
Reset-Sim @([double]1001, [double]10000)
$script:machineState = New-TestMachine
[ZmcHardware]::Base = 1
[ZmcHardware]::Log.Clear()
[ZmcHardware]::RefusePrefix = "BASE(0)"; [ZmcHardware]::RefuseRc = 3
$last20 = $script:machineState.last
$r20 = Start-GantryMoveTo 300.0 20.0 0
[ZmcHardware]::RefusePrefix = ""
$log20 = @([ZmcHardware]::Log.ToArray())
Check ($null -ne $r20 -and $r20.text -like "The X profile was not written: ZMC refused BASE(0) (rc 3)*" -and $r20.code -eq '' -and @($log20 | Where-Object { $_ -like 'MOVE(*' }).Count -eq 0 -and @($log20 | Where-Object { $_ -like 'SPEED=*' -or $_ -like 'ACCEL=*' -or $_ -like 'DECEL=*' -or $_ -like 'FASTDEC=*' -or $_ -like 'SRAMP=*' }).Count -eq 0 -and $null -eq $script:gantryTarget -and $script:machineState.last -eq $last20) "(20) a BASE(0) the ZMC refuses (rc 3), with BASE left on Y1: refused, the refusal names BASE(0), no parameter and no MOVE is sent, no target is recorded, and the 'last' line is unchanged"

# ------------------------------- (21) a BASE write that got no return code is refused the same way -------------------------------
Reset-Sim @([double]1001, [double]10000)
$script:machineState = New-TestMachine
[ZmcHardware]::Log.Clear()
[ZmcHardware]::ThrowOn = "BASE(0)"
$r21 = Start-GantryMoveTo 300.0 20.0 0
[ZmcHardware]::ThrowOn = ""
$log21 = @([ZmcHardware]::Log.ToArray())
Check ($null -ne $r21 -and $r21.text -like "The X profile was not written: ZMC not answering: BASE(0) got no return code*" -and @($log21 | Where-Object { $_ -like 'MOVE(*' -or $_ -like 'SPEED=*' }).Count -eq 0 -and $null -eq $script:gantryTarget) "(21) a BASE(0) whose call throws: refused as 'ZMC not answering', with no parameter and no MOVE sent, and no target recorded"

# ------------------------------- (22) a refused FASTDEC is refused before any MOVE, on X and on Y -------------------------------
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
[ZmcHardware]::Log.Clear()
[ZmcHardware]::RefusePrefix = "FASTDEC="; [ZmcHardware]::RefuseRc = 4
$r22 = Start-GantryMoveTo 300.0 300.0 0
[ZmcHardware]::RefusePrefix = ""
$log22 = @([ZmcHardware]::Log.ToArray())
Check ($null -ne $r22 -and $r22.text -like "The Y profile was not written: ZMC refused FASTDEC=* (rc 4)*" -and @($log22 | Where-Object { $_ -like 'MOVE(*' }).Count -eq 0 -and $null -eq $script:gantryTarget) "(22) a FASTDEC the ZMC refuses while the Y profile is written (Y is written first): refused, the refusal names the write, no MOVE is sent, no target is recorded"
Reset-Sim @([double]1001, [double]10000)
$script:machineState = New-TestMachine
[ZmcHardware]::Log.Clear()
[ZmcHardware]::RefusePrefix = "DECEL="; [ZmcHardware]::RefuseRc = 2
$r22b = Start-GantryMoveTo 300.0 20.0 0
[ZmcHardware]::RefusePrefix = ""
$log22b = @([ZmcHardware]::Log.ToArray())
Check ($null -ne $r22b -and $r22b.text -like "The X profile was not written: ZMC refused DECEL=* (rc 2)*" -and @($log22b | Where-Object { $_ -like 'MOVE(*' }).Count -eq 0 -and $null -eq $script:gantryTarget) "(22) a DECEL the ZMC refuses in the X profile: refused, the refusal names the write, no MOVE is sent, no target is recorded"

# ------------------------------- (23) a refused BASE(1) between the two MOVEs cancels the X MOVE, and sends no Y MOVE -------------------------------
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
[ZmcHardware]::Log.Clear()
# The first MOVE (X) raises the refusal of the next BASE(1), which is the one between the two MOVEs (the Y profile's BASE(1)
# was written before the X MOVE, and is not refused).
[ZmcHardware]::OnCmd = [Action[string]]{ param($c) if ($c.StartsWith('MOVE(')) { [ZmcHardware]::RefusePrefix = 'BASE(1)'; [ZmcHardware]::RefuseRc = 5 } }
$r23 = Start-GantryMoveTo 300.0 300.0 0
[ZmcHardware]::OnCmd = $null
[ZmcHardware]::RefusePrefix = ""
$log23 = @([ZmcHardware]::Log.ToArray())
$xMoved23 = [ZmcHardware]::Pos[0] -ne 1001
Check ($null -ne $r23 -and $r23.text -like "The Y MOVE was not sent: ZMC refused BASE(1) (rc 5)*" -and @($log23 | Where-Object { $_ -like 'MOVE(*' }).Count -eq 1 -and ($log23 -contains 'CANCEL(0)') -and ($log23 -contains 'CANCEL(1)') -and $null -eq $script:gantryTarget) "(23) a BASE(1) refused between the MOVEs: the X MOVE is cancelled on both axes, the Y MOVE is not sent, the refusal says so, and no target is recorded (X moved: $xMoved23)"

# ------------------------------- (24) the soft limits' upper bounds and their boundaries -------------------------------
# The live limits are X 20..660 and Y 20..500 (machine-state.json). One past each refuses, untouched by any move; each limit
# itself is accepted and lands exactly on its target (both counters, read through ?DPOS).
$xMax = [double]$cal.x_max_safe_mm; $xMin = [double]$cal.x_min_safe_mm
$yMax = [double]$cal.y_max_safe_mm; $yMin = [double]$cal.y_min_safe_mm
Check ($xMin -eq 20.0 -and $xMax -eq 660.0 -and $yMin -eq 20.0 -and $yMax -eq 500.0) "(24) the configured soft limits are X 20..660 and Y 20..500 (read from the server's calibration)"
Reset-Sim @([double]1001, [double]10000)
$script:machineState = New-TestMachine
[ZmcHardware]::Log.Clear()
$limCases = @(@(($xMax + 1.0), 300.0), @(($xMin - 1.0), 300.0), @(300.0, ($yMax + 1.0)), @(300.0, ($yMin - 1.0)))
$limBad = @()
foreach ($c in $limCases) {
    $rr = Start-GantryMoveTo ([double]$c[0]) ([double]$c[1]) 0
    if ($null -eq $rr -or $rr.text -notlike "*is outside the soft limits*") { $limBad += ("" + $c[0] + "," + $c[1]) }
}
$limMoves = @([ZmcHardware]::Log.ToArray() | Where-Object { $_ -like 'MOVE(*' }).Count
Check ($limBad.Count -eq 0 -and $limMoves -eq 0 -and $null -eq $script:gantryTarget) "(24) one past each limit is refused as outside the soft limits (X 661, X 19, Y 501, Y 19), with no MOVE sent, no target, and no clamp $([string]::Join(' ', $limBad))"
$accCases = @(@($xMax, 300.0), @($xMin, 300.0), @(300.0, $yMax), @(300.0, $yMin))
foreach ($c in $accCases) {
    Reset-Sim @([double]1001, [double]10000)
    $script:machineState = New-TestMachine
    $ra = Start-GantryMoveTo ([double]$c[0]) ([double]$c[1]) 0
    $accepted = ($null -eq $ra -and $null -ne $script:gantryTarget)
    $ticks = Run-UntilSettled 100000 25
    $wantX = [long][Math]::Round($cal.x_sign * [double]$c[0] * [double]$cal.pulses_per_mm_x)
    $wantY = [long][Math]::Round([double]$c[1] * [double]$cal.pulses_per_mm_y)
    $gxA = Read-ZmcInteger "?DPOS(0)"; $gyA = Read-ZmcInteger "?DPOS(1)"
    Check ($accepted -and $script:gantryLastOutcome -eq 'arrived' -and $gxA -eq $wantX -and $gyA -eq $wantY) "(24) the limit X $($c[0]) Y $($c[1]) is accepted and lands exactly on $wantX, $wantY (outcome '$($script:gantryLastOutcome)', $ticks ticks)"
}

# ------------------------------- (25) the arrival prediction with unequal ramps (the live configuration has them) -------------------------------
# A 1 mm triangle at 50 mm/s with acceleration 100 and deceleration 50 mm/s^2 reaches sqrt(2 x 1 x (1/100 + 1/50)^-1) mm/s and
# takes sqrt(2 x 1 x 0.03) s = 244.949 ms. A 100 mm trapezoid at 50 mm/s takes 0.5 + 1.0 + 1.25 s = 2750 ms.
$tri25 = Get-TrapezoidMs 1.0 50.0 100.0 50.0
$trap25 = Get-TrapezoidMs 100.0 50.0 100.0 50.0
Check ([Math]::Abs($tri25 - 244.949) -lt 0.01 -and [Math]::Abs($trap25 - 2750.0) -lt 0.01) "(25) unequal ramps: a 1 mm triangle at acc 100 / dec 50 predicts 244.949 ms ($([Math]::Round($tri25, 3))), and a 100 mm trapezoid at 50 mm/s predicts 2750 ms ($([Math]::Round($trap25, 3)))"

# ------------------------------- (26) a second move is refused while the first is awaited, even when the axes read idle -------------------------------
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
[ZmcHardware]::Log.Clear()
[ZmcHardware]::Stall = $true
$r26 = Start-GantryMoveTo 300.0 300.0 0
$awaited26 = ($null -ne $script:gantryTarget)
$moves26a = @([ZmcHardware]::Log.ToArray() | Where-Object { $_ -like 'MOVE(*' }).Count
$r26b = Start-GantryMoveTo 310.0 300.0 0
$moves26b = @([ZmcHardware]::Log.ToArray() | Where-Object { $_ -like 'MOVE(*' }).Count
$gr26 = Get-GantryReadyProblem
[ZmcHardware]::Stall = $false
Check ($null -eq $r26 -and $awaited26 -and $null -ne $r26b -and $r26b.text -like "A gantry move is still being checked*" -and $moves26b -eq $moves26a -and $null -ne $gr26 -and $gr26.text -like "A gantry move is still being checked*") "(26) while a move is awaited and its axes read idle, a second move is refused ('A gantry move is still being checked') and no MOVE is sent"

# ------------------------------- (27) an off-target arrival refuses motion until a datum is set; a datum clears it -------------------------------
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
[ZmcHardware]::Log.Clear()
[ZmcHardware]::Stall = $true
$null = Start-GantryMoveTo 300.0 300.0 0
[ZmcHardware]::Stall = $false
$pred27 = [double]$script:gantryTarget.predictedMs
Advance-Sim ($pred27 + 10.0)
Invoke-GantryArrivalCheck
$flagged27 = ($null -ne $script:gantryOffTarget) -and ($script:gantryOffTarget -like "Gantry move ended off target by *") -and ($script:machineState.last -like "Gantry move ended off target by *Motion is refused until the datum is set again.")
$moves27a = @([ZmcHardware]::Log.ToArray() | Where-Object { $_ -like 'MOVE(*' }).Count
$r27 = Start-GantryMoveTo 300.0 300.0 0
$moves27b = @([ZmcHardware]::Log.ToArray() | Where-Object { $_ -like 'MOVE(*' }).Count
$jogRefused27 = Get-GantryOffTargetRefusal
Check ($flagged27 -and $null -ne $r27 -and $r27.text -like "The last gantry move ended off target, so its position is not confirmed*" -and $moves27b -eq $moves27a -and $null -ne $jogRefused27 -and $script:machineState.armed -eq $true -and (Count-Journal "safe_state") -eq 0 -and (Count-Journal "gantry.move_error") -eq 1) "(27) an off-target arrival is journaled once, sets the last line, and refuses the next move with no MOVE sent; nothing is stopped and the machine stays armed"
Set-Datum 300.0 300.0 "switch_home"
$lifted27 = ($null -eq $script:gantryOffTarget) -and ($null -eq (Get-GantryOffTargetRefusal))
$r27c = Start-GantryMoveTo 300.0 300.0 0
Invoke-GantryArrivalCheck
Check ($lifted27 -and $null -eq $r27c -and $script:gantryLastOutcome -eq 'arrived') "(27) a datum set again (Set-Datum) lifts the refusal, and a move to the datum's own position is accepted and reads arrived"
# P1 (2026-11-11): the REAL Set-Datum names the datum through New-DatumIdentity (it used to throw here, unseen, when that function was not loaded).
Check ($script:machineState.datum_id -match '^sh-[0-9a-f]{10}$' -and $script:machineState.datum_stable -eq $true -and [string]$script:machineState.datum_event_id -match '^[0-9a-f]{12}$' -and $script:machineState.datum_event_id -ne $script:machineState.datum_id) "(27) the same Set-Datum names a home-switch datum by its frame (sh- and ten hex digits, stable) and by its own event (twelve hex digits)"
$frame27 = [string]$script:machineState.datum_id; $event27 = [string]$script:machineState.datum_event_id
Set-Datum 300.0 300.0 "switch_home"
Check ($script:machineState.datum_id -ceq $frame27 -and $script:machineState.datum_event_id -cne $event27) "(27) a second Reset-style datum from the same homing setup is the SAME frame (same datum_id) and a NEW event"
Set-Datum 300.0 300.0 "mark"
Check ($script:machineState.datum_stable -eq $false -and $script:machineState.datum_id -cne $frame27 -and $script:machineState.datum_id -ceq $script:machineState.datum_event_id) "(27) a mark datum is never stable: its datum_id is its own event id, so it is not the same frame as the next one"

# ------------------------------- (28) the place a COMMANDED move ends (P1 fix round, 2026-11-11) -------------------------------
# The gantry counter (?DPOS) is a commanded position with no encoder behind it: right after a move it reads exactly the pulses the move was told to end on.
# Start-GantryMoveTo remembers that place (gantryLastGoto); the reference check (Invoke-FrameCheck) refuses a reading that equals it, so a check pressed
# without centring the camera by hand cannot record a perfect 0.000. A jog since (the /api/jog route) and every datum clear it. Memory only; moves nothing.
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
Check ($null -eq $script:gantryLastGoto) "(28) after a start-up (Reset-Sim) no commanded place is remembered"
$r28 = Start-GantryMoveTo 300.0 250.0 0
$null = Run-UntilSettled 100000 25
$pos28 = Get-GantryPositionMm
Check ($null -eq $r28 -and $null -ne $script:gantryLastGoto -and $script:gantryLastGoto.px -eq [long](-150000) -and $script:gantryLastGoto.py -eq [long]125000) "(28) an accepted move remembers where it ends, in pulses: X 300 mm x -500 = -150000, Y 250 mm x 500 = 125000"
Check ($pos28.ok -eq $true -and $pos28.px -eq $script:gantryLastGoto.px -and $pos28.py -eq $script:gantryLastGoto.py -and [Math]::Abs($pos28.x_mm - 300.0) -lt 1e-9 -and [Math]::Abs($pos28.y_mm - 250.0) -lt 1e-9) "(28) after the move has settled the counter, read by the real Get-GantryPositionMm (px, py in pulses and the millimetres), IS that place: the reading the reference check refuses as not centred"
$keep = @{ px = [long]7; py = [long]9 }
$script:gantryLastGoto = $keep
$refused28 = Start-GantryMoveTo ([double]::NaN) 100.0 0
Check ($null -ne $refused28 -and [object]::ReferenceEquals($script:gantryLastGoto, $keep) -and $script:gantryLastGoto.px -eq 7) "(28) a move that is refused (a NaN target) leaves the remembered place as it was"
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
$script:gantryLastGoto = $keep
[ZmcHardware]::RcCount = 1; [ZmcHardware]::RcValue = 3; [ZmcHardware]::RcOnAxis = 0
$refused28b = Start-GantryMoveTo 300.0 300.0 0
Check ($null -ne $refused28b -and $refused28b.text -like "ZMC refused MOVE*" -and [object]::ReferenceEquals($script:gantryLastGoto, $keep)) "(28) a MOVE the ZMC refuses leaves it as it was: only a move that was accepted is remembered"
Reset-Sim @([double]1001, [double]2001)
$script:machineState = New-TestMachine
$script:gantryLastGoto = @{ px = [long]1; py = [long]2 }
Set-Datum 300.0 300.0 "switch_home"
Check ($null -eq $script:gantryLastGoto) "(28) every datum (here a Reset-style one) clears the remembered place"
$script:gantryLastGoto = @{ px = [long]1; py = [long]2 }
Set-Datum 300.0 300.0 "mark"
Check ($null -eq $script:gantryLastGoto) "(28) a mark clears it too"
$srv28 = [System.IO.File]::ReadAllText((Resolve-Path $Server).Path, [System.Text.Encoding]::UTF8)
$jogAt = $srv28.IndexOf('if ($urlPath -eq "/api/jog")', [System.StringComparison]::Ordinal)
$jogEnd = $(if ($jogAt -ge 0) { $srv28.IndexOf('if ($urlPath -eq "', $jogAt + 20, [System.StringComparison]::Ordinal) } else { -1 })
$jogText = $(if ($jogAt -ge 0 -and $jogEnd -gt $jogAt) { $srv28.Substring($jogAt, $jogEnd - $jogAt) } else { "" })
$moveAt = $jogText.IndexOf('Zmc-Exec "MOVE($pulses)"', [System.StringComparison]::Ordinal)
$clearAt = $jogText.IndexOf('$script:gantryLastGoto = $null', [System.StringComparison]::Ordinal)
Check ($jogText.Length -gt 500 -and $moveAt -gt 0 -and $clearAt -gt $moveAt -and ([regex]::Matches($jogText, 'gantryLastGoto')).Count -eq 1) "(28) the /api/jog route clears the remembered place, once, in the branch that sends the MOVE (read from the route's text: it is an HTTP route, not a function)"

"failures: $fails"
if ($fails -gt 0) { exit 1 }
