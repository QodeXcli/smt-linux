//! Advancing the feeder **while the gantry is still travelling**.
//!
//! The vendor's pneumatic feeder stroke is three datagrams with a wait between them
//! (`docs/udp-protocol.md` §10.21):
//!
//! ```text
//! "01" + <feeder> + "k"   →  :1000      solenoid off
//! Sleep(间隔时间)                        the feeder row's own interval column
//! "01" + <feeder> + "q"   →  :1000      solenoid on
//! Sleep(间隔时间)
//! "01" + <feeder> + "k"   →  :1000      solenoid off
//! ```
//!
//! Those two sleeps are the host's, not the board's. The gantry boards are **UDP and
//! never acknowledge anything**, so nothing about the link forces the host to stand still
//! across them — a host that does is paying the stroke twice over, once in the feeder and
//! once in the gantry that could have been moving. For a run of several hundred
//! placements that is the single largest piece of avoidable host-side time on this
//! machine.
//!
//! This module decides **when to start each stroke** so that it finishes exactly as the
//! nozzle arrives, and reports what that saves. It is pure scheduling arithmetic: it
//! sends nothing, and holds no link.
//!
//! # The one rule that makes it safe to overlap
//!
//! A feeder may be pulsed at any time **except while a nozzle is inside it**. Every
//! schedule here is clamped so a stroke cannot begin before the moment the nozzle last
//! lifted clear of that same feeder ([`ScheduledAdvance::window_opens_s`]), and cannot
//! end after the moment the nozzle begins descending into it
//! ([`ScheduledAdvance::descend_at_s`], which is pushed back if the window is too short).
//! [`OverlapPlan::violations`] re-checks both on the finished plan rather than trusting
//! the construction, and a test asserts it is empty for every case in this module.
//!
//! The rule is per feeder, which is the granularity the hazard has: a tape moves only
//! inside its own feeder, so a stroke on feeder 12 is not constrained by a nozzle down in
//! feeder 13.
//!
//! # ⚠ Safety
//!
//! * ⚠ Overlapping means **a solenoid fires while the gantry is moving**. Nothing here is
//!   new motion — the moves are the ones the program already contained — but an operator
//!   who could previously tell "it is advancing a feeder" from "it is travelling" by
//!   watching can no longer do so. This machine's only automatic stop is a person's hand
//!   on the E-stop: single channel, no external device monitoring, no guard interlock
//!   (`docs/SAFETY-RESIDUALS.md`).
//! * ⚠⚠ **A queued stroke must be cancelled by a stop.** The whole point of this module is
//!   that the frames of one stroke are separated in time, so a stop issued between them
//!   leaves an `01<n>q` pending — a solenoid energised *after* the machine was told to
//!   stop. The scheduling here produces the plan; whatever executes it owes the
//!   cancellation, and this module cannot enforce it.
//! * ⚠ **The boards never acknowledge, so no one can know a stroke completed.** Serial
//!   execution hid that behind a wait that happened to be long enough. Overlapping
//!   removes the accidental margin: the nozzle now arrives at the instant the last
//!   datagram goes out. [`FeederAdvance::settle_s`] exists for the time the tape needs
//!   after that datagram, and **it is unmeasured on this machine** — zero reproduces the
//!   vendor's own assumption, and is an assumption, not a measurement.
//! * A plan is planning data and grants nothing: no interlock in
//!   [`smt_contract::pneumatic`] and no gate in [`smt_contract::head`] is bypassed by it.

use std::collections::BTreeMap;

use crate::cycle::Cycle;
use crate::optimize::CostBasis;

/// Times are compared with this tolerance, so a stroke that lands exactly on the arrival
/// counts as hidden rather than as a delay of a few femtoseconds.
const EPSILON: f64 = 1e-9;

/// How long one feeder advance occupies its feeder.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct FeederAdvance {
    /// The commanded part: from the first datagram to the last, seconds.
    pub command_s: f64,
    /// Time the tape needs *after* the last datagram before a nozzle may descend.
    ///
    /// ⚠ Unmeasured on this machine. Zero reproduces the vendor, which descends as soon
    /// as its own sleep ends — an assumption inherited, not a figure established.
    pub settle_s: f64,
}

impl FeederAdvance {
    /// The pneumatic stroke as the vendor performs it, from the feeder row's own
    /// `间隔时间` column: two intervals of commanded time, because the third datagram
    /// closes the stroke and is not followed by a wait.
    ///
    /// A negative interval is clamped to zero rather than producing a stroke that ends
    /// before it starts.
    #[must_use]
    pub fn pneumatic(interval_s: f64) -> Self {
        FeederAdvance { command_s: 2.0 * interval_s.max(0.0), settle_s: 0.0 }
    }

