//! Safety state — adapted honestly to the hardware that actually exists.
//!
//! # ⚠ STANDING SAFETY RESIDUALS: NO REDUNDANCY, NO EDM, NO GUARD
//!
//! **Hardware confirmed by the owner, 2026-09-07.** A hardware E-stop *is* fitted and
//! *is* working, in both of the ways that matter:
//!
//! 1. **It cuts motor power** upstream of firmware logic, so it stops the machine with
//!    the MCU held in reset. The operator's protection does not depend on this software
//!    being alive. → [`SafetyState::HardwareEstopPresent`].
//! 2. **The controller can read it.** With the button latched the machine refuses to
//!    operate, and it only resumes once the button is released — i.e. the E-stop state
//!    reaches the controller as an input, not merely as a power cut. →
//!    [`SafetySnapshot::hardware_estop_wired`] is `true`, and
//!    [`SafetyState::HardwareEstopAsserted`] is a state this software must be able to
//!    observe and refuse to arm out of.
//!
//! Note the direction, which is the whole point: software **observes** the E-stop, it
//! never **mediates** it. Nothing in this crate may route the stop *through* software.
//! The power cut is what protects the person; the readback only lets this software
//! refuse to re-arm into a latched button and record in the evidence archive that a
//! stop occurred. If a future change makes the stop depend on software reading the
//! input, it has traded the guarantee away for a convenience.
//!
//! ## What is still missing, and is what the residuals now describe
//!
//! ARCH-SMT-3.1 assumes a full Safety Domain. This machine has one single-channel
//! button, and:
//!
//! - **No redundant channel.** One wire break or one welded contact defeats the E-stop
//!   and nothing detects it. → [`SafetyResidual::NoRedundantSafetyChannel`].
//! - **No External Device Monitoring.** Software is told the button's state; it is never
//!   told whether the contactor actually opened. →
//!   [`SafetyResidual::NoExternalDeviceMonitoring`].
//! - **No guard interlock or light curtain.** Nothing stops the machine when a hand
//!   enters the envelope; the operator must press the button.
//!   → [`SafetyResidual::NoGuardInterlock`].
//!
//! And the one that outlives all of them: **every stop this software *commands* is
//! still software-mediated.** A fault response, a vacuum trip, a link timeout — each
//! travels host → link → firmware → drive and does not happen if any of those has
//! failed. Only the button is independent, and only a person can press it. That is why
//! [`SafetySnapshot::residuals`] never returns an empty list and why every
//! safety-relevant path in this crate still carries a `⚠`.
//!
//! Per the project brief these residuals are flagged in every safety-relevant code path.
//! If you are reading a future version of this file and that wording has quietly
//! disappeared, either the hardware got fixed (in which case there is a commit that says
//! so, with a test) or someone deleted a safety notice.

use crate::time::{CycleStamp, WallClock};
use serde::{Deserialize, Serialize};

/// The safety posture the machine is actually in.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum SafetyState {
    /// Best-effort software-mediated safety only: nothing removes motor power except
    /// software. Carries [`SafetyResidual::NoHardwareEstop`].
    SoftwareOnly,
    /// A hardware E-stop is fitted whose assertion **removes motor power upstream of
    /// firmware logic**, so it stops the machine even with the MCU held in reset.
    ///
    /// **This is the machine's state as of 2026-09-07**, owner-confirmed.
    ///
    /// This variant is about the *power path only*. Whether software can **observe**
    /// the button's state is the separate [`SafetySnapshot::hardware_estop_wired`]
    /// field, because the two protect different things: the power path protects the
    /// operator, the readback lets software refuse to re-arm and lets the evidence
    /// archive record that a stop happened. On this machine **both** hold — see the
    /// module docs — but they are kept apart in the type so that a machine with only
    /// one of them cannot be described as having both.
    HardwareEstopPresent,
    /// The hardware E-stop line is currently asserted (button pressed / circuit
    /// open). Motor power is already cut by the hardware; software's job is to
    /// record it and refuse to re-arm, not to "handle" it.
    HardwareEstopAsserted,
    /// Communication with the MCU has been lost long enough to exceed the configured
    /// timeout. Firmware should independently be executing its own local stop by now
    /// via its watchdog — this variant reflects what the HOST believes, which may lag
    /// what firmware already did, and may be wrong in both directions.
    LinkLost,
}

