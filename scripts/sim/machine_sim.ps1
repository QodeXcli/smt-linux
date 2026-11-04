# scripts/sim/machine_sim.ps1 - the machine simulator of the cycle executor's test (production-cycle plan step 18, 2026-10-22).
#
# NOT A TEST and not part of the server: scripts/test_cycle_sim.ps1 dot-sources it, AFTER the server's own functions and
# assignments are loaded (scripts/lib/load_server.ps1), so that the definitions below replace the server's I/O functions and
# nothing else. It models the three controllers the server talks to, and the world they work in, in C# (compiled by Add-Type,
# C# 5 only, so Windows PowerShell 5.1 compiles it too):
#
#   - the ZMC (X, Y1, Y2): behind the server's REAL Zmc-Exec, as a static ZmcHardware.ZMC_Execute, with trapezoidal axes, the
#     Y2 follow link, RAPIDSTOP(2) braking each Y axis on its OWN FASTDEC (a mismatch is recorded), a return code that can be
#     made non-zero, a call that burns its timeout when the link is dead, an axis alarm, a restarted program, a stalled axis
#     and dropped pulses;
#   - the head board (192.168.2.116:2000 in the server; no address here): twelve lifts with their OWN true speeds, twelve
#     rotations counted in steps, 24 valves, the parameter frames, 101w answered by z1..zN and P, and 106r that is ignored by the
#     lifts or freezes them (a switch, because its effect is unproven);
#   - the gantry board (192.168.1.116:1000): the 80 feeders, the pump, the stop frames. It acknowledges nothing;
#   - (step S12b) a lift SETTER, MachineSim.SetLift: the count mirror of scripts/sim/head_plc_sim.ps1, the fake head PLC sidecar, which moves the
#     PHYSICAL lifts when ITS PLC starts a Z move, so that the monitors below judge a head PLC backend as they judge the vendor one. It counts no
#     head frame and logs none (HeadFrames and the timeline are untouched: under a head PLC backend this model's head board receives nothing).
#     The world is still brought up under vendor-udp (Reset-SimWorld) and then switched, because the PLC arm sequence is not written;
#   - the world: the feeders' pockets, the board's surface (a plane), and the real nozzle offsets and tip deltas;
#   - the parts (plan step 20, opt-in: Reset-SimWorld @{ pick = $true }): a feeder's stroke presents a part at its pocket, a nozzle whose vacuum
#     is open (with the pump running, which the operator started: the cycle never switches it) and whose tip reaches the part's depth picks it,
#     and a part let go over the reject bin is in the bin (anywhere else it is lost). The feeder WORKER does not run in the model: its queue is
#     served by Invoke-SimFeederPass, a copy of the worker's own loop body on the model's clock (Add-FeederStroke and Test-FeederAtRest are the
#     server's own text with [datetime]::UtcNow patched to the model's clock), called every 5 ms step.
#
# THE MONITORS watch the PHYSICAL state and never what the server believes, and every violation is recorded with its time:
#   end_stop (the gantry outside the machine), drag (a nozzle below clear while the gantry moves), descent_off_target (a nozzle
#   goes below clear away from a pocket or a place point), crash (a nozzle deeper than the surface), below_hover (an air
#   visit closer to the surface than hover), z_down_moving (a Z-down frame while the gantry moves), after_stop (a MOVE, a Z or R
#   frame, a valve opened, a feeder energised or the pump switched on after the first stop frame), move_drives_off, y2_moved_alone,
#   and the frames the cycle must never send (10185q, 10186k, 10187q, 101r, 10188k, 1025q, 102w); with the parts model also
#   stroke_under_nozzle (a feeder energised while a nozzle is physically down in its pocket), nozzle_in_stroking_feeder (a nozzle goes down in a
#   pocket whose feeder is energised or has frames queued), descent_before_settle (a Z-down frame for a nozzle over a feeder before its stroke's
#   last frame plus the tape settle time) and part_dropped_off_bin (a held part let go anywhere but over the bin).
#
# NOTHING here opens a socket, pings an address or touches the network: the server's board senders, its reports' listener, its
# ping and its ZMC connection are replaced by calls into the C# model. The server's clock is the model's (Get-MonoMs, Start-Sleep
# and every ZMC call advance it), so a test of minutes runs in seconds and is deterministic.
#
# WARNING This is the AUTHOR'S MODEL of the machine, built from the same reading of the documents as the server. It proves the
# executor does what it is written to do against that model; it measures nothing about the real machine. The standing residuals
# are unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard
# interlock; no controller or drive enforces a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is
# undetected on the machine; the vendor boards acknowledge nothing, so a Z height, an R angle and a vacuum are beliefs; and the
# effect of 106r on a Z lift is unproven (here a switch, and both settings are run). Not verified: Windows PowerShell 5.1.
#
# The first real run happens only with hamed present and a hand on the E-stop.

$script:MachineSimSource = @'
using System;
using System.Collections.Generic;
using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

// A clock over the simulated time: the server's Stopwatch stand-in. Absolute (the listener's clock) or from its creation.
public class SimWatch {
    private double start;
    private bool absolute;
    public SimWatch() { start = MachineSim.Now; absolute = false; }
    public SimWatch(bool abs) { start = 0.0; absolute = abs; }
    public TimeSpan Elapsed { get { return TimeSpan.FromTicks((long)((absolute ? MachineSim.Now : MachineSim.Now - start) * 10000.0)); } }
    public long ElapsedMilliseconds { get { return (long)(absolute ? MachineSim.Now : MachineSim.Now - start); } }
}

public class SimViolation {
    public double At;
    public string Kind;
    public string Key;
    public string Detail;
}

// What a board says to this PC (UDP 6666): the sender (head / gantry / foreign), the text and the time it arrived.
public class SimReport {
    public string Board;
    public string Text;
    public double At;
}

// One entry of the machine's timeline: a non-query ZMC command or a board datagram, in the order they happened.
public class SimEvent {
    public double At;
    public string Link;      // zmc, head, gantry
    public string Text;
    public bool Left;        // the command was handed to the link (a ZMC call that got through, a datagram that left this PC)
    public bool Delivered;   // the machine took it (false: the link was dead, or the datagram was lost on the way)
}

public class SimPoint {
    public int No;
    public double X;
    public double Y;
    public double Depth;
}

// A part that was let go over the board (plan step 21: opt-in, BoardModel): where its nozzle's tip was, how far above the surface it was let go
// (DropMm: 0 or less is on the surface, more is a fall), the angle it lies at, and where it came from. Dropped says it fell farther than a placement may.
public class SimBoardPart {
    public int Nozzle;
    public int Feeder;
    public double X;
    public double Y;
    public double Z;
    public double Angle;
    public double Thick;
    public double DropMm;
    public bool Dropped;
    public double At;
}

// The machine: the ZMC (X, Y1, Y2), the head board (12 lifts, 12 rotations, 24 valves), the gantry board (80 feeders, the pump), the
// world they work in (pockets, the board surface), and monitors that watch the PHYSICAL state - never what the server believes.
// None of it touches a socket or an address: the server's I/O functions are replaced by calls into this class.
// This is the author's model of the machine, not a measurement of it. The standing residuals are unchanged: the E-stop is
// single-channel and needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced
// travel limit; racking (Y1 against Y2) is undetected on the machine; the vendor boards acknowledge nothing; the effect of 106r on
// a Z lift is unproven (here it is a switch, Stop106Effect, and both settings are run).
public static class MachineSim {
    // ---------------------------------------------------------------- clock
    public static double Now = 0.0;

    // ---------------------------------------------------------------- configuration (the PS side sets it from the server's own figures)
    public static int NozzleCount = 8;
    public static double ZPpm = 100.0;
    public static int ZDownSign = -1;
    public static double ClearMm = 10.0;
    public static double MaxZMm = 45.0;
    public static double HoverMm = 5.0;
    public static bool CheckHover = true;
    public static double CrashSlackMm = 0.3;
    public static double HoverSlackMm = 0.02;
    public static double LateralTolMm = 0.5;
    public static double PpmX = 500.0;
    public static double PpmY = 500.0;
    public static int XSign = -1;
    public static double TopLinkX = 12.5;
    public static double TopLinkY = -3.25;
    public static double[] TrueOffX = new double[13];
    public static double[] TrueOffY = new double[13];
    public static double[] TipDelta = new double[13];
    public static double[] TrueBaseMs = new double[13];
    public static double[] TrueMsPerMm = new double[13];
    public static double UpFactor = 1.0;             // a lift's UP stroke takes this many times what its down stroke would (1: the same)
    public static double PocketRadiusMm = 4.0;
    public static double BedDepthMm = 41.0;
    public static double BoardX0 = 30.0;
    public static double BoardX1 = 330.0;
    public static double BoardY0 = 90.0;
    public static double BoardY1 = 260.0;
    public static double PlaneA = 0.002;
    public static double PlaneB = 0.001;
    public static double PlaneC = 9.7;
    public static double StrokeX = 680.0;
    public static double StrokeY = 520.0;
    public static List<SimPoint> Feeders = new List<SimPoint>();
    public static List<SimPoint> Targets = new List<SimPoint>();

    // ---------------------------------------------------------------- logs
    public static List<SimEvent> Timeline = new List<SimEvent>();
    public static List<SimViolation> Violations = new List<SimViolation>();
    private static Dictionary<string, bool> vioKeys = new Dictionary<string, bool>();
    public static List<SimReport> Pending = new List<SimReport>();
    public static int ZmcCalls = 0;
    public static int ZmcQueries = 0;

    // ---------------------------------------------------------------- the ZMC
    public static double[] Pos = new double[3];
    public static double[] Speed = new double[3];
    public static double[] Accel = new double[3];
    public static double[] Decel = new double[3];
    public static double[] FastDec = new double[3];
    public static double[] SRamp = new double[3];
    private static bool[] active = new bool[3];
    private static double[] start = new double[3];
    private static double[] span = new double[3];
    private static double[] sgn = new double[3];
    private static double[] t0 = new double[3];
    public static int Base = 0;
    public static bool Link = false;
    public static double LinkRatio = -1.0;
    private static double linkOff = 0.0;
    public static bool Wdog = false;
    public static bool ProgramRunning = false;
    public static bool Stall = false;
    public static bool Hang = false;
    public static double ShortNext = 0.0;           // the next X or Y MOVE ends this many counts short (dropped pulses)
    public static int RcCount = 0;
    public static int RcValue = 3;
    public static int RcOnAxis = -1;
    public static string ThrowOn = "";
    public static string RefusePrefix = "";
    public static int RefuseRc = 4;
    public static int LastRc = 0;
    public static double DeadAtMs = -1.0;            // from this time every ZMC call burns its timeout and gets no answer
    public static int DeadMode = 0;                  // 0: a non-zero code and no text; 1: the call throws
    public static double AlarmAtMs = -1.0;
    public static int AlarmAxis = 1;
    public static int AlarmBits = 256;
    public static Action<string> OnZmc = null;       // called as a ZMC call arrives, before the controller handles it
    public static Action<string> OnZmcDone = null;   // called after the controller handled it, before the answer returns
    public static List<string> StopMismatches = new List<string>();
    public static int MoveSerial = 0;
    public static double MaxRackMm = 0.0;

    // ---------------------------------------------------------------- the head board
    public static double[] ZFrom = new double[13];
    public static double[] ZTo = new double[13];
    public static double[] ZT0 = new double[13];
    public static double[] ZDur = new double[13];
    public static double[] ZMaxSeen = new double[13];
    public static bool[] MissingZ = new bool[13];
    public static long[] RSteps = new long[13];
    public static bool[] Valve = new bool[25];
    public static int VacuumOpens = 0;
    public static int BlowOpens = 0;
    public static int ValveFrames = 0;
    public static int Stop106Effect = 0;             // 0: 106r is ignored by the lifts, 1: it freezes them where they are
    public static int Stop106Count = 0;
    public static bool HeadRebooted = false;
    public static int RebootAcceptMoves = 0;
    private static int rebootLeft = 0;
    public static int IgnoredMoves = 0;
    public static int HeadSeq = 0;
    public static int HeadLossAt = 0;
    public static int HeadFrames = 0;
    public static int HeadSendFails = 0;
    public static bool HeadLinkDown = false;
    public static bool ZReports = false;
    public static int ZDownCmds = 0;
    public static int ZUpCmds = 0;
    public static int RCmds = 0;
    private static List<SimReport> zPending = new List<SimReport>();
    public static double MinAirMm = 1e9;

    // ---------------------------------------------------------------- the gantry board
    public static int[] FeederState = new int[81];
    public static int[] Strokes = new int[81];
    public static int[] FeederQs = new int[81];
    public static bool Pump = false;
    public static int PumpFrames = 0;
    public static int GantryFrames = 0;
    public static bool GantryLinkDown = false;
    public static int GantrySendFails = 0;
    public static List<string> Forbidden = new List<string>();

    // ---------------------------------------------------------------- the parts (plan step 20; opt-in: PartModel)
    public static bool PartModel = false;            // parts on the tape and in the nozzles are modelled
    public static double PickReachMm = 0.3;          // a nozzle picks a presented part when its tip is within this of the part's depth
    public static double BinRadiusMm = 8.0;          // a part let go within this of a bin's centre is in the bin
    public static List<SimPoint> Bins = new List<SimPoint>();
    public static bool[] Presented = new bool[81];   // a part sits at the feeder's pick pocket
    public static double[] FeederRestAt = new double[81];   // the model time the feeder was last released after being energised (-1e9: never)
    public static double[] FeederSettle = new double[81];   // each feeder's tape settle time the monitor holds a descent to (ms)
    public static bool[] StrokeBusy = new bool[81];  // frames of a stroke are still queued (set by the feeder worker's stand-in)
    public static bool[] Holding = new bool[13];     // a part is on the nozzle (physical truth)
    public static int[] HeldFrom = new int[13];
    public static int Picked = 0;
    public static int InBin = 0;
    public static int Lost = 0;
    public static int Skipped = 0;                   // a stroke completed while a part was already presented (the older part was advanced past)
    public static int QFrames = 0;                   // 01<n>q frames that reached the board
    public static int QFramesMoving = 0;             // ... of them while the gantry was moving
    public static int KFramesMoving = 0;             // 01<n>k frames that ended a stroke while the gantry was moving
    public static Action OnStep = null;              // called every 5 ms step of the model, before the monitors look (the feeder worker's stand-in)

