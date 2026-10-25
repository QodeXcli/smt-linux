# Offline tests of the Z belief and the command-trust holes closed by production-cycle plan step 13 (2026-10-21): the
# Z-down gate, the cumulative travel allowance, the busy windows, the feeders', conveyor's, clamp's and rail's gate on a
# nozzle believed down, /api/status's Z belief, and GET /api/head/z-timing. They run the server's REAL functions and its
# REAL route bodies (taken from webui-server.ps1 by AST, as scripts/test_head_commands.ps1 does), with a simulated head
# board (it answers each Z frame with z,<pulses>,s after a set delay, on a simulated clock), a simulated ZMC (the same
# stand-in as test_head_commands.ps1), and the culture fa-IR for the whole run.
#
#   pwsh -NoProfile -File scripts/test_interlocks.ps1
#
# Table-driven: the refusal rows name a route, a setup, the code the route must answer and the frames that must not
# leave. The timing cases take the timeline the measurement returns and compare its first report to the simulated delay
# within 5 ms.
#
# Replaced, as in scripts/test_head_commands.ps1: the UDP links (recorders), the head's and the gantry's port checks,
# Send-Json and Write-Journal (recorders), the clock and Start-Sleep (simulated), Sync-Hardware-State (no-op), the
# listener's queue (Receive-BoardReports delivers the simulated head's reports into the ring the server reads, each with
# the time it arrived), Get-BoardRxSeq and Get-BoardRxProblemCode (the listener's state), and Test-StopRequested (a STOP
# is served at the simulated time given; the server's own STOP path is covered by test_head_commands.ps1 and the stop tests).
# Nothing opens a socket or reaches an address. The residuals are unchanged, and none of this is a safety function: the
# vendor boards acknowledge nothing, so "sent" means a frame left this PC, and a green run proves only what the cases say
# against these stand-ins. The E-stop is single-channel and needs a person; there is no external device monitoring (EDM)
# and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the head
# board's answers are what it said, not where the lift is; and the effect of 106r on a Z lift is unproven.
# Plan step 22 (the raise before a manual move): a head reset (101w) is answered with z<n> home reports and P only when a case says so
# (Set-ResetAnswer); otherwise it gets no answer and times out, as a head that does not reset does.
param([string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"))
$ErrorActionPreference = 'Stop'
# Plan step 13: the tests run under the fa-IR culture, as the server does on the machine's Persian-language PC. Numbers that
# the server writes into text follow that culture; every number the cases read back is parsed or compared as a number.
$faCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fa-IR')
[System.Threading.Thread]::CurrentThread.CurrentCulture = $faCulture
[System.Threading.Thread]::CurrentThread.CurrentUICulture = $faCulture

$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $Server).Path, [ref]$tokens, [ref]$errs)
$top = $ast.EndBlock.Statements
$AssignAst = [System.Management.Automation.Language.AssignmentStatementAst]
$FuncAst = [System.Management.Automation.Language.FunctionDefinitionAst]
$IfAst = [System.Management.Automation.Language.IfStatementAst]

# Every top-level function of the server (its definitions do no I/O when defined), and the configuration it reads.
$defs = ($top | Where-Object { $_ -is $FuncAst } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$stateNames = 'cal', 'gantryCfg', 'homingCfg', 'headCfg', 'motionCfg', 'motionLevels', 'motionLimits', 'axisAlarmMask', 'nozzleLetters', 'stopOrder', 'zTimingCfg'
# Plan step 22: the head reset's init windows (Start-BoardInit, Complete-BoardInit), which Invoke-HeadInit writes. Top-level script-scope
# state of the server: its VariablePath.UserPath keeps the scope, so the names carry it.
$stateNames += 'script:boardInit', 'script:boardCuredMs'
$stateAsts = @($top | Where-Object { $_ -is $AssignAst -and $stateNames -contains $_.Left.VariablePath.UserPath })
$state = ($stateAsts | ForEach-Object { $_.Extent.Text }) -join "`n`n"
# The request loop's nested wrappers the routes call (each sends its own refusal, with its code).
$loopNames = 'Send-Refusal', 'Test-Armed', 'Test-HeadReachable', 'Test-GantryBoardReachable', 'Test-GantryBoardLive', 'Test-GantryReady'
$loopFns = @($ast.FindAll({ param($n) $n -is $FuncAst -and $loopNames -contains $n.Name }, $true))

function Get-Body([string]$path) {
    $if = $ast.FindAll({ param($x) $x -is $IfAst -and $x.Clauses[0].Item1.Extent.Text -eq ('$urlPath -eq "' + $path + '"') }, $true) | Select-Object -First 1
    if ($null -eq $if) { throw "route $path not found" }
    $t = $if.Clauses[0].Item2.Extent.Text
    return $t.Substring(1, $t.Length - 2)
}
$routes = '/api/head/z', '/api/head/z-to', '/api/head/z-timing', '/api/head/z-zero-here', '/api/feeder/advance', '/api/conveyor', '/api/clamp', '/api/rail', '/api/jog', '/api/moveto', '/api/park', '/api/status'
$bodies = @{}
foreach ($p in $routes) { $bodies[$p] = Get-Body $p }

$fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}
Check ($errs.Count -eq 0 -and $loopFns.Count -eq $loopNames.Count -and @($routes | Where-Object { $null -eq $bodies[$_] -or $bodies[$_].Length -lt 10 }).Count -eq 0) "found the server's $($routes.Count) routes and its $($loopFns.Count) nested wrappers"
if ($fails -gt 0) { "failures: $fails"; exit 1 }

# ------------------------------- the controller stand-in (as scripts/test_head_commands.ps1) -------------------------------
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
    public static int LastRc = 0;
    public static List<string> Log = new List<string>();
    public static void Reset() {
        Now = 0.0; Base = 0; LastRc = 0;
        for (int i = 0; i < 3; i++) { Pos[i] = 0; Speed[i] = 1e6; Accel[i] = 1e7; Decel[i] = 1e7; active[i] = false; }
        Log.Clear();
    }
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
    private static double Cur(int ax) {
        if (!active[ax]) return Pos[ax];
        double total;
        double tau = (Now - t0[ax]) / 1000.0;
        Profile(span[ax], Speed[ax], Accel[ax], Decel[ax], tau, out total);
        if (tau >= total) { Pos[ax] = start[ax] + sgn[ax] * span[ax]; active[ax] = false; return Pos[ax]; }
        return start[ax] + sgn[ax] * Profile(span[ax], Speed[ax], Accel[ax], Decel[ax], tau, out total);
    }
    private static int Inside(string cmd, int from) {
        int close = cmd.IndexOf(')', from);
        return int.Parse(cmd.Substring(from, close - from), CultureInfo.InvariantCulture);
    }
    private static string Handle(string cmd) {
        if (cmd.StartsWith("?IDLE(")) { int ax = Inside(cmd, 6); Cur(ax); return active[ax] ? "0" : "-1"; }
        if (cmd.StartsWith("?DPOS(") || cmd.StartsWith("?MPOS(")) { int ax = Inside(cmd, 6); return ((long)Math.Round(Cur(ax))).ToString(CultureInfo.InvariantCulture); }
        if (cmd.StartsWith("?LINK_AXIS(")) return "1";
        if (cmd.StartsWith("BASE(")) { Base = Inside(cmd, 5); return ""; }
        if (cmd.StartsWith("CANCEL(")) { int ax = Inside(cmd, 7); if (active[ax]) { Pos[ax] = Cur(ax); active[ax] = false; } return ""; }
        if (cmd == "RAPIDSTOP(2)") { for (int ax = 0; ax < 3; ax++) { if (active[ax]) { Pos[ax] = Cur(ax); active[ax] = false; } } return ""; }
        if (cmd.StartsWith("MOVE(")) {
            long n = long.Parse(cmd.Substring(5, cmd.IndexOf(')') - 5), CultureInfo.InvariantCulture);
            if (n == 0) return "";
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
        LastRc = 0;
        string answer = Handle(cmd);
        sb.Clear();
        sb.Append(answer);
        return LastRc;
    }
}
'@
Add-Type -TypeDefinition $simSource -Language CSharp

