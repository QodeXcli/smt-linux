//! Vision pipeline: camera acquisition + Halcon shape matching -> PerceptionProof + placement correction.

// Core pipeline
pub mod camera;
pub mod matcher;
pub mod pipeline;
pub mod nine_point;

// Enterprise modules
pub mod feeder;
pub mod nozzle;
pub mod calibration;
pub mod clarity;
pub mod shape;
pub mod job;
pub mod image_tracer;
pub mod board_verify;

pub use board_verify::{BoardVerifier, VerifyRequest, VerifyResult};
