//! 数据分析 — production statistics, computed from the evidence archive.
//!
//! The vendor software has a data-analysis page (`docs/VENDOR-APP-FEATURES.md` §3.9) and
//! the rewrite had nothing. That matters more here than it would elsewhere, because
//! Axiom A7 already makes every placement write a
//! [`smt_contract::evidence::PlacementProvenanceRecord`]: the numbers an operator wants —
//! what was placed, what was not, which lane and which head are costing the shift — are
//! already in the archive and nobody could see them.
//!
//! # Derived, never accumulated
//!
//! Every figure here is a **fold over records**, not a counter incremented as the machine
//! runs. A counter drifts: it is incremented in one code path and forgotten in another,
//! and by the end of a shift it disagrees with the archive with no way to tell which is
//! right. Folding means the statistics cannot disagree with the evidence, because they
//! *are* the evidence, and it means a report can be recomputed for any window after the
//! fact — including from an archive replayed on another machine (A0).
//!
//! # What it will not claim
//!
//! * A **yield** figure is only offered when something was actually attempted;
//!   [`Statistics::yield_fraction`] returns `None` for an empty window rather than 0 % or
//!   100 %, both of which are lies about a machine that did nothing.
//! * A **placement accuracy** figure is computed only over records whose
//!   [`smt_contract::evidence::ResultError`] was actually determined. Averaging in the
//!   ones recorded as `NotDetermined` as though they were zero error would make a machine
//!   look more accurate the more often it failed to measure itself.
//!
//! # ⚠ Safety
//!
//! Statistics are read-only and command nothing. They are listed with a `⚠` only to say
//! what they are *not*: a rising fault count is a thing to look at, not an interlock. This
//! machine's only automatic stop is a person's hand on the E-stop — single channel, no
//! external device monitoring, no guard interlock (`docs/SAFETY-RESIDUALS.md`).

use std::collections::BTreeMap;

use smt_contract::evidence::{ErrorSource, PlacementOutcome, PlacementProvenanceRecord};
use smt_contract::fault::FaultCode;

/// How a placement ended, collapsed to the three things a shift report counts.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Tally {
    /// The component went onto the board.
    Placed,
    /// The attempt was abandoned by a fault.
    Aborted,
    /// Deliberately not attempted.
    Skipped,
}

impl Tally {
    /// Classify a record.
    #[must_use]
    pub const fn of(record: &PlacementProvenanceRecord) -> Self {
        match record.outcome {
            PlacementOutcome::Placed => Tally::Placed,
            PlacementOutcome::Aborted { .. } => Tally::Aborted,
            PlacementOutcome::Skipped { .. } => Tally::Skipped,
        }
    }
}

/// Counts for one thing — the whole window, or one designator.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Counts {
    /// Placed.
    pub placed: usize,
    /// Aborted by a fault.
    pub aborted: usize,
    /// Deliberately skipped.
    pub skipped: usize,
}

impl Counts {
    /// Everything counted.
    #[must_use]
    pub const fn total(self) -> usize {
        self.placed + self.aborted + self.skipped
    }

    /// Everything the machine actually tried to do.
    ///
    /// Skipped placements are excluded: a program that deliberately does not fit a
    /// component is not a machine that failed to place it, and counting them as either
    /// success or failure makes the yield figure meaningless.
    #[must_use]
    pub const fn attempted(self) -> usize {
        self.placed + self.aborted
    }

    fn add(&mut self, tally: Tally) {
        match tally {
            Tally::Placed => self.placed += 1,
            Tally::Aborted => self.aborted += 1,
            Tally::Skipped => self.skipped += 1,
        }
    }
}

/// Placement accuracy over the records that actually measured it.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AccuracySummary {
    /// How many records carried a determined error.
    pub sampled: usize,
    /// Mean magnitude of the XY error, millimetres.
    pub mean_mm: f64,
    /// Worst single XY error, millimetres.
    pub max_mm: f64,
}

