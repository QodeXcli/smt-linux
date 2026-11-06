#!/usr/bin/env python3
"""test_mock_plc.py: tests of mock_plc.py, the executable semantic twin of the HRI v1 contract.

STATUS: these tests prove that the MOCK implements INTERFACE.md and regmap.json as written. They say
nothing about the real clone board (never run against it; scan time, request servicing, block-write
atomicity, retention, pulse behaviour and output state at STOP are all CLONE-DEPENDENT and UNKNOWN).
Offline and deterministic: the fake clock drives scan timing; real sockets are used only on loopback.

Run: cd <worktree> && python3 -I -m unittest discover -s head-plc/host -p 'test_*.py' -v
"""
import json
import math
import os
import random
import socket
import struct
import sys
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import loopback_only  # noqa: E402,F401 (the import keeps this process on loopback: net_guard, regression review rank 40)
import mock_plc as M          # noqa: E402
import plc_link as L          # noqa: E402

with open(os.path.join(HERE, os.pardir, "regmap.json"), "r", encoding="utf-8") as _f:
    RM = json.load(_f)        # the raw contract, read independently of both modules

OP = {o["name"]: o["code"] for o in RM["opcodes"]}
ERR = {e["name"]: e["code"] for e in RM["errors"]}
ERR_NAME = {e["code"]: e["name"] for e in RM["errors"]}
REG = {e["name"]: e["addr"] for e in RM["registers"]}
GOOD_CFG = dict(policy=0, wdog=500, zlo=-4200, zhi=0, zs=20000, za=200000, rs=40000, ra=400000)


def split32(v):
    v &= 0xFFFFFFFF
    return [v & 0xFFFF, v >> 16]


class RawHost:
    """Plays the host by writing words straight into the mock's memory between scans: the two-write
    form (AX_CMD, then payload, then SEQ) with no transport at all."""

    def __init__(self, plc):
        self.plc, self.C = plc, plc.C
        self.hb = 0
        self.task = None

    def beat(self):
        self.hb = (self.hb + 1) & 0xFFFF
        self.plc.put("HOST_HB", self.hb)

    def start_hb(self, period=0.1):
        self.task = self.plc.clock.every(period, self.beat)

    def stop_hb(self):
        if self.task:
            self.task.cancel()
            self.task = None

    def write_config(self, check=None, **kw):
        c = dict(GOOD_CFG, **kw)
        words = [c["policy"], c["wdog"]] + split32(c["zlo"]) + split32(c["zhi"]) + split32(c["zs"]) + split32(c["za"]) \
            + split32(c["rs"]) + split32(c["ra"])
        chk = M.check_word(words) if check is None else check
        self.plc.put(REG["CFG_VALVE_POLICY"], words + [chk])

    def cmd(self, name, axes=None, args=(0, 0, 0, 0), mask=None, seq=None, check=None, scans=1):
        code = OP[name] if isinstance(name, str) else name
        axes = axes or {}
        mask = sum(1 << a for a in axes) if mask is None else mask
        seq = (self.plc.get("ACK_SEQ") + 1) & 0xFFFF if seq is None else seq
        aw = {a: split32(t) + split32(s) + split32(c) for a, (t, s, c) in axes.items()}
        for a, w in aw.items():
            self.plc.put(self.C.ax_cmd(a), w)
        words = [seq, code, mask] + list(args)
        for a in sorted(aw):
            words += aw[a]
        chk = M.check_word(words) if check is None else check
        self.plc.put(REG["MB_OPCODE"], [code, mask] + list(args) + [chk])
        self.plc.put(REG["MB_SEQ"], seq)
        self.plc.step(scans)
        return self.result()

    def result(self):
        g = self.plc.get
        return {"status": g("ACK_STATUS"), "error": ERR_NAME[g("LAST_ERROR")], "axis": g("ERROR_AXIS"), "ack": g("ACK_SEQ"),
                "ok": g("ACK_STATUS") == 1 and g("LAST_ERROR") == 0}


def make(scan_ms=5, caps=M.ILLUSTRATIVE_CAPS, hb=True, **kw):
    plc = M.MockPlc(scan_ms=scan_ms, caps=caps, **kw)
    host = RawHost(plc)
    if hb:
        host.start_hb()
    return plc, host


def to_idle(plc, host):
    plc.step(2)
    r = host.cmd("CLEAR_FAULT", args=(plc.get("STOP_EPOCH"), 0, 0, 0))
    assert r["ok"], r
    return r


def to_armed(plc, host, **cfg):
    to_idle(plc, host)
    host.write_config(**cfg)
    r = host.cmd("ARM")
    assert r["ok"], r
    return r


def state(plc):
    return plc.snapshot()


# ------------------------------------------------------------------------------------------------
class TestContractDerivation(unittest.TestCase):
    def test_regmap_validator_passes(self):
        # the validator ships next to this file; load it by path (python3 -I has no script dir on sys.path)
        import importlib.util
        spec = importlib.util.spec_from_file_location("regmap_check", os.path.join(HERE, "regmap_check.py"))
        rc = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(rc)
        self.assertEqual(rc.validate(RM), [])

    def test_check_word_vectors_in_both_modules(self):
        vecs = RM["check_word"]["vectors"]
        self.assertGreaterEqual(len(vecs), 7)
        for v in vecs:
            self.assertEqual(M.check_word(v["words"]), v["check"], v["name"])
            self.assertEqual(L.check_word(v["words"]), v["check"], v["name"])

    def test_zeroed_mailbox_is_not_a_valid_command(self):
        self.assertEqual(M.check_word([0] * 7), 0xA5A5)

    def test_addresses_come_from_the_json(self):
        plc = M.MockPlc()
        for name, addr in REG.items():
            self.assertEqual(getattr(plc.C.A, name), addr, name)

    def test_first_scan_writes_every_default(self):
        plc = M.MockPlc(caps=M.ILLUSTRATIVE_CAPS)
        plc.step(1)
        publish_deltas = {"PLC_HB": 1, "STATE": 3, "BOOT_COUNT": 1}
        caps = dict(zip(("CAP_Z_MAX_SPEED", "CAP_Z_MAX_ACCEL", "CAP_R_MAX_SPEED", "CAP_R_MAX_ACCEL"), M.ILLUSTRATIVE_CAPS))
        for e in RM["registers"]:
            if e.get("no_first_scan_init"):
                continue
            if e["name"] in caps:
                self.assertEqual(M.join_u32(*plc.get(e["addr"], 2)), caps[e["name"]])
                continue
            if e["name"] == "STOP_CAUSE":
                continue
            want = publish_deltas.get(e["name"], e["default"])
            got = plc.get(e["addr"], e["width"])
            got = got if e["width"] == 1 else (M.join_i32(*got) if e["type"] == "i32" else M.join_u32(*got))
            self.assertEqual(got, want & 0xFFFFFFFF if e["type"] == "u32" else want, e["name"])
        for r in RM["reserved"]:
            self.assertEqual(plc.get(r["addr"], r["width"]), [0] * r["width"] if r["width"] > 1 else 0, r["name"])


class TestFirstScan(unittest.TestCase):
    def test_boot_state(self):
        plc, _ = make(hb=False)
        plc.step(1)
        s = state(plc)
        self.assertEqual(s["state"], 0x0003)          # RUN_ALIVE | STOP_LATCHED
        self.assertEqual(s["hb"], 1)
        self.assertEqual(s["stop_cause"], 1)           # BOOT
        self.assertEqual(s["stop_epoch"], 1)
        self.assertEqual((s["ack_seq"], s["ack_status"], s["done_seq"], s["reject_seq"], s["last_error"]), (0, 0, 0, 0, 0))
        self.assertEqual(s["error_axis"], 0xFFFF)
        self.assertEqual(plc.get("MB_SEQ"), 0)
        self.assertEqual(plc.get("ACTIVE_WDOG_MS"), 500)
        self.assertEqual(plc.get("IF_MAGIC"), 0x4850)
        self.assertEqual(plc.get("LAYOUT_ID"), RM["contract"]["layout_id"])
        self.assertEqual([plc.get(RM_a) for RM_a in (306, 307, 308, 309)], [0, 0, 0, 0])

    def test_first_scan_evaluates_no_mailbox(self):
        plc = M.MockPlc(retain="all", caps=M.ILLUSTRATIVE_CAPS)
        plc.step(1)
        host = RawHost(plc)
        host.cmd("NOP")
        # retained memory with a pending valid command, then a boot: the command must not replay
        plc.put(REG["MB_OPCODE"], [OP["NOP"], 0, 0, 0, 0, 0, M.check_word([1, OP["NOP"], 0, 0, 0, 0, 0])])
        plc.put(REG["MB_SEQ"], 7)
        before = len(plc.executed)
        plc.restart()
        plc.step(3)
        self.assertEqual(len(plc.executed), before)
        self.assertEqual((plc.get("MB_SEQ"), plc.get("ACK_SEQ")), (0, 0))

    def test_retained_memory_cannot_replay_a_config_or_axis_command(self):
        plc = M.MockPlc(retain="all", caps=M.ILLUSTRATIVE_CAPS)
        plc.step(1)
        plc.put(M.ContractMap(RM).ax_cmd(3), [123, 0, 456, 0, 789, 0])
        plc.put(REG["CFG_Z_MAX_SPEED"], [111, 0])
        plc.restart()
        plc.step(2)
        self.assertEqual(plc.get(M.ContractMap(RM).ax_cmd(3), 6), [0] * 6)
        self.assertEqual(plc.get(REG["CFG_Z_MAX_SPEED"], 2), [0, 0])

    def test_boot_counter_latched_retained(self):
        plc = M.MockPlc(retain="latched")
        for want in (1, 2, 3):
            plc.step(1)
            self.assertEqual(plc.get("BOOT_COUNT"), want)
            plc.restart()

    def test_boot_counter_without_retention_reads_one_every_time(self):
        plc = M.MockPlc(retain="none")
        for _ in range(3):
            plc.step(1)
            self.assertEqual(plc.get("BOOT_COUNT"), 1)       # so it is never the only restart signal
            plc.restart()

    def test_no_host_means_watchdog_trips_within_one_window_and_boot_cause_is_kept(self):
        plc, _ = make(hb=False)
        plc.step(98)      # 490 ms of scans after boot: the window (500) has not been exceeded
        self.assertFalse(state(plc)["wdog_tripped"])
        plc.step(10)
        s = state(plc)
        self.assertTrue(s["wdog_tripped"])
        self.assertEqual(s["stop_cause"], 1)                 # first cause (BOOT) kept
        self.assertEqual(s["stop_epoch"], 2)                 # the trip is a stop event
        self.assertEqual(M.check_word([]), 0xA5A5)

    def test_unknown_retention_default_policy_hold_keeps_outputs_and_command_equals_state(self):
        plc = M.MockPlc(power_up_outputs=0b101)
        plc.step(1)
        s = state(plc)
        self.assertEqual((s["valve_state"], s["valve_cmd"]), (0b101, 0b101))      # HOLD: cmd := read-back
        plc.restart(power_cycle=False)
        plc.step(1)
        self.assertEqual(state(plc)["valve_cmd"], 0b101)

    def test_drop_policy_at_first_scan_drives_all_off(self):
        plc = M.MockPlc(default_valve_policy=1, power_up_outputs=0xFF)
        plc.step(1)
        s = state(plc)
        self.assertEqual((s["valve_state"], s["valve_cmd"]), (0, 0))
        self.assertEqual(plc.get("CFG_VALVE_POLICY"), 1)
        self.assertEqual(plc.get("ACTIVE_VALVE_POLICY"), 1)