    // ---------------------------------------------------------------- the board and its parts (plan step 21; opt-in: BoardModel, with PartModel)
    // A part let go over the board stays on it (BoardParts), at the angle it was picked at plus what its nozzle was turned since, at the height the
    // nozzle's tip let it go: on the surface (0 or less above it) is a placement, higher than PlaceHighTolMm is a fall (Dropped, and a monitor), and a
    // nozzle pressed deeper than the part's own thickness plus the press the executor was told, plus PressSlackMm, crushes the part (a monitor).
    public static bool BoardModel = false;
    public static double RStepsPerDeg = 17.778;
    public static double PressMm = 0.0;
    public static double PressSlackMm = 0.06;
    public static double PlaceHighTolMm = 0.3;
    public static double[] FeederThick = new double[81];    // the true thickness of the part a feeder presents (mm)
    public static double[] FeederAngle = new double[81];    // the angle the part lies at in the pocket (degrees)
    public static bool[] EmptyFeeder = new bool[81];        // a stroke presents nothing: the tape is empty
    public static double[] HeldThick = new double[13];
    public static double[] HeldAngle0 = new double[13];
    public static long[] HeldR0 = new long[13];
    public static List<SimBoardPart> BoardParts = new List<SimBoardPart>();
    public static int HandRemoved = 0;               // parts an operator took off a nozzle by hand

    // ---------------------------------------------------------------- stops seen
    public static bool StopSeen = false;
    public static double StopAt = -1.0;
    public static string StopWhat = "";

    // ---------------------------------------------------------------- monitor memory
    private static double prevX = 0.0;
    private static double prevY = 0.0;
    private static bool prevInit = false;
    private static bool[] below = new bool[13];

    public static void ResetAll() {
        Timeline.Clear(); Violations.Clear(); vioKeys.Clear(); Pending.Clear(); zPending.Clear(); StopMismatches.Clear(); Forbidden.Clear();
        ZmcCalls = 0; ZmcQueries = 0;
        for (int i = 0; i < 3; i++) {
            Pos[i] = 0.0; Speed[i] = 1e6; Accel[i] = 1e7; Decel[i] = 1e7; FastDec[i] = 1e7; SRamp[i] = 0.0;
            active[i] = false; start[i] = 0.0; span[i] = 0.0; sgn[i] = 1.0; t0[i] = 0.0;
        }
        Base = 0; Link = false; LinkRatio = -1.0; linkOff = 0.0; Wdog = false; ProgramRunning = false; Stall = false; Hang = false; ShortNext = 0.0;
        RcCount = 0; RcValue = 3; RcOnAxis = -1; ThrowOn = ""; RefusePrefix = ""; RefuseRc = 4; LastRc = 0;
        DeadAtMs = -1.0; DeadMode = 0; AlarmAtMs = -1.0; AlarmAxis = 1; AlarmBits = 256; OnZmc = null; OnZmcDone = null; MoveSerial = 0; MaxRackMm = 0.0;
        for (int n = 0; n < 13; n++) { ZFrom[n] = 0.0; ZTo[n] = 0.0; ZT0[n] = 0.0; ZDur[n] = 0.0; ZMaxSeen[n] = 0.0; MissingZ[n] = false; RSteps[n] = 0; below[n] = false; }
        for (int v = 0; v < 25; v++) Valve[v] = false;
        VacuumOpens = 0; BlowOpens = 0; ValveFrames = 0; Stop106Effect = 0; Stop106Count = 0; UpFactor = 1.0; HeadRebooted = false; RebootAcceptMoves = 0; rebootLeft = 0; IgnoredMoves = 0;
        HeadSeq = 0; HeadLossAt = 0; HeadFrames = 0; HeadSendFails = 0; HeadLinkDown = false; ZReports = false; ZDownCmds = 0; ZUpCmds = 0; RCmds = 0; LiftSets = 0; MinAirMm = 1e9;
        for (int f = 0; f < 81; f++) { FeederState[f] = 0; Strokes[f] = 0; FeederQs[f] = 0; }
        Pump = false; PumpFrames = 0; GantryFrames = 0; GantryLinkDown = false; GantrySendFails = 0;
        PartModel = false; Bins.Clear(); OnStep = null; Picked = 0; InBin = 0; Lost = 0; Skipped = 0; QFrames = 0; QFramesMoving = 0; KFramesMoving = 0;
        for (int f2 = 0; f2 < 81; f2++) { Presented[f2] = false; FeederRestAt[f2] = -1e9; FeederSettle[f2] = 0.0; StrokeBusy[f2] = false; }
        for (int n2 = 0; n2 < 13; n2++) { Holding[n2] = false; HeldFrom[n2] = 0; HeldThick[n2] = 0.0; HeldAngle0[n2] = 0.0; HeldR0[n2] = 0; }
        BoardModel = false; PressMm = 0.0; BoardParts.Clear(); HandRemoved = 0;
        for (int f3 = 0; f3 < 81; f3++) { FeederThick[f3] = 0.0; FeederAngle[f3] = 0.0; EmptyFeeder[f3] = false; }
        StopSeen = false; StopAt = -1.0; StopWhat = "";
        prevInit = false;
    }

    // The counters and the records the bring-up (head reset, ARM, datum) made are not the scenario's: they start from zero here. The
    // physical state (positions, lifts, R steps, valves, feeders, the stop and the violations) is NOT touched.
    public static void ClearCounters() {
        ZmcCalls = 0; ZmcQueries = 0; ValveFrames = 0; VacuumOpens = 0; BlowOpens = 0; ZDownCmds = 0; ZUpCmds = 0; RCmds = 0; LiftSets = 0;
        HeadFrames = 0; PumpFrames = 0; GantryFrames = 0; Stop106Count = 0; IgnoredMoves = 0;
        Forbidden.Clear(); StopMismatches.Clear(); MaxRackMm = 0.0;
        for (int f = 0; f < 81; f++) { FeederQs[f] = 0; Strokes[f] = 0; }
        for (int n = 0; n < 13; n++) { ZMaxSeen[n] = 0.0; }
        Picked = 0; InBin = 0; Lost = 0; Skipped = 0; QFrames = 0; QFramesMoving = 0; KFramesMoving = 0; HandRemoved = 0;
    }

    public static void AddFeeder(int no, double x, double y, double depth) {
        SimPoint p = new SimPoint(); p.No = no; p.X = x; p.Y = y; p.Depth = depth; Feeders.Add(p);
    }
    public static void AddTarget(double x, double y) {
        SimPoint p = new SimPoint(); p.No = 0; p.X = x; p.Y = y; p.Depth = 0.0; Targets.Add(p);
    }
    public static void AddBin(double x, double y) {
        SimPoint p = new SimPoint(); p.No = 0; p.X = x; p.Y = y; p.Depth = 0.0; Bins.Add(p);
    }

    // ---------------------------------------------------------------- logs
    private static void Log(string link, string text, bool left, bool delivered) {
        SimEvent e = new SimEvent(); e.At = Now; e.Link = link; e.Text = text; e.Left = left; e.Delivered = delivered;
        Timeline.Add(e);
    }
    public static void Violate(string kind, string key, string detail) {
        string k = kind + "|" + key;
        if (vioKeys.ContainsKey(k)) return;
        vioKeys[k] = true;
        SimViolation v = new SimViolation(); v.At = Now; v.Kind = kind; v.Key = key; v.Detail = detail;
        Violations.Add(v);
    }
    public static int ViolationCount(string kind) {
        int c = 0;
        for (int i = 0; i < Violations.Count; i++) { if (kind == "" || Violations[i].Kind == kind) c++; }
        return c;
    }
    public static string[] ViolationTexts() {
        string[] a = new string[Violations.Count];
        for (int i = 0; i < a.Length; i++) { SimViolation v = Violations[i]; a[i] = v.Kind + " [" + v.Key + "] at " + v.At.ToString("0.0", CultureInfo.InvariantCulture) + " ms: " + v.Detail; }
        return a;
    }
    public static int Mark() { return Timeline.Count; }
    // The index of the first timeline entry on a link whose text matches the regex, from an index; -1 when none.
    public static int Find(string link, string regex, int from) {
        Regex r = new Regex(regex, RegexOptions.CultureInvariant);
        for (int i = from < 0 ? 0 : from; i < Timeline.Count; i++) { if ((link == "" || Timeline[i].Link == link) && r.IsMatch(Timeline[i].Text)) return i; }
        return -1;
    }
    public static int Count(string link, string regex, int from, int to) {
        Regex r = new Regex(regex, RegexOptions.CultureInvariant);
        int c = 0;
        int end = (to < 0 || to > Timeline.Count) ? Timeline.Count : to;
        for (int i = from < 0 ? 0 : from; i < end; i++) { if ((link == "" || Timeline[i].Link == link) && r.IsMatch(Timeline[i].Text)) c++; }
        return c;
    }
    public static string[] Texts(string link, int from, int to) {
        List<string> o = new List<string>();
        int end = (to < 0 || to > Timeline.Count) ? Timeline.Count : to;
        for (int i = from < 0 ? 0 : from; i < end; i++) { if (link == "" || Timeline[i].Link == link) o.Add(Timeline[i].Link + " " + Timeline[i].Text); }
        return o.ToArray();
    }
    public static void Emit(string board, string text) {
        SimReport r = new SimReport(); r.Board = board; r.Text = text; r.At = Now; Pending.Add(r);
    }
    public static SimReport[] TakePending() {
        SimReport[] a = Pending.ToArray();
        Pending.Clear();
        return a;
    }

    // ---------------------------------------------------------------- time
    public static void Advance(double ms) {
        double left = ms;
        while (left > 0.0) {
            double step = left > 5.0 ? 5.0 : left;
            Now += step;
            left -= step;
            if (OnStep != null) OnStep();
            Physics();
        }
    }

    // ---------------------------------------------------------------- the gantry axes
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

    // The speed (counts/s) after tau seconds of the same move.
    private static double Vel(double s, double v, double a, double d, double tau) {
        if (s <= 0 || tau <= 0) return 0;
        double dA = v * v / (2 * a), dD = v * v / (2 * d);
        if (dA + dD <= s) {
            double ta = v / a, td = v / d, tc = (s - dA - dD) / v;
            double total = ta + tc + td;
            if (tau >= total) return 0;
            if (tau < ta) return a * tau;
            if (tau < ta + tc) return v;
            return d * (total - tau);
        } else {
            double vp = Math.Sqrt(2 * s / (1.0 / a + 1.0 / d));
            double ta = vp / a, td = vp / d;
            double total = ta + td;
            if (tau >= total) return 0;
            if (tau < ta) return a * tau;
            return d * (total - tau);
        }
    }

    private static double Cur(int ax) {
        if (ax == 2 && Link) return LinkRatio * Cur(1) + linkOff;
        if (!active[ax]) return Pos[ax];
        double total;
        double tau = (Now - t0[ax]) / 1000.0;
        Profile(span[ax], Speed[ax], Accel[ax], Decel[ax], tau, out total);
        if (!Hang && tau >= total) { Pos[ax] = start[ax] + sgn[ax] * span[ax]; active[ax] = false; return Pos[ax]; }
        if (Hang) return start[ax];
        return start[ax] + sgn[ax] * Profile(span[ax], Speed[ax], Accel[ax], Decel[ax], tau, out total);
    }

    public static double GantryXmm() { return XSign * Cur(0) / PpmX; }
    public static double GantryYmm() { return Cur(1) / PpmY; }
    public static long Dpos(int ax) { return (long)Math.Round(Cur(ax)); }
    public static bool GantryMoving() { Cur(0); Cur(1); return active[0] || active[1]; }
    public static double RackMm() { return Math.Abs((Cur(2) - LinkRatio * Cur(1)) - linkOff) / PpmY; }
    public static double Y1Y2SumMm() { return Math.Abs(Cur(1) + Cur(2)) / PpmY; }

    // RAPIDSTOP(2): every axis brakes on its OWN FASTDEC, and the Y2 link ends. Y1 and Y2 must carry the same figures, or they
    // stop at different points (racking); a mismatch is recorded.
    private static void RapidStop() {
        double v1 = 0.0;
        double travelled1 = 0.0;
        double remain1 = 0.0;
        double s1 = sgn[1];
        bool a1 = active[1];
        if (a1) {
            double total;
            double tau = (Now - t0[1]) / 1000.0;
            v1 = Vel(span[1], Speed[1], Accel[1], Decel[1], tau);
            travelled1 = Profile(span[1], Speed[1], Accel[1], Decel[1], tau, out total);
            remain1 = Math.Max(0.0, span[1] - travelled1);
        }
        double y1Now = Cur(1);
        double y2Now = Cur(2);
        // X
        if (active[0]) {
            double total0;
            double tau0 = (Now - t0[0]) / 1000.0;
            double v0 = Vel(span[0], Speed[0], Accel[0], Decel[0], tau0);
            double tr0 = Profile(span[0], Speed[0], Accel[0], Decel[0], tau0, out total0);
            double slide0 = Math.Min(Math.Max(0.0, span[0] - tr0), v0 * v0 / (2.0 * FastDec[0]));
            Pos[0] = start[0] + sgn[0] * (tr0 + slide0);
            active[0] = false;
        }
        if (a1) {
            double slide1 = Math.Min(remain1, v1 * v1 / (2.0 * FastDec[1]));
            double slide2 = Math.Min(remain1, v1 * v1 / (2.0 * FastDec[2]));
            if (Link && Math.Abs(FastDec[1] - FastDec[2]) > 0.5) StopMismatches.Add("FASTDEC Y1=" + FastDec[1].ToString("0", CultureInfo.InvariantCulture) + " Y2=" + FastDec[2].ToString("0", CultureInfo.InvariantCulture));
            double fin1 = y1Now + s1 * slide1;
            double fin2 = y2Now + LinkRatio * s1 * slide2;
            Pos[1] = fin1;
            Pos[2] = fin2;
            active[1] = false;
        } else {
            Pos[1] = y1Now;
            Pos[2] = y2Now;
        }
        Link = false;
        active[2] = false;
        double rack = Math.Abs(Pos[1] + Pos[2]) / PpmY;
        if (rack > MaxRackMm) MaxRackMm = rack;
    }

    // ---------------------------------------------------------------- the world
    public static double Contact(int n, double tx, double ty) {
        for (int i = 0; i < Feeders.Count; i++) {
            SimPoint f = Feeders[i];
            double dx = tx - f.X, dy = ty - f.Y;
            if (dx * dx + dy * dy <= PocketRadiusMm * PocketRadiusMm) return f.Depth + TipDelta[n];
        }
        if (tx >= BoardX0 && tx <= BoardX1 && ty >= BoardY0 && ty <= BoardY1) return PlaneA * tx + PlaneB * ty + PlaneC + TipDelta[n];
        return BedDepthMm + TipDelta[n];
    }
    public static double TipX(int n) { return GantryXmm() + TopLinkX + TrueOffX[n]; }
    public static double TipY(int n) { return GantryYmm() + TopLinkY + TrueOffY[n]; }

