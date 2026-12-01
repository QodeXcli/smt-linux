//! Path optimization module.
//! Hybrid nearest-neighbor + 2-opt + limited genetic algorithm.
//! Lightweight MMAS for large boards.

pub mod individual;
pub mod hybrid;
pub mod estimator;
pub mod ga_advanced;
pub mod mmas;
pub mod integration;

pub use hybrid::HybridPathOptimizer;
pub use ga_advanced::AdvancedGeneticAlgorithm;
pub use mmas::MaxMinAntSystem;
pub use estimator::{BoardTimeEstimate, TimeModel};
pub use integration::PathPlanningBridge;
