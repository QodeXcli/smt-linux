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
import hmac
import importlib.util
import logging
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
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
        # Step S8 sets link_up. This pins the rule for that step: every condition holds, so nothing is left failing.
        sc, clock = make_sidecar(mode="plc-bench")
        sc.link_up = True
        sc.armed = True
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

    def start(self, parent_pid=None, mode="plc-sim", host="127.0.0.1", cwd=None, token=TOKEN, port=1502):
        argv = [sys.executable, "-I", SCRIPT, "--parent-pid", str(os.getpid() if parent_pid is None else parent_pid),
                "--host", host, "--port", str(port), "--mode", mode, "--log-dir", self.logdir]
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
        out = []
        buf = b""
        while len(out) < count:
            chunk = sock.recv(1024)
            if not chunk:
                break
            buf += chunk
            while b"\n" in buf and len(out) < count:
                raw, buf = buf.split(b"\n", 1)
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
        self.assertEqual(self.read_lines(good, 2), ["SUBMITTED id=5", "RES id=5 st=REFUSED why=not_wired"])
        proc.stdin.close()
        self.assertEqual(self.wait_exit(proc, 5.0), hl.EXIT_PARENT_GONE)
        good.close()

    def test_the_not_wired_replies_and_a_bye_that_exits_zero(self):
        proc = self.start()
        port, _ = self.ready(proc)
        sock = self.connect(port)
        sock.sendall(("HELLO token=%s pid=%d main_tid=7\n" % (TOKEN, os.getpid())).encode("ascii"))
        sock.sendall(b"TOK id=3 want=G\nCFG id=4 wdog=500 vpol=0 zlo=-4200 zspd=1000 zacc=20000 rspd=1000 racc=20000\n")
        self.assertEqual(self.read_lines(sock, 2), ["DENY id=3 why=not_wired",
                                                     "RES id=4 st=REFUSED why=not_wired"])
        sock.sendall(b"BYE\n")
        self.assertEqual(self.wait_exit(proc, 5.0), hl.EXIT_BYE)
        sock.close()
        self.assertIn("exit 0:", self.log_text())
        self.assertIn("refused_not_wired=2", self.log_text())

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


if __name__ == "__main__":
    unittest.main()
