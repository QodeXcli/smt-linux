#!/usr/bin/env python3
"""test_net_guard.py: the rule that keeps the Python tests on loopback is checked, not remembered (regression review, group sidecar, rank 40).

THE RULE (head-plc/host/loopback_only.py, head-plc/host/net_guard.py). Every test_*.py or gen_*.py file under head-plc/ that can open a
socket imports loopback_only, directly or through another test module that does. "Can open a socket" is read from the syntax tree: the file
imports socket (or socketserver, http, urllib, asyncio, ssl), imports a local module that can, or names one as a string (a load by path or
by name, as test_head_arb_model.py loads head_link_service.py). A production module (plc_link, mock_plc, plc_bench, plc_probe,
head_link_service and the rest) never imports net_guard or loopback_only.

WHAT THIS FILE CHECKS.
  * scan() on fabricated sources: each way a file can reach a socket is found, a file with the import is passed, and a production file that
    imports the guard is found. A mutant of the scan that stops seeing one of these fails here.
  * the real files: scan() finds nothing unguarded and no production file that imports the guard.
  * each file that must install the guard is loaded alone in a fresh interpreter (python3 -I, no script directory, the file's own path set-up
    and nothing else) and net_guard must then be installed with every method it wraps. This is what "run alone" means: a file that works
    only after another test module has been imported fails here.
Nothing here opens a socket or sends anything. Not a safety function; it keeps the tests on loopback and says nothing about a PLC, a board or
the machine. Standing residuals unchanged: the E-stop is single-channel and needs a person.

Run from the repository root:  python3 -I head-plc/host/test_net_guard.py
"""
import ast
import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import loopback_only  # noqa: E402,F401  (this file is held to its own rule)
import net_guard  # noqa: E402

ROOT = os.path.normpath(os.path.join(HERE, os.pardir, os.pardir))
HEAD_PLC = os.path.join(ROOT, "head-plc")

SOCKET_STEMS = frozenset(("socket", "socketserver", "http", "urllib", "asyncio", "ssl"))
GUARD_STEMS = frozenset(("net_guard", "loopback_only"))


def is_test_or_generator(stem):
    return stem.startswith(("test_", "gen_"))


def _facts(source):
    """The top-level module names that `source` imports (anywhere in it, a late import in a function included) and its short string
    constants, which stand for a module loaded by name or path."""
    tree = ast.parse(source)
    imports, strings = set(), set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for alias in node.names:
                imports.add(alias.name.split(".")[0])
        elif isinstance(node, ast.ImportFrom):
            if node.module and node.level == 0:
                imports.add(node.module.split(".")[0])
        elif isinstance(node, ast.Constant) and isinstance(node.value, str) and len(node.value) <= 80 and not any(c.isspace() for c in node.value):
            strings.add(node.value)
    return imports, strings


def _names_stem(strings, stem):
    """True when a string constant is the stem, or a file name or path that ends in <stem>.py."""
    for value in strings:
        value = value.replace("\\", "/")
        if value == stem or value == stem + ".py" or value.endswith("/" + stem + ".py"):
            return True
    return False


def scan(sources):
    """`sources` maps a module stem to its source text. Returns a dict:
        capable      the stems that can open a socket (the base stems, and every module that imports or names one)
        must_install the test and generator stems among them
        installs     the test and generator stems that import loopback_only, directly or through another that does
        unguarded    (stem, why) for each must_install stem that is not in installs
        prod_guard   the production stems (neither test nor generator, neither guard) that import net_guard or loopback_only"""
    facts = {stem: _facts(text) for stem, text in sources.items()}
    reach = {}                                  # stem -> why it can open a socket
    changed = True
    while changed:
        changed = False
        for stem, (imports, strings) in facts.items():
            if stem in GUARD_STEMS or stem in reach:
                continue
            for other in sorted(imports | set(s for s in sources if _names_stem(strings, s)) | set(b for b in SOCKET_STEMS if _names_stem(strings, b))):
                if other in SOCKET_STEMS or other in reach:
                    reach[stem] = other
                    changed = True
                    break
    installs = set()
    changed = True
    while changed:
        changed = False
        for stem, (imports, _strings) in facts.items():
            if stem in installs or not is_test_or_generator(stem) or stem in GUARD_STEMS:
                continue
            if "loopback_only" in imports or any(other in installs for other in imports):
                installs.add(stem)
                changed = True
    must = sorted(stem for stem in reach if is_test_or_generator(stem))
    return {
        "capable": sorted(reach),
        "must_install": must,
        "installs": sorted(installs),
        "unguarded": [(stem, "reaches %s" % reach[stem]) for stem in must if stem not in installs],
        "prod_guard": sorted(stem for stem, (imports, _s) in facts.items()
                             if not is_test_or_generator(stem) and stem not in GUARD_STEMS and imports & GUARD_STEMS),
    }


