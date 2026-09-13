# `贴片机运行参数.txt` — the machine's own configuration

Everything this machine is calibrated with lives in **one file**, beside the vendor
executable. It was recovered from the backup of the shop's Windows host on 2026-09-12 and
its structure was derived from the vendor application's IL, not guessed from its contents.

⚠ **UTF-16LE, and that is not cosmetic.** The vendor reads it with an explicit
`StreamReader(stream, Encoding.Unicode)`. A re-encoded UTF-8 copy — and one exists in the
backup — will not load in the original software. Anything that round-trips this file keeps
the encoding.

```bash
iconv -f UTF-16 贴片机运行参数.txt | sed -n 2p        # the line that matters most
```

## Shape

Line 1 is a header and is **discarded** (`ReadLine(); pop`). Every other line is
comma-separated and read **sequentially**, so **line order is the schema** — inserting a
line silently reassigns everything below it. Read in `Form1::.ctor`, *not* `Form1_Load`.

## What each line is

| line | vendor label | columns | this machine | notes |
|---|---|---|---|---|
| 1 | `===***贴片机运行数据***===` | — | — | header, discarded |
| 2 | `脉冲当量` — pulse equivalent | `Xmc, Ymc, Zmc, Amc, Bmc` | `100,100,100,6400,400` | see below |
| 3 | `初速度` — initial speed | X, Y, Z, A, B | `10,10,100,10,400` | uploaded as `61S`/`62S`/`61p` |
| 4 | `高速度` — high speed | X, Y, B, C, Z, A | `50,50,300,100,800` | probably bands 71–74 |
| 5 | `加速度` — acceleration | X, Y, Z, A | `5,5,100,10` | probably bands 81–82 |
| 6 | `复位速度` — homing speed | X, Y, Z, A | `900,900,300,500` | probably bands 91–92 |
| 7 | `初始停止位` — initial stop position | X, Y, Z, A | `113.33, 135, 2, 50` | **uniform across all four axes** |
| 8 | mixed — see below | X, Y, Z, A | `-660, -430, 100, 30` | ⚠ **not one quantity** |
| 12 | nozzle offsets 1–4 | 4 × (x, y) | see below | |
| 13 | nozzle offsets 5–8 | 4 × (x, y) | see below | |
| 14 | nozzle offsets 9–12 | 4 × (x, y) | see below | |
| 18 | col 5 = purge time | — | — | so the designer default of 20 is not this machine's value |
| 19 | Z reset, 4 per group | — | `10,10,10,10` | uploaded as `51p`/`52p`/`53p` |

Lines 20–21 are **not yet mapped**; lines 9–11 are mapped in shape only and lines 15–17 are
identified below. They are recorded as unmapped rather
than assumed empty: line order is the schema, so an unmapped line is not a harmless one.

## Line 2 — the pulse equivalents

| column | field in the vendor app | unit | value | confidence |
|---|---|---|---|---|
| 0 `Xmc` | `QsDsumaT9L` | pulses/mm | **100** | ✅ independently pinned by a live X-jog capture |
| 1 `Ymc` | `C98sruTIGY` | pulses/mm | 100 | read only |
| 2 `Zmc` | `V3LshEnSL2` | pulses/mm | 100 | read only — **no check of any kind** |
| 3 `Amc` | `GuHs3EeUj1` = `Amc`/360 | pulses/degree | 6400 → 17.7̄ | self-consistent: 90° → exactly 1600 |
| 4 `Bmc` | `SW5slXKh08` (`textBoxBmc`) | pulses/mm | 400 | **the rail-width motor** — see below |

X and Y are **separate fields** in the vendor's software and its jog handlers use one each.
They happen to be equal here, so a single `UNITS_PER_MM` is numerically right — by
configuration, not by identity.

⚠ Column 0 is confirmed, column 3 is only self-consistent, and **column 2 has nothing at
all**. Self-consistency is not measurement. Z is the axis that moves toward the board.

⚠ **Column 4 stopped being "unused" on 2026-09-13.** `Bmc` is the rail-width motor's scale:
the vendor's `调节轨道` handlers build `10 + round(mm × Bmc) + B`, and the designer panel
holding `textBoxBmc` is captioned `PCB宽度调节步进电机参数` — "PCB width adjustment stepper
motor parameters". **This corrects a number.** `docs/udp-protocol.md` §9.6 read the captured
`1012800B` as ≈128.00 mm by applying the X/Y scale of 100 pulses/mm to a motor that has its
own. At 400 it is **32.00 mm** — a four-fold error from assuming one axis's scale carries to
another, in a file whose whole point is that each axis has its own column.

