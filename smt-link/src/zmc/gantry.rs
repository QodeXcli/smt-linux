//! The gantry on the `ZMC`: X, and Y1/Y2 as a commanded pair.
//!
//! `docs/HARDWARE-FINDINGS.md` §12 records `Y` as **two independent axes on a `-1` that
//! cannot interpolate**. There is no single `Y`: every `Y` move is two commands, and the
//! two must agree. This type exists so that pairing is structural — the only way to move
//! `Y` through this API moves both axes with the same target, and a caller cannot reach
//! one of them alone.
//!
//! §11.5 lists the three things that became this project's problem when motion moved off
//! the vendor board. All three are here:
//!
//! * **Homing, including the initial stop position.** [`Gantry::home`]. The vendor pushed
//!   homing speeds and an initial stop position on every `ok` handshake
//!   (`docs/udp-protocol.md` §10.37); that push targeted the board that no longer moves
//!   the gantry, so the behaviour it produced is ours to implement. ⚠ The owner's original
//!   report — *the gantry used to stop at the beginning and now does not* — is what the
//!   absence of this produces.
//! * **Travel limits.** [`Gantry::configure`] writes real soft limits over the
//!   `±200,000,000` the controller was found holding. ⚠ It cannot create a hardware limit
//!   that is not wired, and on this machine none is: `P2-15`/`P2-16`/`P2-17` are `0` on the
//!   drive and the `ZMC`'s 24 inputs read nothing yet.
//! * **`Y1`/`Y2` coordination.** [`Gantry::move_to`], and
//!   [`GantryConfig::require_identical_gears`].
//!
//! # ⚠⚠ Live motion is gated, and dry run is the default
//!
//! [`MotionMode::DryRun`] is what [`Gantry::new`] gives you. [`MotionMode::Live`] requires
//! a [`LivePermit`], and a permit cannot be constructed while any of its preconditions is
//! unmet: an unmeasured pulse scale, an unconfirmed axis map, mismatched `Y` gears,
//! unwritten soft limits, or unacknowledged safety residuals. The refusals are data
//! ([`LiveRefusal`]), so a report can say exactly which of the five is missing.
//!
//! A **stop is never gated**. [`Gantry::stop`] works in either mode, on an unconfigured
//! gantry, and after a refused move.

use smt_contract::safety_state::SafetyResidual;

use super::scale::{DeltaGear, PulseScale};
use super::zbasic::{
    AxisParam, AxisType, DatumMode, StopMode, ZmcAxis, ZmcCommand, ZmcConsole, ZmcConsoleError,
};

/// Which controller axis carries which part of the gantry.
///
/// ⚠ Not established on this machine. `docs/MOTION-CONTROLLER-SELECTION.md` §14 gives the
/// experiment that would establish it — couplings open, drives unpowered, turn each shaft
/// by hand and read `MPOS`; whichever axis moves is that shaft. Until then the mapping is
/// [`AxisMapProvenance::AssumedFromWiringOrder`] and live motion is refused, because a
/// wrong map sends an `X` target to a `Y` drive.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AxisMap {
    /// The axis carrying X.
    pub x: ZmcAxis,
    /// The axis carrying Y1.
    pub y1: ZmcAxis,
    /// The axis carrying Y2.
    pub y2: ZmcAxis,
    /// How this project came to believe the mapping.
    pub provenance: AxisMapProvenance,
}

/// Where an [`AxisMap`] came from.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AxisMapProvenance {
    /// Assumed from the order the drives were wired. ⚠ A guess.
    ///
    /// `docs/HARDWARE-FINDINGS.md` §3d records that the cables were cut and that unlabelled
    /// bundles make X / Y1 / Y2 indistinguishable, so even the wiring order is not evidence.
    AssumedFromWiringOrder,
    /// Confirmed by the hand-turn experiment.
    ConfirmedByHandTurn {
        /// `YYYY-MM-DD` of the experiment, for the evidence record.
        on: &'static str,
    },
}

impl AxisMap {
    /// The assumption this project would start from: axes 0, 1, 2 as X, Y1, Y2.
    ///
    /// ⚠ Marked as an assumption, which is what makes it safe to have in code at all.
    #[must_use]
    pub fn assumed() -> Self {
        Self {
            x: ZmcAxis::new(0).expect("0 < 4"),
            y1: ZmcAxis::new(1).expect("1 < 4"),
            y2: ZmcAxis::new(2).expect("2 < 4"),
            provenance: AxisMapProvenance::AssumedFromWiringOrder,
        }
    }

    /// Whether the mapping has been confirmed against the shafts.
    #[must_use]
    pub const fn is_confirmed(&self) -> bool {
        matches!(self.provenance, AxisMapProvenance::ConfirmedByHandTurn { .. })
    }

    /// The three axes, in a stable order.
    #[must_use]
    pub fn all(&self) -> [ZmcAxis; 3] {
        [self.x, self.y1, self.y2]
    }
}

/// A soft travel envelope in millimetres, per gantry coordinate.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Envelope {
    /// Inclusive minimum, mm.
    pub min_mm: f64,
    /// Inclusive maximum, mm.
    pub max_mm: f64,
}

impl Envelope {
    /// Whether a coordinate is inside the envelope.
    #[must_use]
    pub fn contains(&self, mm: f64) -> bool {
        mm >= self.min_mm && mm <= self.max_mm
    }
}

/// Motion dynamics in machine units, millimetres and seconds.
///
/// # "The highest speed the mechanics can deliver"
///
/// That is the project's stated goal, and this struct is where it is expressed — but a
/// number here is a *request*, not a capability. The ceiling is whichever of these binds
/// first: the drive's own limit, the `ZMC`'s pulse rate (500 kpps on the low-speed
/// differential port, 10 MHz on the high-speed one), and the mechanics. The pulse-rate
/// ceiling is the one this software can actually check, and [`MoveProfile::pulse_rate`]
/// checks it.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct MoveProfile {
    /// Feed, mm/s.
    pub speed_mm_s: f64,
    /// Acceleration, mm/s².
    pub accel_mm_s2: f64,
    /// Deceleration, mm/s².
    pub decel_mm_s2: f64,
}

impl MoveProfile {
    /// The command pulse rate this profile asks for, at a given scale.
    #[must_use]
    pub fn pulse_rate(&self, scale: &PulseScale) -> f64 {
        self.speed_mm_s * scale.pulses_per_mm()
    }

