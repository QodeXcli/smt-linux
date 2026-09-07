//! The hardware seam.
//!
//! Everything the firmware core does is expressed against [`Hardware`], so the control
//! logic, the trajectory buffer, and the watchdog all run against a `MockHardware` (test-only) on
//! the host and against the real STM32F407 peripherals on the target, with no change to
//! the logic. This is the only way this firmware can be tested at all without a board.
//!
//! The real implementation (on-target) wires these methods to peripherals:
//! `now_ticks` → a free-running timer (e.g. TIM2 at a known rate); `command_axis_targets`
//! → the coordinated step generator driven by a fixed-rate master-ticker ISR (see
//! [`crate::stepgen`]); `axis_feedback` → the
//! quadrature encoder counters, or `None` for an open-loop axis; `read_limit` → GPIO;
//! `read_vacuum_switch` → one GPIO (see the trait note on NPN polarity); `set_valve` → the relay outputs; `disable_drives`
//! → whatever kills motion fastest on this board.
//!
//! # ⚠ Safety-relevant — `disable_drives` is the whole safety story on the MCU
//!
//! [`Hardware::disable_drives`] is the firmware's only *automatic* means of stopping (the
//! fitted E-stop is the other one, and it needs a person — see
//! `smt_contract::safety_state`), and it is still software on the same chip that might be
//! the thing that failed. The on-target
//! impl must make it as close to hardware as the board allows — de-assert the drive
//! enable line and halt the step timers directly, not merely stop feeding setpoints.

/// The four motion axes, re-exported from the protocol crate so firmware and host name
/// them the same way.
pub use smt_protocol::opcode::Axis;

/// The number of motion axes on this machine.
pub const AXES: usize = 4;

/// Index of an axis into the fixed per-axis arrays this crate uses (no allocation).
#[must_use]
pub const fn axis_index(axis: Axis) -> usize {
    match axis {
        Axis::X => 0,
        Axis::Y => 1,
        Axis::Z => 2,
        Axis::R => 3,
    }
}

/// The axis at a given index, the inverse of [`axis_index`].
#[must_use]
pub const fn axis_at(index: usize) -> Option<Axis> {
    match index {
        0 => Some(Axis::X),
        1 => Some(Axis::Y),
        2 => Some(Axis::Z),
        3 => Some(Axis::R),
        _ => None,
    }
}

/// State of a limit switch.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LimitState {
    /// Switch open: axis is within travel.
    Clear,
    /// Switch closed: axis is at an end stop.
    Triggered,
}

/// A valve, matching the protocol's valve sub-IDs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Valve {
    /// Vacuum pick.
    VacuumPick,
    /// Purge blow.
    PurgeBlow,
}

/// The abstract hardware the firmware core drives.
///
/// Deliberately expressed in **steps**, not millimetres: the step-per-mm calibration is
/// a host-side / profile concern, and the firmware's job is to hit step targets the host
/// computed. Keeping the firmware in steps means it needs no floating point and no
/// calibration table it could get out of sync with the host.
pub trait Hardware {
    /// Free-running monotonic tick count. Units are board-defined but fixed; the
    /// firmware only ever takes differences, never absolute meaning.
    ///
    /// # ⚠ Safety-relevant contract: it must be monotonic across the **full** `u64`
    ///
    /// "Monotonic" here is a hard requirement, not a nicety, and the obvious
    /// implementation violates it. A hardware counter is typically 32-bit (the STM32's
    /// DWT cycle counter is), and returning it zero-extended makes `now` jump *backwards*
    /// every 2^32 counts. Because every consumer in this crate computes elapsed time with
    /// `saturating_sub`, a backwards jump does not produce an error — it produces
    /// silently wrong answers in the two places that matter most:
    ///
    /// * [`crate::watchdog::Watchdog::silent_for`] returns `0` for a whole wrap period,
    ///   so the host-silence watchdog — this firmware's only automatic stop when the link
    ///   dies — stops tripping.
    /// * [`crate::trajectory::Trajectory::setpoint`] takes the `now <= first.at_tick`
    ///   branch and commands the **first** checkpoint's position, moving the gantry back
    ///   to where it was.
    ///
    /// An implementation over a narrower counter must therefore extend it, by bumping a
    /// high half whenever it observes the raw value decrease — which requires being
    /// polled more often than once per wrap period. See `firmware-stm32f407`'s
    /// `Board::now_ticks` for the reference implementation.
    fn now_ticks(&self) -> u64;

    /// Read bytes from the host UART into `buf`, returning how many. Non-blocking:
    /// `0` means nothing arrived, which is normal.
    fn read_host(&mut self, buf: &mut [u8]) -> usize;

    /// Write bytes to the host UART, returning how many were accepted.
    fn write_host(&mut self, bytes: &[u8]) -> usize;

    /// Command **all axes at once** to their step targets, indexed by [`axis_index`].
    ///
    /// Deliberately coordinated rather than one axis at a time: the step generator
    /// ([`crate::stepgen`]) must see every axis's target together to keep them on the
    /// commanded straight line. A per-axis interface structurally invites independent,
    /// uncoordinated motion — two axes drifting out of phase leave the line, which a
    /// placement machine cannot tolerate. Handing over the whole vector also makes the
    /// call atomic: the axes can never be left half-updated by a fault discovered
    /// partway through.
    fn command_axis_targets(&mut self, targets: [i32; AXES]);

