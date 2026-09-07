//! Machine Profile compiler contract (ARCH-SMT-3.1 §9).
//!
//! A [`FrozenMachineProfile`] is the single artefact that answers "what machine, with
//! what numbers, under what policy, was this board built on?". Every
//! [`crate::evidence::PlacementProvenanceRecord`] carries its hash, and
//! [`crate::runtime_contract::evaluate`] invalidates the contract the moment the
//! running configuration stops matching it.
//!
//! The value of freezing is entirely in what freezing *refuses*. [`freeze`] is a
//! gate, not a constructor: it will not produce a profile from unvalidated
//! parameters, from an incomplete migration, or from calibration that has expired.
//! A profile that could be built from anything would prove nothing.
//!
//! # This crate does not compute hashes
//!
//! Hashing needs a digest implementation and this crate takes no such dependency
//! (Axiom A0/A8). Hashes are *supplied* by the build system and the profile compiler
//! and are carried, compared and rendered here. What this module owns is the
//! *rules*: which hashes must be present, what invalidates them, and what a mismatch
//! means.

use crate::degraded::DegradedPolicy;
use crate::evidence::{CalibrationHash, ProvenanceIdentity};
use crate::fault::{policy_table_fingerprint, FaultPolicy};
use crate::migration::{LegacyCalibrationSnapshot, MigrationGap};
use crate::physical_parameter::{AxisId, Identifier, PhysicalParameter, Unit};
use crate::runtime_contract::RuntimeContractLimits;
use crate::time::WallClock;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// A calibration artefact: a hash, a validity window, and the residual it achieved.
///
/// Per §9 a calibration artefact is *not* a `PhysicalParameter` — it is an identifier
/// plus a window plus a quality figure. Its residual sigma is a physical scalar and is
/// typed as one; the artefact itself is not.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CalibrationArtifact {
    /// What was calibrated, e.g. `"camera.top"`, `"nozzle.503"`, `"table.warp"`.
    pub name: Identifier,
    /// Hash of the artefact's contents.
    pub hash: CalibrationHash,
    /// When the calibration was performed.
    pub valid_from: WallClock,
    /// When it expires. A calibration with no expiry is a calibration nobody intends
    /// to repeat, so there is no `None` variant.
    pub valid_until: WallClock,
    /// The 1-sigma residual the calibration achieved, in its own unit. This is the
    /// number that says whether the calibration was any good, and omitting it is how
    /// a bad calibration passes for a good one.
    pub residual_sigma: PhysicalParameter<f64>,
}

impl CalibrationArtifact {
    /// Whether this artefact is inside its validity window at `now`.
    #[must_use]
    pub const fn is_valid_at(&self, now: WallClock) -> bool {
        now.unix_millis >= self.valid_from.unix_millis
            && now.unix_millis <= self.valid_until.unix_millis
    }
}

/// The hardware this profile was frozen against.
///
/// All identifiers, no physical scalars (Axiom A6). A profile whose hardware identity
/// does not match the machine it is loaded on is not "close enough" — the nozzle
/// offsets and the table warp belong to *that* machine.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HardwareIdentity {
    /// Controller board serial number.
    pub board_serial: Identifier,
    /// Firmware build identifier reported by the MCU at handshake.
    pub firmware_build: Identifier,
    /// Protocol version the firmware speaks. A mismatch here raises
    /// [`crate::fault::FaultCode::FirmwareProtocolMismatch`], which is a power-cycle
    /// fault: misparsing a position payload can command a full-travel move.
    pub protocol_version: Identifier,
    /// Servo/stepper drive model, e.g. Haijie closed-loop.
    pub drive_model: Identifier,
    /// The baud rate the link was qualified at. Raising it (460800 / 921600) is an
    /// open item in the project brief, and doing so requires re-freezing the profile
    /// because the timing budgets change.
    pub qualified_baud_rate: u32,
}

/// The travel envelope of one axis.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AxisLimits {
    /// Which axis.
    pub axis: AxisId,
    /// Minimum commandable position.
    pub min_position: PhysicalParameter<f64>,
    /// Maximum commandable position.
    pub max_position: PhysicalParameter<f64>,
    /// Maximum velocity.
    pub max_velocity: PhysicalParameter<f64>,
    /// Maximum acceleration.
    pub max_acceleration: PhysicalParameter<f64>,
}

