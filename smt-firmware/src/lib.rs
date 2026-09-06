//! # smt-firmware
//!
//! The STM32F407 firmware core: streamed-trajectory motion, a communications watchdog,
//! and per-axis limit and following-error checking. `no_std`, no allocation, and — the
//! point of the whole design — **host-testable**, because every hardware touch goes
//! through the [`hal::Hardware`] trait and every test drives a mock.
//!
//! ## Architecture, per `CLAUDE.md`
//!
//! The axis control loop lives on the MCU and runs as fast as the MCU can, decoupled
//! from the host link. The host streams trajectory checkpoints ahead of time
//! ([`trajectory`], the Grbl/LinuxCNC pattern) and the firmware interpolates between them
//! locally. A 115200-baud link cannot carry a servo-rate command stream, so it does not
//! try to — it carries checkpoints, and the firmware fills the gaps.
//!
//! ## ⚠ Safety — the firmware is the last line, and it is still software
//!
//! There is no hardware E-stop on this machine (`smt_contract::safety_state`). The
//! firmware's [`watchdog`] independently stops the machine when the host goes silent,
//! and the control loop stops on any axis fault or trajectory underrun. But every one of
//! those stops runs on this same MCU: if the MCU itself hangs, nothing here fires. A
//! hardware E-stop that cuts drive power independent of this chip remains the
//! recommended, still-uninstalled remedy, and every stop path in this crate is marked
//! `⚠` to keep that visible.
//!
//! ## The on-target shell (not in this crate)
//!
//! This crate is pure logic. The bare-metal entry point — `cortex-m-rt`'s `#[entry]`, a
//! `memory.x` linker script for the STM32F407ZET6, a panic handler that calls
//! [`hal::Hardware::disable_drives`], and the real `Hardware` impl over the HAL — is a
//! thin shell built for `thumbv7em-none-eabihf` on the target. It is deliberately kept
//! out of the workspace so everything here builds and tests on the host with no embedded
//! toolchain. Its `main` is essentially:
//!
//! ```ignore
//! let mut fw = Firmware::<Board, 32>::new(board, axis_configs, WATCHDOG_TICKS);
//! loop { fw.control_tick(); }
//! ```

#![cfg_attr(not(test), no_std)]
// A panic in firmware is a reset with the drives in an unknown state. Library code must
// not panic; test code asserts.
#![cfg_attr(
    not(test),
    warn(clippy::unwrap_used, clippy::expect_used, clippy::panic, clippy::indexing_slicing)
)]
#![cfg_attr(test, allow(clippy::indexing_slicing))]

pub mod axis;
pub mod hal;
pub mod proto;
pub mod stepgen;
pub mod trajectory;
pub mod watchdog;

use axis::{evaluate, AxisConfig, AxisStatus};
use hal::{axis_at, Axis, Hardware, LimitState, AXES};
use smt_protocol::checksum::ChecksumStrategy;
use smt_protocol::decode::{DecodeOutcome, Decoder, FramingMode, PayloadLengthTable};
use smt_protocol::opcode::CommandId;
use trajectory::{Checkpoint, Interp, Trajectory};
use watchdog::{Watchdog, WatchdogState};

/// Size of the firmware's receive accumulator, in bytes. A handful of max-size frames.
const RX_CAP: usize = 256;

/// The firmware's top-level operating state.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FirmwareState {
    /// Powered, no trajectory in flight, drives holding.
    Idle,
    /// Executing a streamed trajectory.
    Running,
    /// A local stop is in force (watchdog trip, axis fault, or trajectory underrun).
    /// Latched — cleared only by an authorised rearm, never by the condition passing.
    LocalStop {
        /// Why the stop was taken.
        cause: StopCause,
    },
}

/// Why the firmware took a local stop.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StopCause {
    /// The host went silent past the watchdog deadline.
    WatchdogTimeout,
    /// A commanded target left an axis's soft-limit window.
    SoftLimit(Axis),
    /// A closed-loop axis deviated from its command beyond tolerance.
    FollowingError(Axis),
    /// A limit switch tripped unexpectedly.
    LimitSwitch(Axis),
    /// The trajectory buffer emptied while motion was in progress.
    TrajectoryUnderrun,
    /// The host commanded a stop.
    HostCommanded,
}

