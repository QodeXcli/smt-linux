//! Monotonic time source, abstracted for testability.
//!
//! `smt-contract` deliberately owns no clock — it is pure. The link is where real time
//! enters: round-trip latency and link timeouts are measured, and Axiom A4 wants those
//! measured against a monotonic source, never wall-clock. So the link takes a
//! [`MonotonicClock`], and the tests drive a [`ManualClock`] to make timing exact and
//! reproducible instead of sleeping.

use smt_contract::time::TimePoint;

/// A source of monotonic instants.
///
/// The only requirement is that successive calls never go backwards. [`StdClock`] uses
/// the host's `Instant`; firmware would implement this over its own tick counter.
pub trait MonotonicClock {
    /// The current monotonic instant.
    fn now(&self) -> TimePoint;
}

/// A clock backed by `std::time::Instant`.
#[derive(Debug, Clone)]
pub struct StdClock {
    origin: std::time::Instant,
}

impl Default for StdClock {
    fn default() -> Self {
        StdClock { origin: std::time::Instant::now() }
    }
}

impl StdClock {
    /// A clock whose epoch is now.
    #[must_use]
    pub fn new() -> Self {
        StdClock::default()
    }
}

impl MonotonicClock for StdClock {
    fn now(&self) -> TimePoint {
        // Instant is monotonic by contract; elapsed nanos saturate into u64, which does
        // not overflow within any realistic uptime.
        let nanos = self.origin.elapsed().as_nanos();
        TimePoint::from_nanos(u64::try_from(nanos).unwrap_or(u64::MAX))
    }
}

/// A clock the caller advances by hand. Test-only in spirit, but not `#[cfg(test)]` so
/// integration tests in other crates can use it.
///
/// The time is held behind an `Rc<Cell>` so that a clone shares the same clock: handing
/// the link `clock.clone()` and then advancing the original must move the link's clock
/// too. A derived `Clone` over a bare `Cell` would copy the value and silently
/// desynchronise the two.
#[derive(Debug, Clone)]
pub struct ManualClock {
    nanos: std::rc::Rc<std::cell::Cell<u64>>,
}

impl ManualClock {
    /// A manual clock starting at `TimePoint::START`.
    #[must_use]
    pub fn new() -> Self {
        ManualClock { nanos: std::rc::Rc::new(std::cell::Cell::new(0)) }
    }

    /// Advance the clock by `millis`. Visible through every clone of this clock.
    pub fn advance_millis(&self, millis: u64) {
        self.nanos.set(self.nanos.get().saturating_add(millis.saturating_mul(1_000_000)));
    }
}

impl Default for ManualClock {
    fn default() -> Self {
        ManualClock::new()
    }
}

impl MonotonicClock for ManualClock {
    fn now(&self) -> TimePoint {
        TimePoint::from_nanos(self.nanos.get())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_manual_clock_advances_only_when_told() {
        let c = ManualClock::new();
        assert_eq!(c.now(), TimePoint::START);
        c.advance_millis(5);
        assert_eq!(c.now().nanos_since_start, 5_000_000);
        c.advance_millis(3);
        assert_eq!(c.now().nanos_since_start, 8_000_000);
    }

    #[test]
    fn a_cloned_manual_clock_shares_time_with_its_origin() {
        let a = ManualClock::new();
        let b = a.clone();
        a.advance_millis(7);
        assert_eq!(b.now().nanos_since_start, 7_000_000, "a clone must see the advance");
    }

    #[test]
    fn a_std_clock_does_not_go_backwards() {
        let c = StdClock::new();
        let a = c.now();
        let b = c.now();
        assert!(b >= a);
    }
}
