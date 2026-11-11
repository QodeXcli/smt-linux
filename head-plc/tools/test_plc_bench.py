#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Offline tests for plc_bench.py, the bench driver that WRITES to the head PLC.

STATUS: NOT RUN ON THE TARGET. Every PLC below is head-plc/host/mock_plc.py, with body="guess_ms": a model of the
best-estimate build written by the same author as the build. These tests show that the driver does what card T18 and
head-plc/INTERFACE.md 7.2 say, against that model. They say nothing about the clone board. Deterministic tests run on
the mock's fake clock in process; one test uses a loopback TCP socket and real time. No packet goes anywhere else.

Run:  cd <worktree> && python3 -I -m unittest discover -s head-plc/tools -p 'test_*.py' -v
"""
import contextlib
import faulthandler
import io
import json
import os
import re
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
HOST = os.path.normpath(os.path.join(HERE, os.pardir, "host"))
LADDER = os.path.normpath(os.path.join(HERE, os.pardir, "ladder"))
for _d in (HERE, HOST, LADDER):
    if _d not in sys.path:
        sys.path.insert(0, _d)

import loopback_only  # noqa: E402,F401 (the import keeps this process on loopback: net_guard, regression review rank 40)
import mock_plc as M      # noqa: E402
import plc_bench as B     # noqa: E402
import plc_link as L      # noqa: E402
import plc_probe as P     # noqa: E402

WATCHDOG_S = int(os.environ.get("PLC_TEST_WATCHDOG_S", "90"))
with open(os.path.join(LADDER, "axis_pins.guess.json"), "r", encoding="utf-8") as _f:
    GUESS = json.load(_f)


class Guarded(unittest.TestCase):
    def setUp(self):
        faulthandler.dump_traceback_later(WATCHDOG_S, exit=True)
        self._tmp = tempfile.TemporaryDirectory()
        self.logpath = os.path.join(self._tmp.name, "bench.jsonl")

    def tearDown(self):
        faulthandler.cancel_dump_traceback_later()
        self._tmp.cleanup()

    def log_lines(self):
        with open(self.logpath, "r", encoding="utf-8") as f:
            return [json.loads(x) for x in f if x.strip()]


class ScriptConsole:
    """Answers prompts from a script. A prompt asking for STOP_EPOCH is answered with the number the prompt shows
    (the operator reading it off the screen), unless the script gives an explicit answer for it."""

    def __init__(self, script=(), epoch_answer=None):
        self.script = list(script)
        self.out = []
        self.prompts = []
        self.epoch_answer = epoch_answer

    def say(self, *lines):
        self.out.extend(lines)

    def ask(self, prompt):
        self.prompts.append(prompt)
        if "STOP_EPOCH" in prompt:
            if self.epoch_answer is not None:
                return self.epoch_answer
            return re.search(r"\((\d+)\)", prompt).group(1)
        if self.script:
            nxt = self.script.pop(0)
            if isinstance(nxt, BaseException):
                raise nxt
            return nxt
        if prompt.startswith("plc>"):
            return "quit"
        return ""

    def text(self):
        return "\n".join(self.out)


class Rig:
    """A guess_ms mock on a fake clock, a PlcLink with three in-process connections, and a Bench on top."""

    def __init__(self, logpath, policy="drop", console=None, plc_kw=None, cfg_kw=None):
        self.clock = M.FakeClock()
        kw = {"caps": M.GUESS_MS_CAPS, "body": "guess_ms"}
        kw.update(plc_kw or {})
        self.plc = M.MockPlc(clock=self.clock, scan_ms=5, **kw)
        self.link = L.PlcLink(self._tr("main"), self._tr("stop"), self._tr("hb"), clock=self.clock,
                              autostart_threads=False, external_heartbeat=True)
        self.rep = self.link.open()
        self.beat = None
        self.start_beats()
        codes = {e["name"]: e["code"] for e in self.link.C.rm["enums"]["valve_policy"]}
        ck = dict(valve_policy=codes[policy.upper()], wdog_ms=500, z_limit_lo=-4200, z_limit_hi=0,
                  z_max_speed=B.DEFAULT_Z_SPEED, z_max_accel=B.DEFAULT_Z_ACCEL,
                  r_max_speed=B.DEFAULT_R_SPEED, r_max_accel=B.DEFAULT_R_ACCEL)
        ck.update(cfg_kw or {})
        self.cfg = L.ArmConfig(**ck)
        self.log = B.EventLog(logpath)
        self.con = console or ScriptConsole()
        self.bench = B.Bench(self.link, B.Window.load(), self.cfg, self.log, self.con,
                             pause_hb=self.stop_beats, resume_hb=self.start_beats, sleep=self.clock.sleep)

    def _tr(self, role):
        return L.ModbusTcpTransport(channel_factory=lambda: M.InProcessChannel(self.plc, role), label=role)

    def start_beats(self):
        self.stop_beats()
        self.beat = self.clock.every(self.link.heartbeat.period_s, self.link.heartbeat.beat)

    def stop_beats(self):
        if self.beat is not None:
            self.beat.cancel()
            self.beat = None

    def close(self):
        self.log.close()
        self.link.close()

    def armed(self):
        self.bench.cmd_clear()
        r = self.bench.cmd_arm()
        assert r is not None and r.accepted, (r, self.con.text())
        return r


# ------------------------------------------------------------------------------------------------
class TestWindow(Guarded):
    def test_window_comes_from_the_pin_tables_with_labels(self):
        w = B.Window.load()
        top = GUESS["top"]
        for k in B.WINDOW_KEYS:
            self.assertEqual(w.v[k], top[k]["value"], k)            # axis_pins.json has these null today
            self.assertEqual(w.labels[k], top[k]["label"], k)
        self.assertEqual(w.accel_ceiling, (1000 * top["speed_hz_max"]["value"]) // top["ramp_time_ms_min"]["value"])

    def test_ramp_time_rounds_up_as_the_build_does(self):
        self.assertEqual(B.Window.ramp_ms(500, 1667), 300)
        self.assertEqual(B.Window.ramp_ms(1000, 5000), 200)
        self.assertEqual(B.Window.ramp_ms(1000, 150), 6667)
        self.assertEqual(B.Window.ramp_ms(100, 20000), 5)
        self.assertEqual(B.Window.ramp_ms(7, 3), 2334)                  # ceil(7000/3)
        with self.assertRaises(ValueError):
            B.Window.ramp_ms(100, 0)

    def test_boundaries(self):
        w = B.Window.load()
        # the ramp edges, judged on t = ceil(1000 x SPEED / ACCEL) exactly as the build does
        for speed, accel, t_want, ok in ((1000, 200, 5000, True), (1000, 199, 5026, False),
                                         (1000, 20000, 50, True), (1000, 20408, 50, True), (1000, 20409, 49, False)):
            t = B.Window.ramp_ms(speed, accel)
            self.assertEqual(t, t_want, (speed, accel))
            self.assertEqual(not w.problems(0, speed, accel), ok, (speed, accel, t))
        self.assertTrue(any("SPEED" in p for p in w.problems(0, 9, 100)))
        self.assertTrue(any("SPEED" in p for p in w.problems(0, 200001, 4000000)))
        self.assertTrue(any("DELTA" in p for p in w.problems(1000000, 1000, 1000)))
        self.assertEqual(w.problems(999999, 1000, 1000), [])
        self.assertEqual(w.problems(-999999, 1000, 1000), [])
        self.assertTrue(any("ACCEL" in p for p in w.problems(0, 200000, 4000001)))
        self.assertTrue(w.problems(0, 0, 100) and w.problems(0, 100, 0))

    def test_accel_range_is_the_exact_window_at_a_speed(self):
        w = B.Window.load()
        # INTERFACE.md 7.2 writes the window conservatively as SPEED x 1000 / 5000 <= ACCEL <= SPEED x 1000 / 50; the
        # build's integer ceiling admits a little more at the top (t still rounds up to 50 ms)
        self.assertEqual(w.accel_range(1000), (200, 20408))
        self.assertEqual(w.accel_range(5900), (1180, 120408))
        for speed in (10, 11, 999, 1000, 1234, 5900, 199999, 200000):
            lo, hi = w.accel_range(speed)
            self.assertEqual(w.problems(0, speed, lo), [], speed)
            self.assertEqual(w.problems(0, speed, hi), [], speed)
            if lo > 1:
                self.assertTrue(w.problems(0, speed, lo - 1), speed)
            self.assertTrue(w.problems(0, speed, hi + 1), speed)

    def test_refuses_a_table_that_is_not_the_ms_path(self):
        with tempfile.TemporaryDirectory() as d:
            g = json.loads(json.dumps(GUESS))
            g["top"]["ramp_reg_unit"]["value"] = "pulses_per_s2"
            gp = os.path.join(d, "g.json")
            with open(gp, "w", encoding="utf-8") as f:
                json.dump(g, f)
            with self.assertRaises(B.Refused):
                B.Window.load(guess_path=gp)


class TestTarget(Guarded):
    def test_every_machine_address_is_refused(self):
        self.assertTrue(P.MACHINE_ADDRESSES)
        for ip in P.MACHINE_ADDRESSES:
            with self.assertRaises(B.Refused, msg=ip):
                B.check_target(ip)

    def test_names_public_and_broadcast_are_refused(self):
        for h in ("plc.local", "8.8.8.8", "255.255.255.255", "0.0.0.0", "::1", "224.0.0.1"):
            with self.assertRaises(B.Refused, msg=h):
                B.check_target(h)

    def test_bench_addresses_pass(self):
        self.assertEqual(B.check_target("192.168.0.150"), "192.168.0.150")
        self.assertEqual(B.check_target("127.0.0.1"), "127.0.0.1")

    def test_the_list_is_imported_not_copied(self):
        with open(os.path.join(HERE, "plc_bench.py"), encoding="utf-8") as f:
            src = f.read()
        for ip in P.MACHINE_ADDRESSES:
            self.assertNotIn(ip, src, "plc_bench.py must use plc_probe's list, not a copy")


class TestMainRefusals(Guarded):
    def _never(self, *a):
        raise AssertionError("no link may be built")

    def test_without_confirm_nothing_is_built(self):
        con = ScriptConsole()
        rc = B.main(["--host", "127.0.0.1", "--port", "5020", "--log", self.logpath, "status"], console=con,
                    link_factory=self._never)
        self.assertEqual(rc, 2)
        self.assertIn("confirm-bench-only", con.text())
        self.assertFalse(os.path.exists(self.logpath))

    def test_machine_address_refused_before_anything(self):
        for ip in ("192.168.2.116", "192.168.1.116", "192.168.0.11"):
            con = ScriptConsole()
            rc = B.main(["--host", ip, "--port", "502", "--confirm-bench-only", "--log", self.logpath, "status"],
                        console=con, link_factory=self._never)
            self.assertEqual(rc, 2, ip)

    def test_port_has_no_default_and_policy_has_no_default(self):
        with contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit):
                B.build_parser().parse_args(["--host", "127.0.0.1", "--confirm-bench-only", "status"])
            with self.assertRaises(SystemExit):
                B.build_parser().parse_args(["--host", "127.0.0.1", "--port", "1", "--confirm-bench-only", "session"])
        a = B.build_parser().parse_args(["--host", "127.0.0.1", "--port", "1", "session", "--valve-policy", "hold"])
        self.assertEqual((a.z_max_speed, a.z_max_accel, a.r_max_speed, a.r_max_accel), (1000, 20000, 5900, 118000))

    def test_status_mode_writes_nothing(self):
        clock = M.FakeClock()
        plc = M.MockPlc(clock=clock, caps=M.GUESS_MS_CAPS, body="guess_ms")

        def factory(args, with_writers):
            self.assertFalse(with_writers)
            tr = L.ModbusTcpTransport(channel_factory=lambda: M.InProcessChannel(plc, "main"), label="main")
            return L.PlcLink(tr, None, None, clock=clock, autostart_threads=False)
        before = len(plc.write_log)
        con = ScriptConsole()
        rc = B.main(["--host", "127.0.0.1", "--port", "5020", "--confirm-bench-only", "--log", self.logpath, "status"],
                    console=con, link_factory=factory)
        self.assertEqual(rc, 0, con.text())
        self.assertEqual(len(plc.write_log), before)
        self.assertIn("STOP_LATCHED", con.text())
        for name in ("Z1", "Z5", "Z7"):                                    # axes 4 and 6 are still read
            self.assertIn(name, con.text())
        self.assertEqual(self.log_lines()[0]["event"], "start")

    def test_t18_on_axis_4_or_6_is_refused_at_argument_validation(self):
        for axis in sorted(B.COM2_BLOCKED_AXES):
            con = ScriptConsole()
            rc = B.main(["--host", "127.0.0.1", "--port", "5020", "--confirm-bench-only", "--log", self.logpath, "t18",
                         "--valve-policy", "drop", "--axis", str(axis)], console=con, link_factory=self._never)
            self.assertEqual(rc, 2, axis)
            for word in ("R8", "T15-14", "COM2", "hamed"):
                self.assertIn(word, con.text(), axis)
            self.assertFalse(os.path.exists(self.logpath), "refused before the log is opened")


class TestBenchCommands(Guarded):
    def setUp(self):
        super().setUp()
        self.r = Rig(self.logpath)
        self.b = self.r.bench

    def tearDown(self):
        self.r.close()
        super().tearDown()

    def test_clear_needs_the_shown_epoch(self):
        r = Rig(self.logpath + "2", console=ScriptConsole(epoch_answer="9999"))
        try:
            n0 = len(r.plc.consumed)
            self.assertIsNone(r.bench.cmd_clear())
            self.assertEqual(len(r.plc.consumed), n0, "a wrong epoch must send nothing")
            self.assertTrue(r.plc.snapshot()["stop_latched"])
        finally:
            r.close()
        res = self.b.cmd_clear()
        self.assertTrue(res.accepted)
        self.assertFalse(self.r.plc.snapshot()["stop_latched"])

    def test_empty_epoch_cancels(self):
        r = Rig(self.logpath + "3", console=ScriptConsole(epoch_answer=""))
        try:
            n0 = len(r.plc.consumed)
            self.assertIsNone(r.bench.cmd_clear())
            self.assertEqual(len(r.plc.consumed), n0)
        finally:
            r.close()

    def test_arm_refused_locally_above_the_caps(self):
        r = Rig(self.logpath + "4", cfg_kw={"z_max_speed": 300000})
        try:
            r.bench.cmd_clear()
            n0 = len(r.plc.consumed)
            self.assertIsNone(r.bench.cmd_arm())
            self.assertEqual(len(r.plc.consumed), n0)
        finally:
            r.close()

    def test_arm_refused_locally_against_the_canonical_zero_caps(self):
        r = Rig(self.logpath + "5", plc_kw={"caps": (0, 0, 0, 0), "body": "ideal"})
        try:
            r.bench.cmd_clear()
            n0 = len(r.plc.consumed)
            self.assertIsNone(r.bench.cmd_arm())
            self.assertEqual(len(r.plc.consumed), n0)
            self.assertIn("سقف", r.con.text())
        finally:
            r.close()

    def test_move_outside_the_window_is_refused_locally(self):
        self.r.armed()
        self.b.cmd_zero(0, -2100)
        n0 = len(self.r.plc.consumed)
        with self.assertRaises(B.Refused):
            self.b.cmd_move(0, -100, 100, 20000)                         # ramp 5 ms
        with self.assertRaises(B.Refused):
            self.b.cmd_move(0, -100, 1000, 150)                          # ramp 6667 ms
        self.assertEqual(len(self.r.plc.consumed), n0, "nothing may be sent")

    def test_outside_window_flag_sends_it_and_the_build_faults(self):
        self.r.armed()
        self.b.cmd_zero(0, -2100)
        res, rep = self.b.cmd_move(0, -100, 100, 20000, outside=True, wait=False)
        self.assertTrue(res.accepted)                                    # module A accepts it
        self.assertIsNone(rep)
        self.r.clock.sleep(0.05)
        snap = self.r.plc.snapshot()
        self.assertEqual(snap["fault_code"], 1)                          # PULSE_ENGINE
        self.assertTrue(snap["stop_latched"])
        self.assertFalse(snap["armed"])
        self.assertEqual(self.r.plc.guess_reason[0], M.GUESS_REASON["RANGE"])
        self.assertEqual(self.r.plc.axes[0].emitted, 0, "no pulse")

    def test_move_inside_the_window_completes(self):
        self.r.armed()
        self.b.cmd_zero(0, -2100)
        res, rep = self.b.cmd_move(0, -2000, 500, 1667)
        self.assertTrue(res.accepted and rep.done, (res, rep))
        self.assertEqual(self.r.plc.axes[0].count, -4100)
        self.assertEqual(self.r.plc.guess_ramp_ms[0], 300)

    def test_moveto_needs_a_valid_count(self):
        self.r.armed()
        with self.assertRaises(B.Refused):
            self.b.cmd_move(0, -100, 500, 1667, absolute=True)
        self.b.cmd_zero(0, -2100)
        res, rep = self.b.cmd_move(0, -2600, 500, 1667, absolute=True)
        self.assertTrue(rep.done)
        self.assertEqual(self.r.plc.axes[0].count, -2600)

    def test_log_records_each_send_before_its_result(self):
        self.r.armed()
        self.b.cmd_zero(0, -2100)
        ev = self.log_lines()
        sends = [i for i, e in enumerate(ev) if e["event"] == "send"]
        results = [i for i, e in enumerate(ev) if e["event"] == "result"]
        self.assertTrue(sends and results)
        for s_i, r_i in zip(sends, results):
            self.assertLess(s_i, r_i)

    def test_session_commands_and_ctrl_c_sends_the_stop(self):
        con = ScriptConsole(["status", "window 1000 20000", "window 1000 20410", "move 0 -100 100 20000",
                             KeyboardInterrupt(), "bogus", "move 0 x", "quit"])
        self.b.con = con
        c0 = self.r.plc.snapshot()["stop_req_count"]
        self.b.session()
        txt = con.text()
        self.assertIn("داخل پنجره", txt)
        self.assertIn("بیرون", txt)
        self.assertIn("فرستاده نشد", txt)                                # the refused move
        self.assertIn("ناشناخته", txt)
        self.assertGreater(self.r.plc.snapshot()["stop_req_count"], c0, "Ctrl+C must send the stop through the door")

    def test_shutdown_switches_valves_off_stops_and_closes(self):
        self.r.armed()
        self.b.cmd_valve(0x01, 0x01)
        self.assertEqual(self.r.plc.snapshot()["valve_cmd"], 0x01)
        c0 = self.r.plc.snapshot()["stop_req_count"]
        self.b.shutdown()
        snap = self.r.plc.snapshot()
        self.assertEqual(snap["valve_cmd"], 0)
        self.assertGreater(snap["stop_req_count"], c0)
        self.assertTrue(self.r.link.health().has("LINK_CLOSED"))


class TestT18(Guarded):
    def _run(self, policy, axis=0):
        con = ScriptConsole()
        r = Rig(self.logpath, policy=policy, console=con)
        try:
            rows = B.T18(r.bench, axis=axis, valve=0).run()
            return r, con, rows
        finally:
            r.close()

    def test_every_row_matches_the_model_drop(self):
        r, con, rows = self._run("drop")
        ids = [x[0] for x in rows]
        self.assertEqual(ids[0], "T18-13")
        for rid in ["T18-%02d" % n for n in range(13, 27)]:
            self.assertIn(rid, ids, con.text())
        bad = [x for x in rows if x[1] is not True]
        self.assertEqual(bad, [], con.text())

    def test_every_row_matches_the_model_hold(self):
        r, con, rows = self._run("hold")
        self.assertEqual([x for x in rows if x[1] is not True], [], con.text())

    def test_an_r_axis_runs_too(self):
        r, con, rows = self._run("drop", axis=8)
        self.assertEqual([x for x in rows if x[1] is not True], [], con.text())

    def test_the_outside_steps_send_no_pulse_and_leave_reason_one(self):
        con = ScriptConsole()
        r = Rig(self.logpath, console=con)
        try:
            t = B.T18(r.bench)
            t.s_boot(); t.s_clear(); t.s_arm(); t.s_zero()
            short, long_ = t._outside_params()
            self.assertEqual(B.Window.ramp_ms(*short), 5)
            self.assertEqual(B.Window.ramp_ms(*long_), 6667)
            e0 = r.plc.axes[0].emitted
            self.assertTrue(t.s_outside("T18-19", short))
            self.assertEqual(r.plc.axes[0].emitted, e0)
            self.assertEqual(r.plc.guess_reason[0], 1)
            self.assertTrue(r.plc.snapshot()["armed"], "cleared and armed again after the step")
        finally:
            r.close()

    def test_a_move_refused_with_reason_four_says_why(self):
        """Lead, after the review round: when the old train still runs after an abort (guess_decel_on_abort), the next move
        of that axis is refused with reason 4. The row must say FAULT_CODE 1 and point the operator at D1100+a and reason 4,
        so a refusal of the build is not read as a count that came out wrong."""
        con = ScriptConsole()
        r = Rig(self.logpath, console=con, plc_kw={"guess_decel_on_abort": True})
        try:
            t = B.T18(r.bench)
            t.s_boot(); t.s_clear(); t.s_arm(); t.s_zero()
            # A long, slow move with a long ramp, stopped mid-way: the train decelerates for its ramp after the abort.
            mv, _ = r.bench.cmd_move(0, 2000, 500, 100, wait=False)          # up, inside the Z limits; ramp 5000 ms
            self.assertTrue(mv is not None and mv.accepted, con.text())
            r.bench.sleep(1.0)
            r.bench.cmd_stop(why="test")
            self.assertTrue(t._clear_and_arm("x"), con.text())
            zr = r.bench.cmd_zero(0, t.home)
            self.assertTrue(zr is not None and zr.accepted, con.text())
            ok = t._move("T18-22", 500, 500, 1667, t.home + 500)
            self.assertFalse(ok)
            self.assertEqual(r.plc.guess_reason[0], 4, con.text())
            rid, matches, note = t.rows[-1]
            self.assertEqual((rid, matches), ("T18-22", False))
            self.assertIn("FAULT_CODE 1", note)
            self.assertIn("read D1100 in GX Works2", note)
            self.assertIn("4 the channel was still busy from an earlier train", note)
        finally:
            r.close()

    def test_a_plc_without_the_window_is_reported_as_a_mismatch(self):
        """Against a body that does not refuse (the idealised mock), T18-19 must come out as a mismatch, not a pass."""
        con = ScriptConsole()
        r = Rig(self.logpath, console=con, plc_kw={"body": "ideal"})
        try:
            rows = dict((rid, ok) for rid, ok, _ in B.T18(r.bench).run())
            self.assertIs(rows.get("T18-17"), True)
            self.assertIs(rows.get("T18-19"), False, con.text())
            self.assertNotIn("T18-21", rows, "the card stops after a step it cannot recover from")
        finally:
            r.close()

    def test_operator_can_stop_between_steps(self):
        con = ScriptConsole(["", "", "q"])
        r = Rig(self.logpath, console=con)
        try:
            rows = B.T18(r.bench).run()
            self.assertEqual([x[0] for x in rows], ["T18-13", "T18-14"])
            self.assertFalse(r.plc.snapshot()["armed"])
        finally:
            r.close()

    def test_refuses_a_plc_with_zero_caps(self):
        con = ScriptConsole()
        r = Rig(self.logpath, console=con, plc_kw={"caps": (0, 0, 0, 0), "body": "ideal"})
        try:
            n0 = len(r.plc.consumed)
            rows = B.T18(r.bench).run()
            self.assertEqual(rows, [])
            self.assertEqual(len(r.plc.consumed), n0)
            self.assertIn("بهترین تخمین نیست", con.text())
        finally:
            r.close()


class TestCom2Axes(Guarded):
    """Axes 4 and 6 (Z5, Z7; channels Y4, Y6) are never moved: the best-estimate build would write COM2 words that bench
    rule R8 keeps read-only (decided 2026-11-02, until hamed resolves T15-14 and changes R8). Reading them stays allowed."""

    R8_SPAN = {"D%d" % n for n in range(8410, 8420)} | {"D8438"}
    MAILBOX = set(range(160, 168)) | set(range(210, 306))                   # MB_OPCODE..MB_SEQ and AX_CMD[0..15]

    def test_the_table_matches_what_the_build_writes(self):
        """Every word of the R8 span a MOV or DMOV of head_v0.guess.il.txt writes (a DMOV also writes the next word) belongs to an
        axis of COM2_BLOCKED_AXES, and the words listed there are exactly the destinations of those moves."""
        rung_axis = re.compile(r"^; B\d+ \[S\d\] axis (\d+) \(")
        move = re.compile(r"^(D?)MOVP?\s+\S+\s+(D\d+)\s*$")
        named, covered, axis = {}, {}, None
        with open(os.path.join(LADDER, "head_v0.guess.il.txt"), encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if line.startswith(";"):
                    m = rung_axis.match(line)
                    axis = int(m.group(1)) if m else (None if line.startswith("; B") or line.startswith("; R") else axis)
                    continue
                m = move.match(line)
                if not m:
                    continue
                dest = int(m.group(2)[1:])
                words = ["D%d" % dest] + (["D%d" % (dest + 1)] if m.group(1) else [])
                hit = [w for w in words if w in self.R8_SPAN]
                if hit:
                    self.assertIsNotNone(axis, "a word of the R8 span written outside an axis rung: %s" % line)
                    covered.setdefault(axis, set()).update(hit)
                    if m.group(2) in self.R8_SPAN:
                        named.setdefault(axis, set()).add(m.group(2))
        self.assertEqual(set(covered), set(B.COM2_BLOCKED_AXES))
        for a, (chan, words) in B.COM2_BLOCKED_AXES.items():
            self.assertEqual(set(words), named.get(a), a)
        self.assertEqual(covered[4], {"D8412", "D8413", "D8414", "D8418", "D8419"})   # the DMOV to D8413 covers D8414
        with open(os.path.join(LADDER, "axis_pins.json"), encoding="utf-8") as f:
            pins = {x["index"]: x for x in json.load(f)["axes"]}
        for a, (chan, _words) in B.COM2_BLOCKED_AXES.items():
            self.assertEqual(pins[a]["pul"], chan, a)

    def test_session_moves_on_axes_4_and_6_are_refused_and_reach_no_mailbox_word(self):
        con = ScriptConsole(["move 4 100 1000 5000", "moveto 4 -200 1000 5000", "move 6 100 1000 5000",
                             "moveto 6 -200 1000 5000 --outside-window", "axes 4 6", "quit"])
        r = Rig(self.logpath, console=con)
        try:
            r.armed()
            n0, w0 = len(r.plc.consumed), len(r.plc.write_log)
            r.bench.session()
            self.assertEqual(len(r.plc.consumed), n0, "no command may reach the mailbox")
            touched = [w for w in list(r.plc.write_log)[w0:] if w[1] in self.MAILBOX]
            self.assertEqual(touched, [], "no mailbox or AX_CMD word may be written")
            txt = con.text()
            for word in ("R8", "T15-14", "D8412", "D8438", "COM2", "hamed"):
                self.assertIn(word, txt)
            self.assertIn("Z5", txt)
            self.assertIn("Z7", txt)                                         # reading their status still works
            refused = [e for e in self.log_lines() if e["event"] == "refused"]
            self.assertEqual(len(refused), 4)
        finally:
            r.close()

    def test_the_axis_check_comes_before_any_read(self):
        r = Rig(self.logpath)
        try:
            r.armed()
            n_req = len(r.plc.requests_log)
            for a in sorted(B.COM2_BLOCKED_AXES):
                for absolute in (False, True):
                    with self.assertRaises(B.Refused) as cm:
                        r.bench.cmd_move(a, -200, 1000, 5000, absolute=absolute)
                    self.assertIn("R8", str(cm.exception))                   # not "MOVE_ABS needs a valid count"
            self.assertEqual(len(r.plc.requests_log), n_req, "nothing read or written")
        finally:
            r.close()

    def test_axis_5_is_still_moved(self):
        r = Rig(self.logpath)
        try:
            r.armed()
            r.bench.cmd_zero(5, -2100)
            res, rep = r.bench.cmd_move(5, -200, 1000, 5000)
            self.assertTrue(res.accepted and rep.done, (res, rep))
            self.assertEqual(r.plc.axes[5].count, -2300)
        finally:
            r.close()

    def test_the_t18_card_refuses_axis_6_before_any_write(self):
        con = ScriptConsole()
        r = Rig(self.logpath, console=con)
        try:
            n0, w0 = len(r.plc.consumed), len(r.plc.write_log)
            self.assertEqual(B.T18(r.bench, axis=6).run(), [])
            self.assertEqual(len(r.plc.consumed), n0)
            self.assertEqual([w for w in list(r.plc.write_log)[w0:] if w[1] in self.MAILBOX], [])
            self.assertIn("R8", con.text())
            self.assertEqual(con.prompts, [], "no step was offered")
        finally:
            r.close()


class TestMockGuessBody(Guarded):
    def test_mock_window_matches_the_guess_file(self):
        top, caps = GUESS["top"], GUESS["caps"]
        for k, v in M.GUESS_MS_WINDOW.items():
            self.assertEqual(v, top[k]["value"], k)
        self.assertEqual(M.GUESS_MS_CAPS, tuple(caps[k]["value"] for k in
                                                ("CAP_Z_MAX_SPEED", "CAP_Z_MAX_ACCEL", "CAP_R_MAX_SPEED", "CAP_R_MAX_ACCEL")))

    def test_body_argument_is_checked(self):
        with self.assertRaises(ValueError):
            M.MockPlc(body="other")


class TestLoopbackEndToEnd(Guarded):
    """Real sockets on 127.0.0.1 and real time: the default factory (three Modbus TCP connections) end to end."""

    def test_session_over_tcp(self):
        plc = M.MockPlc(clock=M.RealClock(), caps=M.GUESS_MS_CAPS, body="guess_ms")
        try:
            port = plc.serve(host="127.0.0.1")
            con = ScriptConsole(["status", "clear", "arm", "zero 0 -2100", "move 0 -200 1000 5000", "axes 0", "quit"])
            rc = B.main(["--host", "127.0.0.1", "--port", str(port), "--confirm-bench-only", "--log", self.logpath,
                         "session", "--valve-policy", "drop"], console=con)
            self.assertEqual(rc, 0, con.text())
            self.assertIn("پایان حرکت: بله", con.text())
            self.assertEqual(plc.axes[0].count, -2300)
            self.assertTrue(plc.snapshot()["stop_latched"], "quit leaves the PLC stopped")
            events = [e["event"] for e in self.log_lines()]
            self.assertEqual(events[0], "start")
            self.assertIn("stop", events)
            self.assertEqual(events[-1], "closed")
        finally:
            plc.close()


if __name__ == "__main__":
    unittest.main()