/// What one control tick did.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TickReport {
    /// State after the tick.
    pub state: FirmwareState,
    /// Valid frames decoded from the host this tick.
    pub frames_handled: u8,
    /// Whether drives are currently commanded (false in Idle/LocalStop).
    pub drives_active: bool,
}

/// The firmware core, generic over the hardware and the trajectory capacity.
#[derive(Debug)]
pub struct Firmware<H, const TRAJ_CAP: usize> {
    hw: H,
    axes: [AxisConfig; AXES],
    trajectory: Trajectory<TRAJ_CAP>,
    watchdog: Watchdog,
    checksum: ChecksumStrategy,
    lengths: PayloadLengthTable,
    rx: [u8; RX_CAP],
    rx_len: usize,
    state: FirmwareState,
}

impl<H: Hardware, const TRAJ_CAP: usize> Firmware<H, TRAJ_CAP> {
    /// Build the firmware.
    ///
    /// `checksum` is the frame checksum convention; on the new protocol we choose it
    /// rather than guess it. The length table is seeded with the new command payload
    /// sizes so framing is authoritative from the first byte.
    #[must_use]
    pub fn new(
        hw: H,
        axes: [AxisConfig; AXES],
        watchdog_deadline_ticks: u64,
        checksum: ChecksumStrategy,
    ) -> Self {
        let lengths = PayloadLengthTable::empty()
            .with(proto::cmd::STREAM_CHECKPOINT, proto::CHECKPOINT_PAYLOAD_LEN as u8)
            .with(proto::cmd::STOP, 0)
            .with(proto::cmd::GET_STATUS, 0);
        Firmware {
            hw,
            axes,
            trajectory: Trajectory::new(),
            watchdog: Watchdog::new(watchdog_deadline_ticks),
            checksum,
            lengths,
            rx: [0u8; RX_CAP],
            rx_len: 0,
            state: FirmwareState::Idle,
        }
    }

    /// The current state.
    #[must_use]
    pub fn state(&self) -> FirmwareState {
        self.state
    }

    /// Borrow the hardware (tests inspect it; on target it is not needed).
    #[must_use]
    pub fn hardware(&self) -> &H {
        &self.hw
    }

    /// Run one control tick. Call this as fast as the MCU allows.
    ///
    /// # ⚠ Safety-relevant path
    /// This is where every stop decision is made. Order matters: host frames and the
    /// watchdog are processed before any setpoint is emitted, so a stop that arrived
    /// this tick takes effect this tick, not next.
    pub fn control_tick(&mut self) -> TickReport {
        let now = self.hw.now_ticks();

        // 1. Ingest host frames. Any valid frame feeds the watchdog (liveness); command
        //    frames are dispatched.
        let frames_handled = self.ingest_host(now);

        // 2. Watchdog. A trip is an unconditional local stop.
        if let WatchdogState::TrippedLocalStop { .. } = self.watchdog.poll(now) {
            return self.enter_local_stop(StopCause::WatchdogTimeout);
        }
        // Already latched in a stop: stay stopped until an authorised rearm.
        if let FirmwareState::LocalStop { .. } = self.state {
            self.hw.disable_drives();
            return TickReport { state: self.state, frames_handled, drives_active: false };
        }

        // 3. Unexpected limit switches are a stop, whatever the trajectory says.
        for i in 0..AXES {
            if let Some(axis) = axis_at(i) {
                if self.hw.read_limit(axis) == LimitState::Triggered {
                    return self.enter_local_stop(StopCause::LimitSwitch(axis));
                }
            }
        }

        // 4. Compute this tick's setpoint from the streamed trajectory.
        self.trajectory.advance_to(now);
        match self.trajectory.setpoint(now) {
            Interp::Idle => {
                self.state = FirmwareState::Idle;
                TickReport { state: self.state, frames_handled, drives_active: false }
            }
            Interp::Underrun { .. } => {
                // The buffer emptied mid-motion: hold and stop, never extrapolate.
                self.enter_local_stop(StopCause::TrajectoryUnderrun)
            }
            Interp::Setpoint { steps } => {
                if let Some(report) = self.apply_setpoint(steps, frames_handled) {
                    report
                } else {
                    self.state = FirmwareState::Running;
                    TickReport { state: self.state, frames_handled, drives_active: true }
                }
            }
        }
    }

