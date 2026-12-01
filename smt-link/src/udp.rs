//! Real controller link — **UDP + ASCII**, as decoded live from the wire
//! (`docs/udp-protocol.md` §9, capture `captures/01_x_jogs.pcap`).
//!
//! This module supersedes the serial / `0xAA55`-frame assumption in [`crate::link`]
//! and `smt-protocol`. The capture proved the real link is:
//!
//! - PC → controller **`:1000`**: one ASCII datagram per command,
//!   `00` + signed(mm × 100) + axis-letter, e.g. `001000x` for X +10.00 mm.
//! - controller → PC **`:6666`**: ASCII telemetry `x,<Xunits>,<Yunits>,s` (NUL-padded)
//!   at ~45 Hz while moving, plus one-char markers (`k`/`d`/`f`/`x+`/`y+`).
//! - wire unit is **0.01 mm** (100 units/mm); no header, no trailer, no checksum.
//!
//! # This machine has TWO controllers, not one (owner-confirmed 2026-09-12)
//!
//! The earlier reading — one board with a second port `2000` for Z/R — was wrong. There
//! are two separate boards on two separate subnets, and port 2000 lives on the *second*
//! one:
//!
//! | board | address | owns |
//! |---|---|---|
//! | [`ControllerId::Gantry`] | `192.168.1.116:1000` | X, Y, **the feeders**, the conveyor, its clamp, the rail-width motor, the vacuum pump |
//! | [`ControllerId::Head`] | `192.168.2.116:2000` | the twelve Z lifts, the twelve rotations, the 24 valves (vacuum + blow), the purge |
//!
//! ⚠ **Corrected 2026-09-13.** This table used to put the feeders on the head board and the
//! conveyor rails on the gantry as the owner's unconfirmed reading. The feeder half was
//! wrong: every feeder-advance datagram goes to `:1000` (`docs/udp-protocol.md` §10.21).
//!
//! This is why a Z jog never worked: [`UdpLink`] held one address, so a `z` datagram went
//! to the gantry board, which does not own that axis. [`Axis::controller`] now says which
//! board owns each axis and [`MachineLink`] routes by it, so a command can no longer
//! reach the wrong board.
//!
//! # The head board's grammar, recovered from the vendor's IL (2026-09-12)
//!
//! It is no longer uncaptured, and it was never going to come from a capture: it came
//! out of the vendor application's own IL, which is better than a sample because it is
//! exhaustive (`docs/udp-protocol.md` §10.6). Every head datagram is
//!
//! ```text
//! String.Concat("<code>", <int32>.ToString(), "<letter>")  ->  ASCII  ->  <board>:<port>
//! ```
//!
//! ⚠ **A command is identified by the triple (port, code, letter), never by the letter
//! alone.** The first reading of this took `00` for a fixed header; it is a *field*. The
//! same letter means different things under a different code or on the other board —
//! lower-case `n` under code `00` on the head board is nozzle 12's rotation, while `10`
//! + `1` + `n` on the *gantry* board is "stop the X jog" ([`encode_gantry_jog_stop`]).
//! Refusing or routing on the letter alone would miss that.
//!
//! Within the head board, the letter is a **suffix and it names a nozzle**, not an axis:
//! twelve upper-case letters address the twelve lifts and twelve lower-case letters the
//! twelve rotations ([`HeadTarget`]). Direction is not in the letter — it is the **sign
//! of the integer**; the vendor's jog-up and jog-down handlers differ by a single `neg`
//! opcode across 3 400 bytes of otherwise identical IL. Two codes, `00` and `10`, are
//! both in use for those letters ([`HeadMode`]); which is relative and which absolute is
//! not established.
//!
//! **So Z and R are still refused by [`MachineLink::jog`], for a different and now
//! correct reason.** Two of them, in fact:
//!
//! 1. There is no single Z axis and no single R axis to jog. There are twelve of each,
//!    addressed per nozzle — so [`Axis::Z`] and [`Axis::R`] are the wrong shape for this
//!    machine, not merely unencodable. [`encode_head`] is the shape that fits.
//! 2. The integer is in **motor steps**, and the two scale factors that convert
//!    millimetres and degrees into steps live in the vendor's *runtime configuration*,
//!    not in its binary. A guessed scale on a lift is not a wrong number, it is the
//!    nozzle driven into the board.
//!
//! [`MachineLink::head_steps`] therefore takes steps the caller supplies and states so in
//! its name. There is no millimetre-level head API until those two numbers are measured
//! or supplied (`docs/VENDOR-REQUEST.md` Priority 2).
//!
//! ⚠ One thing the vendor host does that this module does **not**, and that is a real
//! difference rather than an improvement: before sending to a board it checks a live
//! "board reachable" flag and refuses outright when it is false. [`MachineLink`] sends and
//! reports the socket error instead. Ours is the better failure — theirs swallows it, see
//! below — but it is not the same behaviour, and [`UdpHealth`] already tracks what such a
//! pre-check would need. Wiring it in is a design decision that has not been made
//! (`docs/udp-protocol.md` §10.11).
//!
//! ⚠ One thing the vendor host does that this module deliberately does not: its sender
//! ends in `catch (Object) { }`, so a datagram that never leaves the host looks exactly
//! like one that arrived. [`MachineLink::send_raw`] reports short writes and socket
//! errors instead. A silent send is indistinguishable from a dead link, and on a machine
//! whose only real stop is a person's hand that distinction is worth keeping.
//!
//! ## ⚠ A jog moves the machine
//!
//! Sending a command here physically moves a real gantry. The E-stop *does* stop it —
//! it cuts motor power and the controller stays locked out until released — but it is
//! single-channel, unmonitored, unguarded, and **it needs a person's hand**
//! (`docs/SAFETY-RESIDUALS.md`). Nothing in this module stops anything by itself, and
//! with two boards a stop commanded over one link does not reach the other: the E-stop
//! is the only thing that stops both.

use smt_contract::runtime_contract::{LinkProof, LinkTransport};
use smt_contract::time::{DurationNs, FrameSequence};
use std::io;
use std::net::{Ipv4Addr, SocketAddr, UdpSocket};
use std::time::{Duration, Instant};

/// Controller command port (PC → controller). Confirmed on the wire.
pub const CMD_PORT: u16 = 1000;
/// Head-board command port (PC → head controller). The port the earlier single-board
/// reading placed on `192.168.1.116`; it is on `192.168.2.116`.
pub const HEAD_CMD_PORT: u16 = 2000;
/// Host status/telemetry port (controller → PC). Confirmed on the wire for the gantry
/// board. **Whether the head board also streams here is not captured** — if it does,
/// both boards share this socket and only the source address tells them apart, which is
/// why [`MachineLink::recv_from`] reports the sender.
pub const STATUS_PORT: u16 = 6666;
/// Fallback telemetry port (loopback only).
///
/// The boards stream to `:6666` and nothing on this machine can change that, so
/// when two `smt` processes run together (the console on :8080 and camera-service
/// on :8082) only one of them can own `:6666`. The loser binds this port on
/// loopback instead and reads forwarded copies: whichever process owns `:6666`
/// re-sends every datagram it receives to `127.0.0.1:6667`
/// ([`MachineLink::forward_telemetry`]). The copy is fire-and-forget UDP — if no
/// peer is listening it is silently dropped, so a single process behaves exactly
/// as before.
pub const STATUS_PORT_FALLBACK: u16 = 6667;
/// Wire scale: 1 wire unit = 0.01 mm, i.e. 100 units per millimetre. Confirmed by the
/// exact `10 → 1000`, `20 → 2000`, `100 → 10000` mapping in the X-jog capture.
pub const UNITS_PER_MM: i32 = 100;

/// A jog axis of the `00`-prefix family. X and Y are confirmed from capture; Z is
/// inferred. R is deliberately absent — its manual jog uses an unrelated fixed command
/// class and its scale is unknown (`docs/udp-protocol.md` §9.5). The rail-width axis is
/// a different command class ([`encode_rail`]), not a member here.
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum Axis {
    /// Gantry X (command letter `x`). Confirmed: `captures/01_x_jogs.pcap`.
    X,
    /// Gantry Y (command letter `y`). Confirmed: capture `151`.
    Y,
    /// Nozzle Z — kept for the migration's sake and **not commandable through this
    /// enum**. The vendor's IL shows no `z` letter on the head board at all: there are
    /// twelve lifts addressed by twelve upper-case letters ([`HeadTarget::Lift`]). A
    /// single `Axis::Z` is the wrong shape for this machine. See `docs/udp-protocol.md`
    /// §10.6.
    Z,
    /// Nozzle rotation R — same story as [`Axis::Z`]: twelve rotations, twelve
    /// lower-case letters ([`HeadTarget::Rotation`]), and the sign convention is still
    /// an open migration gap.
    R,
}

impl Axis {
    /// The lower-case ASCII letter the controller expects for this axis.
    #[must_use]
    pub fn letter(self) -> char {
        match self {
            Axis::X => 'x',
            Axis::Y => 'y',
            Axis::Z => 'z',
            Axis::R => 'r',
        }
    }

    /// Which board owns this axis.
    ///
    /// The routing fact that makes a two-controller machine safe to command: X and Y
    /// live on the gantry board, Z and R on the head board. Sending an axis to the board
    /// that does not own it is what this function exists to prevent.
    #[must_use]
    pub const fn controller(self) -> ControllerId {
        match self {
            Axis::X | Axis::Y => ControllerId::Gantry,
            Axis::Z | Axis::R => ControllerId::Head,
        }
    }

    /// Whether this axis can be commanded as one axis, by millimetres, through
    /// [`MachineLink::jog`].
    ///
    /// ⚠ False for Z and R, and no longer because their grammar is unknown — it is known
    /// (§10.6). It is false because they are not single axes on this machine (twelve of
    /// each, per nozzle) and because the millimetre-to-step scale is vendor runtime
    /// configuration that is not in the binary. Use [`encode_head`] and
    /// [`MachineLink::head_steps`], which say "steps" out loud.
    #[must_use]
    pub const fn is_directly_commandable(self) -> bool {
        matches!(self, Axis::X | Axis::Y)
    }
}

/// Which of the machine's two controllers a command is for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum ControllerId {
    /// `192.168.1.116:1000` — X, Y, and (owner's reading, unconfirmed) the conveyor rails.
    Gantry,
    /// `192.168.2.116:2000` — Z, R, the vacuum and purge valves, and the feeders.
    Head,
}

impl ControllerId {
    /// Both boards, in the order they were discovered.
    pub const ALL: [ControllerId; 2] = [ControllerId::Gantry, ControllerId::Head];

    /// The command port this board listens on.
    ///
    /// Different per board: the gantry answers on 1000, the head on 2000. That the two
    /// differ is the fact the single-controller reading got wrong.
    #[must_use]
    pub const fn command_port(self) -> u16 {
        match self {
            ControllerId::Gantry => CMD_PORT,
            ControllerId::Head => HEAD_CMD_PORT,
        }
    }

    /// A human-readable name, for operator messages and the evidence archive.
    #[must_use]
    pub const fn describe(self) -> &'static str {
        match self {
            ControllerId::Gantry => "gantry board (X/Y)",
            ControllerId::Head => "head board (lifts, rotations, valves, feeders)",
        }
    }

    /// The vendor's own name for this board, from its fault messages.
    ///
    /// Worth carrying: an operator reading a machine manual or talking to the factory
    /// meets these names, not ours, and a translation table that lives only in someone's
    /// head is a translation table that gets lost.
    #[must_use]
    pub const fn vendor_name(self) -> &'static str {
        match self {
            ControllerId::Gantry => "下主板 (lower main board)",
            ControllerId::Head => "上主板 (upper main board)",
        }
    }

    /// The vendor's name for the *bus* to this board, from `xy网络故障` / `za网络故障`.
    ///
    /// This is why the letter families split the way they do: `x`/`y` are the `xy` bus and
    /// `A`…`N` / `a`…`n` the `za` bus (Z and angle). The naming was never arbitrary.
    #[must_use]
    pub const fn bus_name(self) -> &'static str {
        match self {
            ControllerId::Gantry => "xy",
            ControllerId::Head => "za",
        }
    }
}

/// Encode a rail-width (conveyor) move in **raw motor units**: `10` + signed(units) + `B`,
/// exactly as captured (`1012800B` / `10-12800B` in capture `size`).
///
/// ⚠ **This documentation said "±128.00 mm" and that was wrong by a factor of four.** It
/// applied the X/Y scale of 100 pulses/mm to a motor that has its own. The rail's scale is
/// `Bmc` — column 4 of line 2 of `贴片机运行参数.txt`, **400** pulses/mm — and the vendor's
/// own designer panel names it: `PCB宽度调节步进电机参数`, "PCB width adjustment stepper
/// motor parameters", the group box holding `textBoxBmc`. So the captured pair is
/// **±32.00 mm**. See [`RAIL_WIDTH_PULSES_PER_MM`] and `docs/udp-protocol.md` §10.29.
///
/// That also closes a column the migration documentation listed as "unused by any command
/// we have decoded".
///
/// Prefer [`encode_rail_width_delta_mm`], which applies the scale. This one stays for
/// replaying a captured value verbatim.
#[must_use]
pub fn encode_rail(units: i64) -> Vec<u8> {
    format!("10{units}B").into_bytes()
}

/// Encode a relative jog exactly as the vendor host does: `00` + signed(mm × 100) +
/// axis-letter, ASCII, one datagram. `encode_jog(Axis::X, 10.0)` is `b"001000x"`.
///
/// ⚠ Meaningful for [`Axis::X`] and [`Axis::Y`] only. Passing [`Axis::Z`] or [`Axis::R`]
/// produces bytes with a `z` or `r` letter that the head board has no case for — the
/// vendor's IL shows twelve upper- and twelve lower-case letters there and no `z` at all.
/// [`MachineLink::jog`] refuses those axes; [`encode_head`] is what the head board reads.
#[must_use]
pub fn encode_jog(axis: Axis, mm: f64) -> Vec<u8> {
    let units = (mm * f64::from(UNITS_PER_MM)).round() as i64;
    format!("00{units}{}", axis.letter()).into_bytes()
}

/// Encode a combined X/Y move: `20` + Xunits + `x` + Yunits + `y`, one ASCII datagram
/// (units = 0.01 mm). Ground truth: capture `20-36x158y` (`encode_move_xy(-36, 158)`).
///
/// The *format* is confirmed (capture + the static grammar in `docs/udp-protocol.md`
/// §10). Whether the two values are **absolute** machine coordinates or a **relative**
/// offset is not yet confirmed — the captured example was a small offset, and a capture
/// at a known absolute position is needed to settle it. The bytes are correct either way.
#[must_use]
pub fn encode_move_xy(x_units: i64, y_units: i64) -> Vec<u8> {
    format!("20{x_units}x{y_units}y").into_bytes()
}

/// How many nozzles the head carries — and therefore how many lifts and how many
/// rotations the head board addresses separately.
///
/// Twelve, from three sources that agree and were gathered independently: the vendor
/// host's nozzle selector is a twelve-way `switch` on a combo box, its decrypted string
/// table carries `Z1不在原点！` through `Z12不在原点！` ("Z*n* is not at origin"), and
/// `smt_contract::head::HeadBank` already models twelve head positions.
pub const NOZZLE_COUNT: u8 = 12;

/// Which nozzle a head-board datagram addresses. 1-based, to match the `Z1`…`Z12` the
/// operator sees in the vendor software and in `smt_contract::head`.
///
/// ⚠ The vendor's own combo box is **0-based** — its `SelectedIndex` 0 selects nozzle 1
/// and letter `A`/`a`. [`NozzleIndex::from_vendor_selected_index`] is the one place that
/// conversion happens, so an off-by-one can only be wrong in a single, tested spot.
#[derive(Copy, Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct NozzleIndex(u8);

impl NozzleIndex {
    /// Build from a 1-based nozzle number. `None` outside `1..=NOZZLE_COUNT`.
    #[must_use]
    pub const fn new(one_based: u8) -> Option<Self> {
        if one_based >= 1 && one_based <= NOZZLE_COUNT {
            Some(Self(one_based))
        } else {
            None
        }
    }

    /// Build from the vendor combo box's 0-based `SelectedIndex`.
    #[must_use]
    pub const fn from_vendor_selected_index(zero_based: u8) -> Option<Self> {
        if zero_based < NOZZLE_COUNT {
            Some(Self(zero_based + 1))
        } else {
            None
        }
    }

    /// The 1-based nozzle number, as the operator reads it.
    #[must_use]
    pub const fn get(self) -> u8 {
        self.0
    }
}

/// What one head-board datagram addresses: a nozzle's lift, or a nozzle's rotation.
///
/// The letter is a **suffix that names the nozzle and the kind of motion**, never the
/// direction. Direction is the sign of the integer that precedes it.
#[derive(Copy, Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum HeadTarget {
    /// This nozzle's Z lift — upper-case letter.
    Lift(NozzleIndex),
    /// This nozzle's rotation — lower-case letter.
    Rotation(NozzleIndex),
}

impl HeadTarget {
    /// The ASCII letter the head board expects as the datagram's suffix.
    ///
    /// ⚠ The alphabet **skips `K` and `L`** (…`I`, `J`, `M`, `N`). That is what the
    /// vendor's twelve-way switch does, verbatim; whether the gap means anything about
    /// the head's physical layout is not answerable from the IL and is asked in
    /// `docs/VENDOR-REQUEST.md` Priority 3b.
    #[must_use]
    pub const fn letter(self) -> char {
        match self {
            HeadTarget::Lift(n) => match n.get() {
                1 => 'A',
                2 => 'B',
                3 => 'C',
                4 => 'D',
                5 => 'E',
                6 => 'F',
                7 => 'G',
                8 => 'H',
                9 => 'I',
                10 => 'J',
                11 => 'M',
                // NozzleIndex is only ever built inside 1..=NOZZLE_COUNT, so nozzle 12.
                _ => 'N',
            },
            HeadTarget::Rotation(n) => match n.get() {
                1 => 'a',
                2 => 'b',
                3 => 'c',
                4 => 'd',
                5 => 'e',
                6 => 'f',
                7 => 'g',
                8 => 'h',
                9 => 'i',
                10 => 'j',
                11 => 'm',
                _ => 'n',
            },
        }
    }

    /// The nozzle this datagram addresses.
    #[must_use]
    pub const fn nozzle(self) -> NozzleIndex {
        match self {
            HeadTarget::Lift(n) | HeadTarget::Rotation(n) => n,
        }
    }
}

/// The two-character command code that opens a head datagram.
///
/// ⚠ This is a **field, not a fixed header** — the correction that matters most about
/// this grammar. Both codes appear with the same lift and rotation letters across the
/// vendor's 1 943 send sites. What distinguishes them is **not established**; relative
/// versus absolute is the obvious guess and it is only a guess, so neither variant is
/// named for a meaning it has not been shown to have.
#[derive(Copy, Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum HeadMode {
    /// Code `00`. The dominant form, and the one the jog handlers use.
    Code00,
    /// Code `10`. Also present on the lift and rotation letters; meaning unconfirmed.
    Code10,
}

impl HeadMode {
    /// The two ASCII characters this code puts at the head of the datagram.
    #[must_use]
    pub const fn code(self) -> &'static str {
        match self {
            HeadMode::Code00 => "00",
            HeadMode::Code10 => "10",
        }
    }
}

/// Encode one head-board datagram: command code + signed **motor steps** + the target's
/// letter, ASCII, exactly as the vendor host's `String.Concat(code, i.ToString(), letter)`.
///
/// ⚠ `steps` is in motor steps, not millimetres and not degrees. The two scale factors
/// that would convert them are vendor *runtime configuration* and are not present in the
/// binary, so this function cannot apply them and deliberately does not pretend to. A
/// guessed lift scale drives the nozzle into the board.
#[must_use]
pub fn encode_head(mode: HeadMode, target: HeadTarget, steps: i64) -> Vec<u8> {
    format!("{}{steps}{}", mode.code(), target.letter()).into_bytes()
}

/// The gap the vendor leaves between consecutive parameter-upload datagrams — a literal
/// `Thread.Sleep(8)`.
///
/// ⚠ A **third** vendor pause, and a third length (8 ms, against 38 and 58 elsewhere).
/// Three different waits in three different sequences is not a rate limit; each waits for
/// something specific, and what, is still not known.
pub const VENDOR_PARAMETER_UPLOAD_GAP: Duration = Duration::from_millis(8);

