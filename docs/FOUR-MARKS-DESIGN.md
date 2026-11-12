# Four-mark board alignment: design

**Status: design, plus the pure fit built and tested offline.** `fourMarkFit` is in `webui/index.html` beside the other
fiducial functions, tested by `scripts/test_four_marks.mjs`. Nothing calls it yet: no card, no read, no plan, no route,
no button. Changes nothing in `cycle.ps1`, `webui-server.ps1`, the run plan schema, motion code, routes or buttons.
Every number is a placeholder default and an owner decision (section 7). No micrometre accuracy is claimed. The default scale mode is `report` (owner, 2026-10-26). D19, how the gate terms add up: G15, the non-scale corner gate (D19 b), is built. The owner kept report mode for the scale on 2026-10-26, with this composition in view. Section 6b: the gates bound the estimated
affine terms, not the true placement error, and the scale can add to it in report mode.

Read: `webui/index.html` (`rplFiducials`, `readFiducialsRun`, `rigidFrom`, `fidReadPlan`, `fidProblems`,
`boardToMachine`, `machineToBoard`, `nominalMachine`, `setPanel`, `teachPitch`, the panel card);
`cycle.ps1` 270-300 and 800-830; `docs/CYCLE.md` 50-130 and 270-290; `camera_service.py` (`detect_round_mark`,
`MICRONS_PER_PIXEL`); `smt-planner/src/fiducial.rs`; `smt-job/src/board.rs`.

**Summary.** Two marks become four, one per side, read by the top camera. A rigid fit (rotation and shift,
closed form) is applied, as now. A similarity fit (scale) and an affine fit (axis scale, skew, mirror) are
diagnostics that gate the run and are never applied. The `fiducials` record keeps its five keys. The panel
presets give the layout and the four-mark read confirms it. The top camera's pixel size and the owner's board
file are **UNVERIFIED**.

---

## 0. What the code does now

- **Two marks.** `panel` mode reads M1 on board 1 and M2 on the last copy; `each` mode reads both on every
  placed copy (`fidReadPlan`). The auto-pick takes the two fiducial-like parts furthest apart. **[S4, 2026-11-11: the placement import applies that auto-pick only when its «take the marks from the file» box is ticked; the box starts ticked only when the file has fiducial rows and no mark is defined yet, so marks that were taught are no longer replaced by an import unless the operator ticks it.]**
- **`rigidFrom`** gives rotation and a shift about the midpoints. Scale is a distance ratio, **reported, not
  applied**. The only redundancy is the distance, checked against `fiducials.tol_mm` (0.3 mm, allowed 0.05-2).
  `boardToMachine` applies `cos`, `sin` and the midpoint shift; no scale is in the applied transform.
- **Limits:** search window `FID_MAX_SHIFT_MM = 3`; baseline `FID_MIN_BASELINE_MM = 5`.
- **Record.** `rplFiducials()` gives `{dx, dy, theta_deg, datum_id, source}`. `cycle.ps1` requires exactly these
  keys (about line 285), `dx`/`dy` in -1000..1000, `theta_deg` in -180..180, zeros when `source` is `none`.
- **Panel.** Eight presets (1x1, 2x1, 1x2, 2x2, 4x1, 1x4, 4x2, 2x4). Columns run along the file's X, rows along Y.
  Nothing checks the layout against the machine.
- **`smt-planner/src/fiducial.rs` `align()`** reads only the first two measured marks. Only its own tests call it.
- **`detect_round_mark`:** HoughCircles on the 960x640 preview (`minDist` 30, `param2` 35), Otsu fallback
  (circularity >= 0.75); the circle nearest the image centre wins. Output rounded to 0.01 px; no sub-pixel step.
- **Top camera scale.** The pixel-to-mm map is a full 2x2 matrix (`cam_xx`, `cam_xy`, `cam_yx`, `cam_yy`).
  `MICRONS_PER_PIXEL = 3.75` is the bottom camera's, flagged `scale_verified: false`. The legacy `.tup` scales
  (16.1, 29.2, 36.3 um/px) are not mapped to cameras (`docs/camera-integration.md`).
  **Top camera pixel size: UNVERIFIED.**

---

## 1. The math

**Frames.** Fit in machine mm. For mark i at file position p_i on copy k, the nominal point is
`N_i = nominalMachine(p_i, k)` (origin, flips, copy offset, as now). The measured point `P_i` is the gantry
position minus the `markMm` offset, as `locateMark` returns it.

**Centroids and sums** (2-D):

    mu_N = mean(N_i),  mu_P = mean(P_i);   x_i = N_i - mu_N,  y_i = P_i - mu_P
    A = sum(x_i . y_i)                     dot
    B = sum(x_i,x y_i,y - x_i,y y_i,x)     cross
    S = sum(|x_i|^2)

**1.1 Rigid fit (APPLIED).**

    theta = atan2(B, A),  R = rot(theta),  t = mu_P - R mu_N,  corrected P = R (N - mu_N) + mu_P

Umeyama (1991) with scale fixed at 1; in 2-D the 2x2 SVD reduces to `atan2`. For two marks it equals `rigidFrom`
exactly (checked: difference 0 rad). Same form as `boardToMachine`, with centroids in place of midpoints.

**1.2 Similarity fit (DIAGNOSTIC).** Same `theta`, plus

    s = sqrt(A^2 + B^2) / S,    residual_i = | P_i - (s R x_i + mu_P) |

