//! Which heads may pick from which feeder, and why not for the rest.
//!
//! The operator's question is a practical one: *these feeders can only be picked by
//! nozzles 1 and 2, those only by 7 and 8* — and knowing it before a run is what lets a
//! feeder be moved to a better slot instead of a job stalling halfway through.
//!
//! Every fact needed for that answer already exists in the workspace; nothing here
//! invents one:
//!
//! * a placement names a **feeder** and a **footprint** ([`smt_job::fetch::PickPlace`]);
//! * the footprint library says which **nozzle** that footprint needs (`fzku.txt`
//!   column 2, `smt_contract::migration`);
//! * [`smt_contract::head::HeadBank`] says which heads carry that nozzle, are not
//!   masked, and have been measured ([`smt_contract::head::HeadBank::admits`]).
//!
//! This module composes the three per feeder. It is a **view**, not a decision: it picks
//! no head, reorders nothing, and changes no state.
//!
//! A fourth fact joins them when the caller supplies one: whether the head's tip can be
//! **put over the feeder's pocket at all** ([`crate::reach`]). The eight nozzles are spread
//! over 155 mm of X, so the pockets at each end of the feeder bank are out of reach of
//! some of them; a head that carries the right nozzle, unmasked and measured, is still not
//! eligible for a feeder it cannot reach. Without a [`crate::reach::ReachFrame`] this
//! module behaves exactly as before and says nothing about reach. A frame that carries the
//! owner's declared pairs ([`crate::reach::DeclaredReach`]) refuses them here too, also for
//! a feeder whose pick point is unknown.
//!
//! # Why the refusals are carried, not summarised away
//!
//! A feeder with no eligible head is not one fact but several different ones — the
//! nozzle is not fitted anywhere, or the heads that carry it are masked, or they carry
//! it and have never been measured. Each has a different fix and a different person to
//! do it, so each refusal is kept with the head it is about
//! ([`smt_contract::head::HeadRefusal::describe`] renders the line).
//!
//! ⚠ **Today this reports no eligible head for anything**, because
//! `HeadBank::as_built()` has `usable_count() == 0`: no head on this machine has been
//! measured against the flight camera yet. That is the honest state, not a defect here —
//! an eligibility table that claimed otherwise would be claiming a calibration nobody
//! has taken. Run the per-nozzle bottom-camera calibration and the same table fills in.
//!
//! ⚠ **Nozzle fitment is an operator input, not a sensor reading** — this machine has no
//! nozzle-ID sensor (`smt_contract::migration`, the nozzle-identity gap). A table built
//! from a mis-entered fitment is wrong in exactly the way nothing downstream can catch.
//!
//! # ⚠ Safety
//!
//! Eligibility is a planning view and grants nothing. The machine's E-stop cuts motor
//! power and needs a person to press it; there is no redundant channel, no external
//! device monitoring and no guard interlock (`docs/SAFETY-RESIDUALS.md`). Nothing in
//! this module may be read as permission to move.

use std::collections::{BTreeMap, BTreeSet};

use smt_contract::head::{HeadBank, HeadRefusal};
use smt_contract::pneumatic::{HeadId, NozzleId};
use smt_job::fetch::PickSequence;

use crate::reach::{ranges_text, ReachFrame, ReachRefusal};

/// Why a feeder's parts cannot be resolved to a nozzle at all.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FeederDefect {
    /// The footprint is not in the footprint library, so the nozzle it needs is unknown.
    ///
    /// ⚠ Never resolved by guessing from the footprint name: "0402 needs a 501" is a
    /// calibration claim, and an invented one places a part with the wrong tip.
    UnknownFootprint {
        /// The footprint as the program writes it.
        footprint: String,
    },
    /// Placements on this feeder disagree about which footprint sits there.
    ///
    /// Each distinct footprint is reported with the nozzle it resolves to, so the
    /// operator can see whether the disagreement matters (two footprints needing the
    /// same nozzle is harmless) or not.
    MixedFootprints {
        /// The distinct footprints found on this feeder, in sorted order.
        footprints: Vec<String>,
    },
}

