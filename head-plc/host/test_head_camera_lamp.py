#!/usr/bin/env python3
"""test_head_camera_lamp.py: tests of the upper-lamp rule in camera_service.py (docs/HEAD-BACKEND.md section 3.6; docs/SAFETY-RESIDUALS.md,
step S13; pending decision 14).

STATUS: these tests prove that camera_service.py does what the step S13 entry says for the lamp: under a head-PLC backend, or when it cannot tell,
no frame goes to the vendor head board for the upper lamp (1025q / 1025k), and the answer says so with the code lamp_no_driver; the lower lamp
(10190q / 10190k, the gantry board) is unchanged; and under vendor-udp, or with no head-backend.json, the frames and their order are what they were.
They say nothing about a lamp, a board, a PLC or the machine. A lamp is not a safety device, and a dark upper lamp degrades vision (a measurement
taken that way is not one taken lit). The standing residuals of docs/SAFETY-RESIDUALS.md are unchanged: a single-channel E-stop that needs a person;
no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the
vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven.

How it loads the code. camera_service.py imports OpenCV and numpy and the vendor camera SDK, and none of them is needed here. The test reads
camera_service.py by its syntax tree, takes the constants and the functions of the lamp rule, and the body of the
"/api/camera/light" route, and runs that text in a namespace of its own: send_udp is a stub that records the frame and sends nothing, and no socket
is opened. The code under test is the file's text, not a copy: a mutant edits that text and the checks must fail.

Regression review rank 23 (docs/SAFETY-RESIDUALS.md, 2026-11-06, "regression review fixes: server"). The sample files of this test are no longer a list of its own: they are the
rows of scripts/fixtures/head_backend_samples.json, which scripts/test_head_backend_resolve.ps1 reads too and resolves with the server's own Resolve-HeadBackend. A row says whether
the server resolves the file to vendor-udp, and read_head_backend_is_vendor() must say the same on every row: a file that the server refuses must never read as vendor here.
The table is verified under pwsh 7.4 only (Windows PowerShell 5.1 was not run). The depth rows are not in the table (the limits of the two readers differ by version) and are checked here.

Run from the repository root:  python3 -I -m unittest discover -s head-plc/host -p 'test_head_*.py' -v
scripts/test_head_plc_python.ps1 runs that command and fails on a skipped test and on zero tests. No test here is skipped.
"""
import ast
import json
import os
import socket
import sys
import tempfile
import textwrap
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)
import loopback_only  # noqa: E402,F401 (the import keeps this process on loopback: net_guard, regression review rank 40)
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
CAMERA = os.path.join(ROOT, "camera_service.py")

HEAD_IP = "192.0.2.2"
HEAD_PORT = 2000
GANTRY_IP = "192.0.2.1"
GANTRY_PORT = 1000
NO_DRIVER = ("Upper lamp has no driver: the vendor head board is out and the head PLC has no lamp output. "
             "The lamp was not switched.")

with open(CAMERA, "r", encoding="utf-8") as _f:
    SOURCE = _f.read()
TREE = ast.parse(SOURCE)
LINES = SOURCE.splitlines(keepends=True)


def _segment(node):
    return "".join(LINES[node.lineno - 1:node.end_lineno])


def _top(name, kinds):
    hits = [n for n in TREE.body if isinstance(n, kinds) and (getattr(n, "name", None) == name or any(
        isinstance(t, ast.Name) and t.id == name for t in getattr(n, "targets", [])))]
    return hits


def _lamp_text():
    parts = []
    for name in ("HEAD_BACKEND_TOP_KEYS", "HEAD_BACKEND_MAX_DEPTH", "LAMP_NO_DRIVER_TEXT", "HEAD_BACKEND_AT_START"):
        hits = _top(name, (ast.Assign,))
        assert len(hits) == 1, name
        parts.append(_segment(hits[0]))
    for name in ("head_backend_file", "decode_head_backend_bytes", "refuse_json_constant", "head_backend_nests_too_deep", "no_case_variant_names",
                 "read_head_backend_is_vendor", "head_backend_is_vendor", "set_camera_light"):
        hits = _top(name, (ast.FunctionDef,))
        assert len(hits) == 1, name
        parts.append(_segment(hits[0]))
    return "\n".join(parts)


def _route_text():
    """The body of the if path == "/api/camera/light" block of StreamHandler, as a function def(self, path, qs)."""
    found = []
    for cls in [n for n in TREE.body if isinstance(n, ast.ClassDef) and n.name == "StreamHandler"]:
        for node in ast.walk(cls):
            if isinstance(node, ast.If) and ast.get_source_segment(SOURCE, node.test) == 'path == "/api/camera/light"':
                found.append(node)
    assert len(found) == 1
    body = textwrap.dedent(_segment(found[0]))
    return "def _route(self, path, qs):\n" + textwrap.indent(body, "    ")


LAMP_TEXT = _lamp_text()
ROUTE_TEXT = _route_text()


class FakeWfile:
    def __init__(self):
        self.data = b""

    def write(self, b):
        self.data += b


class FakeHandler:
    def __init__(self):
        self.codes = []
        self.headers_sent = []
        self.ended = 0
        self.wfile = FakeWfile()

    def send_response(self, code):
        self.codes.append(code)

    def send_header(self, k, v):
        self.headers_sent.append((k, v))

    def end_headers(self):
        self.ended += 1


