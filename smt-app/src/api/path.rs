//! Endpoint بهینه‌سازی مسیر

use axum::{extract::State, Json, routing::post, Router};
use serde::{Deserialize, Serialize};
use crate::api::AppState;

#[derive(Deserialize)]
pub struct PlanRequest {
    pub placement_count: usize,
    pub use_advanced: bool,
}

#[derive(Serialize)]
pub struct PlanResponse {
    pub sequence: Vec<usize>,
    pub estimated_seconds: f64,
    pub algorithm: String,
}

pub fn routes() -> Router<AppState> {
    Router::new().route("/api/path/plan", post(plan))
}

async fn plan(
    State(state): State<AppState>,
    Json(req): Json<PlanRequest>,
) -> Json<PlanResponse> {
    let plan = state.planner.plan_board(req.placement_count, req.use_advanced);
    Json(PlanResponse {
        sequence: plan.sequence,
        estimated_seconds: plan.estimate.total_seconds,
        algorithm: plan.estimate.algorithm,
    })
}
