//! Producing the contract's [`ConfigurationProof`]: is the system running now the one
//! that was frozen? It answers three questions — the loaded profile is the frozen
//! profile, the fault policy table in force is the frozen one, and every calibration
//! artefact is still inside its validity window.
//!
//! The heavy lifting (hashing, fingerprinting, validity windows) already lives on
//! [`FrozenMachineProfile`]; this only assembles the proof from its answers.

use smt_contract::evidence::ProfileHash;
use smt_contract::fault::FaultPolicy;
use smt_contract::profile::FrozenMachineProfile;
use smt_contract::runtime_contract::ConfigurationProof;
use smt_contract::time::WallClock;

/// Assemble a [`ConfigurationProof`] from the three facts, once they are decided.
#[must_use]
pub fn configuration_proof_from(
    profile_hash_matches: bool,
    policy_fingerprint_matches: bool,
    calibration_within_validity: bool,
) -> ConfigurationProof {
    ConfigurationProof {
        profile_hash_matches,
        policy_fingerprint_matches,
        calibration_within_validity,
    }
}

/// Produce the [`ConfigurationProof`] for a running system against its frozen profile:
/// the loaded profile hash vs. the frozen one, the fault policy table in force vs. the
/// frozen fingerprint, and whether any calibration artefact has expired as of `now`.
#[must_use]
pub fn configuration_proof(
    frozen: &FrozenMachineProfile,
    running_profile: ProfileHash,
    running_policies: &[FaultPolicy],
    now: WallClock,
) -> ConfigurationProof {
    configuration_proof_from(
        running_profile == frozen.identity().profile,
        frozen.policy_table_matches(running_policies),
        frozen.expired_calibration(now).is_empty(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_fully_matching_configuration_is_valid() {
        let p = configuration_proof_from(true, true, true);
        assert!(
            p.profile_hash_matches && p.policy_fingerprint_matches && p.calibration_within_validity
        );
    }

    #[test]
    fn each_mismatch_is_carried_independently() {
        assert!(!configuration_proof_from(false, true, true).profile_hash_matches);
        assert!(!configuration_proof_from(true, false, true).policy_fingerprint_matches);
        assert!(!configuration_proof_from(true, true, false).calibration_within_validity);
    }
}