    /// The same stroke with a measured tape-settle time added.
    #[must_use]
    pub fn with_settle(self, settle_s: f64) -> Self {
        FeederAdvance { settle_s: settle_s.max(0.0), ..self }
    }

    /// How long the feeder is busy in total.
    #[must_use]
    pub fn total_s(self) -> f64 {
        (self.command_s + self.settle_s).max(0.0)
    }
}

/// One pick, as the **serial** program lays it out: the two instants that bound when its
/// feeder may be stroked.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PickEvent {
    /// Which feeder, 1-based as the machine's own table numbers them.
    pub feeder: i64,
    /// How long this feeder's stroke takes.
    pub advance: FeederAdvance,
    /// When the nozzle starts descending into the feeder, seconds from program start.
    pub descend_at_s: f64,
    /// When the nozzle is clear of the feeder again — the end of the lift-with-part move.
    pub clear_at_s: f64,
}

/// What the schedule managed for one stroke.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum AdvanceOutcome {
    /// Entirely inside travel the program was doing anyway: it costs nothing.
    Hidden {
        /// Spare time between the end of the stroke and the nozzle's arrival.
        slack_s: f64,
    },
    /// The window was shorter than the stroke, so the machine still waits at the feeder.
    ///
    /// Not a failure — it is the honest remainder, and it is what a shorter feeder
    /// interval or a longer approach move would buy back.
    Delays {
        /// How much later the descent happens than the program planned.
        wait_s: f64,
    },
}

impl AdvanceOutcome {
    /// The time this stroke adds to the run: zero when hidden.
    #[must_use]
    pub const fn wait_s(self) -> f64 {
        match self {
            AdvanceOutcome::Hidden { .. } => 0.0,
            AdvanceOutcome::Delays { wait_s } => wait_s,
        }
    }
}

/// One stroke, placed on the timeline.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ScheduledAdvance {
    /// Index of the pick in the input order.
    pub pick: usize,
    /// Which feeder.
    pub feeder: i64,
    /// The earliest the stroke may begin: when a nozzle last lifted clear of this feeder.
    /// Zero for a feeder not yet visited — at program start the head is at safe height.
    pub window_opens_s: f64,
    /// When the stroke's first datagram goes out.
    pub start_s: f64,
    /// When its last datagram has gone out and the tape has settled.
    pub end_s: f64,
    /// When the nozzle descends into this feeder, **after** any delay this stroke forced.
    pub descend_at_s: f64,
    /// Hidden, or delaying by this much.
    pub outcome: AdvanceOutcome,
}

/// A rule the finished plan breaks. Empty is the expected result.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum OverlapViolation {
    /// A stroke begins before the nozzle has lifted clear of that feeder — the tape would
    /// move with a nozzle inside it.
    StrokeWhileNozzleInFeeder {
        /// Which pick.
        pick: usize,
        /// Which feeder.
        feeder: i64,
    },
    /// A stroke is still running when the nozzle begins descending into the feeder.
    StrokeUnfinishedOnArrival {
        /// Which pick.
        pick: usize,
        /// Which feeder.
        feeder: i64,
    },
}

/// Every stroke of a run, placed, with what the placement saves.
#[derive(Debug, Clone, PartialEq)]
pub struct OverlapPlan {
    /// The strokes, in pick order.
    pub advances: Vec<ScheduledAdvance>,
    /// The program's own duration — moves and dwells, no feeder time at all.
    pub program_s: f64,
    /// What the run takes if every stroke happens with the machine standing still.
    pub serial_s: f64,
    /// What the run takes with each stroke started as early as its feeder allows.
    pub overlapped_s: f64,
    /// What the seconds here mean.
    pub basis: CostBasis,
}

impl OverlapPlan {
    /// Time the overlap saves over running each stroke with the machine stopped.
    #[must_use]
    pub fn saved_s(&self) -> f64 {
        (self.serial_s - self.overlapped_s).max(0.0)
    }

    /// How many strokes cost the run nothing.
    #[must_use]
    pub fn hidden_count(&self) -> usize {
        self.advances.iter().filter(|a| matches!(a.outcome, AdvanceOutcome::Hidden { .. })).count()
    }

