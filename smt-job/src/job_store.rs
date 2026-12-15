//! Industrial Job Store.
//!
//! Persists verified production programs. One-time camera verification.
//! Same board + panel config skips re-verification on reload.

use serde::{Serialize, Deserialize};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::fs;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VerifiedJob {
    pub id: String,
    pub name: String,
    pub rows: u32,
    pub cols: u32,
    pub step_x_mm: f64,
    pub step_y_mm: f64,
    pub parts_count: u32,
    pub verified_at: chrono::DateTime<chrono::Utc>,
    pub camera_proof: CameraProof,
    pub feeder_assignment: HashMap<String, u32>,
    pub nozzle_assignment: HashMap<String, u32>,
    pub production_runs: u64,
    pub last_run_at: Option<chrono::DateTime<chrono::Utc>>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CameraProof {
    pub fiducials_matched: u32,
    pub boards_detected: u32,
    pub boards_expected: u32,
    pub orientation_ok: bool,
    pub residual_mm: f64,
    pub timestamp: chrono::DateTime<chrono::Utc>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProductionRequest {
    pub job_id: String,
    pub quantity: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProductionResult {
    pub job_id: String,
    pub requested: u32,
    pub completed: u32,
    pub failed: u32,
    pub started_at: chrono::DateTime<chrono::Utc>,
    pub finished_at: Option<chrono::DateTime<chrono::Utc>>,
}

#[derive(Debug)]
pub struct JobStore {
    jobs: HashMap<String, VerifiedJob>,
    path: PathBuf,
}

impl JobStore {
    pub fn new(path: impl Into<PathBuf>) -> Self {
        let path = path.into();
        let jobs = if path.exists() {
            fs::read_to_string(&path)
                .ok()
                .and_then(|s| serde_json::from_str(&s).ok())
                .unwrap_or_default()
        } else {
            HashMap::new()
        };
        Self { jobs, path }
    }

    pub fn job_id(name: &str, rows: u32, cols: u32) -> String {
        format!("{}|{}x{}", name, rows, cols)
    }

    pub fn is_verified(&self, name: &str, rows: u32, cols: u32) -> bool {
        let id = Self::job_id(name, rows, cols);
        self.jobs.contains_key(&id)
    }

    pub fn get(&self, id: &str) -> Option<&VerifiedJob> {
        self.jobs.get(id)
    }

    pub fn list(&self) -> Vec<&VerifiedJob> {
        self.jobs.values().collect()
    }

    pub fn save_verified(
        &mut self,
        name: &str,
        rows: u32,
        cols: u32,
        step_x: f64,
        step_y: f64,
        parts_count: u32,
        proof: CameraProof,
        feeder_assignment: HashMap<String, u32>,
        nozzle_assignment: HashMap<String, u32>,
    ) -> Result<String, std::io::Error> {
        let id = Self::job_id(name, rows, cols);
        let job = VerifiedJob {
            id: id.clone(),
            name: name.into(),
            rows,
            cols,
            step_x_mm: step_x,
            step_y_mm: step_y,
            parts_count,
            verified_at: chrono::Utc::now(),
            camera_proof: proof,
            feeder_assignment,
            nozzle_assignment,
            production_runs: 0,
            last_run_at: None,
        };
        self.jobs.insert(id.clone(), job);
        self.persist()?;
        Ok(id)
    }

    pub fn record_production(&mut self, job_id: &str, quantity: u32) -> Option<ProductionResult> {
        let job = self.jobs.get_mut(job_id)?;
        job.production_runs += quantity as u64;
        job.last_run_at = Some(chrono::Utc::now());
        let _ = self.persist();
        Some(ProductionResult {
            job_id: job_id.into(),
            requested: quantity,
            completed: quantity,
            failed: 0,
            started_at: chrono::Utc::now(),
            finished_at: Some(chrono::Utc::now()),
        })
    }

    fn persist(&self) -> Result<(), std::io::Error> {
        if let Some(parent) = self.path.parent() {
            fs::create_dir_all(parent)?;
        }
        let json = serde_json::to_string_pretty(&self.jobs)
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e))?;
        fs::write(&self.path, json)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::env;

    #[test]
    fn saves_and_skips_reverification() {
        let dir = env::temp_dir().join("smt-job-store-test");
        let path = dir.join("jobs.json");
        let mut store = JobStore::new(&path);

        let proof = CameraProof {
            fiducials_matched: 2,
            boards_detected: 4,
            boards_expected: 4,
            orientation_ok: true,
            residual_mm: 0.02,
            timestamp: chrono::Utc::now(),
        };

        let id = store.save_verified(
            "board-a",
            2,
            2,
            55.0,
            46.0,
            61,
            proof,
            HashMap::new(),
            HashMap::new(),
        ).unwrap();

        assert!(store.is_verified("board-a", 2, 2));
        assert!(!store.is_verified("board-a", 1, 1));
        assert_eq!(store.get(&id).unwrap().parts_count, 61);

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn records_production_runs() {
        let dir = env::temp_dir().join("smt-job-store-test2");
        let path = dir.join("jobs.json");
        let mut store = JobStore::new(&path);

        let proof = CameraProof {
            fiducials_matched: 2,
            boards_detected: 1,
            boards_expected: 1,
            orientation_ok: true,
            residual_mm: 0.01,
            timestamp: chrono::Utc::now(),
        };

        let id = store.save_verified("board-b", 1, 1, 0.0, 0.0, 30, proof, HashMap::new(), HashMap::new()).unwrap();
        store.record_production(&id, 1000);
        assert_eq!(store.get(&id).unwrap().production_runs, 1000);

        let _ = fs::remove_dir_all(dir);
    }
}