/// A production report over a window of records.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct Statistics {
    /// Counts over the whole window.
    pub totals: Counts,
    /// Counts per board serial, so a bad board stands out from a bad shift.
    pub by_board: BTreeMap<String, Counts>,
    /// Counts per reference designator, which is how a recurring failure at one position
    /// on the board becomes visible.
    pub by_designator: BTreeMap<String, Counts>,
    /// Counts per feeder slot. A lane whose aborts climb through a shift is a feeder to
    /// re-teach or a tape to re-seat, and it is invisible in a per-board total.
    pub by_feeder: BTreeMap<u8, Counts>,
    /// Counts per nozzle. A worn or chipped nozzle shows up here and nowhere else.
    pub by_nozzle: BTreeMap<u16, Counts>,
    /// How many times each fault aborted a placement, most-frequent-first when displayed.
    pub aborts_by_fault: BTreeMap<FaultCode, usize>,
    /// Designators that needed more than one attempt, with the highest attempt number
    /// reached.
    ///
    /// A re-pick after a dropped component gets its own record with attempt 2, so this
    /// falls out of the archive with nothing extra recorded.
    pub retries: BTreeMap<String, u16>,
}

impl Statistics {
    /// Fold a window of records into a report.
    #[must_use]
    pub fn from_records<'a>(
        records: impl IntoIterator<Item = &'a PlacementProvenanceRecord>,
    ) -> Self {
        let mut s = Statistics::default();
        for r in records {
            let tally = Tally::of(r);
            s.totals.add(tally);
            let board = r.placement_id.board_serial.as_str().to_owned();
            let designator = r.placement_id.designator.as_str().to_owned();
            s.by_board.entry(board).or_default().add(tally);
            s.by_designator.entry(designator.clone()).or_default().add(tally);
            s.by_feeder.entry(r.motion.feeder_slot).or_default().add(tally);
            s.by_nozzle.entry(r.motion.nozzle).or_default().add(tally);
            if let PlacementOutcome::Aborted { code, .. } = r.outcome {
                *s.aborts_by_fault.entry(code).or_default() += 1;
            }
            let attempt = r.placement_id.attempt;
            if attempt > 1 {
                let slot = s.retries.entry(designator).or_default();
                *slot = (*slot).max(attempt);
            }
        }
        s
    }

    /// Placed divided by attempted.
    ///
    /// ⚠ `None` when nothing was attempted. A machine that did nothing has no yield, and
    /// reporting 0 % or 100 % for it would be a number somebody acts on.
    #[must_use]
    pub fn yield_fraction(&self) -> Option<f64> {
        let attempted = self.totals.attempted();
        if attempted == 0 {
            return None;
        }
        #[allow(clippy::cast_precision_loss)]
        Some(self.totals.placed as f64 / attempted as f64)
    }

    /// The fault that aborted the most placements, and how many.
    ///
    /// Ties break on the lower fault number, so the answer is stable across runs rather
    /// than depending on map iteration order.
    #[must_use]
    pub fn worst_fault(&self) -> Option<(FaultCode, usize)> {
        self.aborts_by_fault
            .iter()
            .max_by_key(|(code, count)| (**count, std::cmp::Reverse(code.number())))
            .map(|(code, count)| (*code, *count))
    }

    /// The feeder slot with the most aborts, and how many. Ties break on the lower slot
    /// number so the answer is stable.
    #[must_use]
    pub fn worst_feeder(&self) -> Option<(u8, usize)> {
        self.by_feeder
            .iter()
            .filter(|(_, c)| c.aborted > 0)
            .max_by_key(|(slot, c)| (c.aborted, std::cmp::Reverse(**slot)))
            .map(|(slot, c)| (*slot, c.aborted))
    }

    /// The nozzle with the most aborts, and how many.
    #[must_use]
    pub fn worst_nozzle(&self) -> Option<(u16, usize)> {
        self.by_nozzle
            .iter()
            .filter(|(_, c)| c.aborted > 0)
            .max_by_key(|(nozzle, c)| (c.aborted, std::cmp::Reverse(**nozzle)))
            .map(|(nozzle, c)| (*nozzle, c.aborted))
    }

    /// Designators whose attempts ended in an abort more often than `threshold`, with
    /// their abort counts. Ordered by designator so the list is stable.
    ///
    /// This is the list an operator acts on: a feeder to re-teach, a nozzle to change.
    #[must_use]
    pub fn problem_designators(&self, threshold: usize) -> Vec<(String, usize)> {
        self.by_designator
            .iter()
            .filter(|(_, c)| c.aborted > threshold)
            .map(|(d, c)| (d.clone(), c.aborted))
            .collect()
    }
}

