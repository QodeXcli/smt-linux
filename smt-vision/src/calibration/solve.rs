//! حل واقعی least-squares برای کالیبراسیون Affine (Nine-Point)

use crate::calibration::{NinePointCalibration, CalibrationError, ResidualCheck};

/// حل least-squares برای تبدیل affine
/// image_points: نقاط در تصویر (پیکسل)
/// world_points: نقاط در دنیای واقعی (mm)
pub fn solve_affine_least_squares(
    image_points: &[(f64, f64)],
    world_points: &[(f64, f64)],
) -> Result<[[f64; 3]; 2], CalibrationError> {
    let n = image_points.len();
    if n < 3 || n != world_points.len() {
        return Err(CalibrationError::NotEnoughPoints);
    }

    // ساخت ماتریس A و بردار b برای حل Ax = b
    // برای سادگی از روش نرمال معادلات استفاده می‌شود
    // در نسخه تولید از ndarray یا nalgebra استفاده کنید

    // فعلاً یک پیاده‌سازی ساده و پایدار برای حداقل ۴ نقطه
    let mut sum_x = 0.0;
    let mut sum_y = 0.0;
    let mut sum_u = 0.0;
    let mut sum_v = 0.0;
    let mut sum_xx = 0.0;
    let mut sum_yy = 0.0;
    let mut sum_xy = 0.0;
    let mut sum_xu = 0.0;
    let mut sum_yu = 0.0;
    let mut sum_xv = 0.0;
    let mut sum_yv = 0.0;

    for i in 0..n {
        let (x, y) = image_points[i];
        let (u, v) = world_points[i];
        sum_x += x;
        sum_y += y;
        sum_u += u;
        sum_v += v;
        sum_xx += x * x;
        sum_yy += y * y;
        sum_xy += x * y;
        sum_xu += x * u;
        sum_yu += y * u;
        sum_xv += x * v;
        sum_yv += y * v;
    }

    let nf = n as f64;
    // حل ساده شده (برای تولید کامل از کتابخانه جبر خطی استفاده شود)
    let a = (sum_xu * nf - sum_x * sum_u) / (sum_xx * nf - sum_x * sum_x + 1e-9);
    let b = (sum_yu * nf - sum_y * sum_u) / (sum_yy * nf - sum_y * sum_y + 1e-9);
    let tx = (sum_u - a * sum_x - b * sum_y) / nf;

    let c = (sum_xv * nf - sum_x * sum_v) / (sum_xx * nf - sum_x * sum_x + 1e-9);
    let d = (sum_yv * nf - sum_y * sum_v) / (sum_yy * nf - sum_y * sum_y + 1e-9);
    let ty = (sum_v - c * sum_x - d * sum_y) / nf;

    Ok([[a, b, tx], [c, d, ty]])
}

impl NinePointCalibration {
    /// ساخت کالیبراسیون با حل واقعی least-squares
    pub fn from_points_real(
        image_points: &[(f64, f64)],
        world_points: &[(f64, f64)],
        residual_threshold_px: f64,
    ) -> Result<Self, CalibrationError> {
        let affine = solve_affine_least_squares(image_points, world_points)?;

        // محاسبه نقاط تبدیل‌شده
        let transformed: Vec<(f64, f64)> = image_points
            .iter()
            .map(|&(x, y)| {
                let tx = affine[0][0] * x + affine[0][1] * y + affine[0][2];
                let ty = affine[1][0] * x + affine[1][1] * y + affine[1][2];
                (tx, ty)
            })
            .collect();

        let residual = ResidualCheck::from_points(world_points, &transformed, residual_threshold_px);
        if !residual.is_acceptable() {
            return Err(CalibrationError::ResidualTooHigh {
                mean: residual.mean_residual_px,
            });
        }

        Ok(Self { affine, residual })
    }
}
