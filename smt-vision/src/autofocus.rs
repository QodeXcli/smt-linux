//! Two-stage (coarse-to-fine) Tenengrad autofocus over step-addressed Z lifts.
//!
//! # ⚠ Safety-relevant — moves a real nozzle lift
//!
//! This routine drives a [`StepFocusAxis`] through `[z_min_steps, z_max_steps]`. Neither
//! STM32 controller on this machine enforces travel limits (`CLAUDE.md`,
//! `SafetyResidual::NoControllerSideTravelLimit`), and the E-stop is single-channel and
//! needs a person's hand. Every step is bounds-checked against `soft_limits_steps()` and
//! checked against [`CancelToken`] before each move.

use crate::auto_exposure::analyze_histogram;
use crate::camera::CameraError;
use crate::frame::{CancelToken, GrayFrame, PixelCamera, Roi, StepFocusAxis};
use smt_contract::time::TimePoint;

/// Configuration for [`run_autofocus`], in motor steps.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AutofocusConfig {
    /// Start of the Z sweep, motor steps.
    pub z_min_steps: i64,
    /// End of the Z sweep, motor steps (must be `> z_min_steps`).
    pub z_max_steps: i64,
    /// Coarse sweep step size, motor steps (e.g. `40`).
    pub coarse_step: i64,
    /// Fine sweep step size around the coarse peak, motor steps (e.g. `4`).
    pub fine_step: i64,
    /// Optional ROI confining sharpness scoring to the nozzle tip / part.
    pub roi: Option<Roi>,
    /// Frames averaged per Z stop to suppress sensor noise (`>= 1`).
    pub frames_to_average: usize,
    /// Stale buffered frames discarded after each Z step.
    pub discard_stale_frames: usize,
    /// Minimum peak-to-valley ratio required to trust the focus peak (e.g. `1.25`).
    pub min_contrast_ratio: f64,
    /// Reject completely dark frames (`mean < min_mean_intensity`).
    pub min_mean_intensity: f64,
    /// Reject heavily overexposed frames (`mean > max_mean_intensity`).
    pub max_mean_intensity: f64,
}

/// Output of a validated autofocus run.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct FocusResult {
    /// Optimal Z position rounded to whole motor steps.
    pub best_z_steps: i64,
    /// Sub-step parabolic peak estimate, for diagnostics and drift tracking.
    pub best_z_substep: f64,
    /// Tenengrad sharpness score at the peak.
    pub best_score: f64,
    /// Ratio of max to min sharpness observed across the coarse sweep.
    pub contrast_ratio: f64,
    /// Total Z stops sampled.
    pub samples_taken: usize,
}

