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
    /// Non-zero when the axis has no motion buffered or running. Reads `0` while moving
    /// and `-1` when motion has ended, and is read-only.
    Idle,
    /// Crawl speed for the second phase of homing, units/s.
    ///
    /// `SPEED` finds the datum switch quickly; `CREEP` is the small speed the axis then
    /// crawls at to land on the zero point precisely.
    Creep,
    /// Which controller input carries the datum (home) switch.
    DatumIn,
    /// Which controller input carries the **forward** travel limit switch.
    ///
    /// ⚠ This is how the `ZMC` is made to enforce a travel limit at all. `docs/HARDWARE-FINDINGS.md`
    /// §11.5: the switches must reach the controller's inputs and something must act on
    /// them. Setting this is the "something"; the wiring is not ours to do.
    FwdIn,
    /// Which controller input carries the **reverse** travel limit switch. See
    /// [`AxisParam::FwdIn`].
    RevIn,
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
            AxisParam::Creep => "CREEP",
            AxisParam::DatumIn => "DATUM_IN",
            AxisParam::FwdIn => "FWD_IN",
            AxisParam::RevIn => "REV_IN",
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
                | AxisParam::Creep
                | AxisParam::DatumIn
                | AxisParam::FwdIn
                | AxisParam::RevIn
        )
    }
}

/// The `ATYPE` value table, named.
///
/// ✓ **Closed 2026-10-05.** This project read `ATYPE = 7` off the controller on
/// 2026-09-21 and `docs/MOTION-CONTROLLER-SELECTION.md` §14 recorded it as *"reported as
/// read, not as understood"*, because the value table lives in the ZBasic manual. The
/// table is now sourced from Zmotion's own published documentation (see
/// `docs/zmc-motion.md` for the provenance, which is **not** the manual PDF in hand):
///
/// | value | meaning |
/// |---|---|
/// | `0` | virtual axis — no output |
/// | `1` | pulse + direction, **no** feedback |
/// | `2` | analogue-voltage servo |
/// | `3` | quadrature encoder input |
/// | `4` | pulse + direction output **with quadrature encoder** feedback |
/// | `5` | pulse + direction output with pulse/direction encoder feedback |
/// | `6` | pulse/direction-method encoder input |
/// | **`7`** | **pulse + direction output with `EZ` (Z-phase index) input** |
///
/// ✓✓ So the gloss was right about the pulse format, and `7` carries something the gloss
/// missed: the `EZ` index input. Z-signal homing requires `ATYPE` `4` or `7`, so **this
/// machine's as-found value is the one that permits the precise homing modes** — see
/// [`DatumMode`]. That closes `docs/HARDWARE-FINDINGS.md` §15.7's conditional.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AxisType {
    /// `0` — a virtual axis. Moves a coordinate and emits nothing.
    Virtual,
    /// `1` — pulse + direction, no feedback of any kind.
    PulseDir,
    /// `2` — analogue-voltage servo.
    AnalogueServo,
    /// `3` — quadrature encoder input only.
    QuadratureEncoderIn,
    /// `4` — pulse + direction out, quadrature encoder in.
    PulseDirWithQuadratureEncoder,
    /// `5` — pulse + direction out, pulse/direction encoder in.
    PulseDirWithPulseDirEncoder,
    /// `6` — pulse/direction-method encoder input only.
    PulseDirEncoderIn,
    /// `7` — pulse + direction out, with the `EZ` Z-phase index input. **This machine.**
    PulseDirWithIndex,
    /// A value this table does not name — a bus axis (`50`–`52` RTEX, `65`–`67`
    /// EtherCAT) or something newer.
    ///
    /// ⚠ Carried as data rather than rejected: an unrecognised `ATYPE` is a fact about
    /// the controller, and refusing to represent it would make a report claim the axis is
    /// something it is not.
    Other(i32),
}

