//! Degraded-mode and quarantine contract (ARCH-SMT-3.1 §11, Axiom A9).
//!
//! > *A9 — degraded mode has invariants. Quarantine of an axis or head is a contract,
//! > not a flag. No command may depend on a quarantined axis. Recovery is prohibited
//! > until stated conditions are met.*
//!
//! The skeleton had `MotionProof::any_axis_quarantined: bool`, which is precisely the
//! flag A9 warns against: it says *that* something is quarantined but not what, why,
//! since when, or what would end it — so nothing downstream can honour the invariant.
//! This module replaces it with a contract that can answer all four, and with a
//! [`QuarantineSet::admits`] check that a command must pass before it is issued.
//!
//! # ⚠ Safety-relevant module
//!
//! Quarantine is enforced in software only. A quarantined axis is not de-energised by
//! any hardware means, because no such means exists on this machine (see
//! [`crate::safety_state`]). "Axis X is quarantined" therefore means "this software
//! will not command axis X", not "axis X cannot move".

use crate::fault::{FaultCode, Isolation};
use crate::physical_parameter::AxisId;
use crate::time::CycleStamp;
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;

/// A dimensionless policy scaling factor in `(0.0, 1.0]`.
///
/// A validated newtype rather than a bare `f64` because a degraded-mode factor of
/// `1.0` (no reduction), `0.0` (no motion at all, expressed as a scale) or `1.5`
/// (a "reduction" that speeds the machine up) are three very different bugs, and two
/// of them are silent.
#[derive(Debug, Clone, Copy, PartialEq, PartialOrd, Serialize, Deserialize)]
pub struct PolicyFactor(f64);

impl PolicyFactor {
    /// No reduction.
    pub const FULL: PolicyFactor = PolicyFactor(1.0);

    /// Construct, rejecting anything outside `(0.0, 1.0]` and anything non-finite.
    ///
    /// # Errors
    /// [`DegradedError::FactorOutOfRange`].
    pub fn new(value: f64) -> Result<Self, DegradedError> {
        if !value.is_finite() || value <= 0.0 || value > 1.0 {
            return Err(DegradedError::FactorOutOfRange { value });
        }
        Ok(PolicyFactor(value))
    }

    /// The scaling value.
    #[must_use]
    pub const fn get(self) -> f64 {
        self.0
    }

    /// Apply this factor to a limit.
    #[must_use]
    pub fn apply(self, limit: f64) -> f64 {
        limit * self.0
    }
}

/// Errors from constructing degraded-mode contracts.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub enum DegradedError {
    /// A policy factor was outside `(0.0, 1.0]` or was not finite.
    FactorOutOfRange {
        /// The rejected value.
        value: f64,
    },
}

/// The reduced envelope the machine runs under while degraded.
///
/// Both factors are mandatory. There is no `Default` impl: "what does degraded mode
/// actually restrict?" must be answered explicitly by the profile, not inherited from
/// whatever a library author guessed.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct DegradedPolicy {
    /// Multiplier applied to every axis velocity limit.
    pub velocity_factor: PolicyFactor,
    /// Multiplier applied to every axis acceleration limit.
    pub acceleration_factor: PolicyFactor,
    /// Whether placement (as opposed to jogging and homing) is permitted at all while
    /// degraded. For a vision-correction quarantine the honest answer is usually
    /// `false`: placing without correction produces boards nobody can qualify.
    pub placement_permitted: bool,
}

/// A condition that must hold before a quarantine may be lifted.
///
/// A quarantine whose recovery conditions are empty is not a quarantine, it is a log
/// line. [`Quarantine::new`] refuses to build one.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub enum RecoveryCondition {
    /// The fault that caused the quarantine is no longer latched.
    CausingFaultCleared,
    /// An authorised reset has been accepted (Axiom A3).
    AuthorizedResetAccepted,
    /// Affected axes have been re-homed. Required after any response that may have
    /// lost position, i.e. every [`crate::fault::FaultResponse::ImmediateStop`].
    AxesReHomed,
    /// Calibration has been re-validated against the machine.
    CalibrationRevalidated,
    /// A human physically inspected the machine and recorded that they did.
    MaintenanceInspectionRecorded,
}

