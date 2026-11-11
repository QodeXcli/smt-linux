#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""plc_probe.py  First-contact probe for the F3U48-30-16H clone PLC (Ethernet).

STATUS
  NOT RUN ON THE TARGET. This file has only ever been run against local loopback mock servers
  (test_plc_probe.py). It has never touched the real board. No PLC and no GX Works2 existed where
  it was written. Anything that depends on how the clone really behaves is marked CLONE-DEPENDENT.

PURPOSE
  hamed runs it on a SEPARATE LAPTOP wired straight to the PLC (dedicated NIC, no router) with every
  output wire, motor, driver, valve coil and sensor disconnected. It finds out which Ethernet
  protocol the board speaks and records what came back (hex), the latency and the connection
  behaviour. Nobody has those facts today. Stdlib only. Run it as:  python3 -I plc_probe.py ...

READ-ONLY IS AN INTENTION ON UNDOCUMENTED FIRMWARE, NOT A GUARANTEE
  This file has no builder for any request that changes PLC state and no RUN or STOP command.
  Every outgoing frame passes one allow-list guard (check_read_only) in one send function
  (send_checked). That is a statement about this code. It says nothing about how the board's
  firmware treats a read request it may misparse.

FRAME LAYOUT STATUS (also written into every JSON log as layout_status)
  Modbus TCP   PDU CONFIRMED (Modbus Application Protocol V1.1b3). MBAP header INFERRED from a
               secondary source. "address 0 is D0 / M0" is a GUESS taken from another maker's clone.
  MC 3E binary CONFIRMED for the request-data body of the SLMP manual read example only. Header and
               length bytes are builder-generated. 3E on an FX3U-class board is a GUESS (unlikely).
  MC 1E binary UNVERIFIED reconstruction from manual text fragments. It probably lacks a fixed
               trailing 00 after the points byte, so BOTH variants are always tried and labelled.
  MC 1E ASCII  UNVERIFIED, weaker than binary: the text form of the device code and of the
               trailer are guesses.
  Octal X/Y numbering is unknown, so this stage reads D and M devices only. X and Y cannot be built.
