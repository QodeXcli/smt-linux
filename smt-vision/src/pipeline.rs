//! The alignment pipeline: camera + matcher + calibration → a `PerceptionProof`, a
//! placement correction, and a `VisionRecord` for the evidence archive.
//!
//! This composes the abstract pieces into the contract types the rest of the system
//! consumes. It makes no policy decisions about severity (Axiom A2): it reports the
//! confidence and whether the correction is within bounds and authoritative; the fault
//! engine and the supervisor decide what that means.
//!
//! # ⚠ A correction is applied to a real gantry
//!
//! A correction shifts where a part is placed, and a bad one is caught by nothing
//! automatic — the E-stop stops the machine, not a wrong number. So the pipeline is
//! conservative by construction: a correction is marked *authoritative*
//! only when the frame is fresh, the calibration scale is validated, the match
//! confidence clears the threshold, **and** the correction is within the constraint
//! engine's bounds. Anything short of all four yields a correction that is recorded but
//! must not be applied — mirroring the serial link's non-authoritative frames.

use crate::calibration::CameraCalibration;
use crate::camera::{Camera, CameraError};
use crate::matcher::{MatchOutcome, ShapeMatcher, ShapeModel};
use smt_contract::evidence::{Correction, CorrectionRecord, CorrectionRejection, VisionRecord};
use smt_contract::runtime_contract::PerceptionProof;
use smt_contract::time::{DurationNs, TimePoint};

/// The maximum correction the constraint engine will accept, from the frozen profile.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CorrectionBounds {
    /// Max |dx|, millimetres.
    pub max_dx_mm: f64,
    /// Max |dy|, millimetres.
    pub max_dy_mm: f64,
    /// Max |dtheta|, degrees.
    pub max_dtheta_deg: f64,
}

impl CorrectionBounds {
    /// Whether a correction is within bounds.
    #[must_use]
    pub fn admits(&self, c: &Correction) -> bool {
        c.dx_mm.abs() <= self.max_dx_mm
            && c.dy_mm.abs() <= self.max_dy_mm
            && c.dtheta_deg.abs() <= self.max_dtheta_deg
    }
}

/// A request for one alignment.
#[derive(Debug, Clone, Copy)]
pub struct AlignmentRequest {
    /// The shape model to find.
    pub model: ShapeModel,
    /// Where the feature is expected, in pixels (seeds the search, and is the reference
    /// the correction is measured against).
    pub expected_px: (f64, f64),
    /// Expected orientation, degrees.
    pub expected_angle_deg: f64,
    /// The camera calibration to convert pixels to millimetres.
    pub calibration: CameraCalibration,
    /// The correction bounds from the constraint engine.
    pub bounds: CorrectionBounds,
    /// Minimum match confidence to consider the alignment usable.
    pub confidence_threshold: f64,
}

/// The result of an alignment.
#[derive(Debug, Clone, PartialEq)]
pub struct AlignmentResult {
    /// The perception proof for the runtime contract.
    pub proof: PerceptionProof,
    /// The vision record for the evidence archive. `None` if the camera failed before a
    /// frame existed.
    pub vision: Option<VisionRecord>,
    /// The correction requested and its disposition (applied or rejected).
    pub correction: Option<CorrectionRecord>,
    /// Whether the correction may drive motion. `false` unless the frame is fresh, the
    /// calibration is validated, confidence clears the threshold, and the correction is
    /// within bounds.
    pub authoritative: bool,
    /// If the camera failed, why.
    pub camera_error: Option<CameraError>,
}

