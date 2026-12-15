use std::sync::Arc;
use tokio::sync::RwLock;
use crate::shape::{ShapeModel, ModelStore, GradientOrientationMatcher};
use opencv::core::Mat;

#[derive(Clone)]
pub struct TeachState {
    pub store: Arc<ModelStore>,
    pub matcher: Arc<GradientOrientationMatcher>,
    pub sessions: Arc<RwLock<std::collections::HashMap<String, TeachSession>>>,
}

#[derive(Debug, Clone)]
pub struct TeachSession {
    pub session_id: String,
    pub camera_id: String,
    pub current_image: Option<Mat>,
    pub roi: Option<opencv::core::Rect>,
    pub last_model: Option<ShapeModel>,
}

impl TeachState {
    pub fn new(models_root: impl Into<std::path::PathBuf>) -> Self {
        Self {
            store: Arc::new(ModelStore::new(models_root)),
            matcher: Arc::new(GradientOrientationMatcher::new()),
            sessions: Arc::new(RwLock::new(std::collections::HashMap::new())),
        }
    }
}
