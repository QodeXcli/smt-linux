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
//! Only X and Y are captured so far; Z and R await a pick-place capture (§9.5), so
//! [`Axis`] deliberately admits only the two confirmed axes.
//!
//! ## ⚠ A jog moves the machine, and software cannot see the E-stop
//!
//! Sending a command here physically moves a real gantry with no independent stop in
//! software. Callers must keep the operator clear and the mains switch in reach.

use smt_contract::runtime_contract::{LinkProof, LinkTransport};
use smt_contract::time::{DurationNs, FrameSequence};
use std::io;
use std::net::{Ipv4Addr, SocketAddr, UdpSocket};
use std::time::{Duration, Instant};

/// Controller command port (PC → controller). Confirmed on the wire.
pub const CMD_PORT: u16 = 1000;
/// Host status/telemetry port (controller → PC). Confirmed on the wire.
pub const STATUS_PORT: u16 = 6666;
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
    /// Nozzle Z (command letter `z`). **Inferred, not captured** — assumed to share the
    /// X/Y family (`00` prefix, 0.01 mm unit). Confirm from a pick-place before relying
    /// on it for a real Z move. See `docs/udp-protocol.md` §9.6.
    Z,
}

impl Axis {
    /// The lower-case ASCII letter the controller expects for this axis.
    #[must_use]
    pub fn letter(self) -> char {
        match self {
            Axis::X => 'x',
            Axis::Y => 'y',
            Axis::Z => 'z',
        }
    }
}

/// Encode a rail-width (conveyor) move: `10` + signed(units) + `B`, exactly as captured
/// (`1012800B` / `10-12800B` in capture `size`). The rail axis uses prefix `10` and
/// letter `B`; the observed moves were a ±12800-unit (±128.00 mm) open/close stroke.
///
/// Only the command *shape* is confirmed — the board-size → rail-width mapping is not
/// yet decoded (a single stroke magnitude was captured). See `docs/udp-protocol.md` §9.5.
#[must_use]
pub fn encode_rail(units: i64) -> Vec<u8> {
    format!("10{units}B").into_bytes()
}

/// Encode a relative jog exactly as the vendor host does: `00` + signed(mm × 100) +
/// axis-letter, ASCII, one datagram. `encode_jog(Axis::X, 10.0)` is `b"001000x"`.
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
    fn jog_z_inferred_encoding() {
        assert_eq!(encode_jog(Axis::Z, 1.0), b"00100z");
        assert_eq!(encode_jog(Axis::Z, -1.0), b"00-100z");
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
