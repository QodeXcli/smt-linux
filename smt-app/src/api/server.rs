//! سرور Axum اینترپرایز

use axum::Router;
use tower_http::cors::CorsLayer;
use crate::api::{AppState, feeder, path, board, job};

pub async fn serve(addr: &str) -> anyhow::Result<()> {
    let state = AppState::new();
    let app = Router::new()
        .merge(feeder::routes())
        .merge(path::routes())
        .merge(board::routes())
        .merge(job::routes())
        .layer(CorsLayer::permissive())
        .with_state(state);

    let listener = tokio::net::TcpListener::bind(addr).await?;
    tracing::info!("SMT Enterprise API listening on {}", addr);
    axum::serve(listener, app).await?;
    Ok(())
}
