use serde::{Deserialize, Serialize};
use chrono::{DateTime, Utc};

/// اثبات وضوح تصویر — بدون این هیچ عملیات vision مجاز نیست
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ClarityProof {
    pub id: String,
    pub camera_id: String,
    pub timestamp: DateTime<Utc>,
    pub sharpness: f64,          // واریانس لاپلاسین
    pub brightness: f64,         // میانگین روشنایی
    pub contrast: f64,
    pub exposure_us: u32,
    pub gain_db: f32,
    pub light_on: bool,
    pub acceptable: bool,
}

impl ClarityProof {
    pub fn is_valid(&self) -> bool {
        self.acceptable && self.sharpness >= 45.0
    }
}
