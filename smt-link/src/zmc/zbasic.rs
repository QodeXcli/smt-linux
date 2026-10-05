//! The ZBasic command grammar, as typed commands that render to strings.
//!
//! One command is one string, sent through [`ZmcConsole::execute`] and answered by the
//! controller's reply. Nothing here performs I/O, so the whole grammar is testable and —
//! more importantly — **printable**: the dry run shows the operator the exact strings a
//! live run would send.
//!
//! ⚠ The argument forms are read from the `ZMC` hardware manual's examples, not from the
//! ZBasic software manual, which this project does not hold
//! (`docs/MOTION-CONTROLLER-SELECTION.md` §14). Treat [`ZmcCommand::render`] as the
//! project's current best reading and diff it against `ZDevelop`'s terminal before trusting
//! a live run.

use core::fmt;

/// A physical axis number on the controller, `0..=3` on a `ZMC304X-1`.
///
/// ⚠ Which number is `X`, `Y1` or `Y2` is **not established**. The experiment that would
/// establish it is in `docs/MOTION-CONTROLLER-SELECTION.md` §14: with couplings open and
/// drives unpowered, turn each shaft by hand and read `MPOS` — whichever axis moves is
/// that shaft. Until that is done, see [`crate::zmc::gantry::AxisMap`], which carries the
/// mapping's provenance rather than hard-coding a guess.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct ZmcAxis(u8);

impl ZmcAxis {
    /// The four axes a `ZMC304X-1` has.
    pub const COUNT: u8 = 4;

    /// Construct an axis number, or `None` if this controller has no such axis.
    #[must_use]
    pub const fn new(n: u8) -> Option<Self> {
        if n < Self::COUNT {
            Some(Self(n))
        } else {
            None
        }
    }

    /// The axis number as the controller writes it.
    #[must_use]
    pub const fn index(self) -> u8 {
        self.0
    }
}

impl fmt::Display for ZmcAxis {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self.0)
    }
}

/// A per-axis parameter this project reads or writes by name.
///
/// Kept as an enum rather than a free string so a typo cannot reach a controller, and so
/// the set of parameters this software touches is enumerable in one place.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AxisParam {
    /// Axis type — pulse format. ⚠ Read `7` on all four axes; the code table lives in the
    /// ZBasic manual, so `7` is **reported as read, not as understood**.
    Atype,
    /// Units per pulse. Read `1`, so one unit is one command pulse and this project does
    /// its own mm conversion (see [`crate::zmc::scale`]).
    Units,
    /// Demanded position, in units. ⚠ `DPOS` advancing proves the command was accepted
    /// and **not** that a single edge left the connector.
    Dpos,
    /// Measured position, in units — only meaningful with encoder feedback wired.
    Mpos,
    /// Axis status word; `0` is no axis-level error.
    AxisStatus,
    /// Whether the axis's enable output is asserted. ⚠ Read `1` on all four.
    AxisEnable,
    /// Commanded speed, units/s.
    Speed,
    /// Acceleration, units/s².
    Accel,
    /// Deceleration, units/s².
    Decel,
    /// Forward soft limit, in units.
    FsLimit,
    /// Reverse soft limit, in units.
    RsLimit,
    /// Non-zero when the axis has no motion buffered or running.
    Idle,
}

