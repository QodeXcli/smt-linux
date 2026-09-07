//! Supervisory state machine (ARCH-SMT-3.1 §11.2, adapted).
//!
//! The original document's sequence includes EtherCAT-specific stages (`DC_LOCKED`,
//! `DRIVES_READY` as a distinct slave-state milestone). There is no EtherCAT network
//! here, so those collapse into [`MachineState::LinkEstablished`]: the serial link to
//! the MCU is up and firmware build plus protocol version have been checked.
//!
//! Illegal-by-construction transitions are enforced by returning `Result`, not by
//! exposing a public field that could be mutated directly. **There is no `force`
//! function.** If you are tempted to add one, that is a sign the [`crate::fault::FaultPolicy`]
//! or the [`crate::runtime_contract::RuntimeContract`] needs a new legitimate path
//! instead — a force escape hatch would make every guarantee in this crate advisory.
//!
//! # ⚠ Safety-relevant module
//!
//! [`MachineState::SafetyReady`] does **not** mean the machine is safe. It means the
//! software fault engine is initialised and its watchdogs are alive. This machine has
//! no independent safety domain, and the E-stop that does cut its power is invisible to
//! software (see [`crate::safety_state`]), so no state in this enum implies a certified
//! safe condition, and none should be renamed or documented as though it did.

use crate::runtime_contract::RuntimeContractState;
use crate::safety_state::{ArmVerdict, SafetyResidual, SafetySnapshot};
use crate::time::CycleStamp;
use serde::{Deserialize, Serialize};

/// The supervisory state.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum MachineState {
    /// No power. The only state from which a power-cycle latch clears.
    PowerOff,
    /// Firmware and host are starting.
    Boot,
    /// Self-tests running.
    SelfTest,
    /// Hardware identity read and matched against the profile's expectation.
    HardwareIdentified,
    /// Machine profile loaded and its hash verified.
    ProfileValidated,
    /// Calibration artefacts loaded and inside their validity windows.
    CalibrationValidated,
    /// Software fault engine initialised and watchdogs confirmed alive.
    ///
    /// **Not a certified safety-ready state.** No independent hardware safety domain
    /// exists on this machine; this is the closest analogue available. Do not let this
    /// caveat be dropped from any documentation derived from this code.
    SafetyReady,
    /// Serial link to the MCU confirmed, firmware and protocol versions checked.
    LinkEstablished,
    /// Real-time supervisory loop running inside its declared budget.
    RtReady,
    /// Idle, motion permitted only for homing and jogging.
    SafeIdle,
    /// Armed: production may be started. Motion is enabled.
    Armed,
    /// Running production.
    Production,
    /// Entered on any fault whose policy response is a stop.
    ///
    /// Distinct from [`MachineState::PowerOff`]: motors may still be enabled but
    /// commanded to zero or hold, pending reset. Because the fault engine's stop is
    /// software-mediated (only the E-stop is not, and it needs a person), "commanded to
    /// hold" is the strongest statement available — it is not the same as "cannot move".
    Faulted,
}

impl MachineState {
    /// Every state, in startup order.
    pub const ALL: [MachineState; 13] = [
        MachineState::PowerOff,
        MachineState::Boot,
        MachineState::SelfTest,
        MachineState::HardwareIdentified,
        MachineState::ProfileValidated,
        MachineState::CalibrationValidated,
        MachineState::SafetyReady,
        MachineState::LinkEstablished,
        MachineState::RtReady,
        MachineState::SafeIdle,
        MachineState::Armed,
        MachineState::Production,
        MachineState::Faulted,
    ];

    /// Whether motion may be commanded at all in this state.
    #[must_use]
    pub const fn motion_permitted(self) -> bool {
        matches!(self, MachineState::SafeIdle | MachineState::Armed | MachineState::Production)
    }
}

/// What the guards need in order to decide. Passing this as one struct rather than a
/// growing parameter list means adding a new precondition is a compile error at every
/// call site, which is the point.
#[derive(Debug, Clone, PartialEq)]
pub struct TransitionContext {
    /// The cycle in which the transition is being attempted.
    pub cycle: CycleStamp,
    /// The runtime contract *as of this cycle*, not as of last cycle.
    pub runtime_contract: RuntimeContractState,
    /// The safety snapshot as of this cycle.
    pub safety: SafetySnapshot,
    /// Residuals a named operator has acknowledged.
    pub acknowledged_residuals: Vec<SafetyResidual>,
    /// Whether an authorised reset has been accepted since the machine faulted.
    /// Axiom A3: this is necessary for `Faulted -> SafeIdle` and is not sufficient
    /// for anything else.
    pub reset_accepted: bool,
    /// Whether every axis that may have lost position has been re-homed. Required
    /// after any `ImmediateStop`, which does not preserve position.
    pub axes_rehomed: bool,
}

