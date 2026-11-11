"""Tests of the head PLC stop leg's parity vectors (docs/HEAD-BACKEND.md section 6.3; step S5).

What these tests show. The committed file head-plc/host/stop_leg_vectors.txt is what gen_stop_leg_vectors.py writes from
plc_link._stop_readback; the C# replay in scripts/test_head_plc_stop_leg.ps1 reads the same file. Here:
  - the generator is reproducible, and the committed file is what it writes (a stale file fails with the command that fixes it);
  - the header hash is the SHA-256 of plc_link.py as it is now, LF-normalised;
  - the C# source pin in scripts/test_head_plc_stop_leg.ps1 is the SHA-256 of the source headplc.ps1 holds;
  - each vector's verdict and count are the ones written in EXPECTED below, which were worked out by hand from the rule;
  - an independent model of the rule agrees with every vector, and every named mutant of the rule is killed by at least one.

WARNING: a green run says that the parity data matches the rule as plc_link.py has it. It proves nothing about the head board,
its wiring or the stop path on the machine. Nothing here touches a socket or a PLC. The standing residuals are unchanged: the
E-stop is single-channel and needs a person; there is no external device monitoring and no guard interlock; no controller or
drive enforces a travel limit; racking is undetected; the vendor boards acknowledge nothing; and nothing calls the head leg of a
software stop yet, so under a PLC backend it still reports NOT SENT.
"""
import fnmatch
import glob
import hashlib
import os
import re
import shutil
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import loopback_only  # noqa: E402,F401 (the import keeps this process on loopback: net_guard, regression review rank 40)
import gen_stop_leg_vectors as G  # noqa: E402
import plc_link as L  # noqa: E402

ROOT = os.path.normpath(os.path.join(HERE, os.pardir, os.pardir))
PS_TEST = os.path.join(ROOT, "scripts", "test_head_plc_stop_leg.ps1")
REGEN = "python3 -I head-plc/host/gen_stop_leg_vectors.py --write"

# name -> (want, after). Worked out by hand from the rule: ACK when the reading is latched, STOP_REQ is 0, the count is at least
# one, and a write was acknowledged or the count moved from the door's earlier count; NC otherwise, with the last good count.
EXPECTED = {
    "ack_first_poll": ("ACK", "1"),
    "ack_on_moved_count_without_write_ack": ("ACK", "4"),
    "nc_count_not_moved": ("NC", "4"),
    "nc_every_read_fails": ("NC", "none"),
    "nc_request_still_set": ("NC", "1"),
    "nc_not_latched": ("NC", "3"),
    "nc_count_zero": ("NC", "0"),
    "ack_after_two_failures": ("ACK", "1"),
    "partial_read_is_no_evidence": ("NC", "none"),
    "moved_needs_a_known_base": ("NC", "5"),
    "base_moves_on_a_later_poll": ("ACK", "2"),
    "request_clears_on_a_later_poll": ("ACK", "1"),
    "latch_is_required_even_with_acks": ("ACK", "3"),
    "nc_keeps_last_successful_count": ("NC", "5"),
    "ack_on_the_eighth_poll": ("ACK", "2"),
    "request_never_clears": ("NC", "3"),
    "acks_alone_suffice": ("ACK", "3"),
    "nc_count_moves_between_polls": ("NC", "5"),
}

MUTANTS = [
    "no_req_check",
    "no_count_floor",
    "no_latch",
    "acked_only",
    "moved_only",
    "moved_unknown_base",
    "partial_ok",
    "first_count",
    "stop_on_failure",
]


def read_text(path):
    # Regression review rank 31 (py38-03, docs/SAFETY-RESIDUALS.md, 2026-11-06, "regression review fixes: tests"): LF-normalised. On a Windows checkout with core.autocrlf=true the vector file holds CRLF line ends,
    # `(?m)...$` does not stop before a "\r", and the header and frame readers below then returned nothing, which read as "the vectors drifted". /.gitattributes pins the file to LF as well (TestGitAttributes).
    with open(path, "rb") as f:
        return f.read().decode("utf-8").replace("\r\n", "\n")


