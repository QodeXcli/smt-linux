//! Real-time Line Monitoring — Yamaha Monitoring style.
//!
//! Tracks machine status, current board, and raises alerts for downtime.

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
}

impl LineMonitor {
    pub fn new() -> Self {
        Self {
            status: LineStatus::Idle,
            current_program: None,
            current_board_id: None,
            boards_this_hour: 0,
            recent_cycles: VecDeque::new(),
            last_fault: None,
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
        self.recent_cycles.push_back(cycle_time_s);
        if self.recent_cycles.len() > 60 {
            self.recent_cycles.pop_front();
        }
    }

    pub fn set_fault(&mut self, reason: &str) {
        self.status = LineStatus::Fault;
        self.last_fault = Some(reason.into());
    }

    pub fn clear_fault(&mut self) {
        if self.status == LineStatus::Fault {
            self.status = LineStatus::Running;
            self.last_fault = None;
        }
    }

    pub fn snapshot(&self) -> LineSnapshot {
        LineSnapshot {
            status: self.status,
            current_program: self.current_program.clone(),
            current_board_id: self.current_board_id.clone(),
            boards_this_hour: self.boards_this_hour,
            last_cycle_time_s: self.recent_cycles.back().copied().unwrap_or(0.0),
            timestamp: chrono::Utc::now(),
        }
    }

    pub fn average_cycle_time(&self) -> f64 {
        if self.recent_cycles.is_empty() {
            return 0.0;
        }
        self.recent_cycles.iter().sum::<f64>() / self.recent_cycles.len() as f64
    }
}

impl Default for LineMonitor {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tracks_running_status() {
        let mut mon = LineMonitor::new();
        mon.start_program("PROG1");
        mon.record_board("B1", 45.0);
        assert_eq!(mon.status, LineStatus::Running);
        assert_eq!(mon.boards_this_hour, 1);
        assert!((mon.average_cycle_time() - 45.0).abs() < 1e-6);
    }
}
