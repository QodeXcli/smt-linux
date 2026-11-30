use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TrainParams {
    pub pyramid_levels: u8,
    pub angle_start: f32,
    pub angle_extent: f32,
    pub angle_step: f32,
    pub scale_min: f32,
    pub scale_max: f32,
    pub scale_step: f32,
    pub max_features: usize,
    pub min_contrast: f32,
    pub contrast_high: f32,
}

impl Default for TrainParams {
    fn default() -> Self {
        Self {
            pyramid_levels: 4,
            angle_start: 0.0,
            angle_extent: std::f32::consts::TAU,
            angle_step: 0.1,
            scale_min: 0.95,
            scale_max: 1.05,
            scale_step: 0.02,
            max_features: 2500,
            min_contrast: 15.0,
            contrast_high: 40.0,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FindParams {
    pub min_score: f32,
    pub greediness: f32,
    pub max_overlap: f32,
    pub max_matches: usize,
    pub subpixel: bool,
    pub max_deformation: Option<f32>,
    pub timeout_ms: Option<u64>,
}

impl FindParams {
    pub fn for_tiny_components() -> Self {
        Self {
            min_score: 0.65,
            greediness: 0.70,
            max_overlap: 0.35,
            max_matches: 1,
            subpixel: true,
            max_deformation: Some(1.5),
            timeout_ms: Some(80),
        }
    }
}

impl Default for FindParams {
    fn default() -> Self {
        Self::for_tiny_components()
    }
}
