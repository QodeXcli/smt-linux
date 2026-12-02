//! Job Store API.

use axum::{
    extract::{State, Path},
    http::StatusCode,
    routing::{get, post},
    Json, Router,
};
use serde::{Serialize, Deserialize};
use std::collections::HashMap;
use std::sync::Arc;
use tokio::sync::RwLock;
use smt_job::job_store::{CameraProof, JobStore};
use crate::api::AppState;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SaveJobRequest {
    pub name: String,
    pub rows: u32,
    pub cols: u32,
    pub step_x_mm: f64,
    pub step_y_mm: f64,
    pub parts_count: u32,
    pub fiducials_matched: u32,
    pub boards_detected: u32,
    pub boards_expected: u32,
    pub orientation_ok: bool,
    pub residual_mm: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProductionRequest {
    pub quantity: u32,
}

#[derive(Debug, Clone, Serialize)]
pub struct JobSummary {
    pub id: String,
    pub name: String,
    pub rows: u32,
    pub cols: u32,
    pub parts_count: u32,
    pub verified_at: String,
    pub production_runs: u64,
}

pub fn routes() -> Router<AppState> {
    Router::new()
        .route("/api/job/list", get(list_jobs))
        .route("/api/job/verified/:name/:rows/:cols", get(is_verified))
        .route("/api/job/save", post(save_job))
        .route("/api/job/load/:id", get(load_job))
        .route("/api/job/produce/:id", post(record_production))
}

async fn list_jobs(State(state): State<AppState>) -> Json<Vec<JobSummary>> {
    let store = state.job_store.read().await;
    let list = store.list().into_iter().map(|j| JobSummary {
        id: j.id.clone(),
        name: j.name.clone(),
        rows: j.rows,
        cols: j.cols,
        parts_count: j.parts_count,
        verified_at: j.verified_at.to_rfc3339(),
        production_runs: j.production_runs,
    }).collect();
    Json(list)
}

async fn is_verified(
    State(state): State<AppState>,
    Path((name, rows, cols)): Path<(String, u32, u32)>,
) -> Json<bool> {
    let store = state.job_store.read().await;
    Json(store.is_verified(&name, rows, cols))
}

async fn save_job(
    State(state): State<AppState>,
    Json(req): Json<SaveJobRequest>,
) -> Result<Json<String>, StatusCode> {
    let proof = CameraProof {
        fiducials_matched: req.fiducials_matched,
        boards_detected: req.boards_detected,
        boards_expected: req.boards_expected,
        orientation_ok: req.orientation_ok,
        residual_mm: req.residual_mm,
        timestamp: chrono::Utc::now(),
    };
    let mut store = state.job_store.write().await;
    match store.save_verified(
        &req.name,
        req.rows,
        req.cols,
        req.step_x_mm,
        req.step_y_mm,
        req.parts_count,
        proof,
        HashMap::new(),
        HashMap::new(),
    ) {
        Ok(id) => Ok(Json(id)),
        Err(_) => Err(StatusCode::INTERNAL_SERVER_ERROR),
    }
}

async fn load_job(
    State(state): State<AppState>,
    Path(id): Path<String>,
) -> Result<Json<JobSummary>, StatusCode> {
    let store = state.job_store.read().await;
    match store.get(&id) {
        Some(j) => Ok(Json(JobSummary {
            id: j.id.clone(),
            name: j.name.clone(),
            rows: j.rows,
            cols: j.cols,
            parts_count: j.parts_count,
            verified_at: j.verified_at.to_rfc3339(),
            production_runs: j.production_runs,
        })),
        None => Err(StatusCode::NOT_FOUND),
    }
}

async fn record_production(
    State(state): State<AppState>,
    Path(id): Path<String>,
    Json(req): Json<ProductionRequest>,
) -> Result<Json<u64>, StatusCode> {
    let mut store = state.job_store.write().await;
    match store.record_production(&id, req.quantity) {
        Some(_) => {
            let runs = store.get(&id).map(|j| j.production_runs).unwrap_or(0);
            Ok(Json(runs))
        }
        None => Err(StatusCode::NOT_FOUND),
    }
}