/// A profile that has passed the freeze gate.
///
/// The fields are readable but the type cannot be constructed outside this module —
/// [`freeze`] is the only way in. That is what makes possession of a
/// `FrozenMachineProfile` mean something.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct FrozenMachineProfile {
    identity: ProvenanceIdentity,
    hardware: HardwareIdentity,
    axis_limits: BTreeMap<AxisId, AxisLimits>,
    runtime_limits: RuntimeContractLimits,
    degraded_policy: DegradedPolicy,
    calibration: Vec<CalibrationArtifact>,
    frozen_at: WallClock,
}

impl FrozenMachineProfile {
    /// The hashes that pin this profile to a build, a machine and a calibration set.
    #[must_use]
    pub const fn identity(&self) -> &ProvenanceIdentity {
        &self.identity
    }
    /// The hardware this profile belongs to.
    #[must_use]
    pub const fn hardware(&self) -> &HardwareIdentity {
        &self.hardware
    }
    /// Limits for one axis, if the profile covers it.
    #[must_use]
    pub fn axis_limits(&self, axis: AxisId) -> Option<&AxisLimits> {
        self.axis_limits.get(&axis)
    }
    /// The runtime contract thresholds this profile froze.
    #[must_use]
    pub const fn runtime_limits(&self) -> &RuntimeContractLimits {
        &self.runtime_limits
    }
    /// The degraded-mode envelope.
    #[must_use]
    pub const fn degraded_policy(&self) -> &DegradedPolicy {
        &self.degraded_policy
    }
    /// The calibration artefacts in force.
    #[must_use]
    pub fn calibration(&self) -> &[CalibrationArtifact] {
        &self.calibration
    }
    /// When the profile was frozen.
    #[must_use]
    pub const fn frozen_at(&self) -> WallClock {
        self.frozen_at
    }

    /// Whether the fault policy table currently in force is the one this profile
    /// froze. A `false` here is [`crate::fault::FaultCode::ProfileHashMismatch`]'s
    /// sibling: the numbers are right but the *responses* have changed.
    #[must_use]
    pub fn policy_table_matches(&self, policies: &[FaultPolicy]) -> bool {
        policy_table_fingerprint(policies) == self.identity.policy_fingerprint
    }

    /// Every calibration artefact that has expired as of `now`.
    #[must_use]
    pub fn expired_calibration(&self, now: WallClock) -> Vec<&CalibrationArtifact> {
        self.calibration.iter().filter(|c| !c.is_valid_at(now)).collect()
    }
}

/// Everything the freeze gate needs.
#[derive(Debug, Clone, PartialEq)]
pub struct ProfileInputs {
    /// The hashes, supplied by the build system and profile compiler.
    pub identity: ProvenanceIdentity,
    /// The machine this profile is for.
    pub hardware: HardwareIdentity,
    /// Per-axis envelopes.
    pub axis_limits: Vec<AxisLimits>,
    /// Runtime contract thresholds.
    pub runtime_limits: RuntimeContractLimits,
    /// Degraded-mode envelope.
    pub degraded_policy: DegradedPolicy,
    /// Calibration artefacts.
    pub calibration: Vec<CalibrationArtifact>,
    /// The fault policy table that will be in force.
    pub policies: Vec<FaultPolicy>,
    /// The legacy calibration migration, whose open gaps gate the freeze.
    pub migration: LegacyCalibrationSnapshot,
    /// The moment of freezing, used to check calibration validity windows.
    pub now: WallClock,
}