def parse_file(text):
    """The header fields and the vector rows of stop_leg_vectors.txt."""
    header, rows = {}, []
    for line in text.split("\n"):
        if not line:
            continue
        if line.startswith("#"):
            m = re.match(r"# (plc_link\.py sha256|stop_latched_bit|window_ms|gap_ms): (\S+)$", line)
            if m:
                header[m.group(1)] = m.group(2)
            continue
        parts = [p.strip() for p in line.split("|")]
        if len(parts) != 6:
            raise AssertionError("a vector row must have six fields: %r" % (line,))
        name, acked, base, polls, want, after = parts
        rows.append({
            "name": name,
            "acked": int(acked),
            "base": None if base == "none" else int(base),
            "polls": tuple(polls.split(" ")),
            "want": want,
            "after": after,
        })
    return header, rows


def model(acked, base, polls, mut=frozenset()):
    """An independent model of the rule over the poll tokens. The empty set is the reference rule. Each name in mut is one
    mutant of it, and the vectors must give a different (want, after) for every mutant."""
    first_good = None
    last_good = None
    for tok in polls:
        kind, a, b, c = G.parse_token(tok)
        if kind == "x" or (kind == "p" and "partial_ok" not in mut):
            if "stop_on_failure" in mut:
                break
            continue
        if kind == "p":
            state, req, count = a, 0, c
        else:
            state, req, count = a, b, c
        if first_good is None:
            first_good = count
        last_good = count
        latched = True if "no_latch" in mut else bool((state >> 1) & 1)
        req_ok = True if "no_req_check" in mut else req == 0
        floor_ok = True if "no_count_floor" in mut else count >= 1
        if "moved_unknown_base" in mut:
            moved = count != (0 if base is None else base)
        else:
            moved = base is not None and count != base
        if "acked_only" in mut:
            moved = False
        ack_ok = False if "moved_only" in mut else acked >= 1
        if latched and req_ok and floor_ok and (ack_ok or moved):
            return ("ACK", str(count))
    after = first_good if "first_count" in mut else last_good
    return ("NC", "none" if after is None else str(after))