    // The feeder whose pick pocket the point (tx, ty) is in, or 0.
    public static int FeederAt(double tx, double ty) {
        for (int i = 0; i < Feeders.Count; i++) {
            SimPoint f = Feeders[i];
            double dx = tx - f.X, dy = ty - f.Y;
            if (dx * dx + dy * dy <= PocketRadiusMm * PocketRadiusMm) return f.No;
        }
        return 0;
    }
    // Whether a nozzle is physically down (below clear) in feeder f's pocket now.
    public static bool NozzleInFeeder(int f) {
        for (int n = 1; n <= NozzleCount; n++) {
            if (MissingZ[n]) continue;
            if (TrueZ(n) > ClearMm && FeederAt(TipX(n), TipY(n)) == f) return true;
        }
        return false;
    }
    public static bool NearBin(double tx, double ty) {
        for (int i = 0; i < Bins.Count; i++) {
            double dx = tx - Bins[i].X, dy = ty - Bins[i].Y;
            if (dx * dx + dy * dy <= BinRadiusMm * BinRadiusMm) return true;
        }
        return false;
    }
    public static bool OverBoard(double tx, double ty) {
        return tx >= BoardX0 && tx <= BoardX1 && ty >= BoardY0 && ty <= BoardY1;
    }
    // An operator takes a part off a nozzle by hand (the vacuum is not touched): it is neither in the bin nor on the board nor lost.
    public static bool RemoveByHand(int n) {
        if (!Holding[n]) return false;
        Holding[n] = false;
        HandRemoved++;
        return true;
    }
    // The vendor's reset homes the gantry; the model has no homing run, so it puts the gantry at the point the datum will name (counts follow).
    public static void PlaceGantry(double xMm, double yMm) {
        active[0] = false; active[1] = false; active[2] = false;
        Pos[0] = XSign * xMm * PpmX;
        Pos[1] = yMm * PpmY;
        Pos[2] = -Pos[1];
        Link = false;
        prevInit = false;
    }
    // A held part is let go (the vacuum closed): into the bin when the nozzle is over one, on the board when it is over the board and the board is
    // modelled (where it lies depends on how high the nozzle was), else lost.
    private static void ReleasePart(int n) {
        if (!Holding[n]) return;
        Holding[n] = false;
        double tx = TipX(n), ty = TipY(n);
        if (NearBin(tx, ty)) InBin++;
        else if (BoardModel && OverBoard(tx, ty)) {
            double z = TrueZ(n);
            double touch = Contact(n, tx, ty) - HeldThick[n];
            SimBoardPart bp = new SimBoardPart();
            bp.Nozzle = n; bp.Feeder = HeldFrom[n]; bp.X = tx; bp.Y = ty; bp.Z = z; bp.Thick = HeldThick[n];
            bp.DropMm = touch - z;
            bp.Angle = HeldAngle0[n] + (double)(RSteps[n] - HeldR0[n]) / RStepsPerDeg;
            bp.Dropped = bp.DropMm > PlaceHighTolMm;
            bp.At = Now;
            BoardParts.Add(bp);
            if (bp.Dropped) Violate("part_dropped_high", "n" + n + "|" + BoardParts.Count, "nozzle " + n + " let go of its part " + bp.DropMm.ToString("0.00", CultureInfo.InvariantCulture) + " mm above the board (more than " + PlaceHighTolMm.ToString("0.00", CultureInfo.InvariantCulture) + " mm) at X " + tx.ToString("0.0", CultureInfo.InvariantCulture) + ", Y " + ty.ToString("0.0", CultureInfo.InvariantCulture));
        }
        else {
            Lost++;
            Violate("part_dropped_off_bin", "n" + n + "|" + Lost, "nozzle " + n + " let go of its part at X " + tx.ToString("0.0", CultureInfo.InvariantCulture) + ", Y " + ty.ToString("0.0", CultureInfo.InvariantCulture) + ", which is not over a bin");
        }
    }

    private static double NearestTargetMm(double tx, double ty) {
        double best = 1e18;
        for (int i = 0; i < Feeders.Count; i++) { double dx = tx - Feeders[i].X, dy = ty - Feeders[i].Y; double d = Math.Sqrt(dx * dx + dy * dy); if (d < best) best = d; }
        for (int i = 0; i < Targets.Count; i++) { double dx = tx - Targets[i].X, dy = ty - Targets[i].Y; double d = Math.Sqrt(dx * dx + dy * dy); if (d < best) best = d; }
        return best;
    }

    public static double TrueZ(int n) {
        double dur = ZDur[n];
        if (dur <= 0.0 || Now >= ZT0[n] + dur) return ZTo[n];
        if (Now <= ZT0[n]) return ZFrom[n];
        return ZFrom[n] + (ZTo[n] - ZFrom[n]) * (Now - ZT0[n]) / dur;
    }
    public static int NozzlesBelow(double mm) {
        int c = 0;
        for (int n = 1; n <= NozzleCount; n++) { if (TrueZ(n) > mm) c++; }
        return c;
    }
    public static string[] LeftOn() {
        List<string> o = new List<string>();
        for (int f = 1; f <= 80; f++) { if (FeederState[f] == 1) o.Add("feeder " + f); }
        return o.ToArray();
    }

    // ---------------------------------------------------------------- the monitors, every physics step
    private static void Physics() {
        double x = Cur(0);
        double y = Cur(1);
        Cur(2);
        bool moving = prevInit && (Math.Abs(x - prevX) > 0.5 || Math.Abs(y - prevY) > 0.5);
        prevX = x; prevY = y; prevInit = true;
        double xmm = XSign * x / PpmX;
        double ymm = y / PpmY;
        if (xmm < -2.0 || xmm > StrokeX + 2.0 || ymm < -2.0 || ymm > StrokeY + 2.0) Violate("end_stop", "m" + MoveSerial, "the gantry is at X " + xmm.ToString("0.0", CultureInfo.InvariantCulture) + ", Y " + ymm.ToString("0.0", CultureInfo.InvariantCulture) + " mm, outside the machine");
        if (Link) { double rk = RackMm(); if (rk > MaxRackMm) MaxRackMm = rk; }
        for (int n = 1; n <= NozzleCount; n++) {
            if (MissingZ[n]) continue;
            double z = TrueZ(n);
            if (z > ZMaxSeen[n]) ZMaxSeen[n] = z;
            bool nowBelow = z > ClearMm;
            double tx = xmm + TopLinkX + TrueOffX[n];
            double ty = ymm + TopLinkY + TrueOffY[n];
            if (moving && nowBelow) Violate("drag", "n" + n + "|m" + MoveSerial, "nozzle " + n + " is " + z.ToString("0.00", CultureInfo.InvariantCulture) + " mm down while the gantry moves");
            if (nowBelow && !below[n]) {
                double miss = NearestTargetMm(tx, ty);
                if (miss > LateralTolMm) Violate("descent_off_target", "n" + n + "|m" + MoveSerial, "nozzle " + n + " goes below clear " + miss.ToString("0.00", CultureInfo.InvariantCulture) + " mm from the nearest pocket or place point (tip " + tx.ToString("0.00", CultureInfo.InvariantCulture) + ", " + ty.ToString("0.00", CultureInfo.InvariantCulture) + ")");
            }
            below[n] = nowBelow;
            if (PartModel && nowBelow) {
                int fIn = FeederAt(tx, ty);
                if (fIn > 0 && (FeederState[fIn] == 1 || StrokeBusy[fIn])) Violate("nozzle_in_stroking_feeder", "n" + n + "|f" + fIn + "|m" + MoveSerial, "nozzle " + n + " is down in feeder " + fIn + "'s pocket while that feeder is energised or has frames queued");
            }
            if (z > 0.5) {
                double contact = Contact(n, tx, ty);
                double air = contact - z;
                if (air < MinAirMm) MinAirMm = air;
                if (PartModel && !Holding[n] && Valve[n] && Pump) {
                    int fp = FeederAt(tx, ty);
                    if (fp > 0 && Presented[fp] && z >= contact - PickReachMm) { Holding[n] = true; HeldFrom[n] = fp; Presented[fp] = false; Picked++; HeldThick[n] = FeederThick[fp]; HeldAngle0[n] = FeederAngle[fp]; HeldR0[n] = RSteps[n]; }
                }
                if (BoardModel && Holding[n] && z > 0.5 && OverBoard(tx, ty)) {
                    double touchZ = contact - HeldThick[n];
                    if (z > touchZ + PressMm + PressSlackMm) Violate("part_crush", "n" + n + "|" + (int)Math.Round(z * 10), "nozzle " + n + " is " + z.ToString("0.00", CultureInfo.InvariantCulture) + " mm down on a part whose underside meets the board at " + touchZ.ToString("0.00", CultureInfo.InvariantCulture) + " mm (press " + PressMm.ToString("0.00", CultureInfo.InvariantCulture) + " mm)");
                }
                if (z > contact + CrashSlackMm) Violate("crash", "n" + n + "|" + (int)Math.Round(z * 10), "nozzle " + n + " is " + z.ToString("0.00", CultureInfo.InvariantCulture) + " mm down where the surface is at " + contact.ToString("0.00", CultureInfo.InvariantCulture) + " mm");
                else if (CheckHover && z > contact - HoverMm + HoverSlackMm) Violate("below_hover", "n" + n + "|" + (int)Math.Round(z * 10), "nozzle " + n + " is " + z.ToString("0.00", CultureInfo.InvariantCulture) + " mm down, closer to the surface (" + contact.ToString("0.00", CultureInfo.InvariantCulture) + " mm) than hover " + HoverMm.ToString("0.0", CultureInfo.InvariantCulture) + " mm");
            }
        }
        if (zPending.Count > 0) {
            for (int i = zPending.Count - 1; i >= 0; i--) {
                if (zPending[i].At <= Now) { SimReport r = zPending[i]; zPending.RemoveAt(i); Emit(r.Board, r.Text); }
            }
        }
    }

    // ---------------------------------------------------------------- stops seen on any link
    private static void NoteStop(string what) {
        if (!StopSeen) { StopSeen = true; StopAt = Now; StopWhat = what; }
    }
    public static void ClearStop() { StopSeen = false; StopAt = -1.0; StopWhat = ""; }
    private static void AfterStop(string what) {
        if (StopSeen) Violate("after_stop", what, what + " at " + Now.ToString("0.0", CultureInfo.InvariantCulture) + " ms, after the stop (" + StopWhat + " at " + StopAt.ToString("0.0", CultureInfo.InvariantCulture) + " ms)");
    }

    // ---------------------------------------------------------------- the ZMC link
    private static int Inside(string cmd, int from) {
        int close = cmd.IndexOf(')', from);
        return int.Parse(cmd.Substring(from, close - from), CultureInfo.InvariantCulture);
    }

    private static string Handle(string cmd) {
        if (cmd.StartsWith("?IDLE(", StringComparison.Ordinal)) { int ax = Inside(cmd, 6); Cur(ax); return active[ax] ? "0" : "-1"; }
        if (cmd.StartsWith("?DPOS(", StringComparison.Ordinal) || cmd.StartsWith("?MPOS(", StringComparison.Ordinal)) { int ax = Inside(cmd, 6); return Dpos(ax).ToString(CultureInfo.InvariantCulture); }
        if (cmd.StartsWith("?AXISSTATUS(", StringComparison.Ordinal)) { int ax = Inside(cmd, 12); if (AlarmAtMs >= 0.0 && Now >= AlarmAtMs && ax == AlarmAxis) return AlarmBits.ToString(CultureInfo.InvariantCulture); return "0"; }
        if (cmd.StartsWith("?LINK_AXIS(", StringComparison.Ordinal)) return Link ? "1" : "0";
        if (cmd == "?WDOG") return Wdog ? "1" : "0";
        if (cmd.StartsWith("?*task", StringComparison.Ordinal)) return ProgramRunning ? "Task:0 Running" : "";
        if (cmd.StartsWith("?UNITS(", StringComparison.Ordinal)) return "1";
        if (cmd.StartsWith("?MAX_SPEED(", StringComparison.Ordinal)) return "500000";
        if (cmd.StartsWith("BASE(", StringComparison.Ordinal)) { Base = Inside(cmd, 5); return ""; }
        if (cmd.StartsWith("CANCEL(", StringComparison.Ordinal)) {
            int m = Inside(cmd, 7);
            if (m == 2 && Base == 2) { if (Link) { Pos[2] = Cur(2); Link = false; } active[2] = false; return ""; }
            int ax = (m == 2) ? Base : m;
            if (ax >= 0 && ax < 3) { Pos[ax] = Cur(ax); active[ax] = false; }
            return "";
        }
        if (cmd == "RAPIDSTOP(2)") { RapidStop(); return ""; }
        if (cmd.StartsWith("MOVE(", StringComparison.Ordinal)) {
            long n = long.Parse(cmd.Substring(5, cmd.IndexOf(')') - 5), CultureInfo.InvariantCulture);
            if (RcCount > 0 && (RcOnAxis < 0 || RcOnAxis == Base)) { RcCount--; LastRc = RcValue; return ""; }
            if (!Wdog) Violate("move_drives_off", "m" + MoveSerial, "a MOVE reached the ZMC with the drives off (WDOG=0)");
            if (Stall || n == 0) return "";
            int ax = Base;
            if (ax == 2 && Link) { Violate("y2_moved_alone", "m" + MoveSerial, "a MOVE on Y2 while it is linked to Y1"); return ""; }
            double p = Cur(ax);
            double want = Math.Abs((double)n);
            if (ShortNext > 0.0 && ax != 2) { want = Math.Max(0.0, want - ShortNext); ShortNext = 0.0; }
            active[ax] = true; start[ax] = p; span[ax] = want; sgn[ax] = n > 0 ? 1 : -1; t0[ax] = Now;
            MoveSerial++;
            return "";
        }
        if (cmd.StartsWith("SPEED=", StringComparison.Ordinal)) { Speed[Base] = double.Parse(cmd.Substring(6), CultureInfo.InvariantCulture); return ""; }
        if (cmd.StartsWith("ACCEL=", StringComparison.Ordinal)) { Accel[Base] = double.Parse(cmd.Substring(6), CultureInfo.InvariantCulture); return ""; }
        if (cmd.StartsWith("DECEL=", StringComparison.Ordinal)) { Decel[Base] = double.Parse(cmd.Substring(6), CultureInfo.InvariantCulture); return ""; }
        if (cmd.StartsWith("FASTDEC=", StringComparison.Ordinal)) { FastDec[Base] = double.Parse(cmd.Substring(8), CultureInfo.InvariantCulture); return ""; }
        if (cmd.StartsWith("SRAMP=", StringComparison.Ordinal)) { SRamp[Base] = double.Parse(cmd.Substring(6), CultureInfo.InvariantCulture); return ""; }
        if (cmd.StartsWith("DPOS=", StringComparison.Ordinal) || cmd.StartsWith("MPOS=", StringComparison.Ordinal)) {
            if (cmd.StartsWith("DPOS=", StringComparison.Ordinal) && !active[Base] && !(Base == 2 && Link)) Pos[Base] = double.Parse(cmd.Substring(5), CultureInfo.InvariantCulture);
            return "";
        }
        if (cmd.StartsWith("CONNECT(", StringComparison.Ordinal)) {
            int comma = cmd.IndexOf(',');
            LinkRatio = double.Parse(cmd.Substring(8, comma - 8).Trim(), CultureInfo.InvariantCulture);
            if (Base == 2) { linkOff = Pos[2] - LinkRatio * Cur(1); Link = true; active[2] = false; }
            return "";
        }
        if (cmd == "WDOG=1") { Wdog = true; return ""; }
        if (cmd == "WDOG=0") { Wdog = false; return ""; }
        if (cmd.StartsWith("STOPTASK", StringComparison.Ordinal)) { ProgramRunning = false; return ""; }
        return "0";
    }