/// Why a profile could not be frozen.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum ProfileDefect {
    /// An identity hash is the all-zero sentinel.
    UnhashedIdentity,
    /// The supplied policy fingerprint does not match the supplied policy table. One
    /// of the two is stale, and freezing either would produce a profile that
    /// invalidates itself on the first cycle.
    PolicyFingerprintMismatch {
        /// What the identity claims.
        declared: u64,
        /// What the table actually fingerprints to.
        computed: u64,
    },
    /// An axis appears more than once.
    DuplicateAxis(AxisId),
    /// No limits were supplied for an axis the machine has.
    MissingAxis(AxisId),
    /// An axis limit parameter has not been validated against the machine.
    UnvalidatedParameter {
        /// Which axis it belongs to.
        axis: AxisId,
        /// Which field.
        field: &'static str,
    },
    /// An axis's minimum position is not below its maximum.
    InvertedAxisEnvelope(AxisId),
    /// A limit is expressed in the wrong unit for its axis (millimetres for R,
    /// degrees for a linear axis).
    WrongUnitForAxis {
        /// Which axis.
        axis: AxisId,
        /// The unit supplied.
        got: Unit,
        /// The unit required.
        expected: Unit,
    },
    /// A calibration artefact is already outside its validity window at freeze time.
    CalibrationExpiredAtFreeze {
        /// Which artefact.
        name: String,
    },
    /// A calibration artefact's validity window ends before it begins.
    CalibrationWindowInverted {
        /// Which artefact.
        name: String,
    },
    /// No calibration artefacts were supplied at all.
    NoCalibration,
    /// The legacy migration still has gaps that block production.
    MigrationIncomplete {
        /// The open blocking gaps.
        gaps: Vec<MigrationGap>,
    },
}

