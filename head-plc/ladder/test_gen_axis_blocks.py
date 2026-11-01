#!/usr/bin/env python3
"""test_gen_axis_blocks.py: tests for gen_axis_blocks.py and for module B spliced into module A.

STATUS: PROPOSAL tooling, 2026-11-01. Not run on the clone or on any PLC; GX Works2 is not available. Passing proves the
generator behaves as written and that its output, run on the Python model of check_il_parity.py with the Python pulse-engine
stand-in below, honours the A to B interface of DEVICES.md section 3. It proves nothing about the clone: the pins, busy
flags, instruction names and ramp behaviour used here are INVENTED for the test (CLONE-DEPENDENT, UNKNOWN on the board).
Outputs at STOP, power-up and fault are UNKNOWN for the clone and the ladder's valve policy cannot override a hardware default.

The filled tables in this file exist only inside the test process. Nothing here writes a filled table to axis_pins.json;
test_zz_shipped_table_never_written proves the shipped file is byte-identical and still all null at the end.

Run:  python3 -I -m unittest discover -s head-plc/ladder -p 'test_*.py' -v
"""
import contextlib
import copy
import hashlib
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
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
chk.APP_OPS.update({"DPLSY": 3, "DDRVI": 4})          # the two pulse instructions, modelled below (test copy only)

PINS_SHA_AT_IMPORT = sha(PINS)
IL_SHA_AT_IMPORT = sha(IL)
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
    def test_shipped_table_is_all_null(self):
        t = json.loads(read(PINS))
        self.assertIsNone(t["family"])
        self.assertIsNone(t["start_timeout_ms"])
        self.assertIsNone(t["ramp_reg_unit"])
        self.assertEqual(len(t["axes"]), 16)
        for ax in t["axes"]:
            for k in ("pul", "dir", "dir_positive_on", "busy_flag", "ramp_reg"):
                self.assertIsNone(ax[k], "axes[%d].%s must stay null until the manual or a bench fills it" % (ax["index"], k))
        self.assertEqual(t["reserved_outputs"], ["Y%o" % n for n in range(0o40, 0o50)])

    def test_emit_refuses_the_shipped_table(self):
        problems = refused(json.loads(read(PINS)))
        self.assertIsNotNone(problems)
        text = "\n".join(problems)
        self.assertIn("NULL family", text)
        self.assertIn("NULL start_timeout_ms", text)
        for a in range(16):
            for k in ("pul", "dir", "dir_positive_on", "busy_flag"):
                self.assertIn("NULL axes[%d].%s" % (a, k), text)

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
            per_axis = 12 if fam == "PLSY" else 10
            self.assertEqual(len(ids), 1 + 16 * per_axis + 1, "rungs: BODY, %d per axis, FAULT_COND" % per_axis)
        self.assertIn("FIXED-RATE TEST BODY", gen.emit(example_table("PLSY"), REGMAP_DOC))
        self.assertNotIn("FIXED-RATE TEST BODY", gen.emit(example_table("DRVI"), REGMAP_DOC))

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
    Direction is read from the DIR output at each emitted pulse."""

    def __init__(self, prog, overrides, table, stuck=()):
        chk.Interp.__init__(self, prog, overrides)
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
        if not power:
            if pul in self.jobs:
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


def make_bench(family, stuck=(), pos_on=True):
    table = example_table(family, pos_on=pos_on)
    text = gen.splice(read(IL), gen.emit(table, REGMAP_DOC, "test"))
    caps = chk.CAPS_ILLUSTRATIVE
    ov = {"POLICY_DEFAULT": 0, "CAP_Z_MAX_SPEED": caps[0], "CAP_Z_MAX_ACCEL": caps[1], "CAP_R_MAX_SPEED": caps[2], "CAP_R_MAX_ACCEL": caps[3]}
    plc = PulseInterp(chk.parse(text), ov, table, stuck)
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


class TestLadderDrawing(unittest.TestCase):
    def test_shipped_ladder_is_exactly_what_draw_makes_from_the_il(self):
        self.assertEqual(chk.draw_ladder(read(IL)), read(os.path.join(HERE, "head_v0.ladder.txt")))

    def test_draw_refuses_to_overwrite_an_input(self):
        for target in (IL, os.path.join(HERE, "DEVICES.md"), REGMAP, CHK):
            before = sha(target)
            self.assertEqual(chk.main(["--draw", target]), 2, target)
            self.assertEqual(sha(target), before)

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
        self.assertTrue(all(ax[k] is None for ax in t["axes"] for k in ("pul", "dir", "dir_positive_on", "busy_flag", "ramp_reg")))
        self.assertEqual(sha(IL), IL_SHA_AT_IMPORT, "head_v0.il.txt changed during the test run")
        stray = [n for n in sorted(os.listdir(HERE)) if n not in DIR_LISTING_AT_IMPORT and n != "__pycache__"]
        self.assertEqual(stray, [], "the tests left files next to the program")


if __name__ == "__main__":
    unittest.main()
