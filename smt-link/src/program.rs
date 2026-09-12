//! A machine program: an ordered list of operations that lowers to the exact UDP
//! datagrams the controller receives. This is the **execution backend** — the piece a
//! job runner needs between planning and the wire.
//!
//! It is built only on **confirmed** encodings (`docs/udp-protocol.md` §9–§10): the
//! combined X/Y move, per-axis jog (X/Y confirmed, Z inferred), and the rail-width move.
//! Operations whose encoding is not yet decoded (R rotation, Z depth semantics, vacuum,
//! home) are deliberately **absent** rather than guessed — add them once a port-2000
//! capture pins their grammar. Higher-level sequencing (feeder → board, nozzle choice)
//! lives in `smt-planner`; this only turns already-chosen moves into bytes.

use crate::udp::{encode_jog, encode_move_xy, encode_rail, Axis};

/// One machine operation with a confirmed UDP encoding. Values in wire units are
/// `0.01 mm` (100 per mm); `mm` values are converted by the encoder.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum MachineOp {
    /// Combined X/Y move — one datagram `20<x>x<y>y` (units = 0.01 mm). Absolute vs.
    /// relative is unconfirmed (see [`encode_move_xy`]); the bytes are correct.
    MoveXy {
        /// X target in wire units (0.01 mm).
        x_units: i64,
        /// Y target in wire units (0.01 mm).
        y_units: i64,
    },
    /// Relative jog on one axis by millimetres — `00<mm*100><axis>`.
    Jog {
        /// The axis (X/Y confirmed; Z inferred — see [`Axis`]).
        axis: Axis,
        /// Displacement in millimetres.
        mm: f64,
    },
    /// Rail-width (conveyor) move in wire units — `10<units>B`.
    Rail {
        /// Signed move in wire units (0.01 mm).
        units: i64,
    },
}

impl MachineOp {
    /// Encode this operation as its single ASCII command datagram.
    #[must_use]
    pub fn encode(self) -> Vec<u8> {
        match self {
            MachineOp::MoveXy { x_units, y_units } => encode_move_xy(x_units, y_units),
            MachineOp::Jog { axis, mm } => encode_jog(axis, mm),
            MachineOp::Rail { units } => encode_rail(units),
        }
    }
}

/// An ordered machine program: the moves to run, in order.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Program {
    /// The operations, executed front to back.
    pub ops: Vec<MachineOp>,
}

impl Program {
    /// An empty program.
    #[must_use]
    pub fn new() -> Self {
        Self { ops: Vec::new() }
    }

    /// Append an operation (builder style).
    #[must_use]
    pub fn then(mut self, op: MachineOp) -> Self {
        self.ops.push(op);
        self
    }

    /// Lower every operation to its datagram, in order. This is the byte stream a runner
    /// would send to the controller's command port.
    #[must_use]
    pub fn emit(&self) -> Vec<Vec<u8>> {
        self.ops.iter().map(|op| op.encode()).collect()
    }

    /// A human-readable preview: one ASCII payload per line, for a dry-run / log.
    #[must_use]
    pub fn preview(&self) -> String {
        self.emit()
            .iter()
            .map(|d| String::from_utf8_lossy(d).into_owned())
            .collect::<Vec<_>>()
            .join("\n")
    }

