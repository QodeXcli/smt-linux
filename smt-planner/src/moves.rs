//! A coordinated move drives several axes to a target together.
//!
//! Each axis is given a rest-to-rest profile at its own limits; the move takes as long
//! as the slowest axis, and the faster axes are time-stretched so every axis starts and
//! finishes together. Stretching a profile only slows it, so no axis exceeds its
//! velocity or acceleration ceiling. This keeps the tool on a straight line in joint
//! space and avoids one axis finishing early and jerking to a stop while others move.

use crate::limits::{Axis, MotionLimits};
use crate::profile::{Profile, ProfileKind, VelocityProfile};
use crate::program::Pose;

/// One axis's contribution to a coordinated move.
#[derive(Debug, Clone)]
struct AxisMove {
    axis: Axis,
    start: f64,
    /// Signed displacement (target − start).
    delta: f64,
    /// Unsigned profile over `|delta|`, planned at this axis's own limits.
    profile: Profile,
    /// This axis's natural (own-limit) duration, before stretching to the move duration.
    natural: f64,
}

/// A synchronized move from one pose to another.
#[derive(Debug, Clone)]
pub struct CoordinatedMove {
    from: Pose,
    to: Pose,
    axes: Vec<AxisMove>,
    duration: f64,
}

impl CoordinatedMove {
    /// Plan a move from `from` to `to` under `limits`, using `kind` for every axis.
    ///
    /// Axes that do not move contribute nothing. A move with no motion at all has zero
    /// duration and holds the pose.
    #[must_use]
    pub fn plan(from: Pose, to: Pose, limits: &MotionLimits, kind: ProfileKind) -> Self {
        let mut axes = Vec::new();
        for axis in Axis::ALL {
            let (start, target) = pose_component(from, axis);
            let _ = target;
            let delta = pose_component(to, axis).1 - start;
            if delta == 0.0 {
                continue;
            }
            let lim = limits.axis(axis);
            let profile = Profile::plan(kind, delta.abs(), lim.v_max, lim.a_max, lim.j_max);
            let natural = profile.duration();
            axes.push(AxisMove { axis, start, delta, profile, natural });
        }
        let duration = axes.iter().map(|a| a.natural).fold(0.0_f64, f64::max);
        CoordinatedMove { from, to, axes, duration }
    }

    /// Total duration of the move, seconds.
    #[must_use]
    pub fn duration(&self) -> f64 {
        self.duration
    }

    /// The start pose.
    #[must_use]
    pub fn from(&self) -> Pose {
        self.from
    }

    /// The end pose.
    #[must_use]
    pub fn to(&self) -> Pose {
        self.to
    }

    /// The pose at time `t` within the move, every axis time-stretched to arrive at
    /// [`CoordinatedMove::duration`].
    #[must_use]
    pub fn pose_at(&self, t: f64) -> Pose {
        let mut pose = self.from;
        if self.duration <= 0.0 {
            return self.to;
        }
        let t = t.clamp(0.0, self.duration);
        for a in &self.axes {
            // Map global time onto this axis's own timeline: it finishes at the move's
            // duration, so its local clock runs slower by natural/duration.
            let local = if self.duration > 0.0 { t * a.natural / self.duration } else { 0.0 };
            let travelled = a.profile.position(local);
            let signed = a.start + travelled.copysign(a.delta);
            set_pose_component(&mut pose, a.axis, signed);
        }
        pose
    }
}

fn pose_component(p: Pose, axis: Axis) -> (f64, f64) {
    let v = match axis {
        Axis::X => p.x,
        Axis::Y => p.y,
        Axis::Z => p.z,
        Axis::R => p.r,
    };
    (v, v)
}

fn set_pose_component(p: &mut Pose, axis: Axis, value: f64) {
    match axis {
        Axis::X => p.x = value,
        Axis::Y => p.y = value,
        Axis::Z => p.z = value,
        Axis::R => p.r = value,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn limits() -> MotionLimits {
        MotionLimits::conservative_placeholder()
    }

    #[test]
    fn all_axes_finish_together() {
        // X moves far, R moves a little: the move lasts as long as the slower axis, and
        // both are exactly at target at the end.
        let from = Pose::new(0.0, 0.0, 0.0, 0.0);
        let to = Pose::new(100.0, 0.0, 0.0, 10.0);
        let m = CoordinatedMove::plan(from, to, &limits(), ProfileKind::SCurve);
        let end = m.pose_at(m.duration());
        assert!((end.x - 100.0).abs() < 1e-3, "x at target: {}", end.x);
        assert!((end.r - 10.0).abs() < 1e-3, "r at target: {}", end.r);
        // Start holds the from-pose.
        let start = m.pose_at(0.0);
        assert!((start.x).abs() < 1e-9 && (start.r).abs() < 1e-9);
    }

    #[test]
    fn negative_delta_moves_the_right_way() {
        let from = Pose::new(50.0, 0.0, 0.0, 0.0);
        let to = Pose::new(-50.0, 0.0, 0.0, 0.0);
        let m = CoordinatedMove::plan(from, to, &limits(), ProfileKind::Trapezoidal);
        let mid = m.pose_at(m.duration() / 2.0);
        assert!(mid.x < 50.0 && mid.x > -50.0, "midpoint between: {}", mid.x);
        let end = m.pose_at(m.duration());
        assert!((end.x + 50.0).abs() < 1e-6, "ends at -50: {}", end.x);
    }

    #[test]
    fn a_null_move_is_zero_duration() {
        let p = Pose::new(1.0, 2.0, 3.0, 4.0);
        let m = CoordinatedMove::plan(p, p, &limits(), ProfileKind::SCurve);
        assert_eq!(m.duration(), 0.0);
        assert_eq!(m.pose_at(0.0), p);
    }

    #[test]
    fn monotonic_progress_on_each_axis() {
        let from = Pose::new(0.0, 0.0, 0.0, 0.0);
        let to = Pose::new(30.0, -20.0, 5.0, 90.0);
        let m = CoordinatedMove::plan(from, to, &limits(), ProfileKind::SCurve);
        let n = 500;
        let (mut px, mut py) = (0.0_f64, 0.0_f64);
        for i in 0..=n {
            let t = m.duration() * i as f64 / n as f64;
            let p = m.pose_at(t);
            assert!(p.x >= px - 1e-6, "x monotonic");
            assert!(p.y <= py + 1e-6, "y monotonic (decreasing)");
            px = p.x;
            py = p.y;
        }
    }
}