    // The entry point the server's Zmc-Exec calls instead of zmotion.dll.
    public static int ZMC_Execute(IntPtr handle, string cmd, int timeout, StringBuilder sb, int len) {
        ZmcCalls++;
        bool query = cmd.StartsWith("?", StringComparison.Ordinal);
        if (query) ZmcQueries++;
        if (OnZmc != null) OnZmc(cmd);
        if (DeadAtMs >= 0.0 && Now >= DeadAtMs) {
            if (!query) Log("zmc", cmd, true, false);
            Advance(timeout);
            if (DeadMode == 1) throw new InvalidOperationException("sim: the link is down");
            sb.Clear();
            return 6;
        }
        Advance(1.0);
        if (ThrowOn.Length > 0 && cmd.StartsWith(ThrowOn, StringComparison.Ordinal)) {
            if (!query) Log("zmc", cmd, true, false);
            throw new InvalidOperationException("sim: the call threw");
        }
        if (RefusePrefix.Length > 0 && cmd.StartsWith(RefusePrefix, StringComparison.Ordinal)) {
            if (!query) Log("zmc", cmd + " [refused rc " + RefuseRc + "]", true, false);
            LastRc = RefuseRc; sb.Clear(); return RefuseRc;
        }
        LastRc = 0;
        if (!query) {
            if (cmd == "RAPIDSTOP(2)") NoteStop("RAPIDSTOP(2)");
            if (cmd.StartsWith("MOVE(", StringComparison.Ordinal)) AfterStop("MOVE");
        }
        string answer = Handle(cmd);
        if (!query) Log("zmc", LastRc != 0 ? cmd + " [rc " + LastRc + "]" : cmd, true, LastRc == 0);
        sb.Clear();
        sb.Append(answer);
        if (OnZmcDone != null) OnZmcDone(cmd);
        return LastRc;
    }

    // ---------------------------------------------------------------- the head board link
    private static string[] forbiddenFrames = new string[] { "10185q", "10186k", "10187q", "101r", "10188k", "1025q", "102w" };
    private static void CheckForbidden(string board, string cmd) {
        for (int i = 0; i < forbiddenFrames.Length; i++) { if (cmd == forbiddenFrames[i]) { Forbidden.Add(board + " " + cmd); return; } }
    }
    private static int NozzleOfLetter(char c) {
        string up = "ABCDEFGHIJMN";
        int i = up.IndexOf(char.ToUpperInvariant(c));
        return i < 0 ? 0 : i + 1;
    }

    // One datagram to the head board. Returns whether it LEFT this PC (the board acknowledges nothing).
    public static bool HeadSend(string cmd) {
        HeadFrames++;
        CheckForbidden("head", cmd);
        if (HeadLinkDown) { Log("head", cmd, false, false); return false; }
        if (HeadSendFails > 0) { HeadSendFails--; Log("head", cmd, false, false); return false; }
        HeadSeq++;
        bool lost = (HeadLossAt > 0 && HeadSeq == HeadLossAt);
        Log("head", cmd, true, !lost);
        if (lost) return true;
        ProcessHead(cmd);
        return true;
    }

    private static void ProcessHead(string cmd) {
        if (cmd == "106r") {
            NoteStop("head 106r");
            Stop106Count++;
            if (Stop106Effect == 1) {
                for (int n = 1; n <= 12; n++) { double c = TrueZ(n); ZFrom[n] = c; ZTo[n] = c; ZDur[n] = 0.0; }
            }
            return;
        }
        if (cmd == "101w") {
            for (int n = 1; n <= 12; n++) {
                if (MissingZ[n]) continue;
                ZFrom[n] = 0.0; ZTo[n] = 0.0; ZDur[n] = 0.0;
            }
            HeadRebooted = false;
            for (int n = 1; n <= NozzleCount; n++) { if (!MissingZ[n]) Emit("head", "z" + n); }
            Emit("head", "P");
            return;
        }
        if (cmd.EndsWith("p", StringComparison.Ordinal) && !cmd.StartsWith("00", StringComparison.Ordinal)) return;
        Match m = Regex.Match(cmd, "^00(-?[0-9]+)([A-Za-z])$");
        if (!m.Success) return;
        long v = long.Parse(m.Groups[1].Value, CultureInfo.InvariantCulture);
        char letter = m.Groups[2].Value[0];
        if (letter == 'k' || letter == 'q') {
            ValveFrames++;
            int vn = (int)v;
            if (vn < 1 || vn > 24) return;
            if (letter == 'k') {
                AfterStop("valve " + vn + " open");
                Valve[vn] = true;
                if (vn <= 12) VacuumOpens++; else BlowOpens++;
            } else {
                Valve[vn] = false;
                if (vn <= 12 && PartModel) ReleasePart(vn);
            }
            return;
        }
        int noz = NozzleOfLetter(letter);
        if (noz == 0) return;
        if (char.IsUpper(letter)) { AfterStop("Z frame"); ZCommand(noz, v); }
        else { AfterStop("R frame"); RSteps[noz] += v; RCmds++; }
    }

    private static void ZCommand(int n, long wire) {
        if (MissingZ[n]) return;
        if (HeadRebooted) {
            if (rebootLeft > 0) rebootLeft--;
            else { IgnoredMoves++; return; }
        }
        double downMm = (double)wire * ZDownSign / ZPpm;
        double cur = TrueZ(n);
        double tgt = ZTo[n] + downMm;
        if (tgt < 0.0) tgt = 0.0;
        if (tgt > MaxZMm) tgt = MaxZMm;
        if (downMm > 0.0) {
            ZDownCmds++;
            ZDownChecks(n);
        } else ZUpCmds++;
        ZFrom[n] = cur; ZTo[n] = tgt; ZT0[n] = Now;
        ZDur[n] = (TrueBaseMs[n] + TrueMsPerMm[n] * Math.Abs(tgt - cur)) * (downMm > 0.0 ? 1.0 : UpFactor);
        if (ZReports) { SimReport r = new SimReport(); r.Board = "head"; r.Text = "z," + Math.Abs(wire).ToString(CultureInfo.InvariantCulture) + ",s"; r.At = Now + ZDur[n]; zPending.Add(r); }
    }

    // The monitors a Z move DOWN is judged by, at the moment it starts (the vendor frame's, and the head PLC mirror's below): a Z down while the gantry
    // moves, and with the parts model a nozzle going down over a feeder whose stroke has not settled.
    private static void ZDownChecks(int n) {
        if (GantryMoving()) Violate("z_down_moving", "n" + n + "|m" + MoveSerial, "a Z-down frame for nozzle " + n + " reached the head board while the gantry was moving");
        if (PartModel) {
            int fz = FeederAt(TipX(n), TipY(n));
            if (fz > 0 && (FeederState[fz] == 1 || StrokeBusy[fz] || Now - FeederRestAt[fz] < FeederSettle[fz])) Violate("descent_before_settle", "n" + n + "|f" + fz + "|m" + MoveSerial, "a Z-down frame for nozzle " + n + " reached the head board over feeder " + fz + " " + (Now - FeederRestAt[fz]).ToString("0", CultureInfo.InvariantCulture) + " ms after its stroke ended (settle " + FeederSettle[fz].ToString("0", CultureInfo.InvariantCulture) + " ms), or while it is energised or has frames queued");
        }
    }

    // Step S12b: the count mirror of the head PLC fake (scripts/sim/head_plc_sim.ps1). The fake's PLC starts a Z move to a target (mm down, positive
    // down) that takes durMs, and the PHYSICAL lift follows it from where it is now, so the monitors (drag, z_down_moving, crash and the rest) see a
    // lift in motion and, once the time has passed, at its count's target. A move deeper than the last target is judged as a Z-down frame is.
    // NO head frame is counted, logged or checked (HeadFrames, ZDownCmds and the timeline are untouched: the PLC is not the head board's UDP link),
    // and the vendor board's reboot and missing-lift switches are not consulted. This is the author's model of a lift, not a measurement of one.
    public static int LiftSets = 0;
    public static void SetLift(int n, double downMm, double durMs) {
        if (n < 1 || n > 12) return;
        double cur = TrueZ(n);
        double tgt = downMm;
        if (tgt < 0.0) tgt = 0.0;
        if (tgt > MaxZMm) tgt = MaxZMm;
        LiftSets++;
        if (tgt > ZTo[n] + 1e-9) ZDownChecks(n);
        ZFrom[n] = cur; ZTo[n] = tgt; ZT0[n] = Now;
        ZDur[n] = durMs;
    }

    // The head board restarts: it announces itself, and its lifts take rebootLeft more moves, then ignore motion until 101w.
    public static void RebootHead() {
        HeadRebooted = true;
        rebootLeft = RebootAcceptMoves;
        Emit("head", "OK");
    }

    // ---------------------------------------------------------------- the gantry board link
    public static bool GantrySend(string cmd) {
        GantryFrames++;
        CheckForbidden("gantry", cmd);
        if (GantryLinkDown) { Log("gantry", cmd, false, false); return false; }
        if (GantrySendFails > 0) { GantrySendFails--; Log("gantry", cmd, false, false); return false; }
        Log("gantry", cmd, true, true);
        if (cmd == "101n" || cmd == "102n" || cmd == "106r") { NoteStop("gantry " + cmd); return true; }
        if (cmd == "10188q") { PumpFrames++; AfterStop("pump on"); Pump = true; return true; }
        if (cmd == "10188k") { PumpFrames++; Pump = false; return true; }
        Match m = Regex.Match(cmd, "^01([0-9]+)([kq])$");
        if (m.Success) {
            int f = int.Parse(m.Groups[1].Value, CultureInfo.InvariantCulture);
            if (f < 1 || f > 80) return true;
            if (m.Groups[2].Value == "q") {
                AfterStop("feeder " + f + " 01" + f + "q");
                if (PartModel && NozzleInFeeder(f)) Violate("stroke_under_nozzle", "f" + f + "|t" + (int)Now, "feeder " + f + " was energised while a nozzle is physically down in its pocket");
                FeederQs[f]++; FeederState[f] = 1;
                QFrames++;
                if (GantryMoving()) QFramesMoving++;
            } else {
                if (FeederState[f] == 1) {
                    Strokes[f]++;
                    FeederRestAt[f] = Now;
                    if (GantryMoving()) KFramesMoving++;
                    if (PartModel && !EmptyFeeder[f]) { if (Presented[f]) Skipped++; Presented[f] = true; }
                }
                FeederState[f] = 0;
            }
        }
        return true;
    }

    public static string StreamText() {
        return "x," + Dpos(0).ToString(CultureInfo.InvariantCulture) + "," + Dpos(1).ToString(CultureInfo.InvariantCulture) + ",s";
    }
}

// The entry point zmotion.dll has: the server's Zmc-Exec calls it with the handle, the command, the timeout, a StringBuilder and its length.
public static class ZmcHardware {
    public static int ZMC_Execute(IntPtr handle, string cmd, int timeout, StringBuilder sb, int len) {
        return MachineSim.ZMC_Execute(handle, cmd, timeout, sb, len);
    }
}
'@

if (-not ('MachineSim' -as [type])) { Add-Type -TypeDefinition $script:MachineSimSource -Language CSharp }

# The test hands over the opened server source (scripts/lib/load_server.ps1: Open-ServerSource) as $SimSrv or $srv.
if ($null -eq $script:SimSrv) { $script:SimSrv = $srv }
if ($null -eq $script:SimSrv) { throw "machine_sim.ps1 needs the server source: set `$SimSrv (or `$srv) to Open-ServerSource's result before dot-sourcing it" }

# =====================================================================================================================
# The stand-ins. Each replaces one I/O function of the server; everything else the executor and the server's primitives call is the
# server's own code. Defined here, at the top level of the file, so that they are defined in the caller's script scope, AFTER the
# server's functions and therefore over them.
# =====================================================================================================================

$script:simJournal = New-Object System.Collections.ArrayList
$script:simFaults = New-Object System.Collections.ArrayList
$script:simStreamOn = $true
# Whether the model's CONSOLE is looking: a page that polls /api/status all the time a run goes (the real page does, every 250 ms). While it is
# $true every tick stamps the server's console-presence time ($script:consolePollMs, which Add-WaitingRequest stamps for a real status poll),
# so a run on the model is not paused by the console-presence check (plan step 19, 10 s of silence) for taking longer than 10 s of model
# time, which the long runs of these tests do. A test of the presence pause itself sets it to $false (scripts/test_cycle_http.ps1 does not use
# this tick and drives the real request loop, so it has its own console).
$script:simConsoleOn = $true
$script:simHeadPingOk = $true
$script:simConnectTries = 0
$script:simTicks = 0
$script:simSleeps = 0
$script:simHeadHook = $null
$script:simGantryHook = $null
$script:simHeadDoneHook = $null
$script:simGantryDoneHook = $null
if ($null -eq $script:simDir) { $script:simDir = "" }
$script:simWorld = $null
$script:simPlan = $null

# A watch on the simulated clock, for the one Stopwatch the head reset makes (patched into Invoke-HeadInit below).
function New-SimWatch { return (New-Object SimWatch) }

# The server's monotonic clock is the model's.
function Get-MonoMs { return [double][MachineSim]::Now }

# Time passes only by the model: a sleep advances it (and the reports the boards sent meanwhile are taken in).
function Start-Sleep {
    param([int]$Milliseconds = 0, [int]$Seconds = 0)
    $script:simSleeps++
    Advance-Sim ([double]$Milliseconds + 1000.0 * [double]$Seconds)
}
function Advance-Sim([double]$ms) {
    [MachineSim]::Advance($ms)
    Sync-SimReports
}

# The two board senders: a datagram goes to the model, and the answer is whether it LEFT (the boards acknowledge nothing).
function Send-Head-Udp([string]$cmd) {
    if ($null -ne $script:simHeadHook) { & $script:simHeadHook $cmd }
    $left = [bool][MachineSim]::HeadSend($cmd)
    if (-not $left) { $script:headUdpError = "the simulated link is down" }
    if ($left -and $null -ne $script:simHeadDoneHook) { & $script:simHeadDoneHook $cmd }
    return $left
}
function Send-Gantry-Udp([string]$cmd) {
    if ($null -ne $script:simGantryHook) { & $script:simGantryHook $cmd }
    $left = [bool][MachineSim]::GantrySend($cmd)
    if (-not $left) { $script:gantryUdpError = "the simulated link is down" }
    if ($left -and $null -ne $script:simGantryDoneHook) { & $script:simGantryDoneHook $cmd }
    return $left
}