class Rig:
    """The lamp rule's text running in a namespace with a recording send_udp, a temporary 'beside the script' folder and a camera_state."""

    def __init__(self, lamp_text=None, route_text=None, env=None):
        self.dir = tempfile.TemporaryDirectory()
        self.sent = []
        self.env = env
        self.ns = {
            "os": os, "json": json, "HEAD_IP": HEAD_IP, "HEAD_PORT": HEAD_PORT, "GANTRY_IP": GANTRY_IP, "GANTRY_PORT": GANTRY_PORT,
            "camera_state": {"top": {"light": False}, "bottom": {"light": False}},
            "send_udp": self._send, "__file__": os.path.join(self.dir.name, "camera_service.py"),
        }
        exec(compile(lamp_text if lamp_text is not None else LAMP_TEXT, "<lamp>", "exec"), self.ns)
        exec(compile(route_text if route_text is not None else ROUTE_TEXT, "<route>", "exec"), self.ns)

    def _send(self, ip, port, cmd):
        self.sent.append((ip, port, cmd))
        return True

    def close(self):
        self.dir.cleanup()

    def beside(self):
        return os.path.join(self.dir.name, "head-backend.json")

    def restart(self):
        """A new process: the reading that head_backend_is_vendor() keeps from its first call is forgotten (report item r1-38)."""
        self.ns["HEAD_BACKEND_AT_START"].clear()

    def write(self, text, raw=None, restart=True):
        """Writes the file. By default it also forgets the kept first reading, as a restart would, so that a test which writes several files in turn reads each one;
        restart=False is an edit of the file under a running process."""
        path = self.beside()
        with open(path, "wb") as f:
            f.write(raw if raw is not None else text.encode("utf-8"))
        if restart:
            self.restart()
        return path

    def is_vendor(self):
        return self.ns["head_backend_is_vendor"]()

    def lamp(self, target, on):
        return self.ns["set_camera_light"](target, on)

    def route(self, target, on):
        h = FakeHandler()
        qs = {"cam": [target], "state": ["1" if on else "0"]}
        self.ns["_route"](h, "/api/camera/light", qs)
        return h


def _with_env(value):
    class _Env:
        def __enter__(self):
            self.old = os.environ.get("SMT_HEAD_BACKEND_FILE")
            if value is None:
                os.environ.pop("SMT_HEAD_BACKEND_FILE", None)
            else:
                os.environ["SMT_HEAD_BACKEND_FILE"] = value

        def __exit__(self, *a):
            if self.old is None:
                os.environ.pop("SMT_HEAD_BACKEND_FILE", None)
            else:
                os.environ["SMT_HEAD_BACKEND_FILE"] = self.old
    return _Env()


# The samples: the rows of the table that the server's test reads too (see the docstring). A row is the bytes of a file, as UTF-8 text without a byte order mark or as hex, and
# whether the server resolves it to vendor-udp. The four dictionaries are views of the table with the names this file has always used.
SAMPLES_PATH = os.path.join(ROOT, "scripts", "fixtures", "head_backend_samples.json")
RESOLVE_TEST_PATH = os.path.join(ROOT, "scripts", "test_head_backend_resolve.ps1")
LAMP_TEST_PATH = os.path.join(ROOT, "scripts", "test_head_plc_lamp.ps1")  # the third reader: test-leds.ps1 Get-LedHeadSkipReason (re-review of fix chain 2, item 5)


def _load_samples():
    with open(SAMPLES_PATH, "rb") as f:
        raw = f.read()
    doc = json.loads(raw.decode("ascii"))
    assert doc["schema"] == 1
    return doc["samples"]


SAMPLES = _load_samples()


def sample_bytes(row):
    """The bytes of the file a row stands for."""
    if "hex" in row:
        return bytes.fromhex(row["hex"])
    return row["text"].encode("utf-8")


VENDOR_FILES = {r["name"]: r["text"] for r in SAMPLES if r["vendor"] and "text" in r}
VENDOR_BYTES = {r["name"]: bytes.fromhex(r["hex"]) for r in SAMPLES if r["vendor"] and "hex" in r}
NOT_VENDOR_FILES = {r["name"]: r["text"] for r in SAMPLES if (not r["vendor"]) and "text" in r}
NOT_VENDOR_BYTES = {r["name"]: bytes.fromhex(r["hex"]) for r in SAMPLES if (not r["vendor"]) and "hex" in r}
_VENDOR_TEXT = VENDOR_FILES["vendor-udp"]


def nested(levels):
    """A vendor-udp document whose link nests the given number of levels deep, counting the top-level object as one."""
    return '{"schema":1,"head":{"backend":"vendor-udp"},"link":' + "[" * (levels - 1) + "]" * (levels - 1) + "}"


