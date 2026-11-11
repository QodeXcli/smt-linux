#!/usr/bin/env python3
"""mock_plc.py: an IDEALISED scan model of the head PLC ladder, built from regmap.json (HRI v1).

STATUS
  PROPOSAL tooling. Not compiled or run on any PLC. This file is the executable semantic twin of
  head-plc/INTERFACE.md (the contract); the ladder that will implement the same semantics does not
  exist yet and cannot be compiled here (no GX Works2). It has only ever been run against
  head-plc/host/plc_link.py and its own tests, on loopback or in-process. It says NOTHING about the
  real clone board: a green test here proves the host code matches this model of the contract,
  never that the board behaves like it.

WHAT IS MODELLED (CONTRACT: INTERFACE.md and regmap.json are the source)
  first-scan init, heartbeat, boot counter, SEQ accept / retransmission / gap rules, the check word,
  rejection priority, the gating matrix, STOP_REQ consumption by subtraction, the stop latch and
  epoch, the host watchdog, valve policy hold / drop, ARM config latching, per-axis moves, DONE_SEQ.

WHAT IS IDEALISED OR INVENTED (CLONE-DEPENDENT: every item below is UNKNOWN for the real board)
  scan time and END-per-request servicing        configurable here; the clone's values are UNKNOWN
  atomicity of a block write against the scan    modelled as atomic unless a tear is injected
  Modbus D-to-register offset, unit id, limits   configurable guesses (offset 0, unit 1, 125/123)
  coil / discrete-input map (M, Y, X)            PRECEDENT from another clone family, octal indexing INFERRED
  output state at STOP, power-up, fault          configurable (power_up_outputs, freeze(outputs_to=))
  retention                                      configurable ('latched', 'none', 'all')
  pulse generation                               IDEALISED trapezoid, an exact pulse tally, no jitter,
                                                 no lost steps, NO pulses after a stop (except with
                                                 guess_decel_on_abort below), no ramp unit.
                                                 It models nothing of the clone's pulse engine.
  body="guess_ms" (optional, added 2026-11-02)   a model of the best-estimate build's motion body
                                                 (INTERFACE.md section 7.2): after module A accepts a
                                                 move, the speed, count and ramp-time window is applied
                                                 and a refusal becomes a PULSE_ENGINE fault with the
                                                 reason kept in guess_reason (the build's D1100+a). It
                                                 is written by the same author as the build: a model of
                                                 the build as section 7.2 states it, never of the board.
  guess_decel_on_abort=True (guess_ms only)      after an abort the axis's hardware pulse train runs on and
                                                 decelerates to a stop at the move's own acceleration (the
                                                 drive rung OFF, a decelerated stop, DOC), as if the +9
                                                 pulse stop command did not stop it at once (GUESS either
                                                 way; bench T8 and T15 decide). A move request on that axis
                                                 while its train still runs is refused with reason 4
                                                 (BUSY): PULSE_ENGINE fault, no pulse, never DONE. Default
                                                 False: the train is cut at the abort, as before.
  CAP words                                      contract default is 0 (ARM refused). ILLUSTRATIVE_CAPS
                                                 are invented numbers for tests, NOT measured.
  connection limit behaviour                     accept then close when over the limit (a guess)

SAFETY: the mock adds no safety function and models none. Nothing here touches hardware: the TCP
server binds loopback only and refuses any other host.
"""
from __future__ import annotations

import collections
import json
import math
import os
import socket
import struct
import sys
import threading
import time
import types

HERE = os.path.dirname(os.path.abspath(__file__))
REGMAP_PATH = os.path.normpath(os.path.join(HERE, os.pardir, "regmap.json"))

# Invented ceilings so a test can ARM. NOT measured, NOT from the board (the contract default is 0).
ILLUSTRATIVE_CAPS = (20000, 200000, 40000, 400000)  # Z speed, Z accel, R speed, R accel

# The window of the best-estimate build (INTERFACE.md 7.2), as ladder/axis_pins.guess.json states it (speed and count
# DOC, ramp time GUESS). A test checks these against that file so the two cannot drift apart silently.
GUESS_MS_WINDOW = {"speed_hz_min": 10, "speed_hz_max": 200000, "count_abs_max": 999999,
                   "ramp_time_ms_min": 50, "ramp_time_ms_max": 5000}
GUESS_MS_CAPS = (200000, 4000000, 200000, 4000000)   # the build's four ceilings (GUESS pulse-engine numbers, not mechanics)
# D1100+a of the build. RANGE and BUSY are modelled; BUSY only matters with guess_decel_on_abort=True, since otherwise
# no train runs on after an abort. READBACK and START_TIMEOUT are not modelled (every word keeps its value, every
# channel starts).
GUESS_REASON = {"NONE": 0, "RANGE": 1, "READBACK": 2, "START_TIMEOUT": 3, "BUSY": 4}

LOOPBACK_HOSTS = ("127.0.0.1", "::1", "localhost")

# Coil / discrete-input space (PRECEDENT: another clone family, octal indexing INFERRED).
COIL_Y_BASE = 8192       # Y0
COIL_X_BASE = 8448       # X0, read only
COIL_SPACE = 8704


def load_regmap(path=None):
    with open(path or REGMAP_PATH, "r", encoding="utf-8") as f:
        return json.load(f)


def check_word(words, seed=0xA5A5):
    """Seeded 16-bit sum (INTERFACE.md section 4.3). Independent of plc_link's copy on purpose."""
    s = seed & 0xFFFF
    for w in words:
        s = (s + (int(w) & 0xFFFF)) & 0xFFFF
    return s


def split32(v):
    v &= 0xFFFFFFFF
    return [v & 0xFFFF, v >> 16]


def join_u32(lo, hi):
    return ((hi & 0xFFFF) << 16) | (lo & 0xFFFF)


def join_i32(lo, hi):
    v = join_u32(lo, hi)
    return v - (1 << 32) if v & 0x80000000 else v


class ContractMap:
    """Names, addresses, codes and defaults, all read from regmap.json."""

    def __init__(self, rm):
        self.rm = rm
        c = rm["contract"]
        self.magic, self.version, self.layout_id = c["magic"], c["version"], c["layout_id"]
        self.seed = rm["check_word"]["seed"]
        self.d_lo, self.d_hi = rm["device"]["d_lo"], rm["device"]["d_hi"]
        self.regs = {e["name"]: e for e in rm["registers"]}
        self.A = types.SimpleNamespace(**{n: e["addr"] for n, e in self.regs.items()})
        arr = {a["name"]: a for a in rm["arrays"]}
        self.ax_cmd_base, self.ax_cmd_stride = arr["AX_CMD"]["base"], arr["AX_CMD"]["stride"]
        self.ax_st_base, self.ax_st_stride = arr["AX_STATUS"]["base"], arr["AX_STATUS"]["stride"]
        self.n_axes = arr["AX_CMD"]["count"]
        self.E = {e["name"]: e["code"] for e in rm["errors"]}
        self.E_name = {e["code"]: e["name"] for e in rm["errors"]}
        self.OP = {o["name"]: o["code"] for o in rm["opcodes"]}
        self.OP_name = {o["code"]: o["name"] for o in rm["opcodes"]}
        self.ST = {b["name"]: b["bit"] for b in rm["bitfields"]["state"]}
        self.AXB = {b["name"]: b["bit"] for b in rm["bitfields"]["axis_state"]}
        en = rm["enums"]
        self.CAUSE = {e["name"]: e["code"] for e in en["stop_cause"]}
        self.CAUSE_name = {e["code"]: e["name"] for e in en["stop_cause"]}
        self.FAULT = {e["name"]: e["code"] for e in en["fault_code"]}
        self.POLICY = {e["name"]: e["code"] for e in en["valve_policy"]}
        self.ACKST = {e["name"]: e["code"] for e in en["ack_status"]}
        self.latched_lo = rm["device"]["latched_class_range"]["lo"]
        self.latched_hi = rm["device"]["latched_class_range"]["hi"]
        self.groups = {g["name"]: (g["addr"], g["words"]) for g in rm["read_groups"]}

    def ax_cmd(self, a):
        return self.ax_cmd_base + self.ax_cmd_stride * a

    def ax_status(self, a):
        return self.ax_st_base + self.ax_st_stride * a

    def defaults(self):
        """addr -> word for every contract word the first scan initialises."""
        out = {}
        for e in self.rm["registers"]:
            if e.get("no_first_scan_init"):
                continue
            v = e["default"]
            if e["width"] == 2:
                for i, w in enumerate(split32(v)):
                    out[e["addr"] + i] = w
            else:
                out[e["addr"]] = v & 0xFFFF
        for r in self.rm["reserved"]:
            for i in range(r["width"]):
                out[r["addr"] + i] = 0
        for a in self.rm["arrays"]:
            for i in range(a["count"]):
                for f in a["fields"]:
                    base = a["base"] + a["stride"] * i + f["offset"]
                    for j, w in enumerate(split32(f["default"]) if f["width"] == 2 else [f["default"] & 0xFFFF]):
                        out[base + j] = w
        return out


