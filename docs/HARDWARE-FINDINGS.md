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
| Step/dir differential line driver | REPORTED/INFERRED | Typical for this class of drive; affects interface hardware, not firmware logic. |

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
