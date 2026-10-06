//! A four-axis `ZMC` in memory: the dry-run backend.
//!
//! It is a [`ZmcConsole`] like any other, so `crate::zmc::gantry::Gantry` runs against it
//! unchanged. What it adds is the two things a dry run is for:
//!
//! 1. **A transcript.** Every command string, in order, with the controller's reply —
//!    reviewable against `ZDevelop`'s own terminal before a controller ever sees it. That
//!    matters here because the ZBasic argument forms are inferred, not specified
//!    (`crate::zmc::zbasic`).
//! 2. **Time.** Each move is costed with a trapezoidal profile from the axis's own
//!    `SPEED`/`ACCEL`/`DECEL`, so a dry run yields the commanded cycle time — which is
//!    what makes a throughput figure arithmetic instead of a hope.
//!
//! It also refuses what the controller would refuse: a `MOVEABS` past a soft limit is
//! rejected and recorded. A dry run that silently allowed an illegal move would be worse
//! than no dry run.
//!
//! # What it is not
//!
//! It is not a model of the drives, the mechanics, or the machine. It does not know that
//! `Y1` and `Y2` are bolted to the same beam; the sim will happily run them apart, which
//! is precisely why `Gantry` enforces the pairing rather than trusting the controller to.
//! It cannot tell you whether a single pulse edge left the connector — `DPOS` advancing
//! never could, on real hardware either.

use std::collections::BTreeMap;

use super::zbasic::{AxisParam, StopMode, ZmcAxis, ZmcCommand, ZmcConsole, ZmcConsoleError};

/// Whether a `CANCEL` / `RAPIDSTOP` mode ends the move that is running now.
const fn ends_current_move(mode: StopMode) -> bool {
    matches!(
        mode,
        StopMode::CurrentOnly | StopMode::CurrentAndBuffer | StopMode::AbortPulsesImmediately
    )
}

/// One entry in the dry run's transcript.
#[derive(Debug, Clone, PartialEq)]
pub struct Transcript {
    /// The command as it would go on the wire.
    pub sent: String,
    /// The reply, or the refusal rendered for the log.
    pub reply: String,
    /// Virtual time, in nanoseconds since the sim started, when the command was accepted.
    pub at_ns: u64,
    /// Whether this command could command motion ([`ZmcCommand::is_motive`]).
    pub motive: bool,
}

/// One axis of the simulated controller.
#[derive(Debug, Clone, PartialEq)]
struct SimAxis {
    atype: f64,
    units: f64,
    dpos: f64,
    speed: f64,
    accel: f64,
    decel: f64,
    fs_limit: f64,
    rs_limit: f64,
    enabled: f64,
    status: f64,
    creep: f64,
    datum_in: f64,
    fwd_in: f64,
    rev_in: f64,
    /// Virtual time at which the axis finishes its current move.
    busy_until_ns: u64,
}

impl Default for SimAxis {
    fn default() -> Self {
        // These are the values the real controller actually reported on 2026-10-05
        // (docs/MOTION-CONTROLLER-SELECTION.md §14), so a dry run starts from the machine's
        // as-found state rather than from a tidy one.
        Self {
            atype: 7.0,
            units: 1.0,
            dpos: 0.0,
            speed: 1_000.0,
            accel: 10_000.0,
            decel: 10_000.0,
            fs_limit: 200_000_000.0,
            rs_limit: -200_000_000.0,
            enabled: 1.0,
            status: 0.0,
            creep: 0.0,
            // -1 is the controller's "no input assigned", which is what ALM_IN read on
            // 2026-09-21 and what every limit input on this machine still reads.
            datum_in: -1.0,
            fwd_in: -1.0,
            rev_in: -1.0,
            busy_until_ns: 0,
        }
    }
}

/// A simulated `ZMC304X-1`.
#[derive(Debug, Clone)]
pub struct SimulatedZmc {
    axes: BTreeMap<u8, SimAxis>,
    base: u8,
    now_ns: u64,
    transcript: Vec<Transcript>,
    /// How many moves were refused by a soft limit.
    limit_refusals: usize,
    /// Set to simulate a dead link from this command onward.
    link_down: bool,
}

impl Default for SimulatedZmc {
    fn default() -> Self {
        Self::new()
    }
}

impl SimulatedZmc {
    /// A controller in the state the real one was read in on 2026-10-05: `ATYPE 7`,
    /// `UNITS 1`, `DPOS 0`, `AXIS_ENABLE 1`, soft limits at `±200,000,000`.
    #[must_use]
    pub fn new() -> Self {
        let axes = (0..ZmcAxis::COUNT).map(|n| (n, SimAxis::default())).collect();
        Self {
            axes,
            base: 0,
            now_ns: 0,
            transcript: Vec::new(),
            limit_refusals: 0,
            link_down: false,
        }
    }

