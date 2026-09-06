//! Rest-to-rest single-axis velocity profiles.
//!
//! Every profile here moves one axis a non-negative distance `d`, starting and ending
//! at zero velocity, without exceeding a velocity ceiling `v_max` or an acceleration
//! ceiling `a_max`. Two shapes are provided:
//!
//! * [`Trapezoidal`] — acceleration-limited: accelerate at `a_max`, optionally cruise
//!   at `v_max`, decelerate at `a_max`. Velocity is continuous; acceleration steps.
//! * [`SCurve`] — jerk-limited (7-phase): acceleration itself ramps at `j_max`, so both
//!   velocity and acceleration are continuous. Gentler on the mechanism; this is what a
//!   fine-pitch placement wants.
//!
//! Both implement [`VelocityProfile`]: sample position and velocity at a time, and ask
//! the total duration. Distances are in the axis's unit (mm or deg); times in seconds.

/// A sampled rest-to-rest motion of one axis.
pub trait VelocityProfile {
    /// Total time of the move, seconds. Zero for a zero-distance move.
    fn duration(&self) -> f64;

    /// Position at time `t` (clamped to `[0, duration]`), in the axis's unit, measured
    /// from the start. `position(0) == 0`, `position(duration) == distance`.
    fn position(&self, t: f64) -> f64;

    /// Velocity at time `t` (clamped to `[0, duration]`), unit/s. Zero at both ends.
    fn velocity(&self, t: f64) -> f64;

    /// The total signed... here non-negative distance travelled, i.e. `position` at the
    /// end.
    fn distance(&self) -> f64;
}

/// An acceleration-limited (trapezoidal / triangular) profile.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Trapezoidal {
    d: f64,
    a: f64,
    v_peak: f64,
    t_acc: f64,
    t_cruise: f64,
    t_total: f64,
}

impl Trapezoidal {
    /// Plan a trapezoidal move of distance `d` (>= 0) under `v_max`, `a_max` (> 0).
    ///
    /// A distance too short to reach `v_max` degrades to a triangular profile whose
    /// peak velocity is below `v_max`. A zero distance is a valid zero-duration move.
    #[must_use]
    pub fn new(d: f64, v_max: f64, a_max: f64) -> Self {
        let d = d.max(0.0);
        if d == 0.0 || v_max <= 0.0 || a_max <= 0.0 {
            return Trapezoidal {
                d: 0.0,
                a: a_max.max(0.0),
                v_peak: 0.0,
                t_acc: 0.0,
                t_cruise: 0.0,
                t_total: 0.0,
            };
        }
        // Distance consumed by one full accel ramp to v_max.
        let d_acc_full = v_max * v_max / (2.0 * a_max);
        if 2.0 * d_acc_full <= d {
            // Trapezoid: reach v_max, cruise, decelerate.
            let t_acc = v_max / a_max;
            let d_cruise = d - 2.0 * d_acc_full;
            let t_cruise = d_cruise / v_max;
            Trapezoidal {
                d,
                a: a_max,
                v_peak: v_max,
                t_acc,
                t_cruise,
                t_total: 2.0 * t_acc + t_cruise,
            }
        } else {
            // Triangle: peak velocity below v_max.
            let v_peak = (d * a_max).sqrt();
            let t_acc = v_peak / a_max;
            Trapezoidal { d, a: a_max, v_peak, t_acc, t_cruise: 0.0, t_total: 2.0 * t_acc }
        }
    }
}

impl VelocityProfile for Trapezoidal {
    fn duration(&self) -> f64 {
        self.t_total
    }

    fn distance(&self) -> f64 {
        self.d
    }

    fn position(&self, t: f64) -> f64 {
        if self.t_total <= 0.0 {
            return self.d;
        }
        let t = t.clamp(0.0, self.t_total);
        let d_acc = 0.5 * self.a * self.t_acc * self.t_acc;
        if t <= self.t_acc {
            0.5 * self.a * t * t
        } else if t <= self.t_acc + self.t_cruise {
            d_acc + self.v_peak * (t - self.t_acc)
        } else {
            let td = self.t_total - t; // time remaining
            self.d - 0.5 * self.a * td * td
        }
    }