    /// Measured axis position in steps, or `None` for an axis with no encoder.
    ///
    /// **`None` means "cannot tell", never zero.** An open-loop axis — possibly R, the
    /// unresolved hardware question — returns `None` here, and following-error detection
    /// for it is impossible, not merely unimplemented.
    fn axis_feedback(&self, axis: Axis) -> Option<i32>;

    /// Read an axis's limit switch.
    fn read_limit(&self, axis: Axis) -> LimitState;

    /// Read the shared vacuum switch: `true` when vacuum is at or beyond the setpoint.
    ///
    /// The fitted sensor is an **SMC ZSE30A-01-N-L** — a digital vacuum switch, not an
    /// analog transducer. There is deliberately no ADC method any more: the legacy
    /// controller never read its ADC at all (`docs/FIRMWARE-FINDINGS.md`), and the
    /// threshold now lives in the sensor rather than in software.
    ///
    /// # ⚠ The board layer owns the polarity
    /// The part has an **NPN open-collector** output: it *sinks* when asserted, so the
    /// line reads **LOW for "vacuum present"** and floats otherwise, and it needs a
    /// pull-up. Implementations must normalise that here — everything above this trait
    /// sees plain "vacuum achieved: yes/no".
    fn read_vacuum_switch(&self) -> bool;

    /// Energise or de-energise a valve.
    fn set_valve(&mut self, valve: Valve, energised: bool);

    /// ⚠ Remove motion power as directly as the board allows. The firmware's only stop.
    fn disable_drives(&mut self);
}

#[cfg(test)]
pub use mock::MockHardware;

#[cfg(test)]
mod mock {
    use super::{Axis, Hardware, LimitState, Valve, AXES};

    /// A host-side stand-in for the board, for tests. Records commands, replays scripted
    /// host bytes and feedback, and lets tests drive the clock and limit switches.
    #[derive(Debug)]
    pub struct MockHardware {
        /// Current monotonic tick, advanced by the test.
        pub ticks: u64,
        /// Bytes the firmware will read as if from the host.
        pub host_in: std::collections::VecDeque<u8>,
        /// Bytes the firmware has written to the host.
        pub host_out: Vec<u8>,
        /// Last commanded step target per axis.
        pub commanded: [i32; AXES],
        /// Scripted encoder feedback per axis; `None` = open loop.
        pub feedback: [Option<i32>; AXES],
        /// Limit switch state per axis.
        pub limits: [LimitState; AXES],
        /// Vacuum ADC value.
        vacuum_switch: bool,
        /// Valve states: [vacuum, purge].
        pub valves: [bool; 2],
        /// Whether `disable_drives` has been called.
        pub drives_disabled: bool,
    }

    impl Default for MockHardware {
        fn default() -> Self {
            MockHardware {
                ticks: 0,
                host_in: std::collections::VecDeque::new(),
                host_out: Vec::new(),
                commanded: [0; AXES],
                feedback: [None; AXES],
                limits: [LimitState::Clear; AXES],
                vacuum_switch: false,
                valves: [false; 2],
                drives_disabled: false,
            }
        }
    }

    impl MockHardware {
        /// A fresh mock at tick 0.
        #[must_use]
        pub fn new() -> Self {
            MockHardware::default()
        }

        /// Advance the clock.
        pub fn advance(&mut self, ticks: u64) {
            self.ticks = self.ticks.saturating_add(ticks);
        }

        /// Queue bytes for the firmware to read as host input.
        pub fn feed_host(&mut self, bytes: &[u8]) {
            self.host_in.extend(bytes.iter().copied());
        }
    }

    impl Hardware for MockHardware {
        fn now_ticks(&self) -> u64 {
            self.ticks
        }
        fn read_host(&mut self, buf: &mut [u8]) -> usize {
            let mut n = 0;
            for slot in buf.iter_mut() {
                match self.host_in.pop_front() {
                    Some(b) => {
                        *slot = b;
                        n += 1;
                    }
                    None => break,
                }
            }
            n
        }
        fn write_host(&mut self, bytes: &[u8]) -> usize {
            self.host_out.extend_from_slice(bytes);
            bytes.len()
        }
        fn command_axis_targets(&mut self, targets: [i32; super::AXES]) {
            self.commanded = targets;
        }
        fn axis_feedback(&self, axis: Axis) -> Option<i32> {
            self.feedback[super::axis_index(axis)]
        }
        fn read_limit(&self, axis: Axis) -> LimitState {
            self.limits[super::axis_index(axis)]
        }
        fn read_vacuum_switch(&self) -> bool {
            self.vacuum_switch
        }
        fn set_valve(&mut self, valve: Valve, energised: bool) {
            let i = match valve {
                Valve::VacuumPick => 0,
                Valve::PurgeBlow => 1,
            };
            self.valves[i] = energised;
        }
        fn disable_drives(&mut self) {
            self.drives_disabled = true;
            self.valves = [false; 2];
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn axis_index_round_trips() {
        for i in 0..AXES {
            let axis = axis_at(i).expect("valid index");
            assert_eq!(axis_index(axis), i);
        }
        assert_eq!(axis_at(AXES), None);
    }

    #[test]
    fn mock_records_commands_and_disable() {
        let mut hw = MockHardware::new();
        hw.command_axis_targets([1234, 5, 6, 7]);
        assert_eq!(hw.commanded[axis_index(Axis::X)], 1234);
        assert_eq!(hw.commanded[axis_index(Axis::R)], 7);
        hw.set_valve(Valve::VacuumPick, true);
        assert!(hw.valves[0]);
        hw.disable_drives();
        assert!(hw.drives_disabled);
        assert!(!hw.valves[0], "disable_drives must also drop the valves");
    }
}
