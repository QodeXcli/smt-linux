//! From parsed legacy files to a freeze attempt.
//!
//! This closes the data chain: `smt-migration` parses the real files into typed values,
//! and this module hands them to `smt_contract::profile::freeze`. The honest outcome
//! today is that **freeze refuses**, and that is the whole point — the gate exists so a
//! production profile cannot be built on unvalidated numbers or an unfinished migration.
//! What this module adds over `freeze`'s first-defect return is a *complete* readiness
//! report: every reason a profile cannot yet be frozen, in one list, so the path to
//! production is visible rather than discovered one refusal at a time.
//!
//! # What migration can and cannot supply
//!
//! | Freeze input | Source |
//! |---|---|
//! | X/Y travel limits | migration (`machine-params`), but **unvalidated** — worked on the legacy firmware, not re-measured here |
//! | Z/R travel limits, velocities, accelerations | **nobody yet** — Z/R limits are undocumented, and the speed units are an open gap |
//! | identity hashes, hardware identity | the **build system**, not the machine files — passed in as [`ProfileMetadata`] |
//! | calibration artefacts (hash + window + residual) | a **calibration run**, not a file copy — passed in |
//! | the migration gap list | `smt_contract::migration::legacy_snapshot`, the authoritative open-questions register |
//!
//! So `smt-migration` on its own can never produce a freezable profile, and this module
//! says so precisely instead of implying otherwise.

use crate::LegacyFiles;
use smt_contract::degraded::DegradedPolicy;
use smt_contract::evidence::ProvenanceIdentity;
use smt_contract::fault::default_policy_table;
use smt_contract::migration::{legacy_snapshot, MigrationGap};
use smt_contract::physical_parameter::{
    AxisId, ParameterError, ParameterSource, PhysicalParameter, Unit, ValidationState,
};
use smt_contract::profile::{
    freeze, AxisLimits, CalibrationArtifact, FrozenMachineProfile, HardwareIdentity, ProfileDefect,
    ProfileInputs,
};
use smt_contract::runtime_contract::RuntimeContractLimits;
use smt_contract::time::WallClock;

/// The inputs a freeze needs that the machine's parameter files legitimately cannot
/// provide — they come from the build system and from calibration runs, not from a file
/// copy. The caller supplies these; migration fills in the rest.
#[derive(Debug, Clone)]
pub struct ProfileMetadata {
    /// Content hashes (build, profile, hardware, calibration) plus the policy
    /// fingerprint. From the build system.
    pub identity: ProvenanceIdentity,
    /// Which physical machine this profile is for.
    pub hardware: HardwareIdentity,
    /// Runtime contract thresholds to freeze.
    pub runtime_limits: RuntimeContractLimits,
    /// Degraded-mode envelope to freeze.
    pub degraded_policy: DegradedPolicy,
    /// Calibration artefacts (from calibration runs, with real hashes and windows).
    pub calibration: Vec<CalibrationArtifact>,
    /// The moment of freezing.
    pub now: WallClock,
    /// Fully-specified, **validated** axis limits, once re-measurement has produced
    /// them. Migration supplies unvalidated X/Y; anything here overrides, and Z/R can
    /// only ever come from here because they are undocumented in the files.
    pub validated_axis_limits: Vec<AxisLimits>,
}

/// One reason a profile cannot yet be frozen.
#[derive(Debug, Clone, PartialEq)]
pub enum Blocker {
    /// A required parameter file was not loaded.
    MissingFile {
        /// Which file.
        file: &'static str,
    },
    /// An axis has no fully-specified, validated travel/velocity/acceleration limit.
    AxisLimitIncomplete {
        /// Which axis.
        axis: AxisId,
        /// Why.
        detail: &'static str,
    },
    /// The legacy migration still has an open, production-blocking gap.
    MigrationGapOpen {
        /// The gap.
        gap: MigrationGap,
    },
    /// The migrated values that *are* present have not been re-validated against the
    /// machine under the new software.
    MigratedValuesUnvalidated {
        /// Roughly how many migrated parameters are affected (feeders, nozzles, panel).
        approximate_count: usize,
    },
}

/// A complete readiness report: everything standing between the parsed files and a frozen
/// production profile.
#[derive(Debug, Clone, PartialEq)]
pub struct Readiness {
    /// Every blocker, so the path to production is visible at once.
    pub blockers: Vec<Blocker>,
}