## Lines 3–6 — the speeds, and the one that explains a slow machine

```text
line 3  初速度    10,10,100,10,400
line 4  高速度    50,50,300,100,800
line 5  加速度    5,5,100,10
line 6  复位速度  900,900,300,500
```

**X and Y home at 900 and run at 50.** Eighteen times faster to go home than to go
anywhere. That ratio is the answer to a complaint from the floor on 2026-09-13: the gantry
jogs slowly, and raising `10<percent>f` to 100 made it faster but not fast. It would — the
percentage is a percentage *of line 4*, and 100 % of 50 is 50.

So the lever that makes this machine faster is line 4, uploaded as `71<v>S` / `72<v>S`.
`smt_link::udp::encode_gantry_high_speed` emits exactly those two datagrams, pulled out of
the twenty-frame upload so the speed can be raised without re-running a sequence that, on
2026-09-12, turned out not to be inert.

⚠ **Three things are not known and none of them should be filled in by assumption.**

1. **The unit.** Nothing says mm/s, pulses/s, or a controller-internal figure. The only
   thing measured is the *ratio* to a homing speed the operator can watch.
2. **The ceiling.** The vendor clamps `10<percent>f` at 120 sites and clamps this value at
   none. There is no evidence about what the drive does when it is too high.
3. **The mapping.** Only line 3 is *pinned* to a band, by `61S`/`62S`/`61p`. Bands 71–74,
   81–82 and 91–92 are read as lines 4, 5 and 6 from the file's own line order and nothing
   else. The 50-against-900 ratio is *consistent* with the reading — a machine that visibly
   homes faster than it jogs is that mapping showing on the floor — but consistency is not
   confirmation, and the floor test that would confirm it is: does `复位` move faster than a
   jog?

⚠ And raising a top speed raises the speed at which a wrong target is pursued. Neither
board enforces a travel limit (`SafetyResidual::NoControllerSideTravelLimit`), and the
E-stop that ends such a move is single-channel, has no external device monitoring, no guard
interlock, and **needs a person's hand**.

## Lines 9–11 — a second twelve-nozzle table

Twelve `(x, y)` pairs, like lines 12–14, with `y ~ +58` where lines 12–14 sit at `y ~ -351`.
The X *steps* between consecutive entries track lines 12–14 closely for nozzles 1–8:

| step | lines 9–11 | lines 12–14 |
|---|---|---|
| 1→2 | 22.36 | 22.25 |
| 2→3 | 22.07 | 21.95 |
| 3→4 | 21.90 | 21.90 |
| 4→5 | 20.61 | 20.60 |
| 5→6 | 22.86 | 22.90 |
| 6→7 | 23.63 | 23.60 |
| 7→8 | 21.46 | 21.60 |
| 8→9 | **43.37** | **70.88** |

The same twelve nozzles measured against a different reference — a second camera or a
second taught frame is the obvious reading, and it is only a reading. ⚠ The 8→9 gap differs
between the two tables (43.37 vs 70.88), so they are **not** the same numbers plus a
constant, and treating either as derivable from the other would be wrong. Which reference
each belongs to is not decided by the file, and is not guessed here.

⚠ Lines 9–11 also inherit the two-population warning of lines 12–14: entries 9–12 step by
exactly 22.00 and share a `y` of 57.9 to one decimal. Nominal, not taught.

## Lines 15–17 — the camera block, held twice

These three lines are **the same 24 values as the first 24 of `xjsj.txt`'s camera block**,
re-wrapped eight to a line. Checked value by value, not by eye:

```text
贴片机运行参数.txt  lines 15,16,17  ->  24 values
xjsj.txt            lines 12,13     ->  31 values
the first 24 are identical
```

`xjsj.txt` carries seven more that `贴片机运行参数.txt` does not:
`20000, 20000, 20000, 500, 500, 500, 20`.

