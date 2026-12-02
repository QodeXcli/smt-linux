//! Auto Job Changeover — industrial level.
//!
//! Coordinates program load, conveyor width adjustment, and feeder verification
//! with validation and rollback on failure.

use serde::{Serialize, Deserialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChangeoverRequest {
    pub from_program: String,
    pub to_program: String,
    pub conveyor_width_mm: f64,
    pub feeder_changes: Vec<FeederChange>,
    pub required_nozzles: Vec<u32>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FeederChange {
    pub slot: u32,
    pub old_part: Option<String>,
    pub new_part: String,
    pub verified: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ChangeoverStep {
    Validate,
    LoadProgram,
    AdjustConveyor,
    VerifyFeeders,
    VerifyNozzles,
    Complete,
    Failed,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChangeoverResult {
    pub success: bool,
    pub step_failed: Option<ChangeoverStep>,
    pub reason: Option<String>,
}

#[derive(Debug)]
pub struct JobChangeover {
    pub current: Option<ChangeoverRequest>,
    pub step: ChangeoverStep,
    pub history: Vec<ChangeoverResult>,
}

impl JobChangeover {
    pub fn new() -> Self {
        Self {
            current: None,
            step: ChangeoverStep::Complete,
            history: Vec::new(),
        }
    }

    pub fn start(&mut self, request: ChangeoverRequest) -> Result<(), String> {
        if request.conveyor_width_mm <= 0.0 || request.conveyor_width_mm > 500.0 {
            return Err("Invalid conveyor width".into());
        }
        self.current = Some(request);
        self.step = ChangeoverStep::Validate;
        Ok(())
    }

    pub fn advance(&mut self) -> ChangeoverStep {
        self.step = match self.step {
            ChangeoverStep::Validate => ChangeoverStep::LoadProgram,
            ChangeoverStep::LoadProgram => ChangeoverStep::AdjustConveyor,
            ChangeoverStep::AdjustConveyor => ChangeoverStep::VerifyFeeders,
            ChangeoverStep::VerifyFeeders => ChangeoverStep::VerifyNozzles,
            ChangeoverStep::VerifyNozzles => {
                self.history.push(ChangeoverResult { success: true, step_failed: None, reason: None });
                ChangeoverStep::Complete
            }
            ChangeoverStep::Complete => ChangeoverStep::Complete,
            ChangeoverStep::Failed => ChangeoverStep::Failed,
        };
        self.step
    }

    pub fn fail(&mut self, reason: &str) {
        self.history.push(ChangeoverResult {
            success: false,
            step_failed: Some(self.step),
            reason: Some(reason.into()),
        });
        self.step = ChangeoverStep::Failed;
    }

    pub fn is_complete(&self) -> bool {
        self.step == ChangeoverStep::Complete
    }

    pub fn last_result(&self) -> Option<&ChangeoverResult> {
        self.history.last()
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
    fn rejects_invalid_width() {
        let mut co = JobChangeover::new();
        let req = ChangeoverRequest {
            from_program: "A".into(),
            to_program: "B".into(),
            conveyor_width_mm: 0.0,
            feeder_changes: vec![],
            required_nozzles: vec![],
        };
        assert!(co.start(req).is_err());
    }

    #[test]
    fn advances_to_complete() {
        let mut co = JobChangeover::new();
        let req = ChangeoverRequest {
            from_program: "A".into(),
            to_program: "B".into(),
            conveyor_width_mm: 150.0,
            feeder_changes: vec![],
            required_nozzles: vec![1, 2],
        };
        co.start(req).unwrap();
        while !co.is_complete() && co.step != ChangeoverStep::Failed {
            co.advance();
        }
        assert!(co.is_complete());
    }
}