class TestHeadBackendIsVendor(unittest.TestCase):
    def setUp(self):
        self.rig = Rig()
        self.addCleanup(self.rig.close)

    def test_no_file_is_the_vendor_board(self):
        with _with_env(None):
            self.assertTrue(self.rig.is_vendor())

    def test_a_valid_vendor_file_is_the_vendor_board(self):
        with _with_env(None):
            for name, text in VENDOR_FILES.items():
                with self.subTest(name):
                    self.rig.write(text)
                    self.assertTrue(self.rig.is_vendor())
            with self.subTest("a UTF-8 BOM"):
                self.rig.write("", raw=b"\xef\xbb\xbf" + VENDOR_FILES["vendor-udp"].encode("utf-8"))
                self.assertTrue(self.rig.is_vendor())

    def test_a_vendor_file_in_a_byte_order_mark_encoding_is_the_vendor_board(self):
        # Report item g1-10. The server decodes with File.ReadAllText, which honours a UTF-32, UTF-16 or UTF-8 byte order mark, so these files are vendor-udp there.
        with _with_env(None):
            for name, raw in VENDOR_BYTES.items():
                with self.subTest(name):
                    self.rig.write("", raw=raw)
                    self.assertTrue(self.rig.is_vendor())

    def test_a_vendor_file_in_a_byte_order_mark_encoding_still_lights_the_upper_lamp(self):
        with _with_env(None):
            self.rig.write("", raw=VENDOR_BYTES["UTF-16 LE with a byte order mark"])
            self.assertIsNone(self.rig.lamp("upper", True))
            self.assertEqual(self.rig.sent, [(HEAD_IP, HEAD_PORT, "1025q")])

    def test_everything_else_is_not_the_vendor_board(self):
        with _with_env(None):
            for name, text in NOT_VENDOR_FILES.items():
                with self.subTest(name):
                    self.rig.write(text)
                    self.assertFalse(self.rig.is_vendor())
            for name, raw in NOT_VENDOR_BYTES.items():
                with self.subTest(name):
                    self.rig.write("", raw=raw)
                    self.assertFalse(self.rig.is_vendor())

    def test_the_names_that_differ_only_in_case_hook_refuses_them_and_lets_the_same_name_twice_stand(self):
        hook = self.rig.ns["no_case_variant_names"]
        with self.assertRaises(ValueError):
            hook([("backend", 1), ("Backend", 2)])
        with self.assertRaises(ValueError):
            hook([("a", 1), ("b", 2), ("A", 3)])
        self.assertEqual(hook([("backend", 1), ("backend", 2)]), {"backend": 2})
        self.assertEqual(hook([("a", 1), ("b", 2)]), {"a": 1, "b": 2})

    def test_a_directory_where_the_file_is_expected_is_not_the_vendor_board(self):
        with _with_env(None):
            os.mkdir(self.rig.beside())
            self.assertFalse(self.rig.is_vendor())

    def test_the_environment_variable_names_the_file(self):
        other = os.path.join(self.rig.dir.name, "elsewhere.json")
        with open(other, "w", encoding="utf-8") as f:
            f.write(NOT_VENDOR_FILES["plc-sim"])
        self.rig.write(VENDOR_FILES["vendor-udp"])
        with _with_env(other):
            self.assertFalse(self.rig.is_vendor())
            self.assertEqual(self.rig.ns["head_backend_file"](), other)
        self.rig.restart()  # each environment below is a process of its own: the first reading is kept per process (report item r1-38)
        with _with_env(os.path.join(self.rig.dir.name, "absent.json")):
            self.assertTrue(self.rig.is_vendor())
        self.rig.restart()
        with _with_env(""):
            self.assertEqual(self.rig.ns["head_backend_file"](), self.rig.beside())
            self.assertTrue(self.rig.is_vendor())

    def test_the_first_reading_is_kept_and_a_later_one_can_only_refuse(self):
        # Report item r1-38 (HEAD-BACKEND section 1.3: no auto-switch). The file is read when the process starts and the answer is kept; a restart reads it again.
        with _with_env(None):
            # Vendor at the start. An edit under the running process to a PLC backend refuses (the direction that sends nothing); putting it back is the start state again.
            self.rig.write(VENDOR_FILES["vendor-udp"])
            self.assertTrue(self.rig.is_vendor())
            self.rig.write(NOT_VENDOR_FILES["plc-sim"], restart=False)
            self.assertFalse(self.rig.is_vendor())
            self.rig.write(VENDOR_FILES["vendor-udp"], restart=False)
            self.assertTrue(self.rig.is_vendor())
            # A restart reads the file again.
            self.rig.write(NOT_VENDOR_FILES["plc-sim"])
            self.assertFalse(self.rig.is_vendor())
            # Not vendor at the start: neither a deleted file nor a vendor file turns it vendor without a restart (the deleted-file case is the one the report names).
            os.remove(self.rig.beside())
            self.assertFalse(self.rig.is_vendor())
            self.rig.write(VENDOR_FILES["vendor-udp"], restart=False)
            self.assertFalse(self.rig.is_vendor())
            self.rig.restart()
            self.assertTrue(self.rig.is_vendor())

    def test_a_file_that_is_deleted_under_a_plc_process_does_not_make_it_vendor(self):
        with _with_env(None):
            self.rig.write(NOT_VENDOR_FILES["plc-bench"])
            self.assertFalse(self.rig.is_vendor())
            os.remove(self.rig.beside())
            self.assertFalse(self.rig.is_vendor())
            self.assertFalse(self.rig.is_vendor())

    def test_no_file_at_the_start_is_vendor_until_a_file_says_otherwise(self):
        with _with_env(None):
            self.assertTrue(self.rig.is_vendor())
            self.rig.write(NOT_VENDOR_FILES["plc-sim"], restart=False)
            self.assertFalse(self.rig.is_vendor())

    def test_nothing_is_sent_by_the_decision(self):
        with _with_env(None):
            self.rig.write(NOT_VENDOR_FILES["plc-sim"])
            self.rig.is_vendor()
            self.assertEqual(self.rig.sent, [])


