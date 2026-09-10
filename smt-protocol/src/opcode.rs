//! Command identifiers and sub-IDs.
//!
//! **Live:** [`CommandId`] and [`SubId`] are the third and fourth bytes of the envelope,
//! and the new host↔firmware protocol (`smt_firmware::proto`) defines its commands on
//! them — `0x50` `STREAM_CHECKPOINT`, `0x51` `STOP`, and `0x01` `GET_STATUS`, chosen so a
//! mixed capture cannot confuse the two generations. [`CommandId::is_motion_capable`] is
//! the safety classification the decoder relies on for both.
//!
//! **Legacy record:** the five `CMD_*` constants, [`AxisSubId`] and [`ValveSubId`] come
//! from `docs/legacy-system-report.md`, which described a binary protocol the machine's
//! host link turned out not to speak (its commands are ASCII letters over UDP —
//! `docs/udp-protocol.md`). They are refuted as a description of the wire and retained
//! for traceability and for the tests that use them as arbitrary command IDs. What this
//! module was careful *not* to invent for them — a payload layout, an axis encoding —
//! stays un-invented; the questions are moot, not answered.
//!
//! The valve sub-IDs (`0x01` pick, `0x02` purge) still agree with
//! `smt_contract::pneumatic::ValveId::legacy_sub_id`, which is where that mapping lives
//! for the contract layer.

/// A one-byte command identifier, the third byte of a frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct CommandId(pub u8);

impl CommandId {
    /// `0x01` — query encoder positions, limit-switch state, and the vacuum pressure ADC.
    pub const GET_STATUS: CommandId = CommandId(0x01);
    /// `0x10` — the axis-move command.
    ///
    /// The legacy report claimed this "drives the STM32 TIM1/TIM8 PWM registers". The
    /// disassembled firmware shows otherwise: step pulses are software-toggled inside the
    /// TIM2/3/5/7/9/10 update ISRs, and TIM1/TIM8 are barely referenced. See
    /// `docs/FIRMWARE-FINDINGS.md`. The opcode number stands; the mechanism the report
    /// attached to it does not.
    pub const MOVE_AXIS: CommandId = CommandId(0x10);
    /// `0x20` — advance component tape on feeder slots 1–12.
    pub const FEEDER_TRIGGER: CommandId = CommandId(0x20);
    /// `0x30` — toggle the vacuum pick and purge blow solenoids.
    pub const VALVE_CTRL: CommandId = CommandId(0x30);
    /// `0x40` — trigger a Hikvision grab plus Halcon mark registration.
    pub const VISION_ALIGN: CommandId = CommandId(0x40);

    /// The five commands the legacy report documents.
    ///
    /// This is emphatically **not** the complete command set — it is what one
    /// reverse-engineering pass found. A capture is very likely to show commands that
    /// are not here (homing, drive enable, parameter read/write are all conspicuously
    /// absent), which is why [`CommandId`] wraps an arbitrary `u8` rather than being a
    /// closed enum. An unrecognised command must decode as an unrecognised command, not
    /// as a parse failure.
    pub const DOCUMENTED: [CommandId; 5] = [
        CommandId::GET_STATUS,
        CommandId::MOVE_AXIS,
        CommandId::FEEDER_TRIGGER,
        CommandId::VALVE_CTRL,
        CommandId::VISION_ALIGN,
    ];

