//! Wiring calibration into the fetch sequence: [`apply_calibration`] rewrites
//! a [`PickSequence`] with calibrated pick points and depths, and [`diagnose`]
//! reports what is still missing.
//!
//! # The one refusal channel
//!
//! A step is pickable only when its (feeder, head) pair is
//! [`CalibrationStatus::Calibrated`]: a measured pick point for the
//! part/package now loaded, and a taught depth for that head at that feeder
//! with the same part/package (and the same fitted nozzle, when both are
//! known). Anything else refuses the pick — all three pick fields to `None`,
//! the step kept in the sequence — exactly like an unresolved feeder in
//! `fetch.rs`. Nothing here ever falls back to the stale table coordinates:
//! the table XYs are the *starting point* for a calibrated pick, never a
//! substitute for one.
//!
//! The strategies are untouched: they still emit raw table coordinates with
//! `calibrated: false`. Only a sequence that has been through
//! `apply_calibration` carries calibrated picks, and it says so
//! (`calibrated: true`, `refused_picks` counted).

use smt_contract::head::HeadBank;
use smt_contract::pneumatic::HeadId;
use smt_job::fetch::PickSequence;
use smt_job::job::JobPlan;
use smt_link::udp::{FEEDER_COUNT, NOZZLE_COUNT};

use crate::store::CalibrationStore;
use crate::types::{CalibrationStatus, FeederDiagnosis};

/// Apply the calibration store to a planned sequence, in place of the raw
/// table coordinates.
///
/// For every step: the pick point becomes table XY + the measured per-slot
/// delta, and the pick depth becomes the taught `pick_z_steps` for
/// (feeder, head). Steps that cannot be calibrated are refused (all three
/// pick fields to `None`) and counted in `refused_picks`. The returned
/// sequence has `calibrated: true`.
///
/// `heads` is the fitted head bank, when known: it lets the nozzle check run
/// (a depth taught with a different fitted nozzle refuses). `None` skips that
/// check — the depth is then trusted on its (feeder, head, part) alone, and
/// the operator must confirm the fitted nozzle matches the taught one.
#[must_use]
pub fn apply_calibration(
    job: &JobPlan,
    mut sequence: PickSequence,
    store: &CalibrationStore,
    heads: Option<&HeadBank>,
) -> PickSequence {
    let mut refused = 0;
    for step in &mut sequence.steps {
        let status = pair_status(job, store, heads, step.feeder, step.nozzle);
        if status != CalibrationStatus::Calibrated {
            step.pick_x_mm = None;
            step.pick_y_mm = None;
            step.pick_z_steps = None;
            refused += 1;
            continue;
        }
        // Calibrated: the lookups below cannot fail — `pair_status` just
        // proved every one of them — but each is still handled, never
        // unwrapped, so a store that changed under us refuses instead of
        // panicking.
        let Some(assignment) = job.feeders.get(step.feeder) else {
            step.pick_x_mm = None;
            step.pick_y_mm = None;
            step.pick_z_steps = None;
            refused += 1;
            continue;
        };
        let Ok(feeder_no) = u8::try_from(step.feeder) else {
            step.pick_x_mm = None;
            step.pick_y_mm = None;
            step.pick_z_steps = None;
            refused += 1;
            continue;
        };
        let Ok(head_no) = u8::try_from(step.nozzle) else {
            step.pick_x_mm = None;
            step.pick_y_mm = None;
            step.pick_z_steps = None;
            refused += 1;
            continue;
        };
        let (Some(correction), Some(depth)) = (
            store.feeder_correction(feeder_no),
            store.pick_depth(feeder_no, head_no),
        ) else {
            step.pick_x_mm = None;
            step.pick_y_mm = None;
            step.pick_z_steps = None;
            refused += 1;
            continue;
        };
        step.pick_x_mm = Some(assignment.x_mm + correction.dx_mm);
        step.pick_y_mm = Some(assignment.y_mm + correction.dy_mm);
        step.pick_z_steps = Some(depth.pick_z_steps);
    }
    sequence.calibrated = true;
    sequence.refused_picks = refused;
    sequence
}

/// Report every (feeder, head) pair the job needs, and its calibration state.
///
/// One entry per distinct pair used by an enabled placement, ordered by
/// (feeder, head). Placements whose program column nominates no head
/// (`nozzle == 0`) have no pair to diagnose and are skipped — they cannot be
/// calibrated until the program assigns a head.
#[must_use]
pub fn diagnose(
    job: &JobPlan,
    store: &CalibrationStore,
    heads: Option<&HeadBank>,
) -> Vec<FeederDiagnosis> {
    let mut pairs: Vec<(i64, i64)> = Vec::new();
    for task in job.enabled_tasks() {
        if task.columns.nozzle == 0 {
            continue;
        }
        let pair = (task.feeder, task.columns.nozzle);
        if !pairs.contains(&pair) {
            pairs.push(pair);
        }
    }
    pairs.sort_unstable();
    pairs
        .into_iter()
        .map(|(feeder, head)| {
            let status = pair_status(job, store, heads, feeder, head);
            let (part, package) = match job.feeders.get(feeder) {
                Some(a) => (
                    a.part.clone().unwrap_or_default(),
                    a.package.clone().unwrap_or_default(),
                ),
                None => (String::new(), String::new()),
            };
            FeederDiagnosis {
                feeder: u8::try_from(feeder).unwrap_or(0),
                head: u8::try_from(head).unwrap_or(0),
                part,
                package,
                status,
            }
        })
        .collect()
}

/// The calibration state of one (feeder, head) pair, for the part/package the
/// job says is loaded there.
fn pair_status(
    job: &JobPlan,
    store: &CalibrationStore,
    heads: Option<&HeadBank>,
    feeder: i64,
    head: i64,
) -> CalibrationStatus {
    let Ok(feeder_no) = u8::try_from(feeder) else {
        return CalibrationStatus::FeederUnmeasured;
    };
    if feeder_no < 1 || feeder_no > FEEDER_COUNT {
        return CalibrationStatus::FeederUnmeasured;
    }
    let Ok(head_no) = u8::try_from(head) else {
        return CalibrationStatus::DepthUntaught;
    };
    if head_no < 1 || head_no > NOZZLE_COUNT {
        return CalibrationStatus::DepthUntaught;
    }
    let Some(assignment) = job.feeders.get(feeder) else {
        return CalibrationStatus::FeederUnmeasured;
    };
    let (Some(part), Some(package)) = (&assignment.part, &assignment.package) else {
        return CalibrationStatus::FeederEmpty;
    };
    let Some(correction) = store.feeder_correction(feeder_no) else {
        return CalibrationStatus::FeederUnmeasured;
    };
    if correction.part != *part || correction.package != *package {
        return CalibrationStatus::PartChanged;
    }
    let Some(depth) = store.pick_depth(feeder_no, head_no) else {
        return CalibrationStatus::DepthUntaught;
    };
    if depth.part != *part || depth.package != *package {
        return CalibrationStatus::PartChanged;
    }
    // The nozzle check only runs when both sides are known: the depth records
    // the nozzle fitted when taught, the bank records the nozzle fitted now.
    // A mismatch means the head was re-nozzled since the teach — re-teach.
    if let (Some(bank), Some(recorded)) = (heads, depth.nozzle_id) {
        if let Some(config) = bank.get(HeadId(head_no)) {
            if let Some(fitted) = config.fitment.nozzle() {
                if fitted.0 != recorded {
                    return CalibrationStatus::NozzleChanged;
                }
            }
        }
    }
    CalibrationStatus::Calibrated
}