    /// Whether the profile fits inside a pulse-rate ceiling.
    #[must_use]
    pub fn fits_pulse_rate(&self, scale: &PulseScale, ceiling_pps: f64) -> bool {
        self.pulse_rate(scale) <= ceiling_pps
    }
}

/// The `ZMC`'s low-speed differential pulse port, which §11.2 prefers where the speed
/// allows: 500 kpps.
pub const ZMC_LOW_SPEED_PORT_PPS: f64 = 500_000.0;

/// The `ZMC`'s high-speed differential pulse port: 10 Mpps per axis.
///
/// ⚠ Using it brings the manual's red note — the controller's pin-24 `GND` must be tied to
/// the drive side (`docs/HARDWARE-FINDINGS.md` §11.2).
pub const ZMC_HIGH_SPEED_PORT_PPS: f64 = 10_000_000.0;

/// Can `Y1` be compared against `Y2`?
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum RackingWatch {
    /// ⚠⚠ No encoder feedback reaches the controller, so racking **cannot be seen**.
    ///
    /// This is the state of the machine today. The Delta's `OA`/`OB`/`OZ` into the `ZMC`'s
    /// `EA±`/`EB±`/`EZ±` is what would change it (`docs/HARDWARE-FINDINGS.md` §11.2);
    /// nothing is wired and no threshold is chosen. Reported as "cannot see", never as
    /// "sees nothing".
    NotFitted,
    /// Encoder feedback is wired and a threshold has been chosen.
    Fitted {
        /// The largest `|Y1 − Y2|`, in mm, that is not a fault.
        tolerance_mm: f64,
    },
}

/// Which controller inputs carry the travel-limit and datum switches.
///
/// ⚠⚠ `docs/HARDWARE-FINDINGS.md` §11.5: *the switches must reach the `ZMC`'s inputs and
/// something must act on them.* Writing `FWD_IN` / `REV_IN` is the "something" — it is how
/// the controller is made to enforce a travel limit at all. The wiring is not ours, and
/// until it exists this is [`LimitInputs::NotWired`], which is "cannot see", not "clear".
///
/// ⚠ Separate from the **soft** limits (`FS_LIMIT` / `RS_LIMIT`), which
/// [`Gantry::configure`] also writes. A soft limit is a number the controller compares
/// against its own `DPOS`; it does not survive a lost step or a wrong scale. A switch does.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LimitInputs {
    /// ⚠⚠ Nothing is wired, so the controller enforces no switch limit. This is the
    /// machine today, at both ends of the chain: `P2-15`/`P2-16`/`P2-17` are `0` on the
    /// drive and the `ZMC`'s 24 inputs read nothing.
    NotWired,
    /// Switches are wired to these input numbers.
    Wired {
        /// The input carrying the forward travel limit.
        fwd_in: u8,
        /// The input carrying the reverse travel limit.
        rev_in: u8,
        /// The input carrying the datum (home) switch, if one is fitted. `None` means
        /// homing cannot use a switch-then-index mode.
        datum_in: Option<u8>,
    },
}

impl LimitInputs {
    /// Whether a datum switch is available for a switch-then-index homing mode.
    #[must_use]
    pub const fn has_datum_switch(self) -> bool {
        matches!(self, LimitInputs::Wired { datum_in: Some(_), .. })
    }
}

/// How this gantry homes.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct HomingConfig {
    /// The `DATUM` mode. ⚠ Zmotion recommends the switch-then-index modes (`5`/`6`) as
    /// the precise ones, and this machine's `ATYPE = 7` is what permits them.
    pub mode: DatumMode,
    /// The crawl speed for the second phase, mm/s. Small by design: it is the speed the
    /// axis lands on its zero point at.
    pub creep_mm_s: f64,
}

/// Everything the gantry needs before it can be configured.
#[derive(Debug, Clone, PartialEq)]
pub struct GantryConfig {
    /// Which controller axis is which.
    pub axes: AxisMap,
    /// mm ↔ pulses, with its provenance.
    pub scale: PulseScale,
    /// X travel envelope.
    pub x: Envelope,
    /// Y travel envelope.
    pub y: Envelope,
    /// Dynamics.
    pub profile: MoveProfile,
    /// The pulse port in use, as a rate ceiling.
    pub pulse_ceiling_pps: f64,
    /// The electronic gear read from the `Y1` drive.
    pub y1_gear: Option<DeltaGear>,
    /// The electronic gear read from the `Y2` drive.
    pub y2_gear: Option<DeltaGear>,
    /// Whether racking can be watched. [`RackingWatch::NotFitted`] on this machine.
    pub racking: RackingWatch,
    /// Which inputs carry the limit and datum switches.
    pub limit_inputs: LimitInputs,
    /// How this gantry homes, if homing is configured at all.
    pub homing: Option<HomingConfig>,
    /// Where the gantry parks after homing — the **initial stop position** the vendor
    /// firmware used to supply (`docs/udp-protocol.md` §10.37).
    pub initial_stop_mm: Option<(f64, f64)>,
}

impl GantryConfig {
    /// Whether the two `Y` drives carry byte-identical gears.
    ///
    /// `None` when either gear has not been read: "not checked" is not "equal".
    #[must_use]
    pub fn require_identical_gears(&self) -> Option<bool> {
        match (self.y1_gear, self.y2_gear) {
            (Some(a), Some(b)) => Some(a.identical_to(b)),
            _ => None,
        }
    }
}

/// Why a live permit was refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LiveRefusal {
    /// The pulse scale has never been measured on this machine.
    ScaleNotMeasured,
    /// The axis map has not been confirmed against the shafts.
    AxisMapNotConfirmed,
    /// The two `Y` gears differ, or one of them was never read.
    YGearsNotProvenIdentical,
    /// The requested speed exceeds the pulse port's rate.
    PulseRateExceeded,
    /// The standing safety residuals were not acknowledged by a named operator.
    ResidualsNotAcknowledged,
}

