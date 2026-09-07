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

    #[test]
    fn validated_limits_are_authoritative() {
        let a = AxisLimit::new(10.0, 100.0, 1000.0).unwrap();
        let l = MotionLimits::validated(a, a, a, a);
        assert!(l.is_authoritative());
    }
}
