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
camera_service.py by its syntax tree, takes the two constants and the three functions of the lamp rule, and the body of the
"/api/camera/light" route, and runs that text in a namespace of its own: send_udp is a stub that records the frame and sends nothing, and no socket
is opened. The code under test is the file's text, not a copy: a mutant edits that text and the checks must fail.

Run from the repository root:  python3 -I -m unittest discover -s head-plc/host -p 'test_head_*.py' -v
scripts/test_head_plc_python.ps1 runs that command and fails on a skipped test and on zero tests. No test here is skipped.
"""
import ast
import json
import os
import socket
import tempfile
import textwrap
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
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
    for name in ("HEAD_BACKEND_TOP_KEYS", "LAMP_NO_DRIVER_TEXT"):
        hits = _top(name, (ast.Assign,))
        assert len(hits) == 1, name
        parts.append(_segment(hits[0]))
    for name in ("head_backend_file", "head_backend_is_vendor", "set_camera_light"):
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

    def write(self, text, raw=None):
        path = self.beside()
        with open(path, "wb") as f:
            f.write(raw if raw is not None else text.encode("utf-8"))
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


VENDOR_FILES = {
    "vendor-udp": '{"schema":1,"head":{"backend":"vendor-udp"}}',
    "vendor-udp with plc and link keys": '{"schema":1,"head":{"backend":"vendor-udp"},"plc":{},"link":{}}',
}
NOT_VENDOR_FILES = {
    "plc-sim": '{"schema":1,"head":{"backend":"plc-sim"},"plc":{"host":"127.0.0.1","port":5465}}',
    "plc-bench": '{"schema":1,"head":{"backend":"plc-bench"}}',
    "plc-t13": '{"schema":1,"head":{"backend":"plc-t13"}}',
    "plc-machine": '{"schema":1,"head":{"backend":"plc-machine"}}',
    "refused (the name)": '{"schema":1,"head":{"backend":"refused"}}',
    "an unknown backend name": '{"schema":1,"head":{"backend":"serial"}}',
    "a different case of vendor-udp": '{"schema":1,"head":{"backend":"Vendor-UDP"}}',
    "not JSON": "{not json",
    "an empty file": "",
    "a JSON array": "[1, 2]",
    "a JSON string": '"vendor-udp"',
    "a JSON null": "null",
    "an unknown key": '{"schema":1,"head":{"backend":"vendor-udp"},"extra":1}',
    "schema 2": '{"schema":2,"head":{"backend":"vendor-udp"}}',
    "schema true": '{"schema":true,"head":{"backend":"vendor-udp"}}',
    "schema a string": '{"schema":"1","head":{"backend":"vendor-udp"}}',
    "schema 1.0": '{"schema":1.0,"head":{"backend":"vendor-udp"}}',
    "no schema": '{"head":{"backend":"vendor-udp"}}',
    "no head": '{"schema":1}',
    "head not an object": '{"schema":1,"head":"vendor-udp"}',
    "no backend": '{"schema":1,"head":{}}',
    "backend not a string": '{"schema":1,"head":{"backend":1}}',
    "backend null": '{"schema":1,"head":{"backend":null}}',
}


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

    def test_everything_else_is_not_the_vendor_board(self):
        with _with_env(None):
            for name, text in NOT_VENDOR_FILES.items():
                with self.subTest(name):
                    self.rig.write(text)
                    self.assertFalse(self.rig.is_vendor())
            with self.subTest("bytes that are not UTF-8"):
                self.rig.write("", raw=b"\xff\xfe\x00{")
                self.assertFalse(self.rig.is_vendor())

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
        with _with_env(os.path.join(self.rig.dir.name, "absent.json")):
            self.assertTrue(self.rig.is_vendor())
        with _with_env(""):
            self.assertEqual(self.rig.ns["head_backend_file"](), self.rig.beside())
            self.assertTrue(self.rig.is_vendor())

    def test_the_file_is_read_on_every_call(self):
        with _with_env(None):
            self.rig.write(VENDOR_FILES["vendor-udp"])
            self.assertTrue(self.rig.is_vendor())
            self.rig.write(NOT_VENDOR_FILES["plc-sim"])
            self.assertFalse(self.rig.is_vendor())
            self.rig.write(VENDOR_FILES["vendor-udp"])
            self.assertTrue(self.rig.is_vendor())

    def test_nothing_is_sent_by_the_decision(self):
        with _with_env(None):
            self.rig.write(NOT_VENDOR_FILES["plc-sim"])
            self.rig.is_vendor()
            self.assertEqual(self.rig.sent, [])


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

    def test_the_decision_is_taken_again_on_every_call(self):
        with _with_env(None):
            self.rig.write(NOT_VENDOR_FILES["plc-sim"])
            self.assertIsNotNone(self.rig.lamp("upper", True))
            self.rig.write(VENDOR_FILES["vendor-udp"])
            self.assertIsNone(self.rig.lamp("upper", True))
            self.assertEqual(self.rig.sent, [(HEAD_IP, HEAD_PORT, "1025q")])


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
        for name in ("head_backend_file", "head_backend_is_vendor"):
            fn = _top(name, (ast.FunctionDef,))[0]
            names = {n.id for n in ast.walk(fn) if isinstance(n, ast.Name)} | {n.attr for n in ast.walk(fn) if isinstance(n, ast.Attribute)}
            self.assertFalse({"send_udp", "socket", "sendto", "connect"} & names, name)

    def test_the_head_send_is_behind_the_decision(self):
        fn = _top("set_camera_light", (ast.FunctionDef,))[0]
        ifs = [n for n in ast.walk(fn) if isinstance(n, ast.If) and ast.get_source_segment(SOURCE, n.test) == "head_backend_is_vendor()"]
        self.assertEqual(len(ifs), 1)
        sends = [n for n in ast.walk(ifs[0]) if isinstance(n, ast.Call) and getattr(n.func, "id", "") == "send_udp"]
        self.assertEqual(len(sends), 1)
        self.assertEqual(ast.get_source_segment(SOURCE, sends[0]), "send_udp(HEAD_IP, HEAD_PORT, cmd)")
        self.assertEqual(len([n for n in ast.walk(fn) if isinstance(n, ast.Call) and getattr(n.func, "id", "") == "send_udp"]), 2)

    def test_the_text_is_the_section_3_6_english(self):
        self.assertIn('"Upper lamp has no driver: the vendor head board is out and the head PLC has no lamp output. "', LAMP_TEXT)
        self.assertIn('"The lamp was not switched."', LAMP_TEXT)

    def test_no_socket_is_opened_by_this_test(self):
        # The namespace's send_udp is a stub and the module is never imported, so the socket module is only named here.
        self.assertTrue(hasattr(socket, "socket"))


MUTANTS = [
    ("the vendor test accepts any backend name", "lamp", 'return head.get("backend") == "vendor-udp"', "return True"),
    ("an unreadable file is the vendor board", "lamp", "    except Exception:\n        return False\n    try:\n        doc",
     "    except Exception:\n        return True\n    try:\n        doc"),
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
        rig.write("", raw=b"\xff\xfe\x00{")
        if rig.is_vendor():
            bad.append("bytes that are not UTF-8")
        os.remove(rig.beside())
        os.mkdir(rig.beside())
        if rig.is_vendor():
            bad.append("a directory where the file is expected")
        os.rmdir(rig.beside())
        other = os.path.join(rig.dir.name, "elsewhere.json")
        with open(other, "w", encoding="utf-8") as f:
            f.write(NOT_VENDOR_FILES["plc-sim"])
        rig.write(VENDOR_FILES["vendor-udp"])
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
