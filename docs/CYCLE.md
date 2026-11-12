# The production cycle: the run plan, its check and the gantry positions

Plan step 17 ("A run plan: the page builds it, the server validates it and computes every gantry position, nothing
moves"). This document is the plan's schema (v1), the arithmetic, the route and its refusal codes, every finding the
check can make, and what is not built, as `cycle.ps1`, `webui-server.ps1` and `webui/index.html` have them. The data the
check reads (feeders, depths, the board surface, tips, packages, the reject station) is `docs/CYCLE-DATA.md`. Where this
file and the code disagree, the code is what runs and this file should be corrected.

⚠ Residuals, restated here because the numbers in this document decide where a nozzle will be sent: the E-stop is
single-channel and needs a person to press it, and it is the only stop known to reach all three controllers (the gantry
board, the head board and the ZMC); there is no external device monitoring (EDM); there is no guard interlock; no
controller or drive enforces a travel limit, so the soft limits this check compares against live only in this host;
racking of Y1 against Y2 is undetected; the vendor boards acknowledge nothing, so every Z height is a belief and a depth
worked out here is a depth that WOULD be commanded, never one that was reached; and the effect of `106r` on a Z lift is
unproven. **Nothing in this document is a safety function, and a plan that passes the check is a plan whose inputs are
consistent. It is not a plan known to put a part where it should go.**

## What exists after this step, and what does not

| piece | where | does |
|---|---|---|
| the plan builder | `webui/index.html`, `buildRunPlan` (between `// === RPL BEGIN ===` and `// === RPL END ===`) | turns the job the page already holds into a plan, in the browser, and sends nothing |
| the validator | `cycle.ps1`, `Test-RunPlan` | checks a plan against the machine's facts and data, computes every gantry position |
| the route | `webui-server.ps1`, `POST /api/run/check` | reads a plan, answers the check. Starts nothing, writes no file, moves nothing |
| the card | `webui/index.html`, `#rplCard` (Runner tab) | one button, «بررسی برنامهٔ اجرا». No start button and no `data-motion` button |
| the run routes | `webui-server.ps1` (step 19) | `POST /api/run/start`, `/pause`, `/resume`, `/abandon` and `GET /api/run/status`; start is the ONLY call of `Start-Run` in the server |
| the busy allowlist | `webui-server.ps1`, `Get-RunBusyRefusal` (step 19) | while a run is running or pausing, every `/api` request not on the list is answered `run_busy` before its route runs |
| the console-presence pause | `cycle.ps1`, `Update-RunPresence` (step 19) | a running run whose console has not been heard for 10 s is paused (`console_lost`), not stopped |
| the production card | `webui/index.html`, `#prdCard` (Runner tab, between `// === RUN BEGIN ===` and `// === RUN END ===`) (step 19) | start, pause, resume, end this run and the progress; a STOP button beside them |
| the placement ledger and the stop recovery | `cycle.ps1`, `Resume-StoppedRun`, `Set-RunNozzlesEmpty`, `Resolve-RunHeldReleased` (step 21) | what a production run placed, held and let go is kept in the checkpoint; a stopped or interrupted run is taken up again by `POST /api/run/resume` and carries every held part to the reject station first, so no part is placed twice and none is dropped from the books |
| the production record | `cycle.ps1`, `Write-RunProductionRecord`, and the server's `Add-ProductionRecord` (step 21) | a run that completes adds one record to `production-log.jsonl` (kind `production`, or `route_test` for air and `pick_to_reject`); the page posts nothing for a server run |
| the tip preview | `webui-server.ps1`, `Invoke-TipPreview` and `GET /api/nozzle/tip-preview`; the page's feeders card (`#tpvCard`) and the placement panel's button (`#tpvPlaceBtn`) | where a nozzle's tip would land over a taught pocket or a point, and the gantry target that needs: a read that moves nothing and writes nothing (`docs/CYCLE-DATA.md`, the routes); it names nozzle 1 as the reference nozzle (`offset_reference`) rather than as an unmeasured one |
| sending a nozzle's tip over a pocket or a part | `webui-server.ps1`, `Invoke-NozzleGoFeeder`, `Invoke-NozzleGoTo` and `POST /api/nozzle/go-feeder`, `/api/nozzle/go-tip`; the page's `// === TIPGO BEGIN ===` block: the feeders card's «بردن نوک نازل کاری روی جیب» and the placement panel's `#tipGoPlaceBtn` | the gantry goes where the tip, not the camera, is over the target; the page asks the preview first, asks (confirm) only when the offset is unmeasured (the reference nozzle's offset, 0 by definition, is not an unmeasured one) or the datum stale, never sends a target past the soft limits, and waits for the counter. A reading, not a measurement of where the tip is (`scripts/test_tip_go_page.mjs`) |
| the feeder guide (predicting the pockets that were not taught) | the page's `// === FBK BEGIN ===` block in `webui/index.html`, drawn inside the feeders card (`#fbkGuide`); the pure model is `FBK PURE`, run alone by `scripts/test_feeder_bank.mjs`; the page by `scripts/test_feeder_guide_page.mjs` | a least-squares line per row of feeders (the owner's layout: two rows of 40, 41 facing 1, both along X; the layout is data with a validator) **predicts** the pockets that were not taught, kept apart from the ones that were; the grid shows all 80 by colour and text, names the taught points that do not lie on the line, says which feeder to teach next, and has one gantry-only button, «برو به جای پیش‌بینی‌شده» (`POST /api/moveto`, with the same checks as every gantry move). Before a «ثبت جای فیدر» it refuses a counter that is on another feeder's pocket and asks when the gantry is still on the predicted point. A prediction is never written to `feeders.json` or `cycle.json`; only the operator's teach writes a pocket. Not a measurement and not a safety function (`docs/CYCLE-DATA.md`, «The feeder bank model and the guided teach of all 80 feeders») |
| which nozzle reaches which feeder | `smt-planner/src/reach.rs` (and `eligibility.rs`, `batch.rs`, `slots.rs`); the page's `// === REACH BEGIN ===` block and the feeders card `#reachCard`, the placement table's marks and the refusal in `assignFeederNozzle` / `addManualComponent` | the same arithmetic and inclusive limits as the run check's `target_outside_limits` (`Get-RunGantryPoint` / `Test-RunInLimits`), applied where a feeder or nozzle is chosen: a pair whose gantry point is outside the soft limits is marked, disabled in the lists and refused as a whole; a pair the numbers cannot judge is shown «؟» and not refused. The owner's declared facts (on both sides of the machine, 1 to 40 and 41 to 80: nozzle 8 cannot reach feeders 1 to 6 and 41 to 46, nozzle 1 cannot reach 34 to 40 and 74 to 80; `REACH_DECLARED`, `DeclaredReach`) are refused whatever the numbers say, also by `buildRunPlan` (one problem, no plan) and by the feeders card's tip button (nothing is sent), and the card shows whether the numbers agree, refuse for another reason, disagree or cannot tell; the server holds the same list (`Get-DeclaredReach` in `webui-server.ps1`, read against the page's by `scripts/test_reach_page.mjs`): its run check raises `nozzle_cannot_reach_feeder` and `POST /api/nozzle/go-feeder` refuses with the same code (`scripts/test_run_plan.ps1`, `scripts/test_cycle_data.ps1`). A planning refusal, not a safety function; only the travel limit is known besides the declared facts (`scripts/test_reach_page.mjs`, `scripts/test_run_page.mjs`, `cargo test -p smt-planner`) |
| the shared test loader | `scripts/lib/load_server.ps1` | AST-extracts the top-level functions and named state of `webui-server.ps1` and `cycle.ps1` for new tests |

**A run is started by one route and nothing else.** Step 18 added the executor (below) and `Start-Run`; step 19 added the run routes, so
`POST /api/run/start` is now the one call of `Start-Run` in the server (a test fails if there is a second), and **nothing starts a run by
itself: not the server's start, not the tick, not a restart, not a status poll.** `pick_to_reject` was built by step 20 (below) and the last
mode, `production`, by step 21 (below), so the server now starts all three modes of the plan (`Get-RunModesBuilt`: `air`, `pick_to_reject`, `production`),
with the part check **off**: a production run records its placements as unchecked. `cycle.ps1` is dot-sourced by the server beside `webui-server.ps1`
(`. (Join-Path $scriptDir 'cycle.ps1')`, behind a `Test-Path`) and holds the validator and, below the `# === RUN EXECUTOR BEGIN` marker,
the executor. It has top-level functions only, is saved as UTF-8 with a byte-order mark and LF line ends, and defining its functions does
no I/O. A server that starts reads `run-state.json` once (a run that was going is loaded as `interrupted`) and starts nothing. **The
first real run is made only with hamed present and a hand on the E-stop.**

## The plan, schema v1

The page builds it, the server reads it as JSON. Every object has its known keys and **no others**: a plan with a field
the server does not know is refused as `plan_invalid`, not ignored. In particular **a plan can never carry a gantry
position**; the server works every one out.

```json
{
  "v": 1,
  "run_uid": "b3a9f1c2-5d4e-4f7a-9c1b-0e2d3f4a5b6c",
  "job": { "name": "panel.csv", "sha256": "<64 lower-case hex digits>" },
  "mode": "air | pick_to_reject | production",
  "settings": { "batch": 4, "pause_each": true, "part_check": "off" },
  "fiducials": { "dx": 0.12, "dy": -0.08, "theta_deg": 0.5, "datum_id": "D1", "source": "none | panel | each" },
  "placements": [
    { "idx": 0, "board_k": 0, "ref": "R1", "pkg": "0402", "side": "top", "feeder": 3, "nozzle": 1,
      "x_mm": 110.077, "y_mm": 124.789, "rot_deg": 0.5 }
  ],
  "batches": [[0, 1, 2, 3], [4, 5, 6, 7]],
  "skipped": [{ "board_k": 0, "ref": "U1", "side": "bottom" }]
}
```

