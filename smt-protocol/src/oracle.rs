//! Capture analysis: determine the protocol's unknowns from real traffic.
//!
//! Everything this crate refuses to guess — which checksum convention is in use, how
//! long each command's payload is, how axes are encoded in the sub-ID byte — is
//! recoverable from a few seconds of logged serial traffic. This module does that
//! recovery.
//!
//! # How it works
//!
//! The nine [`ChecksumStrategy::ALL_CANDIDATES`] are each run across the whole capture
//! in [`FramingMode::TrailerScan`] mode. The correct one is not subtle: it decodes
//! frame after frame with almost nothing discarded, while the eight wrong ones fail
//! their checksum at nearly every candidate position. A capture of a few hundred frames
//! separates them decisively.
//!
//! ## Why the score is frame count, not bytes consumed
//!
//! The obvious metric — what fraction of the capture a strategy accounted for — does not
//! discriminate, and a test caught it doing so. A wrong strategy scanning for a trailer
//! does not simply fail: it walks *past* the real trailer into the following frames until
//! some later position happens to satisfy its checksum, then emits one enormous bogus
//! frame that swallowed several real ones. It consumes the whole capture and scores
//! perfect coverage while being completely wrong.
//!
//! What it cannot fake is *frame count*. Producing more frames than the truth requires
//! the checksum to match at an earlier position than the real one, which is a 1-in-256
//! accident per frame rather than a systematic effect. So frames are the primary key and
//! coverage is the tiebreak, and [`StrategyScore`] reports both so a reviewer can see
//! the swallowing happen.
//!
//! Once the checksum is known, the frames it yields answer the rest: the payload-length
//! histogram per command gives the length table, and the sub-ID bytes seen on
//! `CMD_MOVE_AXIS` identify the axis encoding.
//!
//! # This is an offline tool
//!
//! Host-only, behind the `std` feature. It allocates freely and is not on any control
//! path. Its output is a *hypothesis with evidence attached*, to be reviewed and then
//! frozen into a profile — never wired directly into something that drives the machine.
//!
//! # ⚠ What it cannot tell you
//!
//! It recovers *structure*, not *meaning*. It can say `CMD_MOVE_AXIS` carries four
//! payload bytes; it cannot say whether those four bytes are an `f32`, a fixed-point
//! value, or a step count. That still needs correlating logged frames against known
//! commanded movements — which is why the capture must record what the operator did,
//! not just the bytes.

use crate::checksum::ChecksumStrategy;
use crate::decode::{DecodeOutcome, Decoder, FramingMode, PayloadLengthTable};
use crate::frame::TRAILER;
use crate::opcode::{Axis, AxisSubId, CommandId};

// This crate is `no_std` so that the codec can be linked into firmware. This module is
// behind the `std` feature and is host-only, so it pulls std in explicitly rather than
// relying on a prelude the rest of the crate does not have.
extern crate std;
use std::collections::{BTreeMap, BTreeSet};
use std::vec::Vec;

/// How one checksum strategy performed against the capture.
#[derive(Debug, Clone, PartialEq)]
pub struct StrategyScore {
    /// The strategy tested.
    pub strategy: ChecksumStrategy,
    /// Frames it decoded.
    pub frames: usize,
    /// Bytes it threw away.
    pub discarded_bytes: usize,
    /// Fraction of the capture accounted for by decoded frames, in `[0.0, 1.0]`.
    ///
    /// Reported for diagnosis, **not** used as the primary discriminator — see the
    /// module docs. A wrong strategy can reach 1.0 here with a handful of bogus frames.
    pub coverage: f64,
    /// Mean decoded frame length. A value far above the others is the signature of a
    /// strategy that swallowed several real frames into one.
    pub mean_frame_len: f64,
}

