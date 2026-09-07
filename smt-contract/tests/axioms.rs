//! Cross-module assertions on the architectural axioms.
//!
//! The unit tests inside each module check that module's own behaviour. These check
//! the properties that only appear when the modules are put together — the ones a
//! reviewer would otherwise have to verify by reading, and that a refactor could
//! quietly break without failing any single-module test.
//!
//! Each test names the axiom it defends.

use smt_contract::degraded::{
    CommandRefusal, CommandRequirements, PolicyFactor, Quarantine, QuarantineSet, RecoveryCondition,
};
use smt_contract::evidence::{
    BuildHash, CalibrationHash, ContentHash, HardwareIdentityHash, PlacementProvenanceRecord,
    ProfileHash, ProvenanceIdentity,
};
use smt_contract::fault::{
    arbitrate, default_policy_table, policy_table_fingerprint, AuthorizationLevel, FaultCode,
    FaultEngine, FaultEvent, FaultResponse, FaultSubject, Isolation, ResetOutcome, ResetRequest,
};
use smt_contract::machine_state::{
    transition, GuardFailure, MachineState, TransitionContext, TransitionError,
};
use smt_contract::migration::legacy_snapshot;
use smt_contract::physical_parameter::AxisId;
use smt_contract::pneumatic::{
    InterlockVerdict, PickPhase, VacuumInterlock, VacuumReading, VacuumThresholds,
};
use smt_contract::runtime_contract::{
    evaluate, InvalidReason, MissingProof, ProofBundle, RuntimeContractLimits, RuntimeContractState,
};
use smt_contract::safety_state::{SafetyResidual, SafetySnapshot, SafetyState};
use smt_contract::time::{CycleStamp, DurationNs, TimePoint, WallClock};

use std::collections::BTreeSet;

fn ctx(contract: RuntimeContractState, cycle: CycleStamp) -> TransitionContext {
    let safety = SafetySnapshot::as_built(cycle);
    let acknowledged = safety.residuals();
    TransitionContext {
        cycle,
        runtime_contract: contract,
        safety,
        acknowledged_residuals: acknowledged,
        reset_accepted: false,
        axes_rehomed: false,
    }
}

/// **A0 — contracts before silicon.** Every artefact the axiom names exists as a
/// typed value, not as a document or a convention.
#[test]
fn a0_every_named_artefact_is_a_type() {
    let _machine_state = MachineState::SafeIdle;
    let _safety = SafetySnapshot::as_built(CycleStamp(0));
    let _policy = default_policy_table();
    let _contract =
        evaluate(&ProofBundle::nothing_produced(), &RuntimeContractLimits::provisional());
    let _profile_inputs_exist = legacy_snapshot().expect("migration snapshot builds");
}

/// **A1 — no authority inversion.** Software cannot assert a safety guarantee it does
/// not have. A working E-stop cuts the power, but this machine is still single-channel,
/// unmonitored and unguarded, so the as-built residuals are always reported and arming
/// is refused until they are acknowledged.
#[test]
fn a1_software_cannot_claim_safety_authority_it_does_not_have() {
    let snapshot = SafetySnapshot::as_built(CycleStamp(1));
    let residuals = snapshot.residuals();
    for r in SafetyResidual::AS_BUILT {
        assert!(residuals.contains(&r), "{r:?} must always be reported on this machine");
    }

    let mut c = ctx(RuntimeContractState::Valid, CycleStamp(1));
    c.acknowledged_residuals.clear();
    assert!(matches!(
        transition(MachineState::SafeIdle, MachineState::Armed, &c),
        Err(TransitionError::GuardFailed { reason: GuardFailure::ResidualsUnacknowledged { .. } })
    ));
}

