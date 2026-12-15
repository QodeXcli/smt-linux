//! Offline Setup Navigation — industrial level.
//!
//! Guides feeder cart loading with barcode validation,
//! slot mapping, and progress tracking.

use serde::{Serialize, Deserialize};
use std::collections::HashMap;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SetupStep {
    pub feeder_slot: u32,
    pub part_id: String,
    pub expected_lot: Option<String>,
    pub expected_barcode: Option<String>,
    pub verified: bool,
    pub scanned_barcode: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OfflineSetupSession {
    pub session_id: String,
    pub program_id: String,
    pub steps: Vec<SetupStep>,
    pub current_index: usize,
    pub completed: bool,
    pub errors: Vec<String>,
}

#[derive(Debug, Default)]
pub struct OfflineSetupNavigator {
    sessions: HashMap<String, OfflineSetupSession>,
    barcode_map: HashMap<String, String>,
}

impl OfflineSetupNavigator {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn register_barcode(&mut self, barcode: &str, part_id: &str) {
        self.barcode_map.insert(barcode.into(), part_id.into());
    }

    pub fn start_session(&mut self, program_id: &str, steps: Vec<SetupStep>) -> String {
        let session_id = uuid::Uuid::new_v4().to_string();
        let session = OfflineSetupSession {
            session_id: session_id.clone(),
            program_id: program_id.into(),
            steps,
            current_index: 0,
            completed: false,
            errors: Vec::new(),
        };
        self.sessions.insert(session_id.clone(), session);
        session_id
    }

    pub fn verify_barcode(&mut self, session_id: &str, barcode: &str) -> Result<bool, String> {
        let session = self.sessions.get_mut(session_id)
            .ok_or_else(|| "Session not found".to_string())?;
        if session.completed {
            return Err("Session already completed".into());
        }
        let step = session.steps.get_mut(session.current_index)
            .ok_or_else(|| "No more steps".to_string())?;

        let part_from_barcode = self.barcode_map.get(barcode)
            .ok_or_else(|| format!("Unknown barcode: {barcode}"))?;

        if part_from_barcode != &step.part_id {
            session.errors.push(format!("Slot {}: expected {}, got {}", step.feeder_slot, step.part_id, part_from_barcode));
            return Ok(false);
        }

        if let Some(expected) = &step.expected_barcode {
            if expected != barcode {
                session.errors.push(format!("Slot {}: barcode mismatch", step.feeder_slot));
                return Ok(false);
            }
        }

        step.verified = true;
        step.scanned_barcode = Some(barcode.into());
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

    pub fn progress(&self, session_id: &str) -> Option<(usize, usize)> {
        let session = self.sessions.get(session_id)?;
        Some((session.current_index, session.steps.len()))
    }

    pub fn errors(&self, session_id: &str) -> Vec<String> {
        self.sessions.get(session_id).map(|s| s.errors.clone()).unwrap_or_default()
    }

    pub fn is_complete(&self, session_id: &str) -> bool {
        self.sessions.get(session_id).map(|s| s.completed).unwrap_or(false)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_wrong_barcode() {
        let mut nav = OfflineSetupNavigator::new();
        nav.register_barcode("BC001", "0402-10K");
        nav.register_barcode("BC002", "0603-1K");
        let steps = vec![SetupStep {
            feeder_slot: 1,
            part_id: "0402-10K".into(),
            expected_lot: None,
            expected_barcode: Some("BC001".into()),
            verified: false,
            scanned_barcode: None,
        }];
        let sid = nav.start_session("PROG1", steps);
        assert!(!nav.verify_barcode(&sid, "BC002").unwrap());
        assert_eq!(nav.errors(&sid).len(), 1);
    }
}