| field | rule |
|---|---|
| `v` | the number 1 |
| `run_uid` | 8 to 64 characters of letters, digits, `.`, `_`, `:` and `-`, starting with a letter or digit (the page mints a UUID) |
| `job.name` | text, 0 to 200 characters, no control character |
| `job.sha256` | 64 lower-case hexadecimal digits: the SHA-256 of the page's canonical job text (below) |
| `mode` | `air`, `pick_to_reject` or `production`, written exactly so |
| `settings.batch` | a whole number 1 to 12. Required: the server never defaults it |
| `settings.pause_each` | `true` or `false` |
| `settings.part_check` | `off` or `on`. The page always sends `off`. `on` is accepted by the shape and refused by the check (`part_check_unavailable`) until step 22 builds the check |
| `fiducials` | a **record** of what the board read found (below); the placements already carry the correction. All five fields are required. `dx`, `dy` in -1000..1000, `theta_deg` in -180..180, `datum_id` text or `null`. With `source: none`, `dx`, `dy` and `theta_deg` must be 0 |
| `placements` | 1 to 5000 objects, `idx` strictly increasing (the job's order), `board_k` 0 to 999, `ref` and `pkg` text of 1 to 64 characters, `side` `top` or `bottom`, `feeder` a whole number 1 to 80, `nozzle` 1 to 12, `x_mm` and `y_mm` in -10000..10000, `rot_deg` in -360..360. The same `ref` on the same `board_k` twice is refused |
| `batches` | at most as many lists as there are placements, each at most 12 whole numbers |
| `skipped` | optional (an extension, see Deviations): up to 5000 `{ board_k, ref, side }` for the parts the page left out |

A number must be a JSON number: not a string, not a boolean, not NaN or infinity. A missing field is never read as 0.
Under PowerShell a list of one placement parses as the element and an empty list as nothing; the reader takes the list
as the plan wrote it (`Get-RunField`), and `test_run_plan.ps1` has a one-placement plan to prove it.

### `x_mm`, `y_mm`: the top-camera machine point of the part centre

This is where the **top camera** has to be centred for the part's centre to be under it: the board origin plus the
part's board point, mirrored by the board flips, plus the panel offset of its copy, then corrected by the fiducial read
of that copy (`boardToMachine` with the `fidResult`). It is not a gantry position. `rot_deg` is the part's angle on the
machine, in (-180, 180]: its angle on the board mapped through the flips (`atan2(flipY sin, flipX cos)`), plus the
rotation `rigidFrom` found for its copy. That adds the theta the fiducial read says must be added. A board 1 degree off
gives every angle 1 degree more, and the part's point is the rotated and shifted one.

### What the page does (`buildRunPlan`)

- Starts from the job as the page holds it, board by board (the panel's copies, skipped ones left out) and in the job's
  order within each board: the order of the CSV.
- `pkg` is a guess only when the guess is unambiguous, because the server holds thickness per package **name** and a wrong
  name is worse than an unknown one (a part set down with another package's thickness). A name that is exactly one of
  `0201`, `0402`, `0603`, `0805`, `1206` is that size. KiCad's metric suffix (`1608Metric`) is not a size and is ignored, so
  `Resistor_SMD:R_0603_1608Metric` is `0603` and `R0402` is `0402`; `R_01005_0402Metric` (imperial 01005, which is not a
  0402) finds none and is passed as written. An IPC-7351 name (letters, four digits that are a **metric** body size, `X`, a
  height: `CAPC1608X55N`) is passed as written. A name that holds two different sizes (`R_0402_0603`) is passed as written
  rather than resolved by taking the first. Anything passed as written, cut to 64 characters, gets `package_thickness_unknown`
  from the server in production, whose fix text tells the operator to write the thickness under that name.
- A part on the bottom side is **left out** of `placements` and listed in `skipped`. This machine places on the top side
  only. A bottom-side part that does arrive in `placements` is `bottom_side_part`.
- **Batches** are formed greedily in that order: a batch ends at `settings.batch` placements, at a nozzle it already
  holds (a head carries one part per nozzle), or at the end of a board. The page never carries a part across a board; the
  server does not require that (see Deviations). Batch size 1 puts every placement in its own batch.
- `settings.part_check` is `off`, `pause_each` is true unless the operator turned it off, and `batch` is what the
  operator typed. Nothing is replaced by a default: a batch size that is not a whole number from 1 to 12 stops the page,
  and nothing is sent.
- The page builds a plan only when the job is whole: a board origin, a feeder and a nozzle on every top-side part, a
  package name, no duplicate names, a panel pitch where there are several copies, and a fiducial result that
  `fidProblems()` accepts. Otherwise it lists the reasons in Persian and **sends nothing**.
- `job.sha256` is the SHA-256 (computed in the page, in plain JavaScript, over the UTF-8 bytes) of the **canonical job
  text**: `JSON.stringify({ v, origin, flip: [flipX, flipY], panel: [cols, rows, pitch_x, pitch_y, skip], components })`
  where each component is `[ref, pkg, x, y, rot, side, skip, feeder, nozzle]`. It moves with every change to the job that
  changes a placement, and not with the `run_uid`.
- The card keeps one answer, and only while it is an answer about what the page would now send. The job, the fiducial read and the three
  options (mode, batch size, pause box) make up the key it was drawn for (`rplStateKey`); a change after the answer clears it and
  says so, so a pass beside a changed job cannot be read as a pass for the new one. The machine's own state is not part of the key: the
  answer carries its time and the server checks the machine again at every press.
- `fiducials` records the marks' midpoint shift (`dx`, `dy`), the rotation, the datum under which the marks were read, and
  whether one read served the panel (`panel`) or each board was read (`each`). For `each` it records the board with the
  largest shift. With no read it is `none`, all zero, datum empty.

## The arithmetic: `G = X - top_link - off_n`

`nozzle-calibration.json`, in the `nozzle_1` frame (`Get-CalibFrame`), holds `top_link` (nozzle 1's axis minus the top
camera's centre ray) and each nozzle's `offset_x_mm`, `offset_y_mm` (nozzle n minus nozzle 1; nozzle 1's are 0). A nozzle
tip is at `G + top_link + off_n`, so the gantry point that puts nozzle `n`'s tip over the top-camera point `X` is

```
G = X - top_link - off_n          (rounded to 3 decimals, a micrometre)
```

| move | `X` |
|---|---|
| pick | the feeder's taught top-camera point (`feeders.json`) |
| place | the plan's `x_mm`, `y_mm` |
| reject | the reject station (`cycle.json`, `reject`) |

Worked example, the base fixture of `scripts/test_run_plan.ps1` (`top_link` (12.5, -3.25); nozzle 4's offset (66.1, 0.15);
feeder 7 taught at (240, 40)): the pick for nozzle 4 is `G = (240 - 12.5 - 66.1, 40 + 3.25 - 0.15) = (161.4, 43.1)`. A
place point of (119.989, 134.876) is `G = (119.989 - 78.6, 134.876 + 3.1) = (41.389, 137.976)`.

**Soft limits** are the server's own, `X 20..660`, `Y 20..500` (`$cal.x_min_safe_mm` and the others), inclusive and compared
on the value **rounded to 3 decimals**, as `Start-GantryMoveTo` compares them. ⚠ They are a rule in this host only. No
controller and no drive enforces a travel limit, and a plan inside them is not a plan inside the machine's travel.

**The same arithmetic, shown (2026-11-11, S3).** `Get-RunGantryPoint` and `Test-RunInLimits` are also what the read-only nozzle coverage table
(`GET` and `POST /api/nozzle/coverage`, `docs/CYCLE-DATA.md` «The nozzle coverage table») calls for every fitted nozzle against every feeder and for every
part of a job, and `Get-RunCalibrationView` is the one reading of `nozzle-calibration.json` (the problem, the frame, `top_link`, each nozzle's offset with
`reference`, `measured` and `calibrated`) that `Test-RunPlanAgainst` and the table both use, so the check and the table cannot drift apart. The check's
refusals, their codes and their order are unchanged by that. The table is a prediction shown to a person: it adds no gate to this check. It also does not apply this check's `feeder_disabled` refusal: a feeder switched off in `feeders.json` is shown as such (`enabled: false`) and its cells are worked out as if it were on, because the table says where a nozzle would stand and this check says whether the feeder may be used. The route is refused while a run is running or pausing (`run_busy`) and served while it is paused.

**Depths** are the ones `docs/CYCLE-DATA.md` defines (millimetres below home, positive down, commanded not measured). The
pick depth is `Get-PickDepth`, the place depth `Get-PlaceDepthOnPlane`: the board surface is fitted **once for the whole
plan** (`Get-BoardPlane`) and each place is read on it (`Get-PlaceDepth` is now a wrapper over the same function for a
single target). The plan's `rot_deg` less the feeder's pocket angle, the shorter way round and in (-180, 180], is
`r_delta_deg`. R has no home and no report, so the cycle will turn it back by the same amount after each place.

## The route

`POST /api/run/check`, body: the plan as JSON (at most 4 MiB, UTF-8, a leading byte-order mark is dropped).

| answer | when |
|---|---|
| 200, `{ kind: "run_plan_check", ok, stopped, problems, warnings, summary }` | a body that is a plan object, **whether it passes or not**. A plan that fails is an answer (`ok: false`), never a refusal. `stopped` is always `false` in an answer the route sends |
| refusal `run_plan_body` | no body, a body over 4 MiB, a body that is not JSON, or JSON that is not an object. A JSON list is refused by its first character (`[`), because pwsh 7 unrolls a one-element list into the object and Windows PowerShell 5.1 does not: the same body gets the same answer on both |
| refusal `run_plan_unavailable` | `cycle.ps1` was not loaded (it belongs beside `webui-server.ps1`) |
| refusal `run_plan_failed` | the check threw; the exception is journalled and nothing was started |
| refusal `run_plan_stopped` | a STOP was carried out while the plan was being checked (below). Nothing was checked, there is no verdict, and the journal files it as `run_plan` |

The route **starts no run, writes no file, sends no datagram to a board and issues no motion**. It reads: the three data
files; the server's own variables; the head board's ping answer **as the tick last heard it** (it never pings: a stale or
missing answer is itself `head_unreachable`); and, through the gantry gate (`Get-GantryReadyProblem`), the axes' idle
state with two read-only `?IDLE(n)` queries to the ZMC, the same ones every motion gate makes (`Test-AxesIdle`).

**It does not call `Sync-Hardware-State`** (review of 2026-10-22). A sync can carry out the lost-ZMC stop (`Enter-SafeState`)
and clears the homing flag, which is a change of machine state that a check that "only reads" must not make. The state a
check reads is therefore what the tick (`Invoke-Supervision`, once a second while the machine is live) and `/api/status` last
left, up to a second old; a ZMC lost while armed is reported as `gantry_not_ready` by the check and handled by the tick, not by
the check. `homing_active` is read as the server holds it.

**STOP during a check.** The check runs on the server's one main thread, the same thread that carries out `RAPIDSTOP(2)` and
`WDOG=0`. The second stop door sends its board frames on its own thread whatever this thread is doing, but the rest of a stop
(the ZMC, the record) would wait for a long check. So the route hands the validator a stop poll (`Test-RunPlanStopPoll`:
`Test-StopRequested` reduced to one boolean, the question every long wait of the server asks). The validator asks it before it
reads anything, once for every 50 placements while the shape check reads them, once after the shape check, once for every 50
placements while it works through them, and once before the batches check: `3 + 2 * floor(N / 50)` asks for a plan that passes
(`Get-RunPlanLimits().poll_every`), and from H1 (2026-11-12) one more for every 50 feeders of the «two feeders on one spot» comparison
(`floor((F - 1) / 50)` for the F taught feeders of the plan in the frame in force: none up to 50 feeders, one for 80). `$script:busyWhat` names the check meanwhile (`checking a run plan (nothing moves)`, restored
in a `finally`, a throw included), so a request refused while the check runs says what holds the thread, and `Test-StopRequested`
serves a STOP at once, answers the other waiting requests as busy and a status poll with the state. A STOP that was carried out
ends the check with `stopped: true`, the route refuses with `run_plan_stopped`, and no verdict is sent. A poll that throws is
not a stop (the failure is journalled and the check goes on: it reads and writes nothing). **What a poll cannot interrupt:** the
JSON parse of the body, a file read, and a ZMC call, which takes up to 1000 ms when the ZMC does not answer (the gantry gate asks
two). The page's STOP and Disarm also abort the page's own wait through `serverFetch` (the page then says the check was cut and
that nothing moved); that does not end the server's side, the stop poll does. The page keeps at most one check in flight.

### The answer

```
{ kind: "run_plan_check", ok: <no problem>, stopped: false,
  problems: [ { code, args: { ... } } ], warnings: [ { code, args } ],
  summary: { mode, placements, batches, boards, nozzles[], feeders[], skipped, bottom_side,
             top_link{x_mm,y_mm}, ref_nozzle, offsets[{nozzle,x_mm,y_mm,measured,reference}],
             reject{x_mm,y_mm,drop_depth_mm}, reject_gantry[{nozzle,x_mm,y_mm}],
             limits{x_min,x_max,y_min,y_max}, z_max_mm, datum_id,
             positions[ { idx, ref, board_k, nozzle, feeder, pick_x, pick_y, place_x, place_y,
                          pick_depth_mm, place_depth_mm, r_delta_deg } ],
             positions_total, positions_shown, omitted{ code: n } } }
```

A position the check could not work out is `null`, never 0. The answer carries at most **25 findings of one code** (the rest
are counted in `summary.omitted`) and at most **500 positions** (`positions_shown` says how many; `positions_total` how many
there are). The page only draws what the server computed. (An answer a STOP ended has `stopped: true`, no finding and an empty
summary; the route never sends it, it refuses with `run_plan_stopped` instead.)

## Modes

| mode | goes to | what applies |
|---|---|---|
| `air` | pick point, then place point, no part (the first run on a machine) | the machine, nozzles, calibration, taught feeders, soft limits of pick and place, batches. A depth that cannot be worked out is a **warning** (`air_depth_unknown`): the nozzle does not go down there |
| `pick_to_reject` | pick point, then the reject station | the above, with the reject station and the feeders' kind and pick depth |
| `production` | pick point, then place point | everything: also the board surface, the touched area, the package thickness |

The page offers `air` first so the first run is the one without a part.

## Findings

Every code is stable. The server text is English; the page's `RUN_FA` table is keyed by code and holds the Persian
«what failed» and «what clears it» for each of the 45 codes, and `scripts/test_run_page.mjs` fails when a code of
`Get-RunPlanCodes` has no entry, when an entry names a `{token}` the server does not send as that code's argument, or when an entry
is not a full Persian sentence. `scripts/test_run_plan.ps1` has one fixture per code in which that code alone fails.

### Problems (they block a run)

| code | args | raised when |
|---|---|---|
| `plan_invalid` | `why` | the shape check failed. Nothing else is checked |
| `run_active` | | a run is active (`Test-RunActive`: a `Start-Run` started one and it is not over; only `POST /api/run/start` calls it) |
| `homing_active` | | a homing cycle is running |
| `gantry_not_ready` | `why`, `gate` | a STOP pending or holding the machine, or the gantry gate (not armed, ZMC not connected, drives not enabled, no datum, axes moving, a move still being judged), or an off-target arrival not cleared |
| `head_unreachable` | `why` | the head board's port is not bound, or the tick has not heard its ping within 5 s |
| `head_rebooted` | | `head_needs_reset`: the head restarted and its Z state is unknown |
| `gantry_board_restarted` | `at` | (pick modes) the gantry board (feeders, vacuum pump) announced itself again after this session's init of it, so the parameter set its handshake pushes is gone. Not in `air`: nothing is sent to that board |
| `gantry_board_silent` | `age_ms` | (pick modes) the gantry board's position stream, heard earlier this session, has been quiet for over a second. **A new blocking decision of this review** (the step-9 chip only showed it); it is what the server HEARD, not an acknowledgement, and a board never heard this session is not flagged. Whether it should block is hamed's to confirm (docs/SAFETY-RESIDUALS.md, 2026-10-22) |
| `nozzle_not_fitted` | `nozzle` | the nozzle is above the fitted count or has no letter |
| `nozzle_unhomed` | `nozzle` | Z is not homed, or this nozzle is in `z_unhomed` |
| `calib_unreadable` | `why` | `nozzle-calibration.json` is missing or unreadable |
| `calib_frame` | `frame` | the calibration is not in the `nozzle_1` frame |
| `top_link_missing` | | the calibration has no `top_link` (the repository copy has none; the C6 card measures it) |
| `offset_missing` | `nozzle` | a plan nozzle has no offset in the calibration |
| `nozzle_tip_unknown` | `nozzle`, `ref_nozzle` | a nozzle other than the reference has no tip delta |
| `cycle_unreadable` | `why` | `cycle.json` is unreadable |
| `feeders_unreadable` | `why` | `feeders.json` is unreadable |
| `feeder_not_taught` | `feeder` | the feeder has no taught place: **one rule** (H1, 2026-11-12, `Test-FeederTaught`): `x_mm` AND `y_mm` both finite numbers, nothing else (`xy_source` is not part of it). Half a position (an X and no Y, or a Y and no X) is not a position and is named by this code, never used; it is **never refused on load** (a file with a half record still reads, the half is kept as it was written) |
| `feeder_disabled` | `feeder` | the feeder is switched off |
| `feeder_kind_unknown` | `feeder` | (pick modes) the feeder's kind is not `pneumatic` |
| `feeder_depth_unknown` | `feeder` | (pick modes) no pick depth can be worked out |
| `board_not_touched` | `reason`, `used`, `untipped`, `why` | (production) the board surface cannot be fitted: too few usable touch points, or collinear |
| `place_outside_touched_area` | `idx`, `ref`, `why` | (production) the place is farther than the margin from the touched area |
| `package_thickness_unknown` | `pkg`, `ref` | (production) the package has no thickness |
| `depth_over_max` | `where`, `feeder` or `idx`, `ref`, `nozzle`, `why` | a pick, place or reject depth is deeper than `z_max_down_mm`. For the reject drop (the depth does not say which nozzle it is referred to) the check refuses if **either** reading goes past the limit: as taught, or plus a nozzle's tip delta that makes it deeper (`reject|n`, `nozzle` and `why` naming the delta) |
| `depth_not_below_home` | the same | a depth is not below home |
| `target_outside_limits` | `where`, `feeder` or `idx`, `ref`, `nozzle`, `x_mm`, `y_mm` | a gantry point (pick, place or reject) is outside the soft limits |
| `nozzle_cannot_reach_feeder` | `feeder`, `nozzle`, `on` | a placement names a nozzle and a feeder the owner declared physically unreachable (`Get-DeclaredReach`: nozzle 8 on feeders 1-6 and 41-46, nozzle 1 on 34-40 and 74-80, declared 2026-10-28; the check is handed the list in `facts.declared_reach` and stops with an exception if it has none). One finding per feeder and nozzle pair, in every mode, whatever the feeder file or the calibration say, and raised **as well as** `target_outside_limits` when the arithmetic also refuses the pair. A bottom-side part is not picked, so its pair is not judged (`bottom_side_part` only). A planning refusal, not a safety function |
| `reject_not_taught` | `missing` (`station`, `drop_depth`) | (pick_to_reject, or the part check on) the reject station or its drop depth is missing |
| `batch_invalid` | `batch`, `why` | a batch is empty or too big, repeats a nozzle, names a placement not in the plan, a placement is in two batches or none, or the order is not the placements' |
| `bottom_side_part` | `idx`, `ref`, `board_k` | a placement is on the bottom side |
| `part_check_unavailable` | | `settings.part_check` is `on`: the part check is not built (step 22) |

### Warnings (they never block)

| code | args | raised when |
|---|---|---|
| `offsets_factory` | `nozzles`, `count` | a nozzle has an offset that was not measured (`calibrated` false). The **reference nozzle** is never listed: nozzle 1 in the `nozzle_1` frame, whose offset is exactly 0, 0 by definition (see below). A nozzle 1 whose stored offset is anything else is not the reference and is listed like any other |
| `k_r_assumed` | `steps_per_deg` | R turns somewhere (not in `pick_to_reject`): the 17.778 steps per degree is the factory figure, not measured |
| `z_timing_assumed` | `base_ms`, `ms_per_mm` | the Z timing model is the assumed one |
| `r_timing_assumed` | `base_ms`, `ms_per_deg` | (R turns) the R timing is the assumed one |
| `tape_settle_assumed` | `feeders`, `count` | (pick modes) a feeder's tape settle time is assumed |
| `interval_legacy` | `feeders`, `count` | (pick modes) a feeder's interval is the legacy figure |
| `pump_not_commanded` | | (pick modes) the cycle never switches the pump; the pump's state contradicts itself between two vendor buttons |
| `fiducial_old_datum` | `fiducial_datum`, `datum`, `stale_why` | the marks were read in another frame than the one in force (P1: `Get-DatumFrameVerdict`, the one comparison; `stale_why` is why: `other_frame_changed`, `other_event` or `other_source`). A fiducial stores no `datum_source`, so it is judged by its id ALONE: a stable `sh-` id compares equal across Resets and is not flagged (two Resets from the home switches with the same homing setup are one frame); a legacy random id (marks read before P1) has no source to say it came from the home switches, so it is `other_source` and IS flagged until the marks are read again. The «unsigned» exception (same frame, not flagged) applies only to a record that carries `datum_source` `switch_home`, i.e. a feeder or the reject station taught under the home switches (the board's touch points store no source either, so a legacy touch point is counted like a fiducial) |
| `no_fiducials` | | no board read: the placements are the nominal ones |
| `part_check_off` | | (production) the part check is off |
| `taught_old_datum` | `what` (`feeder`, `reject`, `board`), `feeders`?, `count`, `stale_why` | a record was taught in another frame than the one in force (P1: the shared `Get-DatumFrameVerdict`; `stale_why` lists the reasons, `other_frame_changed` = the homing setup changed, `other_event` = another mark or hand-pushed corner, `other_source` = another kind of datum, or none recorded). A Reset from the home switches with the same setup is the same frame and is not flagged; a legacy home-switch record (a random id from before P1) is the same frame and is not flagged, only called «unsigned» in the Feeders card. Shown, not refused |
| `feeder_spot_shared` | `feeders`, `count`, `pairs`, `closest_mm`, `tol_mm` | (H1, 2026-11-12) two or more TAUGHT feeders the plan uses stand on ONE spot: within `tol_mm` (`Get-RunSpotTolMm`, 1 mm, inclusive) of each other, in the frame in force. One pocket under two numbers, or two feeders on one tape. A **warning only**: it blocks nothing, writes nothing and moves nothing, and it is one finding for the whole plan. Only feeders the plan uses are compared, only those with both numbers (a half record is `feeder_not_taught`, not a neighbour), and only those taught in the frame in force (`Get-RunSpotComparable` then `Get-RunSpotNear`, the two halves of `Get-RunSpotHeldBy`, through `Get-DatumFrameVerdict`, the one comparison, asked once per feeder: a point of another frame is `taught_old_datum`, and is **neither a neighbour nor a feeder a neighbour is looked up for**; with no datum in force nothing is comparable). The 1 mm is a constant of this software, **never a measurement** and not a config key; it is held equal to the page's `FBK_SPOT_TOL_MM` by `scripts/fixtures/feeder_spot_cases.json` (`scripts/test_feeder_spot_parity.ps1`, `scripts/test_feeder_spot_page.mjs`). Not a safety function: two feeders may be one pocket and the nozzle will still go where each says |
| `air_depth_unknown` | `where`, `feeders`? or `reason`, `count` | (air) a pick or place depth cannot be worked out |
| `thickness_nominal` | `packages`, `count` | (production) a package's thickness is the nominal one, not measured |

**The reference nozzle (2026-11-11).** In the `nozzle_1` frame every other nozzle's offset is its axis less nozzle 1's, so nozzle 1's own X/Y offset
is 0, 0 **by definition**: nothing is measured for it, it is what the others are measured against. The summary's `offsets` list carries it as
`reference: true` (the page's word for it is «نازل مرجع X/Y»), and `measured: true` for it as well, so a reader of `measured` alone is unchanged; for every other
nozzle `reference` is false and `measured` is its `calibrated` flag, as before. The rule is `Test-NozzleXyReference`: nozzle 1, the `nozzle_1`
frame, and both stored offsets **exactly** 0. A hand-edited nozzle 1 offset that is not 0, 0 contradicts its own frame, is **not** called the
reference, is used as written, and falls back to the flag. In the old top-camera frame the plan is refused (`calib_frame`) and no offset is listed.
This is a different fact from `calibrated`, which also stands for the bottom-camera **focus** having been measured and is left as it was. It measures
nothing: `top_link`, the one number nozzle 1's place on the board rests on, is a free-text imprint with no measured flag, and the plan's place stays a
prediction from the file. ⚠ The run-plan page (`rplRender`) draws positions and facts and **does not render `summary.offsets` at all**, so `reference` is
carried by the server's answer and read by no page code yet; the reference wording on the page is in the calibration table, the board-touch table, the
reach table and the tip preview, not in the plan's table.

## Limits

`Get-RunPlanLimits`: 5000 placements, 5000 skipped, 12 per batch, a 4 MiB body, 25 findings per code, 500 positions in the
answer, 200 characters for the job name, 64 for other text, and 50 placements between two asks of the stop poll.

Measured (pwsh 7 on Linux in the build sandbox, under load; `test_run_plan.ps1` sections 14 and 16 print them as `info:` lines):
1500 placements: JSON parse 8 to 12 ms, shape check about 1.1 to 1.5 s, the whole check about 2.1 s, 63 polls, the longest gap
between two polls 179 ms. 5000 placements, the largest plan accepted: JSON parse 28 ms, shape check 3.9 to 5.4 s, the whole check
about 6.5 s, 203 polls, the longest gap 281 ms. Before the shape check polled (the first build), the longest gap for 5000
placements was 3.4 s, the shape check itself. So a STOP waits for the work between two polls (tens to a few hundred milliseconds
here) plus whatever it cannot interrupt, never for the whole check. The «two feeders on one spot» comparison (H1, 2026-11-12; `feeder_spot_shared`)
is counted by feeders, not by pairs: the first build asked the frame verdict for **every pair** and took **929 ms for 80 feeders** (6400 verdicts) on the
main thread, where a STOP waits; it now asks once per feeder (165 verdicts for a whole plan of 80 well-spaced feeders, bounded below 400 by a test) and takes
about 40 to 60 ms, 95 to 140 ms when all 80 stand on one spot, with a stop poll every 50 feeders. **Windows PowerShell 5.1, the machine PC's shell, is
unmeasured**; it is generally slower than pwsh 7 at this kind of loop, so these figures are a floor, not a promise. Not verified: Windows PowerShell 5.1's `ConvertFrom-Json` is believed to refuse
a text over about 2 MB (its serializer's own limit); a plan within the limits above is well under that, and a larger body would be
refused as `run_plan_body` ("the body is not JSON"), not misread.

## Tests

- `pwsh scripts/test_run_plan.ps1`: one fixture per problem code in which that code alone fails; one per warning; a complete
  plan that passes; every computed position against a hand-checked `G = X - top_link - off_n`; the soft limits at their
  edges and on the rounded value, at both ends of both axes, for a pick, a place and a reject, for two nozzles (96 cases:
  exactly on the limit and 0.4 um over are accepted, 0.6 um and 5 mm over are refused); the one-placement and two-placement
  plans; the route (nothing sent, nothing written, no `Sync-Hardware-State` or stop in its text, a ZMC lost while armed leaving
  the machine as it was, refusals by name, `busyWhat` named and restored, a STOP served at a poll giving `run_plan_stopped`); the
  stop poll (what counts as a stop, the poll counts for 6, 1500 and 5000 placements, a STOP at the first, a middle and the last
  poll); that the check never pings the head board; the whole file under the `fa-IR` culture; a plan of 1500 placements; and
  section 15, the plan the page builds, read through the server's own parser and validator.
- `node scripts/test_run_page.mjs`: `RUN_FA` against the code lists of `cycle.ps1`; the SHA-256 against known vectors and
  against node's own for every length 0 to 200; `buildRunPlan` (CSV order, a 1 degree board giving a 1 degree angle change
  and the rotated XY, batch 1, the flips, bottom-side parts left out and listed); the fixture
  `scripts/fixtures/run_plan_page.json` against what the page builds (`--write-fixture` rewrites it after a change of the
  plan, and the diff is reviewed); the package-name rule; the card (one POST per press, nothing at boot, every answer kind,
  escaping, STOP and `run_plan_stopped`, a stale answer cleared when the job or an option changes).
- The fixture is the contract between the two languages: the node test fails if the file is not what the page builds, and
  the PowerShell test fails if the file is not a plan the server accepts and checks.
- `scripts/lib/load_server.ps1` is the loader both new PowerShell tests share. The tests that extract `webui-server.ps1`
  keep working unchanged.

## The executor (plan step 18)

`cycle.ps1`, below the `# === RUN EXECUTOR BEGIN` marker. A run is `Start-Run` (checks the plan again with the executor's facts,
the preflight, writes `run-plan.json` and `run-state.json` atomically, sets `$machineState.run`, sends NOTHING) and then `Step-Run`,
which `Invoke-MachineTick` calls at its end, after the arrival read-back and the supervision, and which runs ops until one is
waiting, 5 ms of the tick have passed or 8 ops have run. It never sleeps and never waits on an axis: every wait is a deadline
(the gantry's arrival read-back, a Z move's busy window, an R turn's busy window) asked again on the next tick. **Modes `air` (step 18),
`pick_to_reject` (step 20) and `production` (step 21) are built**; a mode this build does not run is still refused by `Start-Run` with `run_mode_unavailable`
(the plan's schema knows no mode outside the three, so the refusal is reached only by a test that narrows `Get-RunModesBuilt`).

⚠ Residuals, as above, and they are the point of the first run: the E-stop is single-channel and needs a person; no EDM; no guard
interlock; no controller or drive enforces a travel limit; racking is undetected; the vendor boards acknowledge nothing, so a Z height
and an R angle are beliefs and `cycle.place` means the commands were sent; the effect of `106r` on a Z lift is unproven, so a stopped
run may leave a nozzle down. **The first real run happens only with hamed present and a hand on the E-stop.**

### The air ops of a placement

| op | what it does |
|---|---|
| `move` (pick), `wait_gantry` | `Start-GantryMoveTo` to `G = X - top_link - off_n` of the feeder's pick point, then the tick's arrival read-back |
| `z_down`, `wait_z`, `z_up`, `wait_z` | `Move-NozzleZ` to the pick depth less the bite less `hover_mm` (so the tip stops at hover above where it would pick), the model's busy window, back to 0, the window again. Skipped when no air is left under hover (`air_no_clearance`, a warning) or the depth is unknown (`air_depth_unknown`) |
| `boundary` | a pause is honoured here (the head is over the feeder, every nozzle up) |
| `r_turn` | `Move-NozzleR` by the part's angle from the pocket's (17.778 steps per degree, assumed), as the move to the place point starts |
| `move` (place), `wait_gantry` | to the place point; the op also waits for the R window |
| `z_down`, `wait_z`, `z_up`, `wait_z` | to the place depth less the press less hover, and back |
| `r_back`, `record`, `boundary` | the R turn undone (net R zero: R has no home and reports nothing), the placement counted (`cycle.place`), and a pause honoured (`pause_each` or a request; none after the last placement) |

A placement is 15 ops, 17 with an R turn. Every position and depth is a row of the check's own answer (`keep_all_positions`): the
executor computes none a second time. **No vacuum is switched, no feeder is stroked, the pump is not touched, no blow is sent**, and
the cycle never sends `10185q`, `10186k`, `10187q`, `101r`, `10188k` or `1025q`, nor `102w`. Every frame and every ZMC command is a
server primitive's (`Start-GantryMoveTo`, `Move-NozzleZ`, `Move-NozzleR`), with its own gates.

### The pick_to_reject ops of a placement (plan step 20)

`pick_to_reject` is the first mode that touches a feeder, a vacuum valve and a part. The head goes to the feeder, takes a part, carries
it to the reject station (抛料位置) and lets it go there: it tests the whole pick half of the cycle, with no part ever going on a board. One nozzle
at a time (a batch of 4 is four such placements one after the other, and at most one nozzle holds a part at any moment). R is not turned and
no place point is visited. The ops, in order (`New-RunPickBatchOps`):

| op | what it does |
|---|---|
| `feed` (`advance: before_pick`, the default) | `Add-CycleFeederStroke`: the feeder's stroke (the server's own `01<n>k`, `01<n>q`, `01<n>k`, queued by `Add-FeederStroke`; the first frame leaves at once, the other two are the feeder worker's), asked for as the gantry LEAVES for the feeder, with every nozzle believed up |
| `move` (pick), `wait_gantry` | to the feeder's pick point for this nozzle (`G = X - top_link - off_n`), and the arrival read-back. The stroke falls while the gantry travels |
| `waitfeed` | until `Test-FeederAtRest` says the feeder has been at rest for `tape_settle_ms`, **measured from the moment the stroke's last frame left this PC** (the feeder worker's `restAt`), never a computed time. Bounded: the stroke's own two gaps plus `feeder_grace_ms` (2 s) after it was asked for, then the fault `feeder_not_at_rest` with the nozzle still up |
| `vacuum_on` | `Set-NozzleVacuum n $true`, **before the Z move and with no settle** (the vendor opens a vacuum and moves Z at once: `docs/udp-protocol.md` section 10.35). The nozzle is registered as holding BEFORE the frame leaves, so a STOP between the two cannot lose the part |
| `z_down`, `wait_z`, `dwell`, `z_up`, `wait_z` | to the pick depth (the validator's: the feeder's depth plus the nozzle's tip delta plus the pick bite), the pick dwell (`dwell.pick_ms`, 0 as the vendor has it, so no op), and up. A `z_down` waits (at most `feeder_queue_wait_ms`, 3 s, then `feeder_not_at_rest`) while any stroke is still queued |
| `hold` | the placement is `held`: a BELIEF (the vacuum was told to open and has not been told to close; nothing senses a part) |
| `boundary` | a pause is honoured here: every nozzle up, a part held, the vacuum left open through the pause |
| `move` (reject) | the gantry is told to leave for the reject station for this nozzle (`R - top_link - off_n`) |
| `feed` (`advance: after_pick`) | the stroke, asked for right after the move to the reject station was issued (step 20 review: it used to come before the boundary, with the head still stopped over the feeder), with the nozzle up and a part held, so the tape advances behind a head that has been told to go. **Margin, not clearance:** the overlap rule's gate (every nozzle up) is what holds, no distance between the nozzle and the pocket is measured, and the first milliseconds of the move are still over the feeder. Open item in `docs/SAFETY-RESIDUALS.md` (2026-10-22, step 20 review) |
| `wait_gantry` | the arrival read-back at the reject station |
| `z_down`, `wait_z` | to the drop depth **as taught** (the nozzle's tip delta is not added: the validator refuses a drop whose depth, with or without the delta, exceeds `z_max`) |
| `vacuum_off`, [`blow_on`, `wait_blow`, `blow_off`] | the part is let go (`Set-NozzleVacuum n $false`, held back while a STOP is pending, below); a blow pair ONLY when `cycle.json` has `blow.enabled` (the server refuses to read that as true until the blow valve's polarity is proven, so nothing can switch it on today), in the vendor's order |
| `z_up`, `wait_z` | up (waits for an open blow's close) |
| `record`, `boundary` | the placement is counted (`cycle.place`, `picked: true`, `outcome: test_reject`) and a pause is honoured; `record` faults (`step_exception`) if the nozzle still holds a part |

**The overlap rule (production-cycle plan step 3) at run time.** A feeder stroke and a nozzle inside a feeder must never coincide, and the
run holds both halves of it: (1) `Add-CycleFeederStroke` refuses to ask for a stroke while ANY nozzle is believed down (the model's `ClearMm`
of 10 mm, the same as `z_travel_clear_mm`; the fault `feeder_nozzle_down`, nothing sent); (2) a `z_down` waits while a stroke is queued and
the server's own `Move-NozzleZ` refuses a Z down under one; (3) `waitfeed` holds every descent back until the feeder has been at rest for
its settle time. A batch's preflight, which runs before the batch's first op as well as between batches, refuses a nozzle that is not up
(`nozzle_not_up`), a stroke still queued (`feeder_busy`) and a gantry board that restarted (`gantry_board_restarted`), all before any
`feed` op. A stroke is not asked for if this PC has no live port on the gantry board's subnet (`gantry_unreachable`: a datagram to a
subnet with no live port is lost without an error). The simulator watches the PHYSICAL state for it, not the server's belief: a stroke
started while a nozzle was inside the feeder, a nozzle that went into a stroking feeder, and a descent before the settle has run out.

**A STOP.** A STOP leaves the vacuum as it was told to be: the stop core closes no vacuum valve, so a nozzle that holds a part keeps holding
it, and the status, the checkpoint and `run.end` NAME the held nozzles (`held`); the page says so in words. The executor adds one thing: a
`vacuum_off` is held back (nothing sent) while a STOP is pending, so a part is not let go between the door accepting the stop and the tick
carrying it out (found by the sweep: it dropped a held part at the reject station). The server's own `Send-VacuumFrame` refuses an OPEN under a
stop and lets a CLOSE go, which is why this is the executor's decision. A stop mid-stroke leaves the feeder at rest: the stop core sends the
rest frame `01<n>k` to every feeder with queued frames and halts the worker (the vendor's `k` is the rest state for now, hamed 2026-10-21), and
`restAt` is not set for a cut stroke. A stop mid-blow closes the pair (the stop core's own blow closing). The stop core does not update the
`valves` belief of a closed blow (it was so before this step; recorded in `docs/SAFETY-RESIDUALS.md`).

**Start checks** are the plan check's, now in force for this mode (`reject_not_taught`, `feeder_depth_unknown`, `feeder_kind_unknown`,
`gantry_board_restarted`, `gantry_board_silent`, ...), plus the warning `pump_not_commanded` that `Test-RunPlan` already raises: **the pump is
never switched by the cycle** (the operator starts it before the run; the vendor's own two buttons send `10188q` and `10188k` for the same thing, so its polarity
is unproven), and **no blow is sent by default**. The run's own warning `advance_after_pick` is raised when a feeder of the plan advances
after its pick: the run does not stroke it before its first pick, so the first part is the one the tape already presents, which nothing sees.

**A pick start does not go ahead over a part the machine may still hold** (step 20 review; the refusal `nozzle_holds_part`, nothing sent, no file
and no run touched). A STOP closes no vacuum, so a run a STOP ended (or a restart interrupted, or an operator abandoned while paused) can leave a part on
a nozzle with its vacuum open, and a new run would press that part into a feeder pocket or let it go where it does not expect it. `Start-Run` asks
`Get-RunPickStartView` for three lists, from the previous run's `held` list, the plan's nozzles and **the server's belief of each valve**
(`$machineState.valves`, which `Send-VacuumFrame` moves when a frame left this PC): `held_open` (a nozzle the previous run held whose vacuum is still believed
open), `plan_open` (a nozzle of this plan whose vacuum is believed open that the previous run does not name: opened by hand, or left open) and `released`
(a nozzle the previous run held whose vacuum has been closed since). A non-empty `held_open` or `plan_open` refuses the start; the words name the
nozzles, the previous run and why (a STOP closes no vacuum). **The two ways out are the two ways to close the vacuum:** the page's vacuum buttons (the
per-nozzle valve, or all vacuums off) and a head reset (`Invoke-HeadInit` sends `00<n>q` to every nozzle, and its belief now follows each frame that
left, as `Send-VacuumFrame`'s does: before the review a paused run was resumable over a part that a head reset had let go). Either way the part is let go
where the head stood, so a start that goes ahead over a `released` nozzle carries the warning `previous_run_held` (`args: nozzles, run_uid`) and the page
says to look at the machine. **A restart carries the belief:** `Initialize-RunState` believes the vacuum of each nozzle the checkpoint names as held
OPEN again (in memory; nothing is sent or read), because the head board keeps its outputs when this PC restarts and the server's own belief starts at
'closed'. An AIR start is not refused (it sends no vacuum frame), and it replaces the previous run's held record; the valve belief it leaves behind still
stops a pick start over the same nozzle (`plan_open`). A vacuum open on a nozzle the plan does not use is not this plan's concern.

**The end of a run.** A pick-mode run that COMPLETES switches the lower camera lamp off (`Set-Lamp 'lower' $false`, `10190k` to the gantry board;
`Set-RunLowerLampOff`, the only caller of `Set-Lamp`, called only from `Complete-Run`); `run.end` says `lamp_off: sent`, `refused` or `skipped_stop`. An OFF is never
refused by the STOP gate itself, so the executor asks the gate first (step 20 review): a STOP the second door has accepted and the tick has not yet carried out
(the run completed in that same step) means the OFF would follow the stop's own frames, so nothing is sent and `lamp_off` is `skipped_stop` (the lamp stays as it
was, on). A refusal (no live port on the gantry board's subnet, or the datagram did not leave) is `refused` and does not fail the run (a lamp is not a safety device),
a stopped run sends nothing after its stop, and an air run sends no gantry-board frame at all. `lamp_off` is in the `run.end` event only: the checkpoint and the status do not carry it. A run that completes has dropped every part, so it ends with no nozzle holding one.

**What is a belief, in this mode.** A vacuum is a command; `held` means the vacuum was told to open and has not been told to close (and with
no pump command there may be no vacuum at all). A feeder ADVANCED is a belief; the one fact is the moment the stroke's last frame left this PC.
A Z height is a belief, and the drop depth is the depth as taught, not a measured one. The status labels these (`beliefs.vacuum:
commanded`, `beliefs.feeders: commanded`; an air run keeps `not_switched` / `not_stroked`).

⚠ Residuals, unchanged and the point of the first pick run: the E-stop is single-channel and needs a person (and it is the only stop known to
reach all three controllers); no external device monitoring (EDM); no guard interlock; no controller or drive enforces a travel limit; racking
(Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a feeder stroke, a vacuum, a held part and a Z height are beliefs; and the
effect of `106r` on a Z lift is unproven, so a stopped run may leave a nozzle down, over a feeder, holding a part. **The first real pick run
happens only with hamed present and a hand on the E-stop, with the pump started by him.**

### The production ops of a placement (plan step 21)

`production` is `pick_to_reject`'s pick half (the same ops, up to and including its `boundary`) followed by the **board** instead of the
reject station (`New-RunPickBatchOps`, the `$production` branch). One nozzle at a time, as in step 20. After the pick's boundary:

| op | what it does |
|---|---|
| `r_turn` (only when the part's angle differs from the pocket's) | `Move-NozzleR` by `r_delta_deg` (17.778 steps per degree, assumed), as the move to the place point starts |
| `move` (place), `wait_gantry` | to `T - top_link - off_n` (`T` the placement's machine point, nozzle-1 frame; the check's `place_x`/`place_y`), the arrival read-back, and R's busy window. An `after_pick` feeder is stroked once the gantry has been told to leave, as in `pick_to_reject`. **The nozzle's held entry goes to `at: to_place` and the checkpoint is written BEFORE the move leaves, and to `at: place` (again checkpointed first) when the arrival read-back has seen the carriage there, before the nozzle is sent down** (plan step 21 review: a part let go after the carriage was sent to the pad, with no Z frame yet, may lie on the pad, and a recovery must not pick a second part for it) |
| `z_down`, `wait_z` | to the place depth (the check's `place_depth_mm`: the board plane at `T`, less the package thickness, plus `place_press_mm` and the nozzle's tip delta). **The held entry is marked `at: place` and the checkpoint written before the frame leaves** (a no-op after the arrival marker, kept for a path with no read-back). A write that fails sends nothing: the entry is put back, the run faults `checkpoint_not_written` |
| `vacuum_off` | `Set-NozzleVacuum n $false` (`00<n>q`), held back while a STOP is pending. The checkpoint says `releasing` for the placement **before** the frame leaves (a checkpoint that cannot be written sends no frame: the ledger goes back to `held` and the run faults `checkpoint_not_written`) and `placed` once it has; the placement is counted and `cycle.place` is written in the same step (`Complete-RunPlace`). There is no `record` op in this mode |
| `blow_on`, `wait_blow`, `blow_off` | only when `blow.enabled`, which the server refuses to read as true until the blow valve's polarity is proven: not reachable today |
| `dwell` (`dwell.place_ms`, 0 as the vendor has it: no op then), `z_up`, `wait_z` | up |
| `r_back`, `boundary` | R turned back (net R zero), then `pause_each` / a pause request is honoured (none after the last placement) |

A placement is 19 ops, 21 with an R turn. **The part check is off** (it is step 22's): the plan's `part_check: on` is still refused
(`part_check_unavailable`), a production run's placements are recorded `placed_unchecked`, and the status, the journal and the record say
"unchecked" and never "placed" without it. Nothing on this machine senses a vacuum, a part or its angle, so **`placed` means the vacuum was told to
close at the place depth**, not that a part is on the board. The vendor puts no settle between opening a vacuum and moving Z, and none between closing
it and lifting; both dwells are 0 and stay the vendor's.

**The start checks of a production run are the plan check's, live:** the board has been touched (`board_not_touched`: at least three touch points
with a known tip, not on one line), every target is inside the touched area (`place_outside_touched_area`), the package thickness of every part is
known (`package_thickness_unknown`; a `nominal` one is only a warning, `thickness_nominal`), the depth is below home and not past `z_max`
(`depth_not_below_home`, `depth_over_max`) and every gantry point is inside the soft limits (`target_outside_limits`). **A production start does not
need the reject station** (a plan with the part check off has no use for it); a stop **recovery** that finds a part still held does
(`held_no_reject`, below). A production start is also refused over a part the machine may still hold (`nozzle_holds_part`), exactly like
`pick_to_reject`. **The pump is never switched by the cycle and no blow is sent by default.**

⚠ Residuals, unchanged and the point of the first production run: the E-stop is single-channel and needs a person; no external device monitoring
(EDM); no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the vendor boards acknowledge
nothing, so a Z height, an R angle, a vacuum and a part on the board are beliefs; and the effect of `106r` on a Z lift is unproven, so a stopped run
may leave a nozzle down on the board with a part on it. **The first real production run happens only with hamed present and a hand on the E-stop,
with the pump started by him.**

### The preflight and the watch

The preflight runs at the start, at a resume and before each batch (`Get-RunPreflightProblem`): armed, drives enabled, a datum, no STOP
pending or holding, the head board not restarted and heard in the last 5 s (the tick's ping, never a ping of its own), every plan
nozzle homed, believed up and past its busy window, the ZMC answering, no gantry move awaited or off target and both axes idle, and the
gantry board's position stream not silent. Before every op the watch (`Get-RunWatchProblem`, memory only) looks for what a run must
not lose behind its back: a flag a stop clears, a datum of another frame **or any new datum taken since the execution began** (P1: the frame's id survives a Reset, but a Reset during a run is a new origin under the machine, so the watch also compares `datum_event_id`, which is stricter than before, when two home-switch datums passed; a run restored from `run-state.json` has no event and is judged by the frame alone; a stopped run taken up again starts a new execution, so after a stop and a Reset it continues if the frame is the same, as before), a head board that restarted, a stream gone silent, a limit
token the GANTRY board reported since the run started (`x+ x- y+ y-`; a head board's word of the same name is not counted), a move
judged off target, and **an R turn the run did not make** (`r_changed`).

R is open loop: it has no home and reports nothing, and the run works in RELATIVE steps on the assumption that a plan nozzle stands
where it stood at the start, plus what the run turned and has not yet turned back (`r_open`). The server counts every R step it sends
(`$machineState.r_steps`, kept by `Move-NozzleR`, which every R route goes through); the run reads that count for each plan nozzle at
its start (`r_base`) and stops with `r_changed` if the count is ever not `r_base + r_open`. A nozzle outside the plan is not the run's
business. Each `r_turn` / `r_back` op also passes the same gate as the manual R routes (`Get-NozzleRGate`: armed, the head board
reachable, no STOP, nozzle fitted) before it sends, so a head board that stopped answering since the preflight is sent no R frame and
no turn is recorded.

**Nothing is forgiven at a resume.** The baseline of the limit count (`limit0`) is the figure read at the START and a resume never moves
it: a limit report means an axis reached an end switch, no controller or drive enforces a travel limit, and after one the ZMC's counted
position and the datum are not to be trusted, while the resume issues an absolute move from those counters. A limit token reported
while the run is paused refuses the resume (`limit_token`); so does an R turn made by hand while it is paused (`r_changed`). The
operator puts the machine back (the nozzle's R, a fresh datum after a stop) or abandons the run.

**The same holds for the recovery of a stopped run (plan step 21 review).** `Start-RunCore` on a recovery carries the old run's baselines:
`r_base` is the old run's (the count of R steps the run started from, in the same session) or, after a restart, `have - open` (what the machine's
count is now, less the turns the checkpoint says the run left open); `limit0` is the smaller of the old baseline and the datum's own count of limit
reports (`datumLimitTokens`: a limit report before the datum just taken is forgiven, because the datum is itself a fresh homing, and one after it is not).
`Get-RunWatchProblem` runs on the new run **before** the prelude, so an R turned by hand between the stop and the resume, or a limit report after the
reset, refuses the recovery (`r_changed`, `limit_token`) with nothing sent. ⚠ After a server RESTART the run cannot see a nozzle turned by hand while
the server was down (the count restarts at zero); the operator is asked to look.

### Faults and stopping

A fault is `Invoke-Stop` with the cause `cycle_fault` and the code in the reason (`Cycle fault <code>: <text>`); the run is
`stopped`, its `why.code` is the fault's code, and the machine is disarmed with its datum forgotten like after any stop. The codes
(`Get-RunFaultCodes`): `not_armed`, `gantry_not_enabled`, `datum_lost`, `datum_changed`, `axes_not_idle`, `gantry_busy`,
`nozzle_not_up`, `nozzle_unhomed`, `zmc_silent`, `head_unreachable`, `head_rebooted`, `gantry_board_silent`,
`gantry_board_restarted`, `op_refused`, `zmc_move_refused`, `zmc_not_answering`, `gantry_off_target`, `gantry_unconfirmed`,
`frame_not_sent`, `limit_token`, `r_changed`, `step_exception`, `checkpoint_not_written` (step 21 review: a production op that writes the checkpoint ahead of its command could not write it, so it sent nothing), and the five of the pick modes (step 20: `feeder_busy`, `feeder_nozzle_down`,
`feeder_not_at_rest`, `gantry_unreachable`, `vacuum_changed`, below); refusals of `Start-Run`/`Resume-Run`: `run_active`,
`run_check_failed`, `run_check_stopped`, `run_mode_unavailable`, `run_not_active`, `run_not_resumable`, `run_files_unavailable`,
`run_state_unreadable`, `run_files_changed` (a resume only: see "Pause and resume"), `run_plan_unreadable` and `held_no_reject` (a stop recovery only, step 21:
see "The placement ledger and the stop recovery"), `stop_pending`, `stop_halted`, and, in a pick mode (step 20 review; a recovery too, for a nozzle that is not its
own), `nozzle_holds_part` (above). A stop something else carries out (the button, the second door, the supervision's alarm stop, a ZMC lost) has that
stop's cause as the run's code (`software_stop`, `sentinel_stop`, `axis_alarm`, `zmc_lost`, `zmc_not_answering`, `zmc_restarted`).

The stop core's stage 0 calls `Stop-ActiveRun`, which only marks the run `stopped` in memory, ahead of the first board frame; the
file and the `run.end` event follow on the next tick (`Complete-RunEnd`). The stop core's LAST stage refreshes the run block in
`$machineState` (`Update-RunBlock`), so the answer to the STOP (`/api/stop` and the disarm send `$machineState` as it stands) says
`stopped` and not `running`. A `Start-Run` that arrives before that tick writes the previous run's pending end out first (its
`run.end` and its final checkpoint), so a new run cannot take the old one's record with it. A refusal by a primitive while a STOP is being carried out
is that STOP, not a fault: the op is held for at most 2 s. **A run stopped after its last op that sends anything may complete in the
very step the STOP was raised in** (only the final boundary is left, which sends nothing); the stop core then carries the stop out
with no run to stop, and the run is `completed` with every placement done.

Resuming a `stopped` or `interrupted` run, which must first undo `r_open` and decide where a held part goes, is step 21's and is described
below ("The placement ledger and the stop recovery"); `Resume-Run` sends such a run to `Resume-StoppedRun`. A run that is not paused, stopped or
interrupted, and a stopped run of a checkpoint that does not keep the placement ledger, is refused `run_not_resumable`.

### Pause and resume

`Request-Pause` is honoured at the next boundary that is not the last: nozzles up and settled, the gantry idle, no feeder stroke
queued, no blow open. The WDOG and the datum are kept, so a resume does not re-home. While the run is running or pausing the busy allowlist (step 19, below) keeps the manual routes out; while it is
**paused** they are all allowed again, which is why the watch compares the R count and the limit count at a resume, and why a resume also
compares the three data files with the run's start (below). `Resume-Run` runs the
preflight and the watch again; the next op is an absolute move issued fresh from
wherever the gantry stands, so **a resume repeats no move** (the swept test requires the commands of a paused-and-resumed run to be,
text for text, those of a run that never paused). `pause_each` pauses after every placement but the last. Time spent paused is not
counted in `ms_per_part`.

**A resume refuses a changed data file** (`Get-RunFilesProblem`, review of step 19; `run_files_changed`). The run keeps, in memory, every
position, depth and setting it computed at its start, so a `feeders.json`, `cycle.json` or `nozzle-calibration.json` edited while the run was
paused (everything is allowed then: a feeder taught, a nozzle offset changed) would be ignored by the resumed run without a word, and the
operator would believe the new value was in use. `Start-Run` takes the sha256 of the three files (`files0`, also in `run.start`) and a resume
compares them: a file that differs, or that cannot be read now, refuses the resume and names the file. Nothing is forgiven, as with the limit
count and the R count; the way on is to put the file back, or to end the run and start another from the new data. It is asked by the resume
only (it reads three files; the tick's watch does not). A run with no record of its files (none made by this build) is not judged. The
one write the run itself makes to `cycle.json`, `first_run_done` at the end of a completed run, comes after the last resume. (P3: that write, like every write of `cycle.json`, `feeders.json`, `nozzle-calibration.json`, `job.json` and a named job, first copies the file it replaces into `data-history/` (reason `run-first-done` for this one); a copy that cannot be made refuses the write: the run completes all the same, `first_run_done` stays false (the page asks again) and `state.write_failed` is recorded, exactly as for any failed write of that file. A history **restore** is refused while a run is running, pausing **or paused** (`history_restore_run_active`) and while an armed motion is in progress, so a file a run started on cannot be put back under it: docs/CYCLE-DATA.md, «The history of the saved files».)

### The placement ledger and the stop recovery (plan step 21)

A stop leaves the vacuum as it was told to be and the machine disarmed with its datum forgotten, so a stopped production run has parts on nozzles, a
nozzle that may still be down, an R that may be turned, and a list of placements of which some were done. What it must not do next is **place a part
twice or forget a part it placed or dropped.** The run keeps a **ledger** for that (`$r.pl`, by placement number), written to `run-state.json`
atomically on every change:

| state | meaning | written |
|---|---|---|
| absent | pending: nothing irreversible was commanded for it | |
| `held` | a part was picked for it (the vacuum was told to open; a belief). Rebuilt on load from the held list | at `vacuum_on` |
| `releasing` | the vacuum-off frame is about to be sent | **before** the frame leaves, so a server that dies between the frame and the next write cannot forget it may have let go |
| `placed` | the vacuum-off frame left this PC at the place depth: the part is believed on the board, **unverified**, and the placement is **never repeated** | in the step the frame leaves (`Complete-RunPlace`: ledger, checkpoint, `cycle.place`) |

`Get-RunPendingIdx` treats anything that is not `placed` as pending, so a placement that was only `held` is picked again by a recovery. The checkpoint keeps
`placed` and `releasing` as ranges of placement numbers, the held list (each nozzle with `idx`, `at` and `state`), `attempts` (how many parts were picked for
each placement), `counts` (`rejected`, `lost`, `removed`, `uncertain`) and the newest 24 `released` parts, each with `how` (`carry`, `reset`, `closed`,
`hand`, `unknown`) and `outcome` (`rejected`, `lost`, `removed`, `placed_unverified`). The version stays 1; a checkpoint of an older build has no
ledger and is **not resumable** (`run_not_resumable`: what it placed cannot be told).

**Taking a stopped run up again.** The operator brings the machine back the vendor's way (ARM, the head reset that homes the lifts, the datum from the
home switches) and presses «ادامه». `POST /api/run/resume` on a `stopped` or `interrupted` run is `Resume-StoppedRun`, in this order, and a refusal at
any step sends nothing:

1. the run must be resumable (`Test-RunResumable`) and its `run-plan.json` must read back and pair with the checkpoint (`run_plan_unreadable`);
2. the three data files must be the ones the run started from (`run_files_changed`);
3. a placement that was `releasing` when the server died is counted placed and **unverified** (`cycle.place`, `outcome: placed_unverified`; a frame that
   left in this session is already `placed`), and a held part whose vacuum is no longer believed open (a head reset let it go, or someone closed it) is
   settled by `Resolve-RunHeldReleased`: **`lost`** (the part fell where the head stood; its placement goes back to pending) or, when the nozzle was told to
   go down at the place point or its vacuum-off was already on its way, **`placed_unverified`** (the part may be on the board, and a second part on the
   same pad is worse than a gap the operator can see, so it is counted placed and never repeated);
4. `Start-RunCore` checks the plan again over the same facts as a start, with the reject station required when a part is still held (`held_no_reject`),
   refuses a plan nozzle whose vacuum is open and that is not the run's own (`nozzle_holds_part`), and runs the preflight and the watch;
5. the run is `running` again (`run.resumed` in the journal, with the counts and `recovered: true`) and its first ops are the **prelude**
   (`New-RunPreludeOps`): undo the R turns the stopped run left (`r_open`), then, for each nozzle still holding a part (vacuum believed open), carry it to the
   reject station (move, `z_down` to the drop depth, `vacuum_off`, `z_up`). `Complete-RunCarry` then puts the placement back to pending, counts the part
   **rejected** and writes `cycle.reject`. **A held part is never placed by a recovery:** it was picked under a stop, nothing says it is still where it was
   held and the part check is step 22's, so it is thrown away and another is picked.

**The plan check runs before the preflight, so a resume straight after a stop is refused** (`run_check_failed`, listing `gantry_not_ready`: a stop disarms
and forgets the datum). The refusal says "the run was not resumed", carries the check's brief (the route sends `check` as a refused start does, so the page lists
the problems) and leaves the run `stopped`. The reset first, then the resume.

**«نازل‌ها خالی‌اند»** (`POST /api/run/nozzles-empty`, `Set-RunNozzlesEmpty`): the operator took the parts off the nozzles by hand. Each held nozzle is settled
as `removed` (its placement goes back to pending, `cycle.reject` with `how: hand`), except a placement that was `releasing`, which nobody can settle and which
is counted `placed_unverified`. It **records the operator's word and sends nothing**: it closes no vacuum (the head reset does), and it is refused
(`run_not_resumable`) unless the run is stopped or interrupted, because a running, pausing or paused run expects its part. The busy gate lets the route
through with the rest of `/api/run/` (`scripts/test_run_busy_allowlist.ps1` records that decision), so it is the handler that does the refusing; a test
runs it against a running, a pausing and a paused run. No sensor reads a nozzle.

**The head reset and a held part.** The vendor's reset sends `00<n>q` to every nozzle, which closes every vacuum, so **a part held on a nozzle falls where the
head stands.** `Invoke-HeadInit` follows each `00<n>q` that left with the valve belief and tells a stopped or interrupted run (`Resolve-RunAfterHeadReset`), so its
held list is true; a paused run is left alone (its watch refuses its resume with `vacuum_changed`). `cycle.json` `head_reset_keeps_held` (false by default; **hamed's
switch, to be turned on only after he has seen `101w` home the lifts with those frames left out**) makes `Invoke-HeadInit` skip `00<n>q` for the nozzles a
stopped, interrupted or paused run holds a part on (`Get-HeadResetKeptNozzles`); every other nozzle is still sent it, and the resumed run carries those parts
to the reject station. The page warns before it lets either happen (below). With the switch off, which is how the machine is, a held part falls; with it on, a
part stays on a nozzle that a head is homing around, and whether the vendor's reset is still complete without those frames is not established.

**What the status tells.** `counts`, `released` and `resumable` (above); `warnings` carries `resumed_after_stop` on a recovery with `{placed, pending, carry, turned,
lost, uncertain}`, and `previous_run_resumable` (`{run_uid, placed, total}`) on a FRESH start over a stopped or interrupted production run that placed parts
and could still be resumed: the new run's ledger is empty, so it will place on pads that are already filled if the board is the same one (the start is **not**
refused, a new board after a stopped one is the normal way on; the page asks a confirm first, below). Every figure is a belief: nothing senses a part.

**A part placed by a stop's reset is judged by where the carriage was told to be.** `Resolve-RunHeldReleased` settles a held part whose vacuum a head reset
closed, from the entry's `at`: `place` (the carriage was seen to arrive, or the nozzle was told to go down) or a placement already `releasing` is counted
`placed_unverified` (never repeated); `to_place` is judged by `Test-RunLegReached` from the leg's timing (kept in memory: when the move was sent and how long
the model says it takes, `Test-GantryArrived`'s model) with a margin of `leg_margin_ms` (150 ms, `Get-RunExecLimits`) on the early side, so a stop within the
margin of the predicted arrival is read as "may be over the pad". A stop before that is `lost` (the carriage was between the feeder and the pad) and the
placement is picked again. **A run loaded from a checkpoint after a restart has no leg timing and answers "may be over the pad"**: the ZMC finishes a move
whether or not this server is alive. Every error here is in the direction that leaves a gap the operator can see rather than two parts on one pad.
A Z-down that is later refused leaves the `place` marker in place (it is not reverted): the part may be over the pad all the same.

⚠ **Residuals, restated for the recovery:** the E-stop is single-channel and needs a person (and it is the only stop known to reach all three controllers, so a
recovery after a software stop is the operator's decision and not the machine's); no external device monitoring (EDM); no guard interlock; no controller or
drive enforces a travel limit; racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so the ledger is a record of what was COMMANDED and every part count is
a belief; and the effect of `106r` on a Z lift is unproven, so a stopped run may have left a nozzle down on the board, holding a part or having just let one go. A recovery
that carries a part is a gantry move with a nozzle that was never seen to rise. **The first real recovery happens only with hamed present and a hand on the E-stop.**

### The production record (plan step 21)

The server's own `Add-ProductionRecord` (extracted from `POST /api/production/record`, **same file format**: `production-log.jsonl` and the counters; the
route calls it) is the one writer. A run that **completes** appends one record through `Write-RunProductionRecord` (from `Complete-Run`):

- **kind `production`** for a production run, with `run_uid`, `mode`, `boards`, `placements`, `part_check`, **`unchecked`** (every placement while the part
  check is off), `rejected`, `lost`, `removed`, `uncertain`, `active_s`, `motion_s`, `fiducials`, the profile, and `clean: false` for a run that was resumed (its
  duration and speed are not comparable);
- **kind `route_test`** for `air` and `pick_to_reject`, so a run that placed nothing never adds to the production counter;
- the `run.start` event carries `kind` and `mode`, and the store reads `kind` from it;
- **the page posts nothing for a server run** (it still posts for its own browser routine); a stopped or abandoned run writes no record, and a record that could not
  be written is reported once a minute as `state.write_failed` and does not fail the run.

### The page's words and buttons for a held part (plan step 21)

All in `webui/index.html`, between `// === RUN BEGIN ===` and `// === RUN END ===`, with the Persian in tables keyed by the server's codes (a node test fails
when a code lacks a Persian entry). None of it is a safety function: a confirm stops nothing.

- **«تولید»** is enabled when the server lists `production` in `modes_built`. Its start confirm says what the mode does and that a placement is unchecked
  (`PRD_PROD_CONFIRM_FA`), and the card's note says «گذاشته‌شده» only means the vacuum was told to close at the place depth (`PRD_PROD_NOTE_FA`). The first-run
  confirm «دست روی E-Stop؟» applies to this mode as to the others.
- **Reset, the head reset and «همهٔ وکیوم‌ها خاموش»** each ask a confirm **when the run block says a part is held** with its vacuum open (`prdResetHeldConfirm`): «نازل‌های {n}
  قطعه نگه داشته‌اند. ریست هد خلأ را قطع می‌کند و قطعه همان‌جا می‌افتد. اول E-Stop را بزنید و قطعه‌ها را با دست بردارید، بعد «نازل‌ها خالی‌اند» را بزنید.» A confirm, **not a
  block**. For a reset the page first reads `cycle.json` (`/api/cycle/data`), and when `head_reset_keeps_held` is true and the run is stopped, interrupted or paused it
  says the vacuum is left open instead (`PRD_RESET_KEEPS_FA`); a read that fails says the cautious thing, that the part falls.
- **«ادامه»** on a stopped or interrupted run (`resumable`) asks a confirm in the run's own figures (`prdRecoverConfirmText`: how many placements are placed and are not repeated, how many are
  uncertain, which R turns come back first, which nozzles' parts are carried to the reject station) and tells the operator to reset first.
- **«نازل‌ها خالی‌اند»** (`#prdEmptyBtn`) asks a confirm that says it is the operator's word and sends nothing.
- **The per-nozzle valve buttons (the vacuum's close and the blow's open), the purge and the vacuum calibration's release** each send one command that can let a held
  part go, and each asks the same held-part confirm (`prdValveHeldConfirm`) when the run block says the nozzle holds a part. Opening a vacuum, or closing a blow, lets
  nothing go and is never asked. A confirm, not a block.
- **A fresh start («شروع») over a stopped or interrupted production run that placed parts** asks a confirm after the start confirm (`prdStartOverConfirm`): the new run
  replaces the old run's checkpoint, so the old one can no longer be resumed and the new one does not know which pads are filled. A confirm, not a block (the board may
  be a new one); with no such run there is no question.
- The progress shows the counts (`prdCountsHtml`: placed, of them unchecked, rejected, lost, removed, uncertain) and the newest released parts (`prdReleasedHtml`), the held nozzles with
  where each is (`at`), and the recovery's own ops in words (`PRD_OP_PRODUCTION_FA`). A production run's refusals are keyed by code like the others.

### Files, status and events

- `run-plan.json` (the plan and its sha256) and `run-state.json` (the checkpoint: state, `why`, `done`, `done_idx`, the batch, `ops_issued`,
  `current`, **`r_open`** - the R steps turned and not yet turned back -, timers, warnings), both written atomically with a `.bak`. A
  run that cannot write them does not start. A failed checkpoint write during a run is journalled once a minute (`state.write_failed`)
  and never stops the run.
- The status block `{uid, mode, state, why {code, msg}, total, done, batch {k, n}, board {k, n}, current {ref, nozzle, feeder, op}, beliefs,
  warnings, ms_per_part, r_open, pause_each, pause_requested, pause_reason, paused_for, presence {enabled, limit_ms, silent_ms},
  ops_issued, held, counts, released, resumable}` is built from memory with no ZMC call, and is in `/api/status`. `held` (step 20) is the list of nozzles the run believes a part is
  on, each `{nozzle, ref, feeder, state}` with `state` `picking` (the vacuum was told to open, the nozzle is not yet back up) or `held`; empty in air mode. Step 21 adds to each
  `idx` (the placement it was picked for, or -1), `at` (`feeder`, `carry`, `to_place` or `place`: where the nozzle was told to be last, `to_place` from the moment the gantry is sent to the place point until the carriage is seen to arrive there) and `vacuum_open` (the server's belief of the valve);
  `counts` `{placed, unchecked, rejected, lost, removed, uncertain}`; `released` (the newest 24 parts the run is done with without having placed them, each
  `{nozzle, ref, feeder, idx, how, outcome}`); and `resumable` (whether `Resume-Run` would take the run up: stopped or interrupted, a mode this build runs, a checkpoint with the ledger). `pause_requested` is true only while the run is running or
  pausing (a finished run has no pause pending, and `Complete-Run` clears the request); `pause_reason` is the default again once a pause is over;
  `presence.silent_ms` is worked out only while the run is running (null otherwise), and the page does not draw it. `/api/run/status` carries the same
  block and, beside it, `modes_built`, the modes this build starts (`Get-RunModesBuilt`: `air`, `pick_to_reject` and, since step 21, `production`), so the page can grey out any other before it moves anything.
  While a run holds the machine a status poll no longer takes the full hardware sync (the tick's supervision does, once a second).
- Events: `run.start` (its data carries `kind`, `production` or `route_test`, and `mode`, since step 21), `run.paused`, `run.resumed`, `run.end` (`completed`,
  `cancelled`, `stopped` or `interrupted`), `cycle.place` and, since step 21, `cycle.reject` (a held part carried to the reject station, or let go and counted
  lost or removed); none per tick. See `docs/JOURNAL.md`.
- A restart: `Initialize-RunState` loads a run that was running, pausing or paused as `interrupted` (`server_restarted`), writes that
  back once and sends nothing; a run that had ended is loaded as it ended. Its checkpoint's `held` nozzles are loaded back, and the vacuum of each is
  believed OPEN again (step 20 review; in memory, nothing sent), so a pick start is refused over them until their vacuum has been closed.
- A `run-state.json` that is there and cannot be read is loaded as an interrupted run of no identity (`state_unreadable`) and is NOT
  overwritten at load. Its bytes are also kept, once, under a name of their own (`run-state.json.unreadable-<first 12 hex digits of
  their sha256>`, by `Save-UnreadableDataCopy` in the server), because the file is rewritten later and `.bak` holds one generation
  only; the load is journalled (`config.file_unreadable`). No run starts until the operator has looked at the nozzles and abandoned that
  placeholder (`run_state_unreadable`); abandoning it writes no `run.end` (the store refuses one without a `run_uid`); and the next
  run carries the warning `r_unknown`, because whether a nozzle was left turned is not known.
- The executor's own warnings (in the status block's `warnings`, after the plan check's): `air_no_clearance` (a depth with no air under
  hover, skipped), `air_hover_low` (`hover_mm` under 1.0 mm: a nozzle that would stop that close to the surface on a belief of its
  height), `r_not_returned` (the previous run left a nozzle turned), `r_unknown` (above) and, in a pick mode (step 20),
  `advance_after_pick` (a feeder of the plan advances AFTER its pick, so the run does not stroke it before its first pick: the first
  part is whatever the tape already presents, and nothing sees a part) and `previous_run_held` (the run before this one left a part held on a
  nozzle whose vacuum has been closed since, by hand or by a head reset: the part was let go where the head stood; see "A pick start does not go ahead
  over a part the machine may still hold").
- The two files are written plan first, then state. A state file that cannot be written after the plan was leaves `run-plan.json`
  beside the PREVIOUS run's checkpoint; both carry the run's uid and the plan's sha256, so a reader can see they do not pair, and the
  run is refused (`run_files_unavailable`). The other order could leave a checkpoint that says `running` for a run that never started.

### The simulator and its tests (steps 18, 19, 20 and 21)

`scripts/sim/machine_sim.ps1` swaps the server's I/O functions for a model of the three controllers and the world and WATCHES THE
PHYSICAL STATE, never the server's belief: drag, a crash into the board, a nozzle lower than hover in air mode, a Z move while the gantry
moves, a command after a stop, a solenoid left on, an end-stop, Y2 moving alone, and the forbidden frames. Step 20 gave it PARTS (a feeder
presents one after a stroke; a nozzle with its vacuum open and its tip at the part's depth takes it; a part let go over the bin is in the bin and
anywhere else is lost) and four more monitors of the physical state: a stroke started while a nozzle was inside the feeder, a nozzle that went
into a stroking feeder, a descent before the stroke's settle had run out, and a part dropped off the bin. The feeder worker is emulated by a copy of
its own loop body (`Invoke-SimFeederPass`) on the model's clock; `scripts/test_feeder_stop.ps1` and `scripts/test_event_log.ps1` run the real
worker. It is the AUTHOR'S model,
built from the same reading of the documents as the server: a green run says the executor does what it is written to do against that
model, and measures nothing about the machine. The real server functions, the real tick, the real stop core and the second door's own
functions run on the model's clock; no socket is opened and no address contacted.

- `pwsh scripts/test_cycle_sim.ps1`: the files (the executor names no sender, no socket, no sleep, no pump and none of the forbidden frames;
  from step 20 it reaches hardware through exactly nine server primitives, each from the call sites the test pins - `Set-NozzleVacuum` twice
  and only in `Invoke-RunOp`, the blow pair once each there, `Add-FeederStroke` only in `Add-CycleFeederStroke`, which is called only in
  `Invoke-RunOp`, `Set-Lamp` only in `Set-RunLowerLampOff` with `'lower' $false`, which is called only in `Complete-Run` - and a reading of the
  server's own call graph agrees: the server functions the executor calls that can reach a board or the ZMC are the nine and `Test-AxesIdle`;
  the simulator is UTF-8 with a BOM and LF and its C# is C# 5); each monitor shown to fire; a full 2 x 6 run (also with the head's
  `z,<p>,s` reports on) completing with no drag, no crash, nothing closer than hover, 8 ops at most per tick, net R zero; the per-tick bound proven on thirty synthetic ops that finish at once
  (8 per tick, and 2 per tick when each op costs 3 ms of the 5 ms budget, which the real plan's waits never reach); each of 18
  faults at three places in a run; the negative tests (a Z model faster than the lift IS caught by the drag monitor, a wrong nozzle
  offset IS caught); a datagram lost; a restarted gantry board; the status block making no ZMC call; a restart mid-run; the refusals
  and the preflight's code for each condition; pause, resume and abandon; a STOP or a lost ZMC while paused; and (step 19)
  the console's presence branch by branch (section 11: a pause asked for at 10 s of silence and not before, honoured at a boundary with nothing
  stopped, not asked again, re-armed by a resume, kept off by a poll every 7.5 s, off with the setting, an operator's pause keeping its reason).
  Every other run in these files has the model's console looking (`$script:simConsoleOn`: each tick stamps the console time, as the page's
  250 ms poll does), because a run of 24 s of model time would otherwise be paused by the presence check; the test of section 3 requires that
  its 24 s run was never paused. A completed run now records `first_run_done` in `cycle.json`, which the test pins as the only change it makes there.
- `pwsh scripts/test_cycle_sweeps.ps1`: a STOP at every point of a 32-op run, by the second door after EACH op (with `106r` ignored
  by the lifts and with it freezing them), by the operator's route between ticks (every second tick; `-Stride 1` takes every one), and
  by the second door raised INSIDE a primitive (after a spread of ZMC calls and after head datagrams). Each must end the run `stopped` (or, at the very end,
  `completed`), the board frames before the ZMC's `RAPIDSTOP(2)`, nothing after the stop, every feeder at rest, a consistent
  checkpoint. How many left a nozzle down is printed, not asserted: it is the residual.
- `pwsh scripts/test_cycle_pause.ps1`: a pause requested after each of the 32 ops, honoured at the next boundary, then resumed; and
  `pause_each` over five parts.
- `pwsh scripts/test_cycle_faultk.ps1`: each of 13 faults injected after every fourth op (`-Stride 1`: every op; about three minutes,
  too long for the runner's 300 s on a slow shell).
- `pwsh scripts/test_cycle_guards.ps1`: what the files above did not pin, each as the exact thing it protects. `Test-RunSettled`
  branch by branch; the 22 head datagrams of a four-part run in order (every R frame with its sign and scale, every Z frame, with a
  pick bite and a place press set: the allowance cancels); a STOP-class refusal held for 2 s and then a fault; the 2 s bound on an
  unconfirmed arrival; the preflight between batches; every state a restart can find; a head board's limit word not counted and a count
  read before the start not held against the run; `r_changed` during a run and at a resume, a nozzle outside the plan, and the R
  baseline; the R gate; the run block in the STOP's answer (the extracted `/api/stop` and `/api/arm?on=0` routes); the pending end
  written out by `Start-Run`; the unreadable checkpoint end to end; the hover warning; the state file that cannot be written; and that
  the server calls `Initialize-RunState` before its request loop. The sweeps fail (they do not skip) when a STOP is lost before the
  last placement's record, or when an inside-a-primitive point is never reached.
- `pwsh scripts/test_cycle_pick.ps1` (step 20, 283 checks, about 40 s): the op list of a placement exactly (before-pick and after-pick feeders, a dwell, a
  blow); a full 4-part `pick_to_reject` run in which every picked part ends in the bin (the model's truth) and no feeder is left in `q`, the
  stroke frames fall while the gantry travels and never while a nozzle is believed or physically inside the feeder, no descent comes before the
  stroke's last frame plus the settle (asserted at the frame the head board is sent), the vacuum opens before Z with nothing between, the depth is
  the feeder's depth plus the tip delta plus the bite (measured on the model's lift), the drop is at the taught depth with the vacuum closed
  there, R is never turned, the pump is never switched, no forbidden frame is sent, the lamp is switched off once at the end, and the journal and
  the checkpoint agree; longer intervals, a dwell; the after-pick feeder and a tape with no part on it; the blow (injected through the plan's
  facts, because `blow.enabled` is refused on read); the overlap rule at run time and a feeder worker that does not send; the starts that are
  refused; air mode unchanged (no vacuum, feeder or lamp frame; a pick op meeting an air run faults it with nothing sent); a pause with a part
  held, a resume, and `vacuum_changed`; a record op that meets a nozzle believed to hold a part (it faults and counts nothing); an exception
  in the send path after a vacuum frame left (the nozzle is already named held, in the run, the checkpoint and the `run.end` event); a STOP in the
  middle of a stroke (after its first frame, its `q`, its last `k`) and of a blow. The review round added: the held ledger at every point it changes
  (`picking`, `held`, gone), in the run and in the checkpoint file, with the server's valve belief and the model's valve beside it; `Get-RunPickStartView`
  unit by unit; the start refused over a part left by an abandoned run, by a STOP, by a restart (`Initialize-RunState`) and over a plan nozzle opened by
  hand, each with nothing sent and no file touched, and the two ways out; an air start not refused; a head reset while a run is paused with a part held
  (the belief moves, the resume is refused `vacuum_changed`, and a `00<n>q` that did not leave changes nothing); the air guard over all nine pick op kinds
  and the list of them against the ops a pick run builds; `pause_each` pausing exactly twice in a run of three and never with a part held;
  `Test-RunSettled` reading the feeder queue; the pause's own 3 s bound; the lamp `refused` and `skipped_stop`; and a vacuum or blow frame that does not
  leave this PC (`001k`, `001q`, `0013k`, `0013q`).
- `pwsh scripts/test_cycle_pick_sweeps.ps1` (step 20, 110 checks, about 100 s): a STOP at every point of a 40-op pick run: the second door
  after every op with `106r` ignored and with it freezing the lifts, the operator's route between ticks (`-Stride`), inside the ZMC's calls, after
  every head and gantry datagram (the feeder worker's included). Each must end the run stopped (or completed at its very end) with the board
  frames before `RAPIDSTOP(2)`, nothing after the stop, every feeder at rest and every blow valve closed, a consistent checkpoint, **the held
  nozzles exactly those the dry run's ops say** (worked out from the ops, not from the executor) agreeing with the model's valves, no part lost,
  and no vacuum-closing frame and no lower-lamp frame after the first stop frame. How many left a nozzle down or a part on a nozzle is printed, not asserted: it is the residual.
- Step 21 gave the simulator a **board** (`scripts/sim/machine_sim.ps1`): a part let go over it lies where the nozzle's tip was, at the angle R left it at, and the
  model keeps each part's true position; a nozzle pressed deeper than the part's thickness plus the press crushes it (`part_crush`) and one that lets go too high
  drops it (`part_dropped_high`). The model's TRUE nozzle offsets can differ from the calibrated ones, which is how the test of a placement error equal to the
  offset error is made. `Get-SimStopProblems` judges a stopped production run on the model's physical state, and `Invoke-SimDoorStop`, `Invoke-SimOperatorStop`,
  `Invoke-SimReset` (the vendor's reset: ARM, the head reset, the datum) and `Invoke-SimHandRemove` (the operator's hand taking a part off a nozzle) stand in for the
  operator. `scripts/lib/place_sweep.ps1` is the shared loader of the two sweep files: the dry run, the recovery A / B / C, and the end-state judge.
- `pwsh scripts/test_cycle_place.ps1` (step 21, 154 checks): the ops of a placement exactly (with and without an R turn, a place dwell, a blow, an after-pick
  feeder), each place depth worked out from the model's own surface; the starts that are refused (part check on, the board not touched, a target outside the
  touched area, a package thickness nobody knows), nothing sent; **a full production run of 2 boards of 4 parts in which every part lies on the board within
  0.01 mm of its target and 0.03 degrees of its angle** (no drag, no crash, no crush; the frames of every nozzle are vacuum on, down, up, down, vacuum off, up; R is back
  at zero, no blow, no pump, none of the forbidden frames; the journal, the checkpoint, the status, the production log and the counters agree); **true offsets that
  differ from the calibrated ones, where the placement error equals the offset error** and the run records the placement `placed_unchecked` all the same (only the part
  check, step 22, can see it); the monitors firing when a part is thicker or thinner than the cycle file says; an empty tape; the blow and the dwell; the ledger in the
  checkpoint (`held` at feeder, carry and place; `releasing` written before the vacuum-off frame leaves and `placed` after it); **a head reset with a part held, where
  `head_reset_keeps_held = false` sends `00<n>q` to every nozzle and `true` skips the held ones (asserted on the wire)**; the recovery one scenario at a time (the refusals,
  a restart, a checkpoint of a run killed while it was letting go, the carry's books settled the moment its vacuum-off completes); the records (an air run and a
  `pick_to_reject` run are `route_test`, a stopped run writes none, a resumed and completed one writes one that is not `clean`); and the pause paths. The review
  round added (9f) **a server restart and the three data files** (the hashes come back from the checkpoint, `files0`; `feeders.json`, `cycle.json` and
  `nozzle-calibration.json` each edited while the server was down and the recovery is refused as `run_files_changed`, naming the file, with nothing sent) and
  (12) **the place leg and what a recovery carries over**: `Test-RunLegReached` as a rule (no leg, not issued, inside and outside the margin), the checkpoint
  following the carriage (`to_place` on disk before the first MOVE of the leg leaves, `place` once the arrival was seen and before the nozzle goes down), an R
  turned by hand while the run stood (refused `r_changed`, accepted once turned back), a limit reported before the Reset (forgiven) and after it (refused
  `limit_token`), a fresh start over a stopped run (`previous_run_held` only for a stopped or interrupted run, `previous_run_resumable` when it placed parts,
  neither after a completed or abandoned run) and a `releasing` placement with a nozzle held (back to `held` in a session where the valve is still open;
  counted placed and unverified exactly once when the vacuum was closed by hand). **Every one of the plan's listed tests for this step is in this file or the
  three below.**
- `pwsh scripts/test_cycle_place_sweeps.ps1` (step 21, 45 checks): one production run (1 board, 2 parts, 40 ops) with a STOP by the second door after **every** op k = 0..39
  (and before the first), then the operator's reset and a resume, variant A (`head_reset_keeps_held` true: the reset leaves the held parts, the recovery carries them to
  the reject station). Judged on the model's board and not on the run's own claims (`scripts/lib/place_sweep.ps1`): the run completes 2 of 2, every target has exactly
  ONE part on its pad, **nothing placed twice and nothing lost**, **the held list equals the model's open vacuum valves**, R is back at zero, and the journal, the
  checkpoint and the production record agree. How many stops left a nozzle physically down and how many left a part on a nozzle is printed, not asserted: it is the
  residual.
- `pwsh scripts/test_cycle_place_sweeps_released.ps1` (step 21 review, 52 checks): the two variants in which the RESET LETS THE PARTS GO, at **every** stop point after which a
  part is held (no sampling; they live in a file of their own so each file stays inside the runner's 300 s): B (the operator takes the parts off the nozzles by hand and
  presses «نازل‌ها خالی‌اند»; the reset closes every vacuum) and C (nobody touches the nozzles and the reset lets the parts fall). In C a part let go with the carriage at or
  near the place point is counted **placed and unverified** and never picked again, whether it lies seated on the pad (the nozzle was down) or dropped on or beside it (the
  nozzle was still up: `part_dropped_high` is allowed up to lost + uncertain); a part let go on the way is lost and picked again. **No pad ever holds two parts.**
- `pwsh scripts/test_cycle_place_stops.ps1` (step 21, 89 checks): the same truth after a STOP raised where an op boundary is not: the operator's route between ticks, the second
  door inside a primitive (after each kind of head datagram, among them the vacuum-off frame of a place, after the feeder's gantry datagrams and after a spread of ZMC calls),
  **a server restart between the stop and the reset** (the checkpoint is all there is), and **a stop of the recovered run** (a second stop, a second reset and a second
  recovery); and, since the review, section (7), **the place leg and the checkpoint**: a stop while the carriage is on its way (a part let go before it can be at the pad
  is lost; one let go inside the 150 ms margin of the predicted arrival is placed and unverified, on legs made long enough and on the model's fast legs alike), the carriage
  seen to arrive with the nozzle still up (the part falls on or beside the pad and is never picked for again), a stop in the wait for R, a restart that forgets the leg's
  timing, and a `run-state.json` that cannot be written before the move to the place point, before the nozzle goes down there or before the vacuum-off frame (the run
  faults `checkpoint_not_written` with the command NOT sent, the ledger back at `held`).
- `pwsh scripts/test_cycle_http.ps1` (step 19): the server's REAL main request loop on a real `HttpListener` on a private loopback port
  (18771), with the real route handlers, stop core, second-door functions and executor on the simulator's clock, and a client in a runspace
  of its own: nothing starts by itself; start, pause, resume and the end over HTTP; the busy allowlist while running, pausing and paused
  (40 refused routes, the reads that are answered, no frame sent by a refused one, the same jog allowed once paused); a STOP under a
  poll every 30 ms, with the board frames and the ZMC's `RAPIDSTOP(2)` within 100 ms of wall time (this computer talking to a model);
  the second stop door and a disarm each ending the run through the one stop core; the console-presence pause (no poll for 10 s of the
  model's clock pauses it, nothing is stopped, a poll every 7.5 s never does, and with the setting off the status says so); bad plans.
  168 checks (the review of step 19 added three scenarios): `origin` (a request to `/API/...` or `/Api/...` from another origin, from a
  cross-site fetch or as an OPTIONS is answered 403 `Forbidden: cross-origin request` and does nothing: it starts no run, pauses none and does not
  count as the console being there, while the same request from this origin is served, and while a run runs the other origin's pause, resume,
  abandon and second start each leave it running); `stoppoll` (a plan check that a STOP ended is `run_plan_stopped`, a start whose check a STOP
  ended is `run_check_stopped`, with nothing started or sent; the start passes the same poll as the check; `/api/run/status` names `modes_built`:
  the poll is a stub that answers what the client sets, so what is tested is that the routes ask it and obey it, not a real second-door STOP
  during a delayed ZMC read) and `calread` (`/api/calibration/get` while the run is running or pausing answers the nozzle-1 frame and writes
  no file, and rewrites it, with its `.bak` and legacy copy, once the run is paused). The oversized-body refusal is `scripts/test_run_plan.ps1`'s. Each part was shown to fail when the code it
  guards is removed (the busy gate, the presence limit, the stop core's call of `Stop-ActiveRun`, and for the three added scenarios the
  case-insensitive prefix test, the STOP poll's call and the write-free read).
- `pwsh scripts/test_run_busy_allowlist.ps1` (84 checks at the review of step 19, 86 since step 21 listed `/api/run/nozzles-empty` as allowed): the busy allowlist and the three places that decide whether a
  path is under `/api` (`Test-IsApiPath`: the busy gate, the origin check and the read-only test of the request queue), without a listener.
  The server's source is parsed, every `$urlPath` route is found by the parser, and a route that is on neither the refused matrix nor the
  read list fails the test, so a route added later cannot be forgotten; every `/api` route is run through the gate while running and
  pausing in three spellings of its letters (`/api/..`, `/API/..`, `/Api/..`) and in every other state; the prefix test in the invariant,
  fa-IR and tr-TR cultures, with the look-alikes (`/apix`, `/ap`, `/api` without the slash); and no `/api` path is compared with a
  case-sensitive prefix or operator anywhere in the server. Six mutants of the server were each caught: `Test-IsApiPath` with a
  case-sensitive `StartsWith`; the origin check testing `StartsWith("/api/")` itself; the allowlist's `/api/run/` prefix case-sensitive;
  `/api/jog` added to the read list; the gate asked on POST only; and a `switch -Wildcard ($urlPath)` added (a use of the path that is on no list the test reads, so the test fails until someone decides it).
- `node scripts/test_run_page.mjs` (step 19): the production card on the page's own code in a stand-in DOM; see "Step 19" below.
- The five executor files also run under the `fa-IR` culture. **Not verified: Windows PowerShell 5.1, and anything on the machine.**

## The run routes, the busy allowlist, the console presence and the production card (plan step 19)

Four things, and none of them is a safety function.

**The routes** (`webui-server.ps1`, after `/api/run/check`):

| route | does | refusals (code) |
|---|---|---|
| `POST /api/run/start` | the plan as the body (the JSON `/api/run/check` takes), then `Start-Run`: the plan is checked again with the executor's facts, the preflight runs, the two files are written, the run is set. **Sends nothing**: the first op is the next tick's. The answer is the machine block with `run` (the status block) and `check` (the plan check's brief) | a body that is not a plan: `run_plan_body`; `cycle.ps1` missing: `run_plan_unavailable`; every `Start-Run` refusal under its own code (`run_check_failed`, `not_armed`, `datum_lost`, `run_mode_unavailable`, ...), carrying `run` and `check` with the plan check's WHOLE list of problems and warnings, so the page can show every one and not the first |
| `POST /api/run/pause` | a pause at the next boundary (`Request-Pause 'operator'`). Sends nothing, stops nothing | `run_not_active` |
| `POST /api/run/resume` | a paused run through the preflight and the watch (`Resume-Run`); on a run that is only `pausing` it withdraws the pause. **Since step 21 a `stopped` or `interrupted` run too** (`Resume-StoppedRun`: the stop recovery, "The placement ledger and the stop recovery") | `run_not_active`, `run_not_resumable`, the preflight's own codes, `limit_token`, `r_changed`, `run_files_changed`; for a recovery also `run_plan_unreadable`, `run_check_failed` (carrying `check`), `held_no_reject`, `nozzle_holds_part`, `vacuum_changed` |
| `POST /api/run/nozzles-empty` | step 21: the operator says the parts a stopped or interrupted run held were taken off by hand. Records it, **sends nothing** | `run_not_resumable` (a running or paused run expects its part) |
| `POST /api/run/abandon` | ends a paused, stopped or interrupted run. Moves nothing | `run_not_active`, `run_not_resumable` |
| `GET /api/run/status` | the run block, from memory (no ZMC call, no file read), and the modes this build starts: `{ kind: 'run_status', run, modes_built }` (`modes_built` is `['air', 'pick_to_reject', 'production']` since step 21). `/api/status` carries the run block as `run` | none |

There is **no run route that stops.** A stop is one thing, `Invoke-Stop`, reached by `/api/stop`, by the second stop door (`Port+1`, which never
waits behind the main loop) and by `/api/arm?on=0`; its stage 0 ends the run (`Stop-ActiveRun`) ahead of the first board frame, and the run's
`why.code` is that stop's cause (`software_stop`, `sentinel_stop`, `operator_disarm`). **`POST /api/run/start` is the one call of `Start-Run` in
the server**; the server's start, its tick and a restart start nothing (a test fails if there is a second call). A route that throws while a
run holds the machine is a `cycle_fault` stop (the request loop's catch, since plan step 7; with the run routes it can now be reached): a run
is not left going behind an error nobody sees. A refusal is HTTP 200 with `error` and
`code`, like every refusal of this server, and the text is English (`Run refused: <text>`); the page keys its Persian by the code.

**The busy allowlist** (`Get-RunBusyRefusal`, called in the main loop right after the origin check and before any route). While a run is
`running` or `pausing`, every request under `/api` that is not on the list is answered `run_busy` ("Busy: a run is in progress - pause or stop it
first") and does nothing. The list: `/api/stop`; `/api/arm` unless it arms (`on=1`; a disarm is a stop and is never held back); `/api/status`;
everything under `/api/run/`; and the read-only reads `/api/job/load`, `/api/production/stats`, `/api/calibration/get`, `/api/feeders`,
`/api/cycle/data`, `/api/head/z-log`, `/api/machine` and `/api/nozzle/tip-preview` (a GET route: the gate does not check the verb, so a POST to it is let through and answered not found, which moves nothing). Anything not under `/api` (the page, its files) is let through. The test is by path and by
nothing else, ignoring case, and the verb does not matter (the page POSTs some of the read-only routes, which answer the same to either). **The routes
ignore the case of a path, so every test of "is this under `/api`" does too** (`Test-IsApiPath`, an ordinal-ignore-case prefix test, used by the busy gate,
the origin check and the request queue's read-only test): a PowerShell `-eq` on strings is case-insensitive and `String.StartsWith(string)` is not,
and the origin check used the second, so an upper-case `/API/RUN/START` from another origin once skipped it (it predates step 19; the review found it,
and `scripts/test_run_busy_allowlist.ps1` fails on any case-sensitive prefix test of an `/api` path). **A path
under `/api` that is on no list is refused**, so a route added later is refused during a run until someone decides it may run. While the run is
**paused** everything is allowed again (the jog, the feeders, the valves), and the resume looks at what changed (`limit_token`, `r_changed`,
`datum_changed`, `nozzle_not_up`) and the three data files' hashes (`run_files_changed`). The vision calibration (C5's `VCAL`) executor meets `run_busy`
like any refusal and aborts cleanly. The refusal is journalled as the cause `run_busy`, not `refusal_other`.

Two of the allowed reads were made to keep to "read-only" while a run steps (review of step 19). `/api/calibration/get` re-expressed an old-frame
calibration file in the nozzle-1 frame and wrote it (with a `.bak` and a legacy copy), and seeded a missing file; while a run is `running` or `pausing`
it now answers the same and writes nothing (the file is left as it was; the next read after the run, or while it is paused, writes it). And
`/api/run/check`, which is under `/api/run/` and so allowed, is refused at its first line while a run holds the machine (`run_active`); its
facts no longer ask the ZMC for the gantry's idle flags in that state (`Get-RunPlanFacts` while `Test-RunBusy`), so a check pressed in the middle of
a run cannot hold the tick, and with it the next step boundary and the presence check, behind a ZMC that does not answer. **The check keeps every
condition it had** (an existing test requires that the check still be served during a run, and the gantry gate is not a check this state could
answer); it merely does not read the ZMC.

**The console presence** (hamed's decision; `Update-RunPresence`, called by the tick). Default on, `console_lost_ms` = 10000. The server stamps
the time of the newest `/api/status` or `/api/run/status` request **when it is queued** (`$script:consolePollMs`, `Add-WaitingRequest`), so a
page that asked and is waiting behind a slow request still counts as present. **The stamp is the request, not the person**: any caller that
polls those two routes counts (a second tab, a script, `curl`, a monitoring page left open on another computer), so the presence is a liveness
hint that a console is being served, not proof that an operator is at the machine. The page says so in its presence line and no longer draws
the silent time (`silent_ms` stays in the status). A request from another origin is refused before it is queued and never counts. When a RUNNING run has heard nothing for 10 s (counted from the
newest of that stamp, the run's start and its last resume, on the model clock `Get-MonoMs`), the run is paused with the code `console_lost`:
honoured at the next boundary like any pause, nothing stopped, the drives and the datum kept, `paused_for: 'console_lost'` in the status. A
resume starts the 10 s again, and the page asks «اجرا چون صفحه خبر نداده بود مکث کرده است. ادامه بدهید؟» before it sends it. The setting is
`cycle.json` `console_presence_pause`; a run reads it at its start and keeps it (`presence.enabled`), and when it is off the status says so and
the card says so in words, so it is **never off silently**. **It is not a safety function:** that nobody is looking at the page says nothing about
the machine, and a page that is looking can be wrong. The launcher's window-close is a STOP (the second door), then a disarm POST, and a
disarm is a stop (`Invoke-Stop`), so closing the window ends the run as `sentinel_stop` or `operator_disarm`.

**The production card** (`#prdCard` on the runner tab; its code is between `// === RUN BEGIN ===` and `// === RUN END ===`).

- The modes «حرکت هوایی (بدون برداشتن)», «برداشتن و دور ریختن» and «تولید»; the batch size (default 1); «بعد از هر قطعه مکث» (default on). (Step 19 built the first; steps 20 and 21 built the other two, so all three
  are enabled now.) The page reads the modes the server runs (`GET /api/run/status`, `modes_built`; `prdReadModes`, at boot and when the
  runner tab opens) and greys out the others with a note; the server still refuses them with `run_mode_unavailable` at the start.
- The press: `jobProblems()` (nothing is sent if the job is incomplete) -> **the modes read** (a GET; a mode the server does not run is refused
  here, in the words of `run_mode_unavailable`, and a read that fails or is not that shape refuses the start, **failing closed**: the page does not
  guess) -> `readFiducials()` when the job has board marks (this moves the gantry and the camera, so nothing is moved for a mode that cannot start) -> `buildRunPlan` ->
  `POST /api/run/check` -> the server's problems in Persian, each with a jump to the card that fixes it -> one `confirm()` that lists the
  warnings -> on the FIRST run of a mode (`cycle.json` `first_run_done`, read from `/api/cycle/data`; a read that fails asks) a second one,
  «اولین اجرای این حالت: دست روی E-Stop؟» -> `POST /api/run/start` with the same plan. The second confirm is a confirm, not a block. A STOP or a
  disarm pressed on the way cancels the start, and a declined confirm sends nothing.
- `first_run_done` is written by the server when a run of that mode **completes** (`Set-RunFirstDone`; `config.changed` in the journal), so a
  stopped or abandoned first run leaves the page asking again.
- «مکث», «ادامه», «پایان این اجرا» (a confirm) and the page's existing STOP (`emergencyStop`: the second door and `/api/stop`; the card has no stop
  of its own).
- The progress is drawn from `status.run`: the state and why in words, the part, the batch, the current op, the warnings, the beliefs (Z is a
  timed model that nothing reports, R has no feedback, the part check is off), the presence line and the residual note, which is always visible.
  A console-lost pause that is still `pausing` is worded as what it is: «اجرا بعد از قطعهٔ جاری می‌ایستد و تا آن موقع ماشین هنوز حرکت می‌کند. چیزی متوقف نشده است» (the machine is still moving until the boundary; nothing is stopped).
  While the run is `running` or `pausing` the page polls `/api/status` every 250 ms **also when the tab is hidden**; the 250 ms poll and the page's
  1 s poll share one in-flight guard, so two are never in flight together and a slow server is not asked for more than it answered.
- The page's own routine moves (`startAutoJob`, `stepAutoJob`, the browser's route test, `vcalRun` and the calibration changes) are refused on the
  page while the server's run holds the machine (running, pausing or paused), and the start is refused while one of them is going. Nothing is sent
  in either case.

⚠ **Residuals, as above and unchanged by this step.** The E-stop is single-channel and needs a person; there is no external device monitoring
(EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft limits live only in this host); racking (Y1 against Y2) is
undetected; the vendor boards acknowledge nothing, so a Z height, an R angle and a vacuum are beliefs; no software stop is proven to reach the head
board's Z lifts, and the effect of `106r` on a Z lift is unproven, so a stopped run may leave a nozzle down. The busy gate keeps THIS server from
adding commands to a machine a run is commanding; it does not keep another program, the vendor's, from doing it. **The first real run of each mode
happens only with hamed present and a hand on the E-stop.**

## Deviations from the plan text, and why

- **More codes than the plan lists.** Problems `plan_invalid`, `cycle_unreadable`, `feeders_unreadable`, `feeder_disabled`,
  `depth_not_below_home`, `part_check_unavailable`; warnings `taught_old_datum`, `air_depth_unknown`, `thickness_nominal`.
  Each guards a case the listed codes did not cover (an unreadable file would otherwise have been reported as a missing
  feeder; a disabled feeder is one the cycle will not advance; a plan that asks for the part check must not look like a
  plan that has it). Route refusals `run_plan_body`, `run_plan_unavailable` and `run_plan_failed` likewise.
- **`skipped`** is an optional plan field (the plan text has the page "list" the bottom-side parts without saying where).
- **Mode applicability.** `feeder_kind_unknown` and `feeder_depth_unknown` only in the modes that pick; `k_r_assumed` only
  when R turns. In `air`, an unknown depth is `air_depth_unknown`.
- **Batches may cross boards on the server**, while the page keeps them within a board.
- **`Get-PlaceDepth` is a wrapper** over the new `Get-PlaceDepthOnPlane`, so the board surface is fitted once per plan
  instead of once per placement.
- **Positions are capped at 500** in the answer, findings at 25 per code, so the answer's size is bounded.
- **`part_check: on` is accepted by the shape** and flagged by the check, so a plan from a later page keeps its meaning.
- **"Sends nothing"** means no datagram to a board and no motion. The gantry gate reads `?IDLE(0)` and `?IDLE(1)` from the ZMC (a
  query that moves nothing), as every motion gate does. A test replaces that call; none talks to a machine address.
- **`job.sha256`** is defined here as the SHA-256 of the page's canonical job text, since the plan names the field and not
  its content.
- **`fiducials`** is a record; the correction is already in the placements.
- **Review of 2026-10-22.** `Sync-Hardware-State` is out of the route (above). The check polls for a STOP. Two problems were added
  for the gantry board (`gantry_board_restarted`, `gantry_board_silent`), both in the modes that pick only. References are
  compared exactly (`R1` and `r1` on one board are two parts), the same way on both shells. A reject drop depth is checked with
  and without a nozzle's tip delta. The page's package-name guess is conservative. `fiducial_old_datum` is judged by the shared frame comparison
  since P1 (a fiducial stores a datum id and no source, so a stable `sh-` id says it came from the home switches and a random one with no source cannot be told from another frame); its text carries `stale_why`, and no field was added.

### Step 18, and why

- **A STOP found a race that was already there.** The sweep that raises the second door inside a primitive found a Z frame sent
  AFTER a STOP the door accepted while `Move-NozzleZ`'s gate was reading `?IDLE` from the ZMC. `Move-NozzleZ` now asks
  `Get-StopRefusal` once more, last, before it builds the frame. The instant between that check and the send is still open, and so is
  an in-flight MOVE or datagram: only the E-stop closes those. Recorded in `docs/SAFETY-RESIDUALS.md` (2026-10-22).
- **Refusals are classified by what they name**, not by the primitive's first word: a ZMC that has stopped answering shows up as the
  gantry gates' own words ("Gantry moving", "Axes still moving"), so those are `zmc_not_answering` when the link is down or the last
  call got no return code; a datagram that did not leave this PC is `frame_not_sent`, and a head board that does not answer the ping
  is `head_unreachable`.
- **`run.end` `stopped` and `interrupted` are events only.** The store's run table has no value for them (its CHECK allows `completed` and
  `cancelled`); a stopped run stays open there until it is abandoned.
- **Resume does not "re-issue the current absolute target".** A pause is only honoured at a boundary, where the gantry has arrived, so the
  next op is the next absolute move, issued from where the gantry stands; nothing is repeated, and a test requires exactly that.
- **The tests are five files, not one**, so that each stays inside the runner's 300 s limit.
- **A faulted run can end `completed`** when the fault arrives with the next tick and only the final boundary is left (a head board's
  report, a limit token); it is seen on the next tick, with no run left to stop.
- **Pause is honoured only at the three boundaries of a placement pair that are not the last**; a request after the last one lets the
  run complete.
- **Review round 4 (2026-10-22) changed four things from the builder's first version.** (1) A resume used to take the limit count it
  found as the new baseline and journal `limit_tokens_during_pause`; it forgives nothing now (above). (2) R turns of the run passed
  only `Move-NozzleR`'s STOP gate; they pass the manual routes' gate, and an R turn made by anything else is `r_changed`. (3) The
  answer to a STOP carried the run as `running`; the stop core refreshes the block last. (4) An unreadable checkpoint was overwritten
  by the next run's first checkpoint, and the evidence with it; it is kept under a name of its own and blocks the next run until it is
  abandoned. Also: `Start-Run` writes a pending end out first, and `air_hover_low` is a warning.

### Step 19, and why

- **The presence clock is the model clock and the stamp is taken when a request is queued, not when it is served.** A page that is waiting
  behind a 2 s ZMC call is still looking. A poll of `/api/run/status` counts as well as `/api/status`, by any verb. Only a RUNNING run is paused
  for it (a pausing run is already pausing, and a paused one is not moving).
- **The busy allowlist is default-deny under `/api` and is decided by path only**, ignoring case and the verb, and `/api/arm` is let through unless
  it arms. The plan lists `/api/arm?on=0`; an arm during a run would command the drives under a run that checked them.
- **The refusals carry more than the plan says.** `Send-Refusal` takes a code and extra fields, and a start refused by the check carries the whole
  list (`check`), because the page has to show every problem, and a start refused for another reason carries the status block (`run`).
  Two causes were added to the journal's classifier for the new refusals (`run_busy`, `run_refused`), and the version moved to 17.
- **`first_run_done` is set when a run completes**, which the plan does not say. A first run that stops leaves the page asking for a hand on the
  E-stop at the next start, the safe direction. It is the executor that writes `cycle.json`, with a read-back check, and a file that cannot be
  read or written is left as it is.
- **The page offers all three modes**, as the plan says, and the server refuses two at the start. (First build: the operator was asked the confirms
  first and then told the mode was not built. Review: the page reads `modes_built` and greys the two out, and the start refuses before the marks are
  read; see below.)
- **The page's routine moves are refused during a server run**, not only the server's routes: the busy gate cannot stop the browser from
  starting a loop that would send a request every second; the guard stops it at the source (`prdRunHeld`), and `scripts/test_vcal_page.mjs` and
  `scripts/test_run_page.mjs` call each routine they list with the run held and require that nothing is sent (a routine they do not list is not
  covered).
- **Review of 2026-10-22 (step 19) changed these things from the builder's first version.**
  (1) The origin check, the read-only test of the request queue and the busy gate decided "is this under `/api`" with a case-sensitive
  `StartsWith`, while the routes ignore case: `Test-IsApiPath` now decides it in all three (the origin check's was an old bug; with the old prefix test, an upper-case
  `/API/RUN/START` from another origin started a run in the HTTP test). (2) A resume compares the three data files with the run's start (`run_files_changed`).
  (3) `/api/calibration/get` writes nothing while a run runs, and the plan check reads no ZMC flag in that state. (4) `pause_requested` is
  true only for a running or pausing run, a completed run clears it, and a pause that is over resets `pause_reason`. (5) The page reads
  `modes_built` and refuses a start for a mode the server does not run, or when it cannot tell, before it moves the gantry for the marks (the
  first build read the marks first); a `pausing` console-lost run is worded as one still moving. (6) The presence is worded as what it is, a
  liveness hint (above), and the page no longer draws the silent time. (7) `Set-RunFirstDone` records why `cycle.json` could not be written
  (once a minute) and refuses to replace a file it cannot read. **Not done, and why:** `/api/run/check` is not refused while busy; an existing
  test requires that it be served, and its facts now make no ZMC read, which is what made it a hazard (a refusal would also be a weaker
  check, not a stronger one). A presence token that only the page holds was not built either: the plan's presence is a poll, and a token
  would be a second thing to keep honest; the wording says what it is.
- **The test of the loop is a test of the real loop.** `scripts/test_cycle_http.ps1` extracts the last `while ($listener.IsListening)` statement of
  `webui-server.ps1` and runs it on a real listener with a client in a runspace, so a change to the order of the loop's checks fails it; the
  ZMC and the boards are the simulator's.

### Step 20, and why

- **One nozzle at a time.** The plan's ops are per placement and the vendor's pick is a burst of up to twelve frames; this build picks, carries and
  drops one part per placement, so at most one nozzle holds a part and the overlap rule has one nozzle to reason about. The batch size still groups
  the pause (a pause is honoured after a placement; batches are the page's grouping and the preflight's unit). A faster pick (several nozzles per
  feeder visit, the vendor's burst) is a decision for after the first real pick run, not something to inherit.
- **The tests are two new files, not additions to `scripts/test_cycle_sim.ps1`**, which already takes several minutes of the runner's 300 s:
  `scripts/test_cycle_pick.ps1` (functional, about 30 s) and `scripts/test_cycle_pick_sweeps.ps1` (the STOP sweep, about 100 s). `scripts/test_cycle_sim.ps1`
  was reshaped where it was false by design (below). Every test the plan lists is in the two files, and the plan's "STOP at every k" is the second.
- **Checks reshaped, none weakened.** `scripts/test_cycle_sim.ps1` said the executor calls no vacuum, blow, feeder or lamp function and reaches
  hardware through exactly four primitives; that is false by design now. It says instead that it reaches hardware through exactly nine, that each
  is called from the call sites it names and no other, that nothing it calls names the pump, and that a reading of the server's call graph
  finds the nine and `Test-AxesIdle` and nothing else (all stricter than the denied list they replace, which named five functions). The residual
  comment list grew by three functions, and `10188q` joined the frames the executor's code may not contain. The "modes this build does not run" test
  lost `pick_to_reject` and gained a test that it starts; `scripts/test_cycle_http.ps1` and `scripts/test_run_page.mjs` expect `modes_built` to be
  `air,pick_to_reject`; the page test pinned four executor warnings and now pins six (`advance_after_pick`, and the review's `previous_run_held`).
- **`vacuum_off` is held back while a STOP is pending.** Not in the plan; found by the sweep: between the instant the second door accepts a STOP and the
  tick that carries it out, a `vacuum_off` op could run and drop a held part at the reject station. The plan says a stop leaves the vacuum as it is;
  the server's `Send-VacuumFrame` refuses an OPEN under a stop but lets a CLOSE go (a stop must be able to close things), so the executor decides it.
- **The drop depth is the depth as taught.** The tip delta is not added (the plan says "the drop depth"); the plan check refuses a station whose
  depth exceeds `z_max` with or without the delta.
- **`advance_after_pick` is a new warning.** A feeder of the plan whose `advance` is `after_pick` is not stroked before its first pick, so the first
  part is the one the tape already presents; the run cannot see it and says so.
- **A pick start is refused over a part the machine may still hold, and a head reset moves the vacuum belief (step 20 review).** Not in the plan. The plan
  says a stop leaves the vacuum as it is and leaves the part held; nothing said what the NEXT run does about it. It would have gone on to press that part
  into a pocket. The refusal `nozzle_holds_part` and its two ways out are above; the head reset's belief was a bug of the vacuum bookkeeping that the refusal
  and the resume's watch both read. Belief only: the board is never asked.
- **The after-pick stroke follows the move to the reject station (step 20 review).** It used to be asked for with the head still stopped over the feeder.
  Margin, not clearance: no distance is measured.
- **The lamp is switched off only by a run that completed, and only in a pick mode.** The plan says "at the end of a run"; an air run sends no
  gantry-board frame (its frames list is pinned by the tests), and a run a stop ended sends nothing after the stop.
- **The blow cannot be enabled, so it is not run.** The blow valve's polarity is unproven; the server refuses to read `blow.enabled: true`. The blow
  ops are built and tested (through the plan's facts, which is the only way in) and never reachable from a file or a route. The cycle sends no
  `10<t>Q`: the blow time is the host-side gap of the pair only, and the board's copy of it is not set.
- **The stop core does not update the `valves` belief of a blow pair it closes** (pre-existing; `webui-server.ps1` is not touched here). The test
  prints it as a note and does not assert it. Recorded in `docs/SAFETY-RESIDUALS.md` (2026-10-22, plan step 20).

### Step 21, and why

- **The placement is counted when its vacuum-off leaves, not after R is back.** The plan lists `cycle.place` after the R turn is undone. There is no `record`
  op in a production run: `vacuum_off` writes the ledger, the checkpoint and `cycle.place` in the step the frame leaves, so that nothing can fall between a part being
  let go and the books knowing it. (A stop in the next three ops, `z_up`, `wait_z`, `r_back`, then finds the placement placed and the nozzle off the held list, which is true.)
- **A fourth ledger state, `releasing`, written BEFORE the vacuum-off frame.** The plan has pending, held and placed. A server that dies after the frame left and
  before the next checkpoint would forget a part it may have let go, and the recovery would place a second one on the same pad. So the checkpoint says `releasing` first; after a
  restart a `releasing` placement is counted placed and **unverified** (`outcome: placed_unverified`), never repeated, because the other error is the one nobody sees.
- **A recovery never places a held part; it carries it to the reject station and picks another** (the plan's rule, and the reason it is the safe one). A stop before the
  vacuum-off returns the placement to pending; the held part was picked under a stop, nothing says it is still on the nozzle, and the part check that could say so is
  step 22's. Carrying it away rather than finishing its placement is right whatever the part's true state. It costs one part per held nozzle.
- **The reject station is required only by a recovery that holds a part** (`held_no_reject`, and the page's «نازل‌ها خالی‌اند» is the way out), not by a production start.
- **The resume of a stopped run is refused by the plan check before the preflight does** (`run_check_failed`, `gantry_not_ready`), not by `not_armed`. A stop disarms and
  forgets the datum, the plan check reads those facts, and the check runs first. Tests that expected `not_armed` were reshaped to this; the refusal carries the check's brief
  (a `check` field, new on the resume route) and says "the run was not resumed" rather than "it was not started".
- **`head_reset_keeps_held` also applies to a PAUSED run's held parts**, not only a stopped one's. The run's watch refuses that resume (`vacuum_changed`) if a vacuum was closed.
- **The page asks about a held part before the head reset and «همهٔ وکیوم‌ها خاموش» too**, not only before Reset: all three send `00<n>q`. It reads `cycle.json` for the keeps-held switch
  instead of the status block carrying it (the block stays what the run knows). The confirms are confirms, not blocks, as the plan says. The per-nozzle valve buttons (vacuum close, blow
  open), the purge and the vacuum calibration's release had none in the first version of this step and ask the same confirm since its review (`prdValveHeldConfirm`).
- **The simulator tests are four files and a shared library, not one**, so that each stays inside the runner's 300 s: `scripts/test_cycle_place.ps1` (functional), `scripts/test_cycle_place_sweeps.ps1`
  (the stop after every op, recovery A), `scripts/test_cycle_place_sweeps_released.ps1` (recoveries B and C at every stop point after which a part is held) and `scripts/test_cycle_place_stops.ps1`
  (the stop inside a primitive, the restart, the second stop, the place leg and the unwritable checkpoint), with `scripts/lib/place_sweep.ps1`. The stops file takes every stop point that
  follows an op that holds a part or lets one go and every (2n)-th of the others at the default `-Stride 3`; `-Stride 1` takes all.
- **Review of step 21 (2026-10-22): the held part's position is `to_place` from the moment the carriage is sent to the pad.** A part let go after that, with no Z frame yet, may lie on the pad,
  and picking a second part for it is the error the books must not make. The marker is written ahead of the move, judged by the move's own timing with a 150 ms margin (`leg_margin_ms`),
  read as "may be over the pad" when there is no timing (a restart); a recovery carries the stopped run's R zeros and limit baseline so a turn by hand or a limit report still refuses it;
  a checkpoint that cannot be written ahead of a place command sends nothing and faults the run (`checkpoint_not_written`); and a fresh start over a resumable production run is warned
  (`previous_run_resumable`) and asked on the page, not refused.
- **Checks reshaped, none weakened.** Tests that pinned "production is not built" (`modes_built` is `air,pick_to_reject`, `run_mode_unavailable` for production, a stopped run is
  `run_not_resumable`, the page greys «تولید» out, the executor's warning list) were reshaped to the built state, each stricter than before: the resume refusals name their code and
  their problem list, the sweep asserts the whole recovery. One mutant, `Complete-RunCarry` leaving a placement `held`, is observable only in memory and is caught by a check in
  `scripts/test_cycle_place.ps1` that reads the run's books at the instant the carry's vacuum-off completes.
- **New journal kind `cycle.reject`** (`docs/JOURNAL.md`); `run.start` carries `kind` and `mode`; `CLASSIFIER_VERSION` is 18 (the registry grew; no classifier rule changed, no stored row changes cause).

## Not built

- The AOI at the end of a run. `docs/AOI.md` describes the top camera's check of every placed part (present, where, turned how, and accept / reject / review for the board), which the operator starts from the runner tab after a run (① on the bare board before placing, ② afterwards). **The cycle does not start it, wait for it or read its verdict**: a production run never knows whether the board it finished is acceptable. Running ② automatically when a run ends, and recording the board's verdict in the run's record, needs PowerShell tests (`pwsh` was not available when the AOI was written). The AOI is not a safety function, and its numbers come from synthetic pictures.
- The part check (step 22). A production run places with it off and says so: every placement is `placed_unchecked`, and nothing on the machine can tell a part on the pad from none.
  **Production has been run on the machine simulator only: no run has ever been made on the machine, and the first one is made only with hamed present and a hand on the
  E-stop, with the vacuum pump started by him (the cycle never switches it).** Nothing here was verified in Windows PowerShell 5.1 or in a real browser, and the Persian wording has not
  been read by a native reader.
- Anything that senses a held part, a nozzle's height or an R angle: `held` is what was commanded. A recovery carries a part to the reject station that may not be there, and counts it
  rejected all the same.
- Whether the vendor's reset (`101w`) is complete with `00<n>q` left out (`head_reset_keeps_held`): hamed's to observe before he turns the switch on. And whether a stop raises a nozzle
  that is down (`106r`): unproven, so a recovery may move the gantry with a nozzle that was never seen to rise.
- The blow in a run: unreachable (the polarity is unproven), tested only through the plan's facts. The board's copy of the blow time (`10<t>Q`) is
  never sent by a run.
- Anything that senses a pick: a part, a vacuum, a feeder that advanced. `held` and `picked` say what was COMMANDED. A run that picks a part
  nothing can see is a run that may carry nothing to the reject station, and says `test_reject` all the same.
- A liveness check of the gantry board that is more than the server's hearing of it. The check cannot say whether the vendor gantry
  board is answering: it acknowledges nothing. What it reads is what the SERVER heard (a second announcement, a position stream gone
  quiet); a board never heard this session is not flagged. Step 18's preflight and watch use exactly that.
- Polling inside the JSON parse, the file reads and the ZMC calls. A STOP waits for each of those (a ZMC that hangs holds the
  gate for up to two seconds).
- ~~A datum id on the board origin~~ **Closed for origins taught from 2026-11-11 (P2), not for the run's check.** The board origin now
  stores the frame it was taught in (`board_origin.frame`: `datum_id`, `datum_source`, `taught_at`, from the status the page held at the
  press) and the page compares it with the frame in force by the same one comparison as every other taught point
  (`datumFrameVerdict`, the DFR block): a different frame is a red chip on the origin card, a line on the run card, a line in the start
  question and a line in the banner after a load. **Never a refusal and never a re-base:** nothing is shifted, cleared or re-taught by it.
  What stays open, in this order:
  1. **The run plan does not carry it.** The plan's schema is strict (`rplJobText` is deliberately untouched), so `/api/run/check` and
     the executor do not see the origin's frame, and a run started with the origin in another frame is warned about by the page only.
     A second page, or a script, that starts a run sees no warning.
  2. **An origin taught before P2 has no frame** and says «مرجع نامعلوم»; the page does not invent one for it. Teaching it again stores one.
  3. **The frame is a belief, and the origin is TAUGHT.** The origin is the top camera centred by eye on the CAD zero, with the datum the
     status named at that moment. «The same frame» means the same Home corner to within a repeatability that is **NOT MEASURED**
     (`docs/CYCLE-DATA.md`, the reference check); it does not say the origin is still where the board is.
  4. A job file edited by hand, or written by another tool, may carry a `frame` that was never true. The page reads it as written.
- Anything measured on the machine. Nothing here was run on the machine, in Windows PowerShell 5.1, or in a real browser,
  and the Persian wording has not been read by a native reader. The HTTP test runs on pwsh 7 on Linux with a model of the three
  controllers; the page test runs in a stand-in DOM. How long a poll or a STOP takes on the real machine, and whether a real
  `HttpListener` on Windows PowerShell 5.1 orders its queue as the loop assumes, is not measured.
- A pause that waits for a boundary is not a quick one: a long placement (a slow R turn, a long gantry move) is finished first.
  «مکث» is not a stop; STOP is.

## The placement job: autosave, named jobs, the origin's frame (P2, 2026-11-11)

The job the run plan is built from (the parts, their feeder and nozzle, the taught board origin, the flips, the panel, the fiducials) used to live only in the page. It now reaches the disk by itself and
comes back at start-up. **None of it moves anything or sends a datagram**; routes, files, limits, refusal codes and the decisions for hamed are in `docs/CYCLE-DATA.md` («The placement job»). What a run needs to know:

- **The plan is unchanged.** `buildRunPlan` and `rplJobText` are untouched: the plan carries no origin frame, no job name and no slot, so `/api/run/check` and the executor behave exactly as before P2.
- **Autosave is off while a run runs** (every write route of the job is refused with `run_busy`, like every route that writes a file); the page shows that and saves what changed after the run, **waiting for the run to end rather than retrying on a timer** (the server journals every refused write). Nothing is lost while it waits: the page holds it, and closing the page with a change not on the disk makes the browser ask first.
- **The origin's frame is a warning, never a gate.** If the origin was taught in another frame than the one in force, the page says so on the origin card, the run card and in the start question; the run is not refused and nothing is shifted. A
  script or a second page that starts a run sees no warning (the plan has no field for it). The page also **asks at the nine places where it uses the origin** (it moves the gantry to a point worked out from it, or stores a number worked out from it): a question the operator can always answer «go on», asked once per kind of use, never a refusal. ⚠ That is a belief-check on a taught origin, not a safety function.
- **«Same frame» is never said alone:** every visible line that says it also says how closely Home repeats (**NOT MEASURED** until P1's reference check has measured it).
- **«Replace with this page» keeps what it replaces:** the disk's version is copied to `jobs/.kept/` first, and nothing is written if that copy cannot be made.
- **A job taught before P2 says «مرجع نامعلوم»:** its origin has no frame and cannot be compared.
- **Loading never clears a taught origin silently:** a load that would replace or clear it asks first and names it.

## The frame and the reference check (P1, 2026-11-11)

A datum from the home switches now has a stable frame id (`sh-` and ten hex digits of a signature of what places the counter's origin) and a separate `datum_event_id` that is new at every Set-Datum. The run's check, its watch, its warnings (`fiducial_old_datum`, `taught_old_datum`, each with `stale_why`) and every other consumer ask one comparison, `Get-DatumFrameVerdict`. The watch still compares the EVENT, so a datum taken during a run stops it. `POST /api/frame/check` is a read-only reference check that measures how closely a Reset repeats; **until it has seen 5 distinct Resets the homing repeatability is NOT MEASURED**. Everything about it, the verdicts, the signature and the decisions left for hamed is in `docs/CYCLE-DATA.md`, «The frame and the reference check»; the safety entry is `docs/SAFETY-RESIDUALS.md`, 2026-11-11 (P1).

## The board side: file import, board-reach per part, the nozzle route test (S4, 2026-11-11)

The owner (2026-11-11): the head board is out for repair, so the machine works with the gantry (X/Y) and the top camera only. S4 makes the **board side** of the job usable and checkable
under that condition: a placement file is read strictly, every part says whether the gantry can put each nozzle's tip over it, and the operator can walk the gantry to the parts one at a
time and LOOK. **None of it adds a datagram**: the only thing S4 can send is the existing, guarded `/api/nozzle/go-tip` move that the placement tab's «بردن نوک نازل روی این قطعه» already sends.
Routes, files and the decisions for hamed are in `docs/CYCLE-DATA.md` («The board side (S4)»); the safety entry is `docs/SAFETY-RESIDUALS.md`, 2026-11-11 (S4). What a run needs to know:

- **The run plan is unchanged.** `buildRunPlan`, `rplJobText` and the plan's data model are untouched; `/api/run/check` and the executor behave exactly as before S4. The import produces the same component records as the old one (`ref, val, pkg, x, y, rot, side, skip, feeder, nozzle, verified`).
- **The import is strict and previews first.** A pure parser (`impParse`, in the `IMP PURE` region of the page, run alone by a node test) reads CSV, KiCad `.pos` / CSV, Altium, EasyEDA / JLC and generic files:
  the delimiter is detected (comma, semicolon, tab, runs of white space); quotes follow RFC 4180; headers are matched by synonym; a unit (mm, mil, inch) is read from the file's own header or comment where there is one (a file that names none is read as mm, **said in a warning and not gated**: decision 6 in `docs/CYCLE-DATA.md`) and **the operator chooses it in the preview**; a cell with its own unit (`10mil`) is read in that unit and the preview says so; a row whose X or Y is not a number
  is **refused with its line number, never read as 0**; a duplicated reference designator is reported; «bottom» is an exact match, not any layer name that contains «bot». Nothing of the job changes until the operator presses «وارد کردن». The preview says that the import **«جایگزین چیدمان فعلی می‌شود؛ نسخهٔ قبلی در تاریخچه می‌ماند»**, and that sentence is shown only
  when it is true (`impHistoryState`): the job's own autosave writes the version being replaced first, so P3's history holds it; when autosave is held, failing or blocked by a run, the page says so and asks, and on a page with nothing in it it says there is nothing to replace (no earlier version) instead.
- **The import never touches what the operator taught.** It replaces the list of parts, the selection and the job's name. It does **not** touch the board origin, the flips, the panel, the marks' taught positions, or any feeder or nozzle value, **unless the operator ticks the box for it**: «مارک‌های برد را از ردیف‌های مارک (فیدوشیال) فایل بگیر» (the box starts ticked only when the file has fiducial rows **and** no mark is defined yet, which is what the old import did where that harms nothing; with marks already defined it starts unticked and says so) and «فیدر و نازل قطعه‌های هم‌نام … را از چیدمان فعلی نگه دار» (carry over, always starts unticked).
- **A reach column in the placement table.** «گانتری روی برد»: for each part and its nozzle, can the gantry bring that nozzle's tip over the part's place on the board? The arithmetic is the one the run check applies (`G = P - top_link - offset_n` against the soft limits, a limit itself inside), P being the page's own board-to-machine point on each placed board of the panel. Four states in words and colour (`✓ می‌رسد (پیش‌بینی)` is in the neutral text colour, **not green**: it is a prediction, not a check; and the mark does not look at the origin's frame, it says when that frame is not the current one and blocks nothing): `✓ می‌رسد`, `⛔ بیرون از حد <محور> <پایین|بالا>: <n> mm` (the limit missed by most, by how many mm), `؟ نامعلوم: <why>` (no origin, calibration not read, no `top_link`, no limits, no offset for the nozzle, a coordinate that is not a number) and a dash for a part that is not judged (left out, bottom layer, no nozzle yet). It reads; it refuses nothing.
- **A nozzle route test on the placement tab** (card «تست مسیر نازل روی برد»): for the chosen list of parts (all placed parts in table order; one part for each nozzle in use; or the parts of one nozzle) and a board of the panel, **one click is one part**. «بردن نوک نازل» on a row, or «قطعهٔ بعدی فهرست (یک حرکت)» (which only chooses the first row nothing has been tried for), goes through **`tipGoPartRun`**, the same function the table's own button uses:
  the server's tip preview, the soft limits (a target outside them is not sent), the question when the pocket's datum or the nozzle's offset is in doubt, ONE `POST /api/nozzle/go-tip`, and the wait for the controller's counter to stand on the target. No loop, no timer, no Z, no valve. «نمایش نوک (بدون حرکت)» is the preview alone.
- **What it shows is labelled as what it is.** PREDICTED: where the gantry has to stand and that the tip is then over the part. READ: the controller's counter after the move (a reading of where the gantry was told to be). LOOKED AT: the operator's «با چشم (نظر شما)» answer, kept in the page's memory only, never counted as a measurement and **never written** to the job, the calibration or the cycle file. A result goes stale (and says so) when the part's place or nozzle changes after the move, and is kept per part (two rows with one name never share an answer). **A move whose command was sent but whose arrival was not seen is not «نرفت»**: the row says the result is unknown and «قطعهٔ بعدی» refuses to start until that row is pressed again or the results are cleared (the page's belief about its own request, not a reading of the gantry).
- **A part whose own coordinate is not a number is never sent or planned** (`null`, an empty string or a numeric string would have been added as 0 or as text by the board-to-machine conversion): the tip route refuses it before asking anything (the card and the table's own button), the run plan is not built for it («… قطعه مختصاتش عدد نیست …»), the camera visit, the single-part preview and the AOI tour refuse it, and the reach mark says «نامعلوم». Fixed in S4 and extended in its fix round.
- **It is marked and guarded as every page-driven motion is.** `nrtGo` is wrapped in `pageMotion` (a plan of the 0201 card refuses it), the two buttons that can move the gantry («بردن نوک نازل» and «قطعهٔ بعدی فهرست (یک حرکت)») carry `data-motion` (the ⚠ mark in the markup), and it is refused while a go-tip or a feeder visit is already in flight. The preview, the «با چشم» buttons and «پاک‌کردن نتیجه‌ها» move nothing and carry no mark.

⚠ **Not a safety function.** A «می‌رسد» mark is a prediction from `nozzle-calibration.json`, the taught origin and the marks, not a clearance; the route test moves the gantry only through the existing guarded route and **nothing says the tip arrived over the part: look at it**. Standing residuals, unchanged: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers (nothing stops this machine automatically except software that may itself have failed); no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in this host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven. The homing repeatability is NOT MEASURED.
- **A rounding the two sides do not share.** The server rounds a run plan's `G` to the micron (.NET half-to-even) and the go-tip route sends the unrounded point, so a part within about a micron of a limit may be told differently by the mark and by the route; the card says «⚠ حساب صفحه با هدف سرور … فرق دارد» when the page's point and the server's target differ by more than 1.5 µm.
- **Tests:** `scripts/test_placement_import.mjs`, `scripts/test_board_reach_page.mjs` and `scripts/test_nozzle_route_page.mjs` (counts, what they pin, and the mutation check: `docs/CYCLE-DATA.md`, «Tests», and `docs/SAFETY-RESIDUALS.md`, 2026-11-11 (S4)).
- **Not verified:** a real browser, Windows PowerShell 5.1, the machine. The Persian wording has not been read by a native reader. The hardened reader is in `webui/index.html`; `webui/placement-studio.html` keeps its old naive `parseCSV`.

## The bottom camera's centre, a fiducial correction that goes stale, and the demonstration page (H3, 2026-11-11)

H3 changes **no run, no plan and no executor step**: `/api/run/check`, `buildRunPlan` and the executor behave exactly as before, and it adds no datagram. It concerns three things a run's numbers depend on. The head board is out for repair, so none of it touches Z, rotation or vacuum. Routes, files and the decisions for hamed are in `docs/CYCLE-DATA.md` («The bottom camera's centre … (H3)»); the safety entry is `docs/SAFETY-RESIDUALS.md`, 2026-11-11 (H3). What a run needs to know:

- **Every nozzle offset is worked out from `bottom_camera_center`, so the centre's frame matters to every pick and place of that nozzle.** Every writer of the centre now **stamps what it knows with the datum it was taught in, and stores the centre unsigned when it does not know** (the page's whole-file save too: the server stamps it, once, when the numbers change and the centre carries no stamp of its own; it never trusts the page's stamp; a centre saved with no datum in force, a placeholder, or a copy that carries a stamp is stored unsigned: the writer table is in `docs/CYCLE-DATA.md`). A centre with **no stamp** (taught before this, or stored unsigned) is shown as «بدون مهر قاب» (**unsigned**): used as it is, never refused, never called another frame; teaching it again is a **re-teach** (nozzle 1 on the image centre first, then «⌂ ثبت مرکز دوربین», which replaces the saved centre with where the gantry stands).
- **A verdict is shown, never a refusal.** `move-to-bottom-cam` answers with `bottom_cam_frame` (same / other / unsigned / no datum, and a Persian sentence) and moves exactly as before. The page asks **one** question before a move, and before an offset for a nozzle other than 1 is written, **only when the centre was taught in another frame than the datum in force**. «Same frame» means the same Home corner and always says that Home's repeatability is NOT MEASURED. **A run is not gated on it**; the run plan does not read the verdict, and neither does the camera service's part-check station (centre minus the nozzle's seed offset) nor the 0201 plans fed from the page's copy of the calibration: they use the centre with no verdict or question.
- **A fiducial correction is forgotten when the conveyor takes the board in or out or a rail's width is adjusted** (as it already was for a new origin, new flips, a real panel change, a mark change and a change of the way of reading), so the next run reads the marks again. The card shows when the marks were read, and the «position confirmed» line says when a correction was in force. There is no age limit and nothing is refused for it.
- **`webui/placement-studio.html` (at `/legacy`) is a demonstration** with no connection to the machine and invented numbers: it carries a Persian banner at the top of the window saying so (it takes the height its text needs, so none of it is cut on a narrow window), and the console's link says «نمایشی، بدون اتصال به دستگاه». Nothing in a run reads it.

⚠ **Not a safety function.** A frame verdict says which frame a coordinate was taught in, not that it is right, and the stamp is the datum in force when the server received the save. A stale second tab with no stamp of its own is stamped current (documented, not closed). Standing residuals, unchanged: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers (nothing stops this machine automatically except software that may itself have failed); no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in this host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.

- **Tests:** `scripts/test_calibration_file.ps1`, `scripts/test_stop_during_waits.ps1`, `scripts/test_supervision.ps1`, `scripts/test_frame_page.mjs`, `scripts/test_vcal_page.mjs`, and the new `scripts/test_fid_stale_page.mjs` and `scripts/test_studio_banner.mjs` (counts and the two mutation checks, 62 and 65 breakages: `docs/CYCLE-DATA.md`, «Tests», and `docs/SAFETY-RESIDUALS.md`, 2026-11-11 (H3) and (H3, fix round)).
- **Not verified:** a real browser (the banner's look and the `confirm` dialogs were not seen), Windows PowerShell 5.1, the machine. The Persian wording has not been read by a native reader. The camera tab's page keeps its old naive `parseCSV`; the hardened reader is in `webui/index.html`.