/// What the analysis concluded about the checksum.
#[derive(Debug, Clone, PartialEq)]
pub enum OracleVerdict {
    /// One strategy clearly won.
    Determined {
        /// The winner.
        strategy: ChecksumStrategy,
        /// How far ahead of the runner-up it was, as a fraction of its own frame
        /// count. A large margin is what makes this trustworthy; a small one should be
        /// treated as ambiguous regardless.
        margin: f64,
    },
    /// Two or more strategies scored equally well. Usually means the capture is too
    /// short, or contains too few distinct payloads to tell the conventions apart.
    Ambiguous {
        /// The tied strategies.
        tied: Vec<ChecksumStrategy>,
        /// The frame count they all achieved.
        frames: usize,
    },
    /// Nothing decoded. Either the capture is not this protocol, it is text rather than
    /// raw bytes, or the checksum is something none of the nine candidates model.
    Inconclusive {
        /// What was observed.
        detail: &'static str,
    },
}

/// Something the reviewer needs to know before trusting the result.
///
/// Not `Eq`: [`Warning::LowCoverage`] carries an `f64`, which has no total equality.
#[derive(Debug, Clone, PartialEq)]
pub enum Warning {
    /// A command was seen with more than one payload length. Either its payload is
    /// genuinely variable — in which case a length table cannot work and the framing
    /// hazard is permanent — or the winning checksum strategy is still wrong.
    VariableLength {
        /// The command.
        command: CommandId,
        /// The distinct lengths observed, with how often each occurred.
        lengths: BTreeMap<usize, usize>,
    },
    /// Frames were decoded whose payload contains the trailer sequence. This is the
    /// framing hazard occurring in real traffic, and this count is how often the
    /// one-byte checksum was the only thing preventing a mis-split.
    TrailerInsidePayload {
        /// The command.
        command: CommandId,
        /// How many such frames.
        frames: usize,
    },
    /// A large share of the capture was not part of any frame. Suggests the capture
    /// includes noise, a second protocol, or the wrong baud rate.
    LowCoverage {
        /// The fraction accounted for.
        coverage: f64,
    },
    /// The sub-ID bytes on `CMD_MOVE_AXIS` do not fit any candidate axis encoding.
    UnrecognisedAxisEncoding {
        /// The distinct sub-ID bytes observed.
        observed: BTreeSet<u8>,
    },
    /// Commands appeared that the legacy report does not document.
    UndocumentedCommands {
        /// Their command bytes.
        commands: BTreeSet<u8>,
    },
}

/// The result of analysing a capture.
#[derive(Debug, Clone, PartialEq)]
pub struct CaptureAnalysis {
    /// Size of the capture in bytes.
    pub total_bytes: usize,
    /// Every strategy's score, best first.
    pub scores: Vec<StrategyScore>,
    /// The conclusion about the checksum.
    pub verdict: OracleVerdict,
    /// Payload lengths observed per command, under the winning strategy.
    pub payload_lengths: BTreeMap<u8, BTreeMap<usize, usize>>,
    /// A length table built from the observations, covering only commands with a single
    /// consistent length. Commands with variable lengths are deliberately omitted rather
    /// than given a most-common guess.
    pub suggested_table: PayloadLengthTable,
    /// The axis encoding, if `CMD_MOVE_AXIS` frames identified one unambiguously.
    pub axis_encoding: Option<AxisSubId>,
    /// Everything the reviewer should know.
    pub warnings: Vec<Warning>,
}

impl CaptureAnalysis {
    /// Whether this analysis is solid enough to build a length table from.
    ///
    /// Requires a determined checksum with a real margin, a suggested table that covers
    /// something, and no variable-length command.
    #[must_use]
    pub fn is_conclusive(&self) -> bool {
        matches!(self.verdict, OracleVerdict::Determined { margin, .. } if margin > 0.1)
            && self.suggested_table.known_count() > 0
            && !self.warnings.iter().any(|w| matches!(w, Warning::VariableLength { .. }))
    }
}

/// Frames decoded by one strategy, plus the bytes it wasted.
struct Pass {
    frames: Vec<(u8, u8, Vec<u8>)>,
    discarded_bytes: usize,
    framed_bytes: usize,
}

