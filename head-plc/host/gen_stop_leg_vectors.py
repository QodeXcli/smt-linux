#!/usr/bin/env python3
"""gen_stop_leg_vectors.py: writes head-plc/host/stop_leg_vectors.txt, the parity vectors of the head PLC stop leg (step S5).

WHAT IT RECORDS. (1) The three request frames the stop leg sends, as plc_link's own Modbus TCP transport builds them (combined
review fix, report item r1-74): the write of STOP_REQ, the read of the STATUS group and the read of STOP_REQ, each twelve bytes,
unit 1, D-to-register offset 0 (the transport's defaults). They are header comment lines, "# frame_<name>: <24 hex digits>", and
the C# test compares every byte but the two transaction-id bytes with the frames the C# builds and writes to a socket. (2) The
verdict rule of plc_link._stop_readback, run over fixed readback scripts on a fake clock and a scripted
transport. A vector is one readback: the number of writes acknowledged, the STOP_REQ_COUNT the door last saw (or none), the
polls the readback actually took, the verdict the rule gives (ACK or NC) and the count it leaves (or none). The C# class
HeadPlcStopLeg.Verdict replays these lines in scripts/test_head_plc_stop_leg.ps1. The file's header carries the SHA-256 of
plc_link.py, LF-normalised, so a change to the rule fails both tests until the file is regenerated.

USE (from the repository root; standard library only)
    python3 -I head-plc/host/gen_stop_leg_vectors.py            check that the committed file is current (exit 1 if not)
    python3 -I head-plc/host/gen_stop_leg_vectors.py --write    regenerate the committed file
    python3 -I head-plc/host/gen_stop_leg_vectors.py --source-pin
                                                              print the SHA-256 of the C# source in headplc.ps1

POLL TOKENS. x: both reads of the poll failed. p<state>.<count>: the STATUS read worked and the STOP_REQ read failed, so the
poll is not a reading. s<state>.<req>.<count>: both reads worked.

NOT A SAFETY FUNCTION. It opens no socket, touches no machine and writes no PLC: the transport is a list in memory. A green
check says that the parity file matches the rule as plc_link.py has it. It says nothing about the head board, its wiring, or
the stop path on the machine. The standing residuals are unchanged (docs/SAFETY-RESIDUALS.md, 2026-11-03, step S5).
"""
import hashlib
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import loopback_only  # noqa: E402,F401 (the import keeps this process on loopback: net_guard, regression review rank 40)
import plc_link as L  # noqa: E402

OUT = os.path.join(HERE, "stop_leg_vectors.txt")
PLC_LINK = os.path.join(HERE, "plc_link.py")
HEADPLC = os.path.normpath(os.path.join(HERE, os.pardir, os.pardir, "headplc.ps1"))
SOURCE_MARK = "$script:HeadPlcStopLegSource = @'"
REGEN = "python3 -I head-plc/host/gen_stop_leg_vectors.py --write"

# name, acked, base (None when the door never read a count), poll tokens. The rule takes at most eight polls per readback.
VECTORS = [
    ("ack_first_poll", 1, None, ["s2.0.1"]),
    ("ack_on_moved_count_without_write_ack", 0, 3, ["s2.0.4"]),
    ("nc_count_not_moved", 0, 4, ["s2.0.4"] * 8),
    ("nc_every_read_fails", 2, None, ["x"] * 8),
    ("nc_request_still_set", 1, 0, ["s2.1.1"] * 8),
    ("nc_not_latched", 1, 0, ["s0.0.3"] * 8),
    ("nc_count_zero", 1, None, ["s2.0.0"] * 8),
    ("ack_after_two_failures", 1, None, ["x", "x", "s2.0.1"]),
    ("partial_read_is_no_evidence", 0, 2, ["p2.3"] + ["x"] * 7),
    ("moved_needs_a_known_base", 0, None, ["s2.0.5"] * 8),
    ("base_moves_on_a_later_poll", 0, 1, ["s2.0.1", "s2.0.1", "s2.0.2"]),
    ("request_clears_on_a_later_poll", 1, 0, ["s2.1.1", "s2.1.1", "s2.0.1"]),
    ("latch_is_required_even_with_acks", 1, 0, ["s0.0.3", "s2.0.3"]),
    ("nc_keeps_last_successful_count", 0, 1, ["s2.1.5"] + ["x"] * 7),
    ("ack_on_the_eighth_poll", 0, 0, ["x"] * 7 + ["s2.0.2"]),
    ("request_never_clears", 2, 0, ["s2.1.3"] * 8),
    ("acks_alone_suffice", 2, 3, ["s2.0.3"]),
    ("nc_count_moves_between_polls", 0, 1, ["s2.1.2", "s2.1.5"] + ["x"] * 6),
]


