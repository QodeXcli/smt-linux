//! The frame envelope, and the framing hazard it contains.
//!
//! ```text
//! +------+------+---------+--------+-----------+----------+------+------+
//! | 0xAA | 0x55 | Command | Sub-ID | Payload   | Checksum | 0x0D | 0x0A |
//! +------+------+---------+--------+-----------+----------+------+------+
//!   header magic     1B       1B      N bytes       1B       trailer
//! ```
//!
//! # ⚠ There is no length field, and the trailer is not escaped
//!
//! This is the most important property of the protocol and the legacy report does not
//! remark on it at all. The frame carries no payload-length byte, so a reader that does
//! not already know how long the payload is has only one way to find the end: scan for
//! the trailer `0D 0A`.
//!
//! **Payload bytes can contain `0D 0A`.** They are raw binary — positions, step counts,
//! ADC readings. A Z coordinate, a timer reload value, or a two-byte field that happens
//! to hold 3338 will contain that sequence. When it does, a trailer-scanning reader cuts
//! the frame short, treats a payload byte as the checksum, and hands on a frame that is
//! the wrong length with the wrong contents.
//!
//! The checksum is the only thing standing between that and a mis-executed command, and
//! it is one byte: roughly a 1-in-256 chance that a wrongly-split frame validates
//! anyway. On a `CMD_MOVE_AXIS` — see [`crate::opcode::CommandId::is_motion_capable`] —
//! that is a wrong movement on a machine with no hardware E-stop.
//!
//! ## What follows from that
//!
//! Almost certainly **the payload length is fixed per command** and the legacy firmware
//! knows it from a table, which is why the protocol gets away with this. That table is
//! not in the report, and recovering it is one of the things a capture buys.
//!
//! So this crate offers two decode modes ([`crate::decode::FramingMode`]):
//!
//! - **`LengthTable`** — the correct mode. Payload length comes from the command, the
//!   trailer is verified rather than searched for, and the hazard disappears entirely.
//! - **`TrailerScan`** — the bootstrap mode, for reading the very first capture before a
//!   length table exists. It is ambiguous by construction, it says so in every result it
//!   returns, and it must never be used to drive the machine.

use crate::checksum::ChecksumStrategy;
use crate::opcode::{CommandId, SubId};

/// The two header magic bytes that open every frame.
pub const HEADER: [u8; 2] = [0xAA, 0x55];

/// The two trailer magic bytes that close every frame.
pub const TRAILER: [u8; 2] = [0x0D, 0x0A];

/// Bytes a frame costs beyond its payload: 2 header + command + sub-ID + checksum +
/// 2 trailer.
pub const OVERHEAD: usize = 7;

/// The largest payload this codec will encode or decode.
///
/// **Provisional.** The protocol has no length field, so it declares no maximum. This
/// bound exists so that a decoder scanning corrupt data cannot be walked off into an
/// unbounded search, and so firmware can size a static buffer. 255 is chosen because a
/// protocol of this shape almost always has single-byte-expressible payloads; a capture
/// showing anything longer should raise this deliberately, not by accident.
pub const MAX_PAYLOAD: usize = 255;

/// A frame, borrowing its payload.
///
/// Borrowed rather than owned so that the decoder allocates nothing and firmware can use
/// the same type against a DMA buffer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Frame<'a> {
    /// The command byte.
    pub command: CommandId,
    /// The sub-ID byte. Its meaning depends on `command`.
    pub sub_id: SubId,
    /// The payload bytes, exactly as they appear on the wire. Never re-interpreted by
    /// this crate — see [`crate::opcode`] for why there are no payload structs.
    pub payload: &'a [u8],
}

/// Why a frame could not be encoded.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EncodeError {
    /// The output buffer is too small.
    BufferTooSmall {
        /// Bytes required.
        needed: usize,
        /// Bytes available.
        got: usize,
    },
    /// The payload exceeds [`MAX_PAYLOAD`].
    PayloadTooLong {
        /// The offending length.
        len: usize,
    },
}

impl<'a> Frame<'a> {
    /// Build a frame.
    #[must_use]
    pub const fn new(command: CommandId, sub_id: SubId, payload: &'a [u8]) -> Self {
        Frame { command, sub_id, payload }
    }

    /// Total encoded size in bytes.
    #[must_use]
    pub const fn encoded_len(&self) -> usize {
        self.payload.len() + OVERHEAD
    }

    /// Whether this frame's payload contains the trailer sequence.
    ///
    /// # ⚠ Framing hazard
    /// A `true` here means a [`crate::decode::FramingMode::TrailerScan`] reader will cut
    /// this frame in the wrong place. It is not an encoding error — the legacy machine
    /// certainly emits such frames and this codec must be able to reproduce its traffic
    /// faithfully — but any pipeline that does not have a payload-length table needs to
    /// know. See the module documentation.
    #[must_use]
    pub fn payload_contains_trailer(&self) -> bool {
        self.payload.windows(2).any(|w| w == TRAILER)
    }

