//! Fiducial alignment: where the board actually is, not where the program says it is.
//!
//! A placement program is written in board coordinates. The board arrives in the rails a
//! millimetre off and a fraction of a degree rotated, every time, and the whole point of
//! the fiducial marks etched on it is to measure that. Until this module the rewrite
//! placed at the program coordinate — correct for a board clamped in exactly the position
//! the program assumed, and wrong for every real one.
//!
//! It is also the answer to the question [`smt_contract::conveyor`] leaves open. No board
//! sensor is mapped on this machine, so the transport cannot tell you a board is where it
//! thinks; `Conveyor::is_position_observed()` returns `false` and the doc says to get your
//! confidence from fiducial vision instead. This is that.
//!
//! # What two marks buy, and what one does not
//!
//! * **Two marks** determine a rotation and a translation — a rigid transform, which is
//!   what a board in a clamp actually undergoes.
//! * **One mark** determines a translation only. That is genuinely useful and genuinely
//!   partial, so it is [`AlignmentKind::TranslationOnly`] rather than a rigid transform
//!   with a silently-zero rotation. A caller that needs rotation can then refuse.
//! * **No marks** is [`Alignment::identity`], and the point of naming it is that a job
//!   may then *refuse* to run unaligned rather than defaulting to it.
//!
//! # Scale is not corrected unless asked
//!
//! Two marks also imply a scale, and [`ScalePolicy::Fixed`] throws it away by default.
//! Board stretch is real — a thin panel reflowed once is measurably longer — but it is a
//! fraction of a per cent, while a fiducial matched on the wrong feature is a large scale
//! error that looks exactly like it. Fitting scale by default means the one failure you
//! most want caught gets absorbed into the transform instead. [`ScalePolicy::Fitted`]
//! exists for the case where somebody has decided stretch matters, with a bound.
//!
//! # ⚠ Safety and accuracy
//!
//! An alignment multiplies into **every** placement on the board, so a wrong one is wrong
//! everywhere at once — and it fails most at the far corner, furthest from the marks,
//! which is the least likely place anyone is watching. No safety function catches it: the
//! E-stop stops motion, not arithmetic, and on this machine it is single channel with no
//! guard interlock and needs a person (`docs/SAFETY-RESIDUALS.md`). That is why every
//! bound below refuses rather than warns.

/// One fiducial mark: where the program says it is, and where vision found it.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Fiducial {
    /// Nominal position in board coordinates, millimetres.
    pub nominal: (f64, f64),
    /// Where vision measured it, machine millimetres.
    ///
    /// `None` means vision did not find this mark — never "it was where we expected".
    pub measured: Option<(f64, f64)>,
}

impl Fiducial {
    /// A mark that has not been looked for yet.
    #[must_use]
    pub const fn unmeasured(nominal: (f64, f64)) -> Self {
        Self { nominal, measured: None }
    }

    /// A mark vision has found.
    #[must_use]
    pub const fn measured(nominal: (f64, f64), measured: (f64, f64)) -> Self {
        Self { nominal, measured: Some(measured) }
    }
}

/// Whether scale is fitted from the marks or held at 1.
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub enum ScalePolicy {
    /// Scale is 1. The default: a fiducial matched on the wrong feature produces a large
    /// scale error, and fitting scale absorbs exactly the failure you most want caught.
    #[default]
    Fixed,
    /// Fit the scale, refusing a deviation beyond `max_deviation` (as a fraction: 0.003
    /// is 0.3 %).
    Fitted {
        /// Largest fractional deviation from 1 that is accepted.
        max_deviation: f64,
    },
}

/// How much of a transform the available marks determine.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AlignmentKind {
    /// No marks measured: the program's coordinates are used unchanged.
    Identity,
    /// One mark: translation only, no rotation.
    ///
    /// ⚠ A board rotated in the clamp will still be placed rotated. Useful, partial, and
    /// named so a caller can refuse it.
    TranslationOnly,
    /// Two or more marks: rotation and translation.
    Rigid,
}

