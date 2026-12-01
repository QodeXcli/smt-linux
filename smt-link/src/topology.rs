//! Explicit hardware-topology routing: the **fitted three-controller ZMC303X split**
//! (active since 2026-11-29) vs. the **legacy two-board wiring** (`CLAUDE.md` §12,
//! `docs/HARDWARE-FINDINGS.md` §12).
//!
//! # ⚠ Standing safety residuals (non-negotiable per `CLAUDE.md`)
//!
//! * The hardware E-stop cuts motor power directly and is the **only** stop that reaches
//!   every controller unconditionally. It is single-channel, unmonitored, unguarded, and
//!   requires a person's hand (`smt_contract::safety_state::SafetyResidual::AS_BUILT`).
//! * Neither STM32 board enforces travel limits (`NoControllerSideTravelLimit`).
//! * **Rewiring hazard (`CLAUDE.md` §12.1), closed 2026-11-29:** the `PS100` drives were
//!   removed from the machine entirely and the `ZMC303X` was fitted as the only motion
//!   controller, so the vendor gantry board (`:1000`) no longer drives X/Y. This router
//!   still structurally refuses to emit X/Y motion datagrams to `:1000`, so a stale
//!   datagram can never reach the wrong board.

use std::io;
use std::sync::atomic::{AtomicBool, AtomicU16, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use crate::udp::{
    blow_pulse_sequence, encode_blow_duration, encode_head, encode_head_valve, encode_jog,
    encode_soft_stop_all, parse_inbound, Axis, ControllerId, HeadMode, HeadTarget, HeadValve,
    Inbound, MachineLink, NozzleIndex, SequenceStep, ValveSignal, BLOW_ENABLE,
    HEAD_Z_RETURN_TO_ZERO, VENDOR_BLOW_ENABLE_GAP,
};

/// Nozzles physically fitted on this machine (heads 1–8). Heads 9–12 are
/// empty: the head board may never send `z9`…`z12`, so a retract wait that
/// demands all twelve would time out on every move.
pub const FITTED_NOZZLE_COUNT: u8 = 8;

/// Active physical wiring topology of the machine.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MachineTopology {
    /// **Legacy wiring (up to 2026-11-29):** `PS100` drives wired to the vendor gantry
    /// board (`192.168.1.116:1000`). Two controllers total (`:1000` + `:2000`).
    /// Superseded: the `PS100` drives were removed from the machine entirely and the
    /// `ZMC303X` fitted as the only motion controller.
    TwoBoardVendorGantry,
    /// **Active fitted topology (2026-11-29):** `ZMC303X` owns X, Y1 and Y2 exclusively;
    /// vendor gantry board (`:1000`) owns feeders, conveyor, clamp, vacuum pump, rail width
    /// and lower LED; vendor head board (`:2000`) owns Z1..Z12, R1..R12, 24 valves, purge
    /// and upper LED.
    ThreeControllerZmc303x,
}

/// Abstract seam for the `ZMC303X` gantry motion controller (X, Y1, Y2 only).
///
/// The real C FFI over `libzmotion.so` lives in an isolated FFI crate (`smt-zmc-ffi`) so
/// the main workspace retains `unsafe_code = "forbid"`.
pub trait ZmcGantryMotion: Send + Sync {
    /// Command a relative XY move on `ZMC303X` (in millimetres) and wait for `Y1`/`Y2`
    /// settling while monitoring dual-Y encoder skew.
    ///
    /// The fitted gantry lock ratio is −1, so the skew is the **signed sum**
    /// `|MPOS(Y1) + MPOS(Y2) − skew_baseline|`, where `skew_baseline` is the sum recorded
    /// at connect / homing — not the raw difference `|MPOS_Y1 − MPOS_Y2|` (that would
    /// trip on the first move). See `smt_zmc_ffi::SkewMonitor`.
    ///
    /// # Errors
    /// Describes axis faults, soft-limit violations, dual-Y racking skew, or I/O errors.
    fn move_xy_rel_mm(&self, dx_mm: f64, dy_mm: f64) -> Result<(), String>;

    /// Current gantry position `(x_mm, y_mm)`, from the controller's measured
    /// positions. The Y coordinate is the master axis (`MPOS(Y1)`).
    ///
    /// The default refuses: a backend with no position feedback (the vendor
    /// gantry board streams telemetry only while moving, and nothing tracks it)
    /// cannot answer this, and a guessed position would be worse than a refusal.
    ///
    /// # Errors
    /// Describes any communication error, or the lack of a position source.
    fn position_mm(&self) -> Result<(f64, f64), String> {
        Err("motion backend reports no absolute gantry position".to_owned())
    }

