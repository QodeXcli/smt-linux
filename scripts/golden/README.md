# scripts/golden

This folder holds the **golden** of the vendor UDP frames: a capture of every datagram this server sends to the two
vendor boards, in the order it sends them. Step S1 of `docs/HEAD-BACKEND.md` (section 9.2) adds it, and the test that
checks it, `scripts/test_vendor_udp_golden.ps1`.

## What the golden file is

`scripts/golden/vendor-udp-frames.txt` (not yet committed, see below) is one line per frame:

    <scenario> <board> <payload>

- `<board>` is `head` (the head board, `192.168.2.116:2000`), `gantry` (the gantry board, `192.168.1.116:1000`) or
  `zmc` (a command the server sends to the ZMC, recorded only in the stop scenarios; queries are never recorded).
- `<scenario>` names the scenario of the test that sent the frame (reset, homing, z-down, z-up, r, valve-on, valve-off,
  all-valves-on, all-valves-off, blow, purge, lamp-upper-on, ..., stop-boards-first, stop-zmc-first,
  stop-homing-search, door, software-stop, sender-socket), or `cycle head <payload>` for the 22 head datagrams of the
  cycle run.
- The file is plain ASCII, LF line ends, and records no times. Each line is a frame, not an acknowledgement: the vendor
  boards acknowledge nothing, so a line says the frame left this server, not that a board received it.

The test replays the scenarios three times: with `$script:headBackend` undefined, with it set to `vendor-udp`, and with
`headplc.ps1` loaded at script scope and the backend variables as `webui-server.ps1` holds them when there is no
`head-backend.json` (`vendor-udp`). It asserts that all three replays are identical to each other and to the golden, and
that no function of `headplc.ps1` has the name of a function of the server or of one of the test's own stand-ins (in the
shipped process `headplc.ps1` is loaded first and the server's definitions win; in the test the load order is the other
way round, so the replay is faithful only while no name is defined in both).
[Corrected by the combined review fix, report item r1-39 (2026-11-05): this paragraph used to say "Step S3 adds a third
replay, with the head PLC script loaded and the backend still `vendor-udp`". S3 did not add it, and S3b added only
replays under `plc-sim` and `refused`, which compare nothing against the golden: they assert that no vendor head frame is
recorded and that the server's own `Send-Head-Udp` guard refuses every head send. The shipped server loads `headplc.ps1`
whenever it exists, so until this fix no replay ran in the process shape the default backend really has.] No hash of the
golden is pinned by S1.

## Where it comes from

The golden is a capture, not a hand-written list. The test prints this tree's capture between two marker lines,
`GOLDEN-BEGIN` and `GOLDEN-END`, each captured line behind `G| `, when the file is missing. It does this only when the
run has no other failure, because a capture from a failing run is not what the server sends.

[Corrected by regression review rank 32 (vendor-06, 2026-11-06).] That block is for **reading**, and for comparing with a
capture of commit `9a657ae`; it is **not** what is committed. This paragraph used to give a `sed` line that turned a CI
log into `scripts/golden/vendor-udp-frames.txt`, and the test's FAIL text for the missing file said to commit the block
as it stands. Followed on the tip, that makes the golden out of the code under test, and the test then stays green after
a changed vendor frame. The committed file is the one `-Reference -WriteGolden` writes from a checkout of `9a657ae`
(next section), and its first line says so (`# baseline: commit 9a657ae, ...`); the test fails a golden without that line.

Read the captured lines against the scenarios listed in the header of `scripts/test_vendor_udp_golden.ps1` before
committing the file. The first run is the first time anyone sees them.

### Capture it from 9a657ae, not from the tip

[Added by the combined review fix, report item r1-39 (2026-11-05).] The golden is captured from the tree of commit
`9a657ae`, the last commit before step S1, and not from the tip. A capture that the tip's own test takes of the tip
checks the tip against itself; the claim this file exists for, that the vendor frames did not change while the head
backend work went in, is the comparison of the tip with a tree from before that work. The test's `-Reference` switch says
that the tree given by `-Root` is such a checkout (no `headplc.ps1`, no guard): the replays that need those are skipped
(an `info:` line says so) and `-WriteGolden` is allowed. Without `-Reference`, `-WriteGolden` is **refused while the
golden is missing** (`Get-WriteGoldenRefusal`; the refusal names `9a657ae`): nothing is written and the run fails. With a
golden present it is the deliberate change described under "When it may change", and it is allowed. The test and its
libraries come from the tip's `scripts/`; only the server files are read from `-Root`:

    mkdir /tmp/ref-9a657ae && git archive 9a657ae | tar -x -C /tmp/ref-9a657ae
    pwsh -NoProfile -File scripts/test_vendor_udp_golden.ps1 -Root /tmp/ref-9a657ae -Reference -WriteGolden

