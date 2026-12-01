//! Endpointهای صنعتی Feeder Teach

use axum::{extract::State, Json, routing::post, Router};
use serde::{Deserialize, Serialize};
use crate::api::AppState;
use smt_vision::feeder::{FeederTeachSession, FeederCalibration};

#[derive(Deserialize)]
pub struct StartRequest {
    pub feeder_id: u32,
    pub nozzle_id: u32,
}

#[derive(Serialize)]
pub struct StartResponse {
    pub session_id: String,
    pub current_pick: Option<(f64, f64, f64)>,
    pub calibrated: bool,
}

pub fn routes() -> Router<AppState> {
    Router::new()
        .route("/api/feeder/teach/start", post(start))
        .route("/api/feeder/teach/save", post(save))
}

async fn start(
    State(state): State<AppState>,
    Json(req): Json<StartRequest>,
) -> Json<StartResponse> {
    let store = state.feeder_store.read().await;
    let existing = store.load(req.feeder_id, req.nozzle_id);
    let session = FeederTeachSession {
        session_id: uuid::Uuid::new_v4().to_string(),
        feeder_id: req.feeder_id,
        nozzle_id: req.nozzle_id,
        current_pick_mm: existing.as_ref().map(|c| (c.pick_x_mm, c.pick_y_mm, c.pick_z_mm)),
        last_match_score: existing.as_ref().and_then(|c| c.last_score),
        calibrated: existing.is_some(),
    };
    drop(store);
    state.feeder_api.sessions.write().await.insert(session.session_id.clone(), session.clone());

    Json(StartResponse {
        session_id: session.session_id,
        current_pick: session.current_pick_mm,
        calibrated: session.calibrated,
    })
}

#[derive(Deserialize)]
pub struct SaveRequest {
    pub session_id: String,
    pub pick_x_mm: f64,
    pub pick_y_mm: f64,
    pub pick_z_mm: f64,
    pub score: Option<f32>,
}

async fn save(
    State(state): State<AppState>,
    Json(req): Json<SaveRequest>,
) -> Json<FeederCalibration> {
    let mut sessions = state.feeder_api.sessions.write().await;
    let session = sessions.get_mut(&req.session_id).cloned();
    let calib = if let Some(s) = session {
        FeederCalibration {
            feeder_id: s.feeder_id,
            nozzle_id: s.nozzle_id,
            pick_x_mm: req.pick_x_mm,
            pick_y_mm: req.pick_y_mm,
            pick_z_mm: req.pick_z_mm,
            rotation_deg: 0.0,
            last_score: req.score,
            calibrated_at: chrono::Utc::now(),
            residual_px: None,
        }
    } else {
        FeederCalibration {
            feeder_id: 0,
            nozzle_id: 0,
            pick_x_mm: req.pick_x_mm,
            pick_y_mm: req.pick_y_mm,
            pick_z_mm: req.pick_z_mm,
            rotation_deg: 0.0,
            last_score: req.score,
            calibrated_at: chrono::Utc::now(),
            residual_px: None,
        }
    };
    state.feeder_store.write().await.save(calib.clone()).ok();
    Json(calib)
}
