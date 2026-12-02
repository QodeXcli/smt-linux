//! Structured Feeder Setup — full enterprise feeder definition.
//!
//! Upgrades the previous partial feeder handling. Each feeder now carries:
//! - part and package
//! - tape pitch
//! - assigned nozzle
//! - vision model (optional)
//! - enable / disable
//! - pick coordinates

use serde::{Deserialize, Serialize};

/// Full feeder setup for one slot.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FeederSetup {
    /// 1-based feeder slot number.
    pub feeder_id: u32,
    /// Part loaded in this feeder.
    pub part_id: String,
    /// Package / footprint.
    pub package: String,
    /// Tape pitch in mm.
    pub pitch_mm: f64,
    /// Assigned nozzle ID (must respect reachability).
    pub nozzle_id: u32,
    /// Optional vision model name for this part.
    pub vision_model: Option<String>,
    /// Whether this feeder is enabled for production.
    pub enabled: bool,
    /// Pick X coordinate in machine mm.
    pub pick_x_mm: f64,
    /// Pick Y coordinate in machine mm.
    pub pick_y_mm: f64,
    /// Pick angle in degrees.
    pub pick_angle_deg: f64,
}

impl FeederSetup {
    /// Create a basic feeder setup.
    pub fn new(feeder_id: u32, part_id: &str, package: &str) -> Self {
        Self {
            feeder_id,
            part_id: part_id.into(),
            package: package.into(),
            pitch_mm: 4.0,
            nozzle_id: 1,
            vision_model: None,
            enabled: true,
            pick_x_mm: 0.0,
            pick_y_mm: 0.0,
            pick_angle_deg: 0.0,
        }
    }

    /// Assign a nozzle (caller must ensure reachability).
    pub fn with_nozzle(mut self, nozzle_id: u32) -> Self {
        self.nozzle_id = nozzle_id;
        self
    }

    /// Set vision model.
    pub fn with_vision(mut self, model: &str) -> Self {
        self.vision_model = Some(model.into());
        self
    }

    /// Set pick coordinates.
    pub fn with_pick(mut self, x: f64, y: f64, angle: f64) -> Self {
        self.pick_x_mm = x;
        self.pick_y_mm = y;
        self.pick_angle_deg = angle;
        self
    }
}

/// Collection of feeder setups for a job.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct FeederSetupTable {
    feeders: Vec<FeederSetup>,
}

impl FeederSetupTable {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn add(&mut self, setup: FeederSetup) {
        // Replace if same feeder_id exists.
        if let Some(pos) = self.feeders.iter().position(|f| f.feeder_id == setup.feeder_id) {
            self.feeders[pos] = setup;
        } else {
            self.feeders.push(setup);
        }
    }

    pub fn get(&self, feeder_id: u32) -> Option<&FeederSetup> {
        self.feeders.iter().find(|f| f.feeder_id == feeder_id)
    }

    pub fn enabled(&self) -> Vec<&FeederSetup> {
        self.feeders.iter().filter(|f| f.enabled).collect()
    }

    pub fn all(&self) -> &[FeederSetup] {
        &self.feeders
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn adds_and_retrieves() {
        let mut table = FeederSetupTable::new();
        table.add(FeederSetup::new(1, "R10K", "0402").with_nozzle(1));
        assert_eq!(table.get(1).unwrap().part_id, "R10K");
        assert_eq!(table.enabled().len(), 1);
    }

    #[test]
    fn replaces_same_feeder() {
        let mut table = FeederSetupTable::new();
        table.add(FeederSetup::new(1, "R10K", "0402"));
        table.add(FeederSetup::new(1, "R4K7", "0402"));
        assert_eq!(table.get(1).unwrap().part_id, "R4K7");
        assert_eq!(table.all().len(), 1);
    }
}
