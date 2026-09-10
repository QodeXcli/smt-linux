//! The serial link engine: drive the codec over a transport, measure health, produce a
//! [`LinkProof`].
//!
//! # ⚠ Safety-relevant module — every stop here is software-mediated
//!
//! Every command the host sends — including a stop — leaves through this link, so a link
//! that has silently died is a stop that will not happen. This engine therefore never
//! treats a failed write as success, and its [`SerialLink::proof`] reports "no valid
//! frame for too long" honestly so the runtime contract can invalidate and the
//! supervisor can react. It cannot, however, *make* a stop happen if the wire is cut —
//! nothing in software can. Only the machine's E-stop can
//! (`smt_contract::safety_state`), and only when a person presses it.
//!
//! # The protocol has no wire sequence number — a real mismatch, handled honestly
//!
//! `smt_contract::runtime_contract::LinkProof` carries `last_rx_sequence` /
//! `last_tx_sequence` and a `frame_sequence_gap_count`. Those fields are an inheritance
//! from the EtherCAT baseline, which had a hardware working counter. **The documented
//! legacy frame has no sequence field at all** (`0xAA55 | cmd | sub | payload | cksum |
//! 0x0D0A`). So this engine cannot detect drops or reordering from a wire counter,
//! because there isn't one.
//!
//! What it does instead, and what those proof fields therefore mean here:
//!
//! - `last_tx_sequence` / `last_rx_sequence` are **host counters** — how many frames
//!   this host has sent and accepted. Monotonic, useful for liveness, but not a wire
//!   value.
//! - `frame_sequence_gap_count` counts **unanswered requests**: a request that expected
//!   a reply and did not get one within the timeout. On a strict request/response link
//!   that is the closest real analogue of a "gap".
//! - Round-trip latency pairs each request with the next valid frame (the half-duplex
//!   assumption). If a capture reveals an undocumented sequence byte, this correlation
//!   should switch to it; until then, this is the honest model. It is flagged as an open
//!   item, not hidden behind a field that pretends to a guarantee it cannot give.

use crate::clock::MonotonicClock;
use crate::transport::{ByteTransport, TransportError};
use smt_contract::runtime_contract::{LinkProof, LinkTransport};
use smt_contract::time::{DurationNs, FrameSequence, TimePoint};
use smt_protocol::checksum::ChecksumStrategy;
use smt_protocol::decode::{
    DecodeOutcome, Decoder, DiscardReason, FrameConfidence, FramingMode, PayloadLengthTable,
};
use smt_protocol::frame::{EncodeError, Frame, MAX_PAYLOAD, OVERHEAD};
use smt_protocol::opcode::{CommandId, SubId};

/// Why sending failed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LinkError {
    /// The frame would not encode (payload too long).
    Encode(EncodeError),
    /// The transport accepted fewer bytes than the frame needed. On this machine a
    /// short write of a stop command is a stop that did not fully leave — a fault, never
    /// something to paper over.
    ShortWrite {
        /// Bytes the frame needed.
        needed: usize,
        /// Bytes the transport took.
        wrote: usize,
    },
    /// The transport errored or is disconnected.
    Transport(TransportError),
}

/// A frame the link decoded, with the confidence it was framed at.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReceivedFrame {
    /// Command byte.
    pub command: CommandId,
    /// Sub-ID byte.
    pub sub_id: SubId,
    /// Payload, copied out of the read buffer.
    pub payload: Vec<u8>,
    /// How its boundaries were established.
    ///
    /// # ⚠ Motion gate
    /// A frame with a non-authoritative confidence
    /// ([`FrameConfidence::TrailerScanned`]) must never be acted on to command or
    /// confirm motion — the bootstrap framing can mis-split a payload containing the
    /// trailer bytes. See `smt_protocol::decode`.
    pub confidence: FrameConfidence,
}

impl ReceivedFrame {
    /// Whether this frame may drive a motion decision.
    #[must_use]
    pub fn is_authoritative(&self) -> bool {
        self.confidence.is_authoritative()
    }
}

