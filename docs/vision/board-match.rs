// Complete high-level board matching from pickandplace.csv
// smt-vision/src/board/match.rs

use std::path::Path;
use serde::Deserialize;
use opencv::core::Rect;
use crate::shape::{ShapeBasedMatcher, FindParams, ShapeMatchEvidence, ModelStore};
use crate::clarity::ClarityEngine;

#[derive(Debug, Deserialize)]
pub struct Placement {
    pub designator: String,
    pub x: f64,          // mm
    pub y: f64,
    pub rotation: f64,
    pub package: String,
    pub side: String,    // Top / Bottom
}

pub struct BoardMatcher {
    pub matcher: ShapeBasedMatcher,
    pub store: ModelStore,
    pub clarity: ClarityEngine,
    // camera calibration, machine transform, etc.
}

impl BoardMatcher {
    /// Full board scan + match against pickandplace.csv
    /// Returns Evidence for every placement that was attempted.
    pub async fn match_board_from_csv(
        &self,
        csv_path: &Path,
        camera_id: &str,
        roi_margin_mm: f64,
    ) -> Result<Vec<ShapeMatchEvidence>, Box<dyn std::error::Error>> {
        // 1. Parse CSV
        let placements = load_pick_and_place(csv_path)?;

        let mut all_evidence = Vec::new();

        for p in placements {
            // 2. Convert machine/mm coords to image ROI (via calibration)
            let expected_px = self.machine_to_image(p.x, p.y, camera_id)?;
            let roi = self.build_roi(expected_px, roi_margin_mm, &p.package)?;

            // 3. Capture + Clarity gate
            let image = self.capture(camera_id).await?;
            let clarity = self.clarity.prove(&image)?;
            if !clarity.is_acceptable() {
                // produce rejected evidence and continue or abort
                continue;
            }

            // 4. Load model for package
            let model = self.store.load_best_for_package(&p.package)?;

            // 5. Match inside ROI (CPU, can be offloaded)
            let params = FindParams::for_tiny_components();
            let matches = tokio::task::spawn_blocking({
                let matcher = self.matcher.clone();
                let image = image.clone();
                let model = model.clone();
                move || matcher.find(&image, std::slice::from_ref(&model), Some(roi), &params)
            }).await??;

            // 6. Build Evidence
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

    fn build_roi(&self, center: (i32, i32), margin_mm: f64, package: &str) -> Result<Rect, Box<dyn std::error::Error>> {
        // Convert margin mm to pixels using camera scale
        let margin_px = (margin_mm * self.px_per_mm(package)) as i32;
        Ok(Rect::new(
            center.0 - margin_px,
            center.1 - margin_px,
            margin_px * 2,
            margin_px * 2,
        ))
    }

    // placeholders for calibration, capture, etc.
    fn machine_to_image(&self, x: f64, y: f64, _cam: &str) -> Result<(i32, i32), Box<dyn std::error::Error>> {
        // apply affine transform from board calibration
        Ok((x as i32 * 10, y as i32 * 10))
    }

    fn px_per_mm(&self, _pkg: &str) -> f64 { 20.0 }

    async fn capture(&self, _cam: &str) -> Result<opencv::core::Mat, Box<dyn std::error::Error>> {
        // call camera service
        Ok(opencv::core::Mat::default())
    }
}

fn load_pick_and_place(path: &Path) -> Result<Vec<Placement>, Box<dyn std::error::Error>> {
    let mut rdr = csv::Reader::from_path(path)?;
    let mut out = Vec::new();
    for result in rdr.deserialize() {
        let p: Placement = result?;
        out.push(p);
    }
    Ok(out)
}
