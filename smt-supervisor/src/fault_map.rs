//! Deriving fault events from the runtime contract's verdict.
//!
//! The runtime contract says *whether* the machine is healthy; the fault engine decides
//! *what to do*. This module is the supervisor's policy for turning the former into the
//! latter — which contract failures raise which fault codes. It is deliberately small and
//! explicit, because it is a policy decision (Axiom A2: the code, not the caller, is
//! authoritative, and this is where a contract verdict is assigned its code).
//!
//! Not every contract state maps to a fault. A `SafetyRefusal` or a missing proof is a
//! *refusal to run*, already handled by the contract being `Invalid` — raising a fault
//! on top would be double-counting. Only conditions that a subsystem genuinely detected
//! become faults.

use smt_contract::fault::{FaultCode, FaultEvent, FaultSubject};
use smt_contract::runtime_contract::{
    DegradationReason, InvalidReason, MissingProof, RuntimeContractState,
};
use smt_contract::time::CycleStamp;

/// The fault events implied by a contract verdict this cycle.
///
/// Returns the codes to *observe as active*. A code not returned is not asserted this
/// cycle; the caller clears any that were active and are no longer implied.
#[must_use]
pub fn faults_from_contract(state: RuntimeContractState, cycle: CycleStamp) -> Vec<FaultEvent> {
    use FaultCode as C;
    let ev = |code, subject| FaultEvent { code, subject, cycle };
    match state {
        RuntimeContractState::Valid => Vec::new(),

        RuntimeContractState::Invalid(reason) => match reason {
            // A missing serial proof is the link being down as far as we can tell.
            InvalidReason::ProofMissing(MissingProof::SerialLink) => {
                vec![ev(C::LinkTimeout, FaultSubject::Machine)]
            }
            // Other missing proofs are liveness gaps, not detected faults; the contract
            // being Invalid already blocks production.
            InvalidReason::ProofMissing(_) => Vec::new(),
            InvalidReason::LinkTimeout => vec![ev(C::LinkTimeout, FaultSubject::Machine)],
            InvalidReason::ProfileMismatch | InvalidReason::PolicyTableMismatch => {
                vec![ev(C::ProfileHashMismatch, FaultSubject::Machine)]
            }
            InvalidReason::CalibrationInvalid => {
                vec![ev(C::CalibrationExpired, FaultSubject::Machine)]
            }
            InvalidReason::WorkspaceViolation(axis) => {
                vec![ev(C::AxisSoftLimitViolation, FaultSubject::Axis(axis))]
            }
            // A safety refusal is exactly that — a refusal, not a fault to latch.
            InvalidReason::SafetyRefusal => Vec::new(),
        },

        RuntimeContractState::Degraded(reason) => match reason {
            DegradationReason::SerialLinkDegraded => {
                vec![ev(C::FrameSequenceFault, FaultSubject::Machine)]
            }
            DegradationReason::VisionLowConfidence => {
                vec![ev(C::VisionAlignmentLowConfidence, FaultSubject::Vision)]
            }
            DegradationReason::VisionFrameStale => {
                vec![ev(C::VisionFrameTimeout, FaultSubject::Vision)]
            }
            DegradationReason::HostCycleOverrun => {
                vec![ev(C::HostCycleOverrun, FaultSubject::Machine)]
            }
            // A slow link, an already-quarantined axis, and an evidence backlog are
            // degradations the contract already reflects; they raise no additional code.
            DegradationReason::SerialLinkSlow
            | DegradationReason::AxisQuarantined
            | DegradationReason::EvidenceBacklog => Vec::new(),
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_valid_contract_raises_no_faults() {
        assert!(faults_from_contract(RuntimeContractState::Valid, CycleStamp(1)).is_empty());
    }

    #[test]
    fn a_link_timeout_becomes_a_link_timeout_fault() {
        let faults = faults_from_contract(
            RuntimeContractState::Invalid(InvalidReason::LinkTimeout),
            CycleStamp(1),
        );
        assert_eq!(faults.len(), 1);
        assert_eq!(faults[0].code, FaultCode::LinkTimeout);
    }

    #[test]
    fn a_workspace_violation_names_the_axis() {
        use smt_contract::physical_parameter::AxisId;
        let faults = faults_from_contract(
            RuntimeContractState::Invalid(InvalidReason::WorkspaceViolation(AxisId::Y)),
            CycleStamp(1),
        );
        assert_eq!(faults[0].subject, FaultSubject::Axis(AxisId::Y));
        assert_eq!(faults[0].code, FaultCode::AxisSoftLimitViolation);
    }

    #[test]
    fn a_safety_refusal_is_not_a_fault() {
        // It is a refusal to run, already enforced by the contract being Invalid.
        assert!(faults_from_contract(
            RuntimeContractState::Invalid(InvalidReason::SafetyRefusal),
            CycleStamp(1)
        )
        .is_empty());
    }

    #[test]
    fn degraded_vision_raises_a_vision_fault() {
        let faults = faults_from_contract(
            RuntimeContractState::Degraded(DegradationReason::VisionLowConfidence),
            CycleStamp(1),
        );
        assert_eq!(faults[0].code, FaultCode::VisionAlignmentLowConfidence);
    }
}
