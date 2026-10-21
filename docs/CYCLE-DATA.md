# Production-cycle data: feeders, pick and place depths, the board surface, tips, packages, the reject station

Plan step 15 ("Feeder positions, pick depths, the board surface, tips, packages and the reject station are data the
server owns"). This document is the schema, the routes and the refusal codes as `webui-server.ps1` builds them. The
code's section header (`# ---- Production-cycle data`) carries the same conventions; where the two disagree, the code
is what runs and this file is what should be corrected.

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
| `cycle.json` | the server | `/api/cycle/*` routes only | yes: its Z timing model is loaded, and `/api/cycle/z-timing/set` changes it live |

Both files are beside `machine-state.json` and are gitignored (`.gitignore`: `/feeders.json`, `/cycle.json`, their
`.bak` copies and the `.<leaf>.<guid>.tmp` temporary copies). Both are machine data. Neither is in the repository.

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

## cycle.json

```
{ "version": 1, ... }
```

| section | fields | default | notes |
|---|---|---|---|
| `z_timing` | `base_ms` 0..5000, `ms_per_mm` 1..1000, `source` | 300, 100, `assumed` | the Z timing model. Loaded at start-up into `$zTimingCfg`; `/api/cycle/z-timing/set` writes `source: measured` and changes the model live from the next Z move |
| `r_timing` | `base_ms` 0..5000, `ms_per_deg` 0..100, `source` | 300, 3.0, `assumed` | kept, **not used yet** (no rotation move reads it) |
| `ref_nozzle` | integer 1..12 | 1 | the reference nozzle. Its tip delta is 0 by definition |
| `tips` | `{ "<n>": { delta_mm -50..50, source: bottom_focus or touch } }` | `{}` | the tip deltas (see the conventions). A nozzle with no entry has no tip delta |
| `board` | `margin_mm` 0..50, `points` (at most 200) | 3, `[]` | the board's touch points. See below |
| `packages` | `{ "0201"..."1206": { thickness_mm 0.01..5, source } }` | 0201 0.23, 0402 0.35, 0603 0.45, 0805 0.6, 1206 0.6, all `nominal` | the package thicknesses. Only these five names are accepted |
| `place_press_mm` | `mm` 0..5, `source` | 0, `assumed` | the press into the board after the part touches (not yet read by any executor) |
| `pick_bite_mm` | `mm` 0..5, `source` | 0, `assumed` | how far below the referred pick depth the nozzle presses onto the part (not yet read by any executor) |
| `hover_mm` | `mm` 0..42, `source` | 5, `assumed` | the hover height (not yet read by any executor) |
| `dwell` | `pick_ms`, `place_ms` 0..5000 integers, `source` | 0, 0, `vendor` | the vendor has no settle between a vacuum opening and the Z move (docs/udp-protocol.md §10.35), so the dwell is 0 by the vendor's own behaviour |
| `blow` | `enabled` bool, `ms` 0..2000 integer, `source` | false, 120, `assumed` | `enabled` cannot be set to true (see Decisions). `ms` is stored |
| `reject` | `null`, or `{ x_mm, y_mm, drop_depth_mm, datum_id, datum_source, at }` | null | the reject station (抛料位置). `drop_depth_mm` is null until set |
| `head_reset_keeps_held` | bool | false | a later step's switch; stored, not read yet |
| `console_presence_pause` | bool | true | the console's presence pause; stored, not read yet |
| `first_run_done` | `air`, `pick_to_reject`, `production` bools | all false | a later step's record of the first-run checks; stored, not written yet |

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
sentence in `REFUSAL_CODE_FA` (`webui/index.html`), added in step 15 as text only. `scripts/test_page_board_reports.mjs`
checks the codes that are written as literals in the server; the cycle routes pass most of theirs through a variable, so
that check does not see them, and `scripts/test_cycle_data.ps1` (test (24)) checks the step-15 codes instead. A refusal from an existing gate
(the ARM, the STOP, the ZMC, the datum, the axes, the soft limits of a move) carries the gate's own text and code and is
classified by the gate's rule. A gate code is blank for most of the ARM, connection, datum and motion-busy gates;
`stop_pending` and `stop_halted` come from the STOP gates.

| code | route(s) | meaning |
|---|---|---|
| `feeder_id` | feeder teach, depth, set, visit | the feeder is not a whole number from 1 to 80 |
| `nozzle_id` | feeder depth, board-touch, tip | the nozzle is not a whole number from 1 to nozzle_count |
| `feeder_value` | feeder set | an angle, interval, settle, kind, advance or enabled value is not valid |
| `request_empty` | feeder set, cycle set | nothing to set |
| `feeders_file` | every feeder route | feeders.json is unreadable, a version this server does not read, missing with a copy beside it, or fails its checks |
| `feeders_write` | feeder teach, depth, set | feeders.json could not be written; the old file is as it was |
| `cycle_file` | every cycle route | cycle.json is unreadable, a version this server does not read, missing with a copy beside it, or fails its checks |
| `cycle_write` | every cycle write | cycle.json could not be written; the old file is as it was |
| `gantry_position_unread` | teach, feeder depth, board-touch, reject set-here | the ZMC did not answer `?DPOS`; nothing was written. Its text does not begin `Cycle data refused`, so it is classified by its own rule |
| `outside_soft_limits` | teach, reject set-here | the gantry point is outside the soft limits. Refused, never clamped |
| `nozzle_height_unknown` | feeder depth, board-touch | the head is not homed (press Reset), the nozzle is in its unhomed list, or it has no recorded height |
| `depth_not_below_home` | feeder depth, board-touch | the nozzle is at home. Jog it down first |
| `depth_over_max` | feeder depth, board-touch | the nozzle's depth is deeper than `z_max_down_mm` |
| `tip_unknown` | feeder depth | the nozzle has no tip delta; set its tip first |
| `feeder_not_taught` | feeder depth, feeder visit | the feeder has no taught position |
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

## Journal

- Every writing route records `config.changed` with its `what` (`feeder_position`, `feeder_pick_depth`,
  `feeder_settings`, `board_touch`, `board_clear`, `tip`, `package_thickness`, `reject_station`, `reject_drop_depth`,
  `z_timing_model`, `cycle_settings`), its `section` and `file`.
- Teaching also records `feeder.taught` (the feeder, its position, `datum_id` and `datum_source`).
- At start-up, an unreadable cycle.json or feeders.json is recorded as `config.file_unreadable`. For cycle.json the Z timing
  model is then the built-in one (`assumed`); for feeders.json no feeder is used until the file is readable.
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

## Not built in step 15

- The page (step 16): nothing in `webui/` calls these routes yet. The step-15 codes have their Persian sentences in
  `REFUSAL_CODE_FA` (see Refusal codes); no card, button or form exists for them.
- The executor and the run plan (later steps): nothing moves a nozzle to a feeder or a board point from these files. Only
  `/api/feeder/visit` moves anything, and it moves the top camera.
- `Get-PickDepth` and `Get-PlaceDepth` are unused by any route. They are the arithmetic a future executor will use, and
  are tested by `scripts/test_cycle_data.ps1`.
- The values read by no code yet: `r_timing`, `place_press_mm`, `pick_bite_mm`, `hover_mm`, `dwell`, `pocket_angle_deg`,
  `interval_ms`, `tape_settle_ms`, `kind`, `advance`, `enabled`, `head_reset_keeps_held`, `console_presence_pause` and
  `first_run_done`. They are stored and checked, and that is all.
- Blow on: refused until its polarity is proven.
- Measurement of the Z height. The depths are commanded. The lift reports its position back (docs/udp-protocol.md §10.19),
  and that measurement has not been made.
- Racking detection, travel limits enforced by a controller or a drive, and the effect of 106r on a Z lift. The residuals
  above stand.

## Tests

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