# ------------------------------- the server's functions, and the stand-ins -------------------------------
$script:simNow = 0.0
$script:boardLog = New-Object System.Collections.ArrayList
$script:journal = New-Object System.Collections.ArrayList
$script:counts = New-Object System.Collections.ArrayList
$script:answers = New-Object System.Collections.ArrayList
$script:headFail = @()
$script:gantryFail = @()
$script:headProblem = ""
$script:gantryPortProblem = ""
$script:headPortProblem = ""
$script:zFail = $false
$script:headDelayMs = 250.0
$script:pulseSkew = 0
$script:reportSign = 1
$script:stopAfterZFrame = $false
$script:pending = New-Object System.Collections.ArrayList
$script:simZ = @{}
$script:simSeq = [long]0
$script:boardHeadRing = New-Object System.Collections.ArrayList
$script:rxCode = ""
$script:stopAtMs = -1.0
$script:busySeen = @()
$script:answer = $null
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
. ([scriptblock]::Create(($loopFns | ForEach-Object { $_.Extent.Text }) -join "`n`n"))

# Replaced after the server's definitions, so these are the ones the routes and their functions call.
function Get-MonoMs { return [double]$script:simNow }
function Set-SimTime([double]$ms) { $script:simNow = $ms; [ZmcHardware]::Now = $ms }
function Start-Sleep { param([int]$Milliseconds = 0, [int]$Seconds = 0) ; Set-SimTime ($script:simNow + [double]$Milliseconds + 1000.0 * [double]$Seconds) }
function Write-Journal([string]$kind, [string]$msg = "", $data = $null, [string]$subj = "") { [void]$script:journal.Add($kind) }
function Add-JournalCount([string]$item, [string]$metric, [double]$n = 1) { [void]$script:counts.Add($item + "|" + $metric) }
function Send-Json($obj) { [void]$script:answers.Add($obj); $script:answer = $obj }
function Get-ZLogStamp { return $null }
function Add-ZLogCommand { }
function Sync-Hardware-State { }
function Get-HeadBoardProblem { return [string]$script:headProblem }
function Get-BoardPortProblem([string]$ip) { if ($ip -eq $HeadIp) { return [string]$script:headPortProblem }; return [string]$script:gantryPortProblem }
function Send-Gantry-Udp([string]$cmd) {
    [void]$script:boardLog.Add("GANTRY:" + $cmd)
    if ($script:gantryFail -contains $cmd) { return $false }
    return $true
}
function Send-Head-Udp([string]$cmd) {
    [void]$script:boardLog.Add("HEAD:" + $cmd)
    if ($script:headFail -contains $cmd) { return $false }
    # Plan step 22: a head reset (101w) is answered only when the case sets the answer (Set-ResetAnswer): a z<n> home report for each
    # nozzle it names, then P, all after headDelayMs. Unset, the reset gets no answer and waits out its timeout.
    if ($cmd -eq '101w' -and $null -ne $script:resetHomes) {
        foreach ($hn in @($script:resetHomes)) { [void]$script:pending.Add(@{ due = ([double]$script:simNow + [double]$script:headDelayMs); text = ('z' + [string]$hn) }) }
        if ($script:resetEndP) { [void]$script:pending.Add(@{ due = ([double]$script:simNow + [double]$script:headDelayMs); text = 'P' }) }
        # stopAfterResetFrame: a STOP the second door accepts as the reset's 101w leaves. Invoke-HeadInit's own wait does not see it
        # (it asks Test-StopRequested), so the reset completes, and the STOP is seen only after it (Get-StopRefusal, the raise's step f).
        if ($script:stopAfterResetFrame) { $stopSync.requested = [long]1 }
        return $true
    }
    $m = [regex]::Match($cmd, '^00(-?[0-9]+)([A-N])$')
    if (-not $m.Success) { return $true }
    if ($script:zFail) { return $false }
    # The simulated head. A Z frame carries steps x z_down_sign, so the lift moves by frame x z_down_sign; the head then answers
    # with its height in pulses, after headDelayMs (delivered by Receive-BoardReports at that time, stamped with it).
    $noz = 0
    for ($n = 1; $n -le 12; $n++) { if ($nozzleLetters[$n].ToUpper() -eq $m.Groups[2].Value) { $noz = $n } }
    $steps = [int]$m.Groups[1].Value * [int]$headCfg.z_down_sign
    $script:simZ["z_$noz"] = [int]$script:simZ["z_$noz"] + $steps
    # reportSign: the sign the simulated head writes its counter in (+1, or -1 for the opposite sign: the convention is unverified).
    [void]$script:pending.Add(@{ due = ([double]$script:simNow + [double]$script:headDelayMs); pulses = (([long]$script:simZ["z_$noz"] + [long]$script:pulseSkew) * [long]$script:reportSign) })
    # stopAfterZFrame: a STOP the second door accepts as this Z frame leaves (the main thread carries it out at its next check).
    if ($script:stopAfterZFrame) { $stopSync.requested = [long]1 }
    return $true
}
function Get-BoardRxSeq { return [long]$script:simSeq }
function Get-BoardRxProblemCode { return [string]$script:rxCode }
# The listener's queue, simulated: each head report reaches the ring the server reads at the time it arrived (its mono_ms).
function Receive-BoardReports([int]$max = 0) {
    $script:busySeen += [string]$script:busyWhat
    $now = [double]$script:simNow
    $taken = 0
    $keep = New-Object System.Collections.ArrayList
    foreach ($p in @($script:pending.ToArray())) {
        if ([double]$p.due -le $now) {
            $script:simSeq = [long]$script:simSeq + 1
            # A pending item with text is a head report of its own (a reset's z<n> or P); one without is a Z stroke's height in pulses.
            $isText = $p.ContainsKey('text')
            [void]$script:boardHeadRing.Add(@{ seq = [long]$script:simSeq; mono_ms = [double]$p.due; board = 'head'; kind = $(if ($isText) { 'report' } else { 'z_pos' }); text = $(if ($isText) { [string]$p.text } else { 'z,' + [string]$p.pulses + ',s' }); pulses = $(if ($isText) { [long]0 } else { [long]$p.pulses }); utc = ''; ip = $HeadIp; port = 2000 })
            $taken++
        } else { [void]$keep.Add($p) }
    }
    $script:pending = $keep
    return $taken
}
# A STOP served at the simulated time $script:stopAtMs (the server's own STOP path is covered by the stop tests).
function Test-StopRequested { return ($script:stopAtMs -ge 0 -and [double]$script:simNow -ge [double]$script:stopAtMs) }
# The listener as a head reset reads it (plan step 22): bound, unless a case sets rxCode, which gives the same stalled answer the real listener
# gives. Receive-BoardReports above is its stand-in; this replaces the real Get-BoardRxProblem, which reads a listener this harness never starts.
function Get-BoardRxProblem { if ([string]$script:rxCode -ne '') { return ('the listener ' + [string]$script:rxCode) }; return '' }
# A head reset's answer for the next case (plan step 22): 'all' (a z<n> home report for every nozzle, then P), 'all_but_3' (none for nozzle 3,
# then P), or 'silent' (nothing: the reset waits out its timeout and answers not ok). The answers arrive headDelayMs after the 101w.
function Set-ResetAnswer([string]$mode) {
    $nc = [int]$headCfg.nozzle_count
    switch ($mode) {
        'all' { $script:resetHomes = @(1..$nc); $script:resetEndP = $true }
        'all_but_3' { $script:resetHomes = @(1..$nc | Where-Object { $_ -ne 3 }); $script:resetEndP = $true }
        'silent' { $script:resetHomes = $null; $script:resetEndP = $false }
        default { throw "unknown reset answer $mode" }
    }
}
# What the head sent in this case, by kind: the parameter frames, the vacuum-off frames (00<n>q) and 101w. Frames that did not leave are counted too.
function Get-ResetFrameCounts {
    $log = @($script:boardLog.ToArray())
    return @{
        params = @($log | Where-Object { $_ -cmatch '^HEAD:[0-9.]+p$' }).Count
        vacuum = @($log | Where-Object { $_ -cmatch '^HEAD:00[0-9]+q$' }).Count
        w101 = @($log | Where-Object { $_ -ceq 'HEAD:101w' }).Count
        head = $log.Count
    }
}

