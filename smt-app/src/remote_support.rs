//! Remote Support — industrial level.
//!
//! Time-limited sessions with audit logging and enforced permissions.

use serde::{Serialize, Deserialize};
use std::collections::HashMap;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SupportSession {
    pub session_id: String,
    pub engineer_id: String,
    pub started_at: chrono::DateTime<chrono::Utc>,
    pub expires_at: chrono::DateTime<chrono::Utc>,
    pub permissions: Vec<String>,
    pub active: bool,
    pub actions: Vec<AuditEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AuditEntry {
    pub timestamp: chrono::DateTime<chrono::Utc>,
    pub action: String,
    pub result: String,
}

#[derive(Debug, Default)]
pub struct RemoteSupport {
    sessions: HashMap<String, SupportSession>,
    max_duration_minutes: i64,
}

impl RemoteSupport {
    pub fn new(max_duration_minutes: i64) -> Self {
        Self {
            sessions: HashMap::new(),
            max_duration_minutes,
        }
    }

    pub fn start_session(&mut self, engineer_id: &str, permissions: Vec<String>) -> String {
        let session_id = uuid::Uuid::new_v4().to_string();
        let now = chrono::Utc::now();
        let session = SupportSession {
            session_id: session_id.clone(),
            engineer_id: engineer_id.into(),
            started_at: now,
            expires_at: now + chrono::Duration::minutes(self.max_duration_minutes),
            permissions,
            active: true,
            actions: Vec::new(),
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

    pub fn has_permission(&mut self, session_id: &str, permission: &str) -> bool {
        let now = chrono::Utc::now();
        if let Some(s) = self.sessions.get_mut(session_id) {
            if !s.active || now > s.expires_at {
                s.active = false;
                return false;
            }
            let allowed = s.permissions.iter().any(|p| p == permission);
            s.actions.push(AuditEntry {
                timestamp: now,
                action: permission.into(),
                result: if allowed { "allowed".into() } else { "denied".into() },
            });
            allowed
        } else {
            false
        }
    }

    pub fn audit_log(&self, session_id: &str) -> Vec<AuditEntry> {
        self.sessions.get(session_id).map(|s| s.actions.clone()).unwrap_or_default()
    }

    pub fn active_sessions(&self) -> Vec<&SupportSession> {
        let now = chrono::Utc::now();
        self.sessions.values().filter(|s| s.active && now <= s.expires_at).collect()
    }

    pub fn expire_old(&mut self) {
        let now = chrono::Utc::now();
        for s in self.sessions.values_mut() {
            if now > s.expires_at {
                s.active = false;
            }
        }
    }
}

impl Default for RemoteSupport {
    fn default() -> Self {
        Self::new(30)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn audits_denied_action() {
        let mut rs = RemoteSupport::new(30);
        let sid = rs.start_session("eng1", vec!["view_logs".into()]);
        assert!(!rs.has_permission(&sid, "change_program"));
        let log = rs.audit_log(&sid);
        assert_eq!(log.len(), 1);
        assert_eq!(log[0].result, "denied");
    }
}