/// The outcome of one [`SerialLink::poll`].
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct PollResult {
    /// Frames decoded this poll, in arrival order.
    pub frames: Vec<ReceivedFrame>,
    /// Bytes discarded as not-a-frame this poll (corruption or resync).
    pub discarded_bytes: usize,
    /// Whether a request timed out during this poll (folded into the gap count too).
    pub request_timed_out: bool,
}

/// Configuration for a link.
#[derive(Debug, Clone)]
pub struct LinkConfig {
    /// The checksum convention. For the new firmware this is
    /// `ChecksumStrategy::NEW_PROTOCOL`, and it must match what the firmware was built
    /// with — a wrong one makes every frame fail its checksum, loudly, which is the
    /// intended failure.
    pub checksum: ChecksumStrategy,
    /// Payload lengths per command. Empty means the length table is unknown, so the
    /// decoder falls back to trailer-scan (non-authoritative) framing.
    pub lengths: PayloadLengthTable,
    /// Negotiated baud rate, recorded in the proof.
    pub baud_rate: u32,
    /// How long a request may wait for its reply before it counts as a timeout/gap.
    pub request_timeout: DurationNs,
    /// Cap on the receive buffer, so a stream of garbage cannot grow it without bound.
    pub max_rx_buffer: usize,
}

impl LinkConfig {
    /// A provisional configuration: the given checksum hypothesis, no length table yet
    /// (trailer-scan framing), 115200 baud, a 200 ms request timeout.
    #[must_use]
    pub fn provisional(checksum: ChecksumStrategy) -> Self {
        LinkConfig {
            checksum,
            lengths: PayloadLengthTable::empty(),
            baud_rate: 115_200,
            request_timeout: DurationNs::from_millis(200),
            max_rx_buffer: 4096,
        }
    }

    /// Whether the framing is authoritative: a payload-length table is present, so the
    /// decoder verifies the trailer in place rather than scanning for it.
    #[must_use]
    pub fn framing_is_authoritative(&self) -> bool {
        self.lengths.known_count() > 0
    }
}

/// The serial link.
///
/// Generic over the transport and clock so the whole engine runs against a mock in
/// tests and a real RS-232 port in production without a line of logic changing.
#[derive(Debug)]
pub struct SerialLink<T, C> {
    transport: T,
    clock: C,
    config: LinkConfig,
    rx_buf: Vec<u8>,
    tx_seq: FrameSequence,
    rx_seq: FrameSequence,
    last_valid_rx_at: Option<TimePoint>,
    outstanding_request_at: Option<TimePoint>,
    last_round_trip: Option<DurationNs>,
    corrupt_count: u64,
    gap_count: u64,
}

impl<T: ByteTransport, C: MonotonicClock> SerialLink<T, C> {
    /// Build a link over a transport and clock.
    #[must_use]
    pub fn new(transport: T, clock: C, config: LinkConfig) -> Self {
        SerialLink {
            transport,
            clock,
            config,
            rx_buf: Vec::new(),
            tx_seq: FrameSequence(0),
            rx_seq: FrameSequence(0),
            last_valid_rx_at: None,
            outstanding_request_at: None,
            last_round_trip: None,
            corrupt_count: 0,
            gap_count: 0,
        }
    }

    /// Send a frame.
    ///
    /// `expects_response` marks a request whose reply the link should time and, if it
    /// never comes, count as a gap. Fire-and-forget commands pass `false`.
    ///
    /// # ⚠ Safety-relevant path
    /// A short write is returned as [`LinkError::ShortWrite`], never retried silently:
    /// a partially-transmitted stop is a fault the supervisor must see. On success the
    /// bytes are on the wire, not merely queued (the transport's `write` contract).
    ///
    /// # Errors
    /// [`LinkError`] on an encode failure, a short write, or a transport error.
    pub fn send(
        &mut self,
        command: CommandId,
        sub_id: SubId,
        payload: &[u8],
        expects_response: bool,
    ) -> Result<(), LinkError> {
        let frame = Frame::new(command, sub_id, payload);
        let mut buf = [0u8; MAX_PAYLOAD + OVERHEAD];
        let n = frame.encode_into(&mut buf, self.config.checksum).map_err(LinkError::Encode)?;

        let mut written = 0;
        while written < n {
            match self.transport.write(buf.get(written..n).unwrap_or(&[])) {
                Ok(0) => {
                    return Err(LinkError::ShortWrite { needed: n, wrote: written });
                }
                Ok(k) => written += k,
                Err(e) => return Err(LinkError::Transport(e)),
            }
        }

        self.tx_seq = FrameSequence(self.tx_seq.0.wrapping_add(1));
        if expects_response {
            self.outstanding_request_at = Some(self.clock.now());
        }
        Ok(())
    }

