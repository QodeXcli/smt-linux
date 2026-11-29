//! The statuses `diagnose` reports for (feeder, head) pairs, and how a pick
//! depth was verified during a teach.
//!
//! The live calibration state itself lives in
//! [`smt_contract::feeder_bank::FeederBank`] (persisted in SQLite by
//! [`crate::bank_store`]); this module only carries the read-side diagnosis
//! and the teach provenance. There is deliberately no frame offset anywhere:
//! the vendor origin is exactly the machine origin (owner-confirmed
//! 2026-11-30), so the feeder table XYs are used as-is and the only XY
//! correction is the per-slot measured pick point.

use serde::{Deserialize, Serialize};

/// How a pick depth was verified.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum PickVerification {
    /// Vacuum switch at single-head breadth confirmed seating
    /// (`SwitchVerdict::SeatedConfirmed`) — per-part authoritative.
    Vacuum,
    /// Bottom-camera tip check found the part on the nozzle after the pick.
    Camera,
    /// Both: vacuum confirmed the seat and the camera confirmed the part.
    VacuumAndCamera,
}

/// Why a (feeder, head) pair can or cannot be picked.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CalibrationStatus {
    /// Calibrated pick point and pick depth, for the part/package now loaded.
    Calibrated,
    /// No measured pick point for this feeder.
    FeederUnmeasured,
    /// Feeder measured, but no pick depth taught for this head at this feeder.
    DepthUntaught,
    /// The part/package now loaded differs from what the correction or the
    /// depth was measured for — re-teach before picking.
    PartChanged,
    /// The slot's calibration was invalidated (feeder swapped, reel
    /// reloaded, bounce, consecutive failures, operator request) — re-teach
    /// before picking.
    Invalidated,
    /// The feeder slot is empty in the job (no part/package loaded).
    FeederEmpty,
}

/// One (feeder, head) pair's calibration state, for `diagnose`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FeederDiagnosis {
    /// 1-based feeder number.
    pub feeder: u8,
    /// Head position 1..=12.
    pub head: u8,
    /// The part the job says is loaded (empty when the slot is unloaded).
    pub part: String,
    /// The package the job says is loaded.
    pub package: String,
    /// This pair's state.
    pub status: CalibrationStatus,
}
