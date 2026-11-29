//! Histogram-based anti-clipping auto-exposure for monochrome SMT cameras.
//!
//! Mean-brightness auto-exposure fails on SMD parts: dark IC bodies pull the mean down
//! until metallic leads and fiducials clip at 255, destroying Sobel gradients before
//! autofocus even runs. This controller tracks the 98th percentile (`p98`) and pixel
//! saturation ratio (`>= 252`), holding highlights near `target_p98` without clipping and
//! only raising gain once exposure hits `max_exposure_us`.

use crate::camera::CameraError;
use crate::frame::{CancelToken, GrayFrame, PixelCamera, Roi};
use smt_contract::time::TimePoint;

/// Configuration for [`run_auto_exposure`].
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AutoExposureConfig {
    /// Minimum allowed exposure time, microseconds.
    pub min_exposure_us: f64,
    /// Maximum allowed exposure time, microseconds.
    pub max_exposure_us: f64,
    /// Starting exposure time, microseconds.
    pub initial_exposure_us: f64,
    /// Baseline gain, dB (kept minimal for low noise).
    pub base_gain_db: f64,
    /// Maximum gain used only if exposure saturates at `max_exposure_us`, dB.
    pub max_auto_gain_db: f64,
    /// Target 98th-percentile intensity (0..255). Recommended: `205.0`.
    pub target_p98: f64,
    /// Minimum median intensity so dark scenes do not converge on pure noise.
    pub min_median: f64,
    /// Convergence band around `target_p98`. Recommended: `10.0`.
    pub tolerance: f64,
    /// Maximum fraction of saturated pixels (`>= 252`). Recommended: `0.015`.
    pub max_clipped_ratio: f64,
    /// Maximum adjustment iterations. Recommended: `8`.
    pub max_iterations: usize,
    /// Number of buffered frames to discard after each exposure change.
    pub discard_stale_frames: usize,
    /// Optional ROI restricting histogram evaluation to the nozzle/fiducial zone.
    pub roi: Option<Roi>,
}

impl Default for AutoExposureConfig {
    fn default() -> Self {
        Self {
            min_exposure_us: 30.0,
            max_exposure_us: 50_000.0,
            initial_exposure_us: 3_000.0,
            base_gain_db: 0.0,
            max_auto_gain_db: 12.0,
            target_p98: 205.0,
            min_median: 20.0,
            tolerance: 10.0,
            max_clipped_ratio: 0.015,
            max_iterations: 8,
            discard_stale_frames: 2,
            roi: None,
        }
    }
}

/// Histogram statistics computed on one [`GrayFrame`].
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct HistogramStats {
    /// 50th percentile (median) intensity.
    pub p50: f64,
    /// 98th percentile (highlight) intensity.
    pub p98: f64,
    /// Mean intensity across the evaluated region.
    pub mean: f64,
    /// Fraction of pixels at or above `252`.
    pub clipped_ratio: f64,
}

/// Converged exposure and gain parameters.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AutoExposureResult {
    /// Final manual exposure time, microseconds.
    pub exposure_us: f64,
    /// Final manual gain, dB.
    pub gain_db: f64,
    /// Histogram statistics measured on the final frame.
    pub stats: HistogramStats,
    /// Number of iterations executed.
    pub iterations: usize,
}

