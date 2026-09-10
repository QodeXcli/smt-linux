//! # smt-protocol
//!
//! **What this crate is:** the `no_std`, allocation-free codec for a framed binary
//! envelope — header magic, command byte, sub-ID byte, payload, one checksum byte,
//! trailer — and the streaming decoder that recovers such frames from a byte stream.
//!
//! **What it is for, today:** the **new host↔firmware protocol**. Both ends of that link
//! are being rewritten in Rust, so its grammar is ours to define, and `smt_firmware::proto`
//! defines it *on this envelope*: command IDs above the legacy range (`0x50`
//! `STREAM_CHECKPOINT`, `0x51` `STOP`), explicit little-endian payload layouts, a fixed
//! payload length per command, and one checksum convention —
//! [`checksum::ChecksumStrategy::NEW_PROTOCOL`]. On that protocol nothing here is a
//! hypothesis: the length table is known, so the decoder runs in
//! [`decode::FramingMode::LengthTable`] and every frame is authoritative.
//!
//! **What it is not:** a model of how the *legacy* machine talks to its host. It was
//! written as one, from `docs/legacy-system-report.md`, and that premise is refuted from
//! both ends of the link and then confirmed on the wire:
//!
//! * the vendor host application sends `Encoding.ASCII.GetBytes(..)` through
//!   `UdpClient` and cannot open a COM port;
//! * the controller image contains no `AA 55`, no `0D 0A` trailer, and no `cmp #0xAA` —
//!   it contains an ASCII digit converter and a dispatch over command letters;
//! * the capture (`captures/01_x_jogs.pcap`, 2026-09-07) shows the real grammar:
//!   `001000x` = X +10.00 mm, one ASCII datagram per command to UDP `:1000`, telemetry
//!   `x,<X>,<Y>,s` back on `:6666`.
//!
//! That live grammar is implemented in `smt_link::udp`, not here. The legacy-facing parts
//! of this crate are kept as the **migration record** — they document what was believed,
//! how it was tested, and why it fell — and are marked as such:
//!
//! | item | status |
//! |---|---|
//! | [`frame`], [`decode`], [`checksum`] core | **live** — the new protocol's envelope |
//! | [`opcode::CommandId`], [`opcode::SubId`], [`opcode::CommandId::is_motion_capable`] | **live** — the new protocol reuses the byte layout and the safety classification |
//! | the five `CMD_*` constants in [`opcode`], [`opcode::AxisSubId`], [`opcode::ValveSubId`] | **legacy record** — refuted for the host link; retained for tests and traceability |
//! | [`checksum::ChecksumStrategy::ALL_CANDIDATES`] | **legacy record** — the nine conventions once enumerated because the report said "XOR/SUM" |
//! | `oracle` (capture analysis for a binary link) | **legacy record**, behind the `legacy` feature — off by default, off the dependency path |
//!
//! ## The envelope
//!
//! ```text
//! +------+------+---------+--------+-----------+----------+------+------+
//! | 0xAA | 0x55 | Command | Sub-ID | Payload   | Checksum | 0x0D | 0x0A |
//! +------+------+---------+--------+-----------+----------+------+------+
//! ```
//!
//! ## ⚠ The framing hazard, and why the new protocol never meets it
//!
//! The envelope carries **no length field** and **does not escape its trailer**, so
//! payload bytes can contain `0D 0A`. A reader without a payload-length table must scan
//! for the trailer, and when a payload contains that sequence the frame is cut in the
//! wrong place — leaving a one-byte checksum as the only guard, which a wrongly-split
//! frame passes by chance roughly once in 256.
//!
//! On this machine a misparsed motion command drives a real gantry, and **nothing
//! automatic stops it** — the E-stop works but needs a person (`docs/SAFETY-RESIDUALS.md`).
//! So the codec makes the distinction unavoidable in the type system:
//! [`decode::FramingMode::LengthTable`] is unambiguous and yields
//! [`decode::FrameConfidence::LengthKnown`]; [`decode::FramingMode::TrailerScan`] yields
//! [`decode::FrameConfidence::TrailerScanned`], whose
//! [`decode::FrameConfidence::is_authoritative`] is `false`. Nothing that drives the
//! machine may act on a non-authoritative frame. The new protocol fixes every payload
//! length, so it always decodes in `LengthTable` mode; `TrailerScan` exists only for
//! reading an unknown stream.
//!
//! ## Why this crate has no dependencies
//!
//! The same codec runs in the STM32F407 firmware, so it is `no_std` and its core
//! allocates nothing — [`frame::Frame`] borrows its payload and encodes into a
//! caller-supplied buffer. It does **not** depend on `smt-contract`, which uses `String`
//! and `BTreeMap` and is therefore not `no_std`; mapping protocol values onto contract
//! domain types is the host-side transport layer's job. Firmware builds with
//! `default-features = false`.

#![cfg_attr(not(test), no_std)]
// Library code must not panic: this codec runs in firmware, where an unwind is a reset,
// and on the host, where it is the death of the process that commands the stop. Test
// code is exempt because asserting is what tests do.
#![cfg_attr(
    not(test),
    warn(clippy::unwrap_used, clippy::expect_used, clippy::panic, clippy::indexing_slicing)
)]
// In a test, an out-of-bounds index is a failing assertion, which is the desired
// outcome. The workspace-level lint is aimed at library code and is relaxed here.
#![cfg_attr(test, allow(clippy::indexing_slicing))]

pub mod checksum;

pub mod frame;

pub mod opcode;

pub mod decode;

/// Capture analysis for a framed binary link — the tool that would have recovered the
/// legacy protocol's unknowns from serial traffic. The legacy link turned out to be
/// ASCII over UDP, so this is a migration record: correct, tested, and pointed at a
/// protocol the machine does not speak. Enable with the `legacy` feature.
#[cfg(feature = "legacy")]
pub mod oracle;
