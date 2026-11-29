//! Feeder↔nozzle calibration: the machine's feeder positions and nozzle pick
//! depths, measured on the machine, stored with their provenance, and applied
//! to the fetch sequence — or refused honestly when they are missing.
//!
//! # Why this crate exists
//!
//! The vendor feeder table (`fdsj.txt`, via `smt-migration`) and the job's
//! per-job snapshot (`smt-job`) carry feeder XY positions, but they say nothing
//! about how far down a nozzle must come to pick, and nothing about whether a
//! feeder's stored position is where its tape actually sits. Two gaps:
//!
//! 1. **Per-feeder measured pick point** ([`feeder_teach`]): move the gantry
//!    to the table XY, image the feeder's pick point, record the measured
//!    delta. The correction is bound to the part/package loaded when it was
//!    measured — a feeder change invalidates it.
//! 2. **Pick depth per nozzle** ([`pick_depth`]): descend in small steps from
//!    the safe height, verify the pick (vacuum switch at single-head breadth,
//!    and/or the bottom-camera tip check), record the depth. The head board
//!    enforces **no** travel limit, so the host soft limit is the only
//!    protection: every Z target is bounds-checked against
//!    [`smt_vision::frame::StepFocusAxis::soft_limits_steps`].
//!
//! # No frame offset — the vendor origin is the machine origin
//!
//! There is deliberately **no** frame-offset check and no global XY correction
//! in this crate. The vendor origin is exactly the machine origin
//! (owner-confirmed 2026-11-30: precise, without a micron of error), so the
//! feeder table XYs are used as-is. The only XY correction is the per-slot
//! measured delta from [`feeder_teach`] — tape seating and slot wear, not a
//! frame shift.
//!
//! # The store ([`store`])
//!
//! A versioned JSON file plus an append-only JSONL audit log — chosen over the
//! SQLite `settings.rs` pattern because calibration data is tiny (≤ 80 slots +
//! 12 heads), must be human-readable on the host as a safety record, and is
//! diffable in version control. The store refuses a corrupt file rather than
//! guessing, and records nothing without an audit line.
//!
//! # Honest refusal ([`fetch_cal`])
//!
//! `apply_calibration` rewrites a [`smt_job::fetch::PickSequence`] with
//! calibrated pick points and depths. A step whose feeder is unmeasured, whose
//! depth is untaught, or whose part changed is refused — all three pick fields
//! to `None`, the step kept in the sequence — never run on stale table
//! coordinates. `diagnose` reports every (feeder, head) pair's state so the
//! operator can see what is missing.
//!
//! # ⚠ Safety
//!
//! The teach routines move a real nozzle toward a real feeder tape. The head
//! board enforces no travel limit; the only protection is the host soft limit
//! and the small descent steps. Nothing here makes a safety decision (Axiom
//! A2): the routines refuse and report; the operator and the E-stop remain the
//! safety layer. See `docs/SAFETY-RESIDUALS.md` 2026-11-29.

pub mod axis;
pub mod feeder_teach;
pub mod fetch_cal;
pub mod measurer;
pub mod pick_depth;
pub mod store;
pub mod types;

pub use axis::{RouterStepAxis, RouterValves};
pub use feeder_teach::{teach_feeder, FeederTeachConfig};
pub use fetch_cal::{apply_calibration, diagnose};
pub use measurer::{FeederAdvancer, PositionMeasurer, TipChecker, VacuumProbe, ValveControl};
pub use pick_depth::{
    teach_pick_depth, PickDepthConfig, PickDepthOutcome, PickDepthTeach, VacuumSeam,
};
pub use store::{CalibrationError, CalibrationStore};
pub use types::{
    CalibrationStatus, FeederCorrection, FeederDiagnosis, FeederIdentity, PickDepth,
    PickVerification,
};
