//! Enterprise Production Control
//! Real state machine for Start / Pause / Resume / Stop.

use serde::{Serialize, Deserialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ProductionState {
    Idle,
    Running,
    Paused,
    Stopped,
    Error,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProductionController {
    pub state: ProductionState,
    pub current_board: Option<String>,
    pub cycle_count: u64,
}

impl ProductionController {
    pub fn new() -> Self {
        Self {
            state: ProductionState::Idle,
            current_board: None,
            cycle_count: 0,
        }
    }

    pub fn start(&mut self, board_id: String) -> Result<(), &'static str> {
        if !matches!(self.state, ProductionState::Idle | ProductionState::Stopped) {
            return Err("Cannot start from current state");
        }
        self.state = ProductionState::Running;
        self.current_board = Some(board_id);
        Ok(())
    }

    pub fn pause(&mut self) -> Result<(), &'static str> {
        if self.state != ProductionState::Running {
            return Err("Can only pause while running");
        }
        self.state = ProductionState::Paused;
        Ok(())
    }

    pub fn resume(&mut self) -> Result<(), &'static str> {
        if self.state != ProductionState::Paused {
            return Err("Can only resume from paused");
        }
        self.state = ProductionState::Running;
        Ok(())
    }

    pub fn stop(&mut self) -> Result<(), &'static str> {
        self.state = ProductionState::Stopped;
        self.current_board = None;
        Ok(())
    }

    pub fn tick(&mut self) {
        if self.state == ProductionState::Running {
            self.cycle_count += 1;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn full_cycle() {
        let mut c = ProductionController::new();
        assert!(c.start("B1".into()).is_ok());
        c.tick();
        assert!(c.pause().is_ok());
        assert!(c.resume().is_ok());
        assert!(c.stop().is_ok());
        assert_eq!(c.state, ProductionState::Stopped);
        assert_eq!(c.cycle_count, 1);
    }
}
