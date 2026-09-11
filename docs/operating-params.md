# Master operating-parameters file — decoded (`贴片机运行参数.txt`)

The machine's master config, `贴片机运行参数.txt` ("pick-and-place operating data"), held with
the other params in `smt_params/`. This decodes it line by line, marking **confirmed** vs
**inferred**. The head-position block is independently **cross-validated** by the owner's
manual-panel jog readout (`head-geometry.md`) — the two agree to ~0.1 mm, so that block is
trustworthy, not just migrated.

## Line-by-line

```
===***贴片机运行数据***===
L1  100,100,100,6400,400        # motion params (inferred: per-axis steps/speed; 6400 ~ R steps/rev, 400 ~ ?)
L2  10,10,100,10,400
L3  50,50,300,100,800
L4  5,5,100,10
L5  900,900,300,500             # inferred: speeds (X,Y,...)
L6  113.33,135,2,50
L7  -660,-430,100,30            # CONFIRMED: X/Y negative travel limits -660 / -430 (migration-cited).
                                #   trailing 100,30 are NOT the positive limits (the migration
                                #   author read this file and still flagged +limit unknown) — semantics TBD.
L8  78.16,58.11, 55.80,58.08, 33.73,58.11, 11.83,58.19     # heads 1-4  @ MARK-camera frame (Y~58)
L9  -8.78,58.81, -31.64,58.30, -55.27,58.00, -76.73,57.92  # heads 5-8  @ mark-camera frame
L10 -120.1,57.9, -142.1,57.9, -164.1,57.9, -186.1,57.9     # heads 9-12 @ mark-camera frame
L11 -149.74,-351.46, -171.99,-351.41, -193.94,-351.66, -215.84,-351.61   # heads 1-4  @ FLIGHT-camera frame (Y~-351)
L12 -236.44,-351.21, -259.34,-351.41, -282.94,-351.71, -304.54,-351.41   # heads 5-8  @ flight-camera frame
L13 -375.42,-348.15, -397.42,-348.15, -419.42,-348.15, -441.42,-348.15   # heads 9-12 @ flight-camera frame
L14 True,1.5,6.4,-0.1,14.4,0.0,1,1     # CONFIRMED: the three camera pixel scales 1.5 / 6.4 / 14.4 mm/px
L15 0.0,-0.2, 27.4,-0.5, 14.7,-0.4, 24.5,0.0     # per-head correction pairs (X,Y), heads 1-4
L16 -3.7,0.0, 6.6,-0.7, -0.5,-0.1, -1.8,0.0      # per-head correction pairs, heads 5-8
L17 -228.57,-366.01,-464.25,-79.36,<hash>,200,25,125,8,True   # PCB fiducial/board frame + params; 8 = head count
L18 10,10,10,10,
L19 10,10,10,10,
L20 10,10,10,10,
```

## The two head tables — named by the vendor UI

There are **two** 12-head position tables. ⚠ **Corrected 2026-09-11**: this page and
[head-geometry.md](head-geometry.md) previously had these two labels the wrong way round.
The vendor application's `parameter setting → Nozzle coordinate` screen captions them
itself (`VENDOR-APP-FEATURES.md` §2.5):

- **L8–L10, Y ≈ +58**: *"12 suction nozzles relative to the coordinate system of the
  **mark camera**"*.
- **L11–L13, Y ≈ −351**: *"12 suction nozzles relative to the coordinate system of the
  **flight camera**"* — and this is the table that matches the owner's manual-panel jog
  readout to ~0.1 mm (heads 1–4, 6–8; head 5 is the empty/no-nozzle outlier). The live
  readout in every screenshot, `X −304.54 Y −351.41`, is head 8 of this table.

X pitch ≈ 22 mm in both, non-uniform per head. The ~409 mm Y difference is the travel
between the two camera frames.

## New-software requirement: per-head-to-camera calibration (owner, 2026-09-09)

> "In the new software we must be able to adjust the heads to the camera to the millimetre;
> the fly camera does this very precisely."

This is a **first-class calibration routine**, not a static import: move each nozzle to the
fly-camera station (L8–L10 are the starting positions), image the nozzle tip with the
**global-shutter fly camera** (`camera-integration.md`, `MV-CU013-A0UM`), and measure its
true offset to sub-pixel precision. The measured offset per head is what the placement math
uses. Consequences for the design:

- It is the **honest closer** for the `nozzle.offset_reference` gap: the reference becomes
  the **fly-camera optical axis**, measured live, rather than an ambiguous legacy number.
  The legacy per-head corrections (L15–L16, and `xjsj.txt`) are the **seed/cross-check**,
  not the authority.
- It must run per head, store a per-head XY (and the routine's own validity flag, like
  `CameraCalibration::scale_validated`), and refuse to place from an unvalidated head.
- It depends on the fly camera being live in Linux (the MVS FFI) — so it lands with the
  vision pipeline, and its output feeds `smt_link::motion` per-head.

## Honest gap-status delta

- `nozzle.offset_reference` — **path to close is now clear**: the per-head fly-camera
  calibration above. Still not *closed* until that routine runs and measures — but the
  legacy structure is fully understood now (two tables + corrections), so it is no longer
  ambiguous, only unmeasured-in-the-new-frame.
- `workspace.positive_limit` — **still open.** L7's negative limits are confirmed; the
  positive limit is still not in a field we can trust. Home to the positive end and read it.
- Camera optical centre (−295.04, −315.55) and the three scales (1.5/6.4/14.4) are
  **confirmed present** here and in `xjsj.txt`, but which scale maps to which camera and the
  scale's validity are still the `xjsj.txt:pixel_scale` gap — needs the calibration run.
- Vacuum threshold `156` (`gdsj.txt`) confirmed.