/// What one feeder needs, and which heads can give it.
#[derive(Debug, Clone, PartialEq)]
pub struct FeederEligibility {
    /// The feeder number as the program writes it.
    pub feeder: i64,
    /// The distinct footprints the program picks from this feeder, sorted.
    pub footprints: Vec<String>,
    /// The nozzle those footprints need. `None` when [`FeederEligibility::defects`]
    /// says why it could not be determined.
    pub nozzle: Option<NozzleId>,
    /// How many placements in the sequence come from this feeder.
    pub placements: usize,
    /// The heads that may pick from this feeder right now, in head order.
    pub eligible: Vec<HeadId>,
    /// Every head that may not, with the reason, in head order.
    pub refused: Vec<HeadRefusal>,
    /// Heads that would otherwise be eligible but whose tip cannot be put over this
    /// feeder's pocket, with the reason, in head order. Empty when no
    /// [`EligibilityView::reach`] was supplied.
    pub unreachable: Vec<(HeadId, ReachRefusal)>,
    /// Why the nozzle could not be resolved, when it could not.
    pub defects: Vec<FeederDefect>,
}

impl FeederEligibility {
    /// Can anything pick from this feeder as the machine stands?
    #[must_use]
    pub fn is_pickable(&self) -> bool {
        !self.eligible.is_empty()
    }

    /// One line for an operator: the heads that may pick, or the reasons none may.
    ///
    /// The refusals are **not** collapsed into "no head available": the fix for a masked
    /// head and the fix for an unmeasured one are different jobs.
    #[must_use]
    pub fn describe(&self) -> String {
        if let Some(d) = self.defects.first() {
            return match d {
                FeederDefect::UnknownFootprint { footprint } => format!(
                    "feeder {}: footprint {footprint} is not in the footprint library, so the nozzle it needs is unknown",
                    self.feeder
                ),
                FeederDefect::MixedFootprints { footprints } => format!(
                    "feeder {}: the program picks {} different footprints from this one feeder ({}), which do not agree on a nozzle",
                    self.feeder,
                    footprints.len(),
                    footprints.join(", ")
                ),
            };
        }
        if self.eligible.is_empty() {
            let mut reasons: Vec<String> = self.refused.iter().map(|r| r.describe()).collect();
            reasons.extend(self.unreachable.iter().map(|(h, r)| match r {
                ReachRefusal::Outside { .. } | ReachRefusal::Declared { .. } => r.describe(),
                other => format!("head {}: {}", h.0, other.describe()),
            }));
            return format!(
                "feeder {}: no head can pick from it — {}",
                self.feeder,
                if reasons.is_empty() {
                    "this machine has no head positions at all".to_owned()
                } else {
                    reasons.join("; ")
                }
            );
        }
        let heads: Vec<String> = self.eligible.iter().map(|h| h.0.to_string()).collect();
        let mut line = format!(
            "feeder {}: heads {} may pick (nozzle {})",
            self.feeder,
            heads.join(", "),
            self.nozzle.map_or_else(|| "?".to_owned(), |n| n.0.to_string())
        );
        if !self.unreachable.is_empty() {
            let lost: Vec<String> = self.unreachable.iter().map(|(h, _)| h.0.to_string()).collect();
            line.push_str(&format!("; heads {} cannot reach it", lost.join(", ")));
        }
        line
    }
}

/// The eligibility of every feeder a job uses.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct EligibilityMap {
    /// One entry per feeder the sequence picks from, in feeder order.
    pub feeders: Vec<FeederEligibility>,
}

impl EligibilityMap {
    /// The feeders nothing can pick from as the machine stands.
    ///
    /// ⚠ A job with any of these cannot run to completion: those placements have no
    /// legal head, and the run would stall or place from a head that should not place.
    pub fn blocked(&self) -> impl Iterator<Item = &FeederEligibility> {
        self.feeders.iter().filter(|f| !f.is_pickable())
    }

