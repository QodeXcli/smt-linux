//! # smt-supervisor
//!
//! The supervisory loop: the outermost layer of the system (Axiom A8), where the runtime
//! contract, the fault engine, the quarantine set, the machine-state guards and the
//! evidence hook are composed into one per-cycle decision.
//!
//! It exists so that the rules the other crates express are actually *enforced together*,
//! in one place, every cycle:
//!
//! - **A1, no authority inversion.** [`Supervisor`] is the single caller of
//!   `machine_state::transition`. The operator UI builds an [`command::OperatorCommand`]
//!   and hands it in; it cannot command a transition the guards would refuse, because it
//!   never touches the transition function.
//! - **A2/A5, fault code is authoritative, response is a function of the set.** The
//!   supervisor feeds detected conditions to the `FaultEngine` and applies its arbitrated
//!   decision; it never assigns its own severity. The map from contract verdict to fault
//!   code is [`fault_map`], an explicit policy.
//! - **A3, reset is not fault-clear.** A reset clears latches; returning to service is a
//!   separate, guarded transition the supervisor gates on an accepted reset *and* a
//!   re-home.
//! - **A9, quarantine is a contract.** A stopping fault quarantines the affected scope
//!   with stated recovery conditions; nothing recovers until they are met.
//!
//! # ⚠ Safety
//!
//! The supervisor decides "stop", and a stopping fault drives the machine to `Faulted`
//! in the cycle it is detected, before any operator command. But every stop is software
//! over a link with no hardware E-stop — the supervisor makes the decision and cannot
//! force the gantry to obey a dead link. It refuses to arm until the standing residuals
//! (the missing E-stop first) are acknowledged by a named operator.
//!
//! # Where the proofs come from
//!
//! The supervisor consumes a [`supervisor::CycleInputs`] the caller assembles from the
//! subsystems it has — the serial link ([`smt_link`]) for `SerialLinkProof`, firmware
//! status for motion, vision for perception, the profile for configuration. It owns
//! safety-snapshot construction so the snapshot always matches the cycle being evaluated.
//! A convenience for the link is re-exported as [`link_proof`].

// Test code indexes small fixed result vectors; an out-of-bounds index there is a
// failing test, which is the intent.
#![cfg_attr(test, allow(clippy::indexing_slicing))]

pub mod command;
pub mod fault_map;
pub mod supervisor;

pub use command::{CommandOutcome, OperatorCommand, RefusalReason};
pub use supervisor::{
    CycleInputs, CycleOutcome, ReportedFault, SafetyInputs, Supervisor, SupervisorConfig,
};

use smt_contract::runtime_contract::{Proof, SerialLinkProof};
use smt_link::clock::MonotonicClock;
use smt_link::link::SerialLink;
use smt_link::transport::ByteTransport;

/// Pull a fresh [`SerialLinkProof`] from a live link, ready to drop into
/// [`supervisor::CycleInputs::serial_link`]. A thin convenience so the caller does not
/// have to reach through `smt_link` types itself.
///
/// Polls the link first (draining received bytes and updating health), then snapshots the
/// proof. Poll errors surface as a `NotProduced` proof — a link the transport could not
/// even read is, correctly, an absent proof that invalidates the contract.
pub fn link_proof<T: ByteTransport, C: MonotonicClock>(
    link: &mut SerialLink<T, C>,
) -> Proof<SerialLinkProof> {
    match link.poll() {
        Ok(_) => Proof::Present(link.proof()),
        Err(_) => Proof::NotProduced,
    }
}
