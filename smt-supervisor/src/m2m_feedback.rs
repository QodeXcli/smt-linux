//! M2M Feedback — industrial closed-loop.
//!
//! Computes automatic printer correction from SPI offsets
//! and identifies defective placement heads from AOI defects.

use serde::{Serialize, Deserialize};
use std::collections::{HashMap, VecDeque};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SpiOffset {
    pub board_id: String,
    pub dx_mm: f64,
    pub dy_mm: f64,
    pub rotation_deg: f64,
    pub timestamp: chrono::DateTime<chrono::Utc>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AoiDefect {
    pub board_id: String,
    pub ref_des: String,
    pub defect_type: String,
    pub offset_mm: (f64, f64),
    pub head_id: Option<u32>,
    pub timestamp: chrono::DateTime<chrono::Utc>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PrinterCorrection {
    pub dx_mm: f64,
    pub dy_mm: f64,
    pub confidence: f64,
}

#[derive(Debug, Default)]
pub struct M2mFeedback {
    spi_offsets: VecDeque<SpiOffset>,
    aoi_defects: VecDeque<AoiDefect>,
    head_failures: HashMap<u32, u32>,
    max_history: usize,
}

impl M2mFeedback {
    pub fn new() -> Self {
        Self {
            spi_offsets: VecDeque::new(),
            aoi_defects: VecDeque::new(),
            head_failures: HashMap::new(),
            max_history: 200,
        }
    }

    pub fn record_spi_offset(&mut self, offset: SpiOffset) {
        self.spi_offsets.push_back(offset);
        if self.spi_offsets.len() > self.max_history {
            self.spi_offsets.pop_front();
        }
    }

    pub fn record_aoi_defect(&mut self, defect: AoiDefect) {
        if let Some(head) = defect.head_id {
            *self.head_failures.entry(head).or_insert(0) += 1;
        }
        self.aoi_defects.push_back(defect);
        if self.aoi_defects.len() > self.max_history {
            self.aoi_defects.pop_front();
        }
    }

    pub fn suggested_printer_correction(&self) -> Option<PrinterCorrection> {
        if self.spi_offsets.len() < 3 {
            return None;
        }
        let recent: Vec<_> = self.spi_offsets.iter().rev().take(10).collect();
        let n = recent.len() as f64;
        let dx: f64 = recent.iter().map(|o| o.dx_mm).sum::<f64>() / n;
        let dy: f64 = recent.iter().map(|o| o.dy_mm).sum::<f64>() / n;
        let variance: f64 = recent.iter().map(|o| (o.dx_mm - dx).powi(2) + (o.dy_mm - dy).powi(2)).sum::<f64>() / n;
        let confidence = (1.0 / (1.0 + variance)).min(1.0);
        if confidence < 0.5 {
            return None;
        }
        Some(PrinterCorrection { dx_mm: -dx, dy_mm: -dy, confidence })
    }

    pub fn defective_heads(&self, threshold: u32) -> Vec<(u32, u32)> {
        self.head_failures.iter().filter(|(_, &c)| c >= threshold).map(|(&h, &c)| (h, c)).collect()
    }

    pub fn defects_for_ref(&self, ref_des: &str) -> Vec<&AoiDefect> {
        self.aoi_defects.iter().filter(|d| d.ref_des == ref_des).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn computes_correction_with_confidence() {
        let mut fb = M2mFeedback::new();
        for i in 0..5 {
            fb.record_spi_offset(SpiOffset {
                board_id: format!("B{i}"),
                dx_mm: 0.1,
                dy_mm: -0.05,
                rotation_deg: 0.0,
                timestamp: chrono::Utc::now(),
            });
        }
        let corr = fb.suggested_printer_correction().unwrap();
        assert!(corr.confidence > 0.5);
        assert!((corr.dx_mm - (-0.1)).abs() < 1e-6);
    }

    #[test]
    fn identifies_defective_head() {
        let mut fb = M2mFeedback::new();
        for _ in 0..5 {
            fb.record_aoi_defect(AoiDefect {
                board_id: "B1".into(),
                ref_des: "R1".into(),
                defect_type: "shift".into(),
                offset_mm: (0.2, 0.1),
                head_id: Some(3),
                timestamp: chrono::Utc::now(),
            });
        }
        let bad = fb.defective_heads(3);
        assert_eq!(bad.len(), 1);
        assert_eq!(bad[0].0, 3);
    }
}