function New-CaseMachine {
    $z = @{}
    for ($n = 1; $n -le 12; $n++) { $z["z_$n"] = 0 }
    return @{ armed = $true; armed_by = "test"; gantry_enabled = $true; datum_set = $true; datum_source = "switch_home"; z_heights = $z; z_homed = $true; z_unhomed = @(); z_state = @{}; gantry_travel_since_clear_mm = 0.0; head_needs_reset = $false; head_restarted_at = ""; last = ""; x = 300.0; y = 200.0; valves = @{}; rotations = @{}; r_steps = @{}; lights = @{ upper = $false; lower = $false } }
}
# A fixed start, as test_head_commands.ps1 has it: the gantry at X 300.000 mm, Y 200.000 mm, so the soft limits hold.
function Set-CaseStart {
    [ZmcHardware]::Reset()
    [ZmcHardware]::Pos[0] = -150000; [ZmcHardware]::Pos[1] = 100000
    Set-SimTime 0.0
    $script:machineState = New-CaseMachine
    $script:simZ = @{}
    for ($n = 1; $n -le 12; $n++) { $script:simZ["z_$n"] = 0 }
    $script:pending = New-Object System.Collections.ArrayList
    $script:boardHeadRing = New-Object System.Collections.ArrayList
    $script:simSeq = [long]0
    $script:headDelayMs = 250.0; $script:pulseSkew = 0; $script:zFail = $false; $script:stopAtMs = -1.0; $script:rxCode = ""
    $script:reportSign = 1; $script:stopAfterZFrame = $false; $script:stopAfterResetFrame = $false
    $script:busySeen = @()
    $script:boardLog.Clear(); $script:journal.Clear(); $script:counts.Clear(); $script:answers.Clear()
    # The gantry's read-back state is per case too (a move awaited by one case is not awaited by the next).
    $script:gantryTarget = $null; $script:gantryLastOutcome = $null; $script:gantryOffTarget = $null; $script:axisWriteRefusal = $null
    $script:headFail = @(); $script:gantryFail = @()
    $script:headProblem = ""; $script:gantryPortProblem = ""; $script:headPortProblem = ""
    $feederSync.halt = $false
    # The feeder queue is per case too: a stroke queued by one case is not a stroke the next case is held by (no worker runs here).
    $feederSync.queue.Clear()
    $stopSync.halt = $false; $stopSync.requested = [long]0; $stopSync.handled = [long]0
    $script:blowOpen.Clear()
    $script:controllerConnected = $true
    $script:answer = $null
    $script:busyWhat = 'homing'
    # Plan step 22: the head reset's answers, per case (Set-ResetAnswer). None unless a case sets them: the reset waits out its timeout.
    $script:resetHomes = $null; $script:resetEndP = $false; $script:boardHeadReadSeq = [long]0
}
# One route as the request loop runs it: the body in a foreach, so its `continue` ends it, with the request's query.
function Invoke-Case([string]$path, [hashtable]$query) {
    $script:request = [pscustomobject]@{ QueryString = $query; Headers = @{} }
    $script:answer = $null
    $script:answers.Clear(); $script:boardLog.Clear(); $script:journal.Clear(); $script:counts.Clear()
    [ZmcHardware]::Log.Clear()
    $null = @(foreach ($once in 1) { . ([scriptblock]::Create($bodies[$path])) })
}
function Get-AnswerError { if ($script:answers.Count -eq 0) { return '' }; $a = $script:answers[0]; if ($a -is [hashtable] -and $a.ContainsKey('error')) { return [string]$a['error'] }; return '' }
function Get-AnswerCode { if ($script:answers.Count -eq 0) { return '' }; $a = $script:answers[0]; if ($a -is [hashtable] -and $a.ContainsKey('code')) { return [string]$a['code'] }; return '' }
function Get-Frames([string]$prefix) { return @($script:boardLog.ToArray() | Where-Object { $_ -like ($prefix + '*') }) }
# The Z up frames the head was sent (00<steps><letter>, no vacuum, no reset): a nozzle's raise, or a Z move.
function Get-RaiseZUpFrames { return @($script:boardLog.ToArray() | Where-Object { $_ -cmatch '^HEAD:00-?[0-9]+[A-N]$' }) }
function Get-Moves { return @([ZmcHardware]::Log.ToArray() | Where-Object { $_ -like 'MOVE(*' }) }
function Use-Setup([string]$name) {
    switch ($name) {
        'none' { }
        # A nozzle commanded to 33 mm: below the 10 mm clear height, so believed down for as long as it stays there.
        'nozzle3Down' { $script:machineState.z_heights["z_3"] = 3300; $script:simZ["z_3"] = 3300 }
        # Nozzle 2 at 5 mm: below nothing, so its Z up is allowed and its Z down is not refused for its own height.
        'nozzle2At5' { $script:machineState.z_heights["z_2"] = 500; $script:simZ["z_2"] = 500 }
        # The gantry is moving: a MOVE the stand-in has started and not finished (simulated time does not pass in a case).
        'gantryMoving' { [void]([ZmcHardware]::ZMC_Execute([IntPtr]1, "MOVE(100000)", 1000, (New-Object System.Text.StringBuilder 64), 64)) }
        'zmcDown' { $script:controllerConnected = $false }
        'stopPending' { $stopSync.requested = [long]1 }
        'notHomed' { $script:machineState.z_homed = $false }
        'notHeard' { $script:rxCode = 'stalled' }
        # A STOP the machine is halted by (Test-ActuatorsHalted): stop_halted until it is armed again.
        'stopHalted' { $stopSync.halt = $true }
        # A feeder stroke with frames still queued (the feeder worker has not taken them): the Z-down gate holds (z_down_feeder_stroke).
        'feederQueued' { [void]$feederSync.queue.Add('stroke') }
        # An unsent Z up from 33 mm: the frame never left, so the nozzle is held at its earlier height (raise not sent), with
        # its busy window long past. Nothing later has superseded it.
        'nozzle3Held' {
            $script:machineState.z_heights["z_3"] = 0; $script:simZ["z_3"] = 3300
            $script:machineState.z_state["z_3"] = @{ cmd_steps = 0; cmd_ms = 0.0; busy_until_ms = 0.0; from_steps = 3300; source = 'commanded'; left = $false; unconfirmed = $true; held_from_steps = 3300; superseded = $false }
        }
        default { throw "unknown setup $name" }
    }
}