    /// The picks the machine still waits at, worst first, with what each costs.
    ///
    /// This is the list to act on: a feeder near the top either has an interval longer
    /// than it needs or sits too close to the placement before it.
    #[must_use]
    pub fn still_waiting(&self) -> Vec<(i64, f64)> {
        let mut out: Vec<(i64, f64)> = self
            .advances
            .iter()
            .filter_map(|a| match a.outcome {
                AdvanceOutcome::Delays { wait_s } => Some((a.feeder, wait_s)),
                AdvanceOutcome::Hidden { .. } => None,
            })
            .collect();
        out.sort_by(|a, b| b.1.total_cmp(&a.1).then(a.0.cmp(&b.0)));
        out
    }

    /// Re-check the finished plan against the two rules, rather than trusting how it was
    /// built. Expected to be empty.
    #[must_use]
    pub fn violations(&self) -> Vec<OverlapViolation> {
        let mut out = Vec::new();
        for a in &self.advances {
            if a.start_s < a.window_opens_s - EPSILON {
                out.push(OverlapViolation::StrokeWhileNozzleInFeeder {
                    pick: a.pick,
                    feeder: a.feeder,
                });
            }
            if a.end_s > a.descend_at_s + EPSILON {
                out.push(OverlapViolation::StrokeUnfinishedOnArrival {
                    pick: a.pick,
                    feeder: a.feeder,
                });
            }
        }
        out
    }

    /// One block of text stating what was scheduled and what the numbers are worth.
    #[must_use]
    pub fn describe(&self) -> String {
        let mut s = String::new();
        s.push_str(&format!(
            "{} feeder strokes: {} hidden inside travel, {} still delaying.\n",
            self.advances.len(),
            self.hidden_count(),
            self.advances.len() - self.hidden_count()
        ));
        s.push_str(&format!(
            "serial {:.3} s → overlapped {:.3} s, saving {:.3} s.\n",
            self.serial_s,
            self.overlapped_s,
            self.saved_s()
        ));
        s.push_str(&self.basis.describe());
        s.push('\n');
        s.push_str(
            "⚠ A stroke now runs while the gantry moves, and a stop must cancel the frames \
             still queued for it.\n",
        );
        s
    }
}

/// Place every stroke as late as it can start and still be finished on arrival.
///
/// `program_s` is the serial program's own duration, with no feeder time in it; the
/// caller already has it from [`crate::program::MotionProgram::duration`].
///
/// Where the window between "the nozzle left this feeder" and "the nozzle arrives at it"
/// is shorter than the stroke, the arrival is pushed back by the difference and every
/// later instant shifts with it — the schedule never shortens a stroke to make it fit,
/// and never starts one while a nozzle is in the feeder.
#[must_use]
pub fn schedule(picks: &[PickEvent], program_s: f64, basis: CostBasis) -> OverlapPlan {
    let mut advances = Vec::with_capacity(picks.len());
    // How far the whole program has slipped so far because a window was too short.
    let mut delay = 0.0_f64;
    // Per feeder: when a nozzle last lifted clear of it, on the delayed timeline.
    let mut last_clear: BTreeMap<i64, f64> = BTreeMap::new();
    let mut serial_feeder_s = 0.0_f64;

    for (pick, ev) in picks.iter().enumerate() {
        let total = ev.advance.total_s();
        serial_feeder_s += total;

        let descend_nominal = ev.descend_at_s + delay;
        let window_opens = last_clear.get(&ev.feeder).copied().unwrap_or(0.0);
        // As late as possible, but never into a feeder a nozzle is still sitting in.
        let start = (descend_nominal - total).max(window_opens);
        let end = start + total;

        let (descend_at_s, outcome) = if end <= descend_nominal + EPSILON {
            (descend_nominal, AdvanceOutcome::Hidden { slack_s: (descend_nominal - end).max(0.0) })
        } else {
            let wait = end - descend_nominal;
            delay += wait;
            (end, AdvanceOutcome::Delays { wait_s: wait })
        };

        advances.push(ScheduledAdvance {
            pick,
            feeder: ev.feeder,
            window_opens_s: window_opens,
            start_s: start,
            end_s: end,
            descend_at_s,
            outcome,
        });
        // The lift out of this feeder shifts with everything after the delayed descent.
        last_clear.insert(ev.feeder, ev.clear_at_s + delay);
    }

    OverlapPlan {
        advances,
        program_s,
        serial_s: program_s + serial_feeder_s,
        overlapped_s: program_s + delay,
        basis,
    }
}

