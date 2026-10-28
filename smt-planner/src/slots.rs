//! Feeder slot layout: which part should sit in which slot.
//!
//! [`crate::optimize`] takes the feeder positions as given and finds the best order to
//! visit them. This module asks the question underneath that one — whether the feeders
//! are in the right slots at all. It is the larger lever of the two, because a part
//! placed four hundred times from a slot at the wrong end of the machine pays that
//! distance four hundred times, and no amount of clever ordering recovers it.
//!
//! It is also the one that needs no measurement to be useful: slot coordinates and
//! placement coordinates are geometry the program already carries.
//!
//! # The model, stated plainly because the answer is only as good as it
//!
//! Each part's cost in a slot is taken as
//!
//! ```text
//! placements × ( travel(slot → board centroid) + travel(board centroid → slot) )
//! ```
//!
//! — the round trip it will make, times how often it makes it, with travel costed by
//! [`crate::optimize::CostModel`] exactly as the router costs it.
//!
//! ⚠ **What the model leaves out, and why it is still worth having.** Written this way
//! the cost of a part depends on its own slot and nothing else, which makes this a
//! *linear assignment problem* — and that is solvable **exactly**, by the Hungarian
//! algorithm in `O(n³)`. The price of that exactness is the independence assumption:
//!
//! * it ignores **batching**. The gantry collects several parts per trip, so two parts
//!   placed in the same board region are cheaper in *adjacent* slots than the sum of
//!   their individual costs suggests. Modelling that makes the problem quadratic
//!   (`QAP`) and NP-hard, with only heuristics available.
//! * it uses the **centroid** of a part's placements, so a part scattered across the
//!   whole board is represented by a point that may be nowhere near any of them.
//!
//! So this is an exact optimum of a stated approximation, not the true optimum — and
//! that is a far better thing to hand an operator than a heuristic answer to the exact
//! problem, provided nobody is told otherwise. [`SlotPlan::describe`] says which it is.
//! The honest use is: take the suggestion, then re-run [`crate::optimize`] on the new
//! layout and compare the routed totals, which do model batching.
//!
//! ⚠⚠ **Nothing here knows whether a part physically fits a slot.** Tape width, feeder
//! type and slot pitch are not in this repository. A caller that knows them passes
//! [`PartDemand::allowed_slots`]; a caller that does not gets an assignment that is
//! geometrically optimal and may be mechanically impossible. The operator checks the
//! fit — the software must not imply it checked.
//!
//! # ⚠ Safety
//!
//! A layout is advice. Moving a feeder is a physical operation on a machine whose E-stop
//! cuts motor power and needs a person to press it, with no redundant channel, no
//! external device monitoring and no guard interlock (`docs/SAFETY-RESIDUALS.md`).
//! Nothing here moves anything or grants permission to.

use std::collections::BTreeMap;

use smt_contract::pneumatic::HeadId;
use smt_job::fetch::PickSequence;

use crate::optimize::CostModel;
use crate::reach::ReachFrame;

/// A slot the machine can hold a feeder in.
#[derive(Debug, Clone, PartialEq)]
pub struct Slot {
    /// The slot number as the machine labels it.
    pub id: i64,
    /// Where the nozzle picks from when a feeder sits here, machine millimetres.
    pub x_mm: f64,
    /// Same, Y.
    pub y_mm: f64,
}

/// One part type and how much work it represents.
#[derive(Debug, Clone, PartialEq)]
pub struct PartDemand {
    /// The feeder number the program uses for this part — its identity here.
    pub feeder: i64,
    /// How many placements the job makes from it. The multiplier on every trip.
    pub placements: usize,
    /// The centroid of those placements, machine millimetres.
    pub centroid_x_mm: f64,
    /// Same, Y.
    pub centroid_y_mm: f64,
    /// The slots this part may physically occupy, by slot id.
    ///
    /// `None` means **not known**, and is treated as "any slot" — see the module note.
    /// It is not a statement that any slot fits.
    pub allowed_slots: Option<Vec<i64>>,
}