class TestSharedSamples(unittest.TestCase):
    """Report rank 23 (vendor-04): the table that scripts/test_head_backend_resolve.ps1 resolves with the server's own code, read the other way. A file the server refuses must never
    read as vendor here (the head lamp frame would go to a board the server has latched refused), and a file it resolves to vendor-udp must."""

    def setUp(self):
        self.rig = Rig()
        self.addCleanup(self.rig.close)

    def test_every_sample_reads_as_the_table_says(self):
        with _with_env(None):
            for row in SAMPLES:
                with self.subTest(row["name"]):
                    self.rig.write("", raw=sample_bytes(row))
                    self.assertEqual(self.rig.is_vendor(), row["vendor"])

    def test_no_sample_the_server_refuses_gets_a_head_frame(self):
        with _with_env(None):
            for row in SAMPLES:
                if row["vendor"]:
                    continue
                with self.subTest(row["name"]):
                    self.rig.write("", raw=sample_bytes(row))
                    self.rig.sent.clear()
                    r = self.rig.lamp("upper", True)
                    self.assertEqual(r["code"], "lamp_no_driver")
                    self.assertEqual(self.rig.sent, [])

    def test_the_rank_23_rows_are_in_the_table(self):
        for name in ("NaN as a value in link", "Infinity as a value in link", "-Infinity as a value in link", "a raw tab in a string", "a raw line feed in a string",
                     "an empty name in head", "an empty name in link", "an empty name in an object inside an array"):
            self.assertIn(name, NOT_VENDOR_FILES)
        for name in ("a DEL character in a string", "an escaped control character in a string", "a no-break space in a string"):
            self.assertIn(name, VENDOR_FILES)

    def test_the_constants_are_refused_by_parse_constant(self):
        fn = self.rig.ns["refuse_json_constant"]
        for name in ("NaN", "Infinity", "-Infinity"):
            with self.subTest(name):
                with self.assertRaises(ValueError):
                    fn(name)
                with self.assertRaises(ValueError):
                    json.loads(name, parse_constant=fn)

    def test_an_empty_name_is_refused_by_the_hook_and_a_space_is_not(self):
        hook = self.rig.ns["no_case_variant_names"]
        for pairs in ([("", 1)], [("a", 1), ("", 2)]):
            with self.assertRaises(ValueError):
                hook(pairs)
        self.assertEqual(hook([(" ", 1)]), {" ": 1})

    def test_the_nesting_limit_is_the_servers_and_counts_outside_strings(self):
        f = self.rig.ns["head_backend_nests_too_deep"]
        self.assertEqual(self.rig.ns["HEAD_BACKEND_MAX_DEPTH"], 1024)
        self.assertFalse(f(nested(2)))
        self.assertFalse(f(nested(1024)))
        self.assertTrue(f(nested(1025)))
        self.assertTrue(f(nested(2000)))
        self.assertFalse(f('{"a":"' + "[" * 3000 + '"}'))                 # brackets inside a string are not nesting
        self.assertFalse(f('{"a":"x\\"' + "[" * 2000 + '"}'))              # an escaped quote does not end the string
        self.assertTrue(f('{"a":"x\\\\"' + "[" * 1100 + "}"))              # an escaped backslash does not escape the quote after it

    def test_a_file_nested_beyond_the_servers_limit_is_not_vendor_and_a_modest_one_is(self):
        # Python's own limit differs by version (3.8 refuses from about 1000 levels, 3.13 takes thousands), so the rows that tell the two apart are checked with the
        # limit raised: what refuses 1025 levels is the scan before the parse, not the parser.
        old_limit = sys.getrecursionlimit()
        sys.setrecursionlimit(max(old_limit, 20000))
        try:
            with _with_env(None):
                for levels, want in ((20, True), (900, True), (1025, False), (2000, False)):
                    with self.subTest(levels=levels):
                        self.rig.write(nested(levels))
                        self.assertEqual(self.rig.is_vendor(), want)
        finally:
            sys.setrecursionlimit(old_limit)

    def test_the_table_is_the_one_the_server_test_reads_and_is_not_thin(self):
        with open(RESOLVE_TEST_PATH, "r", encoding="ascii") as f:
            self.assertIn("head_backend_samples.json", f.read())
        with open(LAMP_TEST_PATH, "r", encoding="ascii") as f:
            self.assertIn("head_backend_samples.json", f.read())
        names = [r["name"] for r in SAMPLES]
        self.assertEqual(len(names), len(set(names)))
        self.assertEqual(len(names), len(set(n.lower() for n in names)))
        self.assertGreaterEqual(len(SAMPLES), 100)
        self.assertGreaterEqual(sum(1 for r in SAMPLES if r["vendor"]), 20)
        self.assertGreaterEqual(sum(1 for r in SAMPLES if not r["vendor"]), 60)
        for row in SAMPLES:
            self.assertIsInstance(row["vendor"], bool, row["name"])
            self.assertEqual(("text" in row) + ("hex" in row), 1, row["name"])
        with open(SAMPLES_PATH, "rb") as f:
            raw = f.read()
        raw.decode("ascii")
        self.assertNotIn(b"\r", raw)
        self.assertEqual(len(VENDOR_FILES) + len(VENDOR_BYTES) + len(NOT_VENDOR_FILES) + len(NOT_VENDOR_BYTES), len(SAMPLES))


