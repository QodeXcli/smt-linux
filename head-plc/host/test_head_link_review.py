#!/usr/bin/env python3
"""test_head_link_review.py: tests for the combined review fixes of group "sidecar" (head_link_service.py), items 2, 5, 6, 9, 11, 12, 13,
22 (completion pass), 25, 36, 43, 44, 73 and 75; and, at the end of the file, for the regression review fixes of the same group
(docs/SAFETY-RESIDUALS.md, 2026-11-06 "regression review fixes: sidecar"): rank 2 (HL1 lost with a live parent), rank 12 (the cached armed
flag), rank 38 (the STATUS_FRESH_S gate, in CommandLockTests) and rank 39 (QUEUED before WRITING).

STATUS: each test here was written to FAIL on the code of commit 8b3e813 (the sidecar as the review found it) and to pass on the fixed
code. docs/SAFETY-RESIDUALS.md, 2026-11-05 "combined review fixes: sidecar", lists every item and what was done about it. These tests run
against loopback sockets, the mock PLC and the stdlib only. They say nothing about a PLC, a board or the machine, and nothing here is
sent to a machine address (net_guard.py, installed by loopback_only.py, refuses it).

Run from the repository root:  python3 -I -m unittest discover -s head-plc/host -p 'test_head_*.py' -v
Regenerate the wire vectors (sidecar_wire_vectors.txt):  python3 -I head-plc/host/test_head_link_review.py --write
"""
import ast
import contextlib
import dataclasses
import importlib
import io
import logging
import os
import re
import socket
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import loopback_only  # noqa: E402,F401  (keeps this process on loopback: net_guard, regression review rank 40)
import test_head_link_service as T  # noqa: E402  (the helpers; importing the module does not re-run its tests)

hl = T.hl
drain = T.drain
VECTOR_FILE = os.path.join(HERE, "sidecar_wire_vectors.txt")


def wait_until(predicate, timeout, step=0.01):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(step)
    return predicate()


def parse(line):
    verb, fields = hl.parse_hl1(line)
    return verb, fields


# ---------------------------------------------------------------------------------------------------------------------
# Item 2: the parent-death STOP_REQ when HL1 is lost at the same moment (docs/HEAD-BACKEND.md section 7.3)
# ---------------------------------------------------------------------------------------------------------------------
class ProcessCase(T.SidecarProcessBase):
    def mock_plc(self):
        M = importlib.import_module("mock_plc")
        plc = M.MockPlc(clock=M.RealClock(), scan_ms=2)
        self.addCleanup(plc.close)
        return plc, plc.serve()

    def stand_in_parent(self):
        """A process that plays the server: its pid is the sidecar's --parent-pid. Killing and reaping it makes the pid gone."""
        proc = subprocess.Popen([sys.executable, "-I", "-c", "import time; time.sleep(120)"])

        def reap():
            if proc.poll() is None:
                proc.kill()
            proc.wait()
        self.addCleanup(reap)
        return proc

    def hello(self, port, pid):
        sock = self.connect(port)
        sock.sendall(("HELLO token=%s pid=%d main_tid=7\n" % (T.TOKEN, pid)).encode("ascii"))
        return sock

    def read_until(self, sock, predicate, timeout=8.0):
        """Lines from the sidecar until `predicate(line)` is true. Returns every line read."""
        seen = []
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            got = self.read_lines(sock, 1)
            if not got:
                break
            seen.append(got[0])
            if predicate(got[0]):
                return seen
        self.fail("the line never came; saw %r" % (seen,))

    @staticmethod
    def arm(plc):
        """The mock does not answer a connect made while it is armed, so the arm comes after the connection (as in ReqCase.up_link)."""
        plc.active_wdog = 60000
        plc.stop_latched = False
        plc.stop_cause = 0
        plc.armed = True


class ParentDeathWithHl1OpenTests(ProcessCase):
    def armed_sidecar(self):
        plc, plc_port = self.mock_plc()
        parent = self.stand_in_parent()
        proc = self.start(parent_pid=parent.pid, port=plc_port)
        port, _ = self.ready(proc)
        sock = self.hello(port, parent.pid)
        self.read_until(sock, lambda x: x.startswith("ST "))
        self.arm(plc)
        self.read_until(sock, lambda x: x.startswith("ST ") and "state=ARMED" in x)
        return plc, parent, proc, sock

    def test_the_server_dying_with_hl1_open_writes_one_stop_req_and_exits_10(self):
        # Review item 2. A killed server closes its socket and its stdin pipe together. The sidecar used to see the socket first, return
        # EXIT_HL1_LOST and never look at the parent, so the parent-death STOP_REQ of section 7.3 was unreachable in the ordinary case.
        plc, parent, proc, sock = self.armed_sidecar()
        self.assertEqual(plc.stop_req_count, 0)
        parent.kill()
        parent.wait()                         # reaped: the pid is gone
        sock.close()
        proc.stdin.close()
        self.assertEqual(self.wait_exit(proc, 8.0), hl.EXIT_PARENT_GONE)
        self.assertTrue(wait_until(lambda: plc.stop_req_count == 1, 2.0), "STOP_REQ count %r" % (plc.stop_req_count,))
        time.sleep(0.2)
        self.assertEqual(plc.stop_req_count, 1, "exactly one STOP_REQ")
        self.assertIn("parent gone (pending decision 16): STOP_REQ written", self.log_text())

    def test_the_socket_closing_first_with_a_dead_parent_is_still_the_parent_gone_exit(self):
        plc, parent, proc, sock = self.armed_sidecar()
        sock.close()                           # the socket goes first, the parent is found gone inside the grace
        time.sleep(0.1)
        parent.kill()
        parent.wait()
        self.assertEqual(self.wait_exit(proc, 8.0), hl.EXIT_PARENT_GONE)
        self.assertTrue(wait_until(lambda: plc.stop_req_count == 1, 2.0))

    def test_a_closed_connection_with_a_live_parent_is_a_plain_hl1_loss_and_writes_no_stop_req(self):
        # Decision 16 is not widened: the STOP_REQ is for a gone parent only. A live parent whose socket closed is exit 17, as before.
        plc, parent, proc, sock = self.armed_sidecar()
        sock.close()
        self.assertEqual(self.wait_exit(proc, 8.0), hl.EXIT_HL1_LOST)
        time.sleep(0.2)
        self.assertEqual(plc.stop_req_count, 0)
        self.assertIn("exit 17:", self.log_text())

    def test_a_parent_gone_while_not_armed_writes_nothing(self):
        plc, plc_port = self.mock_plc()
        parent = self.stand_in_parent()
        proc = self.start(parent_pid=parent.pid, port=plc_port)
        port, _ = self.ready(proc)
        sock = self.hello(port, parent.pid)
        self.read_until(sock, lambda x: x.startswith("ST "))
        parent.kill()
        parent.wait()
        sock.close()
        proc.stdin.close()
        self.assertEqual(self.wait_exit(proc, 8.0), hl.EXIT_PARENT_GONE)
        self.assertEqual(plc.stop_req_count, 0)
        self.assertIn("not armed: nothing written", self.log_text())


class ParentGoneSoonTests(unittest.TestCase):
    def sidecar(self, pid):
        return hl.Sidecar("plc-sim", pid, clock=time.monotonic)

    def test_a_gone_pid_is_found_at_once(self):
        sc = self.sidecar(T.dead_pid())
        began = time.monotonic()
        self.assertTrue(hl._parent_gone_soon(sc, threading.Event(), grace=2.0))
        self.assertLess(time.monotonic() - began, 0.5)
        self.assertTrue(sc.parent_dead)

    def test_stdin_end_of_file_inside_the_grace_counts(self):
        sc = self.sidecar(os.getpid())
        eof = threading.Event()
        threading.Timer(0.1, eof.set).start()
        self.assertTrue(hl._parent_gone_soon(sc, eof, grace=2.0))

    def test_a_live_parent_is_a_plain_loss_after_the_grace(self):
        sc = self.sidecar(os.getpid())
        began = time.monotonic()
        self.assertFalse(hl._parent_gone_soon(sc, threading.Event(), grace=0.15))
        elapsed = time.monotonic() - began
        self.assertGreaterEqual(elapsed, 0.14)
        self.assertLess(elapsed, 1.0)
        self.assertFalse(sc.parent_dead)


# ---------------------------------------------------------------------------------------------------------------------
# Item 13: LINK, RESTART and UNRESOLVED written before the server connected
# ---------------------------------------------------------------------------------------------------------------------
class KeptLinesTests(unittest.TestCase):
    def sidecar(self):
        sc = hl.Sidecar("plc-sim", os.getpid(), clock=time.monotonic)
        self.assertTrue(sc.set_token(T.TOKEN))
        return sc

    def test_the_three_state_lines_are_kept_with_no_client_and_replayed_in_order_at_attach(self):
        sc = self.sidecar()
        self.assertIsNone(sc.outbox)
        self.assertFalse(sc.emit_ordered("UNRESOLVED seq=1 op=MOVE_REL id=none"))
        self.assertFalse(sc.emit_ordered("RESTART boot=3 lost=1 lost_outcome=written_not_consumed"))
        self.assertFalse(sc.emit_ordered("LINK st=up"))
        self.assertFalse(sc.emit_ordered("RES id=5 st=DONE"))            # a reply to a request that was never made: dropped
        box = hl.Outbox()
        self.assertEqual(sc.attach_outbox(box), 3)
        self.assertEqual(T.drain(box), ["UNRESOLVED seq=1 op=MOVE_REL id=none",
                                        "RESTART boot=3 lost=1 lost_outcome=written_not_consumed", "LINK st=up"])
        self.assertTrue(sc.emit_ordered("RES id=6 st=DONE"))
        self.assertEqual(T.drain(box), ["RES id=6 st=DONE"])
        self.assertEqual(sc.attach_outbox(hl.Outbox()), 0, "nothing is replayed twice")

    def test_the_newest_link_and_unresolved_replace_older_ones_and_restarts_are_all_kept(self):
        sc = self.sidecar()
        for line in ("LINK st=down", "UNRESOLVED seq=2 op=ARM id=none", "RESTART boot=1 lost=2 lost_outcome=consumed ack=NONE",
                     "LINK st=up", "UNRESOLVED seq=none", "RESTART boot=2"):
            sc.emit_ordered(line)
        box = hl.Outbox()
        sc.attach_outbox(box)
        self.assertEqual(T.drain(box), ["RESTART boot=1 lost=2 lost_outcome=consumed ack=NONE", "LINK st=up",
                                        "UNRESOLVED seq=none", "RESTART boot=2"])

    def test_kept_restart_events_are_bounded(self):
        sc = self.sidecar()
        for i in range(hl.KEPT_RESTART_MAX + 5):
            sc.emit_ordered("RESTART boot=%d" % i)
        box = hl.Outbox()
        self.assertEqual(sc.attach_outbox(box), hl.KEPT_RESTART_MAX)
        self.assertEqual(T.drain(box)[0], "RESTART boot=5", "the oldest are dropped")

    def test_a_closed_outbox_keeps_the_lines_too(self):
        sc = self.sidecar()
        box = hl.Outbox()
        sc.outbox = box
        box.close()
        sc.emit_ordered("LINK st=up")
        fresh = hl.Outbox()
        self.assertEqual(sc.attach_outbox(fresh), 1)


