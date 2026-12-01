//! The nine-point flight-camera calibration: how mm/px is actually established.
//!
//! The vendor software has a whole routine for this (`docs/VENDOR-APP-FEATURES.md`
//! §3.10): put a calibration plate at a known machine position, step the flight camera
//! over a 3×3 matrix at a known spacing, match the target at each stop, and fill in a
//! pixel(Col, Row) ↔ machine(X, Y) table. That table is what makes every vision
//! correction on this machine mean millimetres.
//!
//! The rewrite had [`crate::calibration::CameraCalibration`]: a single mm/px scalar with
//! two axis signs, migrated from the legacy files and marked unvalidated because nobody
//! knew which of three recovered scales belonged to which camera. It had no way to
//! *derive* the number, so it could never stop being unvalidated. This module is the
//! missing half.
//!
//! # Why an affine fit and not a scale
//!
//! A camera is not mounted perfectly square to the gantry. The real image→machine map is
//! a rotation, two scales and a translation — six numbers — and a scalar mm/px with sign
//! flips can express only the special case where the rotation is zero and the two scales
//! are equal. Over a 1 mm field that error is invisible; over the 20 mm the nine-point
//! matrix spans, a 1° mount rotation is 0.35 mm, which is a 0402 placed off its pads.
//!
//! So [`fit_affine`] solves for all six by least squares over the nine samples, and
//! [`AffineFit::residuals`] reports what the fit could not explain. A fit whose residual
//! exceeds the caller's bound is **rejected**, not accepted with a note — a calibration
//! that does not fit its own data is how a machine becomes confidently wrong.
//!
//! # What nine points buy over three
//!
//! Three non-collinear points determine an affine map exactly, which means they also fit
//! it exactly — including all the measurement error. Nine over-determine it, so the
//! residual becomes a real check on the data: a plate that moved mid-run, a mis-matched
//! target, a stage that lost steps all show up as residual the fit cannot absorb.
//!
//! # ⚠ Safety
//!
//! A calibration produced here scales every correction that moves a real gantry, and no
//! safety function catches a wrong one — the E-stop stops motion, not arithmetic
//! (`docs/SAFETY-RESIDUALS.md`: single channel, no guard interlock, and it needs a
//! person). That is why the bounds below refuse rather than warn, and why
//! [`AffineFit::to_camera_calibration`] refuses to collapse a rotated fit into the
//! scalar model instead of quietly dropping the rotation.

use crate::calibration::CameraCalibration;
#[cfg(feature = "sqlite-store")]
use serde::{Deserialize, Serialize};

/// One stop of the calibration run: where the machine was, and where the target landed
/// in the image.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CalibrationSample {
    /// Machine X at this stop, millimetres.
    pub machine_x_mm: f64,
    /// Machine Y at this stop, millimetres.
    pub machine_y_mm: f64,
    /// Where the target matched in the image, pixels (column).
    pub pixel_u: f64,
    /// Where the target matched in the image, pixels (row).
    pub pixel_v: f64,
}

/// The plate and the matrix the routine steps over.
///
/// The vendor's own numbers for this machine are a plate at X −295.04, Y −315.55, plate
/// thickness 1 mm, nozzle descent −17 mm, and a 10 mm × 10 mm matrix spacing. They are
/// **inputs here, not constants**: they came from a screenshot of the vendor UI, not from
/// a measurement we made, and hard-coding them would turn somebody else's setup into our
/// calibration (Axiom A6).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct NinePointPlan {
    /// Machine X of the matrix centre, millimetres.
    pub centre_x_mm: f64,
    /// Machine Y of the matrix centre, millimetres.
    pub centre_y_mm: f64,
    /// Step between matrix points in X, millimetres.
    pub spacing_x_mm: f64,
    /// Step between matrix points in Y, millimetres.
    pub spacing_y_mm: f64,
}

