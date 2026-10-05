//! Throughput, the way the standard counts it.
//!
//! "The highest speed the mechanics can deliver" is this project's stated goal
//! (`CLAUDE.md`), and a goal that is never measured is a hope. **IPC-9850** — the
//! assembly-equipment characterisation standard the industry quotes placement rates
//! against — counts *components per hour over a complete run*: not the inverse of the
//! fastest single cycle, not a nameplate figure, and not a number with the stoppages
//! taken out.
//!
//! That shape is what this module implements, and it has three consequences that make the
//! figures smaller and true:
//!
//! * **Every elapsed second counts**, including feeder waits, vision retries and the time
//!   a board spent clamped. A rate computed only over moving time flatters the machine and
//!   predicts a shift that never happens.
//! * **Only placements that actually happened count in the numerator.** A component the
//!   machine picked, dropped and rejected is elapsed time with no placement in it.
//! * **A window with no elapsed time has no rate.** [`Throughput::components_per_hour`]
//!   returns `None` rather than a division by zero dressed up as a very fast machine —
//!   the same rule `crate::statistics::Statistics::yield_fraction` already follows.
//!
//! # Measured, and separately predicted
//!
//! [`Throughput::measured`] folds the evidence archive: what the machine did. ⚠ This
//! machine has placed nothing under this software, so the measured figure is, correctly,
//! unavailable.
//!
//! [`Throughput::predicted`] takes a commanded duration — in practice from the `ZMC` dry
//! run, where every move is costed with a trapezoidal profile — and says what that
//! duration implies. It is labelled [`ThroughputBasis::PredictedFromCommandedMotion`] and
//! can never be mistaken for a measurement, because the two live in the same type and the
//! basis is part of it. ⚠ A predicted figure ignores everything the standard insists on
//! counting: it is an upper bound on a perfect run, useful for comparing two plans against
//! each other and for nothing else.

use smt_contract::evidence::PlacementProvenanceRecord;

use crate::statistics::Tally;

/// Where a throughput figure came from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ThroughputBasis {
    /// Folded from placement records: elapsed wall time, placements that happened.
    /// The only basis that may be quoted as this machine's rate.
    MeasuredFromArchive,
    /// Derived from commanded motion time — a dry run's trapezoidal cost.
    ///
    /// ⚠ An upper bound on a perfect run. No feeder wait, no vision retry, no stoppage,
    /// and no board handover is in it.
    PredictedFromCommandedMotion,
}

impl ThroughputBasis {
    /// Whether a figure on this basis may be reported as the machine's rate.
    #[must_use]
    pub const fn is_measurement(self) -> bool {
        matches!(self, ThroughputBasis::MeasuredFromArchive)
    }

    /// A label for the report, so the two can never be confused in print.
    #[must_use]
    pub const fn label(self) -> &'static str {
        match self {
            ThroughputBasis::MeasuredFromArchive => "measured (IPC-9850 shape: all elapsed time)",
            ThroughputBasis::PredictedFromCommandedMotion => {
                "predicted from commanded motion only — an upper bound, not a rate"
            }
        }
    }
}

/// A throughput figure with its basis attached.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Throughput {
    placed: u64,
    attempted: u64,
    elapsed_s: f64,
    basis: ThroughputBasis,
}

