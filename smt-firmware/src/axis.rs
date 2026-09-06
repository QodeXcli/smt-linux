//! Per-axis limits and following-error evaluation.
//!
//! Kept in **steps**, like the rest of the firmware: the host owns the step-per-mm
//! calibration. Each axis carries a soft-limit window and, where it has an encoder, a
//! following-error threshold.
//!
//! # ⚠ Following error is not detectable on an open-loop axis
//!
//! If an axis has no encoder — possibly R, the unresolved hardware question — the
//! firmware has no measured position to compare against the command, so following-error
//! detection is *impossible*, not merely off. [`AxisStatus::FollowingUnknown`] says so
//! explicitly, and the control loop must never read it as "no error". A lost step on an
//! open-loop axis silently corrupts the placement, and the only honest thing the
//! firmware can do is refuse to claim it detected anything.

use crate::hal::Axis;

/// Static per-axis configuration, in steps.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AxisConfig {
    /// Which axis.
    pub axis: Axis,
    /// Minimum commandable step position (inclusive).
    pub min_steps: i32,
    /// Maximum commandable step position (inclusive).
    pub max_steps: i32,
    /// Maximum |measured - commanded| before it is a following error. Ignored on an
    /// open-loop axis, where nothing is measured.
    pub max_following_error_steps: i32,
}

impl AxisConfig {
    /// Whether a commanded step target is inside the soft-limit window.
    #[must_use]
    pub const fn within_limits(&self, target_steps: i32) -> bool {
        target_steps >= self.min_steps && target_steps <= self.max_steps
    }

    /// Clamp a target into the soft-limit window.
    #[must_use]
    pub const fn clamp(&self, target_steps: i32) -> i32 {
        if target_steps < self.min_steps {
            self.min_steps
        } else if target_steps > self.max_steps {
            self.max_steps
        } else {
            target_steps
        }
    }
}

/// The evaluated status of one axis this tick.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AxisStatus {
    /// Tracking within tolerance (closed-loop axis), or nominal (no fault to report).
    Ok,
    /// A commanded target left the soft-limit window. The command was refused.
    SoftLimitViolation {
        /// The rejected target.
        target_steps: i32,
    },
    /// Measured position deviates from commanded beyond the threshold (closed-loop only).
    FollowingError {
        /// Measured minus commanded, in steps.
        error_steps: i32,
    },
    /// This axis has no feedback, so following error cannot be determined. **Not the
    /// same as `Ok`** — nothing is known either way.
    FollowingUnknown,
}

impl AxisStatus {
    /// Whether this status is a fault that should stop motion.
    #[must_use]
    pub const fn is_fault(self) -> bool {
        matches!(self, AxisStatus::SoftLimitViolation { .. } | AxisStatus::FollowingError { .. })
    }
}

/// Evaluate an axis given its commanded target and its (optional) measured position.
///
/// `measured` is `None` for an open-loop axis, yielding [`AxisStatus::FollowingUnknown`]
/// rather than a false `Ok`.
#[must_use]
pub fn evaluate(
    config: &AxisConfig,
    commanded_steps: i32,
    measured_steps: Option<i32>,
) -> AxisStatus {
    if !config.within_limits(commanded_steps) {
        return AxisStatus::SoftLimitViolation { target_steps: commanded_steps };
    }
    match measured_steps {
        None => AxisStatus::FollowingUnknown,
        Some(measured) => {
            let error = measured.saturating_sub(commanded_steps);
            if error.saturating_abs() > config.max_following_error_steps {
                AxisStatus::FollowingError { error_steps: error }
            } else {
                AxisStatus::Ok
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cfg(axis: Axis) -> AxisConfig {
        AxisConfig { axis, min_steps: -1000, max_steps: 1000, max_following_error_steps: 5 }
    }

    #[test]
    fn a_target_outside_the_window_is_a_soft_limit_violation() {
        assert_eq!(
            evaluate(&cfg(Axis::X), 2000, Some(2000)),
            AxisStatus::SoftLimitViolation { target_steps: 2000 }
        );
        assert!(cfg(Axis::X).within_limits(1000));
        assert!(!cfg(Axis::X).within_limits(1001));
    }

    #[test]
    fn a_closed_loop_axis_detects_a_following_error() {
        assert_eq!(evaluate(&cfg(Axis::X), 100, Some(103)), AxisStatus::Ok);
        assert_eq!(
            evaluate(&cfg(Axis::X), 100, Some(120)),
            AxisStatus::FollowingError { error_steps: 20 }
        );
    }

    #[test]
    fn an_open_loop_axis_reports_unknown_not_ok() {
        // The R-axis question: with no encoder, absence of a detected error is not the
        // same as no error.
        let status = evaluate(&cfg(Axis::R), 100, None);
        assert_eq!(status, AxisStatus::FollowingUnknown);
        assert!(!status.is_fault(), "unknown is not a fault, but it is not Ok either");
        assert_ne!(status, AxisStatus::Ok);
    }

    #[test]
    fn clamp_pins_targets_into_the_window() {
        let c = cfg(Axis::Y);
        assert_eq!(c.clamp(5000), 1000);
        assert_eq!(c.clamp(-5000), -1000);
        assert_eq!(c.clamp(50), 50);
    }
}