    /// Read whatever bytes are available, decode frames, and update health.
    ///
    /// Does not block: if nothing has arrived, returns an empty result. Call it on every
    /// supervisory cycle.
    ///
    /// # Errors
    /// [`TransportError`] only if the transport itself errors; decode failures are not
    /// errors, they are counted (corrupt bytes) and reported.
    pub fn poll(&mut self) -> Result<PollResult, TransportError> {
        let now = self.clock.now();

        // 1. Drain available bytes into the receive buffer, capped.
        let mut scratch = [0u8; 512];
        loop {
            let space = self.config.max_rx_buffer.saturating_sub(self.rx_buf.len());
            if space == 0 {
                break;
            }
            let want = scratch.len().min(space);
            let n = self.transport.read(scratch.get_mut(..want).unwrap_or(&mut []))?;
            if n == 0 {
                break;
            }
            self.rx_buf.extend_from_slice(scratch.get(..n).unwrap_or(&[]));
        }

        // 2. Decode as many frames as the buffer holds.
        let mut result = PollResult::default();
        let mode = if self.config.lengths.known_count() > 0 {
            FramingMode::LengthTable(&self.config.lengths)
        } else {
            FramingMode::TrailerScan
        };
        let decoder = Decoder::new(self.config.checksum, mode);

        let mut consumed = 0usize;
        loop {
            let remaining = self.rx_buf.get(consumed..).unwrap_or(&[]);
            match decoder.decode_next(remaining) {
                DecodeOutcome::Frame { frame, consumed: n, confidence, resynchronised_over } => {
                    result.discarded_bytes += resynchronised_over;
                    result.frames.push(ReceivedFrame {
                        command: frame.command,
                        sub_id: frame.sub_id,
                        payload: frame.payload.to_vec(),
                        confidence,
                    });
                    self.rx_seq = FrameSequence(self.rx_seq.0.wrapping_add(1));
                    self.last_valid_rx_at = Some(now);
                    // A valid frame answers an outstanding request: measure the round trip.
                    if let Some(sent_at) = self.outstanding_request_at.take() {
                        self.last_round_trip = Some(now.duration_since(sent_at));
                    }
                    consumed += n;
                }
                DecodeOutcome::Discarded { bytes, reason } => {
                    if matches!(reason, DiscardReason::ChecksumMismatch { .. }) {
                        self.corrupt_count += 1;
                    }
                    result.discarded_bytes += bytes;
                    consumed += bytes;
                }
                DecodeOutcome::NeedMoreData => break,
            }
        }
        // Drop what we consumed; keep the tail for next time.
        if consumed > 0 {
            self.rx_buf.drain(..consumed.min(self.rx_buf.len()));
        }

        // 3. Time out an outstanding request that never got its reply.
        if let Some(sent_at) = self.outstanding_request_at {
            if now.duration_since(sent_at) > self.config.request_timeout {
                self.outstanding_request_at = None;
                self.gap_count += 1;
                result.request_timed_out = true;
            }
        }

        Ok(result)
    }

