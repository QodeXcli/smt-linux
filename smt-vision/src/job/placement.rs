use serde::{Deserialize, Serialize};
use opencv::core::Rect;

/// یک ردیف از فایل pickandplace.csv
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Placement {
    pub ref_des: String,          // مثلاً R12, C3, U1
    pub part_id: String,          // شناسه قطعه برای پیدا کردن ShapeModel
    pub x_mm: f64,                // مختصات X در فایل (mm)
    pub y_mm: f64,                // مختصات Y در فایل (mm)
    pub rotation_deg: f64,        // چرخش
    pub side: String,             // Top / Bottom
}

/// درخواست تطبیق کل برد
#[derive(Debug, Clone)]
pub struct BoardMatchRequest {
    pub camera_id: String,
    pub placements: Vec<Placement>,
    /// ضریب تبدیل mm به پیکسل (از کالیبراسیون)
    pub mm_to_pixel: f64,
    /// اندازه ROI بر حسب پیکسل (نصف عرض/ارتفاع)
    pub roi_half_size_px: i32,
    /// آفست مبدا برد در تصویر (در صورت نیاز)
    pub origin_offset_px: (i32, i32),
}

impl Placement {
    /// تبدیل مختصات فایل به ROI در تصویر
    pub fn to_roi(&self, mm_to_pixel: f64, half_size: i32, origin: (i32, i32)) -> Rect {
        let cx = (self.x_mm * mm_to_pixel) as i32 + origin.0;
        let cy = (self.y_mm * mm_to_pixel) as i32 + origin.1;
        Rect::new(
            cx - half_size,
            cy - half_size,
            half_size * 2,
            half_size * 2,
        )
    }
}