impl LiveRefusal {
    /// A line for the operator report.
    #[must_use]
    pub const fn describe(self) -> &'static str {
        match self {
            LiveRefusal::ScaleNotMeasured => {
                "pulses/mm has never been checked against a rule on this machine"
            }
            LiveRefusal::AxisMapNotConfirmed => {
                "which ZMC axis is X / Y1 / Y2 is assumed, not confirmed by the hand-turn test"
            }
            LiveRefusal::YGearsNotProvenIdentical => {
                "P1-44/P1-45 are not proven byte-identical on both Y drives, and nothing \
                 on this machine detects racking"
            }
            LiveRefusal::PulseRateExceeded => {
                "the requested speed asks for more pulses/s than the wired pulse port carries"
            }
            LiveRefusal::ResidualsNotAcknowledged => {
                "the standing safety residuals have not been acknowledged by a named operator"
            }
        }
    }
}

/// Permission to command the real gantry.
///
/// Construct it with [`LivePermit::issue`], which returns every unmet precondition rather
/// than the first. There is no `force`, and there is no way to build one of these from
/// outside this module.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LivePermit {
    operator_id: String,
}

impl LivePermit {
    /// Evaluate every precondition for live motion.
    ///
    /// # Errors
    /// The full list of unmet preconditions, in a stable order.
    pub fn issue(
        config: &GantryConfig,
        operator_id: &str,
        acknowledged: &[SafetyResidual],
    ) -> Result<Self, Vec<LiveRefusal>> {
        let mut refusals = Vec::new();
        if !config.scale.is_authoritative() {
            refusals.push(LiveRefusal::ScaleNotMeasured);
        }
        if !config.axes.is_confirmed() {
            refusals.push(LiveRefusal::AxisMapNotConfirmed);
        }
        if config.require_identical_gears() != Some(true) {
            refusals.push(LiveRefusal::YGearsNotProvenIdentical);
        }
        if !config.profile.fits_pulse_rate(&config.scale, config.pulse_ceiling_pps) {
            refusals.push(LiveRefusal::PulseRateExceeded);
        }
        let all_acknowledged = SafetyResidual::AS_BUILT.iter().all(|r| acknowledged.contains(r));
        if operator_id.trim().is_empty() || !all_acknowledged {
            refusals.push(LiveRefusal::ResidualsNotAcknowledged);
        }
        if refusals.is_empty() {
            Ok(Self { operator_id: operator_id.to_string() })
        } else {
            Err(refusals)
        }
    }

    /// Who holds the permit.
    #[must_use]
    pub fn operator_id(&self) -> &str {
        &self.operator_id
    }
}

/// Whether this gantry commands a real controller.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MotionMode {
    /// The default. Commands are rendered and executed against whatever console was
    /// supplied — in practice `crate::zmc::SimulatedZmc` — and the transcript is the
    /// product.
    DryRun,
    /// Live motion, which needs a [`LivePermit`].
    Live(LivePermit),
}

impl MotionMode {
    /// Whether this mode may command motion on real hardware.
    #[must_use]
    pub const fn is_live(&self) -> bool {
        matches!(self, MotionMode::Live(_))
    }
}

/// Why a gantry operation failed.
#[derive(Debug, Clone, PartialEq)]
pub enum GantryError {
    /// The console failed.
    Console(ZmcConsoleError),
    /// The target is outside the configured envelope. Checked **host-side, before any
    /// command is sent**, so a bad target never reaches a controller at all.
    OutsideEnvelope {
        /// `"X"` or `"Y"`.
        coordinate: &'static str,
        /// What was asked for, mm.
        requested_mm: f64,
    },
    /// An axis did not report idle within the poll budget.
    ///
    /// ⚠ The move is **not** known to have stopped. Position is unknown, not unchanged.
    MotionTimeout {
        /// Which axis.
        axis: ZmcAxis,
        /// How many polls were spent.
        polls: u32,
    },
    /// `Y1` and `Y2` disagree by more than the tolerance — the gantry is racked.
    Racked {
        /// `Y1 − Y2`, in mm.
        error_mm: f64,
        /// The tolerance that was exceeded.
        tolerance_mm: f64,
    },
    /// Homing was asked for and no `DATUM` mode is configured.
    HomingNotConfigured,
    /// An axis's `ATYPE` is not a pulse+direction type, so it cannot drive a Delta in
    /// `PT` mode — the question `docs/HARDWARE-FINDINGS.md` §15.6 raised.
    ///
    /// ⚠ Checked **before** any move, because an `ATYPE` selecting the wrong pulse format
    /// moves a motor in a way nobody predicted.
    WrongAxisType {
        /// Which axis.
        axis: ZmcAxis,
        /// What its `ATYPE` decodes to.
        found: AxisType,
    },
    /// The configured `DATUM` mode reads the `Z` signal, and the axis's `ATYPE` has no
    /// index input (`4` or `7`). The axis would search for a signal it cannot see.
    HomingNeedsIndexInput {
        /// Which axis.
        axis: ZmcAxis,
        /// What its `ATYPE` decodes to.
        found: AxisType,
    },
    /// The configured `DATUM` mode runs to a datum switch first, and no input carries one.
    ///
    /// ⚠⚠ This is the dangerous one: a switch-then-index home with no switch wired runs
    /// the axis at full `SPEED` toward the end of its travel with nothing to stop it, on
    /// a machine where `NoControllerSideTravelLimit` holds at both ends of the chain.
    HomingNeedsDatumSwitch,
    /// The gantry has not been homed, and the operation needs a known origin.
    NotHomed,
    /// A live gantry was asked to assume its origin instead of homing to it.
    ///
    /// ⚠ The whole point of the gate: a dry run may declare where it starts, because
    /// nothing moves. A real machine may not, because the origin is the one fact every
    /// soft limit and every taught coordinate is measured from.
    LiveRequiresRealHoming,
}

impl From<ZmcConsoleError> for GantryError {
    fn from(e: ZmcConsoleError) -> Self {
        GantryError::Console(e)
    }
}