impl Throughput {
    /// Fold placement records into a measured rate over the window they span.
    ///
    /// The window is the span between the first and last record's wall clock, which is
    /// the only elapsed time the archive can attest to. ⚠ One record spans no time, so a
    /// single placement has no rate — which is right: one component says nothing about an
    /// hour.
    #[must_use]
    pub fn measured<'a>(records: impl IntoIterator<Item = &'a PlacementProvenanceRecord>) -> Self {
        let mut placed = 0_u64;
        let mut attempted = 0_u64;
        let mut first: Option<i64> = None;
        let mut last: Option<i64> = None;
        for r in records {
            let ms = r.at.unix_millis;
            first = Some(first.map_or(ms, |f: i64| f.min(ms)));
            last = Some(last.map_or(ms, |l: i64| l.max(ms)));
            match Tally::of(r) {
                Tally::Placed => {
                    placed += 1;
                    attempted += 1;
                }
                Tally::Aborted => attempted += 1,
                // A skip was deliberately not attempted; it is not a failure to place.
                Tally::Skipped => {}
            }
        }
        let elapsed_s = match (first, last) {
            (Some(f), Some(l)) if l > f => (l - f) as f64 / 1000.0,
            _ => 0.0,
        };
        Self { placed, attempted, elapsed_s, basis: ThroughputBasis::MeasuredFromArchive }
    }

    /// What a commanded duration implies, for `placements` placements.
    ///
    /// ⚠ Always [`ThroughputBasis::PredictedFromCommandedMotion`]. Never a measurement,
    /// however the number is later copied.
    #[must_use]
    pub fn predicted(placements: u64, commanded_s: f64) -> Self {
        Self {
            placed: placements,
            attempted: placements,
            elapsed_s: if commanded_s.is_finite() && commanded_s > 0.0 { commanded_s } else { 0.0 },
            basis: ThroughputBasis::PredictedFromCommandedMotion,
        }
    }

    /// Components placed in the window.
    #[must_use]
    pub const fn placed(&self) -> u64 {
        self.placed
    }

    /// Placements attempted — placed plus aborted, excluding deliberate skips.
    #[must_use]
    pub const fn attempted(&self) -> u64 {
        self.attempted
    }

    /// Elapsed seconds the figure is computed over.
    #[must_use]
    pub const fn elapsed_s(&self) -> f64 {
        self.elapsed_s
    }

    /// The basis.
    #[must_use]
    pub const fn basis(&self) -> ThroughputBasis {
        self.basis
    }

    /// Components per hour, or `None` when the window has no elapsed time.
    #[must_use]
    pub fn components_per_hour(&self) -> Option<f64> {
        if self.elapsed_s <= 0.0 {
            return None;
        }
        Some(self.placed as f64 * 3600.0 / self.elapsed_s)
    }

    /// Mean seconds per placed component, or `None` when nothing was placed.
    #[must_use]
    pub fn seconds_per_component(&self) -> Option<f64> {
        if self.placed == 0 || self.elapsed_s <= 0.0 {
            return None;
        }
        Some(self.elapsed_s / self.placed as f64)
    }

    /// One line for the operator report, which always names the basis.
    #[must_use]
    pub fn render(&self) -> String {
        match self.components_per_hour() {
            Some(cph) => format!(
                "{cph:.0} components/hour over {:.3} s ({} placed of {} attempted) — {}",
                self.elapsed_s,
                self.placed,
                self.attempted,
                self.basis.label()
            ),
            None => format!(
                "no rate: the window holds no elapsed time ({} placed of {} attempted) — {}",
                self.placed,
                self.attempted,
                self.basis.label()
            ),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_window_with_no_elapsed_time_has_no_rate() {
        let t = Throughput::predicted(10, 0.0);
        assert_eq!(t.components_per_hour(), None);
        assert!(t.render().contains("no rate"));
    }

    #[test]
    fn a_predicted_figure_can_never_pass_as_a_measurement() {
        let t = Throughput::predicted(100, 360.0);
        assert!(!t.basis().is_measurement());
        assert!(t.render().contains("upper bound"));
        assert!((t.components_per_hour().expect("rate") - 1000.0).abs() < 1e-9);
    }

    #[test]
    fn the_rate_counts_every_elapsed_second_not_just_the_moving_ones() {
        // 100 placements in an hour is 100/h even if the moves only took ten minutes:
        // that is the whole point of the IPC-9850 shape.
        let t = Throughput::predicted(100, 3600.0);
        assert!((t.components_per_hour().expect("rate") - 100.0).abs() < 1e-9);
        assert!((t.seconds_per_component().expect("s/c") - 36.0).abs() < 1e-9);
    }

    #[test]
    fn nothing_placed_means_no_seconds_per_component_rather_than_zero() {
        let t = Throughput::predicted(0, 3600.0);
        assert_eq!(t.seconds_per_component(), None);
        assert_eq!(t.components_per_hour(), Some(0.0));
    }

    #[test]
    fn an_empty_archive_yields_no_rate_which_is_this_machines_true_state() {
        let t = Throughput::measured(std::iter::empty());
        assert_eq!(t.components_per_hour(), None);
        assert_eq!(t.placed(), 0);
        assert!(t.basis().is_measurement());
    }
}
