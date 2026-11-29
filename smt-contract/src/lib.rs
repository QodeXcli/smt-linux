//! # smt-contract
//!
//! Phase 0 contracts for the SMT pick-and-place platform: the types, proofs and
//! policies every other crate is required to speak. **This crate performs no I/O.**
//! It has no serial port, no camera, no filesystem and no clock; it is a set of
//! total functions over data, which is what makes the whole system replayable from
//! an evidence log and testable without hardware (Axioms A0 and A8).
//!
//! It is adapted from ARCH-SMT-3.1 (an EtherCAT / CiA-402 baseline) to the machine
//! that actually exists: a proprietary binary protocol over RS-232 UART to an
//! STM32F407, four axes (X, Y, Z, R), pneumatic valves with vacuum sensing, and
//! vision from a Hikvision camera through Halcon.
//!
//! ## ⚠ Standing safety residual — read before touching anything here
//!
//! **This machine's only automatic stop is a person.** A power-path E-stop *is* fitted
//! and its state *is* readable (owner-confirmed 2026-09-07): pressing it removes motor
//! power upstream of the firmware, so it stops the machine even with the MCU held in
//! reset, and the controller stays locked out until the button is released. That is the
//! operator's protection and it does not depend on this software being alive.
//!
//! What that button is not is a safety domain. It is single-channel, so a wire break or
//! a welded contact goes undetected; there is no external device monitoring to confirm
//! the drive power actually opened, and no guard interlock, so operator separation is
//! procedural. And it needs a hand on it: nothing in this machine stops it *by itself*
//! except software that may already have failed. Every stop this software *commands*
//! travels through the host, the link, the firmware and the drive, and does not happen
//! if any of those is dead.
//!
//! That is modelled explicitly rather than papered over:
//! [`safety_state::SafetyState::HardwareEstopPresent`] with
//! `hardware_estop_wired == true` is the machine as built,
//! [`safety_state::SafetyResidual`] enumerates the gaps as data, and
//! [`runtime_contract::evaluate`] refuses to declare the contract valid until a named
//! operator has acknowledged them. Every safety-relevant path in this crate carries a
//! `⚠` note saying so, per the project brief. If you find such a note has quietly
//! disappeared as this codebase grows, that is a defect, not a tidy-up.
//!
//! ## What changed from the original EtherCAT document, and why
//!
//! | Original | Here | Because |
//! |---|---|---|
//! | `EthercatProof` | [`runtime_contract::LinkProof`] | No EtherCAT master or ESC exists; the transport is a UART frame with a checksum and a sequence number. |
//! | 4 kHz / 250 µs host cycle | measured link rate, MCU-side control loop | At 115200 baud a command/response pair costs ≈1.2 ms on the wire alone. A 250 µs host↔MCU cycle is not slow, it is arithmetically impossible. See [`runtime_contract`]. |
//! | Dual-channel STO | [`safety_state::SafetyResidual::NoRedundantSafetyChannel`] | One single-channel button exists; the redundant second channel does not. Modelling it would be a lie the operator pays for. |
//! | CiA-402 actual position every cycle | [`runtime_contract::AxisFeedback`], `Option<f64>` measurements | An axis without feedback has no measured position. `None` means "cannot tell", never "zero". |
//! | EtherCAT `cycle_id` in evidence | [`time::CycleStamp`] + [`time::WallClock`] | No distributed clock exists. |
//!
//! Everything else carries over unchanged, because it was never about EtherCAT: the
//! fault code (not the caller) is authoritative; reset is not fault-clear; physical
//! scalars are typed with an envelope; evidence is a product feature.
//!
//! ## Module map
//!
//! | Module | Axiom | What it owns |
//! |---|---|---|
//! | [`time`] | — | Three non-interchangeable clocks and the frame sequence. |
//! | [`physical_parameter`] | A6 | Typed physical truth, and the parameter kinds that are *not* physical. |
//! | [`safety_state`] | A1 | The honest safety posture and the residual register. |
//! | [`machine_state`] | A1 | The supervisory state machine, with no `force` escape hatch. |
//! | [`fault`] | A2, A3, A5 | Codes, policy, the latch state machine, set arbitration, reset. |
//! | [`degraded`] | A9 | Quarantine as a contract with stated recovery conditions. |
//! | [`runtime_contract`] | A4 | The per-cycle proof object; a missing proof is invalid. |
//! | [`pneumatic`] | — | Valves, vacuum thresholds, and the pick interlock. |
//! | [`conveyor`] | A1, A6 | The three rails, the inline handshake, and the signal tower. |
//! | [`head`] | A6 | Which head may pick: fitment, mask, and the measured-offset gate. |
//! | [`feeder_bank`] | A6, A9 | Which feeder may pick: live calibration, pick-Z depth in steps, and automatic invalidation. |
//! | [`stations`] | A6 | Reject, park and nozzle-change positions — and where a refused part goes. |
//! | [`evidence`] | A7 | The Placement Provenance Record and its integrity rules. |
//! | [`migration`] | A6 | Legacy calibration, and every gap in it, as data. |
//! | [`profile`] | A0 | The freeze gate: what a profile must satisfy to exist. |
//!
//! ## The dependency law (A8)
//!
//! Contracts sit at the bottom. Within this crate the modules form a DAG:
//! `time` and `physical_parameter` depend on nothing; `safety_state` and `fault`
//! depend on those; `machine_state`, `degraded` and `runtime_contract` depend
//! inward; `evidence`, `pneumatic`, `conveyor`, `head` and `migration` sit above those,
//! and `profile` sits at the top because freezing is the last thing that happens. No module here
//! depends on a module above it, and a cycle would be an architecture defect rather
//! than a compile inconvenience.

// Library code in a contract crate must return `Result`, never unwind: a panic here
// turns a typed refusal into a process abort, and on this machine an aborted host
// process means nothing is left to command a stop. Test code is exempt because
// asserting is what tests do.
#![cfg_attr(
    not(test),
    warn(clippy::unwrap_used, clippy::expect_used, clippy::panic, clippy::float_cmp)
)]

pub mod time;

pub mod physical_parameter;

pub mod safety_state;

pub mod fault;

pub mod degraded;

pub mod machine_state;

pub mod runtime_contract;

pub mod pneumatic;

pub mod conveyor;

pub mod head;

pub mod feeder_bank;

pub mod stations;

pub mod evidence;

pub mod migration;

pub mod profile;
