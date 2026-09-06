//! Streaming, resynchronising decoder.
//!
//! A real UART hands you a byte stream, not frames: reads split frames in half, line
//! noise inserts garbage, and the MCU may already have been mid-frame when the host
//! opened the port. A decoder that assumes its input starts on a frame boundary works
//! perfectly on a unit test and falls apart on the bench.
//!
//! This decoder therefore does three things a naive one does not: it **resynchronises**
//! by discarding bytes up to the next header rather than failing, it distinguishes
//! *"this is not a frame"* from *"I do not have all of it yet"*, and it reports how much
//! it consumed so the caller can advance its buffer exactly.
//!
//! # ⚠ Two framing modes, only one of which is safe to drive the machine with
//!
//! See [`crate::frame`] for the underlying hazard: the protocol has no length field and
//! does not escape its trailer, so payload bytes can contain `0D 0A`.
//!
//! - [`FramingMode::LengthTable`] — the payload length comes from the command, and the
//!   trailer is *verified* at the position it must occupy. Unambiguous. Every frame it
//!   emits carries [`FrameConfidence::LengthKnown`].
//! - [`FramingMode::TrailerScan`] — no table available, so the decoder searches for the
//!   trailer and lets the one-byte checksum arbitrate. This is the bootstrap mode for
//!   reading a first capture. Every frame it emits carries
//!   [`FrameConfidence::TrailerScanned`], and **that value must never be treated as
//!   authoritative for a motion command**: a wrongly-split frame validates by chance
//!   roughly once in 256, and this machine has no hardware E-stop to catch the result.

use crate::checksum::ChecksumStrategy;
use crate::frame::{Frame, HEADER, MAX_PAYLOAD, OVERHEAD, TRAILER};
use crate::opcode::{CommandId, SubId};

/// Payload length in bytes for each command, once a capture has established it.
///
/// Fixed-size and `Copy` so firmware can hold one in a `const` without allocating.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PayloadLengthTable {
    lengths: [Option<u8>; 256],
}

impl Default for PayloadLengthTable {
    fn default() -> Self {
        PayloadLengthTable::empty()
    }
}

impl PayloadLengthTable {
    /// A table that knows nothing. This is the honest starting point: no payload length
    /// in this protocol is documented anywhere.
    #[must_use]
    pub const fn empty() -> Self {
        PayloadLengthTable { lengths: [None; 256] }
    }

    /// Record the payload length for one command.
    // The index is a `u8` into a 256-element array, so it is in bounds by construction.
    // `slice::get` is not available in a const fn, so the bound is carried by the types
    // rather than by a runtime check.
    #[allow(clippy::indexing_slicing)]
    #[must_use]
    pub const fn with(mut self, command: CommandId, len: u8) -> Self {
        self.lengths[command.0 as usize] = Some(len);
        self
    }

    /// The payload length for `command`, if known.
    // In bounds by construction; see `with`.
    #[allow(clippy::indexing_slicing)]
    #[must_use]
    pub const fn get(&self, command: CommandId) -> Option<usize> {
        match self.lengths[command.0 as usize] {
            Some(n) => Some(n as usize),
            None => None,
        }
    }

    /// How many commands the table covers.
    #[must_use]
    pub fn known_count(&self) -> usize {
        self.lengths.iter().filter(|l| l.is_some()).count()
    }
}

/// How a decoded frame's boundaries were established.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FrameConfidence {
    /// The payload length came from a table and the trailer was verified in place.
    /// Unambiguous.
    LengthKnown,
    /// The trailer was found by scanning and the checksum was the only arbiter.
    ///
    /// # ⚠ Not authoritative for motion
    /// See the module docs. Acceptable for offline analysis of a capture; never for
    /// interpreting a live command that moves the machine.
    TrailerScanned,
}

impl FrameConfidence {
    /// Whether a frame at this confidence may be acted on to command the machine.
    ///
    /// # ⚠ Safety-relevant
    /// Returns `false` for [`FrameConfidence::TrailerScanned`]. Callers driving real
    /// hardware must check this; the type deliberately makes it awkward to ignore.
    #[must_use]
    pub const fn is_authoritative(self) -> bool {
        matches!(self, FrameConfidence::LengthKnown)
    }
}

/// How the decoder finds the end of a payload.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FramingMode<'t> {
    /// Take the length from the table. The correct mode for driving the machine.
    LengthTable(&'t PayloadLengthTable),
    /// Search for the trailer. Bootstrap only — see the module docs.
    TrailerScan,
}