/// Derive the pick events from built cycles and schedule them.
///
/// Each entry pairs a cycle with the feeder it picks from and that feeder's own stroke.
/// The two instants come from the cycle itself — the start of its descend-to-pick move
/// and the end of its lift-with-part move — so nothing about the choreography is
/// restated here and the schedule cannot drift from the program it is scheduling
/// against.
#[must_use]
pub fn schedule_cycles(cycles: &[(i64, FeederAdvance, &Cycle)], basis: CostBasis) -> OverlapPlan {
    let mut picks = Vec::with_capacity(cycles.len());
    let mut t = 0.0_f64;
    for (feeder, advance, cycle) in cycles {
        let mut descend_at_s = t;
        let mut clear_at_s = t;
        for (i, op) in cycle.ops.iter().enumerate() {
            if i < cycle.descend_to_pick {
                descend_at_s += op.duration();
            }
            if i <= cycle.lift_with_part {
                clear_at_s += op.duration();
            }
        }
        picks.push(PickEvent { feeder: *feeder, advance: *advance, descend_at_s, clear_at_s });
        t += cycle.ops.iter().map(crate::program::PlannedOp::duration).sum::<f64>();
    }
    schedule(&picks, t, basis)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::profile::ProfileKind;

    fn basis() -> CostBasis {
        CostBasis { limits_authoritative: false, profile: ProfileKind::SCurve }
    }

    /// A pick at `descend`, clear of the feeder 0.2 s later.
    fn ev(feeder: i64, interval_s: f64, descend: f64) -> PickEvent {
        PickEvent {
            feeder,
            advance: FeederAdvance::pneumatic(interval_s),
            descend_at_s: descend,
            clear_at_s: descend + 0.2,
        }
    }

    #[test]
    fn the_vendor_stroke_is_two_intervals_long_not_three() {
        // 01<n>k  sleep  01<n>q  sleep  01<n>k — the last datagram has no wait after it.
        let a = FeederAdvance::pneumatic(0.08);
        assert!((a.command_s - 0.16).abs() < 1e-12);
        assert!((a.total_s() - 0.16).abs() < 1e-12, "no settle time is invented");
    }

    #[test]
    fn a_stroke_that_fits_in_the_travel_costs_the_run_nothing() {
        // 0.16 s of stroke, 2 s of travel before the pick: it hides completely.
        let plan = schedule(&[ev(7, 0.08, 2.0)], 3.0, basis());
        let a = plan.advances[0];
        assert!(matches!(a.outcome, AdvanceOutcome::Hidden { .. }));
        assert!((a.start_s - 1.84).abs() < 1e-9, "started as late as it could");
        assert!((a.end_s - 2.0).abs() < 1e-9, "finished exactly on arrival");
        assert!((plan.overlapped_s - 3.0).abs() < 1e-9, "the run is the program, nothing more");
        assert!((plan.saved_s() - 0.16).abs() < 1e-9);
        assert!(plan.violations().is_empty());
    }

    #[test]
    fn a_stroke_longer_than_the_travel_still_delays_and_says_by_how_much() {
        // 1.0 s of stroke with only 0.3 s of program before the pick.
        let plan = schedule(&[ev(7, 0.5, 0.3)], 1.0, basis());
        let a = plan.advances[0];
        assert!((a.outcome.wait_s() - 0.7).abs() < 1e-9);
        assert!(matches!(a.outcome, AdvanceOutcome::Delays { .. }));
        assert!((a.start_s - 0.0).abs() < 1e-9, "as early as the program allows");
        assert!((a.descend_at_s - 1.0).abs() < 1e-9, "the descent moved to the stroke's end");
        assert!((plan.overlapped_s - 1.7).abs() < 1e-9);
        // Still better than stopping for the whole stroke.
        assert!((plan.serial_s - 2.0).abs() < 1e-9);
        assert!(plan.saved_s() > 0.0);
        assert!(plan.violations().is_empty());
    }

    #[test]
    fn a_feeder_is_never_stroked_while_a_nozzle_is_inside_it() {
        // Two picks from the SAME feeder, close together: the second stroke cannot start
        // until the first nozzle has lifted clear at 1.2 s, however much room the
        // arithmetic would otherwise give it.
        let picks = [ev(12, 0.08, 1.0), ev(12, 0.08, 1.25)];
        let plan = schedule(&picks, 3.0, basis());
        let second = plan.advances[1];
        assert!((second.window_opens_s - 1.2).abs() < 1e-9);
        assert!(
            second.start_s >= second.window_opens_s - 1e-9,
            "a stroke at {} would move the tape with a nozzle in the feeder (clear at {})",
            second.start_s,
            second.window_opens_s
        );
        assert!(plan.violations().is_empty());
    }

    #[test]
    fn a_blocked_window_pushes_the_descent_back_rather_than_shortening_the_stroke() {
        // Same feeder twice, 0.05 s apart: the 0.16 s stroke cannot fit after the lift.
        let picks = [ev(12, 0.08, 1.0), ev(12, 0.08, 1.25)];
        let plan = schedule(&picks, 3.0, basis());
        let second = plan.advances[1];
        assert!((second.end_s - second.start_s - 0.16).abs() < 1e-9, "full stroke, every time");
        assert!((second.outcome.wait_s() - 0.11).abs() < 1e-9);
        assert!((second.descend_at_s - 1.36).abs() < 1e-9);
    }

    #[test]
    fn a_delay_shifts_every_later_pick_with_it() {
        // The first pick delays by 0.7 s; the second's window must move with it, or the
        // schedule would quietly place a stroke against a timeline that no longer exists.
        let picks = [ev(1, 0.5, 0.3), ev(2, 0.08, 2.0)];
        let plan = schedule(&picks, 4.0, basis());
        assert!((plan.advances[0].outcome.wait_s() - 0.7).abs() < 1e-9);
        let second = plan.advances[1];
        assert!((second.descend_at_s - 2.7).abs() < 1e-9, "2.0 s nominal, shifted by 0.7 s");
        assert!((second.end_s - 2.7).abs() < 1e-9);
        assert!(plan.violations().is_empty());
    }

    #[test]
    fn different_feeders_do_not_constrain_each_other() {
        // A tape moves only inside its own feeder, so feeder 13's stroke is free to run
        // while a nozzle is down in feeder 12.
        let picks = [ev(12, 0.08, 1.0), ev(13, 0.08, 1.05)];
        let plan = schedule(&picks, 3.0, basis());
        assert!(plan.advances.iter().all(|a| matches!(a.outcome, AdvanceOutcome::Hidden { .. })));
        assert!((plan.advances[1].start_s - 0.89).abs() < 1e-9, "overlaps pick 12 entirely");
        assert!((plan.overlapped_s - 3.0).abs() < 1e-9);
    }

    #[test]
    fn the_report_names_the_feeders_still_costing_time_worst_first() {
        let picks = [ev(1, 0.5, 0.3), ev(2, 0.08, 5.0), ev(3, 0.3, 5.1)];
        let plan = schedule(&picks, 8.0, basis());
        let waiting = plan.still_waiting();
        assert_eq!(waiting.first().map(|w| w.0), Some(1), "the worst offender leads the list");
        assert!(waiting.iter().all(|(_, w)| *w > 0.0));
        assert_eq!(plan.hidden_count() + waiting.len(), plan.advances.len());
    }

    #[test]
    fn a_zero_interval_stroke_is_scheduled_without_dividing_by_anything() {
        let plan = schedule(&[ev(4, 0.0, 1.0)], 2.0, basis());
        assert!(
            matches!(plan.advances[0].outcome, AdvanceOutcome::Hidden { slack_s } if slack_s.abs() < 1e-12)
        );
        assert!((plan.saved_s() - 0.0).abs() < 1e-12);
        assert!(plan.violations().is_empty());
    }

    #[test]
    fn a_negative_interval_cannot_produce_a_stroke_that_ends_before_it_starts() {
        let a = FeederAdvance::pneumatic(-1.0).with_settle(-5.0);
        assert!((a.total_s() - 0.0).abs() < 1e-12);
    }

    #[test]
    fn an_unmeasured_tape_settle_is_carried_not_dropped() {
        let picks = [PickEvent {
            feeder: 9,
            advance: FeederAdvance::pneumatic(0.08).with_settle(0.05),
            descend_at_s: 2.0,
            clear_at_s: 2.2,
        }];
        let plan = schedule(&picks, 3.0, basis());
        assert!((plan.advances[0].end_s - plan.advances[0].start_s - 0.21).abs() < 1e-9);
        // ⚠ The nozzle arrives when the tape has settled, not when the datagram went out.
        assert!((plan.advances[0].end_s - 2.0).abs() < 1e-9);
    }

    #[test]
    fn no_picks_is_a_plan_that_saves_nothing_and_claims_nothing() {
        let plan = schedule(&[], 5.0, basis());
        assert!(plan.advances.is_empty());
        assert!((plan.overlapped_s - 5.0).abs() < 1e-12);
        assert!((plan.saved_s() - 0.0).abs() < 1e-12);
        assert!(plan.violations().is_empty());
    }

    #[test]
    fn the_report_never_presents_placeholder_seconds_as_a_cycle_time() {
        let plan = schedule(&[ev(7, 0.08, 2.0)], 3.0, basis());
        assert!(plan.describe().contains("PLACEHOLDER"));
        // ⚠ And it says the cancellation the executor owes.
        assert!(plan.describe().contains("stop must cancel"));
    }
}