    /// Issue immediate `Rapidstop` on `ZMC303X` (X, Y1, Y2).
    ///
    /// # Errors
    /// Describes any communication error preventing confirmation of the stop command.
    fn rapid_stop(&self) -> Result<(), String>;
}

/// Refusal when a command violates the active wiring topology or I/O fails.
#[derive(Debug)]
pub enum TopologyError {
    /// Three-controller topology selected without a connected `ZMC303X` backend.
    MissingZmcController,
    /// Attempted to send X/Y motion to `:1000` while `ThreeControllerZmc303x` is active.
    GantryBoardDoesNotOwnMotion,
    /// UDP link error on `:1000` or `:2000`.
    UdpIo(io::Error),
    /// Motion controller (`ZMC303X`) error.
    Zmc(String),
    /// No absolute gantry position is available in this topology: the vendor
    /// gantry board streams telemetry only while moving and nothing tracks it.
    NoPositionFeedback,
}

impl std::fmt::Display for TopologyError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::MissingZmcController => {
                write!(f, "three-controller topology selected without a ZMC303X backend")
            }
            Self::GantryBoardDoesNotOwnMotion => {
                write!(f, "attempted X/Y motion to :1000 while ThreeControllerZmc303x is active")
            }
            Self::UdpIo(e) => write!(f, "UDP link error on :1000 or :2000: {e}"),
            Self::Zmc(e) => write!(f, "ZMC303X error: {e}"),
            Self::NoPositionFeedback => {
                write!(f, "no absolute gantry position is available in this topology")
            }
        }
    }
}

impl std::error::Error for TopologyError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::UdpIo(e) => Some(e),
            _ => None,
        }
    }
}

/// Honest per-controller outcome of a software stop fan-out (`CLAUDE.md`: "nothing models
/// a stop accepted by two of three controllers").
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StopFanoutReport {
    /// Whether the vendor gantry board (`:1000`) accepted its stop datagrams.
    pub gantry_board_ok: bool,
    /// Whether the vendor head board (`:2000`) accepted `106r`.
    pub head_board_ok: bool,
    /// `None` in `TwoBoardVendorGantry` mode; `Some(bool)` in `ThreeControllerZmc303x`.
    pub zmc_ok: Option<bool>,
    /// Human-readable error details for any controller that failed to accept stop.
    pub errors: Vec<String>,
}

impl StopFanoutReport {
    /// `true` only if **every** controller in the active topology accepted the stop.
    #[must_use]
    pub fn all_accepted(&self) -> bool {
        self.gantry_board_ok && self.head_board_ok && self.zmc_ok.unwrap_or(true)
    }
}

/// Hardware-aware command router across `:1000`, `:2000`, and (optionally) `ZMC303X`.
pub struct MachineRouter {
    topology: MachineTopology,
    udp: Arc<MachineLink>,
    zmc: Option<Arc<dyn ZmcGantryMotion>>,
    /// Latched feeder-bounce event: set when `jt` (feeder bounce protection)
    /// arrives on `:6666` and cleared only when the executor drains it via
    /// [`MachineRouter::take_bounce_event`]. The board names no slot, so a
    /// latched bounce invalidates every slot in the feeder bank
    /// (`smt_calibration::apply_bounce_event`). The latch survives the
    /// `wait_z_telemetry_settled` error return — the wait refuses the move,
    /// and the invalidation is a separate, deliberate step by the executor.
    bounce_latched: AtomicBool,
    /// Heads that descended (negative Z steps) since the last confirmed
    /// `102w` retract, as a bitmask (bit `n - 1` = head `n`).
    /// [`MachineRouter::wait_z_zero_reached`] waits only for these heads'
    /// `z<n>` markers: an axis that never moved may never re-send its
    /// marker, and head 5 has no nozzle while 7/8 are masked, so demanding
    /// all eight after a single-nozzle descend would false-timeout. A fresh
    /// router (no descend yet) has an empty mask and falls back to the full
    /// fitted set.
    dirty_heads: AtomicU16,
}

impl MachineRouter {
    /// Construct a router, refusing `ThreeControllerZmc303x` if no `ZMC303X` driver is
    /// attached.
    ///
    /// # Errors
    /// [`TopologyError::MissingZmcController`] if `ThreeControllerZmc303x` has `zmc = None`.
    pub fn new(
        topology: MachineTopology,
        udp: Arc<MachineLink>,
        zmc: Option<Arc<dyn ZmcGantryMotion>>,
    ) -> Result<Self, TopologyError> {
        if topology == MachineTopology::ThreeControllerZmc303x && zmc.is_none() {
            return Err(TopologyError::MissingZmcController);
        }
        Ok(Self {
            topology,
            udp,
            zmc,
            bounce_latched: AtomicBool::new(false),
            dirty_heads: AtomicU16::new(0),
        })
    }