    fn velocity(&self, t: f64) -> f64 {
        if self.t_total <= 0.0 {
            return 0.0;
        }
        let t = t.clamp(0.0, self.t_total);
        if t <= self.t_acc {
            self.a * t
        } else if t <= self.t_acc + self.t_cruise {
            self.v_peak
        } else {
            let td = self.t_total - t;
            self.a * td
        }
    }
}

/// One constant-jerk segment of an [`SCurve`]: apply jerk `j` for `dt` seconds.
#[derive(Debug, Clone, Copy, PartialEq)]
struct Segment {
    j: f64,
    dt: f64,
    // State at the start of the segment.
    s0: f64,
    v0: f64,
    a0: f64,
}

impl Segment {
    fn end_state(&self) -> (f64, f64, f64) {
        Self::state_at(self.s0, self.v0, self.a0, self.j, self.dt)
    }

    fn state_at(s0: f64, v0: f64, a0: f64, j: f64, t: f64) -> (f64, f64, f64) {
        let a = a0 + j * t;
        let v = v0 + a0 * t + 0.5 * j * t * t;
        let s = s0 + v0 * t + 0.5 * a0 * t * t + j * t * t * t / 6.0;
        (s, v, a)
    }
}

/// A jerk-limited 7-phase (or fewer) rest-to-rest profile.
#[derive(Debug, Clone)]
pub struct SCurve {
    d: f64,
    segments: Vec<Segment>,
    t_total: f64,
}

impl SCurve {
    /// Plan a jerk-limited move of distance `d` (>= 0) under `v_max`, `a_max`, `j_max`
    /// (all > 0). Both velocity and acceleration are continuous and bounded.
    ///
    /// For a move too short to reach `v_max`, the peak velocity is reduced (by solving
    /// for the velocity whose accel+decel distance equals `d`) so the profile stays
    /// jerk-limited rather than degrading its continuity.
    #[must_use]
    pub fn new(d: f64, v_max: f64, a_max: f64, j_max: f64) -> Self {
        let d = d.max(0.0);
        if d == 0.0 || v_max <= 0.0 || a_max <= 0.0 || j_max <= 0.0 {
            return SCurve { d: 0.0, segments: Vec::new(), t_total: 0.0 };
        }
        // Distance covered by a full accel-to-vpeak then decel-to-rest, no cruise.
        let accel_decel_distance = |vpeak: f64| -> f64 {
            let (_tj, ta) = Self::accel_timing(vpeak, a_max, j_max);
            // Average velocity over the accel ramp is vpeak/2; accel+decel = vpeak * ta.
            vpeak * ta
        };

        let full = accel_decel_distance(v_max);
        let (v_peak, t_cruise) = if full <= d {
            let d_cruise = d - full;
            (v_max, d_cruise / v_max)
        } else {
            // Binary-search the reduced peak velocity whose accel+decel distance == d.
            // accel_decel_distance is continuous and increasing in vpeak.
            let mut lo = 0.0_f64;
            let mut hi = v_max;
            for _ in 0..80 {
                let mid = 0.5 * (lo + hi);
                if accel_decel_distance(mid) < d {
                    lo = mid;
                } else {
                    hi = mid;
                }
            }
            (0.5 * (lo + hi), 0.0)
        };

        let segments = Self::build_segments(v_peak, a_max, j_max, t_cruise);
        let t_total = segments.iter().map(|s| s.dt).sum();
        SCurve { d, segments, t_total }
    }

    /// Timing of the acceleration phase to reach `vpeak`: `(t_jerk, t_accel_total)`.
    /// If `vpeak` is small enough that `a_max` is never reached, the phase is a pure
    /// jerk up/down triangle with no constant-acceleration middle.
    fn accel_timing(vpeak: f64, a_max: f64, j_max: f64) -> (f64, f64) {
        if vpeak * j_max < a_max * a_max {
            // a_max not reached.
            let tj = (vpeak / j_max).sqrt();
            (tj, 2.0 * tj)
        } else {
            let tj = a_max / j_max;
            let ta = tj + vpeak / a_max; // t_jerk (x2 implicit) + const-accel middle
            (tj, ta)
        }
    }

