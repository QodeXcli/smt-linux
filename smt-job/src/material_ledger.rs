//! Structured Material Ledger — full enterprise inventory tracking.
//!
//! Upgrades the previous partial material handling. Tracks:
//! - current stock per part
//! - remaining after planned consumption
//! - MSL (moisture sensitivity level) expiry
//! - shortfalls

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;

/// One material entry.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MaterialEntry {
    pub part_id: String,
    pub package: String,
    /// Current stock count.
    pub stock: u32,
    /// Planned consumption for the current job.
    pub planned: u32,
    /// MSL level (1-6). None if not moisture-sensitive.
    pub msl: Option<u8>,
    /// Expiry time if MSL applies.
    pub msl_expiry: Option<DateTime<Utc>>,
}

impl MaterialEntry {
    pub fn new(part_id: &str, package: &str, stock: u32) -> Self {
        Self {
            part_id: part_id.into(),
            package: package.into(),
            stock,
            planned: 0,
            msl: None,
            msl_expiry: None,
        }
    }

    /// Remaining after planned consumption.
    pub fn remaining(&self) -> i32 {
        self.stock as i32 - self.planned as i32
    }

    /// True if stock is insufficient for planned consumption.
    pub fn is_short(&self) -> bool {
        self.remaining() < 0
    }

    /// True if MSL has expired.
    pub fn is_msl_expired(&self) -> bool {
        self.msl_expiry.map(|t| t < Utc::now()).unwrap_or(false)
    }
}

/// Material ledger.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct MaterialLedger {
    entries: HashMap<String, MaterialEntry>,
}

impl MaterialLedger {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn add(&mut self, entry: MaterialEntry) {
        self.entries.insert(entry.part_id.clone(), entry);
    }

    pub fn get(&self, part_id: &str) -> Option<&MaterialEntry> {
        self.entries.get(part_id)
    }

    /// Set planned consumption for a part.
    pub fn set_planned(&mut self, part_id: &str, planned: u32) {
        if let Some(e) = self.entries.get_mut(part_id) {
            e.planned = planned;
        }
    }

    /// All parts that are short.
    pub fn shortfalls(&self) -> Vec<&MaterialEntry> {
        self.entries.values().filter(|e| e.is_short()).collect()
    }

    /// All parts with expired MSL.
    pub fn msl_expired(&self) -> Vec<&MaterialEntry> {
        self.entries.values().filter(|e| e.is_msl_expired()).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_shortfall() {
        let mut ledger = MaterialLedger::new();
        ledger.add(MaterialEntry::new("R10K", "0402", 100));
        ledger.set_planned("R10K", 150);
        assert!(ledger.get("R10K").unwrap().is_short());
        assert_eq!(ledger.shortfalls().len(), 1);
    }

    #[test]
    fn no_shortfall_when_sufficient() {
        let mut ledger = MaterialLedger::new();
        ledger.add(MaterialEntry::new("C100n", "0603", 500));
        ledger.set_planned("C100n", 200);
        assert!(!ledger.get("C100n").unwrap().is_short());
        assert!(ledger.shortfalls().is_empty());
    }
}
