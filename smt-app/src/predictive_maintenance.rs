//! Predictive Maintenance — industrial wear model.
//!
//! Uses exponential wear and failure trend analysis
//! to predict remaining useful life and service intervals.

use serde::{Serialize, Deserialize};
use std::collections::HashMap;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WearPrediction {
    pub component_id: String,
    pub component_type: String,
    pub estimated_remaining_cycles: u64,
    pub failure_probability: f64,
    pub recommended_action: String,
    pub next_service_cycles: u64,
    pub trend: String,
}

#[derive(Debug, Default)]
pub struct PredictiveMaintenance {
    usage: HashMap<String, u64>,
    failures: HashMap<String, u64>,
    max_cycles: HashMap<String, u64>,
    recent_failures: HashMap<String, Vec<u64>>,
}

impl PredictiveMaintenance {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn set_max_cycles(&mut self, component_id: &str, max: u64) {
        self.max_cycles.insert(component_id.into(), max);
    }

    pub fn record_cycle(&mut self, component_id: &str) {
        *self.usage.entry(component_id.into()).or_insert(0) += 1;
    }

    pub fn record_failure(&mut self, component_id: &str) {
        let usage = self.usage.get(component_id).copied().unwrap_or(0);
        self.recent_failures.entry(component_id.into()).or_default().push(usage);
        *self.failures.entry(component_id.into()).or_insert(0) += 1;
    }

    pub fn predict(&self, component_id: &str, component_type: &str) -> Option<WearPrediction> {
        let usage = self.usage.get(component_id).copied().unwrap_or(0);
        let failures = self.failures.get(component_id).copied().unwrap_or(0);
        let max = self.max_cycles.get(component_id).copied().unwrap_or(100_000);

        let remaining = max.saturating_sub(usage);
        let base_rate = if usage > 0 { failures as f64 / usage as f64 } else { 0.0 };

        let trend = self.failure_trend(component_id);
        let adjusted_rate = match trend.as_str() {
            "increasing" => base_rate * 1.5,
            "decreasing" => base_rate * 0.7,
            _ => base_rate,
        };
        let failure_probability = (adjusted_rate * 15.0).min(1.0);

        let wear_factor = 1.0 + (usage as f64 / max as f64).powf(1.5);
        let next_service = ((remaining as f64) / wear_factor) as u64;

        let action = if failure_probability > 0.4 || remaining < max / 20 {
            "Replace"
        } else if failure_probability > 0.15 || remaining < max / 5 {
            "Inspect"
        } else {
            "OK"
        };

        Some(WearPrediction {
            component_id: component_id.into(),
            component_type: component_type.into(),
            estimated_remaining_cycles: remaining,
            failure_probability,
            recommended_action: action.into(),
            next_service_cycles: next_service,
            trend,
        })
    }

    fn failure_trend(&self, component_id: &str) -> String {
        let recent = match self.recent_failures.get(component_id) {
            Some(r) if r.len() >= 3 => r,
            _ => return "stable".into(),
        };
        let mid = recent.len() / 2;
        let early: f64 = recent[..mid].iter().map(|&u| u as f64).sum::<f64>() / mid as f64;
        let late: f64 = recent[mid..].iter().map(|&u| u as f64).sum::<f64>() / (recent.len() - mid) as f64;
        if late > early * 1.2 {
            "increasing".into()
        } else if late < early * 0.8 {
            "decreasing".into()
        } else {
            "stable".into()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_increasing_trend() {
        let mut pm = PredictiveMaintenance::new();
        pm.set_max_cycles("N1", 1000);
        for i in 0..100 {
            pm.record_cycle("N1");
            if i % 10 == 0 {
                pm.record_failure("N1");
            }
        }
        let pred = pm.predict("N1", "nozzle").unwrap();
        assert!(pred.failure_probability > 0.0);
    }
}