/// One active quarantine.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Quarantine {
    /// What is out of service.
    pub scope: Isolation,
    /// The fault that put it there. Kept so the operator display can explain *why*
    /// without a lookup, and so recovery can check the right latch.
    pub cause: FaultCode,
    /// When it began.
    pub entered_cycle: CycleStamp,
    /// What must hold before it may be lifted. Never empty.
    pub recovery: BTreeSet<RecoveryCondition>,
}

/// Why a quarantine could not be constructed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum QuarantineError {
    /// No recovery conditions were given. A9 requires that recovery be *prohibited
    /// until stated conditions are met*; unstated conditions are met vacuously, which
    /// would make the quarantine self-clearing.
    NoRecoveryConditions,
    /// The scope was [`Isolation::None`], which quarantines nothing.
    EmptyScope,
}

impl Quarantine {
    /// Construct a quarantine.
    ///
    /// # Errors
    /// [`QuarantineError::EmptyScope`] or [`QuarantineError::NoRecoveryConditions`].
    pub fn new(
        scope: Isolation,
        cause: FaultCode,
        entered_cycle: CycleStamp,
        recovery: BTreeSet<RecoveryCondition>,
    ) -> Result<Self, QuarantineError> {
        if matches!(scope, Isolation::None) {
            return Err(QuarantineError::EmptyScope);
        }
        if recovery.is_empty() {
            return Err(QuarantineError::NoRecoveryConditions);
        }
        Ok(Quarantine { scope, cause, entered_cycle, recovery })
    }

    /// Whether every recovery condition in `satisfied` covers this quarantine's
    /// requirements.
    #[must_use]
    pub fn may_be_lifted(&self, satisfied: &BTreeSet<RecoveryCondition>) -> bool {
        self.recovery.is_subset(satisfied)
    }
}

/// What a command needs in order to execute. The constraint engine builds one of these
/// and asks the quarantine set whether it is admissible.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct CommandRequirements {
    /// Axes this command will move, or whose position it depends on.
    ///
    /// "Depends on" is the part that matters: a Z-only descent still depends on X and
    /// Y being where the planner believes they are, so a well-formed Z command lists
    /// all three. A9's "no command may depend on a quarantined axis" is about
    /// dependence, not just actuation.
    pub axes: BTreeSet<AxisId>,
    /// Whether the command operates vacuum or purge.
    pub uses_pick_path: bool,
    /// Whether the command consumes a vision-derived correction.
    pub uses_vision_correction: bool,
}

impl CommandRequirements {
    /// A command that moves and depends on the given axes.
    #[must_use]
    pub fn for_axes(axes: impl IntoIterator<Item = AxisId>) -> Self {
        CommandRequirements {
            axes: axes.into_iter().collect(),
            uses_pick_path: false,
            uses_vision_correction: false,
        }
    }

    /// Mark this command as operating the pneumatic pick path.
    #[must_use]
    pub fn with_pick_path(mut self) -> Self {
        self.uses_pick_path = true;
        self
    }

    /// Mark this command as consuming a vision correction.
    #[must_use]
    pub fn with_vision_correction(mut self) -> Self {
        self.uses_vision_correction = true;
        self
    }
}

/// Why a command was refused by the quarantine set.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum CommandRefusal {
    /// The command depends on a quarantined axis.
    DependsOnQuarantinedAxis {
        /// The offending axis.
        axis: AxisId,
        /// The fault that quarantined it.
        cause: FaultCode,
    },
    /// The command uses the quarantined pick path.
    UsesQuarantinedPickPath {
        /// The fault that quarantined it.
        cause: FaultCode,
    },
    /// The command consumes a quarantined vision correction.
    UsesQuarantinedVisionCorrection {
        /// The fault that quarantined it.
        cause: FaultCode,
    },
    /// The whole machine is quarantined. Nothing is admissible.
    WholeMachineQuarantined {
        /// The fault that quarantined it.
        cause: FaultCode,
    },
}

