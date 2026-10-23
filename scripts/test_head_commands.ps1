# Offline test of the head and lamp commands as routes (production-cycle plan step 12): /api/head/r, /api/head/valve,
# /api/head/all-valves, /api/head/purge, /api/camera/light, /api/nozzle/rotate-deg, /api/nozzle/align-component and
# /api/moveto, with the top-level actuators they now call (Set-NozzleVacuum, Move-NozzleR, Set-Lamp, Invoke-PurgePulse,
# Start-BlowPair, End-BlowPair, Start-GantryMoveTo and their gates).
#
# GOLDEN: the first group of cases is what the routes did at HEAD (23e5263 and its successors up to plan step 11, commit
# 7d8f50d). Their expectations below were produced by running this same file with -WriteGolden against a copy of HEAD
# (`git archive HEAD`), and each one is a canonical line of what the route sent, changed and answered. The routes must
# still produce exactly those lines, except where the second group says the behaviour is new.
#
# NEW BEHAVIOUR: the second group states what step 12 changed, and only that: a frame that did not leave this PC is now
# refused (the vacuum, the R rotation, a lamp, and a purge whose vacuum-off frame did not leave), and a blow frame that did not
# leave is said in the route's last line (HEAD said "Purge sent" whatever the frames did); a STOP pending or a
# machine halted by a STOP refuses every output that switches on and every motion, and never a close; the purge's blow
# is not opened when its vacuum-off frame did not leave; a blow pair a STOP left open is closed by the stop core. Also new
# (review of 2026-10-21): a STOP that closes a blow between its registration and its opening frame is closed again; and
# Start-BlowPair, Move-NozzleR and Send-VacuumFrame refuse on their own under a STOP, while End-BlowPair and a vacuum CLOSE
# still go. The journal's vacuum count is made by the route or by Set-NozzleVacuum, never by Send-VacuumFrame.
#
#   pwsh -NoProfile -File scripts/test_head_commands.ps1
#   pwsh -NoProfile -File scripts/test_head_commands.ps1 -Server <a HEAD copy> -WriteGolden   (to regenerate the table)
#
# It parses webui-server.ps1 and takes the REAL route bodies (Get-Body, as scripts/test_board_send.ps1 does) and the REAL
# nested Send-Refusal, Test-Armed, Test-HeadReachable and Test-GantryReady, with ALL the top-level functions, the real
# configuration and the real stop core. Replaced: the two UDP links (recorders), the ports and the head's ping (stubs),
# Send-Json (records the answer), the clock and Start-Sleep (simulated), the journal (recorder), the purge's waits
# (Wait-SlicesServingStop, scripted), Sync-Hardware-State (no-op; its ZMC reads are not part of a route's answer), and
# the ZMC (ZmcHardware below, behind the real Zmc-Exec). Nothing opens a socket or reaches an address.
#
# WARNING None of this is a safety function. A green run proves that the server's code does what the cases say against
# stand-ins: the vendor boards acknowledge nothing, so "sent" means that a frame left this PC's socket, and nothing more.
# The standing residuals are unchanged: the E-stop is single-channel and needs a person, and it is the only stop known to
# reach all three controllers; there is no external device monitoring (EDM) and no guard interlock; no controller or
# drive enforces a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is undetected; the
# vendor boards acknowledge nothing, so a Z height is a belief; and no software stop is proven to reach the head board's Z
# lifts (the effect of 106r is unproven). The rc semantics of MOVE on the real ZMC are not verified here.
param([string]$Server = (Join-Path $PSScriptRoot "../webui-server.ps1"), [switch]$WriteGolden)
$ErrorActionPreference = 'Stop'
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $Server).Path, [ref]$tokens, [ref]$errs)
$top = $ast.EndBlock.Statements
$AssignAst = [System.Management.Automation.Language.AssignmentStatementAst]
$FuncAst = [System.Management.Automation.Language.FunctionDefinitionAst]
$IfAst = [System.Management.Automation.Language.IfStatementAst]

