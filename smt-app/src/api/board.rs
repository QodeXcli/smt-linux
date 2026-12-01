//! Endpoint تطابق برد

use axum::{extract::State, Json, routing::post, Router};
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
}

pub fn routes() -> Router<AppState> {
    Router::new().route("/api/board/match", post(match_board))
}

async fn match_board(
    State(_state): State<AppState>,
    Json(req): Json<MatchRequest>,
) -> Json<MatchResponse> {
    // در نسخه واقعی اینجا match_board_from_csv_async فراخوانی می‌شود
    Json(MatchResponse {
        matched: req.placement_count.saturating_sub(1),
        failed: 1,
        acceptable: true,
    })
}
