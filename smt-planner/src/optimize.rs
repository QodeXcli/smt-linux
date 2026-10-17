//! Route optimisation: the order the gantry picks and places in, and which head carries
//! what — chosen to minimise the time the machine actually spends moving.
//!
//! [`crate::batch`] executes the grouping the vendor program already wrote and validates
//! it. This module is the other half: it *decides* the grouping and the order, against an
//! explicit cost model, and reports what it saved against the program's own order so the
//! claim can be checked rather than believed.
//!
//! # The cost model is the whole argument
//!
//! Every comparison here is a **duration in seconds**, computed by planning the real
//! coordinated move between two points with [`crate::moves::CoordinatedMove`] under
//! [`crate::limits::MotionLimits`] — the same profile code that drives the machine, not a
//! straight-line distance standing in for time. That distinction is the point: a gantry
//! with asymmetric X and Y limits does **not** rank two routes the way a ruler does, and
//! optimising distance on such a machine optimises the wrong thing.
//!
//! ⚠⚠ **The limits are the placeholder ones until somebody measures them.**
//! [`CostBasis`] carries [`crate::limits::MotionLimits::is_authoritative`] through to the
//! result, and [`OptimizedRoute::seconds`] is meaningless as a wall-clock figure while it
//! is `false`. The *ranking* of two routes is still useful then — both are scored under
//! the same limits — which is why this is built now and not after the measurement. But a
//! number of seconds from a placeholder limit set is not a cycle time and must never be
//! reported to an operator as one. [`OptimizedRoute::describe`] says so in its own text.
//!
//! # Why not A*
//!
//! A\* finds a least-cost path from a start to a known goal through a graph, guided by an
//! admissible heuristic. The problem here is not path-finding: the gantry can travel from
//! any point to any other directly, so the graph is complete and a "path" is trivial.
//! What has to be decided is an **order** over all the points and an **assignment** of
//! parts to heads — the pick-and-place variant of the travelling-salesman and assignment
//! problems. Run on that, A\* degenerates into brute force over permutations: its state is
//! the set of visited points, so its frontier is the power set, and the heuristic that
//! would prune it is itself an optimisation problem. It is the wrong tool, and using it
//! would be slower *and* worse than what is used instead:
//!
//! * **Inside a batch** (at most eight picks), the order is solved **exactly**, by the
//!   Held–Karp dynamic program over subsets — `O(n²·2ⁿ)`, which at n = 8 is a few
//!   thousand operations. Not a heuristic: the optimal order, every time.
//! * **Across batches** (hundreds), exact is out of reach, so the tour is built
//!   nearest-neighbour and then improved to a **2-opt and Or-opt local optimum** with a
//!   bounded number of passes. Deterministic, and it never returns a route worse than the
//!   one it started from — the result is compared against the input order and the better
//!   one is kept.
//!
//! # ⚠ Safety
//!
//! A route is planning data and grants nothing. Every refusal the head bank raises is
//! carried into [`OptimizedRoute::refusals`]; nothing here reassigns a masked or
//! unmeasured head to make a route shorter, because a shorter route placed from a head
//! whose offset nobody measured is a faster way to place parts in the wrong position.
//! The machine's E-stop cuts motor power and needs a person to press it: no redundant
//! channel, no external device monitoring, no guard interlock
//! (`docs/SAFETY-RESIDUALS.md`). Optimising the order changes none of that, and a faster
//! route means a wrong target is reached sooner.

use std::collections::BTreeMap;

use smt_contract::head::{HeadBank, HeadRefusal};
use smt_contract::pneumatic::{HeadId, NozzleId};
use smt_job::fetch::{PickPlace, PickSequence};

use crate::batch::{BatchRefusal, BatchedPick, PickBatch};
use crate::limits::MotionLimits;
use crate::moves::CoordinatedMove;
use crate::profile::ProfileKind;
use crate::program::Pose;

/// A point the gantry must visit, in machine millimetres.
type Point = (f64, f64);

/// What the seconds in a result rest on.
///
/// Carried so a caller can never read a duration without the statement of what it was
/// computed from. A result whose basis is not authoritative ranks routes; it does not
/// predict a cycle time.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CostBasis {
    /// Whether the motion limits used were measured on this machine.
    pub limits_authoritative: bool,
    /// Which velocity profile the durations were computed with.
    pub profile: ProfileKind,
}

