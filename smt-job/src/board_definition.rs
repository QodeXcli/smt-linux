//! Structured Board Definition
//!
//! Upgrades the previously limited/raw board handling into a clear enterprise model:
//! size, origin, fiducials, and panel relationship.

use serde::{Serialize, Deserialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Fiducial {
    pub id: String,
    pub x_mm: f64,
    pub y_mm: f64,
    pub diameter_mm: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BoardDefinition {
    pub width_mm: f64,
    pub height_mm: f64,
    pub origin_x_mm: f64,
    pub origin_y_mm: f64,
    pub fiducials: Vec<Fiducial>,
    pub panel_id: Option<String>,
}

impl BoardDefinition {
    pub fn new(width_mm: f64, height_mm: f64) -> Self {
        Self {
            width_mm,
            height_mm,
            origin_x_mm: 0.0,
            origin_y_mm: 0.0,
            fiducials: Vec::new(),
            panel_id: None,
        }
    }

    pub fn add_fiducial(&mut self, id: &str, x: f64, y: f64, diameter: f64) {
        self.fiducials.push(Fiducial {
            id: id.to_string(),
            x_mm: x,
            y_mm: y,
            diameter_mm: diameter,
        });
    }

    pub fn is_valid(&self) -> bool {
        self.width_mm > 0.0 && self.height_mm > 0.0 && self.fiducials.len() >= 2
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn requires_size_and_fiducials() {
        let mut b = BoardDefinition::new(100.0, 80.0);
        assert!(!b.is_valid());
        b.add_fiducial("F1", 5.0, 5.0, 1.0);
        b.add_fiducial("F2", 95.0, 75.0, 1.0);
        assert!(b.is_valid());
    }
}