/// Why autofocus failed.
#[derive(Debug, Clone, PartialEq)]
pub enum AutofocusError {
    /// Cancelled via [`CancelToken`]; `axis.stop_now()` was invoked.
    Cancelled,
    /// Invalid configuration parameters.
    InvalidConfig(&'static str),
    /// Requested sweep or target falls outside the axis soft limits.
    AxisOutOfBounds {
        /// Requested step.
        requested: i64,
        /// Lower safe bound.
        min: i64,
        /// Upper safe bound.
        max: i64,
    },
    /// Camera error during frame acquisition.
    Camera(CameraError),
    /// Axis motion error.
    Motion(String),
    /// Frame too dark or saturated to score meaningfully.
    PoorImageQuality {
        /// Measured mean intensity.
        mean_intensity: f64,
    },
    /// Sweep curve is flat (likely missing part or wrong lighting).
    UnreliablePeak {
        /// Measured max/min sharpness ratio.
        contrast_ratio: f64,
    },
}

/// Compute noise-resistant Tenengrad sharpness (3×3 Gaussian pre-filter + 3×3 Sobel)
/// inside `roi`, completely free of slice indexing and external C/C++ libraries.
#[must_use]
pub fn tenengrad_score(frame: &GrayFrame, roi: Option<Roi>) -> Option<f64> {
    let (x0, y0, x1, y1) = frame.clip_roi(roi)?;
    let w = usize::try_from(x1.saturating_sub(x0)).ok()?;
    let h = usize::try_from(y1.saturating_sub(y0)).ok()?;
    if w < 5 || h < 5 {
        return None;
    }

    // Step 1: separable/direct 3x3 binomial Gaussian [1,2,1; 2,4,2; 1,2,1] / 16
    let mut smooth = vec![0.0_f32; w.checked_mul(h)?];
    for ly in 1..(h.saturating_sub(1)) {
        let gy = y0.saturating_add(u32::try_from(ly).ok()?);
        for lx in 1..(w.saturating_sub(1)) {
            let gx = x0.saturating_add(u32::try_from(lx).ok()?);
            let p00 = i32::from(frame.pixel(gx - 1, gy - 1)?);
            let p10 = i32::from(frame.pixel(gx, gy - 1)?);
            let p20 = i32::from(frame.pixel(gx + 1, gy - 1)?);
            let p01 = i32::from(frame.pixel(gx - 1, gy)?);
            let p11 = i32::from(frame.pixel(gx, gy)?);
            let p21 = i32::from(frame.pixel(gx + 1, gy)?);
            let p02 = i32::from(frame.pixel(gx - 1, gy + 1)?);
            let p12 = i32::from(frame.pixel(gx, gy + 1)?);
            let p22 = i32::from(frame.pixel(gx + 1, gy + 1)?);

            let acc = p00 + 2 * p10 + p20 + 2 * p01 + 4 * p11 + 2 * p21 + p02 + 2 * p12 + p22;
            let idx = ly.checked_mul(w)?.checked_add(lx)?;
            if let Some(slot) = smooth.get_mut(idx) {
                #[allow(clippy::cast_precision_loss)]
                {
                    *slot = (acc as f32) * (1.0 / 16.0);
                }
            }
        }
    }

    // Step 2: 3x3 Sobel Gx^2 + Gy^2 mean over interior pixels
    let at = |x: usize, y: usize| -> Option<f64> {
        let idx = y.checked_mul(w)?.checked_add(x)?;
        smooth.get(idx).map(|&v| f64::from(v))
    };

    let mut sum_sq = 0.0_f64;
    let mut count = 0u64;
    for ly in 2..(h.saturating_sub(2)) {
        for lx in 2..(w.saturating_sub(2)) {
            let a = at(lx - 1, ly - 1)?;
            let b = at(lx, ly - 1)?;
            let c = at(lx + 1, ly - 1)?;
            let d = at(lx - 1, ly)?;
            let f = at(lx + 1, ly)?;
            let g = at(lx - 1, ly + 1)?;
            let hh = at(lx, ly + 1)?;
            let i = at(lx + 1, ly + 1)?;

            let sx = (c + 2.0 * f + i) - (a + 2.0 * d + g);
            let sy = (g + 2.0 * hh + i) - (a + 2.0 * b + c);
            sum_sq += sx * sx + sy * sy;
            count = count.saturating_add(1);
        }
    }

    if count == 0 {
        return None;
    }
    #[allow(clippy::cast_precision_loss)]
    Some(sum_sq / (count as f64))
}

fn move_with_backlash_comp<A: StepFocusAxis + ?Sized>(
    axis: &mut A,
    target_step: i64,
) -> Result<(), AutofocusError> {
    let (min_s, max_s) = axis.soft_limits_steps();
    if target_step < min_s || target_step > max_s {
        return Err(AutofocusError::AxisOutOfBounds {
            requested: target_step,
            min: min_s,
            max: max_s,
        });
    }
    let margin = axis.backlash_margin_steps().max(0);
    if margin > 0 {
        let approach = target_step.saturating_sub(margin).max(min_s);
        if approach != target_step {
            axis.move_to_step_and_settle(approach).map_err(AutofocusError::Motion)?;
        }
    }
    axis.move_to_step_and_settle(target_step).map_err(AutofocusError::Motion)
}

/// Sweep `z_start..=z_end` in `step` increments, scoring one averaged frame per stop.
///
/// The eight parameters are the sweep's full context (camera, axis, cancel, range,
/// step, config, clock); grouping them would hide the call sites' intent, so the
/// `too_many_arguments` lint is allowed here rather than the signature refactored.
#[allow(clippy::too_many_arguments)]
fn sweep_steps<C, A, F>(
    camera: &mut C,
    axis: &mut A,
    cancel: &CancelToken,
    z_start: i64,
    z_end: i64,
    step: i64,
    cfg: &AutofocusConfig,
    now_fn: &mut F,
) -> Result<Vec<(i64, f64)>, AutofocusError>
where
    C: PixelCamera + ?Sized,
    A: StepFocusAxis + ?Sized,
    F: FnMut() -> TimePoint,
{
    move_with_backlash_comp(axis, z_start)?;

    let mut samples = Vec::new();
    let mut z = z_start;
    let mut first = true;

    loop {
        if cancel.is_cancelled() {
            axis.stop_now();
            return Err(AutofocusError::Cancelled);
        }
        if !first {
            axis.move_to_step_and_settle(z).map_err(AutofocusError::Motion)?;
        }
        first = false;

        let mut score_sum = 0.0;
        for f_idx in 0..cfg.frames_to_average {
            let discard = if f_idx == 0 { cfg.discard_stale_frames } else { 0 };
            let frame =
                camera.grab_fresh_frame(discard, now_fn()).map_err(AutofocusError::Camera)?;
            let hist = analyze_histogram(&frame, cfg.roi)
                .ok_or(AutofocusError::InvalidConfig("ROI outside frame"))?;
            if hist.mean < cfg.min_mean_intensity || hist.mean > cfg.max_mean_intensity {
                return Err(AutofocusError::PoorImageQuality { mean_intensity: hist.mean });
            }
            let score = tenengrad_score(&frame, cfg.roi)
                .ok_or(AutofocusError::InvalidConfig("ROI too small for Tenengrad"))?;
            score_sum += score;
        }

        #[allow(clippy::cast_precision_loss)]
        samples.push((z, score_sum / (cfg.frames_to_average as f64)));

        if z >= z_end {
            break;
        }
        z = z.saturating_add(step).min(z_end);
    }

    Ok(samples)
}

fn parabolic_substep(samples: &[(i64, f64)], peak_idx: usize) -> (f64, f64) {
    let Some(&(z_best, s_best)) = samples.get(peak_idx) else {
        return (0.0, 0.0);
    };
    #[allow(clippy::cast_precision_loss)]
    let z_best_f = z_best as f64;
    if peak_idx == 0 {
        return (z_best_f, s_best);
    }
    let (Some(&(z_prev, s_prev)), Some(&(z_next, s_next))) =
        (samples.get(peak_idx.saturating_sub(1)), samples.get(peak_idx.saturating_add(1)))
    else {
        return (z_best_f, s_best);
    };

    let denom = s_prev - 2.0 * s_best + s_next;
    if denom < -1e-9 {
        #[allow(clippy::cast_precision_loss)]
        let step = ((z_next - z_prev) as f64) * 0.5;
        let offset = (0.5 * (s_prev - s_next) / denom).clamp(-0.5, 0.5);
        return (z_best_f + offset * step, s_best);
    }
    (z_best_f, s_best)
}

/// Run coarse-to-fine autofocus, land on the peak with backlash compensation, and validate
/// peak contrast.
///
/// # Errors
/// [`AutofocusError`] on cancellation, out-of-bounds configuration, hardware error, poor
/// lighting, or flat focus curve.
pub fn run_autofocus<C, A, F>(
    camera: &mut C,
    axis: &mut A,
    cancel: &CancelToken,
    cfg: &AutofocusConfig,
    mut now_fn: F,
) -> Result<FocusResult, AutofocusError>
where
    C: PixelCamera + ?Sized,
    A: StepFocusAxis + ?Sized,
    F: FnMut() -> TimePoint,
{
    if cfg.z_min_steps >= cfg.z_max_steps
        || cfg.coarse_step <= 0
        || cfg.fine_step <= 0
        || cfg.fine_step > cfg.coarse_step
        || cfg.frames_to_average == 0
    {
        return Err(AutofocusError::InvalidConfig("invalid autofocus step or range config"));
    }

    let (min_lim, max_lim) = axis.soft_limits_steps();
    if cfg.z_min_steps < min_lim {
        return Err(AutofocusError::AxisOutOfBounds {
            requested: cfg.z_min_steps,
            min: min_lim,
            max: max_lim,
        });
    }
    if cfg.z_max_steps > max_lim {
        return Err(AutofocusError::AxisOutOfBounds {
            requested: cfg.z_max_steps,
            min: min_lim,
            max: max_lim,
        });
    }

    let coarse = sweep_steps(
        camera,
        axis,
        cancel,
        cfg.z_min_steps,
        cfg.z_max_steps,
        cfg.coarse_step,
        cfg,
        &mut now_fn,
    )?;

    let (coarse_idx, &(coarse_z, max_coarse)) = coarse
        .iter()
        .enumerate()
        .max_by(|(_, a), (_, b)| a.1.total_cmp(&b.1))
        .ok_or(AutofocusError::InvalidConfig("coarse sweep produced no samples"))?;

    let min_coarse = coarse.iter().map(|s| s.1).fold(f64::INFINITY, f64::min);
    let contrast_ratio = if min_coarse > 1e-6 { max_coarse / min_coarse } else { max_coarse };
    if contrast_ratio < cfg.min_contrast_ratio {
        return Err(AutofocusError::UnreliablePeak { contrast_ratio });
    }
    let _ = coarse_idx;

    let fine_min = coarse_z.saturating_sub(cfg.coarse_step).max(cfg.z_min_steps);
    let fine_max = coarse_z.saturating_add(cfg.coarse_step).min(cfg.z_max_steps);
    let fine =
        sweep_steps(camera, axis, cancel, fine_min, fine_max, cfg.fine_step, cfg, &mut now_fn)?;

    let (fine_idx, _) = fine
        .iter()
        .enumerate()
        .max_by(|(_, a), (_, b)| a.1.total_cmp(&b.1))
        .ok_or(AutofocusError::InvalidConfig("fine sweep produced no samples"))?;

    let (best_sub, best_score) = parabolic_substep(&fine, fine_idx);
    #[allow(clippy::cast_possible_truncation)]
    let best_z_steps = (best_sub.round() as i64).clamp(cfg.z_min_steps, cfg.z_max_steps);

    move_with_backlash_comp(axis, best_z_steps)?;

    Ok(FocusResult {
        best_z_steps,
        best_z_substep: best_sub,
        best_score,
        contrast_ratio,
        samples_taken: coarse.len().saturating_add(fine.len()),
    })
}