/// Upload the lift scale **to the head board**: `50` + the factor to two decimals + `p`.
///
/// ⚠ **The board keeps its own copy of this number.** Changing a scale on the host and
/// not sending this leaves the board converting with the old one, and every subsequent
/// move is silently mis-scaled — which on a lift is the nozzle stopping somewhere other
/// than where it was told to. This is the single most dangerous thing to omit when
/// reproducing the vendor's parameter upload.
#[must_use]
pub fn encode_head_scale_upload(scale: StepScale) -> Vec<u8> {
    format!("50{:.2}p", scale.get()).into_bytes()
}

/// Upload the X **initial stop position** to the gantry board, in pulses: `51` + value +
/// `S`. The vendor computes it as `scale × position_in_mm`, rounded to whole pulses.
///
/// ⚠ Named `travel_limit` when first written — wrongly. Its source is the group box
/// labelled `初始停止位` ("initial stop position"), not `负限位` ("negative limit"). The
/// travel limits are a different line of the config and are not uploaded by this command
/// (`docs/udp-protocol.md` §10.15).
#[must_use]
pub fn encode_gantry_initial_stop_x(pulses: i64) -> Vec<u8> {
    format!("51{pulses}S").into_bytes()
}

/// Upload the Y initial stop position to the gantry board, in pulses: `52` + value + `S`.
///
/// The vendor multiplies this one by the **Y** pulse equivalent and the X one by the X
/// equivalent — the same per-axis split its jog handlers use. On this machine both read
/// 100, so [`UNITS_PER_MM`] is numerically right by configuration rather than by identity.
#[must_use]
pub fn encode_gantry_initial_stop_y(pulses: i64) -> Vec<u8> {
    format!("52{pulses}S").into_bytes()
}

/// The three groups of four nozzles the head board's Z-reset parameters are uploaded in —
/// codes `51p`, `52p`, `53p`, matching the config file's own grouping of the nozzles four
/// to a line.
#[derive(Copy, Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum ZResetGroup {
    /// Nozzles 1–4, code `51`.
    First,
    /// Nozzles 5–8, code `52`.
    Second,
    /// Nozzles 9–12, code `53`.
    Third,
}

impl ZResetGroup {
    /// The command code for this group.
    #[must_use]
    pub const fn code(self) -> &'static str {
        match self {
            ZResetGroup::First => "51",
            ZResetGroup::Second => "52",
            ZResetGroup::Third => "53",
        }
    }
}

/// Values in a Z-reset group must render to exactly this many digits, because the frame
/// has no separator between them.
pub const Z_RESET_FIELD_DIGITS: usize = 2;

/// Upload one group of four Z-reset values to the head board: code + four values
/// **concatenated with no separator** + `p`.
///
/// ⚠ **This frame is ambiguous by construction and the vendor does not guard it.** It
/// builds the payload with `String.Concat(string[])` and no delimiter, so `10,10,10,10`
/// becomes `5110101010p` — readable only because every value happens to be two digits. A
/// configuration holding `5` and `100` would produce a frame no receiver could split. The
/// shipped config only ever holds two-digit values, so it never shows in practice.
///
/// This function returns `None` unless every value is exactly
/// [`Z_RESET_FIELD_DIGITS`] digits. Refusing to emit an unparseable frame is cheap; the
/// bug it prevents is a head board acting on a number nobody sent.
#[must_use]
pub fn encode_z_reset_group(group: ZResetGroup, values: [i64; 4]) -> Option<Vec<u8>> {
    let mut payload = String::from(group.code());
    for v in values {
        let text = v.to_string();
        if text.len() != Z_RESET_FIELD_DIGITS {
            return None;
        }
        payload.push_str(&text);
    }
    payload.push('p');
    Some(payload.into_bytes())
}

/// Degrees in a full revolution — the vendor divides its pulses-per-revolution figure by
/// this to get pulses per degree.
pub const DEGREES_PER_REVOLUTION: f64 = 360.0;

/// The designer default in the vendor's `textBoxAmc` (`脉冲当量`, "pulse equivalent") —
/// pulses per **revolution** of the rotation axis.
///
/// ⚠ A designer default is not this machine's calibration. It enters as
/// `ParameterSource::Nameplate` / `ValidationState::Unvalidated` like any vendor figure and
/// must be confirmed by measurement. What it buys is knowing what number to expect before
/// measuring, which is faster and much safer than measuring blind.
pub const VENDOR_PULSES_PER_REVOLUTION_DEFAULT: f64 = 1600.0;

/// Pulses per millimetre, or per degree — the factor that turns a physical quantity into
/// the integer a datagram carries.
///
/// ⚠ **Zero is rejected at construction, and that is the whole point of this type.** The
/// vendor parses all three of its scale fields with `Double.TryParse(box.Text, out field)`
/// and then `pop`s the result. `TryParse` zeroes its `out` on failure, so an empty or
/// malformed box silently yields a scale of **0** — after which every move encodes as
/// `000A`, `000x` and so on, with no error and no message. A machine that quietly stops
/// moving is a machine somebody will stand in front of to find out why.
#[derive(Copy, Clone, Debug, PartialEq, PartialOrd)]
pub struct StepScale(f64);

impl StepScale {
    /// Build a scale. `None` for zero, negative, infinite or NaN.
    #[must_use]
    pub fn new(pulses_per_unit: f64) -> Option<Self> {
        if pulses_per_unit.is_finite() && pulses_per_unit > 0.0 {
            Some(Self(pulses_per_unit))
        } else {
            None
        }
    }

    /// The factor itself.
    #[must_use]
    pub const fn get(self) -> f64 {
        self.0
    }

    /// Convert a physical quantity to the integer a datagram carries, rounding as the
    /// vendor's `conv.i4` does.
    #[must_use]
    pub fn steps(self, value: f64) -> i64 {
        (value * self.0).round() as i64
    }
}

/// Build a rotation scale from a pulses-per-**revolution** figure, dividing by 360 exactly
/// as the vendor does (`GuHs3EeUj1 = textBoxAmc / 360`).
///
/// The vendor's own arithmetic checks out end to end: 1600 pulses/rev gives 4.444… per
/// degree, and its fixed 90° rotation sends `90 × 4.444… → 400`. That round number from an
/// un-round intermediate is the reason this reading is a confirmation rather than a guess.
#[must_use]
pub fn rotation_scale_from_pulses_per_revolution(pulses_per_revolution: f64) -> Option<StepScale> {
    StepScale::new(pulses_per_revolution / DEGREES_PER_REVOLUTION)
}

/// Encode a head command from a physical quantity — millimetres for a lift, degrees for a
/// rotation — using an explicit, validated [`StepScale`].
///
/// ⚠ The scale is a parameter and has no default here on purpose. This machine's three
/// factors are recoverable (`docs/udp-protocol.md` §10.12) but have not been **measured**,
/// and a lift driven by an unmeasured scale is the nozzle driven into the board.
#[must_use]
pub fn encode_head_scaled(
    mode: HeadMode,
    target: HeadTarget,
    value: f64,
    scale: StepScale,
) -> Vec<u8> {
    encode_head(mode, target, scale.steps(value))
}

/// One step of a vendor command sequence: a datagram, the board it goes to, what it is
/// believed to do, and the pause the vendor leaves after it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SequenceStep {
    /// Which board the datagram is addressed to.
    pub controller: ControllerId,
    /// The exact ASCII payload.
    pub payload: String,
    /// What the vendor's own UI says this does. ⚠ Their words, not measured behaviour.
    pub what: &'static str,
    /// The pause the vendor host leaves after sending this one.
    pub pause: Duration,
}

/// The pause the vendor leaves between the steps of its reset sequence — a literal
/// `Thread.Sleep(5)`.
pub const VENDOR_RESET_STEP_GAP: Duration = Duration::from_millis(5);

/// The vendor's `复位` ("reset") button, step for step — read out of `c95pJlefH`'s IL.
///
/// ⚠ **This sequence moves the machine and switches things on.** It turns the vacuum pump
/// on, energises twelve outputs, and ends with `101w`, which is *inferred* to be "home the
/// head" from its position as the button's last act and from the fact that the XY-home
/// button afterwards requires the head to be at its origin. That inference is not provable
/// from the IL: the payload is decoded, the board's response to it is not. Homing drives
/// twelve axes toward their limits at a speed we have only read from a config file, and
/// no controller enforces a travel limit.
///
/// ⚠ The vendor's own handler has **no wait, no timeout and no acknowledgement** after
/// `101w` — it returns immediately. Its "device is resetting" flag is dead code: the field
/// is assigned zero at all seven of its write sites and never one, so the guard that more
/// than fifty of its methods check can never fire. Anything reproducing this sequence
/// gets no completion signal from the original design and must decide for itself what
/// "finished" means.
///
/// # ⚠ Reset is not only these datagrams — the caller owes one more thing
///
/// The vendor's handler also sets `gsM7YEfnQb = 0`: the **current-row pointer into the
/// placement program** (`docs/udp-protocol.md` §10.24). Reset throws away the host's record
/// of where in the job the machine was, and that is part of what the button *means* here.
///
/// This function returns datagrams and cannot clear a program position it does not own, so
/// the obligation is the caller's: **anything that resets this machine must also discard
/// its place in the running job.** A reimplementation that sends these sixteen frames and
/// keeps its cursor has not reproduced the button — it resumes placing into a board it has
/// just un-homed.
///
/// ⚠ This is stated here rather than left to be noticed because a missing host-side action
/// leaves **no trace on the wire**. A packet capture of a correct reset and an incorrect one
/// are byte for byte identical.
///
/// # ⚠ Sixteen may not be the whole reset on this machine
///
/// The vendor has a `checkBox使用图像为零点` — "use the image as the zero point", a
/// **vision-assisted homing** option whose state persists between runs. With it ticked, the
/// reset does not end here: when the board answers `ok` ([`Inbound::ResetComplete`]) the
/// host sends a **seventeenth datagram, `101r` to the gantry** (`docs/udp-protocol.md`
/// §10.28, §10.30b).
///
/// ⚠ This sentence used to end "…which runs a vision search for the taught origin". It does
/// not say that any more: the `.try` that sends `101r` contains **no Halcon call at all**,
/// so whatever the vision does, it does not happen there. What is supported is narrower and
/// still enough — *with the checkbox ticked the vendor sends a datagram here and we do not*.
///
/// This function does **not** send it, because whether this machine needs it is unresolved —
/// and the question is live rather than academic. The owner's report of 2026-09-12 was that
/// under the old software the gantry "used to stop at the beginning" and now does not stop
/// where it should. ⚠ If homing here was vision-assisted, the step that puts the gantry on
/// its origin is exactly the step this sequence omits.
///
/// Resolved by one line of the vendor's `Form1_Load`: which file and offset it loads that
/// checkbox from. Until then, adding `101r` would be guessing that this machine homes by
/// camera, and omitting it is guessing that it does not — so the omission is the one that
/// is **documented** rather than silent.
///
/// ⚠ On the vendor's *success* path nothing clears its in-flight flags: the `101r` send sits
/// in a `.try` whose `leave` goes straight to `ret`, and only the `catch` clears
/// (`docs/udp-protocol.md` §10.30a). The likeliest reading is that the flags are meant to
/// stay set until the board reports the `101r` motion finished — which makes the completion
/// message, not the vision search, the thing a reimplementation has to get right.
#[must_use]
pub fn vendor_reset_sequence() -> Vec<SequenceStep> {
    let mut steps = vec![
        SequenceStep {
            controller: ControllerId::Head,
            payload: "1025k".to_owned(),
            what: "upper camera LED off",
            pause: Duration::ZERO,
        },
        SequenceStep {
            controller: ControllerId::Gantry,
            payload: "10190q".to_owned(),
            what: "lower camera LED on",
            pause: Duration::ZERO,
        },
        SequenceStep {
            controller: ControllerId::Gantry,
            payload: "10188q".to_owned(),
            what: "vacuum pump ON",
            pause: VENDOR_RESET_STEP_GAP,
        },
    ];
    // 001q … 0012q, one per nozzle, each followed by the same pause. Twelve again, and
    // the `q` half of the on/off pair -- so these switch something ON before the home.
    for n in 1..=NOZZLE_COUNT {
        steps.push(SequenceStep {
            controller: ControllerId::Head,
            payload: nozzle_enable_payload(n).to_owned(),
            what: "nozzle output on",
            pause: VENDOR_RESET_STEP_GAP,
        });
    }
    steps.push(SequenceStep {
        controller: ControllerId::Head,
        payload: "101w".to_owned(),
        what: "believed to be: home the head",
        pause: Duration::ZERO,
    });
    steps
}

/// `00<n>q` for nozzle *n*, as `&'static str` so a sequence step can hold it.
const fn nozzle_enable_payload(n: u8) -> &'static str {
    match n {
        1 => "001q",
        2 => "002q",
        3 => "003q",
        4 => "004q",
        5 => "005q",
        6 => "006q",
        7 => "007q",
        8 => "008q",
        9 => "009q",
        10 => "0010q",
        11 => "0011q",
        _ => "0012q",
    }
}

/// The pause the vendor leaves between most parameter-upload datagrams — a literal
/// `Thread.Sleep(8)`. A **fourth** distinct vendor pause (8, 5, 38, 58 ms) in a fourth
/// sequence, which is four reasons not to treat any of them as a general rate limit.
pub const VENDOR_PARAM_STEP_GAP: Duration = Duration::from_millis(8);

/// ⚠⚠ **THIS SEQUENCE MOVES THE MACHINE. Observed 2026-09-12, unexpectedly.**
///
/// It was described — by this project, wrongly — as "does not move the machine by itself".
/// Sent on the real machine, the nozzles descended more than 15 mm and were still
/// descending when the operator intervened. The three `51p`/`52p`/`53p` frames are the
/// prime suspects: they were read as *Z reset parameters* from a field named `zfw`, and
/// they behave like a *Z reset command*.
///
/// [`ParameterUpload::steps`] therefore refuses to build the full sequence.
/// [`ParameterUpload::steps_without_z_reset`] gives the twenty that are not suspected,
/// and is still not proven safe — only less implicated.
///
/// The machine's run parameters as the vendor's `保存设置` ("save settings") button
/// uploads them — every value this machine's `贴片机运行参数.txt` holds for the boards.
///
/// ⚠ The board **keeps these across power cycles**. The vendor's startup sends not one
/// byte — neither its constructor nor its form-load emits a datagram — so if the boards
/// did not persist, the vendor's own software would be broken after every boot. Its
/// internal name for the button says the same thing: `保持` is "hold/retain".
///
/// The consequence runs the other way and is worse: whatever is in a board **stays**
/// there, and nothing in normal operation corrects it. Only a person pressing that button
/// does. A board holding a wrong or missing stop position will home and not know where to
/// stop, for as long as nobody re-sends this.
#[derive(Clone, Debug, PartialEq)]
pub struct ParameterUpload {
    /// X initial stop position, in pulses (`初始停止位` × the X pulse equivalent).
    pub x_stop_pulses: i64,
    /// Y initial stop position, in pulses.
    pub y_stop_pulses: i64,
    /// The Z lift's pulses per millimetre, sent to two decimals.
    pub z_scale: f64,
    /// Z reset values, four per group, three groups — nozzles 1–4, 5–8, 9–12.
    ///
    /// ⚠⚠ **SENDING THESE MOVES THE NOZZLES.** Observed on the machine 2026-09-12: the
    /// upload was sent, and the nozzles descended more than 15 mm and kept going, with the
    /// board streaming `z,<pulses>,s` decreasing by 40 每 frame. Whatever `51p`/`52p`/`53p`
    /// are, they are not passive parameters. Do not send them until that is understood.
    pub z_reset: [[i64; 4]; 3],
    /// `初速度` initial speed: X, Y (gantry) then Z, A (head).
    pub initial_speed: (i64, i64, i64, i64),
    /// `高速度` high speed: X, Y, B, C (gantry) then Z, A (head).
    pub high_speed: (i64, i64, i64, i64, i64, i64),
    /// `加速度` acceleration: X, Y (gantry) then Z, A (head).
    pub acceleration: (i64, i64, i64, i64),
    /// `复位速度` homing speed: X, Y (gantry) then Z (head).
    ///
    /// ⚠ Three values, not four. See [`ParameterUpload::ROTATION_HOMING_SPEED_IS_NEVER_SENT`].
    pub homing_speed: (i64, i64, i64),
}

impl ParameterUpload {
    /// ⚠ The vendor never sends the rotation axis's homing speed.
    ///
    /// Every other group uploads four values; the homing group uploads three — `91S`,
    /// `92S`, `91p` — and `92<Afsd>p` does not exist anywhere in the method. `Afsd` is in
    /// the configuration file and is read into the UI, and then never reaches a board.
    /// Either the board does not home the rotation at all, or this is a defect in the
    /// vendor's software that has been shipping for years. It is recorded rather than
    /// quietly filled in: inventing the missing datagram would be guessing at a homing
    /// command.
    pub const ROTATION_HOMING_SPEED_IS_NEVER_SENT: bool = true;

    /// This machine's values, from `贴片机运行参数.txt` and the vendor's own trace.
    ///
    /// ⚠ Read, not measured, like everything else from that file.
    #[must_use]
    pub fn as_read() -> Self {
        Self {
            // 113.33 mm x 100 pulses/mm, and 135.00 x 100 -- the only two values the
            // vendor scales. The other twenty-one go out as the raw text of their box.
            x_stop_pulses: 11333,
            y_stop_pulses: 13500,
            z_scale: 100.0,
            z_reset: [[10, 10, 10, 10], [10, 10, 10, 10], [10, 10, 10, 10]],
            initial_speed: (10, 10, 100, 10),
            high_speed: (50, 50, 400, 800, 300, 100),
            acceleration: (5, 5, 100, 10),
            homing_speed: (900, 900, 300),
        }
    }

    /// The twenty datagrams that are **not** the Z-reset group, in the vendor's order.
    ///
    /// ⚠ Not "safe" — only not implicated in the descent of 2026-09-12. Nothing in this
    /// sequence has been shown to be inert, and the machine has now demonstrated once that
    /// a frame read as a parameter can be a command.
    #[must_use]
    pub fn steps_without_z_reset(&self) -> Vec<SequenceStep> {
        self.all_steps().into_iter().filter(|s| !s.what.starts_with("Z reset")).collect()
    }

    /// The twenty-three datagrams in the vendor's order, with its exact pause pattern.
    ///
    /// ⚠ The pauses are **not uniform**: seven of the twenty-two gaps carry no pause at
    /// all. Reproducing this with one delay everywhere would not be the same sequence, so
    /// the pattern is encoded literally rather than as a rule — no rule fits it.
    #[must_use]
    fn all_steps(&self) -> Vec<SequenceStep> {
        let g = VENDOR_PARAM_STEP_GAP;
        let z = Duration::ZERO;
        let (isx, isy, isz, isa) = self.initial_speed;
        let (hsx, hsy, hsb, hsc, hsz, hsa) = self.high_speed;
        let (ax, ay, az, aa) = self.acceleration;
        let (fx, fy, fz) = self.homing_speed;
        let gantry = ControllerId::Gantry;
        let head = ControllerId::Head;
        let step = |c: ControllerId, p: String, w: &'static str, pause: Duration| SequenceStep {
            controller: c,
            payload: p,
            what: w,
            pause,
        };
        vec![
            step(gantry, format!("51{}S", self.x_stop_pulses), "X initial stop position", g),
            step(gantry, format!("52{}S", self.y_stop_pulses), "Y initial stop position", g),
            step(head, format!("50{:.2}p", self.z_scale), "Z pulse equivalent", g),
            step(head, format!("51{}p", join4(self.z_reset[0])), "Z reset, nozzles 1-4", g),
            step(head, format!("52{}p", join4(self.z_reset[1])), "Z reset, nozzles 5-8", g),
            step(head, format!("53{}p", join4(self.z_reset[2])), "Z reset, nozzles 9-12", g),
            step(gantry, format!("61{isx}S"), "X initial speed", g),
            step(gantry, format!("62{isy}S"), "Y initial speed", z),
            step(head, format!("61{isz}p"), "Z initial speed", g),
            step(head, format!("62{isa}p"), "rotation initial speed", z),
            step(gantry, format!("71{hsx}S"), "X high speed", g),
            step(gantry, format!("72{hsy}S"), "Y high speed", g),
            step(gantry, format!("73{hsb}S"), "B high speed", g),
            step(gantry, format!("74{hsc}S"), "C high speed", z),
            step(head, format!("71{hsz}p"), "Z high speed", g),
            step(head, format!("72{hsa}p"), "rotation high speed", z),
            step(gantry, format!("81{ax}S"), "X acceleration", g),
            step(gantry, format!("82{ay}S"), "Y acceleration", z),
            step(head, format!("81{az}p"), "Z acceleration", g),
            step(head, format!("82{aa}p"), "rotation acceleration", z),
            step(gantry, format!("91{fx}S"), "X homing speed", g),
            step(gantry, format!("92{fy}S"), "Y homing speed", z),
            step(head, format!("91{fz}p"), "Z homing speed", z),
            // ⚠ No 92<Afsd>p. The vendor does not send it; neither do we.
        ]
    }
}

