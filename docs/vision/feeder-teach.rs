// High-level Feeder Teach sketch

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct FeederPickCalibration {
    pub nozzle_id: u8,
    pub feeder_id: u16,
    pub x_mm: f64,
    pub y_mm: f64,
    pub residual_px: f64,
    pub created_at: chrono::DateTime<chrono::Utc>,
}

pub struct FeederTeacher {
    // camera top, matcher, store, motion
}

impl FeederTeacher {
    pub async fn select(&self, nozzle: u8, feeder: u16) -> Result<(), String> {
        // move gantry so selected nozzle is above feeder approximate position
        Ok(())
    }

    pub async fn capture_and_show(&self) -> Result<ShapeMatchEvidence, String> {
        let image = self.capture_top().await?;
        let clarity = self.clarity.prove(&image)?;
        if !clarity.is_acceptable() {
            return Err("clarity failed".into());
        }
        // match pocket or component center
        let matches = self.matcher.find_center(&image)?;
        Ok(ShapeMatchEvidence::from_matches(matches, Some(clarity.id)))
    }

    pub async fn calibrate(&self, evidence: &ShapeMatchEvidence) -> Result<FeederPickCalibration, String> {
        // compute new x_mm, y_mm from matched center + current machine position
        Ok(FeederPickCalibration {
            nozzle_id: 1,
            feeder_id: 5,
            x_mm: 123.45,
            y_mm: 67.89,
            residual_px: evidence.residual.unwrap_or(0.0),
            created_at: chrono::Utc::now(),
        })
    }

    pub async fn test_pick(&self, calib: &FeederPickCalibration) -> Result<bool, String> {
        // perform pick at new coordinates and verify with vision
        Ok(true)
    }

    pub async fn save(&self, calib: FeederPickCalibration) -> Result<(), String> {
        // persist to ModelStore or feeder config
        Ok(())
    }
}