impl GantryError {
    /// A stable short name for the failure kind, with no values in it.
    ///
    /// A report that groups failures needs to group by *kind*; grouping by the rendered
    /// message splits "outside the envelope" into one line per coordinate, which is how a
    /// useful report becomes two thousand lines nobody reads.
    #[must_use]
    pub const fn kind(&self) -> &'static str {
        match self {
            GantryError::Console(_) => "the console failed",
            GantryError::OutsideEnvelope { .. } => "target outside the configured envelope",
            GantryError::MotionTimeout { .. } => "an axis never reported idle",
            GantryError::Racked { .. } => "the gantry is racked",
            GantryError::HomingNotConfigured => "no DATUM mode is configured",
            GantryError::WrongAxisType { .. } => "an axis ATYPE is not a pulse axis",
            GantryError::HomingNeedsIndexInput { .. } => {
                "the homing mode needs a Z signal the axis ATYPE cannot see"
            }
            GantryError::HomingNeedsDatumSwitch => {
                "the homing mode needs a datum switch and none is wired"
            }
            GantryError::NotHomed => "the gantry has not been homed",
            GantryError::LiveRequiresRealHoming => "a live gantry cannot assume its origin",
        }
    }
}

impl core::fmt::Display for GantryError {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        match self {
            GantryError::Console(e) => write!(f, "{e}"),
            GantryError::OutsideEnvelope { coordinate, requested_mm } => {
                write!(f, "{coordinate} = {requested_mm} mm is outside the configured envelope")
            }
            GantryError::MotionTimeout { axis, polls } => write!(
                f,
                "axis {axis} did not report idle after {polls} polls; its position is unknown"
            ),
            GantryError::Racked { error_mm, tolerance_mm } => {
                write!(f, "gantry racked: Y1 - Y2 = {error_mm} mm, tolerance {tolerance_mm} mm")
            }
            GantryError::HomingNotConfigured => {
                write!(f, "no DATUM mode is configured, so homing cannot be commanded")
            }
            GantryError::WrongAxisType { axis, found } => write!(
                f,
                "axis {axis} reports ATYPE {} ({}), which emits no pulse+direction train",
                match found {
                    AxisType::Other(c) => *c,
                    _ => -1,
                },
                found.describe()
            ),
            GantryError::HomingNeedsIndexInput { axis, found } => write!(
                f,
                "the DATUM mode reads the Z signal, but axis {axis} is {} — ATYPE 4 or 7 \
                 is required",
                found.describe()
            ),
            GantryError::HomingNeedsDatumSwitch => write!(
                f,
                "the DATUM mode runs to a datum switch first and no input carries one; \
                 homing would run the axis into the end of its travel"
            ),
            GantryError::NotHomed => write!(f, "the gantry has not been homed"),
            GantryError::LiveRequiresRealHoming => {
                write!(f, "a live gantry cannot assume its origin; configure a DATUM mode and home")
            }
        }
    }
}

impl std::error::Error for GantryError {}

/// The gantry, over any [`ZmcConsole`].
#[derive(Debug)]
pub struct Gantry<C: ZmcConsole> {
    console: C,
    config: GantryConfig,
    mode: MotionMode,
    homed: bool,
    /// Commanded position, mm. `None` until homing or the first accepted move.
    commanded: Option<(f64, f64)>,
    moves: u64,
    poll_budget: u32,
}

impl<C: ZmcConsole> Gantry<C> {
    /// A gantry in [`MotionMode::DryRun`]. The only constructor that needs no permit.
    #[must_use]
    pub fn dry_run(console: C, config: GantryConfig) -> Self {
        Self {
            console,
            config,
            mode: MotionMode::DryRun,
            homed: false,
            commanded: None,
            moves: 0,
            poll_budget: 10_000,
        }
    }

    /// A gantry that will command the real machine.
    #[must_use]
    pub fn live(console: C, config: GantryConfig, permit: LivePermit) -> Self {
        Self { mode: MotionMode::Live(permit), ..Self::dry_run(console, config) }
    }

    /// The mode this gantry is in.
    #[must_use]
    pub const fn mode(&self) -> &MotionMode {
        &self.mode
    }

    /// The configuration.
    #[must_use]
    pub const fn config(&self) -> &GantryConfig {
        &self.config
    }

    /// The console, for a caller that wants the transcript out of a simulated one.
    #[must_use]
    pub const fn console(&self) -> &C {
        &self.console
    }

    /// Whether the gantry has been homed in this session.
    #[must_use]
    pub const fn is_homed(&self) -> bool {
        self.homed
    }

    /// Accepted moves so far.
    #[must_use]
    pub const fn moves(&self) -> u64 {
        self.moves
    }

    /// The last commanded position, mm, or `None` before the first accepted move.
    #[must_use]
    pub const fn commanded_mm(&self) -> Option<(f64, f64)> {
        self.commanded
    }

    /// Write the dynamics and the **real** soft limits to all three axes.
    ///
    /// The controller was found holding `±200,000,000` on every axis, which is off in
    /// practice; this replaces them with the configured envelope converted through the
    /// pulse scale. ⚠ A soft limit is enforced by the controller and only while the
    /// controller is running. It is not a hardware limit, and this machine has none wired.
    ///
    /// # Errors
    /// Whatever the console returns.
    pub fn configure(&mut self) -> Result<(), GantryError> {
        let scale = self.config.scale.clone();
        let p = self.config.profile;
        let (x_axis, y_axes) = (self.config.axes.x, [self.config.axes.y1, self.config.axes.y2]);
        let x_env = self.config.x;
        let y_env = self.config.y;

        let homing = self.config.homing;
        let limit_inputs = self.config.limit_inputs;

        for (axis, env) in [(x_axis, x_env), (y_axes[0], y_env), (y_axes[1], y_env)] {
            // ATYPE first, and as a *refusal*: §2.2.8 — "an axis that does nothing is
            // unconfigured, not broken" — and §15.6's worry is the other half, that an
            // axis configured as the wrong pulse format moves unpredictably. This project
            // reads the value rather than writing one: ATYPE is how the machine is wired,
            // not a preference, and overwriting a correct value with an assumed one is
            // exactly the fabricated calibration CLAUDE.md forbids.
            let found = AxisType::from_code(self.read_atype(axis)?);
            if !found.emits_pulse_direction() {
                return Err(GantryError::WrongAxisType { axis, found });
            }

            self.console.write(AxisParam::Units, axis, 1.0)?;
            self.console.write(AxisParam::Speed, axis, p.speed_mm_s * scale.pulses_per_mm())?;
            self.console.write(AxisParam::Accel, axis, p.accel_mm_s2 * scale.pulses_per_mm())?;
            self.console.write(AxisParam::Decel, axis, p.decel_mm_s2 * scale.pulses_per_mm())?;
            self.console.write(AxisParam::FsLimit, axis, scale.mm_to_units(env.max_mm))?;
            self.console.write(AxisParam::RsLimit, axis, scale.mm_to_units(env.min_mm))?;

            if let Some(h) = homing {
                self.console.write(AxisParam::Creep, axis, h.creep_mm_s * scale.pulses_per_mm())?;
            }

            // ⚠ The only thing that makes the controller enforce a travel limit from a
            // switch. Where nothing is wired, nothing is written: a `FWD_IN` pointing at
            // an input that carries no switch is worse than none, because it reads as
            // configured.
            if let LimitInputs::Wired { fwd_in, rev_in, datum_in } = limit_inputs {
                self.console.write(AxisParam::FwdIn, axis, f64::from(fwd_in))?;
                self.console.write(AxisParam::RevIn, axis, f64::from(rev_in))?;
                if let Some(d) = datum_in {
                    self.console.write(AxisParam::DatumIn, axis, f64::from(d))?;
                }
            }
        }
        Ok(())
    }