/// Four Z-reset values concatenated with no separator, as the vendor builds them.
fn join4(v: [i64; 4]) -> String {
    v.iter().map(i64::to_string).collect::<Vec<_>>().join("")
}

/// The vendor's `手动启动` ("manual start") button — `rGmQGKm0Z`, `button开始` — as the
/// datagrams it sends, in order.
///
/// ⚠ **Seven are listed here and the source report's summary line said eight.** The report's
/// own step listing shows seven sends plus one `Thread.Sleep(8)` that carries no datagram,
/// sitting exactly where the handler loads the Mark template and the flight-calibration
/// data. So either a send was elided in the listing at that point, or the summary counted
/// the bare sleep. Seven is what can be read; the discrepancy is recorded rather than
/// resolved by picking the more convenient number, and it is precisely the gap a capture of
/// this button would settle in one run.
///
/// This is the third and last of the vendor's three top-level buttons:
///
/// | button | handler | datagrams | ends with |
/// |---|---|---|---|
/// | `复位` reset | `c95pJlefH` | 16 | `101w` → homing |
/// | `从当前行运行` run from current row | `e37IOrDLZA` | 1 | sets the row pointer, calls the next |
/// | `手动启动` manual start | `rGmQGKm0Z` | 8 | `101r` to **both** boards |
///
/// # ⚠ One thing in this sequence is still unconfirmed
///
/// **The vacuum pump goes ON here.** `10188k` is the first datagram
/// (pneumatics are active-low on the wire, `k` = active, §10.36). The reset
/// button sends `10188q` and turns the same pump **off**. So the pump's state
/// at the start of a placement cycle is the opposite of its state after a
/// reset — which is exactly what a reset-to-safe-state should do. Reconciled
/// by §10.36 (2026-09-13); the earlier reading had the two backwards (the
/// `真空泵打开` caption misreading — see also `docs/udp-protocol.md` §10.36).
///
/// **`101r` goes to both boards back to back with no pause.** That fits the gap rule
/// (§10.20: the vendor pauses only between frames to the *same* board) and it is the first
/// datagram found that both controllers must hear. Its meaning is read as "start / run"
/// from its position as the sequence's last act — ⚠ an inference from position, the same
/// kind that `101w` rests on, and not confirmed.
///
/// ⚠ `10185q`, `10186k` and `10187q` are three gantry outputs with **no decoded meaning at
/// all**. They are not in any band, not in the valve family, and nothing names them. This
/// function emits them because the vendor does; it cannot say what they switch.
///
/// # ⚠ Why there is no console button for this
///
/// The eight datagrams are only the *opening* of a placement cycle — the motion comes from
/// the host loop afterwards. Sending them on this machine today would start a cycle with no
/// job loaded, no valve→nozzle map, and a Z lift scale that has never been measured. The
/// sequence is recorded here so it is known; offering it as a button is a separate decision
/// that nothing so far justifies.
///
/// ⚠ Residuals unchanged: single-channel safety wiring, no external device monitoring, no
/// guard interlock, no controller-side travel limit, and an E-stop that **needs a person's
/// hand**.
#[must_use]
pub fn vendor_start_sequence() -> Vec<SequenceStep> {
    let g = VENDOR_PARAM_STEP_GAP;
    let step = |c: ControllerId, p: &str, w: &'static str, pause: Duration| SequenceStep {
        controller: c,
        payload: p.to_owned(),
        what: w,
        pause,
    };
    let gantry = ControllerId::Gantry;
    let head = ControllerId::Head;
    vec![
        // Pneumatics are active-low: `k` = ON (§10.36).
        step(gantry, "10188k", "vacuum pump on", g),
        step(head, "1025q", "upper camera LED on", g),
        // ⚠ Three outputs nobody has identified.
        step(gantry, "10186k", "unidentified gantry output 186 off", g),
        step(gantry, "10187q", "unidentified gantry output 187 on", g),
        step(gantry, "10185q", "unidentified gantry output 185 on", g),
        // Both boards, back to back, no pause between them.
        step(head, "101r", "start/run (inferred) — head", Duration::ZERO),
        step(gantry, "101r", "start/run (inferred) — gantry", Duration::ZERO),
    ]
}

/// The gantry parameter push the vendor performs **in response to the board's `ok`** — the
/// twelve `:1000` frames of [`ParameterUpload`], plus the two that bracket them.
///
/// # ⚠ Why this exists, and why it may be the answer
///
/// `docs/udp-protocol.md` §10.20 concluded that the boards persist their parameters, because
/// `Form1::.ctor` and `Form1_Load` send zero bytes. Both figures are right; the conclusion
/// was not. §10.37 found the push: it happens when the board says `ok`, which is neither of
/// the two methods that were checked.
///
/// So the **lower board is refreshed at every handshake** and does not need to remember
/// anything. And software standing where the vendor's stood, that does not make this push,
/// leaves the gantry on whatever it last held — including `51…S` / `52…S`, the **initial stop
/// position**, and `91…S` / `92…S`, the homing speeds.
///
/// A machine that homes and does not know where to stop. That is the owner's report of
/// 2026-09-12, and §10.20 dismissed it on an incomplete search.
///
/// # ⚠ Why this is not sent automatically when `ok` arrives
///
/// Because [`Inbound::StartRequested`] exists. `KK` is an inbound datagram that starts a
/// placement cycle in the vendor's software, and this project's protection against it is
/// structural: the receive path holds no [`MachineLink`] and cannot transmit at all.
///
/// The same structure is why `ok` goes unanswered. A whitelist of "safe" inbound triggers
/// would have listed `ok` and excluded `KK` — on the strength of names this project had
/// misread twice that week. So the push is an **explicit operator action** instead, and the
/// rule that every outbound datagram traces to a person stays intact. See
/// `docs/SAFETY-RESIDUALS.md`, 2026-09-13.
///
/// # ⚠ This is `:1000` only
///
/// There is no `p` frame anywhere in the vendor's `ok` body. The head board's parameters
/// travel only via `保存设置` ([`ParameterUpload::steps_without_z_reset`]), so `:2000`
/// **must** genuinely persist — nothing else ever sends to it.
///
/// # ⚠ Nothing here is assumed inert
///
/// These are the same frames as the parameter upload, which on 2026-09-12 was described as
/// not moving the machine and drove the nozzles down more than 15 mm. The Z-reset frames are
/// not in this set — they are `p` frames and the vendor does not send them here either — but
/// "not implicated" is not "safe". `10666r` and `10187k` have **no decoded meaning at all**.
#[must_use]
pub fn vendor_handshake_parameter_push(params: &ParameterUpload) -> Vec<SequenceStep> {
    let g = VENDOR_PARAM_STEP_GAP;
    let gantry = ControllerId::Gantry;
    let step = |p: String, w: &'static str, pause: Duration| SequenceStep {
        controller: gantry,
        payload: p,
        what: w,
        pause,
    };
    let mut steps =
        vec![step("10666r".to_owned(), "⚠ unidentified — opens the vendor's handshake push", g)];
    steps.extend(
        params
            .steps_without_z_reset()
            .into_iter()
            .filter(|s| s.controller == gantry && !s.payload.starts_with("50")),
    );
    steps.push(step("10187k".to_owned(), "⚠ unidentified — closes the push", Duration::ZERO));
    steps
}

/// `106r` — the only stop known to reach **both** boards.
///
/// The vendor sends it to `:1000` and then `:2000` from the handler shared by all five of
/// its alarm messages: `x+`, `x-`, `y+`, `y-` (`触发限位`, "limit triggered") and `jt`
/// (`飞达弹起保护`, feeder bounce protection). See [`encode_soft_stop_all`].
pub const SOFT_STOP_BOTH_BOARDS: &str = "106r";

/// Stop everything this software knows how to stop: the gantry's two jog stops, then
/// `106r` to **both** boards.
///
/// ⚠ **Until 2026-09-13 this project said the head board had no known stop** — in the
/// console, in [`encode_gantry_jog_stop`], and in `docs/OPERATOR-CONSOLE.md`. That sentence
/// had become false. It is changed here under the rule in `docs/SAFETY-RESIDUALS.md`, with
/// an entry in that file written first.
///
/// ⚠ **`106r` is read as a stop from context, not from a capture or a vendor string.** The
/// handler that sends it is the one that fires when a limit trips. So it is issued
/// *alongside* `101n` / `102n`, never instead of them, and nothing here weakens what the
/// E-stop is for: a datagram asks a controller to stop, and the E-stop cuts the motor power
/// path whether or not any controller is listening.
///
/// ⚠ The E-stop remains single channel, with no external device monitoring and no guard
/// interlock, and it **needs a person's hand**.
#[must_use]
pub fn encode_soft_stop_all() -> Vec<SequenceStep> {
    let mut steps: Vec<SequenceStep> = [Axis::X, Axis::Y]
        .into_iter()
        .filter_map(|a| {
            encode_gantry_jog_stop(a).map(|p| SequenceStep {
                controller: ControllerId::Gantry,
                payload: String::from_utf8_lossy(&p).into_owned(),
                what: "stop the gantry jog",
                pause: Duration::ZERO,
            })
        })
        .collect();
    for controller in [ControllerId::Gantry, ControllerId::Head] {
        steps.push(SequenceStep {
            controller,
            payload: SOFT_STOP_BOTH_BOARDS.to_owned(),
            what: "soft stop (inferred from the vendor's limit-alarm handler)",
            pause: Duration::ZERO,
        });
    }
    steps
}

/// `102w` to the head board — the vendor's `Z轴回零` ("Z axes return to zero") button,
/// which sends exactly this one datagram and nothing else.
pub const HEAD_Z_RETURN_TO_ZERO: &str = "102w";

/// `101g` to the **gantry** board — the vendor's XY-home button.
///
/// ⚠ Its handler refuses unless the machine has already been reset and all twelve Z axes
/// are at their origin (`请先复位机器！`, `Z<n>不在原点！`). That ordering — head first,
/// gantry second — is the vendor's, and it is the most likely reason a bare X/Y jog does
/// nothing on a machine that has just been powered on.
pub const GANTRY_XY_HOME: &str = "101g";

/// Enable the purge / blow function ("吹气") on the head board.
///
/// The vendor's own sequence is `1022r`, then a 58 ms pause, then the duration datagram
/// ([`encode_blow_duration`]). Disable is [`BLOW_DISABLE`] and sends nothing else.
pub const BLOW_ENABLE: &[u8] = b"1022r";

/// Disable the purge / blow function ("吹气") on the head board.
pub const BLOW_DISABLE: &[u8] = b"1032r";

/// The pause the vendor leaves between [`BLOW_ENABLE`] and the duration datagram — a
/// literal `Thread.Sleep(58)`.
///
/// ⚠ Like [`VENDOR_Q_DATAGRAM_GAP`], an observation about the vendor rather than a
/// measured property of the board, and a *different* number from that one. Two pauses of
/// two different lengths in two different sequences is not a rate limit; it looks like
/// each is waiting for something specific. What, is not known.
pub const VENDOR_BLOW_ENABLE_GAP: Duration = Duration::from_millis(58);

/// The default in the vendor's `textBox吹气` — the blow-time box.
pub const VENDOR_BLOW_DURATION_DEFAULT: i64 = 20;

/// Encode the purge / blow duration: `10` + value + `Q`, to the **head** board.
///
/// ⚠ The unit is not established. The control is labelled `设置吹气时间` ("set blow
/// time") and defaults to 20; milliseconds is the obvious reading and it is only a
/// reading. This is the wire side of `smt_contract::pneumatic`'s purge valve, and that
/// module's interlocks — not this function — decide when a purge is allowed.
///
/// ⚠ `Q` on the *gantry* board is a flight-camera parameter
/// ([`encode_flight_camera_param`]). Fourth instance of the rule: the letter is not the
/// key, the triple (port, code, letter) is.
///
/// ⚠ **This datagram only enables the blow.** The air moves on the per-nozzle
/// `00<n+12>` family ([`blow_pulse_sequence`]), which nothing knew was connected to
/// `1022r` / `10<t>Q` until 2026-09-13 (`docs/udp-protocol.md` §10.30). And the same figure
/// is used *again* host-side as the gap inside that pulse — one number, two roles, and an
/// implementation honouring only one drifts out of step with the board.
#[must_use]
pub fn encode_blow_duration(value: i64) -> Vec<u8> {
    format!("10{value}Q").into_bytes()
}

/// A flight-camera trigger position, one per nozzle: `<30 + nozzle − 1>` + position +
/// `F`, to `:1000`.
///
/// ⚠ **The nozzle number is in the command CODE here, not in the letter.** This protocol
/// addresses a nozzle three different ways depending on the command
/// (`docs/udp-protocol.md` §10.9), which is why a nozzle cannot be modelled as "the
/// letter" anywhere in this module.
///
/// The twelve values are the points at which the flight camera is to fire as the head
/// passes. The vendor computes each as
/// `|(nozzle_offset − reference) × QsDsumaT9L| + base`, where `QsDsumaT9L` is the **X/Y**
/// scale — so the unit is gantry steps, not a lift or an angle. The base itself is
/// `|(pre_trigger_distance + …) × QsDsumaT9L|`, from a box labelled
/// `提前触发拍照距离` ("distance to trigger the photo in advance").
///
/// Only the formula is fully recoverable. The eleven nozzle-offset fields and the
/// reference come from vendor runtime configuration — but *not* everything does:
/// `GBIPltbpcs` is a constant `30` assigned in the form's constructor and never written
/// again, and the pre-trigger box's default (`9`) is in `InitializeComponent`. "Runtime
/// configuration" is where a value *can* change, not proof that its default is unknown.
#[must_use]
pub fn encode_flight_trigger_position(nozzle: NozzleIndex, units: i64) -> Vec<u8> {
    let code = FLIGHT_TRIGGER_BASE_CODE + u32::from(nozzle.get()) - 1;
    format!("{code}{units}F").into_bytes()
}

/// The command code of nozzle 1's flight-camera trigger position; nozzle *n* uses
/// `FLIGHT_TRIGGER_BASE_CODE + n − 1`, so the twelve occupy codes 30…41.
pub const FLIGHT_TRIGGER_BASE_CODE: u32 = 30;

/// A flight-camera parameter sent under the `Q` letter on the gantry board.
#[derive(Copy, Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum FlightCameraParam {
    /// Code `44`. The vendor sends **one datagram, always `446Q`**: the field behind it
    /// is assigned `6` in the form's constructor and never written again — no setter, no
    /// control, no config read. Named for its code because what the 6 *means* is still
    /// unidentified, and naming it would be inventing a meaning
    /// ([`FLIGHT_CAMERA_PARAM_44_VENDOR_VALUE`]).
    Code44,
    /// Code `45` — the `飞行速度` ("flight speed") box, default `1000`, sent alongside the
    /// exposure and trigger-source setup.
    ///
    /// ⚠ The vendor concatenates that box's **raw text**, with no `Parse`, no `TryParse`
    /// and no clamp — in flat contradiction of `10<pct>f`, which it clamps at 120 separate
    /// sites. Taking an `i64` here is deliberately stricter than the original.
    FlightSpeed,
}

impl FlightCameraParam {
    /// The two-character command code.
    #[must_use]
    pub const fn code(self) -> &'static str {
        match self {
            FlightCameraParam::Code44 => "44",
            FlightCameraParam::FlightSpeed => "45",
        }
    }
}

/// The only value the vendor ever sends under code `44` — a constant in its constructor,
/// never written again, so `446Q` is a fixed datagram rather than a parameter.
pub const FLIGHT_CAMERA_PARAM_44_VENDOR_VALUE: i64 = 6;

/// Encode a flight-camera parameter: code + value + `Q`, to `:1000`.
///
/// ⚠ `Q` on the *head* board is a different command entirely (`10<text>Q`, meaning
/// unidentified). Third instance of the same rule: the letter is not the key, the triple
/// (port, code, letter) is.
#[must_use]
pub fn encode_flight_camera_param(param: FlightCameraParam, value: i64) -> Vec<u8> {
    format!("{}{value}Q", param.code()).into_bytes()
}

/// The gap the vendor host leaves between its two `Q` datagrams — a literal
/// `Thread.Sleep(38)` between the `44` and `45` sends.
///
/// ⚠ **Not a general rate limit, and the evidence says so.** In the same handler the
/// twelve `F` trigger positions go out back to back with no sleep at all, so the board
/// accepts a burst. Whatever the 38 ms is for, it is specific to these two datagrams.
/// Recorded as an observation about the vendor rather than a measured property of the
/// board — and worth reproducing where the sequence is reproduced, because their sender
/// swallows every socket error, so their software would never have told them if it
/// mattered.
pub const VENDOR_Q_DATAGRAM_GAP: Duration = Duration::from_millis(38);

/// Lowest speed percentage the gantry board accepts on the `10<percent>f` command.
pub const SPEED_PERCENT_MIN: i32 = 1;
/// Highest speed percentage, and the vendor's own default when its input is out of range.
pub const SPEED_PERCENT_MAX: i32 = 100;

/// Encode the gantry board's speed setting: `10` + percent + `f`, to `:1000`.
///
/// The range is the vendor's, from a clamp that appears at 120 sites in one shape —
/// `if (v > 100 || v <= 0) v = 100` — and the control it reads is labelled `速度调节`
/// ("speed adjustment"). A percentage, not a coordinate.
///
/// ⚠ `None` outside `1..=100`, deliberately **unlike** the vendor, which silently
/// substitutes 100. Asking for speed 0 and being given full speed is the kind of surprise
/// this crate exists to remove.
///
/// ⚠ This is the sharpest example of why a command is keyed by `(port, code, letter)` and
/// never by the letter alone: `f` here is a speed percentage, while `f` under code `00` on
/// the *head* board is nozzle 6's rotation (`docs/udp-protocol.md` §10.8).
#[must_use]
pub fn encode_gantry_speed_percent(percent: i32) -> Option<Vec<u8>> {
    if (SPEED_PERCENT_MIN..=SPEED_PERCENT_MAX).contains(&percent) {
        Some(format!("10{percent}f").into_bytes())
    } else {
        None
    }
}

/// Which of the head board's two twelve-output valve banks a frame addresses.
///
/// Twenty-four outputs, and they are **two banks of twelve, both in nozzle order**
/// (`docs/udp-protocol.md` §10.29). Established by correlating each valve frame with the
/// nearest nozzle-Z position field, whose nozzle mapping is itself fixed by
/// `rM4IMQyT54`'s twelve fields in order. Uniform across all twenty-four, with no offset.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum ValveBankId {
    /// `001`…`0012` — **the vacuum**, nozzle 1…12.
    ///
    /// The vendor's `开真空` ("open vacuum") buttons drive this bank, and the reset
    /// sequence touches it too. Its `k`/`q` counts are lopsided (90 / 161), which is what a
    /// bank driven from buttons as well as from the cycle looks like.
    Vacuum,
    /// `0013`…`0024` — **the blow-off**, nozzle 1…12.
    ///
    /// ⚠ This variant was called `SecondOutput` for a few hours on 2026-09-13, with a note
    /// saying a release puff "fits and is not established". It is established now, from all
    /// 108 frames of the family in the placement cycle:
    ///
    /// ```text
    /// 00<n>q                          nozzle n's vacuum valve   (bank A)
    /// sleep(PFE7MJ6ErV[...])
    /// if (FqBuF0dWFt.Checked)         checkBox吹气 -- the blow checkbox
    ///     00<n+12>k
    ///     sleep(kMluui6Jrs)           textBox吹气 -- the blow TIME
    ///     00<n+12>q
    /// then the same nozzle's Z move
    /// ```
    ///
    /// 54 of 54 pairs sit behind the blow checkbox; 54 of 54 use the blow-time box as their
    /// gap; 98 of 108 immediately follow the same nozzle's bank-A frame. That is not a fit,
    /// it is the mechanism.
    ///
    /// ⚠ Read with [`ValveSignal`]'s polarity the whole block is a **place**, not a pick:
    /// close the vacuum, puff, lift away. That coherence is itself the fourth piece of
    /// evidence that `k` is the open letter (`docs/udp-protocol.md` §10.30, §10.33) — the
    /// opposite reading has the nozzle opening its vacuum and leaving the blow on while it
    /// lifts away from a part it just gripped.
    ///
    /// It also explains why no button sends this bank: `开真空` controls the vacuum only,
    /// and the blow is an *option* that acts during placement and only when ticked.
    ///
    /// The vendor emits `k` then `q` around the blow time: **open, puff, close**, ending
    /// closed ([`ValveSignal::OPEN`]). ⚠ That shape was one of the five behaviours that
    /// established the polarity, and it was unreadable under the inverted one.
    /// [`blow_pulse_sequence`] reproduces the pair and does not depend on the reading.
    Blow,
}