/// Why bytes were thrown away.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DiscardReason {
    /// No header magic in the discarded run.
    NoHeader,
    /// The checksum did not match. In [`FramingMode::TrailerScan`] this also covers
    /// "every candidate trailer position failed".
    ChecksumMismatch {
        /// What the configured strategy computed.
        expected: u8,
        /// What the frame carried.
        found: u8,
    },
    /// A length table was in use but had no entry for this command, so the frame's
    /// extent is unknown. **Not** treated as a parse failure of the stream — the
    /// decoder resynchronises past the header and carries on.
    UnknownCommandLength(CommandId),
    /// The length table gave a length, but the trailer was not at the implied position.
    /// Either the table is wrong or this was not a frame.
    TrailerNotWhereExpected,
    /// No trailer within [`MAX_PAYLOAD`] of the header.
    NoTrailerInRange,
}

/// The result of one decode step.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DecodeOutcome<'a> {
    /// A frame was decoded. `consumed` bytes should be dropped from the front of the
    /// input; they include any bytes discarded before the header.
    Frame {
        /// The frame, borrowing the input.
        frame: Frame<'a>,
        /// Bytes consumed from the front of the input.
        consumed: usize,
        /// How its boundaries were established.
        confidence: FrameConfidence,
        /// Garbage skipped before the header, if any. Non-zero means the link produced
        /// bytes that were not part of any frame — worth counting toward link health.
        resynchronised_over: usize,
    },
    /// Bytes at the front of the input are not the start of a valid frame. Drop
    /// `bytes` and call again.
    Discarded {
        /// How many bytes to drop.
        bytes: usize,
        /// Why.
        reason: DiscardReason,
    },
    /// The input may yet contain a frame but is incomplete. Read more and call again
    /// with the same buffer plus the new bytes. Nothing should be dropped.
    NeedMoreData,
}

/// The decoder. Holds configuration only — it is a pure function of its input, with no
/// internal buffer, so the caller owns buffering and the decoder can be shared.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Decoder<'t> {
    /// The checksum convention in force. Until a capture settles it (see
    /// [`crate::checksum`]), this is a hypothesis.
    pub strategy: ChecksumStrategy,
    /// How payload extent is determined.
    pub mode: FramingMode<'t>,
}

impl<'t> Decoder<'t> {
    /// Build a decoder.
    #[must_use]
    pub const fn new(strategy: ChecksumStrategy, mode: FramingMode<'t>) -> Self {
        Decoder { strategy, mode }
    }

