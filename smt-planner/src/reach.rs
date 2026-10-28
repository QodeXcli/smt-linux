//! Which head can reach which point: the gantry's travel against the head's spread.
//!
//! The eight nozzles sit side by side along X, about 22 mm apart and 155 mm from the first
//! to the eighth (`docs/head-geometry.md`). Only one place on the machine is ever under the
//! top camera, so for a nozzle's *tip* to be over a point the **gantry** has to go to
//!
//! ```text
//! G = P - top_link - offset_n
//! ```
//!
//! where `P` is the point (a feeder's pocket, a part on the board, the reject station),
//! `top_link` is where nozzle 1 sits relative to the camera and `offset_n` is nozzle `n`
//! relative to nozzle 1 (`cycle.ps1`, `Get-RunGantryPoint`). That target must lie inside the
//! gantry's travel. Because the offsets all point the same way, the two ends of the feeder
//! bank are out of reach for opposite ends of the head: the nozzles far from nozzle 1 cannot
//! get to the pockets nearest the travel's low-X end, and nozzle 1 and its neighbours cannot
//! get to the pockets nearest the high-X end. **Which** nozzles lose **which** feeders is
//! not a list anybody keeps — it follows from three things the machine already holds (the
//! taught pocket, the calibration, the travel) — so it is computed here, never typed in.
//!
//! # The rule is the server's rule, byte for byte
//!
//! [`ReachFrame::check`] does what the production check does for every pick, place and
//! reject point: subtract the top link and the offset, round to three decimals **half to
//! even** (the .NET `Math.Round` the server uses), and accept a point only if it lies
//! **inside or on** the travel on both axes. A point 0.0006 mm outside is refused; one
//! 0.0004 mm outside rounds onto the limit and is accepted, as the server accepts it. Two
//! answers for one point — one here, one on the machine — is how a plan passes a check and
//! stalls at the first pick, so there is deliberately no tolerance and no clamping.
//!
//! # ⚠ What this does and does not establish
//!
//! * It is a **planning refusal**, not a safety function. The travel it checks lives only in
//!   the host: no controller or drive enforces it (`docs/SAFETY-RESIDUALS.md`), the E-stop
//!   is single-channel and needs a person, and there is no guard interlock.
//! * The offsets are whatever the caller passes. On this machine they are the factory
//!   head-table figures, read and **not measured** (`nozzle-calibration.json`,
//!   `calibrated: false`), so a reach verdict inherits that uncertainty. Every verdict
//!   carries [`Reach::offset_measured`] / [`ReachRefusal::Outside::offset_measured`] so a
//!   report can say so rather than sound certain.
//! * It says nothing about a **mechanical** obstruction that is not travel — a cable chain,
//!   a feeder bank's bracket, a neighbouring nozzle's body. Those, if any, are facts only the
//!   operator has, and they are not invented here.

use std::collections::BTreeMap;

use smt_contract::pneumatic::HeadId;

use crate::slots::Slot;

/// Rounds to three decimals, ties to even — the .NET `Math.Round(x, 3)` the server applies to
/// every gantry point it works out (scale by 1000, round half to even, scale back).
///
/// Written out rather than `f64::round_ties_even` because the workspace's minimum Rust
/// version predates that method.
#[must_use]
pub fn round3(v: f64) -> f64 {
    let scaled = v * 1000.0;
    let nearest = scaled.round();
    // `round` breaks ties away from zero; a tie is exactly half-way, and then the even
    // neighbour is the one whose half is a whole number.
    let rounded =
        if (scaled - scaled.trunc()).abs() == 0.5 { 2.0 * (scaled / 2.0).round() } else { nearest };
    rounded / 1000.0
}

/// A gantry axis.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Axis {
    /// The long axis, along which the nozzles and the feeder bank run.
    X,
    /// The cross axis.
    Y,
}

impl Axis {
    /// `"X"` or `"Y"`.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Axis::X => "X",
            Axis::Y => "Y",
        }
    }
}

/// Which end of an axis's travel a target falls off.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Side {
    /// Below the travel's minimum.
    Low,
    /// Above the travel's maximum.
    High,
}

