//! What actually gets run: the whole job, one row, a slice, or a rework pass.
//!
//! The vendor software has four things the rewrite could not express
//! (`docs/VENDOR-APP-FEATURES.md` §3.1): per-row **运行** (run this row), **试贴**
//! (trial place), **`run sum 40 slices`** (slice-wise execution matching the 40-position
//! panel), and **补贴** (the re-place / touch-up pass). Between them they are how an
//! operator debugs a new program and how a board with two bad joints gets repaired
//! instead of scrapped. Without them the only offer this software makes is "run all 360
//! placements and hope".
//!
//! # Rework comes from evidence, not from a checkbox
//!
//! [`ReworkPass::from_outcomes`] builds the 补贴 pass from what the machine *recorded* —
//! the placements that were discarded, refused, or never attempted — rather than from a
//! list somebody retyped. Axiom A7 makes evidence a product feature; this is the first
//! place the rewrite spends it. A rework pass over a list nobody can trace back to a run
//! is how a good part gets picked off a board and replaced for no reason.
//!
//! # ⚠ 试贴 is not a safe mode
//!
//! A trial place **moves the gantry over the board at full travel**. What
//! [`TrialMode::NoPart`] changes is that no part is picked and no valve fires, so nothing
//! is dropped and nothing is placed — it does not make the machine safe to stand over.
//! This machine's only automatic stop is a person's hand on the E-stop: single channel,
//! no external device monitoring, no guard interlock (`docs/SAFETY-RESIDUALS.md`).
//! [`ExecutionPlan::moves_the_gantry`] exists so a UI cannot quietly present a trial as a
//! simulation, and it returns `true` for every mode this module can produce.
//!
//! Nothing here overrides the interlocks in [`smt_contract::pneumatic`] or the head gate
//! in [`smt_contract::head`]: a selection narrows *which* placements run, never *whether*
//! their preconditions are checked.

use std::collections::BTreeSet;

use smt_job::fetch::{PickPlace, PickSequence};

/// Which placements of a job are to be run.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Selection {
    /// Everything, in the sequence's own order.
    Whole,
    /// One placement, by its `seq` — the vendor's per-row 运行.
    ///
    /// How an operator checks that row 137 really lands where they think it does,
    /// without running the 136 before it.
    Row(i64),
    /// A contiguous slice of the sequence, 1-based and inclusive — `run sum 40 slices`.
    ///
    /// The panel is 40 positions, so a slice is usually one board of it: run the first
    /// board, look at it, then run the rest.
    Slice {
        /// First step to run, 1-based position in the sequence.
        from: usize,
        /// Last step to run, inclusive.
        to: usize,
    },
    /// A named set of placements — 补贴, the re-place pass.
    Rework(ReworkPass),
}

/// Whether a run picks and places real parts.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum TrialMode {
    /// A normal run: parts are picked and placed.
    #[default]
    Live,
    /// 试贴 — the motion runs but no part is picked and no valve fires.
    ///
    /// ⚠ The gantry still moves, at production travel. This is a *dry* mode, not a safe
    /// one; see the module docs.
    NoPart,
}

impl TrialMode {
    /// Whether valves may fire in this mode.
    #[must_use]
    pub const fn actuates_valves(self) -> bool {
        matches!(self, TrialMode::Live)
    }
}

/// Why a placement is in the rework pass.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum ReworkReason {
    /// The part was discarded rather than placed — vision refused it, or vacuum was lost.
    Discarded,
    /// The placement was refused before it started: no head, no material, no reject
    /// station.
    Refused,
    /// The job stopped before reaching this placement.
    NotAttempted,
    /// It was placed, but an operator or an inspection step marked it bad.
    ///
    /// The only reason that is a human judgement rather than a machine record, and it is
    /// kept distinct for exactly that reason.
    MarkedBadByOperator,
}

impl ReworkReason {
    /// Whether re-running this placement puts a *second* part where one may already be.
    ///
    /// ⚠ True only for [`ReworkReason::MarkedBadByOperator`], and it is the one case that
    /// needs a person to have removed the bad part first. A machine that re-places over
    /// an existing part stacks two components on one pad.
    #[must_use]
    pub const fn may_already_hold_a_part(self) -> bool {
        matches!(self, ReworkReason::MarkedBadByOperator)
    }
}

/// The 补贴 pass: which placements to re-run, and why each one is in the list.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ReworkPass {
    /// Placement `seq` → why it is here. Ordered so the pass runs in program order.
    entries: Vec<(i64, ReworkReason)>,
}