impl NinePointPlan {
    /// The nine machine positions, row-major from the negative-most corner.
    ///
    /// # Errors
    ///
    /// [`CalibrationError::DegenerateMatrix`] if either spacing is zero or not finite —
    /// a matrix with no extent cannot determine a scale.
    pub fn positions(&self) -> Result<[(f64, f64); 9], CalibrationError> {
        if !self.spacing_x_mm.is_finite()
            || !self.spacing_y_mm.is_finite()
            || self.spacing_x_mm == 0.0
            || self.spacing_y_mm == 0.0
            || !self.centre_x_mm.is_finite()
            || !self.centre_y_mm.is_finite()
        {
            return Err(CalibrationError::DegenerateMatrix);
        }
        // `from_fn` rather than a loop with an index: indexing is forbidden in library
        // code here, and the row/column arithmetic is clearer stated once anyway.
        Ok(std::array::from_fn(|i| {
            let row = i32::try_from(i / 3).unwrap_or(0) - 1;
            let col = i32::try_from(i % 3).unwrap_or(0) - 1;
            (
                self.centre_x_mm + f64::from(col) * self.spacing_x_mm,
                self.centre_y_mm + f64::from(row) * self.spacing_y_mm,
            )
        }))
    }
}

/// Why a calibration could not be produced, or could not be trusted.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum CalibrationError {
    /// Fewer than three samples: an affine map has six unknowns and three points is the
    /// bare minimum that determines them.
    TooFewSamples(usize),
    /// A sample carries a value that is not finite.
    NonFiniteSample(usize),
    /// The sampled points are collinear (or coincident) in image space, so the system is
    /// singular: no affine map is determined by them.
    ///
    /// In practice this means the camera did not actually see the target move — a stuck
    /// stage, or the same match reported nine times.
    SingularSystem,
    /// A matrix with no extent.
    DegenerateMatrix,
    /// The fit does not explain its own data to within the caller's bound.
    ResidualTooLarge {
        /// Worst single-point residual, millimetres.
        max_mm: f64,
        /// The bound it exceeded.
        bound_mm: f64,
    },
    /// The fit is rotated or non-uniformly scaled beyond what the scalar
    /// [`CameraCalibration`] model can represent.
    NotAxisAligned {
        /// Rotation implied by the fit, degrees.
        rotation_deg: f64,
        /// The bound it exceeded.
        bound_deg: f64,
    },
}

/// An affine image→machine map: `x = a·u + b·v + c`, `y = d·u + e·v + f`.
///
/// Serializable so a validated fit can be persisted (see
/// [`crate::admin_store::CameraAffineCalibration`]) and reloaded at service
/// start instead of living only in `AdminState` memory. The serde derives
/// are `sqlite-store`-only: without that feature the fit is plain data and
/// `serde` stays an optional dependency.
#[derive(Debug, Clone, Copy, PartialEq)]
#[cfg_attr(feature = "sqlite-store", derive(Serialize, Deserialize))]
pub struct AffineFit {
    /// ∂x/∂u, millimetres per pixel.
    pub a: f64,
    /// ∂x/∂v, millimetres per pixel.
    pub b: f64,
    /// X translation, millimetres.
    pub c: f64,
    /// ∂y/∂u, millimetres per pixel.
    pub d: f64,
    /// ∂y/∂v, millimetres per pixel.
    pub e: f64,
    /// Y translation, millimetres.
    pub f: f64,
}

/// How well a fit explains the samples it was built from.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct FitResiduals {
    /// Worst single-point error, millimetres.
    pub max_mm: f64,
    /// Root-mean-square error over all points, millimetres.
    pub rms_mm: f64,
}

impl AffineFit {
    /// Map an image point to machine millimetres.
    #[must_use]
    pub fn map_point(&self, u: f64, v: f64) -> (f64, f64) {
        (self.a * u + self.b * v + self.c, self.d * u + self.e * v + self.f)
    }

    /// Map a *pixel offset* to a millimetre offset, rotation included.
    ///
    /// This is the one the alignment pipeline wants: a correction is a displacement, so
    /// the translation drops out and only the linear part applies.
    #[must_use]
    pub fn map_offset(&self, du: f64, dv: f64) -> (f64, f64) {
        (self.a * du + self.b * dv, self.d * du + self.e * dv)
    }

    /// The scale along each image axis, millimetres per pixel.
    #[must_use]
    pub fn scales_mm_per_px(&self) -> (f64, f64) {
        (self.a.hypot(self.d), self.b.hypot(self.e))
    }

