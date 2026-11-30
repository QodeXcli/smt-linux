//! Feeder↔nozzle calibration: measured pick points and taught pick depths,
//! wired into the fetch sequence and gated before any job arms.
//!
//! # One source of truth
//!
//! The live calibration state is a [`FeederBank`](smt_contract::feeder_bank::FeederBank)
//! persisted in SQLite through [`BankStore`] (the `smt-vision` settings
//! store, SCHEMA_VERSION 2). The JSON `calibration.json` + `.audit.jsonl`
//! store of the previous step is **retired and removed**: no taught data
//! ever lived in it — every store started empty and every machine run refused
//! until taught — so there is nothing to migrate. The CLI's `--store` now
//! takes the SQLite path (default `./calibration.db`).
//!
//! # What is calibrated, and what is not
//!
//! - **Frame:** there is none. The vendor origin is exactly the machine
//!   origin (owner-confirmed 2026-11-30), so the feeder table XYs are used
//!   as-is. The only XY correction is the per-slot measured pick point.
//! - **Pick point:** per feeder, measured by [`teach_feeder`] (top camera,
//!   with a feeder advance + pocket check). Bound to the part/package loaded
//!   when measured; a feeder swap or reel reload invalidates it.
//! - **Pick depth:** per (feeder, head) pair, taught by [`teach_pick_depth`]
//!   in motor steps — no mm factor anywhere. The depth carries a hard
//!   ceiling (`deepest_safe_steps`); the gate refuses any target deeper than it.
//!   The ceiling is sign-aware: down is decreasing steps on the fitted
//!   machine (descend_sign −1), so the ceiling is a floor in absolute steps.
//! - **Per-head trims:** from bottom-camera focus calibration deltas
//!   (`focus_z_steps[head] − focus_z_steps[ref_head]`) as initial values,
//!   confirmed by a pick test.
//!
//! # Refusal, not guessing
//!
//! A step is pickable only when [`FeederBank::admits`](smt_contract::feeder_bank::FeederBank::admits)
//! passes for its (feeder, head) pair. Anything else refuses the pick —
//! [`apply_calibration`] sets all three pick fields to `None` and counts
//! the refusal, and [`gate_job`] returns the exact list of slots needing
//! calibration before a job may arm. Nothing here ever falls back to the
//! stale table coordinates: the table XYs are the *starting point* for a
//! calibrated pick, never a substitute for one.
//!
//! # Safety
//!
//! - Every Z target is bounds-checked against operator-supplied soft limits
//!   (there is no default — the operator must supply them).
//! - The legacy pick-Z from `fdsj.txt` (`legacy_pick_z_mm`, col6) is
//!   unvalidated legacy data: the head board takes steps and the Z
//!   mm-to-steps factor (claimed 100 pulses/mm) has NOT been ruler-verified,
//!   so it is a seed for the teach procedure only and never drives motion.
//! - On every teach exit the vacuum valve is closed and the head is retracted
//!   to the safe height; a cleanup failure is reported, never swallowed.
//! - Bounce (`jt` on the link) invalidates every slot; three consecutive
//!   pick failures quarantine one (Axiom A9). Both are recorded in the audit
//!   table (Axiom A7).
//!
//! # Verification without the machine
//!
//! Everything here is verified against mocks (HIL tests): the axis is a
//! [`MockStepAxis`](crate::axis::MockStepAxis), the measurer a scripted
//! [`MockMeasurer`](crate::measurer::MockMeasurer), the vacuum a scripted
//! probe. The real numbers — per-slot deltas, pick depths, top-camera scale,
//! Z soft limits, camera-station XYs — can only be measured on the host.

pub mod axis;
pub mod bank_store;
pub mod feeder_teach;
pub mod fetch_cal;
pub mod measurer;
pub mod pick_depth;
pub mod types;

pub use axis::{RouterStepAxis, RouterValves};
pub use bank_store::{apply_bounce_event, record_pick_result, BankStore};
pub use feeder_teach::{teach_feeder, FeederTeachConfig, MeasuredPickPoint};
pub use fetch_cal::{apply_calibration, diagnose, gate_job};
pub use measurer::{FeederAdvancer, PositionMeasurer, TipChecker, VacuumProbe, ValveControl};
pub use pick_depth::{
    teach_pick_depth, PickDepthConfig, PickDepthOutcome, PickDepthTeach, VacuumSeam,
};
pub use types::{CalibrationStatus, FeederDiagnosis, PickVerification};
