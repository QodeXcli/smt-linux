//! # smt-planner
//!
//! Turns a [`smt_job::JobPlan`] and a pick sequence ([`smt_job::fetch::PickSequence`])
//! into a **coordinated, jerk-limited motion program** and, from it, an
//! engineering-unit checkpoint stream. This is the layer between "what to place, and in
//! what order" (smt-job) and "bytes on the wire to the MCU" (smt-link / smt-protocol).
//! It is pure logic: no I/O, no clock, no allocation limits beyond `Vec`.
//!
//! ## What it produces, and what it deliberately does not
//!
//! * [`profile`] — the kinematic core: rest-to-rest velocity profiles for a single
//!   axis, both [`profile::Trapezoidal`] (acceleration-limited) and
//!   [`profile::SCurve`] (jerk-limited, 7-phase). Every profile starts and ends at
//!   rest and never exceeds its velocity or acceleration limit.
//! * [`moves`] — a [`moves::CoordinatedMove`] drives several axes to a target together,
//!   governed by whichever axis takes longest, so the tool follows a straight line in
//!   joint space and all axes arrive together.
//! * [`cycle`] — the pick-and-place cycle for one placement, emitted as ordered
//!   [`program::PlannedOp`]s and **annotated with the contract's
//!   [`smt_contract::pneumatic::PickPhase`]**, so the supervisor drives the *same*
//!   vacuum interlock the contract already defines. The planner does not re-implement
//!   that interlock.
//! * [`checkpoint`] — samples a program into `(t, x, y, z, r)` setpoints in millimetres
//!   and degrees and **seconds**. The conversion to firmware step counts and ticks is a
//!   downstream, calibration-dependent step (steps-per-mm, tick rate) and is **not**
//!   done here — inventing those factors would be a fabricated calibration.
//!
//! ## Honest limits (nothing here is validated on the machine)
//!
//! [`limits::MotionLimits`] carries per-axis velocity / acceleration / jerk ceilings.
//! The real machine's ceilings must be *measured or migrated and validated*; this crate
//! ships only [`limits::MotionLimits::conservative_placeholder`], explicitly marked
//! non-authoritative, so a plan can be built and simulated but a production run must
//! reject an unvalidated limit set. Likewise the pick/place Z depths and settle/purge
//! dwells in [`cycle::CycleParams`] are inputs the caller must supply from validated
//! calibration — the planner invents none.
//!
//! ## ⚠ Safety — nothing here is undone by hardware
//!
//! The machine's E-stop cuts motor power and needs a person to press it; there is no
//! redundant channel, no EDM and no guard interlock (`docs/SAFETY-RESIDUALS.md`). Every
//! valve command and every Z-into-the-board move this planner emits is therefore a
//! software-mediated action that will not be undone if the host, link, or firmware
//! fails — and the E-stop, which does survive that, cuts motors rather than venting a
//! valve or retracting a nozzle. The cycle builder marks each such step, and nothing
//! here may be read as a stop guarantee. The R axis may be open-loop (no encoder); the
//! planner never assumes rotation feedback it cannot have.

// Test code exercises the kinematic invariants by sampling profiles densely and
// indexing the samples; an out-of-bounds index there is a failing test.
#![cfg_attr(test, allow(clippy::indexing_slicing))]

pub mod limits;
pub mod profile;
pub mod slots;

pub mod moves;
pub mod optimize;
pub mod overlap;

pub mod batch;
pub mod checkpoint;
pub mod cycle;
pub mod eligibility;
pub mod execution;
pub mod fiducial;
pub mod planner;
pub mod program;
pub mod reach;

pub use eligibility::{EligibilityMap, EligibilityView, FeederEligibility};
pub use limits::MotionLimits;
pub use optimize::{CostModel, OptimizedRoute, RouteOptimizer};
pub use overlap::{FeederAdvance, OverlapPlan, PickEvent};
pub use planner::{Plan, PlanDefect, Planner};
pub use program::{MotionProgram, PlannedOp};
pub use reach::{
    DeclaredReach, GantryEnvelope, GeometryVerdict, HeadReachOffset, Reach, ReachFrame,
    ReachRefusal,
};
pub use slots::{SlotPlan, SlotPlanner};