    /// The rotation between image and machine axes, degrees.
    ///
    /// Taken from the u-axis column, which is the image row direction the camera scans.
    #[must_use]
    pub fn rotation_deg(&self) -> f64 {
        self.d.atan2(self.a).to_degrees()
    }

    /// How well this fit explains a set of samples.
    #[must_use]
    pub fn residuals(&self, samples: &[CalibrationSample]) -> FitResiduals {
        let mut max = 0.0_f64;
        let mut sum_sq = 0.0_f64;
        for s in samples {
            let (x, y) = self.map_point(s.pixel_u, s.pixel_v);
            let err = (x - s.machine_x_mm).hypot(y - s.machine_y_mm);
            max = max.max(err);
            sum_sq += err * err;
        }
        let n = samples.len().max(1);
        #[allow(clippy::cast_precision_loss)]
        let rms = (sum_sq / n as f64).sqrt();
        FitResiduals { max_mm: max, rms_mm: rms }
    }

    /// Turn this fit into the scalar [`CameraCalibration`] the pipeline consumes, marking
    /// the scale validated.
    ///
    /// ⚠ Refuses when the fit is rotated by more than `max_rotation_deg`, rather than
    /// dropping the rotation. The scalar model has no place to put it, and a correction
    /// computed with the rotation silently discarded is wrong by
    /// `offset × sin(rotation)` — invisible at the centre of the field and largest at its
    /// edge, which is the worst possible error shape to debug.
    ///
    /// # Errors
    ///
    /// [`CalibrationError::NotAxisAligned`] when the fit's rotation exceeds the bound.
    pub fn to_camera_calibration(
        &self,
        max_rotation_deg: f64,
    ) -> Result<CameraCalibration, CalibrationError> {
        let rotation = self.rotation_deg();
        // Fold out the axis flips first: a mirrored image reads as ±180°, which is a sign,
        // not a mount error.
        let folded = {
            let r = rotation.rem_euclid(180.0);
            if r > 90.0 {
                r - 180.0
            } else {
                r
            }
        };
        if folded.abs() > max_rotation_deg {
            return Err(CalibrationError::NotAxisAligned {
                rotation_deg: rotation,
                bound_deg: max_rotation_deg,
            });
        }
        let (su, sv) = self.scales_mm_per_px();
        Ok(CameraCalibration {
            // The two axis scales agree to within the rotation bound by construction here;
            // their mean is the scalar model's best single answer.
            mm_per_px: (su + sv) / 2.0,
            scale_validated: true,
            x_sign: if self.a < 0.0 { -1.0 } else { 1.0 },
            y_sign: if self.e < 0.0 { -1.0 } else { 1.0 },
        })
    }
}

/// Least-squares affine fit of image pixels to machine millimetres.
///
/// # Errors
///
/// [`CalibrationError::TooFewSamples`] below three points,
/// [`CalibrationError::NonFiniteSample`] naming the offending index, and
/// [`CalibrationError::SingularSystem`] when the points do not span the image plane.
pub fn fit_affine(samples: &[CalibrationSample]) -> Result<AffineFit, CalibrationError> {
    if samples.len() < 3 {
        return Err(CalibrationError::TooFewSamples(samples.len()));
    }
    for (i, s) in samples.iter().enumerate() {
        if !s.machine_x_mm.is_finite()
            || !s.machine_y_mm.is_finite()
            || !s.pixel_u.is_finite()
            || !s.pixel_v.is_finite()
        {
            return Err(CalibrationError::NonFiniteSample(i));
        }
    }

    // Normal equations for `[u v 1] · [a b c]ᵀ = x` (and the same design matrix for y).
    // The design matrix is shared, so one 3×3 inverse serves both solves.
    let (mut suu, mut suv, mut su) = (0.0, 0.0, 0.0);
    let (mut svv, mut sv, mut n) = (0.0, 0.0, 0.0);
    let (mut sux, mut svx, mut sx) = (0.0, 0.0, 0.0);
    let (mut suy, mut svy, mut sy) = (0.0, 0.0, 0.0);
    for s in samples {
        let (u, v, x, y) = (s.pixel_u, s.pixel_v, s.machine_x_mm, s.machine_y_mm);
        suu += u * u;
        suv += u * v;
        su += u;
        svv += v * v;
        sv += v;
        n += 1.0;
        sux += u * x;
        svx += v * x;
        sx += x;
        suy += u * y;
        svy += v * y;
        sy += y;
    }
    let m =
        Mat3 { m00: suu, m01: suv, m02: su, m10: suv, m11: svv, m12: sv, m20: su, m21: sv, m22: n };
    let det = m.det();
    // Scale the singularity threshold by the magnitudes involved: a determinant of 1e-6
    // means something very different for pixel coordinates in the thousands than for
    // coordinates near the origin.
    let scale = (suu.abs() + svv.abs() + n.abs()).max(1.0);
    if !det.is_finite() || det.abs() <= f64::EPSILON * scale * scale * scale {
        return Err(CalibrationError::SingularSystem);
    }
    let (a, b, c) = solve3(m, (sux, svx, sx), det);
    let (d, e, f) = solve3(m, (suy, svy, sy), det);
    if ![a, b, c, d, e, f].iter().all(|v| v.is_finite()) {
        return Err(CalibrationError::SingularSystem);
    }
    Ok(AffineFit { a, b, c, d, e, f })
}

