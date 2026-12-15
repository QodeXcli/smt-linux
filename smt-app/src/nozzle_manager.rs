//! Nozzle Management — industrial nozzle inventory and health tracking.
//!
//! Tracks which nozzles are available, their health, and current assignment.
//! Used by AutoAssigner and Production Control.

use serde::{Deserialize, Serialize};
use std::collections::HashMap;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum NozzleHealth {
    Good,
    Warning,
    Failed,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Nozzle {
    pub id: u32,
    pub size_class: String,
    pub health: NozzleHealth,
    pub pick_count: u64,
    pub assigned_feeder: Option<u32>,
}

#[derive(Debug, Clone, Default)]
pub struct NozzleManager {
    nozzles: HashMap<u32, Nozzle>,
}

impl NozzleManager {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn register_standard_head(&mut self) {
        let classes = [
            (1, "small"),
            (2, "small"),
            (3, "medium"),
            (4, "medium"),
            (5, "large"),
            (6, "large"),
            (7, "large"),
            (8, "large"),
        ];
        for (id, class) in classes {
            self.nozzles.insert(
                id,
                Nozzle {
                    id,
                    size_class: class.into(),
                    health: NozzleHealth::Good,
                    pick_count: 0,
                    assigned_feeder: None,
                },
            );
        }
    }

    pub fn get(&self, id: u32) -> Option<&Nozzle> {
        self.nozzles.get(&id)
    }

    pub fn available_for_class(&self, class: &str) -> Vec<u32> {
        self.nozzles
            .values()
            .filter(|n| n.size_class == class && n.health == NozzleHealth::Good)
            .map(|n| n.id)
            .collect()
    }

    pub fn record_pick(&mut self, id: u32) {
        if let Some(n) = self.nozzles.get_mut(&id) {
            n.pick_count += 1;
            if n.pick_count > 50_000 {
                n.health = NozzleHealth::Warning;
            }
            if n.pick_count > 100_000 {
                n.health = NozzleHealth::Failed;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn standard_head_has_eight_nozzles() {
        let mut mgr = NozzleManager::new();
        mgr.register_standard_head();
        assert_eq!(mgr.nozzles.len(), 8);
        assert!(mgr.available_for_class("small").contains(&1));
    }
}
