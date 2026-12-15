//! یکپارچگی Supervisor با Evidence
//! هیچ عملیاتی بدون Evidence قابل قبول انجام نمی‌شود.

use crate::clarity::ClarityProof;
use crate::shape::ShapeMatchEvidence;
use crate::job::PlacementMatchResult;

#[derive(Debug)]
pub enum SupervisorDecision {
    Proceed,
    Retry,
    Halt { reason: String },
}

pub struct EvidenceGate;

impl EvidenceGate {
    /// گیت سخت وضوح
    pub fn check_clarity(proof: &ClarityProof) -> SupervisorDecision {
        if proof.is_valid() {
            SupervisorDecision::Proceed
        } else {
            SupervisorDecision::Halt {
                reason: format!("clarity insufficient: sharpness={:.1}", proof.sharpness),
            }
        }
    }

    /// گیت تطبیق Shape
    pub fn check_match(evidence: &ShapeMatchEvidence) -> SupervisorDecision {
        if evidence.is_acceptable() {
            SupervisorDecision::Proceed
        } else {
            SupervisorDecision::Retry
        }
    }

    /// گیت نتیجه برد
    pub fn check_board(results: &[PlacementMatchResult]) -> SupervisorDecision {
        let failed = results.iter().filter(|r| !r.acceptable).count();
        if failed == 0 {
            SupervisorDecision::Proceed
        } else if failed < results.len() / 10 {
            SupervisorDecision::Retry
        } else {
            SupervisorDecision::Halt {
                reason: format!("{} placements failed", failed),
            }
        }
    }
}
