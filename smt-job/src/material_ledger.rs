//! Enterprise Material Ledger
//!
//! Structured inventory tracking for SMT components:
//! stock levels, Moisture Sensitivity Level (MSL), and shortfall detection.

use serde::{Serialize, Deserialize};
use std::collections::HashMap;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MaterialEntry {
    pub part_id: String,
    pub quantity: i32,
    pub msl: u8, // Moisture Sensitivity Level 1-6
    pub location: Option<String>, // feeder or storage
}

#[derive(Debug, Default, Serialize, Deserialize)]
pub struct MaterialLedger {
    entries: HashMap<String, MaterialEntry>,
}

impl MaterialLedger {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn set(&mut self, part_id: &str, quantity: i32, msl: u8) {
        self.entries.insert(part_id.to_string(), MaterialEntry {
            part_id: part_id.to_string(),
            quantity,
            msl,
            location: None,
        });
    }

    pub fn consume(&mut self, part_id: &str, amount: i32) -> Result<(), &'static str> {
        let entry = self.entries.get_mut(part_id).ok_or("Part not in ledger")?;
        if entry.quantity < amount {
            return Err("Insufficient stock");
        }
        entry.quantity -= amount;
        Ok(())
    }

    pub fn quantity(&self, part_id: &str) -> i32 {
        self.entries.get(part_id).map(|e| e.quantity).unwrap_or(0)
    }

    pub fn shortfalls(&self, required: &HashMap<String, i32>) -> Vec<(String, i32)> {
        let mut result = Vec::new();
        for (part, needed) in required {
            let have = self.quantity(part);
            if have < *needed {
                result.push((part.clone(), needed - have));
            }
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_shortfall() {
        let mut ledger = MaterialLedger::new();
        ledger.set("10k", 50, 1);
        let mut required = HashMap::new();
        required.insert("10k".into(), 80);
        let shorts = ledger.shortfalls(&required);
        assert_eq!(shorts.len(), 1);
        assert_eq!(shorts[0].1, 30);
    }

    #[test]
    fn consume_reduces_stock() {
        let mut ledger = MaterialLedger::new();
        ledger.set("C1", 100, 2);
        assert!(ledger.consume("C1", 40).is_ok());
        assert_eq!(ledger.quantity("C1"), 60);
    }
}
