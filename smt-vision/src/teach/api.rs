//! Teach API پیاده‌سازی‌شده با Axum
//! مناسب برای UI وب یا Tauri.

use axum::{
    extract::{Path, State, Json},
    routing::{get, post},
    Router,
    http::StatusCode,
};
use serde::{Deserialize, Serialize};
use crate::shape::{TrainParams, FindParams, ShapeModel, ShapeMatchEvidence};
use crate::teach::state::{TeachState, TeachSession};
use opencv::core::Rect;
use uuid::Uuid;

#[derive(Debug, Serialize, Deserialize)]
pub struct CaptureRequest {
    pub camera_id: String,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct SetRoiRequest {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct TrainRequest {
    pub class_id: String,
    pub params: TrainParams,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct TestRequest {
    pub params: FindParams,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct SaveRequest {
    pub name: String,
}

pub fn teach_router(state: TeachState) -> Router {
    Router::new()
        .route("/teach/capture", post(capture))
        .route("/teach/:session_id/roi", post(set_roi))
        .route("/teach/:session_id/train", post(train))
        .route("/teach/:session_id/test", post(test_match))
        .route("/teach/:session_id/save", post(save_model))
        .route("/models", get(list_models))
        .route("/models/:class_id", get(list_models_by_class))
        .with_state(state)
}

async fn capture(
    State(state): State<TeachState>,
    Json(req): Json<CaptureRequest>,
) -> Result<Json<TeachSession>, StatusCode> {
    let session_id = Uuid::new_v4().to_string();
    // در نسخه واقعی اینجا تصویر از دوربین گرفته می‌شود
    let session = TeachSession {
        session_id: session_id.clone(),
        camera_id: req.camera_id,
        current_image: None, // TODO: capture واقعی
        roi: None,
        last_model: None,
    };
    state.sessions.write().await.insert(session_id, session.clone());
    Ok(Json(session))
}

async fn set_roi(
    State(state): State<TeachState>,
    Path(session_id): Path<String>,
    Json(req): Json<SetRoiRequest>,
) -> Result<StatusCode, StatusCode> {
    let mut sessions = state.sessions.write().await;
    let session = sessions.get_mut(&session_id).ok_or(StatusCode::NOT_FOUND)?;
    session.roi = Some(Rect::new(req.x, req.y, req.width, req.height));
    Ok(StatusCode::OK)
}

async fn train(
    State(state): State<TeachState>,
    Path(session_id): Path<String>,
    Json(req): Json<TrainRequest>,
) -> Result<Json<ShapeModel>, StatusCode> {
    let sessions = state.sessions.read().await;
    let session = sessions.get(&session_id).ok_or(StatusCode::NOT_FOUND)?;
    let image = session.current_image.clone().ok_or(StatusCode::BAD_REQUEST)?; // clone برای Send
    let roi = session.roi.ok_or(StatusCode::BAD_REQUEST)?;
    let params = req.params.clone();
    let matcher = state.matcher.clone();
    drop(sessions);

    // کار سنگین CPU (آموزش مدل) را از runtime async جدا می‌کنیم
    let model = tokio::task::spawn_blocking(move || {
        matcher.train(&image, roi, &params)
    })
    .await
    .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?
    .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;

    // به‌روزرسانی session
    let mut sessions = state.sessions.write().await;
    if let Some(s) = sessions.get_mut(&session_id) {
        s.last_model = Some(model.clone());
    }

    Ok(Json(model))
}

async fn test_match(
    State(state): State<TeachState>,
    Path(session_id): Path<String>,
    Json(req): Json<TestRequest>,
) -> Result<Json<ShapeMatchEvidence>, StatusCode> {
    let sessions = state.sessions.read().await;
    let session = sessions.get(&session_id).ok_or(StatusCode::NOT_FOUND)?;
    let image = session.current_image.clone().ok_or(StatusCode::BAD_REQUEST)?;
    let model = session.last_model.clone().ok_or(StatusCode::BAD_REQUEST)?;
    let roi = session.roi;
    let camera_id = session.camera_id.clone();
    let params = req.params.clone();
    let matcher = state.matcher.clone();
    drop(sessions);

    // تطبیق سنگین CPU را در thread pool جدا اجرا می‌کنیم (Rayon داخل آن آزاد است)
    let matches = tokio::task::spawn_blocking(move || {
        matcher.find(&image, std::slice::from_ref(&model), roi, &params)
            .unwrap_or_default()
    })
    .await
    .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;

    let evidence = ShapeMatchEvidence {
        camera_id,
        timestamp: chrono::Utc::now(),
        model_id: model.id,
        matches,
        search_region: roi,
        params_used: params,
        residual_ok: true,
        clarity_proof_id: None,
    };

    Ok(Json(evidence))
}

async fn save_model(
    State(state): State<TeachState>,
    Path(session_id): Path<String>,
    Json(req): Json<SaveRequest>,
) -> Result<Json<String>, StatusCode> {
    let sessions = state.sessions.read().await;
    let session = sessions.get(&session_id).ok_or(StatusCode::NOT_FOUND)?;
    let mut model = session.last_model.clone().ok_or(StatusCode::BAD_REQUEST)?;
    model.class_id = req.name;

    state.store.save(&model).map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
    Ok(Json(model.id))
}

async fn list_models(State(state): State<TeachState>) -> Json<Vec<String>> {
    // ساده‌شده: فقط لیست کلاس‌ها
    Json(vec!["example".into()])
}

async fn list_models_by_class(
    State(state): State<TeachState>,
    Path(class_id): Path<String>,
) -> Result<Json<Vec<crate::shape::storage::ModelMetadata>>, StatusCode> {
    let metas = state.store.list_by_class(&class_id)
        .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
    Ok(Json(metas))
}

/// برای استفاده در main
pub async fn serve(state: TeachState, addr: &str) -> anyhow::Result<()> {
    let app = teach_router(state);
    let listener = tokio::net::TcpListener::bind(addr).await?;
    axum::serve(listener, app).await?;
    Ok(())
}