# ------------------------------------------------------------------------------------------------
# Clocks
# ------------------------------------------------------------------------------------------------
class _Task:
    def __init__(self, clock, period_us, fn, name):
        self.clock, self.period_us, self.fn, self.name = clock, period_us, fn, name
        self.next_us = clock.now_us() + period_us
        self.busy = False
        self.cancelled = False
        self.runs = 0

    def cancel(self):
        self.cancelled = True

    def fire(self, now_us):
        self.next_us += self.period_us
        self.busy = True
        try:
            self.runs += 1
            self.fn()
        finally:
            self.busy = False


class FakeClock:
    """Deterministic time in integer microseconds. Nothing sleeps for real.

    Single-threaded cooperative scheduling: anything that waits (sleep, an in-process channel waiting
    for a response) calls run_until(), which fires attached tickers (the PLC scan) and periodic tasks
    in time order. A task may itself wait; a task never re-enters itself."""

    def __init__(self, start_s=1000.0):
        self._us = int(round(start_s * 1e6))
        self._tickers = []
        self._tasks = []

    def now_us(self):
        return self._us

    def monotonic(self):
        return self._us / 1e6

    def sleep(self, seconds):
        self.advance(seconds)

    def advance(self, seconds):
        self.run_until(self._us + int(round(seconds * 1e6)))

    def attach(self, ticker):
        self._tickers.append(ticker)

    def every(self, period_s, fn, name=""):
        t = _Task(self, int(round(period_s * 1e6)), fn, name)
        self._tasks.append(t)
        return t

    def _next(self, limit_us):
        best = None
        for tk in self._tickers:
            t = tk.next_event_us()
            if t is not None and t <= limit_us and (best is None or t < best[0]):
                best = (t, tk)
        for task in self._tasks:
            if task.cancelled or task.busy:
                continue
            if task.next_us <= limit_us and (best is None or task.next_us < best[0]):
                best = (task.next_us, task)
        return best

    def run_until(self, target_us, until=None):
        """Fire events up to target_us. Returns early (True) when until() becomes true."""
        while True:
            if until is not None and until():
                return True
            ev = self._next(target_us)
            if ev is None:
                break
            t, obj = ev
            if t > self._us:
                self._us = t
            obj.fire(self._us)
        if self._us < target_us:
            self._us = target_us
        return bool(until()) if until is not None else False


class RealClock:
    """Wall-clock time. The scan runs on MockPlc.start()'s thread, so attach() has nothing to register."""

    def attach(self, ticker):
        pass

    def now_us(self):
        return int(time.monotonic() * 1e6)

    def monotonic(self):
        return time.monotonic()

    def sleep(self, seconds):
        time.sleep(seconds)


# ------------------------------------------------------------------------------------------------
# Axis: IDEALISED trapezoid and exact pulse tally. Models nothing of the real clone.
# ------------------------------------------------------------------------------------------------
class Axis:
    def __init__(self, idx):
        self.idx = idx
        self.emitted = 0          # physical pulses ever emitted (test counter, survives a restart)
        self.reset()

    def reset(self):
        self.count = 0
        self.valid = False
        self.busy = False
        self.done = False
        self.aborted = False
        self.err = 0
        self.start_us = 0
        self.start_count = 0
        self.dir = 1
        self.dist = 0
        self.issued = 0
        self.speed = self.accel = 0
        self.t_acc = self.t_cruise = self.v_pk = self.total_s = 0.0
        # a train still decelerating after an abort (MockPlc(guess_decel_on_abort=True) only): the channel's hardware
        # busy flag is ON until hw_until_us; 0 means no train runs on
        self.hw_until_us = self.hw_start_us = 0
        self.hw_v0 = self.hw_a = 0.0
        self.hw_left = self.hw_issued = 0

    @property
    def fault(self):
        return self.err != 0

    def start(self, now_us, delta, speed, accel):
        self.dist, self.dir = abs(delta), (1 if delta >= 0 else -1)
        self.start_us, self.start_count, self.issued = now_us, self.count, 0
        self.speed, self.accel = speed, accel
        v, a, d = float(speed), float(accel), float(self.dist)
        if self.dist == 0:
            self.t_acc = self.t_cruise = self.v_pk = self.total_s = 0.0
            self.busy, self.done = False, True
            return
        d_acc = v * v / (2.0 * a)
        if d >= 2.0 * d_acc:
            self.v_pk, self.t_acc, self.t_cruise = v, v / a, (d - 2.0 * d_acc) / v
        else:
            self.v_pk = math.sqrt(a * d)
            self.t_acc, self.t_cruise = self.v_pk / a, 0.0
        self.total_s = 2.0 * self.t_acc + self.t_cruise
        self.busy, self.done = True, False

    def pulses_at(self, t):
        if t >= self.total_s:
            return self.dist
        a = float(self.accel)
        if t <= self.t_acc:
            s = 0.5 * a * t * t
        elif t <= self.t_acc + self.t_cruise:
            s = 0.5 * a * self.t_acc ** 2 + self.v_pk * (t - self.t_acc)
        else:
            tr = self.total_s - t
            s = self.dist - 0.5 * a * tr * tr
        return min(self.dist, max(0, int(s)))

    def update(self, now_us):
        if not self.busy:
            return
        n = self.pulses_at((now_us - self.start_us) / 1e6)
        self.emitted += n - self.issued
        self.issued = n
        self.count = self.start_count + self.dir * n
        if n >= self.dist:
            self.busy, self.done = False, True

    def velocity_at(self, t):
        """Pulse rate of the trapezoid t seconds after the start, pulses/s."""
        if t <= 0 or t >= self.total_s:
            return 0.0
        a = float(self.accel)
        if t <= self.t_acc:
            return a * t
        if t <= self.t_acc + self.t_cruise:
            return self.v_pk
        return a * (self.total_s - t)

    def abort(self, now_us=None, run_on=False):
        """Idealised: the pulse train is cut where it is. With run_on (MockPlc(guess_decel_on_abort=True)) the train
        instead decelerates from its rate at the abort to a stop at the move's own acceleration, never past the end of
        the move, and the channel's hardware busy flag stays ON until then. Either way the contract view is the same:
        BUSY and DONE clear, ABORTED set, COUNT_VALID clear, and the reported count stays where the abort left it.
        A real stop is CLONE-DEPENDENT (bench T8)."""
        if run_on and now_us is not None and self.accel:
            v0 = self.velocity_at((now_us - self.start_us) / 1e6)
            if v0 > 0:
                self.hw_start_us, self.hw_v0, self.hw_a, self.hw_issued = now_us, v0, float(self.accel), 0
                self.hw_left = max(0, self.dist - self.issued)
                self.hw_until_us = now_us + max(1, int(math.ceil(v0 / self.hw_a * 1e6)))
        self.busy, self.done, self.aborted, self.valid = False, False, True, False

    def hw_running(self, now_us):
        """The channel's hardware busy flag: ON while a train runs on after an abort."""
        return now_us < self.hw_until_us

    def run_on(self, now_us):
        """Tally the pulses of a train decelerating after an abort into emitted (the physical test counter)."""
        if not self.hw_until_us:
            return
        t = (min(now_us, self.hw_until_us) - self.hw_start_us) / 1e6
        n = min(self.hw_left, max(self.hw_issued, int(self.hw_v0 * t - 0.5 * self.hw_a * t * t)))
        self.emitted += n - self.hw_issued
        self.hw_issued = n
        if now_us >= self.hw_until_us:
            self.hw_until_us = 0


# ------------------------------------------------------------------------------------------------
# Connections and requests
# ------------------------------------------------------------------------------------------------
class Conn:
    def __init__(self, cid, name, kind, peer=None):
        self.id, self.name, self.kind, self.peer = cid, name or ("conn%d" % cid), kind, peer
        self.alive = True
        self.over_limit = False
        self.blocked = False
        self.rx = bytearray()
        self.out = bytearray()
        self.sock = None
        self.delay_us = 0
        self.delay_left = None
        self.served = 0

    def __repr__(self):
        return "<Conn %d %s %s%s>" % (self.id, self.name, "alive" if self.alive else "dead", " BLOCKED" if self.blocked else "")


class Request:
    def __init__(self, conn, raw, arrival_us, eligible_us):
        self.conn, self.raw, self.arrival_us, self.eligible_us = conn, raw, arrival_us, eligible_us
        self.resp = None
        self.done = threading.Event()


class Decoded:
    """A decoded request: what it touches, for fault matching and for serving."""

    def __init__(self, **kw):
        self.kind = "other"      # 'read' | 'write'
        self.space = "reg"       # 'reg' | 'coil'
        self.fc = 0
        self.addr = 0            # D number for reg space, coil address for coil space
        self.qty = 0
        self.values = []
        self.exc = None
        self.tid = self.uid = 0
        self.single = False
        self.sub = 0
        self.__dict__.update(kw)

    def touches(self, d):
        return self.space == "reg" and self.addr <= d < self.addr + max(self.qty, 1)