    /// Placements that sit on a blocked feeder — how much of the job is affected.
    #[must_use]
    pub fn blocked_placements(&self) -> usize {
        self.blocked().map(|f| f.placements).sum()
    }

    /// For each head, the feeders it cannot reach, ascending — the shape the operator asks
    /// in ("nozzle 8 cannot pick from feeders 1 to 6"). A head that reaches every feeder
    /// of the job is absent.
    #[must_use]
    pub fn unreachable_by_head(&self) -> BTreeMap<HeadId, Vec<i64>> {
        let mut out: BTreeMap<HeadId, Vec<i64>> = BTreeMap::new();
        for f in &self.feeders {
            for (h, _) in &f.unreachable {
                out.entry(*h).or_default().push(f.feeder);
            }
        }
        out
    }

    /// [`EligibilityMap::unreachable_by_head`] as one line per head, feeders as ranges:
    /// `head 8: feeders 1-6`.
    #[must_use]
    pub fn unreachable_report(&self) -> Vec<String> {
        self.unreachable_by_head()
            .into_iter()
            .map(|(h, ids)| format!("head {}: feeders {}", h.0, ranges_text(&ids)))
            .collect()
    }

    /// Feeders grouped by the exact set of heads that may pick from them.
    ///
    /// This is the operator's own question in its natural shape: the key is a set of
    /// heads ("1, 2") and the value is every feeder only those heads can serve. An empty
    /// key is the blocked group.
    #[must_use]
    pub fn by_head_set(&self) -> BTreeMap<Vec<u8>, Vec<i64>> {
        let mut out: BTreeMap<Vec<u8>, Vec<i64>> = BTreeMap::new();
        for f in &self.feeders {
            let key: Vec<u8> = f.eligible.iter().map(|h| h.0).collect();
            out.entry(key).or_default().push(f.feeder);
        }
        out
    }
}

/// Builds an [`EligibilityMap`] from a sequence, the footprint library and the bank.
///
/// Holds exactly what [`crate::batch::Batcher`] holds, minus the head-assignment policy:
/// eligibility is about what the machine *can* do, not about what a strategy *would*
/// choose.
#[derive(Debug, Clone)]
pub struct EligibilityView {
    /// The heads as they stand right now.
    pub bank: HeadBank,
    /// Footprint → nozzle, from the footprint library. Never inferred from the name.
    pub nozzle_for_footprint: BTreeMap<String, NozzleId>,
    /// Whether a head's tip can be put over a feeder's pocket. `None` leaves reach
    /// unchecked, which is how this view behaved before reach existed — and says nothing
    /// about whether the heads can in fact get there.
    ///
    /// With a frame, a feeder whose placements carry no pick point, or disagree about it,
    /// has **no** eligible head: an unchecked pick is not a reachable one.
    pub reach: Option<ReachFrame>,
}

/// What the placements of one feeder say about where its pocket is.
#[derive(Debug, Clone, Copy, PartialEq)]
enum PickPoint {
    Known(f64, f64),
    Unknown,
    Disagree,
}