# ------------------------------- the cases -------------------------------
# The Z-down gate, the nozzle-down gate of the feeders, conveyor, clamp and rail, through the REAL routes. Each refusal
# must name its code, and nothing may leave this PC (no HEAD or GANTRY frame, and no MOVE).
$gateRows = @(
    @{ name = 'Z down while the gantry moves (/api/head/z)'; setup = 'gantryMoving'; path = '/api/head/z'; query = @{ nozzle = '2'; mm = '5' }; code = 'z_down_gantry_moving'; text = 'Gantry moving - Z down waits' },
    @{ name = 'Z down while the gantry moves (/api/head/z-to)'; setup = 'gantryMoving'; path = '/api/head/z-to'; query = @{ nozzle = '2'; mm = '5' }; code = 'z_down_gantry_moving'; text = 'Gantry moving - Z down waits' },
    @{ name = 'feeder advance with a nozzle at 33 mm'; setup = 'nozzle3Down'; path = '/api/feeder/advance'; query = @{ id = '5' }; code = 'nozzle_down_board'; text = 'Nozzle down: 3 (33 mm)' },
    @{ name = 'conveyor in with a nozzle at 33 mm'; setup = 'nozzle3Down'; path = '/api/conveyor'; query = @{ dir = 'in' }; code = 'nozzle_down_board'; text = 'Nozzle down: 3 (33 mm)' },
    @{ name = 'conveyor out with a nozzle at 33 mm'; setup = 'nozzle3Down'; path = '/api/conveyor'; query = @{ dir = 'out' }; code = 'nozzle_down_board'; text = 'Nozzle down: 3 (33 mm)' },
    @{ name = 'clamp with a nozzle at 33 mm'; setup = 'nozzle3Down'; path = '/api/clamp'; query = @{}; code = 'nozzle_down_board'; text = 'Nozzle down: 3 (33 mm)' },
    @{ name = 'rail with a nozzle at 33 mm'; setup = 'nozzle3Down'; path = '/api/rail'; query = @{ delta_mm = '1' }; code = 'nozzle_down_board'; text = 'Nozzle down: 3 (33 mm)' },
    @{ name = 'feeder advance with a nozzle whose raise was not sent'; setup = 'nozzle3Held'; path = '/api/feeder/advance'; query = @{ id = '5' }; code = 'nozzle_down_board'; text = 'Nozzle down: 3 (raise not sent, last height 33 mm)' },
    @{ name = 'park with a nozzle at 33 mm'; setup = 'nozzle3Down'; path = '/api/park'; query = @{}; code = ''; text = 'Nozzle down: 3 (33 mm)' },
    @{ name = 'Z down under a STOP being carried out (/api/head/z)'; setup = 'stopPending'; path = '/api/head/z'; query = @{ nozzle = '2'; mm = '5' }; code = 'stop_pending'; text = 'A STOP is being carried out' },
    @{ name = 'Z down under a STOP being carried out (/api/head/z-to)'; setup = 'stopPending'; path = '/api/head/z-to'; query = @{ nozzle = '2'; mm = '5' }; code = 'stop_pending'; text = 'A STOP is being carried out' },
    @{ name = 'Z up under a STOP being carried out (/api/head/z, a decision)'; setup = 'stopPending'; path = '/api/head/z'; query = @{ nozzle = '2'; mm = '-1' }; code = 'stop_pending'; text = 'A STOP is being carried out' },
    @{ name = 'Z down while the machine is halted by a STOP (/api/head/z)'; setup = 'stopHalted'; path = '/api/head/z'; query = @{ nozzle = '2'; mm = '5' }; code = 'stop_halted'; text = 'A STOP halted the machine' },
    @{ name = 'Z up while the machine is halted by a STOP (/api/head/z, a decision)'; setup = 'stopHalted'; path = '/api/head/z'; query = @{ nozzle = '2'; mm = '-1' }; code = 'stop_halted'; text = 'A STOP halted the machine' },
    @{ name = 'Z down with a feeder stroke still queued (/api/head/z)'; setup = 'feederQueued'; path = '/api/head/z'; query = @{ nozzle = '2'; mm = '5' }; code = 'z_down_feeder_stroke'; text = 'Feeder stroke still running - Z down waits' }
)
foreach ($row in $gateRows) {
    Set-CaseStart
    Use-Setup $row.setup
    Invoke-Case $row.path $row.query
    $sent = @($script:boardLog.ToArray()).Count + @(Get-Moves).Count
    Check ((Get-AnswerCode) -eq $row.code -and (Get-AnswerError) -like ($row.text + '*') -and $script:answers.Count -eq 1 -and $sent -eq 0) ("refused with its code, nothing sent: " + $row.name + " (" + $row.code + ")")
}

# The same routes with nothing believed down are answered as before: the frame leaves.
Set-CaseStart
Invoke-Case '/api/feeder/advance' @{ id = '5' }
$fr = @(Get-Frames 'GANTRY:015k')
Check ((Get-AnswerError) -eq '' -and $fr.Count -eq 1) "feeder advance with every nozzle up: the stroke's first frame leaves, as before"
Set-CaseStart
Invoke-Case '/api/conveyor' @{ dir = 'in' }
$fr = @(Get-Frames 'GANTRY:102D')
Check ((Get-AnswerError) -eq '' -and $fr.Count -eq 1) "conveyor in with every nozzle up: 102D leaves"
Set-CaseStart
Invoke-Case '/api/rail' @{ delta_mm = '1' }
$fr = @(Get-Frames 'GANTRY:10400B')
Check ((Get-AnswerError) -eq '' -and $fr.Count -eq 1) "rail with every nozzle up: 10400B leaves"

# A Z DOWN is refused while the gantry moves (Move-NozzleZ and the route both), and a Z UP is not refused by that rule.
Set-CaseStart
Use-Setup 'nozzle2At5'; Use-Setup 'gantryMoving'
Invoke-Case '/api/head/z' @{ nozzle = '2'; mm = '-1' }
$letter2 = $nozzleLetters[2].ToUpper()
$up = @(Get-Frames ('HEAD:00100' + $letter2))
Check ((Get-AnswerError) -eq '' -and $up.Count -eq 1) "Z UP 1 mm while the gantry moves: allowed, and the frame leaves"
Set-CaseStart
Use-Setup 'nozzle2At5'; Use-Setup 'gantryMoving'
Invoke-Case '/api/head/z-to' @{ nozzle = '2'; mm = '2' }
Check ((Get-AnswerError) -eq '' -and @(Get-Frames 'HEAD:00300').Count -eq 1) "Z-to UP to 2 mm while the gantry moves: allowed (the nozzle is at 5 mm)"
Set-CaseStart
$gd = Get-NozzleZDownRefusal 5
Check ($null -eq $gd) "Get-NozzleZDownRefusal: a gantry that is idle lets a Z down through; the gate's text is not needed when nothing moves"
Set-CaseStart
Use-Setup 'gantryMoving'
$gd = Get-NozzleZDownRefusal 5
Check ($null -ne $gd -and $gd.code -eq 'z_down_gantry_moving' -and $gd.text -like 'Gantry moving - Z down waits for it to stop*') "Get-NozzleZDownRefusal: a Z down while the gantry moves is refused with z_down_gantry_moving"
Set-CaseStart
$script:controllerConnected = $false
$gd = Get-NozzleZDownRefusal 5
Check ($null -ne $gd -and $gd.code -eq 'z_down_no_gantry_state' -and $gd.text -like 'ZMC not connected*') "Get-NozzleZDownRefusal: no ZMC connection refuses a Z down with z_down_no_gantry_state"
Set-CaseStart
$script:controllerConnected = $false
Check ($null -eq (Get-NozzleZDownRefusal 0) -and $null -eq (Get-NozzleZDownRefusal -5)) "Get-NozzleZDownRefusal: a Z up or no move is never refused by the gantry rule"

# Z up, then a long gantry move at once: refused until the busy window has passed (plan step 13, first case).
Set-CaseStart
$script:machineState.z_heights["z_3"] = 3300; $script:simZ["z_3"] = 3300
$zUp = Move-NozzleZ 3 (-3300)
$zs3 = $machineState.z_state["z_3"]
Check ($zUp -eq "" -and [double]$zs3.busy_until_ms -eq 3600.0 -and [int]$zs3.from_steps -eq 3300 -and $zs3.source -eq 'commanded' -and $zs3.left -eq $true) "a Z up from 33 mm is sent, and its busy window is base 300 ms + 100 ms/mm x 33 mm = 3600 ms, from below clear"
$why = Start-GantryMoveTo 300.0 250.0 0
Check ($null -ne $why -and $why.text -like 'Nozzle down: 3 (moving, 0 mm)*' -and @(Get-Moves).Count -eq 0) "a 50 mm move at 0 ms after the Z up is refused, and no MOVE is sent"
Set-SimTime 3599.0
$why = Start-GantryMoveTo 300.0 250.0 0
Check ($null -ne $why -and @(Get-Moves).Count -eq 0) "... still refused 1 ms before busy_until"
$small = Get-NozzleTravelProblem 1.0
Check ($small -eq "") "... a 1 mm move stays inside the travel allowance while the nozzle is believed down"
Set-SimTime 3600.0
$why = Start-GantryMoveTo 300.0 250.0 0
Check ($null -eq $why -and @(Get-Moves).Count -ge 1) "... and is accepted at busy_until (3600 ms), with its MOVE sent"

# A Z up that starts above clear adds no busy window: a nozzle at 5 mm is not believed down while it moves up.
Set-CaseStart
$script:machineState.z_heights["z_2"] = 500; $script:simZ["z_2"] = 500
$zUp5 = Move-NozzleZ 2 (-500)
Check ($zUp5 -eq "" -and -not (Test-NozzleBelievedDown 2 0.0) -and (Get-NozzleTravelProblem 50.0) -eq "") "a Z up from 5 mm (above clear) opens no busy window: the gantry is not held"