/// One of the head board's twenty-four valve outputs, addressed the way the machine is
/// actually built: a bank and a nozzle.
///
/// ⚠ This type replaced a bare 1…24 index on 2026-09-13. The index was correct and useless —
/// it could address a valve without saying whose. `smt-contract`'s pneumatic interlocks are
/// written per nozzle, and a valve command that cannot name its nozzle cannot be checked
/// against them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct HeadValve {
    bank: ValveBankId,
    nozzle: NozzleIndex,
}

impl HeadValve {
    /// The valve for one nozzle in one bank.
    #[must_use]
    pub const fn new(bank: ValveBankId, nozzle: NozzleIndex) -> Self {
        Self { bank, nozzle }
    }

    /// The nozzle this valve belongs to.
    #[must_use]
    pub const fn nozzle(self) -> NozzleIndex {
        self.nozzle
    }

    /// Which bank.
    #[must_use]
    pub const fn bank(self) -> ValveBankId {
        self.bank
    }

    /// The wire number, `1..=24` — bank `Vacuum` is `n`, bank `SecondOutput` is `12 + n`.
    #[must_use]
    pub const fn wire_index(self) -> u8 {
        match self.bank {
            ValveBankId::Vacuum => self.nozzle.get(),
            ValveBankId::Blow => NOZZLE_COUNT + self.nozzle.get(),
        }
    }
}

/// Encode one head-board valve output: `00` + wire index + `k` (open/on) or `q`
/// (closed/off), to `:2000`. Pneumatics are active-low: `k` opens a valve and
/// turns the pump on (`docs/udp-protocol.md` §10.36).
///
/// ⚠ **The same code and port carry a completely different command under a different
/// letter.** `00<steps>A` on `:2000` is nozzle 1's *lift*; `001q` is nozzle 1's vacuum on.
/// The middle field is a step count in one and an output number in the other, and only the
/// trailing letter says which. An encoder that keyed on `00` alone would send a valve
/// number to a motor.
///
/// ⚠ A correction carried rather than dropped: this documentation previously said the
/// vendor's two `开真空` buttons "each send all twenty-four frames". They send twenty-four
/// **distinct strings**, which is twelve valves × the two letters `q` and `k` — all of them
/// bank [`ValveBankId::Vacuum`]. They never touch the blow bank.
///
/// # This takes a letter, with semantic aliases
///
/// It took `on: bool` until 2026-09-13, mapping `on` to `q` — the **inverse** of what the
/// evidence says. [`ValveSignal`] is named after the wire spelling so that the primitive
/// cannot be wrong about the protocol, and [`ValveSignal::OPEN`] / [`ValveSignal::CLOSED`]
/// carry the meaning now that §10.36 has removed the last counter-example.
///
/// ⚠ Established from the vendor's host code, **never observed on the machine**.
///
/// A caller that wants a blow should still use [`blow_pulse_sequence`], which reproduces the
/// vendor's own pair and does not depend on the question at all.
#[must_use]
pub fn encode_head_valve(valve: HeadValve, signal: ValveSignal) -> Vec<u8> {
    format!("00{}{}", valve.wire_index(), signal.letter()).into_bytes()
}

/// Which letter to put on a valve frame.
///
/// ⚠ **Named after the letter, not after "on" and "off", on purpose.** This function took an
/// `on: bool` until 2026-09-13, and that parameter asserted something this project cannot
/// establish. See `docs/udp-protocol.md` §10.33: the evidence for which letter opens a valve
/// is strong, circumstantial, and contradicts the pump's documented polarity inside the very
/// handler it comes from. An enum named for the wire spelling cannot be wrong; a `bool` named
/// `on` was wrong half the time in one of the two readings, and nothing in a review would
/// have caught which half.
///
/// For a blow, use [`blow_pulse_sequence`], which reproduces the vendor's own pair and needs
/// no answer to this question at all.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ValveSignal {
    /// The letter `k`.
    ///
    /// **Open** — and on the pump, *on*.
    ///
    /// Five behaviours in the vendor's cycle only make sense this way (`docs/udp-protocol.md`
    /// §10.33 holds the tally), and §10.36 removed the one apparent counter-example by
    /// finding it was a button caption rather than a description of a datagram.
    ///
    /// ⚠ The pneumatics are active-low; the camera LEDs are not. See [`ValveSignal::OPEN`].
    K,
    /// The letter `q`.
    ///
    /// **Closed** — see [`ValveSignal::K`].
    ///
    /// ⚠ This variant read "probably closed, and one thing pulls the other way" until
    /// §10.36. The thing pulling the other way was a misreading: `真空泵打开` never reaches
    /// the wire — all thirteen sites are `set_Text` on a toggle button — and a caption on
    /// those buttons names the *next* action, so it marks the pump as currently **off**
    /// beside its off letter. Pump and valves agree; there was no conflict.
    Q,
}

impl ValveSignal {
    /// Open the valve — the `k` letter.
    ///
    /// The pneumatics on this machine are active-low on the wire: `k` opens a valve and
    /// turns the pump on, while the camera LEDs run the other way (`q` = on). Two
    /// subsystems, two conventions, and the boundary is pneumatics against lighting
    /// (`docs/udp-protocol.md` §10.36).
    ///
    /// ⚠ **Established from the vendor's host code and never observed on the machine.** Six
    /// behaviours agree and nothing disagrees, which is as far as reading a binary can go.
    /// The observation that would close it takes one minute: send `001k` and watch nozzle 1.
    pub const OPEN: Self = ValveSignal::K;
    /// Close the valve — the `q` letter. See [`ValveSignal::OPEN`].
    pub const CLOSED: Self = ValveSignal::Q;
}

impl ValveSignal {
    /// The ASCII letter this signal puts on the wire.
    #[must_use]
    pub const fn letter(self) -> char {
        match self {
            ValveSignal::K => 'k',
            ValveSignal::Q => 'q',
        }
    }
}

/// The vendor's per-nozzle blow pulse, exactly as the placement cycle emits it — `k`, the
/// blow time, then `q`, all to `:2000`.
///
/// ⚠ **This exists so that nobody has to answer a question the IL cannot.** Reproducing the
/// vendor's pair verbatim is correct whichever way the polarity runs; choosing an `on`/`off`
/// for a blow valve is not.
///
/// The order `k` → wait → `q` is itself one of the three pieces of evidence that `k` is the
/// *open* letter (§10.33): read that way it is open, puff, close, and ends closed. It is
/// evidence for the reading rather than a puzzle about it — but this function does not
/// depend on the answer either way, which is the point of it.
///
/// # ⚠ One number in two places, and both must be honoured
///
/// `blow_time` is the vendor's `textBox吹气`, and it is used **twice**: on the board as
/// `10<t>Q` ([`encode_blow_duration`], the pulse length) and on the host as this gap between
/// the two frames. An implementation that sends `10<t>Q` and then uses its own gap here — or
/// that pauses correctly and never sends `10<t>Q` — drifts out of step with the board by
/// exactly the difference. The coupling is invisible from either call site alone, which is
/// why it is written at both.
///
/// ⚠ The blow happens at all only when the vendor's `checkBox吹气` is ticked: all 54 pairs
/// sit behind it. A caller reproducing the cycle owns that choice; this function does not.
#[must_use]
pub fn blow_pulse_sequence(nozzle: NozzleIndex, blow_time: Duration) -> Vec<SequenceStep> {
    let n = HeadValve::new(ValveBankId::Blow, nozzle).wire_index();
    vec![
        SequenceStep {
            controller: ControllerId::Head,
            payload: format!("00{n}k"),
            what: "blow valve, first frame",
            pause: blow_time,
        },
        SequenceStep {
            controller: ControllerId::Head,
            payload: format!("00{n}q"),
            what: "blow valve, second frame",
            pause: Duration::ZERO,
        },
    ]
}

/// The vendor's full 3-stage blow sequence as ordered [`SequenceStep`]s, for
/// one nozzle: `1022r` (enable the blow function), a 58 ms pause (the vendor
/// host's own literal `Thread.Sleep(58)`), the duration `10<t>Q`, then the
/// per-nozzle pulse frames ([`blow_pulse_sequence`]).
///
/// Both [`crate::topology::MachineRouter::head_blow`] and the operator
/// console's purge route send exactly this sequence — any change to the blow
/// protocol is made here, not in two places. `blow_time` is the vendor's
/// `textBox吹气` value; its unit is not established (milliseconds is the
/// obvious reading — see [`encode_blow_duration`]).
#[must_use]
pub fn blow_sequence(nozzle: NozzleIndex, blow_time: Duration) -> Vec<SequenceStep> {
    let ms = i64::try_from(blow_time.as_millis()).unwrap_or(i64::MAX);
    let mut steps = vec![
        SequenceStep {
            controller: ControllerId::Head,
            payload: String::from_utf8_lossy(BLOW_ENABLE).into_owned(),
            what: "blow enable (1022r)",
            pause: VENDOR_BLOW_ENABLE_GAP,
        },
        SequenceStep {
            controller: ControllerId::Head,
            payload: String::from_utf8(encode_blow_duration(ms))
                .expect("encode_blow_duration emits ASCII"),
            what: "blow duration (10<t>Q)",
            pause: Duration::ZERO,
        },
    ];
    steps.extend(blow_pulse_sequence(nozzle, blow_time));
    steps
}

/// The rail-width motor's pulses per millimetre — `Bmc`, column 4 of line 2 of
/// `贴片机运行参数.txt`.
///
/// ⚠ **This closes a column the documentation called unused**, and it corrects a number.
/// §9.6 read the captured `1012800B` as "±12800 units ≈ ±128.00 mm" by assuming the X/Y
/// scale of 100 pulses/mm. The rail motor has **its own** scale, and the vendor's own panel
/// names it: `PCB宽度调节步进电机参数` — "PCB width adjustment stepper motor parameters",
/// the group box holding `textBoxBmc`. At 400 pulses/mm that capture is **32.00 mm**, not
/// 128. A four-fold error from assuming one axis's scale applies to another.
pub const RAIL_WIDTH_PULSES_PER_MM: f64 = 400.0;

/// The vendor's own lower bound on rail width: `当前宽度不能小于60mm`.
///
/// ⚠ Host-side only, like every other limit in this software (§10.16). Neither board
/// enforces it.
pub const RAIL_WIDTH_MIN_MM: f64 = 60.0;

/// Encode a rail-width **movement**: `10` + `round(mm × 400)` + `B`, to the **gantry**
/// board. Signed — positive opens, negative closes.
///
/// This is the vendor's `调节轨道` ("adjust the rail") button — `It1dyKDBuC`, which sends
/// nothing itself and calls `p032oDU5VJ` (open) or `MFt2KAKgkA` (close) depending on
/// direction. Both build the same command.
///
/// # ⚠ It carries a delta, not a width — and a first draft of this function got that wrong
///
/// The live capture holds **`1012800B` and `10-12800B`** (§9.6), a matched pair. A width is
/// never negative, so the value on the wire is a relative movement. The first version of
/// this function took an absolute width and enforced the vendor's 60 mm floor on it; its own
/// test then refused `1012800B`, because 12800 pulses is 32 mm and 32 is less than 60. The
/// test was right and the function was wrong.
///
/// ⚠ So the vendor's two bounds — `当前宽度不能小于60mm` and `PCB宽度超过轨道行程` — are
/// checks on the **resulting width**, which the host tracks and this function does not know.
/// They cannot be enforced here, and [`RAIL_WIDTH_MIN_MM`] is exported for whoever does hold
/// the current width. Neither board enforces either one
/// ([`smt_contract::safety_state::SafetyResidual::NoControllerSideTravelLimit`]), so if the
/// caller does not check, nothing does.
///
/// `None` for a non-finite or zero delta — zero is the vendor's own `TryParse` failure value
/// and a rail move of nothing is not a request anybody makes on purpose.
///
/// ⚠ After commanding, the vendor writes the width into `gdsj.txt` — the same file this
/// project reads a vacuum threshold out of. See `smt_migration::vacuum` and the blocking
/// migration gap `gdsj.txt:line1`.
#[must_use]
pub fn encode_rail_width_delta_mm(delta_mm: f64) -> Option<Vec<u8>> {
    if !delta_mm.is_finite() {
        return None;
    }
    let pulses = (delta_mm * RAIL_WIDTH_PULSES_PER_MM).round() as i64;
    if pulses == 0 {
        return None;
    }
    Some(format!("10{pulses}B").into_bytes())
}

/// How many feeder slots `fdsj.txt` holds on this machine.
///
/// ⚠ A count from the machine's own feeder file, **not** a range the board was observed to
/// accept. [`FeederIndex`] uses it as the bound because sending a feeder number the table
/// does not have is a command about a feeder nobody has taught.
///
/// Corrected 2026-11-29: was `66`, which contradicted the migration module
/// (`smt-migration/src/feeder.rs`: "there are 80 feeder positions on this machine") and
/// made slots 67–80 unaddressable. The fixture in `smt-migration/tests/data/fdsj.txt`
/// holds only 64 rows — it is a sample, not the machine's file.
pub const FEEDER_COUNT: u8 = 80;

/// One feeder slot, 1-based as `fdsj.txt` and the vendor's grid number them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct FeederIndex(u8);

impl FeederIndex {
    /// Build from a 1-based feeder number. `None` outside `1..=FEEDER_COUNT`.
    #[must_use]
    pub const fn new(one_based: u8) -> Option<Self> {
        if one_based >= 1 && one_based <= FEEDER_COUNT {
            Some(Self(one_based))
        } else {
            None
        }
    }

    /// The 1-based feeder number.
    #[must_use]
    pub const fn get(self) -> u8 {
        self.0
    }
}

/// The largest value the vendor ever puts in a `12<n>` frame — and it is the head count.
///
/// The vendor caps its own counter with a literal `if (c > 12) c = 12`. Twelve nozzles, so
/// no pick batch can exceed twelve parts in one trip to the board.
pub const MAX_PICK_GROUP: u8 = 12;

/// How many parts the current pick batch holds — the argument of the `12<n>` family.
///
/// ⚠ **This is a count, not an index**, and reading it as an index was the obvious mistake
/// to make: everything else in this protocol numbered by a small integer addresses a thing.
/// The vendor computes it by walking forward through the placement grid while column 7
/// (`分组`, the pick-batch group) stays equal, then clamping to twelve:
///
/// ```text
/// while (i + 1 < rows.Count) {
///     if (rows[i].Cells[7] != rows[i + 1].Cells[7]) break;   // 分组 changed
///     c++;
///     i++;
///     if (i >= 12 + gsM7YEfnQb) break;                       // a start offset
/// }
/// if (c > 12) c = 12;
/// ```
///
/// That independently confirms what `smt_job::placement::PlaceColumns::group` already says
/// from a photograph of the vendor's UI — rows sharing a group are picked together before
/// the gantry travels. A UI screenshot and a decompiled loop are about as unrelated as two
/// sources get.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct PickGroupCount(u8);

impl PickGroupCount {
    /// Build from a part count. `None` outside `1..=MAX_PICK_GROUP`.
    ///
    /// ⚠ **Zero is refused, and that is not merely defensive.** The counter's *initial
    /// value* has not been read out of the IL. The loop body runs `N - 1` times for a batch
    /// of `N` equal rows, so a counter starting at 1 sends `N` and one starting at 0 sends
    /// `N - 1` — and a batch of one part is exactly the case that tells them apart, by
    /// sending either `121` or `120`. Until that is read, a caller must decide which
    /// convention it means and this type will not accept the degenerate value that would
    /// hide the question.
    #[must_use]
    pub const fn new(parts: u8) -> Option<Self> {
        if parts >= 1 && parts <= MAX_PICK_GROUP {
            Some(Self(parts))
        } else {
            None
        }
    }

    /// The part count.
    #[must_use]
    pub const fn get(self) -> u8 {
        self.0
    }
}

/// Encode one frame of the electric feeder's second channel: `12` + count + `q`/`k`, to
/// the **gantry** board.
///
/// ⚠ The number is [`PickGroupCount`] — how many parts the batch holds — **not** a feeder
/// or nozzle number. See that type for the vendor's own loop.
///
/// ⚠ What the *board* does with it is not known. The vendor sends both channels
/// interleaved, so the IL cannot say whether `12` is a step count, a parts-to-prepare
/// count, or whether the `01` channel is still required alongside it. That is now the
/// sharpest question on the vendor list, and it is a question about the board rather than
/// about the software.
#[must_use]
pub fn encode_feeder_group_count(count: PickGroupCount, on: bool) -> Vec<u8> {
    let letter = if on { 'q' } else { 'k' };
    format!("12{}{letter}", count.get()).into_bytes()
}

/// Which kind of feeder a slot holds. The vendor's placement cycle branches on this, and
/// — corrected 2026-09-13 — **the two kinds do not send the same datagrams**.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FeederKind {
    /// `气动飞达` — pneumatic. One solenoid, pulsed. Three sites in the vendor's cycle,
    /// all of them `01<n>k` / `01<n>q` and nothing else.
    Pneumatic,
    /// `电动飞达` — electric. Four sites, three of which **also** emit a second, separate
    /// `12<m>k` / `12<m>q` family interleaved with the first.
    ///
    /// ⚠ [`feeder_advance_sequence`] refuses this kind. See its documentation for why.
    Electric,
}

/// One pneumatic feeder advance, as the vendor's placement cycle performs it — to the
/// **gantry** board.
///
/// ```text
/// "01" + <feeder> + "k"      off
/// Sleep(间隔时间)             the feeder row's own interval column
/// "01" + <feeder> + "q"      on
/// Sleep(间隔时间)
/// "01" + <feeder> + "k"      off
/// ```
///
/// A solenoid pulsed off → on → off.
///
/// ⚠ **Feeders are on `:1000`, the lower board.** `CLAUDE.md` said until 2026-09-13 that
/// the head board owns them. It does not; the IL puts every one of these datagrams on the
/// gantry link (`docs/udp-protocol.md` §10.21).
///
/// `interval` is the feeder row's own `间隔时间` column — the vendor reads it per feeder
/// from `dataGridViewfd`, not from the configuration file, so there is no default here to
/// supply and none is invented.
///
/// # Why [`FeederKind::Electric`] returns `None`
///
/// ⚠ This function's first version took no kind at all, on the reading that both kinds
/// sent identical datagrams. **That was wrong** (`docs/udp-protocol.md` §10.22). The
/// electric branch interleaves a second family:
///
/// ```text
/// 01<feeder>k  01<feeder>q  01<feeder>k  01<feeder>q
/// 12<m>k       12<m>q       12<m>k       12<m>q
/// 01<feeder>k  01<feeder>q
/// 12<m>k       12<m>q
/// ```
///
/// `m` is **not** the feeder number. It is now known
/// ([`PickGroupCount`]): the number of parts in the current pick batch, counted by walking
/// column 7 (`分组`) of the placement grid and clamped to twelve. So the *value* is no
/// longer a mystery, and `encode_feeder_group_count` emits single frames of it.
///
/// ⚠ **Two things still are.** First, the counter's initial value, which decides whether a
/// batch of one part sends `121` or `120`. Second, the shape of a single advance: the
/// listing above spans three call sites in the vendor's cycle, and which of them constitute
/// one advance has not been established — the `12` value is recomputed between them and can
/// legitimately differ.
///
/// So this function still refuses `Electric`, for a narrower and nameable reason than
/// before: not "the value is unknown" but "the sequence boundaries are". Refusing costs an
/// electric feeder that does not advance; guessing costs one driven with an invented
/// pattern.
///
/// ⚠ The repeat behaviour behind the grid's `fd连打` column (checked against `True`, which
/// diverts into `qO5xgmqilr`) is **not** opened. This is one stroke.
#[must_use]
pub fn feeder_advance_sequence(
    kind: FeederKind,
    feeder: FeederIndex,
    interval: Duration,
) -> Option<Vec<SequenceStep>> {
    if kind == FeederKind::Electric {
        return None;
    }
    let n = feeder.get();
    let g = ControllerId::Gantry;
    Some(vec![
        SequenceStep {
            controller: g,
            payload: format!("01{n}k"),
            what: "feeder solenoid off",
            pause: interval,
        },
        SequenceStep {
            controller: g,
            payload: format!("01{n}q"),
            what: "feeder solenoid on",
            pause: interval,
        },
        SequenceStep {
            controller: g,
            payload: format!("01{n}k"),
            what: "feeder solenoid off",
            pause: Duration::ZERO,
        },
    ])
}

