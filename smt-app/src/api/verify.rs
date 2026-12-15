//! Board verification API.

use axum::{
    extract::State,
    http::StatusCode,
    routing::post,
    Json, Router,
};
use serde::{Serialize, Deserialize};
use smt_vision::{BoardVerifier, VerifyRequest};
use crate::api::AppState;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VerifyApiRequest {
    pub expected_boards: u32,
    pub expected_fiducials: u32,
    pub min_clarity: f64,
    pub max_residual_mm: f64,
}

#[derive(Debug, Clone, Serialize)]
pub struct VerifyApiResponse {
    pub boards_detected: u32,
    pub fiducials_matched: u32,
    pub orientation_ok: bool,
    pub clarity: f64,
    pub residual_mm: f64,
    pub acceptable: bool,
    pub reasons: Vec<String>,
}

pub fn routes() -> Router<AppState> {
    Router::new().route("/api/verify/board", post(verify_board))
}

async fn verify_board(
    Json(req): Json<VerifyApiRequest>,
) -> Result<Json<VerifyApiResponse>, StatusCode> {
    let image_bytes = vec![128u8; 500];

    let vreq = VerifyRequest {
        expected_boards: req.expected_boards,
        expected_fiducials: req.expected_fiducials,
        min_clarity: req.min_clarity,
        max_residual_mm: req.max_residual_mm,
    };

    let result = BoardVerifier::verify(&vreq, &image_bytes);

    Ok(Json(VerifyApiResponse {
        boards_detected: result.boards_detected,
        fiducials_matched: result.fiducials_matched,
        orientation_ok: result.orientation_ok,
        clarity: result.clarity,
        residual_mm: result.residual_mm,
        acceptable: result.acceptable,
        reasons: result.reasons,
    }))
}