    /// Simulate the link dying. Every later command fails with
    /// [`ZmcConsoleError::LinkFailed`], which is the case the host cannot distinguish from
    /// "the command ran and the reply was lost".
    pub fn drop_link(&mut self) {
        self.link_down = true;
    }

    /// Force an axis's `ATYPE`, to rehearse a controller configured differently.
    ///
    /// Not a `write`: this project never writes `ATYPE` (it is how the machine is wired,
    /// not a preference), so the only way to put a different one in front of the gantry is
    /// to set it on the simulated controller directly.
    pub fn force_atype(&mut self, axis: ZmcAxis, atype: f64) {
        if let Some(a) = self.axes.get_mut(&axis.index()) {
            a.atype = atype;
        }
    }

    /// The transcript, in order.
    #[must_use]
    pub fn transcript(&self) -> &[Transcript] {
        &self.transcript
    }

    /// Virtual elapsed time, in nanoseconds — the commanded duration of everything the
    /// dry run has executed.
    #[must_use]
    pub const fn elapsed_ns(&self) -> u64 {
        self.now_ns
    }

    /// How many moves a soft limit refused.
    #[must_use]
    pub const fn limit_refusals(&self) -> usize {
        self.limit_refusals
    }

    /// The demanded position of an axis, in units.
    #[must_use]
    pub fn dpos(&self, axis: ZmcAxis) -> Option<f64> {
        self.axes.get(&axis.index()).map(|a| a.dpos)
    }

    /// Trapezoidal (or triangular, for a short move) duration in seconds.
    ///
    /// `v`, `a` and `d` in units/s and units/s². A non-positive speed or ramp means the
    /// axis was never configured, and the move is costed as instantaneous rather than as
    /// infinite — the configuration gap is reported by `Gantry`, not smuggled in as a
    /// nonsense time.
    #[must_use]
    pub fn move_seconds(distance: f64, v: f64, a: f64, d: f64) -> f64 {
        let s = distance.abs();
        if s == 0.0 || !(v > 0.0 && a > 0.0 && d > 0.0) {
            return 0.0;
        }
        let ramp = v * v / (2.0 * a) + v * v / (2.0 * d);
        if s >= ramp {
            v / a + v / d + (s - ramp) / v
        } else {
            // Triangular: it never reaches `v`.
            let peak = (2.0 * s * a * d / (a + d)).sqrt();
            peak / a + peak / d
        }
    }

    fn axis_mut(&mut self, n: u8) -> Result<&mut SimAxis, ZmcConsoleError> {
        self.axes.get_mut(&n).ok_or_else(|| ZmcConsoleError::LinkFailed {
            detail: format!("axis {n} does not exist on a ZMC304X-1"),
        })
    }

    fn log(&mut self, sent: String, reply: String, motive: bool) {
        let at_ns = self.now_ns;
        self.transcript.push(Transcript { sent, reply, at_ns, motive });
    }

    /// Start a move to `target` units on the `BASE` axis, honouring the soft limits.
    fn start_move(&mut self, target: f64) -> Result<String, ZmcConsoleError> {
        let base = self.base;
        let now = self.now_ns;
        let axis = self.axis_mut(base)?;
        if target > axis.fs_limit || target < axis.rs_limit {
            let (fs, rs) = (axis.fs_limit, axis.rs_limit);
            self.limit_refusals += 1;
            return Err(ZmcConsoleError::Refused {
                sent: format!("MOVEABS({target}) on axis {base}"),
                reason: if target > fs {
                    "target is beyond FS_LIMIT"
                } else {
                    let _ = rs;
                    "target is beyond RS_LIMIT"
                },
            });
        }
        let seconds = Self::move_seconds(target - axis.dpos, axis.speed, axis.accel, axis.decel);
        axis.dpos = target;
        let start = axis.busy_until_ns.max(now);
        // Saturating, so a pathological profile cannot wrap the virtual clock.
        let ns = (seconds * 1e9) as u64;
        axis.busy_until_ns = start.saturating_add(ns);
        Ok(String::new())
    }
}