/// **A2 — the fault code is authoritative.** A subsystem reports a code; policy alone
/// decides what happens. The pneumatic interlock, which detects the most safety-
/// relevant condition on the machine, cannot choose its own severity.
#[test]
fn a2_a_detecting_subsystem_cannot_choose_its_own_severity() {
    let interlock = VacuumInterlock {
        thresholds: VacuumThresholds::from_legacy().expect("legacy thresholds"),
        acquisition_grace: DurationNs::from_millis(300),
    };
    let reading =
        VacuumReading { adc: 100, received_at: TimePoint::from_nanos(0), cycle: CycleStamp(1) };

    // The interlock's whole output is a code plus prose. There is no severity in it.
    let InterlockVerdict::Trip { code, .. } = interlock.evaluate(PickPhase::Carrying, &reading)
    else {
        panic!("losing vacuum while carrying must trip");
    };
    assert_eq!(code, FaultCode::VacuumDrop);

    // Severity comes from the table, and only from the table.
    let table = default_policy_table();
    let policy = table.iter().find(|p| p.code == code).expect("policy row");
    assert_eq!(policy.response, FaultResponse::ControlledStop);
}

/// **A3 — reset is not fault clear.** A sensor going healthy leaves the latch held;
/// an accepted reset clears the latch but does not return the machine to production.
#[test]
fn a3_the_full_reset_path_never_shortcuts_to_production() {
    let mut engine = FaultEngine::with_default_policy();
    engine.observe_active(FaultEvent::machine(FaultCode::VacuumDrop, CycleStamp(10)));

    // 1. The sensor recovers. The machine still has no right to run.
    engine.observe_cleared(FaultCode::VacuumDrop, FaultSubject::Machine, CycleStamp(11));
    assert!(engine.active_set().contains(&FaultCode::VacuumDrop));

    // 2. An authorised reset clears the latch.
    let request = ResetRequest {
        operator_id: "op-1".into(),
        authorization: AuthorizationLevel::Operator,
        cycle: CycleStamp(12),
        at: WallClock::from_unix_millis(1_700_000_000_000),
        observed_machine_state: MachineState::Faulted,
        observed_safety_state: SafetyState::SoftwareOnly,
    };
    let outcome = engine.apply_reset(
        &request,
        CycleStamp(12),
        MachineState::Faulted,
        SafetyState::SoftwareOnly,
    );
    assert!(matches!(outcome, ResetOutcome::Accepted { .. }));
    assert!(engine.active_set().is_empty());

    // 3. Clearing the latch is still not permission to run. Faulted reaches SafeIdle
    //    only after re-homing, and Production only through Armed after that.
    let mut c = ctx(RuntimeContractState::Valid, CycleStamp(12));
    c.reset_accepted = true;
    assert!(transition(MachineState::Faulted, MachineState::Production, &c).is_err());
    assert!(matches!(
        transition(MachineState::Faulted, MachineState::SafeIdle, &c),
        Err(TransitionError::GuardFailed { reason: GuardFailure::AxesNotReHomed })
    ));
    c.axes_rehomed = true;
    assert_eq!(
        transition(MachineState::Faulted, MachineState::SafeIdle, &c),
        Ok(MachineState::SafeIdle)
    );
    assert_eq!(
        transition(MachineState::SafeIdle, MachineState::Armed, &c),
        Ok(MachineState::Armed)
    );
    assert_eq!(
        transition(MachineState::Armed, MachineState::Production, &c),
        Ok(MachineState::Production)
    );
}

/// **A4 — determinism over percentiles.** The cycle budget is a declared bound in the
/// frozen limits, and the observed worst case is carried separately as evidence. The
/// two are different fields because they are different kinds of claim.
#[test]
fn a4_the_bound_and_the_evidence_are_separate_fields() {
    let limits = RuntimeContractLimits::provisional();
    assert_eq!(limits.host_cycle_budget, DurationNs::from_millis(10));
    // `TimingProof::worst_cycle_in_window` is evidence and does not define the bound;
    // exceeding the budget is counted in `overruns_in_window`, which degrades the
    // contract. Asserted in runtime_contract's own tests; asserted here only that the
    // budget lives in the frozen limits, where the profile hash covers it.
}