/// Limits an alignment must satisfy to be accepted.
///
/// These are the caller's, because they are a property of the machine and the board — a
/// 0.5 mm offset is routine on a hand-loaded board and alarming on a pinned one. There is
/// deliberately no `Default`: choosing them is a decision somebody makes.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AlignmentBounds {
    /// Largest accepted board rotation, degrees.
    ///
    /// A board more rotated than this is not misaligned, it is jammed or the wrong board,
    /// and correcting for it would place the whole job onto a board sitting crooked.
    pub max_rotation_deg: f64,
    /// Largest accepted translation of the first mark, millimetres.
    pub max_translation_mm: f64,
    /// How scale is handled.
    pub scale: ScalePolicy,
}

/// Why an alignment was refused.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum AlignmentError {
    /// A measured or nominal coordinate is not finite.
    NonFiniteMark(usize),
    /// The two nominal marks are at (or nearly at) the same place, so they determine no
    /// direction. Usually a program with both fiducials typed at the same coordinate.
    MarksCoincident,
    /// The board is rotated beyond the bound.
    RotationOutOfBounds {
        /// Measured rotation, degrees.
        rotation_deg: f64,
        /// The bound.
        bound_deg: f64,
    },
    /// The board is offset beyond the bound.
    TranslationOutOfBounds {
        /// Measured offset magnitude, millimetres.
        offset_mm: f64,
        /// The bound.
        bound_mm: f64,
    },
    /// The implied scale deviates beyond the bound.
    ///
    /// ⚠ Far more often a fiducial matched on the wrong feature than a stretched board.
    ScaleOutOfBounds {
        /// The fitted scale.
        scale: f64,
        /// The bound, as a fraction.
        bound: f64,
    },
}

/// The board-to-machine transform: `q = s·R·p + t`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Alignment {
    /// What the marks determined.
    pub kind: AlignmentKind,
    /// Rotation, radians. Zero for [`AlignmentKind::TranslationOnly`] and
    /// [`AlignmentKind::Identity`].
    pub rotation_rad: f64,
    /// Scale. 1 unless [`ScalePolicy::Fitted`] was asked for.
    pub scale: f64,
    /// Translation, millimetres.
    pub translation: (f64, f64),
}

impl Alignment {
    /// The do-nothing transform.
    ///
    /// ⚠ Naming it is the point: a job that runs on this has not been aligned, and a
    /// caller that cares should check [`Alignment::kind`] rather than discover it from a
    /// board of parts placed a millimetre off.
    #[must_use]
    pub const fn identity() -> Self {
        Self {
            kind: AlignmentKind::Identity,
            rotation_rad: 0.0,
            scale: 1.0,
            translation: (0.0, 0.0),
        }
    }

    /// Rotation in degrees, for display.
    #[must_use]
    pub fn rotation_deg(&self) -> f64 {
        self.rotation_rad.to_degrees()
    }

    /// Map a board coordinate to a machine coordinate.
    #[must_use]
    pub fn apply(&self, point: (f64, f64)) -> (f64, f64) {
        let (c, s) = (self.rotation_rad.cos(), self.rotation_rad.sin());
        let (x, y) = point;
        (
            self.scale * (x * c - y * s) + self.translation.0,
            self.scale * (x * s + y * c) + self.translation.1,
        )
    }

    /// How much a part's own rotation must change, degrees.
    ///
    /// A rotated board rotates its pads too, so the R axis is commanded by the placement's
    /// programmed angle *plus* this. Returning it separately rather than folding it in
    /// keeps the programmed angle readable in the evidence record.
    #[must_use]
    pub fn rotation_correction_deg(&self) -> f64 {
        self.rotation_deg()
    }

    /// The residual at each mark after applying this alignment, millimetres.
    ///
    /// With exactly two marks and a fitted scale this is zero by construction. With scale
    /// fixed, or with three or more marks, it is a real check — and it is the number that
    /// catches a mark matched on the wrong feature.
    #[must_use]
    pub fn residuals(&self, marks: &[Fiducial]) -> Vec<f64> {
        marks
            .iter()
            .filter_map(|m| {
                let measured = m.measured?;
                let (x, y) = self.apply(m.nominal);
                Some((x - measured.0).hypot(y - measured.1))
            })
            .collect()
    }
}

