//! # smt-job
//!
//! Turns placement programs into typed JobPlans.

pub mod board;
pub mod feeder_map;
pub mod panel;
pub mod placement;
pub mod csv_import;
pub mod fetch;
pub mod job;
pub mod material;
pub mod tray;
pub mod part_library;

pub use job::{JobDefect, JobParseError, JobPlan};
pub use part_library::PartLibrary;
