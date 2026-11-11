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
- **`offset_measured` is informational.** Each board point records whether its nozzle's offset is marked calibrated, **or is the
  reference nozzle's** (nozzle 1 in the `nozzle_1` frame: its offset is 0, 0 by definition, so there is nothing to measure and it is
  recorded as `true`; see «The reference nozzle» below). Nothing reads it: the surface, the tips and the depths do not change with it,
  and no route is refused by it.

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

`datum_id` and `offset_measured` are fields this step adds to the point. `offset_measured` is true when the nozzle's
calibration offset is marked calibrated, and for the reference nozzle (below); a point from an uncalibrated offset says so.
No field was added for the reference: the point's key set is strict (a key it does not know is refused on read), and a file written
with a new key would be refused by the server that wrote the previous version. The page derives «نازل مرجع X/Y» for a stored point from
its `nozzle`, which is 1, and the tag names the nozzle's role only: it does not say «offset zero», because a stored point holds no offset.

**A reader of `cycle.json` other than the page (an export, a provenance record) must do the same and never trust the stored
`offset_measured` of a nozzle 1 point as a measurement.** For nozzle 1 the field is not a measurement in either direction: a point
recorded before 2026-11-11 carries the nozzle's `calibrated` flag as it was then (`false` while the bottom-camera focus had not been
measured, `true` after) and one recorded after says `true` (the reference), and none of them says the offset was measured, because it is
0, 0 by definition. Label a nozzle 1 point «reference» from its
nozzle number and the `nozzle_1` frame (every touch is recorded in that frame only), never «MEASURED» from the field. A nozzle 2 to 8 point
still reads `offset_measured` as written. (The label «نازل مرجع» without «X/Y» belongs to the **Z tip-depth** reference, `ref_nozzle`, which
is nozzle 1 only by default; the two are different facts and the page words them differently.)

### The reference nozzle (2026-11-11)

In the `nozzle_1` frame of `nozzle-calibration.json` every other nozzle's offset is its axis less nozzle 1's, so **nozzle 1's own X/Y
offset is 0, 0 by definition**. It is not measured and it is not unmeasured: it is what the others are measured against (the imprint
goes to `top_link`, and `/api/calibration/save` and `/apply-offsets` refuse a nozzle 1 offset that is not 0). `Test-NozzleXyReference`
is true only for nozzle 1, only in the `nozzle_1` frame, and only when both stored offsets are exactly 0; whatever the nozzle's
`calibrated` flag says. `Get-NozzleBoardXy` returns `offset_reference` with it and keeps `offset_measured` true for the reference, so a
reader of `offset_measured` alone is unchanged. For every other nozzle `offset_reference` is false and `offset_measured` is the
`calibrated` flag, as it always was. A hand-edited nozzle 1 offset that is not 0, 0 contradicts its frame: it is not the reference, its
value is used as written, and it is measured only if `calibrated` says so. In the old top-camera frame (`top_camera_legacy`) the place is
refused with `calibration_frame` and nobody is called the reference.

`calibrated` is **not** changed by this: it still also stands for the bottom-camera focus having been measured (`Invoke-TipSet`'s
`tip_focus_not_measured` and the move to the bottom camera read it for that). Nothing here measures anything: `top_link`, the one
number nozzle 1's place on the board rests on, is a free-text imprint with no measured flag, so the reference nozzle's place on the
board is still a prediction from the file.

## Routes