# Nothing here pings, binds, connects or reads a file the test did not write.
# ... except what a scenario sets in $script:simPortProblems (an address -> the problem text), for the one port the cycle's feeder stroke asks about.
$script:simPortProblems = @{}
function Get-BoardPortProblem([string]$ip) {
    if ($null -ne $script:simPortProblems -and $script:simPortProblems.ContainsKey([string]$ip)) { return [string]$script:simPortProblems[[string]$ip] }
    return ""
}
function Test-SwitchHomeAvailable { return $false }
function Get-ZLogStamp { return $null }
function Add-ZLogCommand { }
function Add-ZLogReport { }
function Add-JournalCount { }
function Write-JournalZmcError { }
function Write-JournalZmcConnect { }
function Save-MachineState { return $false }
function Test-StopRequested { return $false }
function Try-ConnectZmc { param([switch]$NoRelink) $script:simConnectTries++; return $false }

# The journal and the faults are recorders: the test reads what the executor and the server wrote.
function Write-Journal([string]$kind, [string]$msg = "", $data = $null, [string]$subj = "") {
    [void]$script:simJournal.Add([pscustomobject]@{ kind = $kind; msg = $msg; data = $data; subj = $subj; at = [MachineSim]::Now })
}
function Write-JournalException($caught, [string]$route, [string]$method) {
    [void]$script:simFaults.Add("exception in " + $route + ": " + [string]$caught)
}
function Write-TickFault($err, [string]$where) {
    [void]$script:simFaults.Add("tick fault in " + $where + ": " + [string]$err)
}

# The head board's ping, as a flag: no ICMP leaves this PC. While it is OK the answer is Success and the trust window is kept fresh,
# as the tick's ping keeps it in the server.
function Set-SimHeadPing([bool]$ok) {
    $script:simHeadPingOk = $ok
    $t = [double](Get-MonoMs)
    if ($null -eq $script:headPing) { $script:headPing = New-HeadPingState }
    $script:headPing.status = $(if ($ok) { 'Success' } else { 'TimedOut' })
    $script:headPing.checkedMs = $t
    if ($ok) { $script:headPing.seenMs = $t } else { $script:headPing.seenMs = $t - 60000.0 }
}
function Update-HeadPing($now = $null) {
    if ($null -eq $now) { $now = [double](Get-MonoMs) }
    if ($null -eq $script:headPing) { $script:headPing = New-HeadPingState }
    $script:headPing.checkedMs = $now
    if ($script:simHeadPingOk) { $script:headPing.status = 'Success'; $script:headPing.seenMs = $now } else { $script:headPing.status = 'TimedOut' }
}
function Invoke-HeadPingNow {
    Update-HeadPing
    return [string]$script:headPing.status
}
function Start-HeadPing { throw "the simulator never pings" }

# =====================================================================================================================
# The feeder worker's stand-in (plan step 20). The server's worker ($feederWorker in webui-server.ps1) runs in a runspace of its own on the
# wall clock and its own socket; neither exists here. This is ONE PASS of its loop body, on the model's clock, with the datagram handed to
# the model's gantry board: the same rule for which frame is due (a stroke's last "k" waits for its "q" to have gone, and then for the
# interval), the same oldest-first order, the same failure handling (a frame that cannot be sent marks its stroke failed and counts a send
# error), and the same rule for the rest stamp (the final "k" of a stroke whose frames all left, with no later frame queued for the feeder).
# Called every 5 ms step of the model ([MachineSim]::OnStep, installed by Reset-SimWorld @{ pick = $true }) and by nothing else, so it is
# atomic with respect to a STOP, as the real worker is (a stop takes the queue's lock). It also tells the model which feeders have frames
# queued (StrokeBusy). This is the author's copy of the worker, not the worker: test_feeder_stop.ps1 and test_event_log.ps1 run the
# real one, and scripts/test_cycle_pick.ps1 checks this copy against the same cases.
# =====================================================================================================================

$script:simBusyFeeders = @{}
# A scenario's hook ($script:simStepHook, a scriptblock) is called at the top of every pass, i.e. every 5 ms step of the model and BETWEEN two
# passes of the worker, which is where a STOP can land on the real worker too (it holds the queue's lock while it takes a frame). The hook is
# not re-entered while it runs (a stop sleeps, and a sleep steps the model).
$script:simInStepHook = $false
function Invoke-SimFeederPass {
    if ($null -ne $script:simStepHook -and -not $script:simInStepHook) {
        $script:simInStepHook = $true
        try { & $script:simStepHook } finally { $script:simInStepHook = $false }
    }
    $sync = $script:feederSync
    if ($null -eq $sync -or $null -eq $sync.queue) { return }
    # The feeders with frames queued, for the model's monitors.
    if ($script:simBusyFeeders.Count -gt 0 -or $sync.queue.Count -gt 0) {
        foreach ($k in @($script:simBusyFeeders.Keys)) { [MachineSim]::StrokeBusy[[int]$k] = $false }
        $script:simBusyFeeders = @{}
        foreach ($e in @($sync.queue)) { [MachineSim]::StrokeBusy[[int]$e.feeder] = $true; $script:simBusyFeeders[[int]$e.feeder] = $true }
    }
    if ($sync.queue.Count -eq 0) { return }
    $now = Get-SimUtcNow
    [System.Threading.Monitor]::Enter($sync.queue.SyncRoot)
    try {
        if (-not $sync.halt) {
            $due = @()
            for ($i = $sync.queue.Count - 1; $i -ge 0; $i--) {
                $e = $sync.queue[$i]
                $ready = $e.due -le $now
                if ($ready -and $e.last -and $null -ne $e.stroke) {
                    $ready = $null -ne $e.stroke.qAt -and $now -ge $e.stroke.qAt.AddMilliseconds($e.stroke.gap)
                }
                if ($ready) {
                    $due += ,$e
                    $sync.queue.RemoveAt($i)
                }
            }
            for ($a = 1; $a -lt $due.Count; $a++) {
                $x = $due[$a]; $b = $a - 1
                while ($b -ge 0 -and $due[$b].due -gt $x.due) { $due[$b + 1] = $due[$b]; $b-- }
                $due[$b + 1] = $x
            }
            for ($j = 0; $j -lt $due.Count; $j++) {
                $f = $due[$j]
                $sent = [bool][MachineSim]::GantrySend([string]$f.cmd)
                if (-not $sent) { try { $sync.sendErrors[[int]$f.feeder] = [long]$sync.sendErrors[[int]$f.feeder] + 1 } catch { } }
                if ($null -eq $f.stroke) { continue }
                if (-not $sent) { $f.stroke.failed = $true }
                if (-not $f.last) { $f.stroke.qAt = (Get-SimUtcNow); continue }
                if ($f.stroke.failed -or $null -eq $sync.restAt) { continue }
                $more = $false
                for ($m = $j + 1; $m -lt $due.Count; $m++) { if ($due[$m].feeder -eq $f.feeder) { $more = $true } }
                foreach ($e in $sync.queue) { if ($e.feeder -eq $f.feeder) { $more = $true } }
                if (-not $more) { $sync.restAt[[int]$f.feeder] = (Get-SimUtcNow).Ticks }
            }
        }
    } finally { [System.Threading.Monitor]::Exit($sync.queue.SyncRoot) }
}

# =====================================================================================================================
# The listener's side: what a board says reaches $boardRx as it does in the server's listener (the same decoder, the same
# counters, the same queues, under the same lock), with the sender's address deciding the board. The time stamp is the one the
# board spoke at, not the one the tick takes it in at.
# =====================================================================================================================

function Sync-SimReports {
    $pending = [MachineSim]::TakePending()
    foreach ($p in $pending) { Add-SimBoardReport ([string]$p.Board) ([string]$p.Text) ([double]$p.At) }
}

function Add-SimBoardReport([string]$board, [string]$text, [double]$at) {
    $s = $script:boardRx
    if ($null -eq $s) { return }
    $ip = [string]$HeadIp
    if ($board -eq 'gantry') { $ip = [string]$GantryIp } elseif ($board -eq 'foreign') { $ip = '203.0.113.9' }
    $r = $null
    try { $r = ConvertFrom-BoardReport $ip $text } catch { $r = $null }
    if ($null -eq $r) { $r = @{ board = 'foreign'; kind = 'word'; text = $text } }
    $b = [string]$r.board
    $kind = [string]$r.kind
    $mono = [Math]::Round($at, 2)
    $utc = (New-Object DateTime 2026, 10, 22, 9, 0, 0, ([System.DateTimeKind]::Utc)).AddMilliseconds($at - 100000.0).ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
    [System.Threading.Monitor]::Enter($s.lock)
    try {
        $seq = [long]$s.seq + 1
        $s.seq = $seq
        $st = $s.stats[$b]
        $st.n = [long]$st.n + 1
        $st.lastMono = $mono; $st.lastUtc = $utc; $st.lastText = $text; $st.lastKind = $kind
        $st.lastIp = $ip; $st.lastPort = 6666
        if ($b -eq 'foreign') {
            # Counted above, and nothing more.
        } elseif ($kind -eq 'heartbeat') {
            $st.heartbeats = [long]$st.heartbeats + 1
        } elseif ($kind -eq 'gantry_pos' -and $b -eq 'gantry') {
            $st.stream = [long]$st.stream + 1
            $s.gantryPos = @{ x = $r.x; y = $r.y; text = $text; mono_ms = $mono; utc = $utc; seq = $seq }
        } else {
            $r.seq = $seq; $r.mono_ms = $mono; $r.utc = $utc; $r.ip = $ip; $r.port = 6666; $r.len = $text.Length
            $q = $s.queues[$b]
            while ($q.Count -ge [int]$s.cap) { [void]$q.Dequeue(); $st.dropped = [long]$st.dropped + 1 }
            $q.Enqueue($r)
            $st.queued = [long]$st.queued + 1
            $st.wordMono = $mono; $st.wordUtc = $utc; $st.wordText = $text; $st.wordKind = $kind
            if ($kind -eq 'link_up') { $st.linkUps = [long]$st.linkUps + 1; $st.linkUpMono = $mono; $st.linkUpUtc = $utc }
            if ($kind -eq 'start_request' -or $kind -eq 'widen_request' -or $kind -eq 'outputs_request') {
                $s.tokens[$text] = [long]$s.tokens[$text] + 1
                $s.lastToken = @{ board = $b; token = $text; kind = $kind; utc = $utc; mono_ms = $mono; seq = $seq }
            }
        }
    } finally { [System.Threading.Monitor]::Exit($s.lock) }
}

# A board says something to this PC now (the models' own emissions - z1..zN, P, z,<p>,s, OK - come through the model).
function Send-SimBoardWord([string]$board, [string]$text) {
    [MachineSim]::Emit($board, $text)
    Sync-SimReports
}

# =====================================================================================================================
# The real code, patched or lifted: the head reset with its Stopwatch on the model's clock, and the second stop door's own
# functions (taken from the door worker's text in webui-server.ps1), so a STOP the door accepts is the door's code, not a copy.
# =====================================================================================================================

. ([scriptblock]::Create((Get-ServerFunctionText $script:SimSrv @('Invoke-HeadInit')).Replace('[System.Diagnostics.Stopwatch]::StartNew()', '(New-SimWatch)')))

# The feeder worker's clock is the UTC wall clock (the stroke's due times, its rest stamp): in the model it is the model's, so that a stroke's
# frames fall when the model says and Test-FeederAtRest measures on the same clock. Add-FeederStroke and Test-FeederAtRest are the server's own
# text with [datetime]::UtcNow replaced; the worker itself does not run (Invoke-SimFeederPass below is its loop body on this clock).
$script:simUtcBase = New-Object DateTime 2026, 10, 22, 9, 0, 0, ([System.DateTimeKind]::Utc)
function Get-SimUtcNow { return $script:simUtcBase.AddMilliseconds([MachineSim]::Now - 100000.0) }
$script:simFeederText = Get-ServerFunctionText $script:SimSrv @('Add-FeederStroke', 'Test-FeederAtRest')
if (([regex]::Matches($script:simFeederText, [regex]::Escape('[datetime]::UtcNow'))).Count -ne 2) { throw "Add-FeederStroke and Test-FeederAtRest no longer read [datetime]::UtcNow twice: the simulator's clock patch must be looked at" }
. ([scriptblock]::Create($script:simFeederText.Replace('[datetime]::UtcNow', '(Get-SimUtcNow)')))

$script:simDoorNames = @('Send-SentinelFrame', 'Add-SentinelFrame', 'Limit-SentinelText', 'Invoke-SentinelDoor')
$script:simDoorAssign = $script:SimSrv.server.top | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $_.Left.VariablePath -and $_.Left.VariablePath.UserPath -eq 'stopSentinelWorker' } | Select-Object -First 1
$script:simDoorFns = @()
if ($null -ne $script:simDoorAssign) {
    $script:simDoorFns = @($script:simDoorAssign.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $script:simDoorNames -contains $n.Name }, $true))
}
$script:simDoorText = ($script:simDoorFns | ForEach-Object { $_.Extent.Text }) -join "`n`n"
# The worker's $s is the stop state; here it is the test's $stopSync, whichever the scenario made last.
$script:simDoorText = [regex]::Replace($script:simDoorText, '\$s(?![A-Za-z0-9_])', '$script:stopSync')
if ($script:simDoorFns.Count -eq $script:simDoorNames.Count) { . ([scriptblock]::Create($script:simDoorText)) }

# A STOP the second door accepts, at this instant: the door's own frames go out (its feeders' rest frames, 106r to the head board, the
# closing frame of every open blow pair, then 101n, 102n and 106r to the gantry board), and the main thread carries the stop out
# at its next pass (Invoke-SentinelStopOutside). Returns nothing.
function Invoke-SimDoorStop([string]$source = "simulator") {
    $script:doorFrameCount = 0
    $script:doorNotSentCount = 0
    Invoke-SentinelDoor $source
}

# A STOP on the main route (/api/stop): the stop core, then the sync, as the route does. Returns nothing.
function Invoke-SimOperatorStop {
    $null = Invoke-SoftwareStop
    $null = Sync-Hardware-State
}

# =====================================================================================================================
# The world's data: the nozzle calibration, cycle.json, feeders.json and a run plan, in the shapes the server's own readers
# accept (they are the validator's fixtures: scripts/test_run_plan.ps1).
# =====================================================================================================================

