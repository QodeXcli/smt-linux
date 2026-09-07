//! The supervisory loop, exercised end to end.
//!
//! These build a supervisor, walk it through startup and arming, and prove the
//! load-bearing rules hold when everything is composed: arming is refused until residuals
//! are acknowledged, a stopping fault drives the machine to Faulted before a command is
//! honoured, and returning to service requires a reset AND a re-home.

use smt_contract::fault::{
    default_policy_table, AuthorizationLevel, FaultCode, FaultResponse, ResetRequest,
};
use smt_contract::machine_state::MachineState;
use smt_contract::physical_parameter::AxisId;
use smt_contract::runtime_contract::{
    AxisFeedback, AxisProof, ConfigurationProof, EvidenceProof, MotionProof, PerceptionProof,
    Proof, RuntimeContractLimits, RuntimeContractState, LinkProof, TimingProof,
};
use smt_contract::safety_state::{SafetySnapshot, SafetyState};
use smt_contract::time::{CycleStamp, DurationNs, FrameSequence, WallClock};
use smt_supervisor::{
    CommandOutcome, CycleInputs, OperatorCommand, ReportedFault, SafetyInputs, Supervisor,
    SupervisorConfig,
};
use std::collections::BTreeSet;

fn supervisor() -> Supervisor {
    Supervisor::new(SupervisorConfig {
        limits: RuntimeContractLimits::provisional(),
        policies: default_policy_table(),
    })
}

fn healthy_serial() -> Proof<LinkProof> {
    Proof::Present(LinkProof {
        last_rx_sequence: FrameSequence(10),
        last_tx_sequence: FrameSequence(10),
        time_since_last_valid_frame: DurationNs::from_millis(2),
        measured_round_trip: DurationNs::from_millis(3),
        frame_corrupt_count: 0,
        frame_sequence_gap_count: 0,
        transport: smt_contract::runtime_contract::LinkTransport::Serial { baud: 115_200 },
    })
}

fn healthy_motion() -> Proof<MotionProof> {
    Proof::Present(MotionProof {
        axes: AxisId::ALL
            .iter()
            .map(|axis| AxisProof {
                axis: *axis,
                feedback: if *axis == AxisId::R {
                    AxisFeedback::OpenLoop
                } else {
                    AxisFeedback::Closed
                },
                commanded_within_workspace: true,
                following_error: if *axis == AxisId::R { None } else { Some(0.0) },
                firmware_accepted_setpoint: true,
            })
            .collect(),
        quarantined_axes: BTreeSet::new(),
    })
}

fn healthy_inputs(command: OperatorCommand) -> CycleInputs {
    CycleInputs {
        link: healthy_serial(),
        motion: healthy_motion(),
        perception: Proof::Present(PerceptionProof {
            frame_age: DurationNs::from_millis(10),
            alignment_confidence: 0.99,
            correction_in_use: false,
        }),
        configuration: Proof::Present(ConfigurationProof {
            profile_hash_matches: true,
            policy_fingerprint_matches: true,
            calibration_within_validity: true,
        }),
        timing: Proof::Present(TimingProof {
            last_cycle_duration: DurationNs::from_millis(3),
            overruns_in_window: 0,
            worst_cycle_in_window: DurationNs::from_millis(5),
        }),
        evidence: Proof::Present(EvidenceProof { pending_records: 0, last_write_succeeded: true }),
        safety: SafetyInputs::as_built(),
        reported_faults: Vec::new(),
        wall_clock: WallClock::from_unix_millis(1_700_000_000_000),
        command,
    }
}

/// Walk the startup chain to SafeIdle.
fn bring_up(sup: &mut Supervisor) {
    for to in [
        MachineState::Boot,
        MachineState::SelfTest,
        MachineState::HardwareIdentified,
        MachineState::ProfileValidated,
        MachineState::CalibrationValidated,
        MachineState::SafetyReady,
        MachineState::LinkEstablished,
        MachineState::RtReady,
        MachineState::SafeIdle,
    ] {
        assert!(sup.advance_startup(to), "startup step to {to:?} should be legal");
    }
    assert_eq!(sup.machine_state(), MachineState::SafeIdle);
}

fn all_residuals() -> Vec<smt_contract::safety_state::SafetyResidual> {
    SafetySnapshot::as_built(CycleStamp(0)).residuals()
}

#[test]
fn arming_is_refused_until_the_residuals_are_acknowledged() {
    let mut sup = supervisor();
    bring_up(&mut sup);

    // Try to arm without acknowledging the missing-E-stop residual: refused.
    let out = sup.cycle(healthy_inputs(OperatorCommand::Arm));
    assert!(matches!(out.command, CommandOutcome::Refused { .. }));
    assert_eq!(out.machine_state, MachineState::SafeIdle);

    // Acknowledge, then arm succeeds.
    sup.cycle(healthy_inputs(OperatorCommand::AcknowledgeResiduals {
        operator_id: "op-1".into(),
        residuals: all_residuals(),
    }));
    let out = sup.cycle(healthy_inputs(OperatorCommand::Arm));
    assert!(matches!(out.command, CommandOutcome::Accepted { .. }), "{:?}", out.command);
    assert_eq!(out.machine_state, MachineState::Armed);
}