impl ReworkPass {
    /// An empty pass.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// Build a pass from the outcomes of a run.
    ///
    /// Takes `(seq, reason)` pairs as the machine recorded them. Duplicates are collapsed
    /// keeping the *first* reason given, because a placement that was refused and then
    /// never attempted is a refusal, and the refusal is the actionable half.
    #[must_use]
    pub fn from_outcomes(outcomes: impl IntoIterator<Item = (i64, ReworkReason)>) -> Self {
        let mut seen = BTreeSet::new();
        let mut entries: Vec<(i64, ReworkReason)> = Vec::new();
        for (seq, reason) in outcomes {
            if seen.insert(seq) {
                entries.push((seq, reason));
            }
        }
        entries.sort_by_key(|(seq, _)| *seq);
        Self { entries }
    }

    /// How many placements the pass covers.
    #[must_use]
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    /// Whether the pass is empty — which is the good outcome, not an error.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// Why a given placement is in the pass.
    #[must_use]
    pub fn reason(&self, seq: i64) -> Option<ReworkReason> {
        self.entries.iter().find(|(s, _)| *s == seq).map(|(_, r)| *r)
    }

    /// Every entry, in program order.
    pub fn entries(&self) -> impl Iterator<Item = (i64, ReworkReason)> + '_ {
        self.entries.iter().copied()
    }

    /// The placements that may already hold a part, and so need a person to have removed
    /// the old one before the pass runs.
    ///
    /// ⚠ Running a pass over these without clearing them stacks two parts on a pad.
    /// [`ExecutionPlan::needs_part_removed_first`] carries the same list to the caller so
    /// it cannot be missed.
    #[must_use]
    pub fn requiring_removal(&self) -> Vec<i64> {
        self.entries.iter().filter(|(_, r)| r.may_already_hold_a_part()).map(|(s, _)| *s).collect()
    }
}

/// Why a selection could not be turned into a plan.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SelectionError {
    /// The named row is not in the sequence.
    NoSuchRow(i64),
    /// A slice whose bounds are inverted or zero-based.
    ///
    /// Slices are 1-based and inclusive, matching how the vendor UI numbers them, so a
    /// `from` of 0 is a mistake rather than "the beginning".
    BadSlice {
        /// The requested start.
        from: usize,
        /// The requested end.
        to: usize,
    },
    /// A slice that starts past the end of the sequence.
    SliceBeyondEnd {
        /// The requested start.
        from: usize,
        /// How many steps there are.
        len: usize,
    },
    /// The rework pass names placements the sequence does not contain.
    ///
    /// Refused rather than skipped: a rework list that does not match the loaded job is
    /// usually the wrong job, and running the placements that *do* match would put parts
    /// on a board nobody asked about.
    UnknownRework(Vec<i64>),
    /// An empty rework pass. Nothing to do is not a plan.
    NothingToRework,
}

/// A selection resolved against a sequence: the steps to run, and what running them means.
#[derive(Debug, Clone, PartialEq)]
pub struct ExecutionPlan {
    /// The steps to run, in order.
    pub steps: Vec<PickPlace>,
    /// Live or trial.
    pub trial: TrialMode,
    /// The selection this came from, kept so evidence can record what was asked for and
    /// not merely what ran.
    pub selection: Selection,
}

impl ExecutionPlan {
    /// How many placements will run.
    #[must_use]
    pub fn len(&self) -> usize {
        self.steps.len()
    }

    /// Whether the plan runs nothing.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.steps.is_empty()
    }

    /// Whether running this plan moves the gantry.
    ///
    /// ⚠ Always `true`, including for [`TrialMode::NoPart`]. The method exists so a UI
    /// cannot present a trial as a simulation: a trial place travels the same path at the
    /// same speed, and the only automatic stop on this machine is a person's hand on the
    /// E-stop.
    #[must_use]
    pub const fn moves_the_gantry(&self) -> bool {
        true
    }

    /// Whether any valve will fire.
    #[must_use]
    pub const fn actuates_valves(&self) -> bool {
        self.trial.actuates_valves()
    }

    /// Placements in this plan that may already hold a part.
    ///
    /// ⚠ Non-empty only for a rework pass containing operator-marked placements. A person
    /// must have removed the old parts before the pass runs.
    #[must_use]
    pub fn needs_part_removed_first(&self) -> Vec<i64> {
        match &self.selection {
            Selection::Rework(pass) => pass.requiring_removal(),
            Selection::Whole | Selection::Row(_) | Selection::Slice { .. } => Vec::new(),
        }
    }
}

