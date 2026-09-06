//! Time domain primitives.
//!
//! There is no EtherCAT Distributed Clock on this machine, so there is no hardware
//! time-sync domain to model. What we DO have is: a monotonic host clock, a
//! wall-clock the operator and the evidence archive care about, and a per-frame
//! sequence number from the MCU that lets us detect drops, reordering and stale
//! frames.
//!
//! The three clocks are deliberately *different types* and cannot be mixed:
//!
//! - [`TimePoint`] — monotonic host instant. Use it for anything that measures a
//!   duration (timeouts, WCET budgets, round-trip latency). Never persist it as a
//!   record of "when did this happen" — it is meaningless after a process restart.
//! - [`WallClock`] — UTC instant. Use it for anything a human or an auditor reads
//!   (evidence records, reset authorizations). Never use it to measure a duration:
//!   it can step backwards on NTP correction.
//! - [`CycleStamp`] — the host supervisory loop iteration counter. This is the join
//!   key that ties a `RuntimeContract`, a `FaultDecision` and a
//!   `PlacementProvenanceRecord` to the same moment in the machine's life.
//!
//! Mixing them is a class of bug this module exists to make impossible: there is no
//! `From<WallClock> for TimePoint` and there never should be.

use core::ops::{Add, Sub};
use serde::{Deserialize, Serialize};

/// A duration in nanoseconds. Unsigned: durations do not run backwards.
///
/// This exists instead of `core::time::Duration` so that the arithmetic below is
/// total (saturating) rather than panicking — a contract crate must not unwind.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Default, Serialize, Deserialize)]
pub struct DurationNs(pub u64);

impl DurationNs {
    /// Zero duration.
    pub const ZERO: DurationNs = DurationNs(0);

    /// Construct from whole microseconds. Saturates rather than overflowing.
    #[must_use]
    pub const fn from_micros(us: u64) -> Self {
        DurationNs(us.saturating_mul(1_000))
    }

    /// Construct from whole milliseconds. Saturates rather than overflowing.
    #[must_use]
    pub const fn from_millis(ms: u64) -> Self {
        DurationNs(ms.saturating_mul(1_000_000))
    }

    /// Construct from a floating-point millisecond count.
    ///
    /// Returns `None` for anything that is not a real, non-negative interval: NaN,
    /// either infinity, or a negative value.
    ///
    /// # Why this is not infallible
    ///
    /// The obvious convenience version clamps bad input to zero, and that is a
    /// safety-relevant bug in this system. Every consumer of a duration here compares
    /// it against a timeout — `time_since_last_valid_frame > link_timeout`,
    /// `measured_round_trip > max_round_trip`. A NaN or infinite latency clamped to
    /// zero passes *every* such check, so a link that has broken in a way that
    /// produces a garbage measurement would read as the healthiest link in the
    /// building. Refusing to produce a value forces the caller to decide, and the
    /// right decision at that boundary is a fault, not a default.
    #[must_use]
    pub fn from_millis_f64(ms: f64) -> Option<Self> {
        if !ms.is_finite() || ms < 0.0 {
            return None;
        }
        let nanos = ms * 1_000_000.0;
        if nanos >= u64::MAX as f64 {
            Some(DurationNs(u64::MAX))
        } else {
            Some(DurationNs(nanos as u64))
        }
    }

    /// Whole milliseconds, truncating.
    #[must_use]
    pub const fn as_millis(self) -> u64 {
        self.0 / 1_000_000
    }

    /// Milliseconds as a float. Lossy above ~2^53 ns (~104 days); acceptable, since
    /// every use of this is a latency or timeout on the millisecond scale.
    #[must_use]
    pub fn as_millis_f64(self) -> f64 {
        self.0 as f64 / 1_000_000.0
    }
}

impl Add for DurationNs {
    type Output = DurationNs;
    fn add(self, rhs: DurationNs) -> DurationNs {
        DurationNs(self.0.saturating_add(rhs.0))
    }
}

/// A monotonic instant, host clock. Not wall-clock; not comparable across process
/// restarts. Always derived from a single monotonic source (e.g. `Instant` on the
/// host, or the MCU's own tick counter on the firmware side — but never both mixed
/// into the same series).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub struct TimePoint {
    /// Nanoseconds since an arbitrary, process-local epoch.
    pub nanos_since_start: u64,
}

impl TimePoint {
    /// The process-local epoch itself.
    pub const START: TimePoint = TimePoint { nanos_since_start: 0 };

    /// Construct from nanoseconds since the process-local epoch.
    #[must_use]
    pub const fn from_nanos(nanos_since_start: u64) -> Self {
        TimePoint { nanos_since_start }
    }

    /// Elapsed time from `earlier` to `self`.
    ///
    /// Saturates to [`DurationNs::ZERO`] if `earlier` is actually later. A monotonic
    /// clock should make that impossible; if it happens, the correct response is a
    /// zero measurement plus a fault upstream, not a panic and not a wrapped huge
    /// number that would look like a timeout.
    #[must_use]
    pub const fn duration_since(self, earlier: TimePoint) -> DurationNs {
        DurationNs(self.nanos_since_start.saturating_sub(earlier.nanos_since_start))
    }
}