#[test]
fn the_full_chain_reaches_production_only_through_armed() {
    let mut sup = supervisor();
    bring_up(&mut sup);
    sup.cycle(healthy_inputs(OperatorCommand::AcknowledgeResiduals {
        operator_id: "op-1".into(),
        residuals: all_residuals(),
    }));
    sup.cycle(healthy_inputs(OperatorCommand::Arm));
    assert_eq!(sup.machine_state(), MachineState::Armed);
    let out = sup.cycle(healthy_inputs(OperatorCommand::StartProduction));
    assert!(matches!(out.command, CommandOutcome::Accepted { .. }));
    assert_eq!(out.machine_state, MachineState::Production);
    assert_eq!(out.contract, RuntimeContractState::Valid);
}

#[test]
fn a_link_loss_in_production_stops_the_machine_before_any_command() {
    let mut sup = supervisor();
    bring_up(&mut sup);
    sup.cycle(healthy_inputs(OperatorCommand::AcknowledgeResiduals {
        operator_id: "op-1".into(),
        residuals: all_residuals(),
    }));
    sup.cycle(healthy_inputs(OperatorCommand::Arm));
    sup.cycle(healthy_inputs(OperatorCommand::StartProduction));
    assert_eq!(sup.machine_state(), MachineState::Production);

    // The link drops: no serial proof this cycle.
    let mut inputs = healthy_inputs(OperatorCommand::None);
    inputs.link = Proof::NotProduced;
    let out = sup.cycle(inputs);

    assert!(out.stop_issued, "a lost link must stop the machine");
    assert_eq!(out.machine_state, MachineState::Faulted);
    assert_eq!(out.fault_decision.response, FaultResponse::ImmediateStop);
    assert!(out.fault_decision.active_set.contains(&FaultCode::LinkTimeout));
}

#[test]
fn an_operator_stop_is_never_refused() {
    let mut sup = supervisor();
    bring_up(&mut sup);
    sup.cycle(healthy_inputs(OperatorCommand::AcknowledgeResiduals {
        operator_id: "op-1".into(),
        residuals: all_residuals(),
    }));
    sup.cycle(healthy_inputs(OperatorCommand::Arm));
    sup.cycle(healthy_inputs(OperatorCommand::StartProduction));
    let out = sup.cycle(healthy_inputs(OperatorCommand::Stop));
    assert!(matches!(out.command, CommandOutcome::Accepted { .. }));
    assert!(out.stop_issued);
    assert_eq!(out.machine_state, MachineState::Faulted);
}

#[test]
fn returning_to_service_needs_a_reset_and_a_re_home() {
    let mut sup = supervisor();
    bring_up(&mut sup);
    sup.cycle(healthy_inputs(OperatorCommand::AcknowledgeResiduals {
        operator_id: "op-1".into(),
        residuals: all_residuals(),
    }));
    sup.cycle(healthy_inputs(OperatorCommand::Arm));
    sup.cycle(healthy_inputs(OperatorCommand::StartProduction));

    // A vacuum drop stops the machine.
    let mut inputs = healthy_inputs(OperatorCommand::None);
    inputs.reported_faults = vec![ReportedFault {
        code: FaultCode::VacuumDrop,
        subject: smt_contract::fault::FaultSubject::Machine,
        present: true,
    }];
    let out = sup.cycle(inputs);
    assert_eq!(out.machine_state, MachineState::Faulted);
    assert!(out.quarantined.contains(&smt_contract::fault::Isolation::PickPath));

    // The condition clears.
    let mut inputs = healthy_inputs(OperatorCommand::None);
    inputs.reported_faults = vec![ReportedFault {
        code: FaultCode::VacuumDrop,
        subject: smt_contract::fault::FaultSubject::Machine,
        present: false,
    }];
    sup.cycle(inputs);

    // Trying to return without a reset is refused.
    let out = sup.cycle(healthy_inputs(OperatorCommand::ReturnToSafeIdle));
    assert!(matches!(out.command, CommandOutcome::Refused { .. }));

    // Reset, then re-home, then return.
    let request = ResetRequest {
        operator_id: "op-1".into(),
        authorization: AuthorizationLevel::Operator,
        cycle: sup.cycle_stamp().next(),
        at: WallClock::from_unix_millis(1_700_000_000_000),
        observed_machine_state: MachineState::Faulted,
        observed_safety_state: SafetyState::SoftwareOnly,
    };
    let out = sup.cycle(healthy_inputs(OperatorCommand::RequestReset(request)));
    assert!(matches!(out.command, CommandOutcome::Accepted { .. }), "{:?}", out.command);

    // Reset accepted but not yet re-homed -> return refused.
    let out = sup.cycle(healthy_inputs(OperatorCommand::ReturnToSafeIdle));
    assert!(matches!(out.command, CommandOutcome::Refused { .. }));

    sup.cycle(healthy_inputs(OperatorCommand::ConfirmReHomed));
    let out = sup.cycle(healthy_inputs(OperatorCommand::ReturnToSafeIdle));
    assert!(matches!(out.command, CommandOutcome::Accepted { .. }), "{:?}", out.command);
    assert_eq!(out.machine_state, MachineState::SafeIdle);
}
