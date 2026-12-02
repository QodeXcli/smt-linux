//! LED Rank Management — Yamaha YSUP style.
//!
//! Ensures the correct LED bin/rank is mounted for each reference designator.

use serde::{Serialize, Deserialize};
use std::collections::HashMap;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LedRankRequirement {
    pub ref_des: String,
    pub required_rank: String,
    pub part_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LedReel {
    pub lot_id: String,
    pub part_id: String,
    pub rank: String,
    pub quantity: u32,
}

#[derive(Debug, Default)]
pub struct LedRankManager {
    requirements: HashMap<String, LedRankRequirement>,
    reels: HashMap<String, LedReel>,
}

impl LedRankManager {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn set_requirement(&mut self, req: LedRankRequirement) {
        self.requirements.insert(req.ref_des.clone(), req);
    }

    pub fn register_reel(&mut self, reel: LedReel) {
        self.reels.insert(reel.lot_id.clone(), reel);
    }

    pub fn verify(&self, ref_des: &str, lot_id: &str) -> Result<(), String> {
        let req = self.requirements.get(ref_des)
            .ok_or_else(|| format!("No rank requirement for {ref_des}"))?;
        let reel = self.reels.get(lot_id)
            .ok_or_else(|| format!("Reel {lot_id} not registered"))?;
        if reel.rank != req.required_rank {
            return Err(format!(
                "Rank mismatch: {ref_des} requires {}, reel has {}",
                req.required_rank, reel.rank
            ));
        }
        if reel.part_id != req.part_id {
            return Err(format!("Part mismatch for {ref_des}"));
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_wrong_rank() {
        let mut mgr = LedRankManager::new();
        mgr.set_requirement(LedRankRequirement {
            ref_des: "D1".into(),
            required_rank: "A".into(),
            part_id: "LED-0402".into(),
        });
        mgr.register_reel(LedReel {
            lot_id: "LOT1".into(),
            part_id: "LED-0402".into(),
            rank: "B".into(),
            quantity: 1000,
        });
        assert!(mgr.verify("D1", "LOT1").is_err());
    }
}