    /// Apply a per-axis setpoint, checking limits and following error. Returns `Some`
    /// with a stop report if any axis faults, `None` if all axes were commanded cleanly.
    ///
    /// Every axis is evaluated **before** any is commanded. A fault on the last axis
    /// must not leave the earlier ones already driven at a new target: motion is
    /// commanded as one coordinated vector or not at all. This is also what lets the
    /// step generator keep the axes on the commanded line — see [`crate::stepgen`].
    fn apply_setpoint(&mut self, steps: [i32; AXES], frames_handled: u8) -> Option<TickReport> {
        let mut targets = [0_i32; AXES];
        for i in 0..AXES {
            let axis = axis_at(i)?;
            let config = self.axes.get(i)?;
            let target = *steps.get(i)?;
            let measured = self.hw.axis_feedback(axis);
            match evaluate(config, target, measured) {
                AxisStatus::SoftLimitViolation { .. } => {
                    return Some(self.enter_local_stop(StopCause::SoftLimit(axis)));
                }
                AxisStatus::FollowingError { .. } => {
                    return Some(self.enter_local_stop(StopCause::FollowingError(axis)));
                }
                // Ok and FollowingUnknown both proceed — but they are different facts.
                // FollowingUnknown (open-loop R) means "cannot verify", recorded honestly
                // and never treated as a positive all-clear.
                AxisStatus::Ok | AxisStatus::FollowingUnknown => {
                    *targets.get_mut(i)? = config.clamp(target);
                }
            }
        }
        // All axes cleared: commit the whole vector at once.
        self.hw.command_axis_targets(targets);
        let _ = frames_handled;
        None
    }

    /// Read host bytes, decode frames, dispatch, and feed the watchdog. Returns the
    /// number of valid frames handled.
    fn ingest_host(&mut self, now: u64) -> u8 {
        // Pull available bytes into the accumulator, capped.
        let mut scratch = [0u8; 128];
        loop {
            let space = RX_CAP.saturating_sub(self.rx_len);
            if space == 0 {
                break;
            }
            let want = scratch.len().min(space);
            let n = self.hw.read_host(scratch.get_mut(..want).unwrap_or(&mut []));
            if n == 0 {
                break;
            }
            let dst = self.rx.get_mut(self.rx_len..self.rx_len + n);
            let src = scratch.get(..n);
            if let (Some(dst), Some(src)) = (dst, src) {
                dst.copy_from_slice(src);
                self.rx_len += n;
            } else {
                break;
            }
        }

        // Decode with the authoritative length table.
        let decoder = Decoder::new(self.checksum, FramingMode::LengthTable(&self.lengths));
        let mut consumed = 0usize;
        let mut frames = 0u8;
        // Collect actions first (the decoder borrows &self.lengths, so we cannot touch
        // &mut self.trajectory inside the loop).
        let mut actions: [Option<Action>; 16] = [None; 16];
        let mut n_actions = 0usize;
        loop {
            let remaining = self.rx.get(consumed..self.rx_len).unwrap_or(&[]);
            match decoder.decode_next(remaining) {
                DecodeOutcome::Frame { frame, consumed: c, .. } => {
                    frames = frames.saturating_add(1);
                    if n_actions < actions.len() {
                        if let Some(slot) = actions.get_mut(n_actions) {
                            *slot = Action::from_frame(frame.command, frame.payload);
                            n_actions += 1;
                        }
                    }
                    consumed += c;
                }
                DecodeOutcome::Discarded { bytes, .. } => consumed += bytes,
                DecodeOutcome::NeedMoreData => break,
            }
        }
        // Drain consumed bytes.
        if consumed > 0 {
            let keep = self.rx_len.saturating_sub(consumed);
            self.rx.copy_within(consumed.min(self.rx_len)..self.rx_len, 0);
            self.rx_len = keep;
        }
        if frames > 0 {
            self.watchdog.feed(now);
        }
        // Apply the collected actions.
        for action in actions.iter().take(n_actions).flatten() {
            self.apply_action(*action);
        }
        frames
    }

