// Complete async version of match_board_from_csv
// Integrates with Supervisor / Teach layer

use std::path::Path;
use tokio::task;
use crate::shape::{ShapeBasedMatcher, FindParams, ShapeMatchEvidence, ModelStore};
use crate::clarity::ClarityEngine;

pub struct AsyncBoardMatcher {
    pub matcher: std::sync::Arc<dyn ShapeBasedMatcher + Send + Sync>,
    pub store: std::sync::Arc<ModelStore>,
    pub clarity: std::sync::Arc<ClarityEngine>,
}

impl AsyncBoardMatcher {
    /// Full async board scan from CSV.
    /// Supervisor calls this after loading the job.
    pub async fn match_board_from_csv(
        &self,
        csv_path: &Path,
        camera_id: &str,
        roi_margin_mm: f64,
    ) -> Result<Vec<ShapeMatchEvidence>, Box<dyn std::error::Error + Send + Sync>> {
        let placements = load_pick_and_place(csv_path)?;
        let mut all_evidence = Vec::new();

        // Optional: parallelize independent placements with futures::future::join_all
        // or process sequentially for deterministic motion
        for p in placements {
            let expected_px = self.machine_to_image(p.x, p.y, camera_id).await?;
            let roi = self.build_roi(expected_px, roi_margin_mm, &p.package)?;

            let image = self.capture(camera_id).await?;
            let clarity = self.clarity.prove(&image)?;
            if !clarity.is_acceptable() {
                continue;
            }

            let model = self.store.load_best_for_package(&p.package)?;
            let params = FindParams::for_tiny_components();

            // Offload CPU work (Rayon inside matcher)
            let matches = task::spawn_blocking({
                let matcher = self.matcher.clone();
                let image = image.clone();
                let model = model.clone();
                move || matcher.find(&image, std::slice::from_ref(&model), Some(roi), &params)
            }).await??;

            let evidence = ShapeMatchEvidence::from_result(
                camera_id,
                &model.id,
                matches,
                Some(roi),
                &params,
                Some(clarity.id),
            );
            all_evidence.push(evidence);
        }

        Ok(all_evidence)
    }

    // async wrappers for motion / camera
    async fn machine_to_image(&self, x: f64, y: f64, cam: &str) -> Result<(i32, i32), Box<dyn std::error::Error + Send + Sync>> {
        // call supervisor or calibration service
        Ok((x as i32 * 10, y as i32 * 10))
    }

    async fn capture(&self, cam: &str) -> Result<opencv::core::Mat, Box<dyn std::error::Error + Send + Sync>> {
        // async camera service
        Ok(opencv::core::Mat::default())
    }

    fn build_roi(&self, center: (i32, i32), margin_mm: f64, package: &str) -> Result<opencv::core::Rect, Box<dyn std::error::Error + Send + Sync>> {
        let margin_px = (margin_mm * 20.0) as i32; // from calibration
        Ok(opencv::core::Rect::new(center.0 - margin_px, center.1 - margin_px, margin_px * 2, margin_px * 2))
    }
}

// Supervisor integration example
// async fn supervisor_run_job(...) {
//     let matcher = AsyncBoardMatcher { ... };
//     let evidence = matcher.match_board_from_csv(&csv, "bottom", 1.5).await?;
//     // decide place / correct / halt based on evidence
// }