impl CostBasis {
    /// One line stating what the seconds mean.
    #[must_use]
    pub fn describe(self) -> String {
        if self.limits_authoritative {
            "seconds computed from measured machine limits".to_owned()
        } else {
            "⚠ seconds computed from PLACEHOLDER limits — valid for ranking two routes \
             against each other, NOT a cycle time"
                .to_owned()
        }
    }
}

/// Turns a pair of points into the time the gantry needs to travel between them.
#[derive(Debug, Clone)]
pub struct CostModel {
    /// The per-axis ceilings the durations are computed under.
    pub limits: MotionLimits,
    /// Which profile shape to plan with.
    pub profile: ProfileKind,
}

impl CostModel {
    /// A cost model at the placeholder limits.
    ///
    /// ⚠ Fine for ranking, not for predicting. See the module note.
    #[must_use]
    pub fn placeholder() -> Self {
        CostModel { limits: MotionLimits::conservative_placeholder(), profile: ProfileKind::SCurve }
    }

    /// What this model's numbers rest on.
    #[must_use]
    pub fn basis(&self) -> CostBasis {
        CostBasis { limits_authoritative: self.limits.is_authoritative(), profile: self.profile }
    }

    /// Seconds for a gantry move between two points.
    ///
    /// Z and R are held: this is the travel between stations, not the pick cycle, whose
    /// Z strokes and dwells belong to [`crate::cycle`] and are the same whatever order
    /// the stations are visited in. Including them here would add a constant to every
    /// route and change no ranking.
    #[must_use]
    pub fn travel_s(&self, from: Point, to: Point) -> f64 {
        CoordinatedMove::plan(
            Pose::new(from.0, from.1, 0.0, 0.0),
            Pose::new(to.0, to.1, 0.0, 0.0),
            &self.limits,
            self.profile,
        )
        .duration()
    }

    /// Straight-line distance, millimetres — reported alongside the seconds because a
    /// distance is true whatever the limits are, and the seconds are not.
    #[must_use]
    pub fn distance_mm(from: Point, to: Point) -> f64 {
        ((to.0 - from.0).powi(2) + (to.1 - from.1).powi(2)).sqrt()
    }
}

/// How hard to work at the cross-batch tour.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Effort {
    /// Nearest-neighbour construction only. Fast, and the floor the others build on.
    Greedy,
    /// Nearest neighbour, then 2-opt and Or-opt to a local optimum, bounded by
    /// `max_passes`. The default.
    LocalSearch {
        /// Hard bound on improvement passes, so the optimiser always terminates.
        max_passes: usize,
    },
}

impl Default for Effort {
    fn default() -> Self {
        Effort::LocalSearch { max_passes: 40 }
    }
}

/// One batch with its route resolved: the order its picks are collected in, and the
/// order its parts are placed in.
#[derive(Debug, Clone, PartialEq)]
pub struct RoutedBatch {
    /// The batch, its `picks` already in the collection order the optimiser chose.
    pub batch: PickBatch,
    /// Seconds of gantry travel inside this batch: feeder to feeder, then to the board
    /// and between the placements.
    pub seconds: f64,
}

/// The result of optimising a sequence.
#[derive(Debug, Clone, PartialEq)]
pub struct OptimizedRoute {
    /// The batches, in execution order.
    pub batches: Vec<RoutedBatch>,
    /// Placements that could not be routed, with the reason. Never silently dropped.
    pub refusals: Vec<BatchRefusal>,
    /// Total gantry travel time for the whole route, seconds.
    pub seconds: f64,
    /// Total straight-line gantry travel, millimetres.
    pub distance_mm: f64,
    /// The same totals for the program's own order, picked one part per trip, so the
    /// saving is a comparison and not an assertion.
    pub baseline_seconds: f64,
    /// Baseline travel, millimetres.
    pub baseline_distance_mm: f64,
    /// What the seconds rest on.
    pub basis: CostBasis,
}

impl OptimizedRoute {
    /// Fraction of the baseline travel time removed, 0.0 to 1.0. Zero when the baseline
    /// is zero or the route is no better.
    #[must_use]
    pub fn time_saved_fraction(&self) -> f64 {
        if self.baseline_seconds <= 0.0 {
            return 0.0;
        }
        ((self.baseline_seconds - self.seconds) / self.baseline_seconds).max(0.0)
    }