Rotation does not depend on scale in 2-D. For two marks `s = |P2 - P1| / |N2 - N1|`, exactly, zero residual.

**1.3 Affine fit (DIAGNOSTIC, 6 parameters).**

    C_xx = sum(x_i x_i^T),  C_yx = sum(y_i x_i^T),  M = C_yx C_xx^-1,  t_a = mu_P - M mu_N
    a1 = M e_x,  a2 = M e_y
    axis ratio        rho = |a1| / |a2| - 1                 (ppm)
    non-orthogonality phi = asin(a1 . a2 / (|a1| |a2|))     (mrad)
    mirror            det M = a1 x a2 must be > 0

Not applied in v1. An affine correction would move the machine's own errors into the board: the gantry's X/Y
scale (PA11, unverified), Y1/Y2 racking (undetected) and the camera's skew. Only the mirror test is acted on.

**1.4 Minimum marks.** Rigid has 3 parameters, similarity 4, affine 6; each mark gives 2 equations.

| marks | rigid (applied) | similarity | affine | redundant equations (rigid / sim / affine) |
|---|---|---|---|---|
| 0 | identity | - | - | - |
| 1 | translation only, not a rotation | - | - | refused in four-mark jobs |
| 2 | exact | exact | undefined | 1 (the distance) / 0 / - |
| 3 | fitted | fitted | exact, no check | 3 / 2 / 0 |
| 4 | fitted | fitted | fitted | 5 / 4 / 2 |

- **Collinear marks:** `C_xx` is singular, so no affine fit. A line of marks cannot tell a board from its mirror
  image, so the mirror test is void. Refuse.
- **Coincident marks** (nominal spread under 1 mm): refuse.
- **v1 rule: all four marks of every placed copy must be found.** A missing mark removes the redundancy that
  checks the others (D7).

**1.5 Noise, which sets the defaults in section 2.** Mark-read error is independent per axis, sd sigma. For the
side layout (midpoints of a W x H board), `S = (W^2 + H^2) / 2` and

    sd(scale) = sd(rotation) = sigma / sqrt(S)
    sd(non-orth) = sd(axis ratio) = sigma sqrt(2) sqrt(1/W^2 + 1/H^2)

Monte Carlo, 3000 trials per row (formulas agree within 3 %):

| board | sigma | scale sd | rotation sd | non-orth sd | axis-ratio sd |
|---|---|---|---|---|---|
| 60 x 40 | 5 um | 99 ppm | 0.099 mrad | 0.21 mrad | 213 ppm |
| 60 x 40 | 1 um | 19 ppm | 0.020 mrad | 0.043 mrad | 43 ppm |
| 100 x 80 | 5 um | 56 ppm | 0.055 mrad | 0.11 mrad | 115 ppm |
| 20 x 20 | 5 um | 250 ppm | 0.25 mrad | 0.50 mrad | 498 ppm |

The 20 x 20 row was rechecked in the review pass with 4000 trials: rotation sd 0.255 mrad, scale sd 249 ppm, against the formulas
0.25 and 250. The 60 x 40 row rechecked at 0.100 mrad and 98 ppm. On the 20 x 20 board the scale sd of 250 ppm makes the 300 ppm
refuse line 1.2 sigma out: 23 % of clean reads are refused, all by G2 (section 2, D4).

A 1 um error over a 60 mm baseline is 1/60000, about 17 ppm. An uncorrected scale error `ds` leaves a placement
error `ds r` at radius `r` from the mark centroid; a rotation error leaves `sd(rotation) r`. At sigma 5 um and
r = 100 mm, 0.1 mrad is 10 um. (The page comment "10 um over 5 mm is 0.1 deg" is the same scaling without the
sqrt(2).) **Top camera sigma is UNMEASURED:** every default assumes sigma 5 um until D3 is done.

---

## 2. Gates

**refuse** = nothing sent (as the page does for any job problem today). **warn** = shown on the card and logged;
the run continues. Names are proposed constants; defaults are placeholders (section 7).