class TestSetCameraLight(unittest.TestCase):
    def setUp(self):
        self.rig = Rig()
        self.addCleanup(self.rig.close)

    def test_vendor_sends_the_head_frame_first_and_the_gantry_frame_second(self):
        for write in (False, True):
            with self.subTest("file" if write else "no file"), _with_env(None):
                self.rig.sent.clear()
                if write:
                    self.rig.write(VENDOR_FILES["vendor-udp"])
                self.assertIsNone(self.rig.lamp("both", True))
                self.assertEqual(self.rig.sent, [(HEAD_IP, HEAD_PORT, "1025q"), (GANTRY_IP, GANTRY_PORT, "10190q")])
                self.rig.sent.clear()
                self.assertIsNone(self.rig.lamp("both", False))
                self.assertEqual(self.rig.sent, [(HEAD_IP, HEAD_PORT, "1025k"), (GANTRY_IP, GANTRY_PORT, "10190k")])

    def test_vendor_single_targets(self):
        with _with_env(None):
            for target in ("upper", "top"):
                self.rig.sent.clear()
                self.assertIsNone(self.rig.lamp(target, True))
                self.assertEqual(self.rig.sent, [(HEAD_IP, HEAD_PORT, "1025q")])
            for target in ("lower", "bottom"):
                self.rig.sent.clear()
                self.assertIsNone(self.rig.lamp(target, False))
                self.assertEqual(self.rig.sent, [(GANTRY_IP, GANTRY_PORT, "10190k")])
            self.rig.sent.clear()
            self.assertIsNone(self.rig.lamp("nonsense", True))
            self.assertEqual(self.rig.sent, [])

    def test_vendor_updates_the_lamp_state_as_before(self):
        with _with_env(None):
            self.rig.lamp("both", True)
            self.assertEqual(self.rig.ns["camera_state"], {"top": {"light": True}, "bottom": {"light": True}})
            self.rig.lamp("upper", False)
            self.assertEqual(self.rig.ns["camera_state"], {"top": {"light": False}, "bottom": {"light": True}})

    def test_not_vendor_refuses_the_head_part_and_sends_nothing_to_the_head(self):
        for name, text in NOT_VENDOR_FILES.items():
            for target in ("upper", "top"):
                for on in (True, False):
                    with self.subTest(name=name, target=target, on=on), _with_env(None):
                        self.rig.write(text)
                        self.rig.sent.clear()
                        before = json.dumps(self.rig.ns["camera_state"], sort_keys=True)
                        r = self.rig.lamp(target, on)
                        self.assertEqual(r, {"ok": False, "code": "lamp_no_driver", "error": NO_DRIVER})
                        self.assertEqual(self.rig.sent, [])
                        self.assertEqual(json.dumps(self.rig.ns["camera_state"], sort_keys=True), before)

    def test_not_vendor_lower_is_unchanged(self):
        for name, text in NOT_VENDOR_FILES.items():
            for target in ("lower", "bottom"):
                for on, cmd in ((True, "10190q"), (False, "10190k")):
                    with self.subTest(name=name, target=target, on=on), _with_env(None):
                        self.rig.write(text)
                        self.rig.sent.clear()
                        self.assertIsNone(self.rig.lamp(target, on))
                        self.assertEqual(self.rig.sent, [(GANTRY_IP, GANTRY_PORT, cmd)])
                        self.assertEqual(self.rig.ns["camera_state"]["bottom"]["light"], on)

    def test_not_vendor_both_sends_the_gantry_half_and_refuses_the_head_half(self):
        for name, text in NOT_VENDOR_FILES.items():
            with self.subTest(name=name), _with_env(None):
                self.rig.write(text)
                self.rig.sent.clear()
                self.rig.ns["camera_state"]["top"]["light"] = False
                self.rig.ns["camera_state"]["bottom"]["light"] = False
                r = self.rig.lamp("both", True)
                self.assertEqual(r["code"], "lamp_no_driver")
                self.assertFalse(r["ok"])
                self.assertEqual(self.rig.sent, [(GANTRY_IP, GANTRY_PORT, "10190q")])
                self.assertEqual(self.rig.ns["camera_state"], {"top": {"light": False}, "bottom": {"light": True}})

    def test_the_decision_taken_at_the_start_is_not_reversed_by_a_later_file(self):
        # Report item r1-38: a PLC process does not start sending head frames because the file changed; a restart reads it again.
        with _with_env(None):
            self.rig.write(NOT_VENDOR_FILES["plc-sim"])
            self.assertIsNotNone(self.rig.lamp("upper", True))
            self.rig.write(VENDOR_FILES["vendor-udp"], restart=False)
            self.assertIsNotNone(self.rig.lamp("upper", True))
            self.assertEqual(self.rig.sent, [])
            self.rig.restart()
            self.assertIsNone(self.rig.lamp("upper", True))
            self.assertEqual(self.rig.sent, [(HEAD_IP, HEAD_PORT, "1025q")])

    def test_a_vendor_process_stops_sending_head_frames_when_the_file_names_a_plc_backend(self):
        with _with_env(None):
            self.rig.write(VENDOR_FILES["vendor-udp"])
            self.assertIsNone(self.rig.lamp("upper", True))
            self.rig.sent.clear()
            self.rig.write(NOT_VENDOR_FILES["plc-sim"], restart=False)
            self.assertEqual(self.rig.lamp("upper", False)["code"], "lamp_no_driver")
            self.assertEqual(self.rig.sent, [])