/// The set of active quarantines, and the gate every command passes through.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct QuarantineSet {
    active: Vec<Quarantine>,
}

impl QuarantineSet {
    /// An empty set: nothing quarantined.
    #[must_use]
    pub fn new() -> Self {
        QuarantineSet { active: Vec::new() }
    }

    /// Add a quarantine. Adding the same scope twice keeps the earlier one, so the
    /// recorded onset cycle stays truthful.
    pub fn insert(&mut self, quarantine: Quarantine) {
        if !self.active.iter().any(|q| q.scope == quarantine.scope) {
            self.active.push(quarantine);
        }
    }

    /// Lift a quarantine whose recovery conditions are satisfied.
    ///
    /// Returns `true` if a quarantine was lifted. A quarantine whose conditions are
    /// not met is left in place and `false` is returned — there is no forcing variant,
    /// deliberately.
    pub fn try_lift(&mut self, scope: Isolation, satisfied: &BTreeSet<RecoveryCondition>) -> bool {
        let Some(index) =
            self.active.iter().position(|q| q.scope == scope && q.may_be_lifted(satisfied))
        else {
            return false;
        };
        self.active.remove(index);
        true
    }

    /// Everything currently quarantined.
    #[must_use]
    pub fn active(&self) -> &[Quarantine] {
        &self.active
    }

