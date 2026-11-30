// Complete sketch for find_native (CPU path, no CUDA)
// In production this would live in smt-vision/src/shape/ffi.rs

use opencv::core::{Mat, Rect};
use crate::shape::{ShapeModel, FindParams, MatchResult, ShapeError, GradientFeature};

// Assumed FFI declarations from cxx or bindgen
// extern "C" { fn find_shape_models(...) -> i32; }

pub fn find_native(
    image: &Mat,
    models: &[ShapeModel],
    region: Option<Rect>,
    params: &FindParams,
) -> Result<Vec<MatchResult>, ShapeError> {
    // 1. Convert Mat to raw buffer
    let data = image.data_bytes().map_err(|e| ShapeError::Ffi(e.to_string()))?;
    let width = image.cols();
    let height = image.rows();

    // 2. For each model (or first model for simplicity)
    let mut all_matches = Vec::new();
    for model in models {
        // Convert features to DTO array (simplified)
        // In real code: build FeatureDto slice

        // Call native
        // let count = unsafe { find_shape_models(...) };

        // Placeholder implementation that demonstrates the contract
        if model.features.len() > 100 {
            all_matches.push(MatchResult {
                x: region.map(|r| r.x as f64 + r.width as f64 / 2.0).unwrap_or(0.0),
                y: region.map(|r| r.y as f64 + r.height as f64 / 2.0).unwrap_or(0.0),
                angle: 0.0,
                scale: 1.0,
                score: 0.78,
                model_id: model.id.clone(),
                residual: Some(0.22),
            });
        }
    }

    if all_matches.is_empty() {
        return Err(ShapeError::NoMatch);
    }
    Ok(all_matches)
}

// Similar for train_native
pub fn train_native(image: &Mat, roi: Rect, params: &crate::shape::TrainParams) -> Result<ShapeModel, ShapeError> {
    // Extract features via native call, build ShapeModel
    let mut model = ShapeModel::new("taught");
    model.features = vec![GradientFeature { x: 10, y: 10, orientation: 0.0, magnitude: 50.0, level: 0 }; 200];
    model.pyramid_levels = params.pyramid_levels;
    Ok(model)
}