class TestLightRoute(unittest.TestCase):
    def setUp(self):
        self.rig = Rig()
        self.addCleanup(self.rig.close)

    @staticmethod
    def body(h):
        return json.loads(h.wfile.data.decode("utf-8"))

    def test_vendor_answer_is_the_old_one(self):
        with _with_env(None):
            for target in ("upper", "lower", "both"):
                with self.subTest(target):
                    self.rig.sent.clear()
                    h = self.rig.route(target, True)
                    self.assertEqual(h.codes, [200])
                    self.assertEqual(h.headers_sent, [("Content-Type", "application/json")])
                    self.assertEqual(h.ended, 1)
                    self.assertEqual(self.body(h), {"success": True, "target": target, "state": True})

    def test_not_vendor_upper_and_both_answer_the_refusal(self):
        with _with_env(None):
            self.rig.write(NOT_VENDOR_FILES["plc-bench"])
            for target in ("upper", "top", "both"):
                for on in (True, False):
                    with self.subTest(target=target, on=on):
                        self.rig.sent.clear()
                        h = self.rig.route(target, on)
                        self.assertEqual(h.codes, [200])
                        self.assertEqual(self.body(h), {"success": False, "ok": False, "code": "lamp_no_driver", "error": NO_DRIVER,
                                                        "target": target, "state": on})
                        self.assertNotIn((HEAD_IP, HEAD_PORT, "1025q"), self.rig.sent)
                        self.assertNotIn((HEAD_IP, HEAD_PORT, "1025k"), self.rig.sent)
                        if target == "both":
                            self.assertEqual(self.rig.sent, [(GANTRY_IP, GANTRY_PORT, "10190q" if on else "10190k")])
                        else:
                            self.assertEqual(self.rig.sent, [])

    def test_not_vendor_lower_answers_success(self):
        with _with_env(None):
            self.rig.write(NOT_VENDOR_FILES["plc-bench"])
            h = self.rig.route("lower", True)
            self.assertEqual(self.body(h), {"success": True, "target": "lower", "state": True})
            self.assertEqual(self.rig.sent, [(GANTRY_IP, GANTRY_PORT, "10190q")])

    def test_a_file_that_cannot_be_told_fails_toward_not_sending(self):
        with _with_env(None):
            self.rig.write("{not json")
            h = self.rig.route("upper", True)
            self.assertFalse(self.body(h)["success"])
            self.assertEqual(self.body(h)["code"], "lamp_no_driver")
            self.assertEqual(self.rig.sent, [])


class TestStatic(unittest.TestCase):
    def test_the_vendor_head_frames_are_in_the_text_once(self):
        self.assertEqual(LAMP_TEXT.count('cmd = "1025q" if state_on else "1025k"'), 1)
        self.assertEqual(LAMP_TEXT.count("send_udp(HEAD_IP, HEAD_PORT, cmd)"), 1)
        self.assertEqual(LAMP_TEXT.count('cmd = "10190q" if state_on else "10190k"'), 1)
        self.assertEqual(LAMP_TEXT.count("send_udp(GANTRY_IP, GANTRY_PORT, cmd)"), 1)

    def test_the_decision_names_no_socket_and_sends_nothing(self):
        for name in ("head_backend_file", "decode_head_backend_bytes", "refuse_json_constant", "head_backend_nests_too_deep", "no_case_variant_names",
                     "read_head_backend_is_vendor", "head_backend_is_vendor"):
            fn = _top(name, (ast.FunctionDef,))[0]
            names = {n.id for n in ast.walk(fn) if isinstance(n, ast.Name)} | {n.attr for n in ast.walk(fn) if isinstance(n, ast.Attribute)}
            self.assertFalse({"send_udp", "socket", "sendto", "connect"} & names, name)

    def test_the_parse_refuses_the_constants_and_states_strict(self):
        # Report rank 23: the one json.loads call of the reading passes parse_constant (a function that raises) and strict=True, and the nesting scan runs before it.
        fn = _top("read_head_backend_is_vendor", (ast.FunctionDef,))[0]
        calls = [n for n in ast.walk(fn) if isinstance(n, ast.Call) and ast.get_source_segment(SOURCE, n.func) == "json.loads"]
        self.assertEqual(len(calls), 1)
        kw = {k.arg: ast.get_source_segment(SOURCE, k.value) for k in calls[0].keywords}
        self.assertEqual(kw.get("parse_constant"), "refuse_json_constant")
        self.assertEqual(kw.get("strict"), "True")
        self.assertEqual(kw.get("object_pairs_hook"), "no_case_variant_names")
        scans = [n for n in ast.walk(fn) if isinstance(n, ast.Call) and getattr(n.func, "id", "") == "head_backend_nests_too_deep"]
        self.assertEqual(len(scans), 1)
        self.assertLess(scans[0].lineno, calls[0].lineno)

    def test_the_head_send_is_behind_the_decision(self):
        fn = _top("set_camera_light", (ast.FunctionDef,))[0]
        ifs = [n for n in ast.walk(fn) if isinstance(n, ast.If) and ast.get_source_segment(SOURCE, n.test) == "head_backend_is_vendor()"]
        self.assertEqual(len(ifs), 1)
        sends = [n for n in ast.walk(ifs[0]) if isinstance(n, ast.Call) and getattr(n.func, "id", "") == "send_udp"]
        self.assertEqual(len(sends), 1)
        self.assertEqual(ast.get_source_segment(SOURCE, sends[0]), "send_udp(HEAD_IP, HEAD_PORT, cmd)")
        self.assertEqual(len([n for n in ast.walk(fn) if isinstance(n, ast.Call) and getattr(n.func, "id", "") == "send_udp"]), 2)

    def test_main_takes_the_first_reading_at_the_start(self):
        # Report item r1-38: "at its start" is main(), before the cameras and the server are started.
        fn = _top("main", (ast.FunctionDef,))[0]
        calls = [n for n in ast.walk(fn) if isinstance(n, ast.Call) and getattr(n.func, "id", "") == "head_backend_is_vendor"]
        self.assertEqual(len(calls), 1)
        started = [n for n in ast.walk(fn) if isinstance(n, ast.Call) and getattr(n.func, "id", "") == "CameraWorker"]
        self.assertTrue(started and calls[0].lineno < min(c.lineno for c in started))

    def test_the_text_is_the_section_3_6_english(self):
        self.assertIn('"Upper lamp has no driver: the vendor head board is out and the head PLC has no lamp output. "', LAMP_TEXT)
        self.assertIn('"The lamp was not switched."', LAMP_TEXT)

    def test_no_socket_is_opened_by_this_test(self):
        # The namespace's send_udp is a stub and the module is never imported, so the socket module is only named here.
        self.assertTrue(hasattr(socket, "socket"))