impl EligibilityView {
    /// Build the view.
    #[must_use]
    pub fn of(&self, sequence: &PickSequence) -> EligibilityMap {
        // Feeder -> the footprints seen on it, and how many placements. BTreeMap so the
        // output is in feeder order, deterministically.
        let mut seen: BTreeMap<i64, (BTreeSet<String>, usize, Option<PickPoint>)> = BTreeMap::new();
        for p in &sequence.steps {
            let here = match (p.pick_x_mm, p.pick_y_mm) {
                (Some(x), Some(y)) => PickPoint::Known(x, y),
                _ => PickPoint::Unknown,
            };
            let e = seen.entry(p.feeder).or_insert_with(|| (BTreeSet::new(), 0, None));
            e.0.insert(p.footprint.clone());
            e.1 += 1;
            // One pocket per feeder: the first placement sets it, a later one that differs
            // or has none makes the feeder's point unusable rather than picking a winner.
            e.2 = Some(match (e.2, here) {
                (None, h) => h,
                (Some(PickPoint::Known(ax, ay)), PickPoint::Known(bx, by))
                    if ax == bx && ay == by =>
                {
                    PickPoint::Known(ax, ay)
                }
                (Some(PickPoint::Unknown), _) | (_, PickPoint::Unknown) => PickPoint::Unknown,
                _ => PickPoint::Disagree,
            });
        }

        let feeders = seen
            .into_iter()
            .map(|(feeder, (footprints, placements, point))| {
                self.one(
                    feeder,
                    footprints.into_iter().collect(),
                    placements,
                    point.unwrap_or(PickPoint::Unknown),
                )
            })
            .collect();
        EligibilityMap { feeders }
    }