    /// Parse a text program: one operation per line. Blank lines and `#` comments are
    /// ignored. Grammar:
    /// - `movexy <x_units> <y_units>`
    /// - `jog <x|y|z> <mm>`
    /// - `rail <units>`
    ///
    /// # Errors
    /// [`ProgramParseError`] naming the 1-based line for an unknown op, a bad axis, or a
    /// missing/invalid number.
    pub fn parse(text: &str) -> Result<Self, ProgramParseError> {
        let mut ops = Vec::new();
        for (idx, raw) in text.lines().enumerate() {
            let line = raw.split('#').next().unwrap_or("").trim();
            if line.is_empty() {
                continue;
            }
            let ln = idx + 1;
            let mut w = line.split_whitespace();
            let op = match w.next().unwrap_or("") {
                "movexy" => {
                    MachineOp::MoveXy { x_units: num(&mut w, ln)?, y_units: num(&mut w, ln)? }
                }
                "jog" => {
                    // x|y only. `z` was accepted here while the head grammar was thought
                    // to be the X/Y family with a `z` letter; the vendor's IL shows the
                    // head board has no `z` letter at all, so accepting it would lower a
                    // program to a datagram the board cannot read. Head motion goes
                    // through `udp::encode_head`, which needs a nozzle and steps.
                    let axis = match w.next() {
                        Some("x") => Axis::X,
                        Some("y") => Axis::Y,
                        _ => return Err(ProgramParseError { line: ln, msg: "jog needs x|y" }),
                    };
                    MachineOp::Jog { axis, mm: num(&mut w, ln)? }
                }
                "rail" => MachineOp::Rail { units: num(&mut w, ln)? },
                _ => {
                    return Err(ProgramParseError { line: ln, msg: "unknown op (movexy|jog|rail)" })
                }
            };
            ops.push(op);
        }
        Ok(Self { ops })
    }
}

/// Parse the next whitespace token as a number, or fail with the line noted.
fn num<T: std::str::FromStr>(
    w: &mut std::str::SplitWhitespace<'_>,
    line: usize,
) -> Result<T, ProgramParseError> {
    w.next()
        .and_then(|s| s.parse().ok())
        .ok_or(ProgramParseError { line, msg: "missing or invalid number" })
}

/// A program text that could not be parsed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ProgramParseError {
    /// 1-based line number of the offending line.
    pub line: usize,
    /// What was wrong.
    pub msg: &'static str,
}

impl std::fmt::Display for ProgramParseError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "program line {}: {}", self.line, self.msg)
    }
}

impl std::error::Error for ProgramParseError {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_program_lowers_to_the_confirmed_datagrams() {
        let prog = Program::new()
            .then(MachineOp::MoveXy { x_units: -36, y_units: 158 }) // ground truth 20-36x158y
            .then(MachineOp::Jog { axis: Axis::X, mm: 10.0 }) // 001000x
            .then(MachineOp::Jog { axis: Axis::Y, mm: -5.0 }) // 00-500y
            .then(MachineOp::Rail { units: 12800 }); // 1012800B

        // Every payload here is confirmed on the wire. A Z jog used to sit in this list
        // emitting `00100z`; the vendor's IL disproved that letter, so it is gone rather
        // than left as a plausible-looking expectation.
        assert_eq!(
            prog.emit(),
            vec![
                b"20-36x158y".to_vec(),
                b"001000x".to_vec(),
                b"00-500y".to_vec(),
                b"1012800B".to_vec(),
            ]
        );
    }

    #[test]
    fn preview_is_one_payload_per_line() {
        let prog = Program::new()
            .then(MachineOp::Jog { axis: Axis::Y, mm: -5.0 })
            .then(MachineOp::Rail { units: -12800 });
        assert_eq!(prog.preview(), "00-500y\n10-12800B");
    }

    #[test]
    fn an_empty_program_emits_nothing() {
        assert!(Program::new().emit().is_empty());
    }

    #[test]
    fn parse_reads_a_text_program_and_ignores_comments() {
        let text = "\
            # a tiny program\n\
            movexy -36 158\n\
            jog x 10   # 10 mm\n\
            \n\
            rail 12800\n";
        let prog = Program::parse(text).expect("parses");
        assert_eq!(
            prog.emit(),
            vec![b"20-36x158y".to_vec(), b"001000x".to_vec(), b"1012800B".to_vec()]
        );
    }

    #[test]
    fn parse_reports_the_offending_line() {
        assert_eq!(Program::parse("jog q 1").unwrap_err().line, 1);
        assert_eq!(Program::parse("movexy 1 2\nrail nope").unwrap_err().line, 2);
        assert_eq!(Program::parse("spin 90").unwrap_err().msg, "unknown op (movexy|jog|rail)");
    }
}
