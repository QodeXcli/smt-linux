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
| `machine-state.json` | the server | `Save-MachineState`: at once at start-up, then at least every 30 s (the gantry block, the soft limits, the park position and the gantry calibration section) | yes: the loader reads it at start-up. **Tracked in the repository** (the copy there is the seed). A file it cannot read is kept once as `machine-state.json.unreadable-<12 hex>` and never written over (H2); **no history, no restore route**: see «Storage durability of the saved files (H2)» |
| `nozzle-calibration.json` | the server | `Write-CalibFile`: every `/api/calibration/*` write, and the History restore | no (each route reads it). **Tracked in the repository** (the copy there is the factory seed). Its versions are in `data-history/` (P3); a missing file with a copy beside it is refused, not seeded (H2) |
| `feeders.json` | the server | `/api/feeder/*` routes only | no (each route reads it; its start-up state is journalled) |
| `cycle.json` | the server | `/api/cycle/*` routes only | yes: its Z timing model is loaded, and `/api/cycle/z-timing/set` changes it live |
| `frame-checks.json` | the server | `POST /api/frame/check` only (P1, 2026-11-11) | no (each route reads it). A **measurement series** (the newest 200 reference checks), machine data, not configuration: see «The frame and the reference check» |
| `job.json`, `jobs/` | the server | the `/api/job/*` and `/api/jobs/*` routes only (P2, 2026-11-11) | yes, by the **page** (not the server): the page autoloads the working copy and the last-opened job. The **placement job**: components, assignments, the taught board origin and its frame: see «The placement job» |
| `data-history/` | the server | every writer of `feeders.json`, `cycle.json`, `nozzle-calibration.json`, `job.json` and a named job, **before** it replaces the file (P3, 2026-11-11) | no (the `/api/history/*` routes read it). The versions of the position files, **not a backup of the disk**: see «The history of the saved files» |

