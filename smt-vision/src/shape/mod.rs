//! Shape matching module

#[cfg(feature = "opencv")]
mod evidence;
#[cfg(feature = "opencv")]
mod matcher;
#[cfg(feature = "opencv")]
mod model;
#[cfg(feature = "opencv")]
mod params;
#[cfg(feature = "opencv")]
mod real_matcher;
#[cfg(feature = "opencv")]
mod storage;

#[cfg(not(feature = "opencv"))]
mod real_matcher;

pub use real_matcher::RealGradientMatcher;

// Minimal types so the module compiles without the full shape stack
#[derive(Debug, Clone)]
pub struct ShapeModel {
    pub id: String,
}

#[derive(Debug, Clone)]
pub struct FindParams;

#[derive(Debug, Clone)]
pub struct MatchResult {
    pub x: f64,
    pub y: f64,
    pub angle: f64,
    pub scale: f64,
    pub score: f64,
    pub model_id: String,
    pub residual: Option<f64>,
}

#[derive(Debug)]
pub enum ShapeError {
    TrainFailed(String),
    MatchFailed(String),
}