    /// Build the view for the feeders of a single placement set.
    fn one(
        &self,
        feeder: i64,
        footprints: Vec<String>,
        placements: usize,
        point: PickPoint,
    ) -> FeederEligibility {
        let mut defects = Vec::new();

        // Resolve each footprint independently, then require agreement. Two footprints
        // on one feeder needing the SAME nozzle is fine and common (a feeder holds one
        // tape; the program may name the part two ways). Two needing different nozzles
        // is a real contradiction and is reported rather than resolved by picking one.
        let mut nozzles: BTreeSet<NozzleId> = BTreeSet::new();
        for fp in &footprints {
            match self.nozzle_for_footprint.get(fp) {
                Some(n) => {
                    nozzles.insert(*n);
                }
                None => defects.push(FeederDefect::UnknownFootprint { footprint: fp.clone() }),
            }
        }
        if nozzles.len() > 1 {
            defects.push(FeederDefect::MixedFootprints { footprints: footprints.clone() });
        }

        let nozzle = if defects.is_empty() { nozzles.iter().next().copied() } else { None };

        let mut eligible = Vec::new();
        let mut refused = Vec::new();
        let mut unreachable = Vec::new();
        if let Some(n) = nozzle {
            for cfg in self.bank.all() {
                match self.bank.admits(cfg.head, n) {
                    Ok(_) => match &self.reach {
                        None => eligible.push(cfg.head),
                        Some(frame) => {
                            let geometry = match point {
                                PickPoint::Known(x, y) => frame.check(cfg.head, x, y).map(|_| ()),
                                PickPoint::Unknown => Err(ReachRefusal::PointUnknown),
                                PickPoint::Disagree => Err(ReachRefusal::PointsDisagree),
                            };
                            // The owner's declared pairs outrank the arithmetic, also when it
                            // has no pocket to work from.
                            match frame.judge_feeder(cfg.head, feeder, geometry) {
                                Ok(()) => eligible.push(cfg.head),
                                Err(r) => unreachable.push((cfg.head, r)),
                            }
                        }
                    },
                    Err(r) => refused.push(r),
                }
            }
        }

        FeederEligibility {
            feeder,
            footprints,
            nozzle,
            placements,
            eligible,
            refused,
            unreachable,
            defects,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::reach::GeometryVerdict;
    use smt_contract::head::{HeadCalibration, HeadConfig, HeadOffset, NozzleFitment};
    use smt_job::fetch::PickPlace;

    fn pick(seq: i64, feeder: i64, footprint: &str) -> PickPlace {
        PickPlace {
            seq,
            refdes: format!("R{seq}"),
            footprint: footprint.to_owned(),
            panel_index: 1,
            feeder,
            pick_x_mm: Some(10.0),
            pick_y_mm: Some(20.0),
            place_x_mm: 1.0,
            place_y_mm: 2.0,
            rotation_deg: 0.0,
            nozzle: 0,
            group: 0,
            angle_compensation_deg: 0,
        }
    }

    fn sequence(steps: Vec<PickPlace>) -> PickSequence {
        PickSequence { steps, feeder_changes: 0 }
    }

    /// A bank where heads 1..=n carry `nozzle` and are measured, so something is usable.
    /// Built explicitly because `HeadBank::as_built()` is deliberately unusable.
    fn bank_with(fitted: &[(u8, u16)]) -> HeadBank {
        let heads = fitted
            .iter()
            .map(|(h, n)| {
                let head = HeadId(*h);
                let mut cfg = HeadConfig::vacant(head).expect("vacant head");
                cfg.fitment = NozzleFitment::Fitted(NozzleId(*n));
                cfg.masked = false;
                cfg.calibration = HeadCalibration::Measured {
                    offset: HeadOffset { x_mm: 0.0, y_mm: 0.0 },
                    at_unix_millis: 0,
                };
                cfg
            })
            .collect();
        HeadBank::new(heads).expect("bank")
    }

    fn view(fitted: &[(u8, u16)], library: &[(&str, u16)]) -> EligibilityView {
        EligibilityView {
            bank: bank_with(fitted),
            nozzle_for_footprint: library
                .iter()
                .map(|(f, n)| ((*f).to_owned(), NozzleId(*n)))
                .collect(),
            reach: None,
        }
    }

    #[test]
    fn splits_feeders_by_the_heads_that_carry_their_nozzle() {
        // Heads 1 and 2 carry nozzle 501; heads 7 and 8 carry 505. This is exactly the
        // operator's question: which feeders can only 1 and 2 pick from.
        let v = view(&[(1, 501), (2, 501), (7, 505), (8, 505)], &[("0402", 501), ("SOT23", 505)]);
        let map = v.of(&sequence(vec![pick(1, 3, "0402"), pick(2, 9, "SOT23")]));

        let small = map.feeders.iter().find(|f| f.feeder == 3).expect("feeder 3");
        assert_eq!(small.eligible, vec![HeadId(1), HeadId(2)]);
        let big = map.feeders.iter().find(|f| f.feeder == 9).expect("feeder 9");
        assert_eq!(big.eligible, vec![HeadId(7), HeadId(8)]);

        let grouped = map.by_head_set();
        assert_eq!(grouped.get(&vec![1_u8, 2]), Some(&vec![3_i64]));
        assert_eq!(grouped.get(&vec![7_u8, 8]), Some(&vec![9_i64]));
    }

    #[test]
    fn a_masked_head_drops_out_and_says_so() {
        let mut v = view(&[(1, 501), (2, 501)], &[("0402", 501)]);
        v.bank.set_masked(HeadId(2), true).expect("mask head 2");
        let map = v.of(&sequence(vec![pick(1, 3, "0402")]));
        let f = map.feeders.first().expect("one feeder");

        assert_eq!(f.eligible, vec![HeadId(1)]);
        assert!(f.refused.contains(&HeadRefusal::Masked(HeadId(2))));
        // The reason survives to the operator rather than becoming "unavailable".
        assert!(f.describe().contains('1'));
    }

    #[test]
    fn an_unknown_footprint_is_a_defect_not_a_guess() {
        let v = view(&[(1, 501)], &[]);
        let map = v.of(&sequence(vec![pick(1, 3, "0402")]));
        let f = map.feeders.first().expect("one feeder");

        assert_eq!(f.nozzle, None);
        assert!(f.eligible.is_empty());
        assert_eq!(
            f.defects,
            vec![FeederDefect::UnknownFootprint { footprint: "0402".to_owned() }]
        );
        assert!(f.describe().contains("footprint library"));
    }

    #[test]
    fn two_footprints_needing_different_nozzles_on_one_feeder_is_reported() {
        let v = view(&[(1, 501), (7, 505)], &[("0402", 501), ("SOT23", 505)]);
        let map = v.of(&sequence(vec![pick(1, 3, "0402"), pick(2, 3, "SOT23")]));
        let f = map.feeders.first().expect("one feeder");

        assert_eq!(f.nozzle, None);
        assert!(f.eligible.is_empty());
        assert!(f.defects.iter().any(|d| matches!(d, FeederDefect::MixedFootprints { .. })));
    }

    #[test]
    fn two_footprints_needing_the_same_nozzle_are_fine() {
        let v = view(&[(1, 501)], &[("0402", 501), ("0603", 501)]);
        let map = v.of(&sequence(vec![pick(1, 3, "0402"), pick(2, 3, "0603")]));
        let f = map.feeders.first().expect("one feeder");

        assert_eq!(f.nozzle, Some(NozzleId(501)));
        assert_eq!(f.eligible, vec![HeadId(1)]);
        assert_eq!(f.placements, 2);
    }

    /// The reach frame of `scripts/test_run_plan.ps1`'s world: travel X 20..660, Y 20..500,
    /// top link (12.5, -3.25), and these eight offsets.
    fn reach_frame() -> ReachFrame {
        use crate::reach::{GantryEnvelope, HeadReachOffset};
        let offs = [
            (1_u8, 0.0, 0.0),
            (2, 22.25, -0.05),
            (3, 44.2, 0.2),
            (4, 66.1, 0.15),
            (5, 86.7, -0.25),
            (6, 109.6, -0.05),
            (7, 133.2, 0.25),
            (8, 154.8, -0.05),
        ];
        let offsets = offs
            .iter()
            .map(|&(h, x, y)| (HeadId(h), HeadReachOffset { x_mm: x, y_mm: y, measured: false }))
            .collect();
        ReachFrame::new(
            GantryEnvelope::new(20.0, 660.0, 20.0, 500.0).expect("travel"),
            (12.5, -3.25),
            offsets,
        )
        .expect("frame")
    }

    fn pick_at(seq: i64, feeder: i64, footprint: &str, x: f64, y: f64) -> PickPlace {
        PickPlace { pick_x_mm: Some(x), pick_y_mm: Some(y), ..pick(seq, feeder, footprint) }
    }

    fn eight_heads_with_reach() -> EligibilityView {
        let all: Vec<(u8, u16)> = (1..=8).map(|h| (h, 501)).collect();
        let mut v = view(&all, &[("0402", 501)]);
        v.reach = Some(reach_frame());
        v
    }

    #[test]
    fn the_two_ends_of_the_feeder_bank_each_lose_their_own_nozzles() {
        // Feeder 3 near the low-X end (x 100): 100 - 12.5 - offset >= 20 only for offsets up
        // to 67.5, so nozzles 1-4 reach it and 5-8 do not. Feeder 9 near the high-X end
        // (x 690): 690 - 12.5 - offset <= 660 only for offsets from 17.5, so nozzle 1 does not
        // and 2-8 do.
        let v = eight_heads_with_reach();
        let map = v.of(&sequence(vec![
            pick_at(1, 3, "0402", 100.0, 200.0),
            pick_at(2, 9, "0402", 690.0, 200.0),
        ]));

        let low = map.feeders.iter().find(|f| f.feeder == 3).expect("feeder 3");
        assert_eq!(low.eligible, (1..=4).map(HeadId).collect::<Vec<_>>());
        assert_eq!(low.unreachable.iter().map(|(h, _)| h.0).collect::<Vec<_>>(), vec![5, 6, 7, 8]);
        let high = map.feeders.iter().find(|f| f.feeder == 9).expect("feeder 9");
        assert_eq!(high.eligible, (2..=8).map(HeadId).collect::<Vec<_>>());
        assert_eq!(high.unreachable.iter().map(|(h, _)| h.0).collect::<Vec<_>>(), vec![1]);

        // Read the way the operator asks it.
        assert_eq!(
            map.unreachable_report(),
            vec![
                "head 1: feeders 9",
                "head 5: feeders 3",
                "head 6: feeders 3",
                "head 7: feeders 3",
                "head 8: feeders 3"
            ]
        );
        // The sentence says who cannot get there, not just who can.
        assert!(low.describe().contains("heads 5, 6, 7, 8 cannot reach it"), "{}", low.describe());
        // Reach does not make a feeder pickable that nothing else would allow, and it does
        // not take a pickable one away from the heads that can get there.
        assert!(low.is_pickable() && high.is_pickable());
    }

    #[test]
    fn a_feeder_nobody_can_reach_is_blocked_and_says_why() {
        // x 10: even nozzle 1 would need the gantry at -2.5.
        let v = eight_heads_with_reach();
        let map = v.of(&sequence(vec![pick_at(1, 1, "0402", 10.0, 200.0)]));
        let f = map.feeders.first().expect("one feeder");
        assert!(!f.is_pickable());
        assert_eq!(f.unreachable.len(), 8);
        assert!(f.describe().contains("below the lower limit"), "{}", f.describe());
        assert_eq!(map.blocked_placements(), 1);
    }

    #[test]
    fn without_a_reach_frame_nothing_changes() {
        let all: Vec<(u8, u16)> = (1..=8).map(|h| (h, 501)).collect();
        let v = view(&all, &[("0402", 501)]);
        let map = v.of(&sequence(vec![pick_at(1, 3, "0402", 10.0, 200.0)]));
        let f = map.feeders.first().expect("one feeder");
        assert_eq!(f.eligible.len(), 8, "reach unchecked: every carrying head stays eligible");
        assert!(f.unreachable.is_empty());
        assert!(map.unreachable_report().is_empty());
    }

    #[test]
    fn a_feeder_with_no_pick_point_is_unpickable_once_reach_is_asked_for() {
        let v = eight_heads_with_reach();
        let missing = PickPlace { pick_x_mm: None, pick_y_mm: None, ..pick(1, 3, "0402") };
        let map = v.of(&sequence(vec![missing]));
        let f = map.feeders.first().expect("one feeder");
        assert!(f.eligible.is_empty());
        assert!(f.unreachable.iter().all(|(_, r)| *r == ReachRefusal::PointUnknown));
        assert!(f.describe().contains("no pick point"), "{}", f.describe());
    }

    #[test]
    fn placements_that_disagree_about_the_pocket_leave_the_feeder_unpickable() {
        let v = eight_heads_with_reach();
        let map = v.of(&sequence(vec![
            pick_at(1, 3, "0402", 300.0, 200.0),
            pick_at(2, 3, "0402", 301.0, 200.0),
        ]));
        let f = map.feeders.first().expect("one feeder");
        assert!(f.eligible.is_empty());
        assert!(f.unreachable.iter().all(|(_, r)| *r == ReachRefusal::PointsDisagree));
    }

    #[test]
    fn one_unknown_placement_among_known_ones_also_blocks() {
        let v = eight_heads_with_reach();
        let missing = PickPlace { pick_x_mm: None, pick_y_mm: None, ..pick(2, 3, "0402") };
        let map = v.of(&sequence(vec![pick_at(1, 3, "0402", 300.0, 200.0), missing]));
        assert!(map.feeders.first().expect("one feeder").eligible.is_empty());
        // And the order does not matter.
        let missing = PickPlace { pick_x_mm: None, pick_y_mm: None, ..pick(1, 3, "0402") };
        let map = v.of(&sequence(vec![missing, pick_at(2, 3, "0402", 300.0, 200.0)]));
        assert!(map.feeders.first().expect("one feeder").eligible.is_empty());
    }

    fn eight_heads_with_declared_reach() -> EligibilityView {
        let mut v = eight_heads_with_reach();
        v.reach = v.reach.map(|f| f.with_declared(crate::reach::DeclaredReach::owner_2026_10_28()));
        v
    }

    #[test]
    fn the_owners_declared_pairs_are_refused_on_a_bank_the_arithmetic_passes() {
        // Feeders 3 and 76 both at x 300: the arithmetic lets every nozzle reach them. The
        // declarations take nozzle 8 off feeder 3 and nozzle 1 off feeder 76 all the same.
        let v = eight_heads_with_declared_reach();
        let map = v.of(&sequence(vec![
            pick_at(1, 3, "0402", 300.0, 200.0),
            pick_at(2, 76, "0402", 300.0, 200.0),
            pick_at(3, 20, "0402", 300.0, 200.0),
            // The two sides of the machine carry the same limits: 44 is the twin of 4 on the
            // other side, 36 the twin of 76.
            pick_at(4, 44, "0402", 300.0, 200.0),
            pick_at(5, 36, "0402", 300.0, 200.0),
        ]));
        let at = |n: i64| map.feeders.iter().find(|f| f.feeder == n).expect("feeder");
        assert_eq!(at(3).eligible, (1..=7).map(HeadId).collect::<Vec<_>>());
        assert_eq!(at(76).eligible, (2..=8).map(HeadId).collect::<Vec<_>>());
        assert_eq!(at(20).eligible.len(), 8, "nothing declared for feeder 20");
        assert!(matches!(
            at(3).unreachable.as_slice(),
            [(HeadId(8), ReachRefusal::Declared { geometry: GeometryVerdict::Disagrees, .. })]
        ));
        assert_eq!(at(44).eligible, (1..=7).map(HeadId).collect::<Vec<_>>());
        assert_eq!(at(36).eligible, (2..=8).map(HeadId).collect::<Vec<_>>());
        assert_eq!(
            map.unreachable_report(),
            vec!["head 1: feeders 36, 76", "head 8: feeders 3, 44"]
        );
        assert!(at(3).describe().contains("heads 8 cannot reach it"), "{}", at(3).describe());
        // Without the declarations the same bank loses nothing.
        let plain =
            eight_heads_with_reach().of(&sequence(vec![pick_at(1, 3, "0402", 300.0, 200.0)]));
        assert!(plain.unreachable_report().is_empty());
    }

    #[test]
    fn a_declared_pair_holds_for_a_feeder_with_no_pick_point() {
        // No pocket: the arithmetic cannot tell for any head, so the feeder is unpickable,
        // and for head 8 the reason is the declaration, not the missing point.
        let v = eight_heads_with_declared_reach();
        let missing = PickPlace { pick_x_mm: None, pick_y_mm: None, ..pick(1, 3, "0402") };
        let map = v.of(&sequence(vec![missing]));
        let f = map.feeders.first().expect("one feeder");
        assert!(f.eligible.is_empty());
        let for8 = f.unreachable.iter().find(|(h, _)| *h == HeadId(8)).expect("head 8");
        assert!(matches!(
            for8.1,
            ReachRefusal::Declared { geometry: GeometryVerdict::CannotTell, .. }
        ));
        let for2 = f.unreachable.iter().find(|(h, _)| *h == HeadId(2)).expect("head 2");
        assert_eq!(for2.1, ReachRefusal::PointUnknown);
    }

    #[test]
    fn the_as_built_machine_can_pick_from_nothing() {
        // ⚠ The honest state as of 2026-10-17: no head has been measured against the
        // flight camera, so HeadBank::as_built() admits nothing. A table that showed
        // eligible heads here would be claiming a calibration nobody has taken.
        let v = EligibilityView {
            bank: HeadBank::as_built().expect("as-built bank"),
            nozzle_for_footprint: [("0402".to_owned(), NozzleId(501))].into_iter().collect(),
            reach: None,
        };
        let map = v.of(&sequence(vec![pick(1, 3, "0402")]));

        assert_eq!(map.blocked_placements(), 1);
        let f = map.feeders.first().expect("one feeder");
        assert!(!f.is_pickable());
        assert!(!f.refused.is_empty(), "the reasons must survive, not just the verdict");
    }
}
