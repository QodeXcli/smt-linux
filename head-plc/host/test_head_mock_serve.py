#!/usr/bin/env python3
"""test_head_mock_serve.py: tests of mock_plc_serve.py, the loopback server with injected faults (head-backend step S2).

STATUS: these tests prove that each injection does what docs/SAFETY-RESIDUALS.md (2026-11-03, step S2) says it does,
against the mock. They say nothing about the head board. Offline and deterministic where they can be: the in-process
tests run on a fake clock. The process tests use loopback only, and every check on real time is a lower bound.

Run: cd <worktree> && python3 -I -m unittest discover -s head-plc/host -p 'test_head_*.py' -v
scripts/test_head_plc_python.ps1 runs that command and fails on a skipped test and on zero tests.
"""
import json
import os
import re
import socket
import struct
import subprocess
import sys
import threading
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import loopback_only  # noqa: E402,F401 (the import keeps this process on loopback: net_guard, regression review rank 40)
import mock_plc as M            # noqa: E402
import mock_plc_serve as S      # noqa: E402

SERVE = os.path.join(HERE, "mock_plc_serve.py")
with open(os.path.join(HERE, os.pardir, "regmap.json"), "r", encoding="utf-8") as _f:
    RM = json.load(_f)          # the contract as written, read here independently of both modules
REG = {e["name"]: e["addr"] for e in RM["registers"]}
OP = {o["name"]: o["code"] for o in RM["opcodes"]}
CAUSE = {e["name"]: e["code"] for e in RM["enums"]["stop_cause"]}
LAYOUT_ID_IN_MAP = [e["default"] for e in RM["registers"] if e["name"] == "LAYOUT_ID"][0]     # 405
GOOD_CFG = dict(policy=0, wdog=500, zlo=-4200, zhi=0, zs=20000, za=200000, rs=40000, ra=400000)
NEW_CFG = list(range(1001, 1001 + S.CFG_WORDS))          # 14 words that differ from the defaults everywhere
IF_MAGIC = 0x4850


def split32(v):
    v &= 0xFFFFFFFF
    return [v & 0xFFFF, v >> 16]


class Host:
    """The host, in process: writes the mailbox and the configuration words straight into the mock between scans, as
    the mock's own tests do. It keeps the heartbeat alive on the fake clock until stop_hb()."""

    def __init__(self, plc):
        self.plc, self.C = plc, plc.C
        self.hb = 0
        self.task = None

    def start_hb(self, period=0.1):
        self.task = self.plc.clock.every(period, self.beat)

    def stop_hb(self):
        if self.task is not None:
            self.task.cancel()
            self.task = None

    def beat(self):
        self.hb = (self.hb + 1) & 0xFFFF
        self.plc.put("HOST_HB", self.hb)

    def write_config(self, **kw):
        c = dict(GOOD_CFG, **kw)
        words = ([c["policy"], c["wdog"]] + split32(c["zlo"]) + split32(c["zhi"]) + split32(c["zs"])
                 + split32(c["za"]) + split32(c["rs"]) + split32(c["ra"]))
        self.plc.put(REG["CFG_VALVE_POLICY"], words + [M.check_word(words, self.C.seed)])

    def cmd(self, name, args=(0, 0, 0, 0), axes=None):
        """One mailbox command, one scan. axes maps an axis to (target, speed, accel)."""
        code = OP[name]
        axes = axes or {}
        mask = sum(1 << a for a in axes)
        seq = (self.plc.get("ACK_SEQ") + 1) & 0xFFFF
        aw = {a: split32(t) + split32(s) + split32(c) for a, (t, s, c) in axes.items()}
        for a in sorted(aw):
            self.plc.put(self.C.ax_cmd(a), aw[a])
        words = [seq, code, mask] + list(args)
        for a in sorted(aw):
            words += aw[a]
        self.plc.put(REG["MB_OPCODE"], [code, mask] + list(args) + [M.check_word(words, self.C.seed)])
        self.plc.put(REG["MB_SEQ"], seq)
        self.plc.step(1)
        return {"ok": self.plc.get("ACK_STATUS") == 1 and self.plc.get("LAST_ERROR") == 0,
                "error": self.plc.get("LAST_ERROR")}


