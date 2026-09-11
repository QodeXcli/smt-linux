//! Material tracking: how many parts each lane has, and where a job will run dry.
//!
//! The vendor UI has a 缺料 (out-of-material) flag per lane
//! (`docs/VENDOR-APP-FEATURES.md` §3.2) and the rewrite had nothing. That is the
//! difference between a machine an operator can run a shift on and one that discovers
//! halfway through a panel that lane 16 is empty — after the gantry has already picked
//! air, tried to place it, and left a gap on a board somebody has to rework by hand.
//!
//! # The two facts, kept apart
//!
//! A lane has a **count** and a **flag**, and they answer different questions:
//!
//! * [`Stock`] is bookkeeping: how many parts the operator said were on the reel, less
//!   what this job has consumed. It is a belief, and [`Stock::Unknown`] is what an
//!   honest ledger says about a lane nobody counted — never zero, which would mean
//!   "counted, and empty".
//! * [`LaneStock::out_of_material`] is observation: the machine or the operator says this
//!   lane is empty *now*. It overrides the count in one direction only — a flagged lane
//!   may not be picked even if the arithmetic says parts remain, because arithmetic does
//!   not see a tape that snapped.
//!
//! A ledger that collapsed these into one number would be unable to say the useful
//! thing, which is "your count says 400 left and the lane just reported empty, so your
//! count is wrong".
//!
//! # What it is for, before a job runs
//!
//! [`MaterialLedger::check`] walks a [`crate::fetch::PickSequence`] in execution order
//! and reports, per lane, the **placement sequence number at which it runs out** — not
//! just that it will. "Load reel 16 before part 137" is something an operator can act on
//! before pressing start; "insufficient material" is not.
//!
//! # ⚠ Safety
//!
//! Nothing here stops anything. A ledger is data: it can refuse to *plan* a pick, and
//! the supervisor may act on that, but the machine keeps moving until software stops it
//! or a person presses the E-stop — single channel, no guard interlock
//! (`docs/SAFETY-RESIDUALS.md`). Running a lane dry is a quality failure, not a hazard;
//! it is listed here so nobody later mistakes this module for an interlock.

use std::collections::BTreeMap;

use crate::fetch::PickSequence;

/// How many parts a lane is believed to hold.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Stock {
    /// Nobody has said. The only honest value for a lane whose reel was never counted —
    /// distinct from `Parts(0)`, which means somebody counted and found it empty.
    #[default]
    Unknown,
    /// A counted quantity, less whatever this job has consumed.
    Parts(u32),
}

impl Stock {
    /// The count, if there is one.
    #[must_use]
    pub const fn count(self) -> Option<u32> {
        match self {
            Stock::Unknown => None,
            Stock::Parts(n) => Some(n),
        }
    }

    /// Whether this stock positively asserts the lane is empty.
    ///
    /// [`Stock::Unknown`] is not empty, and is not full either.
    #[must_use]
    pub const fn is_counted_empty(self) -> bool {
        matches!(self, Stock::Parts(0))
    }
}

/// One lane's material state.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LaneStock {
    /// The feeder number, as written in the job file.
    pub feeder: i64,
    /// What the bookkeeping says.
    pub stock: Stock,
    /// 缺料 — the lane has been observed empty. Overrides the count for picking.
    pub out_of_material: bool,
}

impl LaneStock {
    /// A lane nobody has counted and nobody has flagged.
    #[must_use]
    pub const fn unknown(feeder: i64) -> Self {
        Self { feeder, stock: Stock::Unknown, out_of_material: false }
    }

    /// A lane with a counted quantity.
    #[must_use]
    pub const fn counted(feeder: i64, parts: u32) -> Self {
        Self { feeder, stock: Stock::Parts(parts), out_of_material: false }
    }

    /// Whether a part may be picked from this lane right now.
    #[must_use]
    pub const fn admits_pick(&self) -> bool {
        !self.out_of_material && !self.stock.is_counted_empty()
    }
}

/// Why a pick could not be taken from a lane.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MaterialRefusal {
    /// The lane is flagged 缺料.
    OutOfMaterial(i64),
    /// The count reached zero.
    CountExhausted(i64),
    /// The job names a feeder the ledger has never heard of.
    ///
    /// Not treated as "assume it is full": a lane nobody declared is a lane nobody
    /// loaded, as far as anything here can tell.
    UnknownLane(i64),
}

