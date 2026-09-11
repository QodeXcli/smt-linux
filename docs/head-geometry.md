# Head geometry & Z stroke — measured off the machine (2026-09-09)

The owner jogged each nozzle head to the same gantry state in the vendor manual-control
panel and photographed the reported machine coordinate for each. That is exactly the
experiment the `xzsj.txt:nozzle.offset_reference` gap asks for
(`smt_contract::migration`: *"place a part with each nozzle at the same commanded
coordinate and measure the difference"*). This note records the raw measurement so it is
not lost; what it does and does **not** close is set out at the end, honestly.

## The 8 heads (photographed 1#–8#)

Per-head machine coordinate at one common gantry state, and the X pitch between adjacent
heads:

| head | X (mm) | Y (mm) | ΔX from previous |
|---|---|---|---|
| 1# | −149.64 | −351.36 | — |
| 2# | −171.99 | −351.31 | −22.35 |
| 3# | −193.89 | −351.36 | −21.90 |
| 4# | −215.94 | −351.51 | −22.05 |
| 5# | −238.79 | −353.01 | −22.85 |
| 6# | −259.24 | −351.36 | −20.45 |
| 7# | −282.94 | −351.51 | −23.70 |
| 8# | −304.59 | −351.16 | −21.65 |

- The heads are a **single X row**: Y is ~constant at **−351.4 mm** (spread −351.16 to
  −353.01; head 5# is the outlier and is the one with **no nozzle fitted** in `xzsj.txt`).
- X pitch averages **≈ 22.1 mm** but is **not uniform** (20.45–23.70 mm). Record and use
  the **per-head measured values above**, not a nominal pitch — the ±1.5 mm spread is
  either genuine per-head mechanical offset or jog/read noise, and either way the machine
  must place from real positions, not an idealised comb.
- Total span head 1→8 = **154.95 mm** in X.

> **Cross-validated (2026-09-09):** the master config `贴片机运行参数.txt` stores this same
> head table (`operating-params.md`, L11–L13). The panel readings match the stored values to
> **~0.1 mm** on every populated head (head 5#, the empty one, is the only outlier). Two
> independent sources agreeing to 0.1 mm makes this head geometry trustworthy.
>
> ⚠ **Corrected 2026-09-11.** This table was called the "work reference" here and the
> Y ≈ +58 one the "fly-camera station". The vendor UI captions them the other way round:
> L11–L13 (Y ≈ −351, the table below) is the **flight camera** frame and L8–L10 (Y ≈ +58)
> is the **mark camera** frame (`VENDOR-APP-FEATURES.md` §2.5). The measurements are
> unaffected — only what the frame is called. The per-head calibration re-measures against
> the flight camera, i.e. against *this* table.

> These are the values as read from the vendor display. Before they drive placement they
> should be re-measured deliberately (part placed by each nozzle at one target, error
> measured) so the ±1.5 mm is resolved into real geometry vs. reading noise. Until then
> they are **migrated, not validated** — the same discipline as every other calibration.

## Z stroke

The nozzle descends **exactly 15 mm** (owner-confirmed by feel, and every head's panel
shows `up 15 / decli`). This is the nominal pick/place Z travel. It matches the feeder
file, where most feeders carry a **−15** in their Z-depth column (`fdsj.txt`), with some at
−27 / −25 (taller stack or deeper pick).

## What the vendor panel also tells us

- **8 heads are populated** (1#–8# photographed). `xzsj.txt` has 12 rows: heads 1–8 carry
  nozzle types (501/503/505, head 5 = `无`/none), heads 9–12 are reserved `无`. So the
  machine is built for up to 12 heads with 8 in use.
- Head selection is per-nozzle (`axle 1#…8#` dropdown), vacuum is a shared pump (`pump`
  show/empty), similarity threshold is **80** (the vision match score gate).
- The manual-jog panel is where the port-2000 Z/R commands would originate — a future
  capture of a pick-place with this panel is still the way to confirm the Z/R wire format.

## Cross-check against the legacy files (ground truth now available)

| file | what it holds | relation to this measurement |
|---|---|---|
| `xzsj.txt` | per-nozzle fine offsets: `id, ~−24, ~0.1, ~0.05` | **Not** the head positions above (those differ by 22 mm; these are ~constant −24). These are small per-nozzle corrections referenced to each head, a *different* quantity from the head geometry. |
| `fdsj.txt` | feeder table: `id, name, footprint, X, Y, angle, Zdepth, …` | Feeders sit at Y ≈ −405, X −300…−534; angle column mostly 0; Z-depth column −15/−27/−25 — consistent with the 15 mm stroke. |
| `fzku.txt` | footprint library: `footprint, nozzle, size, …, speeds…` | Speeds still unit-less (2000/500) — this measurement does not resolve their unit. |

## Honest gap status after this data

- **`xzsj.txt:nozzle.offset_reference`** — *informed, not yet closed.* We now have the head
  geometry, but the `xzsj` offsets (~−24) are a different quantity from these positions, so
  the file's reference frame is still not pinned. Closing it rigorously needs the part-error
  measurement (place with each nozzle at one target, measure the placement error), not the
  jog-display readout.
- **`workspace.positive_limit`** — *not closed.* The panel shows live position, not the
  travel limits; the positive limit is still unmeasured (home each axis to both ends).
- **`fzku.txt:z_pick/z_place_speed` unit** — *not closed.* Z stroke = 15 mm is known now,
  but the speed unit (2000 = steps/s? mm/min?) is still unstated.
- **`fdsj.txt:slot.pick_angle`** — *informed.* The feeder angle column is present (mostly 0);
  the 0–360 vs signed convention still needs one placement at a known non-zero angle to pin.
- **`xjsj.txt:pixel_scale`** — *not closed.* Needs the camera calibration run.

So this measurement is real progress on the head geometry and Z, and it is exactly the
right *kind* of data — but per Axiom A6 it does not by itself flip any blocking gap to
resolved. The `MigrationGap` flags stay as they are until the specific closing measurement
each one names is done.