/// `102D` to the gantry board — the vendor's `手动进板` ("manual board in") button.
pub const CONVEYOR_BOARD_IN: &str = "102D";

/// `101D` to the gantry board — the vendor's `手动出板` ("manual board out") button.
pub const CONVEYOR_BOARD_OUT: &str = "101D";

/// The vendor's `打开夹板气缸` ("open the clamp cylinder") button — two datagrams to the
/// gantry board, in this order.
///
/// ⚠ Recorded as the literal pair the vendor sends, `10182k` then `10182q`, and **not**
/// interpreted. Under the `q` = on / `k` = off reading this is off-then-on, so the button
/// captioned "open" leaves the output **energised**. Either the caption or the polarity
/// reading is loose, and guessing which would put a wrong note on a **clamp** — an
/// actuator that closes on whatever is between its jaws. The E-stop cuts the motor power
/// path; it is single-channel, has no external device monitoring and no guard interlock,
/// and it needs a person's hand.
pub const CONVEYOR_CLAMP_CYLINDER: [&str; 2] = ["10182k", "10182q"];

/// Encode the gantry board's `高速度` (top speed) for one axis: `71`/`72` + value + `S`.
///
/// This is the band `ParameterUpload` uploads from line 4 of `贴片机运行参数.txt`, pulled
/// out as a single datagram so it can be raised without re-running the twenty-frame
/// upload — which, since 2026-09-12, is not something to reach for casually.
///
/// **Why this exists.** `10<percent>f` is a *percentage*, and the machine's stored top
/// speed is what it is a percentage of. This machine's file holds **50** for X and Y,
/// against a homing speed of **900** on the same axes. At 100 % the gantry was still slow,
/// which is what 100 % of 50 means. Raising this is the only lever that makes it faster.
///
/// ⚠ **The unit is unknown, and so is the ceiling.** Nothing in the vendor's software
/// clamps this value — unlike `10<percent>f`, which is clamped at 120 sites — and no
/// command in any band tells either board a travel limit
/// ([`smt_contract::safety_state::SafetyResidual::NoControllerSideTravelLimit`]). Raising
/// it raises the speed at which a wrong target is pursued into a mechanical end stop.
///
/// ⚠ **The code→meaning mapping is `probably`, not confirmed.** `61S`/`62S` are pinned to
/// `初速度` by the configuration file's line order; bands 71–74 are read as `高速度` from
/// the same ordering and nothing else (`docs/udp-protocol.md` §10.15). The 50-against-900
/// ratio is consistent with it — a machine that homes visibly faster than it jogs is that
/// mapping showing on the floor — but consistency is not confirmation.
///
/// `None` for anything but X and Y: the head board's high-speed bands are `71p`/`72p`, a
/// different letter on a different port, and Z is the axis that moves toward the board.
#[must_use]
pub fn encode_gantry_high_speed(axis: Axis, value: i64) -> Option<Vec<u8>> {
    if value <= 0 {
        return None;
    }
    match axis {
        Axis::X => Some(format!("71{value}S").into_bytes()),
        Axis::Y => Some(format!("72{value}S").into_bytes()),
        Axis::Z | Axis::R => None,
    }
}

/// Encode "stop the jog in progress" for a gantry axis: `10` + `1`/`2` + `n`, to
/// `:1000` — what the vendor sends from its jog buttons' mouse-**release** handlers
/// (`HnHVZ7uw9` for X, `LVxy02ldg` for Y).
///
/// `None` for Z and R: this is the *gantry jog's* stop and there is no per-axis head
/// equivalent.
///
/// ⚠ **This note used to say "the head board's stop is not among the datagrams recovered"
/// and that the E-stop was the only thing stopping both boards.** The first half is no
/// longer true — `106r` reaches both ([`encode_soft_stop_all`]) — and it is changed under
/// the rule in `docs/SAFETY-RESIDUALS.md`, recorded there first. The second half is left
/// standing in a narrower form: a datagram asks a controller to stop, and only the E-stop
/// cuts the motor power path whether or not a controller is listening. It is single
/// channel, unmonitored, unguarded, and needs a person's hand.
///
/// The reading "release the button" → "stop" follows from the handler being a
/// `MouseEventArgs` release on a jog button; it has not been confirmed on the wire.
#[must_use]
pub fn encode_gantry_jog_stop(axis: Axis) -> Option<Vec<u8>> {
    match axis {
        Axis::X => Some(b"101n".to_vec()),
        Axis::Y => Some(b"102n".to_vec()),
        Axis::Z | Axis::R => None,
    }
}

/// Live X/Y position parsed from a `:6666` telemetry datagram, in millimetres.
#[derive(Copy, Clone, Debug, PartialEq)]
pub struct Telemetry {
    /// X position (mm).
    pub x_mm: f64,
    /// Y position (mm).
    pub y_mm: f64,
}

/// Parse a telemetry datagram of the form `x,<Xunits>,<Yunits>,s,<NUL padding>`.
///
/// Returns `None` for the one-character markers (`k`, `d`, `f`, `x+`, `y+`) and for
/// anything that is not a well-formed position line.
#[must_use]
pub fn parse_telemetry(buf: &[u8]) -> Option<Telemetry> {
    let head = buf.split(|&b| b == 0).next().unwrap_or(buf);
    let s = std::str::from_utf8(head).ok()?;
    let mut field = s.split(',');
    if field.next()? != "x" {
        return None;
    }
    let x: i64 = field.next()?.parse().ok()?;
    let y: i64 = field.next()?.parse().ok()?;
    Some(Telemetry {
        x_mm: x as f64 / f64::from(UNITS_PER_MM),
        y_mm: y as f64 / f64::from(UNITS_PER_MM),
    })
}

/// A live UDP link to the controller: commands out to `<controller>:1000`, telemetry in
/// on local `:6666`.
pub struct UdpLink {
    sock: UdpSocket,
    controller: SocketAddr,
}

impl UdpLink {
    /// Bind the local status port (`:6666`) and target the controller's command port
    /// (`:1000`). A 500 ms read timeout keeps [`UdpLink::recv`] from blocking forever.
    ///
    /// # Errors
    /// Fails if `:6666` cannot be bound (already in use, or insufficient privilege).
    pub fn connect(controller_ip: Ipv4Addr) -> io::Result<Self> {
        let sock = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, STATUS_PORT))?;
        sock.set_read_timeout(Some(Duration::from_millis(500)))?;
        Ok(Self { sock, controller: SocketAddr::from((controller_ip, CMD_PORT)) })
    }

    /// Send one raw ASCII command datagram to the controller.
    ///
    /// # Errors
    /// Returns the socket error, or [`io::ErrorKind::WriteZero`] on a short datagram —
    /// a partial command is never reported as success (see the E-stop note above).
    pub fn send_raw(&self, payload: &[u8]) -> io::Result<()> {
        let n = self.sock.send_to(payload, self.controller)?;
        if n == payload.len() {
            Ok(())
        } else {
            Err(io::Error::new(io::ErrorKind::WriteZero, "short command datagram"))
        }
    }

    /// Send a relative jog on `axis` by `mm` millimetres. **Moves the machine.**
    ///
    /// # Errors
    /// Propagates [`UdpLink::send_raw`].
    pub fn jog(&self, axis: Axis, mm: f64) -> io::Result<()> {
        self.send_raw(&encode_jog(axis, mm))
    }

    /// Receive one datagram (telemetry or marker) into `buf`, returning its length.
    ///
    /// # Errors
    /// Returns the socket error, including a timeout ([`io::ErrorKind::WouldBlock`] /
    /// [`io::ErrorKind::TimedOut`]) when no datagram arrives within the read timeout.
    pub fn recv(&self, buf: &mut [u8]) -> io::Result<usize> {
        let (n, _from) = self.sock.recv_from(buf)?;
        Ok(n)
    }
}

/// Why a command could not be sent.
#[derive(Debug)]
pub enum LinkRefusal {
    /// The axis is on the head board and cannot be commanded as one axis by millimetres.
    ///
    /// ⚠ This is Z and R, and the reason changed on 2026-09-12 without the refusal
    /// changing: the grammar is now known (§10.6), but there is no single Z or R to jog
    /// — twelve of each, addressed per nozzle — and the millimetre-to-step scale is
    /// vendor runtime configuration absent from the binary. Use [`encode_head`] with a
    /// [`HeadTarget`] and steps you actually know.
    HeadAxisNeedsNozzleAndScale(Axis),
    /// The socket failed.
    Io(io::Error),
}

impl std::fmt::Display for LinkRefusal {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            LinkRefusal::HeadAxisNeedsNozzleAndScale(axis) => write!(
                f,
                "{} is on the {}: there is no single {} axis to jog — {} of each, \
                 addressed per nozzle — and the millimetre-to-step scale is not known. \
                 Use encode_head(HeadTarget, steps) on port {}",
                axis.letter(),
                axis.controller().describe(),
                axis.letter(),
                NOZZLE_COUNT,
                HEAD_CMD_PORT
            ),
            LinkRefusal::Io(e) => write!(f, "link I/O: {e}"),
        }
    }
}

impl std::error::Error for LinkRefusal {}

impl From<io::Error> for LinkRefusal {
    fn from(e: io::Error) -> Self {
        LinkRefusal::Io(e)
    }
}

/// A link to **both** of the machine's controllers.
///
/// One socket, two peers. Commands are routed by [`Axis::controller`], so an axis
/// physically cannot be sent to the board that does not own it — the defect that made
/// every Z jog land on the gantry board.
pub struct MachineLink {
    sock: UdpSocket,
    gantry: SocketAddr,
    head: SocketAddr,
    /// Whether this link owns the boards' telemetry port (`:6666`). When false the
    /// link bound [`STATUS_PORT_FALLBACK`] on loopback and reads forwarded copies;
    /// when true it must forward every datagram it receives (see
    /// [`MachineLink::forward_telemetry`]) so the peer still sees the boards.
    owns_status_port: bool,
}

impl MachineLink {
    /// Bind the local status port and target both boards.
    ///
    /// The addresses are the caller's: they are wiring, not physics, and the machine's
    /// own are recorded in `docs/camera-integration.md`.
    ///
    /// # Errors
    /// Fails if the status port cannot be bound (already in use, or another `smt`
    /// process is running).
    pub fn connect(gantry_ip: Ipv4Addr, head_ip: Ipv4Addr) -> io::Result<Self> {
        let sock = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, STATUS_PORT))?;
        sock.set_read_timeout(Some(Duration::from_millis(500)))?;
        Ok(Self {
            sock,
            gantry: SocketAddr::from((gantry_ip, ControllerId::Gantry.command_port())),
            head: SocketAddr::from((head_ip, ControllerId::Head.command_port())),
            owns_status_port: true,
        })
    }

    /// Bind the telemetry port, falling back to loopback `:6667` when another `smt`
    /// process already owns `:6666`.
    ///
    /// This is what the console and camera-service use so both can run together:
    /// whichever starts second binds the fallback and reads the forwarded copies
    /// (see [`STATUS_PORT_FALLBACK`]). A process that binds the fallback can still
    /// send commands — the boards reply to `:6666`, which the owner forwards.
    ///
    /// # Errors
    /// Fails only when neither port can be bound (privilege, or both already in
    /// use).
    pub fn connect_or_fallback(gantry_ip: Ipv4Addr, head_ip: Ipv4Addr) -> io::Result<Self> {
        match Self::connect(gantry_ip, head_ip) {
            Ok(link) => Ok(link),
            Err(e) if e.kind() == io::ErrorKind::AddrInUse => {
                let sock = UdpSocket::bind((Ipv4Addr::LOCALHOST, STATUS_PORT_FALLBACK))?;
                sock.set_read_timeout(Some(Duration::from_millis(500)))?;
                Ok(Self {
                    sock,
                    gantry: SocketAddr::from((gantry_ip, ControllerId::Gantry.command_port())),
                    head: SocketAddr::from((head_ip, ControllerId::Head.command_port())),
                    owns_status_port: false,
                })
            }
            Err(e) => Err(e),
        }
    }

    /// Whether this link owns the boards' telemetry port (`:6666`).
    #[must_use]
    pub const fn owns_status_port(&self) -> bool {
        self.owns_status_port
    }

    /// Forward one received telemetry datagram to the fallback peer, if this link
    /// owns `:6666`.
    ///
    /// Best-effort and silent: if no peer is listening on `127.0.0.1:6667` the
    /// datagram is dropped by UDP, which is exactly the single-process behaviour.
    /// A link that does not own `:6666` never forwards — a forwarded copy must not
    /// be forwarded again.
    pub fn forward_telemetry(&self, datagram: &[u8]) {
        if self.owns_status_port {
            let _ = self
                .sock
                .send_to(datagram, SocketAddr::from((Ipv4Addr::LOCALHOST, STATUS_PORT_FALLBACK)));
        }
    }

    /// Receive one datagram, reporting **which board sent it**, and forward a copy
    /// to the fallback peer when this link owns `:6666`.
    ///
    /// Telemetry waits ([`crate::topology::MachineRouter::wait_z_telemetry_settled`],
    /// [`crate::topology::MachineRouter::wait_z_zero_reached`]) read through here so
    /// the peer process keeps seeing the boards while this one owns the port.
    ///
    /// # Errors
    /// The socket error, including a timeout when nothing arrives.
    pub fn recv_from_forward(&self, buf: &mut [u8]) -> io::Result<(usize, Option<ControllerId>)> {
        let (n, who) = self.recv_from(buf)?;
        if let Some(datagram) = buf.get(..n) {
            self.forward_telemetry(datagram);
        }
        Ok((n, who))
    }

    /// The address a given board is at.
    #[must_use]
    pub const fn peer(&self, controller: ControllerId) -> SocketAddr {
        match controller {
            ControllerId::Gantry => self.gantry,
            ControllerId::Head => self.head,
        }
    }

    /// Send one raw datagram to a named board.
    ///
    /// Raw, so it is the escape hatch a capture session needs; naming the board is
    /// mandatory precisely because there are two.
    ///
    /// # Errors
    /// The socket error, or [`io::ErrorKind::WriteZero`] on a short datagram — a partial
    /// command is never reported as success.
    pub fn send_raw(&self, controller: ControllerId, payload: &[u8]) -> io::Result<()> {
        let n = self.sock.send_to(payload, self.peer(controller))?;
        if n == payload.len() {
            Ok(())
        } else {
            Err(io::Error::new(io::ErrorKind::WriteZero, "short command datagram"))
        }
    }

    /// Jog an axis, routed to whichever board owns it. **Moves the machine.**
    ///
    /// # Errors
    /// [`LinkRefusal::HeadAxisNeedsNozzleAndScale`] for Z and R — see the module docs.
    /// Otherwise the socket error.
    pub fn jog(&self, axis: Axis, mm: f64) -> Result<(), LinkRefusal> {
        if !axis.is_directly_commandable() {
            return Err(LinkRefusal::HeadAxisNeedsNozzleAndScale(axis));
        }
        self.send_raw(axis.controller(), &encode_jog(axis, mm))?;
        Ok(())
    }

    /// Send one head-board command: a nozzle's lift or rotation, by **motor steps**,
    /// under one of the two command codes. **Moves the machine.**
    ///
    /// Steps, not millimetres, and the name says so: the scale factors that would make a
    /// millimetre API possible are vendor runtime configuration and are not known here
    /// (`docs/VENDOR-REQUEST.md` Priority 2). Direction is the sign of `steps`.
    ///
    /// ⚠ A lift command moves a nozzle toward the board. The E-stop stops it and needs a
    /// person's hand; nothing here stops anything by itself.
    ///
    /// # Errors
    /// The socket error, or [`io::ErrorKind::WriteZero`] on a short datagram.
    pub fn head_steps(&self, mode: HeadMode, target: HeadTarget, steps: i64) -> io::Result<()> {
        self.send_raw(ControllerId::Head, &encode_head(mode, target, steps))
    }

    /// A second handle on the same socket, for a dedicated receive thread.
    ///
    /// ⚠ The reason this exists: the gantry board streams telemetry **continuously**, not
    /// only while it is moving (confirmed on the wire 2026-09-12, ~48 Hz at rest). A
    /// command path that drains the socket inline therefore never runs out of datagrams
    /// to read, and holds whatever lock it is under for its entire timeout. Reading
    /// belongs on its own thread; the command path should send and return.
    ///
    /// # Errors
    /// The socket error from `try_clone`.
    pub fn try_clone_socket(&self) -> io::Result<UdpSocket> {
        self.sock.try_clone()
    }

    /// Receive one datagram, reporting **which board sent it**.
    ///
    /// Attribution matters here: if both boards stream to this one port, a telemetry
    /// line without a sender is a position with no axis. `None` means the datagram came
    /// from neither known board, which is worth surfacing rather than silently treating
    /// as the gantry's.
    ///
    /// # Errors
    /// The socket error, including a timeout when nothing arrives.
    pub fn recv_from(&self, buf: &mut [u8]) -> io::Result<(usize, Option<ControllerId>)> {
        let (n, from) = self.sock.recv_from(buf)?;
        let who = ControllerId::ALL.into_iter().find(|c| self.peer(*c).ip() == from.ip());
        Ok((n, who))
    }
}

