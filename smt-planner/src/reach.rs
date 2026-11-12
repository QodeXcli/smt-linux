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
//! # What the owner declared, and why it outranks the arithmetic
//!
//! The owner (2026-10-28) states two physical facts about the head and the feeder banks:
//! nozzle 8 cannot reach the first six feeders of a side, and from the other end nozzle 1
//! cannot reach the last seven. The machine has feeders on two sides, 40 on each and 80 in
//! all: 1 to 40 on one side and 41 to 80 on the other, 41 facing 1 and 80 facing 40, one
//! pocket each (owner, 2026-10-28). So nozzle 8 cannot reach feeders 1 to 6 and 41 to 46,
//! and nozzle 1 cannot reach 34 to 40 and 74 to 80. The arithmetic is per pocket and finds
//! the ends of both sides from the taught pockets; only these four ranges are declared.
//!
//! They are held as [`DeclaredReach`] ([`DeclaredReach::owner_2026_10_28`]
//! is the list) and attached to a frame with [`ReachFrame::with_declared`], or by building
//! it with [`ReachFrame::for_this_machine`]. A declared pair is refused **whatever the
//! arithmetic says** — also when it cannot say anything (no pocket taught, no offset) and
//! when its inputs are off — and the refusal carries a [`GeometryVerdict`]: did the
//! arithmetic agree (it falls off the very end of the X travel the declaration describes),
//! refuse for another reason, say the opposite, or fail to tell. A disagreement is how a
//! wrong top link, offset, limit or pocket shows up — or a mechanical obstacle this
//! travel-only arithmetic cannot see — as a nozzle the operator says cannot go there, instead
//! of as a nozzle sent where it cannot. The verdict used is the arithmetic's **plus** the
//! declared pairs: everything the arithmetic refuses stays refused (it refuses more than the
//! declared pairs for the nozzles in between), and the declared pairs are refused on top,
//! also where the arithmetic alone would let the nozzle through. The declarations are keyed
//! by feeder **number** (the slot a pocket belongs to), which is how the page's
//! `REACH_DECLARED` keys them.
//!
//! ⚠ **The declarations apply only to a frame that carries them.** [`ReachFrame::new`] is the
//! bare arithmetic and carries none; nothing in this workspace outside tests builds a frame
//! yet, so a caller that does must use [`ReachFrame::for_this_machine`] (or
//! [`ReachFrame::with_declared`]) and a pick must go through [`ReachFrame::check_feeder`],
//! [`ReachFrame::split_feeder`] or [`ReachFrame::judge_feeder`] — [`ReachFrame::check`],
//! [`ReachFrame::check_opt`] and [`ReachFrame::split`] know no feeder and are arithmetic only.
//!
//! The server holds the same list (`Get-DeclaredReach` in `webui-server.ps1`; one list in
//! three places, held equal by `scripts/test_reach_page.mjs`): its run check raises
//! `nozzle_cannot_reach_feeder` for a declared pair, and its nozzle-to-feeder move refuses
//! one with the same code. The page and this planner refuse the declared ones before a plan
//! is sent.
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

/// A pair the owner states as physical fact: this head cannot reach these feeders.
///
/// It is a statement about the machine, not a calculation, so it is kept apart from the
/// arithmetic and carries who said it and when.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeclaredReach {
    /// The head that cannot reach.
    pub head: HeadId,
    /// The first feeder number it cannot reach.
    pub first_feeder: i64,
    /// The last feeder number it cannot reach (inclusive).
    pub last_feeder: i64,
    /// The end of the X travel the declaration describes: [`Side::Low`] for a nozzle that loses
    /// the low-X end of the bank (nozzle 8), [`Side::High`] for one that loses the high-X end
    /// (nozzle 1). The arithmetic *agrees* with the declaration only when it falls off that end.
    ///
    /// ⚠ This is an end of the X **travel**, not a row of the machine: the two rows of feeders
    /// (1 to 40 and 41 to 80) are told apart by the feeder numbers a declaration covers.
    pub side: Side,
    /// Who declared it.
    pub by: String,
    /// When, `YYYY-MM-DD`.
    pub on: String,
}

impl DeclaredReach {
    /// Whether this declaration covers `head` at `feeder`.
    #[must_use]
    pub fn covers(&self, head: HeadId, feeder: i64) -> bool {
        self.head == head && (self.first_feeder..=self.last_feeder).contains(&feeder)
    }