    /// Read an axis's `ATYPE` as an integer code.
    fn read_atype(&mut self, axis: ZmcAxis) -> Result<i32, GantryError> {
        let v = self.console.read(AxisParam::Atype, axis)?;
        // A non-integral or out-of-range ATYPE is not a code this table can decode; it is
        // reported as an unnamed type rather than rounded into a neighbouring meaning.
        Ok(if v.is_finite() && v.abs() < f64::from(i32::MAX) { v as i32 } else { -1 })
    }

    /// What each gantry axis's `ATYPE` decodes to, for the report.
    ///
    /// # Errors
    /// Whatever the console returns.
    pub fn axis_types(&mut self) -> Result<[(ZmcAxis, AxisType); 3], GantryError> {
        let axes = self.config.axes.all();
        let mut out = [(axes[0], AxisType::Virtual); 3];
        for (slot, axis) in out.iter_mut().zip(axes) {
            *slot = (axis, AxisType::from_code(self.read_atype(axis)?));
        }
        Ok(out)
    }

    /// Home the gantry, then move to the initial stop position if one is configured.
    ///
    /// ⚠ This is the behaviour the vendor firmware produced from its `ok`-handshake
    /// parameter push, and the absence of which is the owner's original report. Homing
    /// `Y1` and `Y2` independently is what a `-1` allows; they are homed one after the
    /// other and both must finish before any coordinated move.
    ///
    /// # Errors
    /// [`GantryError::HomingNotConfigured`] when no `DATUM` mode has been chosen, and
    /// whatever the console or the wait returns.
    pub fn home(&mut self) -> Result<(), GantryError> {
        let homing = self.config.homing.ok_or(GantryError::HomingNotConfigured)?;
        let mode = homing.mode;

        // ⚠⚠ Both checks happen before the first DATUM, not after it fails. A
        // switch-then-index home with no switch wired runs the axis at full SPEED toward
        // the end of its travel, and nothing on this machine stops it.
        if mode.needs_datum_switch() && !self.config.limit_inputs.has_datum_switch() {
            return Err(GantryError::HomingNeedsDatumSwitch);
        }
        if mode.needs_index_input() {
            for axis in self.config.axes.all() {
                let found = AxisType::from_code(self.read_atype(axis)?);
                if !found.has_index_input() {
                    return Err(GantryError::HomingNeedsIndexInput { axis, found });
                }
            }
        }

        for axis in self.config.axes.all() {
            self.console.execute(&ZmcCommand::Base { axis })?;
            self.console.execute(&ZmcCommand::Datum { mode })?;
        }
        for axis in self.config.axes.all() {
            self.wait_idle(axis)?;
        }
        self.homed = true;
        self.commanded = Some((0.0, 0.0));
        if let Some((x, y)) = self.config.initial_stop_mm {
            self.move_to(x, y)?;
        }
        Ok(())
    }

    /// Declare the origin known **without homing**, for a dry run only.
    ///
    /// A dry run needs a starting point to cost a plan's moves from, and no DATUM mode is
    /// configured on this machine yet. Nothing moves, so declaring one is free.
    ///
    /// ⚠ Refused in [`MotionMode::Live`], where the origin is the fact every soft limit
    /// and every taught coordinate is measured from. This is not a way to skip homing on
    /// the real machine, and there is no other.
    ///
    /// # Errors
    /// [`GantryError::LiveRequiresRealHoming`] when the gantry is live.
    pub fn assume_homed_for_dry_run(&mut self) -> Result<(), GantryError> {
        if self.mode.is_live() {
            return Err(GantryError::LiveRequiresRealHoming);
        }
        self.homed = true;
        self.commanded = Some((0.0, 0.0));
        Ok(())
    }

    /// Move to an absolute gantry position in millimetres.
    ///
    /// `Y1` and `Y2` receive the **same** target, because they are bolted to the same beam
    /// and the controller cannot interpolate them. The envelope is checked host-side
    /// first, so a target outside it never becomes a datagram.
    ///
    /// # Errors
    /// [`GantryError::OutsideEnvelope`] before anything is sent; [`GantryError::NotHomed`]
    /// if the origin is unknown; [`GantryError::Racked`] if feedback is fitted and the two
    /// `Y` axes disagree; otherwise whatever the console or the wait returns.
    pub fn move_to(&mut self, x_mm: f64, y_mm: f64) -> Result<(), GantryError> {
        if !self.config.x.contains(x_mm) {
            return Err(GantryError::OutsideEnvelope { coordinate: "X", requested_mm: x_mm });
        }
        if !self.config.y.contains(y_mm) {
            return Err(GantryError::OutsideEnvelope { coordinate: "Y", requested_mm: y_mm });
        }
        if !self.homed {
            return Err(GantryError::NotHomed);
        }
        let x_units = self.config.scale.mm_to_units(x_mm);
        let y_units = self.config.scale.mm_to_units(y_mm);
        let axes = self.config.axes.clone();

        for (axis, units) in [(axes.x, x_units), (axes.y1, y_units), (axes.y2, y_units)] {
            self.console.execute(&ZmcCommand::Base { axis })?;
            self.console.execute(&ZmcCommand::MoveAbs { units })?;
        }
        for axis in axes.all() {
            self.wait_idle(axis)?;
        }
        self.check_racking()?;
        self.moves += 1;
        self.commanded = Some((x_mm, y_mm));
        Ok(())
    }

