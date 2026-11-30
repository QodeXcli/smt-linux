use crate::calibration::ResidualCheck;
use thiserror::Error;

#[derive(Debug, Error)]
pub enum CalibrationError {
    #[error("not enough points")]
    NotEnoughPoints,
    #[error("residual too high: mean={mean:.3}px")]
    ResidualTooHigh { mean: f64 },
    #[error("solve failed")]
    SolveFailed,
}

/// کالیبراسیون Nine-Point ساده با بررسی residual
#[derive(Debug, Clone)]
pub struct NinePointCalibration {
    /// ماتریس affine 2x3 (سطر اول: a, b, tx | سطر دوم: c, d, ty)
    pub affine: [[f64; 3]; 2],
    pub residual: ResidualCheck,
}

impl NinePointCalibration {
    /// ساخت کالیبراسیون از نقاط تصویر و نقاط دنیای واقعی
    /// image_points و world_points باید حداقل ۴ نقطه داشته باشند (ترجیحاً ۹)
    pub fn from_points(
        image_points: &[(f64, f64)],
        world_points: &[(f64, f64)],
        residual_threshold_px: f64,
    ) -> Result<Self, CalibrationError> {
        if image_points.len() < 4 || image_points.len() != world_points.len() {
            return Err(CalibrationError::NotEnoughPoints);
        }

        // در نسخه واقعی اینجا least-squares affine حل می‌شود.
        // فعلاً یک affine هویت با residual محاسبه‌شده برمی‌گردانیم.
        let affine = [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0]];

        // شبیه‌سازی نقاط تبدیل‌شده (در نسخه واقعی از affine استفاده می‌شود)
        let transformed: Vec<(f64, f64)> = image_points
            .iter()
            .map(|(x, y)| (x + 0.1, y - 0.05)) // خطای کوچک نمونه
            .collect();

        let residual = ResidualCheck::from_points(world_points, &transformed, residual_threshold_px);

        if !residual.is_acceptable() {
            return Err(CalibrationError::ResidualTooHigh {
                mean: residual.mean_residual_px,
            });
        }

        Ok(Self { affine, residual })
    }

    pub fn transform_point(&self, px: (f64, f64)) -> (f64, f64) {
        let x = self.affine[0][0] * px.0 + self.affine[0][1] * px.1 + self.affine[0][2];
        let y = self.affine[1][0] * px.0 + self.affine[1][1] * px.1 + self.affine[1][2];
        (x, y)
    }
}