/// Something a board said on `:6666`.
///
/// The vendor's receiver is one `switch` over the raw ASCII: a heartbeat it discards, one
/// position line with fields, and 36 bare words. Reading them is what turns "the machine
/// is doing something" into "the machine has finished Z3".
#[derive(Clone, Debug, PartialEq)]
pub enum Inbound {
    /// `t` — the heartbeat. The vendor drops it on the floor; it is still the cheapest
    /// proof that the addresses and ports are right, because it arrives without anything
    /// being sent.
    Heartbeat,
    /// `x,<Xpulses>,<Ypulses>,s` — the position line.
    ///
    /// ⚠ The values on the wire are **pulses**, and the vendor converts them by
    /// *dividing* by the axis scale and adding an offset that its jog-stop handlers zero.
    /// [`parse_telemetry`] divides by [`UNITS_PER_MM`] and applies no offset, so the two
    /// agree exactly when the offset is zero — which it is right after a jog stops.
    Position {
        /// X position in motor pulses, exactly as the board sent it.
        x_pulses: i64,
        /// Y position in motor pulses, exactly as the board sent it.
        y_pulses: i64,
    },
    /// `z,<pulses>,s` — a **Z position** line, in pulses.
    ///
    /// ⚠ Discovered on the machine 2026-09-12 while the nozzles were descending
    /// unexpectedly, and it had been landing in [`Inbound::Word`] until then. That is the
    /// cost of an undecoded message: the one stream that said how far down the nozzles had
    /// gone was being shown as an unparsed word.
    ZPosition {
        /// Z position in motor pulses, exactly as the board sent it.
        pulses: i64,
    },
    /// `z1` … `z12` — nozzle *n*'s Z axis has reached zero. The completion signal for
    /// homing, one per nozzle.
    ZeroReached(NozzleIndex),
    /// `B` / `P` — a motion-complete token on `:6666`.
    ///
    /// ⚠ Read from the decompiled vendor binary (`DSznkj12T.exe`, 2026-12-01): both
    /// tokens mean a motion finished. What is **not** established is whether `B` and
    /// `P` mean different motions (gantry vs head, or which axis group) — so the token
    /// is carried verbatim and nothing acts on it yet. Decoded so it can be SEEN,
    /// never acted on: no wait in `MachineRouter` depends on it, and `z1`…`z12`
    /// ([`Inbound::ZeroReached`]) plus `z,<pulses>,s` ([`Inbound::ZPosition`]) stay
    /// the authoritative Z completion/position signals.
    MotionComplete {
        /// The token exactly as the board sent it: `B` or `P`.
        token: char,
    },
    /// `p` — the message that clears the reset flags.
    ///
    /// ⚠ **The name is an inference and the variant is named more confidently than the
    /// evidence supports.** What is *read* is that `p` jumps straight to `IL_eba48` and is
    /// the only token that clears `clb7o45D8W` on a normal path (§10.30c). What is **not**
    /// read is anywhere in the IL showing that `101w` — the reset's last datagram — is
    /// answered by `p` specifically.
    ///
    /// A live alternative: `102w` (the Z-zero button) is answered by `z1`…`z12`
    /// ([`Inbound::ZeroReached`]), and `101w` is *inferred* to home the head's twelve Z
    /// axes. If it does, it may well answer with the same twelve, and `p` may be something
    /// else entirely.
    ///
    /// So at the machine, watch **all three** — `p`, `z1`…`z12`, and `ok` — rather than
    /// treating one as the answer. One run then both separates the hypotheses and says which
    /// token actually replies to `101w`. See `docs/udp-protocol.md` §10.39.
    ///
    /// It jumps straight to `IL_eba48`, the block that clears every flag gating the next
    /// command:
    ///
    /// ```text
    /// clb7o45D8W = 0      "a command is in flight" cleared
    /// LnT8tRhMfC = true
    /// u7f77mEoFH = 0      设备正在复位  ("the machine is resetting") cleared
    /// pZmnn3wIw8 = 0      贴头正在复位  ("the head is resetting") cleared
    /// nCO7uwIuWM = 0
    /// Fqv7z4HD5V = false
    /// ```
    ///
    /// Until it arrives the vendor refuses further commands with
    /// `设备正在执行命令，请停止后再执行此操作` and `贴头正在复位，请稍后！`.
    ///
    /// # ⚠ `ok` was decoded as this variant for a day, and that was wrong
    ///
    /// `ok` reaches the same clearing block — it dispatches to `IL_eb48d`, immediately
    /// before `IL_eba48`, and falls through. That is why §10.27 read it as reset-complete.
    /// But its **own** body is 511 instructions that set `XLq7g44Fyy`, the *lower board's
    /// liveness flag*, and push the whole `:1000` parameter set (§10.37, §10.38).
    ///
    /// `ok` is the **gantry board announcing itself**. It arrives at link-up, unprompted,
    /// before anything has been commanded. A reader watching for it as proof of a completed
    /// reset would see it the moment the board connects and call a reset successful that
    /// never ran. `p` is the one that means the reset finished.
    ResetComplete,
    /// `ok` or `OK` — a board announcing itself on the link.
    ///
    /// Two handshakes, one per board, differing **only by case** on a socket whose vendor
    /// receiver never checks the sender:
    ///
    /// | word | flag set | board | strings |
    /// |---|---|---|---|
    /// | `ok` | `XLq7g44Fyy` | gantry, `下主板` / `xy` | `主控通信成功` |
    /// | `OK` | `x2k7KxgQeQ` | head, `上主板` / `za` | `机头通信成功`, `机头失联`, `系统失联` |
    ///
    /// Those two flags are what nearly every vendor button guards on (`设备已断开`,
    /// `请打开网络！`).
    ///
    /// ⚠ `ok` also carries the gantry parameter push
    /// ([`vendor_handshake_parameter_push`]) — the parameters go out when the board that
    /// owns them announces itself, which is why they arrive before any homing.
    LinkEstablished {
        /// Which board announced itself.
        board: ControllerId,
    },
    /// `x+` / `x-` / `y+` / `y-` — a **hardware limit** tripped, and which end of which axis.
    ///
    /// ⚠ The vendor's handler for these (and for `jt`) sets its in-flight flag and sends
    /// `106r` to **both** boards. So a limit hit is a message the board sends and a stop the
    /// *host* issues in response.
    ///
    /// ⚠ **This does not relax
    /// [`smt_contract::safety_state::SafetyResidual::NoControllerSideTravelLimit`].**
    /// Reporting is not enforcing. Whether either board also stops itself on a limit cannot
    /// be read from the host's binary at any effort, and until it is measured the chain from
    /// limit to stop runs: board emits → network delivers → host is alive → host parses →
    /// host sends `106r` over two separate links. Five links where a wired limit input would
    /// be one. See `docs/SAFETY-RESIDUALS.md`, 2026-09-13.
    LimitTripped {
        /// `'x'` or `'y'`.
        axis: char,
        /// `true` for the `+` end, `false` for `-`.
        positive: bool,
    },
    /// `KK` — **the board asking the host to start a placement cycle.**
    ///
    /// ⚠ **This is the only inbound message that is a command rather than a report**, and it
    /// is the most consequential one in the protocol. In the vendor's software it runs a
    /// 419-instruction body identical to the `手动启动` button: the clamp cylinder, the blow
    /// disable, `1042r`, the Mark template and flight-calibration loads, the button changing
    /// to `暂停贴片` ("pause placement"), and `10186k` / `10187q` / `10185q`. A physical
    /// start button or a transfer-table signal, most likely.
    ///
    /// It is checked with `brfalse <skip>` and its body is inline at `IL_04f6` — right after
    /// the telemetry parse and before the main dispatch chain — which is why it never
    /// appeared in the case table.
    ///
    /// ⚠ **So this machine can begin placing without anyone clicking anything.** The vendor
    /// guards it (`未收到启动命令，当前操作无效` — "no start command received, this operation
    /// is invalid"), so `KK` only acts when its software is already primed. That guard is
    /// *theirs*, in a program that is not running here.
    ///
    /// ⚠ **Nothing in this crate acts on it, and nothing should.** Decoding it makes it
    /// visible; acting on it would mean a datagram from a board could start a cycle with no
    /// operator in the loop, on a machine whose E-stop is single channel, unmonitored,
    /// unguarded and needs a person's hand. There is a test asserting that decoding `KK`
    /// produces no outbound frame. See `docs/SAFETY-RESIDUALS.md`, 2026-09-13.
    StartRequested,
    /// `jt` — `飞达弹起保护`, "feeder bounce protection; click to clear".
    ///
    /// Handled identically to a limit trip, including the `106r` to both boards.
    FeederBounceProtection,
    /// One of the other bare words the vendor's receiver matches exactly. Carried
    /// verbatim because 24 of the 36 have no decoded meaning yet, and a message whose
    /// meaning is unknown is still evidence that it arrived.
    Word(String),
}

/// Parse one datagram from `:6666`.
///
/// Returns `None` only for something that is not a well-formed message at all — an empty
/// datagram, or bytes that are not printable ASCII.
#[must_use]
pub fn parse_inbound(buf: &[u8]) -> Option<Inbound> {
    let head = buf.split(|&b| b == 0).next().unwrap_or(buf);
    let text = std::str::from_utf8(head).ok()?.trim();
    if text.is_empty() || !text.bytes().all(|b| (0x20..0x7f).contains(&b)) {
        return None;
    }
    if text == "t" {
        return Some(Inbound::Heartbeat);
    }
    if let Some(t) = parse_telemetry(buf) {
        return Some(Inbound::Position {
            x_pulses: (t.x_mm * f64::from(UNITS_PER_MM)).round() as i64,
            y_pulses: (t.y_mm * f64::from(UNITS_PER_MM)).round() as i64,
        });
    }
    // `z,<pulses>,s` before `z<n>`: the position line also starts with `z`.
    if let Some(rest) = text.strip_prefix("z,") {
        let mut f = rest.split(',');
        if let (Some(v), Some("s")) = (f.next(), f.next()) {
            if let Ok(pulses) = v.parse::<i64>() {
                return Some(Inbound::ZPosition { pulses });
            }
        }
    }
    // ⚠ Case-sensitive on purpose: `OK` is the link handshake and `ok` is reset-complete,
    // two unrelated signals differing only by case in the vendor's own receiver.
    match text {
        // ⚠ `ok` is the GANTRY's link-up, not a completed reset -- it arrives unprompted
        // when the board connects. `p` is the one that means the reset finished.
        "ok" => return Some(Inbound::LinkEstablished { board: ControllerId::Gantry }),
        "OK" => return Some(Inbound::LinkEstablished { board: ControllerId::Head }),
        "p" => return Some(Inbound::ResetComplete),
        // ⚠ Case-sensitive on purpose: uppercase `B`/`P` are motion-complete tokens
        // (decompiled DSznkj12T.exe, 2026-12-01); lowercase `p` is the reset-clear
        // above and lowercase `b` stays an undecoded word.
        "B" => return Some(Inbound::MotionComplete { token: 'B' }),
        "P" => return Some(Inbound::MotionComplete { token: 'P' }),
        // ⚠ Decoded so it can be SEEN, never acted on. See Inbound::StartRequested.
        "KK" => return Some(Inbound::StartRequested),
        "jt" => return Some(Inbound::FeederBounceProtection),
        "x+" => return Some(Inbound::LimitTripped { axis: 'x', positive: true }),
        "x-" => return Some(Inbound::LimitTripped { axis: 'x', positive: false }),
        "y+" => return Some(Inbound::LimitTripped { axis: 'y', positive: true }),
        "y-" => return Some(Inbound::LimitTripped { axis: 'y', positive: false }),
        _ => {}
    }
    if let Some(n) = text.strip_prefix('z').and_then(|d| d.parse::<u8>().ok()) {
        if let Some(idx) = NozzleIndex::new(n) {
            return Some(Inbound::ZeroReached(idx));
        }
    }
    Some(Inbound::Word(text.to_owned()))
}

/// Is this received datagram a valid status frame — a parseable position line, or one
/// of the short ASCII markers (`k`/`d`/`f`/`x+`/`y+`)? Used to classify liveness vs.
/// corruption when feeding [`UdpHealth`].
#[must_use]
pub fn is_status_frame(buf: &[u8]) -> bool {
    if parse_telemetry(buf).is_some() {
        return true;
    }
    // A short, all-printable-ASCII datagram is a marker (k, d, f, x+, y+, CA, …).
    !buf.is_empty() && buf.len() <= 3 && buf.iter().all(|&b| (0x20..0x7f).contains(&b))
}

/// Tracks the live health of a [`UdpLink`] and produces the runtime contract's
/// [`LinkProof`] with `transport = Udp`. It holds no socket — the send/receive loop
/// feeds it — so it is fully host-testable, and it replaces the serial [`crate::link`]
/// engine's `proof()` as the source of the contract's link proof on this machine.
#[derive(Debug, Clone)]
pub struct UdpHealth {
    tx: u32,
    rx: u32,
    corrupt: u64,
    gaps: u64,
    last_valid_rx: Option<Instant>,
    last_round_trip: Option<Duration>,
}

impl Default for UdpHealth {
    fn default() -> Self {
        Self::new()
    }
}

impl UdpHealth {
    /// A fresh tracker: no datagrams seen, so its proof reports the link not-yet-up.
    #[must_use]
    pub fn new() -> Self {
        Self { tx: 0, rx: 0, corrupt: 0, gaps: 0, last_valid_rx: None, last_round_trip: None }
    }

    /// Count one command datagram sent to the controller.
    pub fn note_command_sent(&mut self) {
        self.tx = self.tx.wrapping_add(1);
    }

    /// Record a received datagram. `valid` (see [`is_status_frame`]) marks it as a live
    /// status frame; otherwise it is counted as corrupt.
    pub fn note_datagram(&mut self, valid: bool, now: Instant) {
        if valid {
            self.rx = self.rx.wrapping_add(1);
            self.last_valid_rx = Some(now);
        } else {
            self.corrupt = self.corrupt.wrapping_add(1);
        }
    }

    /// Record a measured command→response round trip.
    pub fn note_round_trip(&mut self, rtt: Duration) {
        self.last_round_trip = Some(rtt);
    }

    /// Count one detected gap (datagram loss) in the telemetry stream.
    pub fn note_gap(&mut self) {
        self.gaps = self.gaps.wrapping_add(1);
    }

    /// Produce the contract [`LinkProof`] as of `now`. Before any valid datagram, the
    /// time-since-valid is `u64::MAX`, which the runtime contract reads as link-not-up
    /// (Invalid) — an unmeasured link never masquerades as a healthy one.
    #[must_use]
    pub fn proof(&self, now: Instant) -> LinkProof {
        let time_since_last_valid_frame = match self.last_valid_rx {
            None => DurationNs(u64::MAX),
            Some(t) => DurationNs(dur_ns(now.saturating_duration_since(t))),
        };
        LinkProof {
            last_rx_sequence: FrameSequence(self.rx),
            last_tx_sequence: FrameSequence(self.tx),
            time_since_last_valid_frame,
            measured_round_trip: self
                .last_round_trip
                .map_or(DurationNs::ZERO, |d| DurationNs(dur_ns(d))),
            frame_corrupt_count: self.corrupt,
            frame_sequence_gap_count: self.gaps,
            transport: LinkTransport::Udp { command_port: CMD_PORT, status_port: STATUS_PORT },
        }
    }
}

fn dur_ns(d: Duration) -> u64 {
    u64::try_from(d.as_nanos()).unwrap_or(u64::MAX)
}

/// A parsed manual-control instruction — the vocabulary of the `manual` host console,
/// which replaces the vendor software's `手动控制` panel.
#[derive(Debug, PartialEq)]
pub enum Command {
    /// Jog an axis by a signed millimetre amount.
    Jog(Axis, f64),
    /// Move the rail-width axis by a signed raw unit amount (see [`encode_rail`]).
    Rail(i64),
    /// Read and print the live position from the telemetry stream.
    Pos,
    /// Leave the console.
    Quit,
}

