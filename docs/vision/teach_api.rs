// Updated TeachApi sketch with hybrid pattern
// High-level only

use axum::{extract::State, routing::post, Json, Router};
use serde::{Deserialize, Serialize};
use tokio::task;

#[derive(Clone)]
pub struct AppState {
    // camera, matcher, store
}

#[derive(Deserialize)]
pub struct TestRequest {
    pub class_id: String,
    pub roi: Option<serde_json::Value>,
}

pub async fn test_match_handler(
    State(state): State<AppState>,
    Json(req): Json<TestRequest>,
) -> Result<Json<crate::shape::ShapeMatchEvidence>, String> {
    // I/O async
    let image = /* capture or load */;
    let models = /* load from store */;

    // CPU offload
    let evidence = task::spawn_blocking(move || {
        // Rayon inside if needed
        // matcher.find(...)
        crate::shape::ShapeMatchEvidence::dummy()
    })
    .await
    .map_err(|e| format!("join error: {}", e))?
    .map_err(|e| e.to_string())?;

    Ok(Json(evidence))
}

pub fn router() -> Router<AppState> {
    Router::new().route("/api/teach/test", post(test_match_handler))
}
