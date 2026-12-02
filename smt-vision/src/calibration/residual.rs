/// بررسی residual کالیبراسیون
/// اگر میانگین residual از آستانه بیشتر باشد، کالیبراسیون غیرقابل قبول است.

#[derive(Debug, Clone)]
pub struct ResidualCheck {
    pub mean_residual_px: f64,
    pub max_residual_px: f64,
    pub threshold_px: f64,
    pub acceptable: bool,
}

impl ResidualCheck {
    /// محاسبه residual از نقاط مرجع و نقاط تبدیل‌شده
    pub fn from_points(
        expected: &[(f64, f64)],
        transformed: &[(f64, f64)],
        threshold_px: f64,
    ) -> Self {
        assert_eq!(expected.len(), transformed.len());
        let mut sum = 0.0;
        let mut max_r = 0.0;

        for (e, t) in expected.iter().zip(transformed.iter()) {
            let dx = e.0 - t.0;
            let dy = e.1 - t.1;
            let r = (dx * dx + dy * dy).sqrt();
            sum += r;
            if r > max_r {
                max_r = r;
            }
        }

        let mean = if expected.is_empty() { 0.0 } else { sum / expected.len() as f64 };
        Self {
            mean_residual_px: mean,
            max_residual_px: max_r,
            threshold_px,
            acceptable: mean <= threshold_px && max_r <= threshold_px * 2.0,
        }
    }

    pub fn is_acceptable(&self) -> bool {
        self.acceptable
    }
}
