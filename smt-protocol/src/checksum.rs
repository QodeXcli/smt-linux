//! Frame checksum: an algorithm and the span of bytes it covers.
//!
//! For the **new host↔firmware protocol** there is exactly one convention, chosen rather
//! than discovered: [`ChecksumStrategy::NEW_PROTOCOL`] — XOR over command, sub-ID and
//! payload. Both `smt_firmware` and the host must construct that one value, and a link
//! configured with anything else fails every frame's checksum, loudly.
//!
//! The rest of this module is the **legacy record**. `docs/legacy-system-report.md`
//! described the legacy checksum as *"1 Byte XOR/SUM"* — a slash meaning the
//! reverse-engineer could not tell which — and never said which bytes it covered. Rather
//! than guess, this module enumerated every plausible convention as
//! [`ChecksumStrategy::ALL_CANDIDATES`] for a capture oracle to settle. The capture then
//! showed the legacy link is ASCII over UDP with no binary checksum at all
//! (`docs/udp-protocol.md`), so the candidates settle nothing about the machine. They
//! stay because they are exercised by tests and because the decision not to guess was
//! the right one and is worth keeping visible.
//!
//! ⚠ A wrong checksum in the *decode* direction accepts corrupt frames as valid, and on
//! this machine a misparsed motion command drives a real gantry that nothing automatic
//! stops — the E-stop works but needs a person (`docs/SAFETY-RESIDUALS.md`).

/// How the checksum byte is computed from the bytes it covers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum ChecksumAlgorithm {
    /// Bitwise XOR of every covered byte.
    Xor,
    /// Arithmetic sum of every covered byte, truncated to 8 bits.
    Sum,
    /// Two's complement of the truncated sum, i.e. `(!sum).wrapping_add(1)`. Chosen so
    /// that the sum of the covered bytes *plus the checksum* is zero — a common
    /// convention, and one that a naive "is it XOR or SUM?" inspection misses entirely.
    SumTwosComplement,
}

impl ChecksumAlgorithm {
    /// Every candidate algorithm.
    pub const ALL: [ChecksumAlgorithm; 3] =
        [ChecksumAlgorithm::Xor, ChecksumAlgorithm::Sum, ChecksumAlgorithm::SumTwosComplement];

    /// Short name for reports and logs.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            ChecksumAlgorithm::Xor => "xor",
            ChecksumAlgorithm::Sum => "sum",
            ChecksumAlgorithm::SumTwosComplement => "sum-twos-complement",
        }
    }

    /// Apply the algorithm to a run of bytes.
    #[must_use]
    pub fn apply(self, bytes: &[u8]) -> u8 {
        match self {
            ChecksumAlgorithm::Xor => bytes.iter().fold(0u8, |acc, b| acc ^ b),
            ChecksumAlgorithm::Sum => bytes.iter().fold(0u8, |acc, b| acc.wrapping_add(*b)),
            ChecksumAlgorithm::SumTwosComplement => {
                let sum = bytes.iter().fold(0u8, |acc, b| acc.wrapping_add(*b));
                (!sum).wrapping_add(1)
            }
        }
    }
}

/// Which bytes of the frame the checksum covers.
///
/// The trailer is never covered — it follows the checksum byte, so it cannot be an
/// input to it. Everything before the checksum is a candidate.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum ChecksumSpan {
    /// The payload bytes only.
    PayloadOnly,
    /// Command ID, sub-ID, and payload. The most common convention: everything after
    /// the framing magic, which is constant and adds nothing.
    CommandThroughPayload,
    /// Header magic, command ID, sub-ID, and payload — every byte that precedes the
    /// checksum.
    HeaderThroughPayload,
}

impl ChecksumSpan {
    /// Every candidate span.
    pub const ALL: [ChecksumSpan; 3] = [
        ChecksumSpan::PayloadOnly,
        ChecksumSpan::CommandThroughPayload,
        ChecksumSpan::HeaderThroughPayload,
    ];

    /// Short name for reports and logs.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            ChecksumSpan::PayloadOnly => "payload",
            ChecksumSpan::CommandThroughPayload => "cmd..payload",
            ChecksumSpan::HeaderThroughPayload => "header..payload",
        }
    }
}

/// A complete checksum convention: an algorithm plus the span it covers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct ChecksumStrategy {
    /// How the byte is computed.
    pub algorithm: ChecksumAlgorithm,
    /// Which bytes it is computed over.
    pub span: ChecksumSpan,
}