/// Where one part ends up.
#[derive(Debug, Clone, PartialEq)]
pub struct SlotAssignment {
    /// The feeder number.
    pub feeder: i64,
    /// The slot it is assigned to.
    pub slot: i64,
    /// The slot it occupies today, when the caller said. `None` when unknown.
    pub current_slot: Option<i64>,
    /// Modelled round-trip travel for this part's whole demand, seconds.
    pub seconds: f64,
}

impl SlotAssignment {
    /// Whether this part has to be physically moved.
    #[must_use]
    pub fn is_move(&self) -> bool {
        self.current_slot.is_some_and(|c| c != self.slot)
    }
}

/// Why a part could not be assigned.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SlotRefusal {
    /// Every slot this part is allowed in was taken by another part, or there are fewer
    /// slots than parts.
    NoSlotAvailable {
        /// The feeder number.
        feeder: i64,
    },
    /// The part named allowed slots, none of which exist on this machine.
    UnknownSlots {
        /// The feeder number.
        feeder: i64,
    },
}

/// A proposed layout.
#[derive(Debug, Clone, PartialEq)]
pub struct SlotPlan {
    /// One entry per assigned part, in feeder order.
    pub assignments: Vec<SlotAssignment>,
    /// Parts that could not be assigned, with the reason.
    pub refusals: Vec<SlotRefusal>,
    /// Modelled total round-trip travel under this layout, seconds.
    pub seconds: f64,
    /// The same total for the layout the caller described as current. `None` when the
    /// caller gave no current slots, since there is then nothing to compare against.
    pub current_seconds: Option<f64>,
}

impl SlotPlan {
    /// The parts that have to be moved, in feeder order.
    pub fn moves(&self) -> impl Iterator<Item = &SlotAssignment> {
        self.assignments.iter().filter(|a| a.is_move())
    }

    /// Fraction of the current layout's modelled travel this plan removes, 0.0 to 1.0.
    /// Zero when there is no current layout to compare with, or no gain.
    #[must_use]
    pub fn saved_fraction(&self) -> f64 {
        match self.current_seconds {
            Some(cur) if cur > 0.0 => ((cur - self.seconds) / cur).max(0.0),
            _ => 0.0,
        }
    }

    /// A report that states what kind of answer it is.
    #[must_use]
    pub fn describe(&self) -> String {
        let moves = self.moves().count();
        let compare = match self.current_seconds {
            Some(_) => format!(
                ", {:.0}% less feeder travel than the current layout",
                self.saved_fraction() * 100.0
            ),
            None => String::new(),
        };
        format!(
            "{} feeder(s) assigned, {moves} to move{compare}. ⚠ Exact optimum of a model that ignores multi-pick batching and represents each part by the centroid of its placements — re-route with the new layout to see the real gain. ⚠ Physical fit (tape width, slot pitch) is NOT checked here.{}",
            self.assignments.len(),
            if self.refusals.is_empty() {
                String::new()
            } else {
                format!(" ⚠ {} part(s) could not be assigned.", self.refusals.len())
            }
        )
    }
}

/// Builds a layout.
#[derive(Debug, Clone)]
pub struct SlotPlanner {
    /// The slots the machine has.
    pub slots: Vec<Slot>,
    /// How travel is costed — the same model the router uses, so the two agree.
    pub cost: CostModel,
}

