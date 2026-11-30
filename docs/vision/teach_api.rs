// TeachApi with Axum sketch (CPU-only)
// Place in smt-vision/src/teach/api.rs or smt-app

use axum::{extract::State, routing::post, Json, Router};
use serde::{Deserialize, Serialize};
use std::sync::Arc;
use tokio::sync::Mutex;

#[derive(Clone)]
pub struct AppState {
    pub store: Arc<Mutex<crate::storage::ModelStore>>,
    // camera service, clarity engine, etc.
}

#[derive(Deserialize)]
pub struct TrainRequest {
    pub image_b64: String,
    pub roi: Option<serde_json::Value>,
    pub params: crate::shape::TrainParams,
    pub class_id: String,
}

#[derive(Serialize)]
pub struct TrainResponse {
    pub model_id: String,
    pub feature_count: usize,
    pub evidence: crate::shape::ShapeMatchEvidence,
}

pub async fn train_handler(
    State(state): State<AppState>,
    Json(req): Json<TrainRequest>,
) -> Result<Json<TrainResponse>, String> {
    // Decode image, call train_native, produce Evidence, save temporarily
    let model = crate::shape::ffi::train_native(/* ... */).map_err(|e| e.to_string())?;
    let evidence = crate::shape::ShapeMatchEvidence {
        camera_id: "cam0".into(),
        timestamp: chrono::Utc::now(),
        model_id: model.id.clone(),
        matches: vec![],
        search_region: None,
        params_used: crate::shape::FindParams::for_tiny_components(),
        residual_ok: true,
        clarity_proof_id: Some("clarity-1".into()),
    };
    Ok(Json(TrainResponse {
        model_id: model.id,
        feature_count: model.features.len(),
        evidence,
    }))
}

pub fn router() -> Router<AppState> {
    Router::new()
        .route("/api/teach/train", post(train_handler))
        // .route("/api/teach/test", post(test_handler))
        // .route("/api/teach/save", post(save_handler))
}
