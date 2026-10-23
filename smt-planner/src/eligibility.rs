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
            let reasons: Vec<String> = self.refused.iter().map(|r| r.describe()).collect();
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
        format!(
            "feeder {}: heads {} may pick (nozzle {})",
            self.feeder,
            heads.join(", "),
            self.nozzle.map_or_else(|| "?".to_owned(), |n| n.0.to_string())
        )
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
}

impl EligibilityView {
    /// Build the view.
    #[must_use]
    pub fn of(&self, sequence: &PickSequence) -> EligibilityMap {
        // Feeder -> the footprints seen on it, and how many placements. BTreeMap so the
        // output is in feeder order, deterministically.
        let mut seen: BTreeMap<i64, (BTreeSet<String>, usize)> = BTreeMap::new();
        for p in &sequence.steps {
            let e = seen.entry(p.feeder).or_insert_with(|| (BTreeSet::new(), 0));
            e.0.insert(p.footprint.clone());
            e.1 += 1;
        }

        let feeders = seen
            .into_iter()
            .map(|(feeder, (footprints, placements))| {
                self.one(feeder, footprints.into_iter().collect(), placements)
            })
            .collect();
        EligibilityMap { feeders }
    }

    /// Build the view for the feeders of a single placement set.
    fn one(&self, feeder: i64, footprints: Vec<String>, placements: usize) -> FeederEligibility {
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
        if let Some(n) = nozzle {
            for cfg in self.bank.all() {
                match self.bank.admits(cfg.head, n) {
                    Ok(_) => eligible.push(cfg.head),
                    Err(r) => refused.push(r),
                }
            }
        }

        FeederEligibility { feeder, footprints, nozzle, placements, eligible, refused, defects }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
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

    #[test]
    fn the_as_built_machine_can_pick_from_nothing() {
        // ⚠ The honest state as of 2026-10-17: no head has been measured against the
        // flight camera, so HeadBank::as_built() admits nothing. A table that showed
        // eligible heads here would be claiming a calibration nobody has taken.
        let v = EligibilityView {
            bank: HeadBank::as_built().expect("as-built bank"),
            nozzle_for_footprint: [("0402".to_owned(), NozzleId(501))].into_iter().collect(),
        };
        let map = v.of(&sequence(vec![pick(1, 3, "0402")]));

        assert_eq!(map.blocked_placements(), 1);
        let f = map.feeders.first().expect("one feeder");
        assert!(!f.is_pickable());
        assert!(!f.refused.is_empty(), "the reasons must survive, not just the verdict");
    }
}
