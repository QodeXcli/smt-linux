# Hardware findings from machine inspection (2026-09-06)

Recorded from photographs of the opened machine. **Each item is tagged with how well it
is established**, because several of these overturn assumptions the code was built on and
the difference between "seen" and "inferred" decides how much rework is justified.

- **CONFIRMED** — legible in a photograph.
- **REPORTED** — the owner's observation at the machine; not visible in the photos alone.
- **INFERRED** — reasoning from the evidence; must be checked before code depends on it.

---

> **Update — several open questions below are now answered by the firmware.** The owner
> disassembled the controller image; see [FIRMWARE-FINDINGS.md](FIRMWARE-FINDINGS.md).
> In short: the host link is **UDP/Ethernet, not serial** (§1 "Ethernet actually used?"
> → yes); the controller reads **no vacuum ADC** (§2's shared-vs-per-head question is
> moot — there is no channel); `Z1..Z12` are **select** lines over six shared pulse
> channels (§1's open question → option 2); limit inputs are **Active-LOW** at the pin;
> and **no encoder returns to the MCU** (§3's racking detection cannot be done at the
> controller). The findings below are kept as recorded; where they conflict, the
> firmware document is the later and stronger source.

## 1. Control board — STM32F407ZET6

| Item | Status | Detail |
|---|---|---|
| MCU | CONFIRMED | `STM32F407ZET6`, LQFP144. The 144-pin package is consistent with per-head signals. |
| RJ45 jack | CONFIRMED | Present, with integrated magnetics. |
| Ethernet actually used? | **OPEN** | A populated jack does **not** prove the host link was Ethernet. The legacy report documents RS-232 @115200. Must be verified — see §5. |
| `Z1..Z12` connectors | CONFIRMED | Left side, with 74HC245-class buffers. |
| `吸气电磁阀` (suction solenoids) | CONFIRMED | Header, 12 positions. |
| `吹气电磁阀` (blow solenoids) | CONFIRMED | Separate header, 12 positions. |
| `贴头限位检测` (head limit/home) | CONFIRMED | 12 sensor inputs plus 5V/GND. |
| 24V solenoid drivers | INFERRED | Darlington array (ULN2803-class) on the right, switching the 24V valve coils. |
| **Nozzle stepper drivers are EXTERNAL** | INFERRED (strong) | Only small SOIC logic buffers on the left; **no heatsinks, no power packages, no large FETs** anywhere. A real stepper power stage cannot be dissipation-free. The board buffers logic-level STEP/DIR out through `Z1..Z12` to external driver modules. **To confirm: trace where the `Z1..Z12` cables terminate.** |

### Open question — what do the `Z1..Z12` lines actually carry?

Twelve nozzles needing STEP **and** DIR would be 24 signals, but the connector appears to
carry `Z1..Z12` plus power. So one of these must be true, and they imply very different
firmware:

1. `Z1..Z12` are **STEP** lines with a **shared DIR** (workable if only one nozzle moves
   at a time, or all move together);
2. `Z1..Z12` are **enable/select** lines and a shared STEP/DIR bus drives the selected
   nozzle;
3. DIR is carried on a second connector not yet identified.

**Do not model the per-head Z axis until this is settled** — each option changes the
control loop.

## 2. Pneumatics

| Item | Status | Detail |
|---|---|---|
| Valve model | CONFIRMED | `HIGHEND H103-DM`, `DC24V 1.2W`, **`3/2 NC`**, `P 0~7bar`, `100%ED`. (`CLAUDE.md` writes it `H1O3-DM`; the label reads `H103-DM`.) |
| Bank photographed | CONFIRMED | 8 valves on an aluminium manifold, 8 clear silicone tubes to the nozzles, blue manual overrides. |
| One valve pair per head | INFERRED | The board carries **separate** `吸气` and `吹气` headers of 12. The photographed bank of 8 is therefore likely the **vacuum** bank, with a second blow bank elsewhere. **To confirm: locate the second manifold.** |

### ⚠ This breaks the contract's valve model

`smt_contract::pneumatic::ValveBank` models exactly **two** valves (`VacuumPick`,
`PurgeBlow`) with **global** mutual exclusion. The real machine has up to 12 vacuum and 12
blow valves — **one pair per head** — so mutual exclusion is a **per-head** invariant, not
a machine-wide one. Two heads may legitimately be in opposite states at the same instant.
The current type would either forbid legal states or fail to forbid illegal ones.

## 3. Gantry servos

| Item | Status | Detail |
|---|---|---|
| Model | CONFIRMED | `60E7L-M01330`, Haijie Jiachuang. `Tn 1.27 N·m`, `Pn 0.4 kW`, `Un 220V`, `In 2.6A`, 60 mm flange. |
| Closed loop | CONFIRMED | An encoder connector is present on the motor body. |
| Drive coupling | CONFIRMED | Timing-belt pulley on the shaft. |
| Three motors present | REPORTED | Owner's observation at the machine. |
| Assignment X / Y1 / Y2 | INFERRED | Standard for a wide gantry (dual-drive Y prevents racking). Not provable from the photos. |
| ~~Step/dir differential line driver~~ | ⚠ **WRONG — corrected 2026-09-18** | It is **single-ended open-collector with a common positive**, not a differential pair. See below. |

#### ⚠ The step/dir interface is open-collector, not a line driver (2026-09-18)

The old drive's own wiring guide (`实物接线图`, vendor listing graphic — the drive **model's**
interface, not a photograph of this installation) gives two options on its 44-pin `CN1`:

```text
5V 控制线              24V 控制线
  5#  5V+               21#  脉冲-   pulse−
  6#  5V+               22#  方向-   direction−
 21#  脉冲-   pulse−     7#  公共端 24V+   common
 22#  方向-  direction−
```

Both are **common-positive, sinking**: the `+` side is tied to the supply and the controller
pulls `pulse−` and `direction−` **low**. So the gantry board's step/dir outputs are
open-collector sinks. Nothing here is differential.

⚠ The old table called it a differential line driver, marked REPORTED/INFERRED with the
reasoning "typical for this class of drive". It was typical, and it was wrong — a category
guess standing in for an observation. It also said the point "affects interface hardware, not
firmware logic", which is true and is exactly why it went unchecked for so long.

⚠ **Which of the two voltages this machine used is NOT established.** Reading it off the
existing control cable settles it: a common wire landing on pins 5 & 6 means the 5 V option,
one landing on pin 7 means 24 V. That answer decides the new drive's wiring and, on a 24 V
input, whether a current-limiting arrangement is required.

### ⚠ Gantry racking is a mechanical-damage hazard

If Y1 and Y2 are two independently commanded axes, then commanding them to **different**
targets twists the gantry. This must become a hard invariant in firmware: Y1 and Y2 step
targets are equal, save for a calibrated squaring offset. Note that **nothing detects
racking**: the E-stop cuts the motors when a person presses it, but no sensor and no
software will notice the gantry twisting.

**Blocking question:** is Y2 slaved to Y1 **inside the servo drive** (electronic gearing),
or must the controller emit two synchronised pulse trains? This decides whether the
firmware has one Y axis or two.

## 4. Consequences for the codebase

1. **`AXES = 4` (X/Y/Z/R) is wrong.** Per-head Z steppers and per-head home sensors are
   confirmed. The real topology is a gantry group plus N head axes.
2. **Where is R (rotation)?** Not identified in any photograph. The `Z1..Z12` connectors
   are Z only. Either rotation lives on another board, is mechanically shared, or is
   carried on an unidentified header. **Unresolved — do not assume it exists per head.**
3. **The step generator needs axis *groups*.** `smt_firmware::stepgen` applies Bresenham
   with a single dominant axis across all axes. Applying that to gantry **and** nozzle Z
   together is wrong: a slow Z would drag the gantry off its commanded feed rate. Correct
   structure: one tightly-coordinated group for the gantry (X, Y1, Y2), with the head Z
   axes generated independently. The algorithm itself generalises; it must simply be run
   per group.
4. **Host link may not be serial.** `smt_contract::runtime_contract::SerialLinkProof` is
   built specifically around UART health. If the link turns out to be Ethernet/UDP, that
   proof needs a sibling — this is exactly the kind of change the contract layer was
   designed to absorb, but it is not free.

## 5. What to verify next, in priority order