/// One axis on which a gantry target is outside the travel.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Violation {
    /// The axis.
    pub axis: Axis,
    /// Which end it falls off.
    pub side: Side,
    /// The limit it crosses, millimetres.
    pub limit_mm: f64,
    /// How far past the limit the target is, millimetres. Always positive.
    pub short_mm: f64,
}

/// Why a reach frame could not be built.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum ReachDefect {
    /// A travel limit is not a finite number.
    EnvelopeNotFinite,
    /// A travel's minimum is above its maximum.
    EnvelopeInverted(Axis),
    /// The top link is not a pair of finite numbers.
    TopLinkNotFinite,
    /// A head's offset is not a pair of finite numbers.
    OffsetNotFinite(HeadId),
}

/// The gantry's travel, inclusive at both ends, in the gantry counter's frame.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct GantryEnvelope {
    /// Lowest X the gantry may be commanded to, millimetres.
    pub x_min_mm: f64,
    /// Highest X.
    pub x_max_mm: f64,
    /// Lowest Y.
    pub y_min_mm: f64,
    /// Highest Y.
    pub y_max_mm: f64,
}

impl GantryEnvelope {
    /// Build a travel envelope.
    ///
    /// # Errors
    ///
    /// A limit that is not finite, or a minimum above its maximum. A travel that could
    /// not be checked is not "unlimited", so nothing is built from it.
    pub fn new(
        x_min_mm: f64,
        x_max_mm: f64,
        y_min_mm: f64,
        y_max_mm: f64,
    ) -> Result<Self, ReachDefect> {
        if ![x_min_mm, x_max_mm, y_min_mm, y_max_mm].iter().all(|v| v.is_finite()) {
            return Err(ReachDefect::EnvelopeNotFinite);
        }
        if x_min_mm > x_max_mm {
            return Err(ReachDefect::EnvelopeInverted(Axis::X));
        }
        if y_min_mm > y_max_mm {
            return Err(ReachDefect::EnvelopeInverted(Axis::Y));
        }
        Ok(Self { x_min_mm, x_max_mm, y_min_mm, y_max_mm })
    }

    /// Whether a gantry target is inside or on the travel (the server's inclusive test).
    #[must_use]
    pub fn contains(&self, x_mm: f64, y_mm: f64) -> bool {
        x_mm >= self.x_min_mm
            && x_mm <= self.x_max_mm
            && y_mm >= self.y_min_mm
            && y_mm <= self.y_max_mm
    }

    /// Every axis on which the target is outside the travel, X first. Empty when inside.
    #[must_use]
    pub fn violations(&self, x_mm: f64, y_mm: f64) -> Vec<Violation> {
        let mut out = Vec::new();
        for (axis, v, lo, hi) in [
            (Axis::X, x_mm, self.x_min_mm, self.x_max_mm),
            (Axis::Y, y_mm, self.y_min_mm, self.y_max_mm),
        ] {
            if v < lo {
                out.push(Violation { axis, side: Side::Low, limit_mm: lo, short_mm: lo - v });
            } else if v > hi {
                out.push(Violation { axis, side: Side::High, limit_mm: hi, short_mm: v - hi });
            }
        }
        out
    }
}

/// A nozzle's place relative to nozzle 1, and whether anyone measured it.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct HeadReachOffset {
    /// X of this nozzle minus X of nozzle 1, millimetres.
    pub x_mm: f64,
    /// Same, Y.
    pub y_mm: f64,
    /// `true` when this offset was measured (`calibrated` in `nozzle-calibration.json`);
    /// `false` for the factory head-table figure, which was read and not measured.
    pub measured: bool,
}

/// A point a head can reach, with the gantry target that reaches it.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Reach {
    /// The head.
    pub head: HeadId,
    /// The gantry X for the head's tip to be over the point, rounded as the server rounds it.
    pub gantry_x_mm: f64,
    /// Same, Y.
    pub gantry_y_mm: f64,
    /// Whether the head's offset was measured. `false` means the verdict rests on a
    /// factory figure.
    pub offset_measured: bool,
}