/// Why a transition was refused.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum TransitionError {
    /// The requested transition does not exist in the typed transition table at all.
    IllegalTransition {
        /// Where from.
        from: MachineState,
        /// Where to.
        to: MachineState,
    },
    /// The transition exists, but its guard condition was not satisfied.
    GuardFailed {
        /// What was not satisfied.
        reason: GuardFailure,
    },
}

/// The specific guard that refused.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum GuardFailure {
    /// The runtime contract is not `Valid` this cycle.
    RuntimeContractNotValid,
    /// The safety layer refused to permit arming.
    SafetyRefusedArming,
    /// Active safety residuals have not been acknowledged by anyone.
    ///
    /// ⚠ On this machine that always includes every entry of
    /// [`SafetyResidual::AS_BUILT`]: single-channel wiring, no EDM, no guard interlock.
    ResidualsUnacknowledged {
        /// The residuals nobody has accepted.
        unacknowledged: Vec<SafetyResidual>,
    },
    /// Leaving `Faulted` requires an accepted reset (Axiom A3).
    ResetNotAccepted,
    /// Axes that may have lost position have not been re-homed.
    AxesNotReHomed,
    /// The safety snapshot is from a different cycle than the transition attempt.
    StaleSafetySnapshot,
}

/// Whether a transition exists in the table at all, before guards are considered.
///
/// Separated from [`transition`] so the table itself is testable and reviewable, and
/// so an exhaustive test can assert that no unexpected edge has crept in.
#[must_use]
pub fn is_edge(from: MachineState, to: MachineState) -> bool {
    use MachineState::*;
    matches!(
        (from, to),
        // Startup chain.
        (PowerOff, Boot)
            | (Boot, SelfTest)
            | (SelfTest, HardwareIdentified)
            | (HardwareIdentified, ProfileValidated)
            | (ProfileValidated, CalibrationValidated)
            | (CalibrationValidated, SafetyReady)
            | (SafetyReady, LinkEstablished)
            | (LinkEstablished, RtReady)
            | (RtReady, SafeIdle)
            // Production chain. Note there is no SafeIdle -> Production edge:
            // ARMED is mandatory.
            | (SafeIdle, Armed)
            | (Armed, Production)
            | (Production, Armed)
            | (Armed, SafeIdle)
            // Fault entry, from any state in which motion is possible.
            | (RtReady, Faulted)
            | (SafeIdle, Faulted)
            | (Armed, Faulted)
            | (Production, Faulted)
            // Fault exit, guarded by an accepted reset.
            | (Faulted, SafeIdle)
            // Power removal is always available and is the only edge out of a
            // power-cycle latch.
            | (Boot, PowerOff)
            | (SelfTest, PowerOff)
            | (HardwareIdentified, PowerOff)
            | (ProfileValidated, PowerOff)
            | (CalibrationValidated, PowerOff)
            | (SafetyReady, PowerOff)
            | (LinkEstablished, PowerOff)
            | (RtReady, PowerOff)
            | (SafeIdle, PowerOff)
            | (Armed, PowerOff)
            | (Production, PowerOff)
            | (Faulted, PowerOff)
    )
}

/// Attempt a state transition.
///
/// # Errors
/// [`TransitionError::IllegalTransition`] if the edge does not exist, or
/// [`TransitionError::GuardFailed`] if it exists but its precondition is unmet.
///
/// # ⚠ Safety-relevant path
/// The guards on `SafeIdle -> Armed` and `Armed -> Production` are the last software
/// gate before motion is enabled for production. They check the safety snapshot and
/// the runtime contract *as of the current cycle*, never a cached earlier verdict.
/// Even when they pass, this gate cannot see the machine's E-stop: passing it means no
/// detectable blocker was found, not that the machine is safe and not that the button
/// is clear.
pub fn transition(
    from: MachineState,
    to: MachineState,
    ctx: &TransitionContext,
) -> Result<MachineState, TransitionError> {
    use MachineState::*;

    // Power removal and fault entry are always available, whatever else is true.
    // A guard that could block "stop" or "power off" would be a guard that traps the
    // machine in a running state.
    if to == PowerOff && is_edge(from, PowerOff) {
        return Ok(PowerOff);
    }
    if to == Faulted && is_edge(from, Faulted) {
        return Ok(Faulted);
    }

    if !is_edge(from, to) {
        return Err(TransitionError::IllegalTransition { from, to });
    }

    match to {
        // Axiom A3: a healthy sensor is not permission to run. Leaving Faulted needs
        // an accepted reset, and re-homing if position may have been lost.
        SafeIdle if from == Faulted => {
            if !ctx.reset_accepted {
                return Err(TransitionError::GuardFailed {
                    reason: GuardFailure::ResetNotAccepted,
                });
            }
            if !ctx.axes_rehomed {
                return Err(TransitionError::GuardFailed { reason: GuardFailure::AxesNotReHomed });
            }
            Ok(SafeIdle)
        }

        Armed => {
            guard_safety(ctx)?;
            if !ctx.runtime_contract.permits_production() {
                return Err(TransitionError::GuardFailed {
                    reason: GuardFailure::RuntimeContractNotValid,
                });
            }
            Ok(Armed)
        }

        // The document's illegal-by-construction list: nothing reaches Production
        // except from Armed, and only with a Valid contract *at the moment of
        // transition* — not one that was valid last cycle.
        Production => {
            guard_safety(ctx)?;
            if !ctx.runtime_contract.permits_production() {
                return Err(TransitionError::GuardFailed {
                    reason: GuardFailure::RuntimeContractNotValid,
                });
            }
            Ok(Production)
        }

        _ => Ok(to),
    }
}

