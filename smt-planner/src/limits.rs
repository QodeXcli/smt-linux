//! Per-axis motion limits, and why none shipped here are authoritative.
//!
//! The four axes are X, Y (gantry), Z (nozzle), and R (theta). Each has a velocity,
//! acceleration, and jerk ceiling. On the real machine these come from tuning; this
//! crate cannot know them, so it ships only a [`MotionLimits::conservative_placeholder`]
//! that is explicitly non-authoritative. A production run must reject an unvalidated
//! limit set — the [`MotionLimits::is_authoritative`] flag is how a caller tells the
//! difference. Values are in millimetres (X/Y/Z) or degrees (R) per second, per second
//! squared, per second cubed.

/// Which axis a limit or target refers to. Ordered X, Y, Z, R to match the machine's
/// four channels and the firmware axis indexing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Axis {
    /// Gantry X.
    X,
    /// Gantry Y.
    Y,
    /// Nozzle Z (down is into the board).
    Z,
    /// Rotation R (theta). May be open-loop — see the crate-level safety note.
    R,
}

impl Axis {
    /// All four axes in canonical order.
    pub const ALL: [Axis; 4] = [Axis::X, Axis::Y, Axis::Z, Axis::R];

    /// The unit this axis is expressed in: `"mm"` for X/Y/Z, `"deg"` for R.
    #[must_use]
    pub const fn unit(self) -> &'static str {
        match self {
            Axis::X | Axis::Y | Axis::Z => "mm",
            Axis::R => "deg",
        }
    }
}

/// The velocity / acceleration / jerk ceiling for one axis. All strictly positive.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AxisLimit {
    /// Maximum velocity (unit/s).
    pub v_max: f64,
    /// Maximum acceleration (unit/s²).
    pub a_max: f64,
    /// Maximum jerk (unit/s³), used only by the jerk-limited [`crate::profile::SCurve`].
    pub j_max: f64,
}

impl AxisLimit {
    /// Construct a limit, rejecting any non-positive or non-finite ceiling.
    ///
    /// # Errors
    /// [`LimitError`] if any of `v_max`, `a_max`, `j_max` is not finite and > 0.
    pub fn new(v_max: f64, a_max: f64, j_max: f64) -> Result<Self, LimitError> {
        for (name, v) in [("v_max", v_max), ("a_max", a_max), ("j_max", j_max)] {
            if !v.is_finite() || v <= 0.0 {
                return Err(LimitError::NonPositive { field: name, value: v });
            }
        }
        Ok(AxisLimit { v_max, a_max, j_max })
    }
}

/// Why a limit could not be constructed.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum LimitError {
    /// A ceiling was not a finite, strictly-positive number.
    NonPositive {
        /// Which field.
        field: &'static str,
        /// The offending value.
        value: f64,
    },
}

impl core::fmt::Display for LimitError {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        match self {
            LimitError::NonPositive { field, value } => {
                write!(f, "{field} must be finite and > 0, got {value}")
            }
        }
    }
}

impl std::error::Error for LimitError {}

/// The whole machine's per-axis motion limits.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct MotionLimits {
    x: AxisLimit,
    y: AxisLimit,
    z: AxisLimit,
    r: AxisLimit,
    authoritative: bool,
}

impl MotionLimits {
    /// Build limits from four validated per-axis ceilings. The result is marked
    /// authoritative — the caller is asserting these came from validated calibration.
    #[must_use]
    pub fn validated(x: AxisLimit, y: AxisLimit, z: AxisLimit, r: AxisLimit) -> Self {
        MotionLimits { x, y, z, r, authoritative: true }
    }

    /// A deliberately slow, **non-authoritative** placeholder for simulation and tests.
    ///
    /// These numbers are not the machine's real ceilings and must never drive a
    /// production run; [`MotionLimits::is_authoritative`] returns `false`. They are
    /// chosen conservative (slow) so that if they *were* ever mistakenly used, motion
    /// would be sluggish rather than violent — the safe direction to be wrong in, given
    /// that the only stop not mediated by software needs a person to press it.
    #[must_use]
    pub fn conservative_placeholder() -> Self {
        // Unwraps are on compile-time-constant positive values.
        let lin = AxisLimit::new(50.0, 500.0, 5_000.0).expect("positive constants");
        let z = AxisLimit::new(20.0, 200.0, 2_000.0).expect("positive constants");
        let r = AxisLimit::new(180.0, 1_800.0, 18_000.0).expect("positive constants");
        MotionLimits { x: lin, y: lin, z, r, authoritative: false }
    }