/// Why a head cannot be sent to a point.
#[derive(Debug, Clone, PartialEq)]
pub enum ReachRefusal {
    /// The frame holds no offset for this head, so its tip's place is unknown. Never
    /// guessed from the nozzle's number or a nominal pitch.
    NoOffset(HeadId),
    /// The placements of one feeder carry no pick point, so nothing can be checked.
    PointUnknown,
    /// The placements of one feeder name different pick points, though a feeder has one
    /// pocket. A program that says so is wrong somewhere, and which is right is not
    /// decided here.
    PointsDisagree,
    /// The point is not a finite number.
    PointNotFinite,
    /// The gantry would have to leave its travel to put this head's tip over the point.
    Outside {
        /// The head.
        head: HeadId,
        /// The gantry X that would be needed, millimetres.
        gantry_x_mm: f64,
        /// The gantry Y that would be needed, millimetres.
        gantry_y_mm: f64,
        /// Each axis it falls off, X first.
        violations: Vec<Violation>,
        /// Whether the head's offset was measured.
        offset_measured: bool,
    },
}

impl ReachRefusal {
    /// A sentence for an operator, naming the axis, the end and the distance.
    #[must_use]
    pub fn describe(&self) -> String {
        match self {
            ReachRefusal::NoOffset(h) => {
                format!(
                    "head {} has no offset in the calibration, so where its tip is is unknown",
                    h.0
                )
            }
            ReachRefusal::PointUnknown => "the program gives this feeder no pick point".to_owned(),
            ReachRefusal::PointsDisagree => {
                "the program gives this feeder more than one pick point".to_owned()
            }
            ReachRefusal::PointNotFinite => "the point is not a number".to_owned(),
            ReachRefusal::Outside {
                head,
                gantry_x_mm,
                gantry_y_mm,
                violations,
                offset_measured,
            } => {
                let why: Vec<String> = violations
                    .iter()
                    .map(|v| {
                        format!(
                            "{} {:.3} mm {} the {} limit {:.3}",
                            v.axis.name(),
                            v.short_mm,
                            if v.side == Side::Low { "below" } else { "above" },
                            if v.side == Side::Low { "lower" } else { "upper" },
                            v.limit_mm
                        )
                    })
                    .collect();
                format!(
                    "head {} cannot reach it: the gantry would have to go to X {gantry_x_mm:.3}, Y {gantry_y_mm:.3} mm, which is {}{}",
                    head.0,
                    why.join(" and "),
                    if *offset_measured {
                        ""
                    } else {
                        " (its offset is a factory figure, not measured)"
                    }
                )
            }
        }
    }
}

/// The heads that can and cannot reach one point.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct ReachSplit {
    /// Heads that can, in the order asked.
    pub reachable: Vec<HeadId>,
    /// Heads that cannot, with the reason, in the order asked.
    pub refused: Vec<ReachRefusal>,
}

/// What a frame needs to say whether a head's tip can be put over a point.
#[derive(Debug, Clone, PartialEq)]
pub struct ReachFrame {
    envelope: GantryEnvelope,
    top_link_x_mm: f64,
    top_link_y_mm: f64,
    offsets: BTreeMap<HeadId, HeadReachOffset>,
}

impl ReachFrame {
    /// Build a frame from the travel, the top link and each head's offset.
    ///
    /// # Errors
    ///
    /// A top link or an offset that is not finite.
    pub fn new(
        envelope: GantryEnvelope,
        top_link_mm: (f64, f64),
        offsets: BTreeMap<HeadId, HeadReachOffset>,
    ) -> Result<Self, ReachDefect> {
        if !(top_link_mm.0.is_finite() && top_link_mm.1.is_finite()) {
            return Err(ReachDefect::TopLinkNotFinite);
        }
        if let Some((h, _)) =
            offsets.iter().find(|(_, o)| !(o.x_mm.is_finite() && o.y_mm.is_finite()))
        {
            return Err(ReachDefect::OffsetNotFinite(*h));
        }
        Ok(Self { envelope, top_link_x_mm: top_link_mm.0, top_link_y_mm: top_link_mm.1, offsets })
    }