/// The shared safety guard for `Armed` and `Production`.
fn guard_safety(ctx: &TransitionContext) -> Result<(), TransitionError> {
    if ctx.safety.cycle != ctx.cycle {
        return Err(TransitionError::GuardFailed { reason: GuardFailure::StaleSafetySnapshot });
    }
    match ctx.safety.evaluate_arm(ctx.cycle) {
        ArmVerdict::Refused { .. } => {
            return Err(TransitionError::GuardFailed { reason: GuardFailure::SafetyRefusedArming })
        }
        ArmVerdict::PermittedWithResiduals { residuals } => {
            // ⚠ Standing residual: software cannot read this machine's E-stop. Motion
            // is not enabled until a named person has been shown that and accepted it.
            let unacknowledged: Vec<SafetyResidual> =
                residuals.into_iter().filter(|r| !ctx.acknowledged_residuals.contains(r)).collect();
            if !unacknowledged.is_empty() {
                return Err(TransitionError::GuardFailed {
                    reason: GuardFailure::ResidualsUnacknowledged { unacknowledged },
                });
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime_contract::{DegradationReason, InvalidReason};
    use crate::safety_state::SafetyState;

    fn ctx(contract: RuntimeContractState) -> TransitionContext {
        let cycle = CycleStamp(42);
        let safety = SafetySnapshot::as_built(cycle);
        let acknowledged = safety.residuals();
        TransitionContext {
            cycle,
            runtime_contract: contract,
            safety,
            acknowledged_residuals: acknowledged,
            reset_accepted: false,
            axes_rehomed: false,
        }
    }

    #[test]
    fn the_startup_chain_walks_end_to_end() {
        let c = ctx(RuntimeContractState::Valid);
        let chain = [
            (MachineState::PowerOff, MachineState::Boot),
            (MachineState::Boot, MachineState::SelfTest),
            (MachineState::SelfTest, MachineState::HardwareIdentified),
            (MachineState::HardwareIdentified, MachineState::ProfileValidated),
            (MachineState::ProfileValidated, MachineState::CalibrationValidated),
            (MachineState::CalibrationValidated, MachineState::SafetyReady),
            (MachineState::SafetyReady, MachineState::LinkEstablished),
            (MachineState::LinkEstablished, MachineState::RtReady),
            (MachineState::RtReady, MachineState::SafeIdle),
            (MachineState::SafeIdle, MachineState::Armed),
            (MachineState::Armed, MachineState::Production),
        ];
        for (from, to) in chain {
            assert_eq!(transition(from, to, &c), Ok(to), "{from:?} -> {to:?} should be legal");
        }
    }

    #[test]
    fn profile_validated_cannot_jump_to_production() {
        let c = ctx(RuntimeContractState::Valid);
        assert_eq!(
            transition(MachineState::ProfileValidated, MachineState::Production, &c),
            Err(TransitionError::IllegalTransition {
                from: MachineState::ProfileValidated,
                to: MachineState::Production,
            })
        );
    }

    #[test]
    fn safe_idle_cannot_skip_armed() {
        let c = ctx(RuntimeContractState::Valid);
        assert_eq!(
            transition(MachineState::SafeIdle, MachineState::Production, &c),
            Err(TransitionError::IllegalTransition {
                from: MachineState::SafeIdle,
                to: MachineState::Production,
            })
        );
    }

    #[test]
    fn production_requires_a_valid_contract_this_cycle() {
        for bad in [
            RuntimeContractState::Degraded(DegradationReason::LinkDegraded),
            RuntimeContractState::Invalid(InvalidReason::LinkTimeout),
        ] {
            let c = ctx(bad);
            assert_eq!(
                transition(MachineState::Armed, MachineState::Production, &c),
                Err(TransitionError::GuardFailed { reason: GuardFailure::RuntimeContractNotValid })
            );
        }
    }

    #[test]
    fn arming_is_refused_while_residuals_are_unacknowledged() {
        let mut c = ctx(RuntimeContractState::Valid);
        c.acknowledged_residuals.clear();
        match transition(MachineState::SafeIdle, MachineState::Armed, &c) {
            Err(TransitionError::GuardFailed {
                reason: GuardFailure::ResidualsUnacknowledged { unacknowledged },
            }) => {
                // ⚠ A working E-stop is not a safe machine: the single safety channel,
                // the absent EDM and the open work envelope all still block arming.
                for r in SafetyResidual::AS_BUILT {
                    assert!(
                        unacknowledged.contains(&r),
                        "{r:?} is an as-built residual and must block arming until accepted"
                    );
                }
            }
            other => panic!("expected residual refusal, got {other:?}"),
        }
    }

    #[test]
    fn arming_is_refused_on_a_stale_safety_snapshot() {
        let mut c = ctx(RuntimeContractState::Valid);
        c.safety = SafetySnapshot::as_built(CycleStamp(1));
        assert_eq!(
            transition(MachineState::SafeIdle, MachineState::Armed, &c),
            Err(TransitionError::GuardFailed { reason: GuardFailure::StaleSafetySnapshot })
        );
    }

    #[test]
    fn arming_is_refused_when_safety_refuses() {
        let mut c = ctx(RuntimeContractState::Valid);
        c.safety.state = SafetyState::HardwareEstopAsserted;
        assert_eq!(
            transition(MachineState::SafeIdle, MachineState::Armed, &c),
            Err(TransitionError::GuardFailed { reason: GuardFailure::SafetyRefusedArming })
        );
    }

    #[test]
    fn leaving_faulted_requires_a_reset_and_a_re_home() {
        let mut c = ctx(RuntimeContractState::Valid);
        assert_eq!(
            transition(MachineState::Faulted, MachineState::SafeIdle, &c),
            Err(TransitionError::GuardFailed { reason: GuardFailure::ResetNotAccepted })
        );
        c.reset_accepted = true;
        assert_eq!(
            transition(MachineState::Faulted, MachineState::SafeIdle, &c),
            Err(TransitionError::GuardFailed { reason: GuardFailure::AxesNotReHomed })
        );
        c.axes_rehomed = true;
        assert_eq!(
            transition(MachineState::Faulted, MachineState::SafeIdle, &c),
            Ok(MachineState::SafeIdle)
        );
    }

    #[test]
    fn faulted_never_goes_straight_back_to_production() {
        let mut c = ctx(RuntimeContractState::Valid);
        c.reset_accepted = true;
        c.axes_rehomed = true;
        assert_eq!(
            transition(MachineState::Faulted, MachineState::Production, &c),
            Err(TransitionError::IllegalTransition {
                from: MachineState::Faulted,
                to: MachineState::Production,
            })
        );
        assert_eq!(
            transition(MachineState::Faulted, MachineState::Armed, &c),
            Err(TransitionError::IllegalTransition {
                from: MachineState::Faulted,
                to: MachineState::Armed,
            })
        );
    }

    #[test]
    fn stopping_and_powering_off_are_never_blocked_by_a_guard() {
        // A guard that could refuse a stop would trap the machine in a running state.
        let c = ctx(RuntimeContractState::Invalid(InvalidReason::LinkTimeout));
        for from in [MachineState::Production, MachineState::Armed, MachineState::SafeIdle] {
            assert_eq!(transition(from, MachineState::Faulted, &c), Ok(MachineState::Faulted));
            assert_eq!(transition(from, MachineState::PowerOff, &c), Ok(MachineState::PowerOff));
        }
    }

    #[test]
    fn no_state_reaches_production_except_armed() {
        let c = ctx(RuntimeContractState::Valid);
        for from in MachineState::ALL {
            if from == MachineState::Armed {
                continue;
            }
            assert!(
                transition(from, MachineState::Production, &c).is_err(),
                "{from:?} must not reach Production directly"
            );
        }
    }

    #[test]
    fn motion_is_only_permitted_in_the_three_running_states() {
        for state in MachineState::ALL {
            let expected = matches!(
                state,
                MachineState::SafeIdle | MachineState::Armed | MachineState::Production
            );
            assert_eq!(state.motion_permitted(), expected, "{state:?}");
        }
    }
}