    /// Attempt to decode one frame from the front of `input`.
    #[must_use]
    pub fn decode_next<'a>(&self, input: &'a [u8]) -> DecodeOutcome<'a> {
        let Some(start) = find_header(input) else {
            // No header anywhere. Everything is garbage except a trailing lone 0xAA,
            // which may be the first half of a header split across two reads.
            let keep = usize::from(input.last() == Some(&HEADER[0]));
            let bytes = input.len() - keep;
            return if bytes == 0 {
                DecodeOutcome::NeedMoreData
            } else {
                DecodeOutcome::Discarded { bytes, reason: DiscardReason::NoHeader }
            };
        };

        if start > 0 {
            // Resynchronise first, in its own step, so the caller's link-health counters
            // see the garbage run as a distinct event.
            return DecodeOutcome::Discarded { bytes: start, reason: DiscardReason::NoHeader };
        }

        // `input` now begins with the header.
        // Every read below goes through `get`, so this decoder contains no indexing
        // that could unwind. It is linked into firmware, where a panic is a reset, and a
        // decoder is precisely the component that meets hostile input.
        let (Some(&cmd_byte), Some(&sub_byte)) = (input.get(2), input.get(3)) else {
            return DecodeOutcome::NeedMoreData;
        };
        if input.len() < OVERHEAD {
            return DecodeOutcome::NeedMoreData;
        }
        let command = CommandId(cmd_byte);
        let sub_id = SubId(sub_byte);

        match self.mode {
            FramingMode::LengthTable(table) => {
                let Some(len) = table.get(command) else {
                    return DecodeOutcome::Discarded {
                        bytes: HEADER.len(),
                        reason: DiscardReason::UnknownCommandLength(command),
                    };
                };
                if len > MAX_PAYLOAD {
                    return DecodeOutcome::Discarded {
                        bytes: HEADER.len(),
                        reason: DiscardReason::UnknownCommandLength(command),
                    };
                }
                let total = len + OVERHEAD;
                let (Some(payload), Some(&checksum), Some(trailer)) = (
                    input.get(4..4 + len),
                    input.get(4 + len),
                    input.get(total - TRAILER.len()..total),
                ) else {
                    return DecodeOutcome::NeedMoreData;
                };
                if trailer != TRAILER {
                    return DecodeOutcome::Discarded {
                        bytes: HEADER.len(),
                        reason: DiscardReason::TrailerNotWhereExpected,
                    };
                }
                let expected = self.strategy.compute(command.0, sub_id.0, payload);
                if expected != checksum {
                    return DecodeOutcome::Discarded {
                        bytes: HEADER.len(),
                        reason: DiscardReason::ChecksumMismatch { expected, found: checksum },
                    };
                }
                DecodeOutcome::Frame {
                    frame: Frame::new(command, sub_id, payload),
                    consumed: total,
                    confidence: FrameConfidence::LengthKnown,
                    resynchronised_over: 0,
                }
            }

            FramingMode::TrailerScan => self.scan_for_trailer(input, command, sub_id),
        }
    }

    /// Bootstrap framing: try every trailer position and let the checksum arbitrate.
    fn scan_for_trailer<'a>(
        &self,
        input: &'a [u8],
        command: CommandId,
        sub_id: SubId,
    ) -> DecodeOutcome<'a> {
        // The earliest possible trailer: header(2) + command + sub + empty payload +
        // checksum = index 5.
        const FIRST_TRAILER_INDEX: usize = 5;
        let last_possible = FIRST_TRAILER_INDEX + MAX_PAYLOAD;
        let limit = core::cmp::min(input.len().saturating_sub(TRAILER.len()), last_possible);

        let mut first_failure: Option<(u8, u8)> = None;
        let mut t = FIRST_TRAILER_INDEX;
        while t <= limit {
            let Some(here) = input.get(t..t + TRAILER.len()) else {
                break;
            };
            if here == TRAILER {
                let (Some(payload), Some(&checksum)) = (input.get(4..t - 1), input.get(t - 1))
                else {
                    break;
                };
                let expected = self.strategy.compute(command.0, sub_id.0, payload);
                if expected == checksum {
                    return DecodeOutcome::Frame {
                        frame: Frame::new(command, sub_id, payload),
                        consumed: t + TRAILER.len(),
                        confidence: FrameConfidence::TrailerScanned,
                        resynchronised_over: 0,
                    };
                }
                // Record the first near-miss for the diagnostic, then keep scanning: a
                // trailer sequence inside the payload looks exactly like this.
                if first_failure.is_none() {
                    first_failure = Some((expected, checksum));
                }
            }
            t += 1;
        }

        // Nothing matched. If the buffer could still grow into a longer frame, wait.
        if input.len() < last_possible + TRAILER.len() {
            return DecodeOutcome::NeedMoreData;
        }
        match first_failure {
            Some((expected, found)) => DecodeOutcome::Discarded {
                bytes: HEADER.len(),
                reason: DiscardReason::ChecksumMismatch { expected, found },
            },
            None => DecodeOutcome::Discarded {
                bytes: HEADER.len(),
                reason: DiscardReason::NoTrailerInRange,
            },
        }
    }
}