    fn apply_action(&mut self, action: Action) {
        match action {
            Action::Checkpoint(cp) => {
                // A checkpoint that does not fit or goes back in time is dropped; the
                // trajectory enforces monotonicity. A dropped checkpoint shows up as an
                // eventual underrun, which stops the machine — safe by construction.
                let _ = self.trajectory.push(cp);
            }
            Action::Stop => {
                self.enter_local_stop(StopCause::HostCommanded);
            }
            Action::StatusRequested => {
                // Firmware-owned reply. Skeleton: a single status byte frame would go
                // here once the status payload layout is finalised.
            }
            Action::Ignored => {}
        }
    }

    /// Enter a latched local stop: cut drives, close valves, record the cause.
    ///
    /// # ⚠ Safety-relevant path
    fn enter_local_stop(&mut self, cause: StopCause) -> TickReport {
        self.hw.disable_drives();
        self.state = FirmwareState::LocalStop { cause };
        TickReport { state: self.state, frames_handled: 0, drives_active: false }
    }

    /// Attempt to clear a local stop after an authorised host rearm. Succeeds only if the
    /// watchdog can be rearmed (a fresh frame is in) and no limit switch is asserted.
    /// Clearing the stop returns the firmware to `Idle`, never straight to motion.
    pub fn try_rearm(&mut self) -> bool {
        let now = self.hw.now_ticks();
        if !matches!(self.state, FirmwareState::LocalStop { .. }) {
            return false;
        }
        if !self.watchdog.rearm(now) {
            return false;
        }
        for i in 0..AXES {
            if let Some(axis) = axis_at(i) {
                if self.hw.read_limit(axis) == LimitState::Triggered {
                    return false;
                }
            }
        }
        self.state = FirmwareState::Idle;
        true
    }
}

/// A decoded host command, extracted before touching `&mut self` (the decoder borrows
/// the length table immutably).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Action {
    Checkpoint(Checkpoint),
    Stop,
    StatusRequested,
    Ignored,
}

