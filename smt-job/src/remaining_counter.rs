//! Remaining Components Counter — industrial level.
//!
//! Predicts depletion time based on consumption rate and prioritizes alerts.

use serde::{Serialize, Deserialize};
use std::collections::HashMap;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FeederInventory {
    pub feeder_id: u32,
    pub part_id: String,
    pub remaining: u32,
    pub low_threshold: u32,
    pub critical_threshold: u32,
    pub consumption_per_hour: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub enum StockAlert {
    Ok,
    Low,
    Critical,
    Empty,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ReplenishPriority {
    pub feeder_id: u32,
    pub alert: StockAlert,
    pub estimated_hours_left: f64,
}

impl FeederInventory {
    pub fn alert_level(&self) -> StockAlert {
        if self.remaining == 0 {
            StockAlert::Empty
        } else if self.remaining <= self.critical_threshold {
            StockAlert::Critical
        } else if self.remaining <= self.low_threshold {
            StockAlert::Low
        } else {
            StockAlert::Ok
        }
    }

    pub fn estimated_hours_left(&self) -> f64 {
        if self.consumption_per_hour <= 0.0 {
            return f64::INFINITY;
        }
        self.remaining as f64 / self.consumption_per_hour
    }
}

#[derive(Debug, Default)]
pub struct RemainingCounter {
    feeders: HashMap<u32, FeederInventory>,
}

impl RemainingCounter {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn set_feeder(&mut self, inv: FeederInventory) {
        self.feeders.insert(inv.feeder_id, inv);
    }

    pub fn consume(&mut self, feeder_id: u32, count: u32) -> Option<StockAlert> {
        let inv = self.feeders.get_mut(&feeder_id)?;
        inv.remaining = inv.remaining.saturating_sub(count);
        Some(inv.alert_level())
    }

    pub fn get(&self, feeder_id: u32) -> Option<&FeederInventory> {
        self.feeders.get(&feeder_id)
    }

    pub fn alerts(&self) -> Vec<(u32, StockAlert)> {
        self.feeders.iter().filter(|(_, inv)| inv.alert_level() != StockAlert::Ok).map(|(&id, inv)| (id, inv.alert_level())).collect()
    }

    pub fn replenish_priority(&self) -> Vec<ReplenishPriority> {
        let mut list: Vec<_> = self.feeders.iter().filter(|(_, inv)| inv.alert_level() != StockAlert::Ok).map(|(&id, inv)| ReplenishPriority {
            feeder_id: id,
            alert: inv.alert_level(),
            estimated_hours_left: inv.estimated_hours_left(),
        }).collect();
        list.sort_by(|a, b| a.estimated_hours_left.partial_cmp(&b.estimated_hours_left).unwrap_or(std::cmp::Ordering::Equal));
        list
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prioritizes_by_time() {
        let mut counter = RemainingCounter::new();
        counter.set_feeder(FeederInventory {
            feeder_id: 1,
            part_id: "A".into(),
            remaining: 20,
            low_threshold: 50,
            critical_threshold: 10,
            consumption_per_hour: 10.0,
        });
        counter.set_feeder(FeederInventory {
            feeder_id: 2,
            part_id: "B".into(),
            remaining: 30,
            low_threshold: 50,
            critical_threshold: 10,
            consumption_per_hour: 5.0,
        });
        let prio = counter.replenish_priority();
        assert_eq!(prio[0].feeder_id, 1);
    }
}