"""
from __future__ import annotations

import argparse
import datetime
import errno
import ipaddress
import json
import math
import os
import platform
import random
import select
import socket
import struct
import sys
import tempfile
import time
from dataclasses import dataclass

TOOL_VERSION = "0.1.0"

# --------------------------------------------------------------------------------------------
# Clocks. Each clock has exactly one call site so tests can replace it.
# --------------------------------------------------------------------------------------------


def now_wall():
    """The ONLY place wall-clock time is read (for log timestamps). Tests replace this function."""
    return time.time()


def now_mono():
    """Monotonic high-resolution clock for latency. perf_counter is monotonic on every platform."""
    return time.perf_counter()


def _real_clock():
    """Deadline arithmetic only. Never replaced, so a faked now_mono cannot hang a receive loop."""
    return time.monotonic()


def _sleep(seconds):
    time.sleep(seconds)


def iso_utc(t):
    dt = datetime.datetime.fromtimestamp(t, datetime.timezone.utc)
    return dt.strftime("%Y-%m-%dT%H:%M:%S.") + "%03dZ" % (dt.microsecond // 1000)


def stamp_utc(t):
    return datetime.datetime.fromtimestamp(t, datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")


# --------------------------------------------------------------------------------------------
# Constants and the read-only opcode tables. Nothing but read opcodes is representable here.
# --------------------------------------------------------------------------------------------

DEFAULT_TCP_PORTS = (502, 5551, 6551, 5000, 5001, 1025, 8000, 9600)
# Only these default ports get probe frames. The others are scanned (a plain connect) so the log shows that they are
# open, but they belong to other protocol families (9600 is OMRON FINS) and receive frames only when the operator names
# them with --ports. The read frames are Modbus and MC shaped; sending them to a different protocol's port is the
# residual risk of probing undocumented firmware, so it is opt-in.
PROBE_BY_DEFAULT = (502, 5551, 6551)
MODBUS_UNIT_IDS = (1, 0, 255)
MAX_REPLY_BYTES = 4096
MAX_POINTS = 32          # words per read, tool cap (1E limit is 32 words, Modbus 125)
MAX_BIT_POINTS = 64      # bits per read, tool cap
MAX_COUNT = 20000        # latency requests per pass, tool cap
MAX_CONNECTIONS = 64
MIN_PHASE_SAMPLES = 20
NO_COUPLING_MS = 2.0

# Modbus: the four read function codes.
_MODBUS_READ_FC = {"coils": 1, "discrete_inputs": 2, "holding_registers": 3, "input_registers": 4}
READ_ONLY_MODBUS_FC = frozenset(_MODBUS_READ_FC.values())
_MODBUS_SPEC_MAX = {1: 2000, 2: 2000, 3: 125, 4: 125}      # CONFIRMED (V1.1b3 section 6.1 to 6.4)

# MC 1E: subheader is the command. 00 bit read, 01 word read. CLONE-DEPENDENT.
_MC1E_READ_SUBHEADER = {"bit": 0x00, "word": 0x01}
READ_ONLY_MC1E_SUBHEADERS = frozenset(_MC1E_READ_SUBHEADER.values())
_MC1E_DEVICES = ("D", "M")

# MC 3E: command 0401 with subcommand 0000 (words) or 0001 (bits).
_MC3E_READ_COMMAND = 0x0401
_MC3E_READ_SUBCOMMAND = {"word": 0x0000, "bit": 0x0001}
READ_ONLY_MC3E = frozenset((_MC3E_READ_COMMAND, s) for s in _MC3E_READ_SUBCOMMAND.values())
_MC3E_DEVICE_CODE = {"D": 0xA8, "M": 0x90}                  # CONFIRMED (SLMP manual device code table)

LAYOUT_STATUS = {
    "modbus": {
        "status": "PDU CONFIRMED, MBAP INFERRED, address 0 = D0/M0 GUESS",
        "source": "Modbus Application Protocol V1.1b3 s6.1-6.4; MBAP order from Wikipedia plus spec s4.1; "
                  "D0=register 0 and M0=coil 0 from another maker's clone map (FX3U-M32M s5.3.2), not this board",
    },
    "mc3e-bin": {
        "status": "CONFIRMED for the request-data body of the read example only; header and length INFERRED; 3E on this board GUESS",
        "source": "SLMP Reference Manual SH-080956ENG read example (M100 x8 bits: body 01 04 01 00 64 00 00 90 08 00)",
    },
    "mc1e-bin": {
        "status": "UNVERIFIED reconstruction, probably lacks a fixed trailing 00; both variants are tried",
        "source": "text fragments of FX3U-ENET manual 9.3.2 and 9.3.5 via a manualslib mirror; figures not read",
    },
    "mc1e-ascii": {
        "status": "UNVERIFIED, weaker than binary (text form of device code and trailer are guesses)",
        "source": "derived from the binary reconstruction",
    },
}


# --------------------------------------------------------------------------------------------
# Frame builders. Read requests only. The opcode is never a parameter: it comes from the tables above.
# --------------------------------------------------------------------------------------------


def _check_range(name, value, low, high):
    if not isinstance(value, int) or isinstance(value, bool) or not (low <= value <= high):
        raise ValueError("%s=%r out of range %d..%d" % (name, value, low, high))


def build_modbus_read(kind, address, quantity, unit, tid):
    """Modbus TCP read request (MBAP + PDU). kind: coils | discrete_inputs | holding_registers | input_registers."""
    if kind not in _MODBUS_READ_FC:
        raise ValueError("unknown read kind %r" % (kind,))
    fc = _MODBUS_READ_FC[kind]
    _check_range("quantity", quantity, 1, min(MAX_POINTS if fc in (3, 4) else MAX_BIT_POINTS, _MODBUS_SPEC_MAX[fc]))
    _check_range("address", address, 0, 0xFFFF)
    _check_range("unit", unit, 0, 255)
    _check_range("tid", tid, 0, 0xFFFF)
    pdu = struct.pack(">BHH", fc, address, quantity)
    return struct.pack(">HHHB", tid, 0, len(pdu) + 1, unit) + pdu


def _check_dev_points(kind, dev, head, points, devices):
    if kind not in _MC1E_READ_SUBHEADER:
        raise ValueError("unknown read kind %r" % (kind,))
    if dev not in devices:
        raise ValueError("device %r not allowed in this stage (D and M only)" % (dev,))
    _check_range("head", head, 0, 0xFFFF)
    _check_range("points", points, 1, MAX_POINTS if kind == "word" else MAX_BIT_POINTS)


def build_mc1e_read(kind, dev, head, points, ascii_mode=False, trailer=False, timer=0x000A):
    """MC 1E read request. CLONE-DEPENDENT and UNVERIFIED (see module header).

    Binary: subheader, PC FF, timer (LE16, 250 ms units), head device (LE32), device code
    (LE16, ASCII name then a space, so bytes 20 xx), points (1 byte), and for trailer=True a fixed 00.
    ASCII: the same fields as upper-case hex text, high byte first. The text form is a GUESS.
    """
    _check_dev_points(kind, dev, head, points, _MC1E_DEVICES)
    _check_range("timer", timer, 0, 0xFFFF)
    sub = _MC1E_READ_SUBHEADER[kind]
    if not ascii_mode:
        data = struct.pack("<BBHIBBB", sub, 0xFF, timer, head, 0x20, ord(dev), points)
        return data + b"\x00" if trailer else data
    text = "%02X%s%04X%08X%02X%02X%02X" % (sub, "FF", timer, head, ord(dev), 0x20, points)
    return (text + "00" if trailer else text).encode("ascii")


def build_mc3e_read(kind, dev, head, points, timer=0x0010):
    """MC 3E binary read request, command 0401. Request-data body CONFIRMED by the manual example."""
    _check_dev_points(kind, dev, head, points, tuple(_MC3E_DEVICE_CODE))
    _check_range("timer", timer, 1, 0xFFFF)
    body = struct.pack("<HHH", timer, _MC3E_READ_COMMAND, _MC3E_READ_SUBCOMMAND[kind])
    body += struct.pack("<I", head)[:3] + bytes([_MC3E_DEVICE_CODE[dev]]) + struct.pack("<H", points)
    return b"\x50\x00" + bytes([0x00, 0xFF]) + struct.pack("<H", 0x03FF) + b"\x00" + struct.pack("<H", len(body)) + body


# --------------------------------------------------------------------------------------------
# The allow-list guard. It knows only the read opcodes; anything else is refused.
# --------------------------------------------------------------------------------------------


class ReadOnlyViolation(Exception):
    """Raised when a frame is not one of the allowed read requests. It is never caught and ignored."""


def check_read_only(protocol, data):
    """Return a short opcode label for an allowed read frame, or raise ReadOnlyViolation."""
    try:
        if protocol == "modbus":
            return _guard_modbus(data)
        if protocol == "mc1e-bin":
            return _guard_mc1e_bin(data)
        if protocol == "mc1e-ascii":
            return _guard_mc1e_ascii(data)
        if protocol == "mc3e-bin":
            return _guard_mc3e_bin(data)
    except (struct.error, IndexError, ValueError, UnicodeDecodeError) as exc:
        raise ReadOnlyViolation("malformed %s frame: %s" % (protocol, exc))
    raise ReadOnlyViolation("unknown protocol %r" % (protocol,))


def _guard_modbus(data):
    if len(data) != 12:
        raise ReadOnlyViolation("a Modbus read request is exactly 12 bytes, got %d" % len(data))
    tid, pid, length, unit, fc, addr, qty = struct.unpack(">HHHBBHH", data)
    if pid != 0 or length != 6:
        raise ReadOnlyViolation("MBAP header not that of a 5-byte PDU")
    if fc not in READ_ONLY_MODBUS_FC:
        raise ReadOnlyViolation("Modbus function 0x%02X is not a read" % fc)
    if not 1 <= qty <= min(MAX_BIT_POINTS if fc in (1, 2) else MAX_POINTS, _MODBUS_SPEC_MAX[fc]):
        raise ReadOnlyViolation("quantity %d out of range" % qty)
    return "modbus FC%02X" % fc


def _guard_mc1e_bin(data):
    if len(data) not in (11, 12):
        raise ReadOnlyViolation("1E binary read request is 11 or 12 bytes, got %d" % len(data))
    sub, pc, timer, head, code_lo, code_hi, pts = struct.unpack("<BBHIBBB", data[:11])
    if sub not in READ_ONLY_MC1E_SUBHEADERS:
        raise ReadOnlyViolation("1E subheader 0x%02X is not a read" % sub)
    if pc != 0xFF or code_lo != 0x20 or chr(code_hi) not in _MC1E_DEVICES:
        raise ReadOnlyViolation("1E PC number or device code not allowed")
    if len(data) == 12 and data[11] != 0:
        raise ReadOnlyViolation("1E trailing byte must be 00")
    if not 1 <= pts <= (MAX_POINTS if sub == 0x01 else MAX_BIT_POINTS):
        raise ReadOnlyViolation("1E points out of range")
    return "mc1e-bin subheader %02X" % sub


def _guard_mc1e_ascii(data):
    text = data.decode("ascii")
    if len(text) not in (22, 24) or any(c not in "0123456789ABCDEF" for c in text):
        raise ReadOnlyViolation("1E ASCII read request is 22 or 24 upper-case hex characters")
    sub = int(text[0:2], 16)
    if sub not in READ_ONLY_MC1E_SUBHEADERS:
        raise ReadOnlyViolation("1E ASCII subheader %02X is not a read" % sub)
    if text[2:4] != "FF" or text[16:20] not in ("4420", "4D20"):
        raise ReadOnlyViolation("1E ASCII PC number or device code not allowed")
    if len(text) == 24 and text[22:24] != "00":
        raise ReadOnlyViolation("1E ASCII trailing byte must be 00")
    if not 1 <= int(text[20:22], 16) <= (MAX_POINTS if sub == 0x01 else MAX_BIT_POINTS):
        raise ReadOnlyViolation("1E ASCII points out of range")
    return "mc1e-ascii subheader %02X" % sub


def _guard_mc3e_bin(data):
    if len(data) != 21:
        raise ReadOnlyViolation("3E read request is exactly 21 bytes, got %d" % len(data))
    sub_h, _net, _pc, _io, _md, length, _timer, cmd, subcmd, _head, code, pts = struct.unpack("<2sBBHBHHHH3sBH", data)
    if sub_h != b"\x50\x00" or length != 12:
        raise ReadOnlyViolation("3E header not that of a 12-byte request")
    if (cmd, subcmd) not in READ_ONLY_MC3E:
        raise ReadOnlyViolation("3E command %04X/%04X is not a read" % (cmd, subcmd))
    if code not in _MC3E_DEVICE_CODE.values():
        raise ReadOnlyViolation("3E device code 0x%02X not allowed" % code)
    if not 1 <= pts <= (MAX_POINTS if subcmd == 0 else MAX_BIT_POINTS):
        raise ReadOnlyViolation("3E points out of range")
    return "mc3e-bin %04X/%04X" % (cmd, subcmd)


# --------------------------------------------------------------------------------------------
# The frame catalogue: every frame this tool can ever send, by name. Address 0 / device D0 / M0 only.
# --------------------------------------------------------------------------------------------


@dataclass(frozen=True)
class Frame:
    name: str
    protocol: str
    desc: str
    variant: str
    data: bytes
    tid: int
    rkind: str       # holding_registers | coils | word | bit
    points: int
    fc: int          # Modbus function code, else 0


def _modbus_spec(kind, qty, unit, what):
    fc = _MODBUS_READ_FC[kind]
    return dict(protocol="modbus", variant="unit-%d" % unit, rkind=kind, points=qty, fc=fc,
                desc="Modbus TCP FC%02d read %s at address 0 (%s is a GUESS), unit id %d" % (fc, what[0], what[1], unit),
                builder=lambda tid: build_modbus_read(kind, 0, qty, unit, tid))


def _mc1e_spec(kind, dev, qty, ascii_mode, trailer, what):
    proto = "mc1e-ascii" if ascii_mode else "mc1e-bin"
    return dict(protocol=proto, variant="trailer" if trailer else "notrailer", rkind=kind, points=qty, fc=0,
                desc="MC 1E %s %s read %s, %s trailing 00 (UNVERIFIED)" % (
                    "ASCII" if ascii_mode else "binary", kind, what, "WITH" if trailer else "WITHOUT"),
                builder=lambda tid: build_mc1e_read(kind, dev, 0, qty, ascii_mode=ascii_mode, trailer=trailer))


def _mc3e_spec(kind, dev, qty, what):
    return dict(protocol="mc3e-bin", variant="", rkind=kind, points=qty, fc=0,
                desc="MC 3E binary 0401 %s read %s" % (kind, what),
                builder=lambda tid: build_mc3e_read(kind, dev, 0, qty))


def _build_specs():
    specs = {}
    for unit in MODBUS_UNIT_IDS:
        specs["modbus-fc03-d0-u%d" % unit] = _modbus_spec("holding_registers", 1, unit, ("1 holding register", "D0"))
        specs["modbus-fc01-m0x8-u%d" % unit] = _modbus_spec("coils", 8, unit, ("8 coils", "M0..M7"))
    for ascii_mode, tag in ((False, "bin"), (True, "ascii")):
        for trailer, ttag in ((True, "trailer"), (False, "notrailer")):
            specs["mc1e-%s-word-d0-%s" % (tag, ttag)] = _mc1e_spec("word", "D", 1, ascii_mode, trailer, "D0 x1")
            specs["mc1e-%s-bit-m0x8-%s" % (tag, ttag)] = _mc1e_spec("bit", "M", 8, ascii_mode, trailer, "M0 x8")
    specs["mc3e-bin-word-d0"] = _mc3e_spec("word", "D", 1, "D0 x1")
    specs["mc3e-bin-bit-m0x8"] = _mc3e_spec("bit", "M", 8, "M0 x8")
    return specs


FRAME_SPECS = _build_specs()

# The order discover uses (spec: Modbus units 1,0,255 with FC03 and FC01; 1E binary and ASCII word D0 x1 and
# bit M0 x8, both trailer variants, WITH first; 3E binary word D0 x1).
DISCOVER_ORDER = (
    "modbus-fc03-d0-u1", "modbus-fc01-m0x8-u1", "modbus-fc03-d0-u0", "modbus-fc01-m0x8-u0",
    "modbus-fc03-d0-u255", "modbus-fc01-m0x8-u255",
    "mc1e-bin-word-d0-trailer", "mc1e-bin-word-d0-notrailer", "mc1e-bin-bit-m0x8-trailer", "mc1e-bin-bit-m0x8-notrailer",
    "mc1e-ascii-word-d0-trailer", "mc1e-ascii-word-d0-notrailer", "mc1e-ascii-bit-m0x8-trailer", "mc1e-ascii-bit-m0x8-notrailer",
    "mc3e-bin-word-d0",
)


def make_frame(name, tid=1):
    spec = FRAME_SPECS[name]
    data = spec["builder"](tid)
    check_read_only(spec["protocol"], data)
    return Frame(name=name, protocol=spec["protocol"], desc=spec["desc"], variant=spec["variant"], data=data,
                 tid=tid, rkind=spec["rkind"], points=spec["points"], fc=spec["fc"])


def send_checked(sock, frame):
    """The ONLY function that sends bytes to the PLC. Every frame is re-checked by the allow-list first."""
    check_read_only(frame.protocol, frame.data)
    sock.sendall(frame.data)


# --------------------------------------------------------------------------------------------
# Reply parsing. CLONE-DEPENDENT: the reply layouts are as documented for the real protocols; the clone may differ.
# Every parser returns {"class": valid | protocol_error | unrecognised, "detail": str, "fields": dict}.
# --------------------------------------------------------------------------------------------

MODBUS_EXCEPTIONS = {1: "ILLEGAL FUNCTION", 2: "ILLEGAL DATA ADDRESS", 3: "ILLEGAL DATA VALUE", 4: "SERVER DEVICE FAILURE",
                     5: "ACKNOWLEDGE", 6: "SERVER DEVICE BUSY", 8: "MEMORY PARITY ERROR", 10: "GATEWAY PATH UNAVAILABLE",
                     11: "GATEWAY TARGET FAILED TO RESPOND"}


def hexs(data):
    return " ".join("%02X" % b for b in data)


def printable(data):
    return "".join(chr(b) if 32 <= b < 127 else "." for b in data)


def _p(cls, detail, **fields):
    return {"class": cls, "detail": detail, "fields": fields}


# Exception replies. DOC: Modbus Application Protocol V1.1b3 section 7 gives an exception PDU of two bytes (the request
# function code with bit 7 set, then the exception code), so on TCP it is 7 + 2 = 9 bytes and its MBAP length field is 3
# (unit id plus the two PDU bytes).
EXCEPTION_FRAME_LEN = 9
EXCEPTION_MBAP_LENGTH = 3
# Generic reader tolerance for a 9-byte exception whose length field is not 3, on any firmware. Without it such a
# reply is read as "truncated" and the reader then waits out the idle gap for bytes that never come.
# The cause below is INFERRED for any board. It is SOURCE for the third-party V8.8 open-source family only (V8.8 only; this
# board is not known to be that family): the V8.8 TCP front end sets the length field from the request's function code
# and quantity (FX3U-IE-V8.8/Ethernet/Internet/tcp_demo.c:61-86, called for the TCP channel at :143), and the V8.8
# error builder, which does not reset the send count for that channel, appends only three bytes after the six-byte
# header (FX3U-IE-V8.8/MOD/modbus_slave.c:186-201). Nothing is claimed about this board from that.
EXCEPTION_LENGTH_NOTE = "exception length computed from the request on this stack (INFERRED here, SOURCE for the V8.8 family only)"


def parse_modbus_reply(frame, resp):
    if len(resp) < 8:
        return _p("unrecognised", "too short for MBAP plus PDU (%d bytes)" % len(resp))
    tid, pid, length, unit = struct.unpack(">HHHB", resp[:7])
    if pid != 0 or length < 2 or length > 254:
        return _p("unrecognised", "not a Modbus MBAP header (protocol id %d, length %d)" % (pid, length))
    # Exactly nine bytes whose function code is the request's with bit 7 set is an exception, whatever its length field says.
    # Every other short reply is still a truncation and stays unrecognised.
    exception_frame = len(resp) == EXCEPTION_FRAME_LEN and resp[7] == (frame.fc | 0x80)
    if len(resp) < 6 + length and not exception_frame:
        return _p("unrecognised", "truncated: MBAP says %d bytes follow, got %d" % (length, len(resp) - 6))
    if tid != frame.tid:
        return _p("unrecognised", "transaction id %d does not match request %d" % (tid, frame.tid))
    fc = resp[7]
    if fc == (frame.fc | 0x80):
        code = resp[8] if len(resp) > 8 else None
        mismatch = length != EXCEPTION_MBAP_LENGTH
        detail = "Modbus exception %s (%s)" % (code, MODBUS_EXCEPTIONS.get(code, "unknown"))
        fields = {"exception_code": code, "unit": unit, "mbap_length_field": length, "mbap_length_mismatch": mismatch}
        if mismatch:
            detail += "; MBAP length field %d, an exception carries %d" % (length, EXCEPTION_MBAP_LENGTH)
            if exception_frame:
                fields["note"] = EXCEPTION_LENGTH_NOTE
        return _p("protocol_error", detail, **fields)
    if fc != frame.fc:
        return _p("unrecognised", "function code 0x%02X does not echo the request 0x%02X" % (fc, frame.fc))
    # A normal read reply carries a byte count at offset 8. An eight-byte reply whose length field is 2 and whose function code
    # echoes the request reaches here with nothing at offset 8, so it is classified instead of indexed (an IndexError used to
    # end the whole run through main()).
    if len(resp) < 9:
        return _p("unrecognised", "normal reply without a byte count (%d bytes)" % len(resp))
    nbytes = (frame.points * 2) if fc in (3, 4) else (frame.points + 7) // 8
    if resp[8] != nbytes or length != 3 + nbytes:
        return _p("unrecognised", "byte count %d, expected %d" % (resp[8], nbytes))
    body = resp[9:9 + nbytes]
    if fc in (3, 4):
        return _p("valid", "Modbus FC%02d reply" % fc, unit=unit, words=list(struct.unpack(">%dH" % frame.points, body)))
    bits = [(body[i // 8] >> (i % 8)) & 1 for i in range(frame.points)]
    return _p("valid", "Modbus FC%02d reply" % fc, unit=unit, bits=bits)


def parse_mc1e_bin_reply(frame, resp):
    # INFERRED: response subheader is the request subheader with bit 7 set, then a 1-byte end code.
    if len(resp) < 2:
        return _p("unrecognised", "too short (%d bytes)" % len(resp))
    want = frame.data[0] | 0x80
    if resp[0] != want:
        return _p("unrecognised", "subheader 0x%02X, expected 0x%02X (INFERRED)" % (resp[0], want))
    if resp[1] != 0:
        return _p("protocol_error", "1E end code 0x%02X, trailing %s" % (resp[1], hexs(resp[2:]) or "none"),
                  end_code=resp[1])
    body = resp[2:]
    want_len = frame.points * 2 if frame.rkind == "word" else (frame.points + 1) // 2
    fields = {"data_hex": hexs(body), "data_length_matches_expectation": len(body) == want_len}
    if frame.rkind == "word" and len(body) == want_len:
        fields["words"] = list(struct.unpack("<%dH" % frame.points, body))
    return _p("valid", "1E reply, end code 00" + ("" if len(body) == want_len else " (data length differs from expectation)"), **fields)


def parse_mc1e_ascii_reply(frame, resp):
    text = resp.decode("ascii", errors="replace")
    want = "%02X" % (int(frame.data[:2].decode("ascii"), 16) | 0x80)
    if len(text) < 4 or text[:2] != want:
        return _p("unrecognised", "ASCII subheader %r, expected %r (INFERRED)" % (text[:2], want))
    if text[2:4] != "00":
        return _p("protocol_error", "1E ASCII end code %s" % text[2:4], end_code=text[2:4])
    body = text[4:]
    want_len = frame.points * 4 if frame.rkind == "word" else frame.points
    return _p("valid", "1E ASCII reply, end code 00", data_text=body, data_length_matches_expectation=len(body) == want_len)


def parse_mc3e_reply(frame, resp):
    if len(resp) < 11 or resp[:2] != b"\xD0\x00":
        return _p("unrecognised", "not a 3E response (subheader %s)" % (hexs(resp[:2]) or "none"))
    length = struct.unpack("<H", resp[7:9])[0]
    if len(resp) != 9 + length:
        return _p("unrecognised", "3E length field %d does not match %d received" % (length, len(resp) - 9))
    end = struct.unpack("<H", resp[9:11])[0]
    if end != 0:
        return _p("protocol_error", "3E end code 0x%04X, trailing %s" % (end, hexs(resp[11:]) or "none"), end_code=end)
    body = resp[11:]
    want_len = frame.points * 2 if frame.rkind == "word" else (frame.points + 1) // 2
    fields = {"data_hex": hexs(body), "data_length_matches_expectation": len(body) == want_len}
    if frame.rkind == "word" and len(body) == want_len:
        fields["words"] = list(struct.unpack("<%dH" % frame.points, body))
    return _p("valid", "3E reply, end code 0000", **fields)


_PARSERS = {"modbus": parse_modbus_reply, "mc1e-bin": parse_mc1e_bin_reply,
            "mc1e-ascii": parse_mc1e_ascii_reply, "mc3e-bin": parse_mc3e_reply}


def classify_reply(frame, resp):
    return _PARSERS[frame.protocol](frame, resp)


def expected_reply_len(frame, buf):
    """Total reply length once the header shows it, else None (then an idle gap ends the read)."""
    if frame.protocol == "modbus" and len(buf) >= 8 and buf[2:4] == b"\x00\x00" and buf[7] == (frame.fc | 0x80):
        return EXCEPTION_FRAME_LEN         # an exception is nine bytes whatever its length field says (see parse_modbus_reply)
    if frame.protocol == "modbus" and len(buf) >= 6 and buf[2:4] == b"\x00\x00":
        return 6 + struct.unpack(">H", buf[4:6])[0]
    if frame.protocol == "mc3e-bin" and len(buf) >= 9 and buf[:2] == b"\xD0\x00":
        return 9 + struct.unpack("<H", buf[7:9])[0]
    if frame.protocol == "mc1e-bin" and len(buf) >= 2 and buf[0] == (frame.data[0] | 0x80) and buf[1] == 0:
        return 2 + (frame.points * 2 if frame.rkind == "word" else (frame.points + 1) // 2)
    return None


# --------------------------------------------------------------------------------------------
# One request / reply exchange on a socket (TCP stream or connected UDP socket).
# --------------------------------------------------------------------------------------------

ANSWERED = ("valid_reply", "protocol_error_reply")


def _blank_result(frame):
    return {"probe": frame.name, "protocol": frame.protocol, "desc": frame.desc, "variant": frame.variant,
            "layout_status": LAYOUT_STATUS[frame.protocol]["status"], "request_hex": hexs(frame.data),
            "outcome": None, "response_hex": "", "response_ascii": "", "response_len": 0,
            "latency_first_ms": None, "latency_ms": None, "peer_closed": False, "parse": None,
            "t_wall": None, "t_mono": None}


def run_exchange(sock, frame, timeout, idle_gap):
    res = _blank_result(frame)
    res["t_wall"] = now_wall()
    t_send = now_mono()
    res["t_mono"] = t_send
    try:
        send_checked(sock, frame)
    except OSError as exc:
        res["outcome"] = "send_error"
        res["error"] = "%s: %s" % (type(exc).__name__, exc)
        res["peer_closed"] = True
        return res
    buf = bytearray()
    t_first = t_last = None
    status = "timeout"
    deadline = _real_clock() + timeout
    while True:
        remaining = deadline - _real_clock()
        wait = min(max(remaining, 0.0), idle_gap) if buf else remaining
        if wait <= 0:
            status = "timeout"
            break
        sock.settimeout(wait)
        try:
            chunk = sock.recv(4096)
        except socket.timeout:
            status = "timeout"
            break
        except (ConnectionResetError, ConnectionAbortedError):
            status = "reset"
            break
        except OSError as exc:
            status = "error"
            res["error"] = "%s: %s" % (type(exc).__name__, exc)
            break
        stamp = now_mono()
        if not chunk:
            status = "closed"
            break
        if t_first is None:
            t_first = stamp
        t_last = stamp
        buf += chunk
        if len(buf) > MAX_REPLY_BYTES:
            status = "overflow"
            break
        exp = expected_reply_len(frame, bytes(buf))
        if exp is not None and len(buf) >= exp:
            status = "complete"
            break
    resp = bytes(buf)
    res["response_hex"] = hexs(resp)
    res["response_ascii"] = printable(resp)
    res["response_len"] = len(resp)
    res["peer_closed"] = status == "closed"
    if resp:
        res["latency_first_ms"] = round((t_first - t_send) * 1000.0, 3)
        res["latency_ms"] = round((t_last - t_send) * 1000.0, 3)
    if status == "overflow":
        res["outcome"] = "overflow"
    elif status == "reset":
        res["outcome"] = "reset"
    elif not resp:
        res["outcome"] = {"closed": "closed_no_reply", "timeout": "no_response"}.get(status, "recv_error")
    else:
        res["parse"] = classify_reply(frame, resp)
        res["outcome"] = {"valid": "valid_reply", "protocol_error": "protocol_error_reply"}.get(
            res["parse"]["class"], "unrecognised_reply")
    return res


def _is_dead(res):
    return res["outcome"] in ("closed_no_reply", "reset", "send_error", "overflow") or res["peer_closed"]


class TcpSession:
    """One TCP connection. discover uses keep='never' (fresh connection per probe, so a stray byte from an
    unverified frame can never desynchronise the next probe)."""

    def __init__(self, host, port, connect_timeout=1.0):
        self.host, self.port, self.connect_timeout = host, port, connect_timeout
        self.sock = None
        self.tid = 0

    def open(self):
        self.close()
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        t0 = now_mono()
        info = {"outcome": "open", "error": None}
        try:
            s.settimeout(self.connect_timeout)
            s.connect((self.host, self.port))
            s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        except socket.timeout:
            info["outcome"] = "timeout"
        except ConnectionRefusedError:
            info["outcome"] = "refused"
        except OSError as exc:
            info["outcome"] = "unreachable" if exc.errno in (errno.ENETUNREACH, errno.EHOSTUNREACH, errno.ENETDOWN) else "error"
            info["error"] = "%s: %s" % (type(exc).__name__, exc)
        info["connect_ms"] = round((now_mono() - t0) * 1000.0, 3)
        if info["outcome"] == "open":
            self.sock = s
        else:
            s.close()
        return info

    def close(self):
        if self.sock is not None:
            try:
                self.sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                self.sock.close()
            except OSError:
                pass
            self.sock = None

    def peek_banner(self, wait):
        """Wait briefly for bytes the board sends unasked, or for it closing at once."""
        self.sock.settimeout(max(wait, 0.001))
        try:
            data = self.sock.recv(4096)
        except socket.timeout:
            return {"kind": "none"}
        except (ConnectionResetError, ConnectionAbortedError):
            self.close()
            return {"kind": "reset"}
        except OSError as exc:
            self.close()
            return {"kind": "error", "error": str(exc)}
        if not data:
            self.close()
            return {"kind": "closed"}
        return {"kind": "bytes", "hex": hexs(data), "ascii": printable(data)}

    def peer_closed_now(self):
        """True if the peer has closed this connection (non-blocking check, nothing consumed)."""
        if self.sock is None:
            return True
        try:
            readable, _, _ = select.select([self.sock], [], [], 0)
            if not readable:
                return False
            return self.sock.recv(1, socket.MSG_PEEK) == b""
        except (OSError, ValueError):
            return True

    def exchange(self, name, timeout, idle_gap, keep="never"):
        """keep: never | if_answered | unless_dead."""
        self.tid = (self.tid % 0xFFFF) + 1
        res = run_exchange(self.sock, make_frame(name, self.tid), timeout, idle_gap)
        if keep == "never" or _is_dead(res) or (keep == "if_answered" and res["outcome"] not in ANSWERED):
            self.close()
        return res


def udp_exchange(host, port, frame, timeout, drain=0.05):
    """One datagram out, first datagram back. A fresh socket per probe so a late reply cannot be mistaken."""
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    res = _blank_result(frame)
    res["t_wall"] = now_wall()
    try:
        s.connect((host, port))
        t_send = now_mono()
        res["t_mono"] = t_send
        send_checked(s, frame)
        s.settimeout(timeout)
        try:
            resp = s.recv(65535)
            t_rx = now_mono()
        except socket.timeout:
            res["outcome"] = "no_response"
            return res
        except (ConnectionRefusedError, ConnectionResetError):
            res["outcome"] = "icmp_unreachable"
            return res
        extra = 0
        s.settimeout(drain)
        try:
            while True:
                s.recv(65535)
                extra += 1
        except (socket.timeout, OSError):
            pass
        res.update(response_hex=hexs(resp), response_ascii=printable(resp), response_len=len(resp), extra_datagrams=extra,
                   latency_first_ms=round((t_rx - t_send) * 1000.0, 3), latency_ms=round((t_rx - t_send) * 1000.0, 3))
        res["parse"] = classify_reply(frame, resp)
        res["outcome"] = {"valid": "valid_reply", "protocol_error": "protocol_error_reply"}.get(
            res["parse"]["class"], "unrecognised_reply")
        return res
    except OSError as exc:
        res["outcome"] = "send_error"
        res["error"] = "%s: %s" % (type(exc).__name__, exc)
        return res
    finally:
        s.close()


# --------------------------------------------------------------------------------------------
# Statistics
# --------------------------------------------------------------------------------------------


def percentile(sorted_vals, p):
    """Nearest-rank percentile."""
    if not sorted_vals:
        return None
    return sorted_vals[max(1, int(math.ceil(p / 100.0 * len(sorted_vals)))) - 1]


def summarize_latencies(vals):
    if not vals:
        return {"n": 0}
    s = sorted(vals)
    mean = sum(s) / len(s)
    var = sum((x - mean) ** 2 for x in s) / len(s)
    r = lambda x: round(x, 3)
    return {"n": len(s), "min": r(s[0]), "p50": r(percentile(s, 50)), "p95": r(percentile(s, 95)),
            "p99": r(percentile(s, 99)), "max": r(s[-1]), "mean": r(mean), "stdev": r(math.sqrt(var))}


def histogram(vals, bins=10):
    if not vals:
        return []
    lo, hi = min(vals), max(vals)
    width = (hi - lo) / bins or 1.0
    counts = [0] * bins
    for v in vals:
        counts[min(bins - 1, int((v - lo) / width))] += 1
    return [{"from_ms": round(lo + i * width, 3), "to_ms": round(lo + (i + 1) * width, 3), "count": c} for i, c in enumerate(counts)]


def analyze_phase_lock(b2b, jit):
    """HEURISTIC, not a measurement of the scan. b2b: RTTs of back-to-back requests (ms). jit: RTTs when every
    request follows a random delay. If the board serves requests only at the end of its scan (period T) a
    back-to-back client waits about T every time (tight, near T) while a jittered client waits uniformly in 0..T
    (median about T/2). If the board answers asynchronously both are small and equal."""
    out = {"verdict": "inconclusive", "reason": "", "period_estimate_ms": None, "notes": [],
           "method": "heuristic, see PROBE-README"}
    if len(b2b) < MIN_PHASE_SAMPLES or len(jit) < MIN_PHASE_SAMPLES:
        out["reason"] = "fewer than %d answered requests in a pass" % MIN_PHASE_SAMPLES
        return out
    sb, sj = summarize_latencies(b2b), summarize_latencies(jit)
    out["back_to_back"], out["jittered"] = sb, sj
    # Fraction of back-to-back replies within 25 percent of their median. Robust to a few scheduling outliers.
    clustered = sum(1 for x in b2b if abs(x - sb["p50"]) <= 0.25 * sb["p50"]) / float(len(b2b))
    out["back_to_back_clustered_fraction"] = round(clustered, 3)
    if sb["p95"] < NO_COUPLING_MS and sj["p95"] < NO_COUPLING_MS:
        out["verdict"] = "not_evident"
        out["reason"] = "replies return in under %.0f ms whatever the arrival phase" % NO_COUPLING_MS
    elif (sb["p50"] >= NO_COUPLING_MS and clustered >= 0.8 and sj["p50"] <= 0.8 * sb["p50"]
          and sj["p95"] <= 1.3 * sb["p50"] + 1.0 and (sj["p95"] - sj["min"]) >= 0.5 * sb["p50"]):
        out["verdict"] = "likely"
        out["reason"] = "back-to-back replies cluster near one period while jittered replies spread over 0..period"
        out["period_estimate_ms"] = sb["p50"]
    else:
        out["reason"] = "latency is slow or variable but does not fit the one-service-per-period pattern; read the histograms"
    if 35.0 <= sb["p50"] <= 45.0 or 190.0 <= sb["p50"] <= 210.0:
        out["notes"].append("back-to-back median is near 40 ms or 200 ms: a TCP delayed-ACK or Nagle artefact on the board is "
                            "an alternative explanation to a scan period")
    return out


# --------------------------------------------------------------------------------------------
# Recorder, target check, text (English and Persian)
# --------------------------------------------------------------------------------------------


class Recorder:
    def __init__(self, mode):
        self.mode = mode
        self.t0_wall = now_wall()
        self.t0_mono = now_mono()
        self.events = []

    def event(self, name, /, **fields):
        self.events.append(dict(t_wall=now_wall(), t_mono=now_mono(), event=name, **fields))


def brief(res):
    """Short form of a probe result for the event stream (the full record is in the result section)."""
    return {"probe": res["probe"], "outcome": res["outcome"], "request_hex": res["request_hex"],
            "response_hex": res["response_hex"], "latency_ms": res["latency_ms"]}


def progress(msg):
    print("[probe] " + msg, flush=True)


class TargetRefused(Exception):
    pass


# Addresses of this machine's own controllers and its PC, recorded in the repo (CLAUDE.md, docs/FIRMWARE-FINDINGS.md,
# docs/MOTION-CONTROLLER-SELECTION.md). The probe sends binary frames that vendor firmware was never written for, so it
# never goes to these, with or without --confirm-all-disconnected, and there is no override: edit the source if you
# really must. Add the head board's replacement and any other machine address here as soon as it is recorded.
MACHINE_ADDRESSES = {
    "192.168.1.116": "the gantry board (:1000)",
    "192.168.2.116": "the head board (:2000), the board this PLC replaces",
    "192.168.0.11": "the ZMC motion controller (factory sticker address)",
    "192.168.1.106": "the machine PC on the gantry subnet",
    "192.168.2.106": "the machine PC on the head subnet",
    "192.168.3.106": "the machine PC on a third subnet",
    "192.168.0.106": "the machine PC on the ZMC subnet",
}


def check_target(host):
    """A literal private, loopback or link-local IPv4 address only. No DNS names, no broadcast, no public hosts,
    and never one of this machine's own boards (MACHINE_ADDRESSES)."""
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        raise TargetRefused("host must be a literal IPv4 address, not a name: %r" % (host,))
    if ip.version != 4:
        raise TargetRefused("only IPv4 is supported: %s" % host)
    if ip.is_unspecified or ip.is_multicast or str(ip) == "255.255.255.255":
        raise TargetRefused("not a unicast address: %s" % host)
    if not (ip.is_private or ip.is_loopback or ip.is_link_local):
        raise TargetRefused("%s is not a private, loopback or link-local address. This tool is for a PLC on a "
                            "direct cable only" % host)
    if str(ip) in MACHINE_ADDRESSES:
        raise TargetRefused("%s is %s. This tool never talks to the machine's own boards, with or without "
                            "--confirm-all-disconnected: a mistyped --host must not send 15 binary frames per port to a "
                            "live vendor controller" % (ip, MACHINE_ADDRESSES[str(ip)]))
    return str(ip)