/// Summarise placement accuracy over the records that determined it.
///
/// ⚠ Returns `None` when no record in the window carried a determined error. Averaging
/// undetermined errors in as zero would make the machine look *more* accurate the more
/// often it failed to measure itself, which is the exact opposite of what the number is
/// for.
#[must_use]
pub fn accuracy<'a>(
    records: impl IntoIterator<Item = &'a PlacementProvenanceRecord>,
) -> Option<AccuracySummary> {
    let mut sampled = 0_usize;
    let mut sum = 0.0_f64;
    let mut max = 0.0_f64;
    for r in records {
        if r.result_error.source == ErrorSource::NotDetermined {
            continue;
        }
        let (Some(x), Some(y)) = (r.result_error.x_mm, r.result_error.y_mm) else {
            continue;
        };
        let magnitude = x.hypot(y);
        if !magnitude.is_finite() {
            continue;
        }
        sampled += 1;
        sum += magnitude;
        max = max.max(magnitude);
    }
    if sampled == 0 {
        return None;
    }
    #[allow(clippy::cast_precision_loss)]
    let mean = sum / sampled as f64;
    Some(AccuracySummary { sampled, mean_mm: mean, max_mm: max })
}

#[cfg(test)]
mod tests {
    use super::*;
    use smt_contract::evidence::{
        AxisSetpoint, BuildHash, CalibrationHash, ContentHash, ErrorSource, HardwareIdentityHash,
        MotionRecord, PlacementId, ProfileHash, ProvenanceIdentity, ResultError,
    };
    use smt_contract::fault::FaultSubject;
    use smt_contract::physical_parameter::{AxisId, Identifier, Unit};
    use smt_contract::time::{CycleStamp, DurationNs, WallClock};
    use std::collections::BTreeSet;

    fn hash(byte: u8) -> ContentHash {
        ContentHash([byte; 32])
    }

    #[allow(clippy::too_many_arguments)]
    fn record_from(
        board: &str,
        designator: &str,
        attempt: u16,
        feeder_slot: u8,
        nozzle: u16,
        outcome: PlacementOutcome,
    ) -> PlacementProvenanceRecord {
        PlacementProvenanceRecord {
            placement_id: PlacementId {
                board_serial: Identifier(board.to_owned()),
                designator: Identifier(designator.to_owned()),
                attempt,
            },
            identity: ProvenanceIdentity {
                build: BuildHash(hash(1)),
                profile: ProfileHash(hash(2)),
                hardware: HardwareIdentityHash(hash(3)),
                calibration: CalibrationHash(hash(4)),
                policy_fingerprint: 0xdead_beef,
            },
            cycle: CycleStamp(1),
            at: WallClock::from_unix_millis(1),
            motion: MotionRecord {
                setpoints: vec![AxisSetpoint {
                    axis: AxisId::X,
                    commanded: -120.5,
                    measured: Some(-120.5),
                    unit: Unit::Millimeter,
                }],
                feeder_slot,
                nozzle,
                vacuum_settle: DurationNs::from_millis(300),
            },
            vision: None,
            correction: None,
            active_faults: BTreeSet::new(),
            outcome,
            result_error: ResultError::not_determined(),
            // Statistics are counted from outcomes, not from pictures, so these
            // fixtures archive none.
            images: Vec::new(),
        }
    }

    fn record(
        board: &str,
        designator: &str,
        attempt: u16,
        outcome: PlacementOutcome,
    ) -> PlacementProvenanceRecord {
        record_from(board, designator, attempt, 3, 503, outcome)
    }

    fn placed(board: &str, designator: &str) -> PlacementProvenanceRecord {
        record(board, designator, 1, PlacementOutcome::Placed)
    }

    fn aborted(board: &str, designator: &str, code: FaultCode) -> PlacementProvenanceRecord {
        record(
            board,
            designator,
            1,
            PlacementOutcome::Aborted { code, subject: FaultSubject::Machine },
        )
    }

    fn skipped(board: &str, designator: &str) -> PlacementProvenanceRecord {
        record(
            board,
            designator,
            1,
            PlacementOutcome::Skipped { reason: Identifier("not-fitted".to_owned()) },
        )
    }