/// Why auto-exposure failed.
#[derive(Debug, Clone, PartialEq)]
pub enum AutoExposureError {
    /// Cancelled via [`CancelToken`].
    Cancelled,
    /// Invalid configuration parameters.
    InvalidConfig(&'static str),
    /// Camera hardware/SDK error.
    Camera(CameraError),
    /// Scene remained too dark or heavily clipped after all iterations.
    NotConverged(HistogramStats),
}

/// Compute 256-bin histogram statistics inside `roi` without slice indexing.
#[must_use]
pub fn analyze_histogram(frame: &GrayFrame, roi: Option<Roi>) -> Option<HistogramStats> {
    let (x0, y0, x1, y1) = frame.clip_roi(roi)?;
    let mut bins = [0u64; 256];
    let mut total = 0u64;
    let mut sum = 0u64;

    for y in y0..y1 {
        for x in x0..x1 {
            if let Some(px) = frame.pixel(x, y) {
                if let Some(slot) = bins.get_mut(usize::from(px)) {
                    *slot = slot.saturating_add(1);
                }
                sum = sum.saturating_add(u64::from(px));
                total = total.saturating_add(1);
            }
        }
    }
    if total == 0 {
        return None;
    }

    let p50_target = total / 2;
    #[allow(clippy::cast_precision_loss, clippy::cast_possible_truncation, clippy::cast_sign_loss)]
    let p98_target = ((total as f64) * 0.98) as u64;

    let mut cumulative = 0u64;
    let mut p50 = 0.0;
    let mut p98 = 255.0;
    let mut got_p50 = false;
    let mut got_p98 = false;
    let mut clipped = 0u64;

    for (val, &count) in bins.iter().enumerate() {
        cumulative = cumulative.saturating_add(count);
        if !got_p50 && cumulative >= p50_target {
            #[allow(clippy::cast_precision_loss)]
            {
                p50 = val as f64;
            }
            got_p50 = true;
        }
        if !got_p98 && cumulative >= p98_target {
            #[allow(clippy::cast_precision_loss)]
            {
                p98 = val as f64;
            }
            got_p98 = true;
        }
        if val >= 252 {
            clipped = clipped.saturating_add(count);
        }
    }

    #[allow(clippy::cast_precision_loss)]
    Some(HistogramStats {
        p50,
        p98,
        mean: (sum as f64) / (total as f64),
        clipped_ratio: (clipped as f64) / (total as f64),
    })
}

/// Converge camera exposure and gain prior to autofocus or calibration.
///
/// # Errors
/// Returns [`AutoExposureError`] on cancellation, invalid config, camera failure, or if
/// the scene cannot be brought out of extreme darkness/saturation.
pub fn run_auto_exposure<C, F>(
    camera: &mut C,
    cancel: &CancelToken,
    cfg: &AutoExposureConfig,
    mut now_fn: F,
) -> Result<AutoExposureResult, AutoExposureError>
where
    C: PixelCamera + ?Sized,
    F: FnMut() -> TimePoint,
{
    if !cfg.min_exposure_us.is_finite()
        || !cfg.max_exposure_us.is_finite()
        || cfg.min_exposure_us <= 0.0
        || cfg.min_exposure_us >= cfg.max_exposure_us
        || cfg.max_iterations == 0
    {
        return Err(AutoExposureError::InvalidConfig("invalid exposure bounds or iteration count"));
    }

    let mut exposure = cfg.initial_exposure_us.clamp(cfg.min_exposure_us, cfg.max_exposure_us);
    let mut gain = cfg.base_gain_db.max(0.0);
    let mut last_stats = HistogramStats { p50: 0.0, p98: 0.0, mean: 0.0, clipped_ratio: 1.0 };

    for iter in 1..=cfg.max_iterations {
        if cancel.is_cancelled() {
            return Err(AutoExposureError::Cancelled);
        }

        camera.set_exposure_us(exposure).map_err(AutoExposureError::Camera)?;
        camera.set_gain_db(gain).map_err(AutoExposureError::Camera)?;

        let frame = camera
            .grab_fresh_frame(cfg.discard_stale_frames, now_fn())
            .map_err(AutoExposureError::Camera)?;
        let stats = analyze_histogram(&frame, cfg.roi)
            .ok_or(AutoExposureError::InvalidConfig("ROI is empty or outside frame"))?;
        last_stats = stats;

        let highlight_ok = (stats.p98 - cfg.target_p98).abs() <= cfg.tolerance;
        let clip_ok = stats.clipped_ratio <= cfg.max_clipped_ratio;
        let median_ok = stats.p50 >= cfg.min_median;

        if highlight_ok && clip_ok && median_ok {
            return Ok(AutoExposureResult {
                exposure_us: exposure,
                gain_db: gain,
                stats,
                iterations: iter,
            });
        }

        if stats.clipped_ratio > cfg.max_clipped_ratio {
            let next_exp = (exposure * 0.45).max(cfg.min_exposure_us);
            if (next_exp - exposure).abs() < 1.0 && gain > 0.0 {
                gain = (gain - 3.0).max(0.0);
            } else {
                exposure = next_exp;
            }
            continue;
        }

        let eff_p98 = stats.p98.max(2.0);
        let ratio = (cfg.target_p98 / eff_p98).powf(0.80);
        let next_exp = (exposure * ratio).clamp(cfg.min_exposure_us, cfg.max_exposure_us);

        if (next_exp - cfg.max_exposure_us).abs() < 1.0
            && stats.p98 < (cfg.target_p98 - cfg.tolerance)
            && gain < cfg.max_auto_gain_db
        {
            let boost_db = (20.0 * (cfg.target_p98 / eff_p98).log10() * 0.75).max(1.0);
            gain = (gain + boost_db).min(cfg.max_auto_gain_db);
        }

        if (next_exp - exposure).abs() < 1.0
            && ((gain - cfg.max_auto_gain_db).abs() < 0.1 || stats.p98 >= cfg.target_p98)
        {
            exposure = next_exp;
            break;
        }
        exposure = next_exp;
    }

    if last_stats.p98 < 25.0 || last_stats.clipped_ratio > 0.15 {
        return Err(AutoExposureError::NotConverged(last_stats));
    }

    Ok(AutoExposureResult {
        exposure_us: exposure,
        gain_db: gain,
        stats: last_stats,
        iterations: cfg.max_iterations,
    })
}