    /// Gantry trips the route makes — one per batch.
    #[must_use]
    pub fn gantry_trips(&self) -> usize {
        self.batches.len()
    }

    /// Whether every placement in the input was routed.
    #[must_use]
    pub fn is_complete(&self) -> bool {
        self.refusals.is_empty()
    }

    /// A report an operator can read, which states its own basis rather than implying
    /// one.
    #[must_use]
    pub fn describe(&self) -> String {
        let placed: usize = self.batches.iter().map(|b| b.batch.picks.len()).sum();
        format!(
            "{placed} placements in {} gantry trips; travel {:.0} mm against {:.0} mm in file order ({:.0}% less travel time). {}{}",
            self.gantry_trips(),
            self.distance_mm,
            self.baseline_distance_mm,
            self.time_saved_fraction() * 100.0,
            self.basis.describe(),
            if self.refusals.is_empty() {
                String::new()
            } else {
                format!(". ⚠ {} placement(s) could not be routed", self.refusals.len())
            }
        )
    }
}

/// Chooses the batches, the heads and the order.
#[derive(Debug, Clone)]
pub struct RouteOptimizer {
    /// The heads as they stand right now. Never widened to shorten a route.
    pub bank: HeadBank,
    /// Footprint → nozzle, from the footprint library. Never inferred from the name.
    pub nozzle_for_footprint: BTreeMap<String, NozzleId>,
    /// How travel is costed.
    pub cost: CostModel,
    /// How hard to work at the tour.
    pub effort: Effort,
    /// Where the gantry starts and returns to, machine millimetres. The park position,
    /// normally. The route is costed as a closed tour from here so that a route which
    /// merely ends far away is not scored as cheap.
    pub origin: Point,
}

impl RouteOptimizer {
    /// Optimise a sequence into a route.
    #[must_use]
    pub fn optimize(&self, sequence: &PickSequence) -> OptimizedRoute {
        let mut refusals = Vec::new();

        // 1. Resolve each placement to a nozzle and keep only the routable ones. A
        //    placement with no pick point cannot be routed: it is reported, not placed
        //    at a guessed coordinate.
        let mut routable: Vec<(&PickPlace, NozzleId)> = Vec::new();
        for p in &sequence.steps {
            let Some(nozzle) = self.nozzle_for_footprint.get(&p.footprint).copied() else {
                refusals.push(BatchRefusal::UnknownNozzle { seq: p.seq, refdes: p.refdes.clone() });
                continue;
            };
            if p.pick_x_mm.is_none() || p.pick_y_mm.is_none() {
                refusals.push(BatchRefusal::UnknownNozzle { seq: p.seq, refdes: p.refdes.clone() });
                continue;
            }
            routable.push((p, nozzle));
        }

        // 2. Form batches: parts that travel together. Greedy by proximity of pick
        //    points, which is what makes a batch cheap to collect, subject to the
        //    machine's own rules — a head may carry only its own nozzle, each head once
        //    per trip, and no more members than there are usable heads.
        let batches = self.form_batches(&mut routable, &mut refusals);

        // 3. Order inside each batch exactly, and the batches among themselves by local
        //    search.
        let mut routed: Vec<RoutedBatch> =
            batches.into_iter().map(|b| self.route_within(b)).collect();
        self.order_batches(&mut routed);

        let (seconds, distance_mm) = self.tour_cost(&routed);
        let (baseline_seconds, baseline_distance_mm) = self.baseline_cost(sequence);

        OptimizedRoute {
            batches: routed,
            refusals,
            seconds,
            distance_mm,
            baseline_seconds,
            baseline_distance_mm,
            basis: self.cost.basis(),
        }
    }

