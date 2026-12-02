//! Feeder Teach — real measurements only.
//!
//! Simulated or fake coordinates are never returned or stored.

use serde::{Deserialize, Serialize};
use crate::feeder::{FeederCalibration, FeederCalibStore};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FeederTeachSession {
    pub session_id: String,
    pub feeder_id: u32,
    pub nozzle_id: u32,
    pub current_pick_mm: Option<(f64, f64, f64)>,
    pub last_match_score: Option<f32>,
    pub calibrated: bool,
}

pub struct FeederTeachApi {
    pub calib_store: FeederCalibStore,
}

impl FeederTeachApi {
    pub fn start_session(&mut self, feeder_id: u32, nozzle_id: u32) -> FeederTeachSession {
        let existing = self.calib_store.load(feeder_id, nozzle_id);
        let existing_ref = existing.as_ref();
        FeederTeachSession {
            session_id: uuid::Uuid::new_v4().to_string(),
            feeder_id,
            nozzle_id,
            current_pick_mm: existing_ref.map(|c| (c.pick_x_mm, c.pick_y_mm, c.pick_z_mm)),
            last_match_score: existing_ref.and_then(|c| c.last_score),
            calibrated: existing.is_some(),
        }
    }

    /// Save only real measured values with acceptable score.
    pub fn save_calibration(
        &mut self,
        feeder_id: u32,
        nozzle_id: u32,
        pick_x_mm: f64,
        pick_y_mm: f64,
        pick_z_mm: f64,
        score: Option<f32>,
    ) -> Result<FeederCalibration, std::io::Error> {
        let score = score.ok_or_else(|| {
            std::io::Error::new(std::io::ErrorKind::InvalidData, "Measured score required")
        })?;
        if score < 0.75 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "Score too low for reliable calibration",
            ));
        }
        let calib = FeederCalibration {
            feeder_id,
            nozzle_id,
            pick_x_mm,
            pick_y_mm,
            pick_z_mm,
            rotation_deg: 0.0,
            last_score: Some(score),
            calibrated_at: chrono::Utc::now(),
            residual_px: None,
        };
        self.calib_store.save(calib.clone())?;
        Ok(calib)
    }
}