    /// What the owner declared on 2026-10-28: on **each** of the machine's two sides, nozzle 8
    /// cannot reach the first six feeders and nozzle 1 cannot reach the last seven.
    ///
    /// The feeders stand on two sides, numbered 1 to 40 on one and 41 to 80 on the other,
    /// 41 facing 1 and 80 facing 40, so both sides run the same way along X and the same
    /// limits hold on each: nozzle 8 loses 1 to 6 and 41 to 46, nozzle 1 loses 34 to 40 and
    /// 74 to 80. Each side's range is its own declaration, and a test holds the two sides
    /// alike (every declaration has its twin 40 feeders on).
    ///
    /// Mirrors `REACH_DECLARED` in `webui/index.html` and `Get-DeclaredReach` in
    /// `webui-server.ps1`: one list in three places, held equal by
    /// `scripts/test_reach_page.mjs`, which reads this function's source.
    #[must_use]
    pub fn owner_2026_10_28() -> Vec<DeclaredReach> {
        let by = "the owner".to_owned();
        let on = "2026-10-28".to_owned();
        vec![
            DeclaredReach {
                head: HeadId(8),
                first_feeder: 1,
                last_feeder: 6,
                side: Side::Low,
                by: by.clone(),
                on: on.clone(),
            },
            DeclaredReach {
                head: HeadId(8),
                first_feeder: 41,
                last_feeder: 46,
                side: Side::Low,
                by: by.clone(),
                on: on.clone(),
            },
            DeclaredReach {
                head: HeadId(1),
                first_feeder: 34,
                last_feeder: 40,
                side: Side::High,
                by: by.clone(),
                on: on.clone(),
            },
            DeclaredReach {
                head: HeadId(1),
                first_feeder: 74,
                last_feeder: 80,
                side: Side::High,
                by,
                on,
            },
        ]
    }
}

/// What the arithmetic alone says about a declared pair.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GeometryVerdict {
    /// It also puts the gantry outside the travel, at the very end of the X travel the
    /// declaration describes: the two agree.
    Agrees,
    /// It refuses too, but not at that end (the other end of X, or Y): a taught pocket or a
    /// limit is suspect. The declaration still wins.
    OtherReason,
    /// It says the head reaches: the declaration and the numbers disagree, and one of the
    /// top link, the head's offset, the travel or the pocket is wrong — or there is a
    /// mechanical obstacle this travel-only arithmetic cannot see. The declaration wins.
    Disagrees,
    /// It cannot tell (no offset, no pocket, a point that is not a number).
    CannotTell,
}

