//! Multi-head pick batching: several parts picked in one gantry trip.
//!
//! This is where the machine's eight heads stop being decoration. A single-pick cycle is
//! feeder → board → feeder → board; a batched cycle is feeder → feeder → … → board, and
//! the gantry crosses the machine once instead of once per part. On a job of a few
//! hundred placements that is the difference between the rewrite being slower than the
//! vendor software and being faster, which is the whole point of the project
//! (`CLAUDE.md`: *"the maximum speed and precision the mechanics can deliver"*).
//!
//! # The program already says how to batch
//!
//! Every placement row carries 吸嘴号 (a nominated head) and 分组 (a batch group) —
//! decoded from the vendor UI, `docs/VENDOR-APP-FEATURES.md` §2.2. Rows sharing a group
//! are what the vendor machine picks together. This module **honours that grouping and
//! then validates it**, because the program is a file somebody edited and the head bank
//! is the machine as it stands right now: a program that nominates head 7 is wrong the
//! moment an operator masks head 7, and placing anyway is how a bent nozzle keeps
//! placing.
//!
//! So a batch is admitted only when, for every member:
//!
//! * the nominated head exists, is fitted with the nozzle that part needs, is not masked,
//!   and has been measured against the flight camera
//!   ([`smt_contract::head::HeadBank::admits`]);
//! * no two members want the same head;
//! * the batch is no larger than the machine's fitted head count;
//! * when the caller supplies a [`crate::reach::ReachFrame`], the head's tip can be put
//!   over the part's **pick point and its place point** — the eight nozzles are spread over
//!   155 mm of X, so some cannot get to the pockets at the ends of the feeder bank or to
//!   the edge of a board. Without a frame reach is unchecked, as it was before it existed.
//!
//! Anything else is a [`BatchRefusal`] naming the member and the reason. Nothing here
//! silently reassigns a head, splits a group, or drops a placement: reassignment is a
//! decision with consequences for accuracy, and one made invisibly is one nobody can
//! review.
//!
//! # ⚠ Honest scope
//!
//! [`BatchPlan::gantry_trips_saved`] counts **trips**, not seconds. A trip is a real,
//! countable thing; a second is a claim about acceleration limits that are still the
//! placeholder ones (`limits::MotionLimits::conservative_placeholder`). When the limits
//! are measured, a time model belongs in [`crate::program`], not here.
//!
//! This module also does not model **pick order within a batch**, tape-feeder advance
//! timing, or the vacuum settle each head needs. Those are cycle concerns
//! ([`crate::cycle`]); batching decides *which parts travel together*, and stops there.

use std::collections::BTreeMap;

use smt_contract::head::{HeadBank, HeadRefusal};
use smt_contract::pneumatic::{HeadId, NozzleId};
use smt_job::fetch::{PickPlace, PickSequence};

use crate::reach::{ReachFrame, ReachRefusal};

/// Which half of a placement a head could not reach.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReachStage {
    /// The feeder's pocket.
    Pick,
    /// The spot on the board.
    Place,
}

impl ReachStage {
    /// `"pick"` or `"place"`.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            ReachStage::Pick => "pick",
            ReachStage::Place => "place",
        }
    }
}

/// One pick inside a batch: the placement, and the head that carries it.
#[derive(Debug, Clone, PartialEq)]
pub struct BatchedPick {
    /// The placement.
    pub pick: PickPlace,
    /// The head that will carry it — validated against the bank, never assumed.
    pub head: HeadId,
    /// The nozzle that head carries, recorded so the evidence archive can say which
    /// nozzle actually placed the part.
    pub nozzle: NozzleId,
}

/// A set of picks the gantry collects before one trip to the board.
#[derive(Debug, Clone, PartialEq)]
pub struct PickBatch {
    /// The program's 分组 value this batch came from, or `None` when the batcher derived
    /// the grouping itself because the program carried none.
    pub group: Option<i64>,
    /// The members, in the order they will be picked.
    pub picks: Vec<BatchedPick>,
}

impl PickBatch {
    /// How many parts this batch carries.
    #[must_use]
    pub fn len(&self) -> usize {
        self.picks.len()
    }

    /// Whether the batch is empty. A batch this crate produces never is; the method
    /// exists because clippy is right that `len` without `is_empty` is a trap.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.picks.is_empty()
    }
}

