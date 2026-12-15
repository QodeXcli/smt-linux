use serde::{Deserialize, Serialize};
use chrono::{DateTime, Utc};
use crate::shape::{MatchResult, FindParams};
use opencv::core::Rect;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ShapeMatchEvidence {
    pub camera_id: String,
    pub timestamp: DateTime<Utc>,
    pub model_id: String,
    pub matches: Vec<MatchResult>,
    pub search_region: Option<Rect>,
    pub params_used: FindParams,
    pub residual_ok: bool,
    pub clarity_proof_id: Option<String>,
}

impl ShapeMatchEvidence {
    pub fn best(&self) -> Option<&MatchResult> {
        self.matches.iter().max_by(|a, b| {
            a.score.partial_cmp(&b.score).unwrap_or(std::cmp::Ordering::Equal)
        })
    }

    pub fn is_acceptable(&self) -> bool {
        self.best()
            .map(|m| m.score >= self.params_used.min_score && self.residual_ok)
            .unwrap_or(false)
    }
}
