#!/usr/bin/env python3
"""plc_link.py: host side of the head PLC register contract (HRI v1, head-plc/INTERFACE.md section 4.8).

STATUS
  PROPOSAL code. NOT RUN ON THE TARGET. It has only ever run against head-plc/host/mock_plc.py (a model
  of the contract, in-process or on loopback) and its own tests. It has never touched the clone board,
  and nothing in it is a statement about how the board behaves. It adds NO safety function: a stop
  sent through this module is a software stop over an uncertified device, and the E-stop (single
  channel, needs a person) remains the only stop known to cut power. A stop over this link reaches
  only this PLC; the ZMC and the gantry board need their own legs.

CLONE-DEPENDENT (UNKNOWN for the real board; every one is a constructor parameter, never a constant)
  protocol (Modbus TCP versus MC 1E versus other), port, unit id, D-to-register offset, request
  limits, connection count, scan time, one request per END, block-write atomicity, and what the
  outputs do while the link is dead. The contract's answer to the unknowns is the two-write form, the
  check word, SEQ and the PLC-side watchdog, all implemented here.

FRAME STATUS
  Modbus TCP   PDU CONFIRMED (Modbus Application Protocol spec). MBAP header INFERRED from a secondary
               source (docs/HEAD-PLC.md section 4 and head-plc/tools/PROBE-README.md). "D n is holding register n" is a GUESS (offset param).
  MC 1E        UNVERIFIED reconstruction from manual text fragments. Mc1eTransport refuses to run unless
               allow_unverified=True, and then labels every log line. The real frame probably carries an
               extra fixed 00H after the points byte that this reconstruction omits.

WHAT THE LINK GUARANTEES (INTERFACE.md H1-H15; each one has a test against the mock)
  * a command is reported ACCEPTED only when ACK_SEQ equals its SEQ and ACK_STATUS says accepted (H8);
    "sent" is never a claim. An ambiguous failure ends UNCONFIRMED, never ACCEPTED.
  * a write is never resent automatically except the SAME SEQ with identical content (H7). A SEQ is
    never reused for different content: an unresolved command blocks the next one until the PLC says
    whether it was consumed.
  * two-write form, depth one, confirm read, adopt ack_seq on connect and reconnect (H2, H4-H6).
  * detection table (H9, H10): link down, PLC stopped (heartbeat frozen), restarted (boot counter,
    STOP_CAUSE=BOOT after a clear, ACK_SEQ moved back, version change), watchdog tripped.
  * send_stop() uses its OWN pre-opened connection and its own lock, never the main link's lock (H12).
    ACKNOWLEDGED needs evidence that THIS stop was consumed: at least one acknowledged write or a
    STOP_REQ_COUNT that moved since the door last looked. A latch left over from an earlier stop proves nothing.
  * a command issued before a stop is never written after it (H15, stop generation), and an UNCONFIRMED command
    older than unresolved_max_age_s is never re-driven by an unrelated send (H14, stale: send_stop(), then
    resolve_stale(), then CLEAR_FAULT and ARM).
  * the link writes only host-owned words (H13).
Python standard library only.
"""
from __future__ import annotations

import collections
import concurrent.futures
import dataclasses
import ipaddress
import json
import logging
import os
import queue
import socket
import struct
import threading
import time
import types

HERE = os.path.dirname(os.path.abspath(__file__))
REGMAP_PATH = os.path.normpath(os.path.join(HERE, os.pardir, "regmap.json"))

log = logging.getLogger("plc_link")

ACKNOWLEDGED = "ACKNOWLEDGED"
SENT_NOT_CONFIRMED = "SENT NOT CONFIRMED"
NOT_SENT = "NOT SENT"


# ------------------------------------------------------------------------------------------------
# Contract, loaded from regmap.json (regmap.json wins over INTERFACE.md)
# ------------------------------------------------------------------------------------------------
def load_regmap(path=None):
    with open(path or REGMAP_PATH, "r", encoding="utf-8") as f:
        return json.load(f)


def check_word(words, seed=0xA5A5):
    """Seeded 16-bit sum, INTERFACE.md section 4.3. Must reproduce regmap.json check_word.vectors."""
    s = seed & 0xFFFF
    for w in words:
        s = (s + (int(w) & 0xFFFF)) & 0xFFFF
    return s


def split32(v):
    v &= 0xFFFFFFFF
    return [v & 0xFFFF, v >> 16]


def check_u16(v, what="value"):
    """Raise instead of masking: a caller bug must not turn into a different number on the wire."""
    if isinstance(v, bool) or not isinstance(v, int) or not 0 <= v <= 0xFFFF:
        raise ValueError("%s must be an integer 0..65535, got %r" % (what, v))
    return v


def check_i32(v, what="value"):
    if isinstance(v, bool) or not isinstance(v, int) or not -(1 << 31) <= v < (1 << 31):
        raise ValueError("%s must fit an i32, got %r" % (what, v))
    return v


def check_u32(v, what="value"):
    if isinstance(v, bool) or not isinstance(v, int) or not 0 <= v < (1 << 32):
        raise ValueError("%s must fit a u32, got %r" % (what, v))
    return v


def join_u32(lo, hi):
    return ((hi & 0xFFFF) << 16) | (lo & 0xFFFF)


def join_i32(lo, hi):
    v = join_u32(lo, hi)
    return v - (1 << 32) if v & 0x80000000 else v


def seq_next(s):
    return (s + 1) & 0xFFFF


def seq_prev(s):
    return (s - 1) & 0xFFFF


def seq_reached(done, seq):
    """True when DONE_SEQ has reached seq, serial arithmetic mod 65536."""
    return ((done - seq) & 0xFFFF) < 0x8000


class Contract:
    def __init__(self, rm):
        self.rm = rm
        c = rm["contract"]
        self.magic, self.version, self.layout_id = c["magic"], c["version"], c["layout_id"]
        self.seed = rm["check_word"]["seed"]
        self.regs = {e["name"]: e for e in rm["registers"]}
        self.A = types.SimpleNamespace(**{n: e["addr"] for n, e in self.regs.items()})
        arr = {a["name"]: a for a in rm["arrays"]}
        self.ax_cmd_base, self.ax_cmd_stride = arr["AX_CMD"]["base"], arr["AX_CMD"]["stride"]
        self.ax_st_base, self.ax_st_stride = arr["AX_STATUS"]["base"], arr["AX_STATUS"]["stride"]
        self.n_axes = arr["AX_CMD"]["count"]
        self.error_axis_none = self.regs["ERROR_AXIS"]["default"]   # "not axis-specific" sentinel, from the contract
        self.E = {e["name"]: e["code"] for e in rm["errors"]}
        self.E_name = {e["code"]: e["name"] for e in rm["errors"]}
        self.OP = {o["name"]: o["code"] for o in rm["opcodes"]}
        self.OP_name = {o["code"]: o["name"] for o in rm["opcodes"]}
        self.ST = {b["name"]: b["bit"] for b in rm["bitfields"]["state"]}
        self.AXB = {b["name"]: b["bit"] for b in rm["bitfields"]["axis_state"]}
        en = rm["enums"]
        self.CAUSE = {e["name"]: e["code"] for e in en["stop_cause"]}
        self.CAUSE_name = {e["code"]: e["name"] for e in en["stop_cause"]}
        self.ACKST = {e["name"]: e["code"] for e in en["ack_status"]}
        self.groups = {g["name"]: (g["addr"], g["words"]) for g in rm["read_groups"]}
        self.timing = {k: v for k, v in rm["timing"].items() if isinstance(v, (int, float)) and not isinstance(v, bool)}
        owned = set()
        for e in rm["registers"]:
            if e["access"] in ("host", "host_any"):
                owned.update(range(e["addr"], e["addr"] + e["width"]))
        for a in rm["arrays"]:
            if a["access"] == "host":
                for i in range(a["count"]):
                    owned.update(range(a["base"] + a["stride"] * i, a["base"] + a["stride"] * (i + 1)))
        self.host_owned = frozenset(owned)

    def ax_cmd(self, a):
        return self.ax_cmd_base + self.ax_cmd_stride * a

    def ax_status(self, a):
        return self.ax_st_base + self.ax_st_stride * a

    def op_code(self, op):
        if isinstance(op, str):
            if op not in self.OP:
                raise ValueError("unknown opcode name %r" % op)
            return self.OP[op]
        return int(op)


def build_command(C, seq, code, axes, args):
    """The mailbox content for one command (INTERFACE.md 4.2 and 4.3). axes: {index: AxisParams}.
    Returns (mask, axis_words, payload): axis_words[a] is the six AX_CMD words of axis a, payload is
    MB_OPCODE, MB_AXIS_MASK, MB_ARG0..3, MB_CHECK (seven words, D160-D166). MB_SEQ is written last."""
    mask = sum(1 << a for a in axes)
    axis_words = {a: split32(p.target) + split32(p.speed) + split32(p.accel) for a, p in axes.items()}
    words = [seq, code, mask] + list(args)
    for a in sorted(axes):
        words += axis_words[a]
    return mask, axis_words, [code, mask] + list(args) + [check_word(words, C.seed)]


# ------------------------------------------------------------------------------------------------
# Errors. TransportError.sent: True = the request bytes were handed to the network stack (the PLC may
# or may not have seen them), False = nothing left this host, None = unknown.
# ------------------------------------------------------------------------------------------------
class LinkError(Exception):
    pass


class TransportError(LinkError):
    def __init__(self, msg="", sent=None):
        super().__init__(msg)
        self.sent = sent


class ConnectFailed(TransportError):
    def __init__(self, msg=""):
        super().__init__(msg, sent=False)


class TransportTimeout(TransportError):
    pass


class TransportClosed(TransportError):
    pass


class TransportProtocolError(TransportError):
    pass


class ModbusException(TransportError):
    def __init__(self, function, code):
        super().__init__("modbus exception %d on function 0x%02X" % (code, function), sent=True)
        self.function, self.code = function, code


class OwnershipError(LinkError):
    """The host tried to write a word it does not own (H13). A bug in the caller, never sent."""


# ------------------------------------------------------------------------------------------------
# Frames. Pure functions, so tests can compare bytes.
# ------------------------------------------------------------------------------------------------
def mbap_frame(tid, unit, pdu):
    """MBAP header (tid, protocol 0, length = unit + PDU, unit) then the PDU."""
    return struct.pack(">HHHB", tid & 0xFFFF, 0, len(pdu) + 1, unit & 0xFF) + pdu


