#!/usr/bin/env python3
"""test_gen_axis_blocks.py: tests for gen_axis_blocks.py and for module B spliced into module A.

STATUS: PROPOSAL tooling, 2026-11-01. Not run on the clone or on any PLC; GX Works2 is not available. Passing proves the
generator behaves as written and that its output, run on the Python model of check_il_parity.py with the Python pulse-engine
stand-in below, honours the A to B interface of DEVICES.md section 3. It proves nothing about the clone: the pins, busy
flags, instruction names and ramp behaviour used here are INVENTED for the test (CLONE-DEPENDENT, UNKNOWN on the board).
Outputs at STOP, power-up and fault are UNKNOWN for the clone and the ladder's valve policy cannot override a hardware default.

axis_pins.json was PARTLY FILLED on 2026-11-02 from DOC evidence (the maker's F3U manual and the factory board diagram, which the
owner states apply to his unit): pul, dir and busy_flag of all 16 axes. Those are the only values it carries. family,
start_timeout_ms, ramp_reg_unit, every dir_positive_on and every ramp_reg stay null because they are bench facts no document gives.
TestShippedPinTable pins the filled part to the factory channel table. Nothing in it is MEASURED, and a filled pin passes no gate.

The bench values used to complete a table in this file (family, start timeout, polarity, ramp registers) are invented for the test
and exist only inside the test process. Nothing here writes a filled table to axis_pins.json; test_zz_shipped_table_never_written
proves the shipped file is byte-identical and still has every bench fact null at the end.

Run:  python3 -I -m unittest discover -s head-plc/ladder -p 'test_*.py' -v
"""
import contextlib
import copy
import hashlib
import importlib.util
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
HOST = os.path.normpath(os.path.join(HERE, os.pardir, "host"))
if HOST not in sys.path:
    sys.path.insert(0, HOST)
# check_il_parity.py (loaded below) loads mock_plc.py by path, and that module can open sockets: keep this process on loopback
# (regression review rank 40, head-plc/host/loopback_only.py).
import loopback_only  # noqa: E402,F401
PINS = os.path.join(HERE, "axis_pins.json")
REGMAP = os.path.normpath(os.path.join(HERE, os.pardir, "regmap.json"))
IL = os.path.join(HERE, "head_v0.il.txt")
GEN = os.path.join(HERE, "gen_axis_blocks.py")
CHK = os.path.join(HERE, "check_il_parity.py")