class TestSeqRules(unittest.TestCase):
    def setUp(self):
        self.plc, self.host = make()
        to_idle(self.plc, self.host)

    def test_retransmission_is_ignored_and_changes_nothing(self):
        r = self.host.cmd("NOP", args=(9, 0, 0, 0))
        n = len(self.plc.executed)
        before = state(self.plc)
        self.plc.put(REG["MB_SEQ"], r["ack"])                 # SEQ == ACK_SEQ again
        self.plc.step(5)
        after = state(self.plc)
        self.assertEqual(len(self.plc.executed), n)
        for k in ("ack_seq", "ack_status", "last_error", "error_axis", "reject_seq", "done_seq"):
            self.assertEqual(before[k], after[k], k)

    def test_next_seq_is_consumed_and_ack_moves_by_one(self):
        a0 = self.plc.get("ACK_SEQ")
        r = self.host.cmd("NOP")
        self.assertEqual(r["ack"], (a0 + 1) & 0xFFFF)
        self.assertTrue(r["ok"])

    def test_gap_is_not_consumed_and_keeps_the_last_result_readable(self):
        self.host.cmd("NOP")
        self.host.cmd("DISARM")                                # a known last result
        before = state(self.plc)
        r = self.host.cmd("NOP", seq=(before["ack_seq"] + 2) & 0xFFFF)
        after = state(self.plc)
        self.assertEqual(after["reject_seq"], (before["ack_seq"] + 2) & 0xFFFF)
        for k in ("ack_seq", "ack_status", "last_error"):
            self.assertEqual(before[k], after[k], k)
        self.assertEqual(len(self.plc.consumed), len([c for c in self.plc.consumed]))
        self.assertEqual(r["ack"], before["ack_seq"])

    def test_seq_wraps_modulo_65536(self):
        self.plc.force_ack_seq(0xFFFF)
        self.plc.put(REG["MB_SEQ"], 0xFFFF)
        self.plc.step(1)
        r = self.host.cmd("NOP", seq=0)
        self.assertEqual((r["ack"], r["ok"]), (0, True))
        self.assertEqual(self.plc.get("ACK_SEQ"), 0)

    def test_zero_is_a_valid_seq_when_it_is_next(self):
        self.plc.force_ack_seq(0xFFFF)
        self.plc.put(REG["MB_SEQ"], 0xFFFF)
        r = self.host.cmd("NOP", seq=0)
        self.assertTrue(r["ok"])

    def test_rejected_command_is_consumed_and_never_executes_later(self):
        r = self.host.cmd("MOVE_REL", axes={8: (500, 1000, 10000)})       # idle: NOT_ARMED
        self.assertEqual(r["error"], "NOT_ARMED")
        before = len(self.plc.executed)
        host_state = self.host
        to_arm = host_state.write_config()
        r2 = self.host.cmd("ARM")
        self.assertTrue(r2["ok"])
        self.plc.step(50)                                                  # state changed: still must not run
        self.assertFalse(any(e["name"] == "MOVE_REL" for e in self.plc.executed[before:]))
        self.assertEqual(self.plc.axes[8].emitted, 0)

    def test_relative_move_runs_only_in_the_scan_that_consumes_its_seq(self):
        to_arm = self.host
        self.host.write_config()
        self.assertTrue(self.host.cmd("ARM")["ok"])
        r = self.host.cmd("MOVE_REL", axes={8: (400, 1000, 10000)})
        self.assertTrue(r["ok"])
        # rewriting the staged words later never changes the move in progress
        self.plc.put(self.plc.C.ax_cmd(8), [9999, 0, 1, 0, 1, 0])
        self.plc.put(REG["MB_SEQ"], r["ack"])                              # and the same SEQ again does nothing
        self.plc.step(500)
        self.assertEqual(self.plc.axes[8].emitted, 400)
        self.assertEqual(sum(1 for e in self.plc.executed if e["name"] == "MOVE_REL"), 1)


class TestCheckWord(unittest.TestCase):
    def setUp(self):
        self.plc, self.host = make()
        to_idle(self.plc, self.host)

    def test_wrong_check_is_consumed_and_rejected_not_executed(self):
        n = len(self.plc.executed)
        r = self.host.cmd("NOP", check=0x1234)
        self.assertEqual(r["error"], "CHECK")
        self.assertEqual(r["status"], 2)
        self.assertEqual(len(self.plc.executed), n)
        self.assertEqual(r["ack"], self.plc.get("ACK_SEQ"))                # consumed: the host may use the next SEQ
        self.assertTrue(self.host.cmd("NOP")["ok"])

    def test_zeroed_mailbox_with_next_seq_fails_the_check(self):
        self.plc.put(REG["MB_OPCODE"], [0] * 7)
        self.plc.put(REG["MB_SEQ"], (self.plc.get("ACK_SEQ") + 1) & 0xFFFF)
        self.plc.step(1)
        self.assertEqual(ERR_NAME[self.plc.get("LAST_ERROR")], "CHECK")

    def test_seq_landing_ahead_of_its_payload_fails(self):
        r = self.host.cmd("NOP")
        # SEQ moves on, payload (and its check, computed with the OLD seq) does not
        self.plc.put(REG["MB_SEQ"], (r["ack"] + 1) & 0xFFFF)
        self.plc.step(1)
        self.assertEqual(ERR_NAME[self.plc.get("LAST_ERROR")], "CHECK")

    def test_a_changed_axis_word_fails_the_check(self):
        self.host.write_config()
        self.host.cmd("ARM")
        code, seq = OP["MOVE_REL"], (self.plc.get("ACK_SEQ") + 1) & 0xFFFF
        aw = split32(100) + split32(1000) + split32(10000)
        words = [seq, code, 1 << 8, 0, 0, 0, 0] + aw
        self.plc.put(self.plc.C.ax_cmd(8), [aw[0] + 1] + aw[1:])           # one word differs from what the check covered
        self.plc.put(REG["MB_OPCODE"], [code, 1 << 8, 0, 0, 0, 0, M.check_word(words)])
        self.plc.put(REG["MB_SEQ"], seq)
        self.plc.step(1)
        self.assertEqual(ERR_NAME[self.plc.get("LAST_ERROR")], "CHECK")
        self.assertEqual(self.plc.axes[8].emitted, 0)

    def test_check_covers_axes_only_through_the_mask(self):
        self.host.write_config()
        self.host.cmd("ARM")
        # an unmasked axis's words may be anything; they are not covered and not used
        self.plc.put(self.plc.C.ax_cmd(2), [7, 7, 7, 7, 7, 7])
        r = self.host.cmd("NOP")
        self.assertTrue(r["ok"])


class TestGatingMatrixFromJson(unittest.TestCase):
    """Every cell of regmap.json gating_matrix, driven against the mock."""
    COMMANDS = {
        "NOP": dict(name="NOP"), "ARM": dict(name="ARM"), "DISARM": dict(name="DISARM"), "STOP_ALL": dict(name="STOP_ALL"),
        "CLEAR_FAULT": dict(name="CLEAR_FAULT"),
        "MOVE_ABS": dict(name="MOVE_ABS", axes={0: (-100, 1000, 10000)}),
        "MOVE_REL": dict(name="MOVE_REL", axes={8: (100, 1000, 10000)}),
        "SET_COUNT": dict(name="SET_COUNT", axes={0: (0, 0, 0)}),
        "HOME": dict(name="HOME"),
        "VALVE_SET (all bits OFF)": dict(name="VALVE_SET", args=(1, 0, 0, 0)),
        "VALVE_SET (any bit ON)": dict(name="VALVE_SET", args=(1, 1, 0, 0)),
    }

    def drive(self, column):
        plc, host = make(hb=False)
        host.start_hb()
        if column == "wdog_tripped":
            host.stop_hb()
            plc.step(130)                                        # 650 ms of silence: trips
            host.start_hb()
            plc.step(25)                                         # heartbeat resumed, age small again
            self.assertTrue(state(plc)["wdog_tripped"])
        elif column == "stop_latched":
            plc.step(3)
            self.assertTrue(state(plc)["stop_latched"] and not state(plc)["wdog_tripped"])
        elif column == "idle":
            to_idle(plc, host)
        elif column == "armed":
            to_armed(plc, host)
            self.assertTrue(host.cmd("SET_COUNT", axes={0: (0, 0, 0)})["ok"])     # so MOVE_ABS has a count
        return plc, host

    def test_every_cell(self):
        matrix = RM["gating_matrix"]
        self.assertEqual(set(matrix), set(self.COMMANDS))
        for row, cols in matrix.items():
            for column, want in cols.items():
                with self.subTest(command=row, state=column, expect=want):
                    plc, host = self.drive(column)
                    kw = dict(self.COMMANDS[row])
                    if kw["name"] == "CLEAR_FAULT":
                        kw["args"] = (plc.get("STOP_EPOCH"), 0, 0, 0)
                    if kw["name"] == "ARM":
                        host.write_config()
                    r = host.cmd(**kw)
                    if want.startswith("reject:"):
                        self.assertEqual((r["status"], r["error"]), (2, want.split(":")[1]))
                    else:
                        self.assertEqual((r["status"], r["error"]), (1, "OK"), want)