⚠ **The same calibration lives in two files, and one of them is a truncation of the other.**
Edit either and the other goes stale with nothing to notice it. Whichever file the vendor's
software reads *last* wins, and which that is has not been traced. Anything this project
writes must write both or neither — and `docs/MIGRATION-PLAN.md` should treat the pair as
one value with two homes, not as two sources that happen to agree.

That is also the reason to say what this block *is* only as far as it is known: it sits in
the camera calibration file, it begins with a `True`, and the twenty-two numbers after the
leading `1.5, 6.4` are small signed offsets in the ±30 range. Naming them per-nozzle camera
offsets would fit and is not established, so it is not written down as though it were.

## Line 8 — two different quantities in one row

| column | field | group box | value | meaning |
|---|---|---|---|---|
| 0 | `Xxc` | `X负限位` | −660 mm | negative travel **limit** |
| 1 | `Yxc` | (same group) | −430 mm | negative travel **limit** |
| 2 | `Zxc` | `最大行程` | 100 mm | maximum **stroke**, positive |
| 3 | `Axc` | `最大行程` | 30 | maximum **stroke**, positive |

Columns 0 and 1 independently confirm `LEGACY_X_LIMIT_MM` and `LEGACY_Y_LIMIT_MM`, which
this repository has carried since Phase 0 from an unrelated source.

⚠ Columns 2 and 3 do **not** extend that pattern. Reading `100` as "the Z limit" gets the
sign and the meaning both wrong. Line 7 *is* uniform across all four axes; line 8 is not,
and a row being regular is no evidence about the next row.

⚠ **Neither controller enforces any limit.** The vendor's limits are a host-side comparison
that blocks the move before the datagram is built, and no command in any band sends a limit
to either board. Whatever software drives this machine is the only thing between a wrong
target and a mechanical end stop. See `SafetyResidual::NoControllerSideTravelLimit` and
`docs/SAFETY-RESIDUALS.md`.

## Lines 12–14 — the twelve nozzle offsets

Four `(x, y)` pairs per line. Nozzle *N* is line `12 + (N−1)/4`, column `2 × ((N−1) mod 4)`.
Nozzle 1 is the reference the `30F`…`41F` camera-trigger table is computed against; the `y`
columns are present and the `F` command does not use them.

| nozzle | X (mm) | X − X₁ | pulses | step |
|---|---|---|---|---|
| 1 | −149.74 | 0 | reference | — |
| 2 | −171.99 | −22.25 | 2225 | 22.25 |
| 3 | −193.94 | −44.20 | 4420 | 21.95 |
| 4 | −215.84 | −66.10 | 6610 | 21.90 |
| 5 | −236.44 | −86.70 | 8670 | 20.60 |
| 6 | −259.34 | −109.60 | 10960 | 22.90 |
| 7 | −282.94 | −133.20 | 13320 | 23.60 |
| 8 | −304.54 | −154.80 | 15480 | 21.60 |
| 9 | −375.42 | −225.68 | 22568 | **70.88** |
| 10 | −397.42 | −247.68 | 24768 | 22.00 |
| 11 | −419.42 | −269.68 | 26968 | 22.00 |
| 12 | −441.42 | −291.68 | 29168 | 22.00 |

⚠ **These are not one population.** Nozzles 1–8 step irregularly (20.60 … 23.60) and each
has its own Y (−351.21 … −351.71) — the signature of *taught* values. Nozzles 9–12 step by
exactly 22.00 and share an **identical** Y of −348.15 to two decimals — the signature of
*nominal, untaught* values. The 70.88 mm gap between 8 and 9 matches no 22 mm pitch.

Carrying all twelve at one confidence would let four nominal numbers pass as calibration,
and a nominal nozzle offset places a part where the machine *believes* the nozzle is.
Recorded as a blocking `MigrationGap`.

## How to read it without the machine

```bash
iconv -f UTF-16 贴片机运行参数.txt > /tmp/params.txt
sed -n '2p;7p;8p;12,14p' /tmp/params.txt
```

⚠ Nothing read from this file is *measured*. Every value enters as
`ParameterSource::MigratedLegacyCalibration` with `ValidationState::Unvalidated`, and
`docs/MEASUREMENT-PROTOCOL.md` still decides what the machine actually does. A value that
was right for the vendor's machine and is wrong for this one, trusted for a lift, is the
nozzle driven into the board — and the E-stop that would end that is single-channel, has no
external device monitoring and no guard interlock, and **needs a person's hand**.
