# AOI: is each placed part there, where, and turned how (2026-10-28)

The owner asked, after the planner and the reach rule: *after the board is finished, the top camera must
check every part that was placed, whether it is placed right, and whether the board is acceptable or
rejected (pass / reject).* Nothing on this machine did that. `ImageKind::PostPlace` in the evidence archive
meant only "a camera was pointed at the spot afterwards" (`docs/placement-image-archive.md`).

This is that check. It is **a record and a verdict for a person, not a safety function** (see the end).

| piece | file | what it does |
|---|---|---|
| judging | `aoi_core.py` | numpy only; no camera, no socket, no file. Two pictures of one site in, a verdict out. Deterministic. |
| pictures and storage | `camera_service.py`, the `/api/v2/aoi/*` section | takes a settled picture when the page says the camera has arrived, keeps it lossless, calls the judge, writes the evidence archive |
| tours and display | `webui/index.html`, `// === AOI BEGIN ===`, the card «بازرسی نوری (AOI) با دوربین بالا» in the runner tab | moves the gantry to each part, asks for the picture, shows each part's verdict and the board's |

## The idea: two tours of the same places, and a judgement on the difference

A finished board cannot be judged from its own picture: a bare pad pair looks like a chip's terminals, and an
inspection that cannot tell the two apart passes an empty site. So there are two pictures of every site, and
the question is asked of their **difference**. There is no single-image mode, on purpose.

1. **① «عکس مرجع از برد خالی»**, on the **bare board**, before anything is placed: the top camera visits the
   programmed place of every part and keeps a reference picture of it.
2. **② «بازرسی بعد از چیدن»**, after the placement run: the camera visits the same places again, takes the
   second picture, asks the service to judge the part on the two, and at the end asks for the board's verdict.

Both tours are routines of the page in the 0201 card's sense (`pageMotion`, `data-motion` buttons): they
move the gantry, so they need the machine ARMed with a datum, no nozzle believed down, and they refuse to
start beside any other self-moving routine (and every other routine refuses while a tour runs). The page
sends the machine's server only `/api/moveto`, `/api/camera/light` and `/api/status`, and the camera
service only its AOI routes. **No nozzle is lowered, no valve is opened and no machine file is written.**

### What the judge does (`aoi_core.py`)

1. **Register** the reference onto the new picture outside the part's zone (translation by phase
   correlation, then robust Gauss-Newton with gain and offset), so a board that moved a fraction of a pixel or a
   lamp that is 6 % brighter leaves no ghost in the difference.
2. **Difference** `D = after - (gain * shifted reference + offset)`. The other parts' footprints (their
   programmed places, within 12 mm) are given zero weight, so a neighbour 0.15 mm away does not leak into this
   part's fit.
3. **Fit** a two-terminal chip as three slabs along its long axis (terminal, body, terminal), each with its own
   signed amplitude, for the centre and the angle (Levenberg-Marquardt with the amplitudes solved exactly).
4. **Decoys.** The identical fit is run on the same difference at eight empty places round the site. A part is
   "there" only when the site explains well more than the best empty place does (`RATIO_PRESENT = 2.0`) and the
   absolute evidence is large enough (`Z_PRESENT`, `C_PRESENT_DN`). Texture, JPEG blocks and a registration a
   little off show up in the decoys too, which is the point.
5. **Judge** against a tolerance with a guard band of two sigma: **pass** only when error + 2σ is inside,
   **fail** only when error − 2σ is outside, otherwise **unknown** (for a person to look at). Weak evidence is
   never a pass.

### Verdict codes

| verdict | codes |
|---|---|
| pass | `ok` |
| fail | `missing`, `wrong_part`, `offset`, `rotated`, `size_mismatch` |
| unknown | `weak_evidence`, `offset_uncertain`, `rotated_uncertain`, `size_undetermined`, `shape_residual`, `registration_failed`, `package_unsupported`, `crop_too_small`, `bad_input` |

**The board's verdict:** *accept* only when **every expected part passed**; any *fail* rejects it; otherwise
*review* (an unknown, a part not inspected, a package with no geometry, a stale result). The expected list is
every part not set aside. A part whose package body is unknown keeps the board from being accepted until the
operator gives its body or sets the package aside on the card.