class TestRejectionPriority(unittest.TestCase):
    def setUp(self):
        self.plc, self.host = make()

    def armed(self):
        to_armed(self.plc, self.host)

    def test_check_beats_bad_opcode(self):
        to_idle(self.plc, self.host)
        self.assertEqual(self.host.cmd(99, check=1)["error"], "CHECK")
        self.assertEqual(self.host.cmd(99)["error"], "BAD_OPCODE")

    def test_reserved_and_bad_opcode_come_before_the_state_gate(self):
        self.plc.step(2)                                       # stop latched at boot
        self.assertEqual(self.host.cmd("HOME")["error"], "RESERVED_OPCODE")
        self.assertEqual(self.host.cmd(77)["error"], "BAD_OPCODE")

    def test_state_gate_comes_before_argument_checks(self):
        to_idle(self.plc, self.host)
        self.assertEqual(self.host.cmd("MOVE_ABS", mask=0)["error"], "NOT_ARMED")      # not BAD_MASK

    def test_watchdog_is_reported_before_stop_latched(self):
        self.host.stop_hb()
        self.plc.step(130)
        self.host.start_hb()
        self.assertEqual(self.host.cmd("MOVE_REL", axes={8: (1, 1, 1)})["error"], "WDOG_TRIPPED")

    def test_bad_mask_before_range(self):
        self.armed()
        self.assertEqual(self.host.cmd("MOVE_REL", mask=0)["error"], "BAD_MASK")

    def test_range_for_all_axes_before_per_axis_checks(self):
        self.armed()
        self.assertTrue(self.host.cmd("MOVE_REL", axes={8: (100000, 1000, 10000)})["ok"])      # axis 8 now busy
        r = self.host.cmd("MOVE_REL", axes={8: (1, 1000, 10000), 9: (1, 0, 10000)})            # 8 BUSY, 9 RANGE
        self.assertEqual((r["error"], r["axis"]), ("RANGE", 9))

    def test_per_axis_order_fault_busy_count_limit(self):
        self.armed()
        self.assertTrue(self.host.cmd("SET_COUNT", axes={0: (0, 0, 0), 1: (0, 0, 0)})["ok"])
        # busy axis 0 and an axis with a latched fault would need a stop; use persistent fault on axis 3 first
        self.assertTrue(self.host.cmd("MOVE_ABS", axes={0: (-4000, 100, 1000)})["ok"])
        r = self.host.cmd("MOVE_ABS", axes={0: (-1, 1000, 10000), 1: (-5000, 1000, 10000)})    # 0 BUSY beats 1 LIMIT
        self.assertEqual((r["error"], r["axis"]), ("BUSY", 0))
        r = self.host.cmd("MOVE_ABS", axes={1: (-5000, 1000, 10000), 4: (-1, 1000, 10000)})    # 1 LIMIT beats 4 COUNT_INVALID
        self.assertEqual((r["error"], r["axis"]), ("LIMIT", 1))
        r = self.host.cmd("MOVE_ABS", axes={4: (-1, 1000, 10000)})
        self.assertEqual((r["error"], r["axis"]), ("COUNT_INVALID", 4))

    def test_axis_fault_beats_busy_beats_count_invalid(self):
        self.armed()
        self.assertTrue(self.host.cmd("SET_COUNT", axes={2: (0, 0, 0)})["ok"])
        self.plc.axes[2].err = 1                                              # a latched axis fault, injected directly
        self.plc.axes[2].busy = True
        r = self.host.cmd("MOVE_ABS", axes={2: (-1, 1000, 10000)})
        self.assertEqual((r["error"], r["axis"]), ("AXIS_FAULT", 2))

    def test_all_or_nothing(self):
        self.armed()
        self.assertTrue(self.host.cmd("SET_COUNT", axes={0: (0, 0, 0)})["ok"])
        r = self.host.cmd("MOVE_ABS", axes={0: (-100, 1000, 10000), 1: (-100, 1000, 10000)})   # axis 1 has no count
        self.assertEqual((r["error"], r["axis"]), ("COUNT_INVALID", 1))
        self.plc.step(100)
        self.assertEqual(self.plc.axes[0].emitted, 0)
        self.assertFalse(self.plc.axes[0].busy)


class TestMotion(unittest.TestCase):
    def setUp(self):
        self.plc, self.host = make()
        to_armed(self.plc, self.host)

    def test_move_abs_needs_a_valid_count_and_set_count_makes_one(self):
        self.assertEqual(self.host.cmd("MOVE_ABS", axes={0: (-10, 1000, 10000)})["error"], "COUNT_INVALID")
        self.assertTrue(self.host.cmd("SET_COUNT", axes={0: (-50, 0, 0)})["ok"])
        a = self.plc.axes[0]
        self.assertEqual((a.valid, a.count, a.aborted), (True, -50, False))
        self.assertTrue(self.host.cmd("MOVE_ABS", axes={0: (-10, 1000, 10000)})["ok"])

    def test_set_count_ignores_speed_and_accel_but_not_a_busy_axis(self):
        self.assertTrue(self.host.cmd("SET_COUNT", axes={0: (0, 0, 0)})["ok"])                 # speed 0 is fine here
        self.assertTrue(self.host.cmd("MOVE_REL", axes={0: (-4000, 100, 1000)})["ok"])
        self.assertEqual(self.host.cmd("SET_COUNT", axes={0: (0, 0, 0)})["error"], "BUSY")

    def test_move_rel_z_with_unknown_count_only_up_and_no_limit_check(self):
        self.assertEqual(self.host.cmd("MOVE_REL", axes={0: (-100, 1000, 10000)})["error"], "COUNT_INVALID")
        self.assertEqual(self.host.cmd("MOVE_REL", axes={0: (0, 1000, 10000)})["error"], "COUNT_INVALID")
        self.assertTrue(self.host.cmd("MOVE_REL", axes={0: (9000, 1000, 10000)})["ok"])        # up, past the Z limit: no check
        self.plc.step(400)
        self.assertFalse(self.plc.axes[0].valid)                                               # still unknown

    def test_move_rel_r_axis_is_accepted_whatever_the_count_state(self):
        self.assertTrue(self.host.cmd("MOVE_REL", axes={8: (-300, 1000, 10000)})["ok"])
        self.assertFalse(self.plc.axes[8].valid)

    def test_z_limits_for_abs_and_rel_and_r_has_none(self):
        self.assertTrue(self.host.cmd("SET_COUNT", axes={0: (-4000, 0, 0), 8: (0, 0, 0)})["ok"])
        self.assertEqual(self.host.cmd("MOVE_ABS", axes={0: (-4201, 1000, 10000)})["error"], "LIMIT")
        self.assertEqual(self.host.cmd("MOVE_ABS", axes={0: (1, 1000, 10000)})["error"], "LIMIT")
        self.assertEqual(self.host.cmd("MOVE_REL", axes={0: (-201, 1000, 10000)})["error"], "LIMIT")
        self.assertTrue(self.host.cmd("MOVE_REL", axes={0: (-200, 1000, 10000)})["ok"])
        self.assertTrue(self.host.cmd("MOVE_ABS", axes={8: (10 ** 6, 1000, 10000)})["ok"])

    def test_target_equal_to_count_is_accepted_and_done_at_once(self):
        self.assertTrue(self.host.cmd("SET_COUNT", axes={0: (-5, 0, 0)})["ok"])
        r = self.host.cmd("MOVE_ABS", axes={0: (-5, 1000, 10000)})
        self.assertTrue(r["ok"])
        a = self.plc.axes[0]
        self.assertEqual((a.busy, a.done), (False, True))
        self.assertEqual(self.plc.get("DONE_SEQ"), r["ack"])

    def test_speed_and_accel_range_is_never_clamped(self):
        self.assertTrue(self.host.cmd("SET_COUNT", axes={0: (0, 0, 0)})["ok"])
        for bad in ((-1, 0, 10000), (-1, 20001, 10000), (-1, 1000, 0), (-1, 1000, 200001)):
            with self.subTest(bad=bad):
                r = self.host.cmd("MOVE_ABS", axes={0: bad})
                self.assertEqual((r["error"], r["axis"]), ("RANGE", 0))
        self.assertTrue(self.host.cmd("MOVE_ABS", axes={0: (-1, 20000, 200000)})["ok"])        # exactly the ceiling
        self.assertEqual(self.plc.executed[-1]["axes"][0][1], 20000)                              # as requested, unclamped

    def test_r_axes_use_the_r_ceilings(self):
        self.assertEqual(self.host.cmd("MOVE_REL", axes={8: (10, 40001, 10000)})["error"], "RANGE")
        self.assertTrue(self.host.cmd("MOVE_REL", axes={8: (10, 40000, 400000)})["ok"])

    def test_trapezoid_pulse_tally_is_exact_monotone_and_bounded(self):
        dist, v, a = 10000, 10000, 100000
        self.assertTrue(self.host.cmd("SET_COUNT", axes={8: (0, 0, 0)})["ok"])
        r = self.host.cmd("MOVE_REL", axes={8: (dist, v, a)})
        self.assertTrue(r["ok"])
        t0 = self.plc.clock.now_us()
        last, last_t, finished_at = 0, t0, None
        for _ in range(600):
            self.plc.step(1)
            ax = self.plc.axes[8]
            t = self.plc.clock.now_us()
            self.assertGreaterEqual(ax.issued, last)
            self.assertLessEqual(ax.issued - last, math.ceil(v * (t - last_t) / 1e6) + 1)         # never above the speed
            self.assertLessEqual(ax.issued, dist)
            if ax.done and finished_at is None:
                finished_at = (t - t0) / 1e6
            last, last_t = ax.issued, t
        self.assertEqual(self.plc.axes[8].emitted, dist)
        self.assertEqual(self.plc.axes[8].count, dist)
        expected = dist / v + v / a                                                              # trapezoid duration
        self.assertAlmostEqual(finished_at, expected, delta=0.011)

    def test_short_move_is_triangular(self):
        dist, v, a = 100, 10000, 1000
        self.assertTrue(self.host.cmd("MOVE_REL", axes={8: (dist, v, a)})["ok"])
        t0 = self.plc.clock.now_us()
        while not self.plc.axes[8].done:
            self.plc.step(1)
        self.assertAlmostEqual((self.plc.clock.now_us() - t0) / 1e6, 2 * math.sqrt(dist / a), delta=0.011)
        self.assertEqual(self.plc.axes[8].emitted, dist)

    def test_negative_direction_counts_down(self):
        self.assertTrue(self.host.cmd("MOVE_REL", axes={8: (-250, 5000, 50000)})["ok"])
        self.plc.step(200)
        self.assertEqual(self.plc.axes[8].count, -250)
        self.assertEqual(self.plc.axes[8].emitted, 250)

    def test_stop_mid_move_aborts_idle_axes_keep_their_count(self):
        self.assertTrue(self.host.cmd("SET_COUNT", axes={0: (0, 0, 0), 1: (0, 0, 0)})["ok"])
        self.assertTrue(self.host.cmd("MOVE_REL", axes={0: (-4000, 1000, 5000)})["ok"])
        self.plc.step(60)
        self.assertTrue(self.plc.axes[0].busy)
        self.plc.put("STOP_REQ", 1)
        self.plc.step(2)
        a0, a1 = self.plc.axes[0], self.plc.axes[1]
        self.assertEqual((a0.busy, a0.done, a0.aborted, a0.valid), (False, False, True, False))
        self.assertEqual((a1.valid, a1.aborted), (True, False))
        self.assertLess(abs(a0.count), 4000)
        frozen = a0.emitted
        self.plc.step(200)
        self.assertEqual(a0.emitted, frozen)                 # IDEALISED: no pulses after a stop (the clone is UNKNOWN)

    def test_disarm_aborts_moving_axes_clears_armed_and_latches_no_stop(self):
        self.assertTrue(self.host.cmd("MOVE_REL", axes={8: (5000, 1000, 5000)})["ok"])
        self.plc.step(20)
        self.assertTrue(self.host.cmd("DISARM")["ok"])
        s = state(self.plc)
        self.assertFalse(s["armed"] or s["stop_latched"])
        self.assertTrue(self.plc.axes[8].aborted)

    def test_done_seq_waits_for_every_earlier_command(self):
        r5 = self.host.cmd("MOVE_REL", axes={8: (20000, 5000, 50000)})
        self.assertTrue(r5["ok"])
        r6 = self.host.cmd("NOP")
        self.assertEqual(self.plc.get("DONE_SEQ"), (r5["ack"] - 1) & 0xFFFF)                # the move is unfinished
        self.assertEqual(r6["ack"], (r5["ack"] + 1) & 0xFFFF)
        self.plc.step(900)                                                                 # the move takes 4.1 s
        self.assertEqual(self.plc.get("DONE_SEQ"), r6["ack"])

    def test_rejected_command_finishes_at_once(self):
        r = self.host.cmd("MOVE_ABS", axes={0: (0, 1000, 10000)})                             # COUNT_INVALID
        self.assertEqual(self.plc.get("DONE_SEQ"), r["ack"])


