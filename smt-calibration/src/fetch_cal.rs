//! Wiring calibration into the fetch sequence: [`apply_calibration`] rewrites
//! a [`PickSequence`] with calibrated pick points and depths, [`diagnose`]
//! reports what is still missing, and [`gate_job`] is the Arm gate —
//! [`FeederBank::admits`] over every slot the job needs.
//!
//! # The one refusal channel
//!
//! A step is pickable only when [`FeederBank::admits`] passes for its
//! (feeder, head) pair: the slot exists, the loaded part matches the job,
//! the pick point is measured, and the pick depth is taught within its hard
//! ceiling. Anything else refuses the pick — all three pick fields to `None`,
//! the step kept in the sequence — exactly like an unresolved feeder in
//! `fetch.rs`. Nothing here ever falls back to the stale table coordinates:
//! the table XYs are the *starting point* for a calibrated pick, never a
//! substitute for one.
//!
//! The strategies are untouched: they still emit raw table coordinates with
//! `calibrated: false`. Only a sequence that has been through
//! `apply_calibration` carries calibrated picks, and it says so
//! (`calibrated: true`, `refused_picks` counted).

use smt_contract::feeder_bank::{FeederBank, FeederRefusal};
use smt_contract::pneumatic::HeadId;
use smt_job::fetch::PickSequence;
use smt_job::job::JobPlan;

use crate::types::{CalibrationStatus, FeederDiagnosis};

/// The (feeder, head) pairs a job needs, in (feeder, head) order. One entry
/// per distinct pair used by an enabled placement. Placements whose program
/// column nominates no head (`nozzle == 0`) have no pair and are skipped —
/// they cannot be calibrated until the program assigns a head.
fn needed_pairs(job: &JobPlan) -> Vec<(i64, i64)> {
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
}

/// Map a gate refusal to the diagnose status.
fn status_of(result: Result<(), FeederRefusal>) -> CalibrationStatus {
    match result {
        Ok(()) => CalibrationStatus::Calibrated,
        Err(FeederRefusal::UnknownSlot(_)) => CalibrationStatus::FeederUnmeasured,
        Err(FeederRefusal::EmptySlot(_)) => CalibrationStatus::FeederEmpty,
        Err(FeederRefusal::PartMismatch { .. }) => CalibrationStatus::PartChanged,
        Err(FeederRefusal::NotCalibrated(_)) => CalibrationStatus::FeederUnmeasured,
        Err(FeederRefusal::Invalidated { .. }) => CalibrationStatus::Invalidated,
        Err(FeederRefusal::PickDepthNotReady { .. }) => CalibrationStatus::DepthUntaught,
    }
}

/// Run the bank gate for one (feeder, head) pair, ignoring the returned pick.
///
/// Slot numbers start at 1 and heads at 1, so `0` is the sentinel for "not
/// a feeder/head number at all" when the job's numbers do not fit `u8`.
fn gate_pair(
    job: &JobPlan,
    bank: &FeederBank,
    feeder: i64,
    head: i64,
) -> Result<(), FeederRefusal> {
    let Ok(feeder_no) = u8::try_from(feeder) else {
        return Err(FeederRefusal::UnknownSlot(0));
    };
    let Ok(head_no) = u8::try_from(head) else {
        return Err(FeederRefusal::PickDepthNotReady { slot: feeder_no, head: HeadId(0) });
    };
    let Some(assignment) = job.feeders.get(feeder) else {
        return Err(FeederRefusal::UnknownSlot(feeder_no));
    };
    let Some(part) = &assignment.part else {
        return Err(FeederRefusal::EmptySlot(feeder_no));
    };
    bank.admits(feeder_no, part, HeadId(head_no)).map(|_| ())
}

/// The Arm gate: run [`FeederBank::admits`] on every slot the job needs and
/// return every refusal. An empty vector means the job may arm; any entry
/// names a slot that must be (re-)taught first. The job file's feeder table
/// is only intent — the bank is the authority, and a slot the bank does not
/// know is refused, never assumed.
#[must_use]
pub fn gate_job(job: &JobPlan, bank: &FeederBank) -> Vec<FeederRefusal> {
    let mut refusals = Vec::new();
    for (feeder, head) in needed_pairs(job) {
        if let Err(refusal) = gate_pair(job, bank, feeder, head) {
            refusals.push(refusal);
        }
    }
    refusals
}

/// Apply the feeder bank to a planned sequence, in place of the raw table
/// coordinates.
///
/// For every step: the pick point and depth become the bank's authoritative
/// values. Steps that cannot be calibrated are refused (all three pick
/// fields to `None`) and counted in `refused_picks`. The returned sequence
/// has `calibrated: true`.
#[must_use]
pub fn apply_calibration(
    job: &JobPlan,
    mut sequence: PickSequence,
    bank: &FeederBank,
) -> PickSequence {
    let mut refused = 0;
    for step in &mut sequence.steps {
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
        let Some(part) = job.feeders.get(step.feeder).and_then(|a| a.part.clone()) else {
            step.pick_x_mm = None;
            step.pick_y_mm = None;
            step.pick_z_steps = None;
            refused += 1;
            continue;
        };
        match bank.admits(feeder_no, &part, HeadId(head_no)) {
            Ok(pick) => {
                step.pick_x_mm = Some(pick.x_mm);
                step.pick_y_mm = Some(pick.y_mm);
                step.pick_z_steps = Some(pick.z_steps);
            }
            Err(_) => {
                step.pick_x_mm = None;
                step.pick_y_mm = None;
                step.pick_z_steps = None;
                refused += 1;
            }
        }
    }
    sequence.calibrated = true;
    sequence.refused_picks = refused;
    sequence
}

/// Report every (feeder, head) pair the job needs, and its calibration state.
#[must_use]
pub fn diagnose(job: &JobPlan, bank: &FeederBank) -> Vec<FeederDiagnosis> {
    needed_pairs(job)
        .into_iter()
        .map(|(feeder, head)| {
            let status = status_of(gate_pair(job, bank, feeder, head));
            let (part, package) = match job.feeders.get(feeder) {
                Some(a) => {
                    (a.part.clone().unwrap_or_default(), a.package.clone().unwrap_or_default())
                }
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