| ID | Quantity | Default (named) | Action | Reason |
|---|---|---|---|---|
| G1 | Residual per mark, similarity fit, um | warn 15 (`FID4_RESIDUAL_WARN_UM`); refuse 40 (`FID4_RESIDUAL_REFUSE_UM`) | warn; refuse | Residual rms is about sigma: 15 is about 3 sigma, 40 about 8 sigma at 5 um. A fit spreads one mark's error over the others, so the moved mark reads only part of it: a L/R mark moved 100 um reads 40.4 um (just at the 40 um line), a B/T one 59.6 um. A 50 um error reads about 20 um and only warns here (G2 refuses the same error on a L/R, 577 ppm: see G2). This corrects the earlier "about 50 um off" (checked in the build, test 5); the pair gate G3 sees the full error. |
| G2 | Scale of similarity fit vs 1, ppm | warn 100 (`FID4_SCALE_WARN_PPM`); refuse 300 (`FID4_SCALE_REFUSE_PPM`) | warn; refuse in `ppm` mode only; shown and not gated in the default `report` mode (D4) | 300 ppm is 20 um at 67 mm from the centroid, the unapplied error. Also sees the gantry's unit: a PA11 error of 0.03 % is at the refuse line. Warn sits at noise (sd 99 ppm at 5 um): see D4. Checked in the build (test 8): at 5 um the warn fires on about 30 % of clean reads (100 ppm is 1 sigma) and the refuse on about 0.3 % (3 sigma). A single L/R mark 26 um off already reads 300 ppm, so G2 refuses it before G1 or G3 would: G2 is also a one-mark detector. On a 20 x 20 board (scale sd 250 ppm at 5 um) the 300 ppm line is 1.2 sigma out and refuses 23 % of clean reads, all by G2 (4000 trials): see D4. |
| G3 | Pair distance, measured minus file, all 6 pairs, um | warn 20 (`FID4_PAIR_WARN_UM`); refuse 50 (`FID4_PAIR_REFUSE_UM`) | warn; refuse | Pair noise is sigma sqrt(2), 7 um at 5 um. Rigid motion cannot change a pair distance, so the fit cannot absorb it (only scale can, and G2 watches that). A wrong-feature mark shows in the three pairs it belongs to. |
| G4 | Affine axis-scale difference rho, ppm | warn 600 (`FID4_AXIS_WARN_PPM`) | warn above the limit; refuse if undefined | About 3 sigma at 5 um. Shows X/Y PA11 mismatch or camera axis-ratio error. Undefined means the marks collapse onto one line in the measured frame: nothing can be checked, so the read is refused (D5). Its placement effect is budgeted by G14. |
| G5 | Affine non-orthogonality phi, mrad | warn 0.6 (`FID4_SKEW_WARN_MRAD`) | warn above the limit; refuse if undefined | About 3 sigma at 5 um. 0.6 mrad over 100 mm is 60 um. Board skew, Y1/Y2 racking and camera skew look identical here. Undefined: as G4. The placement effect of a skew is budgeted by G14. |
| G13 | Placement from one mark: the largest change, at a check point, between the applied rigid map and the rigid map with one mark left out, um | refuse above 20 (`FID4_BUDGET_UM`) | refuse | A misread mark moves the applied correction by 0.25 to 0.65 of its error at the board corners, by mark and direction: a 60 um tangential misread on an L or R mark reads 38 um and is refused (test 7). A rotated or shifted board moves both maps alike and reads about 6.5 um under noise at 5 um per axis, and nothing noiseless. The plain corner displacement is not used, because it would count a deliberate rotation as error: a board turned 0.37 deg reads 232 um at the corners, and the fit exists to correct that. At 5 um, 1 clean read in 4000 refuses. |
| G14 | Placement from the affine terms the rigid map leaves out: (abs skew in mrad + abs axis ratio in ppm / 1000) x r / 2, with r the farthest check point, um | refuse above 20 (`FID4_BUDGET_UM`); refuse if undefined | refuse | A skew of s mrad moves a corner by about s r / 2: 1 mrad reads 18 um and is accepted, 2 mrad reads 36 um and is refused. An axis ratio of rho ppm moves it by rho r / 2000. The scale is not counted, so report mode keeps its meaning (G2). A sum of two absolute values, and not strictly conservative: 18 of 40,000 noiseless traceless distortions read below the true corner error. At 5 um, 4 clean reads in 4000 refuse. |
| G15 | Corner difference, at a check point, between the applied rigid map and the affine map with its mean scale taken out, um | refuse above 20 (`FID4_BUDGET_UM`); refuse if undefined or a mirror | refuse | The non-scale terms as one corner number (D19 b). On a noiseless read it equals the true corner error of the applied correction with the mean scale taken out (checked in the suite, section 7): 16.643 um for 1 mrad of shear, 14.423 um for an 800 ppm axis stretch. It never sees the scale, so report mode keeps its meaning. It adds no refusal that G14 does not make on noiseless reads: in 40,000 random affines near the identity (shear, axis and a scale of about 5e-4) it refused none that G14 accepted, and it exceeded G14 by at most 0.1 um. Under 5 um noise its estimate scatters with sd 4.1 um and reads as much as 15 um below the clean value (section 6b). |
| G6 | Mirror: det M | no threshold | refuse if det M <= 0 | Board placed mirrored against the flip settings. A 180 deg turn is not a mirror; G7 catches it. |
| G7 | Search window per mark | 3 mm (`FID_MAX_SHIFT_MM`, unchanged) | refuse | A circle further out is a hole or pad, not the mark. |
| G8 | Spread of nominal marks (smaller singular value of centred N), mm | 10 (`FID4_MIN_SPREAD_MM`), replaces 5 mm | refuse | Rotation sd is sigma / sqrt(S) with sqrt(S) >= spread. At 5 mm spread and 5 um it is 1 mrad. Side-layout spread is min(W,H)/sqrt(2). |
| G9 | Two-mark `dist_err` | `tol_mm` 0.3 mm (existing, 0.05-2) | refuse (existing) | Kept for two-mark jobs only (D9). |
| G10 | Copy presence: all four marks found, passing G1 and G3 | none | refuse | Board count (section 4). |
| G11 | Copy-to-copy length error, measured minus pitch, um | warn 50 (`FID4_COPY_LEN_WARN_UM`); refuse 150 (`FID4_COPY_LEN_REFUSE_UM`) | warn; refuse | `teachPitch` rounds the pitch to 0.01 mm (plus or minus 5 um). Copy-centroid noise is about sigma/sqrt(2). The gate is for a wrong pitch. |
| G12 | Copy direction after removing theta, mrad | warn 0.5 (`FID4_COPY_DIR_WARN_MRAD`); refuse 2 (`FID4_COPY_DIR_REFUSE_MRAD`) | warn; refuse | 2 mrad over a 100 mm pitch is 200 um. A 90 deg layout swap fails G10 first. |