class TestGuessMsBusyAfterAbort(unittest.TestCase):
    """body='guess_ms' with guess_decel_on_abort=True: a model of the best-estimate build's reason 4 (2026-11-02). After an
    abort the hardware train decelerates instead of being cut (GUESS; bench T8 and T15 decide which), and a move request
    on that axis while its busy flag is still ON is refused by module B: PULSE_ENGINE fault, reason 4, no pulse, never
    DONE. A model of the build as its author states it, never of the clone."""

    LONG = (20000, 5000, 5000)          # R axis: 5000 Hz, ramp t = 1000 ms, so a stop while cruising runs on for 1 s

    def setUp(self):
        self.plc, self.host = make(body="guess_ms", guess_decel_on_abort=True)
        to_armed(self.plc, self.host)

    def _stop_while_cruising(self, axis=8):
        self.assertTrue(self.host.cmd("MOVE_REL", axes={axis: self.LONG})["ok"])
        self.plc.step(300)                                                   # 1.5 s: past the 1 s ramp, cruising
        self.plc.put("STOP_REQ", 1)
        self.plc.step(2)
        ax = self.plc.axes[axis]
        self.assertEqual((ax.busy, ax.done, ax.aborted, ax.valid), (False, False, True, False))
        self.assertTrue(ax.hw_running(self.plc.clock.now_us()), "the train still decelerates after the abort")
        return ax

    def _rearm(self):
        to_idle(self.plc, self.host)
        self.host.write_config()
        self.assertTrue(self.host.cmd("ARM")["ok"])

    def _done_bit(self, axis):
        return self.plc.get(self.plc.C.ax_status(axis)) >> self.plc.C.AXB["DONE"] & 1

    def test_reason_four_is_busy(self):
        self.assertEqual(M.GUESS_REASON["BUSY"], 4)
        self.assertEqual(M.GUESS_REASON["RANGE"], 1)

    def test_the_option_needs_the_guess_body(self):
        with self.assertRaises(ValueError):
            M.MockPlc(guess_decel_on_abort=True)
        self.assertFalse(M.MockPlc(body="guess_ms").guess_decel_on_abort, "off by default")

    def test_a_move_while_the_train_runs_on_is_refused_with_reason_four_and_never_done(self):
        ax = self._stop_while_cruising()
        count_at_abort, e_stop = ax.count, ax.emitted
        self._rearm()
        self.assertTrue(ax.hw_running(self.plc.clock.now_us()))
        r = self.host.cmd("MOVE_REL", axes={8: (1000, 5000, 5000)})
        self.assertTrue(r["ok"], r)                                          # module A accepts it
        self.assertEqual(self.plc.guess_reason[8], 4)
        self.assertEqual(state(self.plc)["fault_code"], 0, "PFAULT in the request scan, FAULT_CODE in the next")
        self.plc.step(1)
        s = state(self.plc)
        self.assertEqual(s["fault_code"], self.plc.C.FAULT["PULSE_ENGINE"])
        self.assertEqual(s["fault_code"], 1)
        self.assertTrue(s["stop_latched"])
        self.assertFalse(s["armed"])
        self.assertEqual(self.plc.C.CAUSE_name[s["stop_cause"]], "FAULT")
        self.assertEqual((ax.busy, ax.done, ax.aborted), (False, False, False), "DONE and ABORTED cleared, not started")
        for _ in range(300):                                                 # the old train ends inside this
            self.plc.step(1)
            self.assertFalse(ax.done or self._done_bit(8), "the old train must not finish the refused move")
        self.assertFalse(ax.hw_running(self.plc.clock.now_us()))
        run_on = ax.emitted - e_stop
        self.assertTrue(2400 < run_on <= 2500, run_on)                        # about v^2 / 2a = 2500 pulses of deceleration
        e_end = ax.emitted
        self.plc.step(100)
        self.assertEqual(ax.emitted, e_end, "no pulse of the refused move")
        self.assertEqual(ax.count, count_at_abort, "the reported count stays where the abort left it")
        self.assertEqual(self.plc.guess_reason[8], 4)

    def test_once_the_train_has_stopped_the_same_move_runs(self):
        ax = self._stop_while_cruising()
        self.plc.step(220)                                                   # 1.1 s: the 1 s deceleration is over
        self.assertFalse(ax.hw_running(self.plc.clock.now_us()))
        self._rearm()
        self.assertTrue(self.host.cmd("MOVE_REL", axes={8: (1000, 5000, 5000)})["ok"])
        self.plc.step(1)
        self.assertEqual(self.plc.guess_reason[8], 0)
        self.assertEqual(state(self.plc)["fault_code"], 0)
        self.assertTrue(ax.busy)
        self.plc.step(400)
        self.assertTrue(ax.done and self._done_bit(8))

    def test_other_axes_are_not_refused_and_the_refusal_aborts_them_like_reason_one(self):
        self._stop_while_cruising()
        self._rearm()
        self.assertTrue(self.host.cmd("MOVE_REL", axes={9: self.LONG})["ok"])  # a different channel: accepted
        self.plc.step(1)
        self.assertEqual(self.plc.guess_reason[9], 0)
        self.assertTrue(self.plc.axes[9].busy)
        self.assertTrue(self.host.cmd("MOVE_REL", axes={8: (1000, 5000, 5000)})["ok"])
        self.assertEqual(self.plc.guess_reason[8], 4)
        self.plc.step(1)                                                     # the PULSE_ENGINE stop event
        a9 = self.plc.axes[9]
        self.assertEqual((a9.busy, a9.aborted), (False, True))
        self.assertTrue(a9.hw_running(self.plc.clock.now_us()), "axis 9 now runs on too")

    def test_disarm_also_leaves_the_train_running_on(self):
        self.assertTrue(self.host.cmd("MOVE_REL", axes={8: self.LONG})["ok"])
        self.plc.step(300)
        self.assertTrue(self.host.cmd("DISARM")["ok"])
        self.assertTrue(self.plc.axes[8].hw_running(self.plc.clock.now_us()))

    def test_default_off_cuts_the_train_and_the_next_move_runs(self):
        plc, host = make(body="guess_ms")
        to_armed(plc, host)
        self.assertTrue(host.cmd("MOVE_REL", axes={8: self.LONG})["ok"])
        plc.step(300)
        plc.put("STOP_REQ", 1)
        plc.step(2)
        ax = plc.axes[8]
        self.assertFalse(ax.hw_running(plc.clock.now_us()))
        e_stop = ax.emitted
        plc.step(5)
        self.assertEqual(ax.emitted, e_stop, "IDEALISED: no pulse after the stop")
        to_idle(plc, host)
        host.write_config()
        self.assertTrue(host.cmd("ARM")["ok"])
        self.assertTrue(host.cmd("MOVE_REL", axes={8: (1000, 5000, 5000)})["ok"])
        plc.step(1)
        self.assertEqual((plc.guess_reason[8], state(plc)["fault_code"]), (0, 0))
        self.assertTrue(ax.busy)