def load_by_path(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def sha(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def read(path):
    with open(path, "r", encoding="utf-8") as f:
        return f.read()


gen = load_by_path("gen_axis_blocks_under_test", GEN)
chk = load_by_path("check_il_parity_under_test", CHK)
chk.APP_OPS.update({"DPLSY": 3, "DDRVI": 4, "DMUL": 3, "DDIV": 3})   # pulse and 32-bit arithmetic, modelled below (test copy only)
GUESS = os.path.join(HERE, "axis_pins.guess.json")
GUESS_IL = os.path.join(HERE, "head_v0.guess.il.txt")
GUESS_LAD = os.path.join(HERE, "head_v0.guess.ladder.txt")

PINS_SHA_AT_IMPORT = sha(PINS)
IL_SHA_AT_IMPORT = sha(IL)
GUESS_SHAS_AT_IMPORT = {p: sha(p) for p in (GUESS, GUESS_IL, GUESS_LAD)}
DIR_LISTING_AT_IMPORT = sorted(os.listdir(HERE))
REGMAP_DOC = json.loads(read(REGMAP))


def example_table(family, pos_on=True):
    """A FILLED table with invented values. Exists only in memory in this process; never written to axis_pins.json."""
    t = json.loads(read(PINS))
    t["family"] = family
    t["start_timeout_ms"] = 100
    if family == "DRVI":
        t["ramp_reg_unit"] = "pulses_per_s2"
    for a, ax in enumerate(t["axes"]):
        ax["pul"] = "Y%o" % (2 * a)
        ax["dir"] = "Y%o" % (2 * a + 1)
        ax["dir_positive_on"] = pos_on
        ax["busy_flag"] = "M%d" % (600 + a)
        ax["ramp_reg"] = ("D%d" % (1064 + 2 * a)) if family == "DRVI" else None
    return t


# The factory channel table (crop_channel_MD_table.png, 16 rows), written out literally on purpose: it is the evidence, and the
# test must not recompute it from the same rule the table was filled with. Pulse Yn is paired with direction Y(n + 0o20); the busy
# flag is the +0 "pulse output monitor" of the channel block. The blocks are not monotonic (Y4 follows Y3 at 8410, Y14 to Y17 at 8260).
FACTORY_PUL = ["Y0", "Y1", "Y2", "Y3", "Y4", "Y5", "Y6", "Y7", "Y10", "Y11", "Y12", "Y13", "Y14", "Y15", "Y16", "Y17"]
FACTORY_DIR = ["Y20", "Y21", "Y22", "Y23", "Y24", "Y25", "Y26", "Y27", "Y30", "Y31", "Y32", "Y33", "Y34", "Y35", "Y36", "Y37"]
FACTORY_BUSY = ["M8340", "M8350", "M8360", "M8370", "M8410", "M8420", "M8430", "M8450",
                "M8470", "M8480", "M8490", "M8500", "M8260", "M8270", "M8280", "M8290"]
# What the table lists once for all channels, plus the user interrupt inputs, which sit between blocks (DOC, same table).
FACTORY_SHARED_M = [8029, 8329, 8336, 8338] + list(range(8440, 8444)) + list(range(8460, 8464))
FACTORY_SHARED_D = [8158, 8159, 8336, 8337] + list(range(8300, 8308)) + [8460, 8461]


def shipped_with_bench_values(family="PLSY", pos_on=True):
    """The SHIPPED table (its real pul, dir and busy_flag) completed with INVENTED bench values. In memory only."""
    t = json.loads(read(PINS))
    t["family"] = family
    t["start_timeout_ms"] = 100
    if family == "DRVI":
        t["ramp_reg_unit"] = "pulses_per_s2"
    for a, ax in enumerate(t["axes"]):
        ax["dir_positive_on"] = pos_on
        ax["ramp_reg"] = ("D%d" % (1064 + 2 * a)) if family == "DRVI" else None
    return t


def refused(table, regmap=None):
    try:
        gen.emit(table, regmap or REGMAP_DOC, "test")
    except gen.Refusal as r:
        return r.problems
    return None


def run_main(argv):
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        rc = gen.main(argv)
    return rc, out.getvalue(), err.getvalue()


class TestShippedTableRefuses(unittest.TestCase):
    def test_shipped_table_keeps_the_bench_facts_null_and_carries_the_doc_pins(self):
        t = json.loads(read(PINS))
        self.assertIsNone(t["family"])
        self.assertIsNone(t["start_timeout_ms"])
        self.assertIsNone(t["ramp_reg_unit"])
        self.assertEqual(len(t["axes"]), 16)
        for ax in t["axes"]:
            for k in ("dir_positive_on", "ramp_reg"):
                self.assertIsNone(ax[k], "axes[%d].%s is a bench fact and must stay null until a measurement fills it" % (ax["index"], k))
            for k in ("pul", "dir", "busy_flag"):
                self.assertIsInstance(ax[k], str, "axes[%d].%s is filled from the factory channel table" % (ax["index"], k))
        self.assertEqual(t["layout_id"], 405)
        self.assertEqual(t["reserved_outputs"], ["Y%o" % n for n in range(0o40, 0o50)])

    def test_emit_refuses_the_shipped_table(self):
        problems = refused(json.loads(read(PINS)))
        self.assertIsNotNone(problems)
        text = "\n".join(problems)
        self.assertIn("NULL family", text)
        self.assertIn("NULL start_timeout_ms", text)
        for a in range(16):
            self.assertIn("NULL axes[%d].dir_positive_on" % a, text)
            for k in ("pul", "dir", "busy_flag"):
                self.assertNotIn("NULL axes[%d].%s:" % (a, k), text, "the pins are filled; only bench facts may be reported null")

    def test_cli_refuses_in_process_with_nothing_on_stdout(self):
        rc, out, err = run_main([])
        self.assertEqual(rc, 2)
        self.assertEqual(out, "")
        self.assertIn("REFUSED", err)
        self.assertIn("NULL family", err)
        self.assertIn("BLOCKED", err)

    def test_cli_refuses_as_a_subprocess_and_writes_no_file(self):
        with tempfile.TemporaryDirectory() as d:
            target = os.path.join(d, "module_b.il.txt")
            p = subprocess.run([sys.executable, "-I", GEN, "--out", target], capture_output=True, text=True, timeout=60)
            self.assertEqual(p.returncode, 2)
            self.assertEqual(p.stdout, "")
            self.assertIn("REFUSED", p.stderr)
            self.assertFalse(os.path.exists(target), "a refused run must not create the output file")
            p = subprocess.run([sys.executable, "-I", GEN], capture_output=True, text=True, timeout=60)
            self.assertEqual((p.returncode, p.stdout), (2, ""))

    def test_splice_cli_refuses_the_shipped_table_and_writes_nothing(self):
        with tempfile.TemporaryDirectory() as d:
            target = os.path.join(d, "spliced.il.txt")
            rc, out, err = run_main(["--splice-into", IL, "--out", target])
            self.assertEqual((rc, out), (2, ""))
            self.assertFalse(os.path.exists(target))


class TestShippedPinTable(unittest.TestCase):
    """The part of axis_pins.json that is filled: pul, dir and busy_flag, from the factory channel table (DOC). Whether the axes
    really sit on these headers is a wiring decision of the owner (PROPOSAL), and nothing here says what the headers do (UNKNOWN)."""

    def test_a_sixteen_distinct_pul_points_and_sixteen_paired_dir_points(self):
        t = json.loads(read(PINS))
        pul = [ax["pul"] for ax in t["axes"]]
        dirs = [ax["dir"] for ax in t["axes"]]
        self.assertEqual(pul, FACTORY_PUL, "pulse points Y0 to Y7 then Y10 to Y17, axis a on channel a")
        self.assertEqual(dirs, FACTORY_DIR, "direction points Y20 to Y27 then Y30 to Y37")
        self.assertEqual(len(set(pul)), 16)
        self.assertEqual(len(set(dirs)), 16)
        self.assertEqual(len(set(pul) | set(dirs)), 32, "no pin is used twice, neither as two pulses nor as a pulse and a direction")
        for a in range(16):
            self.assertEqual(int(dirs[a][1:], 8), int(pul[a][1:], 8) + 0o20, "axes[%d]: dir is pul plus octal 20" % a)
        reserved = set(t["reserved_outputs"])
        self.assertEqual(reserved & (set(pul) | set(dirs)), set(), "no axis pin is a vacuum valve output")
        for pin in pul + dirs:
            self.assertRegex(pin, gen._Y.pattern)
            self.assertLess(int(pin[1:], 8), 0o40, "%s: all 32 axis pins are below Y40, the general outputs" % pin)
        _, names = gen.regmap_axes(REGMAP_DOC)
        self.assertEqual([ax["name"] for ax in t["axes"]], names)
        self.assertEqual(names, ["Z%d" % n for n in range(1, 9)] + ["R%d" % n for n in range(1, 9)])

    def test_b_busy_flags_are_distinct_special_relays_that_match_the_factory_table(self):
        t = json.loads(read(PINS))
        flags = [ax["busy_flag"] for ax in t["axes"]]
        self.assertEqual(flags, FACTORY_BUSY)
        self.assertEqual(len(set(flags)), 16)
        for f in flags:
            self.assertRegex(f, r"^M\d{4}$")
            n = int(f[1:])
            self.assertGreater(n, gen.PRIVATE_M_MAX, "%s must stay out of M0 to M499, which modules A and B own" % f)
            self.assertNotIn(n, (8000, 8002))
            self.assertLessEqual(n + 9, 8511, "%s: the whole block lies inside the special relays M8000 to M8511 (manual p.83 map)" % f)
        # The +0 to +9 span of each block (DOC for Y0 to Y7, INFERRED for Y10 to Y17) overlaps no other block and none of the
        # devices the factory table lists once for all channels. The same digits are the D block, so the D side is checked too.
        spans = [set(range(int(f[1:]), int(f[1:]) + 10)) for f in flags]
        for i in range(16):
            for j in range(i + 1, 16):
                self.assertEqual(spans[i] & spans[j], set(), "blocks of axes %d and %d overlap" % (i, j))
            self.assertEqual(spans[i] & set(FACTORY_SHARED_M), set(), "block of axis %d covers a shared M device" % i)
            self.assertEqual(spans[i] & set(FACTORY_SHARED_D), set(), "block of axis %d covers a shared D device" % i)

    def test_c_the_shipped_table_still_refuses_and_names_only_the_bench_facts(self):
        problems = refused(json.loads(read(PINS)))
        self.assertIsNotNone(problems)
        expected = ["NULL family", "NULL start_timeout_ms"] + ["NULL axes[%d].dir_positive_on" % a for a in range(16)]
        self.assertEqual(len(problems), len(expected), problems)
        for want in expected:
            self.assertEqual(sum(1 for p in problems if p.startswith(want + " ") or p.startswith(want + ":")), 1, want)
        blob = "\n".join(problems)
        self.assertNotRegex(blob, r"axes\[\d+\]\.(pul|dir|busy_flag|ramp_reg)\b", "a pin, a busy flag or a ramp register was reported")
        self.assertNotIn("ramp", blob, "ramp fields are only required once the family is DRVI, and the family is null")
        self.assertNotIn("reserved", blob)
        self.assertNotIn("already used", blob)

    def test_c_the_cli_lists_exactly_the_remaining_nulls_and_prints_nothing_on_stdout(self):
        rc, out, err = run_main([])
        self.assertEqual((rc, out), (2, ""))
        self.assertIn("18 required value(s) are null or invalid", err)
        bullets = [ln for ln in err.splitlines() if ln.startswith("  - ")]
        self.assertEqual(len(bullets), 18)
        self.assertEqual(sum(1 for ln in bullets if "dir_positive_on" in ln), 16)
        self.assertEqual(sum(1 for ln in bullets if "NULL family" in ln or "NULL start_timeout_ms" in ln), 2)
        p = subprocess.run([sys.executable, "-I", GEN], capture_output=True, text=True, timeout=60)
        self.assertEqual((p.returncode, p.stdout), (2, ""))
        self.assertIn("18 required value(s) are null or invalid", p.stderr)

    def test_c_a_drvi_table_with_the_ms_unit_but_without_the_ms_facts_is_refused_and_names_them(self):
        """The factory ramp registers are acceleration and deceleration TIMES in ms (D8348, D8349 for Y0). Since 2026-11-02 the
        generator has an ms path (INTERFACE 7.2), but it needs the ranges, the block of each axis and the two flags; a table that
        only says 'ms' is refused and every missing fact is named. The shipped ramp fields stay null."""
        t = shipped_with_bench_values("DRVI")
        t["ramp_reg_unit"] = "ms"
        for a, ax in enumerate(t["axes"]):
            ax["ramp_reg"] = "D%d" % (1064 + 2 * a)
        problems = refused(t)
        self.assertIsNotNone(problems)
        want = ["NULL %s" % k for k, _, _ in gen.MS_LIMITS] + ["NULL ramp_enable_flag", "NULL abort_stop_flag"] + \
               ["NULL axes[%d].d_block" % a for a in range(16)]
        self.assertEqual(len(problems), len(want), problems)
        for w in want:
            self.assertEqual(sum(1 for p in problems if p.startswith(w + ":") or p.startswith(w + " ")), 1, w)
        self.assertNotIn("no conversion", "\n".join(problems))
        shipped = json.loads(read(PINS))
        self.assertIsNone(shipped["ramp_reg_unit"])
        self.assertTrue(all(ax["ramp_reg"] is None for ax in shipped["axes"]))
        self.assertTrue(all("d_block" not in ax for ax in shipped["axes"]), "the shipped table carries no d_block: that is a guess-file field")

    def test_d_the_shipped_pins_plus_bench_values_still_emit_for_both_families(self):
        shipped = json.loads(read(PINS))
        for fam, instr in (("PLSY", "DPLSY"), ("DRVI", "DDRVI")):
            table = shipped_with_bench_values(fam)
            self.assertEqual(refused(table), None, fam)
            with tempfile.TemporaryDirectory() as d:
                pins = os.path.join(d, "filled_pins.json")
                with open(pins, "w", encoding="utf-8") as f:
                    json.dump(table, f)
                pins_sha = sha(pins)
                out_path = os.path.join(d, "b.il.txt")
                rc, out, err = run_main(["--pins", pins, "--out", out_path])
                self.assertEqual((rc, out, err), (0, "", ""), fam)
                text = read(out_path)
                self.assertEqual(text, gen.emit(table, REGMAP_DOC, pins_sha), fam)
                rungs = [ln.split(";")[0].split() for ln in text.splitlines() if ln.split(";")[0].strip()]
                emitted = [t for t in rungs if t[0] == instr]
                self.assertEqual(len(emitted), 16, fam)
                # operand 3 is the pulse point in both: DPLSY speed count pul, DDRVI count speed pul dir
                self.assertEqual([t[3] for t in emitted], FACTORY_PUL, "%s: one instruction per axis on its own pulse point" % fam)
                if instr == "DDRVI":
                    self.assertEqual([t[4] for t in emitted], FACTORY_DIR)
                tokens = {tok for t in rungs for tok in t}
                for pin in FACTORY_PUL + FACTORY_DIR:
                    self.assertIn(pin, tokens, "%s: %s is used by module B" % (fam, pin))
                for flag in FACTORY_BUSY:
                    self.assertIn(flag, tokens, "%s: busy flag %s is read by module B" % (fam, flag))
                for y in ("Y%o" % n for n in range(0o40, 0o50)):
                    self.assertNotIn(y, tokens, "a valve output must never appear in module B")
                spliced = os.path.join(d, "spliced.il.txt")
                rc, out, err = run_main(["--pins", pins, "--splice-into", IL, "--out", spliced])
                self.assertEqual((rc, out, err), (0, "", ""), fam)
                self.assertIn("; B0001", read(spliced))
                self.assertEqual(sha(pins), pins_sha)
            self.assertEqual(json.loads(read(PINS)), shipped, "the shipped table is never modified by a run")

    def test_d_a_mixed_polarity_plsy_table_on_the_shipped_pins_emits(self):
        table = shipped_with_bench_values("PLSY")
        for a, ax in enumerate(table["axes"]):
            ax["dir_positive_on"] = (a % 2 == 0)
        text = gen.emit(table, REGMAP_DOC, "mixed")
        self.assertIn("RST Y21", text, "axis 1 has dir_positive_on false: a positive delta drives Y21 OFF")
        self.assertIn("SET Y20", text, "axis 0 has dir_positive_on true: a positive delta drives Y20 ON")

    def test_d_one_bench_value_removed_from_a_filled_copy_refuses_and_names_only_it(self):
        for key, want in (("family", "NULL family"), ("start_timeout_ms", "NULL start_timeout_ms")):
            t = shipped_with_bench_values("PLSY")
            t[key] = None
            p = refused(t)
            self.assertEqual(len(p), 1, p)
            self.assertIn(want, p[0])
        for a in (0, 7, 8, 15):
            t = shipped_with_bench_values("PLSY")
            t["axes"][a]["dir_positive_on"] = None
            p = refused(t)
            self.assertEqual(len(p), 1, p)
            self.assertIn("NULL axes[%d].dir_positive_on" % a, p[0])

    def test_sources_are_tagged_and_the_file_never_claims_a_measurement(self):
        raw = read(PINS)
        t = json.loads(raw)
        src = t["_source"]
        self.assertTrue(raw.isascii(), "the table stays ASCII so that any editor and locale reads it the same way")
        pairing = src["axes[].pul and axes[].dir"]
        self.assertEqual(pairing["tag"], "DOC")
        self.assertIn("pairing DOC (diagram), axis-to-header assignment PROPOSAL, change it together with the wiring", pairing["summary"])
        self.assertIn("PROPOSAL", pairing["assignment"])
        self.assertEqual(src["axes[].busy_flag, axes 0 to 7 (Y0 to Y7)"]["tag"], "DOC")
        inferred = src["axes[].busy_flag, axes 8 to 15 (Y10 to Y17)"]
        self.assertEqual(inferred["tag"], "INFERRED")
        self.assertIn("INFERRED", inferred["evidence"])
        for name, entry in src.items():
            self.assertIn(entry["tag"], ("DOC", "INFERRED", "UNKNOWN", "PROPOSAL", "CHAT"), name)
        for tag in ("MEASURED", "CONFIRMED"):
            self.assertNotIn(tag, {e["tag"] for e in src.values()}, "nothing in this table was measured on the board")
        ramp = src["ramp registers (decision for the bench stage)"]
        self.assertIn("milliseconds", ramp["fact"])
        self.assertIn("INTERFACE section 7.2", ramp["consequence"])
        self.assertIn("best-estimate build", ramp["consequence"])
        self.assertIn("decision for the bench stage", ramp["consequence"])
        how = t["_how_to_fill"]
        self.assertIn("decision for the bench stage", how["ramp_reg_unit"])
        self.assertIn("refuses to emit", t["_status"].lower())
        self.assertIn("NOTHING WAS RUN ON A PLC", t["_status"])
        self.assertIn("family, start_timeout_ms and the 16 dir_positive_on", t["_status"])
        # A keyword-like string (seven or more of one digit in a row) is never written into this file. The guard is a pattern on
        # purpose: it must not spell the string it forbids, and a hash of a short digit string would be trivially reversible.
        self.assertNotRegex(raw, r"([1-9])\1{6,}", "no keyword-like run of one repeated digit in the shipped pin table")


class TestRefusalRules(unittest.TestCase):
    def test_example_tables_are_usable(self):
        for fam in gen.FAMILIES:
            self.assertEqual(refused(example_table(fam)), None, fam)

    def test_every_single_null_refuses(self):
        for fam in gen.FAMILIES:
            base = example_table(fam)
            fields = ["family", "start_timeout_ms"] + (["ramp_reg_unit"] if fam == "DRVI" else [])
            for k in fields:
                t = copy.deepcopy(base)
                t[k] = None
                p = refused(t)
                self.assertTrue(p, "%s with %s null must refuse" % (fam, k))
            per_axis = ["pul", "dir", "dir_positive_on", "busy_flag"] + (["ramp_reg"] if fam == "DRVI" else [])
            for a in range(16):
                for k in per_axis:
                    t = copy.deepcopy(base)
                    t["axes"][a][k] = None
                    p = refused(t)
                    self.assertTrue(p, "%s axes[%d].%s null must refuse" % (fam, a, k))
                    self.assertTrue(any("NULL axes[%d].%s" % (a, k) in x for x in p), p)

    def test_plsy_does_not_need_ramp_fields(self):
        t = example_table("PLSY")
        t["ramp_reg_unit"] = None
        for ax in t["axes"]:
            ax["ramp_reg"] = None
        self.assertIsNone(refused(t))

    def test_invalid_values_refuse(self):
        def mut(fam, fn):
            t = example_table(fam)
            fn(t)
            return refused(t)

        cases = [
            ("PLSY", lambda t: t.update(family="PLSV")),
            ("PLSY", lambda t: t.update(start_timeout_ms=15)),
            ("PLSY", lambda t: t.update(start_timeout_ms=5)),
            ("PLSY", lambda t: t.update(start_timeout_ms=40000)),
            ("PLSY", lambda t: t.update(start_timeout_ms=True)),
            ("PLSY", lambda t: t.update(start_timeout_ms="100")),
            ("PLSY", lambda t: t.update(layout_id=404)),
            ("PLSY", lambda t: t.update(reserved_outputs=[])),
            ("PLSY", lambda t: t["axes"][0].update(pul="Y8")),
            ("PLSY", lambda t: t["axes"][0].update(pul="y2")),
            ("PLSY", lambda t: t["axes"][0].update(pul="Y40")),
            ("PLSY", lambda t: t["axes"][0].update(dir="Y47")),
            ("PLSY", lambda t: t["axes"][1].update(pul=t["axes"][0]["pul"])),
            ("PLSY", lambda t: t["axes"][1].update(dir=t["axes"][0]["pul"])),
            ("PLSY", lambda t: t["axes"][0].update(dir=t["axes"][0]["pul"])),
            ("PLSY", lambda t: t["axes"][0].update(dir_positive_on="yes")),
            ("PLSY", lambda t: t["axes"][0].update(dir_positive_on=1)),
            ("PLSY", lambda t: t["axes"][0].update(busy_flag="M100")),
            ("PLSY", lambda t: t["axes"][0].update(busy_flag="M499")),
            ("PLSY", lambda t: t["axes"][0].update(busy_flag="M8000")),
            ("PLSY", lambda t: t["axes"][0].update(busy_flag="M8002")),
            ("PLSY", lambda t: t["axes"][0].update(busy_flag="X1")),
            ("PLSY", lambda t: t["axes"][1].update(busy_flag=t["axes"][0]["busy_flag"])),
            ("PLSY", lambda t: t["axes"][3].update(name="R9")),
            ("PLSY", lambda t: t["axes"][3].update(index=4)),
            ("PLSY", lambda t: t.update(axes=t["axes"][:15])),
            ("DRVI", lambda t: t.update(ramp_reg_unit="ms")),
            ("DRVI", lambda t: t.update(ramp_reg_unit="us")),
            ("DRVI", lambda t: t["axes"][2].update(dir_positive_on=False)),
            ("DRVI", lambda t: t["axes"][2].update(ramp_reg="D200")),
            ("DRVI", lambda t: t["axes"][2].update(ramp_reg="D99")),
            ("DRVI", lambda t: t["axes"][2].update(ramp_reg="D1063")),
            ("DRVI", lambda t: t["axes"][2].update(ramp_reg="X3")),
            ("DRVI", lambda t: t["axes"][1].update(ramp_reg=t["axes"][0]["ramp_reg"])),
            ("DRVI", lambda t: t["axes"][1].update(ramp_reg="D1065")),
            # review finding 3: a pulses/s^2 ramp register never lies in the special registers (the clone's time words live there)
            ("DRVI", lambda t: t["axes"][0].update(ramp_reg="D8348")),
            ("DRVI", lambda t: t["axes"][0].update(ramp_reg="D7999")),
            ("DRVI", lambda t: t["axes"][0].update(ramp_reg="D8000")),
            ("DRVI", lambda t: t["axes"][0].update(ramp_reg="D8511")),
        ]
        for i, (fam, fn) in enumerate(cases):
            self.assertTrue(mut(fam, fn), "case %d (%s) must refuse" % (i, fam))

    def test_plsy_accepts_negative_dir_polarity(self):
        self.assertIsNone(refused(example_table("PLSY", pos_on=False)))

    def test_regmap_drift_refuses(self):
        bad = copy.deepcopy(REGMAP_DOC)
        bad["contract"]["layout_id"] = 406
        self.assertTrue(refused(example_table("PLSY"), bad))
        bad = copy.deepcopy(REGMAP_DOC)
        for arr in bad["arrays"]:
            if arr["name"] == "AX_CMD":
                arr["count"] = 12
        self.assertTrue(refused(example_table("PLSY"), bad))
        self.assertTrue(refused(example_table("PLSY"), {"nonsense": 1}))


class TestEmission(unittest.TestCase):
    def test_both_families_emit_with_the_statements_and_the_right_instructions(self):
        for fam, instr in (("PLSY", "DPLSY"), ("DRVI", "DDRVI")):
            table = example_table(fam)
            text = gen.emit(table, REGMAP_DOC, "abc123")
            for needle in ("NOT compiled", "CLONE-DEPENDENT", "UNKNOWN", "not a safety function", "abc123", "family: " + fam):
                self.assertIn(needle, text, "%s header lacks %r" % (fam, needle))
            lines = [ln.split(";")[0].split() for ln in text.splitlines() if ln.split(";")[0].strip()]
            self.assertEqual(sum(1 for t in lines if t[0] == instr), 16)
            other = "DDRVI" if instr == "DPLSY" else "DPLSY"
            self.assertEqual(sum(1 for t in lines if t[0] == other), 0)
            for a, ax in enumerate(table["axes"]):
                self.assertIn(ax["pul"], text)
                self.assertIn(ax["busy_flag"], text)
            for y in ("Y%o" % n for n in range(0o40, 0o50)):
                self.assertNotIn(y, [tok for t in lines for tok in t], "a valve output must never appear in module B")
            ids = [ln.split()[1] for ln in text.splitlines() if ln.startswith("; B0")]
            self.assertEqual(len(ids), len(set(ids)))
            per_axis = 13 if fam == "PLSY" else 11
            self.assertEqual(len(ids), 1 + 16 * per_axis + 1, "rungs: BODY, %d per axis, FAULT_COND" % per_axis)
        self.assertIn("FIXED-RATE TEST BODY", gen.emit(example_table("PLSY"), REGMAP_DOC))
        self.assertNotIn("FIXED-RATE TEST BODY", gen.emit(example_table("DRVI"), REGMAP_DOC))

    def test_dir_known_limit_is_stated_per_family(self):
        """Only PLSY writes DIR from a rung, in the request scan. DDRVI drives DIR itself when it starts, so the DRVI headers
        must not promise a one-scan DIR setup margin that the ladder does not give (review finding 6)."""
        plsy = gen.emit(example_table("PLSY"), REGMAP_DOC)
        self.assertIn("DIR is set one scan before the first pulse", plsy)
        drvi = [gen.emit(example_table("DRVI"), REGMAP_DOC), read(GUESS_IL)]
        for text in drvi:
            self.assertNotIn("DIR is set one scan before the first pulse", text)
            self.assertIn("DDRVI drives DIR itself when it starts; no rung writes DIR", text)
            self.assertIn("DIR-to-first-pulse setup time is the clone's (UNKNOWN)", text)
            b = text[text.index("; B0001"):]
            b = b[:b.index(";@B_INSERT_END")] if ";@B_INSERT_END" in b else b
            bcode =[ln.split(";")[0].split() for ln in b.splitlines() if ln.split(";")[0].strip()]
            self.assertTrue(any(t[0] == "DDRVI" for t in bcode))
            writers = [t for t in bcode if t[0] in ("SET", "RST", "OUT") and t[1] in FACTORY_DIR + ["Y%o" % (2 * a + 1) for a in range(16)]]
            self.assertEqual(writers, [], "no rung of a DRVI module B writes a DIR output")

    def test_busy_channel_refusal_and_seen_rung_on_both_paths(self):
        """Review findings 2 and 5: on every path a request whose channel busy flag is ON in its request scan is refused
        (PFAULT; reason 4 on the ms path), the later request rungs are gated by PFAULT, and the seen latch carries ANI REQ."""
        tables = [("PLSY", example_table("PLSY")), ("DRVI", example_table("DRVI")), ("ms", guess_table()[0])]
        for name, table in tables:
            prog = chk.parse(gen.emit(table, REGMAP_DOC))
            for a in range(16):
                hw = table["axes"][a]["busy_flag"]
                req, pf, busy, seen = "M%d" % (432 + a), "M%d" % (480 + a), "M%d" % (304 + 8 * a), "M%d" % (240 + a)
                rungs = [r for r in prog.rungs if r.title.startswith("axis %d " % a)]
                ref = [r for r in rungs if "channel still busy from an earlier train" in r.title]
                self.assertEqual(len(ref), 1, (name, a))
                code = [(i.op, i.args) for i in ref[0].ins]
                self.assertEqual(code[:2], [("LD", [req]), ("AND", [hw])], (name, a))
                self.assertIn(("SET", [pf]), code, (name, a))
                if name == "ms":
                    self.assertEqual(code[-1], ("MOV", ["K%d" % gen.REASON_BUSY, "D%d" % (1100 + a)]), (name, a))
                    self.assertIn(("ANI", [pf]), code, "a range refusal in the same scan keeps reason 1")
                after = rungs[rungs.index(ref[0]) + 1:]
                for r in after:
                    if r.ins[0].op == "LD" and r.ins[0].args == [req]:
                        self.assertIn(("ANI", [pf]), [(i.op, i.args) for i in r.ins], "%s axis %d: %s must be gated by PFAULT" % (name, a, r.title))
                for r in rungs:
                    if any(i.op == "SET" and i.args == [busy] for i in r.ins):
                        self.assertGreater(rungs.index(r), rungs.index(ref[0]), "BUSY is set only after the busy refusal")
                sn = [r for r in rungs if any(i.op == "SET" and i.args == [seen] for i in r.ins)]
                self.assertEqual(len(sn), 1, (name, a))
                self.assertEqual([(i.op, i.args) for i in sn[0].ins], [("LD", [hw]), ("AND", [busy]), ("ANI", [req]), ("SET", [seen])], (name, a))
        self.assertEqual(gen.REASON_BUSY, 4)

    def test_module_b_header_of_the_best_estimate_build_never_calls_a_guess_a_fact(self):
        """Review finding 7. The plain build's wording is kept; a --guess build says where its values come from."""
        text = read(GUESS_IL)
        b = text[text.index("; MODULE B, GENERATED"):text.index("; B0001")]
        self.assertNotIn("facts of the clone board", b)
        self.assertIn("comes from axis_pins.json with its nulls filled from axis_pins.guess.json", b)
        self.assertIn("never MEASURED", b)
        self.assertIn("(reason 4)", b)
        self.assertIn("facts of the clone board", gen.emit(example_table("DRVI"), REGMAP_DOC), "the plain build's header is unchanged")

    def test_emission_is_deterministic_and_pure(self):
        t = example_table("PLSY")
        before = json.dumps(t, sort_keys=True)
        a = gen.emit(t, REGMAP_DOC, "x")
        b = gen.emit(t, REGMAP_DOC, "x")
        self.assertEqual(a, b)
        self.assertEqual(before, json.dumps(t, sort_keys=True), "emit must not modify the table")

    def test_instruction_set_is_small(self):
        for fam in gen.FAMILIES:
            prog = chk.parse(gen.emit(example_table(fam), REGMAP_DOC))
            ops = {i.op for r in prog.rungs for i in r.ins}
            allowed = {"LD", "AND", "ANI", "OR", "OUT", "SET", "RST", "DMOV", "DSUB", "ANDD>=", "ANDD<", "DPLSY", "DDRVI"}
            self.assertLessEqual(ops, allowed, sorted(ops))

    def test_splice_between_the_markers(self):
        il = read(IL)
        block = gen.emit(example_table("PLSY"), REGMAP_DOC)
        out = gen.splice(il, block)
        self.assertIn(";@B_INSERT_BEGIN", out)
        self.assertIn(";@B_INSERT_END", out)
        self.assertLess(out.index(";@B_INSERT_BEGIN"), out.index("; B0001"))
        self.assertLess(out.index("; B0001"), out.index(";@B_INSERT_END"))
        self.assertEqual(out.count("; MODULE B, GENERATED"), 1)
        for bad in (il.replace(";@B_INSERT_END", ""), il + "\n;@B_INSERT_BEGIN\n", il.replace(";@B_INSERT_BEGIN", ";@B_INSERT_END", 1), "no markers"):
            with self.assertRaises(gen.Refusal):
                gen.splice(bad, block)

    def test_cli_emits_a_filled_table_without_touching_the_inputs(self):
        with tempfile.TemporaryDirectory() as d:
            pins = os.path.join(d, "filled_pins.json")
            with open(pins, "w", encoding="utf-8") as f:
                json.dump(example_table("PLSY"), f)
            pins_sha = sha(pins)
            out_path = os.path.join(d, "b.il.txt")
            rc, out, err = run_main(["--pins", pins, "--out", out_path])
            self.assertEqual((rc, out, err), (0, "", ""))
            self.assertEqual(read(out_path), gen.emit(example_table("PLSY"), REGMAP_DOC, pins_sha))
            rc, out, err = run_main(["--pins", pins])
            self.assertEqual(rc, 0)
            self.assertEqual(out, gen.emit(example_table("PLSY"), REGMAP_DOC, pins_sha))
            spliced = os.path.join(d, "spliced.il.txt")
            rc, out, err = run_main(["--pins", pins, "--splice-into", IL, "--out", spliced])
            self.assertEqual(rc, 0, err)
            self.assertIn("; B0001", read(spliced))
            self.assertEqual(sha(pins), pins_sha)
            self.assertEqual(sha(IL), IL_SHA_AT_IMPORT, "head_v0.il.txt must never be rewritten by the generator")

    def test_cli_never_overwrites_an_input(self):
        with tempfile.TemporaryDirectory() as d:
            pins = os.path.join(d, "filled_pins.json")
            with open(pins, "w", encoding="utf-8") as f:
                json.dump(example_table("PLSY"), f)
            before = sha(pins)
            rc, out, err = run_main(["--pins", pins, "--out", pins])
            self.assertEqual((rc, out), (2, ""))
            self.assertEqual(sha(pins), before)
            rc, out, err = run_main(["--pins", pins, "--out", os.path.join(d, "..", os.path.basename(d), "filled_pins.json")])
            self.assertEqual(rc, 2, "a path that resolves to the pins file is the pins file")
            copy_il = os.path.join(d, "il.txt")
            with open(copy_il, "w", encoding="utf-8") as f:
                f.write(read(IL))
            il_before = sha(copy_il)
            rc, out, err = run_main(["--pins", pins, "--splice-into", copy_il, "--out", copy_il])
            self.assertEqual(rc, 2)
            self.assertEqual(sha(copy_il), il_before)
            regmap_before = sha(REGMAP)
            rc, out, err = run_main(["--pins", pins, "--out", REGMAP])
            self.assertEqual(rc, 2)
            self.assertEqual(sha(REGMAP), regmap_before)
            rc, out, err = run_main(["--pins", pins, "--splice-into", copy_il])
            self.assertEqual(rc, 3, "--splice-into without --out is a usage error")
            # and the shipped table itself can never be the output, even when the run would refuse anyway
            rc, out, err = run_main(["--out", PINS])
            self.assertEqual(rc, 2)
            self.assertEqual(sha(PINS), PINS_SHA_AT_IMPORT)

    def test_cli_never_overwrites_any_existing_out_file(self):
        """--out is opened exclusively: any file that exists (the IL, the drawn ladder, DEVICES.md, an earlier output) survives."""
        with tempfile.TemporaryDirectory() as d:
            pins = os.path.join(d, "filled_pins.json")
            with open(pins, "w", encoding="utf-8") as f:
                json.dump(example_table("PLSY"), f)
            existing = os.path.join(d, "earlier_output.il.txt")
            with open(existing, "w", encoding="utf-8") as f:
                f.write("EARLIER CONTENT\n")
            before = sha(existing)
            rc, out, err = run_main(["--pins", pins, "--out", existing])
            self.assertEqual((rc, out), (2, ""))
            self.assertIn("REFUSED", err)
            self.assertIn("already exists", err)
            self.assertEqual(sha(existing), before, "the earlier file must be byte-identical")
            self.assertEqual(sorted(os.listdir(d)), ["earlier_output.il.txt", "filled_pins.json"], "no stray file")
            # the same through the splice path
            rc, out, err = run_main(["--pins", pins, "--splice-into", IL, "--out", existing])
            self.assertEqual((rc, out), (2, ""))
            self.assertEqual(sha(existing), before)
            # a copy of the repository files in the same directory is protected the same way
            for name in ("head_v0.il.txt", "head_v0.ladder.txt", "DEVICES.md"):
                copy = os.path.join(d, name)
                with open(copy, "w", encoding="utf-8") as f:
                    f.write(read(os.path.join(HERE, name)))
                c0 = sha(copy)
                rc, out, err = run_main(["--pins", pins, "--out", copy])
                self.assertEqual((rc, out), (2, ""), name)
                self.assertEqual(sha(copy), c0, name)
            # a fresh name works, and a second run to that name is refused
            fresh = os.path.join(d, "fresh.il.txt")
            self.assertEqual(run_main(["--pins", pins, "--out", fresh])[0], 0)
            first = sha(fresh)
            self.assertEqual(run_main(["--pins", pins, "--out", fresh])[0], 2)
            self.assertEqual(sha(fresh), first)

    def test_cli_out_into_a_missing_directory_is_a_clean_error(self):
        with tempfile.TemporaryDirectory() as d:
            pins = os.path.join(d, "filled_pins.json")
            with open(pins, "w", encoding="utf-8") as f:
                json.dump(example_table("PLSY"), f)
            rc, out, err = run_main(["--pins", pins, "--out", os.path.join(d, "no_such_dir", "b.il.txt")])
            self.assertEqual((rc, out), (3, ""))
            self.assertIn("cannot create", err)

    def test_generator_source_opens_a_file_for_writing_in_exactly_one_place(self):
        src = read(GEN)
        self.assertEqual(src.count('open(args.out, "x"'), 1, "the only write is the exclusive --out create")
        for needle in ("'w'", '"w"', '"wb"', "'wb'", '"a"', "'a'", '"r+"', "'x'"):
            self.assertNotIn(needle, src, needle)
        self.assertEqual(src.count('"x"'), 1)


class PulseInterp(chk.Interp):
    """check_il_parity.Interp plus a STAND-IN for DPLSY and DDRVI. NOT the clone: a constant-rate pulse train (no ramp; a ramp
    register is only recorded), the busy flag ON while a job runs, a rung that goes OFF cuts the train in that scan.
    Direction is read from the DIR output at each emitted pulse. No instruction starts on a channel whose train still runs.
    coast_scans > 0 is the DECELERATED-STOP variant (review findings 2 and 5): a drive rung that goes OFF does not cut the
    train; it keeps running, busy flag ON, for that many more scans (or until its count is done), as opening the drive
    contact of a positioning instruction does on this clone (DOC: a decelerated stop). In this variant an instruction also
    starts only on the rising edge of its drive contact (the FX3U convention, UNVERIFIED for the clone): a contact that
    turns ON while the channel is busy starts nothing, then or later. Still a stand-in, not the clone."""

    def __init__(self, prog, overrides, table, stuck=(), coast_scans=0):
        chk.Interp.__init__(self, prog, overrides)
        self.coast_scans = coast_scans
        self.prev_on = {}          # pulse point -> drive contact state at the instruction's last execution
        self.coasting = []         # axes whose train went on running after its drive rung opened
        self.coast_ends = []       # axes whose coasting train has ended
        self.axes = table["axes"]
        self.pul = {chk.decode(ax["pul"])[1]: a for a, ax in enumerate(self.axes)}
        self.dirpin = [chk.decode(ax["dir"])[1] for ax in self.axes]
        self.busyn = [int(ax["busy_flag"][1:]) for ax in self.axes]
        self.pos_on = [ax["dir_positive_on"] for ax in self.axes]
        self.jobs, self.done_latch = {}, set()
        self.emitted = [0] * 16
        self.net = [0] * 16
        self.dir_flips = []
        self.cut = []
        self.stuck = set(stuck)

    def scan(self, dt=None):
        d = self.dt if dt is None else dt
        for pul, job in list(self.jobs.items()):
            if "coast" in job:
                job["coast"] -= 1
                if job["coast"] <= 0:
                    a = self.pul[pul]
                    del self.jobs[pul]
                    self.M[self.busyn[a]] = 0
                    self.coast_ends.append(a)
        for pul, job in list(self.jobs.items()):
            a = self.pul[pul]
            job["carry"] += job["rate"] * d / 1000.0
            k = min(job["left"], int(job["carry"]))
            job["carry"] -= k
            lvl = self.Y[self.dirpin[a]]
            if lvl != job["dir0"]:
                self.dir_flips.append(a)
            positive = (lvl == 1) == bool(self.pos_on[a])
            self.emitted[a] += k
            self.net[a] += k if positive else -k
            job["left"] -= k
            if job["left"] == 0:
                del self.jobs[pul]
                self.M[self.busyn[a]] = 0
                self.done_latch.add(pul)
        chk.Interp.scan(self, dt)

    def apply(self, ins, power, r):
        if ins.op not in ("DPLSY", "DDRVI"):
            return chk.Interp.apply(self, ins, power, r)
        a_ = [chk.decode(t) for t in ins.args]
        if ins.op == "DPLSY":
            rate, count, pul = self.rd(a_[0]), self.rd(a_[1]), a_[2][1]
        else:
            count, rate, pul = chk.s32(self.rd(a_[0])), self.rd(a_[1]), a_[2][1]
        a = self.pul[pul]
        was_on, self.prev_on[pul] = self.prev_on.get(pul, False), bool(power)
        if power and was_on and self.coast_scans:
            return                                      # decelerated-stop variant: a start needs a rising edge of the contact
        if not power:
            if pul in self.jobs and self.coast_scans:
                if "coast" not in self.jobs[pul]:
                    self.jobs[pul]["coast"] = self.coast_scans
                    self.coasting.append(a)
            elif pul in self.jobs:
                del self.jobs[pul]
                self.M[self.busyn[a]] = 0
                self.cut.append(a)
            self.done_latch.discard(pul)
            return
        if pul in self.jobs or pul in self.done_latch or a in self.stuck:
            return
        if ins.op == "DDRVI":
            self.Y[a_[3][1]] = 1 if (count > 0) == bool(self.pos_on[a]) else 0      # FX3U convention, table forces pos_on True
        if count == 0:
            self.done_latch.add(pul)
            return
        self.jobs[pul] = {"left": abs(count), "rate": rate, "carry": 0.0, "dir0": self.Y[self.dirpin[a]]}
        self.M[self.busyn[a]] = 1


def make_bench(family, stuck=(), pos_on=True, coast_scans=0):
    table = example_table(family, pos_on=pos_on)
    text = gen.splice(read(IL), gen.emit(table, REGMAP_DOC, "test"))
    caps = chk.CAPS_ILLUSTRATIVE
    ov = {"POLICY_DEFAULT": 0, "CAP_Z_MAX_SPEED": caps[0], "CAP_Z_MAX_ACCEL": caps[1], "CAP_R_MAX_SPEED": caps[2], "CAP_R_MAX_ACCEL": caps[3]}
    plc = PulseInterp(chk.parse(text), ov, table, stuck, coast_scans=coast_scans)
    C = chk.Contract(chk.load_regmap())
    h = chk.Host(plc, C)
    h.run(3)
    r = h.clear()
    assert r["status"] == 1, r
    r = h.arm(zs=20000, za=200000, rs=40000, ra=400000)
    assert r["status"] == 1, r
    return plc, h, C, table, text


def move_rel(h, moves, speed=10000, accel=100000):
    mask = 0
    for a in moves:
        mask |= 1 << a
    return h.send("MOVE_REL", mask=mask, axes={a: (d, speed, accel) for a, d in moves.items()})


class TestModuleBAgainstModuleA(unittest.TestCase):
    def test_spliced_text_passes_the_static_rules_of_the_checker(self):
        for fam in gen.FAMILIES:
            plc, h, C, table, text = make_bench(fam)
            ck = chk.Checks(quiet=True)
            chk.static_checks(ck, C, text)
            rows = [r for r in ck.rows if r[0] in ("static: syntax and device rules", "static: write ownership (INTERFACE 1.4) and publication")]
            self.assertTrue(rows)
            self.assertEqual([r for r in rows if not r[2]], [], fam)

    def test_without_module_b_every_move_is_refused_range(self):
        C = chk.Contract(chk.load_regmap())
        plc = chk.Interp(chk.parse(read(IL)), {"POLICY_DEFAULT": 0, "CAP_Z_MAX_SPEED": 20000, "CAP_Z_MAX_ACCEL": 200000, "CAP_R_MAX_SPEED": 40000, "CAP_R_MAX_ACCEL": 400000})
        h = chk.Host(plc, C)
        h.run(3)
        h.clear()
        h.arm(zs=20000, za=200000, rs=40000, ra=400000)
        r = move_rel(h, {8: 100})
        self.assertEqual((r["status"], r["err"], r["axis"]), (2, 21, 8))

    def test_plsy_moves_count_direction_completion_for_z_and_r(self):
        plc, h, C, table, text = make_bench("PLSY")
        self.assertEqual(plc.M[46], 1, "module B sets BODY")
        r = h.send("SET_COUNT", mask=1, axes={0: (0, 0, 0)})
        self.assertEqual((r["status"], r["err"]), (1, 0))
        r = move_rel(h, {0: -1000})
        self.assertEqual((r["status"], r["err"]), (1, 0), r)
        h.run(60)
        st = h.axst(0)
        self.assertEqual(plc.emitted[0], 1000)
        self.assertEqual(plc.net[0], -1000)
        self.assertEqual(st["count"], -1000)
        self.assertEqual(st["state"] & 0b00011, 0b10, "BUSY clear, DONE set")
        self.assertEqual(h.rd("DONE_SEQ"), h.rd("ACK_SEQ"))
        self.assertEqual(plc.dir_flips, [], "DIR must not change while pulses run")
        r = move_rel(h, {0: 400})
        self.assertEqual((r["status"], r["err"]), (1, 0), r)
        h.run(60)
        self.assertEqual((plc.net[0], plc.emitted[0], h.axst(0)["count"]), (-600, 1400, -600))
        r = move_rel(h, {8: 1000})
        self.assertEqual((r["status"], r["err"]), (1, 0), r)
        h.run(60)
        r = move_rel(h, {8: -400})
        h.run(60)
        self.assertEqual((plc.net[8], plc.emitted[8], h.axst(8)["count"]), (600, 1400, 600))
        self.assertEqual(h.rd("AXIS_BUSY_MASK"), 0)
        self.assertEqual(plc.cut, [], "no train was cut in a run that was left to finish")
        for a in range(16):
            if a not in (0, 8):
                self.assertEqual(plc.emitted[a], 0)

    def test_direction_levels_follow_the_table(self):
        for pos_on in (True, False):
            plc, h, C, table, text = make_bench("PLSY", pos_on=pos_on)
            dpin = plc.dirpin[8]
            move_rel(h, {8: 200})
            h.run(30)
            self.assertEqual(plc.Y[dpin], 1 if pos_on else 0, "positive move, dir_positive_on=%s" % pos_on)
            move_rel(h, {8: -200})
            h.run(30)
            self.assertEqual(plc.Y[dpin], 0 if pos_on else 1, "negative move, dir_positive_on=%s" % pos_on)
            self.assertEqual(plc.net[8], 0)

    def test_two_axes_in_one_command(self):
        plc, h, C, table, text = make_bench("PLSY")
        h.send("SET_COUNT", mask=1, axes={0: (0, 0, 0)})
        r = move_rel(h, {0: -500, 8: 700})
        self.assertEqual((r["status"], r["err"]), (1, 0), r)
        h.run(3)
        self.assertEqual(h.rd("AXIS_BUSY_MASK"), (1 << 0) | (1 << 8))
        h.run(60)
        self.assertEqual((plc.net[0], plc.net[8], h.rd("AXIS_BUSY_MASK")), (-500, 700, 0))
        self.assertEqual(h.rd("DONE_SEQ"), h.rd("ACK_SEQ"))

    def test_stop_cuts_the_train_in_the_same_scan_and_marks_the_axis_aborted(self):
        for fam in gen.FAMILIES:
            plc, h, C, table, text = make_bench(fam)
            h.send("SET_COUNT", mask=1, axes={0: (0, 0, 0)})
            move_rel(h, {0: -4000})
            h.run(10)
            self.assertEqual(h.axst(0)["state"] & 1, 1, "BUSY")
            before = plc.emitted[0]
            self.assertTrue(0 < before < 4000, before)
            h.p.put(C.A["STOP_REQ"], 1)
            h.run(1)
            after_stop_scan = plc.emitted[0]
            self.assertEqual(plc.cut, [0], "the train is cut when the stop is consumed")
            h.run(60)
            self.assertEqual(plc.emitted[0], after_stop_scan, "no pulse after the cut")
            st = h.axst(0)
            self.assertEqual(st["state"] & 0b01111, 0b0100, "ABORTED only: not BUSY, not DONE, COUNT_VALID cleared")
            self.assertEqual(st["count"], 0, "an aborted move leaves the commanded count untouched")
            self.assertEqual(h.rd("STATE") & 0b10, 0b10)
            self.assertEqual(h.rd("STOP_CAUSE"), 2)
            r = h.send("MOVE_REL", mask=1, axes={0: (-10, 1000, 1000)})
            self.assertEqual((r["status"], r["err"]), (2, 10), "STOP_LATCHED: refused")

    def test_a_move_while_an_aborted_train_still_runs_is_refused_on_the_plain_paths(self):
        """Review findings 2 and 5 on the PLSY and pulses/s^2 DRVI paths (no reason word there): with the decelerated-stop variant
        of the stand-in, a move sent while the aborted train still runs is NOT STARTED and reported as PFAULT; its DIR is not
        touched under the running train, and the old train's end is never reported as DONE."""
        for fam in gen.FAMILIES:
            plc, h, C, table, text = make_bench(fam, coast_scans=200)
            r = move_rel(h, {8: -40000})
            self.assertEqual((r["status"], r["err"]), (1, 0), fam)
            h.run(10)
            count0 = h.axst(8)["count"]
            h.p.put(C.A["STOP_REQ"], 1)
            h.run(1)
            self.assertEqual((plc.coasting, plc.cut), ([8], []), "%s: the train runs on after its rung opened" % fam)
            self.assertEqual(h.clear()["status"], 1, fam)
            self.assertEqual(h.arm(zs=20000, za=200000, rs=40000, ra=400000)["status"], 1, fam)
            dpin = plc.dirpin[8]
            dir_before = plc.Y[dpin]
            r = move_rel(h, {8: 500})
            self.assertEqual((r["status"], r["err"]), (1, 0), fam)
            self.assertEqual(plc.Y[dpin], dir_before, "%s: DIR untouched under the running train" % fam)
            h.run(2)
            st = h.axst(8)
            self.assertEqual(h.rd("FAULT_CODE"), 1, "%s: PULSE_ENGINE" % fam)
            self.assertEqual(st["state"] & 0b10111, 0b10000, "%s: axis FAULT, not BUSY, DONE or ABORTED" % fam)
            h.run(220)
            st = h.axst(8)
            self.assertEqual((plc.coast_ends, plc.jobs), ([8], {}), "%s: the old train ended and no new one started" % fam)
            self.assertEqual(st["state"] & 0b10111, 0b10000, "%s: never DONE" % fam)
            self.assertEqual(st["count"], count0, "%s: COUNT never advanced" % fam)
            self.assertEqual(plc.dir_flips, [], "%s: DIR never changed while pulses ran" % fam)

    def test_pulse_engine_that_never_shows_busy_is_a_pulse_fault(self):
        plc, h, C, table, text = make_bench("PLSY", stuck=(8,))
        r = move_rel(h, {8: 1000})
        self.assertEqual((r["status"], r["err"]), (1, 0))
        h.run(10)
        self.assertEqual(h.rd("FAULT_CODE"), 0, "inside the 100 ms start timeout")
        h.run(40)
        st = h.axst(8)
        self.assertEqual(h.rd("FAULT_CODE"), 1, "PULSE_ENGINE")
        self.assertEqual(h.rd("STOP_CAUSE"), 5)
        self.assertEqual(h.rd("STATE") & 0b10010, 0b10010, "STOP_LATCHED and FAULT")
        self.assertEqual((st["err"], st["state"] & 0b10000), (1, 0b10000))
        self.assertEqual(plc.emitted[8], 0)
        self.assertEqual(st["state"] & 0b00001, 0, "BUSY cleared by the stop actions")
        self.assertEqual(plc.M[47], 0, "the fault condition ends once A has cleared BUSY")
        r = h.clear()
        self.assertEqual((r["status"], r["err"]), (1, 0), r)
        self.assertEqual(h.rd("STATE") & 0b10010, 0)

    def test_drvi_writes_accel_to_the_ramp_register_and_counts(self):
        plc, h, C, table, text = make_bench("DRVI")
        r = move_rel(h, {8: -300}, speed=10000, accel=123456)
        self.assertEqual((r["status"], r["err"]), (1, 0), r)
        h.run(40)
        reg = int(table["axes"][8]["ramp_reg"][1:])
        self.assertEqual(plc.D[reg] | (plc.D[reg + 1] << 16), 123456)
        self.assertEqual((plc.net[8], plc.emitted[8], h.axst(8)["count"]), (-300, 300, -300))
        self.assertEqual(plc.Y[plc.dirpin[8]], 0, "DDRVI drives DIR OFF for a negative move")
        self.assertEqual(h.axst(8)["state"] & 0b11, 0b10)

    def test_a_refused_move_never_reaches_module_b(self):
        plc, h, C, table, text = make_bench("PLSY")
        r = h.send("MOVE_REL", mask=1 << 8, axes={8: (100, 0, 100)})
        self.assertEqual((r["status"], r["err"], r["axis"]), (2, 21, 8))
        h.run(20)
        self.assertEqual((plc.emitted[8], plc.jobs, h.axst(8)["state"] & 1), (0, {}, 0))


# ------------------------------------------------------------------------------------------------ best-estimate build
def guess_doc():
    return json.loads(read(GUESS))


def guess_table():
    """The shipped table completed from axis_pins.guess.json, exactly as the generator's --guess does it. In memory only."""
    table, used, kept, caps = gen.apply_guess(json.loads(read(PINS)), guess_doc())
    return table, used, kept, caps


def b_specials(table):
    """The special devices module B may use for this table: busy flags, +9 stop flags, the ramp enable flag, and the
    +2, +3, +4, +8, +9 registers of each block (base speed, maximum speed, the two ramp times)."""
    out = set()
    for ax in table["axes"]:
        n = int(ax["busy_flag"][1:])
        out |= {"M%d" % n, "M%d" % (n + 9)}
        b = int(ax["d_block"][1:])
        out |= {"D%d" % (b + k) for k in (2, 3, 4, 8, 9)}
    if table.get("ramp_enable_flag"):
        out.add(table["ramp_enable_flag"])
    return out


class MsPulseInterp(PulseInterp):
    """PulseInterp plus a STAND-IN for the ms ramp path: DMUL and DDIV, the channel blocks' special registers and flags named
    by the table, the +9 pulse stop command (ON: the train stops at once and no new train starts), and a record of the ramp
    words seen when each train starts. NOT the clone: still a constant-rate train, the ramp is only recorded.
    protected: special registers whose writes are ignored (a stand-in for a word that does not take its value).
    flag_cuts False: the +9 pulse stop command does NOT stop a running train (the GUESS it rests on is wrong, or the table's
    abort_stop_flag is false). With coast_scans that is the case where the old train outlives an abort."""

    def __init__(self, prog, overrides, table, stuck=(), protected=(), coast_scans=0, flag_cuts=True):
        PulseInterp.__init__(self, prog, overrides, table, stuck, coast_scans=coast_scans)
        self.flag_cuts = flag_cuts
        self.M = bytearray(8600)
        self.D = [0] * 8600
        self.block = [int(ax["d_block"][1:]) for ax in self.axes]
        self.stopn = [n + 9 for n in self.busyn]
        rf = table.get("ramp_enable_flag")
        self.rampflag = int(rf[1:]) if rf else None
        self.readable_m = set(self.busyn) | set(self.stopn) | ({self.rampflag} if self.rampflag else set())
        self.writable_m = set(self.stopn) | ({self.rampflag} if self.rampflag else set())
        self.regs = {b + k for b in self.block for k in (2, 3, 4, 8, 9)}
        self.protected = set(protected)
        self.starts = []           # (axis, accel ms, decel ms, max speed, base speed, ramp flag, count, rate)
        self.flag_stops = []

    def bit(self, o):
        if o[0] == "M" and o[1] >= 8000 and o[1] not in (8000, 8002):
            if o[1] not in self.readable_m:
                raise chk.ILError("special relay M%d is not modelled" % o[1])
            return bool(self.M[o[1]])
        return chk.Interp.bit(self, o)

    def setbit(self, o, v):
        if o[0] == "M" and o[1] >= 8000:
            if o[1] not in self.writable_m:
                raise chk.ILError("write to special relay M%d" % o[1])
            self.M[o[1]] = 1 if v else 0
            if v and o[1] in self.stopn and self.flag_cuts:
                a = self.stopn.index(o[1])
                pul = chk.decode(self.axes[a]["pul"])[1]
                if pul in self.jobs:
                    del self.jobs[pul]
                    self.M[self.busyn[a]] = 0
                    self.flag_stops.append(a)
            return
        chk.Interp.setbit(self, o, v)

    def _wreg(self, n, v):
        if n not in self.regs:
            raise chk.ILError("D%d is not a modelled special register" % n)
        if n not in self.protected:
            self.D[n] = v & 0xFFFF

    def ww(self, o, v):
        if o[0] == "D" and o[1] >= 8000:
            return self._wreg(o[1], v)
        return chk.Interp.ww(self, o, v)

    def wd(self, o, v):
        if o[0] == "D" and o[1] >= 8000:
            self._wreg(o[1], v & 0xFFFF)
            self._wreg(o[1] + 1, (v >> 16) & 0xFFFF)
            return
        return chk.Interp.wd(self, o, v)

    def apply(self, ins, power, r):
        a_ = [chk.decode(t) for t in ins.args]
        if ins.op == "DMUL":
            if power:
                p = (chk.s32(self.rd(a_[0])) * chk.s32(self.rd(a_[1]))) & 0xFFFFFFFFFFFFFFFF
                for i in range(4):
                    self.ww(("D", a_[2][1] + i), (p >> (16 * i)) & 0xFFFF)
            return
        if ins.op == "DDIV":
            if power:
                x, y = chk.s32(self.rd(a_[0])), chk.s32(self.rd(a_[1]))
                if y == 0:
                    raise chk.ILError("DDIV by zero in %s" % r.rid)
                q = abs(x) // abs(y) * (1 if (x >= 0) == (y > 0) else -1)
                self.wd(a_[2], q)
                self.wd(("D", a_[2][1] + 2), x - q * y)
            return
        if ins.op == "DDRVI" and power:
            pul = a_[2][1]
            a = self.pul[pul]
            if self.M[self.stopn[a]]:
                self.prev_on[pul] = True
                return                                  # stand-in: no train starts while the stop command is ON
            fresh = pul not in self.jobs and pul not in self.done_latch and a not in self.stuck
            PulseInterp.apply(self, ins, power, r)
            if fresh and pul in self.jobs:
                b = self.block[a]
                self.starts.append((a, self.D[b + 8], self.D[b + 9], self.D[b + 3] | (self.D[b + 4] << 16), self.D[b + 2],
                                    bool(self.M[self.rampflag]) if self.rampflag else None,
                                    chk.s32(self.rd(a_[0])), self.rd(a_[1])))
            return
        return PulseInterp.apply(self, ins, power, r)


def make_guess_bench(stuck=(), protected=(), coast_scans=0, flag_cuts=True, text=None):
    """The COMMITTED best-estimate file, run as it is (its CAP lines included), with the guess-completed table.
    text: a mutated copy of it instead (for the tests that prove a check can fail)."""
    table = guess_table()[0]
    text = read(GUESS_IL) if text is None else text
    plc = MsPulseInterp(chk.parse(text), {"POLICY_DEFAULT": 0}, table, stuck, protected, coast_scans=coast_scans, flag_cuts=flag_cuts)
    C = chk.Contract(chk.load_regmap())
    h = chk.Host(plc, C)
    h.run(3)
    r = h.clear()
    assert r["status"] == 1, r
    r = h.arm(zs=20000, za=200000, rs=40000, ra=400000)
    assert r["status"] == 1, r
    return plc, h, C, table, text


def ceil_t(speed, accel):
    return -(-1000 * speed // accel)


class TestBestEstimateFile(unittest.TestCase):
    """axis_pins.guess.json: every value labelled, none MEASURED, each with the bench test that replaces it."""

    def test_every_entry_is_labelled_explained_and_never_a_measurement(self):
        raw = read(GUESS)
        self.assertTrue(raw.isascii())
        g = json.loads(raw)
        self.assertIn(gen.GUESS_MARK, g["_status"])
        for needle in ("NOTHING here is MEASURED", "BENCH ONLY", "NO-GO", "never merged into it", "needs a person"):
            self.assertIn(needle, g["_status"], needle)
        entries = [("top." + k, e) for k, e in g["top"].items()] + [("axes." + k, e) for k, e in g["axes"].items()] + \
                  [("caps." + k, e) for k, e in g["caps"].items()]
        self.assertEqual(sorted(g["top"]), sorted(gen.GUESS_TOP))
        self.assertEqual(sorted(g["axes"]), sorted(gen.GUESS_AXIS))
        self.assertEqual(sorted(g["caps"]), sorted(gen.CAP_TAGS))
        for name, e in entries:
            self.assertIn(e["label"], gen.GUESS_LABELS, name)
            self.assertGreater(len(e["why"]), 20, name)
            self.assertTrue(e["settled_by"].strip(), name)
            self.assertNotIn(e["label"], ("MEASURED", "CONFIRMED"), name)
        self.assertNotRegex(raw, r"([1-9])\1{6,}", "no keyword-like run of one repeated digit")

    def test_the_document_values_match_the_factory_table_and_the_manual(self):
        g = guess_doc()
        self.assertEqual(g["axes"]["d_block"]["values"], ["D" + f[1:] for f in FACTORY_BUSY], "D base = the M base digits")
        self.assertEqual(g["axes"]["ramp_reg"]["values"], ["D%d" % (int(f[1:]) + 8) for f in FACTORY_BUSY], "+8 acceleration time")
        top = g["top"]
        self.assertEqual((top["speed_hz_min"]["value"], top["speed_hz_max"]["value"], top["count_abs_max"]["value"]), (10, 200000, 999999))
        self.assertEqual({k: top[k]["label"] for k in ("ramp_reg_unit", "speed_hz_min", "speed_hz_max", "count_abs_max")},
                         {"ramp_reg_unit": "DOC", "speed_hz_min": "DOC", "speed_hz_max": "DOC", "count_abs_max": "DOC"})
        self.assertEqual(top["ramp_reg_unit"]["value"], "ms")
        for k in ("family", "start_timeout_ms", "ramp_time_ms_min", "ramp_time_ms_max", "ramp_enable_flag", "abort_stop_flag"):
            self.assertEqual(top[k]["label"], "GUESS", k)
        self.assertEqual(g["caps"]["CAP_Z_MAX_ACCEL"]["value"], 1000 * top["speed_hz_max"]["value"] // top["ramp_time_ms_min"]["value"])

    def test_it_fills_exactly_the_shipped_nulls_and_the_ms_facts_and_the_result_is_usable(self):
        shipped = json.loads(read(PINS))
        table, used, kept, caps = guess_table()
        self.assertEqual(json.loads(read(PINS)), shipped, "apply_guess never modifies its input")
        self.assertEqual(kept, [], "the shipped table has no value that differs from the guess file")
        fields = {f for f, _, _ in used}
        shipped_nulls = {k for k in ("family", "start_timeout_ms", "ramp_reg_unit") if shipped[k] is None}
        shipped_nulls |= {"axes[%d].%s" % (a, k) for a, ax in enumerate(shipped["axes"]) for k in ("dir_positive_on", "ramp_reg") if ax[k] is None}
        self.assertLessEqual(shipped_nulls, fields, "every shipped null is filled")
        extra = fields - shipped_nulls
        self.assertEqual(extra, {k for k, _, _ in gen.MS_LIMITS} | {"ramp_enable_flag", "abort_stop_flag"} |
                         {"axes[%d].d_block" % a for a in range(16)}, "only the ms-path facts are added beyond the nulls")
        self.assertEqual(gen.check_table(table, REGMAP_DOC), [])
        self.assertEqual(sorted(caps), sorted(gen.CAP_TAGS))

    def test_a_value_already_in_axis_pins_always_wins(self):
        pins = json.loads(read(PINS))
        pins["family"] = "PLSY"
        pins["start_timeout_ms"] = 120
        pins["axes"][3]["dir_positive_on"] = False
        table, used, kept, caps = gen.apply_guess(pins, guess_doc())
        self.assertEqual((table["family"], table["start_timeout_ms"], table["axes"][3]["dir_positive_on"]), ("PLSY", 120, False))
        self.assertIn(("family", "PLSY", "DRVI"), kept)
        self.assertIn(("start_timeout_ms", 120, 200), kept)
        self.assertIn(("axes[3].dir_positive_on", False, True), kept)
        self.assertNotIn("family", {f for f, _, _ in used})
        self.assertEqual(pins["axes"][4]["dir_positive_on"], None, "the input copy is untouched")

    def test_a_kept_pulses_per_s2_unit_is_never_mixed_with_the_millisecond_registers(self):
        """Review finding 3. If axis_pins.json says pulses_per_s2, the guess file's d_block and ramp_reg (time words such as D8348)
        must not fill its nulls: the build would write a 32-bit ACCEL across the two time words. Refused, nothing written."""
        for fam in (None, "DRVI", "PLSY"):
            pins = json.loads(read(PINS))
            pins["ramp_reg_unit"] = "pulses_per_s2"
            pins["family"] = fam
            with self.assertRaises(gen.Refusal) as cm:
                gen.apply_guess(pins, guess_doc())
            msg = "\n".join(cm.exception.problems)
            self.assertIn("refusing to mix units", msg, fam)
            self.assertIn("'pulses_per_s2' (kept from axis_pins.json)", msg, fam)
            self.assertIn("d_block and ramp_reg", msg, fam)
        with tempfile.TemporaryDirectory() as d:
            pins = json.loads(read(PINS))
            pins["ramp_reg_unit"] = "pulses_per_s2"
            path = os.path.join(d, "pins.json")
            with open(path, "w", encoding="utf-8") as f:
                json.dump(pins, f)
            out = os.path.join(d, "head_v0.guess.il.txt")
            rc, so, se = run_main(["--pins", path, "--guess", GUESS, "--splice-into", IL, "--out", out])
            self.assertEqual((rc, so), (2, ""))
            self.assertIn("refusing to mix units", se)
            self.assertFalse(os.path.exists(out))
        # The message names where the unit came from (verifier, finding 3 wording): from the guess file itself, or from neither file.
        g = guess_doc()
        g["top"]["ramp_reg_unit"]["value"] = "pulses_per_s2"
        with self.assertRaises(gen.Refusal) as cm:
            gen.apply_guess(json.loads(read(PINS)), g)
        msg = "\n".join(cm.exception.problems)
        self.assertIn("refusing to mix units", msg)
        self.assertIn("'pulses_per_s2' (from the guess file)", msg)
        self.assertNotIn("neither file gives one", msg)
        self.assertNotIn("kept from axis_pins.json", msg)
        g = guess_doc()
        del g["top"]["ramp_reg_unit"]
        with self.assertRaises(gen.Refusal) as cm:
            gen.apply_guess(json.loads(read(PINS)), g)
        msg = "\n".join(cm.exception.problems)
        self.assertIn("refusing to mix units", msg)
        self.assertIn("None (neither file gives one)", msg)
        # and the direct route: a pulses_per_s2 table whose ramp_reg is a time word is refused by check_table itself
        t = guess_table()[0]
        t["ramp_reg_unit"] = "pulses_per_s2"
        problems = gen.check_table(t, REGMAP_DOC)
        self.assertEqual(sum(1 for p in problems if "lies in the special registers D8000-D8511" in p), 16, problems)
        self.assertIsNotNone(refused(t))
        # the shipped table plus the guess file still completes (its unit is null, the guess file's "ms" fills it)
        self.assertEqual(gen.check_table(guess_table()[0], REGMAP_DOC), [])

    def test_a_malformed_guess_file_is_refused(self):
        def bad(fn):
            g = guess_doc()
            fn(g)
            with self.assertRaises(gen.Refusal):
                gen.apply_guess(json.loads(read(PINS)), g)

        bad(lambda g: g["top"]["family"].update(label="MEASURED"))
        bad(lambda g: g["top"]["family"].update(label="CONFIRMED"))
        bad(lambda g: g["top"]["family"].pop("settled_by"))
        bad(lambda g: g["top"]["family"].update(why="x"))
        bad(lambda g: g["top"]["family"].pop("value"))
        bad(lambda g: g.update(layout_id=404))
        bad(lambda g: g.update(_status="filled"))
        bad(lambda g: g["top"].update(pul={"value": "Y0", "label": "GUESS", "why": "x" * 30, "settled_by": "T4"}))
        bad(lambda g: g["axes"]["d_block"]["values"].pop())
        bad(lambda g: g["caps"]["CAP_Z_MAX_SPEED"].update(value=0))
        bad(lambda g: g["caps"]["CAP_Z_MAX_SPEED"].update(value=True))
        bad(lambda g: g["caps"].update(CAP_X={"value": 1, "label": "GUESS", "why": "x" * 30, "settled_by": "T5"}))
        with self.assertRaises(gen.Refusal):
            gen.apply_guess(json.loads(read(PINS)), [])

    def test_ms_table_rules(self):
        base = guess_table()[0]

        def mut(fn):
            t = copy.deepcopy(base)
            fn(t)
            return gen.check_table(t, REGMAP_DOC)

        self.assertEqual(mut(lambda t: None), [])
        cases = [
            lambda t: t.update(ramp_time_ms_min=6000),
            lambda t: t.update(ramp_time_ms_min=0),
            lambda t: t.update(ramp_time_ms_max=40000),
            lambda t: t.update(speed_hz_min=300000),
            lambda t: t.update(speed_hz_max=True),
            lambda t: t.update(speed_hz_max=3000000),
            lambda t: t.update(count_abs_max="999999"),
            lambda t: t.update(ramp_enable_flag="M100"),
            lambda t: t.update(ramp_enable_flag="M8000"),
            lambda t: t.update(ramp_enable_flag="M8345"),
            lambda t: t.update(ramp_enable_flag=True),
            lambda t: t.update(abort_stop_flag=None),
            lambda t: t.update(abort_stop_flag=1),
            lambda t: t["axes"][0].update(d_block="D8350"),
            lambda t: t["axes"][0].update(d_block="D340"),
            lambda t: t["axes"][0].update(d_block="D8505"),
            lambda t: t["axes"][0].update(d_block="M8340"),
            lambda t: t["axes"][0].update(ramp_reg="D8349"),
            lambda t: t["axes"][0].update(ramp_reg=None),
            lambda t: t["axes"][0].update(dir_positive_on=False),
        ]
        for i, fn in enumerate(cases):
            self.assertTrue(mut(fn), "case %d must refuse" % i)
        self.assertEqual(mut(lambda t: t.update(ramp_enable_flag=False)), [], "false means no flag is driven")
        self.assertEqual(mut(lambda t: t.update(abort_stop_flag=False)), [])


class TestBestEstimateBuild(unittest.TestCase):
    """head_v0.guess.il.txt and its drawing: reproducible from the committed inputs, marked, and run on the model."""

    def test_the_committed_build_is_exactly_what_the_generator_makes(self):
        with tempfile.TemporaryDirectory() as d:
            out = os.path.join(d, "head_v0.guess.il.txt")
            rc, so, se = run_main(["--guess", GUESS, "--splice-into", IL, "--out", out])
            self.assertEqual((rc, so, se), (0, "", ""))
            self.assertEqual(read(out), read(GUESS_IL), "regenerate head_v0.guess.il.txt (LADDER-README section 7)")
        self.assertEqual(chk.draw_ladder(read(GUESS_IL), "head_v0.guess.il.txt"), read(GUESS_LAD), "redraw head_v0.guess.ladder.txt")

    def test_the_drawing_carries_the_banners_and_never_says_module_b_is_absent(self):
        """Review findings 15 and 24: the drawing is part of the build, so it carries the BEST-ESTIMATE banner and the note
        under it, names its own source, draws module B under its own header, and keeps the NOT MEASURED notes on the CAP rung."""
        lad = read(GUESS_LAD)
        for needle in ("BEST-ESTIMATE", "NOT MEASURED", "BENCH ONLY", "ARM is possible", "NOTHING here is MEASURED",
                       "Gates G0-G8 stay NOT PASSED", "needs a person", "module B IS present",
                       "ASCII ladder of head_v0.guess.il.txt (module A and the generated module B)", "(reason 4)",
                       "NOT compiled", "UNKNOWN", sha(GUESS), sha(PINS)):
            self.assertIn(needle, lad, needle)
        for stale in ("is not drawn", "Not drawn in v0", "head_v0.ladder.txt  ASCII ladder of head_v0.il.txt (module A)",
                      "BLOCKED on the seller's manual", "facts of the clone board"):
            self.assertNotIn(stale, lad, stale)
        first = lad.splitlines()[:3]
        self.assertTrue(first[0].startswith("=" * 20) and first[1].startswith("BEST-ESTIMATE BUILD. NOT FOR THE HEAD. BENCH ONLY"), first)
        self.assertEqual(lad.count("BEST-ESTIMATE BUILD. NOT FOR THE HEAD. BENCH ONLY"), 2, "top of the drawing and top of module B")
        cap = lad[lad.index("R0009 [S1]"):lad.index("R0010 [S1]")]
        _, _, _, caps = guess_table()
        for tag in gen.CAP_TAGS:
            self.assertRegex(cap, r"(?m)^    IL: DMOV K%d D\d+ ;@%s ; GUESS from axis_pins.guess.json, NOT MEASURED$" % (caps[tag][0], tag))
        self.assertIn("ARM is possible with these guessed ceilings", cap)
        self.assertLess(lad.index("MODULE B INSERTION POINT"), lad.index("B0001 [S4]"))
        self.assertEqual(lad.rstrip().splitlines()[-1], "|--[END]|")
        # The plain drawing is untouched by all of this.
        plain = read(os.path.join(HERE, "head_v0.ladder.txt"))
        self.assertTrue(plain.startswith(chk.LAD_HEADER))
        for absent in ("BEST-ESTIMATE", "ARM is possible", "IL: DMOV", "ARM stays refused", "DEVICES.md section 3"):
            self.assertNotIn(absent, plain, absent)

    def test_the_drawing_points_module_b_repeats_at_section_3_and_says_the_file_is_generated(self):
        """Verifier, finding 24 residual: a module B repeat range is not strided by DEVICES.md section 2. And the note under the
        banner says the build is GENERATED, so module A's 'hand-maintained' comment is not taken for this file."""
        lad = read(GUESS_LAD)
        self.assertIn(chk.LAD_READING_B, lad)
        b_rep = [ln for ln in lad.splitlines() if ln.startswith("  ... repeat for axes 2..15: rungs B")]
        self.assertTrue(b_rep, "module B has a repeat range")
        for ln in b_rep:
            self.assertIn("DEVICES.md section 3", ln)
            self.assertNotIn("DEVICES.md section 2", ln)
        r_rep = [ln for ln in lad.splitlines() if ln.startswith("  ... repeat for axes 2..15: rungs R")]
        self.assertTrue(r_rep and all("DEVICES.md section 2" in ln for ln in r_rep))
        text = read(GUESS_IL)
        for doc in (text, lad):
            self.assertIn("This build is GENERATED: the IL by gen_axis_blocks.py --guess, its drawing from the IL by "
                          "check_il_parity.py --draw.", doc)
            self.assertIn("Never edit either file", doc)
            self.assertNotIn("This file is GENERATED by gen_axis_blocks.py", doc)
            # The R8 / COM2 refusal of axes 4 and 6 travels with the build, in both files, computed from the table used.
            self.assertIn("No move on those axes goes through this build until hamed resolves the COM2 collision (T15-14)", doc)
            self.assertIn("axis 4 (channel Y4): D8412 to D8414, D8418 and D8419.", doc)
            self.assertIn("axis 6 (channel Y6): D8438 (its other writes, D8432 to D8434 and D8439, lie outside the span).", doc)
            self.assertEqual(len(re.findall(r"(?m)^;?\s*axis \d+ \(channel Y\d+\): D", doc)), 2, "only axes 4 and 6 write in the span")
        self.assertLess(text.index("This build is GENERATED"), text.index("; head_v0.il.txt  Head PLC ladder v0"))

    def test_arm_is_never_claimed_while_a_ceiling_is_still_zero(self):
        """Verifier, findings 15/24: a guess file that fills only some CAP lines leaves the others at K0, and module A refuses ARM
        while any ceiling is 0. Neither the IL banner nor the drawing may then say that ARM is possible."""
        g = guess_doc()
        del g["caps"]["CAP_R_MAX_SPEED"]
        del g["caps"]["CAP_R_MAX_ACCEL"]
        with tempfile.TemporaryDirectory() as d:
            gp = os.path.join(d, "two_caps.guess.json")
            with open(gp, "w", encoding="utf-8") as f:
                json.dump(g, f)
            out = os.path.join(d, "two_caps.guess.il.txt")
            rc, so, se = run_main(["--guess", gp, "--splice-into", IL, "--out", out])
            self.assertEqual((rc, so, se), (0, "", ""))
            text = read(out)
        lad = chk.draw_ladder(text, "two_caps.guess.il.txt")
        for doc in (text, lad):
            self.assertNotIn("ARM is possible", doc)
            self.assertIn("ARM stays refused", doc)
        self.assertRegex(text, r"(?m)^DMOV K0 D984 ;@CAP_R_MAX_SPEED$")
        self.assertRegex(text, r"(?m)^DMOV K0 D986 ;@CAP_R_MAX_ACCEL$")
        self.assertIn("2 of the 4 CAP lines still", text)
        self.assertIn("hold K0 (CAP_R_MAX_SPEED CAP_R_MAX_ACCEL; neither guessed nor measured).", text)
        cap = lad[lad.index("R0009 [S1]"):lad.index("R0010 [S1]")]
        self.assertIn("DMOV K0 D984", cap)
        self.assertIn("ARM stays refused while any ceiling is 0: 2 of the 4 ceilings here are 0 (CAP_R_MAX_SPEED CAP_R_MAX_ACCEL)", cap)
        # No CAP line guessed at all: the banner still says ARM stays refused, all four at K0.
        g = guess_doc()
        g["caps"] = {}
        with tempfile.TemporaryDirectory() as d:
            gp = os.path.join(d, "no_caps.guess.json")
            with open(gp, "w", encoding="utf-8") as f:
                json.dump(g, f)
            out = os.path.join(d, "no_caps.guess.il.txt")
            rc, so, se = run_main(["--guess", gp, "--splice-into", IL, "--out", out])
            self.assertEqual((rc, so, se), (0, "", ""))
            text = read(out)
        self.assertNotIn("ARM is possible", text)
        self.assertIn("4 of the 4 CAP lines still", text)
        self.assertNotIn("ARM is possible", chk.draw_ladder(text, "no_caps.guess.il.txt"))
        # All four guessed, as committed: the claim is made, once per CAP line in each banner and once on the CAP rung.
        committed = read(GUESS_IL)
        self.assertEqual(committed.count("ARM is possible with this build"), 2 * len(gen.CAP_TAGS))
        self.assertNotIn("ARM stays refused", committed)
        self.assertEqual(read(GUESS_LAD).count("ARM is possible with these guessed ceilings"), 1)

    def test_the_r8_note_follows_the_table_and_is_absent_when_no_channel_word_is_written(self):
        """Verifier, after the review round: the axes-4/6 note must come from the table actually used. A PLSY table (a
        plausible T16 result) writes no channel word, so the build must carry no R8 note and no D84xx write."""
        with open(PINS, "r", encoding="utf-8") as f:
            pins = json.load(f)
        pins["family"] = "PLSY"
        with tempfile.TemporaryDirectory() as d:
            pp = os.path.join(d, "plsy.pins.json")
            with open(pp, "w", encoding="utf-8") as f:
                json.dump(pins, f)
            out = os.path.join(d, "plsy.guess.il.txt")
            rc, so, se = run_main(["--pins", pp, "--guess", GUESS, "--splice-into", IL, "--out", out])
            self.assertEqual((rc, so), (0, ""), se)
            text = read(out)
        code = [ln.split(";", 1)[0] for ln in text.splitlines() if not ln.lstrip().startswith(";")]
        self.assertFalse([c for c in code if re.search(r"\bD84[0-9]{2}\b", c)], "a PLSY build writes no channel word")
        self.assertNotIn("Bench rule R8 keeps", text)
        self.assertNotIn("Bench rule R8 keeps", chk.draw_ladder(text, "plsy.guess.il.txt"))
        # The unit tests of the helper itself: the span, the rendering, and the ms-only condition.
        self.assertEqual(gen._words([8412, 8413, 8414, 8418, 8419]), "D8412 to D8414, D8418 and D8419")
        self.assertEqual(gen._words([8438]), "D8438")
        self.assertEqual(gen.r8_note({"family": "DRVI", "ramp_reg_unit": "pulses_per_s2", "axes": [{"d_block": "D8410"}]}), "")
        note = gen.r8_note({"family": "DRVI", "ramp_reg_unit": "ms", "axes": [{"d_block": "D8340", "busy_flag": "M8340", "pul": "Y0"},
                                                                                {"d_block": "D8430", "busy_flag": "M8429", "pul": "Yx"}]})
        self.assertNotIn("axis 0", note)
        self.assertIn("axis 1 (channel Yx): D8438 and M8438 on an abort", note)

    def test_a_ceiling_typed_into_the_il_is_never_called_a_guess_in_the_drawing(self):
        """Lead, after the review round: patch_caps keeps a CAP line that already holds a non-zero value, and the IL banner lists
        it as 'kept from the IL'. The drawing's CAP-rung note must not then call every ceiling a guess."""
        il_text = read(IL)
        typed = re.sub(r"(?m)^DMOV K0 (D\d+) ;@CAP_Z_MAX_SPEED$", r"DMOV K12345 \1 ;@CAP_Z_MAX_SPEED", il_text, count=1)
        self.assertNotEqual(typed, il_text, "the CAP_Z_MAX_SPEED line was found and typed in")
        with tempfile.TemporaryDirectory() as d:
            il = os.path.join(d, "typed.il.txt")
            with open(il, "w", encoding="utf-8", newline="") as f:
                f.write(typed)
            out = os.path.join(d, "typed.guess.il.txt")
            rc, so, se = run_main(["--guess", GUESS, "--splice-into", il, "--out", out])
            self.assertEqual((rc, so, se), (0, "", ""))
            text = read(out)
        self.assertIn("kept from the IL: CAP_Z_MAX_SPEED = 12345 (the line was not K0)", text)
        lad = chk.draw_ladder(text, "typed.guess.il.txt")
        cap = lad[lad.index("R0009 [S1]"):lad.index("R0010 [S1]")]
        self.assertNotIn("Each is a GUESS", cap)
        self.assertNotIn("ARM is possible with these guessed ceilings", cap)
        self.assertIn("ARM is possible with these ceilings: none of them is 0. Those marked NOT MEASURED above are a GUESS;", cap)
        self.assertIn("CAP_Z_MAX_SPEED kept from the IL as typed there", cap)
        self.assertIn("The title's '0 = not measured' describes a ceiling line still at K0; none is here.", cap)
        self.assertNotIn("where all four are 0", cap, "the spliced IL was not all zeros")
        self.assertEqual(sum(1 for ln in cap.splitlines() if ln.startswith("    IL: ") and ";@CAP_" in ln), 3,
                         "three guessed CAP lines are copied with their note; the typed one carries none")

    def test_the_build_is_marked_at_the_top_and_in_module_b_and_lists_every_guess(self):
        text = read(GUESS_IL)
        head = text.split("\n", 40)[:40]
        self.assertTrue(head[1].startswith("; BEST-ESTIMATE BUILD. NOT FOR THE HEAD. BENCH ONLY"), head[1])
        self.assertEqual(text.count("; BEST-ESTIMATE BUILD. NOT FOR THE HEAD. BENCH ONLY"), 2, "top of file and top of module B")
        for needle in ("NOTHING here is MEASURED", "Gates G0-G8 stay NOT PASSED", "needs a person", "module B IS present",
                       sha(GUESS), sha(PINS)):
            self.assertIn(needle, text, needle)
        _, used, _, caps = guess_table()
        banner = text[:text.index("; head_v0.il.txt  Head PLC ladder v0")]
        for field, value, label in used:
            key = re.sub(r"axes\[\d+\]\.", "axes[*].", field)
            self.assertIn(";   %s = " % key, banner, field)
        for tag in gen.CAP_TAGS:
            self.assertIn(";   %s = %d" % (tag, caps[tag][0]), banner)
            self.assertRegex(text, r"(?m)^DMOV K%d D\d+ ;@%s ; GUESS from axis_pins.guess.json, NOT MEASURED$" % (caps[tag][0], tag))
        self.assertNotIn(";@B_INSERT", banner.replace(";@B_INSERT_BEGIN\n", ""), "the banner never spells a marker")

    def test_module_a_is_unchanged_in_the_build_except_the_four_cap_lines(self):
        a = read(IL).split("\n")
        g = read(GUESS_IL)
        g = g[g.index("; head_v0.il.txt  Head PLC ladder v0"):].split("\n")
        bi, ei = g.index(";@B_INSERT_BEGIN"), g.index(";@B_INSERT_END")
        g = g[:bi + 1] + g[ei:]
        self.assertEqual(len(a), len(g))
        diff = [(x, y) for x, y in zip(a, g) if x != y]
        self.assertEqual(len(diff), 4, diff)
        for x, y in diff:
            self.assertRegex(x, r"^DMOV K0 D98\d ;@CAP_")
            self.assertRegex(y, r"^DMOV K[1-9]\d* D98\d ;@CAP_")

    def test_out_name_without_guess_is_refused_and_nothing_written(self):
        with tempfile.TemporaryDirectory() as d:
            for name in ("head_v1.il.txt", "guess.il.txt", "headguess.il.txt"):
                out = os.path.join(d, name)
                rc, so, se = run_main(["--guess", GUESS, "--splice-into", IL, "--out", out])
                self.assertEqual((rc, so), (2, ""), name)
                self.assertIn("'.guess.'", se)
                self.assertFalse(os.path.exists(out))

    def test_guess_without_splice_prints_module_b_with_the_banner_and_no_cap_line(self):
        rc, so, se = run_main(["--guess", GUESS])
        self.assertEqual((rc, se), (0, ""))
        self.assertTrue(so.startswith("; ===="))
        self.assertIn("BEST-ESTIMATE BUILD", so)
        self.assertNotIn("CAP_Z_MAX_SPEED", so, "no CAP line exists in module B alone")
        self.assertIn("DDRVI D1000 D1032 Y0 Y20", so)

    def test_the_guess_file_is_never_an_output_and_the_canonical_table_still_refuses(self):
        rc, so, se = run_main(["--guess", GUESS, "--out", GUESS])
        self.assertEqual(rc, 2)
        self.assertIn("names an input file", se)
        rc, so, se = run_main([])
        self.assertEqual((rc, so), (2, ""))
        self.assertIn("18 required value(s)", se)
        self.assertIn("--guess axis_pins.guess.json", se)

    def test_patch_caps_keeps_a_typed_ceiling_and_skips_comment_lines(self):
        il = read(IL).replace("DMOV K0 D980 ;@CAP_Z_MAX_SPEED", "DMOV K12345 D980 ;@CAP_Z_MAX_SPEED")
        il = "; a comment that mentions ;@CAP_R_MAX_SPEED\n" + il
        caps = {k: (v, l) for k, (v, l) in guess_table()[3].items()}
        text, used, kept = gen.patch_caps(il, caps)
        self.assertEqual(kept, [("CAP_Z_MAX_SPEED", 12345)])
        self.assertEqual(sorted(t for t, _ in used), ["CAP_R_MAX_ACCEL", "CAP_R_MAX_SPEED", "CAP_Z_MAX_ACCEL"])
        self.assertIn("DMOV K12345 D980 ;@CAP_Z_MAX_SPEED\n", text)
        self.assertTrue(text.startswith("; a comment that mentions ;@CAP_R_MAX_SPEED\n"))
        with self.assertRaises(gen.Refusal):
            gen.patch_caps(read(IL).replace(";@CAP_R_MAX_ACCEL", ""), caps)
        banner = gen.guess_banner([], [], [], kept, "p", "g")
        self.assertEqual(banner, [], "nothing guessed, no banner")

    def test_static_rules_hold_with_the_narrow_relaxation_and_fail_without_it(self):
        table = guess_table()[0]
        allowed = b_specials(table)
        C = chk.Contract(chk.load_regmap())
        text = read(GUESS_IL)
        ck = chk.Checks(quiet=True)
        chk.static_checks(ck, C, text, b_specials=allowed)
        rows = [r for r in ck.rows if r[0] in ("static: syntax and device rules", "static: write ownership (INTERFACE 1.4) and publication")]
        self.assertTrue(len(rows) > 10)
        self.assertEqual([r for r in rows if not r[2]], [])
        ck = chk.Checks(quiet=True)
        chk.static_checks(ck, C, text)
        failed = [r[1] for r in ck.rows if not r[2]]
        self.assertIn("only M8000 and M8002 special devices (no D8xxx)", failed, "without the relaxation the specials are caught")
        for stray, where in (("MOV K0 D8000", "B"), ("MOV K0 D8000", "R"), ("SET M8100", "B")):
            lines = text.split("\n")
            i = next(k for k, ln in enumerate(lines) if ln.startswith("; %s0" % where) and "[" in ln) + 1
            if where == "B":
                i = next(k for k, ln in enumerate(lines) if ln.startswith("; B0003 ")) + 1
            j = next(k for k in range(i, len(lines)) if not lines[k].strip())
            lines.insert(j, stray)
            ck = chk.Checks(quiet=True)
            chk.static_checks(ck, C, "\n".join(lines), b_specials=allowed)
            # Review finding 1: the build already fails the uniform-sections row (its busy flags are not linear in the axis
            # index), so "some row failed" proves nothing. The row that names the stray must be the one that fails.
            want = ("inside module B: only the special devices the pin table names, M8000 and M8002" if where == "B"
                    else "outside module B: only M8000 and M8002 special devices (no D8xxx)")
            self.assertIn(want, [r[1] for r in ck.rows if not r[2]], "%s in a %s rung must be caught" % (stray, where))
        # and the unmodified build passes exactly those rows, so the assertion above can fail
        ck = chk.Checks(quiet=True)
        chk.static_checks(ck, C, text, b_specials=allowed)
        names = {r[1]: r[2] for r in ck.rows}
        for row in ("inside module B: only the special devices the pin table names, M8000 and M8002",
                    "outside module B: only M8000 and M8002 special devices (no D8xxx)",
                    "every B rung lies between the module B insertion markers",
                    "every rung between the module B insertion markers is a B rung"):
            self.assertTrue(names[row], row)

    def test_the_relaxation_follows_the_markers_not_the_rung_id(self):
        """Review finding 4: a rung that carries a B id but sits in module A gets the strict rules, and is reported."""
        allowed = b_specials(guess_table()[0])
        C = chk.Contract(chk.load_regmap())
        lines = read(GUESS_IL).split("\n")
        for before in ("; R0001 ", "; R0100 "):
            mod = list(lines)
            i = next(k for k, ln in enumerate(mod) if ln.startswith(before))
            mod[i:i] = ["; B9999 [S1] stray rung with a module B id inside module A", "LD M8000", "MOV K0 D8348", ""]
            ck = chk.Checks(quiet=True)
            chk.static_checks(ck, C, "\n".join(mod), b_specials=allowed)
            failed = [r[1] for r in ck.rows if not r[2]]
            self.assertIn("outside module B: only M8000 and M8002 special devices (no D8xxx)", failed, before)
            self.assertIn("outside module B: no D device above D1199", failed, before)
            self.assertIn("every B rung lies between the module B insertion markers", failed, before)
        # an R rung moved between the markers is reported as well
        mod = list(lines)
        i = next(k for k, ln in enumerate(mod) if ln.startswith("; B0003 "))
        mod[i:i] = ["; R9999 [S4] stray module A rung between the markers", "LD M8000", "MOV K0 D8348", ""]
        ck = chk.Checks(quiet=True)
        chk.static_checks(ck, C, "\n".join(mod), b_specials=allowed)
        self.assertIn("every rung between the module B insertion markers is a B rung", [r[1] for r in ck.rows if not r[2]])


class TestBestEstimateOnTheModel(unittest.TestCase):
    """The committed build on check_il_parity's model with the ms stand-in. Proves the text does what INTERFACE 7.2 says
    under the model; nothing about the clone."""

    def test_a_move_writes_the_ramp_words_from_speed_and_accel_then_counts_and_completes(self):
        plc, h, C, table, text = make_guess_bench()
        self.assertEqual(plc.M[46], 1, "BODY")
        self.assertEqual(plc.M[8338], 1, "ramp enable held ON")
        r = move_rel(h, {8: -300}, speed=10000, accel=123456)
        self.assertEqual((r["status"], r["err"]), (1, 0), r)
        h.run(40)
        t = ceil_t(10000, 123456)
        self.assertEqual(t, 82)
        self.assertEqual(plc.starts, [(8, t, t, 10000, 0, True, -300, 10000)])
        self.assertEqual(plc.D[1072 + 8], t)
        self.assertEqual(plc.D[1100 + 8], 0)
        self.assertLessEqual(1000 * 10000 / t, 123456, "realised acceleration never above the request")
        self.assertEqual((plc.net[8], plc.emitted[8], h.axst(8)["count"]), (-300, 300, -300))
        self.assertEqual(plc.Y[plc.dirpin[8]], 0, "DDRVI drives DIR OFF for a negative move")
        self.assertEqual(h.axst(8)["state"] & 0b11, 0b10)
        self.assertEqual(h.rd("DONE_SEQ"), h.rd("ACK_SEQ"))
        self.assertEqual(plc.M[8479], 0, "pulse stop command released")

    def test_z_and_r_together_each_on_its_own_block(self):
        plc, h, C, table, text = make_guess_bench()
        h.send("SET_COUNT", mask=1, axes={0: (0, 0, 0)})
        r = move_rel(h, {0: -500, 15: 700}, speed=8000, accel=100000)
        self.assertEqual((r["status"], r["err"]), (1, 0), r)
        h.run(60)
        t = ceil_t(8000, 100000)
        self.assertEqual(sorted(plc.starts), [(0, t, t, 8000, 0, True, -500, 8000), (15, t, t, 8000, 0, True, 700, 8000)])
        self.assertEqual((plc.D[8348], plc.D[8298]), (t, t), "Y0 block D8340 and Y17 block D8290")
        self.assertEqual((plc.net[0], plc.net[15], h.rd("AXIS_BUSY_MASK")), (-500, 700, 0))

    def test_unrealisable_moves_are_never_started_and_say_why(self):
        cases = (
            ("ramp too short", 8, 1000, 10000, 400000),        # t = 25 ms < 50
            ("ramp too long", 8, 1000, 10000, 1000),           # t = 10000 ms > 5000
            ("speed below 10 Hz", 8, 1000, 5, 100),            # t = 50 ms, speed 5 Hz
            ("count above 999999", 9, 1000000, 10000, 100000),
        )
        for label, a, d, spd, acc in cases:
            plc, h, C, table, text = make_guess_bench()
            b = int(table["axes"][a]["d_block"][1:])
            r = move_rel(h, {a: d}, speed=spd, accel=acc)
            self.assertEqual((r["status"], r["err"]), (1, 0), "%s: module A accepts (within its ceilings)" % label)
            h.run(5)
            st = h.axst(a)
            self.assertEqual(h.rd("FAULT_CODE"), 1, "%s: PULSE_ENGINE" % label)
            self.assertEqual((st["err"], st["state"] & 0b10001), (1, 0b10000), "%s: axis FAULT, never BUSY" % label)
            self.assertEqual((plc.emitted[a], plc.starts), (0, []), label)
            self.assertEqual(plc.D[1100 + a], 1, "%s: reason 1" % label)
            self.assertEqual((plc.D[b + 8], plc.D[b + 3]), (0, 0), "%s: no register written" % label)
            r = h.clear()
            self.assertEqual((r["status"], r["err"]), (1, 0), label)

    def test_a_register_that_does_not_take_its_value_refuses_the_move(self):
        plc, h, C, table, text = make_guess_bench(protected=(8478,))
        r = move_rel(h, {8: 200}, speed=10000, accel=100000)
        self.assertEqual((r["status"], r["err"]), (1, 0))
        h.run(5)
        self.assertEqual(h.rd("FAULT_CODE"), 1)
        self.assertEqual((plc.D[1100 + 8], plc.emitted[8], plc.starts), (2, 0, []))

    def test_an_engine_that_never_shows_busy_is_reason_3_after_the_start_timeout(self):
        plc, h, C, table, text = make_guess_bench(stuck=(8,))
        move_rel(h, {8: 200}, speed=10000, accel=100000)
        h.run(30)
        self.assertEqual(h.rd("FAULT_CODE"), 0, "inside 200 ms")
        h.run(20)
        self.assertEqual((h.rd("FAULT_CODE"), plc.D[1100 + 8]), (1, 3))

    def test_a_stop_sets_the_pulse_stop_command_and_the_next_move_releases_it(self):
        plc, h, C, table, text = make_guess_bench()
        move_rel(h, {8: 40000}, speed=10000, accel=100000)
        h.run(10)
        self.assertEqual(h.axst(8)["state"] & 1, 1)
        before = plc.emitted[8]
        self.assertTrue(0 < before < 40000)
        h.p.put(C.A["STOP_REQ"], 1)
        h.run(1)
        self.assertEqual(plc.M[8479], 1, "the +9 pulse stop command of the R1 block is ON")
        self.assertIn(8, plc.flag_stops + plc.cut)
        stopped_at = plc.emitted[8]
        h.run(40)
        self.assertEqual(plc.emitted[8], stopped_at, "no pulse after the stop")
        self.assertEqual(h.axst(8)["state"] & 0b00111, 0b100, "ABORTED")
        r = h.clear()
        self.assertEqual(r["status"], 1, r)
        r = h.arm(zs=20000, za=200000, rs=40000, ra=400000)
        self.assertEqual(r["status"], 1, r)
        r = move_rel(h, {8: 100}, speed=10000, accel=100000)
        self.assertEqual((r["status"], r["err"]), (1, 0), r)
        h.run(1)
        self.assertEqual(plc.M[8479], 0, "released on the request")
        h.run(40)
        self.assertEqual(plc.emitted[8], stopped_at + 100)
        self.assertEqual(h.axst(8)["state"] & 0b11, 0b10)

    COAST = 200      # scans an aborted train runs on in the decelerated-stop variant (1 s at the model's 5 ms scan)

    def _abort_then_move(self, how, text=None):
        """Long move on axis 8 (R1), abort it while the old train keeps running (decelerated stop, +9 flag not honoured), re-arm,
        then MOVE_REL 500 on the same axis while the old train still runs. Returns what the tests need."""
        plc, h, C, table, _ = make_guess_bench(coast_scans=self.COAST, flag_cuts=False, text=text)
        hw = int(table["axes"][8]["busy_flag"][1:])
        r = move_rel(h, {8: 40000}, speed=10000, accel=100000)
        self.assertEqual((r["status"], r["err"]), (1, 0), r)
        h.run(10)
        self.assertEqual(h.axst(8)["state"] & 1, 1, "BUSY")
        count0 = h.axst(8)["count"]
        if how == "stop":
            h.p.put(C.A["STOP_REQ"], 1)
            h.run(1)
            self.assertEqual(h.axst(8)["state"] & 0b111, 0b100, "ABORTED")
            r = h.clear()
            self.assertEqual(r["status"], 1, r)
        else:
            r = h.send("DISARM")
            self.assertEqual(r["status"], 1, r)
            self.assertEqual(h.axst(8)["state"] & 1, 0, "the abort cleared BUSY")
        r = h.arm(zs=20000, za=200000, rs=40000, ra=400000)
        self.assertEqual(r["status"], 1, r)
        self.assertEqual(plc.coasting, [8], "the drive rung opened and the old train ran on")
        self.assertEqual((plc.M[hw], plc.coast_ends), (1, []), "the old train is still running when the next move is sent")
        before = len(plc.starts)
        r = move_rel(h, {8: 500}, speed=10000, accel=100000)
        self.assertEqual((r["status"], r["err"]), (1, 0), "module A cannot see the old train and accepts the move")
        return plc, h, C, hw, count0, before

    def test_a_move_sent_while_the_aborted_train_still_runs_is_refused_with_reason_4(self):
        """Review findings 2 and 5, on the decelerated-stop variant of the model: the request scan sees the channel's busy flag
        ON, so the move is NOT STARTED, reported as PFAULT with reason 4, and the old train's end is never reported as FIN."""
        for how in ("stop", "disarm"):
            plc, h, C, hw, count0, before = self._abort_then_move(how)
            h.run(2)
            st = h.axst(8)
            self.assertEqual(h.rd("FAULT_CODE"), 1, "%s: PULSE_ENGINE" % how)
            self.assertEqual(plc.D[1100 + 8], gen.REASON_BUSY, "%s: reason 4 in D1108" % how)
            self.assertEqual((st["err"], st["state"] & 0b10111), (1, 0b10000), "%s: axis FAULT; not BUSY, DONE or ABORTED" % how)
            self.assertEqual(len(plc.starts), before, "%s: no new train was started" % how)
            self.assertEqual(plc.M[240 + 8], 0, "%s: the seen latch was never set from the old train" % how)
            h.run(self.COAST + 20)
            self.assertEqual((plc.coast_ends, plc.M[hw]), ([8], 0), "%s: the old train has ended" % how)
            st = h.axst(8)
            self.assertEqual(st["state"] & 0b10111, 0b10000, "%s: the old train's end was never reported as DONE" % how)
            self.assertEqual(st["count"], count0, "%s: COUNT never advanced by the refused move's DELTA" % how)
            self.assertEqual(len(plc.starts), before, how)
            self.assertEqual(plc.D[1100 + 8], gen.REASON_BUSY, how)
            # once the old train has ended, the next move after CLEAR and ARM goes through normally
            self.assertEqual(h.clear()["status"], 1, how)
            self.assertEqual(h.arm(zs=20000, za=200000, rs=40000, ra=400000)["status"], 1, how)
            emitted = plc.emitted[8]
            r = move_rel(h, {8: 300}, speed=10000, accel=100000)
            self.assertEqual((r["status"], r["err"]), (1, 0), how)
            h.run(40)
            st = h.axst(8)
            self.assertEqual((st["state"] & 0b11, plc.D[1100 + 8], plc.emitted[8] - emitted), (0b10, 0, 300), how)
            self.assertEqual(st["count"], count0 + 300, how)
            self.assertEqual(len(plc.starts), before + 1, how)

    def test_without_the_busy_refusal_the_same_sequence_is_a_false_completion(self):
        """Proves the variant can expose the defect: the committed build with axis 8's busy refusal removed and its seen rung
        back to LD/AND/SET reports the refused move DONE, with COUNT advanced, though its train never started."""
        text = read(GUESS_IL)
        lines = text.split("\n")
        i = next(k for k, ln in enumerate(lines) if ln.startswith("; B") and "axis 8 (R1): channel still busy" in ln)
        j = next(k for k in range(i, len(lines)) if not lines[k].strip())
        del lines[i:j + 1]
        k = next(k for k, ln in enumerate(lines) if ln.startswith("; B") and "axis 8 (R1): pulse-busy flag seen" in ln)
        self.assertEqual(lines[k + 3], "ANI M440")
        del lines[k + 3]
        plc, h, C, hw, count0, before = self._abort_then_move("stop", text="\n".join(lines))
        h.run(self.COAST + 20)
        st = h.axst(8)
        self.assertEqual(len(plc.starts), before, "the new train never started (the channel was busy)")
        self.assertEqual(st["state"] & 0b11, 0b10, "yet the axis is reported DONE")
        self.assertEqual(st["count"], count0 + 500, "and COUNT was advanced by DELTA for pulses never issued")

    def test_back_to_back_moves_are_not_refused(self):
        """The refusal reads the busy flag only in the request scan: a move sent after DONE never sees the previous train's flag."""
        plc, h, C, table, text = make_guess_bench(coast_scans=self.COAST, flag_cuts=False)
        for d in (300, -200, 150):
            r = move_rel(h, {8: d}, speed=10000, accel=100000)
            self.assertEqual((r["status"], r["err"]), (1, 0), r)
            h.run(40)
            self.assertEqual((h.axst(8)["state"] & 0b11, h.rd("FAULT_CODE"), plc.D[1100 + 8]), (0b10, 0, 0), d)
        self.assertEqual((h.axst(8)["count"], len(plc.starts), plc.coasting), (250, 3, []))

    def test_the_guess_ceilings_let_arm_succeed_and_module_a_still_refuses_above_them(self):
        plc, h, C, table, text = make_guess_bench()
        self.assertEqual(h.rd("CAP_Z_MAX_SPEED", 2)[0] | (h.rd("CAP_Z_MAX_SPEED", 2)[1] << 16), 200000)
        r = move_rel(h, {8: 100}, speed=50000, accel=100000)
        self.assertEqual((r["status"], r["err"], r["axis"]), (2, 21, 8), "above the ARM ceiling rs=40000: RANGE at module A")


class TestLadderDrawing(unittest.TestCase):
    def test_shipped_ladder_is_exactly_what_draw_makes_from_the_il(self):
        self.assertEqual(chk.draw_ladder(read(IL)), read(os.path.join(HERE, "head_v0.ladder.txt")))

    def test_draw_refuses_to_overwrite_an_input(self):
        for target in (IL, os.path.join(HERE, "DEVICES.md"), REGMAP, CHK):
            before = sha(target)
            self.assertEqual(chk.main(["--draw", target]), 2, target)
            self.assertEqual(sha(target), before)

    def test_draw_source_draws_another_text_and_never_overwrites_it(self):
        with tempfile.TemporaryDirectory() as d:
            out = os.path.join(d, "g.ladder.txt")
            self.assertEqual(chk.main(["--draw", out, "--source", GUESS_IL]), 0)
            self.assertEqual(read(out), read(GUESS_LAD))
        before = sha(GUESS_IL)
        self.assertEqual(chk.main(["--draw", GUESS_IL, "--source", GUESS_IL]), 2)
        self.assertEqual(sha(GUESS_IL), before)

    def test_draw_handles_a_spliced_text(self):
        plc, h, C, table, text = make_bench("PLSY")
        drawn = chk.draw_ladder(text)
        self.assertIn("B0001", drawn)
        self.assertIn("DPLSY", drawn)


class TestZShippedTableNeverWritten(unittest.TestCase):
    def test_zz_shipped_table_never_written(self):
        self.assertEqual(sha(PINS), PINS_SHA_AT_IMPORT, "axis_pins.json changed during the test run")
        t = json.loads(read(PINS))
        self.assertIsNone(t["family"])
        self.assertIsNone(t["start_timeout_ms"])
        self.assertIsNone(t["ramp_reg_unit"])
        self.assertTrue(all(ax[k] is None for ax in t["axes"] for k in ("dir_positive_on", "ramp_reg")), "a bench fact was filled")
        self.assertEqual([ax["pul"] for ax in t["axes"]], FACTORY_PUL)
        self.assertEqual([ax["dir"] for ax in t["axes"]], FACTORY_DIR)
        self.assertEqual([ax["busy_flag"] for ax in t["axes"]], FACTORY_BUSY)
        self.assertEqual(sha(IL), IL_SHA_AT_IMPORT, "head_v0.il.txt changed during the test run")
        for p, h in GUESS_SHAS_AT_IMPORT.items():
            self.assertEqual(sha(p), h, "%s changed during the test run" % os.path.basename(p))
        self.assertTrue(all("d_block" not in ax for ax in t["axes"]), "a guess-file field reached axis_pins.json")
        stray = [n for n in sorted(os.listdir(HERE)) if n not in DIR_LISTING_AT_IMPORT and n != "__pycache__"]
        self.assertEqual(stray, [], "the tests left files next to the program")


if __name__ == "__main__":
    unittest.main()
