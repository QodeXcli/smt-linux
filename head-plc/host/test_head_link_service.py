#!/usr/bin/env python3
"""test_head_link_service.py: tests of head_link_service.py, the head PLC sidecar skeleton (docs/HEAD-BACKEND.md section 10,
step S7).

STATUS: these tests prove that the sidecar does what docs/SAFETY-RESIDUALS.md (2026-11-03, step S7) says it does: its HL1
rules, its lease and Reset window cap, its beat conditions (computed, never acted on), its orphan rules, its stop generation,
and its process behaviour (READY, stdout closed after READY, the log, the token, BYE, the exits). They run against loopback
sockets and the stdlib only. They say nothing about a PLC, a board, or the machine. No PLC connection exists in step S7.

Run from the repository root:  python3 -I -m unittest discover -s head-plc/host -p 'test_head_*.py' -v
scripts/test_head_plc_python.ps1 runs that command and fails on a skipped test and on zero tests. No test here is skipped.
"""
import contextlib
import copy
import dataclasses
import hmac
import importlib
import importlib.util
import io
import logging
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))

import loopback_only                                                 # noqa: E402,F401 (installs net_guard: combined review item 17, regression review rank 40)
import net_guard                                                    # noqa: E402 (needs HERE on sys.path)

# From the import of loopback_only above, any test that reaches for a non-loopback address fails loudly.
SCRIPT = os.path.join(ROOT, "head_link_service.py")
PLC_LINK = os.path.join(ROOT, "head-plc", "host", "plc_link.py")


