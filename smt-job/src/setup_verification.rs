//! Enterprise Setup Verification

use serde::{Serialize, Deserialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FeederPresence {
    pub feeder_id: u32,
    pub barcode: Option<String>,
    pub present: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SetupReport {
    pub verified: bool,
    pub missing: Vec<u32>,
    pub mismatches: Vec<String>,
}

pub struct SetupVerifier;

impl SetupVerifier {
    pub fn verify(required_feeders: &[u32], present: &[FeederPresence]) -> SetupReport {
        let mut missing = Vec::new();
        for &fid in required_feeders {
            if !present.iter().any(|p| p.feeder_id == fid && p.present) {
                missing.push(fid);
            }
        }
        SetupReport {
            verified: missing.is_empty(),
            missing,
            mismatches: Vec::new(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_missing_feeders() {
        let report = SetupVerifier::verify(&[1, 5], &[]);
        assert!(!report.verified);
        assert_eq!(report.missing, vec![1, 5]);
    }
}