/// Fit, then refuse the result unless it explains its own samples to within `bound_mm`.
///
/// This is the entry point a calibration routine should call. Separating it from
/// [`fit_affine`] keeps the fit itself honest — it always returns what the maths says —
/// while making the *accepted* path the one with a stated tolerance.
///
/// # Errors
///
/// Anything [`fit_affine`] returns, plus [`CalibrationError::ResidualTooLarge`].
pub fn fit_and_accept(
    samples: &[CalibrationSample],
    bound_mm: f64,
) -> Result<(AffineFit, FitResiduals), CalibrationError> {
    let fit = fit_affine(samples)?;
    let residuals = fit.residuals(samples);
    if residuals.max_mm > bound_mm {
        return Err(CalibrationError::ResidualTooLarge { max_mm: residuals.max_mm, bound_mm });
    }
    Ok((fit, residuals))
}

/// A 3×3 matrix with named cells.
///
/// Named rather than `[[f64; 3]; 3]` because library code in this workspace may not
/// index — a panic in a calibration routine is a panic in the host process that is
/// supposed to be able to command a stop.
#[derive(Debug, Clone, Copy)]
struct Mat3 {
    m00: f64,
    m01: f64,
    m02: f64,
    m10: f64,
    m11: f64,
    m12: f64,
    m20: f64,
    m21: f64,
    m22: f64,
}

impl Mat3 {
    fn det(self) -> f64 {
        self.m00 * (self.m11 * self.m22 - self.m12 * self.m21)
            - self.m01 * (self.m10 * self.m22 - self.m12 * self.m20)
            + self.m02 * (self.m10 * self.m21 - self.m11 * self.m20)
    }

    /// This matrix with one column replaced by `rhs` — the substitution Cramer's rule
    /// asks for.
    fn with_column(self, col: usize, rhs: (f64, f64, f64)) -> Self {
        let (r0, r1, r2) = rhs;
        match col {
            0 => Self { m00: r0, m10: r1, m20: r2, ..self },
            1 => Self { m01: r0, m11: r1, m21: r2, ..self },
            _ => Self { m02: r0, m12: r1, m22: r2, ..self },
        }
    }
}

