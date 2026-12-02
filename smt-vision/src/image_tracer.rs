//! All Image Tracer — industrial level.
//!
//! Stores component recognition images with compression, metadata,
//! and N-point verification linking for offline analysis.

use serde::{Serialize, Deserialize};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::io::{self, Write};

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
    pub n_point_links: Vec<String>,
    pub compressed: bool,
}

#[derive(Debug, Default)]
pub struct ImageTracer {
    records: Vec<ImageRecord>,
    by_pcb: HashMap<String, Vec<usize>>,
    by_ref: HashMap<String, Vec<usize>>,
    storage_dir: PathBuf,
}

impl ImageTracer {
    pub fn new(storage_dir: impl Into<PathBuf>) -> Self {
        Self {
            records: Vec::new(),
            by_pcb: HashMap::new(),
            by_ref: HashMap::new(),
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
        n_point_links: Vec<String>,
    ) -> Result<String, io::Error> {
        let id = uuid::Uuid::new_v4().to_string();
        let file_name = format!("{id}.bin");
        let file_path = self.storage_dir.join(&file_name);
        std::fs::create_dir_all(&self.storage_dir)?;

        let compressed = image_bytes.len() > 1024;
        let data = if compressed {
            simple_compress(image_bytes)
        } else {
            image_bytes.to_vec()
        };
        std::fs::write(&file_path, &data)?;

        let record = ImageRecord {
            id: id.clone(),
            pcb_id: pcb_id.into(),
            ref_des: ref_des.into(),
            part_id: part_id.into(),
            timestamp: chrono::Utc::now(),
            file_path,
            score,
            result: result.into(),
            n_point_links,
            compressed,
        };

        let idx = self.records.len();
        self.by_pcb.entry(pcb_id.into()).or_default().push(idx);
        self.by_ref.entry(ref_des.into()).or_default().push(idx);
        self.records.push(record);
        Ok(id)
    }

    pub fn search_by_pcb(&self, pcb_id: &str) -> Vec<&ImageRecord> {
        self.by_pcb.get(pcb_id).map(|idxs| idxs.iter().map(|&i| &self.records[i]).collect()).unwrap_or_default()
    }

    pub fn search_by_ref(&self, ref_des: &str) -> Vec<&ImageRecord> {
        self.by_ref.get(ref_des).map(|idxs| idxs.iter().map(|&i| &self.records[i]).collect()).unwrap_or_default()
    }

    pub fn n_point_linked(&self, id: &str) -> Vec<&ImageRecord> {
        if let Some(rec) = self.records.iter().find(|r| r.id == id) {
            rec.n_point_links.iter().filter_map(|link_id| self.records.iter().find(|r| r.id == *link_id)).collect()
        } else {
            Vec::new()
        }
    }

    pub fn total_images(&self) -> usize {
        self.records.len()
    }
}

fn simple_compress(data: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(data.len() / 2);
    let mut i = 0;
    while i < data.len() {
        let b = data[i];
        let mut count = 1u8;
        while i + count as usize < data.len() && data[i + count as usize] == b && count < 255 {
            count += 1;
        }
        out.push(count);
        out.push(b);
        i += count as usize;
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::env;

    #[test]
    fn stores_with_n_point() {
        let dir = env::temp_dir().join("smt-tracer-test2");
        let mut tracer = ImageTracer::new(&dir);
        let id = tracer.store("PCB1", "R1", "0402", b"fake-image-data-here", 0.95, "OK", vec![]).unwrap();
        assert!(!id.is_empty());
        assert_eq!(tracer.search_by_pcb("PCB1").len(), 1);
        let _ = std::fs::remove_dir_all(dir);
    }
}
