//! Supervisor crate — production control and fault handling.

pub mod board_cycle;
pub mod command;
pub mod fault_map;
pub mod statistics;
pub mod supervisor;
pub mod production;
pub mod alarms;

pub use production::ProductionController;
pub use alarms::AlarmHistory;
