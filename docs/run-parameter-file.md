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
| 3 | `初速度` — initial speed | X, Y, Z, … | — | uploaded as `61S`/`62S`/`61p` |
| 4 | `高速度` — high speed | X, Y, Z, … | — | probably bands 71–74 |
| 5 | `加速度` — acceleration | X, Y, Z, … | — | probably bands 81–82 |
| 6 | `复位速度` — homing speed | X, Y, Z, … | — | probably bands 91–92 |
| 7 | `初始停止位` — initial stop position | X, Y, Z, A | `113.33, 135, 2, 50` | **uniform across all four axes** |
| 8 | mixed — see below | X, Y, Z, A | `-660, -430, 100, 30` | ⚠ **not one quantity** |
| 12 | nozzle offsets 1–4 | 4 × (x, y) | see below | |
| 13 | nozzle offsets 5–8 | 4 × (x, y) | see below | |
| 14 | nozzle offsets 9–12 | 4 × (x, y) | see below | |
| 18 | col 5 = purge time | — | — | so the designer default of 20 is not this machine's value |
| 19 | Z reset, 4 per group | — | `10,10,10,10` | uploaded as `51p`/`52p`/`53p` |

Lines 9–11, 15–17 and 20–21 are **not yet mapped**. They are recorded as unmapped rather
than assumed empty: line order is the schema, so an unmapped line is not a harmless one.

## Line 2 — the pulse equivalents

| column | field in the vendor app | unit | value | confidence |
|---|---|---|---|---|
| 0 `Xmc` | `QsDsumaT9L` | pulses/mm | **100** | ✅ independently pinned by a live X-jog capture |
| 1 `Ymc` | `C98sruTIGY` | pulses/mm | 100 | read only |
| 2 `Zmc` | `V3LshEnSL2` | pulses/mm | 100 | read only — **no check of any kind** |
| 3 `Amc` | `GuHs3EeUj1` = `Amc`/360 | pulses/degree | 6400 → 17.7̄ | self-consistent: 90° → exactly 1600 |
| 4 `Bmc` | — | — | 400 | unused by any command we have decoded |

X and Y are **separate fields** in the vendor's software and its jog handlers use one each.
They happen to be equal here, so a single `UNITS_PER_MM` is numerically right — by
configuration, not by identity.

⚠ Column 0 is confirmed, column 3 is only self-consistent, and **column 2 has nothing at
all**. Self-consistency is not measurement. Z is the axis that moves toward the board.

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