1. **Y2 slaved in the drive, or a second controller axis?** (decides the axis count)
2. **What do `Z1..Z12` carry — step, or select?** (decides the head control loop)
3. **Where is R driven from?** (may not exist as we modelled it)
4. **Is the RJ45 populated with a PHY and was it used?** Capture live traffic on both the
   UART header and the Ethernet port before the machine is repurposed. The legacy report
   says RS-232; the jack says maybe otherwise. Evidence beats both.
5. **Locate the second (blow) manifold** and confirm the per-head valve pairing.

---

## 6. Servo replacement — 2026-09-18 (owner)

The owner has fitted a **Delta ASD-A2-0421-F** drive and **ECMA-C20604RS** motor (400 W,
220 V, 60 mm frame) in place of one of the gantry servos.

Everything in this section marked **MANUAL** is read out of the owner's own copy of
`DELTA_IA-ASD_ASDA-A2_UM_EN_20230510`, with the page number given. That is a stronger
source than anything else in this file, and it supersedes the guesses the section was
first written from.

⚠ **`CLAUDE.md` says the owner "has explicitly decided not to replace the motion hardware
right now". That is no longer true**, and this entry is the record the project's own rule
requires before that text is changed. ⚠ **Which axis — X, Y1 or Y2 — is not yet stated**, so
the brief has not been edited: a correction that names the wrong axis is worse than a stale
one that names none.

### What carries over and what does not

| | old drive | Delta ASD-A2 |
|---|---|---|
| `CN1` | 44-pin, `5#`/`6#`/`7#`/`21#`/`22#` | **50-pin**, different numbering entirely |
| step/dir | open-collector, common positive | open-collector **or** line driver — MANUAL p. 3-45/3-47, wiring options `C3-1`…`C3-4` and `C4-1` |
| encoder | own `CN2` | own `CN2`, 5 conductors — **not** interchangeable |
| power in | `L1 L2` single-phase 220 V | `L1C`/`L2C` control **plus** `R`/`S` main — MANUAL p. 3-5 |

⚠ **No pin from the old drive transfers.** The connectors differ in pin count and family; the
old control cable cannot be plugged in, and its numbering means nothing on the new drive.

### ⚠⚠ The "110 V" on the nameplate is the drive's OUTPUT, not its supply

Raised by the owner on 2026-09-18: *"the servo motor is 110 V, not 220"*. The number is
real and the reading is wrong, and getting this backwards destroys hardware in one
direction and produces a baffling undervoltage fault in the other. Three lines of the
manual settle it:

1. **MANUAL p. 1-3**, the drive nameplate: `INPUT : 200~230V 3PH 50/60Hz 1.86A` /
   `200~230V 1PH 50/60Hz 3.22A`, and on the line below,
   **`OUTPUT : 110V 0-250Hz 2.6A`**. `OUTPUT` is what the drive sends to the motor.
2. **MANUAL p. 1-3**, the *motor* nameplate example `ECMA-C10602ES`: `INPUT: VAC 110`.
   A Delta 220 V-class servo motor's own plate reads 110 V, because the motor is fed from
   the drive, not from the mains.
3. **MANUAL p. 1-7**, the model code: the letter straight after `ECMA-` is the voltage.
   `C = 220V/3,000 rpm`, `E = 220V/2,000`, `F = 220V/1,500`, `G = 220V/1,000`,
   `J/K/L/M = 400V`. **There is no 110 V motor in the family.** `ECMA-`**`C`**`20604RS`
   is therefore a 220 V motor, and the `2` that follows is the *encoder* digit, not a
   voltage.

**MANUAL p. 11-1**, ASDA-A2 220V series: permissible supply `200 to 230 VAC, -15% to 10%`
— a floor of **170 V**. 110 V is not a low-but-tolerable supply; it is below the range.

⚠ **If the workshop mains is 110 V, this drive cannot be fed from it directly.** That needs
a step-up transformer sized for the drive's inrush, not for its 400 W rating.

### Decoding the two model numbers (MANUAL p. 1-6, p. 1-7)

`ASD-A2-`**`04`**`21-F` — `04` = 400 W, `21` = 220 V single-/three-phase, `F` = full-function
(CN1 / CN2 / CN3 as documented here).

`ECMA-`**`C`**`2`**`06`**`04`**`R`**`S`:

| field | value | meaning |
|---|---|---|
| `C` | 220 V / 3,000 rpm | **220 V**, see above |
| `2` | encoder | incremental, **17-bit** — not absolute, so **no battery box is needed** |
| `06` | frame | 60 mm |
| `04` | power | 400 W |
| `R` | shaft | keyway with fixed screw holes, **no brake**, with oil seal |
| `S` | shaft dia. | standard |

The `R` closes open item 3 below: **the new motor has no holding brake.** The gantry axes
are horizontal, so this is a fact rather than a hazard — but it means no `BRKR` output is
required and nothing holds the axis when power drops.

### Wiring, as the manual gives it

**Mains, single-phase (MANUAL p. 3-5, "Wiring Method of Single-phase Power Supply",
for 1.5 kW and below).** The two supply conductors land on **`R` and `S`**; **`T` is left
unconnected**. The same two conductors also feed **`L1C` and `L2C`** (control power),
tapped *upstream* of the main contactor so the control circuit stays alive when the main
power drops. Earth to the drive's ground terminal. Motor `U V W` and its earth to the
motor — phase order matters, and a swapped pair runs away rather than failing safe.

**Encoder, `CN2` (MANUAL p. 3-10).** Five conductors, **straight 1:1** — the manual states
that core 1 at the drive's `CN2` connects to core 1 at the motor's encoder connector:

| pin | signal | wire colour |
|---|---|---|
| 1 | `T+` | white |
| 4 | `T−` | white/red |
| 7 | `DC+5V` | brown |
| 8 | `GND` | blue |
| 9 | shield | — |

Pins 2, 3, 5 and 6 are Reserved. This is a two-wire serial link, not the A/B/Z quadrature
pairs of the old motor, so **the old encoder cable cannot be reused even conductor by
conductor**.

**Step/dir, `CN1` — open-collector NPN using the drive's own 24 V (MANUAL p. 3-45,
option `C3-1`).** This is the option that matches the gantry board's outputs as §3
establishes them (common positive, controller sinks):

| do | pins |
|---|---|
| jumper inside the drive | `VDD (17)` → `PULL HI_S (35)` |
| board's *pulse−* output | → `/PULSE (41)` |
| board's *direction−* output | → `/SIGN (37)` |
| board's signal ground | → `COM− (45)` |
| servo-on | `DI1 SON (9)` → `COM− (45)`, with `VDD (17)` → `COM+ (11)` |

`PULSE (43)` and `SIGN (36)` stay **unconnected** in this option. Screened cable, screen
landed at the drive.

⚠ **Open-collector caps the pulse rate at 200 kpps** (MANUAL p. 11-1); line driver would give
500 kpps but needs a differential source the gantry board does not have. At the migrated
scale of 100 pulses/mm that ceiling is 2 m/s, so it does not bind — but it is a ceiling this
project did not previously have.

⚠ **`DI6 (32)`, `DI7 (31)` and `DI8 (30)` default to `NL`, `PL` and `EMGS`, and all three are
contact-B: an *open* input is an alarm** (MANUAL p. 3-39, p. 5-2). On this machine the limit
switches are read by the gantry controller board, not by the drive, so those three inputs
have nothing to drive them. Either wire them closed to `COM−` or set
**`P2-15 = P2-16 = P2-17 = 0`**. A drive that alarms the moment it is powered is the
expected symptom if neither is done.

⚠⚠ Disabling `P2-17` disables the drive's own `EMGS` input. That is **not** a safety
downgrade here only because this machine never used it: the E-stop cuts the motor power
path directly, ahead of the drive (`docs/SAFETY-RESIDUALS.md`). It remains single-channel,
with no external device monitoring and no guard interlock, and **it needs a person** —
nothing stops this machine automatically. Fitting a drive that *has* an `EMGS` input and
then switching it off should be a recorded decision, not a commissioning shortcut.

**Command type (MANUAL p. 8-37).** `P1-00` defaults to `0x0002` = *pulse + symbol*, i.e.
pulse/direction. That is already what the gantry board emits; no change needed. Confirm
`P1-01` is the `PT` position mode before trusting it.

### ⚠ The calibration consequence, which is the part that touches this project

