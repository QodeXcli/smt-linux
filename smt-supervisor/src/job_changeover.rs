//! Auto Job Changeover — Yamaha M2M style.
//!
//! Coordinates program load, conveyor width adjustment, and feeder verification
//! when switching jobs on the line.

use serde::{Serialize, Deserialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChangeoverRequest {
    pub from_program: String,
    pub to_program: String,
    pub conveyor_width_mm: f64,
    pub feeder_changes: Vec<FeederChange>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FeederChange {
    pub slot: u32,
    pub old_part: Option<String>,
    pub new_part: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ChangeoverStep {
    LoadProgram,
    AdjustConveyor,
    VerifyFeeders,
    Complete,
}

#[derive(Debug)]
pub struct JobChangeover {
    pub current: Option<ChangeoverRequest>,
    pub step: ChangeoverStep,
}

impl JobChangeover {
    pub fn new() -> Self {
        Self {
            current: None,
            step: ChangeoverStep::Complete,
        }
    }

    pub fn start(&mut self, request: ChangeoverRequest) {
        self.current = Some(request);
        self.step = ChangeoverStep::LoadProgram;
    }

    pub fn advance(&mut self) -> ChangeoverStep {
        self.step = match self.step {
            ChangeoverStep::LoadProgram => ChangeoverStep::AdjustConveyor,
            ChangeoverStep::AdjustConveyor => ChangeoverStep::VerifyFeeders,
            ChangeoverStep::VerifyFeeders => ChangeoverStep::Complete,
            ChangeoverStep::Complete => ChangeoverStep::Complete,
        };
        self.step
    }

    pub fn is_complete(&self) -> bool {
        self.step == ChangeoverStep::Complete
    }

    pub fn current_step(&self) -> ChangeoverStep {
        self.step
    }
}

impl Default for JobChangeover {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn advances_through_steps() {
        let mut co = JobChangeover::new();
        co.start(ChangeoverRequest {
            from_program: "A".into(),
            to_program: "B".into(),
            conveyor_width_mm: 150.0,
            feeder_changes: vec![],
        });
        assert_eq!(co.advance(), ChangeoverStep::AdjustConveyor);
        assert_eq!(co.advance(), ChangeoverStep::VerifyFeeders);
        assert_eq!(co.advance(), ChangeoverStep::Complete);
        assert!(co.is_complete());
    }
}