class TestVectorsAreCurrent(unittest.TestCase):
    def test_the_generator_is_reproducible(self):
        self.assertEqual(G.render(), G.render())

    def test_the_committed_file_is_what_the_generator_writes(self):
        committed = read_text(G.OUT)
        self.assertEqual(committed, G.render(),
                         "stop_leg_vectors.txt is stale: regenerate it with: " + REGEN)

    def test_the_header_hash_is_the_hash_of_plc_link_as_it_is_now(self):
        header, _rows = parse_file(read_text(G.OUT))
        with open(G.PLC_LINK, "rb") as f:
            now = hashlib.sha256(f.read().replace(b"\r\n", b"\n")).hexdigest()
        self.assertEqual(header.get("plc_link.py sha256"), now,
                         "plc_link.py changed since the vectors were written: regenerate them with: " + REGEN)

    def test_the_header_timing_is_the_timing_of_plc_link(self):
        header, _rows = parse_file(read_text(G.OUT))
        window_s, gap_s, latched_bit = G.link_timing()
        self.assertEqual(int(header["window_ms"]), int(round(window_s * 1000)))
        self.assertEqual(int(header["gap_ms"]), int(round(gap_s * 1000)))
        self.assertEqual(int(header["stop_latched_bit"]), latched_bit)
        self.assertEqual(latched_bit, 1, "STOP_LATCHED is bit 1 of STATE (D104) in regmap.json")

    def test_the_window_holds_eight_polls(self):
        # HeadPlcStopLeg.PollCount in the C# is WindowMs / GapMs + 1; plc_link polls at 0, 20 ... 140 ms and stops at 150.
        self.assertEqual(150 // 20 + 1, 8)


# The three twelve-byte requests of the stop leg, worked out by hand from the Modbus TCP layout (combined review fix, report item
# r1-74): transaction id (2 bytes), protocol 0 (2), length 6 (2), unit 1, function, address (2), value or quantity (2).
# STOP_REQ is D141 (0x008D); the STATUS group is D100 for 24 words (0x0064, 0x0018).
FRAMES_BY_HAND = {
    "stop_write": "0001" "0000" "0006" "01" "06" "008d" "0001",
    "status_read": "0002" "0000" "0006" "01" "03" "0064" "0018",
    "stop_req_read": "0003" "0000" "0006" "01" "03" "008d" "0001",
}


def read_frames(text):
    return {m.group(1): m.group(2) for m in re.finditer(r"(?m)^# frame_(\w+): ([0-9a-f]{24})$", text)}


class TestFrames(unittest.TestCase):
    def test_the_committed_frames_are_the_ones_worked_out_by_hand(self):
        self.assertEqual(read_frames(read_text(G.OUT)), FRAMES_BY_HAND)

    def test_the_generator_builds_them_from_the_transport(self):
        frames, unit, offset = G.transport_frames()
        self.assertEqual(dict(frames), FRAMES_BY_HAND)
        self.assertEqual((unit, offset), (1, 0), "the transport's defaults are the C# stop leg's unit 1 and offset 0")

    def test_the_header_names_the_unit_and_offset(self):
        self.assertIn("unit 1, D-to-register offset 0", read_text(G.OUT))

    def test_a_transport_with_another_unit_or_offset_builds_other_frames(self):
        # Shows the vectors can see a change of unit id or register offset in the Python transport (the C# is compared with them).
        sink = []
        tr = L.ModbusTcpTransport("127.0.0.1", 502, unit=2, offset=1, channel_factory=lambda: G.RecordingChannel(sink))
        try:
            tr.write_single(141, 1)
        except L.TransportError:
            pass
        self.assertEqual(len(sink), 1)
        self.assertNotEqual(sink[0].hex(), FRAMES_BY_HAND["stop_write"])
        self.assertEqual(sink[0][6], 2)
        self.assertEqual(int.from_bytes(sink[0][8:10], "big"), 142)

    def test_the_csharp_test_compares_the_whole_frame(self):
        text = read_text(PS_TEST)
        for name in FRAMES_BY_HAND:
            self.assertIn("frame_" + name, text, "the PowerShell test must read the vector " + name)


class TestSourcePin(unittest.TestCase):
    def test_the_csharp_source_pin_is_the_hash_of_the_source_in_headplc(self):
        m = re.search(r"\$sourcePin = '([0-9a-f]{64})'", read_text(PS_TEST))
        self.assertIsNotNone(m, "scripts/test_head_plc_stop_leg.ps1 must hold the source pin as $sourcePin = '<64 hex>'")
        self.assertEqual(m.group(1), G.source_pin(),
                         "the C# source in headplc.ps1 changed: set the pin in scripts/test_head_plc_stop_leg.ps1 to "
                         "the output of: python3 -I head-plc/host/gen_stop_leg_vectors.py --source-pin (same commit)")


class TestVectorExpectations(unittest.TestCase):
    def setUp(self):
        _header, self.rows = parse_file(read_text(G.OUT))
        self.by_name = {r["name"]: r for r in self.rows}

    def test_the_vector_names_are_the_expected_ones(self):
        self.assertEqual(sorted(self.by_name), sorted(EXPECTED))

    def test_each_vector_has_the_expected_verdict_and_count(self):
        for name, (want, after) in EXPECTED.items():
            row = self.by_name[name]
            self.assertEqual((row["want"], row["after"]), (want, after), name)

    def test_a_readback_that_gives_no_verdict_takes_eight_polls(self):
        for row in self.rows:
            if row["want"] == "NC":
                self.assertEqual(len(row["polls"]), 8, row["name"])
            else:
                self.assertLessEqual(len(row["polls"]), 8, row["name"])

    def test_the_partial_read_vector_really_has_a_partial_read(self):
        row = self.by_name["partial_read_is_no_evidence"]
        self.assertEqual(row["polls"][0][0], "p")


class TestReferenceModel(unittest.TestCase):
    def test_the_independent_model_agrees_with_every_vector(self):
        _header, rows = parse_file(read_text(G.OUT))
        for row in rows:
            got = model(row["acked"], row["base"], row["polls"])
            self.assertEqual(got, (row["want"], row["after"]), row["name"])

    def test_the_model_agrees_with_plc_link_for_the_recorded_scripts(self):
        # The generator ran plc_link._stop_readback; the model must give the same answer for the same script.
        for name, acked, base, tokens in G.VECTORS:
            rec = G.run_vector(name, acked, base, tokens)
            want, after = model(acked, base, tuple(tokens))
            self.assertEqual((rec[4], rec[5]), (want, after), name)


class TestMutantsAreKilled(unittest.TestCase):
    def test_each_mutant_is_killed_by_at_least_one_vector(self):
        _header, rows = parse_file(read_text(G.OUT))
        for mut in MUTANTS:
            killers = [r["name"] for r in rows
                       if model(r["acked"], r["base"], r["polls"], frozenset([mut]))
                       != model(r["acked"], r["base"], r["polls"])]
            self.assertTrue(killers, "no vector kills the mutant %r" % (mut,))

    def test_the_mutant_names_are_distinct(self):
        self.assertEqual(len(MUTANTS), len(set(MUTANTS)))


# ---------------------------------------------------------------------------------------------------------------------
# Regression review rank 31 (py38-03): a CRLF checkout, and the .gitattributes that keeps one from happening.
# ---------------------------------------------------------------------------------------------------------------------
def read_text_unnormalised(path):
    """The reader as it was: the mutant of read_text. It must fail the CRLF test below, which shows the test can see the defect."""
    with open(path, "rb") as f:
        return f.read().decode("utf-8")


class TestCrLfCheckout(unittest.TestCase):
    def _crlf_copy(self):
        tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, tmp, True)
        with open(G.OUT, "rb") as f:
            lf = f.read()
        self.assertNotIn(b"\r", lf, "the repository stores the vector file with LF line ends")
        path = os.path.join(tmp, "stop_leg_vectors.txt")
        with open(path, "wb") as f:
            f.write(lf.replace(b"\n", b"\r\n"))
        return path

    def test_a_crlf_checkout_reads_as_the_lf_file_does(self):
        path = self._crlf_copy()
        self.assertEqual(read_text(path), read_text(G.OUT))
        self.assertEqual(parse_file(read_text(path)), parse_file(read_text(G.OUT)))
        header, rows = parse_file(read_text(path))
        self.assertEqual(sorted(header), ["gap_ms", "plc_link.py sha256", "stop_latched_bit", "window_ms"])
        self.assertTrue(rows)
        self.assertEqual(read_frames(read_text(path)), FRAMES_BY_HAND)
        self.assertEqual(read_text(path), G.render(), "a CRLF checkout is still what the generator writes: nothing to regenerate")

    def test_the_reader_without_the_normalisation_cannot_(self):
        # The mutant: it returns no frames and no header fields from the CRLF file, which is the failure the Windows machine showed.
        path = self._crlf_copy()
        self.assertEqual(read_frames(read_text_unnormalised(path)), {})
        self.assertEqual(parse_file(read_text_unnormalised(path))[0], {})
        self.assertNotEqual(read_text_unnormalised(path), G.render())