/// Run one strategy across the whole capture.
fn run(capture: &[u8], strategy: ChecksumStrategy) -> Pass {
    let decoder = Decoder::new(strategy, FramingMode::TrailerScan);
    let mut frames = Vec::new();
    let mut discarded_bytes = 0usize;
    let mut framed_bytes = 0usize;
    let mut offset = 0usize;

    while offset < capture.len() {
        let Some(remaining) = capture.get(offset..) else {
            break;
        };
        match decoder.decode_next(remaining) {
            DecodeOutcome::Frame { frame, consumed, .. } => {
                frames.push((frame.command.0, frame.sub_id.0, frame.payload.to_vec()));
                framed_bytes += consumed;
                offset += consumed;
            }
            DecodeOutcome::Discarded { bytes, .. } => {
                // A discard of zero would loop forever; the decoder never returns one,
                // but the analysis must not depend on that.
                let step = bytes.max(1);
                discarded_bytes += step;
                offset += step;
            }
            DecodeOutcome::NeedMoreData => break,
        }
    }

    Pass { frames, discarded_bytes, framed_bytes }
}

/// Analyse a raw serial capture.
///
/// `capture` should be one direction of the link, as raw bytes. Mixing both directions
/// into one buffer works but halves the signal, because a reply interleaved mid-command
/// looks like corruption; capture the two directions separately where the logger allows.
#[must_use]
pub fn analyse(capture: &[u8]) -> CaptureAnalysis {
    let mut passes: Vec<(ChecksumStrategy, Pass)> = ChecksumStrategy::ALL_CANDIDATES
        .into_iter()
        .map(|s| {
            let pass = run(capture, s);
            (s, pass)
        })
        .collect();

    let total = capture.len().max(1);
    let mut scores: Vec<StrategyScore> = passes
        .iter()
        .map(|(strategy, pass)| StrategyScore {
            strategy: *strategy,
            frames: pass.frames.len(),
            discarded_bytes: pass.discarded_bytes,
            coverage: pass.framed_bytes as f64 / total as f64,
            mean_frame_len: if pass.frames.is_empty() {
                0.0
            } else {
                pass.framed_bytes as f64 / pass.frames.len() as f64
            },
        })
        .collect();
    // Most frames first, coverage as the tiebreak. See the module docs for why the two
    // are not the other way round.
    scores.sort_by(|a, b| {
        b.frames
            .cmp(&a.frames)
            .then(b.coverage.partial_cmp(&a.coverage).unwrap_or(core::cmp::Ordering::Equal))
    });

    let mut warnings = Vec::new();

    let best_score = scores.first().cloned();
    let verdict = match &best_score {
        None => OracleVerdict::Inconclusive { detail: "no strategies were evaluated" },
        Some(best) if best.frames == 0 => OracleVerdict::Inconclusive {
            detail: "no candidate checksum decoded a single frame; the capture may not \
                     be this protocol, may be hex text rather than raw bytes, or may use \
                     a checksum none of the nine candidates model",
        },
        Some(best) => {
            let tied: Vec<ChecksumStrategy> =
                scores.iter().filter(|s| s.frames == best.frames).map(|s| s.strategy).collect();
            if tied.len() > 1 {
                OracleVerdict::Ambiguous { tied, frames: best.frames }
            } else {
                let runner_up = scores.get(1).map_or(0, |s| s.frames);
                let margin = (best.frames - runner_up) as f64 / best.frames as f64;
                OracleVerdict::Determined { strategy: best.strategy, margin }
            }
        }
    };

    let winner = match &verdict {
        OracleVerdict::Determined { strategy, .. } => Some(*strategy),
        _ => None,
    };

    let mut payload_lengths: BTreeMap<u8, BTreeMap<usize, usize>> = BTreeMap::new();
    let mut suggested_table = PayloadLengthTable::empty();
    let mut axis_encoding = None;

    if let Some(winner) = winner {
        let Some((_, pass)) = passes.iter_mut().find(|(s, _)| *s == winner) else {
            return CaptureAnalysis {
                total_bytes: capture.len(),
                scores,
                verdict,
                payload_lengths,
                suggested_table,
                axis_encoding,
                warnings,
            };
        };

        let mut trailer_hazard: BTreeMap<u8, usize> = BTreeMap::new();
        let mut move_sub_ids: BTreeSet<u8> = BTreeSet::new();
        let mut undocumented: BTreeSet<u8> = BTreeSet::new();

        for (command, sub_id, payload) in &pass.frames {
            *payload_lengths.entry(*command).or_default().entry(payload.len()).or_insert(0) += 1;
            if payload.windows(2).any(|w| w == TRAILER) {
                *trailer_hazard.entry(*command).or_insert(0) += 1;
            }
            if *command == CommandId::MOVE_AXIS.0 {
                move_sub_ids.insert(*sub_id);
            }
            if !CommandId(*command).is_documented() {
                undocumented.insert(*command);
            }
        }

        for (command, lengths) in &payload_lengths {
            match lengths.len() {
                0 => {}
                1 => {
                    if let Some((len, _)) = lengths.iter().next() {
                        if let Ok(len8) = u8::try_from(*len) {
                            suggested_table = suggested_table.with(CommandId(*command), len8);
                        }
                    }
                }
                _ => warnings.push(Warning::VariableLength {
                    command: CommandId(*command),
                    lengths: lengths.clone(),
                }),
            }
        }

        for (command, frames) in trailer_hazard {
            warnings.push(Warning::TrailerInsidePayload { command: CommandId(command), frames });
        }
        if !undocumented.is_empty() {
            warnings.push(Warning::UndocumentedCommands { commands: undocumented });
        }

        axis_encoding = identify_axis_encoding(&move_sub_ids);
        if axis_encoding.is_none() && !move_sub_ids.is_empty() {
            warnings.push(Warning::UnrecognisedAxisEncoding { observed: move_sub_ids });
        }

        if let Some(best) = &best_score {
            if best.coverage < 0.9 {
                warnings.push(Warning::LowCoverage { coverage: best.coverage });
            }
        }
    }

    CaptureAnalysis {
        total_bytes: capture.len(),
        scores,
        verdict,
        payload_lengths,
        suggested_table,
        axis_encoding,
        warnings,
    }
}