BANNER_EN = [
    "PLC PROBE  first-contact tool for the F3U48-30-16H clone PLC",
    "READ-ONLY IS AN INTENTION ON UNDOCUMENTED FIRMWARE, NOT A GUARANTEE.",
    "  This tool builds read requests only (Modbus FC01 to FC04, MC 1E subheader 00 and 01, MC 3E command 0401).",
    "  The code has no builder for any request that changes PLC state and no RUN or STOP command.",
    "  The board's firmware is undocumented. A firmware that misparses a read request may still misbehave.",
    "  Nothing here proves that the board treats any byte sequence as harmless.",
    "Before you continue, confirm all of these:",
    "  1. Every output wire, motor, driver, valve coil and sensor is disconnected from the PLC.",
    "  2. This laptop is wired straight to the PLC on a dedicated NIC. No router, no machine network.",
    "  3. This is NOT the machine PC.",
]

BANNER_FA = [
    "ابزار PLC PROBE برای اولین تماس با برد PLC",
    "«فقط خواندن» یک قصد است، نه یک تضمین، چون فریمور این برد مستندات ندارد.",
    "این ابزار فقط درخواست خواندن می‌سازد. در کد هیچ دستور تغییر وضعیت و هیچ دستور RUN یا STOP وجود ندارد.",
    "با این حال اگر فریمور یک درخواست خواندن را اشتباه تفسیر کند، رفتار غیرمنتظره ممکن است.",
    "پیش از ادامه مطمئن شوید:",
    "  1. همه سیم‌های خروجی، موتورها، درایورها، سیم‌پیچ شیرها و سنسورها از PLC جدا هستند.",
    "  2. این لپ‌تاپ با کابل مستقیم و کارت شبکه اختصاصی به PLC وصل است. روتر و شبکه ماشین در مسیر نیست.",
    "  3. این کامپیوتر، کامپیوتر خود ماشین نیست.",
]