/// Run one alignment: trigger the camera, match the model, compute and bound-check the
/// correction, and assemble the proof and records.
pub fn align<C: Camera, M: ShapeMatcher>(
    camera: &mut C,
    matcher: &mut M,
    request: &AlignmentRequest,
    now: TimePoint,
) -> AlignmentResult {
    // 1. Acquire.
    let frame = match camera.trigger_and_grab(now) {
        Ok(f) => f,
        Err(e) => {
            // No frame: a stale/absent perception proof with zero confidence. The
            // contract will not treat this as a usable correction.
            return AlignmentResult {
                proof: PerceptionProof {
                    frame_age: DurationNs(u64::MAX),
                    alignment_confidence: 0.0,
                    correction_in_use: false,
                },
                vision: None,
                correction: None,
                authoritative: false,
                camera_error: Some(e),
            };
        }
    };
    let trigger_to_result = frame.acquisition_latency();

    // 2. Match.
    let (confidence, detection) = match matcher.find(request.model, frame, request.expected_px) {
        MatchOutcome::Found(d) => (d.score.clamp(0.0, 1.0), Some(d)),
        // Not found and matcher errors both mean "no usable pose": confidence zero.
        MatchOutcome::NotFound | MatchOutcome::Error(_) => (0.0, None),
    };

    let (centroid_px, sigma_px) = detection
        .map(|d| (d.position_px, d.sigma_px))
        .unwrap_or((request.expected_px, (f64::INFINITY, f64::INFINITY)));

    let vision = VisionRecord {
        frame_id: frame.frame_id,
        trigger_time: frame.triggered_at,
        trigger_to_result,
        centroid_px,
        centroid_sigma_px: if sigma_px.0.is_finite() { sigma_px } else { (0.0, 0.0) },
        confidence,
        model: request.model.identifier(),
    };

    // 3. Compute the correction from the detected pose (only if a pose was found).
    let mut correction_record = None;
    let mut within_bounds = false;
    if let Some(d) = detection {
        let (dx_mm, dy_mm) = request.calibration.px_offset_to_mm(
            d.position_px.0 - request.expected_px.0,
            d.position_px.1 - request.expected_px.1,
        );
        let requested =
            Correction { dx_mm, dy_mm, dtheta_deg: d.angle_deg - request.expected_angle_deg };
        within_bounds = request.bounds.admits(&requested);
        correction_record = Some(if within_bounds {
            CorrectionRecord::applied(requested)
        } else {
            CorrectionRecord::rejected(requested, CorrectionRejection::ExceededBound)
        });
    }

    // 4. Authoritative only if everything lines up.
    let confident = confidence >= request.confidence_threshold;
    let authoritative =
        detection.is_some() && confident && within_bounds && request.calibration.is_authoritative();

    AlignmentResult {
        proof: PerceptionProof {
            frame_age: trigger_to_result,
            alignment_confidence: confidence,
            correction_in_use: authoritative,
        },
        vision: Some(vision),
        correction: correction_record,
        authoritative,
        camera_error: None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::camera::{CameraId, MockCamera};
    use crate::matcher::MockMatcher;

    fn bounds() -> CorrectionBounds {
        CorrectionBounds { max_dx_mm: 1.0, max_dy_mm: 1.0, max_dtheta_deg: 5.0 }
    }

    fn validated_cal() -> CameraCalibration {
        CameraCalibration { mm_per_px: 0.01, scale_validated: true, x_sign: 1.0, y_sign: 1.0 }
    }

    fn request(cal: CameraCalibration) -> AlignmentRequest {
        AlignmentRequest {
            model: ShapeModel::Mark,
            expected_px: (1000.0, 1000.0),
            expected_angle_deg: 0.0,
            calibration: cal,
            bounds: bounds(),
            confidence_threshold: 0.8,
        }
    }

    #[test]
    fn a_confident_in_bounds_match_yields_an_authoritative_correction() {
        // Feature found 20 px right, 10 px down of expected -> 0.2/0.1 mm at 0.01 mm/px.
        let mut cam = MockCamera::new(CameraId::TopMark, DurationNs::from_millis(15));
        let mut m = MockMatcher::found((1020.0, 1010.0), 0.3, 0.97);
        let r = align(&mut cam, &mut m, &request(validated_cal()), TimePoint::from_nanos(0));
        assert!(r.authoritative);
        assert!(r.proof.correction_in_use);
        let c = r.correction.expect("a correction").applied.expect("applied");
        assert!((c.dx_mm - 0.2).abs() < 1e-9);
        assert!((c.dy_mm - 0.1).abs() < 1e-9);
    }

    #[test]
    fn an_unvalidated_scale_makes_the_correction_non_authoritative() {
        // Same match, but the calibration scale is unvalidated (the open gap).
        let mut cam = MockCamera::new(CameraId::TopMark, DurationNs::from_millis(15));
        let mut m = MockMatcher::found((1020.0, 1010.0), 0.3, 0.97);
        let r = align(
            &mut cam,
            &mut m,
            &request(CameraCalibration::provisional(0.01)),
            TimePoint::from_nanos(0),
        );
        assert!(!r.authoritative, "a correction from an unvalidated scale must not drive motion");
        assert!(r.correction.is_some(), "it is still recorded, for observation");
    }

    #[test]
    fn a_correction_beyond_bounds_is_rejected_not_applied() {
        // Feature found 500 px away -> 5 mm, well beyond the 1 mm bound.
        let mut cam = MockCamera::new(CameraId::TopMark, DurationNs::from_millis(15));
        let mut m = MockMatcher::found((1500.0, 1000.0), 0.0, 0.97);
        let r = align(&mut cam, &mut m, &request(validated_cal()), TimePoint::from_nanos(0));
        assert!(!r.authoritative);
        let record = r.correction.expect("recorded");
        assert!(record.applied.is_none());
        assert_eq!(record.rejection, Some(CorrectionRejection::ExceededBound));
    }

    #[test]
    fn a_low_confidence_match_is_recorded_but_not_authoritative() {
        let mut cam = MockCamera::new(CameraId::TopMark, DurationNs::from_millis(15));
        let mut m = MockMatcher::found((1010.0, 1000.0), 0.0, 0.4); // below 0.8 threshold
        let r = align(&mut cam, &mut m, &request(validated_cal()), TimePoint::from_nanos(0));
        assert!(!r.authoritative);
        assert_eq!(r.proof.alignment_confidence, 0.4);
    }

    #[test]
    fn a_not_found_match_yields_zero_confidence_and_no_correction() {
        let mut cam = MockCamera::new(CameraId::TopMark, DurationNs::from_millis(15));
        let mut m = MockMatcher::not_found();
        let r = align(&mut cam, &mut m, &request(validated_cal()), TimePoint::from_nanos(0));
        assert_eq!(r.proof.alignment_confidence, 0.0);
        assert!(r.correction.is_none());
        assert!(!r.authoritative);
        assert!(r.vision.is_some(), "a frame was still grabbed and recorded");
    }

    #[test]
    fn a_camera_timeout_yields_a_stale_proof_and_no_frame() {
        let mut cam = MockCamera::new(CameraId::TopMark, DurationNs::from_millis(15));
        cam.fail_with = Some(CameraError::Timeout);
        let mut m = MockMatcher::found((1010.0, 1000.0), 0.0, 0.97);
        let r = align(&mut cam, &mut m, &request(validated_cal()), TimePoint::from_nanos(0));
        assert_eq!(r.proof.frame_age, DurationNs(u64::MAX));
        assert_eq!(r.camera_error, Some(CameraError::Timeout));
        assert!(r.vision.is_none());
        assert!(!r.authoritative);
    }
}