impl SlotPlanner {
    /// Summarise a sequence into one [`PartDemand`] per feeder: how many placements it
    /// has and where their centroid is.
    ///
    /// The centroid is the plain mean of the placement coordinates. A part placed in two
    /// distant clusters gets a centroid between them, in neither — the module note says
    /// so, and this function does not pretend otherwise by weighting it.
    #[must_use]
    pub fn demand_of(sequence: &PickSequence) -> Vec<PartDemand> {
        let mut acc: BTreeMap<i64, (usize, f64, f64)> = BTreeMap::new();
        for p in &sequence.steps {
            let e = acc.entry(p.feeder).or_insert((0, 0.0, 0.0));
            e.0 += 1;
            e.1 += p.place_x_mm;
            e.2 += p.place_y_mm;
        }
        acc.into_iter()
            .map(|(feeder, (n, sx, sy))| {
                #[expect(
                    clippy::cast_precision_loss,
                    reason = "a placement count large enough to lose f64 precision is far \
                              beyond any board this machine will ever run"
                )]
                let count = n as f64;
                PartDemand {
                    feeder,
                    placements: n,
                    centroid_x_mm: if n == 0 { 0.0 } else { sx / count },
                    centroid_y_mm: if n == 0 { 0.0 } else { sy / count },
                    allowed_slots: None,
                }
            })
            .collect()
    }

    /// Narrow each part's [`PartDemand::allowed_slots`] to the slots at least one of its
    /// heads can reach, so the layout never puts a part where none of the nozzles that can
    /// pick it can get to.
    ///
    /// `heads_for` maps a feeder number to the heads that may carry that part — those with
    /// the right nozzle, unmasked and measured, **before** reach is applied (an
    /// [`crate::eligibility::EligibilityView`] built without a frame gives exactly that).
    /// A part with no entry has no known heads and is given **no** slots: with reach asked
    /// for, "any slot" would be a claim that someone can get there. An existing
    /// `allowed_slots` list is kept and intersected, never widened.
    ///
    /// ⚠ This is the pick side only. Whether the head can then reach every place point of the
    /// part is the batcher's check ([`crate::batch::Batcher`]).
    pub fn restrict_to_reach(
        &self,
        demands: &mut [PartDemand],
        heads_for: &BTreeMap<i64, Vec<HeadId>>,
        reach: &ReachFrame,
    ) {
        for d in demands.iter_mut() {
            let heads: &[HeadId] = heads_for.get(&d.feeder).map_or(&[], Vec::as_slice);
            let reachable = reach.slots_reachable_by(&self.slots, heads);
            d.allowed_slots = Some(match d.allowed_slots.take() {
                Some(existing) => {
                    existing.into_iter().filter(|id| reachable.contains(id)).collect()
                }
                None => reachable,
            });
        }
    }

    /// Assign parts to slots at least total modelled travel.
    ///
    /// `current` maps feeder → the slot it occupies today, for the comparison and for
    /// the move list. Pass an empty map when that is not known.
    #[must_use]
    pub fn plan(&self, demands: &[PartDemand], current: &BTreeMap<i64, i64>) -> SlotPlan {
        // Cost of putting part `i` in slot `j`: its whole demand's round trips.
        let cost_of = |d: &PartDemand, s: &Slot| -> f64 {
            let slot = (s.x_mm, s.y_mm);
            let board = (d.centroid_x_mm, d.centroid_y_mm);
            #[expect(
                clippy::cast_precision_loss,
                reason = "as above: placement counts are in the thousands at most"
            )]
            let trips = d.placements as f64;
            trips * (self.cost.travel_s(slot, board) + self.cost.travel_s(board, slot))
        };

        let mut refusals = Vec::new();
        let mut assignable: Vec<&PartDemand> = Vec::new();
        for d in demands {
            if let Some(allowed) = &d.allowed_slots {
                let any = allowed.iter().any(|a| self.slots.iter().any(|s| s.id == *a));
                if !any {
                    refusals.push(SlotRefusal::UnknownSlots { feeder: d.feeder });
                    continue;
                }
            }
            assignable.push(d);
        }

        // Rectangular cost matrix, parts × slots. A slot a part may not occupy is
        // FORBIDDEN rather than merely expensive, so the solver can never buy a shorter
        // total by putting a part where it does not fit.
        let n = assignable.len();
        let m = self.slots.len();
        let mut matrix = vec![vec![FORBIDDEN; m]; n];
        for (i, d) in assignable.iter().enumerate() {
            for (j, s) in self.slots.iter().enumerate() {
                let allowed = d.allowed_slots.as_ref().map_or(true, |a| a.contains(&s.id));
                if allowed {
                    if let Some(cell) = matrix.get_mut(i).and_then(|r| r.get_mut(j)) {
                        *cell = cost_of(d, s);
                    }
                }
            }
        }

        let chosen = hungarian(&matrix, n, m);

        let mut assignments = Vec::new();
        let mut seconds = 0.0;
        for (i, d) in assignable.iter().enumerate() {
            let slot_index = chosen.get(i).copied().flatten();
            let Some(j) = slot_index else {
                refusals.push(SlotRefusal::NoSlotAvailable { feeder: d.feeder });
                continue;
            };
            let Some(slot) = self.slots.get(j) else {
                refusals.push(SlotRefusal::NoSlotAvailable { feeder: d.feeder });
                continue;
            };
            let c = cost_of(d, slot);
            if c >= FORBIDDEN {
                refusals.push(SlotRefusal::NoSlotAvailable { feeder: d.feeder });
                continue;
            }
            seconds += c;
            assignments.push(SlotAssignment {
                feeder: d.feeder,
                slot: slot.id,
                current_slot: current.get(&d.feeder).copied(),
                seconds: c,
            });
        }

        // The current layout's cost, for the comparison. Only computed when every part
        // has a current slot that exists: a partial comparison would flatter whichever
        // layout had fewer parts counted.
        let current_seconds = if !current.is_empty()
            && assignable.iter().all(|d| {
                current.get(&d.feeder).is_some_and(|c| self.slots.iter().any(|s| s.id == *c))
            }) {
            let mut total = 0.0;
            for d in &assignable {
                if let Some(slot) =
                    current.get(&d.feeder).and_then(|c| self.slots.iter().find(|s| s.id == *c))
                {
                    total += cost_of(d, slot);
                }
            }
            Some(total)
        } else {
            None
        };

        SlotPlan { assignments, refusals, seconds, current_seconds }
    }
}