    /// Greedy nearest-pick batching under the head rules.
    fn form_batches(
        &self,
        routable: &mut Vec<(&PickPlace, NozzleId)>,
        refusals: &mut Vec<BatchRefusal>,
    ) -> Vec<PickBatch> {
        let capacity = self.bank.usable_count();
        let mut batches: Vec<PickBatch> = Vec::new();
        let mut taken_flags = vec![false; routable.len()];
        let mut remaining = routable.len();

        while remaining > 0 {
            // Seed the batch with the first unplaced part, then keep adding the nearest
            // remaining part whose nozzle a still-free head carries.
            let mut picks: Vec<BatchedPick> = Vec::new();
            let mut used_heads: Vec<HeadId> = Vec::new();
            let mut anchor: Option<Point> = None;

            loop {
                if capacity > 0 && picks.len() >= capacity {
                    break;
                }
                let mut best: Option<(usize, f64)> = None;
                for (i, taken) in taken_flags.iter().enumerate() {
                    if *taken {
                        continue;
                    }
                    let Some((p, nozzle)) = routable.get(i) else { continue };
                    if self.free_head_for(*nozzle, &used_heads).is_none() {
                        continue;
                    }
                    let point = pick_point(p);
                    let d = anchor.map_or(0.0, |a| CostModel::distance_mm(a, point));
                    if best.is_none() || best.is_some_and(|(_, bd)| d < bd) {
                        best = Some((i, d));
                    }
                }
                let Some((i, _)) = best else { break };
                let Some((p, nozzle)) = routable.get(i).copied() else { break };
                // `free_head_for` returned Some above for this very (nozzle, used_heads).
                let Some(head) = self.free_head_for(nozzle, &used_heads) else { break };

                if let Some(flag) = taken_flags.get_mut(i) {
                    *flag = true;
                }
                remaining -= 1;
                anchor = Some(pick_point(p));
                used_heads.push(head);
                picks.push(BatchedPick { pick: p.clone(), head, nozzle });
            }

            if picks.is_empty() {
                // Nothing left that any head can take. Report each survivor with the
                // bank's own reason rather than a bare "no head".
                for (i, taken) in taken_flags.iter().enumerate() {
                    if *taken {
                        continue;
                    }
                    if let Some((p, nozzle)) = routable.get(i) {
                        refusals.push(BatchRefusal::Head {
                            seq: p.seq,
                            refdes: p.refdes.clone(),
                            refusal: self.first_refusal(*nozzle),
                        });
                    }
                }
                break;
            }
            batches.push(PickBatch { group: None, picks });
        }
        batches
    }

    /// A head that carries `nozzle`, is admitted by the bank, and is not already used in
    /// this batch.
    fn free_head_for(&self, nozzle: NozzleId, used: &[HeadId]) -> Option<HeadId> {
        self.bank.available_with(nozzle).map(|h| h.head).find(|h| !used.contains(h))
    }

    /// The bank's reason for refusing a nozzle, for a report. Takes the first refusal
    /// among the heads that carry the right nozzle, else the first refusal at all, so
    /// the operator is told about a masked or unmeasured head rather than a tautology.
    fn first_refusal(&self, nozzle: NozzleId) -> HeadRefusal {
        let mut fallback = None;
        for cfg in self.bank.all() {
            if let Err(r) = self.bank.admits(cfg.head, nozzle) {
                if !matches!(r, HeadRefusal::WrongNozzle { .. }) {
                    return r;
                }
                fallback.get_or_insert(r);
            }
        }
        fallback.unwrap_or(HeadRefusal::UnknownHead(HeadId(0)))
    }

    /// Order the picks inside one batch exactly, and cost the batch.
    ///
    /// Picks first, then places: the gantry collects every part before it goes to the
    /// board, which is what a batch *is*. Each leg is solved exactly by Held–Karp, which
    /// at eight heads costs a few thousand operations.
    fn route_within(&self, mut batch: PickBatch) -> RoutedBatch {
        let pick_points: Vec<Point> = batch.picks.iter().map(|b| pick_point(&b.pick)).collect();
        let order = self.exact_order(&pick_points, self.origin);
        let reordered: Vec<BatchedPick> =
            order.iter().filter_map(|&i| batch.picks.get(i).cloned()).collect();
        if reordered.len() == batch.picks.len() {
            batch.picks = reordered;
        }

        // Placement order inside the batch is free: any head can be lowered in any
        // order once the parts are aboard.
        let place_points: Vec<Point> =
            batch.picks.iter().map(|b| (b.pick.place_x_mm, b.pick.place_y_mm)).collect();
        let last_pick = batch.picks.last().map_or(self.origin, |b| pick_point(&b.pick));
        let place_order = self.exact_order(&place_points, last_pick);

        let mut seconds = 0.0;
        let mut at = self.origin;
        for b in &batch.picks {
            let p = pick_point(&b.pick);
            seconds += self.cost.travel_s(at, p);
            at = p;
        }
        for &i in &place_order {
            if let Some(p) = place_points.get(i) {
                seconds += self.cost.travel_s(at, *p);
                at = *p;
            }
        }
        RoutedBatch { batch, seconds }
    }

