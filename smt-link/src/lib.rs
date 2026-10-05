//! # smt-link
//!
//! The host's side of the wire to the STM32F407: it measures the link's health and
//! produces the `smt_contract::runtime_contract::LinkProof` the runtime contract consumes
//! each cycle. It is the layer where real I/O and real time finally enter the system.
//!
//! There are **two links** in this crate, because there are two controllers in this
//! project's life:
//!
//! | module | speaks to | grammar | status |
//! |---|---|---|---|
//! | [`udp`] | the **vendor firmware** on the machine today | ASCII datagrams, UDP `:1000` out, `:6666` telemetry in — decoded from the wire (`docs/udp-protocol.md`) | **live**: `manual`, `jog`, `udp-run` drive it |
//! | [`link`] | the **new firmware** (`smt-firmware`), once flashed | the `smt-protocol` binary envelope over a byte stream | engine complete; exercised over a loopback transport (`smt-app dry-run`) until the firmware has a transport |
//!
//! The vendor firmware is what runs the line now, so [`udp`] is the path that moves the
//! machine. [`link`] is the path the rewrite will use; it is kept honest by the same
//! proof type and the same supervisor, so switching controllers changes the transport,
//! not the safety chain.
//!
//! ## ⚠ This is the software stop path, and it is the only one software has
//!
//! Every command this software issues, a stop included, leaves through this link. So the
//! link never treats a failed write as success ([`link::LinkError::ShortWrite`] is a
//! fault), and its proof reports lost communications honestly so the contract
//! invalidates. What it cannot do is force a stop when the wire is cut — nothing in
//! software can. The machine's E-stop can (`smt_contract::safety_state`), and it is the
//! only thing that can, which is why an unattended run is never safe here.
//!
//! ## Testable without hardware, by construction
//!
//! Both the byte transport ([`transport::ByteTransport`]) and the clock
//! ([`clock::MonotonicClock`]) are traits. The whole engine runs against
//! [`transport::LoopbackTransport`] / [`transport::ScriptedTransport`] and
//! [`clock::ManualClock`] in tests, and against a real RS-232 port and
//! [`clock::StdClock`] in production, with no change to [`link::SerialLink`]. The real
//! serial adapter is a dozen-line impl of `ByteTransport` over the `serialport` crate,
//! added on the target host — deliberately not in this crate, so the workspace builds
//! and tests with no hardware dependency.
//!
//! ## What the framed link refuses to paper over
//!
//! A [`link::LinkConfig`] carries the checksum convention and the payload-length table.
//! For the new protocol both are decisions, not discoveries:
//! `smt_protocol::checksum::ChecksumStrategy::NEW_PROTOCOL` and the fixed lengths
//! `smt_firmware::proto` declares. The engine still models the alternative honestly:
//!
//! - With **no length table**, framing falls back to trailer-scan, and every received
//!   frame is **non-authoritative** ([`link::ReceivedFrame::is_authoritative`] is
//!   `false`) — usable for reading an unknown stream, never for a motion decision.
//! - The envelope has **no wire sequence number**, so the proof's sequence and gap
//!   fields are host-side counters and request-timeout counts, not wire values. See
//!   [`link`] for exactly what each means. This is a genuine mismatch with the
//!   EtherCAT-era `LinkProof` shape, surfaced rather than hidden.

// Test code indexes decoded frames and buffers directly; an out-of-bounds index there
// is a failing test, which is the intent. Library indexing is bounds-checked.
#![cfg_attr(test, allow(clippy::indexing_slicing))]

pub mod clock;
pub mod link;
pub mod transport;

/// Real UDP + ASCII controller link, decoded from the wire (supersedes the serial
/// `link`/`smt-protocol` path). See `udp` for the confirmed grammar.
pub mod udp;

/// A machine program that lowers confirmed moves to UDP command datagrams — the
/// execution backend between planning and the wire.
pub mod program;

/// ConfigurationProof: is the running system the frozen one?
pub mod config;
/// EvidenceProof: placement-record archive health (Axiom A7).
pub mod evidence;
/// MotionProof from the controller's open-loop telemetry (no encoder feedback exists).
pub mod motion;

/// Host-side vacuum-switch holder feeding the contract's vacuum decision function.
pub mod vacuum;
/// The **third** link: motion on the `ZMC304X-1`, which owns X / Y1 / Y2 since the
/// owner's 2026-09-26 decision. ZBasic command grammar, a dry-run controller, the pulse
/// scale this machine has not measured, and the gantry as X with Y1/Y2 as a pair.
pub mod zmc;

/// Fanning one stop out to three independent controllers over three independent links.
pub mod stop;
