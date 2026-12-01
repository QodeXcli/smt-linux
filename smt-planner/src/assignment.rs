//! Automatic Feeder and Nozzle Assignment with physical reach constraints.
//!
//! The multi-nozzle head is wide:
//! - Nozzles 4–8 cannot reach the extreme left feeders (feeder 1 and nearby).
//! - Nozzles 1–3 cannot reach the extreme right feeders (37–40 and nearby).
//!
//! Assignment respects these mechanical limits.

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
    pub reachable: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LoadingPlan {
    pub assignments: Vec<PartAssignment>,
    pub total_placements: usize,
    pub unique_parts: usize,
    pub complexity_score: f64,
}

pub struct AutoAssigner {
    pub total_feeders: u32,
}

impl AutoAssigner {
    pub fn new() -> Self {
        Self { total_feeders: 80 }
    }

    /// Check if a nozzle can physically reach a feeder slot.
    fn can_reach(nozzle: u32, feeder: u32) -> bool {
        // Extreme left (feeders 1-6): only nozzles 1-3 can reach
        if feeder <= 6 && nozzle >= 4 {
            return false;
        }
        // Extreme right (feeders 37-40 on left bank, or equivalent): only nozzles 6-8
        if (37..=40).contains(&feeder) && nozzle <= 3 {
            return false;
        }
        // Mirror for right bank if numbered 41-80
        if feeder >= 75 && nozzle <= 3 {
            return false;
        }
        if feeder <= 46 && nozzle >= 6 {
            return false;
        }
        true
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
        let mut feeder = 1u32;

        for (part_id, (package, count)) in sorted {
            if feeder > self.total_feeders {
                break;
            }

            let nozzle_type = self.nozzle_for_package(&package);
            let preferred_nozzles = match nozzle_type.as_str() {
                "small" => vec![1, 2, 3],
                "medium" => vec![2, 3, 4, 5],
                _ => vec![6, 7, 8],
            };

            // Find a reachable nozzle for this feeder
            let nozzle_id = preferred_nozzles
                .iter()
                .find(|&&n| Self::can_reach(n, feeder))
                .copied()
                .unwrap_or(preferred_nozzles[0]);

            assignments.push(PartAssignment {
                part_id,
                package,
                count,
                feeder_id: feeder,
                nozzle_id,
                nozzle_type,
                reachable: Self::can_reach(nozzle_id, feeder),
            });

            feeder += 1;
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
