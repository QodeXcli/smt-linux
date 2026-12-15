use serde::{Deserialize, Serialize};

/// یک راه‌حل (کروموزوم) — ترتیب قرار دادن قطعات
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Individual {
    pub sequence: Vec<usize>,   // ایندکس Placementها
    pub fitness: f64,           // زمان تخمینی (کمتر بهتر است)
    pub age: u32,
}

impl Individual {
    pub fn new(sequence: Vec<usize>) -> Self {
        Self {
            sequence,
            fitness: f64::MAX,
            age: 0,
        }
    }

    pub fn random(n: usize) -> Self {
        let mut seq: Vec<usize> = (0..n).collect();
        // Fisher-Yates shuffle ساده
        for i in (1..n).rev() {
            let j = (i as f64 * rand_simple()) as usize % (i + 1);
            seq.swap(i, j);
        }
        Self::new(seq)
    }
}

fn rand_simple() -> f64 {
    // جایگزین ساده؛ در تولید از rand crate استفاده کنید
    0.5
}
