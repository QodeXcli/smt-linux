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
  * (re-review of fix chain 2, item 14) the EXIT CHECK: NonLoopbackAddress is an AssertionError, which a broad `except Exception` in a worker
    swallows (the sidecar's HeadLink._run_link does, as "link pass failed"), so the guard refuses and the test sees only a link that never
    comes up. loopback_only now also registers an atexit function that ends the process with exit code 70 and prints the refusals when
    net_guard.refused() holds an entry that was not made on purpose (inside `with net_guard.expected_refusals():`, which is how the guard's own
    tests refuse). The log object is tested on fresh instances; the check itself is tested in fresh interpreters: a worker thread that
    swallows a refused connect to 192.0.2.1 (TEST-NET-1, never routed, refused before any connect), and the real HeadLink worker aimed at it,
    end with exit 70; controls end with 0; and hand-made mutants of net_guard.py / loopback_only.py that stop the check from working end with 0,
    which is the failure of the assertion that kills them.
Nothing here sends anything to a machine address. Not a safety function; it keeps the tests on loopback and says nothing about a PLC, a board or
the machine. Standing residuals unchanged: the E-stop is single-channel and needs a person.

Run from the repository root:  python3 -I head-plc/host/test_net_guard.py
"""
import ast
import os
import shutil
import subprocess
import sys
import tempfile
import threading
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
        "print('EXITCHECK ' + ('yes' if guard is not None and guard.exit_check_installed() else 'no'))\n"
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
            checks = [line for line in proc.stdout.splitlines() if line.startswith("EXITCHECK ")]
            self.assertEqual(checks, ["EXITCHECK yes"], "%s alone installs the guard but not the exit check: %s" % (stem, proc.stdout[-300:]))


class RefusalLogTests(unittest.TestCase):
    """The log object on fresh instances. Nothing here touches the process-wide log, so these tests cannot trip the exit check."""

    def test_an_entry_is_unexpected_unless_the_marking_thread_made_it_inside_the_block(self):
        log = net_guard.RefusalLog()
        log.add("socket.connect", "192.0.2.1")
        with log.expecting():
            log.add("socket.sendto", "192.0.2.2")
        log.add("socket.connect_ex", "192.0.2.3")
        self.assertEqual(log.all(), [("socket.connect", "192.0.2.1"), ("socket.sendto", "192.0.2.2"), ("socket.connect_ex", "192.0.2.3")])
        self.assertEqual(log.unexpected(), [("socket.connect", "192.0.2.1"), ("socket.connect_ex", "192.0.2.3")])

    def test_an_entry_made_by_another_thread_inside_the_block_stays_unexpected(self):
        # The thread filter: a worker that swallows a refusal while the test thread sits in its own block is not excused by that block.
        log = net_guard.RefusalLog()
        with log.expecting():
            log.add("socket.connect", "192.0.2.1")
            worker = threading.Thread(target=lambda: log.add("socket.connect", "192.0.2.9"), name="worker")
            worker.start()
            worker.join()
        self.assertEqual(log.unexpected(), [("socket.connect", "192.0.2.9")])

    def test_the_marking_survives_an_exception_in_the_block_and_nested_blocks(self):
        log = net_guard.RefusalLog()
        with self.assertRaises(RuntimeError):
            with log.expecting():
                log.add("socket.connect", "192.0.2.1")
                raise RuntimeError("test")
        with log.expecting():
            with log.expecting():
                log.add("socket.connect", "192.0.2.2")
            log.add("socket.connect", "192.0.2.3")
        self.assertEqual(log.unexpected(), [])
        self.assertEqual(len(log.all()), 3)

    def test_an_entry_made_before_a_block_is_not_marked_by_it(self):
        log = net_guard.RefusalLog()
        log.add("socket.connect", "192.0.2.1")
        with log.expecting():
            pass
        self.assertEqual(log.unexpected(), [("socket.connect", "192.0.2.1")])

    def test_the_report_is_empty_when_all_is_expected_and_names_what_host_and_thread_otherwise(self):
        log = net_guard.RefusalLog()
        self.assertEqual(log.report(), "")
        with log.expecting():
            log.add("socket.connect", "192.0.2.1")
        self.assertEqual(log.report(), "")
        worker = threading.Thread(target=lambda: log.add("socket.sendto", "192.0.2.7", "somefile.py:42"), name="swallowing-worker")
        worker.start()
        worker.join()
        text = log.report()
        for needle in ("NET GUARD", "socket.sendto", "192.0.2.7", "swallowing-worker", "somefile.py:42", "expected_refusals"):
            self.assertIn(needle, text)
        self.assertNotIn("192.0.2.1", text, "an expected entry is not reported")

    def test_the_process_wide_functions_use_one_log(self):
        before = len(net_guard.refused())
        with net_guard.expected_refusals():
            with self.assertRaises(net_guard.NonLoopbackAddress):
                net_guard.require_loopback("192.0.2.1", "test_net_guard.RefusalLogTests")
        self.assertEqual(len(net_guard.refused()), before + 1)
        self.assertNotIn(("test_net_guard.RefusalLogTests", "192.0.2.1"), net_guard.unexpected_refusals())


class ExitCheckTests(unittest.TestCase):
    """The exit check, in fresh interpreters (python3 -I -c): a refusal that nobody looked at ends the process with exit code 70.
    Every address used here is 192.0.2.1 (TEST-NET-1, RFC 5737: never routed), and the guard refuses it before any connect."""

    HEADER = "GUARD_DIR = %r\nROOT_DIR = %r\n"
    PRELUDE = (
        "import importlib.util, os, socket, sys, threading, time\n"
        "sys.path.insert(0, GUARD_DIR)\n"
        "import loopback_only\n"
        "import net_guard\n"
    )
    # A worker that does what HeadLink._run_link does with an exception: it catches Exception and goes on.
    SWALLOW = (
        "def worker():\n"
        "    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)\n"
        "    try:\n"
        "        s.connect(('192.0.2.1', 1502))\n"
        "    except Exception:\n"
        "        print('SWALLOWED')\n"
        "    finally:\n"
        "        s.close()\n"
        "t = threading.Thread(target=worker, name='swallowing-worker')\n"
        "t.start()\n"
        "t.join()\n"
        "print('DONE')\n"
    )
    # The real worker of the sidecar, aimed at 192.0.2.1 under the guard, as the report's scenario has it.
    REAL_WORKER = (
        "spec = importlib.util.spec_from_file_location('head_link_service', os.path.join(ROOT_DIR, 'head_link_service.py'))\n"
        "hl = importlib.util.module_from_spec(spec)\n"
        "sys.modules['head_link_service'] = hl\n"
        "spec.loader.exec_module(hl)\n"
        "plc = hl.load_plc_link()\n"
        "sc = hl.Sidecar('plc-bench', os.getpid(), clock=time.monotonic)\n"
        "link = hl.build_head_link(plc, sc, '192.0.2.1', 1502)\n"
        "link.start()\n"
        "end = time.monotonic() + 10.0\n"
        "while time.monotonic() < end and sc.counts['link_pass_error'] < 1:\n"
        "    time.sleep(0.02)\n"
        "link.stop_threads()\n"
        "print('LINK_PASS_ERRORS %d LINK %s' % (sc.counts['link_pass_error'], link.hl_state))\n"
    )
    CLEAN = "print('CLEAN')\n"
    ON_PURPOSE = (
        "with net_guard.expected_refusals():\n"
        "    try:\n"
        "        net_guard.require_loopback('192.0.2.1', 'on purpose')\n"
        "    except AssertionError:\n"
        "        print('REFUSED ON PURPOSE')\n"
        "print('DONE')\n"
    )
    EXCUSED_BY_ANOTHER_THREAD = (
        "def worker():\n"
        "    try:\n"
        "        net_guard.require_loopback('192.0.2.1', 'worker')\n"
        "    except Exception:\n"
        "        print('SWALLOWED')\n"
        "with net_guard.expected_refusals():\n"
        "    t = threading.Thread(target=worker, name='swallowing-worker')\n"
        "    t.start()\n"
        "    t.join()\n"
        "print('DONE')\n"
    )
    FAILED_RUN_AND_REFUSAL = SWALLOW + "sys.exit(3)\n"
    FAILED_RUN_ONLY = "sys.exit(3)\n"

    def run_driver(self, body, guard_dir=HERE):
        code = (self.HEADER % (guard_dir, ROOT)) + self.PRELUDE + body
        return subprocess.run([sys.executable, "-I", "-c", code], stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
                              timeout=90, cwd=tempfile.gettempdir())

    def test_the_exit_code_is_70(self):
        self.assertEqual(net_guard.NET_GUARD_EXIT, 70)

    def test_a_worker_that_swallows_a_refused_connect_ends_the_process_with_exit_70_and_names_the_address(self):
        proc = self.run_driver(self.SWALLOW)
        self.assertIn("SWALLOWED", proc.stdout, "control: the worker did swallow the refusal; " + proc.stderr[-300:])
        self.assertIn("DONE", proc.stdout, "control: the body finished by itself and was not killed")
        self.assertEqual(proc.returncode, net_guard.NET_GUARD_EXIT, proc.stderr[-600:])
        for needle in ("NET GUARD", "socket.connect", "192.0.2.1", "swallowing-worker"):
            self.assertIn(needle, proc.stderr)

    def test_the_real_head_link_worker_aimed_at_a_machine_address_ends_the_process_with_exit_70(self):
        proc = self.run_driver(self.REAL_WORKER)
        counted = [line for line in proc.stdout.splitlines() if line.startswith("LINK_PASS_ERRORS ")]
        self.assertEqual(len(counted), 1, proc.stdout + proc.stderr[-600:])
        self.assertRegex(counted[0], r"^LINK_PASS_ERRORS [1-9][0-9]* LINK down$", "control: the worker swallowed it as a failed link pass")
        self.assertEqual(proc.returncode, net_guard.NET_GUARD_EXIT, proc.stderr[-600:])
        self.assertIn("192.0.2.1", proc.stderr)

    def test_a_run_with_no_refusal_ends_with_exit_0(self):
        proc = self.run_driver(self.CLEAN)
        self.assertEqual((proc.returncode, proc.stdout.strip(), proc.stderr), (0, "CLEAN", ""))

    def test_a_refusal_made_on_purpose_inside_expected_refusals_ends_with_exit_0(self):
        proc = self.run_driver(self.ON_PURPOSE)
        self.assertEqual((proc.returncode, proc.stderr), (0, ""), proc.stderr[-300:])
        self.assertIn("REFUSED ON PURPOSE", proc.stdout)

    def test_a_block_in_the_test_thread_does_not_excuse_a_worker_thread(self):
        proc = self.run_driver(self.EXCUSED_BY_ANOTHER_THREAD)
        self.assertIn("SWALLOWED", proc.stdout)
        self.assertEqual(proc.returncode, net_guard.NET_GUARD_EXIT, proc.stderr[-600:])

    def test_a_failed_run_keeps_its_own_exit_code_unless_a_refusal_was_swallowed(self):
        self.assertEqual(self.run_driver(self.FAILED_RUN_ONLY).returncode, 3)
        self.assertEqual(self.run_driver(self.FAILED_RUN_AND_REFUSAL).returncode, net_guard.NET_GUARD_EXIT)

    # ---- the mutants: private copies of the two guard files that stop the check from working. Each must make the driver of the test that
    # names it end the way the unguarded run ends, which is the failure of that test's assertion.
    def mutant_dir(self, filename, old, new):
        directory = tempfile.mkdtemp(prefix="net_guard_mutant_")
        self.addCleanup(shutil.rmtree, directory, True)
        for name in ("net_guard.py", "loopback_only.py"):
            with open(os.path.join(HERE, name), encoding="utf-8") as handle:
                text = handle.read()
            if name == filename:
                self.assertEqual(text.count(old), 1, "the mutant's source text is not in %s exactly once: %r" % (name, old))
                text = text.replace(old, new)
            with open(os.path.join(directory, name), "w", encoding="utf-8", newline="\n") as handle:
                handle.write(text)
        return directory

    def test_mutant_the_exit_check_is_not_installed(self):
        proc = self.run_driver(self.SWALLOW, self.mutant_dir("loopback_only.py", "net_guard.install_exit_check()", "pass"))
        self.assertEqual(proc.returncode, 0, "the test above would fail on this mutant")

    def test_mutant_the_exit_does_not_force_the_exit_code(self):
        proc = self.run_driver(self.SWALLOW, self.mutant_dir("net_guard.py", "os._exit(NET_GUARD_EXIT)", "pass"))
        self.assertEqual(proc.returncode, 0, "the test above would fail on this mutant")

    def test_mutant_the_unexpected_entries_are_always_none(self):
        proc = self.run_driver(self.SWALLOW, self.mutant_dir("net_guard.py", "return [e for e in self._entries if not e[5]]", "return []"))
        self.assertEqual(proc.returncode, 0, "the test above would fail on this mutant")

    def test_mutant_the_refusal_is_not_recorded(self):
        proc = self.run_driver(self.SWALLOW, self.mutant_dir("net_guard.py", "_log.add(what, host, _where())", "pass"))
        self.assertEqual(proc.returncode, 0, "the test above would fail on this mutant")

    def test_mutant_a_block_excuses_every_thread(self):
        proc = self.run_driver(self.EXCUSED_BY_ANOTHER_THREAD, self.mutant_dir("net_guard.py", "if entry[2] == me:", "if True:"))
        self.assertEqual(proc.returncode, 0, "the thread-filter test would fail on this mutant")

    def test_mutant_a_block_excuses_nothing(self):
        proc = self.run_driver(self.ON_PURPOSE, self.mutant_dir("net_guard.py", "entry[5] = True", "entry[5] = False"))
        self.assertEqual(proc.returncode, net_guard.NET_GUARD_EXIT, "the on-purpose control would fail on this mutant")


if __name__ == "__main__":
    unittest.main()