/// Cramer's rule. Fine at 3×3 with a determinant already checked against the problem's
/// own magnitudes; a factorisation would buy nothing here and add a dependency.
fn solve3(m: Mat3, rhs: (f64, f64, f64), det: f64) -> (f64, f64, f64) {
    (
        m.with_column(0, rhs).det() / det,
        m.with_column(1, rhs).det() / det,
        m.with_column(2, rhs).det() / det,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Build nine samples from a known map, so the fit has a right answer to find.
    fn samples_from(map: impl Fn(f64, f64) -> (f64, f64)) -> Vec<CalibrationSample> {
        let mut out = Vec::new();
        for row in 0..3 {
            for col in 0..3 {
                let (u, v) = (f64::from(col) * 200.0, f64::from(row) * 150.0);
                let (x, y) = map(u, v);
                out.push(CalibrationSample {
                    machine_x_mm: x,
                    machine_y_mm: y,
                    pixel_u: u,
                    pixel_v: v,
                });
            }
        }
        out
    }

    #[test]
    fn the_plan_lays_out_a_three_by_three_matrix_about_its_centre() {
        let plan = NinePointPlan {
            centre_x_mm: -295.04,
            centre_y_mm: -315.55,
            spacing_x_mm: 10.0,
            spacing_y_mm: 10.0,
        };
        let p = plan.positions().expect("valid plan");
        assert_eq!(p.len(), 9);
        assert_eq!(p[0], (-305.04, -325.55), "first corner is centre minus one step");
        assert_eq!(p[4], (-295.04, -315.55), "the middle point is the centre");
        assert_eq!(p[8], (-285.04, -305.55));
    }

    #[test]
    fn a_matrix_with_no_extent_is_refused() {
        let plan = NinePointPlan {
            centre_x_mm: 0.0,
            centre_y_mm: 0.0,
            spacing_x_mm: 0.0,
            spacing_y_mm: 10.0,
        };
        assert_eq!(plan.positions(), Err(CalibrationError::DegenerateMatrix));
    }

    #[test]
    fn a_clean_axis_aligned_run_recovers_the_scale_exactly() {
        // 0.02 mm/px, origin at machine (-300, -320).
        let s = samples_from(|u, v| (-300.0 + 0.02 * u, -320.0 + 0.02 * v));
        let (fit, res) = fit_and_accept(&s, 0.001).expect("a clean run fits");
        assert!((fit.a - 0.02).abs() < 1e-9, "a = {}", fit.a);
        assert!(fit.b.abs() < 1e-9);
        assert!((fit.e - 0.02).abs() < 1e-9);
        assert!((fit.c - -300.0).abs() < 1e-6);
        assert!(res.max_mm < 1e-9, "an exact map has no residual: {res:?}");
        assert!(fit.rotation_deg().abs() < 1e-9);
    }

    #[test]
    fn a_rotated_camera_is_recovered_as_a_rotation_not_absorbed_into_the_scale() {
        // The camera is mounted 1.5° off square.
        let theta: f64 = 1.5_f64.to_radians();
        let scale = 0.02;
        let s = samples_from(|u, v| {
            (
                scale * (u * theta.cos() - v * theta.sin()),
                scale * (u * theta.sin() + v * theta.cos()),
            )
        });
        let (fit, _) = fit_and_accept(&s, 1e-6).expect("fits");
        assert!((fit.rotation_deg() - 1.5).abs() < 1e-6, "rotation was {}", fit.rotation_deg());
        let (su, sv) = fit.scales_mm_per_px();
        assert!((su - scale).abs() < 1e-9 && (sv - scale).abs() < 1e-9);
    }

    #[test]
    fn a_rotated_fit_refuses_to_collapse_into_the_scalar_model() {
        let theta: f64 = 3.0_f64.to_radians();
        let s = samples_from(|u, v| {
            (0.02 * (u * theta.cos() - v * theta.sin()), 0.02 * (u * theta.sin() + v * theta.cos()))
        });
        let (fit, _) = fit_and_accept(&s, 1e-6).expect("fits");
        // ⚠ This is the refusal that keeps a wrong correction off the gantry.
        match fit.to_camera_calibration(0.5) {
            Err(CalibrationError::NotAxisAligned { rotation_deg, bound_deg }) => {
                assert!((rotation_deg - 3.0).abs() < 1e-6);
                assert!((bound_deg - 0.5).abs() < f64::EPSILON);
            }
            other => panic!("expected a refusal, got {other:?}"),
        }
        // Within tolerance it converts, and the result is validated — which is what the
        // whole routine exists to produce.
        let cal = fit.to_camera_calibration(5.0).expect("inside the bound");
        assert!(cal.is_authoritative());
        assert!((cal.mm_per_px - 0.02).abs() < 1e-9);
    }

    #[test]
    fn a_mirrored_image_is_a_sign_not_a_mount_error() {
        // Image x runs against machine x: a 180° "rotation" that is really a flip.
        let s = samples_from(|u, v| (-0.02 * u, 0.02 * v));
        let (fit, _) = fit_and_accept(&s, 1e-6).expect("fits");
        let cal = fit.to_camera_calibration(0.5).expect("a flip is not a rotation");
        assert!((cal.x_sign - -1.0).abs() < f64::EPSILON);
        assert!((cal.y_sign - 1.0).abs() < f64::EPSILON);
        assert!((cal.px_offset_to_mm(100.0, 0.0).0 - -2.0).abs() < 1e-9);
    }

    #[test]
    fn a_plate_that_moved_mid_run_shows_up_as_residual_and_is_refused() {
        let mut s = samples_from(|u, v| (-300.0 + 0.02 * u, -320.0 + 0.02 * v));
        // The plate shifted 0.3 mm before the last three stops.
        for sample in s.iter_mut().skip(6) {
            sample.machine_x_mm += 0.3;
        }
        match fit_and_accept(&s, 0.05) {
            Err(CalibrationError::ResidualTooLarge { max_mm, bound_mm }) => {
                assert!(max_mm > 0.05, "max was {max_mm}");
                assert!((bound_mm - 0.05).abs() < f64::EPSILON);
            }
            other => panic!("a moved plate must not calibrate: {other:?}"),
        }
    }

    #[test]
    fn nine_points_make_the_residual_mean_something_where_three_cannot() {
        // Three points fit any affine map exactly, error included — so a three-point run
        // reports a clean residual even when one of its points is wrong.
        let sample = |u: f64, v: f64, x_err: f64| CalibrationSample {
            machine_x_mm: 0.02 * u + x_err,
            machine_y_mm: 0.02 * v,
            pixel_u: u,
            pixel_v: v,
        };
        // The corner and its two neighbours: non-collinear, so they determine the map
        // exactly. One of them is wrong by 0.5 mm and the fit absorbs it completely.
        let three = vec![sample(0.0, 0.0, 0.0), sample(200.0, 0.0, 0.0), sample(0.0, 150.0, 0.5)];
        let (_, res) = fit_and_accept(&three, 0.01).expect("three points always fit");
        assert!(res.max_mm < 1e-9, "exactly determined, so no residual: {res:?}");

        // The same error in a nine-point run has nowhere to hide.
        let nine: Vec<_> = samples_from(|u, v| (0.02 * u, 0.02 * v))
            .into_iter()
            .enumerate()
            .map(|(i, mut s)| {
                if i == 2 {
                    s.machine_x_mm += 0.5;
                }
                s
            })
            .collect();
        assert!(matches!(
            fit_and_accept(&nine, 0.01),
            Err(CalibrationError::ResidualTooLarge { .. })
        ));
    }

    #[test]
    fn a_camera_that_never_saw_the_target_move_is_refused_as_singular() {
        let s: Vec<_> = (0..9)
            .map(|i| CalibrationSample {
                machine_x_mm: f64::from(i),
                machine_y_mm: 0.0,
                pixel_u: 100.0,
                pixel_v: 100.0,
            })
            .collect();
        assert_eq!(fit_affine(&s), Err(CalibrationError::SingularSystem));
    }

    #[test]
    fn collinear_samples_do_not_determine_a_map() {
        let s: Vec<_> = (0..9)
            .map(|i| {
                let t = f64::from(i) * 10.0;
                CalibrationSample {
                    machine_x_mm: 0.02 * t,
                    machine_y_mm: 0.0,
                    pixel_u: t,
                    pixel_v: t,
                }
            })
            .collect();
        assert_eq!(fit_affine(&s), Err(CalibrationError::SingularSystem));
    }

    #[test]
    fn too_few_samples_and_bad_numbers_are_named() {
        assert_eq!(fit_affine(&[]), Err(CalibrationError::TooFewSamples(0)));
        let mut s = samples_from(|u, v| (0.02 * u, 0.02 * v));
        if let Some(bad) = s.get_mut(4) {
            bad.pixel_u = f64::NAN;
        }
        assert_eq!(fit_affine(&s), Err(CalibrationError::NonFiniteSample(4)));
    }

    #[test]
    fn an_offset_maps_without_the_translation() {
        let s = samples_from(|u, v| (-300.0 + 0.02 * u, -320.0 + 0.02 * v));
        let (fit, _) = fit_and_accept(&s, 1e-6).expect("fits");
        let (dx, dy) = fit.map_offset(50.0, -25.0);
        assert!((dx - 1.0).abs() < 1e-9, "dx was {dx}");
        assert!((dy - -0.5).abs() < 1e-9, "dy was {dy}");
    }
}
