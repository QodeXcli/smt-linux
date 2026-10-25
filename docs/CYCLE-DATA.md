# Production-cycle data: feeders, pick and place depths, the board surface, tips, packages, the reject station

Plan step 15 ("Feeder positions, pick depths, the board surface, tips, packages and the reject station are data the
server owns"). This document is the schema, the routes and the refusal codes as `webui-server.ps1` builds them. The
code's section header (`# ---- Production-cycle data`) carries the same conventions; where the two disagree, the code
is what runs and this file is what should be corrected. The run plan that reads this data, and the check that computes
every gantry position from it (step 17), are `docs/CYCLE.md`.

⚠ Residuals, restated here because every route in this document touches a moving machine or a file that decides where
it moves: the E-stop is single-channel and needs a person to press it, and it is the only stop known to reach all three
controllers (the gantry board, the head board and the ZMC); there is no external device monitoring (EDM); there is no
guard interlock; no controller or drive enforces a travel limit, so the soft limits live only in this host; racking of
Y1 against Y2 is undetected; the vendor head board acknowledges nothing, so every Z height here is a belief; the effect of
106r on a Z lift is unproven; and no depth in these files is a measurement of a lift. Nothing in this document is a
safety function.

## Files

| file | owner | written by | read at start-up |
|---|---|---|---|
| `feeders.json` | the server | `/api/feeder/*` routes only | no (each route reads it; its start-up state is journalled) |
| `gauges.json` | the server | `/api/gauges/record` only | no (the setup checklist reads it through `/api/setup/status`) |
| `cycle.json` | the server | `/api/cycle/*` routes only | yes: its Z timing model is loaded, and `/api/cycle/z-timing/set` changes it live |

Both files are beside `machine-state.json` and are gitignored (`.gitignore`: `/feeders.json`, `/cycle.json`, `/gauges.json`, their
`.bak` copies and the `.<leaf>.<guid>.tmp` temporary copies). All of these are machine data, and none is in the repository.
`test-placement.json` (plan step 3, below) is written and gitignored the same way.

### How the files are read and written

- A file that is **there but unreadable**, or whose `version` is not `1`, or which is **missing while a `.bak` or a
  temporary copy of it is beside it**, is **refused and never replaced**. The refusal says so. This is the rule
  `Read-CalibFile` has always had. A missing file with no copy beside it reads as its defaults.
- Every field is checked before anything is written. A file with a value that is wrong (out of range, the wrong type,
  a choice word not written exactly as listed, a key the server does not know, a key not written as the server writes
  it) is refused as a whole with the first sentence that says what is wrong (`cycle.json is not read: tips.3.delta_mm is
  not a number from -50 to 50 - not replaced`). A field the server does not know is **refused, not dropped**: a hand edit
  with a misspelt name would otherwise be lost on the next write without a word.
- **Required fields have no default.** A package's `thickness_mm` and `source`, a tip's `delta_mm` and `source`, a
  reject's `x_mm` and `y_mm`, and each board point's eight fields are required. A missing one is refused; it is never
  read as 0 (a board point with no depth would otherwise read as a touch at 0 mm). Every other field takes its default
  when it is absent, and a section that is absent is its default.
- **Keys are written as the server writes them.** A feeder is `"3"`, not `"03"`, `"+3"` or `" 3"`; a tip is `"2"`. A key
  written otherwise is refused (`feeder key '03' is not written as 3`), not renamed: renaming would give one feeder two
  records.
- **Choice words are case-sensitive in a file**: `touch` or `bottom_focus` for a tip's source, `pneumatic` or `unknown`
  for a kind, `before_pick` or `after_pick` for an advance. `Touch` is refused. The routes read these words in any case
  and store them in lower case, so a route is never refused for its case.
- **`blow.enabled: true` in a file is refused on read**, with its reason, rather than switched off without a word. Blow
  cannot be on (its polarity is unproven); the operator sets it to `false` by hand.
- A write goes through `Write-JsonAtomic` with `-Backup`: UTF-8 with a byte-order mark, to a temporary copy beside the
  file, then replacing the file, keeping the previous one as `.bak`. An interrupted write leaves the old file. A write
  that fails returns its refusal with `cycle_write` or `feeders_write` and the file is as it was.
- **The read-back is checked before the save.** The new content is checked by the reader that will read the file back.
  A change that reader would refuse is refused with `readback_refused` and nothing is written: a pick depth of 92 mm,
  from a tip delta of -50 mm, is outside the ±50 mm the reader accepts (test (18)).
- Read as UTF-8 explicitly. Times are written as UTC in the `o` format and read back as text (PowerShell 7 turns an ISO
  text into a `DateTime` on read; the server converts it back, so both shells read the same file).

## Conventions (the sign and the reference)

- **A depth is millimetres below home, positive down.** This is the head board's own convention (`/api/head/z-to`).
  A depth is a **commanded** depth: the head board acknowledges nothing, so a stored depth is the depth this server sent,
  not where a lift is.
- **A tip delta** is `delta_n = D_n - D_ref`, where `D_n` is the depth nozzle n reaches a contact point at and `D_ref` the
  depth the reference nozzle reaches the same point at. A longer tip touches shallower, so its delta is **negative**.
  The reference nozzle's delta is 0 by definition. A delta from bottom focus is `(focus_n - focus_ref) / z_pulses_per_mm`
  (C6's `focus_z_steps`), so the same definition holds.
- **A depth referred to the reference nozzle** is the depth that nozzle would reach: `ref = D_n - delta_n`. The depth for
  nozzle n is `D_n = ref + delta_n`. The feeder's pick depth and the board's surface are both stored or worked out in
  this referred form.
- **Pick depth** for nozzle n on a feeder: `referred pick depth + delta_n + pick_bite_mm`.
- **Place depth** for nozzle n at (x, y) for a package of thickness t: `surface(x, y) - t + place_press_mm + delta_n`.
  The part hangs below the nozzle end, so its thickness is taken off the surface.
- **Board surface**: a least-squares plane `z = a x + b y + c` through the board's touch points, each point's depth
  referred with its nozzle's tip delta. It needs three usable points that are not collinear. Its **hull** is the convex
  hull (monotone chain) of the usable points. A target is inside the touched area when its distance to the hull is at
  most `board.margin_mm` (3 mm): 0 inside the hull, otherwise the distance to the nearest edge.
- **Touch pair**: the latest board touch of nozzle n and of the reference nozzle at the same spot (within 1.0 mm of each
  other). `/api/cycle/tip?source=touch` takes the delta from that pair.
- **A missing or unusable input is a problem code, never a number.** A route's text is read with the invariant culture.
  NaN, infinity, a value outside its bound, or a value that is not a whole number where one is needed, is refused before
  anything is written. The text `NaN`, `Infinity` and `-Infinity` are refused by name.
- **A depth never exceeds `z_max_down_mm`** (`$headCfg`, 42.0 mm in the code). A depth at or above zero is required: a
  depth that is not below home is refused.
- **The pocket tolerance: a pick depth is recorded only over its pocket.** The nozzle must be within **1.0 mm**
  (`$cycleReachMm`) of the feeder's taught pocket. The nozzle's place is the server's own belief: the gantry counter
  (`?DPOS`, `Get-GantryPositionMm`) plus the nozzle's place from `nozzle-calibration.json` (`top_link` and its offset). It
  is a tolerance on that belief, **not a sensor**: nothing sees the part, the tip or the pocket. The 1.0 mm figure is a
  chosen constant, not a measured one; the owner confirms it (decision 11). A consequence: a feeder depth needs a
  calibration with a `top_link` and this nozzle's offset, so none can be recorded before that calibration exists.
- **`offset_measured` is informational.** Each board point records whether its nozzle's offset is marked calibrated.
  Nothing reads it: the surface, the tips and the depths do not change with it, and no route is refused by it.

The pure functions return `@{ mm; problem; why }`: `problem` is the code, `''` when there is a number, and `why` is the
sentence to show. They are `Get-TipDelta`, `Get-PickDepth`, `Get-BoardPlane`, `Get-HullDistance`, `Get-PlaceDepth`,
`Get-TouchPair`, `Get-NozzleBoardXy` and `Get-NozzleDepthMm`.

**Signature deviation from the plan.** The plan wrote `Get-PickDepth($f, $n)` and `Get-PlaceDepth($n, $x, $y, $pkg)`. The
code also takes the cycle data and the depth limit: `Get-PickDepth($feeder, [int]$n, $cycle, [double]$zMaxMm)` and
`Get-PlaceDepth([int]$n, $x, $y, [string]$pkg, $cycle, [double]$zMaxMm, [string]$datumId = "")`. The arithmetic can then be
tested on objects, with no file and no machine. `Get-PlaceDepth` also takes the datum the surface is checked against, for
the mismatch count (`datum_mismatch`); the datum never refuses a depth. Neither is called by any route in step 15.

## feeders.json

```
{ "version": 1, "feeders": { "1": { ...record... }, ..., "80": { ...record... } } }
```

Keys are the feeder numbers 1 to 80 (`$cycleFeederCount`). A key that is not one of them is refused. A feeder with no
record yet is read as the record below with every taught field `null`.

| field | type, range | default | source field | meaning |
|---|---|---|---|---|
| `x_mm`, `y_mm` | number, ±2000, nullable | null | `xy_source` (`taught_topcam`), `datum_source`, `datum_id`, `taught_at` | the top-camera gantry point centred on the pocket: the board model's reference point. Written by `/api/feeder/teach` |
| `pick_depth_mm` | number, ±50, nullable | null | `depth_source` (`touch`), `depth_nozzle`, `depth_delta_mm`, `depth_at` | the feeder's pick depth, referred to the reference nozzle. Written by `/api/feeder/depth` |
| `pocket_angle_deg` | number, -180..180 | 0.0 | `pocket_angle_source` (`assumed`, or `operator` once set) | the pocket's angle |
| `interval_ms` | integer, 10..500 | 50 | `interval_source` (`legacy`, or `operator`) | the legacy 间隔时间 (the interval between feeder strokes) |
| `tape_settle_ms` | integer, 0..1000 | 50 | `tape_settle_source` (`assumed`, or `operator`) | the wait for the tape to settle |
| `kind` | `pneumatic` or `unknown` | `unknown` | none | the feeder kind. `unknown` until the owner answers |
| `advance` | `before_pick` or `after_pick` | `before_pick` | `advance_source` (`assumed`, or `operator`) | when the feeder advances relative to the pick |
| `enabled` | true or false | true | none | whether the feeder is used |

`datum_id` and `datum_source` are the datum the position was taught under. The teach route copies them from
`machineState` at the moment of teaching.

### The tape pitch test (`pitch_*`, plan step 2)

The seven `pitch_*` fields hold the feeder's **last** pitch test. All are `null` until a test is recorded, and
`/api/feeder/pitch` writes them together or not at all:

| field | type, range | meaning |
|---|---|---|
| `pitch_mm` | number, 0.5..50 | the tape's pitch, as read from the label on the tape |
| `pitch_strokes` | integer, 10..200 | the strokes the page sent to this feeder for the run |
| `pitch_measured_mm` | number, 0..10000 | the tape length that moved, read with a ruler by the operator |
| `pitch_error_mm` | number, ±10000 | `pitch_measured_mm - pitch_strokes * pitch_mm`: the cumulative error |
| `pitch_limit_mm` | number, 0..10 | the limit in force, per stroke: **0.10 mm, assumed, not measured on this machine** |
| `pitch_ok` | boolean | `true` when `abs(pitch_error_mm / pitch_strokes) <= pitch_limit_mm`. The setup checklist counts a feeder only when this is the boolean `true` |
| `pitch_at` | UTC timestamp text | when the test was recorded |

The strokes are **commanded, never seen**: the gantry board acknowledges nothing, so the server does not know the tape
moved. The distance is the operator's ruler reading. The server cannot tell a run this page sent from one a script
sent; the page holds the count it sent and records only a run that was complete (`docs/SETUP-STATUS.md`, `feeder_pitch`).
Each commanded stroke is counted in the journal for its feeder (`strokes_cmd`), so the journal shows how many were sent.

### The ruler window check (`window_*`, plan step 5)

The nine `window_*` fields hold the feeder's **last** window check. All are `null` until a check is recorded, and
`/api/feeder/window` writes them together or not at all:

| field | type and range | meaning |
|---|---|---|
| `window_nozzle` | integer, 1..nozzle_count | the working nozzle the check was made with |
| `window_dx_mm` | number, ±10 | the nozzle's centre minus the pocket's centre, in X, read with a ruler; **positive to the right (X+)**, the jog buttons' sense |
| `window_dy_mm` | number, ±10 | the same in Y; **positive forward (Y+)** |
| `window_error_mm` | number, 0..20 | the radius `sqrt(dx² + dy²)`, rounded to 1e-6 mm before it is compared |
| `window_limit_mm` | number, 0..10 | the limit in force: **0.50 mm, assumed, not measured on this machine**. Written with each check |
| `window_ok` | boolean | `true` when `window_error_mm` is at most `window_limit_mm` |
| `window_x_mm`, `window_y_mm` | number, ±2000 | the feeder's taught X and Y when the check was made. A teach after the check makes it stale (`docs/SETUP-STATUS.md`, row 16) |
| `window_at` | UTC timestamp text | when the check was recorded |

The check is the operator's ruler reading. The server sees neither the nozzle nor the pocket and moves nothing. The route
refuses a feeder with no taught X and Y, and a `feeders.json` it cannot read.

## gauges.json (plan step 5)

`gauges.json` holds the operator's hand readings of the air and vacuum gauges. It is `{ "version": 1, "air": ..., "vacuum": ... }`,
each `null` or an object `{ "value", "unit", "at" }`:

| field | type and range | meaning |
|---|---|---|
| `value` | number, -1000..1000 | the number the gauge shows, as typed. Stored as typed: converted to nothing and judged by nothing |
| `unit` | text, one of the kind's list | `air`: `bar`, `MPa`, `kPa`, `psi`, `kgf/cm2`. `vacuum`: `kPa`, `mmHg`, `inHg`, `bar`, `psi`. Case-sensitive |
| `at` | UTC timestamp text | when the reading was recorded |

A new reading of a kind replaces the previous one of that kind and keeps the other. The server reads no gauge, so a hand
reading is not a sensed one: the air and vacuum stages stay `not_sensed` whatever is recorded (`docs/SETUP-STATUS.md`). The
reading is the operator's reading of the gauge's own scale, and that scale is not calibrated on this machine.

Gitignored as `/gauges.json` and `/gauges.json.bak`. Read and written by the rules of *How the files are read and written*:
a file that cannot be read or fails its checks is refused and never replaced.

## test-placement.json (plan step 3)

```
{ "version": 1, "at": "2026-10-24T10:00:00.0000000Z", "job_sha256": "<64 hex>", "job_parts": 2,
  "limits": { "xy_mm": 0.1, "rot_deg": 0.5 }, "measured": [ { "ref": "R1", "x": 10.04, "y": 20.03, "rot": 0.2 } ] }
```

Written only by `POST /api/test-placement/measure`, as a whole, through the same atomic writer as the other files (with a
`.bak`). Each point is the operator's reading of one placed part, in the job's board frame: the CSV's x and y, not the
machine's. `rot` is `null` when none was read. `job_sha256` is the hash of `job.json` when the measurement was taken; a job
saved after it makes the measurement stale (`job_matches` is false) without changing this file.

The limits are the operator's, typed on the card. The card shows 0.10 mm and 0.5 degrees as defaults, and those are
**assumptions, not measured on this machine**. A part passes when its distance from the job's point is at most `xy_mm` and,
where a rotation was read, its angle from the job's rotation is at most `rot_deg` (the wrap at 180 degrees is the short way).
The server records what it is given and compares it. It does not read the board, and nothing here moves a machine or stops one.

Limits on the file: `xy_mm` 0.005..5, `rot_deg` 0.05..5, at most 500 points, a ref of at most 64 characters with no comma, each
ref once, and every ref a part the job's page places (top side, not skipped). A part the job places with no point is
`not_measured` and is not a pass. A point whose ref the job does not hold is refused, not dropped, so a typo cannot pass
without a word. A file that is missing while a `.bak` is beside it is refused, not replaced (`Read-DataFile`'s rule).

The checklist's `test_placement` stage reads this file through the same view as the report (`Get-TestPlacementView`).

## cycle.json

```
{ "version": 1, ... }
```

| section | fields | default | notes |
|---|---|---|---|
| `z_timing` | `base_ms` 0..5000, `ms_per_mm` 1..1000, `source` | 300, 100, `assumed` | the Z timing model. Loaded at start-up into `$zTimingCfg`; `/api/cycle/z-timing/set` writes `source: measured` and changes the model live from the next Z move |
| `r_timing` | `base_ms` 0..5000, `ms_per_deg` 0..100, `source` | 300, 3.0, `assumed` | read by the air executor (plan step 18) for the busy window of an R turn, `base_ms + ms_per_deg * abs(deg)`, which a nozzle is not lowered and a placement not counted inside. Assumed, not measured |
| `ref_nozzle` | integer 1..12 | 1 | the reference nozzle. Its tip delta is 0 by definition |
| `tips` | `{ "<n>": { delta_mm -50..50, source: bottom_focus or touch } }` | `{}` | the tip deltas (see the conventions). A nozzle with no entry has no tip delta |
| `board` | `margin_mm` 0..50, `points` (at most 200) | 3, `[]` | the board's touch points. See below |
| `packages` | `{ "0201"..."1206": { thickness_mm 0.01..5, source } }` | 0201 0.23, 0402 0.35, 0603 0.45, 0805 0.6, 1206 0.6, all `nominal` | the package thicknesses. Only these five names are accepted |
| `place_press_mm` | `mm` 0..5, `source` | 0, `assumed` | the press into the board after the part touches. The air executor reads it to work out where it stops above the place depth; since plan step 21 `production` lowers to the validator's place depth, which has it in (`T - thickness + place_press_mm + delta_n`) |
| `pick_bite_mm` | `mm` 0..5, `source` | 0, `assumed` | how far below the referred pick depth the nozzle presses onto the part (read by the executor: in air mode to work out where it stops above the pick depth, and since plan step 20 in `pick_to_reject` as part of the depth it lowers to) |
| `hover_mm` | `mm` 0..42, `source` | 5, `assumed` | the hover height: in air mode (plan step 18) a tip stops this far above where it would pick or place. Read in air mode only (a pick mode lowers to the depth). Under 1.0 mm the run carries the warning `air_hover_low` |
| `dwell` | `pick_ms`, `place_ms` 0..5000 integers, `source` | 0, 0, `vendor` | the vendor has no settle between a vacuum opening and the Z move (docs/udp-protocol.md §10.35), so the dwell is 0 by the vendor's own behaviour. Since plan step 20 `pick_ms` is read by `pick_to_reject` and `production` (a pause between the nozzle reaching the pick depth and going back up: no op when it is 0); since plan step 21 `place_ms` is read by `production` (a pause after the vacuum is closed, and after the blow when one is on, before the nozzle goes back up: no op when it is 0, which is the vendor's own behaviour) |
| `blow` | `enabled` bool, `ms` 0..2000 integer, `source` | false, 120, `assumed` | `enabled` cannot be set to true (see Decisions). `ms` is stored; a pick run would use it as the host-side gap of a blow pair if `enabled` could be true, and it never sends the board's copy (`10<t>Q`) |
| `reject` | `null`, or `{ x_mm, y_mm, drop_depth_mm, datum_id, datum_source, at }` | null | the reject station (抛料位置). `drop_depth_mm` is null until set. Since plan step 20 `pick_to_reject` drives to it and lowers to the drop depth as taught; without it a pick run is refused (`reject_not_taught`) |
| `head_reset_keeps_held` | bool | false | read since plan step 21, by `Get-HeadResetKeptNozzles` (`webui-server.ps1`, from `Invoke-HeadInit`). **false (the default): the head reset sends `00<n>q` to every nozzle, as the vendor's reset does, so a part held on a nozzle FALLS where the head stands.** true: the reset leaves out `00<n>q` for the nozzles a STOPPED, INTERRUPTED or PAUSED run holds a part on (vacuum believed open) and sends it to every other nozzle, and the resumed run carries those parts to the reject station first. **It is hamed's switch, turned on only after he has seen the vendor's `101w` home the lifts with those frames left out** (whether the reset is still complete without them has not been observed); no route sets it, it is changed by editing `cycle.json`. Not a safety function: a part held on an open vacuum while the head homes may swing, and the effect of `106r` on a Z lift is unproven |
| `console_presence_pause` | bool | true | the console's presence pause (plan step 19): a RUNNING run with no `/api/status` or `/api/run/status` request (from any caller: a liveness hint, not proof that a person is looking) for 10 s of the server's clock pauses (`console_lost`); read at the start of each run and kept with it. `/api/cycle/set` can turn it off, and a run started with it off says so in its status (`presence.enabled`). Not a safety function |
| `first_run_done` | `air`, `pick_to_reject`, `production` bools | all false | written by the server (plan step 19) when a run of that mode COMPLETES, so the page stops asking «دست روی E-Stop؟» at the start of that mode; a run that was stopped or abandoned leaves it as it was. The page reads it (`/api/cycle/data`) and asks again when it cannot. No route sets it |

A board touch point:

```
{ "x_mm": number, "y_mm": number,        nozzle XY in gantry coordinates: G + top_link + offset_n
  "depth_mm": 0..50,                    the nozzle's commanded depth below home at the touch
  "nozzle": 1..12,
  "at": "<UTC, o format>", "job": "<text, up to 24 characters>",
  "datum_id": "<text>", "offset_measured": true|false }
```

`datum_id` and `offset_measured` are fields this step adds to the point. `offset_measured` is true only when the nozzle's
calibration offset is marked calibrated; a point from an uncalibrated offset says so.

## Routes

Every route that writes is a POST. A GET to a POST route falls through to the server's 404, as the calibration routes do.
Every writing route answers with the cycle view (`/api/cycle/data`'s body) plus `success: true` and `message`. A refusal
is `Send-Refusal` with the text and the code below. No route writes after a refusal.

| route | query | effect | Sync first |
|---|---|---|---|
| `GET /api/feeders` | none | the feeders file's state and the feeders (`feeder_count`, `file`, `exists`, `problem`, `feeders`) | no |
| `GET /api/cycle/data` | none | the cycle view: `cycle` (complete), `board` (points and surface), `feeders`, `datum_id`, `datum_source`, `z_timing_in_use`, `z_max_down_mm`, `z_pulses_per_mm`, `nozzle_count`, `park`, `load_problems` | no |
| `POST /api/feeder/teach` | `id` (1..80) | records the feeder's position from the gantry now | yes |
| `POST /api/feeder/depth` | `id` (1..80), `nozzle` (1..nozzle_count) | records the pick depth from the nozzle's commanded depth, referred through its tip delta, after these gates: the feeder is taught; the gantry is settled (not moving, no move awaiting its read-back) and not off target; the nozzle is over the pocket (1.0 mm, by belief); the head has not restarted; the nozzle is not in, or holding, a Z move; its height is known, below home and not over `z_max_down_mm`; it has a tip delta. Reads the gantry counter; moves nothing | yes |
| `POST /api/feeder/set` | `id`, and any of `angle` (-180..180), `interval` (10..500), `settle` (0..1000), `kind`, `advance`, `enabled`. An empty value is ignored; at least one must be given | sets the feeder's settings; each value is checked before anything is written | no |
| `POST /api/feeder/visit` | `id` | moves the top camera over the pocket through `Start-GantryMoveTo` and its gates. Writes no cycle data | yes, before and after |
| `POST /api/feeder/pitch` | `id` (1..80), `strokes` (10..200, whole), `pitch` (0.5..50), `measured` (0..10000) | judges the measured distance against `strokes` x `pitch` and writes the seven `pitch_*` fields of the feeder (above). Moves nothing and sends no stroke: the strokes are `/api/feeder/advance`, one request each, which the page sends first | no |
| `POST /api/feeder/window` | `id` (1..80), `nozzle` (1..nozzle_count), `dx` (-10..10), `dy` (-10..10), in mm; `dx` is positive to the right (X+), `dy` forward (Y+) | judges the radius of the typed offset against the 0.50 mm limit (an assumption) and writes the nine `window_*` fields of the feeder (above). Refused when the feeder has no taught X and Y. Moves nothing and sends nothing to a board | no |
| `POST /api/gauges/record` | `kind` (`air` or `vacuum`), `value` (-1000..1000), `unit` (one of the kind's list, above) | writes the reading into `gauges.json` under its kind, with the time, and answers both readings. Converts and judges nothing. Moves nothing | no |
| `GET /api/test-placement/report` | none | the view: `why` (`ok`, `job`, `no_job`, `file`, `no_measurement`), the job's parts, the stored points and limits, `job_matches`, and the report (per part: `status` pass, fail or not_measured, `dx`, `dy`, `dist`, `drot`; the summary). Reads only. Not on the busy gate's read-only list, so it is refused while a run runs | no |
| `POST /api/test-placement/measure` | `xy` (0.005..5), `rot` (0.05..5). The body is the points, one line a part: `ref,x_mm,y_mm` or `ref,x_mm,y_mm,rot_deg`; a first line whose ref is `ref` and whose x is not a number is a header | refuses the whole text when a point cannot be read, a ref is listed twice, or a ref is not a part of the saved job; otherwise writes `test-placement.json` and journals `config.changed` (`what = test_placement_measured`). Moves nothing | no |
| `POST /api/cycle/board-touch` | `nozzle` (1..nozzle_count), `job` (text; control characters replaced, cut to 24 characters with `...`) | adds a touch point at the nozzle's place and its commanded depth | yes |
| `POST /api/cycle/board-clear` | none | removes every touch point. Tips, packages and the reject station are kept | no |
| `POST /api/cycle/tip` | `nozzle` (1..nozzle_count), `source` (`bottom_focus` or `touch`) | sets the nozzle's tip delta from C6's focus or from a touch pair | no |
| `POST /api/cycle/package` | `pkg` (one of the five), `mm` (0.01..5) | sets a measured thickness, `source: measured` | no |
| `POST /api/cycle/reject/set-here` | none | records the reject station at the gantry's own point (read from `?DPOS`): the same kind of top-camera point a feeder's position is, not a nozzle's place. Recorded with its datum; the drop depth is kept if set | yes |
| `POST /api/cycle/reject/drop-depth` | `mm` (0.01..`z_max_down_mm`) | sets the reject drop depth. Refused until the station is recorded | no |
| `POST /api/cycle/z-timing/set` | `base_ms` (0..5000), `ms_per_mm` (1..1000) | sets the Z timing model from a measurement, `source: measured`, and changes the model in use from the next Z move | no |
| `POST /api/cycle/set` | any of `blow_enabled`, `blow_ms` (0..2000), `dwell_pick_ms`, `dwell_place_ms` (0..5000), `hover_mm` (0..42), `place_press_mm` (0..5), `pick_bite_mm` (0..5), `console_presence_pause`. An empty value is ignored; at least one must be given | sets those settings | no |

Booleans are read as `true`, `false`, `1` or `0` in any case. Numbers are read with the invariant culture.

## Refusal codes

Every refusal of this step's own checks begins `Cycle data refused: ` and ends `. Nothing was written.`, so the journal
classifies it as the `cycle_data` cause (`journal_store.REFUSAL_RULES`, the first rule). Each code below has a Persian
sentence in `REFUSAL_CODE_FA` (`webui/index.html`), added in step 15 as text only and used by the page's card in step 16.
`scripts/test_page_board_reports.mjs` checks the codes that are written as literals in the server; the cycle routes pass
most of theirs through a variable, so that check does not see them. `scripts/test_cycle_data.ps1` (test (24)) and, from
step 16, `scripts/test_teach_page.mjs` check the step-15 codes instead: the second reads the step-15 section and the
routes for every place a code is written (`New-CycleProblem` / `New-CycleFailure`'s code argument, `code = "..."` and
`problem = "..."` in a helper's result, the STOP gates' codes), requires a Persian sentence for each in `REFUSAL_CODE_FA`
(a sentence of its own, not shared), and runs `translateRefusal` on each. A refusal from an existing gate
(the ARM, the STOP, the ZMC, the datum, the axes, the soft limits of a move) carries the gate's own text and code and is
classified by the gate's rule. A gate code is blank for most of the ARM, connection, datum and motion-busy gates;
`stop_pending` and `stop_halted` come from the STOP gates.

| code | route(s) | meaning |
|---|---|---|
| `feeder_id` | feeder teach, depth, set, visit, pitch | the feeder is not a whole number from 1 to 80 |
| `nozzle_id` | feeder depth, board-touch, tip | the nozzle is not a whole number from 1 to nozzle_count |
| `feeder_value` | feeder set, pitch, window | feeder set: an angle, interval, settle, kind, advance or enabled value is not valid. Pitch: the strokes, the pitch or the measured distance is outside its range (the record is then not written). Window: the nozzle is not a whole number from 1 to nozzle_count, or an offset is outside ±10 mm (nothing is written) |
| `request_empty` | feeder set, cycle set | nothing to set |
| `feeders_file` | every feeder route | feeders.json is unreadable, a version this server does not read, missing with a copy beside it, or fails its checks |
| `feeders_write` | feeder teach, depth, set, pitch, window | feeders.json could not be written; the old file is as it was |
| `reading_kind` | gauges record | the kind is not `air` or `vacuum` |
| `reading_value` | gauges record | the value is not a number from -1000 to 1000 |
| `reading_unit` | gauges record | the unit is not in the kind's list (case-sensitive) |
| `gauges_file` | gauges record | gauges.json is unreadable, not of its shape, or fails its checks; it is not replaced |
| `gauges_write` | gauges record | gauges.json could not be written; the old file is as it was |
| `cycle_file` | every cycle route | cycle.json is unreadable, a version this server does not read, missing with a copy beside it, or fails its checks |
| `cycle_write` | every cycle write | cycle.json could not be written; the old file is as it was |
| `gantry_position_unread` | teach, feeder depth, board-touch, reject set-here | the ZMC did not answer `?DPOS`; nothing was written. Its text does not begin `Cycle data refused`, so it is classified by its own rule |
| `outside_soft_limits` | teach, reject set-here | the gantry point is outside the soft limits. Refused, never clamped |
| `nozzle_height_unknown` | feeder depth, board-touch | the head is not homed (press Reset), the nozzle is in its unhomed list, or it has no recorded height |
| `depth_not_below_home` | feeder depth, board-touch | the nozzle is at home. Jog it down first |
| `depth_over_max` | feeder depth, board-touch | the nozzle's depth is deeper than `z_max_down_mm` |
| `tip_unknown` | feeder depth | the nozzle has no tip delta; set its tip first |
| `feeder_not_taught` | feeder depth, feeder visit, feeder window | the feeder has no taught position |
| `calibration_unreadable` | feeder depth, board-touch, tip | nozzle-calibration.json is unreadable and is not replaced |
| `calibration_missing` | feeder depth, board-touch | there is no nozzle-calibration.json yet |
| `calibration_frame` | feeder depth, board-touch, tip | nozzle-calibration.json is still in the old top-camera frame |
| `top_link_missing` | feeder depth, board-touch | nozzle-calibration.json has no `top_link` |
| `offset_missing` | feeder depth, board-touch | the nozzle has no offset in nozzle-calibration.json |
| `nozzle_not_at_pocket` | feeder depth | the nozzle is more than 1.0 mm from the feeder's pocket, by the server's belief (decision 11) |
| `head_rebooted` | feeder depth, board-touch | the head board restarted since this session's head reset, so its lifts ignore motion until the head reset runs again. The text begins `The head board restarted` (`Get-HeadRebootedText`) |
| `nozzle_busy` | feeder depth, board-touch | the nozzle is inside the busy window of its Z move: the time believed for the move has not passed |
| `nozzle_unconfirmed` | feeder depth, board-touch | the nozzle holds a Z move whose frame never left this PC, so its height is held, not known. Reset clears it |
| `gantry_moving` | feeder depth | the gantry is moving, or a move is still awaiting its arrival read-back. For teach and board-touch the gate's own sentence (`Axes still moving`) is shown instead, and it carries no code |
| `readback_refused` | every write | the change would leave the file unreadable by its own reader; refused before the save, and the file is as it was |
| `placement_value` | measure | a limit is not a number in its range (`xy` 0.005..5 mm, `rot` 0.05..5 degrees); nothing is written |
| `placement_job` | measure | no job is saved, `job.json` cannot be read, or the job has no part the page places; nothing is written |
| `placement_csv` | measure | the points cannot be read (the line is named), a ref is listed twice, or a ref is not a part of the saved job; the whole text is refused |
| `placement_write` | measure | `test-placement.json` could not be written, or could not be read back; the file as it was before is still there |
| `board_full` | board-touch | the board holds 200 touch points |
| `tip_is_reference` | tip | the nozzle is the reference nozzle; its tip is the zero |
| `tip_focus_not_measured` | tip (bottom_focus) | a nozzle has no measured bottom-camera focus (`calibrated` is not `true`, or no `focus_z_steps`) |
| `tip_touch_pair_missing` | tip (touch) | no touch of the nozzle and of the reference nozzle at the same spot |
| `tip_source` | tip | the source is not `bottom_focus` or `touch` |
| `package_unknown` | package | the package is not one of the five |
| `package_value` | package | the thickness is not from 0.01 to 5 |
| `reject_station_missing` | reject drop-depth | no reject station is recorded yet |
| `drop_depth` | reject drop-depth | the drop depth is not from 0.01 to `z_max_down_mm` |
| `z_timing_value` | z-timing set | base_ms or ms_per_mm is out of range |
| `cycle_value` | cycle set | a value is not valid |
| `blow_polarity_unproven` | cycle set | `blow_enabled` was asked to be true. Blow cannot be switched on |

The pure functions give these codes, which reach a route only through `/api/cycle/data` (as the board's `surface`) or
through a future executor that calls them: `pick_depth_missing`, `board_points_insufficient`, `board_degenerate`,
`place_outside_touched_area`, `target_not_number`. Of these, `board_points_insufficient` and `board_degenerate` appear
in the view's `board.surface.problem`. `pick_depth_missing`, `place_outside_touched_area` and `target_not_number` have no
route yet. Neither `Get-PickDepth` nor `Get-PlaceDepth` is called by any route in step 15.

Every code in both lists has a Persian sentence in `REFUSAL_CODE_FA`. `scripts/test_cycle_data.ps1` (test (24)) reads the
codes the step-15 section and its routes can answer with, and fails if one has no sentence there.

**The gates that carry no code.** `Get-ArmedRefusal`, `Get-GantryReadyProblem`, `Get-GantryOffTargetRefusal`,
`Start-GantryMoveTo` (and what it calls: the nozzle travel check, the profile writes, `Invoke-GantryMoveCommand`) answer
with a text and an empty code, so the page can only translate them by their text (`REFUSAL_FA`). The teach, depth, touch,
reject and visit routes meet those gates, so the card relies on the text rules. Step 16 found one gate text with no rule
(`This datum came from the gantry being pushed into the corner by hand ...`, the refusal of `Get-GantryReadyProblem` when
the datum came from `corner_manual` and the machine can now home on its own sensors) and added it, as text only: the
server is unchanged. `scripts/test_teach_page.mjs` runs eighteen samples of these texts through `translateRefusal`, and
checks that the fixed words each sample is built from are still in the server's gate function.

## Journal

- Every writing route records `config.changed` with its `what` (`feeder_position`, `feeder_pick_depth`,
  `feeder_settings`, `board_touch`, `board_clear`, `tip`, `package_thickness`, `reject_station`, `reject_drop_depth`,
  `z_timing_model`, `cycle_settings`), its `section` and `file`.
- Teaching also records `feeder.taught` (the feeder, its position, `datum_id` and `datum_source`).
- At start-up, an unreadable cycle.json or feeders.json is recorded as `config.file_unreadable`. For cycle.json the Z timing
  model is then the built-in one (`assumed`); for feeders.json no feeder is used until the file is readable.
- The window check and the hand reading are journalled as `config.changed`: `what` `feeder_window_check` (section `feeders`,
  file `feeders.json`, subject `gantry`) and `what` `hand_reading` (section `setup`, file `gauges.json`, subject `machine`).
  Neither moves anything, and the journal says so only in what each records.
- Refusals are classified by `REFUSAL_RULES`; the first rule, `^Cycle data refused`, makes them `cycle_data`.

## Park position (shown, not resolved)

`/api/cycle/data` returns `park`: the code default (557.0, 118.1 mm, from `gantryCfg`), the `machine-state.json` value
read at load (when it has one), and the value in use. When the two disagree the report says so: "Shown, not resolved: the
owner decides which one stands." The value in use is the `machine-state.json` value, as it always was. In the repository's
copy of `machine-state.json` it is 560, 94.2 mm, so the code default disagrees on both axes. No code in step 15 chooses
between them.

## Decisions taken for hamed (step 15)

These are the points the plan left open. Each is a decision for hamed to confirm or reverse; none is settled by the
tests.

1. **A datum mismatch is shown, not refused.** A board touch or a teach under a datum other than the current one is kept,
   and the surface and the visit report the mismatch. (`datum_mismatch` counts it.)
2. **Bottom focus requires a measured focus.** A tip from focus needs both nozzles with `calibrated` true and a
   `focus_z_steps`. A focus that is not measured is refused rather than assumed.
3. **Blow cannot be switched on.** The blow valve's polarity is unproven (docs/udp-protocol.md §10.30). `blow_enabled` true
   is refused with `blow_polarity_unproven`. The blow time (`blow.ms`) may be set.
4. **Teach requires ARM and the Test-GantryReady rule.** Teaching reads the gantry now, so it goes through
   `Get-GantryReadyProblem`: armed, the ZMC connected, the gantry enabled, a datum, not a `corner_manual` datum while switch
   homing is available, the axes idle, and no move still awaiting its arrival read-back.
5. **A pick depth needs no ARM, but it needs the nozzle over the pocket.** Recording a depth reads the gantry counter and
   the server's height belief, and writes a file; it moves nothing. It is refused unless the feeder is taught, the gantry is
   settled and not off target, the nozzle is over the pocket (decision 11), the head has not restarted, the nozzle is not
   moving or unconfirmed, its height is known, below home and not over `z_max_down_mm`, and it has a tip delta.
6. **The point carries two extra fields, `datum_id` and `offset_measured`.** They are not in the plan's list. They let the
   surface and the report show what each point was touched under and whether its offset is measured.
7. **Every mutating route is a POST.** The plan's routes were named, not their methods. A GET to a write route is a 404.
8. **Teaching writes `config.changed` and `feeder.taught`.** Both, so that the change is recorded as configuration and
   the teach has its own kind for the journal's records table.
9. **The park position is shown, not resolved.** The disagreement between the code default and the file is reported.
10. **The Z timing model from a measurement is written live.** `/api/cycle/z-timing/set` writes `source: measured` to
    cycle.json and changes the model in use from the next Z move. ⚠ A too-small `ms_per_mm` or `base_ms` lets a nozzle be
    counted as up sooner than it is. The figure is the operator's measurement, not one this server made, and the head
    board does not confirm any Z move.
11. **The pocket tolerance is 1.0 mm, by belief.** A feeder depth is recorded only when the nozzle is within 1.0 mm of the
    pocket by the server's own belief of its place (the gantry counter plus the calibration's top link and offset). This
    is a tolerance on a belief, not a measurement, and the figure is a chosen constant (`$cycleReachMm`). A depth recorded
    1.0 mm off the pocket centre is still a depth for that pocket. The owner confirms or changes the figure.
12. **Required fields have no default** (see How the files are read and written). An absent package thickness, tip delta,
    reject position or board-point field is refused, not read as 0.
13. **Unknown and non-canonical keys are refused, not dropped or renamed.** A key the server does not know, or a key not
    written as the server writes it, stops the file being read until it is corrected by hand.
14. **A write that the reader would not read back is refused before the save** (`readback_refused`).
15. **Route words are case-insensitive; file words are not.** A route reads `Touch` as `touch`; a file must say `touch`.
16. **The depth route syncs the hardware state first**, as teach and board-touch do, so the height belief it uses is the
    controller's latest report.
17. **`offset_measured` is recorded and shown, and changes nothing** (see Conventions).

## The page (step 16)

The card «فیدرها و ارتفاع‌ها» (`#fdhCard`, at the end of the feeders tab of `webui/index.html`; its script is between
`// === FDH BEGIN ===` and `// === FDH END ===`, every name in it prefixed `fdh`/`FDH`) teaches these two files. It is the
only caller of the routes above. Every check stays the server's: the page parses a typed number so that a typo is not sent
(Persian and Arabic digits, `٫` and `−` are read; a comma is refused, not read as a point) and does nothing else to it. The
number boxes are **text boxes** with the decimal keypad (`inputmode`), not `type="number"`: a number box of a browser gives an
empty value for text it cannot read, which looks exactly like an empty box, so a comma or Persian digits under an English
browser would be dropped from a save without a word. A number box that did reach the card with `validity.badInput` is refused
with a sentence all the same. The ranges the server accepts today are shown as a hint in each box's title; they decide nothing.

| section of the card | what it shows | what it sends |
|---|---|---|
| feeders | the feeders the job uses (from the placement list) plus every feeder with a record plus ones added by number; per feeder chips: place taught or not, depth known or not, kind, disabled, taught under another datum | none |
| one feeder (selected) | its place and its source and datum, its depth (commanded, for the reference nozzle, with the nozzle and tip delta it was taken with), the six settings with the source of each | «ثبت جای فیدر» `POST /api/feeder/teach?id=`; «ثبت عمق برداشت» `POST /api/feeder/depth?id=&nozzle=` (the working nozzle); «ذخیرهٔ تنظیم‌های فیدر» `POST /api/feeder/set?id=` with only the fields that changed; «برو ببین» `POST /api/feeder/visit?id=` (asks first when the record was made under another datum than the one in force, unless both came from the home switches) |
| nozzle and Z step | the working nozzle, the Z step (1, 0.1 or 0.05 mm), the commanded height of that nozzle, the last gantry counter | ▲ ▼ through the Heads tab's `jogNozZ` (`/api/head/z`), ▲▲ through `nozToTop` (`/api/head/z-to`) |
| board surface | the touch points, the verdict of `board.surface` (none yet / too few / collinear / built from n points), points left out for a missing tip, points under another datum | «ثبت نقطهٔ سطح برد» `POST /api/cycle/board-touch?nozzle=[&job=]`; «پاک کردن همهٔ نقطه‌ها» `POST /api/cycle/board-clear` (asks first) |
| tips | per nozzle its delta and source; the reference nozzle as zero by definition | «از فوکوس دوربین پایین» / «از لمس برد» `POST /api/cycle/tip?nozzle=&source=` (asks before replacing a tip) |
| packages | the five thicknesses with «اسمی» until measured | «ثبت اندازهٔ من» `POST /api/cycle/package?pkg=&mm=` |
| reject bin | the place, the drop depth | «ثبت محل دورریز» `POST /api/cycle/reject/set-here`; «ثبت عمق رها کردن» `POST /api/cycle/reject/drop-depth?mm=` |
| Z timing model | assumed or measured (the operator's), the two figures | «ثبت عددهای اندازه‌گیری‌شده» `POST /api/cycle/z-timing/set?base_ms=&ms_per_mm=` (asks first, showing the figures in use beside the new ones and calling out a figure that is lower: nozzles then count as up sooner and the gantry-travel and Z-down gates open sooner) |
| heights and pauses | hover, press, bite, the two dwells, the blow time, the console pause | «ذخیرهٔ ارتفاع‌ها و مکث‌ها» `POST /api/cycle/set?` with only the settings that changed. Blow cannot be switched on from the card |

- **Reads.** `GET /api/cycle/data` once when the tab opens, on «خواندن دوباره از سرور», and after a write whose outcome is
  unclear (below); a write that succeeds answers with the view, so it needs no read. No read at boot and no timer of the card's
  own. The one place the card repeats a request is the wait after «برو ببین» (below): `/api/status` every 150 ms for at most
  30 s, through the page's `waitUntilStopped`.
- **One request at a time.** At most one write of the card is in flight (`FDH.busy`), and a write is not started while a read
  is (`FDH.loading`); the reload button is refused while a write is in flight. Two reads can overlap only when the operator
  presses reload during one: the newer read wins (`FDH.seq`), and a write's answer advances `FDH.seq` too, so a read issued
  before it can never replace its view. ▼ waits for the same requests (below).
- **A write's answer** is taken one of three ways. A refusal (the machine state plus `error`/`code`) is shown as the Persian of
  its code (or of its text, for a gate without a code) with the server's English under it, and also in the page's toast; the
  view is not changed and nothing is read again. The cycle view with `success: true` replaces the view. Anything else (an
  answer that is not JSON, a state with no error, a lost request, one STOP aborted) leaves the card not knowing whether the
  file was written, so it says so and reads the files again.
- **Typed values** that were not saved stay in their fields when a section is drawn again, unless the stored value under them
  changed (then the stored value is shown). A feeder's drafts are dropped when another feeder is selected.
- **The datum in force** is the last status's (`datum_id`, `datum_source`, `datum_set`), not the one the view was read under:
  every `Set-Datum` makes a new id, so after a Reset with the tab open the chips «با مرجع دیگری ثبت شده» move at once, with no
  request. Two datums that both came from the home switches are the same physical frame and are not asked about before a visit;
  with `datum_set` false the card asks nothing, because the server refuses the move.
- **The Z readout** takes the height from `z_heights` (every machine state carries it fresh, a Z jog's answer included). The
  `z_belief` block is attached to the state by `/api/status` only, so in the answer of a jog it is the previous status's: it
  gives the height only when `z_heights` has none, and its busy time and held flag are said to be as of the last status.
- **What moves**: «برو ببین» (a gantry move through the server's `Start-GantryMoveTo` and its gates; a routine of the page in
  the sense of `pageMotion`, so it is refused while a 0201 plan runs and while the job runner moves the camera) and the
  nozzle's ▲ ▼ ▲▲. Those four carry `data-motion`; nothing else does.
- **The wait after a visit.** The card does **not** take the first status that says the gantry is idle for the end of the move:
  the server documents that an axis can read idle before its move has begun (`Test-GantryArrived`), and `/api/status` is
  answered from a snapshot up to 1 s old, so the first idle can be a read from before the move. The wait ends only on a status
  that says idle **and** has the gantry counter on the point sent (to within 0.01 mm, the rounding of the status), and then the
  card says what the status reads («وضعیت می‌گوید گانتری ایستاده و شمارندهٔ کنترلر روی نقطهٔ فرمان‌داده‌شده است»), never that
  the gantry arrived or that the camera is over the pocket. After 30 s, or on a STOP or Disarm, it says that the stop on the
  point was not seen and what the last status read (still moving; idle away from the point, with the difference; none).
  `waitUntilStopped` got an optional third argument for this (`{ settled, since }`); called as before, it is unchanged.
- **Pending.** A visit is pending from the moment its request is sent until its wait ends, whatever the answer was. **▼ is
  refused while one is pending** (and while any request of the card is unanswered, during a 0201 plan, and at a Z step the card
  does not offer); **▲ and ▲▲ are never held back by the card**, only by the server's own rules, as on the Heads tab. The
  server's Z-down gate reads the axes' idle flag alone and does not look at a gantry move still awaiting its read-back, so the
  page's guard is a second layer, not the first (see "Open for the server").
- **A visit whose answer is lost** (the network, the browser, a STOP that aborted the request) **or not understood** says that
  it is not known whether the move was sent, that the gantry may be moving, to watch it and to press STOP or the E-stop if it
  must not move; it reads the files, stays pending and waits all the same, and its last sentence says that the answer was lost.
- **What the card does not say**: that a nozzle is on a part or a board, that the gantry arrived, or where a Z lift is. A depth
  is the depth the server commanded.
- **Persian**: plain sentences on the page's design tokens (`<style id="fdhStyles">`, every rule under `#fdhCard`). The step-15
  codes are in `REFUSAL_CODE_FA`, and `REFUSAL_FA` gained the rule for the corner-datum gate text (see Refusal codes).

⚠ Residuals, as at the head of this document and unchanged by the page: the E-stop is single-channel and needs a person; there
is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft limits
live only in the PowerShell host); racking of Y1 against Y2 is undetected; the vendor boards acknowledge nothing, so a Z height
the card shows is a belief; the effect of 106r on a Z lift is unproven. «برو ببین» and the nozzle's ▲ ▼ ▲▲ move the machine under
those conditions, which is why they carry `data-motion` and sit beside a warning that says so. Nothing in the card is a safety
function. Logged in `docs/SAFETY-RESIDUALS.md` (2026-10-21, step 16).

`scripts/test_teach_page.mjs` is the card's test (see Tests).

## Open for the server (found in the step 16 review, outside that step's files)

- **`/api/status` has no flag for a gantry move still awaiting its read-back.** `Start-GantryMoveTo` sets `$script:gantryTarget`
  and the tick clears it when the move is judged; the status carries only `moving` (`-not Test-AxesIdle`), which can read idle
  before a move has begun. The page works around it by requiring the counter on the point as well; a `gantry_move_pending` flag
  in the status would let it wait on the server's own judgement, and end early on an off-target arrival.
- **`Get-NozzleZDownRefusal` reads `Test-AxesIdle` alone.** It does not refuse while `$script:gantryTarget` is set, which
  `Get-GantryReadyProblem` does use to refuse a second gantry move. A Z-down sent between a gantry move's request and the
  first non-idle read is not refused by the server (from the Heads tab either). The card's ▼ guard is a second layer over
  this; the first would be one line in the server and a test. Not done in step 16: it changes step 13's gate and is for
  hamed to decide (`docs/SAFETY-RESIDUALS.md`, 2026-10-22, step 16 review).

## Not built in step 15 (and not by step 16)

- Anything run on the machine, against the real server or in a real browser. Step 16 adds a page and changes nothing on the
  server (one Persian rule and one card in `webui/index.html`, one test, and this document); the card has run only in a vm with
  a stand-in DOM and a simulated server, and the PowerShell 5.1 server side of these routes is as step 15 left it.
- The tip «از فوکوس دوربین پایین» needs a C6 bottom-focus measurement of both nozzles; the card always offers the button, and
  the server refuses (`tip_focus_not_measured`) until the measurement exists. The card takes no focus value of its own.
- The executor and the run plan (later steps): nothing moves a nozzle to a feeder or a board point from these files. Only
  `/api/feeder/visit` moves anything, and it moves the top camera.
- `Get-PickDepth` and `Get-PlaceDepth` are unused by any route. They are the arithmetic a future executor will use, and
  are tested by `scripts/test_cycle_data.ps1`.
- Every value in this file is now read by some code: `r_timing`, `place_press_mm`, `pick_bite_mm` and `hover_mm` by the air executor
  since plan step 18; `console_presence_pause` and `first_run_done` (and `first_run_done` is written) since step 19; the plan check reads
  `pocket_angle_deg` and a feeder's `kind` and `enabled` since step 17; the pick modes read `dwell.pick_ms` and each plan feeder's
  `interval_ms`, `tape_settle_ms` and `advance` since step 20; and since step 21 `production` reads `dwell.place_ms` and `place_press_mm` (through
  the place depth) and the head reset reads `head_reset_keeps_held`. Being read is not being measured: every figure is still a value somebody
  typed or a vendor default, and the machine acknowledges none of it.
- Blow on: refused until its polarity is proven.
- Measurement of the Z height. The depths are commanded. The lift reports its position back (docs/udp-protocol.md §10.19),
  and that measurement has not been made.
- Racking detection, travel limits enforced by a controller or a drive, and the effect of 106r on a Z lift. The residuals
  above stand.

## Tests

`scripts/test_feeder_window.ps1` and `scripts/test_hand_readings.ps1` (plan step 5, under the same lock) cover the window verdict
and the hand readings: the refusals, the record and its read-back, the shape of both files, the stale rule and the routes.
`scripts/test_setup_status.ps1` covers the two stages' states, and `scripts/test_run_busy_allowlist.ps1` that both routes are
refused during a run.

`scripts/test_teach_page.mjs` (step 16, `node scripts/test_teach_page.mjs [page] [server]`, under the same lock) runs the page's
one inline script in a node vm against a stand-in DOM, a fake clock and a simulated server on loopback names. It checks that
every step-15 code (including those written through variables) and the code-less gate texts have Persian; that the card's
markup, ids, routes, timers and `data-motion` are as designed; that nothing is read at boot and nothing polls; that each button
sends its route with the query the server reads and nothing else; that refusals, lost, aborted and unreadable answers are
handled and one request is in flight at a time; that typed values survive a re-draw; that every string from the server is
escaped wherever it is drawn; that a visit ends its wait only on idle with the counter on the point (a scripted gantry that
reads idle with the old counters, idle for good away from the point, moving for good, a STOP, a Disarm, a lost, unreadable or
aborted answer), claims no arrival and holds ▼ back while pending (and only ▼); that a record made under another datum is
asked about first; that the number boxes are text boxes (the stand-in models a browser's number box, which gives an empty value
for text it cannot read); and the Z timing question, the Z step chips and the comment blocks of the motion routines. It sends
nothing to a machine address. Not covered: a real browser, the real server, the machine.

`scripts/test_cycle_data.ps1` (run under `flock /tmp/claude-0/ps-suite.lock`) covers the plane fit and the hull, the
outside-the-touched-area refusal, the tip arithmetic in both directions, missing inputs as codes, the depth over
`z_max_down_mm`, the teach gates, the stored `datum_id`, an interrupted atomic write leaving the old file, a torn file
refused and left byte-identical, NaN and infinity refused, the route wiring, the park report, the Z timing model at
start-up, the package and reject routes, the board touch pair, the focus refusal, the journal kinds and the rule order,
and the whole run under the fa-IR culture. The review of 2026-10-21 added (15) to (24): required fields, unknown and
non-canonical keys, the blow switch in a file, case-sensitive choice words, the read-back refusal, the depth gates (head
restart, busy window, unconfirmed hold, gantry moving, a pending move, off target across depth, teach, touch and reject),
the pocket tolerance, the absolute positions (G + top link + offset, the visit's Y, unequal scales), the defaults and the
nominal thicknesses, the GET-only views, and the Persian sentence for every code. The journal's tests
(`scripts/test_journal_store.py`) check that `cycle_data` is the first rule and that both files and their `.bak` copies are
archived.