REFUSE_EN = ("REFUSED: this tool does not run without --confirm-all-disconnected. Pass it only after every output wire, "
             "motor, driver, valve coil and sensor is disconnected from the PLC.")
REFUSE_FA = ("اجرا رد شد. بدون گزینه --confirm-all-disconnected این ابزار کار نمی‌کند. "
             "این گزینه را فقط وقتی بدهید که همه خروجی‌ها و موتورها از PLC جدا شده باشند.")
TARGET_REFUSED_FA = ("آدرس مقصد رد شد. این ابزار فقط به آدرس IP خصوصی یا loopback وصل می‌شود، آن هم با کابل مستقیم، "
                     "و هرگز به بردهای خود ماشین (مثلا 192.168.1.116 و 192.168.2.116) وصل نمی‌شود.")
CAVEAT_FA = "فقط درخواست خواندن فرستاده شد. این یک قصد است، نه تضمین رفتار برد."
CAVEAT_EN = "Only read requests were sent. That is an intention, not a guarantee of how the board behaved."

_PROTO_EN = {"modbus": "Modbus TCP", "mc1e-bin": "MC 1E binary", "mc1e-ascii": "MC 1E ASCII", "mc3e-bin": "MC 3E binary"}
_VARIANT_EN = {"trailer": " WITH trailing 00", "notrailer": " WITHOUT trailing byte", "": ""}
_VARIANT_FA = {"trailer": " با بایت پایانی 00", "notrailer": " بدون بایت پایانی", "": ""}
_TROUBLE_EN = {"reconnect_failed": "the board no longer accepted a connection after a probe (it may have hung, restarted or hit a connection limit)",
               "reply_too_large": "an oversized reply arrived"}
