//! Building the pick-and-place cycle for one placement.
//!
//! One placement expands to a fixed choreography: travel to the feeder at a safe height,
//! descend, take vacuum, settle, lift the part, carry it to the board while rotating to
//! the placement angle, descend, release vacuum, purge, and lift clear. Each op is
//! tagged with the [`smt_contract::pneumatic::PickPhase`] it belongs to so the runtime
//! drives the contract's vacuum interlock in lockstep.
//!
//! ## The planner invents no calibration
//!
//! The travel / pick / place Z heights and the settle / purge dwells are **inputs**
//! ([`CycleParams`]) the caller must supply from validated calibration. The planner does
//! not guess a board height or a settle time; those are real, tuned, machine-specific
//! numbers.
//!
//! ## ⚠ Safety
//!
//! Every descent-into-the-work move and every valve command below is marked
//! safety-relevant: none of them can be undone by anything except software, because the
//! E-stop cuts motor power and does not vent a valve. The vacuum-off-before-purge
//! ordering here mirrors the contract's mutual-exclusion rule; the real
//! [`smt_contract::pneumatic::ValveBank`] still enforces it by construction at runtime.

use smt_contract::pneumatic::{ValveCommand, ValveId, PURGE_MAX_MS, PURGE_MIN_MS};
use smt_contract::time::DurationNs;
use smt_job::fetch::PickPlace;

use crate::limits::MotionLimits;
use crate::moves::CoordinatedMove;
use crate::profile::ProfileKind;
use crate::program::{Action, CyclePhase, PlannedOp, Pose};

/// The tuned, per-machine parameters of a pick-place cycle. All Z values are in the
/// machine's Z convention (larger = further into the work); the caller supplies them.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CycleParams {
    /// Safe travel height: the nozzle clears all parts and feeders at this Z.
    pub safe_z_mm: f64,
    /// Nozzle Z at the feeder pick.
    pub pick_z_mm: f64,
    /// Nozzle Z at the board place.
    pub place_z_mm: f64,
    /// Vacuum settle delay after the valve is energised (the package's `fzku.txt` pick
    /// delay). Carried as the contract's [`DurationNs`].
    pub settle: DurationNs,
    /// Purge blow pulse length at release. Must lie in the contract's qualified
    /// 80–200 ms window.
    pub purge: DurationNs,
    /// Which velocity-profile shape to use for the moves.
    pub profile: ProfileKind,
}

impl CycleParams {
    /// Check the parameters for internal consistency, returning every problem found.
    ///
    /// This catches an inverted safe height (safe Z not clear of the pick/place depth)
    /// and a purge pulse outside the qualified window — both of which would be unsafe or
    /// out of spec, and neither of which the planner may silently "fix".
    #[must_use]
    pub fn problems(&self) -> Vec<CycleParamProblem> {
        let mut out = Vec::new();
        // "Clear of the work" means a smaller Z than the pick/place depth, in this
        // machine's convention where larger Z is further down.
        if self.safe_z_mm >= self.pick_z_mm {
            out.push(CycleParamProblem::SafeHeightNotClearOfPick);
        }
        if self.safe_z_mm >= self.place_z_mm {
            out.push(CycleParamProblem::SafeHeightNotClearOfPlace);
        }
        let purge_ms = self.purge.as_millis_f64();
        if purge_ms < PURGE_MIN_MS as f64 || purge_ms > PURGE_MAX_MS as f64 {
            out.push(CycleParamProblem::PurgeOutOfWindow { requested_ms: purge_ms });
        }
        out
    }
}

/// A consistency problem in [`CycleParams`].
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum CycleParamProblem {
    /// The safe travel Z is not clear of the pick depth.
    SafeHeightNotClearOfPick,
    /// The safe travel Z is not clear of the place depth.
    SafeHeightNotClearOfPlace,
    /// The purge pulse is outside the qualified 80–200 ms window.
    PurgeOutOfWindow {
        /// The rejected duration, ms.
        requested_ms: f64,
    },
}

/// Why a placement could not be turned into a cycle.
#[derive(Debug, Clone, PartialEq)]
pub enum CycleSkip {
    /// The placement's feeder was unresolved, so there is no pick location.
    NoPickLocation {
        /// The placement sequence index.
        seq: i64,
        /// The reference designator.
        refdes: String,
    },
}

/// The ops of one cycle plus the pose the machine is left in.
#[derive(Debug, Clone)]
pub struct Cycle {
    /// The ordered ops.
    pub ops: Vec<PlannedOp>,
    /// The pose at the end (over the board, at safe height, at the placement angle).
    pub end_pose: Pose,
    /// Index into [`Cycle::ops`] of the descend-into-the-feeder move.
    ///
    /// Carried rather than re-derived because [`crate::overlap`] has to know the instant
    /// the nozzle enters the feeder, and matching on a note string would silently break
    /// the moment the choreography is edited.
    pub descend_to_pick: usize,
    /// Index into [`Cycle::ops`] of the move that lifts the part clear of the feeder —
    /// the instant the feeder is free to be stroked again.
    pub lift_with_part: usize,
}

