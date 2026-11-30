pub mod model;
pub mod params;
pub mod matcher;
pub mod evidence;
pub mod storage;
pub mod ffi;

pub use model::ShapeModel;
pub use params::{TrainParams, FindParams};
pub use matcher::{ShapeBasedMatcher, GradientOrientationMatcher, MatchResult, ShapeError};
pub use evidence::ShapeMatchEvidence;