impl MaterialRefusal {
    /// The feeder this refusal is about.
    #[must_use]
    pub const fn feeder(self) -> i64 {
        match self {
            MaterialRefusal::OutOfMaterial(f)
            | MaterialRefusal::CountExhausted(f)
            | MaterialRefusal::UnknownLane(f) => f,
        }
    }
}

/// A lane that will not last the job.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Shortfall {
    /// The feeder.
    pub feeder: i64,
    /// How many parts the job wants from it.
    pub required: usize,
    /// How many it holds.
    pub available: u32,
    /// The `seq` of the first placement that will find the lane empty.
    ///
    /// This is the number that makes the warning actionable: an operator can put a reel
    /// on before starting, or plan the reload for the pause it will cause.
    pub runs_out_at_seq: i64,
}

/// What a ledger says about a job before it runs.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct MaterialReport {
    /// Lanes that will run out, with where.
    pub shortfalls: Vec<Shortfall>,
    /// Lanes already flagged 缺料 that the job needs.
    pub flagged_empty: Vec<i64>,
    /// Lanes the job needs whose stock nobody has counted.
    ///
    /// ⚠ Not a warning that can be dismissed by assuming they are full — it is the list
    /// of lanes this report *cannot speak for*. A report with entries here has not
    /// cleared the job; it has said which part of it it could not check.
    pub uncounted: Vec<i64>,
    /// Lanes the job needs that the ledger has never heard of.
    pub unknown_lanes: Vec<i64>,
    /// Parts required per feeder, for display.
    pub demand: BTreeMap<i64, usize>,
}

impl MaterialReport {
    /// Whether the job can run to completion without a reload, as far as this report can
    /// tell.
    ///
    /// `false` when anything is short, flagged, or unknown — including when the only
    /// problem is that a lane was never counted. Saying "fine" about a lane nobody
    /// counted is exactly the claim this module exists not to make.
    #[must_use]
    pub fn is_clear(&self) -> bool {
        self.shortfalls.is_empty()
            && self.flagged_empty.is_empty()
            && self.uncounted.is_empty()
            && self.unknown_lanes.is_empty()
    }

    /// Whether anything will positively stop the job — as opposed to merely being
    /// uncounted.
    #[must_use]
    pub fn has_certain_stoppage(&self) -> bool {
        !self.shortfalls.is_empty()
            || !self.flagged_empty.is_empty()
            || !self.unknown_lanes.is_empty()
    }
}

/// What each lane holds, and what a job would do to it.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct MaterialLedger {
    lanes: BTreeMap<i64, LaneStock>,
}

impl MaterialLedger {
    /// An empty ledger: no lane declared.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// Declare a lane's state, replacing any previous declaration for that feeder.
    pub fn declare(&mut self, lane: LaneStock) {
        self.lanes.insert(lane.feeder, lane);
    }

    /// A lane's state, if it has been declared.
    #[must_use]
    pub fn get(&self, feeder: i64) -> Option<&LaneStock> {
        self.lanes.get(&feeder)
    }

    /// Every declared lane, in feeder order.
    pub fn lanes(&self) -> impl Iterator<Item = &LaneStock> {
        self.lanes.values()
    }

    /// Flag a lane 缺料, or clear the flag when a reel is loaded.
    ///
    /// Clearing the flag does **not** invent a count: a reloaded lane whose new reel
    /// nobody counted is [`Stock::Unknown`] again, which is the truth.
    ///
    /// # Errors
    ///
    /// [`MaterialRefusal::UnknownLane`] if the feeder was never declared.
    pub fn set_out_of_material(&mut self, feeder: i64, out: bool) -> Result<(), MaterialRefusal> {
        let lane = self.lanes.get_mut(&feeder).ok_or(MaterialRefusal::UnknownLane(feeder))?;
        lane.out_of_material = out;
        if !out && lane.stock.is_counted_empty() {
            lane.stock = Stock::Unknown;
        }
        Ok(())
    }

    /// Record that `parts` were taken from a lane.
    ///
    /// An uncounted lane stays uncounted: consuming from `Unknown` cannot produce a
    /// number, and guessing one here would turn a known unknown into a false figure.
    ///
    /// # Errors
    ///
    /// A [`MaterialRefusal`] if the lane is unknown, flagged, or already at zero. State
    /// is unchanged on refusal.
    pub fn consume(&mut self, feeder: i64, parts: u32) -> Result<(), MaterialRefusal> {
        let lane = self.lanes.get_mut(&feeder).ok_or(MaterialRefusal::UnknownLane(feeder))?;
        if lane.out_of_material {
            return Err(MaterialRefusal::OutOfMaterial(feeder));
        }
        match lane.stock {
            Stock::Unknown => Ok(()),
            Stock::Parts(0) => Err(MaterialRefusal::CountExhausted(feeder)),
            Stock::Parts(n) if u64::from(n) < u64::from(parts) => {
                Err(MaterialRefusal::CountExhausted(feeder))
            }
            Stock::Parts(n) => {
                lane.stock = Stock::Parts(n - parts);
                Ok(())
            }
        }
    }