impl SafetyState {
    /// Whether an *independent* (non-software-mediated) means of removing motor
    /// power is known to exist in this state.
    ///
    /// Returns `false` for [`SafetyState::SoftwareOnly`] and [`SafetyState::LinkLost`].
    /// `LinkLost` is `false` and not "unknown" on purpose: if we cannot talk to the
    /// MCU we cannot read the E-stop line either, and an unreadable safety input is
    /// not a satisfied safety input.
    #[must_use]
    pub const fn has_independent_power_cut(self) -> bool {
        matches!(self, SafetyState::HardwareEstopPresent | SafetyState::HardwareEstopAsserted)
    }
}

/// A known, accepted gap between the safety posture this software can enforce and
/// the posture the architecture document assumes.
///
/// Residuals are enumerated rather than free text so that they can be counted,
/// asserted on in tests, and rendered in the operator UI. A residual disappearing
/// from this list is a hardware change, not a code cleanup.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub enum SafetyResidual {
    /// No hardware E-stop that cuts motor power independently of firmware and host.
    ///
    /// **Not active on this machine** as of 2026-09-07: a working E-stop is fitted and
    /// owner-confirmed to cut power and to lock the controller out until released. The
    /// variant stays because the type describes any machine this software may run on,
    /// and because a snapshot in [`SafetyState::SoftwareOnly`] still raises it.
    NoHardwareEstop,
    /// A power-path E-stop is fitted, but **software cannot read whether it is
    /// asserted** — no contact from the button reaches a controller input.
    ///
    /// **Not active on this machine** as of 2026-09-07: the owner confirms the machine
    /// stays locked out while the button is latched and only resumes once it is
    /// released, so the state does reach the controller. The variant stays because it
    /// is the correct description of a machine wired the other way, and because the
    /// distinction is what keeps [`SafetySnapshot::hardware_estop_wired`] meaningful.
    EstopStateNotObservable,
    /// No dual-channel / redundant safety wiring, so a single wire break or welded
    /// contact is undetected. Applies even once a single-channel E-stop is fitted.
    NoRedundantSafetyChannel,
    /// No External Device Monitoring: software cannot verify that the contactor
    /// actually opened when commanded.
    NoExternalDeviceMonitoring,
    /// The R axis may be an open-loop stepper (unresolved — see [`crate::physical_parameter::AxisId::R`]).
    /// If so, a lost step is undetectable and the nozzle angle in the evidence record
    /// is a commanded value, not a measured one.
    UnverifiedRotationFeedback,
    /// No light curtain, interlocked guard, or two-hand control around the gantry
    /// work envelope. Operator separation is procedural only.
    NoGuardInterlock,
    /// Neither controller enforces a travel limit. The soft limits exist only in host
    /// software, so the only thing between a wrong target and a mechanical end stop is a
    /// comparison this project writes.
    ///
    /// Confirmed 2026-09-12 by reading the vendor application: its limits are a
    /// host-side `bge.un` that blocks the move and shows `X-超行程` ("X overtravel"), and
    /// **no command in any band ever sends a limit to either board**
    /// (`docs/SAFETY-RESIDUALS.md`).
    NoControllerSideTravelLimit,
}

impl SafetyResidual {
    /// The residuals that are unconditionally true of this machine as built, in
    /// every state. These are properties of the wiring, not of the current cycle.
    ///
    /// This constant is the single place the machine's standing safety gaps are
    /// declared; `docs/SAFETY-RESIDUALS.md` narrates them for humans and must be
    /// kept in step.
    /// ⚠ Shrank from four to three on 2026-09-07 when the E-stop was confirmed
    /// working *and readable*. A residual leaving this list is a hardware change and
    /// must be justified by one; it is never a code cleanup.
    pub const AS_BUILT: [SafetyResidual; 4] = [
        SafetyResidual::NoRedundantSafetyChannel,
        SafetyResidual::NoExternalDeviceMonitoring,
        SafetyResidual::NoGuardInterlock,
        SafetyResidual::NoControllerSideTravelLimit,
    ];

    /// One-line operator-facing description.
    #[must_use]
    pub const fn describe(self) -> &'static str {
        match self {
            SafetyResidual::NoHardwareEstop => {
                "No hardware E-stop: every stop is software-mediated and will not \
                 occur if the host, link, or firmware fails."
            }
            SafetyResidual::EstopStateNotObservable => {
                "E-stop cuts power, but software cannot read its state: it cannot \
                 refuse to re-arm while the button is latched, and no stop is recorded."
            }
            SafetyResidual::NoRedundantSafetyChannel => {
                "Single-channel safety wiring: a wire break or welded contact is undetected."
            }
            SafetyResidual::NoExternalDeviceMonitoring => {
                "No EDM: software cannot confirm that drive power actually opened."
            }
            SafetyResidual::UnverifiedRotationFeedback => {
                "R-axis feedback unconfirmed: rotation angle may be commanded, not measured."
            }
            SafetyResidual::NoControllerSideTravelLimit => {
                "No controller-side travel limit: the boards accept any target. Overtravel \
                 is prevented only by a host-side check, with no independent layer behind \
                 it."
            }
            SafetyResidual::NoGuardInterlock => {
                "No guard interlock or light curtain: operator separation is procedural only."
            }
        }
    }
}