    /// The travel this frame checks against.
    #[must_use]
    pub const fn envelope(&self) -> GantryEnvelope {
        self.envelope
    }

    /// Whether `head`'s tip can be put over the point `(x_mm, y_mm)`, and where the
    /// gantry must go to do it.
    ///
    /// # Errors
    ///
    /// [`ReachRefusal::Outside`] when the gantry target leaves the travel, otherwise the
    /// refusal naming what is missing.
    pub fn check(&self, head: HeadId, x_mm: f64, y_mm: f64) -> Result<Reach, ReachRefusal> {
        if !(x_mm.is_finite() && y_mm.is_finite()) {
            return Err(ReachRefusal::PointNotFinite);
        }
        let off = self.offsets.get(&head).ok_or(ReachRefusal::NoOffset(head))?;
        // The same operations in the same order as the server: (P - top_link) - offset, then
        // round to three decimals, half to even.
        let gx = round3(x_mm - self.top_link_x_mm - off.x_mm);
        let gy = round3(y_mm - self.top_link_y_mm - off.y_mm);
        let violations = self.envelope.violations(gx, gy);
        if violations.is_empty() {
            Ok(Reach { head, gantry_x_mm: gx, gantry_y_mm: gy, offset_measured: off.measured })
        } else {
            Err(ReachRefusal::Outside {
                head,
                gantry_x_mm: gx,
                gantry_y_mm: gy,
                violations,
                offset_measured: off.measured,
            })
        }
    }

    /// [`ReachFrame::check`] for a point that may be missing. A missing point is a refusal,
    /// never a pass: an unchecked pick is not a reachable one.
    ///
    /// # Errors
    ///
    /// As [`ReachFrame::check`], and [`ReachRefusal::PointUnknown`] for `None`.
    pub fn check_opt(
        &self,
        head: HeadId,
        point: Option<(f64, f64)>,
    ) -> Result<Reach, ReachRefusal> {
        match point {
            Some((x, y)) => self.check(head, x, y),
            None => Err(ReachRefusal::PointUnknown),
        }
    }

    /// Split `heads` into those that can and those that cannot reach the point.
    #[must_use]
    pub fn split(&self, heads: &[HeadId], x_mm: f64, y_mm: f64) -> ReachSplit {
        let mut out = ReachSplit::default();
        for &h in heads {
            match self.check(h, x_mm, y_mm) {
                Ok(_) => out.reachable.push(h),
                Err(r) => out.refused.push(r),
            }
        }
        out
    }

    /// The ids of the slots at least one of `heads` can reach, in slot order.
    ///
    /// This is what [`crate::slots::PartDemand::allowed_slots`] wants: a part whose heads
    /// cannot reach a slot must never be laid out there, however much travel it would save.
    #[must_use]
    pub fn slots_reachable_by(&self, slots: &[Slot], heads: &[HeadId]) -> Vec<i64> {
        slots
            .iter()
            .filter(|s| heads.iter().any(|&h| self.check(h, s.x_mm, s.y_mm).is_ok()))
            .map(|s| s.id)
            .collect()
    }

    /// For each head, the ids of the points it cannot reach — the shape the operator asks
    /// the question in ("nozzle 8 cannot pick from feeders 1 to 6").
    ///
    /// `points` is `(id, x_mm, y_mm)`. A head that can reach every point is absent from
    /// the result, so an empty map means every head reaches every point.
    #[must_use]
    pub fn unreachable_by_head(
        &self,
        heads: &[HeadId],
        points: &[(i64, f64, f64)],
    ) -> BTreeMap<HeadId, Vec<i64>> {
        let mut out: BTreeMap<HeadId, Vec<i64>> = BTreeMap::new();
        for &h in heads {
            for &(id, x, y) in points {
                if self.check(h, x, y).is_err() {
                    out.entry(h).or_default().push(id);
                }
            }
        }
        out
    }
}