class TestStopAndWatchdog(unittest.TestCase):
    def test_stop_req_latches_with_epoch_cause_and_counter(self):
        plc, host = make()
        to_armed(plc, host)
        e0 = state(plc)["stop_epoch"]
        plc.put("STOP_REQ", 1)
        plc.step(1)
        s = state(plc)
        self.assertEqual((s["stop_latched"], s["armed"], s["stop_cause"]), (True, False, 2))
        self.assertEqual((s["stop_epoch"], s["stop_req_count"], plc.get("STOP_REQ")), ((e0 + 1) & 0xFFFF, 1, 0))

    def test_stop_while_latched_bumps_the_epoch_and_keeps_the_first_cause(self):
        plc, host = make()
        plc.step(2)
        plc.put("STOP_REQ", 1)
        plc.step(1)
        s = state(plc)
        self.assertEqual((s["stop_cause"], s["stop_epoch"]), (1, 2))
        self.assertTrue(host.cmd("STOP_ALL")["ok"])
        self.assertEqual(state(plc)["stop_epoch"], 3)

    def test_stop_all_opcode_cause_and_idempotent(self):
        plc, host = make()
        to_armed(plc, host)
        self.assertTrue(host.cmd("STOP_ALL")["ok"])
        self.assertEqual(state(plc)["stop_cause"], 3)
        self.assertTrue(host.cmd("STOP_ALL")["ok"])
        self.assertTrue(state(plc)["stop_latched"])

    def test_stop_judged_before_the_mailbox_in_the_same_scan(self):
        plc, host = make()
        to_armed(plc, host)
        host.cmd("SET_COUNT", axes={8: (0, 0, 0)})
        plc.put("STOP_REQ", 1)                                   # both become visible together
        r = host.cmd("MOVE_REL", axes={8: (500, 1000, 10000)})
        self.assertEqual(r["error"], "STOP_LATCHED")
        self.assertEqual(plc.axes[8].emitted, 0)

    def test_stop_req_consumed_by_subtraction_not_by_zeroing(self):
        plc, _ = make(hb=False)
        plc.step(1)
        plc.put("HOST_HB", 1)
        plc.put("STOP_REQ", 1)
        plc.hook_after_sample = lambda p: p.put("STOP_REQ", 3)    # a write lands between the sample and the clear
        plc.step(1)
        plc.hook_after_sample = None
        self.assertEqual(plc.get("STOP_REQ"), 2)                  # 3 - 1: the late value is not lost

    def test_a_stop_request_arriving_after_the_sample_is_not_wiped(self):
        plc, _ = make(hb=False)
        plc.step(2)
        e0 = state(plc)["stop_epoch"]
        plc.hook_after_sample = lambda p: p.put("STOP_REQ", 1)    # sampled as 0, written before the clear stage
        plc.step(1)
        plc.hook_after_sample = None
        self.assertEqual(plc.get("STOP_REQ"), 1)                  # still pending
        self.assertEqual(state(plc)["stop_epoch"], e0)            # not yet a stop event
        plc.step(1)
        self.assertEqual((plc.get("STOP_REQ"), state(plc)["stop_epoch"]), (0, e0 + 1))

    def test_watchdog_trips_strictly_after_the_window(self):
        plc, host = make(hb=False)
        host.beat()
        plc.step(1)
        host.beat()                                              # the change is sampled at the next scan
        plc.step(1)
        self.assertFalse(state(plc)["wdog_tripped"])
        last_change_scan = plc.scans
        tripped_at = None
        for _ in range(130):
            plc.step(1)
            if state(plc)["wdog_tripped"]:
                tripped_at = plc.scans
                break
        age_ms = (tripped_at - last_change_scan) * 5
        self.assertEqual(age_ms, 505)                           # age 500 does not trip: strictly greater
        self.assertEqual(plc.get("HOST_HB_AGE_MS"), 505)

    def test_resumed_heartbeat_does_nothing_and_only_clear_fault_clears(self):
        plc, host = make(hb=False)
        plc.step(130)
        self.assertTrue(state(plc)["wdog_tripped"])
        host.start_hb()
        plc.step(60)
        self.assertTrue(state(plc)["wdog_tripped"])
        r = host.cmd("CLEAR_FAULT", args=(plc.get("STOP_EPOCH"), 0, 0, 0))
        self.assertTrue(r["ok"])
        self.assertFalse(state(plc)["wdog_tripped"] or state(plc)["stop_latched"])

    def test_rewriting_the_same_heartbeat_value_counts_as_silence(self):
        plc, host = make(hb=False)
        plc.put("HOST_HB", 5)
        for _ in range(130):
            plc.put("HOST_HB", 5)
            plc.step(1)
        self.assertTrue(state(plc)["wdog_tripped"])

    def test_clear_fault_is_refused_host_silent_while_the_heartbeat_is_silent(self):
        plc, host = make(hb=False)
        plc.step(130)
        epoch = plc.get("STOP_EPOCH")
        r = host.cmd("CLEAR_FAULT", args=(epoch, 0, 0, 0))
        self.assertEqual(r["error"], "HOST_SILENT")
        host.start_hb()
        plc.step(30)                                              # 150 ms: past the first 100 ms beat
        self.assertTrue(host.cmd("CLEAR_FAULT", args=(epoch, 0, 0, 0))["ok"])

    def test_clear_fault_not_reset_when_a_stop_event_followed_the_read(self):
        plc, host = make()
        plc.step(2)
        epoch = plc.get("STOP_EPOCH")
        plc.put("STOP_REQ", 1)                                    # the stop door fires after the host read the epoch
        plc.step(2)
        r = host.cmd("CLEAR_FAULT", args=(epoch, 0, 0, 0))
        self.assertEqual(r["error"], "NOT_RESET")
        self.assertTrue(state(plc)["stop_latched"])
        self.assertTrue(host.cmd("CLEAR_FAULT", args=(plc.get("STOP_EPOCH"), 0, 0, 0))["ok"])

    def test_clear_fault_fault_active_until_the_condition_goes(self):
        plc, host = make()
        to_armed(plc, host)
        plc.inject_axis_fault(8, persistent=True)
        plc.step(2)
        s = state(plc)
        self.assertEqual((s["stop_cause"], s["fault_code"]), (5, 1))
        self.assertEqual(plc.get("AXIS_FAULT_MASK"), 1 << 8)
        r = host.cmd("CLEAR_FAULT", args=(plc.get("STOP_EPOCH"), 0, 0, 0))
        self.assertEqual(r["error"], "FAULT_ACTIVE")
        plc.clear_fault_condition()
        self.assertTrue(host.cmd("CLEAR_FAULT", args=(plc.get("STOP_EPOCH"), 0, 0, 0))["ok"])
        s = state(plc)
        self.assertEqual((s["stop_latched"], s["fault_code"], plc.get("AXIS_FAULT_MASK")), (False, 0, 0))
        self.assertEqual(plc.get(306 + 4 * 8 + 1), 0)             # AX_STATUS[8].ERR cleared

    def test_clear_fault_does_not_arm_and_does_not_restore_counts_or_touch_valves(self):
        plc, host = make()
        to_armed(plc, host)
        host.cmd("SET_COUNT", axes={8: (0, 0, 0), 0: (0, 0, 0)})
        host.cmd("VALVE_SET", args=(1, 1, 0, 0))
        host.cmd("MOVE_REL", axes={8: (100000, 1000, 10000)})
        plc.step(10)
        plc.put("STOP_REQ", 1)
        plc.step(2)
        self.assertTrue(host.cmd("CLEAR_FAULT", args=(plc.get("STOP_EPOCH"), 0, 0, 0))["ok"])
        s = state(plc)
        self.assertFalse(s["armed"])
        self.assertFalse(plc.axes[8].valid)
        self.assertTrue(plc.axes[0].valid)                         # an idle axis kept its count
        self.assertEqual(s["valve_cmd"], 1)                        # HOLD: untouched
        self.assertEqual(plc.get("STOP_EPOCH"), s["stop_epoch"])


class TestArm(unittest.TestCase):
    def setUp(self):
        self.plc, self.host = make()
        to_idle(self.plc, self.host)

    def arm_error(self, **cfg):
        self.host.write_config(**{k: v for k, v in cfg.items() if k != "check"}, check=cfg.get("check"))
        return self.host.cmd("ARM")["error"]

    def test_arm_with_a_good_config(self):
        self.host.write_config()
        self.assertTrue(self.host.cmd("ARM")["ok"])
        self.assertTrue(state(self.plc)["armed"])

    def test_config_invalid_cases(self):
        cases = {
            "check mismatch": dict(check=0x1111), "policy 2": dict(policy=2), "window 199": dict(wdog=199),
            "window 5001": dict(wdog=5001), "z lo above hi": dict(zlo=10, zhi=0), "z speed unset": dict(zs=0),
            "r accel unset": dict(ra=0), "z speed above cap": dict(zs=20001), "r speed above cap": dict(rs=40001),
            "z accel above cap": dict(za=200001),
        }
        for name, cfg in cases.items():
            with self.subTest(name):
                self.assertEqual(self.arm_error(**cfg), "CONFIG_INVALID")
                self.assertFalse(state(self.plc)["armed"])

    def test_window_bounds_are_inclusive(self):
        self.assertEqual(self.arm_error(wdog=200), "OK")
        self.host.cmd("DISARM")
        self.assertEqual(self.arm_error(wdog=5000), "OK")

    def test_arm_is_refused_while_any_cap_is_zero(self):
        plc, host = make(caps=None)
        to_idle(plc, host)
        host.write_config()
        self.assertEqual(host.cmd("ARM")["error"], "CONFIG_INVALID")
        self.assertEqual(M.join_u32(*plc.get("CAP_Z_MAX_SPEED", 2)), 0)

    def test_already_armed_and_disarm_rewrite_rearm(self):
        self.host.write_config()
        self.assertTrue(self.host.cmd("ARM")["ok"])
        self.assertEqual(self.host.cmd("ARM")["error"], "ALREADY_ARMED")
        self.assertTrue(self.host.cmd("DISARM")["ok"])
        self.assertTrue(self.host.cmd("ARM")["ok"])

    def test_config_is_latched_at_arm_a_later_write_changes_nothing(self):
        self.host.write_config(policy=1, wdog=1000)
        self.assertTrue(self.host.cmd("ARM")["ok"])
        self.assertEqual((self.plc.get("ACTIVE_VALVE_POLICY"), self.plc.get("ACTIVE_WDOG_MS")), (1, 1000))
        self.host.write_config(policy=0, wdog=300)
        self.plc.step(5)
        self.assertEqual((self.plc.get("ACTIVE_VALVE_POLICY"), self.plc.get("ACTIVE_WDOG_MS")), (1, 1000))
        self.host.cmd("DISARM")
        self.assertTrue(self.host.cmd("ARM")["ok"])
        self.assertEqual((self.plc.get("ACTIVE_VALVE_POLICY"), self.plc.get("ACTIVE_WDOG_MS")), (0, 300))

    def test_latched_window_is_the_one_the_watchdog_uses(self):
        self.host.write_config(wdog=1000)
        self.assertTrue(self.host.cmd("ARM")["ok"])
        self.host.stop_hb()
        self.plc.step(130)                                         # 650 ms silent: inside 1000
        self.assertFalse(state(self.plc)["wdog_tripped"])
        self.plc.step(80)
        self.assertTrue(state(self.plc)["wdog_tripped"])

    def test_arm_moves_nothing_and_switches_nothing(self):
        self.host.write_config()
        before = state(self.plc)
        self.assertTrue(self.host.cmd("ARM")["ok"])
        self.assertEqual((self.plc.get("VALVE_STATE"), self.plc.get("AXIS_BUSY_MASK")), (before["valve_state"], 0))
        self.assertEqual(sum(a.emitted for a in self.plc.axes), 0)

    def test_z_limit_words_are_the_latched_ones(self):
        self.host.write_config(zlo=-100, zhi=-10)
        self.host.cmd("ARM")
        self.host.cmd("SET_COUNT", axes={0: (-50, 0, 0)})
        self.assertEqual(self.host.cmd("MOVE_ABS", axes={0: (-101, 1000, 10000)})["error"], "LIMIT")
        self.assertTrue(self.host.cmd("MOVE_ABS", axes={0: (-100, 1000, 10000)})["ok"])


class TestValves(unittest.TestCase):
    def test_valve_set_semantics(self):
        plc, host = make()
        to_armed(plc, host)
        self.assertTrue(host.cmd("VALVE_SET", args=(0b0101, 0b0101, 0, 0))["ok"])
        self.assertEqual((plc.get("VALVE_CMD"), plc.get("VALVE_STATE")), (0b0101, 0b0101))
        self.assertTrue(host.cmd("VALVE_SET", args=(0b0001, 0, 0, 0))["ok"])
        self.assertEqual(plc.get("VALVE_CMD"), 0b0100)
        self.assertTrue(host.cmd("VALVE_SET", args=(0b1000_0000, 0b1000_0000, 0, 0))["ok"])
        self.assertEqual(plc.get("VALVE_STATE"), 0b1000_0100)

    def test_valve_mask_errors(self):
        plc, host = make()
        to_armed(plc, host)
        for args in ((0, 0), (0x100, 0), (1, 0x100), (0xFFFF, 0), (0b01, 0b10), (0, 1)):
            with self.subTest(args=args):
                r = host.cmd("VALVE_SET", args=(args[0], args[1], 0, 0))
                self.assertEqual(r["error"], "VALVE_MASK")
        self.assertEqual(plc.get("VALVE_CMD"), 0)

    def test_valve_on_needs_armed_but_off_is_accepted_everywhere(self):
        plc, host = make()
        plc.step(2)                                                      # stop latched
        self.assertEqual(host.cmd("VALVE_SET", args=(1, 1, 0, 0))["error"], "STOP_LATCHED")
        self.assertTrue(host.cmd("VALVE_SET", args=(1, 0, 0, 0))["ok"])
        to_idle(plc, host)
        self.assertEqual(host.cmd("VALVE_SET", args=(1, 1, 0, 0))["error"], "NOT_ARMED")

    def test_hold_policy_leaves_valves_on_at_a_stop(self):
        plc, host = make()
        to_armed(plc, host, policy=0)
        host.cmd("VALVE_SET", args=(0b11, 0b11, 0, 0))
        plc.put("STOP_REQ", 1)
        plc.step(2)
        s = state(plc)
        self.assertEqual((s["valve_cmd"], s["valve_state"], plc.get("ACTIVE_VALVE_POLICY")), (0b11, 0b11, 0))

    def test_drop_policy_switches_all_off_at_each_kind_of_stop(self):
        for how in ("STOP_REQ", "STOP_ALL", "WATCHDOG", "FAULT"):
            with self.subTest(how=how):
                plc, host = make()
                to_armed(plc, host, policy=1)
                host.cmd("VALVE_SET", args=(0xFF, 0xFF, 0, 0))
                self.assertEqual(plc.get("VALVE_STATE"), 0xFF)
                if how == "STOP_REQ":
                    plc.put("STOP_REQ", 1)
                elif how == "STOP_ALL":
                    host.cmd("STOP_ALL")
                elif how == "WATCHDOG":
                    host.stop_hb()
                    plc.step(130)
                else:
                    plc.inject_axis_fault(0)
                plc.step(2)
                s = state(plc)
                self.assertEqual((s["valve_cmd"], s["valve_state"]), (0, 0), how)
                self.assertTrue(s["stop_latched"])

    def test_valve_outputs_never_change_on_disarm(self):
        plc, host = make()
        to_armed(plc, host, policy=1)
        host.cmd("VALVE_SET", args=(1, 1, 0, 0))
        host.cmd("DISARM")
        self.assertEqual(plc.get("VALVE_STATE"), 1)

    def test_valve_coil_mirrors_the_output_image(self):
        plc, host = make()
        to_armed(plc, host)
        host.cmd("VALVE_SET", args=(0b10, 0b10, 0, 0))
        base = M.COIL_Y_BASE + 0o40
        self.assertEqual([plc.bits[base + n] for n in range(3)], [0, 1, 0])

    def test_z_home_inputs_are_copied_raw(self):
        plc, _ = make()
        plc.set_home_inputs(0b0010_0101)
        plc.step(2)
        self.assertEqual(plc.get("Z_HOME_RAW"), 0b0010_0101)