class FakeClock:
    """The clock the readback reads and sleeps on. sleep() advances time; nothing else does."""

    def __init__(self):
        self.now = 0.0

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


def parse_token(tok):
    """(kind, a, b, c): x -> ('x', None, None, None); p -> ('p', state, None, count); s -> ('s', state, req, count)."""
    if tok == "x":
        return ("x", None, None, None)
    m = re.fullmatch(r"p(\d+)\.(\d+)", tok)
    if m:
        return ("p", int(m.group(1)), None, int(m.group(2)))
    m = re.fullmatch(r"s(\d+)\.(\d+)\.(\d+)", tok)
    if m:
        return ("s", int(m.group(1)), int(m.group(2)), int(m.group(3)))
    raise ValueError("bad poll token %r" % (tok,))


class ScriptedTransport:
    """Stands in for the stop door's transport. Each poll takes one token: its STATUS read consumes the token and its
    STOP_REQ read answers from it. The tokens the readback actually took are recorded in used."""

    is_open = True

    def __init__(self, tokens, C):
        self.tokens = list(tokens)
        self.pos = 0
        self.used = []
        self.cur = None
        self.a0, self.n = C.groups["STATUS"]
        self.a_state = C.A.STATE
        self.a_count = C.A.STOP_REQ_COUNT
        self.a_req = C.A.STOP_REQ

    def connect(self):
        self.is_open = True

    def close(self):
        self.is_open = False

    def read_words(self, addr, count):
        if (addr, count) == (self.a0, self.n):
            if self.pos >= len(self.tokens):
                raise AssertionError("the readback asked for more polls than the script gives")
            tok = self.tokens[self.pos]
            self.pos += 1
            self.used.append(tok)
            self.cur = tok
            if tok == "x":
                raise L.TransportError("scripted: the STATUS read failed")
            kind, state, _req, count_v = parse_token(tok)
            words = [0] * self.n
            words[self.a_state - self.a0] = state
            words[self.a_count - self.a0] = count_v
            return words
        if (addr, count) == (self.a_req, 1):
            kind, _state, req, _count = parse_token(self.cur)
            if kind == "p":
                raise L.TransportError("scripted: the STOP_REQ read failed")
            return [req]
        raise AssertionError("an unexpected read of D%d x%d" % (addr, count))

    def write_single(self, addr, value):
        raise AssertionError("the readback must not write")


def contract():
    return L.Contract(L.load_regmap())


def make_link(clock, tr):
    return L.PlcLink(None, stop=tr, hb=None, clock=clock, autostart_threads=False)


def run_vector(name, acked, base, tokens):
    """Runs plc_link._stop_readback over one script. Returns the vector as the file records it."""
    clock = FakeClock()
    tr = ScriptedTransport(tokens, contract())
    link = make_link(clock, tr)
    link._door_count_seen = base
    rep = link._stop_readback(tr, acked, [], clock.monotonic())
    if rep.verdict == L.ACKNOWLEDGED:
        want = "ACK"
    elif rep.verdict == L.SENT_NOT_CONFIRMED:
        want = "NC"
    else:
        raise AssertionError("%s: _stop_readback gave %r, which a readback never does" % (name, rep.verdict))
    after = "none" if rep.stop_req_count is None else str(rep.stop_req_count)
    return (name, acked, base, tuple(tr.used), want, after)


def base_text(base):
    return "none" if base is None else str(base)


class RecordingChannel:
    """A channel that keeps the frame the transport sends and answers nothing: recv_exact times out, which the transport maps
    to its own timeout error. It opens no socket."""

    def __init__(self, sink):
        self.sink = sink

    def connect(self, timeout):
        pass

    def close(self):
        pass

    def send(self, data):
        self.sink.append(bytes(data))

    def now(self):
        return 0.0

    def recv_exact(self, n, deadline):
        raise TimeoutError("recording channel: nothing answers")