    /// Exact open-tour order over `points` starting from `from`, by Held–Karp.
    ///
    /// Returns indices into `points`. Falls back to the given order above
    /// [`HELD_KARP_MAX`] points, which the machine's head count never reaches — the
    /// bound exists so a caller passing a larger set gets a result rather than a hang.
    fn exact_order(&self, points: &[Point], from: Point) -> Vec<usize> {
        let n = points.len();
        if n <= 1 {
            return (0..n).collect();
        }
        if n > HELD_KARP_MAX {
            return (0..n).collect();
        }

        let full = 1_usize << n;
        // best[mask][last] = cheapest cost visiting `mask`, ending at `last`.
        let mut best = vec![vec![f64::INFINITY; n]; full];
        let mut prev = vec![vec![usize::MAX; n]; full];
        for (i, p) in points.iter().enumerate() {
            if let Some(v) = best.get_mut(1 << i).and_then(|row| row.get_mut(i)) {
                *v = self.cost.travel_s(from, *p);
            }
        }
        for mask in 1..full {
            for last in 0..n {
                let cur =
                    best.get(mask).and_then(|r| r.get(last)).copied().unwrap_or(f64::INFINITY);
                if !cur.is_finite() || mask & (1 << last) == 0 {
                    continue;
                }
                let Some(from_p) = points.get(last) else { continue };
                for next in 0..n {
                    if mask & (1 << next) != 0 {
                        continue;
                    }
                    let Some(to_p) = points.get(next) else { continue };
                    let cand = cur + self.cost.travel_s(*from_p, *to_p);
                    let nmask = mask | (1 << next);
                    let better =
                        best.get(nmask).and_then(|r| r.get(next)).is_some_and(|v| cand < *v);
                    if better {
                        if let Some(v) = best.get_mut(nmask).and_then(|r| r.get_mut(next)) {
                            *v = cand;
                        }
                        if let Some(v) = prev.get_mut(nmask).and_then(|r| r.get_mut(next)) {
                            *v = last;
                        }
                    }
                }
            }
        }

        let final_mask = full - 1;
        let mut end = 0;
        let mut best_cost = f64::INFINITY;
        for last in 0..n {
            if let Some(v) = best.get(final_mask).and_then(|r| r.get(last)) {
                if *v < best_cost {
                    best_cost = *v;
                    end = last;
                }
            }
        }
        let mut order = Vec::with_capacity(n);
        let mut mask = final_mask;
        let mut last = end;
        for _ in 0..n {
            order.push(last);
            let p = prev.get(mask).and_then(|r| r.get(last)).copied().unwrap_or(usize::MAX);
            mask &= !(1 << last);
            if p == usize::MAX {
                break;
            }
            last = p;
        }
        order.reverse();
        if order.len() == n {
            order
        } else {
            (0..n).collect()
        }
    }

    /// Order the batches: nearest neighbour, then 2-opt and Or-opt to a local optimum.
    ///
    /// Never returns a tour worse than the input order: the improved tour is accepted
    /// only while each move strictly reduces the cost, and the construction itself is
    /// compared against the input before being kept.
    fn order_batches(&self, routed: &mut Vec<RoutedBatch>) {
        if routed.len() < 2 {
            return;
        }
        let original = std::mem::take(routed);
        let incoming_cost = self.tour_cost(&original).0;

        // Nearest neighbour over batch entry points (the first pick of each batch).
        let mut remaining: Vec<RoutedBatch> = original.clone();
        let mut tour: Vec<RoutedBatch> = Vec::with_capacity(remaining.len());
        let mut at = self.origin;
        while !remaining.is_empty() {
            let mut best = 0;
            let mut best_cost = f64::INFINITY;
            for (i, b) in remaining.iter().enumerate() {
                let c = self.cost.travel_s(at, self.entry_of(b));
                if c < best_cost {
                    best_cost = c;
                    best = i;
                }
            }
            let b = remaining.remove(best);
            at = self.exit_of(&b);
            tour.push(b);
        }

        if let Effort::LocalSearch { max_passes } = self.effort {
            self.improve(&mut tour, max_passes);
        }

        *routed = if self.tour_cost(&tour).0 < incoming_cost { tour } else { original };
    }