**Budget form (D4, D15).** `FID4_BUDGET_UM` = 20 um is the placement budget. In `scaleMode` `'budget'` G2 refuses when
`|s - 1| r_max` exceeds it. G13, G14 and G15 refuse when they exceed it in every mode. `r_max` is `rMaxMm` when given, otherwise the
farthest check point. The check points (`checkPts`) are the four corners of the file marks' bounding box by default: the board
for side marks, and not the board for marks elsewhere, so the caller must give `checkPts` then.

---

## 3. What it means for the run

**3.1 The record stays.** `fiducials` keeps `{dx, dy, theta_deg, datum_id, source}`. `dx`, `dy` = centroid shift
`mu_P - mu_N` (as now); `theta_deg` = rigid `theta`, which `boardToMachine` applies; `datum_id` and `source`
unchanged.

**3.2 No new record in this step.** `cycle.ps1` rejects unknown keys in `fiducials`, so an extra key refuses the
whole plan. The diagnostics stay in the page's `fidResult` and on the card. A `fit` record is a plan-schema change
for a later, separately reviewed step (D8). **Gap, named:** in v1 the server cannot warn about a bad four-mark
fit; the page is the only gate for G1-G12.

**3.3 Applied transform.** `boardToMachine` and `machineToBoard` do not change. `fidResult.per[k]` keeps
`nx, ny, px, py, cos, sin, theta_deg, shift`; new fields may be added, none renamed. `fourMarkFit` returns `nx, ny, px, py,
cos, sin` under those names (test 3), so the next step can fill `per[k]` from it.

**3.4 Checks that change in the later build** (none is changed here):

- `cycle.ps1`: nothing now. The later schema step touches the known-key list (about 247), the `fiducials` block
  (278-292) and, if a `fit` record is added, the warnings (800-812). Kept: the range checks, zeros for `none`,
  `fiducial_old_datum`, `no_fiducials`.
- `webui/index.html`: `fidReadPlan` (four marks per copy); `readFiducialsRun` (`rigidFrom` becomes the rigid fit
  over N points; `tol_mm` becomes G3 for four-mark jobs); `fidBaseline`/`fidProblems` (become G8); the auto-pick
  (side assignment, 4.5); `setFidMark`, `editFid`, `pickFidComponent`, `renderFidCard`, `teachFidHere`, `findFid`
  and the two `fid-row` blocks (become four rows L, R, B, T); save and load (two-mark jobs must still load);
  `rplStateKey` (the fit must be in the key); `fidInfo` text (Persian).
- Tests: `scripts/test_run_page.mjs` (22 references), `scripts/test_run_plan.ps1` (record shape).
- `smt-planner/src/fiducial.rs`: a four-mark `align()` would be a separate Rust change (D8).

**3.5 Safety residuals.** A read moves the gantry (up to four moves per placed copy). The residuals in
`SafetyResidual::AS_BUILT` stay in force, unchanged:

- ⚠ Single-channel safety wiring: a wire break or welded contact is undetected.
- ⚠ No external device monitoring (EDM). ⚠ No guard interlock. ⚠ No controller-side travel limit.
- ⚠ The E-stop is single channel and needs a person; nothing stops the machine automatically.
- ⚠ Y1/Y2 racking is undetected, so a racked gantry can look like board skew (G5).
- ⚠ The vendor boards acknowledge nothing.

None of the gates is a safety function; they are arithmetic on the reads.

---

## 4. Board count and orientation

**4.1 Input.** The existing panel card: preset, columns, rows, pitch X and Y, copies skipped. "Horizontal" is
`cols > 1` along the file's X; "vertical" is `rows > 1` along Y. No new control.

**4.2 Count, confirmed by reading.** Each placed copy's four marks are searched in the G7 window. A copy is present
when all four are found and pass G1 and G3 (G10). The count present is compared with the configured count; a
mismatch is refused, listing the copies in Persian (for example: copy 3, marks not found). `panel` mode reads copy
0 and the last copy only, so it cannot confirm the middle copies. Confirming the count needs `each` (D6).