/// A snapshot of everything the safety layer knows, at one [`CycleStamp`].
///
/// This is deliberately not just a bool — see [`crate::runtime_contract::SafetyProof`]
/// for how it composes into the per-cycle proof object.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct SafetySnapshot {
    /// The cycle this snapshot describes. A snapshot older than the current cycle is
    /// stale and must not be treated as current by the arm guard.
    pub cycle: CycleStamp,
    /// The posture.
    pub state: SafetyState,
    /// Whether the controller can **read** the hardware E-stop input.
    ///
    /// `true` on this machine (owner-confirmed 2026-09-07: the machine stays locked out
    /// while the button is latched). This is a *different* question from whether an
    /// E-stop exists, which [`SafetyState::HardwareEstopPresent`] answers — keep the two
    /// apart, because software reading the button must never become the thing that
    /// stops the machine.
    ///
    /// ⚠ Which controller input carries it is not yet mapped in our own firmware; see
    /// `docs/SCHEMATIC-WORKSHEET.md`. Until it is, `smt-firmware` must not claim to have
    /// read it.
    pub hardware_estop_wired: bool,
    /// Whether the vacuum interlock is satisfied (see [`crate::pneumatic`]).
    pub vacuum_interlock_ok: bool,
    /// Whether all limit switches read as expected for the current motion mode.
    pub all_limit_switches_ok: bool,
    /// Whether the R axis has confirmed position feedback. `false` while the
    /// servo-vs-stepper question is open.
    pub rotation_feedback_confirmed: bool,
}

/// The outcome of asking "may this machine be armed right now?".
///
/// A bare `bool` was the original shape and it was wrong: the caller needs to know
/// *why* not, and the UI needs to show the operator what to fix.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum ArmVerdict {
    /// Arming is permitted. `residuals` is never empty on this machine — arming is
    /// permitted *despite* known gaps, and the caller must display them.
    PermittedWithResiduals {
        /// The safety gaps that remain accepted while running.
        residuals: Vec<SafetyResidual>,
    },
    /// Arming is refused.
    Refused {
        /// Machine-readable reason.
        reason: ArmRefusal,
    },
}

/// Why arming was refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ArmRefusal {
    /// The E-stop is currently asserted.
    EstopAsserted,
    /// The link to the MCU is down, so no safety input can be read at all.
    LinkLost,
    /// The vacuum interlock is not satisfied.
    VacuumInterlockNotSatisfied,
    /// One or more limit switches read unexpectedly.
    LimitSwitchNotClear,
    /// The snapshot predates the cycle being evaluated.
    StaleSnapshot,
}

impl SafetySnapshot {
    /// Evaluate whether the machine may transition into `Armed` this cycle.
    ///
    /// # ⚠ Safety-relevant path
    /// A `PermittedWithResiduals` verdict from this function does **not** mean the
    /// machine is safe in the functional-safety sense. It means no *detectable*
    /// blocking condition is present. A latched E-stop **is** detectable here — it
    /// arrives as [`SafetyState::HardwareEstopAsserted`] and is refused below — but a
    /// wire break in the single safety channel, a contactor that failed to open, and a
    /// hand in the work envelope are all undetectable, which is exactly what the
    /// returned residual list names. It is never empty, and callers must display it.
    #[must_use]
    pub fn evaluate_arm(&self, current_cycle: CycleStamp) -> ArmVerdict {
        if self.cycle != current_cycle {
            return ArmVerdict::Refused { reason: ArmRefusal::StaleSnapshot };
        }
        match self.state {
            SafetyState::HardwareEstopAsserted => {
                return ArmVerdict::Refused { reason: ArmRefusal::EstopAsserted }
            }
            SafetyState::LinkLost => return ArmVerdict::Refused { reason: ArmRefusal::LinkLost },
            SafetyState::SoftwareOnly | SafetyState::HardwareEstopPresent => {}
        }
        if !self.vacuum_interlock_ok {
            return ArmVerdict::Refused { reason: ArmRefusal::VacuumInterlockNotSatisfied };
        }
        if !self.all_limit_switches_ok {
            return ArmVerdict::Refused { reason: ArmRefusal::LimitSwitchNotClear };
        }
        ArmVerdict::PermittedWithResiduals { residuals: self.residuals() }
    }

