# Legacy calibration migration plan

The legacy machine works, and its parameter files hold tuning nobody is going to
reproduce by hand. This plan covers moving that data into typed
`PhysicalParameter<T>` values without losing what is known — or, just as importantly,
without losing track of what is *not* known.

The executable half of this plan is `smt-contract/src/migration.rs`. Everything below
is either implemented there or listed there as a `MigrationGap`. This page explains the
approach; the code is the record.

## UPDATE — the real files arrived, and corrected the report

The machine's actual parameter files have now been parsed (crate `smt-migration`,
tested against the real data). They resolved several gaps and, more importantly,
**showed the reverse-engineering report was wrong on four points, not merely
incomplete**:

| The report said | The files show |
|---|---|
| 12 feeder slots | **80 feeder positions** (owner-confirmed; `fdsj.txt` lists 64 configured, in two banks) |
| `pbsj.txt` is a "100-point height-warping grid" | it is a **panel array** — 100 board X/Y positions in a 10×10 layout, **no Z at all** |
| `fzku.txt` column 2 is "Head Speed" | it is the **nozzle number** for the package (501/503/505/507) |
| nozzle identity is undocumented | it is **configured per head** in `xzsj.txt` (`无` = empty station) |

Additional confirmations from the real data:

- **Feeder slot Z is an offset** — it is `0` in all 80 rows, applied on the fitted
  nozzle's baseline. (Gap closed.)
- **Camera optical centre** `-295.04 / -315.55`, **pixel scales** `1.5 / 6.4 / 14.4`,
  and the distortion coefficients are all present in `xjsj.txt` and match the report.
  The **Halcon `.tup` files** (`Mark.tup`, `xz.tup`) are the authoritative distortion
  model — prefer them over re-deriving one from the loose coefficients.
- **Axis limits** `X = -660`, `Y = -430` confirmed in the operating-params file.
- The machine has **8 heads**, and the file also contains matrix-tray data (`tpsj.txt`),
  bulk-part data (`slpsj.txt`), and the placement program (`lswj.txt` / `tfwj.txt`).

### Encoding

The files are a mix of **UTF-16 LE**, **UTF-8-with-BOM**, and **ASCII**. `smt-migration`
sniffs and normalises each; a UTF-16 file read byte-wise would turn every number into
unparseable NUL-interleaved text.

### Secrets

`贴片机运行参数.txt` and `dsznkj.bf` carry the **software licence fingerprint** (a 32-hex-character token), and `dqzb.txt` / `lswj.txt` / `tfwj.txt` carry a **Windows path with the
operator account name**. `smt-migration::machine::parse` redacts the fingerprint and any
path before storing anything, and the committed fixtures exclude those files. None of
that material is in the repository.

### The chain now reaches the freeze gate

`smt_migration::freeze_bridge` connects the parsed files to
`smt_contract::profile::freeze`. Running it on the real files reports **NOT READY** with
a full list of blockers — every reason a production profile cannot yet be frozen, in one
place rather than one refusal at a time:

- migrated X/Y limits are present but **unvalidated** (they worked on the legacy firmware,
  not re-measured here);
- Z/R travel limits are undocumented, and per-axis velocities/accelerations have no
  validated source (the speed units are an open gap);
- the authoritative migration gaps (`legacy_snapshot().blocking_gaps()`) remain open.

This is the gate doing its job: a profile cannot be frozen on unvalidated numbers or an
unfinished migration. `try_freeze` returns the refusal; `readiness` returns the whole
blocker set. Closing them is re-measurement work on the machine, not more parsing.

### What is still open

The genuinely-unresolved questions remain in
`smt_contract::migration::LegacyCalibrationSnapshot::gaps()`: the R-axis pick-angle sign
convention, the tape-pitch units, the pixel-scale-to-camera mapping, the distortion
polynomial form, the Z-pick/Z-place speed units, and the Z/R and positive X/Y travel
limits. These need the machine or the serial capture, not another file.

---

## Original plan (written before the files arrived)

## Principles

1. **Migrated is not validated.** Every migrated value is tagged
   `ParameterSource::MigratedLegacyCalibration { legacy_field }` and
   `ValidationState::Unvalidated`. These numbers were tuned against different firmware
   with different timing; carrying them forward is sensible, trusting them blindly is
   not. `is_production_grade()` returns `false` for all of them, and
   `profile::freeze` refuses a profile built on unvalidated axis limits.
2. **Uncertainty comes from the file's resolution.** A position written `-534.04` is
   quantised to 0.01 mm, so its uncertainty is at best ±0.005 mm. That is a statement
   about the *file*, not about the machine's true accuracy, which is unknown and larger.
   Recording zero would be fabricated precision (Axiom A6).
3. **A missing value is a gap, never a default.** Nothing in the migration module
   interpolates, averages, or guesses. Where the report does not give a number, the
   field is empty and a `MigrationGap` says what must be read and from where.
4. **Oddities are carried verbatim.** Feeder slot 7 has a −27° pick angle where every
   other slot has −15°. That is either a real mechanical difference or a typo, and the
   migration's job is to preserve it, not to "correct" it.

## Source files