/// Why a group could not be batched as written.
///
/// Every variant names the placement it is about, because "the job cannot be batched" is
/// not something an operator can act on and "row 47 wants head 7, which you masked" is.
#[derive(Debug, Clone, PartialEq)]
pub enum BatchRefusal {
    /// The nominated head cannot take this pick. Carries the contract's own reason.
    Head {
        /// The placement's sequence index.
        seq: i64,
        /// Its reference designator.
        refdes: String,
        /// Why the head was refused.
        refusal: HeadRefusal,
    },
    /// Two placements in one group want the same head. One gantry trip cannot pick two
    /// parts onto one nozzle.
    HeadClash {
        /// The group.
        group: i64,
        /// The contested head.
        head: HeadId,
        /// The sequence indices that both want it.
        seqs: (i64, i64),
    },
    /// The group holds more placements than the machine has heads at all.
    ///
    /// This is a *structural* defect in the program: no operator action fixes it, because
    /// the machine cannot carry that many parts in one trip however it is set up. A group
    /// that merely exceeds the heads usable *right now* is not this — that shows up as a
    /// per-placement [`BatchRefusal::Head`] naming the masked or uncalibrated head, which
    /// says what to do about it.
    TooLarge {
        /// The group.
        group: i64,
        /// How many placements it holds.
        members: usize,
        /// How many head positions the machine has fitted.
        heads: usize,
    },
    /// No nozzle is known for this placement's footprint, so no head can be matched to
    /// it. The footprint library (`fzku.txt`) is where that mapping lives.
    UnknownNozzle {
        /// The placement's sequence index.
        seq: i64,
        /// Its reference designator.
        refdes: String,
    },
    /// The nominated head cannot get its tip over the pick or the place point: the gantry
    /// would have to leave its travel. Nothing reassigns the part — the head the program
    /// nominated is the head that cannot do it, and which one should is a person's call.
    Unreachable {
        /// The placement's sequence index.
        seq: i64,
        /// Its reference designator.
        refdes: String,
        /// The nominated head.
        head: HeadId,
        /// Which half of the placement it cannot reach (the pick is tried first).
        stage: ReachStage,
        /// Why, with the distance.
        refusal: ReachRefusal,
    },
    /// Heads with the right nozzle were free, and every one of them was out of reach of the
    /// pick or the place point.
    NoReachableHead {
        /// The placement's sequence index.
        seq: i64,
        /// Its reference designator.
        refdes: String,
        /// Each free head tried, which half it failed and why.
        tried: Vec<(HeadId, ReachStage, ReachRefusal)>,
    },
    /// The placement nominates no head (the column was absent or zero) and the batcher
    /// was asked to honour the program's assignment rather than derive one.
    NoHeadNominated {
        /// The placement's sequence index.
        seq: i64,
        /// Its reference designator.
        refdes: String,
    },
}

/// How the batcher decides which head carries which part.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HeadAssignment {
    /// Use the head the program nominates (吸嘴号), and refuse if it is not available.
    ///
    /// This is the faithful mode: the program was tuned on this machine, and its head
    /// assignment may encode something the file does not say. Refusing rather than
    /// reassigning keeps that intent intact and puts the decision in front of a person.
    AsProgrammed,
    /// Ignore the nominated head and assign the first available head carrying the right
    /// nozzle.
    ///
    /// For programs that carry no head column at all — a KiCad CSV, say — and for the
    /// case where an operator has masked a head and *wants* the job replanned around it.
    /// The reassignment is visible because the caller chose this mode.
    FirstAvailable,
}

/// Batches a pick sequence against the machine's heads.
#[derive(Debug, Clone)]
pub struct Batcher {
    /// The heads as they stand right now.
    pub bank: HeadBank,
    /// Footprint → nozzle, from the footprint library. Not inferred from the footprint
    /// name: a batcher that guesses "0402 means a 501" is inventing calibration.
    pub nozzle_for_footprint: BTreeMap<String, NozzleId>,
    /// How to choose heads.
    pub assignment: HeadAssignment,
    /// Whether a head's tip can be put over a point. `None` leaves reach unchecked.
    pub reach: Option<ReachFrame>,
}

/// The result of batching a whole sequence.
#[derive(Debug, Clone, PartialEq)]
pub struct BatchPlan {
    /// The batches, in execution order.
    pub batches: Vec<PickBatch>,
    /// Everything that could not be batched, in the order found. A plan with refusals is
    /// still returned: the caller sees the whole picture at once rather than the first
    /// problem.
    pub refusals: Vec<BatchRefusal>,
}

impl BatchPlan {
    /// Total placements successfully batched.
    #[must_use]
    pub fn placed(&self) -> usize {
        self.batches.iter().map(PickBatch::len).sum()
    }

    /// The largest batch, i.e. how many heads the plan actually uses at once.
    #[must_use]
    pub fn max_batch(&self) -> usize {
        self.batches.iter().map(PickBatch::len).max().unwrap_or(0)
    }

    /// Gantry trips to the board this plan makes: one per batch.
    #[must_use]
    pub fn gantry_trips(&self) -> usize {
        self.batches.len()
    }