impl Readiness {
    /// Whether a production profile could be frozen right now. Currently always `false`.
    #[must_use]
    pub fn is_ready(&self) -> bool {
        self.blockers.is_empty()
    }
}

/// Enumerate every reason a freeze would fail, from the parsed files plus the metadata.
///
/// Unlike [`try_freeze`], which stops at the first defect, this returns the whole set —
/// the honest "here is everything left to do".
#[must_use]
pub fn readiness(files: &LegacyFiles, metadata: &ProfileMetadata) -> Readiness {
    let mut blockers = Vec::new();

    // Required files.
    if files.machine.is_none() {
        blockers.push(Blocker::MissingFile { file: "machine-params (贴片机运行参数.txt)" });
    }
    if files.feeders.is_none() {
        blockers.push(Blocker::MissingFile { file: "fdsj.txt" });
    }

    // Axis limits: which axes have a validated, complete limit in the metadata?
    for axis in AxisId::ALL {
        let supplied = metadata.validated_axis_limits.iter().find(|a| a.axis == axis);
        match supplied {
            None => {
                let detail = match axis {
                    AxisId::X | AxisId::Y => {
                        "migration has an unvalidated travel limit but no validated \
                         velocity/acceleration; re-measure and supply a full AxisLimits"
                    }
                    AxisId::Z => "Z travel limit is undocumented in the files",
                    AxisId::R => {
                        "R travel limit is undocumented, and the R sign convention is an \
                         open gap"
                    }
                };
                blockers.push(Blocker::AxisLimitIncomplete { axis, detail });
            }
            Some(limits) => {
                // Even a supplied limit must be validated to freeze.
                if !limits.min_position.is_production_grade()
                    || !limits.max_velocity.is_production_grade()
                {
                    blockers.push(Blocker::AxisLimitIncomplete {
                        axis,
                        detail: "supplied but not validated",
                    });
                }
            }
        }
    }

    // Open migration gaps (the authoritative register).
    for gap in legacy_snapshot().map(|s| s.blocking_gaps()).unwrap_or_default() {
        blockers.push(Blocker::MigrationGapOpen { gap });
    }

    // Migrated values present but unvalidated.
    let migrated = files.feeders.as_ref().map(|f| f.slots.len()).unwrap_or(0)
        + files.nozzles.as_ref().map(|n| n.heads.len()).unwrap_or(0)
        + files.panel.as_ref().map(|p| p.positions.len()).unwrap_or(0);
    if migrated > 0 {
        blockers.push(Blocker::MigratedValuesUnvalidated { approximate_count: migrated });
    }

    Readiness { blockers }
}

/// The outcome of trying to freeze a profile from migration plus metadata.
#[derive(Debug, Clone, PartialEq)]
pub enum FreezeOutcome {
    /// A profile was frozen. Reachable only once every gap is closed and every input is
    /// validated — i.e. not from migration data alone today.
    Frozen(Box<FrozenMachineProfile>),
    /// Freeze refused, with the first defect it hit and the full readiness report.
    Refused {
        /// The defect `freeze` returned.
        defect: ProfileDefect,
        /// The complete list of blockers, for context.
        readiness: Readiness,
    },
    /// The inputs could not even be assembled (e.g. a required file was absent).
    CannotAssemble {
        /// Why.
        reason: AssemblyError,
    },
}

/// Why `ProfileInputs` could not be assembled from the available data.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AssemblyError {
    /// The machine-params file, which carries the axis travel limits, was not loaded.
    NoMachineParams,
    /// The machine-params file loaded but had no recognisable axis-limit line.
    NoAxisLimitsInMachineParams,
    /// Constructing a physical parameter from a migrated value failed.
    Parameter(ParameterError),
}