| File | Contents | Status |
|---|---|---|
| `gdsj.txt` | Vacuum thresholds (156 seated / 150 trip) | **Migrated** — `pneumatic::VacuumThresholds::from_legacy` |
| `fdsj.txt` | Feeder slot coordinates | Partial — slots 1–7 only |
| `xzsj.txt` | Nozzle baselines and offsets | Values migrated, semantics open |
| `xjsj.txt` | Camera centre, pixel scale, distortion | Values migrated, model unknown |
| `pbsj.txt` | PCB height-warping grid | **Shape only** — the 100 Z values are absent |
| `fzku.txt` | Component footprint library | Values migrated, three columns ambiguous |

## Procedure

### Phase 1 — capture (before anything is changed on the machine)

Do this while the legacy machine is still working and untouched. It cannot be redone
afterwards.

1. Copy all six parameter files off the Windows host, byte for byte. Hash each file and
   record the hashes; these become the provenance of the whole migration.
2. Log live RS-232 traffic during a full production run: a homing cycle, several picks
   of a chip package and of an IC, a feeder advance, a vision alignment, and a purge.
   This is the only authoritative source for the exact payload byte layout per opcode,
   which the report does not give. It also settles several gaps below on its own.
3. Photograph or export the legacy UI's parameter screens as a cross-check against the
   files.

### Phase 2 — parse and type

Extend `migration.rs` with a parser per file (in a separate `smt-migration` crate — the
contract crate performs no I/O). Each parsed value goes through
`PhysicalParameter::new`, so a value outside its own declared envelope fails at parse
time rather than at placement time.

### Phase 3 — close the gaps

`LegacyCalibrationSnapshot::gaps()` returns the full list as data;
`blocking_gaps()` filters to the ones that prevent a production profile from being
frozen. `profile::freeze` refuses while any of those is open. **Closing a gap means
supplying the value and removing the entry — deleting the entry alone turns a known
unknown into an unknown unknown.**

The blocking gaps, in the order worth attacking them:

| Gap | Why it blocks | How to close |
|---|---|---|
| `pbsj.txt:grid.z_values` | 100 Z values absent; board height correction impossible | Read the file; confirm row/column order against a known-tilted board |
| `fdsj.txt:slot[8..=12]` | Slots given as a range, not listed | Read the individual rows |
| `fdsj.txt:slot.angle_comp` | Column 6 is 角度补偿, a signed angle compensation (zero in the real export); the report's "negative angles" were the pick-height column. Open: which way a positive value turns the nozzle | Command a known angle and log the frame |
| `fdsj.txt:slot.pick_height` | Column 7 is 取料高度, the pick height in the vendor's own Z frame (`-15`, `-27`); the report's "Z 0.00" was the angle compensation. No conversion to this host's Z is measured | Never used as a live depth until measured |
| `xzsj.txt:nozzle.identity` | Nothing says how the machine knows which nozzle is fitted | Determine whether it is a sensor, the program, or operator trust |
| `xzsj.txt:nozzle.offset_reference` | Offsets given without saying what from | Place with each nozzle at one coordinate and measure |
| `xjsj.txt:pixel_scale` | Three scales, two cameras, no mapping | Image a target of known size on each camera |
| `xjsj.txt:distortion_*` | 6 X and 8 Y coefficients with no stated polynomial | Recover the model, or re-calibrate from scratch |
| `fzku.txt:head_speed` | Column holds 503/505/500 — nozzle numbers, not speeds | Check against the nozzle each package uses |
| `fzku.txt:z_*_speed` | 2000/500 with no unit | Derive from the `CMD_MOVE_AXIS` payload plus steps/mm |
| `workspace.positive_limit` | Only negative limits documented; the warp grid reaches X = +10 | Home each axis and record both limit switches |

Non-blocking, but worth resolving:

- `fdsj.txt:slot.pitch` — 50 in a column headed "mm", where slot centres are ~17 mm
  apart and tape pitches are 2/4/8 mm. Likely 0.1 mm units or a step count.
- `fzku.txt:pick_delay` — the library says 0.3 s for chip packages; the report's prose
  says 200 ms. Take the file as authoritative, then time an actual pick.
- `fzku.txt:vacuum_check` — disabled for every chip package in the legacy library, so a
  dropped 0603 was historically undetected. Measure the ADC with and without a 0603
  seated; if the difference does not clear the 150/156 band, small-part drop detection
  is impossible with this sensor and that is a product limitation to state, not a bug
  to fix in software.

### Phase 4 — re-validate

Migrating a value does not validate it. For each parameter the motion path depends on,
re-measure on the new software and set
`ValidationState::Validated { by, at_unix_millis }`. Only then can
`profile::freeze` produce a profile, and only then can the machine be armed for
production.

## A note on the camera distortion coefficients

Fourteen coefficients with no stated polynomial form, no variable ordering, and
magnitudes spanning 0.0 to 27.4 are not usable as they stand, and reverse-engineering
the model out of the legacy .NET assembly is likely to cost more than it saves. A fresh
camera calibration on the new software would take an afternoon and would produce a
`ValidationState::Validated` result rather than a migrated one. Recommendation: do that,
and keep the legacy coefficients only as a cross-check.