    #[test]
    fn the_three_outcomes_are_counted_separately() {
        let rs = vec![
            placed("B1", "R1"),
            placed("B1", "R2"),
            aborted("B1", "C3", FaultCode::VacuumDrop),
            skipped("B1", "U4"),
        ];
        let s = Statistics::from_records(&rs);
        assert_eq!(s.totals, Counts { placed: 2, aborted: 1, skipped: 1 });
        assert_eq!(s.totals.total(), 4);
        assert_eq!(s.totals.attempted(), 3, "a deliberate skip is not an attempt");
    }

    #[test]
    fn yield_excludes_deliberate_skips_from_both_halves() {
        let rs = vec![
            placed("B1", "R1"),
            placed("B1", "R2"),
            placed("B1", "R3"),
            aborted("B1", "C4", FaultCode::VacuumDrop),
            skipped("B1", "U5"),
            skipped("B1", "U6"),
        ];
        let s = Statistics::from_records(&rs);
        let y = s.yield_fraction().expect("something was attempted");
        assert!((y - 0.75).abs() < 1e-12, "3 placed of 4 attempted, got {y}");
    }

    #[test]
    fn a_machine_that_did_nothing_has_no_yield_rather_than_zero_or_one() {
        // ⚠ Either number would be something an operator acts on.
        assert_eq!(Statistics::from_records(&[]).yield_fraction(), None);
        let only_skips = vec![skipped("B1", "U1"), skipped("B1", "U2")];
        assert_eq!(Statistics::from_records(&only_skips).yield_fraction(), None);
    }

    #[test]
    fn a_bad_board_stands_out_from_a_bad_shift() {
        let rs = vec![
            placed("B1", "R1"),
            placed("B1", "R2"),
            aborted("B2", "R1", FaultCode::VacuumDrop),
            aborted("B2", "R2", FaultCode::VacuumDrop),
        ];
        let s = Statistics::from_records(&rs);
        assert_eq!(s.by_board.get("B1").copied().unwrap_or_default().placed, 2);
        assert_eq!(s.by_board.get("B2").copied().unwrap_or_default().aborted, 2);
    }

    #[test]
    fn a_recurring_failure_at_one_position_becomes_visible() {
        let mut rs = vec![placed("B1", "R1")];
        for board in ["B1", "B2", "B3"] {
            rs.push(aborted(board, "C14", FaultCode::VacuumNeverAchieved));
        }
        let s = Statistics::from_records(&rs);
        assert_eq!(s.problem_designators(1), vec![("C14".to_owned(), 3)]);
        assert!(s.problem_designators(5).is_empty(), "the threshold is the caller's");
    }

    #[test]
    fn the_worst_fault_is_named_and_ties_break_stably() {
        let rs = vec![
            aborted("B1", "R1", FaultCode::VacuumDrop),
            aborted("B1", "R2", FaultCode::VacuumDrop),
            aborted("B1", "R3", FaultCode::FeederJam),
        ];
        let s = Statistics::from_records(&rs);
        assert_eq!(s.worst_fault(), Some((FaultCode::VacuumDrop, 2)));

        // A tie resolves to the lower fault number, every time.
        let tied = vec![
            aborted("B1", "R1", FaultCode::FeederJam),
            aborted("B1", "R2", FaultCode::VacuumDrop),
        ];
        let s = Statistics::from_records(&tied);
        assert_eq!(s.worst_fault(), Some((FaultCode::VacuumDrop, 1)), "301 beats 306");
    }

    #[test]
    fn a_window_with_no_aborts_names_no_worst_fault() {
        assert_eq!(Statistics::from_records(&[placed("B1", "R1")]).worst_fault(), None);
    }

    #[test]
    fn retries_fall_out_of_the_archive_with_nothing_extra_recorded() {
        let rs = vec![
            aborted("B1", "C14", FaultCode::VacuumDrop),
            record("B1", "C14", 2, PlacementOutcome::Placed),
            record("B1", "C14", 3, PlacementOutcome::Placed),
            placed("B1", "R1"),
        ];
        let s = Statistics::from_records(&rs);
        assert_eq!(s.retries.get("C14").copied(), Some(3), "the highest attempt reached");
        assert!(!s.retries.contains_key("R1"), "a first-time success is not a retry");
    }

