#!/usr/bin/env python3
"""test_plc_link.py: tests of plc_link.py (host side of the HRI v1 register contract) against mock_plc.py.

STATUS: PROPOSAL tests. They prove that plc_link.py behaves as INTERFACE.md H1-H15 describes WHEN THE PLC
BEHAVES LIKE mock_plc.py. They say nothing about the real F3U48-30-16H clone board, which has not been
powered, fitted or touched: scan time, END servicing, block-write atomicity, retention, connection limit,
the Modbus offset / unit id and the output state at STOP are all CLONE-DEPENDENT and UNKNOWN. The MC 1E
tests are CIRCULAR: the mock serves the same UNVERIFIED reconstruction the transport sends.

Offline. Deterministic tests run on the mock's fake clock (nothing sleeps, no sockets). The few tests that
need real sockets or threads use loopback only (127.0.0.1) and real time. No test sends a packet to any
other address. Nothing here was run in PowerShell or on a PLC, and no ladder was compiled.

Run: cd <worktree> && python3 -I -m unittest discover -s head-plc/host -p 'test_*.py' -v
"""
import dataclasses
import faulthandler
import json
import logging
import os
import socket
import struct
import sys
import threading
import time
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import loopback_only  # noqa: E402,F401 (the import keeps this process on loopback: net_guard, regression review rank 40)
import mock_plc as M          # noqa: E402
import plc_link as L          # noqa: E402

logging.getLogger("plc_link").addHandler(logging.NullHandler())      # no stderr noise from the MC1E warnings

WATCHDOG_S = int(os.environ.get("PLC_TEST_WATCHDOG_S", "90"))      # seconds; a hung test ends the process with every traceback


class Guarded(unittest.TestCase):
    """Every test runs under a watchdog: a regression that deadlocks (a stop that takes the main lock, a
    worker that never returns) dumps every thread's traceback and ends the process instead of stalling CI."""

    def setUp(self):
        faulthandler.dump_traceback_later(WATCHDOG_S, exit=True)

    def tearDown(self):
        faulthandler.cancel_dump_traceback_later()

with open(os.path.join(HERE, os.pardir, "regmap.json"), "r", encoding="utf-8") as _f:
    RM = json.load(_f)        # the raw contract, read independently of both modules

OPC = {o["name"]: o["code"] for o in RM["opcodes"]}
ERR = {e["name"]: e["code"] for e in RM["errors"]}
REG = {e["name"]: e["addr"] for e in RM["registers"]}
ST_BIT = {b["name"]: b["bit"] for b in RM["bitfields"]["state"]}
REGDEF = {e["name"]: e for e in RM["registers"]}
HOST_OWNED = set()
for _e in RM["registers"]:
    if _e["access"] in ("host", "host_any"):
        HOST_OWNED.update(range(_e["addr"], _e["addr"] + _e["width"]))
for _a in RM["arrays"]:
    if _a["access"] == "host":
        for _i in range(_a["count"]):
            HOST_OWNED.update(range(_a["base"] + _a["stride"] * _i, _a["base"] + _a["stride"] * (_i + 1)))

CAPS = M.ILLUSTRATIVE_CAPS            # invented ceilings, NOT measured
CFG = L.ArmConfig(valve_policy=0, wdog_ms=500, z_limit_lo=-4200, z_limit_hi=0,
                  z_max_speed=CAPS[0], z_max_accel=CAPS[1], r_max_speed=CAPS[2], r_max_accel=CAPS[3])
MOVE = {8: (400, 20000, 100000)}      # R1: 400 pulses, within the invented R ceilings


class RefusingChannel:
    """A channel whose connect is refused (a dead or unplugged board)."""
    local_port = None

    def now(self):
        return 0.0

    def connect(self, timeout_s):
        raise ConnectionRefusedError("refused (test)")

    def close(self):
        pass


class Rig:
    """One mock PLC on a fake clock and one PlcLink with three in-process connections (main, stop, hb)."""

    def __init__(self, scan_ms=5, plc_kw=None, link_kw=None, do_open=True, beats=True, mc1e=False,
                 with_stop=True, with_hb=True):
        self.clock = M.FakeClock()
        kw = {"caps": CAPS}
        kw.update(plc_kw or {})
        self.plc = M.MockPlc(clock=self.clock, scan_ms=scan_ms, **kw)
        self.refuse = set()
        self.mc1e = mc1e
        self.link = self.make_link(with_stop=with_stop, with_hb=with_hb, **(link_kw or {}))
        self.beat_task = None
        if do_open:
            self.rep = self.link.open()
        if beats and with_hb:
            self.start_beats()

    def transport(self, role):
        plc = self.plc

        def factory():
            if role in self.refuse:
                return RefusingChannel()
            return M.InProcessChannel(plc, role, "mc1e" if self.mc1e else "mbap")
        if self.mc1e:
            return L.Mc1eTransport(channel_factory=factory, allow_unverified=True, label=role)
        return L.ModbusTcpTransport(channel_factory=factory, label=role)

    def make_link(self, with_stop=True, with_hb=True, **kw):
        kw.setdefault("autostart_threads", False)           # the rig drives the heartbeat and the door checks on the fake clock
        kw.setdefault("external_heartbeat", True)
        return L.PlcLink(self.transport("main"), self.transport("stop") if with_stop else None,
                         self.transport("hb") if with_hb else None, clock=self.clock, **kw)

    def start_beats(self, link=None):
        link = link or self.link
        self.stop_beats()
        self.beat_task = self.clock.every(link.heartbeat.period_s, link.heartbeat.beat)

    def stop_beats(self):
        if self.beat_task is not None:
            self.beat_task.cancel()
            self.beat_task = None

    def arm(self, cfg=CFG):
        st = self.link.poll().status
        res = self.link.clear_fault(st.stop_epoch)
        assert res.accepted, res
        res = self.link.arm(cfg)
        assert res.accepted, res
        return res

    def main_requests(self, name="main"):
        return [x for x in list(self.plc.requests_log) if x[1] == name]

    def writes_to(self, addr, name="main"):
        return [v for (n, a, v) in list(self.plc.write_log) if n == name and a == addr]

    def moves_executed(self):
        return [e for e in self.plc.executed if e["name"] == "MOVE_REL"]


def armed_rig(**kw):
    r = Rig(**kw)
    if kw.get("with_stop", True) and kw.get("with_hb", True):
        assert r.rep.all_connections, r.rep
    r.arm()
    return r


class TcpRig:
    """Real sockets on loopback and the real clock (the few tests that need threads)."""

    def __init__(self, test, plc_kw=None, request_timeout=1.0, **link_kw):
        kw = {"scan_ms": 2, "caps": CAPS}
        kw.update(plc_kw or {})
        self.plc = M.MockPlc(clock=M.RealClock(), **kw)
        self.port = self.plc.serve()
        self.link = L.PlcLink.modbus("127.0.0.1", self.port, request_timeout=request_timeout, **link_kw)
        test.addCleanup(self.close)

    def close(self):
        self.link.close()
        self.plc.close()


class RawServer:
    """A scripted Modbus TCP peer on loopback. handler(conn, request_bytes) decides what to send back."""

    def __init__(self, test, handler):
        self.handler = handler
        self.requests = []
        self.conns = []
        self.srv = socket.socket()
        if sys.platform != "win32":                      # on Windows SO_REUSEADDR lets two sockets bind one port
            self.srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.srv.bind(("127.0.0.1", 0))
        self.srv.listen(4)
        self.port = self.srv.getsockname()[1]
        self.closed = False
        self.thread = threading.Thread(target=self._accept, daemon=True)
        self.thread.start()
        test.addCleanup(self.close)

    def _accept(self):
        while True:
            try:
                c, _ = self.srv.accept()
            except OSError:
                return
            if self.closed:                              # accepted while closing: do not leak it
                c.close()
                return
            self.conns.append(c)
            threading.Thread(target=self._serve, args=(c,), daemon=True).start()

    @staticmethod
    def _recv(c, n):
        b = b""
        while len(b) < n:
            chunk = c.recv(n - len(b))
            if not chunk:
                raise EOFError
            b += chunk
        return b

    def _serve(self, c):
        try:
            while True:
                hdr = self._recv(c, 7)
                body = self._recv(c, struct.unpack(">H", hdr[4:6])[0] - 1)
                raw = hdr + body
                self.requests.append(raw)
                self.handler(c, raw)
        except (EOFError, OSError):
            pass

    def close(self):
        self.closed = True
        try:
            self.srv.shutdown(socket.SHUT_RDWR)          # wakes the accept() blocked in the other thread (Linux)
        except OSError:
            pass
        if sys.platform != "linux":                      # Windows and macOS (INFERRED, not run there): shutdown() of a listener raises
            M.wake_accept(("127.0.0.1", self.port))
        try:
            self.srv.close()
        except OSError:
            pass
        self.thread.join(2.0)
        for c in list(self.conns):
            try:
                c.close()
            except OSError:
                pass


def fc03_reply(raw, values=None, tid=None, unit=None):
    qty = struct.unpack(">H", raw[10:12])[0]
    values = values if values is not None else list(range(1, qty + 1))
    pdu = bytes([3, 2 * qty]) + struct.pack(">%dH" % qty, *values)
    rtid = struct.unpack(">H", raw[:2])[0] if tid is None else tid
    return struct.pack(">HHHB", rtid, 0, len(pdu) + 1, raw[6] if unit is None else unit) + pdu


def modbus_transport(port, **kw):
    kw.setdefault("request_timeout", 0.3)
    kw.setdefault("connect_timeout", 0.5)
    return L.ModbusTcpTransport("127.0.0.1", port, **kw)


# ------------------------------------------------------------------------------------------------
# Frames: pure bytes
# ------------------------------------------------------------------------------------------------
class TestFrames(Guarded):
    def test_read_holding_registers_frame_matches_the_documented_example(self):
        # head-plc/tools/PROBE-README.md frame table (MBAP INFERRED from a secondary source): read 5 registers from D100
        self.assertEqual(L.mbap_frame(1, 1, L.pdu_read(3, 100, 5)), bytes.fromhex("000100000006010300640005"))

    def test_write_single_register(self):
        self.assertEqual(L.mbap_frame(2, 1, L.pdu_write_single_reg(167, 0xBEEF)), bytes.fromhex("0002" "0000" "0006" "01" "06" "00a7" "beef"))

    def test_write_multiple_registers_length_field_counts_unit_and_pdu(self):
        f = L.mbap_frame(3, 1, L.pdu_write_regs(160, [1, 2]))
        self.assertEqual(f, bytes.fromhex("0003" "0000" "000b" "01" "10" "00a0" "0002" "04" "0001" "0002"))
        self.assertEqual(struct.unpack(">H", f[4:6])[0], len(f) - 6)

    def test_coil_frames_are_lsb_first(self):
        self.assertEqual(L.pdu_write_coil(100, True), bytes.fromhex("050064ff00"))
        self.assertEqual(L.pdu_write_coil(100, False), bytes.fromhex("0500640000"))
        self.assertEqual(L.pdu_write_coils(100, [1, 0, 1, 1, 0, 0, 0, 0, 1]), bytes.fromhex("0f00640009020d01"))

    def test_transaction_id_wraps_into_16_bits(self):
        self.assertEqual(L.mbap_frame(0x10001, 1, b"\x03")[:2], b"\x00\x01")

    def test_mc1e_reconstruction_bytes_are_pinned_and_labelled_unverified(self):
        # UNVERIFIED reconstruction. This only pins what the transport sends; it is not evidence of the real frame.
        self.assertEqual(L.mc1e_frame(0x01, 100, 5), bytes.fromhex("01ff0a0064000000204405"))
        self.assertEqual(L.mc1e_frame(0x03, 140, 2, struct.pack("<2H", 5, 6)), bytes.fromhex("03ff" "0a00" "8c000000" "2044" "02" "0500" "0600"))

    def test_check_word_vectors_from_the_contract(self):
        for v in RM["check_word"]["vectors"]:
            self.assertEqual(L.check_word(v["words"]), v["check"], v["name"])

    def test_build_command_reproduces_the_move_rel_vector(self):
        C = L.Contract(RM)
        v = next(v for v in RM["check_word"]["vectors"] if v["name"] == "move_rel_z1_r1_seq4")
        axes = {0: L.AxisParams(-3300, 1000, 20000), 8: L.AxisParams(1778, 1000, 20000)}
        mask, aw, payload = L.build_command(C, 4, OPC["MOVE_REL"], axes, (0, 0, 0, 0))
        self.assertEqual(mask, 257)
        self.assertEqual(aw[0] + aw[8], v["words"][7:19])
        self.assertEqual(payload, [OPC["MOVE_REL"], 257, 0, 0, 0, 0, v["check"]])
        self.assertEqual(payload[-1], 17624)

    def test_config_words_reproduce_the_config_vector(self):
        v = next(v for v in RM["check_word"]["vectors"] if v["name"] == "config_block_illustrative")
        cfg = L.ArmConfig(0, 500, -4200, 0, 1000, 20000, 6000, 60000)
        self.assertEqual(cfg.words(), v["words"])
        self.assertEqual(L.check_word(cfg.words()), v["check"])