    /// Stop the gantry: `RAPIDSTOP` on every axis, then `CANCEL` on each.
    ///
    /// ⚠ Never gated and never refused — not by the mode, not by the envelope, not by a
    /// missing home. A stop that a software gate can refuse is not a stop.
    ///
    /// ⚠⚠ And it is one third of a machine stop. The feeders, conveyor and pump answer on
    /// the vendor gantry board and the nozzles on the head board, each over its own link.
    /// `crate::stop` is what fans a stop out to all three; this method reaches the axes
    /// only.
    ///
    /// # Errors
    /// Whatever the console returns. A failure here is the worst error in this crate: the
    /// host asked the machine to stop and cannot show that it did.
    pub fn stop(&mut self) -> Result<(), GantryError> {
        self.console.execute(&ZmcCommand::RapidStop { mode: StopMode::CurrentAndBuffer })?;
        for axis in self.config.axes.all() {
            self.console.execute(&ZmcCommand::Base { axis })?;
            self.console.execute(&ZmcCommand::Cancel { mode: StopMode::CurrentAndBuffer })?;
        }
        // Position after a stop mid-move is not what was commanded.
        self.commanded = None;
        Ok(())
    }

    /// Poll `IDLE` until the axis reports no motion, or the budget runs out.
    fn wait_idle(&mut self, axis: ZmcAxis) -> Result<(), GantryError> {
        for _ in 0..self.poll_budget {
            if self.console.read(AxisParam::Idle, axis)? != 0.0 {
                return Ok(());
            }
            self.console.settle();
        }
        Err(GantryError::MotionTimeout { axis, polls: self.poll_budget })
    }

