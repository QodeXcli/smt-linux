use serde::{Deserialize, Serialize};
use chrono::{DateTime, Utc};
use std::collections::HashMap;
use std::path::PathBuf;

/// کالیبراسیون یک فیدر برای یک نازل خاص
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FeederCalibration {
    pub feeder_id: u32,
    pub nozzle_id: u32,
    /// مختصات پیک کالیبره‌شده (mm)
    pub pick_x_mm: f64,
    pub pick_y_mm: f64,
    pub pick_z_mm: f64,
    pub rotation_deg: f64,
    /// امتیاز تطبیق در زمان کالیبراسیون
    pub last_score: Option<f32>,
    pub calibrated_at: DateTime<Utc>,
    pub residual_px: Option<f32>,
}

#[derive(Debug, Clone)]
pub struct FeederCalibStore {
    root: PathBuf,
    cache: HashMap<(u32, u32), FeederCalibration>,
}

impl FeederCalibStore {
    pub fn new(root: impl Into<PathBuf>) -> Self {
        Self {
            root: root.into(),
            cache: HashMap::new(),
        }
    }

    pub fn save(&mut self, calib: FeederCalibration) -> Result<(), std::io::Error> {
        let key = (calib.feeder_id, calib.nozzle_id);
        let path = self.root.join(format!("feeder_{}_nozzle_{}.json", calib.feeder_id, calib.nozzle_id));
        std::fs::create_dir_all(&self.root)?;
        let json = serde_json::to_string_pretty(&calib)?;
        std::fs::write(path, json)?;
        self.cache.insert(key, calib);
        Ok(())
    }

    pub fn load(&mut self, feeder_id: u32, nozzle_id: u32) -> Option<FeederCalibration> {
        let key = (feeder_id, nozzle_id);
        if let Some(c) = self.cache.get(&key) {
            return Some(c.clone());
        }
        let path = self.root.join(format!("feeder_{}_nozzle_{}.json", feeder_id, nozzle_id));
        if let Ok(content) = std::fs::read_to_string(path) {
            if let Ok(calib) = serde_json::from_str::<FeederCalibration>(&content) {
                self.cache.insert(key, calib.clone());
                return Some(calib);
            }
        }
        None
    }

    pub fn list_for_feeder(&self, feeder_id: u32) -> Vec<FeederCalibration> {
        self.cache
            .values()
            .filter(|c| c.feeder_id == feeder_id)
            .cloned()
            .collect()
    }
}