impl ChecksumStrategy {
    /// The one convention of the new host↔firmware protocol: XOR over the command byte,
    /// the sub-ID byte and the payload. The header magic is constant and adds nothing;
    /// the trailer follows the checksum and cannot be covered by it.
    ///
    /// This is a *decision*, not a discovery — the protocol is ours. `smt_firmware`'s
    /// decoder and every host link that speaks to it must use exactly this value.
    pub const NEW_PROTOCOL: ChecksumStrategy = ChecksumStrategy {
        algorithm: ChecksumAlgorithm::Xor,
        span: ChecksumSpan::CommandThroughPayload,
    };

    /// **Legacy record.** Every convention once worth testing against a capture of the
    /// legacy link: three algorithms across three spans. There was deliberately no
    /// default among them, because a default would have been a guess wearing the costume
    /// of a decision. The capture then showed the legacy link carries no binary checksum
    /// at all, so nothing here describes the machine. Kept for the tests that exercise
    /// the arithmetic and for the `legacy` oracle.
    pub const ALL_CANDIDATES: [ChecksumStrategy; 9] = [
        ChecksumStrategy { algorithm: ChecksumAlgorithm::Xor, span: ChecksumSpan::PayloadOnly },
        ChecksumStrategy {
            algorithm: ChecksumAlgorithm::Xor,
            span: ChecksumSpan::CommandThroughPayload,
        },
        ChecksumStrategy {
            algorithm: ChecksumAlgorithm::Xor,
            span: ChecksumSpan::HeaderThroughPayload,
        },
        ChecksumStrategy { algorithm: ChecksumAlgorithm::Sum, span: ChecksumSpan::PayloadOnly },
        ChecksumStrategy {
            algorithm: ChecksumAlgorithm::Sum,
            span: ChecksumSpan::CommandThroughPayload,
        },
        ChecksumStrategy {
            algorithm: ChecksumAlgorithm::Sum,
            span: ChecksumSpan::HeaderThroughPayload,
        },
        ChecksumStrategy {
            algorithm: ChecksumAlgorithm::SumTwosComplement,
            span: ChecksumSpan::PayloadOnly,
        },
        ChecksumStrategy {
            algorithm: ChecksumAlgorithm::SumTwosComplement,
            span: ChecksumSpan::CommandThroughPayload,
        },
        ChecksumStrategy {
            algorithm: ChecksumAlgorithm::SumTwosComplement,
            span: ChecksumSpan::HeaderThroughPayload,
        },
    ];

    /// Construct a strategy.
    #[must_use]
    pub const fn new(algorithm: ChecksumAlgorithm, span: ChecksumSpan) -> Self {
        ChecksumStrategy { algorithm, span }
    }

    /// Compute the checksum byte for a frame's fields.
    ///
    /// Takes the fields rather than an assembled buffer so that the encoder can compute
    /// the checksum before it has written anything, and so the decoder can verify
    /// without copying.
    #[must_use]
    pub fn compute(self, command: u8, sub_id: u8, payload: &[u8]) -> u8 {
        match self.span {
            ChecksumSpan::PayloadOnly => self.algorithm.apply(payload),
            ChecksumSpan::CommandThroughPayload => {
                let head = self.algorithm.apply(&[command, sub_id]);
                self.combine(head, payload)
            }
            ChecksumSpan::HeaderThroughPayload => {
                let head = self.algorithm.apply(&[
                    crate::frame::HEADER[0],
                    crate::frame::HEADER[1],
                    command,
                    sub_id,
                ]);
                self.combine(head, payload)
            }
        }
    }

    /// Fold `payload` into a partial result computed over the preceding bytes.
    ///
    /// XOR and plain sum are associative, so a running accumulator works. The two's
    /// complement variant is not: negating a partial result and then adding more bytes
    /// gives the wrong answer, so it is computed by summing everything first and
    /// negating once at the end.
    fn combine(self, head_of_span: u8, payload: &[u8]) -> u8 {
        match self.algorithm {
            ChecksumAlgorithm::Xor => payload.iter().fold(head_of_span, |acc, b| acc ^ b),
            ChecksumAlgorithm::Sum => {
                payload.iter().fold(head_of_span, |acc, b| acc.wrapping_add(*b))
            }
            ChecksumAlgorithm::SumTwosComplement => {
                // `head_of_span` arrived already negated by `ChecksumAlgorithm::apply`;
                // undo that, add the rest, then negate once.
                let head_sum = (!head_of_span).wrapping_add(1);
                let total = payload.iter().fold(head_sum, |acc, b| acc.wrapping_add(*b));
                (!total).wrapping_add(1)
            }
        }
    }

