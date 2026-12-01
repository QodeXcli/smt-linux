//! Automatic Feeder and Nozzle Assignment with side constraints.
//!
//! Left bank (feeders 1-40): nozzles 1-3 preferred for feeders 1-6.
//! Right bank (feeders 41-80): nozzles 6-8 preferred.
//! Total 80 feeders, 40 per side.

use std::collections::HashMap;
use serde::{Serialize, Deserialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PlacementRef {
    pub ref_des: String,
    pub part_id: String,
    pub package: String,
    pub x_mm: f64,
    pub y_mm: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PartAssignment {
    pub part_id: String,
    pub package: String,
    pub count: usize,
    pub feeder_id: u32,
    pub nozzle_id: u32,
    pub nozzle_type: String,
    pub side: String, // "left" or "right"
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LoadingPlan {
    pub assignments: Vec<PartAssignment>,
    pub total_placements: usize,
    pub unique_parts: usize,
    pub complexity_score: f64,
}

pub struct AutoAssigner {
    pub total_feeders: u32, // 80
    pub left_nozzles: Vec<u32>,  // 1,2,3
    pub right_nozzles: Vec<u32>, // 6,7,8
}

impl AutoAssigner {
    pub fn new() -> Self {
        Self {
            total_feeders: 80,
            left_nozzles: vec![1, 2, 3],
            right_nozzles: vec![6, 7, 8],
        }
    }

    pub fn assign(&self, placements: &[PlacementRef]) -> LoadingPlan {
        let mut groups: HashMap<String, (String, usize)> = HashMap::new();

        for p in placements {
            let entry = groups.entry(p.part_id.clone()).or_insert((p.package.clone(), 0));
            entry.1 += 1;
        }

        let mut sorted: Vec<_> = groups.into_iter().collect();
        sorted.sort_by(|a, b| b.1 .1.cmp(&a.1 .1));

        let mut assignments = Vec::new();
        let mut left_feeder = 1u32;
        let mut right_feeder = 41u32;

        for (part_id, (package, count)) in sorted {
            let nozzle_type = self.nozzle_for_package(&package);
            let prefer_left = nozzle_type == "small" || nozzle_type == "medium";

            let (feeder_id, nozzle_id, side) = if prefer_left && left_feeder <= 40 {
                let nozzle = self.left_nozzles[(left_feeder as usize - 1) % self.left_nozzles.len()];
                let f = left_feeder;
                left_feeder += 1;
                (f, nozzle, "left")
            } else if right_feeder <= 80 {
                let nozzle = self.right_nozzles[(right_feeder as usize - 41) % self.right_nozzles.len()];
                let f = right_feeder;
                right_feeder += 1;
                (f, nozzle, "right")
            } else {
                break;
            };

            // Extra constraint: feeders 1-6 only nozzles 1-3
            let final_nozzle = if feeder_id <= 6 {
                self.left_nozzles[(feeder_id as usize - 1) % 3]
            } else if feeder_id >= 75 {
                self.right_nozzles[(feeder_id as usize - 75) % 3]
            } else {
                nozzle_id
            };

            assignments.push(PartAssignment {
                part_id,
                package,
                count,
                feeder_id,
                nozzle_id: final_nozzle,
                nozzle_type,
                side: side.into(),
            });
        }

        let complexity = (placements.len() as f64).sqrt() * (sorted.len() as f64).ln_1p();

        LoadingPlan {
            assignments,
            total_placements: placements.len(),
            unique_parts: sorted.len(),
            complexity_score: complexity,
        }
    }

    fn nozzle_for_package(&self, package: &str) -> String {
        let p = package.to_lowercase();
        if p.contains("0201") || p.contains("0402") {
            "small".into()
        } else if p.contains("0603") || p.contains("0805") || p.contains("1206") {
            "medium".into()
        } else {
            "large".into()
        }
    }
}

impl Default for AutoAssigner {
    fn default() -> Self {
        Self::new()
    }
}