    /// The per-cycle proof object for the runtime contract.
    ///
    /// See the module docs for how the sequence and gap fields are defined on a protocol
    /// that has no wire sequence number.
    #[must_use]
    pub fn proof(&self) -> LinkProof {
        let now = self.clock.now();
        let time_since_last_valid_frame = match self.last_valid_rx_at {
            // Never received a frame: report a very large gap so the runtime contract
            // treats the link as not-yet-up (Invalid), which is the truth.
            None => DurationNs(u64::MAX),
            Some(at) => now.duration_since(at),
        };
        LinkProof {
            last_rx_sequence: self.rx_seq,
            last_tx_sequence: self.tx_seq,
            time_since_last_valid_frame,
            // Zero until the first request/response completes. Until then
            // `time_since_last_valid_frame` (above) is what marks the link not-ready, so
            // an unmeasured round trip does not masquerade as a fast one that passes.
            measured_round_trip: self.last_round_trip.unwrap_or(DurationNs::ZERO),
            frame_corrupt_count: self.corrupt_count,
            frame_sequence_gap_count: self.gap_count,
            transport: LinkTransport::Serial { baud: self.config.baud_rate },
        }
    }

    /// Whether a round trip has actually been measured yet.
    #[must_use]
    pub fn has_measured_round_trip(&self) -> bool {
        self.last_round_trip.is_some()
    }

    /// Borrow the transport (for tests to inspect what was written / inject replies).
    #[must_use]
    pub fn transport_mut(&mut self) -> &mut T {
        &mut self.transport
    }