def transport_frames():
    """The request frames ModbusTcpTransport builds (unit and offset are its defaults) for the stop leg's three requests, in
    the order [(name, hex)]. The transaction ids are the transport's own counter: 1, 2, 3."""
    C = contract()
    sink = []
    tr = L.ModbusTcpTransport("127.0.0.1", 502, channel_factory=lambda: RecordingChannel(sink))
    a0, n = C.groups["STATUS"]
    calls = [
        ("stop_write", lambda: tr.write_single(C.A.STOP_REQ, 1)),
        ("status_read", lambda: tr.read_words(a0, n)),
        ("stop_req_read", lambda: tr.read_words(C.A.STOP_REQ, 1)),
    ]
    out = []
    for name, call in calls:
        before = len(sink)
        try:
            call()
        except L.TransportError:
            pass
        if len(sink) != before + 1 or len(sink[-1]) != 12:
            raise AssertionError("%s: the transport did not send exactly one twelve-byte frame" % name)
        out.append((name, sink[-1].hex()))
    return out, tr.unit, tr.offset


def link_timing():
    link = make_link(FakeClock(), ScriptedTransport([], contract()))
    return link.stop_confirm_window_s, link.stop_confirm_gap_s, link.C.ST["STOP_LATCHED"]


def plc_link_sha256():
    with open(PLC_LINK, "rb") as f:
        return hashlib.sha256(f.read().replace(b"\r\n", b"\n")).hexdigest()


def stop_leg_source_text():
    """The C# source: the lines between the here-string opener and its closing line, joined by LF with no final newline.
    That is the value PowerShell gives $script:HeadPlcStopLegSource."""
    with open(HEADPLC, "rb") as f:
        text = f.read().decode("utf-8-sig").replace("\r\n", "\n")
    lines = text.split("\n")
    starts = [i for i, ln in enumerate(lines) if ln == SOURCE_MARK]
    if len(starts) != 1:
        raise SystemExit("headplc.ps1 must hold the line %r exactly once (found %d)" % (SOURCE_MARK, len(starts)))
    for j in range(starts[0] + 1, len(lines)):
        if lines[j] == "'@":
            return "\n".join(lines[starts[0] + 1:j])
    raise SystemExit("headplc.ps1: the here-string opened at %r is not closed by a line holding only '@" % (SOURCE_MARK,))


def source_pin():
    return hashlib.sha256(stop_leg_source_text().encode("utf-8")).hexdigest()


def render():
    window_s, gap_s, latched_bit = link_timing()
    vectors = [run_vector(*v) for v in VECTORS]
    frames, frame_unit, frame_offset = transport_frames()
    lines = [
        "# stop_leg_vectors.txt: parity vectors of the head PLC stop leg (docs/HEAD-BACKEND.md section 6.3; step S5).",
        "# They record plc_link._stop_readback over scripted polls. HeadPlcStopLeg.Verdict replays them in",
        "# scripts/test_head_plc_stop_leg.ps1. Written by head-plc/host/gen_stop_leg_vectors.py. Do not edit by hand.",
        "# Regenerate with: " + REGEN,
        "# plc_link.py sha256: " + plc_link_sha256(),
        "# stop_latched_bit: %d" % latched_bit,
        "# window_ms: %d" % int(round(window_s * 1000)),
        "# gap_ms: %d" % int(round(gap_s * 1000)),
        "# frames: the twelve-byte requests plc_link's ModbusTcpTransport builds (unit %d, D-to-register offset %d, its defaults), transaction ids 1 to 3;" % (frame_unit, frame_offset),
        "# the C# stop leg's frames must equal them in every byte but the two transaction-id bytes (scripts/test_head_plc_stop_leg.ps1).",
    ] + ["# frame_%s: %s" % (nm, hx) for nm, hx in frames] + [
        "# polls: x = both reads failed; p<state>.<count> = STATUS read ok, STOP_REQ read failed; s<state>.<req>.<count> = both ok",
        "# want: ACK = ACKNOWLEDGED; NC = SENT NOT CONFIRMED. after = STOP_REQ_COUNT the readback reports, or none.",
        "# name | acked | base | polls | want | after",
    ]
    for name, acked, base, used, want, after in vectors:
        lines.append("%s | %d | %s | %s | %s | %s" % (name, acked, base_text(base), " ".join(used), want, after))
    return "\n".join(lines) + "\n"


def main(argv):
    if "--source-pin" in argv:
        print(source_pin())
        return 0
    text = render()
    if "--write" in argv:
        with open(OUT, "w", encoding="ascii", newline="\n") as f:
            f.write(text)
        print("wrote %s (%d vectors)" % (OUT, len(VECTORS)))
        return 0
    try:
        with open(OUT, "r", encoding="ascii", newline="") as f:
            committed = f.read()
    except OSError:
        committed = None
    if committed != text:
        sys.stderr.write("stop_leg_vectors.txt is stale or missing. Regenerate it with:\n    %s\n" % REGEN)
        return 1
    print("stop_leg_vectors.txt is current (%d vectors)" % len(VECTORS))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