    /// The legacy name, for commands the report documents.
    #[must_use]
    pub const fn documented_name(self) -> Option<&'static str> {
        match self.0 {
            0x01 => Some("CMD_GET_STATUS"),
            0x10 => Some("CMD_MOVE_AXIS"),
            0x20 => Some("CMD_FEEDER_TRIGGER"),
            0x30 => Some("CMD_VALVE_CTRL"),
            0x40 => Some("CMD_VISION_ALIGN"),
            _ => None,
        }
    }

    /// Whether this command appears in the legacy report.
    #[must_use]
    pub const fn is_documented(self) -> bool {
        self.documented_name().is_some()
    }

    /// Whether misinterpreting this command's payload could move the machine.
    ///
    /// # ⚠ Safety-relevant
    /// Used to decide which decode ambiguities are merely noisy and which are dangerous.
    /// A misframed `CMD_GET_STATUS` yields a wrong reading; a misframed `CMD_MOVE_AXIS`
    /// yields a wrong *movement*, and nothing automatic catches it — see
    /// `smt_contract::safety_state`. Anything that commands motion or actuates the
    /// pneumatics counts, including unknown commands, which are treated as motion-
    /// capable precisely because nobody knows what they do.
    #[must_use]
    pub const fn is_motion_capable(self) -> bool {
        match self.0 {
            0x01 | 0x40 => false,
            0x10 | 0x20 | 0x30 => true,
            // An unrecognised command is assumed able to move the machine. The safe
            // assumption is the pessimistic one.
            _ => true,
        }
    }
}

/// The one-byte sub-ID, the fourth byte of a frame. Its meaning depends on the command.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct SubId(pub u8);

/// Valve selection for [`CommandId::VALVE_CTRL`]. Documented by the legacy report.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum ValveSubId {
    /// `0x01` — vacuum pick valve.
    VacuumPick,
    /// `0x02` — purge blow valve.
    PurgeBlow,
}

impl ValveSubId {
    /// Interpret a sub-ID byte as a valve selection.
    #[must_use]
    pub const fn from_byte(b: u8) -> Option<ValveSubId> {
        match b {
            0x01 => Some(ValveSubId::VacuumPick),
            0x02 => Some(ValveSubId::PurgeBlow),
            _ => None,
        }
    }

    /// The wire byte.
    #[must_use]
    pub const fn to_byte(self) -> u8 {
        match self {
            ValveSubId::VacuumPick => 0x01,
            ValveSubId::PurgeBlow => 0x02,
        }
    }
}

/// The axis encoding used in [`CommandId::MOVE_AXIS`]'s sub-ID byte.
///
/// **The mapping is unknown.** The legacy report names four axes but never states which
/// byte value selects which. Three encodings are plausible and a capture will settle it
/// in seconds:
///
/// | Candidate | X | Y | Z | R |
/// |---|---|---|---|---|
/// | `ZeroBased` | 0x00 | 0x01 | 0x02 | 0x03 |
/// | `OneBased` | 0x01 | 0x02 | 0x03 | 0x04 |
/// | `AsciiLetter` | 0x58 `'X'` | 0x59 `'Y'` | 0x5A `'Z'` | 0x52 `'R'` |
///
/// This type carries the *candidate*, so that code downstream is forced to state which
/// assumption it is running under, and so a decoder configured with the wrong one fails
/// loudly rather than silently addressing the wrong axis. There is no default.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum AxisSubId {
    /// X = 0x00 … R = 0x03.
    ZeroBased,
    /// X = 0x01 … R = 0x04.
    OneBased,
    /// The ASCII letter of the axis.
    AsciiLetter,
}

/// The four motion axes, as this protocol addresses them.
///
/// Mirrors `smt_contract::physical_parameter::AxisId` without depending on it — this
/// crate must stay `no_std` for firmware. The host-side transport layer maps between
/// the two.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Axis {
    /// Horizontal gantry travel.
    X,
    /// Cross gantry travel.
    Y,
    /// Nozzle vertical drive.
    Z,
    /// Nozzle rotation.
    R,
}

impl Axis {
    /// All four, in a stable order.
    pub const ALL: [Axis; 4] = [Axis::X, Axis::Y, Axis::Z, Axis::R];
}

impl AxisSubId {
    /// Every candidate encoding, for a capture to choose between.
    pub const ALL_CANDIDATES: [AxisSubId; 3] =
        [AxisSubId::ZeroBased, AxisSubId::OneBased, AxisSubId::AsciiLetter];

