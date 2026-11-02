#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""plc_bench.py  Bench driver for the head PLC: heartbeat, ARM, moves, valves and stop, for card T18.

STATUS
  NOT RUN ON THE TARGET. This file has only ever run against head-plc/host/mock_plc.py, in process and on
  loopback, in test_plc_bench.py. It has never touched the clone board. Nothing in it is a statement about how
  the board behaves.

THIS PROGRAM WRITES TO THE PLC
  Unlike plc_probe.py (read-only by construction), this program writes the heartbeat, the ARM config, mailbox
  commands and the dedicated stop word, through the reference link head-plc/host/plc_link.py. On a PLC wired to
  drivers or valves it moves them. It is written for the bench as card T18 describes it (head-plc/bench/BENCH-FA.md):
  LEDs or resistors on Y40 to Y47, a scope on the axis 0 header, NOTHING of the machine connected, a separate
  laptop on a direct cable. The address guard stops a mistyped machine address; it cannot know what is wired to
  the PLC it reaches. That is what --confirm-bench-only is for.

NOT A SAFETY FUNCTION
  A stop sent from here is a software stop to ONE device (this PLC), over a network and a scan. It reaches
  neither the ZMC nor the gantry board. The E-stop (single channel, needs a person) remains the only stop known to
  cut power. A count printed here is a COMMANDED count as the PLC reports it; whether pulses left the header is
  what the scope says.

MODES
  status    one read of STATUS, CAPS and AX_STATUS through the main connection only. Writes nothing.
  session   interactive prompt with the heartbeat, the stop door and the main link open.
  t18       the guided motion steps of card T18 (step 5, rows T18-13 to T18-26).

  python -I plc_bench.py --host 192.168.0.150 --port <N> --confirm-bench-only status
  python -I plc_bench.py --host 192.168.0.150 --port <N> --confirm-bench-only session --valve-policy drop
  python -I plc_bench.py --host 192.168.0.150 --port <N> --confirm-bench-only t18 --valve-policy drop

  The Modbus port has no default: the maker's documents do not state it (docs/HARDWARE-FINDINGS.md 25.8).
  192.168.0.150 is the maker's factory default address (DOC); use whatever address the bench set.

THE WINDOW (head-plc/INTERFACE.md 7.2)
  Every move is checked before it is sent against the window of the best-estimate build: SPEED, |DELTA| and the
  ramp time t = ceil(1000 x SPEED / ACCEL) ms. The window is read from ladder/axis_pins.json with its gaps filled
  from ladder/axis_pins.guess.json by gen_axis_blocks.apply_guess, the same function the build is generated with,
  so the two cannot disagree. A move outside it is refused here unless that one command carries --outside-window.

AXES 4 AND 6 ARE NOT MOVED (decided 2026-11-02, until bench rule R8 changes)
  The channel blocks of pulse channels Y4 (axis 4, Z5) and Y6 (axis 6, Z7) overlap the span bench rule R8 keeps
  read-only, D8410 to D8419, M8438 and D8438 (the manual names D8410 to D8416 as RS2 channel-2 words, D8419 as a
  display of unstated scope and D8438 as the COM2 error code; DOC against DOC, HARDWARE-FINDINGS 25.4). On a move of
  those channels the best-estimate build writes D8412, D8413, D8418 and D8419 (axis 4) and D8438 (axis 6). So this program refuses MOVE_REL, MOVE_ABS and the T18 card on axes 4 and 6
  before anything is written. No flag overrides it. The refusal lifts only when hamed resolves the COM2 collision
  (row T15-14) and changes R8. Reading the status of those axes is still allowed.