    /// 2-opt (reverse a span) and Or-opt (move a short run elsewhere) until no single
    /// move improves the tour, or the pass bound is reached.
    fn improve(&self, tour: &mut Vec<RoutedBatch>, max_passes: usize) {
        let n = tour.len();
        for _ in 0..max_passes {
            let mut improved = false;
            let base = self.tour_cost(tour).0;

            // 2-opt: reverse the span i..=j in place, swap by swap so no slicing can
            // panic on a bound this loop computed.
            'outer: for i in 0..n.saturating_sub(1) {
                for j in (i + 1)..n {
                    reverse_span(tour, i, j);
                    if self.tour_cost(tour).0 + EPSILON < base {
                        improved = true;
                        break 'outer;
                    }
                    reverse_span(tour, i, j);
                }
            }
            if improved {
                continue;
            }

            // Or-opt: lift a run of 1..=3 batches and reinsert it elsewhere.
            'oropt: for len in 1..=3.min(n) {
                for i in 0..=n.saturating_sub(len) {
                    if i + len > tour.len() {
                        continue;
                    }
                    let run: Vec<RoutedBatch> = tour.drain(i..i + len).collect();
                    for j in 0..=tour.len() {
                        let mut candidate = tour.clone();
                        let tail = candidate.split_off(j);
                        candidate.extend(run.iter().cloned());
                        candidate.extend(tail);
                        if self.tour_cost(&candidate).0 + EPSILON < base {
                            *tour = candidate;
                            improved = true;
                            break 'oropt;
                        }
                    }
                    // Put it back where it was and try the next position.
                    let tail = tour.split_off(i);
                    tour.extend(run);
                    tour.extend(tail);
                }
            }
            if !improved {
                return;
            }
        }
    }

    /// Where a batch is entered — its first pick.
    fn entry_of(&self, b: &RoutedBatch) -> Point {
        b.batch.picks.first().map_or(self.origin, |p| pick_point(&p.pick))
    }

    /// Where a batch leaves the gantry — its last placement.
    fn exit_of(&self, b: &RoutedBatch) -> Point {
        b.batch.picks.last().map_or(self.origin, |p| (p.pick.place_x_mm, p.pick.place_y_mm))
    }

    /// Seconds and millimetres for a whole tour, as a closed loop from the origin.
    fn tour_cost(&self, tour: &[RoutedBatch]) -> (f64, f64) {
        let mut seconds = 0.0;
        let mut mm = 0.0;
        let mut at = self.origin;
        for b in tour {
            for p in &b.batch.picks {
                let point = pick_point(&p.pick);
                seconds += self.cost.travel_s(at, point);
                mm += CostModel::distance_mm(at, point);
                at = point;
            }
            for p in &b.batch.picks {
                let point = (p.pick.place_x_mm, p.pick.place_y_mm);
                seconds += self.cost.travel_s(at, point);
                mm += CostModel::distance_mm(at, point);
                at = point;
            }
        }
        seconds += self.cost.travel_s(at, self.origin);
        mm += CostModel::distance_mm(at, self.origin);
        (seconds, mm)
    }

    /// The program's own order, one part per gantry trip — what the machine does today.
    fn baseline_cost(&self, sequence: &PickSequence) -> (f64, f64) {
        let mut seconds = 0.0;
        let mut mm = 0.0;
        let mut at = self.origin;
        for p in &sequence.steps {
            let (Some(px), Some(py)) = (p.pick_x_mm, p.pick_y_mm) else { continue };
            for point in [(px, py), (p.place_x_mm, p.place_y_mm)] {
                seconds += self.cost.travel_s(at, point);
                mm += CostModel::distance_mm(at, point);
                at = point;
            }
        }
        seconds += self.cost.travel_s(at, self.origin);
        mm += CostModel::distance_mm(at, self.origin);
        (seconds, mm)
    }
}

/// Above this many points the exact order is not attempted. The machine has eight heads,
/// so a batch never reaches it; the bound exists so a larger set degrades rather than
/// hangs — 2ⁿ subsets is fine at 8 and not at 30.
const HELD_KARP_MAX: usize = 12;