/// Resolve a selection against a sequence.
///
/// # Errors
///
/// A [`SelectionError`] naming what did not match. Nothing is silently dropped: a
/// selection that names placements the job does not have is refused rather than
/// partially honoured, because the usual cause is the wrong job being loaded.
pub fn resolve(
    sequence: &PickSequence,
    selection: Selection,
    trial: TrialMode,
) -> Result<ExecutionPlan, SelectionError> {
    let steps = match &selection {
        Selection::Whole => sequence.steps.clone(),
        Selection::Row(seq) => {
            let found = sequence.steps.iter().find(|s| s.seq == *seq).cloned();
            vec![found.ok_or(SelectionError::NoSuchRow(*seq))?]
        }
        Selection::Slice { from, to } => {
            if *from == 0 || to < from {
                return Err(SelectionError::BadSlice { from: *from, to: *to });
            }
            if *from > sequence.steps.len() {
                return Err(SelectionError::SliceBeyondEnd {
                    from: *from,
                    len: sequence.steps.len(),
                });
            }
            // 1-based inclusive; a `to` past the end clamps, because "run from 361 to the
            // end" is a reasonable thing to ask of a 360-step job.
            sequence.steps.iter().skip(from - 1).take(to - from + 1).cloned().collect()
        }
        Selection::Rework(pass) => {
            if pass.is_empty() {
                return Err(SelectionError::NothingToRework);
            }
            let wanted: BTreeSet<i64> = pass.entries().map(|(seq, _)| seq).collect();
            let present: BTreeSet<i64> = sequence.steps.iter().map(|s| s.seq).collect();
            let missing: Vec<i64> = wanted.difference(&present).copied().collect();
            if !missing.is_empty() {
                return Err(SelectionError::UnknownRework(missing));
            }
            sequence.steps.iter().filter(|s| wanted.contains(&s.seq)).cloned().collect()
        }
    };
    Ok(ExecutionPlan { steps, trial, selection })
}

#[cfg(test)]
mod tests {
    use super::*;
    use smt_job::fetch::{FetchStrategy, FileOrder};
    use smt_job::JobPlan;

    const JOB: &str = "===***贴放文件***===\r\n\
        1,0201/R4K7,1.0,1.0,0,16,1,0,0,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
        2,0201/R4K7,2.0,2.0,0,16,1,0,0,运行,试贴,读取,删除,上移,下移,False,R2,\r\n\
        3,0201/R4K7,3.0,3.0,0,17,2,0,0,运行,试贴,读取,删除,上移,下移,False,R3,\r\n\
        4,0201/R4K7,4.0,4.0,0,16,1,0,0,运行,试贴,读取,删除,上移,下移,False,R4,\r\n\
        5,0201/R4K7,5.0,5.0,0,17,2,0,0,运行,试贴,读取,删除,上移,下移,False,R5,\r\n\
        ===***飞达坐标数据***===\r\n\
        16,0201/R4K7,0201,-100.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n\
        17,0201/R4K7,0201,-110.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";

    fn sequence() -> PickSequence {
        let job = JobPlan::parse(JOB.as_bytes()).expect("job parses");
        FileOrder.plan(&job)
    }

    fn seqs(plan: &ExecutionPlan) -> Vec<i64> {
        plan.steps.iter().map(|s| s.seq).collect()
    }

    #[test]
    fn the_whole_job_is_the_whole_sequence() {
        let plan = resolve(&sequence(), Selection::Whole, TrialMode::Live).expect("resolves");
        assert_eq!(seqs(&plan), vec![1, 2, 3, 4, 5]);
        assert!(plan.actuates_valves());
    }

    #[test]
    fn a_single_row_runs_only_that_row() {
        let plan = resolve(&sequence(), Selection::Row(3), TrialMode::Live).expect("resolves");
        assert_eq!(seqs(&plan), vec![3]);
        assert_eq!(plan.len(), 1);
    }

    #[test]
    fn a_row_the_job_does_not_have_is_refused_by_number() {
        assert_eq!(
            resolve(&sequence(), Selection::Row(99), TrialMode::Live),
            Err(SelectionError::NoSuchRow(99))
        );
    }

    #[test]
    fn a_slice_is_one_based_and_inclusive() {
        let plan = resolve(&sequence(), Selection::Slice { from: 2, to: 4 }, TrialMode::Live)
            .expect("resolves");
        assert_eq!(seqs(&plan), vec![2, 3, 4]);
    }

    #[test]
    fn a_slice_running_past_the_end_clamps_but_one_starting_past_it_is_refused() {
        let plan = resolve(&sequence(), Selection::Slice { from: 4, to: 400 }, TrialMode::Live)
            .expect("'from 4 to the end' is a reasonable ask");
        assert_eq!(seqs(&plan), vec![4, 5]);
        assert_eq!(
            resolve(&sequence(), Selection::Slice { from: 9, to: 12 }, TrialMode::Live),
            Err(SelectionError::SliceBeyondEnd { from: 9, len: 5 })
        );
    }

