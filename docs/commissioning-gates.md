# Commissioning gates — the three non-software blockers

These are **hardware / process prerequisites, not code.** None is satisfied by
software, and none may be "worked around" in firmware. Each is a go/no-go gate,
listed in the order it binds. They sit in front of the phase plan in
`ARCH-SMT-3.1.md`; a phase does not start until its gate is green.

> Context already established: E-stop installed and readable (2026-09-07), active-low
> field inputs, position tracked by counting emitted pulses (no encoder feedback) —
> see `firmware-findings.md` and the SAFETY notes in `measurement-protocol.md`.

---

## Gate 1 — Hardware E-stop, before the first commanded motion (NOT before flashing)

**Severity: highest.** Three 400 W servos. The first thing that must exist is not a
code path — it is a wire. It now exists; what is left is proving it.

**Requirement.** A normally-closed (NC) mushroom E-stop in **series with the
contactor that feeds the servo-drive power**, so pressing it removes drive power
directly — independent of the MCU, the firmware, and the host. This is a power-path
interlock, **not** a GPIO input the firmware reads. Cheap, off-the-shelf.

**Binds before: Phase 3 (first host-commanded motion) — not Phase 5.** The machine
must not move under the new stack until this is installed. Flashing (Phase 4) does
not require it; *moving* does.

**Status: INSTALLED (per operator, 2026-09-07).** An NC mushroom E-stop is wired in
series with the drive-power contactor, and the controller stays locked out until the
button is released — so the state reaches the controller as an input as well. The wire
— the part software cannot provide — now exists.

**Acceptance — one remaining one-time test.** With drives enabled and an axis
jogging, press E-stop: the axis must stop **with the MCU held in reset** (proves the
firmware is not in the loop), and the drive DC bus must be measured de-energising.
Tick this the first time drives are powered; until it is ticked, treat the interlock
as installed-but-unverified.

*Honest scope: this is a power-path interlock that cuts drive power independently of
the firmware — it removes the injury risk during jogging. It is **not** a monitored
dual-channel STO, so software `SafetyState` stays `SoftwareOnly`; do not let the new
button be mistaken in code for a certified safety function.*

---

## Gate 2 — Measured motion limits, before any speed above the placeholder

**State.** The `[limits]` in config are a **deliberately-slow placeholder.** Running
faster on a guess risks stall / following-error on axes with no encoder feedback to
catch it.

**Requirement.** Measure the legacy machine's real per-axis **max velocity and
acceleration**, then set `[limits]` (X / Y / Z / R) from those with margin. Sources,
cross-checked against each other:
- the field session's observed jog + move timing (same session that yields
  `steps_per_mm` — see `udp-protocol.md §7`);
- the legacy speed parameters already in the migrated config files (feeder/package
  speed fields), as a sanity bound.

Do **not** raise speed by extrapolating from the placeholder.

**Binds before:** commanding any motion above the placeholder rate.

**Acceptance.** `[limits]` populated per axis from measured values (not defaults); a
move at the limit completes without stall or following-error on a legacy-equivalent
trajectory.

---

## Gate 3 — Proven flash-restore path, before erasing the only working firmware

Before erasing the one controller image that is known to run the machine:

1. **Confirm SWD access** — ST-Link on SWDIO / SWCLK / GND / (n)RESET, via header or
   test points on the board.
2. **Read the current on-chip flash out** — because `Template.hex` may be a **build
   artifact**, not byte-identical to what is actually programmed and running. Read
   protection (RDP) state must be checked *first*: if RDP level 1 is set, disabling it
   triggers a **mass erase** — so reading RDP state is itself part of this gate.
3. **Prove the round-trip is reversible before erasing** — demonstrate
   read → erase → re-write the read-back image → **verify → boot**, and confirm the
   machine behaves identically.

**Binds before:** any Phase-4 firmware-replacement erase.

**Acceptance.** A verified read→erase→write→verify→boot round-trip using the board's
*own* read-back image. **If RDP blocks readout: STOP — you cannot prove restore, so do
not erase.** Source or reconstruct a known-good image first; an un-restorable brick of
the only working controller is the one irreversible failure here.

---

## Go / no-go summary

| gate | blocks | satisfied by | irreversible if skipped? |
|---|---|---|---|
| 1 · E-stop in series with drive contactor | **first motion (Phase 3)** | ✅ INSTALLED 2026-09-07 — acceptance test (stops with MCU in reset) pending | no, but it is the injury risk |
| 2 · measured `[limits]` | speed above placeholder | field measurement + legacy speed params | no (stall/damage risk) |
| 3 · proven flash restore | erasing firmware (Phase 4) | SWD read-back + verified round-trip | **yes — bricks the only working controller** |

Ordering to remember: **E-stop before motion, restore-proof before erase.** Neither
is gated on the other, and neither is a software task.