impl Add<DurationNs> for TimePoint {
    type Output = TimePoint;
    fn add(self, rhs: DurationNs) -> TimePoint {
        TimePoint { nanos_since_start: self.nanos_since_start.saturating_add(rhs.0) }
    }
}

impl Sub for TimePoint {
    type Output = DurationNs;
    fn sub(self, rhs: TimePoint) -> DurationNs {
        self.duration_since(rhs)
    }
}

/// A UTC wall-clock instant, for the human-readable and auditable record only.
///
/// Deliberately *not* usable for interval arithmetic — there is no `Sub` impl —
/// because wall-clock differences are not durations on a machine that can NTP-step.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub struct WallClock {
    /// Milliseconds since the Unix epoch, UTC.
    pub unix_millis: i64,
}

impl WallClock {
    /// Construct from milliseconds since the Unix epoch.
    #[must_use]
    pub const fn from_unix_millis(unix_millis: i64) -> Self {
        WallClock { unix_millis }
    }
}

/// Identifies one iteration of the host supervisory loop. Monotonically increasing.
/// Not a hardware DC cycle — there is no DC on this platform. This is the unit that
/// `RuntimeContract`, `FaultDecision` and `PlacementProvenanceRecord` all key off of.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Default, Serialize, Deserialize)]
pub struct CycleStamp(pub u64);

impl CycleStamp {
    /// The next cycle. Saturates at `u64::MAX`, which at any plausible loop rate is
    /// not reachable within the machine's service life.
    #[must_use]
    pub const fn next(self) -> CycleStamp {
        CycleStamp(self.0.saturating_add(1))
    }

    /// Cycles elapsed since `earlier`, saturating at zero if `earlier` is later.
    #[must_use]
    pub const fn cycles_since(self, earlier: CycleStamp) -> u64 {
        self.0.saturating_sub(earlier.0)
    }
}

/// Monotonically increasing sequence number attached to every serial frame, in both
/// directions. Lets `SerialLinkProof` detect drops (gap in sequence) and reordering
/// (sequence goes backward) without relying on frame content alone.
///
/// The MCU emits this as a `u8` on the wire (one byte of the payload header); the
/// host widens it to `u32` and tracks wraparound itself, because an 8-bit counter
/// wraps every 256 frames — far too fast to distinguish "wrapped" from "lost 256
/// frames" without host-side extension.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Default, Serialize, Deserialize)]
pub struct FrameSequence(pub u32);

/// How a newly observed frame sequence relates to the previously observed one.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum SequenceRelation {
    /// Exactly the expected successor. Healthy.
    Contiguous,
    /// Ahead of expected: `missing` frames were dropped.
    Gap {
        /// Number of frames that never arrived.
        missing: u32,
    },
    /// At or behind the previously observed sequence. Either the link reordered
    /// frames or the MCU restarted; both are faults, never benign.
    Regressed,
}

impl FrameSequence {
    /// Classify `self` (newly received) against `previous` (last accepted).
    #[must_use]
    pub const fn relate_to(self, previous: FrameSequence) -> SequenceRelation {
        if self.0 <= previous.0 {
            return SequenceRelation::Regressed;
        }
        let delta = self.0 - previous.0;
        if delta == 1 {
            SequenceRelation::Contiguous
        } else {
            SequenceRelation::Gap { missing: delta - 1 }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn duration_since_saturates_instead_of_wrapping() {
        let early = TimePoint::from_nanos(10);
        let late = TimePoint::from_nanos(100);
        assert_eq!(late.duration_since(early), DurationNs(90));
        // Backwards: zero, not a wrapped u64 that would look like a 584-year timeout.
        assert_eq!(early.duration_since(late), DurationNs::ZERO);
    }

    #[test]
    fn a_garbage_latency_is_refused_rather_than_clamped_to_a_healthy_zero() {
        // Each of these, clamped to zero, would pass every timeout comparison in the
        // system and make a broken link look perfect.
        assert_eq!(DurationNs::from_millis_f64(f64::NAN), None);
        assert_eq!(DurationNs::from_millis_f64(f64::INFINITY), None);
        assert_eq!(DurationNs::from_millis_f64(f64::NEG_INFINITY), None);
        assert_eq!(DurationNs::from_millis_f64(-5.0), None);
    }

    #[test]
    fn a_real_latency_converts() {
        assert_eq!(DurationNs::from_millis_f64(1.5), Some(DurationNs(1_500_000)));
        assert_eq!(DurationNs::from_millis_f64(0.0), Some(DurationNs::ZERO));
        assert_eq!(DurationNs::from_millis_f64(1e30), Some(DurationNs(u64::MAX)));
    }

    #[test]
    fn sequence_relation_classifies_gap_reorder_and_contiguous() {
        let prev = FrameSequence(41);
        assert_eq!(FrameSequence(42).relate_to(prev), SequenceRelation::Contiguous);
        assert_eq!(FrameSequence(45).relate_to(prev), SequenceRelation::Gap { missing: 3 });
        assert_eq!(FrameSequence(41).relate_to(prev), SequenceRelation::Regressed);
        assert_eq!(FrameSequence(7).relate_to(prev), SequenceRelation::Regressed);
    }
}
