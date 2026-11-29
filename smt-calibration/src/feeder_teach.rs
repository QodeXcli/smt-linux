//! Per-feeder measured pick point: move the gantry to the table XY, image the
//! feeder's pick point, record the measured absolute pick point in the
//! [`FeederBank`](smt_contract::feeder_bank::FeederBank).
//!
//! The table XYs are used as-is — the vendor origin is the machine origin
//! (owner-confirmed 2026-11-30), so there is no frame offset to apply. The
//! measurement is a pure per-slot correction: tape seating, slot wear.
//!
//! The measurement is bound to the part/package loaded when it was measured. A
//! feeder change invalidates it: when the part/package in a slot differs from
//! the calibrated one, that slot is uncalibrated until re-measured (see
//! [`crate::fetch_cal::apply_calibration`]).

use smt_job::feeder_map::FeederAssignment;
use smt_link::topology::MachineRouter;
use smt_link::udp::FEEDER_COUNT;

use crate::axis::move_gantry_to;
use crate::measurer::{FeederAdvancer, PositionMeasurer};

/// The measured pick point for one feeder, as taught: the absolute machine
/// XY the nozzle must go to, with the identity it was measured for. The
/// caller records it in the [`smt_contract::feeder_bank::FeederBank`] (via
/// `record_measurement`) — this struct is a teach result, not a store record.
#[derive(Debug, Clone, PartialEq)]
pub struct MeasuredPickPoint {
    /// 1-based feeder number.
    pub feeder: u8,
    /// Measured pick X, machine millimetres.
    pub pick_x_mm: f64,
    /// Measured pick Y, machine millimetres.
    pub pick_y_mm: f64,
    /// The part loaded when measured — a change invalidates the measurement.
    pub part: String,
    /// The package loaded when measured.
    pub package: String,
    /// Unix time in milliseconds when measured.
    pub measured_at_unix_ms: u64,
    /// Who/what measured it, e.g. `teach-feeder`.
    pub measured_by: String,
}

/// Configuration for [`teach_feeder`].
#[derive(Debug, Clone, Copy)]
pub struct FeederTeachConfig {
    /// How many times to grab each sample (repeatability check). Default 2.
    pub grabs_per_sample: usize,
    /// Max |grab − first grab| for a stable measurement, millimetres.
    /// Default 0.2.
    pub repeatability_tol_mm: f64,
}

impl Default for FeederTeachConfig {
    fn default() -> Self {
        Self { grabs_per_sample: 2, repeatability_tol_mm: 0.2 }
    }
}

/// Teach one feeder's measured pick point.
///
/// 1. Move the gantry to the table XY (as-is: the vendor origin is the
///    machine origin).
/// 2. Measure the pick point `grabs_per_sample` times. The grabs must agree
///    within `repeatability_tol_mm`, or the measurement is unstable and the
///    teach refuses.
/// 3. Advance the feeder once (pneumatic only — the advancer refuses electric
///    feeders honestly).
/// 4. Measure again: a part must be at the pick point after the advance, at
///    the same position within tolerance. This proves the pocket is loaded
///    and the advance put a part where the next pick expects it.
///
/// Returns the [`MeasuredPickPoint`] (the caller records it in the bank).
///
/// ⚠ A failed advance with a part already in the pocket is not detectable
/// here — the post-advance measurement still finds a part at the pick point.
/// That failure is caught at pick-verify time (the pick-depth teach's vacuum
/// / tip check), not here. The advancer reports its own failures; the pocket
/// check only proves presence.
///
/// # Errors
/// Any refusal, with an operator-facing message: empty slot, unstable
/// measurement, advance failure, or no part after the advance. On error
/// nothing is recorded.
pub fn teach_feeder(
    router: &MachineRouter,
    measurer: &mut dyn PositionMeasurer,
    advancer: &mut dyn FeederAdvancer,
    slot: &FeederAssignment,
    config: &FeederTeachConfig,
    now_unix_ms: u64,
) -> Result<MeasuredPickPoint, String> {
    let feeder_no = u8::try_from(slot.index)
        .map_err(|_| format!("feeder index {} is not a feeder number", slot.index))?;
    if !(1..=FEEDER_COUNT).contains(&feeder_no) {
        return Err(format!("feeder {feeder_no} outside 1..={FEEDER_COUNT}"));
    }
    if config.grabs_per_sample < 1 {
        return Err("feeder teach needs at least one grab per sample".to_owned());
    }
    let part = slot.part.clone().ok_or_else(|| {
        format!("feeder {feeder_no} has no part loaded — cannot teach an empty slot")
    })?;
    let package = slot.package.clone().ok_or_else(|| {
        format!("feeder {feeder_no} has no package loaded — cannot teach an empty slot")
    })?;

    // The table XYs as-is: the vendor origin is the machine origin, exactly
    // (owner-confirmed 2026-11-30). No frame offset exists or is applied.
    move_gantry_to(router, slot.x_mm, slot.y_mm)?;

    // Repeatability grabs: the mean is the measurement, the spread is the
    // stability check.
    let mut sum_x = 0.0;
    let mut sum_y = 0.0;
    let mut first: Option<(f64, f64)> = None;
    for _ in 0..config.grabs_per_sample {
        let (mx, my) = measurer.measure_pick_point(feeder_no, slot.x_mm, slot.y_mm)?;
        if let Some((fx, fy)) = first {
            if (mx - fx).abs() > config.repeatability_tol_mm
                || (my - fy).abs() > config.repeatability_tol_mm
            {
                return Err(format!(
                    "feeder {feeder_no} pick-point measurement unstable across grabs ({mx:.2}, {my:.2}) vs ({fx:.2}, {fy:.2}) — inspect the feeder, nothing recorded"
                ));
            }
        } else {
            first = Some((mx, my));
        }
        sum_x += mx;
        sum_y += my;
    }
    let n = config.grabs_per_sample as f64;
    let mean_x = sum_x / n;
    let mean_y = sum_y / n;

    // Advance once, then confirm a part is at the pick point at the same
    // position. A part that moved with the advance proves the pocket is
    // loaded; a missing part refuses the teach.
    advancer.advance(feeder_no)?;
    let (px, py) = measurer.measure_pick_point(feeder_no, slot.x_mm, slot.y_mm)?;
    if (px - mean_x).abs() > config.repeatability_tol_mm
        || (py - mean_y).abs() > config.repeatability_tol_mm
    {
        return Err(format!(
            "feeder {feeder_no} pick point moved across the advance ({px:.2}, {py:.2}) vs ({mean_x:.2}, {mean_y:.2}) — part seating varies or the advance failed; inspect the feeder, nothing recorded"
        ));
    }

    Ok(MeasuredPickPoint {
        feeder: feeder_no,
        pick_x_mm: mean_x,
        pick_y_mm: mean_y,
        part,
        package,
        measured_at_unix_ms: now_unix_ms,
        measured_by: "teach-feeder".to_owned(),
    })
}