/// The freeze gate.
///
/// # Errors
/// The first [`ProfileDefect`] found. Checks are ordered from cheapest and most
/// fundamental to most specific, so the same bad input always reports the same defect.
///
/// # ⚠ Safety-relevant path
/// A frozen profile is what the arm guard checks against. Freezing a profile built on
/// unvalidated numbers would mean the machine runs production against parameters
/// nobody verified — and a wrong soft limit is the only thing standing between the
/// gantry and its end stop, since nothing automatic intervenes and the E-stop only helps
/// if someone is watching.
pub fn freeze(inputs: ProfileInputs) -> Result<FrozenMachineProfile, ProfileDefect> {
    let ProfileInputs {
        identity,
        hardware,
        axis_limits,
        runtime_limits,
        degraded_policy,
        calibration,
        policies,
        migration,
        now,
    } = inputs;

    // --- identity --------------------------------------------------------------
    if identity.build.0.is_zero()
        || identity.profile.0.is_zero()
        || identity.hardware.0.is_zero()
        || identity.calibration.0.is_zero()
    {
        return Err(ProfileDefect::UnhashedIdentity);
    }
    let computed = policy_table_fingerprint(&policies);
    if computed != identity.policy_fingerprint {
        return Err(ProfileDefect::PolicyFingerprintMismatch {
            declared: identity.policy_fingerprint,
            computed,
        });
    }

    // --- axes ------------------------------------------------------------------
    let mut by_axis: BTreeMap<AxisId, AxisLimits> = BTreeMap::new();
    for limits in axis_limits {
        let axis = limits.axis;
        let expected = axis.position_unit();
        for param in [&limits.min_position, &limits.max_position] {
            if param.unit() != expected {
                return Err(ProfileDefect::WrongUnitForAxis { axis, got: param.unit(), expected });
            }
        }
        for (param, field) in [
            (&limits.min_position, "min_position"),
            (&limits.max_position, "max_position"),
            (&limits.max_velocity, "max_velocity"),
            (&limits.max_acceleration, "max_acceleration"),
        ] {
            if !param.is_production_grade() {
                return Err(ProfileDefect::UnvalidatedParameter { axis, field });
            }
        }
        if limits.min_position.value() >= limits.max_position.value() {
            return Err(ProfileDefect::InvertedAxisEnvelope(axis));
        }
        if by_axis.insert(axis, limits).is_some() {
            return Err(ProfileDefect::DuplicateAxis(axis));
        }
    }
    for axis in AxisId::ALL {
        if !by_axis.contains_key(&axis) {
            return Err(ProfileDefect::MissingAxis(axis));
        }
    }

    // --- calibration -----------------------------------------------------------
    if calibration.is_empty() {
        return Err(ProfileDefect::NoCalibration);
    }
    for artifact in &calibration {
        if artifact.valid_until.unix_millis < artifact.valid_from.unix_millis {
            return Err(ProfileDefect::CalibrationWindowInverted { name: artifact.name.0.clone() });
        }
        if !artifact.is_valid_at(now) {
            return Err(ProfileDefect::CalibrationExpiredAtFreeze {
                name: artifact.name.0.clone(),
            });
        }
    }

    // --- migration -------------------------------------------------------------
    // Checked last, so the error reads "everything else is in order, but the legacy
    // migration is not finished" rather than masking a unit or envelope defect that
    // would still be there once it is. A profile frozen over an incomplete migration
    // would bless invented numbers with a hash, which is the most durable way to lose
    // the fact that they were invented.
    let blocking = migration.blocking_gaps();
    if !blocking.is_empty() {
        return Err(ProfileDefect::MigrationIncomplete { gaps: blocking });
    }

    Ok(FrozenMachineProfile {
        identity,
        hardware,
        axis_limits: by_axis,
        runtime_limits,
        degraded_policy,
        calibration,
        frozen_at: now,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::degraded::PolicyFactor;
    use crate::evidence::{
        BuildHash, CalibrationHash, ContentHash, HardwareIdentityHash, ProfileHash,
    };
    use crate::fault::default_policy_table;
    use crate::migration::legacy_snapshot;
    use crate::physical_parameter::{ParameterSource, ValidationState};

    const NOW: WallClock = WallClock { unix_millis: 1_700_000_000_000 };

    fn validated(value: f64, unit: Unit, min: f64, max: f64) -> PhysicalParameter<f64> {
        PhysicalParameter::new(
            value,
            unit,
            min,
            max,
            0.01,
            ParameterSource::MeasuredCalibration,
            ValidationState::Validated { by: "metrology".into(), at_unix_millis: 0 },
        )
        .expect("test parameter must be valid")
    }

    fn axis(axis: AxisId) -> AxisLimits {
        let unit = axis.position_unit();
        let (lo, hi) = match axis {
            AxisId::X => (-660.0, 50.0),
            AxisId::Y => (-430.0, 50.0),
            AxisId::Z => (-30.0, 5.0),
            AxisId::R => (-360.0, 360.0),
        };
        AxisLimits {
            axis,
            min_position: validated(lo, unit, lo, hi),
            max_position: validated(hi, unit, lo, hi),
            max_velocity: validated(500.0, Unit::MillimeterPerSecond, 0.0, 2000.0),
            max_acceleration: validated(5000.0, Unit::MillimeterPerSecondSquared, 0.0, 50_000.0),
        }
    }

    fn artifact() -> CalibrationArtifact {
        CalibrationArtifact {
            name: Identifier("camera.top".into()),
            hash: CalibrationHash(ContentHash([9u8; 32])),
            valid_from: WallClock::from_unix_millis(NOW.unix_millis - 86_400_000),
            valid_until: WallClock::from_unix_millis(NOW.unix_millis + 86_400_000),
            residual_sigma: validated(0.012, Unit::Millimeter, 0.0, 1.0),
        }
    }

    fn inputs() -> ProfileInputs {
        let policies = default_policy_table();
        ProfileInputs {
            identity: ProvenanceIdentity {
                build: BuildHash(ContentHash([1u8; 32])),
                profile: ProfileHash(ContentHash([2u8; 32])),
                hardware: HardwareIdentityHash(ContentHash([3u8; 32])),
                calibration: CalibrationHash(ContentHash([4u8; 32])),
                policy_fingerprint: policy_table_fingerprint(&policies),
            },
            hardware: HardwareIdentity {
                board_serial: Identifier("STM32F407-0001".into()),
                firmware_build: Identifier("fw-0.1.0".into()),
                protocol_version: Identifier("lifei-v1".into()),
                drive_model: Identifier("Haijie closed-loop".into()),
                qualified_baud_rate: 115_200,
            },
            axis_limits: AxisId::ALL.iter().copied().map(axis).collect(),
            runtime_limits: RuntimeContractLimits::provisional(),
            degraded_policy: DegradedPolicy {
                velocity_factor: PolicyFactor::new(0.3).expect("valid"),
                acceleration_factor: PolicyFactor::new(0.3).expect("valid"),
                placement_permitted: false,
            },
            calibration: vec![artifact()],
            policies,
            migration: legacy_snapshot().expect("valid"),
            now: NOW,
        }
    }

    #[test]
    fn the_real_migration_blocks_the_freeze_today() {
        // This is the true current state of the project and the test exists to make
        // that state visible rather than aspirational.
        match freeze(inputs()) {
            Err(ProfileDefect::MigrationIncomplete { gaps }) => {
                assert!(!gaps.is_empty());
                assert!(gaps.iter().all(|g| g.blocks_production));
            }
            other => panic!("expected the incomplete migration to block freezing, got {other:?}"),
        }
    }

    #[test]
    fn a_stale_policy_fingerprint_is_caught_before_anything_else() {
        let mut i = inputs();
        i.identity.policy_fingerprint = 0;
        assert!(matches!(
            freeze(i),
            Err(ProfileDefect::PolicyFingerprintMismatch { declared: 0, .. })
        ));
    }

    #[test]
    fn an_unhashed_identity_cannot_be_frozen() {
        let mut i = inputs();
        i.identity.profile = ProfileHash(ContentHash::ZERO);
        assert_eq!(freeze(i), Err(ProfileDefect::UnhashedIdentity));
    }

    #[test]
    fn calibration_validity_is_checked_at_freeze_time() {
        let a = artifact();
        assert!(a.is_valid_at(NOW));
        assert!(!a.is_valid_at(WallClock::from_unix_millis(NOW.unix_millis + 999_999_999)));
    }

    #[test]
    fn an_expired_calibration_is_refused_at_freeze_time() {
        let mut i = inputs();
        if let Some(a) = i.calibration.first_mut() {
            a.valid_until = WallClock::from_unix_millis(NOW.unix_millis - 1);
        }
        assert_eq!(
            freeze(i),
            Err(ProfileDefect::CalibrationExpiredAtFreeze { name: "camera.top".into() })
        );
    }

    #[test]
    fn a_profile_with_no_calibration_at_all_is_refused() {
        let mut i = inputs();
        i.calibration.clear();
        assert_eq!(freeze(i), Err(ProfileDefect::NoCalibration));
    }

    #[test]
    fn a_degrees_limit_on_a_linear_axis_is_refused() {
        let mut i = inputs();
        if let Some(x) = i.axis_limits.iter_mut().find(|a| a.axis == AxisId::X) {
            x.min_position = validated(-660.0, Unit::Degree, -660.0, 50.0);
        }
        assert_eq!(
            freeze(i),
            Err(ProfileDefect::WrongUnitForAxis {
                axis: AxisId::X,
                got: Unit::Degree,
                expected: Unit::Millimeter,
            })
        );
    }

    #[test]
    fn an_unvalidated_parameter_cannot_be_frozen() {
        let mut i = inputs();
        if let Some(y) = i.axis_limits.iter_mut().find(|a| a.axis == AxisId::Y) {
            y.max_velocity = PhysicalParameter::new(
                500.0,
                Unit::MillimeterPerSecond,
                0.0,
                2000.0,
                1.0,
                ParameterSource::Nameplate,
                ValidationState::Unvalidated,
            )
            .expect("valid envelope");
        }
        assert_eq!(
            freeze(i),
            Err(ProfileDefect::UnvalidatedParameter { axis: AxisId::Y, field: "max_velocity" })
        );
    }

    #[test]
    fn a_missing_axis_is_refused_rather_than_defaulted() {
        let mut i = inputs();
        i.axis_limits.retain(|a| a.axis != AxisId::R);
        assert_eq!(freeze(i), Err(ProfileDefect::MissingAxis(AxisId::R)));
    }

    #[test]
    fn an_inverted_axis_envelope_is_refused() {
        let mut i = inputs();
        if let Some(z) = i.axis_limits.iter_mut().find(|a| a.axis == AxisId::Z) {
            std::mem::swap(&mut z.min_position, &mut z.max_position);
        }
        assert_eq!(freeze(i), Err(ProfileDefect::InvertedAxisEnvelope(AxisId::Z)));
    }

    #[test]
    fn policy_table_match_is_a_property_of_the_frozen_fingerprint() {
        let policies = default_policy_table();
        let fingerprint = policy_table_fingerprint(&policies);
        let mut mutated = policies.clone();
        if let Some(row) = mutated.first_mut() {
            row.severity = crate::fault::Severity::EmergencyStop;
        }
        assert_ne!(policy_table_fingerprint(&mutated), fingerprint);
    }
}