$defs = ($top | Where-Object { $_ -is $FuncAst } | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$stateNames = 'cal', 'gantryCfg', 'homingCfg', 'headCfg', 'motionCfg', 'motionLevels', 'motionLimits', 'axisAlarmMask', 'nozzleLetters', 'stopOrder'
$stateAsts = @($top | Where-Object { $_ -is $AssignAst -and $stateNames -contains $_.Left.VariablePath.UserPath })
$state = ($stateAsts | ForEach-Object { $_.Extent.Text }) -join "`n`n"
$loopNames = 'Send-Refusal', 'Test-Armed', 'Test-HeadReachable', 'Test-GantryReady'
$loopFns = @($ast.FindAll({ param($n) $n -is $FuncAst -and $loopNames -contains $n.Name }, $true))

function Get-Body([string]$path) {
    $if = $ast.FindAll({ param($x) $x -is $IfAst -and $x.Clauses[0].Item1.Extent.Text -eq ('$urlPath -eq "' + $path + '"') }, $true) | Select-Object -First 1
    if ($null -eq $if) { throw "route $path not found" }
    $t = $if.Clauses[0].Item2.Extent.Text
    return $t.Substring(1, $t.Length - 2)
}
$routes = '/api/head/r', '/api/head/valve', '/api/head/all-valves', '/api/head/purge', '/api/camera/light', '/api/nozzle/rotate-deg', '/api/nozzle/align-component', '/api/moveto', '/api/jog'
$bodies = @{}
foreach ($p in $routes) { $bodies[$p] = Get-Body $p }

$fails = 0
function Check([bool]$ok, [string]$what) {
    if ($ok) { "PASS $what" } else { "FAIL $what"; $script:fails++ }
}
Check ($errs.Count -eq 0 -and $loopFns.Count -eq 4 -and @($routes | Where-Object { $null -eq $bodies[$_] -or $bodies[$_].Length -lt 10 }).Count -eq 0) "found the server's $($routes.Count) routes and its nested Send-Refusal, Test-Armed, Test-HeadReachable and Test-GantryReady"
if ($fails -gt 0) { exit 1 }

# ------------------------------- the controller stand-in (as scripts/test_motion_primitives.ps1) -------------------------------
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
$script:slices = New-Object System.Collections.ArrayList
$script:answers = New-Object System.Collections.ArrayList
$script:headFail = @()
$script:gantryFail = @()
$script:headProblem = ""
$script:gantryPortProblem = ""
$script:headPortProblem = ""
$script:sliceStopAt = 0
$script:sliceCalls = 0
$script:sliceHook = $null
$script:syncs = New-Object System.Collections.ArrayList
$script:switchHome = $false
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
function Start-Sleep { param([int]$Milliseconds = 0, [int]$Seconds = 0) ; $script:simNow += [double]$Milliseconds + 1000.0 * [double]$Seconds; [ZmcHardware]::Now = $script:simNow }
function Write-Journal([string]$kind, [string]$msg = "", $data = $null, [string]$subj = "") { [void]$script:journal.Add($kind) }
function Add-JournalCount([string]$item, [string]$metric, [double]$n = 1) { [void]$script:counts.Add($item + "|" + $metric) }
function Send-Json($obj) { [void]$script:answers.Add($obj); $script:answer = $obj }
function Send-Head-Udp([string]$cmd) {
    # A test hook that runs once, just before the frame named by $script:headHookOn leaves: it stands for a STOP the second
    # door carries out at that moment (it runs its own frames before the frame that was being sent).
    if ($null -ne $script:headHook -and $cmd -eq $script:headHookOn) { $hook = $script:headHook; $script:headHook = $null; & $hook }
    [void]$script:boardLog.Add("HEAD:" + $cmd)
    if ($script:headFail -contains $cmd) { return $false }
    return $true
}
function Send-Gantry-Udp([string]$cmd) {
    [void]$script:boardLog.Add("GANTRY:" + $cmd)
    if ($script:gantryFail -contains $cmd) { return $false }
    return $true
}
function Get-HeadBoardProblem { return [string]$script:headProblem }
function Get-BoardPortProblem([string]$ip) { if ($ip -eq $HeadIp) { return [string]$script:headPortProblem }; return [string]$script:gantryPortProblem }
function Test-SwitchHomeAvailable { return [bool]$script:switchHome }
function Sync-Hardware-State { [void]$script:syncs.Add("sync") }
function Wait-SlicesServingStop([int]$ms) {
    [void]$script:slices.Add([string]$ms)
    $script:sliceCalls++
    # A test hook that runs at each slice-wait, with the number of the wait (1 is the purge's gap): it stands for a STOP that
    # the second door accepts, or a halt, at that moment.
    if ($null -ne $script:sliceHook) { & $script:sliceHook $script:sliceCalls }
    return ($script:sliceStopAt -gt 0 -and $script:sliceCalls -eq $script:sliceStopAt)
}
function Get-ZLogStamp { return $null }
function Add-ZLogCommand { }
function Write-TickFault($err, [string]$where) { }

function New-CaseMachine {
    $z = @{}
    for ($n = 1; $n -le 12; $n++) { $z["z_$n"] = 0 }
    return @{ armed = $true; armed_by = "test"; gantry_enabled = $true; datum_set = $true; datum_source = "switch_home"; z_heights = $z; z_homed = $true; z_unhomed = @(); head_needs_reset = $false; head_restarted_at = ""; last = ""; x = -0.0; y = 0.0; valves = @{}; rotations = @{}; r_steps = @{}; lights = @{ upper = $false; lower = $false } }
}
# A fixed start: the gantry's counters at X 300.000 mm, Y 200.000 mm (DPOS -150000, 100000), so the soft limits and the
# travel check hold and a move to (300, 200) is a zero move.
function Set-CaseStart {
    [ZmcHardware]::Reset()
    [ZmcHardware]::Pos[0] = -150000; [ZmcHardware]::Pos[1] = 100000
    $script:simNow = 0.0
    $script:machineState = New-CaseMachine
    $script:machineState.x = 300.0
    $script:machineState.y = 200.0
    $script:machineState.valves["v_5"] = $false
    $script:machineState.valves["v_3"] = $false
    $script:machineState.valves["v_1"] = $false
    $script:machineState.valves["v_2"] = $false
    $script:machineState.valves["v_4"] = $false
    $script:machineState.rotations["r_2"] = 0.0; $script:machineState.rotations["r_3"] = 0.0; $script:machineState.rotations["r_4"] = 0.0
    $script:machineState.r_steps["r_2"] = 0; $script:machineState.r_steps["r_3"] = 0; $script:machineState.r_steps["r_4"] = 0
    $script:boardLog.Clear(); $script:journal.Clear(); $script:counts.Clear(); $script:slices.Clear(); $script:answers.Clear()
    # The gantry's read-back state is per case too (production-cycle plan step 12): a move awaited by one case is not awaited by the next.
    $script:gantryTarget = $null; $script:gantryLastOutcome = $null; $script:gantryOffTarget = $null; $script:axisWriteRefusal = $null
    $script:syncs.Clear(); $script:sliceHook = $null
    $script:headFail = @(); $script:gantryFail = @()
    $script:headProblem = ""; $script:gantryPortProblem = ""; $script:headPortProblem = ""
    $script:sliceStopAt = 0; $script:sliceCalls = 0; $script:switchHome = $false
    $script:headHook = $null; $script:headHookOn = ""
    $feederSync.halt = $false
    $stopSync.halt = $false; $stopSync.requested = [long]0; $stopSync.handled = [long]0
    $script:blowOpen.Clear()
    # $script: on purpose: these functions assign it, and the server's functions read the script-scope variable.
    $script:controllerConnected = $true
    $script:answer = $null
}
# One route as the loop runs it: the body in a foreach, so its `continue` ends it, with the request's query.
function Invoke-Case([string]$path, [hashtable]$query) {
    $script:request = [pscustomobject]@{ QueryString = $query; Headers = @{} }
    $script:answer = $null
    $script:answers.Clear()
    $script:boardLog.Clear(); $script:journal.Clear(); $script:counts.Clear(); $script:slices.Clear()
    [ZmcHardware]::Log.Clear()
    $null = @(foreach ($once in 1) { . ([scriptblock]::Create($bodies[$path])) })
}
# The canonical line of a case: what it sent (boards, then the ZMC's MOVEs), how many answers it gave and what they said,
# what it changed (the last line, the valves, the rotations, the lights, the blow pairs and the position) and what it
# counted and waited for.
function Get-Canon {
    $err = ''; $code = ''
    if ($script:answers.Count -gt 0) {
        $ans = $script:answers[0]
        if ($ans -is [hashtable] -and $ans.ContainsKey('error')) { $err = [string]$ans['error'] }
        if ($ans -is [hashtable] -and $ans.ContainsKey('code')) { $code = [string]$ans['code'] }
    }
    $moves = @([ZmcHardware]::Log.ToArray() | Where-Object { $_ -like 'MOVE(*' })
    $valves = @($script:machineState.valves.Keys | Sort-Object | ForEach-Object { $_ + "=" + [string]$script:machineState.valves[$_] }) -join ';'
    $rots = @($script:machineState.rotations.Keys | Sort-Object | ForEach-Object { $_ + "=" + [string]$script:machineState.rotations[$_] }) -join ';'
    $rsteps = @($script:machineState.r_steps.Keys | Sort-Object | ForEach-Object { $_ + "=" + [string]$script:machineState.r_steps[$_] }) -join ';'
    $lights = "upper=" + [string]$script:machineState.lights.upper + ";lower=" + [string]$script:machineState.lights.lower
    $blows = @($script:blowOpen.Keys | Sort-Object | ForEach-Object { [string]$_ }) -join ','
    return ("frames=" + (@($script:boardLog.ToArray()) -join ',') +
            "|moves=" + ($moves -join ',') +
            "|answers=" + $script:answers.Count +
            "|error=" + $err + "|code=" + $code +
            "|last=" + [string]$script:machineState.last +
            "|valves=" + $valves + "|rot=" + $rots + "|rsteps=" + $rsteps + "|lights=" + $lights +
            "|blow=" + $blows +
            "|slices=" + (@($script:slices.ToArray()) -join ',') +
            "|counts=" + (@($script:counts.ToArray()) -join ',') +
            "|x=" + [string]$script:machineState.x + "|y=" + [string]$script:machineState.y)
}

# ------------------------------- the cases -------------------------------
# A setup is a name. Each is applied to a fresh start (Set-CaseStart) before its route runs.
function Use-Setup([string]$name) {
    switch -Wildcard ($name) {
        'armed' { }
        'disarmed' { $script:machineState.armed = $false }
        'headDown' { $script:headProblem = "this PC has no live network port on 192.168.2.x (stand-in)" }
        'headPortDown' { $script:headPortProblem = "this PC has no live network port on 192.168.2.x (stand-in)" }
        'gantryPortDown' { $script:gantryPortProblem = "this PC has no live network port on 192.168.1.x (stand-in)" }
        'rebooted' { $script:machineState.head_needs_reset = $true; $script:machineState.head_restarted_at = "10:00:00" }
        'sendFail:*' { $script:headFail = @($name.Substring(9)); }
        'gantrySendFail:*' { $script:gantryFail = @($name.Substring(15)) }
        'nodatum' { $script:machineState.datum_set = $false }
        'nogantry' { $script:machineState.gantry_enabled = $false }
        'zmcDown' { $script:controllerConnected = $false }
        'moving' { [ZmcHardware]::Pos[0] = -150000; [void]([ZmcHardware]::ZMC_Execute([IntPtr]1, "MOVE(100000)", 1000, (New-Object System.Text.StringBuilder 64), 64)) }
        'travel' { $script:machineState.z_heights["z_2"] = 9000 }
        'cornerDatum' { $script:machineState.datum_source = "corner_manual"; $script:switchHome = $true }
        'stopAtSlice2' { $script:sliceStopAt = 2 }
        'stopPending' { $stopSync.requested = [long]1 }
        'halted' { $feederSync.halt = $true }
        # A gantry move the arrival read-back still awaits (its axes read idle in this stand-in, so only the awaited check refuses).
        'awaited' { $script:gantryTarget = @{ px = -150000; py = 100000; t0 = 0.0; predictedMs = 1000.0; deadlineMs = 999999.0 } }
        # A move the read-back judged off target: the motion gate refuses until a datum is set (review of 2026-10-21).
        'offTarget' { $script:gantryOffTarget = "Gantry move ended off target by 5 pulses (X 5, Y 0 pulses from the target)." }
    }
}
$golden = @{
  'valve vacuum on 5' = @{ p = '/api/head/valve'; q = @{ nozzle = '5'; type = 'vacuum'; state = '1' }; s = 'armed' };
  'valve vacuum off 5' = @{ p = '/api/head/valve'; q = @{ nozzle = '5'; type = 'vacuum'; state = '0' }; s = 'armed' };
  'valve vacuum on nozzle 0' = @{ p = '/api/head/valve'; q = @{ nozzle = '0'; type = 'vacuum'; state = '1' }; s = 'armed' };
  'valve vacuum on nozzle 99' = @{ p = '/api/head/valve'; q = @{ nozzle = '99'; type = 'vacuum'; state = '1' }; s = 'armed' };
  'valve vacuum off nozzle 99' = @{ p = '/api/head/valve'; q = @{ nozzle = '99'; type = 'vacuum'; state = '0' }; s = 'armed' };
  'valve vacuum on disarmed' = @{ p = '/api/head/valve'; q = @{ nozzle = '5'; type = 'vacuum'; state = '1' }; s = 'disarmed' };
  'valve vacuum off disarmed' = @{ p = '/api/head/valve'; q = @{ nozzle = '5'; type = 'vacuum'; state = '0' }; s = 'disarmed' };
  'valve vacuum on head down' = @{ p = '/api/head/valve'; q = @{ nozzle = '5'; type = 'vacuum'; state = '1' }; s = 'headDown' };
  'valve vacuum off head down' = @{ p = '/api/head/valve'; q = @{ nozzle = '5'; type = 'vacuum'; state = '0' }; s = 'headDown' };
  'valve vacuum on rebooted' = @{ p = '/api/head/valve'; q = @{ nozzle = '5'; type = 'vacuum'; state = '1' }; s = 'rebooted' };
  'valve blow on' = @{ p = '/api/head/valve'; q = @{ nozzle = '3'; type = 'blow'; state = '1' }; s = 'armed' };
  'valve blow off' = @{ p = '/api/head/valve'; q = @{ nozzle = '3'; type = 'blow'; state = '0' }; s = 'disarmed' };
  'valve other type' = @{ p = '/api/head/valve'; q = @{ nozzle = '5'; type = 'foo'; state = '1' }; s = 'armed' };
  'r nozzle 2 by 10' = @{ p = '/api/head/r'; q = @{ nozzle = '2'; steps = '10' }; s = 'armed' };
  'r nozzle 2 by minus 5' = @{ p = '/api/head/r'; q = @{ nozzle = '2'; steps = '-5' }; s = 'armed' };
  'r nozzle 2 by 0' = @{ p = '/api/head/r'; q = @{ nozzle = '2'; steps = '0' }; s = 'armed' };
  'r nozzle 9' = @{ p = '/api/head/r'; q = @{ nozzle = '9'; steps = '3' }; s = 'armed' };
  'r nozzle 0' = @{ p = '/api/head/r'; q = @{ nozzle = '0'; steps = '3' }; s = 'armed' };
  'r disarmed' = @{ p = '/api/head/r'; q = @{ nozzle = '2'; steps = '10' }; s = 'disarmed' };
  'r head down' = @{ p = '/api/head/r'; q = @{ nozzle = '2'; steps = '10' }; s = 'headDown' };
  'r frame not sent' = @{ p = '/api/head/r'; q = @{ nozzle = '2'; steps = '10' }; s = 'sendFail:0010b' };
  'all valves vacuum on' = @{ p = '/api/head/all-valves'; q = @{ action = 'vacuum_on' }; s = 'armed' };
  'all valves vacuum off' = @{ p = '/api/head/all-valves'; q = @{ action = 'vacuum_off' }; s = 'armed' };
  'all valves vacuum on disarmed' = @{ p = '/api/head/all-valves'; q = @{ action = 'vacuum_on' }; s = 'disarmed' };
  'all valves vacuum off disarmed' = @{ p = '/api/head/all-valves'; q = @{ action = 'vacuum_off' }; s = 'disarmed' };
  'all valves vacuum on head down' = @{ p = '/api/head/all-valves'; q = @{ action = 'vacuum_on' }; s = 'headDown' };
  'all valves blow off' = @{ p = '/api/head/all-valves'; q = @{ action = 'blow_off' }; s = 'armed' };
  'all valves unknown' = @{ p = '/api/head/all-valves'; q = @{ action = 'foo' }; s = 'armed' };
  'purge nozzle 4 default' = @{ p = '/api/head/purge'; q = @{ nozzle = '4' }; s = 'armed' };
  'purge nozzle 4 for 50' = @{ p = '/api/head/purge'; q = @{ nozzle = '4'; ms = '50' }; s = 'armed' };
  'purge ms 10' = @{ p = '/api/head/purge'; q = @{ nozzle = '4'; ms = '10' }; s = 'armed' };
  'purge ms text' = @{ p = '/api/head/purge'; q = @{ nozzle = '4'; ms = 'abc' }; s = 'armed' };
  'purge nozzle 9' = @{ p = '/api/head/purge'; q = @{ nozzle = '9' }; s = 'armed' };
  'purge disarmed' = @{ p = '/api/head/purge'; q = @{ nozzle = '4' }; s = 'disarmed' };
  'purge head down' = @{ p = '/api/head/purge'; q = @{ nozzle = '4' }; s = 'headDown' };
  'purge stopped in the blow' = @{ p = '/api/head/purge'; q = @{ nozzle = '4' }; s = 'stopAtSlice2' };
  'light upper on' = @{ p = '/api/camera/light'; q = @{ cam = 'upper'; state = '1' }; s = 'armed' };
  'light upper off' = @{ p = '/api/camera/light'; q = @{ cam = 'upper'; state = '0' }; s = 'armed' };
  'light top on' = @{ p = '/api/camera/light'; q = @{ cam = 'top'; state = '1' }; s = 'armed' };
  'light lower on' = @{ p = '/api/camera/light'; q = @{ cam = 'lower'; state = '1' }; s = 'armed' };
  'light bottom off' = @{ p = '/api/camera/light'; q = @{ cam = 'bottom'; state = '0' }; s = 'armed' };
  'light both on' = @{ p = '/api/camera/light'; q = @{ cam = 'both'; state = '1' }; s = 'armed' };
  'light both off' = @{ p = '/api/camera/light'; q = @{ cam = 'both'; state = '0' }; s = 'armed' };
  'light unknown' = @{ p = '/api/camera/light'; q = @{ cam = 'xyz'; state = '1' }; s = 'armed' };
  'light upper head down' = @{ p = '/api/camera/light'; q = @{ cam = 'upper'; state = '1' }; s = 'headPortDown' };
  'light lower gantry down' = @{ p = '/api/camera/light'; q = @{ cam = 'lower'; state = '1' }; s = 'gantryPortDown' };
  'light both head down' = @{ p = '/api/camera/light'; q = @{ cam = 'both'; state = '1' }; s = 'headPortDown' };
  'rotate nozzle 3 to 90' = @{ p = '/api/nozzle/rotate-deg'; q = @{ nozzle = '3'; deg = '90' }; s = 'armed' };
  'rotate nozzle 3 to 0' = @{ p = '/api/nozzle/rotate-deg'; q = @{ nozzle = '3'; deg = '0' }; s = 'armed' };
  'rotate nozzle 9' = @{ p = '/api/nozzle/rotate-deg'; q = @{ nozzle = '9'; deg = '10' }; s = 'armed' };
  'rotate disarmed' = @{ p = '/api/nozzle/rotate-deg'; q = @{ nozzle = '3'; deg = '90' }; s = 'disarmed' };
  'rotate frame not sent' = @{ p = '/api/nozzle/rotate-deg'; q = @{ nozzle = '3'; deg = '90' }; s = 'sendFail:001600c' };
  'align nozzle 2' = @{ p = '/api/nozzle/align-component'; q = @{ ref = 'R1'; comp_rot = '45'; feeder_angle = '15'; nozzle = '2' }; s = 'armed' };
  'align nozzle 9' = @{ p = '/api/nozzle/align-component'; q = @{ ref = 'R1'; comp_rot = '45'; nozzle = '9' }; s = 'armed' };
  'align nozzle 2 no turn' = @{ p = '/api/nozzle/align-component'; q = @{ ref = 'R1'; comp_rot = '0'; nozzle = '2' }; s = 'armed' };
  'align disarmed' = @{ p = '/api/nozzle/align-component'; q = @{ ref = 'R1'; comp_rot = '45'; nozzle = '2' }; s = 'disarmed' };
  'move to 100 200' = @{ p = '/api/moveto'; q = @{ x = '100'; y = '200' }; s = 'armed' };
  'move to here' = @{ p = '/api/moveto'; q = @{ x = '300'; y = '200' }; s = 'armed' };
  'move nan' = @{ p = '/api/moveto'; q = @{ x = 'NaN'; y = '200' }; s = 'armed' };
  'move outside the limits' = @{ p = '/api/moveto'; q = @{ x = '5'; y = '200' }; s = 'armed' };
  'move disarmed' = @{ p = '/api/moveto'; q = @{ x = '100'; y = '200' }; s = 'disarmed' };
  'move without a datum' = @{ p = '/api/moveto'; q = @{ x = '100'; y = '200' }; s = 'nodatum' };
  'move with the gantry not enabled' = @{ p = '/api/moveto'; q = @{ x = '100'; y = '200' }; s = 'nogantry' };
  'move with the ZMC not connected' = @{ p = '/api/moveto'; q = @{ x = '100'; y = '200' }; s = 'zmcDown' };
  'move while moving' = @{ p = '/api/moveto'; q = @{ x = '100'; y = '200' }; s = 'moving' };
  'move from a corner datum' = @{ p = '/api/moveto'; q = @{ x = '100'; y = '200' }; s = 'cornerDatum' }
}
$newCases = @(
  @{ name = 'NEW vacuum on, frame not sent'; p = '/api/head/valve'; q = @{ nozzle = '5'; type = 'vacuum'; state = '1' }; s = 'sendFail:005k' },
  @{ name = 'NEW vacuum off, frame not sent'; p = '/api/head/valve'; q = @{ nozzle = '5'; type = 'vacuum'; state = '0' }; s = 'sendFail:005q' },
  @{ name = 'NEW all valves on, one frame not sent'; p = '/api/head/all-valves'; q = @{ action = 'vacuum_on' }; s = 'sendFail:003k' },
  @{ name = 'NEW purge, vacuum-off frame not sent'; p = '/api/head/purge'; q = @{ nozzle = '4' }; s = 'sendFail:004q' },
  @{ name = 'NEW vacuum on, stop pending'; p = '/api/head/valve'; q = @{ nozzle = '5'; type = 'vacuum'; state = '1' }; s = 'stopPending' },
  @{ name = 'NEW vacuum off, stop pending'; p = '/api/head/valve'; q = @{ nozzle = '5'; type = 'vacuum'; state = '0' }; s = 'stopPending' },
  @{ name = 'NEW rotate, halted'; p = '/api/nozzle/rotate-deg'; q = @{ nozzle = '3'; deg = '90' }; s = 'halted' },
  @{ name = 'NEW lamp on, halted'; p = '/api/camera/light'; q = @{ cam = 'upper'; state = '1' }; s = 'halted' },
  @{ name = 'NEW lamp off, halted'; p = '/api/camera/light'; q = @{ cam = 'upper'; state = '0' }; s = 'halted' },
  @{ name = 'NEW purge, stop pending'; p = '/api/head/purge'; q = @{ nozzle = '4' }; s = 'stopPending' },
  @{ name = 'NEW moveto, stop pending'; p = '/api/moveto'; q = @{ x = '100'; y = '200' }; s = 'stopPending' },
  @{ name = 'NEW lamp on, the lower frame not sent'; p = '/api/camera/light'; q = @{ cam = 'lower'; state = '1' }; s = 'gantrySendFail:10190q' }
)

# ------------------------------- run one case -------------------------------
function Run-Case($c) {
    Set-CaseStart
    Use-Setup ([string]$c.s)
    Invoke-Case $c.p $c.q
    return (Get-Canon)
}

if ($WriteGolden) {
    foreach ($name in ($golden.Keys | Sort-Object)) {
        $c = $golden[$name]
        $line = Run-Case @{ p = $c.p; q = $c.q; s = $c.s }
        "GOLDEN`t" + $name + "`t" + $line
    }
    exit 0
}

# ------------------------------- golden: the routes answer and change exactly what HEAD did -------------------------------
# Expected canonical lines, generated from HEAD (see the header). A difference here is a change of behaviour.
$expected = @{}
$expectedText = @'
align disarmed	frames=|moves=|answers=1|error=Machine is DISARMED - arm first|code=|last=REFUSED: Machine is DISARMED - arm first|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
align nozzle 2	frames=HEAD:00533b|moves=|answers=1|error=|code=|last=Aligned Nozzle 2 to Component R1 (Comp: 45 deg -> Net Nozzle: 30 deg)|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=30;r_3=0;r_4=0|rsteps=r_2=533;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
align nozzle 2 no turn	frames=|moves=|answers=1|error=|code=|last=Aligned Nozzle 2 to Component R1 (Comp: 0 deg -> Net Nozzle: 0 deg)|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
align nozzle 9	frames=|moves=|answers=1|error=|code=|last=|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
all valves blow off	frames=|moves=|answers=1|error=Blow valve on/off is not offered (polarity unproven) - use Purge|code=|last=REFUSED: Blow valve on/off is not offered (polarity unproven) - use Purge|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
all valves unknown	frames=|moves=|answers=1|error=|code=|last=|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
all valves vacuum off	frames=HEAD:001q,HEAD:002q,HEAD:003q,HEAD:004q,HEAD:005q,HEAD:006q,HEAD:007q,HEAD:008q|moves=|answers=1|error=|code=|last=All 12 Vacuum Valves CLOSED|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False;v_6=False;v_7=False;v_8=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
all valves vacuum off disarmed	frames=HEAD:001q,HEAD:002q,HEAD:003q,HEAD:004q,HEAD:005q,HEAD:006q,HEAD:007q,HEAD:008q|moves=|answers=1|error=|code=|last=All 12 Vacuum Valves CLOSED|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False;v_6=False;v_7=False;v_8=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
all valves vacuum on	frames=HEAD:001k,HEAD:002k,HEAD:003k,HEAD:004k,HEAD:005k,HEAD:006k,HEAD:007k,HEAD:008k|moves=|answers=1|error=|code=|last=All 12 Vacuum Valves OPEN|valves=v_1=True;v_2=True;v_3=True;v_4=True;v_5=True;v_6=True;v_7=True;v_8=True|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=nozzle:1|vacuum_open_cmd,nozzle:2|vacuum_open_cmd,nozzle:3|vacuum_open_cmd,nozzle:4|vacuum_open_cmd,nozzle:5|vacuum_open_cmd,nozzle:6|vacuum_open_cmd,nozzle:7|vacuum_open_cmd,nozzle:8|vacuum_open_cmd|x=300|y=200
all valves vacuum on disarmed	frames=|moves=|answers=1|error=Machine is DISARMED - arm first|code=|last=REFUSED: Machine is DISARMED - arm first|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
all valves vacuum on head down	frames=|moves=|answers=1|error=Head board command not delivered: this PC has no live network port on 192.168.2.x (stand-in).|code=|last=REFUSED: Head board command not delivered: this PC has no live network port on 192.168.2.x (stand-in).|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
light both head down	frames=|moves=|answers=1|error=Camera lamp command not delivered: this PC has no live network port on 192.168.2.x (stand-in).|code=|last=REFUSED: Camera lamp command not delivered: this PC has no live network port on 192.168.2.x (stand-in).|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
light both off	frames=HEAD:1025k,GANTRY:10190k|moves=|answers=1|error=|code=|last=Camera LED light (both): OFF|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
light both on	frames=HEAD:1025q,GANTRY:10190q|moves=|answers=1|error=|code=|last=Camera LED light (both): ON|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=True;lower=True|blow=|slices=|counts=|x=300|y=200
light bottom off	frames=GANTRY:10190k|moves=|answers=1|error=|code=|last=Camera LED light (bottom): OFF|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
light lower gantry down	frames=|moves=|answers=1|error=Camera lamp command not delivered: this PC has no live network port on 192.168.1.x (stand-in).|code=|last=REFUSED: Camera lamp command not delivered: this PC has no live network port on 192.168.1.x (stand-in).|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
light lower on	frames=GANTRY:10190q|moves=|answers=1|error=|code=|last=Camera LED light (lower): ON|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=True|blow=|slices=|counts=|x=300|y=200
light top on	frames=HEAD:1025q|moves=|answers=1|error=|code=|last=Camera LED light (top): ON|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=True;lower=False|blow=|slices=|counts=|x=300|y=200
light unknown	frames=|moves=|answers=1|error=|code=|last=Camera LED light (xyz): ON|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
light upper head down	frames=|moves=|answers=1|error=Camera lamp command not delivered: this PC has no live network port on 192.168.2.x (stand-in).|code=|last=REFUSED: Camera lamp command not delivered: this PC has no live network port on 192.168.2.x (stand-in).|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
light upper off	frames=HEAD:1025k|moves=|answers=1|error=|code=|last=Camera LED light (upper): OFF|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
light upper on	frames=HEAD:1025q|moves=|answers=1|error=|code=|last=Camera LED light (upper): ON|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=True;lower=False|blow=|slices=|counts=|x=300|y=200
move disarmed	frames=|moves=|answers=1|error=Machine is DISARMED - arm first|code=|last=REFUSED: Machine is DISARMED - arm first|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
move from a corner datum	frames=|moves=|answers=1|error=This datum came from the gantry being pushed into the corner by hand, and this machine can now home on its own sensors. Press Reset once before moving.|code=|last=REFUSED: This datum came from the gantry being pushed into the corner by hand, and this machine can now home on its own sensors. Press Reset once before moving.|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
move nan	frames=|moves=|answers=1|error=Target X=NaN Y=200 is not a number|code=|last=REFUSED: Target X=NaN Y=200 is not a number|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
move outside the limits	frames=|moves=|answers=1|error=Target X=5 Y=200 is outside the soft limits X 20..660, Y 20..500|code=|last=REFUSED: Target X=5 Y=200 is outside the soft limits X 20..660, Y 20..500|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
move to 100 200	frames=|moves=MOVE(100000)|answers=1|error=|code=|last=Moved to absolute X=100 mm, Y=200 mm|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
move to here	frames=|moves=|answers=1|error=|code=|last=Moved to absolute X=300 mm, Y=200 mm|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
move while moving	frames=|moves=|answers=1|error=Axes still moving - wait for the previous move to finish|code=|last=REFUSED: Axes still moving - wait for the previous move to finish|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
move with the gantry not enabled	frames=|moves=|answers=1|error=Gantry drives are not enabled (see the message shown when arming)|code=|last=REFUSED: Gantry drives are not enabled (see the message shown when arming)|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
move with the ZMC not connected	frames=|moves=|answers=1|error=ZMC not connected|code=|last=REFUSED: ZMC not connected|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
move without a datum	frames=|moves=|answers=1|error=No datum set in this session - soft limits would be meaningless. Press Reset: it homes the gantry on its own sensors.|code=|last=REFUSED: No datum set in this session - soft limits would be meaningless. Press Reset: it homes the gantry on its own sensors.|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
purge disarmed	frames=|moves=|answers=1|error=Machine is DISARMED - arm first|code=|last=REFUSED: Machine is DISARMED - arm first|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
purge head down	frames=|moves=|answers=1|error=Head board command not delivered: this PC has no live network port on 192.168.2.x (stand-in).|code=|last=REFUSED: Head board command not delivered: this PC has no live network port on 192.168.2.x (stand-in).|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
purge ms 10	frames=|moves=|answers=1|error=Purge ms must be a whole number from 20 to 300 - nothing was sent.|code=|last=REFUSED: Purge ms must be a whole number from 20 to 300 - nothing was sent.|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
purge ms text	frames=|moves=|answers=1|error=Purge ms must be a whole number from 20 to 300 - nothing was sent.|code=|last=REFUSED: Purge ms must be a whole number from 20 to 300 - nothing was sent.|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
purge nozzle 4 default	frames=HEAD:004q,HEAD:0016k,HEAD:0016q|moves=|answers=1|error=|code=|last=Purge sent on nozzle 4 (120 ms pulse); the head board acknowledges nothing.|valves=b_4=False;v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=20,120|counts=|x=300|y=200
purge nozzle 4 for 50	frames=HEAD:004q,HEAD:0016k,HEAD:0016q|moves=|answers=1|error=|code=|last=Purge sent on nozzle 4 (50 ms pulse); the head board acknowledges nothing.|valves=b_4=False;v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=20,50|counts=|x=300|y=200
purge nozzle 9	frames=|moves=|answers=1|error=|code=|last=|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
purge stopped in the blow	frames=HEAD:004q,HEAD:0016k|moves=|answers=1|error=|code=|last=|valves=b_4=True;v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=4|slices=20,120|counts=|x=300|y=200
r disarmed	frames=|moves=|answers=1|error=Machine is DISARMED - arm first|code=|last=REFUSED: Machine is DISARMED - arm first|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
r frame not sent	frames=HEAD:0010b|moves=|answers=1|error=Head board command not delivered: the R datagram for nozzle 2 could not be sent.|code=|last=REFUSED: Head board command not delivered: the R datagram for nozzle 2 could not be sent.|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
r head down	frames=|moves=|answers=1|error=Head board command not delivered: this PC has no live network port on 192.168.2.x (stand-in).|code=|last=REFUSED: Head board command not delivered: this PC has no live network port on 192.168.2.x (stand-in).|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
r nozzle 0	frames=|moves=|answers=1|error=Nozzle 0 is not fitted|code=|last=REFUSED: Nozzle 0 is not fitted|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
r nozzle 2 by 0	frames=HEAD:000b|moves=|answers=1|error=|code=|last=Head R: Nozzle 2 (b) rotated 0 steps (Cmd: 000b)|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
r nozzle 2 by 10	frames=HEAD:0010b|moves=|answers=1|error=|code=|last=Head R: Nozzle 2 (b) rotated 10 steps (Cmd: 0010b)|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0.56249296883789;r_3=0;r_4=0|rsteps=r_2=10;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
r nozzle 2 by minus 5	frames=HEAD:00-5b|moves=|answers=1|error=|code=|last=Head R: Nozzle 2 (b) rotated -5 steps (Cmd: 00-5b)|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=-0.281246484418945;r_3=0;r_4=0|rsteps=r_2=-5;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
r nozzle 9	frames=|moves=|answers=1|error=Nozzle 9 is not fitted|code=|last=REFUSED: Nozzle 9 is not fitted|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
rotate disarmed	frames=|moves=|answers=1|error=Machine is DISARMED - arm first|code=|last=REFUSED: Machine is DISARMED - arm first|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
rotate frame not sent	frames=HEAD:001600c|moves=|answers=1|error=Head board command not delivered: the R datagram for nozzle 3 could not be sent.|code=|last=REFUSED: Head board command not delivered: the R datagram for nozzle 3 could not be sent.|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
rotate nozzle 3 to 0	frames=|moves=|answers=1|error=|code=|last=|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
rotate nozzle 3 to 90	frames=HEAD:001600c|moves=|answers=1|error=|code=|last=Nozzle 3 rotated to 90 deg (1600 steps, Cmd: 001600c)|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=90;r_4=0|rsteps=r_2=0;r_3=1600;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
rotate nozzle 9	frames=|moves=|answers=1|error=Nozzle 9 is not fitted|code=|last=REFUSED: Nozzle 9 is not fitted|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
valve blow off	frames=|moves=|answers=1|error=Blow valve on/off is not offered (polarity unproven) - use Purge|code=|last=REFUSED: Blow valve on/off is not offered (polarity unproven) - use Purge|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
valve blow on	frames=|moves=|answers=1|error=Blow valve on/off is not offered (polarity unproven) - use Purge|code=|last=REFUSED: Blow valve on/off is not offered (polarity unproven) - use Purge|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
valve other type	frames=|moves=|answers=1|error=|code=|last=|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
valve vacuum off 5	frames=HEAD:005q|moves=|answers=1|error=|code=|last=Vacuum Nozzle 5: OFF (Cmd: 005q)|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
valve vacuum off disarmed	frames=HEAD:005q|moves=|answers=1|error=|code=|last=Vacuum Nozzle 5: OFF (Cmd: 005q)|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
valve vacuum off head down	frames=HEAD:005q|moves=|answers=1|error=|code=|last=Vacuum Nozzle 5: OFF (Cmd: 005q)|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
valve vacuum off nozzle 99	frames=|moves=|answers=1|error=|code=|last=|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
valve vacuum on 5	frames=HEAD:005k|moves=|answers=1|error=|code=|last=Vacuum Nozzle 5: ON (Pick) (Cmd: 005k)|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=True|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=nozzle:5|vacuum_open_cmd|x=300|y=200
valve vacuum on disarmed	frames=|moves=|answers=1|error=Machine is DISARMED - arm first|code=|last=REFUSED: Machine is DISARMED - arm first|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
valve vacuum on head down	frames=|moves=|answers=1|error=Head board command not delivered: this PC has no live network port on 192.168.2.x (stand-in).|code=|last=REFUSED: Head board command not delivered: this PC has no live network port on 192.168.2.x (stand-in).|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
valve vacuum on nozzle 0	frames=|moves=|answers=1|error=|code=|last=|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
valve vacuum on nozzle 99	frames=|moves=|answers=1|error=|code=|last=|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
valve vacuum on rebooted	frames=|moves=|answers=1|error=The head board restarted (it announced itself on UDP 6666 at 10:00:00, after this session's head reset), and its lifts ignore motion until the head reset has run again. Press Reset first. Nothing was sent.|code=head_rebooted|last=REFUSED: The head board restarted (it announced itself on UDP 6666 at 10:00:00, after this session's head reset), and its lifts ignore motion until the head reset has run again. Press Reset first. Nothing was sent.|valves=v_1=False;v_2=False;v_3=False;v_4=False;v_5=False|rot=r_2=0;r_3=0;r_4=0|rsteps=r_2=0;r_3=0;r_4=0|lights=upper=False;lower=False|blow=|slices=|counts=|x=300|y=200
'@
foreach ($ln in ($expectedText -split "`r?`n")) {
    if ($ln -match '^(.*?)\t(.*)$') { $expected[$matches[1]] = $matches[2] }
}
$missingGolden = @($golden.Keys | Where-Object { -not $expected.ContainsKey($_) })
$goldenOk = 0; $goldenBad = @()
foreach ($name in ($golden.Keys | Sort-Object)) {
    if (-not $expected.ContainsKey($name)) { continue }
    $c = $golden[$name]
    $line = Run-Case @{ p = $c.p; q = $c.q; s = $c.s }
    if ($line -eq $expected[$name]) { $goldenOk++ } else { $goldenBad += ($name + "`n     want " + $expected[$name] + "`n     got  " + $line) }
}
if ($goldenBad.Count -gt 0) { $goldenBad | Select-Object -First 12 | ForEach-Object { "  " + $_ } }
Check ($missingGolden.Count -eq 0 -and $goldenBad.Count -eq 0 -and $goldenOk -eq $golden.Count) "golden: all $($golden.Count) HEAD cases send the same frames, MOVEs and changes, and answer the same texts ($goldenOk matched; missing: $($missingGolden.Count))"

# ------------------------------- new behaviour: each refusal, and what it sends -------------------------------
function Run-New($c) { Set-CaseStart; Use-Setup ([string]$c.s); Invoke-Case $c.p $c.q; return $null }

Run-New $newCases[0]
Check ($script:answers[0].error -eq "Head board command not delivered: the vacuum datagram for nozzle 5 could not be sent." -and $script:machineState.valves["v_5"] -eq $false -and ($script:boardLog -contains "HEAD:005k")) "NEW a vacuum ON whose frame did not leave is refused as not delivered, the valve belief stays off"
Run-New $newCases[1]
Check ($script:answers[0].error -like "Head board command not delivered: the vacuum datagram for nozzle 5*" -and $script:machineState.valves["v_5"] -eq $false -and $script:machineState.last -notlike "Vacuum Nozzle 5*") "NEW a vacuum OFF whose frame did not leave is refused, and no OFF is recorded"
Run-New $newCases[2]
Check ($script:answers[0].error -like "Head board command not delivered: the vacuum datagram for nozzle(s) 3 could not be sent." -and $script:machineState.valves["v_3"] -eq $false -and $script:machineState.valves["v_5"] -eq $true -and @($script:boardLog | Where-Object { $_ -like 'HEAD:00*k' }).Count -eq 8) "NEW all valves ON sends all eight, and names the nozzle whose frame did not leave"
Run-New $newCases[3]
Check ($script:answers[0].error -like "Head board command not delivered: the vacuum datagram for nozzle 4 could not be sent, so no blow was sent.*" -and -not ($script:boardLog -contains "HEAD:0016k") -and $script:blowOpen.Count -eq 0 -and $script:slices.Count -eq 0) "NEW a purge whose vacuum-off frame did not leave sends no blow, registers none and waits for nothing"
Run-New $newCases[4]
Check ($script:answers[0].code -eq 'stop_pending' -and $script:answers[0].error -like "A STOP is being carried out*" -and $script:boardLog.Count -eq 0) "NEW a vacuum ON with a STOP pending: refused as stop_pending, nothing sent"
Run-New $newCases[5]
Check ($script:answers[0].error -eq $null -and ($script:boardLog -contains "HEAD:005q") -and $script:machineState.valves["v_5"] -eq $false) "NEW a vacuum OFF with a STOP pending is still sent: closes are never refused"
Run-New $newCases[6]
Check ($script:answers[0].code -eq 'stop_halted' -and $script:boardLog.Count -eq 0 -and $script:machineState.rotations["r_3"] -eq 0.0) "NEW a rotation with the machine halted: refused as stop_halted, nothing sent or changed"
Run-New $newCases[7]
Check ($script:answers[0].code -eq 'stop_halted' -and $script:boardLog.Count -eq 0 -and $script:machineState.lights.upper -eq $false) "NEW a lamp ON with the machine halted: refused as stop_halted, the lamp keeps its state"
Run-New $newCases[8]
Check ($script:answers[0].error -eq $null -and ($script:boardLog -contains "HEAD:1025k") -and $script:machineState.lights.upper -eq $false) "NEW a lamp OFF with the machine halted is sent"
Run-New $newCases[9]
Check ($script:answers[0].code -eq 'stop_pending' -and $script:boardLog.Count -eq 0 -and $script:slices.Count -eq 0) "NEW a purge with a STOP pending: refused as stop_pending before any frame or wait"
Run-New $newCases[10]
Check ($script:answers[0].code -eq 'stop_pending' -and @([ZmcHardware]::Log.ToArray() | Where-Object { $_ -like 'MOVE(*' }).Count -eq 0) "NEW a move with a STOP pending: refused as stop_pending, no MOVE sent"
Run-New $newCases[11]
Check ($script:answers[0].error -like "Camera lamp command not delivered: the lower lamp's datagram did not leave this PC.*" -and $script:machineState.lights.lower -eq $false) "NEW a lamp whose frame did not leave is refused, and its state is not changed"

# Plan step 22 (owner's decision, 2026-10-23): a move that a nozzle believed down blocks runs a head reset first. HEAD refused this move
# with the travel text and sent nothing. The route now runs the reset, which in this harness refuses before any frame because the
# listener is not bound (board_reports_unbound), so the move is refused raise_head_reset_failed and nothing leaves. The reset answered,
# with its frames, is covered by test_interlocks.ps1 (cases a to e2).
Run-New @{ p = '/api/moveto'; q = @{ x = '100'; y = '200' }; s = 'travel' }
Check (@($script:boardLog | Where-Object { $_ -like 'HEAD:*' }).Count -eq 0 -and $script:answers[0].code -eq 'raise_head_reset_failed' -and @([ZmcHardware]::Log.ToArray() | Where-Object { $_ -like 'MOVE(*' }).Count -eq 0) "NEW a move with nozzle 2 down: the head reset runs first, and with the listener not bound it refuses before any frame: refused raise_head_reset_failed, no head frame and no MOVE leave"

# A blow frame that did not leave this PC is said in the route's last line. HEAD answered "Purge sent" whatever the
# frames did, so these are NEW behaviour and are not in the golden table. The closing frame is still sent after a
# failed opening frame, as the vendor's pair does.
Run-New @{ p = '/api/head/purge'; q = @{ nozzle = '4' }; s = 'sendFail:0016k' }
Check ($script:machineState.last -eq "Purge on nozzle 4: its opening frame did not leave this PC; no blow was sent." -and $script:answers[0].error -eq $null -and $script:blowOpen.Count -eq 0 -and ($script:boardLog -contains "HEAD:0016q")) "NEW a purge whose opening frame did not leave says so, and its closing frame is still sent"
Run-New @{ p = '/api/head/purge'; q = @{ nozzle = '4' }; s = 'sendFail:0016q' }
Check ($script:machineState.last -like "Purge on nozzle 4: its closing frame did not leave this PC*" -and $script:blowOpen.Contains(4) -and ($script:boardLog -contains "HEAD:0016k") -and $script:answers[0].error -eq $null) "NEW a purge whose closing frame did not leave says so, and keeps the blow registered for the next STOP"

# A blow pair a STOP left open is closed by the stop core, and its frame is the vendor's 00<n+12>q.
# The stop core runs on the second door's thread too, which has no access to the main thread's valve beliefs, so it
# forgets the nozzle but does not change valves["b_n"]: that belief stays as the purge left it (True) until the next
# purge refreshes it from $script:blowOpen. Recorded as a residual in docs/SAFETY-RESIDUALS.md (2026-10-21, step 12).
Set-CaseStart
$script:sliceStopAt = 2
Invoke-Case '/api/head/purge' @{ nozzle = '4' }
$openAfterPurge = @($script:blowOpen.Keys).Count
$script:boardLog.Clear()
$stopOut = [Console]::Out
[Console]::SetOut((New-Object System.IO.StringWriter))
try { Invoke-Stop "test" 'software_stop' } finally { [Console]::SetOut($stopOut) }
Check ($openAfterPurge -eq 1 -and ($script:boardLog -contains "HEAD:0016q") -and $script:blowOpen.Count -eq 0 -and $script:machineState.valves["b_4"] -eq $true) "NEW a blow a STOP interrupted stays registered, and Invoke-Stop sends its closing frame 016q and forgets it (the belief is left as the purge set it)"

# The gate's refusals never reach the route's own frames: a head command that is refused sends nothing.
Set-CaseStart
$script:machineState.armed = $false
Invoke-Case '/api/nozzle/rotate-deg' @{ nozzle = '3'; deg = '90' }
Check ($script:answers[0].error -eq "Machine is DISARMED - arm first" -and $script:boardLog.Count -eq 0) "a refused rotation sends nothing (DISARMED)"

# ------------------------------- the blow pair, and the actuators' own STOP gates (review of 2026-10-21) -------------------------------
# A STOP the second door carries out between a blow's registration and its opening frame closes that blow first (the stop core
# forgets a nozzle only once its closing frame has left), so the opening frame would go out after the closing one. Start-BlowPair
# sends the closing frame again after it, and the nozzle is then neither registered nor believed open.
Set-CaseStart
$script:headHookOn = "0016k"
$script:headHook = { $script:blowOpen.Remove(4); [void](Send-Head-Udp "0016q") }
$bRace = Start-BlowPair 4
Check ($bRace -eq $true -and (@($script:boardLog.ToArray()) -join ',') -eq "HEAD:0016q,HEAD:0016k,HEAD:0016q" -and -not $script:blowOpen.Contains(4) -and $script:machineState.valves["b_4"] -eq $false) "NEW a STOP that closes a blow between its registration and its opening frame: the closing frame goes again after the opening one, and the nozzle is neither registered nor believed open"
# An opening frame that did not leave: the belief is not set to open, and the nozzle stays registered for the next STOP.
Set-CaseStart
$script:headFail = @('0016k')
$bNo = Start-BlowPair 4
Check ($bNo -eq $false -and $script:blowOpen.Contains(4) -and -not ($script:machineState.valves["b_4"] -eq $true)) "NEW an opening blow whose frame did not leave: its belief is not set to open, and the nozzle stays registered for the next STOP"
# A STOP pending or halted machine opens no blow: refused before anything is registered, and nothing is sent.
Set-CaseStart
$stopSync.requested = [long]1
$bGate = Start-BlowPair 4
Check ($bGate -eq $false -and $script:boardLog.Count -eq 0 -and -not $script:blowOpen.Contains(4)) "NEW an opening blow with a STOP pending: refused before any nozzle is registered or any frame is sent"
$stopSync.requested = [long]0
# Move-NozzleR refuses under a STOP on its own (its routes gate it as well), and changes no R state.
Set-CaseStart
$stopSync.requested = [long]1
$rGate = Move-NozzleR 2 10 'step'
Check ($rGate.refusal.code -eq 'stop_pending' -and $script:boardLog.Count -eq 0 -and $script:machineState.r_steps["r_2"] -eq 0 -and $script:machineState.rotations["r_2"] -eq 0.0) "NEW Move-NozzleR with a STOP pending: refused as stop_pending before any frame, and the R state is not changed"
$stopSync.requested = [long]0
# Under a STOP pending, a vacuum OPEN is refused inside Send-VacuumFrame, while the vacuum CLOSE and a blow's closing frame still go.
Set-CaseStart
$stopSync.requested = [long]1
$vOpen = Send-VacuumFrame 5 $true
$vClose = Send-VacuumFrame 5 $false
$bClose = End-BlowPair 4
Check ($vOpen -eq $false -and $vClose -eq $true -and $bClose -eq $true -and -not ($script:boardLog -contains 'HEAD:005k') -and ($script:boardLog -contains 'HEAD:005q') -and ($script:boardLog -contains 'HEAD:0016q') -and $script:machineState.valves["v_5"] -ne $true) "NEW under a STOP pending a vacuum OPEN is refused inside Send-VacuumFrame, while the vacuum CLOSE and a blow's closing frame still go"
$stopSync.requested = [long]0
$script:headHook = $null; $script:headHookOn = ""; $script:headFail = @()

# A STOP accepted after the gate of Set-NozzleVacuum and before its frame: the vacuum open is refused as the STOP (its
# text and code), and nothing is sent. Test-StopFlag is replaced by a counting stand-in for this case only: the gate's
# check is its first call, the frame's refusal its second, and the answer's its third. The real function is put back after.
$stopFlagText = [string](@($top | Where-Object { $_ -is $FuncAst -and $_.Name -eq 'Test-StopFlag' }) | Select-Object -First 1).Extent.Text
Set-CaseStart
$script:tsfCalls = 0
function Test-StopFlag { $script:tsfCalls++; return ($script:tsfCalls -ge 2) }
$vRace = Set-NozzleVacuum 5 $true
. ([scriptblock]::Create($stopFlagText))
Check ($null -ne $vRace -and $vRace.code -eq 'stop_pending' -and $vRace.text -like "A STOP is being carried out*" -and -not ($script:boardLog -contains 'HEAD:005k') -and $script:machineState.valves["v_5"] -ne $true) "NEW a vacuum OPEN whose STOP is accepted after the gate is refused as the STOP (stop_pending), not as a link fault, and nothing is sent"
Set-CaseStart
$vRaceClose = Set-NozzleVacuum 5 $false
Check ($null -eq $vRaceClose -and ($script:boardLog -contains 'HEAD:005q')) "NEW a vacuum CLOSE is sent whatever the STOP state"

# Camera lamps, both: when the upper frame does not leave, the lower frame is not sent either, and neither lamp changes.
# HEAD sent both whatever the frames did; the refusal says the upper frame did not leave (the port check refuses the whole
# request before anything is sent, and a failed frame refuses the rest of it).
Set-CaseStart
$script:headFail = @('1025q')
Invoke-Case '/api/camera/light' @{ cam = 'both'; state = '1' }
Check ($script:answers[0].error -like "Camera lamp command not delivered: the upper lamp's datagram did not leave this PC.*" -and -not ($script:boardLog -contains 'GANTRY:10190q') -and $script:machineState.lights.upper -eq $false -and $script:machineState.lights.lower -eq $false) "NEW both lamps on with the upper frame not sent: refused, the lower frame is not sent and neither lamp changes"

# The second stop door's stop table is the purge's blow table, by reference: the purge's registration is the table the door
# reads and closes (production-cycle plan step 10). A static check, from the server's own text.
$stopSyncAsgn = @($top | Where-Object { $_ -is $AssignAst -and $_.Left.VariablePath.UserPath -eq 'stopSync' }) | Select-Object -First 1
Check ($null -ne $stopSyncAsgn -and $stopSyncAsgn.Extent.Text -match 'blowOpen\s*=\s*\$script:blowOpen\b') "the stop door's table holds the purge's blow table by reference (blowOpen = `$script:blowOpen)"

# A route stop forgets a gantry move that is still awaited (Invoke-Stop, plan step 12): the arrival read-back of that move
# must not judge it afterwards.
Set-CaseStart
$script:gantryTarget = $null
Invoke-Case '/api/moveto' @{ x = '100'; y = '200' }
$awaitedHead = ($null -ne $script:gantryTarget)
$stopOutH = [Console]::Out
[Console]::SetOut((New-Object System.IO.StringWriter))
try { Invoke-Stop "test: a stop with a move awaited" 'software_stop' } finally { [Console]::SetOut($stopOutH) }
Check ($awaitedHead -and $null -eq $script:gantryTarget) "NEW a move awaited when a STOP is carried out is forgotten by Invoke-Stop, so the read-back judges nothing afterwards"

# ------------------------------- review of 2026-10-21 (third): the moveto route, the motion gates, the purge gap -------------------------------
# /api/moveto: the controller is synced before the checks, as at HEAD, and a refused move sends no MOVE.
Set-CaseStart
Invoke-Case '/api/moveto' @{ x = '661'; y = '200' }
$mvSyncs = $script:syncs.Count
$mvMoves = @([ZmcHardware]::Log.ToArray() | Where-Object { $_ -like 'MOVE(*' }).Count
Check ($script:answers[0].error -like "Target X=661 Y=200 is outside the soft limits*" -and $mvMoves -eq 0 -and $mvSyncs -eq 1 -and $null -eq $script:gantryTarget) "NEW /api/moveto with X 661 (one past the limit): refused as outside the soft limits, no MOVE sent, no target, and the controller synced once before the checks (as at HEAD)"
Set-CaseStart
Invoke-Case '/api/moveto' @{ x = '660'; y = '200' }
$mvMovesB = @([ZmcHardware]::Log.ToArray() | Where-Object { $_ -like 'MOVE(*' }).Count
Check ($script:answers[0].error -eq $null -and $script:machineState.last -eq "Moved to absolute X=660 mm, Y=200 mm" -and $mvMovesB -eq 1 -and $null -ne $script:gantryTarget) "NEW /api/moveto to X 660 (the limit itself): accepted, one MOVE sent, and the move is awaited"
Set-CaseStart
Invoke-Case '/api/moveto' @{ x = '20'; y = '200' }
Check ($script:answers[0].error -eq $null -and $script:machineState.last -eq "Moved to absolute X=20 mm, Y=200 mm" -and $null -ne $script:gantryTarget) "NEW /api/moveto to X 20 (the lower limit itself): accepted"
# One past each of the other limits, through the route: refused by name, nothing sent, no target.
foreach ($lim in @(@('19', '200'), @('300', '501'), @('300', '19'))) {
    Set-CaseStart
    Invoke-Case '/api/moveto' @{ x = $lim[0]; y = $lim[1] }
    $limMv = @([ZmcHardware]::Log.ToArray() | Where-Object { $_ -like 'MOVE(*' }).Count
    Check ($script:answers[0].error -like "Target X=$($lim[0]) Y=$($lim[1]) is outside the soft limits*" -and $limMv -eq 0 -and $null -eq $script:gantryTarget) "NEW /api/moveto to X $($lim[0]) Y $($lim[1]) (one past a limit): refused as outside the soft limits, no MOVE sent, no target"
}
Set-CaseStart
Use-Setup 'nodatum'
Invoke-Case '/api/moveto' @{ x = '100'; y = '200' }
Check ($script:answers[0].error -eq "No datum set in this session - soft limits would be meaningless. Press Reset: it homes the gantry on its own sensors." -and $script:syncs.Count -eq 0) "NEW /api/moveto without a datum is refused before the sync, as at HEAD (no sync, no MOVE)"

# A gantry move still awaited by the read-back: a second motion is refused, by /api/moveto and by /api/jog, and no MOVE is sent.
Set-CaseStart
Use-Setup 'awaited'
Invoke-Case '/api/moveto' @{ x = '100'; y = '200' }
$awMoves = @([ZmcHardware]::Log.ToArray() | Where-Object { $_ -like 'MOVE(*' }).Count
Check ($script:answers[0].error -eq "A gantry move is still being checked - wait for it to finish" -and $awMoves -eq 0) "NEW /api/moveto while a move is awaited: refused ('A gantry move is still being checked'), no MOVE sent"
Set-CaseStart
Use-Setup 'awaited'
Invoke-Case '/api/jog' @{ axis = 'x'; mm = '5' }
$jgMoves = @([ZmcHardware]::Log.ToArray() | Where-Object { $_ -like 'MOVE(*' }).Count
Check ($script:answers[0].error -eq "A gantry move is still being checked - wait for it to finish" -and $jgMoves -eq 0) "NEW /api/jog while a move is awaited: refused, no MOVE sent (an axis that reads idle early cannot be moved over the awaited move)"
Set-CaseStart
Use-Setup 'awaited'
Use-Setup 'stopPending'
Invoke-Case '/api/moveto' @{ x = '100'; y = '200' }
Check ($script:answers[0].code -eq 'stop_pending' -and $script:answers[0].error -like "A STOP is being carried out*" -and @([ZmcHardware]::Log.ToArray() | Where-Object { $_ -like 'MOVE(*' }).Count -eq 0) "NEW /api/moveto while a move is awaited and a STOP is pending: the STOP is named (stop_pending), not the awaited move; no MOVE sent"

# An off-target move (Test-GantryArrived judged it): the motion routes refuse until a datum is set, and say so.
Set-CaseStart
Use-Setup 'offTarget'
Invoke-Case '/api/jog' @{ axis = 'x'; mm = '5' }
$otMoves = @([ZmcHardware]::Log.ToArray() | Where-Object { $_ -like 'MOVE(*' }).Count
Check ($script:answers[0].error -like "The last gantry move ended off target, so its position is not confirmed*" -and $otMoves -eq 0) "NEW /api/jog after an off-target move: refused until the datum is set again, no MOVE sent"
Set-CaseStart
Use-Setup 'offTarget'
Invoke-Case '/api/moveto' @{ x = '100'; y = '200' }
Check ($script:answers[0].error -like "The last gantry move ended off target*" -and @([ZmcHardware]::Log.ToArray() | Where-Object { $_ -like 'MOVE(*' }).Count -eq 0) "NEW /api/moveto after an off-target move: refused, no MOVE sent"

# The purge's range: 301 is refused with nothing sent; 300 is accepted.
Set-CaseStart
Invoke-Case '/api/head/purge' @{ nozzle = '4'; ms = '301' }
Check ($script:answers[0].error -eq "Purge ms must be a whole number from 20 to 300 - nothing was sent." -and $script:boardLog.Count -eq 0 -and $script:slices.Count -eq 0) "NEW a purge of 301 ms: refused, nothing sent and no wait"
Set-CaseStart
Invoke-Case '/api/head/purge' @{ nozzle = '4'; ms = '300' }
Check ($script:answers[0].error -eq $null -and ($script:boardLog -contains "HEAD:0016k") -and ($script:boardLog -contains "HEAD:0016q") -and $script:machineState.last -eq "Purge sent on nozzle 4 (300 ms pulse); the head board acknowledges nothing.") "NEW a purge of 300 ms: accepted, the blow opens and closes"

# A STOP that arrives in the purge's gap, after its last slice and before the blow opens, refuses the opening: no blow is
# registered or sent, the purge does not wait the blow time, and the last line names the STOP. (Review of 2026-10-21.)
Set-CaseStart
$script:sliceHook = { param($n) if ($n -eq 1) { $stopSync.halt = $true } }
Invoke-Case '/api/head/purge' @{ nozzle = '4' }
Check ($script:machineState.last -like "Purge on nozzle 4 was refused, and no blow was sent: A STOP halted the machine*" -and ($script:boardLog -contains "HEAD:004q") -and -not ($script:boardLog -contains "HEAD:0016k") -and -not ($script:boardLog -contains "HEAD:0016q") -and @($script:slices.ToArray()).Count -eq 1 -and $script:blowOpen.Count -eq 0 -and $script:machineState.valves["b_4"] -eq $false -and $script:answers[0].error -eq $null) "NEW a STOP that halts the machine in the purge's gap refuses the blow: the vacuum-off frame only, no blow frame, no blow-time wait, and the last line names the STOP"
Set-CaseStart
$script:sliceHook = { param($n) if ($n -eq 1) { $stopSync.requested = [long]1 } }
Invoke-Case '/api/head/purge' @{ nozzle = '4' }
Check ($script:machineState.last -like "Purge on nozzle 4 was refused, and no blow was sent: A STOP is being carried out*" -and -not ($script:boardLog -contains "HEAD:0016k") -and @($script:slices.ToArray()).Count -eq 1 -and $script:blowOpen.Count -eq 0) "NEW a STOP pending in the purge's gap refuses the blow the same way, and names the pending STOP"

"failures: $fails"
if ($fails -gt 0) { exit 1 }
