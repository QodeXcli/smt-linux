use opencv::core::{Mat, Rect};
use crate::shape::{ShapeModel, TrainParams, FindParams, ShapeError};
use thiserror::Error;

#[derive(Debug, Error)]
pub enum ShapeError {
    #[error("no match above threshold")]
    NoMatch,
    #[error("training failed: {0}")]
    TrainFailed(String),
    #[error("ffi error: {0}")]
    Ffi(String),
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("serialization error: {0}")]
    Serde(String),
}

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct MatchResult {
    pub x: f64,
    pub y: f64,
    pub angle: f64,
    pub scale: f64,
    pub score: f32,
    pub model_id: String,
    pub residual: Option<f32>,
}

pub trait ShapeBasedMatcher: Send + Sync {
    fn train(&self, image: &Mat, roi: Rect, params: &TrainParams) -> Result<ShapeModel, ShapeError>;
    fn find(&self, image: &Mat, models: &[ShapeModel], region: Option<Rect>, params: &FindParams)
        -> Result<Vec<MatchResult>, ShapeError>;
}

pub struct GradientOrientationMatcher {
    pub use_native_backend: bool,
}

impl GradientOrientationMatcher {
    pub fn new() -> Self {
        Self { use_native_backend: true }
    }
}

impl ShapeBasedMatcher for GradientOrientationMatcher {
    fn train(&self, image: &Mat, roi: Rect, params: &TrainParams) -> Result<ShapeModel, ShapeError> {
        crate::shape::ffi::train_native(image, roi, params)
    }

    fn find(&self, image: &Mat, models: &[ShapeModel], region: Option<Rect>, params: &FindParams)
        -> Result<Vec<MatchResult>, ShapeError> {
        crate::shape::ffi::find_native(image, models, region, params)
    }
}