**The daily configuration archive** (`config-YYYYMMDD.zip`, the journal's `backup_now`) carries every file in this table: the fixed files by name (`CONFIG_FILES` in `journal_store.py`) and the two folders, `jobs/` and `data-history/`, file by file (`CONFIG_TREES`, H2, 2026-11-11). Two tests read this table, in both directions (a path in the table the archive does not carry, a position file the table or the archive has dropped, an archive entry nobody decided about): `scripts/test_config_archive_table.mjs` (reads the lists as text; it is in the runner) and `scripts/test_journal_store.py` (runs the backup; **run by hand**, see `docs/JOURNAL.md`). See «Storage durability of the saved files (H2)» below for what the archive is and is not.

The files are beside `machine-state.json`. **The first two rows are tracked in the repository** (the repository's copies are the seed the server starts from when there is no file); **the rest are gitignored** (`.gitignore`: `/feeders.json`, `/cycle.json`, `/frame-checks.json`, their
`.bak` copies and the `.<leaf>.<guid>.tmp` temporary copies; and, from P2, `/job.json`, `/job.json.bak`, `/.job.json.*.tmp`, `/job.json.unreadable-*` and `/jobs/`, see «The placement job»; and, from P3, `/data-history/`, see «The history of the saved files»; and, from H2, `/machine-state.json.unreadable-*` and `/machine-state.json.bak.unreadable-*`). All are machine data, and the copies on the machine are the ones that count: a `git pull` or a checkout that overwrites a tracked one is a loss like any other.

### How the files are read and written

- A file that is **there but unreadable**, or whose `version` is not `1`, or which is **missing while a `.bak` or a
  temporary copy of it is beside it**, is **refused and never replaced**. The refusal says so. This is the rule
  `Read-CalibFile` has always had. **From H2 (2026-11-11) «a copy beside it» also means a kept `<file>.unreadable-…` copy
  and a non-empty `data-history/<file>/`** (a version the history lists), and the refusal then says that **History → restore is the way
  back**: with the file and its `.bak` both gone the readers used to answer «missing, nothing beside it» and seed the defaults while every
  taught value sat in the history. A missing file with no copy beside it, no kept copy and no history reads as its defaults, as before. The
  restore itself is exempt (it has to be able to make the file again). ⚠ **Starting from nothing on purpose therefore means removing the file's
  `data-history/<file>/` folder (and any kept `<file>.unreadable-…` copy) together with the file**: the server cannot tell a person who wants an empty
  machine from a disk that lost a file, and it chooses not to write over the positions. `scripts/test_frame_identity.ps1`'s fixture reset does exactly that.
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
- **From P3 the file about to be replaced is copied into `data-history/` first**, and a copy that cannot be made **refuses the write** (`history_copy_failed`, nothing written): see «The history of the saved files». The check and the swap above are unchanged; history adds a step before them and removes none.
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

Since P1 (2026-11-11) a `datum_id` taken from the home switches is a **frame id** (`sh-` and ten hex digits, the same after every Reset with
the same homing setup), not a per-Reset random id; a mark's or a hand-pushed corner's is still one-off. Records written before P1 hold the old
random ids with `datum_source` `switch_home`: they are read as the same frame and called «unsigned» (see «The frame and the reference check»).
**No stored file is rewritten by P1**, and the strict schemas of `feeders.json`, `cycle.json` and the board points are not extended: a record
carries the two fields it always carried.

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
| `GET /api/cycle/data` | none | the cycle view: `cycle` (complete), `board` (points and surface), `feeders`, `datum_id`, `datum_source`, `datum_event_id`, `datum_stable` (P1), `z_timing_in_use`, `z_max_down_mm`, `z_pulses_per_mm`, `nozzle_count`, `park`, `load_problems` (`cycle`, `feeders` and, from H2, `machine_state` with `machine_state_kept`: the sentence the page's banner shows when `machine-state.json` could not be read, and whether its bytes were kept) | no |
| `GET /api/nozzle/tip-preview` | `nozzle` (1..nozzle_count) and EXACTLY ONE of `id` (1..80, a taught feeder) or `x` and `y` (mm, gantry frame) | **a preview, read only**: the gantry target that would put nozzle N's tip over feeder F's pocket or over the point, and the soft limits of that target. A soft-limit problem is reported as `soft_limit_problem`, not refused. The answer carries `tip_predicted: true`, `offset_measured` (false while the nozzle's offset is not marked calibrated, true for the reference nozzle), `offset_reference` (true for nozzle 1 in the `nozzle_1` frame with offset 0, 0, whose message then says it is the reference nozzle and its place rests on `top_link` alone, instead of "offset is not measured"), `datum_current` (false when the feeder was taught in another frame than the one in force, or no datum is set now; the answer then names `feeder_datum_id` and `datum_id`, and the message says the target may be off by the datum shift and why; a point has no datum to check and is current), and, for a feeder (P1), the shared verdict's fields `feeder_datum_source` (the source the pocket was taught under, or null), `datum_source` (the source in force), `frame_verdict` (`same_id`, `same_unsigned`, `other_frame_changed`, `other_event`, `other_source` or `no_datum`; empty for a point) and `frame_why` (the reason in words, English; empty when there is nothing to say), `motion: false` and `written: false`. It reads `feeders.json` and `nozzle-calibration.json` only: **it moves nothing, writes nothing, reads and sends nothing to the ZMC, and calls neither `Start-GantryMoveTo` nor `Sync-Hardware-State`**. A refusal is the answer itself (`ok: false`, `error`, `code`, `motion: false`, `written: false`); it is not sent through `Send-Refusal`, so it is neither journalled nor set as the last message. It is on the busy allowlist as a read, so it is answered during a run; the allowlist does not check the verb, so a POST to it is answered not found. The tip's place is the calibration's prediction, not a measurement on the machine | no |
| `GET /api/nozzle/coverage`, `POST /api/nozzle/coverage` | none (GET); a run plan as the JSON body (POST: the same JSON `/api/run/check` takes, at most 4 MiB; an empty body is the same as a GET) | **the nozzle coverage table, read only** (section «The nozzle coverage table»): for every fitted nozzle and every feeder 1..80 the gantry point G that puts the nozzle's tip over the taught pocket (`G = X - top_link - offset`, `Get-RunGantryPoint`, the run check's own function), the distance to the nearest soft limit and which limit it is, whether G is inside (inclusive), the owner's declared pairs, and the provenance of every number (the nozzle's offset: `reference` / `measured` / `factory`; `top_link`'s own source text; whether the pocket was taught under the datum now in force); with a plan (POST) also every part's pick at its feeder and place at its point. The answer carries `prediction: true`, `motion: false`, `written: false`. **It moves nothing, writes nothing, sends no datagram, asks the ZMC nothing, and does not run `Sync-Hardware-State`.** A refusal is the answer itself (`ok: false`, `error`, `code`, `motion: false`, `written: false`), sent with `Send-Json`, not `Send-Refusal` (not journalled, no last message); a throw is journalled as an exception. Codes: `coverage_unavailable`, `coverage_body`, `coverage_plan_invalid` (plus `why`), `coverage_failed`, `coverage_stopped`. **Not on the busy allowlist**, so during a run it is answered `run_busy`. Every position in it is the calibration's prediction, not a measurement on the machine | no |
| `GET /api/frame/checks` | none | **the reference checks, read only** (P1): the frame in force (`kind` `none` / `home_switch` / `one_off`, `datum_id`, `datum_event_id`, `datum_source`, `datum_stable`, `datum_at`, `signature`), the limits (`max_mm` 5, `keep` 200, `list` 20, `measured_min_resets` 5), the newest `list` checks newest first, and the summary (`checks`, `excluded` (listed but not pooled: a verdict other than `same_id`, or a datum that was not the home switches), `resets`, `min_resets`, `measured`, `dx`, `dy` as `{min, max, mean, std}` over **one value per distinct Reset** of the pooled checks, `worst_mm`). Always `shifts_nothing: true`. A file that cannot be read is `problem` and is not replaced. Sends nothing, asks the ZMC nothing, writes nothing. On the busy allowlist as a read | no |
| `POST /api/frame/check` | `feeder` (1..80) | **the reference check**: reads the gantry counter (as a teach does) and records the counter now less the feeder's taught point, `dx`, `dy`, `r`, with the frame and Reset it was made in. Needs what a teach needs (armed, the gantry live, a datum, axes idle, no off-target move) and a datum **from the home switches**. Writes `frame-checks.json` and a `frame.check` journal event, **and nothing else: it moves nothing and shifts, re-bases or corrects no taught point**. **The answer** is the `GET /api/frame/checks` view plus `success: true`, `message` (English) and `check` (the record just written; this route's answer is that view, NOT the cycle view the other writing routes answer). Refusals below | yes |
| `POST /api/feeder/teach` | `id` (1..80) | records the feeder's position from the gantry now. H1 (2026-11-12): the answer carries `frame_stable` (true only for a datum from the home switches with a stable `sh-` id) and, when it is false, `frame_note` (an English WARNING sentence); nothing is refused for it | yes |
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

The coverage route's refusals (`GET` and `POST /api/nozzle/coverage`) are answered with `Send-Json` like the preview's and carry `motion: false` and `written: false`: `coverage_unavailable`, `coverage_body`, `coverage_plan_invalid`, `coverage_failed`, `coverage_stopped`, each with Persian in `REFUSAL_CODE_FA`; while a run is running or pausing the route answers `run_busy` (it is not on the busy allowlist; a PAUSED run is served, `Test-RunBusy` gates only those two states).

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
| `feeder_not_taught` | feeder depth, feeder visit, **frame check, tip preview, nozzle go-feeder** (H1, 2026-11-12) | the feeder has no taught position. **One rule** (`Test-FeederTaught`, `webui-server.ps1`): `x_mm` AND `y_mm` both finite numbers; `xy_source` is not part of it. The answer carries `missing` (`x`, `y` or `both`: which half is not there) and its text names it («has a taught X but no taught Y, so it is not taught (half a position is never used)»), and the page says it in Persian («فقط X دارد و Y ندارد…»). The same rule is read by the run check (`feeder_not_taught`), the coverage table (`blank = feeder_not_taught`) and `Test-HistoryTaughtXy`, and by the page's `fdhTaught` (`fdhTaughtMissing`, held equal by `scripts/fixtures/feeder_taught_cases.json`); the page checks it before it asks for a visit, so no request is sent for a half record |
| `nozzle_cannot_reach_feeder` | nozzle go-feeder | the owner declared that this nozzle cannot physically reach this feeder (`Get-DeclaredReach`, 2026-10-28). A planning refusal, not a safety function: it is enforced only in this software. The run check raises the same code for a plan (`docs/CYCLE.md`). The tip preview (a read) and `/api/nozzle/go-tip` with a pocket's own x and y are not judged by pair |
| `calibration_unreadable` | feeder depth, board-touch, tip | nozzle-calibration.json is unreadable and is not replaced |
| `calibration_missing` | feeder depth, board-touch, tip preview | there is no nozzle-calibration.json yet |
| `calibration_missing_copy` | the tip preview, and the five `/api/calibration/*` write routes (H2: the code travels with their refusal, so the page says it in Persian; the other readers of the file, e.g. the bottom-camera focus of a tip delta, still answer `calibration_unreadable` with the same sentence) | there is no nozzle-calibration.json, but a `.bak` or a temporary copy of it is beside it, **or a kept `nozzle-calibration.json.unreadable-…` copy, or a version in `data-history/nozzle-calibration.json/`** (H2). Not seeded, not replaced: copy a `.bak` back by hand, or use **History → restore**. The History card's versions are the file as it was *before* each write, so the last save may not be among them: check the last taught or measured values after a restore |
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

The reference check's refusals (P1, `POST /api/frame/check`) begin `Cycle data refused: ` like the others and record nothing: `frame_check_not_home_switch` (the datum in force is a mark or a hand-pushed corner),
`frame_check_other_frame` (the feeder was taught in another frame than the one in force: the number would be the change of frame), `frame_check_unsigned` (the feeder was taught under a legacy random id: the pages call that the same frame, but nothing shows the homing setup was the same when it was taught, so a check against it would mix a possible change of setup into the repeatability of a Reset; teach it again, Reset, check), `frame_check_not_centred` (the counter reads exactly the place the last commanded move ended: it holds what the gantry was told, not where the camera is centred, and would be recorded as a perfect 0.000; a jog since, or a new datum, lifts it), `frame_check_no_taught_time`, `frame_check_no_datum_time`, `frame_check_same_reset` (the
feeder was taught at or after the datum in force was taken, so no Reset lies between), `frame_check_too_far` (more than 5 mm from the taught point: not a repeatability figure; the refusal states the figures and nothing is
recorded), `frame_checks_file` (frame-checks.json is unreadable: refused, never replaced) and `frame_checks_write`; the gates of a teach (`feeder_id`, `feeder_not_taught`, `feeders_file`, the ARM, datum and motion-busy gates) and
`readback_refused` as everywhere. The calibration save's refusal `nozzle_measured_to_seed` (see «Which nozzle the factory seed may overwrite») is a `Send-Refusal` of the calibration route, not of the cycle data. Each has a Persian sentence in `REFUSAL_CODE_FA` (`webui/index.html`).

## Journal

- Every writing route records `config.changed` with its `what` (`feeder_position`, `feeder_pick_depth`,
  `feeder_settings`, `board_touch`, `board_clear`, `tip`, `package_thickness`, `reject_station`, `reject_drop_depth`,
  `z_timing_model`, `cycle_settings`), its `section` and `file`.
- Teaching also records `feeder.taught` (the feeder, its position, `datum_id`, `datum_source` and, from H1 (2026-11-12), `frame_stable`).
- `datum.set` (every Set-Datum) now carries `id` (the frame), `event_id` (this call), `stable` and `signature` (the text the home-switch id was hashed from, or null). `frame.check` (P1) records a reference check: the feeder, `dx_mm`, `dy_mm`, `r_mm`, the frame and Reset ids, `frame_verdict`, and the Reset count and `measured` at that point (`journal_store.py` carries the kind).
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
| one feeder (selected) | its place and its source and datum, its depth (commanded, for the reference nozzle, with the nozzle and tip delta it was taken with), the six settings with the source of each | «ثبت جای فیدر» `POST /api/feeder/teach?id=`; «ثبت عمق برداشت» `POST /api/feeder/depth?id=&nozzle=` (the working nozzle); «ذخیرهٔ تنظیم‌های فیدر» `POST /api/feeder/set?id=` with only the fields that changed; «برو ببین» `POST /api/feeder/visit?id=` (asks first when the record was made in another frame than the one in force: the shared verdict, so a Reset from the home switches with the same setup asks nothing) |
| nozzle and Z step | the working nozzle, the Z step (1, 0.1 or 0.05 mm), the commanded height of that nozzle, the last gantry counter | ▲ ▼ through the Heads tab's `jogNozZ` (`/api/head/z`), ▲▲ through `nozToTop` (`/api/head/z-to`) |
| board surface | the touch points, the verdict of `board.surface` (none yet / too few / collinear / built from n points), points left out for a missing tip, points under another datum | «ثبت نقطهٔ سطح برد» `POST /api/cycle/board-touch?nozzle=[&job=]`; «پاک کردن همهٔ نقطه‌ها» `POST /api/cycle/board-clear` (asks first) |
| tips | per nozzle its delta and source; the reference nozzle as zero by definition | «از فوکوس دوربین پایین» / «از لمس برد» `POST /api/cycle/tip?nozzle=&source=` (asks before replacing a tip) |
| packages | the five thicknesses with «اسمی» until measured | «ثبت اندازهٔ من» `POST /api/cycle/package?pkg=&mm=` |
| reject bin | the place, the drop depth | «ثبت محل دورریز» `POST /api/cycle/reject/set-here`; «ثبت عمق رها کردن» `POST /api/cycle/reject/drop-depth?mm=` |
| Z timing model | assumed or measured (the operator's), the two figures | «ثبت عددهای اندازه‌گیری‌شده» `POST /api/cycle/z-timing/set?base_ms=&ms_per_mm=` (asks first, showing the figures in use beside the new ones and calling out a figure that is lower: nozzles then count as up sooner and the gantry-travel and Z-down gates open sooner) |
| heights and pauses | hover, press, bite, the two dwells, the blow time, the console pause | «ذخیرهٔ ارتفاع‌ها و مکث‌ها» `POST /api/cycle/set?` with only the settings that changed. Blow cannot be switched on from the card |
| frame (P1) | the frame in force («مرجع: سوئیچ‌خانه (پایدار)») with the sentence that Home's repeatability is NOT MEASURED until the server says it is (and, when the series was not read or its file is unreadable, that it is UNKNOWN how many Resets were checked, never «none»), the newest checks and the per-Reset figures | «ثبت انحراف مرجع بعد از ریست» `POST /api/frame/check?feeder=` for the selected feeder (asks first; it needs the camera centred by hand, also after «برو ببین»); «خواندن فهرست بررسی‌ها» `GET /api/frame/checks` |

- **Reads.** `GET /api/cycle/data` once when the tab opens, on «خواندن دوباره از سرور», and after a write whose outcome is
  unclear (below); with it, `GET /api/frame/checks` when the tab opens and on its own button (P1; no timer); a write that succeeds answers with the view, so it needs no read. No read at boot and no timer of the card's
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
  a Reset from the home switches gives the same frame id as long as the homing setup is the same (P1), so after a Reset with the tab open the chips
  do **not** move; they move when the frame changes (another setup, or a mark or a hand-pushed corner taken), with no request. The comparison is the
  shared verdict (`datumFrameVerdict`, the DFR block; the server's `Get-DatumFrameVerdict`): a record made before P1 under a random id from the home
  switches is the same frame and carries the chip «مرجع Home بدون امضا»; with `datum_set` false the card asks nothing, because the server refuses the move.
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
  ⚠ **This is the guide's FIT rule, and it is narrower than the server's «taught» (H1, 2026-11-12; «One rule for «taught»», below).** The server's one rule
  (`Test-FeederTaught`) asks only for two finite numbers and ignores `xy_source`: a record with both numbers and a migrated, hand-typed or empty source **is taught**
  to the visit, the run check, the coverage table and the depth, and is simply not a point of the fit. The two answer different questions («is there a position to go to» and
  «was it looked at by a person») and are not meant to agree.
- **Frames.** A point taught under another datum than the one in force may sit elsewhere on the machine. The model uses the one comparison the card
  and the server share since P1 (`datumFrameVerdict`, `Get-DatumFrameVerdict`; «The frame and the reference check»): a point is in the **frame in force** when
  its datum id equals the id in force, or when it is a legacy home-switch record (a random id, source `switch_home`, taught before the stable id; called
  «unsigned»). A point in another frame is **stale**: it is shown as such, it is **not mixed into the fit**, and
  the groups are reported (datum ids, sources, feeders). Legacy ids merged into the frame in force are listed in a warning (`mixed_ids`), never merged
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

## The nozzle coverage table (S3, 2026-11-11)

The owner (2026-11-11): the machine continues on its own system; the head board is out for repair, so there is no Z, no rotation, no vacuum and no top-camera lamp for now, and what is
missing is that every nozzle must *know where every feeder is and where on the board it must place*. S3 is the **table that lets him SEE it**: for every fitted nozzle and every feeder,
where the gantry would have to stand for that nozzle's **tip** to be over the feeder's taught pocket; the same for every part of the loaded job (the pick at its feeder, the place at its
point); how far each of those is from the nearest soft limit and which limit that is; which pairs the owner declared unreachable; and what each number rests on. Everything is built and
tested offline, against fixtures and a simulator. **Nothing here was run against the machine.**

⚠ **Every position in it is a PREDICTION**: arithmetic from `nozzle-calibration.json` and from pockets taught by eye with the top camera. «Inside the soft limits» is not «safe» and not
«the nozzle will land there». It measures nothing, it is not a safety function, and the soft limits it reports live only in this host. The page says «پیش‌بینی» wherever it shows a tip position.

### Where it is, and that it is one implementation

- **Server**: `cycle.ps1`, above the `# === RUN EXECUTOR BEGIN` marker (the half that reads and computes, which `scripts/test_run_plan.ps1` holds to a forbidden-command list), `Get-NozzleCoverage`
  (pure: it reads the facts it is handed), `Get-NozzleCoverageFor` (the route's function: a STOP check, `Get-CoverageFacts`, the plan's shape, the table), `Get-CoverageLeg`, `Get-CoverageMargin`,
  `Get-CoverageAgreement`, `Get-CoverageOrder`, `Get-CoverageCodes` (every code the answer can carry), `Get-CoverageLimits` (`max_job_rows` 2000), `Limit-CoverageText`, `New-CoverageStoppedAnswer`;
  and `webui-server.ps1`, the route.
- **One gantry arithmetic.** A leg of the table is `Get-RunGantryPoint` (`G = X - top_link - offset`, rounded to the micron) and `Test-RunInLimits` (inclusive), the functions the run check
  (`Test-RunPlanAgainst`) calls. The table has no subtraction of its own (a test reads the function's text and fails on one, and another changes `Get-RunGantryPoint` and watches the table change).
  The tip's place relative to the gantry counter is `0 - Get-RunGantryPoint(0, 0)`, so it too has no arithmetic of its own.
- **One reading of the calibration.** `Get-RunCalibrationView` (new, `cycle.ps1`) turns what `Read-CalibFile` returned into the form both callers read: the problem and its reason, the frame, `top_link`, and
  per nozzle its offset, `reference`, `measured` and `calibrated`. `Test-RunPlanAgainst` was changed to read it (its refusals, their codes and their order are unchanged; its tests pass as before), and
  `Get-NozzleCoverage` reads the same, so the run check and the table cannot drift apart: one reading of the file, two callers.
- **One plan format.** A job is sent as the run plan `/api/run/check` takes (the page's `buildRunPlan`, `Test-RunPlanShape` on the server). A plan never carries a gantry position (a plan with a gantry
  field is refused by the same shape check); the server works every G out. The page fixture `scripts/fixtures/run_plan_page.json` is accepted as it is.
- **One declared list and one datum rule.** `Find-RunDeclaredReach` over `Get-DeclaredReach` (nozzle 8 on feeders 1-6 and 41-46, nozzle 1 on 34-40 and 74-80) and `Test-RunOtherDatum` (the `other` of the shared `Get-DatumFrameVerdict`: a pocket
  taught under another frame than the one in force is old; a legacy home-switch record is the same frame, «unsigned»; no datum in force compares nothing).

### What it reads, what it writes, what it moves

- **Reads** `nozzle-calibration.json` and `feeders.json` through the server's own readers, and the soft limits, the datum in force and the nozzle count from the server's own variables.
- **Writes nothing, sends nothing, moves nothing.** No datagram to either board, no ZMC command and no ZMC counter read, no `Sync-Hardware-State`, no file, no journal row except a throw
  (`Write-JournalException`, the one journal call in the route). The test fails if the route's or the functions' text names a sender, a mover, a stop, a writer, `Send-Refusal` or a sleep.
- **Not on the busy allowlist.** `Get-RunBusyRefusal` is default-deny, and a large plan's table would hold the server's one thread (the tick, the step boundary, the STOP) for longer than a run should be
  held for a screen: while a run is **running or pausing** the route answers `run_busy` (a **paused** run is served: `Test-RunBusy` gates only `running` and `pausing`), and the card says so in its own words (nothing
  needs stopping; the table is just not served meanwhile; the generic `run_busy` text tells the person to pause or press STOP, which is wrong for a screen). The page also does not ask on its own while the server's
  run is live (`prdRunLive`), because a refusal is a journal row. (The tip preview, which is a single leg, *is* allowlisted.)
- **`$script:busyWhat`** names the work (`reading the nozzle coverage table (nothing moves)`) while it runs and is restored in a `finally`, a throw included.
- **A STOP is served at the next poll** (`Test-RunPlanStopPoll`: before anything is read, while the plan's shape is read, and **exactly once for every `poll_every` (50) parts of the job**: at the 50th, the 100th, the
  150th and not before, a test counts them): the table is not sent and the answer is `coverage_stopped`. ⚠ `Test-StopRequested` answers any *other* request that is waiting at a poll point `Busy:` and journals a
  refusal for it; it does not queue it. A job table's POST is therefore long work during which a request from the page (a jog, a teach) is refused and journalled: **the page never sends the job on its own**
  (opening the tab reads the table, a GET, and only the person's press of «جدول کار بارگذاری‌شده» sends the plan). Time, measured once under `pwsh` 7 in the test: a job of 2300 parts took 3.4 to 3.7 s (a plan may hold 5000 parts); Windows PowerShell 5.1 is **not** measured and is likely slower, so a 5000-part
  plan may hold the server's thread for tens of seconds there (open point).

### The answer

`kind: 'nozzle_coverage'`, `ok`, `stopped`, `invalid`, `why`, `prediction: true`, `motion: false`, `written: false`, then

| field | what it holds |
|---|---|
| `limits`, `datum` | the soft limits (`x_min`, `x_max`, `y_min`, `y_max`) and the datum in force (`id`, `source`, `set`) |
| `calibration` | `problem` (`''`, `calib_unreadable` or `calib_frame`), `why`, `missing`, `frame`, `top_link_missing`, `top_link` (`x_mm`, `y_mm`, `source`, `source_kind`: `imprint` when the file's own source text starts with `imprint`, `text` for any other text, `none` for no text) |
| `feeders_problem`, `declared_reach`, `feeder_count`, `fitted` | the feeders file's reader's words (`''` when read), the owner's declared list, 80, the fitted nozzle numbers |
| `nozzles` | one per fitted nozzle: `offset_x_mm`, `offset_y_mm`, **`offset_state`** (`reference`, `measured`, `factory`, `missing`, `unavailable`), the file's own `offset_source` text, `calibrated`, `tip_dx_mm` / `tip_dy_mm` (the **predicted** tip less the gantry counter, `top_link + offset`), `blank` |
| `feeders` | one per feeder 1..80: `taught`, **`enabled`** (the feeder's own switch in `feeders.json`, the run check's `[bool]` reading; a feeder with no record is on; `null` when the file was not read; **shown, not applied**: see the job section), the taught point, `xy_source`, `datum_id`, `datum_source`, `taught_old_datum`, `datum_state` (`current`, `old`, `no_datum`) |
| `cells` | one per feeder per fitted nozzle, in a fixed order (feeder 1 to 80, nozzle within): `state` (`ok`, `out`, `declared`, `blank`), `blank`, `declared`, `agreement`, `gx`, `gy`, `margin_mm`, `margin_edge`, `in_limits`, `violations` |
| `per_nozzle`, `counts` | per nozzle `ok`, `out`, `declared`, `not_taught`, `no_data`, `total`, the smallest margin with its feeder and its limit; the same totals |
| `order` | the nozzle-order block (below) |
| `job` | `null` for a GET; for a POST: `parts`, `rows_shown`, `rows_truncated`, `counts` (`ok`, `out`, `declared`, `blank`), `per_nozzle`, and `rows` |

**Cells.** `margin_mm` is the distance from G to the nearest soft limit: positive inside, **0 on a limit (a limit itself is inside, as `Test-RunInLimits` has it, and never `-0`)**, negative outside by how far
G is past the limit it is furthest beyond; `margin_edge` names that limit, the first in the order `x_min`, `x_max`, `y_min`, `y_max` when two are equally near. G is rounded to the micron **before**
it is compared. `violations` lists the limits G is past (empty exactly when `in_limits`; always a JSON list, also with one element or none).

**A cell is `declared` whenever the owner declared the pair unreachable**, whatever the arithmetic says, taught or not, with or without a readable calibration (his word wins, as in the run check); its
numbers are still given when they can be worked out, and `agreement` says how the arithmetic stands against his word: `agrees` (G falls past the very end of the X travel the declaration describes: side
`min` is the low-X end), `other` (outside the limits, but not at that end: the pocket or a limit is suspect), `disagrees` (inside the limits, which contradicts him: `top_link`, the offset, the pocket or a limit is
wrong, or there is an obstacle the limits do not know) or `unknown` (no G could be worked out). Otherwise a cell is `blank` when no G can be worked out, `ok` when G is inside, `out` when it is not.

**Why a cell is blank** (`blank`, the first of these that applies): `calib_missing` (no `nozzle-calibration.json`), `calib_unreadable` (it cannot be read; the reader's words are in `calibration.why`),
`calib_frame` (the offsets are still in the old top-camera frame), `top_link_missing` (no usable `top_link`), `feeders_unreadable` (`feeders.json` cannot be read; then no feeder is called taught or untaught and
`counts.feeders_untaught` is `null` rather than 80), `offset_missing` (no usable offset for that nozzle), `feeder_not_taught` (no pocket: absent from the file, or one coordinate missing). A part adds
`bottom_side_part` (the machine places the top side only) and `nozzle_not_fitted`. ⚠ **The order is not the same for a part's pick leg** (pinned by a test, as built): the calibration problems first, then the
nozzle's own `offset_missing` (on both legs: the place leg needs only the offset), and only then `feeders_unreadable` and `feeder_not_taught` on the pick leg. So a part whose nozzle has no offset says `offset_missing`
on both legs even when `feeders.json` cannot be read, and a part with an offset has its place leg and a pick leg that says `feeders_unreadable`; a *cell* checks the feeders file before the offset. `Get-CoverageCodes` lists every code the answer can carry, and a test makes each one by a fixture.

### Provenance: what «measured» means

- **`reference`**: nozzle 1 in the `nozzle_1` frame with offset 0, 0 (`Test-NozzleXyReference`): by definition, neither measured nor unmeasured (the S1 rule). A hand-edited nozzle 1 offset that is not 0, 0 is **not** the reference.
- **`measured`**: the calibration file's own **`calibrated`** flag for that nozzle, nothing more. It is the flag the tip preview and the run check read (`$nz.calibrated -eq $true`), and it also stands for the bottom-camera
  focus having been measured. ⚠ PowerShell's `-eq $true` also accepts the *text* `true` (and the number 1) in a hand-edited file; the table keeps the server's one rule and does not invent a stricter one.
- **`factory`**: not calibrated: the maker's seed, never measured on this machine.
- **`missing`** (the file has no usable offset for the nozzle) and **`unavailable`** (the calibration could not be read at all).
- **`top_link` has no measured flag.** Its provenance is the free text of its `source` («imprint, top camera ...», `source_kind` `imprint`; any other text is `text`; none is `none`). It is the one number every
  nozzle's place on the board rests on, and nothing vouches for it.
- **The datum**: `taught_old_datum` and `datum_state` use the run check's own rule. A pocket taught under another datum may have moved; its cell is still computed and is marked, never hidden.

### The nozzle-order block (display only)

For one gantry point, nozzle n's tip stands at `G + top_link + offset_n`, so along X the order of the tips is the order of `top_link.x + offset_x`. `order` gives each nozzle's predicted tip, the gaps between neighbours,
the direction (`ascending`, `descending`, `mixed` with its `crossings`, `single`, `unknown`), the nozzles with no tip (`unplaced`), and whether the owner's declared reach agrees with it (the nozzle that cannot reach the
low-X end should have its tip at a higher X than the one that cannot reach the high-X end). `state` is `ok` when ascending and not disagreeing with the declaration, `check` otherwise, `unknown` with fewer than two tips.
**It is shown and gates nothing**: no cell, no plan and no run is refused or changed by it.

### The job

A POST carries the run plan. Every part has a **pick leg** (G for its feeder's pocket) and a **place leg** (G for its point), each with its own margin, edge and in-limits, and a state: `declared` (the owner's pair),
else `out` (either leg is outside), else `blank` (either leg cannot be worked out, with the reason on that leg), else `ok`. A bottom-side part is blank and is not looked up in the declared list. Every row also carries `pick_datum` (the pick feeder's `datum_state`, `''` for a feeder with no record) and its plan `board_k` (from 0; the page shows the
board from 1 and exports both). ⚠ **A job row has no `enabled`**: a part from a feeder switched off in `feeders.json` has its numbers as usual and the run check is what refuses it (`feeder_disabled`); the feeder's row
of the table does say `enabled: false`, and the page badges it. Counts and the
per-nozzle summary cover **every** part; the **rows listed are the first 2000** (`Get-CoverageLimits.max_job_rows`, so that the answer and the tick are bounded) and `rows_truncated` says when that cut some. The page draws
300 rows and says so; its exports carry every row the server sent. A row's `ref` is carried as the plan wrote it (control characters replaced, 64 characters).

### The page: the card «پوشش نازل × فیدر»

In the feeders tab, between the reach card and the feeders-and-heights card; the `// === COV BEGIN ===` ... `// === COV END ===` block of `webui/index.html` (every name `cov` / `COV`). **The page recomputes nothing**: it
draws what the server answered (a test fails if the block names the REACH block's arithmetic or subtracts a calibration number), so there is one gantry arithmetic, on the server.

- **Reads**: «خواندن جدول فیدرها از سرور» is a GET; «جدول کار بارگذاری‌شده (هر قطعه)» is a POST of `buildRunPlan({ mode: 'air', batch: 1, coverage: true })`. The `coverage` option leaves out **one** refusal of the
  plan's builder (the declared pairs, which this card *shows* as ⛔ instead of stopping at): every other problem of the job still stops the plan and nothing is sent. Both go through `serverFetch` (so STOP aborts them),
  one in flight at a time (a second press is refused with a sentence, not queued); no timer, no poll. **Opening the tab draws what is held and reads the TABLE again (a GET): it never re-sends the job** (see the STOP
  bullet above), and while the server's run is running or pausing it asks nothing and says why. An explicit press still asks.
- **The matrix**: 8 nozzles × 80 feeders as 640 buttons, **colour and text** (`cov-ok` ✓ and the margin in mm, `cov-out` ✗ and the negative margin, `cov-declared` ⛔, `cov-blank` — for a pocket not taught or ؟ for another reason,
  the reason in the cell's title). A feeder not taught is badged, a pocket taught under another datum is badged ⚠, a feeder switched off in `feeders.json` is badged «غیرفعال» (its cells are unchanged: the table shows the switch, the run check applies it).
  A margin is written to one decimal, **except** that one the rounding would turn into zero keeps its sign and three decimals (a point a micron outside a limit is «✗ -۰٫۰۰۱», never the «۰» of a point exactly on it). Click a cell: its numbers (the pocket and how it was taught, `top_link` and its source, the offset and
  its provenance, G, the predicted tip, the margin and which limit, the declared pair and how the arithmetic stands against it).
- **The per-nozzle summary** (reachable / out of limits / declared-unreachable / not taught / no data, with the smallest margin), the **provenance chips** per nozzle (reference, measured, factory), for `top_link`
  and for the datum (green only when feeders were taught, the file was read, and every taught pocket was compared and is current under a datum in force; with no datum, no feeders file or no taught feeder nothing was
  compared and the chip says so), the **order block** (it earns its ✓ only from offsets somebody measured or from the reference nozzle: while a factory seed is in the row the lines carry a bullet and a ⚠ line says the order
  proves nothing), record and datum sources in Persian (a source the page has no Persian for is shown as it is, never hidden), and the **job** (a per-nozzle summary and a table of the parts with a filter: all / problems / out / declared / blank).
- **Stale is not shown, not exported.** The job part remembers the job text and the fiducial read it was made for, **and a fingerprint of what its numbers rest on** (the limits, the datum, the calibration, the declared pairs,
  the nozzles with their offsets and provenance, the feeders with their pockets, switches and datum). When the job or the fiducial read changes, or a later read of the table finds any of those different, the card says
  which of the two it was (two texts), draws no row and exports none; the table itself is exported as read. A fingerprint is not a diff: a later read that differs only in a count leaves the job current.
- **Exports** (generated in the page from what the server answered; nothing is sent): a CSV of the 640 cells, a CSV of the parts, and a JSON of the same rows. The CSV has a BOM and CRLF, **digits are ASCII with a point and at
  most six decimals**, a text that a spreadsheet would read as a formula (it starts with `=`, `+`, `-`, `@`, a tab or CR) gets a leading apostrophe, a field with a comma, a quote or a line break is quoted. The JSON keeps
  every name as the server sent it and says `prediction: true`, `read_at` (the table) and `job_read_at` (the job part, which a later table read does not move). CSV and JSON hold the same rows, column for column (`COV_CELL_COLS`, `COV_JOB_COLS`:
  the cells gain `feeder_enabled` and `feeder_xy_source`, the parts `board` (from 1) beside `board_k` (the plan's own, from 0)).
- **Refusals** are shown in Persian under their codes (`coverage_*` and `run_busy` in `REFUSAL_CODE_FA`; `run_busy` with the card's own text, as a warning); a lost, garbled, aborted or foreign answer keeps what was read before and says it may be stale; a body that
  says it moved or wrote something, or is not a prediction, is not taken for the table.

### What it does **not** do

- It measures nothing and does not check the gantry counter's scale. Where a tip really lands is what a person sees through the camera. «✓» means «inside the soft limits of this arithmetic», not safe, not clear of the
  feeder, not reachable by the nozzle's mechanics.
- It does not make any nozzle's offset measured and does not change `calibrated`, `top_link` or any file.
- The soft limits it reports are enforced by nothing but this host (no controller, no drive limit); the table only reports them.
- The declared pairs are the owner's word and the only mechanical knowledge it has; every other obstacle (a feeder body, the rail, a clamp) is unknown to it.
- It does not read the ZMC or the board, so it does not know where the gantry is, whether it is homed, or whether the datum in force is the one the pockets were taught under except by the id the server holds.
- It adds no gate: no run, no move, no plan is refused or changed because of a cell.
- Not verified: Windows PowerShell 5.1, a real browser (the downloads), and anything on the machine.

### Decisions and assumptions taken for hamed (S3)

1. **Not on the busy allowlist** (a run is a reason to keep the server's one thread for the run), so it is refused while a run is running or pausing and served while it is paused. Say if he wants it readable during a run; it would need a bound on the plan size and the poll.
2. **«measured» is the file's `calibrated` flag**, as everywhere else in the server (including its acceptance of the text `true`). Tightening that to a real boolean would change the tip preview and the run check too.
3. **Rows: 2000 listed by the server, 300 drawn**, counts for all. A plan may hold 5000 parts.
4. **The order block is display only.** It does not gate; he can decide whether a mixed order should.
5. **A declared pair is shown, not refused, on this card** (the run check and the planner still refuse it); the page's builder has one option for this and no other refusal is skipped.
6. **Page / server parity** assumes the page's `buildRunPlan` and the server's `Test-RunPlanShape` agree on the format, as `scripts/test_run_plan.ps1` and `scripts/test_run_page.mjs` pin with one shared fixture.
7. **A feeder's `enabled` is shown, not applied.** The table says where a nozzle would stand; whether the run check would let that feeder be used is the run check's (`feeder_disabled`). A job row has no `enabled` (open point: say if he wants a part from a switched-off feeder to be marked in the job table).
8. **Boards are counted from 1 on the screen** and from 0 in `board_k` of the plan, and the export has both columns.
9. **The tab never re-sends the job.** A job table is long work on the server's one thread and a request that lands meanwhile is answered `Busy:` and journalled; the job is read only when he presses its button, and a stale one is hidden, not refreshed.

## The frame and the reference check (P1, 2026-11-11: «saved positions stay saved»)

**What was wrong.** Every `Set-Datum`, a Reset included, made a new random `datum_id`, and most of what compared ids compared them for equality alone. So after every Reset and every server restart the Feeders card's chips,
the tip preview, the board surface's `datum_mismatch`, `fiducial_old_datum` and the feeder guide read the 80 taught pockets, the reject station and the board touches as «taught under another datum», a warning that fires
daily and is read by nobody. (Two places already took two `switch_home` datums for one frame whatever their ids: the run check and the visit's question, by the source alone; that source-only rule is what the shared comparison replaces.) The owner's rule
(2026-11-11) is that a saved position stays saved. **What is true:** a Reset from the home switches does not land on the same *pulse* (nobody has measured how closely it does: **the homing repeatability is NOT MEASURED**), but it lands in the same *frame*, because the
same switch edges name the same corner. P1 makes the two things separate and measurable. It changes nothing in the machine, moves nothing, and was **not run on it**.

### Two ids

| id | answers | new when | where it is |
|---|---|---|---|
| `datum_id` | WHICH FRAME the counters are in: what a stored point is compared with | `switch_home`: when the homing setup changes (below). `mark`, `corner_manual`: at every call (a one-off id, 12 hex) | `machineState` (so `/api/status` and `/api/cycle/data` carry it), stored with every taught point, the `datum.set` journal event |
| `datum_event_id` | WHICH Set-Datum CALL made the counters | every call, a Reset included | `machineState`, `/api/cycle/data`, the `datum.set` and `frame.check` events, a run's start, a vision session. **Memory only**: not stored with any point |

`machineState` also carries `datum_stable` (true only for a home-switch id) and `datum_at` (UTC, when the datum was taken). `/api/status` answers the machine state itself, so
the page has all four. A `switch_home` `datum_id` is `sh-` and the first ten hex digits of the SHA-256 of the **signature** text
`v=2;x_sensor_in=..;y_sensor_in=..;x_sensor_level=..;y_sensor_level=..;x_home_dir=..;y_home_dir=..;x_home_gap_mm=..;y_home_gap_mm=..;x_stroke_mm=..;y_stroke_mm=..;x_sign=..;x_pulses_per_mm=..;y_pulses_per_mm=..;x_stop_from_home_mm=..;y_stop_from_home_mm=..;creep_speed=..`
(`Get-HomeFrameSignature`, invariant culture, round-trip numbers; `New-DatumIdentity`). The signature holds what places the counter's origin in the homing cycle and what the owner named: which input each switch is on, **the raw level each reads while triggered** (`x_home_active_level`, `y1_home_active_level`: the home search compares the input with it to tell which edge of the switch it is on, so a flipped level lands the origin on the other edge; added by the P1 review round, which is why the text starts `v=2`), which end each is at, each gap, each stroke, `x_sign`, the pulses per mm, **the stop position after homing** and the creep speed (the edge is
found while creeping). Sixteen inputs. Change any one and the id changes, so **every point taught under the old setup reads as another frame**. A signature that gains or loses a field is a new version: every id changes, on purpose (a `v=1` id, if one was ever stored, reads as another frame: the safe direction).

**The stop position after homing (`homing.x_stop_from_home_mm`, `y_stop_from_home_mm`) is in the signature because the owner's rule for this change is that a changed stop position MUST make the taught points stale.** ⚠ Read honestly, the homing code does not say it moves them:
the counters are named at the sensor's corner (Reset, step 4) before the gantry goes out to the stop position (step 5), so on that reading the stop position only decides where the gantry waits. It is kept in on purpose: a stale flag raised for a figure that did not move
the frame costs one re-teach, and a flag not raised for one that did would leave a mis-placed part with nothing said. **Nobody has measured which it is**, and **the evidence in the homing code says it probably does not shift the frame**: it is in the signature by the owner's rule alone, deliberately, so the id can change (and every taught point refuse as «another frame») after an edit that moved nothing. The page says so beside the changed-setup reason (`DFR_STOP_NOTE_FA`, and the same sentence in the run plan's `RPL_STALE_FA`), because the page cannot tell which input changed. If the owner decides it is not a frame input, it is two lines in `Get-HomeFrameSignature`, one test and a new signature version.
The soft limits and the park position are not inputs. **What the signature cannot see**: a switch moved, a flag bent, a belt that slipped, a counter that lost pulses. The reference check measures the sum of those after a Reset.

### The one comparison

`Get-DatumFrameVerdict(recId, recSource, nowId, nowSource)` (server) and `datumFrameVerdict(...)` (page, the DFR block) are the same function twice, and **every place that used to compare two
datum ids asks it**: the feeders card (chips, the visit's question, the reject station), «برو ببین» and the tip moves' answers, the feeder guide (FBK) and its reach check, the board surface
(`datum_mismatch`), `Get-PlaceDepth`, the run check (`Test-RunOtherDatum`, `fiducial_old_datum`, `taught_old_datum`), the coverage table and the tip preview (`datum_current`). A test fails if the
two disagree on a case: `scripts/fixtures/datum_frame_cases.json` (34 cases) is read by `scripts/test_frame_identity.ps1` and `scripts/test_frame_page.mjs`, each running its own implementation.
null and the empty text are the same thing. The verdicts (`how`):

| `how` | meaning | `same` | `other` |
|---|---|---|---|
| `no_datum` | no datum in force: nothing to compare with | no | no |
| `same_id` | the ids are equal (a record with no source is judged by its id alone) | yes | no |
| `same_unsigned` | both are home-switch frames and the record's id is **not** a stable one: taught before home-switch datums had a stable id (a random id with source `switch_home`). Taken as the same frame, and **called «unsigned»**: nothing vouches the homing setup was the same then | yes | no |
| `other_frame_changed` | both are home-switch frames, the record's id is a stable one and differs: the homing setup is not what it was | no | yes |
| `other_event` | the same one-off source (mark, hand-pushed corner), another datum | no | yes |
| `other_source` | the sources differ, or the record's is unknown, or the record has **no id at all** | no | yes |

A record with no source but a stable `sh-` id is a home-switch record (a board touch and a fiducial store no `datum_source`). A legacy random id with **no** source is **not** assumed to be a home-switch one (`other_source`).
Ids and sources are compared case-sensitively. **A verdict decides what is SHOWN as stale; it refuses nothing and shifts nothing.** The text of a stale warning carries the reason (`stale_why`: the verdict's `how`), so
the operator is told whether the setup changed, the source changed or it was a one-off, not only «another datum».

### What a run does with it

`Get-RunWatchProblem` is **stricter than the frame**, on purpose: a datum taken while a run goes is a new origin under the machine, so the run also compares the **event** (`datum_event_id` when the execution began) and stops
(`datum_changed`) when a new datum was taken at all, even in the same frame. **This is stricter than before P1**, when two `switch_home` datums passed the watch whatever their ids; the visible effect is that a PAUSED run whose machine was Reset
while it stood cannot be resumed (stop it and take it up again as a stopped run). A run restored from `run-state.json` has no event and is judged by the frame alone. A STOPPED or interrupted run taken up again (`Resume-StoppedRun`, which starts a new
execution) keeps the frame of the run it continues and takes the current event as its baseline, so after a stop and a Reset it continues if the frame is the same, **as it did before P1** for two home-switch datums. A vision session compares the event
(falling back to the frame id when a status carries no event).

### The reference check (measures what «same frame» leaves open)

The Feeders card has a status line (e.g. «مرجع: سوئیچ‌خانه (پایدار)» and a sentence that **the repeatability of Home is not measured**, with the count of Resets checked) and the button «ثبت انحراف مرجع بعد از ریست». After a Reset the
operator selects a feeder taught **before** that Reset, centres the top camera on its pocket with the jog and presses it. `POST /api/frame/check?feeder=n` reads the gantry counter (as a teach does) and records
`dx`, `dy` = the counter now less the taught point, and `r`. **It is read-only on the machine and on every stored point**: nothing is moved, no counter written, no point shifted, re-based or corrected, ever; it writes only
`frame-checks.json` and a `frame.check` journal event. It needs armed, the gantry live, a datum, axes idle and no off-target move (as a teach), and a datum **from the home switches**. The refusals are listed under «Refusal codes».

- **What the number is**: the sum of three things it cannot tell apart: how far this Reset's origin is from the Reset the point was taught in, the operator's eye-centring error **twice** (when the point was taught, and now), and the counter's scale on a small figure.
  It is therefore an upper bound on the Home error, not the Home error. The page says so under the button.
- **«Measured»** is claimed only once the checks cover **at least 5 distinct Resets** (`measured_min_resets`). Several checks after one Reset share that Reset's offset, so they are averaged into one value **per Reset** (`datum_event_id`) before the minimum, maximum, mean and sample standard deviation (n−1; none for one value) are taken; they are never counted as independent samples.
  Only checks whose `datum_source` is `switch_home` **and** whose verdict is `same_id` count (`summary.excluded` says how many listed checks were not pooled; this server writes only `same_id`, so that is a hand-edited file). Below 5 the figures are shown as preliminary and the label stays «not measured» (Persian: اندازه‌گیری نشده). The page never decides «measured»: it shows the server's flag.
- **A feeder taught under a legacy random id is refused** (`frame_check_unsigned`): for the pages it is «the same frame, unsigned», but nothing shows the gap, the stroke, the direction, the scale or the stop position were the same when it was taught, so its figure would be a prediction mixed with a measurement. Teach it again (it then carries a stable id), Reset, check.
- **The counter is a commanded position** (no encoder), so right after «برو ببین» (or any absolute move) it holds exactly the pulses the move was told to end on, and a check pressed without centring would read 0.000. A reading that is **exactly the place the last commanded move ended** is refused (`frame_check_not_centred`); a jog since, or a new datum, clears that place. This catches the one mistake the server can see. **That the operator really centred by eye is his word**, and the page says so; the check cannot tell a careful centring from a careless one, and a check taken after a jog that did not centre is recorded as it reads.
- The figure is the spread of (this Reset's offset less the offset of the Reset the feeder was taught in). It is the Home repeatability only when the checks are against points taught in **one** Reset; against feeders taught in different Resets it adds the spread of the teaching Resets.
- `frame-checks.json` keeps the newest 200 checks (the oldest drops off a full file); the page and `GET /api/frame/checks` list the newest 20. A file that cannot be read is refused and never replaced, as the other two files.

### Which nozzle the factory seed may overwrite (`/api/calibration/seed-from-factory`)

The route used to overwrite every nozzle that was not `calibrated` and whose `offset_source` did not begin «imprint» or «bottom camera», which took an offset measured and applied without a focus depth (apply-offsets keeps `calibrated`
false then) and any hand edit with another source text. Now a nozzle is overwritten **only when it is exactly the seed**: `Get-FactorySeedState` requires all three of: its `offset_source` begins with **its own** factory source text
(`Get-FactoryOffsetSource`), its X and Y equal the factory table's (to the three decimals the seed is written to), and it is not `calibrated`. **Every other nozzle is kept, and the answer's `kept` lists it** with `nozzle`, `code` and `reason`: `calibrated`, `no_source`,
`other_source`, `no_offsets`, `edited`, `no_entry`, `not_in_table`. Nothing is written when nothing would change. The answer is `{ success, seeded, kept, written, message }`.

The same audit of the other writers of `nozzle-calibration.json`:

- **`/api/calibration/save`** writes the page's whole copy, so a stale tab could write older figures back. A nozzle whose stored offset is a measurement or an operator's own (`calibrated`, or a source that is not the factory file's) is **refused**
  (`nozzle_measured_to_seed`, nothing written, «reload the calibration tab») when the body would turn it back into exactly the factory seed; and every such nozzle whose offsets, source or `calibrated` flag the save changes is listed in the answer (`changed`, with the old and the new
  figures) and counted in the last message. A nozzle in state `edited` (the factory source text, X or Y not the table's: typed by the owner) is **named** in `changed` but not refused, so typing the factory figures back stays a way to restore the seed. A deliberate save of any other valid calibration is unchanged.
- **`/api/calibration/apply-offsets`** replaces what the listed nozzles hold, which is its purpose. What it replaces is now **named**: a measured, operator-set or hand-edited nozzle it overwrites is listed in the answer (`replaced`, old and new figures) and counted in the last message. What is written is unchanged.
- **First-time seeding** (`/api/calibration/get` with no file): it writes only when there is no file and nothing of it beside it: no `.bak` or `.tmp`, and, **from H2 (2026-11-11), no kept `nozzle-calibration.json.unreadable…` copy and no version in `data-history/nozzle-calibration.json/`** (a file that is missing with any of those left is refused as `calibration_missing_copy`, never seeded: the seed would have been written as a fresh state while the taught offsets sat in the history). A file that exists and cannot be read is refused, never replaced, and nothing is seeded while a run is in progress.

### Decisions and assumptions taken for hamed (P1)

1. **A Reset from the home switches is the same frame; the repeatability is NOT MEASURED.** The whole change rests on it. The reference check is what will measure it, and until it has seen 5 Resets the page says «not measured». «Stable» means *the same frame*, not that Home lands on the same point.
2. **The stop position after homing IS a frame input**, as you required, although the homing code reads as if it only decides where the gantry waits (above). Changing it makes every taught point stale. Tell me if it should not.
3. **A legacy home-switch record is the same frame and called «unsigned»**, not stale and not silently trusted. Re-teaching it gives it a signed id. No stored file is rewritten.
4. **A record with no id at all is shown as «another frame»** (`other_source`), as it always was.
5. **A run's watch is now event-strict** (above): a Reset between a pause and its resume refuses the resume. That is the one place P1 refuses a run's step it used to allow, and it is the safe direction; say if a paused run should resume across a Reset in the same frame.
6. **The reference check refuses a feeder taught in another frame, in the same Reset, or more than 5 mm out**, and records nothing then. The 5 mm limit and the 5 Resets are the owner's to change (`Get-FrameCheckLimits`).
7. **The seed button no longer overwrites an offset someone measured or edited**, including one applied without a focus depth. A factory seed that has been edited is kept and reported; getting it back to the seed is a hand edit or deleting the nozzle's entry.
8. **Everything above is shown, not enforced**: nothing here refuses a move, a run start or a teach on the strength of a frame. The only things P1 refuses are a reference check that would record a wrong number, a calibration save that would erase a measurement, and (item 5) the resume of a paused run across a Reset.

⚠ **Residuals, unchanged and not softened:** the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced
travel limit (the soft limits live only in this host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven. A stable frame id is a comparison, not a protection.

## The placement job: autosave, named jobs and the origin's frame (P2, 2026-11-11: «the board's saved place stays saved»)

**What was wrong.** The job (the component list with its feeder and nozzle assignments, the taught board origin, the flips, the panel, the fiducials) lived only in the page. The one explicit save wrote
`job.json`; a reload, a crash or a closed tab lost everything since, there was one slot and no way to keep a second board, and the taught origin carried no record of the gantry frame it was taught in, so a job
loaded after a Reset or a restart could not say whether its origin was still in the frame it was taught in. **What P2 does:** every change reaches the disk by itself, jobs have names, the page puts the last job back at
start-up, and the origin stores the frame it was taught in. It **moves nothing, sends no datagram to any machine address and calls no controller**; it reads and writes files in the server's folder and
nothing else, and it was **not run on the machine** (tests below).

### What it reads, what it writes, what it moves

| | |
|---|---|
| reads | `job.json`, `jobs/*.json`, `jobs/.last.json` (by the routes below) |
| writes | `job.json` (+ `.bak`), `jobs/<name>.json` (+ `.bak`), `jobs/.kept/*`, `jobs/.last.json`, `job.json.unreadable-<12 hex>`; the journal (`job.saved`, and `config.changed` for an open, a rename, a delete and a forced replace); **since P3, also a copy of what each of those writes replaces in `data-history/`** (a copy that cannot be made refuses the write: `history_copy_failed`) |
| moves | **nothing**: no gantry, nozzle, valve, feeder or conveyor, no ZMC call, no UDP datagram to `:1000` or `:2000`. At start-up the page calls `GET /api/jobs/list` and `GET /api/job/load` and, only when there is no working copy and the page holds nothing, `POST /api/jobs/load` for the last-opened job (which **writes** `job.json` from that file and nothing else) |

### Files

| file | holds | written by |
|---|---|---|
| `job.json` | the **working copy**: what the page last saved. The page reads it at start-up | `POST /api/job/save` (the page's autosave and the explicit save), `POST /api/jobs/load`, `POST /api/jobs/save` |
| `job.json.bak` | the content `job.json` had before its last change: **one generation** | the same writes |
| `job.json.unreadable-<12 hex>` | a copy of a `job.json` that was **read** and cannot be used (not UTF-8, not JSON, not an object), made once, so the next write cannot take the evidence. **A file over the limit or one that cannot be read at all (locked, no permission) gets no copy** (see `job_too_large` and `job_unreadable` below): there the file itself is the only evidence and it is untouched | `GET /api/job/load` |
| `jobs/<name>.json`, `.bak` | a **named job**, and the content it had before its last overwrite | `POST /api/jobs/save` (and rename moves both) |
| `jobs/.kept/<label>.<reason>-<UTC time>-<12 hex of the SHA-256>.json` | a copy of bytes a route was about to destroy: `working.replaced` (an open over a working copy no named job holds), `working.forced-over` (a `force=1` save over a working copy that is neither empty nor held by a named job), `<name>.deleted` and `<name>.deleted-bak` (a delete), `<name>.bak-replaced` (a rename over a leftover `.bak`). **Never overwritten, never pruned by the server** | `POST /api/jobs/load`, `/delete`, `/rename`, and `POST /api/job/save` with `force=1` |
| `jobs/.last.json` | `{name, at_ticks, how}`: the last job opened or saved as, which the page puts back at start-up | `/save`, `/load`, `/rename`, `/delete` |

All are gitignored (`.gitignore`) and are **machine data**, not source. Writes are atomic (a dotted temporary copy beside the file, flushed, then `File.Replace` keeping the `.bak`; an interrupted write leaves the old file whole).
**The body is stored exactly as the page sent it** (UTF-8, no byte-order mark added): `saved_at`, `name` (the CSV's file name), `slot` (the named job the page has open, or `""`), `board_origin`
(`{x, y, frame}` with `frame` = `{datum_id, datum_source, taught_at}`, or `null`), `flip_x`, `flip_y`, `panel`, `fiducials`, `components`. A job saved before P2 has no `frame` in its origin and loads exactly as it was.

### Routes

None moves anything. All but the list are refused while a run is running or pausing (`run_busy`, the busy gate: they are **not** on the allowlist); `GET /api/job/load` and `GET /api/jobs/list` are, so the page can read while a run runs.
A refusal is `Send-Refusal` with a code below; no route writes after a refusal. A name travels in the query, decoded as UTF-8 by the server itself (`Get-JobQuery`: `+` is a plus, the first value of a repeated key wins).

| route | query | effect |
|---|---|---|
| `POST /api/job/save` (legacy, kept) | `kind` (`auto` or `manual`), `base`, `force` | writes the **working copy**. The body is a JSON object, at most 8 MiB. `base` is the revision the page last read or wrote: `""`/absent = no check (what the legacy caller always did), `none` = «I saw no working copy», or 64 lower-case hex digits (the SHA-256 of the file's bytes). A file that is not what `base` names is **not overwritten** (`job_changed_elsewhere`, with `current_rev`) unless `force=1`. **`force=1` replaces another writer's version on purpose, so the version it displaces is first copied to `jobs/.kept/working.forced-over-…`** (no copy when the file is empty (`{}`) or a named job already holds exactly those bytes) **and nothing is written (`job_keep_failed`) when that copy cannot be made** (a full disk, a file that is locked or over the limit). Bytes identical to the file's are not written again (so the `.bak` is not pushed out). Answers `{success, kind:"job_save", rev, bytes, modified, kept}` (`kept` = where the displaced version went, `""` when nothing was kept). An autosave is journalled at most once every 30 s; a manual save always; a forced replace that kept a version also writes a `config.changed` row (`what = job_replace_forced`) |
| `GET /api/job/load` (legacy, kept) | none | the working copy's bytes as stored, with its revision in the **`X-Job-Rev`** header. **No file, and nothing beside where it was, is `{}`** (a fresh install, as it always was); **from H2 (2026-11-11) no file with a copy of it left is refused**, `job_working_missing_copy`: a `job.json.bak`, a kept `job.json.unreadable-…`, or a version in `data-history/job.json/` (nothing is written and no copy is made; the ways back are History → restore, opening a named job, or «replace with this page», and none of them reads the slot through here). A file that cannot be used is refused, and the code says **which of three things it is, because what was kept differs**: `job_working_unusable` (its bytes were read and are not UTF-8, not JSON or not an object: a copy is made beside it), `job_too_large` (over the limit: not read, **no copy**), `job_unreadable` (locked or no permission: **no copy**). In the last two the file is the only evidence and is untouched |
| `GET /api/jobs/list` | none | `{jobs:[{name, bytes, modified}] (at most 200, by name), count, truncated, last:{name, at, how, exists}\|null, working:{exists, bytes, modified, rev, problem}, limits, dir, kept_dir}`. No file is parsed |
| `POST /api/jobs/save` | `name`, `overwrite=1` | writes `jobs/<name>.json`, then the **working copy** with the same bytes, then the last-opened pointer. A name that is taken (compared **case-insensitively**, as Windows does) is refused (`job_exists`) unless `overwrite=1`, and the previous content stays as `.bak`. If the named file is written and the working copy is not, the save stands and says so (`working_ok:false`) |
| `POST /api/jobs/load` | `name` | opens a named job: its bytes become the working copy and the last-opened job. The working copy's previous content is **kept first** in `jobs/.kept/` when no named job holds exactly those bytes, and the open is refused (`job_keep_failed`) if that copy cannot be made. A job that cannot be used is refused with nothing changed. Answers the name, the revision and the job |
| `POST /api/jobs/rename` | `from`, `to` | renames the job and its `.bak`; a taken name is refused (`job_exists`); a change of case only is allowed; the last-opened pointer follows |
| `POST /api/jobs/delete` | `name` | **a hiding, never a loss**: the job's bytes (and its `.bak`) are copied to `jobs/.kept/` first, and the delete is refused (`job_keep_failed`) with the job untouched if the copy cannot be made |

A GET to a POST route falls through to the server's 404. **A job name** is 1 to 60 characters: letters of any script, combining marks, digits, space, `-` `_` `.` `(` `)` and the Persian half-space; it starts with a letter or a digit, does
not end with a space or a dot, has no `..`, is Unicode normal form C, and is not a Windows device name (`con`, `prn`, `aux`, `nul`, `com1`…`com9`, `lpt1`…`lpt9`, with or without an extension). The path is built from the validated name and must lie
**directly inside** `jobs/` and be exactly `<name>.json` (a second check behind the name rules, tested alone). At most **200** named jobs and **8 MiB** a job.

**Refusal codes** (each has a Persian sentence in the page's `REFUSAL_CODE_FA`; the page test reads the codes out of the server's text and fails on one with no sentence, and on a sentence for a code the server does not use): `job_name_invalid`,
`job_exists`, `job_not_found`, `job_too_many`, `job_too_large`, `job_unreadable`, `job_working_missing_copy`, `job_working_unusable`, `job_not_utf8`, `job_not_json`, `job_not_object`, `job_base_invalid`, `job_changed_elsewhere`, `job_write_failed`, `job_keep_failed`.

**Journal.** `job.saved` (the working copy's autosave and manual save, and a named save) carries the file, `how` (`autosave`, `manual`, `named`), the SHA-256, the size in bytes and the job's name;
`config.changed` with `what` = `job_open`, `job_rename`, `job_delete` or `job_replace_forced` records those four (the last carries `file`, `kept` and the SHA-256 of the new bytes, and is written only when a version was kept; docs/JOURNAL.md).

### The page: what the operator sees

- **Autosave.** The page compares the job with what the disk holds every 500 ms. A change that has stayed still for **1.5 s** is sent (`kind=auto`, with `base`). **One request in flight, always**: a change made meanwhile waits for the answer.
  A page nobody has touched sends nothing (it matches the disk). ⚠ **A page the operator empties on purpose is a change like any other and is saved as an empty job**; there is no guard, and the previous version is then only in `job.json.bak` (one generation) or in a named job (see «What it does not do»). The chip beside the job's name says what is true: «✓ ذخیره‌شده hh:mm», «در حال ذخیره…», «تغییر ذخیره‌نشده», «در حین اجرا ذخیره نمی‌شود» (a run is running: saved after it), or in red «ذخیرهٔ خودکار انجام نشد» (short, with the reason in its tooltip) and that it will be tried again.
  **A failure is never silent**: a red chip, a red banner under the bar with the whole reason, one line in the action log and one toast (the log line and the toast not repeated for the same failure; a banner the operator closed does not come back for the same reason). When the failure is over the banner that stood before it comes back. The retry waits 5 s, then doubles to 60 s, and stops waiting when the disk works again.
  **`run_busy` is waiting, not failing, and it waits for the run to END** (the run block's last answer: running or pausing), not on a timer: the server journals every refused write, so a request every few seconds for the length of a run would be a row each time. One request is made, then silence; the first request after the run ends goes by itself. A page that cannot tell whether a run is going sends as ever.
  A save whose answer is lost (the server may have written it) is recognised afterwards by the revision of the disk equalling the SHA-256 of what the page sent, so the page does not treat its own write as another window's. A page that is hidden sends at once; **closing** it with a change not on the disk (or a save out) makes the browser ask first (nothing is sent on close).
- **A conflict is a hold, not a loss.** If the disk's working copy is no longer what the page read (another window saved), the server refuses and the page **stops autosaving**, shows a red chip and a banner with two ways out, **each asking first**: *load the disk's version* (this page's unsaved changes go) or *replace with this page* (`force=1`; **the disk's version is first copied to `jobs/.kept/` and nothing is written if that copy cannot be made**; it also stays as `job.json.bak` until the next write). Nothing is chosen for the operator.
  The same hold stands at start-up when the page was given work (a CSV, a teach) before the disk's copy was read, when the saved job could not be read at all, and when the start-up read itself threw. A hold that is a failed **read** has a third button, **«خواندن دوباره»**, which reads exactly as at start-up and writes nothing (it does nothing under any other hold).
- **Start-up (autoload).** The page reads the list and the working copy and puts the job back **without sending anything to any machine address and moving nothing**. If there is no working copy and the page holds nothing, the last-opened job is opened. The banner says
  «آخرین کار بارگذاری شد: <name>، ذخیره‌شده <time>، مرجع: <frame state>». **Loading never clears a taught origin silently**: a load (or an open) that would replace or clear the origin the page holds asks first, names the origin
  (`X=… Y=… mm`) and says it must be taught again; declined, nothing changes.
- **The picker «کارهای ذخیره‌شده…»**: list (name, size, time UTC, marks for the open job and the last opened), open, save as, rename, delete. A name that is taken asks before it is overwritten; a delete asks and says the file is **kept** in `jobs/.kept/`, not erased; an open asks when it
  would replace work the page holds, naming the copy that will be kept. A row acts on the job it showed when it was drawn (a list that has changed since cannot make a button open another job). The explicit «ذخیره‌ی کار» writes the working copy **and**, when a named job is open, that job (`overwrite=1`) — an **autosave never writes a named job**. It reads the list first: a named job that is gone from the disk (deleted or renamed from another window) is **not made again** (the page drops the name and says so), and when the list cannot be read the named half is not attempted and the operator is told twice (an alert and a line in the log). A named half the server refuses is told the same two ways. «ذخیره با این نام» whose named file was written but whose working copy (`job.json`) was not (`working_ok:false`) says so in amber instead of «saved», logs it, and leaves the page unsaved so the autosave tries again. A load, or a start-up, that finds the working copy naming a job the disk no longer holds puts the job back **without** that name (and says so in the banner).

### The origin and its frame

The board origin is **taught by eye** (the top camera centred on the CAD zero) and stored with the frame the status named at that moment: `board_origin.frame = {datum_id, datum_source, taught_at}` (P1's stable id for a home-switch frame). It is an **optional** job field.
**On every load and at every use** the page compares it with the frame in force through the page's one comparison (`datumFrameVerdict`, the DFR block of P1; no id is compared by hand, and `test_frame_page.mjs` forbids it). The states, in Persian on the origin card, the run card, the start question and the banner:

| state | says | when |
|---|---|---|
| no origin | — | there is no origin |
| **«مرجع نامعلوم»** | the origin has no frame (a job from before P2, or taught when no frame was known): it cannot be compared; teach it again to store one | `frame` absent |
| «Home نشده؛ قابل مقایسه نیست» (neutral grey, not an alarm) | no datum is in force now (not homed, or forgotten after a STOP): there is nothing to compare with, and it says «after Reset it is compared» | origin has a frame, no live datum |
| «همان قاب» (green) / «همان قاب (بدون امضا)» (amber) | the frame in force is the one the origin was taught in; «unsigned» is said so | the shared verdict says same |
| **«قاب دیگر»** (red) | the origin was taught in another frame; positions on the board may be shifted; the text says **nothing was shifted, re-based or refused** | the shared verdict says different |

**A different frame is a warning, never a refusal and never a silent re-base:** nothing is shifted, cleared or re-taught. The run plan's schema is strict and **has no field for it** (`rplJobText` is untouched), so `/api/run/check` and the executor do not see it: the warning is on the **page only**: the chip, the banner, a line in the start question, and a **question at the nine places where the origin is used** (below).

**The frame at the points of use (a question, not a refusal).** Where the page moves the gantry to a point worked out from the origin (`move`: «رفتن به مبدأ برد», the visit of a part, a mark, the tip) or stores a number worked out from it (`write`: a verified position, the panel's pitch, a mark, a part added at the camera) it asks **before anything is sent or changed** (`jobUseGate`; 9 call sites, each with a test that fails when its question is removed). `other` (taught in another frame) is asked before both kinds, with the E-Stop sentence before a move; `unknown` (no frame stored, every job from before P2) before a **write** only, because a write keeps the shift for good while a move only goes where the origin says. The operator may always go on, and the answer «go on» is remembered **per kind** until the origin, its frame or the frame in force changes, so a loop over forty parts asks once. A declined question sends nothing and logs «… انجام نشد». If the question itself cannot be worked out the move is not stopped (it is a belief-check, not a stop; nothing here refuses a motion on its own).

**Every visible line that says «همان قاب» carries what is known about how closely Home repeats** (the banner, the note under the origin, the run card; the chip's tooltip is not enough, a touch screen never shows it): «تکرارپذیری Home اندازه‌گیری نشده است» by default, and the reference check's own words when P1's summary says measured. The words are P1's (`frmRepeatText`), not a constant kept here; an answer that is missing, has a problem or throws is never taken as a measurement.
«Same frame» means the same Home corner to within a repeatability that is **NOT MEASURED** (the reference check, above); it does not say the origin is still where the board is. A job file edited by hand may carry a frame that was never true; the page reads it as written.

### What it does **not** do

- It does not protect against a wrong origin: the origin is a human's eye on a camera, and the frame is a belief.
- No history **in P2**: `job.json.bak` and a named job's `.bak` hold **one** generation; `jobs/.kept/` grows without bound and is never pruned. **P3 added the history** (every distinct write of `job.json` and of a named job is copied into `data-history/`, a version can be put back, and the four position files can be exported): see «The history of the saved files» below. `.kept/` is unchanged and still never pruned.
- **Named jobs are not in the journal's version archive** (the journal service keeps every version of `job.json`, the working copy, only). **[Corrected 2026-11-11 (H2): they ARE now in the daily configuration backup.]** Until H2 `config-YYYYMMDD.zip` listed `job.json` and `job.json.bak` only (`CONFIG_FILES` in `journal_store.py`) and `jobs/`, `jobs/.kept/`, `jobs/.last.json` and `data-history/` were in neither, so a disk that died took the named jobs and the history with it. Since H2 the archive carries all of them, each file with its own SHA-256 in the `MANIFEST` (see «Storage durability of the saved files (H2)»). A named job has its `.bak`, a journal row with the SHA-256 of what was written and every version in `data-history/jobs/<name>.json/`. ⚠ The archive is on the same disk as the files unless `backup_mirror_dir` is set (the journal's health says so): a disk that dies still takes the archive with it until a second folder is named.
- **An emptied page is saved as an empty job** (the operator removed every part and cleared the origin on purpose): there is no guard, and the version it replaces is in `job.json.bak` for one save and in a named job only if one was saved. C34 in `scripts/test_job_page.mjs` records the behaviour as it is, not as a guarantee.
- **`Save-JobNamed` (a save under a name, and the named half of «ذخیره‌ی کار») writes the working copy by a forced write that keeps nothing.** The page has just written those very bytes under a name, so what it displaces is the page's own earlier autosave; but a **newer working copy written by another window that this page has not yet noticed** would be replaced with only the `.bak` behind it. The route that asks the operator (`force=1` on `/api/job/save`) keeps the displaced version; this one does not. **Open**, not changed in this round.
- **A frame question is a belief-check on a taught origin, not a safety function.** It asks where the origin is used; it does not know where the board is. The vendor boards acknowledge nothing, so a Z height or a gantry position the page believes is a belief.
- The server does not read the job's content beyond «a JSON object»: a hand-edited file with no `components` loads as an empty job, and the page's next autosave would write that (the previous content is in the `.bak`).
- CSV import still replaces the component list without asking (as before P2); the job is then autosaved with the new content, and the previous working copy is in `job.json.bak` for one save. **[Corrected 2026-11-11 (S4): the import now shows a preview first and changes nothing until «وارد کردن»; it asks before replacing a layout that is not on the disk, and the version it replaces is kept by P3's history only when the autosave could write it first. See «The board side (S4)» below. The hardened reader is in `webui/index.html` only: the camera tab's own page, `webui/placement-studio.html`, still carries its old naive `parseCSV` and was not changed.]**
- Not verified: Windows PowerShell 5.1 (the code is written in its dialect), a real browser, anything on the machine, and the Persian wording has not been read by a native reader.

### Decisions and assumptions taken for hamed (P2)

1. **Autosave writes the working copy only, never a named job.** A named job changes only on an explicit save, so a name is a promise. Say if autosave should also write the open named job.
2. **A conflict stops autosave until the operator chooses.** The alternative (last writer wins) is what the legacy route did, and is exactly the silent loss P2 is about.
3. **A different frame warns and does not refuse**, as you required; the warning is page-side only because the plan has no field. Say if the run plan's schema should carry the origin's frame.
4. **A delete is a hiding** (`jobs/.kept/`), and so is an open over a working copy no named job holds. `jobs/.kept/` is never pruned: a decision for you.
5. **Names are compared case-insensitively** (Windows does); `Board-A` and `board-a` are one job.
6. **Last opened is remembered on the server** (`jobs/.last.json`), not in the browser, so another browser on the same PC puts the same job back.
7. **8 MiB, 200 jobs, 60 characters** are the limits (`Get-JobLimits`): chosen, not measured; the 5000-placement plan limit is far below 8 MiB.

⚠ **Residuals, unchanged and not softened:** the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced
travel limit (the soft limits live only in this host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven. A saved job is data: it holds positions taught by eye and a frame that is a belief, and it moves nothing.

## The history of the saved files (P3, 2026-11-11: «a saved position stays until the user changes or recalibrates it»)

**What was wrong.** Each writer of `feeders.json`, `cycle.json`, `nozzle-calibration.json`, `job.json` and a named job kept **one** `.bak`: the second write after a bad one pushed the good file out, and a
position the operator had taught (by eye, with the top camera) or a calibration a nozzle had been measured into could be overwritten for good by a mistaken save, a wrong teach or a stale page. **What P3 does:** every server writer
of those files first copies the file it is about to replace into `data-history/`, a list and a difference per file say what was there, one version can be put back, and the four files can be exported as one bundle.
It **moves nothing, energises nothing and sends no datagram to any machine address**; it reads and writes files in the server's folder and nothing else, and it was **not run on the machine** (tests below).

### What it reads, what it writes, what it moves

| | |
|---|---|
| reads | `data-history/**`, and the five files themselves (to compare, to snapshot, to export) |
| writes | `data-history/<file>/<UTC stamp>-<reason>.json` (a copy of the file about to be replaced), the file itself (a **restore** only, through the same atomic swap as a normal write), the journal (`config.changed`, `what = history_restore`) |
| moves | **nothing**: no gantry, nozzle, valve, feeder or conveyor, no ZMC call, no UDP datagram to `:1000` or `:2000`. The page's card calls `GET /api/history/*` and, on the operator's confirmed press, `POST /api/history/restore`; after a restore it reads the views it refreshes (`/api/cycle/data`, `/api/calibration/get`, `/api/job/load`, `/api/jobs/list`) |

### Layout, stamp and reason

```
data-history/feeders.json/20261111T081000123Z-api-feeder-teach.json
data-history/cycle.json/…           data-history/nozzle-calibration.json/…           data-history/job.json/…
data-history/jobs/<name>.json/…     (a named job; the folder name is the job's own file name)
```

`data-history/` sits **beside** the folder the file lives in, never inside the job folder (`jobs/` stays a list of jobs). It is gitignored (`/data-history/`): **machine data**, not source.
The copy is the file's own bytes, exactly (a byte-order mark included), so a version can be put back byte for byte.

- **A row belongs to the write that REPLACED the file, and its content is the file as it was BEFORE that write.** The time of a row is when the change was made; the reason is the route that made it; the bytes are what that change took away. «The version at 08:10 UTC, reason api-feeder-teach» is therefore **not** «the file after the teach at 08:10»: it is the file as it stood just before it (the page says «پیش از تغییرِ …» and «تغییری که جایش را گرفت: …»). The file as it is NOW is not a row until the next write replaces it.
- **Stamp**: `yyyyMMddTHHmmssfffZ`, UTC, **strictly increasing within a file** (a clock that stands still or goes back moves the stamp on by a millisecond; a name that is taken is never overwritten).
- **Reason**: the route that wrote, lower-cased and reduced to `[a-z0-9_.-]` (any other character becomes `-`) and 60 characters (`api-feeder-teach`, `api-job-save-auto`, `run-first-done`, …). The copy a restore makes of the file it replaces is `before-restore-<stamp of the version put back, lower case>`; the write a restore makes carries `restore-<that stamp>` (it is a copy of nothing new: the snapshot just made is the same bytes and is not made twice); the copy a delete of a named job makes is `deleted`. The page names every reason the server can write in Persian (a reason it does not know is shown as written, not hidden); `scripts/test_history_store.ps1` (10c) derives the set from the server's own syntax tree and fails on a route that writes one the page does not name.
- **No duplicate**: a copy equal (size and SHA-256) to the **newest** copy already there is not made again (the bytes are in the history). Only the newest is compared: a file that goes A, B, A is three copies.

### Which writers copy first

| file | writers (all go through the one function) | reason |
|---|---|---|
| `feeders.json`, `cycle.json` | `Save-CycleFile` (every route that writes one of the two: the feeder teach, bank and delete routes, the cycle settings and station routes) and `Set-RunFirstDone` in `cycle.ps1` | the route, or `run-first-done` |
| `nozzle-calibration.json` | `Write-CalibFile` (every `/api/calibration/*` write) | the route |
| `job.json` | `Save-JobWorking` (the autosave and the explicit save, `/api/jobs/save`, `/api/jobs/load`, and a restore) | `api-job-save-auto`, `api-job-save`, the route, `restore-<stamp>` |
| `jobs/<name>.json` | `Save-JobNamed` (a save under the name, an overwrite) and `Remove-JobNamed` (a delete) | the route, `deleted` |

**The copy comes first, and a copy that cannot be made REFUSES the write** (`history_copy_failed`: nothing written, the file as it was; the message begins «History copy failed:» and the page finds it wherever a route wrapped it).
The write itself keeps its atomic swap (a dotted temporary copy, flushed, then `File.Replace`) and **its own validation, unchanged**: history adds a step before the write and removes none. A file with nothing to copy (the first write) is written as before.
`frame-checks.json` and `run-state.json` are **not** history-tracked: they are not position files. **A rename of a named job (`Rename-JobNamed`) writes no copy**: it moves the job and its `.bak` and the content does not change.

### Pruning

After a successful copy the folder keeps (`Get-HistoryPrunePlan`, a pure function over the rows; `Get-HistoryLimits`: `keep_newest = 100`, `keep_days = 60`: chosen, not measured):

1. the **newest 100** copies;
2. **the newest copy of each of the last 60 UTC days** (today counts as one);
3. **[H2, 2026-11-11] the OLDEST copy of each of those days too.** A copy holds the file as it was *before* the write that replaced it, so the oldest copy of a day is the file as the previous day ended: it is what «put it back as I left it yesterday» asks for. After more than 100 autosaves in one UTC day rule 1 alone pruned exactly that copy;
4. **[H2] every copy whose reason is not a routine one, whatever its age.** A routine reason is one the server writes by itself on every ordinary save: `api-<route>`, `run-first-done`, `write`, and `tick` / `stop` (the two internal routes the journal names). `before-restore-<stamp>`, `restore-<stamp>` and `deleted` are the copies a decision a person took produced (a restore, a delete), and **any other reason that the routine list does not name** is kept the same way (the reason is always written by the server, never typed by an operator; a reason nobody has listed as routine is kept until somebody decides it is). **They are never pruned** (the first three are few: one per restore, one per delete);
5. **the only copy is never pruned**: when nothing else keeps a copy, the newest is kept.

Nothing is pruned that is not named `<stamp>-<reason>.json` (a file somebody dropped in is neither listed, nor pruned, nor restored). Pruning never refuses a write. ⚠ A copy older than 60 days that is routine, is not the newest or the oldest of its day and is not among the newest 100 is **deleted for good**. A folder is therefore bounded by 100 + 2 × 60 routine copies, plus the few decided ones.

### Routes

All five answer `run_busy` while a run is running or pausing (none is on the busy gate's allowlist: they read large files on the server's one thread). A **paused** run is allowed every route by the busy gate, so the four reads answer while paused and **each handler is wrapped**: a history route that throws (a damaged file no function expected) answers **`history_internal_error`** and the loop goes on, because the main loop's own catch would otherwise end a run that is only paused (`Invoke-Stop`, cause `cycle_fault`) for a question about a file. A GET to the POST route falls through to the server's 404.

| route | answer |
|---|---|
| `GET /api/history/files` | `{kind:"history_files", files:[{key, kind, named, versions, newest, current}], limits, dir}`: the four files and every named job that has a history (`key` is `feeders.json` … `job.json` or `jobs/<name>`), **including a job whose file is gone** (deleted, or renamed away: `current.exists` is false) |
| `GET /api/history/list?file=` | `{kind:"history_list", file, file_kind, current, versions:[{id, stamp, at, reason, bytes, sha256, read, readable, same_as_current, summary}], count, truncated, unread, limits}`, newest first, at most 200. `summary` is the counts the page names: feeders (`feeders`, `taught`, `depth_set`), nozzles (`measured`, `reference`, `factory`, `other`), parts of a job. **`read`** is false for a version this call did not open (see «Bounds»): its counts are then not given, the row says «not counted», and `unread` is how many |
| `GET /api/history/diff?file=&version=` | `{kind:"history_diff", version, current, expect, can_restore, validated, restore_problem, restore_code, identical, compared, too_large, total_changes, truncated, changes:[{path, group, id, field, kind, current, version}], warnings:[{kind, feeder \| nozzle \| nozzles, becomes, xy_reference}]}`. `current` is the value now and `version` the value a restore would leave; at most 400 changes are carried (`truncated`), and a pair of files over the bounds below is `too_large` and a whole-file replacement is said. **`expect`** is the SHA-256 of the file as it is NOW (or `none`): what a restore must be bound to. **`can_restore:false` carries `restore_code`**: `history_version_invalid` (a normal write would refuse it) or `history_restore_measured_to_seed` (the calibration guard); the page shows that sentence and offers no button. `validated:false` is a version too large to be parsed here: `can_restore` is then true and the restore runs the validators itself |
| `POST /api/history/restore?file=&version=&expect=` | `{success, kind:"history_restore", file, version, written, snapshot, sha256, previous_sha256, bytes}` |
| `GET /api/history/export` | `{kind:"history_export", header:{format:"smt-position-files", format_version:1, generated_at_utc, machine_frame, files:{<file>:{exists, bytes, sha256, bom, encoding, versions, newest_version}}, note}, parts:{<file>:{file, exists, encoding, bom, text, base64}}}` |

**The warnings of a difference** say what a restore would take away that somebody TAUGHT, MEASURED or SET BY HAND, so the question cannot hide it. At most 100 are carried. Fifteen kinds, each with a Persian sentence on the page (`scripts/test_history_page.mjs` reads the kinds out of the server and fails on one with no sentence):

| file | kinds | what it says |
|---|---|---|
| `feeders.json` | `taught_lost`, `taught_moved` | a feeder TAUGHT now (an X and a Y) that the version does not have, or has at another X or Y |
| `nozzle-calibration.json` | `measured_lost`, `measured_moved`, `offset_replaced` | a nozzle MEASURED now that the version does not have as measured (`becomes` = `factory`, `other` or `missing`), or measured in both at another offset or focus; or an offset **set by hand** now (`offset_replaced`) that the version replaces. **Nozzle 1 is the X/Y reference** (its offset is 0, 0 by definition): its warning carries `xy_reference: true` and says only that the **focus** was measured, never that an offset was |
| `cycle.json` | `board_points_lost`, `reject_lost`, `reject_moved`, `tips_lost`, `tips_moved`, `z_timing_lost`, `z_timing_moved` | taught board points the version does not carry (counts), the reject position, a tip delta (the nozzles named), a MEASURED Z timing model (`becomes` = the source it falls back to) |
| `job.json`, a named job | `origin_lost`, `origin_moved`, `fiducials_lost` | a taught board origin, and fiducial marks the version has fewer of |

**The calibration guard (a decision for hamed, below).** The P1 rule that stops `POST /api/calibration/save` from turning a MEASURED or hand-set nozzle back into the exact factory seed (`nozzle_measured_to_seed`, `Get-CalibSeedLoss`) is **the same function a restore now runs**: a version in which a nozzle that is measured or hand-set now holds the exact factory seed is refused, **`history_restore_measured_to_seed`**, in the difference (`can_restore:false`, `restore_code`) and again at the restore. A nozzle set by hand (`offset_source` something other than the factory seed) **may be put back**: the guard protects measurements and operator offsets from the factory figure, not a hand edit from another hand edit. **Nozzle 1** (the reference) is counted as `reference`, not as measured and not as factory. ⚠ **Consequence: no route puts the factory seed back over a measurement on purpose, so the only way back to it is to edit `nozzle-calibration.json` by hand** (the guard is the P1 rule, unchanged; hamed to say if a restore should be allowed to do it).

### Restore: the rules

`Invoke-HistoryRestore` puts one version back **byte for byte**. Refusals leave the file as it was and are named so that the page can say what clears them:

1. **The same validators as a normal write of that file**, not copies of them: `Test-DataFileText` and `Get-ReadBackProblem` for `feeders.json` and `cycle.json` (the loader's own checks), `Get-CalibBodyProblem` for the calibration, `Read-JobText` for a job (the 8 MiB limit included). A version a normal write would refuse today is `history_version_invalid`: **a restore never produces a file the server would refuse to load.**
2. **Refused while a production run holds the machine** (running, pausing **or paused**: `history_restore_run_active`; the check is the restore's own, because a paused run is allowed everything by the busy gate) **and while an armed motion is in progress** (a gantry move still being checked, a nozzle believed down or moving: `history_restore_motion`). The sentences name the check and what clears it (end or abandon the run; wait, or press STOP).
3. **Bound to the revision the operator was shown**: `expect` must be the SHA-256 of the current file (or `none`); a file that changed since (another window, a save) is `history_stale` and the page shows the difference that is true now. A missing or malformed `expect` is `history_expect_invalid`.
4. **The current file is snapshotted first** (`before-restore-…`); a restore that cannot keep it is `history_live_unreadable` or `history_copy_failed` and writes nothing.
5. **Verified after the swap**: the file is read back and must be the version's bytes and must load; if not, it is **put back as it was** (`history_restore_unreadable`), and a swap that fails is `history_restore_write_failed`.
6. **A version equal to the file now** writes nothing (`written:false`, no snapshot).
6a. **A calibration is refused when it would turn a measured or hand-set nozzle into the exact factory seed** (`history_restore_measured_to_seed`; the same `Get-CalibSeedLoss` as the P1 save; checked in the difference and again at the restore, before anything is written).
7. **Journalled** as `config.changed` with `what = history_restore` and the file, the version restored, the snapshot, and the SHA-256 before and after (docs/JOURNAL.md). A calibration restore also writes the `calibration.saved` row every calibration write writes (its route is `/api/history/restore`); a job restore writes **no** `job.saved` (the route handlers write that row, and a restore does not go through them), only the `config.changed` row.
8. **What else a restore refreshes**: a `cycle.json` restore refreshes the Z timing model the server holds in memory (the one number read at start-up); a `feeders.json` or `cycle.json` restore clears the load problem the server had remembered for that file. A calibration restore is read by the page again (`loadCalibrationData`).

### Bounds on what one request reads

The server answers one request at a time, and a history of 100 versions of a large job is a lot of parsing for one thread. `Get-HistoryLimits` holds the bounds; **they are chosen, not measured on the machine PC**.

| bound | value | effect |
|---|---|---|
| `read_max_bytes` | 512 KiB | a file (a version, or the file now) larger than this is **never parsed by files / list / diff**: it is shown by its size, time and hash only |
| `list_read_budget_bytes` | 512 KiB | one list call **opens and parses at most this many bytes of versions it has not read before**, newest first (the newest is always read when it is under `read_max_bytes`); the others are listed by size and time with `read:false` («not counted»), and `unread` counts them. A version read once is remembered (by path, size and last write: a copy in `data-history` is never changed once written), so **a reload reads the next ones and the counts fill in over successive reloads** |
| `max_diff_bytes` | 256 KiB | two files together larger than this are not compared value by value (`too_large`) |
| `max_diff_leaves` | 6000 | a document with more values than this is not compared (`too_large`); the walk that counts them is iterative, so a deeply nested file cannot overflow the stack |
| `max_changes`, `max_warnings` | 400, 100 | what one diff carries (`truncated`) |
| `max_listed` | 200 | rows in one list |

A file over a bound is **not refused**: a restore does not need the diff, it runs the validators on the bytes. Measured under PowerShell 7 on the build host (not the machine PC): a list of 160 versions of 56 KB each took 0.15 to 0.27 s per call (the first call counts about nine and leaves the rest «not counted»; each reload counts nine more), and a diff of two 56 KB documents about 0.48 s. **Windows PowerShell 5.1 parses JSON several times slower and was not available to measure**: the bounds leave a wide margin, they do not prove one.

### Export

`GET /api/history/export` returns the four files in **one bundle**: a header (the format and its version, the UTC time the server generated it, the machine frame in force as the server knows it, and for each file whether it exists, its size, the **SHA-256 of its bytes**, whether it begins with a byte-order mark, its encoding, and how many versions the history holds) and a part per file (`text` for valid UTF-8, with the mark left out and `bom` saying it was there, else `base64`).
The page saves the answer as `smt-position-files-<UTC time>.json` through a `Blob`: UTF-8, no byte-order mark, the server's `header` and `parts` and nothing else. **Before it saves, the page checks the hash of each part against the header when the browser can** (`crypto.subtle`: not available on a plain-http address on another machine, which the line says) and **saves nothing** from a bundle that does not match its own header or has the wrong shape. **Import is not built** (a bundle is a copy to keep and to read, not a way back in; a restore is per file, from the history). **[H2, 2026-11-11, recorded so the export is not mistaken for a backup]: the export covers four files only** (`feeders.json`, `cycle.json`, `nozzle-calibration.json`, `job.json`). **Named jobs (`jobs/`) and `machine-state.json` are not in it**; they are in the daily configuration archive (`config-YYYYMMDD.zip`), which is the one place a disk failure can be answered from, and **import of either is still not built**: getting a file back from the archive is unpacking it by hand.

### The page: the card «🕘 تاریخچهٔ نسخه‌ها»

In the settings view of the records tab. **Nothing moves the machine**; every request goes through `serverFetch` with `stop = true`, there is no timer, and the card reads when the view comes into sight (`histShown`) and when the operator presses a button.
The operator picks a file (the four, and every named job that has a history), sees its versions (time in UTC, the reason in Persian, the size, the counts, «همان فایل فعلی» on the one equal to the file now) and picks one to see the **difference in Persian**: a table of what the file says now and what the version says, and the warnings.
«↩ برگرداندن این نسخه…» **re-reads the difference at that moment** (not the one on screen), asks a **question that lists what will change** (the old and the new number of each change, the warnings, what the file also affects: the page's job for `job.json`, the Z timing model for `cycle.json`, the MEASURED offset that goes for the calibration), sends the restore bound to the revision it just read, and then re-reads the views that show the file.
For `job.json` it first takes the job bar's lock (so no autosave can start between), waits for any save in flight, **writes the page's own unsaved change first** (so the copy the server keeps holds what the operator just did) and refuses to restore when the job bar is busy, the start-up read is not over, or the autosave is held and the page has work the disk does not (the sentence says what clears it).
The card says, before any button: what is kept (the 100 newest, the newest and the oldest copy of each of the last 60 days, and every copy a restore or a delete made, with any copy whose reason the routine list does not name; the only copy never pruned), that a copy that cannot be made refuses the write, **that history cannot say a number was right** (a position TAUGHT by eye, a MEASURED offset and a FACTORY figure are kept alike), that a restore re-measures nothing, that it moves nothing and is no safety function, and that import is not built.
The card says which side of a write a row is on: **«پیش از تغییرِ …»** (the file as it was before the change at that time) and **«تغییری که جایش را گرفت: …»** (the route that replaced it), never «the file at that time». A version that was not opened (`read:false`) says «شمرده نشد» and the card says how many and that a reload reads more. A version a restore would refuse (`restore_code`) shows the server's sentence and no button; the page's own pre-check uses `restore_code` when it is a code it knows. While a run is **paused** the restore is refused (`history_restore_run_active`) and the sentence says to close it with «پایان این اجرا».
Every refusal has a Persian sentence with what clears it (the page test reads the codes out of the server's text and fails on one with no sentence).

**Refusal codes** (the page's `REFUSAL_CODE_FA`): `history_copy_failed`, `history_file_unknown`, `history_version_not_found`, `history_version_unreadable`, `history_version_invalid`, `history_expect_invalid`, `history_stale`, `history_live_unreadable`, `history_restore_run_active`, `history_restore_motion`, `history_restore_write_failed`, `history_restore_unreadable`, `history_restore_measured_to_seed`, `history_internal_error` (fourteen), and the existing `run_busy`. `scripts/test_vcal_page.mjs` reads the server's codes against a list of its own and now skips the `history_` ones (they are checked by `test_history_page.mjs`).

### What it does **not** do

- ⚠ **It cannot say that a number was RIGHT.** It keeps what was written. A position TAUGHT by eye with the top camera, a MEASURED offset and a FACTORY figure are kept with the same care and are **not told apart by being kept**; a restored version is only as good as it was, and nothing here re-measures anything, moves the gantry or compares a position with the machine. Putting an older version back can put back a wrong number, and the diff shows numbers, not whether they are true.
- **A restore does not know the frame.** A version of `feeders.json` or of a job taught in another gantry frame comes back as it was; the page's frame comparison (P1) is what says «قاب دیگر», and it still applies.
- **Import is not built.** The export is a copy for reading and keeping.
- **`jobs/<name>` renamed leaves the history under the old name** (`Rename-JobNamed` moves the job and its `.bak`, not its folder in `data-history/`): the versions stay under the old key, which the files list still shows (with no file: `current.exists` false) and from which one can be restored (that makes a job of the old name again); a rename is not a loss, but the history does not follow it. **Open, not changed.**
- **A delete of a named job keeps the job in `jobs/.kept/` (P2) and, since P3, a copy in the history (`deleted`)**; the history of a deleted job's name stays listed (no file) and a restore from it makes the job again, unless the name is taken in another case (`job_exists`) or the folder is full (`job_too_many`).
- **The autosave churns `job.json`'s history**: every distinct save is a copy, so a long session of edits fills the 100 newest quickly and the daily copies of the working slot are mostly autosaves (H2: the oldest copy of each day is kept as well, so the day's first state does not go with the autosaves). The named jobs are written only by an explicit save and keep their versions far longer.
- **`frame-checks.json` and `run-state.json` have no history.** The journal's own configuration archive (`config-YYYYMMDD.zip` and the version archive of the journal service) is a separate, older mechanism. **[Corrected 2026-11-11 (H2): it is no longer «unchanged»: the daily archive now carries `data-history/` and `jobs/` too.]**
- **A disk that dies takes `data-history/` with it**: it is a folder beside the files, not a backup. **[H2: the daily configuration archive now carries it; that archive is on the same disk unless `backup_mirror_dir` is set.]**
- **Two writers of one history folder are tolerated, not expected.** The server answers one request at a time, so none of its own writers race; but the stress test of the job store (`scripts/test_job_store.ps1` (10): four writers and two readers in runspaces of their own) met a refused copy («no free name for the copy») about once in ten runs, because the copy used to check a name and then replace. **Since the fix a copy claims its name with a move that refuses a taken name, steps the stamp past the newest copy listed at that moment when it is refused, and tries up to 200 times**; it is never put over another writer's copy (`scripts/test_history_store.ps1` (3) pins it with a name taken between the check and the swap, sixty names in a row, and a name taken every time, which is still a refused write).
- **A calibration cannot be put back to the factory seed over a measurement** (the guard above): by design, and the only way back is a hand edit.
- Not verified: Windows PowerShell 5.1 (the code is written in its dialect and was run only under `pwsh`; its speed on the bounds above is unmeasured), a real browser (the download itself, the layout), a real `HttpListener` request (the routes are exercised through the server's own functions and the page against a stand-in), anything on the machine, and the Persian wording has not been read by a native reader.

### Decisions and assumptions taken for hamed (P3)

1. **The copy comes before the write and refuses it when it fails.** The alternative (write anyway and warn) is exactly the silent loss P3 is about. The cost: a full or read-only disk stops saves of positions; the message says so.
2. **100 newest + one per day for 60 days**, as you specified; the only copy is never pruned. **[H2, 2026-11-11: also the OLDEST copy of each of those days, and every copy whose reason is not a routine one (`before-restore-*`, `restore-*`, `deleted`, and any other reason the routine list does not name), whatever its age; see «Pruning».]** Say if the working slot's autosaves should be kept apart (they dominate the 100).
3. **A restore is per file and bound to what the operator was shown**, refused while a run is active, a paused run included, and while a motion is armed in progress. Say if a paused run should allow it.
4. **The calibration restore HAS the P1 seed guard** (corrected 2026-11-11, fix round: the first P3 round shipped it without, and the difference named only what it would lose): a version that would turn a measured or hand-set nozzle into the exact factory seed is refused (`history_restore_measured_to_seed`). The cost, for you to decide: **no route puts the factory seed back**, so hand-editing `nozzle-calibration.json` is the only way back to it. Say if a restore should be allowed to, with the question naming the nozzle.
5. **A cycle.json restore refreshes the Z timing model in memory** and nothing else; a restore of a feeders file does not touch what a run already loaded (a run is refused anyway).
6. **The history is gitignored.** **[Corrected 2026-11-11 (H2): it IS in the journal's daily configuration archive now, with `jobs/`.]** The archive is on the same disk unless `backup_mirror_dir` is set; copy it off the machine PC as well.
7. **The bounds are chosen, not measured** (512 KiB read, 512 KiB per list call, 256 KiB and 6000 values per comparison): a list of a long history of a big job fills in its counts over several reloads. Say if a slower first list is preferred to a partial one, or measure on the PC.
8. **A rename leaves the history under the old name** (above): say if the history should follow the job.

⚠ **Residuals, unchanged and not softened:** the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced
travel limit (the soft limits live only in this host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven. History is data: it keeps what was written and says nothing about whether it was right.

## Storage durability of the saved files (H2, 2026-11-11: «a saved position stays until the user changes or recalibrates it», the storage half)

**What this is for.** The owner's rule is that a position he saved (a taught feeder, a measured nozzle offset, a taught board origin, a named job) stays until he changes or recalibrates it. P1 made the frame stable, P2 made the job survive a reload and P3 kept every version. **H2 is about the disk**: what a damaged file, a missing file, a refused swap, a power cut in the middle of a write or a dead drive does to those files. It **moves nothing, energises nothing and sends no datagram to any machine address**; it reads and writes files in the server's folder and in the backup folder and nothing else, and it was **not run on the machine** (tests below).

| # | what was wrong | what H2 does | what it does **not** do |
|---|---|---|---|
| 1 | a `machine-state.json` that did not parse loaded the code defaults, and the **first save** (at once, then every 30 s) wrote those defaults over it; the swap kept the damaged bytes as the one `.bak`, which the next save replaced too, and the **last good `.bak`** went out with the first swap. A file that was *missing* with a `.bak` beside it lost that `.bak` the same way | keeps the original bytes **once, before the first write**, as `machine-state.json.unreadable-<12 hex of the sha256>` (and the `.bak` beside it as `….bak.unreadable-<12 hex>`) with `Save-UnreadableDataCopy`; no later save ever replaces such a name; the copy's name is in the `config.file_unreadable` journal row (`copy`, `bak_copy`) and the page's «load problems» banner names the file; a copy that cannot be made **refuses the write** (retried at the next sync). The calibration block of the loader is guarded like the gantry block: a file with no `calibration` section no longer throws | **no history target for this file, no restore route, no «acknowledge» latch.** `machine-state.json` is rewritten every second by the server, so a live restore would be overwritten at once; the journal already versions its configuration sections. **Getting the file back is copying a kept `.unreadable-…` file over it by hand with the server stopped.** It says nothing about whether the values were right |
| 2 | `Write-CalibFile` wrote with `WriteAllBytes` and one `File.Replace`: no flush to the disk, and the instant the journal service's config watcher (Python's `open()` does not share DELETE) or an antivirus scan held the file failed a calibration save | writes the temporary through a `FileStream` opened **WriteThrough**, `Flush()` and `Flush($true)` where the runtime has the overload (looked for, never assumed), and **tries the swap four times on an `IOException` or an `UnauthorizedAccessException`, 50 ms apart** (a file another process holds raises either); a flush the disk refuses is not retried. Test seams for a transient lock and a failed flush, and `$script:calibLastFlush` records which flush was done (nothing, the stream's, the disk's) so a test can tell a flush that was skipped from one that happened | it does **not** change the fixed `.tmp` / `.restore.tmp` names, the `.bak`, the `.unreadable` keep or the legacy copy (`Read-CalibFile` relies on a `.tmp` or `.bak` beside a missing file), and it is not a promise: a lock held for more than ~150 ms still refuses the save with its reason and the old file stands |
| 3 | with a position file **and its `.bak` gone**, `Read-CalibFile`, `Read-DataFile` (feeders, cycle) and the working-job loader answered «missing, nothing beside it» and **seeded the factory or empty content as a fresh state** while every taught value sat in `data-history/` | a non-empty `data-history/<file>/` and a kept `<file>.unreadable*` count as «a copy beside it»: the file is **refused, not seeded**, and the Persian refusal says **History → restore is the way back**; the restore is exempt (it has to be able to make the file again). A fresh install (nothing beside, no history) still reads as defaults | it does not restore anything by itself, and it counts a version only when its name is a real `<UTC stamp>-<reason>.json` (the rule the history's own list uses): a folder holding only foreign files is not a way back |
| 4 | the newest 100 + the newest copy of each of 60 days: after more than 100 autosaves in one UTC day the **first state of that day** (the file as the previous day ended) was pruned, and nothing protected the copies a restore or a delete had made | `Get-HistoryPrunePlan` also keeps the **oldest copy of each UTC day of the window**, and **every copy whose reason is not a routine one** (`before-restore-*`, `restore-*`, `deleted`, and any other reason the routine list does not name), see «Pruning» | it is a pure function and **no caller changed**; a routine copy older than 60 days that is neither newest nor oldest of its day and not among the newest 100 is still deleted for good |
| 5 | the daily configuration archive listed `job.json` and `job.json.bak` only: named jobs, `jobs/.kept/`, `jobs/.last.json` and the whole `data-history/` were in no backup, so **a disk that dies took the named jobs and every version with it** | `config-YYYYMMDD.zip` now carries `jobs/` (named jobs, their `.bak`, `.kept/`, `.last.json`) and `data-history/` (recursive), **each file with its own sha256 line in the `MANIFEST`**, names stored as UTF-8 (a Persian job name is a Persian member name), up to **256 MiB of file content**, **in the order the cap keeps things: the versions of the three small position files the owner taught (`data-history/feeders.json/`, `cycle.json/`, `nozzle-calibration.json/`) first, then the named jobs, then every other version (`data-history/job.json/`, `data-history/jobs/<name>/`), each newest first**; past the cap the files that come last are left out (a file that does not fit never stops a smaller one behind it), and the `MANIFEST` **says so in a `# TRUNCATED` line** (how many files, how many bytes, the order, which) and the backup reports stage `config` failed, and the page says so in Persian and that a second «backup now» does not clear it. The server's half-written temporary files (`.<name>.<guid>.tmp`, `<name>.<guid>.rename`) are never archived | it is **not watched** (`journal_service.WATCHED` is unchanged: no history copy becomes a `config.file_changed` row); it is **not an off-machine copy**: the archive is on the same disk unless `backup_mirror_dir` is set, in which case the mirror gets the same file. **The kept `….unreadable-…` copies beside the fixed files (`machine-state.json.unreadable-…`, `feeders.json.unreadable-…`, …) are not in it** (only `jobs/.kept/`, inside a folder it takes, is): evidence on the same disk as the file it came from |

### The five, in the order they matter on a bad day

1. **A position file the server cannot read is never written over, and never quietly forgotten.** `machine-state.json` (above), `nozzle-calibration.json`, `feeders.json`, `cycle.json` and `job.json` each keep the bytes the server could not use under a `.unreadable-<hash>` name that no later write replaces. The three position readers refuse to seed over a missing file when anything of it is left, **and a version in `data-history/` is something**: the refusal tells the operator, in Persian, what was found (`.bak`, a kept copy, N versions) and that **History → restore** is the way back.
2. **The swap of a calibration is as strong as the others.** `Write-JsonAtomic` (feeders, cycle, machine-state), `Write-JobBytesAtomic` (jobs) and `Write-HistoryBytes` (history) already wrote through a `FileStream` with a flush and retried the swap; `Write-CalibFile` was the one that did not.
3. **The history keeps what a person would reach for**: the file as yesterday ended, and every copy a restore or a delete made (no route lets an operator give a reason of his own today; a reason the routine list does not name is kept all the same, until somebody decides it is routine).
4. **The archive has the folders.** A disk failure is answered from `config-YYYYMMDD.zip`: unzip it into the server's folder and the named jobs and the history are back as the `MANIFEST` lists them (`sha256sum -c MANIFEST` checks every member; the `#` lines say what was absent, what did not parse, what was unreadable, what vanished while the archive was written and what the cap cut).
5. **A cut is a failure, not a quiet success.** An archive missing positions must not pass for a whole one: a file that stays unreadable (a sharing violation), a folder that cannot be listed and a cap that left files out are each a stage-`config` failure in the backup report and a `backup.failed` journal row, with the first twenty names (the `MANIFEST` has every one); the verified database copy next to it still counts as made.

### Recorded non-goals (decided, with the reason)

- **The four atomic writers are not merged into one function.** `Write-JsonAtomic` (a dotted temporary, `-Backup`, strict value checks), `Write-CalibFile` (a **fixed** `.tmp`, because `Read-CalibFile` reads a `.tmp` beside a missing file as «copy it back, do not seed»; a `.restore.tmp` of its own; `.unreadable` keep; the legacy copy), `Write-JobBytesAtomic` (a dotted temporary, `.bak` per call, used for jobs and `.kept`) and `Write-HistoryBytes` (a **create-only** move that refuses a taken name) differ in their temporary names, their backups and their refusals. A merge would change at least one of them while claiming to change none, in code that decides whether a taught position survives a power cut. They now share the strength that matters (a `WriteThrough` stream, a flush, a retried swap) and keep their differences.
- **`machine-state.json` has no history, no restore route and no acknowledge latch** (row 1). A restore route would put back a file the server rewrites whenever its content changes and at least every 30 s (`Save-MachineState`); the kept `.unreadable` copy and the journal's own version archive are the way back.
- **The export is not the backup.** It covers four files only (see «Export»); named jobs and `machine-state.json` are in the archive; **import is still not built**.
- **`jobs/` is not watched** by the journal service (a named job is written by an explicit save, and is in the next daily archive as it then is).
- **The cap is a choice, not a measurement** (256 MiB of content for both folders together). It is there for a runaway folder, not for normal use: at the file sizes the tests use, 100 + 120 routine copies of each of four files and a few hundred jobs come to a few megabytes. **The sizes on the machine PC were not measured.** Thirty daily archives are kept, so a folder at the cap would mean up to 30 × 256 MiB on the backup disk.

### What it reads, what it writes, what it moves

| | |
|---|---|
| reads | the position files and their `.bak` / `.unreadable*` copies and `data-history/**` (to count, to keep, to archive) |
| writes | `<file>.unreadable-<hash>` copies (machine-state first), the daily `config-YYYYMMDD.zip` and its `.sha256`, and a mirror copy of both when `backup_mirror_dir` is set; nothing in `data-history/` or `jobs/` is changed by the backup |
| moves | **nothing**: no gantry, nozzle, valve, feeder or conveyor, no ZMC call, no UDP datagram to `:1000` or `:2000` |

### Tests

`scripts/test_state_file.ps1` section 11 (the keep: corrupt file, missing file with a `.bak`, a second start, a copy that cannot be made refuses the write, the calibration block null-guard), `scripts/test_calibration_file.ps1` (the guard with each kind of copy beside it, the durability: a transient lock retried, four failures refused, a failed flush refused, the `.tmp` names unchanged), `scripts/test_cycle_data.ps1` (8h) and `scripts/test_job_store.ps1` (9h) (the guard per file kind: history alone, a kept copy alone, nothing beside, the restore exemption), `scripts/test_history_store.ps1` (the prune plan: oldest of day, protected reasons, «never the only copy», a random-scenario invariant), `scripts/test_journal_store.py` (a named job and a history copy in the archive with the right hash, a Persian name, the cap and its `MANIFEST` line, a file over the cap that is never opened, a missing folder, an unreadable file, a file held for an instant, a vanished file, a folder that cannot be listed, a link, a name with any line-breaking character (`\n`, `\r`, U+2028, a vertical tab, U+0085) and a folder or a stat error whose text holds one, a file time outside the zip's 1980 to 2107, the order of the cap, the mirror, and the table of this document in both directions), `scripts/test_config_archive_table.mjs` (the same table against `CONFIG_FILES` and `CONFIG_TREES`, read as text; it is in the runner, the Python suite is not), `scripts/test_journal_service.py` (the folders are not watched) and the page tests (`test_job_page.mjs`, `test_teach_page.mjs`, `test_history_page.mjs`: the refusal sentences, the banner, the card's statement); and `scripts/test_frame_identity.ps1`, whose fixture reset now removes `data-history/` with the files (the first full run found it failing: it had read «the file is gone» as a fresh install, which is what the guard now refuses).

### Decisions and assumptions taken for hamed (H2)

1. **A copy that cannot be made refuses the write of `machine-state.json`** (it is retried at the next sync). The file was already unreadable, so a refused write loses nothing the server held; the alternative (write anyway) is exactly the loss this step is about. Say if a full disk should be allowed to stop the state file for a minute.
2. **The cap is 256 MiB of content and what it drops first is the other versions, then the jobs, then the versions of the three taught files** (the order is `_tree_class` in `journal_store.py`: the versions of `feeders.json`, `cycle.json` and `nozzle-calibration.json`, the named jobs, every other version; each newest first). The first draft took the jobs first and so cut the history of the taught files first; the taught files' versions are the smallest and the most precious. Say if a different order or number is wanted.
3. **`tick` and `stop` are counted as routine reasons** (the two internal routes the journal names), so they do not pile up as «decided» copies. Every other reason that is not `api-…`, `run-first-done` or `write` is kept for good; if the server learns a new routine reason that is not named `api-…`, this list is where it must be added.
4. **Nothing here puts the archive off the machine PC.** Name `backup_mirror_dir` (the journal's health says it is unset) and copy it somewhere else as well.

⚠ **Residuals, unchanged and not softened:** the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in this host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven. Storage durability keeps what was written. It says nothing about whether a position was right, and none of it is a safety function.

## The bottom camera's centre: its frame, the verdict shown about it, a fiducial correction that goes stale, and the demonstration page (H3, 2026-11-11: «a position he saved stays until he changes or recalibrates it»)

**What this is for.** `bottom_camera_center` (in `nozzle-calibration.json`) is the gantry position with nozzle 1's axis on the bottom camera's image centre. It is a **gantry coordinate**, so it belongs to the frame (the datum) it was taught in; every other nozzle's offset is worked out from it and `move-to-bottom-cam` drives to it. P1 made the frame a stable identity and wrote the one comparison; `set-cam-center` and `apply-offsets` stamped the centre, but the page's whole-file save wrote it **with no stamp**. H3 stamps it on that writer too, **shows** the verdict where it matters, and does two small things next to it. It **moves nothing, energises nothing and sends no datagram to any machine address**: no hardware changed, no server was started against hardware, nothing was run on the machine, and the head board is out for repair, so nothing here touches Z, rotation or vacuum.

### Who writes the centre, and what each stores

| writer | what it stores in the centre | what it does **not** do |
|---|---|---|
| `POST /api/calibration/set-cam-center` | the gantry counter, `datum_id` and `datum_source` **of the datum in force** (the source is `null` when none is known, never an empty text) | does not run when no datum is set (it refuses, as before) |
| `POST /api/calibration/apply-offsets` | the **body's** `datum_id` (the measurement session's datum, which is not necessarily the one in force now) and the body's `datum_source` when it names one; no stamp when the body names none | does not take the datum in force instead; refuses a `datum_source` that is not text before anything is written |
| `POST /api/calibration/save` (the wizard's step 2b, the hand calibration) | **the server decides**, `Update-CalibCentreStamp`, and a datum counts as **in force only while `datum_set` is true** (`Get-DatumInForce`: the server never clears `datum_id`, a STOP, a Disarm or a ZMC reconnect only set `datum_set` false, so the id alone names a datum that WAS in force). Numbers **unchanged** (to a nanometre): the **stored** stamp, whatever the body carries. Numbers **changed** and the body's centre carries **no stamp** and is **set by the operator** (what the page always sends: a new object): the datum in force now, id and source. Numbers changed and the centre carries **any stamp of its own** (the stored one, another one, or only a source): **unsigned** (a copy of an older centre: a stale tab or a hand-made request, which cannot be vouched for, and is never stamped current). Numbers that are not both finite, a **placeholder** (not set by the operator), or no datum in force: **unsigned** | a page that omits the fields cannot erase a stamp and one that forges them cannot invent one; nothing is refused for any of this and no number is changed. A body with **no usable centre object** is saved as it is (the file then holds none): when the file held a taught centre that is **named** (`centre_dropped`), not refused |
| the factory seed (`/api/calibration/get` with no file) | a placeholder centre (`x_mm` 210, `y_mm` 55, `set_by_operator` false) with no stamp; the card says it is not set | is not a taught centre (the page's line says so instead of naming a frame) |

The save's answer carries `centre_stamp` (`action`: `none`, `kept`, `stamped`, `unsigned` or `cleared`; `datum_id`; `datum_source`; `why`; `centre_dropped`), and the machine's last message names a stamp, an unsigned store or a dropped centre. The page adopts `centre_stamp`, so its copy of the centre is what the server stored. **Every writer stamps what it knows and stores the centre unsigned when it does not know** (the three cases above, a body of `apply-offsets` with no datum, and a save made with no datum in force): a stamp is never invented to make the file look complete.

### The verdict

`Get-BottomCamFrame` (server) and `bcfFrame` (page, the pure `BCF` block after the `DFR` block) answer one of four words, **by calling the shared comparison** (`Get-DatumFrameVerdict` / `datumFrameVerdict`, held equal by `scripts/fixtures/datum_frame_cases.json`; the page test forbids comparing datum ids by hand anywhere outside the `DFR` block):

| frame | when | what the operator is told |
|---|---|---|
| `same` | the centre carries an id and it is the datum in force (or, for a legacy id, the same corner) | «مرکز دوربین پایین با همین مرجع فعلی ثبت شده است»; with a home-switch datum it **also** says the same corner is not the same point and points to the Feeders card for whether **Home's repeatability is measured** (the server's sentence claims neither; the page's line carries the card's own state-aware sentence: not measured, preliminary on N Resets, or measured) |
| `other` | the centre carries an id and the datum in force is another frame | a warning naming **both** frames in plain Persian, and how to teach the centre again |
| `unsigned` | the centre carries **no** id (taught before H3, or stored unsigned by the rules above) | «بدون مهر قاب»: it is used as it is and never refused; the remedy is a **re-teach** (see below) |
| `no_datum` | no datum is in force (`datum_set` false, whatever id the machine still holds) | nothing to compare with |

⚠ **`unsigned` means two different things, told apart by `frame` and `how`:** the boolean `unsigned` is true both for a centre with **no stamp at all** (`frame` `unsigned`, `how` `unstamped`: «بدون مهر قاب», the frame is unknown) and for a legacy random home-switch id (`frame` `same`, `how` `same_unsigned`: «بدون امضا», the frame is taken as the same). A script must read `frame` and `how`, never `unsigned` alone; the legacy sentence says it is not the no-stamp case.

⚠ **The remedy is a re-teach, never a re-stamp.** The only way to stamp an existing centre is «⌂ ثبت مرکز دوربین», which **replaces the saved centre with where the gantry stands now**. So the card, the question and the server's sentence all say: first bring nozzle 1's tip to the centre of the bottom-camera image with the jog, then press it (one shared sentence, `bcf_texts_fa.reteach` in the fixture), and the button's own question says the same and that «لغو» sends nothing. Every machine file taught before H3 shows the unsigned line permanently; it says it is used as it is, and nothing nudges the operator to press the button with the gantry somewhere else.
⚠ **The empty id is handled before the shared comparison**, on both sides. `Get-DatumFrameVerdict` says `other_source` / `other` for a record with no id (right for a feeder, where an unstamped record is not a taught one); for the centre that answer would turn every file taught before H3 into «another frame» and every move into a question that means nothing. A centre with no stamp is `unsigned`, `other` is false, and **nothing is asked**.

**`move-to-bottom-cam` carries the verdict** in its answer as `bottom_cam_frame` (`frame`, `how`, `same`, `other`, `unsigned`, `why`, `centre_datum_id`, `centre_datum_source`, `datum_id`, `datum_source` and `frame_fa`, the Persian sentence), computed **before** anything moves and carried by a **copy** of the machine state, so the machine's own state never holds it and `machineState.last` (which the page parses for «Z NOT lowered») is untouched. A refusal (out of limits, not armed, a restarted head) carries no verdict. **The route moves exactly as it did: no refusal was added for any frame, no target is clamped, shifted or re-based.** The server's answers have been English so far; `frame_fa` is its first Persian sentence, and the page builds its own question from the same shared tables, so the two cannot drift without a fixture row failing (`centre_cases`, `source_names_fa`).

### The page

- A line under the «⌂ ثبت مرکز دوربین» row (`#bcfStatus`) says which frame the centre was taught in, redrawn whenever the calibration is read **and** whenever a status poll shows the datum in force changed (each checked alone by the test).
- **One question, before the move or the write, for a centre of another frame only:** «go to the bottom camera» (`moveToBottomCamRun`), the wizard's step 3 for a nozzle other than 1 (`wizNozzleOverBottomRun`, before the gantry moves) and the hand calibration's save of a nozzle other than 1 (`saveCurrentCalibration`: the frame warning is folded into the question it already asked, so it is still one). The text names both frames and says what «تأیید» does **at that call site** (each passes its own kind): the move says the gantry goes to the point worked out from the centre, **centre minus the nozzle's offset** (the centre itself for nozzle 1), and writes nothing; the wizard says it goes to that start point and, after centring, works out and SAVES the offset; the hand save says it works out and saves the offset and moves nothing. «لغو» sends nothing and writes nothing, and a move or a wizard question ends with a hand on the E-Stop; «تأیید» does exactly what the page did before.
- The wizard's step 3 and the hand save ask only for a nozzle other than 1 (nozzle 1's step is the one that re-teaches the centre); the move asks for **any** nozzle, nozzle 1 included (offset 0: the target is the stored centre itself). The test runs the questions for nozzles 1, 2, 3 and the last one. The VCAL block's `apply-offsets` body is unchanged (its tests pin the bodies), so a centre it writes carries the session's id and no source.
- The status line says **«not read»**, never «not set», while the calibration has not been read or its read was **refused** (an unreadable file: the toast is shown, and the line then says it does not know, even if the page holds an older copy). A file that was read and holds no centre says it is not set.
- «⌂ ثبت مرکز دوربین» asks: «Is the gantry's present position to be saved as the base coordinate? This replaces the saved centre; confirm only when nozzle 1's tip is exactly on the middle of the bottom-camera image.» «Cancel» sends nothing.

### A fiducial correction goes stale when the board is moved under it

`fidResult` (the marks' correction, with the time it was read and the datum it was read under) is cleared by: the board origin taught again, the axis flips changed, a **real** change of the panel (setting the same values again keeps it), a mark changed, the way of reading changed, and, **added by H3, the conveyor taking the board in or out and a rail's width adjusted**. The last two call `clearFidResult` **before** the request is sent (the command may have moved the board even if the answer is lost) and only when there is something to clear. The card's badge and statistics show when the marks were read («خوانده شد ✓ <time>», «زمان خواندن»; a stored time that is not a date says «نامعلوم»), and the «position confirmed» log line says «با اصلاح مارک (خوانده‌شده <time>)» when a correction was in force. **There is no age threshold and no new refusal**: a correction is forgotten because something made it untrue, not because a clock ran out.

### The demonstration page

`webui/placement-studio.html` (served at `/legacy`, linked from the operator console) is the camera tab's own demonstration: a sample component list and a drawn board, **not connected to the machine**. It carries a Persian banner at the top of the window saying so (no connection, nothing sent, invented numbers, use `index.html`). The banner and the page's own header sit in **one sticky wrapper** and the banner **takes the height its text needs** (no fixed height, no `overflow:hidden`, no height written down anywhere), so on a narrow window the sentence wraps and none of it is cut; the console's link is labelled «نمایشی، بدون اتصال به دستگاه». It was not deleted and its parser was **not ported** (it keeps its old naive `parseCSV`; the hardened reader is in `index.html`).

### What it does **not** do

- ⚠ The stamp is the datum in force **when the server received the save**, not when the gantry was read.
- ⚠ **A stale tab with no stamp of its own is stamped current**: a tab that loaded a file whose centre was unsigned, saving OLD numbers over a newer centre, cannot be told from a re-teach. A stale tab whose copy carries **any** stamp (the old one, or the stored one) is detected: a changed centre that carries a stamp is stored **unsigned**, never stamped current. (An earlier draft stamped the carried-the-stored-stamp case current, and said the stale tab was detected; that was wrong and is corrected.) Closing the first case needs a version token on the file, which is not built.
- ⚠ **A body with no usable centre object drops a taught centre from the file** (it is saved as it always was). It is named in the answer and the last message (`centre_dropped`), not refused and not carried over.
- ⚠ **Other consumers of the centre use it with no verdict:** the camera service's part-check station (`vision_session.py`, centre minus the nozzle's seed offset) and the 0201 plans fed from the page's copy of the calibration drive the gantry from the centre and show no frame verdict or question. Only `move-to-bottom-cam` and the page's own writers are covered here.
- ⚠ «Same frame» is the same Home corner. Home's repeatability is NOT MEASURED.
- ⚠ A stamp says which frame, not that the centre is right; it does not re-measure anything.
- ⚠ The question is the page's: a script that posts straight to `move-to-bottom-cam` is not asked and receives the verdict in the answer. **No move is gated on a frame.**
- ⚠ Forgetting a correction proves nothing about one that was not forgotten (a board moved by hand is not detected).
- ⚠ The demonstration banner informs a person and stops nobody.

### Tests

`scripts/test_calibration_file.ps1` (201 → **279**: the pure verdict against the shared table, the source names, `Get-DatumInForce`, set-cam-center, the save matrix c1–c10 with a cleared datum, a carried stamp of every kind, a placeholder, a non-object centre, a dropped centre and the tolerance's edges, apply-offsets, the move route's verdicts and that none is a refusal, including a source mismatch, the residual comments), `scripts/test_stop_during_waits.ps1` (137 → **140**), `scripts/test_supervision.ps1` (112 → **114**) and `scripts/test_frame_identity.ps1` (229, the three new rows of the shared table); `scripts/test_frame_page.mjs` (133 → **157**, the pure `BCF` block under the same forbidden-globals scan), `scripts/test_vcal_page.mjs` (467 → **518**: every nozzle, each call site's own wording, the status line's redraw key and fallback, the not-read line), and two new files: `scripts/test_fid_stale_page.mjs` (**25**) and `scripts/test_studio_banner.mjs` (**38**). **Mutation checks**, each on a `tar` copy in `/dev/shm`: the first round 62 one-line breakages (60 caught, 2 equivalent: the two guards of `fidAtFa` each hide behind the other, and removing both is caught); the fix round 65 (64 caught on the first run, 1 alive, a grammar check that missed «با «بدون مهر قاب», strengthened and then caught; 0 equivalent). Counts and the lists are in `docs/SAFETY-RESIDUALS.md`, 2026-11-11 (H3) and 2026-11-11 (H3, fix round).

### Decisions and assumptions taken for hamed (H3)

1. **A centre with no stamp is «unsigned», not «another frame».** Asking about every file taught before H3 would be a question with no content, and a question that is always asked is clicked through. It is shown on the card and in the answer, and re-teaching stamps it. Say if an unsigned centre should be asked about once.
2. **The verdict is shown, never a refusal, never a re-basing** (P1's rule, kept). The only gate on `move-to-bottom-cam` is still the ones it had.
3. **The server, not the page, stamps.** The page sends the centre unstamped and adopts what the server stored; the stamp is the datum in force when the request arrived.
4. **A stale tab with no stamp is stamped current** (the residual above). Say if the calibration file should carry a version the page must send back.
5. **No age threshold on the fiducial correction.** Say if a correction older than some time should be asked about.
6. **The server's first Persian sentence is `frame_fa`.** Say if the server's answers should stay English and the page alone should phrase the verdict.
7. **The studio page is kept and labelled, not deleted and not ported.** Say if it should be removed from the console, or given the hardened reader.
8. **A changed centre that carries any stamp is stored unsigned, not stamped current** (fix round). The page never sends a stamp, so a stamp on a changed centre means a copy of an older centre or a hand-made request; stamping it with the datum in force would make an old coordinate read as the current frame. Say if a copy that carries the stored stamp should instead be refused.
9. **A save whose body has no centre object is saved as it is, and the drop is named** (`centre_dropped`, the machine's last message), not refused and not carried. Say if the server should carry the stored centre into such a body, or refuse it.
10. **The fiducial correction is cleared first when the conveyor or a rail command is sent**, even if the server then refuses it (the log says so). Say if it should be kept when the answer is a visible refusal.

⚠ **Residuals, unchanged and not softened:** the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in this host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven. **Not verified:** a real browser, Windows PowerShell 5.1, the machine, and a native reading of the Persian wording.

## The board side: placement import, board-reach per part, the nozzle route test (S4, 2026-11-11)

The owner (2026-11-11): the head board is out for repair, so the machine works with the gantry (X/Y) and the top camera only; everything is built and tested offline, against fixtures and
simulators. **Nothing here was run against the machine.** S4 is three pieces of the page (`webui/index.html`: the `IMP`, `REACH` and `NRT` blocks, plus a small addition to the `TIPGO` block) and
**no server change**: no route, no file, no refusal code, no journal kind and no datagram was added.

### What each piece reads, writes and moves

| Piece | Reads | Writes | Moves / sends |
|---|---|---|---|
| Placement import («وارد کردن» card) | the file the operator picked or dropped (in the browser; the file never goes to the server) | **nothing itself.** On «وارد کردن» it replaces the page's list of parts, the selection and the job's name; the job's own autosave (P2) is the only writer of `job.json`, and P3's history copies the version it replaces | nothing |
| Board-reach column («گانتری روی برد») | `GET /api/calibration/get` and `GET /api/cycle/data` (the REACH block's own read), the soft limits of `/api/status`, the job's origin, flips, panel and marks | nothing | nothing |
| Nozzle route test card («تست مسیر نازل روی برد») | the same reads as above, `GET /api/nozzle/tip-preview` (via `tpvAsk`, only on «نمایش نوک (بدون حرکت)», and `tpvGet` inside a move) | **nothing.** Its results and the «با چشم» answers are in the page's memory (`NRT.steps`) and are dropped when the page reloads, when the list of parts is replaced, and on «پاک‌کردن نتیجه‌ها». The job bar's autosave sees no change | only the existing **`POST /api/nozzle/go-tip`**, one per click, through the TIPGO block's `tipGoPartRun`; no Z, no rotation, no valve, no vacuum, no feeder, no conveyor |

Nothing of the three is written to `feeders.json`, `cycle.json` or `nozzle-calibration.json`, and nothing predicted is shown as taught: the page says **PREDICTED** (the arithmetic of `nozzle-calibration.json`, the taught origin and the marks), **READ** (the controller's counter after a move), **LOOKED AT** (the operator's opinion) and, for an offset that is the factory seed, «آفست کارخانه، اندازه‌گیری نشده». Nothing in S4 is TAUGHT or MEASURED.

### The import: what it accepts and what it refuses

The parser is the pure `impParse(text, opts)` (the text between the `IMP PURE` markers, run alone in an empty vm by `scripts/test_placement_import.mjs`; it names no page global, network, clock or storage). Answer: the rows in **millimetres**, every refused row with its **line number**, the detected delimiter, header line, column mapping, unit and decimal mark, duplicate references, counts and a sample.

- **Delimiter:** comma, semicolon, tab or a run of white space (KiCad `.pos`), detected and correctable. Quotes follow RFC 4180 (a delimiter, a doubled quote or a line break inside quotes); a quote left open is reported with its line, not swallowed into the rest of the file. `#` comment lines are skipped and counted.
- **Columns:** matched by header **synonym** (KiCad `.pos` and CSV, Altium, EasyEDA / JLC, generic). The reference, X and Y must be named by the header or chosen by the operator in the preview; **no column is guessed from its position**. Choosing another delimiter forgets the corrections made for the old columns.
- **Unit:** mm, mil or inch, from the header or the file's own comment where the file says one, otherwise «پیش‌فرض: در فایل نیامده» (mm, said in a warning); **the operator can always choose**, and a choice that disagrees with the file is said. Conflicting hints in the file (a header that gives X in mm and Y in mil, or a header and a comment that disagree) are refused until the operator chooses. A cell that carries its own unit (`10mil`) is read in **its own** unit and the preview says so with the lines (a warning), because that overrides the unit taken for the file. Mil and inch are converted to 0.1 µm. The default unit is **not a gate** (decision 6 below); the page warns when the size the unit gives is bigger than the gantry's soft travel in **either** direction or under 5 mm across.
- **Decimal mark:** dot or comma, inferred from the file's numbers only when it is unambiguous; a comma that could be a thousands mark is not taken for a decimal point unless the operator says so.
- **Rows:** a row whose X or Y is not a number (empty, text, `NaN`, two decimal marks) is **refused and left out, never read as 0** (a cell may carry its own unit suffix, `mm`, `mil`, `in` or `"`, which is honoured for that cell); so are a row shorter than the columns it needs, a reference or package longer than 64 characters, a coordinate beyond ±10000 mm and an angle beyond ±360° (the run plan's own limits, so a row is not accepted here only to be refused at the run check). The angle may carry a degree sign or word (`90°`, `-45 deg`) and nothing else (`90mm` is refused as an angle). A quote that is never closed refuses the row it opens on and **says how many lines went into it** (the line itself and every non-empty line after it to the end of the file: none of them is read). A **duplicate reference designator** is reported with its lines (both rows are kept; the run plan's own check in `buildRunPlan`, «نام تکراری: …», refuses a duplicate name before a plan is built). A missing package is «SMD», as before, counted and said in a warning. **Bottom** is an exact match of the layer cell (`bottom`, `bot`, `b`, `b.cu`, `back`, `bottomlayer`), not any word that contains «bot»; an unreadable layer cell is a row error. **Fiducial rows** (a reference starting `fid`, `fiducial` or `mark`, or a package of that kind) are recognised as today: taken off the placement list, and used for the board's marks only when the operator ticks the box.
- **Preview before replacing.** Nothing of the job changes until «وارد کردن ... قطعه و جایگزین کردن چیدمان». The preview shows the detected mapping, delimiter, unit and decimal mark (each correctable), counts (data rows, importable, top, bottom, marks, refused), the refused rows with their lines, duplicates, the size of the board the points span (and a warning when the unit would make it bigger than the machine's travel), and a sample. Rows with errors are never imported; **the button stays off until the operator ticks «می‌دانم N ردیف خطادار وارد نمی‌شود»** (and that tick belongs to **which** rows are refused, by line and reason, not to how many: another unit, decimal mark or column that refuses a different row takes the tick back even when the count is the same).
- **What replaces what (P2 and P3, respected).** The preview says «جایگزین چیدمان فعلی می‌شود؛ نسخهٔ قبلی در تاریخچه می‌ماند» **only when it is true** (`impHistoryState`: the job's autosave is on and nothing stands in its way). On a page with nothing in it there is no version to keep, so it says «چیدمان فعلی خالی است؛ چیزی جایگزین نمی‌شود و نسخهٔ قبلی‌ای هم نیست.» instead. Otherwise it says why not (autosave held, failing, not yet booted, a run keeps the server from writing), and the import asks before replacing a layout that is not on the disk. Before replacing, an unsaved change is flushed through the job's own autosave (`jobFlushSoon`, `jobIdle`); the replacement itself is synchronous and runs with the job bar busy (`JOB.op`), so the autosave cannot write a half-replaced list; a job action that takes `JOB.op` while the import waits for the flush stops the import (nothing is replaced under it), and the lock is released even when the replacement throws. Import adds **no second writer**; it uses the dirty-marking (`jobDirtyNow`) and the autosave-hold mechanisms of P2.
- **What it never touches** unless the operator ticks a box: the **board origin and its frame**, the **flips**, the **panel**, the marks' taught positions, every feeder value and every nozzle value. The two boxes: «مارک‌های برد را از ردیف‌های مارک (فیدوشیال) فایل بگیر (دو تای دورتر از هم)» (starts ticked only when the file has fiducial rows and no mark is defined, which is what the old import did where that harms nothing) and «فیدر و نازل قطعه‌های هم‌نام … را از چیدمان فعلی نگه دار» (carries the feeder and nozzle of a part with the same reference, value and package; always starts unticked). A part's feeder and nozzle are otherwise left empty: **they are never guessed**.
- **Fixtures** (`scripts/fixtures/placement/`): `kicad.pos`, `kicad.csv`, `altium.csv`, `jlc.csv`, `mils.csv`, `tab.tsv`, `quotes.csv`, `semicolon-comma-decimal.csv`, `broken.csv` and `unterminated.csv`. No feature is built around one board file; the tests generate other shapes.

### The board-reach column

For a part with a nozzle, on each placed board of the panel: `P` is the page's own board-to-machine point (`boardToMachine`: origin, flips, panel offset, and the fiducial correction when one was read), rounded to the micron the way the run plan hands it to the server (`reachPlanR3`); the gantry would have to stand at `G = P − top_link − offset_n` (`reachCompute`, **the one function the feeder pairs use**), and the soft limits are inclusive. The verdict over the panel is the worst board's. States: **reachable** (`✓ می‌رسد`, with «آفست کارخانه» when the offset is the factory seed), **outside the soft limits** (the limit missed by most, its axis and side and the shortfall in mm; which boards, when more than one), **unknown** with the reason (no origin, calibration not read, calibration in an old frame, no `top_link`, no limits, no offset for the nozzle, a coordinate that is not a number, no board active) and **not judged** (left out, bottom layer, no nozzle yet). A part's `x` or `y` that is `null`, an empty string or a numeric string is **unknown, not 0** (found by the tests of S4: it used to be added as 0 by `boardToMachine`). **«می‌رسد» is not green**: green is what the page paints for a thing that was checked, so the cell is in the neutral text colour (`reach-ok`) and its words say «(پیش‌بینی)» (with «· آفست کارخانه» when the offset is the factory seed). **The mark does not check the origin's frame**: when the origin was taught in another frame or without one, its tooltip and the route test card say so (`reachFrameNote`) and block nothing; the move itself asks (`jobUseGate`). The cell is one `<span>` with a title; it has no button and no handler, and it refuses nothing: the assignment lists and the run check are what refuse. The count of parts out of reach is shown next to the table's other counts.

The run plan rounds `G` to the micron and the go-tip move does not; for some targets that is one 2-micron pulse (measured and pinned by H1: see «The gantry point `G` has two roundings», below). The mark is checked against the run plan's own arithmetic: the test builds the run plan for boards near each edge of the travel and requires the mark to agree with the plan's `target_outside_limits` for every point, on both sides, with the nozzle that can and the one that cannot.

### The nozzle route test

The card sits under «تأیید موقعیت قطعه» on the placement tab and has **no static button**; its rows and buttons are drawn from the list. A row is one part of one board: the list is all placed parts in table order, the first part of each nozzle in use, or the parts of one nozzle (`NRT.scope`), on the chosen board of the panel. Each row has the part, the nozzle, the reach mark, the predicted gantry point, the result, «نمایش نوک (بدون حرکت)» (the preview alone) and «بردن نوک نازل».

- **One part per click, no loop.** `nrtGo(i)` is called by a button and by nothing else (a test finds every caller in the page's text); «قطعهٔ بعدی فهرست (یک حرکت)» (`nrtNext`) only picks the first row nothing has been tried for, then calls `nrtGo` once. There is no timer in the block.
- **It is the existing route.** `nrtGoRun` → `tipGoPartRun(c, k, say)` → `tipGoRun`: **the same function** the placement table's «بردن نوک نازل روی این قطعه» runs (`tipGoComponentRun` now calls it too, with the selected copy), so it has the same server preview, the same refusal of a target outside the soft limits (nothing is sent), the same question when the pocket's datum or the nozzle's offset is in doubt (`jobUseGate('move', …)`, once per origin-frame state), **one** `POST /api/nozzle/go-tip`, and the same wait for the controller's counter. A row whose reach mark says «بیرون از حد» is not hidden and not blocked by the card; the route decides, and the answer is the route's own.
- **A move that was sent and not seen to arrive is not «نرفت».** The page marks the moment the POST is issued (`TIPGO.sent`) and clears it only when the server answers with a refusal. A move that does not end on target while it is still set is `sent_unconfirmed`: the row says «فرمان فرستاده شد؛ نتیجه نامعلوم … معلوم نیست گانتری ایستاده است», the counter line says so, and «قطعهٔ بعدی» **refuses to start** while any such step exists. It is cleared by pressing that row again (its arrival is then seen) or by «پاک‌کردن نتیجه‌ها». «نرفت (هیچ فرمانی فرستاده نشد)» is said only when nothing was sent. ⚠ This is the page's belief about its own request: the vendor boards acknowledge nothing and the page cannot know where the gantry is.
- **Results are kept per part, not per name.** A step belongs to the part object (a `WeakMap` id), so two rows with one reference never read each other's answer. The mark's frame note is shown above the list when the origin's frame is not the current one.
- **Honest result.** After a move the row says the controller's counter stood on the target (a READ), shows the server's target next to the page's predicted point and says whether they agree (within 1.5 µm; a difference is a «⚠»), says «آفست این نازل اندازه‌گیری نشده است» for a seed offset, and says when the server's answer to the move was not read. Under it the operator answers **با چشم** («نوک روی قطعه بود» / «نبود» / «نتوانستم تشخیص دهم»): his opinion, one click takes it back, kept in the page's memory only and never counted as a measurement; an «نبود» adds a note on what to check (one nozzle's offset, or the origin, the marks or `top_link` when all are off alike) and **corrects nothing**.
- **A result is not kept when the facts moved.** `nrtMoved` marks a result «قدیمی» when the part's nozzle or the point the page would now send differs from what was sent; the whole memory is dropped when the list of parts is replaced (a different job). A row that is not the part and nozzle its button was drawn for answers «این ردیف دیگر همان نیست» and **sends nothing** (`nrtResolve`).
- **Isolated from the table's selection.** The card takes the part from its own row, not from `selectedIdx`, so selecting another part in the table cannot redirect a move already chosen.
- **A part whose own coordinate is not a number is not sent anywhere** (found and fixed in S4's mutation round, extended in the fix round to every consumer that turns a part's place into a machine point; a real hazard of the route before S4). The guard is `partCoordsAreNumbers`, asked by the tip routes (`tipGoPartTarget`: the card and the table's button), the reach mark, the run plan (`buildRunPlan` builds no plan and says «… قطعه مختصاتش عدد نیست …»), the camera visit (`moveCameraToComponent`: «دوربین حرکت داده نشد»), the single-part preview (`tpvPreviewComponent`) and the AOI tour (`aoiPrepare`); what remains of `boardToMachine`'s callers only draws or reads text (`updateVerifyPanel`, the fiducial reads, which take the marks' own numbers). The first case: `boardToMachine` adds a `null` or an empty string as 0 and a numeric string as text, so a job written by another tool with `x: null` would have sent the gantry to the board's origin and said it was over that part. `tipGoPartTarget` now checks the part's own two numbers first and says «مختصات قطعه عدد نیست… چیزی فرستاده نشد»: nothing is asked of the server, no question is asked, nothing is sent, for the card and for the table's own button alike. It only adds a refusal.
- **Guards it adds:** `pageMotion('nrtGo', …)` (the 0201 card's plan refuses a page routine; `test_vcal_page.mjs` lists it among the page's motion routines), `data-motion` on the two buttons that can move the gantry, refused while a go-tip or a feeder visit is in flight (`TIPGO.busy`, `FDH.visiting`). The TIPGO block keeps its shape: two routes, one `serverFetch`, one POST, no timer and no `innerHTML` (pinned by `test_tip_go_page.mjs`); the only addition is `TIPGO.last`, the facts of the last successful move, which the card reads.

### Decisions left for hamed

1. **The origin check is warn-only, as in P2.** The route test asks the same «go on» question P2 asks about the origin's frame; it never refuses for it. If a stale frame should refuse the test, say so.
2. **The list scopes** (all placed parts, one per nozzle, one nozzle) are a choice made without asking; the first one is the default. «One per nozzle» may be all that is wanted when the question is only «is each nozzle's offset right».
3. **A part marked «بیرون از حد» can still be sent to the route**, which refuses it itself. Say if the card should hide those rows instead.
4. **Import keeps both rows of a duplicate reference** (and says so); `buildRunPlan` refuses duplicates before a plan is built. Say if the import should refuse the file at once.
5. **The marks box** starts ticked only when the file has fiducial rows and no mark is defined, as today. Say if it should always start unticked.
6. **A file that names no unit is read as mm and the import is not blocked.** The preview says so in the format row and in a warning, offers the choice, and warns when the resulting size cannot be right (bigger than the soft travel in either direction, or under 5 mm across); but a mil file whose board happens to fit in mm-sized limits would import 25.4 times too small with only the warning. Say if the unit must be chosen explicitly (a tick, like the refused rows) whenever the file does not name one. Not gated: it would add a click to every KiCad and JLC file, and the guard that decides what the gantry does (the soft limits, the route's preview, the camera) does not depend on it.

⚠ **What S4 does not do.** It does not say the tip is over the part (look at it), does not sense where the board is, does not know the nozzle's offset is right (nozzle 1 is the X/Y reference by definition; the others are factory seeds until measured), and does not touch Z. The server rounds a run plan's `G` to the micron and the go-tip route sends the unrounded point, so a part within about a micron of a limit may be told differently by the mark and by the route (the card reports a difference of more than 1.5 µm; the route's answer is the one that holds). **Residuals, unchanged and not softened:** the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in this host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven. The homing repeatability is NOT MEASURED. The origin's frame is not checked by the mark (it is said, not enforced); the unit is not gated (decision 6); `webui/placement-studio.html` keeps its naive reader; and a `sent_unconfirmed` row is the page's belief about its own request, not a reading of the gantry.

## One rule for «taught», a warning on a teach under a datum that cannot recur, two feeders on one spot, and the G vectors (H1, 2026-11-12: «a position he saved stays until he changes or recalibrates it»)

**What this is for.** The readers of the project each had their own idea of «this feeder is taught»: the run check, the coverage table and the history summary asked for two finite numbers; the visit, the go-to-feeder move, the tip preview and the feeder depth asked only that X was not null; the frame check asked that X and Y were not null; the page asked for each half by hand. A record with an X and no Y was «taught» to some of them and not to others, and a visit to it read the missing Y as 0, which this machine's soft limit (Y from 20 mm) happens to refuse: a refusal by accident of a limit, not by a rule, and for a reason the operator could not read. H1 makes it **one rule** and puts the same rule on the page. It also warns, never refuses, about two things the P1 frame work made visible, and it pins the arithmetic of `G` to one table. **No gate was added or loosened on any motion. One existing refusal, `feeder_not_taught`, now also covers half a position on the visit, go-to-feeder, tip-preview and feeder-depth routes (it tightens four readers that asked only for an X); nothing in this section moves anything; nothing was run against the machine.** The head board is out for repair, so only X/Y and the top camera are touched.

### The rule

`Test-FeederTaught($rec)` (`webui-server.ps1`): a record is taught when its `x_mm` **and** `y_mm` are both finite numbers (`Test-FiniteNumber`, |v| up to 1e6: not a string, not a boolean, not null, not NaN or Infinity). Nothing else: `xy_source` is **not** part of it (a record with both numbers and no source is taught; its source is shown as unknown). `Get-FeederTaughtMissing($rec)` says which half is not there: `""` (taught), `"y"` (an X and no Y), `"x"` (a Y and no X), `"both"` (no record, or neither number).

| Reader | What it does with a record that is not taught |
|---|---|
| run check, `Test-RunPlanAgainst` (every mode: the plan goes to the pockets) | `feeder_not_taught` (a problem), once per feeder |
| coverage table, `Get-NozzleCoverage` | the cell is blank with `feeder_not_taught`; the feeder row shows neither half |
| `Invoke-FeederVisit` («برو ببین») | refused `feeder_not_taught`, nothing sent |
| `Invoke-NozzleGoFeeder` (through `Invoke-NozzleGoTo`) | refused `feeder_not_taught`, nothing sent |
| `Invoke-TipPreview`, feeder branch | refused `feeder_not_taught` (a read: nothing journalled) |
| `Invoke-FeederDepth` | refused `feeder_not_taught`, nothing written |
| `Invoke-FrameCheck` | refused `feeder_not_taught`, nothing recorded |
| `Test-HistoryTaughtXy`, `Get-HistorySummary` | the version's feeder is counted as not taught |
| the page: `fdhTaught` (`fdhTaughtMissing`) | the feeder card, its list, its detail, the guide and the visit button |

The four routes that answer `feeder_not_taught` (frame check, feeder depth, feeder visit, nozzle go-feeder; the tip preview in its own answer) carry **`missing`** (`x`, `y` or `both`) beside the code, and the text names the half: «feeder 5 has a taught X but no taught Y, so it is not taught (half a position is never used) - teach it again». The page (`translateRefusal(msg, code, extra)`) turns `missing` `x` or `y` into the Persian «فقط X دارد و Y ندارد؛ نصف یک موقعیت هرگز به کار نمی‌رود…» (or the Y-only twin) with the server's English under it; `both` is the sentence the code always had. The page also checks the rule **before** it asks for a visit (`fdhVisitRun`): for a feeder with no record or half a record it says so and that nothing was sent, and **no request of any kind reaches the server**. The detail panel of a half record names the half that is missing and shows what the file holds («در فایل: X …»).

**Half a position is refused at USE and never on LOAD.** `Test-FeederRecordShape` does not reject it, so a `feeders.json` (or a restored version of it) with half records still reads, the numbers are kept as they were written, and nothing repairs, drops or «completes» them: the operator teaches the feeder again, which writes both numbers. A string in `x_mm` is another matter: the shape check has always refused it (`feeders_unreadable`), and still does.

**This is not the fit's notion of taught.** The feeder bank's model (`What counts as taught`, in the feeder-bank section above) counts a position into its **fit** only when `xy_source` is `taught_topcam`, so that a number nobody looked at does not pull the fitted line. That is a different question, asked only by the fit and never a gate on use: a record with both numbers and any other source (or none) is **taught** by the rule here (it can be visited, it is in the run plan, it is compared for a shared spot) and is left out of the fit with the warning the model gives.

The page's twin and the server's rule are held equal by `scripts/fixtures/feeder_taught_cases.json` (23 records with the answer, 11 datum rows with the frame answer): `scripts/test_cycle_data.ps1` runs the server's functions against it and `scripts/test_teach_page.mjs` runs the page's.

### The warning on a teach under a datum that cannot recur

A teach stores the point **with the datum in force** (`datum_id`, `datum_source`). A datum from the home switches has a stable id (`sh-` and ten hex digits; P1) that the next Reset from the home switches reproduces, so the point stays «the same frame». A **mark** or a **hand-pushed corner** has an id no Reset can reproduce: after the next Reset the point is shown as taught in another frame (`taught_old_datum`, `other_event`) and has to be taught again. That was always so; nobody was told at the moment of the teach. (A datum from the home switches whose id is the **old random kind**, from before the stable `sh-` id, is a third thing: it cannot be in force on a server that stamps every Reset, but if one were, the verdict `Get-DatumFrameVerdict` gives such a record is the **same frame, called «unsigned»** (`same_unsigned`), not another frame. So the teach says the **id** is the problem (no Reset can confirm it), that the point is taken as the same frame and shown «بدون امضا», and that one Reset gives a stable id: it does not say the point will be shown as taught in another frame.)

`POST /api/feeder/teach` now answers **`frame_stable`** and, when it is false, **`frame_note`**. `frame_stable` is true only when the datum source is `switch_home` **and** the id is a stable one, through `Test-DatumIdStable` (the predicate `Get-DatumFrameVerdict` uses, not a copy): `Test-FeederTeachFrameStable`. The existing `feeder.taught` journal event carries the same flag (no new kind, no new cause). **Nothing is refused and no gate was added.** The page (`fdhTeach`) adds **one line** to the question it already asks (the «replace the taught point?» question, or the guide's «the counter is still on the predicted point» question) when `frame_stable` would be false **and** a home-switch Reset is available (`machineState.switch_home_available`): the datum is named, the next Reset is named, and the advice is to press «⟲ ریست» first; it says that it is only a warning. After the teach the status line is a **warning** (not the plain «done») when the answer says `frame_stable: false`, whether or not a question was asked, and an answer without the field (a server from before H1) is not a warning. The Feeders card status carries the same text.

### Two feeders on one spot

`feeder_spot_shared` (warning, `docs/CYCLE.md`) is raised by `Test-RunPlanAgainst` when two or more feeders **the plan uses** that are taught (the rule above) and taught **in the frame in force** stand within `Get-RunSpotTolMm` (1 mm, inclusive) of each other. It is one finding for the whole plan (`feeders`, `count`, `pairs`, `closest_mm`, `tol_mm`), Persian text in `RUN_FA`. The frame filter is `Get-DatumFrameVerdict`'s `.same`, so a point of another frame is not a neighbour (it is already `taught_old_datum`), a point with no datum recorded is not compared, and with no datum in force nothing is comparable. There is **no teach-side warning**: the Feeders card's guide already refuses a second press on a feeder's point (`fbkTeachGuard`, `fbkSpotHeldBy`).

The comparison is `Get-RunSpotComparable` (the feeders of the plan that are taught, are a feeder number as the page reads one, carry two finite numbers within ±1e6 mm and are in the frame in force: the frame is asked **once per feeder**) and then `Get-RunSpotNear` (plain arithmetic over that list, nearest first then by number). The filter applies to **both sides of a pair**: a feeder taught under another datum is neither a neighbour nor a feeder a neighbour is looked up for, so the number a feeder happens to carry decides nothing (an earlier version filtered only the neighbours, and a stale feeder with the lower number still raised the warning against a current one). The cost is bounded by the feeder count, **not** by a verdict per pair: that version asked the frame verdict for every pair, which measured **about 0.9 s for 80 feeders** on the server's main thread, where a STOP cannot interrupt; the block now takes about 40 to 140 ms for 80 feeders (all on one spot is the slowest case) and asks the stop poll every `poll_every` (50) feeders, like the placements' loop. A STOP carried out meanwhile ends the check (`stopped`, no finding), as everywhere else in the check.

**ONE NUMBER IN TWO PLACES.** The 1 mm is `Get-RunSpotTolMm` (`cycle.ps1`) and `FBK_SPOT_TOL_MM` (`webui/index.html`): a constant of this software, **never a measurement** and not a config key, picked as «the feeders stand at least a tape's width apart». `scripts/fixtures/feeder_spot_cases.json` (31 cases, with `tolerance_mm`; the bound of ±1e6 mm held on both sides) is run against the server's twin by `scripts/test_feeder_spot_parity.ps1` and against the page's by `scripts/test_feeder_spot_page.mjs`; both also hold their constant to the table's number.

### The gantry point `G` has two roundings, and they are one pulse apart for some targets (pinned, not changed)

`G = P − top_link − offset_n`. Three server paths work it out and they do not all round it:

| Path | Arithmetic | Rounded? |
|---|---|---|
| the run plan: `Get-RunGantryPoint` (the plan's limits check, its positions, the cycle's moves) | `tx − top − off` | **to the micron** (`[Math]::Round(x, 3)`, half to even) |
| the tip preview: `Invoke-TipPreview`'s `gantry_target` | `tx − (0 + top + off)` (as `Get-NozzleBoardXy` adds them) | shown to the micron |
| the go-tip move: `Invoke-NozzleGoTo` / `Invoke-NozzleGoFeeder` → `Start-GantryMoveTo` | the same as the preview | **not rounded**: the double goes to `Start-GantryMoveTo`, which makes pulses of it |

The two differ by **at most 0.0005 mm** (half a micron). `Start-GantryMoveTo` turns a target into `Round(x_sign · x · 500)` and `Round(y · 500)` pulses, one pulse being **2 microns**, so the same target is, for a share of targets, **one pulse apart** by the two paths: the micron-rounded value of an **odd** number of microns is a pulse and a half, which `Round` takes to the even pulse, while the unrounded value goes to the nearest. Measured on `scripts/fixtures/g_vectors.json` (1000 rows: 868 of arithmetic and 132 at the soft limits; counted by `scripts/test_g_vectors.ps1`, which fails if the count changes): a target with random digits below the micron splits on one axis in about **23 percent** of the cases (the arithmetic says 25) and so on X or Y in about **41 percent** of targets; a target that is already a whole number of microns splits in about **8 percent** of the axes (23 of 160 targets), **only** at those odd-micron ties, where a floating-point crumb of 1e-13 decides which way a half-pulse goes; and a target in whole 2-micron steps (a point taught from the counter, which counts in pulses of 2 microns) under a calibration in even microns does not split at all. The earlier estimate of «about 9 percent of random targets» matches the **whole-micron** kind of target, not a target with digits below the micron.

**What it means.** A nozzle taken over a feeder by the go button and the same feeder reached by the run are, sometimes, **one pulse (2 microns) apart**. That is small against anything the machine does, and **nobody has measured the repeatability it would be small against**; it says nothing about where a pocket is. **It is not fixed here**, because rounding the go-tip or un-rounding the run changes what a pulse count is for every move already taught, and that is a decision for the owner, not a tidy-up. The shared table is run through `Get-RunGantryPoint` (to the last bit), `Invoke-NozzleGoTo` and `Invoke-TipPreview` (`scripts/test_g_vectors.ps1`), the page's `reachCompute` (`scripts/test_board_reach_page.mjs`) and the planner's `round3` and `ReachFrame::check` (`cargo test -p smt-planner g_vectors`), so the three implementations of the run's `G` cannot drift apart. The placement table's route-test card already reports a difference of more than 1.5 microns between the page's point and the server's target; that report is unchanged.

**At the soft limits the same two roundings decide a verdict (H1 fix round; pinned, not changed).** The soft limits (X 20 to 660, Y 20 to 500 mm on this machine) are **inclusive on every path, but not on the same number**: the run's check (`Test-RunInLimits`) judges the **micron-rounded** `G`; the go-tip's refusal (`Start-GantryMoveTo`, «outside the soft limits») and the tip preview's `soft_limit_problem` (`Get-CycleSoftLimitProblem`) judge the **unrounded** target. So a gantry point **less than half a micron past a limit is accepted by the run's check and refused by the go button** and by the preview: the run may be told «inside» where the go button is told «outside». The group `limit_edge` of the table (132 rows: each of the four limits and a few tenths of a micron either side of it, under three calibrations) records the three server verdicts as a pattern (`limit_edge_pattern`: three letters per row, run, go-tip, preview; `A` accepted, `R` refused) and counts the rows where the run accepts and the go-tip refuses (`limit_edge_split`, 35). `scripts/test_g_vectors.ps1` reaches the go-tip's verdict through the **real** `Start-GantryMoveTo` with its gates stubbed and the ZMC read answering nothing (a target inside the limits ends in «ZMC not answering», nothing was read or sent, nothing can move) and fails if any letter changes; the page's `reachCompute` and the planner's `ReachFrame::check`, which round like the run, are held to the **run's** letter on the same rows. A quarter of a pulse at most; **not fixed**, for the reason above.

### Tests

`scripts/test_cycle_data.ps1` section (28) (the rule table, the four routes' refusals and their `missing`, a half record loads and is restored, the teach's `frame_stable` and note and the journal flag, the shared tables), `scripts/test_frame_identity.ps1` (the frame check refuses half records, over HTTP too), `scripts/test_run_plan.ps1` (the spot warning: below, at and a micron past the tolerance, along Y, three feeders in one finding, another frame, no datum recorded, no datum in force, a feeder the plan does not use, a half record, the three modes; half records for the plan in each mode), `scripts/test_nozzle_coverage.ps1` (half records and a record with no source), `scripts/test_feeder_spot_parity.ps1` and `scripts/test_feeder_spot_page.mjs` (the shared spot table, the constant), `scripts/test_teach_page.mjs` section 7h (the page's rule against the shared table, the visit pre-check with no request, the detail note, `missing` through the five call sites and the «no motion» sentence, the teach's line and status for a mark, a corner, no home-switch Reset, a stable datum, an older server, the guided mode that must keep a warning as a warning, the old-style home-switch id wording), `scripts/test_g_vectors.ps1` (the run, the go-tip, the preview, the pinned pulse splits and the soft-limit pattern), `scripts/test_board_reach_page.mjs` and `cargo test -p smt-planner g_vectors` (the `G` table, the page's and the planner's soft-limit verdict).

⚠ **What H1 does not protect.** A feeder that passes the rule is not a feeder whose pocket is where the numbers say; `feeder_spot_shared` says two numbers are one, not which one is right, and a pair that stands on one pocket on purpose is warned about all the same. A teach under a mark or a corner is warned about at the page and in the journal and is still allowed. The warning compares frames by identity, and **how closely a Reset from the home switches lands on the same corner has not been measured**. The standing residuals are unchanged: the E-stop is single-channel and needs a person, and it is the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in this host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven.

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

`scripts/test_nozzle_coverage.ps1` (S3, 2026-11-11, `pwsh -NoProfile -File scripts/test_nozzle_coverage.ps1 [-WriteFixture]`, run under the same lock) loads the **real** server code with `scripts/lib/load_server.ps1`
and reads real files in a temp folder of its own through the server's own readers. It checks: that `cycle.ps1` is functions only, UTF-8 with a BOM and LF, holds the coverage code above the executor marker and names no
command that sends, moves, stops, journals, sleeps or writes, and that the route is found by the parser and runs behind a `Get-Command` guard with no sync, no ZMC command, no sender and no `Send-Refusal`; that there
is one implementation (the leg is `Get-RunGantryPoint` and `Test-RunInLimits`, the calibration is read by `Get-RunCalibrationView` which the run check reads too, the datum and declared rules are the run check's, by the
parser and by behaviour: a changed `Get-RunGantryPoint` changes the table); that every code of `Get-CoverageCodes` is produced by a fixture; the base world (8 nozzles × 80 feeders = 640 cells, each equal to an
independent hand arithmetic written in the test, G of four nozzles by hand, the margins and the nearest limit named, the counts and the per-nozzle summary adding up); provenance (a reference nozzle, a measured
nozzle and a factory nozzle; a hand-edited nozzle 1 is not the reference; `top_link`'s source kinds and that it has no measured flag); one fixture per blank reason (unreadable, missing and old-frame calibration, no
`top_link`, no offset for one nozzle, `feeders.json` unreadable or absent, a pocket not taught) and what each leaves answerable; the declared pairs (declared whatever the arithmetic says, with the agreement); the limit
edge (a G exactly **on** a limit is inside with margin 0 and never `-0`, a micron past is outside with margin `-0.001`, on all four limits; rounding before the comparison; a tie between two limits names the first);
the datum (a pocket taught under another datum is `taught_old_datum` with the run check's rule, two `switch_home` ids are one frame, no datum in force compares nothing); the order block (ascending, descending, mixed,
one nozzle, none, the declared reach for and against, an unplaced nozzle); the job (the page's plan fixture is accepted, a gantry field is refused, every leg equals the run check's own positions for the same plan,
bottom-side, unfitted and untaught parts are blank with their reason, the rows are bounded and the counts are not); the route (GET and POST, every refusal code, a throw journalled as an exception with `busyWhat`
restored, a STOP at every poll point and none after the last, no refusal through `Send-Refusal`); that nothing is sent (no sender, no stop, no ZMC command, no sync, no file touched, the machine state unchanged,
nothing journalled), including with the ZMC lost while armed; and that the answer survives `Send-Json`'s depth, keeps its arrays at one element and at none, carries no `-0`, is the same under `fa-IR`, and is
exactly the golden answer `scripts/fixtures/nozzle_coverage_answer.json` (`-WriteFixture` rewrites it; review the diff). Added in the review round (2026-11-11): the median of the gaps to the exact figure (21.95) and of an even and an odd count; the order block's every branch (descending, mixed against a downward row, level ends, a tie, two nozzles declared on one side, a declared nozzle with no tip, the same nozzle on both sides); the job's per-nozzle margins to the exact numbers by hand; a part's pick datum (`pick_datum`: current, old, none, no datum in force); a bottom-side part blank and not declared; the blank order of a cell against that of a part (they differ on purpose); `Limit-CoverageText` (120 kept, 123 at most, control characters replaced, the 500-character datum id cut to 67); a feeder's `enabled` (false, true, `null` with an unreadable file, its cells unchanged, and the run check's `feeder_disabled` for the same feeder); the view's use by both callers by behaviour (`top_link` moved by 1 mm moves the run check and the table together); the STOP poll counted per 50 parts and ending the job loop at the 50th and the 100th; an ascending row that goes against the declared reach is state `check`; a part names the calibration's problem (or a missing `top_link`) before its nozzle's own missing offset. 271 checks. Not covered: Windows PowerShell 5.1 and the machine.

`scripts/test_nozzle_coverage_page.mjs` (S3, `node scripts/test_nozzle_coverage_page.mjs [page]`) runs the page's one inline script in a node vm against a stand-in DOM, a fake clock and a fake server, **fed the golden answer
above**. It checks the card (once, in the feeders tab, a read-only badge, five buttons and no motion button, the residuals restated, «پیش‌بینی» on every tip) and the block (one route, a GET and a POST through
`serverFetch`, no timer, no poll, no arithmetic of its own, markup written through one door, no storage); that every code of `Get-CoverageCodes` (read out of `cycle.ps1`) and every `coverage_*` code of the route has Persian;
the matrix (640 cells, each colour class **and** text mark equal to the server's cell, the hand-checked cells, the badges, the counts, the per-nozzle rows, the chips, the provenance text, the order block, the click on a cell for
a taught, a factory, a declared, an untaught and an old-datum pocket); hostile text from a file escaped; the job (the plan built with the coverage option and sent as the run check's format with no gantry position, the rows, the
filter, a changed job or fiducial read makes it stale and it is neither drawn nor exported, a job that cannot be built sends nothing); the exports (CSV and JSON hold the same rows field for field and equal the server's own
cells and parts, ASCII digits with a point, a BOM and CRLF, formula-looking and comma and quote and line-break names in the CSV and untouched in the JSON, the 300-row screen cap against 500 exported rows, the truncated list
said); failure (every refusal code and `run_busy`, a lost, garbled, aborted and foreign answer keeping what was read, STOP, a second press while one is in flight, an unknown code shown as the code); and that nothing is sent
by an export. Added in the review round: the margin text (a micron outside is «✗ -۰٫۰۰۱», exactly on the limit «✓ ۰»); the feeder switch's badge, detail and CSV column; the sources in Persian and an unknown one shown; the datum chip's five states (green only from one); the order block's tick only from measured offsets; the board counted from 1; the tab opening asks for the table only and never re-POSTs the job; a stale job told apart by reason (the job, or any of seven things a later table read can find different); the tab asking nothing while a run is running or pausing and serving a paused one; `run_busy`'s own text; the card's standing warning restating the residuals before any read; a sticky header. 168 checks. Not covered: a real browser (the download itself, layout) and the machine.

Four existing tests were adjusted, none weakened: `scripts/test_run_page.mjs` takes the COV block out of the names it holds the RPL block's users to, pins that the COV block uses exactly `buildRunPlan` and `rplJobText`, and lists `prdRunLive` among the names the rest of the page may use from the RUN block (the coverage tab does not ask while a run is live);
`scripts/test_reach_page.mjs` ends the reach card's slice at the new card; `scripts/test_run_busy_allowlist.ps1` lists the coverage route among the routes it knows and pins that it is **not** allowlisted. `scripts/test_stop_during_waits.ps1` (the fourth) got one line, a garbage collection forced before its first timed case, and **no limit changed**: it holds the parsed syntax tree of the whole server and measures wall-clock time against 200 ms, and the first collection after that parse (about 100 ms) fell between the stop's last board frame and `RAPIDSTOP(2)` in «park X, ZMC silent on ?IDLE» (200 to 220 ms against the limit) once a route was added to `webui-server.ps1`, and not before. Re-measured in the review round (2026-11-11), with the line removed and nothing else changed: `RAPIDSTOP(2)` read 212.4, 225.8 and 226 ms against the limit in **3 of 3** runs in this tree. Earlier it was seen to fall there on every run in the repository's own directory and on none in a copy of it, so the effect depends on the machine and the tree and is not claimed to be deterministic; a 512 MB first-generation budget and the forced collection each removed it. A counted or retried collection was considered and not done: it would hide a pause the owner may want to see. This is a harness fix and not a measurement of the machine: a pause of that size in the real server's stop path is possible in principle, and nothing measures it there.

Mutation run of S3 (a `tar` copy of the tree, one line of production code broken at a time, only the two new tests run): 56 one-line breaks, 28 for `scripts/test_nozzle_coverage.ps1` and 28 for `scripts/test_nozzle_coverage_page.mjs`: **56 of 56 are caught, after one survivor and one mutant that did not apply were dealt with**. Server: the leg's own arithmetic without `top_link`; `Get-RunGantryPoint` rounding to two places; the limit test exclusive (in the table and in the shared run-check function); the sign of a margin; a margin of `-0`; a tie between two limits naming the last; a declared pair losing to blank and a declared pair not looked up; the blank reasons swapped; the provenance order and a `calibrated` flag ignored; no feeder ever under another datum and the `no_datum` branch removed; the job's row cap not applied; bottom-side and unfitted parts not blank; the tip's sign; the calibration frame not checked; the `imprint` kind never recognised; the agreement swapped; the answer claiming `motion true`; the run check no longer reading the calibration through `Get-RunCalibrationView`; no STOP poll, the poll not handed to the table and the `Get-Command` guard removed; `busyWhat` not restored; a `Send-Refusal` added to the route. Page: a leading `-` not neutralised in the CSV; a line break not quoted; no BOM; LF for CRLF; numbers not rounded; a column dropped; one colour class for every cell; the text mark missing (colour only); a stale job never detected, drawn or exported; a body that says `motion true` taken for the table; the plan built without the coverage option or posted empty; a part name not escaped; the reference chip coloured as a measured one; a Persian entry removed for `coverage_stopped` and for `declared`; the filter wrong; a second press starting a second read; a timer in the block; a bare `fetch`; the JSON saying it is not a prediction; arithmetic done by the page; the tab hook removed; the order block losing its words; a lost request wiping the table. **One survived first** (S04, the `+ 0.0` that keeps a margin from being `-0`: nothing checked the sign bit of a margin that rounds to zero from below), and two unit checks of `Get-CoverageMargin` now do (the test went from 236 to 238 checks); it is caught on a re-run. **One did not apply** (S24, written against a line that was not there); it was re-aimed at the run check's real call and is caught. A mutation check shows that a test notices a break it was written for; it does not show that the production code is right.

Mutation run of the S3 review round (2026-11-11, a `tar` copy of the tree without `target/`, `.git/` and the firmware tree, one line of production code broken at a time, only the two coverage tests run): 39 one-line breaks, 17 for `scripts/test_nozzle_coverage.ps1` and 22 for `scripts/test_nozzle_coverage_page.mjs`. Server: a feeder's `enabled` always true; the job loop's poll cadence 25 and no poll at all in the job loop and none at the start; the median of an odd and of an even count; `Limit-CoverageText` cutting at 119 and not replacing control characters; a tie counted as agreement; a later agreement undoing a disagreement; the order state ignoring the declared reach; the blank order of a cell (offset before the feeders file) and of a part (offset before the calibration); a bottom-side part not blank and one that can be declared; the pick datum dropped; the row cap 2001; `top_link` off by a micron in the table. **Two survived first** (the order's `state` ignoring a disagreement with the declared reach when the row ascends, and a part's blank order calibration-versus-offset) and four new checks close them (267 to 271); both are caught on a re-run, and the other 15 were caught at the first run. Page: the margin text without the sign rule; the tab opening without the run guard and one that re-POSTs the job; a job part never stale for the table (no fingerprint, one without the feeders, one without the limits); the order block's tick always on; no badge for a switched-off feeder, none in the detail, none in the CSV; the board without the +1; the busy mark never set and `run_busy` shown as an error; the datum chip always green; an unknown record source shown raw and every record called top-camera taught; a datum source shown as its code; the stale texts swapped and the export message for a stale table; `job_read_at` the table's time; the card's standing warning without its residuals; no sticky header: **22 of 22 caught at the first run**. The page mutants were run by pointing the test at a changed copy of `webui/index.html` (the test takes the page as its argument). This shows that a test notices a break it was written for, not that the production code is right.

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

`scripts/test_frame_identity.ps1` (P1, 2026-11-11, `pwsh -NoProfile -File scripts/test_frame_identity.ps1`, 229 checks, under the same lock) runs the **real** server functions from `webui-server.ps1` against a simulated gantry
and a temp folder. It checks: the signature (sixteen inputs, version `v=2`, one at a time: each changes the id, including the two switch levels, equal inputs give the same id, the pinned id of the test configuration, the stop position among them), a `switch_home`
datum's stable id across Resets and restarts, a `mark` and a `corner_manual` datum keeping a one-off id, the event id being new at every Set-Datum and carried by `/api/status`, `/api/cycle/data` and the `datum.set` journal
event; the **one comparison** against `scripts/fixtures/datum_frame_cases.json` (34 cases, every verdict the function can give), and the run check's own rule (`Test-RunOtherDatum` of `cycle.ps1`, taken by the parser) against
the same table; the reference check (every refusal code with nothing recorded, the refusals before any file is touched, including `frame_check_unsigned` before the counter is read and `frame_check_not_centred` when the counter is the place the last accepted move was told to end on (cleared by a jog and by every Set-Datum), the pooled and the `excluded` checks counted apart, per-Reset means, minimum, maximum and the **sample** deviation, «measured» only from 5 distinct
Resets, the list bounded at 200 and shown 20, a corrupt `frame-checks.json` refused and never replaced); that it is read-only (no ZMC command, no counter written, no move, `feeders.json`, `cycle.json` and
`nozzle-calibration.json` byte for byte as before) and that `GET /api/frame/checks` is on the read-only allowlist and `POST /api/frame/check` is not; that the comparison functions are pure; and that the comments say
what they must (NOT MEASURED, the residuals).

`scripts/test_frame_page.mjs` (P1, `node scripts/test_frame_page.mjs [page]`, 133 checks) runs the page's `DFR` (comparison) and `FRM` (status line, check list) regions in an empty vm and the page's one inline script in the stand-in
DOM. It runs the **same fixture** through `datumFrameVerdict` and `datumSameFrame` (parity with the server), checks the label («سوئیچ‌خانه (پایدار)» / one-off / none), that the unmeasured sentence is shown beside it whatever
the number of checks, that «measured» is the server's flag and not the page's arithmetic, the card (one button, not a motion button, a question before any request, one POST to `/api/frame/check`, every string from the server
escaped), the Persian for every refusal code in **each** of the two tables that carry one (`REFUSAL_CODE_FA` and the 0201 card's `VCAL_CODE_FA`, each read on its own), and that nothing but the operator's press sends anything.

Changed for P1 and extended, not weakened: `test_cycle_sim.ps1` (the run's watch compares the datum event: a Reset in a paused run refuses the resume, a stopped run taken up again is judged by the frame),
`test_calibration_file.ps1` (154 checks; the seed matrix: exactly the seed is overwritten, a nozzle edited in X or in Y alone, an applied offset with no focus depth, a measured nozzle and an entry with no source are kept and named;
a save that would turn a measured or a calibrated nozzle back into the seed is refused with nothing written, an edited one is named but not refused, so typing the factory figures back restores the seed; apply-offsets lists what it replaces; nozzles 9 to 12 and 13 by the pure function; the route never lists an unfitted nozzle), `test_run_plan.ps1` (the `stale_why` reasons of every holder of a position, each once and in a fixed order), `test_motion_primitives.ps1` (the remembered place of the last accepted move), `test_cycle_data.ps1` (the datum fields of the cycle view and the tip preview's frame verdict), `test_run_busy_allowlist.ps1`, `test_teach_page.mjs`, `test_feeder_bank.mjs`,
`test_vcal_page.mjs`, `test_run_page.mjs`, `test_event_log.ps1`, `test_motion_primitives.ps1`, `test_camera_v2.py`, `scripts/vision_synth.py`, `vision_session.py` and `journal_store.py` (the `frame.check` kind and the
datum event id).

**Mutation check (P1)**, on a tar copy of the tree: 35 one-line breakages (a signature input dropped, a mark datum made stable, the event id made the frame id, each verdict branch, the 5 mm and 5-Reset limits, a
population deviation for a sample one, the seed rule on X only, the save and apply protections, the route off the allowlist, the run watch's event test, the run check's rule, and on the page the verdict, the «measured»
flag, the button's question, escaping, a warning class, the unmeasured sentence, the Persian of two refusal tables and the bank model). The first run caught 32; the three survivors (the seed rule on X only, the run
check's rule back to equal ids, a page test reading the wrong table for a Persian sentence) each got a check, and all 35 are now caught. Not covered: a real browser, the real server on the real machine, and what
the Home repeatability actually is.

**Mutation check (P1, review round)**, on a second tar copy: 42 further one-line breakages (the two new reference-check refusals and what clears the remembered place, the signature's two levels and version, the pooled and
`excluded` series, the naming and protection rule one state at a time, the stale reasons of each holder and their order, the run watch's exemption and event test, the new fields of the cycle view and the tip preview, the
position read's pulses, the journal archive, the allowlist, and on the page two refusal sentences, the unpooled-check note, the explanation of «stable» and the unsigned notes): **all 42 caught on the first run**, and 33 of the first
round's 35 re-run on the changed tree, all caught (the other two were rewritten by this round's code). Details, and the two caveats (one breakage is caught by the test that runs the real function and not by the one that stubs it;
the archive one fails as a crash), in `docs/SAFETY-RESIDUALS.md`, 2026-11-11 (P1, review round).

**P2 (the placement job, 2026-11-11).** `scripts/test_job_store.ps1` (142 checks, `pwsh -NoProfile -File scripts/test_job_store.ps1`) runs the server's own job functions on a temporary folder: the names that are accepted and a long list that are refused,
the query decoding, the path (and its second check on its own, the name rules stubbed), the bodies and the size cap, the atomic write (an interrupted swap, a retried swap), the base/revision matrix, named save / open / rename / delete with the `.bak`, `.kept` and the pointer, the list at and past its limit,
concurrent writers in runspaces of their own, a job saved before the origin carried a frame, the routes' source order, and (fix round) the forced replace that keeps what it displaces (and refuses when it cannot, when the file is locked or over the limit, when the write fails after the copy, and at the `{}` / three-byte boundary), the three working-slot refusals, the failure paths of open, rename and delete, the limits at exactly their value, and the list's own sort against a worst-order hand-over. `scripts/test_job_page.mjs` (295 checks, `node scripts/test_job_page.mjs [page]`) runs the page's JOB block alone (the pure part)
and then the whole page in a node vm against a stand-in DOM, a fake clock and a fake job server (boot with every disk state, autosave timing, one in flight, failure and retry, the conflict hold and each way out, lost answers, `run_busy`, the picker, every question and its refusal, the frame states from P1's fixture, the banner and the chips; and, from the fix round, the nine frame questions, the words about Home's repeatability on every line, a job with every field away from its default round-tripping, the hold guards of the explicit actions, the start-up catch and retry, a named half or working copy not written, a vanished name at boot, load and explicit save, and the small things a cosmetic-looking breakage takes away). `scripts/test_cycle_http.ps1` section (10)
(216 checks in the file) drives the routes over real HTTP against the machine simulator, with a Persian name over the wire, and checks that nothing was sent to any controller and what the journal recorded. Adjusted, none weakened: `test_event_log.ps1`, `test_run_busy_allowlist.ps1`, `test_run_page.mjs`.
**P3 (the history of the saved files, 2026-11-11).** `scripts/test_history_store.ps1` (480 checks, `pwsh -NoProfile -File scripts/test_history_store.ps1`) runs the server's own history functions on a temporary folder: the source (the module is exactly its functions; every call in both server files that replaces, moves or deletes a file is found in the syntax tree and a tracked writer's is preceded by its copy; no `[Array]::Sort` in the history code), the stamp, the reason, the keys of a file and of a named job, the prune plan on both edges of both limits, the copy (the exact bytes, a mark included; no duplicate of the newest; a stamp that only goes forward whatever the clock does; a name taken between the check and the swap, sixty names in a row, a burst of 250 by another writer, and a name taken every time, which is a refused write), pruning on a write, every writer producing a copy with its own reason, a failed copy refusing each writer with the file untouched, list and difference (the counts, every kind of change, the fifteen warnings, the nozzle 1 reference wording, the read bounds on both edges (a live file and a version of exactly 512 KiB), the list budget on its edge and its cache, a file over the limit, a damaged file, a damaged key in the live `feeders.json` and in `nozzle-calibration.json`, the set of path prefixes of the empty-container rule), restore for all five kinds of file (byte for byte, the snapshot, the journal row, the loaders' state, the calibration seed guard in both directions and for a hand edit, a file put back as it was when the swap fails or the result does not read back: corrupted, unreadable, a different but readable file, the loader saying no, the live file missing), every refusal with nothing changed anywhere (every file and the history byte for byte), the export (every encoding, the byte-order mark, the hashes), the five routes' source order, the busy gate and the `history_internal_error` wrappers, (10c) the server's reasons and the fields of a difference derived from its syntax tree and tied to the page's Persian tables, and the end (nothing outside the temporary folder touched, BOM and LF, `.gitignore`). `scripts/test_history_page.mjs` (175 checks, `node scripts/test_history_page.mjs [page]`) runs the pure part of the page's HIST block alone and then the whole page in a node vm against a stand-in DOM, a fake clock and a fake server that keeps four files, their versions and a named job: the Persian for every state, the difference, the wording of every warning kind and of a row's side of a write, the question before a restore, every refusal the server can give (the codes are read out of the server's text), the restore's order (the page's change flushed, the difference read now, the question, the POST bound to the revision shown, the views read again), the job's guards, a stale restore, a slow difference that arrives after another one was chosen, a version the server changes between the difference and the restore, an export that is saved byte for byte and one that is not saved when it does not match its header, and that no request goes to any address but this server's or to a route that moves the machine. **Mutation check (P3, first round):** 78 one-line breakages on a `tar` copy, 76 caught and 2 equivalent mutants. **Mutation check (P3, fix round):** see `docs/SAFETY-RESIDUALS.md`, 2026-11-11 (P3, fix round). The lists, the gaps found and the equivalents are in `docs/SAFETY-RESIDUALS.md`. Adjusted, none weakened: `test_job_store.ps1`, `test_cycle_data.ps1`, `test_event_log.ps1` (their loaders include the history functions), `test_job_page.mjs`, `test_page_journal.mjs`, `test_vcal_page.mjs` (skips the `history_` codes, which `test_history_page.mjs` checks).
**Mutation check (P2):** 70 page and 71 server one-line breakages on a `tar` copy; the first run left 2 and 12 standing (the page's second a placeholder that became real), and each real gap got a check: all 70 page breakages are caught, and 70 of 71 server ones (the 71st is an equivalent mutant). The list, the gaps and what is not covered are in `docs/SAFETY-RESIDUALS.md`, 2026-11-11 (P2). **Fix round:** 66 more page and 33 more server breakages on a `tar` copy; 51 and 27 caught on the first run, the 15 and 6 survivors each got a check, and all are caught on the final tests (`docs/SAFETY-RESIDUALS.md`, 2026-11-11 (P2, fix round)).

**S4 (the board side, 2026-11-11).** `scripts/test_placement_import.mjs` (252 checks, `node scripts/test_placement_import.mjs [page]`) runs the pure parser alone in an empty vm against the fixtures in `scripts/fixtures/placement/` and generated shapes (delimiters, RFC 4180 quotes, header synonyms, units, decimal marks, every refused row with its line, duplicates, fiducials, the plan's limits, a byte-order mark), then the whole page against a fake job server (the preview and its corrections, the question before replacing, the flush through the autosave, autosave held / failing / a live run / the job bar busy, what an import never touches and the two boxes, escaping). `scripts/test_board_reach_page.mjs` (84 checks) holds the reach mark against an oracle that does the server's arithmetic in exact decimals on the run plan's own points (boards near each edge, a panel of four, flips, the fiducial correction, every unknown and not-judged state) and checks that drawing it writes nothing. `scripts/test_nozzle_route_page.mjs` (168 checks) pins what the NRT block can reach and drives the card against a fake server (one click is one preview and one move for exactly one part, «next», every refusal and lost answer of the route, a move in flight, a 0201 plan, STOP, the prediction beside the server's target and the controller's counter, the stale rules, the «با چشم» answers that are never sent or stored, a non-number coordinate, escaping, and an audit of every request of the whole run: the only one that could move or write anything is `POST /api/nozzle/go-tip`). **Mutation check (S4):** 152 breakages on a `tar` copy, 150 caught and 2 equivalent mutants; the first run found 22 gaps in the tests, each closed (`docs/SAFETY-RESIDUALS.md`, 2026-11-11 (S4)). **Fix round (2026-11-11):** the reviewers' findings were verified against the code, the real ones fixed with a check each, and a second mutation run on a `tar` copy broke the new code one change at a time (`docs/SAFETY-RESIDUALS.md`, 2026-11-11 (S4, fix round)); checks that could not fail (tautologies and a constant-true report in the reach test, an `||` that made a check true in the import test) were made to fail on the breakage they were meant to catch, and the board-reach test now holds the page's rounding to the server's `Get-RunGantryPoint` on 501 points run in `pwsh` (PowerShell 7, not 5.1). Adjusted, none weakened: `test_job_page.mjs` (the pin on the old import now pins `impReplace`, and the IMP block is pinned to the seven names of the JOB block it uses), `test_vcal_page.mjs` (`nrtGo(0)` among the page's motion routines) and `test_nozzle_coverage_page.mjs` (the random run id stripped before its forbidden-words check).