    /// Drain a latched feeder-bounce event (`jt`): returns `true` once per
    /// latched bounce, then clears the latch. The executor calls this between
    /// cycles and invalidates the feeder bank when it returns `true` — a
    /// bounce the wait already refused must still quarantine the slots,
    /// because the feeder that bounced may have lost its tape position.
    #[must_use]
    pub fn take_bounce_event(&self) -> bool {
        self.bounce_latched.swap(false, Ordering::SeqCst)
    }

    /// Active wiring topology.
    #[must_use]
    pub const fn topology(&self) -> MachineTopology {
        self.topology
    }

    /// Command a relative gantry jog `(dx_mm, dy_mm)`, routed strictly by [`MachineTopology`].
    ///
    /// - `TwoBoardVendorGantry`: sends `00<±mm×100>x` / `y` to `:1000`.
    /// - `ThreeControllerZmc303x`: sends ONLY to `ZMC303X`, never to `:1000`.
    ///
    /// # Errors
    /// [`TopologyError`] on topology mismatch or transport failure.
    pub fn jog_xy_mm(&self, dx_mm: f64, dy_mm: f64) -> Result<(), TopologyError> {
        match self.topology {
            MachineTopology::TwoBoardVendorGantry => {
                if dx_mm.abs() > 1e-6 {
                    self.udp
                        .send_raw(ControllerId::Gantry, &encode_jog(Axis::X, dx_mm))
                        .map_err(TopologyError::UdpIo)?;
                }
                if dy_mm.abs() > 1e-6 {
                    self.udp
                        .send_raw(ControllerId::Gantry, &encode_jog(Axis::Y, dy_mm))
                        .map_err(TopologyError::UdpIo)?;
                }
                Ok(())
            }
            MachineTopology::ThreeControllerZmc303x => {
                let zmc = self.zmc.as_ref().ok_or(TopologyError::MissingZmcController)?;
                zmc.move_xy_rel_mm(dx_mm, dy_mm).map_err(TopologyError::Zmc)
            }
        }
    }

    /// Current gantry position `(x_mm, y_mm)` from the motion controller's
    /// measured positions (master Y axis). Only the three-controller topology
    /// can answer this: the vendor gantry board streams telemetry only while
    /// moving and nothing tracks it, so the legacy topology refuses honestly.
    ///
    /// # Errors
    /// [`TopologyError::MissingZmcController`] without a ZMC backend,
    /// [`TopologyError::NoPositionFeedback`] in the legacy topology,
    /// [`TopologyError::Zmc`] on a controller error.
    pub fn gantry_position_mm(&self) -> Result<(f64, f64), TopologyError> {
        match self.topology {
            MachineTopology::TwoBoardVendorGantry => Err(TopologyError::NoPositionFeedback),
            MachineTopology::ThreeControllerZmc303x => {
                let zmc = self.zmc.as_ref().ok_or(TopologyError::MissingZmcController)?;
                zmc.position_mm().map_err(TopologyError::Zmc)
            }
        }
    }

    /// Command a single nozzle Z lift on the head board (`:2000`) in **motor steps**.
    ///
    /// Identical in both topologies — the head board always owns `Z1..Z12` and `R1..R12`.
    ///
    /// A negative `steps` (descend) marks the head dirty, so the next `102w`
    /// retract waits for this head's `z<n>` marker (see
    /// [`MachineRouter::wait_z_zero_reached`]). The bit is set BEFORE sending:
    /// a failed send leaves the axis position unknown, so the next retract
    /// must still wait for the marker rather than assume the descend never
    /// happened.
    ///
    /// Positive `steps` (raise) are only valid while `Code00` is known
    /// relative — that is still unproven on this machine, so callers must
    /// use `ensure_z_retracted` (the `102w` path) for retracts instead.
    ///
    /// # Errors
    /// [`TopologyError::UdpIo`] on socket or short-write failure.
    pub fn head_lift_steps(
        &self,
        mode: HeadMode,
        nozzle: NozzleIndex,
        steps: i64,
    ) -> Result<(), TopologyError> {
        if steps < 0 {
            self.dirty_heads.fetch_or(1u16 << (nozzle.get() - 1), Ordering::SeqCst);
        }
        let payload = encode_head(mode, HeadTarget::Lift(nozzle), steps);
        self.udp.send_raw(ControllerId::Head, &payload).map_err(TopologyError::UdpIo)
    }

    /// Command a single nozzle rotation on the head board (`:2000`) in **motor steps**.
    ///
    /// # Errors
    /// [`TopologyError::UdpIo`] on socket or short-write failure.
    pub fn head_rotate_steps(
        &self,
        mode: HeadMode,
        nozzle: NozzleIndex,
        steps: i64,
    ) -> Result<(), TopologyError> {
        let payload = encode_head(mode, HeadTarget::Rotation(nozzle), steps);
        self.udp.send_raw(ControllerId::Head, &payload).map_err(TopologyError::UdpIo)
    }