    /// Trips saved against picking one part at a time.
    ///
    /// ⚠ A count of trips, not a time. Turning trips into seconds needs measured
    /// acceleration limits, which this machine does not yet have.
    #[must_use]
    pub fn gantry_trips_saved(&self) -> usize {
        self.placed().saturating_sub(self.gantry_trips())
    }

    /// Whether every placement in the sequence was batched.
    #[must_use]
    pub fn is_complete(&self) -> bool {
        self.refusals.is_empty()
    }
}

impl Batcher {
    /// Batch a sequence.
    ///
    /// Groups are taken from the program's 分组 column and executed in ascending group
    /// order, with each group's members in sequence order. Placements whose group is `0`
    /// (absent) are batched one per trip under [`HeadAssignment::AsProgrammed`], and
    /// packed into head-sized batches under [`HeadAssignment::FirstAvailable`] — a
    /// program that says nothing about grouping gets no invented grouping in the faithful
    /// mode.
    #[must_use]
    pub fn batch(&self, sequence: &PickSequence) -> BatchPlan {
        let usable = self.bank.usable_count();
        let mut refusals = Vec::new();
        let mut batches = Vec::new();

        // Group in the program's own terms, preserving sequence order inside each group.
        // BTreeMap so the execution order is the group order, deterministically.
        let mut grouped: BTreeMap<i64, Vec<&PickPlace>> = BTreeMap::new();
        for p in &sequence.steps {
            grouped.entry(p.group).or_default().push(p);
        }

        for (group, members) in grouped {
            // Group 0 means "the program did not say". Those are not one batch: batching
            // parts together because they all lack a group would be inventing the intent
            // the column exists to carry.
            if group == 0 {
                self.batch_ungrouped(&members, usable, &mut batches, &mut refusals);
                continue;
            }
            match self.batch_one_group(group, &members) {
                Ok(b) => batches.push(b),
                Err(mut r) => refusals.append(&mut r),
            }
        }

        BatchPlan { batches, refusals }
    }

    /// Validate one programmed group into a batch, or collect every reason it fails.
    fn batch_one_group(
        &self,
        group: i64,
        members: &[&PickPlace],
    ) -> Result<PickBatch, Vec<BatchRefusal>> {
        // Only the structural case short-circuits. A group larger than the heads
        // *currently* usable is deliberately NOT caught here: the per-member checks below
        // name the head and the reason it is unavailable, and "head 2 is masked" is
        // something an operator can act on where "group 5 is too large" is not.
        let fitted = self.bank.all().len();
        if members.len() > fitted {
            return Err(vec![BatchRefusal::TooLarge {
                group,
                members: members.len(),
                heads: fitted,
            }]);
        }
        let mut refusals = Vec::new();
        let mut picks: Vec<BatchedPick> = Vec::new();
        let mut taken: Vec<(HeadId, i64)> = Vec::new();

        for p in members {
            let Some(nozzle) = self.nozzle_for(p) else {
                refusals.push(BatchRefusal::UnknownNozzle { seq: p.seq, refdes: p.refdes.clone() });
                continue;
            };
            let head = match self.choose_head(p, nozzle, &taken) {
                Ok(h) => h,
                Err(r) => {
                    refusals.push(r);
                    continue;
                }
            };
            if let Some(&(clash, other)) = taken.iter().find(|(h, _)| *h == head) {
                refusals.push(BatchRefusal::HeadClash { group, head: clash, seqs: (other, p.seq) });
                continue;
            }
            taken.push((head, p.seq));
            picks.push(BatchedPick { pick: (*p).clone(), head, nozzle });
        }

        if refusals.is_empty() {
            Ok(PickBatch { group: Some(group), picks })
        } else {
            Err(refusals)
        }
    }

    /// Placements the program left ungrouped.
    fn batch_ungrouped(
        &self,
        members: &[&PickPlace],
        usable: usize,
        batches: &mut Vec<PickBatch>,
        refusals: &mut Vec<BatchRefusal>,
    ) {
        let mut current: Vec<BatchedPick> = Vec::new();
        let mut taken: Vec<(HeadId, i64)> = Vec::new();
        for p in members {
            let Some(nozzle) = self.nozzle_for(p) else {
                refusals.push(BatchRefusal::UnknownNozzle { seq: p.seq, refdes: p.refdes.clone() });
                continue;
            };
            let head = match self.choose_head(p, nozzle, &taken) {
                Ok(h) => h,
                Err(r) => {
                    refusals.push(r);
                    continue;
                }
            };
            let full = current.len() >= usable.max(1);
            let clashes = taken.iter().any(|(h, _)| *h == head);
            // In `AsProgrammed` a batch of one: without a group the program has not said
            // these parts travel together, and this mode does not decide that for it.
            let one_per_trip = self.assignment == HeadAssignment::AsProgrammed;
            if (one_per_trip || full || clashes) && !current.is_empty() {
                batches.push(PickBatch { group: None, picks: std::mem::take(&mut current) });
                taken.clear();
            }
            taken.push((head, p.seq));
            current.push(BatchedPick { pick: (*p).clone(), head, nozzle });
        }
        if !current.is_empty() {
            batches.push(PickBatch { group: None, picks: current });
        }
    }

