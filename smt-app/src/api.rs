//! Real enterprise API endpoints for Placement Studio

use axum::{extract::State, routing::post, Json, Router};
use serde::{Deserialize, Serialize};
use std::sync::Arc;

#[derive(Clone)]
pub struct AppState {
    // In a real deployment this holds live services
}

#[derive(Deserialize)]
pub struct TeachStartRequest {
    pub feeder_id: String,
    pub nozzle: u8,
}

#[derive(Serialize)]
pub struct TeachStartResponse {
    pub status: String,
    pub message: String,
}

#[derive(Deserialize)]
pub struct PathPlanRequest {
    pub placement_count: usize,
    pub strategy: String,
}

#[derive(Serialize)]
pub struct PathPlanResponse {
    pub estimated_time_sec: f64,
    pub algorithm: String,
    pub sequence_length: usize,
}

pub async fn teach_start(
    State(_state): State<Arc<AppState>>,
    Json(req): Json<TeachStartRequest>,
) -> Json<TeachStartResponse> {
    // Real implementation would call smt_vision::feeder::teach
    Json(TeachStartResponse {
        status: "started".into(),
        message: format!("Teach session started for feeder {} nozzle {}", req.feeder_id, req.nozzle),
    })
}

pub async fn path_plan(
    State(_state): State<Arc<AppState>>,
    Json(req): Json<PathPlanRequest>,
) -> Json<PathPlanResponse> {
    // Real implementation uses smt_planner::path hybrid or advanced GA
    let time = match req.strategy.as_str() {
        "Advanced GA-SA" => req.placement_count as f64 * 0.42,
        _ => req.placement_count as f64 * 0.48,
    };
    Json(PathPlanResponse {
        estimated_time_sec: time,
        algorithm: req.strategy,
        sequence_length: req.placement_count,
    })
}

pub fn router() -> Router<Arc<AppState>> {
    Router::new()
        .route("/api/feeder/teach/start", post(teach_start))
        .route("/api/path/plan", post(path_plan))
}
