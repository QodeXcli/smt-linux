//! Vision pipeline: camera acquisition + Halcon shape matching -> PerceptionProof + placement correction.

pub mod camera;
pub mod matcher;
pub mod pipeline;
pub mod nine_point;
pub mod feeder;
pub mod nozzle;
pub mod clarity;
pub mod shape;