# The 2 mm allowance is a total since a nozzle went below clear: ten 2 mm jogs with a nozzle at 33 mm. The first 2 mm is inside the
# allowance and runs with the nozzle down. The second would take the total past it, so that jog raises the nozzle first (its Z up, the top
# button's, Invoke-RaiseNozzlesForMove) and then runs; the other eight run with every nozzle up. Ten MOVEs leave, with one Z up for nozzle 3.
Set-CaseStart
$script:machineState.z_heights["z_3"] = 3300; $script:simZ["z_3"] = 3300
$jogOk = 0; $jogRefused = 0; $jogOther = 0; $jogMoves = 0; $jogZUp = 0
# Invoke-Case clears the board and MOVE logs per jog, so the Z up frames are counted inside the loop, not after it.
for ($k = 1; $k -le 10; $k++) {
    Invoke-Case '/api/jog' @{ axis = 'x'; mm = '2' }
    $e = Get-AnswerError
    if ($e -eq '') { $jogOk++ } elseif ((Get-AnswerCode) -eq 'raise_still_down' -or (Get-AnswerCode) -eq 'raise_not_sent') { $jogRefused++ } else { $jogOther++ }
    $jogMoves += @(Get-Moves).Count
    $jogZUp += @(Get-RaiseZUpFrames).Count
    Set-SimTime ($script:simNow + 2000.0)
}
Check ($jogOk -eq 10 -and $jogRefused -eq 0 -and $jogOther -eq 0 -and $jogMoves -eq 10 -and $jogZUp -eq 1 -and [int]$script:machineState.z_heights['z_3'] -eq 0) "ten 2 mm jogs with a nozzle at 33 mm: the first runs inside the allowance, the second raises nozzle 3 by its Z up and runs, the other eight run with every nozzle up: ten MOVEs, one Z up"
# The allowance itself, at the function level: a nozzle still down with 2 mm already counted refuses the next 2 mm (Get-NozzleTravelProblem, unchanged).
Set-CaseStart
$script:machineState.z_heights["z_3"] = 3300; $script:simZ["z_3"] = 3300
$script:machineState.gantry_travel_since_clear_mm = 2.0
Check ((Get-NozzleTravelProblem 2.0) -like 'Nozzle down: 3 (33 mm)*more than 2 mm in total*already moved*') "... and the 2 mm allowance itself still refuses the next 2 mm at the function level when 2 mm is already counted (Get-NozzleTravelProblem, unchanged)"
Set-CaseStart
$jogOk = 0; $jogMoves = 0
for ($k = 1; $k -le 10; $k++) {
    Invoke-Case '/api/jog' @{ axis = 'x'; mm = '2' }
    if ((Get-AnswerError) -eq '') { $jogOk++ }
    $jogMoves += @(Get-Moves).Count
    Set-SimTime ($script:simNow + 2000.0)
}
Check ($jogOk -eq 10 -and $jogMoves -eq 10) "ten 2 mm jogs with every nozzle up: all ten run, as before"

# A new down episode starts the count again: the count resets when every nozzle is believed up, not while one is.
Set-CaseStart
$script:machineState.z_heights["z_3"] = 3300; $script:simZ["z_3"] = 3300
Add-GantryTravelSinceClear 2.0
$lim1 = Get-NozzleTravelProblem 1.0
Check ($lim1 -like 'Nozzle down: 3 (33 mm)*in total (2 mm already moved since then)') "a nozzle down with 2 mm counted: a further 1 mm is refused and the text says how much has moved"
$zUp3 = Move-NozzleZ 3 (-3300)
Set-SimTime 4000.0
$bel = Get-ZBeliefStatus
Check ([double]$script:machineState.gantry_travel_since_clear_mm -eq 0.0 -and -not $bel.nozzles[2].believed_down) "the nozzle raised and its busy window over: the belief status resets the count to 0"
Move-NozzleZ 3 3300 | Out-Null
Check ((Get-NozzleTravelProblem 2.0) -eq "" -and [double]$script:machineState.gantry_travel_since_clear_mm -eq 0.0) "a new down episode starts from 0: a 2 mm move is allowed again"

# A Z down that starts above clear and ends above clear is not a down nozzle (no busy window for it).
Set-CaseStart
Move-NozzleZ 2 500 | Out-Null
Check (-not (Test-NozzleBelievedDown 2 0.0) -and (Get-NozzleTravelProblem 50.0) -eq "") "a Z down from 0 to 5 mm (above clear) is not a down nozzle: the gantry is not held"

# The measurement: /api/head/z-timing against the simulated head, which answers after a set delay.
Set-CaseStart
$L2 = $nozzleLetters[2].ToUpper()
Invoke-Case '/api/head/z-timing' @{ nozzle = '2'; mm = '5' }
$zt = $script:machineState.z_timing_last
Check ((Get-AnswerError) -eq '' -and $null -ne $zt -and [bool]$zt.down.sent -and [bool]$zt.up.sent) "a measurement of 5 mm sends a stroke down and a stroke up, and answers with the state"
Check ($null -ne $zt.down.first_after_ms -and [Math]::Abs([double]$zt.down.first_after_ms - 250.0) -le 5.0 -and [bool]$zt.down.matches -and [long]$zt.down.first_pulses -eq 500) "the head's z,500,s after the down stroke is timed at 250 ms (within 5 ms) and equals the commanded 500 pulses"
Check ($null -ne $zt.up.first_after_ms -and [Math]::Abs([double]$zt.up.first_after_ms - 250.0) -le 5.0 -and [bool]$zt.up.matches -and [long]$zt.up.first_pulses -eq 0) "the head's z,0,s after the up stroke is timed at 250 ms (within 5 ms) and equals the commanded 0 pulses"
Check (@(Get-Frames ('HEAD:00-500' + $L2)).Count -eq 1 -and @(Get-Frames ('HEAD:00500' + $L2)).Count -eq 1 -and [int]$script:machineState.z_heights["z_2"] -eq 0) "the two strokes are the two frames, and the nozzle ends where it started (0 pulses)"
Check ($zTimingCfg.base_ms -eq 300.0 -and $zTimingCfg.ms_per_mm -eq 100.0 -and $zTimingCfg.source -eq 'assumed' -and $zTimingCfg.window_ms -eq 3000.0) "the timing model is unchanged by a measurement (300 ms, 100 ms/mm, assumed)"
Check (@($script:journal.ToArray()) -contains 'head.z_timing' -and ([string]$script:machineState.last).Contains('unchanged')) "the measurement is journalled as head.z_timing, and its summary says the model is unchanged"
Check (@($script:busySeen | Where-Object { $_ -eq 'measuring Z timing' }).Count -gt 0 -and $script:busyWhat -eq 'homing') "while it waits, the server serves only STOP (busyWhat 'measuring Z timing'), and the previous busyWhat is restored after"

# The timing is within 5 ms of the simulated delay, for several delays inside the window.
foreach ($d in 40.0, 250.0, 900.0) {
    Set-CaseStart
    $script:headDelayMs = $d
    Invoke-Case '/api/head/z-timing' @{ nozzle = '2'; mm = '5' }
    $zd = $script:machineState.z_timing_last
    $ok = ($null -ne $zd) -and ([Math]::Abs([double]$zd.down.first_after_ms - $d) -le 5.0) -and ([Math]::Abs([double]$zd.up.first_after_ms - $d) -le 5.0)
    Check $ok ("a head that answers after " + $d + " ms: both strokes report that delay within 5 ms")
}

# A report that does not equal the commanded height is said so, and is not an error of the measurement.
Set-CaseStart
$script:pulseSkew = 7
Invoke-Case '/api/head/z-timing' @{ nozzle = '2'; mm = '5' }
$zn = $script:machineState.z_timing_last
Check ((Get-AnswerError) -eq '' -and $null -ne $zn -and -not [bool]$zn.down.matches -and [long]$zn.down.first_pulses -eq 507 -and ([string]$zn.summary).Contains('its size is not the commanded')) "a head that reports 507 for a commanded 500 pulses: the summary says its size is not the commanded one, and nothing is refused"

