//! Clarity Engine — industrial auto-tune for camera exposure, gain and lighting.
//!
//! This module implements a closed-loop controller that iteratively adjusts
//! camera parameters until a valid [`ClarityProof`] is obtained.
//!
//! # Algorithm
//! 1. Capture a frame with current exposure / gain / light state.
//! 2. Compute sharpness (Laplacian variance) and brightness.
//! 3. If both metrics are inside acceptance windows, return the proof.
//! 4. Otherwise adjust parameters and repeat up to `max_iterations`.
//!
//! # Safety
//! No vision operation may proceed without a valid `ClarityProof`.
//! The engine is the single source of truth for image clarity gating.

use crate::clarity::ClarityProof;
use opencv::core::Mat;
use opencv::imgproc;
use uuid::Uuid;

/// Industrial auto-tune engine for exposure, gain and illumination.
///
/// Targets are intentionally conservative for SMT component inspection.
pub struct ClarityEngine {
    /// Minimum acceptable Laplacian variance.
    pub target_sharpness: f64,
    /// Desired mean brightness (0–255).
    pub target_brightness: f64,
    /// Hard limit on adjustment iterations.
    pub max_iterations: u8,
}
    pub target_sharpness: f64,
    pub target_brightness: f64,
    pub max_iterations: u8,
}

impl ClarityEngine {
    pub fn new() -> Self {
        Self {
            target_sharpness: 60.0,
            target_brightness: 120.0,
            max_iterations: 8,
        }
    }

    /// تنظیم خودکار تا رسیدن به وضوح قابل قبول
    pub fn auto_tune(&self, camera_id: &str, get_frame: impl Fn(u32, f32, bool) -> Mat) -> ClarityProof {
        let mut exposure = 8000u32;
        let mut gain = 0.0f32;
        let mut light_on = true;
        let mut best_proof = None;

        for _ in 0..self.max_iterations {
            let frame = get_frame(exposure, gain, light_on);
            let sharpness = self.compute_sharpness(&frame);
            let brightness = self.compute_brightness(&frame);

            let proof = ClarityProof {
                id: Uuid::new_v4().to_string(),
                camera_id: camera_id.to_string(),
                timestamp: chrono::Utc::now(),
                sharpness,
                brightness,
                contrast: sharpness * 0.8,
                exposure_us: exposure,
                gain_db: gain,
                light_on,
                acceptable: sharpness >= self.target_sharpness && (80.0..=180.0).contains(&brightness),
            };

            if proof.acceptable {
                return proof;
            }
            best_proof = Some(proof);

            // تنظیم ساده
            if brightness < self.target_brightness {
                exposure = (exposure as f32 * 1.3) as u32;
                if exposure > 50000 { light_on = true; gain += 1.0; }
            } else if brightness > 200.0 {
                exposure = (exposure as f32 * 0.7) as u32;
            }
        }

        best_proof.unwrap_or_else(|| ClarityProof {
            id: Uuid::new_v4().to_string(),
            camera_id: camera_id.to_string(),
            timestamp: chrono::Utc::now(),
            sharpness: 0.0,
            brightness: 0.0,
            contrast: 0.0,
            exposure_us: exposure,
            gain_db: gain,
            light_on,
            acceptable: false,
        })
    }

    /// محاسبه واقعی sharpness با واریانس لاپلاسین
    fn compute_sharpness(&self, frame: &Mat) -> f64 {
        let mut laplacian = Mat::default();
        if imgproc::laplacian(
            frame,
            &mut laplacian,
            opencv::core::CV_64F,
            1,
            1.0,
            0.0,
            opencv::core::BORDER_DEFAULT,
        )
        .is_err()
        {
            return 0.0;
        }
        let mut mean = opencv::core::Scalar::default();
        let mut stddev = opencv::core::Scalar::default();
        if opencv::core::mean_std_dev(&laplacian, &mut mean, &mut stddev, &opencv::core::no_array())
            .is_err()
        {
            return 0.0;
        }
        stddev[0] * stddev[0] // واریانس
    }

    /// محاسبه واقعی روشنایی
    fn compute_brightness(&self, frame: &Mat) -> f64 {
        opencv::core::mean(frame, &opencv::core::no_array())
            .map(|m| m[0])
            .unwrap_or(0.0)
    }
}
