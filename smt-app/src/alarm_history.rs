//! Alarm History — industrial error and alarm tracking.
//!
//! Every fault is recorded with timestamp, severity, source, and message.
//! The history is queryable and never silently discarded.

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Severity {
    Info,
    Warning,
    Error,
    Critical,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Alarm {
    pub id: u64,
    pub timestamp: DateTime<Utc>,
    pub severity: Severity,
    pub source: String,
    pub message: String,
    pub acknowledged: bool,
}

#[derive(Debug, Clone, Default)]
pub struct AlarmHistory {
    alarms: Vec<Alarm>,
    next_id: u64,
}

impl AlarmHistory {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn record(&mut self, severity: Severity, source: &str, message: &str) -> u64 {
        let id = self.next_id;
        self.next_id += 1;
        self.alarms.push(Alarm {
            id,
            timestamp: Utc::now(),
            severity,
            source: source.into(),
            message: message.into(),
            acknowledged: false,
        });
        id
    }

    pub fn acknowledge(&mut self, id: u64) -> bool {
        if let Some(a) = self.alarms.iter_mut().find(|a| a.id == id) {
            a.acknowledged = true;
            true
        } else {
            false
        }
    }

    pub fn all(&self) -> Vec<&Alarm> {
        self.alarms.iter().rev().collect()
    }

    pub fn active(&self) -> Vec<&Alarm> {
        self.alarms.iter().filter(|a| !a.acknowledged).rev().collect()
    }

    pub fn active_error_count(&self) -> usize {
        self.alarms
            .iter()
            .filter(|a| {
                !a.acknowledged
                    && matches!(a.severity, Severity::Error | Severity::Critical)
            })
            .count()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn records_and_acknowledges() {
        let mut hist = AlarmHistory::new();
        let id = hist.record(Severity::Error, "vision", "match failed");
        assert_eq!(hist.active_error_count(), 1);
        assert!(hist.acknowledge(id));
        assert_eq!(hist.active_error_count(), 0);
    }
}