_TROUBLE_FA = {"reconnect_failed": "برد بعد از یک آزمایش دیگر اتصال را قبول نکرد و ممکن است قفل یا ری‌استارت شده باشد",
               "reply_too_large": "پاسخی بسیار بزرگ رسید"}


def _label_en(p):
    return _PROTO_EN[p["protocol"]] + _VARIANT_EN.get(p["variant"], "") if p["protocol"] != "modbus" else "Modbus TCP"


def _label_fa(p):
    return _PROTO_EN[p["protocol"]] + _VARIANT_FA.get(p["variant"], "") if p["protocol"] != "modbus" else "Modbus TCP"


def summary_discover(r):
    en = ["discover summary for %s." % r["host"]]
    fa = ["برای آدرس %s، خلاصه آزمایش discover این است." % r["host"]]
    open_ports = [int(p) for p, v in r["tcp_scan"].items() if v["outcome"] == "open"]
    other = ["%s (%s)" % (p, v["outcome"]) for p, v in r["tcp_scan"].items() if v["outcome"] != "open"]
    if open_ports:
        en.append("TCP ports open: %s. Not open: %s." % (", ".join(map(str, open_ports)), ", ".join(other) or "none"))
        fa.append("پورت‌های %s باز هستند." % ", ".join(map(str, open_ports)))
    else:
        en.append("No TCP port is open (%s). Check the cable, the IP address and that the board is powered." % ", ".join(other))
        fa.append("هیچ پورت TCP باز پیدا نشد. کابل، آدرس IP و روشن بودن برد را بررسی کنید.")
    if r.get("scan_only_ports"):
        so = ", ".join(map(str, r["scan_only_ports"]))
        en.append("Open but NOT probed (they belong to other protocol families; pass them with --ports to probe them): %s." % so)
        fa.append("این پورت‌ها باز هستند ولی فریمی به آن‌ها فرستاده نشد، چون متعلق به پروتکل‌های دیگرند: %s. اگر می‌خواهید، با --ports بدهید." % so)
    for port, pr in r["ports"].items():
        if pr.get("closed_on_connect"):
            en.append("Port %s: open, but the board closed the connection at once. Nothing was sent." % port)
            fa.append("پورت %s باز است، ولی برد بلافاصله اتصال را بست. ما چیزی نفرستادیم." % port)
            continue
        ev = pr.get("evidence", {})
        seen = False
        done = set()
        for proto, e in ev.items():
            if proto == "modbus":
                units = sorted({q["parse"]["fields"]["unit"] for q in pr["probes"]
                                if q["protocol"] == "modbus" and q["outcome"] == "valid_reply"})
                if units:
                    seen = True
                    first = next((q for q in pr["probes"] if q["protocol"] == "modbus" and q["outcome"] == "valid_reply"
                                  and q["parse"]["fields"].get("words") is not None), None)
                    val = "" if first is None else " FC03 address 0 returned 0x%04X (address 0 = D0 is a GUESS)." % first["parse"]["fields"]["words"][0]
                    en.append("Port %s: VALID Modbus TCP reply for unit id %s.%s" % (port, ", ".join(map(str, units)), val))
                    fa.append("پورت %s: پاسخ معتبر Modbus TCP برای unit id %s دریافت شد." % (port, ", ".join(map(str, units))))
            for q in pr["probes"]:
                if q["protocol"] != proto:
                    continue
                if q["outcome"] == "valid_reply" and proto != "modbus":
                    seen = True
                    if (proto, q["variant"], "valid") in done:
                        continue
                    done.add((proto, q["variant"], "valid"))
                    kinds = sorted({("word D0" if "-word-" in x["probe"] else "bit M0") for x in pr["probes"]
                                    if x["protocol"] == proto and x["variant"] == q["variant"] and x["outcome"] == "valid_reply"})
                    en.append("Port %s: VALID %s reply to %s (layout status: %s)." % (port, _label_en(q), " and ".join(kinds), LAYOUT_STATUS[proto]["status"].split(",")[0]))
                    fa.append("پورت %s: پاسخ معتبر %s دریافت شد." % (port, _label_fa(q)))
                elif q["outcome"] == "protocol_error_reply":
                    seen = True
                    if (proto, q["outcome"], q["parse"]["detail"]) in done:
                        continue
                    done.add((proto, q["outcome"], q["parse"]["detail"]))
                    en.append("Port %s: %s answered with a protocol error: %s. The board probably understands this protocol." % (port, _label_en(q), q["parse"]["detail"]))
                    fa.append("پورت %s: %s پاسخ خطای پروتکل داد. این نشان می‌دهد برد احتمالا این پروتکل را می‌فهمد." % (port, _label_fa(q)))
                elif q["outcome"] == "unrecognised_reply":
                    en.append("Port %s: %s got bytes that do not parse as that protocol: %s." % (port, _label_en(q), q["response_hex"]))
                    fa.append("پورت %s: برای %s پاسخی رسید که با آن پروتکل نمی‌خواند. hex آن در فایل log ذخیره شد." % (port, _label_fa(q)))
        for proto in ("mc1e-bin", "mc1e-ascii"):
            tried = {q["variant"] for q in pr["probes"] if q["protocol"] == proto}
            ok = {q["variant"] for q in pr["probes"] if q["protocol"] == proto and q["outcome"] in ANSWERED}
            if len(tried) == 2 and len(ok) == 1:
                v = next(iter(ok))
                en.append("Port %s: %s answered only the variant %s. That is evidence about the real layout; keep the hex." % (port, _PROTO_EN[proto], _VARIANT_EN[v].strip()))
                fa.append("پورت %s: %s فقط به حالت %s پاسخ داد. این درباره ساختار واقعی فریم سرنخ می‌دهد و hex آن را نگه دارید." % (port, _PROTO_EN[proto], _VARIANT_FA[v].strip()))
        if not seen:
            en.append("Port %s: no protocol gave a valid reply. Inconclusive, because the 1E layout is UNVERIFIED." % port)
            fa.append("پورت %s: هیچ پروتکلی پاسخ معتبر نداد. چون ساختار فریم 1E تأیید نشده، این نتیجه قطعی نیست." % port)
        for t in pr.get("troubles", []):
            why = t["reason"]
            en.append("Port %s: sign of trouble, %s%s." % (port, _TROUBLE_EN.get(why, why), "" if not r.get("stopped_early") else ". Probing stopped"))
            fa.append("پورت %s: نشانه مشکل دیده شد، %s. پیش از ادامه وضعیت برد را بررسی کنید." % (port, _TROUBLE_FA.get(why, why)))
    en.append("A valid reply shows that a protocol exists on that port. It does not validate the address map. Compare the value with the seller's map.")
    fa.append("پاسخ معتبر یعنی آن پروتکل روی آن پورت وجود دارد. این درست بودن نقشه آدرس‌ها را ثابت نمی‌کند. مقدار را با راهنمای فروشنده مقایسه کنید.")
    en.append(CAVEAT_EN)
    fa.append(CAVEAT_FA)
    return en, fa


