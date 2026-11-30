# Hybrid Rayon + Async Pattern for Teach API

## High-level Application

Use Tokio/Axum for the API and I/O (camera capture, model save, UI).
Offload heavy CPU Shape matching to Rayon thread pool via `spawn_blocking`.

### Example in Teach Handler

```rust
use axum::{extract::State, Json};
use tokio::task;

async fn test_match_handler(
    State(state): State<AppState>,
    Json(req): Json<TestRequest>,
) -> Result<Json<ShapeMatchEvidence>, String> {
    // Async: load image / get from camera (I/O)
    let image = state.camera.capture_async().await?;
    let models = state.store.load_models_for_class(&req.class_id).await?;

    // Offload CPU-bound matching to Rayon pool
    let matches = task::spawn_blocking(move || {
        // Inside blocking: use Rayon par_iter if multiple models
        state.matcher.find_parallel(&image, &models, req.roi, &req.params)
    })
    .await
    .map_err(|e| e.to_string())??;

    let evidence = ShapeMatchEvidence::from_matches(matches);
    Ok(Json(evidence))
}
```

### Benefits for SMT Vision
- Camera and Teach UI stay responsive (async).
- Shape matching uses all CPU cores efficiently (Rayon).
- No blocking the async runtime.
- Memory-safe: image data can be Arc-shared into the blocking task.

This is the recommended production pattern for the smt-vision Teach and production match paths.