    /// Switch the confirmed camera LED rings (`docs/commands.md`, `camera_service.py`):
    /// - Upper (`TopMark`): `1025q` (on) / `1025k` (off) on **Head** `:2000`
    /// - Lower (`BottomComponent`): `10190q` (on) / `10190k` (off) on **Gantry** `:1000`
    ///
    /// # Errors
    /// [`TopologyError::UdpIo`] on socket or short-write failure.
    pub fn set_camera_led(&self, is_top_camera: bool, on: bool) -> Result<(), TopologyError> {
        let (ctrl, payload): (ControllerId, &[u8]) = match (is_top_camera, on) {
            (true, true) => (ControllerId::Head, b"1025q"),
            (true, false) => (ControllerId::Head, b"1025k"),
            (false, true) => (ControllerId::Gantry, b"10190q"),
            (false, false) => (ControllerId::Gantry, b"10190k"),
        };
        self.udp.send_raw(ctrl, payload).map_err(TopologyError::UdpIo)
    }

    /// Open or close one head valve on the head board (`:2000`): vacuum (bank `00<n>`,
    /// wire `n`) or blow-off (bank `00<n+12>`, wire `12 + n`) for one nozzle.
    ///
    /// Identical in both topologies — the head board always owns the 24 valves. The
    /// vacuum signal is a level: it stays open until closed, so the caller must close
    /// it (see `smt_calibration`'s pick-depth teach, which closes on every exit path).
    ///
    /// # Errors
    /// [`TopologyError::UdpIo`] on socket or short-write failure.
    pub fn set_head_valve(
        &self,
        valve: HeadValve,
        signal: ValveSignal,
    ) -> Result<(), TopologyError> {
        let payload = encode_head_valve(valve, signal);
        self.udp.send_raw(ControllerId::Head, &payload).map_err(TopologyError::UdpIo)
    }

    /// Send the retract-all datagram `102w` ([`HEAD_Z_RETURN_TO_ZERO`]) to the
    /// head board (`:2000`): all twelve Z axes drive to zero in one datagram.
    ///
    /// This is the safe-Z interlock before any ZMC XY motion: no nozzle may be
    /// down while the gantry moves. The send alone proves nothing about where
    /// the axes are — the caller must confirm the retract with
    /// [`MachineRouter::wait_z_zero_reached`] (the required heads — dirty set,
    /// or the fitted set 1–8 when none descended yet) before moving.
    /// A `head_lift_steps` call with `0` steps is NOT a retract (it moves
    /// nothing); only `102w` retracts.
    ///
    /// Identical in both topologies — the head board always owns `Z1..Z12`.
    ///
    /// # Errors
    /// [`TopologyError::UdpIo`] on socket or short-write failure.
    pub fn head_return_all_z_to_zero(&self) -> Result<(), TopologyError> {
        self.udp
            .send_raw(ControllerId::Head, HEAD_Z_RETURN_TO_ZERO.as_bytes())
            .map_err(TopologyError::UdpIo)
    }

    /// Execute a vendor command sequence: send each step's datagram to its
    /// board, pausing `step.pause` after each one (the vendor host's own gap —
    /// e.g. the blow duration inside [`blow_pulse_sequence`]).
    ///
    /// Fails on the first transport error; the caller decides whether a
    /// partial sequence is safe to retry (for blow, a failed first frame means
    /// the second frame must NOT be sent alone).
    ///
    /// # Errors
    /// [`TopologyError::UdpIo`] on socket or short-write failure.
    pub fn send_sequence(&self, steps: &[SequenceStep]) -> Result<(), TopologyError> {
        for step in steps {
            self.udp
                .send_raw(step.controller, step.payload.as_bytes())
                .map_err(TopologyError::UdpIo)?;
            if !step.pause.is_zero() {
                std::thread::sleep(step.pause);
            }
        }
        Ok(())
    }