def _fmt(x):
    return "n/a" if x is None else "%.3f" % x


def summary_latency(r):
    en, fa = [], []
    if r.get("aborted") and not r.get("pass_a"):
        en.append("latency: could not start (%s)." % r["aborted"]["reason"])
        fa.append("آزمایش latency شروع نشد، چون اتصال برقرار نشد.")
    for key, label in (("pass_a", "back-to-back"), ("pass_b", "jittered")):
        ps = r.get(key)
        if not ps:
            continue
        s = ps["summary"]
        if s["n"]:
            en.append("%s pass, port %s, frame %s: %d answered, %d errors, %d reconnects. ms: min %s p50 %s p95 %s p99 %s max %s." % (
                label, r["port"], r["frame"], s["n"], len(ps["errors"]), ps["reconnects"], _fmt(s["min"]), _fmt(s["p50"]), _fmt(s["p95"]), _fmt(s["p99"]), _fmt(s["max"])))
            fa.append("مرحله %s برای پورت %s و فریم %s: %d درخواست پاسخ گرفت و %d خطا داشت. min %s، p50 %s، p95 %s، p99 %s و max %s میلی‌ثانیه است." % (
                "پشت‌سرهم" if key == "pass_a" else "با فاصله تصادفی", r["port"], r["frame"], s["n"], len(ps["errors"]), _fmt(s["min"]), _fmt(s["p50"]), _fmt(s["p95"]), _fmt(s["p99"]), _fmt(s["max"])))
        else:
            en.append("%s pass: no answered request (%d errors)." % (label, len(ps["errors"])))
            fa.append("در مرحله %s هیچ درخواستی پاسخ نگرفت." % ("پشت‌سرهم" if key == "pass_a" else "با فاصله تصادفی"))
        if ps.get("aborted"):
            en.append("%s pass aborted: %s." % (label, ps["aborted"]["reason"]))
            fa.append("مرحله %s زودتر متوقف شد چون چند خطای پشت‌سرهم رخ داد." % ("پشت‌سرهم" if key == "pass_a" else "با فاصله تصادفی"))
    pl = r.get("phase_lock")
    if pl:
        v = pl["verdict"]
        if v == "likely":
            en.append("Scan coupling (phase lock): LIKELY. Back-to-back requests wait about one period each. Service period estimate %s ms." % _fmt(pl["period_estimate_ms"]))
            fa.append("قفل فاز با اسکن PLC محتمل است. درخواست پشت‌سرهم تقریبا یک دوره کامل منتظر می‌ماند و دوره سرویس تقریبا %s میلی‌ثانیه است." % _fmt(pl["period_estimate_ms"]))
        elif v == "not_evident":
            en.append("Scan coupling (phase lock): not evident. %s." % pl["reason"])
            fa.append("قفل فاز با اسکن دیده نمی‌شود، چون پاسخ‌ها در کمتر از 2 میلی‌ثانیه برمی‌گردند.")
        else:
            en.append("Scan coupling (phase lock): inconclusive. %s." % pl["reason"])
            fa.append("درباره قفل فاز با اسکن نمی‌شود نتیجه گرفت. نمودار توزیع را در فایل log ببینید.")
        for n in pl.get("notes", []):
            en.append("Note: " + n + ".")
            fa.append("یادداشت: میانه تأخیر نزدیک 40 یا 200 میلی‌ثانیه است و ممکن است دلیلش delayed ACK یا Nagle در برد باشد، نه اسکن.")
        en.append("This verdict is a heuristic, not a direct measurement of the scan.")
        fa.append("این تشخیص یک قاعده تجربی است، نه اندازه‌گیری مستقیم اسکن.")
    en.append(CAVEAT_EN)
    fa.append(CAVEAT_FA)
    return en, fa


_STATE_EN = {"connect_refused": "refused", "connect_timeout": "connect timed out", "connect_unreachable": "unreachable",
             "connect_error": "connect error", "accepted_then_closed": "accepted, then closed at once",
             "silent": "accepted but never answered"}
_STATE_FA = {"connect_refused": "رد شد", "connect_timeout": "مهلت اتصال تمام شد", "connect_unreachable": "آدرس در دسترس نبود",
             "connect_error": "خطای اتصال رخ داد", "accepted_then_closed": "پذیرفته شد ولی بلافاصله بسته شد",
             "silent": "پذیرفته شد ولی هیچ پاسخی نداد"}


def summary_connections(r):
    en = ["connections summary for port %s, frame %s, requested %d." % (r["port"], r["frame"], r["requested_count"])]
    fa = ["خلاصه آزمایش connections برای پورت %s و فریم %s با %d اتصال درخواستی." % (r["port"], r["frame"], r["requested_count"])]
    en.append("Most simultaneous connections that were answered: %d." % r["max_simultaneously_serviced"])
    fa.append("در بهترین حالت %d اتصال همزمان پاسخ گرفتند." % r["max_simultaneously_serviced"])
    if r["first_unserved_index"]:
        st = r["first_unserved_state"]
        en.append("Connection %d was not served (%s). Limit seen: %d connections." % (r["first_unserved_index"], _STATE_EN.get(st, st), r["first_unserved_index"] - 1))
        fa.append("اتصال شماره %d پاسخ نگرفت (%s). پس حد برد بعد از %d اتصال است." % (r["first_unserved_index"], _STATE_FA.get(st, st), r["first_unserved_index"] - 1))
    for ev in r["evictions"]:
        if ev["when_opening"] is None:
            en.append("Connection %d was dropped by the board while the connections were being held (idle or keep-alive timeout)." % ev["victim"])
            fa.append("اتصال شماره %d در حین نگه‌داشتن اتصال‌ها از طرف برد قطع شد." % ev["victim"])
            continue
        en.append("Connection %d was dropped by the board when connection %s was opened." % (ev["victim"], ev["when_opening"]))
        fa.append("اتصال شماره %d از طرف برد قطع شد، هنگام باز شدن اتصال شماره %s. این یعنی برد برای اتصال جدید اتصال قبلی را قطع می‌کند." % (ev["victim"], ev["when_opening"]))
    kp = r["kplus1"]
    if kp["attempted"]:
        if kp["state"] == "serviced":
            en.append("Connection %d (the K+1th) was accepted and answered." % kp["index"])
            fa.append("اتصال شماره %d که یکی بیشتر از عدد درخواستی بود، پذیرفته شد و پاسخ گرفت." % kp["index"])
        else:
            en.append("Connection %d (the K+1th) was not served (%s)." % (kp["index"], _STATE_EN.get(kp["state"], kp["state"])))
            fa.append("اتصال شماره %d که یکی بیشتر از عدد درخواستی بود، پاسخ نگرفت (%s)." % (kp["index"], _STATE_FA.get(kp["state"], kp["state"])))
    for d in r["hold"]["deaths"]:
        en.append("Connection %d died while being held, %.1f s after the hold began." % (d["index"], d["at_s"]))
        fa.append("اتصال شماره %d در حین نگه‌داشتن بسته شد، %.1f ثانیه بعد از شروع." % (d["index"], d["at_s"]))
    if r["conclusion"] == "no_limit_seen":
        en.append("No limit seen up to %d connections. Raise --count to look further." % (r["requested_count"] + 1))
        fa.append("تا %d اتصال هیچ محدودیتی دیده نشد. عدد --count را بیشتر کنید." % (r["requested_count"] + 1))
    en.append(CAVEAT_EN)
    fa.append(CAVEAT_FA)
    return en, fa


def summary_udp(r):
    en = ["udp-discover summary for %s." % r["host"]]
    fa = ["برای آدرس %s، خلاصه آزمایش udp-discover این است." % r["host"]]
    answered = [p for p, v in r["ports"].items() if any(q["outcome"] in ANSWERED + ("unrecognised_reply",) for q in v["probes"])]
    if answered:
        en.append("UDP replies came from ports: %s." % ", ".join(answered))
        fa.append("روی پورت‌های %s پاسخ UDP آمد." % ", ".join(answered))
    for port, v in r["ports"].items():
        if v["icmp_unreachable"]:
            en.append("Port %s: ICMP port unreachable, so the UDP port is closed." % port)
            fa.append("پورت %s: پیام ICMP port unreachable رسید، پس پورت UDP بسته است." % port)
        elif port not in answered:
            en.append("Port %s: no reply. For UDP that means closed, filtered or silent. It proves nothing." % port)
            fa.append("پورت %s: هیچ پاسخی نیامد. در UDP این یعنی بسته، فیلترشده یا بی‌صدا، و قطعی نیست." % port)
        else:
            for q in v["probes"]:
                if q["outcome"] in ANSWERED:
                    en.append("Port %s: %s %s over UDP (%s)." % (port, "VALID" if q["outcome"] == "valid_reply" else "protocol-error", _label_en(q), q["probe"]))
                    fa.append("پورت %s: پاسخ %s روی UDP دریافت شد." % (port, _label_fa(q)))
    en.append(CAVEAT_EN)
    fa.append(CAVEAT_FA)
    return en, fa


# --------------------------------------------------------------------------------------------
# Modes
# --------------------------------------------------------------------------------------------


def candidate_ports(args):
    base = [] if args.no_default_ports else list(DEFAULT_TCP_PORTS)
    return list(dict.fromkeys(base + list(args.ports_list)))


def trouble_of(res):
    """Signs of trouble that stop discover. A refusal to talk (close or reset on a fresh connection) is recorded
    but is NOT trouble: stacks do that for any frame they do not parse. Trouble is a board that stops accepting
    connections after a probe (checked at the next reconnect) or one that floods us with data."""
    return {"overflow": "reply_too_large"}.get(res["outcome"])


def summarise_evidence(probes):
    ev = {}
    for q in probes:
        e = ev.setdefault(q["protocol"], {"valid": [], "protocol_error": [], "unrecognised": [], "silent_or_closed": []})
        key = {"valid_reply": "valid", "protocol_error_reply": "protocol_error", "unrecognised_reply": "unrecognised"}.get(q["outcome"], "silent_or_closed")
        e[key].append(q["probe"])
    return ev