`QsDsumaT9L = 100 pulses/mm` for X was confirmed against a **live capture taken with the old
drive**. Pulses-per-millimetre is set by the drive's **electronic gear ratio**, a parameter on
the new drive — so the confirmed figure is now a property of hardware that is no longer
fitted.

The cheap fix is to make the new drive match rather than to re-derive everything:

> Set the Delta's electronic gear ratio so that **100 pulses = 1 mm** still holds.

Then `QsDsumaT9L`, the initial stop position, the feeder coordinates and the nozzle offsets
all stay valid and nothing needs re-measuring. ⚠ Verify with a ruler afterwards (the console's
scale check) — a gear ratio that is right in arithmetic and wrong in the drive is not visible
from the host.

**The arithmetic (MANUAL §7.6; `P1-44` / `P1-45` at p. 8-69).** The ASDA-A2's internal
encoder unit is **1,280,000 pulse/rev, fixed**, whatever the motor's own encoder bit depth.
The gear ratio maps commanded pulses onto it, and the manual states the ratio is the same in
`PT` and `PR` modes:

```
P1-44 (numerator)     1280000
─────────────────  =  ───────      P = input pulses the host must send for one motor turn
P1-45 (denominator)      P
```

With `L` = the millimetres the axis travels per motor revolution (pulley pitch diameter ×
π, straight off the belt — it is **not** in any file we hold), the target is

```
P = 100 × L        →      P1-44 / P1-45  =  1280000 / (100 × L)
```

⚠ **`L` is the one number this calculation needs and the one number nobody has measured.**
It is measurable in a minute with the motor uncoupled or unpowered: mark the belt and the
pulley, turn the shaft exactly one revolution by hand, measure how far the carriage moved.
Until `L` is known the ratio cannot be set, and until the ratio is set the axis moves on a
scale this project cannot vouch for.

The factory defaults are `P1-44 = 128`, `P1-45 = 10` — a ratio of 12.8, i.e. **100,000
pulses per motor revolution**. Against a plausible `L` of 60–100 mm/rev that is roughly a
thousand times finer than the 100 pulses/mm this machine's coordinates assume, so an axis
left on defaults will crawl rather than run away.

⚠ The manual's own warning on `P1-45` is worth quoting verbatim: *"If the setting is wrong,
the servo motor will easily have sudden unintended acceleration."* The error in the other
direction is not slow — it is a gantry accelerating into a hard stop, on a machine where
**neither board enforces a travel limit** (`SafetyResidual::NoControllerSideTravelLimit`)
and nothing stops it automatically. Set this parameter with the belt off the axis, or with
someone's hand on the E-stop, which on this machine is the only thing that stops it, is
single-channel, has no external device monitoring and no guard interlock, and **needs a
person**.

⚠ Until that is done and verified, the axis moves on a scale this project cannot vouch for,
and **neither board enforces a travel limit** (`SafetyResidual::NoControllerSideTravelLimit`).

### Open

1. **Which axis** was replaced. Still unanswered, and `CLAUDE.md` still cannot be corrected
   without it.
2. **Which voltage option** the old control wiring used — 5 V (pins 5 & 6) or 24 V (pin 7).
   The manual narrows why this matters: the A2's open-collector options are **24 V only**
   (`C3-1`…`C3-4`; the 5 V option `C4-1` is line-driver and needs a differential source the
   gantry board does not have). So under `C3-1` the board's output transistors will stand off
   **24 V** and sink ~24 mA. If the old wiring was the 5 V option, those transistors may be
   5 V parts — **check before connecting**, or the first pulse is the last one.
3. ~~Whether the new motor's `RS` suffix includes a holding brake.~~ **Answered 2026-09-18
   from the manual: `R` = no brake, with oil seal.** Whether the *old* motor had one is still
   unrecorded.
4. The `Y2 slaved to Y1?` question of §3 is **reopened** if the replaced axis is Y1 or Y2:
   electronic gearing set inside the old drive does not survive into the new one.
5. **`L`, the belt travel per motor revolution** — see the gear-ratio arithmetic above. This
   is now the single blocking measurement for the axis to move on a trustworthy scale.
6. **Is the workshop supply 220 V or 110 V?** Raised by the owner's 2026-09-18 message. The
   drive's floor is 170 V; on a 110 V supply a step-up transformer is mandatory. Settled by
   a meter across the incoming pair, not by the nameplates.
