//! The records the calibration store keeps: per-feeder pick-point corrections,
//! per-(feeder, head) pick depths, and the statuses `diagnose` reports. All of
//! them carry their provenance (`measured_at`, `measured_by`, the part/package
//! they were measured for) because a calibration is only true for what it was
//! measured against.
//!
//! There is deliberately no frame offset in this module: the vendor origin is
//! exactly the machine origin (owner-confirmed 2026-11-30), so the feeder
//! table XYs are used as-is and the only XY correction is the per-slot
//! measured delta.

use serde::{Deserialize, Serialize};

/// The identity of a loaded feeder: the part and package the job file says is
/// in the slot. A correction or depth is only valid for the identity it was
/// measured with; a change invalidates it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FeederIdentity {
    /// The part loaded in this feeder, e.g. `R4K7`.
    pub part: String,
    /// The package/footprint of the loaded part, e.g. `0201`.
    pub package: String,
}

/// Per-slot measured pick-point correction: table XY + this delta = the
/// measured pick point for this feeder.
///
/// The delta is a pure per-slot correction — tape seating, slot wear — not a
/// frame shift: the vendor origin is the machine origin, so the table XYs are
/// used as-is and there is no global offset to absorb.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct FeederCorrection {
    /// 1-based feeder number.
    pub feeder: u8,
    /// Measured X delta, millimetres (measured − table).
    pub dx_mm: f64,
    /// Measured Y delta, millimetres.
    pub dy_mm: f64,
    /// The part loaded when measured — a change invalidates this correction.
    pub part: String,
    /// The package loaded when measured.
    pub package: String,
    /// Unix time in milliseconds when measured.
    pub measured_at_unix_ms: u64,
    /// Who/what measured it, e.g. `teach-feeder`.
    pub measured_by: String,
}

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

/// Taught pick depth: the Z motor steps one head descends to at one feeder.
///
/// # Granularity — per (feeder, head), not per nozzle type
///
/// The only directly measured quantity is "this head, at this feeder, with
/// this part, gripped at Z steps N". Tape pocket depth varies by part/tape,
/// tip length varies by nozzle — neither factor alone determines the depth,
/// and no data in the repo separates them. So the depth is stored per
/// (feeder, head) pair, with the fitted nozzle type recorded on it: a nozzle
/// swap on that head invalidates it. If the machine later shows that depths
/// are identical across feeders for one head (same tape family, same tip),
/// a per-head summary can be derived from these records — but the records
/// themselves stay per-pair, because that is what was measured.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PickDepth {
    /// 1-based feeder number.
    pub feeder: u8,
    /// Head position 1..=12 — the Z lift that descends.
    pub head: u8,
    /// Nozzle type fitted on that head when taught (`NozzleId`, e.g. 501/503/
    /// 505). `None` when the teach did not know it. A different fitted nozzle
    /// invalidates this depth.
    pub nozzle_id: Option<u16>,
    /// The Z motor steps the head descends to at this feeder to pick.
    pub pick_z_steps: i64,
    /// The safe/travel Z the head parks at for this feeder, motor steps.
    /// The teach always returns here before moving the gantry.
    pub safe_z_steps: i64,
    /// How the pick was verified.
    pub verified_by: PickVerification,
    /// The part loaded when taught — a change invalidates this depth.
    pub part: String,
    /// The package loaded when taught.
    pub package: String,
    /// Unix time in milliseconds when measured.
    pub measured_at_unix_ms: u64,
    /// Who/what measured it, e.g. `teach-depth`.
    pub measured_by: String,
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
    /// The nozzle fitted on this head differs from the one the depth was
    /// taught with — re-teach before picking.
    NozzleChanged,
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