    /// The limit for one axis.
    #[must_use]
    pub fn axis(&self, axis: Axis) -> AxisLimit {
        match axis {
            Axis::X => self.x,
            Axis::Y => self.y,
            Axis::Z => self.z,
            Axis::R => self.r,
        }
    }

    /// Whether these limits are asserted to come from validated calibration. A
    /// production run must refuse a plan built on non-authoritative limits.
    #[must_use]
    pub fn is_authoritative(&self) -> bool {
        self.authoritative
    }
}

/// Which physical ceiling decides an axis's top speed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SpeedCeiling {
    /// The motor's rated speed. The mechanics are the limit — the intended state.
    Motor,
    /// The controller's maximum step-pulse rate. ⚠ The axis is then slower than the
    /// servo can turn, and no tuning of the planner recovers it: the fix is a coarser
    /// electronic gear in the drive, which costs resolution and buys speed.
    PulseRate,
}

/// One axis's drive chain, enough to compute its velocity ceiling honestly.
///
/// This exists because "the servo does 3000 rpm" is not yet a speed. A step/direction
/// axis has **two** velocity ceilings and the lower one wins:
///
/// * the motor: `rpm / 60 × mm per revolution`;
/// * the controller: `maximum pulse rate ÷ pulses per mm`.
///
/// On a machine whose electronic gear is still at the drive's factory default, the
/// second is routinely an order of magnitude below the first, and every discussion of
/// "using the servo's full speed" is really a discussion about the gear.
///
/// ⚠ **A velocity ceiling is not a set of motion limits.** Acceleration and jerk are not
/// derivable from it and are what actually decide the time of a short move: a 50 mm hop
/// at 1 m/s needs 10 m/s² to so much as reach that speed before it has to stop again.
/// This type deliberately offers no conversion into [`MotionLimits`] — building those
/// still needs the acceleration measured on the machine.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AxisDrive {
    /// Motor rated speed, revolutions per minute.
    pub motor_rpm_max: f64,
    /// Linear travel per motor revolution, millimetres — screw lead through whatever
    /// reduction sits between. ⚠ Measured, not assumed from a datasheet.
    pub mm_per_rev: f64,
    /// Command pulses per millimetre, set by the drive's electronic gear.
    pub pulses_per_mm: f64,
    /// The controller's maximum step-pulse output rate, pulses per second.
    pub controller_max_pps: f64,
}

impl AxisDrive {
    /// Top speed the motor allows, mm/s.
    #[must_use]
    pub fn motor_limited_mm_s(&self) -> f64 {
        self.motor_rpm_max / 60.0 * self.mm_per_rev
    }

    /// Top speed the controller's pulse rate allows, mm/s.
    #[must_use]
    pub fn pulse_limited_mm_s(&self) -> f64 {
        if self.pulses_per_mm <= 0.0 {
            return 0.0;
        }
        self.controller_max_pps / self.pulses_per_mm
    }

    /// The axis's actual top speed: the lower of the two, mm/s.
    #[must_use]
    pub fn v_max_mm_s(&self) -> f64 {
        self.motor_limited_mm_s().min(self.pulse_limited_mm_s())
    }

    /// Which ceiling binds.
    #[must_use]
    pub fn binding(&self) -> SpeedCeiling {
        if self.pulse_limited_mm_s() < self.motor_limited_mm_s() {
            SpeedCeiling::PulseRate
        } else {
            SpeedCeiling::Motor
        }
    }

    /// How many times faster the motor could turn than the axis actually moves. `1.0`
    /// when the mechanics are the limit; above `1.0` the gear is throwing speed away.
    #[must_use]
    pub fn speed_lost_factor(&self) -> f64 {
        let v = self.v_max_mm_s();
        if v <= 0.0 {
            return 1.0;
        }
        (self.motor_limited_mm_s() / v).max(1.0)
    }

    /// The pulses/mm at which the controller stops being the limit — the coarsest useful
    /// gear, where the pulse rate exactly reaches the motor's rated speed.
    ///
    /// ⚠ Changing the gear to reach it is a **drive parameter write**, needs the owner's
    /// word, and on this machine Y1 and Y2 must end up byte-identical: a mismatch twists
    /// the gantry and nothing detects racking (`docs/HARDWARE-FINDINGS.md` §3).
    #[must_use]
    pub fn pulses_per_mm_for_full_speed(&self) -> f64 {
        let motor = self.motor_limited_mm_s();
        if motor <= 0.0 {
            return self.pulses_per_mm;
        }
        self.controller_max_pps / motor
    }