/// Which axis encoding explains every observed sub-ID byte, if exactly one does.
///
/// Returns `None` when the bytes fit no candidate, or when they fit more than one — a
/// capture that only ever moved axis Y under the zero-based encoding emits `0x01`, which
/// is also axis X under the one-based encoding, and guessing between them would silently
/// address the wrong axis.
#[must_use]
pub fn identify_axis_encoding(observed: &BTreeSet<u8>) -> Option<AxisSubId> {
    if observed.is_empty() {
        return None;
    }
    let fits: Vec<AxisSubId> = AxisSubId::ALL_CANDIDATES
        .into_iter()
        .filter(|enc| {
            let valid: BTreeSet<u8> = Axis::ALL.into_iter().map(|a| enc.encode(a)).collect();
            observed.iter().all(|b| valid.contains(b))
        })
        .collect();
    match fits.as_slice() {
        [only] => Some(*only),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::checksum::{ChecksumAlgorithm, ChecksumSpan};
    use crate::frame::Frame;
    use crate::opcode::SubId;

    /// Build a synthetic capture using `truth` as the real checksum convention.
    fn capture_with(truth: ChecksumStrategy, frames: &[(CommandId, u8, Vec<u8>)]) -> Vec<u8> {
        let mut out = Vec::new();
        for (command, sub, payload) in frames {
            let f = Frame::new(*command, SubId(*sub), payload);
            let mut buf = vec![0u8; f.encoded_len()];
            f.encode_into(&mut buf, truth).expect("encodes");
            out.extend_from_slice(&buf);
        }
        out
    }

    fn realistic_traffic() -> Vec<(CommandId, u8, Vec<u8>)> {
        let mut v = Vec::new();
        for i in 0..40u8 {
            v.push((CommandId::MOVE_AXIS, i % 4, vec![i, i.wrapping_mul(3), 0x00, i ^ 0x5A]));
            v.push((CommandId::GET_STATUS, 0x00, vec![]));
            if i % 5 == 0 {
                v.push((CommandId::VALVE_CTRL, 0x01, vec![u8::from(i % 2 == 0)]));
            }
        }
        v
    }

    #[test]
    fn the_oracle_recovers_the_checksum_convention_it_was_not_told() {
        for truth in ChecksumStrategy::ALL_CANDIDATES {
            let bytes = capture_with(truth, &realistic_traffic());
            let analysis = analyse(&bytes);
            match analysis.verdict {
                OracleVerdict::Determined { strategy, margin } => {
                    assert_eq!(
                        strategy,
                        truth,
                        "oracle picked {}/{} but the traffic used {}/{}",
                        strategy.algorithm.name(),
                        strategy.span.name(),
                        truth.algorithm.name(),
                        truth.span.name()
                    );
                    assert!(margin > 0.1, "margin {margin} too small to trust");
                }
                other => panic!("expected a determination for {truth:?}, got {other:?}"),
            }
        }
    }

    #[test]
    fn the_oracle_recovers_the_payload_length_table() {
        let truth =
            ChecksumStrategy::new(ChecksumAlgorithm::Sum, ChecksumSpan::CommandThroughPayload);
        let bytes = capture_with(truth, &realistic_traffic());
        let analysis = analyse(&bytes);
        assert_eq!(analysis.suggested_table.get(CommandId::MOVE_AXIS), Some(4));
        assert_eq!(analysis.suggested_table.get(CommandId::GET_STATUS), Some(0));
        assert_eq!(analysis.suggested_table.get(CommandId::VALVE_CTRL), Some(1));
        assert!(analysis.is_conclusive());
    }

    #[test]
    fn the_oracle_recovers_the_axis_encoding_when_all_four_axes_appear() {
        let truth = ChecksumStrategy::new(ChecksumAlgorithm::Xor, ChecksumSpan::PayloadOnly);
        let mut traffic = Vec::new();
        for axis in Axis::ALL {
            traffic.push((
                CommandId::MOVE_AXIS,
                AxisSubId::AsciiLetter.encode(axis),
                vec![1, 2, 3, 4],
            ));
        }
        let analysis = analyse(&capture_with(truth, &traffic));
        assert_eq!(analysis.axis_encoding, Some(AxisSubId::AsciiLetter));
    }

    #[test]
    fn an_ambiguous_axis_capture_yields_no_encoding_rather_than_a_guess() {
        // Only sub-ID 0x01 was seen. That is axis X under one-based and axis Y under
        // zero-based; picking either would silently address the wrong axis.
        let observed: BTreeSet<u8> = [0x01].into_iter().collect();
        assert_eq!(identify_axis_encoding(&observed), None);

        // All four zero-based values fit only the zero-based encoding.
        let observed: BTreeSet<u8> = [0x00, 0x01, 0x02, 0x03].into_iter().collect();
        assert_eq!(identify_axis_encoding(&observed), Some(AxisSubId::ZeroBased));
    }

    #[test]
    fn a_variable_length_command_is_warned_about_not_averaged() {
        let truth =
            ChecksumStrategy::new(ChecksumAlgorithm::Sum, ChecksumSpan::CommandThroughPayload);
        let mut traffic = realistic_traffic();
        traffic.push((CommandId::VALVE_CTRL, 0x02, vec![1, 2, 3]));
        let analysis = analyse(&capture_with(truth, &traffic));

        assert!(analysis
            .warnings
            .iter()
            .any(|w| matches!(w, Warning::VariableLength { command, .. }
                              if *command == CommandId::VALVE_CTRL)));
        assert_eq!(
            analysis.suggested_table.get(CommandId::VALVE_CTRL),
            None,
            "a variable-length command must be omitted, not given a most-common guess"
        );
        assert!(!analysis.is_conclusive());
    }

    #[test]
    fn frames_carrying_the_trailer_in_their_payload_are_counted_as_a_hazard() {
        let truth =
            ChecksumStrategy::new(ChecksumAlgorithm::Sum, ChecksumSpan::CommandThroughPayload);
        let mut traffic = realistic_traffic();
        traffic.push((CommandId::MOVE_AXIS, 0x00, vec![0x00, 0x0D, 0x0A, 0x01]));
        let analysis = analyse(&capture_with(truth, &traffic));
        assert!(
            analysis.warnings.iter().any(|w| matches!(
                w,
                Warning::TrailerInsidePayload { command, frames }
                    if *command == CommandId::MOVE_AXIS && *frames >= 1
            )),
            "real traffic carrying 0D 0A inside a payload must be reported"
        );
    }

    #[test]
    fn undocumented_commands_are_surfaced() {
        let truth = ChecksumStrategy::new(ChecksumAlgorithm::Xor, ChecksumSpan::PayloadOnly);
        let mut traffic = realistic_traffic();
        traffic.push((CommandId(0x50), 0x00, vec![7, 7]));
        let analysis = analyse(&capture_with(truth, &traffic));
        assert!(analysis.warnings.iter().any(|w| matches!(
            w,
            Warning::UndocumentedCommands { commands } if commands.contains(&0x50)
        )));
    }

    #[test]
    fn a_wrong_strategy_that_swallows_the_capture_does_not_win() {
        // Regression test for the metric bug: a wrong strategy can scan past the real
        // trailer, land on a later one whose checksum happens to match, and emit one
        // giant frame covering the whole capture. On coverage alone it ties the truth.
        let truth = ChecksumStrategy::new(ChecksumAlgorithm::Xor, ChecksumSpan::PayloadOnly);
        let bytes = capture_with(truth, &realistic_traffic());
        let analysis = analyse(&bytes);

        match analysis.verdict {
            OracleVerdict::Determined { strategy, .. } => assert_eq!(strategy, truth),
            other => panic!("expected a determination, got {other:?}"),
        }
        // The winner's frames are short and numerous; any strategy with a much larger
        // mean frame length was swallowing.
        let expected_frames = realistic_traffic().len();
        let best = analysis.scores.first().expect("scores");
        assert_eq!(best.frames, expected_frames, "the winner recovers every frame sent");
        assert!(best.mean_frame_len < 20.0, "winner should decode small frames");

        // The point of the regression: at least one wrong strategy reaches full coverage
        // while decoding far fewer, far longer frames. Coverage alone would have tied it
        // with the truth.
        let swallower = analysis.scores.iter().find(|s| s.strategy != truth && s.coverage > 0.99);
        if let Some(s) = swallower {
            assert!(
                s.frames < best.frames,
                "a full-coverage wrong strategy must still lose on frame count"
            );
            assert!(s.mean_frame_len > best.mean_frame_len);
        }
    }

    #[test]
    fn noise_does_not_produce_a_confident_wrong_answer() {
        // Pseudo-random bytes with no frames in them.
        let mut noise = Vec::new();
        let mut x: u32 = 0x1234_5678;
        for _ in 0..4096 {
            x = x.wrapping_mul(1_103_515_245).wrapping_add(12_345);
            noise.push((x >> 16) as u8);
        }
        let analysis = analyse(&noise);
        assert!(
            !analysis.is_conclusive(),
            "noise must never yield a conclusive verdict: {:?}",
            analysis.verdict
        );
    }

    #[test]
    fn an_empty_capture_is_inconclusive_not_a_panic() {
        let analysis = analyse(&[]);
        assert!(matches!(analysis.verdict, OracleVerdict::Inconclusive { .. }));
        assert_eq!(analysis.total_bytes, 0);
    }
}
