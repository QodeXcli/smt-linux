//! Remaining Components Counter — Yamaha YSUP-MI style.
//!
//! Tracks remaining quantity per feeder and raises alerts when below threshold.

use serde::{Serialize, Deserialize};
use std::collections::HashMap;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FeederInventory {
    pub feeder_id: u32,
    pub part_id: String,
    pub remaining: u32,
    pub low_threshold: u32,
    pub critical_threshold: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum StockAlert {
    Ok,
    Low,
    Critical,
    Empty,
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
        self.feeders
            .iter()
            .filter(|(_, inv)| inv.alert_level() != StockAlert::Ok)
            .map(|(&id, inv)| (id, inv.alert_level()))
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn raises_low_alert() {
        let mut counter = RemainingCounter::new();
        counter.set_feeder(FeederInventory {
            feeder_id: 5,
            part_id: "0402".into(),
            remaining: 100,
            low_threshold: 50,
            critical_threshold: 10,
        });
        assert_eq!(counter.consume(5, 60), Some(StockAlert::Low));
        assert_eq!(counter.consume(5, 35), Some(StockAlert::Critical));
    }
}