    /// The configuration in force.
    #[must_use]
    pub fn config(&self) -> &LinkConfig {
        &self.config
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::clock::ManualClock;
    use crate::transport::{LoopbackTransport, ScriptedTransport};
    use smt_protocol::checksum::{ChecksumAlgorithm, ChecksumSpan};
    use smt_protocol::decode::PayloadLengthTable;

    fn strategy() -> ChecksumStrategy {
        ChecksumStrategy::new(ChecksumAlgorithm::Xor, ChecksumSpan::CommandThroughPayload)
    }

    fn table() -> PayloadLengthTable {
        PayloadLengthTable::empty().with(CommandId::GET_STATUS, 2).with(CommandId::MOVE_AXIS, 4)
    }

    fn encode(command: CommandId, sub: u8, payload: &[u8]) -> Vec<u8> {
        let f = Frame::new(command, SubId(sub), payload);
        let mut buf = vec![0u8; f.encoded_len()];
        f.encode_into(&mut buf, strategy()).expect("encodes");
        buf
    }

    #[test]
    fn a_frame_sent_over_loopback_decodes_back() {
        let mut cfg = LinkConfig::provisional(strategy());
        cfg.lengths = table();
        let mut link = SerialLink::new(LoopbackTransport::new(), ManualClock::new(), cfg);

        link.send(CommandId::MOVE_AXIS, SubId(0x01), &[1, 2, 3, 4], false).expect("sends");
        let out = link.poll().expect("polls");
        assert_eq!(out.frames.len(), 1);
        let f = &out.frames[0];
        assert_eq!(f.command, CommandId::MOVE_AXIS);
        assert_eq!(f.payload, vec![1, 2, 3, 4]);
        assert!(f.is_authoritative(), "with a length table, framing is authoritative");
    }

    #[test]
    fn a_short_write_is_a_fault_not_a_silent_success() {
        // A transport that accepts nothing models a wedged port.
        struct DeadPort;
        impl ByteTransport for DeadPort {
            fn write(&mut self, _: &[u8]) -> Result<usize, TransportError> {
                Ok(0)
            }
            fn read(&mut self, _: &mut [u8]) -> Result<usize, TransportError> {
                Ok(0)
            }
        }
        let mut link =
            SerialLink::new(DeadPort, ManualClock::new(), LinkConfig::provisional(strategy()));
        let r = link.send(CommandId::VALVE_CTRL, SubId(0x01), &[0x00], false);
        assert!(
            matches!(r, Err(LinkError::ShortWrite { .. })),
            "a stop that didn't send is a fault"
        );
    }

    #[test]
    fn round_trip_latency_is_measured_from_request_to_reply() {
        let clock = ManualClock::new();
        let mut cfg = LinkConfig::provisional(strategy());
        cfg.lengths = table();
        // The MCU's reply is pre-scripted; it arrives 3 ms after the request.
        let transport = ScriptedTransport::new(encode(CommandId::GET_STATUS, 0x00, &[0x9C, 0x01]));
        let mut link = SerialLink::new(transport, clock.clone(), cfg);

        link.send(CommandId::GET_STATUS, SubId(0x00), &[], true).expect("sends");
        assert!(!link.has_measured_round_trip());
        clock.advance_millis(3);
        let out = link.poll().expect("polls");
        assert_eq!(out.frames.len(), 1);
        assert!(link.has_measured_round_trip());
        assert_eq!(link.proof().measured_round_trip, DurationNs::from_millis(3));
    }

    #[test]
    fn an_unanswered_request_becomes_a_gap_after_the_timeout() {
        let clock = ManualClock::new();
        let mut cfg = LinkConfig::provisional(strategy());
        cfg.request_timeout = DurationNs::from_millis(200);
        // Transport returns nothing: the MCU never replies.
        let mut link = SerialLink::new(ScriptedTransport::new([]), clock.clone(), cfg);

        link.send(CommandId::GET_STATUS, SubId(0x00), &[], true).expect("sends");
        clock.advance_millis(100);
        let out = link.poll().expect("polls");
        assert!(!out.request_timed_out, "still inside the timeout window");
        clock.advance_millis(150); // now 250 ms > 200 ms
        let out = link.poll().expect("polls");
        assert!(out.request_timed_out);
        assert_eq!(link.proof().frame_sequence_gap_count, 1);
    }

    #[test]
    fn a_corrupt_frame_is_counted_not_yielded() {
        let clock = ManualClock::new();
        let mut cfg = LinkConfig::provisional(strategy());
        cfg.lengths = table();
        let mut bytes = encode(CommandId::MOVE_AXIS, 0x01, &[1, 2, 3, 4]);
        let last = bytes.len() - 3;
        bytes[last] ^= 0xFF; // corrupt the checksum
        let mut link = SerialLink::new(ScriptedTransport::new(bytes), clock, cfg);

        let out = link.poll().expect("polls");
        assert!(out.frames.is_empty(), "a corrupt frame must not be delivered");
        assert_eq!(link.proof().frame_corrupt_count, 1);
    }

    #[test]
    fn before_any_frame_the_link_reports_itself_not_up() {
        let link = SerialLink::new(
            LoopbackTransport::new(),
            ManualClock::new(),
            LinkConfig::provisional(strategy()),
        );
        let proof = link.proof();
        // A huge "time since last valid frame" is how the runtime contract learns the
        // link is not up yet, rather than a zero that would look healthy.
        assert_eq!(proof.time_since_last_valid_frame, DurationNs(u64::MAX));
        assert_eq!(proof.last_rx_sequence, FrameSequence(0));
    }

    #[test]
    fn without_a_length_table_frames_are_non_authoritative() {
        // Provisional config has no length table, so framing falls back to trailer-scan.
        let cfg = LinkConfig::provisional(strategy());
        assert!(!cfg.framing_is_authoritative());
        let mut link = SerialLink::new(
            ScriptedTransport::new(encode(CommandId::GET_STATUS, 0x00, &[0x9C, 0x01])),
            ManualClock::new(),
            cfg,
        );
        let out = link.poll().expect("polls");
        assert_eq!(out.frames.len(), 1);
        assert!(
            !out.frames[0].is_authoritative(),
            "a trailer-scanned frame must never be authoritative for motion"
        );
    }

    #[test]
    fn tx_and_rx_sequence_are_host_counters() {
        let mut cfg = LinkConfig::provisional(strategy());
        cfg.lengths = table();
        let mut link = SerialLink::new(LoopbackTransport::new(), ManualClock::new(), cfg);
        link.send(CommandId::MOVE_AXIS, SubId(0x01), &[1, 2, 3, 4], false).expect("send");
        link.send(CommandId::MOVE_AXIS, SubId(0x02), &[5, 6, 7, 8], false).expect("send");
        assert_eq!(link.proof().last_tx_sequence, FrameSequence(2));
        let out = link.poll().expect("poll");
        assert_eq!(out.frames.len(), 2);
        assert_eq!(link.proof().last_rx_sequence, FrameSequence(2));
    }
}