### Packages and tolerances

Built-in chip bodies (EIA, mm; length × width × terminal): 0201 0.60×0.30×0.15, 0402 1.00×0.50×0.25,
0603 1.60×0.80×0.30, 0805 2.00×1.25×0.40, 1206 3.20×1.60×0.50. Any other **two-terminal rectangular** body can
be typed on the card (L, W, terminal length; the same test as the service: L > 1.15 W and 2·terminal ≤ 0.9 L).
Other packages (SOIC, QFN, tall parts) are not judged; they are `package_unsupported` → *unknown*, or set aside.

Default tolerances: position `max(0.04 mm, 0.25 × W)`, angle `5°`, size `12 %` of the length. The card's «حد جا» and
«حد زاویه» override the first two for every part (blank = automatic). They are the operator's to set; the
defaults are a first guess.

### Conventions the operator must confirm

- **«جهت محور بلند قطعه نسبت به زاویهٔ فایل»** (`axis0`, degrees, default 0): the angle in the pick-and-place file
  is the chip's long axis for `0`, or turned `90` for libraries that define 0° across the body. If every part
  reads as about 90° off, this is the setting; the card's *rotated* text says so.
- The machine angle is `atan2(y, x)` with Y+ toward the front, i.e. clockwise seen from above, the same as
  `vision_core.py`. A two-terminal chip is symmetric under 180°, so **a chip turned 180° is not an error here.**
- The camera's `J` (px per machine mm) is taken from the page's `cam_*` calibration: `J = −div · [[cam_xx, cam_yx], [cam_xy, cam_yy]]`
  with `div` = full-frame height / 640 (the width / 960 must agree, or the tour refuses). The scale must have been
  measured; with none, the tour is refused before anything moves and says where to measure it.

## The card, button by button

| control | what it does | moves? |
|---|---|---|
| ① عکس مرجع از برد خالی | tour in an order found by nearest-neighbour + 2-opt; one reference picture per part | yes |
| ② بازرسی بعد از چیدن | the same tour; per part a picture, then `inspect`; at the end `board` | yes |
| ⏹ لغو بعد از این قطعه | stops **after the part the camera is on** (that part is still photographed); STOP or disarm cut a part short | no |
| 🆕 کار تازه | a new job (a reference is locked once any post picture exists, because a reference with the part in it would read every part "missing") | no |
| 🔁 دوباره قضاوت | judges again on the stored pictures with the current settings; **no picture, no motion** | no |
| 📋 حکم برد | asks for the board's verdict now | no |
| ↻ | re-reads the job from the service (a reloaded page remembers its job id) | no |

A part whose place is outside the soft limits is skipped and counted, not driven to. A picture the service
could not settle (the board still moving) is retried; a camera that is gone ends the tour with the reason.
The table shows per part: status, position error (µm), angle error, the two pictures (by SHA-256 from the
evidence archive) and the reason with what to do.

## Evidence

Each judged part writes **two JPEGs** (reference and post) and one record to the evidence archive
(`kind: post_place`, `cam: top`, `refdes`, `evidence_id`, the whole result and the hash of the code that judged).
The outcome is `ok` for a pass, `aoi_fail` for a fail and `aoi_unknown` for an unknown. Under the archive's
retention rule, **an image referenced by a record whose outcome is not `ok` is never evicted**, so every
failed and every doubtful part keeps its pictures, and only passes can age out under the budget. The lossless
PNG pairs live under `aoi/<job>/` (git-ignored; the newest 6 jobs are kept).

## Service routes (`camera_service.py`, port 8082)

| route | purpose |
|---|---|
| `POST /api/v2/aoi/capture` | `{job, role: ref\|post, part, cam: {J_px_per_mm}, target_mm, cam_offset_mm}` → a settled, lossless picture |
| `POST /api/v2/aoi/inspect` | `{job, part, tol, neighbours, cam_offset_mm}` → the part's verdict on its two stored pictures |
| `POST /api/v2/aoi/board` | `{job, expected: [{ref, k}]}` → accept / reject / review |
| `GET /api/v2/aoi/job?job=` , `GET /api/v2/aoi/jobs` | what a job holds, and the packages and defaults the service knows |