    /// How many parts a sequence wants from each feeder.
    #[must_use]
    pub fn demand(sequence: &PickSequence) -> BTreeMap<i64, usize> {
        let mut out: BTreeMap<i64, usize> = BTreeMap::new();
        for step in &sequence.steps {
            *out.entry(step.feeder).or_default() += 1;
        }
        out
    }

    /// Check a job against the ledger without changing it.
    ///
    /// Walks the sequence in execution order so a shortfall can name the exact placement
    /// that will find the lane empty.
    #[must_use]
    pub fn check(&self, sequence: &PickSequence) -> MaterialReport {
        let demand = Self::demand(sequence);
        let mut report = MaterialReport { demand: demand.clone(), ..MaterialReport::default() };

        for (&feeder, &required) in &demand {
            let Some(lane) = self.lanes.get(&feeder) else {
                report.unknown_lanes.push(feeder);
                continue;
            };
            if lane.out_of_material {
                report.flagged_empty.push(feeder);
                continue;
            }
            let Some(available) = lane.stock.count() else {
                report.uncounted.push(feeder);
                continue;
            };
            if (available as usize) < required {
                // Walk the sequence to find which placement finds it empty: the
                // (available + 1)-th pick from this lane.
                let mut taken = 0_u32;
                let mut runs_out_at_seq = 0;
                for step in &sequence.steps {
                    if step.feeder != feeder {
                        continue;
                    }
                    if taken == available {
                        runs_out_at_seq = step.seq;
                        break;
                    }
                    taken += 1;
                }
                report.shortfalls.push(Shortfall { feeder, required, available, runs_out_at_seq });
            }
        }
        report
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::fetch::{FetchStrategy, FileOrder};
    use crate::JobPlan;

    /// Six placements: four from lane 16, two from lane 17.
    const JOB: &str = "===***贴放文件***===\r\n\
        1,0201/R4K7,1.0,1.0,0,16,1,0,0,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
        2,0201/R4K7,2.0,2.0,0,16,1,0,0,运行,试贴,读取,删除,上移,下移,False,R2,\r\n\
        3,0201/R4K7,3.0,3.0,0,17,2,0,0,运行,试贴,读取,删除,上移,下移,False,R3,\r\n\
        4,0201/R4K7,4.0,4.0,0,16,1,0,0,运行,试贴,读取,删除,上移,下移,False,R4,\r\n\
        5,0201/R4K7,5.0,5.0,0,17,2,0,0,运行,试贴,读取,删除,上移,下移,False,R5,\r\n\
        6,0201/R4K7,6.0,6.0,0,16,1,0,0,运行,试贴,读取,删除,上移,下移,False,R6,\r\n\
        ===***飞达坐标数据***===\r\n\
        16,0201/R4K7,0201,-100.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n\
        17,0201/R4K7,0201,-110.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";

    fn sequence() -> PickSequence {
        let job = JobPlan::parse(JOB.as_bytes()).expect("job parses");
        FileOrder.plan(&job)
    }

    #[test]
    fn demand_counts_each_lane_the_job_uses() {
        let d = MaterialLedger::demand(&sequence());
        assert_eq!(d.get(&16), Some(&4));
        assert_eq!(d.get(&17), Some(&2));
        assert_eq!(d.len(), 2);
    }

    #[test]
    fn an_uncounted_lane_is_not_reported_as_full() {
        let mut led = MaterialLedger::new();
        led.declare(LaneStock::unknown(16));
        led.declare(LaneStock::counted(17, 500));
        let report = led.check(&sequence());
        assert_eq!(report.uncounted, vec![16]);
        assert!(report.shortfalls.is_empty(), "an unknown count is not a shortfall");
        // ⚠ The report must not claim the job is fine when it could not check a lane.
        assert!(!report.is_clear());
        assert!(!report.has_certain_stoppage(), "uncounted is not a certain stoppage");
    }

    #[test]
    fn a_lane_nobody_declared_is_not_assumed_loaded() {
        let mut led = MaterialLedger::new();
        led.declare(LaneStock::counted(16, 500));
        let report = led.check(&sequence());
        assert_eq!(report.unknown_lanes, vec![17]);
        assert!(report.has_certain_stoppage());
    }

    #[test]
    fn a_shortfall_names_the_placement_that_finds_the_lane_empty() {
        let mut led = MaterialLedger::new();
        // Lane 16 is used by placements 1, 2, 4 and 6. With two parts on the reel, the
        // third pick — placement 4 — is the one that comes up empty.
        led.declare(LaneStock::counted(16, 2));
        led.declare(LaneStock::counted(17, 500));
        let report = led.check(&sequence());
        assert_eq!(
            report.shortfalls,
            vec![Shortfall { feeder: 16, required: 4, available: 2, runs_out_at_seq: 4 }]
        );
        assert!(report.has_certain_stoppage());
    }

    #[test]
    fn a_job_with_enough_of_everything_counted_is_clear() {
        let mut led = MaterialLedger::new();
        led.declare(LaneStock::counted(16, 4));
        led.declare(LaneStock::counted(17, 2));
        let report = led.check(&sequence());
        assert!(report.is_clear(), "{report:?}");
    }

    #[test]
    fn the_flag_beats_the_count() {
        let mut led = MaterialLedger::new();
        led.declare(LaneStock::counted(16, 400));
        led.declare(LaneStock::counted(17, 400));
        led.set_out_of_material(16, true).expect("declared lane");
        let report = led.check(&sequence());
        assert_eq!(report.flagged_empty, vec![16], "arithmetic does not see a snapped tape");
        assert!(report.shortfalls.is_empty());
        assert_eq!(led.consume(16, 1), Err(MaterialRefusal::OutOfMaterial(16)));
        assert_eq!(
            led.get(16).map(|l| l.stock),
            Some(Stock::Parts(400)),
            "a refused consume changes nothing"
        );
    }

    #[test]
    fn clearing_the_flag_on_an_exhausted_lane_returns_it_to_unknown_not_to_a_number() {
        let mut led = MaterialLedger::new();
        led.declare(LaneStock::counted(16, 1));
        led.consume(16, 1).expect("one part");
        assert_eq!(led.get(16).map(|l| l.stock), Some(Stock::Parts(0)));
        led.set_out_of_material(16, true).expect("declared");
        // Operator loads a new reel and clears the flag without counting it.
        led.set_out_of_material(16, false).expect("declared");
        assert_eq!(
            led.get(16).map(|l| l.stock),
            Some(Stock::Unknown),
            "a reel nobody counted has an unknown count, not an invented one"
        );
    }

    #[test]
    fn consuming_from_an_uncounted_lane_does_not_invent_a_number() {
        let mut led = MaterialLedger::new();
        led.declare(LaneStock::unknown(16));
        led.consume(16, 3).expect("uncounted lanes accept consumption");
        assert_eq!(led.get(16).map(|l| l.stock), Some(Stock::Unknown));
    }

    #[test]
    fn consuming_past_zero_is_refused_rather_than_wrapping() {
        let mut led = MaterialLedger::new();
        led.declare(LaneStock::counted(16, 2));
        assert_eq!(led.consume(16, 3), Err(MaterialRefusal::CountExhausted(16)));
        assert_eq!(led.get(16).map(|l| l.stock), Some(Stock::Parts(2)));
        led.consume(16, 2).expect("exactly two");
        assert_eq!(led.consume(16, 1), Err(MaterialRefusal::CountExhausted(16)));
    }

    #[test]
    fn an_undeclared_lane_refuses_every_operation_by_name() {
        let mut led = MaterialLedger::new();
        assert_eq!(led.consume(99, 1), Err(MaterialRefusal::UnknownLane(99)));
        assert_eq!(led.set_out_of_material(99, true), Err(MaterialRefusal::UnknownLane(99)));
        assert_eq!(MaterialRefusal::UnknownLane(99).feeder(), 99);
    }

    #[test]
    fn a_counted_empty_lane_and_an_uncounted_lane_are_not_the_same_thing() {
        assert!(Stock::Parts(0).is_counted_empty());
        assert!(!Stock::Unknown.is_counted_empty());
        assert_eq!(Stock::Unknown.count(), None);
        assert!(
            !LaneStock { feeder: 1, stock: Stock::Parts(0), out_of_material: false }.admits_pick()
        );
        assert!(LaneStock::unknown(1).admits_pick(), "uncounted is not empty");
    }
}
