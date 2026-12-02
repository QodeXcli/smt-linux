//! Nozzle Health Check — industrial level.
//!
//! Adaptive thresholds based on history, cleaning cycle tracking, and wear estimation.

use serde::{Serialize, Deserialize};
use std::collections::HashMap;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NozzleHealth {
    pub nozzle_id: u32,
    pub total_picks: u64,
    pub failed_picks: u64,
    pub last_cleaned: Option<chrono::DateTime<chrono::Utc>>,
    pub cleaning_count: u32,
    pub status: NozzleStatus,
    pub wear_estimate: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum NozzleStatus {
    Good,
    NeedsCleaning,
    NeedsReplacement,
}

impl NozzleHealth {
    pub fn success_rate(&self) -> f64 {
        if self.total_picks == 0 {
            return 1.0;
        }
        (self.total_picks - self.failed_picks) as f64 / self.total_picks as f64
    }

    pub fn update_status(&mut self) {
        let rate = self.success_rate();
        let base_clean_threshold = 0.97 - (self.cleaning_count as f64 * 0.005).min(0.05);
        let base_replace_threshold = 0.90 - (self.cleaning_count as f64 * 0.01).min(0.10);

        self.wear_estimate = (self.total_picks as f64 / 100_000.0).min(1.0) + (1.0 - rate) * 0.5;

        self.status = if rate < base_replace_threshold || self.wear_estimate > 0.9 {
            NozzleStatus::NeedsReplacement
        } else if rate < base_clean_threshold || self.total_picks > 50_000 {
            NozzleStatus::NeedsCleaning
        } else {
            NozzleStatus::Good
        };
    }
}

#[derive(Debug, Default)]
pub struct NozzleHealthMonitor {
    nozzles: HashMap<u32, NozzleHealth>,
}

impl NozzleHealthMonitor {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn record_pick(&mut self, nozzle_id: u32, success: bool) {
        let health = self.nozzles.entry(nozzle_id).or_insert(NozzleHealth {
            nozzle_id,
            total_picks: 0,
            failed_picks: 0,
            last_cleaned: None,
            cleaning_count: 0,
            status: NozzleStatus::Good,
            wear_estimate: 0.0,
        });
        health.total_picks += 1;
        if !success {
            health.failed_picks += 1;
        }
        health.update_status();
    }

    pub fn mark_cleaned(&mut self, nozzle_id: u32) {
        if let Some(h) = self.nozzles.get_mut(&nozzle_id) {
            h.last_cleaned = Some(chrono::Utc::now());
            h.failed_picks = 0;
            h.cleaning_count += 1;
            h.update_status();
        }
    }

    pub fn needs_attention(&self) -> Vec<&NozzleHealth> {
        self.nozzles.values().filter(|h| h.status != NozzleStatus::Good).collect()
    }

    pub fn high_wear(&self, threshold: f64) -> Vec<&NozzleHealth> {
        self.nozzles.values().filter(|h| h.wear_estimate >= threshold).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn adaptive_threshold_after_cleaning() {
        let mut mon = NozzleHealthMonitor::new();
        for _ in 0..100 {
            mon.record_pick(1, true);
        }
        for _ in 0..5 {
            mon.record_pick(1, false);
        }
        mon.mark_cleaned(1);
        assert_eq!(mon.nozzles[&1].cleaning_count, 1);
    }
}
