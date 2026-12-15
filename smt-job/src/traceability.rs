//! Production Traceability — industrial level.
//!
//! Indexes by PCB, part, and lot. Supports CSV export and defect correlation.

use serde::{Serialize, Deserialize};
use std::collections::HashMap;
use std::io::{self, Write};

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
    by_lot: HashMap<String, Vec<usize>>,
}

impl TraceabilityStore {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn record(&mut self, trace: PlacementTrace) {
        let idx = self.records.len();
        self.by_pcb.entry(trace.pcb_id.clone()).or_default().push(idx);
        self.by_part.entry(trace.part_id.clone()).or_default().push(idx);
        self.by_lot.entry(trace.lot_id.clone()).or_default().push(idx);
        self.records.push(trace);
    }

    pub fn search_by_pcb(&self, pcb_id: &str) -> Vec<&PlacementTrace> {
        self.by_pcb.get(pcb_id).map(|idxs| idxs.iter().map(|&i| &self.records[i]).collect()).unwrap_or_default()
    }

    pub fn search_by_part(&self, part_id: &str) -> Vec<&PlacementTrace> {
        self.by_part.get(part_id).map(|idxs| idxs.iter().map(|&i| &self.records[i]).collect()).unwrap_or_default()
    }

    pub fn search_by_lot(&self, lot_id: &str) -> Vec<&PlacementTrace> {
        self.by_lot.get(lot_id).map(|idxs| idxs.iter().map(|&i| &self.records[i]).collect()).unwrap_or_default()
    }

    pub fn search_by_time_range(
        &self,
        from: chrono::DateTime<chrono::Utc>,
        to: chrono::DateTime<chrono::Utc>,
    ) -> Vec<&PlacementTrace> {
        self.records.iter().filter(|r| r.timestamp >= from && r.timestamp <= to).collect()
    }

    pub fn defect_rate_by_lot(&self, lot_id: &str) -> f64 {
        let records = self.search_by_lot(lot_id);
        if records.is_empty() {
            return 0.0;
        }
        let defects = records.iter().filter(|r| r.result == PlacementResult::Rejected).count();
        defects as f64 / records.len() as f64
    }

    pub fn export_csv<W: Write>(&self, mut writer: W) -> io::Result<()> {
        writeln!(writer, "pcb_id,ref_des,part_id,lot_id,feeder_id,nozzle_id,timestamp,result")?;
        for r in &self.records {
            writeln!(
                writer,
                "{},{},{},{},{},{},{},{:?}",
                r.pcb_id, r.ref_des, r.part_id, r.lot_id, r.feeder_id, r.nozzle_id, r.timestamp, r.result
            )?;
        }
        Ok(())
    }

    pub fn total_records(&self) -> usize {
        self.records.len()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tracks_defect_rate_by_lot() {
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
            result: PlacementResult::Rejected,
        });
        store.record(PlacementTrace {
            pcb_id: "PCB002".into(),
            ref_des: "R2".into(),
            part_id: "0402-10K".into(),
            lot_id: "LOT123".into(),
            feeder_id: 5,
            nozzle_id: 1,
            timestamp: chrono::Utc::now(),
            image_ref: None,
            result: PlacementResult::Ok,
        });
        assert!((store.defect_rate_by_lot("LOT123") - 0.5).abs() < 1e-6);
    }
}