MUTANTS = [
    ("the vendor test accepts any backend name", "lamp", 'return head.get("backend") == "vendor-udp"', "return True"),
    ("an unreadable file is the vendor board", "lamp", "    except Exception:\n        return False\n    try:\n        text = decode_head_backend_bytes(raw)",
     "    except Exception:\n        return True\n    try:\n        text = decode_head_backend_bytes(raw)"),
    ("a file that is not JSON is the vendor board", "lamp", "    except Exception:\n        return False\n    if not isinstance(doc, dict):",
     "    except Exception:\n        return True\n    if not isinstance(doc, dict):"),
    ("the key check is dropped", "lamp", "if any(k not in HEAD_BACKEND_TOP_KEYS for k in doc):", "if False:"),
    ("a boolean schema is accepted", "lamp", "if isinstance(schema, bool) or not isinstance(schema, int) or schema != 1:",
     "if not isinstance(schema, int) or schema != 1:"),
    ("any schema is accepted", "lamp", "or schema != 1:", ":"),
    ("the head part is always sent", "lamp", "if head_backend_is_vendor():", "if True:"),
    ("the refusal is dropped", "lamp", '            refusal = {"ok": False, "code": "lamp_no_driver", "error": LAMP_NO_DRIVER_TEXT}', "            refusal = None"),
    ("the refusal has another code", "lamp", '"code": "lamp_no_driver", "error": LAMP_NO_DRIVER_TEXT}', '"code": "lamp_error", "error": LAMP_NO_DRIVER_TEXT}'),
    ("the lower lamp is refused too", "lamp", 'if target in ("lower", "bottom", "both"):', 'if target in ("lower", "bottom", "both") and head_backend_is_vendor():'),
    ("the refusal is not returned", "lamp", "    return refusal", "    return None"),
    ("the lamp state is set although nothing was sent", "lamp", '        else:\n            refusal = {', '        else:\n            camera_state["top"]["light"] = state_on\n            refusal = {'),
    ("the environment variable is ignored", "lamp", "    if env:\n        return env\n", "    if False:\n        return env\n"),
    ("the first reading is not kept (the file is read on every call)", "lamp", "    return HEAD_BACKEND_AT_START[0] and now", "    return now"),
    ("only the first reading counts (a file edited to a PLC backend is ignored)", "lamp", "    return HEAD_BACKEND_AT_START[0] and now", "    return HEAD_BACKEND_AT_START[0]"),
    ("the first reading is replaced by every later one", "lamp", "    if not HEAD_BACKEND_AT_START:\n        HEAD_BACKEND_AT_START.append(now)", "    HEAD_BACKEND_AT_START[:] = [now]"),
    ("a UTF-16 file is decoded as UTF-8", "lamp", '    if raw[:2] == b"\\xff\\xfe" or raw[:2] == b"\\xfe\\xff":\n        return raw.decode("utf-16")\n', ""),
    ("a UTF-32 file is decoded as UTF-16", "lamp", '    if raw[:4] == b"\\xff\\xfe\\x00\\x00" or raw[:4] == b"\\x00\\x00\\xfe\\xff":\n        return raw.decode("utf-32")\n', ""),
    ("names that differ only in case are accepted", "lamp", "object_pairs_hook=no_case_variant_names, ", ""),
    # Regression review rank 23 (vendor-04): the constants, the raw control characters, the empty names and the nesting.
    ("NaN, Infinity and -Infinity are accepted", "lamp", ", parse_constant=refuse_json_constant", ""),
    ("a raw control character in a string is accepted", "lamp", ", strict=True", ", strict=False"),
    ("an empty property name is accepted", "lamp", '        if name == "":\n            raise ValueError("an empty property name")\n', ""),
    ("the nesting scan is not applied", "lamp", "        if head_backend_nests_too_deep(text):\n            return False\n", ""),
    ("the nesting limit is off by one", "lamp", "            if depth > HEAD_BACKEND_MAX_DEPTH:", "            if depth >= HEAD_BACKEND_MAX_DEPTH:"),
    ("the nesting limit is raised", "lamp", "HEAD_BACKEND_MAX_DEPTH = 1024", "HEAD_BACKEND_MAX_DEPTH = 100000"),
    ("the nesting scan ignores an escape in a string", "lamp", '            elif ch == "\\\\":\n                escaped = True\n', ""),
    ("the nesting scan counts brackets inside a string", "lamp", "        elif ch == '\"':\n            in_string = True\n", ""),
    ("the case hook compares exact names", "lamp", "        if folded in spelt and spelt[folded] != name:", "        if False:"),
    ("the answer has no ok", "route", '"success": False, "ok": False, ', '"success": False, '),
    ("the refusal answers success", "route", '"success": False, "ok": False, ', '"success": True, "ok": False, '),
    ("the refusal answer has no code", "route", '"code": refusal["code"], ', ""),
    ("the refusal is not read by the route", "route", "refusal = set_camera_light(target, state)", "set_camera_light(target, state); refusal = None"),
]