    fn build_segments(vpeak: f64, a_max: f64, j_max: f64, t_cruise: f64) -> Vec<Segment> {
        let mut segs: Vec<Segment> = Vec::new();
        if vpeak <= 0.0 {
            return segs;
        }
        let (tj, ta) = Self::accel_timing(vpeak, a_max, j_max);
        let a_lim = j_max * tj; // actual peak acceleration (<= a_max)
        let t_const_a = (ta - 2.0 * tj).max(0.0); // constant-accel middle (0 if triangle)

        let push = |j: f64, dt: f64, segs: &mut Vec<Segment>| {
            if dt <= 0.0 {
                return;
            }
            let (s0, v0, a0) = segs.last().map(Segment::end_state).unwrap_or((0.0, 0.0, 0.0));
            segs.push(Segment { j, dt, s0, v0, a0 });
        };

        // Accel: jerk up, hold accel, jerk down.
        push(j_max, tj, &mut segs);
        push(0.0, t_const_a, &mut segs);
        push(-j_max, tj, &mut segs);
        // Cruise at vpeak (a = 0).
        push(0.0, t_cruise, &mut segs);
        // Decel: mirror of accel.
        push(-j_max, tj, &mut segs);
        push(0.0, t_const_a, &mut segs);
        push(j_max, tj, &mut segs);

        let _ = a_lim; // documented; not needed beyond timing.
        segs
    }
}

impl VelocityProfile for SCurve {
    fn duration(&self) -> f64 {
        self.t_total
    }

    fn distance(&self) -> f64 {
        self.d
    }

    fn position(&self, t: f64) -> f64 {
        if self.t_total <= 0.0 {
            return self.d;
        }
        let t = t.clamp(0.0, self.t_total);
        let mut elapsed = 0.0;
        for seg in &self.segments {
            if t <= elapsed + seg.dt {
                let (s, _v, _a) = Segment::state_at(seg.s0, seg.v0, seg.a0, seg.j, t - elapsed);
                return s;
            }
            elapsed += seg.dt;
        }
        self.d
    }

    fn velocity(&self, t: f64) -> f64 {
        if self.t_total <= 0.0 {
            return 0.0;
        }
        let t = t.clamp(0.0, self.t_total);
        let mut elapsed = 0.0;
        for seg in &self.segments {
            if t <= elapsed + seg.dt {
                let (_s, v, _a) = Segment::state_at(seg.s0, seg.v0, seg.a0, seg.j, t - elapsed);
                return v;
            }
            elapsed += seg.dt;
        }
        0.0
    }
}

/// Which profile shape to plan.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProfileKind {
    /// Acceleration-limited [`Trapezoidal`].
    Trapezoidal,
    /// Jerk-limited [`SCurve`]. The default for placement moves.
    SCurve,
}

/// A planned single-axis profile of either shape, sampled through one interface.
#[derive(Debug, Clone)]
pub enum Profile {
    /// An acceleration-limited profile.
    Trapezoidal(Trapezoidal),
    /// A jerk-limited profile.
    SCurve(SCurve),
}

impl Profile {
    /// Plan a profile of the requested `kind` for distance `d` under the given limits.
    #[must_use]
    pub fn plan(kind: ProfileKind, d: f64, v_max: f64, a_max: f64, j_max: f64) -> Self {
        match kind {
            ProfileKind::Trapezoidal => Profile::Trapezoidal(Trapezoidal::new(d, v_max, a_max)),
            ProfileKind::SCurve => Profile::SCurve(SCurve::new(d, v_max, a_max, j_max)),
        }
    }
}