impl AxisParam {
    /// The verb as the controller spells it.
    #[must_use]
    pub const fn verb(self) -> &'static str {
        match self {
            AxisParam::Atype => "ATYPE",
            AxisParam::Units => "UNITS",
            AxisParam::Dpos => "DPOS",
            AxisParam::Mpos => "MPOS",
            AxisParam::AxisStatus => "AXISSTATUS",
            AxisParam::AxisEnable => "AXIS_ENABLE",
            AxisParam::Speed => "SPEED",
            AxisParam::Accel => "ACCEL",
            AxisParam::Decel => "DECEL",
            AxisParam::FsLimit => "FS_LIMIT",
            AxisParam::RsLimit => "RS_LIMIT",
            AxisParam::Idle => "IDLE",
        }
    }

    /// Whether this project ever writes the parameter, or only reads it.
    ///
    /// `DPOS`, `MPOS`, `AXISSTATUS` and `IDLE` are the controller's own state. Writing
    /// `DPOS` would move the coordinate system under a plan that had already been
    /// validated against soft limits, so this grammar cannot express it.
    #[must_use]
    pub const fn is_writable(self) -> bool {
        matches!(
            self,
            AxisParam::Atype
                | AxisParam::Units
                | AxisParam::Speed
                | AxisParam::Accel
                | AxisParam::Decel
                | AxisParam::FsLimit
                | AxisParam::RsLimit
        )
    }
}

/// One command, as this project would send it.
#[derive(Debug, Clone, PartialEq)]
pub enum ZmcCommand {
    /// Read a per-axis parameter: `?DPOS(0)`.
    Query {
        /// Which parameter.
        param: AxisParam,
        /// Which axis.
        axis: ZmcAxis,
    },
    /// Write a per-axis parameter: `FS_LIMIT(0)=66000`.
    ///
    /// Refused at construction for a parameter [`AxisParam::is_writable`] rejects.
    Set {
        /// Which parameter.
        param: AxisParam,
        /// Which axis.
        axis: ZmcAxis,
        /// The value, in the parameter's own unit.
        value: f64,
    },
    /// Select the axis a subsequent motion verb applies to: `BASE(0)`.
    Base {
        /// Which axis.
        axis: ZmcAxis,
    },
    /// Absolute move on the `BASE` axis, in units: `MOVEABS(12345)`.
    MoveAbs {
        /// Target, in units (= command pulses, since `UNITS` is 1).
        units: f64,
    },
    /// Relative move on the `BASE` axis, in units: `MOVE(-500)`.
    MoveRel {
        /// Displacement, in units.
        units: f64,
    },
    /// Home the `BASE` axis in the given `DATUM` mode: `DATUM(3)`.
    ///
    /// ⚠ The mode numbers are a ZBasic table this project does not hold, so the mode is
    /// carried as the integer the commissioning engineer chose, not as a named variant
    /// this code invented.
    Datum {
        /// The `DATUM` mode number.
        mode: u8,
    },
    /// Clear buffered and current motion on the `BASE` axis: `CANCEL(2)`.
    Cancel {
        /// `CANCEL` mode — `2` clears both the current move and the buffer.
        mode: u8,
    },
    /// Decelerate every axis to a stop at once: `RAPIDSTOP(2)`.
    ///
    /// This is the stop verb. It takes no `BASE`, which is the property that matters: a
    /// stop must not depend on which axis was most recently selected.
    RapidStop {
        /// `RAPIDSTOP` mode — `2` stops all axes including buffered moves.
        mode: u8,
    },
    /// A controller-level query with no axis, e.g. `?*VERSION`.
    SystemQuery {
        /// The verb, without the leading `?`.
        verb: &'static str,
    },
}

impl ZmcCommand {
    /// A parameter write, refused for a parameter that must never be written.
    #[must_use]
    pub fn set(param: AxisParam, axis: ZmcAxis, value: f64) -> Option<Self> {
        if param.is_writable() {
            Some(ZmcCommand::Set { param, axis, value })
        } else {
            None
        }
    }

    /// Whether this command can command motion, or change a limit that bounds motion.
    ///
    /// The dry run uses it to colour its transcript, and [`ZmcConsole`] implementations
    /// that are deliberately read-only use it to refuse. A stop is **not** counted here:
    /// refusing a stop is never correct.
    #[must_use]
    pub const fn is_motive(&self) -> bool {
        match self {
            ZmcCommand::MoveAbs { .. } | ZmcCommand::MoveRel { .. } | ZmcCommand::Datum { .. } => {
                true
            }
            ZmcCommand::Set { param, .. } => {
                matches!(param, AxisParam::FsLimit | AxisParam::RsLimit | AxisParam::Atype)
            }
            ZmcCommand::Query { .. }
            | ZmcCommand::Base { .. }
            | ZmcCommand::Cancel { .. }
            | ZmcCommand::RapidStop { .. }
            | ZmcCommand::SystemQuery { .. } => false,
        }
    }

