//! # smt-job
//!
//! Turns the legacy machine's placement-program files into a typed [`JobPlan`], and
//! derives a feeder-fetch pick sequence from it. This is the *job / board* layer: it
//! sits above [`smt_migration`] (Axiom A8), reusing that crate's encoding sniffing
//! ([`smt_migration::encoding`]), comma-field parser ([`smt_migration::record`]), and
//! section splitter ([`smt_migration::section`]). It performs no motion and no I/O of
//! its own beyond being handed the file bytes; a job is *planning data*.
//!
//! ## The files: `lswj.txt` and `tfwj.txt`
//!
//! On the real machine these two files are **byte-identical** and each is a complete
//! *board program*, not just a placement list. Each carries four `===***…***===`
//! sections:
//!
//! | Header | Meaning | Modelled by |
//! |---|---|---|
//! | `贴放文件` | the placement list — one component per row | [`placement::ComponentTask`] |
//! | `飞达坐标数据` | the feeder table (same layout as `fdsj.txt`) | [`feeder_map::FeederTable`] |
//! | `拼板数据` | the panel array — board copies across the panel | [`panel::PanelArray`] |
//! | `其他数据` | global data: fiducials, origin, and a machine path | [`board::OtherData`] |
//!
//! A placement row names a **feeder number**, and that number resolves against the
//! feeder table in the *same file*. [`job::JobPlan::parse`] cross-checks every such
//! reference and records each disagreement as a [`job::JobDefect`] rather than
//! papering over it — a placement pointing at an empty or absent feeder is a real
//! hazard, not a parse detail to swallow.
//!
//! ## No fabricated defaults
//!
//! Three numeric columns in the placement row and the trailing column of the feeder
//! row had **no confirmed meaning** in the legacy report, and the feeder row's columns 5
//! to 7 had wrong ones. Each now carries the name the vendor's own grid header gives it
//! (`docs/VENDOR-APP-FEATURES.md` §2.2-§2.3: [`placement::PlaceColumns`] and
//! [`feeder_map::FeederAssignment`]), never a name guessed from the values, and an empty
//! feeder cell is `None` rather than a number nobody wrote.
//!
//! ## Secrets stay out of the repository
//!
//! The `其他数据` section embeds a Windows path containing an account name, and the
//! legacy files elsewhere carry a licence fingerprint. [`board::OtherData`] scrubs any
//! Windows path and any 32-hex fingerprint token *before the value is stored*, exactly
//! as [`smt_migration::machine`] does, so neither can be committed by accident.
//!
//! ## ⚠ Safety — a working E-stop is not a safety domain
//!
//! A [`JobPlan`] is inert data, but every pick sequence it feeds
//! ([`fetch::PickSequence`]) is ultimately executed by motion on a real gantry. The
//! machine's E-stop cuts motor power and needs a person to press it; what it is not is
//! **redundant, monitored, or guarded** (`smt_contract::safety_state`,
//! `docs/SAFETY-RESIDUALS.md`). A plan is never a substitute for the interlocks that are
//! still missing; nothing here may be read as asserting the machine stops itself.

// Test code indexes the real sample fixtures directly; an out-of-bounds index there is
// a failing test, which is the intent. Library indexing is annotated at each site.
#![cfg_attr(test, allow(clippy::indexing_slicing))]

pub mod raw;

pub mod board;
pub mod feeder_map;
pub mod panel;
pub mod placement;

pub mod csv_import;
pub mod fetch;
pub mod job;
pub mod material;
pub mod tray;

pub use job::{JobDefect, JobParseError, JobPlan};