class FirstLinkBeforeTheServerTests(ProcessCase):
    """The link worker starts at READY, before the server connects, and the first link-up writes its one-shot lines. The server connects
    some tens of milliseconds later and must still be told (the lines were written to nobody and the dedup state had moved on)."""

    def seeded_plc(self, seed, frozen):
        M = importlib.import_module("mock_plc")
        plc = M.MockPlc(clock=M.RealClock(), scan_ms=2)
        self.addCleanup(plc.close)
        plc.fire(plc._next_end_us)
        seed(plc)
        if frozen:
            plc.freeze()
        return plc, plc.serve()

    def connect_late(self, plc_port, delay):
        proc = self.start(port=plc_port)
        port, _ = self.ready(proc)
        time.sleep(delay)                     # the link comes up in a few milliseconds; the server is later
        sock = self.connect(port)
        sock.sendall(("HELLO token=%s pid=%d main_tid=7\n" % (T.TOKEN, os.getpid())).encode("ascii"))
        lines = []
        deadline = time.monotonic() + 8.0
        while time.monotonic() < deadline and not any(x.startswith("ST ") for x in lines):
            lines += self.read_lines(sock, 1)
        return proc, sock, lines

    def test_a_consumed_restart_and_link_up_reach_a_server_that_connects_late(self):
        for delay in (0.1, 0.4):
            plc, plc_port = self.seeded_plc(lambda p: p.force_ack_seq(7), frozen=False)     # a fresh PLC: the last sidecar's BYE moved ACK_SEQ
            proc, sock, lines = self.connect_late(plc_port, delay)
            heads = [x for x in lines if not x.startswith("ST ")]
            self.assertTrue(any(re.match(r"^RESTART boot=[0-9]+ lost=7 lost_outcome=consumed ack=NONE$", x) for x in heads), (delay, lines))
            self.assertIn("LINK st=up", heads, (delay, lines))
            sock.sendall(b"BYE\n")
            self.assertEqual(self.wait_exit(proc, 8.0), hl.EXIT_BYE)
            sock.close()

    def test_an_unresolved_seq_and_its_restart_reach_a_server_that_connects_late(self):
        def seed(plc):
            plc.put(plc.C.A.MB_OPCODE, plc.C.OP["MOVE_REL"])
            plc.put(plc.C.A.MB_SEQ, 1)
        plc, plc_port = self.seeded_plc(seed, frozen=True)
        proc, sock, lines = self.connect_late(plc_port, 0.3)
        self.assertIn("UNRESOLVED seq=1 op=MOVE_REL id=none", lines)
        self.assertTrue(any(re.match(r"^RESTART boot=[0-9]+ lost=1 lost_outcome=written_not_consumed$", x) for x in lines), lines)
        self.assertIn("LINK st=up", lines)
        self.assertLess(lines.index("UNRESOLVED seq=1 op=MOVE_REL id=none"), lines.index("LINK st=up"))
        sock.sendall(b"BYE\n")
        self.assertEqual(self.wait_exit(proc, 8.0), hl.EXIT_BYE)
        sock.close()

    def test_a_connection_with_a_bad_hello_is_sent_nothing(self):
        plc, plc_port = self.seeded_plc(lambda p: p.force_ack_seq(7), frozen=False)
        proc = self.start(port=plc_port)
        port, _ = self.ready(proc)
        time.sleep(0.3)
        bad = self.connect(port)
        bad.sendall(("HELLO token=%s pid=%d main_tid=7\n" % (T.OTHER_TOKEN, os.getpid())).encode("ascii"))
        self.assertEqual(bad.recv(256), b"", "a wrong HELLO is closed and is sent nothing, kept lines included")
        bad.close()
        good = self.connect(port)
        good.sendall(("HELLO token=%s pid=%d main_tid=7\n" % (T.TOKEN, os.getpid())).encode("ascii"))
        lines = []
        deadline = time.monotonic() + 8.0
        while time.monotonic() < deadline and "LINK st=up" not in lines:
            lines += self.read_lines(good, 1)
        self.assertIn("LINK st=up", lines, "the lines were kept for the connection that has a valid HELLO")
        good.sendall(b"BYE\n")
        self.assertEqual(self.wait_exit(proc, 8.0), hl.EXIT_BYE)


class FirstLinkInProcessTests(T.HeadLinkCase):
    def test_the_first_link_up_with_no_client_is_replayed_when_one_attaches(self):
        self.sc.outbox = None                                    # no server yet
        self.serve_plc()
        link = self.link()
        self.assertEqual(link.link_step(), "up")
        box = hl.Outbox()
        self.sc.attach_outbox(box)
        lines = T.drain(box)
        self.assertRegex(lines[0], r"^RESTART boot=[0-9]+ lost=0 lost_outcome=consumed ack=NONE$")
        self.assertEqual(lines[1:], ["LINK st=up"])