def probe_open_port(args, rec, port):
    out = {"port": port, "banner": None, "closed_on_connect": False, "skipped": None, "probes": [], "troubles": [], "not_sent": []}
    sess = TcpSession(args.host, port, args.connect_timeout)
    first = sess.open()
    rec.event("tcp_connect", port=port, phase="probe", **first)
    if first["outcome"] != "open":
        out["troubles"].append({"reason": "reconnect_failed", "before_probe": None, "detail": first})
        return out
    out["banner"] = sess.peek_banner(args.banner_wait)
    rec.event("banner", port=port, **out["banner"])
    if out["banner"]["kind"] in ("closed", "reset"):
        out["closed_on_connect"] = True
        out["skipped"] = "peer closes on connect, nothing sent"
        return out
    consecutive_open_failures = 0
    for name in DISCOVER_ORDER:
        if sess.sock is None:
            _sleep(args.settle)
            info = sess.open()
            rec.event("tcp_connect", port=port, phase="probe", **info)
            if info["outcome"] != "open":
                out["troubles"].append({"reason": "reconnect_failed", "before_probe": name, "detail": info,
                                        "previous_outcome": out["probes"][-1]["outcome"] if out["probes"] else None})
                out["not_sent"].append(name)
                consecutive_open_failures += 1
                if not args.keep_going or consecutive_open_failures >= 3:
                    break
                continue
            consecutive_open_failures = 0
        res = sess.exchange(name, args.timeout, args.idle_gap, keep="never")
        out["probes"].append(res)
        rec.event("probe", port=port, **brief(res))
        progress("port %d %s -> %s" % (port, name, res["outcome"]))
        why = trouble_of(res)
        if why:
            out["troubles"].append({"reason": why, "after_probe": name})
            if not args.keep_going:
                break
    sess.close()
    out["evidence"] = summarise_evidence(out["probes"])
    return out


def mode_discover(args, rec):
    ports = candidate_ports(args)
    result = {"host": args.host, "candidate_ports": ports, "tcp_scan": {}, "ports": {}, "stopped_early": False,
              "keep_going": bool(args.keep_going), "not_probed": []}
    for p in ports:
        s = TcpSession(args.host, p, args.connect_timeout)
        info = s.open()
        s.close()
        result["tcp_scan"][str(p)] = info
        rec.event("tcp_scan", port=p, **info)
        progress("tcp %d %s" % (p, info["outcome"]))
    open_all = [p for p in ports if result["tcp_scan"][str(p)]["outcome"] == "open"]
    open_ports = [p for p in open_all if p in PROBE_BY_DEFAULT or p in args.ports_list]
    result["scan_only_ports"] = [p for p in open_all if p not in open_ports]
    for i, p in enumerate(open_ports):
        pr = probe_open_port(args, rec, p)
        result["ports"][str(p)] = pr
        if pr["troubles"] and not args.keep_going:
            result["stopped_early"] = True
            result["not_probed"] = open_ports[i + 1:]
            break
    return result


def mode_latency(args, rec):
    rng = random.Random(args.seed)
    sess = TcpSession(args.host, args.port, args.connect_timeout)
    result = {"host": args.host, "port": args.port, "frame": args.frame, "frame_desc": FRAME_SPECS[args.frame]["desc"],
              "layout_status": LAYOUT_STATUS[FRAME_SPECS[args.frame]["protocol"]]["status"], "count": args.count,
              "interval_s": args.interval, "stopped_early": False, "first_reply": None}
    first = sess.open()
    rec.event("tcp_connect", port=args.port, **first)
    if first["outcome"] != "open":
        result["aborted"] = {"reason": "connect failed (%s)" % first["outcome"], "detail": first}
        result["stopped_early"] = True
        return result

    def run_pass(label, jitter_s):
        samples, errors, reconnects, consecutive, aborted = [], [], 0, 0, None
        for i in range(args.count):
            if sess.sock is None:
                _sleep(args.settle)
                info = sess.open()
                reconnects += 1
                if info["outcome"] != "open":
                    errors.append({"i": i, "outcome": "reconnect_" + info["outcome"]})
                    consecutive += 1
                    if consecutive >= args.max_consecutive_errors:
                        aborted = {"reason": "%d consecutive errors" % consecutive}
                        break
                    continue
            res = sess.exchange(args.frame, args.timeout, args.idle_gap, keep="if_answered")
            if res["outcome"] in ANSWERED:
                samples.append(res["latency_ms"])
                consecutive = 0
                if result["first_reply"] is None:
                    result["first_reply"] = res
            else:
                errors.append({"i": i, "outcome": res["outcome"], "response_hex": res["response_hex"]})
                consecutive += 1
                if consecutive >= args.max_consecutive_errors:
                    aborted = {"reason": "%d consecutive errors (last: %s)" % (consecutive, res["outcome"])}
                    break
            gap = args.interval if jitter_s is None else rng.uniform(0.0, jitter_s)
            if gap > 0:
                _sleep(gap)
        rec.event("pass_done", label=label, answered=len(samples), errors=len(errors))
        return {"label": label, "samples_ms": samples, "summary": summarize_latencies(samples), "histogram": histogram(samples),
                "errors": errors, "reconnects": reconnects, "aborted": aborted,
                "jitter_window_ms": None if jitter_s is None else round(jitter_s * 1000.0, 3)}

    progress("latency pass A: %d back-to-back requests" % args.count)
    result["pass_a"] = run_pass("back_to_back", None)
    result["stopped_early"] = bool(result["pass_a"]["aborted"])
    if not args.no_phase_test and not result["stopped_early"] and args.count >= MIN_PHASE_SAMPLES:
        med = result["pass_a"]["summary"].get("p50") or 0.0
        window_ms = args.jitter_ms if args.jitter_ms is not None else min(200.0, max(10.0, 2.0 * med))
        progress("latency pass B: %d requests after random delays up to %.1f ms" % (args.count, window_ms))
        result["pass_b"] = run_pass("jittered", window_ms / 1000.0)
        result["stopped_early"] = bool(result["pass_b"]["aborted"])
        result["phase_lock"] = analyze_phase_lock(result["pass_a"]["samples_ms"], result["pass_b"]["samples_ms"])
    else:
        result["phase_lock"] = {"verdict": "inconclusive", "notes": [], "period_estimate_ms": None,
                                "reason": "phase test not run (disabled, aborted, or count below %d)" % MIN_PHASE_SAMPLES}
    sess.close()
    return result


def mode_connections(args, rec):
    k = args.count
    result = {"host": args.host, "port": args.port, "frame": args.frame, "requested_count": k, "opened": [], "evictions": [],
              "first_unserved_index": None, "first_unserved_state": None, "max_simultaneously_serviced": 0,
              "hold": {"seconds": args.hold, "rounds": 0, "deaths": []}, "stopped_early": False,
              "kplus1": {"attempted": False, "index": k + 1, "state": None}, "conclusion": None}
    conns = []
    t_start = _real_clock()

    def serviced_now():
        return sum(1 for c in conns if c["state"] == "serviced")

    def verify(c, phase, opening):
        """One read on one connection. Updates its state and records an eviction if a serviced one died."""
        if c["state"] not in ("serviced", "silent", "stalled"):
            return False                       # dead, refused or closed at once: no socket left to read
        if c["state"] in ("silent", "stalled"):
            if c["sess"].peer_closed_now():
                c["state"] = "dead"
                rec.event("conn_dead", index=c["index"], phase=phase)
            return False
        res = c["sess"].exchange(args.frame, args.timeout, args.idle_gap, keep="unless_dead")
        if res["outcome"] in ANSWERED:
            c["state"] = "serviced"
            return True
        if _is_dead(res):
            how = res["outcome"]
            c["state"] = "dead"
            if c["index"] != opening:
                result["evictions"].append({"victim": c["index"], "when_opening": opening, "phase": phase, "how": how})
                if phase == "hold":
                    result["hold"]["deaths"].append({"index": c["index"], "at_s": round(_real_clock() - t_hold0[0], 3)})
            rec.event("conn_dead", index=c["index"], phase=phase, how=how)
        else:
            c["state"] = "stalled"
            rec.event("conn_stalled", index=c["index"], phase=phase, outcome=res["outcome"])
        return False

    t_hold0 = [t_start]

    def open_one(index):
        sess = TcpSession(args.host, args.port, args.connect_timeout)
        info = sess.open()
        c = {"index": index, "sess": sess, "state": None}
        entry = {"index": index, "connect_outcome": info["outcome"], "connect_ms": info.get("connect_ms")}
        result["opened"].append(entry)
        rec.event("conn_open", index=index, **info)
        if info["outcome"] != "open":
            c["state"] = "connect_" + info["outcome"]
            return c, entry
        res = sess.exchange(args.frame, args.timeout, args.idle_gap, keep="unless_dead")
        entry["first_outcome"] = res["outcome"]
        entry["first_latency_ms"] = res["latency_ms"]
        if res["outcome"] in ANSWERED:
            c["state"] = "serviced"
        elif _is_dead(res):
            c["state"] = "accepted_then_closed"
        else:
            c["state"] = "silent"
        entry["state"] = c["state"]
        return c, entry

    def unserved(c):
        return c["state"] not in ("serviced",)

    def sweep(phase, opening):
        for c in conns:
            if c["index"] != opening:
                verify(c, phase, opening)
        result["max_simultaneously_serviced"] = max(result["max_simultaneously_serviced"], serviced_now())

    try:
        for n in range(1, k + 1):
            c, entry = open_one(n)
            progress("connection %d -> %s" % (n, c["state"]))
            if unserved(c):
                result["first_unserved_index"], result["first_unserved_state"] = n, c["state"]
                conns.append(c)
                sweep("open", n)
                break
            conns.append(c)
            sweep("open", n)
        # hold, with periodic reads on every live connection
        t_hold0[0] = _real_clock()
        end = t_hold0[0] + args.hold
        while _real_clock() < end:
            _sleep(min(args.keepalive_interval, max(0.0, end - _real_clock())))
            for c in conns:
                verify(c, "hold", None)
            result["hold"]["rounds"] += 1
            result["max_simultaneously_serviced"] = max(result["max_simultaneously_serviced"], serviced_now())
        # the (K+1)th connection, only when the first K were all served
        if result["first_unserved_index"] is None:
            result["kplus1"]["attempted"] = True
            c, entry = open_one(k + 1)
            result["kplus1"]["state"] = c["state"]
            conns.append(c)
            sweep("kplus1", k + 1)
            result["max_simultaneously_serviced"] = max(result["max_simultaneously_serviced"], serviced_now())
            progress("connection %d (K+1) -> %s" % (k + 1, c["state"]))
    finally:
        for c in conns:
            c["sess"].close()
    if result["first_unserved_index"] is not None or (result["kplus1"]["attempted"] and result["kplus1"]["state"] != "serviced"):
        result["conclusion"] = "refuses_new_connections"
    elif result["evictions"]:
        result["conclusion"] = "drops_existing_connections"
    else:
        result["conclusion"] = "no_limit_seen"
    return result