    /// Render the command as the string a console sends.
    ///
    /// Integral values are rendered without a decimal point, because `MOVEABS(1000.0)` and
    /// `MOVEABS(1000)` are not obviously the same string to a parser nobody here has read.
    #[must_use]
    pub fn render(&self) -> String {
        match self {
            ZmcCommand::Query { param, axis } => format!("?{}({axis})", param.verb()),
            ZmcCommand::Set { param, axis, value } => {
                format!("{}({axis})={}", param.verb(), render_number(*value))
            }
            ZmcCommand::Base { axis } => format!("BASE({axis})"),
            ZmcCommand::MoveAbs { units } => format!("MOVEABS({})", render_number(*units)),
            ZmcCommand::MoveRel { units } => format!("MOVE({})", render_number(*units)),
            ZmcCommand::Datum { mode } => format!("DATUM({mode})"),
            ZmcCommand::Cancel { mode } => format!("CANCEL({mode})"),
            ZmcCommand::RapidStop { mode } => format!("RAPIDSTOP({mode})"),
            ZmcCommand::SystemQuery { verb } => format!("?*{verb}"),
        }
    }
}

/// Render a value the way a controller parser is least likely to surprise us.
fn render_number(v: f64) -> String {
    if v.is_finite() && v.fract() == 0.0 && v.abs() < 1e15 {
        format!("{}", v as i64)
    } else {
        format!("{v}")
    }
}

/// Why a console call failed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ZmcConsoleError {
    /// The link to the controller failed — no reply, a closed socket, a library error.
    /// ⚠ A command that failed this way **may still have been executed**; the host cannot
    /// tell. For a move that means the position is unknown, not unchanged.
    LinkFailed {
        /// What the backend said.
        detail: String,
    },
    /// The controller replied, and the reply was not a number where one was required.
    UnparsableReply {
        /// The command that was sent.
        sent: String,
        /// What came back.
        reply: String,
    },
    /// This console refuses to command motion — a read-only backend, or a dry run that
    /// was asked for something it is not permitted to do.
    Refused {
        /// Which command was refused.
        sent: String,
        /// Why.
        reason: &'static str,
    },
}

impl fmt::Display for ZmcConsoleError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ZmcConsoleError::LinkFailed { detail } => {
                write!(f, "ZMC link failed ({detail}); the command may or may not have run")
            }
            ZmcConsoleError::UnparsableReply { sent, reply } => {
                write!(f, "ZMC reply to `{sent}` was not a number: `{reply}`")
            }
            ZmcConsoleError::Refused { sent, reason } => {
                write!(f, "ZMC console refused `{sent}`: {reason}")
            }
        }
    }
}

impl std::error::Error for ZmcConsoleError {}

/// A console that executes one ZBasic command and returns the controller's reply.
///
/// This is the whole FFI surface. The real backend wraps `ZMC_DirectCommand` from
/// `libzmotion.so` / `zmotion.dll` and is written **against the vendor headers on the
/// target host** — see this module's parent for why it is not in this crate.
pub trait ZmcConsole {
    /// Send one command; return the controller's reply with surrounding whitespace
    /// trimmed. A command with no meaningful reply returns an empty string.
    fn execute(&mut self, command: &ZmcCommand) -> Result<String, ZmcConsoleError>;

    /// Read a numeric parameter.
    ///
    /// # Errors
    /// [`ZmcConsoleError::UnparsableReply`] if the reply is not a number, and whatever
    /// [`ZmcConsole::execute`] returns otherwise.
    fn read(&mut self, param: AxisParam, axis: ZmcAxis) -> Result<f64, ZmcConsoleError> {
        let cmd = ZmcCommand::Query { param, axis };
        let reply = self.execute(&cmd)?;
        reply
            .trim()
            .parse::<f64>()
            .map_err(|_| ZmcConsoleError::UnparsableReply { sent: cmd.render(), reply })
    }