/// **A5 — the response is a function of the fault set.** Two faults that are each a
/// controlled stop combine into an immediate stop.
#[test]
fn a5_arbitration_is_not_max_severity() {
    let table = default_policy_table();
    let vacuum: BTreeSet<_> = [FaultCode::VacuumDrop].into_iter().collect();
    let link: BTreeSet<_> = [FaultCode::LinkTimeout].into_iter().collect();
    let both: BTreeSet<_> = [FaultCode::VacuumDrop, FaultCode::LinkTimeout].into_iter().collect();

    assert_eq!(arbitrate(&vacuum, &table), FaultResponse::ControlledStop);
    assert_eq!(arbitrate(&link, &table), FaultResponse::ImmediateStop);
    assert_eq!(arbitrate(&both, &table), FaultResponse::ImmediateStop);

    // And the genuinely combinatorial case: two responses that are each less than an
    // immediate stop, whose combination is one.
    let follow_plus_vision: BTreeSet<_> =
        [FaultCode::AxisFollowingError, FaultCode::VisionAlignmentLowConfidence]
            .into_iter()
            .collect();
    assert_eq!(arbitrate(&follow_plus_vision, &table), FaultResponse::ImmediateStop);
}

/// **A6 — physical truth is typed.** Migrated legacy values carry their source, their
/// file resolution as uncertainty, and an unvalidated verdict.
#[test]
fn a6_migrated_calibration_is_typed_sourced_and_unvalidated() {
    let snapshot = legacy_snapshot().expect("snapshot builds");
    let slot = snapshot.feeders.first().expect("slot 1");
    assert!(slot.x.uncertainty() > 0.0);
    assert!(!slot.x.is_production_grade());
    assert!(
        snapshot.blocking_gaps().len() >= 4,
        "the still-open questions are enumerated, not hidden"
    );
}

/// **A7 — evidence is a product feature.** A record missing any part of its identity
/// is refused, and refusing it is a stopping fault rather than a log line.
#[test]
fn a7_an_incomplete_record_is_refused_and_that_is_a_stopping_fault() {
    let table = default_policy_table();
    let policy = table
        .iter()
        .find(|p| p.code == FaultCode::EvidenceWriteFailure)
        .expect("evidence failures have a policy");
    assert_eq!(policy.response, FaultResponse::ControlledStop);
    assert_eq!(policy.isolation.resolve(FaultSubject::Machine), Isolation::WholeMachine);

    // And the identity a record must carry is four distinct hash types, so they
    // cannot be transposed by accident.
    let _identity = ProvenanceIdentity {
        build: BuildHash(ContentHash([1; 32])),
        profile: ProfileHash(ContentHash([2; 32])),
        hardware: HardwareIdentityHash(ContentHash([3; 32])),
        calibration: CalibrationHash(ContentHash([4; 32])),
        policy_fingerprint: policy_table_fingerprint(&table),
    };
}

/// **A9 — degraded mode has invariants.** A quarantine raised from a fault decision
/// blocks every command that depends on the quarantined axis, and lifts only when
/// every stated recovery condition is met.
#[test]
fn a9_a_fault_quarantines_an_axis_and_blocks_dependent_commands() {
    let mut engine = FaultEngine::with_default_policy();
    engine.observe_active(FaultEvent::axis(
        FaultCode::AxisFollowingError,
        AxisId::Y,
        CycleStamp(1),
    ));
    let decision = engine.decide();
    assert!(decision.isolation.contains(&Isolation::Axis(AxisId::Y)));

    let recovery: BTreeSet<_> = [
        RecoveryCondition::CausingFaultCleared,
        RecoveryCondition::AuthorizedResetAccepted,
        RecoveryCondition::AxesReHomed,
    ]
    .into_iter()
    .collect();
    let mut quarantines = QuarantineSet::new();
    for scope in &decision.isolation {
        quarantines.insert(
            Quarantine::new(*scope, FaultCode::AxisFollowingError, CycleStamp(1), recovery.clone())
                .expect("valid quarantine"),
        );
    }

    // A Z descent depends on X and Y being where the planner believes.
    assert_eq!(
        quarantines.admits(&CommandRequirements::for_axes([AxisId::X, AxisId::Y, AxisId::Z])),
        Err(CommandRefusal::DependsOnQuarantinedAxis {
            axis: AxisId::Y,
            cause: FaultCode::AxisFollowingError,
        })
    );

    // Partial recovery lifts nothing.
    let partial: BTreeSet<_> = [RecoveryCondition::CausingFaultCleared].into_iter().collect();
    assert!(!quarantines.try_lift(Isolation::Axis(AxisId::Y), &partial));
    assert!(quarantines.try_lift(Isolation::Axis(AxisId::Y), &recovery));
    assert!(quarantines.admits(&CommandRequirements::for_axes([AxisId::Y])).is_ok());
}

