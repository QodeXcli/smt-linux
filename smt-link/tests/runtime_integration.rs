#![allow(clippy::indexing_slicing)] // test fixtures are known-good
//! The link and the runtime contract, composed.
//!
//! This is the point of the whole layering: the link produces a `SerialLinkProof` from
//! real transport behaviour, and the runtime contract consumes it unchanged. These tests
//! drive that boundary with a mock transport and a manual clock — no hardware, no
//! sleeping — and assert the contract reacts to link health exactly as it should.

use smt_contract::physical_parameter::AxisId;
use smt_contract::runtime_contract::{
    evaluate, DegradationReason, InvalidReason, MotionProof, PerceptionProof, Proof, ProofBundle,
    RuntimeContractLimits, RuntimeContractState, SerialLinkProof,
};
use smt_contract::runtime_contract::{
    AxisFeedback, AxisProof, ConfigurationProof, EvidenceProof, TimingProof,
};
use smt_contract::safety_state::SafetySnapshot;
use smt_contract::time::{CycleStamp, DurationNs};
use smt_link::clock::ManualClock;
use smt_link::link::{LinkConfig, SerialLink};
use smt_link::transport::ScriptedTransport;
use smt_protocol::checksum::{ChecksumAlgorithm, ChecksumSpan, ChecksumStrategy};
use smt_protocol::decode::PayloadLengthTable;
use smt_protocol::frame::Frame;
use smt_protocol::opcode::{CommandId, SubId};
use std::collections::BTreeSet;

fn strategy() -> ChecksumStrategy {
    ChecksumStrategy::new(ChecksumAlgorithm::Xor, ChecksumSpan::CommandThroughPayload)
}

fn encode(command: CommandId, sub: u8, payload: &[u8]) -> Vec<u8> {
    let f = Frame::new(command, SubId(sub), payload);
    let mut buf = vec![0u8; f.encoded_len()];
    f.encode_into(&mut buf, strategy()).expect("encodes");
    buf
}

/// Wrap a link proof in an otherwise-healthy bundle and evaluate the contract.
fn evaluate_with_link(link_proof: SerialLinkProof) -> RuntimeContractState {
    let snapshot = SafetySnapshot::as_built(CycleStamp(1));
    let acknowledged = snapshot.residuals();
    let bundle = ProofBundle {
        serial_link: Proof::Present(link_proof),
        motion: Proof::Present(MotionProof {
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
        }),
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
        safety: Proof::Present(smt_contract::runtime_contract::SafetyProof {
            snapshot,
            acknowledged_residuals: acknowledged,
        }),
        evidence: Proof::Present(EvidenceProof { pending_records: 0, last_write_succeeded: true }),
    };
    evaluate(&bundle, &RuntimeContractLimits::provisional())
}

#[test]
fn a_link_that_never_replied_makes_the_contract_invalid() {
    // No reply scripted: the link has never seen a valid frame.
    let link = SerialLink::new(
        ScriptedTransport::new([]),
        ManualClock::new(),
        LinkConfig::provisional(strategy()),
    );
    let state = evaluate_with_link(link.proof());
    assert_eq!(
        state,
        RuntimeContractState::Invalid(InvalidReason::LinkTimeout),
        "a link that has never received a frame must invalidate the contract"
    );
}

#[test]
fn a_healthy_link_lets_the_contract_be_valid() {
    let clock = ManualClock::new();
    let mut cfg = LinkConfig::provisional(strategy());
    cfg.lengths = PayloadLengthTable::empty().with(CommandId::GET_STATUS, 2);
    let transport = ScriptedTransport::new(encode(CommandId::GET_STATUS, 0x00, &[0x9C, 0x01]));
    let mut link = SerialLink::new(transport, clock.clone(), cfg);

    link.send(CommandId::GET_STATUS, SubId(0x00), &[], true).expect("sends");
    clock.advance_millis(3);
    let out = link.poll().expect("polls");
    assert_eq!(out.frames.len(), 1);

    assert_eq!(evaluate_with_link(link.proof()), RuntimeContractState::Valid);
}

#[test]
fn a_slow_link_degrades_the_contract() {
    let clock = ManualClock::new();
    let mut cfg = LinkConfig::provisional(strategy());
    cfg.lengths = PayloadLengthTable::empty().with(CommandId::GET_STATUS, 2);
    let transport = ScriptedTransport::new(encode(CommandId::GET_STATUS, 0x00, &[0x9C, 0x01]));
    let mut link = SerialLink::new(transport, clock.clone(), cfg);

    link.send(CommandId::GET_STATUS, SubId(0x00), &[], true).expect("sends");
    // Reply comes back after 40 ms — well over the 5 ms max round trip.
    clock.advance_millis(40);
    link.poll().expect("polls");

    assert_eq!(
        evaluate_with_link(link.proof()),
        RuntimeContractState::Degraded(DegradationReason::SerialLinkSlow)
    );
}

#[test]
fn a_disconnected_transport_surfaces_as_an_error_then_link_timeout() {
    let mut transport = ScriptedTransport::new([]);
    transport.disconnect();
    let mut link =
        SerialLink::new(transport, ManualClock::new(), LinkConfig::provisional(strategy()));
    // A send on a dead port is an error, not a silent success.
    assert!(link.send(CommandId::VALVE_CTRL, SubId(0x01), &[0x00], false).is_err());
    // And the poll surfaces the transport error.
    assert!(link.poll().is_err());
}
