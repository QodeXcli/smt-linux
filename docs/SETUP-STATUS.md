# Startup checklist («وضعیت راه‌اندازی»)

Setup stages, step 1. A read-only card in the Production tab, above «اجرای چرخه روی سرور», that says
which start-up steps the server can see as done, and which it cannot see at all.

- Route: `GET /api/setup/status`, answered by `Get-SetupStatusAnswer` in `webui-server.ps1`.
- Answer: `{ stages, summary, generated_at }`. Each stage is `{ id, group, title, state, detail, action }`.
  A read that fails answers with `stages: []` and a `problem` text, never an `error` key (the page treats
  `error` as a refusal).
- Page: `setupRefresh()` in `webui/index.html` (block between `SETUP-STATUS BEGIN` and `SETUP-STATUS END`).
- Tests: `scripts/test_setup_status.ps1` (the server's own functions and route), `scripts/test_setup_page.mjs`
  (the card), and the busy-allowlist and production-counter suites, which the route also goes through.

## What it is not

- **Not a safety function.** Nothing in the route or the card stops, enables, arms, moves or interlocks
  anything. A `done` means a record exists in the server's memory or files. It does not mean the machine is
  in that state now. The E-stop is still single-channel and needs a person. The card does not replace the
  E-stop, the operator's check of the machine, or the `⚠` residuals in `docs/SAFETY-RESIDUALS.md`.
- **Read only.** The route takes no busy lock, writes no file, sends no UDP and no ZMC command, and changes
  no value in `$machineState`. The tests check this by hashing every file of the working folder, and
  `$machineState`, before and after the route runs.
- **No SAFETY-RESIDUALS entry is needed for it.** The rule in `CLAUDE.md` requires an entry when the hardware
  or a safety-relevant behaviour changes. This route changes no state and sends nothing, so there is nothing
  to record. Nothing in the card may be cited as a safety claim.

## Where it is served

- During a run: the busy allowlist (`$readOnly` in `Get-RunBusyRefusal`) lets `/api/setup/status` through, in
  any letter case, while a run is running or pausing. `/api/jog` and every other state-changing route are still
  refused as busy.
- During a homing or other wait: `Test-StopRequested` answers a GET of `/api/setup/status` and then keeps
  waiting. Other routes are still answered as busy, and the refusal is journaled as before. The answer is not
  journaled.
- A STOP does not supersede it: `Test-IsReadOnlyRequest` lists it as a read.

## The states

| state | colour | meaning |
|---|---|---|
| `done` | green «انجام شد» | The server has the record the stage needs. Says nothing about the machine now. |
| `partial` | amber «ناقص» | Some of the records the stage needs exist. The detail says which. |
| `missing` | red «انجام نشده» | The record the stage needs is not there. The action says what to do. |
| `not_sensed` | grey «حسگر ندارد» | This machine has no sensor the server can read for it. The server does not guess. |
| `not_built` | grey «ساخته نشده» | The software for the check does not exist yet. |

Seeds never count as done. A calibration file that holds only the factory seed (`offset_source` starting with
`factory`, or `calibrated` not `true`), or a focus of `600` (the placeholder), is not a measurement.

## The 21 stages, in order

| # | id | group | rule for `done` / `partial` / `missing` |
|---|---|---|---|
| 1 | `datum` | start | `done` when the datum is set and the homing method is `switch` (the home sensors). `partial` when it is set on a manual corner (method not `switch`). `missing` otherwise. |
| 2 | `head_z` | start | Count of fitted nozzles (1 to `nozzle_count`, 8) whose height is known: the server is homed and the nozzle is not in `z_unhomed`. `done` for all, `partial` for some, `missing` for none. The height is the server's own belief. |
| 3 | `air_pressure` | start | **not_sensed.** No pressure sensor is read by the server. |
| 4 | `vacuum` | start | **not_sensed.** The ZSE30A vacuum sensor is not connected to the ZMC. The detail counts the vacuum valves the server believes it has commanded open, labelled as a belief. |
| 5 | `top_cal` | start | `done` when all four top-camera matrix entries are finite numbers. `missing` otherwise. |
| 6 | `bottom_cal` | start | Same rule for the bottom-camera matrix entries. |
| 7 | `top_link` | nozzle | `done` when the calibration file has a numeric `top_link` x and y (the imprint). `missing` otherwise. |
| 8 | `nozzle_offsets` | nozzle | Count of fitted nozzles (1 to 8) with a measured offset: `calibrated` is `true`, the offsets are finite, and the source does not start with `factory`. Count rule. |
| 9 | `nozzle_focus` | nozzle | `missing` when no nozzle is calibrated (the detail names the placeholder 600). Otherwise a count of calibrated nozzles whose focus is a real value (not 600). Count rule. |
| 10 | `nozzle_runout` | nozzle | Always `partial`. The wobble value is stored in the calibration file (`wobble_um`) when the table is saved, but the checklist does not judge it. |
| 11 | `nozzle_theta` | nozzle | **not_built.** Zero theta is not written yet. |
| 12 | `feeders_taught` | feeder | Count of the required feeders with a taught X and Y. Required: the feeders the saved job names, or all 80 when the job names none. Count rule. |
| 13 | `feeder_depth` | feeder | Count of the required feeders with a pick depth of 50 mm or less. Count rule. |
| 14 | `feeder_kind` | feeder | Count of the required feeders whose kind is `pneumatic`. Count rule. |
| 15 | `feeder_pitch` | feeder | **not_built.** The tape pitch test is not written yet. |
| 16 | `feeder_window` | feeder | **not_built.** The pick-window camera check is not written yet. |
| 17 | `board_origin` | board | `missing` with no saved job (the action asks for the CSV). `done` when the saved job has a board origin. `missing` otherwise. |
| 18 | `fiducials` | board | Optional. Count of the two fiducial marks that are finite. `done` with 2, `partial` with 1, `missing` with none. The detail starts «اختیاری؛». |
| 19 | `dry_run` | run | `done` when the production log holds at least one air run or route test (`kind` `route_test`, or `mode` `air`). `missing` otherwise. |
| 20 | `test_placement` | run | `partial` when the log holds at least one production run. `not_built` otherwise. The measurement after placement is not built, so this stage never reads `done`. |
| 21 | `first_run` | run | Counts the three modes (air, pick to reject, production) whose first run is recorded in `cycle.json`. `done` when all three are, `partial` for some, `missing` for none. |

## What the files are, and what the route reads

- `nozzle-calibration.json`: nozzle records (`calibrated`, `offset_source`, offsets, `focus_z_steps`,
  `wobble_um`) and the `top_link`.
- `feeders.json`: `feeders` keyed by number (`x_mm`, `y_mm`, `pick_depth_mm`, `kind`).
- `cycle.json`: `first_run_done` for the three modes.
- `job.json`: the job the page saved (`board_origin`, `fiducials.marks`, `components[].feeder`). The server
  holds no job in memory, so the saved file is the job it can see.
- `production-log.jsonl`: one JSON record per line. Counted by substring, not parsed line by line, so 20 000
  records are read in tens of milliseconds.
- Camera matrices and the datum come from the server's in-memory state (the values the calibration routes set),
  not from the calibration file.

An unreadable file is never replaced or repaired. Its stages are not done, and the detail says the file was
not read.

## Not sensed (state `not_sensed`)

- Air pressure: no pressure sensor reaches the controller. The operator reads the source gauge by hand.
- Vacuum: the ZSE30A sensor is not connected to the ZMC. The server knows only the valve it commanded. A vacuum
  is a belief, not a reading.

## Not built (state `not_built`)

- Zero theta (`nozzle_theta`).
- Feeder tape pitch test (`feeder_pitch`).
- Feeder pick-window camera check (`feeder_window`).
- Measurement after placement (`test_placement` is `partial` at best, never `done`).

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
   (`zZeroHere`), because the head Z stage reads that zero.
7. The homing and wait branch is a targeted addition to the shared `Test-StopRequested`: it answers this route
   only, for a GET.
8. The server's Persian strings break the usual convention (server messages are English and the page
   translates codes). The spec asked for Persian from the server, so the stage text is Persian.

## Standing residuals

These are unchanged and still apply to everything the card shows:

- The E-stop is single-channel and needs a person. Nothing stops the machine automatically except software that
  may itself have failed.
- No external device monitoring (EDM) and no guard interlock.
- No controller or drive enforces a travel limit. The soft limits live only in the server.
- Racking (Y1 against Y2) is undetected.
- The vendor boards acknowledge nothing, so a Z height is a belief, and so is a vacuum.
- The effect of 106r on a Z lift is unproven.

## Running the tests

    pwsh -NoProfile -File scripts/test_setup_status.ps1
    node scripts/test_setup_page.mjs
    pwsh -NoProfile -File scripts/test_run_busy_allowlist.ps1

`test_setup_status.ps1` loads the server's real functions (`scripts/lib/load_server.ps1`) and runs them against a
temporary folder. It opens no socket. The page test runs the card's block in a node vm against a stub DOM and
the page's real `serverFetch` and `jsonOr`.