    /// The nozzle this placement's footprint needs, from the library.
    fn nozzle_for(&self, p: &PickPlace) -> Option<NozzleId> {
        self.nozzle_for_footprint.get(&p.footprint).copied()
    }

    /// Whether `head` can reach this placement's pick point and then its place point.
    /// `Ok` when no frame was supplied.
    fn reach_stage(&self, p: &PickPlace, head: HeadId) -> Result<(), (ReachStage, ReachRefusal)> {
        let Some(frame) = &self.reach else {
            return Ok(());
        };
        frame
            .check_feeder(head, p.feeder, p.pick_x_mm.zip(p.pick_y_mm))
            .map_err(|r| (ReachStage::Pick, r))?;
        frame.check(head, p.place_x_mm, p.place_y_mm).map_err(|r| (ReachStage::Place, r))?;
        Ok(())
    }

    /// Which head carries this pick, under the configured assignment mode.
    fn choose_head(
        &self,
        p: &PickPlace,
        nozzle: NozzleId,
        taken: &[(HeadId, i64)],
    ) -> Result<HeadId, BatchRefusal> {
        match self.assignment {
            HeadAssignment::AsProgrammed => {
                if p.nozzle <= 0 {
                    return Err(BatchRefusal::NoHeadNominated {
                        seq: p.seq,
                        refdes: p.refdes.clone(),
                    });
                }
                let head = HeadId(u8::try_from(p.nozzle).unwrap_or(u8::MAX));
                self.bank.admits(head, nozzle).map_err(|refusal| BatchRefusal::Head {
                    seq: p.seq,
                    refdes: p.refdes.clone(),
                    refusal,
                })?;
                self.reach_stage(p, head).map(|()| head).map_err(|(stage, refusal)| {
                    BatchRefusal::Unreachable {
                        seq: p.seq,
                        refdes: p.refdes.clone(),
                        head,
                        stage,
                        refusal,
                    }
                })
            }
            HeadAssignment::FirstAvailable => {
                let mut tried: Vec<(HeadId, ReachStage, ReachRefusal)> = Vec::new();
                let mut any_free = false;
                for h in self
                    .bank
                    .available_with(nozzle)
                    .map(|h| h.head)
                    .filter(|h| !taken.iter().any(|(t, _)| t == h))
                {
                    any_free = true;
                    match self.reach_stage(p, h) {
                        Ok(()) => return Ok(h),
                        Err((stage, refusal)) => tried.push((h, stage, refusal)),
                    }
                }
                if any_free {
                    return Err(BatchRefusal::NoReachableHead {
                        seq: p.seq,
                        refdes: p.refdes.clone(),
                        tried,
                    });
                }
                Err(BatchRefusal::Head {
                    seq: p.seq,
                    refdes: p.refdes.clone(),
                    // No *specific* head was refused — none was free with this nozzle. The
                    // nearest true statement is that head 0 (which never exists) was not
                    // admitted, so say it plainly instead.
                    refusal: HeadRefusal::UnknownHead(HeadId(0)),
                })
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use smt_contract::head::{HeadBank, HeadOffset, HEAD_POSITIONS};
    use smt_job::fetch::{FetchStrategy, FileOrder};
    use smt_job::JobPlan;

    /// Four 0201s on feeder 16, programmed into one group of four on heads 1-4.
    const GROUPED: &str = "===***贴放文件***===\r\n\
        1,0201/R4K7,1.0,1.0,0,16,1,5,0,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
        2,0201/R4K7,2.0,2.0,0,16,2,5,0,运行,试贴,读取,删除,上移,下移,False,R2,\r\n\
        3,0201/R4K7,3.0,3.0,0,16,3,5,0,运行,试贴,读取,删除,上移,下移,False,R3,\r\n\
        4,0201/R4K7,4.0,4.0,0,16,4,5,0,运行,试贴,读取,删除,上移,下移,False,R4,\r\n\
        ===***飞达坐标数据***===\r\n\
        16,0201/R4K7,0201,-100.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";

    fn bank_with(calibrated: &[u8]) -> HeadBank {
        let mut b = HeadBank::as_built().expect("builds");
        for &h in calibrated {
            b.record_calibration(HeadId(h), HeadOffset { x_mm: 0.0, y_mm: 0.0 }, 1)
                .expect("head exists");
        }
        b
    }

    /// Heads 1-2 carry a 501 and 3-4 a 503, so the library must say 0201 needs both to
    /// fill a batch of four. It does not — so the fixture maps 0201 to the 501 and the
    /// group of four is expected to fail on nozzle, which is the honest outcome.
    fn library(nozzle: u16) -> BTreeMap<String, NozzleId> {
        let mut m = BTreeMap::new();
        m.insert("0201".to_owned(), NozzleId(nozzle));
        m
    }

    fn sequence(text: &str) -> (JobPlan, PickSequence) {
        let job = JobPlan::parse(text.as_bytes()).expect("job parses");
        let seq = FileOrder.plan(&job);
        (job, seq)
    }

    #[test]
    fn a_programmed_group_becomes_one_gantry_trip() {
        // Heads 1 and 2 both carry 501s; program a group of two onto them.
        let text = "===***贴放文件***===\r\n\
            1,0201/R4K7,1.0,1.0,0,16,1,5,0,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
            2,0201/R4K7,2.0,2.0,0,16,2,5,0,运行,试贴,读取,删除,上移,下移,False,R2,\r\n\
            ===***飞达坐标数据***===\r\n\
            16,0201/R4K7,0201,-100.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";
        let (_job, seq) = sequence(text);
        let b = Batcher {
            bank: bank_with(&[1, 2]),
            nozzle_for_footprint: library(501),
            assignment: HeadAssignment::AsProgrammed,
            reach: None,
        };
        let plan = b.batch(&seq);
        assert!(plan.is_complete(), "refusals: {:?}", plan.refusals);
        assert_eq!(plan.batches.len(), 1, "one group, one trip");
        assert_eq!(plan.placed(), 2);
        assert_eq!(plan.max_batch(), 2);
        assert_eq!(plan.gantry_trips(), 1);
        assert_eq!(plan.gantry_trips_saved(), 1, "two parts, one trip instead of two");
        assert_eq!(plan.batches[0].group, Some(5));
        assert_eq!(plan.batches[0].picks[0].head, HeadId(1));
        assert_eq!(plan.batches[0].picks[1].head, HeadId(2));
    }

    #[test]
    fn masking_a_head_refuses_the_group_it_names_rather_than_reassigning() {
        let text = "===***贴放文件***===\r\n\
            1,0201/R4K7,1.0,1.0,0,16,1,5,0,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
            2,0201/R4K7,2.0,2.0,0,16,2,5,0,运行,试贴,读取,删除,上移,下移,False,R2,\r\n\
            ===***飞达坐标数据***===\r\n\
            16,0201/R4K7,0201,-100.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";
        let (_job, seq) = sequence(text);
        let mut bank = bank_with(&[1, 2]);
        bank.set_masked(HeadId(2), true).expect("head exists");
        let b = Batcher {
            bank,
            nozzle_for_footprint: library(501),
            assignment: HeadAssignment::AsProgrammed,
            reach: None,
        };
        let plan = b.batch(&seq);
        // ⚠ The whole point: the part does NOT quietly move to head 1.
        assert!(plan.batches.is_empty());
        match plan.refusals.as_slice() {
            [BatchRefusal::Head { seq, refdes, refusal }] => {
                assert_eq!((*seq, refdes.as_str()), (2, "R2"));
                assert_eq!(*refusal, HeadRefusal::Masked(HeadId(2)));
            }
            other => panic!("expected one masked-head refusal, got {other:?}"),
        }
    }

    #[test]
    fn an_uncalibrated_head_cannot_be_batched_onto() {
        let text = "===***贴放文件***===\r\n\
            1,0201/R4K7,1.0,1.0,0,16,1,5,0,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
            ===***飞达坐标数据***===\r\n\
            16,0201/R4K7,0201,-100.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";
        let (_job, seq) = sequence(text);
        // Nothing calibrated at all — the as-built machine.
        let b = Batcher {
            bank: HeadBank::as_built().expect("builds"),
            nozzle_for_footprint: library(501),
            assignment: HeadAssignment::AsProgrammed,
            reach: None,
        };
        let plan = b.batch(&seq);
        assert!(plan.batches.is_empty());
        assert!(matches!(
            plan.refusals.as_slice(),
            [BatchRefusal::Head { refusal: HeadRefusal::NotCalibrated(HeadId(1)), .. }]
        ));
    }

    #[test]
    fn a_group_beyond_the_calibrated_heads_names_each_head_not_the_group() {
        let (_job, seq) = sequence(GROUPED);
        // Heads 1 and 2 carry the 501 this part needs; the group of four also wants heads
        // 3 and 4, which carry 503s. The operator needs to know *which* heads and why,
        // not that "the group is too big".
        let b = Batcher {
            bank: bank_with(&[1, 2]),
            nozzle_for_footprint: library(501),
            assignment: HeadAssignment::AsProgrammed,
            reach: None,
        };
        let plan = b.batch(&seq);
        assert!(plan.batches.is_empty(), "a group is all-or-nothing");
        let named: Vec<_> = plan
            .refusals
            .iter()
            .map(|r| match r {
                BatchRefusal::Head { seq, refusal, .. } => (*seq, *refusal),
                other => panic!("expected per-head refusals, got {other:?}"),
            })
            .collect();
        assert_eq!(
            named,
            vec![
                (
                    3,
                    HeadRefusal::WrongNozzle {
                        head: HeadId(3),
                        required: NozzleId(501),
                        fitted: NozzleId(503),
                    },
                ),
                (
                    4,
                    HeadRefusal::WrongNozzle {
                        head: HeadId(4),
                        required: NozzleId(501),
                        fitted: NozzleId(503),
                    },
                ),
            ]
        );
    }

    #[test]
    fn a_group_larger_than_the_gantry_has_positions_is_a_structural_refusal() {
        // Thirteen parts in one group on a twelve-position gantry. No amount of fitting,
        // calibrating or un-masking makes this run, so it is refused as one fact about the
        // program rather than as thirteen complaints about heads.
        let mut text = String::from("===***贴放文件***===\r\n");
        for i in 1..=13 {
            text.push_str(&format!(
                "{i},0201/R4K7,{i}.0,{i}.0,0,16,{i},5,0,运行,试贴,读取,删除,上移,下移,False,R{i},\r\n"
            ));
        }
        text.push_str(
            "===***飞达坐标数据***===\r\n\
            16,0201/R4K7,0201,-100.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n",
        );
        let (_job, seq) = sequence(&text);
        let b = Batcher {
            bank: bank_with(&[1, 2, 3, 4, 5, 6, 7, 8]),
            nozzle_for_footprint: library(501),
            assignment: HeadAssignment::AsProgrammed,
            reach: None,
        };
        let plan = b.batch(&seq);
        match plan.refusals.as_slice() {
            [BatchRefusal::TooLarge { group, members, heads }] => {
                assert_eq!((*group, *members, *heads), (5, 13, HEAD_POSITIONS));
            }
            other => panic!("expected a size refusal naming both counts, got {other:?}"),
        }
    }

    #[test]
    fn two_placements_wanting_one_head_is_a_clash_not_a_silent_drop() {
        let text = "===***贴放文件***===\r\n\
            1,0201/R4K7,1.0,1.0,0,16,1,5,0,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
            2,0201/R4K7,2.0,2.0,0,16,1,5,0,运行,试贴,读取,删除,上移,下移,False,R2,\r\n\
            ===***飞达坐标数据***===\r\n\
            16,0201/R4K7,0201,-100.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";
        let (_job, seq) = sequence(text);
        let b = Batcher {
            bank: bank_with(&[1, 2]),
            nozzle_for_footprint: library(501),
            assignment: HeadAssignment::AsProgrammed,
            reach: None,
        };
        let plan = b.batch(&seq);
        match plan.refusals.as_slice() {
            [BatchRefusal::HeadClash { group, head, seqs }] => {
                assert_eq!((*group, *head, *seqs), (5, HeadId(1), (1, 2)));
            }
            other => panic!("expected a head clash, got {other:?}"),
        }
    }

    #[test]
    fn first_available_replans_around_a_masked_head_because_the_caller_asked() {
        let text = "===***贴放文件***===\r\n\
            1,0201/R4K7,1.0,1.0,0,16,2,5,0,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
            ===***飞达坐标数据***===\r\n\
            16,0201/R4K7,0201,-100.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";
        let (_job, seq) = sequence(text);
        let mut bank = bank_with(&[1, 2]);
        bank.set_masked(HeadId(2), true).expect("head exists");
        let b = Batcher {
            bank,
            nozzle_for_footprint: library(501),
            assignment: HeadAssignment::FirstAvailable,
            reach: None,
        };
        let plan = b.batch(&seq);
        assert!(plan.is_complete(), "refusals: {:?}", plan.refusals);
        // The program said head 2; head 2 is masked; this mode was asked to reassign.
        assert_eq!(plan.batches[0].picks[0].head, HeadId(1));
    }

    #[test]
    fn a_footprint_the_library_does_not_know_is_refused_not_guessed() {
        let text = "===***贴放文件***===\r\n\
            1,QFN20/PY32,1.0,1.0,0,16,1,5,0,运行,试贴,读取,删除,上移,下移,False,U1,\r\n\
            ===***飞达坐标数据***===\r\n\
            16,QFN20/PY32,QFN20,-100.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";
        let (_job, seq) = sequence(text);
        let b = Batcher {
            bank: bank_with(&[1]),
            nozzle_for_footprint: library(501), // knows 0201 only
            assignment: HeadAssignment::AsProgrammed,
            reach: None,
        };
        let plan = b.batch(&seq);
        assert!(matches!(
            plan.refusals.as_slice(),
            [BatchRefusal::UnknownNozzle { refdes, .. }] if refdes == "U1"
        ));
    }

    #[test]
    fn an_ungrouped_program_is_one_trip_per_part_in_the_faithful_mode() {
        // Group column 0 throughout: the program says nothing about batching.
        let text = "===***贴放文件***===\r\n\
            1,0201/R4K7,1.0,1.0,0,16,1,0,0,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
            2,0201/R4K7,2.0,2.0,0,16,2,0,0,运行,试贴,读取,删除,上移,下移,False,R2,\r\n\
            ===***飞达坐标数据***===\r\n\
            16,0201/R4K7,0201,-100.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";
        let (_job, seq) = sequence(text);
        let faithful = Batcher {
            bank: bank_with(&[1, 2]),
            nozzle_for_footprint: library(501),
            assignment: HeadAssignment::AsProgrammed,
            reach: None,
        };
        let plan = faithful.batch(&seq);
        assert_eq!(plan.gantry_trips(), 2, "no group means no invented batching");
        assert_eq!(plan.gantry_trips_saved(), 0);

        // Asked to derive the grouping, the same parts share a trip.
        let derived = Batcher {
            bank: bank_with(&[1, 2]),
            nozzle_for_footprint: library(501),
            assignment: HeadAssignment::FirstAvailable,
            reach: None,
        };
        let plan = derived.batch(&seq);
        assert_eq!(plan.gantry_trips(), 1);
        assert_eq!(plan.placed(), 2);
    }

    // --- reach ---------------------------------------------------------------------------

    use crate::reach::{GantryEnvelope, HeadReachOffset};

    /// The two-part group of `a_programmed_group_becomes_one_gantry_trip`: pick point
    /// (-100, -400) from the feeder table, place points (1, 1) and (2, 2), heads 1 and 2.
    const TWO_PARTS: &str = "===***贴放文件***===\r\n\
        1,0201/R4K7,1.0,1.0,0,16,1,5,0,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
        2,0201/R4K7,2.0,2.0,0,16,2,5,0,运行,试贴,读取,删除,上移,下移,False,R2,\r\n\
        ===***飞达坐标数据***===\r\n\
        16,0201/R4K7,0201,-100.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";

    /// Head 1 at offset 0, head 2 at offset `off2`, top link zero, and this travel.
    fn frame(x: (f64, f64), y: (f64, f64), off2: f64) -> ReachFrame {
        let mut offsets = BTreeMap::new();
        offsets.insert(HeadId(1), HeadReachOffset { x_mm: 0.0, y_mm: 0.0, measured: true });
        offsets.insert(HeadId(2), HeadReachOffset { x_mm: off2, y_mm: 0.0, measured: true });
        ReachFrame::new(
            GantryEnvelope::new(x.0, x.1, y.0, y.1).expect("travel"),
            (0.0, 0.0),
            offsets,
        )
        .expect("frame")
    }

    #[test]
    fn a_programmed_head_that_cannot_reach_the_place_point_is_refused_not_swapped() {
        // Travel x -300..-50: the pick (-100) is inside for head 1 (offset 0), the place
        // (1.0) is 51 mm above the upper limit. Head 2 (offset 100) reaches both.
        let (_job, seq) = sequence(TWO_PARTS);
        let b = Batcher {
            bank: bank_with(&[1, 2]),
            nozzle_for_footprint: library(501),
            assignment: HeadAssignment::AsProgrammed,
            reach: Some(frame((-300.0, -50.0), (-500.0, 10.0), 100.0)),
        };
        let plan = b.batch(&seq);
        assert!(plan.batches.is_empty(), "the group is refused whole, not split");
        assert_eq!(plan.refusals.len(), 1, "{:?}", plan.refusals);
        match plan.refusals.first() {
            Some(BatchRefusal::Unreachable { seq, refdes, head, stage, refusal }) => {
                assert_eq!(
                    (*seq, refdes.as_str(), *head, *stage),
                    (1, "R1", HeadId(1), ReachStage::Place)
                );
                assert!(
                    refusal.describe().contains("X 51.000 mm above the upper limit -50.000"),
                    "{}",
                    refusal.describe()
                );
            }
            other => panic!("expected Unreachable, got {other:?}"),
        }
    }

    #[test]
    fn reach_is_asked_of_the_pick_point_first() {
        // Head 2 at offset 601: the pick would need x = -100 - 601 = -701, below -700.
        let (_job, seq) = sequence(TWO_PARTS);
        let b = Batcher {
            bank: bank_with(&[1, 2]),
            nozzle_for_footprint: library(501),
            assignment: HeadAssignment::AsProgrammed,
            reach: Some(frame((-700.0, 700.0), (-700.0, 700.0), 601.0)),
        };
        let plan = b.batch(&seq);
        match plan.refusals.first() {
            Some(BatchRefusal::Unreachable { head, stage, .. }) => {
                assert_eq!((*head, *stage), (HeadId(2), ReachStage::Pick));
            }
            other => panic!("expected Unreachable, got {other:?}"),
        }
        // At 600 the pick is exactly on the limit, which is inside.
        let b = Batcher { reach: Some(frame((-700.0, 700.0), (-700.0, 700.0), 600.0)), ..b };
        assert!(b.batch(&seq).is_complete());
    }

    #[test]
    fn first_available_takes_the_first_head_that_can_reach_and_not_a_head_already_taken() {
        // Same travel as the first test. Placement 1: head 1 cannot reach the place point, head
        // 2 can, so head 2 carries it. Placement 2: head 2 is taken and head 1 still cannot
        // reach, so there is no reachable head, and the refusal says what was tried.
        let (_job, seq) = sequence(TWO_PARTS);
        let b = Batcher {
            bank: bank_with(&[1, 2]),
            nozzle_for_footprint: library(501),
            assignment: HeadAssignment::FirstAvailable,
            reach: Some(frame((-300.0, -50.0), (-500.0, 10.0), 100.0)),
        };
        let plan = b.batch(&seq);
        assert!(plan.batches.is_empty());
        match plan.refusals.first() {
            Some(BatchRefusal::NoReachableHead { seq, tried, .. }) => {
                assert_eq!(*seq, 2);
                assert_eq!(tried.len(), 1);
                assert_eq!(
                    tried.first().map(|(h, s, _)| (*h, *s)),
                    Some((HeadId(1), ReachStage::Place))
                );
            }
            other => panic!("expected NoReachableHead, got {other:?}"),
        }
    }

    #[test]
    fn first_available_skips_a_head_that_cannot_reach_for_one_that_can() {
        // One part only: head 1 cannot reach the place point, head 2 can: head 2 is chosen.
        let text = "===***贴放文件***===\r\n\
            1,0201/R4K7,1.0,1.0,0,16,1,5,0,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
            ===***飞达坐标数据***===\r\n\
            16,0201/R4K7,0201,-100.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";
        let (_job, seq) = sequence(text);
        let b = Batcher {
            bank: bank_with(&[1, 2]),
            nozzle_for_footprint: library(501),
            assignment: HeadAssignment::FirstAvailable,
            reach: Some(frame((-300.0, -50.0), (-500.0, 10.0), 100.0)),
        };
        let plan = b.batch(&seq);
        assert!(plan.is_complete(), "{:?}", plan.refusals);
        assert_eq!(
            plan.batches.first().and_then(|b| b.picks.first()).map(|p| p.head),
            Some(HeadId(2))
        );
    }

    #[test]
    fn a_declared_pair_is_refused_at_the_pick_although_the_arithmetic_reaches() {
        // Both heads reach pick and place on this travel; the owner declared head 2 cannot
        // pick from feeder 16 (the feeder of TWO_PARTS), so the group is refused at the pick.
        let (_job, seq) = sequence(TWO_PARTS);
        let declared = vec![crate::reach::DeclaredReach {
            head: HeadId(2),
            first_feeder: 16,
            last_feeder: 16,
            side: crate::reach::Side::Low,
            by: "the owner".to_owned(),
            on: "2026-10-28".to_owned(),
        }];
        let wide = || frame((-700.0, 700.0), (-700.0, 700.0), 100.0);
        let b = Batcher {
            bank: bank_with(&[1, 2]),
            nozzle_for_footprint: library(501),
            assignment: HeadAssignment::AsProgrammed,
            reach: Some(wide()),
        };
        assert!(b.batch(&seq).is_complete(), "no declaration, no refusal");
        let b = Batcher { reach: Some(wide().with_declared(declared)), ..b };
        let plan = b.batch(&seq);
        match plan.refusals.first() {
            Some(BatchRefusal::Unreachable { head, stage, refusal, .. }) => {
                assert_eq!((*head, *stage), (HeadId(2), ReachStage::Pick));
                assert!(
                    matches!(
                        refusal,
                        ReachRefusal::Declared {
                            geometry: crate::reach::GeometryVerdict::Disagrees,
                            ..
                        }
                    ),
                    "{refusal:?}"
                );
            }
            other => panic!("expected Unreachable, got {other:?}"),
        }
    }

    #[test]
    fn without_a_reach_frame_the_same_group_batches() {
        let (_job, seq) = sequence(TWO_PARTS);
        let b = Batcher {
            bank: bank_with(&[1, 2]),
            nozzle_for_footprint: library(501),
            assignment: HeadAssignment::AsProgrammed,
            reach: None,
        };
        assert!(b.batch(&seq).is_complete());
    }
}