# ---------------------------------------------------------------------------------------------------------------------
# Item 6: RES st=WRITING from the real sidecar (docs/HEAD-BACKEND.md section 2.4)
# ---------------------------------------------------------------------------------------------------------------------
class WritingTests(T.ReqCase):
    MOVE = "REQ id=%d op=MOVE_REL ax=2 tgt=50 spd=1000 acc=20000 want=Z"

    def ready_link(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        return link

    def test_a_request_goes_submitted_queued_writing_acked(self):
        link = self.ready_link()
        lines = self.req(link, self.MOVE % 9)
        self.assertEqual(lines[:3], ["SUBMITTED id=9", "RES id=9 st=QUEUED", "RES id=9 st=WRITING"])
        self.assertRegex(lines[3], r"^RES id=9 st=ACKED seq=[0-9]+$")
        self.assertEqual(len(lines), 4, lines)

    def test_writing_comes_before_the_first_byte_of_the_mailbox(self):
        link = self.ready_link()
        A = self.plc.C.A
        seen = {}
        real = self.sc.emit_ordered

        def spy(line):
            if line.endswith("st=WRITING"):
                seen["seq_at_writing"] = self.plc.d[A.MB_SEQ]
            return real(line)

        self.sc.emit_ordered = spy
        before = self.plc.d[A.MB_SEQ]
        self.req(link, self.MOVE % 9)
        self.assertEqual(seen["seq_at_writing"], before, "the line is written before the SEQ word is")
        self.assertNotEqual(self.plc.d[A.MB_SEQ], before, "and the command was written after it")

    def test_a_valve_request_gets_writing_too(self):
        link = self.ready_link()
        lines = self.req(link, "REQ id=23 op=VALVE_SET mask=2 value=0")
        self.assertEqual(lines[:3], ["SUBMITTED id=23", "RES id=23 st=QUEUED", "RES id=23 st=WRITING"])

    def test_a_request_refused_before_the_write_gets_no_writing(self):
        link = self.ready_link()
        self.sc.arbiter.lease_at = None                           # a stale lease: refused by the sidecar, nothing written
        self.sc.lease_at = None
        lines = self.req(link, "REQ id=21 op=MOVE_REL ax=8 tgt=10 spd=1000 acc=20000")
        self.assertEqual(lines[-1], "RES id=21 st=REFUSED why=lease")
        self.assertFalse(any("WRITING" in x for x in lines), lines)

    def test_writing_is_written_once_when_the_command_is_resent_and_ends_lost(self):
        link = self.ready_link()
        self.plc.freeze()                       # the PLC never consumes the SEQ: plc_link resends and then gives up
        lines = self.req(link, self.MOVE % 9)
        self.assertEqual(lines.count("RES id=9 st=WRITING"), 1, lines)
        self.assertEqual(lines[:3], ["SUBMITTED id=9", "RES id=9 st=QUEUED", "RES id=9 st=WRITING"])
        self.assertEqual(lines[-1], "RES id=9 st=LOST why=unconfirmed outcome=unknown", lines)

    def test_the_bye_disarm_is_not_a_request_and_gets_no_writing(self):
        link = self.ready_link()
        link.queue.start()
        self.addCleanup(link.queue.stop)
        self.assertIn("DISARM", link.bye_disarm())
        self.assertFalse(any("WRITING" in x for x in drain(self.sc.outbox)))

    def test_the_redrive_of_an_earlier_unresolved_command_gets_no_writing(self):
        link = self.ready_link()
        link._writing.ident = 77
        link._unresolved = types.SimpleNamespace(seq=5, name="MOVE_ABS")
        link._announce_writing()
        self.assertEqual(drain(self.sc.outbox), [])
        self.assertEqual(link._writing.ident, 77, "the marker stays for the write the REQ itself makes")
        link._unresolved = None
        link._announce_writing()
        self.assertEqual(drain(self.sc.outbox), ["RES id=77 st=WRITING"])
        link._announce_writing()
        self.assertEqual(drain(self.sc.outbox), [], "once")


# ---------------------------------------------------------------------------------------------------------------------
# Item 9: queued REQs do not survive _go_down
# ---------------------------------------------------------------------------------------------------------------------
class LinkDownWithQueuedRequestsTests(T.ReqCase):
    def test_a_queued_request_is_refused_link_down_and_nothing_is_written(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        A = self.plc.C.A
        seq_before = self.plc.d[A.MB_SEQ]
        self.assertEqual(self.sc.handle_line("REQ id=40 op=MOVE_REL ax=8 tgt=50 spd=1000 acc=20000"), ("ok", []))
        link._go_down(time.monotonic(), "down", "test: three polls failed")
        self.assertEqual(link.queue.pump(), 0, "nothing is left for the writer to take")
        lines = drain(self.sc.outbox)
        self.assertEqual(lines[:2], ["SUBMITTED id=40", "RES id=40 st=QUEUED"])
        self.assertIn("RES id=40 st=REFUSED why=link_down", lines)
        self.assertIn("LINK st=down", lines)
        self.assertFalse(any("WRITING" in x or "ACKED" in x for x in lines), lines)
        self.assertEqual(self.plc.d[A.MB_SEQ], seq_before, "no mailbox write")

    def test_a_z_request_queued_at_link_down_leaves_the_ledger(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        self.sc.handle_line("REQ id=41 op=MOVE_REL ax=2 tgt=-50 spd=1000 acc=20000 want=Z")
        self.assertIn(41, self.sc.arbiter.items)
        link._go_down(time.monotonic(), "down", "test")
        self.assertNotIn(41, self.sc.arbiter.items, "a refused Z request is not in flight")

    def test_a_request_the_writer_already_holds_is_refused_by_the_link_state_before_its_first_byte(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        A = self.plc.C.A
        seq_before = self.plc.d[A.MB_SEQ]
        link.hl_state = "down"                    # the worker took the job just as the link went down
        res = link.send_command("MOVE_REL", {8: self.plc_mod.AxisParams(50, 1000, 20000)})
        self.assertEqual(res.outcome, "REFUSED")
        self.assertIn("link_down", res.reason)
        self.assertEqual(self.plc.d[A.MB_SEQ], seq_before)

    def test_disarm_nop_and_stop_all_are_not_refused_by_the_link_state(self):
        self.armed_plc()
        link = self.up_link()
        C = self.plc.C
        link.hl_state = "down"
        for name in ("DISARM", "NOP", "STOP_ALL"):
            self.assertEqual(link._down_refusal(C.OP[name]), "", name)
        for name in ("MOVE_ABS", "MOVE_REL", "VALVE_SET", "SET_COUNT", "ARM"):
            self.assertIn("link_down", link._down_refusal(C.OP[name]), name)
        link.hl_state = "up"
        self.assertEqual(link._down_refusal(C.OP["MOVE_REL"]), "")


# ---------------------------------------------------------------------------------------------------------------------
# Item 11: ST carries the real age of its STATUS and withholds an axis block it did not just read
# ---------------------------------------------------------------------------------------------------------------------
class StAgeTests(T.HeadLinkCase):
    AXIS_KEYS = ("done", "aborted", "cv", "z", "r")

    def one_st(self, link):
        drain(self.sc.outbox)
        self.assertEqual(link.link_step(), "up")
        lines = [x for x in drain(self.sc.outbox) if x.startswith("ST ")]
        self.assertEqual(len(lines), 1, lines)
        return parse(lines[0])[1]

    def test_age_ms_is_the_age_of_the_status_that_the_line_describes(self):
        self.serve_plc()
        link = self.link()
        link.link_step()
        status = link._last
        old = dataclasses.replace(status, t=link.clock.monotonic() - 1.5)
        age = int(parse(link._st_line(old, None))[1]["age_ms"])
        self.assertGreaterEqual(age, 1500)
        self.assertLess(age, 1700)
        fresh = int(parse(link._st_line(dataclasses.replace(status, t=link.clock.monotonic()), None))[1]["age_ms"])
        self.assertLess(fresh, 50)

    def test_a_pass_with_both_reads_carries_the_axis_block_and_a_small_age(self):
        self.serve_plc()
        link = self.link()
        link.link_step()
        fields = self.one_st(link)
        for key in self.AXIS_KEYS:
            self.assertIn(key, fields)
        self.assertLess(int(fields["age_ms"]), 300)

    def test_a_failed_axis_read_withholds_the_axis_block_and_the_age_stays_honest(self):
        self.serve_plc()
        link = self.link()
        link.link_step()
        good_cache = dict(link._axis_cache)

        def failing(*a, **k):
            raise self.plc_mod.TransportError("test: the axis read timed out")

        link.read_axis_status = failing
        fields = self.one_st(link)
        for key in self.AXIS_KEYS:
            self.assertNotIn(key, fields, key)
        self.assertRegex(fields["age_ms"], r"^[0-9]+$")
        self.assertEqual(fields["state"], "STOP_LATCHED")
        self.assertEqual(link._axis_cache, good_cache, "the last good cache is kept for the dispatch checks")

    def test_a_failed_axis_read_gives_the_arbiter_no_new_snapshot(self):
        self.serve_plc()
        link = self.link()
        link.link_step()
        snap_at = self.sc.arbiter.snap_at
        time.sleep(0.02)

        def failing(*a, **k):
            raise self.plc_mod.TransportError("test")

        link.read_axis_status = failing
        link.link_step()
        self.assertEqual(self.sc.arbiter.snap_at, snap_at, "no grant is judged on a stale axis block")


# ---------------------------------------------------------------------------------------------------------------------
# Item 12: liveness does not wait for the command's lock
# ---------------------------------------------------------------------------------------------------------------------
def hold_link_lock(case, link, seconds, refresh=False):
    """A thread that holds the link lock for `seconds`, as send_command does through its writes and acknowledgement waits. With refresh it
    reads STATUS every 20 ms while it holds the lock, as _wait_ack does. Returns the Event that lets go of the lock early; the test case
    lets go and joins the thread at its cleanup."""
    started, release = threading.Event(), threading.Event()

    def work():
        with link._lock:
            started.set()
            end = time.monotonic() + seconds
            while time.monotonic() < end and not release.is_set():
                if refresh:
                    link._read_status_locked()
                time.sleep(0.02)

    thread = threading.Thread(target=work, daemon=True)
    thread.start()
    case.assertTrue(started.wait(2.0))
    case.addCleanup(lambda: (release.set(), thread.join(3.0)))
    return release


class CommandLockTests(T.HeadLinkCase):
    def holder(self, link, seconds, refresh=False):
        return hold_link_lock(self, link, seconds, refresh)

    def spy_st(self):
        seen = []
        real = self.sc.emit_st

        def spy(line):
            seen.append(line)
            return real(line)

        self.sc.emit_st = spy
        return seen

    def test_a_pass_while_a_command_holds_the_lock_returns_at_once_with_an_st_of_its_real_age(self):
        self.serve_plc()
        link = self.link()
        self.assertEqual(link.link_step(), "up")
        drain(self.sc.outbox)
        seen = self.spy_st()
        self.holder(link, 1.2)
        time.sleep(0.12)                                  # the STATUS the worker last read is now about 0.12 s old
        began = time.monotonic()
        self.assertEqual(link.link_step(), "up")
        self.assertLess(time.monotonic() - began, 0.4, "the pass did not wait for the command")
        self.assertEqual(len(seen), 1)
        fields = parse(seen[0])[1]
        self.assertGreaterEqual(int(fields["age_ms"]), 100)
        self.assertLess(int(fields["age_ms"]), 400)
        for key in StAgeTests.AXIS_KEYS:
            self.assertNotIn(key, fields)
        self.assertEqual(self.sc.counts["poll_busy"], 1)

    def test_a_command_that_keeps_reading_status_keeps_the_stream_and_the_loop_alive(self):
        self.serve_plc()
        link = self.link()
        self.assertEqual(link.link_step(), "up")
        self.sc.note_loop(time.monotonic())
        seen = self.spy_st()
        self.holder(link, 1.0, refresh=True)
        worker = threading.Thread(target=link._run_link, daemon=True)
        worker.start()
        self.addCleanup(lambda: (link._halt.set(), worker.join(3.0)))
        time.sleep(0.9)
        self.assertGreaterEqual(len(seen), 4, "an ST every pass, as with no command in flight: %d" % len(seen))
        ages = [int(parse(x)[1]["age_ms"]) for x in seen]
        self.assertLess(max(ages), 250, ages)
        self.assertNotIn("loop_stale", self.sc.beat_conditions())

    def test_a_command_that_never_lets_go_still_makes_the_loop_stale(self):
        self.serve_plc()
        link = self.link()
        self.assertEqual(link.link_step(), "up")
        self.sc.note_loop(time.monotonic())
        seen = self.spy_st()
        self.holder(link, 3.0)                            # holds the lock and reads nothing: a wedged request
        worker = threading.Thread(target=link._run_link, daemon=True)
        worker.start()
        self.addCleanup(lambda: (link._halt.set(), worker.join(5.0)))
        time.sleep(0.25)
        self.assertNotIn("loop_stale", self.sc.beat_conditions(), "an STATUS under 0.5 s old still counts")
        self.assertTrue(wait_until(lambda: "loop_stale" in self.sc.beat_conditions(), 2.5),
                        "the beat must stop once no STATUS younger than LOOP_STALE_S exists")
        ages = [int(parse(x)[1]["age_ms"]) for x in seen]
        self.assertEqual(ages, sorted(ages), "the age grows while nothing refreshes it")
        self.assertGreater(ages[-1], 400)

    def test_the_busy_path_moves_the_generation_on_a_stop_epoch_it_sees(self):
        self.serve_plc()
        link = self.link()
        self.assertEqual(link.link_step(), "up")          # the connection pass
        self.assertEqual(link.link_step(), "up")          # the first STATUS pass sets the epoch baseline
        before = self.sc.generation.value
        status = link._status_pub
        link._status_pub = dataclasses.replace(status, stop_epoch=status.stop_epoch + 1, t=link.clock.monotonic())
        self.holder(link, 1.0)
        self.assertEqual(link.link_step(), "up")
        self.assertEqual(self.sc.generation.value, before + 1)

    # Regression review rank 38 (sidecar-03): the STATUS_FRESH_S gate of the busy pass. A STATUS read by the command thread that is older
    # than 0.3 s is still written as an ST, with its real age, because the 0.5 s loop bound lets the loop count; but it must not set the
    # sidecar's armed flag or the time of last_status, which send_stop() and the arbiter read as "fresh". `if True` in place of the gate
    # survived every test before these two.
    def busy_pass_with_a_status_of_age(self, age, armed, stop_latched):
        """The link up, a busy pass over a newest STATUS that is `age` seconds old and differs from the sidecar's own view in `armed` and
        `stop_latched`. Returns (armed before, last_status before, the ST fields the pass wrote)."""
        self.serve_plc()
        link = self.link()
        self.assertEqual(link.link_step(), "up")          # the connection pass
        self.assertEqual(link.link_step(), "up")          # the first STATUS pass sets the baseline
        self.assertFalse(self.sc.armed, "the mock boots disarmed, so armed=True below is a difference")
        armed_before, last_before = self.sc.armed, dict(self.sc.last_status)
        status = link._status_pub
        link._status_pub = dataclasses.replace(status, armed=armed, stop_latched=stop_latched, t=link.clock.monotonic() - age)
        drain(self.sc.outbox)
        seen = self.spy_st()
        self.holder(link, 1.0)
        self.assertEqual(link.link_step(), "up")
        self.assertEqual(self.sc.counts["poll_busy"], 1)
        self.assertEqual(len(seen), 1, seen)
        return armed_before, last_before, parse(seen[0])[1]

    def test_a_busy_status_between_the_fresh_bound_and_the_loop_bound_is_shown_with_its_age_and_not_taken_as_fresh(self):
        armed_before, last_before, fields = self.busy_pass_with_a_status_of_age(0.35, armed=True, stop_latched=True)
        self.assertGreaterEqual(int(fields["age_ms"]), 340)
        self.assertLess(int(fields["age_ms"]), 480)
        self.assertEqual(self.sc.armed, armed_before, "a 0.35 s old STATUS does not set the armed flag")
        self.assertEqual(self.sc.last_status, last_before, "and does not stamp last_status, so send_stop() cannot read it as fresh")

    def test_a_busy_status_inside_the_fresh_bound_is_taken_with_its_own_time(self):
        armed_before, last_before, fields = self.busy_pass_with_a_status_of_age(0.15, armed=True, stop_latched=True)
        self.assertLess(int(fields["age_ms"]), 280)
        self.assertTrue(self.sc.armed, "a 0.15 s old STATUS sets the armed flag")
        self.assertTrue(self.sc.last_status["stop_latched"])
        stamped = self.sc.last_status["at"]
        self.assertNotEqual(stamped, last_before["at"])
        self.assertLess(abs(stamped - (time.monotonic() - 0.15)), 0.1, "stamped with the STATUS's own time, not the time of the pass")


# ---------------------------------------------------------------------------------------------------------------------
# Item 5: a TOK while G is held (investigate; the recommended, conservative change is implemented)
# ---------------------------------------------------------------------------------------------------------------------
class HeldTokenTests(unittest.TestCase):
    """The homed-sidecar builder and the TOK helper of the grant tests are borrowed as functions, so that this class holds only its own tests."""
    ALL_HOMED = T.GantryTokenWireTests.ALL_HOMED
    homed = T.GantryTokenWireTests.homed
    tok = T.GantryTokenWireTests.tok

    def held_sidecar(self):
        sc, clock = self.homed()
        self.assertEqual(self.tok(sc, 7), ("ok", ["GRANT id=7 tok=G gepoch=1"]))
        return sc, clock

    def test_a_tok_while_held_is_denied_when_the_link_is_down_and_g_stays_held(self):
        sc, _ = self.held_sidecar()
        sc.set_link(False)
        self.assertEqual(self.tok(sc, 8), ("ok", ["DENY id=8 why=no_link"]))
        self.assertTrue(sc.arbiter.held)
        self.assertEqual(sc.arbiter.gepoch, 1)
        self.assertEqual(sc.arbiter.counts["tok_held_denied"], 1)

    def test_a_tok_while_held_is_denied_after_a_power_cycle_cleared_the_counts(self):
        # The path of the report: G granted, the link drops while disarmed, the PLC loses power (every COUNT_VALID clear, fault set, no stop),
        # the operator arms again, and the server asks for G again after its own reset.
        sc, clock = self.held_sidecar()
        sc.set_link(False)
        sc.set_link(True, armed=True)
        cleared = {a: types.SimpleNamespace(count_valid=False, count=0, busy=False, aborted=False, done=False) for a in self.ALL_HOMED}
        sc.note_axes(clock.now, cleared, True, 0)
        sc.handle_line(T.lease(n=2))
        answer = self.tok(sc, 9)[1][0]
        self.assertTrue(answer.startswith("DENY id=9 why=fault"), answer)
        sc.note_axes(clock.now, cleared, False, 0)
        answer = self.tok(sc, 10)[1][0]
        self.assertRegex(answer, r"^DENY id=10 why=z_not_up ax=[0-9]$")
        self.assertTrue(sc.arbiter.held, "nothing is revoked here: no Z move is admitted that was refused before")

    def test_a_tok_while_held_with_every_condition_met_is_still_granted_the_same_gepoch(self):
        sc, _ = self.held_sidecar()
        self.assertEqual(self.tok(sc, 8), ("ok", ["GRANT id=8 tok=G gepoch=1"]))
        self.assertEqual(sc.arbiter.counts["tok_held"], 1)

    def test_a_tok_while_held_is_denied_on_a_stale_snapshot_a_lease_gone_stale_and_a_queued_z(self):
        sc, clock = self.held_sidecar()
        clock.now += hl.LEASE_TIMEOUT_S + 0.01
        self.assertEqual(self.tok(sc, 8)[1][0], "DENY id=8 why=stale_st")
        sc.note_axes(clock.now, _AXES(), False, 0)
        self.assertEqual(self.tok(sc, 9)[1][0], "DENY id=9 why=lease")


def _AXES():
    return T._axis_cache(T.GantryTokenWireTests.ALL_HOMED)


# ---------------------------------------------------------------------------------------------------------------------
# Completion-pass item 22: the BYE exit fits the server's 1000 ms kill bound (headplc.ps1 HeadLinkByeMs, section 7.3)
# ---------------------------------------------------------------------------------------------------------------------
class ByeBudgetTests(ProcessCase):
    SERVER_KILL_S = 1.0

    def bye_with(self, stall):
        plc, plc_port = self.mock_plc()
        proc = self.start(port=plc_port)
        port, _ = self.ready(proc)
        sock = self.hello(port, os.getpid())
        self.read_until(sock, lambda x: x.startswith("ST "))
        self.arm(plc)
        self.read_until(sock, lambda x: x.startswith("ST ") and "state=ARMED" in x)
        stall(plc)
        began = time.monotonic()
        sock.sendall(b"BYE\n")
        code = self.wait_exit(proc, 5.0)
        elapsed = time.monotonic() - began
        sock.close()
        return code, elapsed

    def test_a_plc_that_stopped_answering_does_not_hold_the_exit_past_the_servers_kill(self):
        code, elapsed = self.bye_with(lambda plc: plc.set_answering(False))
        self.assertEqual(code, hl.EXIT_BYE)
        self.assertLess(elapsed, self.SERVER_KILL_S - 0.05, "BYE to exit took %.3f s" % elapsed)
        self.assertIn("BYE: DISARM", self.log_text())

    def test_a_plc_that_answers_but_never_consumes_does_not_hold_the_exit_past_the_servers_kill(self):
        code, elapsed = self.bye_with(lambda plc: plc.freeze())
        self.assertEqual(code, hl.EXIT_BYE)
        self.assertLess(elapsed, self.SERVER_KILL_S - 0.05, "BYE to exit took %.3f s" % elapsed)

    def test_a_healthy_plc_still_gets_its_disarm_and_exits_at_once(self):
        code, elapsed = self.bye_with(lambda plc: None)
        self.assertEqual(code, hl.EXIT_BYE)
        self.assertLess(elapsed, 0.6)
        self.assertIn("BYE: DISARM ACCEPTED", self.log_text())

    def test_the_budget_is_below_the_servers_bound_with_room_for_the_interpreter_exit(self):
        self.assertLessEqual(hl.BYE_BUDGET_S, 0.8)
        self.assertLess(hl.BYE_BUDGET_S, self.SERVER_KILL_S)

    def test_every_step_takes_what_is_left_of_the_one_deadline(self):
        self.assertEqual(hl._left(None, 0.5), 0.5)
        self.assertEqual(hl._left(time.monotonic() - 1.0, 0.5), 0.0)
        self.assertLessEqual(hl._left(time.monotonic() + 0.1, 0.5), 0.1)
        self.assertLessEqual(hl._left(time.monotonic() + 9.0, 0.5), 0.5)


# ---------------------------------------------------------------------------------------------------------------------
# Item 25: a failed log rotation (Windows: another process holds the log without FILE_SHARE_DELETE)
# ---------------------------------------------------------------------------------------------------------------------
class LogRotationTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.log = hl.log
        self.saved = (list(self.log.handlers), self.log.level, self.log.propagate, logging.raiseExceptions, sys.stderr, sys.stdout)
        self.addCleanup(self.restore)

    def restore(self):
        sys.stderr, sys.stdout = self.saved[4], self.saved[5]
        for handler in list(self.log.handlers):
            if handler not in self.saved[0]:
                self.log.removeHandler(handler)
                handler.close()
        self.log.setLevel(self.saved[1])
        self.log.propagate = self.saved[2]
        logging.raiseExceptions = self.saved[3]

    def handler(self):
        return [h for h in self.log.handlers if h not in self.saved[0]][0]

    def test_a_rotation_that_fails_does_not_raise_or_recurse_and_logging_goes_on(self):
        path = hl.setup_log(self._tmp.name)
        sys.stderr = hl._LogStream()            # after READY, stderr is the log
        sys.stdout = hl._LogStream()
        line = "x" * 100
        with mock.patch.object(os, "rename", side_effect=PermissionError(32, "The process cannot access the file")):
            for i in range(3200):               # more than the 256 KiB cap, so a rotation is due
                self.log.info("line %d %s", i, line)
            self.log.info("after the failed rotation")
        self.assertGreaterEqual(self.handler().rollover_failures, 1)
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
        self.assertIn("after the failed rotation", text, "appending continued after the failure")
        self.assertIn("line 3199", text)

    def test_a_failed_rotation_is_not_retried_on_every_record(self):
        hl.setup_log(self._tmp.name)
        calls = []

        def refuse(src, dst):
            calls.append(src)
            raise PermissionError(32, "in use")

        with mock.patch.object(os, "rename", side_effect=refuse):
            for i in range(3500):
                self.log.info("line %d %s", i, "y" * 100)
        self.assertLessEqual(len(calls), 2, "one try per LOG_ROLLOVER_RETRY_S, not one per record: %d" % len(calls))

    def test_a_rotation_that_works_still_rotates(self):
        hl.setup_log(self._tmp.name)
        for i in range(3500):
            self.log.info("line %d %s", i, "z" * 100)
        self.assertTrue(os.path.exists(os.path.join(self._tmp.name, hl.LOG_NAME + ".1")))
        self.assertEqual(self.handler().rollover_failures, 0)

    def test_the_log_stream_does_not_re_enter_itself(self):
        hl.setup_log(self._tmp.name)
        stream = hl._LogStream()
        seen = []
        real = self.log.info

        def nested(msg, *args):
            seen.append(msg % args)
            stream.write("inner write while this thread is inside a write")     # logging's own error report goes to stderr
            return real(msg, *args)

        with mock.patch.object(self.log, "info", nested):
            self.assertEqual(stream.write("outer\n"), 6)
        self.assertEqual(len(seen), 1, "the inner write was dropped, not logged again")

    def test_logging_raise_exceptions_is_off_after_setup(self):
        logging.raiseExceptions = True
        hl.setup_log(self._tmp.name)
        self.assertFalse(logging.raiseExceptions)


# ---------------------------------------------------------------------------------------------------------------------
# Item 43: accept() on the listening socket
# ---------------------------------------------------------------------------------------------------------------------
class AcceptGuardTests(unittest.TestCase):
    class FlakyListener:
        """The listening socket, whose accept() raises the way Winsock does for a connection that was reset before accept."""
        def __init__(self, real, failures):
            self.real, self.failures = real, failures

        def fileno(self):
            return self.real.fileno()

        def accept(self):
            if self.failures:
                self.failures -= 1
                raise ConnectionResetError(10054, "An existing connection was forcibly closed by the remote host")
            return self.real.accept()

    def test_a_reset_before_accept_is_counted_and_the_sidecar_goes_on_serving(self):
        real = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        real.bind(("127.0.0.1", 0))
        real.listen(1)
        udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        udp.bind(("127.0.0.1", 0))
        self.addCleanup(real.close)
        self.addCleanup(udp.close)
        flaky = self.FlakyListener(real, 2)
        sc = hl.Sidecar("plc-sim", os.getpid(), clock=time.monotonic)
        self.assertTrue(sc.set_token(T.TOKEN))
        box = {}

        def run():
            try:
                box["code"] = hl.serve(sc, flaky, udp, threading.Event())
            except BaseException as exc:                      # the old code lets the OSError out of serve()
                box["raised"] = exc

        thread = threading.Thread(target=run, daemon=True)
        thread.start()
        client = socket.create_connection(("127.0.0.1", real.getsockname()[1]), timeout=5.0)
        self.addCleanup(client.close)
        client.sendall(("HELLO token=%s pid=%d main_tid=7\n" % (T.TOKEN, os.getpid())).encode("ascii"))
        client.sendall(b"BYE\n")
        thread.join(8.0)
        self.assertFalse(thread.is_alive())
        self.assertNotIn("raised", box, box.get("raised"))
        self.assertEqual(box["code"], hl.EXIT_BYE)
        self.assertEqual(sc.counts["accept_error"], 2)


# ---------------------------------------------------------------------------------------------------------------------
# Item 44: the SIO_UDP_CONNRESET branch is gone; the nudge socket never sends
# ---------------------------------------------------------------------------------------------------------------------
class NudgeSocketTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with open(hl.__file__, encoding="utf-8") as handle:
            cls.tree = ast.parse(handle.read())

    def test_no_code_issues_an_ioctl_or_names_sio_udp_connreset(self):
        names = set()
        for node in ast.walk(self.tree):
            if isinstance(node, ast.Attribute):
                names.add(node.attr)
            elif isinstance(node, ast.Name):
                names.add(node.id)
            elif isinstance(node, ast.Constant) and isinstance(node.value, str):
                names.add(node.value)
        self.assertNotIn("SIO_UDP_CONNRESET", names)
        self.assertNotIn("ioctl", names)

    def test_the_udp_nudge_socket_only_receives(self):
        sends = []
        for node in ast.walk(self.tree):
            if isinstance(node, ast.Attribute) and isinstance(node.value, ast.Name) and node.value.id == "udp":
                if node.attr not in ("recv", "bind", "getsockname", "close"):
                    sends.append((node.attr, node.lineno))
        self.assertEqual(sends, [], "the nudge socket calls something other than recv/bind/getsockname/close: WSAECONNRESET on a UDP "
                                    "socket follows a SEND, so a send here would need the guard that was removed")


# ---------------------------------------------------------------------------------------------------------------------
# Items 6, 36 and 75: the wire vectors. The real sidecar's lines for fixed scenarios are written to sidecar_wire_vectors.txt, and
# scripts/test_head_sidecar_wire.ps1 replays them into the server's own ticket logic (Set-HeadPlcLinkLine, Get-HeadPlcRestartPlan,
# Get-HeadPlcZInFlightAxes) and compares the field lists with the fake sidecar's. This test is the other half: the file is what the sidecar
# writes today. A change to the sidecar's wire form fails here until the file is regenerated (python3 -I head-plc/host/test_head_link_review.py
# --write), and then fails in the PowerShell test if the server or the fake no longer agrees.
# ---------------------------------------------------------------------------------------------------------------------
VECTOR_HEADER = """# sidecar_wire_vectors.txt: the HL1 lines that head_link_service.py writes for fixed scenarios (combined review items 6, 36 and 75).
#
# WHO WRITES IT. head-plc/host/test_head_link_review.py, from the real HeadLink against the mock PLC on loopback:
#     python3 -I head-plc/host/test_head_link_review.py --write
# WHO READS IT. The same file's VectorFileTests (the file equals what the sidecar writes now) and scripts/test_head_sidecar_wire.ps1, which
# feeds each scenario to the server's ticket logic and compares the ST field list and the LINK forms with the fake sidecar's.
# FORMAT. 'scenario <name>', then '> <line>' for each HL1 line in the order written, then 'end'. 'keys <name> <field> ...' is an ST field
# list in order. 'link <name> <line>' is one LINK form.
# NOT A SAFETY FUNCTION. It opens no socket outside loopback, writes no PLC but the mock, and measures nothing about a board or the machine.
# The standing residuals of docs/SAFETY-RESIDUALS.md hold: the E-stop is single-channel and needs a person, and nothing stops this machine
# automatically except software that may itself have failed; there is no external device monitoring and no guard interlock; the head leg of a
# software stop reaches no device today.
"""


class VectorCase(T.ReqCase):
    """Builds the scenarios. Each scn_ method runs in a fresh case and returns the HL1 lines the sidecar wrote."""

    def seeded(self, seed, frozen):
        self.plc = self.M.MockPlc(clock=self.M.RealClock(), scan_ms=2)
        self.addCleanup(self.plc.close)
        self.plc.fire(self.plc._next_end_us)
        seed(self.plc)
        if frozen:
            self.plc.freeze()
        self.port = self.plc.serve()

    def scn_z_move_acked(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        return self.req(link, "REQ id=9 op=MOVE_REL ax=2 tgt=50 spd=1000 acc=20000 want=Z")

    def scn_z_move_lost_unconfirmed(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        self.plc.freeze()
        return self.req(link, "REQ id=9 op=MOVE_REL ax=2 tgt=50 spd=1000 acc=20000 want=Z")

    def scn_restart_consumed(self):
        self.seeded(lambda plc: plc.force_ack_seq(7), frozen=False)
        link = self.link()
        link.link_step()
        return drain(self.sc.outbox)

    def scn_restart_written_not_consumed(self):
        def seed(plc):
            plc.put(plc.C.A.MB_OPCODE, plc.C.OP["MOVE_REL"])
            plc.put(plc.C.A.MB_SEQ, 1)
        self.seeded(seed, frozen=True)
        link = self.link()
        link.link_step()
        return drain(self.sc.outbox)

    def scn_command_lost_at_a_plc_restart(self):
        """Regression review rank 43 (sim-contract-07): the lines are the sidecar's own, from a real restart of the mock PLC while the command is being written
        (the first version of this scenario built the LOST line by calling hl.res_line, so the vector pinned the formatter and not the sidecar's behaviour)."""
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        real = self.sc.emit_ordered
        fired = []

        def spy(line):
            ok = real(line)
            if line == "RES id=4 st=WRITING" and not fired:
                fired.append(True)
                self.plc.freeze()
                self.plc.restart()
            return ok

        self.sc.emit_ordered = spy
        lines = self.req(link, "REQ id=4 op=MOVE_REL ax=2 tgt=50 spd=1000 acc=20000 want=Z")
        self.assertEqual(fired, [True], "the restart was not played: the scenario is not what it says")
        return lines

    def scn_stop_after_writing(self):
        """Regression review rank 17 (sim-contract-02): two Z moves are queued and the server's STOPPED line arrives the moment the first one's WRITING has been
        written. WRITING is announced inside the write, after the writer's last look at the stop generation, so the first command goes to the PLC and ends ACKED;
        the second was still queued and ends DROPPED why=stop. The fake sidecar used to drop the WRITING one too."""
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        real = self.sc.emit_ordered
        stopped = []

        def spy(line):
            ok = real(line)
            if line == "RES id=9 st=WRITING" and not stopped:
                stopped.append(self.sc.handle_line("STOPPED gen=1 epoch_seen=0"))
            return ok

        self.sc.emit_ordered = spy
        for ident, axis in ((9, 2), (10, 3)):
            self.assertEqual(self.sc.handle_line("REQ id=%d op=MOVE_REL ax=%d tgt=50 spd=1000 acc=20000 want=Z" % (ident, axis)), ("ok", []))
        link.queue.pump()
        self.assertEqual(stopped, [("ok", [])], "the stop was not played: the scenario is not what it says")
        return drain(self.sc.outbox)

    # Regression review rank 43: the answers to TOK, which no vector held. The sidecar is the unit under test, with no PLC behind it (the TOK is judged on the
    # axis snapshot, the lease and the ledger). The first grant, a second TOK while G is held with no refusal live (a GRANT with the same gepoch), a first TOK
    # that a refusal denies, and the case of review item 5: G held, the server asks again, a refusal is live now (DENY, and G stays held).
    ALL_HOMED = T.GantryTokenWireTests.ALL_HOMED
    homed = T.GantryTokenWireTests.homed
    tok = T.GantryTokenWireTests.tok

    def scn_tok_grant_and_regrant(self):
        sc, _ = self.homed()
        lines = self.tok(sc, 7)[1] + self.tok(sc, 8)[1]
        self.assertTrue(sc.arbiter.held)
        return lines

    def scn_tok_deny(self):
        sc, _ = self.homed(r8ok=0)
        lines = self.tok(sc, 7)[1]
        self.assertFalse(sc.arbiter.held)
        return lines

    def scn_tok_held_deny(self):
        sc, _ = self.homed()
        lines = self.tok(sc, 7)[1]
        sc.handle_line(T.lease(n=2, r8ok=0))
        lines += self.tok(sc, 8)[1]
        self.assertTrue(sc.arbiter.held, "a DENY while G is held revokes nothing")
        return lines

    def scn_queued_request_refused_at_link_down(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        self.sc.handle_line("REQ id=40 op=MOVE_REL ax=8 tgt=50 spd=1000 acc=20000")
        link._go_down(time.monotonic(), "down", "vector")
        return drain(self.sc.outbox)

    def st_keys(self):
        self.serve_plc()
        link = self.link()
        link.link_step()
        link.link_step()
        full = [x for x in drain(self.sc.outbox) if x.startswith("ST ")][-1]
        busy = link._st_line(link._last, None)
        return {"st_full": [k.split("=", 1)[0] for k in full.split(" ")[1:]],
                "st_busy": [k.split("=", 1)[0] for k in busy.split(" ")[1:]]}

    def link_forms(self):
        self.serve_plc()
        link = self.link()
        forms = {}
        for name, state in (("up", "up"), ("down", "down"), ("contract_mismatch", "contract_mismatch")):
            link.hl_emitted = "x"
            drain(self.sc.outbox)
            link._announce(state)
            forms[name] = drain(self.sc.outbox)[0]
        return forms


SCENARIOS = ("z_move_acked", "z_move_lost_unconfirmed", "restart_consumed", "restart_written_not_consumed",
             "command_lost_at_a_plc_restart", "queued_request_refused_at_link_down",
             "stop_after_writing", "tok_grant_and_regrant", "tok_deny", "tok_held_deny")


def _fresh(method):
    case = VectorCase(method)           # the method name is only the TestCase's identity; nothing here is collected as a test
    case.setUp()
    try:
        return getattr(case, method)()
    finally:
        case.doCleanups()


def build_vectors():
    out = [VECTOR_HEADER]
    for name in SCENARIOS:
        lines = _fresh("scn_" + name)
        out.append("scenario %s\n" % name)
        out.extend("> %s\n" % line for line in lines)
        out.append("end\n")
    for name, keys in _fresh("st_keys").items():
        out.append("keys %s %s\n" % (name, " ".join(keys)))
    for name, line in _fresh("link_forms").items():
        out.append("link %s %s\n" % (name, line))
    return "".join(out)


class VectorFileTests(unittest.TestCase):
    def test_the_committed_file_is_what_the_sidecar_writes(self):
        with open(VECTOR_FILE, encoding="ascii") as handle:
            committed = handle.read()
        self.assertEqual(committed, build_vectors(), "regenerate: python3 -I head-plc/host/test_head_link_review.py --write")

    def test_the_scenarios_say_what_the_fixes_say(self):
        text = build_vectors()
        self.assertIn("> RES id=9 st=QUEUED\n> RES id=9 st=WRITING\n> RES id=9 st=ACKED seq=", text)                      # item 6
        self.assertIn("> RES id=4 st=LOST why=restart outcome=unknown\n", text)                                           # item 36
        self.assertNotIn("why=restart\n> end", text)
        self.assertIn("> RES id=40 st=REFUSED why=link_down\n", text)                                                       # item 9
        self.assertIn("link up LINK st=up\n", text)                                                                        # item 75
        self.assertIn("link down LINK st=down\n", text)
        self.assertIn("link contract_mismatch LINK st=contract_mismatch\n", text)
        self.assertNotIn(" mb_seq", text)
        # Regression review ranks 17 and 43. The restart is a real one (WRITING comes before LOST); a stop after WRITING leaves the written command ACKED and drops
        # only the one still queued; and the answers to TOK are pinned, held-G denial included.
        self.assertIn("> RES id=4 st=QUEUED\n> RES id=4 st=WRITING\n> RES id=4 st=LOST why=restart outcome=unknown\nend\n", text)
        self.assertIn("> RES id=9 st=WRITING\n> RES id=10 st=DROPPED why=stop\n> RES id=9 st=ACKED seq=", text)
        self.assertNotIn("> RES id=9 st=DROPPED", text)
        self.assertIn("scenario tok_grant_and_regrant\n> GRANT id=7 tok=G gepoch=1\n> GRANT id=8 tok=G gepoch=1\nend\n", text)
        self.assertIn("scenario tok_deny\n> DENY id=7 why=r8_undeclared ax=4\nend\n", text)
        self.assertIn("scenario tok_held_deny\n> GRANT id=7 tok=G gepoch=1\n> DENY id=8 why=r8_undeclared ax=4\nend\n", text)

    def test_the_file_is_ascii_and_has_no_model_text(self):
        with open(VECTOR_FILE, "rb") as handle:
            raw = handle.read()
        raw.decode("ascii")


# ---------------------------------------------------------------------------------------------------------------------
# Combined review fixes, group "server", report item r1-42 (docs/SAFETY-RESIDUALS.md, 2026-11-05, "combined review fixes: server"): TCP_NODELAY on the
# sidecar's end of HL1. The server's end has it (Connect-HeadLinkSocket). A stand-in for the sidecar's process records every setsockopt call that its sockets
# receive; the sidecar itself is the real script. Nothing leaves this PC: the sidecar listens on loopback and its PLC side connects to an unused loopback port.
# ---------------------------------------------------------------------------------------------------------------------
class Hl1NoDelayTests(ProcessCase):
    WRAPPER = (
        "import sys, socket\n"
        "sys.path.insert(0, %r)\n"
        "rec = open(%r, 'a', buffering=1)\n"
        "orig = socket.socket.setsockopt\n"
        "def setsockopt(self, *a):\n"
        "    try:\n"
        "        local = self.getsockname()[1]\n"
        "    except OSError:\n"
        "        local = -1\n"
        "    rec.write('%%d %%s\\n' %% (local, ' '.join(str(x) for x in a)))\n"
        "    return orig(self, *a)\n"
        "socket.socket.setsockopt = setsockopt\n"
        "import head_link_service as hl\n"
        "sys.exit(hl.main(sys.argv[1:]))\n"
    )

    def test_the_accepted_hl1_connection_has_tcp_nodelay_set(self):
        record = os.path.join(self.tmp, "setsockopt.txt")
        net_guard = importlib.import_module("net_guard")
        net_guard.require_loopback("127.0.0.1", "Hl1NoDelayTests")
        argv = [sys.executable, "-I", "-c", self.WRAPPER % (T.ROOT, record), "--parent-pid", str(os.getpid()), "--host", "127.0.0.1", "--port", "1",
                "--mode", "plc-sim", "--log-dir", self.logdir]
        proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, cwd=self.tmp)
        self.procs.append(proc)
        proc.stdin.write((T.TOKEN + "\n").encode("ascii"))
        proc.stdin.flush()
        port, _ = self.ready(proc)
        sock = self.hello(port, os.getpid())
        nodelay = "%d %d %d 1" % (port, socket.IPPROTO_TCP, socket.TCP_NODELAY)

        def seen():
            try:
                with open(record, encoding="ascii") as handle:
                    return nodelay in handle.read().splitlines()
            except OSError:
                return False
        got = wait_until(seen, 5.0)
        try:
            with open(record, encoding="ascii") as handle:
                calls = handle.read()
        except OSError:
            calls = "(no record)"
        self.assertTrue(got, "no TCP_NODELAY on the accepted HL1 connection (local port %d); setsockopt calls:\n%s" % (port, calls))
        sock.sendall(b"BYE\n")
        self.assertEqual(self.wait_exit(proc, 8.0), hl.EXIT_BYE)


# ---------------------------------------------------------------------------------------------------------------------
# Regression review rank 2 (sidecar-01): HL1 lost with a live parent. The first chain's 0.5 s look for the parent's death left the queue,
# the heartbeat and the nudge live for that long. Each test below was written to FAIL on the sidecar of commit 22b22f4.
# ---------------------------------------------------------------------------------------------------------------------
class Hl1LostBeatTests(unittest.TestCase):
    def test_hl1_lost_holds_the_beat_and_nothing_else_does(self):
        sc, clock = T.make_sidecar(mode="plc-bench")
        sc.link_up = True
        sc.armed = True
        sc.note_loop(clock.now)
        sc.handle_line(T.lease(stopgen=3, armgen=3))
        self.assertEqual(sc.beat_conditions(), [], "every other condition holds, so what follows is about HL1 alone")
        sc.note_link_lost("test: the server closed the connection")
        self.assertEqual(sc.beat_conditions(), ["hl1_lost"])


class Hl1LostDispatchTests(T.ReqCase):
    REQ_R = "REQ id=%d op=MOVE_REL ax=%d tgt=50 spd=1000 acc=20000"

    def beat_ready_link(self):
        """The link up and the PLC armed, a fresh lease and a fresh loop: the beat is permitted, so a later refusal is about HL1 alone."""
        self.armed_plc()
        link = self.up_link()
        self.sc.set_link(True, armed=True)
        self.sc.note_loop(time.monotonic())
        self.lease_now(n=1, stopgen=0, armgen=0)
        self.assertEqual(self.sc.beat_conditions(), [])
        return link

    def collect(self, lines, ident, timeout=3.0):
        """Appends to `lines` what the outbox holds until a terminal RES line of request `ident` is in it. Returns that line or None."""
        def terminal():
            lines.extend(drain(self.sc.outbox))
            for line in lines:
                if line.startswith("RES id=%d st=" % ident) and not line.endswith(("st=QUEUED", "st=WRITING")):
                    return line
            return None
        wait_until(lambda: terminal() is not None, timeout)
        return terminal()

    def test_the_dispatch_check_refuses_every_operation_but_the_three_while_hl1_is_lost(self):
        self.armed_plc()
        link = self.up_link()
        C = self.plc.C
        self.assertEqual(link._down_refusal(C.OP["MOVE_REL"]), "")
        self.sc.note_link_lost("test: recv failed")
        for name in ("MOVE_ABS", "MOVE_REL", "VALVE_SET", "SET_COUNT", "ARM", "CLEAR_FAULT"):
            self.assertIn("link_down", link._down_refusal(C.OP[name]), name)
        for name in ("DISARM", "NOP", "STOP_ALL"):
            self.assertEqual(link._down_refusal(C.OP[name]), "", name)

    def test_a_request_queued_behind_a_held_link_lock_is_not_written_when_hl1_closes_and_the_beat_stops(self):
        # The test the report names. The writer has taken the request and waits for the link lock that a command holds; HL1 is lost; the
        # lock is let go. On the sidecar of 22b22f4 the request is then written to the mailbox and the beat is still written.
        link = self.beat_ready_link()
        link.queue.start()
        self.addCleanup(link.queue.stop)
        A = self.plc.C.A
        self.assertTrue(link.beat_pass(), "control: the beat is written before the loss")
        beats = link.heartbeat.beats_ok
        seq_before = self.plc.d[A.MB_SEQ]
        release = hold_link_lock(self, link, 8.0)
        self.assertEqual(self.sc.handle_line(self.REQ_R % (9, 8)), ("ok", []))
        self.assertTrue(wait_until(lambda: link.queue.depth == 0, 2.0), "the writer took the request and waits for the link lock")
        self.sc.note_link_lost("test: the server closed the connection")
        self.sc.note_loop(time.monotonic())                    # so that no other condition can be what holds the beat below
        self.lease_now(n=2, stopgen=0, armgen=0)
        self.assertEqual(self.sc.beat_conditions(), ["hl1_lost"])
        self.assertFalse(link.beat_pass(), "no beat once HL1 is lost")
        self.assertEqual(link.heartbeat.beats_ok, beats)
        release.set()
        lines = []
        last = self.collect(lines, 9)
        self.assertEqual(last, "RES id=9 st=REFUSED why=link_down", lines)
        self.assertEqual(self.plc.d[A.MB_SEQ], seq_before, "no mailbox write")
        self.assertFalse(any("WRITING" in x or "ACKED" in x for x in lines), lines)


class Hl1LostHoldGuardTests(unittest.TestCase):
    """_hl1_lost_hold is guarded step by step: a failure in either step is logged and the other step still runs, so nothing in it can keep
    serve from reaching parent_death_stop afterwards (the entry for this group says so)."""

    class Queue:
        def __init__(self, fail):
            self.fail, self.reasons = fail, []

        def refuse_all(self, reason):
            self.reasons.append(reason)
            if self.fail:
                raise RuntimeError("test: refuse_all failed")
            return 3

    class Generation:
        def __init__(self, fail):
            self.fail, self.sources = fail, []

        def bump(self, source):
            self.sources.append(source)
            if self.fail:
                raise RuntimeError("test: bump failed")

    def run_hold(self, fail_queue, fail_bump, with_link=True):
        queue, generation = self.Queue(fail_queue), self.Generation(fail_bump)
        sc = types.SimpleNamespace(link=types.SimpleNamespace(queue=queue) if with_link else None, generation=generation)
        with self.assertLogs(hl.log, level="WARNING"):
            hl._hl1_lost_hold(sc)
        return queue, generation

    def test_both_steps_run_and_the_reason_is_the_link_down_word(self):
        queue, generation = self.run_hold(False, False)
        self.assertEqual(generation.sources, ["hl1_lost"])
        self.assertEqual(len(queue.reasons), 1)
        self.assertTrue(queue.reasons[0].startswith("link_down:"), queue.reasons)

    def test_a_failing_queue_does_not_stop_the_generation_and_the_reverse(self):
        _, generation = self.run_hold(True, False)
        self.assertEqual(generation.sources, ["hl1_lost"])
        queue, _ = self.run_hold(False, True)
        self.assertEqual(len(queue.reasons), 1)
        self.run_hold(True, True)                              # neither raises out of the hold

    def test_without_a_link_only_the_generation_moves(self):
        _, generation = self.run_hold(False, False, with_link=False)
        self.assertEqual(generation.sources, ["hl1_lost"])


class Hl1LostServeTests(T.ReqCase):
    """The real `serve` on a thread, a live parent (this process), the mock PLC, and the link's own workers running. HL1 is lost while a
    request is held behind the link lock and a second is queued behind it."""
    REQ_R = "REQ id=%d op=MOVE_REL ax=%d tgt=50 spd=1000 acc=20000\n"
    maxDiff = None

    def setUp(self):
        super().setUp()
        self.sc = hl.Sidecar("plc-sim", os.getpid(), clock=time.monotonic)      # the parent is alive: it is this process
        self.assertTrue(self.sc.set_token(T.TOKEN))
        self.sc.outbox = hl.Outbox()                                           # stands in until the HELLO attaches the connection's own

    def start_serve(self):
        tcp = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        tcp.bind(("127.0.0.1", 0))
        tcp.listen(1)
        udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        udp.bind(("127.0.0.1", 0))
        self.addCleanup(tcp.close)
        self.addCleanup(udp.close)
        result = {}
        thread = threading.Thread(target=lambda: result.__setitem__("code", hl.serve(self.sc, tcp, udp, threading.Event())), daemon=True)
        thread.start()
        client = socket.create_connection(("127.0.0.1", tcp.getsockname()[1]), timeout=5.0)
        self.addCleanup(client.close)
        client.sendall(("HELLO token=%s pid=%d main_tid=7\n" % (T.TOKEN, os.getpid())).encode("ascii"))
        self.assertTrue(wait_until(lambda: self.sc.hello_ok, 3.0))
        return client, thread, result

    def test_the_moment_hl1_is_lost_the_queue_is_refused_the_generation_moves_and_the_beat_stops_while_the_parent_is_alive(self):
        self.armed_plc()
        link = self.up_link()
        A = self.plc.C.A
        lines = []
        real = self.sc.emit_ordered

        def spy(line):
            lines.append(line)
            return real(line)

        self.sc.emit_ordered = spy
        link.start()                                           # the queue worker, the link worker and the beat worker
        self.addCleanup(link.stop_threads)
        client, thread, result = self.start_serve()
        client.sendall(b"LEASE n=1 tid=7 resetwin=0 stopgen=0 armgen=0\n")
        self.assertTrue(wait_until(lambda: self.sc.counts["beat"] >= 2, 3.0), "control: the beat is live before the loss, or this shows nothing")
        release = hold_link_lock(self, link, 8.0, refresh=True)     # a command in flight; it reads STATUS, so the loop stays fresh
        client.sendall((self.REQ_R % (9, 8)).encode("ascii"))
        self.assertTrue(wait_until(lambda: "RES id=9 st=QUEUED" in lines and link.queue.depth == 0, 3.0), lines)
        client.sendall((self.REQ_R % (10, 9)).encode("ascii"))
        self.assertTrue(wait_until(lambda: "RES id=10 st=QUEUED" in lines and link.queue.depth == 1, 3.0), lines)
        self.assertTrue(self.sc.lease_fresh(), "control: the lease is still fresh, so only the loss can stop the beat")
        seq_before = self.plc.d[A.MB_SEQ]
        client.close()                                         # HL1 is lost; the parent is alive; serve is now in its 0.5 s grace
        self.assertTrue(wait_until(lambda: self.sc.link_lost is not None, 3.0))
        time.sleep(0.15)                                       # inside the grace; a beat that had already passed its check may still land
        beats_after_the_loss = self.sc.counts["beat"]
        self.assertTrue(self.sc.lease_fresh(), "control: the lease is fresh, so only the loss can explain a request that is not written")
        self.assertIsNone(result.get("code"), "control: serve is still inside its grace")
        # Inside the grace, with the writer still held up: the queue and the generation are dealt with at once, not at the grace's end.
        self.assertTrue(wait_until(lambda: "RES id=10 st=REFUSED why=link_down" in lines, 1.0), lines)
        self.assertEqual(self.sc.generation.bumps["hl1_lost"], 1, "the generation moves before the grace, not after it")
        self.assertIsNone(result.get("code"), "control: serve is still inside its grace after both")
        release.set()                                          # the writer now takes the link lock and judges the held request
        wait_until(lambda: any(x.startswith("RES id=9 st=") and not x.endswith(("st=QUEUED", "st=WRITING")) for x in lines), 3.0)
        thread.join(5.0)
        facts = {
            "serve returned": not thread.is_alive(),
            "exit code": result.get("code"),
            "generation bumps by hl1_lost": self.sc.generation.bumps["hl1_lost"],
            "queued request refused link_down": "RES id=10 st=REFUSED why=link_down" in lines,
            "held request refused link_down": "RES id=9 st=REFUSED why=link_down" in lines,
            "a WRITING or ACKED line": any("WRITING" in x or "ACKED" in x for x in lines),
            "mailbox written": self.plc.d[A.MB_SEQ] != seq_before,
            "beats written after the loss": self.sc.counts["beat"] - beats_after_the_loss,
        }
        self.assertEqual(facts, {
            "serve returned": True, "exit code": hl.EXIT_HL1_LOST, "generation bumps by hl1_lost": 1,
            "queued request refused link_down": True, "held request refused link_down": True, "a WRITING or ACKED line": False,
            "mailbox written": False, "beats written after the loss": 0}, lines)


# ---------------------------------------------------------------------------------------------------------------------
# Regression review rank 39 (sidecar-02): QUEUED comes before WRITING because the sidecar's own lock orders them, not because of a second
# lock. The first chain's `_req_lock` was a second mechanism that no test could tell from its absence; it is gone, and the real one is pinned.
# ---------------------------------------------------------------------------------------------------------------------
class QueuedBeforeWritingTests(T.ReqCase):
    def test_queued_comes_before_writing_for_every_request_while_the_writer_thread_runs(self):
        # The pause inside queue.submit is the widening: the writer can take the job and reach its WRITING line while handle_line is still
        # inside the critical section. The sidecar's lock holds that line back until QUEUED has been written. A mutant whose emit_ordered
        # does not take the lock (or a REQ path that is not under it) writes WRITING first and this test fails.
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        link.queue.start()
        self.addCleanup(link.queue.stop)
        real_submit = link.queue.submit

        def slow_submit(*args, **kwargs):
            ticket = real_submit(*args, **kwargs)
            time.sleep(0.03)
            return ticket

        link.queue.submit = slow_submit
        lines = []
        for ident in range(1, 13):
            self.assertEqual(self.sc.handle_line("REQ id=%d op=VALVE_SET mask=2 value=0" % ident), ("ok", []))

            def acked():
                lines.extend(drain(self.sc.outbox))
                return any(re.match(r"^RES id=%d st=ACKED seq=[0-9]+$" % ident, x) for x in lines)
            self.assertTrue(wait_until(acked, 3.0), "request %d never reached ACKED: %r" % (ident, lines))
            mine = [x for x in lines if re.search(r"\bid=%d\b" % ident, x)]
            self.assertEqual(mine[:3], ["SUBMITTED id=%d" % ident, "RES id=%d st=QUEUED" % ident, "RES id=%d st=WRITING" % ident], mine)
            self.assertRegex(mine[3], r"^RES id=%d st=ACKED seq=[0-9]+$" % ident)
            self.assertEqual(len(mine), 4, mine)


def _calls_with_context(tree, attr):
    """Every call of `<x>.<attr>(...)` in `tree`, as the list of the function definitions and `with` statements that enclose it, outermost first."""
    found = []

    def visit(node, stack):
        for child in ast.iter_child_nodes(node):
            if isinstance(child, ast.Call) and isinstance(child.func, ast.Attribute) and child.func.attr == attr:
                found.append(list(stack))
            visit(child, stack + [child] if isinstance(child, (ast.FunctionDef, ast.With)) else stack)
    visit(tree, [])
    return found


def _is_self_lock(with_node):
    expr = with_node.items[0].context_expr
    return (isinstance(expr, ast.Attribute) and expr.attr == "_lock" and isinstance(expr.value, ast.Name) and expr.value.id == "self")


class QueuedBeforeWritingPinTests(unittest.TestCase):
    """The mechanism by its syntax: submit_req is called only from Sidecar._on_req, _on_req only from Sidecar.handle_line inside
    `with self._lock`, and Sidecar.emit_ordered (through which the WRITING line is written) takes the same lock first. A second caller of
    submit_req fails here and must hold the sidecar's lock too (or bring a guard of its own, with a test)."""

    def tree(self):
        with open(T.SCRIPT, encoding="utf-8") as handle:
            return ast.parse(handle.read())

    def test_submit_req_has_one_caller_and_it_is_on_req(self):
        calls = _calls_with_context(self.tree(), "submit_req")
        self.assertEqual([[n.name for n in stack if isinstance(n, ast.FunctionDef)][-1] for stack in calls], ["_on_req"])

    def test_on_req_has_one_caller_handle_line_and_it_holds_the_sidecar_lock(self):
        calls = _calls_with_context(self.tree(), "_on_req")
        self.assertEqual(len(calls), 1)
        stack = calls[0]
        self.assertEqual([n.name for n in stack if isinstance(n, ast.FunctionDef)][-1], "handle_line")
        self.assertTrue(any(isinstance(n, ast.With) and _is_self_lock(n) for n in stack), "handle_line dispatches a REQ outside `with self._lock`")

    def test_emit_ordered_takes_the_sidecar_lock_first(self):
        for node in ast.walk(self.tree()):
            if isinstance(node, ast.ClassDef) and node.name == "Sidecar":
                for item in node.body:
                    if isinstance(item, ast.FunctionDef) and item.name == "emit_ordered":
                        body = [s for s in item.body if not (isinstance(s, ast.Expr) and isinstance(getattr(s, "value", None), ast.Constant))]
                        self.assertTrue(isinstance(body[0], ast.With) and _is_self_lock(body[0]), "emit_ordered no longer takes the sidecar lock first")
                        return
        self.fail("Sidecar.emit_ordered was not found")


# ---------------------------------------------------------------------------------------------------------------------
# Regression review rank 12 (sidecar-04, decision 16 open): the words. The parent-death STOP_REQ follows the cached armed flag, which only the
# link worker's passes set; it is not a read of STATUS. These tests record today's behaviour so that the words stay true. Decision 16 may
# change the behaviour (a fresh read on #2, or a write whenever #2 is up), and then these tests change with it, on the owner's word.
# ---------------------------------------------------------------------------------------------------------------------
class ParentDeathCachedFlagTests(T.HeadLinkCase):
    def test_the_docstring_says_the_cached_flag_and_not_a_fresh_status(self):
        self.serve_plc()
        doc = " ".join(self.link().parent_death_stop.__doc__.split())
        self.assertIn("cached armed flag", doc)
        self.assertNotIn("fresh STATUS", doc)

    def test_the_write_follows_the_cached_flag_and_not_the_plc(self):
        self.serve_plc()
        link = self.link()
        self.assertEqual(link.open(), "")
        self.assertFalse(self.plc.armed)
        self.sc.set_link(True, armed=True)                       # the flag set, the PLC not armed: written (a stale true is one extra STOP_REQ)
        self.assertEqual(link.parent_death_stop(), "STOP_REQ written")
        self.assertTrue(wait_until(lambda: self.plc.stop_req_count == 1, 2.0))
        self.plc.armed = True
        self.sc.set_link(True, armed=False)                      # the PLC armed, the flag clear: not written (an ARM not yet seen by a pass)
        self.assertEqual(link.parent_death_stop(), "not armed: nothing written")
        time.sleep(0.1)
        self.assertEqual(self.plc.stop_req_count, 1)


# ---------------------------------------------------------------------------------------------------------------------
# Re-review of fix chain 2, item 2 (sidecar-01): the HL1-lost hold must refuse the CFG, RESOLVE and ACKRESTART jobs from the moment
# `link_lost` is set, not only after the main thread's generation bump. The Writer's failed send sets `link_lost`; the main thread sits in
# select(..., 0.1) and is not woken, so the bump (and exit 17) comes up to 0.1 s later. Every test below sets `link_lost` and does NOT run
# the hold (no `serve` is running, so no bump can happen), which is the state of that window. Each was written to fail on the sidecar of
# commit 125247d (the tree before the fix) and to pass on the fixed code; each has a control that does the same without the loss.
# ---------------------------------------------------------------------------------------------------------------------
class LinkLostJobsTests(T.SessionCase):
    GOOD_CFG = "CFG id=7 wdog=777 vpol=0 zlo=-4200 zspd=1000 zacc=20000 rspd=1000 racc=20000"

    def setUp(self):
        super().setUp()
        self.armed_plc()
        self.link_ = self.up_link()
        self.A = self.plc.C.A

    def lose_hl1(self):
        """What the Writer's failed send does: `link_lost` is set, on this thread, and nothing else runs (the main thread's hold has not)."""
        self.sc.note_link_lost("test: the Writer's send failed")
        self.assertIsNotNone(self.sc.link_lost)
        self.assertEqual(self.sc.generation.bumps["hl1_lost"], 0, "the hold has not run: this is the window before the main thread's bump")

    def verb_lines(self):
        return [x for x in drain(self.sc.outbox) if x.startswith(("RES ", "SUBMITTED "))]

    def res_lines(self):
        """The RES lines in the outbox (a link pass also writes an ST line)."""
        return [x for x in drain(self.sc.outbox) if x.startswith("RES ")]

    def stale_with_a_confirmed_stop(self, opcode="MOVE_REL"):
        """An unconfirmed command that plc_link holds, a latched PLC and a STOPACK the sidecar can confirm: a RESOLVE can now re-drive it."""
        link = self.link_
        self.lease_now(n=1)
        self.plc.add_fault("drop_before_apply", kind="write", addr=self.A.MB_SEQ, count=3)
        res = link.send_command(opcode, {8: (10, 1000, 20000)} if opcode == "MOVE_REL" else None)
        self.assertEqual(res.outcome, "UNCONFIRMED", res)
        self.plc.stop_latched = True
        self.plc.stop_epoch = (self.plc.stop_epoch + 1) & 0xFFFF
        self.plc.stop_cause = self.plc.C.CAUSE["STOP_REQ"]
        self.plc.armed = False
        link.link_step()
        drain(self.sc.outbox)
        self.assertEqual(self.sc.handle_line("STOPACK fire=1 epoch=%d" % self.plc.stop_epoch), ("ok", []))
        self.assertEqual(self.plc.ack_seq, res.seq - 1, "control: the stale SEQ was not consumed")
        return res

    # ---- CFG
    def test_a_queued_cfg_is_written_when_the_link_is_not_lost(self):
        before = self.plc.d[self.A.CFG_WDOG_MS]
        self.assertNotEqual(before, 777)
        self.assertEqual(self.sc.handle_line(self.GOOD_CFG), ("ok", []))
        self.link_.link_step()
        self.assertEqual(self.res_lines(), ["RES id=7 st=DONE"])
        self.assertEqual(self.plc.d[self.A.CFG_WDOG_MS], 777)

    def test_a_queued_cfg_is_refused_and_not_written_once_link_lost_is_set_and_before_the_bump(self):
        before = self.plc.d[self.A.CFG_WDOG_MS]
        self.assertEqual(self.sc.handle_line(self.GOOD_CFG), ("ok", []))
        self.lose_hl1()
        self.link_.link_step()
        self.assertEqual(self.res_lines(), ["RES id=7 st=REFUSED why=write_failed"])
        self.assertEqual(self.plc.d[self.A.CFG_WDOG_MS], before, "no PLC register was written")
        self.assertEqual(self.sc.counts["cfg_done"], 0)

    def test_a_cfg_arriving_after_link_lost_is_refused_at_once_and_queues_no_job(self):
        self.lose_hl1()
        self.assertEqual(self.sc.handle_line(self.GOOD_CFG), ("ok", []))
        self.assertEqual(self.res_lines(), ["RES id=7 st=REFUSED why=write_failed"])
        self.assertEqual(len(self.link_._cfg_jobs), 0)

    def test_write_config_called_after_link_lost_returns_false_and_writes_nothing(self):
        # The link worker can pass the per-job check and then wait for a link lock that a command holds; the loss noticed in that wait must
        # still write nothing. The check is under the link lock, as _down_refusal's is for a command.
        cfg = self.plc_mod.ArmConfig(wdog_ms=600)
        self.assertTrue(self.link_.write_config(cfg), "control: written before the loss")
        self.assertEqual(self.plc.d[self.A.CFG_WDOG_MS], 600)
        self.lose_hl1()
        self.assertFalse(self.link_.write_config(self.plc_mod.ArmConfig(wdog_ms=777)))
        self.assertEqual(self.plc.d[self.A.CFG_WDOG_MS], 600)

    def test_a_loss_noticed_while_write_config_waits_for_the_link_lock_writes_nothing(self):
        # The case the check under the link lock is for: a command holds the lock, the link worker's CFG write waits for it, HL1 is lost in
        # that wait, the lock is let go. A check made before the wait would let the write through.
        before = self.plc.d[self.A.CFG_WDOG_MS]
        release = hold_link_lock(self, self.link_, 8.0)
        result = {}
        thread = threading.Thread(target=lambda: result.__setitem__("ok", self.link_.write_config(self.plc_mod.ArmConfig(wdog_ms=777))), daemon=True)
        thread.start()
        time.sleep(0.15)
        self.assertNotIn("ok", result, "control: the write is waiting for the link lock")
        self.lose_hl1()
        release.set()
        thread.join(3.0)
        self.assertFalse(thread.is_alive())
        self.assertIs(result.get("ok"), False)
        self.assertEqual(self.plc.d[self.A.CFG_WDOG_MS], before)

    def test_a_loss_between_two_cfg_jobs_of_one_pass_refuses_the_second(self):
        # The check is per job, not only at the top of the function: the first job's write is where the loss is noticed.
        link = self.link_
        for ident in (7, 8):
            self.assertEqual(self.sc.handle_line(self.GOOD_CFG.replace("id=7", "id=%d" % ident)), ("ok", []))
        real = link.write_config

        def write_then_lose(cfg):
            ok = real(cfg)
            self.sc.note_link_lost("test: lost after the first write")
            return ok
        link.write_config = write_then_lose
        link._run_cfg_jobs()
        self.assertEqual(self.res_lines(), ["RES id=7 st=DONE", "RES id=8 st=REFUSED why=write_failed"])

    # ---- ACKRESTART
    def ack_line(self, ident):
        self.lease_now(n=1)
        drain(self.sc.outbox)
        return "ACKRESTART id=%d boot=%d by=operator" % (ident, self.link_.status.boot_count)

    def test_a_queued_ackrestart_is_acknowledged_when_the_link_is_not_lost(self):
        self.link_._restart_pending = True
        self.assertEqual(self.sc.handle_line(self.ack_line(4)), ("ok", []))
        self.link_.link_step()
        self.assertIn("RES id=4 st=DONE outcome=acknowledged boot=%d" % self.link_.status.boot_count, self.verb_lines())
        self.assertFalse(self.link_.rehome_required)

    def test_a_queued_ackrestart_is_refused_and_the_rehome_hold_stays_once_link_lost_is_set_and_before_the_bump(self):
        self.link_._restart_pending = True
        self.assertEqual(self.sc.handle_line(self.ack_line(4)), ("ok", []))
        self.lose_hl1()
        self.link_.link_step()
        self.assertEqual(self.verb_lines(), ["SUBMITTED id=4", "RES id=4 st=REFUSED why=link_down"])
        self.assertTrue(self.link_.rehome_required, "the host's REHOME_REQUIRED hold was not lifted")
        self.assertEqual(self.sc.counts["restart_acknowledged"], 0)

    # ---- RESOLVE
    def test_a_queued_resolve_re_drives_the_stale_command_when_the_link_is_not_lost(self):
        res = self.stale_with_a_confirmed_stop()
        self.lease_now(n=1)
        drain(self.sc.outbox)
        self.assertEqual(self.sc.handle_line("RESOLVE id=2 seq=%d" % res.seq), ("ok", []))
        self.link_.link_step()
        self.assertIn("RES id=2 st=DONE outcome=consumed ack=REJECTED err=stop_latched", self.verb_lines())
        self.assertEqual(self.plc.ack_seq, res.seq)

    def test_a_queued_resolve_is_refused_and_the_stale_command_is_not_re_driven_once_link_lost_is_set_and_before_the_bump(self):
        res = self.stale_with_a_confirmed_stop()
        self.lease_now(n=1)
        drain(self.sc.outbox)
        self.assertEqual(self.sc.handle_line("RESOLVE id=2 seq=%d" % res.seq), ("ok", []))
        self.lose_hl1()
        self.link_.link_step()
        self.assertEqual(self.verb_lines(), ["SUBMITTED id=2", "RES id=2 st=REFUSED why=link_down"])
        self.assertEqual(self.plc.ack_seq, res.seq - 1, "the stale SEQ was not re-driven into the PLC")
        self.assertIsNotNone(self.link_._unresolved, "the command is still unresolved")

    def test_a_verb_arriving_after_link_lost_is_refused_at_once_and_queues_no_job(self):
        self.lose_hl1()
        for ident, line in ((2, "RESOLVE id=2"), (3, "ACKRESTART id=3 boot=1 by=operator")):
            self.assertEqual(self.sc.handle_line(line), ("ok", []))
            self.assertEqual(self.verb_lines(), ["SUBMITTED id=%d" % ident, "RES id=%d st=REFUSED why=link_down" % ident])
        self.assertEqual(len(self.link_._verb_jobs), 0)

    def test_a_loss_between_two_verb_jobs_of_one_pass_refuses_the_second(self):
        link = self.link_
        self.lease_now(n=1)
        drain(self.sc.outbox)
        for ident in (4, 5):
            self.assertEqual(self.sc.handle_line("ACKRESTART id=%d boot=%d by=operator" % (ident, link.status.boot_count)), ("ok", []))
        real = link._do_ackrestart

        def ack_then_lose(ident, boot, st):
            line = real(ident, boot, st)
            self.sc.note_link_lost("test: lost after the first job")
            return line
        link._do_ackrestart = ack_then_lose
        link._run_verb_jobs(link.status)
        self.assertEqual([x for x in self.verb_lines() if x.startswith("RES")],
                         ["RES id=4 st=DONE outcome=nothing boot=%d" % link.status.boot_count, "RES id=5 st=REFUSED why=link_down"])

    # ---- once the main thread's hold has run as well (the state that the second chain tested), the word is the loss and not a stop
    def test_with_the_hold_run_as_well_a_cfg_and_a_verb_are_refused_for_the_loss_and_not_dropped_for_a_stop(self):
        self.assertEqual(self.sc.handle_line(self.GOOD_CFG), ("ok", []))
        self.lease_now(n=1)
        drain(self.sc.outbox)
        self.assertEqual(self.sc.handle_line("ACKRESTART id=4 boot=%d by=operator" % self.link_.status.boot_count), ("ok", []))
        self.sc.note_link_lost("test: the server closed the connection")
        hl._hl1_lost_hold(self.sc)                               # what serve does next: refuse_all and the bump
        self.assertEqual(self.sc.generation.bumps["hl1_lost"], 1)
        self.link_.link_step()
        self.assertEqual([x for x in drain(self.sc.outbox) if x.startswith("RES ")],
                         ["RES id=7 st=REFUSED why=write_failed", "RES id=4 st=REFUSED why=link_down"])

    # ---- plc_link.resolve_stale called directly (the report's related overflow)
    def test_resolve_stale_called_after_link_lost_stops_first_and_does_not_re_drive(self):
        res = self.stale_with_a_confirmed_stop()
        self.lose_hl1()
        out = self.link_.resolve_stale()
        self.assertEqual(out.outcome, "REFUSED", out)
        self.assertTrue(out.reason.startswith("link_down"), out.reason)
        self.assertEqual(self.plc.ack_seq, res.seq - 1, "nothing was re-driven")
        self.assertIsNotNone(self.link_._unresolved)
        self.assertIn("RESOLVE_REFUSED", [e[1] for e in self.link_.events])

    def test_resolve_stale_called_without_a_loss_re_drives_the_stale_command(self):
        res = self.stale_with_a_confirmed_stop()
        out = self.link_.resolve_stale()
        self.assertEqual((out.outcome, out.error_name), ("REJECTED", "STOP_LATCHED"), out)
        self.assertEqual(self.plc.ack_seq, res.seq)
        self.assertIsNone(self.link_._unresolved)

    def test_a_stale_nop_is_still_re_driven_after_link_lost_as_the_dispatch_check_exempts_it(self):
        # _down_refusal exempts DISARM, NOP and STOP_ALL: they make the PLC safer or do nothing. The stale command's own opcode decides.
        res = self.stale_with_a_confirmed_stop("NOP")
        self.lose_hl1()
        out = self.link_.resolve_stale()
        self.assertIn(out.outcome, ("ACCEPTED", "REJECTED"), out)
        self.assertEqual(self.plc.ack_seq, res.seq)

    def test_a_resolve_refused_for_the_loss_is_answered_link_down_and_any_other_refusal_stop_not_confirmed(self):
        res = self.stale_with_a_confirmed_stop()
        self.lease_now(n=1)
        R = self.plc_mod.CommandResult
        for reason, want in (("link_down: HL1 to the server is lost, so nothing is written", "RES id=4 st=REFUSED why=link_down"),
                             ("the stop was not confirmed (x): the stale command is not driven", "RES id=4 st=REFUSED why=stop_not_confirmed")):
            with self.subTest(reason=reason):
                self.link_.resolve_stale = lambda r=reason: R(outcome="REFUSED", opcode=17, opcode_name="MOVE_REL", seq=res.seq, reason=r)
                self.assertEqual(self.link_._do_resolve(4, None, self.link_.status), want)


# ---------------------------------------------------------------------------------------------------------------------
# Re-review of fix chain 2, item 3 (sidecar-02): the hold of the second chain's rank 2 (the beat term, refuse_all, the generation bump)
# runs for EVERY HL1 loss, whatever the parent is doing, and before `_parent_gone_soon` has looked at the parent. Its log line used to say
# "with the parent alive" unconditionally, and the second chain's entry said the hold applied to a live parent "and in no other case".
# These tests run the real `serve` on a thread, the link up and the PLC armed, in both cases, and read the log and the order of events.
# ---------------------------------------------------------------------------------------------------------------------
class HoldAppliesToEveryLossTests(T.ReqCase):
    def setUp(self):
        super().setUp()
        self.events = []
        self.lock = threading.Lock()

    def rig(self, parent_pid):
        """A sidecar whose parent is `parent_pid` and whose HELLO has NOT been done (the connection that serve accepts does it, so that
        waiting for hello_ok means serve has taken that connection), a link to the mock PLC, and the PLC armed."""
        self.sc = hl.Sidecar("plc-sim", parent_pid, clock=time.monotonic)
        self.assertTrue(self.sc.set_token(T.TOKEN))
        self.sc.outbox = hl.Outbox()
        self.armed_plc()
        self.link_ = self.up_link()
        self.link_.link_step()                                   # the pass sets Sidecar.armed from the STATUS it reads
        self.assertTrue(self.sc.armed, "control: the cached armed flag is set, so a parent-death STOP_REQ is written")

    def note(self, name):
        with self.lock:
            self.events.append((name, time.monotonic()))

    def instrument(self):
        """Records, in order and with the time, the loss, refuse_all, the hl1_lost bump and the STOP_REQ write."""
        sc, link = self.sc, self.link_
        real_lost, real_refuse, real_bump, real_write = sc.note_link_lost, link.queue.refuse_all, sc.generation.bump, link._hb_tr.write_single
        stop_req = self.plc.C.A.STOP_REQ

        def lost(why):
            first = sc.link_lost is None
            real_lost(why)
            if first:
                self.note("lost")

        def refuse_all(reason):
            self.note("refuse_all")
            return real_refuse(reason)

        def bump(source):
            if source == "hl1_lost":
                self.note("bump")
            return real_bump(source)

        def write_single(addr, value):
            if addr == stop_req:
                self.note("stop_req")
            return real_write(addr, value)
        sc.note_link_lost, link.queue.refuse_all, sc.generation.bump, link._hb_tr.write_single = lost, refuse_all, bump, write_single

    def start_serve(self, stdin_eof):
        tcp = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        tcp.bind(("127.0.0.1", 0))
        tcp.listen(1)
        udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        udp.bind(("127.0.0.1", 0))
        self.addCleanup(tcp.close)
        self.addCleanup(udp.close)
        result = {}
        thread = threading.Thread(target=lambda: result.__setitem__("code", hl.serve(self.sc, tcp, udp, stdin_eof)), daemon=True)
        thread.start()
        client = socket.create_connection(("127.0.0.1", tcp.getsockname()[1]), timeout=5.0)
        self.addCleanup(client.close)
        client.sendall(("HELLO token=%s pid=%d main_tid=7\n" % (T.TOKEN, self.sc.parent_pid)).encode("ascii"))
        self.assertTrue(wait_until(lambda: self.sc.hello_ok, 3.0))
        return client, thread, result

    def stand_in_parent(self):
        proc = subprocess.Popen([sys.executable, "-I", "-c", "import time; time.sleep(120)"])

        def reap():
            if proc.poll() is None:
                proc.kill()
            proc.wait()
        self.addCleanup(reap)
        return proc

    def messages(self, cm):
        return [r.getMessage() for r in cm.records]

    def test_a_live_parent_logs_no_parent_claim_in_the_hold_and_one_checked_claim_after_the_grace(self):
        self.rig(os.getpid())                                    # alive: this process
        client, thread, result = self.start_serve(threading.Event())
        with self.assertLogs(hl.log, level="WARNING") as cm:
            client.close()
            thread.join(5.0)
        self.assertEqual(result.get("code"), hl.EXIT_HL1_LOST)
        msgs = self.messages(cm)
        hold = [m for m in msgs if "queued request(s) refused" in m]
        self.assertEqual(hold, ["HL1 lost: 0 queued request(s) refused, stop generation moved, heartbeat held"], msgs)
        after = [m for m in msgs if "still alive" in m]
        self.assertEqual(after, ["HL1 lost and the parent is still alive after the grace: exiting %d" % hl.EXIT_HL1_LOST], msgs)
        self.assertLess(msgs.index(hold[0]), msgs.index(after[0]), "the claim about the parent comes after the look at the parent")
        self.assertFalse([m for m in msgs if "with the parent alive" in m], msgs)

    def test_a_dead_parent_logs_no_claim_that_it_is_alive_and_still_writes_the_one_stop_req_after_the_hold(self):
        parent = self.stand_in_parent()
        self.rig(parent.pid)
        self.instrument()
        client, thread, result = self.start_serve(threading.Event())
        with self.assertLogs(hl.log, level="WARNING") as cm:
            client.close()                                       # HL1 first, as the server's socket closes before its process is reaped
            parent.kill()
            parent.wait()                                        # reaped: the pid is gone
            thread.join(5.0)
        self.assertFalse(thread.is_alive())
        self.assertEqual(result.get("code"), hl.EXIT_PARENT_GONE)
        msgs = self.messages(cm)
        self.assertFalse([m for m in msgs if "alive" in m], "a dead parent is never called alive: %r" % (msgs,))
        self.assertIn("HL1 lost: 0 queued request(s) refused, stop generation moved, heartbeat held", msgs)
        gone = [m for m in msgs if m.startswith("parent gone (pending decision 16)")]
        self.assertEqual(gone, ["parent gone (pending decision 16): STOP_REQ written"], msgs)
        self.assertLess(msgs.index("HL1 lost: 0 queued request(s) refused, stop generation moved, heartbeat held"), msgs.index(gone[0]))
        self.assertTrue(wait_until(lambda: self.plc.stop_req_count == 1, 2.0), "STOP_REQ count %r" % (self.plc.stop_req_count,))
        time.sleep(0.1)
        self.assertEqual(self.plc.stop_req_count, 1, "exactly one STOP_REQ")

    def test_the_stop_req_of_a_dead_parent_follows_the_hold_and_comes_well_inside_the_grace(self):
        # The order the correction records: the hold, then the STOP_REQ. The hold is two guarded calls; the bound is the 0.5 s grace, which a
        # live parent waits out and a dead one does not, so the STOP_REQ is not the late one.
        parent = self.stand_in_parent()
        self.rig(parent.pid)
        self.instrument()
        client, thread, result = self.start_serve(threading.Event())
        client.close()
        parent.kill()
        parent.wait()
        thread.join(5.0)
        self.assertEqual(result.get("code"), hl.EXIT_PARENT_GONE)
        names = [name for name, _t in self.events]
        self.assertEqual(names, ["lost", "refuse_all", "bump", "stop_req"], self.events)
        times = dict(self.events)
        self.assertLess(times["stop_req"] - times["lost"], hl.PARENT_GRACE_S, "the STOP_REQ is inside the grace")
        self.assertLess(times["stop_req"] - times["bump"], 0.25)


if __name__ == "__main__":
    if "--write" in sys.argv:
        with open(VECTOR_FILE, "w", encoding="ascii", newline="\n") as handle:
            handle.write(build_vectors())
        print("wrote " + VECTOR_FILE)
    else:
        unittest.main()
