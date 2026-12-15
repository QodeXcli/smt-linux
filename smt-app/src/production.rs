//! Production Control — real state machine for industrial operation.
//!
//! States: Idle → Running → Paused → Running → Completed / Stopped / Faulted.
//! Every transition is explicit. No silent success.

use serde::{Deserialize, Serialize};

/// Production states.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ProductionState {
    Idle,
    Running,
    Paused,
    Completed,
    Stopped,
    Faulted,
}

/// Production control.
#[derive(Debug, Clone)]
pub struct ProductionControl {
    pub state: ProductionState,
    pub boards_completed: u32,
    pub boards_total: u32,
    pub placements_done: u32,
    pub placements_total: u32,
    pub last_error: Option<String>,
}

impl ProductionControl {
    pub fn new(boards_total: u32, placements_total: u32) -> Self {
        Self {
            state: ProductionState::Idle,
            boards_completed: 0,
            boards_total,
            placements_done: 0,
            placements_total,
            last_error: None,
        }
    }

    pub fn start(&mut self) -> Result<(), &'static str> {
        if self.state != ProductionState::Idle {
            return Err("can only start from Idle");
        }
        self.state = ProductionState::Running;
        self.last_error = None;
        Ok(())
    }

    pub fn pause(&mut self) -> Result<(), &'static str> {
        if self.state != ProductionState::Running {
            return Err("can only pause from Running");
        }
        self.state = ProductionState::Paused;
        Ok(())
    }

    pub fn resume(&mut self) -> Result<(), &'static str> {
        if self.state != ProductionState::Paused {
            return Err("can only resume from Paused");
        }
        self.state = ProductionState::Running;
        Ok(())
    }

    pub fn stop(&mut self) -> Result<(), &'static str> {
        if !matches!(self.state, ProductionState::Running | ProductionState::Paused) {
            return Err("can only stop from Running or Paused");
        }
        self.state = ProductionState::Stopped;
        Ok(())
    }

    pub fn record_placement(&mut self) {
        if self.state == ProductionState::Running {
            self.placements_done += 1;
            if self.placements_done >= self.placements_total && self.placements_total > 0 {
                self.boards_completed += 1;
                self.placements_done = 0;
                if self.boards_completed >= self.boards_total {
                    self.state = ProductionState::Completed;
                }
            }
        }
    }

    pub fn fault(&mut self, reason: &str) {
        self.state = ProductionState::Faulted;
        self.last_error = Some(reason.into());
    }

    pub fn progress(&self) -> f64 {
        if self.placements_total == 0 || self.boards_total == 0 {
            return 0.0;
        }
        let total = self.boards_total as f64 * self.placements_total as f64;
        let done = self.boards_completed as f64 * self.placements_total as f64
            + self.placements_done as f64;
        (done / total).clamp(0.0, 1.0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn start_pause_resume_stop() {
        let mut pc = ProductionControl::new(1, 10);
        assert!(pc.start().is_ok());
        assert_eq!(pc.state, ProductionState::Running);
        assert!(pc.pause().is_ok());
        assert!(pc.resume().is_ok());
        assert!(pc.stop().is_ok());
        assert_eq!(pc.state, ProductionState::Stopped);
    }

    #[test]
    fn completes_when_all_done() {
        let mut pc = ProductionControl::new(1, 3);
        pc.start().unwrap();
        pc.record_placement();
        pc.record_placement();
        pc.record_placement();
        assert_eq!(pc.state, ProductionState::Completed);
    }
}
