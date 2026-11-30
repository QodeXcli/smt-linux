//! مدل زمان واقعی حرکت — قلب تخمین دقیق برد

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TimeModel {
    pub max_speed_mm_s: f64,
    pub acceleration_mm_s2: f64,
    pub pick_time_s: f64,
    pub place_time_s: f64,
    pub nozzle_change_s: f64,
}

impl Default for TimeModel {
    fn default() -> Self {
        Self {
            max_speed_mm_s: 800.0,
            acceleration_mm_s2: 8000.0,
            pick_time_s: 0.12,
            place_time_s: 0.10,
            nozzle_change_s: 0.35,
        }
    }
}

impl TimeModel {
    /// تخمین زمان کل یک ترتیب
    pub fn estimate(&self, sequence: &[usize]) -> f64 {
        if sequence.is_empty() {
            return 0.0;
        }
        let mut total = 0.0;
        // زمان pick/place برای هر قطعه
        total += sequence.len() as f64 * (self.pick_time_s + self.place_time_s);

        // زمان حرکت بین نقاط (مدل ساده ذوزنقه‌ای)
        for _ in 1..sequence.len() {
            let distance = 25.0; // در نسخه واقعی از مختصات واقعی محاسبه شود
            total += self.move_time(distance);
        }
        total
    }

    fn move_time(&self, distance_mm: f64) -> f64 {
        // مدل ساده: زمان شتاب + سرعت ثابت
        let t_accel = self.max_speed_mm_s / self.acceleration_mm_s2;
        let d_accel = 0.5 * self.acceleration_mm_s2 * t_accel * t_accel;
        if distance_mm < 2.0 * d_accel {
            // مثلثی
            (2.0 * distance_mm / self.acceleration_mm_s2).sqrt()
        } else {
            2.0 * t_accel + (distance_mm - 2.0 * d_accel) / self.max_speed_mm_s
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BoardTimeEstimate {
    pub total_seconds: f64,
    pub placement_count: usize,
    pub sequence: Vec<usize>,
    pub algorithm: String,
}
