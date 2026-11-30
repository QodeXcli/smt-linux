//! اسکن کامل برد بر اساس pickandplace.csv
//! ترکیب Clarity + ROI محدود + Shape matching

use crate::job::{Placement, BoardMatchRequest};
use crate::shape::{ShapeBasedMatcher, ShapeMatchEvidence, FindParams, ModelStore};
use opencv::core::Mat;
use thiserror::Error;

#[derive(Debug, Error)]
pub enum BoardError {
    #[error("csv load failed")]
    Csv,
    #[error("model not found for part {0}")]
    ModelNotFound(String),
    #[error("match failed for {0}")]
    MatchFailed(String),
    #[error("clarity not sufficient")]
    Clarity,
}

#[derive(Debug, Clone)]
pub struct PlacementMatchResult {
    pub ref_des: String,
    pub part_id: String,
    pub expected_mm: (f64, f64),
    pub found_px: Option<(f64, f64)>,
    pub score: f32,
    pub residual: Option<f32>,
    pub acceptable: bool,
    pub evidence: Option<ShapeMatchEvidence>,
}

/// تابع سطح بالا برای اسکن کل برد
pub fn match_board_from_csv<M: ShapeBasedMatcher>(
    request: &BoardMatchRequest,
    image: &Mat,                          // تصویر فعلی برد (یا بخشی از آن)
    matcher: &M,
    store: &ModelStore,
    find_params: &FindParams,
) -> Result<Vec<PlacementMatchResult>, BoardError> {
    let mut results = Vec::with_capacity(request.placements.len());

    for p in &request.placements {
        // 1. ساخت ROI محدود از مختصات CSV
        let roi = p.to_roi(
            request.mm_to_pixel,
            request.roi_half_size_px,
            request.origin_offset_px,
        );

        // 2. بارگذاری مدل مربوط به part_id
        let model = store
            .load(&p.part_id, &p.part_id) // در نسخه ساده class_id = part_id
            .map_err(|_| BoardError::ModelNotFound(p.part_id.clone()))?;

        // 3. تطبیق فقط داخل ROI
        let matches = matcher
            .find(image, std::slice::from_ref(&model), Some(roi), find_params)
            .unwrap_or_default();

        let best = matches.first();
        let acceptable = best
            .map(|m| m.score >= find_params.min_score)
            .unwrap_or(false);

        let evidence = if !matches.is_empty() {
            Some(ShapeMatchEvidence {
                camera_id: request.camera_id.clone(),
                timestamp: chrono::Utc::now(),
                model_id: model.id.clone(),
                matches: matches.clone(),
                search_region: Some(roi),
                params_used: find_params.clone(),
                residual_ok: best.and_then(|m| m.residual).map(|r| r < 2.0).unwrap_or(false),
                clarity_proof_id: None,
            })
        } else {
            None
        };

        results.push(PlacementMatchResult {
            ref_des: p.ref_des.clone(),
            part_id: p.part_id.clone(),
            expected_mm: (p.x_mm, p.y_mm),
            found_px: best.map(|m| (m.x, m.y)),
            score: best.map(|m| m.score).unwrap_or(0.0),
            residual: best.and_then(|m| m.residual),
            acceptable,
            evidence,
        });
    }

    Ok(results)
}

/// نسخه Batch موازی با Rayon
/// چند Placement را همزمان پردازش می‌کند (مناسب وقتی تعداد قطعات زیاد است).
pub fn match_board_from_csv_parallel<M: ShapeBasedMatcher + Sync>(
    request: &BoardMatchRequest,
    image: &Mat,
    matcher: &M,
    store: &ModelStore,
    find_params: &FindParams,
) -> Result<Vec<PlacementMatchResult>, BoardError> {
    let results: Vec<PlacementMatchResult> = request
        .placements
        .par_iter()
        .filter_map(|p| {
            let roi = p.to_roi(
                request.mm_to_pixel,
                request.roi_half_size_px,
                request.origin_offset_px,
            );

            let model = store.load(&p.part_id, &p.part_id).ok()?;

            let matches = matcher
                .find(image, std::slice::from_ref(&model), Some(roi), find_params)
                .unwrap_or_default();

            let best = matches.first();
            let acceptable = best.map(|m| m.score >= find_params.min_score).unwrap_or(false);

            Some(PlacementMatchResult {
                ref_des: p.ref_des.clone(),
                part_id: p.part_id.clone(),
                expected_mm: (p.x_mm, p.y_mm),
                found_px: best.map(|m| (m.x, m.y)),
                score: best.map(|m| m.score).unwrap_or(0.0),
                residual: best.and_then(|m| m.residual),
                acceptable,
                evidence: None, // برای سادگی در نسخه موازی؛ در صورت نیاز می‌توان پر کرد
            })
        })
        .collect();

    Ok(results)
}

/// نسخه Async کامل — مناسب Supervisor و Teach
/// کار سنگین CPU را با spawn_blocking آفلود می‌کند.
pub async fn match_board_from_csv_async<M>(
    request: BoardMatchRequest,
    image: Mat,
    matcher: std::sync::Arc<M>,
    store: std::sync::Arc<ModelStore>,
    find_params: FindParams,
) -> Result<Vec<PlacementMatchResult>, BoardError>
where
    M: ShapeBasedMatcher + Send + Sync + 'static,
{
    tokio::task::spawn_blocking(move || {
        match_board_from_csv(&request, &image, matcher.as_ref(), store.as_ref(), &find_params)
    })
    .await
    .map_err(|_| BoardError::MatchFailed("spawn_blocking failed".into()))?
}
