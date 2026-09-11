# Phase 0 contract layer — status report

What was built, what was decided, and what is still open. Scope is exactly the immediate
task in `CLAUDE.md`: finish the contract layer and the migration plan, and start no
firmware or host binaries until the foundation is solid.

## What exists now

`smt-contract` is a no-I/O crate of eleven modules, 137 tests, clean under
`cargo clippy --all-targets`, `cargo doc`, and `cargo fmt --check`.

| Module | Status | What changed |
|---|---|---|
| `time` | Extended | Three non-interchangeable clocks (`TimePoint`, `WallClock`, `CycleStamp`), `DurationNs`, frame-sequence classification |
| `physical_parameter` | Extended | Validating constructor; `ValidationState`; all four §9 parameter kinds |
| `safety_state` | Extended | `SafetyResidual` register, `ArmVerdict`, `ResidualAcknowledgement` |
| `fault` | Extended | 25 codes with stable wire numbers, latch **state machine**, isolation, reset authority, `FaultEngine`, policy fingerprint |
| `degraded` | **New** | Axiom A9 quarantine contract with stated recovery conditions |
| `machine_state` | Extended | Guards see the safety snapshot and reset evidence; no `force` |
| `runtime_contract` | Extended | `Proof<T>` slots, per-axis feedback honesty, timing proof, frozen limits |
| `pneumatic` | **New** | Valves with mutual exclusion, vacuum thresholds, pick interlock |
| `evidence` | **New** | Placement Provenance Record with integrity rules |
| `migration` | **New** | Legacy calibration plus every gap in it, as data |
| `profile` | **New** | The freeze gate (§9) |

## Decisions taken

**A bare `bool` is never a proof.** The skeleton had `MotionProof::any_axis_quarantined:
bool` — exactly the flag Axiom A9 warns against, because it says *that* something is
quarantined but not what, why, since when, or what would end it. It is now a
`QuarantineSet` that a command must pass through, and `admits()` refuses commands that
merely *depend on* a quarantined axis, not just ones that move it.

**A missing proof is invalid, not valid.** Every field of `ProofBundle` is a `Proof<T>`
that can be `NotProduced`. A subsystem that failed to run this cycle cannot silently
contribute "fine" to the aggregate.

**Thresholds live in the frozen profile, not in the aggregator.** The skeleton compared
against a hard-coded `200.0` inside `evaluate`. That number was invisible to the profile
hash, so changing the link timeout would not have invalidated a qualified profile. It is
now `RuntimeContractLimits`, frozen and hashed.

**Faults are keyed by `(code, subject)`.** X and Y can each have a following error
simultaneously, and clearing one must not clear the other. This also lets a policy row
say "quarantine the axis that faulted" rather than naming one at compile time.

**Latch is a state machine.** `LatchState::HeldConditionCleared` is the state Axiom A3
exists to name: healthy sensor, machine still has no right to run.

**No measurement is invented.** An axis without feedback reports `following_error: None`
and `measured: None` — "cannot tell", never zero. Placement error carries an
`ErrorSource`, and since this machine has no post-placement inspection, the honest value
in production is `EstimatedFromPrePlaceVision`.

**Hashes serialise as hex.** The derived form for `[u8; 32]` is a 32-element integer
array: unreadable in an archive meant to be audited, four times the size, and impossible
to compare against `sha256sum` output by eye. Evidence that cannot be read is not
evidence.

**Credentials were removed from `docs/legacy-system-report.md`.** The original carried a
plaintext SMB username and password and the shop-floor host IP. Git history is permanent
and clones are uncontrolled, and read access to this repo would have meant write access
to the machine holding the only copy of the tuned calibration. **If those credentials
were ever pushed anywhere, treat them as compromised and rotate them on the Windows
host.**

## Two bugs the tests caught, worth recording

**A non-finite latency clamped to zero would have looked perfectly healthy.** The
original `DurationNs::from_millis_f64` mapped NaN and infinity to `ZERO`. Every consumer
of a duration in this system compares it against a timeout, so a garbage measurement
from a broken link would have passed *every* check and read as the healthiest link in
the building. It now returns `Option` and forces the caller to decide; the right
decision at that boundary is a fault.

**`xzsj.txt` had no recorded gap, and it should have.** A test asserting every legacy
file is either migrated or listed as a gap failed on the nozzle file. Writing the
missing entries surfaced a real hazard: three nozzles are calibrated with Z baselines
spanning 0.5 mm and Y offsets spanning 0.28 mm, and **nothing in the report describes
how the machine knows which nozzle is fitted.** If the operator fits 505 while the
program believes 503, every placement is out by those amounts, silently.

## Open questions, unchanged

- **Is R closed-loop or open-loop?** Treated as `OpenLoop` throughout, because that
  removes a detection claim rather than inventing one. If it turns out to be closed,
  the change is small and additive.
- **Exact payload byte layout per opcode.** Not derivable from the report. Log live
  serial traffic from the working machine before replacing it — that capture also closes
  several migration gaps on its own and cannot be redone afterwards.
- **Achievable round-trip rate.** `RuntimeContractLimits::provisional()` is an
  engineering estimate, explicitly labelled as such. The arithmetic floor at 115200 baud
  is ≈1.2 ms for a command/response pair, so a 250 µs host cycle is not slow but
  impossible; the axis loop belongs on the MCU with the host streaming trajectory
  checkpoints ahead of time. Measure the real number, do not assume it.
- **Baud rate increase to 460800 / 921600.** Free if the wiring supports it. Test it.
  Note it changes the timing budgets and therefore requires re-freezing the profile.

## What should happen next

Per `CLAUDE.md` item 3, no firmware or host binaries yet. In order:

1. **Capture from the live machine** — parameter files, hashes, and a full serial log of
   a production run. This is the only irreversible step and everything else depends on
   it.
2. **`smt-protocol`** — frame codec for the legacy binary protocol, written against the
   captured log, with property tests over the checksum and framing. No I/O; a pure
   encoder/decoder over byte slices.
3. **`smt-migration`** — the parsers, filling in `LegacyCalibrationSnapshot` and closing
   the blocking gaps.
4. **`smt-link`** — the actual serial transport, producing `SerialLinkProof` from
   measured behaviour. This is where the round-trip number finally comes from.

Then, and only then, motion.