impl VelocityProfile for Profile {
    fn duration(&self) -> f64 {
        match self {
            Profile::Trapezoidal(p) => p.duration(),
            Profile::SCurve(p) => p.duration(),
        }
    }
    fn distance(&self) -> f64 {
        match self {
            Profile::Trapezoidal(p) => p.distance(),
            Profile::SCurve(p) => p.distance(),
        }
    }
    fn position(&self, t: f64) -> f64 {
        match self {
            Profile::Trapezoidal(p) => p.position(t),
            Profile::SCurve(p) => p.position(t),
        }
    }
    fn velocity(&self, t: f64) -> f64 {
        match self {
            Profile::Trapezoidal(p) => p.velocity(t),
            Profile::SCurve(p) => p.velocity(t),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const V: f64 = 50.0;
    const A: f64 = 500.0;
    const J: f64 = 5_000.0;

    fn assert_close(a: f64, b: f64, tol: f64, what: &str) {
        assert!((a - b).abs() <= tol, "{what}: {a} vs {b} (tol {tol})");
    }

    // Sample a profile densely and check the rest-to-rest invariants.
    fn check_invariants<P: VelocityProfile>(p: &P, v_max: f64, tol: f64) {
        let t = p.duration();
        assert!(t >= 0.0);
        assert_close(p.position(0.0), 0.0, tol, "start position");
        assert_close(p.position(t), p.distance(), tol, "end position");
        assert_close(p.velocity(0.0), 0.0, tol, "start velocity");
        assert_close(p.velocity(t), 0.0, tol, "end velocity");
        let n = 2000;
        let mut prev_s = 0.0;
        for i in 0..=n {
            let ti = t * (i as f64) / (n as f64);
            let v = p.velocity(ti);
            assert!(v <= v_max + tol, "velocity {v} exceeds v_max {v_max}");
            assert!(v >= -tol, "velocity {v} negative");
            let s = p.position(ti);
            assert!(s >= prev_s - tol, "position not monotonic: {s} < {prev_s}");
            prev_s = s;
        }
    }

    #[test]
    fn trapezoid_long_move_reaches_vmax() {
        let p = Trapezoidal::new(100.0, V, A);
        check_invariants(&p, V, 1e-6);
        // Long enough to cruise at v_max.
        assert_close(p.velocity(p.duration() / 2.0), V, 1e-9, "cruise at v_max");
    }

    #[test]
    fn trapezoid_short_move_is_triangular_below_vmax() {
        let p = Trapezoidal::new(0.5, V, A);
        check_invariants(&p, V, 1e-6);
        let vpeak = p.velocity(p.duration() / 2.0);
        assert!(vpeak < V, "short move should not reach v_max: {vpeak}");
    }

    #[test]
    fn trapezoid_zero_distance_is_zero_duration() {
        let p = Trapezoidal::new(0.0, V, A);
        assert_eq!(p.duration(), 0.0);
        assert_eq!(p.position(0.0), 0.0);
    }

    #[test]
    fn scurve_long_move_reaches_vmax_and_conserves_distance() {
        let p = SCurve::new(100.0, V, A, J);
        check_invariants(&p, V, 1e-3);
        assert_close(p.position(p.duration()), 100.0, 1e-3, "distance conserved");
        assert_close(p.velocity(p.duration() / 2.0), V, 1e-6, "cruise at v_max");
    }

    #[test]
    fn scurve_short_move_stays_jerk_limited_and_conserves_distance() {
        let p = SCurve::new(0.3, V, A, J);
        check_invariants(&p, V, 1e-3);
        assert_close(p.position(p.duration()), 0.3, 1e-3, "short-move distance conserved");
        let vpeak = p.velocity(p.duration() / 2.0);
        assert!(vpeak <= V + 1e-6, "peak below v_max");
    }

    #[test]
    fn scurve_acceleration_stays_bounded() {
        // Finite-difference the velocity to bound acceleration by a_max.
        let p = SCurve::new(100.0, V, A, J);
        let t = p.duration();
        let n = 5000;
        let dt = t / (n as f64);
        let mut max_a: f64 = 0.0;
        for i in 0..n {
            let t0 = dt * i as f64;
            let a = (p.velocity(t0 + dt) - p.velocity(t0)) / dt;
            max_a = max_a.max(a.abs());
        }
        assert!(max_a <= A + 5.0, "acceleration {max_a} exceeds a_max {A}");
    }

    #[test]
    fn scurve_zero_distance_is_zero_duration() {
        let p = SCurve::new(0.0, V, A, J);
        assert_eq!(p.duration(), 0.0);
        assert_eq!(p.position(0.0), 0.0);
    }
}
