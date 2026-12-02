//! Production Traceability — Yamaha T-TOOL style.
//!
//! Records every placement with component lot, feeder, nozzle, and timestamp.
//! Supports history search by PCB ID, part ID, or time range.

use serde::{Serialize, Deserialize};
use std::collections::HashMap;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PlacementTrace {
    pub pcb_id: String,
    pub ref_des: String,
    pub part_id: String,
    pub lot_id: String,
    pub feeder_id: u32,
    pub nozzle_id: u32,
    pub timestamp: chrono::DateTime<chrono::Utc>,
    pub image_ref: Option<String>,
    pub result: PlacementResult,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum PlacementResult {
    Ok,
    Rejected,
    Skipped,
}

#[derive(Debug, Default)]
pub struct TraceabilityStore {
    records: Vec<PlacementTrace>,
    by_pcb: HashMap<String, Vec<usize>>,
    by_part: HashMap<String, Vec<usize>>,
}

impl TraceabilityStore {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn record(&mut self, trace: PlacementTrace) {
        let idx = self.records.len();
        self.by_pcb.entry(trace.pcb_id.clone()).or_default().push(idx);
        self.by_part.entry(trace.part_id.clone()).or_default().push(idx);
        self.records.push(trace);
    }

    pub fn search_by_pcb(&self, pcb_id: &str) -> Vec<&PlacementTrace> {
        self.by_pcb
            .get(pcb_id)
            .map(|idxs| idxs.iter().map(|&i| &self.records[i]).collect())
            .unwrap_or_default()
    }

    pub fn search_by_part(&self, part_id: &str) -> Vec<&PlacementTrace> {
        self.by_part
            .get(part_id)
            .map(|idxs| idxs.iter().map(|&i| &self.records[i]).collect())
            .unwrap_or_default()
    }

    pub fn search_by_time_range(
        &self,
        from: chrono::DateTime<chrono::Utc>,
        to: chrono::DateTime<chrono::Utc>,
    ) -> Vec<&PlacementTrace> {
        self.records
            .iter()
            .filter(|r| r.timestamp >= from && r.timestamp <= to)
            .collect()
    }

    pub fn total_records(&self) -> usize {
        self.records.len()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn records_and_searches() {
        let mut store = TraceabilityStore::new();
        store.record(PlacementTrace {
            pcb_id: "PCB001".into(),
            ref_des: "R1".into(),
            part_id: "0402-10K".into(),
            lot_id: "LOT123".into(),
            feeder_id: 5,
            nozzle_id: 1,
            timestamp: chrono::Utc::now(),
            image_ref: None,
            result: PlacementResult::Ok,
        });
        assert_eq!(store.search_by_pcb("PCB001").len(), 1);
        assert_eq!(store.search_by_part("0402-10K").len(), 1);
    }
}