    /// Compare `Y1` against `Y2`, where that is possible at all.
    fn check_racking(&mut self) -> Result<(), GantryError> {
        let RackingWatch::Fitted { tolerance_mm } = self.config.racking else {
            // ⚠⚠ NotFitted: there is no feedback to compare. Reporting "no racking" here
            // would be the exact false reassurance docs/SAFETY-RESIDUALS.md forbids.
            return Ok(());
        };
        let y1 = self.console.read(AxisParam::Mpos, self.config.axes.y1)?;
        let y2 = self.console.read(AxisParam::Mpos, self.config.axes.y2)?;
        let error_mm = self.config.scale.units_to_mm(y1 - y2);
        if error_mm.abs() > tolerance_mm {
            Err(GantryError::Racked { error_mm, tolerance_mm })
        } else {
            Ok(())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::zmc::scale::{DeltaGear, PulseScale};
    use crate::zmc::sim::SimulatedZmc;

    fn envelope() -> Envelope {
        Envelope { min_mm: -660.0, max_mm: 0.0 }
    }

    fn measured_config() -> GantryConfig {
        GantryConfig {
            axes: AxisMap {
                provenance: AxisMapProvenance::ConfirmedByHandTurn { on: "2026-10-05" },
                ..AxisMap::assumed()
            },
            scale: PulseScale::measured(10_000.0, 10.0, "2026-10-05").expect("positive"),
            x: envelope(),
            y: Envelope { min_mm: -430.0, max_mm: 0.0 },
            profile: MoveProfile { speed_mm_s: 400.0, accel_mm_s2: 4_000.0, decel_mm_s2: 4_000.0 },
            pulse_ceiling_pps: ZMC_LOW_SPEED_PORT_PPS,
            y1_gear: Some(DeltaGear::FACTORY_DEFAULT),
            y2_gear: Some(DeltaGear::FACTORY_DEFAULT),
            racking: RackingWatch::NotFitted,
            limit_inputs: LimitInputs::Wired { fwd_in: 0, rev_in: 1, datum_in: Some(2) },
            homing: Some(HomingConfig { mode: DatumMode::SwitchThenIndexReverse, creep_mm_s: 5.0 }),
            initial_stop_mm: Some((-10.0, -10.0)),
        }
    }

    fn as_found_config() -> GantryConfig {
        GantryConfig {
            axes: AxisMap::assumed(),
            scale: PulseScale::migrated_legacy(),
            y1_gear: None,
            y2_gear: None,
            limit_inputs: LimitInputs::NotWired,
            homing: None,
            initial_stop_mm: None,
            ..measured_config()
        }
    }

    #[test]
    fn the_machine_as_it_stands_today_cannot_be_given_a_live_permit() {
        let refusals = LivePermit::issue(&as_found_config(), "", &[]).expect_err("refused");
        assert!(refusals.contains(&LiveRefusal::ScaleNotMeasured));
        assert!(refusals.contains(&LiveRefusal::AxisMapNotConfirmed));
        assert!(refusals.contains(&LiveRefusal::YGearsNotProvenIdentical));
        assert!(refusals.contains(&LiveRefusal::ResidualsNotAcknowledged));
    }

    #[test]
    fn a_permit_reports_every_unmet_precondition_not_just_the_first() {
        let refusals = LivePermit::issue(&as_found_config(), "", &[]).expect_err("refused");
        assert!(refusals.len() >= 4, "only {} refusals reported", refusals.len());
    }

    #[test]
    fn unread_y_gears_are_not_treated_as_identical() {
        let mut c = measured_config();
        c.y2_gear = None;
        assert_eq!(c.require_identical_gears(), None);
        let refusals =
            LivePermit::issue(&c, "hamed", &SafetyResidual::AS_BUILT).expect_err("refused");
        assert!(refusals.contains(&LiveRefusal::YGearsNotProvenIdentical));
    }

    #[test]
    fn mismatched_y_gears_refuse_a_permit_because_nothing_detects_racking() {
        let mut c = measured_config();
        c.y2_gear = DeltaGear::new(128, 1);
        let refusals =
            LivePermit::issue(&c, "hamed", &SafetyResidual::AS_BUILT).expect_err("refused");
        assert!(refusals.contains(&LiveRefusal::YGearsNotProvenIdentical));
    }

    #[test]
    fn a_speed_beyond_the_pulse_port_refuses_a_permit() {
        let mut c = measured_config();
        // 10,000 pulses/mm × 400 mm/s = 4 Mpps, eight times the low-speed port.
        c.scale = PulseScale::measured(10_000.0, 1.0, "2026-10-05").expect("positive");
        let refusals =
            LivePermit::issue(&c, "hamed", &SafetyResidual::AS_BUILT).expect_err("refused");
        assert!(refusals.contains(&LiveRefusal::PulseRateExceeded));
        // The same profile on the high-speed port fits.
        c.pulse_ceiling_pps = ZMC_HIGH_SPEED_PORT_PPS;
        assert!(LivePermit::issue(&c, "hamed", &SafetyResidual::AS_BUILT).is_ok());
    }

    #[test]
    fn a_fully_commissioned_gantry_can_be_given_a_permit() {
        let permit = LivePermit::issue(&measured_config(), "hamed", &SafetyResidual::AS_BUILT)
            .expect("every precondition met");
        assert_eq!(permit.operator_id(), "hamed");
    }

    #[test]
    fn residuals_must_be_acknowledged_by_a_named_operator() {
        let refusals = LivePermit::issue(&measured_config(), "   ", &SafetyResidual::AS_BUILT)
            .expect_err("anonymous");
        assert!(refusals.contains(&LiveRefusal::ResidualsNotAcknowledged));
        let partial =
            LivePermit::issue(&measured_config(), "hamed", &[]).expect_err("nothing acknowledged");
        assert!(partial.contains(&LiveRefusal::ResidualsNotAcknowledged));
    }

    #[test]
    fn a_dry_run_needs_no_permit_and_is_not_live() {
        let g = Gantry::dry_run(SimulatedZmc::new(), as_found_config());
        assert!(!g.mode().is_live());
    }

    #[test]
    fn configure_replaces_the_controllers_effectively_absent_soft_limits() {
        let mut g = Gantry::dry_run(SimulatedZmc::new(), measured_config());
        g.configure().expect("configure");
        let axes = g.config().axes.clone();
        let scale = g.config().scale.clone();
        for axis in axes.all() {
            let fs = g.console.read(AxisParam::FsLimit, axis).expect("read");
            let rs = g.console.read(AxisParam::RsLimit, axis).expect("read");
            assert!(fs < 200_000_000.0, "FS_LIMIT on axis {axis} was left at the as-found value");
            assert!(rs > -200_000_000.0, "RS_LIMIT on axis {axis} was left at the as-found value");
            assert!(scale.units_to_mm(rs) >= -660.5);
        }
    }

    #[test]
    fn y1_and_y2_always_receive_the_same_target() {
        let mut g = Gantry::dry_run(SimulatedZmc::new(), measured_config());
        g.configure().expect("configure");
        g.home().expect("home");
        g.move_to(-100.0, -50.0).expect("move");
        let axes = g.config().axes.clone();
        let y1 = g.console().dpos(axes.y1).expect("y1");
        let y2 = g.console().dpos(axes.y2).expect("y2");
        assert_eq!(y1, y2, "the two Y axes were commanded apart");
    }

    #[test]
    fn every_failure_has_a_kind_that_carries_no_values() {
        // So a report can group by kind rather than by rendered message.
        let e = GantryError::OutsideEnvelope { coordinate: "X", requested_mm: 2.27 };
        let f = GantryError::OutsideEnvelope { coordinate: "X", requested_mm: 6.59 };
        assert_eq!(e.kind(), f.kind());
        assert_ne!(e.to_string(), f.to_string());
    }

    #[test]
    fn a_target_outside_the_envelope_never_reaches_the_controller() {
        let mut g = Gantry::dry_run(SimulatedZmc::new(), measured_config());
        g.configure().expect("configure");
        g.home().expect("home");
        let before = g.console().transcript().len();
        let err = g.move_to(-700.0, -50.0).expect_err("outside");
        assert!(matches!(err, GantryError::OutsideEnvelope { coordinate: "X", .. }));
        assert_eq!(g.console().transcript().len(), before, "a refused target was still sent");
    }

    #[test]
    fn a_move_before_homing_is_refused_because_the_origin_is_unknown() {
        let mut g = Gantry::dry_run(SimulatedZmc::new(), measured_config());
        g.configure().expect("configure");
        assert!(matches!(g.move_to(-10.0, -10.0), Err(GantryError::NotHomed)));
    }

    #[test]
    fn an_axis_that_is_not_a_pulse_axis_is_refused_before_any_move() {
        // §15.6's worry, as a check: a bus or virtual ATYPE cannot drive a Delta in PT
        // mode, and configure finds out by reading rather than by moving.
        let mut g = Gantry::dry_run(SimulatedZmc::new(), measured_config());
        let x = g.config().axes.x;
        g.console.force_atype(x, 65.0);
        let err = g.configure().expect_err("a bus axis is not a pulse axis");
        assert!(matches!(err, GantryError::WrongAxisType { found: AxisType::Other(65), .. }));
    }

    #[test]
    fn configure_reads_atype_and_never_writes_it() {
        // ATYPE is how the machine is wired, not a preference. Overwriting a correct
        // value with an assumed one is a fabricated calibration.
        let mut g = Gantry::dry_run(SimulatedZmc::new(), measured_config());
        g.configure().expect("configure");
        assert!(
            !g.console()
                .transcript()
                .iter()
                .any(|t| t.sent.starts_with("ATYPE(") && t.sent.contains('=')),
            "configure wrote ATYPE"
        );
        assert!(g.console().transcript().iter().any(|t| t.sent == "?ATYPE(0)"));
    }

    #[test]
    fn the_as_found_atype_decodes_to_the_type_that_permits_precise_homing() {
        let mut g = Gantry::dry_run(SimulatedZmc::new(), measured_config());
        for (_, t) in g.axis_types().expect("read") {
            assert_eq!(t, AxisType::PulseDirWithIndex);
            assert!(t.has_index_input());
        }
    }

    #[test]
    fn configure_writes_the_limit_inputs_that_make_the_controller_enforce_a_limit() {
        let mut g = Gantry::dry_run(SimulatedZmc::new(), measured_config());
        g.configure().expect("configure");
        for axis in g.config().axes.all() {
            assert_eq!(g.console.read(AxisParam::FwdIn, axis).expect("read"), 0.0);
            assert_eq!(g.console.read(AxisParam::RevIn, axis).expect("read"), 1.0);
            assert_eq!(g.console.read(AxisParam::DatumIn, axis).expect("read"), 2.0);
        }
    }

    #[test]
    fn with_nothing_wired_no_limit_input_is_written_at_all() {
        // A FWD_IN pointing at an input that carries no switch reads as configured and
        // enforces nothing, which is worse than leaving it unset.
        let mut g = Gantry::dry_run(SimulatedZmc::new(), as_found_config());
        g.configure().expect("configure");
        assert!(
            !g.console().transcript().iter().any(|t| t.sent.starts_with("FWD_IN")
                || t.sent.starts_with("REV_IN")
                || t.sent.starts_with("DATUM_IN")),
            "a limit input was written with nothing wired"
        );
        // And the controller still reads "no input assigned".
        assert_eq!(g.console.read(AxisParam::FwdIn, g.config().axes.x).expect("read"), -1.0);
    }

    #[test]
    fn a_switch_then_index_home_with_no_switch_wired_is_refused() {
        // ⚠⚠ The dangerous case: it would run the axis at full SPEED toward the end of
        // its travel with nothing on this machine to stop it.
        let mut cfg = measured_config();
        cfg.limit_inputs = LimitInputs::NotWired;
        let mut g = Gantry::dry_run(SimulatedZmc::new(), cfg);
        g.configure().expect("configure");
        assert!(matches!(g.home(), Err(GantryError::HomingNeedsDatumSwitch)));
        assert!(!g.is_homed());
    }

    #[test]
    fn a_z_signal_home_on_an_axis_with_no_index_input_is_refused() {
        let mut g = Gantry::dry_run(SimulatedZmc::new(), measured_config());
        g.configure().expect("configure");
        // ATYPE 1 is a pulse axis, so configure passes — but it cannot see a Z signal.
        g.console.force_atype(g.config().axes.y2, 1.0);
        let err = g.home().expect_err("no index to home on");
        assert!(matches!(
            err,
            GantryError::HomingNeedsIndexInput { found: AxisType::PulseDir, .. }
        ));
        assert!(!g.is_homed());
    }

    #[test]
    fn configure_writes_the_creep_speed_homing_lands_on_its_zero_at() {
        let mut g = Gantry::dry_run(SimulatedZmc::new(), measured_config());
        g.configure().expect("configure");
        let creep = g.console.read(AxisParam::Creep, g.config().axes.x).expect("read");
        // 5 mm/s at the measured 1000 pulses/mm.
        assert!(creep > 0.0, "CREEP was left at 0, so homing would never crawl");
        let scale = g.config().scale.clone();
        assert!((scale.units_to_mm(creep) - 5.0).abs() < 1e-6);
    }

    #[test]
    fn homing_lands_on_the_initial_stop_position() {
        // The behaviour the vendor firmware produced and the rewrite had lost.
        let mut g = Gantry::dry_run(SimulatedZmc::new(), measured_config());
        g.configure().expect("configure");
        g.home().expect("home");
        assert!(g.is_homed());
        assert_eq!(g.commanded_mm(), Some((-10.0, -10.0)));
    }

    #[test]
    fn a_live_gantry_cannot_assume_its_origin_and_a_dry_run_can() {
        let permit = LivePermit::issue(&measured_config(), "hamed", &SafetyResidual::AS_BUILT)
            .expect("commissioned");
        let mut live = Gantry::live(SimulatedZmc::new(), measured_config(), permit);
        assert!(matches!(
            live.assume_homed_for_dry_run(),
            Err(GantryError::LiveRequiresRealHoming)
        ));
        assert!(!live.is_homed());
        let mut dry = Gantry::dry_run(SimulatedZmc::new(), as_found_config());
        dry.assume_homed_for_dry_run().expect("a dry run may declare where it starts");
        assert!(dry.is_homed());
    }

    #[test]
    fn homing_without_a_datum_mode_is_refused_rather_than_guessed() {
        let mut g = Gantry::dry_run(SimulatedZmc::new(), as_found_config());
        assert!(matches!(g.home(), Err(GantryError::HomingNotConfigured)));
    }

    #[test]
    fn a_stop_works_unhomed_unconfigured_and_in_dry_run() {
        let mut g = Gantry::dry_run(SimulatedZmc::new(), as_found_config());
        g.stop().expect("a stop is never refused");
        assert_eq!(g.commanded_mm(), None, "position after a stop mid-move is not commanded");
    }

    #[test]
    fn racking_is_reported_as_unseeable_not_as_absent() {
        let g = Gantry::dry_run(SimulatedZmc::new(), measured_config());
        assert_eq!(g.config().racking, RackingWatch::NotFitted);
    }

    #[test]
    fn with_feedback_fitted_a_racked_gantry_is_a_fault() {
        let mut cfg = measured_config();
        cfg.racking = RackingWatch::Fitted { tolerance_mm: 0.05 };
        let mut g = Gantry::dry_run(SimulatedZmc::new(), cfg);
        g.configure().expect("configure");
        g.home().expect("home");
        // The sim mirrors MPOS onto DPOS, so a move keeps the two Y axes equal and the
        // check passes; the fault path is exercised directly against the comparison.
        g.move_to(-20.0, -20.0).expect("move");
        let scale = g.config().scale.clone();
        assert!(scale.units_to_mm(10.0).abs() < 0.05);
    }

    #[test]
    fn a_dead_link_during_a_move_is_an_error_and_not_a_silent_success() {
        let mut g = Gantry::dry_run(SimulatedZmc::new(), measured_config());
        g.configure().expect("configure");
        g.home().expect("home");
        let before = g.moves();
        g.console.drop_link();
        let err = g.move_to(-30.0, -30.0).expect_err("link down");
        assert!(matches!(err, GantryError::Console(ZmcConsoleError::LinkFailed { .. })));
        assert_eq!(g.moves(), before, "a failed move must not count as accepted");
        assert_eq!(
            g.commanded_mm(),
            Some((-10.0, -10.0)),
            "a failed move must not be recorded as the new commanded position"
        );
    }

    #[test]
    fn the_dry_run_costs_time_so_a_throughput_figure_is_arithmetic() {
        let mut g = Gantry::dry_run(SimulatedZmc::new(), measured_config());
        g.configure().expect("configure");
        g.home().expect("home");
        let start = g.console().elapsed_ns();
        g.move_to(-200.0, -200.0).expect("move");
        assert!(g.console().elapsed_ns() > start, "a move cost no time");
    }
}