# No report inside the 3 s window: the stroke says so. The late report then falls into the up stroke's window, and the up
# stroke does not match it: a limit of the timing, recorded in docs/SAFETY-RESIDUALS.md (step 13).
Set-CaseStart
$script:headDelayMs = 4000.0
Invoke-Case '/api/head/z-timing' @{ nozzle = '2'; mm = '5' }
$zl = $script:machineState.z_timing_last
Check ($null -ne $zl -and $null -eq $zl.down.first_after_ms -and ([string]$zl.summary).Contains('no head report in 3 s')) "no head report within the 3 s window: the down stroke says so"
Check ($null -ne $zl -and -not [bool]$zl.up.matches) "the late report of the down stroke is taken by the up stroke, which does not match it (a recorded limit)"

# A STOP served during the down stroke ends the measurement: no up stroke is sent, and the answer is the state.
Set-CaseStart
$script:stopAtMs = 100.0
Invoke-Case '/api/head/z-timing' @{ nozzle = '2'; mm = '5' }
$zs1 = @(Get-Frames ('HEAD:00-500' + $L2)).Count
$zs2 = @(Get-Frames ('HEAD:00500' + $L2)).Count
Check ((Get-AnswerError) -eq '' -and $script:answers.Count -eq 1 -and $zs1 -eq 1 -and $zs2 -eq 0 -and $null -eq $script:machineState.z_timing_last) "a STOP during the down stroke: no up stroke is sent, the answer is the state, and no measurement is recorded"

# The Z frame that did not leave: the measurement is refused with z_timing_not_sent and nothing is timed.
Set-CaseStart
$script:zFail = $true
Invoke-Case '/api/head/z-timing' @{ nozzle = '2'; mm = '5' }
Check ((Get-AnswerCode) -eq 'z_timing_not_sent' -and @(Get-Frames 'HEAD:').Count -eq 1 -and $null -eq $script:machineState.z_timing_last) "a Z frame that did not leave this PC: refused with z_timing_not_sent, no up stroke, nothing timed"

# The measurement's own refusals: each is refused with its code, and no frame leaves.
$timingRows = @(
    @{ name = 'nozzle 13 is not fitted'; setup = 'none'; query = @{ nozzle = '13'; mm = '5' }; code = 'z_timing_nozzle' },
    @{ name = 'depth 0'; setup = 'none'; query = @{ nozzle = '2'; mm = '0' }; code = 'z_timing_depth' },
    @{ name = 'depth 43 mm (above the 42 mm limit)'; setup = 'none'; query = @{ nozzle = '2'; mm = '43' }; code = 'z_timing_depth' },
    @{ name = 'depth not a number'; setup = 'none'; query = @{ nozzle = '2'; mm = 'abc' }; code = 'z_timing_depth' },
    @{ name = 'depth not deeper than the nozzle (5 mm at 5 mm)'; setup = 'nozzle2At5'; query = @{ nozzle = '2'; mm = '5' }; code = 'z_timing_depth' },
    @{ name = 'nozzle not homed'; setup = 'notHomed'; query = @{ nozzle = '2'; mm = '5' }; code = 'z_timing_not_homed' },
    @{ name = 'the reports are not heard'; setup = 'notHeard'; query = @{ nozzle = '2'; mm = '5' }; code = 'z_timing_not_heard' },
    @{ name = 'the gantry is moving'; setup = 'gantryMoving'; query = @{ nozzle = '2'; mm = '5' }; code = 'z_timing_gantry_busy' },
    @{ name = 'a STOP is pending'; setup = 'stopPending'; query = @{ nozzle = '2'; mm = '5' }; code = 'stop_pending' },
    @{ name = 'the machine is halted by a STOP'; setup = 'stopHalted'; query = @{ nozzle = '2'; mm = '5' }; code = 'stop_halted' }
)
foreach ($row in $timingRows) {
    Set-CaseStart
    Use-Setup $row.setup
    Invoke-Case '/api/head/z-timing' $row.query
    $sentT = @($script:boardLog.ToArray()).Count + @(Get-Moves).Count
    Check ((Get-AnswerCode) -eq $row.code -and (Get-AnswerError) -ne '' -and $sentT -eq 0 -and $null -eq $script:machineState.z_timing_last) ("z-timing refused with its code, nothing sent: " + $row.name + " (" + $row.code + ")")
}

# The depth's text is read in the invariant culture, under fa-IR as anywhere: 2.5 is a depth, and the Persian decimal sign is not.
Set-CaseStart
$depthOk = Get-ZTimingRefusal 2 '2.5'
$depthPersian = Get-ZTimingRefusal 2 ('2' + [char]0x066B + '5')
Check ($null -eq $depthOk -and $null -ne $depthPersian -and $depthPersian.code -eq 'z_timing_depth') "the depth is read with the invariant culture under fa-IR: '2.5' is accepted, and a depth written with the Persian decimal sign is refused"

# The belief for the status answer: labelled as a timed belief, with the timing model's source, and each nozzle's row.
Set-CaseStart
Use-Setup 'nozzle3Down'
$bel = Get-ZBeliefStatus
Check ($bel.label -eq 'timed belief (assumed)' -and $bel.text -eq 'Z: timed belief (assumed)' -and $bel.source -eq 'commanded' -and $bel.timing_source -eq 'assumed') "the Z belief reads 'Z: timed belief (assumed)', source commanded, and the timing model's source is assumed"
Check ([int]$bel.nozzles[2].cmd_steps -eq 3300 -and [bool]$bel.nozzles[2].believed_down -and -not [bool]$bel.nozzles[0].believed_down) "the belief rows carry each nozzle's commanded steps and whether it is believed down"
Check ($bodies['/api/status'].Contains('Get-ZBeliefStatus') -and $bodies['/api/status'].Contains('z_belief')) "/api/status answers with the Z belief (Get-ZBeliefStatus)"

# ------------------------------- plan step 13, review of 2026-10-21: the unsent move, the feeder queue, the STOP gate, the sign -------------------------------
# An unsent Z up (its frame never left) holds the nozzle at its earlier height. The hold has no time limit: a time window would
# let the gantry move again while the nozzle may still be down. Its busy window is 3600 ms, so 10000 ms is long past it.
Set-CaseStart
Use-Setup 'nozzle3Down'
$L3 = $nozzleLetters[3].ToUpper()
$script:headFail = @('003300' + $L3)
Invoke-Case '/api/head/z' @{ nozzle = '3'; mm = '-33' }
Check ((Get-AnswerError) -eq '' -and @(Get-Frames ('HEAD:003300' + $L3)).Count -eq 1 -and -not [bool]$script:machineState.z_state['z_3'].left) "an unsent Z up from 33 mm: its frame is recorded as not left, and the nozzle is held (the route's answer is unchanged)"
Set-SimTime 10000.0
Invoke-Case '/api/feeder/advance' @{ id = '5' }
Check ((Get-AnswerCode) -eq 'nozzle_down_board' -and (Get-AnswerError) -like 'Nozzle down: 3 (raise not sent, last height 33 mm)*' -and @(Get-Frames 'GANTRY:015k').Count -eq 0) "... 10 s later the feeder is still refused: the hold has no time limit (raise not sent, last height 33 mm)"
Invoke-Case '/api/head/z-zero-here' @{}
Check ((Get-AnswerError) -eq '' -and [bool]$script:machineState.z_state['z_3'].superseded) "the operator's zero supersedes that hold (z_state superseded)"
Invoke-Case '/api/feeder/advance' @{ id = '5' }
Check ((Get-AnswerError) -eq '' -and @(Get-Frames 'GANTRY:015k').Count -eq 1) "... after the zero, at 10 s: the feeder runs, and the nozzle is no longer held"