def _load_sidecar():
    spec = importlib.util.spec_from_file_location("head_link_service", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    sys.modules["head_link_service"] = module
    spec.loader.exec_module(module)
    return module


hl = _load_sidecar()
logging.getLogger("head_link_service").addHandler(logging.NullHandler())

TOKEN = "00112233445566778899aabbccddeeff"
OTHER_TOKEN = "ffeeddccbbaa99887766554433221100"
PARENT = 4242


def tcp_pair():
    """A connected pair of TCP sockets on 127.0.0.1, as socketpair() is on Windows (it is AF_UNIX on Linux, which behaves differently)."""
    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        a = socket.create_connection(("127.0.0.1", listener.getsockname()[1]), timeout=5.0)
        b, _ = listener.accept()
    finally:
        listener.close()
    return a, b


class FakeClock:
    def __init__(self, now=100.0):
        self.now = now

    def __call__(self):
        return self.now

    def advance(self, seconds):
        self.now += seconds


def make_sidecar(mode="plc-sim", clock=None, token=TOKEN, hello=True, main_tid=7):
    clock = clock or FakeClock()
    sc = hl.Sidecar(mode, PARENT, clock=clock)
    if token is not None:
        assert sc.set_token(token)
    if hello:
        status, _ = sc.handle_line("HELLO token=%s pid=%d main_tid=%d" % (token, PARENT, main_tid))
        assert status == "hello", status
    return sc, clock


def dead_pid():
    """The pid of a process that has ended and been reaped."""
    child = subprocess.Popen([sys.executable, "-I", "-c", "pass"])
    child.wait()
    return child.pid


def lease(n=1, tid=7, resetwin=0, stopgen=0, armgen=0, fit=None, r8ok=None):
    """A LEASE line. fit= and r8ok= (step S10) are written only when given, so an old-style line is the default."""
    line = "LEASE n=%d tid=%d resetwin=%d stopgen=%d armgen=%d" % (n, tid, resetwin, stopgen, armgen)
    if fit is not None:
        line += " fit=%d" % fit
    if r8ok is not None:
        line += " r8ok=%d" % r8ok
    return line


class ParseHl1Tests(unittest.TestCase):
    def test_valid_lines_parse_to_verb_and_fields(self):
        self.assertEqual(hl.parse_hl1("LEASE n=99120 tid=1 resetwin=0 stopgen=7 armgen=7"),
                         ("LEASE", {"n": "99120", "tid": "1", "resetwin": "0", "stopgen": "7", "armgen": "7"}))
        self.assertEqual(hl.parse_hl1("BYE"), ("BYE", {}))
        self.assertEqual(hl.parse_hl1("STOPPED gen=8 epoch_seen=12\r\n"), ("STOPPED", {"gen": "8", "epoch_seen": "12"}))
        self.assertEqual(hl.parse_hl1("LINK st=contract_mismatch magic=0x4850 layout=0x0195"),
                         ("LINK", {"st": "contract_mismatch", "magic": "0x4850", "layout": "0x0195"}))

    def test_malformed_lines_are_dropped(self):
        bad = [
            "",                              # empty
            "lease n=1",                     # a lower-case verb
            "LEASE  n=1",                    # a doubled space
            "LEASE n=1 ",                    # a trailing space
            "LEASE n",                       # no '='
            "LEASE n=1=2",                   # two '='
            "LEASE N=1",                     # an upper-case key
            "LEASE n=",                      # an empty value
            "LEASE n=1 n=2",                 # a repeated key
            "LEASE n=a b",                   # a space inside the line
            "LEASE n=\u00e9",                # not ASCII
            "LEASE n=" + "1" * (hl.MAX_LINE + 1),   # too long
            "LEASE n=1\tx=2",                # a tab is not a separator
            None,                            # not text
        ]
        for line in bad:
            with self.subTest(line=line):
                self.assertIsNone(hl.parse_hl1(line))


class HelloTests(unittest.TestCase):
    def test_hello_with_the_token_and_the_server_pid_is_accepted(self):
        sc, _ = make_sidecar(hello=False)
        status, replies = sc.handle_line("HELLO token=%s pid=%d main_tid=7" % (TOKEN, PARENT))
        self.assertEqual((status, replies), ("hello", []))
        self.assertTrue(sc.hello_ok)
        self.assertEqual(sc.main_tid, 7)

    def test_upper_case_token_is_accepted_and_kept_lower_case(self):
        sc, _ = make_sidecar(hello=False, token=TOKEN.upper())
        self.assertEqual(sc.token, TOKEN)
        status, _ = sc.handle_line("HELLO token=%s pid=%d main_tid=7" % (TOKEN.upper(), PARENT))
        self.assertEqual(status, "hello")

    def test_wrong_token_is_refused(self):
        sc, _ = make_sidecar(hello=False)
        status, _ = sc.handle_line("HELLO token=%s pid=%d main_tid=7" % (OTHER_TOKEN, PARENT))
        self.assertEqual(status, "bad_hello")
        self.assertFalse(sc.hello_ok)

    def test_wrong_pid_is_refused(self):
        sc, _ = make_sidecar(hello=False)
        status, _ = sc.handle_line("HELLO token=%s pid=%d main_tid=7" % (TOKEN, PARENT + 1))
        self.assertEqual(status, "bad_hello")

    def test_no_token_on_stdin_refuses_every_hello(self):
        sc, _ = make_sidecar(hello=False, token=None)
        status, _ = sc.handle_line("HELLO token=%s pid=%d main_tid=7" % (TOKEN, PARENT))
        self.assertEqual(status, "bad_hello")

    def test_a_first_line_that_is_not_hello_is_refused(self):
        sc, _ = make_sidecar(hello=False)
        status, _ = sc.handle_line(lease())
        self.assertEqual(status, "bad_hello")
        self.assertFalse(sc.hello_ok)

    def test_set_token_takes_only_128_bits_of_hex(self):
        sc, _ = make_sidecar(hello=False, token=None)
        self.assertFalse(sc.set_token("xyz"))
        self.assertFalse(sc.set_token(TOKEN[:-2]))
        self.assertFalse(sc.set_token(TOKEN + "00"))
        self.assertFalse(sc.set_token(None))
        self.assertIsNone(sc.token)
        self.assertTrue(sc.set_token(TOKEN))

    def test_the_token_is_compared_with_hmac(self):
        # The comparison must not be a plain equality on secrets: the sidecar uses hmac.compare_digest.
        with open(SCRIPT, encoding="utf-8") as handle:
            source = handle.read()
        self.assertIn("hmac.compare_digest(", source)
        self.assertIs(hl.hmac, hmac)

    def test_a_second_hello_is_counted_and_not_answered(self):
        sc, _ = make_sidecar()
        status, replies = sc.handle_line("HELLO token=%s pid=%d main_tid=7" % (TOKEN, PARENT))
        self.assertEqual((status, replies), ("unhandled", []))
        self.assertEqual(sc.counts["extra_hello"], 1)


class LeaseTests(unittest.TestCase):
    def test_a_lease_from_another_thread_is_dropped(self):
        sc, _ = make_sidecar()
        status, _ = sc.handle_line(lease(tid=8))
        self.assertEqual(status, "ok")
        self.assertEqual(sc.counts["bad_lease_tid"], 1)
        self.assertIsNone(sc.lease_at)

    def test_a_lease_with_a_missing_or_bad_field_is_dropped(self):
        sc, _ = make_sidecar()
        for bad in ["LEASE n=1 tid=7 resetwin=0 stopgen=0", "LEASE n=1 tid=7 resetwin=2 stopgen=0 armgen=0",
                    "LEASE n=x tid=7 resetwin=0 stopgen=0 armgen=0", "LEASE n=1 tid=7 resetwin=0 stopgen=-1 armgen=0"]:
            with self.subTest(line=bad):
                sc.handle_line(bad)
        self.assertEqual(sc.counts["bad_lease"], 4)
        self.assertIsNone(sc.lease_at)

    def test_a_lease_is_fresh_for_one_and_a_half_seconds(self):
        sc, clock = make_sidecar()
        clock.now = 10.0
        sc.handle_line(lease())
        clock.now = 11.4
        self.assertTrue(sc.lease_fresh())
        clock.now = 11.5
        self.assertFalse(sc.lease_fresh())

    def test_reset_window_is_honoured_for_sixty_seconds_from_its_first_lease(self):
        sc, clock = make_sidecar()
        clock.now = 0.0
        sc.handle_line(lease(resetwin=1))
        self.assertTrue(sc.reset_window_open())
        clock.now = 59.9
        self.assertTrue(sc.reset_window_open())
        clock.now = 60.0
        self.assertFalse(sc.reset_window_open())
        self.assertEqual(sc.counts["reset_window_capped"], 1)

    def test_repeated_resetwin_leases_do_not_extend_the_window(self):
        sc, clock = make_sidecar()
        for t in (0.0, 30.0, 59.0):
            clock.now = t
            sc.handle_line(lease(resetwin=1))
        clock.now = 60.0
        self.assertFalse(sc.reset_window_open())

    def test_a_capped_window_stays_closed_until_a_resetwin_zero_lease(self):
        sc, clock = make_sidecar()
        clock.now = 0.0
        sc.handle_line(lease(resetwin=1))
        clock.now = 61.0
        sc.handle_line(lease(resetwin=1))
        self.assertFalse(sc.reset_window_open())
        clock.now = 62.0
        sc.handle_line(lease(resetwin=0))
        clock.now = 63.0
        sc.handle_line(lease(resetwin=1))
        self.assertTrue(sc.reset_window_open())
        clock.now = 123.0
        self.assertFalse(sc.reset_window_open())


class BeatConditionTests(unittest.TestCase):
    def test_nothing_beats_in_this_step_because_there_is_no_link(self):
        for mode in hl.MODES:
            with self.subTest(mode=mode):
                sc, clock = make_sidecar(mode=mode)
                sc.armed = True
                sc.handle_line(lease(stopgen=3, armgen=3))
                self.assertIn("no_link", sc.beat_conditions())

    def test_the_beat_would_be_permitted_once_a_link_is_up(self):
        # Step S8b: the link worker sets link_up, and it notes each pass (loop_stale). Every condition holds, so nothing is left failing.
        sc, clock = make_sidecar(mode="plc-bench")
        sc.link_up = True
        sc.armed = True
        sc.note_loop(clock.now)
        sc.handle_line(lease(stopgen=3, armgen=3))
        self.assertEqual(sc.beat_conditions(), [])

    def test_plc_t13_never_beats(self):
        sc, clock = make_sidecar(mode="plc-t13")
        sc.link_up = True
        sc.armed = True
        sc.handle_line(lease(stopgen=3, armgen=3))
        self.assertIn("plc_t13_no_beat", sc.beat_conditions())

    def test_a_stop_since_the_arm_blocks_the_beat_unless_the_window_is_open(self):
        sc, clock = make_sidecar(mode="plc-sim")
        sc.link_up = True
        sc.armed = True
        sc.handle_line(lease(stopgen=8, armgen=7))
        self.assertIn("stop_since_arm", sc.beat_conditions())
        sc.note_loop(clock.now)
        sc.handle_line(lease(stopgen=8, armgen=7, resetwin=1))
        self.assertEqual(sc.beat_conditions(), [])

    def test_a_disarmed_machine_without_a_window_does_not_beat(self):
        sc, clock = make_sidecar(mode="plc-sim")
        sc.link_up = True
        sc.handle_line(lease())
        self.assertIn("disarmed", sc.beat_conditions())

    def test_a_stale_lease_and_a_dead_parent_block_the_beat(self):
        sc, clock = make_sidecar(mode="plc-sim")
        sc.link_up = True
        sc.armed = True
        sc.handle_line(lease())
        clock.advance(2.0)
        self.assertIn("lease_stale", sc.beat_conditions())
        sc.handle_line(lease())
        sc.note_parent_dead()
        self.assertIn("parent_gone", sc.beat_conditions())


class OrphanTests(unittest.TestCase):
    def test_no_hello_within_five_seconds_of_start_is_an_orphan(self):
        sc, clock = make_sidecar(hello=False)
        clock.now = 100.0 + 4.9
        self.assertIsNone(sc.orphan_reason())
        clock.now = 100.0 + 5.0
        self.assertEqual(sc.orphan_reason(), hl.EXIT_NO_HELLO)

    def test_no_lease_for_five_seconds_while_not_armed_is_an_orphan(self):
        sc, clock = make_sidecar()
        clock.now = 100.0 + 4.9
        self.assertIsNone(sc.orphan_reason())
        clock.now = 100.0 + 5.0
        self.assertEqual(sc.orphan_reason(), hl.EXIT_NO_LEASE)

    def test_a_lease_restarts_the_orphan_clock(self):
        sc, clock = make_sidecar()
        clock.now = 104.0
        sc.handle_line(lease())
        clock.now = 108.9
        self.assertIsNone(sc.orphan_reason())
        clock.now = 109.0
        self.assertEqual(sc.orphan_reason(), hl.EXIT_NO_LEASE)

    def test_an_armed_sidecar_is_not_an_orphan_for_lack_of_leases(self):
        sc, clock = make_sidecar()
        sc.armed = True
        clock.now = 1000.0
        self.assertIsNone(sc.orphan_reason())


class GenerationTests(unittest.TestCase):
    def test_a_valid_nudge_moves_the_generation_once(self):
        sc, _ = make_sidecar()
        self.assertTrue(sc.on_nudge(b"STOPPED src=main fire=3"))
        self.assertTrue(sc.on_nudge(b"STOPPED src=door fire=4"))
        self.assertEqual(sc.generation.value, 2)
        self.assertEqual(sc.generation.bumps["nudge"], 2)

    def test_a_bad_nudge_does_not_move_the_generation(self):
        sc, _ = make_sidecar()
        for bad in [b"STOPPED src=other fire=1", b"STOPPED src=main", b"stopped src=main fire=1",
                    b"STOPPED src=main fire=-1", b"LEASE src=main fire=1", b"\xff\xfe", b""]:
            with self.subTest(datagram=bad):
                self.assertFalse(sc.on_nudge(bad))
        self.assertEqual(sc.generation.value, 0)
        self.assertEqual(sc.counts["nudge_bad"], 7)

    def test_the_hl1_stopped_line_moves_the_generation(self):
        sc, _ = make_sidecar()
        status, replies = sc.handle_line("STOPPED gen=8 epoch_seen=12")
        self.assertEqual((status, replies), ("ok", []))
        self.assertEqual(sc.generation.value, 1)
        self.assertEqual(sc.generation.bumps["hl1"], 1)
        self.assertEqual(sc.server_epoch_seen, 12)

    def test_an_incomplete_hl1_stopped_line_does_not_move_it(self):
        sc, _ = make_sidecar()
        status, _ = sc.handle_line("STOPPED gen=8")
        self.assertEqual(status, "malformed")
        self.assertEqual(sc.generation.value, 0)

    def test_an_observed_stop_epoch_advance_moves_it_and_the_first_reading_does_not(self):
        sc, _ = make_sidecar()
        self.assertFalse(sc.observe_stop_epoch(12))
        self.assertFalse(sc.observe_stop_epoch(12))
        self.assertTrue(sc.observe_stop_epoch(13))
        self.assertEqual(sc.generation.value, 1)
        self.assertEqual(sc.generation.bumps["epoch"], 1)

    def test_listeners_see_each_new_value(self):
        gen = hl.StopGeneration()
        seen = []
        gen.add_listener(seen.append)
        gen.bump("a")
        gen.bump("b")
        self.assertEqual(seen, [1, 2])


class OutboxTests(unittest.TestCase):
    def test_the_st_slot_coalesces_and_keeps_the_newest(self):
        box = hl.Outbox()
        for i in range(10000):
            self.assertTrue(box.put_st("ST n=%d" % i))
        self.assertEqual(box.pending(), 1)
        self.assertEqual(box.st_coalesced, 9999)
        self.assertEqual(box.get(0), "ST n=9999")
        self.assertIsNone(box.get(0))

    def test_the_ordered_queue_is_bounded_and_in_order(self):
        box = hl.Outbox(ordered_max=256)
        for i in range(256):
            self.assertTrue(box.put_ordered("RES id=%d" % i))
        self.assertFalse(box.put_ordered("RES id=256"))
        self.assertEqual(box.ordered_refused, 1)
        self.assertEqual([box.get(0) for _ in range(256)], ["RES id=%d" % i for i in range(256)])

    def test_ordered_lines_go_before_the_st_slot(self):
        box = hl.Outbox()
        box.put_st("ST a=1")
        box.put_ordered("RES id=1 st=DONE")
        self.assertEqual(box.get(0), "RES id=1 st=DONE")
        self.assertEqual(box.get(0), "ST a=1")

    def test_a_closed_outbox_refuses_everything(self):
        box = hl.Outbox()
        box.close()
        self.assertFalse(box.put_ordered("RES id=1"))
        self.assertFalse(box.put_st("ST a=1"))
        self.assertTrue(box.closed())

    def test_a_stalled_writer_never_blocks_the_queue(self):
        # The writer holds the socket. The reader never reads. The queue's calls stay plain lock operations: 10000 status
        # lines of about 200 bytes are put and each call returns, while at most one ST line is pending.
        a, b = socket.socketpair()
        try:
            box = hl.Outbox()
            writer = hl.Writer(a, box, lambda why: None)
            writer.start()
            line = "ST age_ms=12 state=" + "x" * 180
            for _ in range(10000):
                box.put_st(line)
            self.assertLessEqual(box.pending(), 1)
            self.assertGreaterEqual(box.st_coalesced, 9000)
            box.close()
            writer.join(0.2)
        finally:
            b.close()
            a.close()

    def test_a_send_to_a_closed_peer_reports_hl1_loss(self):
        # Combined review item 73. The old test used socketpair(), which is an AF_UNIX pair on Linux, where the first send to a closed peer
        # fails at once with EPIPE. On Windows socketpair() is a TCP loopback pair, where the first send after a graceful close succeeds and
        # only a later one fails, so the single line of the old test was written, nothing was reported, and the test waited five seconds and
        # failed. This one uses a real TCP pair on 127.0.0.1 and sends until the error arrives, within a bound.
        a, b = tcp_pair()
        lost = []
        done = threading.Event()

        def on_lost(why):
            lost.append(why)
            done.set()

        box = hl.Outbox()
        writer = hl.Writer(a, box, on_lost)
        writer.start()
        b.close()
        for i in range(400):                       # the first sends may be accepted by the stack; the error follows within a few
            box.put_ordered("RES id=%d st=DONE" % i)
            if done.wait(0.05):
                break
        self.assertTrue(done.is_set(), "no loss was reported after 400 sends to a closed peer")
        self.assertEqual(len(lost), 1)
        box.close()
        writer.join(2.0)
        a.close()


class ParentWatchTests(unittest.TestCase):
    def test_this_process_is_alive(self):
        self.assertTrue(hl.parent_alive(os.getpid()))

    def test_a_reaped_child_is_gone(self):
        self.assertFalse(hl.parent_alive(dead_pid()))

    def test_pid_zero_is_not_a_parent(self):
        self.assertFalse(hl.parent_alive(0))


class PlcLinkLoadTests(unittest.TestCase):
    def test_plc_link_loads_from_its_explicit_path_and_is_registered_first(self):
        module = hl.load_plc_link(PLC_LINK)
        self.assertIs(sys.modules["plc_link"], module)
        self.assertTrue(hasattr(module, "PlcLink"))
        self.assertEqual(os.path.abspath(module.__file__), os.path.abspath(PLC_LINK))

    def test_a_missing_plc_link_raises_and_leaves_nothing_registered(self):
        saved = sys.modules.pop("plc_link", None)
        try:
            with self.assertRaises(Exception):
                hl.load_plc_link(os.path.join(ROOT, "no-such-dir", "plc_link.py"))
            self.assertNotIn("plc_link", sys.modules)
        finally:
            if saved is not None:
                sys.modules["plc_link"] = saved


class CheckEndpointTests(unittest.TestCase):
    def test_plc_sim_needs_a_loopback_host(self):
        self.assertIsNone(hl.check_endpoint("127.0.0.1", 1502, "plc-sim"))
        self.assertIn("loopback", hl.check_endpoint("192.168.2.116", 1502, "plc-sim"))

    def test_bench_takes_a_literal_address_and_a_port_in_range(self):
        self.assertIsNone(hl.check_endpoint("192.168.2.116", 502, "plc-bench"))
        self.assertIn("IPv4", hl.check_endpoint("plc.local", 502, "plc-bench"))
        self.assertIn("port", hl.check_endpoint("192.168.2.116", 0, "plc-bench"))
        self.assertIn("port", hl.check_endpoint("192.168.2.116", 65536, "plc-bench"))


class EndpointArgumentTests(unittest.TestCase):
    """What the command line does with the head board's address, in-process: no sidecar is started and no socket is created
    (combined review item 17)."""
    ARGS = ["--parent-pid", "1", "--port", "1502"]

    def parse(self, host, mode):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            try:
                return hl.parse_args(self.ARGS + ["--host", host, "--mode", mode]), err.getvalue()
            except SystemExit as exc:
                return exc.code, err.getvalue()

    def test_plc_sim_refuses_a_machine_address_with_exit_2(self):
        code, err = self.parse("192.168.2.116", "plc-sim")
        self.assertEqual(code, 2)
        self.assertIn("loopback", err)

    def test_plc_bench_takes_a_machine_address_as_an_argument_and_connects_to_nothing(self):
        args, err = self.parse("192.168.2.116", "plc-bench")
        self.assertEqual(args.host, "192.168.2.116")
        self.assertEqual(args.mode, "plc-bench")
        self.assertEqual(err, "")

    def test_the_arguments_are_checked_before_any_socket_exists(self):
        # parse_args and check_endpoint are plain functions: a socket created while they run would be a defect. Guard the real class with a
        # recorder for the length of the call.
        created = []
        real = socket.socket

        class Recorder(real):
            def __init__(self, *a, **k):
                created.append(a)
                super().__init__(*a, **k)

        socket.socket = Recorder
        try:
            self.parse("192.168.2.116", "plc-sim")
            self.parse("192.168.2.116", "plc-bench")
        finally:
            socket.socket = real
        self.assertEqual(created, [])


class NetGuardTests(unittest.TestCase):
    """The guard itself. These tests never call the real connect: the guard is put on a stand-in class that records what reaches it, so a
    defect in the guard cannot send anything to the address it is meant to protect."""

    class Stand:
        family = socket.AF_INET

        def __init__(self):
            self.reached = []

        def connect(self, address):
            self.reached.append(("connect", address))

        def connect_ex(self, address):
            self.reached.append(("connect_ex", address))
            return 0

        def sendto(self, data, *rest):
            self.reached.append(("sendto", rest[-1]))
            return len(data)

        def sendmsg(self, buffers, ancdata=(), flags=0, address=None):
            self.reached.append(("sendmsg", address))
            return sum(len(b) for b in buffers)

    def setUp(self):
        # Every test here refuses on purpose. The exit check (net_guard.install_exit_check, re-review of fix chain 2 item 14) ends a test
        # process with exit 70 on a refusal that nobody expected, so this class says these ones were: they are made by the test's own
        # thread between setUp and the cleanup.
        expecting = net_guard.expected_refusals()
        expecting.__enter__()
        self.addCleanup(expecting.__exit__, None, None, None)
        class Guarded(self.Stand):
            pass
        net_guard.guard_class(Guarded)
        self.cls = Guarded

    def test_a_machine_address_is_refused_on_connect_connect_ex_sendto_and_sendmsg_before_it_reaches_the_socket(self):
        sock = self.cls()
        for address in ("192.168.2.116", "192.168.1.116", "10.0.0.5", "0.0.0.0", "localhost", "plc.local"):
            with self.assertRaises(net_guard.NonLoopbackAddress, msg=address):
                sock.connect((address, 1502))
            with self.assertRaises(net_guard.NonLoopbackAddress, msg=address):
                sock.connect_ex((address, 1502))
            with self.assertRaises(net_guard.NonLoopbackAddress, msg=address):
                sock.sendto(b"x", (address, 1000))
            with self.assertRaises(net_guard.NonLoopbackAddress, msg=address):
                sock.sendto(b"x", 0, (address, 1000))
            with self.assertRaises(net_guard.NonLoopbackAddress, msg=address):
                sock.sendmsg([b"x"], [], 0, (address, 1000))            # regression review rank 40: sendmsg carries an address too
            with self.assertRaises(net_guard.NonLoopbackAddress, msg=address):
                sock.sendmsg([b"x"], address=(address, 1000))
        self.assertEqual(sock.reached, [])

    def test_loopback_passes_through(self):
        sock = self.cls()
        sock.connect(("127.0.0.1", 1502))
        sock.connect(("127.5.6.7", 1502))
        self.assertEqual(sock.connect_ex(("127.0.0.1", 1502)), 0)
        sock.sendto(b"x", ("127.0.0.1", 9))
        self.assertEqual(sock.sendmsg([b"x", b"yz"], [], 0, ("127.0.0.1", 9)), 3)
        self.assertEqual(sock.sendmsg([b"x"]), 1, "no address: a send on a connected socket, judged when it connected")
        self.assertEqual([r[0] for r in sock.reached], ["connect", "connect", "connect_ex", "sendto", "sendmsg", "sendmsg"])

    def test_the_guard_wraps_exactly_the_four_methods_and_skips_one_a_class_lacks(self):
        self.assertEqual(net_guard.GUARDED, ("connect", "connect_ex", "sendto", "sendmsg"))

        class NoSendmsg:                                          # as socket.socket is on Windows
            family = socket.AF_INET

            def connect(self, address):
                pass

            def connect_ex(self, address):
                return 0

            def sendto(self, data, *rest):
                return 0
        originals = net_guard.guard_class(NoSendmsg)
        self.assertEqual(sorted(originals), ["connect", "connect_ex", "sendto"])
        self.assertFalse(hasattr(NoSendmsg, "sendmsg"))
        with self.assertRaises(net_guard.NonLoopbackAddress):
            NoSendmsg().connect(("192.168.2.116", 1502))

    def test_a_unix_socket_is_not_an_ip_destination(self):
        sock = self.cls()
        sock.family = socket.AF_UNIX if hasattr(socket, "AF_UNIX") else socket.AF_INET
        if sock.family == socket.AF_UNIX:
            sock.connect("/tmp/x.sock")
            self.assertEqual(sock.reached, [("connect", "/tmp/x.sock")])

    def test_the_real_socket_class_is_guarded_in_this_test_process(self):
        self.assertTrue(net_guard.installed())
        wanted = [name for name in net_guard.GUARDED if hasattr(socket.socket, name)]
        self.assertEqual(net_guard.installed_names(), sorted(wanted))
        for name in wanted:
            self.assertEqual(getattr(socket.socket, name).__qualname__, "net_guard." + name, name)
        if hasattr(socket.socket, "sendmsg"):                     # not on Windows; the stand-in tests above run everywhere
            self.assertIn("sendmsg", net_guard.installed_names())
            u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            try:
                with self.assertRaises(net_guard.NonLoopbackAddress):        # TEST-NET-1 again: never routed, and refused before it could be
                    u.sendmsg([b"x"], [], 0, ("192.0.2.1", 9))
            finally:
                u.close()
            self.assertIn(("socket.sendmsg", "192.0.2.1"), net_guard.refused())
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            s.settimeout(0.01)
            # TEST-NET-1 (RFC 5737) is never routed, so even if the guard were absent this could not reach a machine. The guard refuses first.
            with self.assertRaises(net_guard.NonLoopbackAddress):
                s.connect(("192.0.2.1", 1502))
        finally:
            s.close()
        self.assertIn(("socket.connect", "192.0.2.1"), net_guard.refused())

    def test_the_process_starter_refuses_a_non_loopback_host_before_it_starts_anything(self):
        base = SidecarProcessBase("run")
        base.setUp()
        try:
            for host in ("192.168.2.116", "192.168.1.116", "plc.local", ""):
                with self.assertRaises(net_guard.NonLoopbackAddress, msg=host):
                    base.start(host=host, mode="plc-bench")
            self.assertEqual(base.procs, [])
        finally:
            base.tearDown()


# --- the process: the real script, started as the server starts it -----------------------------------------------------

def _read_line(stream, timeout):
    """One line from a pipe, or None on timeout, or b'' at end of file."""
    box = {}

    def work():
        box["line"] = stream.readline()

    thread = threading.Thread(target=work, daemon=True)
    thread.start()
    thread.join(timeout)
    return box.get("line")


def _read_rest(stream, timeout):
    box = {}

    def work():
        box["data"] = stream.read()

    thread = threading.Thread(target=work, daemon=True)
    thread.start()
    thread.join(timeout)
    return box.get("data")


class SidecarProcessBase(unittest.TestCase):
    """The real sidecar script, started as the server starts it. This class holds the helpers only; its subclasses hold the tests, so that
    a second test module can reuse the helpers without running these tests again."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = self._tmp.name
        self.logdir = os.path.join(self.tmp, "logs")
        self.procs = []

    def tearDown(self):
        for proc in self.procs:
            if proc.poll() is None:
                proc.kill()
            proc.wait(timeout=5)
            for stream in (proc.stdin, proc.stdout, proc.stderr):
                try:
                    stream.close()
                except OSError:
                    pass
        self._tmp.cleanup()

    def start(self, parent_pid=None, mode="plc-sim", host="127.0.0.1", cwd=None, token=TOKEN, port=1502, abort_hold_ms=None):
        # Combined review item 17: no test starts the sidecar against a non-loopback address. Its link worker connects to --host as soon as it
        # is ready, and on the machine PC that would be a SYN to the live vendor head board. A subprocess cannot be guarded from here, so
        # the refusal comes before it starts. The argument checks that refuse such an address are tested in-process (parse_args).
        net_guard.require_loopback(host, "SidecarProcessBase.start --host")
        argv = [sys.executable, "-I", SCRIPT, "--parent-pid", str(os.getpid() if parent_pid is None else parent_pid),
                "--host", host, "--port", str(port), "--mode", mode, "--log-dir", self.logdir]
        if abort_hold_ms is not None:
            argv += ["--abort-hold-ms", str(abort_hold_ms)]
        proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                cwd=cwd or self.tmp)
        self.procs.append(proc)
        if token is not None:
            proc.stdin.write((token + "\n").encode("ascii"))
            proc.stdin.flush()
        return proc

    def ready(self, proc):
        line = _read_line(proc.stdout, 5.0)
        self.assertIsNotNone(line, "no READY line within 5 s")
        text = line.decode("ascii").rstrip("\n")
        self.assertTrue(text.startswith("HL1 READY port="), text)
        parts = dict(item.split("=", 1) for item in text.split(" ")[2:])
        return int(parts["port"]), int(parts["nudge"])

    def wait_exit(self, proc, timeout):
        try:
            return proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            return None

    def log_text(self):
        path = os.path.join(self.logdir, hl.LOG_NAME)
        with open(path, encoding="utf-8") as handle:
            return handle.read()

    def wait_for_log(self, text, timeout=5.0):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if text in self.log_text():
                return True
            time.sleep(0.05)
        return False

    def connect(self, port):
        sock = socket.create_connection(("127.0.0.1", port), timeout=5.0)
        self.addCleanup(sock.close)
        return sock

    @staticmethod
    def read_lines(sock, count):
        """`count` lines, read a byte at a time, so that no byte after the last line returned is taken from the socket. Two
        lines can arrive in one segment (the RESTART line of step S9b arrives with LINK), and the second must not be lost."""
        out = []
        for _ in range(count):
            raw = b""
            while True:
                ch = sock.recv(1)
                if not ch:
                    return out
                if ch == b"\n":
                    break
                raw += ch
            out.append(raw.decode("ascii"))
        return out


class SidecarProcessTests(SidecarProcessBase):
    def test_ready_is_printed_then_stdout_is_closed_and_output_goes_to_the_log(self):
        proc = self.start()
        port, nudge = self.ready(proc)
        self.assertGreater(port, 0)
        self.assertGreater(nudge, 0)
        rest = _read_rest(proc.stdout, 3.0)
        self.assertEqual(rest, b"", "stdout must be at end of file after READY")
        self.assertIsNone(proc.poll(), "the sidecar must still be running after READY")
        self.assertTrue(self.wait_for_log("HL1 READY port=%d nudge=%d" % (port, nudge)))
        self.assertIn("plc_link loaded from", self.log_text())
        proc.stdin.close()
        self.assertEqual(self.wait_exit(proc, 5.0), hl.EXIT_PARENT_GONE)

    def test_the_absolute_path_start_ignores_a_decoy_plc_link_in_the_working_folder(self):
        decoy_dir = os.path.join(self.tmp, "decoy")
        os.makedirs(decoy_dir)
        with open(os.path.join(decoy_dir, "plc_link.py"), "w", encoding="utf-8") as handle:
            handle.write("raise SystemExit(99)\n")
        proc = self.start(cwd=decoy_dir)
        self.ready(proc)
        self.assertTrue(self.wait_for_log("plc_link loaded from %s" % PLC_LINK))
        proc.stdin.close()
        self.assertEqual(self.wait_exit(proc, 5.0), hl.EXIT_PARENT_GONE)

    def test_a_connection_with_the_wrong_token_is_closed_and_the_right_one_is_served(self):
        proc = self.start()
        port, _ = self.ready(proc)
        bad = self.connect(port)
        bad.sendall(("HELLO token=%s pid=%d main_tid=7\n" % (OTHER_TOKEN, os.getpid())).encode("ascii"))
        self.assertEqual(bad.recv(64), b"", "a wrong HELLO must be closed")
        bad.close()
        good = self.connect(port)
        good.sendall(("HELLO token=%s pid=%d main_tid=7\n" % (TOKEN, os.getpid())).encode("ascii"))
        good.sendall(b"REQ id=5 op=MOVE_ABS ax=2 tgt=0 spd=1000 acc=20000 want=Z\n")
        # Step S9: REQ is answered by the link. This sidecar has a link with no PLC behind it, so it is down and refuses
        # the write as link_down, not as not_wired (the S7 and S8 placeholder).
        self.assertEqual(self.read_lines(good, 2), ["SUBMITTED id=5", "RES id=5 st=REFUSED why=link_down"])
        proc.stdin.close()
        self.assertEqual(self.wait_exit(proc, 5.0), hl.EXIT_PARENT_GONE)
        good.close()

    def test_the_no_link_reply_and_a_bye_that_exits_zero(self):
        # Steps S8b and S10: CFG is handled; with no PLC behind the sidecar, a good CFG is refused as write_failed.
        proc = self.start()
        port, _ = self.ready(proc)
        sock = self.connect(port)
        sock.sendall(("HELLO token=%s pid=%d main_tid=7\n" % (TOKEN, os.getpid())).encode("ascii"))
        sock.sendall(b"TOK id=3 want=G\nCFG id=4 wdog=500 vpol=0 zlo=-4200 zspd=1000 zacc=20000 rspd=1000 racc=20000\n")
        # Step S10: TOK is answered by the arbiter. With no link up the grant is refused as no_link (not as not_wired, which is gone).
        self.assertEqual(self.read_lines(sock, 2), ["DENY id=3 why=no_link",
                                                     "RES id=4 st=REFUSED why=write_failed"])
        sock.sendall(b"BYE\n")
        self.assertEqual(self.wait_exit(proc, 5.0), hl.EXIT_BYE)
        sock.close()
        self.assertIn("exit 0:", self.log_text())

    def test_the_abort_hold_argument_reaches_the_process(self):
        proc = self.start(abort_hold_ms=1500)
        self.ready(proc)
        self.assertTrue(self.wait_for_log("abort hold 1500 ms"), self.log_text())

    def test_with_a_plc_behind_it_the_sidecar_says_link_up_sends_st_and_byes_cleanly(self):
        # Step S8b, end to end: the sidecar's main() builds the HeadLink, the link worker connects #1 and #2 to a mock PLC on loopback,
        # and BYE sends DISARM through the queued writer before the exit.
        M = importlib.import_module("mock_plc")
        plc = M.MockPlc(clock=M.RealClock(), scan_ms=2)
        self.addCleanup(plc.close)
        port_plc = plc.serve()
        proc = self.start(port=port_plc)
        port, _ = self.ready(proc)
        sock = self.connect(port)
        sock.sendall(("HELLO token=%s pid=%d main_tid=7\n" % (TOKEN, os.getpid())).encode("ascii"))
        lines = []
        deadline = time.monotonic() + 8.0
        while time.monotonic() < deadline and not any(x.startswith("ST ") for x in lines):
            lines += self.read_lines(sock, 1)
        self.assertIn("LINK st=up", lines)
        st = [x for x in lines if x.startswith("ST ")]
        self.assertTrue(st, lines)
        verb, fields = hl.parse_hl1(st[0])
        self.assertEqual(verb, "ST")
        self.assertEqual(fields["link"], "up")
        self.assertIn(fields["state"], ("IDLE", "ARMED", "STOP_LATCHED", "WDOG_TRIPPED", "FAULT"))
        sock.sendall(b"BYE\n")
        self.assertEqual(self.wait_exit(proc, 8.0), hl.EXIT_BYE)
        sock.close()
        self.assertIn("BYE: DISARM", self.log_text())
        self.assertIn("exit 0:", self.log_text())

    def test_leases_the_nudge_and_the_hl1_stopped_line_move_the_generation(self):
        proc = self.start()
        port, nudge = self.ready(proc)
        sock = self.connect(port)
        sock.sendall(("HELLO token=%s pid=%d main_tid=7\n" % (TOKEN, os.getpid())).encode("ascii"))
        sock.sendall(b"LEASE n=1 tid=8 resetwin=0 stopgen=0 armgen=0\n")
        sock.sendall(b"LEASE n=2 tid=7 resetwin=0 stopgen=0 armgen=0\n")
        udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            udp.sendto(b"STOPPED src=main fire=1", ("127.0.0.1", nudge))
        finally:
            udp.close()
        self.assertTrue(self.wait_for_log("stop generation 1 (nudge)"))
        sock.sendall(b"STOPPED gen=8 epoch_seen=12\n")
        self.assertTrue(self.wait_for_log("stop generation 2 (hl1)"))
        sock.sendall(b"BYE\n")
        self.assertEqual(self.wait_exit(proc, 5.0), hl.EXIT_BYE)
        sock.close()
        text = self.log_text()
        self.assertIn("stop_gen=2", text)
        self.assertIn("bad_lease_tid=1", text)
        self.assertIn("lease=1", text)

    def test_the_server_closing_the_connection_is_hl1_loss_and_exits_17(self):
        proc = self.start()
        port, _ = self.ready(proc)
        sock = self.connect(port)
        sock.sendall(("HELLO token=%s pid=%d main_tid=7\n" % (TOKEN, os.getpid())).encode("ascii"))
        sock.close()
        self.assertEqual(self.wait_exit(proc, 5.0), hl.EXIT_HL1_LOST)

    def test_stdin_end_of_file_means_the_parent_is_gone(self):
        proc = self.start()
        self.ready(proc)
        proc.stdin.close()
        self.assertEqual(self.wait_exit(proc, 5.0), hl.EXIT_PARENT_GONE)

    def test_a_dead_parent_pid_exits_the_sidecar(self):
        proc = self.start(parent_pid=dead_pid())
        self.ready(proc)
        self.assertEqual(self.wait_exit(proc, 5.0), hl.EXIT_PARENT_GONE)

    def test_no_hello_within_five_seconds_is_an_orphan_exit(self):
        proc = self.start()
        self.ready(proc)
        self.assertEqual(self.wait_exit(proc, 8.0), hl.EXIT_NO_HELLO)

    def test_no_lease_while_not_armed_is_an_orphan_exit(self):
        proc = self.start()
        port, _ = self.ready(proc)
        sock = self.connect(port)
        sock.sendall(("HELLO token=%s pid=%d main_tid=7\n" % (TOKEN, os.getpid())).encode("ascii"))
        self.assertEqual(self.wait_exit(proc, 8.0), hl.EXIT_NO_LEASE)
        sock.close()

    def test_a_mode_outside_the_three_is_refused_before_ready(self):
        proc = self.start(mode="plc-machine")
        self.assertEqual(self.wait_exit(proc, 5.0), 2)
        self.assertEqual(proc.stdout.read(), b"")

    # Combined review item 17: the old test_plc_sim_refuses_a_machine_address_and_bench_takes_it started the real script in plc-bench mode
    # with --host 192.168.2.116. The link worker connected to that address once the sidecar was ready, which on the machine PC is the live
    # vendor head board. It is gone. The same two facts are pinned in-process by EndpointArgumentTests, where no socket is ever created.


# ---------------------------------------------------------------------------------------------------------------------
# Step S8b: the sidecar's two PLC connections. The PLC is the mock on loopback, with the real clock; the sidecar's clock is
# the real one too, so the leases here are real. Nothing leaves loopback, and nothing is written to a PLC but the mock.
# ---------------------------------------------------------------------------------------------------------------------
PLC_HOST = "127.0.0.1"


class _RefusedChannel:
    """What a dead PLC gives: every connection is refused."""
    def connect(self, timeout_s):
        raise ConnectionRefusedError("test: the PLC refuses the connection")

    def close(self):
        pass


class _Switch:
    """A channel factory that can be made to refuse connections, so that the link can be taken down and brought back."""
    def __init__(self, real):
        self.real = real
        self.down = False

    def __call__(self):
        return _RefusedChannel() if self.down else self.real()


def make_link(plc_mod, port, sc):
    """A HeadLink to 127.0.0.1:port, built as build_head_link builds it, but with switchable channels. Nothing is connected yet."""
    HeadLink = hl.head_link_class(plc_mod)
    sw_main = _Switch(lambda: plc_mod.SocketChannel(PLC_HOST, port))
    sw_hb = _Switch(lambda: plc_mod.SocketChannel(PLC_HOST, port))
    main = plc_mod.ModbusTcpTransport(PLC_HOST, port, unit=1, offset=0, connect_timeout=0.5, request_timeout=0.5,
                                      channel_factory=sw_main, label="main")
    hb = plc_mod.ModbusTcpTransport(PLC_HOST, port, unit=1, offset=0, connect_timeout=0.5, request_timeout=0.5,
                                    channel_factory=sw_hb, label="hb")
    link = HeadLink(main, hb, sc)
    link.switches = (sw_main, sw_hb)
    return link


def drain(outbox):
    out = []
    while True:
        line = outbox.get(0.0)
        if line is None:
            return out
        out.append(line)


class HeadLinkCase(unittest.TestCase):
    """A sidecar with its token and HELLO done, an outbox in place of a server, and a mock PLC served on loopback when a test asks."""

    def setUp(self):
        self.M = importlib.import_module("mock_plc")
        self.plc_mod = hl.load_plc_link()
        self.sc = hl.Sidecar("plc-sim", PARENT, clock=time.monotonic)
        self.assertTrue(self.sc.set_token(TOKEN))
        status, _ = self.sc.handle_line("HELLO token=%s pid=%d main_tid=7" % (TOKEN, PARENT))
        self.assertEqual(status, "hello")
        self.sc.outbox = hl.Outbox()
        self.plc = None
        self.port = None

    def serve_plc(self, regmap=None):
        kw = {"clock": self.M.RealClock(), "scan_ms": 2}
        if regmap is not None:
            kw["regmap"] = regmap
        self.plc = self.M.MockPlc(**kw)
        self.addCleanup(self.plc.close)
        self.port = self.plc.serve()

    def link(self, port=None):
        link = make_link(self.plc_mod, self.port if port is None else port, self.sc)
        self.addCleanup(link.close)
        return link

    def lease_now(self, **kw):
        return self.sc.handle_line(lease(**kw))


class LinkConnectionTests(HeadLinkCase):
    def test_open_connects_main_then_the_contract_check_then_hb(self):
        self.serve_plc()
        link = self.link()
        self.assertEqual(link.open(), "")
        self.assertTrue(link._main.is_open)
        self.assertTrue(link._hb_tr.is_open)

    def test_a_contract_mismatch_is_refused_and_hb_is_never_connected(self):
        # The mock reports the LAYOUT_ID register's default, so the mock's copy of the map carries a different one.
        rm = copy.deepcopy(self.plc_mod.load_regmap())
        rm["contract"]["layout_id"] = rm["contract"]["layout_id"] ^ 0x1
        for reg in rm["registers"]:
            if reg["name"] == "LAYOUT_ID":
                reg["default"] = reg["default"] ^ 0x1
        self.serve_plc(regmap=rm)
        link = self.link()
        reason = link.open()
        self.assertTrue(reason.startswith("contract:"), reason)
        self.assertFalse(link._hb_tr.is_open)
        self.sc.note_loop(time.monotonic())
        self.lease_now(stopgen=0, armgen=0, resetwin=1)
        self.assertFalse(link.beat_pass())
        self.assertEqual(link.heartbeat.beats_ok, 0)

    def test_the_first_pass_says_link_up_and_the_next_sends_st(self):
        self.serve_plc()
        link = self.link()
        self.assertEqual(link.link_step(), "up")
        first = drain(self.sc.outbox)                   # the first link-up classifies the SEQ (section 2.3, step S9b)
        self.assertRegex(first[0], r"^RESTART boot=[0-9]+ lost=0 lost_outcome=consumed ack=NONE$")
        self.assertEqual(first[1:], ["LINK st=up"])
        self.assertEqual(link.link_step(), "up")
        lines = drain(self.sc.outbox)
        self.assertEqual(len(lines), 1, lines)
        verb, fields = hl.parse_hl1(lines[0])
        self.assertEqual(verb, "ST")
        for key in ("age_ms", "epoch", "boot", "fault", "fcode", "state", "cause", "link", "contract", "ack_seq", "hb_age",
                    "wdog", "busy", "valve_cmd", "valve_state", "valve_policy"):
            self.assertIn(key, fields)
        self.assertRegex(fields["age_ms"], r"^[0-9]+$")       # the real age of the STATUS (combined review item 11), not a constant 0
        self.assertLess(int(fields["age_ms"]), 300)
        self.assertEqual(fields["link"], "up")
        self.assertEqual(fields["contract"], "ok")
        self.assertIn(fields["state"], ("IDLE", "ARMED", "STOP_LATCHED", "WDOG_TRIPPED", "FAULT"))
        self.assertTrue(self.sc.link_up)

    def test_three_missed_polls_take_the_link_down_and_say_so_then_it_comes_back(self):
        self.serve_plc()
        link = self.link()
        link.link_step()
        drain(self.sc.outbox)
        link._main.close()
        for sw in link.switches:
            sw.down = True
        misses = link.T.link_lost_after_missed_polls          # 3 in the regmap
        for _ in range(misses - 1):
            link.link_step()
        self.assertEqual(link.hl_state, "up")                 # one miss short of the limit is not yet down
        link.link_step()
        self.assertEqual(link.hl_state, "down")
        self.assertIn("LINK st=down", drain(self.sc.outbox))
        self.assertFalse(self.sc.link_up)
        self.assertIn("no_link", self.sc.beat_conditions())
        for sw in link.switches:
            sw.down = False
        link._next_try = None                                 # the backoff is not what this test is about
        self.assertEqual(link.link_step(), "up")
        self.assertIn("LINK st=up", drain(self.sc.outbox))


class BeatTests(HeadLinkCase):
    def test_no_beat_before_the_link_is_up(self):
        self.serve_plc()
        link = self.link()
        self.sc.note_loop(time.monotonic())
        self.lease_now(stopgen=0, armgen=0, resetwin=1)
        self.assertFalse(link.beat_pass())
        self.assertEqual(link.heartbeat.beats_ok, 0)

    def test_the_beat_is_written_while_the_window_is_open_and_stops_when_it_closes(self):
        self.serve_plc()
        link = self.link()
        self.assertEqual(link.open(), "")
        self.sc.set_link(True, armed=False)
        self.sc.note_loop(time.monotonic())
        self.lease_now(n=1, stopgen=0, armgen=0, resetwin=1)
        self.assertTrue(link.beat_pass())
        self.assertEqual(link.heartbeat.beats_ok, 1)
        self.lease_now(n=2, stopgen=0, armgen=0, resetwin=0)
        self.assertIn("disarmed", self.sc.beat_conditions())
        self.assertFalse(link.beat_pass())
        self.assertEqual(link.heartbeat.beats_ok, 1)

    def test_a_stale_link_loop_stops_the_beat(self):
        self.serve_plc()
        link = self.link()
        self.assertEqual(link.open(), "")
        self.sc.set_link(True, armed=True)
        self.sc.note_loop(time.monotonic() - 1.0)
        self.lease_now(n=1, stopgen=0, armgen=0)
        self.assertIn("loop_stale", self.sc.beat_conditions())
        self.assertFalse(link.beat_pass())


class StopAckTests(HeadLinkCase):
    def test_stopack_is_kept_newest_first_and_malformed_is_dropped(self):
        link = self.link(port=1)
        self.assertEqual(self.sc.handle_line("STOPACK fire=5 epoch=2"), ("ok", []))
        self.assertEqual((self.sc.stopack["fire"], self.sc.stopack["epoch"], self.sc.stopack["order"]), (5, 2, 1))
        self.sc.handle_line("STOPACK fire=6 epoch=3")
        self.assertEqual((self.sc.stopack["fire"], self.sc.stopack["order"]), (6, 2))
        self.assertEqual(self.sc.handle_line("STOPACK fire=x epoch=1"), ("malformed", []))
        self.assertEqual(self.sc.stopack["fire"], 6)
        self.assertIsNotNone(link)

    def test_send_stop_acknowledges_once_for_a_latched_status_with_the_same_epoch(self):
        link = self.link(port=1)
        self.sc.note_status(2, True, self.sc._clock())
        self.sc.handle_line("STOPACK fire=5 epoch=2")
        before = self.sc.generation.value
        first = link.send_stop()
        self.assertEqual(first.verdict, self.plc_mod.ACKNOWLEDGED, first.detail)
        self.assertEqual(self.sc.generation.value, before + 1)
        self.assertEqual(link._stop_gen, self.sc.generation.value)
        second = link.send_stop()
        self.assertEqual(second.verdict, self.plc_mod.NOT_SENT)
        self.assertEqual(self.sc.generation.value, before + 2)

    def test_send_stop_refuses_a_stale_epoch_an_unlatched_status_a_stale_status_and_no_stopack(self):
        link = self.link(port=1)
        self.assertEqual(link.send_stop().verdict, self.plc_mod.NOT_SENT)               # no STOPACK at all
        self.sc.handle_line("STOPACK fire=5 epoch=2")
        self.sc.note_status(3, True, self.sc._clock())
        self.assertEqual(link.send_stop().verdict, self.plc_mod.NOT_SENT)               # epoch differs
        self.sc.handle_line("STOPACK fire=6 epoch=3")
        self.sc.note_status(3, False, self.sc._clock())
        self.assertEqual(link.send_stop().verdict, self.plc_mod.NOT_SENT)               # not STOP_LATCHED
        self.sc.note_status(3, True, self.sc._clock() - 5.0)
        self.assertEqual(link.send_stop().verdict, self.plc_mod.NOT_SENT)               # the status is not fresh

    def test_send_stop_refuses_a_stopack_that_came_before_the_unresolved_command(self):
        link = self.link(port=1)
        self.sc.handle_line("STOPACK fire=5 epoch=2")
        self.sc.note_status(2, True, self.sc._clock())
        link._unresolved_mark = self.sc.stopack_count                                  # the STOPACK was received before this
        report = link.send_stop()
        self.assertEqual(report.verdict, self.plc_mod.NOT_SENT)
        self.assertIn("before the unresolved command", report.detail)


class GenerationMirrorTests(HeadLinkCase):
    def test_a_generation_bump_sets_the_link_stop_generation_and_drops_its_queued_jobs(self):
        link = self.link(port=1)
        ticket = link.queue.submit("NOP", label="queued before the stop")
        self.assertEqual(self.sc.generation.bump("nudge"), 1)
        self.assertEqual(link._stop_gen, 1)
        self.assertEqual(ticket.future.result(timeout=2.0).outcome, "DROPPED")

    def test_the_nudge_the_hl1_stopped_line_and_an_epoch_advance_each_move_the_mirror(self):
        link = self.link(port=1)
        self.assertTrue(self.sc.on_nudge(b"STOPPED src=main fire=1"))
        self.assertEqual(self.sc.handle_line("STOPPED gen=1 epoch_seen=0"), ("ok", []))
        self.assertFalse(self.sc.observe_stop_epoch(0))                                 # the first reading is the baseline
        self.assertTrue(self.sc.observe_stop_epoch(1))
        self.assertEqual(self.sc.generation.value, 3)
        self.assertEqual(link._stop_gen, 3)


class CfgTests(HeadLinkCase):
    GOOD = "CFG id=7 wdog=500 vpol=0 zlo=-4200 zspd=1000 zacc=20000 rspd=1000 racc=20000"

    def test_parse_cfg_takes_the_seven_words_and_refuses_the_rest(self):
        cfg = hl.parse_cfg(hl.parse_hl1(self.GOOD)[1])
        self.assertEqual(cfg, {"wdog_ms": 500, "valve_policy": 0, "z_limit_lo": -4200, "z_max_speed": 1000,
                               "z_max_accel": 20000, "r_max_speed": 1000, "r_max_accel": 20000})
        for bad in ("CFG id=7 wdog=500 vpol=0", "CFG id=7 wdog=500 vpol=2 zlo=-1 zspd=1 zacc=1 rspd=1 racc=1",
                    "CFG id=7 wdog=0 vpol=0 zlo=-1 zspd=1 zacc=1 rspd=1 racc=1", "CFG id=7 wdog=5 vpol=0 zlo=5 zspd=1 zacc=1 rspd=1 racc=1",
                    "CFG id=7 wdog=5 vpol=0 zlo=-1 zspd=-1 zacc=1 rspd=1 racc=1", "CFG id=7 wdog=x vpol=0 zlo=-1 zspd=1 zacc=1 rspd=1 racc=1"):
            with self.subTest(line=bad):
                self.assertIsNone(hl.parse_cfg(hl.parse_hl1(bad)[1]))

    def test_a_cfg_missing_a_word_is_refused_as_bad_cfg(self):
        self.assertEqual(self.sc.handle_line("CFG id=7 wdog=500 vpol=0"), ("ok", ["RES id=7 st=REFUSED why=bad_cfg"]))
        self.assertEqual(self.sc.counts["cfg_bad"], 1)

    def test_a_good_cfg_with_no_link_is_refused_as_write_failed(self):
        self.assertEqual(self.sc.handle_line(self.GOOD), ("ok", ["RES id=7 st=REFUSED why=write_failed"]))

    def test_a_good_cfg_with_the_link_down_is_refused_at_once(self):
        self.link(port=1)
        self.assertEqual(self.sc.handle_line(self.GOOD), ("ok", []))
        self.assertEqual(drain(self.sc.outbox), ["RES id=7 st=REFUSED why=write_failed"])

    def test_a_queued_cfg_is_dropped_by_a_stop_before_the_link_writes_it(self):
        link = self.link(port=1)
        link.hl_state = "up"
        self.assertEqual(self.sc.handle_line(self.GOOD), ("ok", []))
        self.sc.generation.bump("nudge")
        link._run_cfg_jobs()
        self.assertEqual(drain(self.sc.outbox), ["RES id=7 st=DROPPED why=stop"])

    def test_a_cfg_written_through_the_link_is_answered_done(self):
        self.serve_plc()
        link = self.link()
        self.assertEqual(link.link_step(), "up")
        drain(self.sc.outbox)
        self.assertEqual(self.sc.handle_line(self.GOOD), ("ok", []))
        link.link_step()
        self.assertIn("RES id=7 st=DONE", drain(self.sc.outbox))
        self.assertEqual(self.sc.counts["cfg_done"], 1)


class ParentDeathAndByeTests(HeadLinkCase):
    def test_parent_death_writes_stop_req_once_and_only_while_the_plc_is_armed(self):
        self.serve_plc()
        link = self.link()
        self.assertEqual(link.open(), "")
        self.sc.set_link(True, armed=False)
        self.assertEqual(link.parent_death_stop(), "not armed: nothing written")
        self.sc.set_link(True, armed=True)
        self.assertEqual(link.parent_death_stop(), "STOP_REQ written")
        deadline = time.monotonic() + 3.0
        count = 0
        while time.monotonic() < deadline and count < 1:
            poll = link.poll()
            if poll.status is not None:
                count = poll.status.stop_req_count
            time.sleep(0.02)
        self.assertEqual(count, 1)
        self.assertEqual(self.sc.counts["parent_stop_req"], 1)

    def test_a_failed_parent_death_write_is_reported_and_not_retried(self):
        link = self.link(port=1)
        self.sc.set_link(True, armed=True)
        result = link.parent_death_stop()
        self.assertTrue(result.startswith("failed:"), result)
        self.assertEqual(self.sc.counts["parent_stop_req"], 0)

    def test_bye_disarm_is_waited_for_at_most_the_bye_bound(self):
        self.serve_plc()
        link = self.link()
        self.assertEqual(link.open(), "")
        link.queue.start()
        self.addCleanup(link.queue.stop)
        started = time.monotonic()
        result = link.bye_disarm()
        self.assertTrue(result.startswith("DISARM"), result)
        self.assertLess(time.monotonic() - started, hl.BYE_FLUSH_S + 1.5)

    def test_bye_disarm_with_no_writer_running_is_not_confirmed_within_the_bound(self):
        link = self.link(port=1)
        started = time.monotonic()
        result = link.bye_disarm()
        self.assertEqual(result, "DISARM not confirmed: TimeoutError")
        self.assertLess(time.monotonic() - started, hl.BYE_FLUSH_S + 1.5)


class UnresolvedAndRestartTests(HeadLinkCase):
    def test_unresolved_and_restart_lines_are_written_when_they_change(self):
        self.serve_plc()
        link = self.link()
        link.link_step()
        drain(self.sc.outbox)
        link._unresolved = types.SimpleNamespace(seq=5, name="MOVE_ABS")
        link.link_step()
        self.assertIn("UNRESOLVED seq=5 op=MOVE_ABS id=none", drain(self.sc.outbox))
        link._unresolved = None
        link.link_step()
        self.assertIn("UNRESOLVED seq=none", drain(self.sc.outbox))
        link.restart_count += 1
        link.link_step()
        self.assertTrue(any(x.startswith("RESTART boot=") for x in drain(self.sc.outbox)))


class FirstLinkClassificationTests(HeadLinkCase):
    """Step S9b, docs/HEAD-BACKEND.md section 2.3: the first link-up of a process reads MB_OPCODE through MB_SEQ once and compares
    MB_SEQ with the ACK_SEQ that open() has read. Equal: consumed. One ahead: written and not consumed, refused for the process."""

    def connect(self, link):
        self.assertEqual(link.link_step(), "up")
        return drain(self.sc.outbox)

    def serve_seeded(self, seed, frozen=False):
        """A mock PLC whose mailbox holds what `seed` puts there when the link connects. The mock's first scan clears every
        host-owned word (its first-scan rule), so the first scan is run here, once, before the seed and before the scan thread
        starts. Then the seed stands. A frozen mock is one that does not scan, so the seed is not consumed."""
        self.plc = self.M.MockPlc(clock=self.M.RealClock(), scan_ms=2)
        self.addCleanup(self.plc.close)
        self.plc.fire(self.plc._next_end_us)            # the scan that is due, run on this thread; start() comes later
        seed(self.plc)
        if frozen:
            self.plc.freeze()
        self.port = self.plc.serve()

    def test_consumed_reports_the_lost_seq_with_the_ack_name(self):
        self.serve_seeded(lambda plc: plc.force_ack_seq(7))     # ACK_SEQ 7 and MB_SEQ 7: the last SEQ was consumed
        lines = self.connect(self.link())
        self.assertRegex(lines[0], r"^RESTART boot=[0-9]+ lost=7 lost_outcome=consumed ack=NONE$")
        self.assertEqual(lines[1], "LINK st=up")
        self.assertFalse(any(x.startswith("UNRESOLVED") for x in lines))

    def test_written_not_consumed_is_reported_and_refused_for_the_process(self):
        def seed(plc):
            plc.put(plc.C.A.MB_OPCODE, plc.C.OP["MOVE_REL"])
            plc.put(plc.C.A.MB_SEQ, 1)                  # ACK_SEQ is 0, so MB_SEQ is one ahead of it
        self.serve_seeded(seed, frozen=True)           # no scan: the SEQ stays written and unconsumed
        C = self.plc.C
        link = self.link()
        lines = self.connect(link)
        self.assertEqual(lines[0], "UNRESOLVED seq=1 op=MOVE_REL id=none")
        self.assertRegex(lines[1], r"^RESTART boot=[0-9]+ lost=1 lost_outcome=written_not_consumed$")
        self.assertEqual(link._lost_seq, (1, "MOVE_REL"))
        res = link.send_command("DISARM")               # every mailbox command of this process, not only REQ
        self.assertEqual(res.outcome, "REFUSED")
        self.assertIn("unresolved: SEQ 1 (MOVE_REL)", res.reason)
        self.assertEqual(self.plc.ack_seq, 0)           # nothing was written

    def test_any_other_difference_classifies_nothing(self):
        def seed(plc):
            plc.force_ack_seq(7)
            plc.put(plc.C.A.MB_SEQ, 9)                  # two ahead of ACK_SEQ: neither consumed nor one unconfirmed
        self.serve_seeded(seed)
        link = self.link()
        self.assertEqual(self.connect(link), ["LINK st=up"])
        self.assertIsNone(link._lost_seq)
        self.assertTrue(link._restart_classified)

    def test_the_classification_runs_once_per_process(self):
        self.serve_seeded(lambda plc: plc.force_ack_seq(7))
        link = self.link()
        self.connect(link)
        link._go_down(time.monotonic(), "down", "test")
        link._next_try = None
        self.assertEqual(link.link_step(), "up")
        lines = drain(self.sc.outbox)
        self.assertIn("LINK st=up", lines)
        self.assertFalse(any(x.startswith("RESTART") for x in lines), lines)

    def test_a_failed_read_leaves_the_link_down_and_the_next_attempt_classifies(self):
        self.serve_seeded(lambda plc: plc.force_ack_seq(7))
        link = self.link()
        C = self.plc.C
        real_read = link._main.read_words
        failed = []

        def flaky_read(d_addr, count):
            if d_addr == C.A.MB_OPCODE and not failed:
                failed.append(d_addr)
                raise self.plc_mod.TransportError("injected read failure")
            return real_read(d_addr, count)

        link._main.read_words = flaky_read
        self.assertEqual(link.link_step(), "down")      # fail closed: no LINK up, no RESTART
        self.assertFalse(any(x.startswith("RESTART") for x in drain(self.sc.outbox)))
        link._next_try = None
        self.assertEqual(link.link_step(), "up")
        lines = drain(self.sc.outbox)
        self.assertRegex(lines[0], r"^RESTART boot=[0-9]+ lost=7 lost_outcome=consumed ack=NONE$")


class AbortHoldSettingTests(unittest.TestCase):
    """Step S9b: plc.abort_hold_ms reaches the sidecar as an instance value, from the command line. The default is 5000 ms."""

    def test_the_default_is_5000_ms(self):
        self.assertEqual(hl.ABORT_HOLD_DEFAULT_MS, 5000)
        self.assertEqual(hl.Sidecar("plc-sim", PARENT, clock=FakeClock()).abort_hold_s, 5.0)

    def test_a_configured_value_is_the_hold_after_an_epoch_advance(self):
        clock = FakeClock()
        sc = hl.Sidecar("plc-sim", PARENT, clock=clock, abort_hold_ms=1500)
        self.assertEqual(sc.abort_hold_s, 1.5)
        sc.observe_stop_epoch(1)
        sc.observe_stop_epoch(2)
        clock.advance(1.4)
        self.assertTrue(sc.abort_hold_active())
        clock.advance(0.2)
        self.assertFalse(sc.abort_hold_active())

    def test_the_argument_is_read_and_a_value_out_of_range_is_refused(self):
        base = ["--parent-pid", str(PARENT), "--host", "127.0.0.1", "--port", "1502", "--mode", "plc-sim"]
        self.assertEqual(hl.parse_args(base).abort_hold_ms, 5000)
        self.assertEqual(hl.parse_args(base + ["--abort-hold-ms", "1500"]).abort_hold_ms, 1500)
        for bad in ("0", "60001", "soon"):
            with contextlib.redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit):
                    hl.parse_args(base + ["--abort-hold-ms", bad])
        with self.assertRaises(ValueError):
            hl.Sidecar("plc-sim", PARENT, abort_hold_ms=0)


class BuildTests(HeadLinkCase):
    def test_build_head_link_makes_two_connections_and_no_stop_door(self):
        link = hl.build_head_link(self.plc_mod, self.sc, PLC_HOST, 1)
        self.addCleanup(link.close)
        self.assertIsNone(link._stop_tr)
        self.assertIsNotNone(link._main)
        self.assertIsNotNone(link._hb_tr)
        self.assertIs(self.sc.link, link)
        self.assertFalse(link.autostart_threads)
        self.assertTrue(link.external_heartbeat)


class ReqParseTests(unittest.TestCase):
    """The REQ grammar (section 2.3, step S9). Pure: no PLC, no link."""

    def parse(self, line):
        verb, fields = hl.parse_hl1(line)
        self.assertEqual(verb, "REQ")
        return hl.parse_req(fields)

    def test_a_move_carries_its_axes_targets_speeds_and_accels(self):
        op, axes, args = self.parse("REQ id=1 op=MOVE_ABS ax=2:9 tgt=-3300:40 spd=1000:5900 acc=20000:118000 want=Z")
        self.assertEqual(op, "MOVE_ABS")
        self.assertEqual(axes, {2: (-3300, 1000, 20000), 9: (40, 5900, 118000)})
        self.assertEqual(args, (0, 0, 0, 0))

    def test_a_valve_set_carries_its_mask_and_value(self):
        op, axes, args = self.parse("REQ id=2 op=VALVE_SET mask=4 value=4")
        self.assertEqual((op, axes, args), ("VALVE_SET", None, (4, 4, 0, 0)))
        self.assertEqual(self.parse("REQ id=3 op=VALVE_SET mask=128 value=0")[2], (128, 0, 0, 0))

    def test_an_unknown_or_missing_op_is_bad_op(self):
        # Step S11b: SET_COUNT is a known operation now, so STOP_ALL stands for one the sidecar does not know (a stop is never queued).
        for line in ("REQ id=4 op=STOP_ALL ax=2 tgt=0 spd=1 acc=1", "REQ id=4 ax=2 tgt=0 spd=1 acc=1", "REQ id=4 op=HOME"):
            with self.assertRaises(hl.ReqError) as cm:
                self.parse(line)
            self.assertEqual(cm.exception.why, "bad_op")

    def test_a_value_bit_outside_the_mask_is_valve_mask(self):
        with self.assertRaises(hl.ReqError) as cm:
            self.parse("REQ id=5 op=VALVE_SET mask=4 value=6")
        self.assertEqual(cm.exception.why, "valve_mask")

    def test_every_malformed_move_is_bad_req(self):
        bad = [
            "REQ id=6 op=MOVE_ABS ax=16 tgt=0 spd=1 acc=1",           # axis out of 0..15
            "REQ id=6 op=MOVE_ABS ax=2:3 tgt=0 spd=1 acc=1",          # lists of different lengths
            "REQ id=6 op=MOVE_ABS ax=2:2 tgt=0:0 spd=1:1 acc=1:1",    # the same axis twice
            "REQ id=6 op=MOVE_ABS ax=2 tgt=0 spd=-1 acc=1",           # a negative speed
            "REQ id=6 op=MOVE_ABS ax=2 tgt=2147483648 spd=1 acc=1",   # a target outside i32
            "REQ id=6 op=MOVE_ABS ax=2 tgt=0 acc=1",                  # a missing field
            "REQ id=6 op=MOVE_ABS ax=2 tgt=0 spd=1 acc=1 want=G",     # a token this grammar does not know
            "REQ id=6 op=MOVE_ABS ax=x tgt=0 spd=1 acc=1",
        ]
        for line in bad:
            with self.assertRaises(hl.ReqError, msg=line) as cm:
                self.parse(line)
            self.assertEqual(cm.exception.why, "bad_req", line)


class ReplyTextTests(unittest.TestCase):
    """The RES line for each settled result (section 2.3): DONE is never written here."""

    @classmethod
    def setUpClass(cls):
        cls.R = hl.load_plc_link().CommandResult

    def res(self, outcome, **kw):
        return hl.res_line(4, self.R(outcome=outcome, opcode=1, opcode_name="MOVE_ABS", **kw))

    def test_an_accepted_command_is_acked_with_its_seq(self):
        self.assertEqual(self.res("ACCEPTED", seq=7), "RES id=4 st=ACKED seq=7")

    def test_a_plc_rejection_is_refused_with_the_error_name(self):
        self.assertEqual(self.res("REJECTED", error_name="BUSY"), "RES id=4 st=REFUSED why=busy")
        self.assertEqual(self.res("REJECTED", error_name="VALVE_MASK"), "RES id=4 st=REFUSED why=valve_mask")
        self.assertEqual(self.res("REJECTED", error_name="?"), "RES id=4 st=REFUSED why=unknown")

    def test_an_unconfirmed_command_is_lost_with_an_unknown_outcome(self):
        self.assertEqual(self.res("UNCONFIRMED", reason="no ack"), "RES id=4 st=LOST why=unconfirmed outcome=unknown")

    def test_a_stale_drop_is_expired_and_a_stop_drop_is_dropped_for_stop(self):
        self.assertEqual(self.res("DROPPED", reason="stale: queued 6.0 s ago, never sent"), "RES id=4 st=EXPIRED")
        self.assertEqual(self.res("DROPPED", reason="a stop was requested while it waited: never sent"),
                         "RES id=4 st=DROPPED why=stop")

    def test_a_stop_refusal_is_dropped_for_stop_and_the_others_keep_their_tokens(self):
        cases = (
            ("STOP_REQUESTED: a stop was requested after this command was issued", "RES id=4 st=DROPPED why=stop"),
            ("r8: nozzles 5 and 7 are parked", "RES id=4 st=REFUSED why=r8"),
            ("busy: AXIS_BUSY_MASK 0x0100 overlaps", "RES id=4 st=REFUSED why=busy"),
            ("token: a Z move that may go down", "RES id=4 st=REFUSED why=token"),
            ("LINK_DOWN: refusing new commands", "RES id=4 st=REFUSED why=link_down"),
            ("link_down: the status read failed before the write (no answer)", "RES id=4 st=REFUSED why=link_down"),
            ("REHOME_REQUIRED: the PLC restarted", "RES id=4 st=REFUSED why=rehome_required"),
            ("UNRESOLVED_COMMAND: blocked", "RES id=4 st=REFUSED why=unresolved"),
            ("the write queue is full", "RES id=4 st=REFUSED why=queue_full"),
            ("something plc_link did not name", "RES id=4 st=REFUSED why=link_refused"),
        )
        for reason, want in cases:
            self.assertEqual(self.res("REFUSED", reason=reason), want, reason)

    def test_a_restart_refusal_is_lost_with_an_unknown_outcome_not_refused(self):
        # Combined review item 36: a command outstanding across a PLC restart was written, so it is LOST (outcome unknown), never REFUSED.
        self.assertEqual(self.res("RESTARTED", reason="restart"), "RES id=4 st=LOST why=restart outcome=unknown")


class ReqCase(HeadLinkCase):
    """A sidecar with a link to a mock PLC. The mock is armed by the test, because the sidecar does not ARM until step S11."""

    def armed_plc(self):
        self.serve_plc()
        self.plc.latched = {"z_lo": -4200, "z_hi": 0, "z_speed": 5000, "z_accel": 50000, "r_speed": 5000, "r_accel": 50000}

    def up_link(self):
        """The link up, then the mock armed. The mock does not answer a connect made while it is armed (the test is about the
        sidecar, not the mock), so the arm comes after the connection. The watchdog is long, because no heartbeat runs here."""
        link = self.link()
        self.assertEqual(link.link_step(), "up")
        self.plc.active_wdog = 60000
        self.plc.stop_latched = False             # the mock boots latched (cause BOOT); a real start clears it with CLEAR_FAULT and ARM
        self.plc.stop_cause = 0
        self.plc.armed = True
        drain(self.sc.outbox)
        return link

    def req(self, link, line, pump=True):
        """Submits one REQ and, by default, runs the queue on this thread. Returns the lines written for it."""
        before = len(drain(self.sc.outbox))
        self.assertEqual(before, 0)
        self.assertEqual(self.sc.handle_line(line), ("ok", []))
        if pump:
            link.queue.pump()
        return drain(self.sc.outbox)


class ReqDispatchTests(ReqCase):
    def test_a_move_up_is_queued_then_acked_with_its_seq_and_no_done(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        lines = self.req(link, "REQ id=9 op=MOVE_REL ax=2 tgt=50 spd=1000 acc=20000 want=Z")
        self.assertEqual(lines[:3], ["SUBMITTED id=9", "RES id=9 st=QUEUED", "RES id=9 st=WRITING"])
        self.assertRegex(lines[3], r"^RES id=9 st=ACKED seq=[0-9]+$")
        self.assertEqual(len(lines), 4)
        self.assertEqual(self.sc.counts["req"], 1)

    def test_a_z_lowering_is_admitted_while_the_token_is_not_held_and_the_plc_count_rule_answers_it(self):
        # Step S10, departure 6: the S9 rule that refused a Z lowering on a count it could not vouch for is gone. The gantry token is the
        # gate for Z moves, so while G is not held a lowering is admitted, and the PLC's own count rule answers it (the mock refuses a
        # lowering with COUNT_VALID clear). The refusal is the PLC's, not the sidecar's, and it leaves the ledger.
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        lines = self.req(link, "REQ id=10 op=MOVE_REL ax=2 tgt=-50 spd=1000 acc=20000 want=Z")
        self.assertEqual(lines[:3], ["SUBMITTED id=10", "RES id=10 st=QUEUED", "RES id=10 st=WRITING"])
        self.assertEqual(lines[3], "RES id=10 st=REFUSED why=count_invalid")
        self.assertNotIn(10, self.sc.arbiter.items)
        self.assertEqual(self.sc.arbiter.counts["z_not_written"], 1)

    def test_a_z_move_with_no_want_z_is_refused_token_at_receipt_and_nothing_is_admitted(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        self.assertEqual(self.sc.handle_line("REQ id=11 op=MOVE_ABS ax=1 tgt=0 spd=1000 acc=20000"),
                         ("ok", ["SUBMITTED id=11", "RES id=11 st=REFUSED why=token"]))
        self.assertNotIn(11, self.sc.arbiter.items)
        self.assertEqual(self.sc.arbiter.counts["z_admitted"], 0)

    def test_r8_nozzles_are_refused_on_their_z_and_r_axes_and_in_a_mask(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        for ax in ("4", "6", "12", "14", "1:4", "9:14"):
            # Step S10: a request that moves a Z axis carries want=Z; the R-only ones do not need it.
            has_z = any(int(part) < 8 for part in ax.split(":"))
            extra = " want=Z" if has_z else ""
            if ":" in ax:
                line = "REQ id=20 op=MOVE_REL ax=%s tgt=10:10 spd=1000:1000 acc=20000:20000%s" % (ax, extra)
            else:
                line = "REQ id=20 op=MOVE_REL ax=%s tgt=10 spd=1000 acc=20000%s" % (ax, extra)
            lines = self.req(link, line)
            self.assertEqual(lines[-1], "RES id=20 st=REFUSED why=r8", ax)

    def test_a_stale_lease_refuses_a_move_and_a_valve_on_but_not_a_valve_off(self):
        self.armed_plc()
        link = self.up_link()
        lines = self.req(link, "REQ id=21 op=MOVE_REL ax=8 tgt=10 spd=1000 acc=20000")
        self.assertEqual(lines[-1], "RES id=21 st=REFUSED why=lease")
        lines = self.req(link, "REQ id=22 op=VALVE_SET mask=2 value=2")
        self.assertEqual(lines[-1], "RES id=22 st=REFUSED why=lease")
        lines = self.req(link, "REQ id=23 op=VALVE_SET mask=2 value=0")
        self.assertNotIn("why=lease", lines[-1])
        self.assertRegex(lines[-1], r"^RES id=23 st=ACKED seq=[0-9]+$")

    def test_a_busy_axis_refuses_a_second_move_on_it(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        first = self.req(link, "REQ id=30 op=MOVE_REL ax=8 tgt=500 spd=10 acc=20 want=none")
        self.assertRegex(first[-1], r"^RES id=30 st=ACKED seq=[0-9]+$")
        second = self.req(link, "REQ id=31 op=MOVE_REL ax=8 tgt=10 spd=1000 acc=20000")
        self.assertEqual(second[-1], "RES id=31 st=REFUSED why=busy")
        self.assertTrue(link.status.busy_mask & 0x0100)

    def test_an_unresolved_sequence_refuses_the_next_command_and_nothing_is_written(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        link._unresolved = types.SimpleNamespace(seq=5, name="MOVE_ABS")     # a SEQ written and not confirmed (section 2.3)
        lines = self.req(link, "REQ id=12 op=MOVE_REL ax=2 tgt=50 spd=1000 acc=20000 want=Z")
        self.assertEqual(lines, ["SUBMITTED id=12", "RES id=12 st=QUEUED", "RES id=12 st=REFUSED why=unresolved"])
        self.assertEqual(link.status.busy_mask, 0)
        self.assertIsNotNone(link._unresolved)                               # the refusal does not clear it

    def test_an_aborted_axis_is_held_for_the_hold_after_an_epoch_advance(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        self.sc.observe_stop_epoch(1)
        self.sc.observe_stop_epoch(2)
        link._axis_cache = {2: self.plc_mod.AxisStatus(axis=2, state=0, err=0, count=0, busy=False, done=False,
                                                       aborted=True, count_valid=True, fault=False)}
        lines = self.req(link, "REQ id=40 op=MOVE_REL ax=2 tgt=10 spd=1000 acc=20000 want=Z")
        self.assertEqual(lines[-1], "RES id=40 st=REFUSED why=abort_hold")
        self.sc.epoch_moved_at -= self.sc.abort_hold_s + 1.0
        lines = self.req(link, "REQ id=41 op=MOVE_REL ax=2 tgt=10 spd=1000 acc=20000 want=Z")
        self.assertNotIn("abort_hold", lines[-1])

    def test_a_sequence_lost_at_restart_refuses_every_req_for_the_process(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        link._lost_seq = (5, "MOVE_ABS")                  # found written and not consumed at the first link-up (section 2.3, step S9b)
        lines = self.req(link, "REQ id=13 op=MOVE_REL ax=2 tgt=50 spd=1000 acc=20000 want=Z")
        self.assertEqual(lines[-1], "RES id=13 st=REFUSED why=unresolved")
        self.assertEqual(link.status.busy_mask, 0)

    def test_a_stop_before_the_write_drops_the_queued_request(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        link.queue._resolver = lambda fn: fn()          # settle inline, so the test sees the drop at once
        lines = self.req(link, "REQ id=50 op=MOVE_REL ax=8 tgt=10 spd=1000 acc=20000", pump=False)
        self.assertEqual(lines, ["SUBMITTED id=50", "RES id=50 st=QUEUED"])
        self.sc.generation.bump("nudge")
        self.assertEqual(drain(self.sc.outbox), ["RES id=50 st=DROPPED why=stop"])
        self.assertEqual(link.queue.pump(), 0)

    def test_a_full_queue_refuses_the_request_at_once(self):
        self.armed_plc()
        link = self.up_link()
        for ident in range(1, link.queue._q.maxsize + 1):
            self.assertEqual(self.sc.handle_line("REQ id=%d op=VALVE_SET mask=2 value=0" % ident), ("ok", []))
        drain(self.sc.outbox)
        self.assertEqual(self.sc.handle_line("REQ id=99 op=VALVE_SET mask=2 value=0"), ("ok", []))
        self.assertEqual(drain(self.sc.outbox), ["SUBMITTED id=99", "RES id=99 st=REFUSED why=queue_full"])

    def test_a_request_with_no_link_or_a_down_link_is_refused_by_name(self):
        self.assertEqual(self.sc.handle_line("REQ id=60 op=VALVE_SET mask=2 value=0"),
                         ("ok", ["SUBMITTED id=60", "RES id=60 st=REFUSED why=no_link"]))
        link = self.link()
        self.assertEqual(link.hl_state, "down")
        self.assertEqual(self.sc.handle_line("REQ id=61 op=VALVE_SET mask=2 value=0"), ("ok", []))
        self.assertEqual(drain(self.sc.outbox), ["SUBMITTED id=61", "RES id=61 st=REFUSED why=link_down"])

    def test_a_malformed_request_is_counted_and_a_bad_one_is_refused_with_its_token(self):
        self.assertEqual(self.sc.handle_line("REQ op=VALVE_SET mask=2 value=0"), ("malformed", []))
        self.assertEqual(self.sc.handle_line("REQ id=62 op=STOP_ALL ax=2 tgt=0 spd=1 acc=1"),      # step S11b: SET_COUNT is known now
                         ("ok", ["SUBMITTED id=62", "RES id=62 st=REFUSED why=bad_op"]))
        self.assertEqual(self.sc.counts["req_refused"], 1)

    def test_the_st_line_carries_the_masks_and_the_counts_of_every_axis(self):
        self.armed_plc()
        link = self.up_link()
        link.link_step()
        lines = drain(self.sc.outbox)
        st = [x for x in lines if x.startswith("ST ")]
        self.assertTrue(st, lines)
        fields = dict(part.split("=", 1) for part in st[-1].split(" ")[1:])
        for key in ("done_seq", "done", "aborted", "cv"):
            self.assertRegex(fields[key], r"^[0-9]+$")
        self.assertEqual(len(fields["z"].split(":")), 8)
        self.assertEqual(len(fields["r"].split(":")), 8)
        self.assertNotIn("DONE", "".join(lines))


def _axis_cache(counts, busy=()):
    """A fresh axis read: count_valid for every axis in counts, with the given counts, and BUSY on the axes in busy."""
    cache = {}
    for axis, count in counts.items():
        cache[axis] = types.SimpleNamespace(count_valid=True, count=count, busy=axis in busy, aborted=False, done=False)
    return cache


class GantryTokenWireTests(unittest.TestCase):
    """TOK, REL, SUSPECT and LEASE fit=/r8ok= on the sidecar, with no PLC behind it (step S10, section 5.1 and 2.3). The
    grant's reasons are checked in the order of section 5.1, one axis or condition at a time."""

    ALL_HOMED = {0: 0, 1: 0, 2: 0, 3: 0, 5: 0, 7: 0}       # every non-parked Z axis at count 0 (4 and 6 are R8, parked)

    def homed(self, fit=None, r8ok=1, counts=None):
        sc, clock = make_sidecar()
        clock.now = 100.0
        sc.set_link(True, armed=True)
        sc.handle_line(lease(fit=fit, r8ok=r8ok))
        sc.note_axes(clock.now, _axis_cache(self.ALL_HOMED if counts is None else counts), False, 0)
        return sc, clock

    def tok(self, sc, ident=7):
        return sc.handle_line("TOK id=%d want=G" % ident)

    def test_tok_is_granted_when_homed_and_the_ledger_is_empty(self):
        sc, _ = self.homed()
        self.assertEqual(self.tok(sc), ("ok", ["GRANT id=7 tok=G gepoch=1"]))
        self.assertTrue(sc.arbiter.held)
        self.assertEqual(sc.arbiter.counts["tok_granted"], 1)

    def test_a_second_tok_while_held_answers_the_same_gepoch(self):
        sc, _ = self.homed()
        self.tok(sc, 7)
        self.assertEqual(self.tok(sc, 8), ("ok", ["GRANT id=8 tok=G gepoch=1"]))
        self.assertEqual(sc.arbiter.gepoch, 1)

    def test_a_tok_that_does_not_ask_for_g_is_denied_bad_req(self):
        sc, _ = self.homed()
        self.assertEqual(sc.handle_line("TOK id=3 want=Z"), ("ok", ["DENY id=3 why=bad_req"]))
        self.assertFalse(sc.arbiter.held)
        self.assertEqual(sc.counts["tok_bad"], 1)

    def test_a_tok_without_an_id_is_malformed(self):
        sc, _ = self.homed()
        self.assertEqual(sc.handle_line("TOK want=G"), ("malformed", []))

    def test_the_denial_names_the_first_failing_condition_and_its_axis(self):
        # no link
        sc, clock = self.homed()
        sc.set_link(False)
        self.assertEqual(self.tok(sc), ("ok", ["DENY id=7 why=no_link"]))
        # a stale axis read
        sc, clock = self.homed()
        clock.now += hl.STATUS_FRESH_S + 0.01
        self.assertEqual(self.tok(sc), ("ok", ["DENY id=7 why=stale_st"]))
        # no lease at all
        sc = make_sidecar()[0]
        sc.set_link(True, armed=True)
        sc.note_axes(100.0, _axis_cache(self.ALL_HOMED), False, 0)
        self.assertEqual(self.tok(sc), ("ok", ["DENY id=7 why=lease"]))
        # a fault
        sc, clock = self.homed()
        sc.note_axes(clock.now, _axis_cache(self.ALL_HOMED), True, 0)
        self.assertEqual(self.tok(sc), ("ok", ["DENY id=7 why=fault"]))
        # R8 not declared: the parked axis 4 refuses the grant, with ax=4
        sc, _ = self.homed(r8ok=0)
        self.assertEqual(self.tok(sc), ("ok", ["DENY id=7 why=r8_undeclared ax=4"]))
        # an axis not at count 0
        counts = dict(self.ALL_HOMED)
        counts[2] = 5
        sc, _ = self.homed(counts=counts)
        self.assertEqual(self.tok(sc), ("ok", ["DENY id=7 why=z_not_up ax=2"]))
        # an axis that is BUSY
        sc, clock = self.homed()
        sc.note_axes(clock.now, _axis_cache(self.ALL_HOMED, busy=(3,)), False, 0)
        self.assertEqual(self.tok(sc), ("ok", ["DENY id=7 why=z_not_up ax=3"]))
        # an axis COUNT_VALID clear
        sc, clock = self.homed()
        cache = _axis_cache(self.ALL_HOMED)
        cache[1] = types.SimpleNamespace(count_valid=False, count=0, busy=False, aborted=False, done=False)
        sc.note_axes(clock.now, cache, False, 0)
        self.assertEqual(self.tok(sc), ("ok", ["DENY id=7 why=z_not_up ax=1"]))

    def test_a_suspect_axis_is_not_homed_until_the_mask_clears(self):
        sc, _ = self.homed()
        self.assertEqual(sc.handle_line("SUSPECT axes=5"), ("ok", []))
        self.assertEqual(self.tok(sc), ("ok", ["DENY id=7 why=z_not_up ax=5"]))
        self.assertEqual(sc.handle_line("SUSPECT axes=none"), ("ok", []))
        self.assertEqual(self.tok(sc), ("ok", ["GRANT id=7 tok=G gepoch=1"]))

    def test_a_queued_or_in_flight_z_move_denies_the_grant(self):
        sc, _ = self.homed()
        sc.arbiter.admit(21, {2: (50, 1000, 20000)})
        self.assertEqual(self.tok(sc), ("ok", ["DENY id=7 why=z_queued"]))
        sc.arbiter.items[21].state = "acked"
        sc.arbiter.items[21].seq = 3
        self.assertEqual(self.tok(sc), ("ok", ["DENY id=7 why=z_inflight"]))

    def test_a_fitted_subset_is_homed_only_on_its_own_axes(self):
        # fit=0x07: only nozzles 1 to 3 are on this PLC. Axis 5 is not fitted, so its count does not matter, and R8 needs no declaration.
        sc, _ = self.homed(fit=0x07, r8ok=0, counts={0: 0, 1: 0, 2: 0, 5: 9})
        self.assertEqual(self.tok(sc), ("ok", ["GRANT id=7 tok=G gepoch=1"]))

    def test_rel_releases_only_for_the_current_gepoch_and_an_idle_server(self):
        sc, _ = self.homed()
        self.tok(sc)
        self.assertEqual(sc.handle_line("REL tok=G gepoch=0 idle=1"), ("ok", []))     # stale gepoch
        self.assertTrue(sc.arbiter.held)
        self.assertEqual(sc.handle_line("REL tok=G gepoch=1 idle=0"), ("ok", []))     # not idle
        self.assertTrue(sc.arbiter.held)
        self.assertEqual(sc.handle_line("REL tok=G gepoch=1 idle=1"), ("ok", []))     # released
        self.assertFalse(sc.arbiter.held)
        self.assertEqual(sc.arbiter.counts["rel"], 1)
        self.assertEqual(sc.arbiter.counts["rel_stale"], 1)
        self.assertEqual(sc.arbiter.counts["rel_not_idle"], 1)
        sc.handle_line("REL tok=G gepoch=1 idle=1")                                    # not held any more
        self.assertEqual(sc.arbiter.counts["rel_not_held"], 1)

    def test_a_malformed_rel_is_dropped(self):
        sc, _ = self.homed()
        self.tok(sc)
        for bad in ("REL tok=X gepoch=1 idle=1", "REL tok=G gepoch=1 idle=2", "REL tok=G idle=1"):
            with self.subTest(line=bad):
                self.assertEqual(sc.handle_line(bad), ("malformed", []))
        self.assertTrue(sc.arbiter.held)

    def test_suspect_replaces_its_mask_and_none_clears_it(self):
        sc, _ = self.homed()
        sc.handle_line("SUSPECT axes=2:5")
        self.assertEqual(sc.arbiter.suspect, (1 << 2) | (1 << 5))
        sc.handle_line("SUSPECT axes=7")
        self.assertEqual(sc.arbiter.suspect, 1 << 7)
        self.assertEqual(sc.handle_line("SUSPECT axes=9"), ("malformed", []))
        self.assertEqual(sc.arbiter.suspect, 1 << 7)
        sc.handle_line("SUSPECT axes=none")
        self.assertEqual(sc.arbiter.suspect, 0)

    def test_a_stop_revokes_the_token_empties_the_ledger_and_the_next_grant_needs_a_fresh_count(self):
        sc, clock = self.homed()
        # a Z move in flight (acked, not DONE) holds the grant off, and a stop empties the ledger
        sc.arbiter.admit(22, {1: (10, 1000, 20000)})
        sc.arbiter.items[22].state = "acked"
        self.assertEqual(self.tok(sc), ("ok", ["DENY id=7 why=z_inflight"]))
        sc.generation.bump("nudge")
        self.assertEqual(sc.arbiter.items, {})
        self.assertEqual(self.tok(sc), ("ok", ["DENY id=7 why=stale_st"]))     # the snapshot read before the stop is dropped
        sc.note_axes(clock.now, _axis_cache(self.ALL_HOMED), False, 0)
        self.assertEqual(self.tok(sc), ("ok", ["GRANT id=7 tok=G gepoch=2"]))
        # a second stop revokes G; the PLC aborted axis 2 and cleared its COUNT_VALID, so until axis 2 is read again, no grant
        sc.generation.bump("nudge")
        self.assertFalse(sc.arbiter.held)
        self.assertEqual(sc.arbiter.gepoch, 3)
        cache = _axis_cache(self.ALL_HOMED)
        cache[2] = types.SimpleNamespace(count_valid=False, count=0, busy=False, aborted=True, done=False)
        sc.note_axes(clock.now, cache, False, 0)
        self.assertEqual(self.tok(sc), ("ok", ["DENY id=7 why=z_not_up ax=2"]))

    def test_a_grant_after_a_stop_waits_for_a_status_read_after_it(self):
        # Departure 11 (step S10): the snapshot read before a stop describes axes the PLC has since aborted. Until a read follows the stop,
        # the grant is refused stale_st, even though the snapshot read before the stop was fresh.
        sc, clock = self.homed()
        self.assertEqual(self.tok(sc), ("ok", ["GRANT id=7 tok=G gepoch=1"]))
        sc.generation.bump("nudge")
        self.assertEqual(self.tok(sc), ("ok", ["DENY id=7 why=stale_st"]))
        sc.note_axes(clock.now, _axis_cache(self.ALL_HOMED), False, 0)
        self.assertEqual(self.tok(sc), ("ok", ["GRANT id=7 tok=G gepoch=3"]))

    def test_the_lease_fit_and_r8ok_fields_are_read_and_an_old_lease_closes_the_parked_axes(self):
        sc, _ = make_sidecar()
        sc.handle_line(lease())                                    # an old line: no fit, no r8ok
        self.assertEqual((sc.arbiter.fit, sc.arbiter.r8ok), (255, False))
        sc.handle_line(lease(fit=5, r8ok=1))
        self.assertEqual((sc.arbiter.fit, sc.arbiter.r8ok), (5, True))
        sc.handle_line(lease(fit=256, r8ok=1))                     # out of range: the whole line is dropped
        sc.handle_line(lease(fit=5, r8ok=2))                       # not 0 or 1: dropped
        self.assertEqual((sc.arbiter.fit, sc.arbiter.r8ok), (5, True))
        self.assertEqual(sc.counts["bad_lease"], 2)


class GantryTokenDispatchTests(ReqCase):
    """The admission and the dispatch check of a Z move through the real mock link (step S10, section 5.3). The grant itself refuses
    while a Z move is queued, so the held-token and gepoch checks at dispatch are tested by moving the arbiter under a queued move:
    they are the second line of defence, and the test says so."""

    def test_a_z_move_while_the_token_is_held_is_refused_at_receipt_and_nothing_is_admitted(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        self.sc.arbiter.held = True
        lines = self.req(link, "REQ id=62 op=MOVE_REL ax=2 tgt=10 spd=1000 acc=20000 want=Z")
        self.assertEqual(lines, ["SUBMITTED id=62", "RES id=62 st=REFUSED why=token"])
        self.assertNotIn(62, self.sc.arbiter.items)
        self.assertEqual(self.sc.arbiter.counts["z_refused_held"], 1)

    def test_a_queued_z_move_is_refused_at_dispatch_when_the_token_is_held(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        lines = self.req(link, "REQ id=60 op=MOVE_REL ax=2 tgt=50 spd=1000 acc=20000 want=Z", pump=False)
        self.assertEqual(lines, ["SUBMITTED id=60", "RES id=60 st=QUEUED"])
        self.sc.arbiter.held = True                 # a grant that a queued Z move should have blocked
        self.assertEqual(link.queue.pump(), 1)
        self.assertEqual(drain(self.sc.outbox), ["RES id=60 st=REFUSED why=token"])
        self.assertEqual(self.sc.arbiter.counts["z_dispatch_held"], 1)
        self.assertNotIn(60, self.sc.arbiter.items)

    def test_a_queued_z_move_is_refused_at_dispatch_when_the_gepoch_has_moved(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        lines = self.req(link, "REQ id=61 op=MOVE_REL ax=2 tgt=50 spd=1000 acc=20000 want=Z", pump=False)
        self.assertEqual(lines, ["SUBMITTED id=61", "RES id=61 st=QUEUED"])
        self.sc.arbiter.gepoch += 1                 # the token changed after this move was admitted
        self.assertEqual(link.queue.pump(), 1)
        self.assertEqual(drain(self.sc.outbox), ["RES id=61 st=REFUSED why=token"])
        self.assertEqual(self.sc.arbiter.counts["z_dispatch_gepoch"], 1)

    def test_a_queued_z_move_that_dispatches_with_the_token_free_is_acked_and_marked_written(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        lines = self.req(link, "REQ id=63 op=MOVE_REL ax=2 tgt=50 spd=1000 acc=20000 want=Z")
        self.assertRegex(lines[-1], r"^RES id=63 st=ACKED seq=[0-9]+$")
        self.assertEqual(self.sc.arbiter.items[63].state, "acked")

    def test_a_non_z_move_is_not_gated_by_the_token(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        self.sc.arbiter.held = True
        lines = self.req(link, "REQ id=64 op=MOVE_REL ax=8 tgt=10 spd=1000 acc=20000")
        self.assertRegex(lines[-1], r"^RES id=64 st=ACKED seq=[0-9]+$")
        self.assertNotIn(64, self.sc.arbiter.items)

    def test_the_status_read_feeds_the_arbiter_link_state_and_snapshot(self):
        self.armed_plc()
        link = self.up_link()
        link.link_step()                    # the pass that connected did not read STATUS; the next one does
        self.assertTrue(self.sc.arbiter.link_up)
        self.assertIsNotNone(self.sc.arbiter.snap_at)
        self.assertTrue(self.sc.arbiter.snap)


# =============================================================================================================================
# Step S11b (docs/HEAD-BACKEND.md section 2.3, 4.2, 11.1 and 12.22): the REQ operations ARM, CLEAR_FAULT and SET_COUNT, the verbs RESOLVE,
# ACKRESTART and SUSPECT, and the clearing of a SEQ a previous sidecar left written and not consumed (decision 22, option A, pending).
# The tests talk to the mock PLC only. They say nothing about a PLC, a board or the machine.
# =============================================================================================================================
class SessionReqParseTests(unittest.TestCase):
    """The grammar of the three session operations (step S11b). Pure: no PLC, no link. Strict keys: a key outside an operation's own
    set, or a missing one, is bad_req."""

    def parse(self, line):
        verb, fields = hl.parse_hl1(line)
        self.assertEqual(verb, "REQ")
        return hl.parse_req(fields)

    def bad(self, line, why="bad_req"):
        with self.assertRaises(hl.ReqError, msg=line) as cm:
            self.parse(line)
        self.assertEqual(cm.exception.why, why, line)

    def test_arm_carries_nothing(self):
        self.assertEqual(self.parse("REQ id=1 op=ARM"), ("ARM", None, (0, 0, 0, 0)))
        self.assertEqual(self.parse("REQ id=1 op=ARM want=none"), ("ARM", None, (0, 0, 0, 0)))

    def test_clear_fault_carries_the_epoch_the_host_read(self):
        self.assertEqual(self.parse("REQ id=2 op=CLEAR_FAULT epoch=12"), ("CLEAR_FAULT", None, (12, 0, 0, 0)))
        self.assertEqual(self.parse("REQ id=2 op=CLEAR_FAULT epoch=0")[2], (0, 0, 0, 0))
        self.assertEqual(self.parse("REQ id=2 op=CLEAR_FAULT epoch=65535")[2], (65535, 0, 0, 0))

    def test_set_count_carries_its_axes_and_a_declared_zero(self):
        op, axes, args = self.parse("REQ id=3 op=SET_COUNT ax=0:1:9 val=0")
        self.assertEqual(op, "SET_COUNT")
        self.assertEqual(axes, {0: (0, 0, 0), 1: (0, 0, 0), 9: (0, 0, 0)})
        self.assertEqual(args, (0, 0, 0, 0))

    def test_a_key_outside_the_operations_own_set_is_bad_req(self):
        for line in ("REQ id=1 op=ARM ax=0", "REQ id=1 op=ARM epoch=1", "REQ id=1 op=ARM want=Z", "REQ id=1 op=ARM mask=1",
                     "REQ id=2 op=CLEAR_FAULT epoch=1 ax=0", "REQ id=2 op=CLEAR_FAULT epoch=1 want=Z",
                     "REQ id=3 op=SET_COUNT ax=0 val=0 tgt=0", "REQ id=3 op=SET_COUNT ax=0 val=0 want=Z",
                     "REQ id=3 op=SET_COUNT ax=0 val=0 spd=1"):
            self.bad(line)

    def test_a_missing_or_malformed_value_is_bad_req(self):
        for line in ("REQ id=2 op=CLEAR_FAULT", "REQ id=2 op=CLEAR_FAULT epoch=65536", "REQ id=2 op=CLEAR_FAULT epoch=-1",
                     "REQ id=2 op=CLEAR_FAULT epoch=1:2", "REQ id=2 op=CLEAR_FAULT epoch=x",
                     "REQ id=3 op=SET_COUNT val=0", "REQ id=3 op=SET_COUNT ax=0", "REQ id=3 op=SET_COUNT ax=16 val=0",
                     "REQ id=3 op=SET_COUNT ax=0:0 val=0", "REQ id=3 op=SET_COUNT ax=x val=0"):
            self.bad(line)

    def test_a_count_other_than_the_declared_zero_is_bad_req(self):
        # The host declares a top, never another count (departure 4 of the S11b entry). "-0" and "00" are not the string 0.
        for val in ("1", "-1", "100", "-0", "00", "0:0", "x"):
            self.bad("REQ id=3 op=SET_COUNT ax=0 val=%s" % val)

    def test_an_operation_the_sidecar_still_does_not_know_is_bad_op(self):
        for op in ("STOP_ALL", "DISARM", "NOP", "HOME", "arm"):
            self.bad("REQ id=4 op=%s" % op, why="bad_op")


class SessionCase(ReqCase):
    """A sidecar with a link to a mock PLC. `rig_plc` serves one with illustrative caps, so that an ARM can be accepted."""

    def rig_plc(self):
        self.plc = self.M.make_rig_plc(clock=self.M.RealClock(), scan_ms=2)
        self.addCleanup(self.plc.close)
        self.port = self.plc.serve()

    def lines(self, link, line):
        """Submits one REQ, runs the queue on this thread, and returns the lines written for it."""
        drain(self.sc.outbox)
        return self.req(link, line)

    def acked(self, lines):
        self.assertRegex(lines[-1], r"^RES id=[0-9]+ st=ACKED seq=[0-9]+$", lines)


class SessionReqDispatchTests(SessionCase):
    def test_the_reset_sequence_through_the_sidecar_clears_the_latch_and_arms(self):
        self.rig_plc()
        link = self.link()
        self.assertEqual(link.link_step(), "up")
        self.plc.active_wdog = 60000                          # no heartbeat runs in this test
        drain(self.sc.outbox)
        self.lease_now(n=1)
        self.assertEqual(self.sc.handle_line("CFG id=3 wdog=5000 vpol=0 zlo=-4200 zspd=1000 zacc=20000 rspd=1000 racc=20000"), ("ok", []))
        link.link_step()
        self.assertIn("RES id=3 st=DONE", drain(self.sc.outbox))
        self.assertTrue(link.status.stop_latched)             # the mock boots latched (cause BOOT)
        lines = self.lines(link, "REQ id=4 op=CLEAR_FAULT epoch=%d" % link.status.stop_epoch)
        self.assertEqual(lines[:2], ["SUBMITTED id=4", "RES id=4 st=QUEUED"])
        self.acked(lines)
        lines = self.lines(link, "REQ id=5 op=ARM")
        self.acked(lines)
        link.link_step()
        st = [x for x in drain(self.sc.outbox) if x.startswith("ST ")][-1]
        self.assertIn(" state=ARMED ", st)
        self.assertNotIn("DONE", "".join(lines))              # the sidecar never says DONE for these: the effect is read from ST

    def test_arm_clear_fault_and_set_count_are_dropped_by_a_stop_before_the_write(self):
        self.rig_plc()
        link = self.link()
        self.assertEqual(link.link_step(), "up")
        self.plc.active_wdog = 60000
        self.lease_now(n=1)
        link.queue._resolver = lambda fn: fn()
        for ident, line in ((1, "REQ id=1 op=ARM"), (2, "REQ id=2 op=CLEAR_FAULT epoch=1"), (3, "REQ id=3 op=SET_COUNT ax=0 val=0")):
            drain(self.sc.outbox)
            self.assertEqual(self.sc.handle_line(line), ("ok", []))
            self.sc.generation.bump("nudge")
            self.assertEqual(drain(self.sc.outbox), ["SUBMITTED id=%d" % ident, "RES id=%d st=QUEUED" % ident,
                                                     "RES id=%d st=DROPPED why=stop" % ident])
        self.assertEqual(self.plc.ack_seq, 0)

    def test_arm_and_clear_fault_are_refused_on_a_stale_lease_and_nothing_is_written(self):
        self.armed_plc()
        link = self.up_link()
        for line, ident in (("REQ id=1 op=ARM", 1), ("REQ id=2 op=CLEAR_FAULT epoch=1", 2)):
            lines = self.lines(link, line)
            self.assertEqual(lines[-1], "RES id=%d st=REFUSED why=lease" % ident)
        self.assertEqual(self.plc.ack_seq, 0)

    def test_arm_and_clear_fault_are_refused_while_a_restart_is_not_acknowledged(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        link._restart_pending = True
        for line, ident in (("REQ id=1 op=ARM", 1), ("REQ id=2 op=CLEAR_FAULT epoch=1", 2)):
            lines = self.lines(link, line)
            self.assertEqual(lines[-1], "RES id=%d st=REFUSED why=rehome_required" % ident)
        self.assertEqual(self.plc.ack_seq, 0)
        link._restart_pending = False
        self.assertNotIn("rehome_required", self.lines(link, "REQ id=3 op=CLEAR_FAULT epoch=1")[-1])

    def test_arm_is_refused_when_the_plc_already_reads_armed(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        lines = self.lines(link, "REQ id=1 op=ARM")
        self.assertEqual(lines[-1], "RES id=1 st=REFUSED why=already_armed")
        self.assertEqual(self.plc.ack_seq, 0)

    def test_arm_and_clear_fault_are_refused_when_the_heartbeat_age_is_over_the_window(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        link._fresh_status_refusal = lambda: ""               # the status the test holds stands in for the fresh read
        link._last = dataclasses.replace(link._last, host_hb_age_ms=900, active_wdog_ms=500, armed=False)
        for line, ident in (("REQ id=1 op=ARM", 1), ("REQ id=2 op=CLEAR_FAULT epoch=%d" % link._last.stop_epoch, 2)):
            lines = self.lines(link, line)
            self.assertEqual(lines[-1], "RES id=%d st=REFUSED why=host_silent" % ident)
        self.assertEqual(self.plc.ack_seq, 0)
        link._last = dataclasses.replace(link._last, host_hb_age_ms=500)         # the PLC's own rule: over the window, not at it
        self.assertNotIn("host_silent", self.lines(link, "REQ id=3 op=CLEAR_FAULT epoch=%d" % link._last.stop_epoch)[-1])

    def test_clear_fault_is_refused_when_the_epoch_is_not_the_one_the_plc_reads(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        epoch = link.status.stop_epoch
        lines = self.lines(link, "REQ id=1 op=CLEAR_FAULT epoch=%d" % ((epoch + 5) & 0xFFFF))
        self.assertEqual(lines[-1], "RES id=1 st=REFUSED why=not_reset")
        self.assertEqual(self.plc.ack_seq, 0)
        self.acked(self.lines(link, "REQ id=2 op=CLEAR_FAULT epoch=%d" % epoch))

    def test_a_sequence_left_by_a_previous_sidecar_refuses_the_three_operations(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        link._lost_seq = (5, "MOVE_ABS")
        for line, ident in (("REQ id=1 op=ARM", 1), ("REQ id=2 op=CLEAR_FAULT epoch=1", 2), ("REQ id=3 op=SET_COUNT ax=0 val=0", 3)):
            self.assertEqual(self.lines(link, line)[-1], "RES id=%d st=REFUSED why=unresolved" % ident)
        self.assertEqual(self.plc.ack_seq, 0)


class SetCountDispatchTests(SessionCase):
    def test_set_count_declares_the_named_axes_and_the_st_line_shows_their_counts_valid(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        lines = self.lines(link, "REQ id=1 op=SET_COUNT ax=0:1 val=0")
        self.assertEqual(lines[:2], ["SUBMITTED id=1", "RES id=1 st=QUEUED"])
        self.acked(lines)
        link.link_step()
        st = [x for x in drain(self.sc.outbox) if x.startswith("ST ")][-1]
        fields = dict(part.split("=", 1) for part in st.split(" ")[1:])
        self.assertEqual(int(fields["cv"]) & 3, 3)
        self.assertEqual(fields["z"].split(":")[:2], ["0", "0"])

    def test_the_parked_nozzles_are_refused_on_their_z_and_r_axes_and_in_a_mask(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        for ax in ("4", "6", "12", "14", "1:4", "9:14"):
            lines = self.lines(link, "REQ id=1 op=SET_COUNT ax=%s val=0" % ax)
            self.assertEqual(lines[-1], "RES id=1 st=REFUSED why=r8", ax)
        self.assertEqual(self.plc.ack_seq, 0)

    def test_a_stale_lease_refuses_it(self):
        self.armed_plc()
        link = self.up_link()
        self.assertEqual(self.lines(link, "REQ id=1 op=SET_COUNT ax=0 val=0")[-1], "RES id=1 st=REFUSED why=lease")
        self.assertEqual(self.plc.ack_seq, 0)

    def test_a_busy_axis_refuses_it(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        self.acked(self.lines(link, "REQ id=1 op=MOVE_REL ax=8 tgt=500 spd=10 acc=20 want=none"))
        self.assertTrue(link.status.busy_mask & 0x0100)
        self.assertEqual(self.lines(link, "REQ id=2 op=SET_COUNT ax=8 val=0")[-1], "RES id=2 st=REFUSED why=busy")
        self.acked(self.lines(link, "REQ id=3 op=SET_COUNT ax=9 val=0"))         # a different axis is not in the way

    def test_an_aborted_axis_is_held_for_the_hold_after_an_epoch_advance(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        self.sc.observe_stop_epoch(1)
        self.sc.observe_stop_epoch(2)
        link._axis_cache = {2: self.plc_mod.AxisStatus(axis=2, state=0, err=0, count=0, busy=False, done=False,
                                                       aborted=True, count_valid=False, fault=False)}
        self.assertEqual(self.lines(link, "REQ id=1 op=SET_COUNT ax=2 val=0")[-1], "RES id=1 st=REFUSED why=abort_hold")
        self.sc.epoch_moved_at -= self.sc.abort_hold_s + 1.0
        self.assertNotIn("abort_hold", self.lines(link, "REQ id=2 op=SET_COUNT ax=2 val=0")[-1])

    def test_a_z_count_is_refused_while_the_gantry_token_is_held_and_an_r_count_is_not(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        self.sc.arbiter.held = True
        self.assertEqual(self.lines(link, "REQ id=1 op=SET_COUNT ax=1 val=0")[-1], "RES id=1 st=REFUSED why=token")
        self.assertEqual(self.lines(link, "REQ id=2 op=SET_COUNT ax=1:9 val=0")[-1], "RES id=2 st=REFUSED why=token")
        self.acked(self.lines(link, "REQ id=3 op=SET_COUNT ax=9 val=0"))
        self.assertNotIn(1, self.sc.arbiter.items)                 # a SET_COUNT is not a Z move: it never enters the ledger
        self.sc.arbiter.held = False
        self.acked(self.lines(link, "REQ id=4 op=SET_COUNT ax=1 val=0"))


class SuspectLostTests(SessionCase):
    """The sidecar's own suspect mask (decision 22, option A, pending): OR-ed into the server's, never replaced by SUSPECT, and ended only by an
    accepted SET_COUNT that names the axis."""

    def test_the_effective_mask_is_the_servers_or_the_sidecars_and_a_suspect_line_never_clears_the_sidecars(self):
        sc, _ = GantryTokenWireTests().homed()
        sc.arbiter.note_suspect_lost(1 << 5)
        self.assertEqual(sc.handle_line("TOK id=7 want=G"), ("ok", ["DENY id=7 why=z_not_up ax=5"]))
        self.assertEqual(sc.handle_line("SUSPECT axes=2"), ("ok", []))
        self.assertEqual(sc.arbiter.suspect_mask(), (1 << 2) | (1 << 5))
        sc.handle_line("SUSPECT axes=none")
        self.assertEqual(sc.arbiter.suspect, 0)
        self.assertEqual(sc.arbiter.suspect_mask(), 1 << 5)
        self.assertEqual(sc.handle_line("TOK id=8 want=G"), ("ok", ["DENY id=8 why=z_not_up ax=5"]))
        sc.arbiter.clear_suspect_lost(1 << 5)
        self.assertEqual(sc.handle_line("TOK id=9 want=G"), ("ok", ["GRANT id=9 tok=G gepoch=1"]))

    def test_suspect_with_an_id_is_answered_with_the_effective_mask(self):
        sc, _ = make_sidecar()
        sc.arbiter.note_suspect_lost(1 << 3)
        self.assertEqual(sc.handle_line("SUSPECT axes=1:2 id=44"), ("ok", ["SUBMITTED id=44", "RES id=44 st=DONE suspect=14"]))
        self.assertEqual(sc.handle_line("SUSPECT axes=none id=45"), ("ok", ["SUBMITTED id=45", "RES id=45 st=DONE suspect=8"]))
        self.assertEqual(sc.handle_line("SUSPECT axes=1"), ("ok", []))                        # no id: no answer, as before S11b
        self.assertEqual(sc.handle_line("SUSPECT axes=1 id=x"), ("malformed", []))
        self.assertEqual(sc.handle_line("SUSPECT axes=9 id=46"), ("malformed", []))
        self.assertEqual(sc.arbiter.suspect, 1 << 1)

    def test_the_st_line_carries_the_effective_mask(self):
        self.armed_plc()
        link = self.up_link()
        self.sc.arbiter.note_suspect_lost(1 << 6)
        self.sc.handle_line("SUSPECT axes=2")
        link.link_step()
        st = [x for x in drain(self.sc.outbox) if x.startswith("ST ")][-1]
        self.assertEqual(dict(part.split("=", 1) for part in st.split(" ")[1:])["suspect"], str((1 << 2) | (1 << 6)))

    def test_the_st_line_ends_with_the_window_in_force_and_keeps_the_tripped_flag_apart(self):
        """Step S11c: `awdog` is ACTIVE_WDOG_MS (D117), the window the arm sequence compares with the one it sent, and `afm` is AXIS_FAULT_MASK
        (D120), which names the axis of a latched fault in the arm refusal. `wdog` stays the WDOG_TRIPPED flag (0 or 1), and `afm` is the last word."""
        self.armed_plc()
        link = self.up_link()                                                                   # the mock's window is 60000 here
        link.link_step()
        st = [x for x in drain(self.sc.outbox) if x.startswith("ST ")][-1]
        fields = dict(part.split("=", 1) for part in st.split(" ")[1:])
        self.assertEqual(fields["awdog"], "60000")
        self.assertEqual(fields["wdog"], "0")
        self.assertEqual(fields["afm"], "0")                                                    # AXIS_FAULT_MASK, for the fault words of the arm refusal
        self.assertTrue(st.split(" ")[-1].startswith("afm="), st)
        self.plc.active_wdog = 1234
        link.link_step()
        st = [x for x in drain(self.sc.outbox) if x.startswith("ST ")][-1]
        self.assertEqual(dict(part.split("=", 1) for part in st.split(" ")[1:])["awdog"], "1234")

    def test_an_accepted_set_count_ends_the_sidecars_suspicion_of_its_axes_and_a_refused_one_does_not(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        self.sc.arbiter.note_suspect_lost((1 << 0) | (1 << 1) | (1 << 3))
        self.acked(self.lines(link, "REQ id=1 op=SET_COUNT ax=0 val=0"))
        self.assertEqual(self.sc.arbiter.suspect_lost, (1 << 1) | (1 << 3))
        self.sc.arbiter.held = True                                                             # refused `token`: nothing declared
        self.assertEqual(self.lines(link, "REQ id=2 op=SET_COUNT ax=1 val=0")[-1], "RES id=2 st=REFUSED why=token")
        self.assertEqual(self.sc.arbiter.suspect_lost, (1 << 1) | (1 << 3))
        self.sc.arbiter.held = False
        self.plc.armed = False                                                                  # the PLC rejects it: NOT_ARMED
        self.assertEqual(self.lines(link, "REQ id=3 op=SET_COUNT ax=1 val=0")[-1], "RES id=3 st=REFUSED why=not_armed")
        self.assertEqual(self.sc.arbiter.suspect_lost, (1 << 1) | (1 << 3))
        self.plc.armed = True
        self.acked(self.lines(link, "REQ id=4 op=SET_COUNT ax=1:3:9 val=0"))
        self.assertEqual(self.sc.arbiter.suspect_lost, 0)                                       # axis 9 is R: only the Z bits are tracked


class LostSeqClearingTests(HeadLinkCase):
    """Decision 22, option A (pending), docs/HEAD-BACKEND.md section 12.22: a SEQ a previous sidecar left written and not consumed is waited
    for, reported consumed with an unknown outcome, and cleared only by a RESOLVE that names it."""

    def serve_lost(self, mask=0b101, opcode="MOVE_REL"):
        """A frozen mock whose mailbox holds SEQ 1 (ACK_SEQ is 0): written, not consumed. The mock's first scan clears every host-owned word,
        so that scan runs here, once, before the seed."""
        self.plc = self.M.make_rig_plc(clock=self.M.RealClock(), scan_ms=2)
        self.addCleanup(self.plc.close)
        self.plc.fire(self.plc._next_end_us)
        A = self.plc.C.A
        self.plc.put(A.MB_OPCODE, self.plc.C.OP[opcode])
        self.plc.put(A.MB_AXIS_MASK, mask)
        self.plc.put(A.MB_SEQ, 1)
        self.plc.freeze()
        self.port = self.plc.serve()

    def up(self):
        link = self.link()
        self.assertEqual(link.link_step(), "up")
        drain(self.sc.outbox)
        return link

    def verb(self, link, line):
        """Submits one verb, runs one link pass (the worker runs the job) and returns the lines written."""
        self.lease_now(n=1)
        drain(self.sc.outbox)
        self.assertEqual(self.sc.handle_line(line), ("ok", []))
        link.link_step()
        return drain(self.sc.outbox)

    def consume(self, link):
        """Lets the mock scan, and polls until the sidecar has seen ACK_SEQ reach the lost SEQ. No sleep: the polls are the wait."""
        self.plc.resume()
        deadline = time.monotonic() + 5.0
        lines = []
        while link._lost_state is None and time.monotonic() < deadline:
            link.link_step()
            lines += drain(self.sc.outbox)
        self.assertIsNotNone(link._lost_state, "the PLC did not consume the lost SEQ in 5 s")
        return lines

    def test_the_axis_mask_of_the_lost_command_is_kept(self):
        self.serve_lost(mask=0b101)
        link = self.up()
        self.assertEqual(link._lost_seq, (1, "MOVE_REL"))
        self.assertEqual(link._lost_axes, 0b101)

    def test_a_lost_command_that_takes_no_axes_marks_no_axis(self):
        self.serve_lost(mask=0b111, opcode="VALVE_SET")
        self.assertEqual(self.up()._lost_axes, 0)

    def test_resolve_waits_while_the_plc_has_not_consumed_the_sequence(self):
        self.serve_lost()
        link = self.up()
        lines = self.verb(link, "RESOLVE id=1 seq=1")
        self.assertEqual(lines[:2], ["SUBMITTED id=1", "RES id=1 st=REFUSED why=not_consumed"])
        self.assertEqual(link._lost_seq, (1, "MOVE_REL"))
        self.assertEqual(self.plc.ack_seq, 0)                                 # nothing was written

    def test_the_sequence_is_reported_consumed_with_an_unknown_outcome_and_still_refuses(self):
        self.serve_lost()
        link = self.up()
        lines = self.consume(link)
        want = "UNRESOLVED seq=1 op=MOVE_REL id=none state=consumed outcome=unknown ack=REJECTED axes=5"
        self.assertIn(want, lines)
        self.assertEqual(lines.count(want), 1)                                 # written once, not on every poll
        self.assertEqual(link._lost_seq, (1, "MOVE_REL"))                      # consumed is not cleared
        self.assertEqual(link._next_seq, 2)                                    # re-adopted: no later command can carry the lost SEQ
        res = link.send_command("DISARM")
        self.assertEqual(res.outcome, "REFUSED")
        self.assertIn("unresolved", res.reason)
        self.assertEqual(self.sc.arbiter.suspect_lost, 0)                      # nothing is marked until the operator's RESOLVE

    def test_resolve_names_the_sequence_clears_it_marks_the_axes_suspect_and_the_next_command_runs(self):
        self.serve_lost(mask=0b101)
        link = self.up()
        self.consume(link)
        lines = self.verb(link, "RESOLVE id=2 seq=7")
        self.assertEqual(lines[:2], ["SUBMITTED id=2", "RES id=2 st=REFUSED why=seq_mismatch"])
        self.assertEqual(link._lost_seq, (1, "MOVE_REL"))
        link._next_seq = 1        # a stale value, as if something had put it back: RESOLVE adopts next(ACK_SEQ) again, under the link lock
        lines = self.verb(link, "RESOLVE id=3 seq=1")
        i = lines.index("UNRESOLVED seq=none")
        self.assertEqual(lines[i + 1], "RES id=3 st=DONE outcome=lost_consumed ack=REJECTED err=CHECK")
        self.assertIsNone(link._lost_seq)
        self.assertEqual(self.sc.arbiter.suspect_lost, 0b101)
        st = [x for x in lines if x.startswith("ST ")][-1]
        self.assertEqual(dict(part.split("=", 1) for part in st.split(" ")[1:]).get("suspect"), "0")   # this pass's ST was written first
        link.link_step()
        st = [x for x in drain(self.sc.outbox) if x.startswith("ST ")][-1]
        self.assertEqual(dict(part.split("=", 1) for part in st.split(" ")[1:])["suspect"], "5")
        res = link.send_command("DISARM")                                      # the SEQ was re-adopted, so the PLC runs this one
        self.assertEqual((res.outcome, res.seq), ("ACCEPTED", 2), res)
        self.assertEqual(self.plc.ack_seq, 2)

    def test_resolve_without_a_seq_clears_the_lost_sequence_too(self):
        self.serve_lost()
        link = self.up()
        self.consume(link)
        lines = self.verb(link, "RESOLVE id=4")
        self.assertIn("RES id=4 st=DONE outcome=lost_consumed ack=REJECTED err=CHECK", lines)
        self.assertIsNone(link._lost_seq)

    def test_resolve_needs_a_fresh_lease(self):
        self.serve_lost()
        link = self.up()
        self.consume(link)
        drain(self.sc.outbox)
        self.sc.lease_at = self.sc._clock() - 10.0
        self.assertEqual(self.sc.handle_line("RESOLVE id=5 seq=1"), ("ok", []))
        link.link_step()
        self.assertIn("RES id=5 st=REFUSED why=lease", drain(self.sc.outbox))
        self.assertEqual(link._lost_seq, (1, "MOVE_REL"))

    def test_a_plc_restart_voids_the_lost_sequence(self):
        self.serve_lost()
        link = self.up()
        link.restart_count += 1
        link._restart_pending = True
        link.link_step()
        lines = drain(self.sc.outbox)
        self.assertTrue(any(x.startswith("RESTART boot=") for x in lines), lines)
        self.assertIn("UNRESOLVED seq=none", lines)
        self.assertIsNone(link._lost_seq)
        self.assertEqual(self.sc.arbiter.suspect_lost, 0)

    def test_a_link_that_goes_down_refuses_the_queued_verbs_by_name(self):
        self.serve_lost()
        link = self.up()
        self.lease_now(n=1)
        self.assertEqual(self.sc.handle_line("RESOLVE id=6"), ("ok", []))
        self.assertEqual(self.sc.handle_line("ACKRESTART id=7 boot=1 by=operator"), ("ok", []))
        drain(self.sc.outbox)
        link._go_down(time.monotonic(), "down", "test")
        lines = drain(self.sc.outbox)
        self.assertIn("RES id=6 st=REFUSED why=link_down", lines)
        self.assertIn("RES id=7 st=REFUSED why=link_down", lines)
        self.assertEqual(self.sc.handle_line("RESOLVE id=8"), ("ok", []))
        self.assertEqual(drain(self.sc.outbox), ["SUBMITTED id=8", "RES id=8 st=REFUSED why=link_down"])

    def test_a_stop_before_the_worker_runs_a_verb_drops_it(self):
        self.serve_lost()
        link = self.up()
        self.lease_now(n=1)
        self.assertEqual(self.sc.handle_line("RESOLVE id=9"), ("ok", []))
        self.sc.generation.bump("nudge")
        drain(self.sc.outbox)
        link.link_step()
        self.assertIn("RES id=9 st=DROPPED why=stop", drain(self.sc.outbox))


class VerbGrammarTests(HeadLinkCase):
    """RESOLVE and ACKRESTART lines (step S11b). A bad line is refused by name after SUBMITTED, and no line is queued for the worker."""

    def test_a_bad_resolve_is_refused_bad_req_and_a_missing_id_is_malformed(self):
        self.assertEqual(self.sc.handle_line("RESOLVE seq=1"), ("malformed", []))
        for line in ("RESOLVE id=1 seq=65536", "RESOLVE id=1 seq=x", "RESOLVE id=1 seq=-1", "RESOLVE id=1 by=operator"):
            self.assertEqual(self.sc.handle_line(line), ("ok", ["SUBMITTED id=1", "RES id=1 st=REFUSED why=bad_req"]), line)

    def test_a_bad_ackrestart_is_refused_bad_req_and_a_missing_id_is_malformed(self):
        self.assertEqual(self.sc.handle_line("ACKRESTART boot=1 by=operator"), ("malformed", []))
        for line in ("ACKRESTART id=1 by=operator", "ACKRESTART id=1 boot=1", "ACKRESTART id=1 boot=1 by=arm",
                     "ACKRESTART id=1 boot=1 by=Operator", "ACKRESTART id=1 boot=65536 by=operator",
                     "ACKRESTART id=1 boot=x by=operator", "ACKRESTART id=1 boot=1 by=operator seq=1"):
            self.assertEqual(self.sc.handle_line(line), ("ok", ["SUBMITTED id=1", "RES id=1 st=REFUSED why=bad_req"]), line)

    def test_a_good_verb_with_no_link_is_refused_no_link(self):
        self.assertEqual(self.sc.handle_line("RESOLVE id=2"), ("ok", ["SUBMITTED id=2", "RES id=2 st=REFUSED why=no_link"]))
        self.assertEqual(self.sc.handle_line("ACKRESTART id=3 boot=1 by=operator"),
                         ("ok", ["SUBMITTED id=3", "RES id=3 st=REFUSED why=no_link"]))


class AckRestartTests(SessionCase):
    def setUp(self):
        super().setUp()
        self.armed_plc()
        self.link_ = self.up_link()

    def verb(self, line):
        self.lease_now(n=1)
        drain(self.sc.outbox)
        self.assertEqual(self.sc.handle_line(line), ("ok", []))
        self.link_.link_step()
        return [x for x in drain(self.sc.outbox) if x.startswith(("RES ", "SUBMITTED "))]

    def test_it_acknowledges_a_pending_restart_only_for_the_boot_count_just_read(self):
        link = self.link_
        boot = link.status.boot_count
        link._restart_pending = True
        self.assertEqual(self.verb("ACKRESTART id=1 boot=%d by=operator" % ((boot + 1) & 0xFFFF)),
                         ["SUBMITTED id=1", "RES id=1 st=REFUSED why=boot_mismatch"])
        self.assertTrue(link.rehome_required)
        self.assertEqual(self.verb("ACKRESTART id=2 boot=%d by=operator" % boot),
                         ["SUBMITTED id=2", "RES id=2 st=DONE outcome=acknowledged boot=%d" % boot])
        self.assertFalse(link.rehome_required)
        self.assertEqual(self.sc.counts["restart_acknowledged"], 1)

    def test_it_changes_nothing_when_no_restart_is_pending_and_says_so(self):
        link = self.link_
        boot = link.status.boot_count
        self.assertEqual(self.verb("ACKRESTART id=3 boot=%d by=operator" % boot),
                         ["SUBMITTED id=3", "RES id=3 st=DONE outcome=nothing boot=%d" % boot])
        self.assertEqual(self.sc.counts["restart_acknowledged"], 0)

    def test_it_needs_a_fresh_lease(self):
        link = self.link_
        link._restart_pending = True
        drain(self.sc.outbox)
        self.assertEqual(self.sc.handle_line("ACKRESTART id=4 boot=%d by=operator" % link.status.boot_count), ("ok", []))
        link.link_step()
        self.assertIn("RES id=4 st=REFUSED why=lease", drain(self.sc.outbox))
        self.assertTrue(link.rehome_required)

    def test_acknowledging_lets_arm_and_clear_fault_through_the_restart_rule(self):
        link = self.link_
        boot = link.status.boot_count
        link._restart_pending = True
        self.plc.armed = False
        self.assertEqual(self.lines(link, "REQ id=5 op=CLEAR_FAULT epoch=%d" % link.status.stop_epoch)[-1],
                         "RES id=5 st=REFUSED why=rehome_required")
        self.verb("ACKRESTART id=6 boot=%d by=operator" % boot)
        self.assertNotIn("rehome_required", self.lines(link, "REQ id=7 op=CLEAR_FAULT epoch=%d" % link.status.stop_epoch)[-1])

    def lines(self, link, line):
        self.lease_now(n=1)
        drain(self.sc.outbox)
        return self.req(link, line)


class ResolveInProcessTests(SessionCase):
    """RESOLVE for a command plc_link itself holds unconfirmed (H14): the stop goes first, then plc_link re-drives it into the latched PLC."""

    def unconfirmed(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        self.plc.add_fault("drop_before_apply", kind="write", addr=self.plc.C.A.MB_SEQ, count=3)
        res = link.send_command("MOVE_REL", {8: (10, 1000, 20000)})
        self.assertEqual(res.outcome, "UNCONFIRMED", res)
        link.link_step()
        self.assertIn("UNRESOLVED seq=%d op=MOVE_REL id=none" % res.seq, drain(self.sc.outbox))
        return link, res

    def verb(self, link, line):
        self.lease_now(n=1)
        drain(self.sc.outbox)
        self.assertEqual(self.sc.handle_line(line), ("ok", []))
        link.link_step()
        return drain(self.sc.outbox)

    def test_resolve_without_a_confirmed_stop_is_refused_stop_not_confirmed_and_the_command_stays_unresolved(self):
        link, res = self.unconfirmed()
        before = self.sc.generation.value
        lines = self.verb(link, "RESOLVE id=1 seq=%d" % res.seq)
        self.assertIn("RES id=1 st=REFUSED why=stop_not_confirmed", lines)
        self.assertIsNotNone(link._unresolved)
        self.assertGreater(self.sc.generation.value, before)               # resolve_stale() stops first: it moved the generation
        self.assertEqual(self.plc.ack_seq, res.seq - 1)                    # and re-drove nothing

    def test_resolve_with_a_confirmed_stop_consumes_the_old_command_under_the_latch(self):
        link, res = self.unconfirmed()
        self.plc.stop_latched = True                                       # a stop of ours, as the server's Fire() would make
        self.plc.stop_epoch = (self.plc.stop_epoch + 1) & 0xFFFF
        self.plc.stop_cause = self.plc.C.CAUSE["STOP_REQ"]
        self.plc.armed = False
        link.link_step()                                                   # reads the latched status; the epoch advance moves the generation
        drain(self.sc.outbox)
        self.assertEqual(self.sc.handle_line("STOPACK fire=1 epoch=%d" % self.plc.stop_epoch), ("ok", []))
        lines = self.verb(link, "RESOLVE id=2 seq=%d" % res.seq)
        i = lines.index("UNRESOLVED seq=none")
        self.assertEqual(lines[i + 1], "RES id=2 st=DONE outcome=consumed ack=REJECTED err=stop_latched")
        self.assertIsNone(link._unresolved)
        self.assertEqual(self.plc.ack_seq, res.seq)
        self.assertEqual(self.plc.axes[8].emitted, 0)                      # the old move moved nothing

    def test_a_seq_that_is_not_the_one_held_is_refused_seq_mismatch_and_nothing_is_stopped(self):
        link, res = self.unconfirmed()
        before = self.sc.generation.value
        lines = self.verb(link, "RESOLVE id=3 seq=%d" % ((res.seq + 9) & 0xFFFF))
        self.assertIn("RES id=3 st=REFUSED why=seq_mismatch", lines)
        self.assertEqual(self.sc.generation.value, before)

    def test_the_results_of_plc_links_resolve_stale_map_to_their_words(self):
        link, res = self.unconfirmed()
        R = self.plc_mod.CommandResult
        cases = (
            (None, "RES id=4 st=DONE outcome=nothing"),
            (R(outcome="ACCEPTED", opcode=17, opcode_name="MOVE_REL", seq=5, error_name="OK"), "RES id=4 st=DONE outcome=consumed ack=ACCEPTED err=ok"),
            (R(outcome="REJECTED", opcode=17, opcode_name="MOVE_REL", seq=5, error_name="STOP_LATCHED"),
             "RES id=4 st=DONE outcome=consumed ack=REJECTED err=stop_latched"),
            (R(outcome="REFUSED", opcode=17, opcode_name="MOVE_REL", seq=5, reason="the stop was not confirmed"), "RES id=4 st=REFUSED why=stop_not_confirmed"),
            (R(outcome="UNCONFIRMED", opcode=17, opcode_name="MOVE_REL", seq=5), "RES id=4 st=REFUSED why=still_unresolved"),
            (R(outcome="RESTARTED", opcode=17, opcode_name="MOVE_REL", seq=5), "RES id=4 st=REFUSED why=still_unresolved"),
        )
        for result, want in cases:
            with self.subTest(want=want):
                link.resolve_stale = lambda r=result: r
                self.assertEqual(link._do_resolve(4, None, link._last), want)

    def test_nothing_unresolved_is_nothing(self):
        self.armed_plc()
        link = self.up_link()
        self.assertEqual(self.verb(link, "RESOLVE id=5")[:2], ["SUBMITTED id=5", "RES id=5 st=DONE outcome=nothing"])
        self.assertEqual(self.verb(link, "RESOLVE id=6 seq=9")[:2], ["SUBMITTED id=6", "RES id=6 st=DONE outcome=nothing"])


if __name__ == "__main__":
    unittest.main()