/// A missing proof is never valid-by-default, whichever subsystem is missing.
#[test]
fn no_subsystem_can_be_absent_and_still_pass() {
    let limits = RuntimeContractLimits::provisional();
    assert_eq!(
        evaluate(&ProofBundle::nothing_produced(), &limits),
        RuntimeContractState::Invalid(InvalidReason::ProofMissing(MissingProof::Link))
    );
    assert!(!evaluate(&ProofBundle::nothing_produced(), &limits).permits_production());
}

/// The degraded-mode envelope actually reduces something. A `PolicyFactor` of 1.0 is
/// legal (a profile may choose not to slow a particular axis) but a factor outside
/// `(0, 1]` is not, so "degraded mode" can never speed the machine up.
#[test]
fn degraded_mode_can_never_be_faster_than_normal() {
    assert!(PolicyFactor::new(1.0).is_ok());
    assert!(PolicyFactor::new(1.000_001).is_err());
    let half = PolicyFactor::new(0.5).expect("valid");
    assert_eq!(half.apply(500.0), 250.0);
}

/// Records survive a serialisation round trip unchanged. The evidence archive is
/// worthless if reading it back gives a different record than was written.
#[test]
fn provenance_records_round_trip_through_json() {
    let json = r#"{
        "placement_id": {
            "board_serial": "PCB-0001",
            "designator": "C14",
            "attempt": 1
        },
        "identity": {
            "build":       "0101010101010101010101010101010101010101010101010101010101010101",
            "profile":     "0202020202020202020202020202020202020202020202020202020202020202",
            "hardware":    "0303030303030303030303030303030303030303030303030303030303030303",
            "calibration": "0404040404040404040404040404040404040404040404040404040404040404",
            "policy_fingerprint": 12345
        },
        "cycle": 900,
        "at": {"unix_millis": 1700000000000},
        "motion": {
            "setpoints": [
                {"axis": "X", "commanded": -120.5, "measured": -120.498, "unit": "Millimeter"},
                {"axis": "R", "commanded": 90.0, "measured": null, "unit": "Degree"}
            ],
            "feeder_slot": 3,
            "nozzle": 503,
            "vacuum_settle": 300000000
        },
        "vision": null,
        "correction": null,
        "active_faults": [],
        "outcome": "Placed",
        "result_error": {
            "x_mm": 0.004, "y_mm": -0.002, "theta_deg": 0.05,
            "source": "EstimatedFromPrePlaceVision"
        }
    }"#;

    let record: PlacementProvenanceRecord =
        serde_json::from_str(json).expect("the archive format must parse");
    assert_eq!(record.validate(), Ok(()));

    // Hashes are hex strings in the archive, so a stored record can be diffed and
    // compared against tooling output by eye.
    let reserialised = serde_json::to_string(&record).expect("serialises");
    assert!(reserialised.contains(&"01".repeat(32)), "hashes must serialise as hex");

    let again: PlacementProvenanceRecord =
        serde_json::from_str(&reserialised).expect("round trips");
    assert_eq!(record, again);

    // The open-loop axis survives the round trip as "unknown", not as zero.
    let rot = again.motion.setpoints.iter().find(|s| s.axis == AxisId::R).expect("R setpoint");
    assert_eq!(rot.measured, None);
}