fn seconds(d: DurationNs) -> f64 {
    d.as_millis_f64() / 1000.0
}

/// Build the pick-place cycle for one placement.
///
/// `pick_angle_deg` is the feeder's pick rotation, if known; when `None`, the nozzle is
/// not pre-rotated at the feeder (no angle is invented) and only the placement rotation
/// is applied on the way to the board.
///
/// # Errors
/// [`CycleSkip::NoPickLocation`] if the placement has no resolved feeder coordinate.
pub fn build_cycle(
    step: &PickPlace,
    pick_angle_deg: Option<f64>,
    params: &CycleParams,
    limits: &MotionLimits,
    start_pose: Pose,
) -> Result<Cycle, CycleSkip> {
    let (Some(pick_x), Some(pick_y)) = (step.pick_x_mm, step.pick_y_mm) else {
        return Err(CycleSkip::NoPickLocation { seq: step.seq, refdes: step.refdes.clone() });
    };
    let kind = params.profile;
    let pick_r = pick_angle_deg.unwrap_or(start_pose.r);
    let place_r = step.rotation_deg;

    let mut ops: Vec<PlannedOp> = Vec::new();
    let mut cursor = start_pose;

    let travel = |to: Pose, phase, safety, note, ops: &mut Vec<PlannedOp>, cursor: &mut Pose| {
        let m = CoordinatedMove::plan(*cursor, to, limits, kind);
        *cursor = to;
        ops.push(PlannedOp { action: Action::Move(m), phase, safety_relevant: safety, note });
    };

    // 0. Lift to safe height in place, if not already clear.
    if cursor.z > params.safe_z_mm {
        travel(
            Pose::new(cursor.x, cursor.y, params.safe_z_mm, cursor.r),
            CyclePhase::Idle,
            true,
            "lift to safe height",
            &mut ops,
            &mut cursor,
        );
    }
    // 1. Travel to the feeder at safe height, pre-rotating to the pick angle.
    travel(
        Pose::new(pick_x, pick_y, params.safe_z_mm, pick_r),
        CyclePhase::Idle,
        false,
        "travel to feeder",
        &mut ops,
        &mut cursor,
    );
    // 2. Descend to the pick depth. ⚠ into the feeder.
    // Bound where the op is pushed, so it cannot drift out of step with the choreography.
    let descend_to_pick = ops.len();
    travel(
        Pose::new(pick_x, pick_y, params.pick_z_mm, pick_r),
        CyclePhase::Idle,
        true,
        "descend to pick",
        &mut ops,
        &mut cursor,
    );
    // 3. Vacuum on. ⚠ valve. Phase becomes Settling.
    ops.push(PlannedOp {
        action: Action::Valve { valve: ValveId::VacuumPick, command: ValveCommand::Energise },
        phase: CyclePhase::Settling,
        safety_relevant: true,
        note: "energise vacuum (pick)",
    });
    // 4. Settle dwell — the part must be proven seated (Verifying) at runtime after this.
    ops.push(PlannedOp {
        action: Action::Dwell { seconds: seconds(params.settle) },
        phase: CyclePhase::Settling,
        safety_relevant: false,
        note: "vacuum settle",
    });
    // 5. Lift the part clear. Phase Carrying.
    let lift_with_part = ops.len();
    travel(
        Pose::new(pick_x, pick_y, params.safe_z_mm, pick_r),
        CyclePhase::Carrying,
        true,
        "lift with part",
        &mut ops,
        &mut cursor,
    );
    // 6. Carry to the board, rotating to the placement angle en route.
    travel(
        Pose::new(step.place_x_mm, step.place_y_mm, params.safe_z_mm, place_r),
        CyclePhase::Carrying,
        true,
        "carry to board (rotate to place angle)",
        &mut ops,
        &mut cursor,
    );
    // 7. Descend to the place depth. ⚠ into the board.
    travel(
        Pose::new(step.place_x_mm, step.place_y_mm, params.place_z_mm, place_r),
        CyclePhase::Carrying,
        true,
        "descend to place",
        &mut ops,
        &mut cursor,
    );
    // 8. Release vacuum FIRST (never both valves energised). ⚠ valve. Phase Releasing.
    ops.push(PlannedOp {
        action: Action::Valve { valve: ValveId::VacuumPick, command: ValveCommand::DeEnergise },
        phase: CyclePhase::Releasing,
        safety_relevant: true,
        note: "release vacuum",
    });
    // 9. Purge blow on. ⚠ valve.
    ops.push(PlannedOp {
        action: Action::Valve { valve: ValveId::PurgeBlow, command: ValveCommand::Energise },
        phase: CyclePhase::Releasing,
        safety_relevant: true,
        note: "purge blow (place)",
    });
    // 10. Purge pulse dwell.
    ops.push(PlannedOp {
        action: Action::Dwell { seconds: seconds(params.purge) },
        phase: CyclePhase::Releasing,
        safety_relevant: false,
        note: "purge pulse",
    });
    // 11. Purge blow off. ⚠ valve.
    ops.push(PlannedOp {
        action: Action::Valve { valve: ValveId::PurgeBlow, command: ValveCommand::DeEnergise },
        phase: CyclePhase::Releasing,
        safety_relevant: true,
        note: "purge off",
    });
    // 12. Lift clear. Phase Idle again.
    travel(
        Pose::new(step.place_x_mm, step.place_y_mm, params.safe_z_mm, place_r),
        CyclePhase::Idle,
        true,
        "lift clear of board",
        &mut ops,
        &mut cursor,
    );

    Ok(Cycle { ops, end_pose: cursor, descend_to_pick, lift_with_part })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn params() -> CycleParams {
        CycleParams {
            safe_z_mm: 0.0,
            pick_z_mm: 12.0,
            place_z_mm: 10.0,
            settle: DurationNs::from_millis_f64(30.0).unwrap(),
            purge: DurationNs::from_millis_f64(120.0).unwrap(),
            profile: ProfileKind::SCurve,
        }
    }

    fn step() -> PickPlace {
        PickPlace {
            seq: 1,
            refdes: "U4".into(),
            footprint: "0805C".into(),
            panel_index: 1,
            feeder: 27,
            pick_x_mm: Some(-82.65),
            pick_y_mm: Some(-404.20),
            place_x_mm: 1.24,
            place_y_mm: -1.46,
            rotation_deg: 90.0,
            nozzle: 1,
            group: 0,
            angle_compensation_deg: 0,
        }
    }

    #[test]
    fn cycle_never_energises_both_valves_at_once() {
        let c = build_cycle(
            &step(),
            Some(-25.0),
            &params(),
            &MotionLimits::conservative_placeholder(),
            Pose::new(0.0, 0.0, 0.0, 0.0),
        )
        .unwrap();
        // Walk the valve commands and assert vacuum is de-energised before purge energises.
        let mut vacuum_open = false;
        let mut purge_open = false;
        for op in &c.ops {
            if let Action::Valve { valve, command } = op.action {
                match (valve, command) {
                    (ValveId::VacuumPick, ValveCommand::Energise) => vacuum_open = true,
                    (ValveId::VacuumPick, ValveCommand::DeEnergise) => vacuum_open = false,
                    (ValveId::PurgeBlow, ValveCommand::Energise) => purge_open = true,
                    (ValveId::PurgeBlow, ValveCommand::DeEnergise) => purge_open = false,
                }
                assert!(!(vacuum_open && purge_open), "mutual exclusion violated");
            }
        }
    }

    #[test]
    fn cycle_ends_over_the_board_at_safe_height_and_place_angle() {
        let c = build_cycle(
            &step(),
            Some(-25.0),
            &params(),
            &MotionLimits::conservative_placeholder(),
            Pose::new(0.0, 0.0, 0.0, 0.0),
        )
        .unwrap();
        assert_eq!(c.end_pose.z, 0.0);
        assert_eq!(c.end_pose.r, 90.0);
        assert!((c.end_pose.x - 1.24).abs() < 1e-9);
    }

    #[test]
    fn an_unresolved_feeder_is_skipped_with_a_reason() {
        let mut s = step();
        s.pick_x_mm = None;
        let e = build_cycle(
            &s,
            None,
            &params(),
            &MotionLimits::conservative_placeholder(),
            Pose::new(0.0, 0.0, 0.0, 0.0),
        );
        assert_eq!(
            e.err(),
            Some(CycleSkip::NoPickLocation { seq: 1, refdes: "U4".into() }),
            "an unresolved feeder is skipped with its identity, not silently dropped"
        );
    }

    #[test]
    fn param_problems_flag_bad_safe_height_and_purge() {
        let bad = CycleParams {
            safe_z_mm: 20.0, // below the pick/place depth => not clear
            pick_z_mm: 12.0,
            place_z_mm: 10.0,
            settle: DurationNs::from_millis_f64(30.0).unwrap(),
            purge: DurationNs::from_millis_f64(500.0).unwrap(), // out of window
            profile: ProfileKind::SCurve,
        };
        let problems = bad.problems();
        assert!(problems.contains(&CycleParamProblem::SafeHeightNotClearOfPick));
        assert!(problems.contains(&CycleParamProblem::SafeHeightNotClearOfPlace));
        assert!(problems.iter().any(|p| matches!(p, CycleParamProblem::PurgeOutOfWindow { .. })));
    }
}