# The files that tests compare byte for byte, by hash, by a line pattern or by a \n search, or assert have no CR, and the rule that keeps a Windows checkout from rewriting their line ends.
# Re-review of fix chain 2, item 12: the second half of the list was found by running the suites on a real core.autocrlf=true clone (docs/SAFETY-RESIDUALS.md, 2026-11-06, "re-review of fix chain 2: fixes, tests").
PINNED_LF = [
    "head-plc/host/stop_leg_vectors.txt",
    "head-plc/host/sidecar_wire_vectors.txt",
    "head-plc/host/plc_link.py",
    "head-plc/host/gen_stop_leg_vectors.py",
    "smt-contract/testdata/stop_leg_words.txt",
    "scripts/golden/vendor-udp-frames.txt",
    "scripts/fixtures/head_backend_samples.json",
    "scripts/fixtures/run_plan_page.json",
    "head-plc/regmap.json",
    "head-plc/ladder/axis_pins.json",
    "head-plc/ladder/axis_pins.guess.json",
    "head-plc/ladder/head_v0.il.txt",
    "head-plc/ladder/head_v0.guess.il.txt",
    "head-plc/ladder/head_v0.ladder.txt",
    "head-plc/ladder/head_v0.guess.ladder.txt",
    "webui/index.html",
    "webui/operator-console.html",
    "webui-server.ps1",
    "cycle.ps1",
    "headplc.ps1",
    "test-leds.ps1",
    "scripts/sim/head_plc_sim.ps1",
    "scripts/sim/machine_sim.ps1",
    "scripts/lib/timing_bound.ps1",
    "scripts/test_head_plc_cycle.ps1",
    "scripts/test_head_plc_simfidelity.ps1",
]
# Listed before the file exists: the golden is captured from commit 9a657ae by the maintainer (scripts/golden/README.md) and is not committed yet. Every other path must exist.
NOT_COMMITTED_YET = ["scripts/golden/vendor-udp-frames.txt"]


def pinned_to_lf(attributes_text, rel):
    """Whether the last matching rule of a .gitattributes text gives `rel` eol=lf. Patterns are the ones the file uses: a path, or a path with * in its last part."""
    result = False
    for raw in attributes_text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        pattern, attrs = parts[0], parts[1:]
        if "/" in pattern.rstrip("/"):
            ok = fnmatch.fnmatchcase(rel, pattern.lstrip("/")) and rel.count("/") == pattern.lstrip("/").count("/")
        else:
            ok = fnmatch.fnmatchcase(rel.split("/")[-1], pattern)
        if ok:
            result = "eol=lf" in attrs and "text" in attrs
    return result


