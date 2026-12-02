//! Board scan from pickandplace.csv
//!
//! Without opencv: returns empty results.
//! With opencv feature: performs ROI-limited shape matching.

use crate::job::{Placement, BoardMatchRequest};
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
    pub score: f64,
    pub residual: Option<f64>,
    pub acceptable: bool,
}

/// High-level board scan. Without opencv, returns empty results.
pub fn match_board_from_csv(
    request: &BoardMatchRequest,
    _image: &[u8],
) -> Result<Vec<PlacementMatchResult>, BoardError> {
    // Without opencv, we cannot perform real matching.
    // Return results with zero scores so the caller knows nothing was found.
    let results: Vec<PlacementMatchResult> = request
        .placements
        .iter()
        .map(|p| PlacementMatchResult {
            ref_des: p.ref_des.clone(),
            part_id: p.part_id.clone(),
            expected_mm: (p.x_mm, p.y_mm),
            found_px: None,
            score: 0.0,
            residual: None,
            acceptable: false,
        })
        .collect();

    Ok(results)
}

#[cfg(feature = "opencv")]
mod opencv_scan {
    use super::*;
    use opencv::core::Mat;
    use crate::shape::{ShapeBasedMatcher, ShapeMatchEvidence, FindParams, ModelStore};

    pub fn match_board_from_csv_opencv<M: ShapeBasedMatcher>(
        request: &BoardMatchRequest,
        image: &Mat,
        matcher: &M,
        store: &ModelStore,
        find_params: &FindParams,
    ) -> Result<Vec<PlacementMatchResult>, BoardError> {
        let mut results = Vec::with_capacity(request.placements.len());

        for p in &request.placements {
            let model = store
                .load(&p.part_id, &p.part_id)
                .map_err(|_| BoardError::ModelNotFound(p.part_id.clone()))?;

            let matches = matcher
                .find(image, std::slice::from_ref(&model), None, find_params)
                .unwrap_or_default();

            let best = matches.first();
            let acceptable = best
                .map(|m| m.score >= find_params.min_score)
                .unwrap_or(false);

            results.push(PlacementMatchResult {
                ref_des: p.ref_des.clone(),
                part_id: p.part_id.clone(),
                expected_mm: (p.x_mm, p.y_mm),
                found_px: best.map(|m| (m.x, m.y)),
                score: best.map(|m| m.score).unwrap_or(0.0),
                residual: best.and_then(|m| m.residual),
                acceptable,
            });
        }

        Ok(results)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_placements_returns_empty() {
        let request = BoardMatchRequest {
            placements: vec![],
            camera_id: "top".into(),
            mm_to_pixel: 100.0,
            roi_half_size_px: 50,
            origin_offset_px: (0.0, 0.0),
        };
        let results = match_board_from_csv(&request, &[]).unwrap();
        assert!(results.is_empty());
    }
}
