//! Enterprise Error and Alarm History

use serde::{Serialize, Deserialize};
use chrono::{DateTime, Utc};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum AlarmSeverity {
    Info,
    Warning,
    Error,
    Critical,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Alarm {
    pub id: String,
    pub timestamp: DateTime<Utc>,
    pub severity: AlarmSeverity,
    pub code: String,
    pub message: String,
    pub board_id: Option<String>,
}

#[derive(Debug, Default, Serialize, Deserialize)]
pub struct AlarmHistory {
    entries: Vec<Alarm>,
}

impl AlarmHistory {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn record(&mut self, severity: AlarmSeverity, code: &str, message: &str, board_id: Option<String>) {
        self.entries.push(Alarm {
            id: uuid::Uuid::new_v4().to_string(),
            timestamp: Utc::now(),
            severity,
            code: code.to_string(),
            message: message.to_string(),
            board_id,
        });
    }

    pub fn recent(&self, limit: usize) -> Vec<&Alarm> {
        self.entries.iter().rev().take(limit).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn record_and_query() {
        let mut h = AlarmHistory::new();
        h.record(AlarmSeverity::Error, "PICK_FAIL", "Nozzle failed", Some("B1".into()));
        assert_eq!(h.recent(5).len(), 1);
        assert_eq!(h.recent(5)[0].code, "PICK_FAIL");
    }
}