def real_sources():
    """Every .py under head-plc/ (not __pycache__), and the sidecar at the repository root, by stem."""
    found = {}
    for base, dirs, files in os.walk(HEAD_PLC):
        dirs[:] = [d for d in dirs if d != "__pycache__"]
        for name in sorted(files):
            if name.endswith(".py"):
                with open(os.path.join(base, name), encoding="utf-8") as handle:
                    stem = name[:-3]
                    if stem in found:
                        raise AssertionError("two modules named %s under head-plc/: the scan reads modules by stem" % stem)
                    found[stem] = handle.read()
    with open(os.path.join(ROOT, "head_link_service.py"), encoding="utf-8") as handle:
        found["head_link_service"] = handle.read()
    return found


def path_of(stem):
    for base, dirs, files in os.walk(HEAD_PLC):
        dirs[:] = [d for d in dirs if d != "__pycache__"]
        if stem + ".py" in files:
            return os.path.join(base, stem + ".py")
    raise AssertionError("no file for " + stem)


class ScanLogicTests(unittest.TestCase):
    """scan() on sources written here. A mutant of the scan that misses one of these ways fails the test that names it."""

    def flagged(self, test_source, **others):
        sources = dict(others)
        sources["test_x"] = test_source
        return [stem for stem, _why in scan(sources)["unguarded"]]

    def test_a_test_that_imports_socket_without_the_guard_is_found_and_with_it_is_passed(self):
        self.assertEqual(self.flagged("import socket\n"), ["test_x"])
        self.assertEqual(self.flagged("import socket\nimport loopback_only\n"), [])

    def test_every_way_of_naming_the_module_is_seen(self):
        for source in ("import socket as s\n", "from socket import socket\n", "from socket import *\n", "import socket.foo\n",
                       "def f():\n    import socket\n", "import os, socket\n", "import ssl\n", "import socketserver\n", "import asyncio\n",
                       "import http.client\n", "from urllib import request\n"):
            self.assertEqual(self.flagged(source), ["test_x"], source)

    def test_a_module_named_by_string_is_seen(self):
        self.assertEqual(self.flagged("import importlib\nm = importlib.import_module('socket')\n"), ["test_x"])
        self.assertEqual(self.flagged("import os\nPATH = os.path.join(HERE, 'plc_link.py')\n", plc_link="import socket\n"), ["test_x"])
        self.assertEqual(self.flagged("spec_from_file_location('plc_link', SCRIPT)\n", plc_link="import socket\n"), ["test_x"])

    def test_a_local_module_that_opens_sockets_makes_the_importer_capable_transitively(self):
        sources = {"mock_plc": "import socket\n", "mock_plc_serve": "import mock_plc\n", "gen_x": "import mock_plc_serve\n"}
        self.assertEqual([stem for stem, _ in self.scan_with("import mock_plc_serve\n", **sources)["unguarded"]], ["gen_x", "test_x"])

    def scan_with(self, test_source, **others):
        sources = dict(others)
        sources["test_x"] = test_source
        return scan(sources)

    def test_a_test_that_imports_a_guarded_test_module_is_guarded_through_it(self):
        report = self.scan_with("import test_base\n", test_base="import socket\nimport loopback_only\n")
        self.assertEqual(report["unguarded"], [])
        self.assertEqual(report["installs"], ["test_base", "test_x"])

    def test_a_guard_import_by_a_module_that_is_not_a_test_does_not_guard_its_importer(self):
        # plc_link is production: a test that imports it is not guarded by plc_link importing the guard.
        report = self.scan_with("import plc_link\n", plc_link="import socket\nimport loopback_only\n")
        self.assertEqual([stem for stem, _ in report["unguarded"]], ["test_x"])
        self.assertEqual(report["prod_guard"], ["plc_link"])

    def test_a_test_with_no_socket_in_reach_is_left_alone(self):
        self.assertEqual(self.flagged("import os\nimport unittest\nimport helper\n", helper="import json\n"), [])
        self.assertEqual(self.flagged("x = 'a long sentence that names plc_link.py in prose'\n", plc_link="import socket\n"), [])

    def test_a_production_module_that_imports_the_guard_is_found(self):
        for name in ("net_guard", "loopback_only"):
            report = self.scan_with("import loopback_only\n", plc_link="import socket\nimport %s\n" % name)
            self.assertEqual(report["prod_guard"], ["plc_link"], name)
        self.assertEqual(self.scan_with("import loopback_only\n", plc_link="import socket\n")["prod_guard"], [])

    def test_the_guard_modules_themselves_are_neither_capable_nor_production(self):
        report = scan({"net_guard": "import socket\n", "loopback_only": "import net_guard\n", "test_x": "import loopback_only\n"})
        self.assertEqual(report["capable"], [])
        self.assertEqual(report["prod_guard"], [])
        self.assertEqual(report["unguarded"], [])