def mode_udp_discover(args, rec):
    ports = candidate_ports(args)
    result = {"host": args.host, "candidate_ports": ports, "ports": {}, "stopped_early": False}
    tid = 0
    for p in ports:
        pr = {"port": p, "probes": [], "icmp_unreachable": False}
        for name in DISCOVER_ORDER:
            tid = (tid % 0xFFFF) + 1
            res = udp_exchange(args.host, p, make_frame(name, tid), args.timeout)
            pr["probes"].append(res)
            rec.event("udp_probe", port=p, **brief(res))
            progress("udp %d %s -> %s" % (p, name, res["outcome"]))
            if res["outcome"] == "icmp_unreachable":
                pr["icmp_unreachable"] = True
                break
            _sleep(args.settle)
        result["ports"][str(p)] = pr
    return result


MODES = {"discover": (mode_discover, summary_discover), "latency": (mode_latency, summary_latency),
         "connections": (mode_connections, summary_connections), "udp-discover": (mode_udp_discover, summary_udp)}


def has_trouble(mode, result):
    if mode == "discover":
        return result["stopped_early"] or any(pr["troubles"] for pr in result["ports"].values())
    return bool(result.get("stopped_early"))


# --------------------------------------------------------------------------------------------
# Command line, log files, main
# --------------------------------------------------------------------------------------------


def build_parser():
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--host", required=True, help="literal private IPv4 address of the PLC")
    common.add_argument("--confirm-all-disconnected", action="store_true",
                        help="required: you confirm every output, motor, driver, valve coil and sensor is disconnected")
    common.add_argument("--timeout", type=float, default=1.0, help="seconds to wait for a reply (default 1.0)")
    common.add_argument("--connect-timeout", type=float, default=1.0)
    common.add_argument("--idle-gap", type=float, default=0.1, help="seconds of silence that ends a reply of unknown length")
    common.add_argument("--settle", type=float, default=0.2, help="pause before reconnecting or between UDP probes")
    common.add_argument("--log", help="JSON log path (default plc_probe_<mode>_<UTC time>.json in the current folder)")
    common.add_argument("--note", default="", help="free text stored in the log, e.g. the RUN/STOP switch position")
    p = argparse.ArgumentParser(prog="plc_probe.py", description="First-contact read-only probe for the clone PLC.")
    sub = p.add_subparsers(dest="mode", required=True)
    d = sub.add_parser("discover", parents=[common], help="TCP port scan, then read probes on each open port")
    d.add_argument("--ports", nargs="*", default=[], help="extra TCP ports (comma or space separated)")
    d.add_argument("--no-default-ports", action="store_true", help="probe only the ports given with --ports")
    d.add_argument("--keep-going", action="store_true", help="do not stop at the first sign of trouble (not advised)")
    d.add_argument("--banner-wait", type=float, default=0.15)
    lt = sub.add_parser("latency", parents=[common], help="N sequential reads, percentiles, scan-coupling check")
    lt.add_argument("--port", type=int, required=True)
    lt.add_argument("--frame", choices=sorted(FRAME_SPECS), default="modbus-fc03-d0-u1")
    lt.add_argument("--count", type=int, default=200)
    lt.add_argument("--interval", type=float, default=0.0, help="seconds between requests in the back-to-back pass")
    lt.add_argument("--jitter-ms", type=float, default=None, help="random delay window of the second pass (default auto)")
    lt.add_argument("--no-phase-test", action="store_true")
    lt.add_argument("--seed", type=int, default=None)
    lt.add_argument("--max-consecutive-errors", type=int, default=3)
    c = sub.add_parser("connections", parents=[common], help="open K connections, hold them, try the (K+1)th")
    c.add_argument("--port", type=int, required=True)
    c.add_argument("--frame", choices=sorted(FRAME_SPECS), default="modbus-fc03-d0-u1")
    c.add_argument("--count", type=int, default=4, help="K, connections to open")
    c.add_argument("--hold", type=float, default=5.0, help="seconds to keep them alive")
    c.add_argument("--keepalive-interval", type=float, default=1.0)
    u = sub.add_parser("udp-discover", parents=[common], help="UDP probes of the same read frames")
    u.add_argument("--ports", nargs="*", default=[])
    u.add_argument("--no-default-ports", action="store_true")
    return p


def _parse_ports(parser, values):
    ports = []
    for v in values:
        for tok in str(v).replace(",", " ").split():
            try:
                n = int(tok)
            except ValueError:
                parser.error("bad port %r" % tok)
            if not 1 <= n <= 65535:
                parser.error("port out of range: %d" % n)
            ports.append(n)
    return ports


def _unique_path(path):
    if not os.path.exists(path):
        return path
    stem, ext = os.path.splitext(path)
    i = 1
    while os.path.exists("%s-%d%s" % (stem, i, ext)):
        i += 1
    return "%s-%d%s" % (stem, i, ext)


def _reserve_log(path):
    """Create the JSON log file BEFORE the run (exclusive create, never replaces a file), so a path that cannot be saved to is
    found before an hour of evidence exists only on the console. Returns (open file, path). If `path` cannot be
    created it falls back to the system temp folder and says so on the console."""
    tried = [path]
    for cand in (path, os.path.join(tempfile.gettempdir(), os.path.basename(path))):
        cand = _unique_path(cand)
        try:
            return open(cand, "x", encoding="utf-8"), cand
        except OSError as exc:
            progress("cannot create the log file %s (%s: %s)" % (cand, type(exc).__name__, exc))
            tried.append(cand)
    return None, None


def _emit_log(fh, path, doc, en, fa):
    """Save the evidence. `fh` is the file reserved by _reserve_log (or None). The console summary is printed by
    the caller BEFORE this, so the evidence is on screen even when every save fails. Returns (log path, summary
    path); either may be None."""
    json_path = txt = None
    try:
        if fh is None:
            raise OSError("no log file could be reserved")
        with fh:
            json.dump(doc, fh, ensure_ascii=False, indent=2)
            print("", file=fh)
        json_path = path
    except (OSError, TypeError, ValueError) as exc:
        progress("the JSON log could not be written (%s: %s). The full result follows on stdout." % (type(exc).__name__, exc))
        try:
            print(json.dumps(doc, ensure_ascii=False, indent=2, default=str))
        except Exception:
            pass
    if json_path is not None:
        try:
            txt = _unique_path(os.path.splitext(json_path)[0] + ".summary.txt")
            with open(txt, "x", encoding="utf-8") as f:
                for line in ["ENGLISH"] + en + ["", "فارسی"] + fa:
                    print(line, file=f)
        except OSError as exc:
            progress("the summary file could not be written (%s: %s)" % (type(exc).__name__, exc))
            txt = None
    return json_path, txt


def _utf8_streams():
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except (AttributeError, ValueError):
            pass


def main(argv=None):
    _utf8_streams()
    parser = build_parser()
    args = parser.parse_args(argv)
    if not args.confirm_all_disconnected:
        print(REFUSE_EN, file=sys.stderr)
        print(REFUSE_FA, file=sys.stderr)
        return 2
    try:
        args.host = check_target(args.host)
    except TargetRefused as exc:
        print("REFUSED: %s" % exc, file=sys.stderr)
        print(TARGET_REFUSED_FA, file=sys.stderr)
        return 3
    args.ports_list = _parse_ports(parser, getattr(args, "ports", []) or [])
    if args.mode == "latency" and not 1 <= args.count <= MAX_COUNT:
        parser.error("--count must be 1..%d" % MAX_COUNT)
    if args.mode == "connections" and not 1 <= args.count <= MAX_CONNECTIONS:
        parser.error("--count must be 1..%d" % MAX_CONNECTIONS)
    for line in BANNER_EN + [""] + BANNER_FA + [""]:
        print(line)
    run_fn, summary_fn = MODES[args.mode]
    rec = Recorder(args.mode)
    log_fh, log_path = _reserve_log(args.log or "plc_probe_%s_%s.json" % (args.mode, stamp_utc(rec.t0_wall)))
    if log_path is not None:
        progress("evidence will be written to %s" % log_path)
    result, completed, interrupted, crashed = {}, False, False, None
    try:
        result = run_fn(args, rec)
        completed = True
    except KeyboardInterrupt:
        interrupted = True
    except ReadOnlyViolation:
        if log_fh is not None:
            log_fh.close()
        raise
    except Exception as exc:                       # keep the evidence gathered so far
        crashed = "%s: %s" % (type(exc).__name__, exc)
    if completed:
        en, fa = summary_fn(result)
    else:
        en = ["The run did not finish (%s). Partial events are in the log." % (crashed or "interrupted")]
        fa = ["اجرا کامل نشد. رویدادهای ثبت‌شده تا این لحظه در فایل log هست."]
    exit_code = 130 if interrupted else 1 if crashed else (3 if has_trouble(args.mode, result) else 0)
    t_end = now_wall()
    doc = {"tool": "plc_probe", "tool_version": TOOL_VERSION, "mode": args.mode,
           "read_only_note": "read-only is an intention on undocumented firmware, not a guarantee",
           "started_wall": rec.t0_wall, "started_wall_iso": iso_utc(rec.t0_wall), "started_mono": rec.t0_mono,
           "ended_wall": t_end, "ended_wall_iso": iso_utc(t_end), "elapsed_mono_s": round(now_mono() - rec.t0_mono, 6),
           "python": sys.version.split()[0], "platform": platform.platform(),
           "args": {k: v for k, v in vars(args).items() if k != "ports_list"}, "note": args.note,
           "confirm_all_disconnected": True, "layout_status": LAYOUT_STATUS, "completed": completed,
           "interrupted": interrupted, "crashed": crashed, "exit_code": exit_code,
           "events": rec.events, "result": result, "summary_en": en, "summary_fa": fa}
    print("\n".join(["SUMMARY (English)"] + en + ["", "خلاصه (فارسی)"] + fa))      # on screen first: it survives any failure to save
    path, txt = _emit_log(log_fh, log_path, doc, en, fa)
    print("\nJSON log: %s\nSummary file: %s" % (path or "NOT WRITTEN (see the output above)", txt or "NOT WRITTEN"))
    return exit_code


if __name__ == "__main__":
    sys.exit(main())