impl AxisType {
    /// Decode an `ATYPE` reading.
    #[must_use]
    pub const fn from_code(code: i32) -> Self {
        match code {
            0 => AxisType::Virtual,
            1 => AxisType::PulseDir,
            2 => AxisType::AnalogueServo,
            3 => AxisType::QuadratureEncoderIn,
            4 => AxisType::PulseDirWithQuadratureEncoder,
            5 => AxisType::PulseDirWithPulseDirEncoder,
            6 => AxisType::PulseDirEncoderIn,
            7 => AxisType::PulseDirWithIndex,
            other => AxisType::Other(other),
        }
    }

    /// Whether this axis type emits a pulse + direction train at all.
    ///
    /// ⚠ The question §15.6 raised: *an `ATYPE` that selects the wrong pulse format moves
    /// a motor in a way nobody predicted.* An axis wired to a Delta in `PT` mode
    /// (`P1-01 = 0`, `P1-00 = 2`) must be one of these.
    #[must_use]
    pub const fn emits_pulse_direction(self) -> bool {
        matches!(
            self,
            AxisType::PulseDir
                | AxisType::PulseDirWithQuadratureEncoder
                | AxisType::PulseDirWithPulseDirEncoder
                | AxisType::PulseDirWithIndex
        )
    }

    /// Whether the axis has an index or encoder input, which the Z-signal homing modes
    /// need (`ATYPE` `4` or `7`).
    #[must_use]
    pub const fn has_index_input(self) -> bool {
        matches!(self, AxisType::PulseDirWithQuadratureEncoder | AxisType::PulseDirWithIndex)
    }

    /// A line for the operator report.
    #[must_use]
    pub const fn describe(self) -> &'static str {
        match self {
            AxisType::Virtual => "virtual axis — emits no pulses",
            AxisType::PulseDir => "pulse + direction, no feedback",
            AxisType::AnalogueServo => "analogue-voltage servo",
            AxisType::QuadratureEncoderIn => "quadrature encoder input only",
            AxisType::PulseDirWithQuadratureEncoder => {
                "pulse + direction out, quadrature encoder in"
            }
            AxisType::PulseDirWithPulseDirEncoder => {
                "pulse + direction out, pulse/direction encoder in"
            }
            AxisType::PulseDirEncoderIn => "pulse/direction-method encoder input only",
            AxisType::PulseDirWithIndex => "pulse + direction out, with EZ index input",
            AxisType::Other(_) => "a bus or unrecognised axis type, not a pulse axis",
        }
    }
}

/// A `DATUM` homing mode.
///
/// `DATUM(mode)` homes **one** axis, so a gantry needs one call per axis — which is what
/// `crate::zmc::gantry::Gantry::home` does. On completion the axis's `DPOS` is zeroed.
///
/// ⚠ Only the modes this project can justify are named. The datum switch is mapped by
/// [`AxisParam::DatumIn`] and the travel limits by [`AxisParam::FwdIn`] /
/// [`AxisParam::RevIn`]; a mode that needs a switch no input carries will not find one.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DatumMode {
    /// `1` — crawl **forward** at `CREEP` until the `Z` signal appears, then stop and zero.
    /// Needs an index input ([`AxisType::has_index_input`]).
    IndexOnlyForward,
    /// `2` — the same, **reverse**.
    IndexOnlyReverse,
    /// `5` — ✓ **the precise one, and Zmotion's own recommendation.** Run forward at
    /// `SPEED` to the datum switch, decelerate, reverse at `CREEP` until the `Z` signal
    /// appears, stop there and zero. Needs both a datum switch and an index input.
    SwitchThenIndexForward,
    /// `6` — the same, **reverse**. For an axis that homes toward its negative end, which
    /// is what this machine's `-660` / `-430` envelope implies.
    SwitchThenIndexReverse,
    /// A mode number the commissioning engineer chose that this enum does not name.
    ///
    /// ⚠ Carried as the integer rather than refused: the table has modes this project has
    /// no use for, and inventing a variant for each would be guessing at their behaviour.
    Other(u8),
}

