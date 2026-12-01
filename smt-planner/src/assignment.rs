//! Automatic Feeder and Nozzle Assignment
//!
//! Analyzes placements from pick-and-place.csv and assigns feeder slots
//! and nozzle types based on part package, quantity, and board complexity.
//! The result is a clear loading plan for the operator.

use std::collections::HashMap;
use serde::{Serialize, Deserialize};

/// A single placement from the CSV (simplified for assignment).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PlacementRef {
    pub ref_des: String,
    pub part_id: String,
    pub package: String, // e.g. "0402", "0603", "SOIC-8"
    pub x_mm: f64,
    pub y_mm: f64,
}

/// Assigned feeder and nozzle for a part group.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PartAssignment {
    pub part_id: String,
    pub package: String,
    pub count: usize,
    pub feeder_id: u32,
    pub nozzle_id: u32,
    pub nozzle_type: String, // "small", "medium", "large"
}

/// Full loading plan for the operator.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LoadingPlan {
    pub assignments: Vec<PartAssignment>,
    pub total_placements: usize,
    pub unique_parts: usize,
    pub complexity_score: f64,
}

/// Automatic assigner.
pub struct AutoAssigner {
    pub available_feeders: u32,
    pub available_nozzles: Vec<(u32, String)>, // (id, type)
}

impl AutoAssigner {
    pub fn new(feeders: u32) -> Self {
        Self {
            available_feeders: feeders,
            available_nozzles: vec![
                (1, "small".into()),
                (2, "medium".into()),
                (3, "large".into()),
            ],
        }
    }

    /// Assign feeders and nozzles based on board complexity.
    pub fn assign(&self, placements: &[PlacementRef]) -> LoadingPlan {
        let mut groups: HashMap<String, (String, usize)> = HashMap::new();

        for p in placements {
            let entry = groups.entry(p.part_id.clone()).or_insert((p.package.clone(), 0));
            entry.1 += 1;
        }

        let mut sorted: Vec<_> = groups.into_iter().collect();
        // Prefer high-count parts for better feeder positions
        sorted.sort_by(|a, b| b.1 .1.cmp(&a.1 .1));

        let mut assignments = Vec::new();
        let mut feeder = 1u32;

        for (part_id, (package, count)) in sorted {
            if feeder > self.available_feeders {
                break;
            }

            let nozzle_type = self.nozzle_for_package(&package);
            let nozzle_id = self.available_nozzles
                .iter()
                .find(|(_, t)| t == &nozzle_type)
                .map(|(id, _)| *id)
                .unwrap_or(1);

            assignments.push(PartAssignment {
                part_id,
                package,
                count,
                feeder_id: feeder,
                nozzle_id,
                nozzle_type,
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn assigns_high_count_first() {
        let placements = vec![
            PlacementRef { ref_des: "R1".into(), part_id: "10k".into(), package: "0402".into(), x_mm: 1.0, y_mm: 1.0 },
            PlacementRef { ref_des: "R2".into(), part_id: "10k".into(), package: "0402".into(), x_mm: 2.0, y_mm: 1.0 },
            PlacementRef { ref_des: "C1".into(), part_id: "100n".into(), package: "0603".into(), x_mm: 3.0, y_mm: 1.0 },
        ];
        let assigner = AutoAssigner::new(20);
        let plan = assigner.assign(&placements);
        assert_eq!(plan.assignments[0].part_id, "10k");
        assert_eq!(plan.assignments[0].nozzle_type, "small");
        assert_eq!(plan.assignments[1].nozzle_type, "medium");
    }
}