/// Cost improvements smaller than this are treated as noise rather than progress, so
/// floating-point jitter cannot keep the local search cycling.
const EPSILON: f64 = 1e-9;

/// Reverse `tour[i..=j]` without a slice expression, so a bad bound cannot panic.
fn reverse_span(tour: &mut [RoutedBatch], i: usize, j: usize) {
    if i >= j || j >= tour.len() {
        return;
    }
    let (mut a, mut b) = (i, j);
    while a < b {
        tour.swap(a, b);
        a += 1;
        b -= 1;
    }
}

/// A placement's pick point. Only called for placements whose pick point resolved.
fn pick_point(p: &PickPlace) -> Point {
    (p.pick_x_mm.unwrap_or(0.0), p.pick_y_mm.unwrap_or(0.0))
}

#[cfg(test)]
mod tests {
    use super::*;
    use smt_contract::head::{HeadCalibration, HeadConfig, HeadOffset, NozzleFitment};

    fn pick(seq: i64, feeder: i64, footprint: &str, pick: Point, place: Point) -> PickPlace {
        PickPlace {
            seq,
            refdes: format!("R{seq}"),
            footprint: footprint.to_owned(),
            panel_index: 1,
            feeder,
            pick_x_mm: Some(pick.0),
            pick_y_mm: Some(pick.1),
            place_x_mm: place.0,
            place_y_mm: place.1,
            rotation_deg: 0.0,
            nozzle: 0,
            group: 0,
            angle_compensation_deg: 0,
        }
    }