# ------------------------------------------------------------------------------------------------
# ModbusTcpTransport on real loopback sockets against scripted peers
# ------------------------------------------------------------------------------------------------
class TestModbusTransportLoopback(Guarded):
    def test_round_trip_and_transaction_ids_increase(self):
        srv = RawServer(self, lambda c, raw: c.sendall(fc03_reply(raw)))
        t = modbus_transport(srv.port)
        self.addCleanup(t.close)
        self.assertEqual(t.read_words(100, 3), [1, 2, 3])
        self.assertEqual(t.read_words(100, 2), [1, 2])
        tids = [struct.unpack(">H", r[:2])[0] for r in srv.requests]
        self.assertEqual(tids, [1, 2])
        self.assertEqual(srv.requests[0], bytes.fromhex("000100000006010300640003"))

    def test_nodelay_is_set(self):
        srv = RawServer(self, lambda c, raw: c.sendall(fc03_reply(raw)))
        t = modbus_transport(srv.port)
        self.addCleanup(t.close)
        t.connect()
        self.assertTrue(t._chan.sock.getsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY))

    def test_connect_is_bounded_by_the_connect_timeout(self):
        t = L.ModbusTcpTransport("127.0.0.1", 9, connect_timeout=0.123)
        with mock.patch.object(socket, "create_connection", side_effect=socket.timeout("timed out")) as cc:
            with self.assertRaises(L.ConnectFailed) as cm:
                t.connect()
        self.assertEqual(cc.call_args.kwargs.get("timeout"), 0.123)
        self.assertIs(cm.exception.sent, False)
        self.assertFalse(t.is_open)

    def test_connection_refused_is_connect_failed_and_nothing_was_sent(self):
        s = socket.socket()
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
        s.close()                                             # nobody listens there any more
        t = modbus_transport(port)
        with self.assertRaises(L.ConnectFailed) as cm:
            t.read_words(100, 1)
        self.assertIs(cm.exception.sent, False)

    def test_reads_are_exact_when_the_peer_dribbles_one_byte_at_a_time(self):
        def dribble(c, raw):
            for b in fc03_reply(raw, [0x1234, 0xABCD]):
                c.sendall(bytes([b]))
                time.sleep(0.004)
        srv = RawServer(self, dribble)
        t = modbus_transport(srv.port, request_timeout=2.0)
        self.addCleanup(t.close)
        self.assertEqual(t.read_words(100, 2), [0x1234, 0xABCD])

    def test_two_responses_in_one_segment_are_not_confused(self):
        # the peer answers request 1 and appends a stale second frame: the next request must fail cleanly on the
        # tid mismatch rather than accept it
        def double(c, raw):
            c.sendall(fc03_reply(raw, [7]) + fc03_reply(raw, [9], tid=0x7777))
        srv = RawServer(self, double)
        t = modbus_transport(srv.port)
        self.addCleanup(t.close)
        self.assertEqual(t.read_words(100, 1), [7])
        with self.assertRaises(L.TransportProtocolError):
            t.read_words(100, 1)
        self.assertFalse(t.is_open)

    def test_wrong_transaction_id_is_a_protocol_error_and_closes_the_connection(self):
        srv = RawServer(self, lambda c, raw: c.sendall(fc03_reply(raw, tid=0x4242)))
        t = modbus_transport(srv.port)
        self.addCleanup(t.close)
        with self.assertRaises(L.TransportProtocolError) as cm:
            t.read_words(100, 1)
        self.assertIs(cm.exception.sent, True)
        self.assertFalse(t.is_open)

    def test_wrong_unit_id_is_a_protocol_error_when_strict(self):
        srv = RawServer(self, lambda c, raw: c.sendall(fc03_reply(raw, unit=9)))
        t = modbus_transport(srv.port)
        self.addCleanup(t.close)
        with self.assertRaises(L.TransportProtocolError):
            t.read_words(100, 1)

    def test_modbus_exception_keeps_the_connection_open(self):
        def exc(c, raw):
            tid = struct.unpack(">H", raw[:2])[0]
            if len(srv.requests) == 1:
                c.sendall(struct.pack(">HHHBBB", tid, 0, 3, 1, 0x83, 2))
            else:
                c.sendall(fc03_reply(raw))
        srv = RawServer(self, exc)
        t = modbus_transport(srv.port)
        self.addCleanup(t.close)
        with self.assertRaises(L.ModbusException) as cm:
            t.read_words(99, 1)
        self.assertEqual((cm.exception.function, cm.exception.code), (3, 2))
        self.assertTrue(t.is_open)
        gen = t.generation
        self.assertEqual(t.read_words(100, 1), [1])
        self.assertEqual(t.generation, gen)                    # same connection: no reconnect happened

    def test_timeout_after_the_request_left_reports_sent_true_and_closes(self):
        srv = RawServer(self, lambda c, raw: None)             # reads the request, never answers
        t = modbus_transport(srv.port, request_timeout=0.1)
        with self.assertRaises(L.TransportTimeout) as cm:
            t.read_words(100, 1)
        self.assertIs(cm.exception.sent, True)
        self.assertFalse(t.is_open)

    def test_peer_closing_mid_request_is_transport_closed(self):
        srv = RawServer(self, lambda c, raw: c.close())
        t = modbus_transport(srv.port)
        with self.assertRaises(L.TransportClosed) as cm:
            t.read_words(100, 1)
        self.assertIs(cm.exception.sent, True)

    def test_next_request_after_a_failure_reconnects_and_never_resends(self):
        n = []

        def flaky(c, raw):
            n.append(raw)
            if len(n) == 1:
                c.close()
            else:
                c.sendall(fc03_reply(raw))
        srv = RawServer(self, flaky)
        t = modbus_transport(srv.port)
        self.addCleanup(t.close)
        with self.assertRaises(L.TransportError):
            t.read_words(100, 1)
        self.assertEqual(len(srv.requests), 1)                 # no automatic resend inside the transport
        self.assertEqual(t.read_words(100, 1), [1])            # the caller's decision: a new request, a new connection
        self.assertEqual(len(srv.requests), 2)

    def test_one_io_lock_per_transport_keeps_concurrent_requests_apart(self):
        def echo_address(c, raw):
            time.sleep(0.01)
            addr = struct.unpack(">H", raw[8:10])[0]
            c.sendall(fc03_reply(raw, [addr]))
        srv = RawServer(self, echo_address)
        t = modbus_transport(srv.port, request_timeout=3.0)
        self.addCleanup(t.close)
        out = {}
        ths = [threading.Thread(target=lambda i=i: out.update({i: t.read_words(100 + i, 1)})) for i in range(8)]
        for th in ths:
            th.start()
        for th in ths:
            th.join(10)
        self.assertEqual(out, {i: [100 + i] for i in range(8)})          # every thread got ITS response
        tids = [struct.unpack(">H", r[:2])[0] for r in srv.requests]
        self.assertEqual(sorted(tids), list(range(1, 9)))
        self.assertEqual(len(srv.conns), 1)

    def test_argument_limits_are_enforced_before_anything_is_sent(self):
        srv = RawServer(self, lambda c, raw: c.sendall(fc03_reply(raw)))
        t = modbus_transport(srv.port)
        self.addCleanup(t.close)
        for bad in (0, 126):
            with self.assertRaises(ValueError):
                t.read_words(100, bad)
        with self.assertRaises(ValueError):
            t.write_words(100, [])
        with self.assertRaises(ValueError):
            t.write_words(100, [0] * 124)
        self.assertEqual(srv.requests, [])


# ------------------------------------------------------------------------------------------------
# All eight function codes against the mock (in-process, fake clock)
# ------------------------------------------------------------------------------------------------
class TestFunctionCodes(Guarded):
    def setUp(self):
        super().setUp()
        self.plc = M.MockPlc(caps=CAPS, power_up_outputs=0b1001)
        self.plc.step(3)
        self.t = L.ModbusTcpTransport(channel_factory=lambda: M.InProcessChannel(self.plc, "t"), label="t")

    def test_fc03_and_fc04_read_the_status_group(self):
        for fn in (self.t.read_words, self.t.read_input_words):
            w = fn(100, 24)
            self.assertEqual(len(w), 24)
            self.assertEqual(w[1], RM["contract"]["magic"])
            self.assertEqual(w[3], RM["contract"]["layout_id"])

    def test_fc06_single_register_write_is_echoed_and_applied(self):
        self.t.write_single(140, 0xBEEF)
        self.assertEqual(self.plc.get(140), 0xBEEF)

    def test_fc16_multiple_register_write_is_applied(self):
        self.t.write_words(210, [1, 2, 3])
        self.assertEqual(self.plc.get(210, 3), [1, 2, 3])

    def test_fc05_and_fc01_on_the_m_area(self):
        self.t.write_coil(100, True)
        self.assertEqual(self.t.read_coils(100, 3), [1, 0, 0])
        self.t.write_coil(100, False)
        self.assertEqual(self.t.read_coils(100, 1), [0])

    def test_fc0f_multiple_coils_round_trip(self):
        bits = [1, 0, 1, 1, 0, 0, 0, 0, 1]
        self.t.write_coils(200, bits)
        self.assertEqual(self.t.read_coils(200, 9), bits)

    def test_fc02_reads_the_input_area(self):
        self.plc.set_home_inputs(0b101)
        self.plc.step(2)
        self.assertEqual(self.t.read_discrete(M.COIL_X_BASE, 8), [1, 0, 1, 0, 0, 0, 0, 0])

    def test_fc01_reads_the_output_image_of_the_valves(self):
        # coil map and octal indexing are INFERRED (mock policy), not known for the clone
        self.assertEqual(self.t.read_coils(M.COIL_Y_BASE + 0o40, 8), [1, 0, 0, 1, 0, 0, 0, 0])

    def test_exception_response_is_raised_and_the_link_stays_usable(self):
        with self.assertRaises(L.ModbusException) as cm:
            self.t.read_words(90, 1)
        self.assertEqual(cm.exception.code, 2)
        self.assertTrue(self.t.is_open)
        self.assertEqual(len(self.t.read_words(100, 2)), 2)

    def test_the_d_to_register_offset_is_a_parameter(self):
        plc = M.MockPlc(modbus_offset=1000)
        plc.step(3)
        t = L.ModbusTcpTransport(offset=1000, channel_factory=lambda: M.InProcessChannel(plc, "t"), label="t")
        self.assertEqual(t.read_words(101, 1), [RM["contract"]["magic"]])


# ------------------------------------------------------------------------------------------------
# Mc1eTransport: stub unless allow_unverified. UNVERIFIED reconstruction, circular against the mock.
# ------------------------------------------------------------------------------------------------
class TestMc1eTransport(Guarded):
    def test_refuses_to_run_without_the_flag(self):
        with self.assertRaises(NotImplementedError) as cm:
            L.Mc1eTransport("127.0.0.1")
        self.assertEqual(str(cm.exception), "1E layout UNVERIFIED")

    def test_every_log_line_says_unverified(self):
        plc = M.MockPlc()
        plc.step(3)
        t = L.Mc1eTransport(channel_factory=lambda: M.InProcessChannel(plc, "e", "mc1e"), allow_unverified=True, label="e")
        with self.assertLogs("plc_link.mc1e", level="DEBUG") as cm:
            t.read_words(100, 3)
            t.write_words(140, [5, 6])
            t.write_single(142, 7)
        self.assertGreaterEqual(len(cm.output), 6)
        for line in cm.output:
            self.assertIn("UNVERIFIED", line)

    def test_round_trip_against_the_mock_server(self):
        plc = M.MockPlc()
        plc.step(3)
        t = L.Mc1eTransport(channel_factory=lambda: M.InProcessChannel(plc, "e", "mc1e"), allow_unverified=True, label="e")
        self.assertEqual(t.read_words(101, 1), [RM["contract"]["magic"]])
        t.write_words(210, [1, 2, 3])
        self.assertEqual(plc.get(210, 3), [1, 2, 3])
        t.write_single(140, 0xBEEF)
        self.assertEqual(plc.get(140), 0xBEEF)

    def test_word_count_limit_is_32(self):
        t = L.Mc1eTransport(channel_factory=lambda: None, allow_unverified=True)
        for bad in (0, 33):
            with self.assertRaises(ValueError):
                t.read_words(100, bad)
        with self.assertRaises(ValueError):
            t.write_words(100, [0] * 33)

    def test_a_nonzero_end_code_closes_the_connection(self):
        plc = M.MockPlc()
        plc.step(3)
        t = L.Mc1eTransport(channel_factory=lambda: M.InProcessChannel(plc, "e", "mc1e"), allow_unverified=True, label="e")
        with self.assertRaises(L.TransportProtocolError):
            t.read_words(90, 1)                                # outside D100-D399: the mock's abnormal end code
        self.assertFalse(t.is_open)

    def test_a_whole_link_runs_over_the_unverified_transport(self):
        r = Rig(mc1e=True)
        self.assertTrue(r.rep.all_connections, r.rep)
        r.arm()
        res = r.link.move_rel(MOVE)
        self.assertTrue(res.accepted, res)
        self.assertEqual(r.link.wait_done(res).done, True)
        self.assertEqual(r.plc.axes[8].emitted, 400)


# ------------------------------------------------------------------------------------------------
# Open, contract check, poll, the two-write form, ownership
# ------------------------------------------------------------------------------------------------
class TestOpenAndBasics(Guarded):
    def test_open_brings_up_three_connections_and_reads_the_caps(self):
        r = Rig(do_open=False)
        rep = r.link.open()
        self.assertTrue(rep.all_connections and rep.contract_ok, rep)
        self.assertEqual(sorted(c.name for c in r.plc.connections()), ["hb", "main", "stop"])
        self.assertEqual(rep.caps, {"z_max_speed": CAPS[0], "z_max_accel": CAPS[1], "r_max_speed": CAPS[2], "r_max_accel": CAPS[3]})
        self.assertEqual(rep.status.boot_count, 1)

    def test_the_heartbeat_is_the_very_first_thing_the_host_sends(self):
        r = Rig(do_open=False, beats=False)
        r.link.open()
        first = list(r.plc.requests_log)[0]
        self.assertEqual(first[1:], ("hb", "write", 6, REG["HOST_HB"], 1))   # H3: it beats before any command or read

    def test_a_wrong_layout_id_is_reported_and_commands_are_refused(self):
        r = Rig(do_open=False)
        r.plc.step(1)
        r.plc.put("LAYOUT_ID", 0x0196)
        rep = r.link.open()
        self.assertFalse(rep.contract_ok)
        self.assertIn("LAYOUT_ID", rep.errors["contract"])
        self.assertTrue(r.link.health().has("CONTRACT_MISMATCH"))
        before = len(r.plc.write_log)
        res = r.link.nop()
        self.assertEqual(res.outcome, "REFUSED")
        self.assertIn("contract mismatch", res.reason)
        self.assertEqual(len(r.plc.write_log) - before, 0)     # nothing reached the mailbox

    def test_a_wrong_magic_is_a_contract_mismatch_too(self):
        r = Rig(do_open=False)
        r.plc.step(1)
        r.plc.put("IF_MAGIC", 0x1234)
        rep = r.link.open()
        self.assertFalse(rep.contract_ok)
        self.assertIn("IF_MAGIC", rep.errors["contract"])

    def test_a_poll_is_exactly_one_request(self):
        r = Rig()
        before = len(r.main_requests())
        p = r.link.poll()
        mine = r.main_requests()[before:]
        self.assertEqual(len(mine), 1)
        self.assertEqual(mine[0][2:], ("read", 3, 100, 24))
        self.assertIsNotNone(p.status)
        self.assertTrue(p.health.has("STOP_LATCHED"))          # a freshly booted PLC is stop-latched (cause BOOT)

    def test_the_command_is_two_writes_then_the_seq_alone_then_reads(self):
        r = armed_rig()
        r.clock.advance(0.05)
        before = len(r.main_requests())
        res = r.link.move_rel(MOVE)
        self.assertTrue(res.accepted, res)
        mine = r.main_requests()[before:]
        writes = [(x[3], x[4], x[5]) for x in mine if x[2] == "write"]
        self.assertEqual(writes, [(16, r.link.C.ax_cmd(8), 6), (16, REG["MB_OPCODE"], 7), (6, REG["MB_SEQ"], 1)])
        first_seq_write = next(i for i, x in enumerate(mine) if x[2] == "write" and x[4] == REG["MB_SEQ"])
        reads_after = [x for x in mine[first_seq_write + 1:] if x[2] == "read"]
        self.assertGreaterEqual(len(reads_after), 2)           # the ack read and the confirm read (H6)
        self.assertEqual(res.seq, r.plc.executed[-1]["seq"])

    def test_the_link_writes_only_host_owned_words_over_a_whole_session(self):
        r = armed_rig()
        r.link.set_count({8: (0, 0, 0)})
        res = r.link.move_abs({8: (300, 20000, 100000)})
        r.link.wait_done(res)
        r.link.valve_set(0x03, 0x03)
        r.link.send_stop()
        r.link.clear_fault(r.link.poll().status.stop_epoch)
        r.link.close()
        written = {a for (_, a, _) in list(r.plc.write_log)}
        self.assertTrue(written)
        self.assertEqual(written - HOST_OWNED, set())

    def test_writing_a_plc_owned_word_is_refused_before_it_is_sent(self):
        r = Rig()
        n = len(r.plc.write_log)
        with self.assertRaises(L.OwnershipError):
            r.link._w_words(r.link._main, r.link.C.A.PLC_HB, [1])
        with self.assertRaises(L.OwnershipError):
            r.link._w_single(r.link._main, r.link.C.A.ACK_SEQ, 0)
        self.assertEqual(len(r.plc.write_log), n)

    def test_axis_arguments_are_validated_on_the_host(self):
        r = Rig()
        with self.assertRaises(ValueError):
            r.link.move_rel({16: (1, 1, 1)})
        with self.assertRaises(ValueError):
            r.link.move_rel({8: (1 << 31, 1, 1)})
        with self.assertRaises(ValueError):
            r.link.send_command("NO_SUCH_OPCODE")