Python standard library only. Run it with python -I.
"""
from __future__ import annotations

import argparse
import datetime
import json
import os
import shlex
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
HOST_DIR = os.path.normpath(os.path.join(HERE, os.pardir, "host"))
LADDER_DIR = os.path.normpath(os.path.join(HERE, os.pardir, "ladder"))
for _d in (HERE, HOST_DIR, LADDER_DIR):
    if _d not in sys.path:
        sys.path.insert(0, _d)

import gen_axis_blocks as G      # noqa: E402  the window comes from the generator's own merge
import plc_link as L             # noqa: E402  the reference link: every write goes through it
import plc_probe as P            # noqa: E402  ONE list of machine addresses (check_target)

TOOL_VERSION = "0.1.0"
PINS_PATH = os.path.join(LADDER_DIR, "axis_pins.json")
GUESS_PATH = os.path.join(LADDER_DIR, "axis_pins.guess.json")
WINDOW_KEYS = ("speed_hz_min", "speed_hz_max", "count_abs_max", "ramp_time_ms_min", "ramp_time_ms_max")

# ARM ceilings by default: the speeds this project ASSUMES for the mechanics (docs/HEAD-PLC.md 2.1, GUESS), with the
# acceleration at the top of the window for that speed. Never the build's pulse-engine ceilings.
DEFAULT_Z_SPEED, DEFAULT_Z_ACCEL = 1000, 20000
DEFAULT_R_SPEED, DEFAULT_R_ACCEL = 5900, 118000

# The one list of axes this program never moves: axis -> (its pulse channel, the words inside the R8 span a move of it writes in the
# best-estimate build). The Y4 block (D8410 to D8419) and the Y6 word D8438 lie in the span bench rule R8 keeps read-only
# (COM2 per the maker's manual, DOC against DOC, HARDWARE-FINDINGS 25.4; the manual does not name D8417 or D8418). Each axis's block-register rung in ladder/head_v0.guess.il.txt writes the words listed
# here; D8413 is a 32-bit DMOV and so also covers D8414. Bench rule R8 keeps that span read-only, so a move of
# these axes is refused before anything is sent, with no override, until hamed resolves the COM2 collision (row
# T15-14) and changes R8. Reading their status stays allowed. test_plc_bench.py checks this table against the IL.
COM2_BLOCKED_AXES = {4: ("Y4", ("D8412", "D8413", "D8418", "D8419")),
                     6: ("Y6", ("D8438",))}

OUTCOME_FA = {"ACCEPTED": "پذیرفته شد", "REJECTED": "رد شد", "UNCONFIRMED": "نامعلوم (نه پذیرش و نه رد ثابت شد)",
              "REFUSED": "فرستاده نشد", "RESTARTED": "PLC ری‌استارت شد", "DROPPED": "از صف حذف شد"}
STOP_FA = {L.ACKNOWLEDGED: "توقف ثابت شد", L.SENT_NOT_CONFIRMED: "فرستاده شد ولی ثابت نشد", L.NOT_SENT: "فرستاده نشد"}


class Refused(Exception):
    """The program refuses to do what was asked; nothing was sent for it."""


# ------------------------------------------------------------------------------------------------
# Clocks: one call site each, so tests can replace them.
# ------------------------------------------------------------------------------------------------
def now_wall():
    return datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="milliseconds")


def now_mono():
    return time.monotonic()


# ------------------------------------------------------------------------------------------------
# The window of the best-estimate build
# ------------------------------------------------------------------------------------------------
class Window:
    """INTERFACE.md 7.2: 10 <= SPEED <= 200000, |DELTA| <= 999999, 50 <= t <= 5000 ms (values from the pin tables).
    Each value keeps the label of where it came from: 'axis_pins.json' (a bench fact) or the guess file's label."""

    def __init__(self, values, labels, accel_ceiling, family, unit):
        self.v, self.labels = dict(values), dict(labels)
        self.accel_ceiling, self.family, self.unit = accel_ceiling, family, unit

    @classmethod
    def load(cls, pins_path=PINS_PATH, guess_path=GUESS_PATH):
        pins, _ = G.load_json(pins_path)
        guess, _ = G.load_json(guess_path)
        try:
            table, used, _kept, _caps = G.apply_guess(pins, guess)
        except G.Refusal as exc:                         # the generator refuses the merge: no window, nothing sent
            raise Refused("the pin tables cannot be merged: %s" % "; ".join(exc.problems))
        from_guess = {k: lab for k, _v, lab in used}
        missing = [k for k in WINDOW_KEYS + ("family", "ramp_reg_unit") if table.get(k) is None]
        if missing:
            raise Refused("the pin tables leave %s unknown, so no window can be checked" % ", ".join(missing))
        if table["family"] != "DRVI" or table["ramp_reg_unit"] != "ms":
            raise Refused("the window of INTERFACE.md 7.2 is for the DRVI family with a ms ramp register; the tables say "
                          "%r with %r" % (table["family"], table["ramp_reg_unit"]))
        vals = {k: table[k] for k in WINDOW_KEYS}
        labels = {k: from_guess.get(k, "axis_pins.json") for k in WINDOW_KEYS}
        return cls(vals, labels, G.accel_ceiling(table), table["family"], table["ramp_reg_unit"])

    @staticmethod
    def ramp_ms(speed, accel):
        """t = ceil(1000 x SPEED / ACCEL), exactly as the build computes it."""
        if accel <= 0:
            raise ValueError("ACCEL must be at least 1")
        return (1000 * speed + accel - 1) // accel

    def problems(self, delta, speed, accel):
        v, out = self.v, []
        if speed < 1 or accel < 1:
            return ["SPEED and ACCEL must be at least 1 (the contract refuses 0 with RANGE)"]
        if not v["speed_hz_min"] <= speed <= v["speed_hz_max"]:
            out.append("SPEED %d is outside %d to %d Hz" % (speed, v["speed_hz_min"], v["speed_hz_max"]))
        if abs(delta) > v["count_abs_max"]:
            out.append("|DELTA| %d is above %d" % (abs(delta), v["count_abs_max"]))
        if accel > self.accel_ceiling:
            out.append("ACCEL %d is above %d, the most the build can realise" % (accel, self.accel_ceiling))
        t = self.ramp_ms(speed, accel)
        if not v["ramp_time_ms_min"] <= t <= v["ramp_time_ms_max"]:
            out.append("ramp time %d ms is outside %d to %d ms" % (t, v["ramp_time_ms_min"], v["ramp_time_ms_max"]))
        return out

    def accel_range(self, speed):
        """(lowest, highest) ACCEL the window allows at this SPEED, exact for the build's t = ceil(1000 x SPEED / ACCEL):
        t <= max  <=>  ACCEL >= 1000 x SPEED / max;  t >= min  <=>  1000 x SPEED / ACCEL > min - 1."""
        v = self.v
        lo = max(1, -(-1000 * speed // v["ramp_time_ms_max"]))
        hi = min(self.accel_ceiling, (1000 * speed - 1) // (v["ramp_time_ms_min"] - 1))
        return lo, hi

    def describe(self):
        v, lab = self.v, self.labels
        return ("SPEED %d..%d Hz (%s/%s), |DELTA| <= %d (%s), ramp %d..%d ms (%s/%s), ACCEL <= %d" % (
            v["speed_hz_min"], v["speed_hz_max"], lab["speed_hz_min"], lab["speed_hz_max"], v["count_abs_max"],
            lab["count_abs_max"], v["ramp_time_ms_min"], v["ramp_time_ms_max"], lab["ramp_time_ms_min"],
            lab["ramp_time_ms_max"], self.accel_ceiling))


# ------------------------------------------------------------------------------------------------
# Log (written BEFORE the next action) and console
# ------------------------------------------------------------------------------------------------
class EventLog:
    """One JSON object per line, flushed and synced at every event, so a crash leaves the record of what was sent."""

    def __init__(self, path):
        self.path = path
        self._f = open(path, "a", encoding="utf-8")

    def event(self, name, **fields):
        rec = {"t_wall": now_wall(), "t_mono": round(now_mono(), 6), "event": name}
        rec.update(fields)
        self._f.write(json.dumps(rec, ensure_ascii=False, default=_jsonable) + "\n")
        self._f.flush()
        try:
            os.fsync(self._f.fileno())
        except OSError:
            pass

    def close(self):
        try:
            self._f.close()
        except OSError:
            pass


def _jsonable(o):
    if hasattr(o, "__dataclass_fields__"):
        import dataclasses
        return dataclasses.asdict(o)
    if isinstance(o, (set, frozenset, tuple)):
        return list(o)
    return str(o)


class Console:
    def __init__(self, inp=None, out=None):
        self._in = inp or input
        self._out = out or (lambda s: print(s, flush=True))

    def say(self, *lines):
        for line in lines:
            self._out(line)

    def ask(self, prompt):
        return self._in(prompt)


# ------------------------------------------------------------------------------------------------
# Address and arguments
# ------------------------------------------------------------------------------------------------
def check_target(host):
    """plc_probe's rule, imported, not copied: a literal private, loopback or link-local IPv4 address, never one of
    this machine's recorded addresses. No override."""
    try:
        return P.check_target(host)
    except P.TargetRefused as exc:
        raise Refused(str(exc))


def axis_name(a):
    return ("Z%d" % (a + 1)) if a < 8 else ("R%d" % (a - 7))


def com2_refusal(axis):
    """The refusal text for a move on an axis of COM2_BLOCKED_AXES, or None if the axis may be moved."""
    if axis not in COM2_BLOCKED_AXES:
        return None
    chan, words = COM2_BLOCKED_AXES[axis]
    return ("no move on axis %d (%s, pulse channel %s): a move of it in the best-estimate build writes %s, inside "
            "the span bench rule R8 keeps read-only (D8410 to D8419, M8438, D8438; the manual gives D8410 to D8416, M8438 and D8438 to COM2). This refusal lifts only when "
            "hamed resolves the COM2 collision (T15-14) and changes R8. Reading its status is still allowed" % (
                axis, axis_name(axis), chan, ", ".join(words)))


def check_axis_movable(axis):
    """Refuse a move on an axis of COM2_BLOCKED_AXES. Called before anything is read or written for the move."""
    why = com2_refusal(axis)
    if why is not None:
        raise Refused(why)


def parse_int(text):
    t = text.strip().lower()
    return int(t, 16) if t.startswith("0x") else int(t, 2) if t.startswith("0b") else int(t)


# ------------------------------------------------------------------------------------------------
# The bench
# ------------------------------------------------------------------------------------------------
class Bench:
    """Everything the session and the T18 steps do, on one PlcLink. link must be open. pause_hb / resume_hb stop and
    restart the heartbeat (the watchdog step); sleep waits on the link's clock."""

    def __init__(self, link, window, cfg, log, console, pause_hb=None, resume_hb=None, sleep=None):
        self.link, self.window, self.cfg, self.log, self.con = link, window, cfg, log, console
        self.C = link.C
        self._pause_hb = pause_hb or (lambda: link.heartbeat.stop())
        self._resume_hb = resume_hb or (lambda: link.heartbeat.start())
        self.sleep = sleep or link.clock.sleep
        self.policy_name = {e["code"]: e["name"] for e in self.C.rm["enums"]["valve_policy"]}
        self.fault_name = {e["code"]: e["name"] for e in self.C.rm["enums"]["fault_code"]}

    # ---- reading
    def read_status(self):
        p = self.link.poll()
        self.log.event("status", status=p.status, health=p.health.text, error=p.error)
        return p

    def show_status(self):
        p = self.read_status()
        st = p.status
        if st is None:
            self.con.say("وضعیت خوانده نشد: %s" % (p.error or p.health.text))
            return None
        flags = [n for n, on in (("RUN_ALIVE", st.run_alive), ("STOP_LATCHED", st.stop_latched), ("ARMED", st.armed),
                                 ("WDOG_TRIPPED", st.wdog_tripped), ("FAULT", st.fault)) if on]
        self.con.say(
            "STATE: %s" % (" ".join(flags) or "-"),
            "STOP_CAUSE = %s   FAULT_CODE = %d (%s)   STOP_EPOCH = %d   STOP_REQ_COUNT = %d   BOOT_COUNT = %d" % (
                st.stop_cause_name, st.fault_code, self.fault_name.get(st.fault_code, "?"), st.stop_epoch,
                st.stop_req_count, st.boot_count),
            "ACK_SEQ = %d   LAST_ERROR = %s   HOST_HB_AGE_MS = %d   ACTIVE_WDOG_MS = %d   VALVE_POLICY = %s" % (
                st.ack_seq, st.last_error_name, st.host_hb_age_ms, st.active_wdog_ms,
                self.policy_name.get(st.active_valve_policy, "?")),
            "BUSY = 0x%04X   AXIS_FAULT = 0x%04X   VALVE_CMD = 0x%02X   VALVE_STATE = 0x%02X" % (
                st.busy_mask, st.fault_mask, st.valve_cmd, st.valve_state),
            "health: %s" % p.health.text)
        return st

    def axis_status(self, axes):
        try:
            ax = self.link.read_axis_status(axes)
        except L.TransportError as exc:
            self.log.event("axis_status_failed", error=str(exc))
            self.con.say("وضعیت محورها خوانده نشد: %s" % exc)
            return {}
        self.log.event("axis_status", axes={a: s for a, s in ax.items()})
        return ax

    def show_axes(self, axes):
        ax = self.axis_status(axes)
        for a in sorted(ax):
            s = ax[a]
            bits = [n for n, on in (("BUSY", s.busy), ("DONE", s.done), ("ABORTED", s.aborted),
                                    ("COUNT_VALID", s.count_valid), ("FAULT", s.fault)) if on]
            self.con.say("  %-3s count %+d  ERR %d  %s  (شمارش فرمان‌داده‌شده، نه اندازه‌گیری)" % (
                axis_name(a), s.count, s.err, " ".join(bits) or "-"))
        return ax

    # ---- results
    def _report(self, what, res):
        self.log.event("result", what=what, outcome=res.outcome, seq=res.seq, error=res.error_name,
                       error_axis=res.error_axis, reason=res.reason, resends=res.resends)
        extra = ""
        if res.outcome == "REJECTED":
            extra = "  خطا: %s%s" % (res.error_name, "" if res.error_axis is None else " محور %s" % axis_name(res.error_axis))
        elif res.reason:
            extra = "  (%s)" % res.reason
        self.con.say("%s: %s%s" % (what, OUTCOME_FA.get(res.outcome, res.outcome), extra))
        return res

    def _send(self, what, fn, *args, **fields):
        self.log.event("send", what=what, **fields)          # logged BEFORE the write
        try:
            res = fn(*args)
        except (ValueError, L.LinkError) as exc:
            self.log.event("send_failed", what=what, error="%s: %s" % (type(exc).__name__, exc))
            self.con.say("%s: فرستاده نشد (%s)" % (what, exc))
            return None
        return self._report(what, res)

    # ---- commands
    def cmd_clear(self):
        """H11: the operator types the STOP_EPOCH just shown."""
        st = self.show_status()
        if st is None:
            return None
        if not (st.stop_latched or st.wdog_tripped or st.fault):
            self.con.say("چیزی برای پاک کردن نیست.")
        ans = self.con.ask("برای پاک کردن توقف، عدد STOP_EPOCH بالا (%d) را تایپ کنید، یا Enter برای لغو: " % st.stop_epoch)
        self.log.event("operator_epoch", shown=st.stop_epoch, typed=ans)
        if not ans.strip():
            self.con.say("لغو شد.")
            return None
        try:
            epoch = parse_int(ans)
        except ValueError:
            self.con.say("عدد نبود. لغو شد.")
            return None
        if epoch != st.stop_epoch:
            self.con.say("عدد با STOP_EPOCH نشان‌داده‌شده یکی نیست. فرستاده نشد.")
            self.log.event("operator_epoch_mismatch", shown=st.stop_epoch, typed=epoch)
            return None
        return self._send("CLEAR_FAULT", self.link.clear_fault, epoch, epoch=epoch)

    def cmd_arm(self):
        caps = self.link.caps or {}
        cfg = self.cfg
        bad = []
        for f in ("z_max_speed", "z_max_accel", "r_max_speed", "r_max_accel"):
            have = caps.get(f)                               # plc_link reads CAP_* into these keys
            if have is None:
                bad.append("CAP %s was not read" % f)
            elif have == 0 or getattr(cfg, f) > have:
                bad.append("config %s %d against the PLC's CAP %d" % (f, getattr(cfg, f), have))
        if bad:
            self.con.say("ARM فرستاده نشد. سقف‌های تنظیم بالاتر از سقف PLC هستند یا PLC سقف صفر دارد (برنامه‌ی اصلی، نه بهترین "
                         "تخمین): " + "; ".join(bad))
            self.log.event("arm_refused_locally", problems=bad, caps=caps)
            return None
        return self._send("ARM", self.link.arm, cfg, config=cfg)

    def cmd_disarm(self):
        return self._send("DISARM", self.link.disarm)

    def cmd_zero(self, axis, count):
        """SET_COUNT: the operator declares where the axis is. On the bench nothing moves; it only sets the count."""
        return self._send("SET_COUNT %s := %d" % (axis_name(axis), count), self.link.set_count,
                          {axis: L.AxisParams(count, 0, 0)}, axis=axis, count=count)

    def check_move(self, delta, speed, accel, outside=False):
        probs = self.window.problems(delta, speed, accel)
        if probs and not outside:
            lo, hi = self.window.accel_range(speed) if speed >= 1 else (None, None)
            raise Refused("outside the build's window (INTERFACE.md 7.2): %s. At SPEED %d the window allows ACCEL %s to %s. "
                          "Add --outside-window only for the T18 steps that must show the build refusing it" % (
                              "; ".join(probs), speed, lo, hi))
        return probs

    def cmd_move(self, axis, value, speed, accel, outside=False, absolute=False, wait=True):
        check_axis_movable(axis)                             # axes 4 and 6: refused before any read or write (R8)
        if absolute:
            ax = self.axis_status([axis]).get(axis)
            if ax is None or not ax.count_valid:
                raise Refused("MOVE_ABS needs a valid count on %s (read it first; zero it with SET_COUNT)" % axis_name(axis))
            delta = value - ax.count
        else:
            delta = value
        probs = self.check_move(delta, speed, accel, outside)
        t = Window.ramp_ms(speed, accel)
        what = "%s %s %+d at %d Hz, ACCEL %d (ramp %d ms)%s" % ("MOVE_ABS" if absolute else "MOVE_REL", axis_name(axis), value,
                                                              speed, accel, t, ", OUTSIDE THE WINDOW" if probs else "")
        fn = self.link.move_abs if absolute else self.link.move_rel
        res = self._send(what, fn, {axis: L.AxisParams(value, speed, accel)}, axis=axis, value=value, speed=speed,
                         accel=accel, ramp_ms=t, outside_window=bool(probs), window_problems=probs)
        if res is None or not res.accepted or not wait:
            return res, None
        return res, self.wait_move(res, abs(delta), speed, t)

    def wait_move(self, res, dist, speed, ramp_ms):
        timeout = dist / float(speed) + 2.0 * ramp_ms / 1000.0 + 2.0
        self.log.event("wait_done", seq=res.seq, timeout_s=round(timeout, 3))
        rep = self.link.wait_done(res, timeout_s=timeout)
        self.log.event("done", seq=res.seq, done=rep.done, reason=rep.reason, axes=rep.axis_status)
        self.con.say("پایان حرکت: %s (%s)" % ("بله" if rep.done else "نه", rep.reason))
        return rep

    def cmd_valve(self, mask, value):
        return self._send("VALVE_SET mask 0x%02X value 0x%02X" % (mask, value), self.link.valve_set, mask, value,
                          mask=mask, value=value)

    def cmd_stop(self, why="operator"):
        self.log.event("send", what="STOP (door)", why=why)  # logged BEFORE the write
        rep = self.link.send_stop()
        self.log.event("stop", verdict=rep.verdict, detail=rep.detail, writes_acked=rep.writes_acked,
                       stop_req_count=rep.stop_req_count, elapsed_s=round(rep.elapsed_s, 4))
        self.con.say("STOP از راه در توقف: %s (%s)" % (STOP_FA.get(rep.verdict, rep.verdict), rep.detail))
        return rep

    def cmd_stopall(self):
        return self._send("STOP_ALL", self.link.stop_all)

    def shutdown(self):
        """Every valve output off (accepted in every state), the stop through the door, then close. The PLC's watchdog
        trips by itself when the heartbeat ends."""
        self.con.say("خروج: همه‌ی شیرها خاموش، توقف، بستن اتصال.")
        try:
            if self.link.health().has("UNRESOLVED_COMMAND"):
                self.con.say("یک فرمان بی‌جواب مانده؛ خاموش کردن شیرها از صندوق فرمان ممکن نیست. فقط توقف فرستاده می‌شود.")
            else:
                self.cmd_valve(0xFF, 0)
        finally:
            try:
                self.cmd_stop(why="shutdown")
            finally:
                self.link.close()
                self.log.event("closed")

    # ---- interactive session
    HELP = [
        "فرمان‌ها (عددها دهدهی، یا 0x برای هگز):",
        "  status                       وضعیت PLC",
        "  axes [a ...]                 وضعیت محورها (0 تا 7 = Z1..Z8، 8 تا 15 = R1..R8)",
        "  محورهای 4 و 6 (Z5 و Z7) حرکت داده نمی‌شوند: کلمه‌های محدوده‌ی R8 (برخورد COM2). خواندن وضعیت‌شان آزاد است.",
        "  window SPEED ACCEL           زمان رمپ و اینکه داخل پنجره‌ی برنامه هست یا نه",
        "  clear                        پاک کردن توقف (عدد STOP_EPOCH را می‌پرسد)",
        "  arm | disarm",
        "  zero A COUNT                 SET_COUNT: اعلام شمارش محور A",
        "  move A DELTA SPEED ACCEL [--outside-window] [--nowait]",
        "  moveto A TARGET SPEED ACCEL [--outside-window] [--nowait]",
        "  valve MASK VALUE             VALVE_SET (بیت n = شیر نازل n+1)",
        "  stop                         توقف از راه در توقف (اتصال جدا)",
        "  stopall                      STOP_ALL از صندوق فرمان",
        "  quit                         شیرها خاموش، توقف، خروج",
        "Ctrl+C هر وقت: توقف از راه در توقف.",
    ]

    def run_line(self, line):
        """One session command. Returns False to leave the session."""
        try:
            words = shlex.split(line)
        except ValueError as exc:
            self.con.say("نفهمیدم: %s" % exc)
            return True
        if not words:
            return True
        flags = {w for w in words if w.startswith("--")}
        args = [w for w in words if not w.startswith("--")]
        cmd, rest = args[0].lower(), args[1:]
        unknown = flags - {"--outside-window", "--nowait"}
        if unknown:
            self.con.say("گزینه‌ی ناشناخته: %s" % " ".join(sorted(unknown)))
            return True
        self.log.event("operator_command", line=line)
        try:
            if cmd in ("quit", "exit", "q"):
                return False
            if cmd in ("help", "?"):
                self.con.say(*self.HELP)
            elif cmd == "status":
                self.show_status()
            elif cmd == "axes":
                axes = [parse_int(x) for x in rest] or list(range(self.C.n_axes))
                self.show_axes(axes)
            elif cmd == "window":
                sp, ac = parse_int(rest[0]), parse_int(rest[1])
                probs = self.window.problems(0, sp, ac)
                self.con.say("رمپ %d ms. %s. پنجره: %s" % (Window.ramp_ms(sp, ac), "داخل پنجره" if not probs else "بیرون: " + "; ".join(probs),
                                                         self.window.describe()))
            elif cmd == "clear":
                self.cmd_clear()
            elif cmd == "arm":
                self.cmd_arm()
            elif cmd == "disarm":
                self.cmd_disarm()
            elif cmd == "zero":
                self.cmd_zero(self._axis(rest[0]), parse_int(rest[1]))
            elif cmd in ("move", "moveto"):
                self.cmd_move(self._axis(rest[0]), parse_int(rest[1]), parse_int(rest[2]), parse_int(rest[3]),
                              outside="--outside-window" in flags, absolute=(cmd == "moveto"), wait="--nowait" not in flags)
            elif cmd == "valve":
                self.cmd_valve(parse_int(rest[0]), parse_int(rest[1]))
            elif cmd == "stop":
                self.cmd_stop()
            elif cmd == "stopall":
                self.cmd_stopall()
            else:
                self.con.say("فرمان ناشناخته. help را بزنید.")
        except Refused as exc:
            self.log.event("refused", line=line, reason=str(exc))
            self.con.say("فرستاده نشد: %s" % exc)
        except (IndexError, ValueError) as exc:
            self.con.say("آرگومان‌ها درست نیست (%s). help را بزنید." % exc)
        return True

    def _axis(self, text):
        a = parse_int(text)
        if not 0 <= a < self.C.n_axes:
            raise ValueError("axis must be 0 to %d" % (self.C.n_axes - 1))
        return a

    def session(self):
        self.con.say(*self.HELP)
        while True:
            try:
                line = self.con.ask("plc> ")
            except EOFError:
                break
            except KeyboardInterrupt:
                self.cmd_stop(why="Ctrl+C")
                continue
            try:
                if not self.run_line(line):
                    break
            except KeyboardInterrupt:
                self.cmd_stop(why="Ctrl+C")


# ------------------------------------------------------------------------------------------------
# The guided T18 steps (card T18 step 5)
# ------------------------------------------------------------------------------------------------
class T18:
    """Each step says what to watch, sends, and prints what the PLC reports against what the build is expected to
    report. 'matches' covers only what the PLC reports; the pulse count and the direction level are the scope's,
    and the operator writes them into RESULTS-FA.md. Any answer other than Enter between steps stops the run."""

    def __init__(self, bench, axis=0, valve=0):
        self.b, self.axis, self.valve = bench, axis, valve
        self.z = axis < 8
        self.home = -2100 if self.z else 0          # an operator zero in the middle of the Z limits
        self.rows = []

    def _row(self, rid, matches, note):
        self.rows.append((rid, matches, note))
        self.b.log.event("t18_row", row=rid, matches=matches, note=note)
        self.b.con.say("%s: %s. %s" % (rid, {True: "مطابق انتظار", False: "مخالف انتظار", None: "خواندنی نیست"}[matches], note))

    def _gate(self, rid, title, watch, expect):
        b = self.b
        b.con.say("", "== %s  %s" % (rid, title), "ببینید: " + watch, "انتظار: " + expect)
        ans = b.con.ask("Enter برای اجرا، هر چیز دیگر برای پایان: ")
        b.log.event("t18_step", row=rid, title=title, answer=ans)
        return ans.strip() == ""

    def _status(self):
        p = self.b.read_status()
        return p.status

    def _clear_and_arm(self, rid):
        r = self.b.cmd_clear()
        a = self.b.cmd_arm()
        ok = bool(r and r.accepted and a and a.accepted)
        if not ok:
            self._row(rid, False, "پاک کردن و ARM دوباره انجام نشد؛ کارت متوقف می‌شود")
        return ok

    def _outside_params(self):
        """A move module A accepts (within the ARM ceilings) and the window refuses: (speed, accel) for a ramp too short
        and for a ramp too long, or a Refused if the ceilings leave no such move."""
        cfg, w = self.b.cfg, self.b.window
        cs, ca = (cfg.z_max_speed, cfg.z_max_accel) if self.z else (cfg.r_max_speed, cfg.r_max_accel)
        short_speed = max(w.v["speed_hz_min"], 100)
        short = (short_speed, min(ca, w.accel_ceiling))
        long_speed = min(cs, 1000)
        long_ = (long_speed, max(1, (3000 * long_speed) // (4 * w.v["ramp_time_ms_max"])))   # a ramp of about 4/3 the maximum
        for sp, ac, want in ((short[0], short[1], "short"), (long_[0], long_[1], "long")):
            t = Window.ramp_ms(sp, ac)
            if sp > cs or ac > ca or (want == "short" and t >= w.v["ramp_time_ms_min"]) or (
                    want == "long" and t <= w.v["ramp_time_ms_max"]):
                raise Refused("with these ARM ceilings no move inside them falls %s of the window" % want)
        return short, long_

    def run(self):
        b, a = self.b, self.axis
        n = axis_name(a)
        why = com2_refusal(a)
        if why is not None:                                  # before any step, so nothing is written
            b.con.say("کارت T18 اجرا نمی‌شود: %s" % why)
            b.log.event("t18_refused", axis=a, reason=why)
            return self.rows
        try:
            short, long_ = self._outside_params()
        except Refused as exc:
            b.con.say("کارت T18 اجرا نمی‌شود: %s" % exc)
            return self.rows
        caps = b.link.caps or {}
        if not caps or any(v == 0 for v in caps.values()):
            b.con.say("این PLC سقف صفر گزارش می‌کند: برنامه‌ی بارگذاری‌شده بهترین تخمین نیست. کارت T18 اجرا نمی‌شود.")
            b.log.event("t18_refused", caps=caps)
            return self.rows
        steps = [
            ("T18-13", "حالت پس از بوت", "فقط خواندن؛ هیچ پالسی و هیچ LED روشنی",
             "STOP_LATCHED روشن، علت BOOT، ARMED خاموش", self.s_boot),
            ("T18-14", "پاک کردن توقف با عدد STOP_EPOCH", "عدد را خودتان تایپ کنید",
             "پذیرفته شد؛ STOP_LATCHED و WDOG_TRIPPED خاموش", self.s_clear),
            ("T18-15", "ARM با کلمه‌های تنظیم", "هیچ پالسی و هیچ LED",
             "پذیرفته شد؛ ARMED روشن؛ ACTIVE_WDOG_MS و VALVE_POLICY همان تنظیم", self.s_arm),
            ("T18-16", "اعلام شمارش %s = %d" % (n, self.home), "هیچ پالسی (SET_COUNT چیزی را حرکت نمی‌دهد)",
             "پذیرفته شد؛ COUNT_VALID روشن؛ شمارش %d" % self.home, self.s_zero),
            ("T18-17", "حرکت %s به اندازه‌ی −2000 با 500 Hz و رمپ 300 ms" % n,
             "اسکوپ روی هدر محور: تعداد پالس، حدود 0.3 ثانیه شتاب در دو سر، و سطح خط DIR (برای حرکت منفی)",
             "پایان حرکت؛ شمارش %d؛ 2000 پالس روی اسکوپ" % (self.home - 2000), self.s_move1),
            ("T18-18", "حرکت %s به اندازه‌ی +2000 با 1000 Hz و رمپ 200 ms" % n,
             "تعداد پالس و سطح خط DIR (برای حرکت مثبت)", "پایان حرکت؛ شمارش %d" % self.home, self.s_move2),
            ("T18-19", "حرکت با رمپ کوتاه‌تر از پنجره (%d Hz، ACCEL %d، رمپ %d ms)" % (short[0], short[1], Window.ramp_ms(*short)),
             "هیچ پالسی نباید بیاید؛ بعد در GX Works2 مقدار D%d را بخوانید" % (1100 + a),
             "صندوق فرمان آن را می‌پذیرد، بعد FAULT با FAULT_CODE = 1 (PULSE_ENGINE)، توقف با علت FAULT، ARMED خاموش؛ D%d = 1" % (1100 + a),
             lambda: self.s_outside("T18-19", short)),
            ("T18-20", "حرکت با رمپ بلندتر از پنجره (%d Hz، ACCEL %d، رمپ %d ms)" % (long_[0], long_[1], Window.ramp_ms(*long_)),
             "هیچ پالسی؛ D%d" % (1100 + a), "مثل T18-19", lambda: self.s_outside("T18-20", long_)),
            ("T18-21", "توقف از راه در توقف، یک ثانیه پس از شروع یک حرکت 4.3 ثانیه‌ای",
             "اسکوپ: پالس‌ها فوری قطع شدند یا با کاهش سرعت؟ تعداد پالس تا توقف",
             "توقف ثابت شد؛ علت STOP_REQ؛ محور ABORTED و COUNT_VALID خاموش؛ کمتر از 2000 پالس", self.s_stop_mid),
            ("T18-22", "حرکت بعدی همان محور پس از توقف (+500 با 500 Hz)", "500 پالس روی اسکوپ",
             "پاک کردن، ARM و اعلام شمارش پذیرفته شد؛ پایان حرکت", self.s_after_stop),
            ("T18-23", "شیر نازل %d روشن و خاموش" % (self.valve + 1), "LED روی Y%o" % (0o40 + self.valve),
             "VALVE_CMD و VALVE_STATE بیت %d روشن، بعد خاموش" % self.valve, self.s_valve),
            ("T18-24", "شیر روشن، بعد توقف", "LED در لحظه‌ی توقف",
             "با DROP خاموش می‌شود، با HOLD روشن می‌ماند (انتخاب این اجرا: %s)" % b.policy_name.get(b.cfg.valve_policy, "?"),
             self.s_valve_stop),
            ("T18-25", "watchdog: heartbeat 1.5 ثانیه قطع", "هیچ پالسی؛ LEDها خاموش (اگر DROP)",
             "WDOG_TRIPPED روشن، توقف با علت WATCHDOG، ARMED خاموش؛ پس از برگشت heartbeat پاک کردن پذیرفته شد", self.s_watchdog),
            ("T18-26", "پایان: شیرها خاموش، DISARM، توقف", "هیچ پالسی، LEDها خاموش", "توقف ثابت شد", self.s_end),
        ]
        try:
            for rid, title, watch, expect, fn in steps:
                if not self._gate(rid, title, watch, expect):
                    b.con.say("پایان به خواست اپراتور.")
                    break
                if fn() is False:
                    break
        except KeyboardInterrupt:
            b.cmd_stop(why="Ctrl+C during T18")
        except Refused as exc:
            b.con.say("فرستاده نشد: %s" % exc)
            b.log.event("refused", reason=str(exc))
        b.con.say("", "خلاصه (فقط آنچه PLC گزارش کرد؛ تعداد پالس و سطح DIR را از اسکوپ در RESULTS-FA.md بنویسید):")
        for rid, matches, note in self.rows:
            b.con.say("  %s  %s  %s" % (rid, {True: "مطابق", False: "مخالف", None: "-"}[matches], note))
        return self.rows

    # ---- steps
    def s_boot(self):
        st = self._status()
        if st is None:
            self._row("T18-13", None, "وضعیت خوانده نشد")
            return False
        self.b.show_status()
        ok = st.stop_latched and st.stop_cause_name == "BOOT" and not st.armed
        self._row("T18-13", ok, "STOP_LATCHED=%s cause=%s ARMED=%s WDOG_TRIPPED=%s" % (
            st.stop_latched, st.stop_cause_name, st.armed, st.wdog_tripped))

    def s_clear(self):
        r = self.b.cmd_clear()
        st = self._status()
        ok = bool(r and r.accepted and st and not st.stop_latched and not st.wdog_tripped)
        self._row("T18-14", ok, "CLEAR_FAULT %s" % (r.outcome if r else "not sent"))
        return ok or False

    def s_arm(self):
        r = self.b.cmd_arm()
        st = self._status()
        ok = bool(r and r.accepted and st and st.armed and st.active_wdog_ms == self.b.cfg.wdog_ms
                  and st.active_valve_policy == self.b.cfg.valve_policy)
        self._row("T18-15", ok, "ARM %s" % (r.outcome if r else "not sent"))
        return ok or False

    def _count(self):
        return self.b.axis_status([self.axis]).get(self.axis)

    def s_zero(self):
        r = self.b.cmd_zero(self.axis, self.home)
        ax = self._count()
        ok = bool(r and r.accepted and ax and ax.count_valid and ax.count == self.home)
        self._row("T18-16", ok, "count %s" % (ax.count if ax else "?"))
        return ok or False

    def _move(self, rid, delta, speed, accel, want):
        r, rep = self.b.cmd_move(self.axis, delta, speed, accel)
        ax = self._count()
        ok = bool(r and r.accepted and rep and rep.done and ax and ax.count == want)
        note = "count %s (expected %d); pulses and DIR level: read the scope" % (ax.count if ax else "?", want)
        if not ok:
            # Say why, so the operator can tell a refusal of the build (PULSE_ENGINE, with its reason in D1100+a, a private
            # word of module B that the contract does not carry) from a count that came out wrong.
            st = self._status()
            note += "; mailbox %s, FAULT_CODE %s, cause %s" % (
                r.outcome if r else "not sent", st.fault_code if st else "?", st.stop_cause_name if st else "?")
            if st and st.fault_code == 1:
                note += ("; PULSE_ENGINE: read D%d in GX Works2 (1 outside the window, 2 a word did not read back, 3 no start "
                         "within the timeout, 4 the channel was still busy from an earlier train: wait for it to end, then "
                         "CLEAR and ARM)" % (1100 + self.axis))
        self._row(rid, ok, note)
        return ok or False

    def s_move1(self):
        return self._move("T18-17", -2000, 500, 1667, self.home - 2000)

    def s_move2(self):
        return self._move("T18-18", 2000, 1000, 5000, self.home)

    def s_outside(self, rid, params):
        sp, ac = params
        r, _ = self.b.cmd_move(self.axis, -100, sp, ac, outside=True, wait=False)
        self.b.sleep(0.3)                                   # a few scans: the build reports PFAULT in the next scan
        st = self._status()
        ax = self._count()
        self.b.show_status()
        ok = bool(r and r.accepted and st and st.fault and st.fault_code == 1 and st.stop_latched
                  and st.stop_cause_name == "FAULT" and not st.armed and ax and ax.fault and ax.count == self.home)
        self._row(rid, ok, "mailbox %s, FAULT_CODE %s, cause %s, count %s; D%d: read it in GX Works2" % (
            r.outcome if r else "not sent", st.fault_code if st else "?", st.stop_cause_name if st else "?",
            ax.count if ax else "?", 1100 + self.axis))
        return self._clear_and_arm(rid)

    def s_stop_mid(self):
        r, _ = self.b.cmd_move(self.axis, -2000, 500, 1667, wait=False)
        if not (r and r.accepted):
            self._row("T18-21", False, "the move was not accepted")
            return False
        self.b.sleep(1.0)
        rep = self.b.cmd_stop(why="T18-21")
        self.b.sleep(0.2)
        st = self._status()
        ax = self._count()
        ok = bool(rep.verdict == L.ACKNOWLEDGED and st and st.stop_latched and st.stop_cause_name == "STOP_REQ"
                  and ax and ax.aborted and not ax.count_valid and self.home - 2000 < ax.count < self.home)
        self._row("T18-21", ok, "stop %s, cause %s, count %s; pulses after the stop and how they ended: read the scope" % (
            rep.verdict, st.stop_cause_name if st else "?", ax.count if ax else "?"))
        return True

    def s_after_stop(self):
        if not self._clear_and_arm("T18-22"):
            return False
        r = self.b.cmd_zero(self.axis, self.home)
        if not (r and r.accepted):
            self._row("T18-22", False, "SET_COUNT %s" % (r.outcome if r else "not sent"))
            return False
        return self._move("T18-22", 500, 500, 1667, self.home + 500)

    def s_valve(self):
        bit = 1 << self.valve
        on = self.b.cmd_valve(bit, bit)
        st1 = self._status()
        self.b.sleep(1.0)
        off = self.b.cmd_valve(bit, 0)
        st2 = self._status()
        ok = bool(on and on.accepted and off and off.accepted and st1 and st1.valve_cmd & bit and st1.valve_state & bit
                  and st2 and not st2.valve_cmd & bit and not st2.valve_state & bit)
        self._row("T18-23", ok, "VALVE_STATE on 0x%02X, off 0x%02X; the LED: look" % (
            st1.valve_state if st1 else 0, st2.valve_state if st2 else 0))
        return ok or False

    def s_valve_stop(self):
        bit = 1 << self.valve
        on = self.b.cmd_valve(bit, bit)
        if not (on and on.accepted):
            self._row("T18-24", False, "VALVE_SET on %s" % (on.outcome if on else "not sent"))
            return False
        self.b.sleep(0.5)
        self.b.cmd_stop(why="T18-24")
        self.b.sleep(0.2)
        st = self._status()
        drop = self.b.cfg.valve_policy == self.b.C.rm["enums"]["valve_policy"][1]["code"]
        want_on = not drop
        ok = bool(st and st.stop_latched and bool(st.valve_cmd & bit) == want_on)
        self._row("T18-24", ok, "policy %s, VALVE_CMD after the stop 0x%02X; the LED: look" % (
            self.b.policy_name.get(self.b.cfg.valve_policy, "?"), st.valve_cmd if st else 0))
        self.b.cmd_valve(bit, 0)                             # off is accepted in every state
        return self._clear_and_arm("T18-24")

    def s_watchdog(self):
        b = self.b
        b.log.event("heartbeat_paused", seconds=1.5)
        b._pause_hb()
        try:
            b.sleep(1.5)
        finally:
            b._resume_hb()
            b.log.event("heartbeat_resumed")
        b.sleep(0.3)
        st = self._status()
        b.show_status()
        tripped = bool(st and st.wdog_tripped and st.stop_latched and st.stop_cause_name == "WATCHDOG" and not st.armed)
        r = b.cmd_clear()
        st2 = self._status()
        ok = tripped and bool(r and r.accepted and st2 and not st2.wdog_tripped and not st2.stop_latched)
        self._row("T18-25", ok, "WDOG_TRIPPED %s, cause %s, CLEAR_FAULT %s" % (
            st.wdog_tripped if st else "?", st.stop_cause_name if st else "?", r.outcome if r else "not sent"))
        return ok or False

    def s_end(self):
        self.b.cmd_valve(0xFF, 0)
        self.b.cmd_disarm()
        rep = self.b.cmd_stop(why="T18-26")
        self._row("T18-26", rep.verdict == L.ACKNOWLEDGED, "stop %s" % rep.verdict)


# ------------------------------------------------------------------------------------------------
# Command line
# ------------------------------------------------------------------------------------------------
BANNER_FA = [
    "plc_bench: برنامه‌ی میز برای PLC هد. این برنامه روی PLC می‌نویسد: heartbeat، ARM، حرکت، شیر و توقف.",
    "فقط روی میز: LED یا مقاومت روی Y40 تا Y47، اسکوپ روی هدر محور، هیچ چیز از ماشین وصل نیست،",
    "لپ‌تاپ جدا با کابل مستقیم. توقف این برنامه فقط به همین PLC می‌رسد و ایمنی نیست؛ E-stop تنها توقف قطع برق است.",
]
BANNER_EN = [
    "plc_bench: bench driver for the head PLC. THIS PROGRAM WRITES: heartbeat, ARM, moves, valves, stop.",
    "Bench only: LEDs on Y40..Y47, a scope on the header, NOTHING of the machine connected, separate laptop, direct cable.",
    "A stop from here reaches only this PLC and is not a safety function; the E-stop is the only stop known to cut power.",
]
REFUSE_FA = ("اجرا رد شد. بدون --confirm-bench-only این برنامه کار نمی‌کند. آن را فقط وقتی بدهید که هیچ درایور، موتور، "
             "شیر، سنسور یا شبکه‌ی ماشین به PLC وصل نیست و این کامپیوتر، کامپیوتر ماشین نیست.")


def build_parser():
    ap = argparse.ArgumentParser(description="Bench driver for the head PLC (writes to the PLC). See the module docstring.")
    ap.add_argument("--host", required=True, help="the PLC's literal IPv4 address on the bench cable")
    ap.add_argument("--port", required=True, type=int, help="Modbus TCP port (no default: the maker does not state it)")
    ap.add_argument("--unit", type=int, default=1, help="Modbus unit id (default 1, a GUESS)")
    ap.add_argument("--offset", type=int, default=0, help="D-to-register offset (default 0, a GUESS)")
    ap.add_argument("--request-timeout", type=float, default=0.25)
    ap.add_argument("--connect-timeout", type=float, default=0.5)
    ap.add_argument("--confirm-bench-only", action="store_true",
                    help="nothing of the machine is connected to the PLC, and this is not the machine PC")
    ap.add_argument("--log", default=None, help="JSON lines log (default plc_bench-<UTC time>.jsonl here)")
    sub = ap.add_subparsers(dest="mode", required=True)
    sub.add_parser("status", help="read only: STATUS, CAPS, AX_STATUS")
    for name in ("session", "t18"):
        p = sub.add_parser(name)
        p.add_argument("--valve-policy", required=True, choices=("hold", "drop"),
                       help="bench choice for this run; NOT the owner's hold-or-drop decision for the head")
        p.add_argument("--wdog-ms", type=int, default=500)
        p.add_argument("--z-limit-lo", type=int, default=-4200)
        p.add_argument("--z-limit-hi", type=int, default=0)
        p.add_argument("--z-max-speed", type=int, default=DEFAULT_Z_SPEED)
        p.add_argument("--z-max-accel", type=int, default=DEFAULT_Z_ACCEL)
        p.add_argument("--r-max-speed", type=int, default=DEFAULT_R_SPEED)
        p.add_argument("--r-max-accel", type=int, default=DEFAULT_R_ACCEL)
        if name == "t18":
            p.add_argument("--axis", type=int, default=0, help="axis 0..15 except 4 and 6, which are refused until bench "
                                                                "rule R8 changes (default 0, the header the scope is on)")
            p.add_argument("--valve", type=int, default=0, help="valve bit 0..7 (default 0, nozzle 1, Y40)")
    return ap


def make_config(args, contract):
    codes = {e["name"]: e["code"] for e in contract.rm["enums"]["valve_policy"]}
    return L.ArmConfig(valve_policy=codes[args.valve_policy.upper()], wdog_ms=args.wdog_ms, z_limit_lo=args.z_limit_lo,
                       z_limit_hi=args.z_limit_hi, z_max_speed=args.z_max_speed, z_max_accel=args.z_max_accel,
                       r_max_speed=args.r_max_speed, r_max_accel=args.r_max_accel)


def default_log_path():
    return "plc_bench-%s.jsonl" % datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def main(argv=None, console=None, link_factory=None):
    """link_factory(args, with_writers) -> PlcLink, for tests; the default is three Modbus TCP connections."""
    con = console or Console()
    args = build_parser().parse_args(argv)
    con.say(*BANNER_FA)
    con.say(*BANNER_EN)
    if not args.confirm_bench_only:
        con.say(REFUSE_FA, "REFUSED: no --confirm-bench-only.")
        return 2
    try:
        host = check_target(args.host)
        window = Window.load()
    except Refused as exc:
        con.say("اجرا رد شد: %s" % exc)
        return 2
    if not 1 <= args.port <= 65535:
        con.say("اجرا رد شد: پورت باید بین 1 و 65535 باشد.")
        return 2
    if args.mode == "t18" and com2_refusal(args.axis) is not None:
        con.say("اجرا رد شد: %s." % com2_refusal(args.axis))
        return 2
    log = EventLog(args.log or default_log_path())
    log.event("start", tool="plc_bench", version=TOOL_VERSION, argv=list(argv) if argv is not None else sys.argv[1:],
              host=host, port=args.port, mode=args.mode, window=window.v, window_labels=window.labels)
    con.say("پنجره‌ی برنامه: " + window.describe(), "گزارش: " + log.path)
    writers = args.mode != "status"

    def factory(a, with_writers):
        if with_writers:
            return L.PlcLink.modbus(host, a.port, a.unit, a.offset, a.connect_timeout, a.request_timeout)
        main_tr = L.ModbusTcpTransport(host, a.port, a.unit, a.offset, a.connect_timeout, a.request_timeout, label="main")
        return L.PlcLink(main_tr, None, None)
    link = (link_factory or factory)(args, writers)
    try:
        rep = link.open()
        log.event("open", report=rep)
        if writers and not (rep.all_connections and rep.contract_ok):
            con.say("هر سه اتصال (اصلی، در توقف، heartbeat) لازم است و قرارداد باید یکی باشد. باز نشد: %s" % rep.errors)
            link.close()
            return 3
        if not writers and not rep.main:
            con.say("اتصال اصلی باز نشد: %s" % rep.errors)
            link.close()
            return 3
        if not rep.contract_ok:
            con.say("قرارداد یکی نیست: %s" % rep.errors.get("contract"))
        if rep.caps is not None:
            con.say("CAP (سقف‌های PLC): %s" % rep.caps)
        cfg = make_config(args, link.C) if writers else L.ArmConfig()
        bench = Bench(link, window, cfg, log, con)
        if args.mode == "status":
            bench.show_status()
            bench.show_axes(list(range(link.C.n_axes)))
            link.close()
            log.event("closed")
            return 0
        try:
            if args.mode == "session":
                bench.session()
            else:
                if not 0 <= args.axis < link.C.n_axes or not 0 <= args.valve < 8:
                    con.say("محور باید 0 تا 15 و شیر 0 تا 7 باشد.")
                else:
                    T18(bench, args.axis, args.valve).run()
        except KeyboardInterrupt:
            bench.cmd_stop(why="Ctrl+C")
        finally:
            bench.shutdown()
        return 0
    finally:
        log.close()


if __name__ == "__main__":
    sys.exit(main())