/// A cost no assignment may use. Large enough that the solver will leave a part
/// unassigned rather than place it in a slot it does not fit, and finite so the
/// arithmetic stays well-defined.
const FORBIDDEN: f64 = 1e15;

/// The Hungarian algorithm (Jonker–Volgenant shortest-augmenting-path form), `O(n²m)`.
///
/// Returns, for each of the `n` rows, the column it is matched to, or `None` when the
/// row could not be matched. Exact: this is the minimum-cost assignment of the matrix it
/// is given, not an approximation of it. Rows beyond the column count cannot all be
/// matched and the surplus comes back as `None`.
fn hungarian(matrix: &[Vec<f64>], n: usize, m: usize) -> Vec<Option<usize>> {
    if n == 0 || m == 0 {
        return vec![None; n];
    }
    // Potentials u (rows) and v (columns); `way` reconstructs the augmenting path.
    // Index 0 of each is the virtual row/column the algorithm augments from, so the
    // arrays are one longer than the matrix.
    let mut u = vec![0.0_f64; n + 1];
    let mut v = vec![0.0_f64; m + 1];
    let mut p = vec![0_usize; m + 1]; // column -> row (1-based; 0 = free)
    let mut way = vec![0_usize; m + 1];

    for i in 1..=n {
        if let Some(slot) = p.get_mut(0) {
            *slot = i;
        }
        let mut j0 = 0_usize;
        let mut minv = vec![f64::INFINITY; m + 1];
        let mut used = vec![false; m + 1];
        loop {
            if let Some(f) = used.get_mut(j0) {
                *f = true;
            }
            let i0 = p.get(j0).copied().unwrap_or(0);
            let mut delta = f64::INFINITY;
            let mut j1 = 0_usize;
            for j in 1..=m {
                if used.get(j).copied().unwrap_or(true) {
                    continue;
                }
                let a = matrix
                    .get(i0.saturating_sub(1))
                    .and_then(|r| r.get(j - 1))
                    .copied()
                    .unwrap_or(FORBIDDEN);
                let cur = a - u.get(i0).copied().unwrap_or(0.0) - v.get(j).copied().unwrap_or(0.0);
                if cur < minv.get(j).copied().unwrap_or(f64::INFINITY) {
                    if let Some(slot) = minv.get_mut(j) {
                        *slot = cur;
                    }
                    if let Some(slot) = way.get_mut(j) {
                        *slot = j0;
                    }
                }
                let mv = minv.get(j).copied().unwrap_or(f64::INFINITY);
                if mv < delta {
                    delta = mv;
                    j1 = j;
                }
            }
            if !delta.is_finite() {
                // No reachable free column: this row cannot be matched.
                break;
            }
            for j in 0..=m {
                if used.get(j).copied().unwrap_or(false) {
                    let pj = p.get(j).copied().unwrap_or(0);
                    if let Some(slot) = u.get_mut(pj) {
                        *slot += delta;
                    }
                    if let Some(slot) = v.get_mut(j) {
                        *slot -= delta;
                    }
                } else if let Some(slot) = minv.get_mut(j) {
                    *slot -= delta;
                }
            }
            j0 = j1;
            if j0 == 0 || p.get(j0).copied().unwrap_or(0) == 0 {
                break;
            }
        }
        // Augment along the path found.
        while j0 != 0 {
            let j1 = way.get(j0).copied().unwrap_or(0);
            let moved = p.get(j1).copied().unwrap_or(0);
            if let Some(slot) = p.get_mut(j0) {
                *slot = moved;
            }
            j0 = j1;
        }
    }

    let mut out = vec![None; n];
    for j in 1..=m {
        let row = p.get(j).copied().unwrap_or(0);
        if row >= 1 && row <= n {
            if let Some(slot) = out.get_mut(row - 1) {
                *slot = Some(j - 1);
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use smt_job::fetch::PickPlace;

    fn slot(id: i64, x: f64, y: f64) -> Slot {
        Slot { id, x_mm: x, y_mm: y }
    }

    fn demand(feeder: i64, placements: usize, cx: f64, cy: f64) -> PartDemand {
        PartDemand { feeder, placements, centroid_x_mm: cx, centroid_y_mm: cy, allowed_slots: None }
    }

    fn planner(slots: Vec<Slot>) -> SlotPlanner {
        SlotPlanner { slots, cost: CostModel::placeholder() }
    }

    #[test]
    fn the_busy_part_gets_the_near_slot() {
        // Two slots, one near the board and one far. Two parts: one placed 100 times,
        // one placed twice. The busy one must get the near slot.
        let p = planner(vec![slot(1, 0.0, 0.0), slot(2, 400.0, 0.0)]);
        let demands = vec![demand(10, 100, 390.0, 0.0), demand(20, 2, 390.0, 0.0)];
        let plan = p.plan(&demands, &BTreeMap::new());

        let busy = plan.assignments.iter().find(|a| a.feeder == 10).expect("busy part");
        assert_eq!(busy.slot, 2, "the 100-placement part belongs in the near slot");
        let rare = plan.assignments.iter().find(|a| a.feeder == 20).expect("rare part");
        assert_eq!(rare.slot, 1);
    }

    #[test]
    fn swapping_two_parts_is_reported_as_two_moves_with_the_saving() {
        let p = planner(vec![slot(1, 0.0, 0.0), slot(2, 400.0, 0.0)]);
        let demands = vec![demand(10, 100, 390.0, 0.0), demand(20, 2, 390.0, 0.0)];
        // Today they are the wrong way round.
        let current: BTreeMap<i64, i64> = [(10, 1), (20, 2)].into_iter().collect();
        let plan = p.plan(&demands, &current);

        assert_eq!(plan.moves().count(), 2);
        assert!(plan.current_seconds.is_some());
        assert!(plan.seconds < plan.current_seconds.unwrap_or(0.0));
        assert!(plan.saved_fraction() > 0.5, "saved {}", plan.saved_fraction());
        assert!(plan.describe().contains("NOT checked"));
    }

    #[test]
    fn an_already_optimal_layout_proposes_no_moves() {
        let p = planner(vec![slot(1, 0.0, 0.0), slot(2, 400.0, 0.0)]);
        let demands = vec![demand(10, 100, 390.0, 0.0), demand(20, 2, 390.0, 0.0)];
        let current: BTreeMap<i64, i64> = [(10, 2), (20, 1)].into_iter().collect();
        let plan = p.plan(&demands, &current);

        assert_eq!(plan.moves().count(), 0);
        assert_eq!(plan.saved_fraction(), 0.0);
    }

    #[test]
    fn a_part_is_never_put_in_a_slot_it_may_not_occupy() {
        // The busy part would prefer slot 2 but is only allowed in slot 1.
        let p = planner(vec![slot(1, 0.0, 0.0), slot(2, 400.0, 0.0)]);
        let mut busy = demand(10, 100, 390.0, 0.0);
        busy.allowed_slots = Some(vec![1]);
        let plan = p.plan(&[busy, demand(20, 2, 390.0, 0.0)], &BTreeMap::new());

        let a = plan.assignments.iter().find(|a| a.feeder == 10).expect("busy part");
        assert_eq!(a.slot, 1, "a width constraint must beat a travel saving");
    }

    #[test]
    fn more_parts_than_slots_leaves_the_surplus_unassigned_and_says_so() {
        let p = planner(vec![slot(1, 0.0, 0.0)]);
        let plan =
            p.plan(&[demand(10, 5, 100.0, 0.0), demand(20, 5, 100.0, 0.0)], &BTreeMap::new());

        assert_eq!(plan.assignments.len(), 1);
        assert_eq!(plan.refusals.len(), 1);
        assert!(matches!(plan.refusals.first(), Some(SlotRefusal::NoSlotAvailable { .. })));
    }

    #[test]
    fn a_part_allowed_only_in_slots_that_do_not_exist_is_refused_not_placed() {
        let p = planner(vec![slot(1, 0.0, 0.0)]);
        let mut d = demand(10, 5, 100.0, 0.0);
        d.allowed_slots = Some(vec![99]);
        let plan = p.plan(&[d], &BTreeMap::new());

        assert!(plan.assignments.is_empty());
        assert_eq!(plan.refusals, vec![SlotRefusal::UnknownSlots { feeder: 10 }]);
    }

    #[test]
    fn the_assignment_is_exact_on_a_case_greedy_gets_wrong() {
        // Classic trap for a greedy assignment: part A's best slot is also the only
        // tolerable slot for part B, and A's second choice costs little. Greedy takes
        // A's best and strands B; the optimum does not.
        let p = planner(vec![slot(1, 0.0, 0.0), slot(2, 10.0, 0.0)]);
        let demands = vec![
            // A is near both slots, so moving it costs little.
            demand(10, 10, 5.0, 0.0),
            // B is far away on the far side of slot 2, so slot 2 matters much more to it.
            demand(20, 10, 400.0, 0.0),
        ];
        let plan = p.plan(&demands, &BTreeMap::new());

        // Whatever it chooses, the total must be the true minimum of the two layouts.
        let cost = |f: i64, s: i64| -> f64 {
            let d = demands.iter().find(|d| d.feeder == f).expect("demand");
            let sl = p.slots.iter().find(|x| x.id == s).expect("slot");
            #[expect(clippy::cast_precision_loss, reason = "test counts are tiny")]
            let trips = d.placements as f64;
            trips
                * (p.cost.travel_s((sl.x_mm, sl.y_mm), (d.centroid_x_mm, d.centroid_y_mm))
                    + p.cost.travel_s((d.centroid_x_mm, d.centroid_y_mm), (sl.x_mm, sl.y_mm)))
        };
        let best = (cost(10, 1) + cost(20, 2)).min(cost(10, 2) + cost(20, 1));
        assert!(
            (plan.seconds - best).abs() < 1e-6,
            "assignment cost {} should equal the true minimum {best}",
            plan.seconds
        );
    }

    #[test]
    fn demand_is_summarised_per_feeder_with_the_placement_centroid() {
        let steps = vec![
            PickPlace {
                seq: 1,
                refdes: "R1".to_owned(),
                footprint: "0402".to_owned(),
                panel_index: 1,
                feeder: 7,
                pick_x_mm: Some(0.0),
                pick_y_mm: Some(0.0),
                place_x_mm: 10.0,
                place_y_mm: 0.0,
                rotation_deg: 0.0,
                nozzle: 0,
                group: 0,
                angle_compensation_deg: 0,
            },
            PickPlace {
                seq: 2,
                refdes: "R2".to_owned(),
                footprint: "0402".to_owned(),
                panel_index: 1,
                feeder: 7,
                pick_x_mm: Some(0.0),
                pick_y_mm: Some(0.0),
                place_x_mm: 20.0,
                place_y_mm: 10.0,
                rotation_deg: 0.0,
                nozzle: 0,
                group: 0,
                angle_compensation_deg: 0,
            },
        ];
        let d = SlotPlanner::demand_of(&PickSequence { steps, feeder_changes: 0 });

        assert_eq!(d.len(), 1);
        let only = d.first().expect("one demand");
        assert_eq!(only.feeder, 7);
        assert_eq!(only.placements, 2);
        assert!((only.centroid_x_mm - 15.0).abs() < 1e-9);
        assert!((only.centroid_y_mm - 5.0).abs() < 1e-9);
        assert_eq!(only.allowed_slots, None, "fit is not known here and is not invented");
    }

    /// The exactness claim in the module note is load-bearing, so it is checked against
    /// brute force rather than asserted. Deterministic pseudo-random matrices, every
    /// permutation enumerated for the true optimum.
    #[test]
    fn the_solver_matches_brute_force_on_every_small_matrix_tried() {
        // xorshift, so the case set is fixed and a failure is reproducible.
        let mut state = 0x2545_f491_4f6c_dd1d_u64;
        let mut next = move || {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            f64::from(u32::try_from(state % 1000).unwrap_or(0))
        };

        for n in 1..=6_usize {
            for m in n..=6_usize {
                let matrix: Vec<Vec<f64>> =
                    (0..n).map(|_| (0..m).map(|_| next()).collect()).collect();

                let got = hungarian(&matrix, n, m);
                let got_cost: f64 = got
                    .iter()
                    .enumerate()
                    .filter_map(|(i, c)| {
                        c.and_then(|j| matrix.get(i).and_then(|r| r.get(j)).copied())
                    })
                    .sum();

                // Brute force: every injection of n rows into m columns.
                let mut cols: Vec<usize> = (0..m).collect();
                let mut best = f64::INFINITY;
                permute(&mut cols, 0, &mut |perm: &[usize]| {
                    let mut total = 0.0;
                    for i in 0..n {
                        let Some(j) = perm.get(i) else { return };
                        total += matrix.get(i).and_then(|r| r.get(*j)).copied().unwrap_or(0.0);
                    }
                    if total < best {
                        best = total;
                    }
                });

                assert_eq!(got.iter().filter(|c| c.is_some()).count(), n, "n={n} m={m}");
                assert!(
                    (got_cost - best).abs() < 1e-9,
                    "n={n} m={m}: solver {got_cost} vs brute force {best}"
                );
            }
        }
    }

    /// Calls `f` with every permutation of `items`.
    fn permute(items: &mut Vec<usize>, k: usize, f: &mut impl FnMut(&[usize])) {
        if k == items.len() {
            f(items);
            return;
        }
        for i in k..items.len() {
            items.swap(k, i);
            permute(items, k + 1, f);
            items.swap(k, i);
        }
    }

    #[test]
    fn no_current_layout_means_no_comparison_rather_than_a_flattering_one() {
        let p = planner(vec![slot(1, 0.0, 0.0), slot(2, 400.0, 0.0)]);
        let plan = p.plan(&[demand(10, 100, 390.0, 0.0)], &BTreeMap::new());

        assert_eq!(plan.current_seconds, None);
        assert_eq!(plan.saved_fraction(), 0.0);
        assert!(!plan.describe().contains("less feeder travel"));
    }

    #[test]
    fn reach_beats_travel_a_part_is_never_laid_out_where_its_heads_cannot_go() {
        use crate::reach::{GantryEnvelope, HeadReachOffset};
        // Travel X 20..660, no top link. Nozzle 8 (offset 154.8) cannot reach a pocket below
        // x = 174.8; nozzle 1 (offset 0) cannot reach one above x = 660.
        let offsets = [(1_u8, 0.0), (8, 154.8)]
            .iter()
            .map(|&(h, x)| (HeadId(h), HeadReachOffset { x_mm: x, y_mm: 0.0, measured: true }))
            .collect();
        let reach = ReachFrame::new(
            GantryEnvelope::new(20.0, 660.0, 0.0, 500.0).expect("travel"),
            (0.0, 0.0),
            offsets,
        )
        .expect("frame");
        // Slot 1 is next to the board (x 100) and slot 2 is far (x 400). Both parts are placed
        // at x 100, so on travel alone both want slot 1, and the busier one gets it.
        let p = planner(vec![slot(1, 100.0, 0.0), slot(2, 400.0, 0.0)]);
        let mut demands = vec![demand(10, 100, 100.0, 0.0), demand(20, 2, 100.0, 0.0)];
        // Part 10 can only be carried by nozzle 8, part 20 by nozzle 1.
        let heads: BTreeMap<i64, Vec<HeadId>> =
            [(10, vec![HeadId(8)]), (20, vec![HeadId(1)])].into_iter().collect();
        let free = p.plan(&demands, &BTreeMap::new());
        assert_eq!(free.assignments.iter().find(|a| a.feeder == 10).map(|a| a.slot), Some(1));

        p.restrict_to_reach(&mut demands, &heads, &reach);
        assert_eq!(demands.first().and_then(|d| d.allowed_slots.clone()), Some(vec![2]));
        assert_eq!(demands.get(1).and_then(|d| d.allowed_slots.clone()), Some(vec![1, 2]));
        let plan = p.plan(&demands, &BTreeMap::new());
        let busy = plan.assignments.iter().find(|a| a.feeder == 10).expect("part 10");
        assert_eq!(busy.slot, 2, "nozzle 8 cannot get to slot 1, whatever it would save");
        let rare = plan.assignments.iter().find(|a| a.feeder == 20).expect("part 20");
        assert_eq!(rare.slot, 1);
    }

    #[test]
    fn a_part_with_no_known_heads_gets_no_slot_when_reach_is_asked_for() {
        use crate::reach::{GantryEnvelope, HeadReachOffset};
        let offsets = [(HeadId(1), HeadReachOffset { x_mm: 0.0, y_mm: 0.0, measured: true })]
            .into_iter()
            .collect();
        let reach = ReachFrame::new(
            GantryEnvelope::new(0.0, 1000.0, 0.0, 1000.0).expect("travel"),
            (0.0, 0.0),
            offsets,
        )
        .expect("frame");
        let p = planner(vec![slot(1, 100.0, 0.0)]);
        let mut demands = vec![demand(10, 5, 100.0, 0.0)];
        p.restrict_to_reach(&mut demands, &BTreeMap::new(), &reach);
        assert_eq!(demands.first().and_then(|d| d.allowed_slots.clone()), Some(vec![]));
        let plan = p.plan(&demands, &BTreeMap::new());
        assert_eq!(plan.refusals, vec![SlotRefusal::UnknownSlots { feeder: 10 }]);
    }

    #[test]
    fn an_existing_allowed_list_is_only_ever_narrowed() {
        use crate::reach::{GantryEnvelope, HeadReachOffset};
        let offsets = [(HeadId(1), HeadReachOffset { x_mm: 0.0, y_mm: 0.0, measured: true })]
            .into_iter()
            .collect();
        let reach = ReachFrame::new(
            GantryEnvelope::new(0.0, 500.0, 0.0, 1000.0).expect("travel"),
            (0.0, 0.0),
            offsets,
        )
        .expect("frame");
        let p = planner(vec![slot(1, 100.0, 0.0), slot(2, 300.0, 0.0), slot(3, 900.0, 0.0)]);
        let mut d = demand(10, 5, 100.0, 0.0);
        d.allowed_slots = Some(vec![2, 3]); // tape width excludes slot 1; slot 3 is out of reach
        let mut demands = vec![d];
        let heads: BTreeMap<i64, Vec<HeadId>> = [(10, vec![HeadId(1)])].into_iter().collect();
        p.restrict_to_reach(&mut demands, &heads, &reach);
        assert_eq!(demands.first().and_then(|d| d.allowed_slots.clone()), Some(vec![2]));
    }
}