/// Why a head cannot be sent to a point.
#[derive(Debug, Clone, PartialEq)]
pub enum ReachRefusal {
    /// The owner declared that this head cannot reach this feeder, whatever the arithmetic
    /// says. See [`DeclaredReach`].
    Declared {
        /// The declaration that covers the pair.
        declaration: DeclaredReach,
        /// The feeder it was asked about.
        feeder: i64,
        /// What the arithmetic alone said.
        geometry: GeometryVerdict,
    },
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
            ReachRefusal::Declared { declaration: d, feeder, geometry } => {
                let tail = match geometry {
                    GeometryVerdict::Agrees => "the arithmetic agrees",
                    GeometryVerdict::OtherReason => {
                        "the arithmetic refuses it too, but not at the end of the X travel the \
                         declaration describes, so a taught pocket or a limit is suspect"
                    }
                    GeometryVerdict::Disagrees => {
                        "the arithmetic says it reaches, so the top link, the head's offset, the \
                         travel or the pocket is wrong, or there is a mechanical obstacle the \
                         travel-only arithmetic cannot see; the declaration takes precedence"
                    }
                    GeometryVerdict::CannotTell => {
                        "the arithmetic has nothing to judge it by (no usable pick point or offset)"
                    }
                };
                format!(
                    "head {} cannot reach feeder {feeder}: {} ({}) declared that head {} physically cannot reach feeders {}-{}; {tail}",
                    d.head.0, d.by, d.on, d.head.0, d.first_feeder, d.last_feeder
                )
            }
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
    declared: Vec<DeclaredReach>,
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
        Ok(Self {
            envelope,
            top_link_x_mm: top_link_mm.0,
            top_link_y_mm: top_link_mm.1,
            offsets,
            declared: Vec::new(),
        })
    }

    /// [`ReachFrame::new`] with the owner's declared pairs
    /// ([`DeclaredReach::owner_2026_10_28`]) attached: the frame to build for this machine.
    ///
    /// # Errors
    ///
    /// As [`ReachFrame::new`].
    pub fn for_this_machine(
        envelope: GantryEnvelope,
        top_link_mm: (f64, f64),
        offsets: BTreeMap<HeadId, HeadReachOffset>,
    ) -> Result<Self, ReachDefect> {
        Ok(Self::new(envelope, top_link_mm, offsets)?
            .with_declared(DeclaredReach::owner_2026_10_28()))
    }

    /// The same frame with the owner's declared pairs attached (see [`DeclaredReach`]).
    /// Replaces any declarations the frame held.
    #[must_use]
    pub fn with_declared(mut self, declared: Vec<DeclaredReach>) -> Self {
        self.declared = declared;
        self
    }

    /// The declared pairs this frame holds.
    #[must_use]
    pub fn declared(&self) -> &[DeclaredReach] {
        &self.declared
    }

    /// The declaration that covers `head` at `feeder`, if one does.
    #[must_use]
    pub fn declaration_for(&self, head: HeadId, feeder: i64) -> Option<&DeclaredReach> {
        self.declared.iter().find(|d| d.covers(head, feeder))
    }

    /// A geometric verdict about `head` at `feeder`, with the owner's declaration applied:
    /// a declared pair is **always** refused, whatever `geometry` says, and the refusal
    /// records whether `geometry` agreed. Any other pair keeps `geometry` as it was.
    ///
    /// # Errors
    ///
    /// [`ReachRefusal::Declared`] for a declared pair, otherwise `geometry`'s own error.
    pub fn judge_feeder<T>(
        &self,
        head: HeadId,
        feeder: i64,
        geometry: Result<T, ReachRefusal>,
    ) -> Result<T, ReachRefusal> {
        let Some(d) = self.declaration_for(head, feeder) else {
            return geometry;
        };
        let verdict = match &geometry {
            Ok(_) => GeometryVerdict::Disagrees,
            Err(ReachRefusal::Outside { violations, .. }) => {
                if violations.iter().any(|v| v.axis == Axis::X && v.side == d.side) {
                    GeometryVerdict::Agrees
                } else {
                    GeometryVerdict::OtherReason
                }
            }
            Err(_) => GeometryVerdict::CannotTell,
        };
        Err(ReachRefusal::Declared { declaration: d.clone(), feeder, geometry: verdict })
    }

    /// [`ReachFrame::check_opt`] for a feeder's pocket, with the declared pairs applied
    /// ([`ReachFrame::judge_feeder`]). Use this, not `check`, for a pick.
    ///
    /// # Errors
    ///
    /// As [`ReachFrame::judge_feeder`] over [`ReachFrame::check_opt`].
    pub fn check_feeder(
        &self,
        head: HeadId,
        feeder: i64,
        point: Option<(f64, f64)>,
    ) -> Result<Reach, ReachRefusal> {
        self.judge_feeder(head, feeder, self.check_opt(head, point))
    }

    /// The travel this frame checks against.
    #[must_use]
    pub const fn envelope(&self) -> GantryEnvelope {
        self.envelope
    }

    /// Whether `head`'s tip can be put over the point `(x_mm, y_mm)`, and where the
    /// gantry must go to do it.
    ///
    /// ⚠ The arithmetic only: it knows no feeder, so it never applies the declared pairs.
    /// For a pick use [`ReachFrame::check_feeder`].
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
    /// never a pass: an unchecked pick is not a reachable one. Arithmetic only, like `check`.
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
    ///
    /// ⚠ The arithmetic only, like [`ReachFrame::check`]; for a pick use
    /// [`ReachFrame::split_feeder`].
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

    /// [`ReachFrame::split`] for a feeder's pocket, with the declared pairs applied
    /// ([`ReachFrame::check_feeder`]).
    #[must_use]
    pub fn split_feeder(
        &self,
        heads: &[HeadId],
        feeder: i64,
        point: Option<(f64, f64)>,
    ) -> ReachSplit {
        let mut out = ReachSplit::default();
        for &h in heads {
            match self.check_feeder(h, feeder, point) {
                Ok(_) => out.reachable.push(h),
                Err(r) => out.refused.push(r),
            }
        }
        out
    }

    /// The ids of the slots at least one of `heads` can reach, in slot order. A slot id is
    /// the feeder number a declared pair is keyed by.
    ///
    /// This is what [`crate::slots::PartDemand::allowed_slots`] wants: a part whose heads
    /// cannot reach a slot must never be laid out there, however much travel it would save.
    #[must_use]
    pub fn slots_reachable_by(&self, slots: &[Slot], heads: &[HeadId]) -> Vec<i64> {
        slots
            .iter()
            .filter(|s| {
                heads.iter().any(|&h| self.check_feeder(h, s.id, Some((s.x_mm, s.y_mm))).is_ok())
            })
            .map(|s| s.id)
            .collect()
    }

    /// For each head, the ids of the points it cannot reach — the shape the operator asks
    /// the question in ("nozzle 8 cannot pick from feeders 1 to 6").
    ///
    /// `points` is `(id, x_mm, y_mm)`, the id being the feeder number a declared pair is
    /// keyed by. A head that can reach every point is absent from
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
                if self.check_feeder(h, id, Some((x, y))).is_err() {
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

    /// The rows of `scripts/fixtures/g_vectors.json`, group by group: `(group, [tx, ty, top_x, top_y, off_x, off_y, run_gx, run_gy, go_gx, go_gy])`.
    ///
    /// The file is written one row per line, between a group's header line and its closing
    /// line (`scripts/test_g_vectors.ps1 -Regenerate`), so it is read here line by line: the
    /// planner has no JSON dependency and gets none for a test.
    fn g_vector_rows() -> Vec<(String, [f64; 10])> {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../scripts/fixtures/g_vectors.json");
        let text = std::fs::read_to_string(path)
            .expect("scripts/fixtures/g_vectors.json is in the repository");
        let mut group: Option<String> = None;
        let mut rows = Vec::new();
        for line in text.lines() {
            let t = line.trim();
            if let Some(name) = t.strip_prefix('"').and_then(|r| r.strip_suffix("\": [")) {
                if line.starts_with("    \"") && !line.starts_with("     ") {
                    group = Some(name.to_string());
                    continue;
                }
            }
            if t == "]" || t == "]," {
                group = None;
                continue;
            }
            if let (Some(g), true) = (&group, t.starts_with('[')) {
                let inner = t.trim_end_matches(',').trim_start_matches('[').trim_end_matches(']');
                let cells: Vec<f64> =
                    inner.split(',').map(|c| c.trim().parse::<f64>().expect("a number")).collect();
                let row: [f64; 10] = cells.try_into().expect("ten numbers in a row");
                rows.push((g.clone(), row));
            }
        }
        rows
    }

    /// A top-level line of the table that is one `"name": ...,` entry, read as text (`g_vector_rows` shows why the file is read by hand): the part after the colon, trimmed
    /// of its trailing comma. Panics when the line is not there: the table is part of the repository.
    fn g_vector_entry(name: &str) -> String {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../scripts/fixtures/g_vectors.json");
        let text = std::fs::read_to_string(path)
            .expect("scripts/fixtures/g_vectors.json is in the repository");
        let key = format!("  \"{name}\": ");
        let line = text
            .lines()
            .find(|l| l.starts_with(&key))
            .unwrap_or_else(|| panic!("the table has a `{name}` line"));
        line[key.len()..].trim_end_matches(',').to_string()
    }

    /// The soft limits of the table as `(x_min, x_max, y_min, y_max)`, from its one-line `soft_limits` object.
    fn g_vector_limits() -> (f64, f64, f64, f64) {
        let obj = g_vector_entry("soft_limits");
        let num = |k: &str| -> f64 {
            let at =
                obj.find(&format!("\"{k}\": ")).unwrap_or_else(|| panic!("soft_limits has {k}"));
            let rest = &obj[at + k.len() + 4..];
            let end = rest.find([',', ' ', '}']).unwrap_or(rest.len());
            rest[..end].parse::<f64>().expect("a number")
        };
        (num("x_min"), num("x_max"), num("y_min"), num("y_max"))
    }

    #[test]
    fn g_vectors_the_shared_table_is_read() {
        let rows = g_vector_rows();
        let groups: std::collections::BTreeSet<&str> =
            rows.iter().map(|(g, _)| g.as_str()).collect();
        assert_eq!(
            groups.into_iter().collect::<Vec<_>>(),
            ["edge", "hand", "limit_edge", "micron", "random", "ties"]
        );
        assert!(rows.len() >= 600, "{} rows", rows.len());
        // test_run_plan.ps1's hand-checked row: feeder 7 at x 95, nozzle 4: G = (16.4, 203.1)
        let (_, first) = rows.iter().find(|(g, _)| g == "hand").expect("a hand row");
        assert_eq!((first[6], first[7]), (16.4, 203.1));
    }

    #[test]
    fn g_vectors_round3_of_the_subtraction_is_the_servers_run_g_to_the_last_bit() {
        // H1 (2026-11-12): the server's Get-RunGantryPoint is `[Math]::Round(tx - top - off, 3)`
        // (half to even, on a double); `round3` is that, and the table holds what the server made
        // of every row. Zero is zero whichever sign it has.
        let zero = |v: f64| if v == 0.0 { 0.0 } else { v };
        let mut bad = Vec::new();
        for (g, r) in g_vector_rows() {
            let gx = round3(r[0] - r[2] - r[4]);
            let gy = round3(r[1] - r[3] - r[5]);
            if zero(gx).to_bits() != zero(r[6]).to_bits()
                || zero(gy).to_bits() != zero(r[7]).to_bits()
            {
                bad.push(format!("{g} {:?}: rust {gx},{gy} table {},{}", &r[..6], r[6], r[7]));
            }
        }
        assert!(bad.is_empty(), "{} rows differ: {:?}", bad.len(), &bad[..bad.len().min(3)]);
    }

    #[test]
    fn g_vectors_reach_frame_check_gives_the_same_gantry_point_on_every_row() {
        // The same rows through the planner's own entry point (`ReachFrame::check`), with a travel
        // wide enough that no row is refused for it: the point it reports is the table's run G.
        let zero = |v: f64| if v == 0.0 { 0.0 } else { v };
        let mut bad = Vec::new();
        for (g, r) in g_vector_rows() {
            let offsets = std::iter::once((
                HeadId(2),
                HeadReachOffset { x_mm: r[4], y_mm: r[5], measured: true },
            ))
            .collect();
            let frame = ReachFrame::new(
                GantryEnvelope::new(-1.0e9, 1.0e9, -1.0e9, 1.0e9).expect("envelope"),
                (r[2], r[3]),
                offsets,
            )
            .expect("frame");
            let reach = frame
                .check(HeadId(2), r[0], r[1])
                .expect("inside a travel of a billion millimetres");
            if zero(reach.gantry_x_mm).to_bits() != zero(r[6]).to_bits()
                || zero(reach.gantry_y_mm).to_bits() != zero(r[7]).to_bits()
            {
                bad.push(format!(
                    "{g} {:?}: rust {},{} table {},{}",
                    &r[..6],
                    reach.gantry_x_mm,
                    reach.gantry_y_mm,
                    r[6],
                    r[7]
                ));
            }
        }
        assert!(bad.is_empty(), "{} rows differ: {:?}", bad.len(), &bad[..bad.len().min(3)]);
    }

    #[test]
    fn g_vectors_the_limit_edge_verdict_of_the_planner_is_the_runs_not_the_go_tips() {
        // H1 fix round (2026-11-12): the soft limits are inclusive on every path but not on the same number. The server's run check (Test-RunInLimits) judges the micron-rounded G; its go-tip
        // (Start-GantryMoveTo) and the tip preview judge the UNROUNDED target. `ReachFrame::check` rounds like the run (`round3`), so on every `limit_edge` row its verdict must be the run's
        // verdict the server pinned (the first letter of each triple of `limit_edge_pattern`: run, go-tip, preview; A accepted, R refused), and the rows where the go-tip disagrees are
        // counted: a gantry point less than half a micron past a limit is inside for the planner and the run and outside for the go button. Pinned, not changed.
        let (x_min, x_max, y_min, y_max) = g_vector_limits();
        assert_eq!((x_min, x_max, y_min, y_max), (20.0, 660.0, 20.0, 500.0));
        let pattern = g_vector_entry("limit_edge_pattern").trim_matches('"').to_string();
        let split: usize = g_vector_entry("limit_edge_split").parse().expect("a count");
        let rows: Vec<[f64; 10]> = g_vector_rows()
            .into_iter()
            .filter(|(g, _)| g == "limit_edge")
            .map(|(_, r)| r)
            .collect();
        assert_eq!(rows.len(), 132);
        assert_eq!(pattern.len(), 3 * rows.len());
        assert!(pattern.chars().all(|c| c == 'A' || c == 'R'), "{pattern}");
        let mut bad = Vec::new();
        let (mut accepted, mut accepted_go_refuses) = (0, 0);
        for (i, r) in rows.iter().enumerate() {
            let offsets = std::iter::once((
                HeadId(2),
                HeadReachOffset { x_mm: r[4], y_mm: r[5], measured: true },
            ))
            .collect();
            let frame = ReachFrame::new(
                GantryEnvelope::new(x_min, x_max, y_min, y_max).expect("envelope"),
                (r[2], r[3]),
                offsets,
            )
            .expect("frame");
            let ok = frame.check(HeadId(2), r[0], r[1]).is_ok();
            let letters = &pattern[3 * i..3 * i + 3];
            if ok != letters.starts_with('A') {
                bad.push(format!(
                    "{:?}: planner {} pattern {letters}",
                    &r[..6],
                    if ok { "accepts" } else { "refuses" }
                ));
            }
            if ok {
                accepted += 1;
                if letters.as_bytes()[1] == b'R' {
                    accepted_go_refuses += 1;
                }
            }
        }
        assert!(bad.is_empty(), "{} rows differ: {:?}", bad.len(), &bad[..bad.len().min(3)]);
        assert!(accepted > 0 && accepted < rows.len(), "{accepted} of {}", rows.len());
        assert_eq!(accepted_go_refuses, split);
        assert!(split >= 12, "{split}");
    }

    #[test]
    fn g_vectors_the_micron_rounded_g_is_within_half_a_micron_of_the_unrounded_target() {
        // The pinned divergence of the server's two paths (the run commands the rounded G, the
        // go-tip the unrounded one) never exceeds half a micron: `round3` moves a value by at
        // most 0.0005 mm, and the largest gap on the table reaches that.
        let mut max_gap = 0.0_f64;
        for (_, r) in g_vector_rows() {
            max_gap = max_gap.max((r[6] - r[8]).abs()).max((r[7] - r[9]).abs());
        }
        assert!(max_gap <= 0.0005 + 1e-9, "{max_gap}");
        assert!(max_gap > 0.0004, "{max_gap}");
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

    /// A bank where the arithmetic reaches every feeder for every head: all pockets at
    /// x 300, so even nozzle 8 needs only G = 300 - 12.5 - 154.8 = 132.7.
    fn mid_bank() -> Vec<(i64, f64, f64)> {
        (1..=80).map(|i| (i, 300.0, 200.0)).collect()
    }

    fn declared_frame() -> ReachFrame {
        frame().with_declared(DeclaredReach::owner_2026_10_28())
    }

    #[test]
    fn the_owners_declarations_are_four_and_exact_on_their_edges() {
        let d = DeclaredReach::owner_2026_10_28();
        assert_eq!(d.len(), 4);
        let cover = |h: u8, f: i64| d.iter().any(|x| x.covers(HeadId(h), f));
        // Nozzle 8: feeders 1 to 6 and 41 to 46, and not the feeder either side of a range.
        assert!(cover(8, 1) && cover(8, 6) && cover(8, 41) && cover(8, 46));
        assert!(!cover(8, 0) && !cover(8, 7) && !cover(8, 40) && !cover(8, 47));
        // Nozzle 1: feeders 34 to 40 and 74 to 80, and not the feeder either side of a range.
        assert!(cover(1, 34) && cover(1, 40) && cover(1, 74) && cover(1, 80));
        assert!(!cover(1, 33) && !cover(1, 41) && !cover(1, 73) && !cover(1, 81));
        // Nobody else, and not the other end of either side.
        assert!(!cover(7, 3) && !cover(2, 76) && !cover(2, 36) && !cover(2, 43));
        assert!(!cover(8, 76) && !cover(8, 36) && !cover(1, 3) && !cover(1, 43));
        assert!(d.iter().all(|x| x.by == "the owner" && x.on == "2026-10-28"));
        // Nozzle 8 loses the low-X end of each side, nozzle 1 the high-X end of each.
        for x in &d {
            let want = if x.head == HeadId(8) { Side::Low } else { Side::High };
            assert_eq!(x.side, want, "{x:?}");
        }
    }

    #[test]
    fn the_two_sides_are_declared_alike() {
        // The feeders stand 1 to 40 on one side and 41 to 80 on the other, 41 facing 1 and 80
        // facing 40, so both sides run the same way along X and the same limits hold on each
        // (owner, 2026-10-28): every declaration on the first side has its twin 40 feeders on.
        let d = DeclaredReach::owner_2026_10_28();
        let first_side: Vec<&DeclaredReach> = d.iter().filter(|x| x.last_feeder <= 40).collect();
        let second_side: Vec<&DeclaredReach> = d.iter().filter(|x| x.first_feeder >= 41).collect();
        assert_eq!(first_side.len(), 2);
        assert_eq!(
            first_side.len() + second_side.len(),
            d.len(),
            "no range may straddle the sides"
        );
        for x in &first_side {
            assert!(
                second_side.iter().any(|y| y.head == x.head
                    && y.side == x.side
                    && y.first_feeder == x.first_feeder + 40
                    && y.last_feeder == x.last_feeder + 40),
                "{x:?} has no twin on the other side"
            );
        }
        // And the other way round: nothing on the second side stands alone.
        for y in &second_side {
            assert!(
                first_side.iter().any(|x| y.head == x.head
                    && y.side == x.side
                    && y.first_feeder == x.first_feeder + 40
                    && y.last_feeder == x.last_feeder + 40),
                "{y:?} has no twin on the first side"
            );
        }
    }

    #[test]
    fn a_declared_pair_is_refused_whatever_the_arithmetic_says() {
        let f = declared_frame();
        // The numbers say nozzle 8 reaches feeder 3 at x 300: the declaration still wins,
        // and the refusal records the disagreement.
        match f.check_feeder(HeadId(8), 3, Some((300.0, 200.0))) {
            Err(ReachRefusal::Declared {
                feeder: 3, geometry: GeometryVerdict::Disagrees, ..
            }) => {}
            other => panic!("expected a declared refusal that disagrees, got {other:?}"),
        }
        // At x 100 the arithmetic refuses it too: the two agree.
        match f.check_feeder(HeadId(8), 3, Some((100.0, 200.0))) {
            Err(ReachRefusal::Declared { geometry: GeometryVerdict::Agrees, .. }) => {}
            other => panic!("expected a declared refusal that agrees, got {other:?}"),
        }
        // No pocket, or one that is not a number: the arithmetic cannot tell, the
        // declaration holds.
        for point in [None, Some((f64::NAN, 1.0))] {
            match f.check_feeder(HeadId(8), 3, point) {
                Err(ReachRefusal::Declared { geometry: GeometryVerdict::CannotTell, .. }) => {}
                other => panic!("expected a declared refusal, got {other:?}"),
            }
        }
        // The other end, the same way.
        assert!(matches!(
            f.check_feeder(HeadId(1), 76, Some((300.0, 200.0))),
            Err(ReachRefusal::Declared { geometry: GeometryVerdict::Disagrees, .. })
        ));
    }

    #[test]
    fn a_head_with_no_offset_cannot_tell_but_a_declaration_still_holds() {
        let f = frame().with_declared(vec![DeclaredReach {
            head: HeadId(9),
            first_feeder: 5,
            last_feeder: 5,
            side: Side::Low,
            by: "the owner".to_owned(),
            on: "2026-10-28".to_owned(),
        }]);
        assert!(matches!(
            f.check_feeder(HeadId(9), 5, Some((300.0, 200.0))),
            Err(ReachRefusal::Declared { geometry: GeometryVerdict::CannotTell, .. })
        ));
        // Next to it the head is judged as before: no offset, a refusal, never a guess.
        assert_eq!(
            f.check_feeder(HeadId(9), 6, Some((300.0, 200.0))),
            Err(ReachRefusal::NoOffset(HeadId(9)))
        );
    }

    #[test]
    fn the_declaration_is_not_widened_to_its_neighbours() {
        let f = declared_frame();
        // Feeder 7 for nozzle 8 and feeder 73 for nozzle 1 are the arithmetic's alone.
        assert!(f.check_feeder(HeadId(8), 7, Some((300.0, 200.0))).is_ok());
        assert!(f.check_feeder(HeadId(1), 73, Some((300.0, 200.0))).is_ok());
        // And the arithmetic still refuses what it refuses: nozzle 8 at x 100 on feeder 7.
        assert!(matches!(
            f.check_feeder(HeadId(8), 7, Some((100.0, 200.0))),
            Err(ReachRefusal::Outside { .. })
        ));
    }

    #[test]
    fn a_frame_without_declarations_behaves_exactly_as_before() {
        let f = frame();
        assert!(f.declared().is_empty());
        assert!(f.check_feeder(HeadId(8), 3, Some((300.0, 200.0))).is_ok());
        assert_eq!(f.check_feeder(HeadId(8), 3, None), Err(ReachRefusal::PointUnknown));
        // And with_declared replaces, it does not add.
        let g = declared_frame().with_declared(Vec::new());
        assert!(g.check_feeder(HeadId(8), 3, Some((300.0, 200.0))).is_ok());
    }

    #[test]
    fn the_operators_table_comes_out_of_the_declarations_alone_on_a_bank_the_arithmetic_passes() {
        let heads: Vec<HeadId> = (1..=8).map(HeadId).collect();
        let lost = declared_frame().unreachable_by_head(&heads, &mid_bank());
        assert_eq!(lost.len(), 2, "{lost:?}");
        assert_eq!(ranges_text(lost.get(&HeadId(8)).expect("nozzle 8")), "1-6, 41-46");
        assert_eq!(ranges_text(lost.get(&HeadId(1)).expect("nozzle 1")), "34-40, 74-80");
        // The same bank without declarations loses nothing: it is the declarations that
        // did it, not the arithmetic.
        assert!(frame().unreachable_by_head(&heads, &mid_bank()).is_empty());
    }

    #[test]
    fn the_combined_verdict_refuses_everything_the_arithmetic_refuses_and_the_declarations_on_top()
    {
        // The 17 mm bank of `the_two_ends_of_a_feeder_bank_cost_opposite_nozzles`: the
        // arithmetic alone already loses 1-6 for nozzle 8 and (74-80) for nozzle 1, and the
        // nozzles in between lose feeders too.
        let heads: Vec<HeadId> = (1..=8).map(HeadId).collect();
        let points: Vec<(i64, f64, f64)> =
            (1..=80).map(|i| (i, 100.0 + 17.0 * (i - 1) as f64, 200.0)).collect();
        let plain = frame().unreachable_by_head(&heads, &points);
        let declared = declared_frame().unreachable_by_head(&heads, &points);
        for (h, ids) in &plain {
            let with = declared.get(h).expect("a head the arithmetic refuses stays refused");
            assert!(ids.iter().all(|i| with.contains(i)), "head {}: {ids:?} vs {with:?}", h.0);
        }
        // Nozzle 5 is between the two: the arithmetic refuses it, the declarations do not name it.
        assert!(plain.contains_key(&HeadId(5)));
        assert_eq!(plain.get(&HeadId(5)), declared.get(&HeadId(5)));
    }

    #[test]
    fn agreement_means_the_end_of_the_travel_the_declaration_describes() {
        let f = declared_frame();
        let verdict = |h: u8, feeder: i64, x: f64, y: f64| match f.check_feeder(
            HeadId(h),
            feeder,
            Some((x, y)),
        ) {
            Err(ReachRefusal::Declared { geometry, .. }) => geometry,
            other => panic!("a declared pair is never reachable: {other:?}"),
        };
        // Nozzle 8 (declared at the low-X end): x 100 puts G at -67.3, off the low end of X.
        assert_eq!(verdict(8, 3, 100.0, 200.0), GeometryVerdict::Agrees);
        // The same nozzle with the pocket past the HIGH end of X, or over the Y limit: the
        // arithmetic refuses too, but not where the declaration says.
        assert_eq!(verdict(8, 3, 900.0, 200.0), GeometryVerdict::OtherReason);
        assert_eq!(verdict(8, 3, 300.0, 530.0), GeometryVerdict::OtherReason);
        // Nozzle 1 (declared at the high-X end): x 690 puts G at 677.5, off the high end.
        assert_eq!(verdict(1, 76, 690.0, 200.0), GeometryVerdict::Agrees);
        assert_eq!(verdict(1, 76, 20.0, 200.0), GeometryVerdict::OtherReason);
        // Both axes off, one of them the declared end: that is agreement.
        assert_eq!(verdict(8, 3, 100.0, 530.0), GeometryVerdict::Agrees);
        // Where the arithmetic reaches the pair is a disagreement.
        assert_eq!(verdict(8, 3, 300.0, 200.0), GeometryVerdict::Disagrees);
        assert_eq!(verdict(1, 76, 300.0, 200.0), GeometryVerdict::Disagrees);
        // The other side of the machine (41 to 80) is judged the same way, end for end.
        assert_eq!(verdict(8, 41, 100.0, 200.0), GeometryVerdict::Agrees);
        assert_eq!(verdict(8, 46, 900.0, 200.0), GeometryVerdict::OtherReason);
        assert_eq!(verdict(8, 44, 300.0, 200.0), GeometryVerdict::Disagrees);
        assert_eq!(verdict(1, 34, 690.0, 200.0), GeometryVerdict::Agrees);
        assert_eq!(verdict(1, 40, 20.0, 200.0), GeometryVerdict::OtherReason);
        assert_eq!(verdict(1, 37, 300.0, 200.0), GeometryVerdict::Disagrees);
    }

    #[test]
    fn the_machines_frame_carries_the_declarations_and_the_bare_one_does_not() {
        let env = || GantryEnvelope::new(20.0, 660.0, 20.0, 500.0).expect("env");
        let offsets: BTreeMap<HeadId, HeadReachOffset> = (1_u8..=8)
            .map(|h| {
                (
                    HeadId(h),
                    HeadReachOffset { x_mm: f64::from(h - 1) * 22.0, y_mm: 0.0, measured: true },
                )
            })
            .collect();
        let bare = ReachFrame::new(env(), (12.5, 0.0), offsets.clone()).expect("bare");
        let machine = ReachFrame::for_this_machine(env(), (12.5, 0.0), offsets).expect("machine");
        assert!(bare.declared().is_empty());
        assert_eq!(machine.declared(), DeclaredReach::owner_2026_10_28().as_slice());
        assert!(bare.check_feeder(HeadId(8), 3, Some((300.0, 200.0))).is_ok());
        assert!(machine.check_feeder(HeadId(8), 3, Some((300.0, 200.0))).is_err());
        // A defect in the arithmetic's inputs is still a defect, not a declaration.
        assert_eq!(
            ReachFrame::for_this_machine(env(), (f64::NAN, 0.0), BTreeMap::new()),
            Err(ReachDefect::TopLinkNotFinite)
        );
    }

    #[test]
    fn split_feeder_applies_the_declarations_and_split_does_not() {
        let f = declared_frame();
        let heads: Vec<HeadId> = (1..=8).map(HeadId).collect();
        // All pockets at x 300: the arithmetic lets every head through.
        assert_eq!(f.split(&heads, 300.0, 200.0).reachable, heads);
        let s = f.split_feeder(&heads, 3, Some((300.0, 200.0)));
        assert_eq!(s.reachable, (1..=7).map(HeadId).collect::<Vec<_>>());
        assert_eq!(s.refused.len(), 1);
        assert!(matches!(s.refused.first(), Some(ReachRefusal::Declared { .. })));
        // A feeder nobody declared splits exactly as `split` does.
        assert_eq!(f.split_feeder(&heads, 20, Some((300.0, 200.0))).reachable, heads);
    }

    #[test]
    fn slots_follow_the_declarations_by_slot_number() {
        let f = declared_frame();
        let ids = [1, 6, 7, 33, 34, 40, 41, 46, 47, 73, 74, 80];
        let slots: Vec<Slot> =
            ids.iter().map(|&id| Slot { id, x_mm: 300.0, y_mm: 200.0 }).collect();
        // Nozzle 8 alone cannot use slots 1, 6, 41 and 46; nozzle 1 alone cannot use 34, 40,
        // 74 and 80: the same limits on both sides of the machine.
        assert_eq!(f.slots_reachable_by(&slots, &[HeadId(8)]), vec![7, 33, 34, 40, 47, 73, 74, 80]);
        assert_eq!(f.slots_reachable_by(&slots, &[HeadId(1)]), vec![1, 6, 7, 33, 41, 46, 47, 73]);
        // Either of the two reaches every slot between them.
        assert_eq!(f.slots_reachable_by(&slots, &[HeadId(1), HeadId(8)]), ids.to_vec());
    }

    #[test]
    fn the_sentence_says_who_declared_what_and_what_the_arithmetic_made_of_it() {
        let f = declared_frame();
        let text = |point| match f.check_feeder(HeadId(8), 3, point) {
            Err(r) => r.describe(),
            Ok(_) => panic!("a declared pair is never reachable"),
        };
        let agrees = text(Some((100.0, 200.0)));
        assert!(agrees.contains("head 8 cannot reach feeder 3"), "{agrees}");
        assert!(agrees.contains("the owner (2026-10-28) declared"), "{agrees}");
        assert!(agrees.contains("feeders 1-6"), "{agrees}");
        assert!(agrees.contains("the arithmetic agrees"), "{agrees}");
        let disagrees = text(Some((300.0, 200.0)));
        assert!(disagrees.contains("the arithmetic says it reaches"), "{disagrees}");
        assert!(disagrees.contains("the declaration takes precedence"), "{disagrees}");
        let cannot = text(None);
        assert!(cannot.contains("the arithmetic has nothing to judge it by"), "{cannot}");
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