Refusals use the service's usual reasons; what is AOI's own is `detail.code` (`aoi_no_reference`, `aoi_no_post`,
`aoi_reference_locked`, `aoi_geometry_changed`, `aoi_reference_camera`, `aoi_crop_exceeds_frame`, `aoi_store_corrupt`,
`aoi_scale`, `aoi_duplicate_expected`, `aoi_nothing_expected`, `package_unsupported`).

## ⚠ What this does not claim

- **Everything was verified on synthetic pictures only.** The numbers (`Z_PRESENT`, `RATIO_PRESENT`, `K_GUARD`, the
  tolerance defaults, the 0.12 size rule) are decisions made on synthetic scenes and are returned inside every
  answer so they can be tuned on the **first real board**. A real board has paste, glare, shadows and a lamp that
  moves between the two shots. Until then a *pass* means "the arithmetic found a chip there", not "this board is good".
- **The position error includes the gantry's absolute error** at the moment of each picture. The camera is sent to the
  programmed place; the counter is a reading, and nothing senses where it really stood. The page sends the commanded-minus-target
  residual it saw (`cam_offset_mm`) and the service stores it, but cannot separate it from the part's own error. A systematic
  offset of every part is therefore the first suspect for the gantry, the camera link or the board origin, not for the nozzle.
- **Not checked:** polarity, value (103 against 104), solder, bridges, a lifted end or tombstone (caught only through the footprint,
  `size_mismatch`), a part of the right shape but the wrong chip, and anything on the bottom side. A chip turned 180° is not an error.
- **Not integrated into the production run.** AOI is two tours the operator starts after the run; `cycle.ps1` does not start it and a
  production run does not wait for it. Running ② automatically at the end of a run is a follow-up, and needs PowerShell tests that
  could not be run in the session that wrote this (`pwsh` is not installed there).
- **A board's reference must be taken on the bare board right before placing.** Take it earlier and the board may have moved in the
  clamp, the lamp may have changed, or dust may have landed; the judge then reports `registration_failed` or `weak_evidence`, not a
  confident wrong answer, but it cannot recover the lost reference.
- **Nothing here is a safety function and nothing in it stops the machine.** The two tour buttons move the gantry: only with a
  hand on the E-stop. The standing residuals are unchanged: a single-channel E-stop that needs a person, and it is the only stop known
  to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit
  (the soft limits live only in the PowerShell host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z
  height is a belief; the effect of `106r` on a Z lift is unproven.

## What the owner does on the machine

1. Measure the top camera's scale once (the 🎯 «رفتن دقیق روی نشانگر» button in the motion tab, or the top-camera calibration), so the
   card has `cam_*`.
2. Load the job in the placement tab as usual; open the AOI card; check the long-axis setting, and give the body of any package
   the card lists as unknown, or set it aside.
3. On the **bare board in the clamp**, nozzles up, hand on the E-stop: **①**. Then run the placement.
4. **②**, same board, same clamp, same lamp. Read the board's verdict; open the pictures of every fail and every unknown.
5. Tell the developer what the first real board did: which parts failed that a person sees are fine (thresholds too tight), which a
   person sees are wrong that passed (too loose), and what `axis0` and the tolerances should be.

## Tests (all offline; nothing is contacted and nothing moves)

```sh
python3 -I scripts/test_aoi.py                 # the judge on synthetic boards (scripts/aoi_synth.py)
python3 -I scripts/test_aoi_service.py         # the service's logic: storage, refusals, evidence, board verdict
node scripts/test_aoi_page.mjs                 # the card in a node vm against a stand-in DOM and two fake servers
```

`scripts/fixtures/aoi_page_answers.json` is **written from the real service** (`python3 -I scripts/test_aoi_service.py --write-answers`),
and the same test fails if a fresh real answer's key paths or kinds stop matching the stored one, so the page test's stand-in
camera service cannot drift from the real one. Review the fixture's diff whenever the service's answers change on purpose.
The page test is picked up by `scripts/run_ps_tests.ps1`'s auto-discovery of `test_*.mjs`.

⚠ Not verified: a real browser, a real camera, the optics, anything on the machine, and the PowerShell host (no `pwsh` in the
session that wrote this, so the PowerShell suites that read `webui/index.html` were not run; the page edit touches no PowerShell).
