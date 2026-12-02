//! Vision pipeline: camera acquisition + Halcon shape matching -> PerceptionProof + placement correction.

pub mod camera;
pub mod matcher;
pub mod pipeline;
pub mod nine_point;
pub mod feeder;
pub mod nozzle;
// clarity, calibration, shape, and job modules are temporarily excluded
// until their opencv and conflict issues are resolved cleanly.
