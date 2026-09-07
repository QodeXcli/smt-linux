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
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_program_lowers_to_the_confirmed_datagrams() {
        let prog = Program::new()
            .then(MachineOp::MoveXy { x_units: -36, y_units: 158 }) // ground truth 20-36x158y
            .then(MachineOp::Jog { axis: Axis::X, mm: 10.0 }) // 001000x
            .then(MachineOp::Jog { axis: Axis::Z, mm: 1.0 }) // 00100z (inferred)
            .then(MachineOp::Rail { units: 12800 }); // 1012800B

        assert_eq!(
            prog.emit(),
            vec![
                b"20-36x158y".to_vec(),
                b"001000x".to_vec(),
                b"00100z".to_vec(),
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
}
