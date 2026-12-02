//! Remote Support — Yamaha Maintenance style.
//!
//! Creates a support session with limited remote access for diagnosis.

use serde::{Serialize, Deserialize};
use std::collections::HashMap;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SupportSession {
    pub session_id: String,
    pub engineer_id: String,
    pub started_at: chrono::DateTime<chrono::Utc>,
    pub permissions: Vec<String>,
    pub active: bool,
}

#[derive(Debug, Default)]
pub struct RemoteSupport {
    sessions: HashMap<String, SupportSession>,
}

impl RemoteSupport {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn start_session(&mut self, engineer_id: &str, permissions: Vec<String>) -> String {
        let session_id = uuid::Uuid::new_v4().to_string();
        let session = SupportSession {
            session_id: session_id.clone(),
            engineer_id: engineer_id.into(),
            started_at: chrono::Utc::now(),
            permissions,
            active: true,
        };
        self.sessions.insert(session_id.clone(), session);
        session_id
    }

    pub fn end_session(&mut self, session_id: &str) -> bool {
        if let Some(s) = self.sessions.get_mut(session_id) {
            s.active = false;
            true
        } else {
            false
        }
    }

    pub fn has_permission(&self, session_id: &str, permission: &str) -> bool {
        self.sessions
            .get(session_id)
            .map(|s| s.active && s.permissions.iter().any(|p| p == permission))
            .unwrap_or(false)
    }

    pub fn active_sessions(&self) -> Vec<&SupportSession> {
        self.sessions.values().filter(|s| s.active).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn checks_permission() {
        let mut rs = RemoteSupport::new();
        let sid = rs.start_session("eng1", vec!["view_logs".into(), "restart_vision".into()]);
        assert!(rs.has_permission(&sid, "view_logs"));
        assert!(!rs.has_permission(&sid, "change_program"));
        rs.end_session(&sid);
        assert!(!rs.has_permission(&sid, "view_logs"));
    }
}