/// Assemble `ProfileInputs`, drawing axis limits from migration (X/Y, unvalidated) plus
/// whatever validated limits the metadata supplies (which override and add Z/R).
///
/// # Errors
/// [`AssemblyError`] if the required machine-params data is missing or a parameter will
/// not construct.
pub fn assemble_inputs(
    files: &LegacyFiles,
    metadata: &ProfileMetadata,
) -> Result<ProfileInputs, AssemblyError> {
    let machine = files.machine.as_ref().ok_or(AssemblyError::NoMachineParams)?;
    let travel = machine.axis_limits.as_ref().ok_or(AssemblyError::NoAxisLimitsInMachineParams)?;

    // Start from any validated limits the metadata provides.
    let mut axis_limits = metadata.validated_axis_limits.clone();

    // Add unvalidated X/Y from migration, only for axes the metadata did not already
    // cover. These carry ValidationState::Unvalidated, so freeze will refuse them — which
    // is correct until they are re-measured.
    for (axis, limit_mm) in [(AxisId::X, travel.x_limit_mm), (AxisId::Y, travel.y_limit_mm)] {
        if axis_limits.iter().any(|a| a.axis == axis) {
            continue;
        }
        axis_limits.push(migrated_axis_limits(axis, limit_mm).map_err(AssemblyError::Parameter)?);
    }

    Ok(ProfileInputs {
        identity: metadata.identity,
        hardware: metadata.hardware.clone(),
        axis_limits,
        runtime_limits: metadata.runtime_limits,
        degraded_policy: metadata.degraded_policy,
        calibration: metadata.calibration.clone(),
        policies: default_policy_table(),
        migration: legacy_snapshot().map_err(AssemblyError::Parameter)?,
        now: metadata.now,
    })
}

/// Try to freeze a profile from migration plus metadata, returning the outcome and, on
/// refusal, the full readiness report.
#[must_use]
pub fn try_freeze(files: &LegacyFiles, metadata: &ProfileMetadata) -> FreezeOutcome {
    let inputs = match assemble_inputs(files, metadata) {
        Ok(i) => i,
        Err(reason) => return FreezeOutcome::CannotAssemble { reason },
    };
    match freeze(inputs) {
        Ok(profile) => FreezeOutcome::Frozen(Box::new(profile)),
        Err(defect) => FreezeOutcome::Refused { defect, readiness: readiness(files, metadata) },
    }
}