/// Collapse ids into inclusive runs: `[1,2,3,4,5,6,74,75]` becomes `[(1,6),(74,75)]`.
///
/// The input need not be sorted or free of repeats. It is how a reach table is read aloud:
/// "feeders 1 to 6 and 74 to 80".
#[must_use]
pub fn compress_ranges(ids: &[i64]) -> Vec<(i64, i64)> {
    let mut sorted: Vec<i64> = ids.to_vec();
    sorted.sort_unstable();
    sorted.dedup();
    let mut out: Vec<(i64, i64)> = Vec::new();
    for id in sorted {
        match out.last_mut() {
            Some((_, hi)) if *hi + 1 == id => *hi = id,
            _ => out.push((id, id)),
        }
    }
    out
}

/// [`compress_ranges`] as text: `1-6, 74-80`, a lone id as itself.
#[must_use]
pub fn ranges_text(ids: &[i64]) -> String {
    compress_ranges(ids)
        .into_iter()
        .map(|(lo, hi)| if lo == hi { lo.to_string() } else { format!("{lo}-{hi}") })
        .collect::<Vec<_>>()
        .join(", ")
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The test world of `scripts/test_run_plan.ps1`: travel X 20..660, Y 20..500,
    /// top link (12.5, -3.25), and these offsets (nozzle_1 frame).
    fn frame() -> ReachFrame {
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
            .map(|&(h, x, y)| (HeadId(h), HeadReachOffset { x_mm: x, y_mm: y, measured: true }))
            .collect();
        ReachFrame::new(
            GantryEnvelope::new(20.0, 660.0, 20.0, 500.0).expect("envelope"),
            (12.5, -3.25),
            offsets,
        )
        .expect("frame")
    }

    #[test]
    fn round3_is_half_to_even_like_the_servers_math_round() {
        // The cases that make half-to-even different from half-away-from-zero.
        assert_eq!(round3(0.0005), 0.0); // 0.5 -> 0 (even)
        assert_eq!(round3(0.0015), 0.002); // 1.5 -> 2 (even)
        assert_eq!(round3(0.0025), 0.002); // 2.5 -> 2 (even)
        assert_eq!(round3(-0.0025), -0.002);
        assert_eq!(round3(-0.0015), -0.002);
        // Ordinary values are unaffected.
        assert_eq!(round3(19.9996), 20.0);
        assert_eq!(round3(19.9994), 19.999);
        assert_eq!(round3(16.4), 16.4);
        assert_eq!(round3(-2.25), -2.25);
    }

    #[test]
    fn a_pick_point_is_turned_into_the_hand_checked_gantry_point() {
        // test_run_plan.ps1: feeder 7 at x 95, nozzle 4 (66.1): 95 - 12.5 - 66.1 = 16.4, refused.
        let r = frame().check(HeadId(4), 95.0, 200.0).expect_err("outside the travel");
        match r {
            ReachRefusal::Outside { gantry_x_mm, gantry_y_mm, violations, .. } => {
                assert_eq!(gantry_x_mm, 16.4);
                // y: 200 - (-3.25) - 0.15 = 203.1
                assert_eq!(gantry_y_mm, 203.1);
                assert_eq!(violations.len(), 1);
                let v = violations.first().expect("one violation");
                assert_eq!((v.axis, v.side, v.limit_mm), (Axis::X, Side::Low, 20.0));
                assert!((v.short_mm - 3.6).abs() < 1e-9, "{}", v.short_mm);
            }
            other => panic!("expected Outside, got {other:?}"),
        }
    }

    #[test]
    fn the_limits_are_inclusive_and_the_figure_checked_is_the_rounded_one() {
        let f = frame();
        // Nozzle 1 at x 32.5: exactly 20.0, the lower limit, accepted.
        assert!(f.check(HeadId(1), 32.5, 100.0).is_ok());
        // 32.4996 gives 19.9996, which rounds to 20.000 and is accepted, as on the server.
        assert!(f.check(HeadId(1), 32.4996, 100.0).is_ok());
        // 32.4994 gives 19.9994, which rounds to 19.999 and is refused.
        assert!(f.check(HeadId(1), 32.4994, 100.0).is_err());
        // 32.0 gives 19.5: refused, never clamped.
        assert!(f.check(HeadId(1), 32.0, 100.0).is_err());
        // The upper end is inclusive too: 672.5 less 12.5 is exactly 660.
        assert!(f.check(HeadId(1), 672.5, 100.0).is_ok());
        assert!(f.check(HeadId(1), 672.6, 100.0).is_err());
    }

    #[test]
    fn nozzle_two_loses_a_pocket_nozzle_one_keeps() {
        // test_run_plan.ps1: feeder 3 at 32.5 - nozzle 2: 32.5 - 12.5 - 22.25 = -2.25.
        let f = frame();
        assert!(f.check(HeadId(1), 32.5, 100.0).is_ok());
        assert!(f.check(HeadId(2), 32.5, 100.0).is_err());
    }

    #[test]
    fn the_two_ends_of_a_feeder_bank_cost_opposite_nozzles() {
        // A bank 17 mm apart with feeder 1 at the low-X end (x 100) and feeder 80 at the
        // high-X end. The first feeders are lost by the nozzles furthest from nozzle 1; the last
        // feeders by the nozzles nearest it. This is the shape the operator described.
        let f = frame();
        let heads: Vec<HeadId> = (1..=8).map(HeadId).collect();
        let points: Vec<(i64, f64, f64)> =
            (1..=80).map(|i| (i, 100.0 + 17.0 * (i - 1) as f64, 200.0)).collect();
        let lost = f.unreachable_by_head(&heads, &points);

        // Low end: nozzle 8 (154.8) needs P >= 20 + 12.5 + 154.8 = 187.3, so feeders at
        // 100 + 17 (i-1) < 187.3 -> i-1 <= 5 -> feeders 1..=6 are out of its reach.
        let n8_low: Vec<i64> = lost
            .get(&HeadId(8))
            .cloned()
            .unwrap_or_default()
            .into_iter()
            .filter(|&i| i <= 40)
            .collect();
        assert_eq!(ranges_text(&n8_low), "1-6");
        // Nozzle 1 loses nothing at the low end and only the far high end: P <= 660 + 12.5.
        let n1 = lost.get(&HeadId(1)).cloned().unwrap_or_default();
        assert!(n1.iter().all(|&i| 100.0 + 17.0 * (i - 1) as f64 > 672.5), "{n1:?}");
        // Every head's lost set is a prefix, a suffix, or both: never a hole in the middle.
        for ids in lost.values() {
            let runs = compress_ranges(ids);
            assert!(runs.len() <= 2, "{runs:?}");
            if let [(lo, _), (_, hi)] = runs.as_slice() {
                assert_eq!((*lo, *hi), (1, 80));
            }
        }
    }

    #[test]
    fn a_head_with_no_offset_is_refused_not_guessed() {
        let f = frame();
        assert_eq!(f.check(HeadId(9), 200.0, 200.0), Err(ReachRefusal::NoOffset(HeadId(9))));
    }

    #[test]
    fn a_missing_or_non_finite_point_is_a_refusal() {
        let f = frame();
        assert_eq!(f.check_opt(HeadId(1), None), Err(ReachRefusal::PointUnknown));
        assert_eq!(f.check(HeadId(1), f64::NAN, 1.0), Err(ReachRefusal::PointNotFinite));
        assert_eq!(f.check(HeadId(1), 1.0, f64::INFINITY), Err(ReachRefusal::PointNotFinite));
    }

    #[test]
    fn both_axes_are_reported_when_both_are_outside() {
        let f = frame();
        // x: 5 - 12.5 - 0 = -7.5 (low); y: 600 + 3.25 - 0 = 603.25 (high)
        let r = f.check(HeadId(1), 5.0, 600.0).expect_err("outside");
        let ReachRefusal::Outside { violations, .. } = r else { panic!("expected Outside") };
        assert_eq!(violations.len(), 2);
        assert_eq!(violations.first().map(|v| (v.axis, v.side)), Some((Axis::X, Side::Low)));
        assert_eq!(violations.get(1).map(|v| (v.axis, v.side)), Some((Axis::Y, Side::High)));
    }

    #[test]
    fn the_sentence_names_the_axis_the_end_the_distance_and_the_factory_caveat() {
        let mut offsets = BTreeMap::new();
        offsets.insert(HeadId(8), HeadReachOffset { x_mm: 154.8, y_mm: 0.0, measured: false });
        let f = ReachFrame::new(
            GantryEnvelope::new(20.0, 660.0, 20.0, 500.0).expect("env"),
            (12.5, 0.0),
            offsets,
        )
        .expect("frame");
        let s = f.check(HeadId(8), 150.0, 100.0).expect_err("outside").describe();
        assert!(s.contains("head 8"), "{s}");
        assert!(s.contains("X 37.300 mm below the lower limit 20.000"), "{s}");
        assert!(s.contains("factory figure, not measured"), "{s}");
    }

    #[test]
    fn slots_reachable_by_keeps_a_slot_when_any_head_can_use_it() {
        let f = frame();
        let slots = vec![
            Slot { id: 1, x_mm: 100.0, y_mm: 200.0 },
            Slot { id: 2, x_mm: 300.0, y_mm: 200.0 },
            Slot { id: 3, x_mm: 700.0, y_mm: 200.0 },
        ];
        // Nozzle 8 alone: slot 1 (100 - 12.5 - 154.8 = -67.3) is below the travel; slot 2 and
        // slot 3 (700 - 12.5 - 154.8 = 532.7) are inside it.
        assert_eq!(f.slots_reachable_by(&slots, &[HeadId(8)]), vec![2, 3]);
        // Nozzle 1 alone is the mirror image: slot 3 (700 - 12.5 = 687.5) is above the travel.
        assert_eq!(f.slots_reachable_by(&slots, &[HeadId(1)]), vec![1, 2]);
        // Either of the two: every slot has someone who can use it.
        assert_eq!(f.slots_reachable_by(&slots, &[HeadId(1), HeadId(8)]), vec![1, 2, 3]);
        // No heads: nothing is reachable.
        assert!(f.slots_reachable_by(&slots, &[]).is_empty());
    }

    #[test]
    fn construction_refuses_what_it_cannot_check_against() {
        assert_eq!(
            GantryEnvelope::new(f64::NAN, 1.0, 0.0, 1.0),
            Err(ReachDefect::EnvelopeNotFinite)
        );
        assert_eq!(
            GantryEnvelope::new(2.0, 1.0, 0.0, 1.0),
            Err(ReachDefect::EnvelopeInverted(Axis::X))
        );
        assert_eq!(
            GantryEnvelope::new(0.0, 1.0, 2.0, 1.0),
            Err(ReachDefect::EnvelopeInverted(Axis::Y))
        );
        let env = GantryEnvelope::new(0.0, 1.0, 0.0, 1.0).expect("env");
        assert_eq!(
            ReachFrame::new(env, (f64::NAN, 0.0), BTreeMap::new()),
            Err(ReachDefect::TopLinkNotFinite)
        );
        let mut offsets = BTreeMap::new();
        offsets
            .insert(HeadId(3), HeadReachOffset { x_mm: f64::INFINITY, y_mm: 0.0, measured: true });
        assert_eq!(
            ReachFrame::new(env, (0.0, 0.0), offsets),
            Err(ReachDefect::OffsetNotFinite(HeadId(3)))
        );
    }

    #[test]
    fn ranges_are_read_the_way_the_operator_says_them() {
        assert_eq!(
            compress_ranges(&[74, 1, 2, 3, 4, 5, 6, 75, 76, 77, 78, 79, 80, 3]),
            vec![(1, 6), (74, 80)]
        );
        assert_eq!(ranges_text(&[74, 1, 2, 3, 4, 5, 6, 75, 76, 77, 78, 79, 80]), "1-6, 74-80");
        assert_eq!(ranges_text(&[5]), "5");
        assert_eq!(ranges_text(&[]), "");
        assert_eq!(ranges_text(&[1, 3]), "1, 3");
    }
}
