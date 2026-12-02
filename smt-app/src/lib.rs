//! # smt-app

#![cfg_attr(test, allow(clippy::indexing_slicing))]

pub mod config;
pub mod gates;
pub mod pipeline;
pub mod report;
pub mod production;
pub mod alarm_history;
pub mod nozzle_manager;
pub mod compilation_check;
pub mod dashboard;
pub mod nozzle_health;
pub mod predictive_maintenance;
pub mod remote_support;
pub mod enterprise;
pub mod api;

pub use dashboard::ProductionDashboard;
pub use nozzle_health::NozzleHealthMonitor;
pub use predictive_maintenance::PredictiveMaintenance;
pub use remote_support::RemoteSupport;
pub use enterprise::EnterpriseOrchestrator;