/// Index of the first header magic in `input`, if present.
fn find_header(input: &[u8]) -> Option<usize> {
    input.windows(HEADER.len()).position(|w| w == HEADER)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::checksum::{ChecksumAlgorithm, ChecksumSpan};

    fn strategy() -> ChecksumStrategy {
        ChecksumStrategy::new(ChecksumAlgorithm::Xor, ChecksumSpan::CommandThroughPayload)
    }

    fn encode(command: CommandId, sub: u8, payload: &[u8]) -> Vec<u8> {
        let frame = Frame::new(command, SubId(sub), payload);
        let mut buf = vec![0u8; frame.encoded_len()];
        frame.encode_into(&mut buf, strategy()).expect("encodes");
        buf
    }

    fn table() -> PayloadLengthTable {
        PayloadLengthTable::empty()
            .with(CommandId::MOVE_AXIS, 4)
            .with(CommandId::VALVE_CTRL, 1)
            .with(CommandId::GET_STATUS, 0)
    }

    #[test]
    fn a_clean_frame_round_trips_in_length_table_mode() {
        let t = table();
        let d = Decoder::new(strategy(), FramingMode::LengthTable(&t));
        let bytes = encode(CommandId::MOVE_AXIS, 0x01, &[1, 2, 3, 4]);
        match d.decode_next(&bytes) {
            DecodeOutcome::Frame { frame, consumed, confidence, resynchronised_over } => {
                assert_eq!(frame.command, CommandId::MOVE_AXIS);
                assert_eq!(frame.sub_id, SubId(0x01));
                assert_eq!(frame.payload, &[1, 2, 3, 4]);
                assert_eq!(consumed, bytes.len());
                assert_eq!(confidence, FrameConfidence::LengthKnown);
                assert!(confidence.is_authoritative());
                assert_eq!(resynchronised_over, 0);
            }
            other => panic!("expected a frame, got {other:?}"),
        }
    }

    #[test]
    fn a_trailer_scanned_frame_is_never_authoritative() {
        let d = Decoder::new(strategy(), FramingMode::TrailerScan);
        let bytes = encode(CommandId::MOVE_AXIS, 0x01, &[1, 2, 3, 4]);
        match d.decode_next(&bytes) {
            DecodeOutcome::Frame { confidence, .. } => {
                assert_eq!(confidence, FrameConfidence::TrailerScanned);
                assert!(
                    !confidence.is_authoritative(),
                    "a scanned frame must never be authoritative for motion"
                );
            }
            other => panic!("expected a frame, got {other:?}"),
        }
    }

    #[test]
    fn leading_garbage_is_resynchronised_over_not_fatal() {
        let t = table();
        let d = Decoder::new(strategy(), FramingMode::LengthTable(&t));
        let mut stream = vec![0x00, 0xFF, 0x12, 0xAA, 0x13];
        let junk = stream.len();
        stream.extend_from_slice(&encode(CommandId::VALVE_CTRL, 0x01, &[0x01]));

        // First step: drop the garbage.
        match d.decode_next(&stream) {
            DecodeOutcome::Discarded { bytes, reason } => {
                assert_eq!(bytes, junk);
                assert_eq!(reason, DiscardReason::NoHeader);
            }
            other => panic!("expected a discard, got {other:?}"),
        }
        // Second step: the frame.
        match d.decode_next(&stream[junk..]) {
            DecodeOutcome::Frame { frame, .. } => assert_eq!(frame.command, CommandId::VALVE_CTRL),
            other => panic!("expected a frame, got {other:?}"),
        }
    }

    #[test]
    fn a_split_read_asks_for_more_rather_than_failing() {
        let t = table();
        let d = Decoder::new(strategy(), FramingMode::LengthTable(&t));
        let bytes = encode(CommandId::MOVE_AXIS, 0x01, &[1, 2, 3, 4]);
        for cut in 1..bytes.len() {
            assert_eq!(
                d.decode_next(&bytes[..cut]),
                DecodeOutcome::NeedMoreData,
                "a frame cut at {cut} must be NeedMoreData, not a failure"
            );
        }
    }

    #[test]
    fn a_lone_trailing_header_byte_is_kept_for_the_next_read() {
        let d = Decoder::new(strategy(), FramingMode::TrailerScan);
        // 0xAA might be the first half of a header split across two reads.
        match d.decode_next(&[0x11, 0x22, 0xAA]) {
            DecodeOutcome::Discarded { bytes, .. } => assert_eq!(bytes, 2, "the 0xAA is kept"),
            other => panic!("expected a discard of 2, got {other:?}"),
        }
        assert_eq!(d.decode_next(&[0xAA]), DecodeOutcome::NeedMoreData);
    }

    #[test]
    fn a_corrupt_checksum_is_reported_with_both_values() {
        let t = table();
        let d = Decoder::new(strategy(), FramingMode::LengthTable(&t));
        let mut bytes = encode(CommandId::VALVE_CTRL, 0x01, &[0x01]);
        let good = bytes[5];
        bytes[5] ^= 0xFF;
        match d.decode_next(&bytes) {
            DecodeOutcome::Discarded {
                bytes: n,
                reason: DiscardReason::ChecksumMismatch { expected, found },
            } => {
                assert_eq!(n, 2, "resync past the header, not past the whole frame");
                assert_eq!(expected, good);
                assert_eq!(found, good ^ 0xFF);
            }
            other => panic!("expected a checksum mismatch, got {other:?}"),
        }
    }

    #[test]
    fn an_unknown_command_resynchronises_instead_of_stalling() {
        let t = table();
        let d = Decoder::new(strategy(), FramingMode::LengthTable(&t));
        // 0x77 is not in the table. The stream is not corrupt, we simply cannot tell
        // where this frame ends — so skip the header and look for the next one.
        let bytes = encode(CommandId(0x77), 0x00, &[1, 2]);
        assert_eq!(
            d.decode_next(&bytes),
            DecodeOutcome::Discarded {
                bytes: 2,
                reason: DiscardReason::UnknownCommandLength(CommandId(0x77)),
            }
        );
    }

    #[test]
    fn a_wrong_length_table_entry_is_caught_by_the_trailer_check() {
        // The table claims MOVE_AXIS has 4 payload bytes; this frame has 6. Without the
        // trailer check the decoder would hand on a frame with a payload byte as its
        // checksum.
        let t = table();
        let d = Decoder::new(strategy(), FramingMode::LengthTable(&t));
        let bytes = encode(CommandId::MOVE_AXIS, 0x01, &[1, 2, 3, 4, 5, 6]);
        match d.decode_next(&bytes) {
            DecodeOutcome::Discarded { reason, .. } => assert!(matches!(
                reason,
                DiscardReason::TrailerNotWhereExpected | DiscardReason::ChecksumMismatch { .. }
            )),
            other => panic!("a wrong table entry must not yield a frame: {other:?}"),
        }
    }

    #[test]
    fn trailer_scan_walks_past_a_trailer_sequence_inside_the_payload() {
        // This is the framing hazard from frame.rs, exercised end to end. The payload
        // contains 0D 0A, so the first candidate trailer position is wrong; only the
        // checksum saves the decode.
        let payload = [0x01, 0x0D, 0x0A, 0x02];
        let bytes = encode(CommandId::MOVE_AXIS, 0x01, &payload);
        let d = Decoder::new(strategy(), FramingMode::TrailerScan);
        match d.decode_next(&bytes) {
            DecodeOutcome::Frame { frame, consumed, .. } => {
                assert_eq!(frame.payload, &payload, "the scan must not cut at the inner 0D 0A");
                assert_eq!(consumed, bytes.len());
            }
            other => panic!("expected the scan to recover, got {other:?}"),
        }

        // And with a length table the hazard does not arise at all.
        let t = table();
        let safe = Decoder::new(strategy(), FramingMode::LengthTable(&t));
        match safe.decode_next(&bytes) {
            DecodeOutcome::Frame { frame, confidence, .. } => {
                assert_eq!(frame.payload, &payload);
                assert!(confidence.is_authoritative());
            }
            other => panic!("expected an authoritative frame, got {other:?}"),
        }
    }

    #[test]
    fn back_to_back_frames_decode_one_at_a_time() {
        let t = table();
        let d = Decoder::new(strategy(), FramingMode::LengthTable(&t));
        let mut stream = encode(CommandId::VALVE_CTRL, 0x01, &[0x01]);
        stream.extend_from_slice(&encode(CommandId::GET_STATUS, 0x00, &[]));
        stream.extend_from_slice(&encode(CommandId::MOVE_AXIS, 0x02, &[9, 8, 7, 6]));

        let mut seen = Vec::new();
        let mut offset = 0;
        while offset < stream.len() {
            match d.decode_next(&stream[offset..]) {
                DecodeOutcome::Frame { frame, consumed, .. } => {
                    seen.push(frame.command);
                    offset += consumed;
                }
                DecodeOutcome::Discarded { bytes, reason } => {
                    panic!("unexpected discard of {bytes} ({reason:?})")
                }
                DecodeOutcome::NeedMoreData => break,
            }
        }
        assert_eq!(seen, vec![CommandId::VALVE_CTRL, CommandId::GET_STATUS, CommandId::MOVE_AXIS]);
        assert_eq!(offset, stream.len());
    }

    #[test]
    fn an_empty_input_needs_more_data() {
        let d = Decoder::new(strategy(), FramingMode::TrailerScan);
        assert_eq!(d.decode_next(&[]), DecodeOutcome::NeedMoreData);
    }

    #[test]
    fn the_length_table_starts_empty_because_nothing_is_documented() {
        let t = PayloadLengthTable::empty();
        assert_eq!(t.known_count(), 0);
        for c in CommandId::DOCUMENTED {
            assert_eq!(t.get(c), None, "no payload length in this protocol is documented");
        }
    }
}