class TestFaultHooks(unittest.TestCase):
    def test_freeze_stops_the_heartbeat_but_the_plc_still_answers(self):
        plc, host = make()
        plc.step(5)
        hb = plc.get("PLC_HB")
        plc.freeze()
        plc.clock.advance(0.5)
        self.assertEqual(plc.get("PLC_HB"), hb)
        plc.resume()
        plc.step(3)
        self.assertGreater(plc.get("PLC_HB"), hb)

    def test_restart_resets_everything_and_counts_a_boot(self):
        plc, host = make()
        to_armed(plc, host)
        host.cmd("SET_COUNT", axes={0: (0, 0, 0)})
        plc.restart()
        plc.step(2)
        s = state(plc)
        self.assertEqual((s["ack_seq"], s["armed"], s["stop_cause"], s["boot_count"]), (0, False, 1, 2))
        self.assertFalse(plc.axes[0].valid)

    def test_power_off_drops_connections_and_nothing_answers(self):
        plc = M.MockPlc()
        ch = M.InProcessChannel(plc, "a")
        ch.connect(0.2)
        plc.power_off()
        with self.assertRaises(ConnectionError):
            ch.send(b"x")
            ch.recv_exact(1, ch.now() + 0.05)
        with self.assertRaises(TimeoutError):
            M.InProcessChannel(plc, "b").connect(0.2)
        plc.power_on()
        M.InProcessChannel(plc, "c").connect(0.2)

    def test_tear_applies_only_part_of_a_block_and_drops(self):
        plc = M.MockPlc()
        plc.step(2)
        w = Wire(plc)
        plc.tear_next_write(keep=3)
        with self.assertRaises(ConnectionError):
            w.mb(struct.pack(">BHHB", 16, 160, 7, 14) + b"".join(struct.pack(">H", v) for v in (1, 2, 3, 4, 5, 6, 7)))
        self.assertEqual(plc.get(160, 7), [1, 2, 3, 0, 0, 0, 0])

    def test_tear_from_the_end_models_reordered_words(self):
        plc = M.MockPlc()
        plc.step(2)
        w = Wire(plc)
        plc.tear_next_write(keep=2, from_end=True)
        with self.assertRaises(ConnectionError):
            w.mb(struct.pack(">BHHB", 16, 160, 4, 8) + b"".join(struct.pack(">H", v) for v in (1, 2, 3, 4)))
        self.assertEqual(plc.get(160, 4), [0, 0, 3, 4])

    def test_late_tear_lets_one_scan_see_the_partial_block_then_answers(self):
        plc = M.MockPlc()
        plc.step(2)
        w = Wire(plc)
        seen = []
        plc.hook_after_sample = lambda p: seen.append(p.get(160, 4))
        plc.tear_next_write(keep=2, mode="late")
        tid, uid, body = w.mb(struct.pack(">BHHB", 16, 160, 4, 8) + b"".join(struct.pack(">H", v) for v in (1, 2, 3, 4)))
        plc.hook_after_sample = None
        self.assertEqual(seen[-1], [1, 2, 0, 0])                    # the ladder saw a torn block
        self.assertEqual(plc.get(160, 4), [1, 2, 3, 4])
        self.assertEqual(body[0], 16)

    def test_drop_before_apply_does_not_write(self):
        plc = M.MockPlc()
        plc.step(2)
        w = Wire(plc)
        plc.add_fault("drop_before_apply", kind="write")
        with self.assertRaises(ConnectionError):
            w.mb(struct.pack(">BHH", 6, 140, 9))
        self.assertEqual(plc.get(140), 0)

    def test_drop_after_apply_and_no_reply_after_apply_both_write(self):
        plc = M.MockPlc()
        plc.step(2)
        w = Wire(plc)
        plc.add_fault("drop_after_apply", kind="write")
        with self.assertRaises(ConnectionError):
            w.mb(struct.pack(">BHH", 6, 140, 9))
        self.assertEqual(plc.get(140), 9)
        w2 = Wire(plc)
        plc.add_fault("no_reply_after_apply", kind="write", addr=141)
        with self.assertRaises(TimeoutError):
            w2.mb(struct.pack(">BHH", 6, 141, 1), timeout=0.05)
        self.assertIn((w2.ch.conn.name, 141, 1), list(plc.write_log))           # applied ...
        self.assertEqual(plc.get("STOP_REQ_COUNT"), 1)                           # ... and consumed by a scan
        self.assertTrue(w2.ch.conn.alive)                           # the connection survives; only the ack is lost

    def test_fault_rules_match_on_kind_and_address(self):
        plc = M.MockPlc()
        plc.step(2)
        w = Wire(plc)
        plc.add_fault("drop_before_apply", kind="write", addr=167)
        w.mb(struct.pack(">BHH", 6, 140, 1))                         # does not touch D167: untouched
        w.mb(struct.pack(">BHH", 3, 167, 1))                         # a read: untouched
        with self.assertRaises(ConnectionError):
            w.mb(struct.pack(">BHH", 6, 167, 1))

    def test_delay_serving_adds_time_to_a_connection(self):
        plc = M.MockPlc(scan_ms=5)
        plc.step(2)
        w = Wire(plc)
        t0 = plc.clock.now_us()
        w.mb(struct.pack(">BHH", 3, 100, 1))
        base = plc.clock.now_us() - t0
        plc.delay_serving(40, conn="t")
        t0 = plc.clock.now_us()
        w.mb(struct.pack(">BHH", 3, 100, 1))
        self.assertGreaterEqual(plc.clock.now_us() - t0 - base, 35000)

    def test_block_connection_never_answers_until_released(self):
        plc = M.MockPlc()
        plc.step(2)
        w = Wire(plc)
        plc.block_connection("t")
        with self.assertRaises(TimeoutError):
            w.mb(struct.pack(">BHH", 3, 100, 1), timeout=0.1)
        self.assertEqual(plc.pending_requests("t"), 1)
        plc.unblock_connection("t")
        plc.step(2)
        self.assertEqual(plc.pending_requests("t"), 0)

    def test_block_connection_future_also_blocks_a_reconnect_until_released(self):
        plc = M.MockPlc()
        plc.step(2)
        w = Wire(plc, "t")
        plc.block_connection("t", future=True)
        with self.assertRaises(TimeoutError):
            w.mb(struct.pack(">BHH", 3, 100, 1), timeout=0.05)
        w2 = Wire(plc, "t")                                       # a reconnect under the same name
        with self.assertRaises(TimeoutError):
            w2.mb(struct.pack(">BHH", 3, 100, 1), timeout=0.05)
        w3 = Wire(plc, "other")
        self.assertEqual(w3.mb(struct.pack(">BHH", 3, 100, 1))[2][0], 3)       # other names are untouched
        plc.unblock_connection()
        w4 = Wire(plc, "t")
        self.assertEqual(w4.mb(struct.pack(">BHH", 3, 100, 1))[2][0], 3)

    def test_set_answering_false_with_drop_pending_loses_the_queued_requests_unapplied(self):
        plc = M.MockPlc()
        plc.step(2)
        w = Wire(plc, "t")
        w.ch.send(struct.pack(">HHHB", 1, 0, 6, 1) + struct.pack(">BHH", 6, 140, 77))   # queued, not yet served
        self.assertEqual(plc.pending_requests("t"), 1)
        plc.set_answering(False, drop_pending=True)
        self.assertEqual(plc.pending_requests("t"), 0)
        plc.step(3)
        self.assertEqual(plc.get(140), 0)                          # it was never applied
        plc.set_answering(True)

    def test_set_answering_false_without_drop_pending_still_serves_what_is_queued(self):
        plc = M.MockPlc()
        plc.step(2)
        w = Wire(plc, "t")
        w.ch.send(struct.pack(">HHHB", 1, 0, 6, 1) + struct.pack(">BHH", 6, 140, 77))
        plc.set_answering(False)
        plc.step(3)
        self.assertEqual(plc.get(140), 77)

    def test_force_ack_seq_keeps_the_mailbox_in_step_and_the_invariant_quiet(self):
        plc = M.MockPlc()
        plc.step(2)
        plc.force_ack_seq(0xFFFF)
        plc.step(3)                                                # no phantom command, no ACK_SEQ step violation
        self.assertEqual((plc.get("ACK_SEQ"), plc.get("MB_SEQ"), plc.get("REJECT_SEQ")), (0xFFFF, 0xFFFF, 0))
        self.assertEqual(plc.errors, [])

    def test_silent_plc_loses_requests_and_keeps_scanning(self):
        plc = M.MockPlc()
        plc.step(2)
        w = Wire(plc)
        hb = plc.get("PLC_HB")
        plc.set_answering(False)
        with self.assertRaises(TimeoutError):
            w.mb(struct.pack(">BHH", 3, 100, 1), timeout=0.1)
        self.assertGreater(plc.get("PLC_HB"), hb)
        plc.set_answering(True)
        w.mb(struct.pack(">BHH", 3, 100, 1))

    def test_frozen_plc_that_does_not_answer_in_stop(self):
        plc = M.MockPlc()
        plc.step(2)
        w = Wire(plc)
        plc.freeze(answering=False)
        with self.assertRaises(TimeoutError):
            w.mb(struct.pack(">BHH", 3, 100, 1), timeout=0.1)

    def test_apply_after_close_models_a_stale_frame(self):
        plc = M.MockPlc(apply_after_close=True)
        plc.step(2)
        w = Wire(plc)
        plc.delay_serving(30, conn="t", count=1)
        with self.assertRaises(TimeoutError):
            w.mb(struct.pack(">BHH", 6, 140, 77), timeout=0.01)
        w.ch.close()
        self.assertEqual(plc.get(140), 0)
        plc.clock.advance(0.1)
        self.assertEqual(plc.get(140), 77)                           # applied although the client is gone
        plc2 = M.MockPlc(apply_after_close=False)
        plc2.step(2)
        w2 = Wire(plc2)
        plc2.delay_serving(30, conn="t", count=1)
        with self.assertRaises(TimeoutError):
            w2.mb(struct.pack(">BHH", 6, 140, 77), timeout=0.01)
        w2.ch.close()
        plc2.clock.advance(0.1)
        self.assertEqual(plc2.get(140), 0)

    def test_inject_ladder_fault(self):
        plc, host = make()
        to_armed(plc, host)
        plc.inject_ladder_fault()
        plc.step(2)
        s = state(plc)
        self.assertEqual((s["stop_cause"], s["fault_code"]), (5, 3))