    /// The safety gaps active in this snapshot.
    ///
    /// Never returns an empty vector on the machine as currently built. Callers must
    /// not treat "empty" as the expected case, and must not silently drop the list.
    #[must_use]
    pub fn residuals(&self) -> Vec<SafetyResidual> {
        let mut out = Vec::new();
        // ⚠ Two distinct properties, deliberately not collapsed into one flag. The
        // power path protects the operator; the readback only lets software know. Both
        // hold on this machine, so neither arm fires — but a machine with the power cut
        // and no readback is a real configuration, and it must not be describable as
        // either "no E-stop" or "fine".
        if !self.state.has_independent_power_cut() {
            out.push(SafetyResidual::NoHardwareEstop);
        } else if !self.hardware_estop_wired {
            out.push(SafetyResidual::EstopStateNotObservable);
        }
        out.push(SafetyResidual::NoRedundantSafetyChannel);
        out.push(SafetyResidual::NoExternalDeviceMonitoring);
        out.push(SafetyResidual::NoGuardInterlock);
        out.push(SafetyResidual::NoControllerSideTravelLimit);
        if !self.rotation_feedback_confirmed {
            out.push(SafetyResidual::UnverifiedRotationFeedback);
        }
        out.sort_unstable();
        out.dedup();
        out
    }

    /// A snapshot describing the machine as it is actually built today: a working,
    /// readable E-stop, but single-channel, with no EDM, no guard interlock, and R-axis
    /// feedback unconfirmed.
    ///
    /// Test and simulation code should start from this rather than hand-rolling an
    /// optimistic snapshot, so that no test ever accidentally asserts behaviour that
    /// only holds on hardware we do not have.
    #[must_use]
    pub fn as_built(cycle: CycleStamp) -> Self {
        SafetySnapshot {
            cycle,
            // ⚠ Owner-confirmed 2026-09-07: the button cuts motor power, and the
            // machine stays locked out until it is released — so the state is both
            // independent of software and visible to it.
            state: SafetyState::HardwareEstopPresent,
            hardware_estop_wired: true,
            vacuum_interlock_ok: true,
            all_limit_switches_ok: true,
            rotation_feedback_confirmed: false,
        }
    }
}

/// A record that the operator was shown the standing safety residuals and accepted
/// them before production started.
///
/// This is not legal cover and does not make the machine compliant. It exists so the
/// evidence archive can answer "did anyone tell the operator there was no E-stop?"
/// with something other than a shrug.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResidualAcknowledgement {
    /// Who acknowledged.
    pub operator_id: String,
    /// When, in wall-clock terms — this goes in the archive for humans to read.
    pub at: WallClock,
    /// Exactly which residuals were displayed. If this set does not cover the
    /// residuals active at arm time, the acknowledgement does not apply.
    pub acknowledged: Vec<SafetyResidual>,
}

