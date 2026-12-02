//! M2M Feedback — Yamaha M2M Collaboration style.
//!
//! Closed-loop correction from SPI to printer and from AOI to mounter.

use serde::{Serialize, Deserialize};
use std::collections::VecDeque;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SpiOffset {
    pub board_id: String,
    pub dx_mm: f64,
    pub dy_mm: f64,
    pub rotation_deg: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AoiDefect {
    pub board_id: String,
    pub ref_des: String,
    pub defect_type: String,
    pub offset_mm: (f64, f64),
}

#[derive(Debug, Default)]
pub struct M2mFeedback {
    spi_offsets: VecDeque<SpiOffset>,
    aoi_defects: VecDeque<AoiDefect>,
    max_history: usize,
}

impl M2mFeedback {
    pub fn new() -> Self {
        Self {
            spi_offsets: VecDeque::new(),
            aoi_defects: VecDeque::new(),
            max_history: 100,
        }
    }

    pub fn record_spi_offset(&mut self, offset: SpiOffset) {
        self.spi_offsets.push_back(offset);
        if self.spi_offsets.len() > self.max_history {
            self.spi_offsets.pop_front();
        }
    }

    pub fn average_spi_offset(&self) -> Option<(f64, f64)> {
        if self.spi_offsets.is_empty() {
            return None;
        }
        let n = self.spi_offsets.len() as f64;
        let sum_x: f64 = self.spi_offsets.iter().map(|o| o.dx_mm).sum();
        let sum_y: f64 = self.spi_offsets.iter().map(|o| o.dy_mm).sum();
        Some((sum_x / n, sum_y / n))
    }

    pub fn record_aoi_defect(&mut self, defect: AoiDefect) {
        self.aoi_defects.push_back(defect);
        if self.aoi_defects.len() > self.max_history {
            self.aoi_defects.pop_front();
        }
    }

    pub fn defects_for_ref(&self, ref_des: &str) -> Vec<&AoiDefect> {
        self.aoi_defects.iter().filter(|d| d.ref_des == ref_des).collect()
    }

    pub fn suggested_printer_correction(&self) -> Option<(f64, f64)> {
        self.average_spi_offset().map(|(dx, dy)| (-dx, -dy))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn computes_average_offset() {
        let mut fb = M2mFeedback::new();
        fb.record_spi_offset(SpiOffset { board_id: "B1".into(), dx_mm: 0.1, dy_mm: -0.05, rotation_deg: 0.0 });
        fb.record_spi_offset(SpiOffset { board_id: "B2".into(), dx_mm: 0.3, dy_mm: -0.15, rotation_deg: 0.0 });
        let avg = fb.average_spi_offset().unwrap();
        assert!((avg.0 - 0.2).abs() < 1e-6);
        assert!((avg.1 - (-0.1)).abs() < 1e-6);
    }
}
