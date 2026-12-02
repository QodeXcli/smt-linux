//! Predictive Maintenance — Yamaha Maintenance style.
//!
//! Predicts when nozzles and feeders need service based on usage and failure rate.

use serde::{Serialize, Deserialize};
use std::collections::HashMap;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WearPrediction {
    pub component_id: String,
    pub component_type: String,
    pub estimated_remaining_cycles: u64,
    pub failure_probability: f64,
    pub recommended_action: String,
}

#[derive(Debug, Default)]
pub struct PredictiveMaintenance {
    usage: HashMap<String, u64>,
    failures: HashMap<String, u64>,
    max_cycles: HashMap<String, u64>,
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
        *self.failures.entry(component_id.into()).or_insert(0) += 1;
    }

    pub fn predict(&self, component_id: &str, component_type: &str) -> Option<WearPrediction> {
        let usage = self.usage.get(component_id).copied().unwrap_or(0);
        let failures = self.failures.get(component_id).copied().unwrap_or(0);
        let max = self.max_cycles.get(component_id).copied().unwrap_or(100_000);

        let remaining = max.saturating_sub(usage);
        let failure_rate = if usage > 0 { failures as f64 / usage as f64 } else { 0.0 };
        let failure_probability = (failure_rate * 10.0).min(1.0);

        let action = if failure_probability > 0.3 || remaining < max / 10 {
            "Replace"
        } else if failure_probability > 0.1 || remaining < max / 4 {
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
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn predicts_replacement() {
        let mut pm = PredictiveMaintenance::new();
        pm.set_max_cycles("N1", 1000);
        for _ in 0..950 {
            pm.record_cycle("N1");
        }
        for _ in 0..50 {
            pm.record_failure("N1");
        }
        let pred = pm.predict("N1", "nozzle").unwrap();
        assert_eq!(pred.recommended_action, "Replace");
    }
}