Every route that writes is a POST. A GET to a POST route falls through to the server's 404, as the calibration routes do.
Every writing route answers with the cycle view (`/api/cycle/data`'s body) plus `success: true` and `message`. A refusal
is `Send-Refusal` with the text and the code below. No route writes after a refusal.

| route | query | effect | Sync first |
|---|---|---|---|
| `GET /api/feeders` | none | the feeders file's state and the feeders (`feeder_count`, `file`, `exists`, `problem`, `feeders`) | no |
| `GET /api/cycle/data` | none | the cycle view: `cycle` (complete), `board` (points and surface), `feeders`, `datum_id`, `datum_source`, `z_timing_in_use`, `z_max_down_mm`, `z_pulses_per_mm`, `nozzle_count`, `park`, `load_problems` | no |
| `GET /api/nozzle/tip-preview` | `nozzle` (1..nozzle_count) and EXACTLY ONE of `id` (1..80, a taught feeder) or `x` and `y` (mm, gantry frame) | **a preview, read only**: the gantry target that would put nozzle N's tip over feeder F's pocket or over the point, and the soft limits of that target. A soft-limit problem is reported as `soft_limit_problem`, not refused. The answer carries `tip_predicted: true`, `offset_measured` (false while the nozzle's offset is not marked calibrated, true for the reference nozzle), `offset_reference` (true for nozzle 1 in the `nozzle_1` frame with offset 0, 0, whose message then says it is the reference nozzle and its place rests on `top_link` alone, instead of "offset is not measured"), `datum_current` (false when the feeder was taught under another datum, or no datum is set now; the answer then names `feeder_datum_id` and `datum_id`, and the message says the target may be off by the datum shift; a point has no datum to check and is current), `motion: false` and `written: false`. It reads `feeders.json` and `nozzle-calibration.json` only: **it moves nothing, writes nothing, reads and sends nothing to the ZMC, and calls neither `Start-GantryMoveTo` nor `Sync-Hardware-State`**. A refusal is the answer itself (`ok: false`, `error`, `code`, `motion: false`, `written: false`); it is not sent through `Send-Refusal`, so it is neither journalled nor set as the last message. It is on the busy allowlist as a read, so it is answered during a run; the allowlist does not check the verb, so a POST to it is answered not found. The tip's place is the calibration's prediction, not a measurement on the machine | no |
| `POST /api/feeder/teach` | `id` (1..80) | records the feeder's position from the gantry now | yes |
| `POST /api/feeder/depth` | `id` (1..80), `nozzle` (1..nozzle_count) | records the pick depth from the nozzle's commanded depth, referred through its tip delta, after these gates: the feeder is taught; the gantry is settled (not moving, no move awaiting its read-back) and not off target; the nozzle is over the pocket (1.0 mm, by belief); the head has not restarted; the nozzle is not in, or holding, a Z move; its height is known, below home and not over `z_max_down_mm`; it has a tip delta. Reads the gantry counter; moves nothing | yes |
| `POST /api/feeder/set` | `id`, and any of `angle` (-180..180), `interval` (10..500), `settle` (0..1000), `kind`, `advance`, `enabled`. An empty value is ignored; at least one must be given | sets the feeder's settings; each value is checked before anything is written | no |
| `POST /api/feeder/visit` | `id` | moves the top camera over the pocket through `Start-GantryMoveTo` and its gates. Writes no cycle data | yes, before and after |
| `POST /api/nozzle/go-feeder` | `nozzle`, `id` | moves the gantry so that nozzle N's **tip** (not the top camera) is over feeder F's taught pocket. **A pair the owner declared physically unreachable (`Get-DeclaredReach`: nozzle 8 on feeders 1-6 and 41-46, nozzle 1 on 34-40 and 74-80) is refused first, with `nozzle_cannot_reach_feeder`, before the feeders file or the calibration is read and before any motion**, taught or not and whatever the arithmetic says. The target is the pocket less `top_link` and the nozzle's offset, worked out as the preview works it out, and the move goes through `Start-GantryMoveTo` and all its gates (ARM, STOP, the soft limits, and the nozzle travel check: a nozzle believed down refuses any move longer than `travel_jog_mm`). Raises and lowers no nozzle, writes no cycle data. The tip's place is the calibration's prediction, not a measurement. The page's buttons «بردن نوک نازل کاری روی جیب» (feeders card) and «بردن نوک نازل روی این قطعه» (placement tab, through go-tip) ask the preview first and wait for the counter afterwards (`scripts/test_tip_go_page.mjs`) | yes, before and after |
| `POST /api/nozzle/go-tip` | `nozzle`, `x`, `y` (mm, gantry frame) | the same move for a point instead of a pocket (a placement part's centre, as the page's board-to-machine conversion gives it). Not on the busy allowlist, so it is refused during a run | yes, before and after |
| `POST /api/cycle/board-touch` | `nozzle` (1..nozzle_count), `job` (text; control characters replaced, cut to 24 characters with `...`) | adds a touch point at the nozzle's place and its commanded depth | yes |
| `POST /api/cycle/board-clear` | none | removes every touch point. Tips, packages and the reject station are kept | no |
| `POST /api/cycle/tip` | `nozzle` (1..nozzle_count), `source` (`bottom_focus` or `touch`) | sets the nozzle's tip delta from C6's focus or from a touch pair | no |
| `POST /api/cycle/package` | `pkg` (one of the five), `mm` (0.01..5) | sets a measured thickness, `source: measured` | no |
| `POST /api/cycle/reject/set-here` | none | records the reject station at the gantry's own point (read from `?DPOS`): the same kind of top-camera point a feeder's position is, not a nozzle's place. Recorded with its datum; the drop depth is kept if set | yes |
| `POST /api/cycle/reject/drop-depth` | `mm` (0.01..`z_max_down_mm`) | sets the reject drop depth. Refused until the station is recorded | no |
| `POST /api/cycle/z-timing/set` | `base_ms` (0..5000), `ms_per_mm` (1..1000) | sets the Z timing model from a measurement, `source: measured`, and changes the model in use from the next Z move | no |
| `POST /api/cycle/set` | any of `blow_enabled`, `blow_ms` (0..2000), `dwell_pick_ms`, `dwell_place_ms` (0..5000), `hover_mm` (0..42), `place_press_mm` (0..5), `pick_bite_mm` (0..5), `console_presence_pause`. An empty value is ignored; at least one must be given | sets those settings | no |

The preview's refusals (`GET /api/nozzle/tip-preview`) begin `Cycle data refused: ` like the others. Their codes, each with a Persian sentence in `REFUSAL_CODE_FA`: `preview_form` (the form takes EXACTLY ONE of `id` or `x` and `y`, with the nozzle), `nozzle_id`, `feeder_id`, `feeders_file`, `feeder_not_taught`, `bad_target`, `calibration_missing`, `calibration_missing_copy`, `calibration_unreadable`, `calibration_frame`, `top_link_missing` and `offset_missing`. The preview writes no data file and journals nothing, refused or not: a refusal is the route's own answer, so there is nothing to record and nothing to undo.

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
| `nozzle_cannot_reach_feeder` | nozzle go-feeder | the owner declared that this nozzle cannot physically reach this feeder (`Get-DeclaredReach`, 2026-10-28). A planning refusal, not a safety function: it is enforced only in this software. The run check raises the same code for a plan (`docs/CYCLE.md`). The tip preview (a read) and `/api/nozzle/go-tip` with a pocket's own x and y are not judged by pair |
| `calibration_unreadable` | feeder depth, board-touch, tip | nozzle-calibration.json is unreadable and is not replaced |
| `calibration_missing` | feeder depth, board-touch, tip preview | there is no nozzle-calibration.json yet |
| `calibration_missing_copy` | tip preview | there is no nozzle-calibration.json, but a `.bak` or a temporary copy of it is beside it. Not seeded, not replaced: copy it back by hand |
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
- Refusals are classified by `REFUSAL_RULES`; the first rule, `^Cycle data refused`, makes them `cycle_data`.

## Park position (shown, not resolved)

Owner decision, 2026-10-26: the code default is the owner's measured park, X 567.7 and Y 132.6 mm (before that 557.0, 118.1).
Reset stops on its sensor point (X 566.67, Y 135) and then the page sends `/api/park` to the park in use. Which park stands when
the file and the code disagree is still shown and not decided by this report.

`/api/cycle/data` returns `park`: the code default (567.7, 132.6 mm, from `gantryCfg`), the `machine-state.json` value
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
17. **`offset_measured` is recorded and shown, and changes nothing** (see Conventions). It is true for the reference nozzle (2026-11-11).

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
  nozzle's ▲ ▼ ▲▲. Those four carry `data-motion`; nothing else does. (Since 2026-11-11 the guide drawn inside the card adds one more,
  «برو به جای پیش‌بینی‌شده», a gantry move to a PREDICTED point: see the section on the feeder bank model below.)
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

## The feeder bank model and the guided teach of all 80 feeders (S2, 2026-11-11)

The feeders stand in rows of equal spacing, so most pockets need not be taught one by one to be *found*: a straight line through
the pockets the operator has taught says roughly where the others are. The feeders card got a **guide** that fits that line, says
where every other feeder is **predicted** to be (kept apart from where it was **taught**), names the taught points that do not belong
on the line, shows all 80 feeders as a progress grid, says which one to teach next, and has one button that sends the gantry to a
predicted point. It is the `// === FBK BEGIN ===` … `// === FBK END ===` block of `webui/index.html` (every name prefixed `fbk`/`FBK`, right
after the FDH block), drawn into `#fbkGuide` inside the feeders card (`#fdhGuideBlock`, above the feeder list).

⚠ **A prediction is not a measurement.** It is a line fitted through points taught by eye with the top camera; where the pocket really
is, is what the camera shows. Nothing here checks the gantry counter's scale (owner-confirmed 500 pulses/mm, not re-measured here) or
that a pocket exists where the line says. The page never says that the camera arrived over a pocket, only what the status read. None of
this is a safety function. Labels on the page: **ثبت‌شده** (taught, the operator's), **پیش‌بینی** (predicted, the line's), never one for
the other.

### What it reads, what it writes, what it moves

- **Reads** `FDH.view` (`GET /api/cycle/data`, which the card already reads: the guide adds no read) and the datum in force (`fdhDatum()`,
  the last status's). The guide draws again when the card does, when a feeder is selected, when the datum changes (or stops being set: the status keeps the old id then, and the guide offers no visit on it; this is one added
  condition in the feeders card's own datum check) and when the working
  nozzle is picked.
- **Writes nothing, anywhere.** Nothing is added to `feeders.json` or `cycle.json`, no route is added, no browser storage is used (the
  block has no `localStorage`, no timer). The grid, the predictions, the outlier list and the bank configuration live in page memory only;
  a reload brings back the owner's layout. A pocket is written **only** by the operator's «ثبت جای فیدر» (`POST /api/feeder/teach`, the
  card's own route, which records where the gantry counter reads *now*). The block has no code path that writes a pocket, and a prediction
  is never sent as a taught point.
- **Remembers, in page memory only,** the predicted point it last sent the gantry to for each feeder (`FBK.sent`), so that a teach with the
  gantry still on it can be asked about (below). It is not sent anywhere and not stored.
- **Moves, and only this:** «برو به جای پیش‌بینی‌شده» (below), the gantry only.
- **One implementation.** The model is the text between `// === FBK PURE BEGIN ===` and `// === FBK PURE END ===`: no DOM, no network, no
  clock, no storage, no random. `scripts/test_feeder_bank.mjs` reads that text out of the page and runs it alone in an empty vm, and
  `scripts/test_feeder_guide_page.mjs` runs the whole page; there is no second copy of the model anywhere (the page test checks this).

### The bank configuration (data, with a validator)

The layout of the rows is a JSON text, not code (`fbkValidateConfig(cfg, feederCount)` → `{ ok, problems[], config }`; every problem has a
code, a path and Persian text, and all are listed, none hidden behind another). Version 1:

```
{ "version": 1, "id": "…", "title": "…", "basis": "…",
  "banks":  [ { "id": "A", "name": "…", "first": 1, "count": 40, "axis": "x", "direction": 1 }, … ],
  "facing": [ { "a": "A", "b": "B", "map": "same" } ],
  "rules":  { "outlier_floor_mm": 0.5, "outlier_sigma": 4, "min_pitch_mm": 1 } }
```

A bank is `count` consecutive feeders from `first`, in a row along `axis` (`x` or `y`); `direction` is `1` when that coordinate rises
with the feeder number, `-1` when it falls, `null` when nothing is declared. `facing` pairs two banks of the same count and axis, `same`
(feeder i against i) or `reversed` (i against the last minus i); `same` with opposite directions is refused, as is `reversed` with equal
ones. Unknown keys are refused (a misspelt key would silently switch a setting off), as are overlapping banks, a bank past the last feeder,
a duplicate id, more than 64 banks, a count over 400, a floor of 0 (a limit of zero would flag every pocket of a clean row), a gate under 2
or over 10, and a text that is not JSON.

- **The default is the owner's layout** (owner, 2026-10-28): two banks of 40, `1…40` and `41…80`, 41 facing 1 and 80 facing 40, both rows
  running the same way along X. ⚠ **`direction: 1` (X rises with the feeder number) is not something the owner said**: it is read from his
  reach list together with `docs/head-geometry.md` (nozzle 8, the highest, cannot reach feeders 1–6 and 41–46, which are therefore at the
  low-X end of each row). If it is wrong the model says «direction conflict» and still predicts from the points; a bank's `direction: null`
  declares nothing.
- **Another layout is just another configuration**, for example three banks of ten (`first` 1, 11, 21, `count` 10, two `facing` pairs). It is
  applied from the box «پیکربندی ردیف‌ها (داده)» at the foot of the guide («اعمال پیکربندی»), refused with every problem listed if it is
  not valid (the layout in force then stays), and put back by «برگشت به چیدمان صاحب دستگاه». A configuration applied there lives in page
  memory only.

### What the model computes (per bank)

Pocket *k* (*k* = 0 for the row's first feeder) is at `P(k) = A + k·S`: x and y are each fitted against *k* by ordinary least squares (the
points are not regressed on each other, because the row's spacing is the point of the model). Then:

- **Pitch** `|S|`, its standard error (the slope's), the **spread of the neighbours' spacing** (read from the taught pairs that are
  adjacent), the **direction** (does the coordinate rise or fall with the number, against what the configuration declares: a conflict is
  a warning, not a refusal), the residuals in mm and the largest.
- **A predicted x, y for every feeder of the row**, with an uncertainty `σ·√(1 + 1/n + (k − k̄)²/Skk)` where `σ = √(SSR / (n − 2))` is the
  **root-mean-square two-dimensional distance** of the taught points from the line (SSR = the sum of their squared distances, x and y
  together), so it is about **√2 times the per-axis scatter**, not a per-axis standard deviation. It is the scatter **of the taught points
  only**: the gantry counter's scale and any error all the points share (the whole row taught to one side) are not in it, and it is not a
  measured accuracy. The page says all of this next to every ± (the sentence is `FBK_SCATTER_ONLY_FA`), and the same figure's label in the
  row's pitch line reads «خطای معیار گام» (the pitch's standard error from the same scatter). The page also flags a feeder outside the span
  of the taught ones (extrapolation). With exactly two points the fit is exact and no uncertainty can be estimated; the page says so.
- **What counts as taught.** The model takes a position as **taught** only when its `xy_source` is `taught_topcam`, which is what
  `POST /api/feeder/teach` writes (the top camera centred on the pocket, by eye). A record that has coordinates with another source
  (a migrated or hand-typed one) or none is **not** counted as taught: it is left out of the fit and the grid says so in a warning naming the
  feeder and its source (`not_taught_by_camera`), so a number nobody looked at never passes as «taught by eye». It still holds its place
  against a second feeder in the teach check below, because two feeders must not share one pocket whoever wrote the first.
- **Frames.** A point taught under another datum than the one in force may sit elsewhere on the machine. The model uses the rule the card
  and the server already use (`fdhVisitNeedsConfirm`, `Test-RunOtherDatum`): two datums are the **same frame** when their ids are equal or
  when both came from the home switches. A point in another frame is **stale**: it is shown as such, it is **not mixed into the fit**, and
  the groups are reported (datum ids, sources, feeders). Mixed home-switch ids merged into one frame are listed in a warning, never merged
  silently. The server's warn-not-refuse decision (`taught_old_datum`) is not touched, and nothing re-bases a point to another datum.
  With no datum known (the status says `datum_set` false) the largest group is taken as the reference and the result says so, and **no
  visit button is offered** (the frame the gantry now stands in is not known).
- **Cross-bank consistency** for each `facing` pair, a number computed from the two fitted lines: the gap between facing feeders at the
  two ends of the row (ΔX, ΔY), how much that gap changes from one end to the other (0 means the rows are parallel and keep step), the mean
  shift along the row, and the difference of the pitches; more than half a pitch warns. It says whether two fitted rows agree with each
  other, and proves neither is right.

**Row states** (each with Persian wording): `ok` (a line, so predictions), `no_points` (nothing taught: no prediction, says to teach two,
best the two ends), `one_point` (a line needs two: no prediction, names the feeder and which to teach next), `only_stale` (every taught
point is in another frame: no prediction), `degenerate` (the points are nearly in one place: pitch under `min_pitch_mm`).
**Feeder cells**: `taught` ✓, `predicted` ○ (predicted only), `missing` – (nothing taught and no prediction), `stale` ⚠ (taught under
another frame), `outlier` ✖ (taught, off the line, left out of it); a **suspect** mark ؟ (see the outlier rule) and a **⛔ overlay**
(below). Each cell is shown by colour **and** text: a class for the colour, a symbol on the cell, and the status in Persian in its tooltip
and `aria-label`; the legend names all of them.

### The outlier rule, and what it cannot see

A taught point is an **outlier** when its distance from the line fitted through the *other* points exceeds

```
limit = max(floor, min(gate · σ_pred, pitch / 2))      with five or more points in the row
limit = max(floor, pitch / 2)                           with four or fewer
```

`floor` = 0.5 mm, `gate` = 4, both configuration (`rules`). `σ_pred` is the scatter of the other points about their own line (a robust
figure, the median of their radial residuals scaled to a per-axis σ), widened to the point's own place on the line. Why each term:

- **`pitch / 2`** is the one fact that needs no data: a point more than half a pitch from its place is nearer another feeder's place than
  its own, which is exactly what teaching the neighbour's pocket (or the wrong number) produces. It caps the limit however loose the others
  are.
- **`gate · σ_pred`** (4σ: for a two-dimensional normal error about 3 in 10 000) makes the limit follow how steadily *this* operator teaches.
- **`floor`** is a stated rule, **not a measured teaching accuracy** (nothing measured one): below it nothing is called an outlier, because
  a perfect row has zero scatter and would otherwise flag a micron.

The point flagged is the one whose removal leaves the others on the straightest line (the best single deletion), not the one with the
biggest leave-one-out residual (with few points a good end point can have a bigger leave-one-out residual than a bad one in the middle);
it is removed and the test repeats while four or more points remain, so one wrong feeder does not drag every prediction. **A tie** between
candidates, or **three points that disagree by more than half a pitch** (or by the floor, when the floor is larger: the limit of a row of four), cannot say *which* is wrong: nothing is removed, the points are
marked **suspect** (؟) and the row warns. With two points nothing can be judged, and the page says so.

Measured on synthetic rows (a scratch stress run of the model with deterministic seeds: 2 000 clean and 1 000 slipped rows per cell, the
scatter per axis (so the two-dimensional distance the guide prints is about √2 times the σ of these rows), the slip in a random direction; **synthetic, not a machine**; `scripts/test_feeder_bank.mjs` bounds the same behaviour
with its own seeds: clean rows of 8 at 0.1 mm under 2 %, rows of 4 and of 5 at 0.02 mm none, a pitch-sized slip found every time from four
points on, a 3 mm slip found in at least 99 % of rows of 8 and 20 and 90 % of rows of 5 and never in a row of four):

| | rows of 4 | of 5 | of 8 | of 20, 40 |
|---|---|---|---|---|
| clean, per-axis σ = 0.02 mm: rows flagged | 0 % | 0 % | 0 % | 0 % |
| clean, per-axis σ = 0.1 mm: rows flagged | 0 % | 1.1 % | 0.15 % | 0 % |
| clean, per-axis σ = 0.2 mm: rows flagged | 0 % | 10 % | 7 % | 4–5 % |
| one point a pitch (17 mm) off: found | 100 % | 100 % | 99.9 % | 99.9–100 % |
| one point 2–5 mm off: found | **0 %** | 98.7–100 % | 99.6–100 % | 99.8–100 % |
| one point 1 mm off: found | 0 % | 90 % | 98.5 % | 99.9–100 % |

**Limits, stated.** (1) **A slip of a few millimetres in a row of four is not reported** (the data-free half-pitch fact is all that can
be used with so few points, since the others' scatter is read from `others − 2` degrees of freedom, which means nothing for four or fewer
others); a slip over half a pitch is found from four points on. A row of three that disagrees is only *suspect*. (2) An operator who teaches
with 0.2 mm scatter gets an occasional false flag from five points on (the floor and the gate are configuration for that). (3) The model
finds points that disagree with the others; it cannot find an error shared by all of them (the whole row taught a pocket to one side).
(4) It does not know the gantry counter's scale. Nothing here replaces looking at the camera.

### Using the guided teach

1. Open the feeders tab (the card reads the files). The progress grid shows all 80 feeders, one cell each, in the two rows (each row of
   forty as two lines of twenty, so that no common window needs a sideways scroll to see a whole row; where one is needed the scroll the
   operator had is kept across a redraw and a newly selected feeder is brought into view).
2. **«فیدر بعدی»** selects the feeder to teach next: first the two **ends** of any row that has no line yet (two ends give a line), then the
   feeders that were never taught (the cell says if one already has a predicted place), then outliers, then suspects, then the stale ones
   (taught under another frame: teach them again under the current datum). It only selects; it sends nothing.
3. Move the gantry by hand (the Move tab's jog) until the top camera shows the pocket's centre, then press **«ثبت جای فیدر»** (`POST
   /api/feeder/teach?id=`: the card's own route, which records the gantry counter *now*). For a feeder that has a prediction,
   **«برو به جای پیش‌بینی‌شده»** brings the camera near the pocket first; **the final centring is yours**.
   **Two checks run before that press sends anything** (`fbkTeachGuard`, called by `fdhTeach`, so they cover both teach buttons). They read
   the gantry counter of the **last status the page holds** (up to a second old; when the status has no counter neither check can be made
   and the server alone decides):
   - **Another feeder holds this spot: refused, nothing sent, nothing asked.** The counter is within `FBK_SPOT_TOL_MM` (1 mm) of another
     feeder's recorded point in the frame in force (the second press with the gantry not moved, or the wrong number selected). Two feeders
     would get one pocket, and with fewer than five points the outlier screen cannot see it. The sentence names the check, the counter,
     up to three feeders and their distances (nearest first), and what clears it (move the camera onto this feeder's pocket, or select the
     right feeder). A point under another frame is not compared (the two are not comparable); the feeder's own point is not «another».
   - **Still on the predicted point: asked first.** The counter is exactly (to 0.01 mm) the point the guide sent the gantry to for this
     feeder: teaching now would store the **prediction** under the label «taught by eye». The question says so and the operator may go on
     (a pocket whose centre really is on the line is possible); a «no» stops it, nothing sent. It comes after the card's own «replace the
     taught pocket?» question when both apply.
   If the answer is yes and the teach goes through, the result line carries a warning that the stored point equals the predicted one, and
   the cell is marked **✓≈** (a double border and the sentence in its tooltip), until the operator teaches the feeder again after moving
   the camera. The tolerance is a constant in the page (`FBK_SPOT_TOL_MM`), not a configuration key: a judgement that pitches of 17.5 mm
   make safe, to be revisited if a row is ever laid out tighter.
4. **«شروع ثبت راهنمایی‌شده»** (off by default) selects the next feeder by itself after each «ثبت جای فیدر» that the server accepted (and
   only then: a refused teach advances nothing). It never teaches, moves or writes by itself. It does **not** select the next feeder
   while the feeder-settings form holds a value that was typed and not saved (selecting another feeder drops it): the line says so and the
   selection stays; the operator saves the value, or presses «فیدر بعدی» himself (which drops it, as always).
5. The selected feeder's panel shows the **taught point beside the predicted one** (two boxes, labelled), the difference between them, the
   uncertainty of the fit, and, for a feeder the working nozzle cannot reach by the owner's declaration, a ⛔ note.

**The ⛔ overlay.** For the working nozzle picked in the card, the cells of the feeders it cannot reach by the owner's declaration
(`reachDeclared`: nozzle 8 cannot reach 1–6 and 41–46; nozzle 1 cannot reach 34–40 and 74–80, the same list as the placement table and the
server) carry ⛔ and say so. It is a second signal on the cell, not another status, and **not a skip**: the top camera reaches those
pockets and they can be taught; the refusal applies to picking with that nozzle.

### «برو به جای پیش‌بینی‌شده» (the predicted visit)

- **Route.** `POST /api/moveto?x=&y=` (three decimals), answered by the server with `Test-GantryReady`, `Sync-Hardware-State` and then
  `Start-GantryMoveTo`, the same function «برو ببین» ends in (`Invoke-FeederVisit`): ARM, the STOP gate, the gantry's state, the off-target
  gate, finite numbers, the soft limits, the nozzle travel check. `/api/feeder/visit` cannot be used for this: it takes an id and moves to
  the **stored** pocket, so it cannot carry a point that is not stored (and it must not store one). **Assumption for hamed:** `/api/moveto`
  is the existing guarded absolute move; it was chosen over adding a server route (nothing server-side changed in S2).
- **Moves only the gantry** (the top camera): no Z, no rotation, no valve, no head. It is a routine of the page in the 0201 card's sense
  (`pageMotion`, `PAGE_MOTION_FA.fbkVisitPredicted`), so it is refused while a 0201 plan or the AOI tour runs; it is refused while the job
  runner moves the camera (`autoRunning`, `stepBusy`, `handStep`), while another move of the card is pending (`FDH.visiting`,
  `TIPGO.busy`, `FBK.busy`) and while a request of the card is in flight. While it waits it is pending (`FDH.visiting`), so ▼ of the card
  is refused.
- **Refused by the page, with nothing sent** (a Persian sentence says which and what clears it): no prediction for that feeder; the datum in
  force not known (no Reset); a prediction that is not a number; a point **outside the soft limits** the status carries (the server checks
  them too; with no limits in the status the page invents none and lets the server decide); a bad feeder number.
- **It asks first**, and the question says the point is **only predicted**, not measured and not taught (the line through the row's taught
  points), gives X and Y and the uncertainty of the fit (or that two points cannot give one), says when the point is outside the taught
  span (extrapolated), names the feeder's own taught place when it has one (and that it is known as an outlier), **lists every warning of
  the feeder's row** (a trimmed point, a stale one, a direction or axis that disagrees, a two-point fit) **and of a facing row that
  disagrees**, because a point predicted from a row that disagrees with itself is not asked about like a clean one, says that only the
  gantry moves and nothing is saved, that the operator centres the pocket by eye and presses «ثبت جای فیدر» himself, and ends with the
  residuals. The ± in it carries the same label as everywhere (scatter of the taught points only, not an accuracy). A STOP pressed while the
  question is open cancels the send.
- **What the page remembers as «sent».** The point is recorded for that feeder when the request is made, put back when the server refuses
  it (the gantry did not go there), and kept when the answer is lost or unreadable (the gantry may have gone). It exists only to ask the
  question in step 3 above.
- **It waits as «برو ببین» does**: a status that says the gantry is idle **and** has the counter on the point sent (to 0.01 mm), never the
  first idle (a status can be a snapshot up to 1 s old); 30 s at most; a STOP or Disarm ends it. It says what the status read, that the
  point was a prediction, and that nothing was saved; it never says the camera arrived or is over a pocket. A refusal of the server is shown
  in Persian with its cause and «گانتری حرکت نکرد»; an answer that was lost or not understood says that it is not known whether the move
  was sent, that the gantry may be moving, to look at it and press STOP or the E-stop if it must not, at once and not after the wait.
- **It never writes.** No teach, no set, no depth is sent by it; the page test checks the server's view of the feeders is byte-identical
  after a visit.

⚠ Residuals, unchanged, and the predicted visit rests on all of them like every gantry move: the E-stop is single-channel and needs a
person, and it is the only stop known to reach all three controllers (nothing stops this machine automatically except software that may
itself have failed); there is no external device monitoring (EDM); there is no guard interlock; no controller or drive enforces a travel
limit (the soft limits live only in the PowerShell host); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so
a Z height is a belief; the effect of 106r on a Z lift is unproven. The card's top warning and the guide's own warning say the same in
Persian. Logged in `docs/SAFETY-RESIDUALS.md` (2026-11-11, S2).

### Decisions and assumptions taken for hamed (S2)

- The teach check (refuse when another feeder holds the spot, ask when still on the predicted point) is in the page and reads the last
  status; the 1 mm tolerance is a constant, not a configuration key. A point whose source is not `taught_topcam` is not counted as taught.
  The ± is labelled as the scatter of the taught points, not an accuracy (it is **not** rescaled to a per-axis figure: the label says what
  it is).
- The predicted visit uses `/api/moveto` (above), not a new route. Guided mode is **off by default**. The configuration is page memory only
  (nothing in `feeders.json`; a reload returns the owner's layout). `direction: 1` is inferred (above). The ⛔ overlay marks, and does not
  skip, a feeder the nozzle cannot reach. Keyboard shortcuts were not built. The floor (0.5 mm) and the gate (4σ) are judgements, not
  measurements, and are configuration.
- Not built: re-basing a point from one datum to another (a stale point stays stale: teach it again under the current datum), any write of
  a predicted pocket, a per-nozzle pick table (S3).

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
- The executor and the run plan were built after this step (plan steps 17 to 22, `docs/CYCLE.md`): the plan check
  (`POST /api/run/check`) and the executor (`POST /api/run/start`, `Start-Run` in `cycle.ps1`) read these files, and
  `/api/nozzle/go-feeder` and `/api/nozzle/go-tip` move the gantry so that a nozzle's tip, not the camera, is over a pocket or a
  point (nothing there raises or lowers a nozzle). None of it has been run on the machine: it is tested against fixtures and a
  simulator.
- `Get-PickDepth` and `Get-PlaceDepth` are read by the run plan (`Test-RunPlanAgainst` in `cycle.ps1`: `Get-PickDepth`, and
  `Get-PlaceDepthOnPlane`, the whole-plan form of `Get-PlaceDepth` that fits the board surface once) and so by the executor; no route of
  this step calls them. They are tested by `scripts/test_cycle_data.ps1` and `scripts/test_run_plan.ps1`. Their answers are commanded
  depths, never a measured height.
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

`scripts/test_feeder_bank.mjs` (S2, `node scripts/test_feeder_bank.mjs [page]`) runs the **pure model alone** (the text between the
`FBK PURE` markers of the page, in an empty vm: it checks the region names no page global, network, clock, storage or random). It checks
the configuration validator (the owner's layout and other layouts such as three banks of ten, every refusal with its code, path and
Persian text, all problems listed, the bounds on their edges), the fit against an independent least-squares oracle (pitch, spread,
residuals, predictions to better than a micron on exact rows and within the scatter on noisy ones, both rows, rows running along Y, a
reversed direction), the datum frames (stale points never enter the fit, mixed home-switch ids are merged and reported, a mark datum is
another frame, no datum known), the outlier rule term by term (floor, scatter, half-pitch cap, the gate and the floor as configuration,
an end point, two outliers, three and four points, ties as suspects), coverage and refusal states (no point, one point, only stale,
degenerate, unassigned and out-of-range feeders, garbage input), the cross-bank numbers, the order of «next feeder», the Persian wording
of every state (none says `undefined`, `NaN` or `null`), that the input is never mutated, and the statistics quoted above (false-flag and
detection rates over seeded random rows, including the stated limits).

Added after a mutation run (a copy of the tree with one guard dropped or one condition inverted at a time): the floor being a floor under
the half-pitch cap for rows of three and of four, home-switch points of different ids being one frame when no datum is known, the two reasons
a row can be degenerate, the cross-bank limit being the smaller pitch's, a reversed pair's pitch difference, and a rule that is not a finite
number being refused.

Added in the S2 review round (2026-11-11): the «another feeder holds this spot» function (`fbkSpotHeldBy`) on its exact edges (a distance
equal to the tolerance is held, a hair more is not), nearest first, other frames and the feeder's own point not counted, bad input
answering empty; a position whose `xy_source` is not `taught_topcam` (migrated, empty, `null`) listed as ignored and never counted as
taught; the validator's facing entry (a bank that was itself refused is not «unknown», an id in no bank says which one, a duplicate pair is
found beside a refused bank, every problem of an entry listed); the exact edges of the outlier limit and of the suspects of an asymmetric
row; the order and tie-break of «next feeder»; the cell fields (signed ΔX, ΔY, along and across, against an independent oracle); the
neighbour-spacing figure against an oracle; the scatter term of the limit (and its widening for the number of points and the point's
leverage) against an independent computation, with a ceiling on false flags for a loose hand; the raw nulls of an untaught row; and the whole
sentences of a row (the pitch with its labelled ±, the direction, the stray with its distance then its limit, the rule, both cross-row
sentences), each number in its own place.

`scripts/test_feeder_guide_page.mjs` (S2, `node scripts/test_feeder_guide_page.mjs [page] [server]`) runs the page's one inline script in the
same stand-in DOM, fake clock and loopback simulator as `test_teach_page.mjs`. It checks, from the server's text, that `/api/moveto` and
the feeder visit end in the same `Start-GantryMoveTo` and that `/api/feeder/visit` takes only an id; that the block names exactly one route
(`/api/moveto`, a POST through `serverFetch`), has no timer, no storage and one door for markup, registers the visit as a page routine, and
restates the residuals; the grid (all 80 cells, each by colour and text, the ⛔ overlay for all eight nozzles against `reachDeclared`, the
legend, the totals, a datum change); the selected feeder (taught beside predicted); the next feeder and guided teach (order, off by
default, advances only after an accepted teach, ends with «all taught»); the predicted visit (the one POST, the question that says
PREDICTED, the wait on idle-and-on-the-point, STOP, Disarm, a lost, unreadable or refused answer, every page refusal sending nothing, the
server's view of the feeders unchanged); the configuration editor; escaping of everything the server supplies; and that the only POSTs the
page ever sent were its boot report, its status polls, the operator's teach and the predicted move. It sends nothing to a machine address.

Added after the same mutation run: each side of the soft limits and the edge itself, a STOP pressed while the move command is in flight, a
counter on the point while the status still says moving, the action-log line, a prediction that is not a number, the extrapolation note, and
the server's null-coordinate rows for untaught feeders.

Added in the S2 review round (2026-11-11), section 9 of the file: the teach check (the counter on another feeder's point refused with the
whole sentence, three feeders named nearest first, the tolerance edge, a point under another frame, the feeder's own point, a status without
a counter or with a counter that is not a number; guided teach and the second press with the gantry not moved); the question asked when the
gantry is still on the predicted point (once, the whole sentence, declined sends nothing, accepted sends one teach with no coordinates in it,
the result line and the ✓≈ cell, legend and panel note, gone after a jog of 0.05 mm; a refused visit is not «sent», a lost answer is, «sent»
belongs to one feeder, and the card's own overwrite question comes first); guided teach and an unsaved settings value; the visit's question
as a whole sentence for a clean row, for a row with a trimmed and a stale point (every warning as a bullet, in the model's order) and for a
facing row that disagrees (for a feeder of either row); feeder numbers 0, 81, 2.5, text, `NaN`, a page that is loading or waiting, feeder 80
(extrapolated, sent to the micron) and, on a machine of 40, feeders 40 and 41; the pending sentences naming the move that is really pending;
the row's lines, the card with its signed differences, the title, tooltip and the cross-row sentence as whole strings; positions of another
source; the grid's scroll kept and the selected feeder brought into view (and a page where neither can be done); and the box's JSON error
with its position. The hooks into the feeders card are checked in the text (the check comes first in `fdhTeach`, before the card's question
and before the request).
Added in the second pass of the same review round (section 10 of the file; each was checked by a mutation run, below): every line of a visit as a whole
string typed in the test (the line while the gantry is on its way, the end line, the soft-limit refusal with each of the four limits in its own place,
the no-datum refusal, the timeout lines for a status that said moving, idle but away, or nothing about moving, the disarm line, the STOP line), the
value the visit returns for each (a timeout is `false`, never `true`), the kind of line (plain, green, warning, red) and whether the red toast is raised
for each refusal, the machine state the move command's answer carries being taken (and a refusal's, but not one without `armed` and not a non-state
answer), the ± of the question and of the panel for a row that is not exactly a line (the exact rows of the other tests print ±0.00 whatever the page
prints), the guided toggle's value, the green line after the last feeder, the configuration box rewritten as two-space-indented JSON after an apply and
a reset, and a row of ten drawn with ten columns. One wording was corrected on the way: a visit that ends because the machine is no longer armed said
«no status was read» though one was; it now says what the status said.
Mutation run of the review round: 54 one-line breakages of the page (a guard dropped, a tolerance loosened, a swapped X and Y, a toast removed, a return
value flipped, a label removed, a column cap removed and so on) against `test_feeder_bank.mjs` and `test_feeder_guide_page.mjs`: 53 failed at least one
test at once; the one that survived (the ± of the question zeroed: a row exactly on a line says ±0.00 either way) got a test with a noisy row and then failed.
Not covered: a real browser, the real server, the machine, and whether a pocket is where a line says.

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
