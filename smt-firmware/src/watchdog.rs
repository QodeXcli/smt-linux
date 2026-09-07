//! Communications watchdog — the firmware's independent local stop.
//!
//! # ⚠ This is the last line of defence, and it is still software
//!
//! The machine's E-stop works and cuts motor power (`smt_contract::safety_state`), but it
//! needs a person to press it. If the host crashes, hangs, or the cable is pulled,
//! nothing on the host side will stop the gantry *by itself*. The one thing that can is
//! this watchdog: the firmware independently
//! tracks how long it has been since a valid host frame, and once that exceeds the
//! deadline it calls [`crate::hal::Hardware::disable_drives`] on its own, without
//! waiting to be told.
//!
//! But it is software, on the same MCU that might itself have hung, and it cannot save a
//! situation where the MCU is the thing that failed. It narrows the danger; it does not
//! remove it. The fitted E-stop *does* cut drive power independently of this chip, which
//! is why it remains the machine's real last line — but only while someone is watching.
//! This file exists to make the automatic guarantee's weakness explicit rather than to
//! pretend the watchdog is equivalent to the button.
//!
//! The host side has a matching timeout (`smt_link`), but the two are independent: the
//! host's tells the *host* the link is dead; this one makes the *machine* stop. Neither
//! depends on the other, which is the point — either can fail without disarming the
//! other.

/// The watchdog's state.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WatchdogState {
    /// A valid frame arrived recently enough; motion is permitted to continue.
    Alive,
    /// The deadline has passed with no valid frame. A local stop has been demanded.
    /// Latched: it does not clear itself when frames resume (Axiom A3 — a healthy link
    /// is not, by itself, permission to move again).
    TrippedLocalStop {
        /// Ticks since the last valid frame at the moment it tripped.
        silent_for: u64,
    },
}

impl WatchdogState {
    /// Whether motion may proceed in this state.
    #[must_use]
    pub const fn permits_motion(self) -> bool {
        matches!(self, WatchdogState::Alive)
    }
}

/// The communications watchdog.
#[derive(Debug, Clone)]
pub struct Watchdog {
    deadline_ticks: u64,
    last_valid_frame_at: Option<u64>,
    tripped: bool,
}

impl Watchdog {
    /// A watchdog that trips after `deadline_ticks` with no valid frame.
    ///
    /// Starts **un-fed**: with no frame ever seen, the first `poll` past the deadline
    /// from power-on trips. That is deliberate — a machine that boots and never hears
    /// from the host should not sit with drives live indefinitely.
    #[must_use]
    pub fn new(deadline_ticks: u64) -> Self {
        Watchdog { deadline_ticks, last_valid_frame_at: None, tripped: false }
    }

    /// Record that a valid host frame arrived at `now`.
    ///
    /// Feeding the watchdog does **not** clear a trip: once tripped, only an explicit,
    /// authorised rearm ([`Watchdog::rearm`]) restores it, mirroring reset ≠ fault-clear.
    pub fn feed(&mut self, now: u64) {
        self.last_valid_frame_at = Some(now);
    }

    /// Evaluate the watchdog at `now`. Returns the state; when it transitions to
    /// tripped, the caller must call `disable_drives`.
    pub fn poll(&mut self, now: u64) -> WatchdogState {
        if self.tripped {
            return WatchdogState::TrippedLocalStop { silent_for: self.silent_for(now) };
        }
        let silent = self.silent_for(now);
        if silent > self.deadline_ticks {
            self.tripped = true;
            return WatchdogState::TrippedLocalStop { silent_for: silent };
        }
        WatchdogState::Alive
    }

    /// Ticks since the last valid frame, or since power-on if none has been seen.
    fn silent_for(&self, now: u64) -> u64 {
        match self.last_valid_frame_at {
            Some(at) => now.saturating_sub(at),
            // Never fed: measure from tick 0, so a boot with no host trips on schedule.
            None => now,
        }
    }

    /// Clear a trip after an authorised rearm. Requires that the link is currently
    /// healthy (a frame within the deadline), so a rearm cannot be issued into a still-
    /// dead link.
    ///
    /// Returns `true` if the watchdog is now alive. This is intentionally the only way
    /// out of a trip, and it does not by itself re-enable motion — that is a supervisory
    /// decision on the host, after the machine-state guards.
    pub fn rearm(&mut self, now: u64) -> bool {
        if self.silent_for(now) > self.deadline_ticks {
            return false;
        }
        self.tripped = false;
        true
    }

    /// Whether the watchdog is currently tripped.
    #[must_use]
    pub fn is_tripped(&self) -> bool {
        self.tripped
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn it_stays_alive_while_fed_within_the_deadline() {
        let mut wd = Watchdog::new(1000);
        wd.feed(0);
        assert_eq!(wd.poll(500), WatchdogState::Alive);
        wd.feed(500);
        assert_eq!(wd.poll(1400), WatchdogState::Alive);
    }

    #[test]
    fn it_trips_when_the_host_goes_silent() {
        let mut wd = Watchdog::new(1000);
        wd.feed(0);
        let state = wd.poll(1001);
        assert!(matches!(state, WatchdogState::TrippedLocalStop { .. }));
        assert!(!state.permits_motion());
    }

    #[test]
    fn a_boot_with_no_host_trips_on_schedule() {
        // Never fed: from power-on, once the deadline passes, it trips. A machine that
        // never hears from the host must not sit with drives live.
        let mut wd = Watchdog::new(1000);
        assert_eq!(wd.poll(999), WatchdogState::Alive);
        assert!(matches!(wd.poll(1001), WatchdogState::TrippedLocalStop { .. }));
    }

    #[test]
    fn a_backwards_tick_disarms_the_watchdog_which_is_why_now_ticks_must_not_wrap() {
        // ⚠ This test pins a HAL requirement, not desired watchdog behaviour. The
        // watchdog cannot defend itself against a clock that runs backwards: with
        // `saturating_sub`, a `now` below the last feed reports zero silence forever.
        //
        // This is exactly what a 32-bit hardware counter returned zero-extended does at
        // every wrap, so `Hardware::now_ticks` is specified to extend such a counter to a
        // true 64 bits. If this test ever starts failing, someone has "fixed" the
        // watchdog to paper over a broken clock — fix the clock instead.
        let mut wd = Watchdog::new(1000);
        wd.feed(4_000_000_000);
        assert_eq!(wd.silent_for(12), 0, "a backwards tick reads as no silence at all");
        assert_eq!(
            wd.poll(12),
            WatchdogState::Alive,
            "the watchdog cannot trip on a clock that went backwards"
        );
    }

    #[test]
    fn resuming_frames_does_not_clear_a_trip_by_itself() {
        // Axiom A3 on the MCU: a healthy link is not permission to move again.
        let mut wd = Watchdog::new(1000);
        wd.feed(0);
        assert!(!wd.poll(2000).permits_motion());
        wd.feed(2000); // frames are back
        assert!(wd.is_tripped(), "feeding must not silently clear the trip");
        assert!(matches!(wd.poll(2000), WatchdogState::TrippedLocalStop { .. }));
    }

    #[test]
    fn an_authorised_rearm_clears_the_trip_only_when_the_link_is_healthy() {
        let mut wd = Watchdog::new(1000);
        wd.feed(0);
        wd.poll(2000); // trip
        assert!(!wd.rearm(2000), "cannot rearm into a still-dead link");
        wd.feed(2000);
        assert!(wd.rearm(2000), "rearm succeeds once a fresh frame is in");
        assert_eq!(wd.poll(2000), WatchdogState::Alive);
    }
}