impl DatumMode {
    /// The mode number as `DATUM` takes it.
    #[must_use]
    pub const fn code(self) -> u8 {
        match self {
            DatumMode::IndexOnlyForward => 1,
            DatumMode::IndexOnlyReverse => 2,
            DatumMode::SwitchThenIndexForward => 5,
            DatumMode::SwitchThenIndexReverse => 6,
            DatumMode::Other(n) => n,
        }
    }

    /// Whether this mode reads the `Z` signal, and so needs `ATYPE` `4` or `7`.
    ///
    /// `Other` answers `false`: "this project does not know" must not become "yes".
    #[must_use]
    pub const fn needs_index_input(self) -> bool {
        matches!(
            self,
            DatumMode::IndexOnlyForward
                | DatumMode::IndexOnlyReverse
                | DatumMode::SwitchThenIndexForward
                | DatumMode::SwitchThenIndexReverse
        )
    }

    /// Whether this mode needs a datum switch wired to [`AxisParam::DatumIn`].
    #[must_use]
    pub const fn needs_datum_switch(self) -> bool {
        matches!(self, DatumMode::SwitchThenIndexForward | DatumMode::SwitchThenIndexReverse)
    }
}

/// A `CANCEL` / `RAPIDSTOP` mode. Both verbs take the same four.
///
/// `CANCEL` applies to the `BASE` axis or axis group; `RAPIDSTOP` applies to **every**
/// axis, which is why it is the stop verb here — a stop must not depend on which axis was
/// most recently selected.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StopMode {
    /// `0` — cancel the current move; buffered moves continue to be taken.
    CurrentOnly,
    /// `1` — cancel the buffer; the current move runs to completion.
    BufferOnly,
    /// `2` — ✓ cancel current **and** buffered motion; the axis decelerates and stops.
    /// This is what a software stop means.
    CurrentAndBuffer,
    /// `3` — interrupt the pulse train immediately, with no deceleration.
    ///
    /// ⚠⚠ Not used by this project's stop. Stopping a servo-driven gantry by cutting
    /// pulses mid-move abandons the deceleration ramp: the drive is left holding a
    /// position error at whatever speed the axis was doing, and the mechanics absorb it.
    /// `CurrentAndBuffer` is the stop that decelerates. Named so the distinction is on
    /// the record, not so it can be reached casually.
    AbortPulsesImmediately,
}

