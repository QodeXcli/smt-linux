//! The motion program: an ordered list of coordinated moves, valve commands, and
//! dwells, each annotated with the contract pick-phase it belongs to.
//!
//! The program is the planner's product. It is engineering-unit and machine-agnostic:
//! millimetres, degrees, seconds. Turning it into wire frames is smt-link's job; the
//! per-phase [`smt_contract::pneumatic::PickPhase`] annotation lets the supervisor drive
//! the contract's vacuum interlock without the planner re-implementing it.

use smt_contract::pneumatic::{ValveCommand, ValveId};

use crate::moves::CoordinatedMove;

/// A machine pose in engineering units: X/Y/Z in millimetres, R in degrees.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Pose {
    /// Gantry X, mm.
    pub x: f64,
    /// Gantry Y, mm.
    pub y: f64,
    /// Nozzle Z, mm (larger = further down into the board, per the machine's sign).
    pub z: f64,
    /// Rotation R, degrees.
    pub r: f64,
}

impl Pose {
    /// A pose from its four components.
    #[must_use]
    pub const fn new(x: f64, y: f64, z: f64, r: f64) -> Self {
        Pose { x, y, z, r }
    }
}

/// Which stage of the pick cycle an op belongs to.
///
/// This *names* the contract's [`smt_contract::pneumatic::PickPhase`] without carrying
/// its runtime timestamps: the planner cannot know when the vacuum valve will actually
/// be energised, and inventing a `TimePoint` to fill the contract variant would be a
/// fabricated value. The supervisor pairs this label with the real clock to build the
/// actual `PickPhase` it feeds the vacuum interlock.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CyclePhase {
    /// Nothing held, no valve energised.
    Idle,
    /// Vacuum commanded on, waiting out the package's settle delay.
    Settling,
    /// Settle elapsed; the part must now be proven seated.
    Verifying,
    /// A part is held and the gantry is moving.
    Carrying,
    /// Vacuum released, purge pulse commanded.
    Releasing,
}

/// One concrete action in a program.
#[derive(Debug, Clone)]
pub enum Action {
    /// A coordinated multi-axis move to a new pose.
    Move(CoordinatedMove),
    /// A valve command. The planner emits these already respecting the contract's
    /// mutual-exclusion rule; the runtime still passes them through the real
    /// [`smt_contract::pneumatic::ValveBank`], which enforces it by construction.
    Valve {
        /// Which valve.
        valve: ValveId,
        /// Energise or de-energise.
        command: ValveCommand,
    },
    /// Hold position for a fixed time (settle, purge pulse, or a deliberate pause).
    Dwell {
        /// Seconds to wait.
        seconds: f64,
    },
}

/// One planned operation: an action plus the phase it belongs to and whether it is
/// safety-relevant.
#[derive(Debug, Clone)]
pub struct PlannedOp {
    /// What to do.
    pub action: Action,
    /// The contract pick-phase this op belongs to, so the supervisor can drive the
    /// vacuum interlock with the same phase the planner assumed.
    pub phase: CyclePhase,
    /// `true` for actions that move the nozzle into the board or change a valve — the
    /// ones with no independent means of being undone: the E-stop cuts motor power, but
    /// it does not retract a nozzle or vent a valve. Surfaced so a caller can gate or
    /// log them.
    pub safety_relevant: bool,
    /// A short human-facing description of the step.
    pub note: &'static str,
}

impl PlannedOp {
    /// The time this op occupies: a move's duration, a dwell's seconds, zero for an
    /// instantaneous valve command.
    #[must_use]
    pub fn duration(&self) -> f64 {
        match &self.action {
            Action::Move(m) => m.duration(),
            Action::Dwell { seconds } => *seconds,
            Action::Valve { .. } => 0.0,
        }
    }
}

/// A whole motion program.
#[derive(Debug, Clone, Default)]
pub struct MotionProgram {
    /// The ops, in execution order.
    pub ops: Vec<PlannedOp>,
}

impl MotionProgram {
    /// An empty program.
    #[must_use]
    pub fn new() -> Self {
        MotionProgram { ops: Vec::new() }
    }

    /// Append one op.
    pub fn push(&mut self, op: PlannedOp) {
        self.ops.push(op);
    }

    /// Append the ops of another program.
    pub fn extend(&mut self, ops: impl IntoIterator<Item = PlannedOp>) {
        self.ops.extend(ops);
    }

    /// Total wall-clock time of the program: the sum of every op's duration. Valve
    /// commands are instantaneous, so this is moves + dwells.
    #[must_use]
    pub fn duration(&self) -> f64 {
        self.ops.iter().map(PlannedOp::duration).sum()
    }

    /// Count of safety-relevant ops (valve commands and into-board moves). Never zero
    /// for a real placement program — a reminder that every one of those steps is undone
    /// by software or not at all.
    #[must_use]
    pub fn safety_relevant_count(&self) -> usize {
        self.ops.iter().filter(|o| o.safety_relevant).count()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn duration_sums_moves_and_dwells_only() {
        let mut p = MotionProgram::new();
        p.push(PlannedOp {
            action: Action::Dwell { seconds: 0.05 },
            phase: CyclePhase::Idle,
            safety_relevant: false,
            note: "settle",
        });
        p.push(PlannedOp {
            action: Action::Valve { valve: ValveId::VacuumPick, command: ValveCommand::Energise },
            phase: CyclePhase::Idle,
            safety_relevant: true,
            note: "vacuum on",
        });
        assert!((p.duration() - 0.05).abs() < 1e-12, "valve is instantaneous");
        assert_eq!(p.safety_relevant_count(), 1);
    }
}
