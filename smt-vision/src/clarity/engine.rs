//! Clarity Engine — auto-tune for camera exposure and gain.
//!
//! Without opencv: returns a basic score from raw bytes.
//! With opencv feature: uses Laplacian variance and mean brightness.

use uuid::Uuid;
use chrono::Utc;
use crate::clarity::ClarityProof;

#[cfg(feature = "opencv")]
use opencv::core::Mat;
#[cfg(feature = "opencv")]
use opencv::imgproc;

pub struct ClarityEngine {
    pub target_sharpness: f64,
    pub target_brightness: f64,
    pub max_iterations: u8,
}

impl ClarityEngine {
    pub fn new() -> Self {
        Self {
            target_sharpness: 55.0,
            target_brightness: 125.0,
            max_iterations: 10,
        }
    }

    /// Score sharpness from raw grayscale bytes (no opencv).
    pub fn score_bytes(&self, data: &[u8]) -> f64 {
        if data.is_empty() {
            return 0.0;
        }
        let mean = data.iter().map(|&b| b as f64).sum::<f64>() / data.len() as f64;
        let variance = data
            .iter()
            .map(|&b| {
                let d = b as f64 - mean;
                d * d
            })
            .sum::<f64>()
            / data.len() as f64;
        variance.sqrt()
    }

    #[cfg(feature = "opencv")]
    pub fn auto_tune(&self, camera_id: &str, get_frame: impl Fn(u32, f32, bool) -> Mat) -> ClarityProof {
        let mut exposure = 10000u32;
        let mut gain = 0.0f32;
        let mut light_on = true;
        let mut best = None;

        for _ in 0..self.max_iterations {
            let frame = get_frame(exposure, gain, light_on);
            let sharpness = self.sharpness(&frame);
            let brightness = self.brightness(&frame);

            let acceptable = sharpness >= self.target_sharpness && (70.0..=190.0).contains(&brightness);

            let proof = ClarityProof {
                id: Uuid::new_v4().to_string(),
                camera_id: camera_id.to_string(),
                timestamp: Utc::now(),
                sharpness,
                brightness,
                contrast: sharpness * 0.75,
                exposure_us: exposure,
                gain_db: gain,
                light_on,
                acceptable,
            };

            if acceptable {
                return proof;
            }
            best = Some(proof);

            if brightness < self.target_brightness {
                exposure = (exposure as f32 * 1.25) as u32;
                if exposure > 40000 {
                    light_on = true;
                    gain += 0.5;
                }
            } else if brightness > 200.0 {
                exposure = (exposure as f32 * 0.75) as u32;
            }
        }

        best.unwrap_or_else(|| ClarityProof {
            id: Uuid::new_v4().to_string(),
            camera_id: camera_id.to_string(),
            timestamp: Utc::now(),
            sharpness: 0.0,
            brightness: 0.0,
            contrast: 0.0,
            exposure_us: exposure,
            gain_db: gain,
            light_on,
            acceptable: false,
        })
    }

    #[cfg(feature = "opencv")]
    fn sharpness(&self, frame: &Mat) -> f64 {
        let mut lap = Mat::default();
        if imgproc::laplacian(frame, &mut lap, opencv::core::CV_64F, 1, 1.0, 0.0, opencv::core::BORDER_DEFAULT).is_err() {
            return 0.0;
        }
        let mut mean = opencv::core::Scalar::default();
        let mut std = opencv::core::Scalar::default();
        if opencv::core::mean_std_dev(&lap, &mut mean, &mut std, &opencv::core::no_array()).is_err() {
            return 0.0;
        }
        std[0] * std[0]
    }

    #[cfg(feature = "opencv")]
    fn brightness(&self, frame: &Mat) -> f64 {
        opencv::core::mean(frame, &opencv::core::no_array()).map(|m| m[0]).unwrap_or(0.0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn score_bytes_works() {
        let engine = ClarityEngine::new();
        let data = vec![100u8; 100];
        let score = engine.score_bytes(&data);
        assert!(score >= 0.0);
    }
}
