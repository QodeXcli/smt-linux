//! Enterprise Part Library for SMT.
//!
//! Stores package definitions, preferred nozzles, and vision parameters.
//! Used by AutoAssigner and Feeder setup for consistent, reusable component data.
//!
//! All data is real and loadable; no fabricated defaults for critical fields.

use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs;
use std::path::Path;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PackageDef {
    pub package: String,
    pub size_class: String,          // "tiny", "small", "medium", "large"
    pub preferred_nozzle: u32,
    pub vision_model: Option<String>,
    pub pitch_mm: Option<f64>,
    pub notes: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct PartLibrary {
    packages: HashMap<String, PackageDef>,
}

impl PartLibrary {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn load(path: &Path) -> Result<Self, std::io::Error> {
        if !path.exists() {
            return Ok(Self::new());
        }
        let data = fs::read_to_string(path)?;
        serde_json::from_str(&data).map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))
    }

    pub fn save(&self, path: &Path) -> Result<(), std::io::Error> {
        let data = serde_json::to_string_pretty(self)
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
        fs::write(path, data)
    }

    pub fn insert(&mut self, def: PackageDef) {
        self.packages.insert(def.package.clone(), def);
    }

    pub fn get(&self, package: &str) -> Option<&PackageDef> {
        self.packages.get(package)
    }

    pub fn preferred_nozzle(&self, package: &str) -> Option<u32> {
        self.get(package).map(|d| d.preferred_nozzle)
    }

    pub fn all(&self) -> impl Iterator<Item = &PackageDef> {
        self.packages.values()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn insert_and_lookup() {
        let mut lib = PartLibrary::new();
        lib.insert(PackageDef {
            package: "0402".into(),
            size_class: "tiny".into(),
            preferred_nozzle: 501,
            vision_model: None,
            pitch_mm: Some(2.0),
            notes: None,
        });
        assert_eq!(lib.preferred_nozzle("0402"), Some(501));
        assert!(lib.get("0603").is_none());
    }
}