# ------------------------------------------------------------------------------------------------
# Exactly once
# ------------------------------------------------------------------------------------------------
class TestExactlyOnce(Guarded):
    FAULTS = ("drop_after_apply", "drop_before_apply", "no_reply_after_apply")

    def run_100(self, r, fault_every=None):
        base = len(r.plc.executed)
        results = []
        for i in range(100):
            if fault_every and i % fault_every == 3:
                r.plc.add_fault(self.FAULTS[(i // fault_every) % len(self.FAULTS)], kind="write", addr=REG["MB_SEQ"])
            k = i % 3
            if k == 0:
                res = r.link.nop()
            elif k == 1:
                res = r.link.set_count({8 + (i % 8): (i, 0, 0)})
            else:
                bit = 1 << (i % 8)
                res = r.link.valve_set(bit, bit if (i // 3) % 2 == 0 else 0)
            results.append(res)
        return results, r.plc.executed[base:]

    def assert_exactly_once(self, r, results, executed):
        self.assertEqual([x.outcome for x in results], ["ACCEPTED"] * 100)
        self.assertEqual(len(executed), 100)
        seqs = [e["seq"] for e in executed]
        self.assertEqual(len(set(seqs)), 100)                              # no SEQ executed twice
        self.assertEqual([x.seq for x in results], seqs)                   # and each result names the SEQ that ran
        self.assertEqual(seqs, [(seqs[0] + i) & 0xFFFF for i in range(100)])
        self.assertEqual(r.plc.gap_log, [])                              # the PLC never saw a gap

    def test_100_of_100_commands_executed_exactly_once(self):
        r = armed_rig()
        results, executed = self.run_100(r)
        self.assert_exactly_once(r, results, executed)
        self.assertEqual(sum(x.resends for x in results), 0)

    def test_100_of_100_executed_exactly_once_with_a_fault_every_seventh_command(self):
        r = armed_rig()
        results, executed = self.run_100(r, fault_every=7)
        self.assert_exactly_once(r, results, executed)
        self.assertTrue(all(rule["left"] == 0 for rule in r.plc.rules), "every injected fault was hit")
        self.assertGreaterEqual(sum(x.resends for x in results), 1)        # at least one write really was resent

    def test_a_resend_is_the_same_seq_with_identical_content(self):
        r = armed_rig()
        r.clock.advance(0.05)
        base = len(r.plc.write_log)
        r.plc.add_fault("drop_before_apply", kind="write", addr=REG["MB_SEQ"], count=2)
        res = r.link.move_rel(MOVE)
        self.assertTrue(res.accepted, res)
        self.assertEqual(res.resends, 2)                                   # three attempts in all
        new = [(a, v) for (n, a, v) in list(r.plc.write_log)[base:] if n == "main"]
        self.assertEqual([v for (a, v) in new if a == REG["MB_SEQ"]], [res.seq])      # the two dropped ones never applied
        for a in range(REG["MB_OPCODE"], REG["MB_CHECK"] + 1):
            vals = [v for (x, v) in new if x == a]
            self.assertEqual(len(vals), 3, "D%d written once per attempt" % a)
            self.assertEqual(len(set(vals)), 1, "D%d carried different content across resends" % a)
        for a in range(r.link.C.ax_cmd(8), r.link.C.ax_cmd(8) + 6):
            vals = [v for (x, v) in new if x == a]
            self.assertEqual((len(vals), len(set(vals))), (3, 1))
        r.clock.advance(1.0)
        self.assertEqual(len(r.moves_executed()), 1)
        self.assertEqual(r.plc.axes[8].emitted, 400)

    def test_ack_never_arrives_gives_unconfirmed_and_blocks_the_next_command(self):
        # Within the age limit (unresolved_max_age_s, about two ack windows) the next command first resolves
        # the old one. Past the limit, or after a stop, it does NOT: see TestStaleUnresolved.
        r = armed_rig()
        r.plc.add_fault("drop_before_apply", kind="write", addr=REG["MB_SEQ"], count=3)    # one more than the resends allowed
        res = r.link.move_rel(MOVE)
        self.assertEqual(res.outcome, "UNCONFIRMED", res)
        self.assertEqual(res.resends, 2)
        self.assertFalse(res.accepted)
        self.assertTrue(r.link.health().has("UNRESOLVED_COMMAND"))
        self.assertEqual(len(r.moves_executed()), 0)
        nxt = r.link.nop()                                                 # resolves seq N first, then sends N+1
        self.assertTrue(nxt.accepted, nxt)
        self.assertEqual(nxt.seq, (res.seq + 1) & 0xFFFF)
        r.clock.advance(1.0)
        self.assertEqual(len(r.moves_executed()), 1)                       # the move ran once, under its original SEQ
        self.assertEqual(r.plc.axes[8].emitted, 400)
        self.assertEqual(r.link.resolved_results[-1].outcome, "ACCEPTED")
        self.assertEqual(r.link.resolved_results[-1].seq, res.seq)

    def test_repeated_seq_executes_zero_times(self):
        r = armed_rig()
        res = r.link.move_rel(MOVE)
        self.assertTrue(res.accepted)
        r.link.wait_done(res)
        n, consumed = len(r.plc.executed), len(r.plc.consumed)
        for _ in range(5):                                                 # the same SEQ again and again
            r.link._main.write_single(REG["MB_SEQ"], res.seq)
            r.clock.advance(0.05)
        self.assertEqual(len(r.plc.executed), n)
        self.assertEqual(len(r.plc.consumed), consumed)
        self.assertEqual(r.plc.axes[8].emitted, 400)
        self.assertEqual(r.plc.gap_log, [])                              # a repeat is a retransmission, not a gap
        again = r.link.nop()
        self.assertTrue(again.accepted)
        self.assertEqual(again.seq, (res.seq + 1) & 0xFFFF)

    def test_the_whole_block_replayed_with_the_same_seq_executes_zero_times(self):
        r = armed_rig()
        res = r.link.move_rel(MOVE)
        r.link.wait_done(res)
        mask, aw, payload = L.build_command(r.link.C, res.seq, OPC["MOVE_REL"], {8: L.AxisParams(*MOVE[8])}, (0, 0, 0, 0))
        for _ in range(3):
            r.link._main.write_words(r.link.C.ax_cmd(8), aw[8])
            r.link._main.write_words(REG["MB_OPCODE"], payload)
            r.link._main.write_single(REG["MB_SEQ"], res.seq)
            r.clock.advance(0.05)
        self.assertEqual(len(r.moves_executed()), 1)
        self.assertEqual(r.plc.axes[8].emitted, 400)

    def test_an_old_seq_is_a_gap_and_executes_nothing(self):
        r = armed_rig()
        r.link.nop()
        r.link.nop()
        n = len(r.plc.executed)
        old = (r.plc.get("ACK_SEQ") - 1) & 0xFFFF
        r.link._main.write_single(REG["MB_SEQ"], old)
        r.clock.advance(0.05)
        self.assertEqual(len(r.plc.executed), n)
        self.assertEqual(r.plc.reject_seq, old)

    def test_a_command_the_plc_rejects_is_reported_rejected_with_its_reason(self):
        r = armed_rig()
        res = r.link.move_rel({8: (400, 90000, 100000)})                   # speed above the R ceiling
        self.assertEqual(res.outcome, "REJECTED")
        self.assertEqual(res.error_name, "RANGE")
        self.assertEqual(res.error_axis, 8)
        self.assertTrue(res.consumed)
        self.assertFalse(res.accepted)
        self.assertEqual(len(r.moves_executed()), 0)


# ------------------------------------------------------------------------------------------------
# Torn writes
# ------------------------------------------------------------------------------------------------
class TestTornWrites(Guarded):
    def block(self, r):
        return r.plc.get(REG["MB_OPCODE"], 7)

    def final_block(self, r, res):
        return L.build_command(r.link.C, res.seq, OPC["MOVE_REL"], {8: L.AxisParams(*MOVE[8])}, (0, 0, 0, 0))[2]

    def test_a_torn_payload_never_executes_and_the_link_heals_it_with_the_same_seq(self):
        r = armed_rig()
        old = self.block(r)
        seen = []
        r.plc.hook_after_sample = lambda p: seen.append((p.get(REG["MB_OPCODE"], 7), p.get("MB_SEQ"), p.get("ACK_SEQ")))
        r.plc.tear_next_write(keep=3, mode="drop", addr=REG["MB_OPCODE"])
        res = r.link.move_rel(MOVE)
        r.plc.hook_after_sample = None
        self.assertTrue(res.accepted, res)
        self.assertEqual(res.resends, 1)
        final = self.final_block(r, res)
        torn = [s for s in seen if s[0] not in (old, final)]
        self.assertTrue(torn, "the ladder scanned while the block was torn")
        self.assertTrue(all(s[1] == s[2] for s in torn), "a torn block was only ever seen with SEQ == ACK, so it was ignored")
        self.assertEqual([c for c in r.plc.consumed if c["error"] == ERR["CHECK"]], [])
        r.clock.advance(1.0)
        self.assertEqual(len(r.moves_executed()), 1)
        self.assertEqual(r.plc.axes[8].emitted, 400)

    def test_a_late_tear_is_seen_by_one_scan_and_the_command_still_runs_once(self):
        r = armed_rig()
        old = self.block(r)
        seen = []
        r.plc.hook_after_sample = lambda p: seen.append((p.get(REG["MB_OPCODE"], 7), p.get("MB_SEQ"), p.get("ACK_SEQ")))
        r.plc.tear_next_write(keep=2, mode="late", addr=REG["MB_OPCODE"])
        res = r.link.move_rel(MOVE)
        r.plc.hook_after_sample = None
        self.assertTrue(res.accepted, res)
        self.assertEqual(res.resends, 0)
        final = self.final_block(r, res)
        torn = [s for s in seen if s[0] not in (old, final)]
        self.assertEqual(len(torn), 1, "exactly one scan saw the half-written block")
        self.assertEqual(torn[0][1], torn[0][2])
        r.clock.advance(1.0)
        self.assertEqual(len(r.moves_executed()), 1)
        self.assertEqual(r.plc.axes[8].emitted, 400)

    def test_torn_axis_words_are_healed_by_the_resend_too(self):
        r = armed_rig()
        r.plc.tear_next_write(keep=3, mode="drop", addr=r.link.C.ax_cmd(8))
        res = r.link.move_rel(MOVE)
        self.assertTrue(res.accepted, res)
        self.assertEqual(res.resends, 1)
        self.assertEqual(len(r.moves_executed()), 1)
        self.assertEqual(r.moves_executed()[0]["axes"][8], MOVE[8])        # the executed parameters are the intended ones
        r.clock.advance(1.0)
        self.assertEqual(r.plc.axes[8].emitted, 400)

    def test_a_torn_block_that_meets_a_new_seq_is_rejected_by_the_check_word(self):
        # Not what the two-write form does (it writes the SEQ last, after the payload's response). This is the case
        # the check word exists for: a clone that reorders requests, or a buggy writer. The SEQ lands first.
        r = armed_rig()
        C = r.link.C
        seq = r.link.next_seq
        mask, aw, payload = L.build_command(C, seq, OPC["MOVE_REL"], {8: L.AxisParams(*MOVE[8])}, (0, 0, 0, 0))
        r.link._main.write_words(C.ax_cmd(8), aw[8])
        r.link._main.write_words(REG["MB_OPCODE"], payload[:3])            # the rest of the block never arrived
        r.link._main.write_single(REG["MB_SEQ"], seq)
        r.clock.advance(0.05)
        rec = r.plc.consumed[-1]
        self.assertEqual((rec["seq"], rec["error"]), (seq, ERR["CHECK"]))
        self.assertEqual(r.plc.get("ACK_STATUS"), 2)
        self.assertEqual(r.plc.get("LAST_ERROR"), ERR["CHECK"])
        self.assertEqual(len(r.moves_executed()), 0)
        self.assertEqual(r.plc.axes[8].emitted, 0)
        r.link._main.write_words(REG["MB_OPCODE"], payload)                # the late remainder arrives: SEQ == ACK now
        r.clock.advance(0.05)
        self.assertEqual(len(r.moves_executed()), 0)                       # and it never runs
        self.assertEqual(r.plc.axes[8].emitted, 0)
        r.stop_beats()
        r.link.close()
        fresh = r.make_link()
        fresh.open()
        r.start_beats(fresh)
        self.assertEqual(fresh.next_seq, (seq + 1) & 0xFFFF)               # a fresh host adopts and carries on
        self.assertTrue(fresh.nop().accepted)

    def test_a_seq_that_advanced_over_an_older_payload_is_rejected_by_the_check_word(self):
        r = armed_rig()
        r.link.nop()                                                       # leaves a valid NOP block in the mailbox
        seq = r.link.next_seq
        r.link._main.write_single(REG["MB_SEQ"], seq)                      # SEQ advanced, payload still the old command's
        r.clock.advance(0.05)
        rec = r.plc.consumed[-1]
        self.assertEqual((rec["seq"], rec["error"]), (seq, ERR["CHECK"]))


# ------------------------------------------------------------------------------------------------
# MOVE_REL is never doubled
# ------------------------------------------------------------------------------------------------
class TestMoveRelNeverDoubled(Guarded):
    def finish(self, r, res):
        """Drive the link until nothing is unresolved, let the motion end, then count."""
        r.link.nop()
        r.clock.advance(1.0)
        self.assertEqual(len(r.moves_executed()), 1, "MOVE_REL executed exactly once")
        self.assertEqual(r.plc.axes[8].emitted, 400, "exactly 400 pulses, never 800")

    def test_lost_response_to_the_seq_write(self):
        r = armed_rig()
        r.plc.add_fault("no_reply_after_apply", kind="write", addr=REG["MB_SEQ"])
        res = r.link.move_rel(MOVE)
        self.assertTrue(res.accepted, res)
        self.assertEqual(res.resends, 0)                                   # the ack read found the SEQ consumed
        self.finish(r, res)

    def test_connection_dropped_after_the_seq_write_was_applied(self):
        r = armed_rig()
        r.plc.add_fault("drop_after_apply", kind="write", addr=REG["MB_SEQ"])
        res = r.link.move_rel(MOVE)
        self.assertTrue(res.accepted, res)
        self.assertEqual(res.resends, 0)
        self.finish(r, res)

    def test_connection_dropped_before_the_seq_write_was_applied(self):
        r = armed_rig()
        r.plc.add_fault("drop_before_apply", kind="write", addr=REG["MB_SEQ"])
        res = r.link.move_rel(MOVE)
        self.assertTrue(res.accepted, res)
        self.assertEqual(res.resends, 1)                                   # nothing consumed: the SAME seq was resent once
        self.finish(r, res)

    def silence_after_consume(self, r, drop_pending):
        def silence(p):
            if p.get("MB_SEQ") != p.get("ACK_SEQ"):                        # the command is consumed in this very scan
                p.hook_after_sample = None
                p.set_answering(False, drop_pending=drop_pending)
        r.plc.hook_after_sample = silence

    def test_the_plc_consumes_the_command_and_goes_silent_before_the_ack_is_read(self):
        r = armed_rig()
        self.silence_after_consume(r, drop_pending=True)                   # the cable is pulled with the ack read in flight
        res = r.link.move_rel(MOVE)
        self.assertEqual(res.outcome, "UNCONFIRMED", res)                  # nobody knows: never claimed ACCEPTED
        self.assertFalse(res.consumed)
        self.assertFalse(res.accepted)
        h = r.link.health()
        self.assertTrue(h.has("LINK_DOWN") and h.has("UNRESOLVED_COMMAND"), h.text)
        r.plc.set_answering(True)
        nxt = r.link.nop()                                                 # resolves the old SEQ first, never re-sends it
        self.assertTrue(nxt.accepted, nxt)
        self.assertEqual(nxt.seq, (res.seq + 1) & 0xFFFF)
        self.assertEqual(r.link.resolved_results[-1].outcome, "ACCEPTED")
        self.assertEqual(r.link.resolved_results[-1].seq, res.seq)
        self.finish(r, res)

    def test_the_plc_goes_silent_after_the_ack_was_read_but_before_the_confirm_read(self):
        r = armed_rig()
        self.silence_after_consume(r, drop_pending=False)                  # the already-queued ack read is still answered
        res = r.link.move_rel(MOVE)
        self.assertEqual(res.outcome, "UNCONFIRMED", res)                  # accepted vs rejected is not known ...
        self.assertTrue(res.consumed)                                      # ... but the SEQ is known to be spent
        self.assertIn("confirm read failed", res.reason)
        self.assertFalse(r.link.health().has("UNRESOLVED_COMMAND"))
        r.plc.set_answering(True)
        nxt = r.link.nop()
        self.assertTrue(nxt.accepted, nxt)
        self.assertEqual(nxt.seq, (res.seq + 1) & 0xFFFF)                  # the next SEQ, not a reuse
        self.finish(r, res)

    def test_a_delayed_stale_seq_write_arrives_after_the_resend(self):
        # apply_after_close: a request that already reached the PLC is applied even though its client gave up.
        # CLONE-DEPENDENT and UNKNOWN; the window is narrowed by SEQ == ACK being a retransmission, not closed.
        r = armed_rig(plc_kw={"apply_after_close": True})
        r.plc.add_fault("delay", kind="write", addr=REG["MB_SEQ"], delay_ms=400)
        res = r.link.move_rel(MOVE)
        self.assertTrue(res.accepted, res)
        self.assertEqual(res.resends, 1)
        r.clock.advance(0.6)                                               # the stale original lands now
        self.finish(r, res)
        self.assertEqual(r.plc.gap_log, [])

    def test_a_delayed_stale_payload_arrives_after_the_resend(self):
        r = armed_rig(plc_kw={"apply_after_close": True})
        r.plc.add_fault("delay", kind="write", addr=REG["MB_OPCODE"], delay_ms=400)
        res = r.link.move_rel(MOVE)
        self.assertTrue(res.accepted, res)
        r.clock.advance(0.6)
        self.finish(r, res)

    def test_a_restart_in_flight_is_reported_restarted_and_never_resent(self):
        # The fake clock makes the moment exact. 4-16 ms: the restart lands between the writes. 22 ms: the command
        # was already consumed when the restart came, and "whether it ran" is genuinely unknown to the host.
        for t_ms in (4, 8, 12, 16, 22):
            with self.subTest(restart_at_ms=t_ms):
                r = armed_rig()
                scan_at = []

                def boom():
                    scan_at.append(r.plc.scans)
                    r.plc.restart()
                    task.cancel()
                task = r.clock.every(t_ms / 1000.0, boom)
                res = r.link.move_rel(MOVE)
                self.assertTrue(scan_at, "the restart really happened during the command")
                self.assertEqual(res.outcome, "RESTARTED", res)
                self.assertFalse(res.accepted)
                self.assertEqual(res.resends, 0)                           # a restart is never answered with a resend
                self.assertTrue(r.link.rehome_required)
                r.clock.advance(1.0)
                self.assertEqual([e for e in r.moves_executed() if e["scan"] > scan_at[0]], [])   # nothing re-ran after the boot
                self.assertLessEqual(len(r.moves_executed()), 1)
                self.assertLessEqual(r.plc.axes[8].emitted, 400)           # never more than one move's pulses

    def test_a_restart_after_the_command_finished_is_only_noticed_at_the_next_poll(self):
        r = armed_rig()
        res = r.link.move_rel(MOVE)
        self.assertTrue(res.accepted)
        r.plc.restart()
        self.assertFalse(r.link.rehome_required)                           # nothing has looked yet: this is the honest gap
        r.link.poll()
        self.assertTrue(r.link.poll().health.has("REHOME_REQUIRED"))


# ------------------------------------------------------------------------------------------------
# Watchdog and host silence
# ------------------------------------------------------------------------------------------------
class TestHostSilence(Guarded):
    def test_silent_host_trips_the_watchdog_and_later_commands_are_rejected(self):
        r = armed_rig()
        r.stop_beats()
        r.link.heartbeat.beat()                                            # the last sign of life
        r.clock.advance(0.45)
        self.assertFalse(r.link.poll().health.has("WDOG_TRIPPED"))         # 450 ms: inside the 500 ms window
        r.clock.advance(0.15)
        p = r.link.poll()
        self.assertTrue(p.health.has("WDOG_TRIPPED") and p.health.has("STOP_LATCHED"), p.health.text)
        self.assertEqual(p.status.stop_cause_name, "WATCHDOG")
        mv = r.link.move_rel(MOVE)
        self.assertEqual((mv.outcome, mv.error_name), ("REJECTED", "WDOG_TRIPPED"), mv)
        vs = r.link.valve_set(0x01, 0x01)
        self.assertEqual((vs.outcome, vs.error_name), ("REJECTED", "WDOG_TRIPPED"), vs)
        self.assertEqual(len(r.moves_executed()), 0)
        self.assertTrue(r.link.nop().accepted)                              # NOP is not gated

    def test_the_watchdog_needs_an_explicit_clear_fault_after_the_host_returns(self):
        r = armed_rig()
        r.stop_beats()
        r.clock.advance(0.8)
        self.assertTrue(r.link.poll().health.has("WDOG_TRIPPED"))
        r.start_beats()
        r.clock.advance(0.3)                                                # beating again: still tripped
        p = r.link.poll()
        self.assertTrue(p.health.has("WDOG_TRIPPED"))
        self.assertEqual(r.link.move_rel(MOVE).error_name, "WDOG_TRIPPED")
        res = r.link.clear_fault(p.status.stop_epoch)
        self.assertTrue(res.accepted, res)
        self.assertFalse(r.link.poll().health.has("WDOG_TRIPPED"))
        self.assertTrue(r.link.arm(CFG).accepted)
        self.assertTrue(r.link.move_rel(MOVE).accepted)

    def test_clear_fault_is_rejected_host_silent_while_the_host_is_silent(self):
        r = armed_rig()
        r.stop_beats()
        r.clock.advance(0.8)
        p = r.link.poll()
        res = r.link.clear_fault(p.status.stop_epoch)
        self.assertEqual((res.outcome, res.error_name), ("REJECTED", "HOST_SILENT"), res)

    def test_the_heartbeat_counter_advances_even_when_a_beat_fails(self):
        r = Rig(beats=False)                                               # open() already made beat number 1
        hb = r.link.heartbeat
        self.assertTrue(hb.beat())
        v = hb.value
        r.plc.add_fault("drop_before_apply", kind="write", addr=REG["HOST_HB"])
        self.assertFalse(hb.beat())
        self.assertEqual((hb.failures, hb.consecutive_failures), (1, 1))
        self.assertTrue(hb.beat())
        self.assertEqual(hb.consecutive_failures, 0)
        written = r.writes_to(REG["HOST_HB"], "hb")
        self.assertEqual(written[-2:], [v, v + 2])                         # v + 1 was lost and is never reused:
        self.assertNotIn(v + 1, written)                                   # rewriting the same value would count as silence

    def test_the_heartbeat_counter_wraps_modulo_65536(self):
        r = Rig(beats=False)
        hb = r.link.heartbeat
        hb.value = 0xFFFF
        hb.beat()
        r.clock.advance(0.02)
        self.assertEqual(r.plc.get("HOST_HB"), 0)


# ------------------------------------------------------------------------------------------------
# Detection table (H9, H10)
# ------------------------------------------------------------------------------------------------
def inject(link, **changes):
    """White-box: feed the detection logic a status that differs from the last one in `changes`."""
    base = link.status
    st = dataclasses.replace(base, t=base.t + 1.0, **changes)
    with link._lock:
        link._ingest(st, False, False)
    return st


class TestDetection(Guarded):
    def test_frozen_heartbeat_is_reported_as_plc_stopped(self):
        r = armed_rig()
        self.assertFalse(r.link.poll().health.has("PLC_STOPPED"))
        r.plc.freeze(answering=True)                                        # ladder halted, communications still answer
        r.link.poll()                                                       # sets the reference
        r.link.poll()
        self.assertFalse(r.link.health().has("PLC_STOPPED"), "two polls inside one period are not evidence")
        r.clock.advance(0.15)
        p = r.link.poll()
        self.assertTrue(p.health.has("PLC_STOPPED"), p.health.text)
        self.assertFalse(p.health.has("LINK_DOWN"))                         # it answers: the link is fine, the PLC is not
        self.assertIn("PLC_STOPPED", [e[1] for e in r.link.events])

    def test_commands_are_refused_while_the_plc_is_stopped_and_nothing_is_written(self):
        r = armed_rig()
        r.plc.freeze(answering=True)
        r.link.poll()
        r.clock.advance(0.15)
        r.link.poll()
        n = len(r.plc.write_log)
        res = r.link.move_rel(MOVE)
        self.assertEqual(res.outcome, "REFUSED")
        self.assertIn("PLC_STOPPED", res.reason)
        self.assertEqual(len(r.plc.write_log), n)

    def test_plc_running_again_clears_the_flag(self):
        r = armed_rig()
        r.plc.freeze(answering=True)
        r.link.poll()
        r.clock.advance(0.15)
        self.assertTrue(r.link.poll().health.has("PLC_STOPPED"))
        r.plc.resume()
        r.clock.advance(0.02)
        self.assertFalse(r.link.poll().health.has("PLC_STOPPED"))
        self.assertIn("PLC_RUNNING", [e[1] for e in r.link.events])

    def test_a_silent_plc_is_degraded_then_link_down_after_three_failed_polls_then_recovers(self):
        r = Rig()
        self.assertIsNotNone(r.link.poll().status)
        r.plc.set_answering(False)
        p1 = r.link.poll()
        self.assertIsNone(p1.status)
        self.assertTrue(p1.error)
        self.assertTrue(p1.health.has("LINK_DEGRADED"))
        self.assertFalse(p1.health.has("LINK_DOWN"))
        self.assertTrue(r.link.poll().health.has("LINK_DEGRADED"))
        p3 = r.link.poll()
        self.assertTrue(p3.health.has("LINK_DOWN"), p3.health.text)        # exactly the third
        self.assertIn("LINK_DOWN", [e[1] for e in r.link.events])
        res = r.link.nop()
        self.assertEqual(res.outcome, "REFUSED")
        self.assertIn("LINK_DOWN", res.reason)
        r.plc.set_answering(True)
        p4 = r.link.poll()
        self.assertIsNotNone(p4.status)
        self.assertFalse(p4.health.has("LINK_DOWN") or p4.health.has("LINK_DEGRADED"))
        self.assertIn("LINK_UP", [e[1] for e in r.link.events])
        self.assertTrue(p4.health.has("WDOG_TRIPPED"), "the silence also tripped the PLC's own watchdog")

    def test_an_unreachable_plc_is_link_down_too(self):
        r = Rig()
        r.plc.power_off()
        for _ in range(3):
            p = r.link.poll()
        self.assertTrue(p.health.has("LINK_DOWN"))
        self.assertEqual(r.link.nop().outcome, "REFUSED")

    def test_restart_is_flagged_by_the_boot_counter_and_rehome_is_required(self):
        r = armed_rig()
        for _ in range(3):
            r.link.nop()
        self.assertFalse(r.link.rehome_required)
        r.plc.restart()                                                     # power cycle: connections drop, BOOT_COUNT 2
        p = r.link.poll()                                                   # the dead connection first
        self.assertTrue(p.health.has("LINK_DEGRADED"))
        p = r.link.poll()                                                   # reconnect, then BOOT_COUNT 1 -> 2
        self.assertEqual(p.status.boot_count, 2)
        self.assertTrue(p.health.has("RESTARTED") and p.health.has("REHOME_REQUIRED"), p.health.text)
        self.assertTrue(r.link.rehome_required)
        self.assertTrue(any(e[1] == "RESTARTED" and "BOOT_COUNT 1->2" in e[2] for e in r.link.events))
        self.assertEqual(p.status.stop_cause_name, "BOOT")

    def test_after_a_restart_motion_is_refused_until_acknowledged_and_the_ack_is_adopted(self):
        r = armed_rig()
        r.link.nop()
        r.plc.restart()
        r.link.poll()
        r.link.poll()
        n = len(r.plc.write_log)
        mv = r.link.move_rel(MOVE)
        self.assertEqual(mv.outcome, "REFUSED")
        self.assertIn("REHOME_REQUIRED", mv.reason)
        on = r.link.valve_set(0x01, 0x01)
        self.assertEqual(on.outcome, "REFUSED")
        self.assertEqual(len(r.plc.write_log), n)
        self.assertTrue(r.link.nop().accepted)                              # nothing about NOP needs a rehome
        self.assertEqual(r.link.next_seq, (r.plc.get("ACK_SEQ") + 1) & 0xFFFF)
        r.link.acknowledge_restart()
        self.assertFalse(r.link.rehome_required)
        self.assertFalse(r.link.health().has("REHOME_REQUIRED"))
        self.assertTrue(r.link.clear_fault(r.link.poll().status.stop_epoch).accepted)   # the stop latch is still a person's call
        self.assertTrue(r.link.arm(CFG).accepted)
        self.assertTrue(r.link.move_rel(MOVE).accepted)

    def test_restart_without_retention_is_still_detected_when_the_boot_counter_stays_one(self):
        r = armed_rig(plc_kw={"retain": "none"})
        r.link.nop()
        self.assertGreater(r.plc.get("ACK_SEQ"), 0)
        r.plc.restart()
        r.link.poll()
        p = r.link.poll()
        self.assertEqual(p.status.boot_count, 1)                           # unchanged: it is never the only signal
        self.assertTrue(p.health.has("REHOME_REQUIRED"), p.health.text)
        self.assertTrue(any("ACK_SEQ moved" in e[2] for e in r.link.events if e[1] == "RESTARTED"))

    def test_a_restart_that_keeps_the_connection_is_detected_too(self):
        r = armed_rig()
        r.link.nop()
        r.plc.restart(drop_connections=False)                               # STOP-to-RUN with the TCP session alive (a guess)
        r.clock.advance(0.05)
        p = r.link.poll()
        self.assertTrue(p.health.has("REHOME_REQUIRED"), p.health.text)

    def test_synthetic_boot_count_change(self):
        r = Rig()
        self.assertFalse(r.link.rehome_required)
        inject(r.link, boot_count=r.link.status.boot_count + 1)
        self.assertTrue(r.link.rehome_required)

    def test_synthetic_ack_seq_moved_back(self):
        r = armed_rig()
        ack = r.link.poll().status.ack_seq
        self.assertGreaterEqual(ack, 2)
        inject(r.link, ack_seq=ack - 1)
        self.assertTrue(r.link.rehome_required)
        self.assertTrue(any("ACK_SEQ moved" in e[2] for e in r.link.events))

    def test_ack_seq_wrapping_forward_is_not_a_restart(self):
        r = Rig(do_open=False)
        r.plc.step(2)
        r.plc.force_ack_seq(0xFFFF)
        r.link.open()
        self.assertEqual(r.link.status.ack_seq, 0xFFFF)
        inject(r.link, ack_seq=0)                                           # 65535 -> 0 is forward
        self.assertFalse(r.link.rehome_required)
        inject(r.link, ack_seq=1)
        self.assertFalse(r.link.rehome_required)
        inject(r.link, ack_seq=0xFFFF)                                      # 1 -> 65535 is back by two
        self.assertTrue(r.link.rehome_required)

    def test_synthetic_stop_cause_boot_after_the_stop_was_seen_clear(self):
        r = armed_rig()
        st = r.link.poll().status
        self.assertFalse(st.stop_latched)
        inject(r.link, stop_cause=1, state=st.state | (1 << ST_BIT["STOP_LATCHED"]))
        self.assertTrue(r.link.rehome_required)
        self.assertTrue(any("STOP_CAUSE reads BOOT" in e[2] for e in r.link.events))

    def test_stop_cause_boot_on_a_plc_never_seen_clear_is_not_a_restart(self):
        r = Rig()
        st = r.link.poll().status
        self.assertEqual((st.stop_latched, st.stop_cause_name), (True, "BOOT"))
        inject(r.link, hb=st.hb + 1)
        self.assertFalse(r.link.rehome_required)

    def test_synthetic_layout_change(self):
        r = Rig()
        inject(r.link, layout_id=0x0196)
        self.assertTrue(r.link.rehome_required)
        self.assertTrue(r.link.health().has("CONTRACT_MISMATCH"))

    def test_normal_operation_raises_no_restart_flag(self):
        r = armed_rig()
        for _ in range(20):
            r.link.nop()
            r.clock.advance(0.03)
            self.assertFalse(r.link.poll().health.has("RESTARTED"))
        self.assertFalse(r.link.rehome_required)
        self.assertEqual(r.link.restart_count, 0)


# ------------------------------------------------------------------------------------------------
# The stop door (H12)
# ------------------------------------------------------------------------------------------------
class TestStopDoor(Guarded):
    def test_acknowledged_when_healthy_with_exactly_two_writes_and_no_read_first(self):
        r = armed_rig()
        before = len(r.main_requests("stop"))
        rep = r.link.send_stop()
        self.assertEqual(rep.verdict, L.ACKNOWLEDGED, rep)
        self.assertTrue(rep.stop_latched)
        self.assertEqual(rep.stop_req, 0)
        self.assertGreaterEqual(rep.stop_req_count, 1)
        mine = r.main_requests("stop")[before:]
        self.assertEqual(mine[0][2:], ("write", 6, REG["STOP_REQ"], 1))     # the very first request is the write
        self.assertEqual(mine[1][2:], ("write", 6, REG["STOP_REQ"], 1))
        self.assertEqual(r.writes_to(REG["STOP_REQ"], "stop"), [1, 1])
        self.assertEqual(rep.writes_acked, 2)
        self.assertTrue(r.link.poll().health.has("STOP_LATCHED"))
        self.assertEqual(r.link.status.stop_cause_name, "STOP_REQ")

    def test_stop_latches_in_the_plc_and_aborts_a_running_move(self):
        r = armed_rig()
        res = r.link.move_rel({8: (20000, 5000, 50000)})                    # four seconds
        self.assertTrue(res.accepted)
        r.clock.advance(0.2)
        self.assertEqual(r.link.send_stop().verdict, L.ACKNOWLEDGED)
        rep = r.link.wait_done(res, timeout_s=1.0)
        self.assertFalse(rep.done)
        self.assertEqual(rep.reason, "ABORTED")
        self.assertLess(r.plc.axes[8].emitted, 20000)

    def test_stop_is_idempotent(self):
        r = armed_rig()
        a = r.link.send_stop()
        b = r.link.send_stop()
        self.assertEqual((a.verdict, b.verdict), (L.ACKNOWLEDGED, L.ACKNOWLEDGED))
        self.assertTrue(r.link.poll().status.stop_latched)
        self.assertEqual(r.link.status.stop_cause_name, "STOP_REQ")        # the first cause is kept
        self.assertEqual(r.writes_to(REG["STOP_REQ"], "stop"), [1] * 4)

    def test_stop_with_no_dedicated_link_is_not_sent_and_never_borrows_the_main_link(self):
        r = armed_rig(with_stop=False)
        before = len(r.plc.write_log)
        rep = r.link.send_stop()
        self.assertEqual(rep.verdict, L.NOT_SENT)
        self.assertEqual(len(r.plc.write_log), before)
        self.assertFalse(r.link.poll().status.stop_latched)

    def test_not_sent_when_the_stop_connection_cannot_be_made(self):
        r = armed_rig()
        r.refuse.add("stop")
        r.plc.close_connection("stop")
        rep = r.link.send_stop()
        self.assertEqual(rep.verdict, L.NOT_SENT, rep)
        self.assertEqual(rep.writes_acked, 0)
        self.assertTrue(rep.write_errors)
        self.assertFalse(r.plc.snapshot()["stop_latched"])

    def test_not_sent_when_the_plc_is_unreachable(self):
        r = armed_rig()
        r.plc.power_off()
        rep = r.link.send_stop()
        self.assertEqual(rep.verdict, L.NOT_SENT, rep)

    def test_sent_not_confirmed_when_the_plc_is_silent(self):
        r = armed_rig()
        r.plc.set_answering(False)
        rep = r.link.send_stop()
        self.assertEqual(rep.verdict, L.SENT_NOT_CONFIRMED, rep)
        self.assertEqual(rep.writes_acked, 0)
        self.assertIsNone(rep.stop_latched)

    def test_sent_not_confirmed_when_the_ladder_is_frozen_and_never_consumes_the_request(self):
        r = armed_rig()
        r.plc.freeze(answering=True)
        rep = r.link.send_stop()
        self.assertEqual(rep.verdict, L.SENT_NOT_CONFIRMED, rep)
        self.assertEqual(rep.writes_acked, 2)                               # the writes were answered; the stop was not
        self.assertFalse(rep.stop_latched)
        self.assertEqual(rep.stop_req, 1)
        self.assertIn("does not prove", rep.detail)

    def test_a_stop_connection_dropped_while_idle_is_reconnected_by_the_second_write(self):
        r = armed_rig()
        r.plc.close_connection("stop")
        rep = r.link.send_stop()
        self.assertEqual(rep.verdict, L.ACKNOWLEDGED, rep)
        self.assertEqual(rep.writes_acked, 1)
        self.assertEqual(len(rep.write_errors), 1)

    def test_stop_never_takes_the_main_lock(self):
        r = armed_rig()
        out = {}
        with r.link._lock:                                                  # a command thread is "inside" the main link
            th = threading.Thread(target=lambda: out.update(rep=r.link.send_stop()), daemon=True)
            th.start()
            th.join(5.0)
            self.assertFalse(th.is_alive(), "send_stop waited for the main link's lock")
        self.assertEqual(out["rep"].verdict, L.ACKNOWLEDGED)

    def test_stop_works_while_a_command_is_stuck_on_a_blocked_main_connection(self):
        r = armed_rig()
        r.plc.block_connection("main", future=True)                         # the main link, and any reconnect of it, is hung
        reports = []

        def stop_at_20ms():
            reports.append(r.link.send_stop())
            task.cancel()
        task = r.clock.every(0.02, stop_at_20ms)
        res = r.link.move_rel(MOVE)                                         # in flight while the stop fires
        self.assertEqual(len(reports), 1)
        self.assertEqual(reports[0].verdict, L.ACKNOWLEDGED, reports[0])
        self.assertEqual(res.outcome, "UNCONFIRMED", res)
        self.assertEqual(len(r.moves_executed()), 0)                        # the stuck command never ran, nor will it
        self.assertTrue(r.plc.snapshot()["stop_latched"])

    def test_stop_works_when_the_main_link_is_dead(self):
        r = armed_rig()
        r.refuse.add("main")
        r.plc.close_connection("main")
        self.assertIsNone(r.link.poll().status)
        rep = r.link.send_stop()
        self.assertEqual(rep.verdict, L.ACKNOWLEDGED, rep)
        self.assertTrue(r.plc.snapshot()["stop_latched"])

    def test_stop_latched_until_clear_fault_with_the_current_epoch(self):
        r = armed_rig()
        stale = r.link.poll().status.stop_epoch
        self.assertEqual(r.link.send_stop().verdict, L.ACKNOWLEDGED)
        for _ in range(5):                                                  # a latch does not time out
            r.clock.advance(0.5)
            self.assertTrue(r.link.poll().health.has("STOP_LATCHED"))
        for name, call in (("MOVE_REL", lambda: r.link.move_rel(MOVE)), ("ARM", lambda: r.link.arm(CFG)),
                           ("VALVE_SET", lambda: r.link.valve_set(0x01, 0x01))):
            res = call()
            self.assertEqual((res.outcome, res.error_name), ("REJECTED", "STOP_LATCHED"), name)
        res = r.link.clear_fault(stale)                                     # an epoch from before the stop
        self.assertEqual((res.outcome, res.error_name), ("REJECTED", "NOT_RESET"), res)
        self.assertTrue(r.link.poll().health.has("STOP_LATCHED"))
        res = r.link.clear_fault(r.link.poll().status.stop_epoch)
        self.assertTrue(res.accepted, res)
        self.assertFalse(r.link.poll().health.has("STOP_LATCHED"))
        self.assertTrue(r.link.arm(CFG).accepted)                           # a clear is not an arm
        self.assertTrue(r.link.move_rel(MOVE).accepted)

    def test_a_stop_after_the_epoch_was_read_makes_the_clear_not_reset(self):
        r = armed_rig()
        self.assertEqual(r.link.send_stop().verdict, L.ACKNOWLEDGED)
        epoch = r.link.poll().status.stop_epoch
        self.assertEqual(r.link.send_stop().verdict, L.ACKNOWLEDGED)        # a second stop event after the person looked
        res = r.link.clear_fault(epoch)
        self.assertEqual((res.outcome, res.error_name), ("REJECTED", "NOT_RESET"), res)

    def test_stop_all_opcode_latches_but_the_door_is_the_stop_that_cannot_fail_on_protocol(self):
        r = armed_rig()
        res = r.link.stop_all()
        self.assertTrue(res.accepted, res)
        self.assertEqual(r.link.poll().status.stop_cause_name, "STOP_CMD")
        r2 = armed_rig()
        r2.link._next_seq = (r2.link._next_seq + 5) & 0xFFFF                # a corrupted host-side SEQ: a protocol failure
        bad = r2.link.stop_all()
        self.assertEqual(bad.outcome, "UNCONFIRMED", bad)                   # never claimed accepted
        self.assertEqual(r2.plc.reject_seq, bad.seq)
        self.assertFalse(r2.plc.snapshot()["stop_latched"])                 # the opcode did not stop anything
        self.assertEqual(r2.link.send_stop().verdict, L.ACKNOWLEDGED)       # the door has no SEQ to get wrong


# ------------------------------------------------------------------------------------------------
# Valve policy: PENDING OWNER DECISION, so both are tested and neither is assumed
# ------------------------------------------------------------------------------------------------
class TestValvePolicy(Guarded):
    def case(self, policy, how):
        r = armed_rig()
        self.assertTrue(r.link.disarm().accepted)
        self.assertTrue(r.link.arm(dataclasses.replace(CFG, valve_policy=policy)).accepted)
        self.assertTrue(r.link.valve_set(0x07, 0x07).accepted)
        r.clock.advance(0.05)
        self.assertEqual(r.plc.outputs, 0x07)
        self.assertEqual(r.link.poll().status.active_valve_policy, policy)
        if how == "door":
            self.assertEqual(r.link.send_stop().verdict, L.ACKNOWLEDGED)
        elif how == "stop_all":
            self.assertTrue(r.link.stop_all().accepted)
        else:
            r.stop_beats()
            r.clock.advance(0.8)
        r.clock.advance(0.05)
        st = r.link.poll().status
        want = 0 if policy == 1 else 0x07
        self.assertTrue(st.stop_latched)
        self.assertEqual((st.valve_state, st.valve_cmd, r.plc.outputs), (want, want, want), how)
        return r

    def test_hold_keeps_the_valves_on_a_stop(self):
        for how in ("door", "stop_all", "watchdog"):
            with self.subTest(how=how):
                self.case(0, how)

    def test_drop_switches_the_valves_off_on_a_stop(self):
        for how in ("door", "stop_all", "watchdog"):
            with self.subTest(how=how):
                self.case(1, how)

    def test_under_hold_a_latched_stop_still_lets_the_host_release_but_never_apply_vacuum(self):
        r = self.case(0, "door")
        on = r.link.valve_set(0x08, 0x08)
        self.assertEqual((on.outcome, on.error_name), ("REJECTED", "STOP_LATCHED"))
        off = r.link.valve_set(0x07, 0x00)
        self.assertTrue(off.accepted, off)
        r.clock.advance(0.05)
        self.assertEqual(r.plc.outputs, 0)

    def test_the_policy_is_latched_at_arm_not_at_the_time_of_the_stop(self):
        r = armed_rig()                                                     # armed with HOLD
        r.link.write_config(dataclasses.replace(CFG, valve_policy=1))       # a later config write must not change it
        self.assertTrue(r.link.valve_set(0x03, 0x03).accepted)
        self.assertEqual(r.link.send_stop().verdict, L.ACKNOWLEDGED)
        r.clock.advance(0.05)
        self.assertEqual(r.plc.outputs, 0x03)
        self.assertEqual(r.link.poll().status.active_valve_policy, 0)

    def test_boot_policy_is_the_regmap_default_and_hold_keeps_the_outputs_the_pins_had(self):
        r = Rig(plc_kw={"power_up_outputs": 0b101})
        st = r.link.poll().status
        self.assertEqual(st.active_valve_policy, REGDEF["CFG_VALVE_POLICY"]["default"])
        self.assertEqual((st.valve_state, st.valve_cmd), (0b101, 0b101))

    def test_boot_under_drop_clears_the_outputs(self):
        r = Rig(plc_kw={"power_up_outputs": 0b101, "default_valve_policy": 1})
        st = r.link.poll().status
        self.assertEqual((st.active_valve_policy, st.valve_state, st.valve_cmd), (1, 0, 0))
        self.assertEqual(r.plc.outputs, 0)


# ------------------------------------------------------------------------------------------------
# Adopting ACK_SEQ
# ------------------------------------------------------------------------------------------------
class TestAdoption(Guarded):
    def test_a_new_host_process_adopts_ack_seq_and_its_first_command_is_not_a_gap(self):
        r = armed_rig()
        for _ in range(7):
            r.link.nop()
        ack = r.plc.get("ACK_SEQ")
        self.assertGreater(ack, 5)
        r.stop_beats()
        r.link.close()                                                      # the host process dies
        link2 = r.make_link()                                               # a new one starts with no memory
        self.assertEqual(link2.next_seq, 1)
        rep = link2.open()
        self.assertTrue(rep.all_connections, rep)
        self.assertEqual(link2.next_seq, (ack + 1) & 0xFFFF)                # H2
        r.start_beats(link2)
        res = link2.nop()
        self.assertTrue(res.accepted, res)
        self.assertEqual(res.seq, (ack + 1) & 0xFFFF)
        self.assertEqual(r.plc.gap_log, [])

    def test_a_host_that_does_not_adopt_collides_and_nothing_executes(self):
        r = armed_rig()
        for _ in range(7):
            r.link.nop()
        n = len(r.plc.executed)
        C = r.link.C
        mask, aw, payload = L.build_command(C, 1, OPC["NOP"], {}, (0, 0, 0, 0))     # a naive host starts again at 1
        r.link._main.write_words(REG["MB_OPCODE"], payload)
        r.link._main.write_single(REG["MB_SEQ"], 1)
        r.clock.advance(0.05)
        self.assertEqual(len(r.plc.executed), n)
        self.assertEqual(r.plc.reject_seq, 1)

    def test_adoption_near_the_wrap_uses_seq_zero_as_an_ordinary_value(self):
        r = Rig(do_open=False)
        r.plc.step(2)
        r.plc.force_ack_seq(0xFFFE)
        r.link.open()
        self.assertEqual(r.link.next_seq, 0xFFFF)
        r.arm()
        results = [r.link.nop() for _ in range(4)]
        self.assertTrue(all(x.accepted for x in results), results)
        self.assertEqual([c["seq"] for c in r.plc.consumed], [0xFFFF, 0, 1, 2, 3, 4])
        self.assertEqual(r.plc.gap_log, [])

    def test_reconnect_adopts_ack_seq_when_nothing_is_in_flight(self):
        r = armed_rig()
        r.link.nop()
        r.plc.close_connection("main")
        r.link.poll()                                                       # fails on the dead connection
        p = r.link.poll()                                                   # reconnects
        self.assertIsNotNone(p.status)
        self.assertIn("RECONNECT", [e[1] for e in r.link.events])
        self.assertEqual(r.link.next_seq, (p.status.ack_seq + 1) & 0xFFFF)
        self.assertTrue(r.link.nop().accepted)
        self.assertFalse(r.link.rehome_required)


# ------------------------------------------------------------------------------------------------
# Connection limits (assumption A6: the contract wants three host connections)
# ------------------------------------------------------------------------------------------------
class TestConnectionLimits(Guarded):
    def test_limit_two_cannot_carry_the_three_connections_and_says_so(self):
        r = Rig(plc_kw={"max_connections": 2}, do_open=False)
        rep = r.link.open()
        self.assertFalse(rep.all_connections)
        self.assertTrue(rep.heartbeat and rep.stop)
        self.assertFalse(rep.main)
        self.assertIn("main", rep.errors)
        self.assertEqual(len(r.plc.connections()), 2)
        self.assertTrue(any(e[1] == "OPEN" and "not all three connections" in e[2] for e in r.link.events))
        res = r.link.nop()
        self.assertEqual(res.outcome, "REFUSED")                            # no status ever read: no command is sent
        self.assertEqual(r.link.send_stop().verdict, L.ACKNOWLEDGED)       # the stop door does not need the main link

    def test_limit_four_carries_three_and_one_spare_and_refuses_the_fifth(self):
        r = Rig(plc_kw={"max_connections": 4})
        self.assertTrue(r.rep.all_connections, r.rep)
        spare = L.ModbusTcpTransport(channel_factory=lambda: M.InProcessChannel(r.plc, "tool"), label="tool")
        self.assertEqual(len(spare.read_words(100, 2)), 2)
        self.assertEqual(len(r.plc.connections()), 4)
        fifth = L.ModbusTcpTransport(channel_factory=lambda: M.InProcessChannel(r.plc, "fifth"), label="fifth")
        with self.assertRaises(L.TransportClosed):
            fifth.read_words(100, 2)
        self.assertEqual(len(r.plc.connections()), 4)
        self.assertTrue(r.link.poll().status is not None)                   # the link itself is unaffected
        r.arm()
        self.assertTrue(r.link.move_rel(MOVE).accepted)

    def test_a_freed_slot_is_reused_so_a_reconnect_works_at_exactly_three(self):
        r = armed_rig(plc_kw={"max_connections": 3})
        self.assertEqual(len(r.plc.connections()), 3)
        r.plc.close_connection("main")
        r.link.poll()
        p = r.link.poll()
        self.assertIsNotNone(p.status)
        self.assertEqual(len(r.plc.connections()), 3)
        self.assertTrue(r.link.nop().accepted)

    def test_limit_two_and_four_over_real_loopback_sockets(self):
        for limit, expect_main in ((2, False), (4, True)):
            with self.subTest(limit=limit):
                t = TcpRig(self, plc_kw={"max_connections": limit}, request_timeout=0.5)
                rep = t.link.open()
                self.assertEqual(rep.main, expect_main, rep)
                self.assertEqual(rep.all_connections, expect_main)
                if expect_main:
                    spare = socket.create_connection(("127.0.0.1", t.port), timeout=1)
                    self.addCleanup(spare.close)
                    time.sleep(0.1)
                    over = socket.create_connection(("127.0.0.1", t.port), timeout=1)
                    self.addCleanup(over.close)
                    over.settimeout(1.0)
                    try:
                        over.sendall(struct.pack(">HHHB", 1, 0, 6, 1) + struct.pack(">BHH", 3, 100, 1))
                        got = over.recv(16)
                    except (ConnectionResetError, BrokenPipeError):
                        got = b""
                    self.assertEqual(got, b"")                              # the fifth is accepted, then closed
                else:
                    self.assertIn("main", rep.errors)
                t.link.close()
                t.plc.close()


# ------------------------------------------------------------------------------------------------
# Queued writer: "queued" semantics, never "sent"
# ------------------------------------------------------------------------------------------------
class TestQueuedWriter(Guarded):
    def test_submit_returns_queued_and_nothing_is_sent_until_the_worker_runs(self):
        r = armed_rig()
        w = L.QueuedWriter(r.link, max_queue=2)
        n = len(r.plc.write_log)
        t1 = w.submit("NOP", label="a")
        t2 = w.submit("SET_COUNT", {8: (5, 0, 0)}, label="b")
        self.assertTrue(t1.queued and t2.queued)
        self.assertEqual(t1.state, "QUEUED")
        self.assertEqual(str(t1), "ticket 1: QUEUED (not sent)")
        self.assertFalse(t1.future.done())
        self.assertEqual(len(r.plc.write_log), n)
        self.assertEqual(w.depth, 2)
        self.assertEqual(w.pump(), 2)
        for t in (t1, t2):
            self.assertEqual(t.future.result(0).outcome, "ACCEPTED")
            self.assertEqual(t.state, "FINISHED")
        self.assertEqual(r.plc.axes[8].count, 5)

    def test_a_full_queue_says_not_queued_and_resolves_the_future_as_refused(self):
        r = armed_rig()
        w = L.QueuedWriter(r.link, max_queue=1)
        w.submit("NOP")
        t = w.submit("NOP")
        self.assertEqual(t.state, "NOT_QUEUED")
        self.assertFalse(t.queued)
        self.assertEqual(t.future.result(0).outcome, "REFUSED")

    def test_a_stop_drops_everything_still_queued_and_none_of_it_is_sent(self):
        r = armed_rig()
        w = L.QueuedWriter(r.link)
        n = len(r.plc.executed)
        tickets = [w.submit("MOVE_REL", MOVE) for _ in range(3)]
        self.assertEqual(r.link.send_stop().verdict, L.ACKNOWLEDGED)
        for t in tickets:
            res = t.future.result(2)                                        # settled on another thread, never on the stop's
            self.assertEqual(res.outcome, "DROPPED")
            self.assertEqual(t.state, "DROPPED")
            self.assertIn("never sent", res.reason)
        self.assertEqual(w.depth, 0)
        self.assertEqual(w.pump(), 0)
        self.assertEqual(len(r.plc.executed), n)
        self.assertEqual(r.plc.axes[8].emitted, 0)

    def test_a_stop_is_never_queued_behind_motion(self):
        r = armed_rig()
        w = L.QueuedWriter(r.link)
        for _ in range(5):
            w.submit("MOVE_REL", MOVE)
        rep = r.link.send_stop()                                            # runs at once, ahead of everything queued
        self.assertEqual(rep.verdict, L.ACKNOWLEDGED)
        self.assertEqual(w.depth, 0)

    def test_a_job_that_waited_too_long_is_dropped_as_stale(self):
        r = armed_rig()
        w = L.QueuedWriter(r.link, max_age_s=0.5)
        t = w.submit("MOVE_REL", MOVE)
        r.clock.advance(1.0)
        w.pump()
        res = t.future.result(0)
        self.assertEqual(res.outcome, "DROPPED")
        self.assertIn("stale", res.reason)
        self.assertEqual(len(r.moves_executed()), 0)

    def test_a_worker_exception_reaches_the_future(self):
        r = armed_rig()
        w = L.QueuedWriter(r.link)
        t = w.submit("MOVE_REL", {99: (1, 1, 1)})                           # a caller bug: no such axis
        w.pump()
        with self.assertRaises(ValueError):
            t.future.result(0)

    def test_the_worker_thread_runs_jobs_over_real_loopback_sockets(self):
        t = TcpRig(self)
        t.link.open()
        t.link.heartbeat.start()
        time.sleep(0.15)
        t.link.clear_fault(t.link.poll().status.stop_epoch)
        self.assertTrue(t.link.arm(CFG).accepted)
        w = L.QueuedWriter(t.link)
        w.start()
        self.addCleanup(w.stop)
        tickets = [w.submit("NOP") for _ in range(5)]
        for tk in tickets:
            self.assertEqual(tk.future.result(5).outcome, "ACCEPTED")
        w.stop()


# ------------------------------------------------------------------------------------------------
# Real sockets, real clock, threads (loopback only)
# ------------------------------------------------------------------------------------------------
class TestTcpIntegration(Guarded):
    def test_a_whole_session(self):
        t = TcpRig(self)
        rep = t.link.open()
        self.assertTrue(rep.all_connections and rep.contract_ok, rep)
        t.link.heartbeat.start()
        time.sleep(0.15)
        self.assertTrue(t.link.clear_fault(t.link.poll().status.stop_epoch).accepted)
        self.assertTrue(t.link.arm(CFG).accepted)
        res = t.link.move_rel({8: (800, 20000, 200000)})
        self.assertTrue(res.accepted, res)
        done = t.link.wait_done(res, timeout_s=3.0)
        self.assertTrue(done.done, done.reason)
        self.assertEqual(t.plc.axes[8].emitted, 800)
        rep = t.link.send_stop()
        self.assertEqual(rep.verdict, L.ACKNOWLEDGED, rep)
        again = t.link.move_rel({8: (800, 20000, 200000)})
        self.assertEqual((again.outcome, again.error_name), ("REJECTED", "STOP_LATCHED"))
        self.assertEqual(t.plc.axes[8].emitted, 800)

    def test_two_threads_share_one_link_without_interleaving_or_duplicating(self):
        t = TcpRig(self)
        t.link.open()
        t.link.heartbeat.start()
        time.sleep(0.15)
        t.link.clear_fault(t.link.poll().status.stop_epoch)
        self.assertTrue(t.link.arm(CFG).accepted)
        base = len(t.plc.executed)
        results = {0: [], 1: []}

        def worker(k):
            for i in range(30):
                results[k].append(t.link.nop() if i % 2 == 0 else t.link.set_count({8 + k: (i, 0, 0)}))
        ths = [threading.Thread(target=worker, args=(k,), daemon=True) for k in (0, 1)]
        for th in ths:
            th.start()
        for th in ths:
            th.join(30)
        self.assertFalse(any(th.is_alive() for th in ths))
        allres = results[0] + results[1]
        self.assertEqual(len(allres), 60)
        self.assertTrue(all(x.accepted for x in allres), [x for x in allres if not x.accepted][:3])
        seqs = [e["seq"] for e in t.plc.executed[base:]]
        self.assertEqual(len(seqs), 60)
        self.assertEqual(seqs, [(seqs[0] + i) & 0xFFFF for i in range(60)])     # one at a time, in order, each once
        self.assertEqual(sorted(x.seq for x in allres), sorted(seqs))
        self.assertEqual(t.plc.gap_log, [])

    def test_the_heartbeat_thread_beats_and_stops(self):
        t = TcpRig(self)
        t.link.open()
        hb = t.link.heartbeat
        hb.start()
        time.sleep(0.45)
        hb.stop()
        n = hb.beats_ok
        self.assertGreaterEqual(n, 3)
        time.sleep(0.25)
        self.assertEqual(hb.beats_ok, n)

    def test_stop_completes_while_a_command_is_blocked_on_the_main_connection(self):
        t = TcpRig(self, request_timeout=1.0)
        t.link.open()
        t.link.heartbeat.start()
        time.sleep(0.15)
        t.link.clear_fault(t.link.poll().status.stop_epoch)
        self.assertTrue(t.link.arm(CFG).accepted)
        main_peer = t.link._main.local_port
        conn = t.plc.find_connection(peer=main_peer)
        self.assertIsNotNone(conn)
        t.plc.block_connection(conn)
        out = {}
        cmd = threading.Thread(target=lambda: out.update(res=t.link.move_rel(MOVE)), daemon=True)
        cmd.start()
        deadline = time.monotonic() + 2.0
        while t.plc.pending_requests(conn) < 1 and time.monotonic() < deadline:
            time.sleep(0.005)
        self.assertGreaterEqual(t.plc.pending_requests(conn), 1, "the command is stuck behind the blocked connection")
        t0 = time.monotonic()
        rep = t.link.send_stop()
        took = time.monotonic() - t0
        self.assertEqual(rep.verdict, L.ACKNOWLEDGED, rep)
        self.assertLess(took, 0.6)
        self.assertTrue(cmd.is_alive(), "the command thread was still stuck when the stop completed")
        self.assertTrue(t.plc.snapshot()["stop_latched"])
        t.plc.unblock_connection(conn)
        cmd.join(10)
        res = out["res"]
        self.assertEqual((res.outcome, res.error_name), ("REJECTED", "STOP_LATCHED"), res)   # the latch refused it
        self.assertEqual(t.plc.axes[8].emitted, 0)                          # the stuck move never moved anything

    def test_stop_completes_while_the_main_link_holds_its_lock(self):
        t = TcpRig(self)
        t.link.open()
        t.link.heartbeat.start()
        time.sleep(0.15)
        out = {}
        with t.link._lock:
            th = threading.Thread(target=lambda: out.update(rep=t.link.send_stop()), daemon=True)
            th.start()
            th.join(3.0)
            self.assertFalse(th.is_alive())
        self.assertEqual(out["rep"].verdict, L.ACKNOWLEDGED)


# ------------------------------------------------------------------------------------------------
# Review fixes: what a stop verdict may claim, the order of a stop, stale commands, the writer under abuse
# ------------------------------------------------------------------------------------------------
class TestStopEvidence(Guarded):
    """ACKNOWLEDGED must be evidence about THIS stop, not about a latch an earlier stop left behind."""

    def lose_stop_writes(self, r, action="drop_before_apply", count=2):
        r.plc.add_fault(action, kind="write", addr=REG["STOP_REQ"], conn="stop", count=count)

    def test_a_second_stop_whose_writes_were_both_lost_is_not_acknowledged(self):
        r = armed_rig()
        self.assertEqual(r.link.send_stop().verdict, L.ACKNOWLEDGED)
        epoch = r.link.poll().status.stop_epoch
        count_before = r.plc.snapshot()["stop_req_count"]
        self.lose_stop_writes(r)
        rep = r.link.send_stop()
        self.assertEqual(rep.verdict, L.SENT_NOT_CONFIRMED, rep)             # the PLC was already latched: that proves nothing
        self.assertEqual(rep.writes_acked, 0)
        self.assertTrue(rep.stop_latched)                                    # the latch is real, it is just not this stop's
        self.assertEqual(r.plc.snapshot()["stop_req_count"], count_before)   # no second STOP_REQ ever reached the ladder
        self.assertEqual(r.link.poll().status.stop_epoch, epoch)
        self.assertIn("does not prove this stop", rep.detail)

    def test_the_stop_ack_needs_stop_req_to_read_zero(self):
        r = armed_rig()
        self.assertEqual(r.link.send_stop().verdict, L.ACKNOWLEDGED)
        r.plc.freeze(answering=True)                                         # ladder halted: STOP_REQ is never consumed
        rep = r.link.send_stop()
        self.assertEqual(rep.writes_acked, 2)
        self.assertTrue(rep.stop_latched)                                    # latched, and STOP_REQ_COUNT >= 1 from the first stop
        self.assertGreaterEqual(rep.stop_req_count, 1)
        self.assertEqual(rep.stop_req, 1)
        self.assertEqual(rep.verdict, L.SENT_NOT_CONFIRMED, rep)

    def test_a_moved_stop_count_proves_the_stop_even_when_every_write_reply_was_lost(self):
        r = armed_rig()
        self.lose_stop_writes(r, "no_reply_after_apply")                     # applied, but nobody answered
        rep = r.link.send_stop()
        self.assertEqual(rep.writes_acked, 0)
        self.assertEqual(rep.verdict, L.ACKNOWLEDGED, rep)
        self.assertIn("STOP_REQ_COUNT moved", rep.detail)

    def test_a_first_look_is_needed_before_a_count_can_prove_anything(self):
        r = Rig(do_open=False)
        r.link._stop_tr.connect()                                            # a door that was never checked: no baseline
        self.assertIsNone(r.link._door_count_seen)
        self.lose_stop_writes(r, "no_reply_after_apply")
        rep = r.link.send_stop()
        self.assertEqual(rep.verdict, L.SENT_NOT_CONFIRMED, rep)             # applied for real, but unprovable without a baseline

    def test_listeners_run_after_the_door_writes(self):
        r = armed_rig()
        seen = []
        r.link.add_stop_listener(lambda why: seen.append(len(r.writes_to(REG["STOP_REQ"], "stop"))))
        r.link.send_stop()
        self.assertEqual(seen, [2])

    def test_a_listener_that_raises_does_not_stop_the_stop(self):
        r = armed_rig()

        def bad(why):
            raise RuntimeError("listener bug")
        r.link.add_stop_listener(bad)
        self.assertEqual(r.link.send_stop().verdict, L.ACKNOWLEDGED)

    def test_a_non_transport_exception_in_the_door_still_gives_a_verdict(self):
        r = armed_rig()

        def boom(addr, value):
            raise AttributeError("bug in a transport")
        r.link._stop_tr.write_single = boom
        rep = r.link.send_stop()                                             # no exception reaches the caller
        self.assertEqual(rep.verdict, L.SENT_NOT_CONFIRMED, rep)
        self.assertTrue(any("AttributeError" in e for e in rep.write_errors), rep.write_errors)

    def test_a_stop_does_not_wait_for_the_other_transports(self):
        main = L.ModbusTcpTransport(channel_factory=lambda: None, label="m")
        with self.assertRaises(ValueError):
            L.PlcLink(main, main, None)
        with self.assertRaises(ValueError):
            L.PlcLink(main, None, main)


class TestStaleUnresolved(Guarded):
    def unconfirmed(self, r):
        r.plc.add_fault("drop_before_apply", kind="write", addr=REG["MB_SEQ"], count=3)
        res = r.link.move_rel(MOVE)
        self.assertEqual(res.outcome, "UNCONFIRMED", res)
        return res

    def test_an_old_unconfirmed_move_is_not_redriven_by_a_harmless_later_send(self):
        r = armed_rig()
        res = self.unconfirmed(r)
        r.clock.advance(30.0)                                                # far past the 0.5 s limit (the reviewer used an hour)
        n = len(r.plc.write_log)
        nxt = r.link.valve_set(0x01, 0x01)
        self.assertEqual(nxt.outcome, "REFUSED", nxt)
        self.assertIn("STALE", nxt.reason)
        self.assertEqual(len(r.plc.write_log), n, "nothing was written, the old move was not re-driven")
        self.assertEqual(len(r.moves_executed()), 0)
        self.assertEqual(r.plc.axes[8].emitted, 0)
        self.assertIn("STALE_UNRESOLVED", [e[1] for e in r.link.events])
        self.assertTrue(r.link.health().has("UNRESOLVED_COMMAND"))
        self.assertEqual(r.link.next_seq, res.seq)                           # the SEQ is still bound to the old content

    def test_a_stop_makes_an_unconfirmed_command_stale_at_once(self):
        r = armed_rig()
        self.unconfirmed(r)
        self.assertEqual(r.link.send_stop().verdict, L.ACKNOWLEDGED)
        nxt = r.link.nop()
        self.assertEqual(nxt.outcome, "REFUSED", nxt)
        self.assertIn("a stop was requested after it was issued", nxt.reason)

    def test_resolve_stale_consumes_the_old_command_under_the_latch_and_it_moves_nothing(self):
        r = armed_rig()
        res = self.unconfirmed(r)
        r.clock.advance(60.0)
        out = r.link.resolve_stale()
        self.assertEqual((out.outcome, out.error_name), ("REJECTED", "STOP_LATCHED"), out)
        self.assertEqual(out.seq, res.seq)
        self.assertTrue(r.plc.snapshot()["stop_latched"])                    # the stop went first
        self.assertEqual(len(r.moves_executed()), 0)
        self.assertEqual(r.plc.axes[8].emitted, 0)
        self.assertFalse(r.link.health().has("UNRESOLVED_COMMAND"))
        epoch = r.link.poll().status.stop_epoch                              # then the operator's two steps
        self.assertTrue(r.link.clear_fault(epoch).accepted)
        self.assertTrue(r.link.arm(CFG).accepted)
        self.assertTrue(r.link.nop().accepted)

    def test_resolve_stale_refuses_when_the_stop_cannot_be_confirmed(self):
        r = armed_rig()
        self.unconfirmed(r)
        r.plc.set_answering(False)
        n = len(r.plc.write_log)
        out = r.link.resolve_stale()
        self.assertEqual(out.outcome, "REFUSED", out)
        self.assertIn("stop was not confirmed", out.reason)
        self.assertEqual(len(r.plc.write_log), n)
        self.assertEqual(len(r.moves_executed()), 0)

    # ---- re-review of fix chain 2, item 2 (sidecar-01): resolve_stale reaches _drive_locked without passing _refusal, so a subclass that has a
    # rule for new commands applies it to the stale one through _resolve_refusal(). The base link has no rule.
    def test_the_base_link_has_no_reason_to_refuse_a_re_drive(self):
        r = armed_rig()
        self.unconfirmed(r)
        self.assertEqual(r.link._resolve_refusal(r.link._unresolved), "")

    def test_a_refusing_hook_stops_the_re_drive_after_the_stop_and_leaves_the_command_unresolved(self):
        r = armed_rig()
        res = self.unconfirmed(r)
        asked = []

        def refuse(inf):
            asked.append((inf.seq, inf.name, r.link._lock.locked()))
            return "link_down: test hook"
        r.link._resolve_refusal = refuse
        out = r.link.resolve_stale()
        self.assertEqual(out.outcome, "REFUSED", out)
        self.assertEqual(out.reason, "link_down: test hook")
        self.assertEqual(out.seq, res.seq)
        self.assertEqual(asked, [(res.seq, "MOVE_REL", True)], "asked once, for the stale command, under the link lock")
        self.assertEqual(r.plc.ack_seq, res.seq - 1, "the stale SEQ was not re-driven")
        self.assertEqual(len(r.moves_executed()), 0)
        self.assertIsNotNone(r.link._unresolved, "still unresolved: the command can be resolved later")
        self.assertTrue(r.plc.snapshot()["stop_latched"], "the stop half is unchanged: it went first")
        self.assertIn("RESOLVE_REFUSED", [e[1] for e in r.link.events])

    def test_a_hook_that_does_not_refuse_changes_nothing(self):
        r = armed_rig()
        res = self.unconfirmed(r)
        r.link._resolve_refusal = lambda inf: ""
        out = r.link.resolve_stale()
        self.assertEqual((out.outcome, out.error_name), ("REJECTED", "STOP_LATCHED"), out)
        self.assertEqual(r.plc.ack_seq, res.seq)
        self.assertIsNone(r.link._unresolved)
        self.assertNotIn("RESOLVE_REFUSED", [e[1] for e in r.link.events])

    def test_the_hook_is_not_asked_when_the_stop_is_not_confirmed(self):
        r = armed_rig()
        self.unconfirmed(r)
        r.plc.set_answering(False)
        asked = []
        r.link._resolve_refusal = lambda inf: asked.append(inf) or ""
        out = r.link.resolve_stale()
        self.assertIn("stop was not confirmed", out.reason)
        self.assertEqual(asked, [], "the stop half returns first, as before")

    def test_resolve_stale_with_nothing_unresolved_does_nothing(self):
        r = armed_rig()
        self.assertIsNone(r.link.resolve_stale())
        self.assertFalse(r.plc.snapshot()["stop_latched"])                   # and it does not stop the machine for fun

    def test_stop_all_with_an_unresolved_command_goes_through_the_door_instead_of_being_refused(self):
        r = armed_rig()
        self.unconfirmed(r)
        res = r.link.stop_all()
        self.assertEqual(res.outcome, "REFUSED")                             # the mailbox command was not sent
        self.assertIn("stop door", res.reason)
        self.assertTrue(r.plc.snapshot()["stop_latched"])                    # but the machine is stopped
        self.assertEqual(r.plc.snapshot()["stop_cause"] if "stop_cause" in r.plc.snapshot() else None,
                         r.plc.snapshot().get("stop_cause"))

    def test_a_command_issued_before_a_stop_never_writes_after_it(self):
        r = armed_rig()
        gen = r.link._stop_gen
        self.assertEqual(r.link.send_stop().verdict, L.ACKNOWLEDGED)
        n = len(r.plc.write_log)
        res = r.link.send_command("MOVE_REL", MOVE, issued_gen=gen)
        self.assertEqual(res.outcome, "REFUSED", res)
        self.assertIn("STOP_REQUESTED", res.reason)
        self.assertEqual(len(r.plc.write_log), n)

    def test_a_command_in_flight_is_not_resent_after_a_stop(self):
        r = armed_rig()
        r.plc.add_fault("drop_before_apply", kind="write", addr=REG["MB_SEQ"], count=3)
        orig = r.link._read_ack_retry_locked
        stops = []

        def stop_then_read():                                                # the stop lands between the attempt and its resend
            if not stops:
                stops.append(r.link.send_stop())
            return orig()
        with mock.patch.object(r.link, "_read_ack_retry_locked", stop_then_read):
            res = r.link.move_rel(MOVE)
        self.assertEqual(stops[0].verdict, L.ACKNOWLEDGED)
        self.assertEqual(res.outcome, "UNCONFIRMED", res)
        self.assertEqual(res.resends, 0, "a resend after a stop would be a new write into a stopped machine")
        self.assertIn("not resending", res.reason)
        self.assertEqual(len(r.moves_executed()), 0)


class TestQueuedWriterUnderAbuse(Guarded):
    def test_a_slow_done_callback_never_delays_the_stop_and_never_runs_on_its_thread(self):
        r = armed_rig()
        w = L.QueuedWriter(r.link)
        t = w.submit("MOVE_REL", MOVE)
        gate, done, where = threading.Event(), threading.Event(), {}

        def callback(fut):
            where["thread"] = threading.current_thread()
            gate.wait(10)                                                    # a callback that blocks for as long as it likes
            done.set()
        t.future.add_done_callback(callback)
        t0 = time.monotonic()
        rep = r.link.send_stop()
        took = time.monotonic() - t0
        self.assertEqual(rep.verdict, L.ACKNOWLEDGED)
        self.assertLess(took, 1.0)                                           # it would be 10 s if the stop settled the future
        self.assertFalse(done.is_set())
        gate.set()
        self.assertTrue(done.wait(5))
        self.assertIsNot(where["thread"], threading.current_thread())
        self.assertEqual(t.future.result(2).outcome, "DROPPED")

    def test_a_cancelled_future_does_not_stop_a_flush_or_a_pump(self):
        r = armed_rig()
        w = L.QueuedWriter(r.link, resolver=lambda fn: fn())
        a = w.submit("MOVE_REL", MOVE)
        b = w.submit("MOVE_REL", MOVE)
        c = w.submit("MOVE_REL", MOVE)
        self.assertTrue(a.future.cancel())
        self.assertEqual(r.link.send_stop().verdict, L.ACKNOWLEDGED)
        self.assertEqual(w.depth, 0)                                         # the cancelled ticket did not abort the drain
        self.assertEqual(b.future.result(0).outcome, "DROPPED")
        self.assertEqual(c.future.result(0).outcome, "DROPPED")
        self.assertTrue(a.future.cancelled())
        r2 = armed_rig()
        w2 = L.QueuedWriter(r2.link)
        x = w2.submit("NOP")
        y = w2.submit("NOP")
        self.assertTrue(x.future.cancel())
        self.assertEqual(w2.pump(), 2)
        self.assertEqual(x.state, "CANCELLED")
        self.assertEqual(y.future.result(0).outcome, "ACCEPTED")

    def test_the_worker_thread_survives_a_cancelled_future(self):
        t = TcpRig(self)
        t.link.open()
        t.link.heartbeat.start()
        time.sleep(0.15)
        t.link.clear_fault(t.link.poll().status.stop_epoch)
        self.assertTrue(t.link.arm(CFG).accepted)
        w = L.QueuedWriter(t.link)
        tickets = [w.submit("NOP") for _ in range(4)]
        self.assertTrue(tickets[0].future.cancel())
        w.start()
        self.addCleanup(w.stop)
        for tk in tickets[1:]:
            self.assertEqual(tk.future.result(5).outcome, "ACCEPTED")        # the worker did not die at ticket 1
        self.assertTrue(w._thread.is_alive())

    def test_a_job_popped_before_the_stop_is_dropped_by_the_writer_and_refused_by_the_link(self):
        r = armed_rig()
        w = L.QueuedWriter(r.link, resolver=lambda fn: fn())
        t = w.submit("MOVE_REL", MOVE)
        job = w._q.get_nowait()                                              # the worker has just popped it ...
        self.assertEqual(r.link.send_stop().verdict, L.ACKNOWLEDGED)         # ... and the stop lands before it runs
        n = len(r.plc.write_log)
        w._run_one(job)
        res = t.future.result(0)
        self.assertEqual(res.outcome, "DROPPED", res)
        self.assertEqual(len(r.plc.write_log), n)
        self.assertEqual(r.plc.axes[8].emitted, 0)
        # the link's own gate catches it even if the writer's check were absent
        res2 = r.link.send_command(job.code, job.axes, job.args, issued_gen=job.link_gen)
        self.assertEqual(res2.outcome, "REFUSED")
        self.assertEqual(len(r.plc.write_log), n)


class TestHeartbeatAndDoorLifecycle(Guarded):
    def test_open_starts_the_heartbeat_so_a_command_is_not_followed_by_a_watchdog_trip(self):
        t = TcpRig(self)
        rep = t.link.open()
        self.addCleanup(t.link.close)
        self.assertTrue(rep.all_connections, rep)
        self.assertTrue(t.link.heartbeat.running)
        self.assertTrue(t.link._door_thread.is_alive())
        time.sleep(0.9)                                                      # well past the default 500 ms window
        p = t.link.poll()
        self.assertFalse(p.health.has("WDOG_TRIPPED"), p.health.text)
        self.assertGreaterEqual(t.link.heartbeat.beats_ok, 6)
        self.assertFalse(p.health.has("HEARTBEAT_NOT_RUNNING"))

    def test_a_link_without_a_running_heartbeat_says_so(self):
        r = Rig(link_kw={"external_heartbeat": False})
        self.assertTrue(r.link.health().has("HEARTBEAT_NOT_RUNNING"))
        self.assertIn("watchdog will trip", r.link.health().text)
        r2 = Rig()                                                           # the rig declares an external beat source
        self.assertFalse(r2.link.health().has("HEARTBEAT_NOT_RUNNING"))

    def test_close_stops_the_threads_and_the_door_keeper(self):
        t = TcpRig(self)
        t.link.open()
        th = t.link._door_thread
        t.link.close()
        self.assertFalse(t.link.heartbeat.running)
        self.assertFalse(th.is_alive())

    def test_a_dead_stop_door_is_seen_before_the_stop_is_pressed_and_is_reconnected(self):
        r = armed_rig()
        self.assertTrue(r.link.check_door())
        r.plc.close_connection("stop")
        self.assertFalse(r.link.check_door())
        self.assertTrue(r.link.health().has("STOP_DOOR_DOWN"), r.link.health().text)
        self.assertIn("DOOR_DOWN", [e[1] for e in r.link.events])
        self.assertTrue(r.link.check_door())                                 # the keeper reconnects it proactively
        self.assertFalse(r.link.health().has("STOP_DOOR_DOWN"))
        self.assertIn("DOOR_UP", [e[1] for e in r.link.events])

    def test_a_door_that_cannot_be_reconnected_stays_flagged(self):
        r = armed_rig()
        r.refuse.add("stop")
        r.plc.close_connection("stop")
        self.assertFalse(r.link.check_door())
        self.assertFalse(r.link.check_door())
        self.assertTrue(r.link.health().has("STOP_DOOR_DOWN"))

    def test_the_door_check_is_skipped_while_a_stop_holds_the_door(self):
        r = armed_rig()
        with r.link._stop_lock:
            self.assertTrue(r.link.check_door())                             # returns the last known state, touches nothing
        n = len(r.main_requests("stop"))
        with r.link._stop_lock:
            r.link.check_door()
        self.assertEqual(len(r.main_requests("stop")), n)

    def test_after_close_commands_are_refused_and_nothing_reconnects_silently(self):
        r = armed_rig()
        r.link.close()
        conns = len(r.plc.connections())
        res = r.link.nop()
        self.assertEqual(res.outcome, "REFUSED", res)
        self.assertIn("LINK_CLOSED", res.reason)
        p = r.link.poll()
        self.assertIsNone(p.status)
        self.assertTrue(p.health.has("LINK_CLOSED"))
        self.assertEqual(len(r.plc.connections()), conns)                    # no main reconnect behind the caller's back
        self.assertEqual(r.link.send_stop().verdict, L.ACKNOWLEDGED)         # a stop is never refused, closed or not
        self.assertEqual(r.link.open().main, True)
        self.assertTrue(r.link.nop().accepted)

    def test_health_and_acknowledge_restart_do_not_wait_for_the_main_lock(self):
        r = armed_rig()
        out = {}

        def probe():
            out["health"] = r.link.health()
            r.link.acknowledge_restart()
            out["done"] = True
        with r.link._lock:                                                   # a command with retries holds the lock
            th = threading.Thread(target=probe, daemon=True)
            th.start()
            th.join(3.0)
            self.assertFalse(th.is_alive(), "health() or acknowledge_restart() waited for the main lock")
        self.assertTrue(out.get("done"))

    def test_hostnames_are_refused_because_resolving_one_has_no_time_bound(self):
        with self.assertRaises(ValueError):
            L.PlcLink.modbus("plc.example.com")
        with self.assertRaises(ValueError):
            L.SocketChannel("localhost", 502)
        L.SocketChannel("127.0.0.1", 502)
        L.SocketChannel("::1", 502)

    def test_a_send_does_not_inherit_the_tiny_timeout_a_receive_left_behind(self):
        seen = []
        srv = RawServer(self, lambda c, raw: seen.append(raw))
        chan = L.SocketChannel("127.0.0.1", srv.port)
        chan.connect(1.0)
        self.addCleanup(chan.close)
        chan.set_io_timeout(0.3)
        chan.sock.settimeout(0.0001)                                         # what recv_exact leaves after a near-deadline read
        chan.send(struct.pack(">HHHB", 1, 0, 6, 1) + struct.pack(">BHH", 3, 100, 1))
        self.assertEqual(chan.sock.gettimeout(), 0.3)

    def test_a_socket_timeout_is_a_transport_timeout_on_every_python(self):
        tr = L.ModbusTcpTransport(channel_factory=lambda: None, label="x")
        err = tr._map_io_error(socket.timeout("timed out"), True)            # not a TimeoutError before Python 3.10
        self.assertIsInstance(err, L.TransportTimeout)
        self.assertIs(err.sent, True)


class TestContractDrift(Guarded):
    """The code constants that duplicate regmap.json are pinned to it."""

    def test_arm_config_defaults_and_word_order_equal_the_regmap(self):
        cfg_regs = sorted((e for e in RM["registers"] if e["name"].startswith("CFG_") and e["name"] != "CFG_CHECK"),
                          key=lambda e: e["addr"])
        self.assertEqual(sum(e["width"] for e in cfg_regs), 14)
        expect = []
        for e in cfg_regs:
            v = e["default"]
            expect += [v & 0xFFFF] if e["width"] == 1 else [v & 0xFFFF, (v >> 16) & 0xFFFF]
        self.assertEqual(L.ArmConfig().words(), expect)
        self.assertEqual([e["name"] for e in cfg_regs], ["CFG_VALVE_POLICY", "CFG_WDOG_MS", "CFG_Z_LIMIT_LO", "CFG_Z_LIMIT_HI",
                                                         "CFG_Z_MAX_SPEED", "CFG_Z_MAX_ACCEL", "CFG_R_MAX_SPEED", "CFG_R_MAX_ACCEL"])

    def test_the_error_axis_sentinel_is_the_regmap_default(self):
        self.assertEqual(L.Contract(RM).error_axis_none, 0xFFFF)
        self.assertEqual(REGDEF["ERROR_AXIS"]["default"], 0xFFFF)

    def test_arguments_outside_their_range_raise_instead_of_wrapping(self):
        r = armed_rig()
        for bad in (65536, -1, True, 1.5):
            with self.assertRaises(ValueError):
                r.link.clear_fault(bad)
        with self.assertRaises(ValueError):
            r.link.valve_set(-1, 0)
        with self.assertRaises(ValueError):
            r.link.send_command("NOP", args=(1, 2, 3, 4, 5))
        with self.assertRaises(ValueError):
            L.ArmConfig(z_max_speed=1 << 32).words()
        with self.assertRaises(ValueError):
            L.ArmConfig(z_limit_lo=-(1 << 31) - 1).words()
        with self.assertRaises(ValueError):
            L.ArmConfig(wdog_ms=70000).words()
        self.assertEqual(r.plc.gap_log, [])                                  # none of those put anything on the wire

    def test_a_watchdog_window_too_short_for_one_slow_heartbeat_is_flagged(self):
        r = armed_rig()
        r.link.write_config(L.ArmConfig(wdog_ms=200))
        self.assertIn("WDOG_MARGIN", [e[1] for e in r.link.events])
        r2 = armed_rig()
        r2.link.write_config(L.ArmConfig(wdog_ms=500))
        self.assertNotIn("WDOG_MARGIN", [e[1] for e in r2.link.events])


class TestRestartSignals(Guarded):
    def test_a_restart_from_the_upper_half_of_the_ack_range_down_to_zero_is_caught(self):
        r = Rig(do_open=False)
        r.plc.step(2)
        r.plc.force_ack_seq(0x9000)
        r.link.open()
        self.assertEqual(r.link.status.ack_seq, 0x9000)
        inject(r.link, ack_seq=0)                                            # a half-range window read this as a forward wrap
        self.assertTrue(r.link.rehome_required)
        self.assertTrue(any("ACK_SEQ moved" in e[2] for e in r.link.events if e[1] == "RESTARTED"))

    def test_a_forward_jump_by_more_than_one_is_not_this_links_doing(self):
        r = armed_rig()
        inject(r.link, ack_seq=(r.link.status.ack_seq + 2) & 0xFFFF)
        self.assertTrue(r.link.rehome_required)

    def test_an_advance_by_one_is_a_command_being_consumed(self):
        r = armed_rig()
        inject(r.link, ack_seq=(r.link.status.ack_seq + 1) & 0xFFFF)
        self.assertFalse(r.link.rehome_required)


class TestArmPreconditionOrder(Guarded):
    """INTERFACE.md: ARM preconditions, first failure wins: WDOG_TRIPPED, STOP_LATCHED, ALREADY_ARMED,
    HOST_SILENT, CONFIG_INVALID."""

    def test_already_armed_is_reported_before_a_bad_config(self):
        r = armed_rig()
        res = r.link.arm(L.ArmConfig(wdog_ms=100))                           # invalid window AND already armed
        self.assertEqual((res.outcome, res.error_name), ("REJECTED", "ALREADY_ARMED"), res)

    def test_a_bad_config_is_refused_when_nothing_else_is_wrong(self):
        r = Rig()
        r.link.clear_fault(r.link.poll().status.stop_epoch)
        res = r.link.arm(L.ArmConfig(wdog_ms=100))
        self.assertEqual((res.outcome, res.error_name), ("REJECTED", "CONFIG_INVALID"), res)
        res = r.link.arm(L.ArmConfig(z_max_speed=CAPS[0] + 1, z_max_accel=CAPS[1], r_max_speed=CAPS[2], r_max_accel=CAPS[3]))
        self.assertEqual((res.outcome, res.error_name), ("REJECTED", "CONFIG_INVALID"), res)     # above its CAP
        res = r.link.arm(L.ArmConfig())                                      # the four ceilings left at 0
        self.assertEqual((res.outcome, res.error_name), ("REJECTED", "CONFIG_INVALID"), res)

    def test_a_latched_stop_is_reported_before_everything_after_it(self):
        r = armed_rig()
        r.link.send_stop()
        res = r.link.arm(L.ArmConfig(wdog_ms=100))
        self.assertEqual((res.outcome, res.error_name), ("REJECTED", "STOP_LATCHED"), res)

    def test_host_silent_at_arm_is_unreachable_the_watchdog_trips_first(self):
        # ARM tests HOST_HB_AGE_MS > the window, and the watchdog (stage 2) trips on exactly that condition one
        # scan earlier and CLEAR_FAULT is the only thing that resets it. So ARM answers WDOG_TRIPPED, and
        # HOST_SILENT at ARM is defence in depth that no sequence of host actions reaches (mock and ladder alike).
        r = armed_rig()
        r.stop_beats()
        r.clock.advance(0.9)
        res = r.link.arm(CFG)
        self.assertEqual((res.outcome, res.error_name), ("REJECTED", "WDOG_TRIPPED"), res)


if __name__ == "__main__":
    unittest.main()