impl StopMode {
    /// The mode number as the verb takes it.
    #[must_use]
    pub const fn code(self) -> u8 {
        match self {
            StopMode::CurrentOnly => 0,
            StopMode::BufferOnly => 1,
            StopMode::CurrentAndBuffer => 2,
            StopMode::AbortPulsesImmediately => 3,
        }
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
    /// Home the `BASE` axis in the given `DATUM` mode: `DATUM(5)`.
    Datum {
        /// The homing mode.
        mode: DatumMode,
    },
    /// Clear motion on the `BASE` axis: `CANCEL(2)`.
    Cancel {
        /// Which motion to clear.
        mode: StopMode,
    },
    /// Decelerate every axis to a stop at once: `RAPIDSTOP(2)`.
    ///
    /// This is the stop verb. It takes no `BASE`, which is the property that matters: a
    /// stop must not depend on which axis was most recently selected.
    RapidStop {
        /// Which motion to stop. [`StopMode::CurrentAndBuffer`] is the one that
        /// decelerates.
        mode: StopMode,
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
            ZmcCommand::Datum { mode } => format!("DATUM({})", mode.code()),
            ZmcCommand::Cancel { mode } => format!("CANCEL({})", mode.code()),
            ZmcCommand::RapidStop { mode } => format!("RAPIDSTOP({})", mode.code()),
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
        assert_eq!(
            ZmcCommand::RapidStop { mode: StopMode::CurrentAndBuffer }.render(),
            "RAPIDSTOP(2)"
        );
        assert_eq!(
            ZmcCommand::Datum { mode: DatumMode::SwitchThenIndexReverse }.render(),
            "DATUM(6)"
        );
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
        assert!(!ZmcCommand::RapidStop { mode: StopMode::CurrentAndBuffer }.is_motive());
        assert!(!ZmcCommand::Cancel { mode: StopMode::CurrentAndBuffer }.is_motive());
        assert!(ZmcCommand::MoveAbs { units: 1.0 }.is_motive());
        assert!(ZmcCommand::Datum { mode: DatumMode::SwitchThenIndexForward }.is_motive());
        // A soft limit bounds motion, so moving it is motive.
        assert!(
            ZmcCommand::Set { param: AxisParam::FsLimit, axis: axis(0), value: 1.0 }.is_motive()
        );
    }

    #[test]
    fn atype_7_is_pulse_direction_with_an_index_input() {
        // The value this controller was found holding, and the gloss it was recorded
        // under. The pulse half was right; the EZ input is what the gloss missed.
        let t = AxisType::from_code(7);
        assert_eq!(t, AxisType::PulseDirWithIndex);
        assert!(t.emits_pulse_direction(), "7 must drive a Delta in PT mode");
        assert!(t.has_index_input(), "7 is what permits the Z-signal homing modes");
    }

    #[test]
    fn the_axis_types_that_cannot_drive_a_pt_mode_delta_say_so() {
        for code in [0, 2, 3, 6] {
            assert!(
                !AxisType::from_code(code).emits_pulse_direction(),
                "ATYPE {code} was treated as a pulse axis"
            );
        }
        for code in [1, 4, 5, 7] {
            assert!(AxisType::from_code(code).emits_pulse_direction());
        }
    }

    #[test]
    fn a_bus_axis_type_is_carried_as_data_rather_than_rejected() {
        assert_eq!(AxisType::from_code(65), AxisType::Other(65));
        assert!(!AxisType::from_code(65).emits_pulse_direction());
        assert!(!AxisType::from_code(65).has_index_input());
    }

    #[test]
    fn only_atype_4_and_7_carry_the_index_the_z_homing_modes_need() {
        assert!(AxisType::from_code(4).has_index_input());
        assert!(AxisType::from_code(7).has_index_input());
        for code in [0, 1, 2, 3, 5, 6] {
            assert!(!AxisType::from_code(code).has_index_input(), "ATYPE {code}");
        }
    }

    #[test]
    fn a_homing_mode_this_project_does_not_name_claims_nothing() {
        // "Unknown" must not read as "needs no index" in a way that lets an unsuitable
        // ATYPE through a check — it reads as "no claim", which is why it answers false
        // to both and is reported rather than validated.
        let m = DatumMode::Other(9);
        assert_eq!(m.code(), 9);
        assert!(!m.needs_index_input());
        assert!(!m.needs_datum_switch());
    }

    #[test]
    fn the_recommended_homing_mode_needs_both_a_switch_and_an_index() {
        let m = DatumMode::SwitchThenIndexReverse;
        assert_eq!(m.code(), 6);
        assert!(m.needs_index_input());
        assert!(m.needs_datum_switch());
        // The index-only modes need no switch.
        assert!(!DatumMode::IndexOnlyReverse.needs_datum_switch());
        assert!(DatumMode::IndexOnlyReverse.needs_index_input());
    }

    #[test]
    fn the_stop_this_project_sends_is_the_one_that_decelerates() {
        assert_eq!(StopMode::CurrentAndBuffer.code(), 2);
        // Mode 3 abandons the ramp. It exists in the enum to be named, not used.
        assert_eq!(StopMode::AbortPulsesImmediately.code(), 3);
    }

    #[test]
    fn the_homing_and_limit_inputs_are_writable_and_idle_is_not() {
        for p in [AxisParam::Creep, AxisParam::DatumIn, AxisParam::FwdIn, AxisParam::RevIn] {
            assert!(p.is_writable(), "{} must be settable", p.verb());
        }
        assert!(!AxisParam::Idle.is_writable());
    }

    #[test]
    fn integral_values_render_without_a_decimal_point() {
        assert_eq!(ZmcCommand::MoveAbs { units: 1000.0 }.render(), "MOVEABS(1000)");
        assert_eq!(ZmcCommand::MoveAbs { units: 1000.5 }.render(), "MOVEABS(1000.5)");
    }
}
