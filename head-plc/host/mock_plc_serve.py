#!/usr/bin/env python3
"""mock_plc_serve.py: serves mock_plc.MockPlc on loopback TCP, with named fault injections (head-backend step S2).

STATUS
  TEST INSTRUMENT. It runs the idealised scan model of mock_plc.py behind a real socket, so that host code and its
  transport can be exercised against it. Everything mock_plc.py says about the head board applies here unchanged: a
  green test against this server proves that the host code matches the model of the contract, never that the board
  behaves like it. Nothing in this file is compiled or run on any PLC.

USE
  python3 -I head-plc/host/mock_plc_serve.py [--inject NAME[=VALUE]] ...
  It prints "MOCK READY port=<n>" on stdout once it listens on 127.0.0.1, and exits with status 0 when its standard
  input reaches end of file. It has no host option: it binds 127.0.0.1 and nothing else.

INJECTIONS (docs/HEAD-BACKEND.md section 9.1; the meaning of each is fixed in docs/SAFETY-RESIDUALS.md, 2026-11-03,
step S2)
  drop_after=N          on each connection the first N requests are answered. The next request is dropped before it
                        is applied, and its connection is closed.
  delay_ms=N            every request is served N ms after it arrives.
  no_stop_latch         a STOP_REQ is consumed and counted, and latches nothing: no step of STOP_EPOCH, no axis abort.
                        The other stop causes (watchdog, fault, STOP_CMD) are unchanged.
  cleared_at_boot       the boot latch is cleared as CLEAR_FAULT clears it: no STOP_LATCHED, no STOP_CAUSE. A served mock
                        otherwise boots latched, as mock_plc.py does, and then a STOP that latches nothing reads back as
                        latched. Use it wherever a verdict claims that the latch was set by this stop.
  wrong_layout          LAYOUT_ID reads 406, not the 405 of regmap.json. The change is made to a copy in memory; the
                        file is not changed.
  run_on_ms=N           body guess_ms with guess_decel_on_abort. After an abort the hardware busy window of each axis
                        that was moving is exactly N ms, and its train decelerates to a stop at the end of that window.
                        The mock's own model takes the window from the move's acceleration instead.
  max_connections=K     the mock's own limit: a connection beyond K is accepted and closed at once.
  cfg_fault=drop_before_apply | cfg_fault=drop_after_apply | cfg_fault=tear:K
                        one shot, on the first write that touches D144, the start of the 14-word configuration block
                        (D144 to D157, CFG_CHECK follows it). tear:K applies the first K words (K from 1 to 13) and
                        closes the connection.

SAFETY
  The mock adds no safety function and models none. Injected faults are test instruments, not known behaviour of the
  head PLC. The watchdog stays live in every state, as in the contract. Nothing here touches hardware: the server binds
  127.0.0.1 only, and MockPlc.serve() refuses every other host.
"""
from __future__ import annotations

import argparse
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:                  # python3 -I puts neither the script folder nor the working folder on sys.path
    sys.path.insert(0, HERE)

import mock_plc as M  # noqa: E402

LOOPBACK = "127.0.0.1"
NAMES = ("drop_after", "delay_ms", "no_stop_latch", "cleared_at_boot", "wrong_layout", "run_on_ms", "max_connections", "cfg_fault")
FLAGS = ("no_stop_latch", "cleared_at_boot", "wrong_layout")
MINIMUM = {"drop_after": 0, "delay_ms": 0, "run_on_ms": 1, "max_connections": 1}
CFG_ACTIONS = ("drop_before_apply", "drop_after_apply")
CFG_WORDS = 14                            # D144 to D157: the configuration block that CFG_CHECK covers
DELAY_FOREVER = 1 << 30                   # a delay rule that matches every request
WHOLE_NUMBER = re.compile(r"[0-9]+\Z")    # \Z, not $, so a trailing newline is refused


def parse_injections(items):
    """The --inject strings as {name: value}. Raises ValueError, with the reason, for anything it refuses.

    A flag takes no value and is stored as True. A count is stored as an int. cfg_fault is stored as (action, keep),
    where keep is None unless the action is tear."""
    out = {}
    for item in items:
        name, eq, value = item.partition("=")
        if name not in NAMES:
            raise ValueError("unknown injection %r (known: %s)" % (name, ", ".join(NAMES)))
        if name in out:
            raise ValueError("injection %r is given twice" % name)
        if name in FLAGS:
            if eq:
                raise ValueError("injection %r takes no value" % name)
            out[name] = True
        elif name == "cfg_fault":
            out[name] = _cfg_fault(value, eq)
        else:
            if not eq or not WHOLE_NUMBER.match(value):
                raise ValueError("injection %r needs a whole number, as %s=N" % (name, name))
            n = int(value)
            if n < MINIMUM[name]:
                raise ValueError("injection %r needs N of %d or more, got %d" % (name, MINIMUM[name], n))
            out[name] = n
    return out