class Wire:
    """A raw Modbus client on an in-process channel."""

    def __init__(self, plc, name="t", kind="mbap"):
        self.plc, self.tid = plc, 0
        self.ch = M.InProcessChannel(plc, name, kind)
        self.ch.connect(0.5)

    def mb(self, pdu, unit=1, timeout=0.5):
        self.tid += 1
        self.ch.send(struct.pack(">HHHB", self.tid, 0, len(pdu) + 1, unit) + pdu)
        deadline = self.ch.now() + timeout
        tid, pid, ln, uid = struct.unpack(">HHHB", self.ch.recv_exact(7, deadline))
        assert (tid, pid) == (self.tid, 0)
        return tid, uid, self.ch.recv_exact(ln - 1, deadline)

    def rx(self, req, n, timeout=0.5):
        self.ch.send(req)
        return self.ch.recv_exact(n, self.ch.now() + timeout)


class TestModbusFunctions(unittest.TestCase):
    def setUp(self):
        self.plc = M.MockPlc(caps=M.ILLUSTRATIVE_CAPS)
        self.plc.step(3)
        self.w = Wire(self.plc)

    def pdu(self, *a):
        return self.w.mb(struct.pack(*a))[2]

    def test_fc03_and_fc04_read_registers(self):
        for fc in (3, 4):
            body = self.pdu(">BHH", fc, 100, 24)
            self.assertEqual(body[:2], bytes([fc, 48]))
            self.assertEqual(list(struct.unpack(">24H", body[2:])), self.plc.get(100, 24))

    def test_fc06_echo_and_effect(self):
        self.assertEqual(self.pdu(">BHH", 6, 140, 0xBEEF), struct.pack(">BHH", 6, 140, 0xBEEF))
        self.assertEqual(self.plc.get(140), 0xBEEF)

    def test_fc16_echo_and_effect(self):
        data = struct.pack(">BHHB", 16, 210, 3, 6) + struct.pack(">3H", 1, 2, 3)
        self.assertEqual(self.w.mb(data)[2], struct.pack(">BHH", 16, 210, 3))
        self.assertEqual(self.plc.get(210, 3), [1, 2, 3])

    def test_fc01_fc05_fc0f_fc02(self):
        y60 = M.COIL_Y_BASE + 0o60
        self.assertEqual(self.pdu(">BHH", 5, y60, 0xFF00), struct.pack(">BHH", 5, y60, 0xFF00))
        self.assertEqual(self.pdu(">BHH", 1, y60, 1), bytes([1, 1, 1]))
        body = self.w.mb(struct.pack(">BHHB", 15, y60, 3, 1) + bytes([0b101]))[2]
        self.assertEqual(body, struct.pack(">BHH", 15, y60, 3))
        self.assertEqual(self.pdu(">BHH", 1, y60, 3), bytes([1, 1, 0b101]))
        self.plc.set_home_inputs(0b0000_0110)
        self.plc.step(2)
        self.assertEqual(self.pdu(">BHH", 2, M.COIL_X_BASE, 8), bytes([2, 1, 0b0000_0110]))

    def test_modbus_cannot_override_a_ladder_driven_output(self):
        y40 = M.COIL_Y_BASE + 0o40
        self.pdu(">BHH", 5, y40, 0xFF00)
        self.plc.step(2)
        self.assertEqual(self.pdu(">BHH", 1, y40, 1), bytes([1, 1, 0]))
        self.assertEqual(self.plc.get("VALVE_STATE"), 0)

    def test_exceptions(self):
        cases = [
            ("illegal function", struct.pack(">BHH", 0x2B, 0, 0), bytes([0xAB, 1])),
            ("address below D100", struct.pack(">BHH", 3, 99, 1), bytes([0x83, 2])),
            ("address above D399", struct.pack(">BHH", 3, 400, 1), bytes([0x83, 2])),
            ("range crosses D399", struct.pack(">BHH", 3, 390, 11), bytes([0x83, 2])),
            ("special register area", struct.pack(">BHH", 3, 8000, 1), bytes([0x83, 2])),
            ("quantity 0", struct.pack(">BHH", 3, 100, 0), bytes([0x83, 3])),
            ("quantity 126", struct.pack(">BHH", 3, 100, 126), bytes([0x83, 3])),
            ("byte count mismatch", struct.pack(">BHHB", 16, 210, 2, 3) + bytes(3), bytes([0x90, 3])),
            ("coil value 0x1234", struct.pack(">BHH", 5, M.COIL_Y_BASE + 0o60, 0x1234), bytes([0x85, 3])),
            ("write into the X area", struct.pack(">BHH", 5, M.COIL_X_BASE, 0xFF00), bytes([0x85, 2])),
            ("coil read past the space", struct.pack(">BHH", 1, M.COIL_SPACE - 1, 2), bytes([0x81, 2])),
        ]
        for name, req, want in cases:
            with self.subTest(name):
                self.assertEqual(self.w.mb(req)[2], want)
        self.assertEqual(self.plc.get(210, 2), [0, 0])

    def test_write_limit_is_a_parameter_and_124_registers_does_not_fit_one_frame(self):
        plc = M.MockPlc(max_write_regs=10)
        plc.step(3)
        w = Wire(plc)
        over = struct.pack(">BHHB", 16, 210, 11, 22) + bytes(22)
        self.assertEqual(w.mb(over)[2], bytes([0x90, 3]))
        self.assertEqual(plc.get(210, 11), [0] * 11)
        self.assertEqual(w.mb(struct.pack(">BHHB", 16, 210, 10, 20) + bytes(20))[2][0], 16)
        # 124 registers is a 254-byte PDU, one byte past the MBAP length limit: a framing error, not an exception
        w2 = Wire(plc, "long")
        w2.ch.send(struct.pack(">HHHB", 1, 0, 255, 1) + struct.pack(">BHHB", 16, 100, 124, 248) + bytes(248))
        with self.assertRaises(ConnectionError):
            w2.ch.recv_exact(1, w2.ch.now() + 0.05)

    def test_exception_does_not_close_the_connection(self):
        self.w.mb(struct.pack(">BHH", 3, 99, 1))
        self.assertTrue(self.w.ch.conn.alive)
        self.w.mb(struct.pack(">BHH", 3, 100, 1))

    def test_wrong_unit_id_gets_silence(self):
        with self.assertRaises(TimeoutError):
            self.w.mb(struct.pack(">BHH", 3, 100, 1), unit=9, timeout=0.05)

    def test_register_offset_is_configurable(self):
        plc = M.MockPlc(modbus_offset=1000)
        plc.step(3)
        w = Wire(plc)
        self.assertEqual(w.mb(struct.pack(">BHH", 3, 1101, 1))[2], bytes([3, 2]) + struct.pack(">H", 0x4850))
        self.assertEqual(w.mb(struct.pack(">BHH", 3, 101, 1))[2], bytes([0x83, 2]))

    def test_malformed_mbap_closes_the_connection(self):
        w = Wire(self.plc, "bad")
        w.ch.send(struct.pack(">HHHB", 1, 7, 6, 1) + struct.pack(">BHH", 3, 100, 1))     # protocol id 7
        with self.assertRaises(ConnectionError):
            w.ch.recv_exact(1, w.ch.now() + 0.05)

    def test_limits_are_parameters(self):
        plc = M.MockPlc(max_read_regs=10)
        plc.step(3)
        w = Wire(plc)
        self.assertEqual(w.mb(struct.pack(">BHH", 3, 100, 11))[2], bytes([0x83, 3]))
        self.assertEqual(len(w.mb(struct.pack(">BHH", 3, 100, 10))[2]), 22)


class TestMc1eServer(unittest.TestCase):
    """The mock's 1E responder serves the RECONSTRUCTED layout (UNVERIFIED), so this only proves the mock and
    plc_link agree with each other, not that either matches a real board."""

    def test_word_read_and_write(self):
        plc = M.MockPlc()
        plc.step(3)
        w = Wire(plc, "e", kind="mc1e")
        read = bytes([1, 0xFF]) + struct.pack("<HI", 10, 100) + bytes([0x20, 0x44, 3])
        self.assertEqual(w.rx(read, 2 + 6), bytes([0x81, 0]) + struct.pack("<3H", *plc.get(100, 3)))
        write = bytes([3, 0xFF]) + struct.pack("<HI", 10, 140) + bytes([0x20, 0x44, 2]) + struct.pack("<2H", 5, 6)
        self.assertEqual(w.rx(write, 2), bytes([0x83, 0]))
        self.assertEqual(plc.get(140, 2), [5, 6])

    def test_out_of_range_and_over_limit_give_a_nonzero_end_code(self):
        plc = M.MockPlc()
        plc.step(3)
        w = Wire(plc, "e", kind="mc1e")
        self.assertEqual(w.rx(bytes([1, 0xFF]) + struct.pack("<HI", 10, 99) + bytes([0x20, 0x44, 1]), 2), bytes([0x81, 0x10]))
        self.assertEqual(w.rx(bytes([1, 0xFF]) + struct.pack("<HI", 10, 100) + bytes([0x20, 0x44, 33]), 2), bytes([0x81, 0x10]))

    def test_unsupported_subcommand_closes(self):
        plc = M.MockPlc()
        plc.step(3)
        w = Wire(plc, "e", kind="mc1e")
        with self.assertRaises(ConnectionError):
            w.rx(bytes([0, 0xFF]) + struct.pack("<HI", 10, 100) + bytes([0x20, 0x44, 1]), 2)


