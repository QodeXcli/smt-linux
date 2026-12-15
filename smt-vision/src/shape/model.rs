use serde::{Deserialize, Serialize};
use chrono::{DateTime, Utc};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GradientFeature {
    pub x: i32,
    pub y: i32,
    pub orientation: f32,
    pub magnitude: f32,
    pub level: u8,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ShapeModel {
    pub id: String,
    pub class_id: String,
    pub features: Vec<GradientFeature>,
    pub pyramid_levels: u8,
    pub angle_start: f32,
    pub angle_extent: f32,
    pub scale_min: f32,
    pub scale_max: f32,
    pub reference_point: (f32, f32),
    pub created_at: DateTime<Utc>,
    pub source_image_hash: Option<String>,
}

impl ShapeModel {
    pub fn new(class_id: impl Into<String>) -> Self {
        Self {
            id: uuid::Uuid::new_v4().to_string(),
            class_id: class_id.into(),
            features: Vec::new(),
            pyramid_levels: 4,
            angle_start: 0.0,
            angle_extent: std::f32::consts::TAU,
            scale_min: 0.95,
            scale_max: 1.05,
            reference_point: (0.0, 0.0),
            created_at: Utc::now(),
            source_image_hash: None,
        }
    }
}