    /// Whether `candidate` is the checksum this strategy would produce.
    #[must_use]
    pub fn verify(self, command: u8, sub_id: u8, payload: &[u8], candidate: u8) -> bool {
        self.compute(command, sub_id, payload) == candidate
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn xor_and_sum_differ_on_ordinary_input() {
        let bytes = [0x10u8, 0x01, 0x02, 0x03];
        assert_eq!(ChecksumAlgorithm::Xor.apply(&bytes), 0x10 ^ 0x01 ^ 0x02 ^ 0x03);
        assert_eq!(ChecksumAlgorithm::Sum.apply(&bytes), 0x16);
        assert_ne!(ChecksumAlgorithm::Xor.apply(&bytes), ChecksumAlgorithm::Sum.apply(&bytes));
    }

    #[test]
    fn twos_complement_sum_makes_the_total_zero() {
        let bytes = [0x10u8, 0x01, 0x02, 0x03];
        let ck = ChecksumAlgorithm::SumTwosComplement.apply(&bytes);
        let total = bytes.iter().fold(0u8, |a, b| a.wrapping_add(*b)).wrapping_add(ck);
        assert_eq!(total, 0, "that zero total is the whole point of the convention");
    }

    #[test]
    fn empty_input_is_defined_for_every_algorithm() {
        for algo in ChecksumAlgorithm::ALL {
            // A zero-payload frame is legal (CMD_GET_STATUS plausibly has none), so the
            // empty case must not be a special case at the call site.
            let _ = algo.apply(&[]);
        }
        assert_eq!(ChecksumAlgorithm::Xor.apply(&[]), 0);
        assert_eq!(ChecksumAlgorithm::Sum.apply(&[]), 0);
        assert_eq!(ChecksumAlgorithm::SumTwosComplement.apply(&[]), 0);
    }

    #[test]
    fn span_changes_the_result() {
        let payload = [0x11u8, 0x22];
        let by_payload = ChecksumStrategy::new(ChecksumAlgorithm::Sum, ChecksumSpan::PayloadOnly)
            .compute(0x10, 0x01, &payload);
        let by_command =
            ChecksumStrategy::new(ChecksumAlgorithm::Sum, ChecksumSpan::CommandThroughPayload)
                .compute(0x10, 0x01, &payload);
        let by_header =
            ChecksumStrategy::new(ChecksumAlgorithm::Sum, ChecksumSpan::HeaderThroughPayload)
                .compute(0x10, 0x01, &payload);
        assert_ne!(by_payload, by_command);
        assert_ne!(by_command, by_header);
    }

    #[test]
    fn incremental_folding_matches_a_single_pass_for_every_strategy() {
        // `compute` folds the payload into a partial result. That is only valid if it
        // agrees with computing over the whole span in one go — and for the two's
        // complement variant it very nearly does not, which is why this test exists.
        let payload = [0xDEu8, 0xAD, 0xBE, 0xEF, 0x00, 0x7F];
        for strategy in ChecksumStrategy::ALL_CANDIDATES {
            let mut whole = heapless_span(strategy.span, 0x10, 0x01);
            let mut buf = [0u8; 16];
            let head_len = whole.len();
            buf[..head_len].copy_from_slice(&whole);
            buf[head_len..head_len + payload.len()].copy_from_slice(&payload);
            let one_pass = strategy.algorithm.apply(&buf[..head_len + payload.len()]);
            assert_eq!(
                strategy.compute(0x10, 0x01, &payload),
                one_pass,
                "{}/{} disagrees with a single pass",
                strategy.algorithm.name(),
                strategy.span.name()
            );
            whole.clear();
        }
    }

    /// The bytes of a span that precede the payload.
    fn heapless_span(span: ChecksumSpan, command: u8, sub_id: u8) -> Vec<u8> {
        match span {
            ChecksumSpan::PayloadOnly => Vec::new(),
            ChecksumSpan::CommandThroughPayload => vec![command, sub_id],
            ChecksumSpan::HeaderThroughPayload => {
                vec![crate::frame::HEADER[0], crate::frame::HEADER[1], command, sub_id]
            }
        }
    }

    #[test]
    fn verify_accepts_only_the_matching_byte() {
        let s = ChecksumStrategy::new(ChecksumAlgorithm::Xor, ChecksumSpan::CommandThroughPayload);
        let ck = s.compute(0x30, 0x01, &[0x01]);
        assert!(s.verify(0x30, 0x01, &[0x01], ck));
        assert!(!s.verify(0x30, 0x01, &[0x01], ck.wrapping_add(1)));
    }

    #[test]
    fn there_are_nine_candidates_and_they_are_distinct() {
        assert_eq!(ChecksumStrategy::ALL_CANDIDATES.len(), 9);
        for (i, a) in ChecksumStrategy::ALL_CANDIDATES.iter().enumerate() {
            for b in ChecksumStrategy::ALL_CANDIDATES.iter().skip(i + 1) {
                assert_ne!(a, b);
            }
        }
    }
}