def pdu_read(fc, addr, qty):
    return struct.pack(">BHH", fc, addr, qty)


def pdu_write_single_reg(addr, value):
    return struct.pack(">BHH", 6, addr, value & 0xFFFF)


def pdu_write_regs(addr, values):
    return struct.pack(">BHHB", 16, addr, len(values), 2 * len(values)) + b"".join(struct.pack(">H", v & 0xFFFF) for v in values)


def pdu_write_coil(addr, on):
    return struct.pack(">BHH", 5, addr, 0xFF00 if on else 0)


def pdu_write_coils(addr, bits):
    nb = (len(bits) + 7) // 8
    data = bytearray(nb)
    for i, b in enumerate(bits):
        if b:
            data[i // 8] |= 1 << (i % 8)                 # LSB first
    return struct.pack(">BHHB", 15, addr, len(bits), nb) + bytes(data)


MC1E_PC_NO = 0xFF
MC1E_TIMER = 0x000A       # 250 ms units; 2.5 s. GUESS (manual recommends 1..40)


def mc1e_frame(sub, head, points, data=b"", device="D", timer=MC1E_TIMER):
    """UNVERIFIED reconstruction (head-plc/tools/PROBE-README.md, frame table). sub: 01 word read, 03 word write. Points is one
    byte (00 means 256). The device code is the ASCII name padded with a space, low byte first."""
    return (bytes([sub, MC1E_PC_NO]) + struct.pack("<H", timer) + struct.pack("<I", head)
            + bytes([0x20, ord(device)]) + bytes([points & 0xFF]) + data)


# ------------------------------------------------------------------------------------------------
# Channels: a socket, or the mock's in-process channel. connect / send / recv_exact / close / now.
# ------------------------------------------------------------------------------------------------
def require_ip_literal(host):
    """A hostname makes getaddrinfo block with no bound, inside the transport's io lock, on the path that
    carries the stop. Only IP literals are accepted."""
    try:
        ipaddress.ip_address(host)
    except (ValueError, TypeError) as exc:
        raise ValueError("host must be an IP literal (a hostname resolves with no time bound): %r" % (host,)) from exc
    return host


class SocketChannel:
    def __init__(self, host, port):
        self.host, self.port = require_ip_literal(host), port
        self.sock = None
        self.local_port = None
        self.io_timeout = None

    def set_io_timeout(self, seconds):
        """The transport sets this to its request timeout after connecting, so a send can never inherit the
        tiny remainder that recv_exact left on the socket."""
        self.io_timeout = seconds

    def now(self):
        return time.monotonic()

    def connect(self, timeout_s):
        sock = socket.create_connection((self.host, self.port), timeout=timeout_s)      # bounded connect
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.sock = sock
        self.local_port = sock.getsockname()[1]

    def send(self, data):
        if self.io_timeout is not None:
            self.sock.settimeout(self.io_timeout)                                        # not the leftover of the last recv
        self.sock.sendall(data)                                                          # one request, one send

    def recv_exact(self, n, deadline):
        buf = bytearray()
        while len(buf) < n:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("receive deadline passed")
            self.sock.settimeout(remaining)
            try:
                chunk = self.sock.recv(n - len(buf))
            except socket.timeout as exc:
                raise TimeoutError("receive timed out") from exc
            if not chunk:
                raise ConnectionError("connection closed by the peer")
            buf += chunk
        return bytes(buf)

    def close(self):
        if self.sock is not None:
            try:
                self.sock.close()
            except OSError:
                pass
        self.sock = None


class _BaseTransport:
    """Connection management shared by the transports. One io lock per transport: one request and its
    response are never interleaved with another's."""
    name = "transport"

    def __init__(self, host, port, channel_factory, connect_timeout, request_timeout, label):
        self.host, self.port = host, port
        self.connect_timeout, self.request_timeout = connect_timeout, request_timeout
        self._factory = channel_factory or (lambda: SocketChannel(host, port))
        self._chan = None
        self._io = threading.Lock()
        self.generation = 0                    # +1 on every successful connect: the link re-adopts on a change
        self.label = label
        self.requests = 0
        self.shut = False                      # set by shutdown(): nothing reconnects it until connect() is called again

    def _log(self, msg):
        logging.getLogger("plc_link.transport").debug("[%s %s] %s", self.name, self.label, msg)

    @property
    def is_open(self):
        return self._chan is not None

    @property
    def local_port(self):
        return getattr(self._chan, "local_port", None)

    def connect(self):
        with self._io:
            self.shut = False
            self._connect_locked()

    def shutdown(self):
        """Close for good: unlike close(), the next request does NOT reconnect. connect() reopens."""
        with self._io:
            self.shut = True
            self._close_locked()

    def _connect_locked(self):
        if self.shut:
            raise ConnectFailed("transport shut down (the link was closed)")
        self._close_locked()
        chan = self._factory()
        try:
            chan.connect(self.connect_timeout)
        except (TimeoutError, OSError) as exc:        # includes ConnectionRefusedError, socket.timeout
            try:
                chan.close()
            except Exception:
                pass
            self._log("connect failed: %s" % exc)
            raise ConnectFailed("connect failed: %s" % exc) from exc
        setter = getattr(chan, "set_io_timeout", None)
        if setter is not None:
            setter(self.request_timeout)
        self._chan = chan
        self.generation += 1
        self._log("connected (generation %d)" % self.generation)

    def close(self):
        with self._io:
            self._close_locked()

    def _close_locked(self):
        if self._chan is not None:
            try:
                self._chan.close()
            except Exception:
                pass
        self._chan = None

    def _map_io_error(self, exc, sent):
        """Close the channel (a failed link is never trusted again) and raise our error type."""
        self._close_locked()
        if isinstance(exc, (TimeoutError, socket.timeout)):      # socket.timeout is not TimeoutError before 3.10
            return TransportTimeout("no response within %.3f s" % self.request_timeout, sent=sent)
        return TransportClosed("connection lost: %s" % exc, sent=sent)


class ModbusTcpTransport(_BaseTransport):
    """Modbus TCP. D number n is holding register n + offset (offset UNKNOWN, GUESS 0). Frames are built
    by the pure functions above. Exact reads, transaction-id matching, NoDelay, bounded connect, one
    reconnect per failure on the NEXT request, never an automatic resend."""
    name = "modbus-tcp"

    def __init__(self, host=None, port=502, unit=1, offset=0, connect_timeout=0.5, request_timeout=0.25,
                 channel_factory=None, strict_unit=True, label=""):
        super().__init__(host, port, channel_factory, connect_timeout, request_timeout, label)
        self.unit, self.offset, self.strict_unit = unit, offset, strict_unit
        self._tid = 0

    def _xact(self, pdu):
        with self._io:
            if self._chan is None:
                self._connect_locked()
            chan = self._chan
            self._tid = (self._tid + 1) & 0xFFFF
            tid = self._tid
            self.requests += 1
            sent = False
            try:
                chan.send(mbap_frame(tid, self.unit, pdu))
                sent = True
                deadline = chan.now() + self.request_timeout
                hdr = chan.recv_exact(7, deadline)
                rtid, pid, ln, uid = struct.unpack(">HHHB", hdr)
                if rtid != tid or pid != 0 or not 2 <= ln <= 254 or (self.strict_unit and uid != self.unit):
                    self._close_locked()
                    raise TransportProtocolError(
                        "bad MBAP header: tid %d (want %d) protocol %d length %d unit %d" % (rtid, tid, pid, ln, uid), sent=True)
                body = chan.recv_exact(ln - 1, deadline)
            except (TimeoutError, OSError) as exc:
                raise self._map_io_error(exc, sent) from exc
            if body[0] & 0x80:
                if body[0] & 0x7F != pdu[0] or len(body) != 2:
                    self._close_locked()
                    raise TransportProtocolError("malformed exception response", sent=True)
                raise ModbusException(pdu[0], body[1])               # the stream is in sync: keep it open
            if body[0] != pdu[0]:
                self._close_locked()
                raise TransportProtocolError("response function 0x%02X for request 0x%02X" % (body[0], pdu[0]), sent=True)
            return body

    def _reg(self, d):
        return d + self.offset

    def _read_regs(self, fc, d_addr, count):
        if not 1 <= count <= 125:
            raise ValueError("a Modbus register read is 1..125 registers")
        body = self._xact(pdu_read(fc, self._reg(d_addr), count))
        if len(body) != 2 + 2 * count or body[1] != 2 * count:
            self._close()
            raise TransportProtocolError("byte count %d for %d registers" % (body[1], count), sent=True)
        return list(struct.unpack(">%dH" % count, body[2:]))

    def _close(self):
        with self._io:
            self._close_locked()

    def read_words(self, d_addr, count):
        """FC03."""
        return self._read_regs(3, d_addr, count)

    def read_input_words(self, d_addr, count):
        """FC04 (a mirror of FC03 in the clone class; UNKNOWN for this board)."""
        return self._read_regs(4, d_addr, count)

    def write_single(self, d_addr, value):
        """FC06, one register. Used for HOST_HB, STOP_REQ and MB_SEQ."""
        req = pdu_write_single_reg(self._reg(d_addr), value)
        body = self._xact(req)
        if body != req:
            self._close()
            raise TransportProtocolError("FC06 echo differs from the request", sent=True)

    def write_words(self, d_addr, values):
        """FC16 (0x10)."""
        if not 1 <= len(values) <= 123:
            raise ValueError("a Modbus register write is 1..123 registers")
        req = pdu_write_regs(self._reg(d_addr), values)
        body = self._xact(req)
        if body != req[:5]:
            self._close()
            raise TransportProtocolError("FC16 echo differs from the request", sent=True)

    def _read_bits(self, fc, addr, count):
        if not 1 <= count <= 2000:
            raise ValueError("a Modbus bit read is 1..2000 bits")
        body = self._xact(pdu_read(fc, addr, count))
        nb = (count + 7) // 8
        if len(body) != 2 + nb or body[1] != nb:
            self._close()
            raise TransportProtocolError("bad bit-read byte count", sent=True)
        return [(body[2 + i // 8] >> (i % 8)) & 1 for i in range(count)]

    def read_coils(self, addr, count):
        """FC01. Raw coil address (no D offset)."""
        return self._read_bits(1, addr, count)

    def read_discrete(self, addr, count):
        """FC02."""
        return self._read_bits(2, addr, count)

    def write_coil(self, addr, on):
        """FC05."""
        req = pdu_write_coil(addr, on)
        if self._xact(req) != req:
            self._close()
            raise TransportProtocolError("FC05 echo differs from the request", sent=True)

    def write_coils(self, addr, bits):
        """FC0F."""
        if not 1 <= len(bits) <= 1968:
            raise ValueError("a Modbus coil write is 1..1968 bits")
        req = pdu_write_coils(addr, bits)
        if self._xact(req) != req[:5]:
            self._close()
            raise TransportProtocolError("FC0F echo differs from the request", sent=True)


class Mc1eTransport(_BaseTransport):
    """MC protocol 1E, binary, word read and write only. UNVERIFIED LAYOUT: the constructor raises
    NotImplementedError unless allow_unverified=True, and every log line then says so. The bytes are the
    reconstruction (head-plc/tools/PROBE-README.md, frame table). A response with a nonzero end code closes the connection
    because the length of the abnormal tail is unknown."""
    name = "mc-1e"
    MAX_WORDS = 32

    def __init__(self, host=None, port=5551, offset=0, allow_unverified=False, connect_timeout=0.5,
                 request_timeout=0.25, channel_factory=None, label=""):
        if not allow_unverified:
            raise NotImplementedError("1E layout UNVERIFIED")
        super().__init__(host, port, channel_factory, connect_timeout, request_timeout, label)
        self.offset = offset

    def _log(self, msg):
        logging.getLogger("plc_link.mc1e").warning("[MC1E UNVERIFIED LAYOUT %s] %s", self.label, msg)

    def _xact(self, req, expect_sub, n_words):
        with self._io:
            if self._chan is None:
                self._connect_locked()
            chan = self._chan
            self.requests += 1
            sent = False
            self._log("request %s" % req.hex(" "))
            try:
                chan.send(req)
                sent = True
                deadline = chan.now() + self.request_timeout
                head = chan.recv_exact(2, deadline)
                if head[0] != (expect_sub | 0x80) or head[1] != 0:
                    self._close_locked()
                    raise TransportProtocolError("end code 0x%02X subheader 0x%02X (abnormal tail length unknown)" % (head[1], head[0]), sent=True)
                data = chan.recv_exact(2 * n_words, deadline) if n_words else b""
            except (TimeoutError, OSError) as exc:
                raise self._map_io_error(exc, sent) from exc
            self._log("response ok, %d data bytes" % len(data))
            return data

    def read_words(self, d_addr, count):
        if not 1 <= count <= self.MAX_WORDS:
            raise ValueError("a 1E word read is 1..32 words")
        data = self._xact(mc1e_frame(0x01, d_addr + self.offset, count), 0x01, count)
        return list(struct.unpack("<%dH" % count, data))

    def write_words(self, d_addr, values):
        if not 1 <= len(values) <= self.MAX_WORDS:
            raise ValueError("a 1E word write is 1..32 words")
        data = b"".join(struct.pack("<H", v & 0xFFFF) for v in values)
        self._xact(mc1e_frame(0x03, d_addr + self.offset, len(values), data), 0x03, 0)

    def write_single(self, d_addr, value):
        """1E has no single-register write: one point of a word write."""
        self.write_words(d_addr, [value])


# ------------------------------------------------------------------------------------------------
# Data
# ------------------------------------------------------------------------------------------------
@dataclasses.dataclass(frozen=True)
class Status:
    """One STATUS read (D100-D123), decoded. Every field is as the PLC reported it at time t."""
    t: float
    hb: int
    if_magic: int
    if_version: int
    layout_id: int
    state: int
    stop_cause: int
    stop_cause_name: str
    fault_code: int
    ack_seq: int
    ack_status: int
    last_error: int
    last_error_name: str
    error_axis: int
    done_seq: int
    reject_seq: int
    stop_epoch: int
    stop_req_count: int
    boot_count: int
    host_hb_age_ms: int
    active_wdog_ms: int
    active_valve_policy: int
    busy_mask: int
    fault_mask: int
    valve_cmd: int
    valve_state: int
    z_home_raw: int
    run_alive: bool
    stop_latched: bool
    armed: bool
    wdog_tripped: bool
    fault: bool

    @classmethod
    def decode(cls, C, words, t):
        A = C.A
        base = C.groups["STATUS"][0]

        def w(name):
            return words[getattr(A, name) - base]
        st = w("STATE")

        def bit(n):
            return bool(st >> C.ST[n] & 1)
        return cls(
            t=t, hb=w("PLC_HB"), if_magic=w("IF_MAGIC"), if_version=w("IF_VERSION"), layout_id=w("LAYOUT_ID"),
            state=st, stop_cause=w("STOP_CAUSE"), stop_cause_name=C.CAUSE_name.get(w("STOP_CAUSE"), "?"),
            fault_code=w("FAULT_CODE"), ack_seq=w("ACK_SEQ"), ack_status=w("ACK_STATUS"), last_error=w("LAST_ERROR"),
            last_error_name=C.E_name.get(w("LAST_ERROR"), "?"), error_axis=w("ERROR_AXIS"), done_seq=w("DONE_SEQ"),
            reject_seq=w("REJECT_SEQ"), stop_epoch=w("STOP_EPOCH"), stop_req_count=w("STOP_REQ_COUNT"),
            boot_count=w("BOOT_COUNT"), host_hb_age_ms=w("HOST_HB_AGE_MS"), active_wdog_ms=w("ACTIVE_WDOG_MS"),
            active_valve_policy=w("ACTIVE_VALVE_POLICY"), busy_mask=w("AXIS_BUSY_MASK"), fault_mask=w("AXIS_FAULT_MASK"),
            valve_cmd=w("VALVE_CMD"), valve_state=w("VALVE_STATE"), z_home_raw=w("Z_HOME_RAW"),
            run_alive=bit("RUN_ALIVE"), stop_latched=bit("STOP_LATCHED"), armed=bit("ARMED"),
            wdog_tripped=bit("WDOG_TRIPPED"), fault=bit("FAULT"))


@dataclasses.dataclass(frozen=True)
class AxisParams:
    target: int
    speed: int = 0
    accel: int = 0


@dataclasses.dataclass(frozen=True)
class AxisStatus:
    axis: int
    state: int
    err: int
    count: int
    busy: bool
    done: bool
    aborted: bool
    count_valid: bool
    fault: bool


@dataclasses.dataclass(frozen=True)
class ArmConfig:
    """The config words latched at ARM. Defaults are the regmap defaults; the four ceilings default to 0
    (unset), which the PLC refuses at ARM until the bench has measured them (CAP words)."""
    valve_policy: int = 0           # PENDING OWNER DECISION: 0 hold, 1 drop
    wdog_ms: int = 500
    z_limit_lo: int = -4200
    z_limit_hi: int = 0
    z_max_speed: int = 0
    z_max_accel: int = 0
    r_max_speed: int = 0
    r_max_accel: int = 0

    def words(self):
        out = [check_u16(self.valve_policy, "valve_policy"), check_u16(self.wdog_ms, "wdog_ms")]
        for name in ("z_limit_lo", "z_limit_hi"):
            out += split32(check_i32(getattr(self, name), name))
        for name in ("z_max_speed", "z_max_accel", "r_max_speed", "r_max_accel"):
            out += split32(check_u32(getattr(self, name), name))
        return out


@dataclasses.dataclass
class CommandResult:
    """outcome: ACCEPTED, REJECTED, UNCONFIRMED, REFUSED, RESTARTED or DROPPED (queued writer).
    Only ACCEPTED and REJECTED mean the PLC consumed the command and said so (ACK_SEQ == seq).
    REFUSED and DROPPED mean nothing was sent for this command. UNCONFIRMED means nobody knows."""
    outcome: str
    opcode: int
    opcode_name: str
    seq: int | None = None
    error: int = 0
    error_name: str = "OK"
    error_axis: int | None = None
    resends: int = 0
    writes_attempted: int = 0
    consumed: bool = False
    status: Status | None = None
    reason: str = ""
    axes: tuple = ()

    @property
    def accepted(self):
        return self.outcome == "ACCEPTED"


@dataclasses.dataclass
class DoneReport:
    done: bool
    reason: str
    axis_status: dict = dataclasses.field(default_factory=dict)
    status: Status | None = None


@dataclasses.dataclass
class StopReport:
    verdict: str                      # ACKNOWLEDGED | SENT NOT CONFIRMED | NOT SENT
    writes_acked: int = 0
    write_errors: tuple = ()
    stop_latched: bool | None = None
    stop_req: int | None = None
    stop_req_count: int | None = None
    state: int | None = None
    elapsed_s: float = 0.0
    detail: str = ""

    def __str__(self):
        return "%s (%s)" % (self.verdict, self.detail)


@dataclasses.dataclass
class OpenReport:
    main: bool = False
    stop: bool = False
    heartbeat: bool = False
    contract_ok: bool = True
    errors: dict = dataclasses.field(default_factory=dict)
    caps: dict | None = None
    status: Status | None = None

    @property
    def all_connections(self):
        """The contract needs three host connections (A6): main, stop door, link worker."""
        return self.main and self.stop and self.heartbeat


@dataclasses.dataclass(frozen=True)
class Health:
    flags: frozenset
    text: str

    def has(self, flag):
        return flag in self.flags


@dataclasses.dataclass
class Poll:
    status: Status | None
    health: Health
    error: str = ""


class _SystemClock:
    def monotonic(self):
        return time.monotonic()

    def sleep(self, seconds):
        if seconds > 0:
            time.sleep(seconds)


@dataclasses.dataclass
class _Inflight:
    seq: int
    code: int
    name: str
    mask: int
    args: tuple
    axes: dict
    axis_words: dict
    payload: list
    t_unresolved: float = 0.0       # when it last ended UNCONFIRMED (the age limit counts from here)
    gen: int = 0                    # the stop generation it was issued under


# ------------------------------------------------------------------------------------------------
# Heartbeat worker (H3): its own connection, independent of the request thread
# ------------------------------------------------------------------------------------------------
class HeartbeatWorker:
    """Adds 1 (mod 65536) to HOST_HB every period on its OWN connection. beat() is one step (tests call
    it, or schedule it on the fake clock); start() runs it on a thread against the real clock. A failed
    beat still advances the counter, so the next beat writes a new value (rewriting the same value
    counts as silence). It does NOT detect a hung request thread: it keeps beating while a nozzle is
    left down. Only the stop door or the E-stop catches that."""

    def __init__(self, transport, contract, clock=None, period_ms=100):
        self.transport, self.C = transport, contract
        self.clock = clock or _SystemClock()
        self.period_s = period_ms / 1000.0
        self.value = 0
        self.beats_ok = self.failures = self.consecutive_failures = 0
        self.last_ok = None
        self.last_error = None
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._thread = None

    def beat(self):
        with self._lock:
            self.value = (self.value + 1) & 0xFFFF
            try:
                self.transport.write_single(self.C.A.HOST_HB, self.value)
            except TransportError as exc:
                self.failures += 1
                self.consecutive_failures += 1
                self.last_error = exc
                return False
            self.beats_ok += 1
            self.consecutive_failures = 0
            self.last_ok = self.clock.monotonic()
            return True

    @property
    def running(self):
        return self._thread is not None and self._thread.is_alive()

    def start(self):
        if self._thread is not None:
            return
        self._stop.clear()
        self._thread = threading.Thread(target=self._run, name="plc-heartbeat", daemon=True)
        self._thread.start()

    def _run(self):
        """Fixed rate, not 'beat time plus a pause': the period does not stretch when a beat is slow."""
        nxt = time.monotonic()
        while not self._stop.is_set():
            self.beat()
            nxt += self.period_s
            now = time.monotonic()
            if nxt < now:                              # fell behind (a slow beat): restart the schedule, no burst
                nxt = now
            self._stop.wait(nxt - now)

    def stop(self):
        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=2.0)
        self._thread = None


# ------------------------------------------------------------------------------------------------
# The link
# ------------------------------------------------------------------------------------------------
class PlcLink:
    """Host semantics of the contract over any transport.

    main      commands and status polls (one lock: self._lock)
    stop      the stop door's OWN pre-opened connection (its own lock; the main lock is never taken)
    hb        the heartbeat worker's OWN connection
    Timing comes from regmap.json (all GUESS, tune at bench T9); pass timing={...} to override.

    Threads. open() starts the heartbeat worker and a door keeper (a periodic harmless read on the stop
    door's own connection, so a dead door is seen BEFORE the stop is pressed). Pass autostart_threads=False
    when the caller drives them itself (the tests drive them on a fake clock) and, if the heartbeat comes
    from elsewhere, external_heartbeat=True; otherwise health() carries HEARTBEAT_NOT_RUNNING.
    Distinct transports. main, stop and hb must be three different objects: a shared transport shares the
    io lock, so the stop would wait behind an in-flight request.
    """

    def __init__(self, main, stop=None, hb=None, regmap=None, clock=None, timing=None, name="head-plc",
                 refuse_motion_while_rehome_required=True, stop_confirm_window_s=0.15, stop_confirm_gap_s=0.02,
                 read_retry_max=3, autostart_threads=True, external_heartbeat=False, unresolved_max_age_s=None,
                 door_check_period_s=1.0):
        live = [t for t in (main, stop, hb) if t is not None]
        if len({id(t) for t in live}) != len(live):
            raise ValueError("main, stop and hb transports must be three distinct objects: a shared transport "
                             "shares its io lock, so the stop door would wait behind an in-flight request")
        rm = regmap if isinstance(regmap, dict) else load_regmap(regmap)
        self.C = Contract(rm)
        self.clock = clock or _SystemClock()
        self.T = types.SimpleNamespace(**{**self.C.timing, **(timing or {})})
        self.name = name
        self._main, self._stop_tr, self._hb_tr = main, stop, hb
        self.heartbeat = HeartbeatWorker(hb, self.C, self.clock, self.T.host_hb_period_ms) if hb is not None else None
        self.autostart_threads, self.external_heartbeat = autostart_threads, external_heartbeat
        # an UNCONFIRMED command older than this (counted from the UNCONFIRMED verdict) is never re-driven by
        # an unrelated send: about two ack windows (GUESS, tune at bench T9)
        self.unresolved_max_age_s = (2.0 * self.T.ack_wait_timeout_ms / 1000.0 if unresolved_max_age_s is None
                                     else float(unresolved_max_age_s))
        self.door_check_period_s = door_check_period_s
        self._lock = threading.Lock()              # the main link's lock
        self._stop_lock = threading.Lock()         # the door's lock: independent of _lock
        self._gen_lock = threading.Lock()
        self._stop_gen = 0                         # +1 for every send_stop(); a command issued before it never writes after it
        self._closed = False
        self._door_ok = None                       # None: never checked; True/False: the last door check
        self._door_count_seen = None               # STOP_REQ_COUNT as the door last read it (the baseline for the next stop)
        self._door_error = ""
        self._door_thread = None
        self._door_stop = threading.Event()
        self.refuse_motion_while_rehome_required = refuse_motion_while_rehome_required
        self.stop_confirm_window_s, self.stop_confirm_gap_s = stop_confirm_window_s, stop_confirm_gap_s
        self.read_retry_max = read_retry_max
        self.events = collections.deque(maxlen=1000)
        self.resolved_results = []                 # late results of commands that were once UNCONFIRMED
        self._stop_listeners = []
        # detection state (all under _lock)
        self._last = None
        self._caps = None
        self._missed = 0
        self._link_down = False
        self._main_gen = None
        self._boot_seen = None
        self._seen_stop_clear = False
        self._version_seen = None
        self._hb_ref = None
        self._frozen = False
        self._contract_bad = ""
        self._restart_pending = False
        self.restart_count = 0
        self._next_seq = 1
        self._inflight = None
        self._unresolved = None
        self.last_error = None

    # ----------------------------------------------------------------------------- construction helper
    @classmethod
    def modbus(cls, host, port=502, unit=1, offset=0, connect_timeout=0.5, request_timeout=0.25,
               stop_request_timeout=0.25, **kw):
        """Three Modbus TCP connections: main, stop door, heartbeat worker (assumption A6)."""
        require_ip_literal(host)

        def mk(role, rt):
            return ModbusTcpTransport(host, port, unit, offset, connect_timeout, rt, label=role)
        return cls(mk("main", request_timeout), mk("stop", stop_request_timeout), mk("hb", request_timeout), **kw)

    # ----------------------------------------------------------------------------- bookkeeping
    def _event(self, kind, text):
        self.events.append((self.clock.monotonic(), kind, text))
        log.info("%s %s: %s", self.name, kind, text)

    def close(self):
        """Stop the worker threads and close the connections. The main and heartbeat transports are shut for
        good (no later call reconnects them silently); open() reopens. The stop door's transport is only
        closed: a stop is never refused, so send_stop() still reconnects it."""
        self._closed = True
        self._door_stop.set()
        th = self._door_thread
        if th is not None and th is not threading.current_thread():
            th.join(timeout=2.0)
        self._door_thread = None
        if self.heartbeat is not None:
            self.heartbeat.stop()
        for tr in (self._main, self._hb_tr):
            if tr is not None:
                tr.shutdown()
        if self._stop_tr is not None:
            self._stop_tr.close()

    def _assert_host_owned(self, addr, count):
        for a in range(addr, addr + count):
            if a not in self.C.host_owned:
                raise OwnershipError("D%d is not a host-owned word: refusing to write it (H13)" % a)

    def _w_single(self, tr, addr, value):
        self._assert_host_owned(addr, 1)
        tr.write_single(addr, value)

    def _w_words(self, tr, addr, values):
        self._assert_host_owned(addr, len(values))
        tr.write_words(addr, values)

    # ----------------------------------------------------------------------------- open (H1, H2, H3)
    def open(self):
        """Connect every link. Order: heartbeat first (H3: it beats before any command), the stop door,
        then the main link (H1 contract check, H2 adopt ack_seq). Returns what worked and what did not;
        a failed connection is reported, never hidden."""
        rep = OpenReport()
        self._closed = False
        if self.heartbeat is not None:
            try:
                self._hb_tr.connect()
                rep.heartbeat = self.heartbeat.beat()
            except TransportError as exc:
                rep.errors["heartbeat"] = str(exc)
            if self.autostart_threads:
                self.heartbeat.start()               # H3: the worker beats from here on, before any command
        if self._stop_tr is not None:
            try:
                self._stop_tr.connect()
                rep.stop = True
            except TransportError as exc:
                rep.errors["stop"] = str(exc)
            self.check_door()                        # first look through the door: the STOP_REQ_COUNT baseline
            if self.autostart_threads:
                self._start_door_keeper()
        try:
            with self._lock:
                self._connect_main_locked()
                rep.status, rep.caps = self._last, self._caps
                bad = self._contract_bad
            rep.main = True
            if bad:                                  # H1: the PLC does not speak this contract; commands are refused
                rep.contract_ok = False
                rep.errors["contract"] = bad
        except TransportError as exc:
            rep.errors["main"] = str(exc)
        if not rep.all_connections:
            self._event("OPEN", "not all three connections are up: %s (the contract needs main, stop door and "
                        "heartbeat worker, assumption A6)" % (rep.errors or "a transport is not configured"))
        return rep

    def _connect_main_locked(self):
        self._main.connect()
        self._main_gen = self._main.generation
        st = self._read_status_locked(adopt=True)
        self._caps = self._read_caps_locked()
        return st

    def _read_caps_locked(self):
        a, n = self.C.groups["CAPS"]
        w = self._main.read_words(a, n)
        A = self.C.A
        return {"z_max_speed": join_u32(w[A.CAP_Z_MAX_SPEED - a], w[A.CAP_Z_MAX_SPEED - a + 1]),
                "z_max_accel": join_u32(w[A.CAP_Z_MAX_ACCEL - a], w[A.CAP_Z_MAX_ACCEL - a + 1]),
                "r_max_speed": join_u32(w[A.CAP_R_MAX_SPEED - a], w[A.CAP_R_MAX_SPEED - a + 1]),
                "r_max_accel": join_u32(w[A.CAP_R_MAX_ACCEL - a], w[A.CAP_R_MAX_ACCEL - a + 1])}

    # ----------------------------------------------------------------------------- status and detection
    def _note_miss(self, exc):
        self._missed += 1
        self.last_error = exc
        if self._missed >= self.T.link_lost_after_missed_polls and not self._link_down:
            self._link_down = True
            self._event("LINK_DOWN", "%d failed polls in a row (last: %s)" % (self._missed, exc))

    def _read_status_locked(self, adopt=False):
        a, n = self.C.groups["STATUS"]
        try:
            words = self._main.read_words(a, n)
        except TransportError as exc:
            self._note_miss(exc)
            raise
        st = Status.decode(self.C, words, self.clock.monotonic())
        reconnected = self._main.generation != self._main_gen
        self._main_gen = self._main.generation
        self._ingest(st, reconnected, adopt)
        return st

    def _ingest(self, st, reconnected, adopt):
        C = self.C
        if self._missed:
            if self._link_down:
                self._event("LINK_UP", "the PLC answers again")
            self._missed, self._link_down = 0, False
        bad = ""
        if st.if_magic != C.magic:
            bad = "IF_MAGIC 0x%04X, not 0x%04X: this is not the contract" % (st.if_magic, C.magic)
        elif st.if_version != C.version:
            bad = "IF_VERSION %d, expected %d" % (st.if_version, C.version)
        elif st.layout_id != C.layout_id:
            bad = "LAYOUT_ID 0x%04X, expected 0x%04X" % (st.layout_id, C.layout_id)
        self._contract_bad = bad
        prev = self._last
        reasons = []
        if prev is None:
            self._boot_seen, self._version_seen = st.boot_count, (st.if_version, st.layout_id)
        else:
            if st.boot_count != self._boot_seen:
                reasons.append("BOOT_COUNT %d->%d" % (self._boot_seen, st.boot_count))
            if self._seen_stop_clear and st.stop_cause == C.CAUSE["BOOT"]:
                reasons.append("STOP_CAUSE reads BOOT after the stop had been seen clear")
            # This link is the only mailbox writer and keeps depth one, so between two of its own reads the
            # PLC's ACK_SEQ can stay or advance by exactly one. Anything else (a step back, a jump forward, from
            # either half of the 16-bit range) means the PLC restarted or another writer exists.
            delta = (st.ack_seq - prev.ack_seq) & 0xFFFF
            if delta not in (0, 1):
                reasons.append("ACK_SEQ moved %d->%d (a step of %d, not 0 or 1)" % (prev.ack_seq, st.ack_seq, delta))
            if (st.if_version, st.layout_id) != self._version_seen:
                reasons.append("IF_VERSION or LAYOUT_ID changed")
        if reasons:
            self._flag_restart(reasons, st)
        if not st.stop_latched:
            self._seen_stop_clear = True
        # heartbeat frozen: the same PLC_HB for at least one poll period (H10)
        now = st.t
        if self._hb_ref is None or st.hb != self._hb_ref[0]:
            self._hb_ref = (st.hb, now)
            if self._frozen:
                self._event("PLC_RUNNING", "PLC_HB moves again (%d)" % st.hb)
            self._frozen = False
        elif now - self._hb_ref[1] >= self.T.status_poll_ms / 1000.0:
            if not self._frozen:
                self._event("PLC_STOPPED", "PLC_HB frozen at %d for %.0f ms while the PLC still answers%s" % (
                    st.hb, (now - self._hb_ref[1]) * 1000, " (RUN_ALIVE still set: a stale image)" if st.run_alive else ""))
            self._frozen = True
        if adopt:
            self._next_seq = seq_next(st.ack_seq)                 # H2: adopt the PLC's own acknowledged number
        elif reconnected:
            self._on_reconnect(st)
        self._last = st

    def _on_reconnect(self, st):
        if self._inflight is None and self._unresolved is None:
            self._next_seq = seq_next(st.ack_seq)
        self._event("RECONNECT", "main link reconnected; ack_seq %d adopted%s" % (
            st.ack_seq, "" if self._inflight is None and self._unresolved is None else " deferred (a command is unresolved)"))

    def _flag_restart(self, reasons, st):
        self._restart_pending = True
        self.restart_count += 1
        self._boot_seen = st.boot_count
        self._version_seen = (st.if_version, st.layout_id)
        self._seen_stop_clear = False
        self._next_seq = seq_next(st.ack_seq)
        if self._unresolved is not None:
            self._event("UNRESOLVED_VOID", "restart voids the unresolved command seq %d (the PLC re-initialised its mailbox; "
                        "whether it ran before the restart is unknown)" % self._unresolved.seq)
            self._unresolved = None
        self._event("RESTARTED", "PLC restart detected (%s): every count is unknown, every held part is presumed "
                    "dropped, rehome required, no job resumes by itself" % "; ".join(reasons))

    def acknowledge_restart(self):
        """The explicit host act that clears REHOME_REQUIRED (an operator has been told). Nothing else does."""
        self._restart_pending = False                 # one attribute store: it does not wait for an in-flight command
        self._event("RESTART_ACK", "restart acknowledged by the host")

    def poll(self):
        """ONE read of D100-D123: heartbeat, boot, state, ack, done, error, all in one request."""
        with self._lock:
            return self._poll_locked()

    def _poll_locked(self):
        if self._closed:
            return Poll(None, self._health_locked(), "LINK_CLOSED: close() was called; open() again")
        try:
            st = self._read_status_locked()
        except TransportError as exc:
            return Poll(None, self._health_locked(), str(exc))
        return Poll(st, self._health_locked())

    def health(self):
        """A snapshot of the flags, taken WITHOUT the main lock (it must not wait for an in-flight command
        and its retries). Each field is read once; two fields may be a moment apart."""
        return self._health_locked()

    def _health_locked(self):
        flags, parts = set(), []
        st = self._last
        if self._link_down:
            flags.add("LINK_DOWN")
            parts.append("LINK DOWN (%d failed polls)" % self._missed)
        elif self._missed:
            flags.add("LINK_DEGRADED")
            parts.append("link degraded (%d failed polls)" % self._missed)
        if st is not None and not self._link_down:
            if self._frozen:
                flags.add("PLC_STOPPED")
                parts.append("PLC STOPPED: answering but PLC_HB is frozen at %d" % st.hb)
            if st.wdog_tripped:
                flags.add("WDOG_TRIPPED")
                parts.append("host watchdog tripped")
            if st.stop_latched:
                flags.add("STOP_LATCHED")
                parts.append("stop latched (cause %s, epoch %d)" % (st.stop_cause_name, st.stop_epoch))
            if st.fault:
                flags.add("FAULT")
                parts.append("fault code %d" % st.fault_code)
        if self._restart_pending:
            flags.update(("RESTARTED", "REHOME_REQUIRED"))
            parts.append("PLC RESTARTED: counts unknown, rehome required")
        if self._contract_bad:
            flags.add("CONTRACT_MISMATCH")
            parts.append("contract mismatch: " + self._contract_bad)
        unresolved = self._unresolved
        if unresolved is not None:
            flags.add("UNRESOLVED_COMMAND")
            parts.append("command seq %d unresolved" % unresolved.seq)
        if self._stop_tr is not None and self._door_ok is False:
            flags.add("STOP_DOOR_DOWN")
            parts.append("STOP DOOR DOWN: %s" % (self._door_error or "the last door check failed"))
        if self.heartbeat is not None and not self.heartbeat.running and not self.external_heartbeat and not self._closed:
            flags.add("HEARTBEAT_NOT_RUNNING")
            parts.append("heartbeat worker not running: the PLC watchdog will trip")
        if self._closed:
            flags.add("LINK_CLOSED")
            parts.append("link closed")
        return Health(frozenset(flags), "; ".join(parts) or "ok")

    @property
    def status(self):
        return self._last

    @property
    def caps(self):
        return self._caps

    @property
    def next_seq(self):
        return self._next_seq

    @property
    def rehome_required(self):
        return self._restart_pending

    # ----------------------------------------------------------------------------- commands
    def _norm_axes(self, axes):
        out = {}
        for a, p in (axes or {}).items():
            if not isinstance(a, int) or not 0 <= a < self.C.n_axes:
                raise ValueError("axis index must be 0..%d" % (self.C.n_axes - 1))
            p = p if isinstance(p, AxisParams) else AxisParams(*p)
            if not -(1 << 31) <= p.target < (1 << 31):
                raise ValueError("TARGET must fit an i32")
            if not 0 <= p.speed < (1 << 32) or not 0 <= p.accel < (1 << 32):
                raise ValueError("SPEED and ACCEL must fit a u32")
            out[a] = p
        return out

    def _result(self, code, outcome, **kw):
        return CommandResult(outcome=outcome, opcode=code, opcode_name=self.C.OP_name.get(code, str(code)), **kw)

    def send_command(self, opcode, axes=None, args=(0, 0, 0, 0), *, issued_gen=None):
        """Send one mailbox command and return what the PLC said about it (never a claim that it was sent).
        axes: {axis index: AxisParams or (target, speed, accel)}; the mask is derived from it. Arguments
        outside 0..65535 raise ValueError (they are never masked into a different number).
        issued_gen: the stop generation the caller's request belongs to (QueuedWriter passes the one it saw
        at submit time); default is the generation now. If a stop is requested between that moment and the
        first write, nothing is written and the result is REFUSED."""
        code = self.C.op_code(opcode)
        axes = self._norm_axes(axes)
        args = tuple(args)
        if len(args) > 4:
            raise ValueError("a command carries at most four arguments, got %d" % len(args))
        args = tuple(check_u16(x, "argument %d" % i) for i, x in enumerate(args)) + (0,) * (4 - len(args))
        gen = self._stop_gen if issued_gen is None else issued_gen     # a stop requested after this line cancels the command
        with self._lock:
            return self._send_locked(code, axes, args, gen)

    def _refusal(self, code, axes, args):
        C = self.C
        if self._closed:
            return "LINK_CLOSED: close() was called; open() again"
        if self._contract_bad:
            return "contract mismatch: " + self._contract_bad
        if self._link_down or self._frozen or self._last is None:
            try:
                self._read_status_locked()                  # refresh before refusing on stale flags
            except TransportError:
                pass
        if self._link_down:
            return "LINK_DOWN: refusing new commands while the link is lost (H10)"
        if self._last is None:
            return "no status has ever been read: open() first"
        if self._frozen:
            return "PLC_STOPPED: PLC_HB is frozen, a command would never be consumed"
        if self._restart_pending and self.refuse_motion_while_rehome_required:
            name = C.OP_name.get(code)
            on_bits = code == C.OP["VALVE_SET"] and (args[0] & args[1]) != 0
            if name in ("MOVE_ABS", "MOVE_REL") or on_bits:
                return "REHOME_REQUIRED: the PLC restarted, counts are unknown and held parts are presumed dropped"
        return ""

    def _send_locked(self, code, axes, args, gen=None):
        C = self.C
        why = self._refusal(code, axes, args)
        if why:
            self._event("REFUSED", "%s: %s" % (C.OP_name.get(code, code), why))
            return self._result(code, "REFUSED", reason=why)
        if self._unresolved is not None:
            blocked = self._resolve_unresolved_locked()
            if blocked is not None:
                return self._result(code, "REFUSED", reason="UNRESOLVED_COMMAND: " + blocked)
        if gen is not None and gen != self._stop_gen:
            # The last look before the first byte. A stop requested after this point can still overtake the
            # write by microseconds; the PLC's own STOP_LATCHED refusal covers that, this closes the rest.
            why = "STOP_REQUESTED: a stop was requested after this command was issued; nothing was written"
            self._event("REFUSED", "%s: %s" % (C.OP_name.get(code, code), why))
            return self._result(code, "REFUSED", reason=why)
        seq = self._next_seq
        mask, axis_words, payload = build_command(C, seq, code, axes, args)
        inf = _Inflight(seq, code, C.OP_name.get(code, str(code)), mask, args, axes, axis_words, payload,
                        gen=self._stop_gen if gen is None else gen)
        self._inflight = inf
        try:
            return self._drive_locked(inf)
        finally:
            self._inflight = None

    def _write_command_locked(self, inf):
        """H4: (1) AX_CMD per axis, (2) MB_OPCODE..MB_CHECK in one request, (3) responses in hand,
        (4) MB_SEQ alone. Returns the number of writes that got a response, or -1 on a failure."""
        C, A = self.C, self.C.A
        n = 0
        try:
            for a in sorted(inf.axes):
                self._w_words(self._main, C.ax_cmd(a), inf.axis_words[a])
                n += 1
            self._w_words(self._main, A.MB_OPCODE, inf.payload)
            n += 1
            self._w_single(self._main, A.MB_SEQ, inf.seq)
            n += 1
        except TransportError as exc:
            self.last_error = exc
            self._event("WRITE_FAILED", "seq %d %s after %d acknowledged writes: %s (ambiguous: resend only the same seq)" % (
                inf.seq, inf.name, n, exc))
            return -1
        return n

    def _read_ack_retry_locked(self):
        """Read STATUS, reconnecting through the transport, a bounded number of times."""
        for i in range(self.read_retry_max):
            try:
                return self._read_status_locked()
            except TransportError:
                self.clock.sleep(self.T.status_poll_while_command_pending_ms / 1000.0)
        return None

    def _wait_ack_locked(self, inf):
        """Poll until ACK_SEQ equals inf.seq, the ack window ends, or something impossible shows up."""
        deadline = self.clock.monotonic() + self.T.ack_wait_timeout_ms / 1000.0
        gap = self.T.status_poll_while_command_pending_ms / 1000.0
        epoch = self.restart_count
        while True:
            try:
                st = self._read_status_locked()
            except TransportError:
                st = None
            if self.restart_count != epoch:
                return "RESTART", st
            if st is not None:
                if st.ack_seq == inf.seq:
                    return "ACK", st
                if st.ack_seq != seq_prev(inf.seq):
                    return "FOREIGN", st
            if self.clock.monotonic() + gap > deadline:
                return "TIMEOUT", st
            self.clock.sleep(gap)

    def _drive_locked(self, inf):
        resends, attempted = 0, 0
        epoch = self.restart_count
        wrote = self._write_command_locked(inf)
        attempted += max(wrote, 0)
        while True:
            verdict, st = ("TIMEOUT", None) if wrote < 0 else self._wait_ack_locked(inf)
            if verdict == "RESTART" or self.restart_count != epoch:
                return self._result(inf.code, "RESTARTED", seq=inf.seq, resends=resends, writes_attempted=attempted,
                                    reason="the PLC restarted while the command was in flight: whether it ran is unknown",
                                    axes=tuple(sorted(inf.axes)))
            if verdict == "ACK":
                return self._finish_locked(inf, resends, attempted)
            # H7: no ack in the window (or a failed write): read ACK_SEQ, reconnecting if needed
            st = self._read_ack_retry_locked()
            if self.restart_count != epoch:
                return self._result(inf.code, "RESTARTED", seq=inf.seq, resends=resends, writes_attempted=attempted,
                                    reason="the PLC restarted while the command was in flight: whether it ran is unknown",
                                    axes=tuple(sorted(inf.axes)))
            if st is None:
                return self._unconfirmed_locked(inf, resends, attempted, "the PLC did not answer the ACK_SEQ read")
            if st.ack_seq == inf.seq:
                return self._finish_locked(inf, resends, attempted)
            if st.ack_seq == seq_prev(inf.seq):
                if resends >= self.T.command_resend_max:
                    return self._unconfirmed_locked(inf, resends, attempted, "no ack after %d resends" % resends)
                if inf.gen != self._stop_gen:
                    return self._unconfirmed_locked(inf, resends, attempted, "a stop was requested while it was in flight: "
                                                    "not resending it")
                resends += 1
                self._event("RESEND", "seq %d %s: not consumed (ack_seq %d), rewriting identical content, resend %d" % (
                    inf.seq, inf.name, st.ack_seq, resends))
                wrote = self._write_command_locked(inf)
                attempted += max(wrote, 0)
                continue
            # anything else: the PLC restarted or another writer exists (H7 -> H9) and we adopt
            self._event("FOREIGN_ACK", "ack_seq %d is neither %d nor %d: restart or another writer; adopting" % (
                st.ack_seq, inf.seq, seq_prev(inf.seq)))
            self._next_seq = seq_next(st.ack_seq)
            return self._result(inf.code, "RESTARTED" if self._restart_pending else "UNCONFIRMED", seq=inf.seq,
                                resends=resends, writes_attempted=attempted, axes=tuple(sorted(inf.axes)),
                                reason="ACK_SEQ %d is neither the sent seq nor the one before: restart or another writer" % st.ack_seq)

    def _unconfirmed_locked(self, inf, resends, attempted, why):
        inf.t_unresolved = self.clock.monotonic()
        self._unresolved = inf
        self._event("UNCONFIRMED", "seq %d %s: %s. The SEQ may still be consumed; it blocks the next command until resolved" % (
            inf.seq, inf.name, why))
        return self._result(inf.code, "UNCONFIRMED", seq=inf.seq, resends=resends, writes_attempted=attempted,
                            reason=why, axes=tuple(sorted(inf.axes)))

    def _finish_locked(self, inf, resends, attempted):
        """H6: ACK_SEQ equals the SEQ. Read the result group once more and use the second read."""
        C = self.C
        st2 = None
        for _ in range(self.read_retry_max):
            try:
                st2 = self._read_status_locked()
                break
            except TransportError:
                self.clock.sleep(self.T.status_poll_while_command_pending_ms / 1000.0)
        self._next_seq = seq_next(inf.seq)               # consumed: the SEQ is spent either way
        self._unresolved = None
        if st2 is None:
            return self._result(inf.code, "UNCONFIRMED", seq=inf.seq, resends=resends, writes_attempted=attempted, consumed=True,
                                reason="ACK_SEQ equalled the SEQ but the confirm read failed: the result group may have been torn",
                                axes=tuple(sorted(inf.axes)))
        if st2.ack_seq != inf.seq:
            return self._result(inf.code, "RESTARTED" if self._restart_pending else "UNCONFIRMED", seq=inf.seq, resends=resends,
                                writes_attempted=attempted, status=st2, axes=tuple(sorted(inf.axes)),
                                reason="ACK_SEQ changed between the ack read and the confirm read")
        accepted = st2.ack_status == C.ACKST["ACCEPTED"] and st2.last_error == 0
        return self._result(
            inf.code, "ACCEPTED" if accepted else "REJECTED", seq=inf.seq, error=st2.last_error,
            error_name=st2.last_error_name, error_axis=None if st2.error_axis == C.error_axis_none else st2.error_axis,
            resends=resends, writes_attempted=attempted, consumed=True, status=st2, axes=tuple(sorted(inf.axes)))

    def _resolve_unresolved_locked(self):
        """H5 and H7 for a command that ended UNCONFIRMED. Returns None when the way is clear, else a reason."""
        inf = self._unresolved
        epoch = self.restart_count
        stale = self._stale_reason(inf)
        st = self._read_ack_retry_locked()
        if self._unresolved is None or self.restart_count != epoch:
            return None                                          # a restart voided it (event written)
        if st is None:
            return "seq %d has not been resolved and the PLC does not answer" % inf.seq
        if st.ack_seq == inf.seq:
            res = self._finish_locked(inf, 0, 0)
            self.resolved_results.append(res)
            self._event("RESOLVED", "seq %d %s was consumed after all: %s" % (inf.seq, inf.name, res.outcome))
            return None
        if st.ack_seq == seq_prev(inf.seq) and stale:
            # The PLC has NOT consumed it. Re-driving it now would execute a command the caller was told
            # nobody could confirm, at a time nobody chose. Never as a side effect of an unrelated send.
            msg = ("STALE: seq %d %s was never confirmed and %s. It is NOT re-driven by an unrelated command. "
                   "send_stop(), then resolve_stale() (the PLC consumes it under the stop latch), then CLEAR_FAULT "
                   "and ARM" % (inf.seq, inf.name, stale))
            self._event("STALE_UNRESOLVED", msg)
            return msg
        if st.ack_seq == seq_prev(inf.seq):
            self._inflight = inf
            res = self._drive_locked(inf)
            self._inflight = None
            if res.outcome in ("ACCEPTED", "REJECTED"):
                self.resolved_results.append(res)
                return None
            return "seq %d still unresolved (%s)" % (inf.seq, res.reason)
        self._unresolved = None
        self._next_seq = seq_next(st.ack_seq)
        self._event("FOREIGN_ACK", "unresolved seq %d dropped: ack_seq is %d" % (inf.seq, st.ack_seq))
        return None

    def _stale_reason(self, inf):
        """Why an unresolved command may no longer be re-driven, or '' if it still may."""
        if inf.gen != self._stop_gen:
            return "a stop was requested after it was issued"
        age = self.clock.monotonic() - inf.t_unresolved
        if age > self.unresolved_max_age_s:
            return "it has been unresolved for %.1f s (limit %.1f s)" % (age, self.unresolved_max_age_s)
        return ""

    def resolve_stale(self):
        """The only way past a stale UNCONFIRMED command. It sends the stop through the door FIRST and only if
        that is ACKNOWLEDGED re-drives the old command (identical content, same SEQ) into the latched PLC, which
        consumes it and refuses anything that moves or energises (STOP_LATCHED). Afterwards the operator needs
        CLEAR_FAULT and ARM. Returns None when nothing is unresolved, else a CommandResult: REFUSED when the
        stop could not be confirmed (nothing was written), otherwise whatever the PLC said about the old SEQ.
        Commands that are not gated by the latch (NOP, DISARM, valve-off, SET_COUNT) DO execute when consumed:
        read the command named in the unresolved event before calling this.
        The re-drive does not pass _refusal, so a subclass that has a rule for new commands applies it to the stale
        one through _resolve_refusal(), which is asked under the link lock, after the stop and immediately before the
        first byte; a non-empty answer returns REFUSED with that reason, leaves the command unresolved and writes
        nothing (the stop has already gone). The base link has no such rule."""
        inf = self._unresolved
        if inf is None:
            return None
        rep = self.send_stop()
        if rep.verdict != ACKNOWLEDGED:
            return self._result(inf.code, "REFUSED", seq=inf.seq, axes=tuple(sorted(inf.axes)),
                                reason="the stop was not confirmed (%s): the stale command is not driven into a PLC that may be running" % rep)
        with self._lock:
            inf = self._unresolved
            if inf is None:
                return None
            why = self._resolve_refusal(inf)
            if why:
                self._event("RESOLVE_REFUSED", "seq %d %s: %s; the stale command is not re-driven" % (inf.seq, inf.name, why))
                return self._result(inf.code, "REFUSED", seq=inf.seq, axes=tuple(sorted(inf.axes)), reason=why)
            self._inflight = inf
            try:
                res = self._drive_locked(inf)
            finally:
                self._inflight = None
            if res.outcome in ("ACCEPTED", "REJECTED"):
                self.resolved_results.append(res)
                self._event("RESOLVED", "stale seq %d %s consumed under the stop latch: %s %s" % (
                    inf.seq, inf.name, res.outcome, res.error_name))
            return res

    def _resolve_refusal(self, inf):
        """Why the stale command `inf` must not be re-driven now, or '' (the base link has no reason). resolve_stale() asks it under
        the link lock, after the stop and immediately before the re-drive, which reaches _drive_locked without passing _refusal."""
        return ""

    # ---- convenience commands (each is one send_command)
    def nop(self):
        return self.send_command("NOP")

    def disarm(self):
        return self.send_command("DISARM")

    def stop_all(self):
        """The STOP_ALL opcode through the mailbox. It can be refused for protocol reasons (SEQ_GAP, CHECK).
        The stop that has no protocol to fail is send_stop(). With a command unresolved the mailbox cannot be
        used at all (the PLC still expects the old SEQ), so the stop goes through the door and the result is
        REFUSED for the mailbox command, with the door's report in the reason."""
        if self._unresolved is not None:
            rep = self.send_stop()
            return self._result(self.C.OP["STOP_ALL"], "REFUSED", reason=(
                "UNRESOLVED_COMMAND: seq %d is unresolved so the mailbox is unusable; the stop was sent through "
                "the stop door instead: %s. Then resolve_stale()" % (self._unresolved.seq if self._unresolved else -1, rep)))
        return self.send_command("STOP_ALL")

    def clear_fault(self, epoch):
        """H11: epoch is the STOP_EPOCH the host last read and showed to a person."""
        return self.send_command("CLEAR_FAULT", args=(epoch, 0, 0, 0))

    def set_count(self, axes):
        return self.send_command("SET_COUNT", axes)

    def move_abs(self, axes):
        return self.send_command("MOVE_ABS", axes)

    def move_rel(self, axes):
        return self.send_command("MOVE_REL", axes)

    def valve_set(self, mask, value):
        return self.send_command("VALVE_SET", args=(mask, value, 0, 0))

    def write_config(self, cfg):
        """D144-D158 in one request (14 config words and CFG_CHECK). Takes effect at the next ARM."""
        words = cfg.words()
        full = words + [check_word(words, self.C.seed)]
        if self._hb_tr is not None:
            need = 2 * self.T.host_hb_period_ms + 1000.0 * getattr(self._hb_tr, "request_timeout", 0.0)
            if cfg.wdog_ms < need:
                self._event("WDOG_MARGIN", "CFG_WDOG_MS %d ms is below 2 x heartbeat period + one request timeout (%.0f ms): "
                            "one slow heartbeat request and the PLC watchdog trips. Choose the timeouts at bench T9." % (
                                cfg.wdog_ms, need))
        with self._lock:
            try:
                self._w_words(self._main, self.C.A.CFG_VALVE_POLICY, full)
            except TransportError as exc:
                self.last_error = exc
                return False
        return True

    def arm(self, cfg=None):
        """Optionally write the config, then ARM. The PLC refuses it while any CAP word is 0."""
        if cfg is not None and not self.write_config(cfg):
            return self._result(self.C.OP["ARM"], "REFUSED", reason="the config write failed")
        return self.send_command("ARM")

    # ----------------------------------------------------------------------------- axis status and done
    def read_axis_status(self, axes=None):
        C = self.C
        want = sorted(range(C.n_axes) if axes is None else axes)
        out = {}
        with self._lock:
            for group in ("AXSTAT_Z", "AXSTAT_R"):
                a0, n = C.groups[group]
                mine = [a for a in want if a0 <= C.ax_status(a) < a0 + n]
                if not mine:
                    continue
                words = self._main.read_words(a0, n)
                for a in mine:
                    o = C.ax_status(a) - a0
                    s = words[o]
                    out[a] = AxisStatus(
                        axis=a, state=s, err=words[o + 1], count=join_i32(words[o + 2], words[o + 3]),
                        busy=bool(s >> C.AXB["BUSY"] & 1), done=bool(s >> C.AXB["DONE"] & 1),
                        aborted=bool(s >> C.AXB["ABORTED"] & 1), count_valid=bool(s >> C.AXB["COUNT_VALID"] & 1),
                        fault=bool(s >> C.AXB["FAULT"] & 1))
        return out

    def wait_done(self, result, timeout_s=5.0):
        """H8: a move is reported done only when DONE_SEQ has reached the SEQ (serial compare), every named
        axis has DONE set and ABORTED, BUSY and FAULT clear. Even then it is a COMMANDED count."""
        if result.outcome != "ACCEPTED":
            return DoneReport(False, "command was not accepted (%s)" % result.outcome)
        deadline = self.clock.monotonic() + timeout_s
        epoch = self.restart_count
        while True:
            with self._lock:
                try:
                    st = self._read_status_locked()
                except TransportError:
                    st = None
            if self.restart_count != epoch:
                return DoneReport(False, "RESTARTED")
            if st is not None and seq_reached(st.done_seq, result.seq):
                try:
                    ax = self.read_axis_status(result.axes) if result.axes else {}
                except TransportError:
                    ax = None
                if ax is not None:
                    if any(a.aborted for a in ax.values()):
                        return DoneReport(False, "ABORTED", ax, st)
                    if any(a.fault for a in ax.values()):
                        return DoneReport(False, "FAULT", ax, st)
                    if all(a.done and not a.busy for a in ax.values()):
                        return DoneReport(True, "done (a commanded count, not a measured position)", ax, st)
            if self.clock.monotonic() >= deadline:
                return DoneReport(False, "TIMEOUT" if st is not None else "LINK_DOWN", status=st)
            self.clock.sleep(self.T.axis_poll_busy_ms / 1000.0)

    # ----------------------------------------------------------------------------- the stop door (H12)
    def add_stop_listener(self, fn):
        """fn(reason) is called when a stop is requested, AFTER the door writes and before the readback (the
        PLC gets the stop first). A listener must be quick and must never block, wait for a lock or call back
        into this link: it runs on the thread that is stopping the machine. Its exceptions are logged and
        swallowed."""
        self._stop_listeners.append(fn)

    def _run_stop_listeners(self):
        for fn in list(self._stop_listeners):
            try:
                fn("stop requested")
            except Exception:                               # a listener must never stand in the way of a stop
                log.exception("stop listener failed")

    def check_door(self):
        """One harmless read of STATUS on the stop door's OWN connection (reconnecting it if it is down), so a
        dead door is reported through health() as STOP_DOOR_DOWN before the stop is pressed, and so the
        STOP_REQ_COUNT baseline stays fresh. Skipped while a stop is in progress. It can hold the door's
        transport for at most one connect or request timeout, which is also the most it can ever delay a
        stop. Returns True when the door answered."""
        tr = self._stop_tr
        if tr is None:
            return False
        if not self._stop_lock.acquire(blocking=False):
            return bool(self._door_ok)                     # a stop is using the door right now
        try:
            a0, n = self.C.groups["STATUS"]
            try:
                if not tr.is_open:
                    tr.connect()
                words = tr.read_words(a0, n)
            except TransportError as exc:
                if self._door_ok is not False:
                    self._event("DOOR_DOWN", "the stop door's connection failed: %s. A stop pressed now may not get through; "
                                "the next check reconnects it" % exc)
                self._door_ok, self._door_error = False, str(exc)
                return False
            except Exception as exc:                        # a bug must show as a dead door, never as a dead thread
                self._door_ok, self._door_error = False, "%s: %s" % (type(exc).__name__, exc)
                return False
            self._door_count_seen = words[self.C.A.STOP_REQ_COUNT - a0]
            if self._door_ok is False:
                self._event("DOOR_UP", "the stop door answers again")
            self._door_ok, self._door_error = True, ""
            return True
        finally:
            self._stop_lock.release()

    def _start_door_keeper(self):
        if self._door_thread is not None and self._door_thread.is_alive():
            return
        self._door_stop.clear()
        self._door_thread = threading.Thread(target=self._door_loop, name="plc-door-keeper", daemon=True)
        self._door_thread.start()

    def _door_loop(self):
        while not self._door_stop.wait(self.door_check_period_s):
            self.check_door()

    def send_stop(self):
        """Idempotent software stop on the door's OWN connection and lock. Writes STOP_REQ = 1 twice with
        single-register writes (no read first, nothing else), then reads STATE, STOP_REQ and STOP_REQ_COUNT.
        ACKNOWLEDGED only when STOP_LATCHED is set, STOP_REQ reads 0 AND this stop is evidenced as consumed:
        at least one write was acknowledged, or STOP_REQ_COUNT moved since the door last read it. A latch left
        by an earlier stop proves nothing. SENT NOT CONFIRMED when bytes may have left but the readback does
        not prove it. NOT SENT when nothing left this host. Never takes the main link's lock, never queues,
        never waits on the main thread. Order: the stop generation moves first (commands issued earlier never
        write after it), then the door writes, then the stop listeners (queued writers drop their work), then
        the readback. Not a safety function: it reaches only this PLC, through a network and a scan."""
        t0 = self.clock.monotonic()
        with self._gen_lock:
            self._stop_gen += 1
        tr = self._stop_tr
        if tr is None:
            self._run_stop_listeners()
            return StopReport(NOT_SENT, detail="no dedicated stop link is configured; the main link is never used for the door")
        A = self.C.A
        with self._stop_lock:
            acked, errs, maybe_sent = 0, [], False
            for _ in range(int(self.T.stop_door_writes)):
                try:
                    tr.write_single(A.STOP_REQ, 1)
                    acked += 1
                except TransportError as exc:
                    errs.append(str(exc))
                    if exc.sent is not False:
                        maybe_sent = True
                except Exception as exc:                    # not a transport error: still a verdict, never an exception
                    errs.append("%s: %s" % (type(exc).__name__, exc))
                    maybe_sent = True                       # unknown, so assume bytes may have left
        self._run_stop_listeners()
        if acked == 0 and not maybe_sent:
            rep = StopReport(NOT_SENT, 0, tuple(errs), elapsed_s=self.clock.monotonic() - t0,
                             detail="no stop write left this host: " + "; ".join(errs))
            self._event("STOP", str(rep))
            return rep
        with self._stop_lock:
            rep = self._stop_readback(tr, acked, errs, t0)
        self._event("STOP", str(rep))
        return rep

    def _stop_readback(self, tr, acked, errs, t0):
        C, A = self.C, self.C.A
        a0, n = C.groups["STATUS"]
        deadline = self.clock.monotonic() + self.stop_confirm_window_s
        base = self._door_count_seen                  # STOP_REQ_COUNT as the door last saw it (None: never)
        state = req = count = None
        latched = None
        while True:
            try:
                words = tr.read_words(a0, n)
                req = tr.read_words(A.STOP_REQ, 1)[0]
                state = words[A.STATE - a0]
                count = words[A.STOP_REQ_COUNT - a0]
                latched = bool(state >> C.ST["STOP_LATCHED"] & 1)
                moved = base is not None and count != base
                if latched and req == 0 and count >= 1 and (acked >= 1 or moved):
                    self._door_count_seen = count
                    return StopReport(ACKNOWLEDGED, acked, tuple(errs), True, req, count, state, self.clock.monotonic() - t0,
                                      "stop latched in the PLC, STOP_REQ consumed (%d consumed since boot; %s)" % (
                                          count, "%d write(s) acknowledged" % acked if acked else "STOP_REQ_COUNT moved %s -> %d" % (base, count)))
            except TransportError as exc:
                errs.append("readback: %s" % exc)
            except Exception as exc:
                errs.append("readback: %s: %s" % (type(exc).__name__, exc))
            if self.clock.monotonic() + self.stop_confirm_gap_s > deadline:
                break
            self.clock.sleep(self.stop_confirm_gap_s)
        if count is not None:
            self._door_count_seen = count
        why = "write(s) acknowledged: %d; readback " % acked
        if state is None:
            why += "failed"
        else:
            why += "STOP_LATCHED=%s STOP_REQ=%s STOP_REQ_COUNT=%s (door's earlier count %s) does not prove this stop" % (
                latched, req, count, base)
        return StopReport(SENT_NOT_CONFIRMED, acked, tuple(errs), latched, req, count, state, self.clock.monotonic() - t0, why)


# ------------------------------------------------------------------------------------------------
# Queued writer: the blocking-versus-queued decision (docs/HEAD-PLC.md section 4.5)
# ------------------------------------------------------------------------------------------------
@dataclasses.dataclass
class Ticket:
    """What submit() returns. state is QUEUED, RUNNING, FINISHED, DROPPED, CANCELLED or NOT_QUEUED, never
    'sent'. FINISHED means the worker is done with it, NOT that the PLC accepted it: the future carries the
    CommandResult (ACCEPTED or REJECTED: the PLC said so; UNCONFIRMED; REFUSED; RESTARTED; or DROPPED: it was
    never sent because a stop was requested, the queue was flushed, or it grew stale)."""
    id: int
    state: str
    future: concurrent.futures.Future
    label: str = ""
    queued_at: float = 0.0

    @property
    def queued(self):
        return self.state == "QUEUED"

    def __str__(self):
        return "ticket %d: %s (not sent)" % (self.id, self.state) if self.queued else "ticket %d: %s" % (self.id, self.state)


@dataclasses.dataclass
class _Job:
    ticket: Ticket
    code: int
    axes: object
    args: tuple
    link_gen: int        # the link's stop generation when it was submitted (send_command refuses it after a stop)
    gen: int             # this writer's own stop generation when it was submitted


class QueuedWriter:
    """Mailbox commands go to a queue serviced by one worker; the caller gets a Ticket with 'queued'
    semantics and a Future. A stop requested through the link drops everything still queued (a queued
    motion command must not run after a stop): the stop listener only bumps a generation and empties the
    queue, and the dropped futures are settled on another thread, because settling a Future runs the
    caller's done-callbacks inline and a callback must never run on the thread that is stopping the machine.
    A job that was popped just before the stop is caught by the generation check, here and again in
    PlcLink._send_locked. A job older than max_age_s when it reaches the front is dropped as stale (GUESS,
    tune at bench). A caller that cancels its future is skipped. Stops themselves are never queued: use
    link.send_stop(). `resolver` runs the settling of dropped futures (default: a short-lived daemon thread;
    pass `lambda fn: fn()` to settle inline, which the tests do)."""

    def __init__(self, link, max_queue=32, max_age_s=5.0, resolver=None):
        self.link = link
        self.max_age_s = max_age_s
        self._q = queue.Queue(maxsize=max_queue)
        self._ids = 0
        self._id_lock = threading.Lock()
        self._gen = 0
        self._gen_lock = threading.Lock()
        self._thread = None
        self._stop = threading.Event()
        self._dropping = threading.Lock()
        self._resolver = resolver or self._resolve_on_thread
        link.add_stop_listener(self._on_stop)

    @staticmethod
    def _resolve_on_thread(fn):
        threading.Thread(target=fn, name="plc-queue-resolve", daemon=True).start()

    @staticmethod
    def _settle(fut, result=None, exc=None):
        """Deliver a result or an exception. A future the caller cancelled (or that is already settled) raises
        InvalidStateError: that is not an error of ours, and it must never kill the worker or abort a flush."""
        try:
            if exc is not None:
                fut.set_exception(exc)
            else:
                fut.set_result(result)
        except concurrent.futures.InvalidStateError:
            pass
        except Exception:
            log.exception("a done-callback of a queued command raised")

    def submit(self, opcode, axes=None, args=(0, 0, 0, 0), label=""):
        with self._id_lock:
            self._ids += 1
            tid = self._ids
        fut = concurrent.futures.Future()
        code = self.link.C.op_code(opcode)
        ticket = Ticket(tid, "QUEUED", fut, label, self.link.clock.monotonic())
        job = _Job(ticket, code, axes, args, self.link._stop_gen, self._gen)
        try:
            self._q.put_nowait(job)
        except queue.Full:
            ticket.state = "NOT_QUEUED"
            self._settle(fut, self.link._result(code, "REFUSED", reason="the write queue is full"))
        return ticket

    def _dropped(self, job, reason):
        """Mark a job dropped and return (future, result) to settle. No callbacks run here."""
        job.ticket.state = "DROPPED"
        return job.ticket.future, self.link._result(job.code, "DROPPED", reason=reason)

    def _drain(self, reason):
        out = []
        with self._dropping:
            while True:
                try:
                    job = self._q.get_nowait()
                except queue.Empty:
                    return out
                out.append(self._dropped(job, "%s: never sent" % reason))

    def _run_one(self, job):
        ticket = job.ticket
        if not ticket.future.set_running_or_notify_cancel():           # the caller cancelled it while it waited
            ticket.state = "CANCELLED"
            return
        if job.gen != self._gen:
            self._settle(*self._dropped(job, "a stop was requested while it waited: never sent"))
            return
        age = self.link.clock.monotonic() - ticket.queued_at
        if age > self.max_age_s:
            self._settle(*self._dropped(job, "stale: queued %.1f s ago, never sent" % age))
            return
        ticket.state = "RUNNING"
        try:
            res = self.link.send_command(job.code, job.axes, job.args, issued_gen=job.link_gen)
        except Exception as exc:
            ticket.state = "FINISHED"
            self._settle(ticket.future, exc=exc)
            return
        ticket.state = "FINISHED"
        self._settle(ticket.future, res)

    def flush(self, reason="flushed"):
        """Drop everything queued, settling the futures on THIS thread. Returns how many."""
        dropped = self._drain(reason)
        for fut, res in dropped:
            self._settle(fut, res)
        return len(dropped)

    def _on_stop(self, reason):
        with self._gen_lock:
            self._gen += 1                                              # whatever was popped before this is caught in _run_one
        dropped = self._drain(reason)
        if dropped:
            def settle_all():
                for fut, res in dropped:
                    self._settle(fut, res)
            self._resolver(settle_all)

    def pump(self, max_jobs=None):
        """Run queued jobs on the calling thread (deterministic tests). Returns how many were handled."""
        n = 0
        while max_jobs is None or n < max_jobs:
            try:
                job = self._q.get_nowait()
            except queue.Empty:
                break
            self._run_one(job)
            n += 1
        return n

    def start(self):
        if self._thread is not None:
            return
        self._stop.clear()
        self._thread = threading.Thread(target=self._worker, name="plc-queued-writer", daemon=True)
        self._thread.start()

    def _worker(self):
        while not self._stop.is_set():
            try:
                job = self._q.get(timeout=0.05)
            except queue.Empty:
                continue
            try:
                self._run_one(job)
            except Exception:                                           # one bad job must not kill the thread
                log.exception("queued writer: job %d failed outside send_command", job.ticket.id)

    def stop(self):
        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=2.0)
        self._thread = None
        self.flush("writer stopped")

    @property
    def depth(self):
        return self._q.qsize()


if __name__ == "__main__":
    print(__doc__)
