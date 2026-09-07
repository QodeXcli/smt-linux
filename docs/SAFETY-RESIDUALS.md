# Safety residual register

> **This machine has no hardware E-stop.** Nothing in this repository changes that,
> and no part of this software can compensate for it. Read this page before working
> on any code path that commands motion.

This is the human-readable companion to `smt_contract::safety_state::SafetyResidual`.
The enum is the authority — it is what the code checks and what the tests assert on —
and this page explains each entry. If the two disagree, the code is right and this page
is stale.

## What a residual is

A residual is a known, accepted gap between the safety posture ARCH-SMT-3.1 assumes and
the posture this machine can actually deliver. Residuals are enumerated as data rather
than described in comments so that they can be counted, displayed to the operator,
asserted on in tests, and blocked on at arm time. A residual disappearing from the enum
is a hardware change, not a code cleanup.

## The register

| # | Residual | Status | Effect |
|---|---|---|---|
| 1 | `NoHardwareEstop` | **Active** | Every stop is software-mediated. |
| 2 | `NoRedundantSafetyChannel` | **Active** | A wire break or welded contact is undetected. |
| 3 | `NoExternalDeviceMonitoring` | **Active** | Software cannot confirm drive power actually opened. |
| 4 | `NoGuardInterlock` | **Active** | Operator separation is procedural only. |
| 5 | `UnverifiedRotationFeedback` | **Active** | R-axis angle may be commanded, not measured. |

### 1. `NoHardwareEstop` — the one that matters most

There is no dual-channel STO, no safety PLC, and no E-stop that removes motor power
independently of software. Every stop this system can produce travels:

```
sensor -> MCU ADC -> serial frame -> host -> decision -> serial frame -> MCU -> drive
```

Any single failure in that chain means **no stop happens**:

- The host process crashes, hangs, or is descheduled → nothing commands a stop.
- The RS-232 cable is pulled or a connector works loose → nothing reaches the drive.
- The firmware hangs → the MCU watchdog is the last line of defence, and it is also
  software, on the same chip that hung.
- A drive output sticks → nothing detects it, because there is no EDM.

The software's honest position is therefore: it can *request* a stop, and it can refuse
to start. It cannot guarantee a stop. `SafetyState::SoftwareOnly` is the default state
in the type system for exactly this reason, and `SafetySnapshot::as_built()` — the
constructor tests and simulations are told to use — hard-codes it, so no test can
accidentally assert behaviour that only holds on hardware that is not fitted.

**Recommended remedy.** A normally-closed mushroom-head E-stop wired in series with the
drive power contactor, such that asserting it removes drive power with no software
participation whatsoever, plus a spare contact read back on an MCU GPIO so that software
can *observe* the state — never mediate it. When that is fitted and confirmed:

1. `SafetySnapshot::hardware_estop_wired` becomes `true` and the state becomes
   `SafetyState::HardwareEstopPresent`.
2. `SafetyResidual::NoHardwareEstop` drops out of `SafetySnapshot::residuals()`
   automatically — the logic already handles it.
3. Residual 1 is removed from `SafetyResidual::AS_BUILT` and from this table, in a
   commit that says so, with a test asserting the new state.

Until then, residuals 2 and 3 remain even after fitting a single-channel E-stop.

### 5. `UnverifiedRotationFeedback`

The legacy report describes the drives as "Closed-Loop Servo / Stepper" without saying
which axis is which. If R is an open-loop stepper, a lost step is undetectable: the
placement angle recorded in the evidence archive is what was *commanded*, and no
following-error fault is possible on that axis — not "not yet implemented", but not
detectable at all.

This is modelled by `runtime_contract::AxisFeedback::OpenLoop` and by
`AxisProof::following_error` being `Option<f64>`, where `None` means *cannot be
determined*. Code that reads `None` as "no error" is claiming a capability the hardware
does not have. `AxisProof::following_error_is_observable()` exists so callers can tell
the two apart.

R is treated as open-loop until proven otherwise, because that assumption removes a
detection claim rather than inventing one.

## How residuals gate the machine

Residuals are not advisory. `runtime_contract::evaluate` returns
`Invalid(SafetyRefusal)` while any active residual is unacknowledged, and the
`SafeIdle -> Armed` guard in `machine_state::transition` refuses with
`GuardFailure::ResidualsUnacknowledged`. In practice: **production cannot start until a
named operator has been shown, and has accepted, that the only stop available is a
software one.** That acknowledgement is recorded in
`safety_state::ResidualAcknowledgement` with an operator ID and a wall-clock timestamp,
and it must cover every residual active at arm time — a partial acknowledgement does not
count.

This is not legal cover and it does not make the machine compliant with any standard.
It ensures the fact is not lost.

