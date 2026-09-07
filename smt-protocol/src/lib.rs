//! # smt-protocol
//!
//! # ⛔ SUPERSEDED for the host link — the framing premise below is REFUTED
//!
//! This crate models a **binary, `0xAA55`-framed protocol over RS-232**. The machine
//! does not speak that to its host. Evidence from **both ends** of the link, neither
//! needing a traffic capture:
//!
//! * **Host side** — the controller application sends with
//!   `Encoding.ASCII.GetBytes(..)` through `UdpClient` (ports 1000 and 2000, one
//!   datagram per command) and receives with `Encoding.ASCII.GetString(..)`. It contains
//!   **no reference to `System.IO.Ports` at all**: it cannot open a COM port.
//! * **Firmware side** — the framing constant is **absent from the controller image**:
//!   `AA 55` and `55 AA` as bytes, `0x0000AA55` as a word literal, `cmp #0xAA` as an
//!   immediate, and `MOVW`/`MOVT` immediates all return zero hits, as does the `0D 0A`
//!   trailer. The image instead carries an ASCII digit/hex converter and a dispatch over
//!   consecutive ASCII command letters.
//!
//! So header/trailer framing, the nine checksum candidates, the payload-length table,
//! trailer-scan framing, and the capture oracle all describe a protocol this link does
//! not speak — and **the framing hazard documented below cannot occur**, because a UDP
//! datagram carries its own length and checksum. The numeric [`opcode::CommandId`]
//! constants are likewise suspect: the commands appear to be ASCII letters.
//!
//! **Still only strong inference** (graded, not proven): that the ASCII machinery is
//! reached *from the Ethernet RX path specifically*. That call path was not traced
//! instruction-by-instruction, and the image holds a second ASCII consumer — a USART1
//! read-DR/echo serial console on IRQ 37. What raises it above guesswork is that the
//! letter-dispatch routine which drives the motion GPIOs and TIM9/TIM10 is **not** called
//! by that console's handler; they are distinct consumers.
//!
//! ## Why the code below is deliberately left intact
//!
//! The replacement grammar — the exact command letters, the sign convention, and
//! steps-per-mm — is not yet known; it comes from one traffic capture
//! (`docs/CAPTURE-GUIDE.md`). Deleting a working, tested codec before its replacement
//! exists would leave the tree with neither. Nothing here is wired into a real transport,
//! so it drives nothing. Treat every item below as **historical** until the capture lands.
//!
//! See `docs/FIRMWARE-FINDINGS.md` for the graded evidence.
//!
//! ---
//!
//! Codec for the proprietary binary protocol (Guangzhou Lifei / 广州利飞) spoken by the
//! machine's STM32F407 controller over RS-232 at 115200 8-N-1.
//!
//! ```text
//! +------+------+---------+--------+-----------+----------+------+------+
//! | 0xAA | 0x55 | Command | Sub-ID | Payload   | Checksum | 0x0D | 0x0A |
//! +------+------+---------+--------+-----------+----------+------+------+
//! ```
//!
//! ## What this crate deliberately does not know
//!
//! Three things about this protocol are undocumented, and this crate's main design
//! decision is to **model them as unknowns rather than guess them**:
//!
//! | Unknown | How it is modelled | Resolved by |
//! |---|---|---|
//! | Checksum algorithm and span — the report literally says *"XOR/SUM"* | [`checksum::ChecksumStrategy::ALL_CANDIDATES`], nine candidates, no default | [`oracle::analyse`] |
//! | Payload length per command | [`decode::PayloadLengthTable`], which starts empty | [`oracle::analyse`] |
//! | Axis encoding in the sub-ID byte | [`opcode::AxisSubId`], three candidates, no default | [`oracle::identify_axis_encoding`] |
//!
//! There is no `MoveAxisPayload` struct and no `Default` checksum, because writing
//! either would require picking an answer nobody has. A capture of live traffic settles
//! all three in seconds; see `docs/CAPTURE-GUIDE.md`.
//!
//! ## ⚠ The framing hazard
//!
//! The protocol carries **no length field** and **does not escape its trailer**, so
//! payload bytes can contain `0D 0A`. A reader without a payload-length table must scan
//! for the trailer, and when a payload contains that sequence the frame is cut in the
//! wrong place — leaving a one-byte checksum as the only guard, which a wrongly-split
//! frame passes by chance roughly once in 256.
//!
//! On this machine that matters more than usual: a misparsed `CMD_MOVE_AXIS` commands a
//! real gantry, and **nothing automatic stops it** — the E-stop works but needs a person
//! (see `smt_contract::safety_state` and `docs/SAFETY-RESIDUALS.md`). The codec therefore
//! makes the distinction unavoidable in the type system:
//! [`decode::FramingMode::LengthTable`] is unambiguous and yields
//! [`decode::FrameConfidence::LengthKnown`]; [`decode::FramingMode::TrailerScan`] is the
//! bootstrap mode and yields [`decode::FrameConfidence::TrailerScanned`], whose
//! [`decode::FrameConfidence::is_authoritative`] is `false`. Nothing that drives the
//! machine may act on a non-authoritative frame.
//!
//! ## Why this crate has no dependencies
//!
//! The same codec has to run in the STM32F407 firmware, so it is `no_std` and its core
//! allocates nothing — [`frame::Frame`] borrows its payload and encodes into a
//! caller-supplied buffer. It does **not** depend on `smt-contract`, which uses `String`
//! and `BTreeMap` and is therefore not `no_std`; mapping protocol values onto contract
//! domain types is the host-side transport layer's job. The analysis tools in
//! [`oracle`] are host-only, behind the default `std` feature; firmware builds with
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

#[cfg(feature = "std")]
pub mod oracle;
