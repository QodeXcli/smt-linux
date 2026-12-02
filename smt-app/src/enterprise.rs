//! Enterprise orchestration layer.
//!
//! Wires Yamaha-style modules (traceability, dashboard, M2M, line monitor,
//! remaining counter, nozzle health) into the live production path without
//! modifying the safety-critical Supervisor cycle.

use smt_job::traceability::{PlacementTrace, PlacementResult, TraceabilityStore};
use smt_job::remaining_counter::{FeederInventory, RemainingCounter, StockAlert};
use smt_supervisor::m2m_feedback::{AoiDefect, M2mFeedback, SpiOffset};
use smt_supervisor::line_monitor::{LineMonitor, LineStatus};
use crate::dashboard::ProductionDashboard;
use crate::nozzle_health::NozzleHealthMonitor;

/// Enterprise state that sits alongside the core supervisor.
#[derive(Debug)]
pub struct EnterpriseOrchestrator {
    pub traceability: TraceabilityStore,
    pub remaining: RemainingCounter,
    pub m2m: M2mFeedback,
    pub line: LineMonitor,
    pub dashboard: ProductionDashboard,
    pub nozzles: NozzleHealthMonitor,
}

impl EnterpriseOrchestrator {
    pub fn new(ideal_cycle_s: f64) -> Self {
        Self {
            traceability: TraceabilityStore::new(),
            remaining: RemainingCounter::new(),
            m2m: M2mFeedback::new(),
            line: LineMonitor::new(ideal_cycle_s),
            dashboard: ProductionDashboard::new(),
            nozzles: NozzleHealthMonitor::new(),
        }
    }

    /// Record a completed placement into all relevant enterprise modules.
    pub fn record_placement(
        &mut self,
        pcb_id: &str,
        ref_des: &str,
        part_id: &str,
        lot_id: &str,
        feeder_id: u32,
        nozzle_id: u32,
        success: bool,
        cycle_time_s: f64,
    ) {
        let result = if success { PlacementResult::Ok } else { PlacementResult::Rejected };

        self.traceability.record(PlacementTrace {
            pcb_id: pcb_id.into(),
            ref_des: ref_des.into(),
            part_id: part_id.into(),
            lot_id: lot_id.into(),
            feeder_id,
            nozzle_id,
            timestamp: chrono::Utc::now(),
            image_ref: None,
            result,
        });

        if let Some(alert) = self.remaining.consume(feeder_id, 1) {
            if alert != StockAlert::Ok {
                // Alert is available for UI/logging; caller can query remaining.alerts()
            }
        }

        self.nozzles.record_pick(nozzle_id, success);

        if success {
            self.dashboard.record_board_complete(cycle_time_s, 1, 0);
        } else {
            self.dashboard.record_board_failed();
        }

        self.line.record_board(pcb_id, cycle_time_s);
    }

    /// Record an SPI offset for closed-loop printer correction.
    pub fn record_spi(&mut self, board_id: &str, dx: f64, dy: f64) {
        self.m2m.record_spi_offset(SpiOffset {
            board_id: board_id.into(),
            dx_mm: dx,
            dy_mm: dy,
            rotation_deg: 0.0,
            timestamp: chrono::Utc::now(),
        });
    }

    /// Record an AOI defect for head identification.
    pub fn record_aoi(&mut self, board_id: &str, ref_des: &str, defect_type: &str, head_id: Option<u32>) {
        self.m2m.record_aoi_defect(AoiDefect {
            board_id: board_id.into(),
            ref_des: ref_des.into(),
            defect_type: defect_type.into(),
            offset_mm: (0.0, 0.0),
            head_id,
            timestamp: chrono::Utc::now(),
        });
    }

    /// Set feeder inventory for remaining-counter tracking.
    pub fn set_feeder_inventory(&mut self, inv: FeederInventory) {
        self.remaining.set_feeder(inv);
    }

    /// Start a production program on the line monitor.
    pub fn start_program(&mut self, program_id: &str) {
        self.line.start_program(program_id);
    }

    /// Current line status.
    pub fn line_status(&self) -> LineStatus {
        self.line.status
    }

    /// Suggested printer correction from recent SPI offsets, if confident.
    pub fn printer_correction(&self) -> Option<(f64, f64, f64)> {
        self.m2m.suggested_printer_correction().map(|c| (c.dx_mm, c.dy_mm, c.confidence))
    }

    /// Feeders that need replenishment, ordered by urgency.
    pub fn replenish_priority(&self) -> Vec<(u32, f64)> {
        self.remaining.replenish_priority().into_iter().map(|p| (p.feeder_id, p.estimated_hours_left)).collect()
    }

    /// Nozzles that need attention.
    pub fn nozzles_needing_attention(&self) -> usize {
        self.nozzles.needs_attention().len()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn records_placement_into_all_modules() {
        let mut orch = EnterpriseOrchestrator::new(45.0);
        orch.start_program("PROG1");
        orch.set_feeder_inventory(FeederInventory {
            feeder_id: 5,
            part_id: "0402".into(),
            remaining: 100,
            low_threshold: 20,
            critical_threshold: 5,
            consumption_per_hour: 60.0,
        });
        orch.record_placement("PCB1", "R1", "0402", "LOT1", 5, 1, true, 42.0);
        assert_eq!(orch.traceability.total_records(), 1);
        assert_eq!(orch.line.boards_this_hour, 1);
        assert_eq!(orch.nozzles_needing_attention(), 0);
    }
}