def _exercise(rig):
    """The checks of the classes above, folded into one function that returns the list of what failed. Used by the mutants."""
    bad = []
    with _with_env(None):
        for text in NOT_VENDOR_FILES.values():
            rig.write(text)
            rig.sent.clear()
            rig.ns["camera_state"]["top"]["light"] = False
            r = rig.lamp("upper", True)
            if r != {"ok": False, "code": "lamp_no_driver", "error": NO_DRIVER} or rig.sent or rig.ns["camera_state"]["top"]["light"]:
                bad.append("upper under a non-vendor file")
            rig.sent.clear()
            r = rig.lamp("both", True)
            if r is None or r.get("code") != "lamp_no_driver" or rig.sent != [(GANTRY_IP, GANTRY_PORT, "10190q")]:
                bad.append("both under a non-vendor file")
            rig.sent.clear()
            if rig.lamp("lower", False) is not None or rig.sent != [(GANTRY_IP, GANTRY_PORT, "10190k")]:
                bad.append("lower under a non-vendor file")
            h = rig.route("upper", True)
            body = json.loads(h.wfile.data.decode("utf-8"))
            if body != {"success": False, "ok": False, "code": "lamp_no_driver", "error": NO_DRIVER, "target": "upper", "state": True}:
                bad.append("the route's refusal answer")
        for text in VENDOR_FILES.values():
            rig.write(text)
            rig.sent.clear()
            if rig.lamp("both", True) is not None or rig.sent != [(HEAD_IP, HEAD_PORT, "1025q"), (GANTRY_IP, GANTRY_PORT, "10190q")]:
                bad.append("both under a vendor file")
            h = rig.route("upper", False)
            if json.loads(h.wfile.data.decode("utf-8")) != {"success": True, "target": "upper", "state": False}:
                bad.append("the route's vendor answer")
        rig.write("", raw=b"\xc3\x28")
        if rig.is_vendor():
            bad.append("bytes that are not UTF-8")
        for name, raw in VENDOR_BYTES.items():
            rig.write("", raw=raw)
            if not rig.is_vendor():
                bad.append("a vendor file in " + name)
        for name, raw in NOT_VENDOR_BYTES.items():
            rig.write("", raw=raw)
            if rig.is_vendor():
                bad.append("a not-vendor file in " + name)
        rig.write(VENDOR_FILES["vendor-udp"])
        if not rig.is_vendor():
            bad.append("the first reading, vendor")
        rig.write(NOT_VENDOR_FILES["plc-sim"], restart=False)
        if rig.is_vendor():
            bad.append("a later reading that names a PLC backend")
        rig.write(NOT_VENDOR_FILES["plc-sim"])
        if rig.is_vendor():
            bad.append("the first reading, a PLC backend")
        rig.write(VENDOR_FILES["vendor-udp"], restart=False)
        if rig.is_vendor():
            bad.append("a later vendor file after a PLC first reading")
        rig.restart()
        os.remove(rig.beside())
        os.mkdir(rig.beside())
        if rig.is_vendor():
            bad.append("a directory where the file is expected")
        os.rmdir(rig.beside())
        other = os.path.join(rig.dir.name, "elsewhere.json")
        with open(other, "w", encoding="utf-8") as f:
            f.write(NOT_VENDOR_FILES["plc-sim"])
        rig.write(VENDOR_FILES["vendor-udp"])
        for row in SAMPLES:
            rig.write("", raw=sample_bytes(row))
            if rig.is_vendor() != row["vendor"]:
                bad.append("the sample " + row["name"])
        old_limit = sys.getrecursionlimit()
        sys.setrecursionlimit(max(old_limit, 20000))  # what refuses a deep file must be the scan, not the parser (3.8 refuses from about 1000 levels, 3.13 does not)
        try:
            for levels, want in ((20, True), (900, True), (1025, False), (2000, False)):
                rig.write(nested(levels))
                if rig.is_vendor() != want:
                    bad.append("a file nested %d levels" % levels)
        finally:
            sys.setrecursionlimit(old_limit)
        scan = rig.ns["head_backend_nests_too_deep"]
        if (scan(nested(1024)) or not scan(nested(1025)) or scan('{"a":"' + "[" * 3000 + '"}') or scan('{"a":"x\\"' + "[" * 2000 + '"}')
                or not scan('{"a":"x\\\\"' + "[" * 1100 + "}")):
            bad.append("the nesting scan")
        rig.write(VENDOR_FILES["vendor-udp"])
    rig.restart()
    with _with_env(other):
        if rig.is_vendor():
            bad.append("the environment variable's file")
    return bad


class TestMutants(unittest.TestCase):
    def test_the_unmutated_text_passes_the_folded_checks(self):
        rig = Rig()
        self.addCleanup(rig.close)
        self.assertEqual(_exercise(rig), [])

    def test_each_mutant_applies_once_and_is_caught(self):
        for name, kind, old, new in MUTANTS:
            with self.subTest(name):
                src = LAMP_TEXT if kind == "lamp" else ROUTE_TEXT
                self.assertEqual(src.count(old), 1, "the mutant's text is not in the code exactly once")
                mutated = src.replace(old, new)
                try:
                    rig = Rig(lamp_text=mutated if kind == "lamp" else None, route_text=mutated if kind == "route" else None)
                except Exception:
                    continue  # a mutant that no longer compiles or runs is caught
                try:
                    try:
                        bad = _exercise(rig)
                    except Exception:
                        bad = ["threw"]
                finally:
                    rig.close()
                self.assertTrue(bad, "mutant not caught: " + name)


if __name__ == "__main__":
    unittest.main()