    /// Called between `IDLE` polls while waiting for a move to finish.
    ///
    /// A real backend sleeps here — a poll loop with no pause floods the controller's
    /// command socket. The simulated console advances its virtual clock when `IDLE` is
    /// read instead, so it leaves this empty and a dry run terminates immediately.
    fn settle(&mut self) {}

    /// Write a numeric parameter.
    ///
    /// # Errors
    /// [`ZmcConsoleError::Refused`] if the parameter is one this grammar never writes.
    fn write(
        &mut self,
        param: AxisParam,
        axis: ZmcAxis,
        value: f64,
    ) -> Result<(), ZmcConsoleError> {
        let cmd = ZmcCommand::set(param, axis, value).ok_or_else(|| ZmcConsoleError::Refused {
            sent: format!("{}({axis})={value}", param.verb()),
            reason: "this parameter is the controller's own state and is never written",
        })?;
        self.execute(&cmd).map(|_| ())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn axis(n: u8) -> ZmcAxis {
        ZmcAxis::new(n).expect("axis in range")
    }

    #[test]
    fn a_zmc304x_has_four_axes_and_no_fifth() {
        assert!(ZmcAxis::new(3).is_some());
        assert!(ZmcAxis::new(4).is_none());
    }

    #[test]
    fn queries_and_writes_render_as_the_manual_spells_them() {
        assert_eq!(
            ZmcCommand::Query { param: AxisParam::Dpos, axis: axis(0) }.render(),
            "?DPOS(0)"
        );
        assert_eq!(
            ZmcCommand::Set { param: AxisParam::Speed, axis: axis(2), value: 50_000.0 }.render(),
            "SPEED(2)=50000"
        );
        assert_eq!(ZmcCommand::Base { axis: axis(1) }.render(), "BASE(1)");
        assert_eq!(ZmcCommand::MoveAbs { units: -12_345.0 }.render(), "MOVEABS(-12345)");
        assert_eq!(ZmcCommand::RapidStop { mode: 2 }.render(), "RAPIDSTOP(2)");
        assert_eq!(ZmcCommand::SystemQuery { verb: "VERSION" }.render(), "?*VERSION");
    }

    #[test]
    fn the_controllers_own_state_cannot_be_written() {
        // DPOS is the one that matters: writing it would move the coordinate system under
        // a plan already checked against soft limits.
        assert!(ZmcCommand::set(AxisParam::Dpos, axis(0), 0.0).is_none());
        assert!(ZmcCommand::set(AxisParam::Mpos, axis(0), 0.0).is_none());
        assert!(ZmcCommand::set(AxisParam::AxisStatus, axis(0), 0.0).is_none());
        assert!(ZmcCommand::set(AxisParam::Speed, axis(0), 1.0).is_some());
    }

    #[test]
    fn a_stop_is_never_classified_as_motive() {
        // If a stop counted as motion, a read-only or unarmed console would refuse it.
        assert!(!ZmcCommand::RapidStop { mode: 2 }.is_motive());
        assert!(!ZmcCommand::Cancel { mode: 2 }.is_motive());
        assert!(ZmcCommand::MoveAbs { units: 1.0 }.is_motive());
        assert!(ZmcCommand::Datum { mode: 3 }.is_motive());
        // A soft limit bounds motion, so moving it is motive.
        assert!(
            ZmcCommand::Set { param: AxisParam::FsLimit, axis: axis(0), value: 1.0 }.is_motive()
        );
    }

    #[test]
    fn integral_values_render_without_a_decimal_point() {
        assert_eq!(ZmcCommand::MoveAbs { units: 1000.0 }.render(), "MOVEABS(1000)");
        assert_eq!(ZmcCommand::MoveAbs { units: 1000.5 }.render(), "MOVEABS(1000.5)");
    }
}