    #[test]
    fn accuracy_is_computed_only_over_records_that_measured_it() {
        let mut a = placed("B1", "R1");
        a.result_error = ResultError {
            x_mm: Some(0.03),
            y_mm: Some(0.04),
            theta_deg: Some(0.1),
            source: ErrorSource::EstimatedFromPrePlaceVision,
        };
        let mut b = placed("B1", "R2");
        b.result_error = ResultError {
            x_mm: Some(-0.06),
            y_mm: Some(0.08),
            theta_deg: Some(0.0),
            source: ErrorSource::EstimatedFromPrePlaceVision,
        };
        // Undetermined: must not be folded in as a zero-error placement.
        let c = placed("B1", "R3");

        let rs = vec![a, b, c];
        let summary = accuracy(&rs).expect("two determined records");
        assert_eq!(summary.sampled, 2, "the undetermined record is not a perfect one");
        assert!((summary.mean_mm - 0.075).abs() < 1e-12, "mean was {}", summary.mean_mm);
        assert!((summary.max_mm - 0.1).abs() < 1e-12, "max was {}", summary.max_mm);
    }

    #[test]
    fn a_window_that_measured_nothing_reports_no_accuracy() {
        // ⚠ Zeroes here would make the machine look better the worse its vision got.
        assert_eq!(accuracy(&[placed("B1", "R1")]), None);
        assert_eq!(accuracy(&[]), None);
    }

    #[test]
    fn a_bad_lane_shows_up_per_feeder_where_a_board_total_hides_it() {
        // Every board places fine except the parts coming off lane 12.
        let mut rs = Vec::new();
        for board in ["B1", "B2", "B3"] {
            rs.push(record_from(board, "R1", 1, 4, 503, PlacementOutcome::Placed));
            rs.push(record_from(
                board,
                "C9",
                1,
                12,
                503,
                PlacementOutcome::Aborted {
                    code: FaultCode::VacuumNeverAchieved,
                    subject: FaultSubject::Machine,
                },
            ));
        }
        let s = Statistics::from_records(&rs);
        assert_eq!(s.worst_feeder(), Some((12, 3)));
        assert_eq!(s.by_feeder.get(&4).copied().unwrap_or_default().placed, 3);
        // The per-board view says each board is 50 %, which points at nothing.
        assert_eq!(s.by_board.get("B1").copied().unwrap_or_default().attempted(), 2);
    }

    #[test]
    fn a_worn_nozzle_shows_up_per_nozzle_and_nowhere_else() {
        let mut rs = Vec::new();
        for (i, designator) in ["R1", "R2", "R3"].into_iter().enumerate() {
            // Same lane, different nozzles: only 505 is dropping parts.
            let nozzle = if i == 0 { 503 } else { 505 };
            let outcome = if i == 0 {
                PlacementOutcome::Placed
            } else {
                PlacementOutcome::Aborted {
                    code: FaultCode::VacuumDrop,
                    subject: FaultSubject::Machine,
                }
            };
            rs.push(record_from("B1", designator, 1, 7, nozzle, outcome));
        }
        let s = Statistics::from_records(&rs);
        assert_eq!(s.worst_nozzle(), Some((505, 2)));
        assert_eq!(s.by_nozzle.get(&503).copied().unwrap_or_default().aborted, 0);
        assert_eq!(s.worst_feeder(), Some((7, 2)), "the lane is shared, so it is not the cause");
    }

    #[test]
    fn a_clean_run_blames_no_lane_and_no_nozzle() {
        let s = Statistics::from_records(&[placed("B1", "R1"), placed("B1", "R2")]);
        assert_eq!(s.worst_feeder(), None);
        assert_eq!(s.worst_nozzle(), None);
    }

    #[test]
    fn statistics_are_a_fold_so_recomputing_gives_the_same_answer() {
        let rs = vec![
            placed("B1", "R1"),
            aborted("B1", "R2", FaultCode::VacuumDrop),
            skipped("B1", "R3"),
        ];
        assert_eq!(Statistics::from_records(&rs), Statistics::from_records(&rs));
    }
}