def to_idle(plc, host):
    """Clears the latch the boot leaves, so that a command can be sent."""
    plc.step(2)
    r = host.cmd("CLEAR_FAULT", args=(plc.get("STOP_EPOCH"), 0, 0, 0))
    assert r["ok"], r


def armed_moving(plc, host):
    """Armed, and axis 0 cruising at 1000 pulses per second on a long relative move."""
    to_idle(plc, host)
    host.write_config()
    assert host.cmd("ARM")["ok"]
    assert host.cmd("MOVE_REL", axes={0: (5000, 1000, 20000)})["ok"]
    plc.step(40)                                          # 200 ms: past the 50 ms ramp
    assert plc.axes[0].busy


class Wire:
    """One in-process connection to the mock, spoken as MBAP bytes. A frame goes in, the scans run until the answer
    is there or the time given runs out, and the bytes that came back are returned. None means no answer."""

    def __init__(self, plc, name="wire"):
        self.plc = plc
        self.conn = plc.accept(name=name, kind="mbap")
        self.tid = 0

    @property
    def alive(self):
        return self.conn.alive

    def _send(self, pdu, wait_us=50000):
        self.tid = (self.tid + 1) & 0xFFFF
        del self.conn.out[:]
        self.plc.feed(self.conn, struct.pack(">HHHB", self.tid, 0, len(pdu) + 1, 1) + pdu)
        deadline = self.plc.clock.now_us() + wait_us
        while self.plc.clock.now_us() < deadline and self.conn.alive and not self.conn.out:
            self.plc.step(1)
        if not self.conn.out:
            return None
        data = bytes(self.conn.out)
        del self.conn.out[:]
        return data

    def read(self, addr, qty=1, wait_us=50000):
        resp = self._send(struct.pack(">BHH", 3, addr, qty), wait_us)
        if resp is None:
            return None
        assert resp[7] == 3, "exception response %r" % resp[7:]
        nbytes = resp[8]
        return list(struct.unpack(">%dH" % (nbytes // 2), resp[9:9 + nbytes]))

    def write(self, addr, values):
        vals = list(values)
        pdu = struct.pack(">BHHB", 16, addr, len(vals), 2 * len(vals)) + struct.pack(">%dH" % len(vals), *vals)
        return self._send(pdu)


class Client:
    """A real TCP client on loopback, for the process tests."""

    def __init__(self, port):
        self.sock = socket.create_connection((S.LOOPBACK, port), timeout=10.0)
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.tid = 0

    def _recv_exact(self, n):
        buf = b""
        while len(buf) < n:
            chunk = self.sock.recv(n - len(buf))
            if not chunk:
                raise ConnectionError("closed by the server")
            buf += chunk
        return buf

    def read(self, addr, qty=1):
        self.tid += 1
        self.sock.sendall(struct.pack(">HHHBBHH", self.tid, 0, 6, 1, 3, addr, qty))
        _, _, ln, _ = struct.unpack(">HHHB", self._recv_exact(7))
        body = self._recv_exact(ln - 1)
        assert body[0] == 3, body
        return list(struct.unpack(">%dH" % (body[1] // 2), body[2:2 + body[1]]))

    def read_expect_closed(self, addr):
        """Sends a read and returns what the server sent back: b"" when it closed without answering."""
        self.tid += 1
        self.sock.sendall(struct.pack(">HHHBBHH", self.tid, 0, 6, 1, 3, addr, 1))
        try:
            return self.sock.recv(7)
        except OSError:
            return b""

    def close(self):
        self.sock.close()


class Server:
    """mock_plc_serve.py as a child process. Its stdin is the only way to stop it short of a kill, which is the rule
    under test: end of file ends it."""

    def __init__(self, *inject):
        argv = [sys.executable, "-I", SERVE]
        for spec in inject:
            argv += ["--inject", spec]
        self.proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self._timer = threading.Timer(60.0, self.proc.kill)
        self._timer.daemon = True
        self._timer.start()
        self.ready_line = self.proc.stdout.readline().decode("ascii", "replace").rstrip("\r\n")
        m = re.match(r"MOCK READY port=([1-9][0-9]*)\Z", self.ready_line)
        if m is None:
            self.abandon()
            raise RuntimeError("no READY line; stderr: %r" % self.proc.stderr.read())
        self.port = int(m.group(1))

    def stop(self):
        """Closes stdin (end of file) and returns the exit status."""
        try:
            self.proc.stdin.close()
        except OSError:
            pass
        code = self.proc.wait(timeout=30)
        self._timer.cancel()
        for pipe in (self.proc.stdout, self.proc.stderr):
            pipe.close()
        return code

    def abandon(self):
        self._timer.cancel()
        if self.proc.poll() is None:
            self.proc.kill()
            self.proc.wait(timeout=30)


# ------------------------------------------------------------------------------------------------ the parser
class TestParsing(unittest.TestCase):
    def test_every_name_parses(self):
        self.assertEqual(S.parse_injections(["drop_after=0"]), {"drop_after": 0})
        self.assertEqual(S.parse_injections(["delay_ms=250"]), {"delay_ms": 250})
        self.assertEqual(S.parse_injections(["no_stop_latch"]), {"no_stop_latch": True})
        self.assertEqual(S.parse_injections(["cleared_at_boot"]), {"cleared_at_boot": True})
        self.assertEqual(S.parse_injections(["wrong_layout"]), {"wrong_layout": True})
        self.assertEqual(S.parse_injections(["run_on_ms=2000"]), {"run_on_ms": 2000})
        self.assertEqual(S.parse_injections(["max_connections=3"]), {"max_connections": 3})
        self.assertEqual(S.parse_injections(["cfg_fault=drop_before_apply"]), {"cfg_fault": ("drop_before_apply", None)})
        self.assertEqual(S.parse_injections(["cfg_fault=drop_after_apply"]), {"cfg_fault": ("drop_after_apply", None)})
        self.assertEqual(S.parse_injections(["cfg_fault=tear:1"]), {"cfg_fault": ("tear", 1)})
        self.assertEqual(S.parse_injections(["cfg_fault=tear:13"]), {"cfg_fault": ("tear", 13)})

    def test_none_given_is_no_injection(self):
        self.assertEqual(S.parse_injections([]), {})

    def test_refused_specs_raise(self):
        bad = ["bogus", "drop_after", "drop_after=", "drop_after=-1", "drop_after=1.5", "drop_after=x",
               "drop_after=1\n", "delay_ms=-5", "run_on_ms=0", "max_connections=0", "no_stop_latch=1", "cleared_at_boot=1",
               "wrong_layout=yes", "cfg_fault", "cfg_fault=", "cfg_fault=tear", "cfg_fault=tear:0",
               "cfg_fault=tear:14", "cfg_fault=tear:x", "cfg_fault=bogus", "cfg_fault=drop_before_apply:1"]
        for spec in bad:
            with self.subTest(spec=spec):
                with self.assertRaises(ValueError):
                    S.parse_injections([spec])

    def test_a_repeated_name_is_refused(self):
        with self.assertRaises(ValueError):
            S.parse_injections(["no_stop_latch", "no_stop_latch"])

    def test_the_configuration_block_is_the_regmap_block(self):
        self.assertEqual(REG["CFG_VALVE_POLICY"], 144)
        self.assertEqual(REG["CFG_CHECK"] - REG["CFG_VALVE_POLICY"], S.CFG_WORDS)
        self.assertEqual(S.CFG_WORDS, 14)

    def test_the_server_binds_loopback_only(self):
        self.assertEqual(S.LOOPBACK, "127.0.0.1")
        plc = S.make_mock(M.RealClock(), {})
        with self.assertRaises(ValueError):
            plc.serve(kind="mbap", host="0.0.0.0", port=0)


# ------------------------------------------------------------------------------------------- no injection
class TestDefaultIsThePlainMock(unittest.TestCase):
    def test_no_injection_leaves_the_mock_as_it_was(self):
        plc = S.make_mock(M.FakeClock(), {})
        self.assertEqual(plc.body, "ideal")
        self.assertFalse(plc.guess_decel_on_abort)
        self.assertEqual(plc.max_connections, 4)
        self.assertIsNone(plc.drop_after)
        plc.step(2)                                  # the registers are initialised on the first scan
        self.assertEqual(plc.get("LAYOUT_ID"), LAYOUT_ID_IN_MAP)
        self.assertEqual(M.ILLUSTRATIVE_CAPS, plc.caps)


# ------------------------------------------------------------------------------------------- wrong_layout
class TestWrongLayout(unittest.TestCase):
    def test_layout_id_reads_406_and_the_file_is_unchanged(self):
        plc = S.make_mock(M.FakeClock(), {"wrong_layout": True})
        self.assertEqual(Wire(plc).read(REG["IF_MAGIC"], 3), [IF_MAGIC, 1, 406])
        self.assertEqual(LAYOUT_ID_IN_MAP, 405)
        # a fresh read of the file: the change was made to a copy in memory
        self.assertEqual([e["default"] for e in M.load_regmap()["registers"] if e["name"] == "LAYOUT_ID"], [405])

    def test_without_the_injection_it_reads_the_contract_layout(self):
        plc = S.make_mock(M.FakeClock(), {})
        self.assertEqual(Wire(plc).read(REG["IF_MAGIC"], 3), [IF_MAGIC, 1, LAYOUT_ID_IN_MAP])


# -------------------------------------------------------------------------------------- no_stop_latch
class TestNoStopLatch(unittest.TestCase):
    def _stop_req(self, injections):
        plc = S.make_mock(M.FakeClock(), injections)
        host = Host(plc)
        host.start_hb()
        to_idle(plc, host)
        self.assertFalse(plc.snapshot()["stop_latched"])
        epoch, count = plc.get("STOP_EPOCH"), plc.get("STOP_REQ_COUNT")
        plc.put(REG["STOP_REQ"], 1)
        plc.step(3)
        return plc, epoch, count

    def test_stop_req_is_consumed_and_counted_but_latches_nothing(self):
        plc, epoch, count = self._stop_req({"no_stop_latch": True})
        self.assertEqual(plc.get("STOP_REQ"), 0)                       # consumed
        self.assertEqual(plc.get("STOP_REQ_COUNT"), count + 1)         # counted
        self.assertEqual(plc.get("STOP_EPOCH"), epoch)                 # no step
        self.assertFalse(plc.snapshot()["stop_latched"])
        self.assertEqual(plc.get("STOP_CAUSE"), 0)

    def test_control_the_same_stop_req_latches(self):
        plc, epoch, count = self._stop_req({})
        self.assertEqual(plc.get("STOP_REQ"), 0)
        self.assertEqual(plc.get("STOP_REQ_COUNT"), count + 1)
        self.assertEqual(plc.get("STOP_EPOCH"), epoch + 1)
        self.assertTrue(plc.snapshot()["stop_latched"])
        self.assertEqual(plc.get("STOP_CAUSE"), CAUSE["STOP_REQ"])

    def test_the_watchdog_still_latches(self):
        plc = S.make_mock(M.FakeClock(), {"no_stop_latch": True})
        host = Host(plc)
        host.start_hb()
        to_idle(plc, host)
        host.stop_hb()
        plc.clock.advance(1.5)                                         # past the 500 ms watchdog
        self.assertTrue(plc.snapshot()["stop_latched"])
        self.assertEqual(plc.get("STOP_CAUSE"), CAUSE["WATCHDOG"])


# ----------------------------------------------------------------------------------------- cleared_at_boot
class TestClearedAtBoot(unittest.TestCase):
    def _served_stop_req(self, injections):
        plc = S.make_mock(M.FakeClock(), injections)
        host = Host(plc)
        host.start_hb()
        plc.step(2)
        count = plc.get("STOP_REQ_COUNT")
        plc.put(REG["STOP_REQ"], 1)
        plc.step(3)
        return plc, count

    def test_a_plain_mock_boots_latched(self):
        plc = S.make_mock(M.FakeClock(), {})
        plc.step(2)
        self.assertTrue(plc.snapshot()["stop_latched"])
        self.assertEqual(plc.get("STOP_CAUSE"), CAUSE["BOOT"])

    def test_cleared_at_boot_starts_with_no_latch_and_no_cause(self):
        plc = S.make_mock(M.FakeClock(), {"cleared_at_boot": True})
        plc.step(2)
        self.assertFalse(plc.snapshot()["stop_latched"])
        self.assertEqual(plc.get("STOP_CAUSE"), 0)

    def test_a_stop_req_latches_from_cleared_boot(self):
        plc, count = self._served_stop_req({"cleared_at_boot": True})
        self.assertEqual(plc.get("STOP_REQ"), 0)
        self.assertEqual(plc.get("STOP_REQ_COUNT"), count + 1)
        self.assertTrue(plc.snapshot()["stop_latched"])
        self.assertEqual(plc.get("STOP_CAUSE"), CAUSE["STOP_REQ"])

    def test_no_stop_latch_after_cleared_boot_latches_nothing(self):
        plc, count = self._served_stop_req({"cleared_at_boot": True, "no_stop_latch": True})
        self.assertEqual(plc.get("STOP_REQ"), 0)                       # consumed
        self.assertEqual(plc.get("STOP_REQ_COUNT"), count + 1)         # counted
        self.assertFalse(plc.snapshot()["stop_latched"])               # and not latched by this stop
        self.assertEqual(plc.get("STOP_CAUSE"), 0)


# ------------------------------------------------------------------------------------------- run_on_ms
class TestRunOnMs(unittest.TestCase):
    WINDOW_MS = 2000

    def test_the_busy_window_is_exactly_n_ms(self):
        plc = S.make_mock(M.FakeClock(), {"run_on_ms": self.WINDOW_MS})
        host = Host(plc)
        host.start_hb()
        armed_moving(plc, host)
        self.assertTrue(host.cmd("STOP_ALL")["ok"])
        ax = plc.axes[0]
        self.assertFalse(ax.busy)
        self.assertTrue(ax.aborted)
        t0 = ax.hw_start_us
        self.assertEqual(ax.hw_until_us - t0, self.WINDOW_MS * 1000)
        self.assertTrue(ax.hw_running(t0 + (self.WINDOW_MS - 1) * 1000))
        self.assertFalse(ax.hw_running(t0 + self.WINDOW_MS * 1000))

    def test_the_train_stops_at_the_end_of_the_window(self):
        plc = S.make_mock(M.FakeClock(), {"run_on_ms": self.WINDOW_MS})
        host = Host(plc)
        host.start_hb()
        armed_moving(plc, host)
        host.cmd("STOP_ALL")
        ax = plc.axes[0]
        emitted = ax.emitted
        plc.clock.advance(self.WINDOW_MS / 1000.0 + 0.2)
        # speed 1000 pulses per second, decelerating to zero over 2 s: 1000 pulses in all
        self.assertAlmostEqual(ax.emitted - emitted, 1000, delta=5)
        self.assertFalse(ax.hw_running(plc.clock.now_us()))

    def test_a_move_inside_the_window_is_refused_as_busy(self):
        plc = S.make_mock(M.FakeClock(), {"run_on_ms": self.WINDOW_MS})
        host = Host(plc)
        host.start_hb()
        armed_moving(plc, host)
        host.cmd("STOP_ALL")
        self.assertTrue(host.cmd("CLEAR_FAULT", args=(plc.get("STOP_EPOCH"), 0, 0, 0))["ok"])
        self.assertTrue(host.cmd("ARM")["ok"])
        self.assertTrue(plc.axes[0].hw_running(plc.clock.now_us()))
        host.cmd("MOVE_REL", axes={0: (5000, 1000, 20000)})
        self.assertEqual(plc.guess_reason[0], M.GUESS_REASON["BUSY"])
        self.assertFalse(plc.axes[0].busy)

    def test_a_move_after_the_window_is_accepted(self):
        plc = S.make_mock(M.FakeClock(), {"run_on_ms": self.WINDOW_MS})
        host = Host(plc)
        host.start_hb()
        armed_moving(plc, host)
        host.cmd("STOP_ALL")
        plc.clock.advance(self.WINDOW_MS / 1000.0 + 0.1)
        self.assertTrue(host.cmd("CLEAR_FAULT", args=(plc.get("STOP_EPOCH"), 0, 0, 0))["ok"])
        self.assertTrue(host.cmd("ARM")["ok"])
        self.assertTrue(host.cmd("MOVE_REL", axes={0: (5000, 1000, 20000)})["ok"])
        self.assertEqual(plc.guess_reason[0], M.GUESS_REASON["NONE"])
        self.assertTrue(plc.axes[0].busy)

    def test_control_without_the_injection_nothing_runs_on(self):
        plc = S.make_mock(M.FakeClock(), {})
        host = Host(plc)
        host.start_hb()
        armed_moving(plc, host)
        host.cmd("STOP_ALL")
        self.assertEqual(plc.axes[0].hw_until_us, 0)
        self.assertFalse(plc.axes[0].hw_running(plc.clock.now_us()))


# ------------------------------------------------------------------------------------------- drop_after
class TestDropAfter(unittest.TestCase):
    def test_the_first_n_are_answered_and_the_next_is_dropped_before_it_is_applied(self):
        plc = S.make_mock(M.FakeClock(), {"drop_after": 2})
        w = Wire(plc)
        self.assertEqual(w.read(REG["IF_MAGIC"]), [IF_MAGIC])
        self.assertEqual(w.read(REG["IF_MAGIC"]), [IF_MAGIC])
        self.assertIsNone(w.write(REG["CFG_WDOG_MS"], [777]))          # the third request
        self.assertFalse(w.alive)
        self.assertEqual(Wire(plc).read(REG["CFG_WDOG_MS"]), [500])    # not applied

    def test_control_without_the_injection_the_write_is_applied(self):
        plc = S.make_mock(M.FakeClock(), {})
        w = Wire(plc)
        self.assertIsNotNone(w.write(REG["CFG_WDOG_MS"], [777]))
        self.assertEqual(Wire(plc).read(REG["CFG_WDOG_MS"]), [777])

    def test_the_count_is_per_connection(self):
        plc = S.make_mock(M.FakeClock(), {"drop_after": 1})
        self.assertEqual(Wire(plc).read(REG["IF_MAGIC"]), [IF_MAGIC])
        self.assertEqual(Wire(plc).read(REG["IF_MAGIC"]), [IF_MAGIC])


# ------------------------------------------------------------------------------------------- delay_ms
class TestDelay(unittest.TestCase):
    def test_a_request_is_not_answered_before_the_delay(self):
        plc = S.make_mock(M.FakeClock(), {"delay_ms": 300})
        w = Wire(plc)
        t0 = plc.clock.now_us()
        self.assertEqual(w.read(REG["IF_MAGIC"], wait_us=2000000), [IF_MAGIC])
        self.assertGreaterEqual(plc.clock.now_us() - t0, 300000)

    def test_control_without_the_injection_the_answer_is_next_scan(self):
        plc = S.make_mock(M.FakeClock(), {})
        w = Wire(plc)
        t0 = plc.clock.now_us()
        self.assertEqual(w.read(REG["IF_MAGIC"]), [IF_MAGIC])
        self.assertLessEqual(plc.clock.now_us() - t0, 20000)


# ------------------------------------------------------------------------------------ max_connections
class TestMaxConnections(unittest.TestCase):
    def test_a_connection_beyond_the_limit_is_closed_at_once(self):
        plc = S.make_mock(M.FakeClock(), {"max_connections": 2})
        a, b = plc.accept(name="a"), plc.accept(name="b")
        c = plc.accept(name="c")
        self.assertTrue(a.alive and b.alive)
        self.assertFalse(c.alive)
        self.assertTrue(c.over_limit)

    def test_control_the_default_limit_is_four(self):
        plc = S.make_mock(M.FakeClock(), {})
        conns = [plc.accept(name="c%d" % i) for i in range(5)]
        self.assertTrue(all(c.alive for c in conns[:4]))
        self.assertFalse(conns[4].alive)


# ------------------------------------------------------------------------------------------- cfg_fault
class TestCfgFault(unittest.TestCase):
    def _block(self, plc):
        return Wire(plc).read(REG["CFG_VALVE_POLICY"], S.CFG_WORDS)

    def test_drop_before_apply_is_one_shot(self):
        plc = S.make_mock(M.FakeClock(), {"cfg_fault": ("drop_before_apply", None)})
        before = self._block(plc)
        w = Wire(plc)
        self.assertIsNone(w.write(REG["CFG_VALVE_POLICY"], NEW_CFG))
        self.assertFalse(w.alive)
        self.assertEqual(self._block(plc), before)                     # not applied
        w2 = Wire(plc)
        self.assertIsNotNone(w2.write(REG["CFG_VALVE_POLICY"], NEW_CFG))  # the second write is not hit
        self.assertEqual(self._block(plc), NEW_CFG)

    def test_drop_after_apply_applies_then_drops(self):
        plc = S.make_mock(M.FakeClock(), {"cfg_fault": ("drop_after_apply", None)})
        w = Wire(plc)
        self.assertIsNone(w.write(REG["CFG_VALVE_POLICY"], NEW_CFG))
        self.assertFalse(w.alive)
        self.assertEqual(self._block(plc), NEW_CFG)                    # applied

    def test_tear_applies_the_first_k_words_and_closes(self):
        plc = S.make_mock(M.FakeClock(), {"cfg_fault": ("tear", 3)})
        before = self._block(plc)
        w = Wire(plc)
        self.assertIsNone(w.write(REG["CFG_VALVE_POLICY"], NEW_CFG))
        self.assertFalse(w.alive)
        self.assertEqual(self._block(plc), NEW_CFG[:3] + before[3:])

    def test_control_without_the_injection_the_block_is_written(self):
        plc = S.make_mock(M.FakeClock(), {})
        self.assertIsNotNone(Wire(plc).write(REG["CFG_VALVE_POLICY"], NEW_CFG))
        self.assertEqual(self._block(plc), NEW_CFG)


# ------------------------------------------------------------------------------- the process, on loopback
class TestServerProcess(unittest.TestCase):
    def _server(self, *inject):
        srv = Server(*inject)
        self.addCleanup(srv.abandon)
        return srv

    def test_ready_line_then_loopback_reads_then_exit_on_eof(self):
        srv = self._server()
        self.assertRegex(srv.ready_line, r"^MOCK READY port=[1-9][0-9]*$")
        c = Client(srv.port)
        self.assertEqual(c.read(REG["IF_MAGIC"]), [IF_MAGIC])
        self.assertEqual(c.read(REG["IF_VERSION"]), [1])
        c.close()
        self.assertEqual(srv.stop(), 0)

    def test_drop_after_over_tcp(self):
        srv = self._server("drop_after=2")
        c = Client(srv.port)
        self.assertEqual(c.read(REG["IF_MAGIC"]), [IF_MAGIC])
        self.assertEqual(c.read(REG["IF_MAGIC"]), [IF_MAGIC])
        self.assertEqual(c.read_expect_closed(REG["IF_MAGIC"]), b"")
        c.close()
        self.assertEqual(srv.stop(), 0)

    def test_delay_over_tcp_is_a_lower_bound(self):
        srv = self._server("delay_ms=300")
        c = Client(srv.port)
        t0 = time.monotonic()
        self.assertEqual(c.read(REG["IF_MAGIC"]), [IF_MAGIC])
        self.assertGreaterEqual(time.monotonic() - t0, 0.25)
        c.close()
        self.assertEqual(srv.stop(), 0)

    def test_max_connections_over_tcp(self):
        srv = self._server("max_connections=1")
        c1 = Client(srv.port)
        self.assertEqual(c1.read(REG["IF_MAGIC"]), [IF_MAGIC])
        c2 = Client(srv.port)                       # accepted by the kernel, closed by the server
        self.assertEqual(c2.read_expect_closed(REG["IF_MAGIC"]), b"")
        c1.close()
        c2.close()
        self.assertEqual(srv.stop(), 0)

    def test_an_unknown_injection_exits_2(self):
        r = subprocess.run([sys.executable, "-I", SERVE, "--inject", "bogus"], stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
        self.assertEqual(r.returncode, 2)
        self.assertIn(b"unknown injection", r.stderr)
        self.assertNotIn(b"MOCK READY", r.stdout)

    def test_there_is_no_host_option(self):
        r = subprocess.run([sys.executable, "-I", SERVE, "--host", "0.0.0.0"], stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
        self.assertEqual(r.returncode, 2)
        self.assertIn(b"unrecognized arguments", r.stderr)


if __name__ == "__main__":
    unittest.main()
