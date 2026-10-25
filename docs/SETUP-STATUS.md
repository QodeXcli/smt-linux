# Startup checklist («وضعیت راه‌اندازی»)

Setup stages, step 1. A read-only card in the Production tab, above «اجرای چرخه روی سرور», that says
which start-up steps the server can see as done, and which it cannot see at all.

- Route: `GET /api/setup/status`, answered by `Get-SetupStatusAnswer` in `webui-server.ps1`.
- Answer: `{ stages, summary, generated_at }`. Each stage is `{ id, group, title, state, detail, action }`.
  A read that fails answers with `stages: []` and a `problem` text, never an `error` key (the page treats
  `error` as a refusal). The page keeps its last list and shows the problem above it.
- Page: `setupRefresh()` in `webui/index.html` (block between `SETUP-STATUS BEGIN` and `SETUP-STATUS END`).
  It is read when the Production tab opens, after Reset, the sensor check, the Z zero, the head reset, a feeder
  change, a job save or load, and a board origin, and on «به‌روزرسانی». The read time (`generated_at`, in the
  browser's clock) is shown under the list. **Known staleness:** the card is not read again after a calibration
  save or after a run ends, so it shows its last read until one of the reads above or «به‌روزرسانی» is made.
- Tests: `scripts/test_setup_status.ps1` (the server's own functions, the route and the homing-wait branch),
  `scripts/test_setup_page.mjs` (the card), `scripts/test_calibration_file.ps1` (the phase the save route accepts or
  refuses), `scripts/test_runout_phase.mjs` (the phase the runout test computes), and `scripts/test_run_busy_allowlist.ps1`,
  `scripts/test_production_counters.ps1` and `scripts/test_run_page.mjs`, which the route goes through. The air-run
  ledger's one writer and its one reader are checked in `scripts/test_cycle_sim.ps1` (section 13) and
  `scripts/test_setup_status.ps1`.

## What it is not

- **Not a safety function.** Nothing in the route or the card stops, enables, arms, moves or interlocks
  anything. A `done` means a record exists in the server's memory or files. It does not mean the machine is
  in that state now. The E-stop is still single-channel and needs a person. The card does not replace the
  E-stop, the operator's check of the machine, or the `⚠` residuals in `docs/SAFETY-RESIDUALS.md`.
- **Read only.** The route takes no busy lock, writes no file, sends no UDP and no ZMC command, and changes
  no value in `$machineState`. The tests check this by hashing every file of the working folder, and
  `$machineState`, before and after the route runs.
- **One stop-path change, recorded.** The homing-wait branch of `Test-StopRequested` now answers a GET of
  `/api/setup/status` where it used to refuse it as busy. A STOP is still taken first and is never refused;
  section J of `scripts/test_setup_status.ps1` pins that order, with the counter file's reader counted.
  The branch reads only the small counter file and the small files, never `production-log.jsonl`. The change
  is logged in `docs/SAFETY-RESIDUALS.md` (2026-10-24, startup checklist, review). Nothing else in the stop path
  changed.

## Where it is served

- During a run: the busy allowlist (`$readOnly` in `Get-RunBusyRefusal`) lets `/api/setup/status` through, in
  any letter case, while a run is running or pausing. `/api/jog` and every other state-changing route are still
  refused as busy.
- During a homing or other wait: `Test-StopRequested` answers a GET of `/api/setup/status` and then keeps
  waiting. Other routes are still answered as busy, and the refusal is journaled as before. The answer is not
  journaled.
- A STOP does not supersede it: `Test-IsReadOnlyRequest` lists it as a read.
- Timing: with a log of 20 000 records, the answer comes in under one second (`test_setup_status.ps1`, section L,
  on pwsh 7). It is not measured on Windows PowerShell 5.1.

## The states

| state | colour | meaning |
|---|---|---|
| `done` | green «انجام شد» | The server has the record the stage needs. Says nothing about the machine now. |
| `partial` | amber «ناقص» | Some of the records the stage needs exist, or the record exists but is not the one the stage needs. The detail says which. |
| `missing` | red «انجام نشده» | The record the stage needs is not there. The action says what to do. |
| `not_sensed` | grey «حسگر ندارد» | The server does not read a sensor for it. The server does not guess. |
| `not_built` | grey «ساخته نشده» | The software for the check does not exist yet. |

Seeds never count as done. A calibration file that holds only the factory seed (`offset_source` starting with
`factory`, or `calibrated` not `true`), or a focus of `600` (the placeholder), is not a measurement.

## The 21 stages, in order

| # | id | group | rule for `done` / `partial` / `missing` |
|---|---|---|---|
| 1 | `datum` | start | `done` only when the datum was set by the home sensors (`datum_source` is exactly `switch_home`) and the homing method is `switch`. `partial` for any other source (the detail says how it was set, in words), and for `switch_home` with another method. `missing` when no datum is set. |
| 2 | `head_z` | start | **Never done.** Count of fitted nozzles (1 to `nozzle_count`, 8) whose height the server believes: homed, and not in `z_unhomed`. `partial` when some are, `missing` when none are. The detail says the height is the server's belief, not a reading from the head. The action gives the head reset, or the operator's zero when every nozzle was seen by eye. |
| 3 | `air_pressure` | start | **not_sensed.** The server does not read a pressure sensor. The detail says the source gauge is read by hand, and gives the last hand reading (`gauges.json`, typed on the setup tab's gauge card, `docs/CYCLE-DATA.md`) with its value, unit and time when one is recorded. A typed reading is not a sensed one, and changes nothing in the state. |
| 4 | `vacuum` | start | **not_sensed.** The server does not read the vacuum sensor. The detail says so, and counts the nozzles whose vacuum valve the server has commanded open, labelled as a belief (commanded, not read). |
| 5 | `top_cal` | start | `done` when all four top-camera matrix entries are finite numbers and the determinant `xx·yy − yx·xy` has an absolute value of at least 1.0, the test POST `/api/topcam/cal` applies. `missing` otherwise (a matrix is one fact, so there is no partial). |
| 6 | `bottom_cal` | start | Same rule for the bottom-camera matrix entries. |
| 7 | `top_link` | nozzle | `done` when the calibration file has a numeric `top_link` x and y (the imprint). `missing` otherwise. |
| 8 | `nozzle_offsets` | nozzle | Count of fitted nozzles (1 to 8) with a measured offset: `calibrated` is `true`, the offsets are finite, and the source does not start with `factory`. Count rule. |
| 9 | `nozzle_focus` | nozzle | `missing` when no nozzle is calibrated (the detail names the placeholder 600). Otherwise a count of the calibrated nozzles whose focus is a real value (not 600). A focus on an uncalibrated nozzle does not count. Count rule. |
| 10 | `nozzle_runout` | nozzle | Always `partial`. The wobble value is stored in the calibration file (`wobble_um`) when the table is saved, but the checklist does not judge it. |
| 11 | `nozzle_theta` | nozzle | **Never done (step 4).** Count of fitted nozzles (1 to `nozzle_count`, 8) whose `runout_phase_deg` is a finite number within 360 (the bound the save route applies). `missing` when none has one, `partial` when some do, and never `done`, even when every fitted nozzle has one. `runout_phase_deg` is written by the calibration page's four-point test (a convention: the save route checks the value and its bound, not its source). It is the direction of the nozzle tip's offset from the R axis at R = 0, in the camera image frame. The B3 axis session writes a different angle to `wobble_phase_deg` (machine mm, at the R of its first view); it is never counted, and the detail says how many such values the file holds. It is recorded only: nothing applies it to a rotation, its sign and its frame against the R axis are not verified on this machine, the R scale behind the four angles is assumed, and rotations still start from zero. The action names the calibration tab («🔬 کالیبره نازل») and asks, for each nozzle in turn, for the four-point test and the save. A save of nozzle 2 to 8 writes that nozzle's phase and offset; a save of nozzle 1 moves the bottom-camera centre and sets no offset. |
| 12 | `feeders_taught` | feeder | Count of the required feeders with a taught X and Y. Required: the feeders the saved job names, or all 80 when the job names none. Count rule. |
| 13 | `feeder_depth` | feeder | **Never done (B6).** `partial` when at least one required feeder has a pick depth above 0 and no more than 50 mm (0 < depth ≤ 50); `missing` when none has. The depth is recorded from the commanded head height, a belief as head Z is, so the stage is capped at `partial` whatever the count. The detail says the depth comes from the believed head height. |
| 14 | `feeder_kind` | feeder | Count of the required feeders whose kind is `pneumatic`. Count rule. |
| 15 | `feeder_pitch` | feeder | Count of the required feeders (as in row 12) whose last tape pitch test passed: `pitch_ok` is the boolean `true` (`docs/CYCLE-DATA.md`, the `pitch_*` fields). A test out of limit, or a feeder never tested, does not count; the detail names them. The strokes are commanded and not seen by the server, and the distance is the operator's ruler reading. Count rule. |
| 16 | `feeder_window` | feeder | **Built (plan step 5), as a ruler reading and not a camera check.** Count of the required feeders (as in row 12) whose last window check passed: `window_ok` is `true`, and the check was made at the feeder's current taught position. The operator types the working nozzle's offset from the pocket centre, X (right positive) and Y (forward positive), into the feeder card «پنجرهٔ برداشت با خط‌کش»; the server works the radius and judges it against 0.50 mm. That limit is an ASSUMPTION, not measured on this machine, and is written with every check. A check made before the feeder was taught again is `stale` and does not count. `done` when all required feeders pass, `partial` for some, `missing` for none. The detail names each feeder that failed, is stale, or was never checked, and the nozzle each check used. The route moves nothing. |
| 17 | `board_origin` | board | `missing` with no saved job (the action asks for the CSV) or when the job holds no origin. With an origin saved: `done` when the origin's datum id equals the datum in force now; `partial` when it differs, when the origin has no datum id, or when no datum is in force. The stage reads the saved job file (`job.json`) only (rule 14). Every branch that has an origin says in its detail that the origin is the one saved in the job file, and that a new teach shows only after a job save. An origin with no components is still a loaded job, and reads as `done` when its datum matches. |
| 18 | `fiducials` | board | Optional. Count of the two fiducial marks that are finite. `done` with 2, `partial` with 1, `missing` with none. The detail starts «اختیاری؛». |
| 19 | `dry_run` | run | **Done only from the air-run ledger** (`air-runs.jsonl`, rule 12). `done` when the ledger holds at least one complete air run: a line with mode `air`, outcome `complete` and a run id, written by the executor when an air run completes. `partial` when the ledger has no such line but the production counters hold a route test since their last zeroing (`production-counters.json`, the route-test panels); the detail says those route tests do not count, and the action asks for one completed air run from «⚡ اجرای خودکار». `missing` when there is neither, and when the ledger is there but cannot be read (the detail says so, and the file is not repaired). A route test posted from the page is never `done`, whatever it counts. The counter writer still refuses a record with no board or no placement; that rule is unchanged. |
| 20 | `test_placement` | run | **`done` only when the stored measurement covers every part the page places, every part is within the limits stated with it, and it is for the saved job** (the job's sha256 in `test-placement.json`; rule 10). `partial` when a part is not measured or is out of its limit, a point matches no part, or the job has changed since the measurement. `missing` when there is no job, no measurement, or the file cannot be read; the detail says which. The detail gives the number of production runs since the counters were last zeroed, as the other run stages do, and that number makes no difference to the state. |
| 21 | `first_run` | run | Counts the three modes (air, pick to reject, production) whose first run is recorded in `cycle.json`. `done` when all three are, `partial` for some, `missing` for none. |

## What the files are, and what the route reads

- `nozzle-calibration.json`: nozzle records (`calibrated`, `offset_source`, offsets, `focus_z_steps`,
  `wobble_um`, `wobble_phase_deg`, `runout_phase_deg`) and the `top_link`. `runout_phase_deg` is written by the four-point
  runout test; `wobble_phase_deg` is the B3 axis session's angle, written through apply-offsets (two keys, two quantities:
  see rule 15). The save route keeps both (a finite number within 360, or absent or null); the checklist counts only
  `runout_phase_deg`, in `nozzle_theta`.
- `feeders.json`: `feeders` keyed by number (`x_mm`, `y_mm`, `pick_depth_mm`, `kind`).
- `cycle.json`: `first_run_done` for the three modes.
- `job.json`: the job the page saved (`board_origin` with its `datum_id`, `fiducials.marks`,
  `components[].feeder`). The server holds no job in memory, so the saved file is the job it can see.
- `production-counters.json`: the counts the production page shows, zeroed by `/api/production/reset-counters`.
  The checklist takes its run counts from this file alone. The page does not show this file's name; the
  checklist names it in a detail so the operator can find it on disk.
- `production-log.jsonl`: the append-only record of every run. **The checklist does not read it** (rule 9). No
  function the checklist or the stop poll's wait calls, directly or through other named functions, refers to it. Section L
  of `scripts/test_setup_status.ps1` walks those calls by name and checks each one. Calls made through a variable are not
  followed, and the walk does not reach every function in the server.
- `air-runs.jsonl`: one JSON line for each air run that COMPLETED, written by the cycle executor alone
  (`Write-AirRunLedger`, called from `Complete-Run` in a `finally` around the run's end, so a run end that throws still
  leaves its line). No route, page, stop path or posted record writes it, and the tests check the code paths, not the
  file: a line typed into the file by hand is not detected, and the checklist does not check who wrote a line. A
  stopped, refused or faulted run writes no line. The write is best-effort: a failed write is
  journaled as `state.write_failed` and the run still completes. Line format: `version` 1, `run_uid`, `mode` `air`,
  `outcome` `complete`, `started_at` and `ended_at` (UTC), `resumed`, and `plan` (`placements`, `placed`, `boards`,
  `batches`, `nozzles`). The checklist's dry run reads this file incrementally: it keeps the count of the bytes it has read and
  checks that they are unchanged, then parses only the lines added since (`Read-SetupAirRuns`). The count is taken at
  server start, and a missing or unreadable file clears it. A changed prefix, such as a hand
  edit, is counted again in full. The first read after the server starts parses every line once.
- Camera matrices and the datum come from the server's in-memory state (the values the calibration routes set),
  not from the calibration file.

An unreadable file is never replaced or repaired. Its stages are not done, and the detail says the file was
not read. The file names in a detail are the names the operator meets for them: `nozzle-calibration.json`,
`feeders.json`, `cycle.json` and `job.json` appear on the page too, and `production-counters.json` does not (the
page never shows it). The test checks both facts.

- `feeders.json`: the window check of each feeder (`window_nozzle`, `window_dx_mm`, `window_dy_mm`, `window_error_mm`,
  `window_limit_mm`, `window_ok`, `window_x_mm`, `window_y_mm`, `window_at`; plan step 5). `window_x_mm` and `window_y_mm` are the
  feeder's taught position when the check was made, so a later teach makes the check `stale`.
- `gauges.json`: the hand readings of the air and vacuum gauges, `{ version, air, vacuum }`, each `null` or `{ value, unit, at }`
  (plan step 5). The operator types them; the server reads no gauge.

## Not sensed (state `not_sensed`)

- Air pressure: the server does not read a pressure sensor. The operator reads the source gauge by hand, and types the reading
  into the setup tab's gauge card (`gauges.json`). The value and unit are kept as typed, with the time; nothing is converted or
  judged, and the state stays `not_sensed` whatever is recorded.
- Vacuum: the server does not read the vacuum sensor. The server knows only the valve it commanded. A vacuum is a belief, not a
  reading. The same gauge card takes a typed vacuum reading, which changes nothing in the state.

## Not built (state `not_built`)

Nothing. Every one of the 21 stages has its check, the pick-window check (row 16) included, as the operator's ruler reading.
The `not_built` state stays in the table above for a stage added later, and the page still labels it. Zero theta is recorded
from step 4 (`nozzle_theta`, rule 15), from the four-point runout test. The B3 axis session's angle is not counted.

## Where the rules differ from the first spec, and why

1. The nozzle denominator is the server's `headCfg.nozzle_count` (8), not the 12 entries the calibration file
   holds. The stages count the nozzles the server drives. The file's extra entries are not counted.
2. `nozzle_runout` is always `partial`, and its detail says the wobble value is kept in the file and not
   judged here. The first spec said the result is not stored, which the save path contradicts.
3. `first_run` reads `cycle.json`'s three flags. Done needs all three. The first spec did not say how the
   three combine, so this is a choice.
4. `fiducials` uses the count rule: one mark is `partial`, not `missing`.
5. Camera values come from the in-memory state, not the file, because the calibration routes set them there.
6. The checklist is read after Reset and after the sensor check, as the plan says, and also after the Z zero
   (`zZeroHere`), the head reset (`zHomeBoardRun`), a feeder change, a job save or load, and a board origin.
   The read after a board origin does not change the board origin stage, which reads only the saved job file
   (rule 14).
7. The homing and wait branch is a targeted addition to the shared `Test-StopRequested`: it answers this route
   only, for a GET. See the stop-path entry in `docs/SAFETY-RESIDUALS.md` (2026-10-24).
8. The server's Persian strings break the usual convention (server messages are English and the page
   translates codes). The spec asked for Persian from the server, so the stage text is Persian. The raw
   tokens (state names, datum sources, file keys, reader reasons) stay in the code and the journal; a detail
   says the same thing in Persian words.
9. **The run counts come from `production-counters.json`, not from `production-log.jsonl`.** The log grows
   without limit, and the route is served inside the stop poll during a homing wait; a STOP must not wait on a
   read of it. So the counters are the ones since they were last zeroed. They decide the dry run only when no complete
   air run is in `air-runs.jsonl` (rule 12): then a reset can take it from `partial` to `missing`. A complete ledger
   line makes the dry run `done` whatever the counters say, and a counter reset does not touch the ledger. The log is
   kept whole.
10. `test_placement` is `done` only from a measurement of the saved job's own parts. The operator enters each measured point;
    the server compares it with the job's CSV x and y (and rot where one was read), and the limits stated with it decide the
    verdict. A production run is counted in its detail, not as progress. A job saved after the measurement makes the stage
    `partial`, even when the points still match. The server reads nothing on the board: the points are the operator's.
11. The board origin is tied to the datum it was taken against (`datum_id`, stored by «📍 ثبت مبدأ برد = مرکز
    دوربین»). After a Reset or a new datum the origin reads `partial`, because the board may have moved relative
    to the gantry's new zero.
12. **The dry run is done only from a server-written record.** The first spec counted an air run, and the record
    route accepts a posted record with any counts of at least one, so a posted route test is not proof that a run
    was carried out. The stage reads `air-runs.jsonl`, which only the executor writes, and `done` needs one complete
    air run in it. A counted route test alone shows `partial`, and its detail says the test does not count. The
    route test in the page is not a dry run.
13. **The feeder depth is a belief, so its stage is never done** (B6). The depth is recorded from the commanded
    head height (`Invoke-FeederDepth`), the same belief as head Z, and the server does not read the head's height.
    The stage is `partial` at most, and its detail says where the depth comes from.
14. **The board origin reads the saved job, not the page** (F5). The origin is read from the saved job file (`job.json`), and its datum id is compared with the datum the server holds now (`$machineState.datum_id`). An origin taken
    on the page does not reach the server until the job is saved, so the stage cannot see it before then. The card is
    still read after the teach, and its detail says the origin shown is the one saved in the job file.
15. **The zero-theta phase is recorded, never applied, and never done** (step 4). The four-point runout test
    (`run4PointRunoutTestRun` in the calibration tab) takes the nozzle tip's offset from the R axis at R = 0 from its
    four points, as a direction (`runoutPhase`: the 0-degree point minus the mean of the four, its angle in (-180, 180]
    to 0.1°). A radius below 1 µm gives no direction (an assumption, stated in the page). The phase is kept as
    `runout_phase_deg` next to `wobble_um`, and the checklist counts it. It is in the camera image frame, and that
    frame's orientation against the R axis and the sign convention are not verified on this machine. Nothing applies it
    to a rotation, the rotation commands are unchanged, and rotations still start from zero. So `nozzle_theta` is
    `missing` or `partial` and is never `done`, even with every fitted nozzle's phase recorded.
    **Two quantities, two keys** (owner decision, 2026-10-25: «کلید جدا برای فاز»). The B3 axis session (`propose_offsets`
    in `vision_session.py`, through apply-offsets) writes `wobble_phase_deg`: the angle of the axis-minus-tip vector in
    machine mm, at the R of the session's first view (its `phase_r_steps`, which the file does not keep). That is not the
    four-point quantity: another frame, another R. The four-point test never reads or writes `wobble_phase_deg`, and the
    checklist never counts it; its detail only says how many nozzles hold one. Whether the B3 writer should keep writing
    that field at all is still an **owner decision, not taken here**. ⚠ The sign of the B3 angle is not settled either:
    the comment at `vision_session.py:1714` (in `nozzle_axis`, whose result `propose_offsets` writes out) says tip minus axis, while the
    expression on that line, `a[None, :] - W`, computes axis minus tip.
    **Limits of the reading** (production-cycle plan step 4). The points are taken at the commanded angles 0, 90, 180 and 270, so the R scale
    behind those angles (17.778 steps per degree, **assumed**: 6400 steps per 360°, not measured) enters the phase: a 10% scale error moves it
    by a few degrees. Four points whose radii about the axis differ by more than a coefficient of variation of 0.25 give no phase (an
    assumption, stated in `runoutPhase`). A camera reading older than 1.5 s, or from an offline camera, is not a point. `wobble_um` has two
    writers, the four-point test and the B3 apply through apply-offsets, so the file does not say which one measured it: which writer keeps it
    is an owner question.
    **The save** (`saveCurrentCalibration`, the 💾 button) carries the four-point phase of the selected nozzle only, and
    refuses unless that nozzle is the one on the bottom camera. It re-derives that nozzle's offset too. A phase held on the
    page for another nozzle is not kept by it. The B3 angle is not copied from the page at all: the save starts from a
    fresh read of the file, so the file keeps its own value.

## Standing residuals

These are unchanged and still apply to everything the card shows:

- The E-stop is single-channel and needs a person. Nothing stops the machine automatically except software that
  may itself have failed.
- No external device monitoring (EDM) and no guard interlock.
- No controller or drive enforces a travel limit. The soft limits live only in the server.
- Racking (Y1 against Y2) is undetected.
- The vendor boards acknowledge nothing, so a Z height is a belief, and so is a vacuum.
- The effect of 106r on a Z lift is unproven.
- The R-axis angle is commanded, not measured: no feedback is wired (register item 6, `UnverifiedRotationFeedback`).

## Running the tests

    pwsh -NoProfile -File scripts/test_setup_status.ps1
    node scripts/test_setup_page.mjs
    pwsh -NoProfile -File scripts/test_run_busy_allowlist.ps1
    pwsh -NoProfile -File scripts/test_production_counters.ps1
    pwsh -NoProfile -File scripts/test_cycle_sim.ps1
    node scripts/test_run_page.mjs

`test_setup_status.ps1` loads the server's real functions (`scripts/lib/load_server.ps1`) and runs them against a
temporary folder. It opens no socket and sends nothing; tripwires count any call to a sender or a stop path, and
the count must be zero. The page test runs the card's block in a node vm against a stub DOM and the page's real
`serverFetch` and `jsonOr`.