def _cfg_fault(value, eq):
    if not eq:
        raise ValueError("injection 'cfg_fault' needs a value: drop_before_apply, drop_after_apply or tear:K")
    if value in CFG_ACTIONS:
        return (value, None)
    head, colon, keep = value.partition(":")
    if head == "tear" and colon and WHOLE_NUMBER.match(keep):
        k = int(keep)
        if 1 <= k < CFG_WORDS:
            return ("tear", k)
        raise ValueError("cfg_fault tear needs K from 1 to %d, got %d" % (CFG_WORDS - 1, k))
    raise ValueError("cfg_fault must be drop_before_apply, drop_after_apply or tear:K, got %r" % value)


def _regmap(injections):
    """A fresh read of regmap.json, with LAYOUT_ID changed in memory when wrong_layout is injected."""
    rm = M.load_regmap()                  # a new dict on every call: the file itself is never written
    if "wrong_layout" in injections:
        for reg in rm["registers"]:
            if reg["name"] == "LAYOUT_ID":
                reg["default"] = (reg["default"] + 1) & 0xFFFF
    return rm


class ServeMock(M.MockPlc):
    """MockPlc with the injections of this file. Each override states what its injection does, and nothing else."""

    def __init__(self, clock, injections):
        self.drop_after = injections.get("drop_after")
        self.no_stop_latch = bool(injections.get("no_stop_latch"))
        self.run_on_ms = injections.get("run_on_ms")
        kw = {}
        if "max_connections" in injections:
            kw["max_connections"] = injections["max_connections"]
        if "run_on_ms" in injections:
            kw["body"] = "guess_ms"           # guess_decel_on_abort is refused unless the body is guess_ms
            kw["guess_decel_on_abort"] = True
        super().__init__(clock=clock, caps=M.ILLUSTRATIVE_CAPS, regmap=_regmap(injections), **kw)
        if "cleared_at_boot" in injections:
            self.stop_latched = False         # what CLEAR_FAULT leaves: no latch and no cause. _publish reflects it on the next scan
            self.stop_cause = 0
        self._add_rules(injections)

    def _add_rules(self, injections):
        delay = injections.get("delay_ms")
        if delay:
            self.add_fault("delay", kind="any", count=DELAY_FOREVER, delay_ms=delay)
        if "cfg_fault" in injections:
            action, keep = injections["cfg_fault"]
            first = self.C.regs["CFG_VALVE_POLICY"]["addr"]
            if self.C.regs["CFG_CHECK"]["addr"] - first != CFG_WORDS:
                raise RuntimeError("regmap.json: the configuration block is not %d words" % CFG_WORDS)
            if action == "tear":
                self.add_fault("tear", kind="write", addr=first, keep=keep, mode="drop")
            else:
                self.add_fault(action, kind="write", addr=first)

    def _serve(self, req, now_us):
        # drop_after: the first N requests of a connection are served; the next one is dropped before it is applied.
        if self.drop_after is not None and req.conn.served >= self.drop_after:
            self._close_conn(req.conn)
            req.done.set()
            return
        super()._serve(req, now_us)

    def _stop_event(self, cause, now_us):
        # no_stop_latch: _stop_sources has already consumed and counted the STOP_REQ. Nothing else changes.
        if self.no_stop_latch and cause == "STOP_REQ":
            return
        super()._stop_event(cause, now_us)

    def _abort_moving(self, now_us):
        super()._abort_moving(now_us)
        if self.run_on_ms is None:
            return
        window_us = self.run_on_ms * 1000
        for ax in self.axes:
            if ax.hw_until_us > now_us and ax.hw_start_us == now_us:     # a train that this abort started
                # The train decelerates from its speed at the abort to zero exactly at the end of the window.
                ax.hw_until_us = now_us + window_us
                ax.hw_a = ax.hw_v0 * 1e6 / window_us                     # pulses per second, per second


def make_mock(clock, injections=None):
    """A MockPlc with the given injections (a dict from parse_injections), on the given clock."""
    return ServeMock(clock, dict(injections or {}))


def main(argv=None):
    ap = argparse.ArgumentParser(description="Serve mock_plc.MockPlc on 127.0.0.1 with injected faults (a test instrument).")
    ap.add_argument("--inject", action="append", default=[], metavar="NAME[=VALUE]",
                    help="a fault to inject; repeat for more. Names: " + ", ".join(NAMES))
    args = ap.parse_args(argv)
    try:
        injections = parse_injections(args.inject)
    except ValueError as exc:
        ap.error(str(exc))
    plc = make_mock(M.RealClock(), injections)
    port = plc.serve(kind="mbap", host=LOOPBACK, port=0)
    sys.stdout.write("MOCK READY port=%d\n" % port)
    sys.stdout.flush()
    try:
        for _line in sys.stdin:           # returns at end of file
            pass
    finally:
        plc.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
