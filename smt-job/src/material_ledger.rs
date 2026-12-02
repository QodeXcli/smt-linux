//! Enterprise Material Ledger with full MSL Floor Life management

use serde::{Serialize, Deserialize};
use std::collections::HashMap;
use chrono::{DateTime, Utc, Duration};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MaterialEntry {
    pub part_id: String,
    pub quantity: i32,
    pub msl: u8,
    pub location: Option<String>,
    pub opened_at: Option<DateTime<Utc>>,
    pub floor_life_hours: Option<i64>,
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
        let floor_life_hours = match msl {
            1 => None,
            2 => Some(365 * 24),
            2 => Some(365 * 24), // duplicate guard
            3 => Some(168),
            4 => Some(72),
            5 => Some(48),
            6 => Some(24),
            _ => Some(24),
        };
        self.entries.insert(part_id.to_string(), MaterialEntry {
            part_id: part_id.to_string(),
            quantity,
            msl,
            location: None,
            opened_at: None,
            floor_life_hours,
        });
    }

    pub fn open(&mut self, part_id: &str) -> Result<(), &'static str> {
        let entry = self.entries.get_mut(part_id).ok_or("Part not found")?;
        if entry.msl == 1 {
            return Ok(()); // unlimited
        }
        entry.opened_at = Some(Utc::now());
        Ok(())
    }

    pub fn is_expired(&self, part_id: &str) -> bool {
        let Some(entry) = self.entries.get(part_id) else {
            return false;
        };
        if entry.msl == 1 || entry.floor_life_hours.is_none() || entry.opened_at.is_none() {
            return false;
        }
        let opened = entry.opened_at.unwrap();
        let hours = entry.floor_life_hours.unwrap();
        Utc::now() > opened + Duration::hours(hours)
    }

    pub fn remaining_hours(&self, part_id: &str) -> Option<i64> {
        let entry = self.entries.get(part_id)?;
        if entry.msl == 1 || entry.opened_at.is_none() || entry.floor_life_hours.is_none() {
            return None;
        }
        let opened = entry.opened_at.unwrap();
        let limit = entry.floor_life_hours.unwrap();
        let elapsed = (Utc::now() - opened).num_hours();
        Some((limit - elapsed).max(0))
    }

    pub fn consume(&mut self, part_id: &str, amount: i32) -> Result<(), &'static str> {
        if self.is_expired(part_id) {
            return Err("Part has exceeded floor life — bake required");
        }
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
    fn msl1_never_expires() {
        let mut ledger = MaterialLedger::new();
        ledger.set("R1", 100, 1);
        ledger.open("R1").unwrap();
        assert!(!ledger.is_expired("R1"));
    }

    #[test]
    fn consume_blocks_expired() {
        let mut ledger = MaterialLedger::new();
        ledger.set("IC1", 10, 6);
        // simulate already opened long ago by manually setting
        if let Some(e) = ledger.entries.get_mut("IC1") {
            e.opened_at = Some(Utc::now() - Duration::hours(48));
        }
        assert!(ledger.is_expired("IC1"));
        assert!(ledger.consume("IC1", 1).is_err());
    }
}
