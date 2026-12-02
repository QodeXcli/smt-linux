use serde::{Deserialize, Serialize};

/// یک ردیف از فایل pickandplace.csv
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Placement {
    pub ref_des: String,
    pub part_id: String,
    pub x_mm: f64,
    pub y_mm: f64,
    pub rotation_deg: f64,
    pub side: String,
}

/// درخواست تطبیق کل برد
#[derive(Debug, Clone)]
pub struct BoardMatchRequest {
    pub camera_id: String,
    pub placements: Vec<Placement>,
    pub mm_to_pixel: f64,
    pub roi_half_size_px: i32,
    pub origin_offset_px: (i32, i32),
}

impl Placement {
    /// تبدیل مختصات فایل به ROI (x, y, width, height)
    pub fn to_roi(&self, mm_to_pixel: f64, half_size: i32, origin: (i32, i32)) -> (i32, i32, i32, i32) {
        let cx = (self.x_mm * mm_to_pixel) as i32 + origin.0;
        let cy = (self.y_mm * mm_to_pixel) as i32 + origin.1;
        (
            cx - half_size,
            cy - half_size,
            half_size * 2,
            half_size * 2,
        )
    }
}