**4.3 Orientation, confirmed by reading.** The measured copy vector `C_k - C_0` (centroids of each copy's marks) is
compared with `R(theta)(N_k - N_0)`: G11 for length, G12 for direction. A horizontal set on a vertical panel fails
G10 first, because the marks fall outside the window.

**4.4 Limit.** Copies outside the layout are never seen. Counting unconfigured boards needs a rail sweep with a
known field of view, which is not in the repository. Not in v1 (D10).

**4.5 What the file must contain.** Four mark rows, one per side, each with a ref and X, Y in board mm. Side by
extremes: L = smallest X, R = largest X, B = smallest Y, T = largest Y; the admin can override. Board size
`W = R - L`, `H = T - B`. The admin sets the marks by hand, on the camera (owner, 2026-10-26: the designer's file has
no marks on this board, so the factory's marks are not in it). A CAD or CPL file is optional. The fit's reference is
the admin's nominal points, not a designer's geometry, and no square board is assumed. Where the four numbers come from
is open (D18). Each mark is a round copper dot (D17). Marks not at side midpoints are allowed, but G8 and section 1.5
must then be recomputed.

**4.6 The owner's uploaded board file could not be read.** It is not in the repository. `/mnt/project-files/uploads/hearth/`
holds 42 unnamed files: C and C# sources, DLLs, a PDF, PNG and JPEG images, XML and one Markdown. None is a CSV or
placement file that can be identified as this board. The repository's only CSV, `captures/pnp-sample.csv`, has no
fiducial rows. So the four mark references and the board size are **UNVERIFIED**.

---

## 5. Not buildable without the machine

1. **Top camera scale at board height.** Needs `cam_xx`, `cam_xy`, `cam_yx`, `cam_yy` from the calibration routine at
   board height, with uncertainty, and the preview downscale. Every mark position and gate depends on it.
2. **`top_link`.** Absent from `nozzle-calibration.json`. Needs nozzle 1's axis minus the top camera's centre ray
   (`x_mm`, `y_mm`). Until then the cycle refuses with `top_link_missing` (`docs/CYCLE-DATA.md`).
3. **Each nozzle's offset.** All 12 are `calibrated: false`, "read, NOT measured" from the factory file
   (`贴片机运行参数.txt`). Nozzle 2 reads `offset_x_mm` 22.25, `offset_y_mm` -0.05. Needs a measured offset and
   repeatability per nozzle.
4. **Bottom camera.** Needs the `bcam` matrix from a known-size target, the 3.75 um/px figure checked, and
   `bottom_camera_center` (411.38, 451.11, nominal offsets) re-measured.
5. **`detect_round_mark` on the owner's marks.** Needs images of the four marks: diameter in pixels, contrast, and
   centre error against a ruler. The HoughCircles settings are untested on this board.
6. **Gantry pulses per mm (PA11), by ruler, on X, Y1 and Y2.** Until then G2, G3 and G11 measure the gantry's unit,
   not the board (`CLAUDE.md`).
7. **Repeatability sigma of a four-mark read.** Ten or more reads of one board, same settings. Sets section 2.
8. **Y1/Y2 racking.** Undetected today. Needs the encoder path (not wired) or direct measurement. Until then G5
   cannot separate racking from board skew.

---

## 6. Nozzle assignment and placement accuracy

**Exists.** Each top-side part carries a feeder (1-80) and a nozzle (1-12), typed by the operator; `buildRunPlan`
refuses a part without them. `smt-planner/src/eligibility.rs` gives eligible heads per feeder with refusal reasons,
and reports none today because no head is measured (`usable_count() == 0`). `smt-planner/src/slots.rs` orders the
feeder slots from geometry and needs no measurement. `nozzle-calibration.json` holds 12 nozzles, all
`calibrated` and `certified_0201` false, `tip_type` unknown; the only wobble figure is 29.9 um, on nozzle 2. The
chain is `G = X - top_link - off_n` (`docs/CYCLE.md`), with the section 1 board correction already in each
placement's `x_mm`, `y_mm`.

**Missing.** Automatic nozzle assignment (no package-to-nozzle rule); measured `top_link` and offsets (section 5,
items 2-3); a per-part accuracy requirement and per-nozzle certification; a placement error budget.

**Budget shape.** Placement error is the root-sum-square of: the mark-fit error at the part (`sd(rotation) r` plus
shift error); top-camera centring (final offset `|o|` times `eps_cam`; at `|o|` = 50 um a 1 % scale error is
0.5 um); gantry, nozzle-offset and `top_link` repeatability (all unmeasured); and the R axis (17.778 steps/deg is an
assumed factory value, `k_r_assumed`).

**The micrometre claim is not made.** It would need measured: a four-mark read sigma near 1 um (about 2 um at
100 mm); PA11 verified by ruler to better than the target; gantry repeat positioning well inside the target; each
nozzle offset and its repeatability; `top_link`; `eps_cam`. The target is an owner decision (not set here).

---


**Not gated: a common offset.** A shift that all four marks share, such as a camera centre off by 100 um or a wrong `top_link`, is
invisible to the four-mark read: the marks move together and the fit removes the shift. Probes in review 2: all four reads shifted
by 20, 50 and 100 um pass every gate, with corner errors equal to the shift. The camera centre and `top_link` carry this error and
are unmeasured (section 5). The gates in section 2 say nothing about them.
### 6b. What the gates bound: measured with noise and with scale (scratch, 2026-10-26)

Scratch runs, not committed (scripts outside the repo). Sigma 5 um per mark, which is **assumed, not measured** (D3). Board 60 x 40, check
points at its corners, report mode. The truth is a rotation up to 1.1 deg, a shear up to 2 mrad and an axis ratio up to 1000 ppm, each
uniform. Other truth distributions give other rates.

- **Two parts of the true corner error.** The systematic part is the error the rigid map makes on the noiseless read, which G15 measures. The
  rigid-map noise is the change of the applied map caused by the mark noise. It is not gated, by design: rotation and shift are the
  correction (section 1.1, D15). At 5 um it reaches 16 um at a corner, with a mean of 5.8 um among accepted reads.
- **The estimate of the systematic part.** G15 scatters with sd 4.1 um on the noisy read and reads as much as 15 um below the clean value.
  In 3065 accepted reads, 262 had a systematic corner error above 20 um and every gate passed.
- **Limits on the affine terms do not fix it.** In 60,000 trials the accepted reads reached 37.5 um, and 21.8 % of them were above 20 um.
  Lowering the limit on max(G14, G15) to 8 um cut that to 1.3 % above 20 um, with a maximum of 27.5 um. The rigid-map noise is the floor,
  and no limit on the affine terms removes it at this noise.
- **Scale, noiseless, report mode.** 800 ppm alone: 28.8 um, no refusal (G3 warns). 290 ppm with 1 mrad of shear: 27.1 um, no refusal
  (G3 and G5 warn). 800 ppm with 1 mrad: 45.5 um, no refusal (G3 and G5 warn). 500 ppm with 1 mrad: 34.7 um, no refusal (G3 and G5 warn).
  In ppm mode the 800 ppm cases are refused by G2.

**What this means.** The 20 um budget limits the affine terms as measured. It is not a bound on the placement error. A bound needs sigma
(measured on the machine: design section 5, item 7), and it needs the scale decided (D19). Until both are settled, any statement of
placement error has to add the rigid-map noise (sd of rotation times r, and the shift, section 6) and the scale.

## 7. Owner decisions

Every named threshold appears in one decision. Defaults assume sigma = 5 um until D3 is done.
The option names in `fourMarkFit` are these constants in camel case: residualWarnUm = FID4_RESIDUAL_WARN_UM,
residualRefuseUm = FID4_RESIDUAL_REFUSE_UM, pairWarnUm = FID4_PAIR_WARN_UM, pairRefuseUm = FID4_PAIR_REFUSE_UM,
scaleWarnPpm = FID4_SCALE_WARN_PPM, scaleRefusePpm = FID4_SCALE_REFUSE_PPM, budgetUm = FID4_BUDGET_UM,
axisWarnPpm = FID4_AXIS_WARN_PPM, skewWarnMrad = FID4_SKEW_WARN_MRAD, minSpreadMm = FID4_MIN_SPREAD_MM,
collinearFrac = FID4_COLLINEAR_FRAC. `scripts/test_four_marks.mjs` checks each default against the value written here.

- **D1. Layout of the four marks.** (a) Midpoints of the four sides, L/R/B/T. (b) Near the corners of each side.
  (c) Keep two diagonal marks and add two. **Recommend (a):** it gives W, H and both squareness axes directly.
  Owner's description (2026-10-26) puts the marks near the corners of the board or panel, which is (b). The fit does not
  depend on the choice; it changes the spread (G8) and the squareness read. Owner decides.
- **D2. What the applied correction does.** (a) Rotation and shift; scale and affine reported. **Recommend.**
  (b) Also apply scale, only after PA11 is ruler-verified. (c) Apply affine, not until sigma is measured.
- **D3. Residual and pair thresholds:** `FID4_RESIDUAL_WARN_UM = 15`, `FID4_RESIDUAL_REFUSE_UM = 40`,
  `FID4_PAIR_WARN_UM = 20`, `FID4_PAIR_REFUSE_UM = 50`. (a) Keep placeholders. (b) Set from the repeatability test:
  warn about 3 sigma, refuse about 8 sigma. **Recommend (b).** (c) Tighten to about 5 um, only if sigma is 1 um.
- **D4. Scale gate:** `FID4_SCALE_WARN_PPM = 100`, `FID4_SCALE_REFUSE_PPM = 300` (G2), or the budget form
  `FID4_BUDGET_UM = 20`. (a) Fixed ppm. (b) Budget form. **Recommend (b)** once PA11 is verified. (c) Report only.
  Build check: at 5 um a 300 ppm line refuses about 0.3 % of clean reads and a 100 ppm line warns on about 30 %. Set D3 and D4
  together. The three options are the `scaleMode` values of D14. On a 20 x 20 mm board at 5 um the ppm line refuses 23 % of clean
  reads (4000 trials), while the budget form (b) has about 3.5 um of scale noise against 20 um: for small boards (b) is the
  better choice, not only once PA11 is verified.
  **Settled 2026-10-26.** The owner chose report only on a second card, whose text says an 800 ppm scale passes. The first card
  had contradicted itself (label 'report only', text 'refuse above 300 ppm') and was replaced. The default is `scaleMode 'report'`
  (D14). Nothing calls the fit yet.
- **D5. Affine diagnostics:** `FID4_AXIS_WARN_PPM = 600` (G4), `FID4_SKEW_WARN_MRAD = 0.6` (G5). (a) Warn only.
  **Recommend.** (b) Refuse above a value set after sigma is measured. (c) Leave the affine out of v1. Review pass: an undefined
  affine (a collapsed read) refuses in every option, because nothing can be checked; the placement effect of skew and axis ratio
  is budgeted by G14 (D15), so a warning here does not hide an error beyond the budget.
- **D6. How the panel is read.** (a) `each`: four reads per placed copy; count confirmed; one correction per board.
  **Recommend.** (b) `panel`: copy 0 and the last copy only; middle copies unconfirmed. (c) `each` to confirm,
  `panel` to correct.
- **D7. Missing marks.** (a) Refuse if any of the four is not found. **Recommend.** (b) Run with three; the missing
  mark is unchecked. (c) Run with three and warn.
- **D8. Visibility to the server.** (a) Page-only diagnostics in v1. **Recommend.** (b) A `fit` record in the plan,
  in a separate schema review, so the server can refuse a bad fit itself. (c) Also port the fit into
  `smt-planner/src/fiducial.rs`, so both sides agree.
- **D9. Two-mark jobs** (`FID_TOL_MM`, 0.3 mm, 0.05-2). (a) Keep. **Recommend.** (b) Tighten to the G3 pair gate.
  (c) Remove.
- **D10. Copies outside the layout.** (a) Not seen in v1. **Recommend.** (b) Rail sweep, once the field of view is
  measured.
- **D11. Spread and window:** `FID4_MIN_SPREAD_MM = 10` (G8), `FID_MAX_SHIFT_MM = 3` (G7, unchanged). (a) 10 mm.
  **Recommend** (a 20 x 20 mm board passes at 14 mm). (b) 20 mm, refusing small boards. (c) 5 mm, legacy: rotation
  sd 1 mrad at 5 um.
- **D12. Copy gates:** `FID4_COPY_LEN_WARN_UM = 50`, `FID4_COPY_LEN_REFUSE_UM = 150`, `FID4_COPY_DIR_WARN_MRAD = 0.5`,
  `FID4_COPY_DIR_REFUSE_MRAD = 2`. (a) Keep, revisit after the first panel run. **Recommend.** (b) Tighten once the
  pitch is measured to better than 10 um. (c) Loosen if the rails move more between copies than expected.
- **D13. Collinearity of the file marks (`FID4_COLLINEAR_FRAC = 0.01`, new in the pure fit).** Four times the determinant of
  the file marks' scatter, over the square of its trace: 1 for a round spread, 0 for a line. Below the default the read is
  refused as `collinear`; coincident marks are refused whatever the value. (a) Keep 0.01. **Recommend.** (b) Tighten it.
  (c) Rely on G8 alone, which already refuses a line (its smaller singular value is zero).
- **D14. Scale mode and the budget's r_max (`scaleMode`, `rMaxMm`, new in the pure fit).** D4's three options are the three
  `scaleMode` values: `'report'` (default since 2026-10-26), `'ppm'`, `'budget'`. In budget mode r_max is an input the caller gives (the largest
  distance from the mark centroid to a placed part). Without it the fit uses the farthest check point (a board corner for side
  marks, 36.06 mm), which bounds the parts: a 0.0003 scale reads 10.8 um against 20 um. The earlier default was the farthest mark
  (30 mm, 9 um), which was lenient; the review pass changed it. (a) `'report'`: the owner's choice of 2026-10-26, now the default. (b) `'budget'`, with r_max taken from the placed parts.
  (c) `'ppm'`, the fixed-ppm gate, until PA11 is ruler-verified.
- **D15. Placement gates G13 and G14 (`FID4_BUDGET_UM = 20`, the same budget as D4).** They bound each term's placement effect
  at the check points, one term at a time, in two parts (their sum is not bounded: D19; and no gate sees an offset common to all
  four marks: section 6): one misread mark (G13, one mark left out) and an unmodeled skew or axis ratio
  (G14). Neither refuses a rotation or a shift, because those are what the fit corrects: a rotation is the size of the
  correction, not an error in it (section 1.1). (a) Both refuse above the budget. **Recommend.** (b) G13 refuses and G14 warns.
  (c) Both warn only. Build check, 60 x 40 at 5 um, 4000 trials: at 20 um, G13 refuses 1 clean read in 4000 and G14 2 in 4000; at
  15 um, G13 refuses 0.6 %, G14 1.1 % and either 1.6 % of clean reads. A 1 mrad skew reads 18 um and is accepted (test 7); the
  refusal starts at about 1.1 mrad. The scale is not in G13 or G14, so report mode keeps its meaning: an 800 ppm scale, 29 um at
  the corners, passes in report mode by that choice. A budget that covers the scale in every mode is budget mode (D4 b).
  Set D3, D4 and D15 together.
- **D16. The floor of the single-mark check.** At `FID4_BUDGET_UM` = 20, G13 refuses a single misread from about 31 um (the L or R
  mark at about 81 deg, factor 0.65) and G14 from about 31 um (the B or T mark at 45 deg). In `ppm` mode G2 refuses a radial
  26 um misread of an L or R mark first, at 300 ppm: that is the smallest refused misread in that mode (review 2, all 1440
  mark and direction pairs). A 20 um misread of the B mark passes every default gate with no warning (test 7). (a) Accept the
  floor and record it. **Recommend.** (b) Lower the budget: about 8 um off the floor per 5 um of budget, at the cost of the refusals
  in D15. (c) Measure sigma first (D3), then set the budget from it.
- **D17. Mark type (decided by the owner, 2026-10-26).** Round copper dots only, which `detect_round_mark` finds (a circle
  of radius at least 6 px, nearest the centre). Pads and holes are not accepted: a rectangular SMD pad is not found, and a hole is
  found only as a clear disc. Pads and holes need template matching, which is not built. Revisit after the machine test
  (D3, D4). The factory adds round marks where the designer put none, so the round-dot rule covers the case the owner
  described.
- **D18. Where the file's mark coordinates come from (open).** (a) The admin types each mark's X, Y in board mm, or
  reads it from a reference the admin points at. **Recommend (a) until (b) is buildable.** (b) On the first board of a job,
  the top camera centres on two or three large parts whose centres are in the CPL. The software fits CPL to machine,
  converts each taught mark's machine position into CPL coordinates, and saves them with the job, so every later board
  is aligned from its marks alone. Relayed from the coordinator, 2026-10-26; not built. It needs two things first: centre
  detection for a part (round-mark detection does not find a part's centre), and a check that the CPL origin of each part
  is its centre, not pin 1. A centring error enters every placed part: 0.1 mm of error in the part fit is 0.1 mm for every
  part. The part fit's scale is a second measurement of the camera scale against the CPL, so it can be gated like D4.
- **D19. How the gate terms add up (open, found in review 2, 2026-10-26).** G13 and G14 each bound one term. Their effects add at the
  corners, so accepted reads can exceed the 20 um budget: in `ppm` mode a 290 ppm scale with a 1 mrad shear reads every gate ok or
  warn and has a true corner error of 27 um; in `budget` mode the largest accepted error found by search is about 38 um. (a) A
  corner gate that includes the scale: the corner error of the applied fit, scale included, is refused above the budget. That
  is budget mode for every term. (b) A corner gate that leaves the scale out, so report mode keeps its meaning, and the scale
  stays shown only. **Chosen by the owner on 2026-10-26 (the corner budget excluding scale) and built as G15.** Its limit: it does not
  bound the scale. Noiseless, in report mode, an 800 ppm scale with 1 mrad of shear reads 45.5 um at the corners with no refusal
  (G13 19.0, G14 18.0, G15 16.6; G3 and G5 warn); 290 ppm with 1 mrad reads 27.1 um; 800 ppm alone reads 28.8 um (scratch, section 6b). The owner
  chose to keep report mode with this stated (card, 2026-10-26). Option (a) is not built. (c) Keep the terms separate and state the combined error in the report. The corner error is cheap to compute:
  on noiseless reads the affine-minus-rigid corner difference equals the true error, and at 20 um it refuses about 0.05 % of
  clean 5 um reads (scratch, not committed). Not chosen; (b) is built as G15, and the owner's report-mode choice is recorded above.
---

## 8. What was checked

- **Closed forms.** Rigid and similarity closed forms match a brute-force grid around their optimum; two-mark rigid
  equals `rigidFrom` (difference 0 rad). The sign convention is pinned by a committed test (test 3: `rigidFrom` and the fit
  agree on +0.37 deg), and the anchors reproduce the applied map.
- **Noise.** Monte Carlo (section 1.5); formulas agree within 3 %. The clean-read refusal rates of G13, G14 and G2 (section 2,
  D4, D15) and the 20 x 20 rates were measured in scratch scripts with 4000 trials each, not committed.
- **Scratch scripts, not committed:** `scratchpad/check/fit_check.py`, `scratchpad/check/noise_mc.py`.
- **Pure fit, offline (`scripts/test_four_marks.mjs`, run in an empty vm context; 95 checks after the G15 pass).** Four and
  three noiseless marks recover 0.37 deg, 1.0003 and the shift to 1e-9 or better, with the affine equal to scale R, and the
  anchors reproduce the applied map. `rigidFrom` and the fit agree on the sign of the rotation. Refused with reasons: fewer than
  three marks, collinear and coincident marks, non-finite inputs, length mismatch. One mark moved 100 um: G1 refuses (40.4 um on a
  L/R, 59.6 um on a B/T). A 1000 ppm scale: G2 refuses with zero residual; 200 ppm warns and 400 ppm refuses. A 1 mrad
  skew: G5 warns, and G14 reads 18 um, inside the budget, so it is accepted; a 2 mrad skew is refused by G14 (36 um). A 60 um
  tangential misread of the L/R: G13 refuses (38 um). A 20 um misread of the B/T passes every default gate (D16).
  An axis stretch of 4e-4: G4 reads 800 ppm and warns. Marks collapsed on one measured line: G4, G5 and G14 refuse. Noise of 5 um,
  400 seeded trials: scale scatter 99.0 ppm and rotation scatter 0.098 mrad, both as the table in section 1.5; warned on G2 in 122
  trials, refused in one (G14). A board 330 ppm larger is refused by G2 in most trials. A pair error of 30 um warns in G3, 100 um
  refuses; a mirror is refused with G6 among the refusals and G1 deciding first (a mirror always leaves a large residual, so G6
  is a backstop, not the decider); a 180 deg turn is accepted by the fit with G7 listed as not checked; a 20 x 10 mm board is
  refused by G8. Options: overrides apply, non-finite options keep their defaults, the three scale modes behave as D14 says.
  G15 (pass 3): equal to the true corner error on three noiseless reads, with the mean scale taken out; 1 mrad reads 16.643 um; an 800 ppm
  scale reads 0; refused for a 2 mrad shear in all scale modes, for a collapsed read and for a mirror. Mutants (scratch): dropping the G15
  gate, leaving the scale in, and removing its limit each fail the suite by name.
  Mutation checks (scratch, not committed). Review 2 ran 47 single-edit mutants against the suite of the first fix round: 39 caught,
  8 survived. This pass closes M04 (the G14 axis term), M15 (the not_checked list), M46 and M47 (G13 and G14 by scale mode); five
  more were run on the new suite and each fails by name. M20, M24, M38 and M44 are closed in pass 3: each fails its named test (scratch, not committed).
- **Not checked:** hardware; the top camera scale; `detect_round_mark` on this board's marks; the owner's board file
  (4.6); Persian strings (the later build); G7 and G9 to G12, which are not in the fit.