# A later sent move does not lift the hold (review of 2026-10-21, blocking). An unsent Z up from 33 mm leaves the lift at 33 mm;
# a sent 1 mm Z down then reads 1 mm in the belief. The nozzle is still held at 33 mm: the feeder and the gantry stay refused
# until the operator's zero or a head reset, and the travel check refuses too.
Set-CaseStart
Use-Setup 'nozzle3Down'
$script:headFail = @('003300' + $L3)
Invoke-Case '/api/head/z' @{ nozzle = '3'; mm = '-33' }
$script:headFail = @()
Invoke-Case '/api/head/z' @{ nozzle = '3'; mm = '1' }
$zl = $script:machineState.z_state['z_3']
Check ((Get-AnswerError) -eq '' -and @(Get-Frames ('HEAD:00-100' + $L3)).Count -eq 1 -and [int]$script:machineState.z_heights['z_3'] -eq 100 -and [bool]$zl.left -and [bool]$zl.unconfirmed -and [int]$zl.held_from_steps -eq 3300) "an unsent Z up from 33 mm, then a sent 1 mm Z down: the down leaves and reads 1 mm, and the record keeps the unconfirmed hold from 33 mm"
Set-SimTime 10000.0
Invoke-Case '/api/feeder/advance' @{ id = '5' }
Check ((Get-AnswerCode) -eq 'nozzle_down_board' -and (Get-AnswerError) -like 'Nozzle down: 3 (raise not sent, last height 33 mm)*') "... 10 s later the feeder is still refused: the nozzle is held at 33 mm, not at the 1 mm the belief now reads"
Check ((Get-NozzleTravelProblem 50.0) -like 'Nozzle down: 3 (raise not sent, last height 33 mm)*') "... and a 50 mm gantry move is refused on the same hold"
Invoke-Case '/api/head/z-zero-here' @{}
Invoke-Case '/api/feeder/advance' @{ id = '5' }
Check ((Get-AnswerError) -eq '' -and @(Get-Frames 'GANTRY:015k').Count -eq 1) "... the operator's zero supersedes that hold, and the feeder runs"

# The zero does not shorten the busy window of the move it supersedes: at once after it, the feeder is refused as moving.
Set-CaseStart
Use-Setup 'nozzle3Down'
$script:headFail = @('003300' + $L3)
Invoke-Case '/api/head/z' @{ nozzle = '3'; mm = '-33' }
Invoke-Case '/api/head/z-zero-here' @{}
Invoke-Case '/api/feeder/advance' @{ id = '5' }
Check ((Get-AnswerCode) -eq 'nozzle_down_board' -and (Get-AnswerError) -like 'Nozzle down: 3 (moving, 0 mm)*') "a zero at once after an unsent Z up: the feeder is still refused as moving (its busy window is kept), not as raise not sent"

# The Z-down gate with a feeder stroke still queued: a Z down waits (z_down_feeder_stroke); a Z up is not held by it.
Set-CaseStart
Use-Setup 'nozzle2At5'; Use-Setup 'feederQueued'
Invoke-Case '/api/head/z' @{ nozzle = '2'; mm = '-1' }
Check ((Get-AnswerError) -eq '' -and @(Get-Frames ('HEAD:00100' + $nozzleLetters[2].ToUpper())).Count -eq 1) "Z UP 1 mm with a feeder stroke still queued: allowed, and the frame leaves"
Set-CaseStart
Use-Setup 'feederQueued'
$feederSync.queue.Clear()
Invoke-Case '/api/head/z' @{ nozzle = '2'; mm = '5' }
Check ((Get-AnswerError) -eq '' -and @(Get-Frames ('HEAD:00-500' + $nozzleLetters[2].ToUpper())).Count -eq 1) "Z down 5 mm with the feeder queue empty: runs, as before"

# A STOP accepted as the down stroke's frame leaves: the up stroke is refused by the STOP gate, no up frame is sent, and the
# measurement answers with the state (a stop does not raise Z). The harness serves the STOP at the frame, not at a time.
Set-CaseStart
$script:stopAfterZFrame = $true
Invoke-Case '/api/head/z-timing' @{ nozzle = '2'; mm = '5' }
Check ((Get-AnswerError) -eq '' -and $script:answers.Count -eq 1 -and @(Get-Frames ('HEAD:00-500' + $L2)).Count -eq 1 -and @(Get-Frames ('HEAD:00500' + $L2)).Count -eq 0 -and $null -eq $script:machineState.z_timing_last) "a STOP accepted as the down stroke's frame leaves: no up frame is sent, the answer is the state, and nothing is recorded"

# A head that reports the opposite sign: the SIZE matches, the sign is not checked, and the summary says so (the convention is unverified).
Set-CaseStart
$script:reportSign = -1
Invoke-Case '/api/head/z-timing' @{ nozzle = '2'; mm = '5' }
$zsg = $script:machineState.z_timing_last
Check ($null -ne $zsg -and [bool]$zsg.down.matches -and [bool]$zsg.up.matches -and [long]$zsg.down.first_pulses -eq -500 -and ([string]$zsg.summary).Contains('The sign of the head board')) "a head that reports the opposite sign (-500 for 500 pulses): the size matches, the sign is not checked, and the summary says so"

# The travel of a diagonal is its Euclidean length: 2 mm by 2 mm is 2.83 mm, which a nozzle down refuses where a 2 mm move is allowed.
$diag = Get-GantryMoveLengthMm 2.0 2.0
Check ([Math]::Abs($diag - 2.8284271) -lt 0.0001 -and [Math]::Abs((Get-GantryMoveLengthMm -3.0 4.0) - 5.0) -lt 0.0001) "Get-GantryMoveLengthMm: a 2 mm by 2 mm diagonal is 2.83 mm of travel, and a 3 by 4 move is 5 mm"
Set-CaseStart
$script:machineState.z_heights["z_3"] = 3300; $script:simZ["z_3"] = 3300
Check ((Get-NozzleTravelProblem $diag) -like 'Nozzle down: 3 (33 mm)*' -and (Get-NozzleTravelProblem 2.0) -eq "") "with a nozzle down, a 2 mm diagonal (2.83 mm of travel) is refused, and a 2 mm straight move is allowed"

# ------------------------------- raise before a move (plan step 22; the top button, owner's decision of 2026-10-24) -------------------------------
# A manual jog or move that a nozzle believed down blocks raises it to its believed top first (Invoke-RaiseNozzlesForMove): the same Z UP the
# top button sends, and no head reset. The cases: (a) the Z up is sent for nozzle 3 and the move runs; (b, b2) a vacuum believed on, refused
# with nothing sent; (c) the Z frame does not leave this PC: raise_not_sent, no MOVE; (d) the nozzle stays believed down after its move:
# raise_still_down; (e, e2) /api/moveto; (f) the cycle's call, without the switch; (f2) a STOP accepted as the Z frame leaves; (g, g2) a STOP
# before any frame; (h) nothing down, so no frame at all.
Set-CaseStart
Use-Setup 'nozzle3Down'
Invoke-Case '/api/jog' @{ axis = 'x'; mm = '10' }
$c = Get-ResetFrameCounts
$up = @(Get-RaiseZUpFrames)
Check ((Get-AnswerError) -eq '' -and (Get-AnswerCode) -eq '' -and $script:answers.Count -eq 1 -and $up.Count -eq 1 -and [Math]::Abs([int]([regex]::Match($up[0], '^HEAD:00(-?[0-9]+)').Groups[1].Value)) -eq 3300 -and $c.w101 -eq 0 -and $c.params -eq 0 -and @(Get-Moves).Count -eq 1 -and [int]$script:machineState.z_heights['z_3'] -eq 0) "(a) a jog of 10 mm with nozzle 3 at 33 mm and no vacuum: nozzle 3 is sent its Z up of 3300 steps and nothing else of the head (no 101w, no parameter frame), and the MOVE runs"

Set-CaseStart
Use-Setup 'nozzle3Down'
$script:machineState.valves['v_3'] = $true
Invoke-Case '/api/jog' @{ axis = 'x'; mm = '10' }
$c = Get-ResetFrameCounts
Check ((Get-AnswerCode) -eq 'raise_would_drop_part' -and (Get-AnswerError) -like 'Nozzle down: 3 (33 mm)*vacuum is believed on (nozzle 3)*' -and $c.head -eq 0 -and @(Get-Moves).Count -eq 0) "(b) ... with the vacuum of nozzle 3 believed on: refused raise_would_drop_part, and no head frame and no MOVE leave"

