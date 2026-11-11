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
- **`fdsj.txt:slot.angle_comp`** — *informed.* The feeder angle column is present (mostly 0);
  the 0–360 vs signed convention still needs one placement at a known non-zero angle to pin.
- **`xjsj.txt:pixel_scale`** — *not closed.* Needs the camera calibration run.

So this measurement is real progress on the head geometry and Z, and it is exactly the
right *kind* of data — but per Axiom A6 it does not by itself flip any blocking gap to
resolved. The `MigrationGap` flags stay as they are until the specific closing measurement
each one names is done.

## 2026-10-17 — the factory table is now the operator console's seed

The console used to seed nozzle offsets with a **nominal 20 mm pitch** when no calibration
file existed. That is an invented comb: it is already ~2 mm wrong at nozzle 2 and ~35 mm
wrong at nozzle 12 against the machine's own stored table. The seed is now the factory
table above — nozzle *N*'s X distance from nozzle 1, from `贴片机运行参数.txt` L12–14:

| nozzle | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 | 12 |
|---|---|---|---|---|---|---|---|---|---|---|---|
| mm from nozzle 1 | 22.25 | 44.20 | 66.10 | 86.70 | 109.60 | 133.20 | 154.80 | 225.68 | 247.68 | 269.68 | 291.68 |

⚠ **A seed, not a calibration, and nothing about it sets `calibrated`.** The rule the
`xzsj.txt:nozzle.offset_reference` gap states is unchanged: *they are the seed and the
cross-check; the measurement is the authority.* The bottom-camera wizard remains the only
thing that marks a nozzle calibrated (fix-branch commit `76a059e`), and it overwrites the
seed when it runs.

⚠ **Nozzles 9–12 are nominal in the factory file itself** — exactly 22.00 mm apart with one
shared Y, after an unexplained 70.88 mm jump from nozzle 8 — so they carry a different
`offset_source` string. This machine has 8 heads fitted, so in practice they are unused.

**The per-nozzle Y column is seeded too** (owner, 2026-10-17: the factory figures count as
real until he measures his own), as `Y1 − YN` — the same convention the X column uses:
0, −0.05, 0.20, 0.15, −0.25, −0.05, 0.25, −0.05, then −3.31 for nozzles 9–12.

⚠ **Its sign against the console's Y axis is not established**, only its consistency with
the X column. A nozzle landing 0.5 mm out in Y where the file says 0.25 means the sign is
inverted. The spread is ±0.25 mm, so the cost of being wrong is small and the bottom-camera
wizard overwrites it either way.

`POST /api/calibration/seed-from-factory` re-seeds on demand and overwrites **only a nozzle that
is still exactly the seed** (its source is its own factory source text, its X and Y equal the
factory table's, and it is not marked calibrated; P1, 2026-11-11). Every other nozzle, one measured,
imprinted, edited by hand or applied without a focus depth included, is **kept and listed under
`kept` with the reason**. It moves nothing and energises nothing.

## 2026-10-28 — which nozzle can reach which feeder (the head's width costs each end of the bank different nozzles)

The eight nozzles sit in one X row, 154.8 mm wide in the factory table (offsets from nozzle 1: 0, 22.25, 44.2, 66.1, 86.7, 109.6, 133.2, 154.8, all positive). For nozzle n's tip to be over a pocket P the gantry must stand at G = (P − top_link) − offset_n, so the same pocket asks a different gantry X of every nozzle. The gantry's soft limits (X 20 to 660 in the repo's defaults) bound G, which bounds the pockets nozzle n can reach to [x_min + top_link + offset_n, x_max + top_link + offset_n]. A pocket at the **low-X end** is lost by the **high-numbered** nozzles (they need the gantry further left than it can go); a pocket at the **high-X end** is lost by the **low-numbered** ones (nozzle 1 first). Only the middle of the bank, a window 154.8 mm narrower than the gantry's stroke, is reachable by all eight.

This is why "some nozzles cannot pick from feeders 1 to 6" and "from 74 to 80" are two different sets of nozzles, and why it cannot be a fixed table: it moves with `top_link`, with each nozzle's measured offset and with where each pocket was taught. The software therefore computes it from those (`smt-planner/src/reach.rs`; the page's feeders card «کدام نازل از کدام فیدر می‌تواند بردارد»; the placement table's refusal) with the server's own arithmetic and limits, and states what it cannot know: a mechanical obstacle that is not a travel limit. See `docs/SAFETY-RESIDUALS.md` (2026-10-28, reach). The factory offsets above are a seed, not a measurement, so until the owner's measured offsets are in `nozzle-calibration.json` the lists are predictions.

The owner then stated the ends of the lists as physical fact (2026-10-28): **nozzle 8 cannot reach feeders 1 to 6, and nozzle 1 cannot reach feeders 74 to 80** (and, as the next paragraph says, the same on the other side of the machine: 41 to 46 and 34 to 40). Those are held as declared facts and are refused whatever the arithmetic says (`REACH_DECLARED` in the page, `DeclaredReach` in the planner); the card shows whether the arithmetic agrees with each, so a wrong `top_link`, offset, limit or pocket shows up as a disagreement. Whether the arithmetic's own list for nozzle 8 comes out as exactly feeders 1 to 6 depends on the pockets, `top_link` and the measured offset, which are on the machine's PC; the card there is where it is settled, and this repository does not claim it. The server holds the same list (`Get-DeclaredReach` in `webui-server.ps1`): its run check and its nozzle-to-feeder move refuse the declared pairs (`docs/SAFETY-RESIDUALS.md`, 2026-10-28, reach, server).

The feeders stand on **two sides of the machine, 1 to 40 on one and 41 to 80 on the other, 41 facing 1 and 80 facing 40** (owner, 2026-10-28; he corrected "80 each side" to 40 each). Both rows run the same way along X, so each side has a low-X end and a high-X end, and the head's width costs the high-numbered nozzles the low-X end of each side and the low-numbered ones the high-X end of each. The owner then said the same limits hold on both sides, so four ranges are declared: **nozzle 8 cannot reach feeders 1 to 6 and 41 to 46, nozzle 1 cannot reach 34 to 40 and 74 to 80** (`REACH_DECLARED`, `DeclaredReach::owner_2026_10_28`; a test in each language holds the two sides alike). The arithmetic is per pocket and finds the in-between nozzles' losses on both sides from the taught pockets; which pockets are where is in `feeders.json` on the machine's PC, not here.
