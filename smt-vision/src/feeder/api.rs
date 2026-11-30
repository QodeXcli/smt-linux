//! Axum endpoints برای Feeder Teach
//! قابل فراخوانی مستقیم از UI

use axum::{
    extract::{State, Json},
    routing::post,
    Router,
    http::StatusCode,
};
use serde::{Deserialize, Serialize};
use crate::feeder::{FeederTeachSession, FeederCalibration};
use std::sync::Arc;
use tokio::sync::RwLock;

#[derive(Clone)]
pub struct FeederApiState {
    pub sessions: Arc<RwLock<std::collections::HashMap<String, FeederTeachSession>>>,
    // در نسخه واقعی FeederTeachApi و CalibStore اینجا قرار می‌گیرند
}

#[derive(Debug, Deserialize)]
pub struct StartFeederRequest {
    pub feeder_id: u32,
    pub nozzle_id: u32,
}

#[derive(Debug, Deserialize)]
pub struct TestPickRequest {
    pub session_id: String,
}

#[derive(Debug, Serialize)]
pub struct TestPickResponse {
    pub x_mm: f64,
    pub y_mm: f64,
    pub score: f32,
}

#[derive(Debug, Deserialize)]
pub struct SaveFeederRequest {
    pub session_id: String,
    pub pick_x_mm: f64,
    pub pick_y_mm: f64,
    pub pick_z_mm: f64,
    pub score: Option<f32>,
}

pub fn feeder_router(state: FeederApiState) -> Router {
    Router::new()
        .route("/feeder/teach/start", post(start_feeder_teach))
        .route("/feeder/teach/test", post(test_pick))
        .route("/feeder/teach/save", post(save_feeder_calibration))
        .with_state(state)
}

async fn start_feeder_teach(
    State(state): State<FeederApiState>,
    Json(req): Json<StartFeederRequest>,
) -> Result<Json<FeederTeachSession>, StatusCode> {
    let session = FeederTeachSession {
        session_id: uuid::Uuid::new_v4().to_string(),
        feeder_id: req.feeder_id,
        nozzle_id: req.nozzle_id,
        current_pick_mm: None,
        last_match_score: None,
        calibrated: false,
    };
    state.sessions.write().await.insert(session.session_id.clone(), session.clone());
    Ok(Json(session))
}

async fn test_pick(
    State(state): State<FeederApiState>,
    Json(req): Json<TestPickRequest>,
) -> Result<Json<TestPickResponse>, StatusCode> {
    let sessions = state.sessions.read().await;
    let _session = sessions.get(&req.session_id).ok_or(StatusCode::NOT_FOUND)?;

    // در نسخه واقعی اینجا تصویر گرفته می‌شود و تطبیق انجام می‌گردد
    Ok(Json(TestPickResponse {
        x_mm: 15.2,
        y_mm: 7.8,
        score: 0.91,
    }))
}

async fn save_feeder_calibration(
    State(state): State<FeederApiState>,
    Json(req): Json<SaveFeederRequest>,
) -> Result<Json<FeederCalibration>, StatusCode> {
    let mut sessions = state.sessions.write().await;
    let session = sessions.get_mut(&req.session_id).ok_or(StatusCode::NOT_FOUND)?;

    let calib = FeederCalibration {
        feeder_id: session.feeder_id,
        nozzle_id: session.nozzle_id,
        pick_x_mm: req.pick_x_mm,
        pick_y_mm: req.pick_y_mm,
        pick_z_mm: req.pick_z_mm,
        rotation_deg: 0.0,
        last_score: req.score,
        calibrated_at: chrono::Utc::now(),
        residual_px: None,
    };

    session.calibrated = true;
    session.current_pick_mm = Some((req.pick_x_mm, req.pick_y_mm, req.pick_z_mm));
    session.last_match_score = req.score;

    // در نسخه واقعی اینجا calib_store.save فراخوانی می‌شود
    Ok(Json(calib))
}
