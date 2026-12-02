//! All Image Tracer — Yamaha AIT style.
//!
//! Stores every component recognition image with metadata.
//! Enables offline defect analysis without slowing production.

use serde::{Serialize, Deserialize};
use std::collections::HashMap;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ImageRecord {
    pub id: String,
    pub pcb_id: String,
    pub ref_des: String,
    pub part_id: String,
    pub timestamp: chrono::DateTime<chrono::Utc>,
    pub file_path: PathBuf,
    pub score: f64,
    pub result: String,
}

#[derive(Debug, Default)]
pub struct ImageTracer {
    records: Vec<ImageRecord>,
    by_pcb: HashMap<String, Vec<usize>>,
    storage_dir: PathBuf,
}

impl ImageTracer {
    pub fn new(storage_dir: impl Into<PathBuf>) -> Self {
        Self {
            records: Vec::new(),
            by_pcb: HashMap::new(),
            storage_dir: storage_dir.into(),
        }
    }

    pub fn store(
        &mut self,
        pcb_id: &str,
        ref_des: &str,
        part_id: &str,
        image_bytes: &[u8],
        score: f64,
        result: &str,
    ) -> Result<String, std::io::Error> {
        let id = uuid::Uuid::new_v4().to_string();
        let file_name = format!("{id}.bin");
        let file_path = self.storage_dir.join(&file_name);
        std::fs::create_dir_all(&self.storage_dir)?;
        std::fs::write(&file_path, image_bytes)?;

        let record = ImageRecord {
            id: id.clone(),
            pcb_id: pcb_id.into(),
            ref_des: ref_des.into(),
            part_id: part_id.into(),
            timestamp: chrono::Utc::now(),
            file_path,
            score,
            result: result.into(),
        };

        let idx = self.records.len();
        self.by_pcb.entry(pcb_id.into()).or_default().push(idx);
        self.records.push(record);
        Ok(id)
    }

    pub fn search_by_pcb(&self, pcb_id: &str) -> Vec<&ImageRecord> {
        self.by_pcb
            .get(pcb_id)
            .map(|idxs| idxs.iter().map(|&i| &self.records[i]).collect())
            .unwrap_or_default()
    }

    pub fn total_images(&self) -> usize {
        self.records.len()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::env;

    #[test]
    fn stores_and_retrieves() {
        let dir = env::temp_dir().join("smt-tracer-test");
        let mut tracer = ImageTracer::new(&dir);
        let id = tracer.store("PCB1", "R1", "0402", b"fake-image", 0.95, "OK").unwrap();
        assert!(!id.is_empty());
        assert_eq!(tracer.search_by_pcb("PCB1").len(), 1);
        let _ = std::fs::remove_dir_all(dir);
    }
}