Set-CaseStart
Use-Setup 'nozzle3Down'
$script:machineState.valves['v_5'] = $true
Invoke-Case '/api/jog' @{ axis = 'x'; mm = '10' }
$c = Get-ResetFrameCounts
Check ((Get-AnswerCode) -eq 'raise_would_drop_part' -and (Get-AnswerError) -like '*vacuum is believed on (nozzle 5)*' -and $c.head -eq 0 -and @(Get-Moves).Count -eq 0) "(b2) ... with the vacuum of nozzle 5 (not the one down) believed on: refused the same way, and nothing leaves"

Set-CaseStart
Use-Setup 'nozzle3Down'
$script:zFail = $true
Invoke-Case '/api/jog' @{ axis = 'x'; mm = '10' }
$script:zFail = $false
Check ((Get-AnswerCode) -eq 'raise_not_sent' -and (Get-AnswerError) -like '*did not leave this PC*' -and @(Get-Moves).Count -eq 0) "(c) the Z up for nozzle 3 does not leave this PC: refused raise_not_sent, and no MOVE leaves"

Set-CaseStart
Use-Setup 'nozzle3Down'
$origMoveNozzleZ = ${function:Move-NozzleZ}
function Move-NozzleZ([int]$noz, [int]$steps) {
    # The nozzle is sent up, but its busy window never ends: it is still believed down after the raise.
    $script:machineState.z_state["z_$noz"] = @{ left = $true; busy_until_ms = 1e12; from_steps = 3300 }
    $script:machineState.z_heights["z_$noz"] = 0
    return ""
}
Invoke-Case '/api/jog' @{ axis = 'x'; mm = '10' }
${function:Move-NozzleZ} = $origMoveNozzleZ
Check ((Get-AnswerCode) -eq 'raise_still_down' -and (Get-AnswerError) -like 'Nozzle down: 3 (moving, 0 mm)*still believed down*' -and @(Get-Moves).Count -eq 0) "(d) the Z up is sent but nozzle 3 is still believed down after its window: refused raise_still_down, and no MOVE leaves"

Set-CaseStart
Use-Setup 'nozzle3Down'
Invoke-Case '/api/moveto' @{ x = '300'; y = '250' }
$c = Get-ResetFrameCounts
$up = @(Get-RaiseZUpFrames)
Check ((Get-AnswerError) -eq '' -and (Get-AnswerCode) -eq '' -and $up.Count -eq 1 -and $c.w101 -eq 0 -and @(Get-Moves).Count -ge 1 -and [int]$script:machineState.z_heights['z_3'] -eq 0) "(e) /api/moveto with nozzle 3 at 33 mm and no vacuum: its Z up is sent, no 101w, and the move runs with nozzle 3 at 0"

Set-CaseStart
Use-Setup 'nozzle3Down'
$script:zFail = $true
Invoke-Case '/api/moveto' @{ x = '300'; y = '250' }
$script:zFail = $false
Check ((Get-AnswerCode) -eq 'raise_not_sent' -and @(Get-Moves).Count -eq 0) "(e2) /api/moveto with nozzle 3 at 33 mm and its Z up not leaving: refused raise_not_sent, and no MOVE leaves"

Set-CaseStart
Use-Setup 'nozzle3Down'
$why = Start-GantryMoveTo 300.0 250.0 0
$c = Get-ResetFrameCounts
Check ($null -ne $why -and [string]$why.text -eq 'Nozzle down: 3 (33 mm) - raise it before moving the gantry more than 2 mm' -and $c.head -eq 0 -and @(Get-Moves).Count -eq 0) "(f) Start-GantryMoveTo without the switch (the cycle's call) with nozzle 3 at 33 mm: the travel refusal stands, its text unchanged, and nothing is sent to the head or the ZMC"

Set-CaseStart
Use-Setup 'nozzle3Down'
$script:stopAfterZFrame = $true
Invoke-Case '/api/jog' @{ axis = 'x'; mm = '10' }
$script:stopAfterZFrame = $false
Check (@('stop_pending', 'stop_halted') -contains (Get-AnswerCode) -and (Get-AnswerError) -like 'A STOP arrived during the raise of nozzle 3*' -and @(Get-Moves).Count -eq 0) "(f2) a STOP accepted as nozzle 3's Z up leaves: the raise reports the STOP (its own code), and no MOVE leaves"

# (f3) the wait is cut short by a STOP while nozzle 3's busy window is still open (33 mm: 3600 ms): the answer is the STOP, not
# raise_still_down, which would send the operator to the head reset for a nozzle that is only mid-move.
Set-CaseStart
Use-Setup 'nozzle3Down'
$script:stopAfterZFrame = $true
$script:stopAtMs = 1000.0
Invoke-Case '/api/jog' @{ axis = 'x'; mm = '10' }
$script:stopAfterZFrame = $false
$script:stopAtMs = -1.0
Check ((Get-AnswerCode) -eq 'stop_pending' -and (Get-AnswerError) -like 'A STOP arrived during the raise of nozzle 3*' -and @(Get-Moves).Count -eq 0) "(f3) a STOP that cuts the raise's wait short while nozzle 3 is still in its busy window: the raise reports the STOP (stop_pending), not raise_still_down, and no MOVE leaves"

Set-CaseStart
Use-Setup 'nozzle3Down'
Use-Setup 'stopPending'
Invoke-Case '/api/jog' @{ axis = 'x'; mm = '10' }
$c = Get-ResetFrameCounts
Check ((Get-AnswerCode) -eq 'stop_pending' -and $c.head -eq 0 -and @(Get-Frames 'GANTRY:').Count -eq 0 -and @(Get-Moves).Count -eq 0) "(g) a STOP being carried out, nozzle 3 down: the jog is refused stop_pending before any frame, and no Z up leaves"

Set-CaseStart
Use-Setup 'nozzle3Down'
Use-Setup 'stopHalted'
Invoke-Case '/api/jog' @{ axis = 'x'; mm = '10' }
$c = Get-ResetFrameCounts
Check ((Get-AnswerCode) -eq 'stop_halted' -and $c.head -eq 0 -and @(Get-Moves).Count -eq 0) "(g2) the machine halted by a STOP, nozzle 3 down: the jog is refused stop_halted before any frame, and no Z up leaves"

Set-CaseStart
Invoke-Case '/api/jog' @{ axis = 'x'; mm = '10' }
$c = Get-ResetFrameCounts
Check ((Get-AnswerError) -eq '' -and $c.head -eq 0 -and @(Get-Moves).Count -eq 1) "(h) a jog of 10 mm with every nozzle up runs as before: no frame for the head, and one MOVE"

# Every new refusal's code is in the server, and has a Persian sentence in the page's code table (REFUSAL_CODE_FA).
$newCodes = 'z_down_gantry_moving', 'z_down_no_gantry_state', 'z_down_feeder_stroke', 'nozzle_down_board', 'z_timing_nozzle', 'z_timing_not_homed', 'z_timing_depth', 'z_timing_not_heard', 'z_timing_gantry_busy', 'z_timing_not_sent'
$serverPath = (Resolve-Path $Server).Path
$serverText = [System.IO.File]::ReadAllText($serverPath, [System.Text.Encoding]::UTF8)
$pageText = [System.IO.File]::ReadAllText((Join-Path (Split-Path -Parent $serverPath) 'webui/index.html'), [System.Text.Encoding]::UTF8)
foreach ($code in $newCodes) {
    $inServer = $serverText.Contains('"' + $code + '"')
    $inPage = [regex]::IsMatch($pageText, '(?m)^\s*' + $code + '\s*:\s*''[^'']*[\u0600-\u06FF]')
    Check ($inServer -and $inPage) ("the refusal code " + $code + " is in the server, and the page has a Persian sentence for it")
}
Check ($pageText.Contains('باور Z بر پایهٔ فرمان') -and $pageText.Contains('z_belief')) "the page labels the Z belief in Persian (باور Z بر پایهٔ فرمان) from the server's z_belief"

"failures: $fails"
if ($fails -gt 0) { exit 1 }
