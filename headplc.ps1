# headplc.ps1: the head PLC's host side of backend selection (docs/HEAD-BACKEND.md sections 1.1 to 1.5, 3.1 and 9.3; step S3).
#
# webui-server.ps1 dot-sources this file beside cycle.ps1, behind Test-Path. Loading it does no I/O: it defines functions and
# a few script variables, opens no socket and starts nothing. The server calls Resolve-HeadBackend once, at the top level,
# straight after $stateFile, and only when head-backend.json exists. A missing file means vendor-udp, exactly as before.
#
# Standing residuals, restated (not softened). This file closes none of them.
# - The E-stop is single-channel and needs a person. Nothing stops this machine automatically except software that may
#   itself have failed. An E-stop press is recorded nowhere.
# - There is no external device monitoring (EDM) and no guard interlock.
# - No controller or drive enforces a travel limit. Y1/Y2 racking is undetected.
# - The vendor boards acknowledge nothing: "sent" means "left this PC".
# - Nothing models a stop accepted by two of the three controllers.
# - Under plc the head leg of a software stop reaches no device in this step. The door records it as not applicable
#   (pending decision 16), and the PLC's stop leg is written in step S5, but nothing calls it until step S6.
#   [Superseded in place by step S6: under plc-sim and plc-bench the stop core, the homing stop and the second stop door fire
#   the leg, from the functions at the end of this file. Under plc-t13 and plc-machine nothing fires it.]
# - The machine-evidence latch is a proxy. It notices a ZMC, a NIC on a machine /24 or a gantry board report, and nothing else.
#
# Nothing here is a safety function. docs/HEAD-PLC-GATE.json is a record, and it says NO-GO with every gate open, so
# plc-machine is refused. Decision 15 is decided (option A) and so is decision 17 (option A, 2026-11-04: nozzles 5 and 7
# are parked). Decision 16 is not decided, and this step does not need it: where the code depends on it, it says
# "pending decision 16".
#
# Windows PowerShell 5.1 and pwsh 7 both run this file. No ternary, no null-conditional or null-coalescing operator, no
# pipeline chain operators, and nothing else that 5.1 lacks. Functions return arrays with a plain
# return, and callers count them with @(); a single value that may be an empty array is returned with a leading comma.

$script:HeadBackendModes = @('vendor-udp', 'plc-sim', 'plc-bench', 'plc-t13', 'plc-machine')
$script:HeadBackendTopKeys = @('schema', 'head', 'plc', 'link')
$script:HeadPlcKeys = @('host', 'port', 'z_pulses_per_mm', 'r_pulses_per_deg', 'z_max_down_mm', 'z_unknown_raise_max_mm', 'abort_run_on_max_mm', 'abort_hold_ms', 'gantry_settle_ms', 'lease_timeout_ms', 'valve_policy_on_stop', 'bench_session', 'bench_session_cap_min', 'motion')
$script:HeadGateKeys = @('schema', 'verdict', 'gates', 't13_window', 'bench_sessions', 'r7_hb_ok', 'residuals_sha256')
$script:HeadGateNames = @('G0', 'G1', 'G2', 'G3', 'G4', 'G5', 'G6', 'G7', 'G8')
$script:HeadGateBegin = '<!-- head-plc-gate:begin -->'
$script:HeadGateEnd = '<!-- head-plc-gate:end -->'

# The NIC watcher (step S3, docs/HEAD-BACKEND.md section 1.5). C# 5 only, so that Windows PowerShell 5.1's csc compiles it.
# The handler only sets a flag. The main thread reads and clears the flag on its tick and enumerates the NICs itself, so no
# PowerShell delegate ever runs on a thread-pool thread.
$script:HeadNetWatchSource = @'
using System;
using System.Net.NetworkInformation;

namespace SmtHeadPlc.V1 {
    public static class NetWatch {
        private static volatile bool changed;
        private static bool subscribed;

        public static bool Subscribed { get { return subscribed; } }

        public static void Subscribe() {
            if (subscribed) return;
            NetworkChange.NetworkAddressChanged += new NetworkAddressChangedEventHandler(OnChanged);
            subscribed = true;
        }

        private static void OnChanged(object sender, EventArgs e) {
            changed = true;
        }

        public static bool TakeChanged() {
            if (!changed) return false;
            changed = false;
            return true;
        }
    }
}
'@

# The head PLC stop leg (docs/HEAD-BACKEND.md section 6.3; step S5). C# 5 only, compiled by Add-Type as a unit of its own,
# beside the NIC watcher's source and not inside it. Nothing calls it in step S5: the head leg of a software stop stays NOT SENT
# under a PLC backend until step S6 wires it. Nothing here is a safety function. Its residuals are restated at the top of the class.
$script:HeadPlcStopLegSource = @'
using System;
using System.Collections.Generic;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

namespace SmtHeadPlc.V1 {
    // One reading for the verdict: STATE (D104) and STOP_REQ_COUNT (D114) from the STATUS group (D100 x24), and STOP_REQ
    // (D141). Ok is true only when both reads of the poll answered. A poll whose STATUS read worked and whose STOP_REQ read
    // failed is not Ok, and its state and count are not evidence: plc_link._stop_readback assigns them only after both
    // reads have succeeded.
    public sealed class Reading {
        public readonly bool Ok;
        public readonly int State;
        public readonly int Req;
        public readonly int Count;

        public Reading(bool ok, int state, int req, int count) {
            Ok = ok;
            State = state;
            Req = req;
            Count = count;
        }
    }

    // The outcome of a readback, or of a replayed verdict. CountAfter is -1 when no poll read STOP_REQ_COUNT. Seq and Acks
    // are set by the keeper and are zero in a replayed verdict.
    public sealed class StopOutcome {
        public readonly string Verdict;
        public readonly int CountAfter;
        public readonly string Detail;
        public int Seq;
        public int Acks;

        public StopOutcome(string verdict, int countAfter, string detail) {
            Verdict = verdict;
            CountAfter = countAfter;
            Detail = detail;
        }
    }

    // The head PLC stop leg (docs/HEAD-BACKEND.md section 6.3; step S5). It holds connection #3, the stop door, and nothing
    // else. It is static: the server process has one stop leg.
    //
    // Standing residuals, restated and not softened. Nothing in this class is a safety function. The head PLC is an
    // uncertified device with opaque firmware and unknown retention, and its Ethernet writes are unauthenticated. ACKNOWLEDGED
    // means that the PLC latched the stop and consumed STOP_REQ, and that its count moved. It does not mean that any axis
    // stopped (residual 11). Nothing calls this class in step S5, so the head leg of a software stop is still NOT SENT under a
    // PLC backend. The E-stop is single-channel and needs a person. There is no external device monitoring and no guard
    // interlock.
    //
    // Threads. Fire is called from any thread and never waits for a reply. The keeper thread is the only reader of the socket,
    // and the only thread that counts replies, runs the readback and reconnects. Both threads send, and each takes the send
    // lock only with a timed TryEnter. Nothing takes that lock without a timeout.
    public static class HeadPlcStopLeg {
        public const int WindowMs = 150;
        public const int GapMs = 20;
        public const int PollCount = WindowMs / GapMs + 1;
        public const int StopLatchedBit = 1;

        // Pending decision 16 (docs/HEAD-BACKEND.md section 12). The keeper writes STOP_REQ a second time only when no reply to
        // the first write has come within this many milliseconds of the first sight of the write, and only once. It has to fall
        // inside the readback window, or a resend could never change the verdict. The value is the recommended option of
        // decision 16 and is not decided.
        public const int ResendNoReplyMs = 50;

        public const int LivenessMs = 1000;
        public const int LivenessTimeoutMs = 250;
        public const int LivenessMisses = 3;
        public const int FireLockMs = 5;
        public const int KeeperLockMs = 2;
        public const int CloseLockMs = 50;
        public const int ConnectTimeoutMs = 500;
        public const int KeeperPassMs = 2;
        public const int BackoffMinMs = 500;
        public const int BackoffMaxMs = 2000;
        public const int RegStopReq = 141;
        public const int RegStatusStart = 100;
        public const int RegStatusCount = 24;
        public const int IdxState = 4;
        public const int IdxCount = 14;
        public const string VerdictAcked = "ACKNOWLEDGED";
        public const string VerdictNotConfirmed = "SENT NOT CONFIRMED";
        public const string VerdictNotSent = "NOT SENT";

        private const int PendStatus = 1;
        private const int PendReq = 2;
        private const int MaxPdu = 260;

        private static readonly object sendLock = new object();
        private static readonly ManualResetEvent decided = new ManualResetEvent(false);
        private static readonly ManualResetEvent wake = new ManualResetEvent(false);
        private static readonly Dictionary<int, Pend> pends = new Dictionary<int, Pend>();

        private static volatile bool connected;
        private static volatile bool stopRequested;
        private static volatile Socket sock;
        private static volatile IPEndPoint endpoint;
        private static volatile Socket nudgeSock;
        private static volatile IPEndPoint nudgeEp;
        private static volatile FireRec latest;
        private static volatile FireRec pending;
        private static volatile StopOutcome lastOutcome;
        private static volatile Thread keeper;
        private static volatile string lastError = "";

        private static int fireSeq;
        private static int tidSeq;
        private static int writesSent;
        private static int resends;
        private static int nudges;
        private static int nudgeErrors;
        private static int keeperErrors;

        // Keeper state. Only the keeper thread, or a test that calls Step itself, reads or writes these.
        private static bool keeperUp;
        private static int backoffMs = BackoffMinMs;
        private static int nextConnectMs;
        // Combined review fix (r1 item 7): "connect now" is this flag and not the number 0. Environment.TickCount is negative in the second half of each
        // 49.7-day uptime cycle, and unchecked(now - 0) < 0 then held on every pass, so the stop door was never connected. nextConnectMs is read only
        // while the flag is clear, and then only as a difference of two clock values.
        private static bool connectNow = true;
        private static int nextLivenessMs;
        private static int livenessTid = -1;
        private static int livenessSentMs;
        private static int misses;
        private static byte[] rx;
        private static int rxLen;
        private static bool countKnown;
        private static int countSeen;
        private static bool rbActive;
        private static FireRec seen;
        private static int rbStartMs;
        private static bool baseKnown;
        private static int baseCount;
        private static List<Poll> polls = new List<Poll>();
        private static int evalIdx;
        private static int nextPoll;
        private static bool haveOk;
        private static int lastOk;

        // ------------------------------------------------------------------ public surface

        public static bool LinkUp { get { return connected; } }
        public static bool KeeperRunning { get { Thread t = keeper; return t != null && t.IsAlive; } }
        public static int WritesSent { get { return writesSent; } }
        public static int Resends { get { return resends; } }
        public static int Nudges { get { return nudges; } }
        public static int NudgeErrors { get { return nudgeErrors; } }
        public static int KeeperErrors { get { return keeperErrors; } }
        public static string LastError { get { return lastError; } }
        public static int CountSeen { get { return countSeen; } }
        public static bool CountKnown { get { return countKnown; } }
        public static StopOutcome LastOutcome { get { return lastOutcome; } }

        public static int LatestSeq {
            get {
                FireRec r = latest;
                return r == null ? -1 : r.Seq;
            }
        }

        public static void SetEndpoint(string host, int port) {
            IPAddress ip;
            if (host == null || !IPAddress.TryParse(host, out ip) || ip.AddressFamily != AddressFamily.InterNetwork) {
                throw new ArgumentException("the stop leg needs an IPv4 literal address");
            }
            if (port < 1 || port > 65535) throw new ArgumentOutOfRangeException("port");
            endpoint = new IPEndPoint(ip, port);
            backoffMs = BackoffMinMs;
            connectNow = true;
        }

        // The nudge goes to the loopback address only: it is the sidecar's port on this PC.
        public static void SetNudgePort(int port) {
            if (port < 1 || port > 65535) throw new ArgumentOutOfRangeException("port");
            Socket u = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
            NoInherit(u);
            try {
                u.IOControl(unchecked((int)0x9800000C), new byte[] { 0 }, null);
            } catch (Exception) {
            }
            u.Blocking = false;
            Socket old = nudgeSock;
            nudgeEp = new IPEndPoint(IPAddress.Loopback, port);
            nudgeSock = u;
            CloseQuiet(old);
        }

        public static void StartKeeper() {
            Thread t = keeper;
            if (t != null && t.IsAlive) {
                if (!stopRequested) return;
                if (!t.Join(2000)) throw new InvalidOperationException("the previous keeper thread has not stopped");
            }
            stopRequested = false;
            Thread fresh = new Thread(KeeperLoop);
            fresh.IsBackground = true;
            fresh.Name = "smt-head-plc-stop-leg";
            keeper = fresh;
            fresh.Start();
        }

        public static bool StopKeeper() {
            Thread t = keeper;
            if (t == null) return true;
            if (t == Thread.CurrentThread) return false;
            stopRequested = true;
            wake.Set();
            if (!t.Join(2000)) return false;
            keeper = null;
            return true;
        }

        public static bool WaitForVerdict(int ms) {
            return decided.WaitOne(ms);
        }

        // Test instrument: holds the send lock on a background thread for ms milliseconds, and returns once it is held.
        public static void TestHoldSendLock(int ms) {
            HoldJob job = new HoldJob();
            job.Ms = ms;
            job.Held = new ManualResetEvent(false);
            Thread t = new Thread(job.Run);
            t.IsBackground = true;
            t.Start();
            job.Held.WaitOne(2000);
        }

        // Test instrument: stops the keeper, closes the link and forgets every fire, so that one test cannot see another.
        public static void Reset() {
            StopKeeper();
            bool got = Monitor.TryEnter(sendLock, CloseLockMs);
            try {
                CloseSocket();
            } finally {
                if (got) Monitor.Exit(sendLock);
            }
            endpoint = null;
            Socket u = nudgeSock;
            nudgeSock = null;
            nudgeEp = null;
            CloseQuiet(u);
            pending = null;
            latest = null;
            lastOutcome = null;
            seen = null;
            rbActive = false;
            keeperUp = false;
            livenessTid = -1;
            misses = 0;
            pends.Clear();
            polls = new List<Poll>();
            rxLen = 0;
            backoffMs = BackoffMinMs;
            connectNow = true;
            nextLivenessMs = 0;
            countKnown = false;
            countSeen = 0;
            writesSent = 0;
            resends = 0;
            nudges = 0;
            nudgeErrors = 0;
            keeperErrors = 0;
            lastError = "";
            decided.Reset();
        }

        // The verdict rule of plc_link._stop_readback over a list of readings, in poll order. It is the rule the live readback
        // applies one reading at a time (Satisfied), so a replay and the keeper cannot disagree about one reading.
        public static StopOutcome Verdict(int acked, bool baseKnownIn, int baseCountIn, List<Reading> readings) {
            bool any = false;
            int last = -1;
            for (int i = 0; i < readings.Count; i++) {
                Reading r = readings[i];
                if (r.Ok) {
                    any = true;
                    last = r.Count;
                }
                if (Satisfied(r, acked, baseKnownIn, baseCountIn)) {
                    return new StopOutcome(VerdictAcked, r.Count, "replayed: STOP_LATCHED set, STOP_REQ 0, count " + r.Count);
                }
            }
            return new StopOutcome(VerdictNotConfirmed, any ? last : -1, "replayed: no poll satisfied the rule");
        }

        // One reading against the rule: latched, STOP_REQ consumed, count at least one, and either a write was acknowledged or
        // the count moved from the door's earlier count.
        public static bool Satisfied(Reading r, int acked, bool baseKnownIn, int baseCountIn) {
            if (!r.Ok) return false;
            bool latched = ((r.State >> StopLatchedBit) & 1) == 1;
            bool moved = baseKnownIn && r.Count != baseCountIn;
            return latched && r.Req == 0 && r.Count >= 1 && (acked >= 1 || moved);
        }

        // Fire sends the nudge first, then makes one non-blocking send of the pre-built STOP_REQ write under a timed try of the
        // send lock, and returns SENT, COALESCED or NOT_SENT. It never reads and never waits for a reply. A lost try is
        // COALESCED: the keeper sends the write once the lock is free. A write that did not leave this PC is NOT_SENT, and that
        // verdict is published at once. Not a safety function: it reaches only the head PLC, through a network and a scan.
        public static string Fire(string src) {
            string who = NormalSource(src);
            FireRec rec = new FireRec();
            rec.Seq = Interlocked.Increment(ref fireSeq);
            rec.Src = who;
            SendNudge(who, rec.Seq);
            int tid = NextTid();
            rec.Tid1 = tid;
            rec.Frame = WriteFrame(tid, RegStopReq, 1);
            decided.Reset();
            latest = rec;
            if (Monitor.TryEnter(sendLock, FireLockMs)) {
                try {
                    if (SendLocked(rec.Frame)) {
                        rec.Sent = true;
                        rec.Outcome = "SENT";
                        Interlocked.Increment(ref writesSent);
                    } else {
                        rec.Outcome = "NOT_SENT";
                    }
                } finally {
                    Monitor.Exit(sendLock);
                }
                if (rec.Outcome == "NOT_SENT") {
                    Publish(rec, VerdictNotSent, -1, "no stop write left this PC: the stop door is not connected or the send failed");
                }
                wake.Set();
                return rec.Outcome;
            }
            rec.Outcome = "COALESCED";
            pending = rec;
            wake.Set();
            return rec.Outcome;
        }

        // One pass of the keeper. The keeper thread calls it every KeeperPassMs. A test that does not start the keeper calls it
        // itself, with a clock of its own. nowMs is a millisecond clock, such as Environment.TickCount.
        public static void Step(int nowMs) {
            if (keeperUp && !connected) OnDisconnected(nowMs);
            if (!connected) TryConnect(nowMs);
            if (connected) ReadReplies();
            if (connected) SendPending();
            if (!connected) DropPending();
            if (connected) Liveness(nowMs);
            Readback(nowMs);
        }

        // ------------------------------------------------------------------ fires and sends (any thread)

        // Combined review fix (r1 item 32): the sidecar's nudge allow-list is "door" and "main", and a nudge from any other source is counted as bad and dropped.
        // The fire sites the main thread makes for its own reasons (a stale resolve, the arm sequence's failure exits) are the main thread's stop, so they are
        // "main" on the wire; the reason is the caller's (Invoke-HeadPlcStopFire is given it) and is not carried here. A name that is in none of these lists
        // is still "unknown", which the sidecar still refuses, so a new fire site that is not listed shows up as a dropped nudge in a test and not on a machine.
        private static string NormalSource(string src) {
            if (src == "door" || src == "main") return src;
            if (src == "resolve_stale" || src == "arm_readback" || src == "arm_unconfirmed" || src == "arm_leg_down" || src == "arm_error") return "main";
            return "unknown";
        }

        // Combined review fix (r1 item 40): clears the inherit flag of a socket's handle (SetHandleInformation, HANDLE_FLAG_INHERIT = 1, set to 0). The sidecar is started
        // with handle inheritance on, and a Winsock handle is inheritable unless it is made not to be, so the sidecar held a duplicate of whatever sockets this process
        // owned at its start: closing #3 here dropped only this process's handle, and the PLC went on seeing a connection that the duplicate kept open. Windows only;
        // anywhere else, and on any error, it returns false and changes nothing. Not run on Windows in this step.
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetHandleInformation(IntPtr hObject, uint dwMask, uint dwFlags);

        public static bool NoInherit(Socket s) {
            if (s == null) return false;
            try {
                return SetHandleInformation(s.Handle, 1u, 0u);
            } catch (Exception) {
                return false;
            }
        }

        private static void SendNudge(string who, int seq) {
            Socket u = nudgeSock;
            IPEndPoint to = nudgeEp;
            if (u == null || to == null) {
                Interlocked.Increment(ref nudgeErrors);
                return;
            }
            try {
                byte[] b = Encoding.ASCII.GetBytes("STOPPED src=" + who + " fire=" + seq.ToString(System.Globalization.CultureInfo.InvariantCulture));
                u.SendTo(b, 0, b.Length, SocketFlags.None, to);
                Interlocked.Increment(ref nudges);
            } catch (Exception) {
                Interlocked.Increment(ref nudgeErrors);
            }
        }

        private static int NextTid() {
            int t = Interlocked.Increment(ref tidSeq) & 0xFFFF;
            if (t == 0) t = Interlocked.Increment(ref tidSeq) & 0xFFFF;
            return t;
        }

        // A Modbus TCP write of one holding register (function 6), twelve bytes, unit 1.
        private static byte[] WriteFrame(int tid, int addr, int value) {
            byte[] f = new byte[12];
            f[0] = (byte)(tid >> 8);
            f[1] = (byte)tid;
            f[2] = 0;
            f[3] = 0;
            f[4] = 0;
            f[5] = 6;
            f[6] = 1;
            f[7] = 6;
            f[8] = (byte)(addr >> 8);
            f[9] = (byte)addr;
            f[10] = (byte)(value >> 8);
            f[11] = (byte)value;
            return f;
        }

        // A Modbus TCP read of holding registers (function 3), twelve bytes, unit 1.
        private static byte[] ReadFrame(int tid, int addr, int qty) {
            byte[] f = WriteFrame(tid, addr, qty);
            f[7] = 3;
            return f;
        }

        // Caller holds sendLock. True only when every byte went to the socket. A partial send closes the link, because the PLC
        // can never complete a partial write, so the write did not reach it.
        private static bool SendLocked(byte[] f) {
            Socket s = sock;
            if (s == null || !connected) return false;
            try {
                int n = s.Send(f, 0, f.Length, SocketFlags.None);
                if (n == f.Length) return true;
                CloseSocket();
                return false;
            } catch (SocketException ex) {
                if (ex.SocketErrorCode == SocketError.WouldBlock) return false;
                CloseSocket();
                return false;
            } catch (Exception) {
                CloseSocket();
                return false;
            }
        }

        // Caller holds sendLock, or could not get it within the timeout.
        private static void CloseSocket() {
            connected = false;
            Socket s = sock;
            sock = null;
            CloseQuiet(s);
        }

        // Combined review fix (r1 item 40): Shutdown(Both) first, so that the connection is closed on the wire even when another process holds a duplicate of the
        // handle; Close() alone releases only this process's handle. Both calls are in a try: a socket that is not connected, or a datagram socket, refuses Shutdown.
        private static void CloseQuiet(Socket s) {
            if (s == null) return;
            try {
                s.Shutdown(SocketShutdown.Both);
            } catch (Exception) {
            }
            try {
                s.Close();
            } catch (Exception) {
            }
        }

        // Called by the keeper, which does not hold the lock.
        private static void MarkDown() {
            bool got = Monitor.TryEnter(sendLock, CloseLockMs);
            try {
                CloseSocket();
            } finally {
                if (got) Monitor.Exit(sendLock);
            }
        }

        // Publishes the outcome of a fire, if it is still the latest one. An older fire never gets a verdict.
        private static void Publish(FireRec rec, string verdict, int countAfter, string detail) {
            if (!ReferenceEquals(latest, rec)) return;
            StopOutcome o = new StopOutcome(verdict, countAfter, detail);
            o.Seq = rec.Seq;
            o.Acks = rec.Acks;
            lastOutcome = o;
            decided.Set();
        }

        // ------------------------------------------------------------------ the keeper (one thread)

        private static void KeeperLoop() {
            while (!stopRequested) {
                try {
                    Step(Environment.TickCount);
                } catch (Exception ex) {
                    keeperErrors++;
                    lastError = "keeper: " + ex.GetType().Name + ": " + ex.Message;
                }
                wake.WaitOne(KeeperPassMs);
                wake.Reset();
            }
        }

        private static void OnDisconnected(int now) {
            keeperUp = false;
            livenessTid = -1;
            misses = 0;
            pends.Clear();
            rxLen = 0;
            FailIncompletePolls();
            nextConnectMs = unchecked(now + backoffMs);
        }

        private static void TryConnect(int now) {
            IPEndPoint ep = endpoint;
            if (ep == null) return;
            if (!connectNow && unchecked(now - nextConnectMs) < 0) return;
            connectNow = false;
            Socket s = null;
            try {
                s = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
                NoInherit(s);
                IAsyncResult ar = s.BeginConnect(ep, null, null);
                if (!ar.AsyncWaitHandle.WaitOne(ConnectTimeoutMs)) throw new TimeoutException("no connection within the timeout");
                s.EndConnect(ar);
                s.NoDelay = true;
                s.Blocking = false;
            } catch (Exception ex) {
                CloseQuiet(s);
                lastError = "connect to the stop door failed: " + ex.Message;
                backoffMs = Math.Min(backoffMs * 2, BackoffMaxMs);
                nextConnectMs = unchecked(now + backoffMs);
                return;
            }
            if (!Monitor.TryEnter(sendLock, CloseLockMs)) {
                CloseQuiet(s);
                connectNow = true;
                return;
            }
            try {
                sock = s;
                rxLen = 0;
                pends.Clear();
                livenessTid = -1;
                misses = 0;
                nextLivenessMs = now;
                backoffMs = BackoffMinMs;
                keeperUp = true;
                lastError = "";
                connected = true;
            } finally {
                Monitor.Exit(sendLock);
            }
        }

        private static void ReadReplies() {
            Socket s = sock;
            if (s == null) return;
            try {
                while (s.Available > 0) {
                    if (rx == null) rx = new byte[1024];
                    if (rxLen == rx.Length) {
                        if (rx.Length >= 65536) {
                            MarkDown();
                            return;
                        }
                        Array.Resize(ref rx, rx.Length * 2);
                    }
                    int n = s.Receive(rx, rxLen, rx.Length - rxLen, SocketFlags.None);
                    if (n <= 0) {
                        MarkDown();
                        return;
                    }
                    rxLen += n;
                }
            } catch (SocketException ex) {
                if (ex.SocketErrorCode != SocketError.WouldBlock) {
                    MarkDown();
                    return;
                }
            } catch (Exception) {
                MarkDown();
                return;
            }
            ParseFrames();
        }

        private static void ParseFrames() {
            int off = 0;
            while (rxLen - off >= 7) {
                int len = (rx[off + 4] << 8) | rx[off + 5];
                if (len < 2 || len > MaxPdu) {
                    MarkDown();
                    return;
                }
                int total = 6 + len;
                if (rxLen - off < total) break;
                int tid = (rx[off] << 8) | rx[off + 1];
                int fc = rx[off + 7];
                HandleReply(tid, fc, off + 8, total - 8);
                off += total;
            }
            if (off > 0) {
                Buffer.BlockCopy(rx, off, rx, 0, rxLen - off);
                rxLen -= off;
            }
        }

        // pdu is the index of the byte after the function code; pduLen counts the bytes from there to the end of the frame.
        private static void HandleReply(int tid, int fc, int pdu, int pduLen) {
            bool bad = (fc & 0x80) != 0;
            Pend pe;
            if (pends.TryGetValue(tid, out pe)) {
                pends.Remove(tid);
                Poll p = pe.Owner;
                if (p.Closed) return;
                if (pe.Kind == PendStatus) {
                    p.SDone = true;
                    if (!bad && fc == 3 && pduLen >= 49 && rx[pdu] == 48) {
                        p.State = Word(pdu + 1, IdxState);
                        p.Count = Word(pdu + 1, IdxCount);
                        p.SGood = true;
                    }
                } else {
                    p.RDone = true;
                    if (!bad && fc == 3 && pduLen >= 3 && rx[pdu] == 2) {
                        p.Req = Word(pdu + 1, 0);
                        p.RGood = true;
                    }
                }
                return;
            }
            if (tid == livenessTid) {
                livenessTid = -1;
                misses = 0;
                if (!bad && fc == 3 && pduLen >= 49 && rx[pdu] == 48) {
                    countSeen = Word(pdu + 1, IdxCount);
                    countKnown = true;
                }
                return;
            }
            if (!bad && fc == 6) {
                FireRec lt = latest;
                if (lt != null && (tid == lt.Tid1 || tid == lt.Tid2)) lt.Acks++;
            }
        }

        private static int Word(int at, int idx) {
            return (rx[at + 2 * idx] << 8) | rx[at + 2 * idx + 1];
        }

        private static void SendPending() {
            FireRec p = pending;
            if (p == null) return;
            if (!Monitor.TryEnter(sendLock, KeeperLockMs)) return;
            bool sent;
            try {
                if (ReferenceEquals(pending, p)) pending = null;
                sent = SendLocked(p.Frame);
            } finally {
                Monitor.Exit(sendLock);
            }
            if (sent) {
                p.Sent = true;
                Interlocked.Increment(ref writesSent);
            } else {
                p.Outcome = "NOT_SENT";
                Publish(p, VerdictNotSent, -1, "the coalesced write did not leave this PC");
            }
        }

        private static void DropPending() {
            FireRec p = pending;
            if (p == null) return;
            pending = null;
            p.Outcome = "NOT_SENT";
            Publish(p, VerdictNotSent, -1, "the coalesced write was dropped: the stop door is not connected");
        }

        private static void Liveness(int now) {
            if (livenessTid >= 0 && unchecked(now - livenessSentMs) >= LivenessTimeoutMs) {
                livenessTid = -1;
                misses++;
                if (misses >= LivenessMisses) {
                    lastError = "three liveness reads (D100) on the stop door were not answered";
                    MarkDown();
                    return;
                }
            }
            if (livenessTid >= 0 || unchecked(now - nextLivenessMs) < 0) return;
            if (!Monitor.TryEnter(sendLock, KeeperLockMs)) return;
            try {
                int t = NextTid();
                if (SendLocked(ReadFrame(t, RegStatusStart, RegStatusCount))) {
                    livenessTid = t;
                    livenessSentMs = now;
                    nextLivenessMs = unchecked(now + LivenessMs);
                }
            } finally {
                Monitor.Exit(sendLock);
            }
        }

        // ------------------------------------------------------------------ the readback (keeper only)

        private static void Readback(int now) {
            FireRec lt = latest;
            if (rbActive && !ReferenceEquals(lt, seen)) rbActive = false;
            if (!rbActive) {
                if (lt == null || ReferenceEquals(lt, seen)) return;
                if (lt.Outcome == "NOT_SENT") {
                    seen = lt;
                    return;
                }
                if (!lt.Sent) return;
                StartReadback(lt, now);
            }
            // Pending decision 16: one second write, only when nothing has answered the first within ResendNoReplyMs.
            if (!seen.Resent && seen.Acks == 0 && connected && unchecked(now - rbStartMs) >= ResendNoReplyMs) {
                TryResend();
            }
            while (nextPoll < PollCount && unchecked(now - rbStartMs) >= nextPoll * GapMs) {
                if (!IssuePoll()) break;
                nextPoll++;
            }
            EvaluateReadback(now);
        }

        private static void StartReadback(FireRec lt, int now) {
            rbActive = true;
            seen = lt;
            rbStartMs = now;
            baseKnown = countKnown;
            baseCount = countSeen;
            polls = new List<Poll>();
            evalIdx = 0;
            nextPoll = 0;
            haveOk = false;
            lastOk = -1;
        }

        // Caller is the keeper. Sends the second write of the fire, once.
        private static void TryResend() {
            if (!Monitor.TryEnter(sendLock, KeeperLockMs)) return;
            try {
                if (!connected || sock == null) return;
                int t = NextTid();
                seen.Tid2 = t;
                seen.Resent = true;
                if (SendLocked(WriteFrame(t, RegStopReq, 1))) Interlocked.Increment(ref resends);
            } finally {
                Monitor.Exit(sendLock);
            }
        }

        // One readback poll: the STATUS group and STOP_REQ in one send. False when the send lock was busy, and the poll is
        // then issued on the next pass. A poll that cannot be sent is a failed reading.
        private static bool IssuePoll() {
            if (!Monitor.TryEnter(sendLock, KeeperLockMs)) return false;
            try {
                Poll p = new Poll();
                polls.Add(p);
                int t1 = NextTid();
                int t2 = NextTid();
                pends[t1] = new Pend(PendStatus, p);
                pends[t2] = new Pend(PendReq, p);
                byte[] a = ReadFrame(t1, RegStatusStart, RegStatusCount);
                byte[] b = ReadFrame(t2, RegStopReq, 1);
                byte[] both = new byte[a.Length + b.Length];
                Buffer.BlockCopy(a, 0, both, 0, a.Length);
                Buffer.BlockCopy(b, 0, both, a.Length, b.Length);
                if (!SendLocked(both)) {
                    FailPoll(p);
                    pends.Remove(t1);
                    pends.Remove(t2);
                }
            } finally {
                Monitor.Exit(sendLock);
            }
            return true;
        }

        private static void EvaluateReadback(int now) {
            if (unchecked(now - rbStartMs) >= WindowMs) {
                FailIncompletePolls();
                while (polls.Count < PollCount) {
                    Poll f = new Poll();
                    FailPoll(f);
                    polls.Add(f);
                }
                nextPoll = PollCount;
            }
            while (evalIdx < polls.Count && polls[evalIdx].Complete) {
                Reading r = polls[evalIdx].ToReading();
                evalIdx++;
                if (r.Ok) {
                    haveOk = true;
                    lastOk = r.Count;
                }
                if (Satisfied(r, seen.Acks, baseKnown, baseCount)) {
                    Conclude(VerdictAcked, r.Count, "stop latched in the PLC and STOP_REQ consumed (STOP_REQ_COUNT " + r.Count + ", writes acknowledged " + seen.Acks + ")");
                    return;
                }
            }
            if (evalIdx >= PollCount) {
                int after = haveOk ? lastOk : -1;
                Conclude(VerdictNotConfirmed, after, "readback did not prove this stop (writes acknowledged " + seen.Acks + ", last good STOP_REQ_COUNT " + after + ")");
            }
        }

        private static void Conclude(string verdict, int countAfter, string detail) {
            rbActive = false;
            if (haveOk) {
                countSeen = lastOk;
                countKnown = true;
            }
            Publish(seen, verdict, countAfter, detail);
        }

        private static void FailPoll(Poll p) {
            p.SDone = true;
            p.RDone = true;
            p.SGood = false;
            p.RGood = false;
            p.Closed = true;
        }

        private static void FailIncompletePolls() {
            for (int i = 0; i < polls.Count; i++) {
                if (!polls[i].Complete) FailPoll(polls[i]);
            }
        }

        // ------------------------------------------------------------------ helper types

        private sealed class FireRec {
            public int Seq;
            public string Src;
            public byte[] Frame;
            public int Tid1 = -1;
            public int Tid2 = -1;
            public int Acks;
            public bool Resent;
            public volatile bool Sent;
            public volatile string Outcome;
        }

        private sealed class Poll {
            public bool SDone;
            public bool RDone;
            public bool SGood;
            public bool RGood;
            public bool Closed;
            public int State;
            public int Count;
            public int Req;

            public bool Complete { get { return SDone && RDone; } }
            public bool Ok { get { return SGood && RGood; } }

            public Reading ToReading() {
                return new Reading(Ok, State, Req, Count);
            }
        }

        private sealed class Pend {
            public readonly int Kind;
            public readonly Poll Owner;

            public Pend(int kind, Poll owner) {
                Kind = kind;
                Owner = owner;
            }
        }

        private sealed class HoldJob {
            public int Ms;
            public ManualResetEvent Held;

            public void Run() {
                if (!Monitor.TryEnter(sendLock, 1000)) {
                    Held.Set();
                    return;
                }
                try {
                    Held.Set();
                    Thread.Sleep(Ms);
                } finally {
                    Monitor.Exit(sendLock);
                }
            }
        }
    }
}
'@

$script:headBackend = 'vendor-udp'
$script:headBackendWhy = ''
# Combined review fix (g1 item 1): the PLC mode (plc-sim or plc-bench) that the evidence latch replaced with refused, or '' when the backend never was one. The stop
# leg and the gantry-token revoke honour it, so that the stop the latch triggers, and every stop after it, still reach the PLC's stop leg while that leg is open
# (docs/HEAD-BACKEND.md section 1.4: refused sends no head datagram or PLC write except the stop leg). Set by the latch only.
$script:headBackendPre = ''
$script:headNetWatchOn = $false
$script:headNicOnMachine = $false
$script:headRefusedPrefixes = $null
$script:headT13Window = $null

# ------------------------------------------------------------ reading values

# The names of an object's properties, exactly as written (no case folding). Returned with a leading comma.
function Get-HeadPropertyNames($obj) {
    $names = New-Object System.Collections.ArrayList
    if ($null -ne $obj -and $obj -is [System.Management.Automation.PSCustomObject]) {
        foreach ($p in $obj.PSObject.Properties) { [void]$names.Add([string]$p.Name) }
    }
    return ,$names.ToArray()
}

# A property's value, looked up with exact case. $null when the object has no such property. Returned with a leading comma,
# so that an empty JSON array stays an array.
function Get-HeadPropertyValue($obj, [string]$name) {
    if ($null -eq $obj -or -not ($obj -is [System.Management.Automation.PSCustomObject])) { return $null }
    foreach ($p in $obj.PSObject.Properties) {
        # Combined review fix (g1 item 12): the name is compared ordinally. -ceq is case-sensitive but still culture-sensitive, so a key spelt with a soft hyphen or a
        # zero-width character matched its plain name here and was then looked up by other readers as a different key.
        if ([string]::Equals([string]$p.Name, $name, [System.StringComparison]::Ordinal)) { return ,$p.Value }
    }
    return $null
}

# Combined review fix (g1 item 12): ordinal string equality for text that comes from a file. -ceq and -cne are case-sensitive but culture-sensitive: under pwsh 7.4
# (ICU) a soft hyphen or a zero-width character inside a word compares equal to the plain word, so 'dr<U+00AD>op' passed as 'drop' and then missed the ordinal
# hashtable that maps a policy name to its code, where $null cast to 0 meant hold. True only for a string equal to $b code point for code point.
function Test-HeadOrdinalEq($a, [string]$b) {
    if (-not ($a -is [string])) { return $false }
    return [bool][string]::Equals([string]$a, $b, [System.StringComparison]::Ordinal)
}

# The member of $list that equals the text ordinally (the member itself, so the caller holds the canonical literal), or $null.
function Get-HeadOrdinalMember($text, $list) {
    if (-not ($text -is [string])) { return $null }
    foreach ($m in @($list)) {
        if ([string]::Equals([string]$text, [string]$m, [System.StringComparison]::Ordinal)) { return [string]$m }
    }
    return $null
}

# Whether $list holds the text, compared ordinally.
function Test-HeadOrdinalIn($text, $list) {
    return [bool]($null -ne (Get-HeadOrdinalMember $text $list))
}

# A refusal in the shape Resolve-HeadBackendText returns.
function New-HeadRefusal([string]$why) {
    return @{ backend = 'refused'; why = $why; t13 = $null }
}

# ------------------------------------------------------------ addresses

# A dotted IPv4 literal: four decimal groups, no leading zeros, each 0 to 255. Digits are 0 to 9 only (not every Unicode digit).
function Test-HeadIpv4Literal([string]$ip) {
    if ($ip -cnotmatch '^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$') { return $false }
    foreach ($g in @($Matches[1], $Matches[2], $Matches[3], $Matches[4])) {
        if ([int]$g -gt 255) { return $false }
    }
    return $true
}

# The /24 of an IPv4 literal, as its first three octets ("192.168.2"), or $null.
function Get-HeadPrefix([string]$ip) {
    if (-not (Test-HeadIpv4Literal $ip)) { return $null }
    $parts = $ip.Split([char]46)
    return ($parts[0] + '.' + $parts[1] + '.' + $parts[2])
}

# The two loopback literals a plc-sim host may be.
function Test-HeadLoopbackLiteral([string]$h) {
    return [bool](($h -ceq '127.0.0.1') -or ($h -ceq '::1'))
}

# The /24s the three board and controller addresses sit in. Returned as an array of three prefixes, or $null when any
# address is not an IPv4 literal (then nothing can be checked against them, and the caller refuses).
function Get-HeadRefusedPrefixes([string]$zmcIp, [string]$gantryIp, [string]$headIp) {
    $list = New-Object System.Collections.ArrayList
    foreach ($ip in @($zmcIp, $gantryIp, $headIp)) {
        $p = Get-HeadPrefix $ip
        if ($null -eq $p) { return $null }
        [void]$list.Add($p)
    }
    return $list.ToArray()
}

# Whether a plc.host lies in a refused /24, or cannot be checked at all (then it counts as a machine address).
function Test-HeadHostIsMachine([string]$h, $prefixes) {
    if ($null -eq $prefixes) { return $true }
    $p = Get-HeadPrefix $h
    if ($null -eq $p) { return $true }
    return [bool]($prefixes -contains $p)
}

# ------------------------------------------------------------ the T13 window

# A UTC time of the form 2026-11-05T09:00:00Z, or $null. Read with AssumeUniversal, so that no local time zone shifts it.
# ConvertFrom-Json types an ISO 8601 string as a DateTime under pwsh 7 and keeps it a string under Windows PowerShell 5.1. A DateTime
# whose Kind is Utc came from a text ending in Z, whatever the local zone; it is accepted when it has whole seconds. Any other
# DateTime (an offset, or no zone) is refused, as the text form is. pwsh 7 also takes a lower-case z and a zero fraction, which 5.1
# refuses as text: a window written that way is accepted under pwsh 7 and refused on the machine, which fails closed (step S3b).
function Read-HeadUtcText($text) {
    if ($text -is [DateTime]) {
        $dt = [DateTime]$text
        if (($dt.Kind -ne [DateTimeKind]::Utc) -or (($dt.Ticks % 10000000) -ne 0)) { return $null }
        return $dt
    }
    $t = [string]$text
    if ($t -cnotmatch '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$') { return $null }
    $d = [DateTime]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    $ok = [DateTime]::TryParseExact($t, "yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$d)
    if ($ok) { return $d }
    return $null
}

# The problems with a t13_window object, as text. An empty list means the window is well formed and contains $nowUtc.
# A window is at most 120 minutes (max_minutes), its end is after its start, and the current time lies inside it.
function Get-HeadT13Problems($win, [DateTime]$nowUtc) {
    $problems = New-Object System.Collections.ArrayList
    if (-not ($win -is [System.Management.Automation.PSCustomObject])) {
        [void]$problems.Add('no t13_window is committed in docs/HEAD-PLC-GATE.json')
        return $problems.ToArray()
    }
    $names = Get-HeadPropertyNames $win
    foreach ($k in @('from', 'to', 'operator', 'max_minutes')) {
        if (-not (Test-HeadOrdinalIn $k $names)) { [void]$problems.Add('the t13_window has no ' + $k) }
    }
    $from = Read-HeadUtcText (Get-HeadPropertyValue $win 'from')
    $to = Read-HeadUtcText (Get-HeadPropertyValue $win 'to')
    if ($null -eq $from) { [void]$problems.Add('t13_window.from must be a UTC time such as 2026-11-05T09:00:00Z') }
    if ($null -eq $to) { [void]$problems.Add('t13_window.to must be a UTC time such as 2026-11-05T11:00:00Z') }
    $op = Get-HeadPropertyValue $win 'operator'
    if (-not (($op -is [string]) -and ($op.Trim().Length -gt 0))) { [void]$problems.Add('t13_window.operator must name the operator') }
    $mm = Get-HeadPropertyValue $win 'max_minutes'
    $mmOk = [bool]((($mm -is [int]) -or ($mm -is [long])) -and ($mm -ge 1) -and ($mm -le 120))
    if (-not $mmOk) { [void]$problems.Add('t13_window.max_minutes must be an integer from 1 to 120') }
    if ($null -ne $from -and $null -ne $to) {
        if ($to -le $from) { [void]$problems.Add('t13_window.to must be after t13_window.from') }
        elseif ($mmOk -and ((($to - $from).TotalMinutes) -gt [double]$mm)) { [void]$problems.Add('the t13_window is longer than max_minutes') }
        if ($nowUtc -lt $from) { [void]$problems.Add('the T13 window has not opened yet') }
        if ($nowUtc -ge $to) { [void]$problems.Add('the T13 window has ended') }
    }
    return $problems.ToArray()
}

# Whether the T13 window has ended, or cannot be read. An unreadable window counts as ended, so that it fails closed.
function Test-HeadT13Expired($win, [DateTime]$nowUtc) {
    if (-not ($win -is [System.Management.Automation.PSCustomObject])) { return $true }
    $to = Read-HeadUtcText (Get-HeadPropertyValue $win 'to')
    if ($null -eq $to) { return $true }
    return [bool]($nowUtc -ge $to)
}

# ------------------------------------------------------------ the gate file and the GO hash

# SHA-256 of the UTF-8 bytes (no BOM) of the LF form of a text, as lowercase hex.
function Get-HeadSha256Hex([string]$text) {
    $lf = $text.Replace("`r`n", "`n").Replace("`r", "`n")
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($lf)
    $h = [System.Security.Cryptography.SHA256]::Create()
    try { return ([System.BitConverter]::ToString($h.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant() } finally { $h.Dispose() }
}

# The gate body (docs/HEAD-BACKEND.md section 1.4): the lines strictly between the begin and end marker lines, each followed
# by LF. Each marker must occur exactly once, as a whole line, and the end marker must come after the begin marker. $null
# when the markers do not allow that.
function Get-HeadGateBody([string]$text) {
    $lines = $text.Replace("`r`n", "`n").Replace("`r", "`n").Split([char]10)
    $begin = -1
    $end = -1
    $nBegin = 0
    $nEnd = 0
    for ($i = 0; $i -lt $lines.Length; $i++) {
        if ($lines[$i] -ceq $script:HeadGateBegin) { $nBegin++; $begin = $i }
        if ($lines[$i] -ceq $script:HeadGateEnd) { $nEnd++; $end = $i }
    }
    if ($nBegin -ne 1 -or $nEnd -ne 1 -or $end -le $begin) { return $null }
    $sb = New-Object System.Text.StringBuilder
    for ($i = $begin + 1; $i -lt $end; $i++) { [void]$sb.Append($lines[$i]).Append("`n") }
    return $sb.ToString()
}

# The problems with the parsed gate file, as text. The file must hold exactly the keys of section 1.4, NO-GO or GO, nine gates,
# a t13_window that is null or an object, a bench_sessions array, r7_hb_ok a boolean and residuals_sha256 null or 64 hex digits.
function Get-HeadGateProblems($gate) {
    $problems = New-Object System.Collections.ArrayList
    if (-not ($gate -is [System.Management.Automation.PSCustomObject])) {
        [void]$problems.Add('docs/HEAD-PLC-GATE.json is not one JSON object')
        return $problems.ToArray()
    }
    $names = Get-HeadPropertyNames $gate
    foreach ($k in $script:HeadGateKeys) {
        if (-not (Test-HeadOrdinalIn $k $names)) { [void]$problems.Add("gate file key '" + $k + "' is missing") }
    }
    foreach ($n in $names) {
        if (-not (Test-HeadOrdinalIn $n $script:HeadGateKeys)) { [void]$problems.Add("gate file has an unknown key '" + $n + "'") }
    }
    $schema = Get-HeadPropertyValue $gate 'schema'
    if ((-not (($schema -is [int]) -or ($schema -is [long]))) -or ($schema -ne 1)) { [void]$problems.Add('gate file schema must be the integer 1') }
    $verdict = Get-HeadPropertyValue $gate 'verdict'
    if ((-not ($verdict -is [string])) -or (-not ((Test-HeadOrdinalEq $verdict 'NO-GO') -or (Test-HeadOrdinalEq $verdict 'GO')))) { [void]$problems.Add("gate file verdict must be 'NO-GO' or 'GO'") }
    $gates = Get-HeadPropertyValue $gate 'gates'
    if (-not ($gates -is [System.Management.Automation.PSCustomObject])) {
        [void]$problems.Add('gate file gates must be an object')
    } else {
        $gn = Get-HeadPropertyNames $gates
        foreach ($g in $script:HeadGateNames) {
            if (-not (Test-HeadOrdinalIn $g $gn)) { [void]$problems.Add('gate ' + $g + ' is missing') }
            elseif (-not ((Get-HeadPropertyValue $gates $g) -is [string])) { [void]$problems.Add('gate ' + $g + ' must be a string') }
        }
    }
    $t13 = Get-HeadPropertyValue $gate 't13_window'
    if ($null -ne $t13 -and -not ($t13 -is [System.Management.Automation.PSCustomObject])) { [void]$problems.Add('gate file t13_window must be null or an object') }
    $bench = Get-HeadPropertyValue $gate 'bench_sessions'
    if (-not ($bench -is [array])) { [void]$problems.Add('gate file bench_sessions must be an array') }
    $r7 = Get-HeadPropertyValue $gate 'r7_hb_ok'
    if (-not (($r7 -is [bool]) -and (-not $r7))) { [void]$problems.Add('gate file r7_hb_ok must be the boolean false') }
    $sha = Get-HeadPropertyValue $gate 'residuals_sha256'
    if ($null -ne $sha -and -not (($sha -is [string]) -and ($sha -cmatch '^[0-9a-f]{64}$'))) { [void]$problems.Add('gate file residuals_sha256 must be null or 64 lower-case hex digits') }
    return $problems.ToArray()
}

# A GO is honoured only when residuals_sha256 equals the SHA-256 of the gate body in docs/SAFETY-RESIDUALS.md, recomputed
# here. A NO-GO needs no check. The GO path is written and tested, but Resolve-HeadBackendText refuses plc-machine in any case.
function Test-HeadGateGo($gate, [string]$residualsText) {
    $problems = New-Object System.Collections.ArrayList
    $verdict = Get-HeadPropertyValue $gate 'verdict'
    if (-not (Test-HeadOrdinalEq $verdict 'GO')) { return $problems.ToArray() }
    $body = Get-HeadGateBody $residualsText
    if ($null -eq $body) {
        [void]$problems.Add('a GO needs exactly one begin marker and one end marker in docs/SAFETY-RESIDUALS.md, the end after the begin')
    } else {
        $sha = Get-HeadPropertyValue $gate 'residuals_sha256'
        if (-not (([string]$sha) -ceq (Get-HeadSha256Hex $body))) {
            [void]$problems.Add('a GO is honoured only when residuals_sha256 equals the SHA-256 of the gate body (the entry has changed, or the hash is wrong)')
        }
    }
    return $problems.ToArray()
}

# ------------------------------------------------------------ machine evidence

# The machine evidence (docs/HEAD-BACKEND.md section 1.5), as the names of the items found. $zmcSimulated removes the ZMC and
# the gantry report, because machine_sim feeds both; a NIC on a machine /24 is always evidence.
function Test-HeadMachineEvidence([bool]$zmcConnected, [bool]$zmcSimulated, [bool]$nicOnMachine, [bool]$gantryHeard) {
    $found = New-Object System.Collections.ArrayList
    if ($zmcConnected -and (-not $zmcSimulated)) { [void]$found.Add('ZMC connected') }
    if ($nicOnMachine) { [void]$found.Add('a local NIC on a machine /24') }
    if ($gantryHeard -and (-not $zmcSimulated)) { [void]$found.Add('a gantry board report') }
    return $found.ToArray()
}

# Whether this machine has an address in one of the refused /24s. Loopback never counts. $null prefixes count as yes, so that
# an address that cannot be checked fails closed.
function Test-HeadNicOnMachine($prefixes) {
    if ($null -eq $prefixes) { return $true }
    foreach ($ni in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        foreach ($ua in $ni.GetIPProperties().UnicastAddresses) {
            $a = $ua.Address
            if ($a.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }
            $t = $a.ToString()
            if ($t.StartsWith('127.', [System.StringComparison]::Ordinal)) { continue }
            $p = Get-HeadPrefix $t
            if (($null -ne $p) -and ($prefixes -contains $p)) { return $true }
        }
    }
    return $false
}

# Compiles the NIC watcher once, subscribes it, and clears any flag left over. Returns whether the subscription is in place.
# It throws when the source does not compile, and the caller turns that into a refusal.
function Start-HeadNetWatch {
    if (-not ('SmtHeadPlc.V1.NetWatch' -as [type])) {
        Add-Type -TypeDefinition $script:HeadNetWatchSource -Language CSharp
    }
    [SmtHeadPlc.V1.NetWatch]::Subscribe()
    [void][SmtHeadPlc.V1.NetWatch]::TakeChanged()
    $script:headNetWatchOn = [bool][SmtHeadPlc.V1.NetWatch]::Subscribed
    return $script:headNetWatchOn
}

# ------------------------------------------------------------ resolution

# Combined review fix (g1 item 24): whether a JSON text is exactly one strict JSON object, as the text itself, before it is parsed. Returns '' when it is, else the
# reason. ConvertFrom-Json is lenient under pwsh 7 (it unrolls a one-element top-level array into its element, and takes comments, trailing commas and single
# quotes), and the Rust and Python readers of the same file are strict, so the same file could select plc-sim here and be refused there, and the Rust console would
# read it as not vendor-udp. How strict ConvertFrom-Json is under Windows PowerShell 5.1 is not verified here (it is a different parser, and no 5.1 run is part of these
# checks), so this filter does not rely on it: it applies the strict rules to the text itself, the same on every PowerShell. The checks: the text begins with an opening
# brace, nothing but white space follows the object that brace opens, no comment, no single-quoted string, no comma before a closing bracket or where a value is needed, and no
# bare word but true, false and null. Regression review fix (rank 22): and every number is in the JSON number grammar (no leading zero or plus sign, no hexadecimal, no bare
# fraction, no trailing dot, no -Infinity), and no string holds a raw character below 0x20 (a tab or a line break must be escaped). It decides nothing else: ConvertFrom-Json still
# has to parse what this lets through. Reads nothing, sends nothing.
function Test-HeadStrictObjectText([string]$text) {
    if ([string]::IsNullOrEmpty($text)) { return 'the text is empty' }
    $n = $text.Length
    $depth = 0
    $started = $false
    $ended = $false
    $inStr = $false
    $last = ' '
    $i = 0
    while ($i -lt $n) {
        $code = [int]$text[$i]
        if ($inStr) {
            if ($code -lt 32) { return 'a string holds a raw control character (JSON requires it escaped)' }
            if ($code -eq 92) {
                if (($i + 1 -lt $n) -and ([int]$text[$i + 1] -lt 32)) { return 'a string holds a raw control character (JSON requires it escaped)' }
                $i = $i + 2
                continue
            }
            if ($code -eq 34) { $inStr = $false; $last = 'v' }
            $i++
            continue
        }
        if (($code -eq 32) -or ($code -eq 9) -or ($code -eq 10) -or ($code -eq 13)) { $i++; continue }
        if ($ended) { return 'text follows the end of the object' }
        if (-not $started) {
            if ($code -ne 123) { return 'it does not begin with an opening brace (a top-level array, or text before the object)' }
            $started = $true
            $depth = 1
            $last = '{'
            $i++
            continue
        }
        if ($code -eq 34) { $inStr = $true; $i++; continue }
        if (($code -eq 123) -or ($code -eq 91)) { $depth++; $last = [string][char]$code; $i++; continue }
        if (($code -eq 125) -or ($code -eq 93)) {
            if ($last -ceq ',') { return 'a comma stands before a closing bracket' }
            $depth--
            $last = 'v'
            if ($depth -eq 0) { $ended = $true }
            $i++
            continue
        }
        if ($code -eq 44) {
            if (($last -ceq ',') -or ($last -ceq '{') -or ($last -ceq '[') -or ($last -ceq ':')) { return 'a comma stands where a value is needed' }
            $last = ','
            $i++
            continue
        }
        if ($code -eq 58) { $last = ':'; $i++; continue }
        if ($code -eq 47) { return 'it holds a comment' }
        if ($code -eq 39) { return 'it holds a single-quoted string' }
        $isTok = ((($code -ge 48) -and ($code -le 57)) -or (($code -ge 65) -and ($code -le 90)) -or (($code -ge 97) -and ($code -le 122)) -or ($code -eq 43) -or ($code -eq 45) -or ($code -eq 46))
        if ($isTok) {
            $j = $i
            while ($j -lt $n) {
                $cj = [int]$text[$j]
                if ((($cj -ge 48) -and ($cj -le 57)) -or (($cj -ge 65) -and ($cj -le 90)) -or (($cj -ge 97) -and ($cj -le 122)) -or ($cj -eq 43) -or ($cj -eq 45) -or ($cj -eq 46)) { $j++ } else { break }
            }
            $tok = $text.Substring($i, $j - $i)
            $first = [int]$tok[0]
            if ((($first -ge 65) -and ($first -le 90)) -or (($first -ge 97) -and ($first -le 122))) {
                if (($tok -cne 'true') -and ($tok -cne 'false') -and ($tok -cne 'null')) { return 'it holds a bare word that is not true, false or null' }
            } elseif (-not [regex]::IsMatch($tok, '\A-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?\z')) {
                return 'it holds a number that is not in the JSON number grammar'
            }
            $last = 'v'
            $i = $j
            continue
        }
        return 'it holds a character that JSON does not allow outside a string'
    }
    if ($inStr) { return 'a string is not closed' }
    if (-not $ended) { return 'the object is not closed' }
    return ''
}

# The PLC endpoint a sidecar and the stop leg are started with, from a parsed head-backend.json, validated once (combined review fix, g1 items 3 and 23). $mode is
# plc-sim or plc-bench. Returns @{ ok; host; port; abort_hold_ms; python; mode; why }. The checks are the ones that Read-HeadPlcStopEndpoint and Read-HeadLinkConfig made
# at every start and the resolver did not make: plc.port a whole number from 1 to 65535, plc.host a literal IPv4 address (and, under plc-sim, the loopback 127.0.0.1;
# ::1 is not an IPv4 literal and was never usable), link.python an absolute path, and plc.abort_hold_ms (absent gives 5000) a whole number from 1 to 60000. The reasons
# are the readers' own. $forSidecar false checks the host and the port only (the stop leg's reader, which has never needed link.python or the hold). Reads nothing and
# sends nothing.
function Get-HeadPlcEndpointFromConfig($hb, [string]$mode, [bool]$forSidecar = $true) {
    $bad = @{ ok = $false; host = ''; port = 0; abort_hold_ms = 0; python = ''; mode = $mode; why = '' }
    $plc = Get-HeadPropertyValue $hb 'plc'
    $h = [string](Get-HeadPropertyValue $plc 'host')
    $p = Get-HeadPropertyValue $plc 'port'
    $port = 0
    $parsed = [int]::TryParse([string]$p, [System.Globalization.NumberStyles]::Integer, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$port)
    if ((-not $parsed) -or ($port -lt 1) -or ($port -gt 65535)) {
        $bad.why = 'plc.port is not a port number from 1 to 65535'
        return $bad
    }
    if (-not (Test-HeadIpv4Literal $h)) {
        $bad.why = 'plc.host is not a literal IPv4 address'
        return $bad
    }
    if (($mode -ceq 'plc-sim') -and (-not (Test-HeadLoopbackLiteral $h))) {
        $bad.why = 'plc-sim needs plc.host 127.0.0.1 (a loopback IPv4 literal; ::1 is not one)'
        return $bad
    }
    if (-not $forSidecar) {
        return @{ ok = $true; host = $h; port = $port; abort_hold_ms = 0; python = ''; mode = $mode; why = 'plc.host and plc.port are read' }
    }
    $python = [string](Get-HeadPropertyValue (Get-HeadPropertyValue $hb 'link') 'python')
    if (-not (Test-HeadLinkPython $python)) {
        $bad.why = 'link.python is not an absolute path'
        return $bad
    }
    # Step S9b (docs/HEAD-BACKEND.md section 3.5): plc.abort_hold_ms. Absent gives the default, 5000 ms. Present must be a JSON whole number from 1 to 60000; a null, a
    # string, a fraction or a boolean is refused (fail closed).
    $abortHoldMs = 5000
    $hasAbortHold = $false
    if ($plc -is [System.Management.Automation.PSCustomObject]) {
        foreach ($pp in $plc.PSObject.Properties) { if ([string]::Equals([string]$pp.Name, 'abort_hold_ms', [System.StringComparison]::Ordinal)) { $hasAbortHold = $true } }
    }
    if ($hasAbortHold) {
        $raw = Get-HeadPropertyValue $plc 'abort_hold_ms'
        $isWhole = (($raw -is [int]) -or ($raw -is [long]))
        if ((-not $isWhole) -or ($raw -lt 1) -or ($raw -gt 60000)) {
            $bad.why = 'plc.abort_hold_ms must be a whole number of milliseconds from 1 to 60000 in head-backend.json, so no sidecar is started'
            return $bad
        }
        $abortHoldMs = [int]$raw
    }
    return @{ ok = $true; host = $h; port = $port; abort_hold_ms = $abortHoldMs; python = $python; mode = $mode; why = 'plc.host, plc.port, link.python and plc.abort_hold_ms are read' }
}

# The first half of the resolver, on the head-backend.json text alone (docs/HEAD-BACKEND.md sections 1.1 and 1.2): the text is one strict JSON object, the keys are
# known, the schema is 1 and head.backend names a mode. Returns @{ ok; why; hb; mode }; ok is false, with the reason, for anything not understood. mode is the canonical
# literal of the list, matched ordinally (combined review fix, g1 item 12). It reads no document: vendor-udp needs none (combined review fix, g1 item 11).
function Read-HeadBackendRequest([string]$hbText) {
    $no = @{ ok = $false; why = ''; hb = $null; mode = '' }
    $strict = Test-HeadStrictObjectText $hbText
    if ($strict -ne '') { $no.why = 'head-backend.json is not one strict JSON object: ' + $strict; return $no }
    $hb = $null
    try { $hb = ConvertFrom-Json -InputObject $hbText } catch { $no.why = 'head-backend.json is not valid JSON'; return $no }
    if (-not ($hb -is [System.Management.Automation.PSCustomObject])) { $no.why = 'head-backend.json is not one JSON object'; return $no }
    foreach ($k in (Get-HeadPropertyNames $hb)) {
        if (-not (Test-HeadOrdinalIn $k $script:HeadBackendTopKeys)) { $no.why = "head-backend.json has an unknown key '" + $k + "'"; return $no }
    }
    $schema = Get-HeadPropertyValue $hb 'schema'
    if ((-not (($schema -is [int]) -or ($schema -is [long]))) -or ($schema -ne 1)) { $no.why = 'head-backend.json schema must be the integer 1'; return $no }
    $head = Get-HeadPropertyValue $hb 'head'
    $backend = Get-HeadPropertyValue $head 'backend'
    $mode = Get-HeadOrdinalMember $backend $script:HeadBackendModes
    if ($null -eq $mode) {
        $no.why = 'head.backend must be one of vendor-udp, plc-sim, plc-bench, plc-t13, plc-machine'
        return $no
    }
    return @{ ok = $true; why = ''; hb = $hb; mode = $mode }
}

# The resolver on texts (docs/HEAD-BACKEND.md sections 1.1 to 1.4). It returns a hashtable: backend (one of vendor-udp,
# plc-sim, plc-bench, plc-t13, refused), why (text for the operator and the journal), and t13 (the window, for plc-t13). For plc-sim and plc-bench it
# also returns plc (the block) and endpoint (Get-HeadPlcEndpointFromConfig's answer, validated once; combined review fix, g1 items 3 and 23).
# $prefixes are the refused /24s. $nicOnMachine is the NIC check at startup. Anything not understood is refused, and nothing
# falls back to vendor-udp.
function Resolve-HeadBackendText([string]$hbText, [string]$gateText, [string]$residualsText, [DateTime]$nowUtc, $prefixes, [bool]$nicOnMachine) {
    $req = Read-HeadBackendRequest $hbText
    if (-not $req.ok) { return (New-HeadRefusal ([string]$req.why)) }
    $hb = $req.hb
    $backend = [string]$req.mode
    if ($backend -ceq 'vendor-udp') {
        return @{ backend = 'vendor-udp'; why = 'head-backend.json says vendor-udp'; t13 = $null }
    }

    # From here a PLC backend was asked for, so the gate must be read and must check out.
    $gateStrict = Test-HeadStrictObjectText $gateText
    if ($gateStrict -ne '') { return (New-HeadRefusal ('docs/HEAD-PLC-GATE.json is not one strict JSON object: ' + $gateStrict)) }
    $gate = $null
    try { $gate = ConvertFrom-Json -InputObject $gateText } catch { return (New-HeadRefusal 'docs/HEAD-PLC-GATE.json is not valid JSON') }
    $gateProblems = @(Get-HeadGateProblems $gate)
    if ($gateProblems.Count -eq 0) { $gateProblems = @(Test-HeadGateGo $gate $residualsText) }
    if ($gateProblems.Count -gt 0) { return (New-HeadRefusal ('gate: ' + ($gateProblems -join '; '))) }
    if ($backend -ceq 'plc-machine') {
        return (New-HeadRefusal 'plc-machine is not built in step S3 (docs/HEAD-BACKEND.md section 1.4); refused')
    }

    $plc = Get-HeadPropertyValue $hb 'plc'
    if (-not ($plc -is [System.Management.Automation.PSCustomObject])) { return (New-HeadRefusal 'a PLC backend needs a plc object in head-backend.json') }
    foreach ($k in (Get-HeadPropertyNames $plc)) {
        if (-not (Test-HeadOrdinalIn $k $script:HeadPlcKeys)) { return (New-HeadRefusal ("plc has an unknown key '" + $k + "'")) }
    }
    $plcHost = [string](Get-HeadPropertyValue $plc 'host')

    # Step S14 (docs/HEAD-BACKEND.md section 6.6): the vacuum-on-stop policy is read for every PLC backend, before the mode rules. A value that
    # is not the string hold or drop refuses, and drop refuses until the gate records G3 (pending decision 1 and pending decision 12).
    $vp = Get-HeadPlcValvePolicy $plc $gate
    if (-not $vp.ok) { return (New-HeadRefusal ([string]$vp.why)) }

    if ($backend -ceq 'plc-sim') {
        # Combined review fix (g1 items 3 and 23): the endpoint is validated here, with the checks the readers made at every start, so a file that no reader can use
        # resolves refused with the reason, and the sidecar and the stop leg are later given the values checked now.
        $ep = Get-HeadPlcEndpointFromConfig $hb 'plc-sim'
        if (-not $ep.ok) { return (New-HeadRefusal ([string]$ep.why)) }
        if ($nicOnMachine) { return (New-HeadRefusal 'machine evidence at startup under plc-sim: a local NIC on a machine /24') }
        return @{ backend = 'plc-sim'; why = 'head-backend.json selects plc-sim (mock PLC, no machine)'; t13 = $null; plc = $plc; valve_policy = [string]$vp.name; endpoint = $ep }
    }

    if ($backend -ceq 'plc-bench') {
        if (-not (Test-HeadIpv4Literal $plcHost)) { return (New-HeadRefusal 'plc-bench needs a literal IPv4 plc.host outside the refused /24s') }
        if (Test-HeadHostIsMachine $plcHost $prefixes) { return (New-HeadRefusal 'plc.host lies in a refused /24 (ZMC, gantry or head)') }
        $session = Get-HeadPropertyValue $plc 'bench_session'
        if ((-not ($session -is [string])) -or ($session.Length -eq 0)) { return (New-HeadRefusal 'plc-bench needs plc.bench_session') }
        # The list is kept in a variable first. Get-HeadPropertyValue returns an array value as one item (return ,value), so
        # @(Get-HeadPropertyValue ...) wraps the whole list as a single entry, and no session would be found. The same return rule
        # holds in Windows PowerShell 5.1, but only pwsh 7.4 was run. Found by the resolve test's plc-bench case (step S3b).
        $benchList = Get-HeadPropertyValue $gate 'bench_sessions'
        $found = $false
        foreach ($b in @($benchList)) {
            if (Test-HeadOrdinalEq (Get-HeadPropertyValue $b 'id') $session) { $found = $true }
        }
        if (-not $found) { return (New-HeadRefusal 'plc.bench_session names no entry in the gate file bench_sessions') }
        $ep = Get-HeadPlcEndpointFromConfig $hb 'plc-bench'
        if (-not $ep.ok) { return (New-HeadRefusal ([string]$ep.why)) }
        if ($nicOnMachine) { return (New-HeadRefusal 'machine evidence at startup under plc-bench: a local NIC on a machine /24') }
        return @{ backend = 'plc-bench'; why = 'head-backend.json selects plc-bench (bench session, no machine)'; t13 = $null; plc = $plc; valve_policy = [string]$vp.name; endpoint = $ep }
    }

    if ($backend -ceq 'plc-t13') {
        if (-not (Test-HeadIpv4Literal $plcHost)) { return (New-HeadRefusal 'plc-t13 needs a literal IPv4 plc.host outside the refused /24s') }
        if (Test-HeadHostIsMachine $plcHost $prefixes) { return (New-HeadRefusal 'plc.host lies in a refused /24 (ZMC, gantry or head)') }
        $win = Get-HeadPropertyValue $gate 't13_window'
        $winProblems = @(Get-HeadT13Problems $win $nowUtc)
        if ($winProblems.Count -gt 0) { return (New-HeadRefusal ('t13_window: ' + ($winProblems -join '; '))) }
        return @{ backend = 'plc-t13'; why = 'head-backend.json selects plc-t13 inside the committed T13 window'; t13 = $win; valve_policy = [string]$vp.name }
    }

    return (New-HeadRefusal 'unknown head backend')
}

# The resolver on files: what webui-server.ps1 calls at the top level. It reads the three files, decides the refused /24s,
# and, only for a PLC backend, starts the NIC watcher and checks the NICs once, at startup. A file that cannot be read throws,
# and the caller latches refused. The results are kept in script variables for the tick.
function Resolve-HeadBackend([string]$hbPath, [string]$gatePath, [string]$residualsPath, [string]$zmcIp, [string]$gantryIp, [string]$headIp) {
    $utf8 = New-Object System.Text.UTF8Encoding($false, $true)
    $hbText = [System.IO.File]::ReadAllText($hbPath, $utf8)
    $gateText = ''
    $residualsText = ''
    # Combined review fix (g1 item 11): the mode is read first, and the gate and residuals documents are read only for a PLC mode, each read failing closed for that
    # mode only (a refusal that names the document). An explicit vendor-udp, and a head-backend.json that is refused on its own text, touch neither document, so an
    # unreadable document can no longer turn a machine that never opted into a PLC into a refused one.
    $req = Read-HeadBackendRequest $hbText
    if ($req.ok -and ([string]$req.mode -cne 'vendor-udp')) {
        try {
            if (Test-Path -LiteralPath $gatePath) { $gateText = [System.IO.File]::ReadAllText($gatePath, $utf8) }
        } catch { return (New-HeadRefusal ('docs/HEAD-PLC-GATE.json could not be read: ' + $_.Exception.Message)) }
        try {
            if (Test-Path -LiteralPath $residualsPath) { $residualsText = [System.IO.File]::ReadAllText($residualsPath, $utf8) }
        } catch { return (New-HeadRefusal ('docs/SAFETY-RESIDUALS.md could not be read: ' + $_.Exception.Message)) }
    }
    $prefixes = Get-HeadRefusedPrefixes $zmcIp $gantryIp $headIp
    $script:headRefusedPrefixes = $prefixes
    $script:headPlcEndpoint = $null
    $res = Resolve-HeadBackendText $hbText $gateText $residualsText ([DateTime]::UtcNow) $prefixes $false
    if (($res.backend -cne 'vendor-udp') -and ($res.backend -cne 'refused')) {
        try { [void](Start-HeadNetWatch) } catch { return (New-HeadRefusal ('the NIC watcher did not start: ' + $_.Exception.Message)) }
        $script:headNicOnMachine = [bool](Test-HeadNicOnMachine $prefixes)
        $res = Resolve-HeadBackendText $hbText $gateText $residualsText ([DateTime]::UtcNow) $prefixes $script:headNicOnMachine
    }
    $script:headT13Window = $res.t13
    # The plc block, kept for the translator's scale and motion values (step S9). Only the two PLC backends that build a link keep it.
    $script:headPlcCfg = $null
    if (($res.backend -ceq 'plc-sim') -or ($res.backend -ceq 'plc-bench')) { $script:headPlcCfg = $res.plc }
    # Combined review fix (g1 items 3 and 23): the endpoint the resolver validated, kept for the stop leg and the sidecar, which are started from this copy and not from a
    # second read of the file. Editing head-backend.json while the server runs therefore changes neither (a restart is needed), as docs/HEAD-BACKEND.md section 1.2 says.
    $script:headPlcEndpoint = $null
    if (($res.backend -ceq 'plc-sim') -or ($res.backend -ceq 'plc-bench')) { $script:headPlcEndpoint = $res.endpoint }
    # Step S14: the resolved vacuum-on-stop policy name, kept for the two backends that build a link (as headPlcCfg is). Get-HeadPlcResolvedValvePolicy
    # reads it. It is empty for every other backend, and for a refused one.
    $script:headPlcValvePolicy = ''
    if (($res.backend -ceq 'plc-sim') -or ($res.backend -ceq 'plc-bench')) { $script:headPlcValvePolicy = [string]$res.valve_policy }
    return $res
}

# ------------------------------------------------------------ the latch and the tick

# Latches refused (docs/HEAD-BACKEND.md section 1.3). From here on the backend reads refused: Invoke-Arm refuses, and no head
# frame is sent under the Send-Head-Udp guard. The first latch is the only one that acts. Once the backend reads refused the
# tick's check does not run, so no second safe state is entered. The cause is passed on to Enter-SafeState, which records it.
# docs/SAFETY-RESIDUALS.md (2026-11-03 (software, nothing fitted) - step S3) records that these two causes are not yet
# registered in journal_store.py CAUSES.
function Invoke-HeadBackendLatch([string]$cause, [string]$why) {
    if ([string]$script:headBackend -ceq 'refused') { return }
    # Combined review fix (g1 item 1): the mode that is replaced is remembered, because the stop that Enter-SafeState takes below runs after the flip, and every
    # gate of the PLC stop leg and of the token revoke read the backend. Before this they read refused, and the stop that the latch itself triggered fired no PLC
    # STOP_REQ and revoked no gantry token (the second stop door, with its own copy of the backend, was the only head stop that left).
    $latchedFrom = [string]$script:headBackend
    if (($latchedFrom -ceq 'plc-sim') -or ($latchedFrom -ceq 'plc-bench')) { $script:headBackendPre = $latchedFrom }
    $script:headBackend = 'refused'
    $script:headBackendWhy = $why
    if ($null -ne ${function:Enter-SafeState}) { Enter-SafeState $why $cause }
}

# Called from Update-BoardReports on every tick, under plc-sim, plc-bench and plc-t13 only. Under plc-t13 it ends the window
# when t13_window.to has passed; under plc-sim and plc-bench it latches on any machine evidence. Machine evidence is allowed
# under plc-t13 (docs/HEAD-BACKEND.md section 1.4).
function Invoke-HeadEvidenceCheck {
    $mode = [string]$script:headBackend
    if ($mode -ceq 'plc-t13') {
        if (Test-HeadT13Expired $script:headT13Window ([DateTime]::UtcNow)) {
            Invoke-HeadBackendLatch 'head_backend_t13_expired' 'the T13 window has ended (t13_window.to has passed): refused'
        }
        return
    }
    if (($mode -cne 'plc-sim') -and ($mode -cne 'plc-bench')) { return }
    if (('SmtHeadPlc.V1.NetWatch' -as [type]) -and [SmtHeadPlc.V1.NetWatch]::TakeChanged()) {
        $script:headNicOnMachine = [bool](Test-HeadNicOnMachine $script:headRefusedPrefixes)
    }
    $gantryHeard = $false
    if ($null -ne $script:boardRx) { $gantryHeard = ([long]$script:boardRx.stats.gantry.n -gt 0) }
    $evidence = @(Test-HeadMachineEvidence ([bool]$script:controllerConnected) ([bool]$script:zmcSimulated) ([bool]$script:headNicOnMachine) $gantryHeard)
    if ($evidence.Count -gt 0) {
        Invoke-HeadBackendLatch 'head_backend_evidence' ('machine evidence under ' + $mode + ': ' + ($evidence -join ', '))
    }
}

# ------------------------------------------------------------ refusals with no PLC behind them

# ---- The head PLC translator (step S9, docs/HEAD-BACKEND.md sections 3.2 to 3.4, 4.1 and 3.5) -----------------------------------
# Pure functions, except Submit-HeadPlcOp, which writes one REQ line through Submit-HeadPlcLine and only under plc-sim and plc-bench.
# Nothing here translates a vendor frame at run time: ConvertFrom-HeadFrame exists for the verification test, and the site
# branches build typed ops (section 3.1). Windows PowerShell 5.1 and pwsh 7 both run this: no ternary, no null-conditional
# or null-coalescing operator, no && or ||.

$script:HeadPlcNozzleLettersUpper = @('A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J', 'M', 'N')
$script:HeadPlcNozzleLettersLower = @('a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'm', 'n')
$script:HeadPlcParkedNozzles = @(5, 7)

# Axis a = n-1 is the Z lift of nozzle n (0..7); axis 8+(n-1) is its R rotation (8..15). Decision 17, option A (decided, 2026-11-04):
# nozzles 5 and 7 are parked, so their Z axes (4 and 6, R8) and their R axes (12 and 14) take no move.
function Get-HeadPlcParkedAxisMask {
    return [long]((1 -shl 4) -bor (1 -shl 6) -bor (1 -shl 12) -bor (1 -shl 14))
}

function New-HeadPlcRefusal([string]$code, [string]$detail) {
    return @{ ok = $false; code = $code; why = $detail; body = '' }
}

# The text of a whole number for an HL1 line, in the invariant culture.
function ConvertTo-HeadPlcText($value) {
    return ([long]$value).ToString([System.Globalization.CultureInfo]::InvariantCulture)
}

# Serial compare over 16 bits (section 2.3): DONE_SEQ has reached SEQ when the difference, modulo 65536, is below 32768.
function Test-HeadPlcSeqReached([long]$seq, [long]$doneSeq) {
    $d = ($doneSeq - $seq) -band 0xFFFF
    return ($d -lt 32768)
}

# Milliseconds of the 7.2 window (section 3.2): t = ceil(1000 x SPEED / ACCEL), which must lie in 50..5000. Returns '' when the window
# admits the motion, and the reason when it does not. DELTA is the count the motion moves: the target for a relative move, and the
# target less the believed count for an absolute one.
function Test-HeadPlcWindow([long]$speed, [long]$accel, [long]$delta) {
    if (($speed -lt 10) -or ($speed -gt 200000)) { return 'SPEED outside 10..200000' }
    if (($accel -lt 1) -or ($accel -gt 4000000)) { return 'ACCEL outside 1..4000000' }
    if ([Math]::Abs([double]$delta) -gt 999999) { return '|DELTA| over 999999' }
    $t = [long][Math]::Ceiling(1000.0 * [double]$speed / [double]$accel)
    if (($t -lt 50) -or ($t -gt 5000)) { return ('t ' + (ConvertTo-HeadPlcText $t) + ' ms outside 50..5000') }
    return ''
}

# The PLC count of a Z move (section 3.2): the host gives the depth in mm, positive down, and the PLC count is negative down, so
# the count is minus the rounded product. Null when the scale is not set (head_scale_unset). AwayFromZero, as section 3.2 has it.
function ConvertTo-HeadPlcCount([double]$downMm, $plcPpm) {
    if ($null -eq $plcPpm) { return $null }
    $scale = [double]$plcPpm
    if ($scale -le 0) { return $null }
    $r = [Math]::Round($downMm * $scale, [MidpointRounding]::AwayFromZero)
    return [long](0 - $r)
}

# The host's z_heights, positive down in the host scale, from a PLC count (section 4.1): round(-count x host / plc), AwayFromZero.
# Storing the raw count would read every nozzle as up.
function ConvertFrom-HeadPlcCount([long]$count, $hostPpm, $plcPpm) {
    if (($null -eq $hostPpm) -or ($null -eq $plcPpm)) { return $null }
    if (([double]$plcPpm) -le 0) { return $null }
    $r = [Math]::Round(([double](0 - $count)) * ([double]$hostPpm) / ([double]$plcPpm), [MidpointRounding]::AwayFromZero)
    return [long]$r
}

# The DONE rule (section 2.4 and 3.4). A move ticket is DONE only when it was ACKED with a SEQ, DONE_SEQ has reached that SEQ by the serial
# compare, the axis DONE bit is set in the ST mask, and the ABORTED bit is clear, and it was not ACKED by an earlier PLC boot (narrow check of fix chain 3, hold_relaxat-F2: a ticket that Set-HeadPlcBootEnded
# has marked is never DONE, why boot_ended). Returns @{ done; why }. A valve ticket has no DONE: its
# belief follows the VALVE_STATE readback instead (Get-HeadPlcBelievedValveOn).
function Get-HeadPlcDoneReport($ticket, $fields, [int]$axis) {
    if ([string]$ticket.state -cne 'ACKED') { return @{ done = $false; why = 'not_acked' } }
    # Narrow check of fix chain 3 (hold_relaxat-F2; docs/SAFETY-RESIDUALS.md, 2026-11-07, "narrow check of fix chain 3: fixes, headplc"): a ticket that Set-HeadPlcBootEnded has marked was ACKED by an earlier
    # PLC boot, and the boot killed its move. DONE_SEQ restarts at 0 after a boot and counts through the same numbers, so it can reach the old SEQ, and a move of the new boot can set the axis DONE
    # bit; neither says anything about the dead move. It is never DONE: it stays ACKED, and nothing is queued for it.
    if ([bool]$ticket.bootEnded) { return @{ done = $false; why = 'boot_ended' } }
    $seq = [long]$ticket.seq
    if ($seq -lt 0) { return @{ done = $false; why = 'no_seq' } }
    $doneSeq = Get-HeadPlcNumField $fields 'done_seq'
    if ($doneSeq -lt 0) { return @{ done = $false; why = 'no_done_seq' } }
    if (-not (Test-HeadPlcSeqReached $seq $doneSeq)) { return @{ done = $false; why = 'seq_not_reached' } }
    $doneMask = Get-HeadPlcNumField $fields 'done'
    $abortedMask = Get-HeadPlcNumField $fields 'aborted'
    if (($doneMask -lt 0) -or ($abortedMask -lt 0)) { return @{ done = $false; why = 'no_mask' } }
    if ((($doneMask -shr $axis) -band 1) -ne 1) { return @{ done = $false; why = 'done_bit_clear' } }
    if ((($abortedMask -shr $axis) -band 1) -ne 0) { return @{ done = $false; why = 'aborted' } }
    return @{ done = $true; why = '' }
}

# Moves every ACKED move ticket to DONE when the rule above holds for each of its axes (its ticket.axes). Called with the newest ST fields.
# Returns the number of tickets it moved. Nothing is sent. Step S9c: when the link $hl is given, each ticket that moves is queued for its
# head.plc_ticket row on that link (section 8.4), and the tick writes it. Without a link nothing is queued.
function Update-HeadPlcDone($tickets, $fields, $hl = $null) {
    $moved = 0
    if ($null -eq $tickets) { return 0 }
    foreach ($key in @($tickets.Keys)) {
        $t = $tickets[$key]
        if ([string]$t.state -cne 'ACKED') { continue }
        if ([string]$t.kind -cne 'move') { continue }
        $allDone = $true
        foreach ($a in @($t.axes)) {
            $rep = Get-HeadPlcDoneReport $t $fields ([int]$a)
            if (-not $rep.done) { $allDone = $false }
        }
        if ($allDone -and (Set-HeadPlcTicketState $t 'DONE' '')) {
            $moved = $moved + 1
            [void](Add-HeadPlcTicketRow $hl ([long]$key) $t 'DONE' '')
        }
    }
    return $moved
}

# Valve masks (section 3.3, site 5): nozzle n is bit n-1, for nozzles 1 to 8 only (the PLC drives 1 to 8). -1 for any other nozzle.
function Get-HeadPlcValveMask([int]$nozzle) {
    if (($nozzle -lt 1) -or ($nozzle -gt 8)) { return -1 }
    return [long](1 -shl ($nozzle - 1))
}

# The effective nozzle count under plc (section 3.3, site 5a): the PLC drives eight, so a larger configured count is capped at eight.
function Get-HeadPlcEffectiveNozzleCount($nozzleCount) {
    $n = [int]$nozzleCount
    if ($n -gt 8) { return 8 }
    if ($n -lt 0) { return 0 }
    return $n
}

# One VALVE_SET for every effective nozzle at once (section 3.3, site 5a): mask the effective bits, value them when on, else zero.
function New-HeadPlcAllValvesOp($nozzleCount, [bool]$on) {
    $n = Get-HeadPlcEffectiveNozzleCount $nozzleCount
    $mask = [long](0)
    if ($n -gt 0) { $mask = [long]((1 -shl $n) - 1) }
    $value = [long](0)
    if ($on) { $value = $mask }
    return @{ op = 'VALVE_SET'; mask = $mask; value = $value; nozzles = $n }
}

# The typed op for one masked valve (section 3.3, site 5): mask = 1 << (n-1), value = on ? mask : 0. Refused for a nozzle the PLC does not drive.
function New-HeadPlcValveOp([int]$nozzle, [bool]$on) {
    $mask = Get-HeadPlcValveMask $nozzle
    if ($mask -lt 0) { return (New-HeadPlcRefusal 'nozzle_not_on_plc' ('nozzle ' + [string]$nozzle + ' is not on the head PLC')) }
    $value = [long]0
    if ($on) { $value = $mask }
    return @{ op = 'VALVE_SET'; mask = $mask; value = $value; nozzles = 1 }
}

# The HL1 body of a typed op (the text after id= in a REQ line, section 2.3), or a refusal. Every move is checked here before it is
# submitted: its axes are in 0..15, the R8 parked axes are masked out of a multi-axis command and refused alone (section 3.4, decision 17),
# and each remaining axis passes the 7.2 window. A VALVE_SET names only nozzles 1 to 8 and no value bit outside its mask. The sidecar checks
# the same things again at dispatch, so this check is the first line, not the only one.
#   move:  @{ op = 'MOVE_ABS' | 'MOVE_REL'; axes = @(); targets = @(); speeds = @(); accels = @(); deltas = @() }
#   valve: @{ op = 'VALVE_SET'; mask; value }
# Step S11b adds the three session operations (docs/HEAD-BACKEND.md section 4.2): @{ op = 'ARM' }, @{ op = 'CLEAR_FAULT'; epoch } (0 to 65535, the
# STOP_EPOCH the host read) and @{ op = 'SET_COUNT'; axes = @() } (distinct axes 0 to 15; the line always carries val=0, because the host declares
# a top and never another count). None is a move, so none carries want, and the sidecar refuses a body that does. Invoke-HeadPlcArm sends ARM and
# CLEAR_FAULT, and the Reset dialog (Invoke-HeadInitPlc) sends SET_COUNT, each through Submit-HeadPlcArmOp.
# Returns @{ ok; code; why; body; axes; targets; masked }.
function ConvertTo-HeadPlcRequest($op) {
    if ($null -eq $op) { return (New-HeadPlcRefusal 'head_plc_bad_op' 'no operation') }
    $name = [string]$op.op
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    if ($name -ceq 'VALVE_SET') {
        $mask = [long]$op.mask
        $value = [long]$op.value
        if (($mask -lt 1) -or ($mask -gt 255)) { return (New-HeadPlcRefusal 'nozzle_not_on_plc' 'the valve mask names a nozzle outside 1 to 8') }
        if (($value -band $mask) -ne $value) { return (New-HeadPlcRefusal 'head_plc_valve_mask' 'a value bit lies outside its mask') }
        $body = 'op=VALVE_SET mask=' + (ConvertTo-HeadPlcText $mask) + ' value=' + (ConvertTo-HeadPlcText $value)
        return @{ ok = $true; code = ''; why = ''; body = $body; axes = @(); targets = @(); masked = @() }
    }
    # Step S11b: ARM, CLEAR_FAULT and SET_COUNT (docs/SAFETY-RESIDUALS.md, step S11b). WARNING: a host check, not a safety function. The sidecar
    # checks the same things again at dispatch. The standing residuals hold: the E-stop is single-channel and needs a person; there is no external
    # device monitoring and no guard interlock; a Z height under the head PLC is a belief, not a measurement (residual 9).
    if ($name -ceq 'ARM') {
        return @{ ok = $true; code = ''; why = ''; body = 'op=ARM'; axes = @(); targets = @(); masked = @() }
    }
    if ($name -ceq 'CLEAR_FAULT') {
        $epochText = [string]$op.epoch
        if (-not [regex]::IsMatch($epochText, '^[0-9]{1,5}$')) { return (New-HeadPlcRefusal 'head_plc_bad_op' 'CLEAR_FAULT needs the STOP_EPOCH, a whole number from 0 to 65535') }
        if ([long]$epochText -gt 65535) { return (New-HeadPlcRefusal 'head_plc_bad_op' 'CLEAR_FAULT needs the STOP_EPOCH, a whole number from 0 to 65535') }
        return @{ ok = $true; code = ''; why = ''; body = ('op=CLEAR_FAULT epoch=' + (ConvertTo-HeadPlcText ([long]$epochText))); axes = @(); targets = @(); masked = @() }
    }
    if ($name -ceq 'SET_COUNT') {
        $scAxes = @()
        if ($null -ne $op.axes) { $scAxes = @($op.axes) }
        if ($scAxes.Count -lt 1) { return (New-HeadPlcRefusal 'head_plc_bad_op' 'SET_COUNT names no axis') }
        $scParked = [long](Get-HeadPlcParkedAxisMask)
        $scKept = @()
        $scMasked = @()
        $scSeen = @{}
        foreach ($scRaw in $scAxes) {
            $scText = [string]$scRaw
            if (-not [regex]::IsMatch($scText, '^[0-9]{1,2}$')) { return (New-HeadPlcRefusal 'head_plc_bad_axis' 'a SET_COUNT axis is not a whole number from 0 to 15') }
            $sa = [long]$scText
            if ($sa -gt 15) { return (New-HeadPlcRefusal 'head_plc_bad_axis' ('axis ' + (ConvertTo-HeadPlcText $sa) + ' is outside 0..15')) }
            if ($scSeen.ContainsKey([string]$sa)) { return (New-HeadPlcRefusal 'head_plc_bad_op' ('SET_COUNT names axis ' + (ConvertTo-HeadPlcText $sa) + ' twice')) }
            $scSeen[[string]$sa] = $true
            if ((($scParked -shr [int]$sa) -band 1) -eq 1) { $scMasked += $sa; continue }
            $scKept += $sa
        }
        if ($scKept.Count -eq 0) { return (New-HeadPlcRefusal 'nozzle_r8_parked' 'every axis asked for is parked (nozzles 5 and 7)') }
        $scList = @()
        foreach ($sa in $scKept) { $scList += (ConvertTo-HeadPlcText $sa) }
        return @{ ok = $true; code = ''; why = ''; body = ('op=SET_COUNT ax=' + ($scList -join ':') + ' val=0'); axes = $scKept; targets = @(); masked = $scMasked }
    }
    if (($name -cne 'MOVE_ABS') -and ($name -cne 'MOVE_REL')) { return (New-HeadPlcRefusal 'head_plc_bad_op' ('no PLC op named ' + $name)) }
    $axes = @($op.axes)
    $targets = @($op.targets)
    $speeds = @($op.speeds)
    $accels = @($op.accels)
    $deltas = @($op.deltas)
    if (($axes.Count -lt 1) -or ($axes.Count -ne $targets.Count) -or ($axes.Count -ne $speeds.Count) -or ($axes.Count -ne $accels.Count) -or ($axes.Count -ne $deltas.Count)) {
        return (New-HeadPlcRefusal 'head_plc_bad_op' 'the axis lists do not agree in length')
    }
    $parked = [long](Get-HeadPlcParkedAxisMask)
    $keptAxes = @()
    $keptTargets = @()
    $keptSpeeds = @()
    $keptAccels = @()
    $masked = @()
    for ($i = 0; $i -lt $axes.Count; $i++) {
        $a = [long]$axes[$i]
        if (($a -lt 0) -or ($a -gt 15)) { return (New-HeadPlcRefusal 'head_plc_bad_axis' ('axis ' + (ConvertTo-HeadPlcText $a) + ' is outside 0..15')) }
        if ((($parked -shr [int]$a) -band 1) -eq 1) {
            $masked += $a
            continue
        }
        $sp1 = [long]$speeds[$i]
        $ac1 = [long]$accels[$i]
        $dl1 = [long]$deltas[$i]
        $win = Test-HeadPlcWindow $sp1 $ac1 $dl1
        if ($win -cne '') { return (New-HeadPlcRefusal 'head_plc_window' ('axis ' + (ConvertTo-HeadPlcText $a) + ': ' + $win)) }
        $keptAxes += $a
        $keptTargets += [long]$targets[$i]
        $keptSpeeds += [long]$speeds[$i]
        $keptAccels += [long]$accels[$i]
    }
    if ($keptAxes.Count -eq 0) { return (New-HeadPlcRefusal 'nozzle_r8_parked' 'every axis asked for is parked (nozzles 5 and 7)') }
    $zAxis = $false
    foreach ($a in $keptAxes) { if ($a -le 7) { $zAxis = $true } }
    $want = 'none'
    if ($zAxis) { $want = 'Z' }
    $ax = @(); $tg = @(); $sp = @(); $ac = @()
    foreach ($a in $keptAxes) { $ax += (ConvertTo-HeadPlcText $a) }
    foreach ($v in $keptTargets) { $tg += (ConvertTo-HeadPlcText $v) }
    foreach ($v in $keptSpeeds) { $sp += (ConvertTo-HeadPlcText $v) }
    foreach ($v in $keptAccels) { $ac += (ConvertTo-HeadPlcText $v) }
    $body = 'op=' + $name + ' ax=' + ($ax -join ':') + ' tgt=' + ($tg -join ':') + ' spd=' + ($sp -join ':') + ' acc=' + ($ac -join ':') + ' want=' + $want
    return @{ ok = $true; code = ''; why = ''; body = $body; axes = $keptAxes; targets = $keptTargets; masked = $masked }
}

# A vendor frame read back to its meaning (section 3.3), for the verification test ONLY. The runtime never calls this (section 3.1).
#   00<steps><A..N>  a Z lift, steps signed (negative is down); the PLC op it becomes is MOVE_ABS, or a bounded up MOVE_REL when unknown
#   00<steps><a..n>  an R rotation; the PLC op it becomes is MOVE_REL
#   00<n>k / 00<n>q  a vacuum valve on / off for n 1 to 12; n 13 to 24 is the blow-off pair, refused under plc (site 7)
# Returns @{ ok; kind; nozzle; steps; on; plc; why }. A frame of any other shape is ok = false with why 'unmapped'.
function ConvertFrom-HeadFrame([string]$frame) {
    if ($frame -cmatch '^00(-?[0-9]{1,6})([A-Z])$') {
        $steps = [long]$matches[1]
        $idx = [array]::IndexOf([string[]]$script:HeadPlcNozzleLettersUpper, [string]$matches[2])
        if ($idx -lt 0) { return @{ ok = $false; kind = ''; nozzle = 0; steps = 0; on = $false; plc = ''; why = 'unmapped letter' } }
        $n = $idx + 1
        if ($n -gt 8) { return @{ ok = $false; kind = 'z'; nozzle = $n; steps = $steps; on = $false; plc = 'refused'; why = 'nozzle_not_on_plc' } }
        return @{ ok = $true; kind = 'z'; nozzle = $n; steps = $steps; on = $false; plc = 'MOVE_ABS'; why = '' }
    }
    if ($frame -cmatch '^00(-?[0-9]{1,6})([a-jmn])$') {
        $steps = [long]$matches[1]
        $idx = [array]::IndexOf([string[]]$script:HeadPlcNozzleLettersLower, [string]$matches[2])
        if ($idx -lt 0) { return @{ ok = $false; kind = ''; nozzle = 0; steps = 0; on = $false; plc = ''; why = 'unmapped letter' } }
        $n = $idx + 1
        if ($n -gt 8) { return @{ ok = $false; kind = 'r'; nozzle = $n; steps = $steps; on = $false; plc = 'refused'; why = 'nozzle_not_on_plc' } }
        return @{ ok = $true; kind = 'r'; nozzle = $n; steps = $steps; on = $false; plc = 'MOVE_REL'; why = '' }
    }
    if ($frame -cmatch '^00([0-9]{1,2})([kq])$') {
        $n = [int]$matches[1]
        $on = ($matches[2] -ceq 'k')
        if (($n -ge 1) -and ($n -le 12)) {
            if ($n -gt 8) { return @{ ok = $true; kind = 'valve'; nozzle = $n; steps = 0; on = $on; plc = 'refused'; why = 'nozzle_not_on_plc' } }
            return @{ ok = $true; kind = 'valve'; nozzle = $n; steps = 0; on = $on; plc = 'VALVE_SET'; why = '' }
        }
        if (($n -ge 13) -and ($n -le 24)) { return @{ ok = $true; kind = 'blow'; nozzle = ($n - 12); steps = 0; on = $on; plc = 'refused'; why = 'head_plc_no_blow' } }
    }
    return @{ ok = $false; kind = ''; nozzle = 0; steps = 0; on = $false; plc = ''; why = 'unmapped' }
}

# Whether a nozzle is parked under plc (decision 17, option A).
function Test-HeadPlcNozzleParked([int]$nozzle) {
    return (@($script:HeadPlcParkedNozzles) -contains $nozzle)
}

# The believed Z count of a nozzle (section 3.3, site 4). A pending Z (a move ticket on its axis that is SUBMITTED, QUEUED or WRITING, or
# ACKED and not yet DONE) is believed at the deeper of its old count and its target: the more negative count. A count that is not valid
# is unknown whatever is pending, and returns $null: the caller treats an unknown nozzle as down (strict under plc).
# Regression review fix (rank 1, docs/SAFETY-RESIDUALS.md, 2026-11-06, "regression review fixes: headplc"): with the newest status in $fields an ACKED move counts only while it is in
# flight (Test-HeadPlcTicketInFlight), so a move that a stop aborted, which stays ACKED for good, no longer holds the belief at its deeper target; the count the PLC reports decides.
# Without $fields every ACKED ticket counts, as before (fail closed). A nozzle whose move was aborted is also marked suspect by Update-HeadPlcSuspect, and a suspect count is not valid.
function Get-HeadPlcBelievedZCount($tickets, [int]$nozzle, [bool]$countValid, [long]$readCount, $fields = $null) {
    $axis = $nozzle - 1
    $deepest = $null
    if ($null -ne $tickets) {
        foreach ($key in @($tickets.Keys)) {
            $t = $tickets[$key]
            if ([string]$t.kind -cne 'move') { continue }
            $st = [string]$t.state
            if (@('SUBMITTED', 'QUEUED', 'WRITING', 'ACKED') -cnotcontains $st) { continue }
            if ((@($t.axes) -contains $axis) -and (-not (Test-HeadPlcTicketInFlight $t $fields $axis))) { continue }
            $axes = @($t.axes)
            for ($i = 0; $i -lt $axes.Count; $i++) {
                if ([int]$axes[$i] -ne $axis) { continue }
                $targets = @($t.targets)
                $target = [long]$targets[$i]
                if (($null -eq $deepest) -or ($target -lt $deepest)) { $deepest = $target }
            }
        }
    }
    if (-not $countValid) { return $null }
    if ($null -eq $deepest) { return [long]$readCount }
    if ($readCount -lt $deepest) { return [long]$readCount }
    return [long]$deepest
}

# Regression review fix (rank 7): whether a LOST valve-ON ticket still holds its valve believed ON. It holds until a status SAMPLED after the loss was learned exists
# ($statusAtMs, the clock of Get-MonoMs, is the sample time recvMs - ageMs of the newest ST; the ticket's lostAt is stamped by Set-HeadPlcTicketState on the same clock). From such a
# status the VALVE_STATE readback decides, as it does for every valve. A ticket with no lostAt, and a call with no status time, hold (fail closed). A status sampled before the
# loss was learned does not release it: the write may have landed after that sample. The loss says only that nobody can say whether the write reached the PLC. Pure.
function Test-HeadPlcLostValveHolds($t, [double]$statusAtMs) {
    if ($null -eq $t) { return $false }
    $lostAt = -1.0
    if ($null -ne $t.lostAt) { try { $lostAt = [double]$t.lostAt } catch { $lostAt = -1.0 } }
    if ($lostAt -lt 0.0) { return $true }
    if ($statusAtMs -lt 0.0) { return $true }
    return ($statusAtMs -le $lostAt)
}

# The believed ON state of a valve (section 3.3, site 5). A pending VALVE-ON (SUBMITTED, QUEUED or WRITING) counts as ON from submit. After
# that the VALVE_STATE readback decides, so a valve-OFF stays ON until the readback reads 0.
# Combined review fix (g1 item 6): the newest ACKED valve ticket that names the nozzle, when it is an ON, also counts as ON until a status that has consumed its SEQ
# (ack_seq at or beyond it, by the serial compare) arrives: a status sampled before the ACK can show the bit clear, and that stale reading used to overrule the ACK
# and give a false "closed". Without a status, or without a SEQ on the ticket, it counts (fail closed). Only the newest ACKED ticket of the nozzle is read, so an
# old one cannot come back round the 16-bit SEQ. The OFF direction is as it was: an OFF stays ON until the readback reads 0.
# Regression review fix (rank 7): a LOST valve-ON ticket newer than the newest ACKED ticket that names the nozzle also counts as ON (Test-HeadPlcLostValveHolds) until a status
# sampled after the loss ($statusAtMs) exists; a later ACKED ticket on the nozzle decides instead, as for any other. Every such ticket counts, not only the newest one, because a LOST
# ON followed by a LOST OFF cannot say which of the two the PLC took. A LOST OFF needs no rule: it stays ON by the readback. Fail closed: this can only keep a valve believed ON.
function Get-HeadPlcBelievedValveOn($tickets, [int]$nozzle, $fields, [double]$statusAtMs = -1.0) {
    $bit = Get-HeadPlcValveMask $nozzle
    if ($bit -lt 0) { return $false }
    $readback = Get-HeadPlcNumField $fields 'valve_state'
    $readOn = $false
    if ($readback -ge 0) { $readOn = ((($readback -band $bit) -ne 0)) }
    $ackedId = [long]-1
    $acked = $null
    $lostOn = @()
    if ($null -ne $tickets) {
        foreach ($key in @($tickets.Keys)) {
            $t = $tickets[$key]
            if ([string]$t.kind -cne 'valve') { continue }
            $st = [string]$t.state
            if (($st -ceq 'ACKED') -and ((([long]$t.mask) -band $bit) -ne 0) -and ([long]$key -gt $ackedId)) { $ackedId = [long]$key; $acked = $t }
            # Regression review fix (rank 7): a valve-ON that ended LOST (the link dropped while it was WRITING, or the session ended) may or may not have reached the PLC.
            if (($st -ceq 'LOST') -and ((([long]$t.value) -band $bit) -ne 0)) { $lostOn += @{ id = [long]$key; t = $t } }
            if (@('SUBMITTED', 'QUEUED', 'WRITING') -cnotcontains $st) { continue }
            if ((([long]$t.value) -band $bit) -ne 0) { return $true }
        }
    }
    foreach ($lo in $lostOn) {
        if (([long]$lo.id) -gt $ackedId) {
            if (Test-HeadPlcLostValveHolds $lo.t $statusAtMs) { return $true }
        }
    }
    # RECORDED OPEN ITEM (narrow check of fix chain 3, hold_relaxat-F3; docs/SAFETY-RESIDUALS.md, 2026-11-07, "narrow check of fix chain 3: fixes, headplc", item 3): this hold does not read the boot mark. After a
    # PLC boot ACK_SEQ restarts at 0, so an ACKED ON ticket of the earlier boot stays believed ON here. Not changed: what a valve believed ON should be believed after a boot is the owner's question.
    if (($null -ne $acked) -and ((([long]$acked.value) -band $bit) -ne 0)) {
        $ackSeq = Get-HeadPlcNumField $fields 'ack_seq'
        if (($ackSeq -lt 0) -or ([long]$acked.seq -lt 0)) { return $true }
        if (-not (Test-HeadPlcSeqReached ([long]$acked.seq) $ackSeq)) { return $true }
    }
    return $readOn
}

# Submits one typed op to the head PLC (section 2.4). Under plc-sim and plc-bench only: under any other backend nothing is written and the
# answer is head_backend_refused, as before. The op is checked by ConvertTo-HeadPlcRequest first; a refusal there writes nothing. On a
# submitted ticket the table keeps what the ticket means (its kind, its axes and targets, or its valve value), for the DONE rule and the
# beliefs. Returns @{ ok; code; why; ticket; state }.
function Submit-HeadPlcOp($op = $null) {
    $b = [string]$script:headBackend
    if (($b -cne 'plc-sim') -and ($b -cne 'plc-bench')) {
        if (($b -eq '') -or ($b -ceq 'vendor-udp')) {
            return @{ ok = $false; code = 'head_backend_refused'; why = 'head backend is vendor-udp: no head PLC write'; ticket = [long]0; state = '' }
        }
        return @{ ok = $false; code = 'head_backend_refused'; why = ('head PLC is not wired under ' + $b + ' (plc-sim and plc-bench only)'); ticket = [long]0; state = '' }
    }
    # A refusal made by a builder (New-HeadPlcValveOp for a nozzle the PLC does not drive) is passed on with its own code, not read as a bad op.
    if (($op -is [hashtable]) -and $op.ContainsKey('ok') -and (-not [bool]$op.ok)) {
        return @{ ok = $false; code = [string]$op.code; why = [string]$op.why; ticket = [long]0; state = '' }
    }
    $conv = ConvertTo-HeadPlcRequest $op
    if (-not $conv.ok) { return @{ ok = $false; code = [string]$conv.code; why = [string]$conv.why; ticket = [long]0; state = '' } }
    # Step S11d (section 4.4): the span of a move, read before its ticket exists (the ticket would itself be a move pending on the axis).
    $hlPre = $script:headLink
    $spans = @()
    if ((([string]$op.op -ceq 'MOVE_ABS') -or ([string]$op.op -ceq 'MOVE_REL')) -and ($null -ne $hlPre)) { $spans = @(Get-HeadPlcOpSpans ([string]$op.op) $conv $hlPre) }
    $r = Submit-HeadPlcLine ([string]$conv.body) ([string]$op.op)
    $hl = $script:headLink
    if (($r.ticket -gt 0) -and ($null -ne $hl)) {
        $t = $hl.tickets[[string]$r.ticket]
        if ($null -ne $t) {
            if ([string]$op.op -ceq 'VALVE_SET') {
                $t.kind = 'valve'
                $t.op = 'VALVE_SET'
                $t.value = [long]$op.value
                $t.mask = [long]$op.mask
            } elseif (@('ARM', 'CLEAR_FAULT', 'SET_COUNT') -ccontains [string]$op.op) {
                # Step S11b: a session command is a ticket of kind cmd. It has no DONE rule of its own: the sidecar writes ACKED when the PLC consumed
                # the SEQ and accepted it, and Set-HeadPlcLinkLine moves the ticket to DONE then. The effect (ARMED, the latch cleared, COUNT_VALID)
                # is read from ST by the caller, and this ticket does not say it happened. Its axes are kept for a SET_COUNT, and no move or belief
                # scan reads them (each scan filters on kind move).
                $t.kind = 'cmd'
                $t.op = [string]$op.op
                $t.axes = @($conv.axes)
                if ([string]$op.op -ceq 'CLEAR_FAULT') { $t.epoch = [long][string]$op.epoch }
            } else {
                $t.kind = 'move'
                $t.axes = @($conv.axes)
                $t.targets = @($conv.targets)
                $t.spans = @($spans)
                # Step S9b: the op's name, and for an absolute Z move the host height it goes to (the next move on that axis starts from it).
                $t.op = [string]$op.op
                if (($op -is [hashtable]) -and ($null -ne $op['hostTarget'])) { $t.hostTarget = [long]$op['hostTarget'] }
            }
        }
    }
    $code = 'submitted'
    if (-not $r.ok) { $code = 'head_plc_refused' }
    return @{ ok = [bool]$r.ok; code = $code; why = [string]$r.why; ticket = [long]$r.ticket; state = [string]$r.state }
}

# ---- Step S9b (docs/HEAD-BACKEND.md sections 2.3, 3.2, 3.3 sites 4 and 6, 4.1; docs/SAFETY-RESIDUALS.md, step S9b) ----------------
# Pure functions, except that the call sites in webui-server.ps1 do the I/O. The Z and R builders return an op for Submit-HeadPlcOp, or
# a refusal (ok = false, code, why). Windows PowerShell 5.1 and pwsh 7 both run this: no ternary, no null-conditional, no && or ||.

# The vendor's steps per degree of R (its rotate-deg route, 6400 steps per 360 degrees). An ASSUMPTION carried over from webui-server.ps1:
# it is not measured on this machine (the S9b residuals), and scripts/test_camera_v2.py records the rig's own figure as -17.81 steps per degree.
$script:HeadPlcRStepsPerDeg = 17.778

# The Z counts of the ST line (z=c0:...:c7, axes 0 to 7, signed), as eight whole numbers, or $null when the field is not eight of them.
function Get-HeadPlcZCounts($fields) {
    $parts = @(([string]$fields['z']) -split ':')
    if ($parts.Count -ne 8) { return $null }
    $out = @()
    foreach ($p in $parts) {
        if (-not [regex]::IsMatch([string]$p, '^-?[0-9]{1,18}$')) { return $null }
        $out += [long]$p
    }
    return $out
}

# Whether the ST line says that the count of an axis is valid: bit a of the cv mask.
# [Written in place by step S11e (docs/HEAD-BACKEND.md section 4.1): the plain call is still the PLC's bit and nothing else, because the Reset's confirmation of a
# SET_COUNT reads the same bit. With $unlessSuspect true the answer is z_known: the bit is set and the axis is not suspect (the host's mask, or the suspect= word of
# the status that is passed). A suspect axis keeps its bit on the PLC (residual 10), so the gate and the builders ask with $unlessSuspect. WARNING: not a safety function.]
function Test-HeadPlcCountValid($fields, [int]$axis, [bool]$unlessSuspect = $false) {
    $cv = Get-HeadPlcNumField $fields 'cv'
    if ($cv -lt 0) { return $false }
    if ((($cv -shr $axis) -band 1) -ne 1) { return $false }
    if ($unlessSuspect -and (Test-HeadPlcAxisSuspect $axis $fields)) { return $false }
    return $true
}

# Whether a move ticket that is not yet DONE sits on an axis: SUBMITTED, QUEUED, WRITING or ACKED, the states the beliefs read.
# Combined review fix (g1 item 4): with the newest status given in $fields, an ACKED move counts only while it is in flight (the axis BUSY, DONE_SEQ short of its SEQ, or
# the status or the SEQ unknown), which is Test-HeadPlcInitPending's definition: a move that a stop aborted stays ACKED for good (the DONE rule needs ABORTED clear), and
# DONE_SEQ advances after an abort, so counting it kept the gantry token and the nozzle work gate shut until another Z command cured it. Without a status ($fields $null)
# every ACKED ticket counts, as before (fail closed). The gate opens only where the status shows the axis idle; the PLC's own refusals are unchanged.
function Test-HeadPlcAxisPending($tickets, [int]$axis, $fields = $null) {
    if ($null -eq $tickets) { return $false }
    if ($null -ne $fields) { return (Test-HeadPlcInitPending $tickets $fields $axis) }
    foreach ($key in @($tickets.Keys)) {
        $t = $tickets[$key]
        if ([string]$t.kind -cne 'move') { continue }
        if (@('SUBMITTED', 'QUEUED', 'WRITING', 'ACKED') -cnotcontains [string]$t.state) { continue }
        if (@($t.axes) -contains $axis) { return $true }
    }
    return $false
}

# The host height (steps, positive down) that the newest pending absolute Z move on an axis goes to, or $null when none is pending. The next
# move starts from it, so two up moves in flight do not both start from the same height (the vendor record holds the deeper height meanwhile).
# Regression review fix (rank 1): with the newest status in $fields only a move that is in flight (Test-HeadPlcTicketInFlight) gives a base, so the move that a stop aborted, which stays
# ACKED for good, no longer sets the base of every later move on the axis (a 30 mm Z down was refused z_travel_limit, and a 30 mm Z up built a MOVE_ABS that descends). Without $fields
# every ACKED ticket counts, as before (fail closed).
function Get-HeadPlcPendingZHostTarget($tickets, [int]$axis, $fields = $null) {
    if ($null -eq $tickets) { return $null }
    $bestId = [long]-1
    $best = $null
    foreach ($key in @($tickets.Keys)) {
        $t = $tickets[$key]
        if ([string]$t.kind -cne 'move') { continue }
        if ([string]$t.op -cne 'MOVE_ABS') { continue }
        if (@('SUBMITTED', 'QUEUED', 'WRITING', 'ACKED') -cnotcontains [string]$t.state) { continue }
        if ($null -eq $t.hostTarget) { continue }
        if (-not (@($t.axes) -contains $axis)) { continue }
        if (-not (Test-HeadPlcTicketInFlight $t $fields $axis)) { continue }
        if ([long]$t.id -gt $bestId) { $bestId = [long]$t.id; $best = [long]$t.hostTarget }
    }
    return $best
}

# The Z move op (site 4, section 3.2 and 3.3). steps is in the host scale, positive down; curHost is the vendor record's height (host steps).
# A known Z (COUNT_VALID set) gets MOVE_ABS to the PLC count of the target height, with DELTA = target less the believed count. An unknown Z
# (COUNT_VALID clear) gets a bounded MOVE_REL up, at most unknownRaiseMaxMm; a down move on it is refused. A down move on a known Z is gated
# by the Z-down gate of section 5.2 (step S10b), which Move-NozzleZPlc applies before this builder is called. Nozzles 5 and 7 are refused (decision 17, option A). Nothing is sent here.
# Returns the op (ok = true, with op, axes, targets, speeds, accels, deltas, hostTarget, known) or a refusal.
function New-HeadPlcZMoveOp([int]$noz, [long]$steps, [long]$curHost, $hostPpm, $plcPpm, $fields, $tickets, $zSpeed, $zAccel, $unknownRaiseMaxMm, $maxDownMm = $null) {
    if (($noz -lt 1) -or ($noz -gt 8)) { return (New-HeadPlcRefusal 'nozzle_not_on_plc' ('nozzle ' + [string]$noz + ' is not on the head PLC. Nothing was sent.')) }
    if (Test-HeadPlcNozzleParked $noz) { return (New-HeadPlcRefusal 'nozzle_r8_parked' ('Nozzle ' + [string]$noz + ' is parked (decision 17, option A): its Z does not move under the head PLC. Nothing was sent.')) }
    if ($steps -eq 0) { return (New-HeadPlcRefusal 'head_plc_bad_op' 'a zero Z move is not sent') }
    if (($null -eq $hostPpm) -or ($null -eq $plcPpm) -or ([double]$hostPpm -le 0) -or ([double]$plcPpm -le 0)) {
        return (New-HeadPlcRefusal 'head_scale_unset' 'Head PLC scale not set (plc.z_pulses_per_mm); no motion is sent. Set it in head-backend.json and restart.')
    }
    if (($null -eq $zSpeed) -or ($null -eq $zAccel)) { return (New-HeadPlcRefusal 'head_plc_window' 'plc.motion has no z_speed or z_accel. Nothing was sent.') }
    $axis = $noz - 1
    $counts = Get-HeadPlcZCounts $fields
    # Step S11e (section 4.1): z_known is COUNT_VALID and not suspect. A suspect nozzle takes only the capped MOVE_REL up, below, and never a MOVE_ABS.
    $known = (($null -ne $counts) -and (Test-HeadPlcCountValid $fields $axis $true))
    $mm = [double]$steps / [double]$hostPpm
    if (-not $known) {
        $cap = 2.0
        if ($null -ne $unknownRaiseMaxMm) { $cap = [double]$unknownRaiseMaxMm }
        if ($steps -gt 0) { return (New-HeadPlcRefusal 'z_unknown_raise_cap' ('Nozzle ' + [string]$noz + ' height is unknown: only up moves are allowed, at most ' + [string]$cap + ' mm each. Nothing was sent.')) }
        if ((-$mm) -gt $cap) { return (New-HeadPlcRefusal 'z_unknown_raise_cap' ('Nozzle ' + [string]$noz + ' height is unknown: only up moves are allowed, at most ' + [string]$cap + ' mm each. Nothing was sent.')) }
        $delta = [long](ConvertTo-HeadPlcCount $mm $plcPpm)
        $win = Test-HeadPlcWindow ([long]$zSpeed) ([long]$zAccel) $delta
        if ($win -cne '') { return (New-HeadPlcRefusal 'head_plc_window' ('nozzle ' + [string]$noz + ': ' + $win + '. Nothing was sent.')) }
        return @{ ok = $true; code = ''; why = ''; body = ''; op = 'MOVE_REL'; axes = @($axis); targets = @($delta); speeds = @([long]$zSpeed); accels = @([long]$zAccel); deltas = @($delta); hostTarget = $null; known = $false }
    }
    $base = Get-HeadPlcPendingZHostTarget $tickets $axis $fields
    if ($null -eq $base) { $base = $curHost }
    $targetHost = [long]$base + $steps
    # Combined review fix (r1 item 52): the vendor path's two host bounds, which the PLC branch skipped. A known height has a top (0) and a depth limit ($maxDownMm, mm, positive down; null where the
    # caller gives none, and then there is no depth check, as before). A target past either is refused with z_travel_limit before anything is recorded or submitted. The PLC's own LIMIT reason
    # (CFG_Z_LIMIT_LO) stays a second, duplicate check and not an independent one: it arrives after the route has answered. This only adds a refusal.
    if ($null -ne $maxDownMm) {
        $maxSteps = [long][Math]::Round([double]$maxDownMm * [double]$hostPpm)
        if ($targetHost -gt $maxSteps) {
            return (New-HeadPlcRefusal 'z_travel_limit' ('Nozzle ' + [string]$noz + ' Z limit: ' + [string][Math]::Round([double]$targetHost / [double]$hostPpm, 2) + ' mm requested, max ' + [string][double]$maxDownMm + ' mm down. Nothing was sent.'))
        }
    }
    if ($targetHost -lt 0) {
        return (New-HeadPlcRefusal 'z_travel_limit' ('Nozzle ' + [string]$noz + ' would go above Z home (top): it is ' + [string][Math]::Round([double]$base / [double]$hostPpm, 2) + ' mm down, move up at most that much. Nothing was sent.'))
    }
    $targetCount = [long](ConvertTo-HeadPlcCount ([double]$targetHost / [double]$hostPpm) $plcPpm)
    $believed = Get-HeadPlcBelievedZCount $tickets $noz $true ([long]$counts[$axis]) $fields
    $delta = [long]$targetCount - [long]$believed
    $win = Test-HeadPlcWindow ([long]$zSpeed) ([long]$zAccel) $delta
    if ($win -cne '') { return (New-HeadPlcRefusal 'head_plc_window' ('nozzle ' + [string]$noz + ': ' + $win + '. Nothing was sent.')) }
    return @{ ok = $true; code = ''; why = ''; body = ''; op = 'MOVE_ABS'; axes = @($axis); targets = @($targetCount); speeds = @([long]$zSpeed); accels = @([long]$zAccel); deltas = @($delta); hostTarget = [long]$targetHost; known = $true }
}

# The R move op (site 6, section 3.3): MOVE_REL on axis 8+(n-1), with pulses = round(steps / 17.778 x plc.r_pulses_per_deg), AwayFromZero.
# The 17.778 is an assumption (see above). Nozzles 5 and 7 are refused (decision 17, option A). Nothing is sent here.
function New-HeadPlcRMoveOp([int]$noz, [long]$steps, $plcRppd, $rSpeed, $rAccel) {
    if (($noz -lt 1) -or ($noz -gt 8)) { return (New-HeadPlcRefusal 'nozzle_not_on_plc' ('nozzle ' + [string]$noz + ' is not on the head PLC. Nothing was sent.')) }
    if (Test-HeadPlcNozzleParked $noz) { return (New-HeadPlcRefusal 'nozzle_r8_parked' ('Nozzle ' + [string]$noz + ' is parked (decision 17, option A): its R does not turn under the head PLC. Nothing was sent.')) }
    if ($steps -eq 0) { return (New-HeadPlcRefusal 'head_plc_bad_op' 'a zero R move is not sent') }
    if (($null -eq $plcRppd) -or ([double]$plcRppd -le 0)) {
        return (New-HeadPlcRefusal 'head_scale_unset' 'Head PLC scale not set (plc.r_pulses_per_deg); no motion is sent. Set it in head-backend.json and restart.')
    }
    if (($null -eq $rSpeed) -or ($null -eq $rAccel)) { return (New-HeadPlcRefusal 'head_plc_window' 'plc.motion has no r_speed or r_accel. Nothing was sent.') }
    $deg = [double]$steps / $script:HeadPlcRStepsPerDeg
    $pulses = [long][Math]::Round($deg * [double]$plcRppd, [MidpointRounding]::AwayFromZero)
    if ($pulses -eq 0) { return (New-HeadPlcRefusal 'head_plc_bad_op' 'the R move is under one pulse. Nothing was sent.') }
    $axis = 8 + $noz - 1
    $win = Test-HeadPlcWindow ([long]$rSpeed) ([long]$rAccel) $pulses
    if ($win -cne '') { return (New-HeadPlcRefusal 'head_plc_window' ('nozzle ' + [string]$noz + ' R: ' + $win + '. Nothing was sent.')) }
    return @{ ok = $true; code = ''; why = ''; body = ''; op = 'MOVE_REL'; axes = @($axis); targets = @($pulses); speeds = @([long]$rSpeed); accels = @([long]$rAccel); deltas = @($pulses); hostTarget = $null; known = $true }
}

# The Z readback plan (section 4.1): for each nozzle 1 to 8, the host height that the ST count gives, when COUNT_VALID is set and no move is
# pending on its axis. Pure: one row per nozzle, with set false where nothing is to be written. A null scale gives set false.
function Get-HeadPlcZSyncPlan($tickets, $fields, $hostPpm, $plcPpm) {
    $rows = @()
    $counts = Get-HeadPlcZCounts $fields
    for ($n = 1; $n -le 8; $n++) {
        $axis = $n - 1
        $row = @{ nozzle = $n; set = $false; steps = [long]0 }
        # Step S11e: a suspect count is not copied into the vendor record (z_known, not the bit alone).
        if (($null -ne $counts) -and (Test-HeadPlcCountValid $fields $axis $true) -and (-not (Test-HeadPlcAxisPending $tickets $axis $fields))) {
            $h = ConvertFrom-HeadPlcCount ([long]$counts[$axis]) $hostPpm $plcPpm
            if ($null -ne $h) { $row.set = $true; $row.steps = [long]$h }
        }
        $rows += $row
    }
    return $rows
}

# The restart plan (section 2.3, step S9b). Pure: it reads the RESTART line's fields and the ticket table and changes nothing. A line with no
# lost= is a PLC reboot seen while running, and takes nothing. consumed: the ACKED tickets whose SEQ is at or below lost (serial compare), each
# with the ACK status name as its result when its SEQ is lost, and unknown otherwise. written_not_consumed: the one WRITING ticket (the link keeps
# one command in flight), when there is exactly one; its result is unknown, since the PLC may have run it. Returns @{ kind; lost; takes; why }
# with takes = @( @{ id; outcome; result } ) in id order.
function Get-HeadPlcRestartPlan($fields, $tickets) {
    $plan = @{ kind = 'none'; lost = [long]-1; takes = @(); why = '' }
    $lost = Get-HeadPlcNumField $fields 'lost'
    if ($lost -lt 0) { $plan.why = 'the RESTART line has no SEQ'; return $plan }
    $plan.lost = $lost
    if ($null -eq $tickets) { $plan.why = 'no ticket table'; return $plan }
    $outcome = [string]$fields['lost_outcome']
    $ack = [string]$fields['ack']
    if ($ack -eq '') { $ack = 'unknown' }
    $ids = @()
    foreach ($key in @($tickets.Keys)) { $ids += [long]$key }
    $ids = @($ids | Sort-Object)
    $takes = @()
    if ($outcome -ceq 'consumed') {
        $plan.kind = 'consumed'
        foreach ($id in $ids) {
            $t = $tickets[[string]$id]
            if ([string]$t.state -cne 'ACKED') { continue }
            $seq = [long]$t.seq
            if ($seq -lt 0) { continue }
            if (-not (Test-HeadPlcSeqReached $seq $lost)) { continue }
            $result = 'unknown'
            if ($seq -eq $lost) { $result = $ack }
            $takes += @{ id = $id; outcome = 'lost: consumed'; result = $result }
        }
    } elseif ($outcome -ceq 'written_not_consumed') {
        $plan.kind = 'written_not_consumed'
        $writing = @()
        foreach ($id in $ids) { if ([string]$tickets[[string]$id].state -ceq 'WRITING') { $writing += $id } }
        if ($writing.Count -eq 1) { $takes += @{ id = $writing[0]; outcome = 'lost: written_not_consumed'; result = 'unknown' } }
        else { $plan.why = ('WRITING tickets: ' + [string]$writing.Count + ' (exactly one is taken)') }
    } else {
        $plan.why = 'lost_outcome is neither consumed nor written_not_consumed'
        return $plan
    }
    $plan.takes = $takes
    return $plan
}

# Applies the restart plan once (step S9b). Each taken ticket moves to LOST with why sidecar_restart and carries its outcome and result. The
# RESTART line is marked handled, so the next tick does not apply it again. Returns one row per ticket taken, for the tick to journal.
function Set-HeadPlcRestartLoss($restart, $tickets) {
    $rows = @()
    if (($null -eq $restart) -or ($null -eq $tickets)) { return $rows }
    if ([bool]$restart.handled) { return $rows }
    $restart.handled = $true
    $plan = Get-HeadPlcRestartPlan $restart.fields $tickets
    foreach ($take in @($plan.takes)) {
        $t = $tickets[[string]$take.id]
        if ($null -eq $t) { continue }
        if (-not (Set-HeadPlcTicketState $t 'LOST' 'sidecar_restart')) { continue }
        $t.outcome = [string]$take.outcome
        $t.result = [string]$take.result
        # Step S9d: this is the ticket's one row, so a RES line that arrives later cannot queue a second row for it (section 8.4).
        $t.journaled = $true
        # Combined review fix (g1 item 35): the row carries op, as every other head.plc_ticket row does (kind, lost and restart are extra keys of this row), and the time it was queued (g1 item 34).
        $rrow = @{ ticket = [long]$take.id; op = [string]$t.op; kind = [string]$t.kind; seq = [long]$t.seq; state = 'LOST'; why = 'sidecar_restart'; outcome = [string]$take.outcome; result = [string]$take.result; lost = [long]$plan.lost; restart = [string]$plan.kind }
        [void](Set-HeadPlcRowStamp $rrow)
        $rows += $rrow
    }
    return $rows
}

# The text Invoke-Arm sets when the backend is not vendor-udp. It refuses before any halt is released, so the feeders and the
# door stay halted (step S11 completes the arm sequence and the Reset route's check).
function Get-HeadArmRefusal {
    # Combined review fix (g1 item 27): the cause that was recorded when the backend became refused (headBackendWhy) is part of the text, so an operator can tell a
    # harmless misconfiguration from machine evidence appearing on a bench PLC. "head PLC not wired" stays for the backends that are not refused (plc-t13 and the like),
    # where nothing was refused and the PLC really is not wired. The text still begins "head_backend_refused: ", which the journal rule reads.
    if ([string]$script:headBackend -ceq 'refused') {
        $w = [string]$script:headBackendWhy
        if ($w -eq '') { $w = 'no reason was recorded' }
        return ('head_backend_refused: head backend is refused: ' + $w)
    }
    return ('head_backend_refused: head backend is ' + [string]$script:headBackend + ': head PLC not wired')
}

# Step S11 (docs/HEAD-BACKEND.md sections 4.2 and 4.7). True when a head-PLC backend is selected: a backend name that is set and is not
# vendor-udp. With no backend set it is false, so every check built on it does nothing, and the vendor path is unchanged.
# WARNING: a host check, not a safety function. The standing residuals of docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel and needs
# a person, and it is the only stop known to reach all three controllers; there is no external device monitoring and no guard interlock; no
# controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; a Z height under the head PLC is a belief, not a measurement.
function Test-HeadPlcBackendActive {
    $b = [string]$script:headBackend
    return (($b -ne '') -and ($b -cne 'vendor-udp'))
}

# The refusal a Z-belief route gets under the head PLC (docs/HEAD-BACKEND.md section 4.7), or $null. It reads nothing and sends nothing.
# /api/head/z-zero-here is refused (pending decision 20: the recommended option, not decided), because the Reset dialog is the one place that
# sets the PLC count. /api/head/z-timing is refused, because it waits for the vendor head board's z reports on UDP 6666, which a head PLC does
# not send. Any other route, and every route under vendor-udp, gets $null.
# WARNING: a host check, not a safety function. The residuals named at Test-HeadPlcBackendActive hold.
function Get-HeadPlcDatumRouteRefusal([string]$route) {
    if (-not (Test-HeadPlcBackendActive)) { return $null }
    if ($route -ceq '/api/head/z-zero-here') {
        return (New-HeadPlcRefusal 'head_plc_z_zero_use_reset' 'With the head PLC, "nozzles are at the top" is declared in the Reset dialog, which sets the PLC count. Nothing was changed.')
    }
    if ($route -ceq '/api/head/z-timing') {
        return (New-HeadPlcRefusal 'head_plc_no_z_timing' "Z timing uses the vendor head board's reports and is not available with the head PLC. Nothing was moved.")
    }
    return $null
}

# The head backend block of /api/status (docs/HEAD-BACKEND.md section 1.6, step S3b): one field, the backend name the resolver gave.
# The header chip shows that name and nothing more, so the block carries no reason, window or colour. It reports the backend and changes
# none. It is a label, not a safety indication: a refused or a PLC backend shown here does not mean that anything is connected, that a
# PLC answers, or that a stop reaches a device. The standing residuals of this file hold. (Plain ASCII on purpose: see the resolve test's
# section (5), which keeps this file ASCII after its BOM so that Windows PowerShell 5.1 reads it as written.)
function Get-HeadBackendStatus {
    return @{ backend = [string]$script:headBackend }
}

# ------------------------------------------------------------ step S13 (docs/HEAD-BACKEND.md section 8.2, rows 7 and 8; docs/SAFETY-RESIDUALS.md, step S13)
# Two functions for what an operator reads: the head_backend field of /api/machine and the link_up head row of /api/status. Neither sends, writes,
# waits or starts anything. They read head-backend.json (plc.host and plc.port) once per path and keep it, and the head link state the tick keeps.
# WARNING: a label, not a safety indication. A row that says Up means the head PLC link carried a fresh status; it does not mean that a stop reaches
# a device, that a nozzle is where it is believed to be, or that anything is enforced. The standing residuals of docs/SAFETY-RESIDUALS.md hold: the
# E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; there is no external device monitoring
# and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; a Z height under the head PLC is a
# belief, not a measurement; residual 8 (a stop accepted by two of three controllers) is open. (Plain ASCII on purpose, as at Get-HeadBackendStatus.)
$script:headPlcInfoCache = $null

# The head PLC's address from head-backend.json, as @{ path; host; port }. host is '' unless plc.host is a literal IPv4 address, and port is 0
# unless plc.port is a whole number from 1 to 65535. A file that cannot be read gives '' and 0, and that is kept too, so a poll does not read it again.
function Get-HeadPlcAddress([string]$hbPath) {
    # Combined review fix (g1 item 3): under plc-sim and plc-bench the address shown is the one the resolver validated and the stop leg and the sidecar use.
    $kept = $script:headPlcEndpoint
    if ($null -ne $kept) { return @{ path = $hbPath; host = [string]$kept.host; port = [int]$kept.port } }
    $c = $script:headPlcInfoCache
    if (($null -ne $c) -and ([string]$c.path -ceq $hbPath)) { return $c }
    $h = ''
    $port = 0
    try {
        $utf8 = New-Object System.Text.UTF8Encoding($false, $true)
        $hb = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($hbPath, $utf8))
        $plc = Get-HeadPropertyValue $hb 'plc'
        $hv = [string](Get-HeadPropertyValue $plc 'host')
        if (Test-HeadIpv4Literal $hv) { $h = $hv }
        $pn = 0
        $ok = [int]::TryParse([string](Get-HeadPropertyValue $plc 'port'), [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$pn)
        if ($ok -and ($pn -ge 1) -and ($pn -le 65535)) { $port = $pn }
    } catch {
        $h = ''
        $port = 0
    }
    $script:headPlcInfoCache = @{ path = $hbPath; host = $h; port = $port }
    return $script:headPlcInfoCache
}

# What /api/machine says about the head under a head-PLC backend (row 7): @{ kind; host; port; nozzles_effective; parked; controller }. kind is the
# backend the resolver gave. host and port are the PLC's address under plc-sim, plc-bench, plc-t13 and plc-machine, and '' and 0 under refused (the
# resolver did not accept that file, so its address is not shown as the head's). nozzles_effective is the configured count capped at eight.
# parked is the nozzles 5 and 7 (decision 17, option A). controller is the text head_controller carries.
function Get-HeadPlcMachineInfo([string]$hbPath, $nozzleCount) {
    $kind = [string]$script:headBackend
    $h = ''
    $port = 0
    if (@('plc-sim', 'plc-bench', 'plc-t13', 'plc-machine') -ccontains $kind) {
        $a = Get-HeadPlcAddress $hbPath
        $h = [string]$a.host
        $port = [int]$a.port
    }
    $ctrl = 'head PLC (no address: head backend ' + $kind + ')'
    if (($h -ne '') -and ($port -gt 0)) { $ctrl = 'head PLC ' + $h + ':' + [string]$port }
    return @{ kind = $kind; host = $h; port = $port; nozzles_effective = (Get-HeadPlcEffectiveNozzleCount $nozzleCount)
        parked = @($script:HeadPlcParkedNozzles); controller = $ctrl }
}

# The link_up head row under a head-PLC backend (row 8): @{ board; ip; port; status }. The status is read from the link the tick keeps, as of its last
# drain (Get-HeadPlcProblem): Up (fresh status), Link down (no fresh status), Contract refused, or Not started when no sidecar is run under this backend
# (plc-t13, plc-machine and refused start none). It never says the vendor's "Unknown (UDP, unacknowledged)", which is the vendor boards' own statement.
function Get-HeadPlcLinkRow([string]$hbPath, [double]$nowMs) {
    $kind = [string]$script:headBackend
    $info = Get-HeadPlcMachineInfo $hbPath 0
    $status = 'Not started (head backend ' + $kind + ')'
    if (($kind -ceq 'plc-sim') -or ($kind -ceq 'plc-bench')) {
        $why = Get-HeadPlcProblem $nowMs
        if ($why -ceq '') { $status = 'Up (fresh status)' }
        elseif ($why -clike 'head_plc_contract*') { $status = 'Contract refused (the PLC program does not match this software)' }
        else { $status = 'Link down (no fresh status)' }
    }
    return @{ board = 'Head PLC (8-Z + 8-R + 8-Valves)'; ip = [string]$info.host; port = [int]$info.port; status = $status }
}

# ------------------------------------------------------------ the head PLC stop leg (step S6, docs/HEAD-BACKEND.md section 6.2)

# The type the stop leg's source defines. webui-server.ps1 hands its name to the second stop door's runspace as stopSync.headPlcStopType,
# and the runspace resolves it with -as [type]: that runspace names no type of its own and compiles nothing.
$script:HeadPlcStopLegType = 'SmtHeadPlc.V1.HeadPlcStopLeg'
$script:headPlcStopType = ''
$script:headPlcStopWhy = 'the head PLC stop leg is not started'
# Combined review fix (g1 items 3 and 23): the endpoint Resolve-HeadBackend validated (@{ ok; host; port; abort_hold_ms; python; mode; why }), or $null when no resolver
# ran or the backend is not plc-sim or plc-bench. Read-HeadPlcStopEndpoint and Read-HeadLinkConfig answer from it, so the sidecar and the stop leg are started with the
# values that were checked at boot and cannot name two different PLCs after head-backend.json is edited. With $null they read and check the file, as before.
$script:headPlcEndpoint = $null

# The head PLC's address for the stop leg, read from head-backend.json (plc.host and plc.port). The resolver has checked that file already,
# but it returns only the backend, the window and the reason, so the leg reads the two values again. Returns @{ ok; host; port; why }.
# Nothing is sent. ok is false, with the reason, for a backend other than plc-sim or plc-bench, for a host that is not a literal IPv4
# address, for a port outside 1 to 65535, and under plc-sim for a host that is not a loopback literal.
function Read-HeadPlcStopEndpoint([string]$hbPath) {
    $bad = @{ ok = $false; host = ''; port = 0; why = '' }
    # Combined review fix (g1 items 3 and 23): the endpoint the resolver validated at boot is used when there is one; the file is read again only when none was kept.
    $kept = $script:headPlcEndpoint
    if ($null -ne $kept) {
        return @{ ok = $true; host = [string]$kept.host; port = [int]$kept.port; why = 'plc.host and plc.port as the resolver validated them at startup' }
    }
    $mode = ''
    $hb = $null
    try {
        $utf8 = New-Object System.Text.UTF8Encoding($false, $true)
        $hb = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($hbPath, $utf8))
        $mode = [string](Get-HeadPropertyValue (Get-HeadPropertyValue $hb 'head') 'backend')
    } catch {
        $bad.why = 'head-backend.json could not be read for the stop leg: ' + $_.Exception.Message
        return $bad
    }
    if (($mode -cne 'plc-sim') -and ($mode -cne 'plc-bench')) {
        $bad.why = 'head.backend is ' + $mode + ', so the stop leg is not started'
        return $bad
    }
    $ep = Get-HeadPlcEndpointFromConfig $hb $mode $false
    if (-not $ep.ok) { $bad.why = [string]$ep.why; return $bad }
    return @{ ok = $true; host = [string]$ep.host; port = [int]$ep.port; why = 'plc.host and plc.port read from head-backend.json' }
}

# Starts the head PLC stop leg for this run (step S6): under plc-sim and plc-bench only. It compiles the leg's source with Add-Type when the
# type is not loaded yet, sets the endpoint from head-backend.json and starts the keeper, which connects to the PLC and reads its status. Any
# failure leaves the head leg NOT SENT, with the reason in $script:headPlcStopWhy, and the server runs on. The keeper sends nothing but its
# link check until a stop is fired. Returns @{ ok; why }. Not a safety function: see the standing residuals at the top of this file.
function Start-HeadPlcStopLeg([string]$hbPath) {
    $script:headPlcStopType = ''
    if (($script:headBackend -cne 'plc-sim') -and ($script:headBackend -cne 'plc-bench')) {
        $script:headPlcStopWhy = 'the head PLC stop leg is not started under ' + [string]$script:headBackend + ' (pending decision 16)'
        return @{ ok = $false; why = $script:headPlcStopWhy }
    }
    $ep = Read-HeadPlcStopEndpoint $hbPath
    if (-not $ep.ok) {
        $script:headPlcStopWhy = 'the head PLC stop leg did not start: ' + [string]$ep.why
        return @{ ok = $false; why = $script:headPlcStopWhy }
    }
    $leg = $script:HeadPlcStopLegType -as [type]
    if ($null -eq $leg) {
        try {
            Add-Type -TypeDefinition $script:HeadPlcStopLegSource -Language CSharp -ErrorAction Stop
        } catch {
            $script:headPlcStopWhy = 'the head PLC stop leg did not compile: ' + $_.Exception.Message
            return @{ ok = $false; why = $script:headPlcStopWhy }
        }
        $leg = $script:HeadPlcStopLegType -as [type]
        if ($null -eq $leg) {
            $script:headPlcStopWhy = 'the head PLC stop leg compiled but its type did not load'
            return @{ ok = $false; why = $script:headPlcStopWhy }
        }
    }
    try {
        $leg::SetEndpoint([string]$ep.host, [int]$ep.port)
        $leg::StartKeeper()
    } catch {
        $script:headPlcStopWhy = 'the head PLC stop leg did not start: ' + $_.Exception.Message
        return @{ ok = $false; why = $script:headPlcStopWhy }
    }
    $script:headPlcStopType = $script:HeadPlcStopLegType
    $script:headPlcStopWhy = 'the head PLC stop leg is started, endpoint ' + [string]$ep.host + ':' + [string]$ep.port
    return @{ ok = $true; why = $script:headPlcStopWhy }
}

# One fire of the stop leg for one stop (step S6). The stop core and the homing stop call it from the main thread. Returns
# @{ outcome; seq; why }, where outcome is SENT, COALESCED or NOT_SENT. The outcome is NOT_SENT, with the reason, when the type is not
# loaded or the fire throws. The server calls this only under plc-sim and plc-bench. Fire sends the nudge first (it is sent only once a
# nudge port is set, which is step S7) and then the STOP_REQ write. Nothing is waited for here: the verdict is read by
# Update-HeadPlcStopVerdict on a later tick.
# [Superseded in place by step S7b: the nudge port is set after READY, by Start-HeadLinkSidecar. After the Fire, this function also sends the
# HL1 STOPPED line, on the main thread, whatever the outcome (Send-HeadLinkStopped). Pending decision 16 still governs the double write and
# the nudge's place, which this step does not change.]
# Combined review fix (r1 item 40): the HL1 socket's handle is made not inheritable, by the stop leg's own helper. Under a backend without the leg loaded, and anywhere
# but Windows, it does nothing and returns $false. It sends nothing and opens nothing.
function Set-HeadSocketNoInherit($sock) {
    if ($null -eq $sock) { return $false }
    $leg = $null
    if ([string]$script:headPlcStopType -ne '') { $leg = ([string]$script:headPlcStopType) -as [type] }
    if ($null -eq $leg) { return $false }
    try { return [bool]$leg::NoInherit($sock) } catch { return $false }
}

function Invoke-HeadPlcStopFire([string]$src) {
    # Combined review fix (g1 item 1): a backend that the evidence latch refused still fires the leg it had open (see $script:headBackendPre).
    $hbStop = [string]$script:headBackend
    if ($hbStop -ceq 'refused') { $hbStop = [string]$script:headBackendPre }
    if (($hbStop -cne 'plc-sim') -and ($hbStop -cne 'plc-bench')) {
        return @{ outcome = 'NOT_SENT'; seq = -1; why = 'the head PLC stop leg is not fired under ' + [string]$script:headBackend }
    }
    $fire = @{ outcome = 'NOT_SENT'; seq = -1; why = [string]$script:headPlcStopWhy }
    $leg = $null
    if ([string]$script:headPlcStopType -ne '') { $leg = ([string]$script:headPlcStopType) -as [type] }
    if ($null -ne $leg) {
        try {
            $out = [string]$leg::Fire($src)
            $seq = [int]$leg::LatestSeq
            $why = ''
            if ($out -ceq 'COALESCED') { $why = 'the STOP_REQ write is queued for the link; the verdict is pending' }
            if ($out -ceq 'SENT') { $why = 'the STOP_REQ write left this PC; the verdict is pending' }
            if ($out -ceq 'NOT_SENT') { $why = 'the STOP_REQ write did not leave this PC' }
            $fire = @{ outcome = $out; seq = $seq; why = $why }
        } catch {
            $fire = @{ outcome = 'NOT_SENT'; seq = -1; why = 'the head PLC stop leg threw: ' + $_.Exception.Message }
        }
    }
    # Step S7b: the HL1 STOPPED line follows the Fire whatever its outcome, so the sidecar's generation moves on every stop the server served
    # under plc, including one whose leg was not loaded (departure 5 of docs/SAFETY-RESIDUALS.md, step S7b). A failure here is not the stop's.
    try { [void](Send-HeadLinkStopped) } catch { }
    return $fire
}

# The head verdict of the latest stop (step S6, docs/HEAD-BACKEND.md section 6.2), read by the tick. When the keeper has published the verdict of
# the fire that the latest stop recorded (its head_seq), the stop's head leg is moved to it, the stop's ACKNOWLEDGED count is recounted, and the
# stop's legs are returned, so that the tick can write one more stop.legs row. Otherwise it returns $null. It sends nothing and waits for nothing.
# A verdict is taken once: head_seq is set to 0 after it is read, so a later tick returns $null. ACKNOWLEDGED means that the PLC latched the stop and
# consumed STOP_REQ. It does not mean that any axis stopped (residual 11 of docs/HEAD-BACKEND.md). Not a safety function.
function Update-HeadPlcStopVerdict {
    $ls = $script:lastStop
    if ($null -eq $ls) { return $null }
    # Combined review fix (g1 item 1): the verdict of a stop that the latch took is read too (see $script:headBackendPre).
    $hbStop = [string]$script:headBackend
    if ($hbStop -ceq 'refused') { $hbStop = [string]$script:headBackendPre }
    if (($hbStop -cne 'plc-sim') -and ($hbStop -cne 'plc-bench')) { return $null }
    $seq = -1
    try { $seq = [int]$ls.head_seq } catch { return $null }
    if ($seq -lt 1) { return $null }
    $leg = $null
    if ([string]$script:headPlcStopType -ne '') { $leg = ([string]$script:headPlcStopType) -as [type] }
    if ($null -eq $leg) { return $null }
    $last = $leg::LastOutcome
    if (($null -eq $last) -or ([int]$last.Seq -ne $seq)) { return $null }
    $legs = $ls.legs
    if ($null -eq $legs) { return $null }
    $verdict = [string]$last.Verdict
    $st = 'SENT NOT CONFIRMED'
    if ($verdict -ceq 'ACKNOWLEDGED') { $st = 'ACKNOWLEDGED' }
    if ($verdict -ceq 'NOT SENT') { $st = 'NOT SENT' }
    $legs.head.st = $st
    $legs.head.why = [string]$last.Detail
    # Combined review fix (r1 item 31): a write that was queued and then did not leave this PC is listed as not sent, as a NOT_SENT fire is at the stop, so that the
    # evidence of the stop does not understate it. The tick writes the follow-up stop.legs row with the legs as they now stand.
    if ($st -ceq 'NOT SENT') { $legs.head.unsent = @('STOP_REQ head PLC') }
    # Step S8b: an ACKNOWLEDGED verdict is answered once, with STOPACK (docs/HEAD-BACKEND.md section 2.3). The verdict is taken once, above.
    if ($st -ceq 'ACKNOWLEDGED') { try { [void](Send-HeadPlcStopAck $seq) } catch { } }
    $acked = 0
    if ([string]$legs.zmc.st -ceq 'ACKNOWLEDGED') { $acked = $acked + 1 }
    if ($st -ceq 'ACKNOWLEDGED') { $acked = $acked + 1 }
    $legs.acknowledged = $acked
    $ls.head_seq = 0
    return $legs
}

# ------------------------------------------------------------ the head PLC sidecar in the server (step S7b, docs/HEAD-BACKEND.md sections 2.2 to 2.6)

# The sidecar is head_link_service.py, started by webui-server.ps1 under plc-sim and plc-bench only (section 2.2, narrowed by step S7b). The
# functions below build its command line, read its READY line, make its HELLO and lease lines, send HL1 lines without blocking, keep the
# supervisor's restart budget and stop the process. Every socket is in webui-server.ps1: this file names no socket class, as
# test_head_backend_isolation.ps1 (3) requires. Nothing here sends to a machine address, writes to a PLC, commands motion or powers anything.
# The sidecar opens no connection to a PLC in step S7b, and every socket this step opens is a loopback socket.
#
# Standing residuals, restated (not softened). This section closes none of them.
# - The E-stop is single-channel and needs a person. Nothing stops this machine automatically except software that may itself have failed.
# - There is no external device monitoring (EDM) and no guard interlock.
# - No controller or drive enforces a travel limit. Y1 and Y2 racking is undetected.
# - The vendor boards acknowledge nothing: "sent" means "left this PC".
# - The effect of 106r on a Z lift is unproven.
# - A stop must reach three controllers over three links. Nothing models a stop accepted by two of the three (residual 8).
# - The sidecar is not a safety function. Its lease, its orphan exit and its supervisor's restart budget are host-side rules that the PLC
#   does not see. A watchdog trip on the PLC is the designed stop when the beat stops, and that is unproven until G6 (residual 11).
# - While the sidecar is down, the nudge and the HL1 STOPPED line have nothing to reach. Nothing in step S7b depends on the sidecar.
#
# Pending decision 16 governs the parent-death STOP_REQ on #2, which is step S8's and is not written here. Decision 17 is not reached here.

$script:HeadLinkReadyMs = 5000             # section 2.2, step 2: READY within 5 s
$script:HeadLinkConnectMs = 2000           # section 2.5: the TCP connect within 2 s
$script:HeadLinkByeMs = 1000               # section 7.3: the sidecar exits within 1 s of BYE, or it is killed
$script:HeadLinkLeaseMs = 250              # section 2.5: the lease cadence
$script:HeadLinkBackoffS = @(1, 2, 5, 10)  # section 2.6: the backoff before a restart, by the restarts already in the window
$script:HeadLinkRestartMax = 5             # section 2.6: at most five restarts ...
$script:HeadLinkRestartWindowMs = 300000   # ... in five minutes

# The quoting rule of scripts/run_ps_tests.ps1 (ConvertTo-ArgText), copied and not shared with the Python: one argument, quoted when it holds a
# space or a quote, with the backslashes before a quote doubled, and the backslashes at its end doubled, so that the closing quote is not escaped.
function ConvertTo-HeadLinkArgText([string]$a) {
    if ($a -ne '' -and $a -notmatch '[\s"]') { return $a }
    $q = $a -replace '(\\*)"', '$1$1\"'
    $q = $q -replace '(\\+)$', '$1$1'
    return '"' + $q + '"'
}

# The argument text the server starts the sidecar with (section 2.2): -I, the absolute quoted script path, the server's pid, the PLC's host
# and port, and the mode. The path is written with a backslash, as the launcher's Stop-Ours matches \head_link_service.py.
function Get-HeadLinkArguments([string]$root, [int]$parentPid, [string]$plcHost, [int]$plcPort, [string]$mode, [int]$abortHoldMs) {
    $scriptPath = $root.TrimEnd('\', '/') + '\head_link_service.py'
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    return ('-I ' + (ConvertTo-HeadLinkArgText $scriptPath) + ' --parent-pid ' + $parentPid.ToString($inv) + ' --host ' + $plcHost +
        ' --port ' + $plcPort.ToString($inv) + ' --mode ' + $mode + ' --abort-hold-ms ' + $abortHoldMs.ToString($inv))
}

# The READY line (section 2.2, step 1), `HL1 READY port=<tcp> nudge=<udp>`, which is the sidecar's only stdout line. The parse is strict: the
# whole line must match, and each port must be 1 to 65535. Returns @{ ok; tcp; nudge; why }.
function Read-HeadLinkReady([string]$line) {
    $bad = @{ ok = $false; tcp = 0; nudge = 0; why = '' }
    $m = [regex]::Match($line, '\AHL1 READY port=([0-9]{1,5}) nudge=([0-9]{1,5})\z')
    if (-not $m.Success) { $bad.why = 'the first line of the sidecar is not an HL1 READY line'; return $bad }
    $tcp = [int]$m.Groups[1].Value
    $udp = [int]$m.Groups[2].Value
    if (($tcp -lt 1) -or ($tcp -gt 65535) -or ($udp -lt 1) -or ($udp -gt 65535)) {
        $bad.why = 'a port in the sidecar''s READY line is outside 1 to 65535'
        return $bad
    }
    return @{ ok = $true; tcp = $tcp; nudge = $udp; why = 'READY' }
}

# A token of 128 random bits, as 32 lower-case hex digits (section 2.2, step 3). It goes to the sidecar's stdin, and never on its command line.
function New-HeadLinkToken {
    $bytes = New-Object byte[] 16
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return (-join ($bytes | ForEach-Object { $_.ToString('x2') }))
}

function Test-HeadLinkToken([string]$token) {
    return [regex]::IsMatch($token, '\A[0-9a-f]{32}\z')
}

# The HELLO line, the first line the server sends on the HL1 connection (section 2.2, step 3).
function Get-HeadLinkHelloLine([string]$token, [int]$serverPid, [int]$mainTid) {
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    return ('HELLO token=' + $token + ' pid=' + $serverPid.ToString($inv) + ' main_tid=' + $mainTid.ToString($inv))
}

# A LEASE line (section 2.3). The server's main thread sends it; resetwin is 0 in step S7b, because no route opens the Reset window before step S11.
# [Step S11c: Step-HeadPlcLink now sends the link's resetWin and armGen, which only the arm sequence sets.]
# Step S10b (section 5.1): fit= is the Z axes of the fitted nozzles (bit a for axis a), and r8ok= the parked nozzles' declaration (decision 17,
# pending). The sidecar reads an absent fit as all eight axes and an absent r8ok as no declaration.
# Regression review fix (rank 5): the link state now starts with armGen -1, "this process has not completed an ARM". The sidecar reads the two generations as digits only (head_link_service.py,
# _digits refuses a sign), and it holds the beat while they differ outside the Reset window (stop_since_arm). A negative armGen is therefore written as stopGen + 1, which never equals the
# stop generation, so a process that has neither armed nor stopped does not keep a PLC that reads ARMED beating. Once an ARM completes armGen is the stop generation it began under, as before.
function Get-HeadLinkLeaseLine([long]$n, [int]$tid, [bool]$resetWin, [long]$stopGen, [long]$armGen, [int]$fit, [bool]$r8ok) {
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    if ($armGen -lt 0) { $armGen = $stopGen + 1 }
    $rw = '0'
    if ($resetWin) { $rw = '1' }
    $r8 = '0'
    if ($r8ok) { $r8 = '1' }
    return ('LEASE n=' + $n.ToString($inv) + ' tid=' + $tid.ToString($inv) + ' resetwin=' + $rw + ' stopgen=' + $stopGen.ToString($inv) +
        ' armgen=' + $armGen.ToString($inv) + ' fit=' + ([int]$fit).ToString($inv) + ' r8ok=' + $r8)
}

# The STOPPED line the server sends after a stop it served (section 2.3). gen is the server's stop count; epoch_seen is the STOP_EPOCH the
# server last read, which is 0 until step S8 reads ST.
function Get-HeadLinkStoppedLine([long]$gen, [long]$epochSeen) {
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    return ('STOPPED gen=' + $gen.ToString($inv) + ' epoch_seen=' + $epochSeen.ToString($inv))
}

# Whether a lease is due (section 2.5): the first one always is, and then one every HeadLinkLeaseMs.
function Test-HeadLinkLeaseDue([double]$lastMs, [double]$nowMs) {
    if ($lastMs -lt 0) { return $true }
    return (($nowMs - $lastMs) -ge $script:HeadLinkLeaseMs)
}

# Whether the lease would leave the thread the server recorded at start (section 7.1): the main thread, and only that one.
function Test-HeadLinkMainThread([int]$recordedTid, [int]$currentTid) {
    return (($recordedTid -gt 0) -and ($recordedTid -eq $currentTid))
}

# Whether a failed send is a WOULDBLOCK (section 2.3). The socket error is read from the exception the call carries, walking the inner exceptions,
# by its SocketErrorCode, which names the error the same way on every platform: WouldBlock is 10035 on Windows, and .NET on Linux reports the
# EAGAIN of a full buffer as the same value (its raw ErrorCode is 11 there, so a raw code is not compared). Duck-typed, so this file names no
# socket class. False when no such error is found.
function Test-HeadLinkWouldBlock($err) {
    $e = $null
    try { $e = $err.Exception } catch { return $false }
    $depth = 0
    while (($null -ne $e) -and ($depth -lt 8)) {
        if ($null -ne $e.PSObject.Properties['SocketErrorCode']) { return ([string]$e.SocketErrorCode -ceq 'WouldBlock') }
        $e = $e.InnerException
        $depth = $depth + 1
    }
    return $false
}

# One HL1 line to the sidecar, through a non-blocking socket (section 2.3). The socket arrives as an object, because this file names no socket
# class. The send is never waited for and never retried. A socket that is not writable now, a WOULDBLOCK (10035) on the send, a short write and
# any other error are each HL1 loss, which the caller answers by restarting the sidecar. Returns 'sent', 'no_link' (there is no socket),
# 'would_block', 'short_write' or 'error'.
function Send-HeadLinkLine($sock, [string]$line) {
    if ($null -eq $sock) { return 'no_link' }
    $bytes = [System.Text.Encoding]::ASCII.GetBytes($line + "`n")
    try {
        if (-not $sock.Poll(0, [System.Net.Sockets.SelectMode]::SelectWrite)) { return 'would_block' }
        $sent = [int]$sock.Send($bytes)
        if ($sent -ne $bytes.Length) { return 'short_write' }
        return 'sent'
    } catch {
        if (Test-HeadLinkWouldBlock $_) { return 'would_block' }
        return 'error'
    }
}

# The STOPPED line for one stop the server served (step S7b). Main thread only: Invoke-HeadPlcStopFire calls it after the leg's Fire returns.
# gen is the server's stop count, kept here. A failed send is HL1 loss, and sets the lost flag that the pass answers. Nothing is waited for.
function Send-HeadLinkStopped {
    $hl = $script:headLink
    if ($null -eq $hl) { return 'no_link' }
    $hl.stopGen = [long]$hl.stopGen + 1
    $r = Send-HeadLinkLine $hl.sock (Get-HeadLinkStoppedLine ([long]$hl.stopGen) 0)
    if (($r -ne 'sent') -and ($r -ne 'no_link')) { $hl.lost = $true }
    return $r
}

# The STOPACK line for one fire that the head PLC acknowledged (docs/HEAD-BACKEND.md section 2.3; step S8b). It carries the STOP_EPOCH of the newest
# fresh ST, because the C# outcome carries no epoch (departure 1 of docs/SAFETY-RESIDUALS.md, step S8b). With no fresh ST, or no epoch, nothing is
# sent, and the sidecar's resolve refuses, which is the safe direction. One non-blocking HL1 line; a failed send is HL1 loss. Sending it stops
# nothing and moves no generation. This line is not the sidecar's parent-death STOP_REQ, which is pending decision 16 and is not decided here.
# An ACKNOWLEDGED verdict does not show that an axis stopped (residual 11 of docs/HEAD-BACKEND.md). Not a safety function.
function Send-HeadPlcStopAck([int]$fire) {
    $hl = $script:headLink
    if (($null -eq $hl) -or ($null -eq $hl.sock)) { return 'no_link' }
    if (($null -eq $hl.st) -or (Test-HeadPlcStStale $hl ([double](Get-MonoMs)))) { return 'no_fresh_status' }
    $epoch = Get-HeadPlcNumField $hl.st.fields 'epoch'
    if ($epoch -lt 0) { return 'no_epoch' }
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $r = Send-HeadLinkLine $hl.sock ('STOPACK fire=' + $fire.ToString($inv) + ' epoch=' + $epoch.ToString($inv))
    if (($r -ne 'sent') -and ($r -ne 'no_link')) { $hl.lost = $true }
    return $r
}

# The backoff before a restart (section 2.6): 1, 2, 5 and 10 s, by the 0-based index of the restart within the window. An index past the list
# keeps its last value.
function Get-HeadLinkBackoffS([int]$index) {
    $list = @($script:HeadLinkBackoffS)
    $i = $index
    if ($i -lt 0) { $i = 0 }
    if ($i -ge $list.Count) { $i = $list.Count - 1 }
    return [int]$list[$i]
}

# The supervisor (section 2.6). status is 'none' (never started), 'starting' (a restart is being made), 'up', 'waiting' (a restart is due at
# nextMs) or 'stopped' (the restart budget is spent, and only the operator's Reconnect starts the sidecar again). restartMs holds the times
# of the restarts the supervisor made.
function New-HeadLinkSupervisor {
    return @{ status = 'none'; restartMs = @(); nextMs = -1.0; why = '' }
}

# The restarts whose time lies within the window that ends at nowMs. A restart exactly HeadLinkRestartWindowMs old has left the window.
function Get-HeadLinkRestartsInWindow($restartMs, [double]$nowMs) {
    $n = 0
    foreach ($t in @($restartMs)) {
        $age = $nowMs - [double]$t
        if (($age -ge 0) -and ($age -lt $script:HeadLinkRestartWindowMs)) { $n = $n + 1 }
    }
    return $n
}

# The sidecar was lost: it exited, its HL1 send failed, or it did not start. The next restart is scheduled with the backoff for the restarts
# already in the window, or, when the window already holds HeadLinkRestartMax restarts, the supervisor stops until the operator presses
# Reconnect. Returns 'scheduled' or 'stopped'.
function Register-HeadLinkLoss($sup, [double]$nowMs, [string]$why) {
    $sup.nextMs = -1.0
    $sup.why = $why
    $inWindow = Get-HeadLinkRestartsInWindow $sup.restartMs $nowMs
    if ($inWindow -ge $script:HeadLinkRestartMax) {
        $sup.status = 'stopped'
        $sup.why = $why + ': five restarts in five minutes, so the head PLC sidecar is stopped until the operator presses Reconnect'
        return 'stopped'
    }
    $sup.nextMs = $nowMs + (1000.0 * (Get-HeadLinkBackoffS $inWindow))
    $sup.status = 'waiting'
    return 'scheduled'
}

# 'restart' when a restart is waiting and its time has come, otherwise 'none'.
function Get-HeadLinkDueAction($sup, [double]$nowMs) {
    if (($sup.status -ceq 'waiting') -and ($sup.nextMs -ge 0) -and ($nowMs -ge $sup.nextMs)) { return 'restart' }
    return 'none'
}

# A restart the supervisor is about to make. Its time counts against the window, and the times that have left the window are dropped.
function Register-HeadLinkRestart($sup, [double]$nowMs) {
    $kept = @()
    foreach ($t in @($sup.restartMs)) {
        $age = $nowMs - [double]$t
        if (($age -ge 0) -and ($age -lt $script:HeadLinkRestartWindowMs)) { $kept += [double]$t }
    }
    $kept += $nowMs
    $sup.restartMs = @($kept)
    $sup.nextMs = -1.0
    $sup.status = 'starting'
}

# The operator's Reconnect (section 2.6). Step S7b reads it as a new budget: the history is cleared, so the press starts the sidecar at once.
function Reset-HeadLinkSupervisor($sup) {
    $sup.restartMs = @()
    $sup.nextMs = -1.0
    $sup.status = 'none'
    $sup.why = ''
}

# The refusal of POST /api/head-plc/reconnect (section 8.1, step S7b): refused while a run is active, which Test-RunActive counts as paused as
# well, and while the machine is armed. Pure. Returns @{ text; code }, or $null when the Reconnect may proceed.
function Get-HeadPlcReconnectRefusal([bool]$runActive, [bool]$armed) {
    if ($runActive -or $armed) {
        return @{ text = 'Reconnect refused: a run is active (or paused) or the machine is armed. Stop or finish the run and disarm first.'; code = 'head_plc_reconnect_busy' }
    }
    return $null
}

# The interpreter path must be absolute (section 2.2). Whether the file exists is checked when the sidecar is started.
# Regression review fix (rank 21): [System.IO.Path]::IsPathRooted throws ArgumentException on .NET Framework (Windows PowerShell 5.1) for a quote, a less-than or greater-than sign, a
# pipe or a control character, and does not throw under pwsh 7, so the resolver (which calls this unguarded) threw under 5.1 and the server reported 'resolver threw' where it should
# refuse. Those characters cannot be in a Windows path, so they are refused here, by the text, the same on both; and the call itself is guarded, so no other exception can escape either.
# Either way the answer is $false (the plc path is refused, fail closed). Pure.
function Test-HeadLinkPython([string]$python) {
    if ([string]::IsNullOrEmpty($python)) { return $false }
    foreach ($ch in $python.ToCharArray()) {
        $c = [int]$ch
        if (($c -lt 32) -or ($c -eq 34) -or ($c -eq 60) -or ($c -eq 62) -or ($c -eq 124)) { return $false }
    }
    try { return [bool][System.IO.Path]::IsPathRooted($python) } catch { return $false }
}

# The settings of the start, from head-backend.json: the PLC's address and port (checked by Read-HeadPlcStopEndpoint), the mode (the backend
# the server resolved, which must be plc-sim or plc-bench) and link.python. Nothing is sent. Returns @{ ok; python; host; port; mode; why }.
function Read-HeadLinkConfig([string]$hbPath) {
    $bad = @{ ok = $false; python = ''; host = ''; port = 0; mode = ''; abort_hold_ms = 0; why = '' }
    if (($script:headBackend -cne 'plc-sim') -and ($script:headBackend -cne 'plc-bench')) {
        $bad.why = 'the head backend is ' + [string]$script:headBackend + ', so no sidecar is started'
        return $bad
    }
    # Combined review fix (g1 items 3 and 23): the values the resolver validated at boot are used when there are any, so a sidecar start, a supervisor restart and an
    # operator Reconnect cannot name a different PLC than the stop leg. Without them (no resolver ran) the file is read and checked by the same function.
    $kept = $script:headPlcEndpoint
    if ($null -ne $kept) {
        return @{ ok = $true; python = [string]$kept.python; host = [string]$kept.host; port = [int]$kept.port; mode = [string]$script:headBackend; abort_hold_ms = [int]$kept.abort_hold_ms; why = 'link.python, the PLC endpoint and plc.abort_hold_ms as the resolver validated them at startup' }
    }
    $hb = $null
    try {
        $utf8 = New-Object System.Text.UTF8Encoding($false, $true)
        $hb = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($hbPath, $utf8))
    } catch {
        $bad.why = 'head-backend.json could not be read for the sidecar: ' + $_.Exception.Message
        return $bad
    }
    $ep = Get-HeadPlcEndpointFromConfig $hb ([string]$script:headBackend)
    if (-not $ep.ok) { $bad.why = [string]$ep.why; return $bad }
    return @{ ok = $true; python = [string]$ep.python; host = [string]$ep.host; port = [int]$ep.port; mode = [string]$script:headBackend; abort_hold_ms = [int]$ep.abort_hold_ms; why = 'link.python, the PLC endpoint and plc.abort_hold_ms are read' }
}

# Ends a process that is still running, and disposes it. Never throws.
function Stop-HeadLinkProcessNow($proc) {
    if ($null -eq $proc) { return }
    try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }
    try { [void]$proc.WaitForExit(2000) } catch { }
    try { $proc.Dispose() } catch { }
}

# Starts the sidecar process (section 2.2), on the main thread. It runs the interpreter with -I and the command line of Get-HeadLinkArguments.
# Its standard input is redirected: the token goes there after READY, and the stream stays open, because EOF on it means the parent is gone.
# Its standard output is redirected, and only the READY line is read from it. Its standard error is left to the server. READY is waited for
# at most HeadLinkReadyMs. A missing or wrong READY line, or a process that exits before it, ends the process and is a failed start. Returns
# @{ ok; proc; token; tcp; nudge; why }. The token is made here and returned, so that the HELLO carries the same one.
function Start-HeadLinkProcess([string]$root, $cfg) {
    $bad = @{ ok = $false; proc = $null; token = ''; tcp = 0; nudge = 0; why = '' }
    if (-not $cfg.ok) { $bad.why = [string]$cfg.why; return $bad }
    if (-not (Test-Path -LiteralPath ([string]$cfg.python) -PathType Leaf)) {
        $bad.why = 'link.python is not a file: ' + [string]$cfg.python
        return $bad
    }
    $token = New-HeadLinkToken
    $cmdArgs = Get-HeadLinkArguments $root $PID ([string]$cfg.host) ([int]$cfg.port) ([string]$cfg.mode) ([int]$cfg.abort_hold_ms)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = [string]$cfg.python
    $psi.Arguments = $cmdArgs
    $psi.WorkingDirectory = $root
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $false
    $psi.CreateNoWindow = $true
    $p = $null
    try { $p = [System.Diagnostics.Process]::Start($psi) } catch { $bad.why = 'the sidecar did not start: ' + $_.Exception.Message; return $bad }
    if ($null -eq $p) { $bad.why = 'the sidecar did not start'; return $bad }
    $pending = $p.StandardOutput.ReadLineAsync()
    $got = $false
    try { $got = $pending.Wait($script:HeadLinkReadyMs) } catch { $got = $false }
    $line = ''
    if ($got) { $line = [string]$pending.Result }
    $rd = Read-HeadLinkReady $line
    if ((-not $got) -or (-not $rd.ok)) {
        Stop-HeadLinkProcessNow $p
        if (-not $got) { $bad.why = 'the sidecar gave no READY line within 5 s' } else { $bad.why = [string]$rd.why }
        return $bad
    }
    try {
        # Combined review fix (r1 item 41): the token goes out as raw ASCII bytes on the base stream. StandardInput.Write goes through the console's input encoding,
        # and a UTF-8 code page (65001) puts a byte order mark in front of the first write, which the sidecar then reads as a token that is not 32 hex digits.
        $tokenBytes = [System.Text.Encoding]::ASCII.GetBytes($token + "`n")
        $inStream = $p.StandardInput.BaseStream
        $inStream.Write($tokenBytes, 0, $tokenBytes.Length)
        $inStream.Flush()
    } catch {
        Stop-HeadLinkProcessNow $p
        $bad.why = 'the token could not be written to the sidecar: ' + $_.Exception.Message
        return $bad
    }
    return @{ ok = $true; proc = $p; token = $token; tcp = [int]$rd.tcp; nudge = [int]$rd.nudge; why = 'READY' }
}

# Whether the sidecar process is still running. A process that cannot be asked is not running.
function Test-HeadLinkProcessAlive($proc) {
    if ($null -eq $proc) { return $false }
    try { return (-not $proc.HasExited) } catch { return $false }
}

# The stop of the sidecar's process (section 7.3): it waits at most waitMs for the exit, which follows the BYE the caller sent, and kills it
# when it has not gone. Returns 'none' (there is no process), 'exited' or 'killed'.
function Stop-HeadLinkProcess($proc, [int]$waitMs) {
    if ($null -eq $proc) { return 'none' }
    $exited = $false
    try { $exited = [bool]$proc.WaitForExit($waitMs) } catch { $exited = $false }
    if ($exited) {
        try { $proc.Dispose() } catch { }
        return 'exited'
    }
    Stop-HeadLinkProcessNow $proc
    return 'killed'
}

# The BYE-and-kill stop of the sidecar (section 7.3, step S7b): BYE on the HL1 socket when there is one, the wait and the kill of
# Stop-HeadLinkProcess, then the socket is closed. It is called at shutdown, with HeadLinkByeMs, and by the operator's Reconnect. Returns the
# outcome of the process stop, and never throws. It stops nothing else: the stop leg on #3 belongs to the server, and it is not touched here.
function Stop-HeadLinkSidecar([int]$waitMs) {
    $hl = $script:headLink
    if ($null -eq $hl) { return 'none' }
    if ($null -ne $hl.sock) { [void](Send-HeadLinkLine $hl.sock 'BYE') }
    $how = 'none'
    try { $how = [string](Stop-HeadLinkProcess $hl.proc $waitMs) } catch { $how = 'error' }
    $hl.proc = $null
    if ($null -ne $hl.sock) { try { $hl.sock.Close() } catch { } }
    $hl.sock = $null
    $hl.lost = $false
    $hl.lastLeaseMs = -1.0
    # Combined review fix (r1 item 1): with no sidecar the link is not up and the newest ST is nobody's reading, so every belief reader reads unknown. Before this
    # the torn-down link kept linkUp true and its last ST, and the cause check read a fresh link for as long as that ST was young.
    $hl.linkUp = $false
    $hl.st = $null
    # Combined review fix (r1 item 10): the tickets of the session that has just ended can no longer be answered, so they end LOST (sidecar_gone) and stop holding the gates.
    try { [void](Close-HeadPlcSessionTickets $hl) } catch { }
    # Combined review fix (r1 item 28): the same for the token. The answers the link never read are dropped, and the server's token state (which lives in webui-server.ps1, so it is reached through the function guard)
    # is reset: a TOK out when the sidecar ended would otherwise keep tokId above 0 for good, and a held G would be kept for a sidecar that no longer exists. No frame is sent: the sidecar that held G is gone.
    $hl.tokenAnswers = @{}
    if ($null -ne ${function:Reset-GantryTokenState}) { try { Reset-GantryTokenState } catch { } }
    return $how
}

# The state of the link, held by webui-server.ps1 on the main thread: the process, the HL1 socket (an object made there), the ports and the
# token, the main thread's id that the lease must come from, the lease clock, the lost flag that a failed HL1 send sets, the server's stop
# count that the STOPPED line carries, and the supervisor.
function New-HeadLinkState {
    return @{ proc = $null; sock = $null; token = ''; tcp = 0; nudge = 0; mainTid = 0; leaseN = 0; lastLeaseMs = -1.0; lost = $false; stopGen = 0; sup = (New-HeadLinkSupervisor)
        nextId = 0; tickets = @{}; tokenAnswers = @{}; inbuf = ''; st = $null; linkUp = $false; linkWhy = ''; contractBad = $false
        unresolved = $null; restart = $null; malformed = 0; unhandled = 0; stepBusy = $false; wasArmed = $false; epochBase = [long]0; bootBase = [long]0
        lastDrainMs = -1.0; journal = (New-Object System.Collections.ArrayList)
        resetWin = $false; armGen = [long]-1; unresolvedRefused = $false
        epochSeen = [long]-1; epochAtMs = -1.0 }
}

$script:headLink = New-HeadLinkState

# ------------------------------------------------------------ the head PLC link client (step S8, docs/HEAD-BACKEND.md sections 2.3 to 2.5, 2.8)
#
# Main thread only, under plc-sim and plc-bench only. Nothing here sends to a PLC or a board. The only bytes this section writes go to the
# sidecar's loopback HL1 socket: the LEASE line and the REQ line. The sidecar sends no PLC traffic in this step (docs/SAFETY-RESIDUALS.md,
# step S8), so until it does, the link is down and nothing arms.
#
# WARNING: not a safety function. The lease is a host-side rule the PLC does not see. The causes below are the server's reading of what
# the sidecar reports, and they end a stop only when the machine is armed. The standing residuals hold: the E-stop is single-channel and
# needs a person, and it is the only stop known to reach all three controllers; there is no external device monitoring; there is no guard
# interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing;
# the effect of 106r on a Z lift is unproven; a stop must reach three controllers over three links (residual 8 of docs/HEAD-BACKEND.md).

# The words a head-PLC stop cause reads as in a wait's text and in the safe-state reason (section 2.4). '' for any other cause.
function Get-HeadPlcCauseWords([string]$cause) {
    if ($cause -ceq 'head_plc_link_lost') { return 'link was lost' }
    if ($cause -ceq 'head_plc_watchdog') { return 'watchdog tripped' }
    if ($cause -ceq 'head_plc_fault') { return 'reported a fault' }
    return ''
}

# The text a wait gives when a head-PLC cause ended it (section 2.4): "Stopped: the head PLC <words> during <what>.". It reads the cause that
# Test-StopRequested recorded, and returns '' when the stop served was not a head-PLC cause, so that the caller keeps its vendor text.
function Get-HeadPlcStoppedText([string]$what) {
    $w = Get-HeadPlcCauseWords ([string]$script:stopServedCause)
    if ($w -ceq '') { return '' }
    return ('Stopped: the head PLC ' + $w + ' during ' + $what + '.')
}

# The reason the safe state records for a head-PLC cause (section 2.8). Its words are the same as the wait text's.
function Get-HeadPlcSafeStateText([string]$cause) {
    $w = Get-HeadPlcCauseWords $cause
    if ($w -ceq '') { return 'Stopped: the head PLC reported a problem while the machine was armed.' }
    return ('Stopped: the head PLC ' + $w + ' while the machine was armed.')
}

# The ticket states, in order (section 2.4). Rank 0 is no state. The ended states are not ranked: they end a ticket from any state.
function Get-HeadPlcTicketRank([string]$state) {
    if ($state -ceq 'SUBMITTED') { return 1 }
    if ($state -ceq 'QUEUED') { return 2 }
    if ($state -ceq 'WRITING') { return 3 }
    if ($state -ceq 'ACKED') { return 4 }
    if ($state -ceq 'DONE') { return 5 }
    return 0
}

# Whether a ticket state is one that ends it (section 2.4): REFUSED, DROPPED, EXPIRED or LOST.
function Test-HeadPlcTicketEnded([string]$state) {
    return (@('REFUSED', 'DROPPED', 'EXPIRED', 'LOST') -contains $state)
}

# One HL1 line as its verb and fields (section 2.3), by the sidecar's rules: the verb is [A-Z][A-Z0-9_]{0,31}, each key is [a-z_]{1,32}, each
# value is [A-Za-z0-9_.:+-]{1,256}, and a line is at most 1024 characters. Returns @{ ok; verb; fields }. A line that does not meet them is not
# ok, and the caller counts it as malformed. Pure: it reads and sends nothing.
function Read-HeadPlcLine([string]$line) {
    $bad = @{ ok = $false; verb = ''; fields = @{} }
    if ($null -eq $line) { return $bad }
    if ($line.Length -gt 1024) { return $bad }
    $parts = @($line.Trim() -split ' ' | Where-Object { $_ -ne '' })
    if ($parts.Count -lt 1) { return $bad }
    $verb = [string]$parts[0]
    if (-not [regex]::IsMatch($verb, '^[A-Z][A-Z0-9_]{0,31}$')) { return $bad }
    $fields = @{}
    for ($i = 1; $i -lt $parts.Count; $i++) {
        $p = [string]$parts[$i]
        $eq = $p.IndexOf('=')
        if ($eq -lt 1) { return $bad }
        $k = $p.Substring(0, $eq)
        $v = $p.Substring($eq + 1)
        if (-not [regex]::IsMatch($k, '^[a-z_]{1,32}$')) { return $bad }
        if (-not [regex]::IsMatch($v, '^[A-Za-z0-9_.:+\-]{1,256}$')) { return $bad }
        $fields[$k] = $v
    }
    return @{ ok = $true; verb = $verb; fields = $fields }
}

# A field as a non-negative whole number, or -1 when it is missing or is not digits (at most 18 of them).
function Get-HeadPlcNumField($fields, [string]$key) {
    $v = [string]$fields[$key]
    if (-not [regex]::IsMatch($v, '^[0-9]{1,18}$')) { return [long]-1 }
    return [long]$v
}

# A new ticket (section 2.4). The state is the one the server last received, and why is the reason it gave when it ended. op is the
# op the ticket was submitted with (step S9c names it in the ticket's row; '' when the caller gives none). journaled is set once the
# ticket's head.plc_ticket row is queued (section 8.4, step S9c).
# Combined review fix (r1 items 10 and 23): born is the server's monotonic clock (Get-MonoMs, ms) when the ticket was made, or -1 where no clock is loaded. The wait_z bound and the
# pruning of old tickets read it; a ticket without one is never judged old.
$script:HeadPlcZWaitMaxMs = 120000.0        # a Z ticket still SUBMITTED, QUEUED, WRITING or ACKED this long after it was made ends wait_z as lost; chosen, not measured
$script:HeadPlcTicketPruneAbove = 600       # the table is pruned only above this many tickets
$script:HeadPlcTicketKeepNewest = 200       # the newest this many ids are never pruned
$script:HeadPlcTicketKeepMs = 60000.0       # a terminal ticket younger than this is never pruned
function New-HeadPlcTicket([long]$id, [string]$state, [string]$why, [string]$op = '') {
    $born = -1.0
    if ($null -ne ${function:Get-MonoMs}) { try { $born = [double](Get-MonoMs) } catch { $born = -1.0 } }
    return @{ id = $id; state = $state; why = $why; seq = [long]-1; op = $op; journaled = $false; born = $born }
}

# Moves a ticket to the state the sidecar reported (section 2.4). It never moves backward, and an ended ticket stays ended, so a ticket never
# reports a later state than it received. ACKED is taken only with a sequence number (the caller passes it). Returns $true when the state
# changed.
function Set-HeadPlcTicketState($ticket, [string]$state, [string]$why) {
    if ($null -eq $ticket) { return $false }
    $cur = [string]$ticket.state
    if (Test-HeadPlcTicketEnded $cur) { return $false }
    if (Test-HeadPlcTicketEnded $state) {
        $ticket.state = $state
        $ticket.why = $why
        # Regression review fix (rank 7): the time this server learned that the ticket was LOST, on the clock of New-HeadPlcTicket's born. A LOST valve-ON is believed ON until a
        # status sampled after this time exists (Get-HeadPlcBelievedValveOn). Left unstamped where no clock is loaded, and an unstamped loss holds (fail closed).
        if ($state -ceq 'LOST') {
            $lostAt = -1.0
            if ($null -ne ${function:Get-MonoMs}) { try { $lostAt = [double](Get-MonoMs) } catch { $lostAt = -1.0 } }
            $ticket.lostAt = $lostAt
        }
        return $true
    }
    $newRank = Get-HeadPlcTicketRank $state
    if ($newRank -eq 0) { return $false }
    if ($newRank -le (Get-HeadPlcTicketRank $cur)) { return $false }
    $ticket.state = $state
    return $true
}

# ---- Step S9c (docs/HEAD-BACKEND.md section 8.4; docs/SAFETY-RESIDUALS.md, step S9c): the ordinary head.plc_ticket rows ----
# A ticket that the DONE sweep moves to DONE, or that the sidecar ends REFUSED or EXPIRED, is queued once, on its link, as one row.
# Step S9d adds the row of a RES st=DONE, the row of a RES st=LOST, and one labelled row for a REFUSED or EXPIRED that follows a DONE
# (section 8.4 of docs/HEAD-BACKEND.md). That labelled row is the one exception to one row per ticket.
# Nothing here writes to the journal or sends
# anything: the tick writes the queue (Apply-HeadPlcTicketRows, webui-server.ps1), so a row queued by a drain inside a wait is written
# at the next tick. WARNING: not a safety function. A row is the host's reading of what the sidecar reported and of the ST it read. The
# standing residuals of docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel and needs a person; there is no external device
# monitoring and no guard interlock; racking (Y1 against Y2) is undetected; residual 8 of docs/HEAD-BACKEND.md is open.

# The row for one ticket that reached DONE, REFUSED, EXPIRED or LOST (section 8.4). Returns $null for any other state. The outcome is
# '<state>: <detail>', in the pattern of the LOST rows (section 2.3). seq is -1 when the ticket has none. Pure.
# Step S9d: for DONE, $why names the source of the DONE. '' is the DONE sweep, which checked the rule of section 2.4; 'sidecar' is a RES st=DONE
# line, which the host did not check. For REFUSED and EXPIRED, $afterDone labels the row of a ticket that was DONE: 'refused_after_done' or
# 'expired_after_done' (the one exception to one row per ticket). For LOST the caller puts the row's outcome on ticket.outcome, as
# 'lost: <the sidecar's outcome>', as Set-HeadPlcRestartLoss does for the restart's rows; a ticket with none reads 'lost: unknown'.
function New-HeadPlcTicketRow([long]$id, $ticket, [string]$state, [string]$why, [bool]$afterDone = $false) {
    $seq = [long]$ticket.seq
    $op = [string]$ticket.op
    if ($state -ceq 'DONE') {
        $detail = 'DONE_SEQ reached the SEQ, the axis DONE bit is set and ABORTED is clear'
        if ($why -ceq 'sidecar') { $detail = 'the sidecar reported DONE, and the host did not check the DONE rule of section 2.4 for it' }
        # Step S11b: 'acked' is a session command (ARM, CLEAR_FAULT, SET_COUNT) that the sidecar reported ACKED. 'verb' is the terminal answer of
        # RESOLVE, ACKRESTART or SUSPECT, and its row names the words the answer carried. Neither row says what the machine did.
        if ($why -ceq 'acked') { $detail = 'the sidecar reported ACKED (the PLC consumed the SEQ and accepted the command), and the host did not read its effect from ST for this row' }
        if ($why -ceq 'verb') {
            $words = @()
            $vd = $ticket.detail
            if ($null -ne $vd) {
                foreach ($vk in @('outcome', 'ack', 'err', 'boot', 'suspect')) {
                    $vv = [string]$vd[$vk]
                    if ($vv -cne '') { $words += ($vk + '=' + $vv) }
                }
            }
            $detail = 'the sidecar answered the verb'
            if ($words.Count -gt 0) { $detail = $detail + ' (' + ($words -join ' ') + ')' }
            $detail = $detail + ', and the host did not check what the PLC did'
        }
        return @{ ticket = $id; op = $op; seq = $seq; state = 'DONE'; why = ''; outcome = ('done: ' + $detail); result = '' }
    }
    if ($state -ceq 'REFUSED') {
        $reason = $why
        if ($reason -ceq '') { $reason = 'no reason given' }
        $label = 'refused'
        if ($afterDone) { $label = 'refused_after_done' }
        return @{ ticket = $id; op = $op; seq = $seq; state = 'REFUSED'; why = $reason; outcome = ($label + ': ' + $reason); result = '' }
    }
    if ($state -ceq 'EXPIRED') {
        $label = 'expired'
        if ($afterDone) { $label = 'expired_after_done' }
        return @{ ticket = $id; op = $op; seq = $seq; state = 'EXPIRED'; why = ''; outcome = ($label + ': queued past the sidecar bound, reported by the sidecar as never sent'); result = '' }
    }
    if ($state -ceq 'LOST') {
        $reason = $why
        if ($reason -ceq '') { $reason = 'no reason given' }
        $text = [string]$ticket.outcome
        if ($text -ceq '') { $text = 'lost: unknown' }
        return @{ ticket = $id; op = $op; seq = $seq; state = 'LOST'; why = $reason; outcome = $text; result = '' }
    }
    return $null
}

# Queues the row of a ticket that has just reached DONE, REFUSED, EXPIRED or LOST, on the link's journal list. Returns $true when a row was
# queued. A ticket is queued at most once (its journaled mark), except that $afterDone = $true queues the labelled row of a REFUSED or
# EXPIRED that follows a DONE (step S9d); the caller passes it only for that move. $hl is the link; $null queues nothing. Nothing is written
# to the journal here.
function Add-HeadPlcTicketRow($hl, [long]$id, $ticket, [string]$state, [string]$why, [bool]$afterDone = $false) {
    if (($null -eq $hl) -or ($null -eq $ticket)) { return $false }
    if ((-not $afterDone) -and [bool]$ticket.journaled) { return $false }
    $row = New-HeadPlcTicketRow $id $ticket $state $why $afterDone
    if ($null -eq $row) { return $false }
    [void](Set-HeadPlcRowStamp $row)
    if ($null -eq $hl.journal) { $hl.journal = New-Object System.Collections.ArrayList }
    [void]$hl.journal.Add($row)
    $ticket.journaled = $true
    return $true
}

# Combined review fix (g1 item 34): the time a head.plc_ticket row was queued, in its data (queued_at, UTC, and queued_mono_ms, the server's monotonic clock; -1 where none is loaded).
# The tick writes the row later, and the journal stamps the row at that write, so a consumer that wants the event's own time reads these. Returns the row.
function Set-HeadPlcRowStamp($row) {
    if ($null -eq $row) { return $row }
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $mono = -1.0
    if ($null -ne ${function:Get-MonoMs}) { try { $mono = [double](Get-MonoMs) } catch { $mono = -1.0 } }
    $row.queued_at = [DateTime]::UtcNow.ToString('yyyy-MM-dd\THH:mm:ss.fff\Z', $inv)
    $row.queued_mono_ms = [Math]::Round($mono, 1)
    return $row
}

# Combined review fix (r1 item 10): closes out the tickets of a sidecar session that has ended. A ticket leaves SUBMITTED, QUEUED, WRITING or ACKED only on a terminal RES, the DONE sweep or a
# RESTART plan, and a sidecar that is gone sends none of them, so the old tickets held the gantry token ("a Z move is pending"), the nozzle work gate and every wait_z for good. Each
# open ticket now ends LOST why=sidecar_gone with the outcome unknown, queues its head.plc_ticket row, and (a move) marks its Z axes suspect, as a lost command does. It cannot tell a
# command that was never written from one that was, which is why it ends LOST and not DROPPED. A ticket that is already ended is left as it is. Called when the sidecar is stopped and
# before a new one is started. Sends nothing. WARNING: not a safety function; it is the host's reading, and a ticket that ends LOST says only that nobody can say what the PLC did. The
# standing residuals of docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel and needs a person; there is no external device monitoring and no guard interlock; racking is undetected.
# Returns the number of tickets closed.
function Close-HeadPlcSessionTickets($hl) {
    $closed = 0
    if (($null -eq $hl) -or ($null -eq $hl.tickets)) { return 0 }
    foreach ($key in @($hl.tickets.Keys)) {
        $t = $hl.tickets[$key]
        if ($null -eq $t) { continue }
        if (@('SUBMITTED', 'QUEUED', 'WRITING', 'ACKED') -cnotcontains [string]$t.state) { continue }
        if (-not (Set-HeadPlcTicketState $t 'LOST' 'sidecar_gone')) { continue }
        $t.outcome = 'lost: unknown'
        $t.result = 'unknown'
        $closed = $closed + 1
        [void](Add-HeadPlcTicketRow $hl ([long]$key) $t 'LOST' 'sidecar_gone')
        if ([string]$t.kind -ceq 'move') {
            try {
                $zax = @()
                foreach ($a in @($t.axes)) { if ((([int]$a) -ge 0) -and (([int]$a) -le 7)) { $zax += [int]$a } }
                if ($zax.Count -gt 0) { [void](Add-HeadPlcSuspect $zax 'lost_command' ('ticket ' + [string]$key + ', the sidecar was gone')) }
                $t.suspectNoted = $true
            } catch { }
        }
    }
    return $closed
}

# Combined review fix (r1 item 23): removes the old ended tickets from the table. Nothing removed one, every op added about eight a part, and about nineteen whole-table scans run per tick
# (the DONE sweep, the valve belief of each nozzle, the pending-Z tests), so the tick grew with the tickets ever made. The table is pruned only above HeadPlcTicketPruneAbove entries.
# A ticket is removed only when it has ended (DONE, REFUSED, EXPIRED, LOST or DROPPED; its row, if it has one, is queued on the link by then), is older than HeadPlcTicketKeepMs, and
# is not among the newest HeadPlcTicketKeepNewest ids. Never removed: a ticket with no born time; the newest move ticket per axis in a state that Get-HeadPlcAbortSpan reads (so
# the span it gives is the same); a LOST move ticket whose suspect mark is not noted yet; and every id in $keepIds (the Z tickets that wait_z names). An id that is not in the table
# resolves as it does for an unknown one: REFUSED (Get-HeadPlcTicketState) and, for a wait_z, lost. Sends nothing. $nowMs is the server's monotonic clock. Returns the number removed.
# Regression review fixes (ranks 4, 6 and 7): (rank 4) a valve ticket ends ACKED and never DONE (the sidecar writes 'DONE is never written here' for a VALVE_SET), so none was ever removed.
# An ACKED valve ticket now goes as the others do (older than HeadPlcTicketKeepMs, outside the newest HeadPlcTicketKeepNewest ids) once every valve bit its mask names has a newer ACKED
# valve ticket, because Get-HeadPlcBelievedValveOn reads only the newest ACKED ticket of a nozzle. (rank 6) The newest SET_COUNT ticket per axis is never removed (Get-HeadPlcAbortSpan
# ignores the moves older than it). (rank 7) A LOST valve-ON ticket is kept while Get-HeadPlcBelievedValveOn still reads it: no newer ACKED ticket on its bits, and no status sampled
# after the loss yet.
function Remove-HeadPlcOldTickets($hl, [double]$nowMs, $keepIds = $null) {
    if (($null -eq $hl) -or ($null -eq $hl.tickets)) { return 0 }
    $tickets = $hl.tickets
    if ([int]$tickets.Count -le [int]$script:HeadPlcTicketPruneAbove) { return 0 }
    $maxId = [long]0
    $newestOnAxis = @{}
    $newestSetCount = @{}
    $newestAckedValve = @{}
    foreach ($key in @($tickets.Keys)) {
        $id = [long]$key
        if ($id -gt $maxId) { $maxId = $id }
        $t = $tickets[$key]
        $kind = [string]$t.kind
        $st = [string]$t.state
        if (($kind -ceq 'valve') -and ($st -ceq 'ACKED')) {
            for ($b = 0; $b -lt 31; $b++) {
                if ((([long]$t.mask) -band ([long]1 -shl $b)) -eq 0) { continue }
                $bk = [string]$b
                if ((-not $newestAckedValve.ContainsKey($bk)) -or ([long]$newestAckedValve[$bk] -lt $id)) { $newestAckedValve[$bk] = $id }
            }
            continue
        }
        if (($kind -ceq 'cmd') -and ([string]$t.op -ceq 'SET_COUNT')) {
            if (@('WRITING', 'ACKED', 'DONE', 'LOST') -ccontains $st) {
                foreach ($a in @($t.axes)) {
                    $ak = [string][int]$a
                    if ((-not $newestSetCount.ContainsKey($ak)) -or ([long]$newestSetCount[$ak] -lt $id)) { $newestSetCount[$ak] = $id }
                }
            }
            continue
        }
        if ($kind -cne 'move') { continue }
        if (($st -cne 'ACKED') -and ($st -cne 'DONE') -and ($st -cne 'WRITING') -and ($st -cne 'LOST')) { continue }
        foreach ($a in @($t.axes)) {
            $ak = [string][int]$a
            if ((-not $newestOnAxis.ContainsKey($ak)) -or ([long]$newestOnAxis[$ak] -lt $id)) { $newestOnAxis[$ak] = $id }
        }
    }
    $protect = @{}
    foreach ($v in @($newestOnAxis.Values)) { $protect[[string][long]$v] = $true }
    foreach ($v in @($newestSetCount.Values)) { $protect[[string][long]$v] = $true }
    $statusAt = -1.0
    if ($null -ne $hl.st) { $statusAt = [double]$hl.st.recvMs - [double]$hl.st.ageMs }
    if ($null -ne $keepIds) { foreach ($k in @($keepIds)) { $protect[[string][long]$k] = $true } }
    $removed = 0
    foreach ($key in @($tickets.Keys)) {
        $id = [long]$key
        if ($protect.ContainsKey([string]$id)) { continue }
        if ($id -gt ($maxId - [long]$script:HeadPlcTicketKeepNewest)) { continue }
        $t = $tickets[$key]
        $isValve = ([string]$t.kind -ceq 'valve')
        if ($isValve -and ([string]$t.state -ceq 'ACKED')) {
            # Rank 4: an ACKED valve ticket is read only while it is the newest ACKED one on a bit of its mask.
            if (-not (Test-HeadPlcValveSuperseded $newestAckedValve $id ([long]$t.mask))) { continue }
        } elseif (@('DONE', 'REFUSED', 'EXPIRED', 'LOST', 'DROPPED') -cnotcontains [string]$t.state) {
            continue
        }
        if (([string]$t.kind -ceq 'move') -and ([string]$t.state -ceq 'LOST') -and (-not [bool]$t.suspectNoted)) { continue }
        if ($isValve -and ([string]$t.state -ceq 'LOST') -and (([long]$t.value) -ne 0)) {
            # Rank 7: a LOST valve-ON that the belief still reads stays.
            if ((-not (Test-HeadPlcValveSuperseded $newestAckedValve $id (([long]$t.value) -bor ([long]$t.mask)))) -and (Test-HeadPlcLostValveHolds $t $statusAt)) { continue }
        }
        $bornRaw = $t.born
        if ($null -eq $bornRaw) { continue }
        $born = [double]$bornRaw
        if (($born -lt 0) -or ($nowMs -lt 0)) { continue }
        if (($nowMs - $born) -lt [double]$script:HeadPlcTicketKeepMs) { continue }
        $tickets.Remove($key)
        $removed = $removed + 1
    }
    return $removed
}

# Regression review fix (rank 4): whether every valve bit in $mask has an ACKED valve ticket newer than $id ($newestAckedValve maps a bit number, as a string, to the newest ACKED valve
# ticket id that names it). Get-HeadPlcBelievedValveOn reads only the newest ACKED ticket of a nozzle and a LOST ticket only when it is newer than that one, so a superseded valve ticket
# is never read again. A mask with no bit names no nozzle and counts as superseded. Pure.
function Test-HeadPlcValveSuperseded($newestAckedValve, [long]$id, [long]$mask) {
    for ($b = 0; $b -lt 31; $b++) {
        if (($mask -band ([long]1 -shl $b)) -eq 0) { continue }
        $bk = [string]$b
        if (-not $newestAckedValve.ContainsKey($bk)) { return $false }
        if ([long]$newestAckedValve[$bk] -le $id) { return $false }
    }
    return $true
}

# The state of a ticket of the head PLC link, by id. A ticket that is not in the table answers REFUSED with no_ticket, so that a wait does not
# hold for a ticket that will never move.
function Get-HeadPlcTicketState([long]$id) {
    $hl = $script:headLink
    if ($null -eq $hl) { return 'REFUSED' }
    $t = $hl.tickets[[string]$id]
    if ($null -eq $t) { return 'REFUSED' }
    return [string]$t.state
}

# Whether a route's wait for a ticket may end (section 2.4): the ticket has reached the state asked for, or it has ended.
function Test-HeadPlcTicketReached([long]$id, [string]$untilState) {
    $cur = Get-HeadPlcTicketState $id
    if (Test-HeadPlcTicketEnded $cur) { return $true }
    return ((Get-HeadPlcTicketRank $cur) -ge (Get-HeadPlcTicketRank $untilState))
}

# The non-blocking submit (section 2.4). Writes one REQ line on the HL1 socket and returns at once, with the ticket in state SUBMITTED. The body
# is the command's fields after the id; it may hold only the HL1 value set and spaces, and it may not be longer than 400 characters. Any send that
# is not 'sent' (a WOULDBLOCK, a short write, another error) is HL1 loss: the ticket is REFUSED with that result as its reason, and the link is
# marked lost, so the pass restarts the sidecar. With no socket nothing is sent and the ticket is REFUSED with no_link. Submit-HeadPlcOp is its caller (step S9). Step S9c: a write that the
# socket refuses is also queued for its REFUSED row (section 8.4);
# a refusal before the write (no_link, bad_body) is not queued.
function Submit-HeadPlcLine([string]$body, [string]$op = '') {
    $hl = $script:headLink
    if ($null -eq $hl) { return @{ ok = $false; ticket = [long]0; state = 'REFUSED'; why = 'no_link' } }
    $hl.nextId = [long]$hl.nextId + 1
    $id = [long]$hl.nextId
    if (-not [regex]::IsMatch($body, '^[A-Za-z0-9_.:+= \-]{1,400}$')) {
        $hl.tickets[[string]$id] = (New-HeadPlcTicket $id 'REFUSED' 'bad_body')
        return @{ ok = $false; ticket = $id; state = 'REFUSED'; why = 'bad_body' }
    }
    if ($null -eq $hl.sock) {
        $hl.tickets[[string]$id] = (New-HeadPlcTicket $id 'REFUSED' 'no_link')
        return @{ ok = $false; ticket = $id; state = 'REFUSED'; why = 'no_link' }
    }
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $r = Send-HeadLinkLine $hl.sock ('REQ id=' + $id.ToString($inv) + ' ' + $body)
    if ($r -ceq 'sent') {
        $hl.tickets[[string]$id] = (New-HeadPlcTicket $id 'SUBMITTED' '' $op)
        return @{ ok = $true; ticket = $id; state = 'SUBMITTED'; why = '' }
    }
    $tkW = (New-HeadPlcTicket $id 'REFUSED' $r $op)
    $hl.tickets[[string]$id] = $tkW
    [void](Add-HeadPlcTicketRow $hl $id $tkW 'REFUSED' $r)
    $hl.lost = $true
    return @{ ok = $false; ticket = $id; state = 'REFUSED'; why = $r }
}

# ---- Step S11b (docs/HEAD-BACKEND.md sections 2.3 and 4.2; docs/SAFETY-RESIDUALS.md, step S11b): the verbs of the arm sequence ----
# RESOLVE, ACKRESTART and SUSPECT, as pure line builders and one non-blocking sender. Invoke-HeadPlcArm (steps S11c and S11e) calls Submit-HeadPlcVerb
# for RESOLVE and ACKRESTART, and the Reset route runs that same arm sequence (Get-HeadArmRefusal) before Invoke-HeadInitPlc (step S11d). The sidecar answers each verb with
# SUBMITTED and then exactly one terminal RES, whose words (outcome, ack, err, boot, suspect) Set-HeadPlcLinkLine keeps on the ticket as detail.
# WARNING: not a safety function. A verb line is a request to the sidecar, and its answer is what the sidecar says it did. The standing residuals
# of docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers;
# there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2)
# is undetected; residual 8 (a stop accepted by two of three controllers) is open. A RESOLVE of a command the PLC consumed does not say what that
# command did. Decision 22 (the written-not-consumed SEQ) is pending: the sidecar's answer is the conservative option A.
# The builders return $null for an argument the sidecar would refuse (an id below 1, a number out of range), so no builder turns a bad value
# into a looser line. Windows PowerShell 5.1 and pwsh 7 both run this.

# RESOLVE id=N [seq=S] (section 2.3). seq is the SEQ the caller means to clear, 0 to 65535, or -1 for none. The sidecar refuses a seq that is not the one
# it holds (seq_mismatch), so naming it is the safe form when the caller knows it.
function Get-HeadPlcResolveLine([long]$id, [long]$seq = -1) {
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    if ($id -lt 1) { return $null }
    if (($seq -lt -1) -or ($seq -gt 65535)) { return $null }
    $line = 'RESOLVE id=' + $id.ToString($inv)
    if ($seq -ge 0) { $line = $line + ' seq=' + $seq.ToString($inv) }
    return $line
}

# ACKRESTART id=N boot=B by=operator (section 2.3). B is the BOOT_COUNT the operator was shown, 0 to 65535. by=operator is literal: the sidecar
# refuses a line that does not say it, and the ARM button never sends this verb.
function Get-HeadPlcAckRestartLine([long]$id, [long]$boot) {
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    if ($id -lt 1) { return $null }
    if (($boot -lt 0) -or ($boot -gt 65535)) { return $null }
    return ('ACKRESTART id=' + $id.ToString($inv) + ' boot=' + $boot.ToString($inv) + ' by=operator')
}

# SUSPECT axes=a:b:... [id=N] (section 4.5). mask is the Z axes the server does not believe in, bit a for axis a, 0 to 255; 0 is axes=none, which
# clears the server's mask. id is -1 for a line the sidecar does not answer, or 1 and above for one it answers with RES id=N st=DONE suspect=<mask>.
function Get-HeadPlcSuspectLine([long]$mask, [long]$id = -1) {
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    if (($mask -lt 0) -or ($mask -gt 255)) { return $null }
    if (($id -ne -1) -and ($id -lt 1)) { return $null }
    $list = @()
    for ($a = 0; $a -le 7; $a++) {
        if ((($mask -shr $a) -band 1) -eq 1) { $list += [string]$a }
    }
    $axes = 'none'
    if ($list.Count -gt 0) { $axes = ($list -join ':') }
    $line = 'SUSPECT axes=' + $axes
    if ($id -ge 1) { $line = $line + ' id=' + $id.ToString($inv) }
    return $line
}

# The line of one verb for a ticket id: @{ verb = 'RESOLVE'; seq = <-1 or 0..65535> } | @{ verb = 'ACKRESTART'; boot } | @{ verb = 'SUSPECT'; mask }.
# $null for any other verb or a bad argument.
function Get-HeadPlcVerbLine($verb, [long]$id) {
    if ($null -eq $verb) { return $null }
    $name = [string]$verb.verb
    if ($name -ceq 'RESOLVE') {
        $seq = [long]-1
        if ($null -ne $verb.seq) {
            if (-not [regex]::IsMatch([string]$verb.seq, '^-?[0-9]{1,6}$')) { return $null }
            $seq = [long][string]$verb.seq
        }
        return (Get-HeadPlcResolveLine $id $seq)
    }
    if ($name -ceq 'ACKRESTART') {
        if (-not [regex]::IsMatch([string]$verb.boot, '^[0-9]{1,6}$')) { return $null }
        return (Get-HeadPlcAckRestartLine $id ([long][string]$verb.boot))
    }
    if ($name -ceq 'SUSPECT') {
        if (-not [regex]::IsMatch([string]$verb.mask, '^[0-9]{1,6}$')) { return $null }
        return (Get-HeadPlcSuspectLine ([long][string]$verb.mask) $id)
    }
    return $null
}

# Sends one verb on the HL1 socket and returns at once, with the ticket in state SUBMITTED and of kind verb (non-blocking, as Submit-HeadPlcLine).
# Under plc-sim and plc-bench only: under any other backend nothing is written. A refusal before the write (the backend, no link, a bad argument)
# writes nothing and takes no id, except no socket, which records a REFUSED ticket as Submit-HeadPlcLine does. A send that is not 'sent' is HL1 loss: the
# ticket is REFUSED with that result, the link is marked lost, and its REFUSED row is queued. Returns @{ ok; code; why; ticket; state }.
function Submit-HeadPlcVerb($verb = $null) {
    $b = [string]$script:headBackend
    if (($b -cne 'plc-sim') -and ($b -cne 'plc-bench')) {
        return @{ ok = $false; code = 'head_backend_refused'; why = ('head PLC is not wired under ' + $b + ' (plc-sim and plc-bench only)'); ticket = [long]0; state = '' }
    }
    $hl = $script:headLink
    if ($null -eq $hl) { return @{ ok = $false; code = 'head_plc_link_down'; why = 'no_link'; ticket = [long]0; state = 'REFUSED' } }
    if ($null -eq (Get-HeadPlcVerbLine $verb ([long]1))) {
        return @{ ok = $false; code = 'head_plc_bad_op'; why = 'the verb or one of its arguments is not one the sidecar takes'; ticket = [long]0; state = 'REFUSED' }
    }
    $name = [string]$verb.verb
    $hl.nextId = [long]$hl.nextId + 1
    $id = [long]$hl.nextId
    $line = Get-HeadPlcVerbLine $verb $id
    if ($null -eq $hl.sock) {
        $hl.tickets[[string]$id] = (New-HeadPlcTicket $id 'REFUSED' 'no_link' $name)
        $hl.tickets[[string]$id].kind = 'verb'
        return @{ ok = $false; code = 'head_plc_link_down'; why = 'no_link'; ticket = $id; state = 'REFUSED' }
    }
    $r = Send-HeadLinkLine $hl.sock $line
    if ($r -ceq 'sent') {
        $tk = (New-HeadPlcTicket $id 'SUBMITTED' '' $name)
        $tk.kind = 'verb'
        $hl.tickets[[string]$id] = $tk
        return @{ ok = $true; code = 'submitted'; why = ''; ticket = $id; state = 'SUBMITTED' }
    }
    $tkW = (New-HeadPlcTicket $id 'REFUSED' $r $name)
    $tkW.kind = 'verb'
    $hl.tickets[[string]$id] = $tkW
    [void](Add-HeadPlcTicketRow $hl $id $tkW 'REFUSED' $r)
    $hl.lost = $true
    return @{ ok = $false; code = 'head_plc_refused'; why = [string]$r; ticket = $id; state = 'REFUSED' }
}

# Reads what the sidecar has sent, without waiting (section 2.4). While the socket has bytes waiting, one Receive, and never a read when none
# are waiting. The bytes join the link's buffer, and each whole line comes back in order, empty lines skipped. A read that gives no bytes is the
# sidecar's close, and any other error is HL1 loss: both set the lost flag. The socket is an object, so this file names no socket class.
function Read-HeadLinkLines($hl) {
    $sock = $hl.sock
    if ($null -eq $sock) { return @() }
    try {
        $reads = 0
        while (([int]$sock.Available -gt 0) -and ($reads -lt 64)) {
            $reads = $reads + 1
            $buf = New-Object byte[] 4096
            $n = [int]$sock.Receive($buf)
            if ($n -le 0) { $hl.lost = $true; break }
            $hl.inbuf = [string]$hl.inbuf + [System.Text.Encoding]::ASCII.GetString($buf, 0, $n)
        }
        # Nothing waiting and the socket readable: the sidecar has closed it (a read would give zero bytes), which is HL1 loss.
        if (([int]$sock.Available -le 0) -and [bool]$sock.Poll(0, [System.Net.Sockets.SelectMode]::SelectRead)) { $hl.lost = $true }
    } catch {
        $hl.lost = $true
    }
    $text = [string]$hl.inbuf
    $cut = $text.LastIndexOf([string][char]10)
    if ($cut -lt 0) {
        if ($text.Length -gt 4096) { $hl.inbuf = ''; $hl.malformed = [long]$hl.malformed + 1 }
        return @()
    }
    $whole = $text.Substring(0, $cut)
    $hl.inbuf = $text.Substring($cut + 1)
    $out = @()
    foreach ($piece in @($whole.Split([char]10))) {
        if (([string]$piece).Trim() -ne '') { $out += [string]$piece }
    }
    return $out
}

# Takes one line from the sidecar into the link's state (section 2.3). Nothing is sent. Returns the verb it handled, or 'malformed' or
# 'unhandled'. An ST line is kept as the newest, with its age and the time it arrived, when its age, state, epoch, boot and fault are all
# present; a line that lacks one is malformed, so the old ST keeps ageing and goes stale. LINK sets the link. RES moves its ticket (ACKED needs its
# seq). GRANT and DENY are kept for step S10, UNRESOLVED and RESTART for steps S8 and S11.
function Set-HeadPlcLinkLine($hl, [string]$line, [double]$nowMs) {
    $p = Read-HeadPlcLine $line
    if (-not $p.ok) { $hl.malformed = [long]$hl.malformed + 1; return 'malformed' }
    $f = $p.fields
    $verb = [string]$p.verb
    if ($verb -ceq 'ST') {
        $age = Get-HeadPlcNumField $f 'age_ms'
        $epoch = Get-HeadPlcNumField $f 'epoch'
        $boot = Get-HeadPlcNumField $f 'boot'
        $fault = Get-HeadPlcNumField $f 'fault'
        $state = [string]$f['state']
        if (($age -lt 0) -or ($epoch -lt 0) -or ($boot -lt 0) -or ($fault -lt 0) -or ($state -eq '')) {
            $hl.malformed = [long]$hl.malformed + 1
            return 'malformed'
        }
        # Re-review of fix chain 2 (item 1, new-gates-01; docs/SAFETY-RESIDUALS.md, 2026-11-06, "re-review of fix chain 2: fixes, headplc"): the BOOT_COUNT of the status before this one, read
        # before it is replaced. When this status carries another BOOT_COUNT the PLC has booted in between, and an ACKED ticket of the earlier boot is marked (Set-HeadPlcBootEnded).
        # The first status of a link has none before it and marks nothing.
        $prevBoot = [long]-1
        if (($null -ne $hl.st) -and ($null -ne $hl.st.fields)) { $prevBoot = Get-HeadPlcNumField $hl.st.fields 'boot' }
        $hl.st = @{ fields = $f; ageMs = [double]$age; recvMs = $nowMs }
        if (($prevBoot -ge 0) -and ($prevBoot -ne [long]$boot)) { [void](Set-HeadPlcBootEnded $hl.tickets ([long]$boot)) }
        # Step S11d (section 3.4): the time this server first saw the STOP_EPOCH change, for the assisted raise's abort hold. The first status only sets the
        # baseline, as the sidecar's observe_stop_epoch does, so a hold is counted only from an advance this server saw. The hold is judged on this clock,
        # which reads later than the sidecar's, so it can only be longer. A record of a host reading, not a measurement of a lift.
        if ([long]$hl.epochSeen -lt 0) {
            $hl.epochSeen = [long]$epoch
        } elseif ([long]$hl.epochSeen -ne [long]$epoch) {
            $hl.epochSeen = [long]$epoch
            $hl.epochAtMs = $nowMs
        }
        return 'ST'
    }
    if ($verb -ceq 'LINK') {
        $st = [string]$f['st']
        if ($st -ceq 'up') { $hl.linkUp = $true; $hl.linkWhy = ''; return 'LINK' }
        if ($st -ceq 'down') { $hl.linkUp = $false; $hl.linkWhy = [string]$f['why']; return 'LINK' }
        if ($st -ceq 'contract_mismatch') { $hl.linkUp = $false; $hl.contractBad = $true; $hl.linkWhy = 'contract_mismatch'; return 'LINK' }
        $hl.malformed = [long]$hl.malformed + 1
        return 'malformed'
    }
    if ($verb -ceq 'RES') {
        $id = Get-HeadPlcNumField $f 'id'
        $st = [string]$f['st']
        if ($id -lt 0) { $hl.malformed = [long]$hl.malformed + 1; return 'malformed' }
        $t = $hl.tickets[[string]$id]
        if ($null -eq $t) { $hl.unhandled = [long]$hl.unhandled + 1; return 'unhandled' }
        if ($st -ceq 'ACKED') {
            $seq = Get-HeadPlcNumField $f 'seq'
            if ($seq -lt 0) { $hl.malformed = [long]$hl.malformed + 1; return 'malformed' }
            if (Set-HeadPlcTicketState $t 'ACKED' '') {
                $t.seq = $seq
                # Re-review of fix chain 2 (item 1, new-gates-01): the BOOT_COUNT of the newest status this link holds when the PLC's acceptance is read, -1 when it holds none. A later status
                # with another BOOT_COUNT ends the ticket's hold (Set-HeadPlcBootEnded, Test-HeadPlcTicketInFlight). A ticket with -1 is never ended by a boot (fail closed).
                $t.ackBoot = [long]-1
                if (($null -ne $hl.st) -and ($null -ne $hl.st.fields)) { $t.ackBoot = Get-HeadPlcNumField $hl.st.fields 'boot' }
            }
            # Step S11b (docs/SAFETY-RESIDUALS.md, step S11b): a session command (kind cmd: ARM, CLEAR_FAULT, SET_COUNT) has no DONE rule of
            # section 2.4. The sidecar's ACKED is the whole of what it says (the PLC consumed the SEQ and accepted it), so the ticket moves to DONE
            # here and queues its one row. The ticket does not say that the machine armed, that the latch cleared or that a count became valid:
            # the caller reads that from ST. WARNING: not a safety function. The standing residuals of docs/SAFETY-RESIDUALS.md hold.
            if (([string]$t.kind -ceq 'cmd') -and ([string]$t.state -ceq 'ACKED')) {
                if (Set-HeadPlcTicketState $t 'DONE' '') { [void](Add-HeadPlcTicketRow $hl $id $t 'DONE' 'acked') }
            }
            return 'RES'
        }
        # ~~A RES st=DONE moves the ticket to DONE here and queues no row: the sidecar sends it only for a CFG job, which the host never~~
        # ~~submits. A move's DONE row is written by the sweep (Update-HeadPlcDone), see the S9c block.~~ [Edit: step S9d queues the row here, as below.]
        # Step S9d (section 8.4): a RES st=DONE moves the ticket to DONE and queues its DONE row once, on the state change. The sidecar sends DONE
        # only for a CFG job (head_link_service.py, _run_cfg_jobs), which the host does not submit yet. The row's outcome says that the host did
        # not check the DONE rule of section 2.4. The DONE row of a move from the sweep (Update-HeadPlcDone) is unchanged, see the S9c block.
        if ($st -ceq 'DONE') {
            # Step S11b: the terminal answer of a verb (RESOLVE, ACKRESTART, SUSPECT with an id) is a RES st=DONE that carries words. They are kept on
            # the ticket as detail, so the caller reads outcome, ack, err, boot and suspect from it, and the row names them. A word the line lacks
            # is ''. A DONE of any other ticket is read as before.
            $isVerb = ([string]$t.kind -ceq 'verb')
            $doneWhy = 'sidecar'
            if ($isVerb) { $doneWhy = 'verb' }
            if (Set-HeadPlcTicketState $t 'DONE' '') {
                if ($isVerb) {
                    $t.detail = @{ outcome = [string]$f['outcome']; ack = [string]$f['ack']; err = [string]$f['err']; boot = [string]$f['boot']; suspect = [string]$f['suspect'] }
                }
                [void](Add-HeadPlcTicketRow $hl $id $t 'DONE' $doneWhy)
            }
            return 'RES'
        }
        if ((Get-HeadPlcTicketRank $st) -gt 0) { [void](Set-HeadPlcTicketState $t $st ''); return 'RES' }
        if (Test-HeadPlcTicketEnded $st) {
            # Step S9c: a REFUSED or EXPIRED end is queued for its head.plc_ticket row (section 8.4). Step S9d: a LOST end is queued too, with the
            # sidecar's why and outcome, and a REFUSED or EXPIRED that moves a ticket from DONE is queued once more, labelled (the one exception to
            # one row per ticket). A LOST or DROPPED that follows a DONE moves the state and queues no row; that stays open (docs/SAFETY-RESIDUALS.md,
            # step S9d). DROPPED is not written. WARNING: not a safety function. The standing residuals of docs/SAFETY-RESIDUALS.md hold.
            $wasDone = ([string]$t.state -ceq 'DONE')
            # Step S11c (section 4.2, step 5): the sidecar refused a command as unresolved. If no UNRESOLVED line follows, the Reset route cannot
            # match its stale_ack against a SEQ and refuses as if it did not match (fail closed).
            if (($st -ceq 'REFUSED') -and ([string]$f['why'] -ceq 'unresolved')) { $hl.unresolvedRefused = $true }
            if (Set-HeadPlcTicketState $t $st ([string]$f['why'])) {
                if ($st -ceq 'LOST') {
                    $lostOutcome = [string]$f['outcome']
                    if ($lostOutcome -ceq '') { $lostOutcome = 'unknown' }
                    $t.outcome = 'lost: ' + $lostOutcome
                }
                if (($st -ceq 'REFUSED') -or ($st -ceq 'EXPIRED') -or ($st -ceq 'LOST')) {
                    $afterDone = $wasDone -and (($st -ceq 'REFUSED') -or ($st -ceq 'EXPIRED'))
                    [void](Add-HeadPlcTicketRow $hl $id $t $st ([string]$t.why) $afterDone)
                }
            }
            return 'RES'
        }
        $hl.malformed = [long]$hl.malformed + 1
        return 'malformed'
    }
    if ($verb -ceq 'SUBMITTED') {
        $id = Get-HeadPlcNumField $f 'id'
        if ($id -lt 0) { $hl.malformed = [long]$hl.malformed + 1; return 'malformed' }
        if ($null -eq $hl.tickets[[string]$id]) { $hl.unhandled = [long]$hl.unhandled + 1; return 'unhandled' }
        return 'SUBMITTED'
    }
    if (($verb -ceq 'GRANT') -or ($verb -ceq 'DENY')) {
        $id = Get-HeadPlcNumField $f 'id'
        if ($id -lt 0) { $hl.malformed = [long]$hl.malformed + 1; return 'malformed' }
        $hl.tokenAnswers[[string]$id] = @{ verb = $verb; fields = $f }
        return $verb
    }
    if ($verb -ceq 'UNRESOLVED') {
        $hl.unresolved = @{ fields = $f; atMs = $nowMs }
        # Step S11c (section 4.2, step 5): a line, of any content, is the sidecar's own word again, so the flag below is cleared.
        $hl.unresolvedRefused = $false
        return 'UNRESOLVED'
    }
    if ($verb -ceq 'RESTART') {
        # Step S9b: a RESTART line with lost= is the first-link classification and is kept until the tick applies it. A later line with no lost=
        # (a PLC reboot seen while running) does not replace one that is still waiting, so the classification is not lost in the same pass.
        $waiting = (($null -ne $hl.restart) -and (-not [bool]$hl.restart.handled))
        if ((-not $waiting) -or $f.ContainsKey('lost')) { $hl.restart = @{ fields = $f; atMs = $nowMs; handled = $false } }
        return 'RESTART'
    }
    $hl.unhandled = [long]$hl.unhandled + 1
    return 'unhandled'
}

# Whether the newest ST line is stale (section 2.5): its age when it was written, plus the time since it arrived, is over 300 ms. Judged after a
# drain. A link that has never read an ST is stale.
function Test-HeadPlcStStale($hl, [double]$nowMs) {
    if ($null -eq $hl.st) { return $true }
    $age = [double]$hl.st.ageMs + ($nowMs - [double]$hl.st.recvMs)
    return ($age -gt 300.0)
}

# The head-PLC causes that the drain finds (section 2.8). They end a stop only while the machine is armed, and the baseline of the epoch and the
# boot is taken on the first armed pass. Returns the cause, or ''. Nothing is sent and nothing is entered: the caller enters the safe state.
#   head_plc_link_lost: LINK st=down or contract_mismatch, or a stale ST;
#   head_plc_watchdog:  the PLC reads STOP_LATCHED or WDOG_TRIPPED, STOP_CAUSE is WATCHDOG, or STOP_EPOCH moved while armed;
#   head_plc_fault:     FAULT is not zero, or BOOT_COUNT changed while armed.
# While the machine is not armed the baseline is dropped, so the next arm starts a new one.
function Get-HeadPlcStepCause([bool]$armed, $hl, [double]$nowMs) {
    if (-not $armed) {
        $hl.wasArmed = $false
        return ''
    }
    if ($null -eq $hl.st) { return 'head_plc_link_lost' }
    $f = $hl.st.fields
    $epoch = Get-HeadPlcNumField $f 'epoch'
    $boot = Get-HeadPlcNumField $f 'boot'
    if (-not $hl.wasArmed) {
        $hl.wasArmed = $true
        $hl.epochBase = $epoch
        $hl.bootBase = $boot
    }
    if ((-not [bool]$hl.linkUp) -or (Test-HeadPlcStStale $hl $nowMs)) { return 'head_plc_link_lost' }
    $state = [string]$f['state']
    $cause = [string]$f['cause']
    if (($state -ceq 'STOP_LATCHED') -or ($state -ceq 'WDOG_TRIPPED') -or ($cause -ceq 'WATCHDOG')) { return 'head_plc_watchdog' }
    $fault = Get-HeadPlcNumField $f 'fault'
    if ($fault -ne 0) { return 'head_plc_fault' }
    if ($boot -ne [long]$hl.bootBase) { return 'head_plc_fault' }
    if ($epoch -ne [long]$hl.epochBase) { return 'head_plc_watchdog' }
    return ''
}

# The head PLC's problem as the text a refusal gives (section 1.2): Get-HeadBoardProblem returns it under plc. '' when the link is up, its newest
# ST is fresh and the contract is not refused. It judges the state as of the last drain, which the tick makes on every pass (departure 2 of
# docs/SAFETY-RESIDUALS.md, step S8). Sends nothing and drains nothing.
function Get-HeadPlcProblem([double]$nowMs) {
    $hl = $script:headLink
    if ($null -eq $hl) { return 'head_plc_link_down: no head PLC link is started' }
    if ([bool]$hl.contractBad) { return 'head_plc_contract: the head PLC program does not match this software; nothing is written to it' }
    if ((-not [bool]$hl.linkUp) -or (Test-HeadPlcStStale $hl $nowMs)) { return 'head_plc_link_down: the head PLC link is down (no fresh status)' }
    return ''
}

# ---- Step S12b (docs/HEAD-BACKEND.md sections 2.4 and 4.1; docs/SAFETY-RESIDUALS.md, step S12b) ------------------------------------------
# Two pure functions. Neither sends, writes or waits, and neither reads a clock: the caller hands them the link and the ticket table.
# WARNING: not a safety function. Both read what the sidecar reported, and the host software that reads it may itself have failed. A refusal that
# they cause stops a run from going on; it stops no device. The standing residuals of docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel
# and needs a person; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking
# (Y1 against Y2) is undetected; residual 8 is open.

# What a run's wait_z reads for one Z ticket (section 2.4). state is 'wait' while the ticket is SUBMITTED, QUEUED, WRITING or ACKED (WRITING is not
# "sent", and ACKED is not "moved": a move is DONE only by the sweep over ST), 'done' when it is DONE, and 'refused' for any other state, with a
# code that cycle.ps1's code-first mapping turns into the run fault head_plc_refused. REFUSED, EXPIRED and LOST are the three the section names. DROPPED
# is refused as well: a dropped move did not run, and going on as if it had would record a height the lift never reached. A ticket id of zero or
# less means no ticket was recorded for the nozzle: nothing is waited for. An id that the table does not hold, and a state this function does not
# know, are refused (fail closed). Narrow check of fix chain 3 (hold_relaxat-F2): an ACKED ticket that Set-HeadPlcBootEnded has marked (the PLC booted after it accepted the move) is refused as lost at once, with
# head_plc_ticket_lost; it is not DONE and is not waited for. Returns @{ state; code; why }.
function Get-HeadPlcZWaitState($tickets, [long]$ticketId, [double]$nowMs = -1.0) {
    if ($ticketId -le 0) { return @{ state = 'done'; code = ''; why = '' } }
    $t = $null
    if ($null -ne $tickets) { $t = $tickets[[string]$ticketId] }
    if ($null -eq $t) { return @{ state = 'refused'; code = 'head_plc_ticket_lost'; why = 'LOST: the link holds no ticket ' + [string]$ticketId } }
    $s = [string]$t.state
    # Narrow check of fix chain 3 (hold_relaxat-F2; docs/SAFETY-RESIDUALS.md, 2026-11-07, "narrow check of fix chain 3: fixes, headplc"): an ACKED ticket that Set-HeadPlcBootEnded has marked was accepted by an
    # earlier PLC boot, and the boot killed its move. The DONE sweep never ends it (Get-HeadPlcDoneReport), so it would read as a wait until the bound below; it reads as a lost move at once.
    if (($s -ceq 'ACKED') -and [bool]$t.bootEnded) {
        return @{ state = 'refused'; code = 'head_plc_ticket_lost'; why = ('LOST: the head PLC restarted after it accepted ticket ' + [string]$ticketId + ', so the move did not finish') }
    }
    if (@('SUBMITTED', 'QUEUED', 'WRITING', 'ACKED') -ccontains $s) {
        # Combined review fix (r1 item 10): the wait had no time bound, so a ticket that nothing would ever move held a run for good. With the server's clock ($nowMs, 0 or more) and the
        # ticket's born time, a ticket still open after HeadPlcZWaitMaxMs ends the wait as lost. The ticket itself is not changed (this function is pure): it stays open, and its gates stay shut.
        $bornRaw = $t.born
        if (($nowMs -ge 0) -and ($null -ne $bornRaw)) {
            $born = [double]$bornRaw
            if (($born -ge 0) -and (($nowMs - $born) -gt [double]$script:HeadPlcZWaitMaxMs)) {
                return @{ state = 'refused'; code = 'head_plc_ticket_lost'; why = ('LOST: no end for ticket ' + [string]$ticketId + ' in ' + [string][long]([double]$script:HeadPlcZWaitMaxMs / 1000.0) + ' s (it is still ' + $s + ')') }
            }
        }
        return @{ state = 'wait'; code = ''; why = '' }
    }
    if ($s -ceq 'DONE') { return @{ state = 'done'; code = ''; why = '' } }
    $detail = [string]$t.why
    $suffix = ''
    if ($detail -ne '') { $suffix = ': ' + $detail }
    if ($s -ceq 'REFUSED') { return @{ state = 'refused'; code = 'head_plc_ticket_refused'; why = 'REFUSED' + $suffix } }
    if ($s -ceq 'EXPIRED') { return @{ state = 'refused'; code = 'head_plc_ticket_expired'; why = 'EXPIRED' + $suffix } }
    if ($s -ceq 'LOST') { return @{ state = 'refused'; code = 'head_plc_ticket_lost'; why = 'LOST' + $suffix } }
    if ($s -ceq 'DROPPED') { return @{ state = 'refused'; code = 'head_plc_ticket_dropped'; why = 'DROPPED' + $suffix } }
    return @{ state = 'refused'; code = 'head_plc_ticket_refused'; why = ('a ticket state this software does not know (' + $s + ')') }
}

# Whether the head PLC needs a reset before head motion is accepted (section 4.1, narrowed), and why. Under a PLC backend head_needs_reset is
# derived from the newest ST and the link state, never from the vendor 6666 link_up word. It is set only when:
#   boot_count  BOOT_COUNT is not the baseline the caller holds (the last acknowledged restart; no baseline is no cause);
#   contract    the contract check failed, which is how a changed LAYOUT_ID reaches the server (LINK st=contract_mismatch);
#   latched     STATE is STOP_LATCHED or WDOG_TRIPPED;
#   fault       FAULT is not zero.
# It is NOT set because a nozzle is z_unhomed: that nozzle is gated per nozzle, and only the capped up move is allowed (New-HeadPlcZMoveOp). The
# order is the order above, so a PLC that rebooted and is also latched reads boot_count (its lifts are where nobody knows). A link with no status
# yet reads no cause: the link-down refusal covers it. Returns @{ need; cause; text; boot }, where boot is the BOOT_COUNT read (-1 when none), so that
# the caller can take it as the baseline of the first status. The text is plain ASCII and never mentions the vendor's UDP port.
function Get-HeadPlcResetNeed($hl, $bootAck) {
    $none = @{ need = $false; cause = ''; text = ''; boot = [long]-1 }
    if ($null -eq $hl) { return $none }
    $f = $null
    $boot = [long]-1
    if ($null -ne $hl.st) {
        $f = $hl.st.fields
        $boot = Get-HeadPlcNumField $f 'boot'
    }
    $ack = [long]-1
    if ($null -ne $bootAck) { try { $ack = [long]$bootAck } catch { $ack = [long]-1 } }
    if (($null -ne $f) -and ($boot -ge 0) -and ($ack -ge 0) -and ($boot -ne $ack)) {
        return @{ need = $true; cause = 'boot_count'; text = ('the head PLC restarted (BOOT_COUNT ' + [string]$ack + ' to ' + [string]$boot + ')'); boot = $boot }
    }
    if ([bool]$hl.contractBad) {
        return @{ need = $true; cause = 'contract'; text = 'the head PLC program does not match this software (the contract check failed)'; boot = $boot }
    }
    if ($null -eq $f) { return $none }
    $state = [string]$f['state']
    if (($state -ceq 'STOP_LATCHED') -or ($state -ceq 'WDOG_TRIPPED')) {
        $cause = [string]$f['cause']
        if ($cause -ceq '') { $cause = 'unknown' }
        return @{ need = $true; cause = 'latched'; text = ('the head PLC has a latched stop (state ' + $state + ', cause ' + $cause + ')'); boot = $boot }
    }
    $fault = Get-HeadPlcNumField $f 'fault'
    if ($fault -ne 0) {
        $fcode = Get-HeadPlcNumField $f 'fcode'
        return @{ need = $true; cause = 'fault'; text = ('the head PLC reports a fault (fault code ' + [string]$fcode + ')'); boot = $boot }
    }
    return @{ need = $false; cause = ''; text = ''; boot = $boot }
}

# One pass of the head PLC link on the main thread (sections 2.4, 2.8 and 7.1; step S8). It sends the LEASE when one is due, drains what the
# sidecar has sent without waiting, and returns the head-PLC cause that the drain or the lease found while the machine is armed, or ''. It never
# enters the safe state: its caller does. It calls none of the tick's functions, because the stop-serving waits call it. A re-entrant call returns
# '' at once. Under plc-sim and plc-bench only, and only with a socket; otherwise it does nothing. A send that fails, or a lease that cannot be sent
# from this thread, is HL1 loss: the lost flag is set and the pass restarts the sidecar. If an error is thrown while the machine is armed, the
# result is head_plc_link_lost, since the link's state is then unknown.
function Step-HeadPlcLink([bool]$armed) {
    if (($script:headBackend -cne 'plc-sim') -and ($script:headBackend -cne 'plc-bench')) { return '' }
    $hl = $script:headLink
    if (($null -eq $hl) -or ($null -eq $hl.sock)) {
        # Combined review fix (r1 item 1): an armed machine with no HL1 socket has no beat to the PLC, and that is a lost link. The old answer, '', let a torn-down
        # sidecar leave the machine armed with the heartbeat stopped. Disarmed, or with no link state at all, there is nothing to report.
        if ($armed -and ($null -ne $hl)) { return 'head_plc_link_lost' }
        return ''
    }
    if ([bool]$hl.stepBusy) { return '' }
    $hl.stepBusy = $true
    try {
        $now = [double](Get-MonoMs)
        if (Test-HeadLinkLeaseDue ([double]$hl.lastLeaseMs) $now) {
            if (Test-HeadLinkMainThread ([int]$hl.mainTid) ([int][Threading.Thread]::CurrentThread.ManagedThreadId)) {
                $hl.leaseN = [long]$hl.leaseN + 1
                $cnt = 0
                if ($null -ne $headCfg) { $cnt = $headCfg.nozzle_count }
                # Step S11c (section 7.1): the Reset window flag and the arm generation are the link's, set by the arm sequence and by nothing else.
                $line = Get-HeadLinkLeaseLine ([long]$hl.leaseN) ([int]$hl.mainTid) ([bool]$hl.resetWin) ([long]$hl.stopGen) ([long]$hl.armGen) (Get-HeadPlcLeaseFit $cnt) ([bool]$script:headPlcR8Declared)
                $r = Send-HeadLinkLine $hl.sock $line
                if ($r -ceq 'sent') { $hl.lastLeaseMs = $now } else { $hl.lost = $true }
            } else {
                $hl.lost = $true
            }
        }
        foreach ($line in @(Read-HeadLinkLines $hl)) { [void](Set-HeadPlcLinkLine $hl ([string]$line) $now) }
        $hl.lastDrainMs = $now
        # Step S11d (section 3.4): the parked pair's declaration made by the Reset is cleared when BOOT_COUNT is not the one it was made under, or the link
        # is lost. The E-stop proxy event is the third trigger and is step S11e. A host belief, not a measurement of a lift (residual 12).
        [void](Update-HeadPlcR8Declared $hl)
        # Step S11e (section 4.5): the suspect state's edges and the SUSPECT line. A throw here is not allowed to leave a nozzle taken as known: every fitted Z is marked and
        # the pass goes on. The E-stop proxy event is marked by Note-HeadPlcEStopEvent, called from the two stop-path functions of webui-server.ps1 before the safe state.
        try { Update-HeadPlcSuspect $hl $now } catch {
            try { [void](Add-HeadPlcSuspect (Get-HeadPlcSuspectFitAxes) 'update_failed' '') } catch { }
        }
        return (Get-HeadPlcStepCause $armed $hl $now)
    } catch {
        $hl.lost = $true
        if ($armed) { return 'head_plc_link_lost' }
        return ''
    } finally {
        $hl.stepBusy = $false
    }
}

# ------------------------------------------------------------ the gantry token, server side (step S10b, docs/HEAD-BACKEND.md sections 5.1 to 5.4)
#
# Under plc-sim and plc-bench only. The sidecar arbitrates G and the Z tokens (head_link_service.py, GantryArbiter). This section is the server's
# side: the TOK and REL lines, the reading of GRANT and DENY, the Z-down gate of section 5.2 and the strict belief of section 5.4. Nothing here
# waits: the waits are the callers' (webui-server.ps1 and cycle.ps1). WARNING: not a safety function. The token is a host rule, enforced by the
# Zmc-Exec backstop in this process and by the sidecar's grant. Nothing on the ZMC, the head PLC or a drive enforces it. The standing residuals of
# docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel and needs a person; there is no external device monitoring and no guard interlock;
# no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected.

# Decision 17 (option A, decided 2026-11-04): the parked nozzles' declaration, sent as r8ok on every LEASE. The Reset dialog (Invoke-HeadInitPlc, step S11d)
# sets it when the person confirms the look at the parked nozzles 5 and 7 (r8_look=1, or both ticked); a BOOT_COUNT change, a link loss or an E-stop proxy event clears it.
# It starts at 0 and stays 0 until a Reset has declared, and every grant under plc is refused r8_undeclared while it is 0. This is a state, not a decision.
$script:headPlcR8Declared = $false
# Step S12b (section 4.1 and 2.4): the head_needs_reset derivation's baseline and cause, and the nozzle's newest Z ticket for wait_z. The baseline is
# the BOOT_COUNT of the first status read, until the acknowledge path (the Reset dialog and ACKRESTART, step S11 item 6) is written. The cause is one of
# '', boot_count, contract, latched or fault, and the text is its words. headPlcZTicket maps a nozzle number (text) to the id of its newest Z ticket.
$script:headPlcBootAck = $null
# Step S11c: the Reset route's answers for the one Invoke-Arm call that follows (section 4.3), or $null: the ARM button, and every call after the first read.
$script:headPlcArmCall = $null
$script:headPlcResetCause = ''
$script:headPlcResetText = ''
$script:headPlcZTicket = @{}
# Section 5.1: a denied TOK is retried until this long has passed since the first denial, and then the executor refuses (gantry_token).
$script:headPlcTokenWaitMs = 1000
# Section 5.1: a route waits this long for its answer to a TOK, serving a STOP (Request-GantryToken).
$script:headPlcTokenRouteMs = 300

# The LEASE fit= mask (section 5.1): bit a is Z axis a, set for nozzles 1 to the configured count. A count outside 1 to 8 gives 255, so the sidecar
# judges all eight axes. Pure.
function Get-HeadPlcLeaseFit($nozzleCount) {
    $n = 0
    try { $n = [int]$nozzleCount } catch { $n = 0 }
    if (($n -lt 1) -or ($n -gt 8)) { return 255 }
    return [int]((1 -shl $n) - 1)
}

# The part of the Z-down gate that the nozzle's own state gives (section 5.2, item 8): not parked, and COUNT_VALID set on its axis. Pure.
function Test-HeadPlcNozzleReady([int]$nozzle, $fields) {
    if ($null -eq $fields) { return $false }
    if (Test-HeadPlcNozzleParked $nozzle) { return $false }
    $counts = Get-HeadPlcZCounts $fields
    if ($null -eq $counts) { return $false }
    # Step S11e: a suspect nozzle is not ready for a Z down (z_known, section 4.1).
    return (Test-HeadPlcCountValid $fields ($nozzle - 1) $true)
}

# Sends TOK want=G (section 5.1) and returns at once. The answer is read on a later pass (Get-HeadPlcTokAnswer). Returns @{ ok; id; why }: the id of
# the TOK out, and why it was not sent (no_link, or the send's result; a send that is not 'sent' is HL1 loss, as Submit-HeadPlcLine treats it).
function Submit-HeadPlcTok {
    $hl = $script:headLink
    if (($null -eq $hl) -or ($null -eq $hl.sock)) { return @{ ok = $false; id = [long]0; why = 'no_link' } }
    # Step S11e (section 4.5): the SUSPECT line goes first, so the sidecar has read the host's mask before it reads the request. A TOK is not sent when that line could
    # not be, because the arbiter would then judge the axes without it. The same stream and the same reader read the two lines in order. Not a safety function.
    $fl = Sync-HeadPlcSuspectLine $hl ([double](Get-MonoMs)) $true
    if (-not [bool]$fl.ok) { return @{ ok = $false; id = [long]0; why = ('suspect_not_sent: ' + [string]$fl.why) } }
    $hl.nextId = [long]$hl.nextId + 1
    $id = [long]$hl.nextId
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $r = Send-HeadLinkLine $hl.sock ('TOK id=' + $id.ToString($inv) + ' want=G')
    if ($r -ceq 'sent') { return @{ ok = $true; id = $id; why = '' } }
    $hl.lost = $true
    return @{ ok = $false; id = $id; why = [string]$r }
}

# The answer to a TOK, taken out of the link's table once it has come: @{ verb; gepoch; why; ax }. verb is GRANT or DENY, or '' when no answer has
# come yet. Nothing is waited for.
function Get-HeadPlcTokAnswer([long]$id) {
    $none = @{ verb = ''; gepoch = [long]-1; why = ''; ax = -1 }
    $hl = $script:headLink
    if (($null -eq $hl) -or ($null -eq $hl.tokenAnswers)) { return $none }
    $key = [string]$id
    $a = $hl.tokenAnswers[$key]
    if ($null -eq $a) { return $none }
    [void]$hl.tokenAnswers.Remove($key)
    $f = $a.fields
    return @{ verb = [string]$a.verb; gepoch = [long](Get-HeadPlcNumField $f 'gepoch'); why = [string]$f['why']; ax = [int](Get-HeadPlcNumField $f 'ax') }
}

# REL tok=G gepoch=E idle=1 att_ms=N (section 2.3): one HL1 line, sent once the caller has attested the gantry idle. The sidecar releases only for the
# current gepoch. Returns the send's result ('sent' on success).
function Send-HeadPlcRel([long]$gepoch, [bool]$idle, [long]$attMs) {
    $hl = $script:headLink
    if (($null -eq $hl) -or ($null -eq $hl.sock)) { return 'no_link' }
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $idleText = '0'
    if ($idle) { $idleText = '1' }
    $r = Send-HeadLinkLine $hl.sock ('REL tok=G gepoch=' + $gepoch.ToString($inv) + ' idle=' + $idleText + ' att_ms=' + $attMs.ToString($inv))
    if ($r -cne 'sent') { $hl.lost = $true }
    return [string]$r
}

# Whether a move that has not reached DONE sits on any Z axis (0 to 7): the server's pending-Z rule of section 5.1. Pure.
# Combined review fix (g1 item 4): $fields is the newest fresh status, or $null (every ACKED move then counts, as before).
function Test-HeadPlcAnyZPending($tickets, $fields = $null) {
    for ($a = 0; $a -le 7; $a++) {
        if (Test-HeadPlcAxisPending $tickets $a $fields) { return $true }
    }
    return $false
}

# Whether the R of a nozzle is BUSY (section 5.2, item 7): a move on its R axis (8 + nozzle - 1) that has not reached DONE. Pure.
function Test-HeadPlcRBusy($tickets, [int]$nozzle, $fields = $null) {
    return (Test-HeadPlcAxisPending $tickets (8 + $nozzle - 1) $fields)
}

# The strict belief of a nozzle under plc (section 5.4): $true when it is believed DOWN, at or below the clear height. A parked nozzle is believed down
# unless the declaration is current. An unknown count (COUNT_VALID clear) is believed down whatever is pending; a pending move is believed at the
# deeper of its old count and its target (Get-HeadPlcBelievedZCount). $clearSteps is the clear height in host steps, positive down. A count that
# cannot be converted is believed down. Pure.
function Test-HeadPlcNozzleBelievedDown([int]$nozzle, $fields, $tickets, [double]$clearSteps, $hostPpm, $plcPpm, [bool]$declared) {
    # Combined review fix (report item r1-51, docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: server"): a nozzle outside 1 to 8 is not on the head PLC, and its index would read the
    # R axes' bits of the status (axes 8 to 11) or the end of the eight-element count array. Nothing is known about its height, so it is believed down (the strict belief).
    if (($nozzle -lt 1) -or ($nozzle -gt 8)) { return $true }
    if (Test-HeadPlcNozzleParked $nozzle) { return (-not $declared) }
    if ($null -eq $fields) { return $true }
    $counts = Get-HeadPlcZCounts $fields
    # Step S11e (section 5.4): a suspect nozzle is believed down, as an unknown one is.
    $countValid = (($null -ne $counts) -and (Test-HeadPlcCountValid $fields ($nozzle - 1) $true))
    $read = [long]0
    if ($countValid) { $read = [long]$counts[$nozzle - 1] }
    $believed = Get-HeadPlcBelievedZCount $tickets $nozzle $countValid $read $fields
    if ($null -eq $believed) { return $true }
    # Not named $host: that is a read-only automatic variable in PowerShell, and the assignment threw (caught by the caller, so every belief read down).
    $hostSteps = ConvertFrom-HeadPlcCount ([long]$believed) $hostPpm $plcPpm
    if ($null -eq $hostSteps) { return $true }
    return ([double]$hostSteps -gt $clearSteps)
}

# The Z-down gate of section 5.2: a pure function over eight facts. The caller reads each one from live state: controllerConnected; gantryIdle (axes
# 0 and 1 idle); y2Still (LINK_AXIS(2) = 1 and VP_SPEED(2) = 0); gantryTargetClear (no gantry move awaits its arrival); settled (the settle time has
# passed since the last gantry MOVE); tokenFree (G not held and no TOK out); rNotBusy (the nozzle's R is not BUSY); nozzleReady (Test-HeadPlcNozzleReady).
# A missing fact is false, and each fact refuses on its own. Returns @{ ok; code; why; fact }: the first false fact, in the order of section 5.2.
function Get-HeadPlcZDownGate($facts) {
    $checks = @(
        @('controllerConnected', 'z_down_no_gantry_state', 'the ZMC is not connected, so the gantry state cannot be read'),
        @('gantryIdle', 'z_down_gantry_moving', 'the gantry axes 0 and 1 are not idle'),
        @('y2Still', 'z_down_gantry_moving', 'the Y2 follower is not linked and still'),
        @('gantryTargetClear', 'z_down_gantry_moving', 'a gantry move still awaits its arrival'),
        @('settled', 'z_down_gantry_moving', 'the gantry has not yet settled for the settle time'),
        @('tokenFree', 'gantry_token', 'the gantry token is held, or a request for it is out'),
        @('rNotBusy', 'z_down_r_busy', 'the R of this nozzle is busy'),
        @('nozzleReady', 'z_down_unhomed', 'this nozzle is unhomed or parked')
    )
    foreach ($c in $checks) {
        $name = [string]$c[0]
        $v = $false
        if (($null -ne $facts) -and $facts.ContainsKey($name)) { $v = [bool]$facts[$name] }
        if (-not $v) { return @{ ok = $false; code = [string]$c[1]; why = [string]$c[2]; fact = $name } }
    }
    return @{ ok = $true; code = ''; why = ''; fact = '' }
}

# ------------------------------------------------------------ the vacuum-on-stop policy (step S14, docs/HEAD-BACKEND.md section 6.6)
#
# Three pure functions and a few script variables. Nothing here sends to a PLC or a board, waits, or reads a clock: the caller hands each function
# what it reads. Step S14 (docs/SAFETY-RESIDUALS.md, step S14): the arm sequence of section 4.2 (Invoke-HeadPlcArm) calls Test-HeadPlcValvePolicyReadback
# at its step 9, and Get-HeadPlcValvePolicyStatus is what the page and the status read. What stays open is in that entry, not here.
# The policy is pending decision 1 of section 12 (hold or drop; hold, its recommended option, is the default), and the rule that a gate is
# recorded when its entry in the gate file is the string pass is pending decision 12 (the per-gate record). Neither is decided here.
# WARNING: not a safety function. A configured policy is in force only after an ARM latches it. HOLD holds only while the ladder scans: in CPU STOP,
# after a fault or a watchdog reset, at power-up and on an Ethernet loss the output pins do whatever the clone's hardware does, which is unknown
# until gate G3 is measured, and DROP (all valves off) is not automatically the safe state either. A readback of ACTIVE_VALVE_POLICY is the PLC's
# word about a configuration word: it is not the state of a valve, of a held part, of the air or of the vacuum. The standing residuals of
# docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers;
# there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is
# undetected; the vendor boards acknowledge nothing; residual 8 (a stop accepted by two of three controllers) is open.

# The codes of enums.valve_policy in head-plc/regmap.json (HOLD 0, DROP 1). scripts/test_head_backend_resolve.ps1 pins this table against that file.
$script:HeadPlcValvePolicyCodes = @{ hold = 0; drop = 1 }
# Combined review fix (g1 item 12): the register code of a policy name, or -1 for a name that is not a key of the table. A missing key used to read as $null, and $null
# cast to [int] is 0, which is hold: a name that slipped past the checks above was then armed, and read back, as hold. -1 is refused by every caller.
function Get-HeadPlcValvePolicyCode($name) {
    if (-not ($name -is [string])) { return -1 }
    if (-not $script:HeadPlcValvePolicyCodes.ContainsKey([string]$name)) { return -1 }
    return [int]$script:HeadPlcValvePolicyCodes[[string]$name]
}
# The gate whose record drop waits for, and the string that records it (pending decision 12). The committed gate file says open for every gate.
$script:HeadPlcValveDropGate = 'G3'
$script:HeadPlcGateRecorded = 'pass'
# The policy name Resolve-HeadBackend resolved at startup: hold or drop under plc-sim and plc-bench, empty under every other backend.
$script:headPlcValvePolicy = ''
# g1-28: the policy code (0 hold, 1 drop) that the host last READ BACK after an ARM of its own (step 9 of Invoke-HeadPlcArm), or -1 when this host has read none
# back since it started. It is a record of what this host saw, not of what the PLC holds now: a PLC that restarted since is not covered by it.
$script:headPlcLastArmedPolicy = [long]-1

# The policy of the plc block of head-backend.json, checked against the parsed gate file. Returns @{ ok; name; code; why }. name is hold or drop
# and code is its register value, when ok. An absent plc.valve_policy_on_stop means hold. A present value must be exactly the string hold or the
# string drop in lower case: null, a number, a boolean, another case, an empty string and any other word are refused. drop is refused unless
# gates.G3 of the gate is the exact string pass; a gate that is missing, is not an object, or has no G3 refuses it too (fails closed). The caller
# (Resolve-HeadBackendText) has already parsed both. Nothing is read from a file here, and the gate file is never written.
function Get-HeadPlcValvePolicy($plc, $gate) {
    if (-not ($plc -is [System.Management.Automation.PSCustomObject])) {
        return @{ ok = $false; name = ''; code = -1; why = 'plc.valve_policy_on_stop cannot be read: the plc block is not an object' }
    }
    $present = $false
    foreach ($pp in $plc.PSObject.Properties) { if ([string]::Equals([string]$pp.Name, 'valve_policy_on_stop', [System.StringComparison]::Ordinal)) { $present = $true } }
    $name = 'hold'
    if ($present) {
        $raw = Get-HeadPropertyValue $plc 'valve_policy_on_stop'
        # Combined review fix (g1 item 12): the value is matched ordinally against the two literals, and the literal that matched replaces it. -ceq/-cne are
        # culture-sensitive, so a value with a soft hyphen or a zero-width character inside 'drop' used to pass, miss the code table and read as hold.
        $canon = Get-HeadOrdinalMember $raw @('hold', 'drop')
        if ($null -eq $canon) {
            return @{ ok = $false; name = ''; code = -1; why = "plc.valve_policy_on_stop must be the string 'hold' or the string 'drop', in lower case, and it is not (docs/HEAD-BACKEND.md section 6.6)" }
        }
        $name = $canon
    }
    if ($name -ceq 'drop') {
        $recorded = $null
        $gates = Get-HeadPropertyValue $gate 'gates'
        if ($gates -is [System.Management.Automation.PSCustomObject]) { $recorded = Get-HeadPropertyValue $gates $script:HeadPlcValveDropGate }
        if (-not (Test-HeadOrdinalEq $recorded $script:HeadPlcGateRecorded)) {
            return @{ ok = $false; name = ''; code = -1; why = "plc.valve_policy_on_stop is 'drop' and gate G3 is not recorded as 'pass' in docs/HEAD-PLC-GATE.json: drop is refused until the gate records G3 (docs/HEAD-BACKEND.md section 6.6, step S14)" }
        }
    }
    $code = Get-HeadPlcValvePolicyCode $name
    if ($code -lt 0) {
        return @{ ok = $false; name = ''; code = -1; why = 'plc.valve_policy_on_stop has no register code in the policy table' }
    }
    return @{ ok = $true; name = $name; code = $code; why = '' }
}

# The policy the arm sequence puts in the CFG line (the vpol word), from what Resolve-HeadBackend kept. Returns @{ ok; name; code; why }. Not ok
# while the backend is not plc-sim or plc-bench at this moment (a backend latched to refused yields no policy word), and when nothing was resolved.
function Get-HeadPlcResolvedValvePolicy {
    $kind = [string]$script:headBackend
    if (($kind -cne 'plc-sim') -and ($kind -cne 'plc-bench')) {
        return @{ ok = $false; name = ''; code = -1; why = 'the head backend is ' + $kind + ', so no vacuum-on-stop policy is in force to send' }
    }
    $name = Get-HeadOrdinalMember ([string]$script:headPlcValvePolicy) @('hold', 'drop')
    if ($null -eq $name) {
        return @{ ok = $false; name = ''; code = -1; why = 'no vacuum-on-stop policy was resolved at startup' }
    }
    $code = Get-HeadPlcValvePolicyCode $name
    if ($code -lt 0) {
        return @{ ok = $false; name = ''; code = -1; why = 'the resolved vacuum-on-stop policy has no register code in the policy table' }
    }
    return @{ ok = $true; name = $name; code = $code; why = '' }
}

# The check after ARM (section 4.2, step 9): ACTIVE_VALVE_POLICY (D118, the ST field valve_policy) against the configured policy name. Returns
# @{ ok; code; why; read }. It is ok only when the newest ST line is fresh, its state is ARMED (ARM latches the config and sets ARMED together, and D118
# is the ladder's default before the first ARM), its valve_policy field is a number, and the number is the configured policy's code. Every other
# case answers not ok with the code valve_policy_mismatch, a missing, stale, not ARMED or unreadable status included, because a PLC that has just
# been armed with a policy nobody could read back is not one to leave armed. read is the number read, or -1. The caller fires the stop leg and refuses
# the arm on a not-ok answer (section 4.2). For hold the check is the weaker one: D118 reads 0 after a hold ARM and also when no config was written.
function Test-HeadPlcValvePolicyReadback($hl, [string]$policyName, [double]$nowMs) {
    $code = 'valve_policy_mismatch'
    $want = Get-HeadPlcValvePolicyCode (Get-HeadOrdinalMember $policyName @('hold', 'drop'))
    if ($want -lt 0) {
        return @{ ok = $false; code = $code; why = 'no valid configured policy to compare the readback with'; read = -1 }
    }
    if (($null -eq $hl) -or ($null -eq $hl.st)) {
        return @{ ok = $false; code = $code; why = 'no status line has been read, so ACTIVE_VALVE_POLICY was not read back'; read = -1 }
    }
    if (Test-HeadPlcStStale $hl $nowMs) {
        return @{ ok = $false; code = $code; why = 'the newest status line is stale, so ACTIVE_VALVE_POLICY was not read back'; read = -1 }
    }
    $f = $hl.st.fields
    $state = [string]$f['state']
    if ($state -cne 'ARMED') {
        return @{ ok = $false; code = $code; why = 'the PLC reports state ' + $state + ', not ARMED, so ACTIVE_VALVE_POLICY is not the value an ARM latched'; read = -1 }
    }
    $read = Get-HeadPlcNumField $f 'valve_policy'
    if ($read -lt 0) {
        return @{ ok = $false; code = $code; why = 'the status line carries no readable valve_policy field'; read = -1 }
    }
    if ($read -ne [long]$want) {
        return @{ ok = $false; code = $code; why = 'ACTIVE_VALVE_POLICY reads ' + [string]$read + ' but plc.valve_policy_on_stop is ' + $policyName + ' (' + [string]$want + ')'; read = [long]$read }
    }
    return @{ ok = $true; code = ''; why = ''; read = [long]$read }
}

# Step S14b (docs/HEAD-BACKEND.md section 6.6, docs/SAFETY-RESIDUALS.md 2026-11-04 step S14b), pending decision 1 of section 12 (hold or drop) and decision 12
# (drop waits for gates.G3 to be the string pass, so drop cannot be resolved on this machine while the committed gate says open): whether the vacuum-on-stop
# policy this host configured is drop. True only under plc-sim and plc-bench with a resolved policy named drop. It reads script variables only, sends nothing and
# reads no clock. It answers the CONFIGURED policy, the one step 9 of Invoke-HeadPlcArm read back after the ARM that latched it; it is not a reading of the PLC.
# WARNING: not a safety function. A readback of ACTIVE_VALVE_POLICY is the PLC's word about a configuration word, a 0 reads the same after a hold ARM, at the ladder
# default and when the config write never landed, and VALVE_STATE is an output image, not coil voltage, air or vacuum. The standing residuals of
# docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; there is no
# external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the vendor boards
# acknowledge nothing; residual 8 (a stop accepted by two of three controllers) is open.
function Test-HeadPlcValveDrop {
    $vp = Get-HeadPlcResolvedValvePolicy
    if (-not [bool]$vp.ok) { return $false }
    return ([string]$vp.name -ceq 'drop')
}

# /api/status.head_plc.valve_policy (section 8.1, step S14b): { configured; state; read; read_name; weak; why }. configured is hold, drop or empty (no resolved policy).
# state is readback when the SAME check as step 9 (Test-HeadPlcValvePolicyReadback) is ok, mismatch when it is not ok because a fresh ARMED status carries a number
# other than the configured code, and unread otherwise (no status, a stale one, one that is not ARMED, no readable field, or no configured policy). read is the
# number read, or -1; read_name is hold for 0, drop for 1, else empty. weak is true for hold with state readback, because a 0 is also the ladder's default and what
# an unwritten config leaves: that weakness is recorded, not removed. Sends nothing; a throw yields unread. WARNING: a report of the PLC's word about a configuration
# word, not the state of a valve, a held part, the air or the vacuum, and not a safety indication. The residuals listed above Test-HeadPlcValveDrop hold.
function Get-HeadPlcValvePolicyStatus($hl, [double]$nowMs) {
    $out = @{ configured = ''; state = 'unread'; read = -1; read_name = ''; weak = $false; why = ''; last_armed = [long]$script:headPlcLastArmedPolicy; last_armed_name = '' }
    if ([long]$out.last_armed -eq 0) { $out.last_armed_name = 'hold' }
    if ([long]$out.last_armed -eq 1) { $out.last_armed_name = 'drop' }
    try {
        $vp = Get-HeadPlcResolvedValvePolicy
        if (-not [bool]$vp.ok) { $out.why = [string]$vp.why; return $out }
        $out.configured = [string]$vp.name
        $rb = Test-HeadPlcValvePolicyReadback $hl ([string]$vp.name) $nowMs
        $rd = [long]$rb.read
        $out.read = $rd
        if ($rd -eq 0) { $out.read_name = 'hold' }
        if ($rd -eq 1) { $out.read_name = 'drop' }
        if ([bool]$rb.ok) {
            $out.state = 'readback'
            $out.weak = ([string]$vp.name -ceq 'hold')
        } else {
            $out.why = [string]$rb.why
            if ($rd -ge 0) { $out.state = 'mismatch' }
            # g1-28: outside ARMED the status has no D118 to show, and that is not the PLC defaulting to HOLD. By the design a stop applies the value latched at the
            # last ARM, and HOLD only if the PLC was never armed; the design is not measured. The code this host last read back is named when it has one.
            if ([string]$out.state -ceq 'unread') {
                $out.why = $out.why + '. After a stop the PLC applies the value latched at the last ARM (HOLD only if it was never armed); that is the design and has not been measured. '
                if ([long]$out.last_armed -ge 0) { $out.why = $out.why + 'This host last read back ' + $(if ([string]$out.last_armed_name -ceq '') { 'the code ' + [string]$out.last_armed } else { [string]$out.last_armed_name + ' (code ' + [string]$out.last_armed + ')' }) + ' after an ARM of its own.' }
                else { $out.why = $out.why + 'This host has read back no ARM since it started.' }
            }
        }
    } catch {
        $out.state = 'unread'
        $out.read = -1
        $out.read_name = ''
        $out.weak = $false
        $out.why = 'the valve policy readback could not be built: ' + $_.Exception.Message
    }
    return $out
}

# ------------------------------------------------------------ the arm sequence (step S11c, docs/HEAD-BACKEND.md section 4.2)
#
# Invoke-HeadPlcArm is steps 1 to 10 of section 4.2, in that order, for the ARM button and for the Reset route, under plc-sim and plc-bench only.
# It sends to the sidecar's loopback HL1 socket only (LEASE, REQ, CFG, RESOLVE, ACKRESTART, STOPACK) and, in the two places named in its body, fires
# the stop leg. It refuses with a code and a text that names the check and its remedy, and every refusal leaves nothing armed.
#
# WARNING: not a safety function. Every refusal here is host software, and that software may itself have failed; a refusal stops one sequence and
# stops no device. An ARMED status is the PLC's own word: it does not say that a lift is where the host believes, that a valve is in the state the
# policy names, or that a stop would reach a device. The readback checks that the PLC holds the two numbers the host sent, and nothing about the
# world; the speed ceilings and the Z lower limit are not read back (section 4.2, step 7). The standing residuals of docs/SAFETY-RESIDUALS.md hold:
# the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; there is no external device
# monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the Z lower limit sent here is a duplicate of the host's
# own number); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven; residual 8
# (a stop accepted by two of three controllers) is open. Arming does not let a gantry move or a Z go down by itself: a grant needs the Reset
# declaration (decision 17, option A), which the Reset dialog sets (Invoke-HeadInitPlc) and which a BOOT_COUNT change, a link loss or an E-stop proxy
# event clears; once it is declared, a grant is possible after an Arm. Under plc the Z and R counts are commanded counts (residual 9).
#
# The bounds below are GUESSES, like the regmap's timing values, and are recorded as such in docs/SAFETY-RESIDUALS.md (step S11c): none was measured.
$script:HeadPlcCfgWdogMs = 500           # the CFG watchdog window: the regmap default, 200 to 5000 (departure 2 of step S11c: a constant, no config key)
$script:HeadPlcArmHbWaitMs = 2000        # step 3 (the design's bound)
$script:HeadPlcArmTicketMs = 3000        # one ticket, from submit to DONE or its end
$script:HeadPlcArmStatusMs = 1000        # a fresh status that is newer than a given moment
$script:HeadPlcArmVerdictMs = 2000       # the stop leg's verdict for the sequence's own fire, and a status after it
$script:HeadPlcArmStepMs = 20            # the wait loop's sleep

# The result of the sequence or of one of its parts: ok, the refusal's code and text, and whether a stop ended it.
# Regression review fix (new-gates-02, English half): armSent says that the ARM request was written before the sequence failed, so the PLC may be ARMED whatever the
# refusal says. It is $false here and is set only by Complete-HeadPlcArmFailure, which the exits after ARM was submitted pass through, EXCEPT the two that end by a served stop: the wait on
# the ARM ticket (Get-HeadPlcArmTicketRefusal returns New-HeadPlcArmStopped for how = stopped, and Invoke-HeadPlcArm returns it as it is) and the wait for ARMED (Wait-HeadPlcArm answers
# stopped, and the sequence returns New-HeadPlcArmStopped). A result that records a served stop is returned by Complete-HeadPlcArmFailure unchanged, so those two keep armSent $false and the
# "nothing armed" wrapper although ARM was written (re-review of fix chain 2, item 18, headplc-inflight-01; recorded as open item 2 of the second chain's addendum; awaiting the owner:
# should the two served-stop exits after ARM was written say ARM was sent?). The routes read armSent to choose their wording (the pre-ARM wrapper says nothing was armed, and that was true
# only before ARM was written).
function New-HeadPlcArmResult([bool]$ok, [string]$code, [string]$why, [bool]$stopped = $false) {
    return @{ ok = $ok; code = $code; why = $why; stopped = $stopped; armSent = $false }
}

# The refusal for a stop served inside the sequence (section 4.2, "A STOP served inside the sequence"). It names the stop and the step. The code is the
# existing head_plc_not_armed (departure 4 of step S11c: a new code needs a Persian text and the owner's review).
function New-HeadPlcArmStopped([string]$where) {
    return (New-HeadPlcArmResult $false 'head_plc_not_armed' ('a stop was served during the arm sequence (' + $where + '), so the sequence ended with nothing armed and no further write queued') $true)
}

# The Reset request's answers, as the arm sequence reads them (section 4.3): source ('reset' or, for anything else, 'arm'), and restart_ack, stale_ack and
# fault_seen each as a whole number's digits or ''. A value that is not a whole number of at most six digits is '', which never equals what ST shows.
# The call is a hashtable (the Reset route builds it) or $null (the ARM button).
function Get-HeadPlcArmAnswers($call) {
    $out = @{ source = 'arm'; restart_ack = ''; stale_ack = ''; fault_seen = '' }
    if ($call -isnot [hashtable]) { return $out }
    if ($call.ContainsKey('source') -and ([string]$call['source'] -ceq 'reset')) { $out.source = 'reset' }
    foreach ($k in @('restart_ack', 'stale_ack', 'fault_seen')) {
        if (-not $call.ContainsKey($k)) { continue }
        $v = ([string]$call[$k]).Trim()
        if ([regex]::IsMatch($v, '^[0-9]{1,6}$')) { $out[$k] = [string][long]$v }
    }
    return $out
}

# What the link and the newest status say, for step 5 (section 4.2). Pure: it reads the link table and the acknowledged BOOT_COUNT and sends nothing.
#   unresolved: the sidecar's UNRESOLVED line names a SEQ (seq, op and, once the PLC has consumed it, consumed), or the sidecar refused a command as unresolved and
#               has said nothing since (unknown, which the Reset route treats as a SEQ it cannot match: fail closed);
#   restart:    BOOT_COUNT is not the acknowledged one;
#   fault:      FAULT is set, or STOP_CAUSE is FAULT (fcode; faxes is AXIS_FAULT_MASK when the status carries it).
function Get-HeadPlcArmFindings($hl, $bootAck) {
    $out = @{ unresolved = $false; seq = ''; op = ''; consumed = $false; unknown = $false; restart = $false; boot = [long]-1; ack = [long]-1
        fault = $false; fcode = [long]0; faxes = [long]0; state = ''; epoch = [long]-1 }
    if ($null -eq $hl) { return $out }
    $u = $hl.unresolved
    if ($null -ne $u) {
        $seq = [string]$u.fields['seq']
        if ([regex]::IsMatch($seq, '^[0-9]{1,5}$')) {
            $out.unresolved = $true
            $out.seq = [string][long]$seq
            $out.op = [string]$u.fields['op']
            $out.consumed = ([string]$u.fields['state'] -ceq 'consumed')
        }
    }
    if ((-not $out.unresolved) -and [bool]$hl.unresolvedRefused) { $out.unresolved = $true; $out.unknown = $true }
    if ($null -ne $bootAck) { try { $out.ack = [long]$bootAck } catch { $out.ack = [long]-1 } }
    if ($null -ne $hl.st) {
        $f = $hl.st.fields
        $out.state = [string]$f['state']
        $out.epoch = Get-HeadPlcNumField $f 'epoch'
        $out.boot = Get-HeadPlcNumField $f 'boot'
        $out.fcode = Get-HeadPlcNumField $f 'fcode'
        if ($out.fcode -lt 0) { $out.fcode = [long]0 }
        $out.faxes = Get-HeadPlcNumField $f 'afm'
        if ($out.faxes -lt 0) { $out.faxes = [long]0 }
        if (((Get-HeadPlcNumField $f 'fault') -gt 0) -or ([string]$f['cause'] -ceq 'FAULT')) { $out.fault = $true }
        if (($out.boot -ge 0) -and ($out.ack -ge 0) -and ($out.boot -ne $out.ack)) { $out.restart = $true }
    }
    return $out
}

# The words for a latched fault: the code (FAULT_CODE, D106) and the axis or axes of AXIS_FAULT_MASK (D120), or that the status does not name one.
function Get-HeadPlcFaultWords($fi) {
    $axes = @()
    for ($a = 0; $a -le 15; $a++) {
        if ((([long]$fi.faxes -shr $a) -band 1) -eq 1) { $axes += [string]$a }
    }
    $axisText = 'no axis is named in the status'
    if ($axes.Count -eq 1) { $axisText = 'axis ' + $axes[0] }
    if ($axes.Count -gt 1) { $axisText = 'axes ' + ($axes -join ', ') }
    return ('fault code ' + [string]$fi.fcode + ', ' + $axisText)
}

# The code and text of a refusal that a sidecar or a PLC gave to one command of the sequence (the ticket's why): what = the command's name. The sidecar's
# own words map to the codes the page already has; any other word is the PLC's rejection (CONFIG_INVALID, FAULT_ACTIVE, ...) and is named as it came.
function Get-HeadPlcArmWhyRefusal([string]$what, [string]$why) {
    if ($why -ceq 'host_silent') { return (New-HeadPlcArmResult $false 'head_plc_hb_not_reaching' ($what + ' was refused HOST_SILENT: the PLC does not hear the heartbeat inside its watchdog window')) }
    if ($why -ceq 'rehome_required') { return (New-HeadPlcArmResult $false 'head_plc_restart_unacknowledged' ($what + ' was refused: the head PLC restarted and the restart has not been acknowledged. Press Reset and confirm the restart in its dialog')) }
    if ($why -ceq 'unresolved') { return (New-HeadPlcArmResult $false 'head_plc_unresolved_command' ($what + ' was refused: a command was never confirmed and it may already have run. Press Reset and confirm the command')) }
    if (($why -ceq 'link_down') -or ($why -ceq 'no_link')) { return (New-HeadPlcArmResult $false 'head_plc_link_down' ($what + ' was refused: the head PLC link is down')) }
    $hint = ''
    if ($why -ceq 'config_invalid') { $hint = ' (the config words were refused: a value out of range, above its CAP, or a CAP word still 0 until the bench has measured it)' }
    if ($why -ceq 'already_armed') { $hint = ' (the PLC already reports ARMED: press Disarm, then arm again)' }
    $w = $why
    if ($w -ceq '') { $w = 'no reason given' }
    return (New-HeadPlcArmResult $false 'head_plc_not_armed' ($what + ' was refused: ' + $w + $hint))
}

# One pass-and-wait of the sequence (section 4.2: every wait serves the stop and renews the lease). Each pass: the stop is served (the server's own
# stop poll, when it is loaded) and the link is stepped, which renews the lease and drains the sidecar's lines; then the stop generation is read, and a
# generation that is not the one the caller took ends the wait as 'stopped' (this is the check after every wait: the generation is judged before the
# condition, so a stop that is served in the pass in which the condition becomes true still wins); then the condition; then the bound. Returns 'ok',
# 'timeout', 'stopped' or 'link' (the lost flag of HL1). The clock is the server's monotonic clock, which a test's model clock replaces.
function Wait-HeadPlcArm([scriptblock]$cond, [int]$maxMs, [long]$gen) {
    $hl = $script:headLink
    $t0 = [double](Get-MonoMs)
    while ($true) {
        $served = $false
        if ($null -ne ${function:Test-StopRequested}) {
            $taken = @()
            try { $taken = @(Test-StopRequested) } catch { $taken = @() }
            if ($taken.Count -gt 0) {
                $lastTaken = $taken[$taken.Count - 1]
                if (($lastTaken -is [bool]) -and $lastTaken) { $served = $true }
            }
        }
        try { [void](Step-HeadPlcLink ([bool]$machineState.armed)) } catch { }
        if ($served -or ([long]$hl.stopGen -ne $gen)) { return 'stopped' }
        if ([bool]$hl.lost) { return 'link' }
        $held = $false
        try { $held = [bool](& $cond) } catch { $held = $false }
        if ($held) { return 'ok' }
        if (([double](Get-MonoMs) - $t0) -ge [double]$maxMs) { return 'timeout' }
        Start-Sleep -Milliseconds $script:HeadPlcArmStepMs
    }
}

# The fields of the newest ST when it is fresh (section 2.5), else $null.
function Get-HeadPlcFreshFields {
    $hl = $script:headLink
    if (($null -eq $hl) -or ($null -eq $hl.st)) { return $null }
    if (Test-HeadPlcStStale $hl ([double](Get-MonoMs))) { return $null }
    return $hl.st.fields
}

# Whether the newest fresh ST shows the PLC armed. The server prints "ARMED - head, feeders and conveyor live" under plc only when this holds.
function Test-HeadPlcStateArmed {
    $f = Get-HeadPlcFreshFields
    if ($null -eq $f) { return $false }
    return ([string]$f['state'] -ceq 'ARMED')
}

# The Reset window (section 7.1): the flag is the link's, and the lease that carries it is sent at once and not at the next lease time, so the sidecar
# beats from this call on. Closing it sends the lease the same way.
function Set-HeadPlcResetWindow([bool]$open) {
    $hl = $script:headLink
    $hl.resetWin = $open
    $hl.lastLeaseMs = -1.0
    try { [void](Step-HeadPlcLink ([bool]$machineState.armed)) } catch { }
}

# #3, the stop connection, up: the C# leg's LinkUp. A seam for the tests' fake, which has no C# type. False when the type is not loaded.
function Get-HeadPlcStopLegUp {
    $leg = $null
    if ([string]$script:headPlcStopType -ne '') { $leg = ([string]$script:headPlcStopType) -as [type] }
    if ($null -eq $leg) { return $false }
    try { return [bool]$leg::LinkUp } catch { return $false }
}

# The leg's verdict for the fire with this seq, as Update-HeadPlcStopVerdict reads it, without touching the stop record: @{ done; verdict; detail }.
function Get-HeadPlcFireVerdict([int]$seq) {
    $none = @{ done = $false; verdict = ''; detail = '' }
    $leg = $null
    if ([string]$script:headPlcStopType -ne '') { $leg = ([string]$script:headPlcStopType) -as [type] }
    if ($null -eq $leg) { return $none }
    $last = $leg::LastOutcome
    if (($null -eq $last) -or ([int]$last.Seq -ne $seq)) { return $none }
    return @{ done = $true; verdict = [string]$last.Verdict; detail = [string]$last.Detail }
}

# The CFG words (section 2.3, step 7) from the plc block of head-backend.json, the host's z_max_down_mm and the policy word. Pure. ok = false with a code and a
# text when the scale, the depth or a motion word is missing or out of range: no CFG line is built without a scale. The words:
#   wdog = the constant window; vpol = Get-HeadPlcResolvedValvePolicy's code; zlo = the deepest allowed commanded count (down negative), the host's own
#   z_max_down_mm times plc.z_pulses_per_mm (a duplicate of the host's limit, enforced by nothing outside this host); zspd, zacc, rspd and racc = the configured
#   plc.motion ceilings (pulses/s and pulses/s^2), which the PLC checks against its CAP words at ARM.
function Get-HeadPlcArmConfig($plcCfg, $zMaxDownMm, [int]$policyCode, [long]$wdogMs) {
    $ppm = Get-HeadPropertyValue $plcCfg 'z_pulses_per_mm'
    if (($null -eq $ppm) -or (-not [regex]::IsMatch([string]$ppm, '^[0-9]+(\.[0-9]+)?$')) -or ([double]$ppm -le 0)) {
        return @{ ok = $false; code = 'head_scale_unset'; why = 'Head PLC scale not set (plc.z_pulses_per_mm); no CFG line is built. Set it in head-backend.json and restart.'; cfg = $null }
    }
    $depth = $null
    if ($null -ne $zMaxDownMm) { try { $depth = [double]$zMaxDownMm } catch { $depth = $null } }
    if (($null -eq $depth) -or [double]::IsNaN($depth) -or ($depth -le 0)) {
        return @{ ok = $false; code = 'head_scale_unset'; why = 'The host Z depth limit (z_max_down_mm) is not set; no CFG line is built.'; cfg = $null }
    }
    $zlo = ConvertTo-HeadPlcCount $depth $ppm
    if (($null -eq $zlo) -or ([long]$zlo -lt -2147483648) -or ([long]$zlo -gt 0)) {
        return @{ ok = $false; code = 'head_scale_unset'; why = 'The Z lower limit (z_max_down_mm times plc.z_pulses_per_mm) is outside the PLC counter; no CFG line is built.'; cfg = $null }
    }
    $mot = Get-HeadPropertyValue $plcCfg 'motion'
    $words = @{}
    foreach ($k in @('z_speed', 'z_accel', 'r_speed', 'r_accel')) {
        $v = Get-HeadPropertyValue $mot $k
        if (($null -eq $v) -or (-not [regex]::IsMatch([string]$v, '^[0-9]{1,10}$')) -or ([long][string]$v -lt 1) -or ([long][string]$v -gt 4294967295)) {
            return @{ ok = $false; code = 'head_plc_window'; why = ('plc.motion.' + $k + ' is missing or is not a whole number from 1 to 4294967295; no CFG line is built.'); cfg = $null }
        }
        $words[$k] = [long][string]$v
    }
    if (($wdogMs -lt 200) -or ($wdogMs -gt 5000)) {
        return @{ ok = $false; code = 'head_plc_window'; why = 'the watchdog window is outside 200 to 5000 ms; no CFG line is built.'; cfg = $null }
    }
    if (($policyCode -ne 0) -and ($policyCode -ne 1)) {
        return @{ ok = $false; code = 'head_backend_refused'; why = 'the vacuum-on-stop policy word is not 0 or 1; no CFG line is built.'; cfg = $null }
    }
    $cfg = @{ wdog = [long]$wdogMs; vpol = [long]$policyCode; zlo = [long]$zlo; zspd = $words['z_speed']; zacc = $words['z_accel']; rspd = $words['r_speed']; racc = $words['r_accel'] }
    return @{ ok = $true; code = ''; why = ''; cfg = $cfg }
}

# The CFG line of one id (section 2.3): CFG id=N wdog= vpol= zlo= zspd= zacc= rspd= racc=, all seven words, in that order. $null for an id below 1 or a config
# that lacks a word or holds a word that is not a whole number, so no builder turns a bad value into a looser line (the sidecar fills no missing word).
function Get-HeadPlcCfgLine([long]$id, $cfg) {
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    if ($id -lt 1) { return $null }
    if ($null -eq $cfg) { return $null }
    $line = 'CFG id=' + $id.ToString($inv)
    foreach ($k in @('wdog', 'vpol', 'zlo', 'zspd', 'zacc', 'rspd', 'racc')) {
        $v = [string]$cfg[$k]
        if (-not [regex]::IsMatch($v, '^-?[0-9]{1,12}$')) { return $null }
        $line = $line + ' ' + $k + '=' + $v
    }
    return $line
}

# Sends one CFG line on the HL1 socket and returns at once, with the ticket in state SUBMITTED and of kind cfg (non-blocking, as Submit-HeadPlcVerb). The sidecar
# answers a CFG line with no SUBMITTED line: its only answers are RES st=DONE (the block write returned), RES st=REFUSED why=write_failed or bad_cfg, and
# RES st=DROPPED why=stop, and none of them passes QUEUED, WRITING or ACKED (section 2.3). Under plc-sim and plc-bench only. Returns @{ ok; code; why; ticket; state }.
function Submit-HeadPlcCfg($cfg = $null) {
    $b = [string]$script:headBackend
    if (($b -cne 'plc-sim') -and ($b -cne 'plc-bench')) {
        return @{ ok = $false; code = 'head_backend_refused'; why = ('head PLC is not wired under ' + $b + ' (plc-sim and plc-bench only)'); ticket = [long]0; state = '' }
    }
    $hl = $script:headLink
    if ($null -eq $hl) { return @{ ok = $false; code = 'head_plc_link_down'; why = 'no_link'; ticket = [long]0; state = 'REFUSED' } }
    if ($null -eq (Get-HeadPlcCfgLine ([long]1) $cfg)) {
        return @{ ok = $false; code = 'head_plc_bad_op'; why = 'the CFG words are not seven whole numbers'; ticket = [long]0; state = 'REFUSED' }
    }
    $hl.nextId = [long]$hl.nextId + 1
    $id = [long]$hl.nextId
    $line = Get-HeadPlcCfgLine $id $cfg
    if ($null -eq $hl.sock) {
        $hl.tickets[[string]$id] = (New-HeadPlcTicket $id 'REFUSED' 'no_link' 'CFG')
        $hl.tickets[[string]$id].kind = 'cfg'
        return @{ ok = $false; code = 'head_plc_link_down'; why = 'no_link'; ticket = $id; state = 'REFUSED' }
    }
    $r = Send-HeadLinkLine $hl.sock $line
    if ($r -ceq 'sent') {
        $tk = (New-HeadPlcTicket $id 'SUBMITTED' '' 'CFG')
        $tk.kind = 'cfg'
        $hl.tickets[[string]$id] = $tk
        return @{ ok = $true; code = 'submitted'; why = ''; ticket = $id; state = 'SUBMITTED' }
    }
    $tkW = (New-HeadPlcTicket $id 'REFUSED' $r 'CFG')
    $tkW.kind = 'cfg'
    $hl.tickets[[string]$id] = $tkW
    [void](Add-HeadPlcTicketRow $hl $id $tkW 'REFUSED' $r)
    $hl.lost = $true
    return @{ ok = $false; code = 'head_plc_refused'; why = [string]$r; ticket = $id; state = 'REFUSED' }
}

# Step 1 of the sequence (section 4.2): the link up and its status fresh, the contract accepted, #3 up, the sidecar running, and the scale, the depth and
# the motion words present, so that no CFG line is built without them. Returns a refusal (ok = false) or @{ ok = true; cfg; policy }. Sends nothing.
function Get-HeadPlcArmPreconditions {
    $hl = $script:headLink
    if (($null -eq $hl) -or ($null -eq $hl.sock)) { return (New-HeadPlcArmResult $false 'head_plc_link_down' 'no head PLC link is started') }
    $problem = [string](Get-HeadPlcProblem ([double](Get-MonoMs)))
    if ($problem -ne '') {
        $i = $problem.IndexOf(':')
        if ($i -gt 0) { return (New-HeadPlcArmResult $false $problem.Substring(0, $i) $problem.Substring($i + 1).Trim()) }
        return (New-HeadPlcArmResult $false 'head_plc_link_down' $problem)
    }
    if ([string]$hl.sup.status -cne 'up') { return (New-HeadPlcArmResult $false 'head_plc_link_down' ('the head PLC sidecar is not running (supervisor: ' + [string]$hl.sup.status + ')')) }
    if (-not (Get-HeadPlcStopLegUp)) {
        return (New-HeadPlcArmResult $false 'head_plc_stop_leg_down' 'the head PLC stop connection (#3) is down, so a stop could not reach the head and the machine was not armed')
    }
    $vp = Get-HeadPlcResolvedValvePolicy
    if (-not $vp.ok) { return (New-HeadPlcArmResult $false 'head_backend_refused' ([string]$vp.why)) }
    $depth = $null
    if ($null -ne $headCfg) { $depth = $headCfg.z_max_down_mm }
    # Step S11d (section 1.1): CFG_Z_LIMIT_LO is built from the host's in-memory z_max_down_mm, narrowed by plc.z_max_down_mm when that key is a positive number.
    # A key that is set to anything else is a refusal. A host depth that is not set falls through to Get-HeadPlcArmConfig's own refusal, as before.
    $zl = Get-HeadPlcZLimitDepth $script:headPlcCfg $depth
    if ($zl.ok) { $depth = $zl.depth } elseif ([bool]$zl.bad_key) { return (New-HeadPlcArmResult $false 'head_scale_unset' ([string]$zl.why)) }
    $conf = Get-HeadPlcArmConfig $script:headPlcCfg $depth ([int]$vp.code) ([long]$script:HeadPlcCfgWdogMs)
    if (-not $conf.ok) { return (New-HeadPlcArmResult $false ([string]$conf.code) ([string]$conf.why)) }
    return @{ ok = $true; code = ''; why = ''; stopped = $false; cfg = $conf.cfg; policy = [string]$vp.name }
}

# Submits one op of the sequence, unless a stop has moved the generation since the caller took it: then nothing is written and $null comes back (the caller
# ends the sequence as stopped). Otherwise the answer of Submit-HeadPlcOp.
function Submit-HeadPlcArmOp($op, [long]$gen) {
    if ([long]$script:headLink.stopGen -ne $gen) { return $null }
    return (Submit-HeadPlcOp $op)
}

# Waits for one ticket of the sequence to reach DONE or to end, serving the stop. Returns @{ how; state; why; ticket }: how is the wait's ('ok', 'timeout',
# 'stopped' or 'link'), state and why are the ticket's, and ticket is the table's record or $null.
function Wait-HeadPlcArmTicket([long]$id, [long]$gen) {
    $how = Wait-HeadPlcArm { Test-HeadPlcTicketReached $id 'DONE' } $script:HeadPlcArmTicketMs $gen
    $t = $null
    if ($null -ne $script:headLink) { $t = $script:headLink.tickets[[string]$id] }
    $state = ''
    $why = ''
    if ($null -ne $t) { $state = [string]$t.state; $why = [string]$t.why }
    return @{ how = $how; state = $state; why = $why; ticket = $t }
}

# The refusal for a finished wait on one ticket, or $null when the ticket is DONE. what = the command's name for the text.
function Get-HeadPlcArmTicketRefusal([string]$what, $w) {
    if ([string]$w.how -ceq 'stopped') { return (New-HeadPlcArmStopped ('waiting for ' + $what)) }
    if ([string]$w.how -ceq 'link') { return (New-HeadPlcArmResult $false 'head_plc_link_down' ('the head PLC link was lost while waiting for ' + $what)) }
    if ([string]$w.state -ceq 'DONE') { return $null }
    if ([string]$w.how -ceq 'timeout') {
        return (New-HeadPlcArmResult $false 'head_plc_not_armed' ($what + ' did not finish within ' + [string]$script:HeadPlcArmTicketMs + ' ms (last state ' + [string]$w.state + ')'))
    }
    if ([string]$w.state -ceq 'DROPPED') { return (New-HeadPlcArmResult $false 'head_plc_not_armed' ($what + ' was dropped by the sidecar: a stop moved its generation')) }
    if ([string]$w.state -ceq 'EXPIRED') { return (New-HeadPlcArmResult $false 'head_plc_not_armed' ($what + ' expired in the sidecar queue before it was written')) }
    if ([string]$w.state -ceq 'LOST') { return (New-HeadPlcArmResult $false 'head_plc_not_armed' ($what + ' was lost: its outcome is unknown. Press Reset')) }
    return (Get-HeadPlcArmWhyRefusal $what ([string]$w.why))
}

# A refusal made by Submit-HeadPlcOp, Submit-HeadPlcVerb or Submit-HeadPlcCfg (nothing was written, or the socket refused it), as a result of the sequence.
function Get-HeadPlcArmSubmitRefusal([string]$what, $sub) {
    if ([string]$sub.code -ceq 'head_plc_link_down') { return (New-HeadPlcArmResult $false 'head_plc_link_down' ($what + ' was not sent: the head PLC link is down')) }
    return (New-HeadPlcArmResult $false 'head_plc_not_armed' ($what + ' was not sent: ' + [string]$sub.code + ' (' + [string]$sub.why + ')'))
}

# Waits until a status that arrived after the given time is fresh, and returns its fields; $null with the wait's outcome in $how. Serves the stop.
function Wait-HeadPlcArmStatusAfter([double]$afterMs, [long]$gen) {
    $hl = $script:headLink
    $how = Wait-HeadPlcArm { ($null -ne $hl.st) -and ([double]$hl.st.recvMs -gt $afterMs) -and ($null -ne (Get-HeadPlcFreshFields)) } $script:HeadPlcArmStatusMs $gen
    return @{ how = $how; fields = $(if ($how -ceq 'ok') { Get-HeadPlcFreshFields } else { $null }) }
}

# Records the BOOT_COUNT the operator confirmed as the acknowledged one (section 4.1): head_needs_reset for the boot_count cause clears only when this equals
# the BOOT_COUNT of the newest status. Called after the sidecar has answered ACKRESTART, and nowhere else.
function Set-HeadPlcBootAck([long]$boot) {
    $script:headPlcBootAck = [long]$boot
}

# The sentence that tells the operator what became of the stop the sequence fired once ARM had been sent, chosen from the fire's own outcome (combined review fix,
# r1 item 8). The three read-back refusals used to end with a fixed "The PLC was sent a stop" whether or not the write left this PC. SENT: it left this PC (its verdict
# will not be reported here, and an acknowledgement would show only that the PLC latched it); COALESCED: it is queued on the stop connection; anything else, a fire that gave no
# answer included: it did NOT leave this PC, the PLC may still be armed, and the E-stop is the stop that is known to work. A text only: it sends nothing.
# Regression review fix (rank 13): these two sentences used to say "its verdict is pending". The fire of Complete-HeadPlcArmFailure (Invoke-HeadPlcStopFire) sets neither $script:lastStop
# nor a stop.legs row, so Update-HeadPlcStopVerdict has no head_seq to match and no verdict is ever read for it: nothing would arrive. The sentence now says so (the repair the review
# allowed; the fire is not recorded as a stop here). The operator is told the stop's fate only by this sentence, and by the PLC itself, and the E-stop remains the stop that is known to work.
# WARNING: not a safety function. The E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; there is no external device
# monitoring (EDM) and no guard interlock; the head leg of a software stop reaches no device today.
function Get-HeadPlcArmStopSentence($fire) {
    $o = ''
    if ($null -ne $fire) { try { $o = [string]$fire.outcome } catch { $o = '' } }
    if ($o -ceq 'SENT') { return 'The PLC was sent a stop (its verdict will not be reported here, and an acknowledgement would show only that the PLC latched it)' }
    if ($o -ceq 'COALESCED') { return 'A stop for the PLC is queued on the stop connection (its verdict will not be reported here)' }
    return 'The stop did NOT leave this PC: the PLC may still be armed, and the E-stop is the stop that is known to work'
}

# A refusal of the sequence after ARM has been sent and its outcome is not known to be "nothing armed" (combined review fix, r1 items 4 and 8): the stop leg is
# fired (Invoke-HeadPlcStopFire also moves the server's stop generation past the arm generation, so the beat stops even on a process that has never armed), and the
# text says what became of that stop. A result that already records a served stop is returned as it is: that stop fired. Before this the three exits that were not the
# read-back (the ticket not DONE, the wait for ARMED, the catch-all) returned a bare refusal, and the server's heartbeat went on to a PLC that might be ARMED.
# Regression review fix (new-gates-02, English half): the refusal also records that ARM was sent (armSent) and, where its code was one of the three that mean "nothing was armed
# / nothing was sent" (head_plc_not_armed, head_plc_link_down, head_plc_stop_leg_down), carries head_plc_arm_unconfirmed instead, so the page does not show those codes' Persian
# (not armed / nothing sent) for a PLC that may be ARMED. head_plc_config_mismatch and valve_policy_mismatch keep their codes. The page has no Persian text for the new code yet
# (it waits for the owner's native review); until it has, the page shows its generic arm text and the English. A text and a code only: no write, no stop and no step changes.
function Complete-HeadPlcArmFailure($res, [string]$src) {
    if ([bool]$res.stopped) { return $res }
    $res.armSent = $true
    if (@('head_plc_not_armed', 'head_plc_link_down', 'head_plc_stop_leg_down') -ccontains [string]$res.code) { $res.code = 'head_plc_arm_unconfirmed' }
    $fire = $null
    try { $fire = Invoke-HeadPlcStopFire $src } catch { $fire = $null }
    $res.why = [string]$res.why + '. ' + (Get-HeadPlcArmStopSentence $fire)
    return $res
}

# The sequence (section 4.2). $call is the Reset route's answers (Get-HeadPlcArmAnswers) or $null for the ARM button. Returns @{ ok; code; why; stopped }.
# Under plc-sim and plc-bench only. The Reset window is closed in the finally on every path (departure 3 of step S11c), except after a success of the Reset
# route, which leaves it open for Invoke-HeadInitPlc (step S11d; that function and the request loop close it).
function Invoke-HeadPlcArm($call = $null) {
    $b = [string]$script:headBackend
    if (($b -cne 'plc-sim') -and ($b -cne 'plc-bench')) {
        return (New-HeadPlcArmResult $false 'head_backend_refused' ('head backend is ' + $b + ': the head PLC arm sequence runs under plc-sim and plc-bench only'))
    }
    $hl = $script:headLink
    $ans = Get-HeadPlcArmAnswers $call
    $fromReset = ([string]$ans.source -ceq 'reset')
    $windowOpened = $false
    $keepOpen = $false
    # Whether ARM has been written to the sidecar: from then on a refusal that is not a served stop or a definite "the PLC refused it" fires the stop (r1 item 4).
    $armSubmitted = $false
    try {
        # Step 1: the preconditions.
        $pre = Get-HeadPlcArmPreconditions
        if (-not $pre.ok) { return $pre }
        $cfg = $pre.cfg
        $gen = [long]$hl.stopGen
        # Step 2: the Reset window, before any CLEAR_FAULT: from here HOST_HB beats while the PLC is still latched.
        Set-HeadPlcResetWindow $true
        $windowOpened = $true
        # Step 3: the beat reaches the PLC and no accepted move is in flight, bounded and serving the stop. Only a status that arrived after the window opened
        # counts (departure 8 of step S11c): one taken before it would say what the PLC heard before the beat started.
        $winAt = [double](Get-MonoMs)
        $obs = @{ hb = [long]-1; aw = [long]-1; busy = [long]-1; seen = $false }
        $w3 = Wait-HeadPlcArm {
            $fresh = Get-HeadPlcFreshFields
            if ($null -eq $fresh) { return $false }
            if (([double]$hl.st.recvMs) -le $winAt) { return $false }
            $obs.seen = $true
            $obs.hb = Get-HeadPlcNumField $fresh 'hb_age'
            $obs.aw = Get-HeadPlcNumField $fresh 'awdog'
            $obs.busy = Get-HeadPlcNumField $fresh 'busy'
            return (($obs.hb -ge 0) -and ($obs.aw -gt 0) -and ($obs.hb -lt $obs.aw) -and ($obs.busy -eq 0))
        } $script:HeadPlcArmHbWaitMs $gen
        if ($w3 -ceq 'stopped') { return (New-HeadPlcArmStopped 'waiting for the heartbeat to reach the PLC') }
        if ($w3 -ceq 'link') { return (New-HeadPlcArmResult $false 'head_plc_link_down' 'the head PLC link was lost while waiting for the heartbeat') }
        if ($w3 -ceq 'timeout') {
            if (-not $obs.seen) { return (New-HeadPlcArmResult $false 'head_plc_link_down' 'the head PLC sent no fresh status within 2 s') }
            if ($obs.aw -lt 0) { return (New-HeadPlcArmResult $false 'head_plc_not_armed' 'the status line carries no awdog word (ACTIVE_WDOG_MS), so the beat cannot be checked; the sidecar is older than this software') }
            if (($obs.hb -lt 0) -or ($obs.hb -ge $obs.aw)) {
                return (New-HeadPlcArmResult $false 'head_plc_hb_not_reaching' ('HOST_HB_AGE reads ' + [string]$obs.hb + ' ms against a watchdog window of ' + [string]$obs.aw + ' ms after 2 s with the Reset window open'))
            }
            return (New-HeadPlcArmResult $false 'head_plc_busy_after_abort' ('the busy mask still reads ' + [string]$obs.busy + ' after 2 s: an accepted move is still in flight'))
        }
        # Step 4: STOP_EPOCH from that fresh status.
        $f4 = Get-HeadPlcFreshFields
        if ($null -eq $f4) { return (New-HeadPlcArmResult $false 'head_plc_link_down' 'the head PLC status went stale before STOP_EPOCH was read') }
        $e = Get-HeadPlcNumField $f4 'epoch'
        if ($e -lt 0) { return (New-HeadPlcArmResult $false 'head_plc_not_armed' 'the status carries no readable STOP_EPOCH') }
        if ([string]$f4['state'] -ceq 'ARMED') {
            return (New-HeadPlcArmResult $false 'head_plc_not_armed' 'the head PLC already reports ARMED, so ARM would be refused ALREADY_ARMED: press Disarm, then arm again')
        }
        # Step 5: resolve and acknowledge, before any CLEAR_FAULT. A lost SEQ or an unconfirmed command comes first, then a PLC restart, then a latched FAULT.
        $fi = Get-HeadPlcArmFindings $hl $script:headPlcBootAck
        if ($fi.unresolved) {
            $what5 = 'Head PLC command seq ' + [string]$fi.seq + ' (' + [string]$fi.op + ') was never confirmed, and it may already have run'
            if ($fi.unknown) { $what5 = 'The sidecar refused a command as unresolved and has reported no command since, so no SEQ can be named' }
            if (-not $fromReset) {
                return (New-HeadPlcArmResult $false 'head_plc_unresolved_command' ($what5 + '. Press Reset (press Disarm first if the machine is armed) and confirm the command'))
            }
            if ($fi.unknown) {
                return (New-HeadPlcArmResult $false 'head_plc_unresolved_command' ($what5 + '. Reset cannot clear it until the sidecar reports it. Press Reset again in a moment'))
            }
            if ([string]$ans.stale_ack -cne [string]$fi.seq) {
                return (New-HeadPlcArmResult $false 'head_plc_unresolved_command' ($what5 + '. The confirmation names seq ' + $(if ([string]$ans.stale_ack -ceq '') { 'none' } else { [string]$ans.stale_ack }) + ', not seq ' + [string]$fi.seq + '. Press Reset and confirm the command shown'))
            }
            # The Reset route, confirmed: stop first (reason resolve_stale), then STOPACK, then RESOLVE (pending decision 22, option A).
            $fire = Invoke-HeadPlcStopFire 'resolve_stale'
            $gen = [long]$hl.stopGen
            $fireAt = [double](Get-MonoMs)
            if ([string]$fire.outcome -ceq 'NOT_SENT') {
                return (New-HeadPlcArmResult $false 'head_plc_unresolved_command' ($what5 + '. The stop that the resolve needs first could not be sent: ' + [string]$fire.why))
            }
            $fireSeq = [int]$fire.seq
            $vObs = @{ at = [double]-1 }
            $wv = Wait-HeadPlcArm {
                if (-not (Get-HeadPlcFireVerdict $fireSeq).done) { return $false }
                if ($vObs.at -lt 0) { $vObs.at = [double](Get-MonoMs) }
                return (($null -ne $hl.st) -and ([double]$hl.st.recvMs -gt [double]$vObs.at) -and ($null -ne (Get-HeadPlcFreshFields)))
            } $script:HeadPlcArmVerdictMs $gen
            if ($wv -ceq 'stopped') { return (New-HeadPlcArmStopped 'waiting for the stop leg''s verdict') }
            if ($wv -ceq 'link') { return (New-HeadPlcArmResult $false 'head_plc_link_down' 'the head PLC link was lost while waiting for the stop leg''s verdict') }
            $verdict = Get-HeadPlcFireVerdict $fireSeq
            if (($wv -ceq 'timeout') -or ([string]$verdict.verdict -cne 'ACKNOWLEDGED')) {
                return (New-HeadPlcArmResult $false 'head_plc_unresolved_command' ($what5 + '. The stop sent for the resolve was not acknowledged by the PLC (verdict ' + $(if ([string]$verdict.verdict -ceq '') { 'not received' } else { [string]$verdict.verdict }) + '), so the command cannot be resolved'))
            }
            $sa = [string](Send-HeadPlcStopAck $fireSeq)
            if ($sa -cne 'sent') {
                return (New-HeadPlcArmResult $false 'head_plc_unresolved_command' ($what5 + '. The stop acknowledgement could not be sent to the sidecar (' + $sa + ')'))
            }
            if ([long]$hl.stopGen -ne $gen) { return (New-HeadPlcArmStopped 'before RESOLVE') }
            $rsub = Submit-HeadPlcVerb @{ verb = 'RESOLVE'; seq = [long]$fi.seq }
            if (-not $rsub.ok) { return (Get-HeadPlcArmSubmitRefusal 'RESOLVE' $rsub) }
            $rw = Wait-HeadPlcArmTicket ([long]$rsub.ticket) $gen
            $rr = Get-HeadPlcArmTicketRefusal 'RESOLVE' $rw
            if ($null -ne $rr) {
                if ($rr.stopped -or ($rr.code -ceq 'head_plc_link_down')) { return $rr }
                $rwhy = [string]$rw.why
                if ($rwhy -ceq '') { $rwhy = [string]$rw.state }
                return (New-HeadPlcArmResult $false 'head_plc_unresolved_command' ($what5 + '. RESOLVE was refused (' + $rwhy + ')' + $(if ($rwhy -ceq 'not_consumed') { ': the PLC has not consumed that SEQ yet. Press Reset again in a moment' } else { '' })))
            }
            $sw = Wait-HeadPlcArmStatusAfter ([double](Get-MonoMs)) $gen
            if ([string]$sw.how -ceq 'stopped') { return (New-HeadPlcArmStopped 'reading STOP_EPOCH after the resolve') }
            if ($null -eq $sw.fields) { return (New-HeadPlcArmResult $false 'head_plc_link_down' 'the head PLC sent no fresh status after the resolve') }
            $e = Get-HeadPlcNumField $sw.fields 'epoch'
            $fi = Get-HeadPlcArmFindings $hl $script:headPlcBootAck
        }
        if ($fi.restart) {
            $what5r = 'Head PLC restarted (BOOT_COUNT ' + [string]$fi.ack + ' to ' + [string]$fi.boot + '): every Z count is unknown and held parts are presumed dropped'
            if (-not $fromReset) {
                return (New-HeadPlcArmResult $false 'head_plc_restart_unacknowledged' ($what5r + '. Press Reset and confirm the restart in its dialog'))
            }
            if ([string]$ans.restart_ack -cne [string]$fi.boot) {
                return (New-HeadPlcArmResult $false 'head_plc_restart_unacknowledged' ($what5r + '. The confirmation names BOOT_COUNT ' + $(if ([string]$ans.restart_ack -ceq '') { 'none' } else { [string]$ans.restart_ack }) + ', not ' + [string]$fi.boot + '. Press Reset and confirm the restart shown'))
            }
            if ([long]$hl.stopGen -ne $gen) { return (New-HeadPlcArmStopped 'before ACKRESTART') }
            $asub = Submit-HeadPlcVerb @{ verb = 'ACKRESTART'; boot = [long]$fi.boot }
            if (-not $asub.ok) { return (Get-HeadPlcArmSubmitRefusal 'ACKRESTART' $asub) }
            $aw = Wait-HeadPlcArmTicket ([long]$asub.ticket) $gen
            $ar = Get-HeadPlcArmTicketRefusal 'ACKRESTART' $aw
            if ($null -ne $ar) {
                if ($ar.stopped -or ($ar.code -ceq 'head_plc_link_down')) { return $ar }
                return (New-HeadPlcArmResult $false 'head_plc_restart_unacknowledged' ($what5r + '. ACKRESTART was refused (' + [string]$aw.why + '). Press Reset and confirm the restart shown'))
            }
            Set-HeadPlcBootAck ([long]$fi.boot)
        }
        if ($fi.fault) {
            $faultText = 'Head PLC reports a latched fault (' + (Get-HeadPlcFaultWords $fi) + ')'
            # The ARM button never clears a FAULT (reset is not fault-clear). Only the Reset route's fault_seen, naming the fault ST shows now, goes on.
            if (-not $fromReset) { return (New-HeadPlcArmResult $false 'head_plc_not_armed' ($faultText + '. Press Reset to clear it: the ARM button never clears a fault')) }
            if ([string]$ans.fault_seen -cne [string][long]$fi.fcode) {
                return (New-HeadPlcArmResult $false 'head_plc_not_armed' ($faultText + '. The confirmation names fault code ' + $(if ([string]$ans.fault_seen -ceq '') { 'none' } else { [string]$ans.fault_seen }) + ', not ' + [string]$fi.fcode + '. Press Reset and read the fault shown'))
            }
        }
        # Step 6: CLEAR_FAULT(e), accepted; one retry when the epoch moved (NOT_RESET).
        $cleared = $false
        for ($attempt = 1; $attempt -le 2; $attempt++) {
            $csub = Submit-HeadPlcArmOp @{ op = 'CLEAR_FAULT'; epoch = $e } $gen
            if ($null -eq $csub) { return (New-HeadPlcArmStopped 'before CLEAR_FAULT') }
            if (-not $csub.ok) { return (Get-HeadPlcArmSubmitRefusal 'CLEAR_FAULT' $csub) }
            $cw = Wait-HeadPlcArmTicket ([long]$csub.ticket) $gen
            $cr = Get-HeadPlcArmTicketRefusal 'CLEAR_FAULT' $cw
            if ($null -eq $cr) { $cleared = $true; break }
            if (([string]$cw.state -ceq 'REFUSED') -and ([string]$cw.why -ceq 'not_reset')) {
                if ($attempt -ge 2) { return (New-HeadPlcArmResult $false 'head_plc_not_armed' 'CLEAR_FAULT was refused NOT_RESET twice: a stop event keeps moving STOP_EPOCH') }
                $rs = Wait-HeadPlcArmStatusAfter ([double](Get-MonoMs)) $gen
                if ([string]$rs.how -ceq 'stopped') { return (New-HeadPlcArmStopped 're-reading STOP_EPOCH') }
                if ($null -eq $rs.fields) { return (New-HeadPlcArmResult $false 'head_plc_link_down' 'the head PLC sent no fresh status to re-read STOP_EPOCH') }
                $e = Get-HeadPlcNumField $rs.fields 'epoch'
                continue
            }
            return $cr
        }
        if (-not $cleared) { return (New-HeadPlcArmResult $false 'head_plc_not_armed' 'CLEAR_FAULT was not accepted') }
        $csq = [long]$cw.ticket.seq
        $w6 = Wait-HeadPlcArm {
            $fr = Get-HeadPlcFreshFields
            if ($null -eq $fr) { return $false }
            return (([string]$fr['state'] -ceq 'IDLE') -and ((Get-HeadPlcNumField $fr 'ack_seq') -eq $csq))
        } $script:HeadPlcArmStatusMs $gen
        if ($w6 -ceq 'stopped') { return (New-HeadPlcArmStopped 'waiting for the latch to clear') }
        if ($w6 -ceq 'link') { return (New-HeadPlcArmResult $false 'head_plc_link_down' 'the head PLC link was lost while waiting for the latch to clear') }
        if ($w6 -ceq 'timeout') {
            $f6 = Get-HeadPlcFreshFields
            $s6 = 'no fresh status'
            if ($null -ne $f6) { $s6 = 'state ' + [string]$f6['state'] }
            return (New-HeadPlcArmResult $false 'head_plc_not_armed' ('CLEAR_FAULT was accepted but the status does not show the latch cleared (' + $s6 + ')'))
        }
        # Step 7: the config block write. No ARM unless the link worker reports that the block write returned.
        if ([long]$hl.stopGen -ne $gen) { return (New-HeadPlcArmStopped 'before the config write') }
        $gsub = Submit-HeadPlcCfg $cfg
        if (-not $gsub.ok) { return (Get-HeadPlcArmSubmitRefusal 'the config write' $gsub) }
        $gw = Wait-HeadPlcArmTicket ([long]$gsub.ticket) $gen
        $gr = Get-HeadPlcArmTicketRefusal 'the config write' $gw
        if ($null -ne $gr) {
            if ($gr.stopped -or ($gr.code -ceq 'head_plc_link_down')) { return $gr }
            return (New-HeadPlcArmResult $false 'head_plc_not_armed' ('the config write did not return (' + $(if ([string]$gw.why -ceq '') { [string]$gw.state } else { [string]$gw.why }) + '), so ARM was not sent: the words may have landed in full, in part or not at all'))
        }
        # Step 8: ARM, accepted and shown ARMED by the status. armgen = stopgen is recorded only then.
        # Combined review fix (r1 item 30): the stop connection is asked about once more immediately before ARM is sent (the same Get-HeadPlcStopLegUp as step 1, run
        # again: the config write and the waits above can take seconds), and a #3 that has gone down since refuses the sequence with ARM unsent.
        $legBeforeArm = [bool](Get-HeadPlcStopLegUp)
        if (-not $legBeforeArm) {
            return (New-HeadPlcArmResult $false 'head_plc_stop_leg_down' 'the head PLC stop connection (#3) went down before ARM was sent, so ARM was not sent and nothing was armed')
        }
        $rsub8 = Submit-HeadPlcArmOp @{ op = 'ARM' } $gen
        if ($null -eq $rsub8) { return (New-HeadPlcArmStopped 'before ARM') }
        if (-not $rsub8.ok) { return (Get-HeadPlcArmSubmitRefusal 'ARM' $rsub8) }
        $armSubmitted = $true
        $mw = Wait-HeadPlcArmTicket ([long]$rsub8.ticket) $gen
        $mr = Get-HeadPlcArmTicketRefusal 'ARM' $mw
        if ($null -ne $mr) {
            # Item 18 (headplc-inflight-01): a stop served while this wait ran gives New-HeadPlcArmStopped (how = stopped), which is returned below as it is: armSent stays $false and the route
            # says "nothing armed", although ARM was written. Not changed here; the question is the owner's (see New-HeadPlcArmResult).
            # Combined review fix (r1 item 4): an ARM that was never answered, was lost, or whose link went down may have been written and may have taken effect, so the
            # stop is fired. A ticket the PLC or the sidecar REFUSED, EXPIRED or DROPPED was not executed: nothing is armed and the refusal stands as it was.
            if (([string]$mw.how -ceq 'timeout') -or ([string]$mw.how -ceq 'link') -or ([string]$mw.state -ceq 'LOST')) { return (Complete-HeadPlcArmFailure $mr 'arm_unconfirmed') }
            return $mr
        }
        $asq = [long]$mw.ticket.seq
        $w8 = Wait-HeadPlcArm {
            $fr = Get-HeadPlcFreshFields
            if ($null -eq $fr) { return $false }
            return (([string]$fr['state'] -ceq 'ARMED') -and ((Get-HeadPlcNumField $fr 'ack_seq') -eq $asq))
        } $script:HeadPlcArmStatusMs $gen
        # Item 18 (headplc-inflight-01): this served-stop exit is after ARM was written too, and it too keeps armSent $false and the "nothing armed" wrapper (see New-HeadPlcArmResult).
        if ($w8 -ceq 'stopped') { return (New-HeadPlcArmStopped 'waiting for ARMED') }
        if ($w8 -ceq 'link') { return (Complete-HeadPlcArmFailure (New-HeadPlcArmResult $false 'head_plc_link_down' 'the head PLC link was lost while waiting for ARMED') 'arm_unconfirmed') }
        if ($w8 -ceq 'timeout') {
            $f8 = Get-HeadPlcFreshFields
            $s8 = 'no fresh status'
            if ($null -ne $f8) { $s8 = 'state ' + [string]$f8['state'] }
            return (Complete-HeadPlcArmFailure (New-HeadPlcArmResult $false 'head_plc_not_armed' ('ARM was accepted but the status does not show ARMED (' + $s8 + ')')) 'arm_unconfirmed')
        }
        # Combined review fix (r1 item 30): and once more now that ARMED is seen. A #3 that is down here means a stop could not reach the head, so the PLC that was just
        # armed is stopped the one way left (the stop is fired, and moves the stop generation, so the beat stops) and the sequence is refused.
        $legAfterArm = [bool](Get-HeadPlcStopLegUp)
        if (-not $legAfterArm) {
            return (Complete-HeadPlcArmFailure (New-HeadPlcArmResult $false 'head_plc_stop_leg_down' 'the head PLC stop connection (#3) went down while ARM was being confirmed, so a stop could not reach the head') 'arm_leg_down')
        }
        $hl.armGen = $gen
        # Step 9: read back the two words ARM latched. A mismatch fires the stop leg (STOP_REQ on #3) and refuses.
        $f9 = Get-HeadPlcFreshFields
        # Combined review fix (r1 item 8): the three refusals below keep the fire's result and say what became of it (Get-HeadPlcArmStopSentence), instead of the fixed
        # sentence "The PLC was sent a stop" whether or not the write left this PC.
        if ($null -eq $f9) {
            return (Complete-HeadPlcArmFailure (New-HeadPlcArmResult $false 'head_plc_config_mismatch' 'no fresh status was left to read ACTIVE_WDOG_MS back after ARM') 'arm_readback')
        }
        $awRead = Get-HeadPlcNumField $f9 'awdog'
        if ($awRead -ne [long]$cfg.wdog) {
            return (Complete-HeadPlcArmFailure (New-HeadPlcArmResult $false 'head_plc_config_mismatch' ('ACTIVE_WDOG_MS reads ' + [string]$awRead + ' after ARM but ' + [string]$cfg.wdog + ' was sent')) 'arm_readback')
        }
        $rb = Test-HeadPlcValvePolicyReadback $hl ([string]$pre.policy) ([double](Get-MonoMs))
        if (-not $rb.ok) {
            return (Complete-HeadPlcArmFailure (New-HeadPlcArmResult $false 'valve_policy_mismatch' ([string]$rb.why)) 'arm_readback')
        }
        $script:headPlcLastArmedPolicy = [long]$rb.read
        # Step 10: the Reset window closes in the finally below, except after a success of the Reset route: that call leaves it open for the init sequence
        # (step S11d, section 4.2 step 10), and Invoke-HeadInitPlc closes it in its own finally. The request loop closes it after its batch if it is still
        # open, and the sidecar caps it at 60 s. Every refusal and every stop above this line closes it here, as before.
        if ($fromReset) { $keepOpen = $true }
        return @{ ok = $true; code = ''; why = ''; stopped = $false; epoch = $e; armgen = $gen }
    } catch {
        $errRes = New-HeadPlcArmResult $false 'head_plc_not_armed' ('the arm sequence stopped on an error: ' + $_.Exception.Message)
        # Combined review fix (r1 item 4): an error after ARM was sent leaves a PLC that may be ARMED, so the stop is fired (a throw before ARM was sent fires nothing).
        if ($armSubmitted) { try { $errRes = Complete-HeadPlcArmFailure $errRes 'arm_error' } catch { } }
        return $errRes
    } finally {
        if ($windowOpened -and (-not $keepOpen)) { try { Set-HeadPlcResetWindow $false } catch { } }
    }
}

# ------------------------------------------------------------ the head PLC reset (step S11d, docs/HEAD-BACKEND.md sections 4.2 second half, 4.3, 4.4)
#
# Invoke-HeadInitPlc is the second half of the Reset under a head PLC: after Invoke-HeadPlcArm has armed the PLC, it raises the nozzles whose count is
# valid by one MOVE_ABS to 0, takes the operator's declarations (SET_COUNT 0 for a ticked nozzle whose count is not valid, a host-side look for the parked
# nozzles 5 and 7), clears the valves with one masked VALVE_SET, closes the Reset window, and returns the nozzles still unknown as `undeclared`. The routes
# stop before any gantry MOVE when `undeclared` is not empty. It synthesises no head report. It sends to the sidecar's loopback HL1 socket only (REQ, LEASE).
# Under plc-sim and plc-bench only. Decision 15 and decision 17 are option A, decided.
#
# WARNING: not a safety function. Every refusal here is host software, and that software may itself have failed; a refusal stops one sequence and stops no
# device. A SET_COUNT 0 is a person's word: the PLC takes it as the zero, and nothing measures that the nozzle is at its top (residual 13). The auto-raise is a
# commanded count and not a measurement (residual 9; the Z axes are open loop): a lift that is lower than its count says is believed at 0 when it is not. A
# suspect nozzle (residual 10) is treated as known until the E-stop proxy exists (step S11e). The parked nozzles 5 and 7 are declared by a person's look
# (residual 12). The standing residuals of docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel and needs a person, and it is the only stop known to
# reach all three controllers; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking
# (Y1 against Y2) is undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven; residual 8 (a stop accepted by two of
# three controllers) is open. The bounds below are GUESSES, as the arm sequence's are, and none was measured.
# [Superseded in place by step S11e, for the sentence "A suspect nozzle (residual 10) is treated as known until the E-stop proxy exists (step S11e)": the suspect
# state exists. A suspect nozzle is not raised by count and is not taken as known; the Reset lists it undeclared, and a tick on it sends SET_COUNT 0 although its
# COUNT_VALID is set, then clears the mark once the status shows a valid count of 0 and the sidecar no longer reports the nozzle suspect. A tick that is refused or
# not confirmed clears nothing. Residual 10 is narrowed by this and not closed. WARNING: not a safety function; the standing residuals above hold.]

# The margin of the auto-raise DONE bound (section 2.5), in ms. Chosen by step S11d, pending the T-tests that measure run-on (T8, T15). The path from a write
# to a DONE the host can read is about 1150 ms in the worst case (ack wait 250 ms with two resends = 750, one status poll 100, the 300 ms staleness bound),
# and the other 850 ms are for a ramp end and run-on, which are not measured.
$script:HeadPlcInitMarginMs = 2000
$script:HeadPlcInitCmdMs = 3000          # SET_COUNT and VALVE_SET: one ticket, from submit to DONE or ACKED
$script:HeadPlcInitReadMs = 1000         # a status that shows the effect of an accepted command
$script:HeadPlcInitMaxMs = 120000        # no wait of this sequence is longer
# The Reset route's answers for the one Invoke-HeadInit call that follows, stamped with the request number, or $null (section 4.3).
$script:headPlcInitCall = $null
# BOOT_COUNT of the status read when the Reset declared the parked pair; -1 when nothing declared it. Only a declaration made here is tracked and cleared.
$script:headPlcR8DeclBoot = [long]-1

# The depth CFG_Z_LIMIT_LO is built from (section 1.1): the host's in-memory z_max_down_mm, or, when plc.z_max_down_mm is a positive number, the smaller of
# the two (the key can only narrow the bound). A set value that is not a positive number is a refusal, never a fall-back to the host's number.
# Returns @{ ok; depth; why; source; bad_key } where source is 'host' or 'plc' and bad_key is true when the plc key was set to something else. Pure.
function Get-HeadPlcZLimitDepth($plcCfg, $hostDepthMm) {
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $hd = $null
    if ($null -ne $hostDepthMm) { try { $hd = [double]$hostDepthMm } catch { $hd = $null } }
    if (($null -eq $hd) -or [double]::IsNaN($hd) -or ($hd -le 0)) {
        return @{ ok = $false; depth = $null; why = 'The host Z depth limit (z_max_down_mm) is not set; no CFG line is built.'; source = ''; bad_key = $false }
    }
    $pv = Get-HeadPropertyValue $plcCfg 'z_max_down_mm'
    if ($null -eq $pv) { return @{ ok = $true; depth = $hd; why = ''; source = 'host'; bad_key = $false } }
    $txt = [string]$pv
    if (($pv -is [bool]) -or (-not [regex]::IsMatch($txt, '^[0-9]+(\.[0-9]+)?$'))) {
        return @{ ok = $false; depth = $null; why = 'plc.z_max_down_mm is set but is not a positive number; no CFG line is built. Set a positive number of mm, or null, in head-backend.json and restart.'; source = ''; bad_key = $true }
    }
    $pd = [double]::Parse($txt, $inv)
    if ($pd -le 0) {
        return @{ ok = $false; depth = $null; why = 'plc.z_max_down_mm is set but is not a positive number; no CFG line is built. Set a positive number of mm, or null, in head-backend.json and restart.'; source = ''; bad_key = $true }
    }
    if ($pd -lt $hd) { return @{ ok = $true; depth = $pd; why = ''; source = 'plc'; bad_key = $false } }
    return @{ ok = $true; depth = $hd; why = ''; source = 'host'; bad_key = $false }
}

# The parked nozzles' declaration (decision 17, option A) is cleared when the PLC's BOOT_COUNT is not the one it was given under, and when the link is lost.
# Only a declaration made by the Reset (headPlcR8DeclBoot set) is tracked here. The E-stop proxy event is the third trigger of section 3.4 and is step S11e.
# Called by the lease path. Returns true when it cleared the flag. Pure apart from the flag.
# [Written in place by step S11e: the E-stop proxy event is the third trigger. Note-HeadPlcEStopEvent clears the declaration at the event, not here.]
function Update-HeadPlcR8Declared($hl) {
    if (-not [bool]$script:headPlcR8Declared) { return $false }
    if ([long]$script:headPlcR8DeclBoot -lt 0) { return $false }
    $clear = $false
    if ($null -eq $hl) { $clear = $true }
    elseif ([bool]$hl.lost -or (-not [bool]$hl.linkUp)) { $clear = $true }
    elseif ($null -ne $hl.st) {
        $boot = Get-HeadPlcNumField $hl.st.fields 'boot'
        if (($boot -ge 0) -and ($boot -ne [long]$script:headPlcR8DeclBoot)) { $clear = $true }
    }
    if ($clear) {
        $script:headPlcR8Declared = $false
        $script:headPlcR8DeclBoot = [long]-1
    }
    return $clear
}

# ------------------------------------------------------------ the suspect state and the E-stop proxy (step S11e, docs/HEAD-BACKEND.md section 4.5; residual 10)
#
# One host-memory mask over the fitted Z axes that are not parked (bit a is nozzle a+1), with one cause per marked axis. A marked axis is z_unhomed (section 4.1):
# the host does not take its count as known, although the PLC keeps COUNT_VALID on an idle axis through a stop (residual 10). It is marked by a BOOT_COUNT change
# seen after the first status of this process, a link loss after the link had been up, a STOP_EPOCH advance seen with a Z move in flight, a Z move ticket that ended
# LOST, and an E-stop proxy event. It is cleared only by Clear-HeadPlcSuspect with the path 'reset_declaration' (the Reset's tick, followed by an accepted SET_COUNT 0
# that the status confirms). It is sent to the sidecar as SUSPECT axes=..., with no id, and read back from the suspect= word of ST.
#
# The E-stop proxy (Note-HeadPlcEStopEvent) is a GUESS ABOUT AN EVENT. It is not a measurement of the E-stop: the hardware E-stop is single-channel, it cuts motor
# power, and its state is read by nothing in this software. The five events are the ones the server happens to see (an axis alarm, Y2 unlinked, the ZMC lost, the ZMC
# not answering, the ZMC program restarted); each can follow a loss of motor power and each can follow something else. A press that none of them accompanies marks
# nothing, and the same events fire for causes that are not a press. The proxy has no off switch: it is to run until G0(a) and G0(b) have both been answered by
# measurement, and no answer can be recorded in the gate file today (decision 12 is pending).
#
# WARNING: not a safety function. The suspect state only makes the host stricter: it refuses a work route, a MOVE_ABS, a Z down and a gantry token. It stops no device
# and holds no nozzle, and the host software that refuses may itself have failed. The mark lives in host memory: a restart of the server forgets it, and an E-stop
# pressed while the server was not running is not seen. A clearing tick is a person's word (residual 13). The standing residuals of docs/SAFETY-RESIDUALS.md hold:
# the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; there is no external device monitoring (EDM) and no
# guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing; the effect of 106r on
# a Z lift is unproven; residual 8 (a stop accepted by two of three controllers) is open; residual 10 is narrowed by this and not closed: if G0(a) or G0(b) is yes, an
# idle Z can fall with no event seen, keep COUNT_VALID and a count of 0, and be taken as homed. No function here sends to a PLC or a board; the only bytes it writes
# go to the sidecar's loopback socket, in a line that makes its arbiter stricter.

# axis (text '0' to '7') -> @{ cause; detail; n }. cause is boot_count, link_lost, abort, lost_command, estop_proxy:<event>, clear_not_confirmed or update_failed.
$script:headPlcSuspect = @{}
# The rows head.z_suspect waits to have written (the server writes them: this file writes no journal row).
$script:headPlcSuspectRows = New-Object System.Collections.ArrayList
# What this sidecar was last told (the mask, the time and the socket it was told on). A socket that is not the one last told is a new sidecar, which holds no mask.
$script:headPlcSuspectSentMask = [long]0
$script:headPlcSuspectSentAtMs = -1.0
$script:headPlcSuspectSentSock = $null
# The baselines of the edges: the BOOT_COUNT and STOP_EPOCH of the first status, whether the link had been up, the socket seen last, and the axes with a Z move in flight at the last pass.
$script:headPlcSuspectBoot = [long]-1
$script:headPlcSuspectEpoch = [long]-1
$script:headPlcSuspectWasUp = $false
$script:headPlcSuspectSock = $null
$script:headPlcSuspectPrevZ = @()
$script:HeadPlcSuspectResendMs = 1000     # a SUSPECT line the status does not show is sent again after this long
$script:HeadPlcSuspectSettleMs = 500      # a status must arrive this long after a send before it is held against the send
$script:HeadPlcSuspectClearMs = 2000      # the wait for a status in which the sidecar no longer reports the cleared axes
$script:HeadPlcSuspectRowsMax = 512
# The five events of the proxy (section 4.5). Any other name is still a mark (fail closed), and is written as given after it is cleaned.
$script:HeadPlcSuspectEvents = @('axis_alarm', 'y2_unlinked', 'zmc_lost', 'zmc_not_answering', 'zmc_restarted')

# Forgets the whole state: the mask, the queue, what was sent and every baseline. Called by the tests between cases and by nothing in the server.
function Reset-HeadPlcSuspectState {
    $script:headPlcSuspect = @{}
    $script:headPlcSuspectRows = New-Object System.Collections.ArrayList
    $script:headPlcSuspectSentMask = [long]0
    $script:headPlcSuspectSentAtMs = -1.0
    $script:headPlcSuspectSentSock = $null
    $script:headPlcSuspectBoot = [long]-1
    $script:headPlcSuspectEpoch = [long]-1
    $script:headPlcSuspectWasUp = $false
    $script:headPlcSuspectSock = $null
    $script:headPlcSuspectPrevZ = @()
}

# The Z axes (0 to 7) the suspect mask can hold: the fitted nozzles, less the parked pair. Pure.
function Get-HeadPlcSuspectFitAxes {
    $cnt = 0
    if ($null -ne $headCfg) { try { $cnt = [int]$headCfg.nozzle_count } catch { $cnt = 0 } }
    $eff = Get-HeadPlcEffectiveNozzleCount $cnt
    if ($eff -lt 1) { $eff = 8 }
    $out = @()
    for ($n = 1; $n -le [Math]::Min($eff, 8); $n++) {
        if (-not (Test-HeadPlcNozzleParked $n)) { $out += ($n - 1) }
    }
    return $out
}

# Whether the ST suspect= word carries the bit of an axis: the server's mask as the sidecar holds it, OR-ed with the sidecar's own suspect_lost. A word that is missing
# or is not a number carries nothing. Pure.
function Test-HeadPlcStSuspectBit($fields, [int]$axis) {
    if ($null -eq $fields) { return $false }
    $m = Get-HeadPlcNumField $fields 'suspect'
    if ($m -lt 0) { return $false }
    return ((($m -shr $axis) -band 1) -eq 1)
}

# Whether a Z axis is suspect: marked in the host's mask, or (for an axis that is not parked) reported suspect by the status that is passed. A parked axis is judged by
# the arbiter's r8ok alone, so its bit in the word is not read. Pure.
function Test-HeadPlcAxisSuspect([int]$axis, $fields = $null) {
    if ($script:headPlcSuspect.ContainsKey([string]$axis)) { return $true }
    if (($null -ne $fields) -and (-not (Test-HeadPlcNozzleParked ($axis + 1))) -and (Test-HeadPlcStSuspectBit $fields $axis)) { return $true }
    return $false
}

# The host's mask as a number, bit a for axis a. Pure.
function Get-HeadPlcSuspectMask {
    $m = [long]0
    foreach ($k in @($script:headPlcSuspect.Keys)) { $m = $m -bor ([long]1 -shl [int]$k) }
    return [long]$m
}

# The words of one proxy event, for a text. Pure.
function Get-HeadPlcSuspectEventWords([string]$name) {
    if ($name -ceq 'axis_alarm') { return 'a gantry axis alarm' }
    if ($name -ceq 'y2_unlinked') { return 'the Y2 follower unlinked' }
    if ($name -ceq 'zmc_lost') { return 'the ZMC was lost' }
    if ($name -ceq 'zmc_not_answering') { return 'the ZMC stopped answering' }
    if ($name -ceq 'zmc_restarted') { return 'the ZMC program restarted' }
    return ('an event named ' + $name)
}

# The words of one cause, for a text. The proxy's words say that it is a guess and that the server does not read the E-stop. Pure.
function Get-HeadPlcSuspectCauseWords([string]$cause, [string]$detail = '') {
    if ($cause -ceq 'boot_count') {
        $d = ''
        if ($detail -ne '') { $d = ' (BOOT_COUNT ' + $detail + ')' }
        return ('the head PLC restarted' + $d)
    }
    if ($cause -ceq 'link_lost') { return 'the head PLC link was lost' }
    if ($cause -ceq 'abort') { return 'a stop aborted a Z move that was in flight' }
    if ($cause -ceq 'lost_command') {
        $d = ''
        if ($detail -ne '') { $d = ' (' + $detail + ')' }
        return ('a Z command was lost and may have run' + $d)
    }
    if ($cause -ceq 'clear_not_confirmed') { return 'a declaration was made but the sidecar still reported the nozzle suspect, or could not be told' }
    if ($cause -ceq 'update_failed') { return 'the suspect check itself failed, so no nozzle is taken as known' }
    if ($cause.StartsWith('estop_proxy:')) {
        return ('a possible E-stop, guessed from ' + (Get-HeadPlcSuspectEventWords $cause.Substring(12)) + '; the server does not read the E-stop')
    }
    return ('a cause named ' + $cause)
}

# Queues one head.z_suspect row ('mark' or 'clear') for the server to write. Bounded; the oldest row goes first when the queue is full. The row says what the host
# did, not what happened to any lift. Pure apart from the queue.
function Add-HeadPlcSuspectRow([string]$kind, $axes, [string]$cause, [string]$detail, [string]$via) {
    $nozzles = @()
    foreach ($a in @($axes)) { $nozzles += ([int]$a + 1) }
    $words = Get-HeadPlcSuspectCauseWords $cause $detail
    $list = Get-HeadPlcNozzleListText $nozzles
    $text = ''
    if ($kind -ceq 'mark') {
        $text = 'Head PLC Z of ' + $list + ' marked suspect: ' + $words + '. The host does not take its count as known until a person declares it at its top in the Reset dialog.'
    } else {
        $text = 'Head PLC Z of ' + $list + ' suspect mark cleared by the operator declaration in the Reset dialog (it was marked for: ' + $words + ').'
    }
    $data = @{ event = $kind; cause = $cause; axes = @($axes); nozzles = $nozzles; via = $via }
    $rows = $script:headPlcSuspectRows
    if ($null -eq $rows) { $rows = New-Object System.Collections.ArrayList; $script:headPlcSuspectRows = $rows }
    while ($rows.Count -ge [int]$script:HeadPlcSuspectRowsMax) { $rows.RemoveAt(0) }
    [void]$rows.Add(@{ text = $text; data = $data })
}

# The rows queued so far, in order; the queue is emptied. The server calls this and writes the rows (headplc.ps1 writes no journal row). Returns an array.
function Take-HeadPlcSuspectRows {
    $rows = $script:headPlcSuspectRows
    if (($null -eq $rows) -or ($rows.Count -eq 0)) { return @() }
    $out = @($rows.ToArray())
    $rows.Clear()
    return $out
}

# Marks axes suspect. Only fitted axes that are not parked can be marked; an axis already marked keeps its first cause and counts the event. Queues one row for the
# axes that are newly marked. Returns the axes newly marked. No I/O: it sends nothing and waits for nothing.
function Add-HeadPlcSuspect($axes, [string]$cause, [string]$detail = '') {
    $fit = @(Get-HeadPlcSuspectFitAxes)
    $new = @()
    foreach ($a in @($axes)) {
        $ai = [int]$a
        if ($fit -notcontains $ai) { continue }
        $key = [string]$ai
        if ($script:headPlcSuspect.ContainsKey($key)) {
            $script:headPlcSuspect[$key].n = [long]$script:headPlcSuspect[$key].n + 1
            continue
        }
        $script:headPlcSuspect[$key] = @{ cause = $cause; detail = $detail; n = [long]1 }
        $new += $ai
    }
    if ($new.Count -gt 0) { Add-HeadPlcSuspectRow 'mark' $new $cause $detail 'event' }
    return $new
}

# The E-stop proxy (section 4.5): an event that suggests the motor power may have gone marks every fitted Z that is not parked, and the parked pair loses its
# declaration (section 3.4). The name is one of the five events, and any other name is still a mark. KEYED ON THE EVENT ITSELF, whatever gantry.zmc_lost_stops says and
# whether or not the machine is armed. NO I/O: the callers in webui-server.ps1 stand before the call that enters the safe state, so this sends nothing, waits for
# nothing and stops nothing; the SUSPECT line goes out on the next pass of the link or before the next TOK. Under plc-sim and plc-bench only. It is a guess about an
# event and not a reading of the E-stop. Returns @{ marked = the axes newly marked; declaration_cleared = $true when the parked pair's declaration was current }.
function Note-HeadPlcEStopEvent([string]$name) {
    $out = @{ marked = @(); declaration_cleared = $false }
    $b = [string]$script:headBackend
    if (($b -cne 'plc-sim') -and ($b -cne 'plc-bench')) { return $out }
    $clean = [regex]::Replace([string]$name, '[^a-z0-9_]', '_')
    if ($clean -eq '') { $clean = 'unknown' }
    $out.marked = @(Add-HeadPlcSuspect (Get-HeadPlcSuspectFitAxes) ('estop_proxy:' + $clean) '')
    if ([bool]$script:headPlcR8Declared) { $out.declaration_cleared = $true }
    $script:headPlcR8Declared = $false
    $script:headPlcR8DeclBoot = [long]-1
    return $out
}

# Clears the suspect mark of axes. The ONLY path that clears is 'reset_declaration': the Reset's tick, followed by an accepted SET_COUNT 0 that the status confirms. Any
# other path name is refused and clears nothing. Queues one row for the axes cleared. No I/O. Returns @{ ok; cleared; why }.
function Clear-HeadPlcSuspect($axes, [string]$path) {
    $out = @{ ok = $false; cleared = @(); why = '' }
    if ($path -cne 'reset_declaration') {
        $out.why = 'the suspect mark is cleared by a Reset declaration only, not by ' + $path
        return $out
    }
    $gone = @()
    $causes = @()
    foreach ($a in @($axes)) {
        $key = [string][int]$a
        if (-not $script:headPlcSuspect.ContainsKey($key)) { continue }
        $c = [string]$script:headPlcSuspect[$key].cause
        if ($causes -notcontains $c) { $causes += $c }
        [void]$script:headPlcSuspect.Remove($key)
        $gone += [int]$a
    }
    $out.ok = $true
    $out.cleared = $gone
    if ($gone.Count -gt 0) { Add-HeadPlcSuspectRow 'clear' $gone ($causes -join ',') '' 'reset_declaration' }
    return $out
}

# The text that says why a nozzle is suspect, or '' when it is not: the host's cause, or the sidecar's own word when only the status reports it. The gate's refusal
# carries it. Pure.
function Get-HeadPlcSuspectText([int]$nozzle, $fields = $null) {
    $axis = $nozzle - 1
    $key = [string]$axis
    if ($script:headPlcSuspect.ContainsKey($key)) {
        $m = $script:headPlcSuspect[$key]
        return (Get-HeadPlcSuspectCauseWords ([string]$m.cause) ([string]$m.detail))
    }
    if (($null -ne $fields) -and (-not (Test-HeadPlcNozzleParked $nozzle)) -and (Test-HeadPlcStSuspectBit $fields $axis)) {
        return 'the head PLC sidecar reports it suspect (a command it did not issue may have moved it)'
    }
    return ''
}

# Sends the SUSPECT line when the sidecar needs it, without an id (the effect is read from the suspect= word of the next ST). It is needed when the mask differs from
# what this sidecar was last told (a new socket is a new sidecar, which holds none), before a TOK when the mask is not empty, and again when a status that arrived after
# the settle time still lacks a bit the host holds. A send that is not 'sent' is HL1 loss, as for the other lines; a link already marked lost is not written to. No wait.
# Returns @{ ok; sent; why }: ok is false only when a needed send failed or the link is lost.
function Sync-HeadPlcSuspectLine($hl, [double]$nowMs, [bool]$beforeTok = $false) {
    $out = @{ ok = $true; sent = $false; why = '' }
    if (($null -eq $hl) -or ($null -eq $hl.sock)) { return $out }
    if (-not [object]::ReferenceEquals($hl.sock, $script:headPlcSuspectSentSock)) {
        $script:headPlcSuspectSentSock = $hl.sock
        $script:headPlcSuspectSentMask = [long]0
        $script:headPlcSuspectSentAtMs = -1.0
    }
    $mask = Get-HeadPlcSuspectMask
    $need = ($mask -ne [long]$script:headPlcSuspectSentMask)
    if ((-not $need) -and $beforeTok -and ($mask -ne 0)) { $need = $true }
    if ((-not $need) -and ($mask -ne 0) -and ([double]$script:headPlcSuspectSentAtMs -ge 0.0) -and ($null -ne $hl.st)) {
        $sentAt = [double]$script:headPlcSuspectSentAtMs
        $heldAgainst = (([double]$hl.st.recvMs - $sentAt) -ge [double]$script:HeadPlcSuspectSettleMs) -and (($nowMs - $sentAt) -ge [double]$script:HeadPlcSuspectResendMs)
        if ($heldAgainst) {
            $word = Get-HeadPlcNumField $hl.st.fields 'suspect'
            if (($word -ge 0) -and (($word -band $mask) -ne $mask)) { $need = $true }
        }
    }
    if (-not $need) { return $out }
    # A link already marked lost is not written to (the lease of the same pass is not, either): the supervisor replaces the socket, and the new socket is told the
    # whole mask, because it holds none. The send is refused here, so a TOK is not sent after it and the Reset's wait reads it as unsent.
    if ([bool]$hl.lost) {
        $out.ok = $false
        $out.why = 'link_lost'
        return $out
    }
    $line = Get-HeadPlcSuspectLine $mask
    $r = Send-HeadLinkLine $hl.sock $line
    if ($r -ceq 'sent') {
        $script:headPlcSuspectSentMask = $mask
        $script:headPlcSuspectSentAtMs = $nowMs
        $out.sent = $true
        return $out
    }
    $hl.lost = $true
    $out.ok = $false
    $out.why = [string]$r
    return $out
}

# The Z axes with a move in flight, for the abort edge: a Z move ticket that is WRITING, or ACKED and still running. Whether it is running is Test-HeadPlcTicketInFlight's answer, the one rule
# of the Reset, the Z sync, the beliefs and the pending Z base (the axis is BUSY, or DONE_SEQ has not reached the ticket's SEQ, or there is no status; an ACKED ticket of an earlier PLC boot is
# not running). Re-review of fix chain 2 (item 1, new-gates-01): this function used to carry its own copy of that rule, and the copy could not know about a boot. A SUBMITTED or QUEUED move has
# not reached the PLC and is dropped by a stop, so it does not count here (the predicate counts it, the abort edge must not). Pure.
# [Corrected 2026-11-07 (hold_relaxat-N3; docs/SAFETY-RESIDUALS.md, "narrow check of fix chain 3: fixes, headplc"): "an ACKED ticket of an earlier PLC boot is not running" holds against a status that
# holds BUSY and DONE_SEQ; with no status, or a status without them, it is in flight like any ACKED ticket (Test-HeadPlcTicketInFlight reads the status first).]
function Get-HeadPlcZInFlightAxes($tickets, $fields) {
    $out = @()
    if ($null -eq $tickets) { return $out }
    foreach ($key in @($tickets.Keys)) {
        $t = $tickets[$key]
        if ([string]$t.kind -cne 'move') { continue }
        $st = [string]$t.state
        if (($st -cne 'WRITING') -and ($st -cne 'ACKED')) { continue }
        foreach ($a in @($t.axes)) {
            $ai = [int]$a
            if (($ai -lt 0) -or ($ai -gt 7)) { continue }
            if (-not (Test-HeadPlcTicketInFlight $t $fields $ai)) { continue }
            if ($out -notcontains $ai) { $out += $ai }
        }
    }
    return $out
}

# One pass of the suspect state, run by Step-HeadPlcLink after the drain: the four edges that mark (a BOOT_COUNT change, a link loss, an abort, a lost Z command) and the
# SUSPECT line. Each edge is a rising edge, not a level. The first status of the process only sets the baselines, and the first link-up of the process is not a loss: a
# server that starts while the PLC holds valid counts takes them as known (the residual stated in docs/SAFETY-RESIDUALS.md, step S11e). Sends at most one SUSPECT line.
function Update-HeadPlcSuspect($hl, [double]$nowMs) {
    if ($null -eq $hl) { return }
    $f = $null
    if ($null -ne $hl.st) { $f = $hl.st.fields }
    $fit = @(Get-HeadPlcSuspectFitAxes)
    # A PLC restart: BOOT_COUNT is not the one of the first status. Its COUNT_VALID bits are all clear, so this also puts the cause on record.
    if ($null -ne $f) {
        $boot = Get-HeadPlcNumField $f 'boot'
        if ($boot -ge 0) {
            if ([long]$script:headPlcSuspectBoot -lt 0) {
                $script:headPlcSuspectBoot = $boot
            } elseif ($boot -ne [long]$script:headPlcSuspectBoot) {
                $was = [long]$script:headPlcSuspectBoot
                $script:headPlcSuspectBoot = $boot
                [void](Add-HeadPlcSuspect $fit 'boot_count' ([string]$was + ' to ' + [string]$boot))
            }
        }
    }
    # A link loss: the link going from up to down after it had been up in this process (the lost flag, or LINK down), or a new socket where the old one was up.
    $sock = $hl.sock
    $down = ([bool]$hl.lost) -or (-not [bool]$hl.linkUp)
    $newSock = (($null -ne $sock) -and ($null -ne $script:headPlcSuspectSock) -and (-not [object]::ReferenceEquals($sock, $script:headPlcSuspectSock)))
    if ($null -ne $sock) { $script:headPlcSuspectSock = $sock }
    if ($down) {
        if ($script:headPlcSuspectWasUp) {
            $script:headPlcSuspectWasUp = $false
            [void](Add-HeadPlcSuspect $fit 'link_lost' '')
        }
    } else {
        if ($newSock -and $script:headPlcSuspectWasUp) { [void](Add-HeadPlcSuspect $fit 'link_lost' '') }
        $script:headPlcSuspectWasUp = $true
    }
    # An abort: STOP_EPOCH moved while a Z move was in flight, at this pass or the one before (an abort clears BUSY and moves DONE_SEQ in the same status).
    if ($null -ne $f) {
        $epoch = Get-HeadPlcNumField $f 'epoch'
        $nowZ = @(Get-HeadPlcZInFlightAxes $hl.tickets $f)
        if ($epoch -ge 0) {
            if ([long]$script:headPlcSuspectEpoch -lt 0) {
                $script:headPlcSuspectEpoch = $epoch
            } elseif ($epoch -ne [long]$script:headPlcSuspectEpoch) {
                $script:headPlcSuspectEpoch = $epoch
                $hit = @()
                foreach ($a in (@($script:headPlcSuspectPrevZ) + $nowZ)) { if ($hit -notcontains [int]$a) { $hit += [int]$a } }
                if ($hit.Count -gt 0) { [void](Add-HeadPlcSuspect $hit 'abort' '') }
            }
        }
        $script:headPlcSuspectPrevZ = $nowZ
    }
    # A lost Z command: a move ticket that ended LOST (the written-not-consumed and consumed outcomes of a restart's classification end this way). Once per ticket.
    if ($null -ne $hl.tickets) {
        foreach ($key in @($hl.tickets.Keys)) {
            $t = $hl.tickets[$key]
            if ([string]$t.kind -cne 'move') { continue }
            if ([string]$t.state -cne 'LOST') { continue }
            if ([bool]$t.suspectNoted) { continue }
            $t.suspectNoted = $true
            $zax = @()
            foreach ($a in @($t.axes)) { if ((([int]$a) -ge 0) -and (([int]$a) -le 7)) { $zax += [int]$a } }
            if ($zax.Count -gt 0) { [void](Add-HeadPlcSuspect $zax 'lost_command' ('ticket ' + [string]$key)) }
        }
    }
    [void](Sync-HeadPlcSuspectLine $hl $nowMs $false)
}

# The Reset's wait after it has cleared the marks of nozzles: the SUSPECT line is sent now, and the wait ends when a status that arrived after it shows none of those
# axes suspect (neither the host's mask nor the suspect= word). Serves the stop. Returns @{ how; why }: how is the wait's ('ok', 'timeout', 'stopped', 'link') or 'unsent'
# when the line could not be sent.
function Wait-HeadPlcSuspectCleared($nozzles, [long]$gen) {
    $hl = $script:headLink
    $axes = @()
    foreach ($n in @($nozzles)) { $axes += ([int]$n - 1) }
    $t0 = [double](Get-MonoMs)
    $fl = Sync-HeadPlcSuspectLine $hl $t0 $false
    if (-not [bool]$fl.ok) { return @{ how = 'unsent'; why = [string]$fl.why } }
    $after = [Math]::Max([double]$script:headPlcSuspectSentAtMs, $t0)
    $how = Wait-HeadPlcArm {
        if (($null -eq $hl.st) -or ([double]$hl.st.recvMs -le $after)) { return $false }
        if ($null -eq (Get-HeadPlcFreshFields)) { return $false }
        foreach ($a in $axes) { if (Test-HeadPlcAxisSuspect $a $hl.st.fields) { return $false } }
        return $true
    } $script:HeadPlcSuspectClearMs $gen
    return @{ how = [string]$how; why = '' }
}

# The suspect part of the status block (section 8.1): the nozzles that are suspect and why, the host's mask, the word the sidecar reports (-1 when there is none) and
# what it was last told, and whether the sidecar's word shows every bit the host holds. Pure.
function Get-HeadPlcSuspectSummary($fields) {
    $nozzles = @()
    $causes = @{}
    $fit = @(Get-HeadPlcSuspectFitAxes)
    foreach ($a in $fit) {
        if (-not (Test-HeadPlcAxisSuspect $a $fields)) { continue }
        $n = $a + 1
        $nozzles += $n
        $key = [string]$a
        if ($script:headPlcSuspect.ContainsKey($key)) { $causes[[string]$n] = [string]$script:headPlcSuspect[$key].cause } else { $causes[[string]$n] = 'sidecar' }
    }
    $mask = Get-HeadPlcSuspectMask
    $word = [long]-1
    if ($null -ne $fields) { $word = Get-HeadPlcNumField $fields 'suspect' }
    $confirmed = $true
    if ($mask -ne 0) { $confirmed = (($word -ge 0) -and (($word -band $mask) -eq $mask)) }
    return @{ any = ($nozzles.Count -gt 0); nozzles = $nozzles; causes = $causes; mask = $mask; st_word = $word; sent_mask = [long]$script:headPlcSuspectSentMask; confirmed = $confirmed }
}

# Closes the Reset window if it is open: the pass-level backstop of the keep-open (departure 7 of step S11d). Returns true when it closed one.
function Close-HeadPlcResetWindowIfOpen {
    $hl = $script:headLink
    if (($null -eq $hl) -or (-not [bool]$hl.resetWin)) { return $false }
    Set-HeadPlcResetWindow $false
    return $true
}

# The Reset request's answers for the init sequence (section 4.3): source ('reset', or 'z-home' for any other call), declared (nozzles 1 to 8, not the parked
# ones, in order, once each) and r8_look (the parked pair's look: r8_look=1, or both 5 and 7 ticked). A call whose stamp is not the current request's is not
# used: the answers of an earlier request cannot reach a later one. Pure.
function Get-HeadPlcInitAnswers($call, $req) {
    $out = @{ source = 'z-home'; declared = @(); r8_look = $false; ignored = @(); stamped = $false }
    if ($call -isnot [hashtable]) { return $out }
    if (-not $call.ContainsKey('req')) { return $out }
    if ([string]$call['req'] -cne [string]$req) { return $out }
    $out.stamped = $true
    if ($call.ContainsKey('source') -and ([string]$call['source'] -ceq 'reset')) { $out.source = 'reset' }
    $raw = @()
    if ($call.ContainsKey('declared') -and ($null -ne $call['declared'])) {
        if ($call['declared'] -is [string]) { $raw = @(([string]$call['declared']) -split '[:,]') } else { $raw = @($call['declared']) }
    }
    $seen = @{}
    $ignored = @()
    foreach ($tok in $raw) {
        $s = ([string]$tok).Trim()
        if ($s -eq '') { continue }
        if (-not [regex]::IsMatch($s, '^[0-9]{1,2}$')) { $ignored += $s; continue }
        $n = [int]$s
        if (($n -lt 1) -or ($n -gt 8)) { $ignored += $s; continue }
        $seen[[string]$n] = $true
    }
    $decl = @()
    for ($n = 1; $n -le 8; $n++) {
        if ((-not $seen.ContainsKey([string]$n)) -or (Test-HeadPlcNozzleParked $n)) { continue }
        $decl += $n
    }
    $look = $false
    if ($call.ContainsKey('r8_look')) {
        $lv = $call['r8_look']
        if ((($lv -is [bool]) -and [bool]$lv) -or ([string]$lv -ceq '1')) { $look = $true }
    }
    if ($seen.ContainsKey('5') -and $seen.ContainsKey('7')) { $look = $true }
    $out.declared = $decl
    $out.r8_look = $look
    $out.ignored = $ignored
    return $out
}

# The text of a list of nozzle numbers: "nozzle 2", "nozzles 2, 6".
function Get-HeadPlcNozzleListText($list) {
    $l = @($list)
    if ($l.Count -eq 0) { return 'no nozzle' }
    $words = @()
    foreach ($n in $l) { $words += [string]$n }
    if ($l.Count -eq 1) { return ('nozzle ' + $words[0]) }
    return ('nozzles ' + ($words -join ', '))
}

# Whether one move ticket is still in flight on an axis, for the Reset (section 4.2) and, since the regression review fix of rank 1 (docs/SAFETY-RESIDUALS.md, 2026-11-06, "regression review fixes:
# headplc"), for every reader of the pending moves. A ticket that is SUBMITTED, QUEUED or WRITING is in flight. An ACKED one is in flight while the axis is BUSY or DONE_SEQ has not reached
# its SEQ; DONE_SEQ also advances after an abort (section 2.4), so a move that an abort ended is not in flight although its ticket stays ACKED for good (no DONE: the DONE rule needs ABORTED
# clear). Without a status ($fields $null), or with a status that has no BUSY or DONE_SEQ, or a ticket with no SEQ, an ACKED ticket is in flight (fail closed). A ticket of any other state is
# not in flight. The kind and the axes of the ticket are the caller's to check. Pure.
# Re-review of fix chain 2 (item 1, new-gates-01; docs/SAFETY-RESIDUALS.md, 2026-11-06, "re-review of fix chain 2: fixes, headplc"): "DONE_SEQ also advances after an abort" holds inside one PLC boot and
# not across one (the first scan zeroes DONE_SEQ and the pulse outputs, head-plc/INTERFACE.md section 5.3), so an ACKED ticket that Set-HeadPlcBootEnded has marked (a status with another
# BOOT_COUNT than the one it was ACKED under has arrived since) is not in flight, whatever BUSY and DONE_SEQ say: a move accepted by an earlier boot is not producing pulses in a later one. The mark
# is set only for a ticket with a recorded boot, so a ticket with none keeps the rule above (fail closed). This releases a hold and nothing else: it makes no count valid and no nozzle homed.
# [Corrected 2026-11-07 (hold_relaxat-N3; docs/SAFETY-RESIDUALS.md, "narrow check of fix chain 3: fixes, headplc"): "whatever BUSY and DONE_SEQ say" held for a status that carries them. The status comes
# first: with no status ($fields $null), or a status without BUSY or DONE_SEQ, or a ticket with no SEQ, an ACKED ticket is in flight whether or not it is marked, as the first paragraph says and as
# Test-HeadPlcAxisPending is without a status. The mark releases only against a status that holds BUSY and DONE_SEQ, and then whatever those say. This holds in more cases and releases in none.]
function Test-HeadPlcTicketInFlight($t, $fields, [int]$axis) {
    if ($null -eq $t) { return $false }
    $st = [string]$t.state
    if (@('SUBMITTED', 'QUEUED', 'WRITING') -ccontains $st) { return $true }
    if ($st -cne 'ACKED') { return $false }
    $busy = [long]-1
    $doneSeq = [long]-1
    if ($null -ne $fields) {
        $busy = Get-HeadPlcNumField $fields 'busy'
        $doneSeq = Get-HeadPlcNumField $fields 'done_seq'
    }
    if (($busy -lt 0) -or ($doneSeq -lt 0) -or ([long]$t.seq -lt 0)) { return $true }
    if ([bool]$t.bootEnded) { return $false }
    if ((($busy -shr $axis) -band 1) -eq 1) { return $true }
    if (-not (Test-HeadPlcSeqReached ([long]$t.seq) $doneSeq)) { return $true }
    return $false
}

# Marks the ACKED tickets of an earlier PLC boot (re-review of fix chain 2, item 1, new-gates-01). $boot is the BOOT_COUNT of the status that has just arrived and that differs from the one before
# it; Set-HeadPlcLinkLine calls this and nothing else does. An ACKED ticket whose recorded boot (ackBoot, stamped when the ACKED line was read) is 0 or more and is not $boot gets bootEnded, which
# Test-HeadPlcTicketInFlight reads. [Corrected 2026-11-07 (narrow check of fix chain 3, docs/SAFETY-RESIDUALS.md): three more functions read the mark: Get-HeadPlcAbortSpan (a marked newest ticket gives no span),
# Get-HeadPlcDoneReport (a marked ticket is never DONE) and Get-HeadPlcZWaitState (a marked ticket reads as a lost move). No reader of valve belief reads it: that is a recorded open item.] The mark is never cleared. A ticket with no recorded boot (the field absent, or -1), a ticket in any other state, and a call with no table or no boot (-1) are left
# as they are. It changes no state, ends no ticket and queues no row: the ticket stays ACKED, as an aborted one does. Returns the number of tickets marked.
function Set-HeadPlcBootEnded($tickets, [long]$boot) {
    $n = 0
    if (($null -eq $tickets) -or ($boot -lt 0)) { return 0 }
    foreach ($key in @($tickets.Keys)) {
        $t = $tickets[$key]
        if ([string]$t.state -cne 'ACKED') { continue }
        $was = [long]-1
        if ($null -ne $t.ackBoot) { $was = [long]$t.ackBoot }
        if ($was -lt 0) { continue }
        if ($was -eq $boot) { continue }
        if ([bool]$t.bootEnded) { continue }
        $t.bootEnded = $true
        $n = $n + 1
    }
    return $n
}

# Whether a move is still in flight on an axis, for the Reset (section 4.2): any move ticket on the axis for which Test-HeadPlcTicketInFlight holds. This is not Test-HeadPlcAxisPending
# without a status, which counts every ACKED ticket and so would hold an aborted axis as busy for ever; Test-HeadPlcAxisPending given a status is this function. Pure.
function Test-HeadPlcInitPending($tickets, $fields, [int]$axis) {
    if ($null -eq $tickets) { return $false }
    foreach ($key in @($tickets.Keys)) {
        $t = $tickets[$key]
        if ([string]$t.kind -cne 'move') { continue }
        if (-not (@($t.axes) -contains $axis)) { continue }
        if (Test-HeadPlcTicketInFlight $t $fields $axis) { return $true }
    }
    return $false
}

# Each nozzle 1 to eff as the status shows it (sections 4.1 and 4.2). Pure: it reads the newest ST fields and the ticket table and sends nothing.
#   homed:  COUNT_VALID set, count 0, not BUSY, no move pending on the axis;
#   raise:  COUNT_VALID set, count below 0, not BUSY, no move pending (the auto-raise set; a count above 0 is never raised: a move to 0 would go down);
#   above:  COUNT_VALID set, count above 0;
#   unknown: every non-parked nozzle that is not homed;
#   undeclared: unknown, plus the parked nozzles 5 and 7 (when fitted) while the parked declaration is not current.
# `z_known` is COUNT_VALID until the E-stop proxy and the suspect state exist (step S11e): a suspect nozzle keeps COUNT_VALID (residual 10).
# [Superseded in place by step S11e, for the line above: the suspect state exists. `z_known` is COUNT_VALID and not suspect (section 4.1), so a suspect nozzle is
# never homed and never raised by count, and it is listed unknown and undeclared with its reason. `cv` is still the PLC's bit, and `known` is the host's reading.]
function Get-HeadPlcInitState($fields, $tickets, [int]$eff, [bool]$r8Declared) {
    $out = @{ rows = @(); homed = @(); unknown = @(); raise = @(); above = @(); undeclared = @(); reasons = @{}; haveCounts = $false; r8Declared = $r8Declared; suspect = @() }
    $counts = $null
    $busyMask = [long]-1
    if ($null -ne $fields) {
        $counts = Get-HeadPlcZCounts $fields
        $busyMask = Get-HeadPlcNumField $fields 'busy'
    }
    $out.haveCounts = (($null -ne $counts) -and ($busyMask -ge 0))
    for ($n = 1; $n -le $eff; $n++) {
        $axis = $n - 1
        $row = @{ n = $n; parked = (Test-HeadPlcNozzleParked $n); cv = $false; count = [long]0; busy = $false; pending = $false; homed = $false; raise = $false; above = $false; suspect = $false; known = $false }
        if ($out.haveCounts) {
            $row.cv = (Test-HeadPlcCountValid $fields $axis)
            # Step S11e (section 4.1): z_known is COUNT_VALID and not suspect. A suspect nozzle keeps its bit on the PLC (residual 10).
            $row.suspect = ((-not $row.parked) -and (Test-HeadPlcAxisSuspect $axis $fields))
            $row.known = ($row.cv -and (-not $row.suspect))
            if ($row.suspect) { $out.suspect += $n }
            $row.count = [long]$counts[$axis]
            $row.busy = ((($busyMask -shr $axis) -band 1) -eq 1)
        }
        $row.pending = (Test-HeadPlcInitPending $tickets $fields $axis)
        if ($row.parked) {
            if (-not $r8Declared) {
                $out.undeclared += $n
                $out.reasons[[string]$n] = 'parked: its Z does not move under the head PLC, so a person must look and tick "nozzles 5 and 7 are at their top stop" in the Reset dialog'
            }
            $out.rows += $row
            continue
        }
        if (-not $out.haveCounts) {
            $out.unknown += $n
            $out.undeclared += $n
            $out.reasons[[string]$n] = 'the head PLC status carries no readable Z counts'
            $out.rows += $row
            continue
        }
        $row.homed = ($row.known -and ($row.count -eq 0) -and (-not $row.busy) -and (-not $row.pending))
        if ($row.homed) {
            $out.homed += $n
        } else {
            $out.unknown += $n
            $out.undeclared += $n
            if ($row.busy -or $row.pending) {
                $out.reasons[[string]$n] = 'a move is still in flight on its axis'
            } elseif (-not $row.cv) {
                $out.reasons[[string]$n] = 'its height is unknown (COUNT_VALID clear): look at it, tick it in the Reset dialog and press Reset'
            } elseif ($row.suspect) {
                $sw = Get-HeadPlcSuspectText $n $fields
                $out.reasons[[string]$n] = ('it is suspect (' + $sw + '), so its count of ' + [string]$row.count + ' is not taken as known: look at it, tick it in the Reset dialog and press Reset')
            } elseif ($row.count -gt 0) {
                $row.above = $true
                $out.above += $n
                $out.reasons[[string]$n] = ('its count is above the top (+' + [string]$row.count + '): look at it, and declare it at its top in the Reset dialog after a power cycle of the count, or fix the count')
            } else {
                $out.reasons[[string]$n] = ('it was not raised to its top (count ' + [string]$row.count + '): look at it, tick it in the Reset dialog and press Reset')
            }
        }
        if ($row.known -and ($row.count -lt 0) -and (-not $row.busy) -and (-not $row.pending)) {
            $row.raise = $true
            $out.raise += $n
        }
        $out.rows += $row
    }
    return $out
}

# The upper bound of a raise wait (section 2.5): ceil(1000 x (D / v + v / a)) + margin, in ms, never more than HeadPlcInitMaxMs. D is the longest travel
# in counts, v the configured speed and a the configured acceleration (the CFG ceilings are those numbers). D / v + v / a is never below the time of the PLC's
# own trapezoid or triangle profile. A speed or acceleration below 1 gives the cap. Pure.
function Get-HeadPlcInitBoundMs([double]$distance, [double]$speed, [double]$accel, [long]$marginMs) {
    $cap = [long]$script:HeadPlcInitMaxMs
    if (($speed -lt 1.0) -or ($accel -lt 1.0) -or ($distance -lt 0.0)) { return $cap }
    $t = [long][Math]::Ceiling(1000.0 * (($distance / $speed) + ($speed / $accel)))
    $t = $t + $marginMs
    if ($t -gt $cap) { return $cap }
    return $t
}

# The auto-raise (section 4.2, step 2): one MOVE_ABS 0 over the raise set, speeds and accelerations from plc.motion, and the DONE bound. Returns
# @{ ok; code; why; nozzles; op; boundMs }; op is $null when there is nothing to raise. Every axis passes the 7.2 window. Pure.
function Get-HeadPlcAutoRaisePlan($state, [long]$speed, [long]$accel, [long]$marginMs) {
    $out = @{ ok = $true; code = ''; why = ''; nozzles = @(); op = $null; boundMs = [long]0 }
    $axes = @(); $targets = @(); $speeds = @(); $accels = @(); $deltas = @(); $nozzles = @()
    $maxD = [long]0
    foreach ($r in @($state.rows)) {
        if (-not [bool]$r.raise) { continue }
        $d = [long](0 - [long]$r.count)
        $win = Test-HeadPlcWindow $speed $accel $d
        if ($win -cne '') {
            $out.ok = $false; $out.code = 'head_plc_window'; $out.why = ('nozzle ' + [string]$r.n + ': ' + $win)
            return $out
        }
        $axes += [long]([int]$r.n - 1); $targets += [long]0; $speeds += $speed; $accels += $accel; $deltas += $d; $nozzles += [int]$r.n
        if ($d -gt $maxD) { $maxD = $d }
    }
    if ($nozzles.Count -eq 0) { return $out }
    $out.nozzles = $nozzles
    $out.op = @{ op = 'MOVE_ABS'; axes = $axes; targets = $targets; speeds = $speeds; accels = $accels; deltas = $deltas }
    $out.boundMs = Get-HeadPlcInitBoundMs ([double]$maxD) ([double]$speed) ([double]$accel) $marginMs
    return $out
}

# The (S, T) of an aborted move on an axis (section 4.4): the span of the newest move ticket on the axis that may have moved it, as @{ from; to } (both counts,
# 0 at the top), or $null when none is known. Only an ACKED ticket gives a span: an ACKED ticket on an axis that is no longer valid is a move the PLC accepted and
# did not finish. A ticket whose start was not known (COUNT_VALID clear, a move already pending, or a stale status at submit) has no span.
# Combined review fix (g1 item 2): the NEWEST move on the axis decides. An assisted raise is submitted while COUNT_VALID is clear, so its ticket has no span, and the
# old rule (skip every ticket with no span, take the newest that has one) sized the next raise from the older move's span again, from wherever the nozzle had got
# to: three raises in a row could carry a nozzle above its top. Now a newer ticket without a span (or a newer move that finished, or whose outcome is unknown)
# hides the older span, the nozzle lands in no_span, and the operator ticks. A ticket that never moved the axis (SUBMITTED, QUEUED, REFUSED, DROPPED, EXPIRED)
# does not count. This only makes the planner offer less. Pure.
function Get-HeadPlcAbortSpan($tickets, [int]$axis) {
    if ($null -eq $tickets) { return $null }
    # Regression review fix (rank 6): a move older than the newest SET_COUNT on the axis is ignored. That SET_COUNT redeclares the count (the zero the operator ticked), so the move's span is in a
    # frame that no longer holds. A SET_COUNT counts once the PLC may have been told it (WRITING, ACKED, DONE or LOST), the states that count for a move; one that is only SUBMITTED, QUEUED,
    # REFUSED, DROPPED or EXPIRED did not reach the PLC. This only makes the planner offer less: the nozzle lands in no_span and the operator ticks.
    $cutId = [long]-1
    foreach ($key in @($tickets.Keys)) {
        $t = $tickets[$key]
        if ([string]$t.kind -cne 'cmd') { continue }
        if ([string]$t.op -cne 'SET_COUNT') { continue }
        if (@('WRITING', 'ACKED', 'DONE', 'LOST') -cnotcontains [string]$t.state) { continue }
        if (-not (@($t.axes) -contains $axis)) { continue }
        if ([long]$t.id -gt $cutId) { $cutId = [long]$t.id }
    }
    $newestId = [long]-1
    $newest = $null
    foreach ($key in @($tickets.Keys)) {
        $t = $tickets[$key]
        if ([string]$t.kind -cne 'move') { continue }
        $st = [string]$t.state
        # WRITING, ACKED, DONE and LOST are the states in which the PLC may have been told to move the axis.
        if (($st -cne 'ACKED') -and ($st -cne 'DONE') -and ($st -cne 'WRITING') -and ($st -cne 'LOST')) { continue }
        if (-not (@($t.axes) -contains $axis)) { continue }
        if ([long]$t.id -lt $cutId) { continue }
        if ([long]$t.id -gt $newestId) { $newestId = [long]$t.id; $newest = $t }
    }
    if ($null -eq $newest) { return $null }
    if ([string]$newest.state -cne 'ACKED') { return $null }
    # Narrow check of fix chain 3 (hold_relaxat-F1; docs/SAFETY-RESIDUALS.md, 2026-11-07, "narrow check of fix chain 3: fixes, headplc"): a newest ticket that Set-HeadPlcBootEnded has marked (a PLC boot
    # has happened since it was ACKED) gives no span. A boot clears COUNT_VALID and the count, so the span is in the frame of a count the boot voided, and the move it describes no longer exists. The
    # newest move decides, so an older span stays hidden; the nozzle lands in no_span and the operator ticks. This only makes the planner offer less.
    if ([bool]$newest.bootEnded) { return $null }
    foreach ($sp in @($newest.spans)) {
        if ($null -eq $sp) { continue }
        if ([int]$sp.axis -ne $axis) { continue }
        if (($null -eq $sp.from) -or ($null -eq $sp.to)) { return $null }
        return @{ from = [long]$sp.from; to = [long]$sp.to }
    }
    return $null
}

# The spans a move records at submit (step S11d; section 4.5's abort_span): for each Z axis of the op, the count it started from when that count was valid and
# no move was pending on the axis and the newest status was fresh, and the count it goes to (MOVE_ABS: the target; MOVE_REL: the start plus the delta, when the
# start is known). R axes have none. Read before the ticket exists. Pure.
function Get-HeadPlcOpSpans([string]$opName, $conv, $hl) {
    $out = @()
    if ($null -eq $conv) { return $out }
    $fresh = (($null -ne $hl) -and ($null -ne $hl.st) -and (-not (Test-HeadPlcStStale $hl ([double](Get-MonoMs)))))
    $counts = $null
    if ($fresh) { $counts = Get-HeadPlcZCounts $hl.st.fields }
    $axes = @($conv.axes)
    $targets = @($conv.targets)
    for ($i = 0; $i -lt $axes.Count; $i++) {
        $a = [int]$axes[$i]
        if ($a -gt 7) { continue }
        $from = $null
        $to = $null
        # Step S11e: a start count that is suspect is not a known start, so the move has no span from it.
        if (($null -ne $counts) -and (Test-HeadPlcCountValid $hl.st.fields $a $true) -and (-not (Test-HeadPlcAxisPending $hl.tickets $a $hl.st.fields))) { $from = [long]$counts[$a] }
        if ($opName -ceq 'MOVE_ABS') { $to = [long]$targets[$i] }
        elseif (($opName -ceq 'MOVE_REL') -and ($null -ne $from)) { $to = [long]$from + [long]$targets[$i] }
        $out += @{ axis = $a; from = $from; to = $to }
    }
    return $out
}

# Milliseconds left of the sidecar's abort hold (section 3.4): plc.abort_hold_ms from the time the server first saw the current STOP_EPOCH. 0 when no advance
# was seen by this server (the sidecar holds only after it observes one). The hold is judged on the server's own clock, which can only read later than the
# sidecar's. Pure.
function Get-HeadPlcAbortHoldLeftMs($hl, [double]$nowMs, [long]$holdMs) {
    if ($null -eq $hl) { return [long]0 }
    if ([double]$hl.epochAtMs -lt 0.0) { return [long]0 }
    $left = [double]$holdMs - ($nowMs - [double]$hl.epochAtMs)
    if ($left -le 0.0) { return [long]0 }
    return [long][Math]::Ceiling($left)
}

# The abort hold of the plc block: plc.abort_hold_ms, or 5000 when absent. Pure.
function Get-HeadPlcAbortHoldMs($plcCfg) {
    $v = Get-HeadPropertyValue $plcCfg 'abort_hold_ms'
    if (($null -ne $v) -and [regex]::IsMatch([string]$v, '^[0-9]{1,5}$') -and ([long][string]$v -ge 1)) { return [long][string]$v }
    return [long]5000
}

# The assisted raise (section 4.4). Offered only when plc.abort_run_on_max_mm is a positive number (it is null until T8 measures the run-on). For an axis whose
# COUNT_VALID is clear and that has a known span (S, T), the raise is abs(max(S, T)) - margin counts, sent upward as MOVE_REL; a raise of 0 or less is not
# offered; a nozzle the operator has ticked is never raised (the tick says it is at its top, and a raise from the top has no limit check on an invalid count);
# an axis inside the abort hold is refused (held). It is not homing: the nozzle stays unknown. Returns @{ offered; why; nozzles; op; boundMs; held; no_span; raise }.
function Get-HeadPlcAssistedRaisePlan($state, $tickets, $plcCfg, $declared, [double]$holdLeftMs, [long]$speed, [long]$accel, [long]$marginMs) {
    $out = @{ offered = $false; why = ''; nozzles = @(); op = $null; boundMs = [long]0; held = @(); no_span = @(); raise = @{}; margin_mm = $null }
    $mm = Get-HeadPropertyValue $plcCfg 'abort_run_on_max_mm'
    $ppm = Get-HeadPropertyValue $plcCfg 'z_pulses_per_mm'
    $okMm = (($null -ne $mm) -and (-not ($mm -is [bool])) -and [regex]::IsMatch([string]$mm, '^[0-9]+(\.[0-9]+)?$') -and ([double][string]$mm -gt 0))
    $okPpm = (($null -ne $ppm) -and [regex]::IsMatch([string]$ppm, '^[0-9]+(\.[0-9]+)?$') -and ([double][string]$ppm -gt 0))
    if (-not $okMm) { $out.why = 'plc.abort_run_on_max_mm is not set, so the assisted raise is not offered'; return $out }
    if (-not $okPpm) { $out.why = 'plc.z_pulses_per_mm is not set, so the assisted raise is not offered'; return $out }
    $out.margin_mm = [double][string]$mm
    $marginCounts = [long][Math]::Round([double][string]$mm * [double][string]$ppm, [MidpointRounding]::AwayFromZero)
    $axes = @(); $targets = @(); $speeds = @(); $accels = @(); $deltas = @(); $nozzles = @()
    $maxD = [long]0
    foreach ($r in @($state.rows)) {
        if ([bool]$r.parked -or [bool]$r.cv -or [bool]$r.homed) { continue }
        if (@($declared) -contains [int]$r.n) { continue }
        if ([bool]$r.busy -or [bool]$r.pending) { continue }
        $span = Get-HeadPlcAbortSpan $tickets ([int]$r.n - 1)
        if ($null -eq $span) { $out.no_span += [int]$r.n; continue }
        $top = [Math]::Max([long]$span.from, [long]$span.to)
        $raise = [long]([Math]::Abs([double]$top) - [double]$marginCounts)
        if ($raise -le 0) { continue }
        if ($holdLeftMs -gt 0.0) { $out.held += [int]$r.n; continue }
        $win = Test-HeadPlcWindow $speed $accel $raise
        if ($win -cne '') { continue }
        $axes += [long]([int]$r.n - 1); $targets += $raise; $speeds += $speed; $accels += $accel; $deltas += $raise; $nozzles += [int]$r.n
        $out.raise[[string]$r.n] = $raise
        if ($raise -gt $maxD) { $maxD = $raise }
    }
    $out.offered = $true
    if ($nozzles.Count -eq 0) { return $out }
    $out.nozzles = $nozzles
    $out.op = @{ op = 'MOVE_REL'; axes = $axes; targets = $targets; speeds = $speeds; accels = $accels; deltas = $deltas }
    $out.boundMs = Get-HeadPlcInitBoundMs ([double]$maxD) ([double]$speed) ([double]$accel) $marginMs
    return $out
}

# The result of the init sequence, with every field the homing route, the z-home route and the journal writer of the server read: ok, code, msg, homed (the nozzles
# at 0 with a valid count), missing (the undeclared ones, as the vendor result names them), and the vendor result's report fields, empty here.
function New-HeadPlcInitBase {
    return @{ ok = $false; code = ''; msg = ''; stopped = $false; plc = $true; source = 'z-home'
        homed = @(); missing = @(); undeclared = @(); raised = @(); assisted = @(); declared = @(); asked = @(); by_count = @(); suspect_cleared = @(); set_count_refused = ''; journal = $null; boot = [long]-1; eff = 8
        r8_look = $false; r8_declared = $false; timed_out = $false; valves_cleared = $true; cleared = @(); valve_policy = ''; steps = @(); reasons = @{}
        reset_done = $false; reset_token = ''; heard = @(); heard_extra = 0; since_seq = [long]0 }
}

# Every fitted non-parked nozzle, plus the parked pair while it is not declared: the undeclared set of a sequence that refused before it read the counts.
function Get-HeadPlcAllUndeclared([int]$eff, [bool]$r8Declared) {
    $out = @()
    for ($n = 1; $n -le $eff; $n++) {
        if (Test-HeadPlcNozzleParked $n) { if (-not $r8Declared) { $out += $n }; continue }
        $out += $n
    }
    return $out
}

# A refusal of the sequence: ok false, the code and the text, the undeclared set (from the status when the caller has one), and what the sequence had done.
function Complete-HeadPlcInitRefusal($res, [string]$code, [string]$why, $state, [int]$eff) {
    $res.ok = $false
    $res.code = $code
    $und = @()
    if ($null -ne $state) { $und = @($state.undeclared) } else { $und = @(Get-HeadPlcAllUndeclared $eff ([bool]$script:headPlcR8Declared)) }
    $res.undeclared = $und
    $res.missing = $und
    $text = 'Head PLC reset NOT done: ' + $why + '.'
    $did = @($res.steps)
    if ($did.Count -gt 0) { $text = $text + ' Done before the refusal: ' + ($did -join '; ') + '.' } else { $text = $text + ' Nothing was sent.' }
    $res.msg = $text
    return $res
}

# A stop served inside a wait of the sequence: the vendor reset's own words, so the homing route's stop branch reads it as it reads the vendor's.
function Complete-HeadPlcInitStopped($res, [string]$where) {
    $res.ok = $false
    $res.stopped = $true
    $res.code = ''
    $res.msg = 'Stopped by the operator during the head reset.'
    $res.stop_where = $where
    return $res
}

# The refusal that a ticket's end gives, as a short text for a step that goes on (a refused SET_COUNT or VALVE_SET is reported, not thrown).
function Get-HeadPlcInitTicketText([string]$what, $w) {
    $r = Get-HeadPlcArmTicketRefusal $what $w
    if ($null -eq $r) { return '' }
    return [string]$r.why
}

# One wait for a move ticket to reach DONE: the DONE rule runs over the newest status on every pass (the tick that does it elsewhere does not run inside a
# request), the stop is served, and the wait ends at the bound. Returns the wait helper's @{ how; state; why; ticket }.
function Wait-HeadPlcInitMove([long]$id, [long]$gen, [long]$boundMs) {
    $hl = $script:headLink
    $ms = [int][Math]::Min([long]$boundMs, [long]$script:HeadPlcInitMaxMs)
    $how = Wait-HeadPlcArm {
        if ($null -ne $hl.st) { try { [void](Update-HeadPlcDone $hl.tickets $hl.st.fields $hl) } catch { } }
        Test-HeadPlcTicketReached $id 'DONE'
    } $ms $gen
    $t = $hl.tickets[[string]$id]
    $state = ''
    $why = ''
    if ($null -ne $t) { $state = [string]$t.state; $why = [string]$t.why }
    return @{ how = $how; state = $state; why = $why; ticket = $t }
}

# The sequence (section 4.2, second half). $call is the Reset route's init call (Get-HeadPlcInitAnswers) or $null. Returns the result of New-HeadPlcInitBase.
# Under plc-sim and plc-bench only. The Reset window is closed in the finally on every path.
function Invoke-HeadInitPlc($call = $null) {
    $res = New-HeadPlcInitBase
    $b = [string]$script:headBackend
    if (($b -cne 'plc-sim') -and ($b -cne 'plc-bench')) {
        $res.code = 'head_backend_refused'
        $res.msg = 'Head PLC reset NOT done: head backend is ' + $b + ': the head PLC reset runs under plc-sim and plc-bench only. Nothing was sent.'
        return $res
    }
    $hl = $script:headLink
    $req = $null
    try { $req = $script:journalReq } catch { $req = $null }
    $ans = Get-HeadPlcInitAnswers $call $req
    $res.source = [string]$ans.source
    $cnt = 0
    if ($null -ne $headCfg) { try { $cnt = [int]$headCfg.nozzle_count } catch { $cnt = 0 } }
    $eff = Get-HeadPlcEffectiveNozzleCount $cnt
    if ($eff -lt 1) { $eff = 8 }
    $res.eff = $eff
    try {
        # Step 1: the PLC is armed, no command is unconfirmed, and the scale and the Z motion words are set. Nothing is written before these hold.
        if (($null -eq $hl) -or ($null -eq $hl.sock)) { return (Complete-HeadPlcInitRefusal $res 'head_plc_link_down' 'no head PLC link is started' $null $eff) }
        $problem = [string](Get-HeadPlcProblem ([double](Get-MonoMs)))
        if ($problem -ne '') {
            $i = $problem.IndexOf(':')
            if ($i -gt 0) { return (Complete-HeadPlcInitRefusal $res $problem.Substring(0, $i) ($problem.Substring($i + 1).Trim()) $null $eff) }
            return (Complete-HeadPlcInitRefusal $res 'head_plc_link_down' $problem $null $eff)
        }
        $f1 = Get-HeadPlcFreshFields
        if ($null -eq $f1) { return (Complete-HeadPlcInitRefusal $res 'head_plc_link_down' 'the head PLC status is not fresh' $null $eff) }
        $st1 = Get-HeadPlcInitState $f1 $hl.tickets $eff ([bool]$script:headPlcR8Declared)
        if ([string]$f1['state'] -cne 'ARMED') {
            return (Complete-HeadPlcInitRefusal $res 'head_plc_not_armed' ('the head PLC is not ARMED (state ' + [string]$f1['state'] + '); press Disarm, then Reset') $st1 $eff)
        }
        $fi = Get-HeadPlcArmFindings $hl $script:headPlcBootAck
        if ($fi.unresolved) {
            $w1 = 'a head PLC command was never confirmed and it may already have run'
            if (-not $fi.unknown) { $w1 = 'head PLC command seq ' + [string]$fi.seq + ' (' + [string]$fi.op + ') was never confirmed and it may already have run' }
            return (Complete-HeadPlcInitRefusal $res 'head_plc_unresolved_command' ($w1 + '; press Disarm, then Reset and confirm the command') $st1 $eff)
        }
        $ppm = Get-HeadPropertyValue $script:headPlcCfg 'z_pulses_per_mm'
        if (($null -eq $ppm) -or (-not [regex]::IsMatch([string]$ppm, '^[0-9]+(\.[0-9]+)?$')) -or ([double][string]$ppm -le 0)) {
            return (Complete-HeadPlcInitRefusal $res 'head_scale_unset' 'Head PLC scale not set (plc.z_pulses_per_mm)' $st1 $eff)
        }
        $mot = Get-HeadPropertyValue $script:headPlcCfg 'motion'
        $zs = Get-HeadPropertyValue $mot 'z_speed'
        $za = Get-HeadPropertyValue $mot 'z_accel'
        foreach ($mv in @($zs, $za)) {
            if (($null -eq $mv) -or (-not [regex]::IsMatch([string]$mv, '^[0-9]{1,10}$')) -or ([long][string]$mv -lt 1)) {
                return (Complete-HeadPlcInitRefusal $res 'head_plc_window' 'plc.motion has no usable z_speed or z_accel' $st1 $eff)
            }
        }
        $speed = [long][string]$zs
        $accel = [long][string]$za
        $holdMs = Get-HeadPlcAbortHoldMs $script:headPlcCfg
        $gen = [long]$hl.stopGen

        # Step 2: the auto-raise. One MOVE_ABS 0 over every nozzle with a valid count below 0, the parked axes left out, waited for with the stop served.
        $plan2 = Get-HeadPlcAutoRaisePlan $st1 $speed $accel ([long]$script:HeadPlcInitMarginMs)
        if (-not $plan2.ok) { return (Complete-HeadPlcInitRefusal $res ([string]$plan2.code) ([string]$plan2.why) $st1 $eff) }
        if ($plan2.nozzles.Count -gt 0) {
            $sub2 = Submit-HeadPlcArmOp $plan2.op $gen
            if ($null -eq $sub2) { return (Complete-HeadPlcInitStopped $res 'before the auto-raise') }
            if (-not $sub2.ok) {
                $r2 = Get-HeadPlcArmSubmitRefusal 'the auto-raise' $sub2
                return (Complete-HeadPlcInitRefusal $res ([string]$r2.code) ([string]$r2.why) $st1 $eff)
            }
            $w2 = Wait-HeadPlcInitMove ([long]$sub2.ticket) $gen ([long]$plan2.boundMs)
            if ([string]$w2.how -ceq 'stopped') { return (Complete-HeadPlcInitStopped $res 'waiting for the auto-raise') }
            if ([string]$w2.how -ceq 'link') { return (Complete-HeadPlcInitRefusal $res 'head_plc_link_down' 'the head PLC link was lost while waiting for the auto-raise' $null $eff) }
            if ([string]$w2.state -ceq 'DONE') {
                $res.raised = @($plan2.nozzles)
                $res.steps += ('raised ' + (Get-HeadPlcNozzleListText $plan2.nozzles) + ' to 0 by PLC count')
            } else {
                $res.timed_out = ([string]$w2.how -ceq 'timeout')
                $why2 = [string]$w2.why
                if ($why2 -ceq '') { $why2 = [string]$w2.state }
                if ($res.timed_out) {
                    $res.steps += ('the auto-raise of ' + (Get-HeadPlcNozzleListText $plan2.nozzles) + ' did not finish within ' + [string]$plan2.boundMs + ' ms (last state ' + [string]$w2.state + ')')
                } else {
                    $res.steps += ('the auto-raise of ' + (Get-HeadPlcNozzleListText $plan2.nozzles) + ' was ' + $why2)
                }
            }
        }

        # Step 3: the assisted raise, only when plc.abort_run_on_max_mm is set, and refused inside the abort hold. It is not homing.
        $f3 = Get-HeadPlcFreshFields
        if ($null -eq $f3) { return (Complete-HeadPlcInitRefusal $res 'head_plc_link_down' 'the head PLC status went stale during the reset' $null $eff) }
        $st3 = Get-HeadPlcInitState $f3 $hl.tickets $eff ([bool]$script:headPlcR8Declared)
        $holdLeft = [double](Get-HeadPlcAbortHoldLeftMs $hl ([double](Get-MonoMs)) $holdMs)
        $plan3 = Get-HeadPlcAssistedRaisePlan $st3 $hl.tickets $script:headPlcCfg @($ans.declared) $holdLeft $speed $accel ([long]$script:HeadPlcInitMarginMs)
        if ($plan3.offered -and ($plan3.held.Count -gt 0)) {
            $res.steps += ('the assisted raise of ' + (Get-HeadPlcNozzleListText $plan3.held) + ' was refused: the abort hold has ' + [string][long]$holdLeft + ' ms left')
        }
        if ($plan3.offered -and ($plan3.nozzles.Count -gt 0)) {
            $sub3 = Submit-HeadPlcArmOp $plan3.op $gen
            if ($null -eq $sub3) { return (Complete-HeadPlcInitStopped $res 'before the assisted raise') }
            if (-not $sub3.ok) {
                $r3 = Get-HeadPlcArmSubmitRefusal 'the assisted raise' $sub3
                $res.steps += ('the assisted raise was not sent: ' + [string]$r3.why)
            } else {
                $w3 = Wait-HeadPlcInitMove ([long]$sub3.ticket) $gen ([long]$plan3.boundMs)
                if ([string]$w3.how -ceq 'stopped') { return (Complete-HeadPlcInitStopped $res 'waiting for the assisted raise') }
                if ([string]$w3.how -ceq 'link') { return (Complete-HeadPlcInitRefusal $res 'head_plc_link_down' 'the head PLC link was lost while waiting for the assisted raise' $null $eff) }
                if ([string]$w3.state -ceq 'DONE') {
                    $res.assisted = @($plan3.nozzles)
                    $res.steps += ('raised ' + (Get-HeadPlcNozzleListText $plan3.nozzles) + ' by up to ' + [string]$plan3.margin_mm + ' mm short of its span (assisted, not homed)')
                } else {
                    $res.steps += ('the assisted raise of ' + (Get-HeadPlcNozzleListText $plan3.nozzles) + ' did not finish (last state ' + [string]$w3.state + ')')
                }
            }
        }

        # Step 4: the declarations. One SET_COUNT 0 over the ticked nozzles whose count is not valid (never axis 4 or 6), then the parked pair's host-side look.
        $f4 = Get-HeadPlcFreshFields
        if ($null -eq $f4) { return (Complete-HeadPlcInitRefusal $res 'head_plc_link_down' 'the head PLC status went stale during the reset' $null $eff) }
        $st4 = Get-HeadPlcInitState $f4 $hl.tickets $eff ([bool]$script:headPlcR8Declared)
        $toSet = @()
        $byCount = @()
        $skipped = @()
        $suspSet = @()
        foreach ($n in @($ans.declared)) {
            if ($n -gt $eff) { continue }
            $row = $null
            foreach ($rr in @($st4.rows)) { if ([int]$rr.n -eq $n) { $row = $rr } }
            if ($null -eq $row) { continue }
            # Step S11e: a tick on a nozzle whose count is valid is used only when the nozzle is known. A suspect nozzle takes the SET_COUNT 0 although its bit is set,
            # because the person's look is the only thing that says where it is; its mark is cleared below, once the status confirms the count.
            if ([bool]$row.known) { $byCount += $n; continue }
            if ([bool]$row.busy -or [bool]$row.pending) { $skipped += $n; continue }
            $toSet += $n
            if ([bool]$row.suspect) { $suspSet += $n }
        }
        $res.by_count = $byCount
        $notApplied = @()
        $notAppliedWhy = ''
        if ($skipped.Count -gt 0) { $res.steps += ('a tick on ' + (Get-HeadPlcNozzleListText $skipped) + ' was not sent: a move is still in flight on its axis') }
        if ($toSet.Count -gt 0) {
            $axes4 = @()
            foreach ($n in $toSet) { $axes4 += [long]($n - 1) }
            $sub4 = Submit-HeadPlcArmOp @{ op = 'SET_COUNT'; axes = $axes4 } $gen
            if ($null -eq $sub4) { return (Complete-HeadPlcInitStopped $res 'before SET_COUNT') }
            if (-not $sub4.ok) {
                $r4 = Get-HeadPlcArmSubmitRefusal 'SET_COUNT' $sub4
                $res.set_count_refused = [string]$r4.why
                $res.steps += ('SET_COUNT for ' + (Get-HeadPlcNozzleListText $toSet) + ' was not sent: ' + [string]$r4.why)
                $notApplied = @($toSet)
                $notAppliedWhy = 'its SET_COUNT was not sent: ' + [string]$r4.why
            } else {
                $res.asked = @($toSet)
                $w4 = Wait-HeadPlcArmTicket ([long]$sub4.ticket) $gen
                $r4w = Get-HeadPlcArmTicketRefusal 'SET_COUNT' $w4
                if ($null -ne $r4w) {
                    if ($r4w.stopped) { return (Complete-HeadPlcInitStopped $res 'waiting for SET_COUNT') }
                    if ([string]$r4w.code -ceq 'head_plc_link_down') { return (Complete-HeadPlcInitRefusal $res 'head_plc_link_down' ([string]$r4w.why) $null $eff) }
                    $res.set_count_refused = [string]$r4w.why
                    $swhy = [string]$w4.why
                    $shint = ''
                    if ($swhy -ceq 'abort_hold') { $shint = ': a nozzle whose move a stop aborted is held for plc.abort_hold_ms; press Reset again when it has passed' }
                    elseif ($swhy -ceq 'busy') { $shint = ': a move is still running on that axis' }
                    if (([string]$w4.state -ceq 'REFUSED') -and ($swhy -cne '')) {
                        $res.steps += ('SET_COUNT for ' + (Get-HeadPlcNozzleListText $toSet) + ' was refused (' + $swhy + $shint + ')')
                        $notAppliedWhy = 'its SET_COUNT was refused (' + $swhy + $shint + ')'
                    } else {
                        $res.steps += ('SET_COUNT for ' + (Get-HeadPlcNozzleListText $toSet) + ' was refused: ' + [string]$r4w.why)
                        $notAppliedWhy = 'its SET_COUNT was refused: ' + [string]$r4w.why
                    }
                    $notApplied = @($toSet)
                    # A ticket that ended REFUSED, DROPPED or EXPIRED never reached the PLC's mailbox, so no word of the operator's is held there; one that is LOST, or that
                    # timed out, may have run, and `asked` stays so that the journal row says the PLC may hold the declaration.
                    if (@('REFUSED', 'DROPPED', 'EXPIRED') -ccontains [string]$w4.state) { $res.asked = @() }
                } else {
                    $w4b = Wait-HeadPlcArm {
                        $fr = Get-HeadPlcFreshFields
                        if ($null -eq $fr) { return $false }
                        $c4 = Get-HeadPlcZCounts $fr
                        if ($null -eq $c4) { return $false }
                        foreach ($n in $toSet) {
                            if ((-not (Test-HeadPlcCountValid $fr ($n - 1))) -or ([long]$c4[$n - 1] -ne 0)) { return $false }
                        }
                        return $true
                    } $script:HeadPlcInitReadMs $gen
                    if ($w4b -ceq 'stopped') { return (Complete-HeadPlcInitStopped $res 'reading the declared counts') }
                    if ($w4b -ceq 'link') { return (Complete-HeadPlcInitRefusal $res 'head_plc_link_down' 'the head PLC link was lost while reading the declared counts' $null $eff) }
                    if ($w4b -ceq 'ok') {
                        $res.declared = @($toSet)
                        $res.steps += ('declared ' + (Get-HeadPlcNozzleListText $toSet) + ' at the top by the operator (SET_COUNT 0)')
                        # Step S11e: the only path that clears a suspect mark. The mark is cleared, the SUSPECT line is sent, and the sequence waits for a status in which the
                        # sidecar no longer reports the nozzle. A nozzle whose clearing is not confirmed is marked again and stays undeclared: fail closed.
                        if ($suspSet.Count -gt 0) {
                            $axesS = @(); foreach ($n in $suspSet) { $axesS += ($n - 1) }
                            [void](Clear-HeadPlcSuspect $axesS 'reset_declaration')
                            $w4c = Wait-HeadPlcSuspectCleared $suspSet $gen
                            if ([string]$w4c.how -ceq 'ok') {
                                $res.suspect_cleared = @($suspSet)
                                $res.steps += ('cleared the suspect mark of ' + (Get-HeadPlcNozzleListText $suspSet))
                            } else {
                                [void](Add-HeadPlcSuspect $axesS 'clear_not_confirmed' '')
                                if ([string]$w4c.how -ceq 'stopped') { return (Complete-HeadPlcInitStopped $res 'waiting for the sidecar to drop the suspect mark') }
                                if ([string]$w4c.how -ceq 'link') { return (Complete-HeadPlcInitRefusal $res 'head_plc_link_down' 'the head PLC link was lost while waiting for the sidecar to drop the suspect mark' $null $eff) }
                                $res.steps += ('the suspect mark of ' + (Get-HeadPlcNozzleListText $suspSet) + ' was not confirmed cleared by the sidecar (' + [string]$w4c.how + '), so it stays suspect')
                                $res.declared = @($toSet | Where-Object { $suspSet -notcontains $_ })
                                $notApplied = @($suspSet)
                                $notAppliedWhy = 'its SET_COUNT was accepted but the sidecar still reported it suspect, or could not be told'
                            }
                        }
                    } else {
                        $res.steps += ('SET_COUNT for ' + (Get-HeadPlcNozzleListText $toSet) + ' was accepted but the status does not show a valid count of 0')
                        $notApplied = @($toSet)
                        $notAppliedWhy = 'its SET_COUNT was accepted but the status does not show a valid count of 0'
                    }
                }
            }
        }
        if ($byCount.Count -gt 0) {
            $res.steps += ('a tick on ' + (Get-HeadPlcNozzleListText $byCount) + ' was not used: its count is valid and it is not suspect, so the PLC count decides')
        }
        $res.r8_look = [bool]$ans.r8_look
        if ($ans.r8_look) {
            $script:headPlcR8Declared = $true
            $bootNow = Get-HeadPlcNumField $f4 'boot'
            $script:headPlcR8DeclBoot = $bootNow
            $res.steps += 'declared the parked nozzles 5 and 7 at their top stop (a person''s look, host-side)'
        }
        $res.r8_declared = [bool]$script:headPlcR8Declared
        $res.boot = Get-HeadPlcNumField $f4 'boot'

        # Step 5: the valves. One masked VALVE_SET that clears every effective nozzle's bit except the kept nozzles; the belief follows the VALVE_STATE readback.
        # Step S14b (section 6.6, pending decision 1): under the drop policy no nozzle is kept, whatever cycle.json head_reset_keeps_held says, and the belief and the
        # run's held list clear only on the readback, exactly as below. Under hold nothing differs. The policy is the configured one (step 9 of the arm read it back).
        # WARNING: not a safety function; the readback is an output image, and a part counted let go is a belief of this host, not an observation of the part.
        $vpol = Get-HeadPlcResolvedValvePolicy
        $res.valve_policy = ''
        if ([bool]$vpol.ok) { $res.valve_policy = [string]$vpol.name }
        $dropPolicy = ($res.valve_policy -ceq 'drop')
        $kept = @()
        if ((-not $dropPolicy) -and ($null -ne (Get-Command Get-HeadResetKeptNozzles -ErrorAction SilentlyContinue))) { try { $kept = @(Get-HeadResetKeptNozzles) } catch { $kept = @() } }
        $clearMask = [long]0
        $clearNozzles = @()
        $keptShown = @()
        for ($n = 1; $n -le [Math]::Min($eff, 8); $n++) {
            if ($kept -contains $n) { $keptShown += $n; continue }
            $clearMask = $clearMask -bor [long](Get-HeadPlcValveMask $n)
            $clearNozzles += $n
        }
        if ($clearMask -gt 0) {
            $sub5 = Submit-HeadPlcArmOp @{ op = 'VALVE_SET'; mask = $clearMask; value = [long]0; nozzles = $clearNozzles.Count } $gen
            if ($null -eq $sub5) { return (Complete-HeadPlcInitStopped $res 'before the valve write') }
            if (-not $sub5.ok) {
                $res.valves_cleared = $false
                $res.steps += ('the valve write was not sent: ' + [string]$sub5.code + ' (' + [string]$sub5.why + ')')
            } else {
                $h5 = Wait-HeadPlcArm { Test-HeadPlcTicketReached ([long]$sub5.ticket) 'ACKED' } $script:HeadPlcInitCmdMs $gen
                if ($h5 -ceq 'stopped') { return (Complete-HeadPlcInitStopped $res 'waiting for the valve write') }
                if ($h5 -ceq 'link') { return (Complete-HeadPlcInitRefusal $res 'head_plc_link_down' 'the head PLC link was lost while waiting for the valve write' $null $eff) }
                $t5 = $hl.tickets[[string]$sub5.ticket]
                $s5 = ''
                if ($null -ne $t5) { $s5 = [string]$t5.state }
                if ((Get-HeadPlcTicketRank $s5) -lt 4) {
                    $res.valves_cleared = $false
                    $res.steps += ('the valve write was not confirmed (last state ' + $s5 + ')')
                } else {
                    $h5b = Wait-HeadPlcArm {
                        $fr = Get-HeadPlcFreshFields
                        if ($null -eq $fr) { return $false }
                        $vs = Get-HeadPlcNumField $fr 'valve_state'
                        if ($vs -lt 0) { return $false }
                        return (($vs -band $clearMask) -eq 0)
                    } $script:HeadPlcInitReadMs $gen
                    if ($h5b -ceq 'stopped') { return (Complete-HeadPlcInitStopped $res 'reading the valve state') }
                    if ($h5b -ceq 'link') { return (Complete-HeadPlcInitRefusal $res 'head_plc_link_down' 'the head PLC link was lost while reading the valve state' $null $eff) }
                    if ($h5b -ceq 'ok') {
                        $res.cleared = @($clearNozzles)
                        # g1-29: VALVE_STATE is the PLC's output image, not a pressure reading, so the step says what was commanded and what was read back, and it names the nozzles it left open.
                        $keptText = ''
                        if (@($keptShown).Count -gt 0) { $keptText = '; kept open: ' + (Get-HeadPlcNozzleListText $keptShown) }
                        $res.steps += ('commanded closed and read back as off in the output image: the vacuum valves of ' + (Get-HeadPlcNozzleListText $clearNozzles) + $(if ($dropPolicy) { ' (drop policy: no nozzle is kept open)' } else { '' }) + $keptText)
                        foreach ($n in $clearNozzles) {
                            if (($null -ne $machineState) -and ($null -ne $machineState.valves)) { $machineState.valves["v_$n"] = $false }
                            if ($null -ne (Get-Command Resolve-RunAfterHeadReset -ErrorAction SilentlyContinue)) { try { [void](Resolve-RunAfterHeadReset $n) } catch { } }
                        }
                    } else {
                        $res.valves_cleared = $false
                        $res.steps += 'the valve state does not read back as clear, so no vacuum is believed closed'
                    }
                }
            }
        } elseif (@($keptShown).Count -gt 0) {
            $res.steps += ('no vacuum valve was commanded closed; kept open: ' + (Get-HeadPlcNozzleListText $keptShown))
        }

        # Step 7: the result, from a last fresh status. The window is closed in the finally (step 6).
        $f7 = Get-HeadPlcFreshFields
        if ($null -eq $f7) { return (Complete-HeadPlcInitRefusal $res 'head_plc_link_down' 'the head PLC status went stale at the end of the reset' $null $eff) }
        $st7 = Get-HeadPlcInitState $f7 $hl.tickets $eff ([bool]$script:headPlcR8Declared)
        $res.homed = @($st7.homed)
        $res.undeclared = @($st7.undeclared)
        $res.missing = @($st7.undeclared)
        $res.reasons = $st7.reasons
        # A nozzle the operator ticked whose SET_COUNT did not take effect is told so, not that its height is unknown for want of a tick.
        foreach ($na in @($notApplied)) {
            if (@($res.undeclared) -contains [int]$na) { $res.reasons[[string]$na] = ('ticked, but ' + $notAppliedWhy) }
        }
        $res.ok = $true
        $parts = @($res.steps)
        $text = 'Head PLC reset done: '
        if ($parts.Count -gt 0) { $text = $text + ($parts -join '; ') + '.' } else { $text = $text + 'nothing needed raising or declaring.' }
        $text = $text + ' ' + [string]$res.homed.Count + ' of ' + [string]$eff + ' nozzles are at 0 with a valid count.'
        if ($res.undeclared.Count -gt 0) {
            $why7 = @()
            foreach ($n in $res.undeclared) { $why7 += ('nozzle ' + [string]$n + ': ' + [string]$st7.reasons[[string]$n]) }
            $list7 = @(); foreach ($n in $res.undeclared) { $list7 += [string]$n }
            $text = $text + ' NOT homed: nozzle ' + ($list7 -join ', ') + ' - not declared at the top (' + ($why7 -join '; ') + ').'
        }
        $res.msg = $text
        $res.homed_state = $st7
        Update-HeadPlcInitBeliefs $res
        return $res
    } catch {
        $res.ok = $false
        $res.code = 'head_plc_not_armed'
        $res.undeclared = @(Get-HeadPlcAllUndeclared $eff ([bool]$script:headPlcR8Declared))
        $res.missing = $res.undeclared
        $res.msg = 'Head PLC reset NOT done: the sequence stopped on an error: ' + $_.Exception.Message
        return $res
    } finally {
        if (($null -ne $hl) -and [bool]$hl.resetWin) { try { Set-HeadPlcResetWindow $false } catch { } }
        # The row of head.reset_declared on every path: a stop or a refusal after a SET_COUNT was accepted still left the PLC holding a person's word. The server writes it.
        try { $res.journal = New-HeadPlcInitJournalRow $res } catch { $res.journal = $null }
    }
}

# The server's own beliefs after the sequence: the nozzles at 0 with a valid count are believed at the top (z_heights 0, the hold of an unsent move
# superseded), and the others are the unhomed ones. Touches $machineState only when the server has defined it. A throw changes nothing further.
function Update-HeadPlcInitBeliefs($res) {
    if ($null -eq $machineState) { return }
    try {
        foreach ($n in @($res.homed)) {
            if ($null -ne $machineState.z_heights) { $machineState.z_heights["z_$n"] = 0 }
            if ($null -ne (Get-Command Set-NozzleZBeliefSuperseded -ErrorAction SilentlyContinue)) { Set-NozzleZBeliefSuperseded ([int]$n) }
        }
        # The parked pair, once a person has looked (decision 17, option A), is believed at its top; it never moves under the head PLC. A host belief only.
        if ([bool]$res.r8_declared) {
            foreach ($pn in @($script:HeadPlcParkedNozzles)) {
                if ([int]$pn -gt [int]$res.eff) { continue }
                if ($null -ne $machineState.z_heights) { $machineState.z_heights["z_$pn"] = 0 }
                if ($null -ne (Get-Command Set-NozzleZBeliefSuperseded -ErrorAction SilentlyContinue)) { Set-NozzleZBeliefSuperseded ([int]$pn) }
            }
        }
        $machineState.z_unhomed = @($res.undeclared)
        if ((@($res.homed).Count -gt 0) -or [bool]$res.r8_declared) { $machineState.z_homed = $true }
    } catch { }
}

# head.reset_declared (section 8.4, step S11d): the row of a sequence that raised or declared a nozzle, built here and written by the server (headplc.ps1 writes
# no journal row: scripts/test_head_backend_isolation.ps1, check 7). Returns $null when the sequence declared, asked for, raised or looked at nothing, else
# @{ text; data }. The row records the route, the nozzles declared with SET_COUNT 0 (declared, confirmed by the status; asked, the SET_COUNT was accepted for
# submit whether or not the status confirmed it), the nozzles raised by count, the nozzles a tick named that the PLC count decided instead, the parked look and
# the BOOT_COUNT. The server has no operator identity, so the row says the declaration was the operator's tick on the Reset dialog and records no person.
# Pure. WARNING: a row records what the operator said and what the PLC reported, not a measurement of any lift.
function New-HeadPlcInitJournalRow($res) {
    # Step S11e: a result built without the field has none (@($null) would count as one element).
    $suspCleared = @()
    if ($null -ne $res.suspect_cleared) { $suspCleared = @($res.suspect_cleared) }
    $any = ((@($res.declared).Count + @($res.asked).Count + @($res.raised).Count + @($res.assisted).Count + @($res.by_count).Count + $suspCleared.Count) -gt 0) -or [bool]$res.r8_look
    if (-not $any) { return $null }
    $by = 'operator tick in the Reset dialog'
    if ([string]$res.source -cne 'reset') { $by = 'no dialog: this route carries no tick' }
    $clauses = @()
    if (@($res.declared).Count -gt 0) { $clauses += ('declared ' + (Get-HeadPlcNozzleListText $res.declared) + ' at the top (SET_COUNT 0)') }
    if ((@($res.asked).Count -gt 0) -and (@($res.declared).Count -eq 0)) { $clauses += ('SET_COUNT 0 was sent for ' + (Get-HeadPlcNozzleListText $res.asked) + ' and the status did not confirm it') }
    if (@($res.raised).Count -gt 0) { $clauses += ('raised ' + (Get-HeadPlcNozzleListText $res.raised) + ' by count') }
    if (@($res.assisted).Count -gt 0) { $clauses += ('raised ' + (Get-HeadPlcNozzleListText $res.assisted) + ' by the assisted raise (not homed)') }
    if (@($res.by_count).Count -gt 0) { $clauses += ('a tick on ' + (Get-HeadPlcNozzleListText $res.by_count) + ' was not used, its count was valid') }
    if ($suspCleared.Count -gt 0) { $clauses += ('the suspect mark of ' + (Get-HeadPlcNozzleListText $suspCleared) + ' cleared') }
    if ([bool]$res.r8_look) { $clauses += 'the parked nozzles 5 and 7 declared by a look' }
    $text = 'Head PLC reset: ' + ($clauses -join ', ') + '.'
    $data = @{ via = [string]$res.source; declared = @($res.declared); asked = @($res.asked); raised = @($res.raised); assisted = @($res.assisted); by_count = @($res.by_count)
        r8_parked = [bool]$res.r8_look; boot = $res.boot; by = $by; undeclared = @($res.undeclared); timed_out = [bool]$res.timed_out; valves_cleared = [bool]$res.valves_cleared
        stopped = [bool]$res.stopped; ok = [bool]$res.ok; suspect_cleared = $suspCleared; valve_policy = [string]$res.valve_policy }
    return @{ text = $text; data = $data }
}

# What a route does with the sequence's result (sections 4.2 and 4.3): $null when the route may go on, else @{ code; text }. A refusal of the sequence is
# answered with its own code. A non-empty `undeclared` is answered with nozzle_not_declared, which names each nozzle and what clears it. $lead begins the text.
# A stop is not handled here: the homing route's stop branch reads the result's message before it calls this. Pure.
function Get-HeadPlcInitStop($hi, [string]$lead) {
    if ($null -eq $hi) { return @{ code = 'head_plc_not_armed'; text = ($lead + 'the head PLC reset gave no result') } }
    if (-not [bool]$hi.ok) {
        $code = [string]$hi.code
        if ($code -ceq '') { $code = 'head_plc_not_armed' }
        return @{ code = $code; text = ($lead + [string]$hi.msg) }
    }
    $und = @()
    if ($null -ne $hi.undeclared) { $und = @($hi.undeclared) }
    if ($und.Count -eq 0) { return $null }
    $parts = @()
    foreach ($n in $und) {
        $why = ''
        if (($null -ne $hi.reasons) -and $hi.reasons.ContainsKey([string]$n)) { $why = [string]$hi.reasons[[string]$n] }
        if ($why -eq '') { $why = 'its height is not declared' }
        $parts += ('nozzle ' + [string]$n + ' (' + $why + ')')
    }
    $text = $lead + (Get-HeadPlcNozzleListText $und) + ' not declared at the top: ' + ($parts -join '; ') + '. What clears it: look at the nozzle, tick "I have looked" for it in the Reset dialog, and press Reset again. Nothing moved on the gantry.'
    return @{ code = 'nozzle_not_declared'; text = $text }
}

# The part of /api/status the Reset dialog reads (section 4.3, a subset of section 8.1's head_plc block): the PLC's state, BOOT_COUNT and the acknowledged value,
# the unconfirmed command, the latched fault, each nozzle's count and what the Reset will do with it, the parked pair and whether its look is current, and
# whether the assisted raise is offered. $null when the backend is not a head PLC. Reads the link and sends nothing. WARNING: a report of what the PLC said, not
# a measurement of any lift, valve or nozzle, and not a safety indication.
function Get-HeadPlcStatusBlock {
    $b = [string]$script:headBackend
    if (($b -cne 'plc-sim') -and ($b -cne 'plc-bench')) { return $null }
    $hl = $script:headLink
    $cnt = 0
    if ($null -ne $headCfg) { try { $cnt = [int]$headCfg.nozzle_count } catch { $cnt = 0 } }
    $eff = Get-HeadPlcEffectiveNozzleCount $cnt
    if ($eff -lt 1) { $eff = 8 }
    $blk = @{ active = $true; backend = $b; st_fresh = $false; link_up = $false; state = ''; boot = [long]-1; boot_ack = [long]-1; restart = $false; epoch = [long]-1
        fault = $null; unresolved = $null; nozzles = @(); raise = @(); unknown = @(); undeclared = @(); parked = @(); r8_declared = [bool]$script:headPlcR8Declared
        assisted = @{ offered = $false; margin_mm = $null }; window_open = $false; effective_nozzles = $eff; suspect = (Get-HeadPlcSuspectSummary $null)
        valve_policy = (Get-HeadPlcValvePolicyStatus $null 0.0) }
    if ($null -eq $hl) { return $blk }
    $blk.link_up = [bool]$hl.linkUp
    $blk.window_open = [bool]$hl.resetWin
    $fi = Get-HeadPlcArmFindings $hl $script:headPlcBootAck
    $blk.boot_ack = [long]$fi.ack
    if ($fi.unresolved) { $blk.unresolved = @{ seq = [string]$fi.seq; op = [string]$fi.op; consumed = [bool]$fi.consumed; unknown = [bool]$fi.unknown } }
    $f = $null
    if (($null -ne $hl.st) -and (-not (Test-HeadPlcStStale $hl ([double](Get-MonoMs))))) { $f = $hl.st.fields; $blk.st_fresh = $true }
    if ($null -ne $f) {
        $blk.state = [string]$f['state']
        $blk.boot = Get-HeadPlcNumField $f 'boot'
        $blk.epoch = Get-HeadPlcNumField $f 'epoch'
        $blk.restart = [bool]$fi.restart
        if ($fi.fault) { $blk.fault = @{ code = [long]$fi.fcode; text = (Get-HeadPlcFaultWords $fi) } }
    }
    $blk.suspect = Get-HeadPlcSuspectSummary $f
    # Step S14b (section 8.1): the vacuum-on-stop policy as configured, and whether the PLC's ACTIVE_VALVE_POLICY reads back as it (the check of step 9 of the arm). A report, not a measurement.
    $blk.valve_policy = Get-HeadPlcValvePolicyStatus $hl ([double](Get-MonoMs))
    $st = Get-HeadPlcInitState $f $hl.tickets $eff ([bool]$script:headPlcR8Declared)
    $rows = @()
    foreach ($r in @($st.rows)) {
        $why = ''
        if ($st.reasons.ContainsKey([string]$r.n)) { $why = [string]$st.reasons[[string]$r.n] }
        # Step S11e (sections 4.1 and 8.1): suspect and its cause, known (COUNT_VALID and not suspect) and unhomed. A parked nozzle is neither known nor unhomed here: its
        # declaration is r8_declared. cv is still the PLC's bit.
        $sc = ''
        if ([bool]$r.suspect) { $sc = [string]$blk.suspect.causes[[string]$r.n] }
        $unh = ((-not [bool]$r.parked) -and (-not [bool]$r.known))
        $rows += @{ n = [int]$r.n; parked = [bool]$r.parked; cv = [bool]$r.cv; count = [long]$r.count; homed = [bool]$r.homed; raise = [bool]$r.raise; reason = $why
            suspect = [bool]$r.suspect; suspect_cause = $sc; known = [bool]$r.known; unhomed = $unh }
    }
    $blk.nozzles = $rows
    $blk.raise = @($st.raise)
    $blk.unknown = @($st.unknown)
    $blk.undeclared = @($st.undeclared)
    foreach ($n in @($script:HeadPlcParkedNozzles)) { if ([int]$n -le $eff) { $blk.parked += [int]$n } }
    $mm = Get-HeadPropertyValue $script:headPlcCfg 'abort_run_on_max_mm'
    if (($null -ne $mm) -and (-not ($mm -is [bool])) -and [regex]::IsMatch([string]$mm, '^[0-9]+(\.[0-9]+)?$') -and ([double][string]$mm -gt 0)) {
        $blk.assisted = @{ offered = $true; margin_mm = [double][string]$mm }
    }
    return $blk
}
