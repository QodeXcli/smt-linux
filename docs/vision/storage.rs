// Precise Model Storage (CPU-only, no external DB required)
// smt-vision/src/shape/storage.rs

use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use crate::shape::{ShapeModel, ShapeError};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ModelIndexEntry {
    pub id: String,
    pub class_id: String,
    pub path: String,
    pub feature_count: usize,
    pub created_at: chrono::DateTime<chrono::Utc>,
}

pub struct ModelStore {
    root: PathBuf,
    index_path: PathBuf,
}

impl ModelStore {
    pub fn new(root: impl Into<PathBuf>) -> Self {
        let root = root.into();
        Self {
            index_path: root.join("index.json"),
            root,
        }
    }

    pub fn save(&self, model: &ShapeModel) -> Result<(), ShapeError> {
        let file = self.root.join(format!("{}-{}.bin", model.class_id, model.id));
        let data = bincode::serialize(model).map_err(|e| ShapeError::Io(std::io::Error::new(std::io::ErrorKind::Other, e)))?;
        std::fs::write(&file, data)?;

        // Update index
        let mut index = self.load_index().unwrap_or_default();
        index.retain(|e| e.id != model.id);
        index.push(ModelIndexEntry {
            id: model.id.clone(),
            class_id: model.class_id.clone(),
            path: file.to_string_lossy().into(),
            feature_count: model.features.len(),
            created_at: model.created_at,
        });
        let idx_data = serde_json::to_vec_pretty(&index)?;
        std::fs::write(&self.index_path, idx_data)?;
        Ok(())
    }

    pub fn load(&self, id: &str) -> Result<ShapeModel, ShapeError> {
        let index = self.load_index()?;
        let entry = index.iter().find(|e| e.id == id).ok_or(ShapeError::NoMatch)?;
        let data = std::fs::read(&entry.path)?;
        let model = bincode::deserialize(&data).map_err(|e| ShapeError::Io(std::io::Error::new(std::io::ErrorKind::Other, e)))?;
        Ok(model)
    }

    pub fn list_by_class(&self, class_id: &str) -> Result<Vec<ModelIndexEntry>, ShapeError> {
        let index = self.load_index()?;
        Ok(index.into_iter().filter(|e| e.class_id == class_id).collect())
    }

    fn load_index(&self) -> Result<Vec<ModelIndexEntry>, ShapeError> {
        if !self.index_path.exists() {
            return Ok(vec![]);
        }
        let data = std::fs::read(&self.index_path)?;
        let index: Vec<ModelIndexEntry> = serde_json::from_slice(&data)?;
        Ok(index)
    }
}
