//! Production Dashboard — Yamaha Monitoring style.
//!
//! Tracks boards produced, cycle time, yield, and calculates OEE.

use serde::{Serialize, Deserialize};
use std::collections::VecDeque;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProductionMetrics {
    pub boards_started: u64,
    pub boards_completed: u64,
    pub boards_failed: u64,
    pub total_placements: u64,
    pub failed_placements: u64,
    pub uptime_seconds: f64,
    pub downtime_seconds: f64,
}

impl Default for ProductionMetrics {
    fn default() -> Self {
        Self {
            boards_started: 0,
            boards_completed: 0,
            boards_failed: 0,
            total_placements: 0,
            failed_placements: 0,
            uptime_seconds: 0.0,
            downtime_seconds: 0.0,
        }
    }
}

impl ProductionMetrics {
    pub fn yield_percent(&self) -> f64 {
        if self.boards_started == 0 {
            return 100.0;
        }
        (self.boards_completed as f64 / self.boards_started as f64) * 100.0
    }

    pub fn placement_yield_percent(&self) -> f64 {
        if self.total_placements == 0 {
            return 100.0;
        }
        let good = self.total_placements.saturating_sub(self.failed_placements);
        (good as f64 / self.total_placements as f64) * 100.0
    }

    pub fn availability(&self) -> f64 {
        let total = self.uptime_seconds + self.downtime_seconds;
        if total <= 0.0 {
            return 1.0;
        }
        self.uptime_seconds / total
    }

    pub fn oee(&self, ideal_cycle_time_s: f64) -> f64 {
        let availability = self.availability();
        let performance = if self.boards_completed == 0 || ideal_cycle_time_s <= 0.0 {
            1.0
        } else {
            let actual = self.uptime_seconds / self.boards_completed as f64;
            (ideal_cycle_time_s / actual).min(1.0)
        };
        let quality = self.yield_percent() / 100.0;
        availability * performance * quality
    }
}

#[derive(Debug)]
pub struct ProductionDashboard {
    pub metrics: ProductionMetrics,
    pub recent_cycles: VecDeque<f64>,
    pub max_history: usize,
}

impl ProductionDashboard {
    pub fn new() -> Self {
        Self {
            metrics: ProductionMetrics::default(),
            recent_cycles: VecDeque::new(),
            max_history: 100,
        }
    }

    pub fn record_board_complete(&mut self, cycle_time_s: f64, placements: u64, failed: u64) {
        self.metrics.boards_started += 1;
        self.metrics.boards_completed += 1;
        self.metrics.total_placements += placements;
        self.metrics.failed_placements += failed;
        self.metrics.uptime_seconds += cycle_time_s;

        self.recent_cycles.push_back(cycle_time_s);
        if self.recent_cycles.len() > self.max_history {
            self.recent_cycles.pop_front();
        }
    }

    pub fn record_board_failed(&mut self) {
        self.metrics.boards_started += 1;
        self.metrics.boards_failed += 1;
    }

    pub fn average_cycle_time(&self) -> f64 {
        if self.recent_cycles.is_empty() {
            return 0.0;
        }
        self.recent_cycles.iter().sum::<f64>() / self.recent_cycles.len() as f64
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn calculates_oee() {
        let mut dash = ProductionDashboard::new();
        dash.record_board_complete(60.0, 100, 2);
        dash.record_board_complete(55.0, 100, 0);
        assert!(dash.metrics.yield_percent() > 99.0);
        assert!(dash.metrics.oee(50.0) > 0.8);
    }
}