MB_EXC_FUNCTION, MB_EXC_ADDRESS, MB_EXC_VALUE, MB_EXC_DEVICE = 1, 2, 3, 4


class MockPlc:
    """Scan-model PLC. One scan = ladder stages 1-5 (or stage 0 on the first scan), then END, where up
    to requests_per_end queued requests are served. A write confirmed by its response is therefore
    visible to the ladder no later than the next scan (assumption A5)."""

    def __init__(self, clock=None, scan_ms=5.0, requests_per_end=1, caps=None, regmap=None,
                 default_valve_policy=None, retain="latched", power_up_outputs=0, max_connections=4,
                 unit_id=1, modbus_offset=0, mc_offset=0, max_read_regs=125, max_write_regs=123,
                 check_invariants=True, answer_in_stop=True, valve_y_base=0o40, home_x_base=0,
                 apply_after_close=False, body="ideal", guess_window=None, guess_decel_on_abort=False):
        self.rm = regmap if isinstance(regmap, dict) else load_regmap(regmap)
        self.C = ContractMap(self.rm)
        self.clock = clock if clock is not None else FakeClock()
        self.scan_us = max(1, int(round(scan_ms * 1000)))
        self.requests_per_end = max(1, int(requests_per_end))
        self.caps = tuple(caps) if caps is not None else (0, 0, 0, 0)
        if retain not in ("latched", "none", "all"):
            raise ValueError("retain must be 'latched', 'none' or 'all'")
        self.retain = retain
        self.power_up_outputs = power_up_outputs & 0xFF
        self.max_connections = max_connections
        self.unit_id, self.modbus_offset, self.mc_offset = unit_id, modbus_offset, mc_offset
        self.max_read_regs, self.max_write_regs = max_read_regs, max_write_regs
        self.check_invariants = check_invariants
        self.answer_in_stop = answer_in_stop
        self.gap_log = []          # every SEQ the mailbox refused as a gap. REJECT_SEQ == 0 cannot tell "never" from "SEQ 0".
        # CLONE-DEPENDENT, UNKNOWN: is a request that already reached the PLC still applied after the
        # client closed the connection? False: dropped. True: applied (the stale-frame case).
        self.apply_after_close = apply_after_close
        self.valve_y_base, self.home_x_base = valve_y_base, home_x_base
        if body not in ("ideal", "guess_ms"):
            raise ValueError("body must be 'ideal' or 'guess_ms'")
        self.body = body
        if guess_decel_on_abort and body != "guess_ms":
            raise ValueError("guess_decel_on_abort models the best-estimate build and needs body='guess_ms'")
        # GUESS either way: True = after an abort the hardware train decelerates to a stop instead of being cut (the
        # drive rung OFF without an effective +9 pulse stop command), so the channel's busy flag stays ON for that ramp
        self.guess_decel_on_abort = bool(guess_decel_on_abort)
        self.guess_window = dict(GUESS_MS_WINDOW, **(guess_window or {}))
        self.guess_reason = [0] * 16       # the build's D1100+a: reason of the last refusal of axis a (guess_ms only)
        self.guess_ramp_ms = [0] * 16      # the build's D1072+a: last ramp time of axis a, ms (guess_ms only)
        pol = self.C.regs["CFG_VALVE_POLICY"]["default"] if default_valve_policy is None else default_valve_policy
        self.boot_policy = pol

        self.lock = threading.RLock()
        self.d = [0] * (self.C.d_hi + 1)
        self.bits = bytearray(COIL_SPACE)
        self.axes = [Axis(i) for i in range(self.C.n_axes)]
        self.conns = []
        self.queue = collections.deque()
        self.rules = []
        self.late = []
        self.hook_after_sample = None
        self.requests_log = collections.deque(maxlen=50000)
        self.write_log = collections.deque(maxlen=50000)   # (conn name, D addr, value) per applied register word
        self.executed = []        # accepted commands: dict(seq, opcode, name, mask, axes)
        self.consumed = []        # every consumed command, accepted or rejected
        self.errors = []
        self.scans = 0
        self.boots = 0
        self.outputs = 0
        self.home_inputs = 0
        self.reachable = True
        self.answering = True
        self.frozen = False
        self._cid = 0
        self._servers = []
        self._threads = []
        self._rt_thread = None
        self._rt_stop = threading.Event()
        self.fault_conditions = {}
        self._pending_faults = []
        self._block_rules = []
        self._boot(power_cycle=True, first_boot=True)
        self.clock.attach(self)

    # ----------------------------------------------------------------------------- boot and state
    def _boot(self, power_cycle, first_boot=False):
        C = self.C
        old = list(self.d)
        self.d = [0] * (C.d_hi + 1)
        if not first_boot and self.retain == "all":
            self.d = old
        elif not first_boot and self.retain == "latched":
            for a in range(C.latched_lo, min(C.latched_hi, C.d_hi) + 1):
                self.d[a] = old[a]
        for ax in self.axes:
            ax.reset()
        self.pending = collections.deque()
        self.fault_conditions = {}
        self._pending_faults = []
        self.latched = {}
        if power_cycle:
            self.outputs = self.power_up_outputs
        for r in self.queue:
            r.done.set()
        self.queue.clear()
        self.late = []
        self.stop_latched = True
        self.armed = False
        self.wdog_tripped = False
        self.fault_flag = False
        self.stop_cause = C.CAUSE["BOOT"]
        self.fault_code = 0
        self.stop_epoch = 1
        self.ack_seq = self.ack_status = self.last_error = self.done_seq = self.reject_seq = 0
        self._ack_prev = 0
        self.error_axis = 0xFFFF
        self.stop_req_count = 0
        self.valve_cmd = 0
        self.active_wdog = C.regs["ACTIVE_WDOG_MS"]["default"]
        self.active_policy = self.boot_policy
        self.age_ms = 0
        self.hb = 0
        self.last_host_hb = 0
        self.hb_changed_us = self.clock.now_us()
        self._first = True
        self.frozen = False
        self._next_end_us = self.clock.now_us() + self.scan_us
        self.boots += 1

    def restart(self, power_cycle=True, drop_connections=True):
        """Boot again (first-scan rules apply). power_cycle=False models a STOP-to-RUN transition, where
        the physical valve outputs are not reset (CLONE-DEPENDENT: the real pin state is UNKNOWN)."""
        with self.lock:
            if drop_connections:
                for c in list(self.conns):
                    self._close_conn(c)
            self.reachable = True
            self._boot(power_cycle=power_cycle)

    def power_off(self):
        """Dead PLC: all connections drop, nothing answers, nothing is scanned."""
        with self.lock:
            for c in list(self.conns):
                self._close_conn(c)
            self.reachable = False
            self.frozen = True
            self.answering = False

    def power_on(self):
        with self.lock:
            self.answering = True
            self.restart(power_cycle=True)

    def freeze(self, answering=True, outputs_to=None):
        """Ladder halted (PLC STOP, a stall): no scan, no heartbeat. Communications still answer when
        answering=True. CLONE-DEPENDENT: whether the real unit answers in STOP is UNKNOWN.
        outputs_to sets the physical output image on the freeze (CLONE-DEPENDENT, unknown)."""
        with self.lock:
            self.frozen = True
            self.answer_in_stop = answering
            if outputs_to is not None:
                self.outputs = outputs_to & 0xFF

    def resume(self):
        """Continue scanning without a boot (a stall ending). A STOP-to-RUN transition is restart()."""
        with self.lock:
            self.frozen = False
            self._next_end_us = max(self._next_end_us, self.clock.now_us())

    def set_answering(self, flag, drop_pending=False):
        """False: new requests are silently lost (cable pulled, hung stack). The ladder keeps scanning.
        drop_pending=True also loses the requests already queued (never applied, never answered): the cable
        was pulled while they were in flight. With the default, queued requests are still served."""
        with self.lock:
            self.answering = bool(flag)
            if drop_pending and not self.answering:
                for r in list(self.queue):
                    self.queue.remove(r)
                    r.done.set()

    def force_ack_seq(self, value):
        """TEST HOOK, not a PLC behaviour: put the mailbox at an arbitrary SEQ position (a machine that has
        run for 65535 commands) without sending them. Keeps the ACK_SEQ step invariant consistent."""
        with self.lock:
            self.ack_seq = value & 0xFFFF
            self._ack_prev = self.ack_seq
            self.d[self.C.A.ACK_SEQ] = self.ack_seq
            self.d[self.C.A.MB_SEQ] = self.ack_seq          # the host's last SEQ matches: no phantom pending command

    def set_home_inputs(self, bits):
        with self.lock:
            self.home_inputs = bits & 0xFF

    def inject_axis_fault(self, axis, code=None, persistent=False):
        """Queue an axis fault, collected as a stop event (cause FAULT) in stage 2 of the next scan."""
        code = self.C.FAULT["PULSE_ENGINE"] if code is None else code
        with self.lock:
            self._pending_faults.append((axis, code))
            if persistent:
                self.fault_conditions[axis] = code

    def inject_ladder_fault(self, code=None):
        code = self.C.FAULT["INTERNAL"] if code is None else code
        with self.lock:
            self._pending_faults.append((None, code))

    def clear_fault_condition(self, axis=None):
        with self.lock:
            if axis is None:
                self.fault_conditions.clear()
            else:
                self.fault_conditions.pop(axis, None)

    # ----------------------------------------------------------------------------- word access
    def get(self, addr, count=1):
        if isinstance(addr, str):
            addr = getattr(self.C.A, addr)
        v = self.d[addr:addr + count]
        return v[0] if count == 1 else v

    def put(self, addr, value):
        if isinstance(addr, str):
            addr = getattr(self.C.A, addr)
        vals = value if isinstance(value, (list, tuple)) else [value]
        for i, v in enumerate(vals):
            self.d[addr + i] = v & 0xFFFF

    def _put32(self, addr, v):
        lo, hi = split32(v)
        self.d[addr], self.d[addr + 1] = lo, hi

    def _host_words(self):
        """Every host-owned word except STOP_REQ (the ladder consumes that one by subtraction)."""
        if not hasattr(self, "_host_addrs"):
            addrs = []
            for e in self.rm["registers"]:
                if e["access"] == "host":
                    addrs += list(range(e["addr"], e["addr"] + e["width"]))
            for a in self.rm["arrays"]:
                if a["access"] == "host":
                    for i in range(a["count"]):
                        addrs += list(range(a["base"] + a["stride"] * i, a["base"] + a["stride"] * i + a["stride"]))
            self._host_addrs = addrs
        return [self.d[x] for x in self._host_addrs]

    def mailbox_words(self):
        A = self.C.A
        return [self.d[x] for x in range(A.MB_OPCODE, A.MB_SEQ + 1)]

    def step(self, n=1):
        """Run exactly n scans (fake clock only)."""
        if not isinstance(self.clock, FakeClock):
            raise RuntimeError("step() is for the fake clock")
        target = self._next_end_us + (n - 1) * self.scan_us
        self.clock.run_until(target)

    def snapshot(self):
        """Decoded view of the status words, for tests."""
        A, C = self.C.A, self.C
        return {
            "hb": self.d[A.PLC_HB], "state": self.d[A.STATE], "stop_cause": self.d[A.STOP_CAUSE],
            "fault_code": self.d[A.FAULT_CODE], "ack_seq": self.d[A.ACK_SEQ], "ack_status": self.d[A.ACK_STATUS],
            "last_error": self.d[A.LAST_ERROR], "error_axis": self.d[A.ERROR_AXIS], "done_seq": self.d[A.DONE_SEQ],
            "reject_seq": self.d[A.REJECT_SEQ], "stop_epoch": self.d[A.STOP_EPOCH],
            "stop_req_count": self.d[A.STOP_REQ_COUNT], "boot_count": self.d[A.BOOT_COUNT],
            "valve_cmd": self.d[A.VALVE_CMD], "valve_state": self.d[A.VALVE_STATE],
            "armed": bool(self.d[A.STATE] >> C.ST["ARMED"] & 1),
            "stop_latched": bool(self.d[A.STATE] >> C.ST["STOP_LATCHED"] & 1),
            "wdog_tripped": bool(self.d[A.STATE] >> C.ST["WDOG_TRIPPED"] & 1),
        }

    # ----------------------------------------------------------------------------- ticker interface
    def next_event_us(self):
        with self.lock:
            cands = []
            if not self.frozen:
                cands.append(self._next_end_us)
            elif self.answering and self.reachable:
                cands.extend(r.eligible_us for r in self.queue
                             if (r.conn.alive or self.apply_after_close) and not r.conn.blocked)
            return min(cands) if cands else None

    def fire(self, now_us):
        with self.lock:
            if not self.frozen:
                if now_us >= self._next_end_us:
                    self._tick(now_us)
                    self._next_end_us += self.scan_us
                    if self._next_end_us <= now_us:     # we were starved: do not burst-catch-up
                        self._next_end_us = now_us + self.scan_us
            else:
                self._serve_eligible(now_us)

    def _tick(self, now_us):
        try:
            before = self._host_words() if not self._first else None
            self._ladder(now_us)
            if before is not None and self.check_invariants:
                self._assert_mailbox_untouched(before)
            if self.check_invariants:
                bad = self.invariant_violations()
                if bad:
                    raise AssertionError("invariants violated after scan %d: %s" % (self.scans, bad))
            self._end(now_us)
        except Exception as exc:        # a model bug must be visible, not swallowed by a thread
            self.errors.append(exc)
            raise
        self.scans += 1

    # ----------------------------------------------------------------------------- the ladder
    def _ladder(self, now_us):
        if self._first:
            self._stage0(now_us)
            self._first = False
            self._publish(now_us)
            return
        s = self._sample()                                  # stage 1
        if self.hook_after_sample is not None:
            self.hook_after_sample(self)
        self._stop_sources(s, now_us)                       # stage 2
        self._mailbox(s, now_us)                            # stage 3
        self._execute(now_us)                               # stage 4
        self._publish(now_us)                               # stage 5

    def _stage0(self, now_us):
        C, A = self.C, self.C.A
        latched = self.d[A.BOOT_COUNT_LATCHED]              # the only word read before init
        for addr, w in C.defaults().items():
            self.d[addr] = w
        self.d[A.BOOT_COUNT_LATCHED] = (latched + 1) & 0xFFFF
        self.d[A.BOOT_COUNT] = self.d[A.BOOT_COUNT_LATCHED]
        self.d[A.CFG_VALVE_POLICY] = self.boot_policy        # a regenerated ladder: the default is the policy
        for i, v in enumerate(self.caps):
            self._put32(A.CAP_Z_MAX_SPEED + 2 * i, v)
        if self.boot_policy == self.C.POLICY["DROP"]:
            self.outputs, self.valve_cmd = 0, 0
        else:
            self.valve_cmd = self.outputs
        self.hb = 0
        self.last_host_hb = 0
        self.hb_changed_us = now_us

    def _sample(self):
        A = self.C.A
        return types.SimpleNamespace(
            host_hb=self.d[A.HOST_HB], stop_req=self.d[A.STOP_REQ],
            opcode=self.d[A.MB_OPCODE], mask=self.d[A.MB_AXIS_MASK],
            args=[self.d[A.MB_ARG0], self.d[A.MB_ARG1], self.d[A.MB_ARG2], self.d[A.MB_ARG3]],
            check=self.d[A.MB_CHECK], seq=self.d[A.MB_SEQ])

    def _stop_event(self, cause, now_us):
        C = self.C
        self.stop_epoch = (self.stop_epoch + 1) & 0xFFFF
        self.stop_latched = True
        if self.stop_cause == 0:
            self.stop_cause = C.CAUSE[cause] if isinstance(cause, str) else cause
        self._abort_moving(now_us)
        self.armed = False
        if self.active_policy == C.POLICY["DROP"]:
            self.valve_cmd = 0

    def _abort_moving(self, now_us):
        for ax in self.axes:
            if ax.busy:
                ax.update(now_us)
                if ax.busy:
                    ax.abort(now_us, run_on=self.guess_decel_on_abort)

    def _stop_sources(self, s, now_us):
        A, C = self.C.A, self.C
        if s.host_hb != self.last_host_hb:
            self.last_host_hb = s.host_hb
            self.hb_changed_us = now_us
        age = (now_us - self.hb_changed_us) // 1000
        self.age_ms = min(65535, age)
        if s.stop_req != 0:
            self.d[A.STOP_REQ] = (self.d[A.STOP_REQ] - s.stop_req) & 0xFFFF   # subtract what was read
            self.stop_req_count = (self.stop_req_count + 1) & 0xFFFF
            self._stop_event("STOP_REQ", now_us)
        if age > self.active_wdog and not self.wdog_tripped:       # strictly greater
            self.wdog_tripped = True
            self._stop_event("WATCHDOG", now_us)
        faults, self._pending_faults = self._pending_faults, []
        for axis, code in faults:
            if axis is not None:
                self.axes[axis].err = code
            if self.fault_code == 0:
                self.fault_code = code
            self.fault_flag = True
            self._stop_event("FAULT", now_us)

    # ---- stage 3
    def _mailbox(self, s, now_us):
        C = self.C
        seq, ack = s.seq, self.ack_seq
        if seq == ack:
            return                                           # retransmission: ignored, nothing changes
        if seq != (ack + 1) & 0xFFFF:
            self.reject_seq = seq                            # SEQ_GAP: not consumed
            self.gap_log.append(seq)
            return
        axes = [a for a in range(C.n_axes) if s.mask >> a & 1]
        axw = {a: [self.d[C.ax_cmd(a) + i] for i in range(6)] for a in axes}   # latched once
        words = [seq, s.opcode, s.mask] + s.args
        for a in axes:
            words += axw[a]
        if check_word(words, C.seed) != s.check:
            err, err_axis = C.E["CHECK"], None
        else:
            err, err_axis = self._opcode(s, seq, axes, axw, now_us)
        self.ack_seq = seq
        self.ack_status = C.ACKST["ACCEPTED"] if err == 0 else C.ACKST["REJECTED"]
        self.last_error = err
        self.error_axis = 0xFFFF if err_axis is None else err_axis
        rec = {"seq": seq, "opcode": s.opcode, "name": C.OP_name.get(s.opcode), "mask": s.mask,
               "axes": {a: (join_i32(*axw[a][0:2]), join_u32(*axw[a][2:4]), join_u32(*axw[a][4:6])) for a in axes},
               "args": list(s.args), "error": err, "scan": self.scans}
        self.consumed.append(rec)
        if err == 0:
            self.executed.append(rec)

    def _gate(self):
        E = self.C.E
        if self.wdog_tripped:
            return E["WDOG_TRIPPED"]
        if self.stop_latched:
            return E["STOP_LATCHED"]
        if not self.armed:
            return E["NOT_ARMED"]
        return 0

    def _opcode(self, s, seq, axes, axw, now_us):
        C, E = self.C, self.C.E
        name = C.OP_name.get(s.opcode)
        if name is None:
            return E["BAD_OPCODE"], None
        if name == "HOME":
            return E["RESERVED_OPCODE"], None
        if name == "NOP":
            return 0, None
        if name == "STOP_ALL":
            self._stop_event("STOP_CMD", now_us)
            return 0, None
        if name == "DISARM":
            self._abort_moving(now_us)
            self.armed = False
            return 0, None
        if name == "ARM":
            return self._arm(), None
        if name == "CLEAR_FAULT":
            return self._clear_fault(s.args[0]), None
        if name == "VALVE_SET":
            return self._valve_set(s.args[0], s.args[1]), None
        return self._motion(name, s.mask, axes, axw, seq, now_us)

    def _arm(self):
        C, E, A = self.C, self.C.E, self.C.A
        if self.wdog_tripped:
            return E["WDOG_TRIPPED"]
        if self.stop_latched:
            return E["STOP_LATCHED"]
        if self.armed:
            return E["ALREADY_ARMED"]
        if self.age_ms > self.active_wdog:
            return E["HOST_SILENT"]
        cfgw = [self.d[x] for x in range(A.CFG_VALVE_POLICY, A.CFG_R_MAX_ACCEL + 2)]
        if check_word(cfgw, C.seed) != self.d[A.CFG_CHECK]:
            return E["CONFIG_INVALID"]
        policy, window = self.d[A.CFG_VALVE_POLICY], self.d[A.CFG_WDOG_MS]
        z_lo = join_i32(self.d[A.CFG_Z_LIMIT_LO], self.d[A.CFG_Z_LIMIT_LO + 1])
        z_hi = join_i32(self.d[A.CFG_Z_LIMIT_HI], self.d[A.CFG_Z_LIMIT_HI + 1])
        cfg = [join_u32(self.d[x], self.d[x + 1]) for x in (A.CFG_Z_MAX_SPEED, A.CFG_Z_MAX_ACCEL, A.CFG_R_MAX_SPEED, A.CFG_R_MAX_ACCEL)]
        if policy not in (0, 1) or not 200 <= window <= 5000 or z_lo > z_hi:
            return E["CONFIG_INVALID"]
        for v, cap in zip(cfg, self.caps):
            if v == 0 or cap == 0 or v > cap:
                return E["CONFIG_INVALID"]
        self.latched = {"z_lo": z_lo, "z_hi": z_hi, "z_speed": cfg[0], "z_accel": cfg[1], "r_speed": cfg[2], "r_accel": cfg[3]}
        self.active_wdog, self.active_policy = window, policy
        self.armed = True
        return 0

    def _clear_fault(self, epoch):
        E = self.C.E
        if not (self.stop_latched or self.wdog_tripped or self.fault_flag):
            return 0
        if self.age_ms > self.active_wdog:
            return E["HOST_SILENT"]
        if epoch != self.stop_epoch:
            return E["NOT_RESET"]
        if self.fault_conditions:
            return E["FAULT_ACTIVE"]
        self.stop_latched = self.wdog_tripped = self.fault_flag = False
        self.stop_cause = 0
        self.fault_code = 0
        for ax in self.axes:
            ax.err = 0
        return 0

    def _valve_set(self, mask, value):
        E = self.C.E
        if value & mask:                                     # any bit ON needs the state gate first
            g = self._gate()
            if g:
                return g
        if mask == 0 or (mask | value) & 0xFF00 or value & ~mask & 0xFFFF:
            return E["VALVE_MASK"]
        self.valve_cmd = (self.valve_cmd & ~mask | (value & mask)) & 0xFF
        return 0

    def _motion(self, name, mask, axes, axw, seq, now_us):
        C, E = self.C, self.C.E
        g = self._gate()
        if g:
            return g, None
        if mask == 0:
            return E["BAD_MASK"], None
        lat = self.latched
        par = {a: (join_i32(*axw[a][0:2]), join_u32(*axw[a][2:4]), join_u32(*axw[a][4:6])) for a in axes}
        if name != "SET_COUNT":
            for a in axes:
                _, sp, ac = par[a]
                cs, ca = (lat["z_speed"], lat["z_accel"]) if a < 8 else (lat["r_speed"], lat["r_accel"])
                if sp == 0 or sp > cs or ac == 0 or ac > ca:
                    return E["RANGE"], a
        for a in axes:
            ax, tgt = self.axes[a], par[a][0]
            if ax.fault:
                return E["AXIS_FAULT"], a
            if ax.busy:
                return E["BUSY"], a
            if name == "MOVE_ABS":
                if not ax.valid:
                    return E["COUNT_INVALID"], a
                if a < 8 and not lat["z_lo"] <= tgt <= lat["z_hi"]:
                    return E["LIMIT"], a
            elif name == "MOVE_REL" and a < 8:
                if ax.valid:
                    if not lat["z_lo"] <= ax.count + tgt <= lat["z_hi"]:
                        return E["LIMIT"], a
                elif tgt <= 0:
                    return E["COUNT_INVALID"], a
        moving = set()
        for a in axes:                                       # all or nothing: every check passed
            ax, (tgt, sp, ac) = self.axes[a], par[a]
            if name == "SET_COUNT":
                ax.count, ax.valid, ax.aborted = tgt, True, False
                continue
            delta = (tgt - ax.count) if name == "MOVE_ABS" else tgt
            if self.body == "guess_ms" and delta != 0:      # module B of the best-estimate build (INTERFACE.md 7.2)
                self.guess_reason[a] = GUESS_REASON["NONE"]  # cleared at each request
                ok, ac = self._guess_ms_body(a, delta, sp, ac, now_us)
                if not ok:                                   # accepted by module A, refused by module B: a fault, no pulse.
                    ax.done, ax.aborted = False, False       # module A clears DONE and ABORTED on accepting a move (R0303)
                    continue
            ax.aborted = False
            ax.start(now_us, delta, sp, ac)
            if ax.busy:
                moving.add(a)
        if moving:
            self.pending.append((seq, moving))
        return 0, None

    def _guess_ms_body(self, a, delta, speed, accel, now_us):
        """Module B of the best-estimate build for one axis (INTERFACE.md 7.2 steps 1 and 2, and the busy refusal of
        2026-11-02). Returns (ok, realised acceleration). A refusal keeps its reason in guess_reason[a] and queues a
        PULSE_ENGINE fault, which the next scan collects as a stop event (cause FAULT), as PFAULT does in the build:
        reason 1 (RANGE) for the window, reason 4 (BUSY) when the channel's hardware busy flag is already ON in the
        request scan (a train still decelerating after an abort, guess_decel_on_abort only). The refused move sends no
        pulse and is never reported DONE, and the old train ending later does not finish it. When both apply this model
        keeps reason 1, the window being checked first. Read-back (2) and the start timeout (3) are not modelled: in
        this model every word keeps its value and every channel starts."""
        w = self.guess_window
        t = (1000 * speed + accel - 1) // accel             # module A refused SPEED or ACCEL of 0
        self.guess_ramp_ms[a] = t
        reason = GUESS_REASON["NONE"]
        if (not w["speed_hz_min"] <= speed <= w["speed_hz_max"] or abs(delta) > w["count_abs_max"]
                or not w["ramp_time_ms_min"] <= t <= w["ramp_time_ms_max"]):
            reason = GUESS_REASON["RANGE"]
        elif self.axes[a].hw_running(now_us):
            reason = GUESS_REASON["BUSY"]
        if reason:
            self.guess_reason[a] = reason
            self._pending_faults.append((a, self.C.FAULT["PULSE_ENGINE"]))
            return False, accel
        return True, (1000.0 * speed) / t                   # rounding t up keeps the realised value at or below the request

    # ---- stage 4 and 5
    def _execute(self, now_us):
        for ax in self.axes:
            ax.update(now_us)
            ax.run_on(now_us)
        while self.pending and not any(self.axes[a].busy for a in self.pending[0][1]):
            self.pending.popleft()
        self.outputs = self.valve_cmd & 0xFF
        for n in range(8):
            self.bits[COIL_Y_BASE + self.valve_y_base + n] = (self.outputs >> n) & 1
            self.bits[COIL_X_BASE + self.home_x_base + n] = (self.home_inputs >> n) & 1

    def _publish(self, now_us):
        C, A, d = self.C, self.C.A, self.d
        for n in range(8):
            self.bits[COIL_Y_BASE + self.valve_y_base + n] = (self.outputs >> n) & 1
            self.bits[COIL_X_BASE + self.home_x_base + n] = (self.home_inputs >> n) & 1
        st = 1 << C.ST["RUN_ALIVE"]
        for flag, nm in ((self.stop_latched, "STOP_LATCHED"), (self.armed, "ARMED"),
                         (self.wdog_tripped, "WDOG_TRIPPED"), (self.fault_flag, "FAULT")):
            if flag:
                st |= 1 << C.ST[nm]
        busy = fault = 0
        for ax in self.axes:
            b = ((ax.busy << C.AXB["BUSY"]) | (ax.done << C.AXB["DONE"]) | (ax.aborted << C.AXB["ABORTED"])
                 | (ax.valid << C.AXB["COUNT_VALID"]) | (ax.fault << C.AXB["FAULT"]))
            base = C.ax_status(ax.idx)
            d[base], d[base + 1] = b, ax.err
            self._put32(base + 2, ax.count)
            busy |= ax.busy << ax.idx
            fault |= ax.fault << ax.idx
        self.done_seq = ((self.pending[0][0] - 1) & 0xFFFF) if self.pending else self.ack_seq
        d[A.STATE], d[A.STOP_CAUSE], d[A.FAULT_CODE] = st, self.stop_cause, self.fault_code
        d[A.ACK_STATUS], d[A.LAST_ERROR], d[A.ERROR_AXIS] = self.ack_status, self.last_error, self.error_axis
        d[A.DONE_SEQ], d[A.REJECT_SEQ] = self.done_seq, self.reject_seq
        d[A.STOP_EPOCH], d[A.STOP_REQ_COUNT] = self.stop_epoch, self.stop_req_count
        d[A.BOOT_COUNT] = d[A.BOOT_COUNT_LATCHED]
        d[A.HOST_HB_AGE_MS] = self.age_ms
        d[A.ACTIVE_WDOG_MS], d[A.ACTIVE_VALVE_POLICY] = self.active_wdog, self.active_policy
        d[A.AXIS_BUSY_MASK], d[A.AXIS_FAULT_MASK] = busy, fault
        d[A.VALVE_CMD], d[A.VALVE_STATE] = self.valve_cmd & 0xFF, self.outputs & 0xFF
        d[A.Z_HOME_RAW] = self.home_inputs & 0xFF
        d[A.ACK_SEQ] = self.ack_seq                          # result group: ACK_SEQ last
        self.hb = (self.hb + 1) & 0xFFFF
        d[A.PLC_HB] = self.hb                                # PLC_HB is the very last write

    # ----------------------------------------------------------------------------- self-checks
    def _assert_mailbox_untouched(self, before):
        if self._host_words() != before:
            raise AssertionError("the ladder wrote a host-owned word after the first scan")

    def invariant_violations(self):
        """INTERFACE.md section 3 invariants. Empty list means all hold."""
        C, A, d = self.C, self.C.A, self.d
        bad = []
        st = d[A.STATE]

        def bit(n):
            return st >> C.ST[n] & 1
        if bit("ARMED") and (bit("STOP_LATCHED") or bit("WDOG_TRIPPED") or bit("FAULT")):
            bad.append("ARMED with a latch")
        if bit("WDOG_TRIPPED") and not bit("STOP_LATCHED"):
            bad.append("WDOG_TRIPPED without STOP_LATCHED")
        if bit("FAULT") and not bit("STOP_LATCHED"):
            bad.append("FAULT without STOP_LATCHED")
        if bool(bit("STOP_LATCHED")) != (d[A.STOP_CAUSE] != 0):
            bad.append("STOP_LATCHED and STOP_CAUSE disagree")
        if bool(bit("FAULT")) != (d[A.FAULT_CODE] != 0):
            bad.append("FAULT and FAULT_CODE disagree")
        for ax in self.axes:
            if ax.busy and ax.done:
                bad.append("axis %d BUSY and DONE" % ax.idx)
            if ax.aborted and ax.valid:
                bad.append("axis %d ABORTED with COUNT_VALID" % ax.idx)
            if bool(d[A.AXIS_BUSY_MASK] >> ax.idx & 1) != ax.busy:
                bad.append("busy mask differs for axis %d" % ax.idx)
        if d[A.VALVE_CMD] & 0xFF00 or d[A.VALVE_STATE] & 0xFF00:
            bad.append("valve word has bits 8-15")
        if self.ack_seq not in (self._ack_prev, (self._ack_prev + 1) & 0xFFFF):
            bad.append("ACK_SEQ moved by more than +1")
        self._ack_prev = self.ack_seq
        return bad

    # ----------------------------------------------------------------------------- END processing
    def _end(self, now_us):
        for fn in self.late:
            fn()
        self.late = []
        served = 0
        for req in list(self.queue):
            if served >= self.requests_per_end:
                break
            if not req.conn.alive and not self.apply_after_close:
                self.queue.remove(req)
                continue
            if req.eligible_us > now_us or req.conn.blocked:
                continue
            self.queue.remove(req)
            self._serve(req, now_us)
            served += 1

    def _serve_eligible(self, now_us):
        for req in list(self.queue):
            if not req.conn.alive and not self.apply_after_close:
                self.queue.remove(req)
            elif req.eligible_us <= now_us and not req.conn.blocked:
                self.queue.remove(req)
                self._serve(req, now_us)

    # ----------------------------------------------------------------------------- connections
    def accept(self, name=None, kind="mbap", peer=None):
        with self.lock:
            self._cid += 1
            c = Conn(self._cid, name, kind, peer)
            c.blocked = any(sel(c) for sel in self._block_rules)
            if sum(1 for x in self.conns if x.alive) >= self.max_connections or not self.reachable:
                c.over_limit = True
                c.alive = False                     # accepted, then closed at once (a guess)
            else:
                self.conns.append(c)
            return c

    def connections(self):
        with self.lock:
            return [c for c in self.conns if c.alive]

    def find_connection(self, name=None, peer=None):
        with self.lock:
            for c in self.conns:
                if c.alive and (name is None or c.name == name) and (peer is None or c.peer == peer):
                    return c
        return None

    def _sel(self, conn):
        if conn is None:
            return lambda c: True
        if callable(conn):
            return conn
        if isinstance(conn, Conn):
            return lambda c: c is conn
        if isinstance(conn, int):
            return lambda c: c.id == conn
        return lambda c: c.name == conn

    def close_connection(self, conn):
        with self.lock:
            for c in [c for c in self.conns if self._sel(conn)(c)]:
                self._close_conn(c)

    def _close_conn(self, c):
        c.alive = False
        for r in [r for r in self.queue if r.conn is c]:
            if not self.apply_after_close:
                self.queue.remove(r)
            r.done.set()
        if c.sock is not None:
            try:
                c.sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                c.sock.close()
            except OSError:
                pass

    def block_connection(self, conn, future=False):
        """Requests of this connection stay queued and are never served (a hung service). future=True also
        blocks every connection accepted later that the selector matches (a reconnect to a hung stack)."""
        with self.lock:
            sel = self._sel(conn)
            for c in self.conns:
                if sel(c):
                    c.blocked = True
            if future:
                self._block_rules.append(sel)

    def unblock_connection(self, conn=None):
        with self.lock:
            sel = self._sel(conn)
            for c in self.conns:
                if sel(c):
                    c.blocked = False
            self._block_rules = []                       # future blocking ends with any unblock

    def delay_serving(self, ms, conn=None, count=None):
        """Every request of the selected connections waits ms longer before it may be served."""
        with self.lock:
            for c in self.conns:
                if self._sel(conn)(c):
                    c.delay_us, c.delay_left = int(ms * 1000), count

    def pending_requests(self, conn=None):
        with self.lock:
            return sum(1 for r in self.queue if self._sel(conn)(r.conn))

    def add_fault(self, action, kind="any", addr=None, conn=None, count=1, keep=0, from_end=False, mode="drop",
                  delay_ms=0):
        """Arm a one-shot (or count-shot) request fault.
        action: 'drop_before_apply'    close the connection, the request is not applied
                'drop_after_apply'     apply the request, close the connection, no response
                'no_reply_after_apply' apply the request, keep the connection, no response (lost ack)
                'tear'                 apply only keep words of a multi-word write (first keep, or last keep
                                       with from_end); mode 'drop' closes the connection, 'late' applies the
                                       rest after the next scan and then answers
                'delay'                the matching request is not served for delay_ms (judged at arrival)
        kind: 'read' | 'write' | 'any'. addr: only requests that touch this D number."""
        if action not in ("drop_before_apply", "drop_after_apply", "no_reply_after_apply", "tear", "delay"):
            raise ValueError(action)
        with self.lock:
            self.rules.append({"action": action, "kind": kind, "addr": addr, "sel": self._sel(conn), "left": count,
                               "keep": keep, "from_end": from_end, "mode": mode,
                               "delay_us": int(delay_ms * 1000)})

    def tear_next_write(self, keep, from_end=False, mode="drop", conn=None, addr=None):
        self.add_fault("tear", kind="write", addr=addr, conn=conn, keep=keep, from_end=from_end, mode=mode)

    def _take_rule(self, conn, dec, delay=False):
        for r in self.rules:
            if (r["action"] == "delay") != delay:
                continue
            if not r["sel"](conn) or r["left"] <= 0:
                continue
            if r["kind"] != "any" and r["kind"] != dec.kind:
                continue
            if r["addr"] is not None and not dec.touches(r["addr"]):
                continue
            if r["action"] == "tear" and (dec.kind != "write" or dec.single or dec.space != "reg" or len(dec.values or []) < 2):
                continue
            r["left"] -= 1
            return r
        return None

    # ----------------------------------------------------------------------------- request intake
    def feed(self, conn, data):
        """Bytes from a client. Complete frames become requests. Returns False if the connection died."""
        with self.lock:
            if not conn.alive:
                return False
            conn.rx += data
            while True:
                try:
                    raw = self._next_frame(conn)
                except ValueError:
                    self._close_conn(conn)
                    return False
                if raw is None:
                    return True
                self.submit(conn, raw)

    def _next_frame(self, conn):
        rx = conn.rx
        if conn.kind == "mbap":
            if len(rx) < 7:
                return None
            _, pid, ln, _ = struct.unpack(">HHHB", bytes(rx[:7]))
            if pid != 0 or ln < 2 or ln > 254:
                raise ValueError("bad MBAP")
            if len(rx) < 6 + ln:
                return None
            raw = bytes(rx[:6 + ln])
            del rx[:6 + ln]
            return raw
        if len(rx) < 11:
            return None
        sub, pts = rx[0], rx[10] or 256
        if sub not in (0x01, 0x03):
            raise ValueError("unsupported 1E subcommand (mock handles word read/write only)")
        total = 11 + (2 * pts if sub == 0x03 else 0)
        if len(rx) < total:
            return None
        raw = bytes(rx[:total])
        del rx[:total]
        return raw

    def submit(self, conn, raw):
        with self.lock:
            if not conn.alive or not self.answering or not self.reachable:
                return None
            if self.frozen and not self.answer_in_stop:
                return None
            now = self.clock.now_us()
            delay = 0
            if conn.delay_us and (conn.delay_left is None or conn.delay_left > 0):
                delay = conn.delay_us
                if conn.delay_left is not None:
                    conn.delay_left -= 1
            rule = self._take_rule(conn, self._decode(conn, raw), delay=True)
            if rule is not None:
                delay += rule["delay_us"]
            req = Request(conn, raw, now, now + delay)
            self.queue.append(req)
            if self.frozen and delay == 0 and not conn.blocked:
                self.queue.remove(req)
                self._serve(req, now)                # answered at once while the ladder is halted
            return req

    # ----------------------------------------------------------------------------- serving
    def _serve(self, req, now_us):
        conn = req.conn
        conn.served += 1
        dec = self._decode(conn, req.raw)
        self.requests_log.append((now_us, conn.name, dec.kind, dec.fc or dec.sub, dec.addr, dec.qty))
        rule = None if dec.exc else self._take_rule(conn, dec)
        action = rule["action"] if rule else None
        if action == "drop_before_apply":
            self._close_conn(conn)
            req.done.set()
            return
        tear = rule if action == "tear" else None
        resp = self._apply(conn, dec, tear, req)
        if tear is not None and tear["mode"] == "late":
            return                                   # answered after the remainder is applied
        if action in ("drop_after_apply", "no_reply_after_apply") or (tear is not None and tear["mode"] == "drop"):
            if action == "drop_after_apply" or tear is not None:
                self._close_conn(conn)
            req.done.set()
            return
        req.resp = resp
        req.done.set()
        if conn.sock is None and conn.alive and resp:
            conn.out += resp                          # in-process delivery

    def _decode(self, conn, raw):
        if conn.kind == "mc1e":
            sub = raw[0]
            head = struct.unpack("<I", raw[4:8])[0] - self.mc_offset
            pts = raw[10] or 256
            vals = [struct.unpack("<H", raw[11 + 2 * i:13 + 2 * i])[0] for i in range(pts)] if sub == 0x03 else []
            return Decoded(kind="read" if sub == 0x01 else "write", sub=sub, addr=head, qty=pts, values=vals,
                           single=False)
        tid, _, _, uid = struct.unpack(">HHHB", raw[:7])
        pdu = raw[7:]
        dec = Decoded(tid=tid, uid=uid, fc=pdu[0])
        fc = pdu[0]
        try:
            if fc in (1, 2, 3, 4):
                a, q = struct.unpack(">HH", pdu[1:5])
                dec.kind, dec.addr, dec.qty = "read", a, q
                dec.space = "reg" if fc in (3, 4) else "coil"
                if dec.space == "reg":
                    dec.addr = a - self.modbus_offset
            elif fc == 5:
                a, v = struct.unpack(">HH", pdu[1:5])
                dec.kind, dec.space, dec.addr, dec.qty, dec.values, dec.single = "write", "coil", a, 1, [v], True
            elif fc == 6:
                a, v = struct.unpack(">HH", pdu[1:5])
                dec.kind, dec.addr, dec.qty, dec.values, dec.single = "write", a - self.modbus_offset, 1, [v], True
            elif fc == 15:
                a, q, nb = struct.unpack(">HHB", pdu[1:6])
                data = pdu[6:6 + nb]
                dec.kind, dec.space, dec.addr, dec.qty = "write", "coil", a, q
                dec.values = [(data[i // 8] >> (i % 8)) & 1 for i in range(q)] if nb == (q + 7) // 8 and len(data) == nb else None
            elif fc == 16:
                a, q, nb = struct.unpack(">HHB", pdu[1:6])
                data = pdu[6:6 + nb]
                dec.kind, dec.addr, dec.qty = "write", a - self.modbus_offset, q
                dec.values = list(struct.unpack(">%dH" % q, data)) if nb == 2 * q and len(data) == nb else None
            else:
                dec.exc = MB_EXC_FUNCTION
        except struct.error:
            dec.exc = MB_EXC_VALUE
        return dec

    def _mb_reply(self, dec, pdu):
        return struct.pack(">HHHB", dec.tid, 0, len(pdu) + 1, dec.uid) + pdu

    def _apply(self, conn, dec, tear, req):
        if conn.kind == "mc1e":
            return self._apply_mc1e(conn, dec, tear, req)
        if dec.uid != self.unit_id:
            return None                                       # wrong unit id: silence (a guess)
        if dec.exc is not None:
            return self._mb_reply(dec, bytes([dec.fc | 0x80, dec.exc]))
        pdu = self._mb_pdu(conn, dec, tear, req)
        return self._mb_reply(dec, pdu)

    def _exc(self, dec, code):
        return bytes([dec.fc | 0x80, code])

    def _mb_pdu(self, conn, dec, tear, req):
        C, fc = self.C, dec.fc
        if dec.space == "reg":
            lim = self.max_read_regs if dec.kind == "read" else self.max_write_regs
            if dec.kind == "write" and dec.values is None:
                return self._exc(dec, MB_EXC_VALUE)
            if not 1 <= dec.qty <= (lim if not dec.single else 1):
                return self._exc(dec, MB_EXC_VALUE)
            if dec.addr < C.d_lo or dec.addr + dec.qty - 1 > C.d_hi:
                return self._exc(dec, MB_EXC_ADDRESS)      # MOCK POLICY: only D100-D399 exist here
            if dec.kind == "read":
                vals = self.d[dec.addr:dec.addr + dec.qty]
                return bytes([fc, 2 * dec.qty]) + struct.pack(">%dH" % dec.qty, *vals)
            self._write_regs(conn, dec, tear, req)
            if fc == 6:
                return struct.pack(">BHH", 6, dec.addr + self.modbus_offset, dec.values[0])
            return struct.pack(">BHH", 16, dec.addr + self.modbus_offset, dec.qty)
        # coil space
        if dec.kind == "write" and dec.values is None:
            return self._exc(dec, MB_EXC_VALUE)
        maxq = 2000 if dec.kind == "read" else 1968
        if not 1 <= dec.qty <= maxq:
            return self._exc(dec, MB_EXC_VALUE)
        top = COIL_SPACE if dec.kind == "read" else COIL_X_BASE
        if dec.addr < 0 or dec.addr + dec.qty > top:
            return self._exc(dec, MB_EXC_ADDRESS)
        if dec.kind == "read":
            nb = (dec.qty + 7) // 8
            out = bytearray(nb)
            for i in range(dec.qty):
                if self.bits[dec.addr + i]:
                    out[i // 8] |= 1 << (i % 8)
            return bytes([fc, nb]) + bytes(out)
        if fc == 5:
            if dec.values[0] not in (0, 0xFF00):
                return self._exc(dec, MB_EXC_VALUE)
            self.bits[dec.addr] = 1 if dec.values[0] == 0xFF00 else 0
            return struct.pack(">BHH", 5, dec.addr, dec.values[0])
        for i, v in enumerate(dec.values):
            self.bits[dec.addr + i] = 1 if v else 0
        return struct.pack(">BHH", 15, dec.addr, dec.qty)

    def _write_regs(self, conn, dec, tear, req):
        vals = list(dec.values)
        idx = list(range(len(vals)))
        rest = []
        if tear is not None:
            k = max(0, min(tear["keep"], len(vals)))
            now_i = idx[-k:] if tear["from_end"] and k else idx[:k]
            rest = [i for i in idx if i not in now_i]
            idx = now_i
        for i in idx:
            self.d[dec.addr + i] = vals[i] & 0xFFFF
            self.write_log.append((conn.name, dec.addr + i, vals[i] & 0xFFFF))
        if tear is not None and tear["mode"] == "late":
            def finish(rest=rest, vals=vals, dec=dec, conn=conn, req=req):
                for i in rest:
                    self.d[dec.addr + i] = vals[i] & 0xFFFF
                    self.write_log.append((conn.name, dec.addr + i, vals[i] & 0xFFFF))
                if conn.alive:
                    req.resp = self._mb_reply(dec, struct.pack(">BHH", dec.fc, dec.addr + self.modbus_offset, dec.qty))
                    if conn.sock is None:
                        conn.out += req.resp
                req.done.set()
            self.late.append(finish)

    def _apply_mc1e(self, conn, dec, tear, req):
        C = self.C
        bad = bytes([dec.sub | 0x80, 0x10])                   # MOCK end code, not from any manual
        if dec.qty > 32 or dec.addr < C.d_lo or dec.addr + dec.qty - 1 > C.d_hi:
            return bad
        if dec.sub == 0x01:
            return bytes([0x81, 0x00]) + struct.pack("<%dH" % dec.qty, *self.d[dec.addr:dec.addr + dec.qty])
        self._write_regs(conn, dec, tear, req)
        return bytes([0x83, 0x00])

    # ----------------------------------------------------------------------------- TCP server
    def serve(self, kind="mbap", host="127.0.0.1", port=0, backlog=8):
        """Serve over a real TCP socket. Loopback only; any other host is refused."""
        if host not in LOOPBACK_HOSTS:
            raise ValueError("the mock binds loopback only, got %r" % (host,))
        if not isinstance(self.clock, RealClock):
            raise RuntimeError("a TCP server needs RealClock (use FakeClock with InProcessChannel)")
        if kind not in ("mbap", "mc1e"):
            raise ValueError(kind)
        srv = socket.socket(socket.AF_INET6 if host == "::1" else socket.AF_INET)
        if sys.platform != "win32":                           # on Windows SO_REUSEADDR lets two sockets bind one port
            srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind((host, port))
        srv.listen(backlog)
        self._servers.append(srv)
        t = threading.Thread(target=self._accept_loop, args=(srv, kind), daemon=True)
        t.start()
        self._threads.append(t)
        self.start()
        return srv.getsockname()[1]

    def _accept_loop(self, srv, kind):
        while True:
            try:
                sock, addr = srv.accept()
            except OSError:
                return
            if self._rt_stop.is_set():                  # accepted while the server was closing: do not leak it
                sock.close()
                return
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            conn = self.accept(kind=kind, peer=addr[1])
            if conn.over_limit:
                sock.close()
                continue
            conn.sock = sock
            t = threading.Thread(target=self._tcp_conn, args=(sock, conn), daemon=True)
            t.start()
            self._threads.append(t)

    def _tcp_conn(self, sock, conn):
        try:
            while conn.alive:
                data = sock.recv(4096)
                if not data:
                    break
                with self.lock:
                    if not conn.alive:
                        break
                    conn.rx += data
                    frames = []
                    try:
                        while True:
                            raw = self._next_frame(conn)
                            if raw is None:
                                break
                            frames.append(raw)
                    except ValueError:
                        self._close_conn(conn)
                        break
                for raw in frames:
                    req = self.submit(conn, raw)
                    if req is None:
                        continue
                    while not req.done.wait(0.02):
                        if not conn.alive:
                            break
                    if conn.alive and req.resp:
                        sock.sendall(req.resp)
        except OSError:
            pass
        finally:
            with self.lock:
                if conn.alive:
                    self._close_conn(conn)

    def start(self):
        """Start the real-time scan thread (RealClock only)."""
        if not isinstance(self.clock, RealClock):
            raise RuntimeError("start() is for RealClock")
        if self._rt_thread is not None:
            return
        self._rt_stop.clear()
        with self.lock:
            self._next_end_us = self.clock.now_us() + self.scan_us
        self._rt_thread = threading.Thread(target=self._rt_loop, daemon=True)
        self._rt_thread.start()

    def _rt_loop(self):
        while not self._rt_stop.is_set():
            nxt = self.next_event_us()
            now = self.clock.now_us()
            if nxt is None or nxt > now:
                wait = 0.005 if nxt is None else min(0.005, (nxt - now) / 1e6)
                self._rt_stop.wait(max(wait, 0.0002))
                continue
            try:
                self.fire(now)
            except Exception:
                return

    def close(self):
        self._rt_stop.set()
        for s in self._servers:
            try:
                addr = s.getsockname()
            except OSError:
                addr = None
            try:
                s.shutdown(socket.SHUT_RDWR)            # wakes an accept() blocked in another thread (Linux)
            except OSError:
                pass
            if addr is not None and sys.platform != "linux":
                wake_accept(addr)                       # Windows and macOS: shutdown() of a listener raises, so connect once
            try:
                s.close()
            except OSError:
                pass
        with self.lock:
            for c in list(self.conns):
                self._close_conn(c)
        if self._rt_thread is not None:
            self._rt_thread.join(timeout=1.0)
        for t in self._threads:
            t.join(timeout=0.2)

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()


# ------------------------------------------------------------------------------------------------
# In-process channel: the same MBAP / 1E bytes as TCP, without a socket, on the fake clock.
# ------------------------------------------------------------------------------------------------
def wake_accept(addr):
    """Make an accept() blocked in another thread return, on platforms where shutdown() of a listening socket
    raises (INFERRED for Windows and macOS, not run there): one throwaway loopback connection."""
    try:
        socket.create_connection(addr[:2], timeout=0.2).close()
    except OSError:
        pass


class InProcessChannel:
    """Channel for plc_link transports. connect / send / recv_exact / close / now. Waiting in recv_exact
    advances the FakeClock (and so runs the PLC scan and any periodic tasks) until the response is there
    or the deadline passes. Errors are the builtin ones a socket would raise."""

    local_port = None

    def __init__(self, plc, name=None, kind="mbap", connect_timeout_cost=True):
        self.plc, self.name, self.kind = plc, name, kind
        self.conn = None
        self.connect_timeout_cost = connect_timeout_cost

    def now(self):
        return self.plc.clock.monotonic()

    def connect(self, timeout_s):
        plc = self.plc
        if not plc.reachable:
            if self.connect_timeout_cost:
                plc.clock.sleep(timeout_s)
            raise TimeoutError("connect timed out (PLC unreachable)")
        self.conn = plc.accept(name=self.name, kind=self.kind)
        self.local_port = self.conn.id

    def send(self, data):
        if self.conn is None or not self.conn.alive:
            raise BrokenPipeError("connection is closed")
        self.plc.feed(self.conn, data)

    def recv_exact(self, n, deadline):
        conn, clk = self.conn, self.plc.clock
        if conn is None:
            raise ConnectionError("not connected")
        target = int(round(deadline * 1e6))

        def ready():
            return len(conn.out) >= n or not conn.alive
        clk.run_until(max(target, clk.now_us()), until=ready)
        if len(conn.out) >= n:
            data = bytes(conn.out[:n])
            del conn.out[:n]
            return data
        if not conn.alive:
            raise ConnectionError("connection closed by the PLC side")
        raise TimeoutError("no response before the deadline")

    def close(self):
        if self.conn is not None:
            self.plc.close_connection(self.conn)
        self.conn = None


def make_rig_plc(**kw):
    """A deterministic PLC with illustrative caps (NOT measured), for tests and demos."""
    kw.setdefault("caps", ILLUSTRATIVE_CAPS)
    return MockPlc(**kw)


if __name__ == "__main__":
    import sys
    print(__doc__)
    sys.exit(0)