    /// Resolution at the current gear, millimetres per pulse — the other half of the
    /// trade, so a speed gain is never quoted without what it costs.
    #[must_use]
    pub fn mm_per_pulse(&self) -> f64 {
        if self.pulses_per_mm <= 0.0 {
            return f64::INFINITY;
        }
        1.0 / self.pulses_per_mm
    }

    /// A line stating the ceiling, which one binds, and the trade if it is the wrong one.
    #[must_use]
    pub fn describe(&self) -> String {
        match self.binding() {
            SpeedCeiling::Motor => format!(
                "top speed {:.0} mm/s, set by the motor at {:.0} rpm — the mechanics are the limit",
                self.v_max_mm_s(),
                self.motor_rpm_max
            ),
            SpeedCeiling::PulseRate => format!(
                "⚠ top speed {:.0} mm/s, set by the CONTROLLER's {:.0} kpps, not by the motor — the servo could do {:.0} mm/s, so {:.1}x is being thrown away. A gear of {:.0} pulses/mm would reach it, at {:.1} µm per pulse instead of {:.1}",
                self.v_max_mm_s(),
                self.controller_max_pps / 1000.0,
                self.motor_limited_mm_s(),
                self.speed_lost_factor(),
                self.pulses_per_mm_for_full_speed(),
                self.pulses_per_mm_for_full_speed().recip() * 1000.0,
                self.mm_per_pulse() * 1000.0
            ),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_non_positive_and_nan() {
        assert!(AxisLimit::new(0.0, 1.0, 1.0).is_err());
        assert!(AxisLimit::new(1.0, -1.0, 1.0).is_err());
        assert!(AxisLimit::new(1.0, 1.0, f64::NAN).is_err());
        assert!(AxisLimit::new(1.0, 1.0, f64::INFINITY).is_err());
        assert!(AxisLimit::new(1.0, 1.0, 1.0).is_ok());
    }

    #[test]
    fn placeholder_is_not_authoritative() {
        let l = MotionLimits::conservative_placeholder();
        assert!(!l.is_authoritative(), "the placeholder must never pass as validated");
        assert_eq!(l.axis(Axis::R).v_max, 180.0);
        assert_eq!(Axis::R.unit(), "deg");
        assert_eq!(Axis::X.unit(), "mm");
    }

    /// The **bench rail**, at `P1-44/P1-45 = 128/10`: 20 mm/rev and 5000 pulses/mm from
    /// the 2026-10-06 ruler run, the ZMC's 500 kpps, and the motor's 3000 rpm.
    ///
    /// ⚠ This is NOT the machine's gantry, whose three axes the owner stated are set to
    /// `128/1` — see `the_gantry_gear_sits_exactly_on_the_crossover` below. Keeping both
    /// cases here is deliberate: the difference between them is a factor of ten in top
    /// speed, and this session first reported the bench rail's figure as the machine's.
    #[test]
    fn the_bench_rails_fine_gear_makes_the_controller_the_limit_not_the_servo() {
        let axis = AxisDrive {
            motor_rpm_max: 3_000.0,
            mm_per_rev: 20.0,
            pulses_per_mm: 5_000.0,
            controller_max_pps: 500_000.0,
        };

        // The motor could manage a metre a second.
        assert!((axis.motor_limited_mm_s() - 1_000.0).abs() < 1e-9);
        // The controller can only emit 500 kpps, which at 5000 /mm is 100 mm/s.
        assert!((axis.pulse_limited_mm_s() - 100.0).abs() < 1e-9);

        assert_eq!(axis.binding(), SpeedCeiling::PulseRate);
        assert!((axis.v_max_mm_s() - 100.0).abs() < 1e-9);
        assert!((axis.speed_lost_factor() - 10.0).abs() < 1e-9);
        // 500 pulses/mm would let the pulse rate reach the motor's rated speed.
        assert!((axis.pulses_per_mm_for_full_speed() - 500.0).abs() < 1e-9);
        assert!(axis.describe().contains("thrown away"));
    }

    /// The machine's gantry, which the owner states is at `P1-44/P1-45 = 128/1` on all
    /// three axes: 10 000 command pulses per revolution, so at the rated 50 rev/s the
    /// drive wants exactly the 500 kpps the ZMC emits. The two ceilings meet.
    ///
    /// ⚠ 10 000 comes from `P1-44/P1-45 = 1 280 000 / P` — the ASDA-A2's **fixed**
    /// internal unit, which is NOT the motor's 17-bit encoder depth
    /// (`docs/HARDWARE-FINDINGS.md` §19, citing the Delta manual §7.6). Substituting
    /// 131 072 there gives 1 024 pulses/rev and a different conclusion entirely.
    #[test]
    fn the_gantry_gear_sits_exactly_on_the_crossover() {
        let axis = AxisDrive {
            motor_rpm_max: 3_000.0,
            mm_per_rev: 20.0,
            pulses_per_mm: 500.0,
            controller_max_pps: 500_000.0,
        };

        assert_eq!(axis.binding(), SpeedCeiling::Motor);
        assert!((axis.v_max_mm_s() - 1_000.0).abs() < 1e-9);
        assert!((axis.speed_lost_factor() - 1.0).abs() < 1e-9);
        assert!(axis.describe().contains("mechanics are the limit"));
    }

    /// The result that makes the gantry gear defensible without the one number nobody
    /// has measured: at 10 000 pulses per revolution and 500 kpps, the motor ceiling and
    /// the pulse ceiling are equal **for every mechanical lead**.
    ///
    /// motor: `50 × L`.  controller: `500 000 ÷ (10 000 / L)` = `50 × L`.
    ///
    /// So the lead cancels, and no measurement of it can make this gear the wrong one.
    #[test]
    fn at_this_gear_the_two_ceilings_agree_whatever_the_lead_turns_out_to_be() {
        for lead in [2.0_f64, 5.0, 10.0, 16.0, 20.0, 25.0, 40.0] {
            let axis = AxisDrive {
                motor_rpm_max: 3_000.0,
                mm_per_rev: lead,
                // 10 000 command pulses per revolution is what 128/1 gives, whatever the
                // lead; the pulses/mm that implies moves with the lead.
                pulses_per_mm: 10_000.0 / lead,
                controller_max_pps: 500_000.0,
            };

            assert!(
                (axis.motor_limited_mm_s() - axis.pulse_limited_mm_s()).abs() < 1e-6,
                "lead {lead}: motor {} vs pulse {}",
                axis.motor_limited_mm_s(),
                axis.pulse_limited_mm_s()
            );
            assert!((axis.speed_lost_factor() - 1.0).abs() < 1e-9, "lead {lead}");
            assert!((axis.v_max_mm_s() - 50.0 * lead).abs() < 1e-6, "lead {lead}");
        }
    }

    /// Coarsening the gear past the crossover buys no speed at all — the motor still
    /// stops at its rated rpm — and costs resolution. The pair of assertions is the
    /// argument for leaving P1-44/P1-45 alone.
    #[test]
    fn going_coarser_than_the_crossover_buys_nothing_and_costs_resolution() {
        let at_crossover = AxisDrive {
            motor_rpm_max: 3_000.0,
            mm_per_rev: 20.0,
            pulses_per_mm: 500.0,
            controller_max_pps: 500_000.0,
        };
        let coarser = AxisDrive { pulses_per_mm: 100.0, ..at_crossover };

        assert!((coarser.v_max_mm_s() - at_crossover.v_max_mm_s()).abs() < 1e-9, "no speed gained");
        assert!(coarser.mm_per_pulse() > at_crossover.mm_per_pulse(), "resolution is lost");
    }

    #[test]
    fn a_velocity_ceiling_does_not_become_authoritative_limits() {
        // There is deliberately no AxisDrive -> MotionLimits conversion: acceleration is
        // still unmeasured, and it decides the time of every short move.
        let l = MotionLimits::conservative_placeholder();
        assert!(!l.is_authoritative());
    }

    #[test]
    fn a_nonsense_gear_does_not_divide_by_zero() {
        let axis = AxisDrive {
            motor_rpm_max: 3_000.0,
            mm_per_rev: 20.0,
            pulses_per_mm: 0.0,
            controller_max_pps: 500_000.0,
        };
        assert_eq!(axis.pulse_limited_mm_s(), 0.0);
        assert_eq!(axis.v_max_mm_s(), 0.0);
        assert_eq!(axis.speed_lost_factor(), 1.0);
        assert!(axis.mm_per_pulse().is_infinite());
    }

    #[test]
    fn validated_limits_are_authoritative() {
        let a = AxisLimit::new(10.0, 100.0, 1000.0).unwrap();
        let l = MotionLimits::validated(a, a, a, a);
        assert!(l.is_authoritative());
    }
}