impl Action {
    fn from_frame(command: CommandId, payload: &[u8]) -> Option<Action> {
        Some(match command {
            proto::cmd::STREAM_CHECKPOINT => match proto::decode_checkpoint(payload) {
                Ok(cp) => Action::Checkpoint(cp),
                Err(_) => Action::Ignored,
            },
            proto::cmd::STOP => Action::Stop,
            proto::cmd::GET_STATUS => Action::StatusRequested,
            _ => Action::Ignored,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use hal::MockHardware;
    use smt_protocol::checksum::{ChecksumAlgorithm, ChecksumSpan};
    use smt_protocol::frame::Frame;
    use smt_protocol::opcode::SubId;

    fn strategy() -> ChecksumStrategy {
        ChecksumStrategy::new(ChecksumAlgorithm::Xor, ChecksumSpan::CommandThroughPayload)
    }

    fn axes() -> [AxisConfig; AXES] {
        [
            AxisConfig {
                axis: Axis::X,
                min_steps: -100_000,
                max_steps: 100_000,
                max_following_error_steps: 50,
            },
            AxisConfig {
                axis: Axis::Y,
                min_steps: -100_000,
                max_steps: 100_000,
                max_following_error_steps: 50,
            },
            AxisConfig {
                axis: Axis::Z,
                min_steps: -100_000,
                max_steps: 100_000,
                max_following_error_steps: 50,
            },
            AxisConfig {
                axis: Axis::R,
                min_steps: -100_000,
                max_steps: 100_000,
                max_following_error_steps: 50,
            },
        ]
    }

    fn firmware() -> Firmware<MockHardware, 32> {
        Firmware::new(MockHardware::new(), axes(), 1000, strategy())
    }

    fn checkpoint_frame(cp: &Checkpoint) -> Vec<u8> {
        let mut payload = [0u8; proto::CHECKPOINT_PAYLOAD_LEN];
        let _ = proto::encode_checkpoint(cp, &mut payload);
        let f = Frame::new(proto::cmd::STREAM_CHECKPOINT, SubId(0), &payload);
        let mut buf = vec![0u8; f.encoded_len()];
        f.encode_into(&mut buf, strategy()).expect("encode");
        buf
    }

    fn stop_frame() -> Vec<u8> {
        let f = Frame::new(proto::cmd::STOP, SubId(0), &[]);
        let mut buf = vec![0u8; f.encoded_len()];
        f.encode_into(&mut buf, strategy()).expect("encode");
        buf
    }

    #[test]
    fn streamed_checkpoints_drive_interpolated_motion() {
        let mut fw = firmware();
        // Host streams two checkpoints, then time advances into the segment.
        let c0 = checkpoint_frame(&Checkpoint { at_tick: 100, steps: [0, 0, 0, 0] });
        let c1 = checkpoint_frame(&Checkpoint { at_tick: 200, steps: [1000, 0, 0, 0] });
        fw.hw.feed_host(&c0);
        fw.hw.feed_host(&c1);
        fw.hw.ticks = 150;
        let report = fw.control_tick();
        assert_eq!(report.frames_handled, 2);
        assert_eq!(report.state, FirmwareState::Running);
        assert!(report.drives_active);
        // Halfway through the segment -> X commanded to 500 steps.
        assert_eq!(fw.hardware().commanded[hal::axis_index(Axis::X)], 500);
    }

    #[test]
    fn the_watchdog_stops_the_machine_when_the_host_goes_silent() {
        let mut fw = firmware();
        let c0 = checkpoint_frame(&Checkpoint { at_tick: 100, steps: [0, 0, 0, 0] });
        let c1 = checkpoint_frame(&Checkpoint { at_tick: 5000, steps: [1000, 0, 0, 0] });
        fw.hw.feed_host(&c0);
        fw.hw.feed_host(&c1);
        fw.hw.ticks = 150;
        fw.control_tick(); // fed, running
                           // Host goes silent; time passes the 1000-tick deadline.
        fw.hw.ticks = 1200;
        let report = fw.control_tick();
        assert_eq!(report.state, FirmwareState::LocalStop { cause: StopCause::WatchdogTimeout });
        assert!(fw.hardware().drives_disabled, "the watchdog must cut drives");
        assert!(!report.drives_active);
    }

    #[test]
    fn a_trajectory_underrun_stops_rather_than_extrapolating() {
        let mut fw = firmware();
        // One segment, no refill. Time runs past the last checkpoint but stays well
        // within the 1000-tick watchdog deadline, so the underrun — not the watchdog —
        // is what stops the machine.
        fw.hw.feed_host(&checkpoint_frame(&Checkpoint { at_tick: 100, steps: [0, 0, 0, 0] }));
        fw.hw.feed_host(&checkpoint_frame(&Checkpoint { at_tick: 200, steps: [1000, 0, 0, 0] }));
        fw.hw.ticks = 150;
        assert_eq!(fw.control_tick().state, FirmwareState::Running);
        fw.hw.ticks = 250; // past the last checkpoint, still inside the watchdog deadline
        let report = fw.control_tick();
        assert_eq!(
            report.state,
            FirmwareState::LocalStop { cause: StopCause::TrajectoryUnderrun },
            "the buffer emptied mid-motion: hold and stop, never extrapolate"
        );
    }

    #[test]
    fn a_soft_limit_violation_stops_the_machine() {
        let mut fw = firmware();
        // Checkpoint beyond the +100_000 limit.
        fw.hw.feed_host(&checkpoint_frame(&Checkpoint { at_tick: 100, steps: [0, 0, 0, 0] }));
        fw.hw.feed_host(&checkpoint_frame(&Checkpoint { at_tick: 200, steps: [500_000, 0, 0, 0] }));
        fw.hw.ticks = 150; // mid-segment: X interpolates to 250_000, past the +100_000 limit
        let report = fw.control_tick();
        assert_eq!(report.state, FirmwareState::LocalStop { cause: StopCause::SoftLimit(Axis::X) });
    }

    #[test]
    fn a_closed_loop_following_error_stops_but_open_loop_r_cannot() {
        let mut fw = firmware();
        // X has feedback that lags far behind command -> following error.
        fw.hw.feedback[hal::axis_index(Axis::X)] = Some(0);
        fw.hw.feed_host(&checkpoint_frame(&Checkpoint { at_tick: 100, steps: [0, 0, 0, 0] }));
        fw.hw.feed_host(&checkpoint_frame(&Checkpoint { at_tick: 200, steps: [1000, 0, 0, 0] }));
        fw.hw.ticks = 150; // mid-segment: X commanded ~500, measured 0 -> error 500 > 50
        let report = fw.control_tick();
        assert_eq!(
            report.state,
            FirmwareState::LocalStop { cause: StopCause::FollowingError(Axis::X) }
        );

        // R has no feedback: a large move commands without a following-error stop,
        // because none is detectable. That is the honest, and dangerous, reality.
        let mut fw = firmware();
        fw.hw.feedback[hal::axis_index(Axis::R)] = None;
        fw.hw.feed_host(&checkpoint_frame(&Checkpoint { at_tick: 100, steps: [0, 0, 0, 0] }));
        fw.hw.feed_host(&checkpoint_frame(&Checkpoint { at_tick: 200, steps: [0, 0, 0, 1000] }));
        fw.hw.ticks = 150;
        let report = fw.control_tick();
        assert_eq!(report.state, FirmwareState::Running, "R has no detectable following error");
    }

    #[test]
    fn a_host_stop_command_stops_the_machine() {
        let mut fw = firmware();
        fw.hw.feed_host(&stop_frame());
        fw.hw.ticks = 10;
        let report = fw.control_tick();
        assert_eq!(report.state, FirmwareState::LocalStop { cause: StopCause::HostCommanded });
        assert!(fw.hardware().drives_disabled);
    }

    #[test]
    fn a_local_stop_is_latched_and_needs_an_authorised_rearm() {
        let mut fw = firmware();
        fw.hw.feed_host(&stop_frame());
        fw.hw.ticks = 10;
        fw.control_tick();
        assert!(matches!(fw.state(), FirmwareState::LocalStop { .. }));

        // Time passes but the stop stays latched (Axiom A3).
        fw.hw.ticks = 20;
        let report = fw.control_tick();
        assert!(matches!(report.state, FirmwareState::LocalStop { .. }));

        // Rearm requires a fresh frame within the watchdog deadline.
        fw.hw.feed_host(&checkpoint_frame(&Checkpoint { at_tick: 999_999, steps: [0, 0, 0, 0] }));
        fw.control_tick(); // ingests the frame, feeds watchdog, but stays latched
        assert!(fw.try_rearm(), "rearm succeeds with a fresh frame and no limit tripped");
        assert_eq!(
            fw.state(),
            FirmwareState::Idle,
            "rearm returns to Idle, never straight to motion"
        );
    }

    #[test]
    fn an_unexpected_limit_switch_stops_the_machine() {
        let mut fw = firmware();
        fw.hw.feed_host(&checkpoint_frame(&Checkpoint { at_tick: 100, steps: [0, 0, 0, 0] }));
        fw.hw.feed_host(&checkpoint_frame(&Checkpoint { at_tick: 200, steps: [1000, 0, 0, 0] }));
        fw.hw.limits[hal::axis_index(Axis::Y)] = LimitState::Triggered;
        fw.hw.ticks = 150;
        let report = fw.control_tick();
        assert_eq!(
            report.state,
            FirmwareState::LocalStop { cause: StopCause::LimitSwitch(Axis::Y) }
        );
    }
}