    /// Encode into `out`, returning the number of bytes written.
    ///
    /// The frame is written faithfully even when [`Frame::payload_contains_trailer`] is
    /// true; refusing would make it impossible to reproduce legacy traffic, and silently
    /// escaping would produce bytes the real firmware does not understand.
    ///
    /// # Errors
    /// [`EncodeError::PayloadTooLong`] or [`EncodeError::BufferTooSmall`].
    pub fn encode_into(
        &self,
        out: &mut [u8],
        strategy: ChecksumStrategy,
    ) -> Result<usize, EncodeError> {
        if self.payload.len() > MAX_PAYLOAD {
            return Err(EncodeError::PayloadTooLong { len: self.payload.len() });
        }
        let needed = self.encoded_len();
        let out_len = out.len();
        if out_len < needed {
            return Err(EncodeError::BufferTooSmall { needed, got: out_len });
        }

        let checksum = strategy.compute(self.command.0, self.sub_id.0, self.payload);

        // Written through a bounds-checked cursor rather than by direct indexing. The
        // length check above already guarantees the buffer is big enough, but this code
        // is linked into firmware where a panic is a reset, so "provably cannot panic"
        // is worth more than "I checked first".
        let mut w = Cursor { buf: out, pos: 0 };
        let wrote = (|| {
            w.put_slice(&HEADER)?;
            w.put(self.command.0)?;
            w.put(self.sub_id.0)?;
            w.put_slice(self.payload)?;
            w.put(checksum)?;
            w.put_slice(&TRAILER)?;
            Some(w.pos)
        })();

        wrote.ok_or(EncodeError::BufferTooSmall { needed, got: out_len })
    }
}

/// A bounds-checked sequential writer. Returns `None` rather than panicking when the
/// buffer runs out, so [`Frame::encode_into`] contains no indexing operation that could
/// unwind in firmware.
struct Cursor<'a> {
    buf: &'a mut [u8],
    pos: usize,
}

impl Cursor<'_> {
    fn put(&mut self, byte: u8) -> Option<()> {
        *self.buf.get_mut(self.pos)? = byte;
        self.pos += 1;
        Some(())
    }

    fn put_slice(&mut self, bytes: &[u8]) -> Option<()> {
        let end = self.pos.checked_add(bytes.len())?;
        self.buf.get_mut(self.pos..end)?.copy_from_slice(bytes);
        self.pos = end;
        Some(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::checksum::{ChecksumAlgorithm, ChecksumSpan};

    fn strategy() -> ChecksumStrategy {
        ChecksumStrategy::new(ChecksumAlgorithm::Xor, ChecksumSpan::CommandThroughPayload)
    }

    #[test]
    fn a_frame_encodes_to_the_documented_layout() {
        let frame = Frame::new(CommandId::VALVE_CTRL, SubId(0x01), &[0xFF]);
        let mut buf = [0u8; 16];
        let n = frame.encode_into(&mut buf, strategy()).expect("encodes");
        assert_eq!(n, 8);
        assert_eq!(&buf[..2], &HEADER);
        assert_eq!(buf[2], 0x30);
        assert_eq!(buf[3], 0x01);
        assert_eq!(buf[4], 0xFF);
        assert_eq!(buf[5], 0x30 ^ 0x01 ^ 0xFF);
        assert_eq!(&buf[6..8], &TRAILER);
    }

    #[test]
    fn an_empty_payload_is_legal() {
        let frame = Frame::new(CommandId::GET_STATUS, SubId(0x00), &[]);
        assert_eq!(frame.encoded_len(), OVERHEAD);
        let mut buf = [0u8; OVERHEAD];
        assert_eq!(frame.encode_into(&mut buf, strategy()), Ok(OVERHEAD));
    }

    #[test]
    fn a_buffer_one_byte_short_is_refused_rather_than_truncated() {
        let frame = Frame::new(CommandId::MOVE_AXIS, SubId(0x01), &[1, 2, 3, 4]);
        let mut buf = [0u8; 10];
        assert_eq!(
            frame.encode_into(&mut buf, strategy()),
            Err(EncodeError::BufferTooSmall { needed: 11, got: 10 })
        );
    }

    #[test]
    fn an_oversized_payload_is_refused() {
        let payload = [0u8; MAX_PAYLOAD + 1];
        let frame = Frame::new(CommandId::MOVE_AXIS, SubId(0x01), &payload);
        let mut buf = [0u8; MAX_PAYLOAD + 16];
        assert_eq!(
            frame.encode_into(&mut buf, strategy()),
            Err(EncodeError::PayloadTooLong { len: MAX_PAYLOAD + 1 })
        );
    }

    #[test]
    fn the_framing_hazard_is_detectable_and_still_encodes() {
        // A payload holding the trailer sequence. The legacy machine certainly emits
        // these, so encoding must succeed — but the hazard must be visible.
        let frame = Frame::new(CommandId::MOVE_AXIS, SubId(0x02), &[0x00, 0x0D, 0x0A, 0x01]);
        assert!(frame.payload_contains_trailer());
        let mut buf = [0u8; 16];
        assert!(frame.encode_into(&mut buf, strategy()).is_ok());

        let safe = Frame::new(CommandId::MOVE_AXIS, SubId(0x02), &[0x00, 0x0A, 0x0D, 0x01]);
        assert!(!safe.payload_contains_trailer(), "0A 0D is not the trailer; 0D 0A is");
    }

    #[test]
    fn overhead_matches_the_layout() {
        // 2 header + 1 command + 1 sub-id + 1 checksum + 2 trailer.
        assert_eq!(OVERHEAD, HEADER.len() + 1 + 1 + 1 + TRAILER.len());
    }
}