    /// Whether anything at all is quarantined.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.active.is_empty()
    }

    /// The quarantined axes.
    #[must_use]
    pub fn quarantined_axes(&self) -> BTreeSet<AxisId> {
        self.active
            .iter()
            .filter_map(|q| match q.scope {
                Isolation::Axis(a) => Some(a),
                _ => None,
            })
            .collect()
    }

    /// Whether a command may be issued.
    ///
    /// # Errors
    /// A [`CommandRefusal`] naming the first blocking quarantine found. Whole-machine
    /// quarantine is checked first so the refusal names the real cause rather than an
    /// incidental axis.
    pub fn admits(&self, req: &CommandRequirements) -> Result<(), CommandRefusal> {
        if let Some(q) = self.find(Isolation::WholeMachine) {
            return Err(CommandRefusal::WholeMachineQuarantined { cause: q.cause });
        }
        for axis in &req.axes {
            if let Some(q) = self.find(Isolation::Axis(*axis)) {
                return Err(CommandRefusal::DependsOnQuarantinedAxis {
                    axis: *axis,
                    cause: q.cause,
                });
            }
        }
        if req.uses_pick_path {
            if let Some(q) = self.find(Isolation::PickPath) {
                return Err(CommandRefusal::UsesQuarantinedPickPath { cause: q.cause });
            }
        }
        if req.uses_vision_correction {
            if let Some(q) = self.find(Isolation::VisionCorrection) {
                return Err(CommandRefusal::UsesQuarantinedVisionCorrection { cause: q.cause });
            }
        }
        Ok(())
    }

    fn find(&self, scope: Isolation) -> Option<&Quarantine> {
        self.active.iter().find(|q| q.scope == scope)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn recovery() -> BTreeSet<RecoveryCondition> {
        [RecoveryCondition::CausingFaultCleared, RecoveryCondition::AuthorizedResetAccepted]
            .into_iter()
            .collect()
    }

    fn quarantine(scope: Isolation, cause: FaultCode) -> Quarantine {
        Quarantine::new(scope, cause, CycleStamp(1), recovery()).expect("valid quarantine")
    }

    #[test]
    fn a_quarantine_without_recovery_conditions_is_refused() {
        assert_eq!(
            Quarantine::new(
                Isolation::PickPath,
                FaultCode::VacuumDrop,
                CycleStamp(1),
                BTreeSet::new()
            ),
            Err(QuarantineError::NoRecoveryConditions)
        );
    }

    #[test]
    fn a_quarantine_of_nothing_is_refused() {
        assert_eq!(
            Quarantine::new(Isolation::None, FaultCode::VacuumDrop, CycleStamp(1), recovery()),
            Err(QuarantineError::EmptyScope)
        );
    }

    #[test]
    fn no_command_may_depend_on_a_quarantined_axis() {
        let mut set = QuarantineSet::new();
        set.insert(quarantine(Isolation::Axis(AxisId::Y), FaultCode::AxisFollowingError));

        // A Z-only descent that depends on X and Y being where the planner thinks.
        let req = CommandRequirements::for_axes([AxisId::X, AxisId::Y, AxisId::Z]);
        assert_eq!(
            set.admits(&req),
            Err(CommandRefusal::DependsOnQuarantinedAxis {
                axis: AxisId::Y,
                cause: FaultCode::AxisFollowingError,
            })
        );

        // A pure R rotation depends on nothing quarantined.
        assert!(set.admits(&CommandRequirements::for_axes([AxisId::R])).is_ok());
    }

    #[test]
    fn whole_machine_quarantine_names_itself_not_an_incidental_axis() {
        let mut set = QuarantineSet::new();
        set.insert(quarantine(Isolation::Axis(AxisId::X), FaultCode::AxisFollowingError));
        set.insert(quarantine(Isolation::WholeMachine, FaultCode::LinkTimeout));
        assert_eq!(
            set.admits(&CommandRequirements::for_axes([AxisId::X])),
            Err(CommandRefusal::WholeMachineQuarantined { cause: FaultCode::LinkTimeout })
        );
    }

    #[test]
    fn pick_and_vision_paths_gate_independently() {
        let mut set = QuarantineSet::new();
        set.insert(quarantine(Isolation::PickPath, FaultCode::VacuumDrop));
        let move_only = CommandRequirements::for_axes([AxisId::X]);
        assert!(set.admits(&move_only).is_ok());
        assert_eq!(
            set.admits(&move_only.clone().with_pick_path()),
            Err(CommandRefusal::UsesQuarantinedPickPath { cause: FaultCode::VacuumDrop })
        );
        assert!(set.admits(&move_only.with_vision_correction()).is_ok());
    }

    #[test]
    fn recovery_is_prohibited_until_every_condition_is_met() {
        let mut set = QuarantineSet::new();
        set.insert(quarantine(Isolation::PickPath, FaultCode::VacuumDrop));

        let partial: BTreeSet<_> = [RecoveryCondition::CausingFaultCleared].into_iter().collect();
        assert!(!set.try_lift(Isolation::PickPath, &partial));
        assert!(!set.is_empty(), "a partially satisfied recovery must not lift the quarantine");

        assert!(set.try_lift(Isolation::PickPath, &recovery()));
        assert!(set.is_empty());
    }

    #[test]
    fn re_inserting_a_scope_keeps_the_original_onset_cycle() {
        let mut set = QuarantineSet::new();
        set.insert(quarantine(Isolation::PickPath, FaultCode::VacuumDrop));
        let later = Quarantine::new(
            Isolation::PickPath,
            FaultCode::VacuumNeverAchieved,
            CycleStamp(99),
            recovery(),
        )
        .expect("valid");
        set.insert(later);
        assert_eq!(set.active().len(), 1);
        assert_eq!(set.active().first().map(|q| q.entered_cycle), Some(CycleStamp(1)));
    }

    #[test]
    fn policy_factor_rejects_nonsense() {
        assert!(PolicyFactor::new(0.5).is_ok());
        assert!(PolicyFactor::new(1.0).is_ok());
        assert!(matches!(PolicyFactor::new(0.0), Err(DegradedError::FactorOutOfRange { .. })));
        assert!(matches!(PolicyFactor::new(1.5), Err(DegradedError::FactorOutOfRange { .. })));
        assert!(matches!(PolicyFactor::new(f64::NAN), Err(DegradedError::FactorOutOfRange { .. })));
    }

    #[test]
    fn quarantined_axes_are_enumerable_for_the_runtime_contract() {
        let mut set = QuarantineSet::new();
        set.insert(quarantine(Isolation::Axis(AxisId::X), FaultCode::AxisFollowingError));
        set.insert(quarantine(Isolation::PickPath, FaultCode::VacuumDrop));
        assert_eq!(set.quarantined_axes(), [AxisId::X].into_iter().collect());
    }
}