    /// Blow-off puff for one nozzle on the head board (`:2000`), running the
    /// vendor's full 3-stage sequence:
    ///
    /// 1. `1022r` ([`BLOW_ENABLE`]) — enable the blow function;
    /// 2. a 58 ms pause ([`VENDOR_BLOW_ENABLE_GAP`] — the vendor host's own
    ///    literal `Thread.Sleep(58)`);
    /// 3. the duration `10<t>Q` ([`encode_blow_duration`]) AND the per-nozzle
    ///    pulse ([`blow_pulse_sequence`]).
    ///
    /// Stage 3 honours the one-number-two-places coupling: the blow duration
    /// is sent to the board as `10<t>Q` AND used as the host-side gap inside
    /// the pulse sequence — both, always, from this one call, so a caller can
    /// never honour one and forget the other. Stages 1–2 are the part the
    /// draft missed: without the enable the duration datagram arms nothing.
    ///
    /// The caller owns the vendor's `checkBox吹气` choice: only call this when
    /// blow is enabled for the operation.
    ///
    /// # Errors
    /// [`TopologyError::UdpIo`] on socket or short-write failure.
    pub fn head_blow(&self, nozzle: NozzleIndex, blow_time: Duration) -> Result<(), TopologyError> {
        // Stage 1: enable the blow function on the head board.
        self.udp.send_raw(ControllerId::Head, BLOW_ENABLE).map_err(TopologyError::UdpIo)?;
        // Stage 2: the vendor's own gap before the duration datagram.
        std::thread::sleep(VENDOR_BLOW_ENABLE_GAP);
        // Stage 3: duration + per-nozzle pulse, honouring the coupling.
        let ms = i64::try_from(blow_time.as_millis()).unwrap_or(i64::MAX);
        let duration_cmd = encode_blow_duration(ms);
        self.udp.send_raw(ControllerId::Head, &duration_cmd).map_err(TopologyError::UdpIo)?;
        self.send_sequence(&blow_pulse_sequence(nozzle, blow_time))
    }

    /// Fan out software stop to EVERY active controller and report partial failures
    /// honestly rather than swallowing them.
    ///
    /// ⚠ Software stop only — the physical E-stop remains the only stop independent of
    /// host/link liveness.
    #[must_use]
    pub fn stop_all(&self) -> StopFanoutReport {
        let mut gantry_ok = true;
        let mut head_ok = true;
        let mut errors = Vec::new();

        for step in encode_soft_stop_all() {
            // In ThreeController mode, skip gantry-board XY jog stops (`101n`/`102n`) since
            // X/Y live on ZMC303X, but still send `106r` to both STM32 boards.
            if self.topology == MachineTopology::ThreeControllerZmc303x
                && step.controller == ControllerId::Gantry
                && step.payload != "106r"
            {
                continue;
            }
            if let Err(e) = self.udp.send_raw(step.controller, step.payload.as_bytes()) {
                match step.controller {
                    ControllerId::Gantry => gantry_ok = false,
                    ControllerId::Head => head_ok = false,
                }
                errors.push(format!("{:?} {}: {e}", step.controller, step.payload));
            }
        }

        let zmc_ok = match (self.topology, self.zmc.as_ref()) {
            (MachineTopology::ThreeControllerZmc303x, Some(zmc)) => match zmc.rapid_stop() {
                Ok(()) => Some(true),
                Err(e) => {
                    errors.push(format!("ZMC303X rapid_stop: {e}"));
                    Some(false)
                }
            },
            (MachineTopology::ThreeControllerZmc303x, None) => {
                errors.push("ZMC303X not connected".to_owned());
                Some(false)
            }
            (MachineTopology::TwoBoardVendorGantry, _) => None,
        };

        StopFanoutReport { gantry_board_ok: gantry_ok, head_board_ok: head_ok, zmc_ok, errors }
    }

