//! Offline Setup Navigation — Yamaha YSUP-ST style.
//!
//! Guides operator through feeder cart loading offline.
//! Verifies each step against the program requirements.

use serde::{Serialize, Deserialize};
use std::collections::HashMap;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SetupStep {
    pub feeder_slot: u32,
    pub part_id: String,
    pub expected_lot: Option<String>,
    pub verified: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OfflineSetupSession {
    pub session_id: String,
    pub program_id: String,
    pub steps: Vec<SetupStep>,
    pub current_index: usize,
    pub completed: bool,
}

#[derive(Debug, Default)]
pub struct OfflineSetupNavigator {
    sessions: HashMap<String, OfflineSetupSession>,
}

impl OfflineSetupNavigator {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn start_session(&mut self, program_id: &str, steps: Vec<SetupStep>) -> String {
        let session_id = uuid::Uuid::new_v4().to_string();
        let session = OfflineSetupSession {
            session_id: session_id.clone(),
            program_id: program_id.into(),
            steps,
            current_index: 0,
            completed: false,
        };
        self.sessions.insert(session_id.clone(), session);
        session_id
    }

    pub fn verify_step(&mut self, session_id: &str, scanned_part: &str, scanned_lot: Option<&str>) -> Result<bool, String> {
        let session = self.sessions.get_mut(session_id)
            .ok_or_else(|| "Session not found".to_string())?;
        if session.completed {
            return Err("Session already completed".into());
        }
        let step = session.steps.get_mut(session.current_index)
            .ok_or_else(|| "No more steps".to_string())?;

        if step.part_id != scanned_part {
            return Ok(false);
        }
        if let Some(expected) = &step.expected_lot {
            if scanned_lot != Some(expected.as_str()) {
                return Ok(false);
            }
        }
        step.verified = true;
        session.current_index += 1;
        if session.current_index >= session.steps.len() {
            session.completed = true;
        }
        Ok(true)
    }

    pub fn current_step(&self, session_id: &str) -> Option<&SetupStep> {
        let session = self.sessions.get(session_id)?;
        session.steps.get(session.current_index)
    }

    pub fn is_complete(&self, session_id: &str) -> bool {
        self.sessions.get(session_id).map(|s| s.completed).unwrap_or(false)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn verifies_correct_part() {
        let mut nav = OfflineSetupNavigator::new();
        let steps = vec![SetupStep {
            feeder_slot: 1,
            part_id: "0402-10K".into(),
            expected_lot: Some("LOT1".into()),
            verified: false,
        }];
        let sid = nav.start_session("PROG1", steps);
        assert!(nav.verify_step(&sid, "0402-10K", Some("LOT1")).unwrap());
        assert!(nav.is_complete(&sid));
    }
}
