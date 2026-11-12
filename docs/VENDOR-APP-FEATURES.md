# The vendor application, feature by feature

Source: 13 photographs of the running machine's control PC, taken by the owner
2026-09-10/11. Application title bar: **"Guangzhou Li Fei SMT Soldering Machine Control
System V1.0"** — the same `DSznkj12T` binary decoded in [udp-protocol.md](udp-protocol.md).

This is the completeness checklist for the rewrite. The vendor software is not a design to
copy (`CLAUDE.md`: *"the legacy machine did X is evidence about the hardware, never a
target to match"*) — but every **capability** here is a thing the machine can physically
do, and dropping one silently is how a rewrite ships worse than what it replaced. Where we
intend to do something differently, this page says so and why.

It also settles several questions the reverse-engineering could not, because the vendor UI
labels its own columns. Those are marked **DECODED** and are the reason this page exists at
all rather than being a wish list.

> ⚠ Screenshot 226 (`parameter setting → Axis parameter`) shows the software registration
> code and the machine ID. **Those two values are deliberately not reproduced anywhere in
> this repository.** Everything else on that screen is machine configuration and is
> recorded below.

---

## 1. What the application is, structurally

Three top-level tabs, a persistent left rail, and a persistent bottom action bar. The left
rail and bottom bar are visible from **every** tab — the operator never loses the camera,
the position readout, or the stop button by navigating.

| Top-level tab | Contains |
|---|---|
| **main interface** | 10 work tabs: `pcb` `feeder` `MARK` `makeup` `tray` `packaging` `suction` `bulk` `simple` `help` |
| **parameter setting** | `Axis parameter`, `Nozzle coordinate` |
| **camera params** | `mark camera` / `flight camera`, each with `Flight camera calibration` · `Flight test` · `component template` · `Mark camera calibration` |

**Persistent left rail** (every screen):
- live camera view with a red crosshair, switchable `mark camera` / `flight camera`
- a placement preview table: 元件名 / X轴 / Y轴 / 角度 / 飞达号
- 手动控制 manual jog: `que` `left` `zero` `right` `revise` `fron`, step in mm, `axle` head
  selector 1#–8#, `send`, `up`/`decli` with the **15 mm** Z stroke, `A+`/`open`/`A−`,
  `blow`, `z-zero`, `pump`, `show`/`empty`/`cancel`, `enlarge`, speed **100 %** with
  `speed up`/`speed cut`, **similarity 80**
- `state`: 连接成功 (link up), 机头通信成功 (head comms up), `subsidy notice`
- live readout: `coordinate X / Y / Z`, `line number`, `posted`, `quantity`

**Persistent bottom bar**: 当前文件路径 (current file path), `save file`, 另存为 (save as),
`inspection`, **start** (green) · **stop** (red) · **gate** · **reset**, 帮助 (help),
数据分析 (data analysis).

---

## 2. DECODED — things this screenshot set settles

These are not features; they are answers. Each one corrects something this repository
currently gets wrong or holds open.

### 2.1 ⚠ The placement file's `True`/`False` column means **do not place**

`main interface → pcb` shows the placement list with a column headed **不贴片** — literally
*"do not place"* — rendered as a checkbox. Cross-referencing our own fixture row by row:

| row | refdes | file column 15 | 不贴片 checkbox |
|---|---|---|---|
| 1 | U4 | `True` | ☑ checked |
| 2 | U3 | `True` | ☑ checked |
| 3 | U2 | `True` | ☑ checked |
| 4 | R6 | `False` | ☐ clear |
| 5–9 | R5…R1 | `False` | ☐ clear |

**`True` means the row is skipped.** `smt_job::ComponentTask` read that column as
`enabled`, i.e. exactly inverted: it would have placed the three parts the operator
excluded and skipped the nine they wanted. Fixed — the field is now `do_not_place`, named
after the column, with `enabled()` derived from it.

### 2.2 DECODED — the three "unconfirmed" placement columns

The same screen labels columns 6, 7, 8:

| col | header | meaning | our old guess |
|---|---|---|---|
| 6 | 吸嘴号 | **nozzle / head number** (1–8) | "head index or nozzle selection" — right |
| 7 | 分组 | **group** — the pick batch this placement belongs to | "nozzle index or secondary selector" — wrong |
| 8 | 角度补偿 | **angle compensation, degrees** (signed; `−2` observed) | "skew correction or speed tier" — half right |

`分组` is the multi-head batching the machine already does: rows sharing a group are picked
together on different nozzles before the gantry travels to the board. `smt_job::fetch`
currently plans **one pick-place per step** and says so honestly; this column is the data
that unblocks a real multi-pickup planner.

### 2.3 DECODED — the feeder table's angle column is a *compensation*

`main interface → feeder` headers: 飞达号 | 元件名 | 封装 | X坐标 | Y坐标 | **角度补偿** |
**取料高度** | **间隔时间** | 连打 | 缺料 | … | **飞达规格**.

So `fdsj.txt` column 5 is **angle compensation**, not an absolute pick angle. The
`MigrationGap` on it recorded a contradiction — *"the report describes R as spanning 0–360
but every documented pick angle is negative"* — which dissolves: a compensation is signed
and normally zero, and the negative values (−15, −27) in that position are in fact the
**取料高度 pick height** column beside it. Columns 8 and 9 are 连打 (continuous fire) and
缺料 (out of material); column 14 is 飞达规格, the **feeder pitch in mm** (4 mm on every
lane here).

Fixed in the Rust parsers on 2026-10-19: `smt_migration::feeder::FeederSlot` and
`smt_job::feeder_map::FeederAssignment` read columns 5, 6, 7 and 14 as `angle_comp_deg`,
`pick_height_legacy_mm`, `interval_ms` and `feeder_pitch_mm`, an empty cell is `None`, and
`smt_planner` turns the nozzle to the compensation at the pick. They used to be `z_mm` (or
`z_offset_mm`), `pick_angle_deg`, `pitch` and `group` (or `trailing`), so the planner turned
the nozzle to the pick height, in degrees, at every pick. Which way a positive compensation
turns the nozzle is unmeasured, so a non-zero one leaves the plan not production-ready
(`AngleCompensationSignUnmeasured`), and a lane whose compensation is empty has its
placements skipped (`AngleCompensationMissing`) rather than picked at whatever rotation the
last placement left.
`smt_contract::migration`'s legacy snapshot carries the same labels as the parser
(`FeederSlotCalibration::angle_comp` is `0.00`, `pick_height_legacy` holds the `-15` /
`-27` heights); it once swapped them, and a test now pins the two columns. Nothing reads
it to move anything.

### 2.4 DECODED — the nozzle table is height + offsets + a mask

`main interface → suction` headers: 吸嘴号 | 吸嘴规格 | **放料高度** | **X轴偏移** |
**Y轴偏移** | **吸嘴屏蔽**.

So `xzsj.txt`'s `~−24` column is a **place height (Z)**, not an X/Y offset. The X/Y offsets
are the separate small columns (0.1, 0.05, −1.1, 0.28 …). The
`xzsj.txt:nozzle.offset_reference` gap asked "offsets from *what* — gantry origin, head
centreline, or camera axis?" — the answer is that the big number was never an offset at
all. The real per-head XY offsets are millimetre-scale corrections, and their reference is
what the per-head fly-camera calibration measures.

Live values (7# and 8# are masked; 可使用吸嘴数 = **6 usable nozzles**):

| head | spec | place height | X offset | Y offset | masked |
|---|---|---|---|---|---|
| 1 | 501 | −24.4 | 0.1 | 0.05 | no |
| 2 | 501 | −24.4 | 0 | 0 | no |
| 3 | 503 | −24 | 0.1 | 0 | no |
| 4 | 503 | −24 | 0 | 0 | no |
| 5 | 无 (none) | −25 | 0.1 | −1.1 | no |
| 6 | 505 | −24.5 | 0.1 | 0 | no |
| 7 | 505 | −24 | 0.2 | 0.28 | **yes** |
| 8 | 503 | −25 | −0.05 | 0.13 | **yes** |
| 9–12 | 无 | −20 | 0 | 0 | yes |

Also on this screen: 吸嘴回零 (nozzle return-to-zero) and 顶板延时 (top-plate delay) **1000
ms**.

### 2.5 DECODED — the two head tables are named, and our labels were swapped

`parameter setting → Nozzle coordinate` has two groups, each of 12:

- **"12 suction nozzles relative to the coordinate system of the mark camera"** — the
  Y ≈ **+58** table (`贴片机运行参数.txt` L8–L10).
- **"12 suction nozzles relative to the coordinate system of the flight camera"** — the
  Y ≈ **−351** table (L11–L13).

[operating-params.md](operating-params.md) and [head-geometry.md](head-geometry.md)
currently label these the other way round (Y≈+58 as the fly-camera station, Y≈−351 as the
"work reference"). The vendor's own captions say the opposite, and the live readout agrees:
the machine sat at `X −304.54 Y −351.41` in every screenshot, which is head 8 in the
**flight-camera** table. Those two documents are corrected in the same commit as this page.

Buttons here: 保存取料偏差数据 (save pick-deviation data), `save settings`, plus **gassing
time** and a **"Use the blowing function"** checkbox — the purge-blow configuration.

### 2.6 DECODED — the positive travel limits exist, and L1–L7 of the master file

`parameter setting → Axis parameter` is the master parameter file rendered as a form, which
decodes it line for line:

| axis | Pulse | Initial | High | Accel | Reset | Initial stop | limit − | limit + |
|---|---|---|---|---|---|---|---|---|
| **X** | 100 | 10 | 50 | 5 | 900 | 113.33 mm | **−660 mm** | **+25 mm** |
| **Y** | 100 | 10 | 50 | 5 | 900 | 135 mm | **−430 mm** | **+125 mm** |
| **Z** | 100 | 100 | 300 | 100 | 300 | 2 mm | — | max **100 mm** |
| **A** (R) | **6400** | 10 | 100 | 10 | 500 | 50 | — | max **30** |

That maps onto `贴片机运行参数.txt` exactly:

```
L1  100,100,100,6400,400      = Pulse:      X, Y, Z, A, track-width
L2  10,10,100,10,400          = Initial:    X, Y, Z, A, track speed
L3  50,50,300,100,800         = High:       X, Y, Z, A, juki-feeder speed
L4  5,5,100,10                = Accel:      X, Y, Z, A
L5  900,900,300,500           = Reset:      X, Y, Z, A
L6  113.33,135,2,50           = Initial stop: X, Y, Z, A      ← was undecoded
L7  -660,-430,100,30          = X limit, Y limit, Z max, A max ← "100,30" now explained
```

L7's trailing `100,30` were flagged *"semantics TBD"*; they are the Z and A maximums. **The
positive X/Y limits are not in that file at all** — they are `X+axis 25` and `Y+axis 125`
on this form. That is what `workspace.positive_limit` was missing.

⚠ Read off a vendor form, these are **migrated, not validated** — the same standing as
every other legacy number. They do not by themselves close the gap (Axiom A6); they change
it from *undocumented* to *documented but unmeasured*, and the closing measurement (home
each axis to both ends) is unchanged.

Also on this screen: **Shutdown coordinates** X −464.25 Y −79.36 · **Throwing material**
(reject/discard position) X −228.57 Y −366.01 · **Track width parameter** pulse 400 speed
400 · **juki feeder** checkbox + `JUKI飞达` type + speed 800 · **ZL series** checkbox ·
**Repositioning height of the suction tip** Z1–Z12 all `10` · **Camera list** (GigE Hikrobot
MV-CB060-10GM-S-W) · **Number of suction tips** 8 · **Language** selector (English) ·
machine registration.

### 2.7 DECODED — the package library's speed columns

`main interface → packaging` is `fzku.txt`: 元件封装 | 吸嘴 | 厚度 | **精校** | **贴片速度**
| **取放速度** | **取料延时** | **放料延时** | X尺寸 | Y尺寸 | 范围 | 相似度.

The `z_pick_speed/z_place_speed` gap described *"speeds of 2000 and 500 with no unit"*.
There are in fact **four** columns and two of them are delays: 取料延时 / 放料延时 are
pick/place **delays in ms** (100–800 observed), while 贴片速度 / 取放速度 are speeds
(2000 / 100–2000). The unit of the *speeds* is still unstated, so the gap stands — but
narrowed to two columns, and no longer confusing a delay for a speed.

**精校** ("fine calibration") is a per-package checkbox: whether this package gets the
fly-camera fine-alignment pass. **Now modelled** as
`smt_migration::package::PackageDef::fine_calibration` and
`smt_contract::migration::ComponentFootprint::fine_calibration`.

Reading the UI header order also corrected **two mis-decoded columns**. Both crates read
column 3 as a pick delay in seconds and column 4 as a vacuum-check flag. Column 3 is
厚度, a **thickness in millimetres**, and column 4 is 精校 — the delays are columns 7 and
8, in milliseconds, which is why a second delay in column 3 never made sense. The flag's
values corroborate it: `False` for 0603/SOT-23/SO-16 and `True` for the two fine-pitch
ICs is the accuracy-versus-cycle-time trade every shop makes. Read as a *vacuum* check,
the same pattern said the machine had deliberately stopped detecting dropped chip parts —
a conclusion about the wrong column, and one the migration had filed as a gap.

Sample rows: `0603 / 503 / 0.3 / 2000 / 2000 / 200 / 100 / 500 / 500 / 5 / 50` ·
`LQFP100 / 507 / 0.5 / 2000 / 1000 / 100 / 100 / 1000 / 1000 / 1 / 50` ·
`SO-16 / 505 / 1 / 2000 / 2000 / 800 / 100 / 500 / 500 / 1 / 50`.

---

## 3. Feature inventory

Status key: **have** = the rewrite does this · **partial** = modelled but incomplete ·
**missing** = not in the rewrite at all · **decline** = deliberately not doing it.

### 3.1 `pcb` — the placement program

| capability | status | note |
|---|---|---|
| Placement list with per-row edit (修改), delete, 上移/下移 reorder | partial | `smt-job` parses; no editing |
| Per-row **run** (运行) and **试贴** trial-place | **modelled** | `smt_planner::execution` — `Selection::Row` and `TrialMode::NoPart`. ⚠ A trial place fires no valve but still travels the full path; `moves_the_gantry()` is `true` for every mode so a UI cannot present it as a simulation |
| Per-row 不贴片 skip | **have** (after §2.1 fix) | |
| Per-row nozzle / group / angle-compensation | partial | parsed, not planned on (§2.2) |
| `AD10` CAD import + `csv-line` + **CSV extract** | **modelled** | `smt_job::csv_import` reads KiCad and Altium exports by header detection, refuses a file whose unit it cannot establish, and excludes bottom-side rows rather than mirroring them about a guessed axis |
| 点胶 (glue dispensing) mode | **decline** | no dispenser fitted; record only |
| 同吸 (same-suction grouping) · **optimize** | partial | `smt-planner` has strategies, no group model |
| **layout mode / layout count** | missing | |
| **subsidy** (补贴) — re-place / touch-up pass, with `subsidy time 6` | **modelled** | `execution::ReworkPass::from_outcomes` — built from what the machine recorded, not a retyped list. Operator-marked rows are flagged as possibly still holding a part |
| **repair / right now** — immediate re-run of a slice | **partial** | `Selection::Slice` covers the selection; the *immediacy* is a supervisor concern |
| `run sum 40 slices` — slice-wise execution | **modelled** | `Selection::Slice`, 1-based and inclusive as the vendor numbers them |
| **PCB track adjustment**: current width 77, pcb breadth 156, enter/ward/adjust/exit/clamp, reset/stop/pump | partial | `smt_link::udp::encode_rail` has the command shape only |
| Two fiducials: theoretical (board) XY + mechanical (machine) XY, `mark1 go` / `mark2 go`, read/revise, **incline** + offset X/Y, **redraw** | **have** (Studio, 2026-10-18) | the placement tab reads both marks with the top camera and applies rotation + offset to every position, for the whole panel or per board; the distance between the two marks is checked against the file and a mismatch above 0.3 mm is refused, not applied. Scale is reported, not applied |
| MARK size MK1X/Y, MK2X/Y (search window) | missing | |
| `no mark` / `no element` / `compile` / `delete` toggles | missing | |
| current / sum counters | partial | |

### 3.2 `feeder` — tape feeders

| capability | status | note |
|---|---|---|
| 80-lane table with X/Y, angle compensation, pick height, interval time | **have** | `smt-migration` parses all of it |
| 连打 (continuous fire) per lane | missing | |
| 缺料 (out-of-material) flag per lane | **modelled** | `smt_job::material` — the flag and the count are kept apart, and a pre-job check names the placement each lane runs dry at |
| 飞达规格 (feeder pitch, mm) per lane | partial | parsed as `feeder_pitch_mm`, carried verbatim; nothing uses it yet |
| Per-lane 打开 (open/advance), 校正 (correct), 模板 (template) | missing | |
| **Vision feeder calibration**: 抓拍飞达图片 → 设置模板中心点 → 擦除不需要的特征 → 创建飞达模板 → 匹配飞达测试, with 范围X 110 / 范围Y 100 | **missing** | this is how lane coordinates stay accurate |
| 单个飞达校正 / 自动飞达校正 (single / **all-lanes automatic**) | **missing** | |
| `import` a feeder table | partial | job files carry one |

### 3.3 `MARK` — fiducial teaching

| capability | status | note |
|---|---|---|
| establish/test **mark1**, **mark2**, and **origin** | **modelled** | `smt_planner::fiducial` computes the board transform from the marks: two give rotation + translation, one gives translation only and *says so*, none is a named identity a job can refuse to run on |
| 自动寻找中心 (auto centre finding) | partial | the camera service finds the round mark nearest the image centre and the page moves until it is under the cross; no search window yet |
| GO MARK1 / GO MARK2 | **have** (Studio) | `برو و پیدا کن` per mark |
| **paster exposure** / **examine exposure** (20000 µs each), mark-camera exposure | missing | two exposure profiles for two jobs |
| LED ON / camera ON | partial | Studio has light toggles |
| photograph / amplifier / erasure / eraser size | missing | template authoring |
| **Mark 高精度识别** (high-precision mark) toggle, with the vendor's own warning that a mark with process defects reads *worse* with it on | missing | worth keeping — it encodes real operator knowledge |
| time photograph 500 ms, photo size x/y 500 | missing | |
| 使用图像为零点 (use image as zero) | **partial** | `fiducial::Alignment` anchors the transform on the first mark, which is this in effect; the *UI gesture* is not modelled |
| 校正原点 (correct origin) | missing | |

### 3.4 `makeup` — the panel array

| capability | status | note |
|---|---|---|
| Per-position list with X/Y | **have** | |
| **Teach 4 corners** (left bottom / lower right / top left / top right) + dir-x × dir-y counts → **generate** the grid | **modelled** | `smt_job::tray::TrayCorners` (for trays); Studio's panel takes columns × rows and a pitch typed or taken from the camera on the next board's zero |
| Per-position 不贴 (skip a bad board) | **have** (Studio) | one click per board in the panel grid; the run skips it |
| 修改原点 per position | missing | |
| sum (40 = 8 × 5) | **have** | |
| save / to lead | missing | |

### 3.5 `tray` — matrix trays

| capability | status | **entirely missing subsystem** |
|---|---|---|
| Up to 8 trays, each: component, package, pick height, **chip angle**, thickness, pick/place delay, **total count**, **remaining IC**, abnormal flag | **modelled** | `smt_job::tray::MatrixTray`; pick/place delay is a cycle parameter, not tray data |
| Teach 4 corners + dir-x × dir-y → generate the pick grid | **modelled** | `TrayCorners` + `MatrixTray::cell` — bilinear, so a skewed tray is interpolated rather than squared off |
| Per-tray coordinate list, GO TO row *n* | **partial** | the coordinates are derived on demand; `GO TO` is a UI affordance |
| derive / to lead / new template / save | missing | |

### 3.6 `packaging` — the package library

| capability | status | note |
|---|---|---|
| Package → nozzle, thickness | **have** | |
| 精校 per-package fine-calibration flag | **modelled** | `PackageDef::fine_calibration`; what the pass *does* differently is still an open gap |
| Placement speed, pick-place speed, pick delay, place delay | partial | parsed as raw ints |
| X/Y size, range, similarity (vision search window + score) | **modelled** | `PackageDef::size_x_raw` / `size_y_raw` / `search_range_raw` / `similarity_pct` |
| save library | missing | |

### 3.7 `suction` — nozzles

| capability | status | note |
|---|---|---|
| Per-head spec, place height, X/Y offsets | **have** (semantics corrected, §2.4) | |
| **吸嘴屏蔽 mask a head out of service** | **modelled** | `head::HeadBank::set_masked`; `smt_planner::batch` refuses a placement programmed onto a masked head by name instead of re-routing it silently |
| 可使用吸嘴数 usable-nozzle count | **modelled** | `head::HeadBank::usable_count()` — and it is live: it counts heads fitted, unmasked *and* measured, so it is 0 on the machine as built |
| 吸嘴回零 return-to-zero, 顶板延时 top-plate delay | missing | |

### 3.8 `bulk` — loose components on a tray

| capability | status | **entirely missing subsystem** |
|---|---|---|
| Bulk tray table: component, package, pick height, thickness, centre X/Y, run, correct, do-not-place | **modelled** | `smt_job::tray::BulkTray` |
| **Vision template authoring**: 抓拍散料元件照片 → 设置模板中心点 → 擦除不需要的特征 → 创建散料元件模板 → 匹配散料元件测试 | missing | |
| Per-tray coordinate list (row, X, Y, angle) | **partial** | a bulk hit is `(x, y, angle)` from vision, bounded by the taught search region |
| Save / import bulk-tray data; 散料库 bulk library with its own similarity (30 %) | missing | |

### 3.9 Machine-level

| capability | status | note |
|---|---|---|
| **Three-rail conveyor** manual test: 前段进板 in / 贴片段传板 placement / 后段送板 out, each open+close | **modelled** | `smt_contract::conveyor` — per-section run/stop and jog, board-position state machine. ⚠ no board sensor mapped on any section, so position is inferred |
| **Signal tower**: yellow / green / red lamp outputs | **modelled** | `conveyor::SignalTower`; faulted flashes red rather than sitting steady, so a lit lamp is never read as "powered down" |
| **SMEMA-style inline handshake**: 联机传板输入 (board-in) / 联机送板输出 (board-out) | **modelled + automated** | `conveyor::InlineSignals` / `InlineOutputs`, driven by `smt_supervisor::board_cycle`: the machine takes a board, places it, and hands it on by itself. Signal polarity is a wiring fact for the schematic worksheet |
| Top-camera trigger / bottom-camera trigger outputs | partial | documented in `camera-integration.md`, not modelled |
| **User login** (用户 / 密码) with authority levels | missing | our contract has operator identity in `ResidualAcknowledgement` only |
| Language selector | missing | |
| **start / stop / gate / reset** | partial | supervisor has the states, no UI |
| 数据分析 (data analysis / production statistics) | **modelled** | `smt_supervisor::statistics` — folded from the evidence archive rather than accumulated in counters, with per-board, per-designator, per-feeder and per-nozzle breakdowns |
| inspection | missing | |
| Save / save-as job, current file path | partial | |
| **Shutdown coordinates** (park position) | **modelled** | `stations::MachineStation::Park`; untaught means absent, never a default coordinate |
| **Throwing material** (reject/discard position) | **modelled** | `smt_contract::stations` — untaught on this machine, and an untaught reject position *blocks production* rather than defaulting to a coordinate |
| Pump on/off, blow, vacuum open | partial | `smt-contract::pneumatic` models the valves |
| Per-head Z repositioning height Z1–Z12 | **modelled** | `head::HeadConfig::place_height`, one per head position, migrated from `xzsj.txt` and unvalidated until measured |

### 3.10 `camera params` — calibration

| capability | status | note |
|---|---|---|
| **Nine-point flight-camera calibration**: create template (with 飞行相似度 similarity 5) → set the 9-point matrix spacing (10 mm × 10 mm) → generate machine coordinates → auto-calibrate against a plate at a known position, filling a pixel(Col,Row) ↔ machine(X,Y) table | **modelled** | `smt_vision::nine_point` — the matrix layout, the affine fit, the residual check, and the refusal to collapse a rotated fit into a scalar scale. Template *authoring* still needs Halcon |
| Calibration plate position X −295.04 Y −315.55, plate thickness 1, nozzle descent height −17 | partial | the XY matches the optical centre we already record |
| 手动寻找各个吸嘴中心 (manually find each nozzle centre), per-head `run to the camera` + `Modify`, 吸嘴偏差数据 X/Y | partial | the Studio's per-head calibration is this, simplified |
| **Flight test** tab | missing | |
| **component template** tab | missing | |
| **Mark camera calibration** tab | missing | |
| Exposure value 200 µs, open LED, turn on camera, save parameters | missing | |

---

## 4. What this changes for the rewrite

**Decode corrections** made from these screenshots: the inverted skip flag (§2.1), the
three placement columns (§2.2), the panel skip flag, the feeder angle column, the nozzle
table and the positive limits — and, later, the package library's 厚度 and 精校 columns,
which both crates had been reading as a pick delay and a vacuum-check flag (§2.7).

**The three missing subsystems**, in the order they cost the most:

1. ~~**Conveyor + inline handshake + signal tower** (§3.9)~~ — **built**, as
   `smt_contract::conveyor`: the three rails with per-section run/stop and jog, the
   board-position state machine, the SMEMA-style board-in / board-out handshake, and the
   three-lamp tower. Two gaps are carried as data rather than guessed at: no board sensor
   is mapped in our firmware on any section, and neither is the board stop/clamp, so
   "board in place" is the host's assertion (`TransportGap::ClampNotMapped`). Both are
   jobs for `docs/SCHEMATIC-WORKSHEET.md`.
2. ~~**Matrix trays and bulk vision feeding** (§3.5, §3.8)~~ — **built**, as
   `smt_job::tray`: four-corner taught matrix trays with bilinear cell interpolation (so
   a tray sitting at an angle in its nest still yields correct cell centres), row-major
   consumption that never picks a cell twice, the abnormal flag, and bulk trays whose
   pick point is `None` until vision locates a part — never the plate centre standing in
   for one. Authoring the vision template itself stays a vision-crate job.

   Two rows in §3.5 remain open because they are UI, not model: `GO TO row n` and
   derive / to-lead / new-template / save.
3. **Vision calibration as a first-class routine** (§3.10, §3.2) — **half built**. The
   nine-point flight calibration is done, as `smt_vision::nine_point`: a least-squares
   affine fit over the 3×3 matrix that recovers all six parameters (rotation included,
   which the old scalar mm/px model could not express), reports the residual, and refuses
   a fit that does not explain its own data. It is what lets
   `CameraCalibration::scale_validated` ever become `true`.

   Still open: **automatic feeder calibration** (§3.2) and the vision *template authoring*
   flow both routines share — those need the Halcon binding, which is behind the
   `hikvision-halcon-ffi` feature and has no SDK in this workspace.

**The cheap, high-value gaps — all four built.** Each was a small amount of data, and
each is the difference between a machine an operator can run a shift on and a demo.

| gap | now |
|---|---|
| nozzle masking (§3.7) | `head::HeadConfig::masked`; `smt_planner::batch` refuses a placement programmed onto a masked head by name rather than re-routing it silently |
| reject position (§3.9) | `smt_contract::stations` — untaught on this machine, and an untaught reject position **blocks production** |
| out-of-material tracking (§3.2) | `smt_job::material` — the 缺料 flag and the reel count kept apart, with a shortfall naming the placement that runs the lane dry |
| `精校` per package (§2.7) | `PackageDef::fine_calibration` — and reading the UI header order to model it turned up two mis-decoded columns (§2.7) |

**Built beyond the audit's own list**, because the same screenshots showed how much of an
operator's day the rewrite could not support:

| capability | module |
|---|---|
| multi-head batching from the program's 分组 column | `smt_planner::batch` |
| per-row run, slice run, 试贴 trial place, 补贴 rework pass | `smt_planner::execution` |
| fiducial board alignment (the transform, not just the marks) | `smt_planner::fiducial` |
| KiCad / Altium CSV import | `smt_job::csv_import` |
| 数据分析 production statistics, folded from the evidence archive | `smt_supervisor::statistics` |

**What is genuinely left**, and why:

* **Everything that needs the camera live** — vision template authoring (feeder, bulk,
  component and mark), exposure profiles, auto-centre finding, the flight-test and
  mark-camera tabs, automatic feeder calibration. All of it needs the Halcon binding,
  which is behind the `hikvision-halcon-ffi` feature and has no SDK in this workspace.
  The *data* those routines produce and consume is modelled; the routines are not.
* **Persistence of the libraries and templates** — save / import for the package library,
  the bulk library, tray data. Straightforward, and nothing is blocked on it.
* **Small per-lane and per-nozzle settings** — 连打 (continuous fire), 吸嘴回零
  (return-to-zero), 顶板延时 (top-plate delay), MARK search-window sizes, layout
  mode/count. Each needs one confirmed semantic before it is worth modelling; guessing
  them is how the 厚度 column got read as a delay for months.
* **The UI shell** — user login with authority levels, language selection, inspection.
  Note that the *authority* half already exists in the contract
  (`fault::AuthorizationLevel`, `ResetAuthority`); what is missing is authentication,
  i.e. establishing that a given operator actually holds the level their request claims.

**Deliberately not copying**: 点胶 glue dispensing (no dispenser fitted). And the vendor's
one-window-holds-everything layout — the rewrite's step order (job → setup → calibrate →
verify → run) exists because the vendor UI lets you press **start** from any tab with any
subset of these things untaught, which is exactly how a job places 61 parts into the wrong
place.
