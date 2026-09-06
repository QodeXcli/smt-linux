//! Safety state — adapted honestly to the hardware that actually exists.
//!
//! # ⚠ STANDING SAFETY RESIDUAL: NO HARDWARE E-STOP IS INSTALLED
//!
//! ARCH-SMT-3.1 assumes an independent hardware Safety Domain: dual-channel STO, a
//! Safety PLC, EDM, with software as observer only. **That does not exist on this
//! machine today.** Nothing in this crate, and nothing in any crate that depends on
//! it, may behave as though it does. Pretending otherwise in the type system would
//! be worse than not having the type at all, because it would give false confidence
//! to the person standing next to a moving gantry.
//!
//! What this module models instead is the actual, weaker guarantee we can give: a
//! software-mediated stop, plus — once installed, per the standing recommendation —
//! a hardware E-stop that cuts motor power directly and is *not* mediated by
//! software at all. [`SafetySnapshot::hardware_estop_wired`] reflects a GPIO read of
//! that line if and when it exists, independent of firmware or host state.
//!
//! Concretely, until that line is installed and confirmed:
//!
//! - Every stop this software can command travels through the host, the UART, the
//!   MCU firmware, and the drive. Any one of those failing means no stop happens.
//! - A host crash, a firmware hang, a severed cable, or a stuck output leaves the
//!   axes powered and possibly moving. The software cannot detect all of these, and
//!   *cannot* remedy any of them.
//! - [`SafetyState::SoftwareOnly`] is therefore the honest default and
//!   [`SafetySnapshot::residuals`] returns [`SafetyResidual::NoHardwareEstop`] for
//!   every snapshot taken in that state. Callers must surface it, not filter it out.
//!
//! Per the project brief this residual is flagged in every safety-relevant code
//! path in this crate. If you are reading a future version of this file and that
//! wording has quietly disappeared, either the hardware got installed (in which case
//! there is a commit that says so, with a test asserting
//! [`SafetyState::HardwareEstopPresent`]) or someone deleted a safety notice.

use crate::time::{CycleStamp, WallClock};
use serde::{Deserialize, Serialize};

/// The safety posture the machine is actually in.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum SafetyState {
    /// Best-effort software-mediated safety only. **This is the honest default and
    /// the current real state of the machine** until a hardware E-stop line is
    /// wired in and confirmed. Carries [`SafetyResidual::NoHardwareEstop`].
    SoftwareOnly,
    /// A hardware E-stop input exists and firmware has confirmed it is wired,
    /// debounced, and on assertion independently cuts motor power upstream of
    /// firmware logic. **Not reachable on the current machine.**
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
    /// **Currently active on this machine.** Recommended remedy: a normally-closed
    /// mushroom-head E-stop in series with the drive power contactor, wired so that
    /// asserting it removes drive power without any software participation, plus a
    /// spare contact read back on an MCU GPIO so software can *observe* (never
    /// mediate) the state.
    NoHardwareEstop,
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
}

impl SafetyResidual {
    /// The residuals that are unconditionally true of this machine as built, in
    /// every state. These are properties of the wiring, not of the current cycle.
    ///
    /// This constant is the single place the machine's standing safety gaps are
    /// declared; `docs/SAFETY-RESIDUALS.md` narrates them for humans and must be
    /// kept in step.
    pub const AS_BUILT: [SafetyResidual; 4] = [
        SafetyResidual::NoHardwareEstop,
        SafetyResidual::NoRedundantSafetyChannel,
        SafetyResidual::NoExternalDeviceMonitoring,
        SafetyResidual::NoGuardInterlock,
    ];

    /// One-line operator-facing description.
    #[must_use]
    pub const fn describe(self) -> &'static str {
        match self {
            SafetyResidual::NoHardwareEstop => {
                "No hardware E-stop: every stop is software-mediated and will not \
                 occur if the host, link, or firmware fails."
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
    /// Whether firmware has confirmed a hardware E-stop input is physically wired.
    /// **Currently `false` on this machine.**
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
    /// blocking condition is present. On the current build, the returned residual
    /// list always contains [`SafetyResidual::NoHardwareEstop`]: there is no
    /// independent means of removing motor power, so the operator's only protection
    /// is physical separation from the gantry.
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
        if !self.hardware_estop_wired || !self.state.has_independent_power_cut() {
            // ⚠ The standing residual. See module docs.
            out.push(SafetyResidual::NoHardwareEstop);
        }
        out.push(SafetyResidual::NoRedundantSafetyChannel);
        out.push(SafetyResidual::NoExternalDeviceMonitoring);
        out.push(SafetyResidual::NoGuardInterlock);
        if !self.rotation_feedback_confirmed {
            out.push(SafetyResidual::UnverifiedRotationFeedback);
        }
        out.sort_unstable();
        out.dedup();
        out
    }

    /// A snapshot describing the machine as it is actually built today: software-only
    /// safety, no wired E-stop, R-axis feedback unconfirmed.
    ///
    /// Test and simulation code should start from this rather than hand-rolling an
    /// optimistic snapshot, so that no test ever accidentally asserts behaviour that
    /// only holds on hardware we do not have.
    #[must_use]
    pub fn as_built(cycle: CycleStamp) -> Self {
        SafetySnapshot {
            cycle,
            state: SafetyState::SoftwareOnly,
            hardware_estop_wired: false,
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
    fn as_built_machine_always_reports_the_missing_estop() {
        let snap = SafetySnapshot::as_built(CycleStamp(7));
        assert!(snap.residuals().contains(&SafetyResidual::NoHardwareEstop));
    }

    #[test]
    fn arming_is_permitted_but_never_without_residuals() {
        let snap = SafetySnapshot::as_built(CycleStamp(7));
        match snap.evaluate_arm(CycleStamp(7)) {
            ArmVerdict::PermittedWithResiduals { residuals } => {
                assert!(!residuals.is_empty(), "arming must never report zero residuals here");
                assert!(residuals.contains(&SafetyResidual::NoHardwareEstop));
            }
            ArmVerdict::Refused { reason } => panic!("unexpected refusal: {reason:?}"),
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