class RealFilesTests(unittest.TestCase):
    def test_the_scan_sees_the_files_it_is_meant_to_guard(self):
        # A scan that found nothing would pass the next test for the wrong reason. These are the files the report and the entry name.
        report = scan(real_sources())
        for stem in ("test_head_mock_serve", "test_mock_plc", "test_plc_link", "gen_stop_leg_vectors", "test_head_stop_leg_vectors",
                     "test_head_camera_lamp", "test_head_link_service", "test_head_link_review", "test_head_arb_model", "test_plc_probe",
                     "test_plc_bench", "test_gen_axis_blocks"):          # the last loads check_il_parity, which loads mock_plc by path
            self.assertIn(stem, report["must_install"], stem)
        for stem in ("plc_link", "mock_plc", "mock_plc_serve", "plc_probe", "plc_bench", "head_link_service"):
            self.assertIn(stem, report["capable"], stem)
            self.assertNotIn(stem, report["installs"])
        for stem in ("gen_axis_blocks", "regmap_check"):
            self.assertNotIn(stem, report["capable"], stem)

    def test_every_test_and_generator_that_can_open_a_socket_imports_loopback_only(self):
        self.assertEqual(scan(real_sources())["unguarded"], [],
                         "add `import loopback_only` (after the sys.path set-up) to each of these files: head-plc/host/loopback_only.py says why")

    def test_no_production_module_imports_the_guard(self):
        self.assertEqual(scan(real_sources())["prod_guard"], [],
                         "plc_link.py and its kin run against the real PLC address under plc-bench; a guard installed by their import would refuse it")


class RunAloneTests(unittest.TestCase):
    """Each file that must install the guard, loaded alone in a fresh interpreter by its path, with only the set-up the file does itself."""
    DRIVER = (
        "import importlib.util, os, sys\n"
        "path = sys.argv[1]\n"
        "spec = importlib.util.spec_from_file_location('under_check', path)\n"
        "module = importlib.util.module_from_spec(spec)\n"
        "sys.modules['under_check'] = module\n"
        "spec.loader.exec_module(module)\n"
        "guard = sys.modules.get('net_guard')\n"
        "print('NAMES ' + (','.join(guard.installed_names()) if guard is not None and guard.installed() else 'NOT-INSTALLED'))\n"
    )

    def test_each_file_alone_installs_the_guard_on_every_method_it_wraps(self):
        import socket
        wanted = ",".join(sorted(name for name in net_guard.GUARDED if hasattr(socket.socket, name)))
        self.assertIn("connect", wanted)
        must = scan(real_sources())["must_install"]
        self.assertGreaterEqual(len(must), 12, must)
        for stem in must:
            proc = subprocess.run([sys.executable, "-I", "-c", self.DRIVER, path_of(stem)], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  universal_newlines=True, timeout=120, cwd=tempfile.gettempdir())
            self.assertEqual(proc.returncode, 0, "%s alone: %s" % (stem, proc.stderr[-600:]))
            lines = [line for line in proc.stdout.splitlines() if line.startswith("NAMES ")]
            self.assertEqual(lines, ["NAMES " + wanted], "%s alone: %s %s" % (stem, proc.stdout[-300:], proc.stderr[-300:]))


if __name__ == "__main__":
    unittest.main()