    fn bank_with(fitted: &[(u8, u16)]) -> HeadBank {
        let heads = fitted
            .iter()
            .map(|(h, n)| {
                let mut cfg = HeadConfig::vacant(HeadId(*h)).expect("vacant head");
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

    fn optimizer(fitted: &[(u8, u16)], library: &[(&str, u16)]) -> RouteOptimizer {
        RouteOptimizer {
            bank: bank_with(fitted),
            nozzle_for_footprint: library
                .iter()
                .map(|(f, n)| ((*f).to_owned(), NozzleId(*n)))
                .collect(),
            cost: CostModel::placeholder(),
            effort: Effort::default(),
            origin: (0.0, 0.0),
        }
    }

    fn sequence(steps: Vec<PickPlace>) -> PickSequence {
        PickSequence { steps, feeder_changes: 0 }
    }

    #[test]
    fn batching_beats_one_part_per_trip() {
        // Four feeders close together, four placements close together, far apart from
        // each other. One part per trip crosses the gap eight times; a batch of four
        // crosses it once.
        let steps = (0..4)
            .map(|i| {
                let f = f64::from(i);
                pick(i64::from(i), i64::from(i), "0402", (f * 5.0, 0.0), (300.0 + f * 5.0, 200.0))
            })
            .collect();
        let o = optimizer(&[(1, 501), (2, 501), (3, 501), (4, 501)], &[("0402", 501)]);
        let route = o.optimize(&sequence(steps));

        assert!(route.is_complete(), "refusals: {:?}", route.refusals);
        assert_eq!(route.gantry_trips(), 1, "four parts, four heads, one trip");
        assert!(
            route.seconds < route.baseline_seconds,
            "optimised {} s should beat the file order {} s",
            route.seconds,
            route.baseline_seconds
        );
        assert!(route.time_saved_fraction() > 0.3);
    }

    #[test]
    fn batch_size_is_bounded_by_usable_heads() {
        // Six parts, two usable heads: three trips, never one.
        let steps = (0..6)
            .map(|i| {
                let f = f64::from(i);
                pick(i64::from(i), i64::from(i), "0402", (f * 10.0, 0.0), (200.0, f * 10.0))
            })
            .collect();
        let o = optimizer(&[(1, 501), (2, 501)], &[("0402", 501)]);
        let route = o.optimize(&sequence(steps));

        assert_eq!(route.gantry_trips(), 3);
        for b in &route.batches {
            assert!(b.batch.picks.len() <= 2);
        }
    }

    #[test]
    fn a_part_whose_nozzle_no_head_carries_is_refused_with_the_reason() {
        let o = optimizer(&[(1, 501)], &[("SOT23", 505)]);
        let route = o.optimize(&sequence(vec![pick(1, 3, "SOT23", (10.0, 0.0), (50.0, 50.0))]));

        assert!(!route.is_complete());
        assert!(matches!(route.refusals.first(), Some(BatchRefusal::Head { .. })));
        assert!(route.describe().contains("could not be routed"));
    }

    #[test]
    fn an_unknown_footprint_is_refused_not_guessed() {
        let o = optimizer(&[(1, 501)], &[]);
        let route = o.optimize(&sequence(vec![pick(1, 3, "0402", (10.0, 0.0), (50.0, 50.0))]));

        assert!(matches!(route.refusals.first(), Some(BatchRefusal::UnknownNozzle { .. })));
        assert!(route.batches.is_empty());
    }

    #[test]
    fn two_nozzle_types_split_across_the_heads_that_carry_them() {
        let steps = vec![
            pick(1, 1, "0402", (0.0, 0.0), (100.0, 100.0)),
            pick(2, 2, "SOT23", (10.0, 0.0), (110.0, 100.0)),
        ];
        let o = optimizer(&[(1, 501), (7, 505)], &[("0402", 501), ("SOT23", 505)]);
        let route = o.optimize(&sequence(steps));

        assert!(route.is_complete(), "refusals: {:?}", route.refusals);
        let heads: Vec<u8> =
            route.batches.iter().flat_map(|b| b.batch.picks.iter().map(|p| p.head.0)).collect();
        assert!(heads.contains(&1) && heads.contains(&7));
    }

    #[test]
    fn the_exact_order_inside_a_batch_is_optimal() {
        // Picks laid out so the file order is deliberately the worst: 0, 90, 30, 60.
        // The optimal collection order visits them monotonically.
        let steps = vec![
            pick(1, 1, "0402", (0.0, 0.0), (500.0, 0.0)),
            pick(2, 2, "0402", (90.0, 0.0), (520.0, 0.0)),
            pick(3, 3, "0402", (30.0, 0.0), (540.0, 0.0)),
            pick(4, 4, "0402", (60.0, 0.0), (560.0, 0.0)),
        ];
        let o = optimizer(&[(1, 501), (2, 501), (3, 501), (4, 501)], &[("0402", 501)]);
        let route = o.optimize(&sequence(steps));

        let xs: Vec<f64> = route
            .batches
            .first()
            .expect("one batch")
            .batch
            .picks
            .iter()
            .map(|p| p.pick.pick_x_mm.unwrap_or(f64::NAN))
            .collect();
        assert_eq!(xs, vec![0.0, 30.0, 60.0, 90.0], "Held-Karp should order these monotonically");
    }

    #[test]
    fn the_basis_says_the_seconds_are_not_a_cycle_time() {
        let o = optimizer(&[(1, 501)], &[("0402", 501)]);
        let route = o.optimize(&sequence(vec![pick(1, 1, "0402", (10.0, 0.0), (50.0, 50.0))]));

        assert!(!route.basis.limits_authoritative);
        assert!(route.basis.describe().contains("NOT a cycle time"));
        assert!(route.describe().contains("PLACEHOLDER"));
    }

    #[test]
    fn an_empty_sequence_routes_to_nothing_without_panicking() {
        let o = optimizer(&[(1, 501)], &[("0402", 501)]);
        let route = o.optimize(&sequence(vec![]));

        assert!(route.batches.is_empty());
        assert!(route.is_complete());
        assert_eq!(route.time_saved_fraction(), 0.0);
    }

    #[test]
    fn greedy_and_local_search_agree_on_a_trivial_job_and_neither_regresses() {
        let steps = (0..9)
            .map(|i| {
                let f = f64::from(i);
                pick(i64::from(i), i64::from(i), "0402", (f * 20.0, 0.0), (400.0, f * 20.0))
            })
            .collect::<Vec<_>>();
        let mut o = optimizer(&[(1, 501), (2, 501)], &[("0402", 501)]);

        o.effort = Effort::Greedy;
        let greedy = o.optimize(&sequence(steps.clone()));
        o.effort = Effort::LocalSearch { max_passes: 40 };
        let searched = o.optimize(&sequence(steps));

        assert!(
            searched.seconds <= greedy.seconds + 1e-6,
            "local search {} s must not be worse than greedy {} s",
            searched.seconds,
            greedy.seconds
        );
        assert_eq!(searched.batches.len(), greedy.batches.len());
    }
}
