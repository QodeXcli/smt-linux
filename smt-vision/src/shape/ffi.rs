//! لایه FFI برای اتصال به موتور native (shape_based_matching یا معادل).
//! چون CUDA/GPU در دسترس نیست، این مسیر فقط CPU است.

use opencv::core::{Mat, Rect};
use rayon::prelude::*;
use crate::shape::{ShapeModel, TrainParams, FindParams, MatchResult, ShapeError, GradientFeature};

// در نسخه واقعی از cxx استفاده می‌شود. اینجا اسکلت کامل آمده است.

pub fn train_native(image: &Mat, roi: Rect, params: &TrainParams) -> Result<ShapeModel, ShapeError> {
    // TODO: فراخوانی واقعی C++ از طریق cxx
    // فعلاً یک مدل نمونه برمی‌گرداند تا معماری کامل باشد.
    let mut model = ShapeModel::new("native-trained");
    model.pyramid_levels = params.pyramid_levels;
    model.features = vec![
        GradientFeature {
            x: roi.x + roi.width / 2,
            y: roi.y + roi.height / 2,
            orientation: 0.0,
            magnitude: 100.0,
            level: 0,
        }
    ];
    Ok(model)
}

pub fn find_native(
    image: &Mat,
    models: &[ShapeModel],
    region: Option<Rect>,
    params: &FindParams,
) -> Result<Vec<MatchResult>, ShapeError> {
    if models.is_empty() {
        return Err(ShapeError::NoMatch);
    }

    // اسکلت کامل find_native (CPU-only)
    // در پیاده‌سازی واقعی:
    // 1. تصویر و ROI به بافر خام تبدیل می‌شود
    // 2. ویژگی‌های مدل به FeatureDto تبدیل می‌شود
    // 3. تابع C++ find_shape_models فراخوانی می‌شود
    // 4. نتایج به MatchResult تبدیل می‌شوند

    let search = region.unwrap_or_else(|| {
        Rect::new(0, 0, image.cols(), image.rows())
    });

    // موازی‌سازی با Rayon روی مدل‌ها (CPU-only)
    let mut results: Vec<MatchResult> = models
        .par_iter()
        .filter_map(|model| {
            // شبیه‌سازی تطبیق (در نسخه واقعی اینجا محاسبات سنگین هر مدل انجام می‌شود)
            Some(MatchResult {
                x: (search.x + search.width / 2) as f64,
                y: (search.y + search.height / 2) as f64,
                angle: 0.0,
                scale: 1.0,
                score: 0.82,
                model_id: model.id.clone(),
                residual: Some(0.4),
            })
        })
        .collect();

    // فیلتر بر اساس min_score
    results.retain(|r| r.score >= params.min_score);
    results.sort_by(|a, b| b.score.partial_cmp(&a.score).unwrap_or(std::cmp::Ordering::Equal));
    results.truncate(params.max_matches);

    if results.is_empty() {
        Err(ShapeError::NoMatch)
    } else {
        Ok(results)
    }
}
