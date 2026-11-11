#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Offline tests for plc_probe.py.

STATUS: NOT RUN ON THE TARGET. Every server below is a LOCAL LOOPBACK MOCK written from the same
documents the tool was written from. A mock says nothing about the real board. A test passing here
means "the tool does what its author intended against a model", not "the board will answer".
CLONE-DEPENDENT: every mock reply layout (1E especially, which is UNVERIFIED) is the author's model.

Run:  cd <worktree> && python3 -I -m unittest discover -s head-plc/tools -p 'test_*.py' -v
"""
import ast
import contextlib
import io
import json
import math
import os
import re
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
HOST = os.path.normpath(os.path.join(HERE, os.pardir, "host"))
sys.path.insert(0, HERE)
if HOST not in sys.path:
    sys.path.insert(0, HOST)
import loopback_only  # noqa: E402,F401 (the import keeps this process on loopback: net_guard, regression review rank 40)
import plc_probe  # noqa: E402

PROBE_PATH = os.path.join(HERE, "plc_probe.py")
README_PATH = os.path.join(HERE, "PROBE-README.md")
FAST = ["--timeout", "0.25", "--connect-timeout", "0.5", "--settle", "0.01", "--idle-gap", "0.05"]
# INFERRED, not run on Windows: Windows retries a connect to an unlistened loopback port for about 2 s before it
# reports refusal, so with these short connect timeouts the outcome there is a timeout. On a real direct cable the
# PLC answers with a reset and the tool reports refused; only the loopback test needs this allowance.
REFUSED_OUTCOMES = ("refused", "timeout") if sys.platform == "win32" else ("refused",)
CONNECT_REFUSED_STATES = ("connect_refused", "connect_timeout") if sys.platform == "win32" else ("connect_refused",)
PERSIAN = re.compile("[" + chr(0x0600) + "-" + chr(0x06FF) + "]")
EM_DASH, EN_DASH = chr(0x2014), chr(0x2013)
ARABIC_YEH, ARABIC_KAF = chr(0x064A), chr(0x0643)


# ============================================================================================
# An independent decoder of outgoing requests (does not use any plc_probe code)
# ============================================================================================

READ_OPCODES = {"modbus": {1, 2, 3, 4}, "1e-bin": {0, 1}, "1e-ascii": {0, 1}, "3e": {(0x0401, 0), (0x0401, 1)}}


def decode_request(raw):
    """Return (protocol, opcode) for a request frame, or None. Checks the layouts in a fixed order."""
    if len(raw) >= 8 and raw[2:4] == b"\x00\x00" and struct.unpack(">H", raw[4:6])[0] == len(raw) - 6:
        return "modbus", raw[7]
    if len(raw) >= 21 and raw[:2] == b"\x50\x00":
        return "3e", struct.unpack("<HH", raw[11:15])
    if len(raw) in (22, 24) and re.fullmatch(rb"[0-9A-F]+", raw):
        return "1e-ascii", int(raw[:2], 16)
    if len(raw) in (11, 12) and raw[1] == 0xFF:
        return "1e-bin", raw[0]
    return None


def is_read_only_raw(raw):
    d = decode_request(raw)
    return d is not None and d[1] in READ_OPCODES[d[0]]


@contextlib.contextmanager
def tap_frames():
    """Record every frame the tool sends, at its single send function."""
    sent = []
    real = plc_probe.send_checked

    def tapped(sock, frame):
        sent.append((frame.protocol, frame.data))
        return real(sock, frame)

    plc_probe.send_checked = tapped
    try:
        yield sent
    finally:
        plc_probe.send_checked = real


# ============================================================================================
# Loopback mock servers
# ============================================================================================


def recv_exact(c, n):
    buf = b""
    while len(buf) < n:
        chunk = c.recv(n - len(buf))
        if not chunk:
            raise EOFError
        buf += chunk
    return buf


class MockServer:
    """Threaded loopback TCP server. handler(server, conn) runs once per admitted connection."""

    def __init__(self, handler, **attrs):
        self.handler = handler
        self.lsock = socket.socket()
        if sys.platform != "win32":                      # on Windows SO_REUSEADDR lets two sockets bind one port
            self.lsock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.lsock.bind(("127.0.0.1", 0))
        self.lsock.listen(32)
        self.port = self.lsock.getsockname()[1]
        self.requests = []
        self.accepted = 0
        self.active = []
        self.lock = threading.Lock()
        self.alive = True
        self.__dict__.update(attrs)
        threading.Thread(target=self._loop, daemon=True).start()

    def _loop(self):
        while self.alive:
            try:
                c, _ = self.lsock.accept()
            except OSError:
                return
            with self.lock:
                self.accepted += 1
            if not self.admit(c):
                continue
            threading.Thread(target=self._serve, args=(c,), daemon=True).start()

    def admit(self, c):
        with self.lock:
            self.active.append(c)
        return True

    def _serve(self, c):
        try:
            self.handler(self, c)
        except (EOFError, OSError):
            pass
        finally:
            with self.lock:
                if c in self.active:
                    self.active.remove(c)
            try:
                c.close()
            except OSError:
                pass

    def record(self, protocol, opcode):
        with self.lock:
            self.requests.append((protocol, opcode))

    def close(self):
        self.alive = False
        for c in list(self.active):
            try:
                c.shutdown(socket.SHUT_RDWR)
                c.close()
            except OSError:
                pass
        try:
            self.lsock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        self.lsock.close()


class LimitedServer(MockServer):
    """Admits at most `limit` live connections. policy 'refuse' accepts then closes the newcomer; 'evict' closes the oldest."""

    def admit(self, c):
        with self.lock:
            if len(self.active) >= self.limit:
                if self.policy == "refuse":
                    c.close()
                    return False
                oldest = self.active.pop(0)
                try:
                    oldest.shutdown(socket.SHUT_RDWR)
                    oldest.close()
                except OSError:
                    pass
            self.active.append(c)
        return True


def mb_reply(pdu):
    fc = pdu[0]
    addr, qty = struct.unpack(">HH", pdu[1:5])
    if fc in (3, 4):
        return bytes([fc, 2 * qty]) + b"".join(struct.pack(">H", (0x1234 + addr + i) & 0xFFFF) for i in range(qty))
    if fc in (1, 2):
        n = (qty + 7) // 8
        return bytes([fc, n]) + bytes([0xA5] * n)
    return bytes([fc | 0x80, 1])


def modbus_handler(srv, c):
    while True:
        tid, pid, ln, unit = struct.unpack(">HHHB", recv_exact(c, 7))
        if pid != 0 or ln < 2 or ln > 254:
            return
        pdu = recv_exact(c, ln - 1)
        srv.record("modbus", pdu[0])
        if unit not in getattr(srv, "units", (0, 1, 255)):
            continue
        wait = getattr(srv, "before_reply", None)
        if wait:
            wait()
        out = mb_reply(pdu)
        c.sendall(struct.pack(">HHHB", tid, 0, len(out) + 1, unit) + out)


def scripted_reply_handler(srv, c):
    """Reads Modbus TCP requests and sends exactly the bytes srv.script(tid, unit, pdu) returns, then keeps the connection
    open (so a reader that waits for more bytes is held up by its own timers, not by a close)."""
    while True:
        tid, pid, ln, unit = struct.unpack(">HHHB", recv_exact(c, 7))
        if pid != 0 or ln < 2 or ln > 254:
            return
        pdu = recv_exact(c, ln - 1)
        srv.record("modbus", pdu[0])
        c.sendall(srv.script(tid, unit, pdu))


def request_derived_length(pdu):
    """The MBAP length field the V8.8 source puts in its replies, computed from the request (SOURCE tcp_demo.c:61-86, a model
    of a third-party family, not of this board): reads of bits 3 + ceil(qty/8), reads of words 3 + 2*qty, else 6."""
    qty = struct.unpack(">H", pdu[3:5])[0]
    if pdu[0] in (1, 2):
        return 3 + (qty + 7) // 8
    if pdu[0] in (3, 4):
        return 3 + qty * 2
    return 6


def quirky_exception(length=None, code=2):
    """script for scripted_reply_handler: a nine-byte exception reply whose MBAP length field is NOT 3 (computed from the
    request unless `length` is given), although only three bytes follow it."""
    def script(tid, unit, pdu):
        return struct.pack(">HHHBBB", tid, 0, request_derived_length(pdu) if length is None else length, unit, pdu[0] | 0x80, code)
    return script


def mc1e_handler(srv, c):
    """srv.trailer decides whether a request is 11 (False) or 12 (True) bytes; ASCII 22 or 24 characters."""
    while True:
        first = recv_exact(c, 1)
        if first == b"0":
            raw = first + recv_exact(c, 22 + (2 if srv.trailer else 0) - 1)
            text = raw.decode("ascii", "replace")
            if text[2:4] != "FF":
                return
            sub, pts = int(text[:2], 16), int(text[20:22], 16)
            srv.record("1e-ascii", sub)
            body = "".join("%04X" % (0xBEE0 + i) for i in range(pts)) if sub == 1 else "1" * pts
            c.sendall(("%02X00" % (sub | 0x80) + body).encode("ascii"))
        else:
            raw = first + recv_exact(c, 11 + (1 if srv.trailer else 0) - 1)
            if raw[1] != 0xFF:
                return
            sub, pts = raw[0], raw[10]
            srv.record("1e-bin", sub)
            body = b"".join(struct.pack("<H", 0xBEE0 + i) for i in range(pts)) if sub == 1 else bytes([0x10] * ((pts + 1) // 2))
            c.sendall(bytes([sub | 0x80, 0]) + body)


def mc3e_reply(frame):
    h, body = frame[:9], frame[9:]
    cmd, sub = struct.unpack("<HH", body[2:6])
    pts = struct.unpack("<H", body[10:12])[0]
    if (cmd, sub) == (0x0401, 0):
        end, data = 0, b"".join(struct.pack("<H", 0xBEE0 + i) for i in range(pts))
    elif (cmd, sub) == (0x0401, 1):
        end, data = 0, bytes([0x10] * ((pts + 1) // 2))
    else:
        end, data = 0xC059, b""
    return b"\xD0\x00" + h[2:7] + struct.pack("<H", 2 + len(data)) + struct.pack("<H", end) + data, (cmd, sub)


def mc3e_handler(srv, c):
    while True:
        h = recv_exact(c, 9)
        if h[:2] != b"\x50\x00":
            return
        body = recv_exact(c, struct.unpack("<H", h[7:9])[0])
        out, op = mc3e_reply(h + body)
        srv.record("3e", op)
        c.sendall(out)


def close_immediately(srv, c):
    return


def never_answers(srv, c):
    while c.recv(4096):
        pass


def reset_on_first_data(srv, c):
    if not c.recv(4096):
        return
    c.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    c.close()


def kill_listener_on_first_data(srv, c):
    if not c.recv(4096):
        return
    srv.lsock.shutdown(socket.SHUT_RDWR)


def banner_then_modbus(srv, c):
    c.sendall(b"HELLO\r\n")
    modbus_handler(srv, c)


def idle_kill_modbus(srv, c):
    """Answers Modbus for 0.3 s after accept, then drops the connection (an idle or lifetime limit)."""
    t_end = time.monotonic() + 0.3
    c.settimeout(0.05)
    while time.monotonic() < t_end:
        try:
            hdr = c.recv(7)
        except socket.timeout:
            continue
        if len(hdr) < 7:
            return
        tid, _pid, ln, unit = struct.unpack(">HHHB", hdr)
        pdu = recv_exact(c, ln - 1)
        out = mb_reply(pdu)
        c.sendall(struct.pack(">HHHB", tid, 0, len(out) + 1, unit) + out)


def scan_wait(period):
    def wait():
        t = time.monotonic()
        time.sleep(max(0.0, (math.floor(t / period) + 1) * period - t))
    return wait


class UdpMock:
    def __init__(self, answer_modbus=True, answer_3e=False):
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.settimeout(0.05)
        self.port = self.sock.getsockname()[1]
        self.received = []
        self.answer_modbus, self.answer_3e = answer_modbus, answer_3e
        self.alive = True
        threading.Thread(target=self._loop, daemon=True).start()

    def _loop(self):
        while self.alive:
            try:
                data, addr = self.sock.recvfrom(65535)
            except socket.timeout:
                continue
            except OSError:
                return
            self.received.append(data)
            d = decode_request(data)
            if d and d[0] == "modbus" and self.answer_modbus:
                out = mb_reply(data[7:])
                self.sock.sendto(struct.pack(">HHHB", struct.unpack(">H", data[:2])[0], 0, len(out) + 1, data[6]) + out, addr)
            elif d and d[0] == "3e" and self.answer_3e:
                self.sock.sendto(mc3e_reply(data)[0], addr)

    def close(self):
        self.alive = False
        time.sleep(0.07)
        self.sock.close()


def free_tcp_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def free_udp_port():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


# ============================================================================================
# Test base
# ============================================================================================


class ProbeCase(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = self._tmp.name
        self.addCleanup(self._tmp.cleanup)
        self._n = 0

    def serve(self, handler, cls=MockServer, **attrs):
        srv = cls(handler, **attrs)
        self.addCleanup(srv.close)
        return srv

    def run_probe(self, mode, args, confirm=True, host="127.0.0.1", fast=True, log=None):
        self._n += 1
        log = log or os.path.join(self.tmp, "log%d.json" % self._n)
        argv = [mode, "--host", host, "--log", log] + (FAST if fast else []) + list(args)
        if confirm:
            argv.append("--confirm-all-disconnected")
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = plc_probe.main(argv)
        doc = None
        if os.path.exists(log):
            with open(log, encoding="utf-8") as f:
                doc = json.load(f)
        return code, doc, out.getvalue(), err.getvalue()

    def discover(self, port, extra=()):
        return self.run_probe("discover", ["--no-default-ports", "--ports", str(port)] + list(extra))


# ============================================================================================
# 1. Frame layouts against the documents (these compare with hand-typed copies: they show consistency
#    with the cited fragments, NOT that the 1E layout is right)
# ============================================================================================


class TestFrames(unittest.TestCase):
    def test_modbus_pdu_example(self):
        self.assertEqual(plc_probe.build_modbus_read("holding_registers", 100, 5, 1, 1), bytes.fromhex("0001 0000 0006 01 03 0064 0005"))

    def test_modbus_catalogue_frames(self):
        f = plc_probe.make_frame("modbus-fc03-d0-u255", 7)
        self.assertEqual(f.data, bytes.fromhex("0007 0000 0006 FF 03 0000 0001"))
        f = plc_probe.make_frame("modbus-fc01-m0x8-u0", 9)
        self.assertEqual(f.data, bytes.fromhex("0009 0000 0006 00 01 0000 0008"))

    def test_3e_manual_example_body(self):
        # SLMP manual read example: M100 x8 in bit units. Body 01 04 01 00 64 00 00 90 08 00, length 0C 00.
        f = plc_probe.build_mc3e_read("bit", "M", 100, 8)
        self.assertEqual(f[7:9], b"\x0C\x00")
        self.assertEqual(f[9:11], b"\x10\x00")
        self.assertEqual(f[11:], bytes.fromhex("0104 0100 640000 90 0800"))

    def test_3e_full_word_read(self):
        self.assertEqual(plc_probe.make_frame("mc3e-bin-word-d0").data,
                         bytes.fromhex("50 00 00 FF FF 03 00 0C 00 10 00 01 04 00 00 00 00 00 A8 01 00"))

    def test_1e_binary_matches_manual_text_fragment(self):
        # Fragment: M100 x12 bits -> 00 FF 0A00 64000000 204D 0C. This is the no-trailer variant.
        self.assertEqual(plc_probe.build_mc1e_read("bit", "M", 100, 12), bytes.fromhex("00 FF 0A00 64000000 204D 0C"))
        self.assertEqual(plc_probe.build_mc1e_read("word", "D", 100, 2), bytes.fromhex("01 FF 0A00 64000000 2044 02"))

    def test_1e_trailer_variant_is_one_extra_zero_byte(self):
        a = plc_probe.build_mc1e_read("word", "D", 0, 1, trailer=False)
        b = plc_probe.build_mc1e_read("word", "D", 0, 1, trailer=True)
        self.assertEqual((len(a), len(b), b[:-1], b[-1]), (11, 12, a, 0))

    def test_1e_ascii_forms(self):
        self.assertEqual(plc_probe.build_mc1e_read("word", "D", 0, 1, ascii_mode=True), b"01FF000A00000000442001")
        self.assertEqual(plc_probe.build_mc1e_read("bit", "M", 0, 8, ascii_mode=True, trailer=True), b"00FF000A000000004D200800")

    def test_every_layout_carries_its_status(self):
        st = plc_probe.LAYOUT_STATUS
        self.assertIn("UNVERIFIED", st["mc1e-bin"]["status"])
        self.assertIn("UNVERIFIED", st["mc1e-ascii"]["status"])
        self.assertIn("trailing 00", st["mc1e-bin"]["status"])
        self.assertIn("CONFIRMED", st["mc3e-bin"]["status"])
        self.assertIn("GUESS", st["modbus"]["status"])
        for name, spec in plc_probe.FRAME_SPECS.items():
            self.assertIn(spec["protocol"], st, name)

    def test_discover_order_covers_both_trailer_variants_labelled(self):
        o = plc_probe.DISCOVER_ORDER
        self.assertEqual(len(o), 15)
        for t in ("bin", "ascii"):
            for k in ("word-d0", "bit-m0x8"):
                self.assertIn("mc1e-%s-%s-trailer" % (t, k), o)
                self.assertIn("mc1e-%s-%s-notrailer" % (t, k), o)
        self.assertEqual({plc_probe.FRAME_SPECS[n]["variant"] for n in o if n.startswith("mc1e")}, {"trailer", "notrailer"})
        for u in (1, 0, 255):
            self.assertIn("modbus-fc03-d0-u%d" % u, o)
            self.assertIn("modbus-fc01-m0x8-u%d" % u, o)
        self.assertIn("mc3e-bin-word-d0", o)

    def test_only_d_and_m_at_address_zero_in_the_catalogue(self):
        for name in plc_probe.FRAME_SPECS:
            f = plc_probe.make_frame(name, 1)
            if f.protocol == "modbus":
                self.assertEqual(struct.unpack(">H", f.data[8:10])[0], 0, name)
            elif f.protocol == "mc1e-bin":
                self.assertEqual((f.data[4:8], chr(f.data[9])), (b"\x00" * 4, "D" if "word" in name else "M"), name)
            elif f.protocol == "mc1e-ascii":
                self.assertEqual(f.data[8:16], b"00000000", name)
                self.assertIn(f.data[16:20], (b"4420", b"4D20"), name)
            else:
                self.assertEqual(f.data[15:18], b"\x00\x00\x00", name)
                self.assertIn(f.data[18], (0xA8, 0x90), name)

    def test_builders_refuse_x_y_and_out_of_range(self):
        for dev in ("X", "Y", "S", "R"):
            with self.assertRaises(ValueError):
                plc_probe.build_mc1e_read("word", dev, 0, 1)
            with self.assertRaises(ValueError):
                plc_probe.build_mc3e_read("word", dev, 0, 1)
        for bad_kind in ("write", "coil_set", "run", ""):
            with self.assertRaises(ValueError):
                plc_probe.build_modbus_read(bad_kind, 0, 1, 1, 1)
            with self.assertRaises(ValueError):
                plc_probe.build_mc1e_read(bad_kind, "D", 0, 1)
            with self.assertRaises(ValueError):
                plc_probe.build_mc3e_read(bad_kind, "D", 0, 1)
        for bad in (0, plc_probe.MAX_POINTS + 1, -1, True):
            with self.assertRaises(ValueError):
                plc_probe.build_modbus_read("holding_registers", 0, bad, 1, 1)
            with self.assertRaises(ValueError):
                plc_probe.build_mc1e_read("word", "D", 0, bad)
        with self.assertRaises(ValueError):
            plc_probe.build_modbus_read("holding_registers", 70000, 1, 1, 1)
        with self.assertRaises(ValueError):
            plc_probe.build_modbus_read("holding_registers", 0, 1, 256, 1)


# ============================================================================================
# 2. Read-only by construction
# ============================================================================================


def all_buildable_frames():
    """Every frame the tool can build: the catalogue plus a sweep of every builder over its whole parameter domain."""
    out = []
    for name, spec in plc_probe.FRAME_SPECS.items():
        for tid in (1, 255, 65535):
            out.append((spec["protocol"], plc_probe.make_frame(name, tid).data))
    for kind in ("coils", "discrete_inputs", "holding_registers", "input_registers"):
        for addr in (0, 1, 100, 65535):
            for qty in (1, 2, 8, 32):
                for unit in (0, 1, 247, 255):
                    for tid in (0, 1, 65535):
                        out.append(("modbus", plc_probe.build_modbus_read(kind, addr, qty, unit, tid)))
    for kind in ("word", "bit"):
        for dev in ("D", "M"):
            for head in (0, 1, 100, 65535):
                for pts in (1, 2, 8, 32):
                    for ascii_mode in (False, True):
                        for trailer in (False, True):
                            for timer in (0, 10, 65535):
                                out.append(("mc1e-ascii" if ascii_mode else "mc1e-bin",
                                            plc_probe.build_mc1e_read(kind, dev, head, pts, ascii_mode, trailer, timer)))
                for timer in (1, 16, 65535):
                    out.append(("mc3e-bin", plc_probe.build_mc3e_read(kind, dev, head, 1 + (head % 8), timer)))
    return out


class TestReadOnlyScan(unittest.TestCase):
    def test_every_buildable_frame_is_a_read(self):
        frames = all_buildable_frames()
        self.assertGreater(len(frames), 1500)
        seen = {}
        for proto, data in frames:
            d = decode_request(data)                       # independent decoder
            self.assertIsNotNone(d, (proto, data.hex()))
            self.assertIn(d[1], READ_OPCODES[d[0]], (proto, data.hex()))
            seen.setdefault(d[0], set()).add(d[1])
            plc_probe.check_read_only(proto, data)         # the tool's own guard agrees
        self.assertEqual(seen, {"modbus": {1, 2, 3, 4}, "1e-bin": {0, 1}, "1e-ascii": {0, 1}, "3e": {(0x0401, 0), (0x0401, 1)}})

    def test_guard_refuses_hand_made_state_changing_frames(self):
        bad = {
            "modbus FC05": ("modbus", struct.pack(">HHHBBHH", 1, 0, 6, 1, 5, 0, 0xFF00)),
            "modbus FC06": ("modbus", struct.pack(">HHHBBHH", 1, 0, 6, 1, 6, 0, 1)),
            "modbus FC0F": ("modbus", struct.pack(">HHHBBHHB", 1, 0, 8, 1, 15, 0, 1, 1) + b"\x01"),
            "modbus FC10": ("modbus", struct.pack(">HHHBBHHB", 1, 0, 9, 1, 16, 0, 1, 2) + b"\x00\x01"),
            "modbus FC00": ("modbus", struct.pack(">HHHBBHH", 1, 0, 6, 1, 0, 0, 1)),
            "modbus FC17": ("modbus", struct.pack(">HHHBBHH", 1, 0, 6, 1, 23, 0, 1)),
            "1E sub 02": ("mc1e-bin", bytes.fromhex("02 FF 0A00 00000000 2044 01")),
            "1E sub 03": ("mc1e-bin", bytes.fromhex("03 FF 0A00 00000000 2044 01")),
            "1E sub 13": ("mc1e-bin", bytes.fromhex("13 FF 0A00 00000000 2044 01")),
            "1E sub 14": ("mc1e-bin", bytes.fromhex("14 FF 0A00 00000000 2044 01")),
            "1E X device": ("mc1e-bin", bytes.fromhex("01 FF 0A00 00000000 2058 01")),
            "1E Y device": ("mc1e-bin", bytes.fromhex("01 FF 0A00 00000000 2059 01")),
            "1E bad trailer": ("mc1e-bin", bytes.fromhex("01 FF 0A00 00000000 2044 01 05")),
            "1E ascii sub 03": ("mc1e-ascii", b"03FF000A00000000442001"),
            "1E ascii sub 14": ("mc1e-ascii", b"14FF000A00000000442001"),
            "1E ascii Y": ("mc1e-ascii", b"01FF000A00000000592001"),
            "3E 1401 words": ("mc3e-bin", bytes.fromhex("50 00 00 FF FF 03 00 0C 00 10 00 01 14 00 00 00 00 00 A8 01 00")),
            "3E 1401 bits": ("mc3e-bin", bytes.fromhex("50 00 00 FF FF 03 00 0C 00 10 00 01 14 01 00 00 00 00 90 01 00")),
            "3E 1001 run": ("mc3e-bin", bytes.fromhex("50 00 00 FF FF 03 00 0C 00 10 00 01 10 00 00 00 00 00 A8 01 00")),
            "3E 1002 stop": ("mc3e-bin", bytes.fromhex("50 00 00 FF FF 03 00 0C 00 10 00 02 10 00 00 00 00 00 A8 01 00")),
            "3E X device": ("mc3e-bin", bytes.fromhex("50 00 00 FF FF 03 00 0C 00 10 00 01 04 00 00 00 00 00 9C 01 00")),
            "3E Y device": ("mc3e-bin", bytes.fromhex("50 00 00 FF FF 03 00 0C 00 10 00 01 04 00 00 00 00 00 9D 01 00")),
            "unknown protocol": ("telnet", b"x"),
        }
        self.assertGreaterEqual(len(bad), 20)
        for label, (proto, data) in bad.items():
            with self.assertRaises(plc_probe.ReadOnlyViolation, msg=label):
                plc_probe.check_read_only(proto, data)

    def test_send_checked_refuses_a_forged_frame_before_touching_the_socket(self):
        class Boom:
            def sendall(self, data):
                raise AssertionError("socket must not be touched")
        real = plc_probe.make_frame("modbus-fc03-d0-u1", 1)
        forged = plc_probe.Frame(real.name, real.protocol, real.desc, real.variant,
                                 struct.pack(">HHHBBHH", 1, 0, 6, 1, 6, 0, 1), 1, real.rkind, 1, 3)
        with self.assertRaises(plc_probe.ReadOnlyViolation):
            plc_probe.send_checked(Boom(), forged)

    def test_module_tables_hold_only_read_opcodes(self):
        self.assertEqual(plc_probe.READ_ONLY_MODBUS_FC, frozenset({1, 2, 3, 4}))
        self.assertEqual(set(plc_probe._MODBUS_READ_FC), {"coils", "discrete_inputs", "holding_registers", "input_registers"})
        self.assertEqual(plc_probe.READ_ONLY_MC1E_SUBHEADERS, frozenset({0x00, 0x01}))
        self.assertEqual(plc_probe.READ_ONLY_MC3E, frozenset({(0x0401, 0x0000), (0x0401, 0x0001)}))
        self.assertEqual(set(plc_probe._MC3E_DEVICE_CODE), {"D", "M"})
        self.assertEqual(set(plc_probe._MC1E_DEVICES), {"D", "M"})


class TestSourceScan(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with open(PROBE_PATH, encoding="utf-8") as f:
            cls.src = f.read()
        cls.tree = ast.parse(cls.src)

    def test_source_has_no_state_changing_words_anywhere(self):
        low = self.src.lower()
        for word in ("write", "remote", "force", "poke", "fc05", "fc06", "fc0f", "fc10", "fc15", "fc16", "1401"):
            self.assertNotIn(word, low, "forbidden word %r found in plc_probe.py" % word)

    def test_no_identifier_names_a_state_changing_operation(self):
        bad = re.compile(r"write|remote|force|poke|coil_set|set_coil|run_cmd|stop_cmd", re.I)
        names = set()
        for n in ast.walk(self.tree):
            if isinstance(n, (ast.FunctionDef, ast.ClassDef)):
                names.add(n.name)
            elif isinstance(n, ast.Name):
                names.add(n.id)
            elif isinstance(n, ast.Attribute):
                names.add(n.attr)
            elif isinstance(n, ast.arg):
                names.add(n.arg)
            elif isinstance(n, ast.keyword) and n.arg:
                names.add(n.arg)
        self.assertEqual([x for x in names if bad.search(x)], [])

    def test_no_state_changing_opcode_constants(self):
        ints = {n.value for n in ast.walk(self.tree) if isinstance(n, ast.Constant) and isinstance(n.value, int) and not isinstance(n.value, bool)}
        for forbidden in (0x1401, 0x1001, 0x1002, 0x1402):
            self.assertNotIn(forbidden, ints)

    def test_builders_are_the_only_frame_makers(self):
        builders = sorted(n.name for n in ast.walk(self.tree) if isinstance(n, ast.FunctionDef) and n.name.startswith("build_"))
        self.assertEqual(builders, ["build_mc1e_read", "build_mc3e_read", "build_modbus_read", "build_parser"])

    def test_one_send_call_site_and_it_is_the_checked_one(self):
        sites = []
        for fn in (n for n in ast.walk(self.tree) if isinstance(n, ast.FunctionDef)):
            for c in ast.walk(fn):
                if isinstance(c, ast.Call) and isinstance(c.func, ast.Attribute) and c.func.attr in ("send", "sendall", "sendto", "sendmsg", "sendfile"):
                    sites.append(fn.name)
        self.assertEqual(sites, ["send_checked"])

    def test_clocks_each_have_one_call_site(self):
        for call in ("time.time(", "time.perf_counter(", "time.monotonic(", "time.sleep("):
            self.assertEqual(self.src.count(call), 1, call)

    def test_header_states_status_and_clone_dependence(self):
        head = "\n".join(self.src.splitlines()[:30])
        self.assertIn("NOT RUN ON THE TARGET", head)
        self.assertIn("CLONE-DEPENDENT", head)
        self.assertIn("INTENTION", head)
        self.assertGreaterEqual(self.src.count("CLONE-DEPENDENT"), 4)

    def test_no_em_or_en_dash_in_any_deliverable(self):
        for path in (PROBE_PATH, os.path.join(HERE, "test_plc_probe.py"), README_PATH):
            with open(path, encoding="utf-8") as f:
                text = f.read()
            self.assertNotIn(EM_DASH, text, path)
            self.assertNotIn(EN_DASH, text, path)

    # sys.stdlib_module_names exists from Python 3.10. The target may run 3.8, so below that the imports are
    # compared with this hand-kept list of standard-library top-level names instead of silently skipping the check.
    STDLIB_FALLBACK = frozenset("""__future__ abc argparse array ast asyncio base64 binascii bisect builtins bz2 calendar cmath codecs
        collections concurrent configparser contextlib copy csv ctypes dataclasses datetime decimal difflib enum errno
        faulthandler fnmatch fractions functools gc getpass glob gzip hashlib heapq hmac html http importlib inspect io
        ipaddress itertools json keyword linecache locale logging lzma math mimetypes multiprocessing numbers operator
        os pathlib pickle platform pprint queue random re secrets select selectors shlex shutil signal socket
        statistics string struct subprocess sys tempfile textwrap threading time timeit traceback types typing unittest
        urllib uuid warnings weakref zipfile zlib""".split())

    def test_stdlib_only(self):
        mods = set()
        for n in ast.walk(self.tree):
            if isinstance(n, ast.Import):
                mods.update(a.name.split(".")[0] for a in n.names)
            elif isinstance(n, ast.ImportFrom):
                mods.add((n.module or "").split(".")[0])
        stdlib = set(sys.stdlib_module_names) if hasattr(sys, "stdlib_module_names") else set(self.STDLIB_FALLBACK)
        self.assertEqual(mods - stdlib, set())
        self.assertEqual(mods - set(self.STDLIB_FALLBACK), set(), "update STDLIB_FALLBACK when a new stdlib module is imported")
        self.assertNotIn("requests", mods)


# ============================================================================================
# 3. Refusal, banner, target check
# ============================================================================================


class TestRefusalAndBanner(ProbeCase):
    def test_refuses_without_confirm_flag_in_every_mode_and_touches_no_socket(self):
        class NoSocket:
            def __init__(self, *a, **k):
                raise AssertionError("a socket was created without the confirm flag")
        real = plc_probe.socket.socket
        plc_probe.socket.socket = NoSocket
        cwd = os.getcwd()
        os.chdir(self.tmp)
        try:
            for argv in (["discover"], ["latency", "--port", "502"], ["connections", "--port", "502"], ["udp-discover"]):
                out, err = io.StringIO(), io.StringIO()
                with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                    code = plc_probe.main(argv + ["--host", "127.0.0.1"])
                self.assertEqual(code, 2, argv)
                self.assertIn("REFUSED", err.getvalue())
                self.assertIn("--confirm-all-disconnected", err.getvalue())
                self.assertIn("اجرا رد شد", err.getvalue())
                self.assertEqual(out.getvalue(), "", "no banner or progress before the flag is given")
            self.assertEqual(os.listdir(self.tmp), [], "no log file may be created on refusal")
        finally:
            os.chdir(cwd)
            plc_probe.socket.socket = real

    def test_refusal_through_the_real_command_line(self):
        r = subprocess.run([sys.executable, "-I", PROBE_PATH, "discover", "--host", "127.0.0.1"], capture_output=True, text=True, encoding="utf-8", cwd=self.tmp)
        self.assertEqual(r.returncode, 2)
        self.assertIn("REFUSED", r.stderr)
        self.assertEqual(os.listdir(self.tmp), [])

    def test_banner_says_read_only_is_an_intention_in_both_languages(self):
        code, doc, out, err = self.discover(free_tcp_port())
        self.assertEqual(code, 0)
        self.assertIn("READ-ONLY IS AN INTENTION ON UNDOCUMENTED FIRMWARE, NOT A GUARANTEE", out)
        self.assertIn("disconnected", out)
        self.assertIn("«فقط خواندن» یک قصد است، نه یک تضمین", out)
        self.assertLess(out.index("INTENTION"), out.index("[probe]"), "banner comes before any probing")
        self.assertTrue(doc["confirm_all_disconnected"])
        self.assertIn("intention", doc["read_only_note"])

    def test_target_must_be_a_private_literal_ipv4(self):
        for ok in ("127.0.0.1", "192.168.1.18", "10.0.0.5", "172.16.3.4", "169.254.1.1"):
            self.assertEqual(plc_probe.check_target(ok), ok)
        for bad in ("8.8.8.8", "1.1.1.1", "localhost", "plc.example.com", "255.255.255.255", "0.0.0.0", "224.0.0.1", "::1", ""):
            with self.assertRaises(plc_probe.TargetRefused, msg=bad):
                plc_probe.check_target(bad)

    def test_the_machines_own_boards_are_refused_even_with_the_confirm_flag_and_no_socket_is_made(self):
        class NoSocket:
            def __init__(self, *a, **k):
                raise AssertionError("a socket was created for a machine address")
        real = plc_probe.socket.socket
        plc_probe.socket.socket = NoSocket
        try:
            for host in ("192.168.1.116", "192.168.2.116", "192.168.0.11", "192.168.1.106"):
                with self.assertRaises(plc_probe.TargetRefused, msg=host):
                    plc_probe.check_target(host)
                for mode_args in ([], ["--port", "502"]):
                    mode = "discover" if not mode_args else "latency"
                    code, doc, out, err = self.run_probe(mode, mode_args, host=host)       # --confirm-all-disconnected IS given
                    self.assertEqual(code, 3, host)
                    self.assertIsNone(doc)
                    self.assertIn("never talks to the machine's own boards", err)
                    self.assertIn("192.168.1.116", err + plc_probe.TARGET_REFUSED_FA)
                    self.assertEqual(out, "")
        finally:
            plc_probe.socket.socket = real
        self.assertIn("192.168.1.116", plc_probe.MACHINE_ADDRESSES)
        self.assertIn("192.168.2.116", plc_probe.MACHINE_ADDRESSES)
        self.assertEqual(plc_probe.check_target("192.168.1.18"), "192.168.1.18")           # the clone class's default is not a machine board

    def test_public_address_is_refused_with_no_socket(self):
        class NoSocket:
            def __init__(self, *a, **k):
                raise AssertionError("socket created")
        real = plc_probe.socket.socket
        plc_probe.socket.socket = NoSocket
        try:
            code, doc, out, err = self.run_probe("discover", [], host="8.8.8.8")
        finally:
            plc_probe.socket.socket = real
        self.assertEqual(code, 3)
        self.assertIsNone(doc)
        self.assertIn("REFUSED", err)

    def test_bad_ports_and_counts_are_usage_errors(self):
        for argv in (["discover", "--ports", "70000"], ["discover", "--ports", "abc"], ["latency", "--port", "502", "--count", "100000"],
                     ["connections", "--port", "502", "--count", "0"]):
            with self.assertRaises(SystemExit) as cm, contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
                plc_probe.main(argv + ["--host", "127.0.0.1", "--confirm-all-disconnected", "--log", os.path.join(self.tmp, "x.json")])
            self.assertEqual(cm.exception.code, 2, argv)


# ============================================================================================
# 4. discover
# ============================================================================================

DISCOVER_SECOND = "modbus-fc01-m0x8-u1"
MODBUS_NAMES = ["modbus-fc03-d0-u1", "modbus-fc01-m0x8-u1", "modbus-fc03-d0-u0", "modbus-fc01-m0x8-u0", "modbus-fc03-d0-u255", "modbus-fc01-m0x8-u255"]


class TestDiscover(ProbeCase):
    def test_modbus_server_is_recognised_and_only_reads_were_sent(self):
        srv = self.serve(modbus_handler)
        with tap_frames() as sent:
            code, doc, out, _ = self.discover(srv.port)
        self.assertEqual(code, 0)
        port = doc["result"]["ports"][str(srv.port)]
        self.assertEqual(sorted(port["evidence"]["modbus"]["valid"]), sorted(MODBUS_NAMES))
        for proto in ("mc1e-bin", "mc1e-ascii", "mc3e-bin"):
            self.assertEqual(port["evidence"][proto]["valid"], [], proto)
        p = next(q for q in port["probes"] if q["probe"] == "modbus-fc03-d0-u1")
        self.assertEqual(p["parse"]["fields"]["words"], [0x1234])
        self.assertEqual(p["request_hex"], "00 01 00 00 00 06 01 03 00 00 00 01")
        self.assertEqual(p["response_hex"], "00 01 00 00 00 05 01 03 02 12 34")
        self.assertIsNotNone(p["latency_ms"])
        self.assertIn("layout_status", p)
        self.assertEqual(len(sent), 15, "exactly the 15 spec probes")
        for proto, data in sent:
            self.assertTrue(is_read_only_raw(data), (proto, data.hex()))
        self.assertTrue(srv.requests)
        for proto, op in srv.requests:
            self.assertIn(op, READ_OPCODES[proto])
        self.assertTrue(any("unit id 0, 1, 255" in line for line in doc["summary_en"]))
        self.assertTrue(any("Modbus TCP" in line and "unit id 0, 1, 255" in line for line in doc["summary_fa"]))

    def test_modbus_server_answering_only_unit_1(self):
        srv = self.serve(modbus_handler, units=(1,))
        code, doc, *_ = self.discover(srv.port)
        port = doc["result"]["ports"][str(srv.port)]
        self.assertEqual(sorted(port["evidence"]["modbus"]["valid"]), ["modbus-fc01-m0x8-u1", "modbus-fc03-d0-u1"])
        silent = {q["probe"]: q["outcome"] for q in port["probes"]}
        self.assertEqual(silent["modbus-fc03-d0-u0"], "no_response")
        self.assertEqual(silent["modbus-fc03-d0-u255"], "no_response")

    def test_modbus_exception_is_recorded_with_its_code(self):
        def exception_handler(srv, c):
            while True:
                tid, _p, ln, unit = struct.unpack(">HHHB", recv_exact(c, 7))
                pdu = recv_exact(c, ln - 1)
                c.sendall(struct.pack(">HHHBBB", tid, 0, 3, unit, pdu[0] | 0x80, 2))
        srv = self.serve(exception_handler)
        code, doc, *_ = self.discover(srv.port)
        port = doc["result"]["ports"][str(srv.port)]
        q = next(q for q in port["probes"] if q["probe"] == "modbus-fc03-d0-u1")
        self.assertEqual(q["outcome"], "protocol_error_reply")
        self.assertEqual(q["parse"]["fields"]["exception_code"], 2)
        self.assertIn("ILLEGAL DATA ADDRESS", q["parse"]["detail"])
        self.assertEqual(len(port["evidence"]["modbus"]["protocol_error"]), 6)
        self.assertEqual(len([l for l in doc["summary_en"] if "protocol error" in l]), 1)

    def test_mc1e_server_needing_the_trailer_answers_only_that_variant(self):
        srv = self.serve(mc1e_handler, trailer=True)
        with tap_frames() as sent:
            code, doc, *_ = self.discover(srv.port)
        self.assertEqual(code, 0)
        port = doc["result"]["ports"][str(srv.port)]
        by = {q["probe"]: q for q in port["probes"]}
        for tag in ("bin", "ascii"):
            for k in ("word-d0", "bit-m0x8"):
                self.assertEqual(by["mc1e-%s-%s-trailer" % (tag, k)]["outcome"], "valid_reply", (tag, k))
                self.assertEqual(by["mc1e-%s-%s-notrailer" % (tag, k)]["outcome"], "no_response", (tag, k))
        self.assertEqual(by["mc1e-bin-word-d0-trailer"]["parse"]["fields"]["words"], [0xBEE0])
        self.assertEqual(by["mc1e-bin-word-d0-trailer"]["variant"], "trailer")
        self.assertEqual(by["mc1e-bin-word-d0-notrailer"]["variant"], "notrailer")
        self.assertEqual(sorted(port["evidence"]["mc1e-bin"]["valid"]), ["mc1e-bin-bit-m0x8-trailer", "mc1e-bin-word-d0-trailer"])
        self.assertEqual(port["evidence"]["modbus"]["valid"], [])
        valid_lines = [l for l in doc["summary_en"] if "VALID MC 1E binary" in l]
        self.assertEqual(len(valid_lines), 1, "one line per protocol and variant, not one per probe")
        self.assertIn("bit M0 and word D0", valid_lines[0])
        self.assertTrue(any("answered only the variant WITH trailing 00" in line for line in doc["summary_en"]))
        self.assertTrue(any("فقط به حالت با بایت پایانی 00 پاسخ داد" in line for line in doc["summary_fa"]))
        self.assertTrue(any("MC 1E binary WITH trailing 00" in line for line in doc["summary_en"]))
        self.assertTrue(any("MC 1E binary با بایت پایانی 00" in line for line in doc["summary_fa"]))
        self.assertTrue(all(is_read_only_raw(d) for _p, d in sent))

    def test_mc1e_server_needing_no_trailer_answers_both_variants(self):
        srv = self.serve(mc1e_handler, trailer=False)
        code, doc, *_ = self.discover(srv.port)
        ev = doc["result"]["ports"][str(srv.port)]["evidence"]
        self.assertEqual(len(ev["mc1e-bin"]["valid"]), 4)
        self.assertEqual(len(ev["mc1e-ascii"]["valid"]), 4)

    def test_mc3e_server(self):
        srv = self.serve(mc3e_handler)
        code, doc, *_ = self.discover(srv.port)
        port = doc["result"]["ports"][str(srv.port)]
        self.assertEqual(port["evidence"]["mc3e-bin"]["valid"], ["mc3e-bin-word-d0"])
        q = next(q for q in port["probes"] if q["probe"] == "mc3e-bin-word-d0")
        self.assertEqual(q["parse"]["fields"]["words"], [0xBEE0])
        self.assertEqual(q["response_hex"], "D0 00 00 FF FF 03 00 04 00 00 00 E0 BE")
        self.assertEqual(srv.requests, [("3e", (0x0401, 0))])

    def test_server_that_closes_at_once_gets_nothing_sent(self):
        srv = self.serve(close_immediately)
        with tap_frames() as sent:
            code, doc, out, _ = self.discover(srv.port)
        self.assertEqual(code, 0)
        port = doc["result"]["ports"][str(srv.port)]
        self.assertTrue(port["closed_on_connect"])
        self.assertEqual(port["probes"], [])
        self.assertEqual(sent, [])
        self.assertTrue(any("closed the connection at once" in l for l in doc["summary_en"]))
        self.assertTrue(any("ما چیزی نفرستادیم" in l for l in doc["summary_fa"]))

    def test_server_that_never_answers_is_not_trouble_and_run_ends(self):
        srv = self.serve(never_answers)
        t0 = time.monotonic()
        code, doc, *_ = self.discover(srv.port, ["--timeout", "0.1"])
        self.assertLess(time.monotonic() - t0, 15)
        self.assertEqual(code, 0)
        port = doc["result"]["ports"][str(srv.port)]
        self.assertEqual([q["outcome"] for q in port["probes"]], ["no_response"] * 15)
        self.assertEqual(port["troubles"], [])
        self.assertFalse(doc["result"]["stopped_early"])
        self.assertTrue(any("Inconclusive" in l for l in doc["summary_en"]))

    def test_reset_on_a_fresh_connection_is_recorded_but_is_not_trouble(self):
        # Many stacks answer any frame they do not parse with a reset. If that stopped discover, it would stop
        # on the first foreign-protocol probe and never reach the right one.
        srv = self.serve(reset_on_first_data)
        code, doc, *_ = self.discover(srv.port)
        self.assertEqual(code, 0)
        port = doc["result"]["ports"][str(srv.port)]
        self.assertEqual([q["outcome"] for q in port["probes"]], ["reset"] * 15)
        self.assertEqual(port["troubles"], [])
        self.assertFalse(doc["result"]["stopped_early"])

    def test_wrong_protocol_probes_get_closed_but_the_right_one_is_still_reached(self):
        # The 1E mock closes on every non-1E frame while holding unread bytes, which makes the stack send a reset.
        srv = self.serve(mc1e_handler, trailer=True)
        code, doc, *_ = self.discover(srv.port)
        self.assertEqual(code, 0)
        outcomes = {q["probe"]: q["outcome"] for q in doc["result"]["ports"][str(srv.port)]["probes"]}
        self.assertIn(outcomes["modbus-fc03-d0-u1"], ("reset", "closed_no_reply"))
        self.assertEqual(outcomes["mc1e-bin-word-d0-trailer"], "valid_reply")

    def test_board_that_stops_accepting_connections_is_trouble_and_stops_everything(self):
        bad = self.serve(kill_listener_on_first_data)
        good = self.serve(modbus_handler)
        code, doc, *_ = self.run_probe("discover", ["--no-default-ports", "--ports", "%d,%d" % (bad.port, good.port)])
        self.assertEqual(code, 3)
        r = doc["result"]
        self.assertTrue(r["stopped_early"])
        t = r["ports"][str(bad.port)]["troubles"][0]
        self.assertEqual(t["reason"], "reconnect_failed")
        self.assertEqual(t["before_probe"], DISCOVER_SECOND)
        self.assertIn(t["previous_outcome"], ("closed_no_reply", "reset"))
        self.assertEqual(len(r["ports"][str(bad.port)]["probes"]), 1)
        self.assertEqual(r["not_probed"], [good.port])
        self.assertNotIn(str(good.port), r["ports"])
        self.assertEqual(good.requests, [])
        self.assertTrue(any("no longer accepted a connection" in l for l in doc["summary_en"]))
        self.assertTrue(any("نشانه مشکل" in l for l in doc["summary_fa"]))

    def test_keep_going_overrides_the_stop_but_gives_up_after_three_failed_reconnects(self):
        bad = self.serve(kill_listener_on_first_data)
        code, doc, *_ = self.discover(bad.port, ["--keep-going"])
        self.assertEqual(code, 3)
        port = doc["result"]["ports"][str(bad.port)]
        self.assertEqual(len(port["troubles"]), 3)
        self.assertEqual(len(port["probes"]), 1)
        self.assertFalse(doc["result"]["stopped_early"])

    def test_unsolicited_banner_is_recorded_and_probing_continues(self):
        srv = self.serve(banner_then_modbus)
        code, doc, *_ = self.discover(srv.port)
        port = doc["result"]["ports"][str(srv.port)]
        self.assertEqual(port["banner"]["kind"], "bytes")
        self.assertEqual(port["banner"]["hex"], "48 45 4C 4C 4F 0D 0A")
        self.assertEqual(port["banner"]["ascii"], "HELLO..")

    def test_closed_port_is_reported_refused(self):
        p = free_tcp_port()
        code, doc, *_ = self.discover(p)
        self.assertEqual(code, 0)
        self.assertIn(doc["result"]["tcp_scan"][str(p)]["outcome"], REFUSED_OUTCOMES)
        self.assertEqual(doc["result"]["ports"], {})
        self.assertTrue(any("No TCP port is open" in l for l in doc["summary_en"]))

    def test_default_candidate_ports_are_the_specified_ones_plus_extras(self):
        class A:
            no_default_ports = False
            ports_list = [8080, 502]
        self.assertEqual(plc_probe.candidate_ports(A), [502, 5551, 6551, 5000, 5001, 1025, 8000, 9600, 8080])
        A.no_default_ports = True
        self.assertEqual(plc_probe.candidate_ports(A), [8080, 502])


# ============================================================================================
# 4b. Generic reader tolerance for a nine-byte exception whose MBAP length field is not 3 (plan item 8).
#     It is the receive side only: no frame, port or send path changes, and the default probe set is untouched.
#     The quirky server is a MODEL of the V8.8 source family (SOURCE tcp_demo.c:61-86, modbus_slave.c:186-201), written
#     from the source, and says nothing about the clone board.
# ============================================================================================


def modbus_frame(name, tid):
    return plc_probe.make_frame(name, tid)


class TestExceptionLengthTolerance(ProbeCase):
    # tid 5 and FC03: the frame whose reply is 00 05 00 00 00 05 01 83 02 (nine bytes, length field 5)
    def test_a_nine_byte_exception_with_a_wrong_length_field_is_a_protocol_error_with_the_length_recorded(self):
        for name, tid, raw, want_code, want_length in (
                ("modbus-fc03-d0-u1", 5, "00 05 00 00 00 05 01 83 02", 2, 5),
                ("modbus-fc01-m0x8-u1", 3, "00 03 00 00 00 04 01 81 02", 2, 4),
                ("modbus-fc01-m0x8-u1", 3, "00 03 00 00 00 05 01 81 02", 2, 5),
                ("modbus-fc03-d0-u1", 5, "00 05 00 00 00 05 01 83 03", 3, 5)):
            with self.subTest(raw=raw):
                p = plc_probe.classify_reply(modbus_frame(name, tid), bytes.fromhex(raw))
                self.assertEqual(p["class"], "protocol_error")
                self.assertEqual(p["fields"]["exception_code"], want_code)
                self.assertEqual(p["fields"]["mbap_length_field"], want_length)
                self.assertIs(p["fields"]["mbap_length_mismatch"], True)
                self.assertEqual(p["fields"]["unit"], 1)
                self.assertIn("exception length computed from the request on this stack", p["fields"]["note"])
                self.assertIn("INFERRED", p["fields"]["note"])
                self.assertIn("V8.8 family only", p["fields"]["note"])
                self.assertIn("MBAP length field %d" % want_length, p["detail"])
        self.assertIn("ILLEGAL DATA ADDRESS", plc_probe.classify_reply(modbus_frame("modbus-fc03-d0-u1", 5), bytes.fromhex("00 05 00 00 00 05 01 83 02"))["detail"])

    def test_a_well_formed_exception_is_unchanged_and_not_flagged(self):
        p = plc_probe.classify_reply(modbus_frame("modbus-fc03-d0-u1", 5), bytes.fromhex("00 05 00 00 00 03 01 83 02"))
        self.assertEqual(p["class"], "protocol_error")
        self.assertEqual(p["detail"], "Modbus exception 2 (ILLEGAL DATA ADDRESS)")
        self.assertEqual(p["fields"], {"exception_code": 2, "unit": 1, "mbap_length_field": 3, "mbap_length_mismatch": False})

    def test_every_other_short_reply_stays_unrecognised(self):
        fc03, fc01 = modbus_frame("modbus-fc03-d0-u1", 5), modbus_frame("modbus-fc01-m0x8-u1", 3)
        cases = (
            ("normal FC03 reply one byte short", fc03, "00 05 00 00 00 05 01 03 02 12", "truncated"),
            ("normal FC03 reply, nine bytes, length field 5", fc03, "00 05 00 00 00 05 01 03 02", "truncated"),
            ("normal FC03 header with a length field of 3 and a wrong byte count", fc03, "00 05 00 00 00 03 01 03 02", "byte count"),
            ("normal FC01 reply, nine bytes, length field 4", fc01, "00 03 00 00 00 04 01 01 01", "truncated"),
            ("exception without its code", fc03, "00 05 00 00 00 05 01 83", "truncated"),
            ("exception one byte too long for the tolerance", fc03, "00 05 00 00 00 05 01 83 02 00", "truncated"),
            ("exception code of a different function", fc03, "00 05 00 00 00 05 01 84 02", "truncated"),
            ("exception for the other request's function", fc03, "00 05 00 00 00 04 01 81 02", "truncated"),
            ("nine-byte exception with another transaction id", fc03, "00 06 00 00 00 05 01 83 02", "transaction id"),
            ("nine-byte exception with a non-zero protocol id", fc03, "00 05 00 01 00 05 01 83 02", "not a Modbus MBAP header"),
            ("seven bytes", fc03, "00 05 00 00 00 05 01", "too short"),
        )
        for label, frame, raw, why in cases:
            with self.subTest(label):
                p = plc_probe.classify_reply(frame, bytes.fromhex(raw))
                self.assertEqual(p["class"], "unrecognised", p)
                self.assertIn(why, p["detail"])
                self.assertNotIn("mbap_length_mismatch", p["fields"])

    def test_an_eight_byte_normal_reply_without_a_byte_count_is_classified_and_does_not_raise(self):
        # Pre-existing gap, closed here: length field 2 and the request's own function code reached resp[8] and raised an
        # IndexError, which main() reported as an internal error and ended the run with a partial log.
        for name, tid, raw in (("modbus-fc03-d0-u1", 5, "00 05 00 00 00 02 01 03"),
                               ("modbus-fc01-m0x8-u1", 3, "00 03 00 00 00 02 01 01"),
                               ("modbus-fc03-d0-u1", 5, "00 05 00 00 00 02 01 04")):
            with self.subTest(raw=raw):
                frame = modbus_frame(name, tid)
                try:
                    p = plc_probe.classify_reply(frame, bytes.fromhex(raw))
                except IndexError as e:  # pragma: no cover - only on a regression
                    self.fail("classify_reply raised %r" % (e,))
                self.assertEqual(p["class"], "unrecognised", p)
                self.assertNotIn("mbap_length_mismatch", p["fields"])
        self.assertIn("without a byte count (8 bytes)", plc_probe.classify_reply(modbus_frame("modbus-fc03-d0-u1", 5), bytes.fromhex("00 05 00 00 00 02 01 03"))["detail"])

    def test_loopback_an_eight_byte_normal_reply_does_not_end_the_run(self):
        # end to end through discover: one odd reply must leave the other probes running and the exit code 0
        def script(tid, unit, pdu):
            return struct.pack(">HHHBB", tid, 0, 2, unit, pdu[0])
        srv = self.serve(scripted_reply_handler, script=script)
        with tap_frames() as sent:
            code, doc, *_ = self.discover(srv.port)
        self.assertEqual(code, 0)
        port = doc["result"]["ports"][str(srv.port)]
        self.assertEqual(len([q for q in port["probes"] if q["protocol"] == "modbus"]), len(MODBUS_NAMES))
        self.assertEqual(sorted(port["evidence"]["modbus"]["unrecognised"]), sorted(MODBUS_NAMES))
        self.assertEqual(len(sent), 15)

    def test_expected_reply_len_completes_an_exception_at_nine_bytes_and_nothing_else(self):
        fc03, fc01 = modbus_frame("modbus-fc03-d0-u1", 5), modbus_frame("modbus-fc01-m0x8-u1", 3)
        elen = plc_probe.expected_reply_len
        self.assertEqual(elen(fc03, bytes.fromhex("00 05 00 00 00 05 01 83")), 9)
        self.assertEqual(elen(fc03, bytes.fromhex("00 05 00 00 00 05 01 83 02")), 9)
        self.assertEqual(elen(fc01, bytes.fromhex("00 03 00 00 00 04 01 81")), 9)
        self.assertEqual(elen(fc03, bytes.fromhex("00 05 00 00 00 03 01 83")), 9, "a well-formed exception is nine bytes too")
        # unchanged rules: a normal reply is as long as its length field says, an exception of another function is not this one's
        self.assertEqual(elen(fc03, bytes.fromhex("00 05 00 00 00 05 01 03")), 11)
        self.assertEqual(elen(fc03, bytes.fromhex("00 05 00 00 00 05 01 84")), 11)
        self.assertEqual(elen(fc03, bytes.fromhex("00 05 00 00 00 05 01")), 11, "seven bytes: the header rule, not the exception rule")
        self.assertIsNone(elen(fc03, bytes.fromhex("00 05 00 01 00 05 01 83")), "a non-zero protocol id is not MBAP")
        self.assertIsNone(elen(fc03, b"\x00\x05\x00"))
        # other protocols are untouched
        for name in ("mc1e-bin-word-d0-trailer", "mc3e-bin-word-d0"):
            self.assertIsNone(elen(plc_probe.make_frame(name, 1), bytes.fromhex("00 05 00 00 00 05 01 83")), name)

    def run_one(self, handler_script, name, timeout, idle_gap):
        srv = self.serve(scripted_reply_handler, script=handler_script)
        sess = plc_probe.TcpSession("127.0.0.1", srv.port, 1.0)
        self.assertEqual(sess.open()["outcome"], "open")
        self.addCleanup(sess.close)
        t0 = time.monotonic()
        res = sess.exchange(name, timeout, idle_gap, keep="never")
        return res, time.monotonic() - t0, srv

    def test_loopback_exception_with_a_wrong_length_field_does_not_wait_for_the_timeout(self):
        # timeout 5 s and idle gap 3 s: a reader that read the reply as "truncated" would sit out the 3 s idle gap, so
        # finishing in well under a second shows the reader knew the reply was complete at nine bytes.
        for model, script in (("length from the request", quirky_exception()), ("length field 5 for both", quirky_exception(5))):
            for name, want_length in (("modbus-fc03-d0-u1", 5), ("modbus-fc01-m0x8-u1", 5 if "both" in model else 4)):
                with self.subTest(model=model, frame=name):
                    res, elapsed, srv = self.run_one(script, name, 5.0, 3.0)
                    self.assertLess(elapsed, 1.0, "the exchange waited for a timer instead of ending at nine bytes")
                    self.assertEqual(res["outcome"], "protocol_error_reply")
                    self.assertEqual(res["response_len"], 9)
                    self.assertFalse(res["peer_closed"], "the server kept the connection open, so a close did not end the read")
                    self.assertLess(res["latency_ms"], 1000.0)
                    f = res["parse"]["fields"]
                    self.assertEqual(f["exception_code"], 2)
                    self.assertIs(f["mbap_length_mismatch"], True)
                    self.assertEqual(f["mbap_length_field"], want_length)
                    self.assertEqual(res["response_hex"], "00 01 00 00 00 %02X 01 %02X 02" % (want_length, (1 if "fc01" in name else 3) | 0x80))
                    self.assertEqual(len(srv.requests), 1)
                    self.assertIn(srv.requests[0][1], (1, 3))

    def test_discover_reads_every_modbus_probe_of_a_quirky_server_as_a_protocol_error(self):
        srv = self.serve(scripted_reply_handler, script=quirky_exception())
        with tap_frames() as sent:
            code, doc, *_ = self.discover(srv.port)
        self.assertEqual(code, 0)
        port = doc["result"]["ports"][str(srv.port)]
        self.assertEqual(sorted(port["evidence"]["modbus"]["protocol_error"]), sorted(MODBUS_NAMES))
        self.assertEqual(port["evidence"]["modbus"]["unrecognised"], [])
        self.assertEqual(port["evidence"]["modbus"]["valid"], [])
        for q in (q for q in port["probes"] if q["protocol"] == "modbus"):
            self.assertEqual(q["outcome"], "protocol_error_reply", q["probe"])
            self.assertEqual(q["parse"]["fields"]["exception_code"], 2, q["probe"])
            self.assertIs(q["parse"]["fields"]["mbap_length_mismatch"], True, q["probe"])
            self.assertEqual(q["response_len"], 9, q["probe"])
        self.assertEqual(len(sent), 15, "the tolerance adds no frame: exactly the 15 spec probes")
        for proto, data in sent:
            self.assertTrue(is_read_only_raw(data), (proto, data.hex()))
        self.assertTrue(any("protocol error" in line and "MBAP length field" in line for line in doc["summary_en"]))
        self.assertFalse(doc["result"]["stopped_early"])

    def test_a_short_normal_reply_still_waits_for_the_idle_gap_and_is_unrecognised(self):
        # one byte missing from a normal FC03 reply (length field 5, ten of eleven bytes), and the same reply cut at nine bytes
        for label, tail in (("ten of eleven bytes", bytes.fromhex("03 02 12")), ("nine bytes", bytes.fromhex("03 02"))):
            with self.subTest(label):
                def script(tid, unit, pdu, tail=tail):
                    return struct.pack(">HHHB", tid, 0, 5, unit) + tail
                res, elapsed, _srv = self.run_one(script, "modbus-fc03-d0-u1", 1.0, 0.2)
                self.assertEqual(res["outcome"], "unrecognised_reply")
                self.assertEqual(res["parse"]["class"], "unrecognised")
                self.assertIn("truncated", res["parse"]["detail"])
                self.assertGreaterEqual(elapsed, 0.15, "a normal reply must still wait out the idle gap for the missing bytes")
                self.assertLess(elapsed, 0.9, "the idle gap, not the whole timeout, ends the read")
                self.assertNotIn("mbap_length_mismatch", res["parse"]["fields"])


# ============================================================================================
# 5. latency
# ============================================================================================


class TestLatency(ProbeCase):
    def test_percentiles_are_nearest_rank(self):
        s = plc_probe.summarize_latencies([float(i) for i in range(1, 101)])
        self.assertEqual((s["n"], s["min"], s["p50"], s["p95"], s["p99"], s["max"]), (100, 1.0, 50.0, 95.0, 99.0, 100.0))
        self.assertEqual(plc_probe.summarize_latencies([]), {"n": 0})
        self.assertEqual(plc_probe.summarize_latencies([7.0])["p99"], 7.0)
        h = plc_probe.histogram([1.0, 2.0, 3.0, 4.0, 10.0], bins=3)
        self.assertEqual(sum(b["count"] for b in h), 5)

    def test_phase_lock_heuristic_on_synthetic_data(self):
        lock = plc_probe.analyze_phase_lock([20.0 + (i % 3) * 0.1 for i in range(50)], [20.0 * i / 49 for i in range(50)])
        self.assertEqual(lock["verdict"], "likely")
        self.assertAlmostEqual(lock["period_estimate_ms"], 20.1, delta=0.2)
        # one scheduling outlier on each side must not break the verdict (this was a real flake with a stdev rule)
        noisy = [20.0 + (i % 3) * 0.1 for i in range(40)]
        noisy[3], noisy[17] = 57.35, 1.9
        self.assertEqual(plc_probe.analyze_phase_lock(noisy, [20.0 * i / 39 for i in range(40)])["verdict"], "likely")
        fast = plc_probe.analyze_phase_lock([0.3] * 50, [0.31] * 50)
        self.assertEqual(fast["verdict"], "not_evident")
        few = plc_probe.analyze_phase_lock([1.0] * 5, [1.0] * 5)
        self.assertEqual(few["verdict"], "inconclusive")
        slow = plc_probe.analyze_phase_lock([40.0] * 50, [40.0] * 50)
        self.assertNotEqual(slow["verdict"], "likely")
        self.assertTrue(slow["notes"], "40 ms median gets the delayed-ACK note")

    def test_fast_asynchronous_server_shows_no_scan_coupling(self):
        srv = self.serve(modbus_handler)
        with tap_frames() as sent:
            code, doc, *_ = self.run_probe("latency", ["--port", str(srv.port), "--count", "60", "--seed", "1"])
        self.assertEqual(code, 0)
        r = doc["result"]
        self.assertEqual((r["pass_a"]["summary"]["n"], r["pass_b"]["summary"]["n"]), (60, 60))
        self.assertLess(r["pass_a"]["summary"]["p50"], 5.0)
        self.assertNotEqual(r["phase_lock"]["verdict"], "likely")
        self.assertEqual(len(sent), 120)
        self.assertTrue(all(is_read_only_raw(d) for _p, d in sent))
        self.assertEqual(r["first_reply"]["parse"]["fields"]["words"], [0x1234])
        for key in ("min", "p50", "p95", "p99", "max"):
            self.assertIn(key, r["pass_a"]["summary"])

    def test_scan_coupled_server_is_detected(self):
        srv = self.serve(modbus_handler, before_reply=scan_wait(0.02))
        code, doc, out, _ = self.run_probe("latency", ["--port", str(srv.port), "--count", "60", "--seed", "1"])
        self.assertEqual(code, 0)
        pl = doc["result"]["phase_lock"]
        self.assertEqual(pl["verdict"], "likely", pl)
        self.assertGreater(pl["period_estimate_ms"], 10.0)
        self.assertLess(pl["period_estimate_ms"], 30.0)
        self.assertTrue(any("Scan coupling" in l and "LIKELY" in l for l in doc["summary_en"]))
        self.assertTrue(any("قفل فاز" in l and "محتمل" in l for l in doc["summary_fa"]))
        self.assertTrue(any("heuristic" in l for l in doc["summary_en"]))

    def test_mc1e_frame_can_be_chosen(self):
        srv = self.serve(mc1e_handler, trailer=True)
        code, doc, *_ = self.run_probe("latency", ["--port", str(srv.port), "--frame", "mc1e-bin-word-d0-trailer", "--count", "25", "--no-phase-test"])
        r = doc["result"]
        self.assertEqual(r["pass_a"]["summary"]["n"], 25)
        self.assertNotIn("pass_b", r)
        self.assertEqual(r["phase_lock"]["verdict"], "inconclusive")
        self.assertEqual(srv.requests, [("1e-bin", 1)] * 25)

    def test_silent_server_aborts_after_consecutive_errors(self):
        srv = self.serve(never_answers)
        code, doc, *_ = self.run_probe("latency", ["--port", str(srv.port), "--count", "50", "--timeout", "0.1"])
        self.assertEqual(code, 3)
        r = doc["result"]
        self.assertTrue(r["stopped_early"])
        self.assertEqual(len(r["pass_a"]["errors"]), 3)
        self.assertEqual(r["pass_a"]["summary"], {"n": 0})
        self.assertNotIn("pass_b", r)

    def test_refused_connection_is_reported(self):
        code, doc, *_ = self.run_probe("latency", ["--port", str(free_tcp_port()), "--count", "5"])
        self.assertEqual(code, 3)
        self.assertIn("connect failed", doc["result"]["aborted"]["reason"])

    def test_dropped_connection_is_reopened_and_counted(self):
        srv = self.serve(idle_kill_modbus)
        code, doc, *_ = self.run_probe("latency", ["--port", str(srv.port), "--count", "30", "--interval", "0.02", "--no-phase-test"])
        r = doc["result"]["pass_a"]
        self.assertGreaterEqual(r["reconnects"], 1)
        self.assertGreaterEqual(r["summary"]["n"], 20)


# ============================================================================================
# 6. connections
# ============================================================================================

CONN_FAST = ["--hold", "0.4", "--keepalive-interval", "0.1"]


class TestConnections(ProbeCase):
    def conn(self, srv, count, extra=()):
        code, doc, *_ = self.run_probe("connections", ["--port", str(srv.port), "--count", str(count)] + CONN_FAST + list(extra))
        return code, doc

    def test_unlimited_server(self):
        srv = self.serve(modbus_handler)
        code, doc = self.conn(srv, 3)
        r = doc["result"]
        self.assertEqual(code, 0)
        self.assertIsNone(r["first_unserved_index"])
        self.assertEqual(r["kplus1"], {"attempted": True, "index": 4, "state": "serviced"})
        self.assertEqual(r["max_simultaneously_serviced"], 4)
        self.assertEqual(r["evictions"], [])
        self.assertEqual(r["conclusion"], "no_limit_seen")
        self.assertGreaterEqual(r["hold"]["rounds"], 2)
        self.assertTrue(any("No limit seen" in l for l in doc["summary_en"]))

    def test_server_accepting_only_two_refuses_the_third(self):
        srv = self.serve(modbus_handler, cls=LimitedServer, limit=2, policy="refuse")
        code, doc = self.conn(srv, 4)
        r = doc["result"]
        self.assertEqual(r["first_unserved_index"], 3)
        self.assertEqual(r["first_unserved_state"], "accepted_then_closed")
        self.assertEqual(r["max_simultaneously_serviced"], 2)
        self.assertFalse(r["kplus1"]["attempted"])
        self.assertEqual(r["conclusion"], "refuses_new_connections")
        self.assertTrue(any("Limit seen: 2" in l for l in doc["summary_en"]))
        self.assertTrue(any("حد برد بعد از 2 اتصال" in l for l in doc["summary_fa"]))

    def test_the_k_plus_first_connection_is_refused(self):
        srv = self.serve(modbus_handler, cls=LimitedServer, limit=2, policy="refuse")
        code, doc = self.conn(srv, 2)
        r = doc["result"]
        self.assertIsNone(r["first_unserved_index"])
        self.assertEqual(r["kplus1"]["attempted"], True)
        self.assertEqual(r["kplus1"]["state"], "accepted_then_closed")
        self.assertEqual(r["max_simultaneously_serviced"], 2)
        self.assertEqual(r["conclusion"], "refuses_new_connections")
        self.assertEqual(r["evictions"], [])

    def test_server_that_evicts_the_oldest_connection(self):
        srv = self.serve(modbus_handler, cls=LimitedServer, limit=2, policy="evict")
        code, doc = self.conn(srv, 3)
        r = doc["result"]
        self.assertTrue(any(e["victim"] == 1 and e["when_opening"] == 3 and e["phase"] == "open" for e in r["evictions"]), r["evictions"])
        self.assertLessEqual(r["max_simultaneously_serviced"], 2)
        self.assertEqual(r["conclusion"], "drops_existing_connections")
        self.assertTrue(any("Connection 1 was dropped" in l for l in doc["summary_en"]))

    def test_k_plus_first_evicts_another(self):
        srv = self.serve(modbus_handler, cls=LimitedServer, limit=2, policy="evict")
        code, doc = self.conn(srv, 2)
        r = doc["result"]
        self.assertEqual(r["kplus1"]["state"], "serviced")
        self.assertTrue(any(e["victim"] == 1 and e["when_opening"] == 3 and e["phase"] == "kplus1" for e in r["evictions"]), r["evictions"])

    def test_connection_dropped_while_held_is_timed(self):
        srv = self.serve(idle_kill_modbus)
        code, doc = self.conn(srv, 2, ["--hold", "0.9"])
        r = doc["result"]
        self.assertTrue(r["hold"]["deaths"], r)
        self.assertGreater(r["hold"]["deaths"][0]["at_s"], 0.0)
        self.assertTrue(any(e["phase"] == "hold" for e in r["evictions"]))

    def test_silent_server_is_accepted_but_not_served(self):
        srv = self.serve(never_answers)
        code, doc = self.conn(srv, 2, ["--timeout", "0.1"])
        r = doc["result"]
        self.assertEqual((r["first_unserved_index"], r["first_unserved_state"]), (1, "silent"))
        self.assertEqual(r["max_simultaneously_serviced"], 0)

    def test_closed_port(self):
        code, doc, *_ = self.run_probe("connections", ["--port", str(free_tcp_port()), "--count", "2"] + CONN_FAST)
        r = doc["result"]
        self.assertIn(r["first_unserved_state"], CONNECT_REFUSED_STATES)
        self.assertIn(r["opened"][0]["connect_outcome"], REFUSED_OUTCOMES)

    def test_only_reads_are_sent(self):
        srv = self.serve(modbus_handler)
        with tap_frames() as sent:
            self.conn(srv, 2)
        self.assertGreater(len(sent), 5)
        self.assertTrue(all(is_read_only_raw(d) for _p, d in sent))


# ============================================================================================
# 7. udp-discover
# ============================================================================================


class TestUdp(ProbeCase):
    def udp(self, port, extra=()):
        return self.run_probe("udp-discover", ["--no-default-ports", "--ports", str(port), "--timeout", "0.12", "--settle", "0.0"] + list(extra))

    def test_modbus_over_udp(self):
        srv = UdpMock()
        self.addCleanup(srv.close)
        with tap_frames() as sent:
            code, doc, *_ = self.udp(srv.port)
        self.assertEqual(code, 0)
        pr = doc["result"]["ports"][str(srv.port)]
        valid = [q["probe"] for q in pr["probes"] if q["outcome"] == "valid_reply"]
        self.assertEqual(sorted(valid), sorted(MODBUS_NAMES))
        self.assertFalse(pr["icmp_unreachable"])
        self.assertEqual(len(sent), 15)
        self.assertTrue(all(is_read_only_raw(d) for _p, d in sent))
        self.assertTrue(all(is_read_only_raw(d) for d in srv.received))
        self.assertTrue(any("VALID" in l for l in doc["summary_en"]))

    def test_mc3e_over_udp(self):
        srv = UdpMock(answer_modbus=False, answer_3e=True)
        self.addCleanup(srv.close)
        code, doc, *_ = self.udp(srv.port)
        pr = doc["result"]["ports"][str(srv.port)]
        self.assertEqual([q["probe"] for q in pr["probes"] if q["outcome"] == "valid_reply"], ["mc3e-bin-word-d0"])

    def test_closed_udp_port_is_icmp_unreachable_and_ends_that_port(self):
        p = free_udp_port()
        code, doc, *_ = self.udp(p)
        pr = doc["result"]["ports"][str(p)]
        self.assertTrue(pr["icmp_unreachable"])
        self.assertEqual(len(pr["probes"]), 1)
        self.assertEqual(pr["probes"][0]["outcome"], "icmp_unreachable")
        self.assertTrue(any("ICMP port unreachable" in l for l in doc["summary_en"]))
        self.assertTrue(any("ICMP port unreachable" in l and "بسته" in l for l in doc["summary_fa"]))

    def test_silent_udp_port_proves_nothing(self):
        srv = UdpMock(answer_modbus=False)
        self.addCleanup(srv.close)
        code, doc, *_ = self.udp(srv.port)
        pr = doc["result"]["ports"][str(srv.port)]
        self.assertEqual([q["outcome"] for q in pr["probes"]], ["no_response"] * 15)
        self.assertTrue(any("It proves nothing" in l for l in doc["summary_en"]))
        self.assertTrue(srv.received)


# ============================================================================================
# 8. logs and summaries
# ============================================================================================


class TestLogReservedFirst(ProbeCase):
    def test_the_log_file_exists_before_the_run_starts(self):
        seen = {}
        real = plc_probe.MODES["discover"]

        def spy(args, rec):
            seen["exists"] = os.path.exists(seen["path"])
            return real[0](args, rec)
        seen["path"] = os.path.join(self.tmp, "early.json")
        plc_probe.MODES["discover"] = (spy, real[1])
        try:
            code, doc, *_ = self.run_probe("discover", ["--no-default-ports", "--ports", str(free_tcp_port())], log=seen["path"])
        finally:
            plc_probe.MODES["discover"] = real
        self.assertTrue(seen["exists"], "the log was only created after the run")
        self.assertEqual(code, 0)
        self.assertIsNotNone(doc)

    def test_an_unusable_log_path_falls_back_and_the_summary_is_still_printed(self):
        bad = os.path.join(self.tmp, "no_such_folder", "x.json")
        fallback_dir = tempfile.TemporaryDirectory()
        self.addCleanup(fallback_dir.cleanup)
        real_tmp = plc_probe.tempfile.gettempdir
        plc_probe.tempfile.gettempdir = lambda: fallback_dir.name
        try:
            out, err = io.StringIO(), io.StringIO()
            argv = ["discover", "--host", "127.0.0.1", "--no-default-ports", "--ports", str(free_tcp_port()),
                    "--confirm-all-disconnected", "--log", bad] + FAST
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                code = plc_probe.main(argv)
        finally:
            plc_probe.tempfile.gettempdir = real_tmp
        self.assertEqual(code, 0)
        self.assertIn("SUMMARY (English)", out.getvalue())
        self.assertIn("cannot create the log file", out.getvalue())
        saved = os.listdir(fallback_dir.name)
        self.assertTrue(any(n.endswith(".json") for n in saved), saved)

    def test_when_nothing_can_be_saved_the_result_is_printed_on_stdout_and_the_run_still_ends_normally(self):
        real_open = plc_probe._reserve_log
        plc_probe._reserve_log = lambda path: (None, None)
        try:
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                code = plc_probe.main(["discover", "--host", "127.0.0.1", "--no-default-ports", "--ports", str(free_tcp_port()),
                                       "--confirm-all-disconnected"] + FAST)
        finally:
            plc_probe._reserve_log = real_open
        self.assertEqual(code, 0)
        text = out.getvalue()
        self.assertIn("SUMMARY (English)", text)
        self.assertIn('"tool": "plc_probe"', text)                     # the whole document, on screen
        self.assertIn("NOT WRITTEN", text)


class TestDefaultPortsAreScannedButOnlyProtocolPortsAreProbed(ProbeCase):
    def test_an_open_default_port_of_another_family_gets_no_frame_unless_named_with_ports(self):
        srv = self.serve(modbus_handler)
        real = plc_probe.DEFAULT_TCP_PORTS
        plc_probe.DEFAULT_TCP_PORTS = (srv.port,)                     # stands in for 9600 or 5000: a default port, not 502/5551/6551
        try:
            code, doc, *_ = self.run_probe("discover", [])
            r = doc["result"]
            self.assertEqual(r["scan_only_ports"], [srv.port])
            self.assertEqual(r["ports"], {})
            self.assertEqual(srv.requests, [], "a frame was sent to a port that was not asked for")
            self.assertTrue(any("NOT probed" in line for line in doc["summary_en"]))
            code, doc, *_ = self.run_probe("discover", ["--ports", str(srv.port)])      # now named: probed
            self.assertEqual(doc["result"]["scan_only_ports"], [])
            self.assertIn(str(srv.port), doc["result"]["ports"])
            self.assertTrue(srv.requests)
        finally:
            plc_probe.DEFAULT_TCP_PORTS = real

    def test_the_protocol_ports_are_probed_by_default(self):
        self.assertEqual(plc_probe.PROBE_BY_DEFAULT, (502, 5551, 6551))
        self.assertTrue(set(plc_probe.PROBE_BY_DEFAULT) <= set(plc_probe.DEFAULT_TCP_PORTS))


class TestLogs(ProbeCase):
    def test_timestamps_go_through_the_single_wall_clock_function(self):
        real = plc_probe.now_wall
        plc_probe.now_wall = lambda: 1_000_000_000.0
        try:
            code, doc, *_ = self.discover(free_tcp_port())
        finally:
            plc_probe.now_wall = real
        self.assertEqual(doc["started_wall"], 1_000_000_000.0)
        self.assertEqual(doc["started_wall_iso"], "2001-09-09T01:46:40.000Z")
        self.assertEqual(doc["ended_wall_iso"], "2001-09-09T01:46:40.000Z")
        self.assertTrue(doc["events"])
        for e in doc["events"]:
            self.assertEqual(e["t_wall"], 1_000_000_000.0)
            self.assertIsInstance(e["t_mono"], float)
        monos = [e["t_mono"] for e in doc["events"]]
        self.assertEqual(monos, sorted(monos), "monotonic clock never goes backwards")

    def test_default_log_name_uses_the_fake_clock_and_never_overwrites(self):
        real = plc_probe.now_wall
        plc_probe.now_wall = lambda: 1_000_000_000.0
        cwd = os.getcwd()
        os.chdir(self.tmp)
        try:
            p = free_tcp_port()
            for _ in range(2):
                out = io.StringIO()
                with contextlib.redirect_stdout(out):
                    plc_probe.main(["discover", "--host", "127.0.0.1", "--no-default-ports", "--ports", str(p), "--confirm-all-disconnected"] + FAST)
        finally:
            os.chdir(cwd)
            plc_probe.now_wall = real
        names = sorted(os.listdir(self.tmp))
        self.assertIn("plc_probe_discover_20010909T014640Z.json", names)
        self.assertIn("plc_probe_discover_20010909T014640Z-1.json", names)
        self.assertIn("plc_probe_discover_20010909T014640Z.summary.txt", names)

    def test_every_mode_writes_json_and_both_summaries(self):
        srv = self.serve(modbus_handler)
        uport = UdpMock()
        self.addCleanup(uport.close)
        runs = [("discover", ["--no-default-ports", "--ports", str(srv.port)]),
                ("latency", ["--port", str(srv.port), "--count", "25"]),
                ("connections", ["--port", str(srv.port), "--count", "2"] + CONN_FAST),
                ("udp-discover", ["--no-default-ports", "--ports", str(uport.port), "--timeout", "0.1", "--settle", "0"])]
        for mode, args in runs:
            code, doc, out, _ = self.run_probe(mode, args)
            self.assertIsNotNone(doc, mode)
            for key in ("tool", "tool_version", "mode", "started_wall", "started_mono", "ended_wall", "args", "layout_status",
                        "events", "result", "summary_en", "summary_fa", "completed", "exit_code", "note"):
                self.assertIn(key, doc, (mode, key))
            self.assertEqual(doc["mode"], mode)
            self.assertTrue(doc["completed"])
            self.assertTrue(doc["summary_en"])
            self.assertTrue(doc["summary_fa"])
            self.assertTrue(any(PERSIAN.search(l) for l in doc["summary_fa"]), mode)
            self.assertIn("SUMMARY (English)", out)
            self.assertIn("خلاصه (فارسی)", out)
            blob = json.dumps(doc, ensure_ascii=False)
            for dash in (EM_DASH, EN_DASH):
                self.assertNotIn(dash, blob, mode)
            self.assertNotIn(ARABIC_YEH, blob)
            self.assertNotIn(ARABIC_KAF, blob)
        txt_files = [f for f in os.listdir(self.tmp) if f.endswith(".summary.txt")]
        self.assertEqual(len(txt_files), 4)
        with open(os.path.join(self.tmp, txt_files[0]), encoding="utf-8") as f:
            text = f.read()
        self.assertIn("ENGLISH", text)
        self.assertIn("فارسی", text)

    def test_an_existing_summary_file_is_never_overwritten(self):
        log = os.path.join(self.tmp, "x.json")
        keep = os.path.join(self.tmp, "x.summary.txt")
        with open(keep, "w", encoding="utf-8") as f:
            print("keep me", file=f)
        code, doc, *_ = self.run_probe("discover", ["--no-default-ports", "--ports", str(free_tcp_port())], log=log)
        self.assertEqual(code, 0)
        with open(keep, encoding="utf-8") as f:
            self.assertEqual(f.read(), "keep me\n")
        self.assertTrue(os.path.exists(os.path.join(self.tmp, "x.summary-1.txt")))

    def test_note_and_args_are_stored(self):
        code, doc, *_ = self.discover(free_tcp_port(), ["--note", "switch=STOP, no program"])
        self.assertEqual(doc["note"], "switch=STOP, no program")
        self.assertTrue(doc["args"]["no_default_ports"])
        self.assertIn("UNVERIFIED", doc["layout_status"]["mc1e-bin"]["status"])

    def test_persian_text_keeps_technical_terms_in_latin(self):
        for line in plc_probe.BANNER_FA + [plc_probe.CAVEAT_FA, plc_probe.REFUSE_FA]:
            self.assertNotIn(EM_DASH, line)
        joined = " ".join(plc_probe.BANNER_FA)
        for term in ("PLC PROBE", "RUN", "STOP"):
            self.assertIn(term, joined)
        self.assertIn("--confirm-all-disconnected", plc_probe.REFUSE_FA)


# ============================================================================================
# 9. README
# ============================================================================================


class TestReadme(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with open(README_PATH, encoding="utf-8") as f:
            cls.text = f.read()

    def test_readme_states_status_and_has_a_persian_quick_start_at_the_end(self):
        self.assertIn("NOT RUN ON THE TARGET", self.text)
        self.assertIn("UNVERIFIED", self.text)
        last = self.text.split("\n## ")[-1]
        self.assertTrue(last.startswith("Quick start in Persian"), last[:60])
        self.assertTrue(PERSIAN.search(last))
        self.assertIn("python3 -I plc_probe.py", last)

    def test_readme_names_every_mode_and_the_flag(self):
        for word in ("discover", "latency", "connections", "udp-discover", "--confirm-all-disconnected", "intention"):
            self.assertIn(word, self.text)


if __name__ == "__main__":
    unittest.main()