Then run the test with no switch: it compares the tip's three replays with that file. On 2026-11-05 this was done in a
scratch directory for the review fix, and the file was left out of the commit: the capture is 135 lines (SHA-256
`9bda66363916088de0d720bdd58d92c53480a1c25117ef30e7d3df06c45f260a`), and the tip's replays with the backend undefined,
with `vendor-udp` and with `headplc.ps1` loaded were each identical to it (0 failures). Nobody has read the 135 lines
against the scenarios yet; that reading, and the commit of the file, are still to do.

[Observed again for regression review rank 32 (2026-11-06), in a scratch copy of the tip with a `git archive 9a657ae` checkout as `-Root`: `-Reference -WriteGolden` writes 136 lines, the
baseline comment line and the 135 frames; those 135 lines have the SHA-256 given above, the tip's three replays are identical to them (0 failures), `-WriteGolden` without `-Reference` writes
nothing and fails with the refusal, and the same file with its first line removed fails the baseline check. The file is still not committed.]

[Added by the re-review of fix chain 2, item 8 (tests-01 + vendor-02, 2026-11-06).] `-Reference` is no longer taken on the flag. The test checks what `-Root` holds, and with `-Reference` it fails
(and `-WriteGolden` refuses, writing nothing) unless the tree is the baseline: there is no `headplc.ps1` under `-Root`; if `-Root` has a `.git` of its own, its HEAD starts with `9a657ae`; and, whatever the
folder, its `webui-server.ps1` and `cycle.ps1` are the files commit `9a657ae` holds (git blob ids `4f02a6a9dd3bbf94eda7ada923a53b76faf952cc` and `c7d057f4bcd58f5a5de19d9604bbeb5f80787bfe`, CRLF read as LF).
The last condition is what tells a `git archive` of the baseline (no `.git`) from a `git archive` of a later commit that has no `headplc.ps1` either (step S1 is such a tree: it has neither). A golden that
is a file with no frame line (an empty placeholder, or comments only) counts as missing: `-WriteGolden` without `-Reference` refuses it, and a plain run prints the capture block and the missing-golden FAIL.
A golden that carries the line `# regenerated from the tip ...` (written by a deliberate `-WriteGolden`, see "When it may change") makes every plain run print a `NOTE`: it is no longer a capture of
`9a657ae`, and the comparison against it is the tip against a file the tip made. The check that the first line is the baseline line finds a golden written by hand or without it; every golden the test
writes carries that line (a regenerated one says so on its second line), so it is not what keeps a tip capture from being written as the baseline's: the refusals are. The refusals are run by the test
itself as a child process, with mutants (`Get-WriteGoldenRefusal`, `Get-ReferenceRootRefusal`, and the `-WriteGolden` branch of the file).

**Status:** the file is not in the repository yet. It was not captured when step S1 was written, because no PowerShell
was available there. Until it is committed, `scripts/test_vendor_udp_golden.ps1` prints one FAIL line on every run, and
the CI run that includes it is expected to fail on that line.

## When it may change

A change to the golden is allowed **only for a deliberate change to the vendor frames**: a frame the server should now
send differently, added, or no longer sent. Before the golden is regenerated:

1. The change is recorded in the docs first: the design (`docs/HEAD-BACKEND.md`), `docs/udp-protocol.md` where the frame
   is described, and a dated entry in `docs/SAFETY-RESIDUALS.md` if the change touches a stop path.
2. The difference is read line by line, and the scenarios it touches are named in the commit message.

The test can write the file itself, with `-WriteGolden`, from a capture in which the two replays agree and nothing
failed. That is for a deliberate change only. A golden is never regenerated to turn the test green without the
difference being understood. A test that fails on the golden is telling you that the frames changed.

## What the golden does not prove

- That a board received or understood a frame: the boards acknowledge nothing, so this is a list of what left the server.
- That the network, the clock or the ZMC behave as the test's stand-ins do. The ZMC stand-in answers a fixed idle,
  linked, stopped machine. The homing search is a stub that succeeds (its own test is `scripts/test_homing_sim.ps1`).
- Any timing. The golden has no times.
- Anything about Windows PowerShell 5.1 unless the test is run there.

**WARNING.** None of this is a safety function, and a green run proves only that the server sends the frames this file
lists, in this order, against recorders. The standing residuals are unchanged: the E-stop is single-channel and needs a
person, and it is the only stop known to reach all three controllers; there is no external device monitoring (EDM) and
no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the vendor
boards acknowledge nothing; the head leg of a software stop reaches no device today (the vendor head board burned on
2026-10-29, and the head PLC is not fitted); and the effect of 106r on a Z lift is unproven.
