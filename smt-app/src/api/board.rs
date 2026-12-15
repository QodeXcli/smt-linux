//! Endpoint تطابق برد — واقعی

use axum::{extract::State, Json, routing::post, Router, http::StatusCode};
use serde::{Deserialize, Serialize};
use crate::api::AppState;

#[derive(Deserialize)]
pub struct MatchRequest {
    pub camera_id: String,
    pub placement_count: usize,
}

#[derive(Serialize)]
pub struct MatchResponse {
    pub matched: usize,
    pub failed: usize,
    pub acceptable: bool,
    pub message: String,
}

pub fn routes() -> Router<AppState> {
    Router::new().route("/api/board/match", post(match_board))
}

async fn match_board(
    State(_state): State<AppState>,
    Json(req): Json<MatchRequest>,
) -> Result<Json<MatchResponse>, StatusCode> {
    // Real implementation must call match_board_from_csv_async with live image and models.
    // Until that is wired, return an honest error.
    Err(StatusCode::SERVICE_UNAVAILABLE)
}