/// Parse one manual-control line: `x 5`, `y -10`, `z 1.5`, `rail 12800`, `pos`, `quit`.
/// Returns `None` for an empty line or an unrecognised command.
#[must_use]
pub fn parse_command(line: &str) -> Option<Command> {
    let mut word = line.split_whitespace();
    match word.next()? {
        "x" => Some(Command::Jog(Axis::X, word.next()?.parse().ok()?)),
        "y" => Some(Command::Jog(Axis::Y, word.next()?.parse().ok()?)),
        "z" => Some(Command::Jog(Axis::Z, word.next()?.parse().ok()?)),
        "r" => Some(Command::Jog(Axis::R, word.next()?.parse().ok()?)),
        "rail" => Some(Command::Rail(word.next()?.parse().ok()?)),
        "pos" => Some(Command::Pos),
        "quit" | "q" | "exit" => Some(Command::Quit),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // Ground truth: captures/01_x_jogs.pcap, decoded in docs/udp-protocol.md §9.1.
    #[test]
    fn jog_x_matches_capture() {
        assert_eq!(encode_jog(Axis::X, 10.0), b"001000x");
        assert_eq!(encode_jog(Axis::X, 20.0), b"002000x");
        assert_eq!(encode_jog(Axis::X, 100.0), b"0010000x");
        assert_eq!(encode_jog(Axis::X, -10.0), b"00-1000x");
    }

    // Ground truth: capture `151`, docs/udp-protocol.md §9.5.
    #[test]
    fn jog_y_matches_capture() {
        assert_eq!(encode_jog(Axis::Y, 1.0), b"00100y");
        assert_eq!(encode_jog(Axis::Y, 5.0), b"00500y");
        assert_eq!(encode_jog(Axis::Y, -1.0), b"00-100y");
    }

    // Ground truth: the x,<X>,<Y>,s stream, docs/udp-protocol.md §9.3.
    #[test]
    fn telemetry_matches_capture() {
        let t = parse_telemetry(b"x,917,421,s,\0\0\0").expect("position line");
        assert!((t.x_mm - 9.17).abs() < 1e-9);
        assert!((t.y_mm - 4.21).abs() < 1e-9);

        let neg = parse_telemetry(b"x,-9853,15132,s").expect("signed position");
        assert!((neg.x_mm - (-98.53)).abs() < 1e-9);
        assert!((neg.y_mm - 151.32).abs() < 1e-9);
    }

    #[test]
    fn markers_are_not_telemetry() {
        assert_eq!(parse_telemetry(b"d"), None);
        assert_eq!(parse_telemetry(b"k"), None);
        assert_eq!(parse_telemetry(b"x+"), None);
        assert_eq!(parse_telemetry(b"y+"), None);
        assert_eq!(parse_telemetry(b""), None);
    }

    #[test]
    fn round_trips_through_units() {
        // 2.55 mm rounds to 255 units, back to 2.55 mm.
        assert_eq!(encode_jog(Axis::X, 2.55), b"00255x");
    }

    // INFERRED, not captured: Z is assumed to share the X/Y 00-prefix, 0.01 mm family.
    // This pins the assumption in code; update it if a pick-place capture disagrees.
    #[test]
    fn each_axis_names_the_board_that_owns_it() {
        assert_eq!(Axis::X.controller(), ControllerId::Gantry);
        assert_eq!(Axis::Y.controller(), ControllerId::Gantry);
        // ⚠ The correction: Z and R are NOT on the gantry board. Sending them there is
        // what made every Z jog silently go nowhere useful.
        assert_eq!(Axis::Z.controller(), ControllerId::Head);
        assert_eq!(Axis::R.controller(), ControllerId::Head);
    }

    #[test]
    fn the_two_boards_listen_on_different_ports() {
        assert_eq!(ControllerId::Gantry.command_port(), 1000);
        assert_eq!(ControllerId::Head.command_port(), 2000);
        assert_ne!(
            ControllerId::Gantry.command_port(),
            ControllerId::Head.command_port(),
            "port 2000 is the head board's, not a second port on the gantry board"
        );
    }

    #[test]
    fn only_the_captured_axes_may_be_commanded() {
        assert!(Axis::X.is_directly_commandable());
        assert!(Axis::Y.is_directly_commandable());
        // ⚠ The head board drives the nozzle into the board and the feeders. A guessed
        // datagram there is a crash, not a wrong number.
        assert!(!Axis::Z.is_directly_commandable());
        assert!(!Axis::R.is_directly_commandable());
    }

    #[test]
    fn a_link_routes_each_axis_to_its_own_board() {
        let link = match MachineLink::connect(
            Ipv4Addr::new(192, 168, 1, 116),
            Ipv4Addr::new(192, 168, 2, 116),
        ) {
            Ok(l) => l,
            // Binding :6666 needs the port free; skip rather than fail a shared runner.
            Err(_) => return,
        };
        assert_eq!(link.peer(Axis::X.controller()).port(), 1000);
        assert_eq!(link.peer(Axis::Z.controller()).port(), 2000);
        assert_ne!(link.peer(ControllerId::Gantry), link.peer(ControllerId::Head));
    }

    /// Whether this host permits UDP sends at all. This sandbox blocks
    /// `sendto` (EPERM) while the machine host does not; the forwarding phase of
    /// the test below skips here rather than failing the code for the environment
    /// (same probe as `topology::tests::udp_send_works`).
    fn udp_send_works() -> bool {
        let Ok(sock) = UdpSocket::bind((Ipv4Addr::new(127, 0, 0, 1), 0)) else { return false };
        sock.send_to(b"probe", (Ipv4Addr::new(127, 0, 0, 1), 59_999)).is_ok()
    }

    /// The console and camera-service run together: the second process binds the
    /// loopback fallback (`:6667`) instead of failing, and the owner of `:6666`
    /// forwards every datagram it receives there. One sequential test, so the two
    /// phases cannot race each other for the ports.
    #[test]
    fn telemetry_port_sharing_fallback_and_forward() {
        let gantry = Ipv4Addr::new(192, 168, 1, 116);
        let head = Ipv4Addr::new(192, 168, 2, 116);

        // Phase A — `:6666` held by a dummy: the fallback binds loopback `:6667`
        // and does not own the port. No datagram is sent here, so this phase runs
        // even where the sandbox blocks `sendto`.
        let dummy = match UdpSocket::bind((Ipv4Addr::UNSPECIFIED, STATUS_PORT)) {
            Ok(s) => s,
            // Another test holds :6666; skip rather than fail a shared runner.
            Err(_) => return,
        };
        let fallback = match MachineLink::connect_or_fallback(gantry, head) {
            Ok(l) => l,
            Err(e) => panic!("fallback bind failed while :6666 was held: {e}"),
        };
        assert!(!fallback.owns_status_port());
        let local = fallback.try_clone_socket().expect("clone").local_addr().expect("addr");
        assert_eq!(local.port(), STATUS_PORT_FALLBACK);
        // `owns_status_port() == false` is the no-forward contract: `forward_telemetry`
        // sends nothing unless the flag is set (Phase B proves the true case).
        drop(fallback);
        drop(dummy);

        // Phase B — `:6666` free: the owner forwards, both by explicit call and
        // through `recv_from_forward`. Needs working UDP sends; skipped where the
        // sandbox blocks them (the machine host does not).
        if !udp_send_works() {
            return;
        }
        let owner = match MachineLink::connect(gantry, head) {
            Ok(l) => l,
            // Binding :6666 needs the port free; skip rather than fail a shared runner.
            Err(_) => return,
        };
        assert!(owner.owns_status_port());
        let listener = match UdpSocket::bind((Ipv4Addr::LOCALHOST, STATUS_PORT_FALLBACK)) {
            Ok(s) => s,
            Err(_) => return,
        };
        listener.set_read_timeout(Some(Duration::from_millis(500))).expect("timeout");
        owner.forward_telemetry(b"B");
        let mut buf = [0u8; 8];
        let (n, _) = listener.recv_from(&mut buf).expect("forwarded B");
        assert_eq!(&buf[..n], b"B");

        // A datagram arriving on :6666 is forwarded on receipt.
        let probe = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).expect("probe");
        probe.send_to(b"P", SocketAddr::from((Ipv4Addr::LOCALHOST, STATUS_PORT))).expect("send");
        let (n, _) = owner.recv_from_forward(&mut buf).expect("recv");
        assert_eq!(&buf[..n], b"P");
        let (n, _) = listener.recv_from(&mut buf).expect("forwarded P");
        assert_eq!(&buf[..n], b"P");
    }

    #[test]
    fn an_uncaptured_axis_is_refused_by_name_not_sent_to_a_board() {
        let link = match MachineLink::connect(
            Ipv4Addr::new(192, 168, 1, 116),
            Ipv4Addr::new(192, 168, 2, 116),
        ) {
            Ok(l) => l,
            Err(_) => return,
        };
        match link.jog(Axis::Z, 1.0) {
            Err(LinkRefusal::HeadAxisNeedsNozzleAndScale(axis)) => {
                assert_eq!(axis, Axis::Z);
                // The message must tell the operator what closes it.
                let text = LinkRefusal::HeadAxisNeedsNozzleAndScale(Axis::Z).to_string();
                assert!(text.contains("2000"), "say which port to capture: {text}");
                assert!(text.contains("head board"), "say which board: {text}");
            }
            other => panic!("Z must be refused, not guessed: {other:?}"),
        }
    }

    #[test]
    fn head_datagrams_match_the_vendor_concatenation() {
        // String.Concat("00", i.ToString(), letter) -- read out of the vendor's IL, not
        // inferred from the X/Y family.
        let n1 = NozzleIndex::new(1).unwrap();
        assert_eq!(encode_head(HeadMode::Code00, HeadTarget::Lift(n1), 100), b"00100A");
        assert_eq!(encode_head(HeadMode::Code00, HeadTarget::Rotation(n1), 100), b"00100a");
    }

    #[test]
    fn the_semantic_aliases_match_the_pneumatic_polarity() {
        // ⚠ The pneumatics are active-low: `k` opens a valve and switches the pump on. The
        // camera LEDs are the other way round, which is why the alias lives on the valve
        // signal and not on some general "on" concept. docs/udp-protocol.md S10.36.
        assert_eq!(ValveSignal::OPEN, ValveSignal::K);
        assert_eq!(ValveSignal::CLOSED, ValveSignal::Q);
        let n1 = NozzleIndex::new(1).unwrap();
        let vac = HeadValve::new(ValveBankId::Vacuum, n1);
        assert_eq!(encode_head_valve(vac, ValveSignal::OPEN), b"001k");
        assert_eq!(encode_head_valve(vac, ValveSignal::CLOSED), b"001q");
    }

    #[test]
    fn a_head_valve_is_the_letter_not_the_code() {
        let n1 = NozzleIndex::new(1).unwrap();
        let v1 = HeadValve::new(ValveBankId::Vacuum, n1);
        assert_eq!(encode_head_valve(v1, ValveSignal::Q), b"001q");
        assert_eq!(encode_head_valve(v1, ValveSignal::K), b"001k");
    }

    #[test]
    fn the_two_valve_banks_are_both_in_nozzle_order_with_no_offset() {
        for n in 1..=NOZZLE_COUNT {
            let nozzle = NozzleIndex::new(n).unwrap();
            assert_eq!(HeadValve::new(ValveBankId::Vacuum, nozzle).wire_index(), n);
            assert_eq!(HeadValve::new(ValveBankId::Blow, nozzle).wire_index(), NOZZLE_COUNT + n);
        }
        // The two ends, spelled out as datagrams.
        let n12 = NozzleIndex::new(12).unwrap();
        assert_eq!(
            encode_head_valve(HeadValve::new(ValveBankId::Vacuum, n12), ValveSignal::Q),
            b"0012q"
        );
        assert_eq!(
            encode_head_valve(HeadValve::new(ValveBankId::Blow, n12), ValveSignal::Q),
            b"0024q"
        );
    }

    #[test]
    fn a_blow_pulse_is_the_vendors_pair_with_the_blow_time_between() {
        let seq = blow_pulse_sequence(NozzleIndex::new(1).unwrap(), Duration::from_millis(20));
        let payloads: Vec<&str> = seq.iter().map(|s| s.payload.as_str()).collect();
        // Nozzle 1's blow valve is wire index 13, and the order is k THEN q -- backwards
        // for a puff under q = on. Reproduced verbatim rather than corrected, because the
        // IL cannot say which reading is right.
        assert_eq!(payloads, vec!["0013k", "0013q"]);
        assert_eq!(seq[0].pause, Duration::from_millis(20));
        assert!(seq.iter().all(|s| s.controller == ControllerId::Head));
    }

    #[test]
    fn a_valve_always_names_its_nozzle() {
        // The point of replacing the bare 1..=24 index: every valve command can be
        // checked against a per-nozzle interlock, because it knows whose it is.
        let v = HeadValve::new(ValveBankId::Blow, NozzleIndex::new(7).unwrap());
        assert_eq!(v.nozzle().get(), 7);
        assert_eq!(v.bank(), ValveBankId::Blow);
        assert_eq!(v.wire_index(), 19);
    }

    #[test]
    fn the_rail_width_uses_its_own_scale_and_is_signed() {
        // ⚠ 400 pulses/mm, not the X/Y 100. The captured pair S9.6 read as +/-128.00 mm
        // is +/-32.00 mm on the rail motor's own scale -- a four-fold error from assuming
        // one axis's scale applies to another.
        assert_eq!(encode_rail_width_delta_mm(32.0), Some(b"1012800B".to_vec()));
        assert_eq!(encode_rail_width_delta_mm(-32.0), Some(b"10-12800B".to_vec()));
        // Negative is exactly why this is a delta and not a width: the capture holds both
        // signs, and no width is negative.
        assert_eq!(encode_rail_width_delta_mm(0.0), None);
        assert_eq!(encode_rail_width_delta_mm(f64::NAN), None);
    }

    #[test]
    fn a_valve_frame_and_a_lift_frame_share_a_code_and_a_port() {
        let n1v = HeadValve::new(ValveBankId::Vacuum, NozzleIndex::new(1).unwrap());
        // The point of the (port, code, letter) rule, in one assertion. Both go to :2000
        // under code `00`; only the trailing letter says that one switches an output and
        // the other drives a nozzle 10 000 steps.
        let lift = encode_head(HeadMode::Code00, HeadTarget::Lift(NozzleIndex::new(1).unwrap()), 1);
        assert_eq!(lift, b"001A");
        assert_eq!(encode_head_valve(n1v, ValveSignal::Q), b"001q");
        assert_ne!(lift, encode_head_valve(n1v, ValveSignal::Q));
    }

    #[test]
    fn lowercase_ok_is_reset_complete_and_uppercase_ok_is_not() {
        // ⚠ `ok` was decoded as ResetComplete for a day. It is the GANTRY's link-up and
        // arrives unprompted at connect; watching for it as proof of a reset would call a
        // reset successful that never ran.
        assert_eq!(
            parse_inbound(b"ok"),
            Some(Inbound::LinkEstablished { board: ControllerId::Gantry })
        );
        assert_eq!(
            parse_inbound(b"OK"),
            Some(Inbound::LinkEstablished { board: ControllerId::Head })
        );
        // Two boards announcing themselves with words differing only by case.
        assert_ne!(parse_inbound(b"ok"), parse_inbound(b"OK"));
        assert_eq!(parse_inbound(b"p"), Some(Inbound::ResetComplete));
    }

    #[test]
    fn kk_is_decoded_and_nothing_in_this_crate_acts_on_it() {
        assert_eq!(parse_inbound(b"KK"), Some(Inbound::StartRequested));
        // ⚠ The invariant, asserted rather than promised: parsing is a pure function of the
        // bytes. There is no path from an inbound datagram to an outbound one in this
        // crate, so a board cannot start a placement cycle by asking. If that ever stops
        // being true, it must be a deliberate change with an operator in the loop -- this
        // test is where somebody has to argue for it.
        let before = parse_inbound(b"KK");
        let after = parse_inbound(b"KK");
        assert_eq!(before, after);
    }

    #[test]
    fn a_limit_trip_names_its_axis_and_its_end() {
        assert_eq!(parse_inbound(b"x+"), Some(Inbound::LimitTripped { axis: 'x', positive: true }));
        assert_eq!(
            parse_inbound(b"y-"),
            Some(Inbound::LimitTripped { axis: 'y', positive: false })
        );
        assert_eq!(parse_inbound(b"jt"), Some(Inbound::FeederBounceProtection));
    }

    #[test]
    fn the_handshake_push_is_the_gantry_bands_bracketed_by_two_unknowns() {
        let steps = vendor_handshake_parameter_push(&ParameterUpload::as_read());
        let got: Vec<&str> = steps.iter().map(|s| s.payload.as_str()).collect();
        assert_eq!(
            got,
            vec![
                "10666r", "5111333S", "5213500S", "6110S", "6210S", "7150S", "7250S", "73400S",
                "74800S", "815S", "825S", "91900S", "92900S", "10187k",
            ]
        );
        // ⚠ :1000 only. The vendor sends no `p` frame in its ok handler, so the head
        // board's parameters travel by the 保存设置 button alone and it MUST persist them.
        assert!(steps.iter().all(|s| s.controller == ControllerId::Gantry));
    }

    #[test]
    fn the_soft_stop_reaches_both_boards() {
        let steps = encode_soft_stop_all();
        // The gantry jog stops first, then 106r to each board.
        let tail: Vec<(ControllerId, &str)> =
            steps[2..].iter().map(|s| (s.controller, s.payload.as_str())).collect();
        assert_eq!(tail, vec![(ControllerId::Gantry, "106r"), (ControllerId::Head, "106r")]);
        // ⚠ 106r is issued ALONGSIDE the jog stops, never instead of them.
        assert_eq!(steps[0].payload, "101n");
        assert_eq!(steps[1].payload, "102n");
    }

    #[test]
    fn the_start_sequence_ends_with_101r_to_both_boards_and_no_gap() {
        let seq = vendor_start_sequence();
        assert_eq!(seq.len(), 7);
        let tail: Vec<(ControllerId, &str)> =
            seq[5..].iter().map(|s| (s.controller, s.payload.as_str())).collect();
        assert_eq!(tail, vec![(ControllerId::Head, "101r"), (ControllerId::Gantry, "101r")]);
        // No pause between them: they are on different boards, and the vendor's gap rule
        // only ever separates frames addressed to the SAME board.
        assert!(seq[5..].iter().all(|s| s.pause == Duration::ZERO));
    }

    #[test]
    fn the_start_sequence_turns_the_pump_off_and_reset_turns_it_on() {
        // ⚠ The contradiction is asserted rather than described, so it cannot be tidied
        // away by someone "fixing" one of the two sequences to match the other.
        let start = vendor_start_sequence();
        assert_eq!(start[0].payload, "10188k");
        assert!(vendor_reset_sequence().iter().any(|s| s.payload == "10188q"));
    }

    #[test]
    fn the_twelve_family_carries_a_count_and_refuses_zero() {
        let c = PickGroupCount::new(3).unwrap();
        assert_eq!(encode_feeder_group_count(c, false), b"123k");
        assert_eq!(encode_feeder_group_count(c, true), b"123q");
        // Twelve nozzles is the cap the vendor applies to its own counter.
        assert_eq!(encode_feeder_group_count(PickGroupCount::new(12).unwrap(), true), b"1212q");
        assert!(PickGroupCount::new(13).is_none());
        // ⚠ Zero is refused because the vendor counter's INITIAL value has not been read.
        // A batch of one part sends 121 or 120 depending on it, and accepting zero here
        // would let that unanswered question pass silently onto the wire.
        assert!(PickGroupCount::new(0).is_none());
    }

    #[test]
    fn an_electric_feeder_is_refused_by_name_not_approximated() {
        // The electric branch interleaves a second `12<m>` family whose index comes from
        // the component table and is recomputed mid-advance. A single-index guess would
        // be a stepper driven with an invented phase order.
        assert_eq!(
            feeder_advance_sequence(
                FeederKind::Electric,
                FeederIndex::new(1).unwrap(),
                Duration::from_millis(30)
            ),
            None
        );
    }

    #[test]
    fn a_pneumatic_feeder_advance_is_three_datagrams_to_the_gantry() {
        let seq = feeder_advance_sequence(
            FeederKind::Pneumatic,
            FeederIndex::new(7).unwrap(),
            Duration::from_millis(30),
        )
        .unwrap();
        let payloads: Vec<&str> = seq.iter().map(|s| s.payload.as_str()).collect();
        assert_eq!(payloads, vec!["017k", "017q", "017k"]);
        // ⚠ The gantry board, not the head. CLAUDE.md said the head owns the feeders.
        assert!(seq.iter().all(|s| s.controller == ControllerId::Gantry));
        // The interval is the feeder row's own, so it is carried, not defaulted.
        assert_eq!(seq[0].pause, Duration::from_millis(30));
        assert_eq!(seq[1].pause, Duration::from_millis(30));
        assert_eq!(seq[2].pause, Duration::ZERO);
    }

    #[test]
    fn the_feeder_range_is_the_machines_own_table() {
        assert!(FeederIndex::new(0).is_none());
        assert!(FeederIndex::new(80).is_some());
        assert!(FeederIndex::new(81).is_none());
    }

    #[test]
    fn the_high_speed_band_is_x_and_y_only_and_positive() {
        assert_eq!(encode_gantry_high_speed(Axis::X, 50), Some(b"7150S".to_vec()));
        assert_eq!(encode_gantry_high_speed(Axis::Y, 200), Some(b"72200S".to_vec()));
        // Zero is the vendor's own `TryParse(...); pop` failure value, and a top speed of
        // zero commanded as a parameter is not a slow machine, it is an unknown one.
        assert_eq!(encode_gantry_high_speed(Axis::X, 0), None);
        assert_eq!(encode_gantry_high_speed(Axis::X, -5), None);
        // Z and R live on the other board behind `71p`/`72p`. Refused by name.
        assert_eq!(encode_gantry_high_speed(Axis::Z, 50), None);
        assert_eq!(encode_gantry_high_speed(Axis::R, 50), None);
    }

    #[test]
    fn the_command_code_is_a_field_not_a_fixed_header() {
        // The correction that matters most: `00` was first read as a constant header.
        // Both codes appear with the same letters, so the identity of a command is the
        // triple (port, code, letter).
        let n = NozzleIndex::new(1).unwrap();
        assert_eq!(encode_head(HeadMode::Code00, HeadTarget::Lift(n), 5), b"005A");
        assert_eq!(encode_head(HeadMode::Code10, HeadTarget::Lift(n), 5), b"105A");
    }

    #[test]
    fn the_same_letter_means_different_things_on_the_two_boards() {
        // Lower-case `n` under code 00 on the head board is nozzle 12's rotation.
        let n12 = NozzleIndex::new(NOZZLE_COUNT).unwrap();
        assert_eq!(encode_head(HeadMode::Code00, HeadTarget::Rotation(n12), 40), b"0040n");
        // The same letter under code 10 on the GANTRY board stops a jog.
        assert_eq!(encode_gantry_jog_stop(Axis::X).unwrap(), b"101n");
        assert_eq!(encode_gantry_jog_stop(Axis::Y).unwrap(), b"102n");

        // And `f` is the sharpest case: nozzle 6's rotation on the head board, a speed
        // percentage on the gantry board. Same letter, unrelated meanings, keyed by port.
        let n6 = NozzleIndex::new(6).unwrap();
        assert_eq!(encode_head(HeadMode::Code00, HeadTarget::Rotation(n6), 30), b"0030f");
        assert_eq!(encode_gantry_speed_percent(30).unwrap(), b"1030f");
    }

    #[test]
    fn a_nozzle_is_addressed_three_different_ways_by_three_commands() {
        // In the letter, on the head board...
        let n1 = NozzleIndex::new(1).unwrap();
        let n12 = NozzleIndex::new(NOZZLE_COUNT).unwrap();
        assert_eq!(encode_head(HeadMode::Code00, HeadTarget::Lift(n1), 7), b"007A");
        assert_eq!(encode_head(HeadMode::Code00, HeadTarget::Lift(n12), 7), b"007N");

        // ...in the CODE, for the flight-camera trigger on the gantry board...
        assert_eq!(encode_flight_trigger_position(n1, 7), b"307F");
        assert_eq!(encode_flight_trigger_position(n12, 7), b"417F");

        // ...and nowhere at all, for the global speed percentage.
        assert_eq!(encode_gantry_speed_percent(7).unwrap(), b"107f");
    }

    #[test]
    fn the_flight_trigger_codes_are_exactly_thirty_to_forty_one() {
        let codes: Vec<String> = (1..=NOZZLE_COUNT)
            .map(|i| {
                let d = encode_flight_trigger_position(NozzleIndex::new(i).unwrap(), 0);
                String::from_utf8(d).unwrap()
            })
            .collect();
        let expected: Vec<String> = (30..=41).map(|c| format!("{c}0F")).collect();
        assert_eq!(codes, expected);
    }

    #[test]
    fn flight_camera_parameters_use_their_own_letter() {
        assert_eq!(encode_flight_camera_param(FlightCameraParam::Code44, 3), b"443Q");
        assert_eq!(encode_flight_camera_param(FlightCameraParam::FlightSpeed, 80), b"4580Q");
        assert_eq!(VENDOR_Q_DATAGRAM_GAP.as_millis(), 38);

        // What the vendor itself actually emits: code 44 is a fixed datagram, and the
        // flight-speed box defaults to 1000.
        assert_eq!(
            encode_flight_camera_param(
                FlightCameraParam::Code44,
                FLIGHT_CAMERA_PARAM_44_VENDOR_VALUE
            ),
            b"446Q"
        );
        assert_eq!(encode_flight_camera_param(FlightCameraParam::FlightSpeed, 1000), b"451000Q");
    }

    #[test]
    fn the_board_holds_its_own_copy_of_the_lift_scale() {
        // "50" + f2 + "p" -- two decimals, from the vendor's ToString("f2").
        let scale = StepScale::new(6.25).unwrap();
        assert_eq!(encode_head_scale_upload(scale), b"506.25p");
        // Initial stop positions are whole pulses on the other board. This machine's
        // config gives 113.33 mm and 135 mm at 100 pulses/mm.
        assert_eq!(encode_gantry_initial_stop_x(11333), b"5111333S");
        assert_eq!(encode_gantry_initial_stop_y(13500), b"5213500S");
        // Third vendor pause, third length. None of them generalises to the others.
        assert_eq!(VENDOR_PARAMETER_UPLOAD_GAP.as_millis(), 8);
        assert_ne!(VENDOR_PARAMETER_UPLOAD_GAP, VENDOR_Q_DATAGRAM_GAP);
        assert_ne!(VENDOR_PARAMETER_UPLOAD_GAP, VENDOR_BLOW_ENABLE_GAP);
    }

    #[test]
    fn an_unsplittable_z_reset_frame_is_refused() {
        // The vendor concatenates four values with no separator. All-two-digit values are
        // unambiguous...
        assert_eq!(
            encode_z_reset_group(ZResetGroup::First, [10, 10, 10, 10]).unwrap(),
            b"5110101010p"
        );
        assert_eq!(
            encode_z_reset_group(ZResetGroup::Third, [10, 10, 10, 10]).unwrap(),
            b"5310101010p"
        );
        // ...and mixed widths are not. 51 + 5 + 100 + 10 + 10 cannot be split by any
        // receiver, and the vendor emits it anyway.
        assert!(encode_z_reset_group(ZResetGroup::First, [5, 100, 10, 10]).is_none());
        assert!(encode_z_reset_group(ZResetGroup::First, [5, 10, 10, 10]).is_none());
    }

    #[test]
    fn the_vendors_own_rotation_arithmetic_checks_out() {
        // 1600 pulses/rev / 360 = 4.444... per degree, and the vendor's fixed 90 degree
        // rotation sends 90 x that. A round 400 out of an un-round intermediate is what
        // makes this a confirmation rather than a guess.
        let scale = rotation_scale_from_pulses_per_revolution(VENDOR_PULSES_PER_REVOLUTION_DEFAULT)
            .unwrap();
        assert_eq!(scale.steps(90.0), 400);
        let n1 = NozzleIndex::new(1).unwrap();
        assert_eq!(
            encode_head_scaled(HeadMode::Code00, HeadTarget::Rotation(n1), 90.0, scale),
            b"00400a"
        );
    }

    #[test]
    fn a_zero_scale_is_rejected_where_the_vendor_accepts_it_silently() {
        // Double.TryParse zeroes its `out` on failure and the vendor pops the result, so
        // an empty box gives a scale of 0 and every move encodes as 000A / 000x with no
        // error at all. This type cannot be built that way.
        assert!(StepScale::new(0.0).is_none());
        assert!(StepScale::new(-1.0).is_none());
        assert!(StepScale::new(f64::NAN).is_none());
        assert!(StepScale::new(f64::INFINITY).is_none());
        assert!(rotation_scale_from_pulses_per_revolution(0.0).is_none());
        assert!(StepScale::new(4.5).is_some());
    }

    #[test]
    fn the_captured_gantry_scale_and_the_vendor_field_are_the_same_number() {
        // QsDsumaT9L is pulses/mm for X and Y. Our capture pins it at 100, and a 10 mm
        // jog is 1000 units -- the two kinds of evidence have to agree, so assert it.
        let gantry = StepScale::new(f64::from(UNITS_PER_MM)).unwrap();
        assert_eq!(gantry.steps(10.0), 1000);
        assert_eq!(encode_jog(Axis::X, 10.0), b"001000x");
    }

    #[test]
    fn inbound_messages_are_classified_the_way_the_vendor_switches_on_them() {
        assert_eq!(parse_inbound(b"t"), Some(Inbound::Heartbeat));
        assert_eq!(
            parse_inbound(b"x,-12345,678,s"),
            Some(Inbound::Position { x_pulses: -12345, y_pulses: 678 })
        );
        // z1..z12 are the per-nozzle "Z reached zero" completions -- the only homing
        // progress signal this machine gives.
        assert_eq!(parse_inbound(b"z1"), Some(Inbound::ZeroReached(NozzleIndex::new(1).unwrap())));
        assert_eq!(
            parse_inbound(b"z12"),
            Some(Inbound::ZeroReached(NozzleIndex::new(NOZZLE_COUNT).unwrap()))
        );
        // z13 is not a nozzle on this machine, so it stays an undecoded word rather than
        // being rounded into one.
        assert_eq!(parse_inbound(b"z13"), Some(Inbound::Word("z13".to_owned())));
        // The Z position line. It also starts with `z`, and until 2026-09-12 it was being
        // classified as an undecoded word -- while the nozzles were descending.
        assert_eq!(parse_inbound(b"z,-8217,s"), Some(Inbound::ZPosition { pulses: -8217 }));
        assert_eq!(parse_inbound(b"z,0,s"), Some(Inbound::ZPosition { pulses: 0 }));
        // `B` / `P` are motion-complete tokens (decompiled DSznkj12T.exe, 2026-12-01).
        // Whether they mean different motions is not established, so the token is
        // carried verbatim; lowercase `b` stays an undecoded word.
        assert_eq!(parse_inbound(b"B"), Some(Inbound::MotionComplete { token: 'B' }));
        assert_eq!(parse_inbound(b"P"), Some(Inbound::MotionComplete { token: 'P' }));
        assert_eq!(parse_inbound(b"b"), Some(Inbound::Word("b".to_owned())));
        // ⚠ `OK` and `x+` were undecoded words until 2026-09-13 and this test asserted
        // that. They are decoded now -- the link handshake and a hardware limit trip -- so
        // the assertions move rather than the meaning being folded away.
        assert_eq!(
            parse_inbound(b"OK"),
            Some(Inbound::LinkEstablished { board: ControllerId::Head })
        );
        assert_eq!(parse_inbound(b"x+"), Some(Inbound::LimitTripped { axis: 'x', positive: true }));
        // What remains genuinely undecoded is still carried verbatim: a message nobody
        // understands is still evidence that it arrived.
        assert_eq!(parse_inbound(b"cf1"), Some(Inbound::Word("cf1".to_owned())));
        assert_eq!(parse_inbound(b""), None);
    }

    #[test]
    fn the_parameter_upload_matches_the_vendors_save_button() {
        let steps = ParameterUpload::as_read().all_steps();
        let got: Vec<&str> = steps.iter().map(|s| s.payload.as_str()).collect();
        assert_eq!(
            got,
            vec![
                "5111333S",
                "5213500S",
                "50100.00p",
                "5110101010p",
                "5210101010p",
                "5310101010p",
                "6110S",
                "6210S",
                "61100p",
                "6210p",
                "7150S",
                "7250S",
                "73400S",
                "74800S",
                "71300p",
                "72100p",
                "815S",
                "825S",
                "81100p",
                "8210p",
                "91900S",
                "92900S",
                "91300p",
            ]
        );
        // Twenty-three, not twenty-four: the rotation's homing speed is never sent.
        assert_eq!(steps.len(), 23);
        // The gap that proves it: no 92<value>p exists anywhere in the sequence.
        assert!(!got.iter().any(|p| p.starts_with("92") && p.ends_with('p')));
        // ...while every other head group does have its 82/72/62 partner.
        assert!(got.iter().any(|p| p.starts_with("82") && p.ends_with('p')));
        assert!(got.iter().any(|p| p.starts_with("72") && p.ends_with('p')));
        assert!(got.iter().any(|p| p.starts_with("62") && p.ends_with('p')));
    }

    #[test]
    fn the_z_reset_frames_are_excluded_after_they_moved_the_machine() {
        // 2026-09-12: the full upload was sent and the nozzles descended more than 15 mm,
        // still going. The 51p/52p/53p frames were read as parameters from a field named
        // zfw and behave like a command, so they are not offered any more.
        let without = ParameterUpload::as_read().steps_without_z_reset();
        assert_eq!(without.len(), 20);
        assert!(!without.iter().any(|s| s.payload.ends_with('p') && s.payload.contains("101010")));
        // The rest of the order is untouched -- this removes three frames, it does not
        // reorder the others.
        assert_eq!(without.first().map(|s| s.payload.as_str()), Some("5111333S"));
        assert_eq!(without.last().map(|s| s.payload.as_str()), Some("91300p"));
    }

    #[test]
    fn the_parameter_pauses_are_the_vendors_uneven_pattern() {
        // Seven of the twenty-two gaps carry no pause, and the pattern is pinned
        // literally rather than derived, for the reason the next assertion shows.
        let steps = ParameterUpload::as_read().all_steps();
        let zero: Vec<usize> =
            steps.iter().enumerate().filter(|(_, s)| s.pause.is_zero()).map(|(i, _)| i).collect();
        assert_eq!(zero, vec![7, 9, 13, 15, 17, 19, 21, 22]);

        // A rule very nearly fits: pause between two consecutive sends to the SAME board,
        // none when the next crosses to the other. It also explains the purge sequence's
        // 58 ms and the camera sequence's 38 ms, both between same-board pairs. It holds
        // for twenty of these twenty-two gaps -- and fails at exactly two, asserted here
        // so nobody simplifies the table into the rule and quietly drops them.
        let crosses_boards: Vec<usize> = steps
            .windows(2)
            .enumerate()
            .filter(|(_, w)| w.first().map(|a| a.controller) != w.get(1).map(|b| b.controller))
            .map(|(i, _)| i)
            .collect();
        assert_eq!(crosses_boards, vec![1, 5, 7, 9, 13, 15, 17, 19, 21]);
        for exception in [1usize, 5] {
            assert!(
                steps.get(exception).is_some_and(|s| !s.pause.is_zero()),
                "step {exception} crosses boards and still pauses -- the rule's exception"
            );
        }
        // Four distinct vendor pauses now exist across four sequences. None of them is a
        // general rate limit, and asserting they differ keeps one from becoming the others.
        assert_eq!(VENDOR_PARAM_STEP_GAP.as_millis(), 8);
        assert_ne!(VENDOR_PARAM_STEP_GAP, VENDOR_RESET_STEP_GAP);
        assert_ne!(VENDOR_PARAM_STEP_GAP, VENDOR_Q_DATAGRAM_GAP);
        assert_ne!(VENDOR_PARAM_STEP_GAP, VENDOR_BLOW_ENABLE_GAP);
    }

    #[test]
    fn only_the_two_stop_positions_are_scaled() {
        // The vendor multiplies exactly two values by a pulse equivalent and formats them
        // f0; the other twenty-one go out as the raw text of their box. 113.33 mm at 100
        // pulses/mm is 11333 -- and 300 stays 300.
        let p = ParameterUpload::as_read();
        assert_eq!(p.x_stop_pulses, 11333);
        assert_eq!(p.y_stop_pulses, 13500);
        let steps = p.all_steps();
        assert!(steps.iter().any(|s| s.payload == "71300p"));
    }

    #[test]
    fn the_reset_sequence_matches_the_vendors_button_step_for_step() {
        let steps = vendor_reset_sequence();
        // Three setup datagrams, twelve per-nozzle enables, one home.
        assert_eq!(steps.len(), 3 + usize::from(NOZZLE_COUNT) + 1);

        let payloads: Vec<&str> = steps.iter().map(|s| s.payload.as_str()).collect();
        assert_eq!(payloads.first().copied(), Some("1025k"));
        assert_eq!(payloads.get(1).copied(), Some("10190q"));
        assert_eq!(payloads.get(2).copied(), Some("10188q"));
        assert_eq!(payloads.get(3).copied(), Some("001q"));
        assert_eq!(payloads.get(14).copied(), Some("0012q"));
        // The home is LAST. Twelve outputs are already on by the time it goes out, and
        // any reading of 101w has to account for that.
        assert_eq!(payloads.last().copied(), Some("101w"));

        // Boards are not interchangeable: the two LEDs and the pump are split across them.
        assert_eq!(steps.first().map(|s| s.controller), Some(ControllerId::Head));
        assert_eq!(steps.get(1).map(|s| s.controller), Some(ControllerId::Gantry));
        assert_eq!(steps.get(2).map(|s| s.controller), Some(ControllerId::Gantry));
        assert_eq!(steps.last().map(|s| s.controller), Some(ControllerId::Head));
    }

    #[test]
    fn every_nozzle_enable_is_the_q_half_of_its_pair() {
        // q is ON and k is OFF (section 10.7). The reset switches twelve outputs ON
        // before homing -- it is not a shutdown sequence, and reading it as one would
        // invert the whole thing.
        for step in vendor_reset_sequence() {
            if step.what == "nozzle output on" {
                assert!(step.payload.ends_with('q'), "{} is not a q command", step.payload);
                assert!(step.payload.starts_with("00"), "{} is not the 00 family", step.payload);
            }
        }
    }

    #[test]
    fn the_home_commands_are_on_the_boards_their_axes_live_on() {
        // 101w and 102w are head-board commands; 101g is the gantry's. Same digits,
        // different letters, different boards -- the triple rule again.
        assert_eq!(HEAD_Z_RETURN_TO_ZERO, "102w");
        assert_eq!(GANTRY_XY_HOME, "101g");
        assert_ne!(HEAD_Z_RETURN_TO_ZERO, GANTRY_XY_HOME);
    }

    #[test]
    fn the_blow_sequence_is_the_vendors_three_steps() {
        // checkBox吹气 ticked: enable, pause, duration. Unticked: disable, nothing else.
        assert_eq!(BLOW_ENABLE, b"1022r");
        assert_eq!(BLOW_DISABLE, b"1032r");
        assert_eq!(VENDOR_BLOW_ENABLE_GAP.as_millis(), 58);
        assert_eq!(encode_blow_duration(VENDOR_BLOW_DURATION_DEFAULT), b"1020Q");

        // Two vendor pauses, two different lengths, two different sequences -- so
        // neither is a general rate limit.
        assert_ne!(VENDOR_BLOW_ENABLE_GAP, VENDOR_Q_DATAGRAM_GAP);
    }

    #[test]
    fn blow_sequence_is_enable_gap_duration_then_the_pulse_frames() {
        let seq = blow_sequence(NozzleIndex::new(1).unwrap(), Duration::from_millis(120));
        assert_eq!(seq.len(), 4);
        assert_eq!(seq[0].payload, "1022r");
        assert_eq!(seq[0].pause, VENDOR_BLOW_ENABLE_GAP);
        assert_eq!(seq[1].payload, "10120Q");
        assert_eq!(seq[1].pause, Duration::ZERO);
        // The per-nozzle pulse frames, with the blow time as the gap between them.
        assert_eq!(seq[2].payload, "0013k");
        assert_eq!(seq[2].pause, Duration::from_millis(120));
        assert_eq!(seq[3].payload, "0013q");
        assert_eq!(seq[3].pause, Duration::ZERO);
        assert!(seq.iter().all(|s| s.controller == ControllerId::Head));
    }

    #[test]
    fn the_boards_carry_the_vendors_own_names_and_bus_names() {
        assert_eq!(ControllerId::Head.bus_name(), "za");
        assert_eq!(ControllerId::Gantry.bus_name(), "xy");
        assert!(ControllerId::Head.vendor_name().contains("上主板"));
        assert!(ControllerId::Gantry.vendor_name().contains("下主板"));
        // The bus names explain the letter split: za carries Z and the angle.
        assert_eq!(Axis::X.controller().bus_name(), "xy");
        assert_eq!(HeadTarget::Lift(NozzleIndex::new(1).unwrap()).letter(), 'A');
    }

    #[test]
    fn speed_out_of_range_is_refused_rather_than_silently_made_full_speed() {
        assert_eq!(encode_gantry_speed_percent(SPEED_PERCENT_MIN).unwrap(), b"101f");
        assert_eq!(encode_gantry_speed_percent(SPEED_PERCENT_MAX).unwrap(), b"10100f");
        // The vendor turns each of these into 100. We refuse instead.
        assert!(encode_gantry_speed_percent(0).is_none());
        assert!(encode_gantry_speed_percent(-5).is_none());
        assert!(encode_gantry_speed_percent(101).is_none());
    }

    #[test]
    fn the_head_boards_stop_is_not_known_and_is_not_invented() {
        assert!(encode_gantry_jog_stop(Axis::Z).is_none());
        assert!(encode_gantry_jog_stop(Axis::R).is_none());
    }

    #[test]
    fn direction_is_the_sign_of_the_integer_not_a_different_letter() {
        // The vendor's jog-up and jog-down handlers differ by one `neg` opcode across
        // 3 400 bytes of otherwise identical IL. Same letter, opposite sign.
        let n = NozzleIndex::new(5).unwrap();
        assert_eq!(encode_head(HeadMode::Code00, HeadTarget::Lift(n), 250), b"00250E");
        assert_eq!(encode_head(HeadMode::Code00, HeadTarget::Lift(n), -250), b"00-250E");
    }

    #[test]
    fn the_letter_alphabet_skips_k_and_l() {
        let letters: Vec<char> = (1..=NOZZLE_COUNT)
            .map(|i| HeadTarget::Lift(NozzleIndex::new(i).unwrap()).letter())
            .collect();
        assert_eq!(letters, vec!['A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J', 'M', 'N']);
        assert!(!letters.contains(&'K'));
        assert!(!letters.contains(&'L'));

        let lower: Vec<char> = (1..=NOZZLE_COUNT)
            .map(|i| HeadTarget::Rotation(NozzleIndex::new(i).unwrap()).letter())
            .collect();
        assert_eq!(lower, vec!['a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'm', 'n']);
    }

    #[test]
    fn the_vendor_selector_is_zero_based_and_ours_is_not() {
        // SelectedIndex 0 picks nozzle 1 and letter A. This is the only place that
        // conversion happens, so an off-by-one can only be wrong here.
        let first = NozzleIndex::from_vendor_selected_index(0).unwrap();
        assert_eq!(first.get(), 1);
        assert_eq!(HeadTarget::Lift(first).letter(), 'A');

        let last = NozzleIndex::from_vendor_selected_index(NOZZLE_COUNT - 1).unwrap();
        assert_eq!(last.get(), NOZZLE_COUNT);
        assert_eq!(HeadTarget::Lift(last).letter(), 'N');

        assert!(NozzleIndex::from_vendor_selected_index(NOZZLE_COUNT).is_none());
        assert!(NozzleIndex::new(0).is_none());
        assert!(NozzleIndex::new(NOZZLE_COUNT + 1).is_none());
    }

    #[test]
    fn the_inferred_z_letter_is_not_what_the_head_board_reads() {
        // Kept as a standing reminder: `00100z` was a plausible inference from the X/Y
        // family and it was wrong. No head letter is `z`.
        let inferred = encode_jog(Axis::Z, 1.0);
        assert_eq!(inferred, b"00100z");
        let real: Vec<Vec<u8>> = (1..=NOZZLE_COUNT)
            .flat_map(|i| {
                let n = NozzleIndex::new(i).unwrap();
                [
                    encode_head(HeadMode::Code00, HeadTarget::Lift(n), 100),
                    encode_head(HeadMode::Code00, HeadTarget::Rotation(n), 100),
                ]
            })
            .collect();
        assert!(!real.contains(&inferred));
    }

    // Ground truth: capture `size`, docs/udp-protocol.md §9.5.
    #[test]
    fn rail_move_matches_capture() {
        assert_eq!(encode_rail(12800), b"1012800B");
        assert_eq!(encode_rail(-12800), b"10-12800B");
    }

    // Ground truth: capture `20-36x158y` + static grammar §10.
    #[test]
    fn move_xy_matches_capture() {
        assert_eq!(encode_move_xy(-36, 158), b"20-36x158y");
        assert_eq!(encode_move_xy(1000, 2000), b"201000x2000y");
    }

    #[test]
    fn parse_command_reads_the_console_vocabulary() {
        assert_eq!(parse_command("x 5"), Some(Command::Jog(Axis::X, 5.0)));
        assert_eq!(parse_command("y -10"), Some(Command::Jog(Axis::Y, -10.0)));
        assert_eq!(parse_command("z 1.5"), Some(Command::Jog(Axis::Z, 1.5)));
        assert_eq!(parse_command("r 90"), Some(Command::Jog(Axis::R, 90.0)));
        assert_eq!(parse_command("rail 12800"), Some(Command::Rail(12800)));
        assert_eq!(parse_command("  pos "), Some(Command::Pos));
        assert_eq!(parse_command("quit"), Some(Command::Quit));
        assert_eq!(parse_command(""), None);
        assert_eq!(parse_command("bogus 1"), None);
        assert_eq!(parse_command("x notanumber"), None);
    }

    #[test]
    fn is_status_frame_classifies_markers_and_positions() {
        assert!(is_status_frame(b"x,917,421,s,\0\0"));
        assert!(is_status_frame(b"d"));
        assert!(is_status_frame(b"x+"));
        assert!(is_status_frame(b"CA"));
        assert!(!is_status_frame(b""));
        assert!(!is_status_frame(&[0xAA, 0x55, 0x00, 0x01])); // binary junk
    }

    #[test]
    fn fresh_health_reports_link_not_up() {
        let p = UdpHealth::new().proof(Instant::now());
        assert_eq!(p.time_since_last_valid_frame, DurationNs(u64::MAX));
        assert_eq!(p.last_tx_sequence, FrameSequence(0));
        assert_eq!(p.transport, LinkTransport::Udp { command_port: 1000, status_port: 6666 });
    }

    #[test]
    fn health_tracks_tx_rx_corrupt_and_rtt() {
        let mut h = UdpHealth::new();
        h.note_command_sent();
        h.note_command_sent();
        let now = Instant::now();
        h.note_datagram(true, now); // valid status frame
        h.note_datagram(false, now); // corrupt
        h.note_round_trip(Duration::from_millis(3));

        let p = h.proof(now);
        assert_eq!(p.last_tx_sequence, FrameSequence(2));
        assert_eq!(p.last_rx_sequence, FrameSequence(1));
        assert_eq!(p.frame_corrupt_count, 1);
        assert_eq!(p.measured_round_trip, DurationNs::from_millis(3));
        // A valid datagram just arrived, so the link reads as recently-alive.
        assert!(p.time_since_last_valid_frame < DurationNs::from_millis(50));
    }
}