impl ZmcConsole for SimulatedZmc {
    fn execute(&mut self, command: &ZmcCommand) -> Result<String, ZmcConsoleError> {
        let sent = command.render();
        if self.link_down {
            return Err(ZmcConsoleError::LinkFailed { detail: "simulated link down".into() });
        }
        let motive = command.is_motive();
        let outcome = match command {
            ZmcCommand::Query { param, axis } => {
                let n = axis.index();
                // Reading IDLE is where virtual time advances: the sim answers "idle" and
                // charges the caller the move's duration. A real backend blocks instead,
                // in `settle`.
                if matches!(param, AxisParam::Idle) {
                    let until = self.axis_mut(n)?.busy_until_ns;
                    self.now_ns = self.now_ns.max(until);
                    Ok("-1".to_string())
                } else {
                    let a = self.axis_mut(n)?;
                    let v = match param {
                        AxisParam::Atype => a.atype,
                        AxisParam::Units => a.units,
                        // No encoder is wired, so MPOS can only honestly mirror DPOS here;
                        // on the real machine the PS100 returns OZ± only and the Delta's
                        // OA/OB/OZ are not landed. See zmc/mod.rs.
                        AxisParam::Dpos | AxisParam::Mpos => a.dpos,
                        AxisParam::AxisStatus => a.status,
                        AxisParam::AxisEnable => a.enabled,
                        AxisParam::Speed => a.speed,
                        AxisParam::Accel => a.accel,
                        AxisParam::Decel => a.decel,
                        AxisParam::FsLimit => a.fs_limit,
                        AxisParam::RsLimit => a.rs_limit,
                        AxisParam::Creep => a.creep,
                        AxisParam::DatumIn => a.datum_in,
                        AxisParam::FwdIn => a.fwd_in,
                        AxisParam::RevIn => a.rev_in,
                        AxisParam::Idle => 0.0,
                    };
                    Ok(format!("{v}"))
                }
            }
            ZmcCommand::Set { param, axis, value } => {
                let a = self.axis_mut(axis.index())?;
                match param {
                    AxisParam::Atype => a.atype = *value,
                    AxisParam::Units => a.units = *value,
                    AxisParam::Speed => a.speed = *value,
                    AxisParam::Accel => a.accel = *value,
                    AxisParam::Decel => a.decel = *value,
                    AxisParam::FsLimit => a.fs_limit = *value,
                    AxisParam::RsLimit => a.rs_limit = *value,
                    AxisParam::Creep => a.creep = *value,
                    AxisParam::DatumIn => a.datum_in = *value,
                    AxisParam::FwdIn => a.fwd_in = *value,
                    AxisParam::RevIn => a.rev_in = *value,
                    AxisParam::Dpos
                    | AxisParam::Mpos
                    | AxisParam::AxisStatus
                    | AxisParam::AxisEnable
                    | AxisParam::Idle => {
                        return Err(ZmcConsoleError::Refused {
                            sent,
                            reason: "the controller's own state is not writable",
                        })
                    }
                }
                Ok(String::new())
            }
            ZmcCommand::Base { axis } => {
                self.base = axis.index();
                Ok(String::new())
            }
            ZmcCommand::MoveAbs { units } => self.start_move(*units),
            ZmcCommand::MoveRel { units } => {
                let from = self.axis_mut(self.base)?.dpos;
                self.start_move(from + *units)
            }
            ZmcCommand::Datum { .. } => {
                // Homing lands the axis on zero and takes a time this project has not
                // measured; the sim charges nothing rather than inventing a figure.
                let a = self.axis_mut(self.base)?;
                a.dpos = 0.0;
                a.busy_until_ns = 0;
                Ok(String::new())
            }
            ZmcCommand::Cancel { mode } => {
                // Only the modes that clear the *current* move end it. CANCEL(1) clears
                // the buffer and lets the current move finish, so the axis stays busy —
                // modelling that is the difference between a stop and a near-stop.
                if ends_current_move(*mode) {
                    let now = self.now_ns;
                    self.axis_mut(self.base)?.busy_until_ns = now;
                }
                Ok(String::new())
            }
            ZmcCommand::RapidStop { mode } => {
                if ends_current_move(*mode) {
                    let now = self.now_ns;
                    for a in self.axes.values_mut() {
                        a.busy_until_ns = now;
                    }
                }
                Ok(String::new())
            }
            ZmcCommand::SystemQuery { verb } => Ok(match *verb {
                "VERSION" => "4.4000".to_string(),
                _ => String::new(),
            }),
        };
        match outcome {
            Ok(reply) => {
                self.log(sent, reply.clone(), motive);
                Ok(reply)
            }
            Err(e) => {
                self.log(sent, format!("REFUSED: {e}"), motive);
                Err(e)
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn axis(n: u8) -> ZmcAxis {
        ZmcAxis::new(n).expect("axis in range")
    }

    #[test]
    fn it_starts_in_the_state_the_real_controller_was_read_in() {
        let mut z = SimulatedZmc::new();
        for n in 0..ZmcAxis::COUNT {
            assert_eq!(z.read(AxisParam::Atype, axis(n)).expect("read"), 7.0);
            assert_eq!(z.read(AxisParam::Units, axis(n)).expect("read"), 1.0);
            assert_eq!(z.read(AxisParam::Dpos, axis(n)).expect("read"), 0.0);
            assert_eq!(z.read(AxisParam::AxisEnable, axis(n)).expect("read"), 1.0);
            assert_eq!(z.read(AxisParam::AxisStatus, axis(n)).expect("read"), 0.0);
        }
        assert_eq!(z.execute(&ZmcCommand::SystemQuery { verb: "VERSION" }).expect("v"), "4.4000");
    }

    #[test]
    fn the_default_speed_is_the_slow_one_that_looked_like_no_motion() {
        // 1000 units/s with the factory gear is about 0.6 rpm: the reported symptom.
        let mut z = SimulatedZmc::new();
        assert_eq!(z.read(AxisParam::Speed, axis(0)).expect("read"), 1_000.0);
    }

    #[test]
    fn a_move_costs_its_trapezoidal_time() {
        // 100,000 units at 50,000 units/s with 500,000 units/s² ramps: 2 s of travel plus
        // 0.1 s of ramp each way, less the distance the ramps already covered.
        let t = SimulatedZmc::move_seconds(100_000.0, 50_000.0, 500_000.0, 500_000.0);
        assert!((t - (0.1 + 0.1 + (100_000.0 - 5_000.0) / 50_000.0)).abs() < 1e-9, "t = {t}");
    }

    #[test]
    fn a_short_move_never_reaches_speed_and_is_costed_triangular() {
        let v = 50_000.0;
        let (a, d) = (500_000.0, 500_000.0);
        let full = SimulatedZmc::move_seconds(1.0, v, a, d);
        // A 1-unit move cannot take as long as the ramp time at full speed.
        assert!(full < v / a, "a 1-unit move took {full}s");
        assert!(full > 0.0);
    }

    #[test]
    fn an_unconfigured_axis_is_costed_as_zero_not_as_infinity() {
        assert_eq!(SimulatedZmc::move_seconds(1000.0, 0.0, 0.0, 0.0), 0.0);
    }

    #[test]
    fn a_soft_limit_refuses_the_move_and_the_refusal_is_in_the_transcript() {
        let mut z = SimulatedZmc::new();
        z.write(AxisParam::FsLimit, axis(0), 1_000.0).expect("write");
        z.execute(&ZmcCommand::Base { axis: axis(0) }).expect("base");
        let err = z.execute(&ZmcCommand::MoveAbs { units: 2_000.0 }).expect_err("refused");
        assert!(matches!(err, ZmcConsoleError::Refused { .. }));
        assert_eq!(z.limit_refusals(), 1);
        assert_eq!(z.dpos(axis(0)), Some(0.0), "a refused move must not move DPOS");
        assert!(z.transcript().iter().any(|t| t.reply.starts_with("REFUSED")));
    }

    #[test]
    fn reading_idle_advances_virtual_time_to_the_end_of_the_move() {
        let mut z = SimulatedZmc::new();
        z.write(AxisParam::Speed, axis(0), 10_000.0).expect("write");
        z.write(AxisParam::Accel, axis(0), 1_000_000.0).expect("write");
        z.write(AxisParam::Decel, axis(0), 1_000_000.0).expect("write");
        z.execute(&ZmcCommand::Base { axis: axis(0) }).expect("base");
        z.execute(&ZmcCommand::MoveAbs { units: 10_000.0 }).expect("move");
        assert_eq!(z.elapsed_ns(), 0, "time only advances when the caller waits");
        z.read(AxisParam::Idle, axis(0)).expect("idle");
        assert!(z.elapsed_ns() > 0);
    }

    #[test]
    fn the_controllers_own_state_is_refused_even_through_execute() {
        let mut z = SimulatedZmc::new();
        let err = z
            .execute(&ZmcCommand::Set { param: AxisParam::Dpos, axis: axis(0), value: 5.0 })
            .expect_err("refused");
        assert!(matches!(err, ZmcConsoleError::Refused { .. }));
    }

    #[test]
    fn a_dropped_link_fails_every_later_command() {
        let mut z = SimulatedZmc::new();
        z.drop_link();
        let err = z.read(AxisParam::Dpos, axis(0)).expect_err("link down");
        assert!(matches!(err, ZmcConsoleError::LinkFailed { .. }));
    }

    #[test]
    fn rapid_stop_ends_every_axis_without_a_base() {
        let mut z = SimulatedZmc::new();
        for n in 0..3 {
            z.write(AxisParam::Speed, axis(n), 10_000.0).expect("write");
            z.execute(&ZmcCommand::Base { axis: axis(n) }).expect("base");
            z.execute(&ZmcCommand::MoveAbs { units: 1_000_000.0 }).expect("move");
        }
        z.execute(&ZmcCommand::RapidStop { mode: StopMode::CurrentAndBuffer }).expect("stop");
        for n in 0..3 {
            let before = z.elapsed_ns();
            z.read(AxisParam::Idle, axis(n)).expect("idle");
            assert_eq!(z.elapsed_ns(), before, "axis {n} was still running after RAPIDSTOP");
        }
    }
}
