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
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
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


def lease(n=1, tid=7, resetwin=0, stopgen=0, armgen=0):
    return "LEASE n=%d tid=%d resetwin=%d stopgen=%d armgen=%d" % (n, tid, resetwin, stopgen, armgen)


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
        a, b = socket.socketpair()
        lost = []
        done = threading.Event()

        def on_lost(why):
            lost.append(why)
            done.set()

        box = hl.Outbox()
        writer = hl.Writer(a, box, on_lost)
        writer.start()
        b.close()
        box.put_ordered("RES id=1 st=DONE")
        self.assertTrue(done.wait(5.0))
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


class SidecarProcessTests(unittest.TestCase):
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

    def test_the_not_wired_replies_and_a_bye_that_exits_zero(self):
        # Step S8b: TOK is still not wired. CFG is handled now; with no PLC behind the sidecar, a good CFG is refused as write_failed.
        proc = self.start()
        port, _ = self.ready(proc)
        sock = self.connect(port)
        sock.sendall(("HELLO token=%s pid=%d main_tid=7\n" % (TOKEN, os.getpid())).encode("ascii"))
        sock.sendall(b"TOK id=3 want=G\nCFG id=4 wdog=500 vpol=0 zlo=-4200 zspd=1000 zacc=20000 rspd=1000 racc=20000\n")
        self.assertEqual(self.read_lines(sock, 2), ["DENY id=3 why=not_wired",
                                                     "RES id=4 st=REFUSED why=write_failed"])
        sock.sendall(b"BYE\n")
        self.assertEqual(self.wait_exit(proc, 5.0), hl.EXIT_BYE)
        sock.close()
        self.assertIn("exit 0:", self.log_text())
        self.assertIn("refused_not_wired=1", self.log_text())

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

    def test_plc_sim_refuses_a_machine_address_and_bench_takes_it(self):
        proc = self.start(host="192.168.2.116", mode="plc-sim")
        self.assertEqual(self.wait_exit(proc, 5.0), 2)
        self.assertIn(b"loopback", proc.stderr.read())
        proc = self.start(host="192.168.2.116", mode="plc-bench")
        self.ready(proc)
        proc.stdin.close()
        self.assertEqual(self.wait_exit(proc, 5.0), hl.EXIT_PARENT_GONE)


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
        self.assertEqual(fields["age_ms"], "0")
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
        for line in ("REQ id=4 op=SET_COUNT ax=2 tgt=0 spd=1 acc=1", "REQ id=4 ax=2 tgt=0 spd=1 acc=1", "REQ id=4 op=HOME"):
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

    def test_a_restart_refusal_is_refused_not_acked(self):
        self.assertEqual(self.res("RESTARTED", reason="restart"), "RES id=4 st=REFUSED why=restart")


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
        self.assertEqual(lines[:2], ["SUBMITTED id=9", "RES id=9 st=QUEUED"])
        self.assertRegex(lines[2], r"^RES id=9 st=ACKED seq=[0-9]+$")
        self.assertEqual(len(lines), 3)
        self.assertEqual(self.sc.counts["req"], 1)

    def test_a_z_move_that_may_go_down_is_refused_as_token_and_nothing_is_written(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        lines = self.req(link, "REQ id=10 op=MOVE_REL ax=0 tgt=-50 spd=1000 acc=20000 want=Z")
        self.assertEqual(lines, ["SUBMITTED id=10", "RES id=10 st=QUEUED", "RES id=10 st=REFUSED why=token"])
        self.assertEqual(link.status.busy_mask, 0)

    def test_an_absolute_move_with_no_valid_count_is_treated_as_down(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        lines = self.req(link, "REQ id=11 op=MOVE_ABS ax=1 tgt=0 spd=1000 acc=20000 want=Z")
        self.assertEqual(lines[-1], "RES id=11 st=REFUSED why=token")

    def test_an_absolute_move_at_or_above_a_valid_count_is_not_down(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        link._axis_cache = {1: self.plc_mod.AxisStatus(axis=1, state=0, err=0, count=-100, busy=False, done=False,
                                                       aborted=False, count_valid=True, fault=False)}
        P = self.plc_mod.AxisParams

        def down(name, axis, target):
            return link._may_go_down(name, {axis: P(target, 1000, 20000)})

        self.assertFalse(down("MOVE_ABS", 1, -100))           # equal to the count: not a lowering
        self.assertFalse(down("MOVE_ABS", 1, -50))            # above the count: a raise
        self.assertTrue(down("MOVE_ABS", 1, -101))            # below the count: a lowering
        self.assertFalse(down("MOVE_REL", 1, 30))
        self.assertTrue(down("MOVE_REL", 1, -1))
        self.assertFalse(down("MOVE_REL", 8, -1))             # an R axis is never a Z lowering
        self.assertTrue(down("MOVE_ABS", 2, 0))               # axis 2 has no cached count: unknown, so it counts as down

    def test_r8_nozzles_are_refused_on_their_z_and_r_axes_and_in_a_mask(self):
        self.armed_plc()
        link = self.up_link()
        self.lease_now(n=1)
        for ax in ("4", "6", "12", "14", "1:4", "9:14"):
            lines = self.req(link, "REQ id=20 op=MOVE_REL ax=%s tgt=10:10 spd=1000:1000 acc=20000:20000" % ax
                             if ":" in ax else "REQ id=20 op=MOVE_REL ax=%s tgt=10 spd=1000 acc=20000" % ax)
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
        lines = self.req(link, "REQ id=40 op=MOVE_REL ax=2 tgt=10 spd=1000 acc=20000")
        self.assertEqual(lines[-1], "RES id=40 st=REFUSED why=abort_hold")
        self.sc.epoch_moved_at -= self.sc.abort_hold_s + 1.0
        lines = self.req(link, "REQ id=41 op=MOVE_REL ax=2 tgt=10 spd=1000 acc=20000")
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
        self.assertEqual(self.sc.handle_line("REQ id=62 op=SET_COUNT ax=2 tgt=0 spd=1 acc=1"),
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



if __name__ == "__main__":
    unittest.main()
