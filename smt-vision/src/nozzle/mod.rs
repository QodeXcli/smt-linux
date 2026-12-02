//! Enterprise Nozzle Management

use serde::{Serialize, Deserialize};
use std::collections::HashMap;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Nozzle {
    pub id: u32,
    pub type_name: String,
    pub health: f32,
    pub cycles: u64,
}

#[derive(Debug, Default, Serialize, Deserialize)]
pub struct NozzleBank {
    nozzles: HashMap<u32, Nozzle>,
}

impl NozzleBank {
    pub fn new() -> Self {
        let mut bank = Self::default();
        for id in 1..=8 {
            let type_name = if id <= 3 { "small" } else if id <= 5 { "medium" } else { "large" };
            bank.nozzles.insert(id, Nozzle {
                id,
                type_name: type_name.into(),
                health: 1.0,
                cycles: 0,
            });
        }
        bank
    }

    pub fn get(&self, id: u32) -> Option<&Nozzle> {
        self.nozzles.get(&id)
    }

    pub fn record_cycle(&mut self, id: u32) {
        if let Some(n) = self.nozzles.get_mut(&id) {
            n.cycles += 1;
            n.health = (n.health - 0.0001).max(0.0);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tracks_cycles() {
        let mut bank = NozzleBank::new();
        bank.record_cycle(1);
        assert_eq!(bank.get(1).unwrap().cycles, 1);
        assert!(bank.get(1).unwrap().health < 1.0);
    }
}