/// Build an unvalidated `AxisLimits` for X or Y from the migrated travel limit. The
/// velocity/acceleration are placeholder migrated values; every field is
/// `Unvalidated`, so freeze refuses them until re-measurement.
fn migrated_axis_limits(
    axis: AxisId,
    negative_limit_mm: f64,
) -> Result<AxisLimits, ParameterError> {
    let migrated = |value: f64, unit: Unit, min: f64, max: f64, field: &str| {
        PhysicalParameter::new(
            value,
            unit,
            min,
            max,
            0.005,
            ParameterSource::MigratedLegacyCalibration { legacy_field: field.to_owned() },
            ValidationState::Unvalidated,
        )
    };
    Ok(AxisLimits {
        axis,
        min_position: migrated(
            negative_limit_mm,
            Unit::Millimeter,
            negative_limit_mm,
            50.0,
            "machine-params:limit.min",
        )?,
        max_position: migrated(
            50.0,
            Unit::Millimeter,
            negative_limit_mm,
            50.0,
            "machine-params:limit.max",
        )?,
        // Speeds are an open gap (units unknown); these are honest placeholders, not
        // measurements, and are Unvalidated so they cannot be frozen.
        max_velocity: migrated(
            500.0,
            Unit::MillimeterPerSecond,
            0.0,
            2000.0,
            "machine-params:velocity.placeholder",
        )?,
        max_acceleration: migrated(
            5000.0,
            Unit::MillimeterPerSecondSquared,
            0.0,
            50_000.0,
            "machine-params:accel.placeholder",
        )?,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::machine::{AxisTravelLimits, MachineParams};
    use smt_contract::degraded::PolicyFactor;
    use smt_contract::evidence::{
        BuildHash, CalibrationHash, ContentHash, HardwareIdentityHash, ProfileHash,
    };
    use smt_contract::fault::policy_table_fingerprint;
    use smt_contract::physical_parameter::Identifier;

    const NOW: WallClock = WallClock { unix_millis: 1_700_000_000_000 };

    fn files_with_machine() -> LegacyFiles {
        LegacyFiles {
            feeders: None,
            nozzles: None,
            panel: None,
            packages: None,
            camera: None,
            vacuum: None,
            machine: Some(MachineParams {
                axis_limits: Some(AxisTravelLimits {
                    x_limit_mm: -660.0,
                    y_limit_mm: -430.0,
                    rest_raw: vec![100.0, 30.0],
                }),
                redacted_rows: Vec::new(),
                redactions: Vec::new(),
            }),
        }
    }

    fn metadata(validated_axes: Vec<AxisLimits>) -> ProfileMetadata {
        let policies = default_policy_table();
        ProfileMetadata {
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
                protocol_version: Identifier("smt-v1".into()),
                drive_model: Identifier("Haijie closed-loop".into()),
                qualified_baud_rate: 115_200,
            },
            runtime_limits: RuntimeContractLimits::provisional(),
            degraded_policy: DegradedPolicy {
                velocity_factor: PolicyFactor::new(0.3).expect("valid"),
                acceleration_factor: PolicyFactor::new(0.3).expect("valid"),
                placement_permitted: false,
            },
            calibration: vec![CalibrationArtifact {
                name: Identifier("camera.top".into()),
                hash: CalibrationHash(ContentHash([9u8; 32])),
                valid_from: WallClock::from_unix_millis(NOW.unix_millis - 86_400_000),
                valid_until: WallClock::from_unix_millis(NOW.unix_millis + 86_400_000),
                residual_sigma: validated(0.01, Unit::Millimeter, 0.0, 1.0),
            }],
            now: NOW,
            validated_axis_limits: validated_axes,
        }
    }

    fn validated(value: f64, unit: Unit, min: f64, max: f64) -> PhysicalParameter<f64> {
        PhysicalParameter::new(
            value,
            unit,
            min,
            max,
            0.001,
            ParameterSource::MeasuredCalibration,
            ValidationState::Validated { by: "metrology".into(), at_unix_millis: 0 },
        )
        .expect("valid test parameter")
    }

    #[test]
    fn migration_data_alone_cannot_freeze_a_profile() {
        // The whole point: real files + reasonable metadata, and freeze still refuses.
        let files = files_with_machine();
        let outcome = try_freeze(&files, &metadata(Vec::new()));
        match outcome {
            FreezeOutcome::Refused { defect, readiness } => {
                assert!(!readiness.is_ready());
                // It refuses on something real — an unvalidated axis param or the
                // incomplete migration.
                assert!(matches!(
                    defect,
                    ProfileDefect::UnvalidatedParameter { .. }
                        | ProfileDefect::MissingAxis(_)
                        | ProfileDefect::MigrationIncomplete { .. }
                ));
            }
            other => panic!("migration alone must not freeze a profile, got {other:?}"),
        }
    }

    #[test]
    fn the_readiness_report_enumerates_every_blocker_at_once() {
        let files = files_with_machine();
        let r = readiness(&files, &metadata(Vec::new()));
        // Missing fdsj, all four axes incomplete, and the open migration gaps.
        assert!(r.blockers.iter().any(|b| matches!(b, Blocker::MissingFile { .. })));
        assert!(
            r.blockers.iter().filter(|b| matches!(b, Blocker::AxisLimitIncomplete { .. })).count()
                >= 2
        );
        assert!(r.blockers.iter().any(|b| matches!(b, Blocker::MigrationGapOpen { .. })));
    }

    #[test]
    fn assembly_needs_the_machine_params_file() {
        let mut files = files_with_machine();
        files.machine = None;
        assert_eq!(
            assemble_inputs(&files, &metadata(Vec::new())),
            Err(AssemblyError::NoMachineParams)
        );
    }

    #[test]
    fn migrated_xy_limits_are_present_but_unvalidated() {
        // The chain wires X/Y through from the machine-params file — as Unvalidated,
        // which is exactly why freeze refuses them.
        let files = files_with_machine();
        let inputs = assemble_inputs(&files, &metadata(Vec::new())).expect("assembles");
        let x = inputs.axis_limits.iter().find(|a| a.axis == AxisId::X).expect("X present");
        assert_eq!(x.min_position.value(), -660.0);
        assert!(!x.min_position.is_production_grade(), "migrated X limit must be unvalidated");
    }

    #[test]
    fn validated_metadata_limits_override_the_migrated_ones() {
        let files = files_with_machine();
        let x_validated = AxisLimits {
            axis: AxisId::X,
            min_position: validated(-660.0, Unit::Millimeter, -660.0, 50.0),
            max_position: validated(50.0, Unit::Millimeter, -660.0, 50.0),
            max_velocity: validated(500.0, Unit::MillimeterPerSecond, 0.0, 2000.0),
            max_acceleration: validated(5000.0, Unit::MillimeterPerSecondSquared, 0.0, 50_000.0),
        };
        let inputs = assemble_inputs(&files, &metadata(vec![x_validated])).expect("assembles");
        let x = inputs.axis_limits.iter().find(|a| a.axis == AxisId::X).expect("X present");
        assert!(x.min_position.is_production_grade(), "validated metadata must win");
        // Only one X entry — the migrated one was not added on top.
        assert_eq!(inputs.axis_limits.iter().filter(|a| a.axis == AxisId::X).count(), 1);
    }
}