    /// Wait passively on `:6666` for a Z position stream (`z,<pulses>,s`) to reach
    /// `target_step` within `tol_steps`, without ever reacting to inbound `KK` or `ok`.
    ///
    /// # Errors
    /// Returns an error on timeout or if a hardware limit (`x+`/`x-`/`y+`/`y-`) or feeder
    /// bounce (`jt`) arrives during the wait.
    pub fn wait_z_telemetry_settled(
        &self,
        target_step: i64,
        tol_steps: i64,
        timeout: Duration,
    ) -> Result<i64, String> {
        let deadline = Instant::now() + timeout;
        let mut buf = [0u8; 128];
        let mut last_z: Option<i64> = None;

        while Instant::now() < deadline {
            match self.udp.recv_from_forward(&mut buf) {
                Ok((n, _who)) => {
                    let slice = buf.get(..n).unwrap_or(&[]);
                    match parse_inbound(slice) {
                        Some(Inbound::ZPosition { pulses }) => {
                            last_z = Some(pulses);
                            if (pulses - target_step).abs() <= tol_steps {
                                return Ok(pulses);
                            }
                        }
                        Some(Inbound::LimitTripped { axis, positive }) => {
                            let _ = self.stop_all();
                            return Err(format!(
                                "hardware limit tripped ({axis}{})",
                                if positive { '+' } else { '-' }
                            ));
                        }
                        Some(Inbound::FeederBounceProtection) => {
                            // Latch first: the executor drains this after the
                            // wait returns, and the latch must survive the
                            // error return below.
                            self.bounce_latched.store(true, Ordering::SeqCst);
                            let _ = self.stop_all();
                            return Err("feeder bounce protection (jt) tripped".to_owned());
                        }
                        // ⚠ Deliberately ignore `KK` (StartRequested) and `ok` here.
                        _ => {}
                    }
                }
                Err(e)
                    if matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut) => {}
                Err(e) => return Err(format!("UDP recv error: {e}")),
            }
        }
        Err(format!(
            "Z settle timeout waiting for {target_step} steps (last telemetry: {last_z:?})"
        ))
    }

    /// Wait passively on `:6666` for the `z<n>` zero-reached markers
    /// ([`Inbound::ZeroReached`]) of the fitted nozzles (heads 1–8) after a
    /// `102w` retract-all. Returns the confirmed head numbers.
    ///
    /// This is the confirmation for the safe-Z interlock: `102w` is one
    /// datagram and proves nothing on its own — the gantry must not move
    /// until every required Z axis has reported home. The single-value
    /// `z,<pulses>,s` stream ([`MachineRouter::wait_z_telemetry_settled`])
    /// cannot confirm a retract-all: it follows one axis, not twelve.
    ///
    /// Only the heads that descended since the last confirmed retract are
    /// waited for (`dirty_heads` bitmask, set by
    /// [`MachineRouter::head_lift_steps`] on any negative Z step). An
    /// already-zero axis may never re-send its marker, and head 5 has no
    /// nozzle while 7/8 are masked, so demanding all eight after a
    /// single-nozzle descend would false-timeout on every move. A fresh
    /// router (no descend yet — e.g. startup) has an empty mask and falls
    /// back to the full fitted set 1–8. Heads 9–12 are empty and are never
    /// waited for. A confirmed wait clears exactly the required bits; any
    /// other dirty bit was set by a descend this wait did not cover, so it
    /// stays and the next retract waits for it.
    ///
    /// ⚠ Open on-host question: exactly how many `z<n>` markers `102w`
    /// returns — in particular whether an already-zero axis re-sends its
    /// marker — is unconfirmed (see `docs/SAFETY-RESIDUALS.md` 2026-11-30).
    /// A timeout names the missing heads instead of guessing.
    ///
    /// # Errors
    /// Returns an error on timeout (naming the missing heads) or if a
    /// hardware limit (`x+`/`x-`/`y+`/`y-`) or feeder bounce (`jt`) arrives
    /// during the wait.
    pub fn wait_z_zero_reached(&self, timeout: Duration) -> Result<Vec<u8>, String> {
        let fitted_mask: u16 = (1u16 << FITTED_NOZZLE_COUNT) - 1;
        let dirty = self.dirty_heads.load(Ordering::SeqCst) & fitted_mask;
        let required_mask = if dirty != 0 { dirty } else { fitted_mask };
        let required: Vec<u8> =
            (1..=FITTED_NOZZLE_COUNT).filter(|h| required_mask & (1u16 << (h - 1)) != 0).collect();
        let deadline = Instant::now() + timeout;
        let mut seen_mask: u16 = 0;
        let mut buf = [0u8; 128];

        while Instant::now() < deadline {
            if (seen_mask & required_mask) == required_mask {
                // Confirmed: clear exactly the required bits.
                self.dirty_heads.fetch_and(!required_mask, Ordering::SeqCst);
                return Ok(required);
            }
            match self.udp.recv_from_forward(&mut buf) {
                Ok((n, _who)) => {
                    let slice = buf.get(..n).unwrap_or(&[]);
                    match parse_inbound(slice) {
                        Some(Inbound::ZeroReached(idx)) => {
                            let head = idx.get();
                            if (1..=FITTED_NOZZLE_COUNT).contains(&head) {
                                seen_mask |= 1u16 << (head - 1);
                            }
                            // Heads 9–12 are empty: their markers, if any
                            // arrive, are ignored, never waited for.
                        }
                        Some(Inbound::LimitTripped { axis, positive }) => {
                            let _ = self.stop_all();
                            return Err(format!(
                                "hardware limit tripped ({axis}{})",
                                if positive { '+' } else { '-' }
                            ));
                        }
                        Some(Inbound::FeederBounceProtection) => {
                            // Latch first: the executor drains this after the
                            // wait returns, and the latch must survive the
                            // error return below.
                            self.bounce_latched.store(true, Ordering::SeqCst);
                            let _ = self.stop_all();
                            return Err("feeder bounce protection (jt) tripped".to_owned());
                        }
                        // ⚠ Deliberately ignore `KK` (StartRequested) and `ok` here.
                        _ => {}
                    }
                }
                Err(e)
                    if matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut) => {}
                Err(e) => return Err(format!("UDP recv error: {e}")),
            }
        }
        let missing: Vec<u8> = (1..=FITTED_NOZZLE_COUNT)
            .filter(|h| {
                required_mask & (1u16 << (h - 1)) != 0 && seen_mask & (1u16 << (h - 1)) == 0
            })
            .collect();
        Err(format!(
            "102w retract not confirmed: zero markers missing for heads {missing:?} \
             (required {required:?} of the fitted set 1–8; heads 9–12 are empty and never waited for)"
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::{Ipv4Addr, UdpSocket};

    /// Whether this host permits UDP sends at all. This sandbox blocks
    /// `sendto` (EPERM) while the machine host does not; the test skips here
    /// rather than failing the code for the environment.
    fn udp_send_works() -> bool {
        let Ok(sock) = UdpSocket::bind((Ipv4Addr::new(127, 0, 0, 1), 0)) else { return false };
        sock.send_to(b"probe", (Ipv4Addr::new(127, 0, 0, 1), 59_999)).is_ok()
    }

    #[test]
    fn jt_latches_a_bounce_event_for_the_executor() {
        if !udp_send_works() {
            return;
        }
        let link =
            match MachineLink::connect(Ipv4Addr::new(127, 0, 0, 1), Ipv4Addr::new(127, 0, 0, 1)) {
                Ok(link) => Arc::new(link),
                Err(_) => return, // status port busy — a shared runner holds it
            };
        let router =
            MachineRouter::new(MachineTopology::TwoBoardVendorGantry, link, None).expect("builds");
        assert!(!router.take_bounce_event(), "nothing latched before any jt");

        // A board trips bounce protection mid-wait.
        let sender = UdpSocket::bind((Ipv4Addr::new(127, 0, 0, 1), 0)).expect("sender binds");
        let handle = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(100));
            let _ = sender.send_to(b"jt", (Ipv4Addr::new(127, 0, 0, 1), 6666));
        });
        let err = router
            .wait_z_telemetry_settled(0, 5, Duration::from_secs(5))
            .expect_err("jt refuses the wait");
        assert!(err.contains("jt"), "{err}");
        let _ = handle.join();
        assert!(router.take_bounce_event(), "the bounce is latched for the executor");
        assert!(!router.take_bounce_event(), "draining clears the latch");
    }

    #[test]
    fn zero_reached_waits_for_the_fitted_eight_not_twelve() {
        if !udp_send_works() {
            return;
        }
        let link =
            match MachineLink::connect(Ipv4Addr::new(127, 0, 0, 1), Ipv4Addr::new(127, 0, 0, 1)) {
                Ok(link) => Arc::new(link),
                Err(_) => return, // status port busy — a shared runner holds it
            };
        let router =
            MachineRouter::new(MachineTopology::TwoBoardVendorGantry, link, None).expect("builds");

        // The board answers 102w with z1..z8 for the fitted heads; z9..z12
        // (empty heads) may or may not arrive — either way they are not waited for.
        let sender = UdpSocket::bind((Ipv4Addr::new(127, 0, 0, 1), 0)).expect("sender binds");
        let handle = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(100));
            for n in 1..=12u8 {
                let payload = format!("z{n}");
                let _ = sender.send_to(payload.as_bytes(), (Ipv4Addr::new(127, 0, 0, 1), 6666));
            }
        });
        let confirmed = router
            .wait_z_zero_reached(Duration::from_secs(5))
            .expect("fitted eight confirm the retract");
        let _ = handle.join();
        assert_eq!(confirmed, vec![1, 2, 3, 4, 5, 6, 7, 8], "exactly the fitted set");
    }

    #[test]
    fn zero_reached_timeout_names_the_missing_heads() {
        if !udp_send_works() {
            return;
        }
        let link =
            match MachineLink::connect(Ipv4Addr::new(127, 0, 0, 1), Ipv4Addr::new(127, 0, 0, 1)) {
                Ok(link) => Arc::new(link),
                Err(_) => return, // status port busy — a shared runner holds it
            };
        let router =
            MachineRouter::new(MachineTopology::TwoBoardVendorGantry, link, None).expect("builds");

        // Only z1..z7 arrive; head 8 never reports.
        let sender = UdpSocket::bind((Ipv4Addr::new(127, 0, 0, 1), 0)).expect("sender binds");
        let handle = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(100));
            for n in 1..=7u8 {
                let payload = format!("z{n}");
                let _ = sender.send_to(payload.as_bytes(), (Ipv4Addr::new(127, 0, 0, 1), 6666));
            }
        });
        let err = router
            .wait_z_zero_reached(Duration::from_millis(300))
            .expect_err("head 8 missing, the wait must refuse");
        let _ = handle.join();
        assert!(err.contains("[8]"), "{err}");
        assert!(err.contains("1–8"), "{err}");
    }

    #[test]
    fn zero_reached_waits_only_for_dirty_heads() {
        if !udp_send_works() {
            return;
        }
        let link =
            match MachineLink::connect(Ipv4Addr::new(127, 0, 0, 1), Ipv4Addr::new(127, 0, 0, 1)) {
                Ok(link) => Arc::new(link),
                Err(_) => return, // status port busy — a shared runner holds it
            };
        let router =
            MachineRouter::new(MachineTopology::TwoBoardVendorGantry, link, None).expect("builds");

        // Only nozzle 1 descended. The send may fail in this sandbox — the
        // dirty bit is set before sending, so the wait still proves the
        // bitmask logic.
        let _ =
            router.head_lift_steps(HeadMode::Code00, NozzleIndex::new(1).expect("head 1"), -100);

        // The board answers 102w with only z1: heads 2–8 never moved and
        // never re-send their markers. That must confirm the retract.
        let sender = UdpSocket::bind((Ipv4Addr::new(127, 0, 0, 1), 0)).expect("sender binds");
        let handle = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(100));
            let _ = sender.send_to(b"z1", (Ipv4Addr::new(127, 0, 0, 1), 6666));
        });
        let confirmed = router
            .wait_z_zero_reached(Duration::from_secs(5))
            .expect("only the dirty head must be waited for");
        let _ = handle.join();
        assert_eq!(confirmed, vec![1], "only head 1 descended");
    }

    #[test]
    fn zero_reached_timeout_names_only_the_dirty_missing_heads() {
        if !udp_send_works() {
            return;
        }
        let link =
            match MachineLink::connect(Ipv4Addr::new(127, 0, 0, 1), Ipv4Addr::new(127, 0, 0, 1)) {
                Ok(link) => Arc::new(link),
                Err(_) => return, // status port busy — a shared runner holds it
            };
        let router =
            MachineRouter::new(MachineTopology::TwoBoardVendorGantry, link, None).expect("builds");

        // Heads 1 and 3 descended; only z1 arrives.
        let _ =
            router.head_lift_steps(HeadMode::Code00, NozzleIndex::new(1).expect("head 1"), -100);
        let _ =
            router.head_lift_steps(HeadMode::Code00, NozzleIndex::new(3).expect("head 3"), -100);

        let sender = UdpSocket::bind((Ipv4Addr::new(127, 0, 0, 1), 0)).expect("sender binds");
        let handle = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(100));
            let _ = sender.send_to(b"z1", (Ipv4Addr::new(127, 0, 0, 1), 6666));
        });
        let err = router
            .wait_z_zero_reached(Duration::from_millis(300))
            .expect_err("head 3 missing, the wait must refuse");
        let _ = handle.join();
        assert!(err.contains("[3]"), "{err}");
        assert!(!err.contains("[2]") && !err.contains("[4]"), "only dirty heads are named: {err}");
    }

    #[test]
    fn zero_reached_clears_dirty_bits_on_a_confirmed_retract() {
        if !udp_send_works() {
            return;
        }
        let link =
            match MachineLink::connect(Ipv4Addr::new(127, 0, 0, 1), Ipv4Addr::new(127, 0, 0, 1)) {
                Ok(link) => Arc::new(link),
                Err(_) => return, // status port busy — a shared runner holds it
            };
        let router =
            MachineRouter::new(MachineTopology::TwoBoardVendorGantry, link, None).expect("builds");

        let _ =
            router.head_lift_steps(HeadMode::Code00, NozzleIndex::new(1).expect("head 1"), -100);

        // z1 arrives → confirmed, and the dirty bit clears. The next wait
        // (no new descend) falls back to the full fitted set: z1 alone must
        // no longer confirm it.
        let sender = UdpSocket::bind((Ipv4Addr::new(127, 0, 0, 1), 0)).expect("sender binds");
        let handle = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(100));
            let _ = sender.send_to(b"z1", (Ipv4Addr::new(127, 0, 0, 1), 6666));
        });
        let confirmed =
            router.wait_z_zero_reached(Duration::from_secs(5)).expect("z1 confirms the retract");
        let _ = handle.join();
        assert_eq!(confirmed, vec![1]);

        let sender = UdpSocket::bind((Ipv4Addr::new(127, 0, 0, 1), 0)).expect("sender binds");
        let handle = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(100));
            let _ = sender.send_to(b"z1", (Ipv4Addr::new(127, 0, 0, 1), 6666));
        });
        let err = router
            .wait_z_zero_reached(Duration::from_millis(300))
            .expect_err("dirty bits cleared: the next wait needs the full fitted set");
        let _ = handle.join();
        assert!(err.contains("[2, 3, 4, 5, 6, 7, 8]"), "{err}");
    }
}