class TestScanModel(unittest.TestCase):
    def test_a_sequential_client_is_phase_locked_to_one_request_per_scan(self):
        for scan_ms in (1, 5, 10):
            with self.subTest(scan_ms=scan_ms):
                plc = M.MockPlc(scan_ms=scan_ms)
                plc.step(3)
                w = Wire(plc)
                costs = []
                for _ in range(20):
                    t0 = plc.clock.now_us()
                    w.mb(struct.pack(">BHH", 3, 100, 24))
                    costs.append(plc.clock.now_us() - t0)
                self.assertTrue(all(c == scan_ms * 1000 for c in costs[1:]), costs)

    def test_requests_per_end_is_configurable(self):
        for per_end, expect_ends in ((1, 3), (8, 1)):
            with self.subTest(per_end=per_end):
                plc = M.MockPlc(scan_ms=5, requests_per_end=per_end)
                plc.step(3)
                ws = [Wire(plc, "c%d" % i) for i in range(3)]
                for w in ws:
                    w.ch.send(struct.pack(">HHHB", 1, 0, 6, 1) + struct.pack(">BHH", 3, 100, 1))
                t0 = plc.clock.now_us()
                for w in ws:
                    w.ch.recv_exact(7, w.ch.now() + 0.5)
                self.assertEqual((plc.clock.now_us() - t0) // 5000, expect_ends)

    def test_a_confirmed_write_is_visible_to_the_ladder_no_later_than_the_next_scan(self):
        plc, host = make(hb=False)
        plc.step(3)
        w = Wire(plc)
        scans0 = plc.scans
        w.mb(struct.pack(">BHH", 6, 141, 1))                          # STOP_REQ, confirmed at an END
        self.assertFalse(state(plc)["stop_epoch"] == 3)
        plc.step(1)
        self.assertEqual(plc.get("STOP_REQ"), 0)                       # consumed in the very next scan
        self.assertEqual(plc.scans - scans0, 2)

    def test_scan_time_sets_the_heartbeat_rate(self):
        for scan_ms in (1, 5, 10):
            plc = M.MockPlc(scan_ms=scan_ms)
            plc.clock.advance(1.0)
            self.assertAlmostEqual(plc.get("PLC_HB"), 1000 // scan_ms, delta=1)

    def test_heartbeat_wraps_modulo_65536(self):
        plc = M.MockPlc()
        plc.step(1)
        plc.hb = 0xFFFF
        plc.step(1)
        self.assertEqual(plc.get("PLC_HB"), 0)


class TestInvariantsFuzz(unittest.TestCase):
    def test_random_traffic_never_breaks_an_invariant(self):
        """3000 seeded random operations. The mock checks every invariant after every scan and raises on a
        violation; this test adds the ACK_SEQ accounting and the stop / fault / restart noise."""
        rng = random.Random(20261101)
        plc, host = make(scan_ms=5, hb=False)
        host.start_hb()
        hb_paused = False
        base = 0
        codes = [0, 1, 2, 3, 4, 16, 17, 18, 19, 32, 5, 99]
        for i in range(3000):
            r = rng.random()
            if r < 0.04:
                host.stop_hb() if not hb_paused else host.start_hb()
                hb_paused = not hb_paused
            elif r < 0.07:
                plc.put("STOP_REQ", 1)
            elif r < 0.09:
                plc.inject_axis_fault(rng.randrange(16), persistent=rng.random() < 0.3)
            elif r < 0.10:
                plc.clear_fault_condition()
            elif r < 0.11:
                host.write_config(policy=rng.choice([0, 1, 2]), wdog=rng.choice([200, 500, 5000, 100]),
                                  check=None if rng.random() < 0.8 else 5)
            elif r < 0.115:
                plc.restart(power_cycle=rng.random() < 0.5)
                base = len(plc.consumed)
            elif r < 0.17:
                # recovery: clear the latch with the current epoch, a good config, ARM (each step may be refused)
                host.cmd("CLEAR_FAULT", args=(plc.get("STOP_EPOCH"), 0, 0, 0))
                host.write_config()
                host.cmd("ARM")
            elif r < 0.37:
                # a well-formed motion command, so the armed paths (all-or-nothing, BUSY, LIMIT) are exercised
                a = rng.randrange(16)
                name = rng.choice(["SET_COUNT", "MOVE_REL", "MOVE_REL", "MOVE_ABS"])
                tgt = rng.randrange(-4000, 1) if name != "MOVE_REL" else rng.choice([-50, 50, 200])
                host.cmd(name, axes={a: (tgt, 5000, 50000)})
            else:
                code = rng.choice(codes)
                axes = {}
                for a in rng.sample(range(16), rng.choice([0, 0, 1, 1, 2, 3])):
                    axes[a] = (rng.choice([-5000, -100, 0, 1, 77, 4000]), rng.choice([0, 1000, 20000, 90000]),
                               rng.choice([0, 1000, 200000, 900000]))
                args = (plc.get("STOP_EPOCH") if code == 4 and rng.random() < 0.7 else rng.choice([0, 1, 5, 0x1FF, 0xFFFF]),
                        rng.choice([0, 1, 5, 0x100]), 0, 0)
                ack = plc.get("ACK_SEQ")
                s = rng.random()
                seq = (ack + 1) & 0xFFFF if s < 0.85 else (ack if s < 0.9 else rng.randrange(65536))
                host.cmd(code, axes=axes, args=args, seq=seq, check=None if rng.random() < 0.9 else rng.randrange(65536),
                         scans=1)
            before = plc.get("ACK_SEQ")
            plc.step(rng.randrange(1, 30))
            self.assertIn((plc.get("ACK_SEQ") - before) & 0xFFFF, (0, 1))
            self.assertEqual(plc.get("ACK_SEQ"), (len(plc.consumed) - base) & 0xFFFF)
            self.assertEqual(plc.errors, [])
            self.assertTrue(M.check_word([0]) is not None)
            self.assertLessEqual((plc.get("ACK_SEQ") - plc.get("DONE_SEQ")) & 0xFFFF, 0xFFFF)
        self.assertGreater(len(plc.executed), 100)
        self.assertGreater(sum(a.emitted for a in plc.axes), 0)
        self.assertGreater(len(plc.consumed), 500)
        self.assertGreater(sum(1 for e in plc.executed if e["name"] in ("MOVE_REL", "MOVE_ABS")), 10)
        self.assertGreater(sum(1 for e in plc.executed if e["name"] == "ARM"), 3)


class TestTcpServer(unittest.TestCase):
    """Real sockets on loopback, real clock, scan thread."""

    def setUp(self):
        self.plc = M.MockPlc(clock=M.RealClock(), scan_ms=2, caps=M.ILLUSTRATIVE_CAPS)
        self.port = self.plc.serve()

    def tearDown(self):
        self.plc.close()

    def conn(self):
        s = socket.create_connection(("127.0.0.1", self.port), timeout=2)
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        return s

    def xact(self, s, pdu, tid=1):
        s.sendall(struct.pack(">HHHB", tid, 0, len(pdu) + 1, 1) + pdu)
        h = self.recv(s, 7)
        return self.recv(s, struct.unpack(">H", h[4:6])[0] - 1)

    @staticmethod
    def recv(s, n):
        b = b""
        while len(b) < n:
            c = s.recv(n - len(b))
            if not c:
                raise EOFError
            b += c
        return b

    def test_loopback_only(self):
        for host in ("0.0.0.0", "192.168.1.116", "10.0.0.1", ""):
            with self.assertRaises(ValueError):
                self.plc.serve(host=host)

    def test_read_and_write_over_tcp(self):
        s = self.conn()
        time.sleep(0.05)
        body = self.xact(s, struct.pack(">BHH", 3, 101, 1))
        self.assertEqual(body, bytes([3, 2]) + struct.pack(">H", 0x4850))
        self.assertEqual(self.xact(s, struct.pack(">BHH", 6, 140, 9)), struct.pack(">BHH", 6, 140, 9))
        self.assertEqual(self.plc.get(140), 9)
        s.close()

    def test_one_request_per_end_costs_about_a_scan_each(self):
        s = self.conn()
        time.sleep(0.05)
        t0 = time.monotonic()
        for i in range(20):
            self.xact(s, struct.pack(">BHH", 3, 100, 1), tid=i)
        per = (time.monotonic() - t0) / 20
        self.assertGreater(per, 0.0015)                      # not instantaneous: it waits for an END
        self.assertLess(per, 0.05)
        s.close()

    def test_connection_limit_over_tcp(self):
        self.plc.close()
        plc = M.MockPlc(clock=M.RealClock(), scan_ms=2, max_connections=2)
        port = plc.serve()
        try:
            a = socket.create_connection(("127.0.0.1", port), timeout=2)
            b = socket.create_connection(("127.0.0.1", port), timeout=2)
            time.sleep(0.1)
            c = socket.create_connection(("127.0.0.1", port), timeout=2)
            for x in (a, b, c):
                self.addCleanup(x.close)
            c.settimeout(1.0)
            try:
                c.sendall(struct.pack(">HHHB", 1, 0, 6, 1) + struct.pack(">BHH", 3, 100, 1))
                got = c.recv(16)
            except (ConnectionResetError, BrokenPipeError):     # the server had already closed: a reset is a close
                got = b""
            self.assertEqual(got, b"")                          # accepted, then closed: over the limit
            a.sendall(struct.pack(">HHHB", 1, 0, 6, 1) + struct.pack(">BHH", 3, 100, 1))
            self.assertEqual(len(self.recv(a, 7)), 7)           # the two that fit still work
            a.close()
            time.sleep(0.1)
            d = socket.create_connection(("127.0.0.1", port), timeout=2)    # a slot is free again
            self.addCleanup(d.close)
            d.sendall(struct.pack(">HHHB", 1, 0, 6, 1) + struct.pack(">BHH", 3, 100, 1))
            self.assertEqual(len(self.recv(d, 7)), 7)
            for x in (b, c, d):
                x.close()
        finally:
            plc.close()

    def test_mc1e_over_tcp(self):
        port = self.plc.serve(kind="mc1e")
        s = socket.create_connection(("127.0.0.1", port), timeout=2)
        s.sendall(bytes([1, 0xFF]) + struct.pack("<HI", 10, 101) + bytes([0x20, 0x44, 1]))
        self.assertEqual(self.recv(s, 4), bytes([0x81, 0]) + struct.pack("<H", 0x4850))
        s.close()


class TestInProcessConnectionLimit(unittest.TestCase):
    def test_limit_two_and_four_are_honoured_and_slots_are_reusable(self):
        for limit in (2, 4):
            with self.subTest(limit=limit):
                plc = M.MockPlc(max_connections=limit)
                plc.step(3)
                wires = [Wire(plc, "w%d" % i) for i in range(limit)]
                over = Wire(plc, "over")
                with self.assertRaises(ConnectionError):
                    over.mb(struct.pack(">BHH", 3, 100, 1))
                self.assertEqual(len(plc.connections()), limit)
                for w in wires:
                    w.mb(struct.pack(">BHH", 3, 100, 1))                  # every admitted one works
                wires[0].ch.close()
                again = Wire(plc, "again")
                again.mb(struct.pack(">BHH", 3, 100, 1))
                self.assertEqual(len(plc.connections()), limit)


if __name__ == "__main__":
    unittest.main()