/// Compute the board alignment from whatever marks vision found.
///
/// Unmeasured marks are ignored, so a board where the second fiducial was obscured
/// degrades to a translation rather than failing outright — and says so in
/// [`Alignment::kind`].
///
/// # Errors
///
/// An [`AlignmentError`] naming what was out of bounds or degenerate. Nothing is
/// clamped: an out-of-bounds alignment is refused, because applying a clamped transform
/// would place the whole board slightly wrong rather than not at all.
pub fn align(marks: &[Fiducial], bounds: AlignmentBounds) -> Result<Alignment, AlignmentError> {
    for (i, m) in marks.iter().enumerate() {
        let coords = [m.nominal.0, m.nominal.1];
        let measured = m.measured.map_or([0.0, 0.0], |(x, y)| [x, y]);
        if !coords.iter().chain(measured.iter()).all(|v| v.is_finite()) {
            return Err(AlignmentError::NonFiniteMark(i));
        }
    }
    /// A mark that was actually found: nominal, then measured.
    type Located = ((f64, f64), (f64, f64));
    let found: Vec<Located> =
        marks.iter().filter_map(|m| m.measured.map(|q| (m.nominal, q))).collect();

    let mut iter = found.iter();
    let Some((p1, q1)) = iter.next() else {
        return Ok(Alignment::identity());
    };
    let Some((p2, q2)) = iter.next() else {
        // One mark: translation only. Rotation is *unknown*, not zero, and the kind says so.
        let t = (q1.0 - p1.0, q1.1 - p1.1);
        let offset = t.0.hypot(t.1);
        if offset > bounds.max_translation_mm {
            return Err(AlignmentError::TranslationOutOfBounds {
                offset_mm: offset,
                bound_mm: bounds.max_translation_mm,
            });
        }
        return Ok(Alignment {
            kind: AlignmentKind::TranslationOnly,
            rotation_rad: 0.0,
            scale: 1.0,
            translation: t,
        });
    };

    let v = (p2.0 - p1.0, p2.1 - p1.1);
    let w = (q2.0 - q1.0, q2.1 - q1.1);
    let v_len = v.0.hypot(v.1);
    let w_len = w.0.hypot(w.1);
    // A board's fiducials are centimetres apart; anything under a millimetre of nominal
    // separation is a program with both marks typed at the same place.
    if v_len < 1.0 || w_len <= 0.0 {
        return Err(AlignmentError::MarksCoincident);
    }

    let rotation = w.1.atan2(w.0) - v.1.atan2(v.0);
    // Fold to (-180, 180]: a board is never rotated 359°, it is rotated -1°.
    let rotation =
        (rotation + std::f64::consts::PI).rem_euclid(std::f64::consts::TAU) - std::f64::consts::PI;
    if rotation.to_degrees().abs() > bounds.max_rotation_deg {
        return Err(AlignmentError::RotationOutOfBounds {
            rotation_deg: rotation.to_degrees(),
            bound_deg: bounds.max_rotation_deg,
        });
    }

    let scale = match bounds.scale {
        ScalePolicy::Fixed => 1.0,
        ScalePolicy::Fitted { max_deviation } => {
            let s = w_len / v_len;
            if (s - 1.0).abs() > max_deviation {
                return Err(AlignmentError::ScaleOutOfBounds { scale: s, bound: max_deviation });
            }
            s
        }
    };

    // Anchor the transform on the first mark so it is exact there, whatever the scale
    // policy: `t = q1 - s·R·p1`.
    let (c, s) = (rotation.cos(), rotation.sin());
    let rotated = (scale * (p1.0 * c - p1.1 * s), scale * (p1.0 * s + p1.1 * c));
    let t = (q1.0 - rotated.0, q1.1 - rotated.1);

    // The bound is on how far the board moved, which is the first mark's displacement,
    // not on the translation vector itself — those differ once a rotation is involved,
    // and it is the former an operator recognises.
    let moved = (q1.0 - p1.0).hypot(q1.1 - p1.1);
    if moved > bounds.max_translation_mm {
        return Err(AlignmentError::TranslationOutOfBounds {
            offset_mm: moved,
            bound_mm: bounds.max_translation_mm,
        });
    }

    Ok(Alignment { kind: AlignmentKind::Rigid, rotation_rad: rotation, scale, translation: t })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bounds() -> AlignmentBounds {
        AlignmentBounds {
            max_rotation_deg: 2.0,
            max_translation_mm: 5.0,
            scale: ScalePolicy::Fixed,
        }
    }

    /// Two marks 100 mm apart along X, as a real board has them.
    fn marks(transform: impl Fn((f64, f64)) -> (f64, f64)) -> Vec<Fiducial> {
        let a = (10.0, 10.0);
        let b = (110.0, 10.0);
        vec![Fiducial::measured(a, transform(a)), Fiducial::measured(b, transform(b))]
    }

    #[test]
    fn a_board_exactly_where_the_program_expects_gets_an_identity_sized_transform() {
        let a = align(&marks(|p| p), bounds()).expect("aligns");
        assert_eq!(a.kind, AlignmentKind::Rigid);
        assert!(a.rotation_deg().abs() < 1e-12);
        assert!(a.apply((50.0, 50.0)).0 - 50.0 < 1e-9);
    }

    #[test]
    fn a_shifted_board_shifts_every_placement_by_the_same_amount() {
        let a = align(&marks(|(x, y)| (x + 1.2, y - 0.8)), bounds()).expect("aligns");
        let (x, y) = a.apply((50.0, 60.0));
        assert!((x - 51.2).abs() < 1e-9, "x was {x}");
        assert!((y - 59.2).abs() < 1e-9, "y was {y}");
    }

    #[test]
    fn a_rotated_board_is_recovered_as_a_rotation_and_corrects_the_r_axis_too() {
        let theta: f64 = 0.4_f64.to_radians();
        let a = align(
            &marks(|(x, y)| (x * theta.cos() - y * theta.sin(), x * theta.sin() + y * theta.cos())),
            bounds(),
        )
        .expect("aligns");
        assert!((a.rotation_deg() - 0.4).abs() < 1e-9, "rotation was {}", a.rotation_deg());
        // ⚠ The pads rotate with the board, so the part must rotate too.
        assert!((a.rotation_correction_deg() - 0.4).abs() < 1e-9);
        // The far corner moves much further than the marks did — which is the whole point.
        let (x, y) = a.apply((200.0, 10.0));
        assert!((y - (200.0 * theta.sin() + 10.0 * theta.cos())).abs() < 1e-6, "y was {y}");
        assert!(x.is_finite());
    }

    #[test]
    fn a_board_rotated_beyond_the_bound_is_refused_not_corrected() {
        let theta: f64 = 5.0_f64.to_radians();
        let result = align(
            &marks(|(x, y)| (x * theta.cos() - y * theta.sin(), x * theta.sin() + y * theta.cos())),
            bounds(),
        );
        // ⚠ A board this crooked is jammed or wrong, not misaligned.
        match result {
            Err(AlignmentError::RotationOutOfBounds { rotation_deg, bound_deg }) => {
                assert!((rotation_deg - 5.0).abs() < 1e-6);
                assert!((bound_deg - 2.0).abs() < f64::EPSILON);
            }
            other => panic!("expected a refusal, got {other:?}"),
        }
    }

    #[test]
    fn a_board_offset_beyond_the_bound_is_refused() {
        let result = align(&marks(|(x, y)| (x + 20.0, y)), bounds());
        match result {
            Err(AlignmentError::TranslationOutOfBounds { offset_mm, bound_mm }) => {
                assert!((offset_mm - 20.0).abs() < 1e-9);
                assert!((bound_mm - 5.0).abs() < f64::EPSILON);
            }
            other => panic!("expected a refusal, got {other:?}"),
        }
    }

    #[test]
    fn scale_is_thrown_away_by_default_and_shows_up_as_residual() {
        // The second mark was matched 2 mm out — a wrong-feature match, not stretch.
        let m = vec![
            Fiducial::measured((10.0, 10.0), (10.0, 10.0)),
            Fiducial::measured((110.0, 10.0), (112.0, 10.0)),
        ];
        let a = align(&m, bounds()).expect("aligns with scale fixed");
        assert!((a.scale - 1.0).abs() < f64::EPSILON, "scale must not absorb a bad match");
        let residuals = a.residuals(&m);
        // ⚠ Exactly the signal a fitted scale would have swallowed.
        assert!(residuals.iter().any(|r| *r > 1.9), "residuals were {residuals:?}");
    }

    #[test]
    fn a_fitted_scale_is_bounded_and_refuses_a_wrong_feature_match() {
        let fitted =
            AlignmentBounds { scale: ScalePolicy::Fitted { max_deviation: 0.003 }, ..bounds() };
        // 0.1 % stretch: a real, thermally plausible board.
        let ok = align(&marks(|(x, y)| ((x - 10.0) * 1.001 + 10.0, y)), fitted).expect("accepts");
        assert!((ok.scale - 1.001).abs() < 1e-9, "scale was {}", ok.scale);

        // 2 % : not a board, a mis-match.
        let bad = align(&marks(|(x, y)| ((x - 10.0) * 1.02 + 10.0, y)), fitted);
        assert!(matches!(bad, Err(AlignmentError::ScaleOutOfBounds { .. })), "{bad:?}");
    }

    #[test]
    fn one_mark_gives_a_translation_and_says_that_is_all_it_gives() {
        let m = vec![
            Fiducial::measured((10.0, 10.0), (11.0, 9.5)),
            Fiducial::unmeasured((110.0, 10.0)),
        ];
        let a = align(&m, bounds()).expect("aligns");
        assert_eq!(a.kind, AlignmentKind::TranslationOnly);
        assert!(a.rotation_deg().abs() < f64::EPSILON);
        assert_eq!(a.apply((50.0, 50.0)), (51.0, 49.5));
        // ⚠ A caller that needs rotation must check the kind, not the rotation value:
        // zero here means "not determined", not "the board is square".
    }

    #[test]
    fn no_marks_is_the_identity_and_is_named_as_such() {
        let a = align(&[], bounds()).expect("no marks is not an error");
        assert_eq!(a.kind, AlignmentKind::Identity);
        assert_eq!(a.apply((37.0, -12.0)), (37.0, -12.0));
        let unmeasured =
            align(&[Fiducial::unmeasured((10.0, 10.0))], bounds()).expect("still identity");
        assert_eq!(unmeasured.kind, AlignmentKind::Identity);
        assert_eq!(Alignment::identity().kind, AlignmentKind::Identity);
    }

    #[test]
    fn two_marks_typed_at_the_same_coordinate_determine_nothing() {
        let m = vec![
            Fiducial::measured((10.0, 10.0), (10.0, 10.0)),
            Fiducial::measured((10.0, 10.0), (10.2, 10.0)),
        ];
        assert_eq!(align(&m, bounds()), Err(AlignmentError::MarksCoincident));
    }

    #[test]
    fn a_mark_with_a_bad_number_is_refused_by_index() {
        let m = vec![
            Fiducial::measured((10.0, 10.0), (10.0, 10.0)),
            Fiducial::measured((110.0, 10.0), (f64::NAN, 10.0)),
        ];
        assert_eq!(align(&m, bounds()), Err(AlignmentError::NonFiniteMark(1)));
    }

    #[test]
    fn a_rotation_just_under_a_full_turn_reads_as_a_small_negative_one() {
        let theta: f64 = (-0.5_f64).to_radians();
        let a = align(
            &marks(|(x, y)| (x * theta.cos() - y * theta.sin(), x * theta.sin() + y * theta.cos())),
            bounds(),
        )
        .expect("aligns");
        assert!(
            (a.rotation_deg() - -0.5).abs() < 1e-9,
            "a board is rotated -0.5°, never 359.5°; got {}",
            a.rotation_deg()
        );
    }

    #[test]
    fn the_transform_is_exact_at_the_marks_it_was_built_from() {
        let theta: f64 = 0.3_f64.to_radians();
        let m = marks(|(x, y)| {
            (x * theta.cos() - y * theta.sin() + 0.7, x * theta.sin() + y * theta.cos() - 0.4)
        });
        let a = align(&m, bounds()).expect("aligns");
        for r in a.residuals(&m) {
            assert!(r < 1e-9, "residual {r} at a mark the transform was fitted to");
        }
    }
}