    #[test]
    fn a_zero_or_inverted_slice_is_a_mistake_not_the_beginning() {
        assert_eq!(
            resolve(&sequence(), Selection::Slice { from: 0, to: 3 }, TrialMode::Live),
            Err(SelectionError::BadSlice { from: 0, to: 3 })
        );
        assert_eq!(
            resolve(&sequence(), Selection::Slice { from: 4, to: 2 }, TrialMode::Live),
            Err(SelectionError::BadSlice { from: 4, to: 2 })
        );
    }

    #[test]
    fn a_trial_place_fires_no_valve_but_still_moves_the_gantry() {
        let plan = resolve(&sequence(), Selection::Whole, TrialMode::NoPart).expect("resolves");
        assert!(!plan.actuates_valves(), "试贴 picks nothing and places nothing");
        // ⚠ The point of the assertion: a trial is not a simulation.
        assert!(plan.moves_the_gantry(), "a trial place travels the same path at the same speed");
    }

    #[test]
    fn a_rework_pass_runs_the_recorded_failures_in_program_order() {
        let pass =
            ReworkPass::from_outcomes([(4, ReworkReason::Discarded), (2, ReworkReason::Refused)]);
        assert_eq!(pass.len(), 2);
        let plan = resolve(&sequence(), Selection::Rework(pass), TrialMode::Live)
            .expect("both rows exist");
        assert_eq!(seqs(&plan), vec![2, 4], "program order, not the order they failed in");
    }

    #[test]
    fn a_rework_list_that_does_not_match_the_loaded_job_is_refused_not_partly_run() {
        let pass = ReworkPass::from_outcomes([
            (2, ReworkReason::Discarded),
            (77, ReworkReason::Discarded),
        ]);
        // ⚠ Running only the row that matched would place a part on a board nobody asked
        // about — the usual cause is the wrong job being loaded.
        assert_eq!(
            resolve(&sequence(), Selection::Rework(pass), TrialMode::Live),
            Err(SelectionError::UnknownRework(vec![77]))
        );
    }

    #[test]
    fn an_empty_rework_pass_is_not_a_plan() {
        assert_eq!(
            resolve(&sequence(), Selection::Rework(ReworkPass::new()), TrialMode::Live),
            Err(SelectionError::NothingToRework)
        );
    }

    #[test]
    fn the_first_reason_recorded_for_a_placement_is_the_one_kept() {
        let pass = ReworkPass::from_outcomes([
            (3, ReworkReason::Refused),
            (3, ReworkReason::NotAttempted),
        ]);
        assert_eq!(pass.len(), 1);
        assert_eq!(
            pass.reason(3),
            Some(ReworkReason::Refused),
            "refused-then-never-attempted is a refusal, and the refusal is the actionable half"
        );
    }

    #[test]
    fn only_an_operator_marked_placement_may_already_hold_a_part() {
        for reason in [ReworkReason::Discarded, ReworkReason::Refused, ReworkReason::NotAttempted] {
            assert!(!reason.may_already_hold_a_part(), "{reason:?} never placed anything");
        }
        assert!(ReworkReason::MarkedBadByOperator.may_already_hold_a_part());
    }

    #[test]
    fn a_pass_over_operator_marked_rows_tells_the_caller_to_clear_them_first() {
        let pass = ReworkPass::from_outcomes([
            (2, ReworkReason::Discarded),
            (4, ReworkReason::MarkedBadByOperator),
        ]);
        let plan = resolve(&sequence(), Selection::Rework(pass), TrialMode::Live).expect("ok");
        // ⚠ Re-placing over an existing part stacks two components on one pad.
        assert_eq!(plan.needs_part_removed_first(), vec![4]);
    }

    #[test]
    fn an_ordinary_run_never_claims_a_part_must_be_removed() {
        for selection in [Selection::Whole, Selection::Row(1), Selection::Slice { from: 1, to: 2 }]
        {
            let plan = resolve(&sequence(), selection, TrialMode::Live).expect("resolves");
            assert!(plan.needs_part_removed_first().is_empty());
        }
    }

    #[test]
    fn the_plan_remembers_what_was_asked_for_not_only_what_ran() {
        let plan = resolve(&sequence(), Selection::Row(5), TrialMode::NoPart).expect("resolves");
        assert_eq!(plan.selection, Selection::Row(5));
        assert_eq!(plan.trial, TrialMode::NoPart);
    }
}