class TestGitAttributes(unittest.TestCase):
    def setUp(self):
        with open(os.path.join(ROOT, ".gitattributes"), encoding="ascii") as f:
            self.text = f.read()

    def test_the_vector_and_golden_files_are_pinned_to_lf(self):
        for rel in PINNED_LF:
            self.assertTrue(pinned_to_lf(self.text, rel), rel + " is not pinned to eol=lf in .gitattributes")

    def test_a_rule_removed_is_seen(self):
        # Mutants of the file: each drops one rule (or turns it to a different eol); the reader must say that the path is no longer pinned.
        for rel in PINNED_LF:
            kept = [ln for ln in self.text.splitlines() if not pinned_to_lf(ln, rel)]
            self.assertFalse(pinned_to_lf("\n".join(kept), rel), rel + ": the check does not see its rule removed")
        crlf = self.text.replace("eol=lf", "eol=crlf")
        self.assertFalse(any(pinned_to_lf(crlf, rel) for rel in PINNED_LF))

    def test_every_listed_path_exists(self):
        # Re-review of fix chain 2, item 12: a pin for a file that has been renamed or deleted is a dead pin, and the file that replaced it would silently be unpinned. The check fails on the path it cannot find.
        for rel in PINNED_LF:
            if rel in NOT_COMMITTED_YET:
                continue
            self.assertTrue(os.path.isfile(os.path.join(ROOT, *rel.split("/"))), rel + " is listed in PINNED_LF and is not a file")

    def test_every_powershell_file_the_suite_runs_is_pinned(self):
        # Re-review of fix chain 2, item 12. A PowerShell test holds multi-line single-quoted literals (a mutant's source text) that are matched against the text of a source, and a source is LF in the
        # repository: on a core.autocrlf=true checkout the literal has CR LF and the source has LF (the first clone run of this group showed two such tests fail the moment the sources were pinned and the
        # tests were not). So every .ps1 in scripts/, scripts/lib and scripts/sim is pinned, and a new one that falls outside the rules is named here.
        for sub in ("scripts", os.path.join("scripts", "lib"), os.path.join("scripts", "sim")):
            for name in sorted(os.listdir(os.path.join(ROOT, sub))):
                if name.endswith(".ps1"):
                    rel = sub.replace(os.sep, "/") + "/" + name
                    self.assertTrue(pinned_to_lf(self.text, rel), rel + " is not pinned to eol=lf in .gitattributes")

    def test_a_powershell_file_outside_the_rules_is_seen(self):
        # The boundary of the rules: a new folder under scripts/, and the .ps1 utilities at the top that no test reads, are not pinned (the completeness check above would name a new test file placed there).
        self.assertFalse(pinned_to_lf(self.text, "scripts/newdir/test_new.ps1"))
        self.assertFalse(pinned_to_lf(self.text, "Install-Shortcut.ps1"))
        self.assertTrue(pinned_to_lf(self.text, "scripts/test_new.ps1"))

    def test_every_rule_matches_a_file(self):
        # A rule of .gitattributes that matches nothing is dead too (the golden rule matches scripts/golden/README.md, which is why it is not dead before the golden file is committed).
        for ln in self.text.splitlines():
            if not ln.strip() or ln.startswith("#"):
                continue
            pattern = ln.split()[0]
            self.assertTrue(glob.glob(os.path.join(ROOT, *pattern.split("/"))), "the rule " + pattern + " matches no file")

    def test_a_dead_pin_is_seen(self):
        # The mutant of the two checks above: a list with one path renamed. The path does not exist, and a rule for it matches nothing.
        self.assertFalse(os.path.isfile(os.path.join(ROOT, "head-plc", "ladder", "axis_pins.renamed.json")))
        self.assertEqual(glob.glob(os.path.join(ROOT, "head-plc", "ladder", "axis_pins.renamed.json")), [])

    def test_nothing_is_normalised_wholesale(self):
        # `* text=auto` would rewrite the BOM-carrying .ps1 files and the .bat; the file lists paths only.
        for ln in self.text.splitlines():
            if ln.strip() and not ln.startswith("#"):
                self.assertNotEqual(ln.split()[0], "*", "a catch-all rule: " + ln)


if __name__ == "__main__":
    unittest.main()
