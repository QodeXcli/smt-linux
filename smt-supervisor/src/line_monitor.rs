//! Real-time Line Monitoring — industrial level.
//!
//! Tracks machine status, cycle times, OEE, and detects bottlenecks.

use serde::{Serialize, Deserialize};
use std::collections::VecDeque;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum LineStatus {
    Idle,
    Running,
    Paused,
    Fault,
    Changeover,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LineSnapshot {
    pub status: LineStatus,
    pub current_program: Option<String>,
    pub current_board_id: Option<String>,
    pub boards_this_hour: u32,
    pub last_cycle_time_s: f64,
    pub average_cycle_time_s: f64,
    pub oee: f64,
    pub bottleneck: Option<String>,
    pub timestamp: chrono::DateTime<chrono::Utc>,
}

#[derive(Debug)]
pub struct LineMonitor {
    pub status: LineStatus,
    pub current_program: Option<String>,
    pub current_board_id: Option<String>,
    pub boards_this_hour: u32,
    pub recent_cycles: VecDeque<f64>,
    pub last_fault: Option<String>,
    pub ideal_cycle_time_s: f64,
    pub downtime_seconds: f64,
    pub uptime_seconds: f64,
}

impl LineMonitor {
    pub fn new(ideal_cycle_time_s: f64) -> Self {
        Self {
            status: LineStatus::Idle,
            current_program: None,
            current_board_id: None,
            boards_this_hour: 0,
            recent_cycles: VecDeque::new(),
            last_fault: None,
            ideal_cycle_time_s,
            downtime_seconds: 0.0,
            uptime_seconds: 0.0,
        }
    }

    pub fn start_program(&mut self, program: &str) {
        self.status = LineStatus::Running;
        self.current_program = Some(program.into());
        self.boards_this_hour = 0;
    }

    pub fn record_board(&mut self, board_id: &str, cycle_time_s: f64) {
        self.current_board_id = Some(board_id.into());
        self.boards_this_hour += 1;
        self.uptime_seconds += cycle_time_s;
        self.recent_cycles.push_back(cycle_time_s);
        if self.recent_cycles.len() > 60 {
            self.recent_cycles.pop_front();
        }
    }

    pub fn set_fault(&mut self, reason: &str, duration_s: f64) {
        self.status = LineStatus::Fault;
        self.last_fault = Some(reason.into());
        self.downtime_seconds += duration_s;
    }

    pub fn clear_fault(&mut self) {
        if self.status == LineStatus::Fault {
            self.status = LineStatus::Running;
            self.last_fault = None;
        }
    }

    pub fn average_cycle_time(&self) -> f64 {
        if self.recent_cycles.is_empty() {
            return 0.0;
        }
        self.recent_cycles.iter().sum::<f64>() / self.recent_cycles.len() as f64
    }

    pub fn oee(&self) -> f64 {
        let total = self.uptime_seconds + self.downtime_seconds;
        if total <= 0.0 || self.boards_this_hour == 0 {
            return 0.0;
        }
        let availability = self.uptime_seconds / total;
        let performance = (self.ideal_cycle_time_s / self.average_cycle_time()).min(1.0);
        let quality = 1.0;
        availability * performance * quality
    }

    pub fn detect_bottleneck(&self) -> Option<String> {
        if self.recent_cycles.len() < 5 {
            return None;
        }
        let avg = self.average_cycle_time();
        if avg > self.ideal_cycle_time_s * 1.3 {
            Some("cycle_time_high".into())
        } else if self.downtime_seconds > self.uptime_seconds * 0.2 {
            Some("excessive_downtime".into())
        } else {
            None
        }
    }

    pub fn snapshot(&self) -> LineSnapshot {
        LineSnapshot {
            status: self.status,
            current_program: self.current_program.clone(),
            current_board_id: self.current_board_id.clone(),
            boards_this_hour: self.boards_this_hour,
            last_cycle_time_s: self.recent_cycles.back().copied().unwrap_or(0.0),
            average_cycle_time_s: self.average_cycle_time(),
            oee: self.oee(),
            bottleneck: self.detect_bottleneck(),
            timestamp: chrono::Utc::now(),
        }
    }
}

impl Default for LineMonitor {
    fn default() -> Self {
        Self::new(45.0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_bottleneck() {
        let mut mon = LineMonitor::new(40.0);
        mon.start_program("PROG1");
        for _ in 0..10 {
            mon.record_board("B", 60.0);
        }
        assert!(mon.detect_bottleneck().is_some());
    }
}