    /// Short name for reports.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            AxisSubId::ZeroBased => "zero-based",
            AxisSubId::OneBased => "one-based",
            AxisSubId::AsciiLetter => "ascii-letter",
        }
    }

    /// The sub-ID byte this encoding uses for `axis`.
    #[must_use]
    pub const fn encode(self, axis: Axis) -> u8 {
        match (self, axis) {
            (AxisSubId::ZeroBased, Axis::X) => 0x00,
            (AxisSubId::ZeroBased, Axis::Y) => 0x01,
            (AxisSubId::ZeroBased, Axis::Z) => 0x02,
            (AxisSubId::ZeroBased, Axis::R) => 0x03,
            (AxisSubId::OneBased, Axis::X) => 0x01,
            (AxisSubId::OneBased, Axis::Y) => 0x02,
            (AxisSubId::OneBased, Axis::Z) => 0x03,
            (AxisSubId::OneBased, Axis::R) => 0x04,
            (AxisSubId::AsciiLetter, Axis::X) => b'X',
            (AxisSubId::AsciiLetter, Axis::Y) => b'Y',
            (AxisSubId::AsciiLetter, Axis::Z) => b'Z',
            (AxisSubId::AsciiLetter, Axis::R) => b'R',
        }
    }

    /// Which axis a sub-ID byte selects under this encoding, if any.
    #[must_use]
    pub fn decode(self, byte: u8) -> Option<Axis> {
        Axis::ALL.into_iter().find(|axis| self.encode(*axis) == byte)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn documented_opcodes_match_the_legacy_report() {
        assert_eq!(CommandId::GET_STATUS.0, 0x01);
        assert_eq!(CommandId::MOVE_AXIS.0, 0x10);
        assert_eq!(CommandId::FEEDER_TRIGGER.0, 0x20);
        assert_eq!(CommandId::VALVE_CTRL.0, 0x30);
        assert_eq!(CommandId::VISION_ALIGN.0, 0x40);
        for c in CommandId::DOCUMENTED {
            assert!(c.is_documented());
        }
    }

    #[test]
    fn an_unknown_command_is_not_a_parse_failure_but_is_assumed_dangerous() {
        let unknown = CommandId(0x77);
        assert!(!unknown.is_documented());
        assert_eq!(unknown.documented_name(), None);
        assert!(
            unknown.is_motion_capable(),
            "an unrecognised command must be assumed able to move the machine"
        );
    }

    #[test]
    fn read_only_commands_are_not_motion_capable() {
        assert!(!CommandId::GET_STATUS.is_motion_capable());
        assert!(!CommandId::VISION_ALIGN.is_motion_capable());
        assert!(CommandId::MOVE_AXIS.is_motion_capable());
        assert!(CommandId::VALVE_CTRL.is_motion_capable());
        assert!(CommandId::FEEDER_TRIGGER.is_motion_capable());
    }

    #[test]
    fn valve_sub_ids_round_trip_and_reject_others() {
        for v in [ValveSubId::VacuumPick, ValveSubId::PurgeBlow] {
            assert_eq!(ValveSubId::from_byte(v.to_byte()), Some(v));
        }
        assert_eq!(ValveSubId::from_byte(0x00), None);
        assert_eq!(ValveSubId::from_byte(0x03), None);
    }

    #[test]
    fn every_axis_encoding_round_trips_within_itself() {
        for encoding in AxisSubId::ALL_CANDIDATES {
            for axis in Axis::ALL {
                assert_eq!(encoding.decode(encoding.encode(axis)), Some(axis), "{encoding:?}");
            }
        }
    }

    #[test]
    fn the_axis_encodings_genuinely_disagree() {
        // If they agreed, the ambiguity would be harmless. They do not: byte 0x01 is
        // axis X under one encoding and axis Y under another, so guessing wrong
        // addresses the wrong axis rather than failing.
        assert_eq!(AxisSubId::OneBased.decode(0x01), Some(Axis::X));
        assert_eq!(AxisSubId::ZeroBased.decode(0x01), Some(Axis::Y));
        assert_eq!(AxisSubId::AsciiLetter.decode(0x01), None);
    }
}