## Residual: vacuum seating is not verifiable per head (updated 2026-09-07 — sensor fitted)

> **Update.** An **SMC ZSE30A-01-N-L** digital vacuum switch has been purchased and is
> modelled in `pneumatic::VacuumSwitch`. The machine therefore now *has* pneumatic pick
> verification, which the legacy controller never had at all. **That closes the "no
> sensing" half of this residual and leaves the harder half open:** it is one switch on a
> shared manifold, so it still cannot attribute vacuum to a particular nozzle.
>
> The limitation is now enforced by the type system rather than by a comment:
> `SwitchVerdict::SeatedConfirmed` is reachable only at `PickBreadth::SingleHead`, and a
> test exhaustively pins that no phase or reading can produce a per-part verdict at
> multi-head breadth. Total vacuum loss remains reportable at any breadth, because a
> gross fault cannot be masked by pump capacity.
>
> What remains true, and is the reason this residual is not closed: **on a multi-head
> pick the switch may not deassert at all while a pad goes empty.** Single-head picking
> is still the only mode with sound per-part verification; the bottom camera remains the
> only per-part truth for multi-head.

### Original entry (2026-09-06)

Machine inspection confirmed **up to twelve heads** (eight populated), each with its own
vacuum and blow solenoid. But the vacuum *sensing* side has not been shown to be per-head:
the firmware exposes a single vacuum ADC reading, and the legacy tuning (`gdsj.txt`) is a
single seated/trip threshold pair (156/150), not one per nozzle.

If there is one shared vacuum sensor, then `pneumatic::VacuumInterlock` can prove that
*some* nozzle is seated but never *which*. The consequences:

- A multi-head pick cannot verify each part individually. A head that picked nothing
  could be masked by another head that picked successfully.
- `FaultCode::VacuumDrop` would identify the machine, not the offending nozzle, so the
  isolation the fault policy assumes is weaker than it appears.

**The masking mechanism, concretely.** Suppose all eight tubes feed one manifold with one
transducer, and heads 2–8 pick their parts and seal fully. If head 1 picks *nothing*, its
open nozzle is a leak — but a single small nozzle (an 0402-class tip) is a small leak, and
the pump's capacity can compensate it, holding the *total* manifold pressure below the
`150` trip threshold. The machine then believes all eight parts were picked, and head 1
places nothing, leaving an empty pad on the solder. This is a first-order quality defect
that the current single-threshold interlock is structurally unable to see.

**What to look for at the machine.** On the head carriage, near each nozzle: is there a
small board carrying a pressure sensor — a piezoresistive MPX-series part, or a 3-pin
analog / I2C digital sensor? Or do the tubes run straight to the `H103-DM` valves and
then to a single vacuum sensor on the chassis? The first means per-head sensing exists
and the interlock can be made per-head; the second confirms the shared-sensor hazard
above.

**Status: unresolved.** Until it is, no code may claim per-head seating verification, and
`pneumatic::PneumaticBank` documents this explicitly. Single-head-at-a-time picking is
the only mode with sound verification.

## Residual: gantry racking is prevented by construction, but not detected

The gantry's Y is driven by two servos. Commanding them differently twists the gantry and
damages the linear guides. This is now **unrepresentable**: `stepgen::GantryAxis` has a
single logical `Y`, and the board layer drives both Y1/Y2 step pins from it in one
register write, so "step Y1 only" cannot be expressed.

That prevents racking **by command**. It does not detect racking that occurs anyway — a
drive's fuse blowing, an encoder cable breaking, a belt slipping, or the mechanism
binding. Both Y servos carry encoders, so a runtime comparison of Y1 against Y2 feedback
is still required.

**The detection spec, once both encoders reach the MCU.** A supervisory task in RTIC at
a fixed period (on the order of 1 ms) computes

    Δ_rack = | CNT_Y1 − CNT_Y2 |

from the two hardware encoder counters. If Δ_rack exceeds a critical bound — on the
order of 0.5 mm of angular slip, converted to counts through the encoder resolution —
the firmware must stop **immediately** by de-asserting the drivers' Enable line, not by
merely ceasing to feed setpoints (a running step ISR would otherwise keep pulsing).
The threshold and the period are to be set from the mechanism's real stiffness and
encoder resolution, not guessed here.

**Status: unresolved.** Blocked on whether both Y encoders are wired back to the MCU. With
no hardware E-stop, a racking condition would be stopped only by software that is still
working.

## Standing rule for this repository

Per the project brief: **flag the missing hardware E-stop on every safety-relevant code
path.** Every such path in `smt-contract` carries a `⚠` note. If you are reviewing a
change and a `⚠` note has disappeared without a corresponding hardware change, that is a
defect.