impl ResidualAcknowledgement {
    /// Whether this acknowledgement covers every residual in `active`.
    #[must_use]
    pub fn covers(&self, active: &[SafetyResidual]) -> bool {
        active.iter().all(|r| self.acknowledged.contains(r))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn as_built_machine_has_a_working_readable_estop() {
        let snap = SafetySnapshot::as_built(CycleStamp(7));
        // Owner-confirmed 2026-09-07: it cuts power…
        assert_eq!(snap.state, SafetyState::HardwareEstopPresent);
        assert!(snap.state.has_independent_power_cut());
        // …and the controller sees it, which is why the machine stays locked out.
        assert!(snap.hardware_estop_wired);

        let active = snap.residuals();
        assert!(
            !active.contains(&SafetyResidual::NoHardwareEstop),
            "an E-stop is fitted; claiming otherwise understates the operator's protection"
        );
        assert!(
            !active.contains(&SafetyResidual::EstopStateNotObservable),
            "the E-stop state does reach the controller; claiming otherwise is also false"
        );
        // ⚠ But the machine is still single-channel, unmonitored and unguarded.
        assert!(!active.is_empty());
    }

    #[test]
    fn a_latched_estop_is_visible_and_refuses_arming() {
        // The property the owner describes: latched ⇒ the machine will not run.
        let mut snap = SafetySnapshot::as_built(CycleStamp(3));
        snap.state = SafetyState::HardwareEstopAsserted;
        assert_eq!(
            snap.evaluate_arm(CycleStamp(3)),
            ArmVerdict::Refused { reason: ArmRefusal::EstopAsserted }
        );
    }

    #[test]
    fn the_two_estop_residuals_are_mutually_exclusive_and_track_different_wires() {
        // No power path: the severe residual, regardless of readback.
        let mut snap = SafetySnapshot::as_built(CycleStamp(1));
        snap.state = SafetyState::SoftwareOnly;
        let active = snap.residuals();
        assert!(active.contains(&SafetyResidual::NoHardwareEstop));
        assert!(!active.contains(&SafetyResidual::EstopStateNotObservable));

        // Power path but no readback: the weaker residual, not the severe one.
        let mut snap = SafetySnapshot::as_built(CycleStamp(1));
        snap.hardware_estop_wired = false;
        let active = snap.residuals();
        assert!(!active.contains(&SafetyResidual::NoHardwareEstop));
        assert!(active.contains(&SafetyResidual::EstopStateNotObservable));

        // Both, as fitted: neither residual. The others still stand.
        let active = SafetySnapshot::as_built(CycleStamp(1)).residuals();
        assert!(!active.contains(&SafetyResidual::NoHardwareEstop));
        assert!(!active.contains(&SafetyResidual::EstopStateNotObservable));
        assert!(active.contains(&SafetyResidual::NoGuardInterlock));
    }

    #[test]
    fn arming_is_permitted_but_never_without_residuals() {
        let snap = SafetySnapshot::as_built(CycleStamp(7));
        match snap.evaluate_arm(CycleStamp(7)) {
            ArmVerdict::PermittedWithResiduals { residuals } => {
                assert!(!residuals.is_empty(), "arming must never report zero residuals here");
                // ⚠ A working E-stop does not make a single-channel machine safe.
                assert!(residuals.contains(&SafetyResidual::NoRedundantSafetyChannel));
                assert!(residuals.contains(&SafetyResidual::NoGuardInterlock));
            }
            ArmVerdict::Refused { reason } => panic!("unexpected refusal: {reason:?}"),
        }
    }

    #[test]
    fn as_built_residuals_match_the_declared_as_built_set() {
        let snap = SafetySnapshot::as_built(CycleStamp(1));
        let active = snap.residuals();
        for r in SafetyResidual::AS_BUILT {
            assert!(active.contains(&r), "{r:?} is declared as-built but not reported");
        }
    }

    #[test]
    fn a_stale_snapshot_cannot_authorise_arming() {
        let snap = SafetySnapshot::as_built(CycleStamp(7));
        assert_eq!(
            snap.evaluate_arm(CycleStamp(8)),
            ArmVerdict::Refused { reason: ArmRefusal::StaleSnapshot }
        );
    }

    #[test]
    fn link_lost_is_not_an_unknown_safety_state_it_is_a_refusal() {
        let mut snap = SafetySnapshot::as_built(CycleStamp(1));
        snap.state = SafetyState::LinkLost;
        assert!(!snap.state.has_independent_power_cut());
        assert_eq!(
            snap.evaluate_arm(CycleStamp(1)),
            ArmVerdict::Refused { reason: ArmRefusal::LinkLost }
        );
    }

    #[test]
    fn vacuum_and_limits_block_arming() {
        let mut snap = SafetySnapshot::as_built(CycleStamp(1));
        snap.vacuum_interlock_ok = false;
        assert_eq!(
            snap.evaluate_arm(CycleStamp(1)),
            ArmVerdict::Refused { reason: ArmRefusal::VacuumInterlockNotSatisfied }
        );

        let mut snap = SafetySnapshot::as_built(CycleStamp(1));
        snap.all_limit_switches_ok = false;
        assert_eq!(
            snap.evaluate_arm(CycleStamp(1)),
            ArmVerdict::Refused { reason: ArmRefusal::LimitSwitchNotClear }
        );
    }

    #[test]
    fn acknowledgement_must_cover_every_active_residual() {
        let snap = SafetySnapshot::as_built(CycleStamp(1));
        let active = snap.residuals();
        let partial = ResidualAcknowledgement {
            operator_id: "op-1".into(),
            at: WallClock::from_unix_millis(0),
            acknowledged: vec![SafetyResidual::NoGuardInterlock],
        };
        assert!(!partial.covers(&active));

        let full = ResidualAcknowledgement {
            operator_id: "op-1".into(),
            at: WallClock::from_unix_millis(0),
            acknowledged: active.clone(),
        };
        assert!(full.covers(&active));
    }
}
