//! Nozzle Health Check — Yamaha auto-maintenance style.
//!
//! Tracks pickup success rate and recommends nozzle cleaning or replacement.

use serde::{Serialize, Deserialize};
use std::collections::HashMap;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NozzleHealth {
    pub nozzle_id: u32,
    pub total_picks: u64,
    pub failed_picks: u64,
    pub last_cleaned: Option<chrono::DateTime<chrono::Utc>>,
    pub status: NozzleStatus,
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
        self.status = if rate < 0.90 {
            NozzleStatus::NeedsReplacement
        } else if rate < 0.97 || self.total_picks > 50_000 {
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
            status: NozzleStatus::Good,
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
            h.update_status();
        }
    }

    pub fn needs_attention(&self) -> Vec<&NozzleHealth> {
        self.nozzles
            .values()
            .filter(|h| h.status != NozzleStatus::Good)
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_poor_nozzle() {
        let mut mon = NozzleHealthMonitor::new();
        for _ in 0..100 {
            mon.record_pick(1, true);
        }
        for _ in 0..20 {
            mon.record_pick(1, false);
        }
        assert_eq!(mon.nozzles[&1].status, NozzleStatus::NeedsCleaning);
    }
}
