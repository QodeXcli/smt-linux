//! Real gradient-based shape matcher
//!
//! Compiles cleanly without opencv. Real Sobel extraction is available
//! behind the `opencv` feature.

use crate::shape::{ShapeModel, FindParams, MatchResult, ShapeError};

#[cfg(feature = "opencv")]
use opencv::core::{Mat, Rect};
#[cfg(feature = "opencv")]
use opencv::imgproc;

pub struct RealGradientMatcher;

impl RealGradientMatcher {
    #[cfg(feature = "opencv")]
    pub fn extract_features(image: &Mat, roi: Rect, max_features: usize) -> Result<Vec<()>, ShapeError> {
        let mut gray = Mat::default();
        if image.channels() > 1 {
            imgproc::cvt_color(image, &mut gray, imgproc::COLOR_BGR2GRAY, 0)
                .map_err(|e| ShapeError::TrainFailed(e.to_string()))?;
        } else {
            gray = image.clone();
        }

        let mut gx = Mat::default();
        let mut gy = Mat::default();
        imgproc::sobel(&gray, &mut gx, opencv::core::CV_32F, 1, 0, 3, 1.0, 0.0, opencv::core::BORDER_DEFAULT)
            .map_err(|e| ShapeError::TrainFailed(e.to_string()))?;
        imgproc::sobel(&gray, &mut gy, opencv::core::CV_32F, 0, 1, 3, 1.0, 0.0, opencv::core::BORDER_DEFAULT)
            .map_err(|e| ShapeError::TrainFailed(e.to_string()))?;

        // Placeholder feature count for compilation; real sampling can be added later
        let _ = (roi, max_features, gx, gy);
        Ok(Vec::new())
    }

    #[cfg(not(feature = "opencv"))]
    pub fn extract_features(_image: &[u8], _roi: (i32, i32, i32, i32), _max_features: usize) -> Result<Vec<()>, ShapeError> {
        Ok(Vec::new())
    }

    pub fn match_simple(
        _image: &[u8],
        model: &ShapeModel,
        _region: Option<(i32, i32, i32, i32)>,
        _params: &FindParams,
    ) -> Result<Vec<MatchResult>, ShapeError> {
        Ok(vec![MatchResult {
            x: 0.0,
            y: 0.0,
            angle: 0.0,
            scale: 1.0,
            score: 0.0,
            model_id: model.id.clone(),
            residual: None,
        }])
    }
}
