//! ذخیره‌سازی دقیق مدل‌های Shape
//! از bincode برای سرعت و فشردگی استفاده می‌شود.
//! ساختار پوشه: models/shape/{class_id}/{model_id}.bin

use std::path::{Path, PathBuf};
use crate::shape::{ShapeModel, ShapeError};
use serde::{Serialize, Deserialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ModelMetadata {
    pub id: String,
    pub class_id: String,
    pub created_at: chrono::DateTime<chrono::Utc>,
    pub feature_count: usize,
    pub pyramid_levels: u8,
}

pub struct ModelStore {
    root: PathBuf,
}

impl ModelStore {
    pub fn new(root: impl Into<PathBuf>) -> Self {
        Self { root: root.into() }
    }

    pub fn save(&self, model: &ShapeModel) -> Result<(), ShapeError> {
        let dir = self.root.join(&model.class_id);
        std::fs::create_dir_all(&dir)?;

        let bin_path = dir.join(format!("{}.bin", model.id));
        let data = bincode::serialize(model)
            .map_err(|e| ShapeError::Serde(e.to_string()))?;
        std::fs::write(&bin_path, data)?;

        // متادیتا سبک برای UI
        let meta = ModelMetadata {
            id: model.id.clone(),
            class_id: model.class_id.clone(),
            created_at: model.created_at,
            feature_count: model.features.len(),
            pyramid_levels: model.pyramid_levels,
        };
        let meta_path = dir.join(format!("{}.meta.json", model.id));
        let meta_json = serde_json::to_string_pretty(&meta)
            .map_err(|e| ShapeError::Serde(e.to_string()))?;
        std::fs::write(meta_path, meta_json)?;

        Ok(())
    }

    pub fn load(&self, class_id: &str, id: &str) -> Result<ShapeModel, ShapeError> {
        let path = self.root.join(class_id).join(format!("{}.bin", id));
        let data = std::fs::read(path)?;
        bincode::deserialize(&data)
            .map_err(|e| ShapeError::Serde(e.to_string()))
    }

    pub fn list_by_class(&self, class_id: &str) -> Result<Vec<ModelMetadata>, ShapeError> {
        let dir = self.root.join(class_id);
        if !dir.exists() {
            return Ok(vec![]);
        }
        let mut metas = Vec::new();
        for entry in std::fs::read_dir(dir)? {
            let entry = entry?;
            let path = entry.path();
            if path.extension().map(|e| e == "json").unwrap_or(false) {
                if let Ok(content) = std::fs::read_to_string(&path) {
                    if let Ok(meta) = serde_json::from_str::<ModelMetadata>(&content) {
                        metas.push(meta);
                    }
                }
            }
        }
        Ok(metas)
    }

    pub fn delete(&self, class_id: &str, id: &str) -> Result<(), ShapeError> {
        let dir = self.root.join(class_id);
        let _ = std::fs::remove_file(dir.join(format!("{}.bin", id)));
        let _ = std::fs::remove_file(dir.join(format!("{}.meta.json", id)));
        Ok(())
    }
}