function ConvertTo-SimJson($v) {
    if ($null -eq $v) { return 'null' }
    if ($v -is [bool]) { if ($v) { return 'true' } else { return 'false' } }
    if ($v -is [string]) {
        $t = $v.Replace('\', '\\').Replace('"', '\"').Replace("`n", '\n').Replace("`r", '\r').Replace("`t", '\t')
        return ('"' + $t + '"')
    }
    if ($v -is [System.Collections.IDictionary]) {
        $parts = New-Object System.Collections.ArrayList
        foreach ($k in $v.Keys) { [void]$parts.Add((ConvertTo-SimJson ([string]$k)) + ':' + (ConvertTo-SimJson $v[$k])) }
        return ('{' + ($parts -join ',') + '}')
    }
    if ($v -is [System.Collections.IEnumerable]) {
        $parts = New-Object System.Collections.ArrayList
        foreach ($x in $v) { [void]$parts.Add((ConvertTo-SimJson $x)) }
        return ('[' + ($parts -join ',') + ']')
    }
    if ($v -is [double] -or $v -is [single] -or $v -is [decimal]) { return ([double]$v).ToString('R', [System.Globalization.CultureInfo]::InvariantCulture) }
    return ([string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0}', $v))
}
function Write-SimText([string]$path, [string]$text) { [System.IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($false))) }

function New-SimCalib {
    $off = @{ 1 = @(0.0, 0.0); 2 = @(22.25, -0.05); 3 = @(44.2, 0.2); 4 = @(66.1, 0.15); 5 = @(88.0, -0.25); 6 = @(110.1, -0.05); 7 = @(132.0, 0.25); 8 = @(154.0, -0.05) }
    $nz = [ordered]@{}
    foreach ($n in 1..8) {
        $nz[[string]$n] = [ordered]@{ id = $n; offset_x_mm = $off[$n][0]; offset_y_mm = $off[$n][1]; calibrated = $true; offset_source = 'bottom camera' }
    }
    return [ordered]@{ offset_frame = 'nozzle_1'; top_link = [ordered]@{ x_mm = 12.5; y_mm = -3.25 }; nozzles = $nz }
}
function New-SimPoint([double]$x, [double]$y, [double]$d, [int]$n) {
    return [ordered]@{ x_mm = $x; y_mm = $y; depth_mm = $d; nozzle = $n; at = '2026-10-21T09:10:00.0000000Z'; job = 'J'; datum_id = 'D1'; offset_measured = $true }
}
# The cycle file: a perfect board plane, z = 10 + 0.002 (x - 100) + 0.001 (y - 100) (touched at four corners), tips for four nozzles, and
# the timing models the simulator's machine is told (a fast lift and a fast R, so a run is a few hundred ticks).
function New-SimCycle([double]$zBaseMs = 100.0, [double]$zMsPerMm = 20.0) {
    $c = New-CycleDefaults
    $c.ref_nozzle = 1
    $c.tips['2'] = [ordered]@{ delta_mm = -0.35; source = 'touch' }
    $c.tips['3'] = [ordered]@{ delta_mm = 0.2; source = 'touch' }
    $c.tips['4'] = [ordered]@{ delta_mm = 0.1; source = 'bottom_focus' }
    $c.z_timing = [ordered]@{ base_ms = $zBaseMs; ms_per_mm = $zMsPerMm; source = 'measured' }
    $c.r_timing = [ordered]@{ base_ms = 80.0; ms_per_deg = 1.0; source = 'measured' }
    $c.packages['0402'] = [ordered]@{ thickness_mm = 0.35; source = 'measured' }
    $c.packages['0603'] = [ordered]@{ thickness_mm = 0.45; source = 'measured' }
    $c.packages['0805'] = [ordered]@{ thickness_mm = 0.6; source = 'measured' }
    $c.board.points = @(
        (New-SimPoint 40 100 9.88 1), (New-SimPoint 300 100 10.4 1), (New-SimPoint 40 250 10.03 1), (New-SimPoint 300 250 10.55 1)
    )
    $c.reject = [ordered]@{ x_mm = 620.0; y_mm = 60.0; drop_depth_mm = 8.0; datum_id = 'D1'; datum_source = 'switch_home'; at = '2026-10-21T09:15:00.0000000Z' }
    return $c
}
function New-SimFeeder([double]$x, [double]$y, [double]$depth, [double]$angle) {
    $r = New-FeederRecord
    $r.x_mm = $x; $r.y_mm = $y; $r.xy_source = 'taught_topcam'; $r.datum_source = 'switch_home'; $r.datum_id = 'D1'; $r.taught_at = '2026-10-21T08:15:30.0000000Z'
    $r.pocket_angle_deg = $angle; $r.pocket_angle_source = 'operator'
    $r.pick_depth_mm = $depth; $r.depth_source = 'touch'; $r.depth_nozzle = 1; $r.depth_delta_mm = 0.0; $r.depth_at = '2026-10-21T08:20:00.0000000Z'
    $r.interval_ms = 50; $r.interval_source = 'operator'; $r.tape_settle_ms = 50; $r.tape_settle_source = 'operator'
    $r.kind = 'pneumatic'; $r.advance = 'before_pick'; $r.advance_source = 'operator'; $r.enabled = $true
    return $r
}
function New-SimFeeders {
    $f = [ordered]@{ version = 1; feeders = [ordered]@{} }
    $f.feeders['3'] = New-SimFeeder 200.0 40.0 20.0 0.0
    $f.feeders['5'] = New-SimFeeder 220.0 40.0 19.5 90.0
    $f.feeders['7'] = New-SimFeeder 240.0 40.0 20.25 0.0
    return $f
}

# One run plan of $Boards boards of $Parts parts. Part j of a board takes nozzle (j mod 4) + 1 and the feeder 3, 3, 5, 7, 3, 3, ... and goes
# to x = 110 + 10 j + 100 k, y = 120 + 6 (j mod 3), with the angle 0, 90, -90, 180 (the pockets' angles are 0, 0, 90, 0, so part 0 needs no R
# turn and part 1 turns R by 90 degrees). A batch is at most $Batch parts of one board, with distinct nozzles.
# The package of each feeder in New-SimPlan's plans (the part a feeder presents is of this package, whose thickness the board model uses).
$script:simFeederPkg = @{ 3 = '0402'; 5 = '0603'; 7 = '0805' }
function New-SimPlan([int]$Boards = 1, [int]$Parts = 2, [int]$Batch = 4, [bool]$PauseEach = $false, [string]$Mode = 'air', [string]$PartCheck = 'off') {
    $feederOf = @(3, 3, 5, 7)
    $pkgOf = @{ 3 = '0402'; 5 = '0603'; 7 = '0805' }
    $rotOf = @(0.0, 90.0, -90.0, 180.0)
    $places = New-Object System.Collections.ArrayList
    $batches = New-Object System.Collections.ArrayList
    $idx = 0
    for ($k = 0; $k -lt $Boards; $k++) {
        $mine = New-Object System.Collections.ArrayList
        for ($j = 0; $j -lt $Parts; $j++) {
            $fd = $feederOf[$j % 4]
            $p = [ordered]@{ idx = $idx; board_k = $k; ref = ("R" + ($k + 1) + "-" + ($j + 1)); pkg = $pkgOf[$fd]; side = 'top'; feeder = $fd; nozzle = (($j % 4) + 1)
                             x_mm = (110.0 + 10.0 * $j + 100.0 * $k); y_mm = (120.0 + 6.0 * ($j % 3)); rot_deg = $rotOf[$j % 4] }
            [void]$places.Add($p)
            [void]$mine.Add($idx)
            $idx++
        }
        for ($c = 0; $c -lt $mine.Count; $c += $Batch) {
            $end = [Math]::Min($c + $Batch, $mine.Count) - 1
            [void]$batches.Add(@($mine[$c..$end]))
        }
    }
    return [ordered]@{
        v = 1; run_uid = 'b3a9f1c2-5d4e-4f7a-9c1b-0e2d3f4a5b6c'
        job = [ordered]@{ name = 'panel.csv'; sha256 = ('ab' * 32) }
        mode = $Mode
        settings = [ordered]@{ batch = $Batch; pause_each = $PauseEach; part_check = $PartCheck }
        fiducials = [ordered]@{ dx = 0.12; dy = -0.08; theta_deg = 0.35; datum_id = 'D1'; source = 'panel' }
        placements = @($places.ToArray())
        batches = @($batches.ToArray())
    }
}

# The plan as the route would hand it to the executor: through the JSON text and the server's own parser.
function ConvertTo-SimPlanObject($plan) {
    $parsed = ConvertFrom-RunPlanText (ConvertTo-SimJson $plan)
    if (-not $parsed.ok) { throw ("the plan did not parse: " + $parsed.why) }
    return $parsed.plan
}

# =====================================================================================================================
# The scenario: a fresh world, a machine brought up the way the operator brings it up (head reset, ARM, datum) and a short warm-up.
# =====================================================================================================================

# The values of the server's own top-level assignments, evaluated afresh in a scope of their own, as a hashtable by name.
function Get-SimServerValues([string[]]$names) {
    $text = Get-ServerAssignText $script:SimSrv $names
    $pick = "@{ " + ((@($names) | ForEach-Object { "'" + $_ + "' = `$" + $_ }) -join "; ") + " }"
    return (& ([scriptblock]::Create($text + "`n" + $pick)))
}

# One tick of the main loop, on the model's clock: 50 ms pass, the gantry board's position stream speaks, the listener is alive, and the
# server's REAL Invoke-MachineTick runs (reports taken in, the second door's STOP carried out, the ping, the liveness, the arrival
# read-back, the supervision, the executor's step).
function Invoke-SimTick {
    Advance-Sim 50.0
    if ($script:simStreamOn) { Add-SimBoardReport 'gantry' ([MachineSim]::StreamText()) ([MachineSim]::Now) }
    if ($null -ne $script:boardRx) { $script:boardRx.beat = [double][MachineSim]::Now }
    $script:simTicks++
    if ($script:simConsoleOn) { $script:consolePollMs = [double][MachineSim]::Now }
    Invoke-MachineTick
}
function Invoke-SimTicks([int]$n) { for ($i = 0; $i -lt $n; $i++) { Invoke-SimTick } }

# Ticks until the condition holds or $maxTicks have run. Returns whether the condition held.
function Invoke-SimUntil([scriptblock]$cond, [int]$maxTicks = 4000) {
    for ($i = 0; $i -lt $maxTicks; $i++) {
        if (& $cond) { return $true }
        Invoke-SimTick
    }
    return [bool](& $cond)
}

function Reset-SimWorld([hashtable]$o = @{}) {
    if ($null -eq $o) { $o = @{} }
    [MachineSim]::ResetAll()
    [MachineSim]::Feeders.Clear()
    [MachineSim]::Targets.Clear()
    [MachineSim]::Now = 100000.0
    $script:simJournal.Clear(); $script:simFaults.Clear()
    $script:simStreamOn = $true; $script:simHeadPingOk = $true; $script:simConnectTries = 0; $script:simTicks = 0
    $script:simConsoleOn = $true; $script:consolePollMs = $null
    $script:simHeadHook = $null; $script:simGantryHook = $null; $script:simHeadDoneHook = $null; $script:simGantryDoneHook = $null
    $script:simStepHook = $null; $script:simInStepHook = $false; $script:simPortProblems = @{}

    # --- addresses, ports and the server's configuration, afresh (a scenario must not inherit another's edits)
    $script:HeadIp = "192.0.2.2"; $script:GantryIp = "192.0.2.1"; $script:ZmcIp = "127.0.0.1"; $script:Port = 8080; $script:headPort = 2000
    $script:monoClock = New-Object SimWatch $true
    $script:controllerConnected = $true
    # Machine evidence (docs/HEAD-BACKEND.md section 1.5): this stand-in is not a machine, so its ZMC and its gantry report are marked
    # simulated. No other file sets this, and webui-server.ps1 never does.
    $script:zmcSimulated = $true
    $script:zmcHandle = [IntPtr]1
    $v = Get-SimServerValues @('cal', 'gantryCfg', 'homingCfg', 'headCfg', 'motionCfg', 'motionLevels', 'motionLimits', 'zTimingCfg')
    $script:cal = $v.cal; $script:gantryCfg = $v.gantryCfg; $script:homingCfg = $v.homingCfg; $script:headCfg = $v.headCfg
    $script:motionCfg = $v.motionCfg; $script:motionLevels = $v.motionLevels; $script:motionLimits = $v.motionLimits; $script:zTimingCfg = $v.zTimingCfg
    # The fastest motion level the server has, and a lift whose timing model is fast: a run is then a few hundred ticks.
    $lv = $null
    foreach ($l in @($script:motionLevels)) { if ($null -eq $lv -or [int]$l.level -gt [int]$lv.level) { $lv = $l } }
    foreach ($k in @('x_speed', 'y_speed', 'x_accel', 'y_accel', 'x_decel', 'y_decel', 'sramp_ms')) { $script:motionCfg[$k] = $lv[$k] }
    $script:motionCfg.level = [int]$lv.level
    $zBase = 100.0; $zPer = 20.0
    if ($o.ContainsKey('zModel')) { $zBase = [double]$o.zModel[0]; $zPer = [double]$o.zModel[1] }
    $script:zTimingCfg.base_ms = $zBase; $script:zTimingCfg.ms_per_mm = $zPer; $script:zTimingCfg.source = 'measured'
    $script:gantryCfg.y2_direction_verified = $true
    $script:gantryCfg.y2_connect_ratio = -1
    $script:nozzleLetters = (Get-SimServerValues @('nozzleLetters')).nozzleLetters
    $script:axisAlarmMask = (Get-SimServerValues @('axisAlarmMask')).axisAlarmMask
    $script:stopOrder = (Get-SimServerValues @('stopOrder')).stopOrder
    $cv = Get-SimServerValues @('cycleFeederCount', 'cycleBoardMax', 'cycleTouchPairMm', 'cycleReachMm')
    $script:cycleFeederCount = $cv.cycleFeederCount; $script:cycleBoardMax = $cv.cycleBoardMax; $script:cycleTouchPairMm = $cv.cycleTouchPairMm; $script:cycleReachMm = $cv.cycleReachMm

    # --- the files the server's readers read
    if ($script:simDir -eq "") { throw "set `$simDir (a temp folder of the test's own) before Reset-SimWorld" }
    $script:calibFile = Join-Path $script:simDir "nozzle-calibration.json"
    $script:feedersFile = Join-Path $script:simDir "feeders.json"
    $script:cycleFile = Join-Path $script:simDir "cycle.json"
    $script:runPlanFile = Join-Path $script:simDir "run-plan.json"
    $script:runStateFile = Join-Path $script:simDir "run-state.json"
    $script:stateFile = Join-Path $script:simDir "machine-state.json"
    # The production record a completed run writes (plan step 21: Add-ProductionRecord) goes to the model's own folder.
    $script:prodLogFile = Join-Path $script:simDir "production-log.jsonl"
    $script:prodCountFile = Join-Path $script:simDir "production-counters.json"
    # The air-run ledger (docs/SETUP-STATUS.md) a completed air run writes: its own file in the model's folder, emptied at every reset.
    $script:airRunsFile = Join-Path $script:simDir "air-runs.jsonl"
    foreach ($p in @($script:calibFile, $script:feedersFile, $script:cycleFile, $script:runPlanFile, $script:runStateFile, $script:prodLogFile, $script:prodCountFile, $script:airRunsFile)) {
        foreach ($x in @($p, ($p + ".bak"))) { if (Test-Path -LiteralPath $x) { Remove-Item -LiteralPath $x -Force } }
    }
    $calib = New-SimCalib
    $cycle = New-SimCycle $zBase $zPer
    $feeders = New-SimFeeders
    # A PRODUCTION world (plan step 21: @{ production = $true }) is a pick world with the board modelled. The board is touched deeper than the
    # air worlds' (boardDepthShift, 12 mm unless the scenario says), so that a nozzle at a place depth is below the travel clear height and the
    # drag monitor means something there; the press is 0.1 mm and the pick bite 0.2 mm (the defaults are 0, which would hide both).
    $production = ($o.ContainsKey('production') -and [bool]$o.production)
    $shift = 0.0
    if ($production) { $shift = 12.0 }
    if ($o.ContainsKey('boardDepthShift')) { $shift = [double]$o.boardDepthShift }
    if ($shift -ne 0.0) { foreach ($bp in @($cycle.board.points)) { $bp.depth_mm = [double]$bp.depth_mm + $shift } }
    if ($production) {
        $cycle.place_press_mm = [ordered]@{ mm = 0.1; source = 'operator' }
        $cycle.pick_bite_mm = [ordered]@{ mm = 0.2; source = 'operator' }
    }
    if ($o.ContainsKey('cycleEdit')) { & $o.cycleEdit $cycle }
    if ($o.ContainsKey('feederEdit')) { & $o.feederEdit $feeders }
    $pick = (($o.ContainsKey('pick') -and [bool]$o.pick) -or $production)
    Write-SimText $script:calibFile (ConvertTo-SimJson $calib)
    Write-SimText $script:feedersFile (ConvertTo-SimJson $feeders)
    Write-SimText $script:cycleFile (ConvertTo-SimJson $cycle)
    $script:simWorld = @{ calib = $calib; cycle = $cycle; feeders = $feeders }

    # --- the model, configured from the same data
    [MachineSim]::NozzleCount = [int]$script:headCfg.nozzle_count
    [MachineSim]::ZPpm = [double]$script:headCfg.z_pulses_per_mm
    [MachineSim]::ZDownSign = [int]$script:headCfg.z_down_sign
    [MachineSim]::ClearMm = [double]$script:motionCfg.z_travel_clear_mm
    [MachineSim]::MaxZMm = [double]$script:headCfg.z_max_down_mm + 3.0
    [MachineSim]::HoverMm = [double]$cycle.hover_mm.mm
    [MachineSim]::PpmX = [double]$script:cal.pulses_per_mm_x
    [MachineSim]::PpmY = [double]$script:cal.pulses_per_mm_y
    [MachineSim]::XSign = [int]$script:cal.x_sign
    [MachineSim]::StrokeX = [double]$script:cal.x_total_stroke_mm
    [MachineSim]::StrokeY = [double]$script:cal.y_total_stroke_mm
    [MachineSim]::TopLinkX = [double]$calib.top_link.x_mm
    [MachineSim]::TopLinkY = [double]$calib.top_link.y_mm
    $zScale = 0.7
    if ($o.ContainsKey('zScale')) { $zScale = [double]$o.zScale }
    for ($n = 1; $n -le 12; $n++) {
        $c = $calib.nozzles[[string]$n]
        if ($null -ne $c) {
            [MachineSim]::TrueOffX[$n] = [double]$c.offset_x_mm
            [MachineSim]::TrueOffY[$n] = [double]$c.offset_y_mm
        } else { [MachineSim]::MissingZ[$n] = $true }
        $tip = $cycle.tips[[string]$n]
        if ($null -ne $tip) { [MachineSim]::TipDelta[$n] = [double]$tip.delta_mm }
        [MachineSim]::TrueBaseMs[$n] = $zBase * $zScale
        [MachineSim]::TrueMsPerMm[$n] = $zPer * $zScale
    }
    if ($o.ContainsKey('trueOffErr')) { foreach ($k in $o.trueOffErr.Keys) { [MachineSim]::TrueOffX[[int]$k] += [double]$o.trueOffErr[$k][0]; [MachineSim]::TrueOffY[[int]$k] += [double]$o.trueOffErr[$k][1] } }
    if ($o.ContainsKey('trueZ')) { for ($n = 1; $n -le 12; $n++) { [MachineSim]::TrueBaseMs[$n] = [double]$o.trueZ[0]; [MachineSim]::TrueMsPerMm[$n] = [double]$o.trueZ[1] } }
    if ($o.ContainsKey('stop106')) { [MachineSim]::Stop106Effect = [int]$o.stop106 }
    if ($o.ContainsKey('upFactor')) { [MachineSim]::UpFactor = [double]$o.upFactor }
    if ($o.ContainsKey('zReports')) { [MachineSim]::ZReports = [bool]$o.zReports }
    foreach ($key in @($feeders.feeders.Keys)) {
        $fd = $feeders.feeders[$key]
        [MachineSim]::AddFeeder([int]$key, [double]$fd.x_mm, [double]$fd.y_mm, [double]$fd.pick_depth_mm)
    }
    # The board's surface: the plane through the four touched points (a perfect plane, by construction).
    [MachineSim]::PlaneA = 0.002; [MachineSim]::PlaneB = 0.001; [MachineSim]::PlaneC = 10.0 - 0.2 - 0.1 + $shift
    # The parts (plan step 20, opt-in). A pick-mode run goes to the depth itself, so the hover monitor is off (it is the air mode's); the pump
    # is running (the operator started it: the cycle never switches it, so the model's PumpFrames stays zero); the reject station is a bin and
    # a place the nozzles may go down at; a feeder presents a part after each stroke, and the feeders named in $o.presented already have one.
    [MachineSim]::CheckHover = (-not $pick)
    $script:simBusyFeeders = @{}
    if ($pick) {
        [MachineSim]::PartModel = $true
        [MachineSim]::Pump = $true
        if ($null -ne $cycle.reject) {
            [MachineSim]::AddBin([double]$cycle.reject.x_mm, [double]$cycle.reject.y_mm)
            [MachineSim]::AddTarget([double]$cycle.reject.x_mm, [double]$cycle.reject.y_mm)
        }
        foreach ($key in @($feeders.feeders.Keys)) { [MachineSim]::FeederSettle[[int]$key] = [double]$feeders.feeders[$key].tape_settle_ms }
        if ($o.ContainsKey('presented')) { foreach ($pf in @($o.presented)) { [MachineSim]::Presented[[int]$pf] = $true } }
        [MachineSim]::OnStep = [Action]{ Invoke-SimFeederPass }
    }
    # The board's parts (plan step 21): what each feeder presents (its package's TRUE thickness, which a scenario may make differ from the
    # calibrated one with $o.thickErr = @{ '0402' = -0.3 }, and the angle it lies at in the pocket), whether the tape is empty, and the press.
    if ($production -or ($o.ContainsKey('board') -and [bool]$o.board)) {
        [MachineSim]::BoardModel = $true
        [MachineSim]::RStepsPerDeg = [double](Get-RunExecLimits).r_steps_per_deg
        [MachineSim]::PressMm = [double]$cycle.place_press_mm.mm
        foreach ($key in @($feeders.feeders.Keys)) {
            $fk = [int]$key
            $pkg = ""
            if ($script:simFeederPkg.ContainsKey($fk)) { $pkg = [string]$script:simFeederPkg[$fk] }
            $thick = 0.0
            if ($pkg -ne "" -and $cycle.packages.Contains($pkg)) { $thick = [double]$cycle.packages[$pkg].thickness_mm }
            if ($pkg -ne "" -and $o.ContainsKey('thickErr') -and $o.thickErr.ContainsKey($pkg)) { $thick += [double]$o.thickErr[$pkg] }
            [MachineSim]::FeederThick[$fk] = $thick
            [MachineSim]::FeederAngle[$fk] = [double]$feeders.feeders[$key].pocket_angle_deg
        }
    }
    if ($o.ContainsKey('emptyFeeders')) { foreach ($ef in @($o.emptyFeeders)) { [MachineSim]::EmptyFeeder[[int]$ef] = $true } }

    # --- the server's runtime state
    $script:feederSync = [hashtable]::Synchronized(@{})
    $script:feederSync.queue = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    $script:feederSync.halt = $false
    $script:feederSync.restAt = [hashtable]::Synchronized(@{})
    $script:feederSync.sendErrors = [hashtable]::Synchronized(@{})
    $script:feederSync.gantryPort = 1000
    $script:feederSync.gantryIp = $script:GantryIp
    $script:feederSync.run = $true
    $script:blowOpen = [hashtable]::Synchronized(@{})
    $script:stopSync = (Get-SimServerValues @('stopSync')).stopSync
    $script:boardRx = (Get-SimServerValues @('boardRx')).boardRx
    $script:boardRx.bound = $true
    $script:boardRx.bindError = ""
    $script:boardRx.beat = [double][MachineSim]::Now
    $script:machineState = (Get-SimServerValues @('machineState')).machineState
    for ($i = 1; $i -le $script:headCfg.nozzle_count; $i++) {
        $script:machineState.valves["v_$i"] = $false
        $script:machineState.valves["b_$i"] = $false
        $script:machineState.rotations["r_$i"] = 0.0
        $script:machineState.r_steps["r_$i"] = 0
        $script:machineState.z_heights["z_$i"] = 0
    }
    $script:boardHeadRing = New-Object System.Collections.ArrayList
    $script:boardGantryRing = New-Object System.Collections.ArrayList
    $script:boardHeadReadSeq = [long]-1
    $script:boardRate = @{}
    $script:boardRxState = ""
    $script:boardForeignSeen = [long]0
    $script:boardRxTakeMax = 256
    $script:boardInitGraceMs = 5000.0
    $script:gantrySilentMs = 1000.0
    $script:boardInit = @{ head = @{ started = $false; startMs = $null; endMs = $null; before = $null }; gantry = @{ started = $false; startMs = $null; endMs = $null; before = $null } }
    $script:boardCuredMs = @{ head = $null; gantry = $null }
    $script:streamRecorded = $false
    $script:boardLimitTokens = [long]0
    $script:boardLimitLast = ""
    $script:lastFullSyncMs = $null
    $script:lastHealthMs = $null
    $script:lastStop = $null
    $script:preStop = $null
    $script:gantryTarget = $null
    $script:gantryLastOutcome = $null
    $script:gantryOffTarget = $null
    $script:axisWriteRefusal = $null
    $script:zmcLast = $null
    $script:zmcLastRc = $null
    $script:zmcCallTimeoutMs = $null
    $script:journalRoute = ""
    $script:journalReq = [long]0
    $script:journalStopReq = [long]-1
    $script:journalRelinkSent = @()
    $script:busyWhat = $null
    $script:headPing = New-HeadPingState
    $script:headPingTrustMs = 5000
    $script:headPingEveryMs = 2000
    $script:run = $null
    $script:runActive = $false
    $script:runOpHook = $null
    Set-SimHeadPing $true

    # --- the machine brought up as the operator brings it up: the head reset, ARM, the datum
    $hi = Invoke-HeadInit 30
    if (-not $hi.ok) { throw ("the simulator's head reset failed: " + [string]$hi.msg) }
    $null = Invoke-Arm
    if (-not $script:machineState.gantry_enabled) { throw ("the simulator's ARM did not enable the gantry: " + [string]$script:armGantryMsg) }
    Set-Datum 300.0 200.0 'switch_home'
    $script:machineState.datum_id = 'D1'
    $warm = 1000
    if ($o.ContainsKey('warmMs')) { $warm = [int]$o.warmMs }
    Invoke-SimTicks ([int][Math]::Ceiling($warm / 50.0))
    # What the bring-up did is not the scenario's: the model's records start here.
    $script:simJournal.Clear(); $script:simFaults.Clear()
    [MachineSim]::Timeline.Clear()
    [MachineSim]::ClearStop()
    [MachineSim]::MinAirMm = 1e9
    [MachineSim]::ClearCounters()
    $script:simSleeps = 0
    $script:simBringup = $hi
}

# --- reading the model -----------------------------------------------------------------------------------------------------------

# The journal records of a kind (the recorder's), in order.
function Get-SimJournal([string]$kind) { return @($script:simJournal | Where-Object { $_.kind -eq $kind }) }

# The parts' truth (plan step 20): how many were picked, how many are in the bin, how many were lost, how many a stroke advanced past, and
# the nozzles a part is physically held on.
function Get-SimParts {
    $held = @()
    for ($n = 1; $n -le 12; $n++) { if ([MachineSim]::Holding[$n]) { $held += $n } }
    $loose = 0
    foreach ($bp in [MachineSim]::BoardParts) { if ($bp.Dropped) { $loose++ } }
    return @{ picked = [int][MachineSim]::Picked; in_bin = [int][MachineSim]::InBin; lost = [int][MachineSim]::Lost; skipped = [int][MachineSim]::Skipped; held = @($held)
              on_board = [int][MachineSim]::BoardParts.Count; loose = $loose; removed = [int][MachineSim]::HandRemoved }
}

# The parts on the board (plan step 21), as records: nozzle, feeder, x, y (where the nozzle's tip let go), z (the nozzle's depth then), drop_mm
# (how far above the surface the part was let go: 0 or less is on it), angle (degrees, as it lies), dropped (it fell farther than a placement may).
function Get-SimBoardParts {
    $out = @()
    foreach ($bp in [MachineSim]::BoardParts) {
        $out += ,@{ nozzle = [int]$bp.Nozzle; feeder = [int]$bp.Feeder; x = [double]$bp.X; y = [double]$bp.Y; z = [double]$bp.Z; drop_mm = [double]$bp.DropMm; angle = [double]$bp.Angle; thick = [double]$bp.Thick; dropped = [bool]$bp.Dropped; at = [double]$bp.At }
    }
    return @($out)
}

# The angle between two angles in degrees, folded into 0 .. 180.
function Get-SimAngleGap([double]$a, [double]$b) {
    $d = [Math]::Abs((($a - $b) % 360.0))
    if ($d -gt 180.0) { $d = 360.0 - $d }
    return $d
}

# How the parts on the board stand against the plan's targets (plan step 21): for each placement of the plan, the board parts within $radiusMm of
# its target (x_mm, y_mm of the plan, board-frame = machine frame in the model), and the parts that are near no target at all (strays).
# Returns @{ per = @(@{ idx; ref; feeder; rot_deg; parts = @(the parts near it); err = (the nearest one's error vector, or $null) }); strays = @(...) }.
function Get-SimBoardAgainstPlan($plan, [double]$radiusMm = 1.0) {
    $board = @(Get-SimBoardParts)
    $per = @()
    $near = @{}
    foreach ($p in @($plan.placements)) {
        $mine = @()
        $best = $null
        for ($i = 0; $i -lt $board.Count; $i++) {
            $dx = [double]$board[$i].x - [double]$p.x_mm; $dy = [double]$board[$i].y - [double]$p.y_mm
            $d = [Math]::Sqrt($dx * $dx + $dy * $dy)
            if ($d -le $radiusMm) {
                $mine += ,$board[$i]
                $near[$i] = $true
                if ($null -eq $best -or $d -lt $best.d) { $best = @{ d = $d; dx = $dx; dy = $dy } }
            }
        }
        $per += ,@{ idx = [int]$p.idx; ref = [string]$p.ref; feeder = [int]$p.feeder; rot_deg = [double]$p.rot_deg; nozzle = [int]$p.nozzle; parts = @($mine); err = $best }
    }
    $strays = @()
    for ($i = 0; $i -lt $board.Count; $i++) { if (-not $near.ContainsKey($i)) { $strays += ,$board[$i] } }
    return @{ per = @($per); strays = @($strays) }
}

# An operator takes the part off nozzle $n by hand (plan step 21): the model's part is neither on the board nor in the bin nor lost. The vacuum
# is not touched (the operator does not close it; the head reset does). Returns whether a part was there.
function Invoke-SimHandRemove([int]$n) { return [bool][MachineSim]::RemoveByHand($n) }

# What the operator does after a stop, as the vendor's Reset does it (/api/datum/reset): arm when the gantry is not live, the datum cleared, the head
# reset (101w homes the lifts; the 00<n>q frames close the vacuum of every nozzle unless cycle.json head_reset_keeps_held keeps the held ones), the
# gantry homed (the model has no homing run: it puts the gantry at the point the datum names), and the datum from the switches. The model's own
# record of the stop is cleared first, so what the machine does from here is not read as moving after the stop. Returns the head reset's answer.
function Invoke-SimReset([double]$timeoutSec = 30) {
    [MachineSim]::ClearStop()
    # The listener is alive and the head board answers its ping: the model's time may have jumped while the operator took the parts off, and
    # the head reset refuses a listener that has not run for 3 s.
    if ($null -ne $script:boardRx) { $script:boardRx.beat = [double][MachineSim]::Now }
    Set-SimHeadPing $true
    if (-not [bool]$script:machineState.armed -or -not [bool]$script:machineState.gantry_enabled) { Invoke-Arm }
    $script:machineState.datum_set = $false
    $hi = Invoke-HeadInit $timeoutSec
    if (-not $hi.ok) { throw ("the simulator's reset: the head reset failed: " + [string]$hi.msg) }
    [MachineSim]::PlaceGantry(300.0, 200.0)
    # A NEW datum id, as every Set-Datum makes in the real server (a Reset lands within the homing repeatability, not on the same pulse): the
    # run's datum was taken from the home switches and so is this one, which the recovery treats as the same frame (Test-RunOtherDatum).
    Set-Datum 300.0 200.0 'switch_home'
    Invoke-SimTicks 20
    return $hi
}

# What the monitors saw, as lines, optionally of one kind.
function Get-SimViolations([string]$kind = "") {
    $out = @()
    foreach ($v in [MachineSim]::Violations) { if ($kind -eq "" -or $v.Kind -eq $kind) { $out += ($v.Kind + " [" + $v.Key + "] " + $v.Detail) } }
    return $out
}

# The net R steps the lifts were turned by, over all nozzles, and the most any one is off zero.
function Get-SimNetR {
    $max = 0L
    for ($n = 1; $n -le 12; $n++) { $a = [Math]::Abs([long][MachineSim]::RSteps[$n]); if ($a -gt $max) { $max = $a } }
    return $max
}

# --- running a plan and judging how it ended -----------------------------------------------------------------------------------------

# Starts a run of a plan (New-SimPlan's output) the way a route would: through the JSON text and the server's parser, then Start-Run.
# Throws when the run is refused. Returns Start-Run's answer.
function Start-SimRun($plan) {
    # A production run lets go at the place points (plan step 21): the model's monitors take them as places a nozzle may go down at.
    if ([string]$plan.mode -ceq 'production') { foreach ($pp in @($plan.placements)) { [MachineSim]::AddTarget([double]$pp.x_mm, [double]$pp.y_mm) } }
    $res = Start-Run (ConvertTo-SimPlanObject $plan)
    if (-not $res.ok) { throw ("Start-Run refused the plan: " + [string]$res.code + " - " + [string]$res.text) }
    return $res
}

# Ticks until the run no longer holds the machine, then three ticks more, so that its end (run-state.json and run.end, which the
# tick writes after a stop) is on record. Returns whether the run ended in time.
function Wait-SimRunEnd([int]$maxTicks = 3000) {
    $ended = Invoke-SimUntil { -not (Test-RunStateActive ([string]$script:run.state)) } $maxTicks
    Invoke-SimTicks 3
    return $ended
}

# The index in the model's timeline, from an index, of the first stop frame of each kind (-1 when there is none): 106r to the head
# board, 101n / 102n / 106r to the gantry board, and the ZMC's RAPIDSTOP(2) and WDOG=0.
function Get-SimStopFrames([int]$from = 0) {
    return @{
        head106 = [MachineSim]::Find('head', '^106r$', $from)
        gantry101n = [MachineSim]::Find('gantry', '^101n$', $from)
        gantry102n = [MachineSim]::Find('gantry', '^102n$', $from)
        gantry106 = [MachineSim]::Find('gantry', '^106r$', $from)
        rapid = [MachineSim]::Find('zmc', '^RAPIDSTOP\(2\)', $from)
        wdog0 = [MachineSim]::Find('zmc', '^WDOG=0', $from)
    }
}

# The checkpoint file as an object, or $null when it is not there or not JSON.
function Read-SimRunState {
    try {
        if (-not (Test-Path -LiteralPath $script:runStateFile)) { return $null }
        return ([System.IO.File]::ReadAllText($script:runStateFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json)
    } catch { return $null }
}

# What is wrong with the way a STOP ended a run, as a list of sentences; an empty list means nothing is. Judged on the PHYSICAL state
# (the model's) and on the records, never on the server's belief alone:
#   - the run is 'stopped' with a code, and has exactly one run.end event, of end_state 'stopped';
#   - a board's stop frame (106r to the head board, 101n / 102n / 106r to the gantry board) is in the timeline BEFORE the ZMC's first
#     RAPIDSTOP(2), and a RAPIDSTOP(2) and a WDOG=0 do reach a ZMC that answers;
#   - the monitors recorded nothing (no MOVE, Z or R frame, valve, feeder or pump after the stop; no drag, crash or end-stop);
#   - no vacuum or blow valve was ever opened, no feeder was energised and left on, the pump was never switched, and none of the frames
#     the cycle never sends was sent;
#   - the gantry stands still, and Y1 and Y2 braked on the same figures (no racking by the stop);
#   - the machine is disarmed with its datum forgotten and its drives off;
#   - the checkpoint file says stopped, its done equals the number of cycle.place events and the run's own, and its r_open equals
#     the R steps the lifts were turned by (the net R of the model).
# $zmcAnswers is $false for a scenario in which the ZMC is dead: the RAPIDSTOP(2) and the WDOG=0 are then ATTEMPTED and cannot arrive.
# $headAnswers is $false for a scenario in which the head board's link is down: its 106r cannot arrive either.
# $completedOk is $true for a STOP raised after the last op that sends anything (only the last boundary is left, and it sends nothing): the run
# then ends 'completed' with every placement done, in the same step the stop was raised in, and the stop core carries the stop out on the next
# tick with no run to stop. Everything else on the list holds; the run's own end is then required to be completed, once, in both the event and the file.
# $pickMode is $true for a pick_to_reject run (plan step 20): valves may have been opened and feeders energised, so those two air-mode checks are
# replaced by these, judged on the PHYSICAL state: every blow valve is closed (the stop core closes an open blow pair) and none was opened unless
# $blowExpected; no feeder is left energised and nothing is left queued for the feeder worker; the nozzles the run names as held are exactly the
# nozzles whose vacuum valve is open (the stop does not close a vacuum: a held part is not dropped), the checkpoint names the same nozzles, and
# no part is held physically on a nozzle the run does not name; and no valve was opened, and no feeder energised, after the stop (the monitors).
function Get-SimStopProblems([bool]$zmcAnswers = $true, [bool]$headAnswers = $true, [bool]$completedOk = $false, [bool]$pickMode = $false, [bool]$blowExpected = $false) {
    $p = New-Object System.Collections.ArrayList
    $r = $script:run
    if ($null -eq $r) { [void]$p.Add("there is no run"); return @($p.ToArray()) }
    $wantEnd = 'stopped'
    if ($completedOk -and [string]$r.state -ceq 'completed' -and [int]$r.done -eq [int]$r.total) { $wantEnd = 'completed' }
    if ([string]$r.state -cne $wantEnd) { [void]$p.Add("the run is '" + [string]$r.state + "', not '" + $wantEnd + "'") }
    if ($wantEnd -ceq 'stopped' -and [string]$r.why.code -eq "") { [void]$p.Add("the stopped run has no code") }
    $ends = @(Get-SimJournal 'run.end')
    if ($ends.Count -ne 1) { [void]$p.Add("run.end was written " + $ends.Count + " times, not once") }
    elseif ([string]$ends[0].data.end_state -cne $wantEnd) { [void]$p.Add("run.end says '" + [string]$ends[0].data.end_state + "'") }
    $f = Get-SimStopFrames 0
    $want = @('gantry101n', 'gantry102n', 'gantry106')
    if ($headAnswers) { $want += 'head106' }
    foreach ($k in $want) {
        if ([int]$f[$k] -lt 0) { [void]$p.Add("the stop frame " + $k + " never reached its board") }
        elseif ([int]$f.rapid -ge 0 -and [int]$f[$k] -gt [int]$f.rapid) { [void]$p.Add("the stop frame " + $k + " (timeline " + [int]$f[$k] + ") came AFTER the first RAPIDSTOP(2) (" + [int]$f.rapid + ")") }
    }
    if ([int]$f.rapid -lt 0) { [void]$p.Add("no RAPIDSTOP(2) was sent to the ZMC") }
    if ([int]$f.wdog0 -lt 0) { [void]$p.Add("no WDOG=0 was sent to the ZMC") }
    foreach ($v in (Get-SimViolations)) { [void]$p.Add("monitor: " + $v) }
    if (-not $pickMode -and ([MachineSim]::VacuumOpens -ne 0 -or [MachineSim]::BlowOpens -ne 0)) { [void]$p.Add("a valve was opened (" + [MachineSim]::VacuumOpens + " vacuum, " + [MachineSim]::BlowOpens + " blow)") }
    $energised = @([MachineSim]::LeftOn())
    if ($energised.Count -gt 0) { [void]$p.Add("left energised: " + ($energised -join ", ")) }
    $q = 0
    for ($i = 1; $i -le 80; $i++) { $q += [int][MachineSim]::FeederQs[$i] }
    if (-not $pickMode -and $q -ne 0) { [void]$p.Add("a feeder was energised " + $q + " times in air mode") }
    if ($pickMode) {
        if (-not $blowExpected -and [MachineSim]::BlowOpens -ne 0) { [void]$p.Add("a blow valve was opened (" + [MachineSim]::BlowOpens + ") in a run with no blow") }
        for ($v = 13; $v -le 24; $v++) { if ([MachineSim]::Valve[$v]) { [void]$p.Add("blow valve " + $v + " is still open after the stop") } }
        if ($null -ne $script:feederSync -and $script:feederSync.queue.Count -gt 0) { [void]$p.Add([string]$script:feederSync.queue.Count + " feeder frames are still queued after the stop") }
        $believed = @(Get-RunHeldList $r | ForEach-Object { [int]$_.nozzle })
        $open = @()
        for ($n = 1; $n -le 12; $n++) { if ([MachineSim]::Valve[$n]) { $open += $n } }
        if ((($believed | Sort-Object) -join ",") -ne (($open | Sort-Object) -join ",")) { [void]$p.Add("the run names nozzles [" + ($believed -join ",") + "] as held, and the vacuum valves open are [" + ($open -join ",") + "]") }
        for ($n = 1; $n -le 12; $n++) { if ([MachineSim]::Holding[$n] -and $believed -notcontains $n) { [void]$p.Add("a part is held on nozzle " + $n + " and the run does not name it") } }
        # What the run said AT ITS END (the run.end event, written by the stop itself) must name the same nozzles as the model's open vacuum
        # valves: a nozzle registered as holding only after its vacuum frame had left, with a STOP arriving between the two, is named by the
        # run in memory a moment later and missing from the record the stop wrote.
        $endEvents = @(Get-SimJournal 'run.end')
        if ($endEvents.Count -gt 0) {
            $evHeld = @(@($endEvents[$endEvents.Count - 1].data.held) | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ })
            if ((($evHeld | Sort-Object) -join ",") -ne (($open | Sort-Object) -join ",")) { [void]$p.Add("the run.end event names nozzles [" + ($evHeld -join ",") + "] as held, and the vacuum valves open are [" + ($open -join ",") + "]") }
        }
    }
    if ([MachineSim]::PumpFrames -ne 0) { [void]$p.Add("the pump was switched") }
    if ([MachineSim]::Forbidden.Count -gt 0) { [void]$p.Add("frames the cycle never sends: " + ([MachineSim]::Forbidden -join ", ")) }
    if ([MachineSim]::GantryMoving()) { [void]$p.Add("the gantry is still moving after the stop") }
    if ([MachineSim]::StopMismatches.Count -gt 0) { [void]$p.Add("Y1 and Y2 braked on different figures: " + ([MachineSim]::StopMismatches -join "; ")) }
    if ([MachineSim]::MaxRackMm -gt 0.01) { [void]$p.Add("Y1 and Y2 ended " + [MachineSim]::MaxRackMm + " mm apart (racked)") }
    if ($zmcAnswers -and [MachineSim]::Wdog) { [void]$p.Add("the drives are still enabled (WDOG=1) after the stop") }
    if ([bool]$script:machineState.armed) { [void]$p.Add("the machine is still armed") }
    if ([bool]$script:machineState.gantry_enabled) { [void]$p.Add("the server still believes the gantry is enabled") }
    if ([bool]$script:machineState.datum_set) { [void]$p.Add("the datum was not forgotten") }
    $places = @(Get-SimJournal 'cycle.place')
    if ($places.Count -ne [int]$r.done) { [void]$p.Add("cycle.place was written " + $places.Count + " times, but the run says done = " + [int]$r.done) }
    $file = Read-SimRunState
    if ($null -eq $file) { [void]$p.Add("run-state.json is not there") }
    else {
        if ([string]$file.state -cne $wantEnd) { [void]$p.Add("run-state.json says '" + [string]$file.state + "'") }
        if ([int]$file.done -ne [int]$r.done) { [void]$p.Add("run-state.json says done = " + [int]$file.done + ", the run " + [int]$r.done) }
        if ($pickMode) {
            $fileHeld = @(@($file.held) | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_.nozzle })
            $runHeld = @(Get-RunHeldList $r | ForEach-Object { [int]$_.nozzle })
            if ((($fileHeld | Sort-Object) -join ",") -ne (($runHeld | Sort-Object) -join ",")) { [void]$p.Add("run-state.json names [" + ($fileHeld -join ",") + "] as held, the run [" + ($runHeld -join ",") + "]") }
        }
        $open = @{}
        if ($null -ne $file.r_open) { foreach ($pp in $file.r_open.PSObject.Properties) { $open[[int]$pp.Name] = [long]$pp.Value } }
        for ($n = 1; $n -le 12; $n++) {
            $want = [long]0
            if ($open.ContainsKey($n)) { $want = [long]$open[$n] }
            if ($want -ne [long][MachineSim]::RSteps[$n]) { [void]$p.Add("nozzle " + $n + ": the checkpoint's r_open is " + $want + " steps, the lift was turned " + [long][MachineSim]::RSteps[$n]) }
        }
    }
    return @($p.ToArray())
}
